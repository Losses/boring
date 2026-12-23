package brbr.targets.swift;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.passes.DefaultArgPass;
import brbr.passes.DefaultArgPass.DefaultArgValue;
import brbr.pipeline.CompileContext;
import brbr.policy.Destination;
import brbr.policy.Destination.DestinationRole;
import brbr.policy.FloatPrecision;
import brbr.policy.PolicyQueries;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayOptionality;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayPresenceFact;
import brbr.targets.swift.SwiftArrayBoundary.SwiftArrayPreparedOperand;
import brbr.targets.swift.SwiftComparisonPlan.SwiftComparisonOperation;
import brbr.targets.swift.SwiftComparisonPlan.SwiftComparisonPlanResult;
import brbr.targets.swift.SwiftComparisonPlan.SwiftRecordPlan;

/**
 * Callback interface supplied by Wave 3B's SwiftExpr so SwiftDecl compiles
 * standalone in Wave 3A with zero dependencies on an unmigrated SwiftExpr.
 */
typedef SwiftExprHooks = {
	rawExpression:IrExpr->String,
	topLevelStatements:IrExpr->String,
	functionBody:(IrClassDecl, IrField, IrFunc, Int)->Array<String>,
	constructorBody:(IrClassDecl, String, IrField, IrFunc, Bool)->Array<String>,
	valueTypeConstructorBody:(IrClassDecl, IrField, IrFunc)->Array<String>,
	valueTypeFunctionBody:(IrClassDecl, IrField, IrFunc, String)->Array<String>,
	setDecodeBoundary:Bool->Void,
	reserveName:String->Void,
	bindLocalName:(IrVar, String)->Void,
	shadowMutatedParams:(Array<IrVar>, Int)->Array<String>,
	scanUnusedLocals:(Null<IrExpr>, String)->Void,
	parameterIsMutated:String->Bool,
	containsThrowingCall:IrExpr->Bool,
	isIntType:IrType->Bool,
	isFloatLeafType:IrType->Bool,
	intToFloatText:String->String
}

typedef SwiftMethodEntry = {
	field:IrField,
	func:IrFunc,
	isStatic:Bool
}

typedef SwiftVarEntry = {
	field:IrField,
	isStatic:Bool
}

typedef SwiftStructTypedefEntry = {
	sig:String,
	decl:IrTypedefDecl
}

/**
 * Declaration lowering for the Swift backend: classes, interfaces
 * (protocols), value types (structs), variant enums, and record typedefs.
 *
 * One SwiftDecl instance owns the per-module emission context (imports,
 * types, expression hooks, access grants, fallibility, inout params) so
 * every declaration in the same Haxe module is written to one Swift file.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftDecl.hx`:
 * zero macro APIs, zero legacy plugin APIs, zero untyped values, zero runtime reflection,
 * zero generic map APIs, decoupled from SwiftExpr via `SwiftExprHooks`.
 */
class SwiftDecl {
	public final imports:SwiftImports;
	public final types:SwiftType;
	public final view:IrView;
	public final ctx:CompileContext;
	public final accessGrants:AccessGrants;
	public final fallibility:SwiftFallibility;
	public final inoutParams:SwiftInoutParams;

	final exprHooks:SwiftExprHooks;
	final defaultArgs:Null<DefaultArgPass>;
	final structTypedefs:Array<SwiftStructTypedefEntry>;
	public final emittedAssets:Array<{path:String, content:String}>;
	var deferredConstructorFields:Array<String>;

	public function new(
		selfModule:String,
		view:IrView,
		ctx:CompileContext,
		exprHooks:SwiftExprHooks,
		?accessGrants:AccessGrants,
		?fallibility:SwiftFallibility,
		?inoutParams:SwiftInoutParams,
		?defaultArgs:DefaultArgPass,
		?packageDeps:PackageDependencies,
		?isTestModuleFn:String->Bool
	) {
		this.view = view;
		this.ctx = ctx;
		this.exprHooks = exprHooks;
		this.accessGrants = accessGrants != null ? accessGrants : new AccessGrants();
		this.fallibility = fallibility != null ? fallibility : new SwiftFallibility();
		this.inoutParams = inoutParams != null ? inoutParams : new SwiftInoutParams();
		this.defaultArgs = defaultArgs != null ? defaultArgs : DefaultArgPass.lastPass;
		this.imports = new SwiftImports(selfModule, ctx);
		this.types = new SwiftType(imports, view, ctx, packageDeps, isTestModuleFn);
		this.structTypedefs = [];
		this.emittedAssets = [];
		this.deferredConstructorFields = [];
	}

	/** Records the platform modules this declaration's generated file imports. */
	public function collectInteropImports(cls:IrClassDecl):Void {
		var mods = SwiftInterop.moduleImports(cls, ctx);
		var i = 0;
		while (i < mods.length) {
			imports.importModule(mods[i]);
			i = i + 1;
		}
	}

	public function usesRuntime():Bool {
		return imports.usesRuntime();
	}

	public function usesFoundation():Bool {
		return imports.usesFoundation();
	}

	public function usesRuntimeTest():Bool {
		return imports.usesRuntimeTest();
	}

	public function usesSystemPackage():Bool {
		return imports.usesSystemPackage();
	}

	public function hostEdgeKeys():Array<String> {
		return imports.hostEdgeNames();
	}

	public function importedModuleNames():Array<String> {
		return imports.importedModuleNames();
	}

	public function topLevelStatements(e:IrExpr):String {
		return exprHooks.topLevelStatements(e);
	}

	public function rawExpression(e:IrExpr):String {
		return exprHooks.rawExpression(e);
	}

	function constValFloatInit(init:IrExpr, fieldType:IrType):String {
		var text = exprHooks.rawExpression(init);
		if (exprHooks.isIntType(init.ty) && exprHooks.isFloatLeafType(fieldType)) {
			return exprHooks.intToFloatText(text);
		}
		return text;
	}

	// ------------------------------------------------------------------
	// Visibility
	// ------------------------------------------------------------------

	function grantedVis(isPublic:Bool, meta:Array<IrMetaEntry>, cls:IrClassDecl, memberType:IrType, ?retType:Null<IrType>):String {
		if (isPublic) {
			return "public ";
		}
		var hasPrivate = AccessGrants.mentionsPrivateType(memberType, view.symtab)
			|| (retType != null && AccessGrants.mentionsPrivateType(retType, view.symtab));
		if (IrView.hasMeta(meta, ":allow") || accessGrants.has(cls.fullName)) {
			return hasPrivate ? "fileprivate " : "public ";
		}
		return hasPrivate ? "fileprivate " : "internal ";
	}

	// ------------------------------------------------------------------
	// Record shape registry
	// ------------------------------------------------------------------

	public static function structureSignature(fields:Array<IrAnonField>):String {
		return SwiftTestTypes.anonSignature(fields);
	}

	public function registerStructTypedef(def:IrTypedefDecl):Void {
		switch (IrQueries.follow(def.target, view.symtab)) {
			case TAnon(_, fields):
				var sig = structureSignature(fields);
				var existing = findStructTypedef(sig);
				if (existing == null) {
					structTypedefs.push({sig: sig, decl: def});
				} else if (StringTools.startsWith(existing.name, "AnonStruct_") && !StringTools.startsWith(def.name, "AnonStruct_")) {
					var i = 0;
					while (i < structTypedefs.length) {
						if (structTypedefs[i].sig == sig) {
							structTypedefs[i] = {sig: sig, decl: def};
							break;
						}
						i = i + 1;
					}
				}
			case _:
		}
	}

	public function findStructTypedef(sig:String):Null<IrTypedefDecl> {
		var i = 0;
		while (i < structTypedefs.length) {
			if (structTypedefs[i].sig == sig) {
				return structTypedefs[i].decl;
			}
			i = i + 1;
		}
		return null;
	}

	// ------------------------------------------------------------------
	// Classes & Interfaces
	// ------------------------------------------------------------------

	public function classDecl(cls:IrClassDecl, varFields:Array<SwiftVarEntry>, funcFields:Array<SwiftMethodEntry>):String {
		collectInteropImports(cls);
		var isInterface = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE);
		var module = moduleOf(cls.fullName);

		if (isInterface) {
			var lines:Array<String> = ["public protocol " + cls.name + ": AnyObject {"];
			var fi = 0;
			while (fi < funcFields.length) {
				var f = funcFields[fi];
				if (!f.isStatic && StringTools.startsWith(f.field.name, "get_")) {
					var propName = f.field.name.substr("get_".length);
					var pfi = 0;
					while (pfi < cls.fields.length) {
						var propField = cls.fields[pfi];
						if (propField.name == propName && isGetterOnlyProperty(cls, propField)) {
							lines.push("    var " + SwiftNameEscape.escape(propName) + ": " + types.of(propField.ty) + " { get }");
						}
						pfi = pfi + 1;
					}
				}
				var resultRet = SwiftType.stdResultParams(f.func.retTy, view.symtab);
				var ret = resultRet != null ? types.of(resultRet.ok) : types.of(f.func.retTy);
				var throwsStr = (resultRet != null
					|| fallibility.isThrowing(module, cls.name, f.field.name, f.isStatic)
					|| (f.func.body != null && exprHooks.containsThrowingCall(f.func.body))) ? " throws" : "";
				lines.push("    func " + f.field.name + paramList(cls, f, 0, false) + throwsStr + " -> " + ret);
				fi = fi + 1;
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
			ctx.error("super class has no Swift lowering in the subset: " + parentPath, cls.span);
		}

		deferredConstructorFields = constructorSelfCallFields(funcFields);

		var extractedFuncs:Array<SwiftMethodEntry> = [];
		var ordinaryFuncs:Array<SwiftMethodEntry> = [];
		var fi = 0;
		while (fi < funcFields.length) {
			var f = funcFields[fi];
			if (SwiftInterop.isMarkedStatic(f.field)) {
				extractedFuncs.push(f);
			} else {
				ordinaryFuncs.push(f);
			}
			fi = fi + 1;
		}

		var extractedVars:Array<SwiftVarEntry> = [];
		var remainingVars:Array<SwiftVarEntry> = [];
		var vi = 0;
		while (vi < varFields.length) {
			var v = varFields[vi];
			if (v.isStatic && IrView.hasMeta(v.field.meta, ":topLevel")) {
				extractedVars.push(v);
			} else if (!v.isStatic && isGetterOnlyProperty(cls, v.field)) {
				// Emitted as a computed property next to its get_<name> method.
			} else {
				remainingVars.push(v);
			}
			vi = vi + 1;
		}

		var extractedParts:Array<String> = [];
		fi = 0;
		while (fi < extractedFuncs.length) {
			extractedParts.push(extractedFuncDecl(module, cls, extractedFuncs[fi]).join("\n"));
			fi = fi + 1;
		}
		vi = 0;
		while (vi < extractedVars.length) {
			extractedParts.push(topLevelConstDecl(cls, extractedVars[vi]));
			vi = vi + 1;
		}

		var isDataClass = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS);
		var selectedComparator:Null<SwiftRecordPlan> = null;
		var sortedComparator:Null<SwiftRecordPlan> = null;
		if (isDataClass) {
			var schemaArgs:Array<IrType> = [];
			var tpi = 0;
			while (tpi < cls.typeParams.length) {
				schemaArgs.push(TParam(cls.typeParams[tpi]));
				tpi = tpi + 1;
			}
			selectedComparator = switch (SwiftComparisonPlan.select(cls, schemaArgs, OptionalEqualityCapability, view.symtab)) {
				case SwiftComparisonPlanReady(plan): plan;
				case SwiftComparisonPlanFailed(_, _, _): null;
				case SwiftComparisonPlanUnresolved(path, reason):
					ctx.error("Swift comparator analysis incomplete at " + path + ": " + reason, cls.span);
					null;
			};
			sortedComparator = switch (SwiftComparisonPlan.selectSchema(cls, SortedKey, view.symtab)) {
				case SwiftComparisonPlanReady(plan): plan;
				case SwiftComparisonPlanFailed(_, _, _): null;
				case SwiftComparisonPlanUnresolved(path, reason):
					ctx.error("Swift sorted comparator analysis incomplete at " + path + ": " + reason, cls.span);
					null;
			};
		}
		var comparatorPlan = sortedComparator == null ? selectedComparator : sortedComparator;
		var shouldEmitComparator = selectedComparator != null;

		if (remainingVars.length == 0 && ordinaryFuncs.length == 0) {
			var emptyClass = extractedParts.join("\n\n");
			return comparatorPlan != null ? (emptyClass == "" ? dataClassComparator(comparatorPlan) : emptyClass + "\n\n" + dataClassComparator(comparatorPlan)) : emptyClass;
		}

		var staticsOnly = isStaticsOnly(remainingVars, ordinaryFuncs);
		var lines:Array<String> = [];

		var classParamNames:Array<String> = [];
		var tpi = 0;
		while (tpi < cls.typeParams.length) {
			classParamNames.push(cls.typeParams[tpi].name);
			tpi = tpi + 1;
		}
		var classParams = classParamNames.length > 0 ? "<" + classParamNames.join(", ") + ">" : "";

		var emittedClsName = SwiftType.resolveTypeName(cls.fullName);
		var toStringMethod = findMethod(ordinaryFuncs, "toString");
		var hasClassToString = !staticsOnly
			&& depth == 0
			&& toStringMethod != null
			&& !toStringMethod.isStatic
			&& toStringMethod.func.args.length == 0
			&& !fallibility.isThrowing(module, cls.name, "toString", false)
			&& (switch (IrQueries.follow(toStringMethod.func.retTy, view.symtab)) {
				case TString: true;
				case _: false;
			});
		if (staticsOnly) {
			lines.push("public enum " + emittedClsName + classParams + " {");
		} else {
			var conformances:Array<String> = [];
			if (shouldEmitComparator) {
				conformances.push("Equatable");
				conformances.push("Hashable");
			}
			if (hasClassToString) {
				conformances.push("CustomStringConvertible");
			}
			if (depth == 1) {
				imports.runtime("BoringException");
				conformances.push("BoringException");
			} else if (depth >= 2 && cls.superClass != null) {
				var parentName = switch (cls.superClass) {
					case TClass(fullName, _): SwiftType.resolveTypeName(fullName);
					case _: IrTypeUtil.formatCanonical(cls.superClass);
				};
				conformances.push(parentName);
			}
			var ii = 0;
			while (ii < cls.interfaces.length) {
				var ifaceName = switch (cls.interfaces[ii]) {
					case TInterface(fullName, _) | TClass(fullName, _): SwiftType.resolveTypeName(fullName);
					case _: IrTypeUtil.formatCanonical(cls.interfaces[ii]);
				};
				conformances.push(ifaceName);
				ii = ii + 1;
			}
			if (depth >= 1) {
				conformances.push("@unchecked Sendable");
			}
			var isPrivate = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.PRIVATE);
			var access = isPrivate ? "private " : (depth >= 1 ? "open " : "public ");
			var keyword = depth >= 1 ? "class " : "final class ";
			lines.push(access + keyword + emittedClsName + classParams + (conformances.length > 0 ? ": " + conformances.join(", ") : "") + " {");
		}

		vi = 0;
		while (vi < remainingVars.length) {
			var declLines = varDecl(cls, remainingVars[vi]);
			if (declLines.length > 0) {
				if (lines.length > 1) {
					lines.push("");
				}
				var li = 0;
				while (li < declLines.length) {
					lines.push(declLines[li]);
					li = li + 1;
				}
			}
			vi = vi + 1;
		}

		fi = 0;
		while (fi < ordinaryFuncs.length) {
			var f = ordinaryFuncs[fi];
			if (lines.length > 1) {
				lines.push("");
			}
			if (!f.isStatic && StringTools.startsWith(f.field.name, "get_")) {
				var propName = f.field.name.substr("get_".length);
				var pfi = 0;
				while (pfi < cls.fields.length) {
					var propField = cls.fields[pfi];
					if (propField.name == propName && isGetterOnlyProperty(cls, propField)) {
						var propLines = propertyDecl(cls, module, propField);
						var pli = 0;
						while (pli < propLines.length) {
							lines.push(propLines[pli]);
							pli = pli + 1;
						}
						lines.push("");
					}
					pfi = pfi + 1;
				}
			}
			var fnLines = funcDecl(module, cls, f);
			var fli = 0;
			while (fli < fnLines.length) {
				lines.push(fnLines[fli]);
				fli = fli + 1;
			}
			fi = fi + 1;
		}

		if (selectedComparator != null && !staticsOnly) {
			var equalityType = cls.name + classParams;
			lines.push("");
			lines.push("    public static func == (lhs: " + equalityType + ", rhs: " + equalityType + ") -> Bool {");
			lines.push("        return " + selectedComparator.name + "(lhs, rhs) == 0");
			lines.push("    }");
			var cacheHash = hashCacheEligible(selectedComparator);
			lines.push("");
			if (cacheHash) {
				lines.push("    private var cachedHashValue: Int? = nil");
				lines.push("");
			}
			lines.push("    public func hash(into hasher: inout Hasher) {");
			var hashLocalIndex = [0];
			if (cacheHash) {
				lines.push("        if let cached = self.cachedHashValue { hasher.combine(cached); return }");
				lines.push("        var local = Hasher()");
				var hi = 0;
				while (hi < selectedComparator.fields.length) {
					var hf = selectedComparator.fields[hi];
					emitHashOperation(selectedComparator, hf.operation, "self." + SwiftNameEscape.escape(hf.field.name), "        ", lines, hashLocalIndex, "local");
					hi = hi + 1;
				}
				lines.push("        let cached = local.finalize()");
				lines.push("        self.cachedHashValue = cached");
				lines.push("        hasher.combine(cached)");
			} else {
				var hi = 0;
				while (hi < selectedComparator.fields.length) {
					var hf = selectedComparator.fields[hi];
					emitHashOperation(selectedComparator, hf.operation, "self." + SwiftNameEscape.escape(hf.field.name), "        ", lines, hashLocalIndex, "hasher");
					hi = hi + 1;
				}
			}
			lines.push("    }");
		}

		if (hasClassToString) {
			lines.push("");
			lines.push("    public var description: String {");
			if (types.resident) {
				lines.push("        return String(decoding: toString(), as: UTF16.self)");
			} else {
				lines.push("        return toString()");
			}
			lines.push("    }");
		}

		lines.push("}");
		var classPart = lines.join("\n");
		var result = extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" + classPart : classPart;
		return comparatorPlan != null ? result + "\n\n" + dataClassComparator(comparatorPlan) : result;
	}

	/** Emits a marked abstract as a value-semantic Swift struct. */
	public function valueTypeDecl(
		cls:IrClassDecl,
		abs:IrAbstractDecl,
		varFields:Array<SwiftVarEntry>,
		funcFields:Array<SwiftMethodEntry>
	):String {
		collectInteropImports(cls);
		var ctorEntry = findMethod(funcFields, "_new");
		if (ctorEntry == null || ctorEntry.func.args.length == 0) {
			ctx.error("value type constructor must take its representation", cls.span);
			return "";
		}
		var fieldName = SwiftNameEscape.escape(ctorEntry.func.args[0].name);
		var representation = types.of(abs.underlying);
		var hasToString = findMethod(funcFields, "toString") != null;
		var isOrdered = representation == "Int32" || representation == "Int64" || representation == "Double" || representation == "Float";
		var conformances:Array<String> = ["Equatable", "Hashable"];
		if (isOrdered) {
			conformances.push("Comparable");
		}
		if (hasToString) {
			conformances.push("CustomStringConvertible");
		}
		var lines:Array<String> = ["public struct " + abs.name + ": " + conformances.join(", ") + " {"];
		var module = moduleOf(cls.fullName);
		var ctorThrows = fallibility.isThrowing(module, cls.name, "_new", true);
		lines.push("    public let " + fieldName + ": " + representation);
		lines.push("    public init(_ " + fieldName + ": " + representation + ")" + (ctorThrows ? " throws" : "") + " {");
		if (ctorThrows) {
			var body = exprHooks.valueTypeConstructorBody(cls, ctorEntry.field, ctorEntry.func);
			var bi = 0;
			while (bi < body.length) {
				lines.push("    " + body[bi]);
				bi = bi + 1;
			}
		}
		lines.push("        self." + fieldName + " = " + fieldName);
		lines.push("    }");

		var fi = 0;
		while (fi < funcFields.length) {
			var f = funcFields[fi];
			if (f.field.name == "_new" || f.field.name == "toString") {
				fi = fi + 1;
				continue;
			}
			if (SwiftNameEscape.escape(f.field.name) == fieldName && f.field.isInline) {
				fi = fi + 1;
				continue;
			}
			var isAbstractInst = !f.isStatic || (f.func.args.length > 0 && f.func.args[0].name == "this");
			var argParts:Array<String> = [];
			var ai = isAbstractInst ? 1 : 0;
			while (ai < f.func.args.length) {
				var a = f.func.args[ai];
				argParts.push("_ " + SwiftNameEscape.escape(a.name) + ": " + types.of(a.ty));
				ai = ai + 1;
			}
			var resRet = SwiftType.stdResultParams(f.func.retTy, view.symtab);
			var ret = resRet != null ? types.of(resRet.ok) : types.of(f.func.retTy);
			var throwsStr = (resRet != null || fallibility.isThrowing(module, cls.name, f.field.name, f.isStatic)) ? " throws" : "";
			var vis = f.field.isPublic ? "public " : (AccessGrants.mentionsPrivateType(f.func.retTy, view.symtab) ? "fileprivate " : "internal ");
			var stat = isAbstractInst ? "" : "static ";
			lines.push("");
			lines.push("    " + vis + stat + "func " + SwiftNameEscape.escape(f.field.name) + "(" + argParts.join(", ") + ")" + throwsStr + " -> " + ret + " {");
			var body = exprHooks.valueTypeFunctionBody(cls, f.field, f.func, fieldName);
			var bi = 0;
			while (bi < body.length) {
				lines.push("    " + body[bi]);
				bi = bi + 1;
			}
			lines.push("    }");
			fi = fi + 1;
		}

		if (hasToString) {
			var ts = findMethod(funcFields, "toString");
			if (ts != null) {
				lines.push("");
				lines.push("    public var description: String {");
				var body = exprHooks.valueTypeFunctionBody(cls, ts.field, ts.func, fieldName);
				var bi = 0;
				while (bi < body.length) {
					var trimmed = StringTools.trim(body[bi]);
					if (types.resident && StringTools.startsWith(trimmed, "return ")) {
						lines.push("        return String(decoding: " + trimmed.substr("return ".length) + ", as: UTF16.self)");
					} else {
						lines.push("    " + body[bi]);
					}
					bi = bi + 1;
				}
				lines.push("    }");
			}
		}

		if (isOrdered) {
			lines.push("");
			lines.push("    public static func < (lhs: " + abs.name + ", rhs: " + abs.name + ") -> Bool {");
			lines.push("        return lhs." + fieldName + " < rhs." + fieldName);
			lines.push("    }");
		}

		var vi = 0;
		while (vi < varFields.length) {
			var v = varFields[vi];
			if (v.isStatic && v.field.init != null) {
				var initText = exprHooks.rawExpression(v.field.init);
				var fieldType = types.of(v.field.ty);
				var initType = types.of(v.field.init.ty);
				var valueText = (fieldType == abs.name && initType != abs.name && !StringTools.startsWith(initText, abs.name + "("))
					? abs.name + "(" + initText + ")"
					: initText;
				lines.push("");
				lines.push("    public static let " + SwiftNameEscape.escape(v.field.name) + ": " + fieldType + " = " + valueText);
			}
			vi = vi + 1;
		}

		lines.push("}");
		return lines.join("\n");
	}

	// ------------------------------------------------------------------
	// Data class comparators & hashing
	// ------------------------------------------------------------------

	function dataClassComparator(plan:SwiftRecordPlan):String {
		var cls = plan.declaration;
		var di = 0;
		while (di < plan.dependencies.length) {
			imports.runtime(plan.dependencies[di]);
			di = di + 1;
		}
		var genericParams:Array<String> = [];
		var tpi = 0;
		while (tpi < cls.typeParams.length) {
			genericParams.push(cls.typeParams[tpi].name);
			tpi = tpi + 1;
		}
		var genericClause = genericParams.length == 0 ? "" : "<" + genericParams.join(", ") + ">";
		var typeName = cls.name + genericClause;
		var lines:Array<String> = [];

		var hi = 0;
		while (hi < plan.enumHelpers.length) {
			var helper = plan.enumHelpers[hi];
			imports.type(moduleOf(helper.declaration.fullName), helper.declaration.name);
			var enumArgParts:Array<String> = [];
			var eai = 0;
			while (eai < helper.arguments.length) {
				enumArgParts.push(types.of(helper.arguments[eai]));
				eai = eai + 1;
			}
			var enumType = helper.declaration.name + (enumArgParts.length == 0 ? "" : "<" + enumArgParts.join(", ") + ">");
			lines.push("    func " + helper.name + "(_ value: " + enumType + ") -> Int32 {");
			lines.push("        switch value {");
			var ci = 0;
			while (ci < helper.constructors.length) {
				var ctor = helper.constructors[ci];
				var payload = "";
				if (ctor.args.length > 0) {
					var underscores:Array<String> = [];
					var ui = 0;
					while (ui < ctor.args.length) {
						underscores.push("_");
						ui = ui + 1;
					}
					payload = "(" + underscores.join(", ") + ")";
				}
				lines.push("        case ." + SwiftNameEscape.escape(lowerFirst(ctor.name)) + payload + ": return " + Std.string(ctor.index));
				ci = ci + 1;
			}
			lines.push("        }");
			lines.push("    }");
			hi = hi + 1;
		}

		var evidenceParams:Array<String> = [];
		var ri = 0;
		while (ri < plan.requiredArguments.length) {
			var index = plan.requiredArguments[ri];
			if (index < genericParams.length) {
				var gp = genericParams[index];
				evidenceParams.push("compareArgument" + Std.string(index) + ": (" + gp + ", " + gp + ") -> Int32");
			}
			ri = ri + 1;
		}
		var vis = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.PRIVATE) ? "private" : "public";
		lines.push(vis + " func " + plan.name + genericClause + "(_ a: " + typeName + ", _ b: " + typeName
			+ (evidenceParams.length == 0 ? "" : ", " + evidenceParams.join(", ")) + ") -> Int32 {");
		var localIndex = [0];
		var fi = 0;
		while (fi < plan.fields.length) {
			var pf = plan.fields[fi];
			emitComparisonOperation(plan, pf.operation, "a." + SwiftNameEscape.escape(pf.field.name), "b." + SwiftNameEscape.escape(pf.field.name), "    ", lines, localIndex);
			fi = fi + 1;
		}
		lines.push("    return 0");
		lines.push("}");
		return lines.join("\n");
	}

	function hashCacheEligible(plan:SwiftRecordPlan):Bool {
		if (plan.fields.length == 0) {
			return false;
		}
		var i = 0;
		while (i < plan.fields.length) {
			var pf = plan.fields[i];
			if (!pf.field.isFinal || !hashScalarOperation(pf.operation)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function hashScalarOperation(op:SwiftComparisonOperation):Bool {
		return switch (op) {
			case SwiftIntegerOrder | SwiftFloatOrder | SwiftBooleanOrder | SwiftUtf16StringOrder | SwiftEnumOrdinalOrder(_, _, _): true;
			case SwiftNullBeforePresent(child): hashScalarOperation(child);
			case _: false;
		};
	}

	function emitHashOperation(
		owner:SwiftRecordPlan,
		op:SwiftComparisonOperation,
		value:String,
		indent:String,
		lines:Array<String>,
		localIndex:Array<Int>,
		hasher:String
	):Void {
		switch (op) {
			case SwiftIntegerOrder | SwiftBooleanOrder | SwiftParameterOrder(_) | SwiftRecordOrder(_, _) | SwiftHashMapOrder:
				lines.push(indent + hasher + ".combine(" + value + ")");
			case SwiftFloatOrder:
				lines.push(indent + hasher + ".combine(" + floatHashBits(value) + ")");
			case SwiftUtf16StringOrder:
				lines.push(indent + value + ".withUnsafeBytes { " + hasher + ".combine(bytes: $0) }");
			case SwiftEnumOrdinalOrder(helper, _, _):
				lines.push(indent + hasher + ".combine(" + helper + "(" + value + "))");
			case SwiftNullBeforePresent(child):
				lines.push(indent + hasher + ".combine(" + value + " == nil)");
				var unwrapped = allocateComparisonLocal(localIndex);
				lines.push(indent + "if let " + unwrapped + " = " + value + " {");
				emitHashOperation(owner, child, unwrapped, indent + "    ", lines, localIndex, hasher);
				lines.push(indent + "}");
			case SwiftLexicographic(child):
				lines.push(indent + hasher + ".combine(" + value + ".count)");
				var index = allocateComparisonLocal(localIndex);
				lines.push(indent + "var " + index + " = 0");
				lines.push(indent + "while " + index + " < " + value + ".count {");
				emitHashOperation(owner, child, value + "[" + index + "]", indent + "    ", lines, localIndex, hasher);
				lines.push(indent + "    " + index + " += 1");
				lines.push(indent + "}");
			case SwiftMapOrder(keyOp, valueOp):
				lines.push(indent + hasher + ".combine(" + value + ".size())");
				var index = allocateComparisonLocal(localIndex);
				lines.push(indent + "var " + index + ": Int32 = 0");
				lines.push(indent + "while " + index + " < " + value + ".size() {");
				emitHashOperation(owner, keyOp, value + ".keyAt(" + index + ")", indent + "    ", lines, localIndex, hasher);
				emitHashOperation(owner, valueOp, value + ".valueAt(" + index + ")", indent + "    ", lines, localIndex, hasher);
				lines.push(indent + "    " + index + " += 1");
				lines.push(indent + "}");
			case SwiftSetOrder(element):
				lines.push(indent + hasher + ".combine(" + value + ".size())");
				var index = allocateComparisonLocal(localIndex);
				lines.push(indent + "var " + index + ": Int32 = 0");
				lines.push(indent + "while " + index + " < " + value + ".size() {");
				emitHashOperation(owner, element, value + ".at(" + index + ")", indent + "    ", lines, localIndex, hasher);
				lines.push(indent + "    " + index + " += 1");
				lines.push(indent + "}");
		}
	}

	function floatHashBits(value:String):String {
		var nanToken = FloatPrecision.isF32(ctx) ? "0x7fc00000" : "0x7ff8000000000000";
		return "(" + value + " == 0.0 ? 0 : (" + value + ".isNaN ? " + nanToken + " : " + value + ".bitPattern))";
	}

	function emitComparisonOperation(
		owner:SwiftRecordPlan,
		op:SwiftComparisonOperation,
		left:String,
		right:String,
		indent:String,
		lines:Array<String>,
		localIndex:Array<Int>
	):Void {
		switch (op) {
			case SwiftIntegerOrder | SwiftFloatOrder:
				lines.push(indent + "if " + left + " < " + right + " { return -1 }");
				lines.push(indent + "if " + left + " > " + right + " { return 1 }");
			case SwiftBooleanOrder:
				lines.push(indent + "if " + left + " != " + right + " { return " + left + " ? 1 : -1 }");
			case SwiftParameterOrder(index):
				var cmp = allocateComparisonLocal(localIndex);
				lines.push(indent + "let " + cmp + " = compareArgument" + Std.string(index) + "(" + left + ", " + right + ")");
				lines.push(indent + "if " + cmp + " != 0 { return " + cmp + " }");
			case SwiftUtf16StringOrder:
				var cmp = allocateComparisonLocal(localIndex);
				lines.push(indent + "let " + cmp + " = compareUnitOrder(" + left + ", " + right + ")");
				lines.push(indent + "if " + cmp + " != 0 { return " + cmp + " }");
			case SwiftEnumOrdinalOrder(helper, _, _):
				var leftOrder = allocateComparisonLocal(localIndex);
				var rightOrder = allocateComparisonLocal(localIndex);
				lines.push(indent + "let " + leftOrder + " = " + helper + "(" + left + ")");
				lines.push(indent + "let " + rightOrder + " = " + helper + "(" + right + ")");
				lines.push(indent + "if " + leftOrder + " < " + rightOrder + " { return -1 }");
				lines.push(indent + "if " + leftOrder + " > " + rightOrder + " { return 1 }");
			case SwiftRecordOrder(record, arguments):
				var cmp = allocateComparisonLocal(localIndex);
				var evidence:Array<String> = [];
				var ri = 0;
				while (ri < record.requiredArguments.length) {
					var index = record.requiredArguments[ri];
					if (index < arguments.length) {
						var parentIndex = SwiftComparisonPlan.schemaParameterIndex(arguments[index], owner.typeArguments);
						if (parentIndex != null) {
							evidence.push("compareArgument" + Std.string(index) + ": compareArgument" + Std.string(parentIndex));
						}
					}
					ri = ri + 1;
				}
				lines.push(indent + "let " + cmp + " = " + record.name + "(" + left + ", " + right
					+ (evidence.length == 0 ? "" : ", " + evidence.join(", ")) + ")");
				lines.push(indent + "if " + cmp + " != 0 { return " + cmp + " }");
			case SwiftNullBeforePresent(child):
				lines.push(indent + "if " + left + " == nil && " + right + " != nil { return -1 }");
				lines.push(indent + "if " + left + " != nil && " + right + " == nil { return 1 }");
				var lv = allocateComparisonLocal(localIndex);
				var rv = allocateComparisonLocal(localIndex);
				lines.push(indent + "if let " + lv + " = " + left + ", let " + rv + " = " + right + " {");
				emitComparisonOperation(owner, child, lv, rv, indent + "    ", lines, localIndex);
				lines.push(indent + "}");
			case SwiftLexicographic(child):
				var index = allocateComparisonLocal(localIndex);
				lines.push(indent + "var " + index + " = 0");
				lines.push(indent + "while " + index + " < " + left + ".count && " + index + " < " + right + ".count {");
				emitComparisonOperation(owner, child, left + "[" + index + "]", right + "[" + index + "]", indent + "    ", lines, localIndex);
				lines.push(indent + "    " + index + " += 1");
				lines.push(indent + "}");
				lines.push(indent + "if " + left + ".count < " + right + ".count { return -1 }");
				lines.push(indent + "if " + left + ".count > " + right + ".count { return 1 }");
			case SwiftHashMapOrder:
				lines.push(indent + "if " + left + " != " + right + " { return 1 }");
			case SwiftMapOrder(key, value):
				lines.push(indent + "if " + left + ".size() < " + right + ".size() { return -1 }");
				lines.push(indent + "if " + left + ".size() > " + right + ".size() { return 1 }");
				var index = allocateComparisonLocal(localIndex);
				lines.push(indent + "var " + index + ": Int32 = 0");
				lines.push(indent + "while " + index + " < " + left + ".size() {");
				emitComparisonOperation(owner, key, left + ".keyAt(" + index + ")", right + ".keyAt(" + index + ")", indent + "    ", lines, localIndex);
				emitComparisonOperation(owner, value, left + ".valueAt(" + index + ")", right + ".valueAt(" + index + ")", indent + "    ", lines, localIndex);
				lines.push(indent + "    " + index + " += 1");
				lines.push(indent + "}");
			case SwiftSetOrder(element):
				lines.push(indent + "if " + left + ".size() < " + right + ".size() { return -1 }");
				lines.push(indent + "if " + left + ".size() > " + right + ".size() { return 1 }");
				var index = allocateComparisonLocal(localIndex);
				lines.push(indent + "var " + index + ": Int32 = 0");
				lines.push(indent + "while " + index + " < " + left + ".size() {");
				emitComparisonOperation(owner, element, left + ".at(" + index + ")", right + ".at(" + index + ")", indent + "    ", lines, localIndex);
				lines.push(indent + "    " + index + " += 1");
				lines.push(indent + "}");
		}
	}

	static function allocateComparisonLocal(localIndex:Array<Int>):String {
		var result = "_compareLocal" + Std.string(localIndex[0]);
		localIndex[0] = localIndex[0] + 1;
		return result;
	}

	// ------------------------------------------------------------------
	// Fields & Functions
	// ------------------------------------------------------------------

	function topLevelConstDecl(cls:IrClassDecl, v:SwiftVarEntry):String {
		var field = v.field;
		if (field.init == null) {
			ctx.error("@:topLevel static final field requires an initializer: " + field.name, field.span);
			return "";
		}
		var vis = grantedVis(field.isPublic, field.meta, cls, field.ty);
		var external = SwiftInterop.externalName(field, ctx);
		var name = external == null ? SwiftNameEscape.escape(field.name) : external;
		return vis + "let " + name + ": " + types.of(field.ty) + " = " + constValFloatInit(field.init, field.ty);
	}

	function varDecl(cls:IrClassDecl, v:SwiftVarEntry):Array<String> {
		var field = v.field;
		if (v.isStatic) {
			var init = field.init;
			if (init == null) {
				ctx.error("static variable requires an initializer: " + field.name, field.span);
				return [];
			}
			var isArr = SwiftArrayBoundary.isMutableArray(field.ty, view.symtab);
			var kw = (isArr || !field.isFinal) ? "var" : "let";
			var vis = grantedVis(field.isPublic, field.meta, cls, field.ty);
			var initText = constValFloatInit(init, field.ty);
			var rendered = exprHooks.containsThrowingCall(init) ? "try! " + initText : initText;

			if (SwiftArrayBoundary.isReadOnlyArray(field.ty, view.symtab)) {
				var isEmpty = switch (init.kind) {
					case EArrayDecl(elements): elements.length == 0;
					case _: false;
				};
				var isNull = switch (init.kind) {
					case EConst(ICNull): true;
					case _: false;
				};
				var storage = SwiftArrayBoundary.sourceStorage(init.ty, view.symtab, isEmpty, isNull);
				var optionality = isNull ? SwiftArrayOptionality.OptionalOperand : SwiftArrayOptionality.RequiredOperand;
				var operand:SwiftArrayPreparedOperand = {
					text: rendered,
					sourceType: init.ty,
					storage: storage,
					optionality: optionality,
					presenceFact: isNull ? SwiftArrayPresenceFact.NoPresenceProof : SwiftArrayPresenceFact.LiteralProvenPresent
				};
				var plan = SwiftArrayBoundary.prepare(operand, field.ty, view.symtab);
				if (plan == null) {
					ctx.error("read-only array initializer has no prepared storage decision", init.span);
				} else {
					var elementText = plan.elementType == null ? null : types.of(plan.elementType);
					var dest:Destination = {
						type: field.ty,
						admitsAbsence: plan.destinationOptional,
						role: Discard,
						errorSlot: null
					};
					rendered = SwiftCoerce.coerceArrayBoundary(operand.text, dest, operand.optionality, plan, elementText, ctx).text;
				}
			}

			var declaredType = types.of(field.ty);
			var nullInit = switch (init.kind) {
				case EConst(ICNull): true;
				case _: false;
			};
			var typeText = nullInit && !StringTools.endsWith(declaredType, "?") ? declaredType + "!" : declaredType;
			return [
				"    " + vis + "static " + kw + " " + SwiftNameEscape.escape(field.name) + ": " + typeText + " = " + rendered
			];
		}

		var isArrayField = switch (IrQueries.follow(field.ty, view.symtab)) {
			case TClass(fullName, _): fullName == "Array" || fullName == "StringBuf" || fullName == "std.StringBuf" || fullName == "std.HashMap";
			case _: false;
		};
		var kw = (isArrayField || !field.isFinal) ? "var" : "let";
		var vis = grantedVis(field.isPublic, field.meta, cls, field.ty);
		var deferred = deferredConstructorFields.indexOf(field.name) >= 0;
		var initSuffix = "";
		if (deferred) {
			initSuffix = "! = nil";
		} else if (field.init != null) {
			var initText = constValFloatInit(field.init, field.ty);
			initSuffix = " = " + (exprHooks.containsThrowingCall(field.init) ? "try! " + initText : initText);
		}
		var declKw = (deferred || field.init != null) ? "var " : kw + " ";
		return [
			"    " + vis + declKw + SwiftNameEscape.escape(field.name) + ": " + types.of(field.ty) + initSuffix
		];
	}

	function propertyDecl(cls:IrClassDecl, module:String, field:IrField):Array<String> {
		var vis = grantedVis(field.isPublic, field.meta, cls, field.ty);
		var getter = "get_" + field.name;
		var getterThrows = fallibility.isThrowing(module, cls.name, getter, false);
		return [
			"    " + vis + "var " + SwiftNameEscape.escape(field.name) + ": " + types.of(field.ty)
			+ " { " + (getterThrows ? "try! " : "") + getter + "() }"
		];
	}

	public function testFuncDecl(cls:IrClassDecl, f:SwiftMethodEntry):Array<String> {
		imports.runtimeTest("Test");
		var module = moduleOf(cls.fullName);
		reserveArgNames(f.func.args);
		var resultRet = SwiftType.stdResultParams(f.func.retTy, view.symtab);
		if (resultRet != null) {
			var okTy = types.of(resultRet.ok);
			var body = exprHooks.functionBody(cls, f.field, f.func, 2);
			var out:Array<String> = [
				"    public static func " + SwiftNameEscape.escape(f.field.name) + "() throws -> Void {",
				"        let _ = try { () throws -> " + okTy + " in"
			];
			var bi = 0;
			while (bi < body.length) {
				out.push("    " + body[bi]);
				bi = bi + 1;
			}
			out.push("        }()");
			out.push("    }");
			return out;
		}
		var throwsStr = fallibility.isThrowing(module, cls.name, f.field.name, true) ? " throws" : "";
		var body = exprHooks.functionBody(cls, f.field, f.func, 2);
		var out:Array<String> = [
			"    public static func " + SwiftNameEscape.escape(f.field.name) + "()" + throwsStr + " -> Void {"
		];
		var bi = 0;
		while (bi < body.length) {
			out.push(body[bi]);
			bi = bi + 1;
		}
		out.push("    }");
		return out;
	}

	function withParamShadows(
		head:Array<String>,
		body:Array<String>,
		args:Array<IrVar>,
		depth:Int,
		?cls:IrClassDecl,
		?f:SwiftMethodEntry
	):Array<String> {
		var out = head.copy();
		var shadowArgs:Array<IrVar> = [];
		var mod = cls != null ? moduleOf(cls.fullName) : "";
		var ai = 0;
		while (ai < args.length) {
			var a = args[ai];
			var isInout = cls != null && f != null && inoutParams.isMutatingParam(mod, cls.name, f.field.name, a.name, ai);
			if (!isInout) {
				shadowArgs.push(a);
			}
			ai = ai + 1;
		}
		var shadows = exprHooks.shadowMutatedParams(shadowArgs, depth);
		var si = 0;
		while (si < shadows.length) {
			if (body.indexOf(shadows[si]) < 0) {
				out.push(shadows[si]);
			}
			si = si + 1;
		}
		var bi = 0;
		while (bi < body.length) {
			out.push(body[bi]);
			bi = bi + 1;
		}
		return out;
	}

	function funcDecl(module:String, cls:IrClassDecl, f:SwiftMethodEntry):Array<String> {
		if (f.field.name == "new") {
			reserveArgNames(f.func.args);
			var isEx = PolicyQueries.exceptionDepth(cls, view.symtab) >= 1;
			var body = exprHooks.constructorBody(cls, cls.name, f.field, f.func, isEx);
			var ctorThrows = fallibility.isThrowing(module, cls.name, "new", false) ? " throws" : "";
			var initParams = paramList(cls, f, 0, true, true);
			var out = withParamShadows(["    public init" + initParams + ctorThrows + " {"], body, f.func.args, 2, cls, f);
			out.push("    }");
			return out;
		}
		reserveArgNames(f.func.args);
		exprHooks.scanUnusedLocals(f.func.body, cls.name + "." + f.field.name);
		var resultRet = SwiftType.stdResultParams(f.func.retTy, view.symtab);
		var ret = resultRet != null ? types.of(resultRet.ok) : types.of(f.func.retTy);
		var stat = f.isStatic ? "static " : "";
		var throwsStr = (resultRet != null
			|| fallibility.isThrowing(module, cls.name, f.field.name, f.isStatic)
			|| (f.func.body != null && exprHooks.containsThrowingCall(f.func.body))) ? " throws" : "";
		var methodParams = collectMethodTypeParams(cls, f.func);
		var genericStr = methodGenericSignature(f.func, methodParams);
		var body = decodeBoundaryBody(cls, f, 2);
		var vis = isInterfaceMethod(cls, f) ? "public " : grantedVis(f.field.isPublic, f.field.meta, cls, f.field.ty, f.func.retTy);
		var head = "    " + vis + stat + "func " + SwiftNameEscape.escape(f.field.name) + genericStr + paramList(cls, f) + throwsStr + " -> " + ret + " {";
		var assetPayload = extractAssetStringPayload(cls, f.field, f.func);
		if (assetPayload != null) {
			var assetIndex = emittedAssets.length;
			var stem = cls.name + "__asset_" + Std.string(assetIndex);
			var fileName = stem + ".txt";
			emittedAssets.push({path: "Resources/" + fileName, content: assetPayload});
			imports.foundation();
			var returnExpr = ret == "[UInt16]" ? "Array(data.utf16)" : "data";
			return [
				head,
				'        guard let url = Bundle.main.url(forResource: "' + stem + '", withExtension: "txt"),',
				'              let data = try? String(contentsOf: url, encoding: .utf8) else {',
				'            fatalError("missing asset: ' + fileName + '")',
				'        }',
				'        return ' + returnExpr,
				"    }"
			];
		}
		var out = withParamShadows([head], body, f.func.args, 2, cls, f);
		out.push("    }");
		return out;
	}

	static function unwrapMetaOne(e:IrExpr):Null<IrExpr> {
		return switch (e.kind) {
			case EMeta(_, inner): inner;
			case _: null;
		};
	}

	static function extractAssetStringPayload(cls:IrClassDecl, f:IrField, func:IrFunc):Null<String> {
		if (!IrView.hasMeta(cls.meta, ":asset") || !f.isStatic || func.body == null) {
			return null;
		}
		var body = func.body;
		while (true) {
			var next = unwrapMetaOne(body);
			if (next == null) {
				break;
			}
			body = next;
		}
		var retExpr:Null<IrExpr> = switch (body.kind) {
			case EReturn(v): v;
			case EBlock(stmts) if (stmts.length == 1):
				var s = stmts[0];
				while (true) {
					var nextS = unwrapMetaOne(s);
					if (nextS == null) {
						break;
					}
					s = nextS;
				}
				switch (s.kind) {
					case EReturn(v): v;
					case _: null;
				}
			case _: null;
		};
		if (retExpr == null) {
			return null;
		}
		var cur = retExpr;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: break;
			}
		}
		return switch (cur.kind) {
			case EConst(ICString(s)): s;
			case _: null;
		};
	}

	function extractedFuncDecl(module:String, cls:IrClassDecl, f:SwiftMethodEntry):Array<String> {
		reserveArgNames(f.func.args);
		var isExtension = IrView.hasMeta(f.field.meta, ":extension");
		var firstArg = isExtension ? 1 : 0;
		var resultRet = SwiftType.stdResultParams(f.func.retTy, view.symtab);
		var ret = resultRet != null ? types.of(resultRet.ok) : types.of(f.func.retTy);
		var throwsStr = (resultRet != null
			|| fallibility.isThrowing(module, cls.name, f.field.name, true)
			|| (f.func.body != null && exprHooks.containsThrowingCall(f.func.body))) ? " throws" : "";
		var methodParams = collectMethodTypeParams(cls, f.func);
		var genericStr = methodGenericSignature(f.func, methodParams);
		var vis = grantedVis(f.field.isPublic, f.field.meta, cls, f.field.ty, f.func.retTy);
		var receiverType = (isExtension && f.func.args.length > 0) ? types.of(f.func.args[0].ty) : "";
		var methodIndent = isExtension ? "    " : "";
		var external = SwiftInterop.externalName(f.field, ctx);
		var renderedName = external == null ? SwiftNameEscape.escape(f.field.name) : external;
		var head = methodIndent + vis + "func " + renderedName + genericStr + paramList(cls, f, firstArg) + throwsStr + " -> " + ret + " {";
		if (isExtension && f.func.args.length > 0) {
			exprHooks.bindLocalName(f.func.args[0], "self");
		}
		var body = decodeBoundaryBody(cls, f, isExtension ? 2 : 1);
		var method = withParamShadows([head], body, f.func.args, isExtension ? 2 : 1);
		method.push(methodIndent + "}");
		if (isExtension) {
			var wrapped:Array<String> = ["extension " + receiverType + " {"];
			var i = 0;
			while (i < method.length) {
				wrapped.push(method[i]);
				i = i + 1;
			}
			wrapped.push("}");
			return wrapped;
		}
		return method;
	}

	function paramList(cls:IrClassDecl, f:SwiftMethodEntry, start:Int = 0, allowDefaults:Bool = true, inferFactoryDefaults:Bool = false):String {
		var module = moduleOf(cls.fullName);
		var parts:Array<String> = [];
		var i = start;
		while (i < f.func.args.length) {
			var a = f.func.args[i];
			var decision = SwiftParameterPlan.forArgument(cls, f.field.name, a.name, i, a.ty, view, defaultArgs, allowDefaults);
			var escaping = switch (IrQueries.follow(a.ty, view.symtab)) {
				case TFn(_, _): "@escaping ";
				case _: "";
			};
			var paramTypeText = types.of(decision.parameterType);
			if (SwiftArrayBoundary.isReadOnlyArray(decision.parameterType, view.symtab) || StringTools.startsWith(paramTypeText, "ReadOnlyArray<")) {
				imports.runtime("ReadOnlyArray");
			}
			if (!StringTools.endsWith(paramTypeText, "?") && paramTypeText != "Any" && f.func.body != null && paramComparedWithNull(f.func.body, a.id)) {
				paramTypeText = paramTypeText + "?";
			}
			var isArgOptional = switch (IrQueries.follow(f.field.ty, view.symtab)) {
				case TFn(fnArgs, _): i < fnArgs.length && fnArgs[i].isOptional;
				case _: false;
			};
			var defaultText = switch (decision.defaultMode) {
				case NoParameterDefault:
					if (allowDefaults && isArgOptional && StringTools.endsWith(paramTypeText, "?")) {
						" = nil";
					} else if (allowDefaults && inferFactoryDefaults && !StringTools.endsWith(paramTypeText, "?")) {
						var inferred = inferFactoryCtorDefault(cls, a.name, i, f.func.args.length);
						inferred != null ? " = " + inferred : "";
					} else {
						"";
					}
				case OptionalNilBodyDefault: " = nil";
				case NativeValueDefault:
					decision.defaultValue != null ? " = " + SwiftParameterPlan.defaultValueText(decision.defaultValue, types.of) : "";
			};
			var escName = SwiftNameEscape.escape(a.name);
			if (inoutParams.isMutatingParam(module, cls.name, f.field.name, a.name, i)) {
				if (decision.defaultValue != null) {
					ctx.error("inout parameter cannot have a default value: " + a.name, f.field.span);
				}
				parts.push("_ " + escName + ": inout " + escaping + paramTypeText);
			} else {
				parts.push("_ " + escName + ": " + escaping + paramTypeText + defaultText);
			}
			i = i + 1;
		}
		return "(" + parts.join(", ") + ")";
	}

	function inferFactoryCtorDefault(cls:IrClassDecl, argName:String, argIndex:Int, argCount:Int):Null<String> {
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

	public static function paramComparedWithNull(body:Null<IrExpr>, varId:Int):Bool {
		if (body == null) return false;
		var found = false;
		function isTargetLocal(e:IrExpr):Bool {
			var cur = e;
			while (true) {
				switch (cur.kind) {
					case EMeta(_, inner): cur = inner;
					case _: break;
				}
			}
			return switch (cur.kind) {
				case ELocal(v): v.id == varId;
				case _: false;
			};
		}
		function isNullLit(e:IrExpr):Bool {
			var cur = e;
			while (true) {
				switch (cur.kind) {
					case EMeta(_, inner): cur = inner;
					case _: break;
				}
			}
			return switch (cur.kind) {
				case EConst(ICNull): true;
				case _: false;
			};
		}
		function walk(e:IrExpr):Void {
			if (found || e == null) return;
			switch (e.kind) {
				case EBinOp(op, lhs, rhs) if (op == BOEq || op == BONotEq):
					if ((isTargetLocal(lhs) && isNullLit(rhs)) || (isNullLit(lhs) && isTargetLocal(rhs))) {
						found = true;
						return;
					}
					walk(lhs); walk(rhs);
				case EBlock(stmts): for (s in stmts) walk(s);
				case EVar(_, init) if (init != null): walk(init);
				case EIf(c, t, el): walk(c); walk(t); if (el != null) walk(el);
				case EWhile(c, b, _): walk(c); walk(b);
				case ERangeFor(_, s, en, b): walk(s); walk(en); walk(b);
				case ESwitch(subj, cases, def, _):
					walk(subj);
					for (cs in cases) walk(cs.body);
					if (def != null) walk(def);
				case ETry(b, catches):
					walk(b);
					for (ct in catches) walk(ct.body);
				case ECall(callee, args):
					walk(callee);
					for (a in args) walk(a);
				case EBinOp(_, lhs, rhs): walk(lhs); walk(rhs);
				case EUnOp(_, _, op): walk(op);
				case EReturn(v) if (v != null): walk(v);
				case EMeta(_, inner): walk(inner);
				case _:
			}
		}
		walk(body);
		return found;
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
									for (na in newArgs) {
										var fallback = matchNullFallbackExpr(unwrapDeclMeta(na), argName);
										if (fallback != null) {
											return fallback;
										}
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

	function matchNullFallbackExpr(e:IrExpr, argName:String):Null<String> {
		return switch (e.kind) {
			case EIf(cond, thenE, elseE) if (elseE != null):
				var c = unwrapDeclMeta(cond);
				switch (c.kind) {
					case EBinOp(BOEq, l, r):
						if (isLocalNamed(l, argName) && isNullConst(r) && isLocalNamed(elseE, argName) && isSafeCtorDefaultExpr(thenE)) {
							exprHooks.rawExpression(unwrapDeclMeta(thenE));
						} else if (isNullConst(l) && isLocalNamed(r, argName) && isLocalNamed(elseE, argName) && isSafeCtorDefaultExpr(thenE)) {
							exprHooks.rawExpression(unwrapDeclMeta(thenE));
						} else {
							null;
						}
					case EBinOp(BONotEq, l, r):
						if (isLocalNamed(l, argName) && isNullConst(r) && isLocalNamed(thenE, argName) && isSafeCtorDefaultExpr(elseE)) {
							exprHooks.rawExpression(unwrapDeclMeta(elseE));
						} else if (isNullConst(l) && isLocalNamed(r, argName) && isLocalNamed(thenE, argName) && isSafeCtorDefaultExpr(elseE)) {
							exprHooks.rawExpression(unwrapDeclMeta(elseE));
						} else {
							null;
						}
					case _: null;
				}
			case _: null;
		};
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

	function decodeBoundaryBody(cls:IrClassDecl, f:SwiftMethodEntry, depth:Int):Array<String> {
		var boundary = SwiftArrayBoundary.isReadOnlyArray(f.func.retTy, view.symtab);
		exprHooks.setDecodeBoundary(boundary);
		var body = exprHooks.functionBody(cls, f.field, f.func, depth);
		exprHooks.setDecodeBoundary(false);
		return body;
	}

	function collectMethodTypeParams(cls:IrClassDecl, func:IrFunc):Array<String> {
		var skip:Array<String> = [];
		var ci = 0;
		while (ci < cls.typeParams.length) {
			skip.push(cls.typeParams[ci].name);
			ci = ci + 1;
		}
		var found:Array<String> = [];
		collectTypeParamsInto(func.retTy, skip, found);
		var ai = 0;
		while (ai < func.args.length) {
			collectTypeParamsInto(func.args[ai].ty, skip, found);
			ai = ai + 1;
		}
		return found;
	}

	function collectTypeParamsInto(t:Null<IrType>, skip:Array<String>, found:Array<String>):Void {
		if (t == null) {
			return;
		}
		switch (t) {
			case TParam(info):
				if (skip.indexOf(info.name) < 0 && found.indexOf(info.name) < 0) {
					found.push(info.name);
				}
			case TNull(inner):
				collectTypeParamsInto(inner, skip, found);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TTypedef(_, _, params, _):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsInto(params[i], skip, found);
					i = i + 1;
				}
			case TAbstract(_, params, _):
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
			case _:
		}
	}

	function methodGenericSignature(func:IrFunc, methodParams:Array<String>):String {
		if (methodParams.length == 0) {
			return "";
		}
		var compared:Array<String> = [];
		if (func.body != null) {
			scanGenericEquality(func.body, methodParams, compared, view.symtab);
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < methodParams.length) {
			var p = methodParams[i];
			parts.push(compared.indexOf(p) >= 0 ? p + ": Equatable" : p);
			i = i + 1;
		}
		return "<" + parts.join(", ") + ">";
	}

	static function scanGenericEquality(e:IrExpr, methodParams:Array<String>, compared:Array<String>, symtab:IrSymtab):Void {
		switch (e.kind) {
			case EBinOp(BOEq | BONotEq, lhs, rhs):
				var lName = strippedTypeParamName(lhs, symtab);
				if (lName != null && methodParams.indexOf(lName) >= 0 && compared.indexOf(lName) < 0) {
					compared.push(lName);
				}
				var rName = strippedTypeParamName(rhs, symtab);
				if (rName != null && methodParams.indexOf(rName) >= 0 && compared.indexOf(rName) < 0) {
					compared.push(rName);
				}
				scanGenericEquality(lhs, methodParams, compared, symtab);
				scanGenericEquality(rhs, methodParams, compared, symtab);
			case EBinOp(_, lhs, rhs):
				scanGenericEquality(lhs, methodParams, compared, symtab);
				scanGenericEquality(rhs, methodParams, compared, symtab);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					scanGenericEquality(stmts[i], methodParams, compared, symtab);
					i = i + 1;
				}
			case EIf(cond, thenBranch, elseBranch):
				scanGenericEquality(cond, methodParams, compared, symtab);
				scanGenericEquality(thenBranch, methodParams, compared, symtab);
				if (elseBranch != null) scanGenericEquality(elseBranch, methodParams, compared, symtab);
			case ECall(fn, args):
				scanGenericEquality(fn, methodParams, compared, symtab);
				var i = 0;
				while (i < args.length) {
					scanGenericEquality(args[i], methodParams, compared, symtab);
					i = i + 1;
				}
			case EReturn(value):
				if (value != null) scanGenericEquality(value, methodParams, compared, symtab);
			case EVar(_, init):
				if (init != null) scanGenericEquality(init, methodParams, compared, symtab);
			case EWhile(cond, body, _):
				scanGenericEquality(cond, methodParams, compared, symtab);
				scanGenericEquality(body, methodParams, compared, symtab);
			case ERangeFor(_, s, en, body):
				scanGenericEquality(s, methodParams, compared, symtab);
				scanGenericEquality(en, methodParams, compared, symtab);
				scanGenericEquality(body, methodParams, compared, symtab);
			case ECast(inner, _, _) | EMeta(_, inner) | EUnOp(_, _, inner):
				scanGenericEquality(inner, methodParams, compared, symtab);
			case _:
		}
	}

	static function strippedTypeParamName(e:IrExpr, symtab:IrSymtab):Null<String> {
		var cur = SwiftInoutParams.stripWrap(e);
		return switch (IrQueries.follow(cur.ty, symtab)) {
			case TParam(info): info.name;
			case _: null;
		};
	}

	// ------------------------------------------------------------------
	// Variant enums (features/01)
	// ------------------------------------------------------------------

	public function enumDecl(en:IrEnumDecl):String {
		if (en.fullName == "std.UStringFault" && en.ctors.length == 0) {
			return [
				"public enum UStringFault: Equatable {",
				"    case invalidCodePoint(Int32)",
				"}"
			].join("\n");
		}
		if (en.fullName == "std.FsError" && en.ctors.length == 0) {
			return [
				"public enum FsError: Equatable {",
				"    case notFound(operation: [UInt16], path: [UInt16], nativeDetail: [UInt16])",
				"    case notDirectory(operation: [UInt16], path: [UInt16], nativeDetail: [UInt16])",
				"    case permissionDenied(operation: [UInt16], path: [UInt16], nativeDetail: [UInt16])",
				"    case alreadyExists(operation: [UInt16], path: [UInt16], nativeDetail: [UInt16])",
				"    case invalidInput(operation: [UInt16], path: [UInt16], nativeDetail: [UInt16])",
				"    case isDirectory(operation: [UInt16], path: [UInt16], nativeDetail: [UInt16])",
				"    case unavailable(operation: [UInt16], path: [UInt16])",
				"    case other(operation: [UInt16], path: [UInt16], nativeDetail: [UInt16])",
				"}"
			].join("\n");
		}
		var sorted = en.ctors.copy();
		sortCtorsByIndex(sorted);
		var isValueEnum = true;
		var ci = 0;
		while (ci < sorted.length) {
			if (sorted[ci].args.length > 0) {
				isValueEnum = false;
				break;
			}
			ci = ci + 1;
		}
		if (isValueEnum) {
			var emittedEnumName = SwiftType.resolveTypeName(en.fullName);
			if (sorted.length == 0) {
				var emptyLines:Array<String> = [
					"public enum " + emittedEnumName + ": Equatable {",
					"}",
					"",
					"public func compare" + emittedEnumName + "(_ a: " + emittedEnumName + ", _ b: " + emittedEnumName + ") -> Int32 {",
					"    return 0",
					"}"
				];
				return emptyLines.join("\n");
			}
			var lines:Array<String> = ["public enum " + emittedEnumName + ": String, CaseIterable, Equatable, CustomStringConvertible {"];
			ci = 0;
			while (ci < sorted.length) {
				lines.push('    case ' + SwiftNameEscape.escape(lowerFirst(sorted[ci].name)) + ' = "' + sorted[ci].name + '"');
				ci = ci + 1;
			}
			lines.push("    public var description: String { return self.rawValue }");
			lines.push("}");
			lines.push("");
			lines.push("public func compare" + emittedEnumName + "(_ a: " + emittedEnumName + ", _ b: " + emittedEnumName + ") -> Int32 {");
			lines.push("    if a == b { return 0; }");
			lines.push("    func rank(_ v: " + emittedEnumName + ") -> Int32 {");
			lines.push("        switch v {");
			ci = 0;
			while (ci < sorted.length) {
				lines.push("        case ." + SwiftNameEscape.escape(lowerFirst(sorted[ci].name)) + ": return " + Std.string(sorted[ci].index));
				ci = ci + 1;
			}
			lines.push("        }");
			lines.push("    }");
			lines.push("    return rank(a) - rank(b)");
			lines.push("}");
			return lines.join("\n");
		}

		var equatable = enumSupportsEquatable(en, [], view.symtab);
		var indirect = enumNeedsIndirect(en, view.symtab);
		var genParams = "";
		if (en.typeParams.length > 0) {
			var gnames:Array<String> = [];
			var gi = 0;
			while (gi < en.typeParams.length) {
				gnames.push(en.typeParams[gi].name);
				gi = gi + 1;
			}
			genParams = "<" + gnames.join(", ") + ">";
		}
		var lines:Array<String> = [
			"public " + (indirect ? "indirect " : "") + "enum " + en.name + genParams + (equatable ? ": Equatable {" : " {")
		];
		ci = 0;
		while (ci < sorted.length) {
			var ctor = sorted[ci];
			var caseName = SwiftNameEscape.escape(lowerFirst(ctor.name));
			if (ctor.args.length == 0) {
				lines.push("    case " + caseName);
			} else {
				var payloads:Array<String> = [];
				var ai = 0;
				while (ai < ctor.args.length) {
					payloads.push(SwiftNameEscape.escape(ctor.args[ai].name) + ": " + types.of(ctor.args[ai].ty));
					ai = ai + 1;
				}
				lines.push("    case " + caseName + "(" + payloads.join(", ") + ")");
			}
			ci = ci + 1;
		}
		lines.push("}");
		return lines.join("\n");
	}

	public static function enumNeedsIndirect(en:IrEnumDecl, symtab:IrSymtab):Bool {
		var targetKey = en.fullName;
		var visiting:Array<String> = [];
		function reaches(t:IrType):Bool {
			return switch (IrQueries.follow(t, symtab)) {
				case TEnum(fullName, params):
					if (fullName == targetKey) {
						return true;
					}
					if (visiting.indexOf(fullName) >= 0) {
						return false;
					}
					visiting.push(fullName);
					var other = symtab.findEnum(fullName);
					if (other != null) {
						var ci = 0;
						while (ci < other.ctors.length) {
							var ai = 0;
							while (ai < other.ctors[ci].args.length) {
								if (reaches(other.ctors[ci].args[ai].ty)) {
									visiting.remove(fullName);
									return true;
								}
								ai = ai + 1;
							}
							ci = ci + 1;
						}
					}
					visiting.remove(fullName);
					var pi = 0;
					while (pi < params.length) {
						if (reaches(params[pi])) {
							return true;
						}
						pi = pi + 1;
					}
					false;
				case TNull(inner):
					reaches(inner);
				case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
					reaches(params[0]);
				case TAnon(_, fields):
					var fi = 0;
					while (fi < fields.length) {
						if (reaches(fields[fi].ty)) {
							return true;
						}
						fi = fi + 1;
					}
					false;
				case _:
					false;
			};
		}
		var ci = 0;
		while (ci < en.ctors.length) {
			var ai = 0;
			while (ai < en.ctors[ci].args.length) {
				if (reaches(en.ctors[ci].args[ai].ty)) {
					return true;
				}
				ai = ai + 1;
			}
			ci = ci + 1;
		}
		return false;
	}

	public static function recordFieldsSupportEquatable(fields:Array<IrAnonField>, seen:Array<String>, symtab:IrSymtab):Bool {
		var i = 0;
		while (i < fields.length) {
			if (!fieldTypeSupportsEquatable(fields[i].ty, seen, symtab)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	public static function enumSupportsEquatable(en:IrEnumDecl, seen:Array<String>, symtab:IrSymtab):Bool {
		if (seen.indexOf(en.fullName) >= 0) {
			return true;
		}
		var next = seen.concat([en.fullName]);
		var ci = 0;
		while (ci < en.ctors.length) {
			var ai = 0;
			while (ai < en.ctors[ci].args.length) {
				if (!fieldTypeSupportsEquatable(en.ctors[ci].args[ai].ty, next, symtab)) {
					return false;
				}
				ai = ai + 1;
			}
			ci = ci + 1;
		}
		return true;
	}

	public static function fieldTypeSupportsEquatable(t:Null<IrType>, seen:Array<String>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TInt(_) | TFloat(_) | TBool | TString:
				true;
			case TNull(inner):
				fieldTypeSupportsEquatable(inner, seen, symtab);
			case TAbstract(fullName, params, _):
				switch (fullName) {
					case "Int" | "StdTypes.Int" | "Float" | "StdTypes.Float" | "Bool" | "StdTypes.Bool": true;
					case "Null" | "StdTypes.Null" if (params.length == 1): fieldTypeSupportsEquatable(params[0], seen, symtab);
					case _: false;
				}
			case TClass(fullName, params):
				if (fullName == "String") {
					true;
				} else if (fullName == "Array" && params.length == 1) {
					fieldTypeSupportsEquatable(params[0], seen, symtab);
				} else {
					var cls = symtab.findClass(fullName);
					if (cls == null || !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						false;
					} else {
						switch (SwiftComparisonPlan.selectSchema(cls, OptionalEqualityCapability, symtab)) {
							case SwiftComparisonPlanReady(_): true;
							case _: false;
						}
					}
				}
			case TEnum(fullName, _):
				var en = symtab.findEnum(fullName);
				en != null && enumSupportsEquatable(en, seen, symtab);
			case TAnon(_, fields):
				recordFieldsSupportEquatable(fields, seen, symtab);
			case _:
				false;
		};
	}

	// ------------------------------------------------------------------
	// Record typedefs (features/03, features/18)
	// ------------------------------------------------------------------

	public function typedefDecl(def:IrTypedefDecl):String {
		var emittedName = SwiftType.resolveTypeName(def.fullName);
		switch (IrQueries.follow(def.target, view.symtab)) {
			case TAnon(_, fields):
				var sig = structureSignature(fields);
				var existing = findStructTypedef(sig);
				if (existing != null && existing.fullName != def.fullName) {
					var existingName = SwiftType.resolveTypeName(existing.fullName);
					if (existingName == emittedName) {
						return "";
					}
					return "public typealias " + emittedName + " = " + existingName;
				}
				var sorted = fields.copy();
				sortAnonFields(sorted);
				var isEq = recordFieldsSupportEquatable(sorted, [], view.symtab);
				var equatable = isEq ? ": Equatable" : "";
				var lines:Array<String> = ["public final class " + emittedName + equatable + " {"];
				var fi = 0;
				while (fi < sorted.length) {
					var f = sorted[fi];
					lines.push("    public var " + SwiftNameEscape.escape(f.name) + ": " + types.of(f.ty));
					fi = fi + 1;
				}
				var initArgs:Array<String> = [];
				fi = 0;
				while (fi < sorted.length) {
					var f = sorted[fi];
					var escaping = switch (IrQueries.follow(f.ty, view.symtab)) {
						case TFn(_, _): "@escaping ";
						case _: "";
					};
					initArgs.push(SwiftNameEscape.escape(f.name) + ": " + escaping + types.of(f.ty));
					fi = fi + 1;
				}
				lines.push("    public init(" + initArgs.join(", ") + ") {");
				fi = 0;
				while (fi < sorted.length) {
					var esc = SwiftNameEscape.escape(sorted[fi].name);
					lines.push("        self." + esc + " = " + esc);
					fi = fi + 1;
				}
				lines.push("    }");
				if (isEq) {
					var eqParts:Array<String> = [];
					fi = 0;
					while (fi < sorted.length) {
						var esc = SwiftNameEscape.escape(sorted[fi].name);
						eqParts.push("lhs." + esc + " == rhs." + esc);
						fi = fi + 1;
					}
					var eqBody = eqParts.length > 0 ? eqParts.join(" && ") : "true";
					lines.push("    public static func == (lhs: " + emittedName + ", rhs: " + emittedName + ") -> Bool {");
					lines.push("        return " + eqBody);
					lines.push("    }");
				}
				lines.push("}");
				if (isStructKeyCandidate(sorted)) {
					return lines.join("\n") + "\n\n" + comparatorDecl(def, sorted);
				}
				return lines.join("\n");
			case TFn(_, _):
				return "public typealias " + emittedName + " = " + types.of(def.target);
			case _:
				ctx.error("typedef alias has no lowering; name the structure instead", def.span);
				return "";
		}
	}

	function comparatorDecl(def:IrTypedefDecl, fields:Array<IrAnonField>):String {
		var emittedName = SwiftType.resolveTypeName(def.fullName);
		var lines:Array<String> = [
			"public func compare" + emittedName + "(_ a: " + emittedName + ", _ b: " + emittedName + ") -> Int32 {"
		];
		var fi = 0;
		while (fi < fields.length) {
			var f = fields[fi];
			switch (IrQueries.follow(f.ty, view.symtab)) {
				case TInt(_):
					lines.push("    if a." + f.name + " != b." + f.name + " {");
					lines.push("        return a." + f.name + " - b." + f.name);
					lines.push("    }");
				case TBool:
					lines.push("    if a." + f.name + " != b." + f.name + " {");
					lines.push("        return a." + f.name + " ? 1 : -1");
					lines.push("    }");
				case TString | TClass("String", _):
					lines.push("    if a." + f.name + " != b." + f.name + " {");
					lines.push("        return compareUnitOrder(a." + f.name + ", b." + f.name + ")");
					lines.push("    }");
				case _:
					switch (f.ty) {
						case TTypedef(_, fullName, _, _):
							var orderName = "order" + upperFirst(f.name);
							var innerName = SwiftType.shortNameOf(fullName);
							lines.push("    let " + orderName + " = compare" + innerName + "(a." + f.name + ", b." + f.name + ")");
							lines.push("    if " + orderName + " != 0 {");
							lines.push("        return " + orderName);
							lines.push("    }");
						case _:
					}
			}
			fi = fi + 1;
		}
		lines.push("    return 0");
		lines.push("}");
		return lines.join("\n");
	}

	function isStructKeyCandidate(fields:Array<IrAnonField>):Bool {
		if (fields.length == 0) {
			return false;
		}
		var i = 0;
		while (i < fields.length) {
			if (!isFieldKeyCandidate(fields[i].ty)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function isFieldKeyCandidate(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TInt(_) | TBool | TString: true;
			case TClass("String", _): true;
			case TTypedef(_, _, _, _):
				switch (IrQueries.follow(t, view.symtab)) {
					case TAnon(_, innerFields): isStructKeyCandidate(innerFields);
					case _: false;
				}
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Helpers
	// ------------------------------------------------------------------

	function reserveArgNames(args:Array<IrVar>):Void {
		var i = 0;
		while (i < args.length) {
			exprHooks.reserveName(args[i].name);
			i = i + 1;
		}
	}

	function isInterfaceMethod(cls:IrClassDecl, f:SwiftMethodEntry):Bool {
		var ii = 0;
		while (ii < cls.interfaces.length) {
			var ifaceName = switch (cls.interfaces[ii]) {
				case TInterface(fullName, _) | TClass(fullName, _): fullName;
				case _: null;
			};
			if (ifaceName != null) {
				var ifaceCls = view.getClass(ifaceName);
				if (ifaceCls != null) {
					var fi = 0;
					while (fi < ifaceCls.fields.length) {
						if (ifaceCls.fields[fi].name == f.field.name) {
							return true;
						}
						fi = fi + 1;
					}
				}
			}
			ii = ii + 1;
		}
		return false;
	}

	static function isStaticsOnly(varFields:Array<SwiftVarEntry>, funcFields:Array<SwiftMethodEntry>):Bool {
		var vi = 0;
		while (vi < varFields.length) {
			if (!varFields[vi].isStatic) {
				return false;
			}
			vi = vi + 1;
		}
		var fi = 0;
		while (fi < funcFields.length) {
			if (!funcFields[fi].isStatic) {
				return false;
			}
			fi = fi + 1;
		}
		return true;
	}

	static function hasInstanceMethodNamed(cls:IrClassDecl, methodName:String):Bool {
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			if (!f.isStatic && f.name == methodName) {
				switch (f.kind) {
					case IFKMethod(_): return true;
					case _:
				}
			}
			i = i + 1;
		}
		return false;
	}

	static function isGetterOnlyProperty(cls:IrClassDecl, field:IrField):Bool {
		return IrView.hasMeta(field.meta, ":isVar") == false
			&& hasInstanceMethodNamed(cls, "get_" + field.name)
			&& !hasInstanceMethodNamed(cls, "set_" + field.name);
	}

	static function constructorSelfCallFields(funcFields:Array<SwiftMethodEntry>):Array<String> {
		var result:Array<String> = [];
		var fi = 0;
		while (fi < funcFields.length) {
			var f = funcFields[fi];
			if (f.field.name == "new" && f.func.body != null) {
				var selfCallSeen = false;
				var stmts = switch (f.func.body.kind) {
					case EBlock(s): s;
					case _: [f.func.body];
				};
				var si = 0;
				while (si < stmts.length) {
					if (containsConstructorSelfMethodCall(stmts[si])) {
						selfCallSeen = true;
					}
					if (selfCallSeen) {
						collectAssignedInstanceFields(stmts[si], result);
					}
					si = si + 1;
				}
			}
			fi = fi + 1;
		}
		return result;
	}

	static function containsConstructorSelfMethodCall(e:IrExpr):Bool {
		return switch (e.kind) {
			case ECall({kind: EField({kind: EConst(ICThis)}, _, false)}, _):
				true;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (containsConstructorSelfMethodCall(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case EIf(cond, t, el):
				containsConstructorSelfMethodCall(cond)
				|| containsConstructorSelfMethodCall(t)
				|| (el != null && containsConstructorSelfMethodCall(el));
			case EWhile(cond, body, _):
				containsConstructorSelfMethodCall(cond)
				|| containsConstructorSelfMethodCall(body);
			case ERangeFor(_, start, end, body):
				containsConstructorSelfMethodCall(start)
				|| containsConstructorSelfMethodCall(end)
				|| containsConstructorSelfMethodCall(body);
			case EVar(_, init):
				init != null && containsConstructorSelfMethodCall(init);
			case EBinOp(_, l, r):
				containsConstructorSelfMethodCall(l) || containsConstructorSelfMethodCall(r);
			case ECall(fn, args):
				if (containsConstructorSelfMethodCall(fn)) return true;
				var i = 0;
				while (i < args.length) {
					if (containsConstructorSelfMethodCall(args[i])) return true;
					i = i + 1;
				}
				false;
			case _:
				false;
		};
	}

	static function collectAssignedInstanceFields(e:IrExpr, out:Array<String>):Void {
		switch (e.kind) {
			case EBinOp(BOAssign | BOAssignOp(_), {kind: EField({kind: EConst(ICThis)}, fieldName, false)}, rhs):
				if (out.indexOf(fieldName) < 0) {
					out.push(fieldName);
				}
				collectAssignedInstanceFields(rhs, out);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					collectAssignedInstanceFields(stmts[i], out);
					i = i + 1;
				}
			case EIf(_, t, el):
				collectAssignedInstanceFields(t, out);
				if (el != null) collectAssignedInstanceFields(el, out);
			case EWhile(_, body, _):
				collectAssignedInstanceFields(body, out);
			case ERangeFor(_, _, _, body):
				collectAssignedInstanceFields(body, out);
			case _:
		}
	}

	static function findMethod(funcFields:Array<SwiftMethodEntry>, name:String):Null<SwiftMethodEntry> {
		var i = 0;
		while (i < funcFields.length) {
			if (funcFields[i].field.name == name) {
				return funcFields[i];
			}
			i = i + 1;
		}
		return null;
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

	static function moduleOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(0, dot);
	}

	static function sortCtorsByIndex(items:Array<IrEnumCtor>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b].index > cur.index) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}

	static function sortAnonFields(items:Array<IrAnonField>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b].name > cur.name) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}
}

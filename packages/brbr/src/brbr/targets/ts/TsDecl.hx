package brbr.targets.ts;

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
import brbr.passes.EnumQueryPass;
import brbr.passes.ExprNorm;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;

/**
 * Callback interface supplied by Wave 1B's TsExpr so TsDecl compiles
 * standalone in Wave 1A with zero dependencies on an unmigrated TsExpr.
 */
typedef TsExprHooks = {
	rawExpression:IrExpr->String,
	topLevelStatements:IrExpr->String,
	functionBody:(IrClassDecl, IrField, IrFunc)->Array<String>,
	constructorBody:(IrClassDecl, String, IrField, IrFunc, Bool)->Array<String>,
	valueTypeConstructorBody:(IrClassDecl, IrField, IrFunc)->Array<String>,
	valueTypeFunctionBody:(IrClassDecl, IrField, IrFunc, String)->Array<String>,
	setDecodeBoundary:Bool->Void,
	reserveName:String->Void,
	localName:IrVar->String,
	bindLocalName:(IrVar, String)->Void,
	readVarIds:IrExpr->Array<Int>,
	hasCrossClassPrivateAccess:(String, String, String)->Bool
}

typedef MethodEntry = {
	field:IrField,
	func:IrFunc
}

typedef VarEntry = {
	field:IrField,
	isStatic:Bool
}

typedef NameModulesEntry = {
	name:String,
	modules:Array<String>
}

typedef AssetEntry = {
	path:String,
	content:String
}

/**
 * Declaration lowering: classes, interfaces, value types, variant enums,
 * and record typedefs (features/14). One TsDecl instance owns the per-module
 * emission context (imports, types, expression hooks) so every declaration
 * in the same Haxe module is written to one TypeScript file with one import
 * block.
 */
class TsDecl {
	public final imports:TsImports;
	public final types:TsType;
	public final view:IrView;
	public final ctx:CompileContext;
	public final markedNames:TsMarkedNames;
	public final stringBufParams:TsStringBufParams;
	public final emittedAssets:Array<AssetEntry>;
	var usesFsAsset:Bool;

	final exprHooks:TsExprHooks;
	final defaultArgs:Null<DefaultArgPass>;
	final enumQueries:Null<EnumQueryPass>;

	public function new(
		selfModule:String,
		view:IrView,
		ctx:CompileContext,
		exprHooks:TsExprHooks,
		?markedNames:TsMarkedNames,
		?stringBufParams:TsStringBufParams,
		?externBindings:ExternBindings,
		?defaultArgs:DefaultArgPass,
		?enumQueries:EnumQueryPass,
		?packageSpecifierFn:String->Null<String>,
		?isTestModuleFn:String->Bool
	) {
		this.view = view;
		this.ctx = ctx;
		this.exprHooks = exprHooks;
		this.markedNames = markedNames != null ? markedNames : new TsMarkedNames();
		this.stringBufParams = stringBufParams != null ? stringBufParams : new TsStringBufParams();
		this.emittedAssets = [];
		this.usesFsAsset = false;
		this.defaultArgs = defaultArgs != null ? defaultArgs : DefaultArgPass.lastPass;
		this.enumQueries = enumQueries != null ? enumQueries : EnumQueryPass.lastPass;
		this.imports = new TsImports(selfModule, ctx, externBindings, packageSpecifierFn, isTestModuleFn);
		this.types = new TsType(imports, view, ctx);
	}

	public function renderImports():String {
		return imports.render();
	}

	/** The top-level std.Fs and @:asset helper declarations this module's calls registered. */
	public function renderFsHelpers():String {
		var existing = imports.renderFsHelpers();
		if (!usesFsAsset) {
			return existing;
		}
		var assetHelper =
			'import { readFileSync } from "node:fs";\n\n'
			+ "function fsAsset(name: string): string {\n"
			+ '  return readFileSync(new URL(name, import.meta.url), "utf8");\n'
			+ "}";
		return existing.length > 0 ? assetHelper + "\n\n" + existing : assetHelper;
	}

	public function renderTestImports(testOutputDir:String, mainOutputDir:String, testRunner:String):String {
		return imports.renderTestImports(testOutputDir, mainOutputDir, testRunner);
	}

	/** Whether this module references any runtime-package symbol. */
	public function usesRuntime():Bool {
		return imports.usesRuntime();
	}

	/** Whether this module references any test-entry runtime symbol. */
	public function usesRuntimeTest():Bool {
		return imports.usesRuntimeTest();
	}

	public function topLevelStatements(e:IrExpr):String {
		return exprHooks.topLevelStatements(e);
	}

	public function rawExpression(e:IrExpr):String {
		return exprHooks.rawExpression(e);
	}

	// ------------------------------------------------------------------
	// Classes & Interfaces
	// ------------------------------------------------------------------

	public function classDecl(moduleName:String, cls:IrClassDecl):String {
		imports.declareLocal(cls.name);
		var isInterface = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE);
		ExprNorm.validateSealedClass(cls, isInterface, ctx);
		ExprNorm.validateDataClassCtor(cls, ctx);

		var varFields:Array<VarEntry> = [];
		var funcFields:Array<MethodEntry> = [];
		collectClassMembers(cls, varFields, funcFields);

		if (isInterface) {
			var typeAliases:Array<String> = [];
			var members:Array<String> = [];
			var fi = 0;
			while (fi < funcFields.length) {
				var entry = funcFields[fi];
				var getterOnlyProp = interfaceGetterOnlyProperty(cls, entry.field);
				if (getterOnlyProp != null) {
					members.push('  readonly ${getterOnlyProp.name}: ${types.of(getterOnlyProp.ty)};');
					fi = fi + 1;
					continue;
				}
				var capName = entry.field.name.charAt(0).toUpperCase() + entry.field.name.substr(1);
				var aliasName = '${cls.name}${capName}Fn';
				var args = renderParamList(cls, entry.field, entry.func, true);
				var resultRet = TsType.stdResultParams(entry.func.retTy, view.symtab);
				var ret = resultRet != null ? types.of(resultRet.ok) : types.of(entry.func.retTy);
				typeAliases.push('export type $aliasName = ($args) => $ret;');
				members.push('  readonly ${entry.field.name}: $aliasName;');
				fi = fi + 1;
			}
			var lines:Array<String> = [];
			if (typeAliases.length > 0) {
				var ti = 0;
				while (ti < typeAliases.length) {
					lines.push(typeAliases[ti]);
					ti = ti + 1;
				}
				lines.push("");
			}
			lines.push('export interface ${cls.name} {');
			var mi = 0;
			while (mi < members.length) {
				lines.push(members[mi]);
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
			ctx.error("super class has no TypeScript lowering in the subset: " + parentPath, cls.span);
		}

		var extractedFuncs:Array<MethodEntry> = [];
		var ordinaryFuncs:Array<MethodEntry> = [];
		var fi = 0;
		while (fi < funcFields.length) {
			var m = funcFields[fi];
			if (TsMarkedNames.isMarked(m.field)) {
				extractedFuncs.push(m);
			} else if (!isInlineHelper(m.field)) {
				ordinaryFuncs.push(m);
			}
			fi = fi + 1;
		}

		var extractedVars:Array<VarEntry> = [];
		var remainingVars:Array<VarEntry> = [];
		var vi = 0;
		while (vi < varFields.length) {
			var v = varFields[vi];
			if (v.isStatic && TsMarkedNames.isTopLevel(v.field)) {
				extractedVars.push(v);
			} else {
				remainingVars.push(v);
			}
			vi = vi + 1;
		}

		var extractedParts:Array<String> = [];
		var efi = 0;
		while (efi < extractedFuncs.length) {
			extractedParts.push(extractedFuncDecl(moduleName, cls, extractedFuncs[efi].field, extractedFuncs[efi].func).join("\n"));
			efi = efi + 1;
		}
		var evi = 0;
		while (evi < extractedVars.length) {
			extractedParts.push(topLevelConstDecl(moduleName, cls, extractedVars[evi].field));
			evi = evi + 1;
		}

		if (remainingVars.length == 0 && ordinaryFuncs.length == 0) {
			return extractedParts.join("\n\n");
		}

		var hasComparator = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)
			&& TsType.canEmitDataClassComparator(cls, view.symtab);
		if (hasComparator) {
			imports.declareLocal("compare" + cls.name);
			prepareDataClassComparatorAliases(cls);
		}

		if (!imports.selfResident) {
			var rvi = 0;
			while (rvi < remainingVars.length) {
				registerTypeImports(remainingVars[rvi].field.ty);
				rvi = rvi + 1;
			}
			var rfi = 0;
			while (rfi < funcFields.length) {
				var m = funcFields[rfi];
				registerSignatureImports(m.func);
				if (m.func.body != null) {
					registerExprTypeImports(m.func.body);
				}
				rfi = rfi + 1;
			}
		}

		var tableLines:Array<String> = [];
		var tvi = 0;
		while (tvi < remainingVars.length) {
			var v = remainingVars[tvi];
			if (v.isStatic && isDataTableField(v.field)) {
				var table = view.getModuleDataTable(moduleName, v.field.name);
				if (table == null) {
					table = view.getDataTable(cls.fullName + "." + v.field.name);
				}
				if (table != null) {
					tableLines.push(renderDataTable(v.field.name, table));
				}
			}
			tvi = tvi + 1;
		}

		var lines:Array<String> = [];
		var ifaces:Array<String> = [];
		var ii = 0;
		while (ii < cls.interfaces.length) {
			switch (cls.interfaces[ii]) {
				case TInterface(fullName, _) | TClass(fullName, _):
					var ifaceMod = types.moduleOf(fullName);
					var ifaceShort = TsType.shortNameOf(fullName);
					imports.type(ifaceMod, ifaceShort);
					ifaces.push(ifaceShort);
				case _:
			}
			ii = ii + 1;
		}
		var ifaceStr = ifaces.length > 0 ? " implements " + ifaces.join(", ") : "";
		var classParamNames:Array<String> = [];
		var cpi = 0;
		while (cpi < cls.typeParams.length) {
			classParamNames.push(cls.typeParams[cpi].name);
			cpi = cpi + 1;
		}
		var classParams = classParamNames.length > 0 ? "<" + classParamNames.join(", ") + ">" : "";

		var extendsClause = "";
		if (depth == 1) {
			extendsClause = " extends Error";
		} else if (depth >= 2 && cls.superClass != null) {
			switch (cls.superClass) {
				case TClass(parentFullName, _):
					var parentMod = types.moduleOf(parentFullName);
					var parentShort = TsType.shortNameOf(parentFullName);
					extendsClause = " extends " + imports.valueName(parentMod, parentShort);
				case _:
			}
		}
		lines.push('export class ${cls.name}$classParams' + extendsClause + ifaceStr + " {");

		var storageCount = 0;
		var svi = 0;
		while (svi < remainingVars.length) {
			var v = remainingVars[svi];
			if (!isGetterOnlyProperty(cls, v.field)) {
				storageCount = storageCount + 1;
				var declLines = varDecl(moduleName, cls, v);
				var dli = 0;
				while (dli < declLines.length) {
					lines.push(declLines[dli]);
					dli = dli + 1;
				}
			}
			svi = svi + 1;
		}

		var sep = storageCount > 0 && ordinaryFuncs.length > 0;
		var ofi = 0;
		while (ofi < ordinaryFuncs.length) {
			var m = ordinaryFuncs[ofi];
			if (sep) {
				lines.push("");
			}
			sep = true;
			var accLines = accessorDeclFor(cls, m.field);
			var ali = 0;
			while (ali < accLines.length) {
				lines.push(accLines[ali]);
				ali = ali + 1;
			}
			var methodText = funcDecl(moduleName, cls, m.field, m.func);
			var splitLines = methodText.split("\n");
			var sli = 0;
			while (sli < splitLines.length) {
				lines.push(splitLines[sli]);
				sli = sli + 1;
			}
			ofi = ofi + 1;
		}

		lines.push("}");
		var prefix = tableLines.length > 0 ? tableLines.join("\n\n") + "\n\n" : "";
		var classPart = prefix + lines.join("\n");
		var comparator = hasComparator ? dataClassComparator(cls) : "";
		var fullPart = comparator == "" ? classPart : classPart + "\n\n" + comparator;
		var leading = extractedParts.length > 0 ? extractedParts.join("\n\n") + "\n\n" : "";
		return leading + fullPart;
	}

	function collectClassMembers(cls:IrClassDecl, varFields:Array<VarEntry>, funcFields:Array<MethodEntry>):Void {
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

	// ------------------------------------------------------------------
	// Import pre-registration
	// ------------------------------------------------------------------

	function registerTypeImports(t:Null<IrType>):Void {
		if (t == null) {
			return;
		}
		switch (IrQueries.follow(t, view.symtab)) {
			case TClass(fullName, params) | TInterface(fullName, params):
				var modName = types.moduleOf(fullName);
				var shortName = TsType.shortNameOf(fullName);
				if (!specialClassPath(fullName) && !specialModuleImport(modName)) {
					imports.observeType(modName, shortName);
					var i = 0;
					while (i < params.length) {
						registerTypeImports(params[i]);
						i = i + 1;
					}
				}
			case TEnum(fullName, params):
				if (TsType.isStdResultEnum(fullName)) {
					var i = 0;
					while (i < params.length) {
						registerTypeImports(params[i]);
						i = i + 1;
					}
				} else {
					imports.observeType(types.moduleOf(fullName), TsType.shortNameOf(fullName));
				}
			case TAbstract(fullName, params, _):
				var absDecl = view.getAbstract(fullName);
				if (absDecl != null && TsType.isValueTypeAbstract(absDecl)) {
					imports.observeType(types.moduleOf(fullName), TsType.shortNameOf(fullName));
				} else if ((fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray") && params.length == 1) {
					registerTypeImports(params[0]);
				}
			case TNull(inner):
				registerTypeImports(inner);
			case TTypedef(_, fullName, params, _):
				var modName = types.moduleOf(fullName);
				var shortName = TsType.shortNameOf(fullName);
				if (fullName != "Map" && fullName != "haxe.io.Bytes" && !TsImports.isResidentModule(modName)) {
					imports.observeType(modName, shortName);
				}
				var i = 0;
				while (i < params.length) {
					registerTypeImports(params[i]);
					i = i + 1;
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					registerTypeImports(args[i].ty);
					i = i + 1;
				}
				registerTypeImports(ret);
			case _:
		}
	}

	function registerSignatureImports(func:IrFunc):Void {
		var i = 0;
		while (i < func.args.length) {
			registerTypeImports(func.args[i].ty);
			i = i + 1;
		}
		registerTypeImports(func.retTy);
	}

	function registerExprTypeImports(e:IrExpr):Void {
		registerTypeImports(e.ty);
		switch (e.kind) {
			case ETypeExpr(fullName):
				var entry = view.getType(fullName);
				if (entry != null) {
					imports.observeType(entry.moduleName, TsType.shortNameOf(fullName));
				}
			case EConst(_), ELocal(_), EBreak, EContinue:
			case EArray(target, index):
				registerExprTypeImports(target);
				registerExprTypeImports(index);
			case EBinOp(_, lhs, rhs):
				registerExprTypeImports(lhs);
				registerExprTypeImports(rhs);
			case EUnOp(_, _, operand):
				registerExprTypeImports(operand);
			case EField(target, _, _):
				registerExprTypeImports(target);
			case ECall(callee, args):
				registerExprTypeImports(callee);
				registerExprArrayImports(args);
			case ENew(classFullName, typeParams, args):
				var modName = types.moduleOf(classFullName);
				if (!specialClassPath(classFullName) && !specialModuleImport(modName)) {
					imports.observeType(modName, TsType.shortNameOf(classFullName));
				}
				var pi = 0;
				while (pi < typeParams.length) {
					registerTypeImports(typeParams[pi]);
					pi = pi + 1;
				}
				registerExprArrayImports(args);
			case EFunction(func):
				registerSignatureImports(func);
				if (func.body != null) {
					registerExprTypeImports(func.body);
				}
			case EVar(_, init):
				if (init != null) {
					registerExprTypeImports(init);
				}
			case EBlock(stmts):
				registerExprArrayImports(stmts);
			case EIf(cond, thenBranch, elseBranch):
				registerExprTypeImports(cond);
				registerExprTypeImports(thenBranch);
				if (elseBranch != null) {
					registerExprTypeImports(elseBranch);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				registerExprTypeImports(startExpr);
				registerExprTypeImports(endExpr);
				registerExprTypeImports(body);
			case EWhile(cond, body, _):
				registerExprTypeImports(cond);
				registerExprTypeImports(body);
			case ESwitch(subject, cases, defaultBody, _):
				registerExprTypeImports(subject);
				var ci = 0;
				while (ci < cases.length) {
					registerExprArrayImports(cases[ci].values);
					registerExprTypeImports(cases[ci].body);
					ci = ci + 1;
				}
				if (defaultBody != null) {
					registerExprTypeImports(defaultBody);
				}
			case ETry(body, catches):
				registerExprTypeImports(body);
				var ki = 0;
				while (ki < catches.length) {
					registerExprTypeImports(catches[ki].body);
					ki = ki + 1;
				}
			case EReturn(value):
				if (value != null) {
					registerExprTypeImports(value);
				}
			case EThrow(value):
				registerExprTypeImports(value);
			case ECast(inner, targetTy, _):
				registerExprTypeImports(inner);
				registerTypeImports(targetTy);
			case EArrayDecl(elements):
				registerExprArrayImports(elements);
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					registerExprTypeImports(fields[fi].expr);
					fi = fi + 1;
				}
			case EMeta(_, inner):
				registerExprTypeImports(inner);
			case EEnumIndex(inner):
				registerExprTypeImports(inner);
			case EEnumParameter(inner, enumFullName, _, _):
				registerExprTypeImports(inner);
				imports.observeType(types.moduleOf(enumFullName), TsType.shortNameOf(enumFullName));
		}
	}

	function registerExprArrayImports(items:Array<IrExpr>):Void {
		var i = 0;
		while (i < items.length) {
			registerExprTypeImports(items[i]);
			i = i + 1;
		}
	}

	static function specialModuleImport(module:String):Bool {
		return switch (module) {
			case "std.Fs", "std.Env", "std.Process", "StringTools": true;
			case _: false;
		};
	}

	static function specialClassPath(fullName:String):Bool {
		return switch (fullName) {
			case "String", "std.StringBuf", "StringBuf", "Array", "haxe.Exception", "EReg",
				"haxe.io.Bytes", "haxe.io.BytesBuffer",
				"std.SortedMap", "std.SortedMapBuilder",
				"std.SortedSet", "std.SortedSetBuilder":
				true;
			case _:
				false;
		};
	}

	// ------------------------------------------------------------------
	// DataClass comparator emission
	// ------------------------------------------------------------------

	function prepareDataClassComparatorAliases(cls:IrClassDecl):Void {
		var modulesByName:Array<NameModulesEntry> = [];
		function collectFromType(ty:IrType):Void {
			switch (IrQueries.follow(ty, view.symtab)) {
				case TClass(fullName, params):
					if (fullName == "Array" && params.length == 1) {
						collectFromType(params[0]);
					} else if ((fullName == "std.SortedSet") && params.length == 1) {
						collectFromType(params[0]);
					} else if ((fullName == "std.SortedMap") && params.length == 2) {
						collectFromType(params[0]);
						collectFromType(params[1]);
					} else {
						var nested = view.getClass(fullName);
						if (nested != null && IrTypeUtil.hasFlag(nested.metaFlags, DeclMetaFlags.DATA_CLASS)) {
							addNameModule(modulesByName, nested.name, types.moduleOf(fullName));
						}
					}
				case TEnum(fullName, _):
					var en = view.getEnum(fullName);
					if (en != null) {
						addNameModule(modulesByName, en.name, types.moduleOf(fullName));
					}
				case TNull(inner):
					collectFromType(inner);
				case TAbstract(fullName, params, _):
					if ((fullName == "Null" || fullName == "StdTypes.Null" || fullName == "std.ReadOnlyArray") && params.length == 1) {
						collectFromType(params[0]);
					}
				case _:
			}
		}
		var i = 0;
		while (i < cls.fields.length) {
			switch (cls.fields[i].kind) {
				case IFKVar(_, _): collectFromType(cls.fields[i].ty);
				case IFKMethod(_):
			}
			i = i + 1;
		}
		var mi = 0;
		while (mi < modulesByName.length) {
			var entry = modulesByName[mi];
			if (entry.modules.length > 1) {
				var k = 0;
				while (k < entry.modules.length) {
					imports.reserveAlias(entry.modules[k], entry.name);
					imports.reserveAlias(entry.modules[k], "compare" + entry.name);
					k = k + 1;
				}
			}
			mi = mi + 1;
		}
	}

	function dataClassComparator(cls:IrClassDecl):String {
		var helpers:Array<String> = [];
		var lines:Array<String> = [
			'export function compare${cls.name}(a: ${cls.name}, b: ${cls.name}): number {',
			'  if (a === b) return 0;'
		];
		var i = 0;
		while (i < cls.fields.length) {
			var f = cls.fields[i];
			switch (f.kind) {
				case IFKVar(_, _) if (!isGetterOnlyProperty(cls, f)):
					emitComparison(lines, helpers, f.ty, 'a.${f.name}', 'b.${f.name}', cls.name + f.name, 0);
				case _:
			}
			i = i + 1;
		}
		lines.push("  return 0;");
		lines.push("}");
		helpers.push(lines.join("\n"));
		return helpers.join("\n\n");
	}

	function emitComparison(
		lines:Array<String>,
		helpers:Array<String>,
		ty:IrType,
		left:String,
		right:String,
		name:String,
		depth:Int
	):Void {
		var indent = StringTools.lpad("", " ", 2 + depth * 2);
		switch (IrQueries.follow(ty, view.symtab)) {
			case TInt(_):
				lines.push('${indent}if (${left} !== ${right}) return ${left} - ${right};');
			case TFloat(_):
				lines.push('${indent}if (${left} !== ${right}) { if (Number.isNaN(${left})) return Number.isNaN(${right}) ? 0 : 1; if (Number.isNaN(${right})) return -1; return ${left} < ${right} ? -1 : 1; }');
			case TBool:
				lines.push('${indent}if (${left} !== ${right}) return ${left} ? 1 : -1;');
			case TString:
				lines.push('${indent}if (${left} !== ${right}) return ${left} < ${right} ? -1 : 1;');
			case TNull(inner):
				lines.push('${indent}if (${left} === null && ${right} !== null) return -1;');
				lines.push('${indent}if (${left} !== null && ${right} === null) return 1;');
				lines.push('${indent}if (${left} !== null && ${right} !== null) {');
				emitComparison(lines, helpers, inner, left, right, name, depth + 1);
				lines.push('${indent}}');
			case TAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1):
				lines.push('${indent}if (${left} === null && ${right} !== null) return -1;');
				lines.push('${indent}if (${left} !== null && ${right} === null) return 1;');
				lines.push('${indent}if (${left} !== null && ${right} !== null) {');
				emitComparison(lines, helpers, params[0], left, right, name, depth + 1);
				lines.push('${indent}}');
			case TAbstract(fullName, params, _) if (fullName == "std.ReadOnlyArray" && params.length == 1):
				emitLexicographicComparison(lines, helpers, params[0], left, right, name, depth, indent);
			case TEnum(fullName, _):
				var en = view.getEnum(fullName);
				if (en != null) {
					var ci = 0;
					while (ci < en.ctors.length) {
						if (en.ctors[ci].args.length > 0) {
							ctx.error("enums with payloads are not keys", en.span);
							return;
						}
						ci = ci + 1;
					}
					var helper = name + "Order";
					var enumLocal = imports.typeName(types.moduleOf(fullName), en.name);
					helpers.push(enumOrderHelper(helper, enumLocal, PolicyQueries.sortedEnumCtors(en)));
					lines.push('${indent}if (${helper}(${left}) !== ${helper}(${right})) return ${helper}(${left}) - ${helper}(${right});');
				}
			case TClass(fullName, params):
				if (fullName == "String") {
					lines.push('${indent}if (${left} !== ${right}) return ${left} < ${right} ? -1 : 1;');
				} else if ((fullName == "Array" || fullName == "std.ReadOnlyArray") && params.length == 1) {
					emitLexicographicComparison(lines, helpers, params[0], left, right, name, depth, indent);
				} else if (fullName == "std.HashMap") {
					lines.push('${indent}{ let _neq = ${left}.size !== ${right}.size; if (!_neq) { for (const [mk, mv] of ${left}) { if (!${right}.has(mk) || ${right}.get(mk) !== mv) { _neq = true; break; } } } if (_neq) return 1; }');
				} else if (fullName == "std.SortedMap" && params.length == 2) {
					var index = "i" + Std.string(depth);
					var bound = "n" + Std.string(depth);
					lines.push('${indent}for (let ${index} = 0, ${bound} = ${left}.size() < ${right}.size() ? ${left}.size() : ${right}.size(); ${index} < ${bound}; ${index}++) {');
					emitComparison(lines, helpers, params[0], '${left}.keyAt(${index})', '${right}.keyAt(${index})', name + "Key", depth + 1);
					emitComparison(lines, helpers, params[1], '${left}.valueAt(${index})', '${right}.valueAt(${index})', name + "Value", depth + 1);
					lines.push('${indent}}');
					lines.push('${indent}if (${left}.size() !== ${right}.size()) return ${left}.size() - ${right}.size();');
				} else if (fullName == "std.SortedSet" && params.length == 1) {
					var index = "i" + Std.string(depth);
					var bound = "n" + Std.string(depth);
					lines.push('${indent}for (let ${index} = 0, ${bound} = ${left}.size() < ${right}.size() ? ${left}.size() : ${right}.size(); ${index} < ${bound}; ${index}++) {');
					emitComparison(lines, helpers, params[0], '${left}.at(${index})', '${right}.at(${index})', name + "Element", depth + 1);
					lines.push('${indent}}');
					lines.push('${indent}if (${left}.size() !== ${right}.size()) return ${left}.size() - ${right}.size();');
				} else {
					var nested = view.getClass(fullName);
					if (nested != null && IrTypeUtil.hasFlag(nested.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						var comparatorName = imports.valueName(types.moduleOf(fullName), "compare" + nested.name);
						lines.push('${indent}{ const cmp = ${comparatorName}(${left}, ${right}); if (cmp !== 0) return cmp; }');
					} else {
						ctx.error("TypeScript sorted comparator received unsupported class key: " + fullName);
					}
				}
			case _:
				ctx.error("TypeScript sorted comparator received a non-key operation: " + IrTypeUtil.formatCanonical(ty));
		}
	}

	function emitLexicographicComparison(
		lines:Array<String>,
		helpers:Array<String>,
		elemTy:IrType,
		left:String,
		right:String,
		name:String,
		depth:Int,
		indent:String
	):Void {
		var index = "i" + Std.string(depth);
		var bound = "n" + Std.string(depth);
		lines.push('${indent}for (let ${index} = 0, ${bound} = ${left}.length < ${right}.length ? ${left}.length : ${right}.length; ${index} < ${bound}; ${index}++) {');
		emitComparison(lines, helpers, elemTy, '${left}[${index}]!', '${right}[${index}]!', name + "Element", depth + 1);
		lines.push('${indent}}');
		lines.push('${indent}if (${left}.length !== ${right}.length) return ${left}.length - ${right}.length;');
	}

	static function enumOrderHelper(name:String, enumLocal:String, ctors:Array<IrEnumCtor>):String {
		var lines:Array<String> = ['export function ${name}(v: ${enumLocal}): number {'];
		var i = 0;
		while (i < ctors.length) {
			lines.push('  if (v.kind === "${ctors[i].name}") return ${ctors[i].index};');
			i = i + 1;
		}
		lines.push("  return 0;");
		lines.push("}");
		return lines.join("\n");
	}

	// ------------------------------------------------------------------
	// Value types
	// ------------------------------------------------------------------

	public function valueTypeDecl(abs:IrAbstractDecl, implCls:Null<IrClassDecl>):String {
		imports.declareLocal(abs.name);
		var lines:Array<String> = ["export type " + abs.name + " = " + types.of(abs.underlying) + ";"];

		if (implCls != null) {
			var ctorField = findMethod(implCls.statics, "_new");
			if (ctorField == null) {
				ctorField = findMethod(implCls.fields, "_new");
			}
			if (ctorField != null && hasThrowingBody(ctorField.func)) {
				if (ctorField.func.args.length == 0) {
					ctx.error("value type constructor must take its representation", ctorField.field.span);
				} else {
					var arg0 = ctorField.func.args[0];
					lines.push("");
					lines.push("export function new" + abs.name + "(value: " + types.of(arg0.ty) + "): " + abs.name + " {");
					var bodyLines = exprHooks.valueTypeConstructorBody(implCls, ctorField.field, ctorField.func);
					var bi = 0;
					while (bi < bodyLines.length) {
						lines.push(bodyLines[bi]);
						bi = bi + 1;
					}
					lines.push("  return value;");
					lines.push("}");
				}
			}

			var methods:Array<MethodEntry> = [];
			var si = 0;
			while (si < implCls.statics.length) {
				switch (implCls.statics[si].kind) {
					case IFKMethod(func): methods.push({field: implCls.statics[si], func: func});
					case IFKVar(_, _):
				}
				si = si + 1;
			}
			var mi = 0;
			while (mi < methods.length) {
				var m = methods[mi];
				if (m.field.name == "_new" || (isInlineHelper(m.field) && !IrView.hasMeta(m.field.meta, ":op"))) {
					mi = mi + 1;
					continue;
				}
				var hasReceiver = m.func.args.length > 0 && m.func.args[0].name == "this";
				var argParts:Array<String> = [];
				var ai = 0;
				while (ai < m.func.args.length) {
					var a = m.func.args[ai];
					var aName = hasReceiver && ai == 0 ? "value" : a.name;
					var aType = hasReceiver && ai == 0 ? abs.name : types.of(a.ty);
					argParts.push(aName + ": " + aType);
					ai = ai + 1;
				}
				var ret = types.of(m.func.retTy);
				var vis = m.field.isPublic || IrView.hasMeta(m.field.meta, ":op") ? "export " : "";
				lines.push("");
				lines.push(vis + "function " + m.field.name + "(" + argParts.join(", ") + "): " + ret + " {");
				var fLines = exprHooks.valueTypeFunctionBody(implCls, m.field, m.func, "value");
				var fli = 0;
				while (fli < fLines.length) {
					lines.push(fLines[fli]);
					fli = fli + 1;
				}
				lines.push("}");
				mi = mi + 1;
			}

			var svi = 0;
			while (svi < implCls.statics.length) {
				var sf = implCls.statics[svi];
				switch (sf.kind) {
					case IFKVar(_, _):
						if (sf.init == null) {
							var hasAcc = false;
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
							if (!hasAcc) {
								ctx.error("value type static field must have an initializer", sf.span);
							}
						} else {
							lines.push("");
							lines.push((sf.isPublic ? "export " : "")
								+ "const "
								+ sf.name
								+ ": "
								+ abs.name
								+ " = "
								+ exprHooks.rawExpression(sf.init)
								+ ";");
						}
					case IFKMethod(_):
				}
				svi = svi + 1;
			}
		}

		return lines.join("\n");
	}

	function renderDataTable(name:String, table:IrDataTable):String {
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
			chunks.push("  " + formatted.slice(idx, end).join(", "));
			idx = end;
		}
		if (imports.selfResident) {
			return 'const $name = [\n' + chunks.join(",\n") + "\n];";
		}
		return 'const $name = new Int32Array([\n' + chunks.join(",\n") + "\n]);";
	}

	// ------------------------------------------------------------------
	// Test function emission
	// ------------------------------------------------------------------

	public function testFuncDecl(moduleName:String, cls:IrClassDecl, f:IrField, func:IrFunc, testRunner:String):String {
		var id = moduleName + "." + f.name;
		var desc:Null<String> = null;
		var testMeta = IrView.findMeta(f.meta, ":test");
		if (testMeta != null && testMeta.params.length > 0) {
			desc = stripQuotes(testMeta.params[0]);
		}
		var runnerName = desc != null ? id + ": " + desc : id;
		imports.runtimeTest("Test");
		if (isTestExcluded(f, "ts")) {
			if (testRunner == "deno") {
				return 'Deno.test("${escapeString(runnerName)}", () =>\n  Test.recordNotApplicable("${id}", "${escapeString(runnerName)}"));';
			}
			return 'test("${escapeString(runnerName)}", () =>\n  Test.recordNotApplicable("${id}", "${escapeString(runnerName)}"));';
		}
		var body = exprHooks.functionBody(cls, f, func);
		var indentedParts:Array<String> = [];
		var bi = 0;
		while (bi < body.length) {
			indentedParts.push("    " + body[bi]);
			bi = bi + 1;
		}
		var indented = indentedParts.join("\n");
		if (testRunner == "deno") {
			return 'Deno.test("${escapeString(runnerName)}", () =>\n  Test.run("${id}", "${escapeString(runnerName)}", () => {\n$indented\n  }));';
		}
		return 'test("${escapeString(runnerName)}", () =>\n  Test.run("${id}", "${escapeString(runnerName)}", () => {\n$indented\n  }));';
	}

	static function isTestExcluded(f:IrField, target:String):Bool {
		var entry = IrView.findMeta(f.meta, ":test");
		if (entry == null) {
			return false;
		}
		var i = 0;
		while (i < entry.params.length) {
			var p = entry.params[i];
			if (p.indexOf("except") >= 0 && p.indexOf(target) >= 0) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	// ------------------------------------------------------------------
	// Properties, fields, parameters, methods
	// ------------------------------------------------------------------

	static function isGetterOnlyProperty(cls:IrClassDecl, field:IrField):Bool {
		return TsType.isGetterOnlyProperty(cls, field);
	}

	function interfaceGetterOnlyProperty(cls:IrClassDecl, f:IrField):Null<IrField> {
		if (f.isStatic || !StringTools.startsWith(f.name, "get_")) {
			return null;
		}
		var propName = f.name.substring(4);
		var i = 0;
		while (i < cls.fields.length) {
			var field = cls.fields[i];
			if (field.name == propName && isGetterOnlyProperty(cls, field)) {
				return field;
			}
			i = i + 1;
		}
		return null;
	}

	function accessorDeclFor(cls:IrClassDecl, f:IrField):Array<String> {
		if (f.isStatic || !StringTools.startsWith(f.name, "get_")) {
			return [];
		}
		var propName = f.name.substring(4);
		var i = 0;
		while (i < cls.fields.length) {
			var field = cls.fields[i];
			if (field.name == propName && isGetterOnlyProperty(cls, field)) {
				var vis = field.isPublic ? "public" : (IrView.hasMeta(field.meta, ":allow") ? "" : "private");
				return [
					'  $vis get ${propName}(): ${types.of(field.ty)} {',
					'    return this.${f.name}();',
					"  }"
				];
			}
			i = i + 1;
		}
		return [];
	}

	function topLevelConstDecl(moduleName:String, cls:IrClassDecl, field:IrField):String {
		if (!field.isFinal || field.init == null) {
			ctx.error(TsMarkedNames.FIELD_MARKER_ERROR, field.span);
			return "";
		}
		var vis = field.isPublic || IrView.hasMeta(field.meta, ":allow") ? "export " : "";
		var emitted = markedNames.emittedName(moduleName, cls.name, field.name);
		return vis + "const " + emitted + ": " + types.of(field.ty) + " = " + exprHooks.rawExpression(field.init) + ";";
	}

	function varDecl(moduleName:String, cls:IrClassDecl, v:VarEntry):Array<String> {
		var field = v.field;
		if (v.isStatic && isDataTableField(field)) {
			return [];
		}
		if (v.isStatic && PolicyQueries.isFunctionType(field.ty, view.symtab)) {
			if (field.init == null) {
				ctx.error("static function fields require initializers", field.span);
				return [];
			}
			var vis = field.isPublic ? "public " : (IrView.hasMeta(field.meta, ":allow") ? "" : "private ");
			return [
				"  " + vis + "static " + field.name + ": " + types.of(field.ty) + " = " + exprHooks.rawExpression(field.init) + ";"
			];
		}
		if (v.isStatic) {
			var vis = field.isPublic || StringTools.endsWith(cls.name, "_Fields_") ? "public"
				: (IrView.hasMeta(field.meta, ":allow") || exprHooks.hasCrossClassPrivateAccess(moduleName, cls.name, field.name)) ? "" : "private";
			var ro = field.isFinal ? "readonly " : "";
			if (field.init == null) {
				return ['  $vis static ${ro}${field.name}: ${types.of(field.ty)};'];
			}
			if (isConstConcatInit(field.init)) {
				return [
					'  $vis static ${ro}${field.name}: ${types.of(field.ty)} = ${exprHooks.rawExpression(field.init)};'
				];
			}
			var validated = ExprNorm.validatedStaticInitializer(field, cls, view.symtab, ctx);
			if (validated == null) {
				return [];
			}
			return [
				'  $vis static ${ro}${field.name}: ${types.of(field.ty)} = ${exprHooks.rawExpression(validated)};'
			];
		}
		var vis = field.isPublic ? "public"
			: (IrView.hasMeta(field.meta, ":allow") || exprHooks.hasCrossClassPrivateAccess(moduleName, cls.name, field.name)) ? "" : "private";
		var ro = field.isFinal && !TsStringBufParams.isStringBufType(field.ty, view.symtab) ? "readonly " : "";
		if (field.init != null && !ctorAssignsField(cls.ctor, field.name)) {
			return ['  $vis ${ro}${field.name}: ${types.of(field.ty)} = ${exprHooks.rawExpression(field.init)};'];
		}
		var bang = (!field.isFinal && !ctorAssignsField(cls.ctor, field.name)) ? "!" : "";
		return ['  $vis ${ro}${field.name}${bang}: ${types.of(field.ty)};'];
	}

	static function isConstConcatInit(e:IrExpr):Bool {
		return switch (brbr.passes.ExprNorm.stripWrap(e).kind) {
			case EConst(ICString(_)) | EConst(ICInt(_)) | EConst(ICFloat(_)) | EConst(ICBool(_)):
				true;
			case EBinOp(BOAdd, lhs, rhs):
				isConstConcatInit(lhs) && isConstConcatInit(rhs);
			case _:
				false;
		};
	}

	static function ctorAssignsField(ctor:Null<IrField>, fieldName:String):Bool {
		if (ctor == null) {
			return false;
		}
		return switch (ctor.kind) {
			case IFKMethod(func): exprAssignsThisField(func.body, fieldName);
			case IFKVar(_, _): false;
		};
	}

	static function exprAssignsThisField(e:Null<IrExpr>, fieldName:String):Bool {
		if (e == null) {
			return false;
		}
		return switch (e.kind) {
			case EBinOp(BOAssign, lhs, _):
				switch (brbr.passes.ExprNorm.stripWrap(lhs).kind) {
					case EField(t, fn, false) if (fn == fieldName):
						switch (brbr.passes.ExprNorm.stripWrap(t).kind) {
							case EConst(ICThis): true;
							case _: false;
						}
					case _: false;
				}
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprAssignsThisField(stmts[i], fieldName)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case EMeta(_, inner):
				exprAssignsThisField(inner, fieldName);
			case _:
				false;
		};
	}

	function mutatedStringBufParam(moduleName:String, cls:IrClassDecl, f:IrField, func:IrFunc):Null<String> {
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			if (TsStringBufParams.isStringBufType(a.ty, view.symtab)
				&& stringBufParams.isMutatedStringBufParam(moduleName, cls.name, f.name, a.name, i)) {
				return a.name;
			}
			i = i + 1;
		}
		return null;
	}

	function renderParamList(cls:IrClassDecl, f:IrField, func:IrFunc, forTypeAlias:Bool = false):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < func.args.length) {
			parts.push(paramText(cls, f, func, func.args[i], i, forTypeAlias));
			i = i + 1;
		}
		return parts.join(", ");
	}

	function hasDefaultAt(cls:IrClassDecl, f:IrField, index:Int):Bool {
		if (defaultValueAt(cls, f, index) != null) {
			return true;
		}
		return switch (f.ty) {
			case TFn(tyArgs, _) if (index >= 0 && index < tyArgs.length):
				tyArgs[index].isOptional;
			case _:
				false;
		};
	}

	static function defaultArgLiteral(dv:DefaultArgValue):Null<String> {
		return switch (dv) {
			case DAVInt(v): Std.string(v);
			case DAVFloat(s): s;
			case DAVString(s): '"' + escapeString(s) + '"';
			case DAVBool(b): b ? "true" : "false";
			case DAVNull: "null";
			case DAVEnum(_, ctorName, _): '{ kind: "' + escapeString(ctorName) + '" as const }';
			case _: null;
		};
	}

	function defaultValueAt(cls:IrClassDecl, f:IrField, index:Int):Null<DefaultArgValue> {
		var meta = IrView.findMeta(f.meta, ":defaultArgs");
		if (meta != null) {
			var prefix = Std.string(index) + "=";
			var pi = 0;
			while (pi < meta.params.length) {
				var spec = meta.params[pi];
				if (spec.indexOf(prefix) == 0) {
					return DefaultArgPass.parseDefaultSpec(spec.substr(prefix.length));
				}
				pi = pi + 1;
			}
			return null;
		}
		if (defaultArgs == null) {
			return null;
		}
		var defs = defaultArgs.findDefaults(cls.fullName, f.name);
		if (defs != null && index >= 0 && index < defs.length) {
			return defs[index];
		}
		return null;
	}

	function paramText(cls:IrClassDecl, f:IrField, func:IrFunc, a:IrVar, index:Int, forTypeAlias:Bool = false):String {
		var dv = defaultValueAt(cls, f, index);
		if (forTypeAlias) {
			if (dv != null || isTrailingOptional(cls, f, func, index)) {
				return '${exprHooks.localName(a)}?: ${types.of(a.ty)}';
			}
			return '${exprHooks.localName(a)}: ${types.of(a.ty)}';
		}
		if (dv != null) {
			switch (dv) {
				case DAVNull:
					if (PolicyQueries.isNullableType(a.ty, view.symtab)) {
						return '${exprHooks.localName(a)}: ${types.of(a.ty)} = null';
					}
				case _:
					var lit = defaultArgLiteral(dv);
					if (lit != null) {
						return '${exprHooks.localName(a)}: ${types.of(a.ty)} = ${lit}';
					}
			}
		}
		if (isTrailingOptional(cls, f, func, index)) {
			if (PolicyQueries.isNullableType(a.ty, view.symtab)) {
				return '${exprHooks.localName(a)}: ${types.of(a.ty)} = null';
			}
			return '${exprHooks.localName(a)}?: ${types.of(a.ty)}';
		}
		return '${exprHooks.localName(a)}: ${types.of(a.ty)}';
	}

	function isTrailingOptional(cls:IrClassDecl, f:IrField, func:IrFunc, fromIndex:Int):Bool {
		var i = fromIndex;
		while (i < func.args.length) {
			if (!hasDefaultAt(cls, f, i)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function optionalNullNormalizations(cls:IrClassDecl, f:IrField, func:IrFunc, indent:String):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			var hasDefault = hasDefaultAt(cls, f, i);
			if (!hasDefault && isTrailingOptional(cls, f, func, i) && PolicyQueries.isNullableType(a.ty, view.symtab)) {
				var name = exprHooks.localName(a);
				out.push(indent + '${name} = ${name} ?? null;');
			}
			i = i + 1;
		}
		return out;
	}

	function prefixUnusedParams(func:IrFunc):Void {
		if (func.body == null) {
			return;
		}
		var reads = exprHooks.readVarIds(func.body);
		var i = 0;
		while (i < func.args.length) {
			var a = func.args[i];
			if (reads.indexOf(a.id) < 0) {
				exprHooks.bindLocalName(a, "_" + a.name);
			}
			i = i + 1;
		}
	}

	function funcDecl(moduleName:String, cls:IrClassDecl, f:IrField, func:IrFunc):String {
		prefixUnusedParams(func);
		var args = renderParamList(cls, f, func);
		var ai = 0;
		while (ai < func.args.length) {
			exprHooks.reserveName(exprHooks.localName(func.args[ai]));
			ai = ai + 1;
		}
		if (f.name == "new") {
			var isEx = PolicyQueries.exceptionDepth(cls, view.symtab) >= 1;
			var loweredBody = exprHooks.constructorBody(cls, cls.name, f, func, isEx);
			var body = optionalNullNormalizations(cls, f, func, "    ").concat(loweredBody);
			return ['  constructor($args) {'].concat(body).concat(["  }"]).join("\n");
		}
		var resultRet = TsType.stdResultParams(func.retTy, view.symtab);
		var ret = resultRet != null ? types.of(resultRet.ok) : types.of(func.retTy);
		var bodyPrefix = optionalNullNormalizations(cls, f, func, "    ");
		var assetPayload = extractAssetStringPayload(cls, f, func);
		var bodyLines:Array<String>;
		if (assetPayload != null) {
			var assetIndex = emittedAssets.length;
			var fileName = cls.name + "__asset_" + Std.string(assetIndex) + ".txt";
			var modPath = TsCompiler.modulePath(moduleName);
			var slash = modPath.lastIndexOf("/");
			var assetPath = (slash >= 0 ? modPath.substr(0, slash + 1) : "") + fileName;
			emittedAssets.push({path: assetPath, content: assetPayload});
			usesFsAsset = true;
			bodyLines = ['    return fsAsset("./' + fileName + '");'];
		} else {
			bodyLines = decodeBoundaryBody(cls, f, func);
		}
		var mutatedBufParam = mutatedStringBufParam(moduleName, cls, f, func);
		var retText = mutatedBufParam != null ? "string[]" : ret;
		var allBody = bodyPrefix.concat(bodyLines);
		if (mutatedBufParam != null) {
			allBody.push("    return " + mutatedBufParam + ";");
		}
		var vis = f.isPublic || (f.isStatic && StringTools.endsWith(cls.name, "_Fields_")) ? "public"
			: (IrView.hasMeta(f.meta, ":allow") || exprHooks.hasCrossClassPrivateAccess(moduleName, cls.name, f.name)) ? "" : "private";
		var stat = f.isStatic ? "static " : "";
		var methodParams = collectMethodTypeParams(cls, func);
		var genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
		var head = '  $vis ${stat}${f.name}$genericStr($args): $retText {';
		return [head].concat(allBody).concat(["  }"]).join("\n");
	}

	function extractedFuncDecl(moduleName:String, cls:IrClassDecl, f:IrField, func:IrFunc):Array<String> {
		prefixUnusedParams(func);
		var ai = 0;
		while (ai < func.args.length) {
			exprHooks.reserveName(exprHooks.localName(func.args[ai]));
			ai = ai + 1;
		}
		var args = renderParamList(cls, f, func);
		var resultRet = TsType.stdResultParams(func.retTy, view.symtab);
		var ret = resultRet != null ? types.of(resultRet.ok) : types.of(func.retTy);
		var methodParams = collectMethodTypeParams(cls, func);
		var genericStr = methodParams.length > 0 ? "<" + methodParams.join(", ") + ">" : "";
		var vis = f.isPublic ? "export " : "";
		var emitted = markedNames.emittedName(moduleName, cls.name, f.name);
		var head = '${vis}function $emitted$genericStr($args): $ret {';
		var body = optionalNullNormalizations(cls, f, func, "").concat(decodeBoundaryBody(cls, f, func));
		return [head].concat(body).concat(["}"]);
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
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TAbstract(_, params, _) | TTypedef(_, _, params, _):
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
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectTypeParamsInto(fields[i].ty, skip, found);
					i = i + 1;
				}
			case TTypeRef(target):
				collectTypeParamsInto(target, skip, found);
			case TVoid, TBool, TInt(_), TFloat(_), TString, TError:
		}
	}

	function decodeBoundaryBody(cls:IrClassDecl, f:IrField, func:IrFunc):Array<String> {
		var boundary = isReadOnlyArrayType(func.retTy);
		exprHooks.setDecodeBoundary(boundary);
		var body = exprHooks.functionBody(cls, f, func);
		exprHooks.setDecodeBoundary(false);
		return body;
	}

	function isReadOnlyArrayType(t:Null<IrType>):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, view.symtab)) {
			case TAbstract(fullName, _, _): fullName == "std.ReadOnlyArray";
			case _: false;
		};
	}

	static function renameTypeParams(t:IrType, renames:Array<{from:String, to:String}>):IrType {
		return switch (t) {
			case TVoid, TBool, TInt(_), TFloat(_), TString, TError:
				t;
			case TParam(info):
				var i = 0;
				while (i < renames.length) {
					if (renames[i].from == info.name) {
						return TParam({name: renames[i].to, ownerId: info.ownerId, constraints: info.constraints});
					}
					i = i + 1;
				}
				t;
			case TNull(inner):
				TNull(renameTypeParams(inner, renames));
			case TClass(fullName, params):
				TClass(fullName, renameTypeParamArray(params, renames));
			case TInterface(fullName, params):
				TInterface(fullName, renameTypeParamArray(params, renames));
			case TEnum(fullName, params):
				TEnum(fullName, renameTypeParamArray(params, renames));
			case TAbstract(fullName, params, underlying):
				TAbstract(fullName, renameTypeParamArray(params, renames), renameTypeParams(underlying, renames));
			case TTypedef(typeId, fullName, params, target):
				TTypedef(typeId, fullName, renameTypeParamArray(params, renames), target);
			case TAnon(typeId, fields):
				var next:Array<IrAnonField> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					next.push({
						name: f.name,
						ty: renameTypeParams(f.ty, renames),
						isOptional: f.isOptional,
						isFinal: f.isFinal
					});
					i = i + 1;
				}
				TAnon(typeId, next);
			case TFn(args, ret):
				var nextArgs:Array<bir.IrTypes.IrFnArg> = [];
				var i = 0;
				while (i < args.length) {
					var a = args[i];
					nextArgs.push({name: a.name, ty: renameTypeParams(a.ty, renames), isOptional: a.isOptional});
					i = i + 1;
				}
				TFn(nextArgs, renameTypeParams(ret, renames));
			case TTypeRef(target):
				TTypeRef(renameTypeParams(target, renames));
		};
	}

	static function renameTypeParamArray(items:Array<IrType>, renames:Array<{from:String, to:String}>):Array<IrType> {
		var out:Array<IrType> = [];
		var i = 0;
		while (i < items.length) {
			out.push(renameTypeParams(items[i], renames));
			i = i + 1;
		}
		return out;
	}

	// ------------------------------------------------------------------
	// Variant enums (stdlib/03)
	// ------------------------------------------------------------------

	/**
	 * Escapes enum constructor payload field names that collide with the
	 * TypeScript tagged-union discriminant (`kind`).
	 */
	public static function escapeEnumFieldName(name:String):String {
		return name == "kind" ? "kind_" : name;
	}

	public function enumDecl(en:IrEnumDecl):String {
		imports.declareLocal(en.name);
		var sorted = PolicyQueries.sortedEnumCtors(en);
		var reservedNames:Array<String> = [en.name];
		var ri = 0;
		while (ri < sorted.length) {
			reservedNames.push(sorted[ri].name);
			ri = ri + 1;
		}
		var paramNames:Array<String> = [];
		var paramRenames:Array<{from:String, to:String}> = [];
		var pi = 0;
		while (pi < en.typeParams.length) {
			var origName = en.typeParams[pi].name;
			var emittedName = origName;
			if (reservedNames.indexOf(emittedName) >= 0 || paramNames.indexOf(emittedName) >= 0) {
				var candidate = origName + "_T";
				var suffix = 2;
				while (reservedNames.indexOf(candidate) >= 0 || paramNames.indexOf(candidate) >= 0) {
					candidate = origName + "_T" + Std.string(suffix);
					suffix = suffix + 1;
				}
				emittedName = candidate;
				paramRenames.push({from: origName, to: emittedName});
			}
			paramNames.push(emittedName);
			pi = pi + 1;
		}
		var generics = paramNames.length > 0 ? "<" + paramNames.join(", ") + ">" : "";
		if (sorted.length == 0) {
			return 'export type ${en.name}${generics} = never;';
		}
		var blocks:Array<String> = [];
		var names:Array<String> = [];
		var i = 0;
		while (i < sorted.length) {
			var o = sorted[i];
			names.push(o.name + generics);
			var members:Array<String> = ['  readonly kind: "${o.name}"'];
			var ai = 0;
			while (ai < o.args.length) {
				var argTy = paramRenames.length > 0 ? renameTypeParams(o.args[ai].ty, paramRenames) : o.args[ai].ty;
				members.push('  readonly ${escapeEnumFieldName(o.args[ai].name)}: ${types.of(argTy)}');
				ai = ai + 1;
			}
			blocks.push('export interface ${o.name}${generics} {\n' + members.join("\n") + "\n}");
			i = i + 1;
		}
		blocks.push('export type ${en.name}${generics} =\n  | ' + names.join("\n  | ") + ";");
		if (PolicyQueries.isParameterlessEnum(en)) {
			var valueMembers:Array<String> = [];
			var vi = 0;
			while (vi < sorted.length) {
				var o = sorted[vi];
				valueMembers.push('  ${o.name}: Object.freeze({ kind: "${o.name}" } as ${o.name})');
				vi = vi + 1;
			}
			blocks.push('export const ${en.name} = Object.freeze({\n' + valueMembers.join(",\n") + "\n});");
			var compareLines:Array<String> = [
				'export function compare${en.name}(a: ${en.name}, b: ${en.name}): number {',
				"  if (a === b) return 0;",
				'  const tag = (v: ${en.name}): number => {',
				"    switch (v.kind) {"
			];
			var ci = 0;
			while (ci < sorted.length) {
				var o = sorted[ci];
				compareLines.push('      case "${o.name}": return ${o.index};');
				ci = ci + 1;
			}
			compareLines.push("      default: return 0;");
			compareLines.push("    }");
			compareLines.push("  };");
			compareLines.push("  return tag(a) - tag(b);");
			compareLines.push("}");
			blocks.push(compareLines.join("\n"));

			var use = enumQueries != null ? enumQueries.usage(en.fullName) : null;
			if (use != null && use.collection) {
				var allName = upperSnake(en.name) + "_ALL";
				var allItems:Array<String> = [];
				var qi = 0;
				while (qi < sorted.length) {
					allItems.push('${en.name}.${sorted[qi].name}');
					qi = qi + 1;
				}
				blocks.push('export const $allName = Object.freeze([' + allItems.join(", ") + "]);");
			}
			if (use != null && use.lookup) {
				var fnName = lowerFirst(en.name) + "OfName";
				var lookupLines:Array<String> = ['export function $fnName(name: string): ${en.name} | null {'];
				var li = 0;
				while (li < sorted.length) {
					var o = sorted[li];
					lookupLines.push('  if (name === "${o.name}") return ${en.name}.${o.name};');
					li = li + 1;
				}
				lookupLines.push("  return null;");
				lookupLines.push("}");
				blocks.push(lookupLines.join("\n"));
			}
		}
		return blocks.join("\n\n");
	}

	// ------------------------------------------------------------------
	// Record typedefs (features/14, features/18)
	// ------------------------------------------------------------------

	function typedefGenericsSuffix(def:IrTypedefDecl):String {
		if (def.typeParams.length == 0) {
			return "";
		}
		var paramNames:Array<String> = [];
		var i = 0;
		while (i < def.typeParams.length) {
			paramNames.push(def.typeParams[i].name);
			i = i + 1;
		}
		return "<" + paramNames.join(", ") + ">";
	}

	public function functionTypeDecl(def:IrTypedefDecl):String {
		var generics = typedefGenericsSuffix(def);
		return "export type " + def.name + generics + " = " + types.of(def.target) + ";";
	}

	public function typedefDecl(def:IrTypedefDecl):String {
		imports.declareLocal(def.name);
		return switch (def.target) {
			case TFn(_, _):
				functionTypeDecl(def);
			case TAnon(_, fields):
				var sorted = PolicyQueries.sortedAnonFields(fields);
				var fieldLines:Array<String> = [];
				var i = 0;
				while (i < sorted.length) {
					fieldLines.push('  ${sorted[i].name}: ${types.of(sorted[i].ty)};');
					i = i + 1;
				}
				var generics = typedefGenericsSuffix(def);
				var interfaceStr = ['export interface ${def.name}$generics {', fieldLines.join("\n"), "}"].join("\n");
				if (isStructKeyCandidate(sorted)) {
					var cmpLines:Array<String> = [
						'export function compare${def.name}$generics(a: ${def.name}$generics, b: ${def.name}$generics): number {',
						"  if (a === b) return 0;"
					];
					var fi = 0;
					while (fi < sorted.length) {
						var f = sorted[fi];
						switch (IrQueries.follow(f.ty, view.symtab)) {
							case TInt(_):
								cmpLines.push('  if (a.${f.name} !== b.${f.name}) return a.${f.name} - b.${f.name};');
							case TBool:
								cmpLines.push('  if (a.${f.name} !== b.${f.name}) return a.${f.name} ? 1 : -1;');
							case TString:
								cmpLines.push('  if (a.${f.name} !== b.${f.name}) return a.${f.name} < b.${f.name} ? -1 : 1;');
							case _:
								switch (f.ty) {
									case TTypedef(_, innerFullName, _, _):
										var innerName = TsType.shortNameOf(innerFullName);
										var innerCompare = imports.valueName(types.moduleOf(innerFullName), "compare" + innerName);
										cmpLines.push('  const cmp_${f.name} = ' + innerCompare + '(a.${f.name}, b.${f.name});');
										cmpLines.push('  if (cmp_${f.name} !== 0) return cmp_${f.name};');
									case _:
								}
						}
						fi = fi + 1;
					}
					cmpLines.push("  return 0;");
					cmpLines.push("}");
					interfaceStr + "\n\n" + cmpLines.join("\n");
				} else {
					interfaceStr;
				}
			case TTypedef(_, _, _):
				var typeParamsStr = typedefGenericsSuffix(def);
				'export type ${def.name}$typeParamsStr = ${types.of(def.target)};';
			case _:
				ctx.error("typedef alias has no lowering; name the structure instead", def.span);
				"";
		};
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

	function isFieldKeyCandidate(t:IrType):Bool {
		return switch (IrQueries.follow(t, view.symtab)) {
			case TInt(_), TBool, TString: true;
			case TAnon(_, nested): isStructKeyCandidate(nested);
			case _: false;
		};
	}

	// ------------------------------------------------------------------
	// Small helpers
	// ------------------------------------------------------------------

	static function isInlineHelper(field:IrField):Bool {
		return field.isInline && !IrView.hasMeta(field.meta, ":keep");
	}

	static function isDataTableField(field:IrField):Bool {
		return IrView.hasMeta(field.meta, ":dataTable");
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

	static function findMethod(fields:Array<IrField>, name:String):Null<MethodEntry> {
		var i = 0;
		while (i < fields.length) {
			if (fields[i].name == name) {
				switch (fields[i].kind) {
					case IFKMethod(func): return {field: fields[i], func: func};
					case IFKVar(_, _):
				}
			}
			i = i + 1;
		}
		return null;
	}

	static function hasThrowingBody(func:IrFunc):Bool {
		if (func.body == null) {
			return false;
		}
		var found = false;
		function walk(e:IrExpr):Void {
			if (found) {
				return;
			}
			switch (e.kind) {
				case EThrow(_): found = true;
				case EBlock(stmts):
					var i = 0;
					while (i < stmts.length && !found) {
						walk(stmts[i]);
						i = i + 1;
					}
				case EIf(c, t, el):
					walk(c);
					walk(t);
					if (el != null) {
						walk(el);
					}
				case EMeta(_, inner):
					walk(inner);
				case _:
			}
		}
		walk(func.body);
		return found;
	}

	static function addNameModule(list:Array<NameModulesEntry>, name:String, module:String):Void {
		var i = 0;
		while (i < list.length) {
			if (list[i].name == name) {
				if (list[i].modules.indexOf(module) < 0) {
					list[i].modules.push(module);
				}
				return;
			}
			i = i + 1;
		}
		list.push({name: name, modules: [module]});
	}

	static function escapeString(s:String):String {
		var out = new StringBuf();
		var i = 0;
		while (i < s.length) {
			var c = s.charAt(i);
			if (c == '"') {
				out.add('\\"');
			} else if (c == '\\') {
				out.add('\\\\');
			} else if (c == '\n') {
				out.add('\\n');
			} else if (c == '\r') {
				out.add('\\r');
			} else if (c == '\t') {
				out.add('\\t');
			} else {
				out.add(c);
			}
			i = i + 1;
		}
		return out.toString();
	}

	static function stripQuotes(raw:String):String {
		if (raw.length >= 2) {
			var first = raw.charAt(0);
			var last = raw.charAt(raw.length - 1);
			if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
				return raw.substr(1, raw.length - 2);
			}
		}
		return raw;
	}

	static function upperSnake(name:String):String {
		var out = new StringBuf();
		var i = 0;
		while (i < name.length) {
			var ch = name.charAt(i);
			var up = ch.toUpperCase();
			if (i > 0 && ch == up && ch != ch.toLowerCase()) {
				out.add("_");
			}
			out.add(up);
			i = i + 1;
		}
		return out.toString();
	}

	static function lowerFirst(name:String):String {
		if (name.length == 0) {
			return name;
		}
		return name.charAt(0).toLowerCase() + name.substr(1);
	}
}

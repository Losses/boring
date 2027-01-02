package brbr.targets.swift.lower;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrVar;
import bir.IrModule;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.passes.TestLoweringPass;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.swift.SwiftNameEscape;
import brbr.targets.swift.ast.SwiftExt;

/**
 * Decoupled callback context for lowering BIR control flow and declarations
 * into Swift Target AST nodes without circular imports on SwiftLowerType or
 * SwiftLowerExpr.
 */
typedef SwiftLowerCtx = {
	lowerType:IrType->TType<SwiftTyExt>,
	lowerExpr:IrExpr->TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
	ownership:Null<SymbolOwnershipTable>,
	?isRecursiveEnum:String->Bool,
	?isPrivateType:String->Bool
}

/**
 * Lowers structured BIR control-flow expressions, statements, and module
 * declarations into the two-layer Swift Target AST (`TFile` / `TDecl` /
 * `TStmt` / `ELambda`). Performs zero string emission.
 */
class SwiftLowerControlAndDecl {
	public static var canonicalStructTypedefs:Map<String, String> = new Map();
	public static var canonicalStructTypedefVis:Map<String, TVisibility> = new Map();

	/**
	 * Downgrades any public `typealias` whose underlying type references an
	 * internal/private type declared in the same or another module.
	 */
	public static function downgradeCrossModulePrivateTypeAliases(
		files:Array<TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Void {
		var publicNames = new Map<String, Bool>();
		var internalNames = new Map<String, Bool>();
		for (f in files) {
			for (d in f.decls) {
				var name:Null<String> = null;
				var vis:Null<TVisibility> = null;
				switch (d) {
					case DClass(c): name = c.name; vis = c.visibility;
					case DInterface(ifc): name = ifc.name; vis = ifc.visibility;
					case DEnum(en): name = en.name; vis = en.visibility;
					case DTypeAlias(an, av, _, _, _): name = an; vis = av;
					case _:
				}
				if (name != null) {
					if (vis == TVPublic) publicNames.set(name, true);
					else internalNames.set(name, true);
				}
			}
		}
		var isInternalOnly = function(fullName:String):Bool {
			if (fullName == null || fullName == "") return false;
			if (internalNames.exists(fullName) && !publicNames.exists(fullName)) return true;
			var dot = fullName.lastIndexOf(".");
			if (dot >= 0) {
				var shortName = fullName.substr(dot + 1);
				if (internalNames.exists(shortName) && !publicNames.exists(shortName)) return true;
			}
			return false;
		};
		var funcUsesInternalType = function(fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
			if (typeUsesPrivateType(fn.retType, isInternalOnly)) return true;
			var pi = 0;
			while (pi < fn.params.length) {
				if (typeUsesPrivateType(fn.params[pi].ty, isInternalOnly)) return true;
				pi = pi + 1;
			}
			return false;
		};
		var changed = true;
		while (changed) {
			changed = false;
			for (f in files) {
				var i = 0;
				while (i < f.decls.length) {
					switch (f.decls[i]) {
						case DTypeAlias(name, TVPublic, tps, target, span):
							if (typeUsesPrivateType(target, isInternalOnly)) {
								f.decls[i] = DTypeAlias(name, TVInternal, tps, target, span);
								publicNames.remove(name);
								internalNames.set(name, true);
								changed = true;
							}
						case DClass(c):
							for (fld in c.fields) {
								if (fld.visibility == TVPublic && typeUsesPrivateType(fld.ty, isInternalOnly)) {
									fld.visibility = TVInternal;
									changed = true;
								}
							}
							for (st in c.statics) {
								if (st.visibility == TVPublic && typeUsesPrivateType(st.ty, isInternalOnly)) {
									st.visibility = TVInternal;
									changed = true;
								}
							}
							if (c.ctor != null && c.ctor.visibility == TVPublic && funcUsesInternalType(c.ctor)) {
								c.ctor.visibility = TVInternal;
								changed = true;
							}
							for (m in c.methods) {
								if (m.visibility == TVPublic && funcUsesInternalType(m)) {
									m.visibility = TVInternal;
									changed = true;
								}
							}
							for (sm in c.staticMethods) {
								if (sm.visibility == TVPublic && funcUsesInternalType(sm)) {
									sm.visibility = TVInternal;
									changed = true;
								}
							}
						case DFunc(fn):
							if (fn.visibility == TVPublic && funcUsesInternalType(fn)) {
								fn.visibility = TVInternal;
								changed = true;
							}
						case DConst(fld):
							if (fld.visibility == TVPublic && typeUsesPrivateType(fld.ty, isInternalOnly)) {
								fld.visibility = TVInternal;
								changed = true;
							}
						case _:
					}
					i = i + 1;
				}
			}
		}
	}
	public static function lowerModule(
		mod:IrModule,
		outputPath:String,
		isTest:Bool,
		ctx:SwiftLowerCtx
	):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var effectiveCtx = ctx;
		if (ctx.isRecursiveEnum == null || ctx.isPrivateType == null) {
			var recursiveNames = ctx.isRecursiveEnum == null ? collectRecursiveEnums(mod) : [];
			var privateNames = ctx.isPrivateType == null ? collectPrivateTypeNames(mod) : [];
			var prevIsRecursive = ctx.isRecursiveEnum;
			var prevIsPrivate = ctx.isPrivateType;
			effectiveCtx = {
				lowerType: ctx.lowerType,
				lowerExpr: ctx.lowerExpr,
				ownership: ctx.ownership,
				isRecursiveEnum: prevIsRecursive != null ? prevIsRecursive : function(fullName:String):Bool {
					return containsString(recursiveNames, fullName);
				},
				isPrivateType: prevIsPrivate != null ? prevIsPrivate : function(fullName:String):Bool {
					return containsString(privateNames, fullName);
				}
			};
		}
		var decls = new Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var i = 0;
		while (i < mod.decls.length) {
			var lowered = lowerTypeDecl(mod.decls[i], effectiveCtx);
			var j = 0;
			while (j < lowered.length) {
				decls.push(lowered[j]);
				j = j + 1;
			}
			i = i + 1;
		}
		if (mod.dataTables != null && mod.dataTables.length > 0) {
			var sortedTables:Array<{table:bir.IrModule.IrDataTable, origIdx:Int}> = [];
			var ti = 0;
			while (ti < mod.dataTables.length) {
				sortedTables.push({table: mod.dataTables[ti], origIdx: ti});
				ti = ti + 1;
			}
			sortedTables.sort(function(a, b) {
				if (a.table.declOrder != b.table.declOrder) {
					return a.table.declOrder < b.table.declOrder ? -1 : 1;
				}
				return a.origIdx - b.origIdx;
			});
			var isBeepMod = mod.filePath != null && StringTools.endsWith(mod.filePath, ".beep");
			var modShortName = {
				var parts = mod.name.split(".");
				parts[parts.length - 1];
			};
			for (st in sortedTables) {
				decls.push(lowerDataTable(st.table, isBeepMod ? null : modShortName));
			}
		}
		return {
			moduleName: mod.name,
			outputPath: outputPath,
			isTest: isTest,
			headerComments: [],
			imports: [],
			requiredHelpers: [],
			decls: decls
		};
	}

	static function lowerDataTable(dt:bir.IrModule.IrDataTable, ?ownerPrefix:String):TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var vis:TVisibility = dt.isExported == false ? TVInternal : TVPublic;
		var elems:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		var elemTy:TType<SwiftTyExt> = switch (dt.kind) {
			case DKBytes:
				var u8Ty = CoreAst.uint8Type();
				for (b in dt.byteValues) {
					var clamped = b & 0xFF;
					elems.push(CoreAst.mkExpr(ELit(TLInt(Std.string(clamped), 8, false)), u8Ty, null));
				}
				u8Ty;
			case DKInts:
				var i32Ty = CoreAst.int32Type();
				for (v in dt.intValues) {
					elems.push(CoreAst.mkExpr(ELit(TLInt(Std.string(v), 32, true)), i32Ty, null));
				}
				i32Ty;
			case DKFloats:
				var f64Ty = CoreAst.floatType(64, FRNone);
				for (fv in dt.floatValues) {
					if (fv == "NaN") {
						elems.push(CoreAst.mkExpr(EQualifiedIdent("Double", "nan"), f64Ty, null));
					} else if (fv == "Infinity" || fv == "+Infinity") {
						elems.push(CoreAst.mkExpr(EQualifiedIdent("Double", "infinity"), f64Ty, null));
					} else if (fv == "-Infinity") {
						elems.push(CoreAst.mkExpr(EUnary(TUNeg, CoreAst.mkExpr(EQualifiedIdent("Double", "infinity"), f64Ty, null)), f64Ty, null));
					} else {
						elems.push(CoreAst.mkExpr(ELit(TLFloat(fv, 64)), f64Ty, null));
					}
				}
				f64Ty;
			case DKStrings:
				var strTy = CoreAst.stringType();
				for (sv in dt.stringValues) {
					elems.push(CoreAst.mkExpr(ELit(TLString(sv)), strTy, null));
				}
				strTy;
		};
		var arrTy = CoreAst.arrayType(elemTy, true);
		var initExpr = CoreAst.mkExpr(EArrayLit(elems), arrTy, null);
		var rawDtName = (ownerPrefix != null && ownerPrefix.length > 0)
			? (ownerPrefix + "_" + dt.name)
			: dt.name;
		return DConst({
			name: rawDtName,
			ty: arrTy,
			visibility: vis,
			mutability: TMConst,
			isStatic: false,
			init: initExpr,
			span: null
		});
	}

	public static function lowerModuleWithPlan(
		mod:IrModule,
		plan:EmitPlan,
		ctx:SwiftLowerCtx
	):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var route = EmitPlanBuilder.routeFor(plan, mod.name);
		var outPath = route != null ? route.outputRelPath : mod.name + ".swift";
		var isTest = route != null ? route.isTest : false;
		return lowerModule(mod, outPath, isTest, ctx);
	}

	public static function lowerTypeDecl(
		decl:IrTypeDecl,
		ctx:SwiftLowerCtx
	):Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		return switch (decl) {
			case IDClass(cls):
				lowerClass(cls, ctx);
			case IDInterface(iface):
				lowerInterface(iface, ctx);
			case IDEnum(en):
				if (SwiftLowerType.isStdResultEnum(en.fullName)) [] else [lowerEnum(en, ctx)];
			case IDTypedef(def):
				[lowerTypedef(def, ctx)];
			case IDAbstract(abs):
				lowerAbstract(abs, ctx);
		};
	}

	public static function lowerClass(
		cls:IrClassDecl,
		ctx:SwiftLowerCtx
	):Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		if (hasMeta(cls.meta, ":test")) {
			return [lowerTestSuite(cls, ctx)];
		}
		if (cls.classKind == CKTopLevel) {
			return lowerTopLevelClass(cls, ctx);
		}
		var isImplClass = cls.name.length > 6 && cls.name.substr(cls.name.length - 6) == "_Impl_";
		var vis:TVisibility = (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.PRIVATE) && !classHasTestMethod(cls) && !(isImplClass && classHasPublicMember(cls))) ? TVInternal : TVPublic;
		var isValueType = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE) || hasMeta(cls.meta, ":valueType");
		var isDataClass = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS);
		var isFinal = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.FINAL);
		var typeParams = lowerTypeParams(cls.typeParams, ctx);
		var superType:Null<TType<SwiftTyExt>> = (!isValueType && cls.superClass != null)
			? ctx.lowerType(cls.superClass)
			: null;
		var interfaces = new Array<TType<SwiftTyExt>>();
		var ii = 0;
		while (ii < cls.interfaces.length) {
			interfaces.push(ctx.lowerType(cls.interfaces[ii]));
			ii = ii + 1;
		}
		var sortedFields = sortIrFieldsByDeclOrder(cls.fields);
		var fields = new Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var methods = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var fi = 0;
		while (fi < sortedFields.length) {
			var f = sortedFields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(isFinalField, isConstField):
						fields.push(lowerField(f, isFinalField, isConstField, false, ctx));
					case IFKMethod(func):
						methods.push(lowerMethod(f, func, false, ctx, cls.typeParams));
				}
			}
			fi = fi + 1;
		}
		var sortedStatics = sortIrFieldsByDeclOrder(cls.statics);
		var statics = new Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var staticMethods = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var si = 0;
		while (si < sortedStatics.length) {
			var sf = sortedStatics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(isFinalStatic, isConstStatic):
						statics.push(lowerField(sf, isFinalStatic, isConstStatic, true, ctx));
					case IFKMethod(func):
						staticMethods.push(lowerMethod(sf, func, true, ctx, cls.typeParams));
				}
			}
			si = si + 1;
		}
		var ctor:Null<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = null;
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(ctorFunc):
					ctor = lowerMethod(cls.ctor, ctorFunc, false, ctx);
				case IFKVar(_, _):
			}
		}
		return [
			DClass({
				fullName: cls.fullName,
				name: cls.name,
				visibility: vis,
				isValueType: isValueType,
				isDataClass: isDataClass,
				isFinal: isFinal,
				typeParams: typeParams,
				superType: superType,
				interfaces: interfaces,
				ctor: ctor,
				fields: fields,
				methods: methods,
				statics: statics,
				staticMethods: staticMethods,
				span: cls.span
			})
		];
	}

	public static function lowerEnum(
		en:IrEnumDecl,
		ctx:SwiftLowerCtx
	):TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var vis:TVisibility = IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.PRIVATE) ? TVInternal : TVPublic;
		var typeParams = lowerTypeParams(en.typeParams, ctx);
		var variants = new Array<TEnumVariant<SwiftTyExt>>();
		var i = 0;
		while (i < en.ctors.length) {
			variants.push(lowerEnumVariant(en.ctors[i], ctx));
			i = i + 1;
		}
		var recursive = (ctx.isRecursiveEnum != null && ctx.isRecursiveEnum(en.fullName)) || isEnumRecursive(en);
		var decl:TEnumDecl<SwiftTyExt> = {
			fullName: en.fullName,
			name: en.name,
			visibility: vis,
			typeParams: typeParams,
			variants: variants,
			isSealed: false,
			isIndirect: recursive,
			span: en.span
		};
		if (recursive) {
			return DExt(SDIndirectEnum(decl));
		}
		return DEnum(decl);
	}

	static function isMutableContainerFieldType(ty:Null<TType<SwiftTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(inner): isMutableContainerFieldType(inner);
			case TTyArray(_, _): true;
			case TTyScalar(TSBytes): true;
			case TTyNamed(_, nm, _): nm == "Dictionary" || nm == "Array";
			case _: false;
		};
	}

	public static function lowerTypedef(
		def:IrTypedefDecl,
		ctx:SwiftLowerCtx
	):TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var vis:TVisibility = IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.PRIVATE) ? TVInternal : TVPublic;
		var typeParams = lowerTypeParams(def.typeParams, ctx);
		switch (def.target) {
			case TAnon(_, anonFields) if (anonFields.length > 0):
				var sig = brbr.policy.PolicyQueries.structureSignature(anonFields);
				var existingCanon = canonicalStructTypedefs.get(sig);
				if (existingCanon != null && existingCanon != def.name) {
					var aliasTarget = CoreAst.namedType(existingCanon, existingCanon, []);
					var canonVis = canonicalStructTypedefVis.get(sig);
					var aliasVis = (vis == TVPublic && (canonVis == TVInternal || typeUsesPrivateType(aliasTarget, ctx.isPrivateType))) ? TVInternal : vis;
					return DTypeAlias(
						def.name,
						aliasVis,
						typeParams,
						aliasTarget,
						def.span
					);
				}
				if (existingCanon == null) {
					canonicalStructTypedefs.set(sig, def.name);
					canonicalStructTypedefVis.set(sig, vis);
				}
				var fields = new Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				var i = 0;
				while (i < anonFields.length) {
					var af = anonFields[i];
					var fieldTy = ctx.lowerType(af.ty);
					if (af.isOptional) {
						var isAlreadyNullable = switch (fieldTy) {
							case TTyNullable(_): true;
							case _: false;
						};
						if (!isAlreadyNullable) {
							fieldTy = CoreAst.nullableType(fieldTy);
						}
					}
					fields.push({
						name: af.name,
						ty: fieldTy,
						visibility: TVPublic,
						mutability: af.isFinal ? TMLet : TMVar,
						isStatic: false,
						init: null,
						span: def.span
					});
					i = i + 1;
				}
				var hasMutableContainer = false;
				for (fld in fields) {
					if (isMutableContainerFieldType(fld.ty)) {
						hasMutableContainer = true;
						break;
					}
				}
				return DClass({
					fullName: def.fullName,
					name: def.name,
					visibility: vis,
					isValueType: !hasMutableContainer,
					isDataClass: !hasMutableContainer,
					isFinal: hasMutableContainer,
					typeParams: typeParams,
					superType: null,
					interfaces: [],
					ctor: null,
					fields: fields,
					methods: [],
					statics: [],
					staticMethods: [],
					span: def.span
				});
			case _:
				var aliasTarget = ctx.lowerType(def.target);
				var aliasVis = (vis == TVPublic && typeUsesPrivateType(aliasTarget, ctx.isPrivateType)) ? TVInternal : vis;
				return DTypeAlias(def.name, aliasVis, typeParams, aliasTarget, def.span);
		}
	}

	public static function lowerTestSuite(
		cls:IrClassDecl,
		ctx:SwiftLowerCtx
	):TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var helpers = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var staticHelpers = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var cases = new Array<TTestCase<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			switch (sf.kind) {
				case IFKMethod(func):
					var isTestMeta = hasMeta(sf.meta, ":test");
					var role = TestLoweringPass.classifyTestClassMember(
						isTestMeta,
						true,
						sf.isPublic,
						isResultType(func.retTy)
					);
					switch (role) {
						case TMRTestCase(returnsResult):
							cases.push({
								suiteName: cls.name,
								name: sf.name,
								returnsResult: returnsResult,
								body: func.body != null ? lowerBlockStmts(func.body, ctx) : [],
								span: sf.span
							});
						case TMRStaticHelper:
							staticHelpers.push(lowerMethod(sf, func, true, ctx));
						case TMRPrivateHelper:
							helpers.push(lowerMethod(sf, func, false, ctx));
						case TMRInvalidPublicMember(_):
							staticHelpers.push(lowerMethod(sf, func, true, ctx));
					}
				case IFKVar(_, _):
			}
			si = si + 1;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			switch (f.kind) {
				case IFKMethod(func):
					var isTestMeta = hasMeta(f.meta, ":test");
					var role = TestLoweringPass.classifyTestClassMember(
						isTestMeta,
						false,
						f.isPublic,
						isResultType(func.retTy)
					);
					switch (role) {
						case TMRTestCase(returnsResult):
							cases.push({
								suiteName: cls.name,
								name: f.name,
								returnsResult: returnsResult,
								body: func.body != null ? lowerBlockStmts(func.body, ctx) : [],
								span: f.span
							});
						case TMRStaticHelper:
							staticHelpers.push(lowerMethod(f, func, true, ctx));
						case TMRPrivateHelper:
							helpers.push(lowerMethod(f, func, false, ctx));
						case TMRInvalidPublicMember(_):
							helpers.push(lowerMethod(f, func, false, ctx));
					}
				case IFKVar(_, _):
			}
			fi = fi + 1;
		}
		return DExt(SDAccessControl(SALPublic, DTestSuite(cls.name, helpers, staticHelpers, cases, cls.span)));
	}

	static function classHasTestMethod(cls:IrClassDecl):Bool {
		var si = 0;
		while (si < cls.statics.length) {
			if (hasMeta(cls.statics[si].meta, ":test")) {
				return true;
			}
			si = si + 1;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			if (hasMeta(cls.fields[fi].meta, ":test")) {
				return true;
			}
			fi = fi + 1;
		}
		return false;
	}

	static function classHasPublicMember(cls:IrClassDecl):Bool {
		var si = 0;
		while (si < cls.statics.length) {
			if (cls.statics[si].isPublic) {
				return true;
			}
			si = si + 1;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			if (cls.fields[fi].isPublic) {
				return true;
			}
			fi = fi + 1;
		}
		return false;
	}

	public static function lowerStmt(
		expr:IrExpr,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		switch (expr.kind) {
			case EMeta(meta, inner) if (meta != null && SwiftLowerExpr.isVmMoveMetaName(meta.name)):
				var isVoidMove = switch (expr.ty) {
					case TVoid: true;
					case _: false;
				};
				if (!isVoidMove) {
					return lowerStmt(inner, ctx);
				}
			case _:
		}
		if (SwiftLowerExpr.isVmOnlyOpExpr(expr)) {
			return SBlock([], expr.span);
		}
		return switch (expr.kind) {
			case EBlock(stmts):
				SBlock(lowerBlock(stmts, ctx), expr.span);
			case EVar(v, init):
				lowerVar(v, init, expr.span, ctx);
			case EIf(cond, thenBranch, elseBranch):
				lowerIf(cond, thenBranch, elseBranch, expr.span, ctx);
			case EWhile(cond, body, isDoWhile):
				lowerWhile(cond, body, isDoWhile, expr.span, ctx);
			case ERangeFor(iterVar, startExpr, endExpr, body):
				lowerRangeFor(iterVar, startExpr, endExpr, body, expr.span, ctx);
			case ESwitch(subject, cases, defaultBody, _):
				lowerSwitch(subject, cases, defaultBody, expr.span, ctx);
			case ETry(body, catches):
				lowerTry(body, catches, expr.span, ctx);
			case EThrow(value):
				SThrow(ctx.lowerExpr(value), expr.span);
			case EReturn(value):
				if (value != null) {
					switch (value.kind) {
						case ESwitch(subj, cases, defBody, _):
							lowerReturnSwitch(subj, cases, defBody, expr.span, ctx);
						case EMeta(_, inner):
							switch (inner.kind) {
								case ESwitch(subj, cases, defBody, _):
									lowerReturnSwitch(subj, cases, defBody, expr.span, ctx);
								case _:
									SReturn(ctx.lowerExpr(value), expr.span);
							}
						case _:
							SReturn(ctx.lowerExpr(value), expr.span);
					}
				} else {
					SReturn(null, expr.span);
				}
			case EBinOp(BOAssign, lhs, rhs):
				SAssign(ctx.lowerExpr(lhs), null, ctx.lowerExpr(rhs), expr.span);
			case EBinOp(BOAssignOp(innerOp), lhs, rhs):
				SAssign(ctx.lowerExpr(lhs), mapAssignBinOp(innerOp), ctx.lowerExpr(rhs), expr.span);
			case EBreak:
				SBreak(expr.span);
			case EContinue:
				SContinue(expr.span);
			case EFunction(func):
				SExpr(lowerFunctionExpr(func, expr.ty, expr.span, ctx), expr.span);
			case EMeta(_, inner):
				lowerStmt(inner, ctx);
			case _:
				SExpr(ctx.lowerExpr(expr), expr.span);
		};
	}

	public static function lowerBlockStmts(
		expr:IrExpr,
		ctx:SwiftLowerCtx
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		return switch (expr.kind) {
			case EBlock(stmts):
				lowerBlock(stmts, ctx);
			case EMeta(_, inner):
				lowerBlockStmts(inner, ctx);
			case _:
				[lowerStmt(expr, ctx)];
		};
	}

	public static function lowerBlock(
		stmts:Array<IrExpr>,
		ctx:SwiftLowerCtx
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			var isTailMove = i == stmts.length - 1 && switch (s.kind) {
				case EMeta(meta, _):
					meta != null && SwiftLowerExpr.isVmMoveMetaName(meta.name) && switch (s.ty) {
						case TVoid: false;
						case _: true;
					};
				case _: false;
			};
			if (isTailMove || !SwiftLowerExpr.isVmOnlyOpExpr(s)) {
				var lifted = tryLiftVarSwitchWithReturn(s, ctx);
				if (lifted != null) {
					for (ls in lifted) {
						out.push(ls);
					}
				} else {
					out.push(lowerStmt(s, ctx));
				}
			}
			i = i + 1;
		}
		return out;
	}

	static function irExprContainsReturn(e:Null<IrExpr>):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EReturn(_): true;
			case EFunction(_): false;
			case EBlock(ss):
				var found = false;
				for (st in ss) if (irExprContainsReturn(st)) { found = true; break; }
				found;
			case EIf(_, t, f): irExprContainsReturn(t) || irExprContainsReturn(f);
			case ESwitch(_, cs, defB, _):
				var found = irExprContainsReturn(defB);
				if (!found) {
					for (c in cs) if (irExprContainsReturn(c.body)) { found = true; break; }
				}
				found;
			case EMeta(_, inner) | ECast(inner, _): irExprContainsReturn(inner);
			case EWhile(_, b, _) | ERangeFor(_, _, _, b): irExprContainsReturn(b);
			case ETry(b, cs):
				var found = irExprContainsReturn(b);
				if (!found) {
					for (c in cs) if (irExprContainsReturn(c.body)) { found = true; break; }
				}
				found;
			case _: false;
		};
	}

	static function wrapTailWithAssign(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targetName:String,
		targetTy:TType<SwiftTyExt>,
		span:IrSpan
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (stmts.length == 0) return stmts;
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		switch (out[lastIdx]) {
			case SExpr(e, sp):
				var isFatal = switch (e.kind) {
					case ECall(TCTFreeFunc("fatalError", _), _): true;
					case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
					case _: false;
				};
				if (!isFatal) {
					out[lastIdx] = SAssign(CoreAst.mkExpr(EIdent(targetName), targetTy, sp), null, e, sp);
				}
			case SBlock(inner, sp):
				out[lastIdx] = SBlock(wrapTailWithAssign(inner, targetName, targetTy, sp), sp);
			case SIf(cond, thenB, elseB, sp):
				var wt = wrapTailWithAssign(thenB, targetName, targetTy, sp);
				var we = elseB != null ? wrapTailWithAssign(elseB, targetName, targetTy, sp) : null;
				out[lastIdx] = SIf(cond, wt, we, sp);
			case SSwitch(subj, arms, defArm, sp):
				var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (a in arms) {
					outArms.push({pattern: a.pattern, guard: a.guard, body: wrapTailWithAssign(a.body, targetName, targetTy, sp)});
				}
				var outDef = defArm != null ? wrapTailWithAssign(defArm, targetName, targetTy, sp) : null;
				out[lastIdx] = SSwitch(subj, outArms, outDef, sp);
			case SReturn(_, _) | SThrow(_, _):
			case _:
		}
		return out;
	}

	static function wrapTailWithAssignExpr(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targetExpr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		span:IrSpan
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (stmts.length == 0) return stmts;
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		switch (out[lastIdx]) {
			case SExpr(e, sp):
				var isFatal = switch (e.kind) {
					case ECall(TCTFreeFunc("fatalError", _), _): true;
					case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
					case _: false;
				};
				if (!isFatal) {
					out[lastIdx] = SAssign(targetExpr, null, e, sp);
				}
			case SBlock(inner, sp):
				out[lastIdx] = SBlock(wrapTailWithAssignExpr(inner, targetExpr, sp), sp);
			case SIf(cond, thenB, elseB, sp):
				var wt = wrapTailWithAssignExpr(thenB, targetExpr, sp);
				var we = elseB != null ? wrapTailWithAssignExpr(elseB, targetExpr, sp) : null;
				out[lastIdx] = SIf(cond, wt, we, sp);
			case SSwitch(subj, arms, defArm, sp):
				var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (a in arms) {
					outArms.push({pattern: a.pattern, guard: a.guard, body: wrapTailWithAssignExpr(a.body, targetExpr, sp)});
				}
				var outDef = defArm != null ? wrapTailWithAssignExpr(defArm, targetExpr, sp) : null;
				out[lastIdx] = SSwitch(subj, outArms, outDef, sp);
			case SReturn(_, _) | SThrow(_, _):
			case _:
		}
		return out;
	}

	static function tryLiftAssignSwitchExpr(
		targetExpr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		rhs:IrExpr,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> {
		var sw = rhs;
		var prefixIr = new Array<IrExpr>();
		while (true) {
			switch (sw.kind) {
				case EMeta(_, inner): sw = inner;
				case EBlock(ss) if (ss.length > 0):
					for (pi in 0...(ss.length - 1)) prefixIr.push(ss[pi]);
					sw = ss[ss.length - 1];
				case _: break;
			}
		}
		return switch (sw.kind) {
			case ESwitch(subject, cases, defaultBody, _):
				var hasRet = irExprContainsReturn(defaultBody);
				if (!hasRet) {
					for (c in cases) if (irExprContainsReturn(c.body)) { hasRet = true; break; }
				}
				if (!hasRet) return null;
				var loweredSubject = ctx.lowerExpr(subject);
				var subjectIsEnum = isEnumType(subject.ty);
				var arms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				var loweredDefault:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> = defaultBody != null
					? wrapTailWithAssignExpr(lowerBlockStmts(defaultBody, ctx), targetExpr, span)
					: null;
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					if (isNullDefaultCase(c.values)) {
						loweredDefault = wrapTailWithAssignExpr(lowerBlockStmts(c.body, ctx), targetExpr, span);
					} else {
						var splitArms = trySplitMultiPatternEnumCase(c, subjectIsEnum, false, span, ctx);
						if (splitArms != null) {
							for (sa in splitArms) {
								arms.push({
									pattern: sa.pattern,
									guard: sa.guard,
									body: wrapTailWithAssignExpr(sa.body, targetExpr, span)
								});
							}
						} else {
							var pat = lowerSwitchPatterns(c.values, subjectIsEnum, ctx);
							arms.push({
								pattern: pat,
								guard: null,
								body: wrapTailWithAssignExpr(lowerBlockStmts(c.body, ctx), targetExpr, span)
							});
						}
					}
					ci = ci + 1;
				}
				if (loweredDefault == null) {
					loweredDefault = [
						SExpr(
							CoreAst.mkExpr(
								ECall(TCTFreeFunc("fatalError", null), [CoreAst.mkExpr(ELit(TLString("unreachable switch")), CoreAst.stringType(), span)]),
								CoreAst.voidType(),
								span
							),
							span
						)
					];
				}
				var resultStmts = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (pIr in prefixIr) {
					if (!SwiftLowerExpr.isVmOnlyOpExpr(pIr)) {
						resultStmts.push(lowerStmt(pIr, ctx));
					}
				}
				resultStmts.push(SSwitch(loweredSubject, arms, loweredDefault, sw.span));
				resultStmts;
			case _: null;
		};
	}

	static function tryLiftVarSwitchWithReturn(
		s:IrExpr,
		ctx:SwiftLowerCtx
	):Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> {
		switch (s.kind) {
			case EBinOp(BOAssign, lhs, rhs):
				var targetExpr = ctx.lowerExpr(lhs);
				return tryLiftAssignSwitchExpr(targetExpr, rhs, s.span, ctx);
			case EVar(v, init) if (init != null):
				var ty:TType<SwiftTyExt> = ctx.lowerType(v.ty);
				var mutability:TMutability = v.isMutable ? TMVar : TMLet;
				var escapedName = SwiftNameEscape.escape(v.name);
				var targetExpr = CoreAst.mkExpr(EIdent(escapedName), ty, s.span);
				var lifted = tryLiftAssignSwitchExpr(targetExpr, init, s.span, ctx);
				if (lifted != null) {
					var out = [SLocal(escapedName, ty, mutability, null, s.span)];
					for (st in lifted) out.push(st);
					return out;
				}
				switch (init.kind) {
					case EIf(cond, thenE, elseE) if (elseE != null):
						var lt = tryLiftAssignSwitchExpr(targetExpr, thenE, s.span, ctx);
						var le = tryLiftAssignSwitchExpr(targetExpr, elseE, s.span, ctx);
						if (lt != null || le != null) {
							var thenStmts = lt != null ? lt : [SAssign(targetExpr, null, ctx.lowerExpr(thenE), thenE.span)];
							var elseStmts = le != null ? le : [SAssign(targetExpr, null, ctx.lowerExpr(elseE), elseE.span)];
							return [
								SLocal(escapedName, ty, mutability, null, s.span),
								SIf(ctx.lowerExpr(cond), thenStmts, elseStmts, init.span)
							];
						}
					case _:
				}
				return null;
			case _:
				return null;
		}
	}

	static function sortIrFieldsByDeclOrder(fields:Array<IrField>):Array<IrField> {
		var indexed:Array<{field:IrField, origIdx:Int}> = [];
		var i = 0;
		while (i < fields.length) {
			indexed.push({field: fields[i], origIdx: i});
			i = i + 1;
		}
		indexed.sort(function(a, b) {
			if (a.field.declOrder != b.field.declOrder) {
				return a.field.declOrder < b.field.declOrder ? -1 : 1;
			}
			return a.origIdx - b.origIdx;
		});
		var out:Array<IrField> = [];
		for (item in indexed) {
			out.push(item.field);
		}
		return out;
	}

	public static function lowerVar(
		v:IrVar,
		init:Null<IrExpr>,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var ty:Null<TType<SwiftTyExt>> = ctx.lowerType(v.ty);
		if (init != null) {
			switch (init.kind) {
				case EFunction(fn):
					var hasInout = false;
					var ai = 0;
					while (ai < fn.args.length) {
						if (fn.args[ai].isInout) {
							hasInout = true;
							break;
						}
						ai = ai + 1;
					}
					if (hasInout) {
						var fnParams:Array<TFnParamType<SwiftTyExt>> = [];
						ai = 0;
						while (ai < fn.args.length) {
							var arg = fn.args[ai];
							var pTy = ctx.lowerType(arg.ty);
							if (arg.isInout) {
								pTy = TTyExt(STInOut(pTy));
							}
							fnParams.push({
								name: arg.name != "" ? arg.name : null,
								ty: pTy,
								isOptional: arg.isOptional == true
							});
							ai = ai + 1;
						}
						ty = TTyFn(fnParams, ctx.lowerType(fn.retTy));
					}
				case _:
			}
		}
		var mutability:TMutability = v.isMutable ? TMVar : TMLet;
		var loweredInit:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = if (init != null) {
			var isVoidInit = switch (ty) {
				case TTyScalar(TSVoid | TSUnit): true;
				case _: switch (init.ty) {
					case TVoid: true;
					case _: false;
				};
			};
			if (isVoidInit && SwiftLowerExpr.isVmOnlyOpExpr(init)) {
				CoreAst.mkExpr(ETupleLit([]), CoreAst.voidType(), init.span);
			} else {
				ctx.lowerExpr(init);
			}
		} else {
			null;
		};
		if (init != null && loweredInit != null) {
			switch (v.ty) {
				case TError:
					switch (init.kind) {
						case ECall(callee, _):
							switch (callee.kind) {
								case EField(targetExpr, _, true):
									switch (targetExpr.ty) {
										case TTypeRef(innerTy):
											switch (innerTy) {
												case TEnum(_, _):
													ty = ctx.lowerType(innerTy);
												case _:
											}
										case _:
									}
								case _:
							}
						case _:
					}
					var isStillAny = switch (ty) {
						case TTyNamed("Swift.Any", _, _): true;
						case _: false;
					};
					if (isStillAny && loweredInit.ty != null) {
						var initIsConcrete = switch (loweredInit.ty) {
							case TTyNamed("Swift.Any", _, _): false;
							case TTyScalar(TSVoid): false;
							case _: true;
						};
						if (initIsConcrete) {
							ty = loweredInit.ty;
						}
					}
				case _:
			}
			var tgtNullable = switch (ty) {
				case null: true;
				case TTyNullable(_): true;
				case _: false;
			};
			if (!tgtNullable) {
				switch (loweredInit.kind) {
					case ECond(c, t, f):
						var nt = switch (t.kind) {
							case ECall(TCTMethod(_, "popLast"), _):
								CoreAst.mkExpr(EExt(SEForceUnwrap(t)), ty, t.span);
							case _: t;
						};
						var nf = switch (f.kind) {
							case ECall(TCTMethod(_, "popLast"), _):
								CoreAst.mkExpr(EExt(SEForceUnwrap(f)), ty, f.span);
							case _: f;
						};
						if (nt != t || nf != f) {
							loweredInit = CoreAst.mkExpr(ECond(c, nt, nf), ty, loweredInit.span);
						}
					case ECall(TCTMethod(_, "popLast"), _):
						loweredInit = CoreAst.mkExpr(EExt(SEForceUnwrap(loweredInit)), ty, loweredInit.span);
					case _:
				}
			}
		}
		return SLocal(v.name, ty, mutability, loweredInit, span);
	}

	public static function lowerIf(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var loweredCond = ctx.lowerExpr(cond);
		var thenStmts = lowerBlockStmts(thenBranch, ctx);
		var elseStmts:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> = elseBranch != null
			? lowerBlockStmts(elseBranch, ctx)
			: null;
		return SIf(loweredCond, thenStmts, elseStmts, span);
	}

	public static function lowerWhile(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var bodyStmts = lowerBlockStmts(body, ctx);
		if (!isDoWhile) {
			switch (cond.kind) {
				case ECall(callee, callArgs) if (callArgs.length == 0):
					switch (callee.kind) {
						case EField(iterTarget, "iterator", false) if (bodyStmts.length >= 1):
							switch (bodyStmts[0]) {
								case SLocal(itemName, _, _, null, _):
									var loweredIter = ctx.lowerExpr(iterTarget);
									var escItem = itemName == "_" ? "_" : SwiftNameEscape.escape(itemName);
									return SForIter(escItem, loweredIter, bodyStmts.slice(1), span);
								case _:
							}
						case EField(_, "keys" | "values", false) if (bodyStmts.length >= 1):
							switch (bodyStmts[0]) {
								case SLocal(itemName, _, _, null, _):
									var loweredIter = ctx.lowerExpr(cond);
									var escItem = itemName == "_" ? "_" : SwiftNameEscape.escape(itemName);
									return SForIter(escItem, loweredIter, bodyStmts.slice(1), span);
								case _:
							}
						case _:
					}
				case _:
			}
		}
		var loweredCond = ctx.lowerExpr(cond);
		if (isDoWhile) {
			return SDoWhile(bodyStmts, loweredCond, span);
		}
		return SWhile(loweredCond, bodyStmts, span);
	}

	public static function lowerRangeFor(
		iterVar:IrVar,
		startExpr:IrExpr,
		endExpr:IrExpr,
		body:IrExpr,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var escIter = iterVar.name == "_" ? "_" : SwiftNameEscape.escape(iterVar.name);
		return SForRange(
			escIter,
			ctx.lowerExpr(startExpr),
			ctx.lowerExpr(endExpr),
			false,
			lowerBlockStmts(body, ctx),
			span
		);
	}

	public static function lowerForIter(
		itemName:String,
		iterExpr:IrExpr,
		body:IrExpr,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var escItem = itemName == "_" ? "_" : SwiftNameEscape.escape(itemName);
		return SForIter(
			escItem,
			ctx.lowerExpr(iterExpr),
			lowerBlockStmts(body, ctx),
			span
		);
	}

	public static function lowerSwitch(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var loweredSubject = ctx.lowerExpr(subject);
		var subjectIsEnum = isEnumType(subject.ty);
		var arms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var loweredDefault:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> = defaultBody != null
			? lowerBlockStmts(defaultBody, ctx)
			: null;
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			if (isNullDefaultCase(c.values)) {
				loweredDefault = lowerBlockStmts(c.body, ctx);
			} else {
				var splitArms = trySplitMultiPatternEnumCase(c, subjectIsEnum, false, span, ctx);
				if (splitArms != null) {
					var si = 0;
					while (si < splitArms.length) {
						arms.push(splitArms[si]);
						si = si + 1;
					}
				} else {
					var pat = lowerSwitchPatterns(c.values, subjectIsEnum, ctx);
					arms.push({
						pattern: pat,
						guard: null,
						body: lowerBlockStmts(c.body, ctx)
					});
				}
			}
			ci = ci + 1;
		}
		return SSwitch(loweredSubject, arms, loweredDefault, span);
	}

	public static function lowerTry(
		body:IrExpr,
		catches:Array<IrCatch>,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var tryStmts = lowerBlockStmts(body, ctx);
		if (catches.length == 0) {
			return SBlock(tryStmts, span);
		}
		if (catches.length == 1) {
			var c = catches[0];
			var catchTy:Null<TType<SwiftTyExt>> = isUntypedCatch(c.local.ty) ? null : ctx.lowerType(c.local.ty);
			var escErr = c.local.name == "_" ? "_" : SwiftNameEscape.escape(c.local.name);
			return STryCatch(tryStmts, escErr, catchTy, lowerBlockStmts(c.body, ctx), null, span);
		}
		var clauses = new Array<SwiftCatchClause>();
		var i = 0;
		while (i < catches.length) {
			var c = catches[i];
			var bodyStmts = lowerBlockStmts(c.body, ctx);
			var escErr = c.local.name == "_" ? "_" : SwiftNameEscape.escape(c.local.name);
			if (isUntypedCatch(c.local.ty)) {
				if (c.local.name == "_") {
					clauses.push(SCCWildcard(bodyStmts));
				} else {
					clauses.push(SCCBind(escErr, bodyStmts));
				}
			} else {
				clauses.push(SCCType(escErr, ctx.lowerType(c.local.ty), bodyStmts));
			}
			i = i + 1;
		}
		return SExt(SSDoCatchTyped(tryStmts, clauses));
	}

	public static function lowerFunctionExpr(
		func:IrFunc,
		exprTy:IrType,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var params = lowerParams(func.args, ctx);
		var retTy = ctx.lowerType(func.retTy);
		var bodyStmts = func.body != null ? lowerBlockStmts(func.body, ctx) : [];
		return CoreAst.mkExpr(
			ELambda(params, retTy, TLBBlock(bodyStmts)),
			ctx.lowerType(exprTy),
			span
		);
	}

	static function lowerInterface(
		iface:IrClassDecl,
		ctx:SwiftLowerCtx
	):Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var vis:TVisibility = IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.PRIVATE) ? TVInternal : TVPublic;
		var typeParams = lowerTypeParams(iface.typeParams, ctx);
		var superInterfaces = new Array<TType<SwiftTyExt>>();
		var si = 0;
		while (si < iface.interfaces.length) {
			superInterfaces.push(ctx.lowerType(iface.interfaces[si]));
			si = si + 1;
		}
		var fields = new Array<{name:String, ty:TType<SwiftTyExt>, isReadOnly:Bool}>();
		var methods = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var fi = 0;
		while (fi < iface.fields.length) {
			var f = iface.fields[fi];
			switch (f.kind) {
				case IFKVar(isFinalField, isConstField):
					fields.push({
						name: f.name,
						ty: ctx.lowerType(f.ty),
						isReadOnly: isFinalField || isConstField
					});
				case IFKMethod(func):
					methods.push(lowerMethod(f, func, false, ctx));
			}
			fi = fi + 1;
		}
		return [
			DInterface({
				fullName: iface.fullName,
				name: iface.name,
				visibility: vis,
				typeParams: typeParams,
				superInterfaces: superInterfaces,
				fields: fields,
				methods: methods,
				span: iface.span
			})
		];
	}

	static function lowerAbstract(
		abs:IrAbstractDecl,
		ctx:SwiftLowerCtx
	):Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN) || hasMeta(abs.meta, ":swiftNativeType")) {
			return [];
		}
		var vis:TVisibility = IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.PRIVATE) ? TVInternal : TVPublic;
		var typeParams = lowerTypeParams(abs.typeParams, ctx);
		var aliasTarget = ctx.lowerType(abs.underlying);
		var aliasVis = (vis == TVPublic && typeUsesPrivateType(aliasTarget, ctx.isPrivateType)) ? TVInternal : vis;
		return [DTypeAlias(abs.name, aliasVis, typeParams, aliasTarget, abs.span)];
	}

	static function lowerTopLevelClass(
		cls:IrClassDecl,
		ctx:SwiftLowerCtx
	):Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(isFinalStatic, isConstStatic):
						out.push(DConst(lowerField(sf, isFinalStatic, isConstStatic, false, ctx)));
					case IFKMethod(func):
						out.push(DFunc(lowerMethod(sf, func, false, ctx)));
				}
			}
			si = si + 1;
		}
		return out;
	}

	static function lowerEnumVariant(
		ctor:IrEnumCtor,
		ctx:SwiftLowerCtx
	):TEnumVariant<SwiftTyExt> {
		var fields = new Array<{name:String, ty:TType<SwiftTyExt>}>();
		var i = 0;
		while (i < ctor.args.length) {
			var arg = ctor.args[i];
			fields.push({
				name: arg.name,
				ty: ctx.lowerType(arg.ty)
			});
			i = i + 1;
		}
		return {
			name: ctor.name,
			index: ctor.index,
			fields: fields,
			span: ctor.span
		};
	}

	static function lowerField(
		f:IrField,
		isFinalField:Bool,
		isConstField:Bool,
		isStatic:Bool,
		ctx:SwiftLowerCtx
	):TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var loweredFieldTy = ctx.lowerType(f.ty);
		var isSwiftDictValue = switch (loweredFieldTy) {
			case TTyNamed(_, "Dictionary", _): true;
			case _: false;
		};
		var isSwiftValueCollection = switch (loweredFieldTy) {
			case TTyArray(_, _) | TTyNullable(TTyArray(_, _)): true;
			case TTyScalar(TSString): !isStatic;
			case TTyNamed(name, _, _) if (name == "StringBuf" || name == "std.StringBuf" || name == "BoringStringBuf" || name == "haxe.io.Bytes" || name == "Bytes"): true;
			case _: false;
		};
		var mutability:TMutability = if (isSwiftDictValue) {
			TMVar;
		} else if (isConstField && !isSwiftValueCollection) {
			TMConst;
		} else if (isFinalField || f.isFinal || isConstField) {
			TMLet;
		} else {
			TMVar;
		};
		var loweredInit = f.init != null ? ctx.lowerExpr(f.init) : null;
		if (loweredInit != null) {
			var isNilInit = switch (loweredInit.kind) {
				case ELit(TLNull): true;
				case _: false;
			};
			var isAlreadyNullable = switch (loweredFieldTy) {
				case TTyNullable(_): true;
				case _: false;
			};
			if (isNilInit && !isAlreadyNullable) {
				loweredFieldTy = CoreAst.nullableType(loweredFieldTy);
			}
		}
		return {
			name: f.name,
			ty: loweredFieldTy,
			visibility: (f.isPublic || hasMeta(f.meta, ":allow")) ? TVPublic : TVInternal,
			mutability: mutability,
			isStatic: isStatic,
			init: loweredInit,
			span: f.span
		};
	}

	static function lowerMethod(
		f:IrField,
		func:IrFunc,
		isStatic:Bool,
		ctx:SwiftLowerCtx,
		?ownerTypeParams:Array<IrTypeParamInfo>
	):TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var loweredParams = lowerParams(func.args, ctx);
		var loweredRet = ctx.lowerType(func.retTy);
		var methodTypeParams = filterTypeParamsUsedInSignature(
			collectMethodTypeParams(func, ownerTypeParams, ctx),
			loweredParams,
			loweredRet
		);
		var methodVis:TVisibility = (f.isPublic || hasMeta(f.meta, ":test") || hasMeta(f.meta, ":allow")) ? TVPublic : TVInternal;
		if (methodVis == TVPublic && signatureUsesPrivateType(loweredParams, loweredRet, ctx.isPrivateType)) {
			methodVis = TVInternal;
		}
		return {
			name: f.name,
			visibility: methodVis,
			typeParams: methodTypeParams,
			params: loweredParams,
			retType: loweredRet,
			body: func.body != null ? lowerBlockStmts(func.body, ctx) : null,
			isStatic: isStatic,
			isAsync: false,
			isOverride: f.isOverride,
			span: f.span
		};
	}

	static function isPrivateTypeName(fullName:String, isPrivateType:Null<String->Bool>):Bool {
		if (isPrivateType == null || fullName == null || fullName == "") return false;
		if (isPrivateType(fullName)) return true;
		var shortIdx = fullName.lastIndexOf(".");
		if (shortIdx >= 0 && isPrivateType(fullName.substr(shortIdx + 1))) return true;
		return false;
	}

	static function typeUsesPrivateType(ty:TType<SwiftTyExt>, isPrivateType:Null<String->Bool>):Bool {
		if (ty == null || isPrivateType == null) return false;
		return switch (ty) {
			case TTyNamed(fullName, _, args):
				if (isPrivateTypeName(fullName, isPrivateType)) return true;
				var found = false;
				var i = 0;
				while (i < args.length) {
					if (typeUsesPrivateType(args[i], isPrivateType)) { found = true; break; }
					i = i + 1;
				}
				found;
			case TTyNullable(inner) | TTyArray(inner, _):
				typeUsesPrivateType(inner, isPrivateType);
			case TTyTuple(elems):
				var found = false;
				var i = 0;
				while (i < elems.length) {
					if (typeUsesPrivateType(elems[i], isPrivateType)) { found = true; break; }
					i = i + 1;
				}
				found;
			case TTyFn(params, ret):
				var found = typeUsesPrivateType(ret, isPrivateType);
				var i = 0;
				while (!found && i < params.length) {
					if (typeUsesPrivateType(params[i].ty, isPrivateType)) found = true;
					i = i + 1;
				}
				found;
			case TTyResult(ok, err):
				typeUsesPrivateType(ok, isPrivateType) || typeUsesPrivateType(err, isPrivateType);
			case TTyExt(ext):
				switch (ext) {
					case STExistential(name):
						isPrivateTypeName(name, isPrivateType);
					case STImplicitUnwrap(inner) | STInOut(inner) | STEscaping(inner) | STArraySlice(inner):
						typeUsesPrivateType(inner, isPrivateType);
				}
			case _:
				false;
		};
	}

	static function signatureUsesPrivateType(
		params:Array<TParam<SwiftTyExt>>,
		ret:TType<SwiftTyExt>,
		isPrivateType:Null<String->Bool>
	):Bool {
		if (isPrivateType == null) return false;
		if (typeUsesPrivateType(ret, isPrivateType)) return true;
		var i = 0;
		while (i < params.length) {
			if (typeUsesPrivateType(params[i].ty, isPrivateType)) return true;
			i = i + 1;
		}
		return false;
	}

	static function lowerParams(args:Array<IrVar>, ctx:SwiftLowerCtx):Array<TParam<SwiftTyExt>> {
		var params = new Array<TParam<SwiftTyExt>>();
		var i = 0;
		while (i < args.length) {
			var arg = args[i];
			var loweredTy = ctx.lowerType(arg.ty);
			var isOpt = switch (arg.ty) {
				case TNull(_): true;
				case _: false;
			};
			params.push({
				name: arg.name,
				label: null,
				ty: loweredTy,
				isMutable: arg.isMutable,
				isOptional: isOpt || arg.isOptional == true || arg.defaultExpr != null,
				isInout: arg.isInout,
				defaultExpr: arg.defaultExpr,
				span: arg.span
			});
			i = i + 1;
		}
		return params;
	}

	static function lowerTypeParams(
		infos:Array<IrTypeParamInfo>,
		ctx:SwiftLowerCtx
	):Array<TTypeParam<SwiftTyExt>> {
		var out = new Array<TTypeParam<SwiftTyExt>>();
		var i = 0;
		while (i < infos.length) {
			var info = infos[i];
			var bounds = new Array<TType<SwiftTyExt>>();
			var bi = 0;
			while (bi < info.constraints.length) {
				bounds.push(ctx.lowerType(info.constraints[bi]));
				bi = bi + 1;
			}
			out.push({
				name: info.name,
				bounds: bounds
			});
			i = i + 1;
		}
		return out;
	}

	static function extractEnumParamInfo(expr:Null<IrExpr>):Null<{enumFullName:String, ctorName:String, paramIndex:Int, expr:IrExpr}> {
		if (expr == null) {
			return null;
		}
		return switch (expr.kind) {
			case EMeta(_, inner): extractEnumParamInfo(inner);
			case EEnumParameter(_, enumFullName, ctorName, paramIndex):
				{enumFullName: enumFullName, ctorName: ctorName, paramIndex: paramIndex, expr: expr};
			case _: null;
		};
	}

	/**
	 * Splits a multi-pattern enum switch arm (e.g. `case Left(v) | Right(v): v`)
	 * whose body starts with per-constructor `EEnumParameter` bindings (or bare
	 * `EEnumParameter` expressions left when an earlier pass stripped an unused
	 * duplicate binding) into one arm per constructor so Swift does not invoke
	 * non-matching `boringEnumParam_*` accessors (which trap with `fatalError`).
	 */
	static function trySplitMultiPatternEnumCase(
		c:IrSwitchCase,
		subjectIsEnum:Bool,
		wrapReturn:Bool,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):Null<Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> {
		if (c.values.length <= 1) {
			return null;
		}
		var stmts = switch (c.body.kind) {
			case EBlock(items): items;
			case _: return null;
		};
		var ctorOrder = new Array<String>();
		var ctorBindings = new Array<Array<{stmt:IrExpr, boundVar:Null<IrVar>, paramIndex:Int, epExpr:IrExpr}>>();
		var varByParamIdx = new Array<{paramIndex:Int, v:IrVar}>();
		var enumName:Null<String> = null;
		var i = 0;
		while (i < stmts.length) {
			var matched = false;
			var boundVar:Null<IrVar> = null;
			var ep:Null<{enumFullName:String, ctorName:String, paramIndex:Int, expr:IrExpr}> = null;
			switch (stmts[i].kind) {
				case EVar(v, init):
					ep = extractEnumParamInfo(init);
					if (ep != null) {
						boundVar = v;
						matched = true;
					}
				case EEnumParameter(_, enumFullName, ctorName, paramIndex):
					ep = {enumFullName: enumFullName, ctorName: ctorName, paramIndex: paramIndex, expr: stmts[i]};
					matched = true;
				case EMeta(_, _):
					ep = extractEnumParamInfo(stmts[i]);
					if (ep != null) {
						matched = true;
					}
				case _:
			}
			if (!matched || ep == null) {
				break;
			}
			if (enumName == null) {
				enumName = ep.enumFullName;
			} else if (enumName != ep.enumFullName) {
				return null;
			}
			if (boundVar != null) {
				varByParamIdx.push({paramIndex: ep.paramIndex, v: boundVar});
			}
			var groupIdx = -1;
			var gi = 0;
			while (gi < ctorOrder.length) {
				if (ctorOrder[gi] == ep.ctorName) {
					groupIdx = gi;
					break;
				}
				gi = gi + 1;
			}
			if (groupIdx < 0) {
				groupIdx = ctorOrder.length;
				ctorOrder.push(ep.ctorName);
				ctorBindings.push([]);
			}
			ctorBindings[groupIdx].push({
				stmt: stmts[i],
				boundVar: boundVar,
				paramIndex: ep.paramIndex,
				epExpr: ep.expr
			});
			i = i + 1;
		}
		if (ctorOrder.length <= 1 || ctorOrder.length != c.values.length) {
			return null;
		}
		var rest = new Array<IrExpr>();
		while (i < stmts.length) {
			rest.push(stmts[i]);
			i = i + 1;
		}
		var out = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var k = 0;
		while (k < c.values.length) {
			var armExprs = new Array<IrExpr>();
			var entries = ctorBindings[k];
			var ei = 0;
			while (ei < entries.length) {
				var entry = entries[ei];
				if (entry.boundVar != null) {
					armExprs.push(entry.stmt);
				} else {
					// Earlier pass stripped the duplicate unused EVar binding;
					// re-bind using the surviving sibling EVar for this paramIndex,
					// or fall back when all sibling bindings share one variable name
					// across constructors with different payload indices.
					var siblingVar:Null<IrVar> = null;
					var vi = varByParamIdx.length - 1;
					while (vi >= 0) {
						if (varByParamIdx[vi].paramIndex == entry.paramIndex) {
							siblingVar = varByParamIdx[vi].v;
							break;
						}
						vi = vi - 1;
					}
					if (siblingVar == null && varByParamIdx.length > 0 && entries.length == 1) {
						var uniqueName:Null<String> = varByParamIdx[0].v.name;
						var allSameName = true;
						var ui = 1;
						while (ui < varByParamIdx.length) {
							if (varByParamIdx[ui].v.name != uniqueName) {
								allSameName = false;
								break;
							}
							ui = ui + 1;
						}
						if (allSameName) {
							siblingVar = varByParamIdx[varByParamIdx.length - 1].v;
						}
					}
					if (siblingVar != null) {
						armExprs.push({
							kind: EVar(siblingVar, entry.epExpr),
							ty: entry.epExpr.ty,
							span: entry.stmt.span,
							floatRole: entry.epExpr.floatRole,
							useMode: entry.epExpr.useMode
						});
					} else {
						armExprs.push(entry.stmt);
					}
				}
				ei = ei + 1;
			}
			var ri = 0;
			while (ri < rest.length) {
				armExprs.push(rest[ri]);
				ri = ri + 1;
			}
			var armBlock:IrExpr = {
				kind: EBlock(armExprs),
				ty: c.body.ty,
				span: c.body.span,
				floatRole: c.body.floatRole,
				useMode: c.body.useMode
			};
			var bodyStmts = lowerBlockStmts(armBlock, ctx);
			if (wrapReturn) {
				bodyStmts = wrapTailWithReturn(bodyStmts, span);
			}
			out.push({
				pattern: lowerPattern(c.values[k], subjectIsEnum, ctx),
				guard: null,
				body: bodyStmts
			});
			k = k + 1;
		}
		return out;
	}

	static function lowerSwitchPatterns(
		values:Array<IrExpr>,
		subjectIsEnum:Bool,
		ctx:SwiftLowerCtx
	):TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (values.length == 0) {
			return PWildcard;
		}
		if (values.length == 1) {
			return lowerPattern(values[0], subjectIsEnum, ctx);
		}
		var parts = new Array<TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var i = 0;
		while (i < values.length) {
			parts.push(lowerPattern(values[i], subjectIsEnum, ctx));
			i = i + 1;
		}
		return POr(parts);
	}

	static function lowerPattern(
		expr:IrExpr,
		subjectIsEnum:Bool,
		ctx:SwiftLowerCtx
	):TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (expr.kind) {
			case ELocal(v):
				v.name == "_" ? PWildcard : PBind(v.name, v.isMutable);
			case EMeta(_, inner):
				lowerPattern(inner, subjectIsEnum, ctx);
			case ECall(callee, args):
				var info = extractCalleeVariant(callee);
				var subPats = new Array<TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				var i = 0;
				while (i < args.length) {
					subPats.push(lowerPattern(args[i], false, ctx));
					i = i + 1;
				}
				var enumPrefix = subjectIsEnum ? "" : (info.prefix != null ? info.prefix : "");
				PEnum(enumPrefix, info.name, subPats);
			case EField(target, fieldName, _):
				var prefix = subjectIsEnum ? "" : extractQualifier(target);
				PEnum(prefix != null ? prefix : "", fieldName, []);
			case EEnumIndex(inner):
				switch (inner.kind) {
					case EConst(ICInt(k)):
						PLit(CoreAst.mkExpr(ELit(TLInt(Std.string(k), 32, true)), CoreAst.int32Type(), expr.span));
					case _:
						PLit(ctx.lowerExpr(expr));
				}
			case EConst(ICNull):
				PWildcard;
			case _:
				PLit(ctx.lowerExpr(expr));
		};
	}

	static function extractQualifier(expr:IrExpr):Null<String> {
		return switch (expr.kind) {
			case ETypeExpr(fullName):
				shortName(fullName);
			case ELocal(v):
				v.name;
			case EField(_, fieldName, _):
				fieldName;
			case EMeta(_, inner):
				extractQualifier(inner);
			case _:
				null;
		};
	}

	static function extractCalleeVariant(expr:IrExpr):{prefix:Null<String>, name:String} {
		return switch (expr.kind) {
			case EField(target, fieldName, _):
				{prefix: extractQualifier(target), name: fieldName};
			case ELocal(v):
				{prefix: null, name: v.name};
			case ETypeExpr(fullName):
				{prefix: null, name: shortName(fullName)};
			case EMeta(_, inner):
				extractCalleeVariant(inner);
			case _:
				{prefix: null, name: "_"};
		};
	}

	static function shortName(fullName:String):String {
		var idx = fullName.lastIndexOf(".");
		if (idx >= 0 && idx + 1 < fullName.length) {
			return fullName.substr(idx + 1);
		}
		return fullName;
	}

	static function collectPrivateTypeNames(mod:IrModule):Array<String> {
		var out = new Array<String>();
		var i = 0;
		while (i < mod.decls.length) {
			switch (mod.decls[i]) {
				case IDClass(cls):
					if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.PRIVATE)) {
						out.push(cls.fullName);
						out.push(cls.name);
					}
				case IDInterface(iface):
					if (IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.PRIVATE)) {
						out.push(iface.fullName);
						out.push(iface.name);
					}
				case IDEnum(en):
					if (IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.PRIVATE)) {
						out.push(en.fullName);
						out.push(en.name);
					}
				case IDTypedef(def):
					if (IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.PRIVATE)) {
						out.push(def.fullName);
						out.push(def.name);
					}
				case IDAbstract(abs):
					if (IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.PRIVATE)) {
						out.push(abs.fullName);
						out.push(abs.name);
					}
			}
			i = i + 1;
		}
		return out;
	}

	static function collectRecursiveEnums(mod:IrModule):Array<String> {
		var out = new Array<String>();
		var i = 0;
		while (i < mod.decls.length) {
			switch (mod.decls[i]) {
				case IDEnum(en):
					if (isEnumRecursive(en)) {
						out.push(en.fullName);
					}
				case _:
			}
			i = i + 1;
		}
		return out;
	}

	static function isEnumRecursive(en:IrEnumDecl):Bool {
		var i = 0;
		while (i < en.ctors.length) {
			var args = en.ctors[i].args;
			var j = 0;
			while (j < args.length) {
				if (typeReferencesEnum(args[j].ty, en.fullName, 0)) {
					return true;
				}
				j = j + 1;
			}
			i = i + 1;
		}
		return false;
	}

	static function typeReferencesEnum(ty:IrType, targetFullName:String, depth:Int):Bool {
		if (depth > 16) {
			return false;
		}
		return switch (ty) {
			case TEnum(fullName, params):
				fullName == targetFullName || anyTypeReferencesEnum(params, targetFullName, depth + 1);
			case TNull(inner):
				typeReferencesEnum(inner, targetFullName, depth + 1);
			case TClass(_, params) | TInterface(_, params):
				anyTypeReferencesEnum(params, targetFullName, depth + 1);
			case TAbstract(_, params, underlying):
				anyTypeReferencesEnum(params, targetFullName, depth + 1)
					|| typeReferencesEnum(underlying, targetFullName, depth + 1);
			case TTypedef(_, _, params, target):
				anyTypeReferencesEnum(params, targetFullName, depth + 1)
					|| typeReferencesEnum(target, targetFullName, depth + 1);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (typeReferencesEnum(fields[i].ty, targetFullName, depth + 1)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TFn(args, ret):
				var ai = 0;
				while (ai < args.length) {
					if (typeReferencesEnum(args[ai].ty, targetFullName, depth + 1)) {
						return true;
					}
					ai = ai + 1;
				}
				typeReferencesEnum(ret, targetFullName, depth + 1);
			case TTypeRef(target):
				typeReferencesEnum(target, targetFullName, depth + 1);
			case TVoid | TBool | TInt(_) | TFloat(_) | TString | TParam(_) | TError:
				false;
		};
	}

	static function anyTypeReferencesEnum(
		types:Array<IrType>,
		targetFullName:String,
		depth:Int
	):Bool {
		var i = 0;
		while (i < types.length) {
			if (typeReferencesEnum(types[i], targetFullName, depth)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isEnumType(ty:IrType):Bool {
		return switch (ty) {
			case TEnum(_, _): true;
			case TNull(inner): isEnumType(inner);
			case TTypedef(_, _, _, target): isEnumType(target);
			case _: false;
		};
	}

	static function isResultType(ty:IrType):Bool {
		return switch (ty) {
			case TEnum(fullName, _):
				fullName == "Result" || shortName(fullName) == "Result" || shortName(fullName) == "BoringResult";
			case TClass(fullName, _):
				fullName == "Result" || shortName(fullName) == "Result" || shortName(fullName) == "BoringResult";
			case TAbstract(fullName, _, _):
				fullName == "Result" || shortName(fullName) == "Result" || shortName(fullName) == "BoringResult";
			case TTypedef(_, fullName, _, target):
				shortName(fullName) == "Result" || isResultType(target);
			case _:
				false;
		};
	}

	static function isUntypedCatch(ty:IrType):Bool {
		return switch (ty) {
			case TError: true;
			case TClass(fullName, _): fullName == "Object" || fullName == "Exception";
			case _: false;
		};
	}

	static function hasMeta(meta:Array<IrMetaEntry>, name:String):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function containsString(items:Array<String>, value:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function isNullDefaultCase(values:Array<IrExpr>):Bool {
		if (values.length == 0) {
			return true;
		}
		var i = 0;
		while (i < values.length) {
			switch (values[i].kind) {
				case EConst(ICNull): return true;
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	static function mapAssignBinOp(op:bir.IrAst.IrBinOp):Null<TBinOp> {
		return switch (op) {
			case BOAdd: TBAdd;
			case BOSub: TBSub;
			case BOMul: TBMul;
			case BODiv: TBDiv;
			case BOMod: TBMod;
			case BOAnd: TBBitAnd;
			case BOOr: TBBitOr;
			case BOXor: TBBitXor;
			case BOShl: TBShl;
			case BOShr: TBShr;
			case BOUShr: TBUShr;
			case _: null;
		};
	}

	public static function lowerReturnSwitch(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		span:IrSpan,
		ctx:SwiftLowerCtx
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var loweredSubject = ctx.lowerExpr(subject);
		var subjectIsEnum = isEnumType(subject.ty);
		var arms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var loweredDefault:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> = defaultBody != null
			? wrapTailWithReturn(lowerBlockStmts(defaultBody, ctx), span)
			: null;
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			if (isNullDefaultCase(c.values)) {
				loweredDefault = wrapTailWithReturn(lowerBlockStmts(c.body, ctx), span);
			} else {
				var splitArms = trySplitMultiPatternEnumCase(c, subjectIsEnum, true, span, ctx);
				if (splitArms != null) {
					var si = 0;
					while (si < splitArms.length) {
						arms.push(splitArms[si]);
						si = si + 1;
					}
				} else {
					var pat = lowerSwitchPatterns(c.values, subjectIsEnum, ctx);
					arms.push({
						pattern: pat,
						guard: null,
						body: wrapTailWithReturn(lowerBlockStmts(c.body, ctx), span)
					});
				}
			}
			ci = ci + 1;
		}
		if (loweredDefault == null) {
			loweredDefault = [
				SExpr(
					CoreAst.mkExpr(
						ECall(TCTFreeFunc("fatalError", null), [CoreAst.mkExpr(ELit(TLString("unreachable switch")), CoreAst.stringType(), span)]),
						CoreAst.voidType(),
						span
					),
					span
				)
			];
		}
		return SSwitch(loweredSubject, arms, loweredDefault, span);
	}

	public static function wrapTailWithReturn(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		span:IrSpan
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (stmts.length == 0) {
			return stmts;
		}
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		switch (out[lastIdx]) {
			case SExpr(e, sp):
				var isFatal = switch (e.kind) {
					case ECall(TCTFreeFunc("fatalError", _), _): true;
					case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
					case _: false;
				};
				if (!isFatal) {
					out[lastIdx] = SReturn(e, sp);
				}
			case SBlock(inner, sp):
				out[lastIdx] = SBlock(wrapTailWithReturn(inner, sp), sp);
			case SIf(cond, thenB, elseB, sp):
				var wt = wrapTailWithReturn(thenB, sp);
				var we = elseB != null ? wrapTailWithReturn(elseB, sp) : null;
				out[lastIdx] = SIf(cond, wt, we, sp);
			case SSwitch(subj, arms, defArm, sp):
				var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (a in arms) {
					outArms.push({pattern: a.pattern, guard: a.guard, body: wrapTailWithReturn(a.body, sp)});
				}
				var outDef = defArm != null ? wrapTailWithReturn(defArm, sp) : null;
				out[lastIdx] = SSwitch(subj, outArms, outDef, sp);
			case SReturn(_, _) | SThrow(_, _):
			case _:
		}
		return out;
	}

	static function collectMethodTypeParams(
		func:IrFunc,
		ownerTypeParams:Null<Array<IrTypeParamInfo>>,
		ctx:SwiftLowerCtx
	):Array<TTypeParam<SwiftTyExt>> {
		var seen:Array<String> = [];
		if (ownerTypeParams != null) {
			var oi = 0;
			while (oi < ownerTypeParams.length) {
				seen.push(ownerTypeParams[oi].name);
				oi = oi + 1;
			}
		}
		var found:Array<IrTypeParamInfo> = [];
		var ai = 0;
		while (ai < func.args.length) {
			collectTypeParamsFromIrType(func.args[ai].ty, seen, found);
			ai = ai + 1;
		}
		collectTypeParamsFromIrType(func.retTy, seen, found);
		return lowerTypeParams(found, ctx);
	}

	static function collectTypeParamsFromIrType(
		ty:Null<IrType>,
		seen:Array<String>,
		out:Array<IrTypeParamInfo>
	):Void {
		if (ty == null) {
			return;
		}
		switch (ty) {
			case TParam(info):
				if (!containsString(seen, info.name)) {
					seen.push(info.name);
					out.push(info);
				}
			case TNull(inner) | TTypeRef(inner):
				collectTypeParamsFromIrType(inner, seen, out);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TTypedef(_, _, params, _):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsFromIrType(params[i], seen, out);
					i = i + 1;
				}
			case TAbstract(_, params, underlying):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsFromIrType(params[i], seen, out);
					i = i + 1;
				}
				collectTypeParamsFromIrType(underlying, seen, out);
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					collectTypeParamsFromIrType(args[i].ty, seen, out);
					i = i + 1;
				}
				collectTypeParamsFromIrType(ret, seen, out);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectTypeParamsFromIrType(fields[i].ty, seen, out);
					i = i + 1;
				}
			case _:
		}
	}

	static function filterTypeParamsUsedInSignature(
		typeParams:Array<TTypeParam<SwiftTyExt>>,
		params:Array<TParam<SwiftTyExt>>,
		retType:TType<SwiftTyExt>
	):Array<TTypeParam<SwiftTyExt>> {
		if (typeParams.length == 0) {
			return typeParams;
		}
		var used:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			collectTypeParamNamesFromTType(params[i].ty, used);
			i = i + 1;
		}
		collectTypeParamNamesFromTType(retType, used);
		var out:Array<TTypeParam<SwiftTyExt>> = [];
		var j = 0;
		while (j < typeParams.length) {
			var tp = typeParams[j];
			if (containsString(used, tp.name)) {
				out.push(tp);
			}
			j = j + 1;
		}
		return out;
	}

	static function collectTypeParamNamesFromTType(ty:Null<TType<SwiftTyExt>>, used:Array<String>):Void {
		if (ty == null) {
			return;
		}
		switch (ty) {
			case TTyParam(name):
				if (!containsString(used, name)) {
					used.push(name);
				}
			case TTyNullable(inner):
				collectTypeParamNamesFromTType(inner, used);
			case TTyArray(elem, _):
				collectTypeParamNamesFromTType(elem, used);
			case TTyNamed(_, _, typeArgs):
				var i = 0;
				while (i < typeArgs.length) {
					collectTypeParamNamesFromTType(typeArgs[i], used);
					i = i + 1;
				}
			case TTyTuple(elems):
				var i = 0;
				while (i < elems.length) {
					collectTypeParamNamesFromTType(elems[i], used);
					i = i + 1;
				}
			case TTyFn(fnParams, ret):
				var i = 0;
				while (i < fnParams.length) {
					collectTypeParamNamesFromTType(fnParams[i].ty, used);
					i = i + 1;
				}
				collectTypeParamNamesFromTType(ret, used);
			case TTyResult(ok, err):
				collectTypeParamNamesFromTType(ok, used);
				collectTypeParamNamesFromTType(err, used);
			case TTyExt(ext):
				switch (ext) {
					case STImplicitUnwrap(inner) | STInOut(inner) | STEscaping(inner) | STArraySlice(inner):
						collectTypeParamNamesFromTType(inner, used);
					case STExistential(_):
				}
			case TTyScalar(_) | TTyFloat(_, _):
		}
	}
}

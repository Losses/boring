package brbr.targets.kotlin.lower;

import bir.BirMeta;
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
import brbr.ir.IrView;
import brbr.passes.TestLoweringPass;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.policy.PolicyQueries;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinNameEscape;
import brbr.targets.kotlin.ast.KotlinExt;

/**
 * Decoupled callback context for lowering BIR control flow and declarations
 * into Kotlin Target AST nodes without circular imports on KotlinLowerType or
 * KotlinLowerExpr.
 */
typedef KotlinLowerCtx = {
	lowerType:IrType->TType<KotlinTyExt>,
	lowerExpr:IrExpr->TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
	ownership:Null<SymbolOwnershipTable>,
	?isSealedEnum:String->Bool,
	?isPrivateType:String->Bool,
	?view:IrView
}

/**
 * Lowers structured BIR control-flow expressions, statements, and module
 * declarations into the two-layer Kotlin Target AST (`TFile` / `TDecl` /
 * `TStmt` / `ELambda`). Performs zero string emission.
 */
class KotlinLowerControlAndDecl {
	public static var structTypedefLookup:Null<String->Null<{module:String, name:String}>> = null;
	static var activeRetIrType:Null<IrType> = null;

	public static function setActiveRetIrType(ty:Null<IrType>):Null<IrType> {
		var prev = activeRetIrType;
		activeRetIrType = ty;
		return prev;
	}

	static function irTypeUsesName(ty:Null<IrType>, isInternal:String->Bool):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TClass(fullName, args) | TInterface(fullName, args) | TEnum(fullName, args):
				if (isPrivateTypeName(fullName, isInternal)) return true;
				for (a in args) if (irTypeUsesName(a, isInternal)) return true;
				false;
			case TTypedef(_, fullName, args, target):
				if (isPrivateTypeName(fullName, isInternal)) return true;
				for (a in args) if (irTypeUsesName(a, isInternal)) return true;
				irTypeUsesName(target, isInternal);
			case TAbstract(fullName, args, underlying):
				if (isPrivateTypeName(fullName, isInternal)) return true;
				for (a in args) if (irTypeUsesName(a, isInternal)) return true;
				irTypeUsesName(underlying, isInternal);
			case TNull(inner) | TTypeRef(inner):
				irTypeUsesName(inner, isInternal);
			case TFn(args, ret):
				if (irTypeUsesName(ret, isInternal)) return true;
				for (a in args) if (irTypeUsesName(a.ty, isInternal)) return true;
				false;
			case TAnon(_, fields):
				for (f in fields) if (irTypeUsesName(f.ty, isInternal)) return true;
				false;
			case _:
				false;
		};
	}

	/**
	 * Computes a predicate identifying every type across the program that is
	 * private/internal (or a typedef/abstract transitively exposing one).
	 */
	public static function collectProgramInternalTypes(view:IrView):String->Bool {
		var publicNames = new Map<String, Bool>();
		var internalNames = new Map<String, Bool>();
		var register = function(fullName:String, shortName:String, isPrivate:Bool):Void {
			if (isPrivate) {
				internalNames.set(fullName, true);
				internalNames.set(shortName, true);
			} else {
				publicNames.set(fullName, true);
				publicNames.set(shortName, true);
			}
		};
		for (m in view.program.modules) {
			for (d in m.decls) {
				switch (d) {
					case IDClass(cls):
						register(cls.fullName, cls.name, IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.PRIVATE));
					case IDInterface(ifc):
						register(ifc.fullName, ifc.name, IrTypeUtil.hasFlag(ifc.metaFlags, DeclMetaFlags.PRIVATE));
					case IDEnum(en):
						register(en.fullName, en.name, IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.PRIVATE));
					case IDTypedef(def):
						register(def.fullName, def.name, IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.PRIVATE));
					case IDAbstract(abs):
						register(abs.fullName, abs.name, IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.PRIVATE));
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
		var changed = true;
		while (changed) {
			changed = false;
			for (m in view.program.modules) {
				for (d in m.decls) {
					switch (d) {
						case IDTypedef(def) if (!IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.PRIVATE)):
							if (!internalNames.exists(def.fullName) || publicNames.exists(def.fullName)) {
								var aliasesInternal = irTypeUsesName(def.target, isInternalOnly);
								if (!aliasesInternal && structTypedefLookup != null) {
									switch (def.target) {
										case TAnon(_, anonFields) if (anonFields.length > 0):
											var sig = brbr.policy.PolicyQueries.structureSignature(anonFields);
											var canonical = structTypedefLookup(sig);
											if (canonical != null && canonical.name != def.name) {
												aliasesInternal = isPrivateTypeName(canonical.module + "." + canonical.name, isInternalOnly)
													|| isPrivateTypeName(canonical.name, isInternalOnly);
											}
										case _:
									}
								}
								if (aliasesInternal) {
									publicNames.remove(def.fullName);
									publicNames.remove(def.name);
									internalNames.set(def.fullName, true);
									internalNames.set(def.name, true);
									changed = true;
								}
							}
						case IDAbstract(abs) if (!IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.PRIVATE)):
							if (!internalNames.exists(abs.fullName) || publicNames.exists(abs.fullName)) {
								if (irTypeUsesName(abs.underlying, isInternalOnly)) {
									publicNames.remove(abs.fullName);
									publicNames.remove(abs.name);
									internalNames.set(abs.fullName, true);
									internalNames.set(abs.name, true);
									changed = true;
								}
							}
						case _:
					}
				}
			}
		}
		return isInternalOnly;
	}

	/**
	 * Downgrades public typealiases and public members/declarations that expose
	 * internal/private types declared in the same or another module.
	 */
	public static function downgradeCrossModulePrivateTypeAliases(
		files:Array<TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		?extraInternal:String->Bool
	):Void {
		var publicNames = new Map<String, Bool>();
		var internalNames = new Map<String, Bool>();
		for (f in files) {
			for (d in f.decls) {
				var name:Null<String> = null;
				var vis:Null<TVisibility> = null;
				switch (d) {
					case DClass(c): name = c.name; vis = c.visibility;
					case DExt(KDDataClass(c)): name = c.name; vis = c.visibility;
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
			if (extraInternal != null && extraInternal(fullName)) return true;
			return false;
		};
		var funcUsesInternalType = function(fn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
			if (typeUsesPrivateType(fn.retType, isInternalOnly)) return true;
			var pi = 0;
			while (pi < fn.params.length) {
				if (typeUsesPrivateType(fn.params[pi].ty, isInternalOnly)) return true;
				pi = pi + 1;
			}
			return false;
		};
		var downgradeStruct = function(c:TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
			var didChange = false;
			for (fld in c.fields) {
				if (fld.visibility == TVPublic && typeUsesPrivateType(fld.ty, isInternalOnly)) {
					fld.visibility = TVInternal;
					didChange = true;
				}
			}
			for (st in c.statics) {
				if (st.visibility == TVPublic && typeUsesPrivateType(st.ty, isInternalOnly)) {
					st.visibility = TVInternal;
					didChange = true;
				}
			}
			if (c.ctor != null && c.ctor.visibility == TVPublic && funcUsesInternalType(c.ctor)) {
				c.ctor.visibility = TVInternal;
				didChange = true;
			}
			for (m in c.methods) {
				if (m.visibility == TVPublic && funcUsesInternalType(m)) {
					m.visibility = TVInternal;
					didChange = true;
				}
			}
			for (sm in c.staticMethods) {
				if (sm.visibility == TVPublic && funcUsesInternalType(sm)) {
					sm.visibility = TVInternal;
					didChange = true;
				}
			}
			return didChange;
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
							if (downgradeStruct(c)) changed = true;
						case DExt(KDDataClass(c)):
							if (downgradeStruct(c)) changed = true;
						case DExt(KDObjectDecl(_, _, objMethods)):
							for (m in objMethods) {
								if (m.visibility == TVPublic && funcUsesInternalType(m)) {
									m.visibility = TVInternal;
									changed = true;
								}
							}
						case DInterface(ifc):
							for (m in ifc.methods) {
								if (m.visibility == TVPublic && funcUsesInternalType(m)) {
									m.visibility = TVInternal;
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
		ctx:KotlinLowerCtx
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var effectiveCtx = ctx;
		if (ctx.isSealedEnum == null || ctx.isPrivateType == null) {
			var sealedNames = ctx.isSealedEnum == null ? collectSealedEnums(mod) : [];
			var privateNames = ctx.isPrivateType == null ? collectPrivateTypeNames(mod) : [];
			var prevSealed = ctx.isSealedEnum;
			var prevPrivate = ctx.isPrivateType;
			effectiveCtx = {
				lowerType: ctx.lowerType,
				lowerExpr: ctx.lowerExpr,
				ownership: ctx.ownership,
				isSealedEnum: prevSealed != null ? prevSealed : function(fullName:String):Bool {
					var idx = 0;
					while (idx < sealedNames.length) {
						if (sealedNames[idx] == fullName) {
							return true;
						}
						idx = idx + 1;
					}
					return false;
				},
				isPrivateType: prevPrivate != null ? prevPrivate : function(fullName:String):Bool {
					var idx = 0;
					while (idx < privateNames.length) {
						if (privateNames[idx] == fullName) {
							return true;
						}
						idx = idx + 1;
					}
					return false;
				},
				view: ctx.view
			};
		}
		// lowerModule is a pure, exception-free conversion with a single exit point:
		// setBeepFloatRoleMode is explicitly configured on entry and restored before return.
		var prevBeepF32 = KotlinLowerExpr.setBeepFloatRoleMode(mod.filePath != null && StringTools.endsWith(mod.filePath, ".beep"));
		var decls = new Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var packName = extractPackageName(mod.name);
		if (packName != null) {
			decls.push(DExt(KDPackageHeader(packName)));
		}
		var isBeepMod = mod.filePath != null && StringTools.endsWith(mod.filePath, ".beep");
		var modShortName = {
			var parts = mod.name.split(".");
			parts[parts.length - 1];
		};
		var tIdx = 0;
		while (tIdx < mod.dataTables.length) {
			var dtDecl = lowerDataTable(mod.dataTables[tIdx], mod.span, isBeepMod ? null : modShortName);
			if (dtDecl != null) {
				decls.push(dtDecl);
			}
			tIdx = tIdx + 1;
		}
		var i = 0;
		while (i < mod.decls.length) {
			var skipBeepBuiltinOption = (mod.name == "__beep_builtins__" && switch (mod.decls[i]) {
				case IDEnum(en) if (en.fullName == "Option" || en.fullName == "Result" || en.fullName == "std.Result"): true;
				case _: false;
			}) || (mod.name == "__extern__" && switch (mod.decls[i]) {
				case IDEnum(en) if (en.fullName == "Result" || en.fullName == "std.Result" || en.fullName == "FsError"): true;
				case _: false;
			});
			if (!skipBeepBuiltinOption) {
				var lowered = lowerTypeDecl(mod.decls[i], effectiveCtx);
				var j = 0;
				while (j < lowered.length) {
					decls.push(lowered[j]);
					j = j + 1;
				}
			}
			i = i + 1;
		}
		// Populate KDValueClass companion object methods from matching <Name>_Impl_ class.
		var vdi = 0;
		while (vdi < decls.length) {
			switch (decls[vdi]) {
				case DExt(KDValueClass(vcName, vcTp, vcField, vcUnder, _)):
					var implName = vcName + "_Impl_";
					var compMethods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
					for (other in decls) {
						switch (other) {
							case DClass(cs) if (cs.name == implName):
								for (sm in cs.staticMethods) {
									var takesThis = sm.params.length > 0 && (sm.params[0].name == "this" || sm.params[0].name == "`this`");
									if (!takesThis && sm.name != "_new" && !StringTools.startsWith(sm.name, "get_") && !StringTools.startsWith(sm.name, "set_")) {
										compMethods.push(sm);
									}
								}
							case DExt(KDObjectDecl(objName, _, objMethods)) if (objName == implName):
								for (sm in objMethods) {
									var takesThis = sm.params.length > 0 && (sm.params[0].name == "this" || sm.params[0].name == "`this`");
									if (!takesThis && sm.name != "_new" && !StringTools.startsWith(sm.name, "get_") && !StringTools.startsWith(sm.name, "set_")) {
										compMethods.push(sm);
									}
								}
							case _:
						}
					}
					if (compMethods.length > 0) {
						decls[vdi] = DExt(KDValueClass(vcName, vcTp, vcField, vcUnder, compMethods));
					}
				case _:
			}
			vdi = vdi + 1;
		}
		wrapValueClassDecls(decls, mod, effectiveCtx);
		KotlinLowerExpr.setBeepFloatRoleMode(prevBeepF32);
		var outFile:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			moduleName: mod.name,
			outputPath: outputPath,
			isTest: isTest,
			headerComments: ["Generated by the brbr Kotlin target. Do not edit."],
			imports: [],
			requiredHelpers: [],
			decls: decls
		};
		downgradeCrossModulePrivateTypeAliases([outFile], effectiveCtx.isPrivateType);
		return outFile;
	}

	public static function lowerModuleWithPlan(
		mod:IrModule,
		plan:EmitPlan,
		ctx:KotlinLowerCtx
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var route = EmitPlanBuilder.routeFor(plan, mod.name);
		var outPath = route != null ? route.outputRelPath : mod.name + ".kt";
		var isTest = route != null ? route.isTest : false;
		return lowerModule(mod, outPath, isTest, ctx);
	}

	public static function lowerTypeDecl(
		decl:IrTypeDecl,
		ctx:KotlinLowerCtx
	):Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		return switch (decl) {
			case IDClass(cls):
				lowerClass(cls, ctx);
			case IDInterface(iface):
				lowerInterface(iface, ctx);
			case IDEnum(en):
				[lowerEnum(en, ctx)];
			case IDTypedef(def):
				[lowerTypedef(def, ctx)];
			case IDAbstract(abs):
				lowerAbstract(abs, ctx);
		};
	}

	public static function lowerClass(
		cls:IrClassDecl,
		ctx:KotlinLowerCtx
	):Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		if (hasMeta(cls.meta, ":test")) {
			return [lowerTestSuite(cls, ctx)];
		}
		if (cls.classKind == CKTopLevel) {
			return lowerTopLevelClass(cls, ctx);
		}
		var vis:TVisibility = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
		var isValueType = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE);
		var isDataClass = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS);
		var isFinal = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.FINAL);
		var typeParams = lowerTypeParams(cls.typeParams, ctx);
		var superType:Null<TType<KotlinTyExt>> = cls.superClass != null ? ctx.lowerType(cls.superClass) : null;
		var interfaces = new Array<TType<KotlinTyExt>>();
		var ii = 0;
		while (ii < cls.interfaces.length) {
			interfaces.push(ctx.lowerType(cls.interfaces[ii]));
			ii = ii + 1;
		}
		var fields = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var methods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var computedFieldNames:Array<String> = [];
		var storedIrFields:Array<IrField> = [];
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(isFinalField, isConstField):
						var getterName = findComputedGetterOnlyName(cls, f.name);
						if (getterName != null) {
							computedFieldNames.push(f.name);
							var isFieldOvr = f.isOverride || isInterfaceFieldOverride(cls, f.name, ctx.view);
							var markerName = isFieldOvr ? "__kotlin_override_getter__" : "__kotlin_getter__";
							var marker = CoreAst.mkExpr(
								EExt(KELabeledCall(null, markerName, [{label: null, value: CoreAst.mkExpr(EIdent(KotlinNameEscape.escape(getterName)), CoreAst.unitType(), f.span)}])),
								ctx.lowerType(f.ty),
								f.span
							);
							fields.push({
								name: KotlinNameEscape.escape(f.name),
								ty: ctx.lowerType(f.ty),
								visibility: (f.isPublic || isFieldOvr) ? TVPublic : TVPrivate,
								mutability: TMLet,
								isStatic: false,
								init: marker,
								span: f.span
							});
						} else {
							storedIrFields.push(f);
							fields.push(lowerField(f, isFinalField, isConstField, false, ctx));
						}
					case IFKMethod(func):
						var isIfaceOverride = !f.isOverride && isInterfaceMethodOverride(cls, f.name, ctx.view);
						var clsTypeParamNames:Array<String> = [];
						var tpi = 0;
						while (tpi < cls.typeParams.length) {
							clsTypeParamNames.push(cls.typeParams[tpi].name);
							tpi = tpi + 1;
						}
						if (!shouldSuppressSynthesizedDataClassToString(isDataClass, f, func, cls)) {
							var isPubAccessor = isPublicPropertyAccessor(cls.fields, f.name);
							methods.push(lowerMethod(f, func, false, ctx, clsTypeParamNames, isPubAccessor, isIfaceOverride));
						}
				}
			}
			fi = fi + 1;
		}
		var statics = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var topLevelConsts = new Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var staticMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(isFinalStatic, isConstStatic):
						if (IrView.hasMeta(sf.meta, ":topLevel") && (isFinalStatic || isConstStatic || sf.isFinal)) {
							var tlFld = lowerField(sf, isFinalStatic, isConstStatic, false, ctx);
							if (!sf.isPublic) {
								tlFld.visibility = TVPrivate;
							}
							topLevelConsts.push(DConst(tlFld));
						} else {
							statics.push(lowerField(sf, isFinalStatic, isConstStatic, true, ctx));
						}
					case IFKMethod(func):
						var isPubStaticAccessor = isPublicPropertyAccessor(cls.statics, sf.name);
						staticMethods.push(lowerMethod(sf, func, true, ctx, null, isPubStaticAccessor));
				}
			}
			si = si + 1;
		}
		var ctor:Null<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = null;
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(ctorFunc):
					ctor = lowerMethod(cls.ctor, ctorFunc, false, ctx);
				case IFKVar(_, _):
			}
		}
		if (isDataClass && ctor != null && ctor.body != null) {
			ctor.body = extractDataClassDefaultsAndFilterAssigns(ctor.body, fields, storedIrFields);
		}
		if (ctor == null && superType == null && interfaces.length == 0 && fields.length == 0 && methods.length == 0 && statics.length == 0 && staticMethods.length == 0 && topLevelConsts.length > 0) {
			return topLevelConsts;
		}
		if (ctor == null && superType == null && interfaces.length == 0 && fields.length == 0 && methods.length == 0 && (statics.length > 0 || staticMethods.length > 0)) {
			var objDecls:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [DExt(KDObjectDecl(KotlinNameEscape.escape(cls.name), statics, staticMethods))];
			for (tl in topLevelConsts) {
				objDecls.push(tl);
			}
			return objDecls;
		}
		var extraDecls:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var escapedClsName = KotlinNameEscape.escape(KotlinLowerType.resolvePrivateTypeName(cls.fullName, cls.name));
		if (isDataClass && storedIrFields.length > 0 && isDataClassOrderable(cls, storedIrFields, ctx.view, [])) {
			var cmpName = "compare" + escapedClsName;
			var selfTypeArgs:Array<TType<KotlinTyExt>> = [for (tp in typeParams) CoreAst.paramType(tp.name)];
			var selfTy = CoreAst.namedType(cls.fullName, escapedClsName, selfTypeArgs);
			interfaces.push(CoreAst.namedType("kotlin.Comparable", "Comparable", [selfTy]));
			var otherRef = CoreAst.mkExpr(EIdent("other"), selfTy, cls.span);
			var thisRef = CoreAst.mkExpr(EIdent("this"), selfTy, cls.span);
			var cmpCall = CoreAst.mkExpr(ECall(TCTFreeFunc(cmpName, null), [thisRef, otherRef]), CoreAst.int32Type(), cls.span);
			methods.push({
				name: "compareTo",
				visibility: TVPublic,
				typeParams: [],
				params: [{name: "other", label: null, ty: selfTy, isMutable: false, isOptional: false, isInout: false, span: cls.span}],
				retType: CoreAst.int32Type(),
				body: [SReturn(cmpCall, cls.span)],
				isStatic: false,
				isAsync: false,
				isOverride: true,
				span: cls.span
			});
			var cmpBody:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
			var sfi = 0;
			while (sfi < storedIrFields.length) {
				var sf = storedIrFields[sfi];
				var escF = KotlinNameEscape.escape(sf.name);
				var aField = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("a"), selfTy, sf.span), escF), ctx.lowerType(sf.ty), sf.span);
				var bField = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("b"), selfTy, sf.span), escF), ctx.lowerType(sf.ty), sf.span);
				var cmpExpr = switch (unwrapIrTypeForOrd(sf.ty)) {
					case TEnum(_, _):
						var aOrd = CoreAst.mkExpr(EField(aField, "ordinal"), CoreAst.int32Type(), sf.span);
						var bOrd = CoreAst.mkExpr(EField(bField, "ordinal"), CoreAst.int32Type(), sf.span);
						CoreAst.mkExpr(ECall(TCTMethod(aOrd, "compareTo"), [bOrd]), CoreAst.int32Type(), sf.span);
					case TClass("Array", _)
						| TAbstract("haxe.ds.ReadOnlyArray" | "ReadOnlyArray" | "std.ReadOnlyArray", _, _):
						CoreAst.mkExpr(ECall(TCTFreeFunc(KotlinLowerExpr.rtHelper("SortedTable.compareLists"), null), [aField, bField]), CoreAst.int32Type(), sf.span);
					case TNull(_):
						CoreAst.mkExpr(ECall(TCTFreeFunc(KotlinLowerExpr.rtHelper("SortedTable.compareNullable"), null), [aField, bField]), CoreAst.int32Type(), sf.span);
					case TAbstract(absFullName, _, underlying) if (ctx.view != null && ctx.view.getAbstract(absFullName) != null && KotlinLowerType.isValueTypeAbstract(ctx.view.getAbstract(absFullName))):
						var uTy = ctx.lowerType(underlying);
						var aVal = CoreAst.mkExpr(EField(aField, "value"), uTy, sf.span);
						var bVal = CoreAst.mkExpr(EField(bField, "value"), uTy, sf.span);
						CoreAst.mkExpr(ECall(TCTMethod(aVal, "compareTo"), [bVal]), CoreAst.int32Type(), sf.span);
					case _:
						CoreAst.mkExpr(ECall(TCTMethod(aField, "compareTo"), [bField]), CoreAst.int32Type(), sf.span);
				};
				var cVarName = "c" + Std.string(sfi);
				cmpBody.push(SLocal(cVarName, CoreAst.int32Type(), TMFinal, cmpExpr, sf.span));
				var cIdent = CoreAst.mkExpr(EIdent(cVarName), CoreAst.int32Type(), sf.span);
				var neqZero = CoreAst.mkExpr(EBinary(TBNotEq, cIdent, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), sf.span)), CoreAst.boolType(), sf.span);
				cmpBody.push(SIf(neqZero, [SReturn(cIdent, sf.span)], null, sf.span));
				sfi = sfi + 1;
			}
			cmpBody.push(SReturn(CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), cls.span), cls.span));
			extraDecls.push(DFunc({
				name: cmpName,
				visibility: vis,
				typeParams: typeParams,
				params: [
					{name: "a", label: null, ty: selfTy, isMutable: false, isOptional: false, isInout: false, span: cls.span},
					{name: "b", label: null, ty: selfTy, isMutable: false, isOptional: false, isInout: false, span: cls.span}
				],
				retType: CoreAst.int32Type(),
				body: cmpBody,
				isStatic: false,
				isAsync: false,
				isOverride: false,
				span: cls.span
			}));
		}
		var outDecls:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [
			DClass({
				fullName: cls.fullName,
				name: escapedClsName,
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
		var ei = 0;
		while (ei < extraDecls.length) {
			outDecls.push(extraDecls[ei]);
			ei = ei + 1;
		}
		return outDecls;
	}

	public static function lowerInterface(
		iface:IrClassDecl,
		ctx:KotlinLowerCtx
	):Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		if (IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var vis:TVisibility = IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
		var typeParams = lowerTypeParams(iface.typeParams, ctx);
		var superInterfaces = new Array<TType<KotlinTyExt>>();
		var si = 0;
		while (si < iface.interfaces.length) {
			superInterfaces.push(ctx.lowerType(iface.interfaces[si]));
			si = si + 1;
		}
		var fields = new Array<{name:String, ty:TType<KotlinTyExt>, isReadOnly:Bool}>();
		var methods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var fi = 0;
		while (fi < iface.fields.length) {
			var f = iface.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(isFinalField, isConstField):
						fields.push({
							name: KotlinNameEscape.escape(f.name),
							ty: ctx.lowerType(f.ty),
							isReadOnly: isFinalField || isConstField || f.isFinal || findComputedGetterOnlyName(iface, f.name) != null
						});
					case IFKMethod(func):
						var ifaceTypeParamNames:Array<String> = [];
						var tpi = 0;
						while (tpi < iface.typeParams.length) {
							ifaceTypeParamNames.push(iface.typeParams[tpi].name);
							tpi = tpi + 1;
						}
						methods.push(lowerMethod(f, func, false, ctx, ifaceTypeParamNames, true, false));
				}
			}
			fi = fi + 1;
		}
		if (IrView.hasMeta(iface.meta, ":sealed") && fields.length == 0 && methods.length == 0 && superInterfaces.length == 0) {
			return [DExt(KDSealedInterface(KotlinNameEscape.escape(iface.name), typeParams, []))];
		}
		return [
			DInterface({
				fullName: iface.fullName,
				name: KotlinNameEscape.escape(iface.name),
				visibility: vis,
				typeParams: typeParams,
				superInterfaces: superInterfaces,
				fields: fields,
				methods: methods,
				span: iface.span
			})
		];
	}

	public static function lowerEnum(
		en:IrEnumDecl,
		ctx:KotlinLowerCtx
	):TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var vis:TVisibility = IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
		var typeParams = lowerTypeParams(en.typeParams, ctx);
		var isUnitOnly = true;
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].args.length > 0) {
				isUnitOnly = false;
			}
			i = i + 1;
		}
		if (isUnitOnly) {
			var variants = new Array<TEnumVariant<KotlinTyExt>>();
			var vi = 0;
			while (vi < en.ctors.length) {
				var ctor = en.ctors[vi];
				variants.push({
					name: KotlinNameEscape.escape(ctor.name),
					index: ctor.index,
					fields: [],
					span: ctor.span
				});
				vi = vi + 1;
			}
			return DEnum({
				fullName: en.fullName,
				name: KotlinNameEscape.escape(en.name),
				visibility: vis,
				typeParams: typeParams,
				variants: variants,
				isSealed: false,
				isIndirect: false,
				span: en.span
			});
		}
		var typeArgRefs = new Array<TType<KotlinTyExt>>();
		var ti = 0;
		while (ti < en.typeParams.length) {
			typeArgRefs.push(CoreAst.paramType(en.typeParams[ti].name));
			ti = ti + 1;
		}
		var baseType = CoreAst.namedType(en.fullName, KotlinNameEscape.escape(en.name), typeArgRefs);
		var members = new Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var ci = 0;
		while (ci < en.ctors.length) {
			members.push(lowerEnumVariantMember(en, en.ctors[ci], typeParams, baseType, ctx));
			ci = ci + 1;
		}
		return DExt(KDSealedInterface(KotlinNameEscape.escape(en.name), typeParams, members));
	}

	public static function lowerTypedef(
		def:IrTypedefDecl,
		ctx:KotlinLowerCtx
	):TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var vis:TVisibility = IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
		var typeParams = lowerTypeParams(def.typeParams, ctx);
		switch (def.target) {
			case TAnon(_, anonFields) if (anonFields.length > 0):
				var sig = brbr.policy.PolicyQueries.structureSignature(anonFields);
				var canonical = structTypedefLookup != null ? structTypedefLookup(sig) : null;
				if (canonical != null && canonical.name != def.name) {
					var canonFull = canonical.module + "." + canonical.name;
					return DTypeAlias(
						KotlinNameEscape.escape(def.name),
						vis,
						typeParams,
						CoreAst.namedType(canonFull, KotlinNameEscape.escape(canonical.name), []),
						def.span
					);
				}
				var fields = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				var i = 0;
				while (i < anonFields.length) {
					var af = anonFields[i];
					var fieldTy = ctx.lowerType(af.ty);
					if (af.isOptional) {
						fieldTy = CoreAst.nullableType(fieldTy);
					}
					fields.push({
						name: KotlinNameEscape.escape(af.name),
						ty: fieldTy,
						visibility: TVPublic,
						mutability: af.isFinal ? TMFinal : TMVar,
						isStatic: false,
						init: null,
						span: def.span
					});
					i = i + 1;
				}
				return DExt(KDDataClass({
					fullName: def.fullName,
					name: KotlinNameEscape.escape(def.name),
					visibility: vis,
					isValueType: false,
					isDataClass: true,
					isFinal: true,
					typeParams: typeParams,
					superType: null,
					interfaces: [],
					ctor: null,
					fields: fields,
					methods: [],
					statics: [],
					staticMethods: [],
					span: def.span
				}));
			case _:
				return DTypeAlias(KotlinNameEscape.escape(def.name), vis, typeParams, ctx.lowerType(def.target), def.span);
		}
	}

	public static function lowerAbstract(
		abs:IrAbstractDecl,
		ctx:KotlinLowerCtx
	):Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		if (IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var vis:TVisibility = IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
		var typeParams = lowerTypeParams(abs.typeParams, ctx);
		if (KotlinLowerType.isValueTypeAbstract(abs)) {
			return [DExt(KDValueClass(KotlinNameEscape.escape(abs.name), typeParams, "value", ctx.lowerType(abs.underlying), []))];
		}
		return [DTypeAlias(KotlinNameEscape.escape(abs.name), vis, typeParams, ctx.lowerType(abs.underlying), abs.span)];
	}

	public static function lowerTestSuite(
		cls:IrClassDecl,
		ctx:KotlinLowerCtx
	):TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var helpers = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var staticHelpers = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var cases = new Array<TTestCase<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		collectTestMembers(cls.name, cls.statics, true, helpers, staticHelpers, cases, ctx);
		collectTestMembers(cls.name, cls.fields, false, helpers, staticHelpers, cases, ctx);
		return DTestSuite(KotlinNameEscape.escape(cls.name), helpers, staticHelpers, cases, cls.span);
	}

	public static function lowerStmt(
		expr:IrExpr,
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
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
				var loweredVal = ctx.lowerExpr(value);
				if (isStringIrType(value.ty)) {
					var wrapped = CoreAst.mkExpr(
						ECall(TCTNew("RuntimeException", []), [loweredVal]),
						CoreAst.namedType("haxe.Exception", "RuntimeException", []),
						expr.span
					);
					SThrow(wrapped, expr.span);
				} else {
					SThrow(loweredVal, expr.span);
				}
			case EReturn(value):
				if (value != null) {
					var loweredRet = ctx.lowerExpr(value);
					if (activeRetIrType != null) {
						loweredRet = KotlinLowerExpr.coerceRecordLitToTargetType(loweredRet, activeRetIrType, ctx.lowerType(activeRetIrType), ctx.lowerType, ctx.view);
					}
					if (activeRetIrType != null && KotlinLowerExpr.isFloat32(activeRetIrType, FRNone)) {
						loweredRet = KotlinLowerExpr.maybeWrapToFloat(loweredRet, loweredRet.ty, value.span);
					}
					SReturn(loweredRet, expr.span);
				} else {
					SReturn(null, expr.span);
				}
			case EBreak:
				SBreak(expr.span);
			case EContinue:
				SContinue(expr.span);
			case ECall(callee, _) if (KotlinLowerExpr.isVmOnlyIntrinsicCall(callee) != null):
				SBlock([], expr.span);
			case EBinOp(BOAssign, lhs, rhs):
				switch (lhs.kind) {
					case EArray(arrExpr, idxExpr) if (arrayGrowDefault(arrExpr.ty, ctx.lowerType, lhs.span) != null):
						var loweredArr = ctx.lowerExpr(arrExpr);
						var loweredIdx = ctx.lowerExpr(idxExpr);
						var loweredRhs = ctx.lowerExpr(rhs);
						var arrName = KotlinLowerExpr.freshTmp("_arr");
						var idxName = KotlinLowerExpr.freshTmp("_idx");
						var valName = KotlinLowerExpr.freshTmp("_val");
						var arrIdent = CoreAst.mkExpr(EIdent(arrName), ctx.lowerType(arrExpr.ty), lhs.span);
						var idxIdent = CoreAst.mkExpr(EIdent(idxName), CoreAst.int32Type(), idxExpr.span);
						var valIdent = CoreAst.mkExpr(EIdent(valName), ctx.lowerType(lhs.ty), rhs.span);
						var arrSize = CoreAst.mkExpr(EField(arrIdent, "size"), CoreAst.int32Type(), lhs.span);
						var cond = CoreAst.mkExpr(EBinary(TBLtEq, arrSize, idxIdent), CoreAst.boolType(), lhs.span);
						var defaultElem = arrayGrowDefault(arrExpr.ty, ctx.lowerType, lhs.span);
						var addDefault = CoreAst.mkExpr(
							ECall(TCTMethod(arrIdent, "add"), [defaultElem]),
							CoreAst.boolType(),
							lhs.span
						);
						var elemSet = CoreAst.mkExpr(EExt(KEArrayGet(arrIdent, idxIdent)), ctx.lowerType(lhs.ty), lhs.span);
						SBlock([
							SLocal(arrName, ctx.lowerType(arrExpr.ty), TMFinal, loweredArr, arrExpr.span),
							SLocal(idxName, CoreAst.int32Type(), TMFinal, loweredIdx, idxExpr.span),
							SLocal(valName, ctx.lowerType(lhs.ty), TMFinal, loweredRhs, rhs.span),
							SWhile(cond, [SExpr(addDefault, lhs.span)], lhs.span),
							SAssign(elemSet, null, valIdent, expr.span)
						], expr.span);
					case EArray(arrExpr, idxExpr):
						var loweredArr = ctx.lowerExpr(arrExpr);
						var loweredIdx = ctx.lowerExpr(idxExpr);
						var loweredRhs = KotlinLowerExpr.coerceRecordLitToTargetType(ctx.lowerExpr(rhs), lhs.ty, ctx.lowerType(lhs.ty), ctx.lowerType, ctx.view);
						var rawArrTy = ctx.lowerType(arrExpr.ty);
						var arrNonNullTy = switch (rawArrTy) {
							case TTyNullable(inner): inner;
							case _: rawArrTy;
						};
						var arrBind = switch (rawArrTy) {
							case TTyNullable(_): CoreAst.mkExpr(EExt(KENotNull(loweredArr)), arrNonNullTy, arrExpr.span);
							case _: loweredArr;
						};
						var arrName = KotlinLowerExpr.freshTmp("_arr");
						var idxName = KotlinLowerExpr.freshTmp("_idx");
						var valName = KotlinLowerExpr.freshTmp("_val");
						var arrIdent = CoreAst.mkExpr(EIdent(arrName), arrNonNullTy, lhs.span);
						var idxIdent = CoreAst.mkExpr(EIdent(idxName), CoreAst.int32Type(), idxExpr.span);
						var valIdent = CoreAst.mkExpr(EIdent(valName), ctx.lowerType(lhs.ty), rhs.span);
						var arrSize = CoreAst.mkExpr(EField(arrIdent, "size"), CoreAst.int32Type(), lhs.span);
						var isAppend = CoreAst.mkExpr(EBinary(TBEq, idxIdent, arrSize), CoreAst.boolType(), lhs.span);
						var addCall = CoreAst.mkExpr(ECall(TCTMethod(arrIdent, "add"), [valIdent]), CoreAst.boolType(), lhs.span);
						var elemSet = CoreAst.mkExpr(EExt(KEArrayGet(arrIdent, idxIdent)), ctx.lowerType(lhs.ty), lhs.span);
						SBlock([
							SLocal(arrName, arrNonNullTy, TMFinal, arrBind, arrExpr.span),
							SLocal(idxName, CoreAst.int32Type(), TMFinal, loweredIdx, idxExpr.span),
							SLocal(valName, ctx.lowerType(lhs.ty), TMFinal, loweredRhs, rhs.span),
							SIf(isAppend, [SExpr(addCall, lhs.span)], [SAssign(elemSet, null, valIdent, expr.span)], expr.span)
						], expr.span);
					case _:
						var kLhs = ctx.lowerExpr(lhs);
						var kRhs = ctx.lowerExpr(rhs);
						kRhs = KotlinLowerExpr.coerceRecordLitToTargetType(kRhs, lhs.ty, kLhs.ty, ctx.lowerType, ctx.view);
						var isNullLit = switch (kRhs.kind) {
							case ELit(TLNull): true;
							case _: false;
						};
						var rhsIsNullable = switch (kRhs.ty) {
							case TTyNullable(_): true;
							case _: false;
						};
						if (!isNullLit && rhsIsNullable && KotlinLowerExpr.isConcreteNonNullIrType(lhs.ty)) {
							kRhs = KotlinLowerExpr.coerceNullableArgToNonNull(kRhs, kLhs.ty, rhs.span);
						}
						if (KotlinLowerExpr.isFloat32(lhs.ty, expr.floatRole)) {
							kRhs = KotlinLowerExpr.maybeWrapToFloat(kRhs, kLhs.ty, expr.span);
						}
						SAssign(kLhs, null, kRhs, expr.span);
				}
			case EBinOp(BOAssignOp(innerOp), lhs, rhs):
				var lExpr = ctx.lowerExpr(lhs);
				var rExpr = ctx.lowerExpr(rhs);
				var mapped = KotlinLowerExpr.mapBinOp(innerOp);
				var isArith = switch (innerOp) {
					case BOAdd | BOSub | BOMul | BODiv | BOMod: true;
					case _: false;
				};
				if (isArith && mapped != null && (KotlinLowerExpr.isFloat32(lhs.ty, expr.floatRole) || KotlinLowerExpr.isFloat32(expr.ty, expr.floatRole))) {
					var cachePre:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
					var cachedLhs = cacheLvalueOnce(lExpr, cachePre, expr.span);
					var wrapped = KotlinLowerExpr.maybeWrapToFloat(CoreAst.mkExpr(EBinary(mapped, cachedLhs, rExpr), cachedLhs.ty, expr.span), cachedLhs.ty, expr.span);
					var assignStmt = SAssign(cachedLhs, null, wrapped, expr.span);
					if (cachePre.length > 0) {
						cachePre.push(assignStmt);
						SBlock(cachePre, expr.span);
					} else {
						assignStmt;
					}
				} else {
					SAssign(lExpr, mapped, rExpr, expr.span);
				}
			case EUnOp(UOIncrement, _, operand):
				var opExpr = ctx.lowerExpr(operand);
				if (KotlinLowerExpr.isFloat32(expr.ty, expr.floatRole) || KotlinLowerExpr.isFloat32(operand.ty, operand.floatRole)) {
					var oneF = CoreAst.mkExpr(ELit(TLFloat("1.0", 32)), opExpr.ty, expr.span);
					SAssign(opExpr, TBAdd, oneF, expr.span);
				} else {
					var spec = KotlinLowerExpr.intSpecForType(operand.ty);
					var one = CoreAst.mkExpr(ELit(brbr.passes.IntLitNormPass.normalizeIntLit("1", spec.bits, spec.isSigned)), ctx.lowerType(operand.ty), expr.span);
					SAssign(opExpr, TBAdd, one, expr.span);
				}
			case EUnOp(UODecrement, _, operand):
				var opExpr = ctx.lowerExpr(operand);
				if (KotlinLowerExpr.isFloat32(expr.ty, expr.floatRole) || KotlinLowerExpr.isFloat32(operand.ty, operand.floatRole)) {
					var oneF = CoreAst.mkExpr(ELit(TLFloat("1.0", 32)), opExpr.ty, expr.span);
					SAssign(opExpr, TBSub, oneF, expr.span);
				} else {
					var spec = KotlinLowerExpr.intSpecForType(operand.ty);
					var one = CoreAst.mkExpr(ELit(brbr.passes.IntLitNormPass.normalizeIntLit("1", spec.bits, spec.isSigned)), ctx.lowerType(operand.ty), expr.span);
					SAssign(opExpr, TBSub, one, expr.span);
				}
			case EFunction(func):
				SExpr(lowerFunctionExpr(func, expr.ty, expr.span, ctx), expr.span);
			case EMeta(meta, inner):
				if (meta.name == "drop_local" || meta.name == "move_local") {
					SBlock([], expr.span);
				} else {
					lowerStmt(inner, ctx);
				}
			case _:
				SExpr(ctx.lowerExpr(expr), expr.span);
		};
	}

	public static function lowerBlockStmts(
		expr:IrExpr,
		ctx:KotlinLowerCtx
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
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
		ctx:KotlinLowerCtx
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var prevShadowed = KotlinLowerExpr.getShadowedInoutNames().copy();
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			var unwrapped = s;
			var isVmMeta = false;
			while (true) {
				switch (unwrapped.kind) {
					case EMeta(meta, inner):
						if (meta.name == "drop_local" || meta.name == "move_local") {
							isVmMeta = true;
							break;
						}
						unwrapped = inner;
					case _: break;
				}
			}
			var isVmCall = switch (unwrapped.kind) {
				case ECall(callee, _): KotlinLowerExpr.isVmOnlyIntrinsicCall(callee) != null;
				case _: false;
			};
			if (isVmMeta || isVmCall) {
				i = i + 1;
				continue;
			}
			switch (s.kind) {
				case ESwitch(subject, cases, defaultBody, _):
					var swStmts = lowerSwitchStmts(subject, cases, defaultBody, s.span, ctx);
					var si = 0;
					while (si < swStmts.length) {
						out.push(swStmts[si]);
						si = si + 1;
					}
				case _:
					out.push(lowerStmt(s, ctx));
			}
			i = i + 1;
		}
		KotlinLowerExpr.setShadowedInoutNames(prevShadowed);
		return out;
	}

	public static function lowerVar(
		v:IrVar,
		init:Null<IrExpr>,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var ty:Null<TType<KotlinTyExt>> = ctx.lowerType(v.ty);
		var mutability:TMutability = v.isMutable ? TMVar : TMLet;
		var loweredInit:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = init != null ? ctx.lowerExpr(init) : null;
		if (init != null && ctx.view != null) {
			switch (init.kind) {
				case EArrayDecl(elems) if (elems.length >= 2):
					var elemTypes:Array<IrType> = [];
					var ei = 0;
					while (ei < elems.length) {
						elemTypes.push(elems[ei].ty);
						ei = ei + 1;
					}
					var common = findCommonInterface(elemTypes, ctx.view);
					if (common != null) {
						ty = CoreAst.arrayType(ctx.lowerType(common), false);
					}
				case EIf(_, thenB, elseB) if (elseB != null):
					var common = findCommonInterface([thenB.ty, elseB.ty], ctx.view);
					if (common != null) {
						var loweredCommon = ctx.lowerType(common);
						ty = (isNullableIrType(thenB.ty) || isNullableIrType(elseB.ty))
							? CoreAst.nullableType(loweredCommon)
							: loweredCommon;
					}
				case ECall(callee, _) if (loweredInit != null):
					if (!isNullableIrType(v.ty) && callTargetsWidenedNullableMethod(callee, ctx.view)) {
						loweredInit = CoreAst.mkExpr(EExt(KENotNull(loweredInit)), ty, init.span);
					}
					switch (v.ty) {
						case TError:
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
				case _:
			}
			if (loweredInit != null) {
				loweredInit = KotlinLowerExpr.coerceRecordLitToTargetType(loweredInit, v.ty, ty, ctx.lowerType, ctx.view);
			}
		}
		if (loweredInit != null && KotlinLowerExpr.isFloat32(v.ty, v.floatRole)) {
			loweredInit = KotlinLowerExpr.maybeWrapToFloat(loweredInit, ty, span);
		} else if (loweredInit != null && KotlinLowerExpr.isFloatIrType(v.ty) && KotlinLowerExpr.isIntTType(loweredInit.ty)) {
			loweredInit = KotlinLowerExpr.coerceExprToFloat(loweredInit, KotlinLowerExpr.floatBitsForType(v.ty, v.floatRole), span);
		}
		if (!v.isInout && KotlinLowerExpr.isInoutLocal(v.name)) {
			KotlinLowerExpr.shadowInoutName(v.name);
		}
		return SLocal(KotlinNameEscape.escape(v.name), ty, mutability, loweredInit, span);
	}

	public static function lowerIf(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var loweredCond = ctx.lowerExpr(cond);
		var condIsNullableBool = switch (loweredCond.ty) {
			case TTyNullable(TTyScalar(TSBool)): true;
			case _:
				switch (cond.kind) {
					case EField(recv, fname, _):
						var fields = KotlinLowerExpr.resolveAnonFieldsForIrType(recv.ty, ctx.view);
						var opt = false;
						if (fields != null) {
							for (fld in fields) {
								if (fld.name == fname && (fld.isOptional || isNullableIrType(fld.ty))) {
									opt = true;
									break;
								}
							}
						}
						opt;
					case _: false;
				}
		};
		if (condIsNullableBool) {
			loweredCond = CoreAst.mkExpr(EBinary(TBEq, loweredCond, CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), cond.span)), CoreAst.boolType(), cond.span);
		}
		var thenStmts = lowerBlockStmts(thenBranch, ctx);
		var elseStmts:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>> = elseBranch != null
			? lowerBlockStmts(elseBranch, ctx)
			: null;
		return SIf(loweredCond, thenStmts, elseStmts, span);
	}

	public static function lowerWhile(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (!isDoWhile) {
			var condIsIterator = switch (cond.ty) {
				case TClass("Iterator", _) | TInterface("Iterator", _) | TClass("std.Iterator", _) | TInterface("std.Iterator", _): true;
				case _: false;
			};
			if (condIsIterator) {
				switch (cond.kind) {
					case ECall(callee, args) if (args.length == 0):
						switch (callee.kind) {
							case EField(iterableExpr, fieldName, false) if (fieldName == "iterator" || fieldName == "keys" || fieldName == "values"):
								switch (body.kind) {
									case EBlock(stmts) if (stmts.length >= 1):
										switch (stmts[0].kind) {
											case EVar(iterVar, null):
												var loopBody:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
												var si = 1;
												while (si < stmts.length) {
													var inner = lowerBlockStmts(stmts[si], ctx);
													var ii = 0;
													while (ii < inner.length) {
														loopBody.push(inner[ii]);
														ii = ii + 1;
													}
													si = si + 1;
												}
												var iterTarget = (fieldName == "iterator")
													? ctx.lowerExpr(iterableExpr)
													: ctx.lowerExpr(cond);
												return SForIter(
													KotlinNameEscape.escape(iterVar.name),
													iterTarget,
													loopBody,
													span
												);
											case _:
										}
									case _:
								}
							case _:
						}
					case _:
				}
			}
		}
		var loweredCond = ctx.lowerExpr(cond);
		var bodyStmts = lowerBlockStmts(body, ctx);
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
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return SForRange(
			KotlinNameEscape.escape(iterVar.name),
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
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return SForIter(
			KotlinNameEscape.escape(itemName),
			ctx.lowerExpr(iterExpr),
			lowerBlockStmts(body, ctx),
			span
		);
	}

	public static function lowerSwitchStmts(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var enumInner:Null<IrExpr> = KotlinLowerExpr.unwrapEnumIndexInner(subject);
		if (enumInner != null && !KotlinLowerExpr.isSimpleEnumScrutinee(enumInner)) {
			var tmpVar = KotlinLowerExpr.freshSwitchTempVar(enumInner);
			var tmpLocal:IrExpr = {
				kind: ELocal(tmpVar),
				ty: enumInner.ty,
				span: enumInner.span,
				floatRole: enumInner.floatRole,
				useMode: enumInner.useMode
			};
			var rwCases = KotlinLowerExpr.rewriteEnumParamInCases(cases, enumInner, tmpLocal);
			var rwDefault = defaultBody != null ? KotlinLowerExpr.rewriteEnumParamExpr(defaultBody, enumInner, tmpLocal) : null;
			var newSubject:IrExpr = {
				kind: EEnumIndex(tmpLocal),
				ty: subject.ty,
				span: subject.span,
				floatRole: subject.floatRole,
				useMode: subject.useMode
			};
			var tmpDecl:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = SLocal(
				tmpVar.name,
				null,
				TMFinal,
				ctx.lowerExpr(enumInner),
				enumInner.span
			);
			return [tmpDecl, lowerSwitchCore(newSubject, rwCases, rwDefault, span, ctx)];
		}
		return [lowerSwitchCore(subject, cases, defaultBody, span, ctx)];
	}

	public static function lowerSwitch(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var stmts = lowerSwitchStmts(subject, cases, defaultBody, span, ctx);
		return stmts.length == 1 ? stmts[0] : SBlock(stmts, span);
	}

	static function lowerSwitchCore(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var loweredSubject = ctx.lowerExpr(subject);
		var loweredDefault:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>> = defaultBody != null
			? lowerBlockStmts(defaultBody, ctx)
			: null;
		var isSealed = isSealedEnumSubject(subject.ty, ctx);
		var enumLocalName = extractEnumLocalName(subject.ty);
		var subjectIsNullable = isNullableIrType(subject.ty);
		var enumInner = KotlinLowerExpr.unwrapEnumIndexInner(subject);
		var enumFull = enumInner != null ? KotlinLowerExpr.extractEnumFullNameFromIr(enumInner.ty) : null;
		var enumDecl = (enumFull != null && ctx.view != null) ? ctx.view.getEnum(enumFull) : null;
		var arms = new Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var hasWildcardNull = false;
			var nonWildcardValues = new Array<IrExpr>();
			var vi = 0;
			while (vi < c.values.length) {
				var v = c.values[vi];
				var isWildcardNull = switch (v.kind) {
					case EConst(ICNull): !subjectIsNullable;
					case _: false;
				};
				if (isWildcardNull) {
					hasWildcardNull = true;
				} else {
					nonWildcardValues.push(v);
				}
				vi = vi + 1;
			}
			var vals = hasWildcardNull ? nonWildcardValues : c.values;
			if (hasWildcardNull && loweredDefault == null) {
				loweredDefault = lowerBlockStmts(c.body, ctx);
			}
			if (vals.length > 0 || !hasWildcardNull) {
				var splitDone = false;
				if (vals.length > 1 && enumDecl != null) {
					var caseCtorNames = new Array<String>();
					var cvi = 0;
					while (cvi < vals.length) {
						var cIdx = KotlinLowerExpr.extractEnumIndexInt(vals[cvi]);
						var cCtor = cIdx != null ? KotlinLowerExpr.findEnumCtorByIndex(enumDecl, cIdx) : null;
						if (cCtor != null) {
							caseCtorNames.push(cCtor.name);
						}
						cvi = cvi + 1;
					}
					if (caseCtorNames.length > 1 && KotlinLowerExpr.exprUsesEnumParamCtors(c.body, enumDecl.fullName, caseCtorNames)) {
						var svi = 0;
						while (svi < vals.length) {
							var sv = vals[svi];
							var sIdx = KotlinLowerExpr.extractEnumIndexInt(sv);
							var sCtor = sIdx != null ? KotlinLowerExpr.findEnumCtorByIndex(enumDecl, sIdx) : null;
							var armBody = (sCtor != null && sCtor.args.length > 0)
								? KotlinLowerExpr.rewriteEnumParamCtorInExpr(c.body, enumDecl.fullName, caseCtorNames, sCtor.name, enumDecl)
								: c.body;
							var sPat = if (isSealed) {
								lowerSealedSwitchPatterns(enumLocalName, [sv], ctx);
							} else {
								lowerCoreSwitchPatterns([sv], ctx);
							};
							arms.push({
								pattern: sPat,
								guard: null,
								body: lowerBlockStmts(armBody, ctx)
							});
							svi = svi + 1;
						}
						splitDone = true;
					}
				}
				if (!splitDone) {
					var pat = if (isSealed) {
						lowerSealedSwitchPatterns(enumLocalName, vals, ctx);
					} else {
						lowerCoreSwitchPatterns(vals, ctx);
					};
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

	public static function lowerWhenExpr(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		ty:IrType,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var loweredSubject = ctx.lowerExpr(subject);
		var isSealed = isSealedEnumSubject(subject.ty, ctx);
		var branches = new Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var bodyVal = ctx.lowerExpr(c.body);
			var vi = 0;
			while (vi < c.values.length) {
				var v = c.values[vi];
				var cond:KotlinWhenCond = if (isSealed) {
					var ctorName = extractEnumCtorName(v);
					var enumName = extractEnumLocalName(subject.ty);
					var full = extractEnumFullName(subject.ty);
					var variantFull = full != null ? full + "." + ctorName : ctorName;
					var variantLocal = enumName.length > 0 ? enumName + "." + ctorName : ctorName;
					KWCIs(CoreAst.namedType(variantFull, variantLocal, []), false);
				} else {
					KWCExpr(ctx.lowerExpr(v));
				};
				branches.push({cond: cond, value: bodyVal});
				vi = vi + 1;
			}
			ci = ci + 1;
		}
		var elseExpr:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = defaultBody != null
			? ctx.lowerExpr(defaultBody)
			: null;
		return CoreAst.mkExpr(
			EExt(KEWhenExpr(loweredSubject, branches, elseExpr)),
			ctx.lowerType(ty),
			span
		);
	}

	public static function lowerTry(
		body:IrExpr,
		catches:Array<IrCatch>,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var tryStmts = lowerBlockStmts(body, ctx);
		if (catches.length == 0) {
			return SBlock(tryStmts, span);
		}
		if (catches.length == 1) {
			var c = catches[0];
			var errName = KotlinNameEscape.escape(c.local.name);
			var bodyStmts = lowerBlockStmts(c.body, ctx);
			if (isStringIrType(c.local.ty)) {
				var rawErrName = errName + "_ex";
				var throwableTy = CoreAst.namedType("kotlin.Throwable", "Throwable", []);
				var rawErrRef = CoreAst.mkExpr(EIdent(rawErrName), throwableTy, c.span);
				var msgField = CoreAst.mkExpr(EField(rawErrRef, "message"), CoreAst.nullableType(CoreAst.stringType()), c.span);
				var fallback = CoreAst.mkExpr(ECall(TCTMethod(rawErrRef, "toString"), []), CoreAst.stringType(), c.span);
				var msgExpr = CoreAst.mkExpr(EExt(KEElvis(msgField, fallback)), CoreAst.stringType(), c.span);
				var wrappedBody:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [
					SLocal(errName, CoreAst.stringType(), TMFinal, msgExpr, c.span)
				];
				var bi = 0;
				while (bi < bodyStmts.length) {
					wrappedBody.push(bodyStmts[bi]);
					bi = bi + 1;
				}
				return STryCatch(tryStmts, rawErrName, throwableTy, wrappedBody, null, span);
			}
			var catchTy:Null<TType<KotlinTyExt>> = isUntypedCatch(c.local.ty) ? null : ctx.lowerType(c.local.ty);
			return STryCatch(tryStmts, errName, catchTy, bodyStmts, null, span);
		}
		var rawErrName = KotlinNameEscape.escape(catches[0].local.name);
		var throwableTy = CoreAst.namedType("kotlin.Throwable", "Throwable", []);
		var hasStringCatch = false;
		var si = 0;
		while (si < catches.length) {
			if (isStringIrType(catches[si].local.ty)) {
				hasStringCatch = true;
				break;
			}
			si = si + 1;
		}
		if (hasStringCatch) {
			rawErrName = rawErrName + "_ex";
		}
		var errRef = CoreAst.mkExpr(EIdent(rawErrName), throwableTy, span);
		var chain:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [SThrow(errRef, span)];
		var i = catches.length - 1;
		while (i >= 0) {
			var c = catches[i];
			var localName = KotlinNameEscape.escape(c.local.name);
			var bodyStmts = lowerBlockStmts(c.body, ctx);
			if (isStringIrType(c.local.ty)) {
				var rawRef = CoreAst.mkExpr(EIdent(rawErrName), throwableTy, c.span);
				var msgField = CoreAst.mkExpr(EField(rawRef, "message"), CoreAst.nullableType(CoreAst.stringType()), c.span);
				var fallback = CoreAst.mkExpr(ECall(TCTMethod(rawRef, "toString"), []), CoreAst.stringType(), c.span);
				var msgExpr = CoreAst.mkExpr(EExt(KEElvis(msgField, fallback)), CoreAst.stringType(), c.span);
				var withBind:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [
					SLocal(localName, CoreAst.stringType(), TMFinal, msgExpr, c.span)
				];
				var bi = 0;
				while (bi < bodyStmts.length) {
					withBind.push(bodyStmts[bi]);
					bi = bi + 1;
				}
				if (i == catches.length - 1) {
					chain = withBind;
				} else {
					var rtTy = CoreAst.namedType("haxe.Exception", "RuntimeException", []);
					var cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = CoreAst.mkExpr(
						EExt(KEIsCheck(errRef, rtTy, false)),
						CoreAst.boolType(),
						c.span
					);
					chain = [SIf(cond, withBind, chain, c.span)];
				}
			} else {
				var catchTy = ctx.lowerType(c.local.ty);
				if (localName != rawErrName) {
					var boundInit = CoreAst.mkExpr(EIdent(rawErrName), catchTy, c.span);
					if (!isUntypedCatch(c.local.ty)) {
						boundInit = CoreAst.mkExpr(ECast(boundInit, catchTy, TCDowncast), catchTy, c.span);
					}
					var withBind = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
					withBind.push(SLocal(localName, catchTy, TMLet, boundInit, c.span));
					var bi = 0;
					while (bi < bodyStmts.length) {
						withBind.push(bodyStmts[bi]);
						bi = bi + 1;
					}
					bodyStmts = withBind;
				}
				if (isUntypedCatch(c.local.ty)) {
					chain = bodyStmts;
				} else {
					var cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = CoreAst.mkExpr(
						EExt(KEIsCheck(errRef, catchTy, false)),
						CoreAst.boolType(),
						c.span
					);
					chain = [SIf(cond, bodyStmts, chain, c.span)];
				}
			}
			i = i - 1;
		}
		return STryCatch(tryStmts, rawErrName, null, chain, null, span);
	}

	public static function lowerFunctionExpr(
		func:IrFunc,
		exprTy:IrType,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var prevRet = activeRetIrType;
		var prevInout = KotlinLowerExpr.getInoutLocals().copy();
		var prevInoutIds = KotlinLowerExpr.getInoutIds().copy();
		var prevShadowed = KotlinLowerExpr.getShadowedInoutNames().copy();
		activeRetIrType = func.retTy;
		var nextInout:Array<String> = [];
		var nextInoutIds:Array<Int> = [];
		var ai = 0;
		while (ai < func.args.length) {
			if (func.args[ai].isInout) {
				nextInout.push(func.args[ai].name);
				nextInoutIds.push(func.args[ai].id);
			}
			ai = ai + 1;
		}
		KotlinLowerExpr.setInoutLocals(nextInout);
		KotlinLowerExpr.setInoutIds(nextInoutIds);
		KotlinLowerExpr.setShadowedInoutNames([]);
		var params = lowerParams(func.args, ctx);
		var retTy = ctx.lowerType(func.retTy);
		var bodyStmts = func.body != null ? lowerBlockStmts(func.body, ctx) : [];
		bodyStmts = ensureTailReturn(bodyStmts, func.retTy, retTy);
		activeRetIrType = prevRet;
		KotlinLowerExpr.setInoutLocals(prevInout);
		KotlinLowerExpr.setInoutIds(prevInoutIds);
		KotlinLowerExpr.setShadowedInoutNames(prevShadowed);
		return CoreAst.mkExpr(
			ELambda(params, retTy, TLBBlock(bodyStmts)),
			ctx.lowerType(exprTy),
			span
		);
	}

	static function lowerTopLevelClass(
		cls:IrClassDecl,
		ctx:KotlinLowerCtx
	):Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out = new Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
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

	static function lowerEnumVariantMember(
		en:IrEnumDecl,
		ctor:IrEnumCtor,
		typeParams:Array<TTypeParam<KotlinTyExt>>,
		baseType:TType<KotlinTyExt>,
		ctx:KotlinLowerCtx
	):TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var fields = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var i = 0;
		while (i < ctor.args.length) {
			var arg = ctor.args[i];
			fields.push({
				name: KotlinNameEscape.escape(arg.name),
				ty: ctx.lowerType(arg.ty),
				visibility: TVPublic,
				mutability: TMLet,
				isStatic: false,
				init: null,
				span: arg.span
			});
			i = i + 1;
		}
		var hasArgs = fields.length > 0;
		return DClass({
			fullName: en.fullName + "." + ctor.name,
			name: KotlinNameEscape.escape(ctor.name),
			visibility: TVPublic,
			isValueType: false,
			isDataClass: hasArgs,
			isFinal: true,
			typeParams: typeParams,
			superType: null,
			interfaces: [baseType],
			ctor: null,
			fields: fields,
			methods: [],
			statics: [],
			staticMethods: [],
			span: ctor.span
		});
	}

	static function collectTestMembers(
		suiteName:String,
		fields:Array<IrField>,
		fromStatics:Bool,
		helpers:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		staticHelpers:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		cases:Array<TTestCase<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		ctx:KotlinLowerCtx
	):Void {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKMethod(func):
						var isTestMeta = hasMeta(f.meta, ":test");
						var role = TestLoweringPass.classifyTestClassMember(
							isTestMeta,
							fromStatics || f.isStatic,
							f.isPublic,
							isResultType(func.retTy)
						);
						switch (role) {
							case TMRTestCase(returnsResult):
								cases.push({
									suiteName: suiteName,
									name: KotlinNameEscape.escape(f.name),
									returnsResult: returnsResult,
									body: func.body != null ? lowerBlockStmts(func.body, ctx) : [],
									span: f.span
								});
							case TMRStaticHelper:
								staticHelpers.push(lowerMethod(f, func, true, ctx));
							case TMRPrivateHelper:
								helpers.push(lowerMethod(f, func, false, ctx));
							case TMRInvalidPublicMember(reason):
								throw suiteName + "." + f.name + ": " + reason;
						}
					case IFKVar(_, _):
				}
			}
			i = i + 1;
		}
	}

	static function lowerField(
		f:IrField,
		isFinalField:Bool,
		isConstField:Bool,
		isStatic:Bool,
		ctx:KotlinLowerCtx
	):TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var mutability:TMutability = if (isConstField) {
			TMConst;
		} else if (isFinalField || f.isFinal) {
			TMLet;
		} else {
			TMVar;
		};
		return {
			name: KotlinNameEscape.escape(f.name),
			ty: ctx.lowerType(f.ty),
			visibility: f.isPublic ? TVPublic : TVInternal,
			mutability: mutability,
			isStatic: isStatic,
			init: f.init != null ? ctx.lowerExpr(f.init) : null,
			span: f.span
		};
	}

	static function isPublicPropertyAccessor(members:Array<IrField>, name:String):Bool {
		var propName:Null<String> = if (StringTools.startsWith(name, "get_")) {
			name.substr(4);
		} else if (StringTools.startsWith(name, "set_")) {
			name.substr(4);
		} else {
			null;
		};
		if (propName == null || propName.length == 0) {
			return false;
		}
		var i = 0;
		while (i < members.length) {
			var m = members[i];
			if (m.name == propName && m.isPublic) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function fieldNeedsBoringToString(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TNull(inner) | TTypeRef(inner):
				fieldNeedsBoringToString(inner);
			case TClass(fullName, params) | TAbstract(fullName, params, _) | TInterface(fullName, params):
				if (fullName == "std.HashMap"
					|| fullName == "HashMap"
					|| fullName == "std.SortedMap"
					|| fullName == "SortedMap"
					|| fullName == "std.SortedSet"
					|| fullName == "SortedSet"
					|| StringTools.endsWith(fullName, ".HashMap")
					|| StringTools.endsWith(fullName, ".SortedMap")
					|| StringTools.endsWith(fullName, ".SortedSet")) {
					true;
				} else {
					false;
				}
			case _:
				false;
		};
	}

	static function shouldSuppressSynthesizedDataClassToString(
		isDataClass:Bool,
		f:IrField,
		func:IrFunc,
		cls:IrClassDecl
	):Bool {
		if (!isDataClass || f.name != "toString" || func.args.length != 0) {
			return false;
		}
		if (!IrView.hasMeta(f.meta, ":recordMember") && !IrView.hasMeta(f.meta, "recordMember")) {
			return false;
		}
		if (cls.ctor == null) {
			return false;
		}
		var storedNames:Array<String> = [];
		var i = 0;
		while (i < cls.fields.length) {
			var fld = cls.fields[i];
			if (!fld.isExtern) {
				switch (fld.kind) {
					case IFKVar(_, _):
						if (findComputedGetterOnlyName(cls, fld.name) == null) {
							if (fieldNeedsBoringToString(fld.ty)) {
								return false;
							}
							storedNames.push(fld.name);
						}
					case IFKMethod(_):
				}
			}
			i = i + 1;
		}
		return switch (cls.ctor.kind) {
			case IFKMethod(ctorFunc):
				if (ctorFunc.args.length != storedNames.length) {
					return false;
				}
				var j = 0;
				while (j < storedNames.length) {
					if (ctorFunc.args[j].name != storedNames[j]) {
						return false;
					}
					j = j + 1;
				}
				true;
			case IFKVar(_, _):
				false;
		};
	}

	static function lowerMethod(
		f:IrField,
		func:IrFunc,
		isStatic:Bool,
		ctx:KotlinLowerCtx,
		?excludeTypeParams:Array<String>,
		forcePublic:Bool = false,
		forceOverride:Bool = false
	):TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var retTy = ctx.lowerType(func.retTy);
		if (!isNullableIrType(func.retTy) && func.body != null && exprReturnsNull(func.body)) {
			retTy = CoreAst.nullableType(retTy);
		}
		var typeParams = collectMethodTypeParams(func, ctx, excludeTypeParams);
		var prevRet = activeRetIrType;
		var prevInout = KotlinLowerExpr.getInoutLocals().copy();
		var prevInoutIds = KotlinLowerExpr.getInoutIds().copy();
		var prevShadowed = KotlinLowerExpr.getShadowedInoutNames().copy();
		activeRetIrType = func.retTy;
		var nextInout:Array<String> = [];
		var nextInoutIds:Array<Int> = [];
		var ai = 0;
		while (ai < func.args.length) {
			if (func.args[ai].isInout) {
				nextInout.push(func.args[ai].name);
				nextInoutIds.push(func.args[ai].id);
			}
			ai = ai + 1;
		}
		KotlinLowerExpr.setInoutLocals(nextInout);
		KotlinLowerExpr.setInoutIds(nextInoutIds);
		KotlinLowerExpr.setShadowedInoutNames([]);
		var params = lowerParamsWithNullChecks(func.args, func.body, isNullableIrType(func.retTy), ctx);
		var bodyStmts = func.body != null ? lowerBlockStmts(func.body, ctx) : null;
		if (bodyStmts != null) {
			bodyStmts = ensureTailReturn(bodyStmts, func.retTy, retTy);
		}
		activeRetIrType = prevRet;
		KotlinLowerExpr.setInoutLocals(prevInout);
		KotlinLowerExpr.setInoutIds(prevInoutIds);
		KotlinLowerExpr.setShadowedInoutNames(prevShadowed);
		var isAnyOverride = !isStatic && (
			(f.name == "toString" && func.args.length == 0)
			|| (f.name == "hashCode" && func.args.length == 0)
			|| (f.name == "equals" && func.args.length == 1)
		);
		var methodVis:TVisibility = (forcePublic || f.isPublic || f.isOverride || forceOverride || isAnyOverride || IrView.hasMeta(f.meta, ":allow")) ? TVPublic : TVInternal;
		if (methodVis == TVPublic && signatureUsesPrivateType(params, retTy, ctx.isPrivateType)) {
			methodVis = TVInternal;
		}
		return {
			name: KotlinNameEscape.escape(f.name),
			visibility: methodVis,
			typeParams: typeParams,
			params: params,
			retType: retTy,
			body: bodyStmts,
			isStatic: isStatic,
			isAsync: false,
			isOverride: f.isOverride || forceOverride || isAnyOverride,
			span: f.span
		};
	}

	static function lowerParamsWithNullChecks(
		args:Array<IrVar>,
		body:Null<IrExpr>,
		retIsNullable:Bool,
		ctx:KotlinLowerCtx
	):Array<TParam<KotlinTyExt>> {
		var out = new Array<TParam<KotlinTyExt>>();
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			var ty = ctx.lowerType(a.ty);
			var isNullable = isNullableIrType(a.ty);
			var isOpt = isNullable || a.isOptional == true;
			if (a.isInout) {
				ty = KotlinLowerExpr.inoutSlotType(ty);
			} else if (!isNullable && body != null && !isInterfaceIrType(a.ty, ctx.view) && exprNullChecksVar(body, a.id, a.name) && !exprPassesVarToNonNullCtorArg(body, a.id, a.name, ctx.view) && (retIsNullable || !exprReturnsVarDirectly(body, a.id, a.name))) {
				ty = CoreAst.nullableType(ty);
				isOpt = true;
			}
			out.push({
				name: KotlinNameEscape.escape(a.name),
				label: null,
				ty: ty,
				isMutable: a.isMutable,
				isOptional: isOpt,
				isInout: a.isInout,
				span: a.span,
				defaultExpr: a.defaultExpr
			});
			i = i + 1;
		}
		return out;
	}

	static function lowerParams(
		args:Array<IrVar>,
		ctx:KotlinLowerCtx
	):Array<TParam<KotlinTyExt>> {
		var out = new Array<TParam<KotlinTyExt>>();
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			var ty = ctx.lowerType(a.ty);
			if (a.isInout) {
				ty = KotlinLowerExpr.inoutSlotType(ty);
			}
			out.push({
				name: KotlinNameEscape.escape(a.name),
				label: null,
				ty: ty,
				isMutable: a.isMutable,
				isOptional: isNullableIrType(a.ty) || a.isOptional == true,
				isInout: a.isInout,
				span: a.span,
				defaultExpr: a.defaultExpr
			});
			i = i + 1;
		}
		return out;
	}

	static function lowerTypeParams(
		params:Array<IrTypeParamInfo>,
		ctx:KotlinLowerCtx
	):Array<TTypeParam<KotlinTyExt>> {
		var out = new Array<TTypeParam<KotlinTyExt>>();
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var bounds = new Array<TType<KotlinTyExt>>();
			var bi = 0;
			while (bi < p.constraints.length) {
				bounds.push(ctx.lowerType(p.constraints[bi]));
				bi = bi + 1;
			}
			out.push({name: p.name, bounds: bounds});
			i = i + 1;
		}
		return out;
	}

	static function lowerSealedSwitchPatterns(
		enumLocalName:String,
		values:Array<IrExpr>,
		ctx:KotlinLowerCtx
	):TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (values.length == 0) {
			return PWildcard;
		}
		if (values.length == 1) {
			return lowerSingleSealedPattern(enumLocalName, values[0], ctx);
		}
		var parts = new Array<TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var i = 0;
		while (i < values.length) {
			parts.push(lowerSingleSealedPattern(enumLocalName, values[i], ctx));
			i = i + 1;
		}
		return POr(parts);
	}

	static function lowerSingleSealedPattern(
		enumLocalName:String,
		expr:IrExpr,
		ctx:KotlinLowerCtx
	):TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var ctorName = extractEnumCtorName(expr);
		if (ctorName.length > 0) {
			return PEnum(enumLocalName, KotlinNameEscape.escape(ctorName), []);
		}
		return PLit(ctx.lowerExpr(expr));
	}

	static function lowerCoreSwitchPatterns(
		values:Array<IrExpr>,
		ctx:KotlinLowerCtx
	):TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (values.length == 0) {
			return PWildcard;
		}
		if (values.length == 1) {
			return PLit(ctx.lowerExpr(values[0]));
		}
		var pats = new Array<TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var i = 0;
		while (i < values.length) {
			pats.push(PLit(ctx.lowerExpr(values[i])));
			i = i + 1;
		}
		return POr(pats);
	}

	static function collectSealedEnums(mod:IrModule):Array<String> {
		var out = new Array<String>();
		var i = 0;
		while (i < mod.decls.length) {
			switch (mod.decls[i]) {
				case IDEnum(en):
					var hasArgs = false;
					var ci = 0;
					while (ci < en.ctors.length) {
						if (en.ctors[ci].args.length > 0) {
							hasArgs = true;
						}
						ci = ci + 1;
					}
					if (hasArgs) {
						out.push(en.fullName);
					}
				case IDClass(_) | IDInterface(_) | IDAbstract(_) | IDTypedef(_):
			}
			i = i + 1;
		}
		return out;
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

	static function isPrivateTypeName(fullName:String, isPrivateType:Null<String->Bool>):Bool {
		if (isPrivateType == null || fullName == null || fullName == "") return false;
		if (isPrivateType(fullName)) return true;
		var shortIdx = fullName.lastIndexOf(".");
		if (shortIdx >= 0 && isPrivateType(fullName.substr(shortIdx + 1))) return true;
		return false;
	}

	static function typeUsesPrivateType(ty:TType<KotlinTyExt>, isPrivateType:Null<String->Bool>):Bool {
		if (ty == null || isPrivateType == null) return false;
		return switch (ty) {
			case TTyNamed(fullName, shortName, args):
				if (isPrivateTypeName(fullName, isPrivateType) || isPrivateTypeName(shortName, isPrivateType)) return true;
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
			case _:
				false;
		};
	}

	static function signatureUsesPrivateType(
		params:Array<TParam<KotlinTyExt>>,
		ret:TType<KotlinTyExt>,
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

	static function isSealedEnumSubject(ty:IrType, ctx:KotlinLowerCtx):Bool {
		var fullName = extractEnumFullName(ty);
		if (fullName == null) {
			return false;
		}
		if (ctx.isSealedEnum != null) {
			return ctx.isSealedEnum(fullName);
		}
		return false;
	}

	static function extractEnumFullName(ty:IrType):Null<String> {
		return switch (ty) {
			case TEnum(fullName, _):
				fullName;
			case TNull(inner):
				extractEnumFullName(inner);
			case TTypedef(_, _, _, target):
				extractEnumFullName(target);
			case _:
				null;
		};
	}

	static function extractEnumLocalName(ty:IrType):String {
		var full = extractEnumFullName(ty);
		if (full == null) {
			return "";
		}
		if (KotlinLowerType.isStdResultEnum(full) || full == "BoringResult" || full == "bir.IrTypes.BirResult") {
			return "BoringResult";
		}
		var dot = full.lastIndexOf(".");
		return dot >= 0 ? KotlinNameEscape.escape(full.substr(dot + 1)) : KotlinNameEscape.escape(full);
	}

	static function extractEnumCtorName(expr:IrExpr):String {
		return switch (expr.kind) {
			case EField(_, fieldName, _):
				fieldName;
			case ECall(callee, _):
				extractEnumCtorName(callee);
			case ELocal(v):
				v.name;
			case EMeta(_, inner):
				extractEnumCtorName(inner);
			case _:
				"";
		};
	}

	static function extractPackageName(moduleName:String):Null<String> {
		var dot = moduleName.lastIndexOf(".");
		if (dot <= 0) {
			return null;
		}
		return moduleName.substr(0, dot);
	}

	static function isUntypedCatch(ty:IrType):Bool {
		return switch (ty) {
			case TError | TVoid:
				true;
			case TClass(fullName, _):
				fullName == "Any" || fullName == "kotlin.Any" || fullName == "Throwable" || fullName == "kotlin.Throwable";
			case _:
				false;
		};
	}

	static function isResultType(ty:IrType):Bool {
		return switch (ty) {
			case TAbstract(fullName, _, _):
				fullName == "Result" || fullName == "std.Result" || fullName == "BoringResult";
			case TEnum(fullName, _):
				fullName == "Result" || fullName == "std.Result" || fullName == "BoringResult";
			case TTypedef(_, _, _, target):
				isResultType(target);
			case _:
				false;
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

	static function findComputedGetterOnlyName(cls:IrClassDecl, fieldName:String):Null<String> {
		var getterName = "get_" + fieldName;
		var setterName = "set_" + fieldName;
		var hasGetter = false;
		var hasSetter = false;
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			switch (f.kind) {
				case IFKMethod(_):
					if (f.name == getterName) hasGetter = true;
					if (f.name == setterName) hasSetter = true;
				case IFKVar(_, _):
			}
			fi = fi + 1;
		}
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			switch (sf.kind) {
				case IFKMethod(_):
					if (sf.name == getterName) hasGetter = true;
					if (sf.name == setterName) hasSetter = true;
				case IFKVar(_, _):
			}
			si = si + 1;
		}
		if (!hasGetter || hasSetter) {
			return null;
		}
		return getterName;
	}

	static function extractDataClassDefaultsAndFilterAssigns(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		storedFields:Array<IrField>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			var skip = false;
			switch (s) {
				case SAssign(target, null, value, _):
					switch (target.kind) {
						case EField(recv, fname):
							var isThis = switch (recv.kind) {
								case EIdent("this"): true;
								case _: false;
							};
							if (isThis) {
								var fi = 0;
								var isStored = false;
								while (fi < storedFields.length) {
									if (KotlinNameEscape.escape(storedFields[fi].name) == fname) {
										isStored = true;
										break;
									}
									fi = fi + 1;
								}
								if (isStored) {
									switch (value.kind) {
										case EIdent(vname) if (fname == vname):
											skip = true;
										case EExt(KEElvis(lhs, fallback)):
											switch (lhs.kind) {
												case EIdent(vname) if (fname == vname):
													var tfi = 0;
													while (tfi < fields.length) {
														if (fields[tfi].name == fname && fields[tfi].init == null) {
															fields[tfi].init = fallback;
															break;
														}
														tfi = tfi + 1;
													}
													skip = true;
												case _:
											}
										case _:
									}
								}
							}
						case _:
					}
				case _:
			}
			if (!skip) {
				out.push(s);
			}
			i = i + 1;
		}
		return out;
	}

	static function filterTrivialCtorAssigns(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		storedFields:Array<IrField>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			var skip = false;
			switch (s) {
				case SAssign(target, null, value, _):
					switch [target.kind, value.kind] {
						case [EField(recv, fname), EIdent(vname)] if (fname == vname):
							switch (recv.kind) {
								case EIdent("this"):
									var fi = 0;
									while (fi < storedFields.length) {
										if (KotlinNameEscape.escape(storedFields[fi].name) == fname) {
											skip = true;
											break;
										}
										fi = fi + 1;
									}
								case _:
							}
						case _:
					}
				case _:
			}
			if (!skip) {
				out.push(s);
			}
			i = i + 1;
		}
		return out;
	}

	static function isDataClassOrderable(
		cls:IrClassDecl,
		storedFields:Array<IrField>,
		view:Null<IrView>,
		visiting:Array<String>
	):Bool {
		if (visiting.indexOf(cls.fullName) >= 0) {
			return false;
		}
		var nextVisiting = visiting.copy();
		nextVisiting.push(cls.fullName);
		var i = 0;
		while (i < storedFields.length) {
			if (!isIrTypeOrderable(storedFields[i].ty, view, nextVisiting)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function unwrapIrTypeForOrd(ty:IrType):IrType {
		var cur = ty;
		while (true) {
			switch (cur) {
				case TTypeRef(target): cur = target;
				case TTypedef(_, _, _, target): cur = target;
				case _: return cur;
			}
		}
	}

	static function isIrTypeOrderable(ty:Null<IrType>, view:Null<IrView>, visiting:Array<String>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (unwrapIrTypeForOrd(ty)) {
			case TInt(_) | TBool | TString:
				true;
			case TFloat(_):
				false;
			case TAbstract(fullName, params, underlying):
				switch (fullName) {
					case "Int" | "StdTypes.Int" | "Int8" | "std.Int8" | "Int16" | "std.Int16" | "Int32" | "std.Int32"
						| "Int64" | "std.Int64" | "haxe.Int64" | "UInt" | "StdTypes.UInt" | "UInt8" | "std.UInt8"
						| "UInt16" | "std.UInt16" | "UInt32" | "std.UInt32" | "UInt64" | "std.UInt64" | "Bool" | "Char" | "std.Char":
						true;
					case "haxe.ds.ReadOnlyArray" | "ReadOnlyArray" | "std.ReadOnlyArray":
						params.length == 1 && isIrTypeOrderable(params[0], view, visiting);
					case "Float" | "Float32" | "Float64" | "Single":
						false;
					case _:
						isIrTypeOrderable(underlying, view, visiting);
				}
			case TClass("Array", params):
				params.length == 1 && isIrTypeOrderable(params[0], view, visiting);
			case TEnum(fullName, _):
				if (view == null) {
					false;
				} else {
					var en = view.getEnum(fullName);
					en != null && PolicyQueries.isParameterlessEnum(en);
				}
			case TNull(inner):
				isIrTypeOrderable(inner, view, visiting);
			case TClass(fullName, _):
				if (view == null) {
					false;
				} else {
					var target = view.getClass(fullName);
					if (target != null && IrTypeUtil.hasFlag(target.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						var sf:Array<IrField> = [];
						var ti = 0;
						while (ti < target.fields.length) {
							var f = target.fields[ti];
							if (!f.isExtern) {
								switch (f.kind) {
									case IFKVar(_, _):
										if (findComputedGetterOnlyName(target, f.name) == null) {
											sf.push(f);
										}
									case IFKMethod(_):
								}
							}
							ti = ti + 1;
						}
						sf.length > 0 && isDataClassOrderable(target, sf, view, visiting);
					} else {
						false;
					}
				}
			case TTypedef(_, _, _, target):
				isIrTypeOrderable(target, view, visiting);
			case TTypeRef(target):
				isIrTypeOrderable(target, view, visiting);
			case _:
				false;
		};
	}

	static function arrayGrowDefault(ty:Null<IrType>, lowerType:IrType -> TType<KotlinTyExt>, span:IrSpan):Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TClass("Array", params) | TClass("MutableList", params) if (params.length == 1):
				if (isNullableIrType(params[0])) {
					CoreAst.mkExpr(ELit(TLNull), CoreAst.nullableType(CoreAst.unitType()), span);
				} else {
					switch (params[0]) {
						case TInt(_) | TClass("Int", _):
							CoreAst.mkExpr(ELit(TLInt("0", 32, true)), CoreAst.int32Type(), span);
						case TFloat(_) | TClass("Float", _):
							var ft = lowerType(params[0]);
							var bits = switch (ft) {
								case TTyFloat(b, _): b;
								case _: 64;
							};
							CoreAst.mkExpr(ELit(TLFloat("0.0", bits)), ft, span);
						case TBool | TClass("Bool", _):
							CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), span);
						case TString | TClass("String", _):
							CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), span);
						case _:
							null;
					}
				}
			case TTypeRef(target) | TTypedef(_, _, _, target):
				arrayGrowDefault(target, lowerType, span);
			case _:
				null;
		};
	}

	static function isNullableElemArrayType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TClass("Array", params) if (params.length == 1):
				isNullableIrType(params[0]);
			case TClass("MutableList", params) if (params.length == 1):
				isNullableIrType(params[0]);
			case TTypeRef(target):
				isNullableElemArrayType(target);
			case TTypedef(_, _, _, target):
				isNullableElemArrayType(target);
			case _:
				false;
		};
	}

	static function isNullableIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TNull(_): true;
			case TTypeRef(target): isNullableIrType(target);
			case TTypedef(_, _, _, target): isNullableIrType(target);
			case _: false;
		};
	}

	static function isInterfaceIrType(ty:Null<IrType>, view:Null<IrView>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TInterface(_, _): true;
			case TClass(fullName, _):
				if (view != null) {
					var cls = view.getClass(fullName);
					cls != null && IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE);
				} else {
					false;
				}
			case TNull(inner): isInterfaceIrType(inner, view);
			case TTypeRef(target): isInterfaceIrType(target, view);
			case TTypedef(_, _, _, target): isInterfaceIrType(target, view);
			case _: false;
		};
	}

	static function unwrapNullableIrType(ty:Null<IrType>):Null<IrType> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TNull(inner): unwrapNullableIrType(inner);
			case TTypeRef(target): unwrapNullableIrType(target);
			case TTypedef(_, _, _, target): unwrapNullableIrType(target);
			case _: ty;
		};
	}

	static function findCommonInterface(types:Array<IrType>, view:IrView):Null<IrType> {
		if (types.length < 2) {
			return null;
		}
		var firstTy = unwrapNullableIrType(types[0]);
		var firstName = extractClassName(firstTy);
		if (firstName == null) {
			return null;
		}
		var allSame = true;
		var ti = 1;
		while (ti < types.length) {
			if (extractClassName(unwrapNullableIrType(types[ti])) != firstName) {
				allSame = false;
			}
			ti = ti + 1;
		}
		if (allSame) {
			return null;
		}
		var firstIfaces = collectImplementedInterfaces(firstTy, view);
		var fi = 0;
		while (fi < firstIfaces.length) {
			var candidate = firstIfaces[fi];
			var candName = extractClassName(candidate);
			if (candName != null) {
				var ok = true;
				var oi = 1;
				while (oi < types.length) {
					var otherIfaces = collectImplementedInterfaces(unwrapNullableIrType(types[oi]), view);
					var found = false;
					var j = 0;
					while (j < otherIfaces.length) {
						if (extractClassName(otherIfaces[j]) == candName) {
							found = true;
							break;
						}
						j = j + 1;
					}
					if (!found) {
						ok = false;
						break;
					}
					oi = oi + 1;
				}
				if (ok) {
					return candidate;
				}
			}
			fi = fi + 1;
		}
		return null;
	}

	static function extractClassName(ty:Null<IrType>):Null<String> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TClass(fullName, _): fullName;
			case TInterface(fullName, _): fullName;
			case TTypeRef(target): extractClassName(target);
			case TTypedef(_, _, _, target): extractClassName(target);
			case _: null;
		};
	}

	static function collectImplementedInterfaces(ty:Null<IrType>, view:IrView):Array<IrType> {
		var name = extractClassName(ty);
		if (name == null) {
			return [];
		}
		var cls = view.getClass(name);
		if (cls == null) {
			return [];
		}
		var out:Array<IrType> = [];
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)) {
			out.push(ty);
		}
		var i = 0;
		while (i < cls.interfaces.length) {
			out.push(cls.interfaces[i]);
			i = i + 1;
		}
		return out;
	}

	public static function callTargetsWidenedNullableMethod(callee:IrExpr, view:IrView):Bool {
		switch (callee.kind) {
			case EField(target, fieldName, isStatic):
				var ownerName:Null<String> = if (isStatic) {
					switch (target.kind) {
						case ETypeExpr(n): n;
						case _: null;
					}
				} else {
					extractClassName(target.ty);
				};
				if (ownerName == null) {
					return false;
				}
				var cls = view.getClass(ownerName);
				if (cls == null) {
					return false;
				}
				var list = isStatic ? cls.statics : cls.fields;
				var i = 0;
				while (i < list.length) {
					var f = list[i];
					if (f.name == fieldName) {
						switch (f.kind) {
							case IFKMethod(func):
								return !isNullableIrType(func.retTy) && func.body != null && exprReturnsNull(func.body);
							case IFKVar(_, _):
								return false;
						}
					}
					i = i + 1;
				}
				return false;
			case _:
				return false;
		}
	}

	public static function exprReturnsNull(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EReturn(val):
				val != null && valueExprCanBeNull(val);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprReturnsNull(stmts[i])) return true;
					i = i + 1;
				}
				false;
			case EIf(_, thenB, elseB):
				exprReturnsNull(thenB) || (elseB != null && exprReturnsNull(elseB));
			case EWhile(_, body, _):
				exprReturnsNull(body);
			case ERangeFor(_, _, _, body):
				exprReturnsNull(body);
			case ESwitch(_, cases, defaultBody, _):
				var ci = 0;
				while (ci < cases.length) {
					if (exprReturnsNull(cases[ci].body)) return true;
					ci = ci + 1;
				}
				defaultBody != null && exprReturnsNull(defaultBody);
			case ETry(body, catches):
				if (exprReturnsNull(body)) return true;
				var ki = 0;
				while (ki < catches.length) {
					if (exprReturnsNull(catches[ki].body)) return true;
					ki = ki + 1;
				}
				false;
			case EMeta(_, inner):
				exprReturnsNull(inner);
			case _:
				false;
		};
	}

	static function valueExprCanBeNull(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EConst(ICNull): true;
			case EIf(_, thenB, elseB):
				valueExprCanBeNull(thenB) || (elseB != null && valueExprCanBeNull(elseB));
			case EBlock(stmts):
				stmts.length > 0 && valueExprCanBeNull(stmts[stmts.length - 1]);
			case ESwitch(_, cases, defaultBody, _):
				var ci = 0;
				while (ci < cases.length) {
					if (valueExprCanBeNull(cases[ci].body)) return true;
					ci = ci + 1;
				}
				defaultBody != null && valueExprCanBeNull(defaultBody);
			case EMeta(_, inner):
				valueExprCanBeNull(inner);
			case _:
				false;
		};
	}

	static function exprPassesVarToNonNullCtorArg(expr:IrExpr, varId:Int, varName:String, view:Null<IrView>):Bool {
		if (view == null) {
			return false;
		}
		return switch (expr.kind) {
			case ENew(classFullName, _, args):
				var cls = view.getClass(classFullName);
				if (cls != null && cls.ctor != null) {
					switch (cls.ctor.kind) {
						case IFKMethod(ctorFn):
							var ai = 0;
							while (ai < args.length && ai < ctorFn.args.length) {
								var p = ctorFn.args[ai];
								if (isLocalMatching(args[ai], varId, varName) && !isNullableIrType(p.ty) && p.isOptional != true) {
									return true;
								}
								ai = ai + 1;
							}
						case _:
					}
				}
				var i = 0;
				while (i < args.length) {
					if (exprPassesVarToNonNullCtorArg(args[i], varId, varName, view)) return true;
					i = i + 1;
				}
				false;
			case EIf(cond, thenB, elseB):
				if (exprPassesVarToNonNullCtorArg(cond, varId, varName, view)) return true;
				var guardsVar = switch (cond.kind) {
					case EBinOp(BONotEq, lhs, rhs):
						(isLocalMatching(lhs, varId, varName) && isNullConstExpr(rhs)) || (isLocalMatching(rhs, varId, varName) && isNullConstExpr(lhs));
					case _: false;
				};
				if (!guardsVar && exprPassesVarToNonNullCtorArg(thenB, varId, varName, view)) return true;
				elseB != null && exprPassesVarToNonNullCtorArg(elseB, varId, varName, view);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprPassesVarToNonNullCtorArg(stmts[i], varId, varName, view)) return true;
					i = i + 1;
				}
				false;
			case EReturn(val):
				val != null && exprPassesVarToNonNullCtorArg(val, varId, varName, view);
			case ECall(callee, args):
				if (exprPassesVarToNonNullCtorArg(callee, varId, varName, view)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprPassesVarToNonNullCtorArg(args[i], varId, varName, view)) return true;
					i = i + 1;
				}
				false;
			case EVar(_, init):
				init != null && exprPassesVarToNonNullCtorArg(init, varId, varName, view);
			case _:
				false;
		};
	}

	static function exprNullChecksVar(expr:IrExpr, varId:Int, varName:String):Bool {
		return switch (expr.kind) {
			case EBinOp(BOEq | BONotEq, lhs, rhs):
				var matchesLhs = isLocalMatching(lhs, varId, varName) && isNullConstExpr(rhs);
				var matchesRhs = isLocalMatching(rhs, varId, varName) && isNullConstExpr(lhs);
				matchesLhs || matchesRhs || exprNullChecksVar(lhs, varId, varName) || exprNullChecksVar(rhs, varId, varName);
			case EBinOp(_, lhs, rhs):
				exprNullChecksVar(lhs, varId, varName) || exprNullChecksVar(rhs, varId, varName);
			case EUnOp(_, _, op):
				exprNullChecksVar(op, varId, varName);
			case EIf(cond, thenB, elseB):
				exprNullChecksVar(cond, varId, varName) || exprNullChecksVar(thenB, varId, varName) || (elseB != null && exprNullChecksVar(elseB, varId, varName));
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprNullChecksVar(stmts[i], varId, varName)) return true;
					i = i + 1;
				}
				false;
			case EReturn(val):
				val != null && exprNullChecksVar(val, varId, varName);
			case EVar(_, init):
				init != null && exprNullChecksVar(init, varId, varName);
			case EWhile(cond, body, _):
				exprNullChecksVar(cond, varId, varName) || exprNullChecksVar(body, varId, varName);
			case ERangeFor(_, s, e, b):
				exprNullChecksVar(s, varId, varName) || exprNullChecksVar(e, varId, varName) || exprNullChecksVar(b, varId, varName);
			case ESwitch(subj, cases, def, _):
				if (exprNullChecksVar(subj, varId, varName)) return true;
				var ci = 0;
				while (ci < cases.length) {
					if (exprNullChecksVar(cases[ci].body, varId, varName)) return true;
					ci = ci + 1;
				}
				def != null && exprNullChecksVar(def, varId, varName);
			case ECall(callee, args):
				if (exprNullChecksVar(callee, varId, varName)) return true;
				var ai = 0;
				while (ai < args.length) {
					if (exprNullChecksVar(args[ai], varId, varName)) return true;
					ai = ai + 1;
				}
				false;
			case EMeta(_, inner):
				exprNullChecksVar(inner, varId, varName);
			case _:
				false;
		};
	}

	static function exprReturnsVarDirectly(expr:IrExpr, varId:Int, varName:String):Bool {
		return switch (expr.kind) {
			case EReturn(val):
				val != null && isLocalMatching(val, varId, varName);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprReturnsVarDirectly(stmts[i], varId, varName)) return true;
					i = i + 1;
				}
				false;
			case EIf(_, thenB, elseB):
				exprReturnsVarDirectly(thenB, varId, varName) || (elseB != null && exprReturnsVarDirectly(elseB, varId, varName));
			case EWhile(_, body, _):
				exprReturnsVarDirectly(body, varId, varName);
			case ERangeFor(_, _, _, body):
				exprReturnsVarDirectly(body, varId, varName);
			case ESwitch(_, cases, def, _):
				var ci = 0;
				while (ci < cases.length) {
					if (exprReturnsVarDirectly(cases[ci].body, varId, varName)) return true;
					ci = ci + 1;
				}
				def != null && exprReturnsVarDirectly(def, varId, varName);
			case EMeta(_, inner):
				exprReturnsVarDirectly(inner, varId, varName);
			case _:
				false;
		};
	}

	static function isLocalMatching(expr:IrExpr, varId:Int, varName:String):Bool {
		return switch (expr.kind) {
			case ELocal(v): v.id == varId || v.name == varName;
			case EMeta(_, inner): isLocalMatching(inner, varId, varName);
			case _: false;
		};
	}

	static function isNullConstExpr(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EConst(ICNull): true;
			case EMeta(_, inner): isNullConstExpr(inner);
			case _: false;
		};
	}

	static function collectMethodTypeParams(
		func:IrFunc,
		ctx:KotlinLowerCtx,
		?excludeNames:Array<String>
	):Array<TTypeParam<KotlinTyExt>> {
		var seen:Array<String> = [];
		if (excludeNames != null) {
			var ei = 0;
			while (ei < excludeNames.length) {
				seen.push(excludeNames[ei]);
				ei = ei + 1;
			}
		}
		var infos:Array<IrTypeParamInfo> = [];
		var i = 0;
		while (i < func.args.length) {
			collectTypeParamsFromType(func.args[i].ty, seen, infos);
			i = i + 1;
		}
		collectTypeParamsFromType(func.retTy, seen, infos);
		if (infos.length == 0) {
			return [];
		}
		var orderedParams:Array<String> = [];
		if (func.body != null) {
			collectOrderedTParams(func.body, orderedParams);
		}
		var out:Array<TTypeParam<KotlinTyExt>> = [];
		var j = 0;
		while (j < infos.length) {
			var info = infos[j];
			var bounds:Array<TType<KotlinTyExt>> = [];
			var bi = 0;
			while (bi < info.constraints.length) {
				bounds.push(ctx.lowerType(info.constraints[bi]));
				bi = bi + 1;
			}
			if (orderedParams.indexOf(info.name) >= 0) {
				var hasComparable = false;
				var ki = 0;
				while (ki < bounds.length) {
					switch (bounds[ki]) {
						case TTyNamed(_, "Comparable", _): hasComparable = true;
						case TTyFloat(_, _) | TTyScalar(_): hasComparable = true;
						case _:
					}
					ki = ki + 1;
				}
				if (!hasComparable) {
					bounds.push(CoreAst.namedType("kotlin.Comparable", "Comparable", [CoreAst.paramType(info.name)]));
				}
			}
			out.push({name: info.name, bounds: bounds});
			j = j + 1;
		}
		return out;
	}

	static function collectTypeParamsFromType(ty:Null<IrType>, seen:Array<String>, out:Array<IrTypeParamInfo>):Void {
		if (ty == null) {
			return;
		}
		switch (ty) {
			case TParam(info):
				if (seen.indexOf(info.name) < 0) {
					seen.push(info.name);
					out.push(info);
				}
			case TNull(inner):
				collectTypeParamsFromType(inner, seen, out);
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params) | TAbstract(_, params, _):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsFromType(params[i], seen, out);
					i = i + 1;
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					collectTypeParamsFromType(args[i].ty, seen, out);
					i = i + 1;
				}
				collectTypeParamsFromType(ret, seen, out);
			case TTypeRef(target):
				collectTypeParamsFromType(target, seen, out);
			case TTypedef(_, _, params, target):
				var i = 0;
				while (i < params.length) {
					collectTypeParamsFromType(params[i], seen, out);
					i = i + 1;
				}
				collectTypeParamsFromType(target, seen, out);
			case _:
		}
	}

	static function collectOrderedTParams(expr:IrExpr, out:Array<String>):Void {
		switch (expr.kind) {
			case EBinOp(BOLt | BOLtEq | BOGt | BOGtEq, lhs, rhs):
				markIfTParam(lhs.ty, out);
				markIfTParam(rhs.ty, out);
				collectOrderedTParams(lhs, out);
				collectOrderedTParams(rhs, out);
			case EBinOp(_, lhs, rhs):
				collectOrderedTParams(lhs, out);
				collectOrderedTParams(rhs, out);
			case EUnOp(_, _, op):
				collectOrderedTParams(op, out);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					collectOrderedTParams(stmts[i], out);
					i = i + 1;
				}
			case EIf(cond, thenB, elseB):
				collectOrderedTParams(cond, out);
				collectOrderedTParams(thenB, out);
				if (elseB != null) collectOrderedTParams(elseB, out);
			case EReturn(val):
				if (val != null) collectOrderedTParams(val, out);
			case EVar(_, init):
				if (init != null) collectOrderedTParams(init, out);
			case EWhile(cond, body, _):
				collectOrderedTParams(cond, out);
				collectOrderedTParams(body, out);
			case ERangeFor(_, s, e, b):
				collectOrderedTParams(s, out);
				collectOrderedTParams(e, out);
				collectOrderedTParams(b, out);
			case ESwitch(subj, cases, def, _):
				collectOrderedTParams(subj, out);
				var ci = 0;
				while (ci < cases.length) {
					collectOrderedTParams(cases[ci].body, out);
					ci = ci + 1;
				}
				if (def != null) collectOrderedTParams(def, out);
			case ECall(callee, args):
				collectOrderedTParams(callee, out);
				var ai = 0;
				while (ai < args.length) {
					collectOrderedTParams(args[ai], out);
					ai = ai + 1;
				}
			case EMeta(_, inner):
				collectOrderedTParams(inner, out);
			case _:
		}
	}

	static function markIfTParam(ty:Null<IrType>, out:Array<String>):Void {
		if (ty == null) {
			return;
		}
		switch (ty) {
			case TParam(info):
				if (out.indexOf(info.name) < 0) {
					out.push(info.name);
				}
			case TNull(inner):
				markIfTParam(inner, out);
			case TTypeRef(target):
				markIfTParam(target, out);
			case _:
		}
	}

	static function isStringIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TString: true;
			case TClass("String", _): true;
			case TTypeRef(target): isStringIrType(target);
			case _: false;
		};
	}

	static function isInterfaceMethodOverride(cls:IrClassDecl, methodName:String, view:Null<IrView>):Bool {
		if (view == null || cls.interfaces.length == 0) {
			return false;
		}
		var i = 0;
		while (i < cls.interfaces.length) {
			if (interfaceTypeDeclaresMethod(cls.interfaces[i], methodName, view)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function interfaceTypeDeclaresMethod(ifaceTy:IrType, methodName:String, view:IrView):Bool {
		var fullName = switch (ifaceTy) {
			case TInterface(n, _) | TClass(n, _): n;
			case TTypeRef(inner):
				return interfaceTypeDeclaresMethod(inner, methodName, view);
			case _: null;
		};
		if (fullName == null) {
			return false;
		}
		var iface = view.getClass(fullName);
		if (iface == null) {
			return false;
		}
		var fi = 0;
		while (fi < iface.fields.length) {
			var f = iface.fields[fi];
			if (f.name == methodName) {
				switch (f.kind) {
					case IFKMethod(_): return true;
					case _:
				}
			}
			fi = fi + 1;
		}
		var si = 0;
		while (si < iface.interfaces.length) {
			if (interfaceTypeDeclaresMethod(iface.interfaces[si], methodName, view)) {
				return true;
			}
			si = si + 1;
		}
		return false;
	}

	static function isInterfaceFieldOverride(cls:IrClassDecl, fieldName:String, view:Null<IrView>):Bool {
		if (view == null) {
			return false;
		}
		var i = 0;
		while (i < cls.interfaces.length) {
			if (interfaceTypeDeclaresField(cls.interfaces[i], fieldName, view)) {
				return true;
			}
			i = i + 1;
		}
		if (cls.superClass != null && interfaceTypeDeclaresField(cls.superClass, fieldName, view)) {
			return true;
		}
		return false;
	}

	static function interfaceTypeDeclaresField(ifaceTy:IrType, fieldName:String, view:IrView):Bool {
		var fullName = switch (ifaceTy) {
			case TInterface(n, _) | TClass(n, _): n;
			case TTypeRef(inner):
				return interfaceTypeDeclaresField(inner, fieldName, view);
			case _: null;
		};
		if (fullName == null) {
			return false;
		}
		var iface = view.getClass(fullName);
		if (iface == null) {
			return false;
		}
		var fi = 0;
		while (fi < iface.fields.length) {
			if (iface.fields[fi].name == fieldName) {
				return true;
			}
			fi = fi + 1;
		}
		var si = 0;
		while (si < iface.interfaces.length) {
			if (interfaceTypeDeclaresField(iface.interfaces[si], fieldName, view)) {
				return true;
			}
			si = si + 1;
		}
		return iface.superClass != null && interfaceTypeDeclaresField(iface.superClass, fieldName, view);
	}

	static function isVoidOrUnitIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return true;
		}
		return switch (ty) {
			case TVoid: true;
			case TClass("Void", _) | TClass("Unit", _) | TClass("kotlin.Unit", _): true;
			case TAbstract("Void", _, _) | TAbstract("Unit", _, _): true;
			case TTypeRef(inner): isVoidOrUnitIrType(inner);
			case _: false;
		};
	}

	static function ensureTailReturn(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		irRetTy:IrType,
		tRetTy:TType<KotlinTyExt>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		if (stmts.length == 0 || isVoidOrUnitIrType(irRetTy)) {
			return stmts;
		}
		var lastIdx = stmts.length - 1;
		switch (stmts[lastIdx]) {
			case SExpr(expr, sp):
				var retExpr = expr;
				if (KotlinLowerExpr.isFloat32(irRetTy, FRNone)) {
					retExpr = KotlinLowerExpr.maybeWrapToFloat(retExpr, tRetTy, sp);
				}
				var out = stmts.copy();
				out[lastIdx] = SReturn(retExpr, sp);
				return out;
			case SBlock(inner, sp) if (inner.length > 0):
				var out = stmts.copy();
				out[lastIdx] = SBlock(ensureTailReturn(inner, irRetTy, tRetTy), sp);
				return out;
			case SLocal(n, ty, mut, init, sp) if (BirMeta.isPerceusRetTemp(n)):
				var fixedTy = switch (ty) {
					case TTyNamed(_, "Option", []):
						switch (tRetTy) {
							case TTyNamed(_, "Option", args) if (args.length > 0): tRetTy;
							case _: ty;
						}
					case _: ty;
				};
				var out = stmts.copy();
				out[lastIdx] = SLocal(n, fixedTy, mut, init, sp);
				out.push(SReturn(CoreAst.mkExpr(EIdent(n), fixedTy, sp), sp));
				return out;
			case _:
				return stmts;
		}
	}

	static inline var DATA_BYTES_CHUNK_SIZE:Int = 4096;
	static inline var DATA_BYTES_BATCH_CHUNKS:Int = 256;

	static function lowerDataTable(
		dt:IrDataTable,
		span:IrSpan,
		?ownerPrefix:String
	):Null<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var rawDtName = (ownerPrefix != null && ownerPrefix.length > 0)
			? (ownerPrefix + "_" + dt.name)
			: dt.name;
		var escName = KotlinNameEscape.escape(rawDtName);
		var fields = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var methods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		switch (dt.kind) {
			case DKBytes:
				var raw = dt.byteValues != null ? dt.byteValues : [];
				var totalLen = raw.length;
				var chunkSize = (dt.chunkSize != null && dt.chunkSize > 0 && dt.chunkSize <= DATA_BYTES_CHUNK_SIZE)
					? dt.chunkSize
					: DATA_BYTES_CHUNK_SIZE;
				var byteArrayTy = CoreAst.namedType("kotlin.ByteArray", "ByteArray", []);
				var byteBufTy = CoreAst.namedType("java.nio.ByteBuffer", "java.nio.ByteBuffer", []);
				var intTy = CoreAst.int32Type();
				var decoderTy = CoreAst.namedType("java.util.Base64.Decoder", "java.util.Base64.Decoder", []);
				var chunkCount = 0;
				var offset = 0;
				var allChunkStmts = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				while (offset < totalLen) {
					var len = totalLen - offset;
					if (len > chunkSize) {
						len = chunkSize;
					}
					var chunkBytes = haxe.io.Bytes.alloc(len);
					var bi = 0;
					while (bi < len) {
						chunkBytes.set(bi, raw[offset + bi] & 0xFF);
						bi = bi + 1;
					}
					var b64 = haxe.crypto.Base64.encode(chunkBytes);
					var chunkFnName = "__chunk_" + Std.string(chunkCount);
					var decoderCall = CoreAst.mkExpr(ECall(TCTFreeFunc("java.util.Base64.getDecoder", null), []), decoderTy, span);
					var decodeCall = CoreAst.mkExpr(
						ECall(TCTMethod(decoderCall, "decode"), [CoreAst.mkExpr(ELit(TLString(b64)), CoreAst.stringType(), span)]),
						byteArrayTy,
						span
					);
					methods.push({
						name: chunkFnName,
						visibility: TVPrivate,
						typeParams: [],
						params: [],
						retType: byteArrayTy,
						body: [SReturn(decodeCall, span)],
						isStatic: false,
						isAsync: false,
						isOverride: false,
						span: span
					});
					var tmpName = "_c" + Std.string(chunkCount);
					allChunkStmts.push(SLocal(
						tmpName,
						byteArrayTy,
						TMLet,
						CoreAst.mkExpr(ECall(TCTFreeFunc(chunkFnName, null), []), byteArrayTy, span),
						span
					));
					var tmpRef = CoreAst.mkExpr(EIdent(tmpName), byteArrayTy, span);
					var outRef = CoreAst.mkExpr(EIdent("_out"), byteArrayTy, span);
					allChunkStmts.push(SExpr(
						CoreAst.mkExpr(
							ECall(TCTFreeFunc("System.arraycopy", null), [
								tmpRef,
								CoreAst.mkExpr(ELit(TLInt("0", 32, true)), intTy, span),
								outRef,
								CoreAst.mkExpr(ELit(TLInt(Std.string(offset), 32, true)), intTy, span),
								CoreAst.mkExpr(EField(tmpRef, "size"), intTy, span)
							]),
							CoreAst.unitType(),
							span
						),
						span
					));
					offset = offset + len;
					chunkCount = chunkCount + 1;
				}
				var initBody = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				initBody.push(SLocal(
					"_out",
					byteArrayTy,
					TMLet,
					CoreAst.mkExpr(ECall(TCTFreeFunc("ByteArray", null), [CoreAst.mkExpr(ELit(TLInt(Std.string(totalLen), 32, true)), intTy, span)]), byteArrayTy, span),
					span
				));
				if (chunkCount <= DATA_BYTES_BATCH_CHUNKS) {
					var si = 0;
					while (si < allChunkStmts.length) {
						initBody.push(allChunkStmts[si]);
						si = si + 1;
					}
				} else {
					var stmtsPerBatch = DATA_BYTES_BATCH_CHUNKS * 2;
					var batchIdx = 0;
					var stmtPos = 0;
					while (stmtPos < allChunkStmts.length) {
						var batchBody = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
						var endPos = stmtPos + stmtsPerBatch;
						if (endPos > allChunkStmts.length) {
							endPos = allChunkStmts.length;
						}
						while (stmtPos < endPos) {
							batchBody.push(allChunkStmts[stmtPos]);
							stmtPos = stmtPos + 1;
						}
						var batchFnName = "__init_batch_" + Std.string(batchIdx);
						methods.push({
							name: batchFnName,
							visibility: TVPrivate,
							typeParams: [],
							params: [{name: "_out", label: null, ty: byteArrayTy, isMutable: false, isOptional: false, isInout: false, span: span}],
							retType: CoreAst.unitType(),
							body: batchBody,
							isStatic: false,
							isAsync: false,
							isOverride: false,
							span: span
						});
						initBody.push(SExpr(
							CoreAst.mkExpr(
								ECall(TCTFreeFunc(batchFnName, null), [CoreAst.mkExpr(EIdent("_out"), byteArrayTy, span)]),
								CoreAst.unitType(),
								span
							),
							span
						));
						batchIdx = batchIdx + 1;
					}
				}
				initBody.push(SReturn(CoreAst.mkExpr(EIdent("_out"), byteArrayTy, span), span));
				methods.push({
					name: "__init_data",
					visibility: TVPrivate,
					typeParams: [],
					params: [],
					retType: byteArrayTy,
					body: initBody,
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: span
				});
				fields.push({
					name: "data",
					ty: byteArrayTy,
					visibility: TVPrivate,
					mutability: TMLet,
					isStatic: true,
					init: CoreAst.mkExpr(ECall(TCTFreeFunc("__init_data", null), []), byteArrayTy, span),
					span: span
				});
				fields.push({
					name: "length",
					ty: intTy,
					visibility: TVPublic,
					mutability: TMLet,
					isStatic: true,
					init: CoreAst.mkExpr(ELit(TLInt(Std.string(totalLen), 32, true)), intTy, span),
					span: span
				});
				var wrapCall = CoreAst.mkExpr(
					ECall(TCTFreeFunc("java.nio.ByteBuffer.wrap", null), [CoreAst.mkExpr(EIdent("data"), byteArrayTy, span)]),
					byteBufTy,
					span
				);
				var roCall = CoreAst.mkExpr(ECall(TCTMethod(wrapCall, "asReadOnlyBuffer"), []), byteBufTy, span);
				methods.push({
					name: "readOnlyView",
					visibility: TVPublic,
					typeParams: [],
					params: [],
					retType: byteBufTy,
					body: [SReturn(roCall, span)],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: span
				});
				return DExt(KDObjectDecl(escName, fields, methods));

			case DKInts:
				var intValues = dt.intValues != null ? dt.intValues : [];
				var intTy = CoreAst.int32Type();
				var elems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				var ii = 0;
				while (ii < intValues.length) {
					elems.push(CoreAst.mkExpr(ELit(TLInt(Std.string(intValues[ii]), 32, true)), intTy, span));
					ii = ii + 1;
				}
				var listTy = CoreAst.arrayType(intTy, true);
				fields.push({
					name: "data",
					ty: listTy,
					visibility: TVPublic,
					mutability: TMLet,
					isStatic: true,
					init: CoreAst.mkExpr(EArrayLit(elems), listTy, span),
					span: span
				});
				var intArrayTy = CoreAst.namedType("kotlin.IntArray", "IntArray", []);
				var dataRef = CoreAst.mkExpr(EIdent("data"), listTy, span);
				var allocCall = CoreAst.mkExpr(ECall(TCTFreeFunc("IntArray", null), [CoreAst.mkExpr(EField(dataRef, "size"), intTy, span)]), intArrayTy, span);
				var arrRef = CoreAst.mkExpr(EIdent("_arr"), intArrayTy, span);
				var iRef = CoreAst.mkExpr(EIdent("_i"), intTy, span);
				var loopCond = CoreAst.mkExpr(EBinary(TBLt, iRef, CoreAst.mkExpr(EField(dataRef, "size"), intTy, span)), CoreAst.boolType(), span);
				var elemAt = CoreAst.mkExpr(EExt(KEArrayGet(dataRef, iRef)), intTy, span);
				var setSlot = SAssign(CoreAst.mkExpr(EExt(KEArrayGet(arrRef, iRef)), intTy, span), null, elemAt, span);
				var incI = SAssign(iRef, TBAdd, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), intTy, span), span);
				methods.push({
					name: "__init_backing",
					visibility: TVPrivate,
					typeParams: [],
					params: [],
					retType: intArrayTy,
					body: [
						SLocal("_arr", intArrayTy, TMLet, allocCall, span),
						SLocal("_i", intTy, TMVar, CoreAst.mkExpr(ELit(TLInt("0", 32, true)), intTy, span), span),
						SWhile(loopCond, [setSlot, incI], span),
						SReturn(arrRef, span)
					],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: span
				});
				fields.push({
					name: "_backing",
					ty: intArrayTy,
					visibility: TVPrivate,
					mutability: TMLet,
					isStatic: true,
					init: CoreAst.mkExpr(ECall(TCTFreeFunc("__init_backing", null), []), intArrayTy, span),
					span: span
				});
				var backingRef = CoreAst.mkExpr(EIdent("_backing"), intArrayTy, span);
				var roView = CoreAst.mkExpr(ECall(TCTMethod(backingRef, "asList"), []), listTy, span);
				methods.push({
					name: "readOnlyInt32View",
					visibility: TVPublic,
					typeParams: [],
					params: [],
					retType: listTy,
					body: [SReturn(roView, span)],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: span
				});
				return DExt(KDObjectDecl(escName, fields, methods));

			case DKStrings:
				var strValues = dt.stringValues != null ? dt.stringValues : [];
				var strTy = CoreAst.stringType();
				var elems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				var si = 0;
				while (si < strValues.length) {
					elems.push(CoreAst.mkExpr(ELit(TLString(strValues[si])), strTy, span));
					si = si + 1;
				}
				var listTy = CoreAst.arrayType(strTy, true);
				fields.push({
					name: "data",
					ty: listTy,
					visibility: TVPublic,
					mutability: TMLet,
					isStatic: true,
					init: CoreAst.mkExpr(EArrayLit(elems), listTy, span),
					span: span
				});
				return DExt(KDObjectDecl(escName, fields, methods));

			case DKFloats:
				var fltValues = dt.floatValues != null ? dt.floatValues : [];
				var fltTy = CoreAst.floatType(64, FRNone);
				var elems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				var fi = 0;
				while (fi < fltValues.length) {
					var rawF = StringTools.trim(fltValues[fi]);
					var lowerF = rawF.toLowerCase();
					var canonF = if (lowerF == "nan") {
						"NaN";
					} else if (lowerF == "inf" || lowerF == "+inf" || lowerF == "infinity" || lowerF == "+infinity") {
						"Infinity";
					} else if (lowerF == "-inf" || lowerF == "-infinity") {
						"-Infinity";
					} else {
						rawF;
					};
					elems.push(CoreAst.mkExpr(ELit(TLFloat(canonF, 64)), fltTy, span));
					fi = fi + 1;
				}
				var listTy = CoreAst.arrayType(fltTy, true);
				fields.push({
					name: "data",
					ty: listTy,
					visibility: TVPublic,
					mutability: TMLet,
					isStatic: true,
					init: CoreAst.mkExpr(EArrayLit(elems), listTy, span),
					span: span
				});
				return DExt(KDObjectDecl(escName, fields, methods));
		}
	}

	static function collectNonNullIdents(
		cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		positive:Bool,
		out:Array<String>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r) if (positive):
				collectNonNullIdents(l, true, out);
				collectNonNullIdents(r, true, out);
			case EBinary(TBBoolOr, l, r) if (!positive):
				collectNonNullIdents(l, false, out);
				collectNonNullIdents(r, false, out);
			case EUnary(TUNot, inner):
				collectNonNullIdents(inner, !positive, out);
			case EBinary(op, l, r) if ((positive && op == TBNotEq) || (!positive && op == TBEq)):
				var nm:Null<String> = switch [l.kind, r.kind] {
					case [EIdent(n), ELit(TLNull)] | [ELit(TLNull), EIdent(n)]: n;
					case _: null;
				};
				if (nm != null && out.indexOf(nm) < 0) out.push(nm);
			case _:
		}
	}

	static function narrowNullCheckVars(
		cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		varTypes:Map<String, TType<KotlinTyExt>>,
		positive:Bool
	):Map<String, TType<KotlinTyExt>> {
		var names:Array<String> = [];
		collectNonNullIdents(cond, positive, names);
		if (names.length == 0) return varTypes;
		var narrowed:Null<Map<String, TType<KotlinTyExt>>> = null;
		for (nm in names) {
			var vt = lookupVarType(varTypes, nm);
			if (vt != null) {
				var inner = unwrapNullableValueType(vt);
				if (inner != vt) {
					if (narrowed == null) {
						narrowed = new Map<String, TType<KotlinTyExt>>();
						for (k in varTypes.keys()) narrowed.set(k, varTypes.get(k));
					}
					narrowed.set(nm, inner);
				}
			}
		}
		return narrowed != null ? narrowed : varTypes;
	}

	static function unwrapNullableValueType(ty:Null<TType<KotlinTyExt>>):Null<TType<KotlinTyExt>> {
		return switch (ty) {
			case TTyNullable(inner): inner;
			case _: ty;
		};
	}

	static function valueClassInfo(ty:Null<TType<KotlinTyExt>>, view:Null<IrView>, localValueClasses:Map<String, TType<KotlinTyExt>>):Null<{shortName:String, fullName:String, underlying:TType<KotlinTyExt>}> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNamed(fullName, shortName, _):
				if (view != null) {
					var absDecl = view.getAbstract(fullName);
					if (absDecl != null && KotlinLowerType.isValueTypeAbstract(absDecl)) {
						var under = localValueClasses.exists(shortName) ? localValueClasses.get(shortName) : null;
						return {shortName: shortName, fullName: fullName, underlying: under != null ? under : ty};
					}
					var absShort = view.getAbstract(shortName);
					if (absShort != null && KotlinLowerType.isValueTypeAbstract(absShort)) {
						var under2 = localValueClasses.exists(shortName) ? localValueClasses.get(shortName) : null;
						return {shortName: shortName, fullName: absShort.fullName, underlying: under2 != null ? under2 : ty};
					}
				}
				if (localValueClasses.exists(shortName)) {
					return {shortName: shortName, fullName: fullName, underlying: localValueClasses.get(shortName)};
				}
				null;
			case _: null;
		};
	}

	static function isSameValueClass(ty:Null<TType<KotlinTyExt>>, fullName:String, shortName:String):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNamed(fn, sn, _): fn == fullName || sn == shortName;
			case TTyScalar(TSNever) | TTyScalar(TSUnit) | TTyScalar(TSVoid): true;
			case TTyNullable(inner): isSameValueClass(inner, fullName, shortName);
			case _: false;
		};
	}

	static function isThisIdentName(n:String):Bool {
		return n == "this" || n == "`this`";
	}

	static function lookupVarType(varTypes:Map<String, TType<KotlinTyExt>>, n:String):Null<TType<KotlinTyExt>> {
		if (varTypes.exists(n)) return varTypes.get(n);
		if (isThisIdentName(n)) {
			var alt = n == "this" ? "`this`" : "this";
			if (varTypes.exists(alt)) return varTypes.get(alt);
		}
		return null;
	}

	static function isInlinedValueCtorBlock(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		tail:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		info:{shortName:String, fullName:String, underlying:TType<KotlinTyExt>}
	):Bool {
		if (stmts.length == 0 || tail == null) return false;
		var hasRawThisLocal = false;
		for (st in stmts) {
			switch (st) {
				case SLocal(n, ty, _, _, _) if (isThisIdentName(n)):
					if (ty != null && !isSameValueClass(ty, info.fullName, info.shortName)) {
						hasRawThisLocal = true;
					}
				case _:
			}
		}
		if (!hasRawThisLocal) return false;
		return switch (tail.kind) {
			case EIdent(n) if (isThisIdentName(n)): true;
			case _: false;
		};
	}

	static function exprActualType(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		varTypes:Map<String, TType<KotlinTyExt>>,
		staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		callRetTypes:Map<String, TType<KotlinTyExt>>
	):Null<TType<KotlinTyExt>> {
		return switch (expr.kind) {
			case EIdent(n):
				var vt = lookupVarType(varTypes, n);
				vt != null ? vt : expr.ty;
			case EField(recv, fName):
				switch (recv.kind) {
					case EIdent(cls):
						var sft = staticFieldTypes.get(cls + "." + fName);
						sft != null ? sft : expr.ty;
					case _: expr.ty;
				}
			case ECall(TCTStaticMethod(cls, fn), _):
				var dot = cls.lastIndexOf(".");
				var shortCls = dot >= 0 ? cls.substr(dot + 1) : cls;
				var rt = callRetTypes.get(cls + "." + fn);
				if (rt == null && shortCls != cls) rt = callRetTypes.get(shortCls + "." + fn);
				rt != null ? rt : expr.ty;
			case ECall(TCTMethod(recv, fn), _):
				var recvTy = unwrapNullableValueType(exprActualType(recv, varTypes, staticFieldTypes, callRetTypes));
				var rtM:Null<TType<KotlinTyExt>> = switch (recvTy) {
					case TTyNamed(_, shortCls, _): callRetTypes.get(shortCls + "." + fn);
					case _: null;
				};
				rtM != null ? rtM : expr.ty;
			case ECall(TCTFreeFunc(fn, _), _):
				var rt2 = callRetTypes.get(fn);
				rt2 != null ? rt2 : expr.ty;
			case _: expr.ty;
		};
	}

	static function unwrapValueClassExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		varTypes:Map<String, TType<KotlinTyExt>>,
		staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		callRetTypes:Map<String, TType<KotlinTyExt>>,
		view:Null<IrView>,
		localValueClasses:Map<String, TType<KotlinTyExt>>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var ty = exprActualType(expr, varTypes, staticFieldTypes, callRetTypes);
		var info = valueClassInfo(ty, view, localValueClasses);
		if (info == null) {
			return expr;
		}
		return switch (expr.kind) {
			case EField(_, "value"): expr;
			case EBlockExpr(stmts, tail) if (isInlinedValueCtorBlock(stmts, tail, info)): expr;
			case _: CoreAst.mkExpr(EField(expr, "value"), info.underlying, expr.span);
		};
	}

	static function wrapIfValueClassMismatch(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		expectedTy:Null<TType<KotlinTyExt>>,
		varTypes:Map<String, TType<KotlinTyExt>>,
		staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		callRetTypes:Map<String, TType<KotlinTyExt>>,
		view:Null<IrView>,
		localValueClasses:Map<String, TType<KotlinTyExt>>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (expectedTy == null) return expr;
		var targetNonNull = unwrapNullableValueType(expectedTy);
		var info = valueClassInfo(targetNonNull, view, localValueClasses);
		if (info == null) {
			switch [targetNonNull, expr.kind] {
				case [TTyResult(okTy, errTy), ECall(TCTStaticMethod("BoringResult", variant), args)] if (args.length == 1 && (variant == "Ok" || variant == "Err")):
					var innerTarget = variant == "Ok" ? okTy : errTy;
					var wrappedArg = wrapIfValueClassMismatch(args[0], innerTarget, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
					return wrappedArg == args[0] ? expr : CoreAst.mkExpr(ECall(TCTStaticMethod("BoringResult", variant), [wrappedArg]), expr.ty, expr.span);
				case [TTyNamed(nm, _, typeArgs), ECall(TCTStaticMethod("BoringResult", variant), args)] if (args.length == 1 && typeArgs.length == 2 && (nm == "BoringResult" || nm == "std.Result") && (variant == "Ok" || variant == "Err")):
					var innerTarget = variant == "Ok" ? typeArgs[0] : typeArgs[1];
					var wrappedArg = wrapIfValueClassMismatch(args[0], innerTarget, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
					return wrappedArg == args[0] ? expr : CoreAst.mkExpr(ECall(TCTStaticMethod("BoringResult", variant), [wrappedArg]), expr.ty, expr.span);
				case _:
			}
			// If expected type is NOT a value class, unwrap when actual expression IS a value class.
			var actualTy = exprActualType(expr, varTypes, staticFieldTypes, callRetTypes);
			var actualInfo = valueClassInfo(actualTy, view, localValueClasses);
			if (actualInfo != null) {
				var targetIsGenericOrAny = switch (targetNonNull) {
					case TTyParam(_): true;
					case TTyNamed(_, s, _): s == "Any" || s == "Object" || s == "Dynamic";
					case _: false;
				};
				if (!targetIsGenericOrAny) {
					return switch (expr.kind) {
						case EField(_, "value"): expr;
						case EBlockExpr(stmts, tail) if (isInlinedValueCtorBlock(stmts, tail, actualInfo)): expr;
						case _: CoreAst.mkExpr(EField(expr, "value"), actualInfo.underlying, expr.span);
					};
				}
			}
			return expr;
		}
		switch (expr.kind) {
			case ELit(TLNull): return expr;
			case ECall(TCTFreeFunc(fn, _), _) if (fn == info.shortName): return expr;
			case ECall(TCTNew(tn, _), _) if (tn == info.shortName): return expr;
			case EBlockExpr(stmts, tail):
				if (isInlinedValueCtorBlock(stmts, tail, info)) {
					return CoreAst.mkExpr(ECall(TCTFreeFunc(info.shortName, null), [expr]), targetNonNull, expr.span);
				}
				if (tail != null) {
					var blockVars = new Map<String, TType<KotlinTyExt>>();
					for (k in varTypes.keys()) blockVars.set(k, varTypes.get(k));
					for (st in stmts) {
						switch (st) {
							case SLocal(n, ty, _, _, _) if (ty != null): blockVars.set(n, ty);
							case _:
						}
					}
					var nextTail = wrapIfValueClassMismatch(tail, expectedTy, blockVars, staticFieldTypes, callRetTypes, view, localValueClasses);
					if (nextTail != tail) {
						return {kind: EBlockExpr(stmts, nextTail), ty: expr.ty, span: expr.span};
					}
					return expr;
				}
			case EIdent(n):
				var vt = lookupVarType(varTypes, n);
				if (vt != null) {
					if (!isSameValueClass(vt, info.fullName, info.shortName)) {
						return CoreAst.mkExpr(ECall(TCTFreeFunc(info.shortName, null), [expr]), targetNonNull, expr.span);
					}
					return expr;
				}
			case _:
		}
		var actualTy2 = exprActualType(expr, varTypes, staticFieldTypes, callRetTypes);
		if (isSameValueClass(actualTy2, info.fullName, info.shortName)) {
			return expr;
		}
		return CoreAst.mkExpr(ECall(TCTFreeFunc(info.shortName, null), [expr]), targetNonNull, expr.span);
	}

	static function isNumericValueOp(op:TBinOp):Bool {
		return switch (op) {
			case TBAdd | TBSub | TBMul | TBDiv | TBMod | TBLt | TBLtEq | TBGt | TBGtEq: true;
			case _: false;
		};
	}

	static function rewriteValueClassExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		varTypes:Map<String, TType<KotlinTyExt>>,
		staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		callParamTypes:Map<String, Array<TType<KotlinTyExt>>>,
		callRetTypes:Map<String, TType<KotlinTyExt>>,
		view:Null<IrView>,
		localValueClasses:Map<String, TType<KotlinTyExt>>,
		?retTy:Null<TType<KotlinTyExt>>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextKind = switch (expr.kind) {
			case EUnary(op, inner):
				var ri = rewriteValueClassExpr(inner, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
				if (op == TUNeg || op == TUPlus) {
					ri = unwrapValueClassExpr(ri, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
				}
				EUnary(op, ri);
			case EBinary(op, left, right):
				var rl = rewriteValueClassExpr(left, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
				var rr = rewriteValueClassExpr(right, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
				if (isNumericValueOp(op)) {
					rl = unwrapValueClassExpr(rl, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
					rr = unwrapValueClassExpr(rr, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
				}
				EBinary(op, rl, rr);
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTMethod(recv, m): TCTMethod(rewriteValueClassExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses), m);
					case TCTClosure(callee): TCTClosure(rewriteValueClassExpr(callee, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses));
					case _: target;
				};
				var paramTys:Null<Array<TType<KotlinTyExt>>> = switch (target) {
					case TCTStaticMethod(cls, fn):
						var dot = cls.lastIndexOf(".");
						var shortCls = dot >= 0 ? cls.substr(dot + 1) : cls;
						var pt = callParamTypes.get(cls + "." + fn);
						if (pt == null && shortCls != cls) pt = callParamTypes.get(shortCls + "." + fn);
						if (pt == null) pt = callParamTypes.get(shortCls + "_Impl_." + fn);
						pt;
					case TCTMethod(recv, fn):
						var recvTy = unwrapNullableValueType(exprActualType(recv, varTypes, staticFieldTypes, callRetTypes));
						switch (recvTy) {
							case TTyNamed(_, shortCls, _): callParamTypes.get(shortCls + "." + fn);
							case _: null;
						};
					case TCTNew(cls, _):
						var pt = callParamTypes.get(cls + ".new");
						if (pt == null) {
							var dot = cls.lastIndexOf(".");
							if (dot >= 0) pt = callParamTypes.get(cls.substr(dot + 1) + ".new");
						}
						pt;
					case TCTFreeFunc(fn, _):
						var pt = callParamTypes.get(fn);
						if (pt == null) pt = callParamTypes.get(fn + ".new");
						pt;
					case _: null;
				};
				var nextArgs = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				var ai = 0;
				while (ai < args.length) {
					var ra = rewriteValueClassExpr(args[ai], varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
					if (paramTys != null && ai < paramTys.length) {
						ra = coerceUnsignedIntLit(ra, paramTys[ai], varTypes, staticFieldTypes, callRetTypes);
						ra = wrapIfValueClassMismatch(ra, paramTys[ai], varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
					}
					nextArgs.push(ra);
					ai = ai + 1;
				}
				ECall(nextTarget, nextArgs);
			case ERecordLit(typeName, fields):
				var recShort:Null<String> = if (typeName != null) {
					var dot = typeName.lastIndexOf(".");
					dot >= 0 ? typeName.substr(dot + 1) : typeName;
				} else switch (expr.ty) {
					case TTyNamed(_, sn, _): sn;
					case _: null;
				};
				var nextFields = new Array<{name:String, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
				for (f in fields) {
					var rf = rewriteValueClassExpr(f.value, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
					if (recShort != null) {
						var expectedFt = staticFieldTypes.get("__rec__:" + recShort + "." + f.name);
						if (expectedFt == null && typeName != null && typeName != recShort) {
							expectedFt = staticFieldTypes.get("__rec__:" + typeName + "." + f.name);
						}
						if (expectedFt != null) {
							rf = coerceUnsignedIntLit(rf, expectedFt, varTypes, staticFieldTypes, callRetTypes);
							rf = wrapIfValueClassMismatch(rf, expectedFt, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
						}
					}
					nextFields.push({name: f.name, value: rf});
				}
				ERecordLit(typeName, nextFields);
			case EExt(KELabeledCall(recv, name, args)):
				var nextRecv = recv != null ? rewriteValueClassExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses) : null;
				var shortName:String = {
					var dot = name.lastIndexOf(".");
					dot >= 0 ? name.substr(dot + 1) : name;
				};
				var nextArgs = new Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
				for (a in args) {
					var rv = rewriteValueClassExpr(a.value, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
					if (a.label != null && a.label.length > 0 && nextRecv == null) {
						var expectedFt = staticFieldTypes.get("__rec__:" + shortName + "." + a.label);
						if (expectedFt == null && name != shortName) {
							expectedFt = staticFieldTypes.get("__rec__:" + name + "." + a.label);
						}
						if (expectedFt != null) {
							rv = coerceUnsignedIntLit(rv, expectedFt, varTypes, staticFieldTypes, callRetTypes);
							rv = wrapIfValueClassMismatch(rv, expectedFt, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
						}
					}
					nextArgs.push({label: a.label, value: rv});
				}
				EExt(KELabeledCall(nextRecv, name, nextArgs));
			case EField(recv, name):
				EField(rewriteValueClassExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses), name);
			case EIndex(recv, idx):
				EIndex(rewriteValueClassExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses), rewriteValueClassExpr(idx, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses));
			case ECond(c, t, e):
				ECond(rewriteValueClassExpr(c, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses), rewriteValueClassExpr(t, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses), rewriteValueClassExpr(e, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses));
			case EBlockExpr(stmts, tail):
				var blockVars = new Map<String, TType<KotlinTyExt>>();
				for (k in varTypes.keys()) blockVars.set(k, varTypes.get(k));
				var nextStmts = [for (st in stmts) rewriteValueClassStmt(st, retTy, blockVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)];
				var nextTail = tail != null ? rewriteValueClassExpr(tail, blockVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses, retTy) : null;
				EBlockExpr(nextStmts, nextTail);
			case EExt(KEWhenExpr(subject, branches, elseExpr)):
				var nextSubj = subject != null ? rewriteValueClassExpr(subject, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses) : null;
				var nextBranches = [for (b in branches) {
					cond: b.cond,
					value: rewriteValueClassExpr(b.value, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)
				}];
				var nextElse = elseExpr != null ? rewriteValueClassExpr(elseExpr, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses) : null;
				EExt(KEWhenExpr(nextSubj, nextBranches, nextElse));
			case _:
				expr.kind;
		};
		return {kind: nextKind, ty: expr.ty, span: expr.span};
	}

	static function extractNominalTargetName(ty:TType<KotlinTyExt>):Null<String> {
		var base = unwrapNullableValueType(ty);
		return switch (base) {
			case TTyNamed(_, shortName, args) if (args.length == 0
				&& shortName.length > 0
				&& !StringTools.startsWith(shortName, "AnonStruct_")
				&& shortName != "String"
				&& shortName != "Any"
				&& shortName != "Object"
				&& shortName != "Dynamic"
				&& shortName != "Int"
				&& shortName != "Long"
				&& shortName != "Float"
				&& shortName != "Double"
				&& shortName != "Boolean"
				&& shortName != "Byte"
				&& shortName != "Short"
				&& shortName != "Char"
				&& shortName != "Unit"
				&& shortName != "Void"
			): shortName;
			case _: null;
		};
	}

	static function rewriteAnonStructToTarget(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetName:String
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.kind) {
			case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
				if (targetName == "EnumRecord") {
					var pairTy:TType<KotlinTyExt> = TTyArray(TTyNamed("", "Any", []), false);
					var entries = [for (f in rfields) CoreAst.mkExpr(
						EArrayLit([
							CoreAst.mkExpr(ELit(TLString(f.name)), TTyScalar(TSString), expr.span),
							f.value
						]),
						pairTy,
						expr.span
					)];
					CoreAst.mkExpr(
						ECall(TCTStaticMethod("EnumRecord", "fromEntries"), [
							CoreAst.mkExpr(EArrayLit(entries), TTyArray(pairTy, false), expr.span)
						]),
						expr.ty,
						expr.span
					);
				} else {
					CoreAst.mkExpr(ERecordLit(targetName, rfields), expr.ty, expr.span);
				}
			case ECond(c, t, e):
				var nt = rewriteAnonStructToTarget(t, targetName);
				var ne = rewriteAnonStructToTarget(e, targetName);
				(nt != t || ne != e) ? CoreAst.mkExpr(ECond(c, nt, ne), expr.ty, expr.span) : expr;
			case _:
				expr;
		};
	}

	static function rewriteAnonStructForTargetType(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetTy:TType<KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var base = unwrapNullableValueType(targetTy);
		switch (base) {
			case TTyNamed(_, sn, args) if ((sn == "BoringResult" || sn == "Result") && args.length == 2):
				switch (expr.kind) {
					case ECall(target, callArgs) if (callArgs.length == 1):
						var ctorKind:Null<String> = switch (target) {
							case TCTStaticMethod(tn, m) if ((tn == "BoringResult" || tn == "Result") && (m == "Ok" || m == "Err")): m;
							case TCTFreeFunc(fn, _) if (fn == "BoringResult.Ok" || fn == "Ok"): "Ok";
							case TCTFreeFunc(fn, _) if (fn == "BoringResult.Err" || fn == "Err"): "Err";
							case _: null;
						};
						var branchTy = ctorKind == "Ok" ? args[0] : (ctorKind == "Err" ? args[1] : null);
						var branchTarget = branchTy != null ? extractNominalTargetName(branchTy) : null;
						if (branchTarget != null) {
							var nextArg = rewriteAnonStructToTarget(callArgs[0], branchTarget);
							if (nextArg != callArgs[0]) {
								return CoreAst.mkExpr(ECall(target, [nextArg]), expr.ty, expr.span);
							}
						}
					case _:
				}
				return expr;
			case _:
				var targetName = extractNominalTargetName(base);
				return targetName != null ? rewriteAnonStructToTarget(expr, targetName) : expr;
		}
	}

	static function coerceUnsignedIntLit(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		targetTy:TType<KotlinTyExt>,
		?varTypes:Map<String, TType<KotlinTyExt>>,
		?staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		?callRetTypes:Map<String, TType<KotlinTyExt>>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var base = unwrapNullableValueType(targetTy);
		var conv:Null<String> = switch (base) {
			case TTyScalar(TSUInt8): "toUByte";
			case TTyScalar(TSUInt16): "toUShort";
			case TTyScalar(TSUInt32): "toUInt";
			case _: null;
		};
		if (conv == null) return expr;
		var actualTy = (varTypes != null && staticFieldTypes != null && callRetTypes != null)
			? exprActualType(expr, varTypes, staticFieldTypes, callRetTypes)
			: expr.ty;
		if (actualTy == null) actualTy = expr.ty;
		var srcTyStr = actualTy != null ? brbr.targets.kotlin.ast.KotlinPrinterType.printType(unwrapNullableValueType(actualTy)) : "";
		if (srcTyStr == "UByte" || srcTyStr == "UShort" || srcTyStr == "UInt") return expr;
		return switch (expr.kind) {
			case ELit(TLInt(_, _, _)):
				CoreAst.mkExpr(ECall(TCTMethod(expr, conv), []), targetTy, expr.span);
			case _:
				if (srcTyStr == "Byte" || srcTyStr == "Short" || srcTyStr == "Int") {
					CoreAst.mkExpr(ECall(TCTMethod(expr, conv), []), targetTy, expr.span);
				} else {
					expr;
				}
		};
	}

	static function copyVarTypes(src:Map<String, TType<KotlinTyExt>>):Map<String, TType<KotlinTyExt>> {
		var dst = new Map<String, TType<KotlinTyExt>>();
		for (k in src.keys()) {
			dst.set(k, src.get(k));
		}
		return dst;
	}

	static function rewriteValueClassStmt(
		stmt:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		retTy:Null<TType<KotlinTyExt>>,
		varTypes:Map<String, TType<KotlinTyExt>>,
		staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		callParamTypes:Map<String, Array<TType<KotlinTyExt>>>,
		callRetTypes:Map<String, TType<KotlinTyExt>>,
		view:Null<IrView>,
		localValueClasses:Map<String, TType<KotlinTyExt>>
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (stmt) {
			case SReturn(val, sp):
				if (val == null) stmt else {
					var rv = rewriteValueClassExpr(val, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses, retTy);
					if (retTy != null) {
						rv = rewriteAnonStructForTargetType(rv, retTy);
						rv = coerceUnsignedIntLit(rv, retTy);
						rv = wrapIfValueClassMismatch(rv, retTy, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
					}
					SReturn(rv, sp);
				}
			case SLocal(name, ty, mut, init, sp):
				var effTy = switch (ty) {
					case TTyNamed(optPkg, "Option", []) if (BirMeta.isPerceusRetTemp(name)):
						var fromRet:Null<TType<KotlinTyExt>> = switch (retTy) {
							case TTyNamed(_, "Option", args) if (args.length > 0): retTy;
							case _: null;
						};
						if (fromRet != null) fromRet
						else if (init != null) switch (init.ty) {
							case TTyNamed(_, "Option", args) if (args.length > 0): init.ty;
							case _: switch (init.kind) {
								case ECall(TCTStaticMethod("Option", "Some") | TCTFreeFunc("Option.Some", _), [arg]) if (arg.ty != null):
									TTyNamed(optPkg, "Option", [arg.ty]);
								case _: ty;
							}
						} else ty;
					case _: ty;
				};
				var nextInit = if (init == null) null else {
					var ri = rewriteValueClassExpr(init, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
					if (effTy != null) {
						var targetName = extractNominalTargetName(effTy);
						if (targetName != null) ri = rewriteAnonStructToTarget(ri, targetName);
						ri = coerceUnsignedIntLit(ri, effTy);
						ri = wrapIfValueClassMismatch(ri, effTy, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
					}
					ri;
				};
				if (effTy != null) varTypes.set(name, effTy);
				SLocal(name, effTy, mut, nextInit, sp);
			case SAssign(lhs, op, rhs, sp):
				var rl = rewriteValueClassExpr(lhs, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
				var rr = rewriteValueClassExpr(rhs, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
				var lhsTy = exprActualType(rl, varTypes, staticFieldTypes, callRetTypes);
				if (lhsTy != null) {
					if (op == null) {
						var targetName = extractNominalTargetName(lhsTy);
						if (targetName != null) rr = rewriteAnonStructToTarget(rr, targetName);
						rr = coerceUnsignedIntLit(rr, lhsTy);
					}
					rr = wrapIfValueClassMismatch(rr, lhsTy, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
				}
				SAssign(rl, op, rr, sp);
			case SExpr(e, sp):
				SExpr(rewriteValueClassExpr(e, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses, retTy), sp);
			case SBlock(stmts, sp):
				var bVars = copyVarTypes(varTypes);
				SBlock([for (st in stmts) rewriteValueClassStmt(st, retTy, bVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)], sp);
			case SIf(cond, tBody, eBody, sp):
				var nextCond = rewriteValueClassExpr(cond, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
				var tVars = copyVarTypes(narrowNullCheckVars(nextCond, varTypes, true));
				var eVars = eBody != null ? copyVarTypes(narrowNullCheckVars(nextCond, varTypes, false)) : null;
				SIf(
					nextCond,
					[for (st in tBody) rewriteValueClassStmt(st, retTy, tVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
					eBody != null ? [for (st in eBody) rewriteValueClassStmt(st, retTy, eVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)] : null,
					sp
				);
			case SWhile(cond, body, sp):
				var wVars = copyVarTypes(varTypes);
				SWhile(
					rewriteValueClassExpr(cond, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses),
					[for (st in body) rewriteValueClassStmt(st, retTy, wVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
					sp
				);
			case SDoWhile(body, cond, sp):
				var dwVars = copyVarTypes(varTypes);
				SDoWhile(
					[for (st in body) rewriteValueClassStmt(st, retTy, dwVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
					rewriteValueClassExpr(cond, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses),
					sp
				);
			case STryCatch(tryBody, catchName, catchTy, catchBody, finallyBody, sp):
				var tVars = copyVarTypes(varTypes);
				var nextTry = [for (st in tryBody) rewriteValueClassStmt(st, retTy, tVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)];
				var cVars = copyVarTypes(varTypes);
				if (catchName != null && catchTy != null) cVars.set(catchName, catchTy);
				var nextCatch = [for (st in catchBody) rewriteValueClassStmt(st, retTy, cVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)];
				var nextFinally = if (finallyBody != null) {
					var fVars = copyVarTypes(varTypes);
					[for (st in finallyBody) rewriteValueClassStmt(st, retTy, fVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)];
				} else null;
				STryCatch(nextTry, catchName, catchTy, nextCatch, nextFinally, sp);
			case SThrow(val, sp):
				SThrow(rewriteValueClassExpr(val, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses), sp);
			case SForIter(n, it, body, sp):
				var fiVars = copyVarTypes(varTypes);
				SForIter(
					n,
					rewriteValueClassExpr(it, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses),
					[for (st in body) rewriteValueClassStmt(st, retTy, fiVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
					sp
				);
			case SForRange(n, st, en, inc, body, sp):
				var frVars = copyVarTypes(varTypes);
				SForRange(
					n,
					rewriteValueClassExpr(st, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses),
					rewriteValueClassExpr(en, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses),
					inc,
					[for (b in body) rewriteValueClassStmt(b, retTy, frVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
					sp
				);
			case SSwitch(subject, arms, defaultArm, sp):
				var nextSubj = rewriteValueClassExpr(subject, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
				var nextArms = [for (arm in arms) {
					var aVars = copyVarTypes(varTypes);
					{
						pattern: arm.pattern,
						guard: arm.guard != null ? rewriteValueClassExpr(arm.guard, aVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses) : null,
						body: [for (st in arm.body) rewriteValueClassStmt(st, retTy, aVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)]
					};
				}];
				var nextDef = if (defaultArm != null) {
					var dVars = copyVarTypes(varTypes);
					[for (st in defaultArm) rewriteValueClassStmt(st, retTy, dVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)];
				} else null;
				SSwitch(nextSubj, nextArms, nextDef, sp);
			case SExt(KSSmartCastGuard(ln, tgt, body)):
				var gVars = copyVarTypes(varTypes);
				SExt(KSSmartCastGuard(ln, tgt, [for (st in body) rewriteValueClassStmt(st, retTy, gVars, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)]));
			case _:
				stmt;
		};
	}

	static function rewriteValueClassFunc(
		fn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		callParamTypes:Map<String, Array<TType<KotlinTyExt>>>,
		callRetTypes:Map<String, TType<KotlinTyExt>>,
		view:Null<IrView>,
		localValueClasses:Map<String, TType<KotlinTyExt>>
	):TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (fn.body == null) return fn;
		var varTypes = new Map<String, TType<KotlinTyExt>>();
		for (p in fn.params) {
			varTypes.set(p.name, p.ty);
		}
		var targetRetTy = fn.retType;
		var nextBody = [for (st in fn.body) rewriteValueClassStmt(st, targetRetTy, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)];
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: nextBody,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function rewriteValueClassField(
		f:TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		callParamTypes:Map<String, Array<TType<KotlinTyExt>>>,
		callRetTypes:Map<String, TType<KotlinTyExt>>,
		view:Null<IrView>,
		localValueClasses:Map<String, TType<KotlinTyExt>>
	):TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (f.init == null) return f;
		var varTypes = new Map<String, TType<KotlinTyExt>>();
		var ri = rewriteValueClassExpr(f.init, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses);
		ri = wrapIfValueClassMismatch(ri, f.ty, varTypes, staticFieldTypes, callRetTypes, view, localValueClasses);
		return {
			name: f.name,
			ty: f.ty,
			visibility: f.visibility,
			mutability: f.mutability,
			isStatic: f.isStatic,
			init: ri,
			span: f.span
		};
	}

	static function registerModuleValueSignatures(
		mod:IrModule,
		ctx:KotlinLowerCtx,
		staticFieldTypes:Map<String, TType<KotlinTyExt>>,
		callParamTypes:Map<String, Array<TType<KotlinTyExt>>>,
		callRetTypes:Map<String, TType<KotlinTyExt>>
	):Void {
		for (decl in mod.decls) {
			switch (decl) {
				case IDClass(cls):
					if (cls.ctor != null) {
						switch (cls.ctor.kind) {
							case IFKMethod(fn):
								callParamTypes.set(cls.name + ".new", [for (p in fn.args) ctx.lowerType(p.ty)]);
							case _:
						}
					}
					for (mf in cls.fields) {
						switch (mf.kind) {
							case IFKVar(_, _):
								staticFieldTypes.set("__rec__:" + cls.name + "." + mf.name, ctx.lowerType(mf.ty));
							case IFKMethod(fn):
								var mKey = cls.name + "." + mf.name;
								callParamTypes.set(mKey, [for (p in fn.args) ctx.lowerType(p.ty)]);
								callRetTypes.set(mKey, ctx.lowerType(fn.retTy));
						}
					}
					for (sf in cls.statics) {
						switch (sf.kind) {
							case IFKVar(_, _):
								staticFieldTypes.set(cls.name + "." + sf.name, ctx.lowerType(sf.ty));
							case IFKMethod(fn):
								var key = cls.name + "." + sf.name;
								callParamTypes.set(key, [for (p in fn.args) ctx.lowerType(p.ty)]);
								callRetTypes.set(key, ctx.lowerType(fn.retTy));
						}
					}
				case _:
			}
		}
	}

	static function wrapValueClassDecls(
		decls:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		mod:IrModule,
		ctx:KotlinLowerCtx
	):Void {
		var view = ctx.view;
		var localValueClasses = new Map<String, TType<KotlinTyExt>>();
		var staticFieldTypes = new Map<String, TType<KotlinTyExt>>();
		var callParamTypes = new Map<String, Array<TType<KotlinTyExt>>>();
		var callRetTypes = new Map<String, TType<KotlinTyExt>>();
		for (d in decls) {
			switch (d) {
				case DExt(KDValueClass(vcName, _, _, vcUnder, _)):
					localValueClasses.set(vcName, vcUnder);
				case DExt(KDObjectDecl(objName, objFields, objMethods)):
					for (f in objFields) staticFieldTypes.set(objName + "." + f.name, f.ty);
					for (m in objMethods) {
						var key = objName + "." + m.name;
						callParamTypes.set(key, [for (p in m.params) p.ty]);
						callRetTypes.set(key, m.retType);
					}
				case DClass(cs):
					if (cs.ctor != null) {
						callParamTypes.set(cs.name + ".new", [for (p in cs.ctor.params) p.ty]);
					}
					for (cf in cs.fields) staticFieldTypes.set("__rec__:" + cs.name + "." + cf.name, cf.ty);
					for (m in cs.methods) {
						var mKey = cs.name + "." + m.name;
						callParamTypes.set(mKey, [for (p in m.params) p.ty]);
						callRetTypes.set(mKey, m.retType);
					}
					for (sf in cs.statics) staticFieldTypes.set(cs.name + "." + sf.name, sf.ty);
					for (sm in cs.staticMethods) {
						var key2 = cs.name + "." + sm.name;
						callParamTypes.set(key2, [for (p in sm.params) p.ty]);
						callRetTypes.set(key2, sm.retType);
					}
				case DEnum(en):
					for (v in en.variants) {
						callParamTypes.set(en.name + "." + v.name, [for (f in v.fields) f.ty]);
					}
				case DExt(KDSealedInterface(siName, _, siMembers)):
					for (md in siMembers) {
						switch (md) {
							case DClass(mc):
								callParamTypes.set(siName + "." + mc.name, [for (f in mc.fields) f.ty]);
							case _:
						}
					}
				case DFunc(fn):
					callParamTypes.set(fn.name, [for (p in fn.params) p.ty]);
					callRetTypes.set(fn.name, fn.retType);
				case _:
			}
		}
		if (view != null) {
			for (imp in mod.imports) {
				var impMod = view.getModule(imp);
				if (impMod != null) {
					registerModuleValueSignatures(impMod, ctx, staticFieldTypes, callParamTypes, callRetTypes);
				}
			}
			for (entry in view.allDeclsInOrder()) {
				var cls = view.getClass(entry.fullName);
				if (cls != null) {
					if (cls.ctor != null && !callParamTypes.exists(cls.name + ".new")) {
						switch (cls.ctor.kind) {
							case IFKMethod(fn):
								callParamTypes.set(cls.name + ".new", [for (p in fn.args) ctx.lowerType(p.ty)]);
							case _:
						}
					}
					for (cf in cls.fields) {
						switch (cf.kind) {
							case IFKVar(_, _):
								var recKey = "__rec__:" + cls.name + "." + cf.name;
								if (!staticFieldTypes.exists(recKey)) {
									staticFieldTypes.set(recKey, ctx.lowerType(cf.ty));
								}
							case _:
						}
					}
					for (mf in cls.fields) {
						switch (mf.kind) {
							case IFKMethod(fn):
								var mKey = cls.name + "." + mf.name;
								if (!callParamTypes.exists(mKey)) {
									callParamTypes.set(mKey, [for (p in fn.args) ctx.lowerType(p.ty)]);
									callRetTypes.set(mKey, ctx.lowerType(fn.retTy));
								}
							case _:
						}
					}
					for (sf in cls.statics) {
						switch (sf.kind) {
							case IFKVar(_, _):
								if (!staticFieldTypes.exists(cls.name + "." + sf.name)) {
									staticFieldTypes.set(cls.name + "." + sf.name, ctx.lowerType(sf.ty));
								}
							case IFKMethod(fn):
								var key = cls.name + "." + sf.name;
								if (!callParamTypes.exists(key)) {
									callParamTypes.set(key, [for (p in fn.args) ctx.lowerType(p.ty)]);
									callRetTypes.set(key, ctx.lowerType(fn.retTy));
								}
						}
					}
				}
			}
		}
		var i = 0;
		while (i < decls.length) {
			decls[i] = switch (decls[i]) {
				case DExt(KDValueClass(vcName, vcTp, vcField, vcUnder, compMethods)):
					DExt(KDValueClass(vcName, vcTp, vcField, vcUnder, [for (m in compMethods) rewriteValueClassFunc(m, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)]));
				case DExt(KDObjectDecl(objName, objFields, objMethods)):
					DExt(KDObjectDecl(
						objName,
						[for (f in objFields) rewriteValueClassField(f, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
						[for (m in objMethods) rewriteValueClassFunc(m, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)]
					));
				case DClass(cs):
					DClass({
						fullName: cs.fullName,
						name: cs.name,
						visibility: cs.visibility,
						isValueType: cs.isValueType,
						isDataClass: cs.isDataClass,
						isFinal: cs.isFinal,
						typeParams: cs.typeParams,
						superType: cs.superType,
						interfaces: cs.interfaces,
						ctor: cs.ctor != null ? rewriteValueClassFunc(cs.ctor, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses) : null,
						fields: [for (f in cs.fields) rewriteValueClassField(f, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
						methods: [for (m in cs.methods) rewriteValueClassFunc(m, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
						statics: [for (f in cs.statics) rewriteValueClassField(f, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
						staticMethods: [for (m in cs.staticMethods) rewriteValueClassFunc(m, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses)],
						span: cs.span
					});
				case DFunc(fn):
					DFunc(rewriteValueClassFunc(fn, staticFieldTypes, callParamTypes, callRetTypes, view, localValueClasses));
				case other:
					other;
			};
			i = i + 1;
		}
	}

	static function cacheLvalueOnce(
		lv:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		pre:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		span:IrSpan
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (lv.kind) {
			case EExt(KENotNull(inner)):
				var cachedInner = cacheLvalueOnce(inner, pre, span);
				CoreAst.mkExpr(EExt(KENotNull(cachedInner)), lv.ty, span);
			case EExt(KEArrayGet(recv, idx)):
				var effRecv = recv;
				var effIdx = idx;
				switch (recv.kind) {
					case EIdent(_) | ELit(_):
					case _:
						var bn = KotlinLowerExpr.freshTmp("_lv_b");
						pre.push(SLocal(bn, recv.ty, TMFinal, recv, span));
						effRecv = CoreAst.mkExpr(EIdent(bn), recv.ty, span);
				}
				switch (idx.kind) {
					case EIdent(_) | ELit(_):
					case _:
						var ixn = KotlinLowerExpr.freshTmp("_lv_i");
						pre.push(SLocal(ixn, idx.ty, TMFinal, idx, span));
						effIdx = CoreAst.mkExpr(EIdent(ixn), idx.ty, span);
				}
				CoreAst.mkExpr(EExt(KEArrayGet(effRecv, effIdx)), lv.ty, span);
			case EIndex(base, idx):
				var effBase = base;
				var effIdx = idx;
				switch (base.kind) {
					case EIdent(_) | ELit(_):
					case _:
						var bn = KotlinLowerExpr.freshTmp("_lv_b");
						pre.push(SLocal(bn, base.ty, TMFinal, base, span));
						effBase = CoreAst.mkExpr(EIdent(bn), base.ty, span);
				}
				switch (idx.kind) {
					case EIdent(_) | ELit(_):
					case _:
						var ixn = KotlinLowerExpr.freshTmp("_lv_i");
						pre.push(SLocal(ixn, idx.ty, TMFinal, idx, span));
						effIdx = CoreAst.mkExpr(EIdent(ixn), idx.ty, span);
				}
				CoreAst.mkExpr(EIndex(effBase, effIdx), lv.ty, span);
			case EField(base, fName):
				var effBase = base;
				switch (base.kind) {
					case EIdent(_) | ELit(_):
					case _:
						var bn = KotlinLowerExpr.freshTmp("_lv_b");
						pre.push(SLocal(bn, base.ty, TMFinal, base, span));
						effBase = CoreAst.mkExpr(EIdent(bn), base.ty, span);
				}
				CoreAst.mkExpr(EField(effBase, fName), lv.ty, span);
			case _:
				lv;
		};
	}
}

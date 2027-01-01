package brbr.targets.rust.lower;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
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
import brbr.targets.rust.passes.RustConstPromotePass;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt.RustAttr;
import brbr.targets.rust.ast.RustExt.RustDeclExt;
import brbr.targets.rust.ast.RustExt.RustExprExt;
import brbr.targets.rust.ast.RustExt.RustStaticMode;
import brbr.targets.rust.ast.RustExt.RustStmtExt;
import brbr.targets.rust.ast.RustExt.RustTyExt;

/**
 * Decoupled callback bundle for lowering BIR declarations into Rust Target AST
 * nodes without introducing circular dependencies on type/expr/stmt lowerers.
 */
typedef RustLowerDeclCtx = {
	lowerType:IrType->TType<RustTyExt>,
	?lowerParamType:Null<IrType->TType<RustTyExt>>,
	lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
	lowerStmts:IrExpr->Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
	ownership:SymbolOwnershipTable,
	isRecursiveEnumField:Null<String->IrType->Bool>,
	staticMode:Null<RustStaticMode>,
	getInterfaceMethodNames:Null<String->Array<String>>,
	?isMutatingTraitMethod:Null<String->String->Bool>,
	?isOrdType:Null<IrType->Bool>,
	?isHashWithFloatBits:Null<IrType->Bool>,
	?resolveHashFieldTy:Null<IrType->TType<RustTyExt>>,
	?getSuperMethods:Null<String->Array<IrField>>,
	?getSuperFields:Null<String->Array<IrField>>,
	?isHandleClassType:Null<IrType->Bool>,
	?canonicalStructTypedefs:Null<Map<String, String>>,
	?activeBeepFloatRoleMode:Null<Bool>
}

/**
 * Lowers BIR module declarations into the two-layer Rust Target AST
 * (`TDecl` / `TFile`). Performs zero string emission.
 */
class RustLowerDecl {
	public static function lowerModule(
		mod:IrModule,
		outputPath:String,
		isTest:Bool,
		ctx:RustLowerDeclCtx
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < mod.decls.length) {
			var lowered = lowerTypeDecl(mod.decls[i], ctx);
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
			for (st in sortedTables) {
				decls.push(lowerDataTable(st.table));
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

	static function lowerDataTable(dt:bir.IrModule.IrDataTable):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var constName = RustImports.toScreamingSnakeCase(dt.name);
		var vis:TVisibility = dt.isExported == false ? TVPrivate : TVPublic;
		var elems:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var elemTy:TType<RustTyExt> = switch (dt.kind) {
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
						elems.push(CoreAst.mkExpr(EQualifiedIdent("f64", "NAN"), f64Ty, null));
					} else if (fv == "Infinity" || fv == "+Infinity") {
						elems.push(CoreAst.mkExpr(EQualifiedIdent("f64", "INFINITY"), f64Ty, null));
					} else if (fv == "-Infinity") {
						elems.push(CoreAst.mkExpr(EQualifiedIdent("f64", "NEG_INFINITY"), f64Ty, null));
					} else {
						elems.push(CoreAst.mkExpr(ELit(TLFloat(fv, 64)), f64Ty, null));
					}
				}
				f64Ty;
			case DKStrings:
				var strRefTy = TTyNamed("&'static str", "&'static str", []);
				for (sv in dt.stringValues) {
					elems.push(CoreAst.mkExpr(ELit(TLString(sv)), strRefTy, null));
				}
				strRefTy;
		};
		var sliceTy:TType<RustTyExt> = TTyExt(RTSlice(false, elemTy));
		var initExpr = CoreAst.mkExpr(EExt(RESliceLit(elems)), sliceTy, null);
		return DConst({
			name: constName,
			ty: sliceTy,
			visibility: vis,
			mutability: TMConst,
			isStatic: true,
			init: initExpr,
			span: null
		});
	}

	public static function lowerModuleWithPlan(
		mod:IrModule,
		plan:EmitPlan,
		ctx:RustLowerDeclCtx
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var route = EmitPlanBuilder.routeFor(plan, mod.name);
		var outPath = route != null ? route.outputRelPath : mod.name + ".rs";
		var isTest = route != null ? route.isTest : false;
		return lowerModule(mod, outPath, isTest, ctx);
	}

	public static function lowerTypeDecl(
		decl:IrTypeDecl,
		ctx:RustLowerDeclCtx
	):Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (decl) {
			case IDClass(cls):
				lowerClass(cls, ctx);
			case IDInterface(iface):
				lowerInterface(iface, ctx);
			case IDEnum(en):
				lowerEnum(en, ctx);
			case IDTypedef(def):
				lowerTypedef(def, ctx);
			case IDAbstract(abs):
				lowerAbstract(abs, ctx);
		};
	}

	public static function lowerClass(
		cls:IrClassDecl,
		ctx:RustLowerDeclCtx
	):Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		if (hasMeta(cls.meta, ":test")) {
			return [lowerTestSuite(cls, ctx)];
		}
		if (cls.classKind == CKTopLevel || isTopLevelStaticNamespace(cls)) {
			return lowerTopLevelClass(cls, ctx);
		}

		var out:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var isValueType = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE);
		var isDataClass = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS);
		var isFinal = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.FINAL);
		var vis = declVisibility(cls.metaFlags);
		var typeParams = lowerTypeParams(cls.typeParams, ctx);
		var enclosingTpNames = collectTypeParamNames(cls.typeParams);

		var ifaceMethodNames = collectInterfaceMethodNames(cls.interfaces, ctx);

		var fields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var varFields:Array<{field:IrField, origIdx:Int}> = [];
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(_, _):
						if (!isPureComputedProperty(cls, f)) {
							varFields.push({field: f, origIdx: fi});
						}
					case IFKMethod(func):
						if (ifaceMethodNames.indexOf(f.name) < 0) {
							var mTps = collectFuncTypeParams(func, enclosingTpNames, ctx);
							var fn = lowerFunc(f.name, func, fieldVisibility(f), false, f.isOverride, mTps, ctx, f.meta);
							methods.push(fn);
						}
				}
			}
			fi = fi + 1;
		}
		varFields.sort(function(a, b) {
			if (a.field.declOrder != b.field.declOrder) {
				return a.field.declOrder < b.field.declOrder ? -1 : 1;
			}
			return a.origIdx - b.origIdx;
		});
		if (cls.superClass != null && ctx.getSuperFields != null) {
			for (sf in ctx.getSuperFields(cls.fullName)) {
				fields.push(lowerField(sf, false, ctx));
			}
		}
		for (vf in varFields) {
			fields.push(lowerField(vf.field, false, ctx));
		}
		var isHostClass = hasMeta(cls.meta, "host") || hasMeta(cls.meta, ":host");
		var hasWritesCap = (cls.capFlags & bir.IrTypes.CapFlags.CAP_WRITES) != 0;
		var hasMutMeta = hasMeta(cls.meta, "mutable") || hasMeta(cls.meta, ":mutable") || hasMeta(cls.meta, "mut") || hasMeta(cls.meta, ":mut");
		var hasMutableVar = false;
		for (vf in varFields) {
			var fvConst = vf.field.isFinal || switch (vf.field.kind) {
				case IFKVar(isF, isC): isF || isC;
				case IFKMethod(_): true;
			};
			if (!fvConst) {
				hasMutableVar = true;
				break;
			}
		}
		var needsBorrowLock = !isValueType
			&& !isDataClass
			&& !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)
			&& ((isHostClass && (hasWritesCap || hasMutMeta || hasMutableVar))
				|| ((ctx.activeBeepFloatRoleMode == true) && (hasWritesCap || hasMutMeta)));
		if (needsBorrowLock) {
			fields.push({
				name: "borrow_lock",
				ty: TTyNamed("crate.boring_rt.BorrowLock", "crate::boring_rt::BorrowLock", []),
				visibility: TVPublic,
				mutability: TMFinal,
				isStatic: false,
				init: null,
				span: cls.span
			});
		}
		if (cls.superClass != null && ctx.getSuperMethods != null) {
			for (sm in ctx.getSuperMethods(cls.fullName)) {
				if (ifaceMethodNames.indexOf(sm.name) < 0) {
					switch (sm.kind) {
						case IFKMethod(func):
							var mTps = collectFuncTypeParams(func, enclosingTpNames, ctx);
							var fn = lowerFunc(sm.name, func, fieldVisibility(sm), false, false, mTps, ctx, sm.meta);
							methods.push(fn);
						case IFKVar(_, _):
					}
				}
			}
		}

		var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var topLevelMethods:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var staticVars:Array<IrField> = [];
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(_, _):
						staticVars.push(sf);
					case IFKMethod(func):
						if (hasMeta(sf.meta, ":topLevel") || hasMeta(sf.meta, ":free")) {
							var fnTps = collectFuncTypeParams(func, [], ctx);
							topLevelMethods.push(DFunc(lowerFunc(sf.name, func, fieldVisibility(sf), true, sf.isOverride, fnTps, ctx, sf.meta)));
						} else {
							var sTps = collectFuncTypeParams(func, enclosingTpNames, ctx);
							staticMethods.push(lowerFunc(sf.name, func, fieldVisibility(sf), true, sf.isOverride, sTps, ctx, sf.meta));
						}
				}
			}
			si = si + 1;
		}

		var ctor:Null<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = null;
		if (cls.ctor != null && !cls.ctor.isExtern) {
			switch (cls.ctor.kind) {
				case IFKMethod(func):
					ctor = lowerCtor(cls, func, fieldVisibility(cls.ctor), enclosingTpNames, ctx, cls.ctor.meta);
				case IFKVar(_, _):
			}
		}

		var interfaces:Array<TType<RustTyExt>> = [];
		var ii = 0;
		while (ii < cls.interfaces.length) {
			interfaces.push(ctx.lowerType(cls.interfaces[ii]));
			ii = ii + 1;
		}

		var assocConsts:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (sv in staticVars) {
			var svConst = sv.isFinal || switch (sv.kind) {
				case IFKVar(isFinal, isConst): isFinal || isConst;
				case IFKMethod(_): false;
			};
			if (svConst && sv.init != null) {
				var svInit = ctx.lowerExpr(sv.init);
				var svTy = ctx.lowerType(sv.ty);
				switch (svInit.kind) {
					case ELit(TLInt(_, _, _)) | ELit(TLFloat(_, _)) | ELit(TLBool(_)):
						assocConsts.push({
							name: sv.name,
							ty: svTy,
							visibility: TVPublic,
							mutability: TMConst,
							isStatic: true,
							init: svInit,
							span: sv.span
						});
					case ELit(TLString(_)):
						assocConsts.push({
							name: sv.name,
							ty: TTyNamed("&'static str", "&'static str", []),
							visibility: TVPublic,
							mutability: TMConst,
							isStatic: true,
							init: svInit,
							span: sv.span
						});
					case _:
						var printed = brbr.targets.rust.ast.RustPrinterExpr.printRootExpr(brbr.targets.rust.ast.RustPrintContext.create(), svInit);
						if (StringTools.startsWith(printed, "\"") && StringTools.endsWith(printed, "\".to_string()")) {
							assocConsts.push({
								name: sv.name,
								ty: TTyNamed("&'static str", "&'static str", []),
								visibility: TVPublic,
								mutability: TMConst,
								isStatic: true,
								init: svInit,
								span: sv.span
							});
						}
				}
			}
		}

		var structDecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
			fullName: cls.fullName,
			name: cls.name,
			visibility: vis,
			isValueType: isValueType,
			isDataClass: isDataClass,
			isFinal: isFinal,
			typeParams: typeParams,
			superType: cls.superClass != null ? ctx.lowerType(cls.superClass) : null,
			interfaces: interfaces,
			ctor: ctor,
			fields: fields,
			methods: methods,
			statics: assocConsts,
			staticMethods: staticMethods,
			span: cls.span
		};

		// Add Clone bound to class type params when an instance method returns `self.<field>`
		// by value (e.g. `Box<T>.get(&self) -> T`).
		for (tp in typeParams) {
			var hasClone = false;
			for (b in tp.bounds) {
				switch (b) {
					case TTyNamed(_, "Clone", _): hasClone = true;
					case _:
				}
			}
			if (!hasClone && methodsReturnTypeParamField(methods, tp.name)) {
				tp.bounds.push(TTyNamed("Clone", "Clone", []));
				rewriteMethodsCloneTypeParamReturn(methods, tp.name);
			}
		}

		var allFieldsOrd = !needsBorrowLock && (fields.length == 0 || (fields.length > 0 && ctx.isOrdType != null));
		if (allFieldsOrd && fields.length > 0) {
			if (cls.superClass != null && ctx.getSuperFields != null) {
				var sFieldsOrd = ctx.getSuperFields(cls.fullName);
				for (sf in sFieldsOrd) {
					if (!sf.isExtern) {
						switch (sf.kind) {
							case IFKVar(_, _):
								if (!ctx.isOrdType(sf.ty)) {
									allFieldsOrd = false;
								}
							case IFKMethod(_):
						}
					}
				}
			} else if (cls.superClass != null) {
				allFieldsOrd = false;
			}
			var oi = 0;
			while (oi < cls.fields.length) {
				var of = cls.fields[oi];
				if (!of.isExtern) {
					switch (of.kind) {
						case IFKVar(_, _):
							if (!isPureComputedProperty(cls, of) && !ctx.isOrdType(of.ty)) {
								allFieldsOrd = false;
							}
						case IFKMethod(_):
					}
				}
				oi = oi + 1;
			}
		}

		var allFieldsHashWithFloatBits = !allFieldsOrd && fields.length > 0 && ctx.isHashWithFloatBits != null;
		if (allFieldsHashWithFloatBits) {
			var hi = 0;
			while (hi < cls.fields.length) {
				var hf = cls.fields[hi];
				if (!hf.isExtern) {
					switch (hf.kind) {
						case IFKVar(_, _):
							if (!isPureComputedProperty(cls, hf) && !ctx.isHashWithFloatBits(hf.ty)) {
								allFieldsHashWithFloatBits = false;
							}
						case IFKMethod(_):
					}
				}
				hi = hi + 1;
			}
		}

		var allFieldsDebug = true;
		for (f in fields) {
			if (containsDynType(f.ty)) {
				allFieldsDebug = false;
				break;
			}
		}
		var derives:Array<String> = allFieldsDebug ? ["Clone", "Debug"] : ["Clone"];
		if (isValueType || isDataClass || allFieldsOrd || allFieldsHashWithFloatBits) {
			derives.push("PartialEq");
		}
		if (allFieldsOrd) {
			derives.push("Eq");
			derives.push("PartialOrd");
			derives.push("Ord");
			derives.push("Hash");
		}
		out.push(DExt(RDAttr(RADerive(derives), DClass(structDecl))));
		for (tlm in topLevelMethods) {
			out.push(tlm);
		}
		if (allFieldsHashWithFloatBits) {
			var hashFields:Array<{name:String, ty:TType<RustTyExt>}> = [];
			for (cf in cls.fields) {
				if (!cf.isExtern) {
					switch (cf.kind) {
						case IFKVar(_, _):
							if (!isPureComputedProperty(cls, cf)) {
								var hTy = ctx.resolveHashFieldTy != null ? ctx.resolveHashFieldTy(cf.ty) : ctx.lowerType(cf.ty);
								hashFields.push({name: RustImports.toSnakeCase(cf.name), ty: hTy});
							}
						case IFKMethod(_):
					}
				}
			}
			out.push(DExt(RDManualEqHash(cls.name, typeParams, hashFields)));
		}

		// Emit impl Trait for Struct blocks for implemented interfaces.
		var ti = 0;
		while (ti < cls.interfaces.length) {
			var ifaceTy = cls.interfaces[ti];
			var ifaceFull = "";
			var ifaceArgs:Array<IrType> = [];
			switch (ifaceTy) {
				case TInterface(fullName, args):
					ifaceFull = fullName;
					ifaceArgs = args;
				case TClass(fullName, args):
					ifaceFull = fullName;
					ifaceArgs = args;
				case _:
			}
			var ifaceShort = ifaceFull.length > 0 ? RustLowerType.shortNameOf(ifaceFull) : "";
			if (ifaceShort.length > 0 && ifaceArgs.length > 0) {
				var argStrs:Array<String> = [];
				for (a in ifaceArgs) {
					argStrs.push(brbr.targets.rust.ast.RustPrinterType.printType(ctx.lowerType(a)));
				}
				ifaceShort = ifaceShort + "<" + argStrs.join(", ") + ">";
			}
			var thisIfaceMethods:Array<String> = (ctx.getInterfaceMethodNames != null && ifaceFull.length > 0)
				? ctx.getInterfaceMethodNames(ifaceFull)
				: [];
			if (ifaceShort.length > 0) {
				var traitMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var tfi = 0;
				while (tfi < cls.fields.length) {
					var cf = cls.fields[tfi];
					if (!cf.isExtern && (thisIfaceMethods.indexOf(cf.name) >= 0 || (thisIfaceMethods.length == 0 && cf.name != "to_string" && cf.name != "toString"))) {
						switch (cf.kind) {
							case IFKMethod(func):
								var mTps = collectFuncTypeParams(func, enclosingTpNames, ctx);
								var fn = lowerFunc(cf.name, func, TVPrivate, false, false, mTps, ctx);
								traitMethods.push(fn);
							case IFKVar(_, _):
						}
					}
					tfi = tfi + 1;
				}
				if (traitMethods.length > 0 || thisIfaceMethods.length == 0) {
					out.push(DExt(RDTraitImpl(ifaceShort, cls.name, typeParams, traitMethods)));
				}
			}
			ti = ti + 1;
		}

		var emittedAssocConsts = new Map<String, Bool>();
		for (ac in assocConsts) {
			emittedAssocConsts.set(ac.name, true);
		}
		var promotedAssocConsts:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var svi = 0;
		while (svi < staticVars.length) {
			var sv = staticVars[svi];
			var loweredDecl = lowerStaticVarDecl(cls.name, sv, ctx);
			out.push(loweredDecl);
			switch (loweredDecl) {
				case DExt(RDStaticLazyLock(_, cTy, cInit, RSMImmutableLazy, _))
					if (!emittedAssocConsts.exists(sv.name) && sv.init != null && RustConstPromotePass.isConstType(cTy) && RustConstPromotePass.isConstExpr(cInit)):
					emittedAssocConsts.set(sv.name, true);
					promotedAssocConsts.push({
						name: sv.name,
						ty: cTy,
						init: cInit,
						mutability: TMConst,
						visibility: fieldVisibility(sv),
						isStatic: true,
						span: sv.span
					});
				case _:
			}
			svi = svi + 1;
		}
		if (promotedAssocConsts.length > 0 && typeParams.length == 0) {
			out.push(DExt(RDImplBlock(cls.name, [], [], promotedAssocConsts)));
		}
		return out;
	}

	public static function lowerInterface(
		iface:IrClassDecl,
		ctx:RustLowerDeclCtx
	):Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		if (IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var vis = declVisibility(iface.metaFlags);
		var typeParams = lowerTypeParams(iface.typeParams, ctx);
		var superInterfaces:Array<TType<RustTyExt>> = [];
		var ii = 0;
		while (ii < iface.interfaces.length) {
			superInterfaces.push(ctx.lowerType(iface.interfaces[ii]));
			ii = ii + 1;
		}

		var fields:Array<{name:String, ty:TType<RustTyExt>, isReadOnly:Bool}> = [];
		var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var fi = 0;
		while (fi < iface.fields.length) {
			var f = iface.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(isFinal, isConst):
						fields.push({
							name: f.name,
							ty: ctx.lowerType(f.ty),
							isReadOnly: isFinal || isConst
						});
					case IFKMethod(func):
						var fn = lowerFunc(f.name, func, TVPublic, false, f.isOverride, [], ctx);
						if (ctx.isMutatingTraitMethod != null && ctx.isMutatingTraitMethod(iface.fullName, f.name)) {
							if (fn.params.length > 0 && fn.params[0].name == "self") {
								fn.params[0].ty = TTyExt(RTRef(true, null, TTyNamed("", "Self", [])));
							}
						}
						methods.push(fn);
				}
			}
			fi = fi + 1;
		}

		return [DInterface({
			fullName: iface.fullName,
			name: iface.name,
			visibility: vis,
			typeParams: typeParams,
			superInterfaces: superInterfaces,
			fields: fields,
			methods: methods,
			span: iface.span
		})];
	}

	public static function lowerEnum(
		en:IrEnumDecl,
		ctx:RustLowerDeclCtx
	):Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		if (IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var vis = declVisibility(en.metaFlags);
		var typeParams = lowerTypeParams(en.typeParams, ctx);
		var variants:Array<TEnumVariant<RustTyExt>> = [];
		var isIndirect = false;

		var ci = 0;
		while (ci < en.ctors.length) {
			var ctor = en.ctors[ci];
			var vFields:Array<{name:String, ty:TType<RustTyExt>}> = [];
			var ai = 0;
			while (ai < ctor.args.length) {
				var arg = ctor.args[ai];
				var ty = ctx.lowerType(arg.ty);
				var recursive = ctx.isRecursiveEnumField != null
					? ctx.isRecursiveEnumField(en.fullName, arg.ty)
					: isDirectSelfRef(en.fullName, arg.ty);
				if (recursive) {
					ty = TTyExt(RTBox(ty));
					isIndirect = true;
				}
				vFields.push({
					name: RustImports.toSnakeCase(arg.name),
					ty: ty
				});
				ai = ai + 1;
			}
			variants.push({
				name: ctor.name,
				index: ctor.index,
				fields: vFields,
				span: ctor.span
			});
			ci = ci + 1;
		}

		var enumDecl:TEnumDecl<RustTyExt> = {
			fullName: en.fullName,
			name: en.name,
			visibility: vis,
			typeParams: typeParams,
			variants: variants,
			isSealed: true,
			isIndirect: isIndirect,
			span: en.span
		};

		var isPlainEnum = variants.length > 0 && typeParams.length == 0;
		if (isPlainEnum) {
			for (v in variants) {
				if (v.fields.length > 0) {
					isPlainEnum = false;
					break;
				}
			}
		}

		var derives:Array<String> = isPlainEnum
			? ["Clone", "Copy", "Debug", "PartialEq", "Eq", "PartialOrd", "Ord", "Hash"]
			: (variants.length > 0 ? ["Clone", "Debug", "PartialEq"] : ["Clone", "Debug"]);
		var out:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [
			DExt(RDAttr(RADerive(derives), DEnum(enumDecl)))
		];
		if (isPlainEnum) {
			var variantExprs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (v in variants) {
				variantExprs.push(CoreAst.mkExpr(
					EIdent(en.name + "::" + v.name),
					TTyNamed(en.fullName, en.name, []),
					v.span
				));
			}
			var arrTy:TType<RustTyExt> = TTyNamed("", "&'static [Self]", []);
			var sliceExpr = CoreAst.mkExpr(
				EExt(RESliceLit(variantExprs)),
				arrTy,
				en.span
			);
			var allVariantsFn:TFunc<RustStmtExt, RustExprExt, RustTyExt> = {
				name: "all_variants",
				visibility: TVPublic,
				isStatic: true,
				isAsync: false,
				isOverride: false,
				typeParams: [],
				params: [],
				retType: arrTy,
				body: [SReturn(sliceExpr, en.span)],
				span: en.span
			};
			out.push(DExt(RDImplBlock(en.name, [], [allVariantsFn], [])));
		}
		return out;
	}

	public static function lowerTypedef(
		def:IrTypedefDecl,
		ctx:RustLowerDeclCtx
	):Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		if (IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var vis = declVisibility(def.metaFlags);
		var typeParams = lowerTypeParams(def.typeParams, ctx);

		return switch (def.target) {
			case TAnon(_, anonFields):
				if (anonFields.length > 0) {
					var sig = brbr.policy.PolicyQueries.structureSignature(anonFields);
					if (ctx.canonicalStructTypedefs != null) {
						var existingCanon = ctx.canonicalStructTypedefs.get(sig);
						if (existingCanon != null && existingCanon != def.name) {
							return [DTypeAlias(
								def.name,
								vis,
								typeParams,
								CoreAst.namedType(existingCanon, existingCanon, []),
								def.span
							)];
						}
						if (existingCanon == null) {
							ctx.canonicalStructTypedefs.set(sig, def.name);
						}
					}
				}
				var fields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var i = 0;
				while (i < anonFields.length) {
					var af = anonFields[i];
					var fieldTy = ctx.lowerType(af.ty);
					if (af.isOptional) {
						switch (fieldTy) {
							case TTyNullable(_):
							case _: fieldTy = TTyNullable(fieldTy);
						}
					}
					fields.push({
						name: RustImports.toSnakeCase(af.name),
						ty: fieldTy,
						visibility: TVPublic,
						mutability: af.isFinal ? TMFinal : TMVar,
						isStatic: false,
						init: null,
						span: def.span
					});
					i = i + 1;
				}
				var structDecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
					fullName: def.fullName,
					name: def.name,
					visibility: vis,
					isValueType: true,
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
				};
				var tdAllOrd = ctx.isOrdType != null;
				if (tdAllOrd) {
					for (af in anonFields) {
						if (!ctx.isOrdType(af.ty)) {
							tdAllOrd = false;
							break;
						}
					}
				}
				var tdDerives = tdAllOrd
					? ["Clone", "Debug", "PartialEq", "Eq", "PartialOrd", "Ord", "Hash"]
					: ["Clone", "Debug", "PartialEq"];
				[DExt(RDAttr(RADerive(tdDerives), DClass(structDecl)))];
			case _:
				[DTypeAlias(def.name, vis, typeParams, ctx.lowerType(def.target), def.span)];
		};
	}

	public static function lowerAbstract(
		abs:IrAbstractDecl,
		ctx:RustLowerDeclCtx
	):Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		if (IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var out:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var vis = declVisibility(abs.metaFlags);
		var typeParams = lowerTypeParams(abs.typeParams, ctx);

		var hasInstanceFields = false;
		var fi = 0;
		while (fi < abs.fields.length) {
			switch (abs.fields[fi].kind) {
				case IFKVar(_, _):
					hasInstanceFields = true;
				case IFKMethod(_):
			}
			fi = fi + 1;
		}

		var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var staticVars:Array<IrField> = [];
		var si = 0;
		while (si < abs.statics.length) {
			var sf = abs.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(_, _):
						staticVars.push(sf);
					case IFKMethod(func):
						staticMethods.push(lowerFunc(sf.name, func, fieldVisibility(sf), true, sf.isOverride, [], ctx));
				}
			}
			si = si + 1;
		}

		if (hasInstanceFields) {
			var fields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
			var i = 0;
			while (i < abs.fields.length) {
				var f = abs.fields[i];
				if (!f.isExtern) {
					switch (f.kind) {
						case IFKVar(_, _):
							fields.push(lowerField(f, false, ctx));
						case IFKMethod(_):
					}
				}
				i = i + 1;
			}
			var structDecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
				fullName: abs.fullName,
				name: abs.name,
				visibility: vis,
				isValueType: true,
				isDataClass: false,
				isFinal: true,
				typeParams: typeParams,
				superType: null,
				interfaces: [],
				ctor: null,
				fields: fields,
				methods: [],
				statics: [],
				staticMethods: staticMethods,
				span: abs.span
			};
			out.push(DExt(RDAttr(RADerive(["Clone", "Debug", "PartialEq"]), DClass(structDecl))));
		} else {
			out.push(DTypeAlias(abs.name, vis, typeParams, ctx.lowerType(abs.underlying), abs.span));
			if (staticMethods.length > 0) {
				out.push(DExt(RDImplBlock(abs.name, typeParams, staticMethods, [])));
			}
		}

		var svi = 0;
		while (svi < staticVars.length) {
			out.push(lowerStaticVarDecl(abs.name, staticVars[svi], ctx));
			svi = svi + 1;
		}
		return out;
	}

	public static function lowerField(
		field:IrField,
		isStatic:Bool,
		ctx:RustLowerDeclCtx
	):TField<RustStmtExt, RustExprExt, RustTyExt> {
		var mut = switch (field.kind) {
			case IFKVar(isFinal, isConst):
				if (isConst) {
					TMConst;
				} else if (isFinal || field.isFinal) {
					TMFinal;
				} else {
					TMVar;
				}
			case IFKMethod(_):
				TMConst;
		};
		return {
			name: RustImports.toSnakeCase(field.name),
			ty: ctx.lowerType(field.ty),
			visibility: fieldVisibility(field),
			mutability: mut,
			isStatic: isStatic || field.isStatic,
			init: field.init != null ? ctx.lowerExpr(field.init) : null,
			span: field.span
		};
	}

	public static function lowerFunc(
		name:String,
		func:IrFunc,
		visibility:TVisibility,
		isStatic:Bool,
		isOverride:Bool,
		typeParams:Array<TTypeParam<RustTyExt>>,
		ctx:RustLowerDeclCtx,
		?meta:Array<bir.IrAst.IrMetaEntry>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var params:Array<TParam<RustTyExt>> = [];
		if (!isStatic) {
			var mutSelf = func.body != null && bodyMutatesSelf(func.body);
			params.push({
				name: "self",
				label: null,
				ty: TTyExt(RTRef(mutSelf, null, TTyNamed("Self", "Self", []))),
				isMutable: false,
				isOptional: false,
				isInout: false,
				span: func.span
			});
		}
		var metaDefaults = extractDefaultArgs(meta, func.args);
		var i = 0;
		while (i < func.args.length) {
			var lp = lowerParam(func.args[i], ctx);
			if (lp.defaultExpr == null && metaDefaults.exists(i)) {
				lp.defaultExpr = metaDefaults.get(i);
				lp.isOptional = true;
			}
			params.push(lp);
			i = i + 1;
		}
		var retType = ctx.lowerType(func.retTy);
		var body:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
		if (func.body != null) {
			body = ctx.lowerStmts(func.body);
			if (isStatic) {
				var hasLocalThisVal = false;
				for (st in body) {
					switch (st) {
						case SLocal("this_val", _, _, _, _): hasLocalThisVal = true;
						case _:
					}
				}
				var hasParamThis = false;
				for (p in params) {
					if (p.name == "this") {
						hasParamThis = true;
					}
				}
				var targetName = hasLocalThisVal ? "this_val" : (hasParamThis ? "this" : null);
				if (targetName != null) {
					var renamedBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (st in body) {
						renamedBody.push(renameSelfIdentInStmt(st, targetName));
					}
					body = renamedBody;
				}
			}
			switch (retType) {
				case TTyNullable(_):
					body = wrapOptionReturns(body, false);
				case TTyResult(TTyNullable(_), _):
					body = wrapOptionReturns(body, true);
				case _:
			}
			var isUnitRet = switch (retType) {
				case TTyScalar(TSVoid | TSUnit | TSNever): true;
				case _: false;
			};
			if (!isUnitRet && body.length > 0) {
				body = convertTailExprToReturn(body, retType);
			}
		}
		var fnName = name == "new" ? "new" : RustImports.toSnakeCase(name);
		return {
			name: fnName,
			visibility: visibility,
			typeParams: typeParams,
			params: params,
			retType: retType,
			body: body,
			isStatic: isStatic,
			isAsync: false,
			isOverride: isOverride,
			span: func.span
		};
	}

	static function wrapOptionExpr(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (expr.kind) {
			case ELit(TLNull) | EIdent("None"):
				expr;
			case ECall(TCTFreeFunc("Some", _), _):
				expr;
			case ECond(cond, thenExpr, elseExpr):
				CoreAst.mkExpr(ECond(cond, wrapOptionExpr(thenExpr), wrapOptionExpr(elseExpr)), expr.ty, expr.span);
			case EExt(REIfExpr(cond, thenExpr, elseExpr)):
				CoreAst.mkExpr(EExt(REIfExpr(cond, wrapOptionExpr(thenExpr), wrapOptionExpr(elseExpr))), expr.ty, expr.span);
			case _:
				switch (expr.ty) {
					case TTyNullable(_):
						expr;
					case _:
						CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [expr]), TTyNullable(expr.ty), expr.span);
				}
		};
	}

	static function convertTailExprToReturn(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		retType:TType<RustTyExt>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		if (stmts.length == 0) {
			return stmts;
		}
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		switch (out[lastIdx]) {
			case SExpr(expr, sp):
				var retExpr = switch (expr.kind) {
					case EExt(REStructEnumMatch(_, _)) if (expr.ty != null && switch (expr.ty) { case TTyScalar(TSVoid | TSUnit): true; case _: false; }):
						CoreAst.mkExpr(expr.kind, retType, expr.span);
					case _:
						expr;
				};
				switch (retType) {
					case TTyNullable(_):
						out[lastIdx] = SReturn(wrapOptionExpr(retExpr), sp);
					case _:
						out[lastIdx] = SReturn(retExpr, sp);
				}
			case SIf(cond, thenB, elseB, sp) if (elseB != null):
				out[lastIdx] = SIf(cond, convertTailExprToReturn(thenB, retType), convertTailExprToReturn(elseB, retType), sp);
			case SBlock(inner, sp):
				out[lastIdx] = SBlock(convertTailExprToReturn(inner, retType), sp);
			case _:
		}
		return out;
	}

	static function wrapOptionReturns(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, wrapResultOk:Bool):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (st in stmts) {
			out.push(switch (st) {
				case SReturn(val, sp):
					if (val == null) {
						st;
					} else if (wrapResultOk) {
						switch (val.kind) {
							case ECall(TCTFreeFunc("Ok", q), [inner]):
								SReturn(CoreAst.mkExpr(ECall(TCTFreeFunc("Ok", q), [wrapOptionExpr(inner)]), val.ty, val.span), sp);
							case ECall(TCTStaticMethod("Result", "Ok"), [inner]):
								SReturn(CoreAst.mkExpr(ECall(TCTStaticMethod("Result", "Ok"), [wrapOptionExpr(inner)]), val.ty, val.span), sp);
							case _:
								st;
						}
					} else {
						SReturn(wrapOptionExpr(val), sp);
					}
				case SBlock(inner, sp):
					SBlock(wrapOptionReturns(inner, wrapResultOk), sp);
				case SIf(cond, thenBody, elseBody, sp):
					SIf(cond, wrapOptionReturns(thenBody, wrapResultOk), elseBody != null ? wrapOptionReturns(elseBody, wrapResultOk) : null, sp);
				case SWhile(cond, inner, sp):
					SWhile(cond, wrapOptionReturns(inner, wrapResultOk), sp);
				case SDoWhile(inner, cond, sp):
					SDoWhile(wrapOptionReturns(inner, wrapResultOk), cond, sp);
				case SForRange(v, s, e, inc, inner, sp):
					SForRange(v, s, e, inc, wrapOptionReturns(inner, wrapResultOk), sp);
				case SForIter(v, it, inner, sp):
					SForIter(v, it, wrapOptionReturns(inner, wrapResultOk), sp);
				case SSwitch(subj, arms, defBody, sp):
					var newArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (a in arms) {
						newArms.push({pattern: a.pattern, guard: a.guard, body: wrapOptionReturns(a.body, wrapResultOk)});
					}
					SSwitch(subj, newArms, defBody != null ? wrapOptionReturns(defBody, wrapResultOk) : null, sp);
				case STryCatch(tb, en, et, cb, fb, sp):
					STryCatch(wrapOptionReturns(tb, wrapResultOk), en, et, wrapOptionReturns(cb, wrapResultOk), fb != null ? wrapOptionReturns(fb, wrapResultOk) : null, sp);
				case SExt(RSLoop(inner)):
					SExt(RSLoop(wrapOptionReturns(inner, wrapResultOk)));
				case SExt(RSMatchArmBlock(pat, guard, inner)):
					SExt(RSMatchArmBlock(pat, guard, wrapOptionReturns(inner, wrapResultOk)));
				case _:
					st;
			});
		}
		return out;
	}

	static function extractDefaultArgs(
		meta:Null<Array<bir.IrAst.IrMetaEntry>>,
		args:Array<IrVar>
	):Map<Int, IrExpr> {
		var out = new Map<Int, IrExpr>();
		if (meta == null) return out;
		for (m in meta) {
			if (m.name != ":defaultArgs" && m.name != "defaultArgs") continue;
			for (raw in m.params) {
				var eq = raw.indexOf("=");
				if (eq <= 0) continue;
				var idx = Std.parseInt(raw.substr(0, eq));
				if (idx == null || idx < 0 || idx >= args.length) continue;
				var spec = raw.substr(eq + 1);
				var colon = spec.indexOf(":");
				var kind = colon >= 0 ? spec.substr(0, colon) : spec;
				var val = colon >= 0 ? spec.substr(colon + 1) : "";
				var arg = args[idx];
				var exprKind:Null<bir.IrAst.IrExprKind> = switch (kind) {
					case "null": EConst(ICNull);
					case "bool": EConst(ICBool(val == "true"));
					case "int":
						var iv = Std.parseInt(val);
						iv != null ? EConst(ICInt(iv)) : null;
					case "float": EConst(ICFloat(val));
					case "str" | "string": EConst(ICString(val));
					case "enum":
						var dot = val.lastIndexOf(".");
						if (dot > 0) {
							var enumFull = val.substr(0, dot);
							var ctor = val.substr(dot + 1);
							var target:IrExpr = {
								kind: ETypeExpr(enumFull),
								ty: arg.ty,
								span: arg.span,
								floatRole: FRNone,
								useMode: arg.useMode
							};
							EField(target, ctor, true);
						} else null;
					case _: null;
				};
				if (exprKind != null) {
					out.set(idx, {
						kind: exprKind,
						ty: arg.ty,
						span: arg.span,
						floatRole: FRNone,
						useMode: arg.useMode
					});
				}
			}
		}
		return out;
	}

	static function lowerCtor(
		cls:IrClassDecl,
		func:IrFunc,
		visibility:TVisibility,
		enclosingTpNames:Array<String>,
		ctx:RustLowerDeclCtx,
		?meta:Array<bir.IrAst.IrMetaEntry>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var params:Array<TParam<RustTyExt>> = [];
		var metaDefaults = extractDefaultArgs(meta, func.args);
		var i = 0;
		while (i < func.args.length) {
			var lp = lowerParam(func.args[i], ctx);
			if (lp.defaultExpr == null && metaDefaults.exists(i)) {
				lp.defaultExpr = metaDefaults.get(i);
				lp.isOptional = true;
			}
			params.push(lp);
			i = i + 1;
		}
		var mTps = collectFuncTypeParams(func, enclosingTpNames, ctx);
		var selfTy:TType<RustTyExt> = TTyNamed("Self", "Self", []);
		var bodyStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var initFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];

		// Hoist top-level `this.field = expr;` assignments directly into `Self { field: expr, ... }`
		// so constructors like `Box<T>.new(value)` never require `T: Default`.
		var hoistedFields = new Array<{name:String, expr:IrExpr}>();
		var extraStmts = new Array<IrExpr>();
		if (func.body != null) {
			partitionCtorBody(func.body, hoistedFields, extraStmts);
		}
		var preStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var postStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var postMutatedIdents = new Map<String, Bool>();
		if (extraStmts.length > 0) {
			var seenPost = false;
			for (es in extraStmts) {
				var lowered = ctx.lowerStmts(es);
				for (st in lowered) {
					if (!isSuperCtorCallStmt(st)) {
						var renamed = renameSelfIdentInStmt(st, "self_val");
						if (!seenPost && !stmtMentionsIdentLocal(renamed, "self_val")) {
							preStmts.push(renamed);
						} else {
							seenPost = true;
							postStmts.push(renamed);
							collectMutatedIdentsInStmt(renamed, postMutatedIdents);
						}
					}
				}
			}
		}
		var deferredSelfFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>, ty:TType<RustTyExt>, span:IrSpan}> = [];
		var postDeferredFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>, ty:TType<RustTyExt>, span:IrSpan}> = [];
		if (cls.superClass != null && ctx.getSuperFields != null) {
			var superArgs:Array<IrExpr> = [];
			var hasSuperCall = false;
			if (func.body != null) {
				switch (func.body.kind) {
					case EBlock(bStmts):
						for (bs in bStmts) {
							switch (bs.kind) {
								case ECall({kind: EConst(ICSuper)}, sa):
									superArgs = sa;
									hasSuperCall = true;
								case _:
							}
						}
					case ECall({kind: EConst(ICSuper)}, sa):
						superArgs = sa;
						hasSuperCall = true;
					case _:
				}
			}
			var sFields = ctx.getSuperFields(cls.fullName);
			var superRustTy = ctx.lowerType(cls.superClass);
			var superTypeName:Null<String> = switch (superRustTy) {
				case TTyNamed(_, sname, _): sname;
				case _: null;
			};
			if (hasSuperCall && superTypeName != null) {
				var loweredSuperArgs = [for (sa in superArgs) ctx.lowerExpr(sa)];
				bodyStmts.push(SLocal(
					"__super",
					superRustTy,
					TMLet,
					CoreAst.mkExpr(EExt(REPathCall([superTypeName, "new"], loweredSuperArgs)), superRustTy, func.span),
					func.span
				));
				for (sf in sFields) {
					var sSnake = RustImports.toSnakeCase(sf.name);
					var sfTy = ctx.lowerType(sf.ty);
					var superIdent = CoreAst.mkExpr(EIdent("__super"), superRustTy, sf.span);
					var fieldAccess = CoreAst.mkExpr(EField(superIdent, sSnake), sfTy, sf.span);
					var clonedField = CoreAst.mkExpr(ECall(TCTMethod(fieldAccess, "clone"), []), sfTy, sf.span);
					initFields.push({name: sSnake, value: clonedField});
				}
			} else {
				for (sfi in 0...sFields.length) {
					var sf = sFields[sfi];
					var sSnake = RustImports.toSnakeCase(sf.name);
					var sVal = sf.init != null ? ctx.lowerExpr(sf.init) : CoreAst.mkExpr(EExt(REPathCall(["Default", "default"], [])), ctx.lowerType(sf.ty), sf.span);
					initFields.push({name: sSnake, value: sVal});
				}
			}
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			var cf = cls.fields[fi];
			if (!cf.isExtern) {
				switch (cf.kind) {
					case IFKVar(_, _):
						if (isPureComputedProperty(cls, cf)) {
							fi = fi + 1;
							continue;
						}
						var snakeName = RustImports.toSnakeCase(cf.name);
						var assigned:Null<IrExpr> = null;
						for (sa in hoistedFields) {
							if (sa.name == cf.name) {
								assigned = sa.expr;
							}
						}
						var defaultFieldTy = ctx.lowerType(cf.ty);
						var isSelfRecursiveBox = switch (defaultFieldTy) {
							case TTyNamed(_, rn, _) if (rn == cls.name): true;
							case TTyExt(RTBox(TTyNamed(_, rn, _))) if (rn == cls.name): true;
							case _: false;
						};
						var valExpr = assigned != null
							? ctx.lowerExpr(assigned)
							: (cf.init != null
								? ctx.lowerExpr(cf.init)
								: (isSelfRecursiveBox
									? CoreAst.mkExpr(EExt(REPathCall(["panic!"], [CoreAst.mkExpr(ELit(TLString("uninitialized recursive field")), CoreAst.stringType(), cf.span)])), defaultFieldTy, cf.span)
									: CoreAst.mkExpr(EExt(REPathCall(["Default", "default"], [])), defaultFieldTy, cf.span)));
						if (exprMentionsIdent(valExpr, "self")) {
							var fieldTy = ctx.lowerType(cf.ty);
							var isVoidFnField = switch (cf.ty) {
								case TFn(_, fnRet): switch (fnRet) { case TVoid: true; case _: false; };
								case _: false;
							};
							var normalizedVal = if (isVoidFnField) {
								switch (valExpr.kind) {
									case EExt(RERcRefCellNew(cInner)):
										switch (cInner.kind) {
											case EExt(REMoveClosure(cps, _, cBody)):
												var nb = cBody.copy();
												if (nb.length > 0) {
													switch (nb[nb.length - 1]) {
														case SReturn(rv, rsp) if (rv != null): nb[nb.length - 1] = SExpr(rv, rsp);
														case _:
													}
												}
												CoreAst.mkExpr(EExt(RERcRefCellNew(CoreAst.mkExpr(EExt(REMoveClosure(cps, CoreAst.unitType(), nb)), cInner.ty, cInner.span))), valExpr.ty, valExpr.span);
											case _: valExpr;
										}
									case _: valExpr;
								}
							} else valExpr;
							deferredSelfFields.push({name: snakeName, value: normalizedVal, ty: fieldTy, span: cf.span});
							var placeholder = switch (cf.ty) {
								case TFn(fnArgs, fnRet) if (switch (fnRet) { case TVoid: true; case _: false; }):
									var pList:Array<TParam<RustTyExt>> = [for (pi in 0...fnArgs.length) {
										name: "__p" + pi, label: null, ty: ctx.lowerType(fnArgs[pi].ty), isMutable: false, isOptional: false, isInout: false, span: cf.span
									}];
									CoreAst.mkExpr(EExt(RERcRefCellNew(CoreAst.mkExpr(EExt(REMoveClosure(pList, CoreAst.unitType(), [])), fieldTy, cf.span))), fieldTy, cf.span);
								case _:
									CoreAst.mkExpr(EExt(REPathCall(["Default", "default"], [])), fieldTy, cf.span);
							};
							initFields.push({name: snakeName, value: placeholder});
						} else if (postStmts.length > 0 && exprMentionsAnyIdentInMap(valExpr, postMutatedIdents)) {
							var fieldTy = ctx.lowerType(cf.ty);
							postDeferredFields.push({name: snakeName, value: valExpr, ty: fieldTy, span: cf.span});
							initFields.push({name: snakeName, value: CoreAst.mkExpr(EExt(REPathCall(["Default", "default"], [])), fieldTy, cf.span)});
						} else {
							initFields.push({name: snakeName, value: valExpr});
						}
					case IFKMethod(_):
				}
			}
			fi = fi + 1;
		}
		if (preStmts.length == 0 && postStmts.length == 0 && deferredSelfFields.length == 0 && postDeferredFields.length == 0) {
			bodyStmts.push(SReturn(
				CoreAst.mkExpr(EExt(REStructLit("Self", initFields, null)), selfTy, func.span),
				func.span
			));
		} else {
			for (st in preStmts) {
				bodyStmts.push(st);
			}
			bodyStmts.push(SLocal(
				"self_val",
				selfTy,
				TMVar,
				CoreAst.mkExpr(EExt(REStructLit("Self", initFields, null)), selfTy, func.span),
				func.span
			));
			for (df in deferredSelfFields) {
				var assignStmt = SAssign(
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), selfTy, df.span), df.name), df.ty, df.span),
					null,
					df.value,
					df.span
				);
				bodyStmts.push(renameSelfIdentInStmt(assignStmt, "self_val"));
			}
			for (st in postStmts) {
				bodyStmts.push(st);
			}
			for (df in postDeferredFields) {
				var assignStmt = SAssign(
					CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self_val"), selfTy, df.span), df.name), df.ty, df.span),
					null,
					df.value,
					df.span
				);
				bodyStmts.push(assignStmt);
			}
			bodyStmts.push(SReturn(
				CoreAst.mkExpr(EIdent("self_val"), selfTy, func.span),
				func.span
			));
		}

		return {
			name: "new",
			visibility: visibility,
			typeParams: mTps,
			params: params,
			retType: selfTy,
			body: bodyStmts,
			isStatic: true,
			isAsync: false,
			isOverride: false,
			span: func.span
		};
	}

	static function partitionCtorBody(
		body:IrExpr,
		hoisted:Array<{name:String, expr:IrExpr}>,
		extras:Array<IrExpr>
	):Void {
		var stmts = switch (body.kind) {
			case EBlock(s): s;
			case _: [body];
		};
		for (s in stmts) {
			var wasHoisted = false;
			switch (s.kind) {
				case EBinOp(BOAssign, lhs, rhs):
					switch (lhs.kind) {
						case EField(target, fieldName, false):
							var isThis = isThisExpr(target);
							if (isThis) {
								hoisted.push({name: fieldName, expr: rhs});
								wasHoisted = true;
							}
						case _:
					}
				case EIf(cond, thenB, elseB) if (elseB != null):
					var extractThisAssign = function(b:IrExpr):Null<{name:String, expr:IrExpr}> {
						var inner = switch (b.kind) {
							case EBlock([s]): s;
							case _: b;
						};
						return switch (inner.kind) {
							case EBinOp(BOAssign, lhs, rhs):
								switch (lhs.kind) {
									case EField(t, fn, false) if (isThisExpr(t)): {name: fn, expr: rhs};
									case _: null;
								}
							case _: null;
						};
					};
					var ta = extractThisAssign(thenB);
					var ea = extractThisAssign(elseB);
					if (ta != null && ea != null && ta.name == ea.name) {
						hoisted.push({name: ta.name, expr: {kind: EIf(cond, ta.expr, ea.expr), ty: ta.expr.ty, span: s.span, useMode: s.useMode, floatRole: s.floatRole}});
						wasHoisted = true;
					}
				case EMeta(_, inner):
					partitionCtorBody(inner, hoisted, extras);
					wasHoisted = true;
				case _:
			}
			if (!wasHoisted) {
				extras.push(s);
			}
		}
	}

	static function isSuperCtorCallStmt(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (stmt) {
			case SExpr(e, _): exprMentionsSuperIdent(e);
			case _: false;
		};
	}

	static function exprMentionsAnyIdentInMap(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, names:Map<String, Bool>):Bool {
		for (k in names.keys()) {
			if (exprMentionsIdent(expr, k)) return true;
		}
		return false;
	}

	static function isMutatingMethodName(name:String):Bool {
		return switch (name) {
			case "push" | "pop" | "insert" | "remove" | "swap_remove" | "clear" | "retain"
				| "truncate" | "sort" | "sort_by" | "sort_unstable" | "sort_unstable_by"
				| "reverse" | "append" | "extend" | "extend_from_slice" | "swap"
				| "push_str" | "get_mut" | "set" | "put" | "add" | "delete" | "resize"
				| "dedup" | "drain" | "splice" | "split_off" | "reserve" | "shrink_to_fit"
				| "replace" | "take" | "update" | "entry": true;
			case _: false;
		};
	}

	static function collectRootIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		switch (expr.kind) {
			case EIdent(id) if (id != "self_val" && id != "self"): out.set(id, true);
			case EField(recv, _) | EIndex(recv, _): collectRootIdent(recv, out);
			case EExt(REDeref(inner)) | EExt(RERef(_, inner)): collectRootIdent(inner, out);
			case _:
		}
	}

	static function collectMutatedIdentsInExpr(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		switch (expr.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, mName):
						if (isMutatingMethodName(mName)) collectRootIdent(recv, out);
						collectMutatedIdentsInExpr(recv, out);
					case TCTClosure(c):
						collectMutatedIdentsInExpr(c, out);
					case _:
				}
				for (a in args) collectMutatedIdentsInExpr(a, out);
			case EExt(REBorrowCall(recv, _)):
				collectMutatedIdentsInExpr(recv, out);
			case EExt(RERef(true, inner)):
				collectRootIdent(inner, out);
				collectMutatedIdentsInExpr(inner, out);
			case EExt(RERef(false, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBoxNew(inner)) | EExt(RERcRefCellNew(inner)):
				collectMutatedIdentsInExpr(inner, out);
			case EField(recv, _): collectMutatedIdentsInExpr(recv, out);
			case EIndex(recv, idx):
				collectMutatedIdentsInExpr(recv, out);
				collectMutatedIdentsInExpr(idx, out);
			case EBinary(_, l, r):
				collectMutatedIdentsInExpr(l, out);
				collectMutatedIdentsInExpr(r, out);
			case EUnary(_, x) | ECast(x, _, _): collectMutatedIdentsInExpr(x, out);
			case ECond(c, t, f):
				collectMutatedIdentsInExpr(c, out);
				collectMutatedIdentsInExpr(t, out);
				collectMutatedIdentsInExpr(f, out);
			case EBlockExpr(stmts, tail):
				for (s in stmts) collectMutatedIdentsInStmt(s, out);
				if (tail != null) collectMutatedIdentsInExpr(tail, out);
			case EExt(REBlockUnit(stmts)) | EExt(REUnsafe(stmts)) | EExt(REMoveClosure(_, _, stmts)) | EExt(REBorrowClosure(_, _, stmts)):
				for (s in stmts) collectMutatedIdentsInStmt(s, out);
			case EExt(REIfExpr(c, t, e)):
				collectMutatedIdentsInExpr(c, out);
				collectMutatedIdentsInExpr(t, out);
				collectMutatedIdentsInExpr(e, out);
			case EExt(REMatchArm(subj, arms)):
				collectMutatedIdentsInExpr(subj, out);
				for (a in arms) {
					if (a.guard != null) collectMutatedIdentsInExpr(a.guard, out);
					collectMutatedIdentsInExpr(a.value, out);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				collectMutatedIdentsInExpr(subj, out);
				for (a in arms) collectMutatedIdentsInExpr(a.value, out);
			case EArrayLit(elems) | EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)) | EExt(REFormatMacro(_, elems)) | EExt(REPathCall(_, elems)):
				for (el in elems) collectMutatedIdentsInExpr(el, out);
			case ERecordLit(_, fields):
				for (f in fields) collectMutatedIdentsInExpr(f.value, out);
			case EExt(REStructLit(_, fields, spread)):
				if (spread != null) collectMutatedIdentsInExpr(spread, out);
				for (f in fields) collectMutatedIdentsInExpr(f.value, out);
			case _:
		}
	}

	static function collectMutatedIdentsInStmt(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		if (stmt == null) return;
		switch (stmt) {
			case SLocal(_, _, _, init, _):
				if (init != null) collectMutatedIdentsInExpr(init, out);
			case SExpr(e, _): collectMutatedIdentsInExpr(e, out);
			case SAssign(t, _, v, _):
				collectRootIdent(t, out);
				collectMutatedIdentsInExpr(v, out);
			case SReturn(e, _): if (e != null) collectMutatedIdentsInExpr(e, out);
			case SThrow(e, _): collectMutatedIdentsInExpr(e, out);
			case SIf(cond, thenBody, elseBody, _):
				collectMutatedIdentsInExpr(cond, out);
				for (s in thenBody) collectMutatedIdentsInStmt(s, out);
				if (elseBody != null) for (s in elseBody) collectMutatedIdentsInStmt(s, out);
			case SWhile(cond, body, _):
				collectMutatedIdentsInExpr(cond, out);
				for (s in body) collectMutatedIdentsInStmt(s, out);
			case SForRange(_, start, end, _, body, _):
				collectMutatedIdentsInExpr(start, out);
				collectMutatedIdentsInExpr(end, out);
				for (s in body) collectMutatedIdentsInStmt(s, out);
			case SBlock(body, _):
				for (s in body) collectMutatedIdentsInStmt(s, out);
			case STryCatch(tryBody, _, _, catchBody, _):
				for (s in tryBody) collectMutatedIdentsInStmt(s, out);
				for (s in catchBody) collectMutatedIdentsInStmt(s, out);
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, elseBody):
						collectMutatedIdentsInExpr(init, out);
						for (s in elseBody) collectMutatedIdentsInStmt(s, out);
					case RSMatchArmBlock(_, guard, body):
						if (guard != null) collectMutatedIdentsInExpr(guard, out);
						for (s in body) collectMutatedIdentsInStmt(s, out);
					case RSMutAssign(target, value):
						collectRootIdent(target, out);
						collectMutatedIdentsInExpr(value, out);
					case RSLoop(body):
						for (s in body) collectMutatedIdentsInStmt(s, out);
					case RSExprTail(expr) | RSThrowPanic(expr):
						collectMutatedIdentsInExpr(expr, out);
					case RSTryCatchPanic(tryBody, _, _, catchBody):
						for (s in tryBody) collectMutatedIdentsInStmt(s, out);
						for (s in catchBody) collectMutatedIdentsInStmt(s, out);
					case RSTryCatchMultiPanic(tryBody, catches):
						for (s in tryBody) collectMutatedIdentsInStmt(s, out);
						for (c in catches) for (s in c.body) collectMutatedIdentsInStmt(s, out);
					case RSRecFn(_, _, _, b):
						for (s in b) collectMutatedIdentsInStmt(s, out);
				};
			case _:
		}
	}

	static function stmtMentionsIdentLocal(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		if (stmt == null) return false;
		return switch (stmt) {
			case SLocal(_, _, _, init, _): init != null && exprMentionsIdent(init, name);
			case SExpr(e, _): exprMentionsIdent(e, name);
			case SAssign(t, _, v, _): exprMentionsIdent(t, name) || exprMentionsIdent(v, name);
			case SReturn(e, _): e != null && exprMentionsIdent(e, name);
			case SThrow(e, _): exprMentionsIdent(e, name);
			case SIf(cond, thenBody, elseBody, _):
				if (exprMentionsIdent(cond, name)) return true;
				for (s in thenBody) if (stmtMentionsIdentLocal(s, name)) return true;
				if (elseBody != null) for (s in elseBody) if (stmtMentionsIdentLocal(s, name)) return true;
				false;
			case SWhile(cond, body, _):
				if (exprMentionsIdent(cond, name)) return true;
				for (s in body) if (stmtMentionsIdentLocal(s, name)) return true;
				false;
			case SForRange(_, start, end, _, body, _):
				if (exprMentionsIdent(start, name) || exprMentionsIdent(end, name)) return true;
				for (s in body) if (stmtMentionsIdentLocal(s, name)) return true;
				false;
			case SBlock(body, _):
				for (s in body) if (stmtMentionsIdentLocal(s, name)) return true;
				false;
			case STryCatch(tryBody, _, _, catchBody, _):
				for (s in tryBody) if (stmtMentionsIdentLocal(s, name)) return true;
				for (s in catchBody) if (stmtMentionsIdentLocal(s, name)) return true;
				false;
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, elseBody):
						if (exprMentionsIdent(init, name)) return true;
						for (s in elseBody) if (stmtMentionsIdentLocal(s, name)) return true;
						false;
					case RSMatchArmBlock(_, guard, body):
						if (guard != null && exprMentionsIdent(guard, name)) return true;
						for (s in body) if (stmtMentionsIdentLocal(s, name)) return true;
						false;
					case RSMutAssign(target, value):
						exprMentionsIdent(target, name) || exprMentionsIdent(value, name);
					case RSLoop(body):
						for (s in body) if (stmtMentionsIdentLocal(s, name)) return true;
						false;
					case RSExprTail(expr) | RSThrowPanic(expr):
						exprMentionsIdent(expr, name);
					case RSTryCatchPanic(tryBody, _, _, catchBody):
						for (s in tryBody) if (stmtMentionsIdentLocal(s, name)) return true;
						for (s in catchBody) if (stmtMentionsIdentLocal(s, name)) return true;
						false;
					case RSTryCatchMultiPanic(tryBody, catches):
						for (s in tryBody) if (stmtMentionsIdentLocal(s, name)) return true;
						for (c in catches) for (s in c.body) if (stmtMentionsIdentLocal(s, name)) return true;
						false;
					case RSRecFn(_, _, _, b):
						for (s in b) if (stmtMentionsIdentLocal(s, name)) return true;
						false;
				};
			case _:
				false;
		};
	}

	static function exprMentionsIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (expr.kind) {
			case EIdent(id): id == name;
			case EField(recv, _): exprMentionsIdent(recv, name);
			case EIndex(recv, idx): exprMentionsIdent(recv, name) || exprMentionsIdent(idx, name);
			case EBinary(_, l, r): exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case EUnary(_, x): exprMentionsIdent(x, name);
			case ECast(x, _, _): exprMentionsIdent(x, name);
			case ECond(c, t, f): exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(f, name);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(r, _): exprMentionsIdent(r, name);
					case TCTClosure(c): exprMentionsIdent(c, name);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (exprMentionsIdent(a, name)) return true;
				false;
			case EArrayLit(elems):
				for (el in elems) if (exprMentionsIdent(el, name)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprMentionsIdent(f.value, name)) return true;
				false;
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (stmtMentionsIdentLocal(s, name)) return true;
				tail != null && exprMentionsIdent(tail, name);
			case EExt(REBorrowCall(recv, _)): exprMentionsIdent(recv, name);
			case EExt(REClone(inner)): exprMentionsIdent(inner, name);
			case EExt(RERef(_, inner)): exprMentionsIdent(inner, name);
			case EExt(REDeref(inner)): exprMentionsIdent(inner, name);
			case EExt(RETryOp(inner)): exprMentionsIdent(inner, name);
			case EExt(RERcRefCellNew(inner)): exprMentionsIdent(inner, name);
			case EExt(REBoxNew(inner)): exprMentionsIdent(inner, name);
			case EExt(REVecWithCapacity(cap)): exprMentionsIdent(cap, name);
			case EExt(REStaticMutexSet(_, value)): exprMentionsIdent(value, name);
			case EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)) | EExt(REFormatMacro(_, elems)) | EExt(REPathCall(_, elems)):
				for (el in elems) if (exprMentionsIdent(el, name)) return true;
				false;
			case EExt(REBlockUnit(stmts)) | EExt(REUnsafe(stmts)) | EExt(REMoveClosure(_, _, stmts)) | EExt(REBorrowClosure(_, _, stmts)):
				for (s in stmts) if (stmtMentionsIdentLocal(s, name)) return true;
				false;
			case EExt(REIfExpr(cond, thenExpr, elseExpr)):
				exprMentionsIdent(cond, name) || exprMentionsIdent(thenExpr, name) || exprMentionsIdent(elseExpr, name);
			case EExt(REMatchArm(subject, arms)):
				if (exprMentionsIdent(subject, name)) return true;
				for (a in arms) {
					if (a.guard != null && exprMentionsIdent(a.guard, name)) return true;
					if (exprMentionsIdent(a.value, name)) return true;
				}
				false;
			case EExt(REStructEnumMatch(subject, arms)):
				if (exprMentionsIdent(subject, name)) return true;
				for (a in arms) if (exprMentionsIdent(a.value, name)) return true;
				false;
			case EExt(REStructLit(_, fields, spread)):
				if (spread != null && exprMentionsIdent(spread, name)) return true;
				for (f in fields) if (exprMentionsIdent(f.value, name)) return true;
				false;
			case _: false;
		};
	}

	static function exprMentionsSuperIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (expr.kind) {
			case EIdent("super"): true;
			case ECall(TCTClosure(callee), _): exprMentionsSuperIdent(callee);
			case EExt(REBorrowCall(recv, _)): exprMentionsSuperIdent(recv);
			case EBlockExpr(stmts, tail):
				var found = false;
				for (s in stmts) {
					switch (s) {
						case SLocal(_, _, _, init, _) if (init != null && exprMentionsSuperIdent(init)): found = true;
						case SExpr(e, _) if (exprMentionsSuperIdent(e)): found = true;
						case _:
					}
				}
				found || (tail != null && exprMentionsSuperIdent(tail));
			case _: false;
		};
	}

	static function renameSelfIdentInStmt(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		targetName:String
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mut, init, span):
				SLocal(name, ty, mut, init == null ? null : renameSelfIdentInExpr(init, targetName), span);
			case SAssign(lhs, op, rhs, span):
				SAssign(renameSelfIdentInExpr(lhs, targetName), op, renameSelfIdentInExpr(rhs, targetName), span);
			case SExpr(e, span):
				SExpr(renameSelfIdentInExpr(e, targetName), span);
			case SIf(cond, th, el, span):
				SIf(
					renameSelfIdentInExpr(cond, targetName),
					[for (s in th) renameSelfIdentInStmt(s, targetName)],
					el == null ? null : [for (s in el) renameSelfIdentInStmt(s, targetName)],
					span
				);
			case SWhile(cond, body, span):
				SWhile(renameSelfIdentInExpr(cond, targetName), [for (s in body) renameSelfIdentInStmt(s, targetName)], span);
			case SDoWhile(body, cond, span):
				SDoWhile([for (s in body) renameSelfIdentInStmt(s, targetName)], renameSelfIdentInExpr(cond, targetName), span);
			case SForIter(it, iter, body, span):
				SForIter(it, renameSelfIdentInExpr(iter, targetName), [for (s in body) renameSelfIdentInStmt(s, targetName)], span);
			case SForRange(it, st, en, inc, body, span):
				SForRange(it, renameSelfIdentInExpr(st, targetName), renameSelfIdentInExpr(en, targetName), inc, [for (s in body) renameSelfIdentInStmt(s, targetName)], span);
			case SBlock(body, span):
				SBlock([for (s in body) renameSelfIdentInStmt(s, targetName)], span);
			case SReturn(e, span):
				SReturn(e == null ? null : renameSelfIdentInExpr(e, targetName), span);
			case SThrow(e, span):
				SThrow(renameSelfIdentInExpr(e, targetName), span);
			case SSwitch(subj, arms, def, span):
				SSwitch(
					renameSelfIdentInExpr(subj, targetName),
					[for (a in arms) {pattern: a.pattern, guard: a.guard == null ? null : renameSelfIdentInExpr(a.guard, targetName), body: [for (s in a.body) renameSelfIdentInStmt(s, targetName)]}],
					def == null ? null : [for (s in def) renameSelfIdentInStmt(s, targetName)],
					span
				);
			case STryCatch(tb, en, ct, cb, fb, span):
				STryCatch(
					[for (s in tb) renameSelfIdentInStmt(s, targetName)],
					en,
					ct,
					[for (s in cb) renameSelfIdentInStmt(s, targetName)],
					fb == null ? null : [for (s in fb) renameSelfIdentInStmt(s, targetName)],
					span
				);
			case SBreak(_) | SContinue(_) | SComment(_):
				stmt;
			case SExt(ext):
				switch (ext) {
					case RSLetElse(pat, init, elseBody):
						SExt(RSLetElse(pat, renameSelfIdentInExpr(init, targetName), [for (s in elseBody) renameSelfIdentInStmt(s, targetName)]));
					case RSMatchArmBlock(pat, guard, body):
						SExt(RSMatchArmBlock(pat, guard == null ? null : renameSelfIdentInExpr(guard, targetName), [for (s in body) renameSelfIdentInStmt(s, targetName)]));
					case RSMutAssign(lhs, rhs):
						SExt(RSMutAssign(renameSelfIdentInExpr(lhs, targetName), renameSelfIdentInExpr(rhs, targetName)));
					case RSLoop(body):
						SExt(RSLoop([for (s in body) renameSelfIdentInStmt(s, targetName)]));
					case RSExprTail(e):
						SExt(RSExprTail(renameSelfIdentInExpr(e, targetName)));
					case RSThrowPanic(e):
						SExt(RSThrowPanic(renameSelfIdentInExpr(e, targetName)));
					case RSTryCatchPanic(tb, en, ct, cb):
						SExt(RSTryCatchPanic([for (s in tb) renameSelfIdentInStmt(s, targetName)], en, ct, [for (s in cb) renameSelfIdentInStmt(s, targetName)]));
					case RSTryCatchMultiPanic(tb, catches):
						SExt(RSTryCatchMultiPanic([for (s in tb) renameSelfIdentInStmt(s, targetName)], [for (c in catches) {errName: c.errName, catchType: c.catchType, body: [for (s in c.body) renameSelfIdentInStmt(s, targetName)]}]));
					case RSRecFn(rn, rp, rr, rb):
						SExt(RSRecFn(rn, rp, rr, [for (s in rb) renameSelfIdentInStmt(s, targetName)]));
				}
		};
	}

	static function renameSelfIdentInExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		targetName:String
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (expr.kind) {
			case EIdent("self"): EIdent(targetName);
			case EIdent(_) | ELit(_) | EQualifiedIdent(_, _): expr.kind;
			case EField(recv, name): EField(renameSelfIdentInExpr(recv, targetName), name);
			case EIndex(recv, idx): EIndex(renameSelfIdentInExpr(recv, targetName), renameSelfIdentInExpr(idx, targetName));
			case ECall(target, args):
				var rTarget = switch (target) {
					case TCTMethod(recv, name): TCTMethod(renameSelfIdentInExpr(recv, targetName), name);
					case TCTClosure(callee): TCTClosure(renameSelfIdentInExpr(callee, targetName));
					case _: target;
				};
				ECall(rTarget, [for (a in args) renameSelfIdentInExpr(a, targetName)]);
			case EUnary(op, inner): EUnary(op, renameSelfIdentInExpr(inner, targetName));
			case EBinary(op, l, r): EBinary(op, renameSelfIdentInExpr(l, targetName), renameSelfIdentInExpr(r, targetName));
			case EArrayLit(elems): EArrayLit([for (e in elems) renameSelfIdentInExpr(e, targetName)]);
			case ETupleLit(elems): ETupleLit([for (e in elems) renameSelfIdentInExpr(e, targetName)]);
			case ERecordLit(tn, fields): ERecordLit(tn, [for (f in fields) {name: f.name, value: renameSelfIdentInExpr(f.value, targetName)}]);
			case ECond(c, t, e): ECond(renameSelfIdentInExpr(c, targetName), renameSelfIdentInExpr(t, targetName), renameSelfIdentInExpr(e, targetName));
			case ECast(inner, tt, ck): ECast(renameSelfIdentInExpr(inner, targetName), tt, ck);
			case ELambda(ps, rt, body):
				var rBody = switch (body) {
					case TLBExpr(be): TLBExpr(renameSelfIdentInExpr(be, targetName));
					case TLBBlock(ss): TLBBlock([for (s in ss) renameSelfIdentInStmt(s, targetName)]);
				};
				ELambda(ps, rt, rBody);
			case EBlockExpr(ss, tail):
				EBlockExpr([for (s in ss) renameSelfIdentInStmt(s, targetName)], tail == null ? null : renameSelfIdentInExpr(tail, targetName));
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(m, i): RERef(m, renameSelfIdentInExpr(i, targetName));
					case REDeref(i): REDeref(renameSelfIdentInExpr(i, targetName));
					case REClone(i): REClone(renameSelfIdentInExpr(i, targetName));
					case REMoveClosure(ps, rt, ss): REMoveClosure(ps, rt, [for (s in ss) renameSelfIdentInStmt(s, targetName)]);
					case REBorrowClosure(ps, rt, ss): REBorrowClosure(ps, rt, [for (s in ss) renameSelfIdentInStmt(s, targetName)]);
					case RETryOp(i): RETryOp(renameSelfIdentInExpr(i, targetName));
					case RERcRefCellNew(i): RERcRefCellNew(renameSelfIdentInExpr(i, targetName));
					case REBorrowCall(r, m): REBorrowCall(renameSelfIdentInExpr(r, targetName), m);
					case REVecMacro(es): REVecMacro([for (e in es) renameSelfIdentInExpr(e, targetName)]);
					case RESliceLit(es): RESliceLit([for (e in es) renameSelfIdentInExpr(e, targetName)]);
					case REVecWithCapacity(c): REVecWithCapacity(renameSelfIdentInExpr(c, targetName));
					case REFormatMacro(fmt, es): REFormatMacro(fmt, [for (e in es) renameSelfIdentInExpr(e, targetName)]);
					case REMatchArm(subj, arms): REMatchArm(renameSelfIdentInExpr(subj, targetName), [for (a in arms) {pat: a.pat, guard: a.guard == null ? null : renameSelfIdentInExpr(a.guard, targetName), value: renameSelfIdentInExpr(a.value, targetName)}]);
					case REIfExpr(c, t, e): REIfExpr(renameSelfIdentInExpr(c, targetName), renameSelfIdentInExpr(t, targetName), renameSelfIdentInExpr(e, targetName));
					case REStructLit(tn, fs, sp): REStructLit(tn, [for (f in fs) {name: f.name, value: renameSelfIdentInExpr(f.value, targetName)}], sp == null ? null : renameSelfIdentInExpr(sp, targetName));
					case REPathCall(segs, es): REPathCall(segs, [for (e in es) renameSelfIdentInExpr(e, targetName)]);
					case REUnsafe(ss): REUnsafe([for (s in ss) renameSelfIdentInStmt(s, targetName)]);
					case REBoxNew(i): REBoxNew(renameSelfIdentInExpr(i, targetName));
					case REStructEnumMatch(subj, arms): REStructEnumMatch(renameSelfIdentInExpr(subj, targetName), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: renameSelfIdentInExpr(a.value, targetName)}]);
					case REStaticMutexGet(_): ext;
					case REStaticMutexSet(n, v): REStaticMutexSet(n, renameSelfIdentInExpr(v, targetName));
					case REBlockUnit(ss): REBlockUnit([for (s in ss) renameSelfIdentInStmt(s, targetName)]);
				});
		};
		return CoreAst.mkExpr(kind, expr.ty, expr.span);
	}

	public static function lowerTypeParams(
		params:Array<IrTypeParamInfo>,
		ctx:RustLowerDeclCtx
	):Array<TTypeParam<RustTyExt>> {
		var out:Array<TTypeParam<RustTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var bounds:Array<TType<RustTyExt>> = [];
			var bi = 0;
			while (bi < p.constraints.length) {
				bounds.push(ctx.lowerType(p.constraints[bi]));
				bi = bi + 1;
			}
			out.push({
				name: p.name,
				bounds: bounds
			});
			i = i + 1;
		}
		return out;
	}


	static function isTopLevelStaticNamespace(cls:IrClassDecl):Bool {
		if (cls.ctor != null || cls.superClass != null || cls.interfaces.length > 0 || cls.fields.length > 0) {
			return false;
		}
		if (cls.statics.length == 0) {
			return false;
		}
		var sawTopLevel = false;
		for (sf in cls.statics) {
			if (sf.isExtern) continue;
			switch (sf.kind) {
				case IFKMethod(_):
					if (hasMeta(sf.meta, ":topLevel") || hasMeta(sf.meta, ":free")) {
						sawTopLevel = true;
					} else {
						return false;
					}
				case IFKVar(_, _):
					return false;
			}
		}
		return sawTopLevel;
	}

	static function lowerTopLevelClass(
		cls:IrClassDecl,
		ctx:RustLowerDeclCtx
	):Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < cls.statics.length) {
			var sf = cls.statics[i];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(_, _):
						out.push(lowerStaticVarDecl(null, sf, ctx));
					case IFKMethod(func):
						var fnTps = collectFuncTypeParams(func, [], ctx);
						out.push(DFunc(lowerFunc(sf.name, func, fieldVisibility(sf), true, sf.isOverride, fnTps, ctx, sf.meta)));
				}
			}
			i = i + 1;
		}
		return out;
	}

	static function lowerTestSuite(
		cls:IrClassDecl,
		ctx:RustLowerDeclCtx
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var helpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var staticHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var cases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];

		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKMethod(func):
						var isTest = hasMeta(f.meta, ":test");
						var returnsResult = isResultType(func.retTy);
						var role = TestLoweringPass.classifyTestClassMember(isTest, f.isStatic, f.isPublic, returnsResult);
						switch (role) {
							case TMRTestCase(rr):
								var body = func.body != null ? ctx.lowerStmts(func.body) : [];
								cases.push({
									suiteName: cls.name,
									name: sanitizeRustIdent(f.name),
									returnsResult: rr,
									body: body,
									span: f.span
								});
							case TMRStaticHelper:
								staticHelpers.push(lowerFunc(f.name, func, TVPrivate, true, false, [], ctx));
							case TMRPrivateHelper:
								helpers.push(lowerFunc(f.name, func, TVPrivate, false, false, [], ctx));
							case TMRInvalidPublicMember(_):
						}
					case IFKVar(_, _):
				}
			}
			fi = fi + 1;
		}

		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKMethod(func):
						var isTest = hasMeta(sf.meta, ":test");
						var returnsResult = isResultType(func.retTy);
						var role = TestLoweringPass.classifyTestClassMember(isTest, true, sf.isPublic, returnsResult);
						switch (role) {
							case TMRTestCase(rr):
								var body = func.body != null ? ctx.lowerStmts(func.body) : [];
								cases.push({
									suiteName: cls.name,
									name: sanitizeRustIdent(sf.name),
									returnsResult: rr,
									body: body,
									span: sf.span
								});
							case TMRStaticHelper:
								staticHelpers.push(lowerFunc(sf.name, func, TVPrivate, true, false, [], ctx));
							case TMRPrivateHelper:
								helpers.push(lowerFunc(sf.name, func, TVPrivate, false, false, [], ctx));
							case TMRInvalidPublicMember(_):
						}
					case IFKVar(_, _):
				}
			}
			si = si + 1;
		}

		return DTestSuite(cls.name, helpers, staticHelpers, cases, cls.span);
	}

	static function lowerStaticVarDecl(
		ownerName:Null<String>,
		field:IrField,
		ctx:RustLowerDeclCtx
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var ty = ctx.lowerType(field.ty);
		var isNullInit = field.init != null && switch (field.init.kind) {
			case EConst(ICNull): true;
			case _: false;
		};
		var isHandleStatic = ctx.isHandleClassType != null && ctx.isHandleClassType(field.ty);
		if (isHandleStatic) {
			var innerTy = switch (ty) {
				case TTyNullable(inner): inner;
				case _: ty;
			};
			var alreadyRc = switch (innerTy) {
				case TTyExt(RTRcRefCell(_)): true;
				case _: false;
			};
			var rcTy:TType<RustTyExt> = alreadyRc ? innerTy : TTyExt(RTRcRefCell(innerTy));
			ty = (isNullInit || (switch (ty) { case TTyNullable(_): true; case _: false; }))
				? CoreAst.nullableType(rcTy)
				: rcTy;
		} else if (isNullInit && !(switch (ty) { case TTyNullable(_): true; case _: false; })) {
			ty = CoreAst.nullableType(ty);
		}
		var initExpr = field.init != null
			? ctx.lowerExpr(field.init)
			: CoreAst.mkExpr(EExt(REPathCall(["Default", "default"], [])), ty, field.span);
		if (isHandleStatic && !isNullInit) {
			var initAlreadyRc = initExpr.ty != null && switch (initExpr.ty) {
				case TTyExt(RTRcRefCell(_)): true;
				case _: false;
			};
			if (!initAlreadyRc) {
				initExpr = CoreAst.mkExpr(EExt(RERcRefCellNew(initExpr)), ty, field.span);
			}
		}
		var isConstOrFinal = field.isFinal || field.isInline || switch (field.kind) {
			case IFKVar(isFinal, isConst): isFinal || isConst;
			case IFKMethod(_): true;
		};
		var mode = ctx.staticMode != null
			? ctx.staticMode
			: (isHandleStatic ? RSMThreadAffine : (isConstOrFinal ? RSMImmutableLazy : RSMThreadSafeShared));
		var staticName = ownerName != null ? RustImports.toScreamingSnakeCase(ownerName) + "_" + RustImports.toScreamingSnakeCase(field.name) : RustImports.toScreamingSnakeCase(field.name);
		return DExt(RDStaticLazyLock(staticName, ty, initExpr, mode, null));
	}

	static function lowerParam(
		arg:IrVar,
		ctx:RustLowerDeclCtx
	):TParam<RustTyExt> {
		var pTy = ctx.lowerParamType != null ? ctx.lowerParamType(arg.ty) : ctx.lowerType(arg.ty);
		if (arg.isInout) {
			var alreadyMutRef = switch (pTy) {
				case TTyExt(RTRef(true, _, _)): true;
				case _: false;
			};
			if (!alreadyMutRef) {
				pTy = TTyExt(RTRef(true, null, pTy));
			}
		}
		return {
			name: RustImports.toSnakeCase(arg.name),
			label: null,
			ty: pTy,
			isMutable: arg.isInout ? false : arg.isMutable,
			isOptional: arg.isOptional == true || arg.defaultExpr != null,
			isInout: arg.isInout,
			defaultExpr: arg.defaultExpr,
			span: arg.span
		};
	}

	static function collectTypeParamNames(params:Array<IrTypeParamInfo>):Array<String> {
		var out:Array<String> = [];
		for (p in params) {
			if (out.indexOf(p.name) < 0) {
				out.push(p.name);
			}
		}
		return out;
	}

	static function collectInterfaceMethodNames(interfaces:Array<IrType>, ctx:RustLowerDeclCtx):Array<String> {
		var out:Array<String> = [];
		if (ctx.getInterfaceMethodNames == null) {
			return out;
		}
		for (ifaceTy in interfaces) {
			var ifaceFull = switch (ifaceTy) {
				case TInterface(fullName, _): fullName;
				case TClass(fullName, _): fullName;
				case _: "";
			};
			if (ifaceFull.length > 0) {
				for (m in ctx.getInterfaceMethodNames(ifaceFull)) {
					if (out.indexOf(m) < 0) {
						out.push(m);
					}
				}
			}
		}
		return out;
	}

	static function collectFuncTypeParams(
		func:IrFunc,
		enclosing:Array<String>,
		ctx:RustLowerDeclCtx
	):Array<TTypeParam<RustTyExt>> {
		var found:Array<String> = [];
		var out:Array<TTypeParam<RustTyExt>> = [];
		for (a in func.args) {
			collectTypeParamsInType(a.ty, enclosing, found, out, ctx);
		}
		collectTypeParamsInType(func.retTy, enclosing, found, out, ctx);
		return out;
	}

	static function collectTypeParamsInType(
		ty:Null<IrType>,
		enclosing:Array<String>,
		found:Array<String>,
		out:Array<TTypeParam<RustTyExt>>,
		ctx:RustLowerDeclCtx
	):Void {
		if (ty == null) {
			return;
		}
		switch (ty) {
			case TParam(info):
				if (enclosing.indexOf(info.name) < 0 && found.indexOf(info.name) < 0) {
					found.push(info.name);
					var bounds:Array<TType<RustTyExt>> = [];
					for (c in info.constraints) {
						bounds.push(ctx.lowerType(c));
					}
					out.push({name: info.name, bounds: bounds});
				}
			case TClass(_, params) | TInterface(_, params) | TEnum(_, params):
				for (p in params) {
					collectTypeParamsInType(p, enclosing, found, out, ctx);
				}
			case TAbstract(_, params, underlying):
				for (p in params) {
					collectTypeParamsInType(p, enclosing, found, out, ctx);
				}
				if (params.length == 0) {
					collectTypeParamsInType(underlying, enclosing, found, out, ctx);
				}
			case TTypedef(_, _, params, target):
				for (p in params) {
					collectTypeParamsInType(p, enclosing, found, out, ctx);
				}
				if (params.length == 0) {
					collectTypeParamsInType(target, enclosing, found, out, ctx);
				}
			case TFn(args, ret):
				for (a in args) {
					collectTypeParamsInType(a.ty, enclosing, found, out, ctx);
				}
				collectTypeParamsInType(ret, enclosing, found, out, ctx);
			case TNull(inner) | TTypeRef(inner):
				collectTypeParamsInType(inner, enclosing, found, out, ctx);
			case TAnon(_, fields):
				for (f in fields) {
					collectTypeParamsInType(f.ty, enclosing, found, out, ctx);
				}
			case _:
		}
	}

	static function collectTypeParamsInExpr(
		expr:IrExpr,
		enclosing:Array<String>,
		found:Array<String>,
		out:Array<TTypeParam<RustTyExt>>,
		ctx:RustLowerDeclCtx
	):Void {
		collectTypeParamsInType(expr.ty, enclosing, found, out, ctx);
		switch (expr.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
			case EBinOp(_, lhs, rhs):
				collectTypeParamsInExpr(lhs, enclosing, found, out, ctx);
				collectTypeParamsInExpr(rhs, enclosing, found, out, ctx);
			case EUnOp(_, _, operand):
				collectTypeParamsInExpr(operand, enclosing, found, out, ctx);
			case EField(target, _, _):
				collectTypeParamsInExpr(target, enclosing, found, out, ctx);
			case EArray(target, index):
				collectTypeParamsInExpr(target, enclosing, found, out, ctx);
				collectTypeParamsInExpr(index, enclosing, found, out, ctx);
			case ECall(callee, args):
				collectTypeParamsInExpr(callee, enclosing, found, out, ctx);
				for (a in args) {
					collectTypeParamsInExpr(a, enclosing, found, out, ctx);
				}
			case ENew(_, typeParams, args):
				for (tp in typeParams) {
					collectTypeParamsInType(tp, enclosing, found, out, ctx);
				}
				for (a in args) {
					collectTypeParamsInExpr(a, enclosing, found, out, ctx);
				}
			case EVar(v, init):
				collectTypeParamsInType(v.ty, enclosing, found, out, ctx);
				if (init != null) {
					collectTypeParamsInExpr(init, enclosing, found, out, ctx);
				}
			case EBlock(stmts):
				for (s in stmts) {
					collectTypeParamsInExpr(s, enclosing, found, out, ctx);
				}
			case EIf(cond, thenB, elseB):
				collectTypeParamsInExpr(cond, enclosing, found, out, ctx);
				collectTypeParamsInExpr(thenB, enclosing, found, out, ctx);
				if (elseB != null) {
					collectTypeParamsInExpr(elseB, enclosing, found, out, ctx);
				}
			case EWhile(cond, body, _):
				collectTypeParamsInExpr(cond, enclosing, found, out, ctx);
				collectTypeParamsInExpr(body, enclosing, found, out, ctx);
			case ERangeFor(_, s, e, body):
				collectTypeParamsInExpr(s, enclosing, found, out, ctx);
				collectTypeParamsInExpr(e, enclosing, found, out, ctx);
				collectTypeParamsInExpr(body, enclosing, found, out, ctx);
			case EReturn(val):
				if (val != null) {
					collectTypeParamsInExpr(val, enclosing, found, out, ctx);
				}
			case ECast(inner, targetTy, _):
				collectTypeParamsInExpr(inner, enclosing, found, out, ctx);
				collectTypeParamsInType(targetTy, enclosing, found, out, ctx);
			case EMeta(_, inner):
				collectTypeParamsInExpr(inner, enclosing, found, out, ctx);
			case EArrayDecl(elems):
				for (el in elems) {
					collectTypeParamsInExpr(el, enclosing, found, out, ctx);
				}
			case EObjectDecl(_, fields):
				for (f in fields) {
					collectTypeParamsInExpr(f.expr, enclosing, found, out, ctx);
				}
			case ESwitch(subj, cases, def, _):
				collectTypeParamsInExpr(subj, enclosing, found, out, ctx);
				for (c in cases) {
					collectTypeParamsInExpr(c.body, enclosing, found, out, ctx);
				}
				if (def != null) {
					collectTypeParamsInExpr(def, enclosing, found, out, ctx);
				}
			case ETry(body, catches):
				collectTypeParamsInExpr(body, enclosing, found, out, ctx);
				for (c in catches) {
					collectTypeParamsInExpr(c.body, enclosing, found, out, ctx);
				}
			case EThrow(val):
				collectTypeParamsInExpr(val, enclosing, found, out, ctx);
			case EFunction(fn):
				for (a in fn.args) {
					collectTypeParamsInType(a.ty, enclosing, found, out, ctx);
				}
				collectTypeParamsInType(fn.retTy, enclosing, found, out, ctx);
				if (fn.body != null) {
					collectTypeParamsInExpr(fn.body, enclosing, found, out, ctx);
				}
			case EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				collectTypeParamsInExpr(inner, enclosing, found, out, ctx);
		}
	}

	static function methodsReturnTypeParamField(
		methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		tpName:String
	):Bool {
		for (m in methods) {
			if (m.isStatic || m.body == null) {
				continue;
			}
			var retMatches = switch (m.retType) {
				case TTyParam(n): n == tpName;
				case TTyNamed(_, n, _): n == tpName;
				case _: false;
			};
			if (!retMatches) {
				continue;
			}
			for (s in m.body) {
				switch (s) {
					case SReturn(val, _) if (val != null):
						switch (val.kind) {
							case EField(recv, _):
								switch (recv.kind) {
									case EIdent("self"): return true;
									case _:
								}
							case _:
						}
					case _:
				}
			}
		}
		return false;
	}

	static function rewriteMethodsCloneTypeParamReturn(
		methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		tpName:String
	):Void {
		for (m in methods) {
			if (m.isStatic || m.body == null) {
				continue;
			}
			var retMatches = switch (m.retType) {
				case TTyParam(n): n == tpName;
				case TTyNamed(_, n, _): n == tpName;
				case _: false;
			};
			if (!retMatches) {
				continue;
			}
			var i = 0;
			while (i < m.body.length) {
				switch (m.body[i]) {
					case SReturn(val, sp) if (val != null):
						switch (val.kind) {
							case EField(recv, _):
								switch (recv.kind) {
									case EIdent("self"):
										m.body[i] = SReturn(CoreAst.mkExpr(EExt(REClone(val)), val.ty, sp), sp);
									case _:
								}
							case _:
						}
					case _:
				}
				i++;
			}
		}
	}

	public static function isPureComputedProperty(cls:IrClassDecl, cf:IrField):Bool {
		if (cf.init != null) return false;
		var getterName = "get_" + cf.name;
		var setterName = "set_" + cf.name;
		var hasGetter = false;
		for (f in cls.fields) {
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKMethod(_):
						if (f.name == getterName) hasGetter = true;
						if (f.name == setterName) return false;
					case _:
				}
			}
		}
		if (!hasGetter) return false;
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(func) if (func.body != null && exprAssignsThisField(func.body, cf.name)):
					return false;
				case _:
			}
		}
		for (f in cls.fields) {
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKMethod(func) if (func.body != null):
						if (f.name == getterName) {
							if (exprReferencesThisField(func.body, cf.name)) return false;
						} else {
							if (exprAssignsThisField(func.body, cf.name)) return false;
						}
					case _:
				}
			}
		}
		return true;
	}

	static function exprReferencesThisField(expr:IrExpr, fieldName:String):Bool {
		if (expr == null) return false;
		return switch (expr.kind) {
			case EField(t, name, false):
				(isThisExpr(t) && name == fieldName) || exprReferencesThisField(t, fieldName);
			case EBlock(stmts):
				var hit = false;
				for (s in stmts) if (exprReferencesThisField(s, fieldName)) { hit = true; break; }
				hit;
			case EBinOp(_, l, r):
				exprReferencesThisField(l, fieldName) || exprReferencesThisField(r, fieldName);
			case EUnOp(_, _, op):
				exprReferencesThisField(op, fieldName);
			case EIf(c, t, e):
				exprReferencesThisField(c, fieldName) || exprReferencesThisField(t, fieldName) || (e != null && exprReferencesThisField(e, fieldName));
			case EWhile(c, b, _):
				exprReferencesThisField(c, fieldName) || exprReferencesThisField(b, fieldName);
			case ERangeFor(_, s, e, b):
				exprReferencesThisField(s, fieldName) || exprReferencesThisField(e, fieldName) || exprReferencesThisField(b, fieldName);
			case ESwitch(subj, cases, def, _):
				var hit = exprReferencesThisField(subj, fieldName) || (def != null && exprReferencesThisField(def, fieldName));
				if (!hit) for (c in cases) if (exprReferencesThisField(c.body, fieldName)) { hit = true; break; }
				hit;
			case ETry(b, catches):
				var hit = exprReferencesThisField(b, fieldName);
				if (!hit) for (c in catches) if (exprReferencesThisField(c.body, fieldName)) { hit = true; break; }
				hit;
			case EReturn(v):
				v != null && exprReferencesThisField(v, fieldName);
			case EThrow(v):
				exprReferencesThisField(v, fieldName);
			case EVar(_, init):
				init != null && exprReferencesThisField(init, fieldName);
			case ECall(callee, args):
				var hit = exprReferencesThisField(callee, fieldName);
				if (!hit) for (a in args) if (exprReferencesThisField(a, fieldName)) { hit = true; break; }
				hit;
			case ENew(_, _, args):
				var hit = false;
				for (a in args) if (exprReferencesThisField(a, fieldName)) { hit = true; break; }
				hit;
			case EArray(a, i):
				exprReferencesThisField(a, fieldName) || exprReferencesThisField(i, fieldName);
			case EArrayDecl(elems):
				var hit = false;
				for (el in elems) if (exprReferencesThisField(el, fieldName)) { hit = true; break; }
				hit;
			case EObjectDecl(_, fields):
				var hit = false;
				for (fld in fields) if (exprReferencesThisField(fld.expr, fieldName)) { hit = true; break; }
				hit;
			case ECast(inner, _, _):
				exprReferencesThisField(inner, fieldName);
			case EMeta(_, inner):
				exprReferencesThisField(inner, fieldName);
			case _:
				false;
		};
	}

	static function isThisFieldExpr(expr:IrExpr, fieldName:String):Bool {
		if (expr == null) return false;
		return switch (expr.kind) {
			case EField(t, name, false): isThisExpr(t) && name == fieldName;
			case EMeta(_, inner): isThisFieldExpr(inner, fieldName);
			case _: false;
		};
	}

	static function exprAssignsThisField(expr:IrExpr, fieldName:String):Bool {
		if (expr == null) return false;
		return switch (expr.kind) {
			case EBinOp(BOAssign | BOAssignOp(_), l, r):
				isThisFieldExpr(l, fieldName) || exprAssignsThisField(l, fieldName) || exprAssignsThisField(r, fieldName);
			case EUnOp(UOIncrement | UODecrement, _, op):
				isThisFieldExpr(op, fieldName) || exprAssignsThisField(op, fieldName);
			case EBinOp(_, l, r):
				exprAssignsThisField(l, fieldName) || exprAssignsThisField(r, fieldName);
			case EUnOp(_, _, op):
				exprAssignsThisField(op, fieldName);
			case EBlock(stmts):
				var hit = false;
				for (st in stmts) if (exprAssignsThisField(st, fieldName)) { hit = true; break; }
				hit;
			case EIf(c, t, e):
				exprAssignsThisField(c, fieldName) || exprAssignsThisField(t, fieldName) || (e != null && exprAssignsThisField(e, fieldName));
			case EWhile(c, b, _):
				exprAssignsThisField(c, fieldName) || exprAssignsThisField(b, fieldName);
			case ERangeFor(_, st, e, b):
				exprAssignsThisField(st, fieldName) || exprAssignsThisField(e, fieldName) || exprAssignsThisField(b, fieldName);
			case ESwitch(subj, cases, def, _):
				var hit = exprAssignsThisField(subj, fieldName) || (def != null && exprAssignsThisField(def, fieldName));
				if (!hit) for (c in cases) if (exprAssignsThisField(c.body, fieldName)) { hit = true; break; }
				hit;
			case ETry(b, catches):
				var hit = exprAssignsThisField(b, fieldName);
				if (!hit) for (c in catches) if (exprAssignsThisField(c.body, fieldName)) { hit = true; break; }
				hit;
			case EReturn(v):
				v != null && exprAssignsThisField(v, fieldName);
			case EThrow(v):
				exprAssignsThisField(v, fieldName);
			case EVar(_, init):
				init != null && exprAssignsThisField(init, fieldName);
			case ECall(callee, args):
				var hit = exprAssignsThisField(callee, fieldName);
				if (!hit) for (a in args) if (exprAssignsThisField(a, fieldName)) { hit = true; break; }
				hit;
			case ENew(_, _, args):
				var hit = false;
				for (a in args) if (exprAssignsThisField(a, fieldName)) { hit = true; break; }
				hit;
			case EArray(a, i):
				exprAssignsThisField(a, fieldName) || exprAssignsThisField(i, fieldName);
			case EArrayDecl(elems):
				var hit = false;
				for (el in elems) if (exprAssignsThisField(el, fieldName)) { hit = true; break; }
				hit;
			case EObjectDecl(_, fields):
				var hit = false;
				for (fld in fields) if (exprAssignsThisField(fld.expr, fieldName)) { hit = true; break; }
				hit;
			case ECast(inner, _, _):
				exprAssignsThisField(inner, fieldName);
			case EMeta(_, inner):
				exprAssignsThisField(inner, fieldName);
			case _:
				false;
		};
	}

	static function isThisExpr(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EConst(ICThis): true;
			case ELocal(v): v.name == "this";
			case EMeta(_, inner): isThisExpr(inner);
			case _: false;
		};
	}

	static function bodyMutatesSelf(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case EBinOp(BOAssign, lhs, rhs) | EBinOp(BOAssignOp(_), lhs, rhs):
				var targetIsThisField = switch (lhs.kind) {
					case EField(t, _, false):
						isThisExpr(t);
					case _: false;
				};
				targetIsThisField || bodyMutatesSelf(rhs);
			case EBlock(stmts):
				var hit = false;
				for (s in stmts) {
					if (bodyMutatesSelf(s)) {
						hit = true;
						break;
					}
				}
				hit;
			case EIf(c, t, e):
				bodyMutatesSelf(c) || bodyMutatesSelf(t) || (e != null && bodyMutatesSelf(e));
			case EWhile(c, b, _):
				bodyMutatesSelf(c) || bodyMutatesSelf(b);
			case ERangeFor(_, s, e, b):
				bodyMutatesSelf(s) || bodyMutatesSelf(e) || bodyMutatesSelf(b);
			case ESwitch(subj, cases, def, _):
				var hit = bodyMutatesSelf(subj) || (def != null && bodyMutatesSelf(def));
				if (!hit) {
					for (c in cases) {
						if (bodyMutatesSelf(c.body)) {
							hit = true;
							break;
						}
					}
				}
				hit;
			case ETry(b, catches):
				var hit = bodyMutatesSelf(b);
				if (!hit) {
					for (c in catches) {
						if (bodyMutatesSelf(c.body)) {
							hit = true;
							break;
						}
					}
				}
				hit;
			case EMeta(_, inner):
				bodyMutatesSelf(inner);
			case _:
				false;
		};
	}

	static function declVisibility(metaFlags:Int):TVisibility {
		return IrTypeUtil.hasFlag(metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
	}

	static function fieldVisibility(field:IrField):TVisibility {
		return field.isPublic ? TVPublic : TVPrivate;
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

	static function isResultType(ty:IrType):Bool {
		return switch (ty) {
			case TEnum(fullName, _):
				fullName == "std.Result" || fullName == "Result" || fullName == "BoringResult";
			case _:
				false;
		};
	}

	static function isDirectSelfRef(enumFullName:String, ty:IrType):Bool {
		return switch (ty) {
			case TEnum(fullName, _):
				fullName == enumFullName;
			case _:
				false;
		};
	}

	static function containsDynType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyNamed(_, localName, typeArgs):
				if (StringTools.startsWith(localName, "dyn ") || localName == "VmHostFn" || StringTools.endsWith(localName, "::VmHostFn")) {
					true;
				} else {
					var found = false;
					for (a in typeArgs) {
						if (containsDynType(a)) {
							found = true;
							break;
						}
					}
					found;
				}
			case TTyNullable(inner):
				containsDynType(inner);
			case TTyArray(elem, _):
				containsDynType(elem);
			case TTyTuple(elems):
				var found = false;
				for (e in elems) {
					if (containsDynType(e)) {
						found = true;
						break;
					}
				}
				found;
			case TTyFn(_, _):
				true;
			case TTyResult(ok, err):
				containsDynType(ok) || containsDynType(err);
			case TTyExt(ext):
				switch (ext) {
					case RTRef(_, _, inner) | RTBox(inner) | RTRcRefCell(inner) | RTArcMutex(inner) | RTSlice(_, inner):
						containsDynType(inner);
					case RTNamedWithLifetime(_, _, args):
						var found = false;
						for (a in args) {
							if (containsDynType(a)) {
								found = true;
								break;
							}
						}
						found;
				}
			case _:
				false;
		};
	}

	static function sanitizeRustIdent(name:String):String {
		var out = "";
		var i = 0;
		while (i < name.length) {
			var c = name.charCodeAt(i);
			var ok = (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;
			out = out + (ok ? name.charAt(i) : "_");
			i = i + 1;
		}
		return out;
	}
}

package brbr.targets.kotlin.lower;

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
	?isSealedEnum:String->Bool
}

/**
 * Lowers structured BIR control-flow expressions, statements, and module
 * declarations into the two-layer Kotlin Target AST (`TFile` / `TDecl` /
 * `TStmt` / `ELambda`). Performs zero string emission.
 */
class KotlinLowerControlAndDecl {
	public static function lowerModule(
		mod:IrModule,
		outputPath:String,
		isTest:Bool,
		ctx:KotlinLowerCtx
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var effectiveCtx = ctx;
		if (ctx.isSealedEnum == null) {
			var sealedNames = collectSealedEnums(mod);
			effectiveCtx = {
				lowerType: ctx.lowerType,
				lowerExpr: ctx.lowerExpr,
				ownership: ctx.ownership,
				isSealedEnum: function(fullName:String):Bool {
					var idx = 0;
					while (idx < sealedNames.length) {
						if (sealedNames[idx] == fullName) {
							return true;
						}
						idx = idx + 1;
					}
					return false;
				}
			};
		}
		var decls = new Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var packName = extractPackageName(mod.name);
		if (packName != null) {
			decls.push(DExt(KDPackageHeader(packName)));
		}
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
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(isFinalField, isConstField):
						fields.push(lowerField(f, isFinalField, isConstField, false, ctx));
					case IFKMethod(func):
						methods.push(lowerMethod(f, func, false, ctx));
				}
			}
			fi = fi + 1;
		}
		var statics = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var staticMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(isFinalStatic, isConstStatic):
						statics.push(lowerField(sf, isFinalStatic, isConstStatic, true, ctx));
					case IFKMethod(func):
						staticMethods.push(lowerMethod(sf, func, true, ctx));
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
		return [
			DClass({
				fullName: cls.fullName,
				name: KotlinNameEscape.escape(cls.name),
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
							isReadOnly: isFinalField || isConstField || f.isFinal
						});
					case IFKMethod(func):
						methods.push(lowerMethod(f, func, false, ctx));
				}
			}
			fi = fi + 1;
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
				SThrow(ctx.lowerExpr(value), expr.span);
			case EReturn(value):
				SReturn(value != null ? ctx.lowerExpr(value) : null, expr.span);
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
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var i = 0;
		while (i < stmts.length) {
			out.push(lowerStmt(stmts[i], ctx));
			i = i + 1;
		}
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

	public static function lowerSwitch(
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
		var arms = new Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var pat = if (isSealed) {
				lowerSealedSwitchPatterns(enumLocalName, c.values, ctx);
			} else {
				lowerCoreSwitchPatterns(c.values, ctx);
			};
			arms.push({
				pattern: pat,
				guard: null,
				body: lowerBlockStmts(c.body, ctx)
			});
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
			var catchTy:Null<TType<KotlinTyExt>> = isUntypedCatch(c.local.ty) ? null : ctx.lowerType(c.local.ty);
			return STryCatch(tryStmts, KotlinNameEscape.escape(c.local.name), catchTy, lowerBlockStmts(c.body, ctx), null, span);
		}
		var errName = KotlinNameEscape.escape(catches[0].local.name);
		var errRef = CoreAst.mkExpr(EIdent(errName), ctx.lowerType(catches[0].local.ty), span);
		var chain:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [SThrow(errRef, span)];
		var i = catches.length - 1;
		while (i >= 0) {
			var c = catches[i];
			var localName = KotlinNameEscape.escape(c.local.name);
			var bodyStmts = lowerBlockStmts(c.body, ctx);
			var catchTy = ctx.lowerType(c.local.ty);
			if (localName != errName) {
				var boundInit = CoreAst.mkExpr(EIdent(errName), catchTy, c.span);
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
			i = i - 1;
		}
		return STryCatch(tryStmts, errName, null, chain, null, span);
	}

	public static function lowerFunctionExpr(
		func:IrFunc,
		exprTy:IrType,
		span:IrSpan,
		ctx:KotlinLowerCtx
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var params = lowerParams(func.args, ctx);
		var retTy = ctx.lowerType(func.retTy);
		var bodyStmts = func.body != null ? lowerBlockStmts(func.body, ctx) : [];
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
			visibility: f.isPublic ? TVPublic : TVPrivate,
			mutability: mutability,
			isStatic: isStatic,
			init: f.init != null ? ctx.lowerExpr(f.init) : null,
			span: f.span
		};
	}

	static function lowerMethod(
		f:IrField,
		func:IrFunc,
		isStatic:Bool,
		ctx:KotlinLowerCtx
	):TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return {
			name: KotlinNameEscape.escape(f.name),
			visibility: f.isPublic ? TVPublic : TVPrivate,
			typeParams: [],
			params: lowerParams(func.args, ctx),
			retType: ctx.lowerType(func.retTy),
			body: func.body != null ? lowerBlockStmts(func.body, ctx) : null,
			isStatic: isStatic,
			isAsync: false,
			isOverride: f.isOverride,
			span: f.span
		};
	}

	static function lowerParams(
		args:Array<IrVar>,
		ctx:KotlinLowerCtx
	):Array<TParam<KotlinTyExt>> {
		var out = new Array<TParam<KotlinTyExt>>();
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			out.push({
				name: KotlinNameEscape.escape(a.name),
				label: null,
				ty: ctx.lowerType(a.ty),
				isMutable: a.isMutable,
				isOptional: false,
				isInout: a.isInout,
				span: a.span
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
}

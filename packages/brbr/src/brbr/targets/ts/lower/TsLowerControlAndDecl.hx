package brbr.targets.ts.lower;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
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
import brbr.ir.IrView;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.passes.TestLoweringPass;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsDeclExt;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;

/**
 * Decoupled callback bundle for lowering BIR control flow and declarations
 * into the TypeScript two-layer Target AST without circular imports on
 * TsLowerType or TsLowerExpr.
 */
typedef TsLowerCtx = {
	lowerType:IrType->TType<TsTyExt>,
	lowerExpr:IrExpr->TExpr<TsStmtExt, TsExprExt, TsTyExt>,
	lowerBlockStmts:IrExpr->Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
	ownership:SymbolOwnershipTable,
	view:IrView
}

typedef TsNameRename = {
	oldName:String,
	newName:String
}

/**
 * Lowers structured BIR control-flow nodes and module declarations into the
 * TypeScript two-layer Target AST (`TFile`, `TDecl`, `TStmt`, `ELambda`).
 */
class TsLowerControlAndDecl {
	public static function lowerModule(
		mod:IrModule,
		outputPath:String,
		isTest:Bool,
		ctx:TsLowerCtx
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var decls:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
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
		ctx:TsLowerCtx
	):TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var route = EmitPlanBuilder.routeFor(plan, mod.name);
		var outPath = route != null ? route.outputRelPath : mod.name + ".ts";
		var isTest = route != null ? route.isTest : false;
		return lowerModule(mod, outPath, isTest, ctx);
	}

	public static function lowerTypeDecl(
		decl:IrTypeDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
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
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		if (hasMeta(cls.meta, ":test")) {
			return [lowerTestSuite(cls, ctx)];
		}
		if (cls.classKind == CKTopLevel) {
			return lowerTopLevelClass(cls, ctx);
		}

		var fields:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var methods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(_, _):
						fields.push(lowerField(f, false, ctx));
					case IFKMethod(func):
						methods.push(lowerFunc(f.name, func, fieldVisibility(f), false, f.isOverride, ctx, cls.typeParams));
				}
			}
			fi = fi + 1;
		}

		var statics:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var staticMethods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKVar(_, _):
						statics.push(lowerField(sf, true, ctx));
					case IFKMethod(func):
						staticMethods.push(lowerFunc(sf.name, func, fieldVisibility(sf), true, false, ctx));
				}
			}
			si = si + 1;
		}

		var loweredCtor:Null<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = null;
		if (cls.ctor != null && !cls.ctor.isExtern) {
			switch (cls.ctor.kind) {
				case IFKMethod(ctorFunc):
					loweredCtor = lowerFunc("constructor", ctorFunc, TVPublic, false, false, ctx);
				case IFKVar(_, _):
			}
		}

		var superType:Null<TType<TsTyExt>> = cls.superClass != null ? ctx.lowerType(cls.superClass) : null;
		var interfaces:Array<TType<TsTyExt>> = [];
		var ii = 0;
		while (ii < cls.interfaces.length) {
			interfaces.push(ctx.lowerType(cls.interfaces[ii]));
			ii = ii + 1;
		}

		var structDecl:TStructDecl<TsStmtExt, TsExprExt, TsTyExt> = {
			fullName: cls.fullName,
			name: cls.name,
			visibility: declVisibility(cls.metaFlags),
			isValueType: IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE),
			isDataClass: IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS),
			isFinal: IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.FINAL),
			typeParams: lowerTypeParams(cls.typeParams, ctx),
			superType: superType,
			interfaces: interfaces,
			ctor: loweredCtor,
			fields: fields,
			methods: methods,
			statics: statics,
			staticMethods: staticMethods,
			span: cls.span
		};
		return [DExt(TDExportModifier(false, DClass(structDecl)))];
	}

	static function lowerTopLevelClass(
		cls:IrClassDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [];
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
			if (!sf.isExtern) {
				switch (sf.kind) {
					case IFKMethod(func):
						var fn = lowerFunc(sf.name, func, TVPublic, false, false, ctx);
						out.push(DExt(TDExportModifier(false, DFunc(fn))));
					case IFKVar(_, _):
						var field = lowerField(sf, false, ctx);
						out.push(DExt(TDExportModifier(false, DConst(field))));
				}
			}
			si = si + 1;
		}
		return out;
	}

	public static function lowerInterface(
		iface:IrClassDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var fields:Array<{name:String, ty:TType<TsTyExt>, isReadOnly:Bool}> = [];
		var methods:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var fi = 0;
		while (fi < iface.fields.length) {
			var f = iface.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(isFinal, isConst):
						fields.push({
							name: f.name,
							ty: ctx.lowerType(f.ty),
							isReadOnly: isFinal || isConst || f.isFinal
						});
					case IFKMethod(func):
						methods.push(lowerFunc(f.name, func, fieldVisibility(f), false, false, ctx));
				}
			}
			fi = fi + 1;
		}
		var superInterfaces:Array<TType<TsTyExt>> = [];
		var ii = 0;
		while (ii < iface.interfaces.length) {
			superInterfaces.push(ctx.lowerType(iface.interfaces[ii]));
			ii = ii + 1;
		}
		var decl:TInterfaceDecl<TsStmtExt, TsExprExt, TsTyExt> = {
			fullName: iface.fullName,
			name: iface.name,
			visibility: declVisibility(iface.metaFlags),
			typeParams: lowerTypeParams(iface.typeParams, ctx),
			superInterfaces: superInterfaces,
			fields: fields,
			methods: methods,
			span: iface.span
		};
		return [DExt(TDExportModifier(false, DInterface(decl)))];
	}

	public static function lowerEnum(
		en:IrEnumDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}

		var reserved:Array<String> = [en.name];
		var ci = 0;
		while (ci < en.ctors.length) {
			reserved.push(en.ctors[ci].name);
			ci = ci + 1;
		}

		var renames:Array<TsNameRename> = [];
		var usedTypeParams:Array<String> = [];
		var typeParams:Array<TTypeParam<TsTyExt>> = [];
		var tpi = 0;
		while (tpi < en.typeParams.length) {
			var tp = en.typeParams[tpi];
			var safeName = makeUniqueTypeParamName(tp.name, reserved, usedTypeParams);
			if (safeName != tp.name) {
				renames.push({oldName: tp.name, newName: safeName});
			}
			usedTypeParams.push(safeName);
			var bounds:Array<TType<TsTyExt>> = [];
			var bi = 0;
			while (bi < tp.constraints.length) {
				bounds.push(renameTypeParamsInType(ctx.lowerType(tp.constraints[bi]), renames));
				bi = bi + 1;
			}
			typeParams.push({name: safeName, bounds: bounds});
			tpi = tpi + 1;
		}

		var variants:Array<{tag:String, fields:Array<{name:String, ty:TType<TsTyExt>}>}> = [];
		var vi = 0;
		while (vi < en.ctors.length) {
			var ctor = en.ctors[vi];
			var vFields:Array<{name:String, ty:TType<TsTyExt>}> = [];
			var ai = 0;
			while (ai < ctor.args.length) {
				var arg = ctor.args[ai];
				var escapedName = escapeEnumPayloadFieldName(arg.name);
				var loweredTy = renameTypeParamsInType(ctx.lowerType(arg.ty), renames);
				vFields.push({name: escapedName, ty: loweredTy});
				ai = ai + 1;
			}
			variants.push({tag: ctor.name, fields: vFields});
			vi = vi + 1;
		}

		var out:Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> = [
			DExt(TDTaggedUnionDecl(en.name, typeParams, variants))
		];
		if (variants.length > 0 && typeParams.length > 0) {
			out.push(DExt(TDGenericEnumCompanion(en.name, typeParams, variants)));
		} else if (variants.length > 0) {
			var retTy:TType<TsTyExt> = TTyNamed(en.fullName, en.name, []);
			var objFields:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [];
			var typeFields:Array<{name:String, ty:TType<TsTyExt>, isOptional:Bool, isReadOnly:Bool}> = [];
			var fi = 0;
			while (fi < variants.length) {
				var v = variants[fi];
				var litFields:Array<{name:String, value:TExpr<TsStmtExt, TsExprExt, TsTyExt>, isShorthand:Bool}> = [
					{name: "tag", value: CoreAst.mkExpr(ELit(TLString(v.tag)), CoreAst.stringType(), en.span), isShorthand: false}
				];
				if (v.fields.length == 0) {
					var valLit = CoreAst.mkExpr(EExt(TEInlineObjectLit(litFields)), retTy, en.span);
					objFields.push({name: v.tag, value: valLit, isShorthand: false});
					typeFields.push({name: v.tag, ty: retTy, isOptional: false, isReadOnly: true});
				} else {
					var ctorParams:Array<TParam<TsTyExt>> = [];
					var fnParams:Array<TFnParamType<TsTyExt>> = [];
					var ai = 0;
					while (ai < v.fields.length) {
						var vf = v.fields[ai];
						ctorParams.push({
							name: vf.name,
							label: null,
							ty: vf.ty,
							isMutable: false,
							isOptional: false,
							isInout: false,
							span: en.span
						});
						fnParams.push({name: vf.name, ty: vf.ty, isOptional: false});
						litFields.push({
							name: vf.name,
							value: CoreAst.mkExpr(EIdent(vf.name), vf.ty, en.span),
							isShorthand: true
						});
						ai = ai + 1;
					}
					var retLit = CoreAst.mkExpr(EExt(TEInlineObjectLit(litFields)), retTy, en.span);
					var ctorFn = CoreAst.mkExpr(ELambda(ctorParams, retTy, TLBExpr(retLit)), retTy, en.span);
					objFields.push({name: v.tag, value: ctorFn, isShorthand: false});
					typeFields.push({name: v.tag, ty: TTyFn(fnParams, retTy), isOptional: false, isReadOnly: true});
				}
				fi = fi + 1;
			}
			var companionField:TField<TsStmtExt, TsExprExt, TsTyExt> = {
				name: en.name,
				ty: TTyExt(TTRecordType(typeFields)),
				visibility: declVisibility(en.metaFlags),
				mutability: TMConst,
				isStatic: false,
				init: CoreAst.mkExpr(EExt(TEInlineObjectLit(objFields)), retTy, en.span),
				span: en.span
			};
			out.push(DExt(TDExportModifier(false, DConst(companionField))));
		}
		return out;
	}

	public static function lowerTypedef(
		def:IrTypedefDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var typeParams = lowerTypeParams(def.typeParams, ctx);
		var target = ctx.lowerType(def.target);
		return [DExt(TDTypeAliasExport(def.name, typeParams, target))];
	}

	public static function lowerAbstract(
		abs:IrAbstractDecl,
		ctx:TsLowerCtx
	):Array<TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>> {
		if (IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var typeParams = lowerTypeParams(abs.typeParams, ctx);
		var target = ctx.lowerType(abs.underlying);
		return [DExt(TDTypeAliasExport(abs.name, typeParams, target))];
	}

	public static function lowerTestSuite(
		cls:IrClassDecl,
		ctx:TsLowerCtx
	):TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt> {
		var helpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var staticHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var cases:Array<TTestCase<TsStmtExt, TsExprExt, TsTyExt>> = [];

		collectTestMembers(cls.name, cls.statics, true, helpers, staticHelpers, cases, ctx);
		collectTestMembers(cls.name, cls.fields, false, helpers, staticHelpers, cases, ctx);

		return DTestSuite(cls.name, helpers, staticHelpers, cases, cls.span);
	}

	static function collectTestMembers(
		suiteName:String,
		fields:Array<IrField>,
		fromStatics:Bool,
		helpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>>,
		staticHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>>,
		cases:Array<TTestCase<TsStmtExt, TsExprExt, TsTyExt>>,
		ctx:TsLowerCtx
	):Void {
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKMethod(func):
						var isTestMeta = hasMeta(f.meta, ":test");
						var returnsResult = isResultType(func.retTy);
						var role = TestLoweringPass.classifyTestClassMember(
							isTestMeta,
							fromStatics || f.isStatic,
							f.isPublic,
							returnsResult
						);
						switch (role) {
							case TMRTestCase(retRes):
								var bodyStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = func.body != null
									? lowerBlockStmts(func.body, ctx)
									: [];
								cases.push({
									suiteName: suiteName,
									name: f.name,
									returnsResult: retRes,
									body: bodyStmts,
									span: f.span
								});
							case TMRStaticHelper:
								staticHelpers.push(lowerFunc(f.name, func, TVPrivate, true, false, ctx));
							case TMRPrivateHelper:
								helpers.push(lowerFunc(f.name, func, TVPrivate, false, false, ctx));
							case TMRInvalidPublicMember(_):
								helpers.push(lowerFunc(f.name, func, TVPrivate, false, false, ctx));
						}
					case IFKVar(_, _):
				}
			}
			i = i + 1;
		}
	}

	public static function lowerStmt(
		expr:IrExpr,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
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
			case ESwitch(subject, cases, defaultBody, isExhaustive):
				lowerSwitch(subject, cases, defaultBody, isExhaustive, expr.span, ctx);
			case ETry(body, catches):
				lowerTry(body, catches, expr.span, ctx);
			case EThrow(value):
				SThrow(ctx.lowerExpr(value), expr.span);
			case EReturn(value):
				if (value != null) {
					var lowered = ctx.lowerExpr(value);
					switch (lowered.kind) {
						case EBlockExpr(stmts, null) if (stmts.length == 1):
							switch (stmts[0]) {
								case SSwitch(_, _, _, _):
									return stmts[0];
								case _:
							}
						case _:
					}
					SReturn(lowered, expr.span);
				} else {
					SReturn(null, expr.span);
				}
			case EBreak:
				SBreak(expr.span);
			case EContinue:
				SContinue(expr.span);
			case EMeta(_, inner):
				lowerStmt(inner, ctx);
			case EBinOp(BOAssign, lhs, rhs):
				SAssign(ctx.lowerExpr(lhs), null, ctx.lowerExpr(rhs), expr.span);
			case EBinOp(BOAssignOp(innerOp), lhs, rhs):
				var mapped = switch (innerOp) {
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
				SAssign(ctx.lowerExpr(lhs), mapped, ctx.lowerExpr(rhs), expr.span);
			case EUnOp(UOIncrement, _, operand):
				SAssign(ctx.lowerExpr(operand), TBAdd, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), TTyScalar(TSInt32), expr.span), expr.span);
			case EUnOp(UODecrement, _, operand):
				SAssign(ctx.lowerExpr(operand), TBSub, CoreAst.mkExpr(ELit(TLInt("1", 32, true)), TTyScalar(TSInt32), expr.span), expr.span);
			case _:
				SExpr(ctx.lowerExpr(expr), expr.span);
		};
	}

	public static function lowerBlockStmts(
		expr:IrExpr,
		ctx:TsLowerCtx
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		return switch (expr.kind) {
			case EBlock(stmts):
				lowerBlock(stmts, ctx);
			case EMeta(_, inner):
				lowerBlockStmts(inner, ctx);
			case _:
				var varSw = tryLowerVarSwitch(expr, ctx);
				if (varSw != null) varSw else [lowerStmt(expr, ctx)];
		};
	}

	public static function lowerBlock(
		stmts:Array<IrExpr>,
		ctx:TsLowerCtx
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var out:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var declaredNames:Array<String> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			var lowered = tryLowerVarSwitch(s, ctx);
			if (lowered != null) {
				var li = 0;
				while (li < lowered.length) {
					var st = lowered[li];
					switch (st) {
						case SLocal(nm, ty, _, init, sp) if (containsString(declaredNames, nm)):
							if (init != null) {
								out.push(SAssign(CoreAst.mkExpr(EIdent(nm), ty, sp), null, init, sp));
							}
						case SLocal(nm, _, _, _, _):
							declaredNames.push(nm);
							out.push(st);
						case _:
							out.push(st);
					}
					li = li + 1;
				}
			} else {
				var st = lowerStmt(s, ctx);
				switch (st) {
					case SLocal(nm, ty, _, init, sp) if (containsString(declaredNames, nm)):
						if (init != null) {
							out.push(SAssign(CoreAst.mkExpr(EIdent(nm), ty, sp), null, init, sp));
						}
					case SLocal(nm, _, _, _, _):
						declaredNames.push(nm);
						out.push(st);
					case _:
						out.push(st);
				}
			}
			i = i + 1;
		}
		return out;
	}

	static function tryLowerVarSwitch(
		expr:IrExpr,
		ctx:TsLowerCtx
	):Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> {
		var vDecl:Null<IrVar> = null;
		var origLhs:Null<IrExpr> = null;
		var lhsExpr:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = null;
		var init:Null<IrExpr> = null;
		switch (expr.kind) {
			case EVar(v, vi) if (vi != null):
				vDecl = v;
				init = vi;
			case EBinOp(BOAssign, lhs, rhs):
				origLhs = lhs;
				lhsExpr = ctx.lowerExpr(lhs);
				init = rhs;
			case _:
				return null;
		}
		var cur = init;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: break;
			}
		}
		return switch (cur.kind) {
			case ESwitch(subj, cases, defaultBody, _):
				var vTy = vDecl != null ? ctx.lowerType(vDecl.ty) : null;
				var targetExpr = vDecl != null
					? CoreAst.mkExpr(EIdent(vDecl.name), vTy, expr.span)
					: lhsExpr;
				var assignBody = function(body:IrExpr):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
					var b = body;
					while (true) {
						switch (b.kind) {
							case EMeta(_, inner): b = inner;
							case _: break;
						}
					}
					var stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = [];
					switch (b.kind) {
						case EBlock(items) if (items.length > 0):
							var k = 0;
							while (k < items.length - 1) {
								stmts.push(lowerStmt(items[k], ctx));
								k = k + 1;
							}
							var last = items[items.length - 1];
							var lastUnwrap = last;
							while (true) {
								switch (lastUnwrap.kind) {
									case EMeta(_, inner): lastUnwrap = inner;
									case _: break;
								}
							}
							switch (lastUnwrap.kind) {
								case EReturn(_) | EThrow(_) | EBreak | EContinue:
									stmts.push(lowerStmt(lastUnwrap, ctx));
								case ESwitch(_, _, _, _):
									var nestedLhs:IrExpr = origLhs != null ? origLhs : {
										kind: ELocal(vDecl),
										ty: lastUnwrap.ty,
										floatRole: FRNone,
										useMode: UMNone,
										span: lastUnwrap.span
									};
									var nestedAssign:IrExpr = {
										kind: EBinOp(BOAssign, nestedLhs, lastUnwrap),
										ty: lastUnwrap.ty,
										floatRole: FRNone,
										useMode: UMNone,
										span: lastUnwrap.span
									};
									var nested = tryLowerVarSwitch(nestedAssign, ctx);
									if (nested != null) {
										var ni = 0;
										while (ni < nested.length) {
											switch (nested[ni]) {
												case SLocal(_, _, _, _, _):
												case _: stmts.push(nested[ni]);
											}
											ni = ni + 1;
										}
									} else {
										stmts.push(SAssign(targetExpr, null, ctx.lowerExpr(lastUnwrap), last.span));
									}
								case EBlock(innerItems) if (innerItems.length > 0):
									var ik = 0;
									while (ik < innerItems.length - 1) {
										stmts.push(lowerStmt(innerItems[ik], ctx));
										ik = ik + 1;
									}
									var innerLast = innerItems[innerItems.length - 1];
									while (true) {
										switch (innerLast.kind) {
											case EMeta(_, inner): innerLast = inner;
											case _: break;
										}
									}
									switch (innerLast.kind) {
										case EReturn(_) | EThrow(_) | EBreak | EContinue:
											stmts.push(lowerStmt(innerLast, ctx));
										case _:
											stmts.push(SAssign(targetExpr, null, ctx.lowerExpr(innerLast), innerLast.span));
									}
								case _:
									stmts.push(SAssign(targetExpr, null, ctx.lowerExpr(lastUnwrap), last.span));
							}
						case EReturn(_) | EThrow(_) | EBreak | EContinue:
							stmts.push(lowerStmt(b, ctx));
						case _:
							stmts.push(SAssign(targetExpr, null, ctx.lowerExpr(b), b.span));
					}
					return stmts;
				};
				var loweredSubj = ctx.lowerExpr(subj);
				var defaultStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = defaultBody != null
					? assignBody(defaultBody)
					: null;
				var isEnumIdx = switch (subj.kind) {
					case EEnumIndex(_): true;
					case _: false;
				};
				var enumTargetTy:Null<IrType> = switch (subj.kind) {
					case EEnumIndex(inner): inner.ty;
					case _: null;
				};
				var checkedEnumTy = enumTargetTy != null ? enumTargetTy : subj.ty;
				var isLoweredResult = switch (ctx.lowerType(checkedEnumTy)) {
					case TTyResult(_, _): true;
					case _: isStdResultIrType(checkedEnumTy);
				};
				var swStmt:TStmt<TsStmtExt, TsExprExt, TsTyExt> = if (isLoweredResult) {
					var okBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
					var errBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
					var rci = 0;
					while (rci < cases.length) {
						var c = cases[rci];
						var bs = assignBody(c.body);
						if (c.values.length == 0) {
							defaultStmts = bs;
						} else {
							var rvi = 0;
							while (rvi < c.values.length) {
								var v = c.values[rvi];
								var iv = switch (v.kind) {
									case EEnumIndex(ev): ev;
									case _: v;
								};
								var isOk:Null<Bool> = switch (iv.kind) {
									case EConst(ICInt(0)): true;
									case EConst(ICInt(1)): false;
									case _:
										var tg = extractEnumTag(iv);
										if (tg == "Ok") true else if (tg == "Err") false else null;
								};
								if (isOk == true) {
									okBody = bs;
								} else if (isOk == false) {
									errBody = bs;
								} else {
									defaultStmts = bs;
								}
								rvi = rvi + 1;
							}
						}
						rci = rci + 1;
					}
					var resSubj = switch (subj.kind) {
						case EEnumIndex(inner): ctx.lowerExpr(inner);
						case _: loweredSubj;
					};
					var okCheck = CoreAst.mkExpr(EField(resSubj, "ok"), CoreAst.boolType(), cur.span);
					if (okBody != null && errBody != null) {
						SIf(okCheck, okBody, errBody, cur.span);
					} else if (okBody != null) {
						SIf(okCheck, okBody, defaultStmts, cur.span);
					} else if (errBody != null) {
						var notOk = CoreAst.mkExpr(EUnary(TUNot, okCheck), CoreAst.boolType(), cur.span);
						SIf(notOk, errBody, defaultStmts, cur.span);
					} else if (defaultStmts != null) {
						SBlock(defaultStmts, cur.span);
					} else {
						SBlock([], cur.span);
					}
				} else if (isEnumSubject(subj.ty) || isEnumIdx) {
					var tagCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
					var ci = 0;
					while (ci < cases.length) {
						var c = cases[ci];
						var bs = assignBody(c.body);
						if (c.values.length == 0) {
							defaultStmts = bs;
						} else {
							var vi = 0;
							while (vi < c.values.length) {
								var val = c.values[vi];
								var innerVal = switch (val.kind) {
									case EEnumIndex(ev): ev;
									case _: val;
								};
								var isWild = switch (innerVal.kind) {
									case EConst(ICNull): true;
									case ELocal(lv): lv.name == "_";
									case _: false;
								};
								if (isWild) {
									defaultStmts = bs;
								} else {
									var tag:String = if (isEnumIdx && enumTargetTy != null) {
										switch (innerVal.kind) {
											case EConst(ICInt(idx)):
												var cn = resolveEnumCtorNameByIndex(ctx.view, enumTargetTy, idx);
												cn != null ? cn : Std.string(idx);
											case _:
												extractEnumTag(innerVal);
										}
									} else {
										extractEnumTag(innerVal);
									};
									if (tag == "") {
										defaultStmts = bs;
									} else {
										tagCases.push({tag: tag, body: bs});
									}
								}
								vi = vi + 1;
							}
						}
						ci = ci + 1;
					}
					var tagSubj = switch (subj.kind) {
						case EEnumIndex(inner): ctx.lowerExpr(inner);
						case _: loweredSubj;
					};
					SExt(TSTaggedUnionSwitch(tagSubj, "tag", tagCases, defaultStmts));
				} else {
					var arms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
					var ai = 0;
					while (ai < cases.length) {
						var c = cases[ai];
						var bs = assignBody(c.body);
						if (c.values.length == 0) {
							arms.push({pattern: PWildcard, guard: null, body: bs});
						} else {
							var vi = 0;
							while (vi < c.values.length) {
								arms.push({pattern: PLit(ctx.lowerExpr(c.values[vi])), guard: null, body: bs});
								vi = vi + 1;
							}
						}
						ai = ai + 1;
					}
					SSwitch(loweredSubj, arms, defaultStmts, cur.span);
				};
				if (vDecl != null) {
					[SLocal(vDecl.name, vTy, TMVar, null, expr.span), swStmt];
				} else {
					[swStmt];
				}
			case _:
				null;
		};
	}

	public static function lowerVar(
		v:IrVar,
		init:Null<IrExpr>,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredTy:Null<TType<TsTyExt>> = ctx.lowerType(v.ty);
		var loweredInit:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = init != null ? ctx.lowerExpr(init) : null;
		if (loweredTy != null && loweredInit != null) {
			switch (loweredTy) {
				case TTyExt(TTUnknown):
					switch (loweredInit.kind) {
						case ECall(TCTFreeFunc("boringArgs", _), _):
							loweredTy = TTyArray(CoreAst.stringType(), false);
						case ECall(TCTMethod(_, "split"), _):
							loweredTy = TTyArray(CoreAst.stringType(), false);
						case ECall(TCTMethod(_, "indexOf" | "lastIndexOf"), _):
							loweredTy = CoreAst.int32Type();
						case _:
					}
				case _:
			}
		}
		// Emit as `let` (`TMVar`) so TsAstPasses.inferConstStmts promotes only
		// never-reassigned initialized locals to `const`.
		return SLocal(v.name, loweredTy, TMVar, loweredInit, span);
	}

	public static function lowerIf(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredCond = ctx.lowerExpr(cond);
		var thenStmts = lowerBlockStmts(thenBranch, ctx);
		var elseStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = elseBranch != null
			? lowerBlockStmts(elseBranch, ctx)
			: null;
		return SIf(loweredCond, thenStmts, elseStmts, span);
	}

	public static function lowerWhile(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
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
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var start = ctx.lowerExpr(startExpr);
		var end = ctx.lowerExpr(endExpr);
		var bodyStmts = lowerBlockStmts(body, ctx);
		return SForRange(iterVar.name, start, end, false, bodyStmts, span);
	}

	public static function lowerForOf(
		itemName:String,
		iter:IrExpr,
		body:IrExpr,
		useExt:Bool,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredIter = ctx.lowerExpr(iter);
		var bodyStmts = lowerBlockStmts(body, ctx);
		if (useExt) {
			return SExt(TSForOf(itemName, loweredIter, bodyStmts));
		}
		return SForIter(itemName, loweredIter, bodyStmts, span);
	}

	public static function lowerSwitch(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		isExhaustive:Bool,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var loweredSubject = ctx.lowerExpr(subject);
		var defaultStmts:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = defaultBody != null
			? lowerBlockStmts(defaultBody, ctx)
			: null;

		var isEnumIndexSubj = switch (subject.kind) {
			case EEnumIndex(_): true;
			case _: false;
		};
		var enumTargetTy:Null<IrType> = switch (subject.kind) {
			case EEnumIndex(inner): inner.ty;
			case _: null;
		};
		var checkedEnumTy = enumTargetTy != null ? enumTargetTy : subject.ty;
		var isLoweredResult = switch (ctx.lowerType(checkedEnumTy)) {
			case TTyResult(_, _): true;
			case TTyNamed(_, ln, _): ln == "BoringResult" || ln == "Result";
			case _: isStdResultIrType(checkedEnumTy);
		};
		if (isLoweredResult) {
			var okBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var errBody:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = null;
			var rci = 0;
			while (rci < cases.length) {
				var c = cases[rci];
				var b = lowerBlockStmts(c.body, ctx);
				if (c.values.length == 0) {
					defaultStmts = b;
				} else {
					var rvi = 0;
					while (rvi < c.values.length) {
						var v = c.values[rvi];
						var innerVal = switch (v.kind) {
							case EEnumIndex(ev): ev;
							case _: v;
						};
						var isOk:Null<Bool> = switch (innerVal.kind) {
							case EConst(ICInt(0)): true;
							case EConst(ICInt(1)): false;
							case _:
								var tg = extractEnumTag(innerVal);
								if (tg == "Ok") true else if (tg == "Err") false else null;
						};
						if (isOk == true) {
							okBody = b;
						} else if (isOk == false) {
							errBody = b;
						} else {
							defaultStmts = b;
						}
						rvi = rvi + 1;
					}
				}
				rci = rci + 1;
			}
			var resSubj = switch (subject.kind) {
				case EEnumIndex(inner): ctx.lowerExpr(inner);
				case _: loweredSubject;
			};
			var okCheck = CoreAst.mkExpr(EField(resSubj, "ok"), CoreAst.boolType(), span);
			if (okBody != null && errBody != null) {
				return SIf(okCheck, okBody, errBody, span);
			}
			if (okBody != null) {
				return SIf(okCheck, okBody, defaultStmts, span);
			}
			if (errBody != null) {
				var notOk = CoreAst.mkExpr(EUnary(TUNot, okCheck), CoreAst.boolType(), span);
				return SIf(notOk, errBody, defaultStmts, span);
			}
			if (defaultStmts != null) {
				return SBlock(defaultStmts, span);
			}
		}
		if (isEnumSubject(subject.ty) || isEnumIndexSubj) {
			var tagCases:Array<{tag:String, body:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>}> = [];
			var ci = 0;
			while (ci < cases.length) {
				var c = cases[ci];
				var bodyStmts = lowerBlockStmts(c.body, ctx);
				if (c.values.length == 0) {
					defaultStmts = bodyStmts;
				} else {
					var vi = 0;
					while (vi < c.values.length) {
						var v = c.values[vi];
						var innerVal = switch (v.kind) {
							case EEnumIndex(ev): ev;
							case _: v;
						};
						var isWildcard = switch (innerVal.kind) {
							case EConst(ICNull): true;
							case ELocal(lv): lv.name == "_";
							case _: false;
						};
						if (isWildcard) {
							defaultStmts = bodyStmts;
						} else {
							var tag:String = if (isEnumIndexSubj && enumTargetTy != null) {
								switch (innerVal.kind) {
									case EConst(ICInt(idx)):
										var ctorName = resolveEnumCtorNameByIndex(ctx.view, enumTargetTy, idx);
										ctorName != null ? ctorName : Std.string(idx);
									case _:
										extractEnumTag(innerVal);
								}
							} else {
								extractEnumTag(innerVal);
							};
							if (tag == "") {
								defaultStmts = bodyStmts;
							} else {
								tagCases.push({tag: tag, body: bodyStmts});
							}
						}
						vi = vi + 1;
					}
				}
				ci = ci + 1;
			}
			var tagSubj = switch (subject.kind) {
				case EEnumIndex(inner): ctx.lowerExpr(inner);
				case _: loweredSubject;
			};
			return SExt(TSTaggedUnionSwitch(tagSubj, "tag", tagCases, defaultStmts));
		}

		var arms:Array<TSwitchArm<TsStmtExt, TsExprExt, TsTyExt>> = [];
		var ai = 0;
		while (ai < cases.length) {
			var c = cases[ai];
			var bodyStmts = lowerBlockStmts(c.body, ctx);
			if (c.values.length == 0) {
				arms.push({pattern: PWildcard, guard: null, body: bodyStmts});
			} else {
				var vi = 0;
				while (vi < c.values.length) {
					var valExpr = ctx.lowerExpr(c.values[vi]);
					arms.push({pattern: PLit(valExpr), guard: null, body: bodyStmts});
					vi = vi + 1;
				}
			}
			ai = ai + 1;
		}
		return SSwitch(loweredSubject, arms, defaultStmts, span);
	}

	public static function lowerTry(
		body:IrExpr,
		catches:Array<IrCatch>,
		span:IrSpan,
		ctx:TsLowerCtx
	):TStmt<TsStmtExt, TsExprExt, TsTyExt> {
		var tryStmts = lowerBlockStmts(body, ctx);
		if (catches.length == 0) {
			return SBlock(tryStmts, span);
		}
		var firstCatch = catches[0];
		var catchStmts = lowerBlockStmts(firstCatch.body, ctx);
		var catchVar = firstCatch.local;
		var isStringCatch = switch (catchVar.ty) {
			case TString: true;
			case TClass(fn, _): fn == "String";
			case _: false;
		};
		if (isStringCatch) {
			var rawName = "__raw_" + catchVar.name;
			var rawIdent = CoreAst.mkExpr(EIdent(rawName), TTyExt(TTUnknown), span);
			var coerced = CoreAst.mkExpr(ECall(TCTFreeFunc("String", null), [rawIdent]), CoreAst.stringType(), span);
			catchStmts.unshift(SLocal(catchVar.name, CoreAst.stringType(), TMConst, coerced, span));
			return STryCatch(tryStmts, rawName, null, catchStmts, null, span);
		}
		return STryCatch(tryStmts, catchVar.name, null, catchStmts, null, span);
	}

	public static function lowerFunctionExpr(
		func:IrFunc,
		ty:IrType,
		span:IrSpan,
		ctx:TsLowerCtx
	):TExpr<TsStmtExt, TsExprExt, TsTyExt> {
		var params = lowerParams(func.args, ctx);
		var retType = ctx.lowerType(func.retTy);
		var bodyStmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> = func.body != null
			? lowerBlockStmts(func.body, ctx)
			: [];
		var loweredTy = ctx.lowerType(ty);
		return CoreAst.mkExpr(ELambda(params, retType, TLBBlock(bodyStmts)), loweredTy, span);
	}

	static function lowerField(
		field:IrField,
		isStatic:Bool,
		ctx:TsLowerCtx
	):TField<TsStmtExt, TsExprExt, TsTyExt> {
		var mutability:TMutability = switch (field.kind) {
			case IFKVar(isFinal, isConst):
				(isConst || isFinal || field.isFinal) ? TMConst : TMVar;
			case IFKMethod(_):
				TMConst;
		};
		var init:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = field.init != null
			? ctx.lowerExpr(field.init)
			: null;
		return {
			name: field.name,
			ty: ctx.lowerType(field.ty),
			visibility: fieldVisibility(field),
			mutability: mutability,
			isStatic: isStatic || field.isStatic,
			init: init,
			span: field.span
		};
	}

	static function lowerFunc(
		name:String,
		func:IrFunc,
		visibility:TVisibility,
		isStatic:Bool,
		isOverride:Bool,
		ctx:TsLowerCtx,
		?enclosingTypeParams:Array<IrTypeParamInfo>
	):TFunc<TsStmtExt, TsExprExt, TsTyExt> {
		var params = lowerParams(func.args, ctx);
		var retType = ctx.lowerType(func.retTy);
		var body:Null<Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>> = func.body != null
			? lowerBlockStmts(func.body, ctx)
			: null;
		var known:Array<String> = [];
		if (enclosingTypeParams != null) {
			var ki = 0;
			while (ki < enclosingTypeParams.length) {
				known.push(enclosingTypeParams[ki].name);
				ki = ki + 1;
			}
		}
		var inferredNames:Array<String> = [];
		var pi = 0;
		while (pi < params.length) {
			collectTypeParamNames(params[pi].ty, known, inferredNames);
			pi = pi + 1;
		}
		collectTypeParamNames(retType, known, inferredNames);
		var typeParams:Array<TTypeParam<TsTyExt>> = [];
		var ti = 0;
		while (ti < inferredNames.length) {
			typeParams.push({name: inferredNames[ti], bounds: []});
			ti = ti + 1;
		}
		return {
			name: name,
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

	static function collectTypeParamNames(ty:TType<TsTyExt>, known:Array<String>, out:Array<String>):Void {
		switch (ty) {
			case TTyParam(name):
				if (!containsString(known, name) && !containsString(out, name)) {
					out.push(name);
				}
			case TTyNullable(inner) | TTyArray(inner, _):
				collectTypeParamNames(inner, known, out);
			case TTyNamed(_, _, args) | TTyTuple(args):
				var i = 0;
				while (i < args.length) {
					collectTypeParamNames(args[i], known, out);
					i = i + 1;
				}
			case TTyFn(params, ret):
				var i = 0;
				while (i < params.length) {
					collectTypeParamNames(params[i].ty, known, out);
					i = i + 1;
				}
				collectTypeParamNames(ret, known, out);
			case TTyResult(ok, err):
				collectTypeParamNames(ok, known, out);
				collectTypeParamNames(err, known, out);
			case TTyScalar(_) | TTyFloat(_, _) | TTyExt(_):
		}
	}

	static function lowerParams(
		args:Array<IrVar>,
		ctx:TsLowerCtx
	):Array<TParam<TsTyExt>> {
		var out:Array<TParam<TsTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			out.push({
				name: a.name,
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
		ctx:TsLowerCtx
	):Array<TTypeParam<TsTyExt>> {
		var out:Array<TTypeParam<TsTyExt>> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var bounds:Array<TType<TsTyExt>> = [];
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

	static function isStdResultIrType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(inner):
				isStdResultIrType(inner);
			case TTypedef(_, _, _, target):
				isStdResultIrType(target);
			case TEnum(fullName, _):
				fullName == "std.Result.Result" || fullName == "std.Result" || fullName == "Result";
			case TAbstract(fullName, _, _):
				fullName == "std.Result.Result" || fullName == "std.Result" || fullName == "Result" || fullName == "BoringResult";
			case _:
				false;
		};
	}

	static function isEnumSubject(ty:IrType):Bool {
		return switch (ty) {
			case TEnum(_, _):
				true;
			case TNull(inner):
				isEnumSubject(inner);
			case TTypedef(_, _, _, target):
				isEnumSubject(target);
			case _:
				false;
		};
	}

	static function resolveEnumCtorNameByIndex(view:IrView, enumTy:IrType, idx:Int):Null<String> {
		var enumName:Null<String> = switch (enumTy) {
			case TEnum(fn, _): fn;
			case TNull(inner):
				switch (inner) {
					case TEnum(fn, _): fn;
					case _: null;
				}
			case _: null;
		};
		if (enumName == null) {
			return null;
		}
		var en = view.getEnum(enumName);
		if (en != null && idx >= 0 && idx < en.ctors.length) {
			return en.ctors[idx].name;
		}
		return null;
	}

	static function extractEnumTag(expr:IrExpr):String {
		return switch (expr.kind) {
			case EConst(ICString(value)):
				value;
			case EField(_, fieldName, _):
				fieldName;
			case ECall(callee, _):
				extractEnumTag(callee);
			case ELocal(v):
				v.name;
			case EMeta(_, inner):
				extractEnumTag(inner);
			case _:
				"";
		};
	}

	public static function escapeEnumPayloadFieldName(name:String):String {
		if (name == "kind") {
			return "kind_";
		}
		if (name == "tag") {
			return "tag_";
		}
		return name;
	}

	static function makeUniqueTypeParamName(
		rawName:String,
		reserved:Array<String>,
		used:Array<String>
	):String {
		var candidate = rawName;
		while (containsString(reserved, candidate) || containsString(used, candidate)) {
			candidate = candidate + "_";
		}
		return candidate;
	}

	static function renameTypeParamsInType(
		ty:TType<TsTyExt>,
		renames:Array<TsNameRename>
	):TType<TsTyExt> {
		if (renames.length == 0) {
			return ty;
		}
		return switch (ty) {
			case TTyParam(name):
				TTyParam(lookupRename(name, renames));
			case TTyScalar(_), TTyFloat(_, _):
				ty;
			case TTyNamed(fullName, localName, typeArgs):
				var nextArgs:Array<TType<TsTyExt>> = [];
				var i = 0;
				while (i < typeArgs.length) {
					nextArgs.push(renameTypeParamsInType(typeArgs[i], renames));
					i = i + 1;
				}
				TTyNamed(fullName, localName, nextArgs);
			case TTyNullable(inner):
				TTyNullable(renameTypeParamsInType(inner, renames));
			case TTyArray(elem, isReadOnly):
				TTyArray(renameTypeParamsInType(elem, renames), isReadOnly);
			case TTyTuple(elems):
				var nextElems:Array<TType<TsTyExt>> = [];
				var i = 0;
				while (i < elems.length) {
					nextElems.push(renameTypeParamsInType(elems[i], renames));
					i = i + 1;
				}
				TTyTuple(nextElems);
			case TTyFn(params, ret):
				var nextParams:Array<TFnParamType<TsTyExt>> = [];
				var i = 0;
				while (i < params.length) {
					var p = params[i];
					nextParams.push({
						name: p.name,
						ty: renameTypeParamsInType(p.ty, renames),
						isOptional: p.isOptional
					});
					i = i + 1;
				}
				TTyFn(nextParams, renameTypeParamsInType(ret, renames));
			case TTyResult(ok, err):
				TTyResult(renameTypeParamsInType(ok, renames), renameTypeParamsInType(err, renames));
			case TTyExt(ext):
				TTyExt(renameTypeParamsInExt(ext, renames));
		};
	}

	static function renameTypeParamsInExt(
		ext:TsTyExt,
		renames:Array<TsNameRename>
	):TsTyExt {
		return switch (ext) {
			case TTUnion(members):
				var out:Array<TType<TsTyExt>> = [];
				var i = 0;
				while (i < members.length) {
					out.push(renameTypeParamsInType(members[i], renames));
					i = i + 1;
				}
				TTUnion(out);
			case TTIntersection(members):
				var out:Array<TType<TsTyExt>> = [];
				var i = 0;
				while (i < members.length) {
					out.push(renameTypeParamsInType(members[i], renames));
					i = i + 1;
				}
				TTIntersection(out);
			case TTReadonly(inner):
				TTReadonly(renameTypeParamsInType(inner, renames));
			case TTRecordType(fields):
				var out:Array<{name:String, ty:TType<TsTyExt>, isOptional:Bool, isReadOnly:Bool}> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					out.push({
						name: f.name,
						ty: renameTypeParamsInType(f.ty, renames),
						isOptional: f.isOptional,
						isReadOnly: f.isReadOnly
					});
					i = i + 1;
				}
				TTRecordType(out);
			case TTLiteralStr(_), TTUnknown, TTVoid:
				ext;
		};
	}

	static function lookupRename(name:String, renames:Array<TsNameRename>):String {
		var i = 0;
		while (i < renames.length) {
			if (renames[i].oldName == name) {
				return renames[i].newName;
			}
			i = i + 1;
		}
		return name;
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
}

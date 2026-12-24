package brbr.targets.dart.lower;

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
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import brbr.passes.TestLoweringPass;
import brbr.pipeline.EmitPlan;
import brbr.pipeline.SymbolOwnershipTable;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;

/**
 * Decoupled callback context for lowering BIR control flow and declarations
 * into Dart Target AST nodes without circular imports on DartLowerType or
 * DartLowerExpr.
 */
typedef DartLowerCtx = {
	lowerType:IrType->TType<DartTyExt>,
	lowerExpr:IrExpr->TExpr<DartStmtExt, DartExprExt, DartTyExt>,
	ownership:Null<SymbolOwnershipTable>,
	?isSealedEnum:String->Bool,
	?lookupEnumCtor:String->Int->Null<{name:String, fields:Array<String>}>
}

/**
 * Lowers structured BIR control-flow expressions, statements, and module
 * declarations into the two-layer Dart Target AST (`TFile` / `TDecl` /
 * `TStmt` / `ELambda`). Performs zero string emission.
 */
class DartLowerControlAndDecl {
	public static function lowerModule(
		mod:IrModule,
		outputPath:String,
		isTest:Bool,
		ctx:DartLowerCtx
	):TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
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
		var decls = new Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>();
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
		ctx:DartLowerCtx
	):TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		var route = EmitPlanBuilder.routeFor(plan, mod.name);
		var outPath = route != null ? route.outputRelPath : mod.name + ".dart";
		var isTest = route != null ? route.isTest : false;
		return lowerModule(mod, outPath, isTest, ctx);
	}

	public static function lowerTypeDecl(
		decl:IrTypeDecl,
		ctx:DartLowerCtx
	):Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>> {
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
		ctx:DartLowerCtx
	):Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>> {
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
		var superType:Null<TType<DartTyExt>> = cls.superClass != null ? ctx.lowerType(cls.superClass) : null;
		var interfaces = new Array<TType<DartTyExt>>();
		var ii = 0;
		while (ii < cls.interfaces.length) {
			interfaces.push(ctx.lowerType(cls.interfaces[ii]));
			ii = ii + 1;
		}
		var enclosingTpNames = new Array<String>();
		var tpi = 0;
		while (tpi < typeParams.length) {
			enclosingTpNames.push(typeParams[tpi].name);
			tpi = tpi + 1;
		}
		var fields = new Array<TField<DartStmtExt, DartExprExt, DartTyExt>>();
		var methods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(isFinalField, isConstField):
						fields.push(lowerField(f, isFinalField, isConstField, false, ctx));
					case IFKMethod(func):
						methods.push(lowerMethod(f, func, false, ctx, enclosingTpNames));
				}
			}
			fi = fi + 1;
		}
		var statics = new Array<TField<DartStmtExt, DartExprExt, DartTyExt>>();
		var staticMethods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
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
		var ctor:Null<TFunc<DartStmtExt, DartExprExt, DartTyExt>> = null;
		if (cls.ctor != null) {
			switch (cls.ctor.kind) {
				case IFKMethod(ctorFunc):
					ctor = lowerMethod(cls.ctor, ctorFunc, false, ctx, enclosingTpNames);
				case IFKVar(_, _):
			}
		}
		if (ctor != null && ctor.body != null) {
			var assignedInBody = new Array<String>();
			collectBodyAssignedFields(ctor.body, ctor.params, fields, assignedInBody);
			var afi = 0;
			while (afi < fields.length) {
				var fl = fields[afi];
				if (!fl.isStatic && fl.mutability == TMFinal && assignedInBody.indexOf(fl.name) >= 0) {
					fields[afi] = {
						name: fl.name,
						ty: fl.ty,
						visibility: fl.visibility,
						mutability: TMVar,
						isStatic: fl.isStatic,
						init: fl.init,
						span: fl.span
					};
				}
				afi = afi + 1;
			}
		}
		var resultDecls:Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>> = [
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
		// Emit top-level `void main()` forwarding to a zero-arg static `main()`
		// (or `_main()`) so Dart can execute the file and clear unused_element warnings.
		var mainMethodIdx = 0;
		while (mainMethodIdx < staticMethods.length) {
			var sm = staticMethods[mainMethodIdx];
			if ((sm.name == "main" || sm.name == "_main") && sm.params.length == 0) {
				var callTarget = CoreAst.mkExpr(
					ECall(TCTStaticMethod(cls.name, sm.name), []),
					CoreAst.voidType(),
					sm.span
				);
				resultDecls.push(DFunc({
					name: "main",
					visibility: TVPublic,
					typeParams: [],
					params: [],
					retType: CoreAst.voidType(),
					body: [SExpr(callTarget, sm.span)],
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: sm.span
				}));
				break;
			}
			mainMethodIdx = mainMethodIdx + 1;
		}
		return resultDecls;
	}

	public static function lowerEnum(
		en:IrEnumDecl,
		ctx:DartLowerCtx
	):TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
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
			var variants = new Array<TEnumVariant<DartTyExt>>();
			var vi = 0;
			while (vi < en.ctors.length) {
				var ctor = en.ctors[vi];
				variants.push({
					name: ctor.name,
					index: ctor.index,
					fields: [],
					span: ctor.span
				});
				vi = vi + 1;
			}
			var vis:TVisibility = IrTypeUtil.hasFlag(en.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
			return DEnum({
				fullName: en.fullName,
				name: en.name,
				visibility: vis,
				typeParams: typeParams,
				variants: variants,
				isSealed: false,
				isIndirect: false,
				span: en.span
			});
		}
		var typeArgRefs = new Array<TType<DartTyExt>>();
		var ti = 0;
		while (ti < en.typeParams.length) {
			typeArgRefs.push(CoreAst.paramType(en.typeParams[ti].name));
			ti = ti + 1;
		}
		var baseType = CoreAst.namedType(en.fullName, en.name, typeArgRefs);
		var sealedVariants = new Array<TStructDecl<DartStmtExt, DartExprExt, DartTyExt>>();
		var ci = 0;
		while (ci < en.ctors.length) {
			sealedVariants.push(lowerEnumVariantClass(en, en.ctors[ci], typeParams, baseType, ctx));
			ci = ci + 1;
		}
		return DExt(DDSealedClass(en.name, typeParams, sealedVariants));
	}

	public static function lowerTypedef(
		def:IrTypedefDecl,
		ctx:DartLowerCtx
	):TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		var vis:TVisibility = IrTypeUtil.hasFlag(def.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
		var typeParams = lowerTypeParams(def.typeParams, ctx);
		switch (def.target) {
			case TAnon(_, anonFields) if (anonFields.length > 0):
				var fields = new Array<TField<DartStmtExt, DartExprExt, DartTyExt>>();
				var i = 0;
				while (i < anonFields.length) {
					var af = anonFields[i];
					var fieldTy = ctx.lowerType(af.ty);
					if (af.isOptional) {
						fieldTy = CoreAst.nullableType(fieldTy);
					}
					fields.push({
						name: af.name,
						ty: fieldTy,
						visibility: TVPublic,
						mutability: af.isFinal ? TMFinal : TMVar,
						isStatic: false,
						init: null,
						span: def.span
					});
					i = i + 1;
				}
				return DClass({
					fullName: def.fullName,
					name: def.name,
					visibility: vis,
					isValueType: false,
					isDataClass: true,
					isFinal: false,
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
				return DTypeAlias(def.name, vis, typeParams, ctx.lowerType(def.target), def.span);
		}
	}

	public static function lowerTestSuite(
		cls:IrClassDecl,
		ctx:DartLowerCtx
	):TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		var helpers = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
		var staticHelpers = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
		var cases = new Array<TTestCase<DartStmtExt, DartExprExt, DartTyExt>>();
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
						case TMRInvalidPublicMember(reason):
							throw cls.name + "." + sf.name + ": " + reason;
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
						case TMRInvalidPublicMember(reason):
							throw cls.name + "." + f.name + ": " + reason;
					}
				case IFKVar(_, _):
			}
			fi = fi + 1;
		}
		return DTestSuite(cls.name, helpers, staticHelpers, cases, cls.span);
	}

	public static function lowerStmt(
		expr:IrExpr,
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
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
					var unwrapped = unwrapMeta(value);
					switch (unwrapped.kind) {
						case ESwitch(swSubj, swCases, swDef, _):
							lowerSwitchImpl(swSubj, swCases, swDef, unwrapped.span, ctx, true);
						case _:
							SReturn(ctx.lowerExpr(value), expr.span);
					}
				} else {
					SReturn(null, expr.span);
				}
			case EBreak:
				SBreak(expr.span);
			case EContinue:
				SContinue(expr.span);
			case EFunction(func):
				SExpr(lowerFunctionExpr(func, expr.ty, expr.span, ctx), expr.span);
			case EBinOp(BOAssign, lhs, rhs):
				var loweredLhs = ctx.lowerExpr(lhs);
				var loweredRhs = ctx.lowerExpr(rhs);
				var lhsIsFloat = switch (loweredLhs.ty) {
					case TTyFloat(_, _): true;
					case _: false;
				};
				var rhsIsInt = switch (loweredRhs.ty) {
					case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
					case _: false;
				};
				if (lhsIsFloat && rhsIsInt) {
					loweredRhs = CoreAst.mkExpr(
						ECall(TCTMethod(loweredRhs, "toDouble"), []),
						loweredLhs.ty,
						rhs.span
					);
				}
				SAssign(loweredLhs, null, loweredRhs, expr.span);
			case EBinOp(BOAssignOp(innerOp), lhs, rhs):
				SAssign(ctx.lowerExpr(lhs), DartLowerExpr.mapBinOp(innerOp), ctx.lowerExpr(rhs), expr.span);
			case EUnOp(UOIncrement, _, operand):
				var one = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), ctx.lowerType(operand.ty), expr.span);
				SAssign(ctx.lowerExpr(operand), TBAdd, one, expr.span);
			case EUnOp(UODecrement, _, operand):
				var one = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), ctx.lowerType(operand.ty), expr.span);
				SAssign(ctx.lowerExpr(operand), TBSub, one, expr.span);
			case EMeta(_, inner):
				lowerStmt(inner, ctx);
			case _:
				SExpr(ctx.lowerExpr(expr), expr.span);
		};
	}

	public static function lowerBlockStmts(
		expr:IrExpr,
		ctx:DartLowerCtx
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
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
		ctx:DartLowerCtx
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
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
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		var ty:Null<TType<DartTyExt>> = ctx.lowerType(v.ty);
		var mutability:TMutability = v.isMutable ? TMVar : TMFinal;
		var loweredInit:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>> = null;
		if (init != null) {
			var unwrapped = unwrapMeta(init);
			switch (unwrapped.kind) {
				case ESwitch(swSubj, swCases, swDef, _):
					loweredInit = CoreAst.mkExpr(
						EBlockExpr([lowerSwitchImpl(swSubj, swCases, swDef, unwrapped.span, ctx, true)], null),
						ty,
						init.span
					);
				case _:
					loweredInit = ctx.lowerExpr(init);
			}
			if (loweredInit != null && ty != null) {
				switch (loweredInit.kind) {
					case ELit(TLNull):
						switch (ty) {
							case TTyNullable(_):
							case _: ty = TTyNullable(ty);
						}
					case ECall(TCTMethod(_, "codeUnitAt"), _):
						switch (ty) {
							case TTyNullable(inner): ty = inner;
							case _:
						}
					case EExt(DENullAssert(_)):
						switch (ty) {
							case TTyNullable(inner): ty = inner;
							case _:
						}
					case EBlockExpr([SExt(DSSwitchPattern(_, dartArms, null))], null):
						// Narrow `final T? x = (() { switch (res) { case BoringOk: return v; case BoringErr: throw ...; } })();`
						var isUnwrappingResult = dartArms.length == 2;
						if (isUnwrappingResult) {
							var hasOk = false;
							var hasErrThrow = false;
							for (arm in dartArms) {
								switch (arm.pattern) {
									case DPObject(_, "BoringOk", _):
										hasOk = true;
									case DPObject(_, "BoringErr", _):
										if (arm.body.length == 1) {
											switch (arm.body[0]) {
												case SThrow(_, _): hasErrThrow = true;
												case _:
											}
										}
									case _:
								}
							}
							if (hasOk && hasErrThrow) {
								switch (ty) {
									case TTyNullable(inner):
										ty = inner;
										loweredInit = CoreAst.mkExpr(EExt(DENullAssert(loweredInit)), inner, loweredInit.span);
									case _:
								}
							}
						}
					case _:
				}
			}
		}
		return SLocal(escapeDartIdent(v.name), ty, mutability, loweredInit, span);
	}

	static function collectNonNullFieldGuards(
		cond:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		out:Array<{recv:String, field:String}>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r):
				collectNonNullFieldGuards(l, out);
				collectNonNullFieldGuards(r, out);
			case EBinary(TBNotEq, l, r):
				switch [l.kind, r.kind] {
					case [EField(rv, f), ELit(TLNull)]:
						switch (rv.kind) {
							case EIdent(rn): out.push({recv: rn, field: f});
							case _:
						}
					case [ELit(TLNull), EField(rv, f)]:
						switch (rv.kind) {
							case EIdent(rn): out.push({recv: rn, field: f});
							case _:
						}
					case _:
				}
			case _:
		}
	}

	static function assertNonNullFieldExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		recvName:String,
		fieldName:String
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var nonNullTy = switch (expr.ty) {
			case TTyNullable(inner): inner;
			case _: expr.ty;
		};
		return switch (expr.kind) {
			case EField(r, f) if (f == fieldName):
				var matches = switch (r.kind) {
					case EIdent(rn): rn == recvName;
					case _: false;
				};
				matches
					? CoreAst.mkExpr(EExt(DENullAssert(expr)), nonNullTy, expr.span)
					: CoreAst.mkExpr(EField(assertNonNullFieldExpr(r, recvName, fieldName), f), expr.ty, expr.span);
			case EField(r, f):
				CoreAst.mkExpr(EField(assertNonNullFieldExpr(r, recvName, fieldName), f), expr.ty, expr.span);
			case EExt(DENullAssert(_)):
				expr;
			case ECall(target, args):
				var newTarget = switch (target) {
					case TCTMethod(mRecv, mName):
						TCTMethod(assertNonNullFieldExpr(mRecv, recvName, fieldName), mName);
					case TCTClosure(callee):
						TCTClosure(assertNonNullFieldExpr(callee, recvName, fieldName));
					case _: target;
				};
				var newArgs = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (a in args) {
					newArgs.push(assertNonNullFieldExpr(a, recvName, fieldName));
				}
				CoreAst.mkExpr(ECall(newTarget, newArgs), expr.ty, expr.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(
					EBinary(op, assertNonNullFieldExpr(l, recvName, fieldName), assertNonNullFieldExpr(r, recvName, fieldName)),
					expr.ty,
					expr.span
				);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, assertNonNullFieldExpr(inner, recvName, fieldName)), expr.ty, expr.span);
			case ECond(c, t, e):
				CoreAst.mkExpr(
					ECond(
						assertNonNullFieldExpr(c, recvName, fieldName),
						assertNonNullFieldExpr(t, recvName, fieldName),
						assertNonNullFieldExpr(e, recvName, fieldName)
					),
					expr.ty,
					expr.span
				);
			case EIndex(arr, idx):
				CoreAst.mkExpr(
					EIndex(assertNonNullFieldExpr(arr, recvName, fieldName), assertNonNullFieldExpr(idx, recvName, fieldName)),
					expr.ty,
					expr.span
				);
			case _: expr;
		};
	}

	static function assertNonNullFieldInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		recvName:String,
		fieldName:String
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (st in stmts) {
			out.push(switch (st) {
				case SLocal(n, ty, m, init, sp):
					var newInit = init != null ? assertNonNullFieldExpr(init, recvName, fieldName) : null;
					var newTy = ty;
					if (newInit != null && ty != null) {
						switch (newInit.kind) {
							case EExt(DENullAssert(_)):
								switch (ty) {
									case TTyNullable(inner): newTy = inner;
									case _:
								}
							case _:
						}
					}
					SLocal(n, newTy, m, newInit, sp);
				case SAssign(lhs, op, rhs, sp):
					SAssign(lhs, op, assertNonNullFieldExpr(rhs, recvName, fieldName), sp);
				case SReturn(val, sp):
					SReturn(val != null ? assertNonNullFieldExpr(val, recvName, fieldName) : null, sp);
				case SExpr(e, sp):
					SExpr(assertNonNullFieldExpr(e, recvName, fieldName), sp);
				case SIf(c, tb, eb, sp):
					SIf(
						assertNonNullFieldExpr(c, recvName, fieldName),
						assertNonNullFieldInStmts(tb, recvName, fieldName),
						eb != null ? assertNonNullFieldInStmts(eb, recvName, fieldName) : null,
						sp
					);
				case SWhile(c, b, sp):
					SWhile(
						assertNonNullFieldExpr(c, recvName, fieldName),
						assertNonNullFieldInStmts(b, recvName, fieldName),
						sp
					);
				case SBlock(inner, sp):
					SBlock(assertNonNullFieldInStmts(inner, recvName, fieldName), sp);
				case _: st;
			});
		}
		return out;
	}

	static function narrowAndChainFieldGuards(
		cond:TExpr<DartStmtExt, DartExprExt, DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r):
				var nl = narrowAndChainFieldGuards(l);
				var nr = narrowAndChainFieldGuards(r);
				var guards = new Array<{recv:String, field:String}>();
				collectNonNullFieldGuards(nl, guards);
				for (g in guards) {
					nr = assertNonNullFieldExpr(nr, g.recv, g.field);
				}
				CoreAst.mkExpr(EBinary(TBBoolAnd, nl, nr), cond.ty, cond.span);
			case _: cond;
		};
	}

	public static function lowerIf(
		cond:IrExpr,
		thenBranch:IrExpr,
		elseBranch:Null<IrExpr>,
		span:IrSpan,
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		var loweredCond = narrowAndChainFieldGuards(ctx.lowerExpr(cond));
		var thenStmts = lowerBlockStmts(thenBranch, ctx);
		var guards = new Array<{recv:String, field:String}>();
		collectNonNullFieldGuards(loweredCond, guards);
		for (g in guards) {
			thenStmts = assertNonNullFieldInStmts(thenStmts, g.recv, g.field);
		}
		var elseStmts:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>> = elseBranch != null
			? lowerBlockStmts(elseBranch, ctx)
			: null;
		return SIf(loweredCond, thenStmts, elseStmts, span);
	}

	public static function lowerWhile(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		span:IrSpan,
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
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
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		return SForRange(
			escapeDartIdent(iterVar.name),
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
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		return SForIter(
			escapeDartIdent(itemName),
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
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		return lowerSwitchImpl(subject, cases, defaultBody, span, ctx, false);
	}

	public static function lowerSwitchImpl(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		span:IrSpan,
		ctx:DartLowerCtx,
		returnLast:Bool
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		var loweredDefault:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>> = defaultBody != null
			? (returnLast ? lowerBlockStmtsForReturn(defaultBody, ctx) : lowerBlockStmts(defaultBody, ctx))
			: null;

		// Handle typer-lowered ADT switch: subject is `EEnumIndex(enumExpr)` and
		// cases have `values: [EEnumIndex(ICInt(idx))]` with leading
		// `EVar(name, EEnumParameter(enumExpr, enumName, ctorName, paramIndex))`.
		var unwrappedSubj = unwrapMeta(subject);
		switch (unwrappedSubj.kind) {
			case EEnumIndex(enumExpr):
				var enumName = enumFullNameOf(enumExpr.ty);
				var isResultEnum = enumName == "Result" || enumName == "std.Result" || enumName == "BoringResult" || enumName == "bir.IrTypes.BirResult";
				if (enumName != null && (isResultEnum || (ctx.isSealedEnum != null && ctx.isSealedEnum(enumName)))) {
					var dartArms = new Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>();
					var i = 0;
					while (i < cases.length) {
						var c = cases[i];
						var ctorIdx = c.values.length > 0 ? extractEnumIndexInt(c.values[0]) : null;
						var ctorInfo = (!isResultEnum && ctorIdx != null && ctx.lookupEnumCtor != null)
							? ctx.lookupEnumCtor(enumName, ctorIdx)
							: null;
						var bodyExprs = switch (unwrapMeta(c.body).kind) {
							case EBlock(stmts): stmts;
							case _: [c.body];
						};
						var fieldBindings = new Array<{name:String, pattern:TDartPattern}>();
						var bodyStart = 0;
						var fallbackCtorName:Null<String> = null;
						while (bodyStart < bodyExprs.length) {
							var st = unwrapMeta(bodyExprs[bodyStart]);
							var matched = false;
							switch (st.kind) {
								case EVar(lv, init) if (init != null):
									switch (unwrapMeta(init).kind) {
										case EEnumParameter(_, _, ctName, paramIdx):
											fallbackCtorName = ctName;
											var fName = if (isResultEnum) {
												ctorIdx == 1 ? "error" : "value";
											} else if (ctorInfo != null && paramIdx < ctorInfo.fields.length) {
												ctorInfo.fields[paramIdx];
											} else {
												"arg" + Std.string(paramIdx);
											};
											var pat:TDartPattern = lv.name == "_"
												? DPWildcard
												: DPBind(escapeDartIdent(lv.name), !lv.isMutable);
											fieldBindings.push({name: fName, pattern: pat});
											matched = true;
										case _:
									}
								case _:
							}
							if (!matched) {
								break;
							}
							bodyStart = bodyStart + 1;
						}
						var ctorName = if (isResultEnum) {
							ctorIdx == 0 ? "BoringOk" : (ctorIdx == 1 ? "BoringErr" : "_");
						} else if (ctorInfo != null) {
							ctorInfo.name;
						} else if (fallbackCtorName != null) {
							fallbackCtorName;
						} else {
							"_";
						};
						var pattern:TDartPattern = if (ctorName == "_") {
							DPWildcard;
						} else {
							DPObject(null, ctorName, fieldBindings);
						};
						var remStmts = new Array<IrExpr>();
						var ri = bodyStart;
						while (ri < bodyExprs.length) {
							remStmts.push(bodyExprs[ri]);
							ri = ri + 1;
						}
						var armBody:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> = if (remStmts.length == 0) {
							[];
						} else if (returnLast) {
							lowerBlockStmtsForReturn(
								{kind: EBlock(remStmts), ty: c.body.ty, span: c.body.span, floatRole: c.body.floatRole, useMode: c.body.useMode},
								ctx
							);
						} else {
							lowerBlock(remStmts, ctx);
						};
						if (isResultEnum && ctorIdx == 1 && returnLast) {
							rewriteErrReturnsToThrow(armBody);
						}
						dartArms.push({
							pattern: pattern,
							guard: null,
							body: armBody
						});
						// Emit additional constructor arms for or-patterns (e.g. case WArr() | WObj():).
						var vi = 1;
						while (vi < c.values.length) {
							var extraIdx = extractEnumIndexInt(c.values[vi]);
							var extraInfo = (!isResultEnum && extraIdx != null && ctx.lookupEnumCtor != null)
								? ctx.lookupEnumCtor(enumName, extraIdx)
								: null;
							var extraName = if (isResultEnum) {
								extraIdx == 0 ? "BoringOk" : (extraIdx == 1 ? "BoringErr" : null);
							} else if (extraInfo != null) {
								extraInfo.name;
							} else {
								null;
							};
							if (extraName != null) {
								dartArms.push({
									pattern: DPObject(null, extraName, []),
									guard: null,
									body: armBody
								});
							}
							vi = vi + 1;
						}
						i = i + 1;
					}
					return SExt(DSSwitchPattern(ctx.lowerExpr(enumExpr), dartArms, loweredDefault));
				}
			case _:
		}

		var loweredSubject = ctx.lowerExpr(subject);
		if (isSealedEnumSubject(subject.ty, cases, ctx)) {
			var dartArms = new Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>();
			var i = 0;
			while (i < cases.length) {
				var c = cases[i];
				var pat = lowerDartSwitchPatterns(c.values, ctx);
				dartArms.push({
					pattern: pat,
					guard: null,
					body: returnLast ? lowerBlockStmtsForReturn(c.body, ctx) : lowerBlockStmts(c.body, ctx)
				});
				i = i + 1;
			}
			return SExt(DSSwitchPattern(loweredSubject, dartArms, loweredDefault));
		}
		var coreArms = new Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>>();
		var subjectNullable = isNullableIrType(subject.ty);
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			var armBody = returnLast ? lowerBlockStmtsForReturn(c.body, ctx) : lowerBlockStmts(c.body, ctx);
			if (!subjectNullable && loweredDefault == null && c.values.length == 1 && isNullConstPattern(c.values[0])) {
				loweredDefault = armBody;
			} else {
				var pat = lowerCoreSwitchPatterns(c.values, ctx);
				coreArms.push({
					pattern: pat,
					guard: null,
					body: armBody
				});
			}
			ci = ci + 1;
		}
		if (returnLast && loweredDefault == null) {
			loweredDefault = [
				SThrow(
					CoreAst.mkExpr(
						ECall(
							TCTNew("StateError", []),
							[CoreAst.mkExpr(ELit(TLString("Non-exhaustive switch")), CoreAst.stringType(), span)]
						),
						CoreAst.voidType(),
						span
					),
					span
				)
			];
		}
		return SSwitch(loweredSubject, coreArms, loweredDefault, span);
	}

	static function lowerBlockStmtsForReturn(
		expr:IrExpr,
		ctx:DartLowerCtx
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var u = unwrapMeta(expr);
		return switch (u.kind) {
			case EBlock(stmts):
				if (stmts.length == 0) {
					[];
				} else {
					var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
					var i = 0;
					while (i < stmts.length - 1) {
						out.push(lowerStmt(stmts[i], ctx));
						i = i + 1;
					}
					var lastStmts = lowerBlockStmtsForReturn(stmts[stmts.length - 1], ctx);
					var li = 0;
					while (li < lastStmts.length) {
						out.push(lastStmts[li]);
						li = li + 1;
					}
					out;
				}
			case EIf(cond, thenBranch, elseBranch) if (elseBranch != null):
				[SIf(
					ctx.lowerExpr(cond),
					lowerBlockStmtsForReturn(thenBranch, ctx),
					lowerBlockStmtsForReturn(elseBranch, ctx),
					u.span
				)];
			case ESwitch(swSubj, swCases, swDef, _):
				[lowerSwitchImpl(swSubj, swCases, swDef, u.span, ctx, true)];
			case EReturn(_) | EThrow(_) | EBreak | EContinue:
				[lowerStmt(u, ctx)];
			case _:
				[SReturn(ctx.lowerExpr(u), u.span)];
		};
	}

	static function unwrapMeta(expr:IrExpr):IrExpr {
		var cur = expr;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner): cur = inner;
				case _: return cur;
			}
		}
	}

	static function extractEnumIndexInt(expr:IrExpr):Null<Int> {
		var u = unwrapMeta(expr);
		return switch (u.kind) {
			case EEnumIndex(inner): extractEnumIndexInt(inner);
			case EConst(ICInt(v)): v;
			case _: null;
		};
	}

	static function isNullConstPattern(expr:IrExpr):Bool {
		var u = unwrapMeta(expr);
		return switch (u.kind) {
			case EConst(ICNull): true;
			case _: false;
		};
	}

	static function isNullableIrType(ty:Null<IrType>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TNull(_): true;
			case TTypeRef(target): isNullableIrType(target);
			case TAbstract(fullName, _, _): fullName == "Null" || fullName == "StdTypes.Null";
			case _: false;
		};
	}

	public static function lowerTry(
		body:IrExpr,
		catches:Array<IrCatch>,
		span:IrSpan,
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		var tryStmts = lowerBlockStmts(body, ctx);
		if (catches.length == 0) {
			return SBlock(tryStmts, span);
		}
		if (catches.length == 1) {
			var c = catches[0];
			var catchTy:Null<TType<DartTyExt>> = isUntypedCatch(c.local.ty) ? null : ctx.lowerType(c.local.ty);
			return STryCatch(tryStmts, c.local.name, catchTy, lowerBlockStmts(c.body, ctx), null, span);
		}
		var errName = catches[0].local.name;
		var errRef = CoreAst.mkExpr(EIdent(errName), ctx.lowerType(catches[0].local.ty), span);
		var chain:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> = [SThrow(errRef, span)];
		var i = catches.length - 1;
		while (i >= 0) {
			var c = catches[i];
			var bodyStmts = lowerBlockStmts(c.body, ctx);
			if (c.local.name != errName) {
				var boundInit = CoreAst.mkExpr(
					EIdent(errName),
					ctx.lowerType(c.local.ty),
					c.span
				);
				if (!isUntypedCatch(c.local.ty)) {
					boundInit = CoreAst.mkExpr(
						ECast(boundInit, ctx.lowerType(c.local.ty), TCDowncast),
						ctx.lowerType(c.local.ty),
						c.span
					);
				}
				var withBind = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
				withBind.push(SLocal(c.local.name, ctx.lowerType(c.local.ty), TMFinal, boundInit, c.span));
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
				var cond:TExpr<DartStmtExt, DartExprExt, DartTyExt> = CoreAst.mkExpr(
					EExt(DEIsCheck(errRef, ctx.lowerType(c.local.ty), false)),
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
		ctx:DartLowerCtx
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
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
		ctx:DartLowerCtx
	):Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>> {
		if (IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var vis:TVisibility = IrTypeUtil.hasFlag(iface.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
		var typeParams = lowerTypeParams(iface.typeParams, ctx);
		var superInterfaces = new Array<TType<DartTyExt>>();
		var si = 0;
		while (si < iface.interfaces.length) {
			superInterfaces.push(ctx.lowerType(iface.interfaces[si]));
			si = si + 1;
		}
		var fields = new Array<{name:String, ty:TType<DartTyExt>, isReadOnly:Bool}>();
		var methods = new Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>();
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
		ctx:DartLowerCtx
	):Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>> {
		if (IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.EXTERN)) {
			return [];
		}
		var vis:TVisibility = IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.PRIVATE) ? TVPrivate : TVPublic;
		var typeParams = lowerTypeParams(abs.typeParams, ctx);
		return [DTypeAlias(abs.name, vis, typeParams, ctx.lowerType(abs.underlying), abs.span)];
	}

	static function lowerTopLevelClass(
		cls:IrClassDecl,
		ctx:DartLowerCtx
	):Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>();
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

	static function lowerEnumVariantClass(
		en:IrEnumDecl,
		ctor:IrEnumCtor,
		typeParams:Array<TTypeParam<DartTyExt>>,
		baseType:TType<DartTyExt>,
		ctx:DartLowerCtx
	):TStructDecl<DartStmtExt, DartExprExt, DartTyExt> {
		var fields = new Array<TField<DartStmtExt, DartExprExt, DartTyExt>>();
		var i = 0;
		while (i < ctor.args.length) {
			var arg = ctor.args[i];
			fields.push({
				name: arg.name,
				ty: ctx.lowerType(arg.ty),
				visibility: TVPublic,
				mutability: TMFinal,
				isStatic: false,
				init: null,
				span: arg.span
			});
			i = i + 1;
		}
		return {
			fullName: en.fullName + "." + ctor.name,
			name: ctor.name,
			visibility: TVPublic,
			isValueType: false,
			isDataClass: false,
			isFinal: true,
			typeParams: typeParams,
			superType: baseType,
			interfaces: [],
			ctor: null,
			fields: fields,
			methods: [],
			statics: [],
			staticMethods: [],
			span: ctor.span
		};
	}

	static function lowerField(
		f:IrField,
		isFinalField:Bool,
		isConstField:Bool,
		isStatic:Bool,
		ctx:DartLowerCtx
	):TField<DartStmtExt, DartExprExt, DartTyExt> {
		var mutability:TMutability = if (isStatic && isConstField && f.init != null) {
			TMConst;
		} else if (isConstField || isFinalField || f.isFinal) {
			TMFinal;
		} else {
			TMVar;
		};
		return {
			name: f.name,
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
		ctx:DartLowerCtx,
		?enclosingTypeParams:Array<String>
	):TFunc<DartStmtExt, DartExprExt, DartTyExt> {
		var methodTypeParams = collectMethodTypeParams(func, isStatic ? [] : (enclosingTypeParams != null ? enclosingTypeParams : []), ctx);
		var retTy = ctx.lowerType(func.retTy);
		var body = func.body != null ? lowerBlockStmts(func.body, ctx) : null;
		if (body != null) {
			inlineClassAliases(body);
		}
		if (body != null && stmtsUseBoringThrownErr(body)) {
			var errTy:Null<TType<DartTyExt>> = switch (retTy) {
				case TTyNamed(_, local, args) if ((local == "BoringResult" || local == "Result" || local == "runtime.BoringResult") && args.length == 2):
					args[1];
				case _: null;
			};
			if (errTy != null) {
				var exIdent = CoreAst.mkExpr(EIdent("__boring_ex"), CoreAst.namedType("runtime.BoringThrownErr", "runtime.BoringThrownErr", []), f.span);
				var payload = CoreAst.mkExpr(EField(exIdent, "payload"), errTy, f.span);
				var castPayload = CoreAst.mkExpr(ECast(payload, errTy, TCDowncast), errTy, f.span);
				var retErr = CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "BoringErr"), [castPayload]), retTy, f.span);
				body = [
					STryCatch(
						body,
						"__boring_ex",
						CoreAst.namedType("runtime.BoringThrownErr", "runtime.BoringThrownErr", []),
						[SReturn(retErr, f.span)],
						null,
						f.span
					)
				];
			}
		}
		return {
			name: f.name,
			visibility: f.isPublic ? TVPublic : TVPrivate,
			typeParams: methodTypeParams,
			params: lowerParams(func.args, ctx, func.body),
			retType: retTy,
			body: body,
			isStatic: isStatic,
			isAsync: false,
			isOverride: f.isOverride,
			span: f.span
		};
	}

	static function inlineClassAliases(stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>):Void {
		var aliasNames = new Array<String>();
		var targetNames = new Array<String>();
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SLocal(localName, ty, _, init, _) if (init != null && ty != null):
					var clsName:Null<String> = switch (ty) {
						case TTyNamed(_, lName, _): lName;
						case _: null;
					};
					var initIdent:Null<String> = switch (init.kind) {
						case EIdent(idName): idName;
						case _: null;
					};
					if (clsName != null && initIdent != null && clsName == initIdent) {
						aliasNames.push(localName);
						targetNames.push(initIdent);
						stmts.splice(i, 1);
						continue;
					}
				case _:
			}
			i = i + 1;
		}
		if (aliasNames.length == 0) return;
		rewriteAliasStmts(stmts, aliasNames, targetNames);
	}

	static function rewriteAliasExpr(
		e:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		aliases:Array<String>,
		targets:Array<String>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var newKind = switch (e.kind) {
			case EIdent(name):
				var idx = aliases.indexOf(name);
				idx >= 0 ? EIdent(targets[idx]) : e.kind;
			case EField(recv, f):
				EField(rewriteAliasExpr(recv, aliases, targets), f);
			case ECall(callee, args):
				var newCallee = switch (callee) {
					case TCTMethod(recv, m): TCTMethod(rewriteAliasExpr(recv, aliases, targets), m);
					case TCTClosure(inner): TCTClosure(rewriteAliasExpr(inner, aliases, targets));
					case _: callee;
				};
				var newArgs = [for (a in args) rewriteAliasExpr(a, aliases, targets)];
				ECall(newCallee, newArgs);
			case EArrayLit(elems):
				EArrayLit([for (el in elems) rewriteAliasExpr(el, aliases, targets)]);
			case EIndex(recv, idx):
				EIndex(rewriteAliasExpr(recv, aliases, targets), rewriteAliasExpr(idx, aliases, targets));
			case EBinary(op, l, r):
				EBinary(op, rewriteAliasExpr(l, aliases, targets), rewriteAliasExpr(r, aliases, targets));
			case EUnary(op, inner):
				EUnary(op, rewriteAliasExpr(inner, aliases, targets));
			case ECast(inner, t, k):
				ECast(rewriteAliasExpr(inner, aliases, targets), t, k);
			case ECond(c, t, el):
				ECond(rewriteAliasExpr(c, aliases, targets), rewriteAliasExpr(t, aliases, targets), rewriteAliasExpr(el, aliases, targets));
			case EBlockExpr(bStmts, tail):
				rewriteAliasStmts(bStmts, aliases, targets);
				EBlockExpr(bStmts, tail != null ? rewriteAliasExpr(tail, aliases, targets) : null);
			case _: e.kind;
		};
		return {kind: newKind, ty: e.ty, span: e.span};
	}

	static function rewriteAliasStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		aliases:Array<String>,
		targets:Array<String>
	):Void {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SLocal(n, ty, m, init, sp) if (init != null):
					stmts[i] = SLocal(n, ty, m, rewriteAliasExpr(init, aliases, targets), sp);
				case SAssign(lhs, op, rhs, sp):
					stmts[i] = SAssign(rewriteAliasExpr(lhs, aliases, targets), op, rewriteAliasExpr(rhs, aliases, targets), sp);
				case SExpr(e, sp):
					stmts[i] = SExpr(rewriteAliasExpr(e, aliases, targets), sp);
				case SReturn(e, sp) if (e != null):
					stmts[i] = SReturn(rewriteAliasExpr(e, aliases, targets), sp);
				case SThrow(e, sp):
					stmts[i] = SThrow(rewriteAliasExpr(e, aliases, targets), sp);
				case SIf(cond, thenB, elseB, sp):
					rewriteAliasStmts(thenB, aliases, targets);
					if (elseB != null) rewriteAliasStmts(elseB, aliases, targets);
					stmts[i] = SIf(rewriteAliasExpr(cond, aliases, targets), thenB, elseB, sp);
				case SWhile(cond, body, sp):
					rewriteAliasStmts(body, aliases, targets);
					stmts[i] = SWhile(rewriteAliasExpr(cond, aliases, targets), body, sp);
				case SExt(DSSwitchPattern(subj, arms, def)):
					for (arm in arms) rewriteAliasStmts(arm.body, aliases, targets);
					if (def != null) rewriteAliasStmts(def, aliases, targets);
					stmts[i] = SExt(DSSwitchPattern(rewriteAliasExpr(subj, aliases, targets), arms, def));
				case SSwitch(subj, arms, def, sp):
					for (arm in arms) rewriteAliasStmts(arm.body, aliases, targets);
					if (def != null) rewriteAliasStmts(def, aliases, targets);
					stmts[i] = SSwitch(rewriteAliasExpr(subj, aliases, targets), arms, def, sp);
				case STryCatch(t, en, ct, c, f, sp):
					rewriteAliasStmts(t, aliases, targets);
					rewriteAliasStmts(c, aliases, targets);
					if (f != null) rewriteAliasStmts(f, aliases, targets);
					stmts[i] = STryCatch(t, en, ct, c, f, sp);
				case _:
			}
			i = i + 1;
		}
	}

	static function rewriteErrReturnsToThrow(stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>):Void {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SReturn(val, sp) if (val != null):
					switch (val.kind) {
						case ECall(TCTStaticMethod("runtime", "BoringErr"), args) if (args.length > 0):
							var thrown = CoreAst.mkExpr(
								ECall(TCTStaticMethod("runtime", "BoringThrownErr"), [
									args[0],
									CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), sp)
								]),
								CoreAst.voidType(),
								sp
							);
							stmts[i] = SThrow(thrown, sp);
						case _:
					}
				case SIf(_, thenB, elseB, _):
					rewriteErrReturnsToThrow(thenB);
					if (elseB != null) rewriteErrReturnsToThrow(elseB);
				case _:
			}
			i = i + 1;
		}
	}

	static function exprUsesBoringThrownErr(e:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case ECall(TCTStaticMethod("runtime", "BoringThrownErr"), _): true;
			case ECall(callee, args):
				var found = switch (callee) {
					case TCTMethod(recv, _): exprUsesBoringThrownErr(recv);
					case TCTClosure(inner): exprUsesBoringThrownErr(inner);
					case _: false;
				};
				if (found) true else {
					var i = 0;
					var any = false;
					while (i < args.length && !any) {
						if (exprUsesBoringThrownErr(args[i])) any = true;
						i = i + 1;
					}
					any;
				}
			case EBlockExpr(stmts, tail):
				stmtsUseBoringThrownErr(stmts) || exprUsesBoringThrownErr(tail);
			case EArrayLit(elems):
				var i = 0;
				var any = false;
				while (i < elems.length && !any) {
					if (exprUsesBoringThrownErr(elems[i])) any = true;
					i = i + 1;
				}
				any;
			case EBinary(_, l, r): exprUsesBoringThrownErr(l) || exprUsesBoringThrownErr(r);
			case EUnary(_, inner) | ECast(inner, _, _): exprUsesBoringThrownErr(inner);
			case EField(recv, _): exprUsesBoringThrownErr(recv);
			case EIndex(recv, idx): exprUsesBoringThrownErr(recv) || exprUsesBoringThrownErr(idx);
			case ECond(c, t, el): exprUsesBoringThrownErr(c) || exprUsesBoringThrownErr(t) || exprUsesBoringThrownErr(el);
			case _: false;
		};
	}

	static function stmtsUseBoringThrownErr(stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>):Bool {
		var i = 0;
		while (i < stmts.length) {
			var found = switch (stmts[i]) {
				case SThrow(e, _): exprUsesBoringThrownErr(e);
				case SReturn(e, _): exprUsesBoringThrownErr(e);
				case SExpr(e, _): exprUsesBoringThrownErr(e);
				case SLocal(_, _, _, init, _): exprUsesBoringThrownErr(init);
				case SAssign(lhs, _, rhs, _): exprUsesBoringThrownErr(lhs) || exprUsesBoringThrownErr(rhs);
				case SIf(cond, thenB, elseB, _):
					exprUsesBoringThrownErr(cond) || stmtsUseBoringThrownErr(thenB) || (elseB != null && stmtsUseBoringThrownErr(elseB));
				case SWhile(cond, body, _): exprUsesBoringThrownErr(cond) || stmtsUseBoringThrownErr(body);
				case STryCatch(t, _, _, c, f, _):
					stmtsUseBoringThrownErr(t) || stmtsUseBoringThrownErr(c) || (f != null && stmtsUseBoringThrownErr(f));
				case SExt(DSSwitchPattern(subj, arms, def)):
					var hit = exprUsesBoringThrownErr(subj) || (def != null && stmtsUseBoringThrownErr(def));
					var ai = 0;
					while (ai < arms.length && !hit) {
						if (stmtsUseBoringThrownErr(arms[ai].body)) hit = true;
						ai = ai + 1;
					}
					hit;
				case SSwitch(subj, arms, def, _):
					var hit = exprUsesBoringThrownErr(subj) || (def != null && stmtsUseBoringThrownErr(def));
					var ai = 0;
					while (ai < arms.length && !hit) {
						if (stmtsUseBoringThrownErr(arms[ai].body)) hit = true;
						ai = ai + 1;
					}
					hit;
				case _: false;
			};
			if (found) return true;
			i = i + 1;
		}
		return false;
	}

	static function collectMethodTypeParams(
		func:IrFunc,
		enclosingNames:Array<String>,
		ctx:DartLowerCtx
	):Array<TTypeParam<DartTyExt>> {
		var seen = new Array<String>();
		var out = new Array<TTypeParam<DartTyExt>>();
		function visit(ty:Null<IrType>):Void {
			if (ty == null) {
				return;
			}
			switch (ty) {
				case TParam(info):
					if (enclosingNames.indexOf(info.name) < 0 && seen.indexOf(info.name) < 0) {
						seen.push(info.name);
						var bounds = new Array<TType<DartTyExt>>();
						var bi = 0;
						while (bi < info.constraints.length) {
							bounds.push(ctx.lowerType(info.constraints[bi]));
							bi = bi + 1;
						}
						out.push({name: info.name, bounds: bounds});
					}
				case TNull(inner) | TTypeRef(inner):
					visit(inner);
				case TClass(_, params) | TInterface(_, params) | TEnum(_, params):
					var i = 0;
					while (i < params.length) {
						visit(params[i]);
						i = i + 1;
					}
				case TAbstract(_, params, underlying):
					var i = 0;
					while (i < params.length) {
						visit(params[i]);
						i = i + 1;
					}
					visit(underlying);
				case TTypedef(_, _, params, target):
					var i = 0;
					while (i < params.length) {
						visit(params[i]);
						i = i + 1;
					}
					visit(target);
				case TFn(args, ret):
					var i = 0;
					while (i < args.length) {
						visit(args[i].ty);
						i = i + 1;
					}
					visit(ret);
				case TAnon(_, fields):
					var i = 0;
					while (i < fields.length) {
						visit(fields[i].ty);
						i = i + 1;
					}
				case TVoid | TBool | TInt(_) | TFloat(_) | TString | TError:
			}
		}
		var ai = 0;
		while (ai < func.args.length) {
			visit(func.args[ai].ty);
			ai = ai + 1;
		}
		visit(func.retTy);
		return out;
	}

	static function lowerParams(args:Array<IrVar>, ctx:DartLowerCtx, ?body:Null<IrExpr>):Array<TParam<DartTyExt>> {
		var optionalFlags = new Array<Bool>();
		var i = 0;
		while (i < args.length) {
			optionalFlags.push(false);
			i = i + 1;
		}
		var ti = args.length - 1;
		while (ti >= 0) {
			var ta = args[ti];
			if (ta.isOptional == true || isNullableIrType(ta.ty) || (body != null && exprNullChecksVar(body, ta.id, ta.name))) {
				optionalFlags[ti] = true;
				ti = ti - 1;
			} else {
				break;
			}
		}
		var params = new Array<TParam<DartTyExt>>();
		i = 0;
		while (i < args.length) {
			var arg = args[i];
			var ty = ctx.lowerType(arg.ty);
			var hasScalarDefault = switch (ty) {
				case TTyFloat(_, _)
					| TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64)
					| TTyScalar(TSBool)
					| TTyScalar(TSString): true;
				case _: false;
			};
			if (optionalFlags[i] && !isNullableIrType(arg.ty) && !(arg.isOptional == true && hasScalarDefault)) {
				ty = CoreAst.nullableType(ty);
			}
			params.push({
				name: escapeDartIdent(arg.name),
				label: null,
				ty: ty,
				isMutable: arg.isMutable,
				isOptional: optionalFlags[i],
				isInout: arg.isInout,
				span: arg.span
			});
			i = i + 1;
		}
		return params;
	}

	static function collectBodyAssignedFields(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		params:Array<TParam<DartTyExt>>,
		fields:Array<TField<DartStmtExt, DartExprExt, DartTyExt>>,
		out:Array<String>
	):Void {
		var uninitFields = new Array<String>();
		var fi = 0;
		while (fi < fields.length) {
			if (!fields[fi].isStatic && fields[fi].init == null) {
				uninitFields.push(fields[fi].name);
			}
			fi = fi + 1;
		}
		var initFormals = new Array<String>();
		var si = 0;
		while (si < stmts.length) {
			var st = stmts[si];
			switch (st) {
				case SAssign(lhs, null, rhs, _):
					var fieldName:Null<String> = switch (lhs.kind) {
						case EField(recv, fname):
							switch (recv.kind) {
								case EIdent("this"): fname;
								case _: null;
							}
						case _: null;
					};
					if (fieldName != null) {
						var isTrivialFormal = false;
						switch (rhs.kind) {
							case EIdent(rname) if (rname == fieldName && uninitFields.indexOf(fieldName) >= 0 && initFormals.indexOf(fieldName) < 0):
								var pi = 0;
								while (pi < params.length) {
									if (params[pi].name == fieldName) {
										isTrivialFormal = true;
									}
									pi = pi + 1;
								}
							case _:
						}
						if (isTrivialFormal) {
							initFormals.push(fieldName);
						} else if (out.indexOf(fieldName) < 0) {
							out.push(fieldName);
						}
					}
				case SIf(_, thenStmts, elseStmts, _):
					collectBodyAssignedFields(thenStmts, params, fields, out);
					if (elseStmts != null) {
						collectBodyAssignedFields(elseStmts, params, fields, out);
					}
				case SWhile(_, bodyStmts, _):
					collectBodyAssignedFields(bodyStmts, params, fields, out);
				case SBlock(bodyStmts, _):
					collectBodyAssignedFields(bodyStmts, params, fields, out);
				case _:
			}
			si = si + 1;
		}
	}

	static function exprNullChecksVar(expr:IrExpr, varId:Int, varName:String):Bool {
		return switch (expr.kind) {
			case EBinOp(BOEq | BONotEq, lhs, rhs):
				var matchesLhs = isLocalMatchingDart(lhs, varId, varName) && isNullConstPattern(rhs);
				var matchesRhs = isLocalMatchingDart(rhs, varId, varName) && isNullConstPattern(lhs);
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

	static function isLocalMatchingDart(expr:IrExpr, varId:Int, varName:String):Bool {
		return switch (expr.kind) {
			case ELocal(v): v.id == varId || v.name == varName;
			case EMeta(_, inner): isLocalMatchingDart(inner, varId, varName);
			case _: false;
		};
	}

	static function lowerTypeParams(
		infos:Array<IrTypeParamInfo>,
		ctx:DartLowerCtx
	):Array<TTypeParam<DartTyExt>> {
		var out = new Array<TTypeParam<DartTyExt>>();
		var i = 0;
		while (i < infos.length) {
			var info = infos[i];
			var bounds = new Array<TType<DartTyExt>>();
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

	static function lowerDartSwitchPatterns(values:Array<IrExpr>, ctx:DartLowerCtx):TDartPattern {
		if (values.length == 0) {
			return DPWildcard;
		}
		if (values.length == 1) {
			return lowerDartPattern(values[0], ctx);
		}
		var parts = new Array<TDartPattern>();
		var i = 0;
		while (i < values.length) {
			parts.push(lowerDartPattern(values[i], ctx));
			i = i + 1;
		}
		return DPOr(parts);
	}

	static function lowerDartPattern(expr:IrExpr, ctx:DartLowerCtx):TDartPattern {
		return switch (expr.kind) {
			case EConst(c):
				switch (c) {
					case ICInt(v): DPLit(TLInt(Std.string(v), 32, true));
					case ICFloat(s): DPLit(TLFloat(s, 64));
					case ICString(s): DPLit(TLString(s));
					case ICBool(b): DPLit(TLBool(b));
					case ICNull: DPLit(TLNull);
					case ICThis | ICSuper: DPWildcard;
				};
			case ELocal(v):
				if (v.name == "_") {
					DPWildcard;
				} else {
					DPBind(v.name, !v.isMutable);
				}
			case EField(_, fieldName, _):
				DPObject(null, fieldName, []);
			case ECall(callee, args):
				var info = extractCalleeVariant(callee);
				var fields = new Array<{name:String, pattern:TDartPattern}>();
				var i = 0;
				while (i < args.length) {
					fields.push({
						name: "arg" + Std.string(i),
						pattern: lowerDartPattern(args[i], ctx)
					});
					i = i + 1;
				}
				DPObject(null, info.name, fields);
			case EMeta(_, inner):
				lowerDartPattern(inner, ctx);
			case _:
				var lowered = ctx.lowerExpr(expr);
				switch (lowered.kind) {
					case ELit(lit): DPLit(lit);
					case EIdent(name): name == "_" ? DPWildcard : DPBind(name, true);
					case _: DPWildcard;
				};
		};
	}

	static function lowerCoreSwitchPatterns(
		values:Array<IrExpr>,
		ctx:DartLowerCtx
	):TPattern<DartStmtExt, DartExprExt, DartTyExt> {
		if (values.length == 0) {
			return PWildcard;
		}
		if (values.length == 1) {
			return lowerCorePattern(values[0], ctx);
		}
		var parts = new Array<TPattern<DartStmtExt, DartExprExt, DartTyExt>>();
		var i = 0;
		while (i < values.length) {
			parts.push(lowerCorePattern(values[i], ctx));
			i = i + 1;
		}
		return POr(parts);
	}

	static function lowerCorePattern(
		expr:IrExpr,
		ctx:DartLowerCtx
	):TPattern<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case ELocal(v):
				v.name == "_" ? PWildcard : PBind(v.name, v.isMutable);
			case EMeta(_, inner):
				lowerCorePattern(inner, ctx);
			case ECall(callee, args):
				var info = extractCalleeVariant(callee);
				var subPats = new Array<TPattern<DartStmtExt, DartExprExt, DartTyExt>>();
				var i = 0;
				while (i < args.length) {
					subPats.push(lowerCorePattern(args[i], ctx));
					i = i + 1;
				}
				PEnum(info.prefix != null ? info.prefix : "", info.name, subPats);
			case EField(target, fieldName, _):
				var prefix = extractQualifier(target);
				PEnum(prefix != null ? prefix : "", fieldName, []);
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

	static function escapeDartIdent(name:String):String {
		if (name == null || name == "") {
			return "_";
		}
		return switch (name) {
			case "abstract" | "assert" | "async" | "await" | "base" | "bool" | "const" | "covariant" | "deferred"
				| "extension" | "external" | "factory" | "final" | "get" | "hide" | "is" | "late" | "library"
				| "mixin" | "on" | "operator" | "part" | "required" | "rethrow" | "sealed" | "set" | "show"
				| "sync" | "this" | "typedef" | "when" | "with" | "yield":
				name + "_";
			case _:
				name;
		};
	}

	static function shortName(fullName:String):String {
		var idx = fullName.lastIndexOf(".");
		if (idx >= 0 && idx + 1 < fullName.length) {
			return fullName.substr(idx + 1);
		}
		return fullName;
	}

	static function collectSealedEnums(mod:IrModule):Array<String> {
		var out = new Array<String>();
		var i = 0;
		while (i < mod.decls.length) {
			switch (mod.decls[i]) {
				case IDEnum(en):
					var hasPayload = false;
					var ci = 0;
					while (ci < en.ctors.length) {
						if (en.ctors[ci].args.length > 0) {
							hasPayload = true;
						}
						ci = ci + 1;
					}
					if (hasPayload) {
						out.push(en.fullName);
					}
				case _:
			}
			i = i + 1;
		}
		return out;
	}

	static function enumFullNameOf(ty:IrType):Null<String> {
		return switch (ty) {
			case TEnum(fullName, _): fullName;
			case TNull(inner): enumFullNameOf(inner);
			case TTypedef(_, _, _, target): enumFullNameOf(target);
			case _: null;
		};
	}

	static function isSealedEnumSubject(
		ty:IrType,
		cases:Array<IrSwitchCase>,
		ctx:DartLowerCtx
	):Bool {
		var enumName = enumFullNameOf(ty);
		if (enumName == null) {
			return false;
		}
		if (ctx.isSealedEnum != null && ctx.isSealedEnum(enumName)) {
			return true;
		}
		var i = 0;
		while (i < cases.length) {
			var vals = cases[i].values;
			var vi = 0;
			while (vi < vals.length) {
				if (isCallPattern(vals[vi])) {
					return true;
				}
				vi = vi + 1;
			}
			i = i + 1;
		}
		return false;
	}

	static function isCallPattern(expr:IrExpr):Bool {
		return switch (expr.kind) {
			case ECall(_, _): true;
			case EMeta(_, inner): isCallPattern(inner);
			case _: false;
		};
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

	public static function hasBirMeta(meta:Array<IrMetaEntry>, name:String):Bool {
		return hasMeta(meta, name) || hasMeta(meta, ":" + name);
	}

	public static function dartMemberName(field:IrField):String {
		var base = field.name == "hashCode" ? "hashCodeValue" : field.name;
		var isAccessor = StringTools.startsWith(field.name, "get_") || StringTools.startsWith(field.name, "set_");
		return field.isPublic || isAccessor || hasBirMeta(field.meta, "allow") ? escapeDartIdent(base) : "_" + base;
	}

	public static function dartInterfaceMemberName(field:IrField):String {
		var base = field.name == "hashCode" ? "hashCodeValue" : field.name;
		return escapeDartIdent(base);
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
}

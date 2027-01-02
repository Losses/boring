package brbr.targets.dart.lower;

import bir.BirMeta;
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
import brbr.ir.IrView;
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
	?lookupEnumCtor:String->Int->Null<{name:String, fields:Array<String>}>,
	?view:brbr.ir.IrView
}

/**
 * Lowers structured BIR control-flow expressions, statements, and module
 * declarations into the two-layer Dart Target AST (`TFile` / `TDecl` /
 * `TStmt` / `ELambda`). Performs zero string emission.
 */
class DartLowerControlAndDecl {
	public static var canonicalStructTypedefs:Map<String, {name:String, fullName:String, moduleName:String}> = new Map();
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
		decls = brbr.targets.dart.passes.DartExtensionPass.applyToModuleDecls(mod, decls, ctx.view);
		wrapExtensionTypeDecls(decls, mod, ctx);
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

	static function lowerDataTable(dt:bir.IrModule.IrDataTable):TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt> {
		var vis:TVisibility = dt.isExported == false ? TVPrivate : TVPublic;
		var elems:Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>> = [];
		var elemTy:TType<DartTyExt> = switch (dt.kind) {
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
						elems.push(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("double"), f64Ty, null), "nan"), f64Ty, null));
					} else if (fv == "Infinity" || fv == "+Infinity") {
						elems.push(CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("double"), f64Ty, null), "infinity"), f64Ty, null));
					} else if (fv == "-Infinity") {
						elems.push(CoreAst.mkExpr(EUnary(TUNeg, CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("double"), f64Ty, null), "infinity"), f64Ty, null)), f64Ty, null));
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
		var arrLit = CoreAst.mkExpr(EArrayLit(elems), CoreAst.arrayType(elemTy, true), null);
		var declTy:TType<DartTyExt> = CoreAst.arrayType(elemTy, true);
		var initExpr:TExpr<DartStmtExt, DartExprExt, DartTyExt> = switch (dt.kind) {
			case DKBytes:
				declTy = CoreAst.bytesType();
				var u8List = CoreAst.mkExpr(
					ECall(TCTStaticMethod("Uint8List", "fromList"), [arrLit]),
					CoreAst.bytesType(),
					null
				);
				CoreAst.mkExpr(ECall(TCTMethod(u8List, "asUnmodifiableView"), []), declTy, null);
			case _:
				CoreAst.mkExpr(
					ECall(TCTStaticMethod("List", "unmodifiable"), [arrLit]),
					declTy,
					null
				);
		};
		return DConst({
			name: dt.name,
			ty: declTy,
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
		var sortedFields:Array<{field:IrField, origIdx:Int}> = [];
		var sfi = 0;
		while (sfi < cls.fields.length) {
			sortedFields.push({field: cls.fields[sfi], origIdx: sfi});
			sfi = sfi + 1;
		}
		sortedFields.sort(function(a, b) {
			if (a.field.declOrder != b.field.declOrder) {
				return a.field.declOrder < b.field.declOrder ? -1 : 1;
			}
			return a.origIdx - b.origIdx;
		});
		var fi = 0;
		while (fi < sortedFields.length) {
			var f = sortedFields[fi].field;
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
				var sig = brbr.policy.PolicyQueries.structureSignature(anonFields);
				var defMod = DartImports.activeSelfModule != ""
					? DartImports.activeSelfModule
					: brbr.pipeline.SymbolOwnershipTable.moduleOf(def.fullName);
				var existingCanon = canonicalStructTypedefs.get(sig);
				if (existingCanon != null && existingCanon.fullName != def.fullName) {
					var sameMod = existingCanon.moduleName == defMod || existingCanon.moduleName == DartImports.activeSelfModule;
					if (sameMod || DartImports.activeImports != null) {
						var aliasLocalName = existingCanon.name;
						if (!sameMod) {
							var pfx = DartImports.activePrefixOf(existingCanon.moduleName);
							if (pfx != "") {
								aliasLocalName = pfx + "." + existingCanon.name;
							}
						}
						return DTypeAlias(
							def.name,
							vis,
							typeParams,
							CoreAst.namedType(existingCanon.fullName, aliasLocalName, []),
							def.span
						);
					}
				}
				if (existingCanon == null) {
					canonicalStructTypedefs.set(sig, {name: def.name, fullName: def.fullName, moduleName: defMod});
				}
				var fields = new Array<TField<DartStmtExt, DartExprExt, DartTyExt>>();
				var i = 0;
				while (i < anonFields.length) {
					var af = anonFields[i];
					var fieldTy = ctx.lowerType(af.ty);
					if (af.isOptional) {
						fieldTy = CoreAst.nullableType(fieldTy);
					}
					fields.push({
						name: escapeDartIdent(af.name),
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
						case EBlock(bStmts) if (bStmts.length > 0):
							var lastUnwrapped = unwrapMeta(bStmts[bStmts.length - 1]);
							switch (lastUnwrapped.kind) {
								case ESwitch(swSubj, swCases, swDef, _):
									var hoistedStmts = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
									var pi = 0;
									while (pi < bStmts.length - 1) {
										hoistedStmts.push(lowerStmt(bStmts[pi], ctx));
										pi = pi + 1;
									}
									hoistedStmts.push(lowerSwitchImpl(swSubj, swCases, swDef, lastUnwrapped.span, ctx, true));
									SBlock(hoistedStmts, expr.span);
								case _:
									SReturn(ctx.lowerExpr(value), expr.span);
							}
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
				switch (loweredLhs.kind) {
					case EIndex(recv, idx) if (switch (recv.ty) {
						case TTyArray(TTyNullable(_), _): true;
						case _: false;
					}):
						SExpr(CoreAst.mkExpr(
							ECall(TCTStaticMethod("runtime", "listSetGrow"), [recv, idx, loweredRhs]),
							loweredRhs.ty,
							expr.span
						), expr.span);
					case _:
						loweredRhs = DartLowerExpr.specializeEmptyArrayFromPeer(loweredRhs, loweredLhs.ty);
						SAssign(loweredLhs, null, loweredRhs, expr.span);
				}
			case EBinOp(BOAssignOp(innerOp), lhs, rhs):
				var loweredLhs = ctx.lowerExpr(lhs);
				var loweredRhs = ctx.lowerExpr(rhs);
				var lv = DartLowerExpr.cacheLValue(loweredLhs, expr.span);
				var opTy = lhs.ty != null ? lhs.ty : expr.ty;
				var assignStmt = if (DartLowerExpr.needsAssignOpDesugar(innerOp, lhs.ty, rhs.ty, opTy)) {
					var computed = DartLowerExpr.lowerBinOpLowered(
						innerOp,
						lv.target,
						loweredRhs,
						lhs.ty,
						rhs.ty,
						opTy,
						expr.span,
						lv.target.ty
					);
					SAssign(lv.target, null, computed, expr.span);
				} else {
					SAssign(lv.target, DartLowerExpr.mapBinOp(innerOp), loweredRhs, expr.span);
				};
				if (lv.setup.length == 0) {
					assignStmt;
				} else {
					var stmts = lv.setup.copy();
					stmts.push(assignStmt);
					SBlock(stmts, expr.span);
				}
			case EUnOp(UOIncrement, _, operand):
				var one = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), ctx.lowerType(operand.ty), expr.span);
				SAssign(ctx.lowerExpr(operand), TBAdd, one, expr.span);
			case EUnOp(UODecrement, _, operand):
				var one = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), ctx.lowerType(operand.ty), expr.span);
				SAssign(ctx.lowerExpr(operand), TBSub, one, expr.span);
			case EMeta(meta, inner):
				if (DartLowerExpr.isVmOnlyMeta(meta.name)) {
					SBlock([], expr.span);
				} else {
					lowerStmt(inner, ctx);
				}
			case ECall(callee, _):
				var isVmDropMove = switch (callee.kind) {
					case ELocal(v): DartLowerExpr.isVmOnlyCallName(v.name);
					case ETypeExpr(fullName): DartLowerExpr.isVmOnlyCallName(DartLowerType.shortNameOf(fullName));
					case EField(_, fieldName, _): DartLowerExpr.isVmOnlyCallName(fieldName);
					case _: false;
				};
				if (isVmDropMove) {
					SBlock([], expr.span);
				} else {
					SExpr(ctx.lowerExpr(expr), expr.span);
				}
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
			case EMeta(meta, inner):
				DartLowerExpr.isVmOnlyMeta(meta.name) ? [] : lowerBlockStmts(inner, ctx);
			case _:
				[lowerStmt(expr, ctx)];
		};
	}

	static function irSwitchHasMismatchedReturn(
		swIr:IrExpr,
		targetTyStr:String,
		ctx:DartLowerCtx
	):Bool {
		return switch (swIr.kind) {
			case ESwitch(_, cases, def, _):
				var found = def != null && irArmHasMismatchedReturn(def, targetTyStr, ctx);
				if (!found) {
					for (c in cases) {
						if (irArmHasMismatchedReturn(c.body, targetTyStr, ctx)) {
							found = true;
							break;
						}
					}
				}
				found;
			case _:
				false;
		};
	}

	static function irArmHasMismatchedReturn(
		expr:IrExpr,
		targetTyStr:String,
		ctx:DartLowerCtx
	):Bool {
		return switch (expr.kind) {
			case EReturn(val) if (val != null):
				var valTy = ctx.lowerType(val.ty);
				if (valTy == null) {
					false;
				} else {
					var valTyStr = brbr.targets.dart.ast.DartPrinterType.printType(valTy);
					if (valTyStr == targetTyStr) {
						false;
					} else if (StringTools.startsWith(targetTyStr, "dynamic") || targetTyStr == "Object?" || targetTyStr == "Object") {
						false;
					} else if (StringTools.endsWith(targetTyStr, "?") && targetTyStr.substr(0, targetTyStr.length - 1) == valTyStr) {
						false;
					} else if (StringTools.endsWith(targetTyStr, "?") && valTyStr == "Null") {
						false;
					} else if ((valTyStr == "void" && targetTyStr != "void") || ((valTyStr == "EnumRecord" || StringTools.startsWith(valTyStr, "EnumRecord<")) && targetTyStr.indexOf("<") >= 0 && !StringTools.startsWith(targetTyStr, "BoringResult<") && !StringTools.startsWith(targetTyStr, "Option<"))) {
						false;
					} else {
						true;
					}
				}
			case EBlock(stmts):
				var found = false;
				for (st in stmts) {
					if (irArmHasMismatchedReturn(st, targetTyStr, ctx)) {
						found = true;
						break;
					}
				}
				found;
			case EIf(_, t, e):
				irArmHasMismatchedReturn(t, targetTyStr, ctx) || (e != null && irArmHasMismatchedReturn(e, targetTyStr, ctx));
			case EMeta(_, inner):
				irArmHasMismatchedReturn(inner, targetTyStr, ctx);
			case _: false;
		};
	}

	static function assignTailStmtsToTarget(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		targetName:String,
		targetTy:TType<DartTyExt>,
		targetTyStr:String,
		fallbackSpan:IrSpan
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		if (stmts.length == 0) {
			return stmts;
		}
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		switch (out[lastIdx]) {
			case SExpr(val, sp):
				var targetExpr = CoreAst.mkExpr(EIdent(targetName), targetTy, sp);
				out[lastIdx] = SAssign(targetExpr, null, val, sp);
			case SReturn(val, sp) if (val != null):
				var valTyStr = val.ty != null ? brbr.targets.dart.ast.DartPrinterType.printType(val.ty) : "";
				var matchesTarget = valTyStr == targetTyStr
					|| (StringTools.endsWith(targetTyStr, "?") && (valTyStr == "Null" || targetTyStr.substr(0, targetTyStr.length - 1) == valTyStr))
					|| (valTyStr == "void" && targetTyStr != "void")
					|| ((valTyStr == "EnumRecord" || StringTools.startsWith(valTyStr, "EnumRecord<")) && targetTyStr.indexOf("<") >= 0 && !StringTools.startsWith(targetTyStr, "BoringResult<") && !StringTools.startsWith(targetTyStr, "Option<"));
				if (matchesTarget) {
					var targetExpr = CoreAst.mkExpr(EIdent(targetName), targetTy, sp);
					out[lastIdx] = SAssign(targetExpr, null, val, sp);
				}
			case SBlock(inner, sp):
				out[lastIdx] = SBlock(assignTailStmtsToTarget(inner, targetName, targetTy, targetTyStr, sp), sp);
			case SIf(cond, thenB, elseB, sp):
				var newThen = assignTailStmtsToTarget(thenB, targetName, targetTy, targetTyStr, sp);
				var newElse = elseB != null ? assignTailStmtsToTarget(elseB, targetName, targetTy, targetTyStr, sp) : null;
				out[lastIdx] = SIf(cond, newThen, newElse, sp);
			case SSwitch(subj, arms, def, sp):
				var newArms:Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>> = [];
				for (a in arms) {
					newArms.push({
						pattern: a.pattern,
						guard: a.guard,
						body: assignTailStmtsToTarget(a.body, targetName, targetTy, targetTyStr, sp)
					});
				}
				var newDef = def != null ? assignTailStmtsToTarget(def, targetName, targetTy, targetTyStr, sp) : null;
				out[lastIdx] = SSwitch(subj, newArms, newDef, sp);
			case SExt(DSSwitchPattern(subj, arms, def)):
				var newArms = new Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>();
				for (a in arms) {
					newArms.push({
						pattern: a.pattern,
						guard: a.guard,
						body: assignTailStmtsToTarget(a.body, targetName, targetTy, targetTyStr, fallbackSpan)
					});
				}
				var newDef = def != null ? assignTailStmtsToTarget(def, targetName, targetTy, targetTyStr, fallbackSpan) : null;
				out[lastIdx] = SExt(DSSwitchPattern(subj, newArms, newDef));
			case _:
		}
		return out;
	}

	static function assignTailStmtsToExpr(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		targetExpr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		targetTyStr:String,
		fallbackSpan:IrSpan
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		if (stmts.length == 0) {
			return stmts;
		}
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		switch (out[lastIdx]) {
			case SExpr(val, sp):
				out[lastIdx] = SAssign(targetExpr, null, val, sp);
			case SReturn(val, sp) if (val != null):
				var valTyStr = val.ty != null ? brbr.targets.dart.ast.DartPrinterType.printType(val.ty) : "";
				var matchesTarget = valTyStr == targetTyStr
					|| (StringTools.endsWith(targetTyStr, "?") && (valTyStr == "Null" || targetTyStr.substr(0, targetTyStr.length - 1) == valTyStr))
					|| (valTyStr == "void" && targetTyStr != "void")
					|| ((valTyStr == "EnumRecord" || StringTools.startsWith(valTyStr, "EnumRecord<")) && targetTyStr.indexOf("<") >= 0 && !StringTools.startsWith(targetTyStr, "BoringResult<") && !StringTools.startsWith(targetTyStr, "Option<"));
				if (matchesTarget) {
					out[lastIdx] = SAssign(targetExpr, null, val, sp);
				}
			case SBlock(inner, sp):
				out[lastIdx] = SBlock(assignTailStmtsToExpr(inner, targetExpr, targetTyStr, sp), sp);
			case SIf(cond, thenB, elseB, sp):
				var newThen = assignTailStmtsToExpr(thenB, targetExpr, targetTyStr, sp);
				var newElse = elseB != null ? assignTailStmtsToExpr(elseB, targetExpr, targetTyStr, sp) : null;
				out[lastIdx] = SIf(cond, newThen, newElse, sp);
			case SSwitch(subj, arms, def, sp):
				var newArms:Array<TSwitchArm<DartStmtExt, DartExprExt, DartTyExt>> = [];
				for (a in arms) {
					newArms.push({
						pattern: a.pattern,
						guard: a.guard,
						body: assignTailStmtsToExpr(a.body, targetExpr, targetTyStr, sp)
					});
				}
				var newDef = def != null ? assignTailStmtsToExpr(def, targetExpr, targetTyStr, sp) : null;
				out[lastIdx] = SSwitch(subj, newArms, newDef, sp);
			case SExt(DSSwitchPattern(subj, arms, def)):
				var newArms = new Array<{pattern:TDartPattern, guard:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>, body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>}>();
				for (a in arms) {
					newArms.push({
						pattern: a.pattern,
						guard: a.guard,
						body: assignTailStmtsToExpr(a.body, targetExpr, targetTyStr, fallbackSpan)
					});
				}
				var newDef = def != null ? assignTailStmtsToExpr(def, targetExpr, targetTyStr, fallbackSpan) : null;
				out[lastIdx] = SExt(DSSwitchPattern(subj, newArms, newDef));
			case _:
		}
		return out;
	}

	static function extractTrailingSwitch(expr:IrExpr):Null<IrExpr> {
		var u = unwrapMeta(expr);
		return switch (u.kind) {
			case ESwitch(_, _, _, _): u;
			case EBlock(bStmts) if (bStmts.length > 0):
				var last = unwrapMeta(bStmts[bStmts.length - 1]);
				switch (last.kind) {
					case ESwitch(_, _, _, _): last;
					case _: null;
				}
			case _: null;
		};
	}

	static function tryHoistVarSwitchEarlyReturn(
		stmt:IrExpr,
		ctx:DartLowerCtx
	):Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>> {
		var unwrappedStmt = unwrapMeta(stmt);
		var v:Null<IrVar> = null;
		var lhsIr:Null<IrExpr> = null;
		var init:Null<IrExpr> = null;
		switch (unwrappedStmt.kind) {
			case EVar(ev, einit) if (einit != null):
				v = ev;
				init = einit;
			case EBinOp(BOAssign, elhs, erhs):
				lhsIr = elhs;
				init = erhs;
			case _:
				return null;
		}
		var unwrappedInit = unwrapMeta(init);
		var prefixIr:Array<IrExpr> = [];
		var swIr:Null<IrExpr> = null;
		switch (unwrappedInit.kind) {
			case ESwitch(_, _, _, _):
				swIr = unwrappedInit;
			case EBlock(bStmts) if (bStmts.length > 0):
				var lastUnwrapped = unwrapMeta(bStmts[bStmts.length - 1]);
				switch (lastUnwrapped.kind) {
					case ESwitch(_, _, _, _):
						var pi = 0;
						while (pi < bStmts.length - 1) {
							prefixIr.push(bStmts[pi]);
							pi = pi + 1;
						}
						swIr = lastUnwrapped;
					case _:
						return null;
				}
			case EIf(ifCond, thenBr, elseBr) if (elseBr != null):
				var targetTyIf = v != null ? ctx.lowerType(v.ty) : ctx.lowerType(lhsIr.ty);
				if (targetTyIf == null) {
					return null;
				}
				var targetTyIfStr = brbr.targets.dart.ast.DartPrinterType.printType(targetTyIf);
				var thenSw = extractTrailingSwitch(thenBr);
				var elseSw = extractTrailingSwitch(elseBr);
				var hasMismatch = (thenSw != null && irSwitchHasMismatchedReturn(thenSw, targetTyIfStr, ctx))
					|| (elseSw != null && irSwitchHasMismatchedReturn(elseSw, targetTyIfStr, ctx));
				if (!hasMismatch) {
					return null;
				}
				var ifOut = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
				if (v != null) {
					var vName = escapeDartIdent(v.name);
					var vMut:TMutability = v.isMutable ? TMVar : TMFinal;
					ifOut.push(SLocal(vName, targetTyIf, vMut, null, unwrappedStmt.span));
				}
				var loweredCond = ctx.lowerExpr(ifCond);
				var loweredThen = lowerBlockStmts(thenBr, ctx);
				var loweredElse = lowerBlockStmts(elseBr, ctx);
				var assignedThen = v != null
					? assignTailStmtsToTarget(loweredThen, escapeDartIdent(v.name), targetTyIf, targetTyIfStr, thenBr.span)
					: assignTailStmtsToExpr(loweredThen, ctx.lowerExpr(lhsIr), targetTyIfStr, thenBr.span);
				var assignedElse = v != null
					? assignTailStmtsToTarget(loweredElse, escapeDartIdent(v.name), targetTyIf, targetTyIfStr, elseBr.span)
					: assignTailStmtsToExpr(loweredElse, ctx.lowerExpr(lhsIr), targetTyIfStr, elseBr.span);
				ifOut.push(SIf(loweredCond, assignedThen, assignedElse, unwrappedInit.span));
				return ifOut;
			case _:
				return null;
		}
		if (swIr == null) {
			return null;
		}
		var targetTy = v != null ? ctx.lowerType(v.ty) : ctx.lowerType(lhsIr.ty);
		if (targetTy == null) {
			return null;
		}
		var targetTyStr = brbr.targets.dart.ast.DartPrinterType.printType(targetTy);
		if (!irSwitchHasMismatchedReturn(swIr, targetTyStr, ctx)) {
			return null;
		}
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		if (v != null) {
			var varName = escapeDartIdent(v.name);
			var mut:TMutability = v.isMutable ? TMVar : TMFinal;
			out.push(SLocal(varName, targetTy, mut, null, unwrappedStmt.span));
		}
		for (pre in prefixIr) {
			out.push(lowerStmt(pre, ctx));
		}
		switch (swIr.kind) {
			case ESwitch(swSubj, swCases, swDef, _):
				var swStmt = lowerSwitchImpl(swSubj, swCases, swDef, swIr.span, ctx, false);
				var assigned = v != null
					? assignTailStmtsToTarget([swStmt], escapeDartIdent(v.name), targetTy, targetTyStr, swIr.span)
					: assignTailStmtsToExpr([swStmt], ctx.lowerExpr(lhsIr), targetTyStr, swIr.span);
				for (a in assigned) {
					out.push(a);
				}
			case _:
				return null;
		}
		return out;
	}

	public static function lowerBlock(
		stmts:Array<IrExpr>,
		ctx:DartLowerCtx
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		var i = 0;
		while (i < stmts.length) {
			var hoisted = tryHoistVarSwitchEarlyReturn(stmts[i], ctx);
			if (hoisted != null) {
				for (hs in hoisted) {
					out.push(hs);
				}
				i = i + 1;
				continue;
			}
			var s = lowerStmt(stmts[i], ctx);
			var isEmptyVmStrip = switch (s) {
				case SBlock(inner, _) if (inner.length == 0): true;
				case SExpr(e, _):
					switch (e.kind) {
						case EBlockExpr(bStmts, tail) if (bStmts.length == 0 && tail == null): true;
						case _: false;
					}
				case _: false;
			};
			var isRedundantSelfBind = switch (s) {
				case SLocal(n, _, TMFinal, initExpr, _) if (initExpr != null):
					switch (initExpr.kind) {
						case EIdent(initName): initName == n;
						case _: false;
					}
				case _: false;
			};
			if (!isEmptyVmStrip && !isRedundantSelfBind) {
				out.push(s);
			}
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
					loweredInit = narrowAndChainFieldGuards(ctx.lowerExpr(init));
			}
			if (loweredInit != null && ty != null) {
				switch (loweredInit.kind) {
					case ELit(TLNull):
						switch (ty) {
							case TTyNullable(_):
							case _: ty = TTyNullable(ty);
						}
					case ECond(_, t, e):
						var tIsNull = switch (t.kind) { case ELit(TLNull): true; case _: false; };
						var eIsNull = switch (e.kind) { case ELit(TLNull): true; case _: false; };
						if (tIsNull || eIsNull) {
							switch (ty) {
								case TTyNullable(_):
								case _: ty = TTyNullable(ty);
							}
						} else {
							var tBase = switch (t.ty) {
								case TTyNullable(inner): inner;
								case other: other;
							};
							var eBase = switch (e.ty) {
								case TTyNullable(inner): inner;
								case other: other;
							};
							switch [tBase, eBase] {
								case [TTyNamed(tf, _, _), TTyNamed(ef, _, _)] if (tf != ef):
									// Use Dart LUB inference when ternary branches are distinct named types
									// (e.g. concrete class vs interface where BIR kept the first branch type).
									ty = null;
								case _:
							}
						}
					case ECall(TCTMethod(_, "codeUnitAt"), _):
						switch (ty) {
							case TTyNullable(inner): ty = inner;
							case _:
						}
					case ECall(TCTStaticMethod("SortedTable", "mapBuilder"), _):
						ty = null;
					case ECall(TCTMethod(recv, "get"), _):
						switch (recv.ty) {
							case TTyNamed(_, "SortedMapTable", typeArgs) if (typeArgs.length == 2):
								ty = CoreAst.nullableType(typeArgs[1]);
							case _:
						}
					case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
						var targetName = switch (ty) {
							case TTyNamed(_, tn, _): tn;
							case TTyNullable(TTyNamed(_, tn, _)): tn;
							case _: null;
						};
						if (targetName != null && !StringTools.startsWith(targetName, "AnonStruct_")) {
							loweredInit = CoreAst.mkExpr(ERecordLit(targetName, rfields), loweredInit.ty, loweredInit.span);
						}
					case EArrayLit(elems) if (elems.length > 0):
						var targetElemName:Null<String> = switch (ty) {
							case TTyArray(TTyNamed(_, tn, _), _): tn;
							case _: null;
						};
						if (targetElemName != null && !StringTools.startsWith(targetElemName, "AnonStruct_")) {
							var changed = false;
							var newElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
							for (el in elems) {
								switch (el.kind) {
									case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
										newElems.push(CoreAst.mkExpr(ERecordLit(targetElemName, rfields), el.ty, el.span));
										changed = true;
									case _:
										newElems.push(el);
								}
							}
							if (changed) {
								loweredInit = CoreAst.mkExpr(EArrayLit(newElems), loweredInit.ty, loweredInit.span);
							}
						}
						// Widen heterogeneous array literals to a shared interface if available.
						if (elems.length >= 2 && ctx.view != null) {
							switch (ty) {
								case TTyArray(TTyNamed(firstFull, firstLocal, _), ro):
									var anyDiff = false;
									var elemFullNames = new Array<String>();
									for (el in elems) {
										switch (el.ty) {
											case TTyNamed(ef, elLocal, _):
												if (elLocal != firstLocal) {
													anyDiff = true;
												}
												if (elemFullNames.indexOf(ef) < 0) {
													elemFullNames.push(ef);
												}
											case _:
										}
									}
									if (anyDiff && elemFullNames.length >= 2) {
										var commonIfaces:Null<Array<String>> = null;
										for (ef in elemFullNames) {
											var cls = ctx.view.getClass(ef);
											if (cls == null) {
												commonIfaces = null;
												break;
											}
											var ifaces = new Array<String>();
											for (ifaceTy in cls.interfaces) {
												switch (ifaceTy) {
													case TClass(inm, _) | TInterface(inm, _): ifaces.push(inm);
													case _:
												}
											}
											if (commonIfaces == null) {
												commonIfaces = ifaces;
											} else {
												var filtered = new Array<String>();
												for (ci in commonIfaces) {
													if (ifaces.indexOf(ci) >= 0) {
														filtered.push(ci);
													}
												}
												commonIfaces = filtered;
											}
										}
										if (commonIfaces != null && commonIfaces.length > 0) {
											var cFull = commonIfaces[0];
											var dotIdx = cFull.lastIndexOf(".");
											var cLocal = dotIdx >= 0 ? cFull.substr(dotIdx + 1) : cFull;
											ty = CoreAst.arrayType(CoreAst.namedType(cFull, cLocal, []), ro);
										}
									}
								case _:
							}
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
								// Keep nullable BoringResult<T?, E> payload type intact:
								// Ok(null) is valid and must not crash with `!`.
							}
						}
					case _:
				}
			}
			if (loweredInit != null && ty != null) {
				var targetIsNullable = switch (ty) {
					case TTyNullable(_): true;
					case _: false;
				};
				if (!targetIsNullable) {
					var initIsNullable = switch (loweredInit.ty) {
						case TTyNullable(_): true;
						case _: false;
					};
					var alreadyUnwrapped = switch (loweredInit.kind) {
						case EExt(DENullAssert(_)) | ELit(TLNull) | ECond(_, _, _) | EBlockExpr(_, _): true;
						case _: false;
					};
					if (initIsNullable && !alreadyUnwrapped) {
						loweredInit = CoreAst.mkExpr(EExt(DENullAssert(loweredInit)), ty, loweredInit.span);
					}
				}
			}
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
					case [EExt(DEConditionalAccess(rv, f)), ELit(TLNull)]:
						switch (rv.kind) {
							case EIdent(rn): out.push({recv: rn, field: f});
							case _:
						}
					case [ELit(TLNull), EExt(DEConditionalAccess(rv, f))]:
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
			case EExt(DEConditionalAccess(r, f)) if (f == fieldName):
				var matches = switch (r.kind) {
					case EIdent(rn): rn == recvName;
					case _: false;
				};
				matches
					? CoreAst.mkExpr(EExt(DENullAssert(expr)), nonNullTy, expr.span)
					: expr;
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
			case ECond(c, t, e):
				var nc = narrowAndChainFieldGuards(c);
				var nt = narrowAndChainFieldGuards(t);
				var ne = narrowAndChainFieldGuards(e);
				var guards = new Array<{recv:String, field:String}>();
				collectNonNullFieldGuards(nc, guards);
				for (g in guards) {
					nt = assertNonNullFieldExpr(nt, g.recv, g.field);
				}
				CoreAst.mkExpr(ECond(nc, nt, ne), cond.ty, cond.span);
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
		switch (loweredCond.ty) {
			case TTyNullable(_):
				loweredCond = CoreAst.mkExpr(
					EBinary(TBEq, loweredCond, CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), loweredCond.span)),
					CoreAst.boolType(),
					loweredCond.span
				);
			case _:
		}
		var thenStmts = lowerBlockStmts(thenBranch, ctx);
		var guards = new Array<{recv:String, field:String}>();
		collectNonNullFieldGuards(loweredCond, guards);
		for (g in guards) {
			thenStmts = assertNonNullFieldInStmts(thenStmts, g.recv, g.field);
		}
		var elseStmts:Null<Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>> = elseBranch != null
			? lowerBlockStmts(elseBranch, ctx)
			: null;
		if (elseStmts != null) {
			var eqNullGuard:Null<{recv:String, field:String}> = switch (loweredCond.kind) {
				case EBinary(TBEq, l, r):
					switch [l.kind, r.kind] {
						case [EField(recv, fname), ELit(TLNull)]:
							switch (recv.kind) {
								case EIdent(rn): {recv: rn, field: fname};
								case _: null;
							}
						case [ELit(TLNull), EField(recv, fname)]:
							switch (recv.kind) {
								case EIdent(rn): {recv: rn, field: fname};
								case _: null;
							}
						case [EExt(DEConditionalAccess(recv, fname)), ELit(TLNull)]:
							switch (recv.kind) {
								case EIdent(rn): {recv: rn, field: fname};
								case _: null;
							}
						case [ELit(TLNull), EExt(DEConditionalAccess(recv, fname))]:
							switch (recv.kind) {
								case EIdent(rn): {recv: rn, field: fname};
								case _: null;
							}
						case _: null;
					}
				case _: null;
			};
			if (eqNullGuard != null) {
				elseStmts = assertNonNullFieldInStmts(elseStmts, eqNullGuard.recv, eqNullGuard.field);
			}
		}
		return SIf(loweredCond, thenStmts, elseStmts, span);
	}

	public static function lowerWhile(
		cond:IrExpr,
		body:IrExpr,
		isDoWhile:Bool,
		span:IrSpan,
		ctx:DartLowerCtx
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		var bodyStmts = lowerBlockStmts(body, ctx);
		if (!isDoWhile) {
			switch (cond.kind) {
				case ECall(callee, callArgs) if (callArgs.length == 0):
					switch (callee.kind) {
						case EField(iterTarget, "iterator", false) if (bodyStmts.length >= 1):
							switch (bodyStmts[0]) {
								case SLocal(itemName, _, _, null, _):
									var loweredIter = ctx.lowerExpr(iterTarget);
									return SForIter(itemName, loweredIter, bodyStmts.slice(1), span);
								case _:
							}
						case EField(iterTarget, "keys", false) if (bodyStmts.length >= 1):
							switch (bodyStmts[0]) {
								case SLocal(itemName, _, _, null, _):
									var loweredIter = CoreAst.mkExpr(
										EField(ctx.lowerExpr(iterTarget), "keys"),
										ctx.lowerType(cond.ty),
										span
									);
									return SForIter(itemName, loweredIter, bodyStmts.slice(1), span);
								case _:
							}
						case _:
					}
				case _:
			}
		}
		var loweredCond = ctx.lowerExpr(cond);
		if (isNullableIrType(cond.ty)) {
			loweredCond = CoreAst.mkExpr(
				EBinary(TBEq, loweredCond, CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.boolType(), span)),
				CoreAst.boolType(),
				span
			);
		}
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
					var isStringFsError = false;
					var coveredCtorIndices = new Array<Int>();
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
						var leadingParams = new Array<{ctName:String, paramIdx:Int, varName:Null<String>, isFinal:Bool}>();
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
											leadingParams.push({
												ctName: ctName,
												paramIdx: paramIdx,
												varName: lv.name,
												isFinal: !lv.isMutable
											});
											matched = true;
										case _:
									}
								case EEnumParameter(_, _, ctName, paramIdx):
									// DeadLocalPass strips `var x =` from shadowed or-pattern bindings with 0 reads,
									// leaving bare `EEnumParameter` statements ahead of the surviving `EVar` binding.
									fallbackCtorName = ctName;
									leadingParams.push({
										ctName: ctName,
										paramIdx: paramIdx,
										varName: null,
										isFinal: true
									});
									matched = true;
								case _:
							}
							if (!matched) {
								break;
							}
							bodyStart = bodyStart + 1;
						}
						// Group leading bindings per constructor and infer shared slot names for or-patterns.
						var perCtorOrder = new Array<String>();
						var perCtorMap = new Map<String, Array<{ctName:String, paramIdx:Int, varName:Null<String>, isFinal:Bool}>>();
						for (lp in leadingParams) {
							var list = perCtorMap.get(lp.ctName);
							if (list == null) {
								list = new Array<{ctName:String, paramIdx:Int, varName:Null<String>, isFinal:Bool}>();
								perCtorMap.set(lp.ctName, list);
								perCtorOrder.push(lp.ctName);
							}
							list.push(lp);
						}
						var slotTemplates = new Array<{name:Null<String>, isFinal:Bool}>();
						for (cn in perCtorOrder) {
							var list = perCtorMap.get(cn);
							if (list != null) {
								var si = 0;
								while (si < list.length) {
									if (si >= slotTemplates.length) {
										slotTemplates.push({name: list[si].varName, isFinal: list[si].isFinal});
									} else if (slotTemplates[si].name == null && list[si].varName != null) {
										slotTemplates[si] = {name: list[si].varName, isFinal: list[si].isFinal};
									}
									si = si + 1;
								}
							}
						}
						var buildCtorFieldBindings = function(
							targetCtorName:String,
							targetCtorIdx:Null<Int>,
							targetCtorInfo:Null<{name:String, fields:Array<String>}>
						):Array<{name:String, pattern:TDartPattern}> {
							var result = new Array<{name:String, pattern:TDartPattern}>();
							var list = perCtorMap.get(targetCtorName);
							if (list == null) {
								if (c.values.length == 1 && leadingParams.length > 0) {
									list = leadingParams;
								} else {
									return result;
								}
							}
							var si = 0;
							while (si < list.length) {
								var lp = list[si];
								var fName = if (isResultEnum) {
									targetCtorIdx == 1 ? "error" : "value";
								} else if (targetCtorInfo != null && lp.paramIdx < targetCtorInfo.fields.length) {
									var rawF = targetCtorInfo.fields[lp.paramIdx];
									if (targetCtorInfo.name == "Some" && rawF == "_0") "arg0" else rawF;
								} else {
									"arg" + Std.string(lp.paramIdx);
								};
								var chosenName = lp.varName;
								var chosenFinal = lp.isFinal;
								if (chosenName == null && si < slotTemplates.length) {
									chosenName = slotTemplates[si].name;
									chosenFinal = slotTemplates[si].isFinal;
								}
								var pat:TDartPattern = (chosenName == null || chosenName == "_")
									? DPWildcard
									: DPBind(escapeDartIdent(chosenName), chosenFinal);
								result.push({name: fName, pattern: pat});
								si = si + 1;
							}
							return result;
						};
						var ctorName = if (isResultEnum) {
							ctorIdx == 0 ? "BoringOk" : (ctorIdx == 1 ? "BoringErr" : "_");
						} else if (ctorInfo != null) {
							ctorInfo.name;
						} else if (fallbackCtorName != null) {
							fallbackCtorName;
						} else {
							"_";
						};
						var fieldBindings = buildCtorFieldBindings(ctorName, ctorIdx, ctorInfo);
						if (ctorIdx != null && coveredCtorIndices.indexOf(ctorIdx) < 0) {
							coveredCtorIndices.push(ctorIdx);
						}
						var pattern:TDartPattern = if (ctorName == "_") {
							DPWildcard;
						} else if (isStringFsError) {
							DPLit(TLString(ctorName));
						} else {
							var patPrefix = isResultEnum ? null : DartImports.qualifyTypeMemberIfColliding(enumName, ctorName, ctx.view);
							DPObject(patPrefix, ctorName, fieldBindings);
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
								if (extraIdx != null && coveredCtorIndices.indexOf(extraIdx) < 0) {
									coveredCtorIndices.push(extraIdx);
								}
								var extraBindings = buildCtorFieldBindings(extraName, extraIdx, extraInfo);
								dartArms.push({
									pattern: isStringFsError
										? DPLit(TLString(extraName))
										: DPObject(isResultEnum ? null : DartImports.qualifyTypeMemberIfColliding(enumName, extraName, ctx.view), extraName, extraBindings),
									guard: null,
									body: armBody
								});
							}
							vi = vi + 1;
						}
						i = i + 1;
					}
					var effectiveDefault = loweredDefault;
					if (!isResultEnum && !isStringFsError && ctx.lookupEnumCtor != null) {
						var totalCtors = 0;
						while (ctx.lookupEnumCtor(enumName, totalCtors) != null) {
							totalCtors = totalCtors + 1;
						}
						if (totalCtors > 0 && coveredCtorIndices.length >= totalCtors) {
							effectiveDefault = null;
							dartArms = dartArms.filter(function(a) return !a.pattern.match(DPWildcard));
						}
					}
					if (isStringFsError && effectiveDefault == null && returnLast) {
						effectiveDefault = [SReturn(CoreAst.mkExpr(ELit(TLString("Other")), CoreAst.stringType(), subject.span), subject.span)];
					}
					return SExt(DSSwitchPattern(ctx.lowerExpr(enumExpr), dartArms, effectiveDefault));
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
		var isEnumIndexSubject = switch (loweredSubject.kind) {
			case EField(_, "index"): true;
			case _: false;
		};
		if ((returnLast || isEnumIndexSubject) && loweredDefault == null) {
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
						var hoisted = tryHoistVarSwitchEarlyReturn(stmts[i], ctx);
						if (hoisted != null) {
							for (hs in hoisted) {
								out.push(hs);
							}
						} else {
							out.push(lowerStmt(stmts[i], ctx));
						}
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
			var catchName = escapeDartIdent(c.local.name);
			var catchTy:Null<TType<DartTyExt>> = isUntypedCatch(c.local.ty) ? null : ctx.lowerType(c.local.ty);
			return STryCatch(tryStmts, catchName, catchTy, lowerBlockStmts(c.body, ctx), null, span);
		}
		var errName = escapeDartIdent(catches[0].local.name);
		var errRef = CoreAst.mkExpr(EIdent(errName), ctx.lowerType(catches[0].local.ty), span);
		var chain:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> = [SThrow(errRef, span)];
		var i = catches.length - 1;
		while (i >= 0) {
			var c = catches[i];
			var cName = escapeDartIdent(c.local.name);
			var bodyStmts = lowerBlockStmts(c.body, ctx);
			if (cName != errName) {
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
				withBind.push(SLocal(cName, ctx.lowerType(c.local.ty), TMFinal, boundInit, c.span));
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
		var inoutNames = collectInoutParamNames(func.args);
		if (inoutNames.length > 0) {
			bodyStmts = rewriteInoutParamsInStmts(bodyStmts, inoutNames);
		}
		switch (retTy) {
			case TTyScalar(TSBool):
				var bi = 0;
				while (bi < bodyStmts.length) {
					switch (bodyStmts[bi]) {
						case SReturn(val, rSpan) if (val != null):
							switch (val.ty) {
								case TTyNullable(TTyScalar(TSBool)):
									var coalesced = CoreAst.mkExpr(
										EExt(DEIfNull(val, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), rSpan))),
										CoreAst.boolType(),
										rSpan
									);
									bodyStmts[bi] = SReturn(coalesced, rSpan);
								case _:
							}
						case _:
					}
					bi = bi + 1;
				}
			case _:
		}
		bodyStmts = wrapBoringThrownErrIfNeeded(bodyStmts, retTy, span);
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
						name: escapeDartIdent(f.name),
						ty: ctx.lowerType(f.ty),
						isReadOnly: isFinalField || isConstField
					});
				case IFKMethod(func):
					var m = lowerMethod(f, func, false, ctx);
					if (iface.typeParams.length > 0 && m.typeParams.length > 0) {
						var filteredTps = [];
						for (mtp in m.typeParams) {
							var isIfaceTp = false;
							for (itp in iface.typeParams) {
								if (itp.name == mtp.name) {
									isIfaceTp = true;
									break;
								}
							}
							if (!isIfaceTp) {
								filteredTps.push(mtp);
							}
						}
						m.typeParams = filteredTps;
					}
					methods.push(m);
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
		if (DartLowerType.isValueTypeAbstract(abs)) {
			return [DExt(DDExtensionType(abs.name, typeParams, "value", ctx.lowerType(abs.underlying), []))];
		}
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
				name: escapeDartIdent(arg.name),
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
			name: escapeDartIdent(f.name),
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
			if (isStatic) {
				body = rewriteStaticThisInStmts(body);
			}
			if (DartLowerType.activeBeepFloatRoleMode && retTy != null && !isVoidRetType(retTy)) {
				body = promoteTailReturn(body, retTy);
			}
			if (retTy != null) {
				body = coerceReturnsInStmts(body, retTy);
			}
			var widenedLocals = new Array<String>();
			collectWidenedNullableLocals(body, widenedLocals);
			var retNonNull = retTy != null && (switch (retTy) {
				case TTyNullable(_): false;
				case _: true;
			});
			body = assertWidenedNullableLocalsInStmts(body, widenedLocals, retNonNull);
			var widenedArrayElems = new Array<{name:String, ty:TType<DartTyExt>}>();
			body = waveUCleanupStmts(body, ctx.view, widenedArrayElems, retTy);
			body = rewriteListAddAnonStructs(body, []);
			var inoutNames = collectInoutParamNames(func.args);
			if (inoutNames.length > 0) {
				body = rewriteInoutParamsInStmts(body, inoutNames);
			}
			retTy = alignReturnedInoutFnType(retTy, body);
			body = rewriteErrReturnsInBlockExprSwitches(body);
		}
		if (body != null) {
			body = wrapBoringThrownErrIfNeeded(body, retTy, f.span);
		}
		return {
			name: (!isStatic && f.name == "hashCode") ? "hashCode_" : (f.name == "new" ? "new_" : escapeDartIdent(f.name)),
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

	static function rewriteErrReturnsInBlockExprSwitches(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SLocal(n, ty, mut, init, sp) if (init != null):
					SLocal(n, ty, mut, rewriteErrReturnsInExpr(init), sp);
				case SAssign(t, op, v, sp):
					SAssign(rewriteErrReturnsInExpr(t), op, rewriteErrReturnsInExpr(v), sp);
				case SExpr(e, sp):
					SExpr(rewriteErrReturnsInExpr(e), sp);
				case SIf(c, tb, eb, sp):
					SIf(c, rewriteErrReturnsInBlockExprSwitches(tb), eb != null ? rewriteErrReturnsInBlockExprSwitches(eb) : null, sp);
				case SWhile(c, b, sp):
					SWhile(c, rewriteErrReturnsInBlockExprSwitches(b), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(rewriteErrReturnsInBlockExprSwitches(b), c, sp);
				case SForIter(it, iter, b, sp):
					SForIter(it, iter, rewriteErrReturnsInBlockExprSwitches(b), sp);
				case SForRange(it, st, en, inc, b, sp):
					SForRange(it, st, en, inc, rewriteErrReturnsInBlockExprSwitches(b), sp);
				case SBlock(b, sp):
					SBlock(rewriteErrReturnsInBlockExprSwitches(b), sp);
				case SSwitch(subj, arms, def, sp):
					var na = [];
					for (a in arms) {
						na.push({pattern: a.pattern, guard: a.guard, body: rewriteErrReturnsInBlockExprSwitches(a.body)});
					}
					SSwitch(subj, na, def != null ? rewriteErrReturnsInBlockExprSwitches(def) : null, sp);
				case SExt(DSSwitchPattern(subj, arms, def)):
					var na = [];
					for (a in arms) {
						na.push({pattern: a.pattern, guard: a.guard, body: rewriteErrReturnsInBlockExprSwitches(a.body)});
					}
					SExt(DSSwitchPattern(subj, na, def != null ? rewriteErrReturnsInBlockExprSwitches(def) : null));
				case _:
					s;
			});
		}
		return out;
	}

	static function rewriteErrReturnsInExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case EBlockExpr(stmts, tail):
				var newStmts = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
				for (st in stmts) {
					switch (st) {
						case SExt(DSSwitchPattern(subj, arms, def)):
							var na = [];
							for (arm in arms) {
								var isErrArm = switch (arm.pattern) {
									case DPObject(_, "BoringErr", _): true;
									case _: false;
								};
								var ab = isErrArm ? convertErrReturnToThrow(arm.body) : rewriteErrReturnsInBlockExprSwitches(arm.body);
								na.push({pattern: arm.pattern, guard: arm.guard, body: ab});
							}
							var nd = def != null ? rewriteErrReturnsInBlockExprSwitches(def) : null;
							newStmts.push(SExt(DSSwitchPattern(subj, na, nd)));
						case _:
							newStmts.push(rewriteErrReturnsInBlockExprSwitches([st])[0]);
					}
				}
				CoreAst.mkExpr(EBlockExpr(newStmts, tail != null ? rewriteErrReturnsInExpr(tail) : null), expr.ty, expr.span);
			case _:
				expr;
		};
	}

	static function convertErrReturnToThrow(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SReturn(val, rsp) if (val != null):
					var isBoringErrCall = switch (val.kind) {
						case ECall(TCTStaticMethod("runtime", "BoringErr"), rargs) if (rargs.length > 0): true;
						case _: false;
					};
					if (isBoringErrCall) {
						switch (val.kind) {
							case ECall(_, rargs):
								SThrow(CoreAst.mkExpr(
									ECall(TCTStaticMethod("runtime", "BoringThrownErr"), [
										rargs[0],
										CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), rsp)
									]),
									CoreAst.voidType(),
									rsp
								), rsp);
							case _: s;
						}
					} else {
						var isResultCall = switch (val.ty) {
							case TTyResult(_, _): true;
							case TTyNamed(_, local, args) if (args.length == 2 && (local == "BoringResult" || local == "Result" || local == "runtime.BoringResult")): true;
							case _: switch (val.kind) {
								case ECall(TCTStaticMethod(_, fnName), _) if (fnName == "unwindAndFail"): true;
								case _: false;
							};
						};
						if (isResultCall) {
							var errPayload = CoreAst.mkExpr(EField(val, "err0"), val.ty, rsp);
							SThrow(CoreAst.mkExpr(
								ECall(TCTStaticMethod("runtime", "BoringThrownErr"), [
									errPayload,
									CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), rsp)
								]),
								CoreAst.voidType(),
								rsp
							), rsp);
						} else {
							s;
						}
					}
				case SBlock(inner, bsp):
					SBlock(convertErrReturnToThrow(inner), bsp);
				case SIf(c, tb, eb, isp):
					SIf(c, convertErrReturnToThrow(tb), eb != null ? convertErrReturnToThrow(eb) : null, isp);
				case _:
					s;
			});
		}
		return out;
	}

	static function rewriteStaticThisInExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case EIdent("this"):
				CoreAst.mkExpr(EIdent("this_"), expr.ty, expr.span);
			case EField(r, f):
				CoreAst.mkExpr(EField(rewriteStaticThisInExpr(r), f), expr.ty, expr.span);
			case ECall(target, args):
				var newTarget = switch (target) {
					case TCTMethod(mRecv, mName):
						TCTMethod(rewriteStaticThisInExpr(mRecv), mName);
					case TCTClosure(callee):
						TCTClosure(rewriteStaticThisInExpr(callee));
					case _: target;
				};
				var newArgs = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (a in args) {
					newArgs.push(rewriteStaticThisInExpr(a));
				}
				CoreAst.mkExpr(ECall(newTarget, newArgs), expr.ty, expr.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, rewriteStaticThisInExpr(l), rewriteStaticThisInExpr(r)), expr.ty, expr.span);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, rewriteStaticThisInExpr(inner)), expr.ty, expr.span);
			case ECond(c, t, e):
				CoreAst.mkExpr(ECond(rewriteStaticThisInExpr(c), rewriteStaticThisInExpr(t), rewriteStaticThisInExpr(e)), expr.ty, expr.span);
			case EIndex(arr, idx):
				CoreAst.mkExpr(EIndex(rewriteStaticThisInExpr(arr), rewriteStaticThisInExpr(idx)), expr.ty, expr.span);
			case EArrayLit(elems):
				var newElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (el in elems) {
					newElems.push(rewriteStaticThisInExpr(el));
				}
				CoreAst.mkExpr(EArrayLit(newElems), expr.ty, expr.span);
			case ECast(inner, targetTy, ck):
				CoreAst.mkExpr(ECast(rewriteStaticThisInExpr(inner), targetTy, ck), expr.ty, expr.span);
			case ELambda(params, ret, body):
				var newBody = switch (body) {
					case TLBExpr(be): TLBExpr(rewriteStaticThisInExpr(be));
					case TLBBlock(bs): TLBBlock(rewriteStaticThisInStmts(bs));
				};
				CoreAst.mkExpr(ELambda(params, ret, newBody), expr.ty, expr.span);
			case ERecordLit(typeName, fields):
				var newFields = [];
				for (rf in fields) {
					newFields.push({name: rf.name, value: rewriteStaticThisInExpr(rf.value)});
				}
				CoreAst.mkExpr(ERecordLit(typeName, newFields), expr.ty, expr.span);
			case EBlockExpr(stmts, tail):
				CoreAst.mkExpr(EBlockExpr(rewriteStaticThisInStmts(stmts), tail != null ? rewriteStaticThisInExpr(tail) : null), expr.ty, expr.span);
			case EExt(DENullAssert(inner)):
				CoreAst.mkExpr(EExt(DENullAssert(rewriteStaticThisInExpr(inner))), expr.ty, expr.span);
			case _: expr;
		};
	}

	static function rewriteStaticThisInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (st in stmts) {
			out.push(switch (st) {
				case SLocal(n, ty, m, init, sp):
					SLocal(n, ty, m, init != null ? rewriteStaticThisInExpr(init) : null, sp);
				case SAssign(lhs, op, rhs, sp):
					SAssign(rewriteStaticThisInExpr(lhs), op, rewriteStaticThisInExpr(rhs), sp);
				case SReturn(val, sp):
					SReturn(val != null ? rewriteStaticThisInExpr(val) : null, sp);
				case SThrow(val, sp):
					SThrow(rewriteStaticThisInExpr(val), sp);
				case SExpr(e, sp):
					SExpr(rewriteStaticThisInExpr(e), sp);
				case SIf(c, tb, eb, sp):
					SIf(
						rewriteStaticThisInExpr(c),
						rewriteStaticThisInStmts(tb),
						eb != null ? rewriteStaticThisInStmts(eb) : null,
						sp
					);
				case SWhile(c, b, sp):
					SWhile(rewriteStaticThisInExpr(c), rewriteStaticThisInStmts(b), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(rewriteStaticThisInStmts(b), rewriteStaticThisInExpr(c), sp);
				case SForIter(it, iter, b, sp):
					SForIter(it, rewriteStaticThisInExpr(iter), rewriteStaticThisInStmts(b), sp);
				case SForRange(it, startE, endE, incl, b, sp):
					SForRange(it, rewriteStaticThisInExpr(startE), rewriteStaticThisInExpr(endE), incl, rewriteStaticThisInStmts(b), sp);
				case SSwitch(subj, arms, defArm, sp):
					var nextArms = [];
					for (a in arms) {
						nextArms.push({
							pattern: a.pattern,
							guard: a.guard != null ? rewriteStaticThisInExpr(a.guard) : null,
							body: rewriteStaticThisInStmts(a.body)
						});
					}
					SSwitch(
						rewriteStaticThisInExpr(subj),
						nextArms,
						defArm != null ? rewriteStaticThisInStmts(defArm) : null,
						sp
					);
				case SExt(DSSwitchPattern(subj, arms, defArm)):
					var nextArms = [];
					for (a in arms) {
						nextArms.push({
							pattern: a.pattern,
							guard: a.guard != null ? rewriteStaticThisInExpr(a.guard) : null,
							body: rewriteStaticThisInStmts(a.body)
						});
					}
					SExt(DSSwitchPattern(
						rewriteStaticThisInExpr(subj),
						nextArms,
						defArm != null ? rewriteStaticThisInStmts(defArm) : null
					));
				case STryCatch(tb, en, et, cb, fb, sp):
					STryCatch(
						rewriteStaticThisInStmts(tb),
						en,
						et,
						rewriteStaticThisInStmts(cb),
						fb != null ? rewriteStaticThisInStmts(fb) : null,
						sp
					);
				case SBlock(inner, sp):
					SBlock(rewriteStaticThisInStmts(inner), sp);
				case _: st;
			});
		}
		return out;
	}

	static function coerceReturnExpr(
		val:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		retTy:TType<DartTyExt>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var retIsNullable = switch (retTy) {
			case TTyNullable(_): true;
			case _: false;
		};
		var retIsFloat = switch (retTy) {
			case TTyFloat(_, _): true;
			case TTyNullable(TTyFloat(_, _)): true;
			case _: false;
		};
		var valIsNullable = switch (val.ty) {
			case TTyNullable(_): true;
			case _: false;
		};
		var valIsInt = switch (val.ty) {
			case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
			case _: false;
		};
		var isNullLit = switch (val.kind) {
			case ELit(TLNull): true;
			case _: false;
		};
		var isAlreadyNullAssert = switch (val.kind) {
			case EExt(DENullAssert(_)): true;
			case _: false;
		};
		if (!retIsNullable && valIsNullable && !isNullLit && !isAlreadyNullAssert) {
			return CoreAst.mkExpr(EExt(DENullAssert(val)), retTy, val.span);
		}
		if (retIsFloat && valIsInt) {
			return CoreAst.mkExpr(ECall(TCTMethod(val, "toDouble"), []), retTy, val.span);
		}
		if (retIsFloat || !retIsNullable) {
			switch (val.kind) {
				case ECond(c, t, el):
					var nt = coerceReturnExpr(t, retTy);
					var ne = coerceReturnExpr(el, retTy);
					if (nt != t || ne != el) {
						return CoreAst.mkExpr(ECond(c, nt, ne), retTy, val.span);
					}
				case EBlockExpr(bstmts, null) if (!retIsNullable && bstmts.length > 0):
					var isResultRet = switch (retTy) {
						case TTyResult(_, _) | TTyNamed(_, "BoringResult", _): true;
						case _: false;
					};
					var lastSt = bstmts[bstmts.length - 1];
					var needsThrow = switch (lastSt) {
						case SIf(_, _, _, _): !dartStmtAlwaysExits(lastSt);
						case _: false;
					};
					if (needsThrow) {
						var newB = bstmts.copy();
						var errExpr = CoreAst.mkExpr(
							ECall(TCTNew("StateError", []), [CoreAst.mkExpr(ELit(TLString("unreachable")), CoreAst.stringType(), val.span)]),
							CoreAst.voidType(),
							val.span
						);
						newB.push(SThrow(errExpr, val.span));
						val = CoreAst.mkExpr(EBlockExpr(newB, null), retTy, val.span);
					}
					if (needsThrow) {
						return val;
					}
				case EBlockExpr(bstmts, btail) if (!retIsNullable && btail != null && btail.kind.match(ELit(TLNull))):
					var newB = bstmts.copy();
					if (newB.length > 0) {
						switch (newB[newB.length - 1]) {
							case SIf(ic, itb, ieb, isp) if (itb.length > 0):
								var nt = itb.copy();
								switch (nt[nt.length - 1]) {
									case SExpr(e, esp):
										nt[nt.length - 1] = SReturn(e, esp);
										newB[newB.length - 1] = SIf(ic, nt, ieb, isp);
									case _:
								}
							case _:
						}
					}
					if (!dartStmtsAlwaysExit(newB)) {
						var errExpr = CoreAst.mkExpr(
							ECall(TCTNew("StateError", []), [CoreAst.mkExpr(ELit(TLString("unreachable")), CoreAst.stringType(), val.span)]),
							CoreAst.voidType(),
							val.span
						);
						newB.push(SThrow(errExpr, val.span));
					}
					return CoreAst.mkExpr(EBlockExpr(newB, null), retTy, val.span);
				case _:
			}
		}
		return val;
	}

	static function dartStmtAlwaysExits(s:TStmt<DartStmtExt, DartExprExt, DartTyExt>):Bool {
		return switch (s) {
			case SReturn(_, _) | SThrow(_, _): true;
			case SIf(_, thenBody, elseBody, _) if (elseBody != null && elseBody.length > 0):
				dartStmtsAlwaysExit(thenBody) && dartStmtsAlwaysExit(elseBody);
			case _: false;
		};
	}

	static function dartStmtsAlwaysExit(ss:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>):Bool {
		return ss.length > 0 && dartStmtAlwaysExits(ss[ss.length - 1]);
	}

	static function coerceReturnsInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		retTy:TType<DartTyExt>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (st in stmts) {
			out.push(switch (st) {
				case SReturn(val, sp) if (val != null):
					SReturn(coerceReturnExpr(val, retTy), sp);
				case SIf(c, tb, eb, sp):
					SIf(c, coerceReturnsInStmts(tb, retTy), eb != null ? coerceReturnsInStmts(eb, retTy) : null, sp);
				case SWhile(c, b, sp):
					SWhile(c, coerceReturnsInStmts(b, retTy), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(coerceReturnsInStmts(b, retTy), c, sp);
				case SForIter(item, iter, b, sp):
					SForIter(item, iter, coerceReturnsInStmts(b, retTy), sp);
				case SForRange(item, s, e, inc, b, sp):
					SForRange(item, s, e, inc, coerceReturnsInStmts(b, retTy), sp);
				case SBlock(inner, sp):
					SBlock(coerceReturnsInStmts(inner, retTy), sp);
				case SExt(DSSwitchPattern(subj, arms, def)):
					var newArms = [for (arm in arms) {pattern: arm.pattern, guard: arm.guard, body: coerceReturnsInStmts(arm.body, retTy)}];
					SExt(DSSwitchPattern(subj, newArms, def != null ? coerceReturnsInStmts(def, retTy) : null));
				case STryCatch(tb, cn, ct, cb, fb, sp):
					STryCatch(
						coerceReturnsInStmts(tb, retTy),
						cn,
						ct,
						cb != null ? coerceReturnsInStmts(cb, retTy) : null,
						fb != null ? coerceReturnsInStmts(fb, retTy) : null,
						sp
					);
				case _: st;
			});
		}
		return out;
	}

	static function collectWidenedNullableLocals(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		out:Array<String>
	):Void {
		for (st in stmts) {
			switch (st) {
				case SLocal(n, ty, _, init, _) if (ty != null && init != null):
					var isNullInit = switch (init.kind) {
						case ELit(TLNull): true;
						case _: false;
					};
					var isNullableTy = switch (ty) {
						case TTyNullable(_): true;
						case _: false;
					};
					if (isNullInit && isNullableTy && out.indexOf(n) < 0) {
						out.push(n);
					}
				case _:
			}
		}
	}

	static function wrapWidenedIdent(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		widened:Array<String>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case EIdent(n) if (widened.indexOf(n) >= 0):
				var nonNullTy = switch (expr.ty) {
					case TTyNullable(inner): inner;
					case _: expr.ty;
				};
				CoreAst.mkExpr(EExt(DENullAssert(expr)), nonNullTy, expr.span);
			case _: expr;
		};
	}

	static function assertWidenedNullableLocalsInExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		widened:Array<String>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case EExt(DENullAssert(_)):
				expr;
			case EField(r, f):
				var nr = wrapWidenedIdent(assertWidenedNullableLocalsInExpr(r, widened), widened);
				CoreAst.mkExpr(EField(nr, f), expr.ty, expr.span);
			case EIndex(arr, idx):
				var na = wrapWidenedIdent(assertWidenedNullableLocalsInExpr(arr, widened), widened);
				CoreAst.mkExpr(EIndex(na, assertWidenedNullableLocalsInExpr(idx, widened)), expr.ty, expr.span);
			case ECall(target, args):
				var newTarget = switch (target) {
					case TCTMethod(mRecv, mName):
						var nm = wrapWidenedIdent(assertWidenedNullableLocalsInExpr(mRecv, widened), widened);
						TCTMethod(nm, mName);
					case TCTClosure(callee):
						TCTClosure(assertWidenedNullableLocalsInExpr(callee, widened));
					case _: target;
				};
				var newArgs = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (a in args) {
					newArgs.push(assertWidenedNullableLocalsInExpr(a, widened));
				}
				CoreAst.mkExpr(ECall(newTarget, newArgs), expr.ty, expr.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(
					EBinary(op, assertWidenedNullableLocalsInExpr(l, widened), assertWidenedNullableLocalsInExpr(r, widened)),
					expr.ty,
					expr.span
				);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, assertWidenedNullableLocalsInExpr(inner, widened)), expr.ty, expr.span);
			case ECond(c, t, e):
				CoreAst.mkExpr(
					ECond(
						assertWidenedNullableLocalsInExpr(c, widened),
						assertWidenedNullableLocalsInExpr(t, widened),
						assertWidenedNullableLocalsInExpr(e, widened)
					),
					expr.ty,
					expr.span
				);
			case EArrayLit(elems):
				var newElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (el in elems) {
					newElems.push(assertWidenedNullableLocalsInExpr(el, widened));
				}
				CoreAst.mkExpr(EArrayLit(newElems), expr.ty, expr.span);
			case _: expr;
		};
	}

	static function assertWidenedNullableLocalsInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		widened:Array<String>,
		retNonNull:Bool
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var active = widened.copy();
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (st in stmts) {
			out.push(switch (st) {
				case SLocal(n, ty, m, init, sp):
					var newInit = init != null ? assertWidenedNullableLocalsInExpr(init, active) : null;
					var isNullInit = init != null && (switch (init.kind) {
						case ELit(TLNull): true;
						case _: false;
					});
					var isNullableTy = ty != null && (switch (ty) {
						case TTyNullable(_): true;
						case _: false;
					});
					if (isNullInit && isNullableTy) {
						if (active.indexOf(n) < 0) {
							active.push(n);
						}
					} else {
						active.remove(n);
					}
					SLocal(n, ty, m, newInit, sp);
				case SAssign(lhs, op, rhs, sp):
					SAssign(lhs, op, assertWidenedNullableLocalsInExpr(rhs, active), sp);
				case SReturn(val, sp) if (val != null):
					var nv = assertWidenedNullableLocalsInExpr(val, active);
					if (retNonNull) {
						nv = wrapWidenedIdent(nv, active);
					}
					SReturn(nv, sp);
				case SExpr(e, sp):
					SExpr(assertWidenedNullableLocalsInExpr(e, active), sp);
				case SIf(c, tb, eb, sp):
					SIf(
						assertWidenedNullableLocalsInExpr(c, active),
						assertWidenedNullableLocalsInStmts(tb, active, retNonNull),
						eb != null ? assertWidenedNullableLocalsInStmts(eb, active, retNonNull) : null,
						sp
					);
				case SWhile(c, b, sp):
					SWhile(
						assertWidenedNullableLocalsInExpr(c, active),
						assertWidenedNullableLocalsInStmts(b, active, retNonNull),
						sp
					);
				case SDoWhile(b, c, sp):
					SDoWhile(
						assertWidenedNullableLocalsInStmts(b, active, retNonNull),
						assertWidenedNullableLocalsInExpr(c, active),
						sp
					);
				case SForIter(item, iter, b, sp):
					var innerActive = active.copy();
					innerActive.remove(item);
					SForIter(
						item,
						assertWidenedNullableLocalsInExpr(iter, active),
						assertWidenedNullableLocalsInStmts(b, innerActive, retNonNull),
						sp
					);
				case SForRange(item, s, e, inc, b, sp):
					var innerActive = active.copy();
					innerActive.remove(item);
					SForRange(
						item,
						assertWidenedNullableLocalsInExpr(s, active),
						assertWidenedNullableLocalsInExpr(e, active),
						inc,
						assertWidenedNullableLocalsInStmts(b, innerActive, retNonNull),
						sp
					);
				case SBlock(inner, sp):
					SBlock(assertWidenedNullableLocalsInStmts(inner, active, retNonNull), sp);
				case _: st;
			});
		}
		return out;
	}

	static function collectLocalAndAssignedNamesInExpr(
		e:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		out:Array<String>
	):Void {
		switch (e.kind) {
			case EField(recv, _):
				collectLocalAndAssignedNamesInExpr(recv, out);
			case ECall(callee, args):
				switch (callee) {
					case TCTMethod(recv, _): collectLocalAndAssignedNamesInExpr(recv, out);
					case TCTClosure(inner): collectLocalAndAssignedNamesInExpr(inner, out);
					case _:
				}
				for (a in args) collectLocalAndAssignedNamesInExpr(a, out);
			case EArrayLit(elems):
				for (el in elems) collectLocalAndAssignedNamesInExpr(el, out);
			case EIndex(recv, idx):
				collectLocalAndAssignedNamesInExpr(recv, out);
				collectLocalAndAssignedNamesInExpr(idx, out);
			case EBinary(_, l, r):
				collectLocalAndAssignedNamesInExpr(l, out);
				collectLocalAndAssignedNamesInExpr(r, out);
			case EUnary(_, inner):
				collectLocalAndAssignedNamesInExpr(inner, out);
			case ECast(inner, _, _):
				collectLocalAndAssignedNamesInExpr(inner, out);
			case ECond(c, t, el):
				collectLocalAndAssignedNamesInExpr(c, out);
				collectLocalAndAssignedNamesInExpr(t, out);
				collectLocalAndAssignedNamesInExpr(el, out);
			case EBlockExpr(bStmts, tail):
				collectLocalAndAssignedNamesInStmts(bStmts, out);
				if (tail != null) collectLocalAndAssignedNamesInExpr(tail, out);
			case ELambda(params, _, body):
				for (p in params) {
					if (out.indexOf(p.name) < 0) out.push(p.name);
				}
				switch (body) {
					case TLBBlock(bstmts): collectLocalAndAssignedNamesInStmts(bstmts, out);
					case TLBExpr(bexpr): collectLocalAndAssignedNamesInExpr(bexpr, out);
				}
			case _:
		}
	}

	static function collectLocalAndAssignedNamesInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		out:Array<String>
	):Void {
		for (st in stmts) {
			switch (st) {
				case SLocal(n, _, _, init, _):
					if (out.indexOf(n) < 0) out.push(n);
					if (init != null) collectLocalAndAssignedNamesInExpr(init, out);
				case SAssign(lhs, _, rhs, _):
					switch (lhs.kind) {
						case EIdent(n): if (out.indexOf(n) < 0) out.push(n);
						case _:
					}
					collectLocalAndAssignedNamesInExpr(lhs, out);
					collectLocalAndAssignedNamesInExpr(rhs, out);
				case SExpr(e, _):
					collectLocalAndAssignedNamesInExpr(e, out);
				case SReturn(e, _) if (e != null):
					collectLocalAndAssignedNamesInExpr(e, out);
				case SThrow(e, _):
					collectLocalAndAssignedNamesInExpr(e, out);
				case SIf(cond, thenB, elseB, _):
					collectLocalAndAssignedNamesInExpr(cond, out);
					collectLocalAndAssignedNamesInStmts(thenB, out);
					if (elseB != null) collectLocalAndAssignedNamesInStmts(elseB, out);
				case SWhile(cond, body, _):
					collectLocalAndAssignedNamesInExpr(cond, out);
					collectLocalAndAssignedNamesInStmts(body, out);
				case SDoWhile(body, cond, _):
					collectLocalAndAssignedNamesInStmts(body, out);
					collectLocalAndAssignedNamesInExpr(cond, out);
				case SForIter(item, iter, body, _):
					if (out.indexOf(item) < 0) out.push(item);
					collectLocalAndAssignedNamesInExpr(iter, out);
					collectLocalAndAssignedNamesInStmts(body, out);
				case SForRange(item, s, e, _, body, _):
					if (out.indexOf(item) < 0) out.push(item);
					collectLocalAndAssignedNamesInExpr(s, out);
					collectLocalAndAssignedNamesInExpr(e, out);
					collectLocalAndAssignedNamesInStmts(body, out);
				case SBlock(inner, _):
					collectLocalAndAssignedNamesInStmts(inner, out);
				case SExt(DSSwitchPattern(subj, arms, def)):
					collectLocalAndAssignedNamesInExpr(subj, out);
					for (arm in arms) collectLocalAndAssignedNamesInStmts(arm.body, out);
					if (def != null) collectLocalAndAssignedNamesInStmts(def, out);
				case SSwitch(subj, arms, def, _):
					collectLocalAndAssignedNamesInExpr(subj, out);
					for (arm in arms) collectLocalAndAssignedNamesInStmts(arm.body, out);
					if (def != null) collectLocalAndAssignedNamesInStmts(def, out);
				case STryCatch(t, en, _, c, f, _):
					collectLocalAndAssignedNamesInStmts(t, out);
					if (en != null && en.length > 0 && out.indexOf(en) < 0) out.push(en);
					collectLocalAndAssignedNamesInStmts(c, out);
					if (f != null) collectLocalAndAssignedNamesInStmts(f, out);
				case _:
			}
		}
	}

	static function inlineClassAliases(stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>):Void {
		var localOrAssignedNames = new Array<String>();
		collectLocalAndAssignedNamesInStmts(stmts, localOrAssignedNames);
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
					if (clsName != null && initIdent != null && clsName == initIdent && localOrAssignedNames.indexOf(initIdent) < 0) {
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

	static function withoutShadowedAlias(
		aliases:Array<String>,
		targets:Array<String>,
		name:String
	):{aliases:Array<String>, targets:Array<String>} {
		var idx = aliases.indexOf(name);
		if (idx < 0) {
			return {aliases: aliases, targets: targets};
		}
		var na = new Array<String>();
		var nt = new Array<String>();
		var j = 0;
		while (j < aliases.length) {
			if (j != idx) {
				na.push(aliases[j]);
				nt.push(targets[j]);
			}
			j = j + 1;
		}
		return {aliases: na, targets: nt};
	}

	static function rewriteAliasStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		aliases:Array<String>,
		targets:Array<String>
	):Void {
		var activeAliases = aliases;
		var activeTargets = targets;
		var i = 0;
		while (i < stmts.length && activeAliases.length > 0) {
			switch (stmts[i]) {
				case SLocal(n, ty, m, init, sp):
					if (init != null) {
						stmts[i] = SLocal(n, ty, m, rewriteAliasExpr(init, activeAliases, activeTargets), sp);
					}
					var next = withoutShadowedAlias(activeAliases, activeTargets, n);
					activeAliases = next.aliases;
					activeTargets = next.targets;
				case SAssign(lhs, op, rhs, sp):
					stmts[i] = SAssign(rewriteAliasExpr(lhs, activeAliases, activeTargets), op, rewriteAliasExpr(rhs, activeAliases, activeTargets), sp);
				case SExpr(e, sp):
					stmts[i] = SExpr(rewriteAliasExpr(e, activeAliases, activeTargets), sp);
				case SReturn(e, sp) if (e != null):
					stmts[i] = SReturn(rewriteAliasExpr(e, activeAliases, activeTargets), sp);
				case SThrow(e, sp):
					stmts[i] = SThrow(rewriteAliasExpr(e, activeAliases, activeTargets), sp);
				case SIf(cond, thenB, elseB, sp):
					rewriteAliasStmts(thenB, activeAliases.copy(), activeTargets.copy());
					if (elseB != null) rewriteAliasStmts(elseB, activeAliases.copy(), activeTargets.copy());
					stmts[i] = SIf(rewriteAliasExpr(cond, activeAliases, activeTargets), thenB, elseB, sp);
				case SWhile(cond, body, sp):
					rewriteAliasStmts(body, activeAliases.copy(), activeTargets.copy());
					stmts[i] = SWhile(rewriteAliasExpr(cond, activeAliases, activeTargets), body, sp);
				case SDoWhile(body, cond, sp):
					rewriteAliasStmts(body, activeAliases.copy(), activeTargets.copy());
					stmts[i] = SDoWhile(body, rewriteAliasExpr(cond, activeAliases, activeTargets), sp);
				case SForIter(item, iter, body, sp):
					var inner = withoutShadowedAlias(activeAliases, activeTargets, item);
					if (inner.aliases.length > 0) {
						rewriteAliasStmts(body, inner.aliases.copy(), inner.targets.copy());
					}
					stmts[i] = SForIter(item, rewriteAliasExpr(iter, activeAliases, activeTargets), body, sp);
				case SForRange(item, s, e, inc, body, sp):
					var inner = withoutShadowedAlias(activeAliases, activeTargets, item);
					if (inner.aliases.length > 0) {
						rewriteAliasStmts(body, inner.aliases.copy(), inner.targets.copy());
					}
					stmts[i] = SForRange(
						item,
						rewriteAliasExpr(s, activeAliases, activeTargets),
						rewriteAliasExpr(e, activeAliases, activeTargets),
						inc,
						body,
						sp
					);
				case SBlock(inner, sp):
					rewriteAliasStmts(inner, activeAliases.copy(), activeTargets.copy());
					stmts[i] = SBlock(inner, sp);
				case SExt(DSSwitchPattern(subj, arms, def)):
					for (arm in arms) rewriteAliasStmts(arm.body, activeAliases.copy(), activeTargets.copy());
					if (def != null) rewriteAliasStmts(def, activeAliases.copy(), activeTargets.copy());
					stmts[i] = SExt(DSSwitchPattern(rewriteAliasExpr(subj, activeAliases, activeTargets), arms, def));
				case SSwitch(subj, arms, def, sp):
					for (arm in arms) rewriteAliasStmts(arm.body, activeAliases.copy(), activeTargets.copy());
					if (def != null) rewriteAliasStmts(def, activeAliases.copy(), activeTargets.copy());
					stmts[i] = SSwitch(rewriteAliasExpr(subj, activeAliases, activeTargets), arms, def, sp);
				case STryCatch(t, en, ct, c, f, sp):
					rewriteAliasStmts(t, activeAliases.copy(), activeTargets.copy());
					var catchScope = withoutShadowedAlias(activeAliases, activeTargets, en);
					if (catchScope.aliases.length > 0) {
						rewriteAliasStmts(c, catchScope.aliases.copy(), catchScope.targets.copy());
					}
					if (f != null) rewriteAliasStmts(f, activeAliases.copy(), activeTargets.copy());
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

	static function wrapBoringThrownErrIfNeeded(
		body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		retTy:TType<DartTyExt>,
		span:Null<IrSpan>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		if (!stmtsUseBoringThrownErr(body)) return body;
		var errTy:Null<TType<DartTyExt>> = switch (retTy) {
			case TTyResult(_, e):
				e;
			case TTyNamed(_, local, args) if ((local == "BoringResult" || local == "Result" || local == "runtime.BoringResult") && args.length == 2):
				args[1];
			case _: null;
		};
		if (errTy == null) return body;
		var exIdent = CoreAst.mkExpr(EIdent("__boring_ex"), CoreAst.namedType("runtime.BoringThrownErr", "runtime.BoringThrownErr", []), span);
		var payload = CoreAst.mkExpr(EField(exIdent, "payload"), errTy, span);
		var castPayload = CoreAst.mkExpr(ECast(payload, errTy, TCDowncast), errTy, span);
		var retErr = CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", "BoringErr"), [castPayload]), retTy, span);
		return [
			STryCatch(
				body,
				"__boring_ex",
				CoreAst.namedType("runtime.BoringThrownErr", "runtime.BoringThrownErr", []),
				[SReturn(retErr, span)],
				null,
				span
			)
		];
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
			case ELambda(_, _, _):
				// A closure owns its own BoringThrownErr catch boundary when returning BoringResult.
				false;
			case EExt(ext):
				switch (ext) {
					case DENullAssert(inner) | DEIsCheck(inner, _, _) | DEConditionalAccess(inner, _) | DEConstLit(inner):
						exprUsesBoringThrownErr(inner);
					case DEIfNull(l, r):
						exprUsesBoringThrownErr(l) || exprUsesBoringThrownErr(r);
					case DECascade(recv, ops):
						var hit = exprUsesBoringThrownErr(recv);
						var oi = 0;
						while (oi < ops.length && !hit) {
							if (exprUsesBoringThrownErr(ops[oi])) hit = true;
							oi = oi + 1;
						}
						hit;
					case DEIntDiv(l, r):
						exprUsesBoringThrownErr(l) || exprUsesBoringThrownErr(r);
					case DESwitchExpr(subj, arms):
						var hit = exprUsesBoringThrownErr(subj);
						var ai = 0;
						while (ai < arms.length && !hit) {
							if (exprUsesBoringThrownErr(arms[ai].value)) hit = true;
							ai = ai + 1;
						}
						hit;
					case _: false;
				}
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
				case SBlock(b, _): stmtsUseBoringThrownErr(b);
				case SForRange(_, st, en, _, b, _):
					exprUsesBoringThrownErr(st) || exprUsesBoringThrownErr(en) || stmtsUseBoringThrownErr(b);
				case SForIter(_, it, b, _):
					exprUsesBoringThrownErr(it) || stmtsUseBoringThrownErr(b);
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
			if (ta.isOptional == true || ta.defaultExpr != null || isNullableIrType(ta.ty) || (body != null && exprNullChecksVar(body, ta.id, ta.name) && !exprPassesVarUnguarded(body, ta.id, ta.name, false))) {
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
			var hasDefaultExpr = arg.defaultExpr != null;
			if (arg.isInout) {
				ty = TTyNamed("runtime.BoringSlot", "BoringSlot", [ty]);
			} else if (optionalFlags[i] && !isNullableIrType(arg.ty) && !hasDefaultExpr && !(arg.isOptional == true && hasScalarDefault)) {
				ty = CoreAst.nullableType(ty);
			}
			params.push({
				name: escapeDartIdent(arg.name),
				label: null,
				ty: ty,
				isMutable: arg.isMutable,
				isOptional: arg.isInout ? false : optionalFlags[i],
				isInout: arg.isInout,
				span: arg.span,
				defaultExpr: arg.defaultExpr
			});
			i = i + 1;
		}
		return params;
	}

	static function isVoidRetType(ty:TType<DartTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(TSVoid | TSUnit): true;
			case TTyNamed(_, name, _) if (name == "Void" || name == "void" || name == "Unit"): true;
			case _: false;
		};
	}

	static function promoteTailReturn(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		?retTy:TType<DartTyExt>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		if (stmts == null || stmts.length == 0) {
			return stmts;
		}
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		switch (out[lastIdx]) {
			case SExpr(e, sp):
				out[lastIdx] = SReturn(e, sp);
			case SIf(c, tb, eb, sp) if (eb != null && eb.length > 0):
				out[lastIdx] = SIf(c, promoteTailReturn(tb, retTy), promoteTailReturn(eb, retTy), sp);
			case SBlock(inner, sp) if (inner.length > 0):
				out[lastIdx] = SBlock(promoteTailReturn(inner, retTy), sp);
			case SLocal(n, ty, mut, init, sp) if (BirMeta.isPerceusRetTemp(n)):
				var fixedTy = switch (ty) {
					case TTyNamed(_, "Option", []) if (retTy != null):
						switch (retTy) {
							case TTyNamed(_, "Option", args) if (args.length > 0): retTy;
							case _: ty;
						}
					case _: ty;
				};
				out[lastIdx] = SLocal(n, fixedTy, mut, init, sp);
				out.push(SReturn(CoreAst.mkExpr(EIdent(n), fixedTy, sp), sp));
			case _:
		}
		return out;
	}

	static function alignReturnedInoutFnType(
		retTy:TType<DartTyExt>,
		body:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):TType<DartTyExt> {
		if (body == null || body.length == 0) {
			return retTy;
		}
		var lastParams:Null<Array<TParam<DartTyExt>>> = switch (body[body.length - 1]) {
			case SReturn(val, _) if (val != null):
				switch (val.kind) {
					case ELambda(params, _, _): params;
					case _: null;
				}
			case _: null;
		};
		if (lastParams == null) {
			return retTy;
		}
		var hasInout = false;
		for (p in lastParams) {
			if (p.isInout) hasInout = true;
		}
		if (!hasInout) {
			return retTy;
		}
		return switch (retTy) {
			case TTyExt(DTFunction(pos, named, r)):
				var nextPos = pos.copy();
				var i = 0;
				while (i < nextPos.length && i < lastParams.length) {
					if (lastParams[i].isInout) {
						nextPos[i] = lastParams[i].ty;
					}
					i = i + 1;
				}
				TTyExt(DTFunction(nextPos, named, r));
			case TTyFn(fnParams, r):
				var nextFn = fnParams.copy();
				var i = 0;
				while (i < nextFn.length && i < lastParams.length) {
					if (lastParams[i].isInout) {
						nextFn[i] = {name: nextFn[i].name, ty: lastParams[i].ty, isOptional: false};
					}
					i = i + 1;
				}
				TTyFn(nextFn, r);
			case _: retTy;
		};
	}

	static function collectInoutParamNames(args:Array<IrVar>):Array<String> {
		var out = new Array<String>();
		for (arg in args) {
			if (arg.isInout) {
				out.push(escapeDartIdent(arg.name));
			}
		}
		return out;
	}

	static function removeInoutNames(inoutNames:Array<String>, shadowed:Array<String>):Array<String> {
		if (shadowed.length == 0 || inoutNames.length == 0) return inoutNames;
		var out = new Array<String>();
		for (n in inoutNames) {
			if (shadowed.indexOf(n) < 0) out.push(n);
		}
		return out;
	}

	static function collectCorePatternBinds(pat:TPattern<DartStmtExt, DartExprExt, DartTyExt>, out:Array<String>):Void {
		switch (pat) {
			case PBind(name, _):
				out.push(name);
			case PEnum(_, _, args):
				for (a in args) collectCorePatternBinds(a, out);
			case PRecord(fields):
				for (f in fields) collectCorePatternBinds(f.pattern, out);
			case POr(patterns):
				for (p in patterns) collectCorePatternBinds(p, out);
			case PWildcard | PLit(_):
		}
	}

	static function collectDartPatternBinds(pat:TDartPattern, out:Array<String>):Void {
		switch (pat) {
			case DPBind(name, _):
				out.push(name);
			case DPObject(_, _, fields):
				for (f in fields) collectDartPatternBinds(f.pattern, out);
			case DPOr(patterns):
				for (p in patterns) collectDartPatternBinds(p, out);
			case DPWildcard | DPLit(_):
		}
	}

	static function rewriteInoutParamsInStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		inoutNames:Array<String>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		var active = inoutNames;
		for (s in stmts) {
			out.push(rewriteInoutParamsInStmt(s, active));
			switch (s) {
				case SLocal(name, _, _, _, _) if (active.indexOf(name) >= 0):
					active = removeInoutNames(active, [name]);
				case _:
			}
		}
		return out;
	}

	static function rewriteInoutParamsInStmt(
		s:TStmt<DartStmtExt, DartExprExt, DartTyExt>,
		inoutNames:Array<String>
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (s) {
			case SLocal(name, ty, mut, init, sp):
				SLocal(name, ty, mut, init != null ? rewriteInoutParamsInExpr(init, inoutNames) : null, sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(rewriteInoutParamsInExpr(lhs, inoutNames), op, rewriteInoutParamsInExpr(rhs, inoutNames), sp);
			case SExpr(e, sp):
				SExpr(rewriteInoutParamsInExpr(e, inoutNames), sp);
			case SReturn(val, sp):
				SReturn(val != null ? rewriteInoutParamsInExpr(val, inoutNames) : null, sp);
			case SThrow(val, sp):
				SThrow(rewriteInoutParamsInExpr(val, inoutNames), sp);
			case SIf(cond, tb, eb, sp):
				SIf(
					rewriteInoutParamsInExpr(cond, inoutNames),
					rewriteInoutParamsInStmts(tb, inoutNames),
					eb != null ? rewriteInoutParamsInStmts(eb, inoutNames) : null,
					sp
				);
			case SWhile(cond, body, sp):
				SWhile(rewriteInoutParamsInExpr(cond, inoutNames), rewriteInoutParamsInStmts(body, inoutNames), sp);
			case SDoWhile(body, cond, sp):
				SDoWhile(rewriteInoutParamsInStmts(body, inoutNames), rewriteInoutParamsInExpr(cond, inoutNames), sp);
			case SForIter(it, iter, body, sp):
				var bodyInout = removeInoutNames(inoutNames, [it]);
				SForIter(it, rewriteInoutParamsInExpr(iter, inoutNames), rewriteInoutParamsInStmts(body, bodyInout), sp);
			case SForRange(it, st, en, inc, body, sp):
				var bodyInout = removeInoutNames(inoutNames, [it]);
				SForRange(
					it,
					rewriteInoutParamsInExpr(st, inoutNames),
					rewriteInoutParamsInExpr(en, inoutNames),
					inc,
					rewriteInoutParamsInStmts(body, bodyInout),
					sp
				);
			case SSwitch(subj, arms, def, sp):
				var nextArms = [for (a in arms) {
					pattern: a.pattern,
					guard: a.guard != null ? rewriteInoutParamsInExpr(a.guard, inoutNames) : null,
					body: rewriteInoutParamsInStmts(a.body, inoutNames)
				}];
				SSwitch(
					rewriteInoutParamsInExpr(subj, inoutNames),
					nextArms,
					def != null ? rewriteInoutParamsInStmts(def, inoutNames) : null,
					sp
				);
			case SExt(DSSwitchPattern(subj, arms, def)):
				var nextArms = [for (a in arms) {
					var binds = new Array<String>();
					collectDartPatternBinds(a.pattern, binds);
					var armInout = removeInoutNames(inoutNames, binds);
					{
						pattern: a.pattern,
						guard: a.guard != null ? rewriteInoutParamsInExpr(a.guard, armInout) : null,
						body: rewriteInoutParamsInStmts(a.body, armInout)
					};
				}];
				SExt(DSSwitchPattern(
					rewriteInoutParamsInExpr(subj, inoutNames),
					nextArms,
					def != null ? rewriteInoutParamsInStmts(def, inoutNames) : null
				));
			case SBlock(inner, sp):
				SBlock(rewriteInoutParamsInStmts(inner, inoutNames), sp);
			case STryCatch(tb, catchName, catchTy, cb, fb, sp):
				var catchInout = catchName != null ? removeInoutNames(inoutNames, [catchName]) : inoutNames;
				STryCatch(
					rewriteInoutParamsInStmts(tb, inoutNames),
					catchName,
					catchTy,
					rewriteInoutParamsInStmts(cb, catchInout),
					fb != null ? rewriteInoutParamsInStmts(fb, inoutNames) : null,
					sp
				);
			case _: s;
		};
	}

	static function rewriteInoutParamsInExpr(
		e:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		inoutNames:Array<String>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var kind = switch (e.kind) {
			case EIdent(name) if (inoutNames.indexOf(name) >= 0):
				EField(e, "value");
			case EBinary(op, l, r):
				EBinary(op, rewriteInoutParamsInExpr(l, inoutNames), rewriteInoutParamsInExpr(r, inoutNames));
			case EUnary(op, inner):
				EUnary(op, rewriteInoutParamsInExpr(inner, inoutNames));
			case EField(recv, fname):
				EField(rewriteInoutParamsInExpr(recv, inoutNames), fname);
			case EIndex(recv, idx):
				EIndex(rewriteInoutParamsInExpr(recv, inoutNames), rewriteInoutParamsInExpr(idx, inoutNames));
			case ECast(inner, ty, ck):
				ECast(rewriteInoutParamsInExpr(inner, inoutNames), ty, ck);
			case ECond(c, t, el):
				ECond(
					rewriteInoutParamsInExpr(c, inoutNames),
					rewriteInoutParamsInExpr(t, inoutNames),
					rewriteInoutParamsInExpr(el, inoutNames)
				);
			case EArrayLit(elems):
				var next = [];
				for (el in elems) next.push(rewriteInoutParamsInExpr(el, inoutNames));
				EArrayLit(next);
			case ETupleLit(elems):
				var next = [];
				for (el in elems) next.push(rewriteInoutParamsInExpr(el, inoutNames));
				ETupleLit(next);
			case ERecordLit(typeName, fields):
				var nextFields = [];
				for (f in fields) {
					nextFields.push({name: f.name, value: rewriteInoutParamsInExpr(f.value, inoutNames)});
				}
				ERecordLit(typeName, nextFields);
			case EExt(ext):
				switch (ext) {
					case DENullAssert(inner):
						EExt(DENullAssert(rewriteInoutParamsInExpr(inner, inoutNames)));
					case DEIsCheck(inner, target, negated):
						EExt(DEIsCheck(rewriteInoutParamsInExpr(inner, inoutNames), target, negated));
					case DEIfNull(left, right):
						EExt(DEIfNull(rewriteInoutParamsInExpr(left, inoutNames), rewriteInoutParamsInExpr(right, inoutNames)));
					case DEConditionalAccess(recv, member):
						EExt(DEConditionalAccess(rewriteInoutParamsInExpr(recv, inoutNames), member));
					case DECascade(recv, ops):
						EExt(DECascade(
							rewriteInoutParamsInExpr(recv, inoutNames),
							[for (op in ops) rewriteInoutParamsInExpr(op, inoutNames)]
						));
					case DEPrefixedRef(_, _):
						EExt(ext);
					case DEConstLit(inner):
						EExt(DEConstLit(rewriteInoutParamsInExpr(inner, inoutNames)));
					case DESwitchExpr(subject, arms):
						var nextArms = [for (a in arms) {
							var binds = new Array<String>();
							collectDartPatternBinds(a.pattern, binds);
							var armInout = removeInoutNames(inoutNames, binds);
							{
								pattern: a.pattern,
								value: rewriteInoutParamsInExpr(a.value, armInout)
							};
						}];
						EExt(DESwitchExpr(rewriteInoutParamsInExpr(subject, inoutNames), nextArms));
					case DEIntDiv(left, right):
						EExt(DEIntDiv(rewriteInoutParamsInExpr(left, inoutNames), rewriteInoutParamsInExpr(right, inoutNames)));
				}
			case ECall(target, args):
				var nextArgs = [];
				for (a in args) {
					var keepSlot = switch (a.kind) {
						case EIdent(name) if (inoutNames.indexOf(name) >= 0):
							switch (a.ty) {
								case TTyNamed(_, "BoringSlot", _) | TTyNamed("runtime.BoringSlot", _, _): true;
								case _: false;
							}
						case _: false;
					};
					nextArgs.push(keepSlot ? a : rewriteInoutParamsInExpr(a, inoutNames));
				}
				var nextTarget = switch (target) {
					case TCTMethod(recv, m): TCTMethod(rewriteInoutParamsInExpr(recv, inoutNames), m);
					case TCTClosure(cl): TCTClosure(rewriteInoutParamsInExpr(cl, inoutNames));
					case _: target;
				};
				ECall(nextTarget, nextArgs);
			case EBlockExpr(stmts, tail):
				EBlockExpr(
					rewriteInoutParamsInStmts(stmts, inoutNames),
					tail != null ? rewriteInoutParamsInExpr(tail, inoutNames) : null
				);
			case ELambda(params, ret, body):
				var filtered = [];
				for (n in inoutNames) {
					var shadowed = false;
					for (p in params) {
						if (p.name == n) shadowed = true;
					}
					if (!shadowed) filtered.push(n);
				}
				var nextBody = switch (body) {
					case TLBExpr(be): TLBExpr(rewriteInoutParamsInExpr(be, filtered));
					case TLBBlock(bs): TLBBlock(rewriteInoutParamsInStmts(bs, filtered));
				};
				ELambda(params, ret, nextBody);
			case _: e.kind;
		};
		return {kind: kind, ty: e.ty, span: e.span};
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

	static function condGuardsVarNullCheck(expr:IrExpr, varId:Int, varName:String, expectNotNull:Bool):Bool {
		return switch (unwrapMeta(expr).kind) {
			case EBinOp(BONotEq, lhs, rhs) if (expectNotNull):
				(isLocalMatchingDart(lhs, varId, varName) && isNullConstPattern(rhs))
				|| (isLocalMatchingDart(rhs, varId, varName) && isNullConstPattern(lhs));
			case EBinOp(BOEq, lhs, rhs) if (!expectNotNull):
				(isLocalMatchingDart(lhs, varId, varName) && isNullConstPattern(rhs))
				|| (isLocalMatchingDart(rhs, varId, varName) && isNullConstPattern(lhs));
			case EBinOp(BOBoolAnd, lhs, rhs) if (expectNotNull):
				condGuardsVarNullCheck(lhs, varId, varName, true) || condGuardsVarNullCheck(rhs, varId, varName, true);
			case EBinOp(BOBoolOr, lhs, rhs) if (!expectNotNull):
				condGuardsVarNullCheck(lhs, varId, varName, false) || condGuardsVarNullCheck(rhs, varId, varName, false);
			case _:
				false;
		};
	}

	static function exprPassesVarUnguarded(expr:IrExpr, varId:Int, varName:String, guarded:Bool):Bool {
		return switch (expr.kind) {
			case EBinOp(BOEq | BONotEq, lhs, rhs):
				var isNullCheck = (isLocalMatchingDart(lhs, varId, varName) && isNullConstPattern(rhs))
					|| (isLocalMatchingDart(rhs, varId, varName) && isNullConstPattern(lhs));
				if (isNullCheck) false
				else exprPassesVarUnguarded(lhs, varId, varName, guarded) || exprPassesVarUnguarded(rhs, varId, varName, guarded);
			case EBinOp(BOBoolAnd, lhs, rhs):
				exprPassesVarUnguarded(lhs, varId, varName, guarded)
				|| exprPassesVarUnguarded(rhs, varId, varName, guarded || condGuardsVarNullCheck(lhs, varId, varName, true));
			case EBinOp(_, lhs, rhs):
				exprPassesVarUnguarded(lhs, varId, varName, guarded) || exprPassesVarUnguarded(rhs, varId, varName, guarded);
			case EUnOp(_, _, op):
				exprPassesVarUnguarded(op, varId, varName, guarded);
			case EIf(cond, thenB, elseB):
				var thenGuarded = guarded || condGuardsVarNullCheck(cond, varId, varName, true);
				var elseGuarded = guarded || condGuardsVarNullCheck(cond, varId, varName, false);
				exprPassesVarUnguarded(cond, varId, varName, guarded)
				|| exprPassesVarUnguarded(thenB, varId, varName, thenGuarded)
				|| (elseB != null && exprPassesVarUnguarded(elseB, varId, varName, elseGuarded));
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprPassesVarUnguarded(stmts[i], varId, varName, guarded)) return true;
					i = i + 1;
				}
				false;
			case EReturn(val):
				val != null && exprPassesVarUnguarded(val, varId, varName, guarded);
			case EVar(_, init):
				init != null && exprPassesVarUnguarded(init, varId, varName, guarded);
			case EWhile(cond, body, _):
				exprPassesVarUnguarded(cond, varId, varName, guarded) || exprPassesVarUnguarded(body, varId, varName, guarded);
			case ERangeFor(_, s, e, b):
				exprPassesVarUnguarded(s, varId, varName, guarded) || exprPassesVarUnguarded(e, varId, varName, guarded) || exprPassesVarUnguarded(b, varId, varName, guarded);
			case ESwitch(subj, cases, def, _):
				if (exprPassesVarUnguarded(subj, varId, varName, guarded)) return true;
				var ci = 0;
				while (ci < cases.length) {
					if (exprPassesVarUnguarded(cases[ci].body, varId, varName, guarded)) return true;
					ci = ci + 1;
				}
				def != null && exprPassesVarUnguarded(def, varId, varName, guarded);
			case ECall(callee, args):
				if (exprPassesVarUnguarded(callee, varId, varName, guarded)) return true;
				var ai = 0;
				while (ai < args.length) {
					if (!guarded && isLocalMatchingDart(args[ai], varId, varName)) return true;
					if (exprPassesVarUnguarded(args[ai], varId, varName, guarded)) return true;
					ai = ai + 1;
				}
				false;
			case ENew(_, _, args):
				var ai = 0;
				while (ai < args.length) {
					if (!guarded && isLocalMatchingDart(args[ai], varId, varName)) return true;
					if (exprPassesVarUnguarded(args[ai], varId, varName, guarded)) return true;
					ai = ai + 1;
				}
				false;
			case EMeta(_, inner):
				exprPassesVarUnguarded(inner, varId, varName, guarded);
			case _:
				false;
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
					case ICFloat(s):
						var norm = switch (s) {
							case "NaN" | "nan": "double.nan";
							case "Infinity" | "+Infinity" | "inf" | "+inf": "double.infinity";
							case "-Infinity" | "-inf": "double.negativeInfinity";
							case _: s;
						};
						DPLit(TLFloat(norm, 64));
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
		return DartLowerExpr.escapeDartIdent(name);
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
		var base = field.name == "hashCode" ? "hashCodeValue" : (field.name == "new" ? "new_" : field.name);
		var isAccessor = StringTools.startsWith(field.name, "get_") || StringTools.startsWith(field.name, "set_");
		return field.isPublic || isAccessor || hasBirMeta(field.meta, "allow") ? escapeDartIdent(base) : "_" + base;
	}

	public static function dartInterfaceMemberName(field:IrField):String {
		var base = field.name == "hashCode" ? "hashCodeValue" : (field.name == "new" ? "new_" : field.name);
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

	static function findRecordFieldTypesByShortName(
		shortTyName:String,
		view:Null<brbr.ir.IrView>
	):Null<Array<{name:String, targetName:String}>> {
		if (view == null || view.program == null) {
			return null;
		}
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDTypedef(td) if (td.name == shortTyName || shortName(td.fullName) == shortTyName):
						var cur:Null<IrType> = td.target;
						var guard = 0;
						while (cur != null && guard < 8) {
							guard = guard + 1;
							switch (cur) {
								case TNull(inner) | TTypeRef(inner): cur = inner;
								case TTypedef(_, _, _, inner): cur = inner;
								case TAnon(_, afs):
									var out = new Array<{name:String, targetName:String}>();
									for (af in afs) {
										var fCur:Null<IrType> = af.ty;
										var fg = 0;
										while (fCur != null && fg < 4) {
											fg = fg + 1;
											switch (fCur) {
												case TNull(inner) | TTypeRef(inner): fCur = inner;
												case TTypedef(_, ffn, _, _):
													out.push({name: af.name, targetName: shortName(ffn)});
													fCur = null;
												case _:
													fCur = null;
											}
										}
									}
									return out;
								case _:
									cur = null;
							}
						}
					case _:
				}
			}
		}
		return null;
	}

	static function rewriteAnonStructInExpr(
		e:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		targetName:String,
		?view:brbr.ir.IrView
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		if (StringTools.startsWith(targetName, "AnonStruct_")) {
			return e;
		}
		return switch (e.kind) {
			case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
				var ftList = findRecordFieldTypesByShortName(targetName, view);
				var newFields = if (ftList != null) {
					[for (rf in rfields) {
						var nv = rf.value;
						for (ft in ftList) {
							if (ft.name == rf.name) {
								nv = rewriteAnonStructInExpr(rf.value, ft.targetName, view);
								break;
							}
						}
						{name: rf.name, value: nv};
					}];
				} else {
					rfields;
				};
				CoreAst.mkExpr(ERecordLit(targetName, newFields), e.ty, e.span);
			case ECond(c, t, el):
				var nt = rewriteAnonStructInExpr(t, targetName, view);
				var nel = rewriteAnonStructInExpr(el, targetName, view);
				(nt != t || nel != el) ? CoreAst.mkExpr(ECond(c, nt, nel), e.ty, e.span) : e;
			case _: e;
		};
	}

	static function findWidenedElem(
		arr:Array<{name:String, ty:TType<DartTyExt>}>,
		name:String
	):Null<TType<DartTyExt>> {
		for (entry in arr) {
			if (entry.name == name) {
				return entry.ty;
			}
		}
		return null;
	}

	static function fixCompStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		accName:String,
		elemTy:TType<DartTyExt>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var accTy = CoreAst.arrayType(elemTy, false);
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SForRange(n, st, en, inc, b, sp):
					SForRange(n, st, en, inc, fixCompStmts(b, accName, elemTy), sp);
				case SForIter(n, it, b, sp):
					SForIter(n, it, fixCompStmts(b, accName, elemTy), sp);
				case SWhile(c, b, sp):
					SWhile(c, fixCompStmts(b, accName, elemTy), sp);
				case SIf(c, tb, eb, sp):
					SIf(c, fixCompStmts(tb, accName, elemTy), eb != null ? fixCompStmts(eb, accName, elemTy) : null, sp);
				case SBlock(b, sp):
					SBlock(fixCompStmts(b, accName, elemTy), sp);
				case SExt(DSSwitchPattern(subj, arms, defArm)):
					var newArms = new Array();
					for (arm in arms) {
						var nb = arm.body;
						switch (arm.pattern) {
							case DPObject(_, "BoringOk", _):
								if (nb.length > 0) {
									var last = nb[nb.length - 1];
									switch (last) {
										case SExpr(e, lsp):
											nb = nb.slice(0, nb.length - 1);
											nb.push(SExpr(CoreAst.mkExpr(
												ECall(TCTMethod(CoreAst.mkExpr(EIdent(accName), accTy, lsp), "add"), [e]),
												CoreAst.voidType(),
												lsp
											), lsp));
										case _:
									}
								}
							case DPObject(_, "BoringErr", _):
								var eb = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
								for (bs in nb) {
									switch (bs) {
										case SReturn(re, rsp) if (re != null):
											switch (re.kind) {
												case ECall(TCTStaticMethod(_, "BoringErr"), rargs) if (rargs.length == 1):
													var thrown = CoreAst.mkExpr(
														ECall(TCTStaticMethod("runtime", "BoringThrownErr"), [
															rargs[0],
															CoreAst.mkExpr(ELit(TLString("")), CoreAst.stringType(), rsp)
														]),
														CoreAst.namedType("runtime.BoringThrownErr", "runtime.BoringThrownErr", []),
														rsp
													);
													eb.push(SThrow(thrown, rsp));
												case _:
													eb.push(bs);
											}
										case _:
											eb.push(bs);
									}
								}
								nb = eb;
							case _:
								nb = fixCompStmts(nb, accName, elemTy);
						}
						newArms.push({pattern: arm.pattern, guard: arm.guard, body: nb});
					}
					var ndef = defArm != null ? fixCompStmts(defArm, accName, elemTy) : null;
					SExt(DSSwitchPattern(subj, newArms, ndef));
				case _: s;
			});
		}
		return out;
	}

	static function rewriteListAddAnonStructs(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		listElems:Array<{name:String, elemName:String}>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var scope = listElems.copy();
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, mut, init, sp):
					if (ty != null) {
						switch (ty) {
							case TTyArray(TTyNamed(_, elemName, _), _) if (!StringTools.startsWith(elemName, "AnonStruct_")):
								scope.push({name: name, elemName: elemName});
							case _:
						}
					}
					out.push(s);
				case SExpr({kind: ECall(TCTMethod({kind: EIdent(arrName)}, "add"), [{kind: ERecordLit(rn, rfields), ty: rty, span: rsp}]), ty: cty, span: csp}, sp)
					if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
					var matched:Null<String> = null;
					for (entry in scope) {
						if (entry.name == arrName) {
							matched = entry.elemName;
						}
					}
					if (matched != null) {
						var newRec = CoreAst.mkExpr(ERecordLit(matched, rfields), rty, rsp);
						var newRecv = CoreAst.mkExpr(EIdent(arrName), TTyArray(TTyNamed(matched, matched, []), null), csp);
						var newCall = CoreAst.mkExpr(ECall(TCTMethod(newRecv, "add"), [newRec]), cty, csp);
						out.push(SExpr(newCall, sp));
					} else {
						out.push(s);
					}
				case SIf(c, tb, eb, sp):
					out.push(SIf(c, rewriteListAddAnonStructs(tb, scope), eb != null ? rewriteListAddAnonStructs(eb, scope) : null, sp));
				case SWhile(c, b, sp):
					out.push(SWhile(c, rewriteListAddAnonStructs(b, scope), sp));
				case SForRange(n, st, en, inc, b, sp):
					out.push(SForRange(n, st, en, inc, rewriteListAddAnonStructs(b, scope), sp));
				case SForIter(n, it, b, sp):
					out.push(SForIter(n, it, rewriteListAddAnonStructs(b, scope), sp));
				case SBlock(b, sp):
					out.push(SBlock(rewriteListAddAnonStructs(b, scope), sp));
				case SSwitch(subj, arms, defArm, sp):
					var newArms = [];
					for (arm in arms) {
						newArms.push({
							pattern: arm.pattern,
							guard: arm.guard,
							body: rewriteListAddAnonStructs(arm.body, scope)
						});
					}
					out.push(SSwitch(subj, newArms, defArm != null ? rewriteListAddAnonStructs(defArm, scope) : null, sp));
				case SExt(DSSwitchPattern(subj, arms, defArm)):
					var newArms = [];
					for (arm in arms) {
						newArms.push({
							pattern: arm.pattern,
							guard: arm.guard,
							body: rewriteListAddAnonStructs(arm.body, scope)
						});
					}
					out.push(SExt(DSSwitchPattern(subj, newArms, defArm != null ? rewriteListAddAnonStructs(defArm, scope) : null)));
				case _:
					out.push(s);
			}
		}
		return out;
	}

	static function findMapBuilderPutTypes(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		builderName:String
	):Null<{k:TType<DartTyExt>, v:TType<DartTyExt>}> {
		for (s in stmts) {
			var found:Null<{k:TType<DartTyExt>, v:TType<DartTyExt>}> = switch (s) {
				case SExpr({kind: ECall(TCTMethod({kind: EIdent(rn)}, "put"), [kArg, vArg])}, _) if (rn == builderName):
					{k: kArg.ty, v: vArg.ty};
				case SIf(_, tb, eb, _):
					var f = findMapBuilderPutTypes(tb, builderName);
					f != null ? f : (eb != null ? findMapBuilderPutTypes(eb, builderName) : null);
				case SWhile(_, b, _):
					findMapBuilderPutTypes(b, builderName);
				case SForRange(_, _, _, _, b, _):
					findMapBuilderPutTypes(b, builderName);
				case SForIter(_, _, b, _):
					findMapBuilderPutTypes(b, builderName);
				case SBlock(b, _):
					findMapBuilderPutTypes(b, builderName);
				case _:
					null;
			};
			if (found != null) {
				return found;
			}
		}
		return null;
	}

	static function waveUCleanupExpr(
		e:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		view:Null<brbr.ir.IrView>,
		widenedArrayElems:Array<{name:String, ty:TType<DartTyExt>}>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (e.kind) {
			case EBlockExpr(stmts, tail):
				var ns = waveUCleanupStmts(stmts, view, widenedArrayElems);
				var nt = tail != null ? waveUCleanupExpr(tail, view, widenedArrayElems) : null;
				if (tail != null) {
					switch (tail.kind) {
						case EIdent("__comp"):
							var elemTy = switch (e.ty) {
								case TTyArray(et, _): et;
								case _: tail.ty;
							};
							ns = fixCompStmts(ns, "__comp", elemTy);
						case _:
					}
				}
				CoreAst.mkExpr(EBlockExpr(ns, nt), e.ty, e.span);
			case EBinary(op, lhs, rhs):
				var nl = waveUCleanupExpr(lhs, view, widenedArrayElems);
				var nr = waveUCleanupExpr(rhs, view, widenedArrayElems);
				if ((op == TBEq || op == TBNotEq) && view != null) {
					switch [nl.ty, nr.kind] {
						case [TTyNamed(enumFull, enumLocal, _), EIdent(ctorName)]:
							var en = view.getEnum(enumFull);
							if (en != null) {
								var found = false;
								for (c in en.ctors) {
									if (c.name == ctorName) {
										found = true;
										break;
									}
								}
								if (found) {
									nr = CoreAst.mkExpr(
										EField(CoreAst.mkExpr(EIdent(enumLocal), nl.ty, nr.span), ctorName),
										nl.ty,
										nr.span
									);
								}
							}
						case _:
					}
				}
				CoreAst.mkExpr(EBinary(op, nl, nr), e.ty, e.span);
			case ECall(callee, args):
				var na = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				for (a in args) {
					na.push(waveUCleanupExpr(a, view, widenedArrayElems));
				}
				CoreAst.mkExpr(ECall(callee, na), e.ty, e.span);
			case ECond(c, t, el):
				CoreAst.mkExpr(ECond(
					waveUCleanupExpr(c, view, widenedArrayElems),
					waveUCleanupExpr(t, view, widenedArrayElems),
					waveUCleanupExpr(el, view, widenedArrayElems)
				), e.ty, e.span);
			case _: e;
		};
	}

	static function waveUCleanupStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		view:Null<brbr.ir.IrView>,
		widenedArrayElems:Array<{name:String, ty:TType<DartTyExt>}>,
		?retTy:Null<TType<DartTyExt>>
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var declaredHere = new Array<String>();
		var out = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, mut, init, sp):
					if (init != null) {
						switch (init.kind) {
							case EIdent(rname) if (rname == name):
								// Skip self-referencing `final T x = x;` emitted for abstract factory lowering.
								continue;
							case _:
						}
					}
					var newInit = init != null ? waveUCleanupExpr(init, view, widenedArrayElems) : null;
					var newTy = ty;
					if (declaredHere.indexOf(name) >= 0) {
						if (newInit != null) {
							out.push(SAssign(CoreAst.mkExpr(EIdent(name), newTy != null ? newTy : newInit.ty, sp), null, newInit, sp));
						}
						continue;
					}
					declaredHere.push(name);
					if (newInit != null && newTy == null) {
						switch (newInit.kind) {
							case ECall(TCTStaticMethod("SortedTable", "mapBuilder"), _):
								var kv = findMapBuilderPutTypes(stmts, name);
								if (kv != null) {
									newTy = TTyNamed("SortedMapTableBuilder", "SortedMapTableBuilder", [kv.k, kv.v]);
								}
							case _:
						}
					}
					if (newInit != null && newTy != null) {
						switch [newTy, newInit.kind] {
							case [TTyNamed(_, "SortedMapTable", params), ECall(TCTNew("SortedMap", _), [])]
								| [TTyNamed(_, "SortedMapTable", params), ECall(TCTStaticMethod("SortedMap", "SortedMap"), [])]
								if (params.length == 2):
								var kTy = params[0];
								var emptyKeys = CoreAst.mkExpr(EArrayLit([]), TTyArray(kTy, null), newInit.span);
								var emptyVals = CoreAst.mkExpr(EArrayLit([]), TTyArray(params[1], null), newInit.span);
								var cmpTargetTy = CoreAst.namedType("Comparable", "Comparable", [CoreAst.nullableType(CoreAst.namedType("Object", "Object", []))]);
								var aIdent = CoreAst.mkExpr(EIdent("a"), kTy, newInit.span);
								var bIdent = CoreAst.mkExpr(EIdent("b"), kTy, newInit.span);
								var aCast = CoreAst.mkExpr(ECast(aIdent, cmpTargetTy, TCDowncast), cmpTargetTy, newInit.span);
								var cmpCall = CoreAst.mkExpr(ECall(TCTMethod(aCast, "compareTo"), [bIdent]), CoreAst.int32Type(), newInit.span);
								var cmpLambda = CoreAst.mkExpr(ELambda(
									[
										{name: "a", ty: kTy, isOptional: false, label: null, isMutable: false, isInout: false, span: newInit.span},
										{name: "b", ty: kTy, isOptional: false, label: null, isMutable: false, isInout: false, span: newInit.span}
									],
									CoreAst.int32Type(),
									TLBExpr(cmpCall)
								), CoreAst.voidType(), newInit.span);
								newInit = CoreAst.mkExpr(ECall(TCTNew("SortedMapTable", params), [emptyKeys, emptyVals, cmpLambda]), newTy, newInit.span);
							case _:
						}
					}
					if (newInit != null && newTy != null) {
						var targetName:Null<String> = switch (newTy) {
							case TTyNamed(_, tn, _): tn;
							case TTyNullable(TTyNamed(_, tn, _)): tn;
							case _: null;
						};
						if (targetName != null) {
							newInit = rewriteAnonStructInExpr(newInit, targetName, view);
						}
						switch [newTy, newInit.kind] {
							case [TTyArray(et, _), EArrayLit(elems)] if (elems.length >= 2):
								var isNamedElem = switch (et) {
									case TTyNamed(_, _, _): true;
									case _: false;
								};
								if (isNamedElem) {
									// Replace entry immutably so sibling scopes stay isolated.
									var replaced = false;
									for (ei in 0...widenedArrayElems.length) {
										if (widenedArrayElems[ei].name == name) {
											widenedArrayElems[ei] = {name: name, ty: et};
											replaced = true;
											break;
										}
									}
									if (!replaced) {
										widenedArrayElems.push({name: name, ty: et});
									}
								}
							case [TTyNamed(curFull, _, _), EIndex(recv, _)] if (view != null):
								switch (recv.kind) {
									case EIdent(arrName):
										var wElem = findWidenedElem(widenedArrayElems, arrName);
										if (wElem != null) {
											switch (wElem) {
												case TTyNamed(wFull, _, _):
													var curCls = view.getClass(curFull);
													if (curCls != null) {
														for (ifaceTy in curCls.interfaces) {
															switch (ifaceTy) {
																case TClass(inm, _) | TInterface(inm, _) if (inm == wFull):
																	newTy = wElem;
																case _:
															}
														}
													}
												case _:
											}
										}
									case _:
								}
							case _:
						}
					}
					out.push(SLocal(name, newTy, mut, newInit, sp));
				case SAssign(lhs, op, rhs, sp):
					var nr = waveUCleanupExpr(rhs, view, widenedArrayElems);
					if (op == null) {
						var targetName:Null<String> = switch (lhs.ty) {
							case TTyNamed(_, tn, _): tn;
							case TTyNullable(TTyNamed(_, tn, _)): tn;
							case _: null;
						};
						if (targetName != null) {
							nr = rewriteAnonStructInExpr(nr, targetName, view);
						}
					}
					out.push(SAssign(lhs, op, nr, sp));
				case SExpr(e, sp):
					out.push(SExpr(waveUCleanupExpr(e, view, widenedArrayElems), sp));
				case SReturn(e, sp):
					var re = e != null ? waveUCleanupExpr(e, view, widenedArrayElems) : null;
					if (re != null && retTy != null) {
						switch [retTy, re.kind] {
							case [TTyNamed(_, targetName, _), ERecordLit(rn, rfields)] if (rn != null && StringTools.startsWith(rn, "AnonStruct_") && rn != targetName):
								re = CoreAst.mkExpr(ERecordLit(targetName, rfields), retTy, re.span);
							case [TTyNullable(TTyNamed(_, targetName, _)), ERecordLit(rn, rfields)] if (rn != null && StringTools.startsWith(rn, "AnonStruct_") && rn != targetName):
								re = CoreAst.mkExpr(ERecordLit(targetName, rfields), retTy, re.span);
							case [TTyArray(TTyNamed(_, elemName, _), _), EArrayLit(elems)] if (!StringTools.startsWith(elemName, "AnonStruct_")):
								var changed = false;
								var newElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
								for (el in elems) {
									switch (el.kind) {
										case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
											newElems.push(CoreAst.mkExpr(ERecordLit(elemName, rfields), el.ty, el.span));
											changed = true;
										case _:
											newElems.push(el);
									}
								}
								if (changed) {
									re = CoreAst.mkExpr(EArrayLit(newElems), re.ty, re.span);
								}
							case [TTyResult(okTy, _), ECall(TCTStaticMethod(o, "BoringOk"), [inner])]:
								switch [okTy, inner.kind] {
									case [TTyNamed(_, targetName, _), ERecordLit(rn, rfields)] if (!StringTools.startsWith(targetName, "AnonStruct_") && rn != null && StringTools.startsWith(rn, "AnonStruct_")):
										var newInner = CoreAst.mkExpr(ERecordLit(targetName, rfields), okTy, inner.span);
										re = CoreAst.mkExpr(ECall(TCTStaticMethod(o, "BoringOk"), [newInner]), re.ty, re.span);
									case [TTyArray(TTyNamed(_, elemName, _), _), EArrayLit(elems)] if (!StringTools.startsWith(elemName, "AnonStruct_")):
										var changed = false;
										var newElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
										for (el in elems) {
											switch (el.kind) {
												case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
													newElems.push(CoreAst.mkExpr(ERecordLit(elemName, rfields), el.ty, el.span));
													changed = true;
												case _:
													newElems.push(el);
											}
										}
										if (changed) {
											var newInner = CoreAst.mkExpr(EArrayLit(newElems), inner.ty, inner.span);
											re = CoreAst.mkExpr(ECall(TCTStaticMethod(o, "BoringOk"), [newInner]), re.ty, re.span);
										}
									case _:
								}
							case [TTyNamed(_, "BoringResult", rParams), ECall(TCTStaticMethod(o, "BoringOk"), [inner])] if (rParams.length >= 1):
								switch [rParams[0], inner.kind] {
									case [TTyNamed(_, targetName, _), ERecordLit(rn, rfields)] if (!StringTools.startsWith(targetName, "AnonStruct_") && rn != null && StringTools.startsWith(rn, "AnonStruct_")):
										var newInner = CoreAst.mkExpr(ERecordLit(targetName, rfields), rParams[0], inner.span);
										re = CoreAst.mkExpr(ECall(TCTStaticMethod(o, "BoringOk"), [newInner]), re.ty, re.span);
									case [TTyArray(TTyNamed(_, elemName, _), _), EArrayLit(elems)] if (!StringTools.startsWith(elemName, "AnonStruct_")):
										var changed = false;
										var newElems = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
										for (el in elems) {
											switch (el.kind) {
												case ERecordLit(rn, rfields) if (rn != null && StringTools.startsWith(rn, "AnonStruct_")):
													newElems.push(CoreAst.mkExpr(ERecordLit(elemName, rfields), el.ty, el.span));
													changed = true;
												case _:
													newElems.push(el);
											}
										}
										if (changed) {
											var newInner = CoreAst.mkExpr(EArrayLit(newElems), inner.ty, inner.span);
											re = CoreAst.mkExpr(ECall(TCTStaticMethod(o, "BoringOk"), [newInner]), re.ty, re.span);
										}
									case _:
								}
							case [_, ECond(_, t, el)]:
								var retIsNull = switch (retTy) {
									case TTyNullable(_): true;
									case _: false;
								};
								var tNull = switch (t.kind) { case ELit(TLNull): true; case _: false; };
								var elNull = switch (el.kind) { case ELit(TLNull): true; case _: false; };
								if (!retIsNull && (tNull || elNull)) {
									re = CoreAst.mkExpr(EExt(DENullAssert(re)), retTy, re.span);
								}
							case _:
						}
					}
					out.push(SReturn(re, sp));
				case SIf(c, tb, eb, sp):
					out.push(SIf(
						waveUCleanupExpr(c, view, widenedArrayElems),
						waveUCleanupStmts(tb, view, widenedArrayElems, retTy),
						eb != null ? waveUCleanupStmts(eb, view, widenedArrayElems, retTy) : null,
						sp
					));
				case SWhile(c, b, sp):
					out.push(SWhile(
						waveUCleanupExpr(c, view, widenedArrayElems),
						waveUCleanupStmts(b, view, widenedArrayElems, retTy),
						sp
					));
				case SForRange(n, st, en, inc, b, sp):
					out.push(SForRange(n, st, en, inc, waveUCleanupStmts(b, view, widenedArrayElems, retTy), sp));
				case SForIter(n, it, b, sp):
					out.push(SForIter(n, it, waveUCleanupStmts(b, view, widenedArrayElems, retTy), sp));
				case SBlock(b, sp):
					out.push(SBlock(waveUCleanupStmts(b, view, widenedArrayElems.copy(), retTy), sp));
				case STryCatch(tb, cn, ct, cb, fb, sp):
					out.push(STryCatch(waveUCleanupStmts(tb, view, widenedArrayElems, retTy), cn, ct, waveUCleanupStmts(cb, view, widenedArrayElems, retTy), fb != null ? waveUCleanupStmts(fb, view, widenedArrayElems, retTy) : null, sp));
				case SExt(DSSwitchPattern(subj, arms, defArm)):
					var na = new Array();
					for (arm in arms) {
						na.push({pattern: arm.pattern, guard: arm.guard, body: waveUCleanupStmts(arm.body, view, widenedArrayElems, retTy)});
					}
					var nd = defArm != null ? waveUCleanupStmts(defArm, view, widenedArrayElems, retTy) : null;
					out.push(SExt(DSSwitchPattern(waveUCleanupExpr(subj, view, widenedArrayElems), na, nd)));
				case _:
					out.push(s);
			}
		}
		return out;
	}


	static function extTypeInfo(
		ty:Null<TType<DartTyExt>>,
		view:Null<IrView>,
		localExtTypes:Map<String, {fieldName:String, underlying:TType<DartTyExt>}>
	):Null<{shortName:String, fullName:String, fieldName:String, underlying:TType<DartTyExt>}> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNamed(fullName, shortName, _):
				if (localExtTypes.exists(shortName)) {
					var info = localExtTypes.get(shortName);
					return {shortName: shortName, fullName: fullName, fieldName: info.fieldName, underlying: info.underlying};
				}
				if (view != null) {
					var abs = view.getAbstract(fullName);
					if (abs != null && DartLowerType.isValueTypeAbstract(abs)) {
						var lt = new DartLowerType(view);
						return {shortName: shortName, fullName: fullName, fieldName: "value", underlying: lt.lowerType(abs.underlying)};
					}
					if (shortName != fullName) {
						var abs2 = view.getAbstract(shortName);
						if (abs2 != null && DartLowerType.isValueTypeAbstract(abs2)) {
							var lt2 = new DartLowerType(view);
							return {shortName: shortName, fullName: shortName, fieldName: "value", underlying: lt2.lowerType(abs2.underlying)};
						}
					}
				}
				null;
			case _: null;
		};
	}

	static function unwrapNullableExtType(ty:Null<TType<DartTyExt>>):Null<TType<DartTyExt>> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNullable(inner): inner;
			case _: ty;
		};
	}

	static function isSameExtType(ty:Null<TType<DartTyExt>>, fullName:String, shortName:String):Bool {
		if (ty == null) return false;
		var u = unwrapNullableExtType(ty);
		return switch (u) {
			case TTyNamed(f, s, _):
				s == shortName || f == fullName || f == shortName || s == fullName;
			case _: false;
		};
	}

	static function isInlinedExtCtorStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		tail:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		info:{shortName:String, fullName:String, fieldName:String, underlying:TType<DartTyExt>}
	):Bool {
		if (stmts.length == 0) return false;
		var hasRawThisLocal = false;
		for (st in stmts) {
			switch (st) {
				case SLocal(n, ty, _, _, _) if (n == "this_" || n == "this"):
					if (ty != null && !isSameExtType(ty, info.fullName, info.shortName)) {
						hasRawThisLocal = true;
					}
				case _:
			}
		}
		if (hasRawThisLocal) {
			if (tail != null) {
				switch (tail.kind) {
					case EIdent(n) if (n == "this_" || n == "this"): return true;
					case _:
				}
			}
			var last = stmts[stmts.length - 1];
			switch (last) {
				case SReturn(val, _) if (val != null):
					switch (val.kind) {
						case EIdent(n) if (n == "this_" || n == "this"): return true;
						case _:
					}
				case _:
			}
		}
		if (tail == null) {
			var last2 = stmts[stmts.length - 1];
			switch (last2) {
				case SBlock(inner, _):
					return isInlinedExtCtorStmts(inner, null, info);
				case _:
			}
		}
		return false;
	}

	static function isInlinedExtCtorBlock(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		tail:Null<TExpr<DartStmtExt, DartExprExt, DartTyExt>>,
		info:{shortName:String, fullName:String, fieldName:String, underlying:TType<DartTyExt>}
	):Bool {
		return isInlinedExtCtorStmts(stmts, tail, info);
	}

	static function exprActualType(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		varTypes:Map<String, TType<DartTyExt>>,
		staticFieldTypes:Map<String, TType<DartTyExt>>,
		callRetTypes:Map<String, TType<DartTyExt>>,
		?view:Null<IrView>
	):Null<TType<DartTyExt>> {
		return switch (expr.kind) {
			case EIdent(n):
				var vt = varTypes.get(n);
				vt != null ? vt : expr.ty;
			case EField(recv, fName):
				switch (recv.kind) {
					case EIdent(cls):
						var sft = staticFieldTypes.get(cls + "." + fName);
						if (sft != null) return sft;
					case _:
				}
				if (view != null) {
					var recvTy = unwrapNullableExtType(exprActualType(recv, varTypes, staticFieldTypes, callRetTypes, view));
					switch (recvTy) {
						case TTyNamed(fullName, shortName, _):
							var cls = view.getClass(fullName);
							if (cls == null && shortName != fullName) cls = view.getClass(shortName);
							if (cls != null) {
								for (cf in cls.fields) {
									if (cf.name == fName) {
										var lt = new DartLowerType(view);
										return lt.lowerType(cf.ty);
									}
								}
							}
						case _:
					}
				}
				expr.ty;
			case ECall(TCTStaticMethod(cls, fn), _):
				var dot = cls.lastIndexOf(".");
				var shortCls = dot >= 0 ? cls.substr(dot + 1) : cls;
				var rt = callRetTypes.get(cls + "." + fn);
				if (rt == null && shortCls != cls) rt = callRetTypes.get(shortCls + "." + fn);
				rt != null ? rt : expr.ty;
			case ECall(TCTMethod(recv, fn), _):
				var recvTy = unwrapNullableExtType(exprActualType(recv, varTypes, staticFieldTypes, callRetTypes, view));
				var rtM:Null<TType<DartTyExt>> = switch (recvTy) {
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

	static function unwrapExtTypeExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		varTypes:Map<String, TType<DartTyExt>>,
		staticFieldTypes:Map<String, TType<DartTyExt>>,
		callRetTypes:Map<String, TType<DartTyExt>>,
		view:Null<IrView>,
		localExtTypes:Map<String, {fieldName:String, underlying:TType<DartTyExt>}>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var ty = unwrapNullableExtType(exprActualType(expr, varTypes, staticFieldTypes, callRetTypes, view));
		var info = extTypeInfo(ty, view, localExtTypes);
		if (info == null) return expr;
		return switch (expr.kind) {
			case EField(_, fn) if (fn == info.fieldName): expr;
			case EBlockExpr(stmts, tail) if (isInlinedExtCtorBlock(stmts, tail, info)): expr;
			case _: CoreAst.mkExpr(EField(expr, info.fieldName), info.underlying, expr.span);
		};
	}

	static function adaptExtTypeExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		expectedTy:Null<TType<DartTyExt>>,
		varTypes:Map<String, TType<DartTyExt>>,
		staticFieldTypes:Map<String, TType<DartTyExt>>,
		callRetTypes:Map<String, TType<DartTyExt>>,
		view:Null<IrView>,
		localExtTypes:Map<String, {fieldName:String, underlying:TType<DartTyExt>}>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		if (expectedTy == null) return expr;
		var targetNonNull = unwrapNullableExtType(expectedTy);
		var info = extTypeInfo(targetNonNull, view, localExtTypes);
		if (info == null) {
			// Check BoringResult<ExtType, E> payload wrapping.
			switch [targetNonNull, expr.kind] {
				case [TTyResult(okTy, errTy), ECall(TCTStaticMethod("runtime", variant), args)] if (args.length == 1 && (variant == "BoringOk" || variant == "BoringErr")):
					var innerTarget = variant == "BoringOk" ? okTy : errTy;
					var adapted = adaptExtTypeExpr(args[0], innerTarget, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
					return adapted == args[0] ? expr : CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", variant), [adapted]), expr.ty, expr.span);
				case [TTyNamed(nm, _, typeArgs), ECall(TCTStaticMethod("runtime", variant), args)] if (args.length == 1 && typeArgs.length == 2 && (nm == "BoringResult" || nm == "std.Result") && (variant == "BoringOk" || variant == "BoringErr")):
					var innerTarget = variant == "BoringOk" ? typeArgs[0] : typeArgs[1];
					var adapted = adaptExtTypeExpr(args[0], innerTarget, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
					return adapted == args[0] ? expr : CoreAst.mkExpr(ECall(TCTStaticMethod("runtime", variant), [adapted]), expr.ty, expr.span);
				case _:
			}
			// If expected type is NOT an extension type, unwrap if actual expr IS an extension type.
			var actualTy = unwrapNullableExtType(exprActualType(expr, varTypes, staticFieldTypes, callRetTypes, view));
			var actualInfo = extTypeInfo(actualTy, view, localExtTypes);
			if (actualInfo != null) {
				var targetIsDynamicOrObject = switch (targetNonNull) {
					case TTyParam(_): true;
					case TTyNamed(_, s, _): s == "Object" || s == "dynamic";
					case _: false;
				};
				if (!targetIsDynamicOrObject) {
					return switch (expr.kind) {
						case EField(_, fn) if (fn == actualInfo.fieldName): expr;
						case EBlockExpr(stmts, tail) if (isInlinedExtCtorBlock(stmts, tail, actualInfo)): expr;
						case _: CoreAst.mkExpr(EField(expr, actualInfo.fieldName), actualInfo.underlying, expr.span);
					};
				}
			}
			return expr;
		}
		// Expected type IS an extension type (or nullable extension type).
		switch (expr.kind) {
			case ELit(TLNull): return expr;
			case ECall(TCTFreeFunc(fn, _), _) if (fn == info.shortName): return expr;
			case ECall(TCTNew(tn, _), _) if (tn == info.shortName): return expr;
			case EBlockExpr(stmts, tail):
				if (isInlinedExtCtorBlock(stmts, tail, info)) {
					return CoreAst.mkExpr(ECall(TCTFreeFunc(info.shortName, null), [expr]), targetNonNull, expr.span);
				}
				if (tail != null) {
					var adaptedTail = adaptExtTypeExpr(tail, expectedTy, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
					if (adaptedTail != tail) {
						return CoreAst.mkExpr(EBlockExpr(stmts, adaptedTail), targetNonNull, expr.span);
					}
				} else if (stmts.length > 0) {
					switch (stmts[stmts.length - 1]) {
						case SReturn(val, sp) if (val != null):
							var adaptedVal = adaptExtTypeExpr(val, expectedTy, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
							if (adaptedVal != val) {
								var nextStmts = stmts.copy();
								nextStmts[nextStmts.length - 1] = SReturn(adaptedVal, sp);
								return CoreAst.mkExpr(EBlockExpr(nextStmts, null), targetNonNull, expr.span);
							}
						case _:
					}
				}
			case _:
		}
		var actualTy = exprActualType(expr, varTypes, staticFieldTypes, callRetTypes, view);
		if (isSameExtType(actualTy, info.fullName, info.shortName)) {
			return expr;
		}
		return CoreAst.mkExpr(ECall(TCTFreeFunc(info.shortName, null), [expr]), targetNonNull, expr.span);
	}

	static function isNumericExtOp(op:TBinOp):Bool {
		return switch (op) {
			case TBAdd | TBSub | TBMul | TBDiv | TBMod | TBLt | TBLtEq | TBGt | TBGtEq: true;
			case _: false;
		};
	}

	static function rewriteExtTypeExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		varTypes:Map<String, TType<DartTyExt>>,
		staticFieldTypes:Map<String, TType<DartTyExt>>,
		callParamTypes:Map<String, Array<TType<DartTyExt>>>,
		callRetTypes:Map<String, TType<DartTyExt>>,
		view:Null<IrView>,
		localExtTypes:Map<String, {fieldName:String, underlying:TType<DartTyExt>}>
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		var nextKind = switch (expr.kind) {
			case EUnary(op, inner):
				var ri = rewriteExtTypeExpr(inner, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
				if (op == TUNeg || op == TUPlus) {
					ri = unwrapExtTypeExpr(ri, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
				}
				EUnary(op, ri);
			case EBinary(op, left, right):
				var rl = rewriteExtTypeExpr(left, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
				var rr = rewriteExtTypeExpr(right, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
				if (isNumericExtOp(op)) {
					rl = unwrapExtTypeExpr(rl, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
					rr = unwrapExtTypeExpr(rr, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
				}
				EBinary(op, rl, rr);
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTMethod(recv, m): TCTMethod(rewriteExtTypeExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), m);
					case TCTClosure(callee): TCTClosure(rewriteExtTypeExpr(callee, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes));
					case _: target;
				};
				var paramTys:Null<Array<TType<DartTyExt>>> = switch (target) {
					case TCTStaticMethod(cls, fn):
						var dot = cls.lastIndexOf(".");
						var shortCls = dot >= 0 ? cls.substr(dot + 1) : cls;
						var baseFn = StringTools.endsWith(fn, "_") ? fn.substr(0, fn.length - 1) : fn;
						var pt = callParamTypes.get(cls + "." + fn);
						if (pt == null && baseFn != fn) pt = callParamTypes.get(cls + "." + baseFn);
						if (pt == null && shortCls != cls) pt = callParamTypes.get(shortCls + "." + fn);
						if (pt == null && shortCls != cls && baseFn != fn) pt = callParamTypes.get(shortCls + "." + baseFn);
						if (pt == null) pt = callParamTypes.get(shortCls + "_Impl_." + fn);
						if (pt == null && baseFn != fn) pt = callParamTypes.get(shortCls + "_Impl_." + baseFn);
						pt;
					case TCTMethod(recv, fn):
						var recvTy = unwrapNullableExtType(exprActualType(recv, varTypes, staticFieldTypes, callRetTypes, view));
						switch (recvTy) {
							case TTyNamed(_, shortCls, _):
								var baseFn = StringTools.endsWith(fn, "_") ? fn.substr(0, fn.length - 1) : fn;
								var pt = callParamTypes.get(shortCls + "." + fn);
								if (pt == null && baseFn != fn) pt = callParamTypes.get(shortCls + "." + baseFn);
								pt;
							case _: null;
						};
					case TCTNew(cls, _):
						var pt = callParamTypes.get(cls + ".new");
						if (pt == null) {
							var dot = cls.lastIndexOf(".");
							if (dot >= 0) pt = callParamTypes.get(cls.substr(dot + 1) + ".new");
						}
						pt;
					case TCTFreeFunc(fn, _): callParamTypes.get(fn);
					case _: null;
				};
				var nextArgs = new Array<TExpr<DartStmtExt, DartExprExt, DartTyExt>>();
				var ai = 0;
				while (ai < args.length) {
					var ra = rewriteExtTypeExpr(args[ai], varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
					if (paramTys != null && ai < paramTys.length) {
						ra = adaptExtTypeExpr(ra, paramTys[ai], varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
					}
					nextArgs.push(ra);
					ai = ai + 1;
				}
				ECall(nextTarget, nextArgs);

			case EField(recv, name):
				EField(rewriteExtTypeExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), name);
			case EIndex(recv, idx):
				EIndex(rewriteExtTypeExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), rewriteExtTypeExpr(idx, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes));
			case ECond(c, t, e):
				ECond(rewriteExtTypeExpr(c, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), rewriteExtTypeExpr(t, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), rewriteExtTypeExpr(e, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes));
			case EArrayLit(elems):
				EArrayLit([for (el in elems) rewriteExtTypeExpr(el, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)]);
			case ETupleLit(elems):
				ETupleLit([for (el in elems) rewriteExtTypeExpr(el, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)]);
			case ERecordLit(typeName, fields):
				ERecordLit(typeName, [for (f in fields) {
					name: f.name,
					value: rewriteExtTypeExpr(f.value, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)
				}]);
			case ECast(inner, targetTy, castKind):
				ECast(rewriteExtTypeExpr(inner, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), targetTy, castKind);
			case ELambda(params, lamRet, body):
				var lamVars = copyExtVarTypes(varTypes);
				for (p in params) {
					lamVars.set(p.name, p.ty);
				}
				var nextBody = switch (body) {
					case TLBExpr(be):
						var rbe = rewriteExtTypeExpr(be, lamVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
						rbe = adaptExtTypeExpr(rbe, lamRet, lamVars, staticFieldTypes, callRetTypes, view, localExtTypes);
						TLBExpr(rbe);
					case TLBBlock(bs):
						TLBBlock([for (st in bs) rewriteExtTypeStmt(st, lamRet, lamVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)]);
				};
				ELambda(params, lamRet, nextBody);
			case EExt(ext):
				switch (ext) {
					case DENullAssert(inner):
						EExt(DENullAssert(rewriteExtTypeExpr(inner, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)));
					case DEIsCheck(inner, target, negated):
						EExt(DEIsCheck(rewriteExtTypeExpr(inner, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), target, negated));
					case DEIfNull(left, right):
						EExt(DEIfNull(
							rewriteExtTypeExpr(left, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
							rewriteExtTypeExpr(right, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)
						));
					case DEConditionalAccess(recv, member):
						EExt(DEConditionalAccess(rewriteExtTypeExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), member));
					case DECascade(recv, ops):
						EExt(DECascade(
							rewriteExtTypeExpr(recv, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
							[for (op in ops) rewriteExtTypeExpr(op, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)]
						));
					case DEPrefixedRef(_, _):
						EExt(ext);
					case DEConstLit(inner):
						EExt(DEConstLit(rewriteExtTypeExpr(inner, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)));
					case DESwitchExpr(subject, arms):
						var rs = rewriteExtTypeExpr(subject, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
						var nextArms = [for (arm in arms) {
							var armVars = copyExtVarTypes(varTypes);
							var binds = new Array<String>();
							collectDartPatternBinds(arm.pattern, binds);
							for (b in binds) armVars.remove(b);
							{
								pattern: arm.pattern,
								value: rewriteExtTypeExpr(arm.value, armVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)
							};
						}];
						EExt(DESwitchExpr(rs, nextArms));
					case DEIntDiv(left, right):
						EExt(DEIntDiv(
							rewriteExtTypeExpr(left, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
							rewriteExtTypeExpr(right, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)
						));
				}
			case EBlockExpr(stmts, tail):
				var blockVars = copyExtVarTypes(varTypes);
				var nextStmts = [for (st in stmts) rewriteExtTypeStmt(st, null, blockVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)];
				var nextTail = tail != null ? rewriteExtTypeExpr(tail, blockVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes) : null;
				EBlockExpr(nextStmts, nextTail);
			case _:
				expr.kind;
		};
		return {kind: nextKind, ty: expr.ty, span: expr.span};
	}

	static function copyExtVarTypes(src:Map<String, TType<DartTyExt>>):Map<String, TType<DartTyExt>> {
		var dst = new Map<String, TType<DartTyExt>>();
		for (k in src.keys()) dst.set(k, src.get(k));
		return dst;
	}

	static function rewriteExtTypeStmt(
		stmt:TStmt<DartStmtExt, DartExprExt, DartTyExt>,
		retTy:Null<TType<DartTyExt>>,
		varTypes:Map<String, TType<DartTyExt>>,
		staticFieldTypes:Map<String, TType<DartTyExt>>,
		callParamTypes:Map<String, Array<TType<DartTyExt>>>,
		callRetTypes:Map<String, TType<DartTyExt>>,
		view:Null<IrView>,
		localExtTypes:Map<String, {fieldName:String, underlying:TType<DartTyExt>}>
	):TStmt<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (stmt) {
			case SReturn(val, sp):
				if (val == null) stmt else {
					var rv = rewriteExtTypeExpr(val, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
					if (retTy != null) rv = adaptExtTypeExpr(rv, retTy, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
					SReturn(rv, sp);
				}
			case SLocal(name, ty, mut, init, sp):
				var nextInit = if (init == null) null else {
					var ri = rewriteExtTypeExpr(init, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
					if (ty != null) ri = adaptExtTypeExpr(ri, ty, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
					ri;
				};
				if (ty != null) varTypes.set(name, ty) else varTypes.remove(name);
				SLocal(name, ty, mut, nextInit, sp);
			case SAssign(lhs, op, rhs, sp):
				var rl = rewriteExtTypeExpr(lhs, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
				var rr = rewriteExtTypeExpr(rhs, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
				var lhsTy = exprActualType(rl, varTypes, staticFieldTypes, callRetTypes, view);
				if (lhsTy != null) rr = adaptExtTypeExpr(rr, lhsTy, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
				SAssign(rl, op, rr, sp);
			case SExpr(e, sp):
				SExpr(rewriteExtTypeExpr(e, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes), sp);
			case SBlock(stmts, sp):
				var blockVars = copyExtVarTypes(varTypes);
				SBlock([for (st in stmts) rewriteExtTypeStmt(st, retTy, blockVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)], sp);
			case STryCatch(tryBody, catchName, catchTy, catchBody, finallyBody, sp):
				var tryVars = copyExtVarTypes(varTypes);
				var nextTry = [for (st in tryBody) rewriteExtTypeStmt(st, retTy, tryVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)];
				var catchVars = copyExtVarTypes(varTypes);
				if (catchName != null) {
					if (catchTy != null) catchVars.set(catchName, catchTy) else catchVars.remove(catchName);
				}
				var nextCatch = [for (st in catchBody) rewriteExtTypeStmt(st, retTy, catchVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)];
				var nextFinally = if (finallyBody != null) {
					var finallyVars = copyExtVarTypes(varTypes);
					[for (st in finallyBody) rewriteExtTypeStmt(st, retTy, finallyVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)];
				} else null;
				STryCatch(nextTry, catchName, catchTy, nextCatch, nextFinally, sp);
			case SIf(cond, tBody, eBody, sp):
				var thenVars = copyExtVarTypes(varTypes);
				var elseVars = eBody != null ? copyExtVarTypes(varTypes) : null;
				SIf(
					rewriteExtTypeExpr(cond, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
					[for (st in tBody) rewriteExtTypeStmt(st, retTy, thenVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
					elseVars != null ? [for (st in eBody) rewriteExtTypeStmt(st, retTy, elseVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)] : null,
					sp
				);
			case SWhile(cond, body, sp):
				var bodyVars = copyExtVarTypes(varTypes);
				SWhile(
					rewriteExtTypeExpr(cond, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
					[for (st in body) rewriteExtTypeStmt(st, retTy, bodyVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
					sp
				);
			case SDoWhile(body, cond, sp):
				var bodyVars = copyExtVarTypes(varTypes);
				SDoWhile(
					[for (st in body) rewriteExtTypeStmt(st, retTy, bodyVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
					rewriteExtTypeExpr(cond, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
					sp
				);
			case SForIter(n, it, body, sp):
				var bodyVars = copyExtVarTypes(varTypes);
				bodyVars.remove(n);
				SForIter(
					n,
					rewriteExtTypeExpr(it, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
					[for (st in body) rewriteExtTypeStmt(st, retTy, bodyVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
					sp
				);
			case SForRange(n, st, en, inc, body, sp):
				var bodyVars = copyExtVarTypes(varTypes);
				bodyVars.remove(n);
				SForRange(
					n,
					rewriteExtTypeExpr(st, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
					rewriteExtTypeExpr(en, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes),
					inc,
					[for (b in body) rewriteExtTypeStmt(b, retTy, bodyVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
					sp
				);
			case SSwitch(subj, arms, def, sp):
				var rs = rewriteExtTypeExpr(subj, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
				var nextArms = [];
				for (arm in arms) {
					var armVars = new Map<String, TType<DartTyExt>>();
					for (k in varTypes.keys()) armVars.set(k, varTypes.get(k));
					var patBinds:Array<String> = [];
					collectCorePatternBinds(arm.pattern, patBinds);
					for (b in patBinds) armVars.remove(b);
					nextArms.push({
						pattern: arm.pattern,
						guard: arm.guard != null ? rewriteExtTypeExpr(arm.guard, armVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes) : null,
						body: [for (st in arm.body) rewriteExtTypeStmt(st, retTy, armVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)]
					});
				}
				var defVars = new Map<String, TType<DartTyExt>>();
				for (k in varTypes.keys()) defVars.set(k, varTypes.get(k));
				var nextDef = def != null ? [for (st in def) rewriteExtTypeStmt(st, retTy, defVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)] : null;
				SSwitch(rs, nextArms, nextDef, sp);
			case SExt(DSSwitchPattern(subj, arms, def)):
				var rs = rewriteExtTypeExpr(subj, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
				var nextArms = [];
				for (arm in arms) {
					var armVars = new Map<String, TType<DartTyExt>>();
					for (k in varTypes.keys()) armVars.set(k, varTypes.get(k));
					var binds:Array<String> = [];
					collectDartPatternBinds(arm.pattern, binds);
					for (b in binds) armVars.remove(b);
					switch [unwrapNullableExtType(subj.ty), arm.pattern] {
						case [TTyResult(okTy, _) | TTyNamed(_, "BoringResult" | "std.Result", [okTy, _]), DPObject(_, "BoringOk", fields)]:
							for (fld in fields) {
								switch (fld.pattern) {
									case DPBind(bName, _): armVars.set(bName, okTy);
									case _:
								}
							}
						case [TTyResult(_, errTy) | TTyNamed(_, "BoringResult" | "std.Result", [_, errTy]), DPObject(_, "BoringErr", fields)]:
							for (fld in fields) {
								switch (fld.pattern) {
									case DPBind(bName, _): armVars.set(bName, errTy);
									case _:
								}
							}
						case _:
					}
					nextArms.push({
						pattern: arm.pattern,
						guard: arm.guard != null ? rewriteExtTypeExpr(arm.guard, armVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes) : null,
						body: [for (st in arm.body) rewriteExtTypeStmt(st, retTy, armVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)]
					});
				}
				var defVars = new Map<String, TType<DartTyExt>>();
				for (k in varTypes.keys()) defVars.set(k, varTypes.get(k));
				var nextDef = def != null ? [for (st in def) rewriteExtTypeStmt(st, retTy, defVars, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)] : null;
				SExt(DSSwitchPattern(rs, nextArms, nextDef));
			case _:
				stmt;
		};
	}

	static function rewriteExtTypeFunc(
		fn:TFunc<DartStmtExt, DartExprExt, DartTyExt>,
		staticFieldTypes:Map<String, TType<DartTyExt>>,
		callParamTypes:Map<String, Array<TType<DartTyExt>>>,
		callRetTypes:Map<String, TType<DartTyExt>>,
		view:Null<IrView>,
		localExtTypes:Map<String, {fieldName:String, underlying:TType<DartTyExt>}>
	):TFunc<DartStmtExt, DartExprExt, DartTyExt> {
		if (fn.body == null) return fn;
		var varTypes = new Map<String, TType<DartTyExt>>();
		for (p in fn.params) {
			varTypes.set(p.name, p.ty);
		}
		var nextBody = [for (st in fn.body) rewriteExtTypeStmt(st, fn.retType, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)];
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

	static function rewriteExtTypeField(
		f:TField<DartStmtExt, DartExprExt, DartTyExt>,
		staticFieldTypes:Map<String, TType<DartTyExt>>,
		callParamTypes:Map<String, Array<TType<DartTyExt>>>,
		callRetTypes:Map<String, TType<DartTyExt>>,
		view:Null<IrView>,
		localExtTypes:Map<String, {fieldName:String, underlying:TType<DartTyExt>}>
	):TField<DartStmtExt, DartExprExt, DartTyExt> {
		if (f.init == null) return f;
		var varTypes = new Map<String, TType<DartTyExt>>();
		var ri = rewriteExtTypeExpr(f.init, varTypes, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes);
		ri = adaptExtTypeExpr(ri, f.ty, varTypes, staticFieldTypes, callRetTypes, view, localExtTypes);
		return {
			name: f.name,
			visibility: f.visibility,
			mutability: f.mutability,
			isStatic: f.isStatic,
			ty: f.ty,
			init: ri,
			span: f.span
		};
	}

	static function registerModuleSignatures(
		mod:IrModule,
		view:IrView,
		ctx:DartLowerCtx,
		staticFieldTypes:Map<String, TType<DartTyExt>>,
		callParamTypes:Map<String, Array<TType<DartTyExt>>>,
		callRetTypes:Map<String, TType<DartTyExt>>
	):Void {
		for (decl in mod.decls) {
			switch (decl) {
				case IDClass(cls):
					if (cls.ctor != null) {
						switch (cls.ctor.kind) {
							case IFKMethod(fn):
								if (fn.args.length > 0 || !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
									callParamTypes.set(cls.name + ".new", [for (p in fn.args) ctx.lowerType(p.ty)]);
								} else {
									callParamTypes.set(cls.name + ".new", [for (cf in cls.fields) ctx.lowerType(cf.ty)]);
								}
							case _:
						}
					} else if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
						callParamTypes.set(cls.name + ".new", [for (cf in cls.fields) ctx.lowerType(cf.ty)]);
					}
					for (mf in cls.fields) {
						switch (mf.kind) {
							case IFKMethod(fn):
								var mKey = cls.name + "." + mf.name;
								callParamTypes.set(mKey, [for (p in fn.args) ctx.lowerType(p.ty)]);
								callRetTypes.set(mKey, ctx.lowerType(fn.retTy));
							case _:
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
								// Dart escapes toString -> toString_
								if (sf.name == "toString") {
									callParamTypes.set(cls.name + ".toString_", [for (p in fn.args) ctx.lowerType(p.ty)]);
									callRetTypes.set(cls.name + ".toString_", ctx.lowerType(fn.retTy));
								}
						}
					}
				case _:
			}
		}
	}

	static function wrapExtensionTypeDecls(
		decls:Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>,
		mod:IrModule,
		ctx:DartLowerCtx
	):Void {
		var view = ctx.view;
		var localExtTypes = new Map<String, {fieldName:String, underlying:TType<DartTyExt>}>();
		var staticFieldTypes = new Map<String, TType<DartTyExt>>();
		var callParamTypes = new Map<String, Array<TType<DartTyExt>>>();
		var callRetTypes = new Map<String, TType<DartTyExt>>();
		for (d in decls) {
			switch (d) {
				case DExt(DDExtensionType(extName, _, extField, extUnder, _)):
					localExtTypes.set(extName, {fieldName: extField, underlying: extUnder});
				case DClass(cs):
					if (cs.ctor != null) {
						callParamTypes.set(cs.name + ".new", [for (p in cs.ctor.params) p.ty]);
					}
					for (m in cs.methods) {
						var mKey = cs.name + "." + m.name;
						callParamTypes.set(mKey, [for (p in m.params) p.ty]);
						callRetTypes.set(mKey, m.retType);
					}
					for (sf in cs.statics) {
						staticFieldTypes.set(cs.name + "." + sf.name, sf.ty);
					}
					for (sm in cs.staticMethods) {
						var key = cs.name + "." + sm.name;
						callParamTypes.set(key, [for (p in sm.params) p.ty]);
						callRetTypes.set(key, sm.retType);
						if (sm.name == "toString") {
							callParamTypes.set(cs.name + ".toString_", [for (p in sm.params) p.ty]);
							callRetTypes.set(cs.name + ".toString_", sm.retType);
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
					registerModuleSignatures(impMod, view, ctx, staticFieldTypes, callParamTypes, callRetTypes);
				}
			}
			for (entry in view.allDeclsInOrder()) {
				var cls = view.getClass(entry.fullName);
				if (cls != null) {
					if (!callParamTypes.exists(cls.name + ".new")) {
						if (cls.ctor != null) {
							switch (cls.ctor.kind) {
								case IFKMethod(fn):
									if (fn.args.length > 0 || !IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
										callParamTypes.set(cls.name + ".new", [for (p in fn.args) ctx.lowerType(p.ty)]);
									} else {
										callParamTypes.set(cls.name + ".new", [for (cf in cls.fields) ctx.lowerType(cf.ty)]);
									}
								case _:
							}
						} else if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS)) {
							callParamTypes.set(cls.name + ".new", [for (cf in cls.fields) ctx.lowerType(cf.ty)]);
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
								if (sf.name == "toString" && !callParamTypes.exists(cls.name + ".toString_")) {
									callParamTypes.set(cls.name + ".toString_", [for (p in fn.args) ctx.lowerType(p.ty)]);
									callRetTypes.set(cls.name + ".toString_", ctx.lowerType(fn.retTy));
								}
						}
					}
				}
			}
		}
		var i = 0;
		while (i < decls.length) {
			decls[i] = switch (decls[i]) {
				case DExt(DDExtensionType(extName, extTp, extField, extUnder, extMethods)):
					DExt(DDExtensionType(extName, extTp, extField, extUnder, [for (m in extMethods) rewriteExtTypeFunc(m, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)]));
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
						ctor: cs.ctor != null ? rewriteExtTypeFunc(cs.ctor, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes) : null,
						fields: [for (f in cs.fields) rewriteExtTypeField(f, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
						methods: [for (m in cs.methods) rewriteExtTypeFunc(m, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
						statics: [for (f in cs.statics) rewriteExtTypeField(f, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
						staticMethods: [for (m in cs.staticMethods) rewriteExtTypeFunc(m, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes)],
						span: cs.span
					});
				case DFunc(fn):
					DFunc(rewriteExtTypeFunc(fn, staticFieldTypes, callParamTypes, callRetTypes, view, localExtTypes));
				case other:
					other;
			};
			i = i + 1;
		}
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

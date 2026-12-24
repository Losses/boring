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
	lowerExpr:IrExpr->TExpr<RustStmtExt, RustExprExt, RustTyExt>,
	lowerStmts:IrExpr->Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
	ownership:SymbolOwnershipTable,
	isRecursiveEnumField:Null<String->IrType->Bool>,
	staticMode:Null<RustStaticMode>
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
		if (cls.classKind == CKTopLevel) {
			return lowerTopLevelClass(cls, ctx);
		}

		var out:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var isValueType = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE);
		var isDataClass = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.DATA_CLASS);
		var isFinal = IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.FINAL);
		var vis = declVisibility(cls.metaFlags);
		var typeParams = lowerTypeParams(cls.typeParams, ctx);

		var fields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var fi = 0;
		while (fi < cls.fields.length) {
			var f = cls.fields[fi];
			if (!f.isExtern) {
				switch (f.kind) {
					case IFKVar(_, _):
						fields.push(lowerField(f, false, ctx));
					case IFKMethod(func):
						methods.push(lowerFunc(f.name, func, fieldVisibility(f), false, f.isOverride, [], ctx));
				}
			}
			fi = fi + 1;
		}

		var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var staticVars:Array<IrField> = [];
		var si = 0;
		while (si < cls.statics.length) {
			var sf = cls.statics[si];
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

		var ctor:Null<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = null;
		if (cls.ctor != null && !cls.ctor.isExtern) {
			switch (cls.ctor.kind) {
				case IFKMethod(func):
					ctor = lowerFunc("new", func, fieldVisibility(cls.ctor), true, false, [], ctx);
				case IFKVar(_, _):
			}
		}

		var interfaces:Array<TType<RustTyExt>> = [];
		var ii = 0;
		while (ii < cls.interfaces.length) {
			interfaces.push(ctx.lowerType(cls.interfaces[ii]));
			ii = ii + 1;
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
			statics: [],
			staticMethods: staticMethods,
			span: cls.span
		};

		var derives:Array<String> = ["Clone", "Debug"];
		if (isValueType || isDataClass) {
			derives.push("PartialEq");
		}
		out.push(DExt(RDAttr(RADerive(derives), DClass(structDecl))));

		var svi = 0;
		while (svi < staticVars.length) {
			out.push(lowerStaticVarDecl(cls.name, staticVars[svi], ctx));
			svi = svi + 1;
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
						methods.push(lowerFunc(f.name, func, TVPublic, false, f.isOverride, [], ctx));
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
					name: arg.name,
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

		var derives:Array<String> = variants.length > 0
			? ["Clone", "Debug", "PartialEq"]
			: ["Clone", "Debug"];
		return [DExt(RDAttr(RADerive(derives), DEnum(enumDecl)))];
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
				var fields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var i = 0;
				while (i < anonFields.length) {
					var af = anonFields[i];
					fields.push({
						name: af.name,
						ty: ctx.lowerType(af.ty),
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
				[DExt(RDAttr(RADerive(["Clone", "Debug", "PartialEq"]), DClass(structDecl)))];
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
		var isValueType = IrTypeUtil.hasFlag(abs.metaFlags, DeclMetaFlags.VALUE_TYPE);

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

		if (isValueType || hasInstanceFields) {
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
				} else if (isFinal) {
					TMFinal;
				} else {
					TMVar;
				}
			case IFKMethod(_):
				TMConst;
		};
		return {
			name: field.name,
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
		ctx:RustLowerDeclCtx
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var params:Array<TParam<RustTyExt>> = [];
		var i = 0;
		while (i < func.args.length) {
			params.push(lowerParam(func.args[i], ctx));
			i = i + 1;
		}
		var body:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
		if (func.body != null) {
			body = ctx.lowerStmts(func.body);
		}
		return {
			name: name,
			visibility: visibility,
			typeParams: typeParams,
			params: params,
			retType: ctx.lowerType(func.retTy),
			body: body,
			isStatic: isStatic,
			isAsync: false,
			isOverride: isOverride,
			span: func.span
		};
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
						out.push(DFunc(lowerFunc(sf.name, func, fieldVisibility(sf), true, sf.isOverride, [], ctx)));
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
		var initExpr = field.init != null
			? ctx.lowerExpr(field.init)
			: CoreAst.mkExpr(EExt(REPathCall(["Default", "default"], [])), ty, field.span);
		var mode = ctx.staticMode != null ? ctx.staticMode : RSMImmutableLazy;
		var staticName = ownerName != null ? (ownerName + "_" + field.name).toUpperCase() : field.name.toUpperCase();
		return DExt(RDStaticLazyLock(staticName, ty, initExpr, mode, null));
	}

	static function lowerParam(
		arg:IrVar,
		ctx:RustLowerDeclCtx
	):TParam<RustTyExt> {
		return {
			name: arg.name,
			label: null,
			ty: ctx.lowerType(arg.ty),
			isMutable: arg.isMutable,
			isOptional: false,
			isInout: arg.isInout,
			span: arg.span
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

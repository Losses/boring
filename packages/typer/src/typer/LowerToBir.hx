package typer;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrBinOp;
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
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataKind;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.CapFlags;
import bir.IrTypes.CastKind;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import std.HashMap;
import typer.Ast.BinOp;
import typer.Ast.MetaEntry;
import typer.Ast.UnOp;
import typer.Source.Span;
import typer.TypedAst.ClassKindMarker;
import typer.TypedAst.TypedAbstractDecl;
import typer.TypedAst.TypedCatch;
import typer.TypedAst.TypedClassDecl;
import typer.TypedAst.TypedConst;
import typer.TypedAst.TypedEnumCtor;
import typer.TypedAst.TypedEnumDecl;
import typer.TypedAst.TypedExpr;
import typer.TypedAst.TypedExprKind;
import typer.TypedAst.TypedField;
import typer.TypedAst.TypedFieldKind;
import typer.TypedAst.TypedFunc;
import typer.TypedAst.TypedModule;
import typer.TypedAst.TypedObjectField;
import typer.TypedAst.TypedProgram;
import typer.TypedAst.TypedSwitchCase;
import typer.TypedAst.TypedTypeDecl;
import typer.TypedAst.TypedTypedefDecl;
import typer.TypedAst.TypedVar;
import typer.Types.AnonField;
import typer.Types.FnArg;
import typer.Types.Ty;
import typer.Types.TyUtil;
import typer.Types.TypeParamInfo;

private typedef LowerState = {
	nextTypeId:Int,
	nextTempVarId:Int,
	declTypeIds:HashMap<String, Int>,
	typedefTypeIds:HashMap<String, Int>,
	declaredNames:HashMap<String, Bool>,
	emittedNames:HashMap<String, Bool>,
	externSeen:HashMap<String, Bool>,
	externClasses:Array<String>,
	externInterfaces:Array<String>,
	externEnums:Array<String>,
	externAbstracts:Array<String>,
	activeTypedefs:Array<String>,
	activeAnons:Array<Array<AnonField>>,
	castCount:Int,
	enumCtorsByName:HashMap<String, Array<String>>,
	enumOwnerModule:HashMap<String, String>,
	curModName:String,
	curModImports:Array<String>,
	curRetTy:Null<IrType>,
	ctorArgTypesByClass:HashMap<String, Array<Ty>>
}

/**
 * Single deterministic lowering pass from typer.TypedAst.TypedProgram to
 * bir.IrModule.IrProgram.
 *
 * Enforces all three Wave 0.3B / §4.2 lowering redlines:
 * 1. Assigns deterministic positive typeIds and preserves distinct nominal
 *    typedef and anonymous struct identities without structural merging.
 * 2. Preserves structured control flow (ERangeFor, EWhile/isDoWhile, EIf,
 *    exhaustive ESwitch, EBlock, ETry).
 * 3. Preserves Null<T>, @:valueType/@:dataClass/@:sharedHandle/@:recordMember
 *    metadata flags, FloatRole, UseMode, precomputed CastKind (via
 *    bir.IrQueries.classifyCast), deterministic declOrder, and capFlags.
 */
class LowerToBir {
	public static inline var FORMAT_VERSION:Int = 1;
	public static inline var EXTERN_MODULE_NAME:String = "__extern__";

	public static function lower(program:TypedProgram):IrProgram {
		var st:LowerState = {
			nextTypeId: 1,
			nextTempVarId: 1000000,
			declTypeIds: new HashMap<String, Int>(),
			typedefTypeIds: new HashMap<String, Int>(),
			declaredNames: new HashMap<String, Bool>(),
			emittedNames: new HashMap<String, Bool>(),
			externSeen: new HashMap<String, Bool>(),
			externClasses: [],
			externInterfaces: [],
			externEnums: [],
			externAbstracts: [],
			activeTypedefs: [],
			activeAnons: [],
			castCount: 0,
			enumCtorsByName: new HashMap<String, Array<String>>(),
			enumOwnerModule: new HashMap<String, String>(),
			curModName: "",
			curModImports: [],
			curRetTy: null,
			ctorArgTypesByClass: new HashMap<String, Array<Ty>>()
		};

		// Reserve deterministic positive typeIds for all declared types first,
		// and index enum constructors so unqualified constructor references lower
		// to EField(ETypeExpr(enumFullName), ctorName, true) and avoid leaking
		// into synthetic __extern__ class declarations.
		var mi = 0;
		while (mi < program.modules.length) {
			var mod = program.modules[mi];
			var di = 0;
			while (di < mod.types.length) {
				var tDecl = mod.types[di];
				var fullName = typeDeclFullName(tDecl);
				if (fullName.length > 0 && !st.declaredNames.exists(fullName)) {
					st.declaredNames.set(fullName, true);
					st.declTypeIds.set(fullName, allocTypeId(st));
				}
				switch (tDecl) {
					case TTDClass(cls):
						if (cls.fullName.length > 0 && cls.ctor != null) {
							switch (cls.ctor.kind) {
								case TFKMethod(cfn):
									var cArgTys:Array<Ty> = [];
									var cai = 0;
									while (cai < cfn.args.length) {
										var cArg = cfn.args[cai];
										var cArgTy = cArg.ty;
										var isNullDef = cArg.defaultExpr != null && isNullDefaultTypedExpr(cArg.defaultExpr);
										if ((cArg.isOptional == true || isNullDef) && !isNullableTy(cArgTy)) {
											cArgTy = TyNull(cArgTy);
										}
										cArgTys.push(cArgTy);
										cai = cai + 1;
									}
									st.ctorArgTypesByClass.set(cls.fullName, cArgTys);
								case _:
							}
						}
					case TTDEnum(en):
						if (en.fullName.length > 0) {
							st.enumOwnerModule.set(en.fullName, mod.name);
							var ci = 0;
							while (ci < en.ctors.length) {
								var ctorName = en.ctors[ci].name;
								if (ctorName.length > 0) {
									var owners = st.enumCtorsByName.get(ctorName);
									if (owners == null) {
										st.enumCtorsByName.set(ctorName, [en.fullName]);
									} else if (!containsStr(owners, en.fullName)) {
										owners.push(en.fullName);
									}
								}
								ci = ci + 1;
							}
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}

		// Lower all modules in deterministic input order.
		var irModules:Array<IrModule> = [];
		var mj = 0;
		while (mj < program.modules.length) {
			var loweredMod = lowerModule(st, program.modules[mj]);
			irModules.push(loweredMod);
			mj = mj + 1;
		}

		// Emit lightweight extern declarations for any referenced external types
		// (e.g. Array, std.Result, haxe.Int64) not present in program.modules so
		// BirVerify resolves every symbol reference cleanly.
		var externMod = buildExternModule(st);
		if (externMod != null) {
			irModules.push(externMod);
		}

		var mainType:Null<String> = null;
		if (program.mainType != null && st.emittedNames.exists(program.mainType)) {
			mainType = program.mainType;
		}

		var irProgram:IrProgram = {
			formatVersion: FORMAT_VERSION,
			modules: irModules,
			mainModule: program.mainModule,
			mainType: mainType
		};

		// Finalize precomputed CastKind values against the complete IrSymtab.
		if (st.castCount > 0) {
			var symtab = IrSymtab.fromProgram(irProgram);
			finalizeCastsInProgram(irProgram, symtab);
		}

		return irProgram;
	}

	static function allocTypeId(st:LowerState):Int {
		var id = st.nextTypeId;
		st.nextTypeId = st.nextTypeId + 1;
		return id;
	}

	static function allocTempVarId(st:LowerState):Int {
		var id = st.nextTempVarId;
		st.nextTempVarId = st.nextTempVarId + 1;
		return id;
	}

	static function typeDeclFullName(decl:TypedTypeDecl):String {
		return switch (decl) {
			case TTDClass(d): d.fullName;
			case TTDInterface(d): d.fullName;
			case TTDEnum(d): d.fullName;
			case TTDAbstract(d): d.fullName;
			case TTDTypedef(d): d.fullName;
		};
	}

	static function lowerModule(st:LowerState, mod:TypedModule):IrModule {
		var decls:Array<IrTypeDecl> = [];
		var usedDeclOrders:Array<Int> = [];
		var nextOrder = 0;
		st.curModName = mod.name;
		st.curModImports = mod.imports;

		var i = 0;
		while (i < mod.types.length) {
			var tDecl = mod.types[i];
			var fullName = typeDeclFullName(tDecl);
			if (fullName.length == 0 || st.emittedNames.exists(fullName)) {
				i = i + 1;
				continue;
			}
			st.emittedNames.set(fullName, true);
			var rawOrder = declRawOrder(tDecl);
			var declOrder = resolveUniqueOrder(rawOrder, usedDeclOrders, nextOrder);
			if (declOrder >= nextOrder) {
				nextOrder = declOrder + 1;
			}
			decls.push(lowerTypeDecl(st, tDecl, declOrder));
			i = i + 1;
		}

		var imports:Array<String> = [];
		var ii = 0;
		while (ii < mod.imports.length) {
			imports.push(mod.imports[ii]);
			ii = ii + 1;
		}

		var dataTables:Array<IrDataTable> = collectModuleDataTables(decls);

		return {
			name: mod.name,
			fileIdx: mod.fileIdx,
			filePath: mod.filePath,
			imports: imports,
			decls: decls,
			dataTables: dataTables,
			span: lowerSpan(mod.span)
		};
	}

	static function collectModuleDataTables(decls:Array<IrTypeDecl>):Array<IrDataTable> {
		var tables:Array<IrDataTable> = [];
		var di = 0;
		while (di < decls.length) {
			switch (decls[di]) {
				case IDClass(cls):
					var fi = 0;
					while (fi < cls.statics.length) {
						var sf = cls.statics[fi];
						if (hasIrMeta(sf.meta, ":dataTable") && sf.init != null) {
							var ints = extractIntArrayLiteral(sf.init);
							if (ints != null) {
								tables.push({
									name: sf.name,
									kind: IrDataKind.DKInts,
									intValues: ints,
									stringValues: [],
									floatValues: [],
									byteValues: [],
									declOrder: tables.length
								});
							}
						}
						fi = fi + 1;
					}
				case IDInterface(_), IDEnum(_), IDAbstract(_), IDTypedef(_):
			}
			di = di + 1;
		}
		return tables;
	}

	static function hasIrMeta(meta:Array<IrMetaEntry>, name:String):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function extractIntArrayLiteral(e:IrExpr):Null<Array<Int>> {
		return switch (e.kind) {
			case EArrayDecl(elements):
				var out:Array<Int> = [];
				var i = 0;
				while (i < elements.length) {
					switch (elements[i].kind) {
						case EConst(ICInt(v)):
							out.push(v);
						case _:
							return null;
					}
					i = i + 1;
				}
				out;
			case _:
				null;
		};
	}

	static function declRawOrder(decl:TypedTypeDecl):Int {
		return switch (decl) {
			case TTDClass(d): d.declOrder;
			case TTDInterface(d): d.declOrder;
			case TTDEnum(d): d.declOrder;
			case TTDAbstract(d): d.declOrder;
			case TTDTypedef(d): d.declOrder;
		};
	}

	static function resolveUniqueOrder(rawOrder:Int, usedOrders:Array<Int>, fallback:Int):Int {
		var order = rawOrder;
		if (order < 0 || containsInt(usedOrders, order)) {
			order = fallback;
			while (containsInt(usedOrders, order)) {
				order = order + 1;
			}
		}
		usedOrders.push(order);
		return order;
	}

	static function lowerTypeDecl(st:LowerState, decl:TypedTypeDecl, declOrder:Int):IrTypeDecl {
		return switch (decl) {
			case TTDClass(d):
				IDClass(lowerClassDecl(st, d, false, declOrder));
			case TTDInterface(d):
				IDInterface(lowerClassDecl(st, d, true, declOrder));
			case TTDEnum(d):
				IDEnum(lowerEnumDecl(st, d, declOrder));
			case TTDAbstract(d):
				IDAbstract(lowerAbstractDecl(st, d, declOrder));
			case TTDTypedef(d):
				IDTypedef(lowerTypedefDecl(st, d, declOrder));
		};
	}

	static function getOrAllocDeclTypeId(st:LowerState, fullName:String):Int {
		var existing = st.declTypeIds.get(fullName);
		if (existing != null && existing > 0) {
			return existing;
		}
		var id = allocTypeId(st);
		st.declTypeIds.set(fullName, id);
		return id;
	}

	static function lowerClassDecl(st:LowerState, d:TypedClassDecl, isInterface:Bool, declOrder:Int):IrClassDecl {
		var typeId = getOrAllocDeclTypeId(st, d.fullName);
		var meta = lowerMetaList(d.meta);
		var metaFlags = computeClassMetaFlags(d, isInterface);
		var capFlags = d.capFlags | (d.isExtern ? CapFlags.CAP_EXTERN : 0);
		var superClass:Null<IrType> = null;
		if (!isInterface && d.superClass != null) {
			superClass = lowerType(st, d.superClass);
		}
		var interfaces = lowerTypeArray(st, d.interfaces);
		var ctor:Null<IrField> = d.ctor != null && !d.ctor.isMacro ? lowerField(st, d.ctor) : null;
		var fields = lowerFieldList(st, d.fields);
		var statics = lowerFieldList(st, d.statics);

		return {
			typeId: typeId,
			fullName: d.fullName,
			pack: copyStrings(d.pack),
			name: d.name,
			meta: meta,
			metaFlags: metaFlags,
			reprRole: lowerReprRole(d.reprRole),
			capFlags: capFlags,
			classKind: lowerClassKind(d.classKind),
			typeParams: lowerTypeParamList(st, d.typeParams),
			superClass: superClass,
			interfaces: interfaces,
			ctor: ctor,
			fields: fields,
			statics: statics,
			declOrder: declOrder,
			span: lowerSpan(d.span)
		};
	}

	static function lowerEnumDecl(st:LowerState, d:TypedEnumDecl, declOrder:Int):IrEnumDecl {
		var typeId = getOrAllocDeclTypeId(st, d.fullName);
		var meta = lowerMetaList(d.meta);
		var metaFlags = computeMetaFlagsFromEntries(d.meta, d.isExtern, d.isPrivate, false, false, false);
		var capFlags = d.capFlags | (d.isExtern ? CapFlags.CAP_EXTERN : 0);
		var ctors:Array<IrEnumCtor> = [];
		var i = 0;
		while (i < d.ctors.length) {
			var c = d.ctors[i];
			ctors.push(lowerEnumCtor(st, c, i));
			i = i + 1;
		}

		return {
			typeId: typeId,
			fullName: d.fullName,
			pack: copyStrings(d.pack),
			name: d.name,
			meta: meta,
			metaFlags: metaFlags,
			reprRole: lowerReprRole(d.reprRole),
			capFlags: capFlags,
			typeParams: lowerTypeParamList(st, d.typeParams),
			ctors: ctors,
			declOrder: declOrder,
			span: lowerSpan(d.span)
		};
	}

	static function lowerEnumCtor(st:LowerState, c:TypedEnumCtor, seqIndex:Int):IrEnumCtor {
		var args:Array<IrVar> = [];
		var i = 0;
		while (i < c.args.length) {
			var irArg = lowerVar(st, c.args[i], UMNone);
			if (c.args[i].defaultExpr != null) {
				irArg.defaultExpr = lowerExpr(st, c.args[i].defaultExpr, UMRead);
			}
			args.push(irArg);
			i = i + 1;
		}
		return {
			name: c.name,
			index: seqIndex,
			args: args,
			ty: lowerType(st, c.ty),
			declOrder: c.declOrder >= 0 ? c.declOrder : seqIndex,
			span: lowerSpan(c.span)
		};
	}

	static function lowerAbstractDecl(st:LowerState, d:TypedAbstractDecl, declOrder:Int):IrAbstractDecl {
		var typeId = getOrAllocDeclTypeId(st, d.fullName);
		var meta = lowerMetaList(d.meta);
		var metaFlags = computeMetaFlagsFromEntries(d.meta, d.isExtern, d.isPrivate, false, true, false);
		var capFlags = d.capFlags | (d.isExtern ? CapFlags.CAP_EXTERN : 0);

		return {
			typeId: typeId,
			fullName: d.fullName,
			implFullName: d.implFullName,
			pack: copyStrings(d.pack),
			name: d.name,
			meta: meta,
			metaFlags: metaFlags,
			reprRole: lowerReprRole(d.reprRole),
			capFlags: capFlags,
			typeParams: lowerTypeParamList(st, d.typeParams),
			underlying: lowerType(st, d.underlying),
			fromTypes: lowerTypeArray(st, d.fromTypes),
			toTypes: lowerTypeArray(st, d.toTypes),
			fields: lowerFieldList(st, d.fields),
			statics: lowerFieldList(st, d.statics),
			declOrder: declOrder,
			span: lowerSpan(d.span)
		};
	}

	static function lowerTypedefDecl(st:LowerState, d:TypedTypedefDecl, declOrder:Int):IrTypedefDecl {
		var typeId = getOrAllocDeclTypeId(st, d.fullName);
		var meta = lowerMetaList(d.meta);
		var metaFlags = computeMetaFlagsFromEntries(d.meta, d.isExtern, d.isPrivate, false, false, false);
		st.activeTypedefs.push(d.fullName);
		var target = lowerType(st, d.target);
		st.activeTypedefs.pop();

		return {
			typeId: typeId,
			fullName: d.fullName,
			pack: copyStrings(d.pack),
			name: d.name,
			meta: meta,
			metaFlags: metaFlags,
			typeParams: lowerTypeParamList(st, d.typeParams),
			target: target,
			declOrder: declOrder,
			span: lowerSpan(d.span)
		};
	}

	static function lowerFieldList(st:LowerState, fields:Array<TypedField>):Array<IrField> {
		var out:Array<IrField> = [];
		var seen:Array<String> = [];
		var i = 0;
		while (i < fields.length) {
			var f = fields[i];
			if (f.name.length == 0 || f.isMacro || containsStr(seen, f.name)) {
				i = i + 1;
				continue;
			}
			seen.push(f.name);
			out.push(lowerField(st, f));
			i = i + 1;
		}
		return out;
	}

	static function lowerField(st:LowerState, f:TypedField):IrField {
		var kind:IrFieldKind = switch (f.kind) {
			case TFKVar(isFinal, isConst):
				IFKVar(isFinal, isConst);
			case TFKMethod(func):
				IFKMethod(lowerFunc(st, func));
		};
		var init:Null<IrExpr> = f.init != null ? lowerExpr(st, f.init, UMRead) : null;
		return {
			name: f.name,
			meta: lowerMetaList(f.meta),
			isPublic: f.isPublic,
			isStatic: f.isStatic,
			isFinal: f.isFinal,
			isInline: f.isInline,
			isOverride: f.isOverride,
			isExtern: f.isExtern,
			ty: lowerType(st, f.ty),
			kind: kind,
			init: init,
			declOrder: f.declOrder >= 0 ? f.declOrder : 0,
			span: lowerSpan(f.span)
		};
	}

	static function lowerFunc(st:LowerState, fn:TypedFunc):IrFunc {
		var args:Array<IrVar> = [];
		var i = 0;
		while (i < fn.args.length) {
			var irArg = lowerVar(st, fn.args[i], UMRead);
			if (fn.args[i].defaultExpr != null) {
				irArg.defaultExpr = lowerExpr(st, fn.args[i].defaultExpr, UMRead);
			}
			args.push(irArg);
			i = i + 1;
		}
		var retTy = lowerType(st, fn.retTy);
		var prevRetTy = st.curRetTy;
		st.curRetTy = retTy;
		var body:Null<IrExpr> = fn.body != null ? lowerExpr(st, fn.body, UMNone) : null;
		st.curRetTy = prevRetTy;
		return {
			args: args,
			retTy: retTy,
			body: body,
			span: lowerSpan(fn.span)
		};
	}

	static function isNullLiteralExpr(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(ICNull): true;
			case EMeta(_, inner): isNullLiteralExpr(inner);
			case _: false;
		};
	}

	static function isNullDefaultTypedExpr(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TConst(TCNull): true;
			case TMeta(_, inner): isNullDefaultTypedExpr(inner);
			case _: false;
		};
	}

	static function isNullableTy(ty:Ty):Bool {
		return switch (TyUtil.followMono(ty)) {
			case TyNull(_): true;
			case TyAbstract(fullName, params, _) if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1): true;
			case _: false;
		};
	}

	static function isNullableIrType(ty:IrType):Bool {
		return switch (ty) {
			case TNull(_): true;
			case _: false;
		};
	}

	/**
	 * Non-strict Null<T> -> T boundary lowering: emits an explicit
	 * `ECast(expr, targetTy, CKDowncast)` so strict targets see an explicit
	 * downcast, preventing an implicit null leak. Skips `null` literals,
	 * `TTypeRef`/`TVoid`/`TError`/`TParam`, already non-null expressions, and
	 * nullable target types.
	 */
	static function maybeUnwrapNull(st:LowerState, expr:IrExpr, targetTy:IrType, span:IrSpan):IrExpr {
		// Unwrap nullable elements inside array literals flowing into Array<T> / ReadOnlyArray<T>
		// (since Typer.inferArray widens elemTy via commonType(T, Null<T>) -> Null<T>).
		switch (expr.kind) {
			case EArrayDecl(elems):
				var targetElemTy:Null<IrType> = switch (targetTy) {
					case TClass("Array", [el]) | TClass("haxe.ds.ReadOnlyArray", [el]): el;
					case _: null;
				};
				if (targetElemTy != null && !isNullableIrType(targetElemTy)) {
					var changed = false;
					var i = 0;
					while (i < elems.length) {
						var unwrapped = maybeUnwrapNull(st, elems[i], targetElemTy, elems[i].span);
						if (unwrapped != elems[i]) {
							elems[i] = unwrapped;
							changed = true;
						}
						i = i + 1;
					}
					if (changed) {
						return {
							kind: EArrayDecl(elems),
							ty: targetTy,
							span: expr.span,
							floatRole: expr.floatRole,
							useMode: expr.useMode
						};
					}
				}
			case _:
		}
		if (!isNullableIrType(expr.ty) || isNullableIrType(targetTy)) {
			return expr;
		}
		if (isNullLiteralExpr(expr)) {
			return expr;
		}
		switch (targetTy) {
			case TTypeRef(_) | TVoid | TError | TParam(_):
				return expr;
			case _:
		}
		switch (expr.ty) {
			case TNull(inner):
				switch (inner) {
					case TTypeRef(_) | TVoid | TError | TParam(_):
						return expr;
					case _:
				}
			case _:
				return expr;
		}
		st.castCount = st.castCount + 1;
		return {
			kind: ECast(expr, targetTy, CKDowncast),
			ty: targetTy,
			span: span,
			floatRole: expr.floatRole,
			useMode: expr.useMode
		};
	}

	static function lowerVar(st:LowerState, v:TypedVar, useMode:UseMode):IrVar {
		var id = v.id >= 0 ? v.id : allocTempVarId(st);
		var floatRole = lowerFloatRole(v.floatRole);
		var ty = lowerTypeWithRole(st, v.ty, floatRole);
		var out:IrVar = {
			id: id,
			name: v.name,
			ty: ty,
			isMutable: v.isMutable,
			isInout: v.isInout,
			isCaptured: v.isCaptured,
			floatRole: floatRole,
			useMode: useMode,
			span: lowerSpan(v.span),
			defaultExpr: null
		};
		if (v.isOptional == true) {
			out.isOptional = true;
		}
		return out;
	}

	static function lowerExpr(st:LowerState, e:TypedExpr, defaultMode:UseMode):IrExpr {
		var floatRole = lowerFloatRole(e.floatRole);
		var ty = lowerTypeWithRole(st, e.ty, floatRole);
		var span = lowerSpan(e.span);
		var mode = defaultMode;

		var kind:IrExprKind = switch (e.kind) {
			case TConst(c):
				mode = defaultMode == UMNone ? UMRead : defaultMode;
				EConst(lowerConst(c));
			case TLocal(v):
				mode = defaultMode == UMNone ? UMRead : defaultMode;
				ELocal(lowerVar(st, v, mode));
			case TArray(target, index):
				mode = defaultMode == UMNone ? UMRead : defaultMode;
				EArray(lowerExpr(st, target, UMBorrow), lowerExpr(st, index, UMRead));
			case TBinOp(op, lhs, rhs):
				lowerBinOpExpr(st, op, lhs, rhs, ty, span, floatRole, defaultMode);
			case TUnOp(op, isPostfix, operand):
				var opMode = switch (op) {
					case UOInc, UODec: UMReadWrite;
					case UONeg, UONot, UOBitNot, UOSpread: UMRead;
				};
				EUnOp(lowerUnOp(op), isPostfix, lowerExpr(st, operand, opMode));
			case TField(target, fieldName, isStatic):
				mode = defaultMode == UMNone ? UMRead : defaultMode;
				var targetMode = isStatic ? UMNone : UMBorrow;
				var irTarget = lowerExpr(st, target, targetMode);
				if (!isStatic) {
					switch (irTarget.ty) {
						case TNull(inner):
							irTarget = maybeUnwrapNull(st, irTarget, inner, irTarget.span);
						case _:
					}
				}
				EField(irTarget, fieldName, isStatic);
			case TTypeExpr(fullName):
				if (fullName == "trace") {
					mode = defaultMode == UMNone ? UMRead : defaultMode;
					noteExternClass(st, "haxe.Log");
					var logTarget:IrExpr = {
						kind: ETypeExpr("haxe.Log"),
						ty: TTypeRef(TClass("haxe.Log", [])),
						span: span,
						floatRole: FRNone,
						useMode: UMNone
					};
					EField(logTarget, "trace", true);
				} else {
					var enumFull = resolveEnumCtorOwner(st, fullName, e.ty);
					if (enumFull != null) {
						mode = defaultMode == UMNone ? UMRead : defaultMode;
						noteExternEnum(st, enumFull);
						var enumTarget:IrExpr = {
							kind: ETypeExpr(enumFull),
							ty: TTypeRef(TEnum(enumFull, [])),
							span: span,
							floatRole: FRNone,
							useMode: UMNone
						};
						EField(enumTarget, fullName, true);
					} else {
						noteExternTypeExpr(st, fullName, e.ty);
						ETypeExpr(fullName);
					}
				}
			case TCall(callee, args):
				var loweredCallee = lowerExpr(st, callee, UMRead);
				var loweredArgs = lowerExprList(st, args, UMRead);
				switch (loweredCallee.ty) {
					case TFn(fnParams, _):
						var pi = 0;
						while (pi < loweredArgs.length && pi < fnParams.length) {
							if (!fnParams[pi].isOptional) {
								loweredArgs[pi] = maybeUnwrapNull(st, loweredArgs[pi], fnParams[pi].ty, loweredArgs[pi].span);
							}
							pi = pi + 1;
						}
					case _:
				}
				ECall(loweredCallee, loweredArgs);
			case TNew(classFullName, typeParams, args):
				noteExternClass(st, classFullName);
				var loweredNewArgs = lowerExprList(st, args, UMRead);
				var ctorArgTys = st.ctorArgTypesByClass.get(classFullName);
				if (ctorArgTys != null) {
					var ci = 0;
					while (ci < loweredNewArgs.length && ci < ctorArgTys.length) {
						loweredNewArgs[ci] = maybeUnwrapNull(st, loweredNewArgs[ci], lowerType(st, ctorArgTys[ci]), loweredNewArgs[ci].span);
						ci = ci + 1;
					}
				}
				ENew(classFullName, lowerTypeArray(st, typeParams), loweredNewArgs);
			case TFunction(func):
				EFunction(lowerFunc(st, func));
			case TVar(v, init):
				var irVar = lowerVar(st, v, v.isMutable ? UMWrite : UMRead);
				var irInit:Null<IrExpr> = init != null ? maybeUnwrapNull(st, lowerExpr(st, init, UMMove), irVar.ty, lowerSpan(init.span)) : null;
				EVar(irVar, irInit);
			case TBlock(stmts):
				var rf = tryLowerRangeFor(st, stmts);
				if (rf != null) {
					rf;
				} else {
					var loweredStmts:Array<IrExpr> = [];
					var i = 0;
					while (i < stmts.length) {
						var isLast = i == stmts.length - 1;
						var stmtMode = isLast ? defaultMode : UMNone;
						loweredStmts.push(lowerExpr(st, stmts[i], stmtMode));
						i = i + 1;
					}
					EBlock(loweredStmts);
				}
			case TIf(cond, thenBranch, elseBranch):
				var irCond = lowerExpr(st, cond, UMRead);
				var irThen = lowerExpr(st, thenBranch, defaultMode);
				var irElse:Null<IrExpr> = elseBranch != null ? lowerExpr(st, elseBranch, defaultMode) : null;
				EIf(irCond, irThen, irElse);
			case TWhile(cond, body, isDoWhile):
				EWhile(lowerExpr(st, cond, UMRead), lowerExpr(st, body, UMNone), isDoWhile);
			case TSwitch(subject, cases, defaultBody):
				var irSubj = lowerExpr(st, subject, UMRead);
				var irCases:Array<IrSwitchCase> = [];
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					if (c.values.length > 0) {
						irCases.push({
							values: lowerExprList(st, c.values, UMRead),
							body: lowerExpr(st, c.body, defaultMode),
							span: lowerSpan(c.span)
						});
					}
					ci = ci + 1;
				}
				var irDef:Null<IrExpr> = defaultBody != null ? lowerExpr(st, defaultBody, defaultMode) : null;
				var isExhaustive = irDef != null || isEnumLikeSubject(subject) || isBoolTy(subject.ty);
				ESwitch(irSubj, irCases, irDef, isExhaustive);
			case TTry(body, catches):
				var irBody = lowerExpr(st, body, defaultMode);
				var irCatches:Array<IrCatch> = [];
				var ki = 0;
				while (ki < catches.length) {
					var kc = catches[ki];
					irCatches.push({
						local: lowerVar(st, kc.local, UMRead),
						body: lowerExpr(st, kc.body, defaultMode),
						span: lowerSpan(kc.span)
					});
					ki = ki + 1;
				}
				ETry(irBody, irCatches);
			case TReturn(value):
				var irRetVal = value != null ? lowerExpr(st, value, UMMove) : null;
				if (irRetVal != null && st.curRetTy != null) {
					irRetVal = maybeUnwrapNull(st, irRetVal, st.curRetTy, irRetVal.span);
				}
				EReturn(irRetVal);
			case TBreak:
				EBreak;
			case TContinue:
				EContinue;
			case TThrow(value):
				EThrow(lowerExpr(st, value, UMMove));
			case TCast(inner, targetTy):
				st.castCount = st.castCount + 1;
				var irInner = lowerExpr(st, inner, UMRead);
				var irTarget = lowerTypeWithRole(st, targetTy, floatRole);
				// Placeholder CastKind; resolved in finalizeCastsInProgram against full IrSymtab.
				ECast(irInner, irTarget, CKDowncast);
			case TArrayDecl(elements):
				var loweredElems = lowerExprList(st, elements, UMMove);
				var arrElemTy:Null<IrType> = switch (ty) {
					case TClass("Array", [el]) | TClass("haxe.ds.ReadOnlyArray", [el]): el;
					case _: null;
				};
				if (arrElemTy != null) {
					var ei = 0;
					while (ei < loweredElems.length) {
						loweredElems[ei] = maybeUnwrapNull(st, loweredElems[ei], arrElemTy, loweredElems[ei].span);
						ei = ei + 1;
					}
				}
				EArrayDecl(loweredElems);
			case TObjectDecl(fields):
				var objTypeId = extractNominalTypeId(st, ty);
				var irFields:Array<IrObjectField> = [];
				var fi = 0;
				while (fi < fields.length) {
					var f = fields[fi];
					if (f.name.length > 0) {
						irFields.push({
							name: f.name,
							expr: lowerExpr(st, f.expr, UMMove),
							span: lowerSpan(f.span)
						});
					}
					fi = fi + 1;
				}
				EObjectDecl(objTypeId, irFields);
			case TMeta(meta, inner):
				EMeta(lowerMeta(meta), lowerExpr(st, inner, defaultMode));
			case TEnumIndex(inner):
				EEnumIndex(lowerExpr(st, inner, UMBorrow));
			case TEnumParameter(inner, enumFullName, ctorName, paramIndex):
				noteExternEnum(st, enumFullName);
				EEnumParameter(lowerExpr(st, inner, UMBorrow), enumFullName, ctorName, paramIndex);
		};

		return {
			kind: kind,
			ty: ty,
			span: span,
			floatRole: floatRole,
			useMode: mode
		};
	}

	static function lowerBinOpExpr(
		st:LowerState,
		op:BinOp,
		lhs:TypedExpr,
		rhs:TypedExpr,
		resTy:IrType,
		span:IrSpan,
		floatRole:FloatRole,
		defaultMode:UseMode
	):IrExprKind {
		return switch (op) {
			case BONullCoalesce:
				// Preserve null-coalescing without duplicating side-effecting LHS.
				var nullConst:IrExpr = {
					kind: EConst(ICNull),
					ty: resTy,
					span: span,
					floatRole: FRNone,
					useMode: UMRead
				};
				switch (lhs.kind) {
					case TLocal(_), TConst(_):
						var lhsCheck = lowerExpr(st, lhs, UMRead);
						var lhsVal = lowerExpr(st, lhs, defaultMode == UMNone ? UMRead : defaultMode);
						var cond:IrExpr = {
							kind: EBinOp(BONotEq, lhsCheck, nullConst),
							ty: TBool,
							span: span,
							floatRole: FRNone,
							useMode: UMRead
						};
						EIf(cond, lhsVal, lowerExpr(st, rhs, defaultMode == UMNone ? UMRead : defaultMode));
					case _:
						var irLhs = lowerExpr(st, lhs, UMRead);
						var tmpVar:IrVar = {
							id: allocTempVarId(st),
							name: "__nc_tmp",
							ty: irLhs.ty,
							isMutable: false,
							isInout: false,
							isCaptured: false,
							floatRole: floatRole,
							useMode: UMRead,
							span: span,
							defaultExpr: null
						};
						var declExpr:IrExpr = {
							kind: EVar(tmpVar, irLhs),
							ty: TVoid,
							span: span,
							floatRole: FRNone,
							useMode: UMNone
						};
						var refCheck:IrExpr = {
							kind: ELocal(tmpVar),
							ty: irLhs.ty,
							span: span,
							floatRole: floatRole,
							useMode: UMRead
						};
						var refVal:IrExpr = {
							kind: ELocal(tmpVar),
							ty: irLhs.ty,
							span: span,
							floatRole: floatRole,
							useMode: defaultMode == UMNone ? UMRead : defaultMode
						};
						var cond2:IrExpr = {
							kind: EBinOp(BONotEq, refCheck, nullConst),
							ty: TBool,
							span: span,
							floatRole: FRNone,
							useMode: UMRead
						};
						var ifExpr:IrExpr = {
							kind: EIf(cond2, refVal, lowerExpr(st, rhs, defaultMode == UMNone ? UMRead : defaultMode)),
							ty: resTy,
							span: span,
							floatRole: floatRole,
							useMode: UMRead
						};
						EBlock([declExpr, ifExpr]);
				}
			case BOAssign:
				var irLhs = lowerExpr(st, lhs, UMWrite);
				var irRhs = maybeUnwrapNull(st, lowerExpr(st, rhs, UMMove), irLhs.ty, lowerSpan(rhs.span));
				EBinOp(BOAssign, irLhs, irRhs);
			case BOAssignOp(inner):
				EBinOp(BOAssignOp(lowerBinOp(inner)), lowerExpr(st, lhs, UMReadWrite), lowerExpr(st, rhs, UMRead));
			case BOAdd, BOSub, BOMul, BODiv, BOMod, BOAnd, BOOr, BOEq, BONe,
				BOLt, BOLe, BOGt, BOGe, BOBitAnd, BOBitOr, BOBitXor,
				BOShl, BOShr, BOUShr, BOInterval, BOIn:
				EBinOp(lowerBinOp(op), lowerExpr(st, lhs, UMRead), lowerExpr(st, rhs, UMRead));
		};
	}

	/**
	 * Reconstructs structured ERangeFor(iterVar, startExpr, endExpr, body) from
	 * the canonical 3-statement block emitted by typer.Typer.inferFor for
	 * integer range loops `for (i in start...end)`.
	 */
	static function tryLowerRangeFor(st:LowerState, stmts:Array<TypedExpr>):Null<IrExprKind> {
		if (stmts.length != 3) {
			return null;
		}
		var startVar:TypedVar;
		var startExpr:TypedExpr;
		switch (stmts[0].kind) {
			case TVar(v, init) if (init != null && isIntTy(v.ty)):
				startVar = v;
				startExpr = init;
			case _:
				return null;
		}
		var endVar:TypedVar;
		var endExpr:TypedExpr;
		switch (stmts[1].kind) {
			case TVar(v, init) if (init != null && isIntTy(v.ty)):
				endVar = v;
				endExpr = init;
			case _:
				return null;
		}
		switch (stmts[2].kind) {
			case TWhile(cond, body, false):
				var condOk = switch (cond.kind) {
					case TBinOp(BOLt, lhs, rhs):
						isLocalWithId(lhs, startVar.id) && isLocalWithId(rhs, endVar.id);
					case _:
						false;
				};
				if (!condOk) {
					return null;
				}
				switch (body.kind) {
					case TBlock(bodyStmts) if (bodyStmts.length == 2):
						switch (bodyStmts[0].kind) {
							case TVar(iterVar, init) if (init != null):
								var incOk = switch (init.kind) {
									case TUnOp(UOInc, true, operand):
										isLocalWithId(operand, startVar.id);
									case _:
										false;
								};
								if (!incOk) {
									return null;
								}
								return ERangeFor(
									lowerVar(st, iterVar, UMWrite),
									lowerExpr(st, startExpr, UMRead),
									lowerExpr(st, endExpr, UMRead),
									lowerExpr(st, bodyStmts[1], UMNone)
								);
							case _:
								return null;
						}
					case _:
						return null;
				}
			case _:
				return null;
		}
	}

	static function isLocalWithId(e:TypedExpr, id:Int):Bool {
		return switch (e.kind) {
			case TLocal(v): v.id == id;
			case _: false;
		};
	}

	static function isIntTy(ty:Ty):Bool {
		return switch (TyUtil.follow(ty)) {
			case TyInt: true;
			case _: false;
		};
	}

	static function isBoolTy(ty:Ty):Bool {
		return switch (TyUtil.follow(ty)) {
			case TyBool: true;
			case _: false;
		};
	}

	static function isEnumLikeSubject(e:TypedExpr):Bool {
		return switch (e.kind) {
			case TEnumIndex(_): true;
			case _: isEnumLike(e.ty);
		};
	}

	static function isEnumLike(ty:Ty):Bool {
		return switch (TyUtil.follow(ty)) {
			case TyEnum(_, _): true;
			case _: false;
		};
	}

	static function lowerExprList(st:LowerState, items:Array<TypedExpr>, mode:UseMode):Array<IrExpr> {
		var out:Array<IrExpr> = [];
		var i = 0;
		while (i < items.length) {
			out.push(lowerExpr(st, items[i], mode));
			i = i + 1;
		}
		return out;
	}

	static function lowerConst(c:TypedConst):IrConst {
		return switch (c) {
			case TCInt(v): ICInt(v);
			case TCFloat(v): ICFloat(v);
			case TCString(v): ICString(v);
			case TCBool(v): ICBool(v);
			case TCNull: ICNull;
			case TCThis: ICThis;
			case TCSuper: ICSuper;
		};
	}

	static function lowerBinOp(op:BinOp):IrBinOp {
		return switch (op) {
			case BOAdd: BOAdd;
			case BOSub: BOSub;
			case BOMul: BOMul;
			case BODiv: BODiv;
			case BOMod: BOMod;
			case BOAnd: BOBoolAnd;
			case BOOr: BOBoolOr;
			case BOEq: BOEq;
			case BONe: BONotEq;
			case BOLt: BOLt;
			case BOLe: BOLtEq;
			case BOGt: BOGt;
			case BOGe: BOGtEq;
			case BOBitAnd: BOAnd;
			case BOBitOr: BOOr;
			case BOBitXor: BOXor;
			case BOShl: BOShl;
			case BOShr: BOShr;
			case BOUShr: BOUShr;
			case BOInterval: BOInterval;
			case BOIn: BOEq;
			case BONullCoalesce: BOEq;
			case BOAssign: BOAssign;
			case BOAssignOp(inner): BOAssignOp(lowerBinOp(inner));
		};
	}

	static function lowerUnOp(op:UnOp):IrUnOp {
		return switch (op) {
			case UONeg: UONeg;
			case UONot: UONot;
			case UOBitNot: UONegBits;
			case UOInc: UOIncrement;
			case UODec: UODecrement;
			case UOSpread: UOSpread;
		};
	}

	static function lowerType(st:LowerState, ty:Ty):IrType {
		return lowerTypeWithRole(st, ty, FRNone);
	}

	static function lowerTypeWithRole(st:LowerState, ty:Ty, floatRole:FloatRole):IrType {
		var resolved = TyUtil.followMono(ty);
		return switch (resolved) {
			case TyVoid: TVoid;
			case TyBool: TBool;
			case TyInt: TInt(32);
			case TyFloat: TFloat(floatRole);
			case TyString: TString;
			case TyNull(inner): TNull(lowerType(st, inner));
			case TyClass(fullName, params):
				noteExternClass(st, fullName);
				TClass(fullName, lowerTypeArray(st, params));
			case TyInterface(fullName, params):
				noteExternInterface(st, fullName);
				TInterface(fullName, lowerTypeArray(st, params));
			case TyEnum(fullName, params):
				noteExternEnum(st, fullName);
				TEnum(fullName, lowerTypeArray(st, params));
			case TyAbstract(fullName, params, underlying):
				if ((fullName == "Null" || fullName == "StdTypes.Null") && params.length == 1) {
					TNull(lowerType(st, params[0]));
				} else {
					noteExternAbstract(st, fullName);
					TAbstract(fullName, lowerTypeArray(st, params), lowerType(st, underlying));
				}
			case TyTypedef(fullName, params, target):
				var typeId = st.declTypeIds.get(fullName);
				if (typeId == null || typeId <= 0) {
					typeId = st.typedefTypeIds.get(fullName);
				}
				if (typeId == null || typeId <= 0) {
					typeId = allocTypeId(st);
					st.typedefTypeIds.set(fullName, typeId);
				}
				var lp = lowerTypeArray(st, params);
				if (containsStr(st.activeTypedefs, fullName) || st.activeTypedefs.length > 16) {
					TTypedef(typeId, fullName, lp, TError);
				} else {
					st.activeTypedefs.push(fullName);
					var lt = lowerType(st, target);
					st.activeTypedefs.pop();
					TTypedef(typeId, fullName, lp, lt);
				}
			case TyAnon(fields):
				// Redline 1: Every distinct TyAnon occurrence gets its own positive typeId.
				var anonId = allocTypeId(st);
				if (containsAnonRef(st.activeAnons, fields) || st.activeAnons.length > 16) {
					TAnon(anonId, []);
				} else {
					st.activeAnons.push(fields);
					var irFields:Array<IrAnonField> = [];
					var i = 0;
					while (i < fields.length) {
						var f = fields[i];
						irFields.push({
							name: f.name,
							ty: lowerType(st, f.ty),
							isOptional: f.isOptional,
							isFinal: f.isFinal
						});
						i = i + 1;
					}
					st.activeAnons.pop();
					TAnon(anonId, irFields);
				}
			case TyFn(args, ret):
				var irArgs:Array<IrFnArg> = [];
				var i = 0;
				while (i < args.length) {
					var a = args[i];
					irArgs.push({
						name: a.name,
						ty: lowerType(st, a.ty),
						isOptional: a.isOptional
					});
					i = i + 1;
				}
				TFn(irArgs, lowerType(st, ret));
			case TyParam(info):
				TParam(lowerTypeParam(st, info));
			case TyMono(_):
				TError;
			case TyDynamic(inner):
				inner != null ? lowerType(st, inner) : TError;
			case TyTypeRef(target):
				TTypeRef(lowerType(st, target));
			case TyError:
				TError;
		};
	}

	static function extractNominalTypeId(st:LowerState, ty:IrType):Int {
		return switch (ty) {
			case TAnon(typeId, _) if (typeId > 0): typeId;
			case TTypedef(typeId, _, _, _) if (typeId > 0): typeId;
			case _: allocTypeId(st);
		};
	}

	static function lowerTypeArray(st:LowerState, items:Array<Ty>):Array<IrType> {
		var out:Array<IrType> = [];
		var i = 0;
		while (i < items.length) {
			out.push(lowerType(st, items[i]));
			i = i + 1;
		}
		return out;
	}

	static function lowerTypeParam(st:LowerState, tp:TypeParamInfo):IrTypeParamInfo {
		return {
			name: tp.name,
			ownerId: tp.ownerId,
			constraints: lowerTypeArray(st, tp.constraints)
		};
	}

	static function lowerTypeParamList(st:LowerState, items:Array<TypeParamInfo>):Array<IrTypeParamInfo> {
		var out:Array<IrTypeParamInfo> = [];
		var i = 0;
		while (i < items.length) {
			out.push(lowerTypeParam(st, items[i]));
			i = i + 1;
		}
		return out;
	}

	static function lowerReprRole(role:typer.Types.ReprRole):ReprRole {
		return switch (role) {
			case RRPlainClass: RRPlainClass;
			case RRDataClass: RRDataClass;
			case RRValueType: RRValueType;
			case RRInterface: RRInterface;
			case RREnum: RREnum;
			case RRAbstract: RRAbstract;
			case RRSharedHandle: RRSharedHandle;
			case RRSealed: RRSealed;
			case RRExtension: RRExtension;
			case RRTopLevel: RRTopLevel;
		};
	}

	static function lowerFloatRole(role:typer.Types.FloatRole):FloatRole {
		return switch (role) {
			case FRNone: FRNone;
			case FRValue: FRValue;
			case FRAccumulator: FRAccumulator;
			case FRBits: FRBits;
			case FRWire: FRWire;
			case FRNumericHelper: FRNumericHelper;
			case FRIntToFloat: FRIntToFloat;
		};
	}

	static function lowerClassKind(ck:ClassKindMarker):IrClassKind {
		return switch (ck) {
			case KNormal: CKNormal;
			case KAbstractImpl(name): CKAbstractImpl(name);
			case KExtension: CKExtension;
			case KTopLevel: CKTopLevel;
		};
	}

	static function lowerSpan(sp:Span):IrSpan {
		return {
			fileIdx: sp.fileIdx,
			start: sp.start,
			end: sp.end,
			line: sp.line,
			col: sp.col
		};
	}

	static function lowerMeta(m:MetaEntry):IrMetaEntry {
		var params:Array<String> = [];
		var i = 0;
		while (i < m.params.length) {
			params.push(metaParamSummary(m.params[i]));
			i = i + 1;
		}
		var metaName = m.isColon && (m.name.length == 0 || m.name.charAt(0) != ":") ? ":" + m.name : m.name;
		return {name: metaName, params: params};
	}

	static function metaParamSummary(e:typer.Ast.Expr):String {
		return switch (e.kind) {
			case EString(s): s;
			case EInt(v, _): v;
			case EFloat(v): v;
			case EBool(b): b ? "true" : "false";
			case EIdent(name): name;
			case EField(target, field, _):
				var prefix = metaParamSummary(target);
				prefix != "<expr>" ? prefix + "." + field : "<expr>";
			case EBinOp(BOAssign, lhs, rhs):
				var l = metaParamSummary(lhs);
				var r = metaParamSummary(rhs);
				(l != "<expr>" && r != "<expr>") ? l + "=" + r : "<expr>";
			case EArray(elems):
				var items:Array<String> = [];
				var j = 0;
				while (j < elems.length) {
					var part = metaParamSummary(elems[j]);
					if (part == "<expr>") return "<expr>";
					items.push(part);
					j = j + 1;
				}
				"[" + items.join(",") + "]";
			case ENull: "null";
			case _: "<expr>";
		};
	}

	static function lowerMetaList(items:Array<MetaEntry>):Array<IrMetaEntry> {
		var out:Array<IrMetaEntry> = [];
		var i = 0;
		while (i < items.length) {
			out.push(lowerMeta(items[i]));
			i = i + 1;
		}
		return out;
	}

	static function computeClassMetaFlags(d:TypedClassDecl, isInterface:Bool):Int {
		var flags = computeMetaFlagsFromEntries(d.meta, d.isExtern, d.isPrivate, d.isFinal, d.isAbstract, isInterface);
		var fi = 0;
		while (fi < d.fields.length) {
			if (hasMetaName(d.fields[fi].meta, "recordMember")) {
				flags = flags | DeclMetaFlags.RECORD_MEMBER;
				break;
			}
			fi = fi + 1;
		}
		return flags;
	}

	static function computeMetaFlagsFromEntries(
		meta:Array<MetaEntry>,
		isExtern:Bool,
		isPrivate:Bool,
		isFinal:Bool,
		isAbstract:Bool,
		isInterface:Bool
	):Int {
		var flags = DeclMetaFlags.NONE;
		if (hasMetaName(meta, "valueType")) flags = flags | DeclMetaFlags.VALUE_TYPE;
		if (hasMetaName(meta, "dataClass")) flags = flags | DeclMetaFlags.DATA_CLASS;
		if (hasMetaName(meta, "sharedHandle")) flags = flags | DeclMetaFlags.SHARED_HANDLE;
		if (hasMetaName(meta, "recordMember")) flags = flags | DeclMetaFlags.RECORD_MEMBER;
		if (isExtern) flags = flags | DeclMetaFlags.EXTERN;
		if (isPrivate) flags = flags | DeclMetaFlags.PRIVATE;
		if (isFinal) flags = flags | DeclMetaFlags.FINAL;
		if (isAbstract) flags = flags | DeclMetaFlags.ABSTRACT;
		if (isInterface) flags = flags | DeclMetaFlags.INTERFACE;
		return flags;
	}

	static function hasMetaName(meta:Array<MetaEntry>, name:String):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	// ---- Extern symbol tracking ----

	static function noteExternClass(st:LowerState, fullName:String):Void {
		if (fullName.length == 0 || st.declaredNames.exists(fullName) || st.externSeen.exists(fullName)) {
			return;
		}
		st.externSeen.set(fullName, true);
		st.externClasses.push(fullName);
	}

	static function noteExternInterface(st:LowerState, fullName:String):Void {
		if (fullName.length == 0 || st.declaredNames.exists(fullName) || st.externSeen.exists(fullName)) {
			return;
		}
		st.externSeen.set(fullName, true);
		st.externInterfaces.push(fullName);
	}

	static function noteExternEnum(st:LowerState, fullName:String):Void {
		if (fullName.length == 0 || st.declaredNames.exists(fullName) || st.externSeen.exists(fullName)) {
			return;
		}
		st.externSeen.set(fullName, true);
		st.externEnums.push(fullName);
	}

	static function noteExternAbstract(st:LowerState, fullName:String):Void {
		if (fullName.length == 0 || st.declaredNames.exists(fullName) || st.externSeen.exists(fullName)) {
			return;
		}
		st.externSeen.set(fullName, true);
		st.externAbstracts.push(fullName);
	}

	static function resolveEnumCtorOwner(st:LowerState, name:String, exprTy:Ty):Null<String> {
		if (name.length == 0 || name.indexOf(".") >= 0 || st.declaredNames.exists(name)) {
			return null;
		}
		// Never rewrite an identifier whose resolved type is already a non-enum
		// type (for example builtin stdlib `Math` when an unrelated enum declares
		// a constructor also named `Math`).
		if (isNonEnumTypeRef(exprTy)) {
			return null;
		}
		var tyOwner = extractEnumFullNameFromTy(exprTy);
		if (tyOwner != null) {
			return tyOwner;
		}
		var candidates = st.enumCtorsByName.get(name);
		if (candidates == null || candidates.length == 0) {
			return null;
		}
		if (candidates.length == 1) {
			return candidates[0];
		}
		// Prefer enum declared in the active module.
		var i = 0;
		while (i < candidates.length) {
			var c = candidates[i];
			if (st.enumOwnerModule.get(c) == st.curModName) {
				return c;
			}
			i = i + 1;
		}
		// Prefer enum imported by the active module.
		i = 0;
		while (i < candidates.length) {
			var c = candidates[i];
			var ownerMod = st.enumOwnerModule.get(c);
			if (isEnumImported(st.curModImports, c, ownerMod)) {
				return c;
			}
			i = i + 1;
		}
		// Prefer enum in the same package as the active module.
		var curPkg = packageOfName(st.curModName);
		if (curPkg.length > 0) {
			i = 0;
			while (i < candidates.length) {
				var c = candidates[i];
				if (packageOfName(c) == curPkg) {
					return c;
				}
				i = i + 1;
			}
		}
		return null;
	}

	static function isNonEnumTypeRef(ty:Ty):Bool {
		return switch (TyUtil.followMono(ty)) {
			case TyTypeRef(inner):
				switch (TyUtil.followMono(inner)) {
					case TyEnum(_, _), TyMono(_), TyDynamic(_): false;
					case _: true;
				}
			case _: false;
		};
	}

	static function extractEnumFullNameFromTy(ty:Ty):Null<String> {
		return switch (TyUtil.followMono(ty)) {
			case TyEnum(fullName, _): fullName;
			case TyFn(_, retTy):
				switch (TyUtil.followMono(retTy)) {
					case TyEnum(fullName, _): fullName;
					case _: null;
				}
			case TyTypeRef(inner):
				switch (TyUtil.followMono(inner)) {
					case TyEnum(fullName, _): fullName;
					case _: null;
				}
			case _: null;
		};
	}

	static function isEnumImported(imports:Array<String>, enumFullName:String, ownerMod:Null<String>):Bool {
		var i = 0;
		while (i < imports.length) {
			var imp = imports[i];
			if (imp == enumFullName) {
				return true;
			}
			if (ownerMod != null && (imp == ownerMod || imp == ownerMod + ".*")) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function packageOfName(fullName:String):String {
		var idx = fullName.lastIndexOf(".");
		if (idx <= 0) {
			return "";
		}
		return fullName.substr(0, idx);
	}

	static function noteExternTypeExpr(st:LowerState, fullName:String, exprTy:Ty):Void {
		if (fullName.length == 0 || st.declaredNames.exists(fullName) || st.externSeen.exists(fullName)) {
			return;
		}
		switch (TyUtil.followMono(exprTy)) {
			case TyTypeRef(inner):
				switch (TyUtil.followMono(inner)) {
					case TyEnum(_, _): noteExternEnum(st, fullName);
					case TyInterface(_, _): noteExternInterface(st, fullName);
					case TyAbstract(_, _, _): noteExternAbstract(st, fullName);
					case _: noteExternClass(st, fullName);
				}
			case _:
				noteExternClass(st, fullName);
		}
	}

	static function buildExternModule(st:LowerState):Null<IrModule> {
		if (st.externClasses.length == 0 && st.externInterfaces.length == 0 && st.externEnums.length == 0 && st.externAbstracts.length == 0) {
			return null;
		}
		var zeroSpan:IrSpan = {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
		var decls:Array<IrTypeDecl> = [];
		var order = 0;

		var ci = 0;
		while (ci < st.externClasses.length) {
			var fullName = st.externClasses[ci];
			decls.push(IDClass(makeExternClass(st, fullName, false, order, zeroSpan)));
			order = order + 1;
			ci = ci + 1;
		}
		var ii = 0;
		while (ii < st.externInterfaces.length) {
			var fullName = st.externInterfaces[ii];
			decls.push(IDInterface(makeExternClass(st, fullName, true, order, zeroSpan)));
			order = order + 1;
			ii = ii + 1;
		}
		var ei = 0;
		while (ei < st.externEnums.length) {
			var fullName = st.externEnums[ei];
			var split = splitFullName(fullName);
			decls.push(IDEnum({
				typeId: allocTypeId(st),
				fullName: fullName,
				pack: split.pack,
				name: split.name,
				meta: [],
				metaFlags: DeclMetaFlags.EXTERN,
				reprRole: RREnum,
				capFlags: CapFlags.CAP_EXTERN,
				typeParams: [],
				ctors: [],
				declOrder: order,
				span: zeroSpan
			}));
			order = order + 1;
			ei = ei + 1;
		}
		var ai = 0;
		while (ai < st.externAbstracts.length) {
			var fullName = st.externAbstracts[ai];
			var split = splitFullName(fullName);
			decls.push(IDAbstract({
				typeId: allocTypeId(st),
				fullName: fullName,
				implFullName: fullName + "_Impl_",
				pack: split.pack,
				name: split.name,
				meta: [],
				metaFlags: DeclMetaFlags.EXTERN | DeclMetaFlags.ABSTRACT,
				reprRole: RRAbstract,
				capFlags: CapFlags.CAP_EXTERN,
				typeParams: [],
				underlying: TError,
				fromTypes: [],
				toTypes: [],
				fields: [],
				statics: [],
				declOrder: order,
				span: zeroSpan
			}));
			order = order + 1;
			ai = ai + 1;
		}

		return {
			name: EXTERN_MODULE_NAME,
			fileIdx: 0,
			filePath: EXTERN_MODULE_NAME,
			imports: [],
			decls: decls,
			dataTables: [],
			span: zeroSpan
		};
	}

	static function makeExternClass(st:LowerState, fullName:String, isInterface:Bool, order:Int, span:IrSpan):IrClassDecl {
		var split = splitFullName(fullName);
		return {
			typeId: allocTypeId(st),
			fullName: fullName,
			pack: split.pack,
			name: split.name,
			meta: [],
			metaFlags: DeclMetaFlags.EXTERN | (isInterface ? DeclMetaFlags.INTERFACE : 0),
			reprRole: isInterface ? RRInterface : RRPlainClass,
			capFlags: CapFlags.CAP_EXTERN,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [],
			declOrder: order,
			span: span
		};
	}

	static function splitFullName(fullName:String):{pack:Array<String>, name:String} {
		var parts = fullName.split(".");
		if (parts.length <= 1) {
			return {pack: [], name: fullName};
		}
		var name = parts[parts.length - 1];
		var pack:Array<String> = [];
		var i = 0;
		while (i < parts.length - 1) {
			pack.push(parts[i]);
			i = i + 1;
		}
		return {pack: pack, name: name};
	}

	// ---- Post-pass CastKind classification ----

	static function finalizeCastsInProgram(prog:IrProgram, symtab:IrSymtab):Void {
		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				finalizeCastsInDecl(mod.decls[di], symtab);
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	static function finalizeCastsInDecl(decl:IrTypeDecl, symtab:IrSymtab):Void {
		switch (decl) {
			case IDClass(d), IDInterface(d):
				if (d.ctor != null) finalizeCastsInField(d.ctor, symtab);
				finalizeCastsInFields(d.fields, symtab);
				finalizeCastsInFields(d.statics, symtab);
			case IDAbstract(d):
				finalizeCastsInFields(d.fields, symtab);
				finalizeCastsInFields(d.statics, symtab);
			case IDEnum(_), IDTypedef(_):
		}
	}

	static function finalizeCastsInFields(fields:Array<IrField>, symtab:IrSymtab):Void {
		var i = 0;
		while (i < fields.length) {
			finalizeCastsInField(fields[i], symtab);
			i = i + 1;
		}
	}

	static function finalizeCastsInField(f:IrField, symtab:IrSymtab):Void {
		if (f.init != null) {
			finalizeCastsInExpr(f.init, symtab);
		}
		switch (f.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				if (func.body != null) {
					finalizeCastsInExpr(func.body, symtab);
				}
		}
	}

	static function finalizeCastsInExpr(e:IrExpr, symtab:IrSymtab):Void {
		switch (e.kind) {
			case ECast(inner, targetTy, _):
				finalizeCastsInExpr(inner, symtab);
				var isArrBoundary = isArrayBoundaryCast(inner.ty, targetTy, symtab);
				var ck = IrQueries.classifyCast(inner.ty, targetTy, isArrBoundary, symtab);
				e.kind = ECast(inner, targetTy, ck);
			case EConst(_), ELocal(_), ETypeExpr(_), EBreak, EContinue:
			case EArray(target, index):
				finalizeCastsInExpr(target, symtab);
				finalizeCastsInExpr(index, symtab);
			case EBinOp(_, lhs, rhs):
				finalizeCastsInExpr(lhs, symtab);
				finalizeCastsInExpr(rhs, symtab);
			case EUnOp(_, _, operand):
				finalizeCastsInExpr(operand, symtab);
			case EField(target, _, _):
				finalizeCastsInExpr(target, symtab);
			case ECall(callee, args):
				finalizeCastsInExpr(callee, symtab);
				finalizeCastsInExprList(args, symtab);
			case ENew(_, _, args):
				finalizeCastsInExprList(args, symtab);
			case EFunction(func):
				if (func.body != null) {
					finalizeCastsInExpr(func.body, symtab);
				}
			case EVar(_, init):
				if (init != null) {
					finalizeCastsInExpr(init, symtab);
				}
			case EBlock(stmts):
				finalizeCastsInExprList(stmts, symtab);
			case EIf(cond, thenB, elseB):
				finalizeCastsInExpr(cond, symtab);
				finalizeCastsInExpr(thenB, symtab);
				if (elseB != null) {
					finalizeCastsInExpr(elseB, symtab);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				finalizeCastsInExpr(startExpr, symtab);
				finalizeCastsInExpr(endExpr, symtab);
				finalizeCastsInExpr(body, symtab);
			case EWhile(cond, body, _):
				finalizeCastsInExpr(cond, symtab);
				finalizeCastsInExpr(body, symtab);
			case ESwitch(subj, cases, defB, _):
				finalizeCastsInExpr(subj, symtab);
				var ci = 0;
				while (ci < cases.length) {
					finalizeCastsInExprList(cases[ci].values, symtab);
					finalizeCastsInExpr(cases[ci].body, symtab);
					ci = ci + 1;
				}
				if (defB != null) {
					finalizeCastsInExpr(defB, symtab);
				}
			case ETry(body, catches):
				finalizeCastsInExpr(body, symtab);
				var ki = 0;
				while (ki < catches.length) {
					finalizeCastsInExpr(catches[ki].body, symtab);
					ki = ki + 1;
				}
			case EReturn(v):
				if (v != null) {
					finalizeCastsInExpr(v, symtab);
				}
			case EThrow(v):
				finalizeCastsInExpr(v, symtab);
			case EArrayDecl(elems):
				finalizeCastsInExprList(elems, symtab);
			case EObjectDecl(_, fields):
				var fi = 0;
				while (fi < fields.length) {
					finalizeCastsInExpr(fields[fi].expr, symtab);
					fi = fi + 1;
				}
			case EMeta(_, inner):
				finalizeCastsInExpr(inner, symtab);
			case EEnumIndex(inner):
				finalizeCastsInExpr(inner, symtab);
			case EEnumParameter(inner, _, _, _):
				finalizeCastsInExpr(inner, symtab);
		}
	}

	static function finalizeCastsInExprList(items:Array<IrExpr>, symtab:IrSymtab):Void {
		var i = 0;
		while (i < items.length) {
			finalizeCastsInExpr(items[i], symtab);
			i = i + 1;
		}
	}

	static function isArrayBoundaryCast(innerTy:IrType, targetTy:IrType, symtab:IrSymtab):Bool {
		var a = arrayKindTag(IrQueries.unwrapNull(innerTy, symtab));
		var b = arrayKindTag(IrQueries.unwrapNull(targetTy, symtab));
		return (a == 1 && b == 2) || (a == 2 && b == 1);
	}

	static function arrayKindTag(ty:IrType):Int {
		return switch (ty) {
			case TClass(name, _) if (name == "Array"): 1;
			case TAbstract(name, _, _) if (name == "std.ReadOnlyArray" || name == "ReadOnlyArray" || name == "haxe.ds.ReadOnlyArray"): 2;
			case TClass(name, _) if (name == "std.ReadOnlyArray" || name == "ReadOnlyArray" || name == "haxe.ds.ReadOnlyArray"): 2;
			case _: 0;
		};
	}

	// ---- Utility helpers ----

	static function copyStrings(items:Array<String>):Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < items.length) {
			out.push(items[i]);
			i = i + 1;
		}
		return out;
	}

	static function containsInt(items:Array<Int>, value:Int):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function containsStr(items:Array<String>, value:String):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function containsAnonRef(items:Array<Array<AnonField>>, target:Array<AnonField>):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == target) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
}

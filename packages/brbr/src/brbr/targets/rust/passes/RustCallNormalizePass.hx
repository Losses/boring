package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef ParamSig = {
	ty:TType<RustTyExt>,
	isOptional:Bool,
	?defaultExpr:Null<bir.IrAst.IrExpr>
}

/**
 * Normalizes call sites across a lowered Rust program against collected
 * function/method/constructor signatures:
 *   1. Pads omitted trailing optional/nullable arguments (`E0061`).
 *   2. Wraps non-Option arguments passed to `Option<T>` parameters in `Some(...)` (`E0308`).
 *   3. Converts `Vec<T>` / `vec![...]` arguments passed to `Arc<[T]>` parameters (`E0308`).
 */
class RustCallNormalizePass {
	public static var threadLocalStatics:Map<String, Bool> = new Map();
	static var staticLazyConsts:Map<String, {name:String, ty:TType<RustTyExt>}> = new Map();
	static var staticMutexConsts:Map<String, {name:String, ty:TType<RustTyExt>}> = new Map();
	static var structFields:Map<String, Map<String, TType<RustTyExt>>> = new Map();
	static var mutSelfMethods:Map<String, Bool> = new Map();
	static var currentStructName:Null<String> = null;
	static var localTypes:Map<String, TType<RustTyExt>> = new Map();
	static var narrowedLocals:Map<String, Bool> = new Map();

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var staticSigs = new Map<String, Array<ParamSig>>();
		var methodSigs = new Map<String, Array<ParamSig>>();
		threadLocalStatics = new Map();
		staticLazyConsts = new Map();
		staticMutexConsts = new Map();
		structFields = new Map();
		mutSelfMethods = new Map();
		for (f in prog.files) {
			for (d in f.decls) {
				collectDecl(d, staticSigs, methodSigs);
			}
		}
		var nonSendStructs = computeNonSendStructs();
		for (k in staticLazyConsts.keys()) {
			var e = staticLazyConsts.get(k);
			if (isTypeNonSend(e.ty, nonSendStructs)) {
				threadLocalStatics.set(e.name, true);
			}
		}
		for (k in staticMutexConsts.keys()) {
			var e = staticMutexConsts.get(k);
			if (isTypeNonSend(e.ty, nonSendStructs)) {
				threadLocalStatics.set(e.name, true);
			}
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (d in f.decls) {
				outDecls.push(rewriteDecl(d, staticSigs, methodSigs));
			}
			outFiles.push({
				moduleName: f.moduleName,
				outputPath: f.outputPath,
				isTest: f.isTest,
				headerComments: f.headerComments,
				imports: f.imports,
				requiredHelpers: f.requiredHelpers,
				decls: outDecls
			});
		}
		return {
			target: prog.target,
			files: outFiles,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	static function isMutSelfFunc(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		if (fn.params.length > 0 && fn.params[0].name == "self") {
			var p = fn.params[0];
			if (p.isMutable) return true;
			if (p.ty != null) return switch (p.ty) {
				case TTyExt(RTRef(true, _, _)): true;
				case _: false;
			};
		}
		return false;
	}

	static function sigOfParams(params:Array<TParam<RustTyExt>>):Array<ParamSig> {
		var out:Array<ParamSig> = [];
		for (p in params) {
			if (p.name == "self") continue;
			out.push({ty: p.ty, isOptional: p.isOptional, defaultExpr: p.defaultExpr});
		}
		return out;
	}

	static function collectDecl(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):Void {
		switch (d) {
			case DClass(sdecl):
				var fMap = new Map<String, TType<RustTyExt>>();
				for (f in sdecl.fields) {
					fMap.set(f.name, f.ty);
				}
				structFields.set(sdecl.name, fMap);
				if (sdecl.ctor != null) {
					staticSigs.set(sdecl.name + "::new", sigOfParams(sdecl.ctor.params));
				}
				for (m in sdecl.staticMethods) {
					staticSigs.set(sdecl.name + "::" + m.name, sigOfParams(m.params));
				}
				for (m in sdecl.methods) {
					methodSigs.set(sdecl.name + "." + m.name, sigOfParams(m.params));
					if (isMutSelfFunc(m)) mutSelfMethods.set(sdecl.name + "." + m.name, true);
				}
			case DEnum(edecl):
				for (v in edecl.variants) {
					if (v.fields.length > 0) {
						var vfMap = new Map<String, TType<RustTyExt>>();
						for (f in v.fields) {
							vfMap.set(f.name, f.ty);
						}
						structFields.set(edecl.name + "::" + v.name, vfMap);
					}
				}
			case DExt(RDAttr(_, inner)):
				collectDecl(inner, staticSigs, methodSigs);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					if (m.isStatic) {
						staticSigs.set(typeName + "::" + m.name, sigOfParams(m.params));
					} else {
						methodSigs.set(typeName + "." + m.name, sigOfParams(m.params));
						if (isMutSelfFunc(m)) mutSelfMethods.set(typeName + "." + m.name, true);
					}
				}
			case DExt(RDTraitImpl(traitName, typeName, _, methods)):
				for (m in methods) {
					var sig = sigOfParams(m.params);
					if (m.isStatic) {
						staticSigs.set(typeName + "::" + m.name, sig);
						if (!staticSigs.exists(traitName + "::" + m.name)) staticSigs.set(traitName + "::" + m.name, sig);
					} else {
						methodSigs.set(typeName + "." + m.name, sig);
						if (!methodSigs.exists(traitName + "." + m.name)) methodSigs.set(traitName + "." + m.name, sig);
						if (isMutSelfFunc(m)) {
							mutSelfMethods.set(typeName + "." + m.name, true);
							mutSelfMethods.set(traitName + "." + m.name, true);
						}
					}
				}
			case DInterface(idecl):
				for (m in idecl.methods) {
					var sig = sigOfParams(m.params);
					if (!methodSigs.exists(idecl.name + "." + m.name)) {
						methodSigs.set(idecl.name + "." + m.name, sig);
					}
					if (isMutSelfFunc(m)) mutSelfMethods.set(idecl.name + "." + m.name, true);
				}
			case DExt(RDStaticLazyLock(name, ty, _, mode, _)) if (mode == RSMImmutableLazy):
				staticLazyConsts.set(name.toUpperCase(), {name: name, ty: ty});
			case DExt(RDStaticLazyLock(name, ty, _, mode, _)) if (mode == RSMThreadSafeShared):
				staticMutexConsts.set(name.toUpperCase(), {name: name, ty: ty});
			case _:
		}
	}

	static function rewriteDecl(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (d) {
			case DClass(sdecl):
				var prevStruct = currentStructName;
				currentStructName = sdecl.name;
				var ctor = sdecl.ctor == null ? null : rewriteFunc(sdecl.ctor, staticSigs, methodSigs);
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.methods) methods.push(rewriteFunc(m, staticSigs, methodSigs));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.staticMethods) staticMethods.push(rewriteFunc(m, staticSigs, methodSigs));
				var fields = rewriteFields(sdecl.fields, staticSigs, methodSigs);
				var statics = rewriteFields(sdecl.statics, staticSigs, methodSigs);
				currentStructName = prevStruct;
				DClass({
					fullName: sdecl.fullName,
					name: sdecl.name,
					visibility: sdecl.visibility,
					isValueType: sdecl.isValueType,
					isDataClass: sdecl.isDataClass,
					isFinal: sdecl.isFinal,
					typeParams: sdecl.typeParams,
					superType: sdecl.superType,
					interfaces: sdecl.interfaces,
					ctor: ctor,
					fields: fields,
					methods: methods,
					statics: statics,
					staticMethods: staticMethods,
					span: sdecl.span
				});
			case DFunc(fn):
				DFunc(rewriteFunc(fn, staticSigs, methodSigs));
			case DConst(field):
				DConst(rewriteField(field, staticSigs, methodSigs));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var rh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) rh.push(rewriteFunc(h, staticSigs, methodSigs));
				var rsh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sh in staticHelpers) rsh.push(rewriteFunc(sh, staticSigs, methodSigs));
				var rc:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					rc.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rewriteStmts(tc.body, staticSigs, methodSigs),
						span: tc.span
					});
				}
				DTestSuite(name, rh, rsh, rc, span);
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner, staticSigs, methodSigs)));
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				var rm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) rm.push(rewriteFunc(m, staticSigs, methodSigs));
				DExt(RDImplBlock(typeName, typeParams, rm, rewriteFields(consts, staticSigs, methodSigs)));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				var rm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) rm.push(rewriteFunc(m, staticSigs, methodSigs));
				DExt(RDTraitImpl(traitName, typeName, typeParams, rm));
			case DExt(RDConstDecl(name, ty, value, vis)):
				var rv = rewriteExpr(value, staticSigs, methodSigs);
				if (ty != null) rv = coerceValueToTarget(rv, ty);
				DExt(RDConstDecl(name, ty, rv, vis));
			case DExt(RDStaticLazyLock(name, ty, init, mode, htt)):
				var ri = rewriteExpr(init, staticSigs, methodSigs);
				if (ty != null) ri = coerceValueToTarget(ri, ty);
				var effMode = threadLocalStatics.exists(name) ? RSMThreadAffine : mode;
				DExt(RDStaticLazyLock(name, ty, ri, effMode, htt));
			case _:
				d;
		};
	}

	static function computeNonSendStructs():Map<String, Bool> {
		var nonSend = new Map<String, Bool>();
		var changed = true;
		var guard = 0;
		while (changed && guard < 16) {
			changed = false;
			guard++;
			for (structName in structFields.keys()) {
				if (nonSend.exists(structName)) continue;
				var fMap = structFields.get(structName);
				for (fname in fMap.keys()) {
					if (isTypeNonSend(fMap.get(fname), nonSend)) {
						nonSend.set(structName, true);
						changed = true;
						break;
					}
				}
			}
		}
		return nonSend;
	}

	static function isTypeNonSend(ty:Null<TType<RustTyExt>>, nonSendStructs:Map<String, Bool>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRcRefCell(_)): true;
			case TTyExt(RTRef(_, _, inner)) | TTyExt(RTBox(inner)) | TTyExt(RTSlice(_, inner)) | TTyExt(RTArcMutex(inner)):
				isTypeNonSend(inner, nonSendStructs);
			case TTyExt(RTNamedWithLifetime(name, _, args)):
				if (nonSendStructs.exists(name) || name.indexOf("SortedMapTable") >= 0 || name.indexOf("SortedSetTable") >= 0 || name.indexOf("dyn ") >= 0) return true;
				for (a in args) if (isTypeNonSend(a, nonSendStructs)) return true;
				false;
			case TTyNullable(inner) | TTyArray(inner, _):
				isTypeNonSend(inner, nonSendStructs);
			case TTyResult(ok, err):
				isTypeNonSend(ok, nonSendStructs) || isTypeNonSend(err, nonSendStructs);
			case TTyTuple(elems):
				for (el in elems) if (isTypeNonSend(el, nonSendStructs)) return true;
				false;
			case TTyFn(_, _):
				true;
			case TTyNamed(_, name, args):
				if (nonSendStructs.exists(name) || name.indexOf("SortedMapTable") >= 0 || name.indexOf("SortedSetTable") >= 0 || name.indexOf("dyn ") >= 0 || name.indexOf("Rc<") >= 0 || name.indexOf("RefCell<") >= 0) return true;
				for (a in args) if (isTypeNonSend(a, nonSendStructs)) return true;
				false;
			case _:
				false;
		};
	}

	static function rewriteFields(
		fields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):Array<TField<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in fields) out.push(rewriteField(f, staticSigs, methodSigs));
		return out;
	}

	static function rewriteField(
		f:TField<RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):TField<RustStmtExt, RustExprExt, RustTyExt> {
		var rInit = f.init == null ? null : rewriteExpr(f.init, staticSigs, methodSigs);
		if (rInit != null && f.ty != null) {
			rInit = coerceValueToTarget(rInit, f.ty);
		}
		return {
			name: f.name,
			ty: f.ty,
			visibility: f.visibility,
			mutability: f.mutability,
			isStatic: f.isStatic,
			init: rInit,
			span: f.span
		};
	}

	static var currentRetTy:Null<TType<RustTyExt>> = null;

	static function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		var prevRet = currentRetTy;
		var prevLocals = localTypes;
		var prevNarrowed = narrowedLocals;
		currentRetTy = fn.retType;
		localTypes = new Map();
		narrowedLocals = new Map();
		for (p in fn.params) {
			if (p.ty != null) localTypes.set(p.name, p.ty);
		}
		var newBody = rewriteStmts(fn.body, staticSigs, methodSigs);
		currentRetTy = prevRet;
		localTypes = prevLocals;
		narrowedLocals = prevNarrowed;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: newBody,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function extractOptionGuardIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, methodName:String):Null<String> {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, m), []) if (m == methodName):
				switch (unwrapCloneRef(recv).kind) {
					case EIdent(n): n;
					case _: null;
				}
			case EBinary(TBNotEq, l, r) if (methodName == "is_some"):
				var rNull = switch (r.kind) { case ELit(TLNull) | EIdent("None"): true; case _: false; };
				var lNull = switch (l.kind) { case ELit(TLNull) | EIdent("None"): true; case _: false; };
				if (rNull) switch (unwrapCloneRef(l).kind) { case EIdent(n): n; case _: null; }
				else if (lNull) switch (unwrapCloneRef(r).kind) { case EIdent(n): n; case _: null; }
				else null;
			case EBinary(TBEq, l, r) if (methodName == "is_none"):
				var rNull = switch (r.kind) { case ELit(TLNull) | EIdent("None"): true; case _: false; };
				var lNull = switch (l.kind) { case ELit(TLNull) | EIdent("None"): true; case _: false; };
				if (rNull) switch (unwrapCloneRef(l).kind) { case EIdent(n): n; case _: null; }
				else if (lNull) switch (unwrapCloneRef(r).kind) { case EIdent(n): n; case _: null; }
				else null;
			case _: null;
		};
	}

	static function collectOrDisjuncts(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		switch (e.kind) {
			case EBinary(TBBoolOr, l, r):
				collectOrDisjuncts(l, out);
				collectOrDisjuncts(r, out);
			case _:
				out.push(e);
		}
	}

	static function collectIsNoneOrChain(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Bool {
		return switch (e.kind) {
			case EBinary(TBBoolOr, l, r):
				collectIsNoneOrChain(l, out) && collectIsNoneOrChain(r, out);
			case _:
				var n = extractOptionGuardIdent(e, "is_none");
				if (n != null) {
					out.push(n);
					true;
				} else {
					false;
				}
		};
	}

	static function collectAndConjuncts(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		switch (e.kind) {
			case EBinary(TBBoolAnd, l, r):
				collectAndConjuncts(l, out);
				collectAndConjuncts(r, out);
			case _:
				out.push(e);
		}
	}

	static function markNarrowed(n:String):Void {
		narrowedLocals.set(n, true);
		if (localTypes.exists(n)) {
			switch (localTypes.get(n)) {
				case TTyNullable(inner): localTypes.set(n, inner);
				case TTyExt(RTRef(_, _, TTyNullable(inner))): localTypes.set(n, inner);
				case _:
			}
		}
	}

	static function copyMapBool(m:Map<String, Bool>):Map<String, Bool> {
		var out = new Map<String, Bool>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	static function copyMapTy(m:Map<String, TType<RustTyExt>>):Map<String, TType<RustTyExt>> {
		var out = new Map<String, TType<RustTyExt>>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	static function extractPatternBindings(p:TPattern<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Void {
		switch (p) {
			case PBind(n, _): out.push(n);
			case PEnum(_, _, args): for (a in args) extractPatternBindings(a, out);
			case PRecord(fields): for (f in fields) extractPatternBindings(f.pattern, out);
			case POr(patterns): for (pt in patterns) extractPatternBindings(pt, out);
			case _:
		}
	}

	static function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			// Handle `if a.is_none() || b.is_none() { return/continue/break/throw; }`
			switch (s) {
				case SIf(c, tb, eb, sp) if (eb == null && tb.length > 0 && switch (tb[tb.length - 1]) {
					case SReturn(_, _) | SContinue(_) | SBreak(_) | SThrow(_, _): true;
					case _: false;
				}):
					var noneNames:Array<String> = [];
					if (collectIsNoneOrChain(c, noneNames) && noneNames.length > 0) {
						var rTb = rewriteStmts(tb, staticSigs, methodSigs);
						for (gn in noneNames) {
							var initExpr = CoreAst.mkExpr(EIdent(gn), null, sp);
							out.push(SExt(RSLetElse(PEnum("Option", "Some", [PBind(gn, false)]), initExpr, rTb)));
							markNarrowed(gn);
						}
						continue;
					}
					var orParts:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
					collectOrDisjuncts(c, orParts);
					if (orParts.length > 1) {
						var hasNoneGuard = false;
						for (op in orParts) {
							if (extractOptionGuardIdent(op, "is_none") != null) { hasNoneGuard = true; break; }
						}
						if (hasNoneGuard) {
							var rTb = rewriteStmts(tb, staticSigs, methodSigs);
							for (op in orParts) {
								var gn = extractOptionGuardIdent(op, "is_none");
								if (gn != null) {
									var initExpr = CoreAst.mkExpr(EIdent(gn), null, sp);
									out.push(SExt(RSLetElse(PEnum("Option", "Some", [PBind(gn, false)]), initExpr, rTb)));
									markNarrowed(gn);
								} else {
									out.push(rewriteStmt(SIf(op, tb, null, sp), staticSigs, methodSigs));
								}
							}
							continue;
						}
					}
				case _:
			}
			var rs = rewriteStmt(s, staticSigs, methodSigs);
			switch (rs) {
				case SExt(RSLetElse(PEnum("Option", "Some", [PBind(gn, _)]), _, _)):
					markNarrowed(gn);
				case _:
			}
			out.push(rs);
		}
		return out;
	}

	static function rewriteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				var rInit = init == null ? null : rewriteExpr(init, staticSigs, methodSigs);
				var effTy = ty;
				var isInitNull = rInit != null && exprReturnsNone(rInit);
				if (isInitNull && effTy != null) {
					switch (effTy) {
						case TTyNullable(_):
						case _: effTy = TTyNullable(effTy);
					}
				}
				if (rInit != null && effTy != null) {
					switch (effTy) {
						case TTyFloat(_, _) | TTyArray(_, _) | TTyScalar(TSString):
							rInit = coerceValueToTarget(rInit, effTy);
						case TTyNullable(optInner):
							var isCharCodeAt = switch (rInit.kind) {
								case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _)): true;
								case _: false;
							};
							var initRoot = extractRootIdent(rInit);
							var isNarrowedInit = (m == TMLet || m == TMConst) && initRoot != null && (narrowedLocals.exists(initRoot) || StringTools.startsWith(initRoot, "__opt_"));
							if (isCharCodeAt && m != TMVar) {
								effTy = optInner;
							} else if (isNarrowedInit) {
								effTy = optInner;
								markNarrowed(n);
							} else if (!isAlreadyOptionExpr(rInit)) {
								switch (rInit.kind) {
									case ECond(_, _, _) | EExt(REIfExpr(_, _, _)) | EExt(REMatchArm(_, _)):
										rInit = coerceValueToTarget(rInit, effTy);
									case _:
										var unwrapped = switch (rInit.kind) {
											case EExt(RERef(_, inner)): inner;
											case _: rInit;
										};
										var coerced = coerceValueToTarget(unwrapped, optInner);
										rInit = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), effTy, rInit.span);
								}
							}
						case _:
							var initEffTy = effectiveTypeOfExpr(rInit);
							if (initEffTy != null && !isNarrowedIdent(rInit)) {
								switch (unwrapRefType(initEffTy).inner) {
									case TTyNullable(optIn):
										rInit = unwrapOptionExpr(rInit, optIn, rInit.span);
									case _:
								}
							}
					}
				}
				if (effTy != null) localTypes.set(n, effTy);
				SLocal(n, effTy, m, rInit, sp);
			case SAssign(t, op, v, sp):
				var rt = rewriteExpr(t, staticSigs, methodSigs);
				var rv = rewriteExpr(v, staticSigs, methodSigs);
				var targetTy:Null<TType<RustTyExt>> = switch (rt.kind) {
					case EIdent(n) if (localTypes.exists(n)): localTypes.get(n);
					case EField(_, _): effectiveTypeOfExpr(rt);
					case _: null;
				};
				if (targetTy != null) {
					switch (targetTy) {
						case TTyFloat(_, _) | TTyArray(_, _) | TTyScalar(TSString):
							rv = coerceValueToTarget(rv, targetTy);
						case TTyNullable(optInner):
							if (!isAlreadyOptionExpr(rv)) {
								switch (rv.kind) {
									case ECond(_, _, _) | EExt(REIfExpr(_, _, _)) | EExt(REMatchArm(_, _)):
										rv = coerceValueToTarget(rv, targetTy);
									case _:
										var unwrapped = switch (rv.kind) {
											case EExt(RERef(_, inner)): inner;
											case _: rv;
										};
										var coerced = coerceValueToTarget(unwrapped, optInner);
										rv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), targetTy, rv.span);
								}
							}
						case _:
					}
				}
				SAssign(rt, op, rv, sp);
			case SExpr(e, sp):
				SExpr(rewriteExpr(e, staticSigs, methodSigs), sp);
			case SIf(c, tb, eb, sp):
				var rCond = rewriteExpr(c, staticSigs, methodSigs);
				if (eb == null) {
					switch (rCond.kind) {
						case EExt(REMatchArm(subj, arms)) if (arms.length == 2):
							var someBind:Null<String> = null;
							var guardExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
							switch ([arms[0].pat, arms[1].pat, arms[1].value.kind]) {
								case [PEnum("Option", "Some", [PBind(bn, _)]), PWildcard, ELit(TLBool(false))]:
									someBind = bn;
									guardExpr = arms[0].value;
								case _:
							}
							var subjIdent:Null<String> = switch (unwrapCloneRef(subj).kind) {
								case EIdent(sn): sn;
								case _: null;
							};
							if (someBind != null && guardExpr != null && subjIdent != null) {
								var assignsSubj = stmtsAssignToIdent(tb, subjIdent);
								var matchSubj = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(subjIdent), null, sp))), null, sp);
								var useBind = assignsSubj ? ("__opt_" + someBind) : someBind;
								var adjGuard = assignsSubj ? substReadIdentInExpr(guardExpr, someBind, useBind) : guardExpr;
								var adjTb = assignsSubj ? substReadIdentInStmts(tb, someBind, useBind) : tb;
								var prevN = narrowedLocals;
								var prevL = localTypes;
								narrowedLocals = copyMapBool(narrowedLocals);
								localTypes = copyMapTy(localTypes);
								markNarrowed(useBind);
								if (localTypes.exists(subjIdent) && useBind != subjIdent) {
									var baseTy = localTypes.get(subjIdent);
									switch (baseTy) {
										case TTyNullable(inner): localTypes.set(useBind, inner);
										case TTyExt(RTRef(_, _, TTyNullable(inner))): localTypes.set(useBind, inner);
										case _: localTypes.set(useBind, baseTy);
									}
								}
								var innerIf = rewriteStmt(SIf(adjGuard, adjTb, null, sp), staticSigs, methodSigs);
								narrowedLocals = prevN;
								localTypes = prevL;
								return SSwitch(
									matchSubj,
									[{pattern: PEnum("Option", "Some", [PBind(useBind, false)]), guard: null, body: [innerIf]}],
									null,
									sp
								);
							}
						case ECall(TCTMethod(recv, "is_some"), []):
							var cur = recv;
							while (true) {
								switch (cur.kind) {
									case EExt(REClone(inner)) | EExt(RERef(_, inner)): cur = inner;
									case _: break;
								}
							}
							switch (cur.kind) {
								case EField(obj, fieldName):
									var objName = extractRootIdent(obj);
									if (objName != null) {
										var useBind = "__opt_" + fieldName;
										var adjTb = substFieldInStmts(tb, objName, fieldName, useBind);
										var prevN = narrowedLocals;
										var prevL = localTypes;
										narrowedLocals = copyMapBool(narrowedLocals);
										localTypes = copyMapTy(localTypes);
										narrowedLocals.set(useBind, true);
										var rAdjTb = rewriteStmts(adjTb, staticSigs, methodSigs);
										narrowedLocals = prevN;
										localTypes = prevL;
										var fieldClone = CoreAst.mkExpr(EExt(REClone(cur)), null, sp);
										return SSwitch(
											fieldClone,
											[{pattern: PEnum("Option", "Some", [PBind(useBind, false)]), guard: null, body: rAdjTb}],
											null,
											sp
										);
									}
								case EIdent(identName):
									var assignsSubj = stmtsAssignToIdent(tb, identName);
									var matchSubj = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(identName), null, sp))), null, sp);
									var useBind = assignsSubj ? ("__opt_" + identName) : identName;
									var adjTb = assignsSubj ? substReadIdentInStmts(tb, identName, useBind) : tb;
									var prevN = narrowedLocals;
									var prevL = localTypes;
									narrowedLocals = copyMapBool(narrowedLocals);
									localTypes = copyMapTy(localTypes);
									markNarrowed(useBind);
									var rAdjTb = rewriteStmts(adjTb, staticSigs, methodSigs);
									narrowedLocals = prevN;
									localTypes = prevL;
									return SSwitch(
										matchSubj,
										[{pattern: PEnum("Option", "Some", [PBind(useBind, false)]), guard: null, body: rAdjTb}],
										null,
										sp
									);
								case _:
							}
						case _:
					}
				}
				var someGuardName = extractOptionGuardIdent(rCond, "is_some");
				var noneGuardName = extractOptionGuardIdent(rCond, "is_none");
				var rTb:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>;
				if (someGuardName != null) {
					var prevN = narrowedLocals;
					var prevL = localTypes;
					narrowedLocals = copyMapBool(narrowedLocals);
					localTypes = copyMapTy(localTypes);
					markNarrowed(someGuardName);
					rTb = rewriteStmts(tb, staticSigs, methodSigs);
					narrowedLocals = prevN;
					localTypes = prevL;
				} else {
					rTb = rewriteStmts(tb, staticSigs, methodSigs);
				}
				var rEb:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
				if (eb != null) {
					if (noneGuardName != null) {
						var prevN = narrowedLocals;
						var prevL = localTypes;
						narrowedLocals = copyMapBool(narrowedLocals);
						localTypes = copyMapTy(localTypes);
						markNarrowed(noneGuardName);
						rEb = rewriteStmts(eb, staticSigs, methodSigs);
						narrowedLocals = prevN;
						localTypes = prevL;
					} else {
						rEb = rewriteStmts(eb, staticSigs, methodSigs);
					}
				}
				var isNoneGuard = rEb == null && rTb.length > 0 && switch (rTb[rTb.length - 1]) {
					case SReturn(_, _) | SContinue(_) | SBreak(_) | SThrow(_, _): true;
					case _: false;
				};
				if (isNoneGuard) {
					var guardName:Null<String> = switch (rCond.kind) {
						case ECall(TCTMethod(recv, "is_none"), []):
							var cur = recv;
							while (true) {
								switch (cur.kind) {
									case EExt(REClone(inner)) | EExt(RERef(_, inner)): cur = inner;
									case _: break;
								}
							}
							switch (cur.kind) {
								case EIdent(n): n;
								case _: null;
							}
						case _: null;
					};
					if (guardName != null) {
						var initExpr = CoreAst.mkExpr(EIdent(guardName), null, sp);
						return SExt(RSLetElse(PEnum("Option", "Some", [PBind(guardName, false)]), initExpr, rTb));
					}
				}
				var condEff = effectiveTypeOfExpr(rCond);
				if (condEff != null && !isNarrowedIdent(rCond)) {
					switch (unwrapRefType(condEff).inner) {
						case TTyNullable(TTyScalar(TSBool)):
							rCond = CoreAst.mkExpr(EExt(REMatchArm(rCond, [
								{pat: PEnum("Option", "Some", [PBind("__opt_b", false)]), guard: null, value: CoreAst.mkExpr(EIdent("__opt_b"), TTyScalar(TSBool), sp)},
								{pat: PWildcard, guard: null, value: CoreAst.mkExpr(ELit(TLBool(false)), TTyScalar(TSBool), sp)}
							])), TTyScalar(TSBool), sp);
						case _:
					}
				}
				SIf(rCond, rTb, rEb, sp);
			case SWhile(c, b, sp):
				SWhile(rewriteExpr(c, staticSigs, methodSigs), rewriteStmts(b, staticSigs, methodSigs), sp);
			case SForIter(itN, it, b, sp):
				SForIter(itN, rewriteExpr(it, staticSigs, methodSigs), rewriteStmts(b, staticSigs, methodSigs), sp);
			case SForRange(itN, st, en, inc, b, sp):
				SForRange(itN, rewriteExpr(st, staticSigs, methodSigs), rewriteExpr(en, staticSigs, methodSigs), inc, rewriteStmts(b, staticSigs, methodSigs), sp);
			case SReturn(v, sp):
				var rv = v == null ? null : rewriteExpr(v, staticSigs, methodSigs);
				if (rv != null && currentRetTy != null) {
					if (!unwrapRefType(currentRetTy).isRef && localTypes.exists("self") && unwrapRefType(localTypes.get("self")).isRef) {
						rv = cloneSelfInReturnExpr(rv, currentRetTy);
					}
					switch (currentRetTy) {
						case TTyFloat(_, _) | TTyArray(_, _):
							rv = coerceValueToTarget(rv, currentRetTy);
						case TTyExt(RTRcRefCell(_)):
							var rvEffRc = effectiveTypeOfExpr(rv);
							if (rvEffRc != null && !isNarrowedIdent(rv)) {
								switch (unwrapRefType(rvEffRc).inner) {
									case TTyNullable(optIn):
										rv = unwrapOptionExpr(rv, optIn, rv.span);
									case _:
								}
							}
							rv = coerceValueToTarget(rv, currentRetTy);
						case TTyNullable(optInner):
							if (!isAlreadyOptionExpr(rv)) {
								switch (rv.kind) {
									case ECond(_, _, _) | EExt(REIfExpr(_, _, _)) | EExt(REMatchArm(_, _)):
										rv = coerceValueToTarget(rv, currentRetTy);
									case _:
										var unwrapped = switch (rv.kind) {
											case EExt(RERef(_, inner)): inner;
											case _: rv;
										};
										var coerced = coerceValueToTarget(unwrapped, optInner);
										rv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), currentRetTy, rv.span);
								}
							}
						case TTyResult(okTy, _):
							switch (okTy) {
								case TTyNullable(_):
									switch (rv.kind) {
										case ECall(TCTFreeFunc("Ok", ta), [okArg]):
											var cOk = coerceValueToTarget(okArg, okTy);
											if (cOk != okArg) rv = CoreAst.mkExpr(ECall(TCTFreeFunc("Ok", ta), [cOk]), currentRetTy, rv.span);
										case ECall(TCTStaticMethod("Result", "Ok"), [okArg]):
											var cOk = coerceValueToTarget(okArg, okTy);
											if (cOk != okArg) rv = CoreAst.mkExpr(ECall(TCTStaticMethod("Result", "Ok"), [cOk]), currentRetTy, rv.span);
										case _:
									}
								case _:
							}
						case _:
							var rvEffTy = effectiveTypeOfExpr(rv);
							if (rvEffTy != null && !isNarrowedIdent(rv)) {
								switch (unwrapRefType(rvEffTy).inner) {
									case TTyNullable(optIn):
										rv = unwrapOptionExpr(rv, optIn, rv.span);
									case _:
								}
							}
					}
				}
				SReturn(rv, sp);
			case SBlock(b, sp):
				SBlock(rewriteStmts(b, staticSigs, methodSigs), sp);
			case SThrow(v, sp):
				SThrow(rewriteExpr(v, staticSigs, methodSigs), sp);
			case SSwitch(subj, cases, def, sp):
				var rc:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (cs in cases) {
					var prevN = narrowedLocals;
					var prevL = localTypes;
					var bindNames:Array<String> = [];
					switch (cs.pattern) {
						case PEnum(_, "Ok" | "Some", args):
							for (a in args) extractPatternBindings(a, bindNames);
						case _:
					}
					if (bindNames.length > 0) {
						narrowedLocals = copyMapBool(narrowedLocals);
						localTypes = copyMapTy(localTypes);
						for (bn in bindNames) narrowedLocals.set(bn, true);
					}
					rc.push({
						pattern: cs.pattern,
						guard: cs.guard == null ? null : rewriteExpr(cs.guard, staticSigs, methodSigs),
						body: rewriteStmts(cs.body, staticSigs, methodSigs)
					});
					narrowedLocals = prevN;
					localTypes = prevL;
				}
				SSwitch(rewriteExpr(subj, staticSigs, methodSigs), rc, def == null ? null : rewriteStmts(def, staticSigs, methodSigs), sp);
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(p, v, eb): RSLetElse(p, rewriteExpr(v, staticSigs, methodSigs), rewriteStmts(eb, staticSigs, methodSigs));
					case RSMatchArmBlock(p, g, b):
						var prevN = narrowedLocals;
						var prevL = localTypes;
						var bindNames:Array<String> = [];
						switch (p) {
							case PEnum(_, "Ok" | "Some", pArgs):
								for (pa in pArgs) extractPatternBindings(pa, bindNames);
							case _:
						}
						if (bindNames.length > 0) {
							narrowedLocals = copyMapBool(narrowedLocals);
							localTypes = copyMapTy(localTypes);
							for (bn in bindNames) narrowedLocals.set(bn, true);
						}
						var rg = g == null ? null : rewriteExpr(g, staticSigs, methodSigs);
						var rb = rewriteStmts(b, staticSigs, methodSigs);
						narrowedLocals = prevN;
						localTypes = prevL;
						RSMatchArmBlock(p, rg, rb);
					case RSMutAssign(t, v):
						var rt = rewriteExpr(t, staticSigs, methodSigs);
						var rv = rewriteExpr(v, staticSigs, methodSigs);
						switch (rt.kind) {
							case EIdent(n) if (localTypes.exists(n)):
								var lty = localTypes.get(n);
								switch (lty) {
									case TTyFloat(_, _):
										rv = coerceValueToTarget(rv, lty);
									case TTyNullable(optInner):
										if (!isAlreadyOptionExpr(rv)) {
											var unwrapped = switch (rv.kind) {
												case EExt(RERef(_, inner)): inner;
												case _: rv;
											};
											var coerced = coerceValueToTarget(unwrapped, optInner);
											rv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), lty, rv.span);
										}
									case _:
								}
							case _:
						}
						RSMutAssign(rt, rv);
					case RSLoop(b): RSLoop(rewriteStmts(b, staticSigs, methodSigs));
					case RSExprTail(e): RSExprTail(rewriteExpr(e, staticSigs, methodSigs));
					case RSThrowPanic(v): RSThrowPanic(rewriteExpr(v, staticSigs, methodSigs));
					case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(rewriteStmts(tb, staticSigs, methodSigs), en, ct, rewriteStmts(cb, staticSigs, methodSigs));
					case RSTryCatchMultiPanic(tb, cs):
						var rcs:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
						for (c in cs) rcs.push({errName: c.errName, catchType: c.catchType, body: rewriteStmts(c.body, staticSigs, methodSigs)});
						RSTryCatchMultiPanic(rewriteStmts(tb, staticSigs, methodSigs), rcs);
				});
			case _: s;
		};
	}

	static function unwrapRefType(ty:TType<RustTyExt>):{isRef:Bool, isMut:Bool, inner:TType<RustTyExt>} {
		return switch (ty) {
			case TTyExt(RTRef(isMut, _, inner)): {isRef: true, isMut: isMut, inner: inner};
			case _: {isRef: false, isMut: false, inner: ty};
		};
	}

	static function lowerDefaultExpr(
		def:Null<bir.IrAst.IrExpr>,
		ty:TType<RustTyExt>,
		sp:bir.IrAst.IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (def == null) return null;
		var u = unwrapRefType(ty);
		var isOpt = switch (u.inner) {
			case TTyNullable(_): true;
			case _: false;
		};
		var innerTy = switch (u.inner) {
			case TTyNullable(t): t;
			case _: u.inner;
		};
		var base:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (def.kind) {
			case EConst(ICNull):
				isOpt ? CoreAst.mkExpr(EIdent("None"), u.inner, sp) : null;
			case EConst(ICBool(b)):
				CoreAst.mkExpr(ELit(TLBool(b)), innerTy, sp);
			case EConst(ICInt(v)):
				switch (innerTy) {
					case TTyFloat(32, _):
						CoreAst.mkExpr(ELit(TLFloat(Std.string(v) + ".0", 32)), innerTy, sp);
					case TTyFloat(64, _):
						CoreAst.mkExpr(ELit(TLFloat(Std.string(v) + ".0", 64)), innerTy, sp);
					case TTyScalar(TSInt64):
						CoreAst.mkExpr(ELit(TLInt(Std.string(v), 64, true)), innerTy, sp);
					case _:
						CoreAst.mkExpr(ELit(TLInt(Std.string(v), 32, true)), innerTy, sp);
				}
			case EConst(ICFloat(s)):
				var bits = switch (innerTy) {
					case TTyFloat(32, _): 32;
					case _: 64;
				};
				CoreAst.mkExpr(ELit(TLFloat(s, bits)), innerTy, sp);
			case EConst(ICString(s)):
				var lit = CoreAst.mkExpr(ELit(TLString(s)), TTyScalar(TSString), sp);
				CoreAst.mkExpr(ECall(TCTMethod(lit, "to_string"), []), innerTy, sp);
			case EField(target, member, true):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var dot = fullName.lastIndexOf(".");
						var shortName = dot >= 0 ? fullName.substr(dot + 1) : fullName;
						CoreAst.mkExpr(EQualifiedIdent(shortName, member), innerTy, sp);
					case _:
						null;
				}
			case _:
				null;
		};
		if (base == null) return null;
		var isNone = switch (base.kind) {
			case EIdent("None"): true;
			case _: false;
		};
		var wrapped = (isOpt && !isNone) ? CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [base]), u.inner, sp) : base;
		return u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, wrapped)), ty, sp) : wrapped;
	}

	static function defaultExprForOptional(ty:TType<RustTyExt>, sp:bir.IrAst.IrSpan):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var u = unwrapRefType(ty);
		var base:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (u.inner) {
			case TTyNullable(_):
				CoreAst.mkExpr(EIdent("None"), u.inner, sp);
			case TTyScalar(TSBool):
				CoreAst.mkExpr(ELit(TLBool(false)), u.inner, sp);
			case TTyScalar(TSInt32):
				CoreAst.mkExpr(ELit(TLInt("0", 32, true)), u.inner, sp);
			case TTyScalar(TSInt64):
				CoreAst.mkExpr(ELit(TLInt("0", 64, true)), u.inner, sp);
			case TTyFloat(32, _):
				CoreAst.mkExpr(ELit(TLFloat("0.0", 32)), u.inner, sp);
			case TTyFloat(64, _):
				CoreAst.mkExpr(ELit(TLFloat("0.0", 64)), u.inner, sp);
			case TTyScalar(TSString):
				CoreAst.mkExpr(EExt(REPathCall(["String", "new"], [])), u.inner, sp);
			case TTyArray(_, false):
				CoreAst.mkExpr(EArrayLit([]), u.inner, sp);
			case TTyArray(_, true):
				var emptyVec = CoreAst.mkExpr(EArrayLit([]), TTyArray(CoreAst.unitType(), false), sp);
				CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [emptyVec])), u.inner, sp);
			case _:
				null;
		};
		if (base == null) return null;
		return u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, base)), ty, sp) : base;
	}

	static function isNarrowedIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(n): narrowedLocals.exists(n) || StringTools.startsWith(n, "__opt_");
			case EExt(REClone(inner)) | EExt(RERef(_, inner)): isNarrowedIdent(inner);
			case _: false;
		};
	}

	static function effectiveTypeOfExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TType<RustTyExt>> {
		return switch (e.kind) {
			case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _)):
				TTyScalar(TSInt32);
			case EExt(REClone(inner)) | EExt(RERef(_, inner)):
				effectiveTypeOfExpr(inner);
			case EIdent(name) if (narrowedLocals.exists(name)):
				if (e.ty != null) {
					switch (unwrapRefType(e.ty).inner) {
						case TTyNullable(inner): inner;
						case t: t;
					}
				} else if (localTypes.exists(name)) {
					localTypes.get(name);
				} else {
					null;
				}
			case EIdent(name) if (localTypes.exists(name)):
				localTypes.get(name);
			case EField(obj, fn):
				var objTy = effectiveTypeOfExpr(obj);
				if (objTy != null) {
					var clsName = switch (unwrapRefType(objTy).inner) {
						case TTyNamed(_, tn, _): tn;
						case _: null;
					};
					if (clsName != null && structFields.exists(clsName)) {
						var fm = structFields.get(clsName);
						if (fm.exists(fn)) return fm.get(fn);
					}
				}
				e.ty;
			case _:
				e.ty;
		};
	}

	static function unwrapOptionExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		innerTy:TType<RustTyExt>,
		sp:bir.IrAst.IrSpan
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var clonedSubj = switch (expr.kind) {
			case EExt(REClone(_)): expr;
			case _: CoreAst.mkExpr(EExt(REClone(expr)), TTyNullable(innerTy), sp);
		};
		var panicExpr = CoreAst.mkExpr(
			EExt(REPathCall(["panic!"], [CoreAst.mkExpr(ELit(TLString("unexpected None")), TTyScalar(TSString), sp)])),
			innerTy,
			sp
		);
		return CoreAst.mkExpr(EExt(REMatchArm(clonedSubj, [
			{pat: PEnum("Option", "Some", [PBind("__opt_val", false)]), guard: null, value: CoreAst.mkExpr(EIdent("__opt_val"), innerTy, sp)},
			{pat: PWildcard, guard: null, value: panicExpr}
		])), innerTy, sp);
	}

	static function isAlreadyOptionExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		switch (e.kind) {
			case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _)):
				return false;
			case EIdent(n) if (narrowedLocals.exists(n) || StringTools.startsWith(n, "__opt_")):
				return false;
			case EIdent(n) if (localTypes.exists(n)):
				return switch (unwrapRefType(localTypes.get(n)).inner) {
					case TTyNullable(_): true;
					case _: false;
				};
			case EExt(RERef(_, inner)) | EExt(REClone(inner)):
				return isAlreadyOptionExpr(inner);
			case EIdent("None") | ELit(TLNull):
				return true;
			case ECall(TCTFreeFunc("Some", _), _):
				return true;
			case ECall(TCTStaticMethod("Option", _), _):
				return true;
			case ELit(TLBool(_) | TLInt(_, _, _) | TLFloat(_, _) | TLString(_) | TLChar(_)):
				return false;
			case EExt(REStructLit(_, _) | REVecMacro(_) | RESliceLit(_)):
				return false;
			case EArrayLit(_) | ETupleLit(_) | EBinary(_, _, _) | EUnary(_, _):
				return false;
			case EQualifiedIdent(qual, _):
				return qual == "Option";
			case ECall(TCTMethod(_, "to_string"), []):
				return false;
			case ECond(_, t, f) | EExt(REIfExpr(_, t, f)):
				return f != null && isAlreadyOptionExpr(t) && isAlreadyOptionExpr(f);
			case EBlockExpr(stmts, tail):
				if (tail != null) return isAlreadyOptionExpr(tail);
				if (stmts.length > 0) return switch (stmts[stmts.length - 1]) {
					case SExpr(lastE, _): isAlreadyOptionExpr(lastE);
					case _: false;
				};
				return false;
			case EExt(REMatchArm(_, arms)):
				if (arms.length == 0) return false;
				var sawValue = false;
				for (arm in arms) {
					if (isDivergingExpr(arm.value)) continue;
					sawValue = true;
					if (!isAlreadyOptionExpr(arm.value)) return false;
				}
				return sawValue;
			case EExt(REStructEnumMatch(_, arms)):
				if (arms.length == 0) return false;
				var sawValue = false;
				for (arm in arms) {
					if (isDivergingExpr(arm.value)) continue;
					sawValue = true;
					if (!isAlreadyOptionExpr(arm.value)) return false;
				}
				return sawValue;
			case _:
		}
		if (e.ty != null) {
			switch (e.ty) {
				case TTyNullable(_): return true;
				case _:
			}
		}
		return false;
	}

	static function isDivergingExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ECall(TCTFreeFunc("panic!", _), _) | EExt(REPathCall(["panic!"], _)): true;
			case EBlockExpr(stmts, tail):
				if (tail != null) return isDivergingExpr(tail);
				if (stmts.length > 0) return switch (stmts[stmts.length - 1]) {
					case SReturn(_, _) | SBreak(_) | SContinue(_) | SThrow(_, _): true;
					case SExpr(lastE, _): isDivergingExpr(lastE);
					case _: false;
				};
				false;
			case _: false;
		};
	}

	static function inferFloatType(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TType<RustTyExt>> {
		if (e.ty != null) {
			switch (e.ty) {
				case TTyFloat(_, _): return e.ty;
				case _:
			}
		}
		return switch (e.kind) {
			case EIdent(n) if (localTypes.exists(n)):
				switch (localTypes.get(n)) {
					case TTyFloat(_, _): localTypes.get(n);
					case _: null;
				}
			case ELit(TLFloat(_, bits)):
				CoreAst.floatType(bits, FRValue);
			case EUnary(TUNeg, inner):
				inferFloatType(inner);
			case EBinary(_, l, r):
				var lf = inferFloatType(l);
				lf != null ? lf : inferFloatType(r);
			case EExt(REClone(inner)) | EExt(RERef(_, inner)):
				inferFloatType(inner);
			case _: null;
		};
	}

	static function coerceStructFields(
		fields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>,
		fMap:Map<String, TType<RustTyExt>>
	):Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> {
		var rf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
		for (f in fields) {
			var fv = f.value;
			if (fMap.exists(f.name)) {
				var fTy = fMap.get(f.name);
				fv = coerceValueToTarget(fv, fTy);
				switch (fTy) {
					case TTyNullable(optInner):
						if (!isAlreadyOptionExpr(fv)) {
							var ufv = switch (fv.kind) { case EExt(RERef(_, inner)): inner; case _: fv; };
							fv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerceValueToTarget(ufv, optInner)]), fTy, fv.span);
						}
					case _:
				}
			}
			rf.push({name: f.name, value: fv});
		}
		return rf;
	}

	static function coerceElemToTarget(
		el:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		elemTy:TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var targetStructName:Null<String> = switch (elemTy) {
			case TTyNamed(_, sn, _): sn;
			case _: null;
		};
		if (targetStructName != null && structFields.exists(targetStructName)) {
			switch (el.kind) {
				case EExt(REStructLit(sName, fields, spread)) if (sName != targetStructName):
					var fMap = structFields.get(targetStructName);
					if (fMap != null) {
						var allMatch = true;
						for (f in fields) {
							if (!fMap.exists(f.name)) {
								allMatch = false;
								break;
							}
						}
						if (allMatch) {
							return CoreAst.mkExpr(EExt(REStructLit(targetStructName, coerceStructFields(fields, fMap), spread)), elemTy, el.span);
						}
					}
				case _:
			}
		}
		switch (elemTy) {
			case TTyNullable(optInner):
				if (!isAlreadyOptionExpr(el)) {
					var unwrapped = switch (el.kind) { case EExt(RERef(_, inner)): inner; case _: el; };
					var coerced = coerceValueToTarget(unwrapped, optInner);
					return CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), elemTy, el.span);
				}
				return el;
			case _:
				return coerceValueToTarget(el, elemTy);
		}
	}

	static function coerceValueToTarget(
		a:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		targetTy:TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (targetTy) {
			case TTyArray(elemTy, isArc):
				switch (a.kind) {
					case ECond(c, t, f):
						var rt = coerceValueToTarget(t, targetTy);
						var rf = coerceValueToTarget(f, targetTy);
						return (rt != t || rf != f) ? CoreAst.mkExpr(ECond(c, rt, rf), targetTy, a.span) : a;
					case EExt(REIfExpr(c, t, f)):
						var rt = coerceValueToTarget(t, targetTy);
						var rf = coerceValueToTarget(f, targetTy);
						return (rt != t || rf != f) ? CoreAst.mkExpr(EExt(REIfExpr(c, rt, rf)), targetTy, a.span) : a;
					case EExt(REMatchArm(subj, arms)):
						var changed = false;
						var rArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (arm in arms) {
							var rv = isDivergingExpr(arm.value) ? arm.value : coerceValueToTarget(arm.value, targetTy);
							if (rv != arm.value) changed = true;
							rArms.push({pat: arm.pat, guard: arm.guard, value: rv});
						}
						return changed ? CoreAst.mkExpr(EExt(REMatchArm(subj, rArms)), targetTy, a.span) : a;
					case _:
				}
				var elemIsOpt = switch (elemTy) { case TTyNullable(_): true; case _: false; };
				var coercedArr = switch (a.kind) {
					case EExt(REVecMacro(elems)):
						var ce:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) {
							var cel = coerceElemToTarget(el, elemTy);
							if (!elemIsOpt && !isNarrowedIdent(cel)) {
								var elTy = effectiveTypeOfExpr(cel);
								if (elTy != null) switch (unwrapRefType(elTy).inner) {
									case TTyNullable(optIn): cel = unwrapOptionExpr(cel, optIn, cel.span);
									case _:
								}
							}
							ce.push(cel);
						}
						CoreAst.mkExpr(EExt(REVecMacro(ce)), TTyArray(elemTy, false), a.span);
					case EArrayLit(elems):
						var ce:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) {
							var cel = coerceElemToTarget(el, elemTy);
							if (!elemIsOpt && !isNarrowedIdent(cel)) {
								var elTy = effectiveTypeOfExpr(cel);
								if (elTy != null) switch (unwrapRefType(elTy).inner) {
									case TTyNullable(optIn): cel = unwrapOptionExpr(cel, optIn, cel.span);
									case _:
								}
							}
							ce.push(cel);
						}
						CoreAst.mkExpr(EArrayLit(ce), TTyArray(elemTy, false), a.span);
					case _:
						a;
				};
				if (isArc) {
					var isVec = switch (coercedArr.ty) {
						case TTyArray(_, false): true;
						case _: switch (coercedArr.kind) {
							case EArrayLit(_) | EExt(REVecMacro(_)): true;
							case _: false;
						};
					};
					if (isVec) {
						CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [coercedArr])), targetTy, a.span);
					} else {
						coercedArr;
					}
				} else {
					coercedArr;
				}
			case TTyExt(RTRcRefCell(_)):
				if (isDivergingExpr(a)) {
					return a;
				}
				switch (a.kind) {
					case ECond(c, t, f):
						var rt = coerceValueToTarget(t, targetTy);
						var rf = coerceValueToTarget(f, targetTy);
						return (rt != t || rf != f) ? CoreAst.mkExpr(ECond(c, rt, rf), targetTy, a.span) : a;
					case EExt(REIfExpr(c, t, f)):
						var rt = coerceValueToTarget(t, targetTy);
						var rf = coerceValueToTarget(f, targetTy);
						return (rt != t || rf != f) ? CoreAst.mkExpr(EExt(REIfExpr(c, rt, rf)), targetTy, a.span) : a;
					case EExt(REMatchArm(subj, arms)):
						var changed = false;
						var rArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (arm in arms) {
							var someBind:Null<String> = switch (arm.pat) {
								case PEnum("Option", "Some", [PBind(bn, _)]): bn;
								case _: null;
							};
							var rv = if (isDivergingExpr(arm.value)) {
								arm.value;
							} else if (someBind != null && switch (arm.value.kind) {
								case EIdent(vn) if (vn == someBind): true;
								case EExt(REClone(inner)) if (switch (inner.kind) { case EIdent(vn) if (vn == someBind): true; case _: false; }): true;
								case _: false;
							}) {
								// Bound directly from Option<Rc<RefCell<dyn T>>> arm; already Rc<RefCell<...>>
								arm.value;
							} else {
								coerceValueToTarget(arm.value, targetTy);
							};
							if (rv != arm.value) changed = true;
							rArms.push({pat: arm.pat, guard: arm.guard, value: rv});
						}
						return changed ? CoreAst.mkExpr(EExt(REMatchArm(subj, rArms)), targetTy, a.span) : a;
					case _:
				}
				var aEff = effectiveTypeOfExpr(a);
				var aTyCheck = aEff != null ? unwrapRefType(aEff).inner : a.ty;
				var isAlreadyRc = switch (aTyCheck) {
					case TTyExt(RTRcRefCell(_)): true;
					case _: switch (a.kind) {
						case EExt(RERcRefCellNew(_)): true;
						case EExt(REClone(inner)):
							var ie = effectiveTypeOfExpr(inner);
							ie != null && switch (unwrapRefType(ie).inner) { case TTyExt(RTRcRefCell(_)): true; case _: false; };
						case EIdent(n) if (narrowedLocals.exists(n)):
							localTypes.exists(n) && switch (unwrapRefType(localTypes.get(n)).inner) {
								case TTyNullable(TTyExt(RTRcRefCell(_))) | TTyExt(RTRcRefCell(_)): true;
								case _: false;
							};
						case _: false;
					};
				};
				if (!isAlreadyRc) {
					CoreAst.mkExpr(EExt(RERcRefCellNew(a)), targetTy, a.span);
				} else {
					a;
				}
			case TTyFloat(bits, _):
				switch (a.kind) {
					case ELit(TLInt(v, _, _)):
						var txt = v.indexOf(".") >= 0 ? v : (v + ".0");
						CoreAst.mkExpr(ELit(TLFloat(txt, bits)), targetTy, a.span);
					case EUnary(TUNeg, inner):
						switch (inner.kind) {
							case ELit(TLInt(v, _, _)):
								var txt = v.indexOf(".") >= 0 ? v : (v + ".0");
								CoreAst.mkExpr(EUnary(TUNeg, CoreAst.mkExpr(ELit(TLFloat(txt, bits)), targetTy, inner.span)), targetTy, a.span);
							case _: a;
						}
					case ECond(c, t, f):
						var rt = coerceValueToTarget(t, targetTy);
						var rf = coerceValueToTarget(f, targetTy);
						(rt != t || rf != f) ? CoreAst.mkExpr(ECond(c, rt, rf), targetTy, a.span) : a;
					case EExt(REIfExpr(c, t, f)):
						var rt = coerceValueToTarget(t, targetTy);
						var rf = coerceValueToTarget(f, targetTy);
						(rt != t || rf != f) ? CoreAst.mkExpr(EExt(REIfExpr(c, rt, rf)), targetTy, a.span) : a;
					case EExt(REMatchArm(subj, arms)):
						var changed = false;
						var rArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (arm in arms) {
							var rv = coerceValueToTarget(arm.value, targetTy);
							if (rv != arm.value) changed = true;
							rArms.push({pat: arm.pat, guard: arm.guard, value: rv});
						}
						changed ? CoreAst.mkExpr(EExt(REMatchArm(subj, rArms)), targetTy, a.span) : a;
					case _:
						var isIntTy = a.ty != null && switch (a.ty) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: false;
						};
						if (isIntTy) {
							CoreAst.mkExpr(ECast(a, targetTy, TCNumeric), targetTy, a.span);
						} else {
							a;
						}
				}
			case TTyNullable(optInner):
				switch (a.kind) {
					case ECond(c, t, f):
						var rt = coerceValueToTarget(t, targetTy);
						var rf = coerceValueToTarget(f, targetTy);
						(rt != t || rf != f) ? CoreAst.mkExpr(ECond(c, rt, rf), targetTy, a.span) : a;
					case EExt(REIfExpr(c, t, f)):
						var rt = coerceValueToTarget(t, targetTy);
						var rf = coerceValueToTarget(f, targetTy);
						(rt != t || rf != f) ? CoreAst.mkExpr(EExt(REIfExpr(c, rt, rf)), targetTy, a.span) : a;
					case EExt(REMatchArm(subj, arms)):
						var changed = false;
						var rArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (arm in arms) {
							var rv = isDivergingExpr(arm.value) ? arm.value : coerceValueToTarget(arm.value, targetTy);
							if (rv != arm.value) changed = true;
							rArms.push({pat: arm.pat, guard: arm.guard, value: rv});
						}
						changed ? CoreAst.mkExpr(EExt(REMatchArm(subj, rArms)), targetTy, a.span) : a;
					case _:
						if (!isAlreadyOptionExpr(a)) {
							var unwrapped = switch (a.kind) { case EExt(RERef(_, inner)): inner; case _: a; };
							var coerced = coerceValueToTarget(unwrapped, optInner);
							CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), targetTy, a.span);
						} else {
							switch (a.kind) {
								case ECall(TCTFreeFunc("Some", _), [sa]):
									var sc = coerceValueToTarget(sa, optInner);
									isAlreadyOptionExpr(sc) ? sc : (sc != sa ? CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [sc]), targetTy, a.span) : a);
								case _:
									var arcElemTy:Null<TType<RustTyExt>> = switch (optInner) {
										case TTyArray(ie, true):
											(a.ty != null && switch (unwrapRefType(a.ty).inner) {
												case TTyNullable(TTyArray(_, false)): true;
												case _: false;
											}) ? ie : null;
										case _: null;
									};
									if (arcElemTy != null) {
										var vecTy = TTyArray(arcElemTy, false);
										var mapFn = CoreAst.mkExpr(ELambda(
											[{name: "__v", label: null, ty: vecTy, isMutable: false, isOptional: false, isInout: false, span: a.span}],
											optInner,
											TLBExpr(CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [CoreAst.mkExpr(EIdent("__v"), vecTy, a.span)])), optInner, a.span))
										), optInner, a.span);
										CoreAst.mkExpr(ECall(TCTMethod(a, "map"), [mapFn]), targetTy, a.span);
									} else {
										a;
									}
							}
						}
				}
			case TTyScalar(TSString):
				var isUString = a.ty != null && switch (unwrapRefType(a.ty).inner) {
					case TTyNamed(_, "UString", _): true;
					case _: false;
				};
				if (isUString) {
					CoreAst.mkExpr(ECall(TCTMethod(a, "to_string"), []), targetTy, a.span);
				} else {
					switch (a.kind) {
						case ECall(TCTStaticMethod("UString", _), _):
							CoreAst.mkExpr(ECall(TCTMethod(a, "to_string"), []), targetTy, a.span);
						case EExt(REPathCall(path, _)) if (path.length >= 2 && path[path.length - 2] == "UString"):
							CoreAst.mkExpr(ECall(TCTMethod(a, "to_string"), []), targetTy, a.span);
						case _: a;
					}
				}
			case _:
				a;
		};
	}

	static function normalizeArgs(
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		sig:Null<Array<ParamSig>>,
		sp:bir.IrAst.IrSpan
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (sig == null) return args;
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var limit = args.length < sig.length ? args.length : sig.length;
		for (i in 0...limit) {
			var a = args[i];
			var ps = sig[i];
			var u = unwrapRefType(ps.ty);
			switch (u.inner) {
				case TTyNullable(optInner):
					if (!isAlreadyOptionExpr(a)) {
						var unwrapped = switch (a.kind) {
							case EExt(RERef(_, inner)): inner;
							case _: a;
						};
						var coerced = coerceValueToTarget(unwrapped, optInner);
						var someVal = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), u.inner, a.span);
						a = u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, someVal)), ps.ty, a.span) : someVal;
					} else {
						a = coerceValueToTarget(a, u.inner);
					}
				case TTyArray(_, true):
					var isRefVec = false;
					var vecInner = a;
					switch (a.kind) {
						case EExt(RERef(_, inner)):
							vecInner = inner;
							isRefVec = true;
						case _:
					}
					var isVec = switch (vecInner.ty) {
						case TTyArray(_, false): true;
						case _: switch (vecInner.kind) {
							case EArrayLit(_) | EExt(REVecMacro(_)): true;
							case _: false;
						};
					};
					if (isVec) {
						var coercedVec = coerceValueToTarget(vecInner, TTyArray(switch (u.inner) { case TTyArray(et, _): et; case _: CoreAst.unitType(); }, false));
						var srcVec = isRefVec ? CoreAst.mkExpr(EExt(REClone(coercedVec)), coercedVec.ty, vecInner.span) : coercedVec;
						var arcVal = CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [srcVec])), u.inner, a.span);
						a = u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, arcVal)), ps.ty, a.span) : arcVal;
					}
				case TTyArray(_, false):
					switch (a.kind) {
						case EExt(RERef(rm, inner)):
							var ci = coerceValueToTarget(inner, u.inner);
							if (ci != inner) {
								a = CoreAst.mkExpr(EExt(RERef(rm, ci)), ps.ty, a.span);
							}
						case _:
							var ca = coerceValueToTarget(a, u.inner);
							var alreadyRef = ca.ty != null && unwrapRefType(ca.ty).isRef;
							var isNullish = switch (ca.kind) {
								case ELit(TLNull) | EIdent("None"): true;
								case _: false;
							};
							if (u.isRef && !alreadyRef && !isNullish) {
								a = CoreAst.mkExpr(EExt(RERef(u.isMut, ca)), ps.ty, a.span);
							} else if (ca != a) {
								a = u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, ca)), ps.ty, a.span) : ca;
							}
					}
				case TTyExt(RTRcRefCell(_)):
					var isAlreadyRc = switch (a.ty) {
						case TTyExt(RTRcRefCell(_)): true;
						case _: switch (a.kind) {
							case EExt(RERcRefCellNew(_)): true;
							case _: false;
						};
					};
					if (!isAlreadyRc) {
						var unwrappedRc = switch (a.kind) {
							case EExt(RERef(_, inner)): inner;
							case _: a;
						};
						var rcVal = CoreAst.mkExpr(EExt(RERcRefCellNew(unwrappedRc)), u.inner, a.span);
						a = u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, rcVal)), ps.ty, a.span) : rcVal;
					}
				case _:
					var coerced = coerceValueToTarget(a, u.inner);
					var effCoerced = effectiveTypeOfExpr(coerced);
					var effOptInner:Null<TType<RustTyExt>> = (effCoerced == null || isNarrowedIdent(coerced)) ? null : switch (unwrapRefType(effCoerced).inner) {
						case TTyNullable(optIn): optIn;
						case _: null;
					};
					if (effOptInner != null) {
						var unwrappedArg = switch (coerced.kind) {
							case EExt(RERef(_, inner)): inner;
							case _: coerced;
						};
						coerced = unwrapOptionExpr(unwrappedArg, effOptInner, a.span);
					}
					var alreadyRef = switch (coerced.kind) {
						case EExt(RERef(_, _)): true;
						case _:
							var checkTy = effectiveTypeOfExpr(coerced);
							checkTy != null && unwrapRefType(checkTy).isRef;
					};
					var isNullish = switch (coerced.kind) {
						case ELit(TLNull) | EIdent("None"): true;
						case _: false;
					};
					if (u.isRef && !alreadyRef && !isNullish) {
						a = CoreAst.mkExpr(EExt(RERef(u.isMut, coerced)), ps.ty, a.span);
					} else if (!u.isRef && alreadyRef) {
						var refInner = switch (coerced.kind) { case EExt(RERef(_, inner)): inner; case _: coerced; };
						var isCopyScalar = switch (u.inner) {
							case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar) | TTyFloat(_, _): true;
							case _: false;
						};
						if (isCopyScalar) {
							a = refInner;
						} else if (switch (u.inner) { case TTyScalar(TSString) | TTyNamed(_, _, _): true; case _: false; }) {
							a = CoreAst.mkExpr(EExt(REClone(refInner)), u.inner, a.span);
						} else if (coerced != a) {
							a = coerced;
						}
					} else if (coerced != a) {
						a = u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, coerced)), ps.ty, a.span) : coerced;
					}
			}
			out.push(a);
		}
		for (i in limit...args.length) {
			out.push(args[i]);
		}
		if (out.length < sig.length) {
			var i = out.length;
			while (i < sig.length) {
				var ps = sig[i];
				var isOpt = ps.isOptional || ps.defaultExpr != null || switch (unwrapRefType(ps.ty).inner) {
					case TTyNullable(_): true;
					case _: false;
				};
				if (!isOpt) break;
				var defExpr = lowerDefaultExpr(ps.defaultExpr, ps.ty, sp);
				if (defExpr == null) defExpr = defaultExprForOptional(ps.ty, sp);
				if (defExpr == null) break;
				out.push(defExpr);
				i++;
			}
		}
		return out;
	}

	static function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var sp = e.span;
		switch (e.kind) {
			case EExt(REStructEnumMatch(subj, arms)) if (
				arms.length == 2 && !arms[0].isWildcard && arms[1].isWildcard
				&& arms[0].enumName == "Option" && arms[0].variantName == "Some"
				&& arms[0].fields.length == 1
			):
				var isId = switch (arms[0].value.kind) {
					case EIdent(vn): vn == arms[0].fields[0].bind;
					case _: false;
				};
				var isNone = switch (arms[1].value.kind) {
					case EIdent("None") | ELit(TLNull): true;
					case _: false;
				};
				if (isId && isNone) {
					return rewriteExpr(subj, staticSigs, methodSigs);
				}
			case EExt(REMatchArm(subj, arms)) if (arms.length == 2 && arms[0].guard == null && arms[1].guard == null):
				var boundName:Null<String> = switch (arms[0].pat) {
					case PEnum(_, "Some", [PBind(b, _)]): b;
					case _: null;
				};
				var isId = boundName != null && switch (arms[0].value.kind) {
					case EIdent(vn): vn == boundName;
					case _: false;
				};
				var isWild = switch (arms[1].pat) {
					case PWildcard: true;
					case _: false;
				};
				var isNone = switch (arms[1].value.kind) {
					case EIdent("None") | ELit(TLNull): true;
					case _: false;
				};
				if (isId && isWild && isNone) {
					return rewriteExpr(subj, staticSigs, methodSigs);
				}
			case _:
		}
		var kind = switch (e.kind) {
			case EQualifiedIdent(modName, ident):
				var entry = staticLazyConsts.get(modName.toUpperCase() + "_" + ident.toUpperCase());
				if (entry == null) {
					entry = staticLazyConsts.get(modName.toUpperCase() + "_IMPL__" + ident.toUpperCase());
				}
				if (entry != null) {
					threadLocalStatics.exists(entry.name)
						? EExt(REStaticMutexGet(entry.name))
						: EExt(REClone(CoreAst.mkExpr(EIdent(entry.name), entry.ty, sp)));
				} else {
					var mEntry = staticMutexConsts.get(modName.toUpperCase() + "_" + ident.toUpperCase());
					if (mEntry == null) {
						mEntry = staticMutexConsts.get(modName.toUpperCase() + "_IMPL__" + ident.toUpperCase());
					}
					if (mEntry != null) {
						EExt(REStaticMutexGet(mEntry.name));
					} else {
						var snakeIdent = RustImports.toSnakeCase(ident);
						if (snakeIdent != ident && staticSigs.exists(modName + "::" + snakeIdent)) {
							EExt(RERcRefCellNew(CoreAst.mkExpr(EQualifiedIdent(modName, snakeIdent), e.ty, sp)));
						} else if (staticSigs.exists(modName + "::" + ident)) {
							EExt(RERcRefCellNew(CoreAst.mkExpr(EQualifiedIdent(modName, ident), e.ty, sp)));
						} else {
							e.kind;
						}
					}
				}
			case ECall(target, args):
				var rArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) rArgs.push(rewriteExpr(a, staticSigs, methodSigs));
				switch (target) {
					case TCTFreeFunc("Some", _) if (rArgs.length == 1):
						if (isAlreadyOptionExpr(rArgs[0])) {
							return rArgs[0];
						} else {
							var a0Ty = effectiveTypeOfExpr(rArgs[0]);
							if (a0Ty != null) {
								var u0 = unwrapRefType(a0Ty);
								if (u0.isRef && switch (u0.inner) { case TTyScalar(TSString): true; case _: false; }) {
									rArgs[0] = CoreAst.mkExpr(EExt(REClone(rArgs[0])), u0.inner, rArgs[0].span);
								}
							}
						}
					case _:
				}
				var rTarget = switch (target) {
					case TCTMethod(recv, name):
						var rRecv = rewriteExpr(recv, staticSigs, methodSigs);
						var isOptMethod = switch (name) {
							case "is_some" | "is_none" | "unwrap" | "unwrap_or" | "unwrap_or_else" | "unwrap_or_default"
								| "as_ref" | "as_mut" | "clone" | "cloned" | "copied" | "map" | "and_then"
								| "or" | "or_else" | "ok_or" | "ok_or_else" | "expect" | "take" | "replace"
								| "insert" | "get_or_insert" | "get_or_insert_with" | "filter" | "flatten"
								| "zip" | "to_owned" | "eq" | "ne" | "partial_cmp" | "cmp" | "fmt" | "default" | "into"
								| "push" | "pop" | "clear" | "remove" | "sort" | "sort_by" | "reverse" | "resize" | "drain":
								true;
							case _: false;
						};
						if (!isOptMethod && !isNarrowedIdent(rRecv)) {
							var rRecvTy = effectiveTypeOfExpr(rRecv);
							if (rRecvTy != null) {
								switch (unwrapRefType(rRecvTy).inner) {
									case TTyNullable(optIn):
										rRecv = unwrapOptionExpr(rRecv, optIn, rRecv.span);
									case _:
								}
							}
						}
						switch (rRecv.kind) {
							case EExt(REBorrowCall(inner, false)):
								var innerTy = effectiveTypeOfExpr(inner);
								var tn:Null<String> = innerTy == null ? null : switch (unwrapRefType(innerTy).inner) {
									case TTyExt(RTRcRefCell(rcIn)):
										switch (rcIn) {
											case TTyNamed(_, n, _): n;
											case _: null;
										}
									case TTyNamed(_, n, _): n;
									case _: null;
								};
								if (tn != null) {
									var cleanTn = StringTools.startsWith(tn, "dyn ") ? tn.substr(4) : tn;
									var dot = cleanTn.lastIndexOf("::");
									var shortTn = dot >= 0 ? cleanTn.substr(dot + 2) : cleanTn;
									if (mutSelfMethods.exists(shortTn + "." + name) || mutSelfMethods.exists(cleanTn + "." + name)) {
										rRecv = CoreAst.mkExpr(EExt(REBorrowCall(inner, true)), rRecv.ty, rRecv.span);
									}
								}
							case _:
						}
						TCTMethod(rRecv, name);
					case TCTClosure(c): TCTClosure(rewriteExpr(c, staticSigs, methodSigs));
					case other: other;
				};
				switch (rTarget) {
					case TCTMethod(recv, "unshift") if (rArgs.length == 1):
						return CoreAst.mkExpr(ECall(TCTMethod(recv, "insert"), [CoreAst.mkExpr(ELit(TLInt("0", 32, true)), TTyScalar(TSUInt64), sp), rArgs[0]]), e.ty, sp);
					case TCTMethod(recv, "floor") if (rArgs.length == 0):
						var recvTy = effectiveTypeOfExpr(recv);
						if (recvTy != null && switch (unwrapRefType(recvTy).inner) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: false;
						}) {
							return recv;
						}
					case TCTMethod(recv, "set") if (rArgs.length == 2):
						var recvTy = effectiveTypeOfExpr(recv);
						if (recvTy != null) {
							switch (unwrapRefType(recvTy).inner) {
								case TTyNamed(_, rn, _) if (rn == "HashMap"):
									rTarget = TCTMethod(recv, "insert");
								case TTyArray(TTyScalar(TSUInt8), false):
									var idxExpr = CoreAst.mkExpr(ECast(rArgs[0], TTyScalar(TSUInt64), TCNumeric), TTyScalar(TSUInt64), rArgs[0].span);
									var valExpr = CoreAst.mkExpr(ECast(rArgs[1], TTyScalar(TSUInt8), TCNumeric), TTyScalar(TSUInt8), rArgs[1].span);
									var lhsExpr = CoreAst.mkExpr(EIndex(recv, idxExpr), TTyScalar(TSUInt8), sp);
									return CoreAst.mkExpr(EExt(REBlockUnit([SAssign(lhsExpr, null, valExpr, sp)])), CoreAst.unitType(), sp);
								case _:
							}
						}
					case TCTMethod(recv, fn) if (fn != "clone" && fn != "borrow" && fn != "borrow_mut" && fn != "as_ptr" && fn != "ptr_eq"):
						var recvTy = effectiveTypeOfExpr(recv);
						var alreadyBorrowed = switch (recv.kind) {
							case ECall(TCTMethod(_, "borrow" | "borrow_mut"), []): true;
							case EExt(REBorrowCall(_, _)): true;
							case _: false;
						};
						if (!alreadyBorrowed && recvTy != null && switch (unwrapRefType(recvTy).inner) {
							case TTyExt(RTRcRefCell(_)): true;
							case _: false;
						}) {
							rTarget = TCTMethod(CoreAst.mkExpr(ECall(TCTMethod(recv, "borrow_mut"), []), recvTy, recv.span), fn);
						}
					case _:
				}
				switch (rTarget) {
					case TCTMethod(recv, "push") if (rArgs.length == 1):
						var recvTy = effectiveTypeOfExpr(recv);
						if (recvTy != null) {
							switch (unwrapRefType(recvTy).inner) {
								case TTyArray(elemTy, false):
									var elemIsOpt = switch (elemTy) { case TTyNullable(_): true; case _: false; };
									if (!elemIsOpt && !isNarrowedIdent(rArgs[0])) {
										var argTy = effectiveTypeOfExpr(rArgs[0]);
										if (argTy != null) switch (unwrapRefType(argTy).inner) {
											case TTyNullable(optIn):
												rArgs[0] = unwrapOptionExpr(rArgs[0], optIn, rArgs[0].span);
											case _:
										}
									}
								case _:
							}
						}
					case _:
				}
				var sig:Null<Array<ParamSig>> = switch (rTarget) {
					case TCTStaticMethod(cls, fn):
						if (!staticSigs.exists(cls + "::" + fn) && staticSigs.exists(cls + "_Impl_::" + fn)) {
							rTarget = TCTStaticMethod(cls + "_Impl_", fn);
							staticSigs.get(cls + "_Impl_::" + fn);
						} else {
							staticSigs.get(cls + "::" + fn);
						}
					case TCTNew(cls, _): staticSigs.get(cls + "::new");
					case TCTMethod(recv, fn):
						var rn = recv.ty == null ? null : switch (unwrapRefType(recv.ty).inner) {
							case TTyNamed(_, n, _): n;
							case TTyExt(RTRcRefCell(TTyNamed(_, n, _))): n;
							case _: null;
						};
						if (rn == null) {
							var ur = switch (recv.kind) {
								case EExt(REBorrowCall(inner, _)): inner;
								case ECall(TCTMethod(inner, "borrow" | "borrow_mut"), []): inner;
								case _: recv;
							};
							rn = ur.ty == null ? null : switch (unwrapRefType(ur.ty).inner) {
								case TTyNamed(_, n, _): n;
								case TTyExt(RTRcRefCell(TTyNamed(_, n, _))): n;
								case _: null;
							};
							if (rn == null) {
								rn = switch (ur.kind) {
									case ECall(TCTNew(cls, _), _): cls;
									case EIdent(id) if (localTypes.exists(id)):
										switch (unwrapRefType(localTypes.get(id)).inner) {
											case TTyNamed(_, n, _): n;
											case TTyExt(RTRcRefCell(TTyNamed(_, n, _))): n;
											case _: null;
										}
									case EExt(REClone(inner)) | EExt(RERef(_, inner)):
										switch (inner.kind) {
											case ECall(TCTNew(cls, _), _): cls;
											case EIdent(id) if (localTypes.exists(id)):
												switch (unwrapRefType(localTypes.get(id)).inner) {
													case TTyNamed(_, n, _): n;
													case TTyExt(RTRcRefCell(TTyNamed(_, n, _))): n;
													case _: null;
												}
											case _: null;
										}
									case _: null;
								};
							}
						}
						if (rn != null && StringTools.startsWith(rn, "dyn ")) {
							rn = rn.substr(4);
						}
						if (rn != null && !methodSigs.exists(rn + "." + fn) && staticSigs.exists(rn + "::" + fn)) {
							rTarget = TCTStaticMethod(rn, fn);
							staticSigs.get(rn + "::" + fn);
						} else if (rn != null && !methodSigs.exists(rn + "." + fn) && structFields.exists(rn) && structFields.get(rn).exists(fn)) {
							var fTy = structFields.get(rn).get(fn);
							var fieldExpr = CoreAst.mkExpr(EField(recv, fn), fTy, recv.span);
							var isRefCell = fTy != null && switch (unwrapRefType(fTy).inner) {
								case TTyExt(RTRcRefCell(_)): true;
								case _: false;
							};
							var callee = isRefCell ? CoreAst.mkExpr(EExt(REBorrowCall(fieldExpr, true)), null, recv.span) : fieldExpr;
							rTarget = TCTClosure(callee);
							null;
						} else {
							rn != null ? methodSigs.get(rn + "." + fn) : null;
						}
					case _: null;
				};
				var normArgs = normalizeArgs(rArgs, sig, sp);
				switch (rTarget) {
					case TCTMethod(recv, "max" | "min") if (normArgs.length == 1):
						var recvFloatTy = inferFloatType(recv);
						if (recvFloatTy != null) {
							var a0 = normArgs[0];
							var isIntLit = switch (a0.kind) {
								case ELit(TLInt(_, _, _)): true;
								case EUnary(TUNeg, inner): switch (inner.kind) { case ELit(TLInt(_, _, _)): true; case _: false; };
								case _: false;
							};
							if (isIntLit) {
								normArgs[0] = coerceValueToTarget(a0, recvFloatTy);
							}
						}
					case TCTMethod(_, "put") if (sig == null && normArgs.length == 2):
						var a1 = normArgs[1];
						var a1Ref = switch (a1.kind) {
							case EExt(RERef(_, _)): true;
							case _: a1.ty != null && unwrapRefType(a1.ty).isRef;
						};
						if (!a1Ref) {
							normArgs[1] = CoreAst.mkExpr(EExt(RERef(false, a1)), a1.ty, a1.span);
						}
					case TCTMethod(_, "has") if (sig == null && normArgs.length == 1):
						var a0 = normArgs[0];
						var a0Ref = switch (a0.kind) {
							case EExt(RERef(_, _)): true;
							case _: a0.ty != null && unwrapRefType(a0.ty).isRef;
						};
						if (!a0Ref) {
							normArgs[0] = CoreAst.mkExpr(EExt(RERef(false, a0)), a0.ty, a0.span);
						}
					case TCTStaticMethod(cls, "array_index_of") if (StringTools.endsWith(cls, "boring_rt") && normArgs.length >= 1):
						var a0 = normArgs[0];
						var a0Ref = switch (a0.kind) { case EExt(RERef(_, _)): true; case _: a0.ty != null && unwrapRefType(a0.ty).isRef; };
						if (!a0Ref) {
							normArgs[0] = CoreAst.mkExpr(EExt(RERef(false, a0)), a0.ty, a0.span);
						}
					case TCTStaticMethod(cls, _) if (StringTools.endsWith(cls, "UString") && normArgs.length >= 1):
						var a0 = normArgs[0];
						var a0IsStr = a0.ty != null && switch (unwrapRefType(a0.ty).inner) {
							case TTyScalar(TSString): true;
							case _: false;
						};
						if (!a0IsStr) {
							a0IsStr = switch (a0.kind) {
								case ELit(TLString(_)): true;
								case EIdent(id) if (localTypes.exists(id)):
									switch (unwrapRefType(localTypes.get(id)).inner) {
										case TTyScalar(TSString): true;
										case _: false;
									}
								case EExt(REClone(inner)) | EExt(RERef(_, inner)):
									inner.ty != null && switch (unwrapRefType(inner.ty).inner) {
										case TTyScalar(TSString): true;
										case _: false;
									}
								case _: false;
							};
						}
						if (a0IsStr) {
							var src = switch (a0.kind) { case EExt(REClone(inner)): inner; case _: a0; };
							var srcRef = switch (src.kind) {
								case EExt(RERef(_, _)): src;
								case _: CoreAst.mkExpr(EExt(RERef(false, src)), src.ty, a0.span);
							};
							var ustr = CoreAst.mkExpr(
								EExt(REPathCall(["crate", "runtime", "u_string", "UString", "from_str_utf16"], [srcRef])),
								null,
								a0.span
							);
							normArgs[0] = CoreAst.mkExpr(EExt(RERef(false, ustr)), null, a0.span);
						}
					case TCTStaticMethod(cls, "equals_float") if ((cls == "Test" || StringTools.endsWith(cls, "::Test")) && normArgs.length >= 2):
						var coerceCount = normArgs.length >= 4 ? 3 : normArgs.length;
						if (normArgs.length == 4) {
							rTarget = TCTStaticMethod(cls, "equals_float_msg");
						}
						var fTy:Null<TType<RustTyExt>> = null;
						for (i in 0...coerceCount) {
							var na = normArgs[i];
							if (na.ty != null) switch (na.ty) { case TTyFloat(_, _): fTy = na.ty; case _: }
							if (fTy != null) break;
						}
						if (fTy != null) {
							for (i in 0...coerceCount) {
								normArgs[i] = coerceValueToTarget(normArgs[i], fTy);
							}
						}
					case TCTStaticMethod(cls, "equals") if ((cls == "Test" || StringTools.endsWith(cls, "::Test")) && normArgs.length == 2):
						var isF0 = normArgs[0].ty != null && switch (normArgs[0].ty) { case TTyFloat(_, _): true; case _: false; };
						var isF1 = normArgs[1].ty != null && switch (normArgs[1].ty) { case TTyFloat(_, _): true; case _: false; };
						if (isF0 && !isF1) {
							normArgs[1] = coerceValueToTarget(normArgs[1], normArgs[0].ty);
						} else if (isF1 && !isF0) {
							normArgs[0] = coerceValueToTarget(normArgs[0], normArgs[1].ty);
						}
						var isArc0 = normArgs[0].ty != null && switch (unwrapRefType(normArgs[0].ty).inner) { case TTyArray(_, true): true; case _: false; };
						var isArc1 = normArgs[1].ty != null && switch (unwrapRefType(normArgs[1].ty).inner) { case TTyArray(_, true): true; case _: false; };
						var isVec0 = (normArgs[0].ty != null && switch (unwrapRefType(normArgs[0].ty).inner) { case TTyArray(_, false): true; case _: false; }) || switch (normArgs[0].kind) { case EArrayLit(_) | EExt(REVecMacro(_)): true; case _: false; };
						var isVec1 = (normArgs[1].ty != null && switch (unwrapRefType(normArgs[1].ty).inner) { case TTyArray(_, false): true; case _: false; }) || switch (normArgs[1].kind) { case EArrayLit(_) | EExt(REVecMacro(_)): true; case _: false; };
						if (isArc1 && isVec0) {
							normArgs[0] = CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [normArgs[0]])), normArgs[1].ty, normArgs[0].span);
						} else if (isArc0 && isVec1) {
							normArgs[1] = CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [normArgs[1]])), normArgs[0].ty, normArgs[1].span);
						}
					case _:
				}
				ECall(rTarget, normArgs);
			case EBinary(TBBoolAnd, l, r):
				var parts:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				collectAndConjuncts(e, parts);
				var guardIdx = -1;
				var guardName:Null<String> = null;
				for (i in 0...parts.length) {
					var gn = extractOptionGuardIdent(parts[i], "is_some");
					if (gn != null && !narrowedLocals.exists(gn)) {
						guardIdx = i;
						guardName = gn;
						break;
					}
				}
				if (guardName != null && guardIdx < parts.length - 1) {
					var prevN = narrowedLocals;
					var prevL = localTypes;
					narrowedLocals = copyMapBool(narrowedLocals);
					localTypes = copyMapTy(localTypes);
					markNarrowed(guardName);
					var rhsExpr = parts[guardIdx + 1];
					for (i in (guardIdx + 2)...parts.length) {
						rhsExpr = CoreAst.mkExpr(
							EBinary(TBBoolAnd, rhsExpr, parts[i]),
							CoreAst.scalarType(TSBool),
							sp
						);
					}
					var rhs = rewriteExpr(rhsExpr, staticSigs, methodSigs);
					narrowedLocals = prevN;
					localTypes = prevL;
					var refExpr = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(guardName), null, sp))), null, sp);
					var falseExpr = CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.scalarType(TSBool), sp);
					var guarded = CoreAst.mkExpr(EExt(REMatchArm(refExpr, [
						{pat: PEnum("Option", "Some", [PBind(guardName, false)]), guard: null, value: rhs},
						{pat: PWildcard, guard: null, value: falseExpr}
					])), CoreAst.scalarType(TSBool), sp);
					if (guardIdx == 0) {
						guarded.kind;
					} else {
						var lhs = rewriteExpr(parts[0], staticSigs, methodSigs);
						for (i in 1...guardIdx) {
							lhs = CoreAst.mkExpr(
								EBinary(TBBoolAnd, lhs, rewriteExpr(parts[i], staticSigs, methodSigs)),
								CoreAst.scalarType(TSBool),
								sp
							);
						}
						EBinary(TBBoolAnd, lhs, guarded);
					}
				} else {
					var rl = rewriteExpr(l, staticSigs, methodSigs);
					var rr = rewriteExpr(r, staticSigs, methodSigs);
					EBinary(TBBoolAnd, rl, rr);
				}
			case EBinary(TBBoolOr, l, r):
				var noneGuard = extractOptionGuardIdent(l, "is_none");
				if (noneGuard != null && !narrowedLocals.exists(noneGuard)) {
					var prevN = narrowedLocals;
					var prevL = localTypes;
					narrowedLocals = copyMapBool(narrowedLocals);
					localTypes = copyMapTy(localTypes);
					markNarrowed(noneGuard);
					var rr = rewriteExpr(r, staticSigs, methodSigs);
					narrowedLocals = prevN;
					localTypes = prevL;
					var refExpr = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(noneGuard), null, sp))), null, sp);
					var trueExpr = CoreAst.mkExpr(ELit(TLBool(true)), CoreAst.scalarType(TSBool), sp);
					EExt(REMatchArm(refExpr, [
						{pat: PEnum("Option", "Some", [PBind(noneGuard, false)]), guard: null, value: rr},
						{pat: PWildcard, guard: null, value: trueExpr}
					]));
				} else {
					EBinary(TBBoolOr, rewriteExpr(l, staticSigs, methodSigs), rewriteExpr(r, staticSigs, methodSigs));
				}
			case EBinary(op, l, r):
				var rl = rewriteExpr(l, staticSigs, methodSigs);
				var rr = rewriteExpr(r, staticSigs, methodSigs);
				if (op == TBEq || op == TBNotEq || op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq) {
					var lTy = effectiveTypeOfExpr(rl);
					var rTy = effectiveTypeOfExpr(rr);
					var lRef = switch (rl.kind) { case EExt(RERef(_, _)): true; case _: lTy != null && unwrapRefType(lTy).isRef; };
					var rRef = switch (rr.kind) { case EExt(RERef(_, _)): true; case _: rTy != null && unwrapRefType(rTy).isRef; };
					var rIsNull = switch (rr.kind) { case ELit(TLNull) | EIdent("None"): true; case _: false; };
					var lIsNull = switch (rl.kind) { case ELit(TLNull) | EIdent("None"): true; case _: false; };
					var lOptInner = lTy == null ? null : switch (unwrapRefType(lTy).inner) { case TTyNullable(i): i; case _: null; };
					var rOptInner = rTy == null ? null : switch (unwrapRefType(rTy).inner) { case TTyNullable(i): i; case _: null; };
					var lIsOpt = lOptInner != null || isAlreadyOptionExpr(rl);
					var rIsOpt = rOptInner != null || isAlreadyOptionExpr(rr);
					if (lOptInner != null && !isNarrowedIdent(rl) && !rIsOpt && !rIsNull) {
						var unwrappedR = switch (rr.kind) { case EExt(RERef(_, inner)): inner; case _: rr; };
						var coercedR = coerceValueToTarget(unwrappedR, lOptInner);
						rr = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coercedR]), lTy, rr.span);
						rRef = false;
					} else if (rOptInner != null && !isNarrowedIdent(rr) && !lIsOpt && !lIsNull) {
						var unwrappedL = switch (rl.kind) { case EExt(RERef(_, inner)): inner; case _: rl; };
						var coercedL = coerceValueToTarget(unwrappedL, rOptInner);
						rl = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coercedL]), rTy, rl.span);
						lRef = false;
					}
					if ((op == TBEq || op == TBNotEq) && lRef && !rRef && !rIsNull && !lIsNull) {
						rr = CoreAst.mkExpr(EExt(RERef(false, rr)), lTy, rr.span);
					} else if ((op == TBEq || op == TBNotEq) && rRef && !lRef && !rIsNull && !lIsNull) {
						rl = CoreAst.mkExpr(EExt(RERef(false, rl)), rTy, rl.span);
					}
				}
				if (op == TBBoolAnd || op == TBBoolOr) {
					var lTyB = effectiveTypeOfExpr(rl);
					if (lTyB != null && !isNarrowedIdent(rl)) {
						switch (unwrapRefType(lTyB).inner) {
							case TTyNullable(TTyScalar(TSBool)): rl = unwrapOptionExpr(rl, TTyScalar(TSBool), rl.span);
							case _:
						}
					}
					var rTyB = effectiveTypeOfExpr(rr);
					if (rTyB != null && !isNarrowedIdent(rr)) {
						switch (unwrapRefType(rTyB).inner) {
							case TTyNullable(TTyScalar(TSBool)): rr = unwrapOptionExpr(rr, TTyScalar(TSBool), rr.span);
							case _:
						}
					}
				}
				EBinary(op, rl, rr);
			case EUnary(op, x):
				var rx = rewriteExpr(x, staticSigs, methodSigs);
				if (op == TUNot && !isNarrowedIdent(rx)) {
					var xTyB = effectiveTypeOfExpr(rx);
					if (xTyB != null) switch (unwrapRefType(xTyB).inner) {
						case TTyNullable(TTyScalar(TSBool)): rx = unwrapOptionExpr(rx, TTyScalar(TSBool), rx.span);
						case _:
					}
				}
				EUnary(op, rx);
			case ECast(x, ty, k):
				ECast(rewriteExpr(x, staticSigs, methodSigs), ty, k);
			case ECond(c, t, f):
				var rc = rewriteExpr(c, staticSigs, methodSigs);
				var narrowedCond = tryRewriteOptionIfExpr(rc, t, f, e.ty, sp, staticSigs, methodSigs);
				if (narrowedCond != null) {
					narrowedCond.kind;
				} else {
					var rt = rewriteExpr(t, staticSigs, methodSigs);
					var rf = rewriteExpr(f, staticSigs, methodSigs);
					var tFloat = rt.ty != null && switch (rt.ty) { case TTyFloat(_, _): true; case _: false; };
					var fFloat = rf.ty != null && switch (rf.ty) { case TTyFloat(_, _): true; case _: false; };
					if (tFloat && !fFloat) rf = coerceValueToTarget(rf, rt.ty);
					else if (fFloat && !tFloat) rt = coerceValueToTarget(rt, rf.ty);
					ECond(rc, rt, rf);
				}
			case EField(r, n):
				var rr = rewriteExpr(r, staticSigs, methodSigs);
				var effTy = effectiveTypeOfExpr(rr);
				var optInner:Null<TType<RustTyExt>> = effTy == null ? null : switch (unwrapRefType(effTy).inner) {
					case TTyNullable(inner): inner;
					case _: null;
				};
				if (optInner != null && !isNarrowedIdent(rr)) {
					var clonedSubj = switch (rr.kind) {
						case EExt(REClone(_)): rr;
						case _: CoreAst.mkExpr(EExt(REClone(rr)), effTy, sp);
					};
					var panicExpr = CoreAst.mkExpr(
						EExt(REPathCall(["panic!"], [CoreAst.mkExpr(ELit(TLString("unexpected None")), TTyScalar(TSString), sp)])),
						optInner,
						sp
					);
					rr = CoreAst.mkExpr(EExt(REMatchArm(clonedSubj, [
						{pat: PEnum("Option", "Some", [PBind("__opt_val", false)]), guard: null, value: CoreAst.mkExpr(EIdent("__opt_val"), optInner, sp)},
						{pat: PWildcard, guard: null, value: panicExpr}
					])), optInner, sp);
					effTy = optInner;
				}
				var clsName:Null<String> = effTy == null ? null : switch (unwrapRefType(effTy).inner) {
					case TTyNamed(_, tn, _): tn;
					case _: null;
				};
				if (clsName != null) {
					var fMap = structFields.get(clsName);
					if (fMap == null || !fMap.exists(n)) {
						var lKey = clsName.toUpperCase() + "_" + n.toUpperCase();
						var lEntry = staticLazyConsts.get(lKey);
						if (lEntry != null) {
							threadLocalStatics.exists(lEntry.name)
								? EExt(REStaticMutexGet(lEntry.name))
								: EExt(REClone(CoreAst.mkExpr(EIdent(lEntry.name), lEntry.ty, sp)));
						} else {
							var mEntry = staticMutexConsts.get(lKey);
							if (mEntry != null) {
								EExt(REStaticMutexGet(mEntry.name));
							} else {
								EField(rr, n);
							}
						}
					} else {
						EField(rr, n);
					}
				} else {
					EField(rr, n);
				}
			case EIndex(r, i):
				var rr = rewriteExpr(r, staticSigs, methodSigs);
				var ri = rewriteExpr(i, staticSigs, methodSigs);
				if (!isNarrowedIdent(rr)) {
					var rIdxTy = effectiveTypeOfExpr(rr);
					if (rIdxTy != null) switch (unwrapRefType(rIdxTy).inner) {
						case TTyNullable(optIn): rr = unwrapOptionExpr(rr, optIn, rr.span);
						case _:
					}
				}
				EIndex(rr, ri);
			case EArrayLit(elems):
				var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) re.push(rewriteExpr(el, staticSigs, methodSigs));
				EArrayLit(re);
			case ETupleLit(elems):
				var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) re.push(rewriteExpr(el, staticSigs, methodSigs));
				ETupleLit(re);
			case EBlockExpr(stmts, tail):
				EBlockExpr(rewriteStmts(stmts, staticSigs, methodSigs), tail == null ? null : rewriteExpr(tail, staticSigs, methodSigs));
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(m, inner): RERef(m, rewriteExpr(inner, staticSigs, methodSigs));
					case REDeref(inner): REDeref(rewriteExpr(inner, staticSigs, methodSigs));
					case REClone(inner): REClone(rewriteExpr(inner, staticSigs, methodSigs));
					case REBorrowCall(inner, m): REBorrowCall(rewriteExpr(inner, staticSigs, methodSigs), m);
					case RERcRefCellNew(inner): RERcRefCellNew(rewriteExpr(inner, staticSigs, methodSigs));
					case REBoxNew(inner): REBoxNew(rewriteExpr(inner, staticSigs, methodSigs));
					case REPathCall(segs, pArgs):
						var rp:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (a in pArgs) rp.push(rewriteExpr(a, staticSigs, methodSigs));
						if (segs.length >= 2 && segs[segs.length - 1] == "array_index_of" && rp.length >= 1) {
							var a0 = rp[0];
							var a0Ref = switch (a0.kind) { case EExt(RERef(_, _)): true; case _: a0.ty != null && unwrapRefType(a0.ty).isRef; };
							if (!a0Ref) {
								var src = switch (a0.kind) { case EExt(REClone(inner)): inner; case _: a0; };
								rp[0] = CoreAst.mkExpr(EExt(RERef(false, src)), src.ty, a0.span);
							}
						}
						REPathCall(segs, rp);
					case REStructLit(n, fields, spread):
						var sKey = n == "Self" && currentStructName != null ? currentStructName : n;
						var fMap = structFields.get(sKey);
						var rf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (f in fields) {
							var fv = rewriteExpr(f.value, staticSigs, methodSigs);
							if (fMap != null && fMap.exists(f.name)) {
								var fTy = fMap.get(f.name);
								fv = coerceValueToTarget(fv, fTy);
								switch (fTy) {
									case TTyNullable(optInner):
										if (!isAlreadyOptionExpr(fv)) {
											var ufv = switch (fv.kind) { case EExt(RERef(_, inner)): inner; case _: fv; };
											fv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerceValueToTarget(ufv, optInner)]), fTy, fv.span);
										}
									case _:
								}
							}
							rf.push({name: f.name, value: fv});
						}
						REStructLit(n, rf, spread == null ? null : rewriteExpr(spread, staticSigs, methodSigs));
					case REStructEnumMatch(subj, arms):
						var rSubj = rewriteExpr(subj, staticSigs, methodSigs);
						var ra:Array<RustStructEnumArm> = [];
						var isFloatMatch = e.ty != null && switch (e.ty) { case TTyFloat(_, _): true; case _: false; };
						for (a in arms) {
							var prevN = narrowedLocals;
							var prevL = localTypes;
							if ((a.enumName == "Result" && a.variantName == "Ok") || (a.enumName == "Option" && a.variantName == "Some")) {
								if (a.fields.length > 0) {
									narrowedLocals = copyMapBool(narrowedLocals);
									localTypes = copyMapTy(localTypes);
									for (af in a.fields) narrowedLocals.set(af.bind, true);
								}
							}
							var rv = rewriteExpr(a.value, staticSigs, methodSigs);
							narrowedLocals = prevN;
							localTypes = prevL;
							if (isFloatMatch) rv = coerceValueToTarget(rv, e.ty);
							ra.push({
								enumName: a.enumName,
								variantName: a.variantName,
								fields: a.fields,
								isWildcard: a.isWildcard,
								value: rv
							});
						}
						REStructEnumMatch(rSubj, ra);
					case REMatchArm(subj, arms):
						if (arms.length == 2 && arms[0].guard == null && arms[1].guard == null) {
							var subjIdent = switch (subj.kind) {
								case EIdent(n): n;
								case EExt(REClone(inner)):
									switch (inner.kind) {
										case EIdent(n2): n2;
										case _: null;
									}
								case _: null;
							};
							if (subjIdent != null && narrowedLocals.exists(subjIdent)) {
								switch ([arms[0].pat, arms[1].pat]) {
									case [PEnum(_, "Some", [PBind(bn, _)]), PWildcard | PEnum(_, "None", [])]:
										var collapsed = bn == subjIdent
											? arms[0].value
											: substReadIdentInExpr(arms[0].value, bn, subjIdent);
										return rewriteExpr(collapsed, staticSigs, methodSigs);
									case _:
								}
							}
						}
						var ra:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						var isFloatMatch = e.ty != null && switch (e.ty) { case TTyFloat(_, _): true; case _: false; };
						for (a in arms) {
							var prevN = narrowedLocals;
							var prevL = localTypes;
							var bindNames:Array<String> = [];
							switch (a.pat) {
								case PEnum(_, "Ok" | "Some", pArgs):
									for (pa in pArgs) extractPatternBindings(pa, bindNames);
								case _:
							}
							if (bindNames.length > 0) {
								narrowedLocals = copyMapBool(narrowedLocals);
								localTypes = copyMapTy(localTypes);
								for (bn in bindNames) narrowedLocals.set(bn, true);
							}
							var rv = rewriteExpr(a.value, staticSigs, methodSigs);
							narrowedLocals = prevN;
							localTypes = prevL;
							if (isFloatMatch) rv = coerceValueToTarget(rv, e.ty);
							ra.push({
								pat: a.pat,
								guard: a.guard == null ? null : rewriteExpr(a.guard, staticSigs, methodSigs),
								value: rv
							});
						}
						REMatchArm(rewriteExpr(subj, staticSigs, methodSigs), ra);
					case REIfExpr(c, t, f):
						var rc = rewriteExpr(c, staticSigs, methodSigs);
						var narrowedIf = tryRewriteOptionIfExpr(rc, t, f, e.ty, sp, staticSigs, methodSigs);
						if (narrowedIf != null) {
							switch (narrowedIf.kind) {
								case EExt(ext): ext;
								case _: REIfExpr(rc, rewriteExpr(t, staticSigs, methodSigs), rewriteExpr(f, staticSigs, methodSigs));
							}
						} else {
							var rt = rewriteExpr(t, staticSigs, methodSigs);
							var rf = rewriteExpr(f, staticSigs, methodSigs);
							var tFloat = rt.ty != null && switch (rt.ty) { case TTyFloat(_, _): true; case _: false; };
							var fFloat = rf.ty != null && switch (rf.ty) { case TTyFloat(_, _): true; case _: false; };
							if (tFloat && !fFloat) rf = coerceValueToTarget(rf, rt.ty);
							else if (fFloat && !tFloat) rt = coerceValueToTarget(rt, rf.ty);
							REIfExpr(rc, rt, rf);
						}
					case REVecMacro(elems):
						var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) re.push(rewriteExpr(el, staticSigs, methodSigs));
						REVecMacro(re);
					case REFormatMacro(fmt, fArgs):
						var rf:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in fArgs) rf.push(rewriteExpr(el, staticSigs, methodSigs));
						REFormatMacro(fmt, rf);
					case RETryOp(inner):
						RETryOp(rewriteExpr(inner, staticSigs, methodSigs));
					case REStaticMutexSet(n, v):
						var rv = rewriteExpr(v, staticSigs, methodSigs);
						var mEntry = staticMutexConsts.get(n.toUpperCase());
						if (mEntry != null && mEntry.ty != null) {
							switch (mEntry.ty) {
								case TTyNullable(optInner):
									if (!isAlreadyOptionExpr(rv)) {
										var unwrapped = switch (rv.kind) {
											case EExt(RERef(_, inner)): inner;
											case _: rv;
										};
										var coerced = coerceValueToTarget(unwrapped, optInner);
										rv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), mEntry.ty, rv.span);
									}
								case _:
									rv = coerceValueToTarget(rv, mEntry.ty);
							}
						}
						REStaticMutexSet(n, rv);
					case REBlockUnit(stmts): REBlockUnit(rewriteStmts(stmts, staticSigs, methodSigs));
					case REUnsafe(stmts): REUnsafe(rewriteStmts(stmts, staticSigs, methodSigs));
					case REMoveClosure(ps, rt, body): REMoveClosure(ps, rt, rewriteStmts(body, staticSigs, methodSigs));
					case other: other;
				});
			case other: other;
		};
		return {kind: kind, ty: e.ty, span: sp};
	}

	static function extractRootIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EExt(REClone(inner)) | EExt(RERef(_, inner)): cur = inner;
				case _: break;
			}
		}
		return switch (cur.kind) {
			case EIdent(n): n;
			case _: null;
		};
	}

	static function stmtsAssignToIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, target:String):Bool {
		for (s in stmts) {
			if (stmtAssignsToIdent(s, target)) return true;
		}
		return false;
	}

	static function stmtAssignsToIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, target:String):Bool {
		return switch (s) {
			case SAssign(lhs, _, _, _):
				switch (lhs.kind) {
					case EIdent(n): n == target;
					case _: false;
				}
			case SExt(RSMutAssign(lhs, _)):
				switch (lhs.kind) {
					case EIdent(n): n == target;
					case _: false;
				}
			case SIf(_, tb, eb, _):
				stmtsAssignToIdent(tb, target) || (eb != null && stmtsAssignToIdent(eb, target));
			case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _) | SBlock(b, _):
				stmtsAssignToIdent(b, target);
			case SSwitch(_, cases, def, _):
				for (c in cases) { if (stmtsAssignToIdent(c.body, target)) return true; }
				def != null && stmtsAssignToIdent(def, target);
			case SExt(RSLoop(b)) | SExt(RSLetElse(_, _, b)) | SExt(RSMatchArmBlock(_, _, b)):
				stmtsAssignToIdent(b, target);
			case SExt(RSTryCatchPanic(tb, _, _, cb)):
				stmtsAssignToIdent(tb, target) || stmtsAssignToIdent(cb, target);
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				if (stmtsAssignToIdent(tb, target)) return true;
				for (c in cs) { if (stmtsAssignToIdent(c.body, target)) return true; }
				false;
			case _: false;
		};
	}

	static function substReadIdentInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		fromName:String,
		toName:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) out.push(substReadIdentInStmt(s, fromName, toName));
		return out;
	}

	static function substReadIdentInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		fromName:String,
		toName:String
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : substReadIdentInExpr(init, fromName, toName), sp);
			case SAssign(t, op, v, sp):
				var nt = switch (t.kind) {
					case EIdent(_): t;
					case _: substReadIdentInExpr(t, fromName, toName);
				};
				SAssign(nt, op, substReadIdentInExpr(v, fromName, toName), sp);
			case SExpr(e, sp):
				SExpr(substReadIdentInExpr(e, fromName, toName), sp);
			case SIf(c, tb, eb, sp):
				SIf(substReadIdentInExpr(c, fromName, toName), substReadIdentInStmts(tb, fromName, toName), eb == null ? null : substReadIdentInStmts(eb, fromName, toName), sp);
			case SWhile(c, b, sp):
				SWhile(substReadIdentInExpr(c, fromName, toName), substReadIdentInStmts(b, fromName, toName), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(substReadIdentInStmts(b, fromName, toName), substReadIdentInExpr(c, fromName, toName), sp);
			case SForIter(itN, it, b, sp):
				SForIter(itN, substReadIdentInExpr(it, fromName, toName), substReadIdentInStmts(b, fromName, toName), sp);
			case SForRange(itN, st, en, inc, b, sp):
				SForRange(itN, substReadIdentInExpr(st, fromName, toName), substReadIdentInExpr(en, fromName, toName), inc, substReadIdentInStmts(b, fromName, toName), sp);
			case SReturn(v, sp):
				SReturn(v == null ? null : substReadIdentInExpr(v, fromName, toName), sp);
			case SBlock(b, sp):
				SBlock(substReadIdentInStmts(b, fromName, toName), sp);
			case SThrow(v, sp):
				SThrow(substReadIdentInExpr(v, fromName, toName), sp);
			case SSwitch(subj, cases, def, sp):
				var rc:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (cs in cases) rc.push({pattern: cs.pattern, guard: cs.guard == null ? null : substReadIdentInExpr(cs.guard, fromName, toName), body: substReadIdentInStmts(cs.body, fromName, toName)});
				SSwitch(substReadIdentInExpr(subj, fromName, toName), rc, def == null ? null : substReadIdentInStmts(def, fromName, toName), sp);
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(p, v, eb): RSLetElse(p, substReadIdentInExpr(v, fromName, toName), substReadIdentInStmts(eb, fromName, toName));
					case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g == null ? null : substReadIdentInExpr(g, fromName, toName), substReadIdentInStmts(b, fromName, toName));
					case RSMutAssign(t, v):
						var nt = switch (t.kind) { case EIdent(_): t; case _: substReadIdentInExpr(t, fromName, toName); };
						RSMutAssign(nt, substReadIdentInExpr(v, fromName, toName));
					case RSLoop(b): RSLoop(substReadIdentInStmts(b, fromName, toName));
					case RSExprTail(e): RSExprTail(substReadIdentInExpr(e, fromName, toName));
					case RSThrowPanic(v): RSThrowPanic(substReadIdentInExpr(v, fromName, toName));
					case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(substReadIdentInStmts(tb, fromName, toName), en, ct, substReadIdentInStmts(cb, fromName, toName));
					case RSTryCatchMultiPanic(tb, cs):
						var rcs:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
						for (c in cs) rcs.push({errName: c.errName, catchType: c.catchType, body: substReadIdentInStmts(c.body, fromName, toName)});
						RSTryCatchMultiPanic(substReadIdentInStmts(tb, fromName, toName), rcs);
				});
			case _: s;
		};
	}

	static function substReadIdentInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		fromName:String,
		toName:String
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case EIdent(n) if (n == fromName): EIdent(toName);
			case ECall(target, args):
				var rt = switch (target) {
					case TCTMethod(r, m): TCTMethod(substReadIdentInExpr(r, fromName, toName), m);
					case TCTClosure(c): TCTClosure(substReadIdentInExpr(c, fromName, toName));
					case _: target;
				};
				var ra:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) ra.push(substReadIdentInExpr(a, fromName, toName));
				ECall(rt, ra);
			case EBinary(op, l, r): EBinary(op, substReadIdentInExpr(l, fromName, toName), substReadIdentInExpr(r, fromName, toName));
			case EUnary(op, x): EUnary(op, substReadIdentInExpr(x, fromName, toName));
			case ECast(x, ty, k): ECast(substReadIdentInExpr(x, fromName, toName), ty, k);
			case ECond(c, t, f): ECond(substReadIdentInExpr(c, fromName, toName), substReadIdentInExpr(t, fromName, toName), substReadIdentInExpr(f, fromName, toName));
			case EField(r, n): EField(substReadIdentInExpr(r, fromName, toName), n);
			case EIndex(r, i): EIndex(substReadIdentInExpr(r, fromName, toName), substReadIdentInExpr(i, fromName, toName));
			case EArrayLit(elems):
				var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) re.push(substReadIdentInExpr(el, fromName, toName));
				EArrayLit(re);
			case ETupleLit(elems):
				var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) re.push(substReadIdentInExpr(el, fromName, toName));
				ETupleLit(re);
			case EBlockExpr(stmts, tail):
				EBlockExpr(substReadIdentInStmts(stmts, fromName, toName), tail == null ? null : substReadIdentInExpr(tail, fromName, toName));
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(m, inner): RERef(m, substReadIdentInExpr(inner, fromName, toName));
					case REDeref(inner): REDeref(substReadIdentInExpr(inner, fromName, toName));
					case REClone(inner): REClone(substReadIdentInExpr(inner, fromName, toName));
					case REBorrowCall(inner, m): REBorrowCall(substReadIdentInExpr(inner, fromName, toName), m);
					case RERcRefCellNew(inner): RERcRefCellNew(substReadIdentInExpr(inner, fromName, toName));
					case REBoxNew(inner): REBoxNew(substReadIdentInExpr(inner, fromName, toName));
					case REPathCall(segs, pArgs):
						var rp:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (a in pArgs) rp.push(substReadIdentInExpr(a, fromName, toName));
						REPathCall(segs, rp);
					case REStructLit(n, fields, spread):
						var rf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (f in fields) rf.push({name: f.name, value: substReadIdentInExpr(f.value, fromName, toName)});
						REStructLit(n, rf, spread == null ? null : substReadIdentInExpr(spread, fromName, toName));
					case REIfExpr(c, t, f):
						REIfExpr(substReadIdentInExpr(c, fromName, toName), substReadIdentInExpr(t, fromName, toName), substReadIdentInExpr(f, fromName, toName));
					case REMatchArm(subj, arms):
						var ra:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (a in arms) ra.push({pat: a.pat, guard: a.guard == null ? null : substReadIdentInExpr(a.guard, fromName, toName), value: substReadIdentInExpr(a.value, fromName, toName)});
						REMatchArm(substReadIdentInExpr(subj, fromName, toName), ra);
					case REVecMacro(elems):
						var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) re.push(substReadIdentInExpr(el, fromName, toName));
						REVecMacro(re);
					case REFormatMacro(fmt, fArgs):
						var rf:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in fArgs) rf.push(substReadIdentInExpr(el, fromName, toName));
						REFormatMacro(fmt, rf);
					case RETryOp(inner): RETryOp(substReadIdentInExpr(inner, fromName, toName));
					case REStaticMutexSet(n, v): REStaticMutexSet(n, substReadIdentInExpr(v, fromName, toName));
					case REBlockUnit(stmts): REBlockUnit(substReadIdentInStmts(stmts, fromName, toName));
					case REUnsafe(stmts): REUnsafe(substReadIdentInStmts(stmts, fromName, toName));
					case REMoveClosure(ps, rt, body): REMoveClosure(ps, rt, substReadIdentInStmts(body, fromName, toName));
					case other: other;
				});
			case other: other;
		};
		return {kind: kind, ty: e.ty, span: e.span};
	}

	static function cloneSelfInReturnExpr(
		rv:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		retTy:TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (rv.kind) {
			case EIdent("self"):
				CoreAst.mkExpr(EExt(REClone(rv)), retTy, rv.span);
			case ECond(c, t, f):
				var ct = cloneSelfInReturnExpr(t, retTy);
				var cf = cloneSelfInReturnExpr(f, retTy);
				(ct != t || cf != f) ? CoreAst.mkExpr(ECond(c, ct, cf), retTy, rv.span) : rv;
			case EExt(REIfExpr(c, t, f)):
				var ct = cloneSelfInReturnExpr(t, retTy);
				var cf = cloneSelfInReturnExpr(f, retTy);
				(ct != t || cf != f) ? CoreAst.mkExpr(EExt(REIfExpr(c, ct, cf)), retTy, rv.span) : rv;
			case _: rv;
		};
	}

	static function exprReturnsNone(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull) | EIdent("None"): true;
			case ECond(_, t, f) | EExt(REIfExpr(_, t, f)): exprReturnsNone(t) || exprReturnsNone(f);
			case EExt(REMatchArm(_, arms)):
				for (a in arms) if (exprReturnsNone(a.value)) return true;
				false;
			case EExt(REStructEnumMatch(_, arms)):
				for (a in arms) if (exprReturnsNone(a.value)) return true;
				false;
			case _: false;
		};
	}

	static function unwrapCloneRef(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EExt(REClone(inner)) | EExt(RERef(_, inner)): cur = inner;
				case _: break;
			}
		}
		return cur;
	}

	static function tryRewriteOptionIfExpr(
		rc:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		t:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		f:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		outTy:Null<TType<RustTyExt>>,
		sp:bir.IrAst.IrSpan,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		switch (rc.kind) {
			case ECall(TCTMethod(recv, "is_none"), []):
				var cur = unwrapCloneRef(recv);
				switch (cur.kind) {
					case EField(obj, fieldName):
						var objName = extractRootIdent(obj);
						if (objName != null) {
							var useBind = "__opt_" + fieldName;
							var adjF = substFieldInExpr(f, objName, fieldName, useBind);
							var prevN = narrowedLocals;
							var prevL = localTypes;
							narrowedLocals = copyMapBool(narrowedLocals);
							localTypes = copyMapTy(localTypes);
							narrowedLocals.set(useBind, true);
							var rf = rewriteExpr(adjF, staticSigs, methodSigs);
							narrowedLocals = prevN;
							localTypes = prevL;
							var rt = rewriteExpr(t, staticSigs, methodSigs);
							var subjClone = CoreAst.mkExpr(EExt(REClone(cur)), null, sp);
							return CoreAst.mkExpr(EExt(REMatchArm(subjClone, [
								{pat: PEnum("Option", "Some", [PBind(useBind, false)]), guard: null, value: rf},
								{pat: PWildcard, guard: null, value: rt}
							])), outTy, sp);
						}
					case EIdent(identName) if (!narrowedLocals.exists(identName)):
						var prevN = narrowedLocals;
						var prevL = localTypes;
						narrowedLocals = copyMapBool(narrowedLocals);
						localTypes = copyMapTy(localTypes);
						markNarrowed(identName);
						var rf = rewriteExpr(f, staticSigs, methodSigs);
						narrowedLocals = prevN;
						localTypes = prevL;
						var rt = rewriteExpr(t, staticSigs, methodSigs);
						var refExpr = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(identName), null, sp))), null, sp);
						return CoreAst.mkExpr(EExt(REMatchArm(refExpr, [
							{pat: PEnum("Option", "Some", [PBind(identName, false)]), guard: null, value: rf},
							{pat: PWildcard, guard: null, value: rt}
						])), outTy, sp);
					case _:
				}
			case ECall(TCTMethod(recv, "is_some"), []):
				var cur = unwrapCloneRef(recv);
				switch (cur.kind) {
					case EField(obj, fieldName):
						var objName = extractRootIdent(obj);
						if (objName != null) {
							var useBind = "__opt_" + fieldName;
							var adjT = substFieldInExpr(t, objName, fieldName, useBind);
							var prevN = narrowedLocals;
							var prevL = localTypes;
							narrowedLocals = copyMapBool(narrowedLocals);
							localTypes = copyMapTy(localTypes);
							narrowedLocals.set(useBind, true);
							var rt = rewriteExpr(adjT, staticSigs, methodSigs);
							narrowedLocals = prevN;
							localTypes = prevL;
							var rf = rewriteExpr(f, staticSigs, methodSigs);
							var subjClone = CoreAst.mkExpr(EExt(REClone(cur)), null, sp);
							return CoreAst.mkExpr(EExt(REMatchArm(subjClone, [
								{pat: PEnum("Option", "Some", [PBind(useBind, false)]), guard: null, value: rt},
								{pat: PWildcard, guard: null, value: rf}
							])), outTy, sp);
						}
					case EIdent(identName) if (!narrowedLocals.exists(identName)):
						var prevN = narrowedLocals;
						var prevL = localTypes;
						narrowedLocals = copyMapBool(narrowedLocals);
						localTypes = copyMapTy(localTypes);
						markNarrowed(identName);
						var rt = rewriteExpr(t, staticSigs, methodSigs);
						narrowedLocals = prevN;
						localTypes = prevL;
						var rf = rewriteExpr(f, staticSigs, methodSigs);
						var refExpr = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(identName), null, sp))), null, sp);
						return CoreAst.mkExpr(EExt(REMatchArm(refExpr, [
							{pat: PEnum("Option", "Some", [PBind(identName, false)]), guard: null, value: rt},
							{pat: PWildcard, guard: null, value: rf}
						])), outTy, sp);
					case _:
				}
			case EExt(REMatchArm(subj, arms)) if (arms.length == 2):
				var someBind:Null<String> = null;
				var guardExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
				switch ([arms[0].pat, arms[1].pat, arms[1].value.kind]) {
					case [PEnum("Option", "Some", [PBind(bn, _)]), PWildcard, ELit(TLBool(false))]:
						someBind = bn;
						guardExpr = arms[0].value;
					case _:
				}
				var subjIdent:Null<String> = switch (unwrapCloneRef(subj).kind) {
					case EIdent(sn): sn;
					case _: null;
				};
				if (someBind != null && guardExpr != null && subjIdent != null) {
					var prevN = narrowedLocals;
					var prevL = localTypes;
					narrowedLocals = copyMapBool(narrowedLocals);
					localTypes = copyMapTy(localTypes);
					markNarrowed(someBind);
					var rt = rewriteExpr(t, staticSigs, methodSigs);
					narrowedLocals = prevN;
					localTypes = prevL;
					var rf = rewriteExpr(f, staticSigs, methodSigs);
					var innerIf = CoreAst.mkExpr(EExt(REIfExpr(guardExpr, rt, rf)), outTy, sp);
					var refExpr = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(subjIdent), null, sp))), null, sp);
					return CoreAst.mkExpr(EExt(REMatchArm(refExpr, [
						{pat: PEnum("Option", "Some", [PBind(someBind, false)]), guard: null, value: innerIf},
						{pat: PWildcard, guard: null, value: rf}
					])), outTy, sp);
				}
			case _:
		}
		return null;
	}

	static function isFieldAccessMatch(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, objName:String, fieldName:String):Bool {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EExt(REClone(inner)) | EExt(RERef(_, inner)): cur = inner;
				case _: break;
			}
		}
		return switch (cur.kind) {
			case EField(obj, fn) if (fn == fieldName):
				extractRootIdent(obj) == objName;
			case _: false;
		};
	}

	static function substFieldInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		objName:String,
		fieldName:String,
		toName:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) out.push(substFieldInStmt(s, objName, fieldName, toName));
		return out;
	}

	static function substFieldInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		objName:String,
		fieldName:String,
		toName:String
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : substFieldInExpr(init, objName, fieldName, toName), sp);
			case SAssign(t, op, v, sp):
				SAssign(t, op, substFieldInExpr(v, objName, fieldName, toName), sp);
			case SExpr(e, sp):
				SExpr(substFieldInExpr(e, objName, fieldName, toName), sp);
			case SIf(c, tb, eb, sp):
				SIf(substFieldInExpr(c, objName, fieldName, toName), substFieldInStmts(tb, objName, fieldName, toName), eb == null ? null : substFieldInStmts(eb, objName, fieldName, toName), sp);
			case SWhile(c, b, sp):
				SWhile(substFieldInExpr(c, objName, fieldName, toName), substFieldInStmts(b, objName, fieldName, toName), sp);
			case SForIter(itN, it, b, sp):
				SForIter(itN, substFieldInExpr(it, objName, fieldName, toName), substFieldInStmts(b, objName, fieldName, toName), sp);
			case SForRange(itN, st, en, inc, b, sp):
				SForRange(itN, substFieldInExpr(st, objName, fieldName, toName), substFieldInExpr(en, objName, fieldName, toName), inc, substFieldInStmts(b, objName, fieldName, toName), sp);
			case SReturn(v, sp):
				SReturn(v == null ? null : substFieldInExpr(v, objName, fieldName, toName), sp);
			case SThrow(v, sp):
				SThrow(substFieldInExpr(v, objName, fieldName, toName), sp);
			case SBlock(b, sp):
				SBlock(substFieldInStmts(b, objName, fieldName, toName), sp);
			case SSwitch(subj, cases, def, sp):
				var rc:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (cs in cases) rc.push({pattern: cs.pattern, guard: cs.guard == null ? null : substFieldInExpr(cs.guard, objName, fieldName, toName), body: substFieldInStmts(cs.body, objName, fieldName, toName)});
				SSwitch(substFieldInExpr(subj, objName, fieldName, toName), rc, def == null ? null : substFieldInStmts(def, objName, fieldName, toName), sp);
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(t, substFieldInExpr(v, objName, fieldName, toName)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(substFieldInExpr(e, objName, fieldName, toName)));
			case _: s;
		};
	}

	static function substFieldInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		objName:String,
		fieldName:String,
		toName:String
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		switch (e.kind) {
			case EExt(RERef(m, inner)):
				return {kind: EExt(RERef(m, substFieldInExpr(inner, objName, fieldName, toName))), ty: e.ty, span: e.span};
			case _:
		}
		if (isFieldAccessMatch(e, objName, fieldName)) {
			return {kind: EIdent(toName), ty: e.ty, span: e.span};
		}
		var kind = switch (e.kind) {
			case EField(r, "length") if (isFieldAccessMatch(r, objName, fieldName)):
				var lenCall = CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent(toName), r.ty, r.span), "len"), []), CoreAst.int32Type(), e.span);
				ECast(lenCall, CoreAst.int32Type(), TCNumeric);
			case EField(r, n):
				EField(substFieldInExpr(r, objName, fieldName, toName), n);
			case ECall(target, args):
				var rt = switch (target) {
					case TCTMethod(r, m): TCTMethod(substFieldInExpr(r, objName, fieldName, toName), m);
					case TCTClosure(c): TCTClosure(substFieldInExpr(c, objName, fieldName, toName));
					case _: target;
				};
				var ra:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) ra.push(substFieldInExpr(a, objName, fieldName, toName));
				ECall(rt, ra);
			case EBinary(op, l, r): EBinary(op, substFieldInExpr(l, objName, fieldName, toName), substFieldInExpr(r, objName, fieldName, toName));
			case EUnary(op, x): EUnary(op, substFieldInExpr(x, objName, fieldName, toName));
			case ECast(x, ty, k): ECast(substFieldInExpr(x, objName, fieldName, toName), ty, k);
			case ECond(c, t, f): ECond(substFieldInExpr(c, objName, fieldName, toName), substFieldInExpr(t, objName, fieldName, toName), substFieldInExpr(f, objName, fieldName, toName));
			case EIndex(r, i): EIndex(substFieldInExpr(r, objName, fieldName, toName), substFieldInExpr(i, objName, fieldName, toName));
			case EArrayLit(elems):
				var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) re.push(substFieldInExpr(el, objName, fieldName, toName));
				EArrayLit(re);
			case ETupleLit(elems):
				var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) re.push(substFieldInExpr(el, objName, fieldName, toName));
				ETupleLit(re);
			case EExt(REClone(inner)): EExt(REClone(substFieldInExpr(inner, objName, fieldName, toName)));
			case EExt(RERef(m, inner)): EExt(RERef(m, substFieldInExpr(inner, objName, fieldName, toName)));
			case EExt(REIfExpr(c, t, f)): EExt(REIfExpr(substFieldInExpr(c, objName, fieldName, toName), substFieldInExpr(t, objName, fieldName, toName), substFieldInExpr(f, objName, fieldName, toName)));
			case EExt(REFormatMacro(fmt, fArgs)):
				var rf:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in fArgs) rf.push(substFieldInExpr(a, objName, fieldName, toName));
				EExt(REFormatMacro(fmt, rf));
			case EExt(REVecMacro(elems)):
				var re:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) re.push(substFieldInExpr(el, objName, fieldName, toName));
				EExt(REVecMacro(re));
			case EExt(REStructLit(n, fields, spread)):
				var rf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) rf.push({name: f.name, value: substFieldInExpr(f.value, objName, fieldName, toName)});
				EExt(REStructLit(n, rf, spread == null ? null : substFieldInExpr(spread, objName, fieldName, toName)));
			case EExt(REMatchArm(subj, arms)):
				var ra:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (a in arms) ra.push({pat: a.pat, guard: a.guard == null ? null : substFieldInExpr(a.guard, objName, fieldName, toName), value: substFieldInExpr(a.value, objName, fieldName, toName)});
				EExt(REMatchArm(substFieldInExpr(subj, objName, fieldName, toName), ra));
			case other: other;
		};
		return {kind: kind, ty: e.ty, span: e.span};
	}
}

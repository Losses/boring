package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef ParamSig = {
	ty:TType<RustTyExt>,
	isOptional:Bool
}

/**
 * Normalizes call sites across a lowered Rust program against collected
 * function/method/constructor signatures:
 *   1. Pads omitted trailing optional/nullable arguments (`E0061`).
 *   2. Wraps non-Option arguments passed to `Option<T>` parameters in `Some(...)` (`E0308`).
 *   3. Converts `Vec<T>` / `vec![...]` arguments passed to `Arc<[T]>` parameters (`E0308`).
 */
class RustCallNormalizePass {
	static var staticLazyConsts:Map<String, {name:String, ty:TType<RustTyExt>}> = new Map();
	static var staticMutexConsts:Map<String, {name:String, ty:TType<RustTyExt>}> = new Map();
	static var structFields:Map<String, Map<String, TType<RustTyExt>>> = new Map();
	static var currentStructName:Null<String> = null;
	static var localTypes:Map<String, TType<RustTyExt>> = new Map();
	static var narrowedLocals:Map<String, Bool> = new Map();

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var staticSigs = new Map<String, Array<ParamSig>>();
		var methodSigs = new Map<String, Array<ParamSig>>();
		staticLazyConsts = new Map();
		staticMutexConsts = new Map();
		structFields = new Map();
		for (f in prog.files) {
			for (d in f.decls) {
				collectDecl(d, staticSigs, methodSigs);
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

	static function sigOfParams(params:Array<TParam<RustTyExt>>):Array<ParamSig> {
		var out:Array<ParamSig> = [];
		for (p in params) {
			if (p.name == "self") continue;
			out.push({ty: p.ty, isOptional: p.isOptional});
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
				}
			case DExt(RDAttr(_, inner)):
				collectDecl(inner, staticSigs, methodSigs);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					if (m.isStatic) {
						staticSigs.set(typeName + "::" + m.name, sigOfParams(m.params));
					} else {
						methodSigs.set(typeName + "." + m.name, sigOfParams(m.params));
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
					}
				}
			case DInterface(idecl):
				for (m in idecl.methods) {
					var sig = sigOfParams(m.params);
					if (!methodSigs.exists(idecl.name + "." + m.name)) {
						methodSigs.set(idecl.name + "." + m.name, sig);
					}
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
				DExt(RDConstDecl(name, ty, rewriteExpr(value, staticSigs, methodSigs), vis));
			case DExt(RDStaticLazyLock(name, ty, init, mode, htt)):
				DExt(RDStaticLazyLock(name, ty, rewriteExpr(init, staticSigs, methodSigs), mode, htt));
			case _:
				d;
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
				if (rInit != null && ty != null) {
					switch (ty) {
						case TTyFloat(_, _):
							rInit = coerceValueToTarget(rInit, ty);
						case TTyNullable(optInner):
							if (!isAlreadyOptionExpr(rInit)) {
								var unwrapped = switch (rInit.kind) {
									case EExt(RERef(_, inner)): inner;
									case _: rInit;
								};
								var coerced = coerceValueToTarget(unwrapped, optInner);
								rInit = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), ty, rInit.span);
							}
						case _:
					}
				}
				if (ty != null) localTypes.set(n, ty);
				SLocal(n, ty, m, rInit, sp);
			case SAssign(t, op, v, sp):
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
				SAssign(rt, op, rv, sp);
			case SExpr(e, sp):
				SExpr(rewriteExpr(e, staticSigs, methodSigs), sp);
			case SIf(c, tb, eb, sp):
				var rCond = rewriteExpr(c, staticSigs, methodSigs);
				var rTb = rewriteStmts(tb, staticSigs, methodSigs);
				var rEb = eb == null ? null : rewriteStmts(eb, staticSigs, methodSigs);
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
					switch (currentRetTy) {
						case TTyFloat(_, _):
							rv = coerceValueToTarget(rv, currentRetTy);
						case TTyNullable(optInner):
							if (!isAlreadyOptionExpr(rv)) {
								var unwrapped = switch (rv.kind) {
									case EExt(RERef(_, inner)): inner;
									case _: rv;
								};
								var coerced = coerceValueToTarget(unwrapped, optInner);
								rv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), currentRetTy, rv.span);
							}
						case _:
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
					case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g == null ? null : rewriteExpr(g, staticSigs, methodSigs), rewriteStmts(b, staticSigs, methodSigs));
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

	static function isAlreadyOptionExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		switch (e.kind) {
			case EIdent(n) if (narrowedLocals.exists(n)):
				return false;
			case EExt(RERef(_, inner)):
				return isAlreadyOptionExpr(inner);
			case EIdent("None"):
				return true;
			case ECall(TCTFreeFunc("Some", _), _):
				return true;
			case ECall(TCTStaticMethod("Option", _), _):
				return true;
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

	static function coerceValueToTarget(
		a:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		targetTy:TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (targetTy) {
			case TTyArray(_, true):
				var isVec = switch (a.ty) {
					case TTyArray(_, false): true;
					case _: switch (a.kind) {
						case EArrayLit(_) | EExt(REVecMacro(_)): true;
						case _: false;
					};
				};
				if (isVec) {
					CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [a])), targetTy, a.span);
				} else {
					a;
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
						var innerCheck = switch (a.kind) {
							case ECall(TCTFreeFunc("Some", _), [sa]):
								var sc = coerceValueToTarget(sa, optInner);
								if (sc != sa) {
									CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [sc]), u.inner, a.span);
								} else {
									a;
								}
							case _: a;
						};
						a = innerCheck;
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
						var srcVec = isRefVec ? CoreAst.mkExpr(EExt(REClone(vecInner)), vecInner.ty, vecInner.span) : vecInner;
						var arcVal = CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [srcVec])), u.inner, a.span);
						a = u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, arcVal)), ps.ty, a.span) : arcVal;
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
					var alreadyRef = switch (coerced.kind) {
						case EExt(RERef(_, _)): true;
						case _: coerced.ty != null && unwrapRefType(coerced.ty).isRef;
					};
					var isNullish = switch (coerced.kind) {
						case ELit(TLNull) | EIdent("None"): true;
						case _: false;
					};
					if (u.isRef && !alreadyRef && !isNullish) {
						a = CoreAst.mkExpr(EExt(RERef(u.isMut, coerced)), ps.ty, a.span);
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
				var isOpt = ps.isOptional || switch (unwrapRefType(ps.ty).inner) {
					case TTyNullable(_): true;
					case _: false;
				};
				if (!isOpt) break;
				var defExpr = defaultExprForOptional(ps.ty, sp);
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
					EExt(REClone(CoreAst.mkExpr(EIdent(entry.name), entry.ty, sp)));
				} else {
					var mEntry = staticMutexConsts.get(modName.toUpperCase() + "_" + ident.toUpperCase());
					if (mEntry == null) {
						mEntry = staticMutexConsts.get(modName.toUpperCase() + "_IMPL__" + ident.toUpperCase());
					}
					if (mEntry != null) {
						EExt(REStaticMutexGet(mEntry.name));
					} else {
						e.kind;
					}
				}
			case ECall(target, args):
				var rArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) rArgs.push(rewriteExpr(a, staticSigs, methodSigs));
				var rTarget = switch (target) {
					case TCTMethod(recv, name): TCTMethod(rewriteExpr(recv, staticSigs, methodSigs), name);
					case TCTClosure(c): TCTClosure(rewriteExpr(c, staticSigs, methodSigs));
					case other: other;
				};
				var sig:Null<Array<ParamSig>> = switch (rTarget) {
					case TCTStaticMethod(cls, fn): staticSigs.get(cls + "::" + fn);
					case TCTNew(cls, _): staticSigs.get(cls + "::new");
					case TCTMethod(recv, fn):
						var rn = recv.ty == null ? null : switch (unwrapRefType(recv.ty).inner) {
							case TTyNamed(_, n, _): n;
							case _: null;
						};
						if (rn == null) {
							rn = switch (recv.kind) {
								case ECall(TCTNew(cls, _), _): cls;
								case EIdent(id) if (localTypes.exists(id)):
									switch (unwrapRefType(localTypes.get(id)).inner) {
										case TTyNamed(_, n, _): n;
										case _: null;
									}
								case EExt(REClone(inner)) | EExt(RERef(_, inner)):
									switch (inner.kind) {
										case ECall(TCTNew(cls, _), _): cls;
										case EIdent(id) if (localTypes.exists(id)):
											switch (unwrapRefType(localTypes.get(id)).inner) {
												case TTyNamed(_, n, _): n;
												case _: null;
											}
										case _: null;
									}
								case _: null;
							};
						}
						if (rn != null && !methodSigs.exists(rn + "." + fn) && staticSigs.exists(rn + "::" + fn)) {
							rTarget = TCTStaticMethod(rn, fn);
							staticSigs.get(rn + "::" + fn);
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
					case TCTStaticMethod(cls, "equals_float") if ((cls == "Test" || StringTools.endsWith(cls, "::Test")) && normArgs.length >= 2):
						var fTy:Null<TType<RustTyExt>> = null;
						for (na in normArgs) {
							if (na.ty != null) switch (na.ty) { case TTyFloat(_, _): fTy = na.ty; case _: }
							if (fTy != null) break;
						}
						if (fTy != null) {
							for (i in 0...normArgs.length) {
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
					if (gn != null) {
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
					var rhs = rewriteExpr(parts[guardIdx + 1], staticSigs, methodSigs);
					for (i in (guardIdx + 2)...parts.length) {
						rhs = CoreAst.mkExpr(
							EBinary(TBBoolAnd, rhs, rewriteExpr(parts[i], staticSigs, methodSigs)),
							CoreAst.scalarType(TSBool),
							sp
						);
					}
					narrowedLocals = prevN;
					localTypes = prevL;
					var refExpr = CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent(guardName), null, sp))), null, sp);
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
			case EBinary(op, l, r):
				var rl = rewriteExpr(l, staticSigs, methodSigs);
				var rr = rewriteExpr(r, staticSigs, methodSigs);
				if (op == TBEq || op == TBNotEq) {
					var lTy = switch (rl.kind) {
						case EIdent(n) if (localTypes.exists(n)): localTypes.get(n);
						case _: rl.ty;
					};
					var rTy = switch (rr.kind) {
						case EIdent(n) if (localTypes.exists(n)): localTypes.get(n);
						case _: rr.ty;
					};
					var lRef = switch (rl.kind) { case EExt(RERef(_, _)): true; case _: lTy != null && unwrapRefType(lTy).isRef; };
					var rRef = switch (rr.kind) { case EExt(RERef(_, _)): true; case _: rTy != null && unwrapRefType(rTy).isRef; };
					var rIsNull = switch (rr.kind) { case ELit(TLNull) | EIdent("None"): true; case _: false; };
					var lIsNull = switch (rl.kind) { case ELit(TLNull) | EIdent("None"): true; case _: false; };
					if (lRef && !rRef && !rIsNull && !lIsNull) {
						rr = CoreAst.mkExpr(EExt(RERef(false, rr)), lTy, rr.span);
					} else if (rRef && !lRef && !rIsNull && !lIsNull) {
						rl = CoreAst.mkExpr(EExt(RERef(false, rl)), rTy, rl.span);
					}
				}
				EBinary(op, rl, rr);
			case EUnary(op, x):
				EUnary(op, rewriteExpr(x, staticSigs, methodSigs));
			case ECast(x, ty, k):
				ECast(rewriteExpr(x, staticSigs, methodSigs), ty, k);
			case ECond(c, t, f):
				var rc = rewriteExpr(c, staticSigs, methodSigs);
				var rt = rewriteExpr(t, staticSigs, methodSigs);
				var rf = rewriteExpr(f, staticSigs, methodSigs);
				var tFloat = rt.ty != null && switch (rt.ty) { case TTyFloat(_, _): true; case _: false; };
				var fFloat = rf.ty != null && switch (rf.ty) { case TTyFloat(_, _): true; case _: false; };
				if (tFloat && !fFloat) rf = coerceValueToTarget(rf, rt.ty);
				else if (fFloat && !tFloat) rt = coerceValueToTarget(rt, rf.ty);
				ECond(rc, rt, rf);
			case EField(r, n):
				var rr = rewriteExpr(r, staticSigs, methodSigs);
				var clsName:Null<String> = rr.ty == null ? null : switch (unwrapRefType(rr.ty).inner) {
					case TTyNamed(_, tn, _): tn;
					case _: null;
				};
				if (clsName != null) {
					var fMap = structFields.get(clsName);
					if (fMap == null || !fMap.exists(n)) {
						var lKey = clsName.toUpperCase() + "_" + n.toUpperCase();
						var lEntry = staticLazyConsts.get(lKey);
						if (lEntry != null) {
							EExt(REClone(CoreAst.mkExpr(EIdent(lEntry.name), lEntry.ty, sp)));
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
				EIndex(rewriteExpr(r, staticSigs, methodSigs), rewriteExpr(i, staticSigs, methodSigs));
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
						var rt = rewriteExpr(t, staticSigs, methodSigs);
						var rf = rewriteExpr(f, staticSigs, methodSigs);
						var tFloat = rt.ty != null && switch (rt.ty) { case TTyFloat(_, _): true; case _: false; };
						var fFloat = rf.ty != null && switch (rf.ty) { case TTyFloat(_, _): true; case _: false; };
						if (tFloat && !fFloat) rf = coerceValueToTarget(rf, rt.ty);
						else if (fFloat && !tFloat) rt = coerceValueToTarget(rt, rf.ty);
						REIfExpr(rc, rt, rf);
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
}

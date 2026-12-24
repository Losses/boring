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
	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var staticSigs = new Map<String, Array<ParamSig>>();
		var methodSigs = new Map<String, Array<ParamSig>>();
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
				var ctor = sdecl.ctor == null ? null : rewriteFunc(sdecl.ctor, staticSigs, methodSigs);
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.methods) methods.push(rewriteFunc(m, staticSigs, methodSigs));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.staticMethods) staticMethods.push(rewriteFunc(m, staticSigs, methodSigs));
				var fields = rewriteFields(sdecl.fields, staticSigs, methodSigs);
				var statics = rewriteFields(sdecl.statics, staticSigs, methodSigs);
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
		return {
			name: f.name,
			ty: f.ty,
			visibility: f.visibility,
			mutability: f.mutability,
			isStatic: f.isStatic,
			init: f.init == null ? null : rewriteExpr(f.init, staticSigs, methodSigs),
			span: f.span
		};
	}

	static function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: rewriteStmts(fn.body, staticSigs, methodSigs),
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) out.push(rewriteStmt(s, staticSigs, methodSigs));
		return out;
	}

	static function rewriteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : rewriteExpr(init, staticSigs, methodSigs), sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteExpr(t, staticSigs, methodSigs), op, rewriteExpr(v, staticSigs, methodSigs), sp);
			case SExpr(e, sp):
				SExpr(rewriteExpr(e, staticSigs, methodSigs), sp);
			case SIf(c, tb, eb, sp):
				SIf(rewriteExpr(c, staticSigs, methodSigs), rewriteStmts(tb, staticSigs, methodSigs), eb == null ? null : rewriteStmts(eb, staticSigs, methodSigs), sp);
			case SWhile(c, b, sp):
				SWhile(rewriteExpr(c, staticSigs, methodSigs), rewriteStmts(b, staticSigs, methodSigs), sp);
			case SForIter(itN, it, b, sp):
				SForIter(itN, rewriteExpr(it, staticSigs, methodSigs), rewriteStmts(b, staticSigs, methodSigs), sp);
			case SForRange(itN, st, en, inc, b, sp):
				SForRange(itN, rewriteExpr(st, staticSigs, methodSigs), rewriteExpr(en, staticSigs, methodSigs), inc, rewriteStmts(b, staticSigs, methodSigs), sp);
			case SReturn(v, sp):
				SReturn(v == null ? null : rewriteExpr(v, staticSigs, methodSigs), sp);
			case SBlock(b, sp):
				SBlock(rewriteStmts(b, staticSigs, methodSigs), sp);
			case SThrow(v, sp):
				SThrow(rewriteExpr(v, staticSigs, methodSigs), sp);
			case SSwitch(subj, cases, def, sp):
				var rc:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (cs in cases) {
					rc.push({
						pattern: cs.pattern,
						guard: cs.guard == null ? null : rewriteExpr(cs.guard, staticSigs, methodSigs),
						body: rewriteStmts(cs.body, staticSigs, methodSigs)
					});
				}
				SSwitch(rewriteExpr(subj, staticSigs, methodSigs), rc, def == null ? null : rewriteStmts(def, staticSigs, methodSigs), sp);
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(p, v, eb): RSLetElse(p, rewriteExpr(v, staticSigs, methodSigs), rewriteStmts(eb, staticSigs, methodSigs));
					case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g == null ? null : rewriteExpr(g, staticSigs, methodSigs), rewriteStmts(b, staticSigs, methodSigs));
					case RSMutAssign(t, v): RSMutAssign(rewriteExpr(t, staticSigs, methodSigs), rewriteExpr(v, staticSigs, methodSigs));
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
		if (e.ty != null) {
			switch (e.ty) {
				case TTyNullable(_): return true;
				case _:
			}
		}
		return switch (e.kind) {
			case EIdent("None"): true;
			case ECall(TCTFreeFunc("Some", _), _): true;
			case ECall(TCTStaticMethod("Option", _), _): true;
			case EExt(RERef(_, inner)): isAlreadyOptionExpr(inner);
			case _: false;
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
					var isVec = switch (a.ty) {
						case TTyArray(_, false): true;
						case _: switch (a.kind) {
							case EArrayLit(_) | EExt(REVecMacro(_)): true;
							case _: false;
						};
					};
					if (isVec) {
						var arcVal = CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [a])), u.inner, a.span);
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
					if (coerced != a) {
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
		var kind = switch (e.kind) {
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
						if (rn != null && !methodSigs.exists(rn + "." + fn) && staticSigs.exists(rn + "::" + fn)) {
							rTarget = TCTStaticMethod(rn, fn);
							staticSigs.get(rn + "::" + fn);
						} else {
							rn != null ? methodSigs.get(rn + "." + fn) : null;
						}
					case _: null;
				};
				ECall(rTarget, normalizeArgs(rArgs, sig, sp));
			case EBinary(op, l, r):
				EBinary(op, rewriteExpr(l, staticSigs, methodSigs), rewriteExpr(r, staticSigs, methodSigs));
			case EUnary(op, x):
				EUnary(op, rewriteExpr(x, staticSigs, methodSigs));
			case ECast(x, ty, k):
				ECast(rewriteExpr(x, staticSigs, methodSigs), ty, k);
			case ECond(c, t, f):
				ECond(rewriteExpr(c, staticSigs, methodSigs), rewriteExpr(t, staticSigs, methodSigs), rewriteExpr(f, staticSigs, methodSigs));
			case EField(r, n):
				EField(rewriteExpr(r, staticSigs, methodSigs), n);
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
						var rf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (f in fields) rf.push({name: f.name, value: rewriteExpr(f.value, staticSigs, methodSigs)});
						REStructLit(n, rf, spread == null ? null : rewriteExpr(spread, staticSigs, methodSigs));
					case REStructEnumMatch(subj, arms):
						var ra:Array<RustStructEnumArm> = [];
						var isFloatMatch = e.ty != null && switch (e.ty) { case TTyFloat(_, _): true; case _: false; };
						for (a in arms) {
							var rv = rewriteExpr(a.value, staticSigs, methodSigs);
							if (isFloatMatch) rv = coerceValueToTarget(rv, e.ty);
							ra.push({
								enumName: a.enumName,
								variantName: a.variantName,
								fields: a.fields,
								isWildcard: a.isWildcard,
								value: rv
							});
						}
						REStructEnumMatch(rewriteExpr(subj, staticSigs, methodSigs), ra);
					case REMatchArm(subj, arms):
						var ra:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						var isFloatMatch = e.ty != null && switch (e.ty) { case TTyFloat(_, _): true; case _: false; };
						for (a in arms) {
							var rv = rewriteExpr(a.value, staticSigs, methodSigs);
							if (isFloatMatch) rv = coerceValueToTarget(rv, e.ty);
							ra.push({
								pat: a.pat,
								guard: a.guard == null ? null : rewriteExpr(a.guard, staticSigs, methodSigs),
								value: rv
							});
						}
						REMatchArm(rewriteExpr(subj, staticSigs, methodSigs), ra);
					case REIfExpr(c, t, f):
						REIfExpr(rewriteExpr(c, staticSigs, methodSigs), rewriteExpr(t, staticSigs, methodSigs), rewriteExpr(f, staticSigs, methodSigs));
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
					case REStaticMutexSet(n, v): REStaticMutexSet(n, rewriteExpr(v, staticSigs, methodSigs));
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

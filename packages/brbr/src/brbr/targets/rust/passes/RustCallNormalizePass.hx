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
	public var threadLocalStatics:Map<String, Bool> = new Map();
	public var threadLocalDirectRcStatics:Map<String, Bool> = new Map();
	public var lazyLockStatics:Map<String, Bool> = new Map();
	var staticLazyConsts:Map<String, {name:String, ty:TType<RustTyExt>}> = new Map();
	var staticMutexConsts:Map<String, {name:String, ty:TType<RustTyExt>}> = new Map();
	var promotedMutexStatics:Map<String, Bool> = new Map();
	var structFields:Map<String, Map<String, TType<RustTyExt>>> = new Map();
	var mutSelfMethods:Map<String, Bool> = new Map();
	var currentStructName:Null<String> = null;
	var localTypes:Map<String, TType<RustTyExt>> = new Map();
	var coalescedParamDefaults:Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>> = new Map();
	var narrowedLocals:Map<String, Bool> = new Map();

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustCallNormalizePass();
		if (state != null) {
			pass.threadLocalStatics = state.threadLocalStatics;
			pass.threadLocalDirectRcStatics = state.threadLocalDirectRcStatics;
			pass.lazyLockStatics = state.lazyLockStatics;
		}
		var res = pass.runImpl(prog);
		if (state != null) {
			state.threadLocalStatics = pass.threadLocalStatics;
			state.threadLocalDirectRcStatics = pass.threadLocalDirectRcStatics;
			state.lazyLockStatics = pass.lazyLockStatics;
		}
		return res;
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var staticSigs = new Map<String, Array<ParamSig>>();
		var methodSigs = new Map<String, Array<ParamSig>>();
		threadLocalStatics = new Map();
		threadLocalDirectRcStatics = new Map();
		lazyLockStatics = new Map();
		staticLazyConsts = new Map();
		staticMutexConsts = new Map();
		promotedMutexStatics = new Map();
		structFields = new Map();
		mutSelfMethods = new Map();
		for (f in prog.files) {
			for (d in f.decls) {
				collectDecl(d, staticSigs, methodSigs);
			}
		}
		promoteMutatedStaticCollections(prog);
		var nonSendStructs = computeNonSendStructs();
		for (k in staticLazyConsts.keys()) {
			var e = staticLazyConsts.get(k);
			if (isTypeNonSend(e.ty, nonSendStructs)) {
				threadLocalStatics.set(e.name, true);
				switch (e.ty) {
					case TTyExt(RTRcRefCell(_)):
						threadLocalDirectRcStatics.set(e.name, true);
					case _:
				}
			} else {
				lazyLockStatics.set(e.name, true);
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

	function isMutSelfFunc(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Bool {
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

	function sigOfParams(params:Array<TParam<RustTyExt>>):Array<ParamSig> {
		var out:Array<ParamSig> = [];
		for (p in params) {
			if (p.name == "self") continue;
			out.push({ty: p.ty, isOptional: p.isOptional, defaultExpr: p.defaultExpr});
		}
		return out;
	}

	function collectDecl(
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
			case DFunc(fn):
				staticSigs.set("::" + fn.name, sigOfParams(fn.params));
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
			case DExt(RDStaticLazyLock(name, ty, _, mode, _)) if (mode == RSMThreadAffine):
				staticMutexConsts.set(name.toUpperCase(), {name: name, ty: ty});
				threadLocalStatics.set(name, true);
				switch (ty) {
					case TTyExt(RTRcRefCell(_)):
						threadLocalDirectRcStatics.set(name, true);
					case _:
				}
			case _:
		}
	}

	function rewriteDecl(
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
				var effMode = threadLocalStatics.exists(name)
					? RSMThreadAffine
					: (promotedMutexStatics.exists(name) ? RSMThreadSafeShared : mode);
				DExt(RDStaticLazyLock(name, ty, ri, effMode, htt));
			case _:
				d;
		};
	}

	function computeNonSendStructs():Map<String, Bool> {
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

	function isTypeNonSend(ty:Null<TType<RustTyExt>>, nonSendStructs:Map<String, Bool>):Bool {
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

	function rewriteFields(
		fields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):Array<TField<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in fields) out.push(rewriteField(f, staticSigs, methodSigs));
		return out;
	}

	function rewriteField(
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

	var currentRetTy:Null<TType<RustTyExt>> = null;

	function rewriteFunc(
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

	function extractOptionGuardIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, methodName:String):Null<String> {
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

	function collectOrDisjuncts(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		switch (e.kind) {
			case EBinary(TBBoolOr, l, r):
				collectOrDisjuncts(l, out);
				collectOrDisjuncts(r, out);
			case _:
				out.push(e);
		}
	}

	function collectIsNoneOrChain(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Bool {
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

	function collectAndConjuncts(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		switch (e.kind) {
			case EBinary(TBBoolAnd, l, r):
				collectAndConjuncts(l, out);
				collectAndConjuncts(r, out);
			case _:
				out.push(e);
		}
	}

	function markNarrowed(n:String):Void {
		narrowedLocals.set(n, true);
		if (localTypes.exists(n)) {
			switch (localTypes.get(n)) {
				case TTyNullable(inner): localTypes.set(n, inner);
				case TTyExt(RTRef(_, _, TTyNullable(inner))): localTypes.set(n, inner);
				case _:
			}
		}
	}

	function isOptionLocal(n:String):Bool {
		if (narrowedLocals.exists(n)) return false;
		if (!localTypes.exists(n)) return true;
		return switch (unwrapRefType(localTypes.get(n)).inner) {
			case TTyNullable(_): true;
			case _: false;
		};
	}

	function copyMapExpr(m:Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>> = new Map();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	function recordCoalescedParamDefault(e:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		if (e == null) return;
		switch (e.kind) {
			case EExt(REMatchArm(subj, arms)) if (arms.length == 2 && arms[0].guard == null && arms[1].guard == null):
				var pName:Null<String> = switch (subj.kind) {
					case EIdent(n): n;
					case EExt(REClone({kind: EIdent(n)})): n;
					case _: null;
				};
				if (pName == null || !localTypes.exists(pName)) return;
				var isOpt = switch (unwrapRefType(localTypes.get(pName)).inner) {
					case TTyNullable(_): true;
					case _: false;
				};
				if (!isOpt) return;
				switch ([arms[0].pat, arms[0].value.kind, arms[1].pat]) {
					case [PEnum(_, "Some", [PBind(bn, _)]), EIdent(vn), PWildcard | PEnum(_, "None", [])] if (bn == vn):
						coalescedParamDefaults.set(pName, arms[1].value);
					case _:
				}
			case _:
		}
	}

	function copyMapBool(m:Map<String, Bool>):Map<String, Bool> {
		var out = new Map<String, Bool>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	function copyMapTy(m:Map<String, TType<RustTyExt>>):Map<String, TType<RustTyExt>> {
		var out = new Map<String, TType<RustTyExt>>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	function extractPatternBindings(p:TPattern<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Void {
		switch (p) {
			case PBind(n, _): out.push(n);
			case PEnum(_, _, args): for (a in args) extractPatternBindings(a, out);
			case PRecord(fields): for (f in fields) extractPatternBindings(f.pattern, out);
			case POr(patterns): for (pt in patterns) extractPatternBindings(pt, out);
			case _:
		}
	}

	function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var prevNarrowed = narrowedLocals;
		var prevLocalTypes = localTypes;
		var prevCoalesced = coalescedParamDefaults;
		narrowedLocals = copyMapBool(narrowedLocals);
		localTypes = copyMapTy(localTypes);
		coalescedParamDefaults = copyMapExpr(coalescedParamDefaults);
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
						var allOpt = true;
						for (gn in noneNames) {
							if (localTypes.exists(gn) && !switch (unwrapRefType(localTypes.get(gn)).inner) { case TTyNullable(_): true; case _: false; }) {
								allOpt = false;
								break;
							}
						}
						if (allOpt) {
							var rTb = rewriteStmts(tb, staticSigs, methodSigs);
							for (gn in noneNames) {
								var initExpr = CoreAst.mkExpr(EIdent(gn), null, sp);
								if (localTypes.exists(gn) && unwrapRefType(localTypes.get(gn)).isRef) {
									initExpr = CoreAst.mkExpr(EExt(REClone(initExpr)), null, sp);
								}
								out.push(SExt(RSLetElse(PEnum("Option", "Some", [PBind(gn, false)]), initExpr, rTb)));
								markNarrowed(gn);
							}
							continue;
						} else {
							continue;
						}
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
									var isOpt = !localTypes.exists(gn) || switch (unwrapRefType(localTypes.get(gn)).inner) {
										case TTyNullable(_): true;
										case _: false;
									};
									if (isOpt) {
										var initExpr = CoreAst.mkExpr(EIdent(gn), null, sp);
										if (localTypes.exists(gn) && unwrapRefType(localTypes.get(gn)).isRef) {
											initExpr = CoreAst.mkExpr(EExt(REClone(initExpr)), null, sp);
										}
										out.push(SExt(RSLetElse(PEnum("Option", "Some", [PBind(gn, false)]), initExpr, rTb)));
										markNarrowed(gn);
									}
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
		narrowedLocals = prevNarrowed;
		localTypes = prevLocalTypes;
		coalescedParamDefaults = prevCoalesced;
		return out;
	}

	function rewriteStmt(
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
				recordCoalescedParamDefault(rInit);
				if (rInit != null && effTy != null) {
					switch (effTy) {
						case TTyFloat(_, _) | TTyArray(_, _) | TTyScalar(TSString) | TTyExt(RTRcRefCell(_)) | TTyNamed(_, _, _):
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
									case ECond(_, _, _) | EExt(REIfExpr(_, _, _)) | EExt(REMatchArm(_, _)) | EExt(REStructEnumMatch(_, _)) | EBlockExpr(_, _):
										rInit = coerceValueToTarget(rInit, effTy);
									case _:
										var unwrapped = switch (rInit.kind) {
											case EExt(RERef(_, inner)): inner;
											case _: rInit;
										};
										var coerced = coerceValueToTarget(unwrapped, optInner);
										rInit = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), effTy, rInit.span);
								}
							} else {
								var initEffOpt = effectiveTypeOfExpr(rInit);
								var optInnerIsRc = switch (optInner) { case TTyExt(RTRcRefCell(_)): true; case _: false; };
								if (!optInnerIsRc && initEffOpt != null && switch (unwrapRefType(initEffOpt).inner) {
									case TTyNullable(TTyExt(RTRcRefCell(_))): true;
									case _: false;
								}) {
									var rcBind = CoreAst.mkExpr(EIdent("__opt_rc"), null, sp);
									var borrowed = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(ECall(TCTMethod(rcBind, "borrow"), []), optInner, sp))), optInner, sp);
									rInit = CoreAst.mkExpr(EExt(REMatchArm(rInit, [
										{pat: PEnum("Option", "Some", [PBind("__opt_rc", false)]), guard: null, value: CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [borrowed]), effTy, sp)},
										{pat: PEnum("Option", "None", []), guard: null, value: CoreAst.mkExpr(EIdent("None"), effTy, sp)}
									])), effTy, sp);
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
				if (effTy != null) {
					localTypes.set(n, effTy);
				} else if (m == TMLet || m == TMConst) {
					var untypedRoot = extractRootIdent(rInit);
					if (untypedRoot != null && (narrowedLocals.exists(untypedRoot) || StringTools.startsWith(untypedRoot, "__opt_"))) {
						markNarrowed(n);
					}
				}
				SLocal(n, effTy, m, rInit, sp);
			case SAssign(t, op, v, sp):
				var rt = rewriteExpr(t, staticSigs, methodSigs);
				var rv = rewriteExpr(v, staticSigs, methodSigs);
				var targetTy:Null<TType<RustTyExt>> = switch (rt.kind) {
					case EIdent(n) if (localTypes.exists(n)): localTypes.get(n);
					case EField(_, _) | EIndex(_, _): effectiveTypeOfExpr(rt);
					case _: null;
				};
				if (targetTy != null) {
					switch (targetTy) {
						case TTyFloat(_, _) | TTyArray(_, _) | TTyScalar(TSString) | TTyExt(RTRcRefCell(_)):
							rv = coerceValueToTarget(rv, targetTy);
						case TTyNamed(_, targetSn, _):
							switch (rv.kind) {
								case EExt(REStructLit(sn, _, _)) if (sn != targetSn && (StringTools.startsWith(sn, "AnonStruct_") || !StringTools.startsWith(targetSn, "AnonStruct_"))):
									rv = coerceElemToTarget(rv, targetTy);
								case EBlockExpr(_, _):
									rv = coerceValueToTarget(rv, targetTy);
								case _:
									var rvRaw = switch (rv.kind) { case EExt(REClone(i)) | EExt(RERef(_, i)): i; case _: rv; };
									var rvTy = rvRaw.ty != null ? rvRaw.ty : effectiveTypeOfExpr(rv);
									if (rvTy != null) {
										switch (unwrapRefType(rvTy).inner) {
											case TTyNullable(optIn) if (!isNarrowedIdent(rv)):
												rv = unwrapOptionExpr(rv, optIn, rv.span);
											case _:
										}
									}
							}
						case TTyNullable(optInner):
							if (!isAlreadyOptionExpr(rv)) {
								switch (rv.kind) {
									case ECond(_, _, _) | EExt(REIfExpr(_, _, _)) | EExt(REMatchArm(_, _)) | EExt(REStructEnumMatch(_, _)):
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
							if (switch (rt.kind) { case EIndex(_, _): true; case _: false; }) {
								var rvEff = effectiveTypeOfExpr(rv);
								if (rvEff != null && !isNarrowedIdent(rv)) {
									switch (unwrapRefType(rvEff).inner) {
										case TTyNullable(optIn):
											rv = unwrapOptionExpr(rv, optIn, rv.span);
										case _:
									}
								}
							}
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
				if (someGuardName != null && stmtsAssignToIdent(tb, someGuardName)) {
					var matchSubj = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(someGuardName), null, sp))), null, sp);
					var useBind = "__opt_" + someGuardName;
					var adjTb = substReadIdentInStmts(tb, someGuardName, useBind);
					var prevN = narrowedLocals;
					var prevL = localTypes;
					narrowedLocals = copyMapBool(narrowedLocals);
					localTypes = copyMapTy(localTypes);
					markNarrowed(useBind);
					var rAdjTb = rewriteStmts(adjTb, staticSigs, methodSigs);
					narrowedLocals = prevN;
					localTypes = prevL;
					var rEbAssign:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
					if (eb != null) {
						var prevN2 = narrowedLocals;
						var prevL2 = localTypes;
						narrowedLocals = copyMapBool(narrowedLocals);
						localTypes = copyMapTy(localTypes);
						if (noneGuardName != null) markNarrowed(noneGuardName);
						rEbAssign = rewriteStmts(eb, staticSigs, methodSigs);
						narrowedLocals = prevN2;
						localTypes = prevL2;
					}
					return SSwitch(
						matchSubj,
						[{pattern: PEnum("Option", "Some", [PBind(useBind, false)]), guard: null, body: rAdjTb}],
						rEbAssign,
						sp
					);
				}
				var rTb:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>;
				{
					var prevN = narrowedLocals;
					var prevL = localTypes;
					narrowedLocals = copyMapBool(narrowedLocals);
					localTypes = copyMapTy(localTypes);
					if (someGuardName != null) markNarrowed(someGuardName);
					rTb = rewriteStmts(tb, staticSigs, methodSigs);
					narrowedLocals = prevN;
					localTypes = prevL;
				}
				var rEb:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
				if (eb != null) {
					var prevN = narrowedLocals;
					var prevL = localTypes;
					narrowedLocals = copyMapBool(narrowedLocals);
					localTypes = copyMapTy(localTypes);
					if (noneGuardName != null) markNarrowed(noneGuardName);
					rEb = rewriteStmts(eb, staticSigs, methodSigs);
					narrowedLocals = prevN;
					localTypes = prevL;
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
						if (localTypes.exists(guardName) && !switch (unwrapRefType(localTypes.get(guardName)).inner) { case TTyNullable(_): true; case _: false; }) {
							return SBlock([], sp);
						}
						var initExpr = CoreAst.mkExpr(EIdent(guardName), null, sp);
						if (localTypes.exists(guardName) && unwrapRefType(localTypes.get(guardName)).isRef) {
							initExpr = CoreAst.mkExpr(EExt(REClone(initExpr)), null, sp);
						}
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
						case TTyFloat(_, _) | TTyArray(_, _) | TTyNamed(_, _, _):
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
									case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], ccArgs)):
										rv = CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_char_code_at_opt"], ccArgs)), currentRetTy, rv.span);
									case ECond(_, _, _) | EExt(REIfExpr(_, _, _)) | EExt(REMatchArm(_, _)) | EExt(REStructEnumMatch(_, _)) | EBlockExpr(_, _):
										rv = coerceValueToTarget(rv, currentRetTy);
									case _:
										var unwrapped = switch (rv.kind) {
											case EExt(RERef(_, inner)): inner;
											case _: rv;
										};
										var coerced = coerceValueToTarget(unwrapped, optInner);
										rv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerced]), currentRetTy, rv.span);
								}
							} else {
								switch (rv.kind) {
									case ECall(TCTFreeFunc("Some", _), _):
										rv = coerceValueToTarget(rv, currentRetTy);
									case _:
								}
								var rvEffOpt = effectiveTypeOfExpr(rv);
								var optInnerIsRc = switch (optInner) { case TTyExt(RTRcRefCell(_)): true; case _: false; };
								if (!optInnerIsRc && rvEffOpt != null && switch (unwrapRefType(rvEffOpt).inner) {
									case TTyNullable(TTyExt(RTRcRefCell(_))): true;
									case _: false;
								}) {
									var rcBind = CoreAst.mkExpr(EIdent("__opt_rc"), null, sp);
									var borrowed = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(ECall(TCTMethod(rcBind, "borrow"), []), optInner, sp))), optInner, sp);
									rv = CoreAst.mkExpr(EExt(REMatchArm(rv, [
										{pat: PEnum("Option", "Some", [PBind("__opt_rc", false)]), guard: null, value: CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [borrowed]), currentRetTy, sp)},
										{pat: PEnum("Option", "None", []), guard: null, value: CoreAst.mkExpr(EIdent("None"), currentRetTy, sp)}
									])), currentRetTy, sp);
								}
							}
						case TTyResult(okTy, _):
							switch (okTy) {
								case TTyNullable(_) | TTyArray(_, _) | TTyNamed(_, _, _) | TTyExt(RTRcRefCell(_)):
									switch (rv.kind) {
										case ECall(TCTFreeFunc("Ok", ta), [okArg]):
											var cOk = coerceValueToTarget(okArg, okTy);
											if (cOk != okArg) rv = CoreAst.mkExpr(ECall(TCTFreeFunc("Ok", ta), [cOk]), currentRetTy, rv.span);
										case ECall(TCTStaticMethod("Result", "Ok"), [okArg]):
											var cOk = coerceValueToTarget(okArg, okTy);
											if (cOk != okArg) rv = CoreAst.mkExpr(ECall(TCTStaticMethod("Result", "Ok"), [cOk]), currentRetTy, rv.span);
										case EExt(REStructEnumMatch(_, _)) | EBlockExpr(_, _):
											rv = coerceValueToTarget(rv, currentRetTy);
										case _:
									}
								case _:
							}
						case _:
							var isOptOrEff = function(x:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
								if (isAlreadyOptionExpr(x)) return true;
								switch (x.kind) {
									case EIdent(nm) if (localTypes.exists(nm)):
										switch (unwrapRefType(localTypes.get(nm)).inner) {
											case TTyNullable(_): return true;
											case _:
										}
									case _:
								}
								var xt = effectiveTypeOfExpr(x);
								return xt != null && switch (unwrapRefType(xt).inner) { case TTyNullable(_): true; case _: false; };
							};
							var syncLocalNonNullTy = function(x:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
								return switch (x.kind) {
									case EIdent(nm) if (localTypes.exists(nm)):
										var lt = localTypes.get(nm);
										var ltIsOpt = lt != null && switch (unwrapRefType(lt).inner) { case TTyNullable(_): true; case _: false; };
										var xtIsOpt = x.ty != null && switch (x.ty) { case TTyNullable(_): true; case _: false; };
										if (!ltIsOpt && xtIsOpt) CoreAst.mkExpr(x.kind, lt, x.span) else x;
									case _: x;
								};
							};
							switch (rv.kind) {
								case ECond(c, t, f):
									var nt = syncLocalNonNullTy(switch (t.kind) { case ECall(TCTFreeFunc("Some", _), [si]): si; case _: t; });
									var nf = syncLocalNonNullTy(switch (f.kind) { case ECall(TCTFreeFunc("Some", _), [si]): si; case _: f; });
									if (nt != t || nf != f) {
										rv = CoreAst.mkExpr(ECond(c, nt, nf), rv.ty, rv.span);
									}
								case EExt(REIfExpr(c, t, f)):
									var nt = syncLocalNonNullTy(switch (t.kind) { case ECall(TCTFreeFunc("Some", _), [si]): si; case _: t; });
									var nf = f == null ? null : syncLocalNonNullTy(switch (f.kind) { case ECall(TCTFreeFunc("Some", _), [si]): si; case _: f; });
									if (nf != null && (nt != t || nf != f)) {
										rv = CoreAst.mkExpr(EExt(REIfExpr(c, nt, nf)), rv.ty, rv.span);
									}
								case _:
							}
							var rvEffTy = effectiveTypeOfExpr(rv);
							var unwrappedRet = false;
							if (rvEffTy != null && !isNarrowedIdent(rv)) {
								switch (unwrapRefType(rvEffTy).inner) {
									case TTyNullable(optIn):
										rv = unwrapOptionExpr(rv, optIn, rv.span);
										unwrappedRet = true;
									case _:
								}
							}
							if (!unwrappedRet) {
								switch (rv.kind) {
									case ECond(c, t, f):
										if (isOptOrEff(t) || isOptOrEff(f)) {
											rv = unwrapOptionExpr(rv, currentRetTy, rv.span);
										}
									case EExt(REIfExpr(c, t, f)):
										if (f != null && (isOptOrEff(t) || isOptOrEff(f))) {
											rv = unwrapOptionExpr(rv, currentRetTy, rv.span);
										}
									case _:
								}
							}
							switch (currentRetTy) {
								case TTyNamed(_, _, _):
									rv = coerceValueToTarget(rv, currentRetTy);
								case _:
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
									case TTyNullable(_):
										rv = coerceValueToTarget(rv, lty);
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
					case RSRecFn(rn, rp, rr, rb):
						RSRecFn(rn, rp, rr, rewriteStmts(rb, staticSigs, methodSigs));
				});
			case _: s;
		};
	}

	function unwrapRefType(ty:TType<RustTyExt>):{isRef:Bool, isMut:Bool, inner:TType<RustTyExt>} {
		return switch (ty) {
			case TTyExt(RTRef(isMut, _, inner)): {isRef: true, isMut: isMut, inner: inner};
			case _: {isRef: false, isMut: false, inner: ty};
		};
	}

	function lowerDefaultExpr(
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

	function defaultExprForOptional(ty:TType<RustTyExt>, sp:bir.IrAst.IrSpan):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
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

	function isNarrowedIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(n): narrowedLocals.exists(n) || StringTools.startsWith(n, "__opt_");
			case EExt(REClone(inner)) | EExt(RERef(_, inner)): isNarrowedIdent(inner);
			case _: false;
		};
	}

	function effectiveTypeOfExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TType<RustTyExt>> {
		return switch (e.kind) {
			case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _))
				| EExt(REPathCall(["crate", "runtime", "u_string", "UString", "at"], _))
				| ECall(TCTStaticMethod("UString", "at"), _):
				TTyScalar(TSInt32);
			case ECall(TCTMethod(_, "round" | "floor" | "ceil" | "abs" | "sqrt" | "sin" | "cos" | "tan" | "asin" | "acos" | "atan" | "exp" | "ln" | "powf"), []):
				e.ty != null ? e.ty : TTyFloat(64, bir.IrTypes.FloatRole.FRNone);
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

	function unwrapOptionExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		innerTy:TType<RustTyExt>,
		sp:bir.IrAst.IrSpan
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var clonedSubj = switch (expr.kind) {
			case EExt(REClone(_)): expr;
			case _: CoreAst.mkExpr(EExt(REClone(expr)), TTyNullable(innerTy), sp);
		};
		var panicExpr = switch (innerTy) {
			case TTyScalar(TSString):
				CoreAst.mkExpr(EExt(REPathCall(["String", "new"], [])), innerTy, sp);
			case TTyFloat(bits, _):
				CoreAst.mkExpr(ELit(TLFloat("0.0", bits)), innerTy, sp);
			case _:
				CoreAst.mkExpr(
					EExt(REPathCall(["panic!"], [CoreAst.mkExpr(ELit(TLString("unexpected None")), TTyScalar(TSString), sp)])),
					innerTy,
					sp
				);
		};
		return CoreAst.mkExpr(EExt(REMatchArm(clonedSubj, [
			{pat: PEnum("Option", "Some", [PBind("__opt_val", false)]), guard: null, value: CoreAst.mkExpr(EIdent("__opt_val"), innerTy, sp)},
			{pat: PWildcard, guard: null, value: panicExpr}
		])), innerTy, sp);
	}

	function isAlreadyOptionExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		switch (e.kind) {
			case EExt(REPathCall(["crate", "boring_rt", "str_char_code_at"], _))
				| EExt(REPathCall(["crate", "runtime", "u_string", "UString", "at"], _))
				| ECall(TCTStaticMethod("UString", "at"), _):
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
			case ECall(TCTStaticMethod("Option", _), _)
				| ECall(TCTStaticMethod("Type", "create_enum"), _)
				| ECall(TCTStaticMethod("EnumRecord", "from_name"), _):
				return true;
			case EExt(REPathCall(segs, _)) if (segs.length >= 2 && segs[segs.length - 2] == "EnumRecord" && segs[segs.length - 1] == "from_name"):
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
					case SBlock(innerStmts, _):
						innerStmts.length > 0 && switch (innerStmts[innerStmts.length - 1]) {
							case SExpr(lastE, _): isAlreadyOptionExpr(lastE);
							case _: false;
						};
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
			case EField(_, _):
				var fEff = effectiveTypeOfExpr(e);
				return fEff != null && switch (unwrapRefType(fEff).inner) {
					case TTyNullable(_): true;
					case _: false;
				};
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

	function isDivergingExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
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

	function inferFloatType(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TType<RustTyExt>> {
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

	function coerceStructFields(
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
						switch (fv.kind) {
							case ECall(TCTFreeFunc("Some", _), [someInner]):
								fv = someInner;
							case _:
						}
				}
			}
			rf.push({name: f.name, value: fv});
		}
		return rf;
	}

	function coerceElemToTarget(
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
			case TTyResult(okTy, _):
				return switch (el.kind) {
					case ECall(TCTFreeFunc("Ok", mod), args) if (args.length == 1):
						CoreAst.mkExpr(ECall(TCTFreeFunc("Ok", mod), [coerceElemToTarget(args[0], okTy)]), elemTy, el.span);
					case EExt(REPathCall(segs, args)) if (args.length == 1 && segs.length > 0 && segs[segs.length - 1] == "Ok"):
						CoreAst.mkExpr(EExt(REPathCall(segs, [coerceElemToTarget(args[0], okTy)])), elemTy, el.span);
					case _: el;
				};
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

	function coerceValueToTarget(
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
							var prevN = narrowedLocals;
							switch (arm.pat) {
								case PEnum(_, "Ok" | "Some", pArgs):
									var bn:Array<String> = [];
									for (pa in pArgs) extractPatternBindings(pa, bn);
									if (bn.length > 0) {
										narrowedLocals = copyMapBool(narrowedLocals);
										for (b in bn) narrowedLocals.set(b, true);
									}
								case _:
							}
							var rv = isDivergingExpr(arm.value) ? arm.value : coerceValueToTarget(arm.value, targetTy);
							narrowedLocals = prevN;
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
					var cTy = effectiveTypeOfExpr(coercedArr);
					var isVecOrSlice = switch (cTy) {
						case TTyArray(_, false) | TTyExt(RTSlice(_, _)): true;
						case _: switch (coercedArr.kind) {
							case EArrayLit(_) | EExt(REVecMacro(_)) | EExt(RESliceLit(_)): true;
							case _: false;
						};
					};
					if (isVecOrSlice) {
						CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [coercedArr])), targetTy, a.span);
					} else {
						coercedArr;
					}
				} else {
					var cTy = effectiveTypeOfExpr(coercedArr);
					var isSlice = switch (cTy) {
						case TTyExt(RTSlice(_, _)): true;
						case _: switch (coercedArr.kind) {
							case EExt(RESliceLit(_)): true;
							case _: false;
						};
					};
					if (isSlice) {
						CoreAst.mkExpr(ECall(TCTMethod(coercedArr, "to_vec"), []), targetTy, a.span);
					} else {
						coercedArr;
					}
				}
			case TTyScalar(TSBytes):
				if (isDivergingExpr(a)) {
					return a;
				}
				var cTy = effectiveTypeOfExpr(a);
				var isSlice = switch (cTy) {
					case TTyExt(RTSlice(_, _)): true;
					case _: switch (a.kind) {
						case EExt(RESliceLit(_)): true;
						case _: false;
					};
				};
				if (isSlice) {
					CoreAst.mkExpr(ECall(TCTMethod(a, "to_vec"), []), targetTy, a.span);
				} else {
					a;
				}
			case TTyExt(RTSlice(false, sliceElemTy)):
				if (isDivergingExpr(a)) {
					return a;
				}
				var sliceElemIsOpt = switch (unwrapRefType(sliceElemTy).inner) {
					case TTyNullable(_): true;
					case _: false;
				};
				var sliceArr = switch (a.kind) {
					case EExt(REVecMacro(elems)):
						var ce:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) {
							var cel = coerceElemToTarget(el, sliceElemTy);
							if (!sliceElemIsOpt && !isNarrowedIdent(cel)) {
								var elTy = effectiveTypeOfExpr(cel);
								if (elTy != null) switch (unwrapRefType(elTy).inner) {
									case TTyNullable(optIn): cel = unwrapOptionExpr(cel, optIn, cel.span);
									case _:
								}
							}
							ce.push(cel);
						}
						CoreAst.mkExpr(EExt(REVecMacro(ce)), TTyArray(sliceElemTy, false), a.span);
					case EArrayLit(elems):
						var ce:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) {
							var cel = coerceElemToTarget(el, sliceElemTy);
							if (!sliceElemIsOpt && !isNarrowedIdent(cel)) {
								var elTy = effectiveTypeOfExpr(cel);
								if (elTy != null) switch (unwrapRefType(elTy).inner) {
									case TTyNullable(optIn): cel = unwrapOptionExpr(cel, optIn, cel.span);
									case _:
								}
							}
							ce.push(cel);
						}
						CoreAst.mkExpr(EArrayLit(ce), TTyArray(sliceElemTy, false), a.span);
					case EExt(RERef(false, inner)):
						switch (inner.kind) {
							case EExt(REVecMacro(elems)):
								var ce:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
								var changed = false;
								for (el in elems) {
									var cel = coerceElemToTarget(el, sliceElemTy);
									if (!sliceElemIsOpt && !isNarrowedIdent(cel)) {
										var elTy = effectiveTypeOfExpr(cel);
										if (elTy != null) switch (unwrapRefType(elTy).inner) {
											case TTyNullable(optIn): cel = unwrapOptionExpr(cel, optIn, cel.span);
											case _:
										}
									}
									if (cel != el) changed = true;
									ce.push(cel);
								}
								changed ? CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EExt(REVecMacro(ce)), TTyArray(sliceElemTy, false), inner.span))), targetTy, a.span) : a;
							case _:
								a;
						}
					case _:
						a;
				};
				var aTySlice = effectiveTypeOfExpr(sliceArr);
				var alreadySliceOrRef = switch (aTySlice) {
					case TTyExt(RTSlice(_, _)) | TTyExt(RTRef(_, _, _)): true;
					case _: switch (sliceArr.kind) {
						case EExt(RERef(_, _)) | EExt(RESliceLit(_)): true;
						case _: false;
					};
				};
				if (alreadySliceOrRef) {
					sliceArr;
				} else {
					var unwrapped = switch (sliceArr.kind) {
						case EExt(REClone(inner)): inner;
						case _: sliceArr;
					};
					CoreAst.mkExpr(EExt(RERef(false, unwrapped)), targetTy, a.span);
				}
			case TTyExt(RTRcRefCell(_)):
				if (isDivergingExpr(a)) {
					return a;
				}
				switch (a.kind) {
					case EExt(RERcRefCellNew(inner)):
						switch (inner.kind) {
							case ECond(_, _, _) | EExt(REIfExpr(_, _, _)) | EExt(REMatchArm(_, _)) | EExt(REStructEnumMatch(_, _)):
								return coerceValueToTarget(inner, targetTy);
							case _:
						}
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
					case EExt(REStructEnumMatch(subj, arms)):
						var changed = false;
						var rArms:Array<RustStructEnumArm> = [];
						for (arm in arms) {
							var rv = isDivergingExpr(arm.value) ? arm.value : coerceValueToTarget(arm.value, targetTy);
							if (rv != arm.value) changed = true;
							rArms.push({enumName: arm.enumName, variantName: arm.variantName, fields: arm.fields, isWildcard: arm.isWildcard, value: rv});
						}
						return changed ? CoreAst.mkExpr(EExt(REStructEnumMatch(subj, rArms)), targetTy, a.span) : a;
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
				var aIsNoneTail = function(ex:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
					var cur = ex;
					while (cur != null) {
						switch (cur.kind) {
							case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): return true;
							case EBlockExpr(stmts, tail):
								if (tail != null) { cur = tail; }
								else if (stmts.length > 0) {
									switch (stmts[stmts.length - 1]) {
										case SExpr(le, _): cur = le;
										case _: return false;
									}
								} else return false;
							case _: return false;
						}
					}
					return false;
				};
				if (!isAlreadyRc && !aIsNoneTail(a)) {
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
							var prevN = narrowedLocals;
							switch (arm.pat) {
								case PEnum(_, "Ok" | "Some", pArgs):
									var bn:Array<String> = [];
									for (pa in pArgs) extractPatternBindings(pa, bn);
									if (bn.length > 0) {
										narrowedLocals = copyMapBool(narrowedLocals);
										for (b in bn) narrowedLocals.set(b, true);
									}
								case _:
							}
							var rv = coerceValueToTarget(arm.value, targetTy);
							narrowedLocals = prevN;
							if (rv != arm.value) changed = true;
							rArms.push({pat: arm.pat, guard: arm.guard, value: rv});
						}
						changed ? CoreAst.mkExpr(EExt(REMatchArm(subj, rArms)), targetTy, a.span) : a;
					case _:
						var aEffF = effectiveTypeOfExpr(a);
						var aOptInnerF:Null<TType<RustTyExt>> = (aEffF == null || isNarrowedIdent(a)) ? null : switch (unwrapRefType(aEffF).inner) {
							case TTyNullable(optIn): optIn;
							case _: null;
						};
						if (aOptInnerF != null) {
							var unw = unwrapOptionExpr(a, aOptInnerF, a.span);
							return coerceValueToTarget(unw, targetTy);
						}
						var isIntTy = (aEffF != null && switch (unwrapRefType(aEffF).inner) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: false;
						}) || switch (a.kind) {
							case ECall(TCTMethod(recv, "max" | "min"), [arg]):
								var rTy = effectiveTypeOfExpr(recv);
								var argTy = effectiveTypeOfExpr(arg);
								var rIsInt = rTy != null && switch (unwrapRefType(rTy).inner) { case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; };
								var aIsInt = argTy != null && switch (unwrapRefType(argTy).inner) { case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; };
								rIsInt || aIsInt;
							case _: false;
						};
						if (isIntTy) {
							CoreAst.mkExpr(ECast(a, targetTy, TCNumeric), targetTy, a.span);
						} else {
							a;
						}
				}
			case TTyNullable(optInner):
				var optInnerIsOpt = switch (optInner) { case TTyNullable(_): true; case _: false; };
				var aEffNull = effectiveTypeOfExpr(a);
				var aIsNestedOpt = !optInnerIsOpt && aEffNull != null && switch (unwrapRefType(aEffNull).inner) {
					case TTyNullable(TTyNullable(_)): true;
					case _: false;
				};
				if (aIsNestedOpt) {
					var ur = unwrapRefType(aEffNull);
					var flatRecv = ur.isRef ? CoreAst.mkExpr(EExt(REClone(a)), ur.inner, a.span) : a;
					return CoreAst.mkExpr(ECall(TCTMethod(flatRecv, "flatten"), []), targetTy, a.span);
				}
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
							var prevN = narrowedLocals.copy();
							switch (arm.pat) {
								case PEnum("Option", "Some", [PBind(bn, _)]):
									narrowedLocals.set(bn, true);
								case _:
							}
							var rv = isDivergingExpr(arm.value) ? arm.value : coerceValueToTarget(arm.value, targetTy);
							narrowedLocals = prevN;
							if (rv != arm.value) changed = true;
							rArms.push({pat: arm.pat, guard: arm.guard, value: rv});
						}
						changed ? CoreAst.mkExpr(EExt(REMatchArm(subj, rArms)), targetTy, a.span) : a;
					case EBlockExpr(stmts, tail):
						if (tail != null) {
							var rt = coerceValueToTarget(tail, targetTy);
							rt != tail ? CoreAst.mkExpr(EBlockExpr(stmts, rt), targetTy, a.span) : a;
						} else if (stmts.length > 0) {
							var last = stmts[stmts.length - 1];
							switch (last) {
								case SIf(c, tb, eb, isp) if (eb != null):
									var coerceLast = function(ss:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
										if (ss.length == 0) return ss;
										return switch (ss[ss.length - 1]) {
											case SExpr(le, esp):
												var ce = coerceValueToTarget(le, targetTy);
												if (ce != le) {
													var cp = ss.copy();
													cp[cp.length - 1] = SExpr(ce, esp);
													cp;
												} else ss;
											case _: ss;
										};
									};
									var ntb = coerceLast(tb);
									var neb = coerceLast(eb);
									if (ntb != tb || neb != eb) {
										var ns = stmts.copy();
										ns[ns.length - 1] = SIf(c, ntb, neb, isp);
										CoreAst.mkExpr(EBlockExpr(ns, null), targetTy, a.span);
									} else a;
								case SBlock(bStmts, bsp) if (bStmts.length > 0):
									var bLast = bStmts[bStmts.length - 1];
									switch (bLast) {
										case SExpr(le, lesp):
											var ce = coerceValueToTarget(le, targetTy);
											var nb = bStmts.copy();
											nb[nb.length - 1] = SExpr(ce, lesp);
											var ns = stmts.copy();
											ns[ns.length - 1] = SBlock(nb, bsp);
											CoreAst.mkExpr(EBlockExpr(ns, null), targetTy, a.span);
										case _:
											var coercedB = coerceValueToTarget(CoreAst.mkExpr(EBlockExpr(bStmts, null), a.ty, bsp), targetTy);
											if (coercedB.kind != null) {
												switch (coercedB.kind) {
													case EBlockExpr(cbStmts, cbTail):
														var ns = stmts.copy();
														ns[ns.length - 1] = SBlock(cbTail != null ? cbStmts.concat([SExpr(cbTail, bsp)]) : cbStmts, bsp);
														CoreAst.mkExpr(EBlockExpr(ns, null), targetTy, a.span);
													case _:
														a;
												}
											} else a;
									}
								case SExpr(le, _esp):
									var ce = coerceValueToTarget(le, targetTy);
									if (ce != le) {
										CoreAst.mkExpr(EBlockExpr(stmts.slice(0, stmts.length - 1), ce), targetTy, a.span);
									} else {
										CoreAst.mkExpr(EBlockExpr(stmts.slice(0, stmts.length - 1), le), targetTy, a.span);
									}
								case _:
									CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [a]), targetTy, a.span);
							}
						} else a;
					case EExt(REStructEnumMatch(subj, arms)):
						var changed = false;
						var rArms:Array<RustStructEnumArm> = [];
						for (arm in arms) {
							var rv = isDivergingExpr(arm.value) ? arm.value : coerceValueToTarget(arm.value, targetTy);
							if (rv != arm.value) changed = true;
							rArms.push({enumName: arm.enumName, variantName: arm.variantName, fields: arm.fields, isWildcard: arm.isWildcard, value: rv});
						}
						changed ? CoreAst.mkExpr(EExt(REStructEnumMatch(subj, rArms)), targetTy, a.span) : a;
					case _:
						var unwrapped0 = switch (a.kind) { case EExt(RERef(_, inner)): inner; case _: a; };
						var uEff0 = effectiveTypeOfExpr(unwrapped0);
						var uIsOptRef0 = uEff0 != null && !isNarrowedIdent(unwrapped0) && switch (unwrapRefType(uEff0).inner) {
							case TTyNullable(_): true;
							case _: false;
						};
						if (!isAlreadyOptionExpr(a) && !uIsOptRef0) {
							var uIsRef0 = uEff0 != null && unwrapRefType(uEff0).isRef;
							var coerced0 = coerceValueToTarget(unwrapped0, optInner);
							var owned0 = (uIsRef0 && switch (coerced0.kind) { case EExt(REClone(_)): false; case _: true; })
								? CoreAst.mkExpr(EExt(REClone(coerced0)), optInner, coerced0.span)
								: coerced0;
							CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [owned0]), targetTy, a.span);
						} else if (uIsOptRef0 && !isAlreadyOptionExpr(a)) {
							CoreAst.mkExpr(EExt(REClone(unwrapped0)), targetTy, a.span);
						} else {
							switch (a.kind) {
								case ECall(TCTFreeFunc("Some", _), [sa]):
									var containsOptionTail:TExpr<RustStmtExt, RustExprExt, RustTyExt>->Bool = null;
									containsOptionTail = function(ex:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
										if (isAlreadyOptionExpr(ex)) return true;
										return switch (ex.kind) {
											case EExt(REIfExpr(_, tb, eb)):
												containsOptionTail(tb) || (eb != null && containsOptionTail(eb));
											case EExt(REStructEnumMatch(_, arms)):
												var any = false;
												for (arm in arms) if (containsOptionTail(arm.value)) any = true;
												any;
											case EExt(REMatchArm(_, arms)):
												var any = false;
												for (arm in arms) if (containsOptionTail(arm.value)) any = true;
												any;
											case EBlockExpr(stmts, tail):
												if (tail != null) containsOptionTail(tail)
												else if (stmts.length > 0) switch (stmts[stmts.length - 1]) {
													case SIf(_, tb, eb, _) if (eb != null):
														var lastIsOpt = function(ss:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
															if (ss.length == 0) return false;
															return switch (ss[ss.length - 1]) {
																case SExpr(le, _): containsOptionTail(le);
																case _: false;
															};
														};
														lastIsOpt(tb) || lastIsOpt(eb);
													case SBlock(bs, _) if (bs.length > 0):
														switch (bs[bs.length - 1]) {
															case SExpr(le, _): containsOptionTail(le);
															case _: false;
														};
													case SExpr(le, _): containsOptionTail(le);
													case _: false;
												} else false;
											case _: false;
										};
									};
									var hasOptionArm = containsOptionTail(sa);
									if (hasOptionArm) {
										coerceValueToTarget(sa, targetTy);
									} else if (isAlreadyOptionExpr(sa)) {
										sa;
									} else {
										var saEff = effectiveTypeOfExpr(sa);
										var saIsOpt = saEff != null && switch (unwrapRefType(saEff).inner) {
											case TTyNullable(_): true;
											case _: false;
										};
										if (saIsOpt) {
											sa;
										} else {
											var saIsRef = saEff != null && unwrapRefType(saEff).isRef;
											var saOwned = saIsRef ? CoreAst.mkExpr(EExt(REClone(sa)), optInner, sa.span) : sa;
											var sc = coerceValueToTarget(saOwned, optInner);
											isAlreadyOptionExpr(sc) ? sc : (sc != sa ? CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [sc]), targetTy, a.span) : a);
										}
									}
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
										var mapRecv = switch (a.kind) {
											case EField(_, _): CoreAst.mkExpr(EExt(REClone(a)), a.ty, a.span);
											case _: a;
										};
										CoreAst.mkExpr(ECall(TCTMethod(mapRecv, "map"), [mapFn]), targetTy, a.span);
									} else {
										a;
									}
							}
						}
				}
			case TTyScalar(TSString):
				var effTy = effectiveTypeOfExpr(a);
				var isRefStr = (a.ty != null && switch (a.ty) {
					case TTyExt(RTRef(_, _, TTyScalar(TSString))): true;
					case _: false;
				}) || (effTy != null && switch (effTy) {
					case TTyExt(RTRef(_, _, TTyScalar(TSString))): true;
					case _: false;
				});
				var isUString = a.ty != null && switch (unwrapRefType(a.ty).inner) {
					case TTyNamed(_, "UString", _): true;
					case _: false;
				};
				if (isRefStr || isUString) {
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
			case TTyResult(okTy, _):
				switch (a.kind) {
					case ECall(TCTFreeFunc("Ok", mod), args) if (args.length == 1):
						CoreAst.mkExpr(ECall(TCTFreeFunc("Ok", mod), [coerceElemToTarget(args[0], okTy)]), targetTy, a.span);
					case EExt(REPathCall(segs, args)) if (args.length == 1 && segs.length > 0 && segs[segs.length - 1] == "Ok"):
						CoreAst.mkExpr(EExt(REPathCall(segs, [coerceElemToTarget(args[0], okTy)])), targetTy, a.span);
					case EExt(REStructEnumMatch(subj, arms)):
						var newArms = [for (arm in arms) {
							enumName: arm.enumName,
							variantName: arm.variantName,
							fields: arm.fields,
							isWildcard: arm.isWildcard,
							value: coerceValueToTarget(arm.value, targetTy)
						}];
						CoreAst.mkExpr(EExt(REStructEnumMatch(subj, newArms)), targetTy, a.span);
					case EBlockExpr(stmts, tail) if (tail != null):
						CoreAst.mkExpr(EBlockExpr(stmts, coerceValueToTarget(tail, targetTy)), targetTy, a.span);
					case _: a;
				}
			case TTyExt(RTBox(innerTy)):
				switch (a.kind) {
					case EExt(REBoxNew(inner)):
						var cInner = coerceValueToTarget(inner, innerTy);
						cInner != inner ? CoreAst.mkExpr(EExt(REBoxNew(cInner)), targetTy, a.span) : a;
					case _:
						a;
				}
			case TTyNamed(_, targetSn, _):
				switch (a.kind) {
					case EExt(REStructLit(sn, _, _)) if (sn != targetSn && structFields.exists(targetSn)):
						coerceElemToTarget(a, targetTy);
					case EExt(RERef(isMut, inner)):
						switch (inner.kind) {
							case EExt(REStructLit(sn, _, _)) if (sn != targetSn && StringTools.startsWith(sn, "AnonStruct_") && structFields.exists(targetSn)):
								CoreAst.mkExpr(EExt(RERef(isMut, coerceElemToTarget(inner, targetTy))), a.ty, a.span);
							case EIdent(id) if (localTypes.exists(id) && structFields.exists(targetSn)):
								var lSn = switch (unwrapRefType(localTypes.get(id)).inner) {
									case TTyNamed(_, n, _): n;
									case _: null;
								};
								if (lSn != null && lSn != targetSn && StringTools.startsWith(lSn, "AnonStruct_") && structFields.exists(lSn)) {
									var lFields = structFields.get(lSn);
									var tFields = structFields.get(targetSn);
									var allMatch = true;
									var copied:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
									for (fn in lFields.keys()) {
										if (!tFields.exists(fn)) { allMatch = false; break; }
										var fTy = lFields.get(fn);
										var fAccess = CoreAst.mkExpr(EField(inner, fn), fTy, a.span);
										copied.push({name: fn, value: CoreAst.mkExpr(EExt(REClone(fAccess)), fTy, a.span)});
									}
									if (allMatch) {
										var conv = CoreAst.mkExpr(EExt(REStructLit(targetSn, copied, null)), targetTy, a.span);
										CoreAst.mkExpr(EExt(RERef(isMut, conv)), a.ty, a.span);
									} else a;
								} else a;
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
						var rArms = [for (arm in arms) {
							var rv = isDivergingExpr(arm.value) ? arm.value : coerceValueToTarget(arm.value, targetTy);
							if (rv != arm.value) changed = true;
							{pat: arm.pat, guard: arm.guard, value: rv};
						}];
						changed ? CoreAst.mkExpr(EExt(REMatchArm(subj, rArms)), targetTy, a.span) : a;
					case EExt(REStructEnumMatch(subj, arms)):
						var changed = false;
						var rArms:Array<RustStructEnumArm> = [for (arm in arms) {
							var rv = isDivergingExpr(arm.value) ? arm.value : coerceValueToTarget(arm.value, targetTy);
							if (rv != arm.value) changed = true;
							{enumName: arm.enumName, variantName: arm.variantName, fields: arm.fields, isWildcard: arm.isWildcard, value: rv};
						}];
						changed ? CoreAst.mkExpr(EExt(REStructEnumMatch(subj, rArms)), targetTy, a.span) : a;
					case EBlockExpr(stmts, tail) if (tail != null):
						var newTail = coerceValueToTarget(tail, targetTy);
						newTail == tail ? a : CoreAst.mkExpr(EBlockExpr(stmts, newTail), targetTy, a.span);
					case _:
						a;
				}
			case _:
				a;
		};
	}

	function normalizeArgs(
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
				case TTyNullable(_):
					var unwrapped = switch (a.kind) {
						case EExt(RERef(_, inner)): inner;
						case _: a;
					};
					var coerced = coerceValueToTarget(unwrapped, u.inner);
					a = u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, coerced)), ps.ty, a.span) : coerced;
				case TTyArray(_, true):
					var isRefVec = false;
					var vecInner = a;
					switch (a.kind) {
						case EExt(RERef(_, inner)):
							vecInner = inner;
							isRefVec = true;
						case _:
					}
					var vecEffTy = effectiveTypeOfExpr(vecInner);
					var vecTyCheck = vecEffTy != null ? unwrapRefType(vecEffTy).inner : vecInner.ty;
					var isVec = switch (vecTyCheck) {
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
					} else if (u.isRef && !isRefVec) {
						var alreadyRef = a.ty != null && unwrapRefType(a.ty).isRef;
						if (!alreadyRef) {
							a = CoreAst.mkExpr(EExt(RERef(u.isMut, a)), ps.ty, a.span);
						}
					}
				case TTyArray(_, false):
					switch (a.kind) {
						case EExt(RERef(rm, inner)):
							var ci = coerceValueToTarget(inner, u.inner);
							if (!u.isRef) {
								a = CoreAst.mkExpr(EExt(REClone(ci)), u.inner, a.span);
							} else if (ci != inner) {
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
					var unwrappedRc = switch (a.kind) {
						case EExt(RERef(_, inner)): inner;
						case _: a;
					};
					var rcVal = coerceValueToTarget(unwrappedRc, u.inner);
					a = u.isRef ? CoreAst.mkExpr(EExt(RERef(u.isMut, rcVal)), ps.ty, a.span) : rcVal;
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
						var fallbackExpr = lowerDefaultExpr(ps.defaultExpr, u.inner, a.span);
						if (fallbackExpr != null) {
							var clonedSubj = switch (unwrappedArg.kind) {
								case EExt(REClone(_)): unwrappedArg;
								case _: CoreAst.mkExpr(EExt(REClone(unwrappedArg)), TTyNullable(effOptInner), a.span);
							};
							coerced = CoreAst.mkExpr(EExt(REMatchArm(clonedSubj, [
								{pat: PEnum("Option", "Some", [PBind("__opt_val", false)]), guard: null, value: CoreAst.mkExpr(EIdent("__opt_val"), effOptInner, a.span)},
								{pat: PWildcard, guard: null, value: fallbackExpr}
							])), effOptInner, a.span);
						} else {
							coerced = unwrapOptionExpr(unwrappedArg, effOptInner, a.span);
						}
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
					} else if (u.isRef && u.isMut) {
						switch (coerced.kind) {
							case EExt(RERef(false, inner)):
								a = CoreAst.mkExpr(EExt(RERef(true, inner)), ps.ty, a.span);
							case _:
						}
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

	function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		staticSigs:Map<String, Array<ParamSig>>,
		methodSigs:Map<String, Array<ParamSig>>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var sp = e.span;
		switch (e.kind) {
			case EIdent(name) if (narrowedLocals.exists(name) && e.ty != null && switch (e.ty) { case TTyNullable(TTyScalar(TSBool)): true; case _: false; }):
				return CoreAst.mkExpr(e.kind, TTyScalar(TSBool), sp);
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
			case EIdent(n) if (!narrowedLocals.exists(n) && localTypes.exists(n)):
				var lTy = localTypes.get(n);
				var lIsOpt = switch (unwrapRefType(lTy).inner) { case TTyNullable(_): true; case _: false; };
				var eIsOpt = e.ty != null && switch (unwrapRefType(e.ty).inner) { case TTyNullable(_): true; case _: false; };
				if (lIsOpt && !eIsOpt) {
					return CoreAst.mkExpr(EIdent(n), lTy, sp);
				}
				e.kind;
			case EQualifiedIdent(modName, ident):
				var entry = staticLazyConsts.get(RustImports.toScreamingSnakeCase(modName) + "_" + RustImports.toScreamingSnakeCase(ident));
				if (entry == null) {
					entry = staticLazyConsts.get(RustImports.toScreamingSnakeCase(modName) + "_IMPL__" + RustImports.toScreamingSnakeCase(ident));
				}
				if (entry != null) {
					return {
						kind: threadLocalStatics.exists(entry.name)
							? EExt(REStaticMutexGet(entry.name))
							: EExt(REClone(CoreAst.mkExpr(EIdent(entry.name), entry.ty, sp))),
						ty: entry.ty != null ? entry.ty : e.ty,
						span: sp
					};
				} else {
					var mEntry = staticMutexConsts.get(RustImports.toScreamingSnakeCase(modName) + "_" + RustImports.toScreamingSnakeCase(ident));
					if (mEntry == null) {
						mEntry = staticMutexConsts.get(RustImports.toScreamingSnakeCase(modName) + "_IMPL__" + RustImports.toScreamingSnakeCase(ident));
					}
					if (mEntry != null) {
						return {
							kind: EExt(REStaticMutexGet(mEntry.name)),
							ty: mEntry.ty != null ? mEntry.ty : e.ty,
							span: sp
						};
					} else {
						var snakeIdent = RustImports.toSnakeCase(ident);
						var resolvedFnName = if (snakeIdent != ident && staticSigs.exists(modName + "::" + snakeIdent)) {
							snakeIdent;
						} else if (staticSigs.exists(modName + "::" + ident)) {
							ident;
						} else {
							null;
						};
						if (resolvedFnName != null) {
							var fnSig = staticSigs.get(modName + "::" + resolvedFnName);
							var needsWrap = false;
							if (fnSig != null) {
								for (ps in fnSig) {
									if (ps.ty != null && switch (ps.ty) { case TTyExt(RTRef(false, _, _)): true; case _: false; }) {
										needsWrap = true;
										break;
									}
								}
							}
							if (needsWrap && fnSig != null) {
								var cParams:Array<TParam<RustTyExt>> = [];
								var cArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
								var pi = 0;
								for (ps in fnSig) {
									var pName = "__p" + pi;
									switch (ps.ty) {
										case TTyExt(RTRef(false, _, inner)):
											cParams.push({name: pName, label: null, ty: inner, isOptional: false, isMutable: false, isInout: false, span: sp});
											cArgs.push(CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent(pName), inner, sp))), ps.ty, sp));
										case _:
											cParams.push({name: pName, label: null, ty: ps.ty, isOptional: false, isMutable: false, isInout: false, span: sp});
											cArgs.push(CoreAst.mkExpr(EIdent(pName), ps.ty, sp));
									}
									pi++;
								}
								var callExpr = CoreAst.mkExpr(EExt(REPathCall([modName, resolvedFnName], cArgs)), null, sp);
								var closureExpr = CoreAst.mkExpr(EExt(REMoveClosure(cParams, null, [SReturn(callExpr, sp)])), e.ty, sp);
								EExt(RERcRefCellNew(closureExpr));
							} else {
								EExt(RERcRefCellNew(CoreAst.mkExpr(EQualifiedIdent(modName, resolvedFnName), e.ty, sp)));
							}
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
									rArgs[0] = CoreAst.mkExpr(ECall(TCTMethod(rArgs[0], "to_string"), []), u0.inner, rArgs[0].span);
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
						} else if (name == "to_string" && isNarrowedIdent(rRecv) && rRecv.ty != null) {
							var rUnw = switch (unwrapRefType(rRecv.ty).inner) {
								case TTyNullable(optIn): optIn;
								case _: rRecv.ty;
							};
							if (rUnw != rRecv.ty) {
								rRecv = {kind: rRecv.kind, ty: rUnw, span: rRecv.span};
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
						var isIntTy = recvTy != null && switch (unwrapRefType(recvTy).inner) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: false;
						};
						var isIntBin = switch (recv.kind) {
							case EBinary(TBAdd | TBSub | TBMul | TBDiv | TBMod, bl, br):
								var lt = effectiveTypeOfExpr(bl);
								var rt = effectiveTypeOfExpr(br);
								(lt != null && switch (unwrapRefType(lt).inner) { case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; })
								&& (rt != null && switch (unwrapRefType(rt).inner) { case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; });
							case _: false;
						};
						if (isIntTy || isIntBin) {
							return recv;
						}
					case TCTStaticMethod("String", "from_char_code") if (rArgs.length == 1):
						if (!isNarrowedIdent(rArgs[0])) {
							var a0Ty = effectiveTypeOfExpr(rArgs[0]);
							if (a0Ty != null) {
								switch (unwrapRefType(a0Ty).inner) {
									case TTyNullable(optIn):
										rArgs[0] = unwrapOptionExpr(rArgs[0], optIn, rArgs[0].span);
									case _:
								}
							}
						}
					case TCTStaticMethod("StringTools", "starts_with" | "ends_with") if (rArgs.length == 2):
						if (!isNarrowedIdent(rArgs[0])) {
							var rawA0 = switch (rArgs[0].kind) { case EExt(REClone(i)) | EExt(RERef(_, i)): i; case _: rArgs[0]; };
							var a0Ty = rawA0.ty != null ? rawA0.ty : effectiveTypeOfExpr(rArgs[0]);
							if (a0Ty != null) {
								switch (unwrapRefType(a0Ty).inner) {
									case TTyNullable(optIn):
										rArgs[0] = unwrapOptionExpr(rArgs[0], optIn, rArgs[0].span);
									case _:
								}
							}
						}
						if (!isNarrowedIdent(rArgs[1])) {
							var rawA1 = switch (rArgs[1].kind) { case EExt(REClone(i)) | EExt(RERef(_, i)): i; case _: rArgs[1]; };
							var a1Ty = rawA1.ty != null ? rawA1.ty : effectiveTypeOfExpr(rArgs[1]);
							if (a1Ty != null) {
								switch (unwrapRefType(a1Ty).inner) {
									case TTyNullable(optIn):
										rArgs[1] = unwrapOptionExpr(rArgs[1], optIn, rArgs[1].span);
									case _:
								}
							}
						}
					case TCTMethod(recv, "cloned") if (rArgs.length == 0):
						switch (recv.kind) {
							case ECall(TCTMethod(_, "cloned"), []):
								return recv;
							case _:
						}
					case TCTMethod(recv, "get") if (rArgs.length == 1):
						var recvTy = effectiveTypeOfExpr(recv);
						if (recvTy != null) {
							switch (unwrapRefType(recvTy).inner) {
								case TTyNamed(_, rn, tArgs) if (rn == "HashMap" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::BoringOrderedMap")):
									var kExpr = switch (rArgs[0].kind) {
										case EExt(RERef(_, _)): rArgs[0];
										case _: CoreAst.mkExpr(EExt(RERef(false, rArgs[0])), TTyExt(RTRef(false, null, rArgs[0].ty)), rArgs[0].span);
									};
									var getCall = CoreAst.mkExpr(ECall(TCTMethod(recv, "get"), [kExpr]), e.ty, sp);
									var clonedCall = CoreAst.mkExpr(ECall(TCTMethod(getCall, "cloned"), []), e.ty, sp);
									var valIsOpt = tArgs.length >= 2 && switch (tArgs[1]) {
										case TTyNullable(_): true;
										case _: false;
									};
									return valIsOpt ? CoreAst.mkExpr(ECall(TCTMethod(clonedCall, "flatten"), []), e.ty, sp) : clonedCall;
								case TTyNamed(_, rn, tArgs) if (rn == "SortedMapTable" || StringTools.endsWith(rn, "::SortedMapTable")):
									var kExpr = switch (rArgs[0].kind) {
										case EExt(RERef(_, _)): rArgs[0];
										case _: CoreAst.mkExpr(EExt(RERef(false, rArgs[0])), TTyExt(RTRef(false, null, rArgs[0].ty)), rArgs[0].span);
									};
									var getCall = CoreAst.mkExpr(ECall(TCTMethod(recv, "get"), [kExpr]), e.ty, sp);
									var valIsOpt = tArgs.length >= 2 && switch (tArgs[1]) {
										case TTyNullable(_): true;
										case _: false;
									};
									return valIsOpt ? CoreAst.mkExpr(ECall(TCTMethod(getCall, "flatten"), []), e.ty, sp) : getCall;
								case _:
							}
						}
					case TCTMethod(recv, "set") if (rArgs.length == 2):
						var recvTy = effectiveTypeOfExpr(recv);
						if (recvTy != null) {
							switch (unwrapRefType(recvTy).inner) {
								case TTyNamed(_, rn, _) if (rn == "HashMap" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::BoringOrderedMap")):
									rTarget = TCTMethod(recv, "insert");
								case TTyArray(TTyScalar(TSUInt8), false) | TTyNamed(_, "Vec", [TTyScalar(TSUInt8)]):
									var idxExpr = CoreAst.mkExpr(ECast(rArgs[0], TTyScalar(TSUInt64), TCNumeric), TTyScalar(TSUInt64), rArgs[0].span);
									var valExpr = CoreAst.mkExpr(ECast(rArgs[1], TTyScalar(TSUInt8), TCNumeric), TTyScalar(TSUInt8), rArgs[1].span);
									var lhsExpr = CoreAst.mkExpr(EIndex(recv, idxExpr), TTyScalar(TSUInt8), sp);
									return CoreAst.mkExpr(EExt(REBlockUnit([SAssign(lhsExpr, null, valExpr, sp)])), CoreAst.unitType(), sp);
								case _:
							}
						}
					case TCTMethod(_, "push_str") if (rArgs.length == 1):
						var a0 = rArgs[0];
						var uArg = switch (a0.kind) { case EExt(RERef(_, inner)): inner; case _: a0; };
						var uTy = effectiveTypeOfExpr(uArg);
						var isScalar = uTy != null && switch (unwrapRefType(uTy).inner) {
							case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64) | TTyFloat(_, _): true;
							case _: false;
						};
						if (isScalar) {
							var strTy = TTyScalar(TSString);
							var ts = CoreAst.mkExpr(ECall(TCTMethod(uArg, "to_string"), []), strTy, uArg.span);
							rArgs[0] = CoreAst.mkExpr(EExt(RERef(false, ts)), strTy, a0.span);
						}
					case TCTMethod(recv, "insert") if (rArgs.length == 2):
						var recvTy = effectiveTypeOfExpr(recv);
						if (recvTy != null) {
							switch (unwrapRefType(recvTy).inner) {
								case TTyNamed(_, rn, [_, valTy]) if (rn == "HashMap" || rn == "BoringOrderedMap" || StringTools.endsWith(rn, "::HashMap") || StringTools.endsWith(rn, "::BoringOrderedMap")):
									rArgs[1] = coerceValueToTarget(rArgs[1], valTy);
								case TTyArray(_, _):
									var mutRecv = CoreAst.mkExpr(EExt(RERef(true, recv)), recvTy, recv.span);
									return CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "array_insert"], [mutRecv, rArgs[0], rArgs[1]])), e.ty, sp);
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
									rArgs[0] = coerceValueToTarget(rArgs[0], elemTy);
								case _:
							}
						}
					case _:
				}
				var sig:Null<Array<ParamSig>> = switch (rTarget) {
					case TCTFreeFunc(fn, _):
						staticSigs.get("::" + fn);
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
					case TCTClosure(callee):
						var cInner = switch (callee.kind) {
							case EExt(REBorrowCall(inner, _)): inner;
							case _: callee;
						};
						var cTy = effectiveTypeOfExpr(cInner);
						var fnParams:Null<Array<TFnParamType<RustTyExt>>> = cTy == null ? null : switch (unwrapRefType(cTy).inner) {
							case TTyFn(ps, _): ps;
							case TTyExt(RTRcRefCell(TTyFn(ps, _))): ps;
							case _: null;
						};
						if (fnParams != null) {
							var psList:Array<ParamSig> = [];
							for (pt in fnParams) psList.push({ty: pt.ty, isOptional: pt.isOptional});
							psList;
						} else {
							var dynFnStr:Null<String> = cTy == null ? null : switch (unwrapRefType(cTy).inner) {
								case TTyExt(RTRcRefCell(TTyNamed("FnMut", df, _))): df;
								case TTyNamed("FnMut", df, _): df;
								case _: null;
							};
							if (dynFnStr != null && StringTools.startsWith(dynFnStr, "dyn FnMut(")) {
								var closeIdx = -1;
								var depth = 0;
								var pStart = "dyn FnMut(".length;
								var parts:Array<String> = [];
								var curStart = pStart;
								for (ci in pStart...dynFnStr.length) {
									var ch = dynFnStr.charAt(ci);
									if (ch == "(" || ch == "<" || ch == "[") depth++;
									else if (ch == "]") depth--;
									else if (ch == ">" && (ci == 0 || dynFnStr.charAt(ci - 1) != "-")) depth--;
									else if (ch == ")") {
										if (depth == 0) {
											var seg = StringTools.trim(dynFnStr.substr(curStart, ci - curStart));
											if (seg.length > 0) parts.push(seg);
											closeIdx = ci;
											break;
										}
										depth--;
									} else if (ch == "," && depth == 0) {
										parts.push(StringTools.trim(dynFnStr.substr(curStart, ci - curStart)));
										curStart = ci + 1;
									}
								}
								if (closeIdx >= 0 && parts.length > 0) {
									var psList:Array<ParamSig> = [];
									for (ptStr in parts) {
										if (StringTools.startsWith(ptStr, "Option<") && StringTools.endsWith(ptStr, ">")) {
											var innerStr = ptStr.substr(7, ptStr.length - 8);
											var innerTy:TType<RustTyExt> = innerStr == "String" ? TTyScalar(TSString) : innerStr == "i32" ? TTyScalar(TSInt32) : innerStr == "f64" ? TTyFloat(64, bir.IrTypes.FloatRole.FRNone) : innerStr == "bool" ? TTyScalar(TSBool) : TTyNamed(innerStr, innerStr, []);
											psList.push({ty: TTyNullable(innerTy), isOptional: true});
										} else {
											psList.push({ty: TTyNamed(ptStr, ptStr, []), isOptional: false});
										}
									}
									psList;
								} else {
									null;
								}
							} else {
								null;
							}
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
						var a0 = normArgs[0];
						var a0Inner = switch (a0.kind) { case EExt(RERef(_, inner)): inner; case _: a0; };
						var a0Eff = effectiveTypeOfExpr(a0Inner);
						if (a0Eff != null && !isNarrowedIdent(a0Inner)) {
							switch (unwrapRefType(a0Eff).inner) {
								case TTyNullable(optIn):
									var unw = unwrapOptionExpr(a0Inner, optIn, a0Inner.span);
									normArgs[0] = CoreAst.mkExpr(EExt(RERef(false, unw)), TTyExt(RTRef(false, null, optIn)), a0.span);
								case _:
							}
						}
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
					case TCTStaticMethod(cls, "equals" | "equals_msg") if ((cls == "Test" || StringTools.endsWith(cls, "::Test")) && (normArgs.length == 2 || normArgs.length == 3)):
						var t0 = effectiveTypeOfExpr(normArgs[0]);
						var t1 = effectiveTypeOfExpr(normArgs[1]);
						var isF0 = t0 != null && switch (t0) { case TTyFloat(_, _): true; case _: false; };
						var isF1 = t1 != null && switch (t1) { case TTyFloat(_, _): true; case _: false; };
						if (isF0 && !isF1) {
							normArgs[1] = coerceValueToTarget(normArgs[1], t0);
						} else if (isF1 && !isF0) {
							normArgs[0] = coerceValueToTarget(normArgs[0], t1);
						}
						var isArc0 = t0 != null && switch (unwrapRefType(t0).inner) { case TTyArray(_, true): true; case _: false; };
						var isArc1 = t1 != null && switch (unwrapRefType(t1).inner) { case TTyArray(_, true): true; case _: false; };
						var isVec0 = (t0 != null && switch (unwrapRefType(t0).inner) { case TTyArray(_, false): true; case _: false; }) || switch (normArgs[0].kind) { case EArrayLit(_) | EExt(REVecMacro(_)): true; case _: false; };
						var isVec1 = (t1 != null && switch (unwrapRefType(t1).inner) { case TTyArray(_, false): true; case _: false; }) || switch (normArgs[1].kind) { case EArrayLit(_) | EExt(REVecMacro(_)): true; case _: false; };
						if (isArc1 && isVec0) {
							normArgs[0] = CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [normArgs[0]])), t1, normArgs[0].span);
						} else if (isArc0 && isVec1) {
							normArgs[1] = CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [normArgs[1]])), t0, normArgs[1].span);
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
					if (gn != null && isOptionLocal(gn)) {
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
					EBinary(TBBoolAnd, rl, rr);
				}
			case EBinary(TBBoolOr, l, r):
				var noneGuard = extractOptionGuardIdent(l, "is_none");
				if (noneGuard != null && isOptionLocal(noneGuard)) {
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
					var rl = rewriteExpr(l, staticSigs, methodSigs);
					var rr = rewriteExpr(r, staticSigs, methodSigs);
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
					EBinary(TBBoolOr, rl, rr);
				}
			case EBinary(op, l, r):
				var rl = rewriteExpr(l, staticSigs, methodSigs);
				var rr = rewriteExpr(r, staticSigs, methodSigs);
				if (op == TBEq || op == TBNotEq || op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq) {
					var lTy = effectiveTypeOfExpr(rl);
					var rTy = effectiveTypeOfExpr(rr);
					var lRef = switch (rl.kind) { case EExt(RERef(_, _)): true; case _: lTy != null && unwrapRefType(lTy).isRef; };
					var rRef = switch (rr.kind) { case EExt(RERef(_, _)): true; case _: rTy != null && unwrapRefType(rTy).isRef; };
					var rIsNull = switch (rr.kind) { case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): true; case _: false; };
					var lIsNull = switch (rl.kind) { case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): true; case _: false; };
					var lOptInner = lTy == null ? null : switch (unwrapRefType(lTy).inner) { case TTyNullable(i): i; case _: null; };
					var rOptInner = rTy == null ? null : switch (unwrapRefType(rTy).inner) { case TTyNullable(i): i; case _: null; };
					var lIsOpt = lOptInner != null || isAlreadyOptionExpr(rl);
					var rIsOpt = rOptInner != null || isAlreadyOptionExpr(rr);
					if ((op == TBEq || op == TBNotEq) && rIsNull && lIsOpt && !lIsNull) {
						var mName = op == TBEq ? "is_none" : "is_some";
						var callTarget = switch (rl.kind) {
							case EExt(RERef(_, inner)): inner;
							case _: rl;
						};
						return {kind: ECall(TCTMethod(callTarget, mName), []), ty: TTyScalar(TSBool), span: sp};
					} else if ((op == TBEq || op == TBNotEq) && lIsNull && rIsOpt && !rIsNull) {
						var mName = op == TBEq ? "is_none" : "is_some";
						var callTarget = switch (rr.kind) {
							case EExt(RERef(_, inner)): inner;
							case _: rr;
						};
						return {kind: ECall(TCTMethod(callTarget, mName), []), ty: TTyScalar(TSBool), span: sp};
					} else if ((op == TBEq || op == TBNotEq) && rIsNull && !lIsOpt && !lIsNull && lTy != null && switch (unwrapRefType(lTy).inner) {
						case TTyScalar(_) | TTyFloat(_, _) | TTyArray(_, _) | TTyNamed(_, _, _) | TTyExt(RTRcRefCell(_)): true;
						case _: false;
					}) {
						return {kind: ELit(TLBool(op == TBNotEq)), ty: TTyScalar(TSBool), span: sp};
					} else if ((op == TBEq || op == TBNotEq) && lIsNull && !rIsOpt && !rIsNull && rTy != null && switch (unwrapRefType(rTy).inner) {
						case TTyScalar(_) | TTyFloat(_, _) | TTyArray(_, _) | TTyNamed(_, _, _) | TTyExt(RTRcRefCell(_)): true;
						case _: false;
					}) {
						return {kind: ELit(TLBool(op == TBNotEq)), ty: TTyScalar(TSBool), span: sp};
					}
					if (lOptInner != null && !isNarrowedIdent(rl) && !rIsOpt && !rIsNull && !lIsNull) {
						var unwrappedR = switch (rr.kind) { case EExt(RERef(_, inner)): inner; case _: rr; };
						var coercedR = coerceValueToTarget(unwrappedR, lOptInner);
						rr = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coercedR]), lTy, rr.span);
						rRef = false;
					} else if (rOptInner != null && !isNarrowedIdent(rr) && !lIsOpt && !lIsNull && !rIsNull) {
						var unwrappedL = switch (rl.kind) { case EExt(RERef(_, inner)): inner; case _: rl; };
						var coercedL = coerceValueToTarget(unwrappedL, rOptInner);
						rl = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coercedL]), rTy, rl.span);
						lRef = false;
					} else if ((op == TBEq || op == TBNotEq) && lIsOpt && !rIsOpt && !rIsNull && !lIsNull) {
						var unwrappedR = switch (rr.kind) { case EExt(RERef(_, inner)): inner; case _: rr; };
						rr = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [unwrappedR]), TTyNullable(rTy), rr.span);
						rRef = false;
					} else if ((op == TBEq || op == TBNotEq) && rIsOpt && !lIsOpt && !lIsNull && !rIsNull) {
						var unwrappedL = switch (rl.kind) { case EExt(RERef(_, inner)): inner; case _: rl; };
						rl = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [unwrappedL]), TTyNullable(lTy), rl.span);
						lRef = false;
					}
					if (op == TBEq || op == TBNotEq) {
						var lInnerOpt = lTy == null ? null : unwrapRefType(lTy).inner;
						var rInnerOpt = rTy == null ? null : unwrapRefType(rTy).inner;
						var lIsOptRcNull = lInnerOpt != null && switch (lInnerOpt) { case TTyNullable(TTyExt(RTRcRefCell(_))): true; case _: false; };
						var rIsOptRcNull = rInnerOpt != null && switch (rInnerOpt) { case TTyNullable(TTyExt(RTRcRefCell(_))): true; case _: false; };
						if (lIsOptRcNull && rIsNull) {
							var callExpr = CoreAst.mkExpr(ECall(TCTMethod(rl, op == TBEq ? "is_none" : "is_some"), []), TTyScalar(TSBool), sp);
							return callExpr;
						} else if (rIsOptRcNull && lIsNull) {
							var callExpr = CoreAst.mkExpr(ECall(TCTMethod(rr, op == TBEq ? "is_none" : "is_some"), []), TTyScalar(TSBool), sp);
							return callExpr;
						}
					}
					if ((op == TBEq || op == TBNotEq) && !rIsNull && !lIsNull) {
						var lInnerRc = lTy == null ? null : unwrapRefType(lTy).inner;
						var rInnerRc = rTy == null ? null : unwrapRefType(rTy).inner;
						var lIsRc = lInnerRc != null && switch (lInnerRc) { case TTyExt(RTRcRefCell(_)): true; case _: false; };
						var rIsRc = rInnerRc != null && switch (rInnerRc) { case TTyExt(RTRcRefCell(_)): true; case _: false; };
						var lIsOptRc = lInnerRc != null && switch (lInnerRc) { case TTyNullable(TTyExt(RTRcRefCell(_))): true; case _: false; };
						var rIsOptRc = rInnerRc != null && switch (rInnerRc) { case TTyNullable(TTyExt(RTRcRefCell(_))): true; case _: false; };
						if (lIsRc && rIsRc) {
							var lr = lRef ? rl : CoreAst.mkExpr(EExt(RERef(false, rl)), lTy, rl.span);
							var rr2 = rRef ? rr : CoreAst.mkExpr(EExt(RERef(false, rr)), rTy, rr.span);
							var lRcName:Null<String> = switch (lInnerRc) {
								case TTyExt(RTRcRefCell(TTyNamed(fn, _, _))): fn;
								case _: null;
							};
							var rRcName:Null<String> = switch (rInnerRc) {
								case TTyExt(RTRcRefCell(TTyNamed(fn, _, _))): fn;
								case _: null;
							};
							var eqCall = if (lRcName != null && rRcName != null && lRcName != rRcName) {
								var lPtr = CoreAst.mkExpr(EExt(REPathCall(["std", "rc", "Rc", "as_ptr"], [lr])), null, rl.span);
								var rPtr = CoreAst.mkExpr(EExt(REPathCall(["std", "rc", "Rc", "as_ptr"], [rr2])), null, rr.span);
								CoreAst.mkExpr(EExt(REPathCall(["std", "ptr", "addr_eq"], [lPtr, rPtr])), TTyScalar(TSBool), sp);
							} else {
								CoreAst.mkExpr(EExt(REPathCall(["std", "rc", "Rc", "ptr_eq"], [lr, rr2])), TTyScalar(TSBool), sp);
							};
							return {kind: op == TBNotEq ? EUnary(TUNot, eqCall) : eqCall.kind, ty: TTyScalar(TSBool), span: sp};
						} else if (lIsRc && !rIsRc && rInnerRc != null) {
							var concName:Null<String> = switch (rInnerRc) {
								case TTyNamed(_, tn, _): tn;
								case _: null;
							};
							if (concName != null) {
								var borrowCall = CoreAst.mkExpr(ECall(TCTMethod(rl, "borrow"), []), null, rl.span);
								var anyCall = CoreAst.mkExpr(ECall(TCTMethod(borrowCall, "__as_any"), []), null, rl.span);
								var isCall = CoreAst.mkExpr(ECall(TCTMethod(anyCall, "is::<" + concName + ">"), []), TTyScalar(TSBool), sp);
								return {kind: op == TBNotEq ? EUnary(TUNot, isCall) : isCall.kind, ty: TTyScalar(TSBool), span: sp};
							}
						} else if (!lIsRc && rIsRc && lInnerRc != null) {
							var concName:Null<String> = switch (lInnerRc) {
								case TTyNamed(_, tn, _): tn;
								case _: null;
							};
							if (concName != null) {
								var borrowCall = CoreAst.mkExpr(ECall(TCTMethod(rr, "borrow"), []), null, rr.span);
								var anyCall = CoreAst.mkExpr(ECall(TCTMethod(borrowCall, "__as_any"), []), null, rr.span);
								var isCall = CoreAst.mkExpr(ECall(TCTMethod(anyCall, "is::<" + concName + ">"), []), TTyScalar(TSBool), sp);
								return {kind: op == TBNotEq ? EUnary(TUNot, isCall) : isCall.kind, ty: TTyScalar(TSBool), span: sp};
							}
						} else if (lIsOptRc && rIsOptRc) {
							var lr = lRef ? rl : CoreAst.mkExpr(EExt(RERef(false, rl)), lTy, rl.span);
							var rr2 = rRef ? rr : CoreAst.mkExpr(EExt(RERef(false, rr)), rTy, rr.span);
							var aId = CoreAst.mkExpr(EIdent("__rc_a"), null, sp);
							var bId = CoreAst.mkExpr(EIdent("__rc_b"), null, sp);
							var innerSome = CoreAst.mkExpr(EExt(REMatchArm(rr2, [
								{pat: PEnum("Option", "Some", [PBind("__rc_b", false)]), guard: null, value: CoreAst.mkExpr(EExt(REPathCall(["std", "rc", "Rc", "ptr_eq"], [aId, bId])), TTyScalar(TSBool), sp)},
								{pat: PWildcard, guard: null, value: CoreAst.mkExpr(ELit(TLBool(false)), TTyScalar(TSBool), sp)}
							])), TTyScalar(TSBool), sp);
							var innerNone = CoreAst.mkExpr(EExt(REMatchArm(rr2, [
								{pat: PEnum("Option", "None", []), guard: null, value: CoreAst.mkExpr(ELit(TLBool(true)), TTyScalar(TSBool), sp)},
								{pat: PWildcard, guard: null, value: CoreAst.mkExpr(ELit(TLBool(false)), TTyScalar(TSBool), sp)}
							])), TTyScalar(TSBool), sp);
							var matchEq = CoreAst.mkExpr(EExt(REMatchArm(lr, [
								{pat: PEnum("Option", "Some", [PBind("__rc_a", false)]), guard: null, value: innerSome},
								{pat: PWildcard, guard: null, value: innerNone}
							])), TTyScalar(TSBool), sp);
							return {kind: op == TBNotEq ? EUnary(TUNot, matchEq) : matchEq.kind, ty: TTyScalar(TSBool), span: sp};
						}
					}
					if ((op == TBEq || op == TBNotEq) && lRef && !rRef && !rIsNull && !lIsNull) {
						rr = CoreAst.mkExpr(EExt(RERef(false, rr)), lTy, rr.span);
					} else if ((op == TBEq || op == TBNotEq) && rRef && !lRef && !rIsNull && !lIsNull) {
						rl = CoreAst.mkExpr(EExt(RERef(false, rl)), rTy, rl.span);
					}
				}
				if (op == TBAdd || op == TBSub || op == TBMul || op == TBDiv || op == TBMod) {
					var lTyA = effectiveTypeOfExpr(rl);
					var rTyA = effectiveTypeOfExpr(rr);
					if (lTyA != null && !isNarrowedIdent(rl)) {
						switch (unwrapRefType(lTyA).inner) {
							case TTyNullable(optIn) if (switch (optIn) { case TTyFloat(_, _) | TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; }):
								rl = unwrapOptionExpr(rl, optIn, rl.span);
								lTyA = optIn;
							case _:
						}
					}
					if (rTyA != null && !isNarrowedIdent(rr)) {
						switch (unwrapRefType(rTyA).inner) {
							case TTyNullable(optIn) if (switch (optIn) { case TTyFloat(_, _) | TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; }):
								rr = unwrapOptionExpr(rr, optIn, rr.span);
								rTyA = optIn;
							case _:
						}
					}
					var lFloatTy = lTyA == null ? null : switch (unwrapRefType(lTyA).inner) { case TTyFloat(_, _): unwrapRefType(lTyA).inner; case _: null; };
					var rFloatTy = rTyA == null ? null : switch (unwrapRefType(rTyA).inner) { case TTyFloat(_, _): unwrapRefType(rTyA).inner; case _: null; };
					var lIsInt = (lTyA != null && switch (unwrapRefType(lTyA).inner) { case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; })
						|| switch (rl.kind) { case ELit(TLInt(_, _, _)): true; case EBinary(_, a, b): switch (a.kind) { case ELit(TLInt(_, _, _)): switch (b.kind) { case ELit(TLInt(_, _, _)): true; case _: false; }; case _: false; }; case _: false; };
					var rIsInt = (rTyA != null && switch (unwrapRefType(rTyA).inner) { case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; })
						|| switch (rr.kind) { case ELit(TLInt(_, _, _)): true; case EBinary(_, a, b): switch (a.kind) { case ELit(TLInt(_, _, _)): switch (b.kind) { case ELit(TLInt(_, _, _)): true; case _: false; }; case _: false; }; case _: false; };
					var isRoundCall = function(ex:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
						return switch (ex.kind) {
							case ECall(TCTMethod(_, "round" | "floor" | "ceil"), []): true;
							case _: false;
						};
					};
					if (op == TBDiv && lIsInt && rIsInt && e.ty != null && switch (e.ty) { case TTyFloat(_, _): true; case _: false; }) {
						rl = CoreAst.mkExpr(ECast(rl, e.ty, TCNumeric), e.ty, rl.span);
						rr = CoreAst.mkExpr(ECast(rr, e.ty, TCNumeric), e.ty, rr.span);
					} else if (lIsInt && isRoundCall(rr)) {
						rr = CoreAst.mkExpr(ECast(rr, lTyA, TCNumeric), lTyA, rr.span);
					} else if (rIsInt && isRoundCall(rl)) {
						rl = CoreAst.mkExpr(ECast(rl, rTyA, TCNumeric), rTyA, rl.span);
					} else if (lFloatTy != null && rIsInt) {
						rr = CoreAst.mkExpr(ECast(rr, lFloatTy, TCNumeric), lFloatTy, rr.span);
					} else if (rFloatTy != null && lIsInt) {
						rl = CoreAst.mkExpr(ECast(rl, rFloatTy, TCNumeric), rFloatTy, rl.span);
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
				var rx = rewriteExpr(x, staticSigs, methodSigs);
				if (isNarrowedIdent(rx) && rx.ty != null) {
					switch (rx.ty) {
						case TTyNullable(optIn):
							rx = CoreAst.mkExpr(rx.kind, optIn, rx.span);
						case _:
					}
				}
				ECast(rx, ty, k);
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
					if (tFloat && !fFloat && !isAlreadyOptionExpr(rf)) rf = coerceValueToTarget(rf, rt.ty);
					else if (fFloat && !tFloat && !isAlreadyOptionExpr(rt)) rt = coerceValueToTarget(rt, rf.ty);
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
						var lKey = RustImports.toScreamingSnakeCase(clsName) + "_" + RustImports.toScreamingSnakeCase(n);
						var lEntry = staticLazyConsts.get(lKey);
						if (lEntry != null) {
							return {
								kind: threadLocalStatics.exists(lEntry.name)
									? EExt(REStaticMutexGet(lEntry.name))
									: EExt(REClone(CoreAst.mkExpr(EIdent(lEntry.name), lEntry.ty, sp))),
								ty: lEntry.ty != null ? lEntry.ty : e.ty,
								span: sp
							};
						} else {
							var mEntry = staticMutexConsts.get(lKey);
							if (mEntry != null) {
								return {
									kind: EExt(REStaticMutexGet(mEntry.name)),
									ty: mEntry.ty != null ? mEntry.ty : e.ty,
									span: sp
								};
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
				var rStmts = rewriteStmts(stmts, staticSigs, methodSigs);
				var rTail = tail == null ? null : rewriteExpr(tail, staticSigs, methodSigs);
				if (rTail != null) {
					switch (rTail.kind) {
						case ECall(TCTClosure(callee), boundArgs):
							var cInner = switch (callee.kind) {
								case EExt(REBorrowCall(inner, _)): inner;
								case _: callee;
							};
							var cTy = effectiveTypeOfExpr(cInner);
							if (cTy == null) {
								for (st in rStmts) {
									switch (st) {
										case SLocal(ln, lt, _, lInit, _) if (ln == switch (cInner.kind) { case EIdent(id): id; case _: ""; }):
											if (lt != null) {
												cTy = lt;
											} else if (lInit != null) {
												cTy = switch (lInit.kind) {
													case EExt(REBorrowCall(bInner, _)): effectiveTypeOfExpr(bInner);
													case _: effectiveTypeOfExpr(lInit);
												};
											}
										case _:
									}
								}
							}
							var fnParams:Null<Array<TFnParamType<RustTyExt>>> = cTy == null ? null : switch (unwrapRefType(cTy).inner) {
								case TTyFn(ps, _): ps;
								case TTyExt(RTRcRefCell(TTyFn(ps, _))): ps;
								case _: null;
							};
							var clsSig:Null<Array<ParamSig>> = null;
							if (fnParams != null) {
								var psList:Array<ParamSig> = [];
								for (pt in fnParams) psList.push({ty: pt.ty, isOptional: pt.isOptional});
								clsSig = psList;
							} else {
								var dynFnStr:Null<String> = cTy == null ? null : switch (unwrapRefType(cTy).inner) {
									case TTyExt(RTRcRefCell(TTyNamed("FnMut", df, _))): df;
									case TTyNamed("FnMut", df, _): df;
									case _: null;
								};
								if (dynFnStr != null && StringTools.startsWith(dynFnStr, "dyn FnMut(")) {
									var closeIdx = -1;
									var depth = 0;
									var pStart = "dyn FnMut(".length;
									var parts:Array<String> = [];
									var curStart = pStart;
									for (ci in pStart...dynFnStr.length) {
										var ch = dynFnStr.charAt(ci);
										if (ch == "(" || ch == "<" || ch == "[") depth++;
										else if (ch == "]") depth--;
										else if (ch == ">" && (ci == 0 || dynFnStr.charAt(ci - 1) != "-")) depth--;
										else if (ch == ")") {
											if (depth == 0) {
												var seg = StringTools.trim(dynFnStr.substr(curStart, ci - curStart));
												if (seg.length > 0) parts.push(seg);
												closeIdx = ci;
												break;
											}
											depth--;
										} else if (ch == "," && depth == 0) {
											parts.push(StringTools.trim(dynFnStr.substr(curStart, ci - curStart)));
											curStart = ci + 1;
										}
									}
									if (closeIdx >= 0 && parts.length > 0) {
										var psList:Array<ParamSig> = [];
										for (ptStr in parts) {
											if (StringTools.startsWith(ptStr, "Option<") && StringTools.endsWith(ptStr, ">")) {
												var innerStr = ptStr.substr(7, ptStr.length - 8);
												var innerTy:TType<RustTyExt> = innerStr == "String" ? TTyScalar(TSString) : innerStr == "i32" ? TTyScalar(TSInt32) : innerStr == "f64" ? TTyFloat(64, bir.IrTypes.FloatRole.FRNone) : innerStr == "bool" ? TTyScalar(TSBool) : TTyNamed(innerStr, innerStr, []);
												psList.push({ty: TTyNullable(innerTy), isOptional: true});
											} else {
												psList.push({ty: TTyNamed(ptStr, ptStr, []), isOptional: false});
											}
										}
										clsSig = psList;
									}
								}
							}
							if (clsSig != null) {
								var argTargets = new Map<String, TType<RustTyExt>>();
								var limit = boundArgs.length < clsSig.length ? boundArgs.length : clsSig.length;
								for (ai in 0...limit) {
									switch (boundArgs[ai].kind) {
										case EIdent(an) if (StringTools.startsWith(an, "__arg")):
											argTargets.set(an, unwrapRefType(clsSig[ai].ty).inner);
										case _:
									}
								}
								if (argTargets.keys().hasNext()) {
									var patchedStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
									for (st in rStmts) {
										switch (st) {
											case SLocal(ln, lt, lm, lInit, lsp) if (lInit != null && argTargets.exists(ln)):
												patchedStmts.push(SLocal(ln, lt, lm, coerceValueToTarget(lInit, argTargets.get(ln)), lsp));
											case _:
												patchedStmts.push(st);
										}
									}
									rStmts = patchedStmts;
								}
							}
						case _:
					}
				}
				var isErrRet = function(ex:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
					if (ex == null) return false;
					return switch (ex.kind) {
						case ECall(TCTFreeFunc("Err", _), _) | ECall(TCTStaticMethod("Result", "Err"), _): true;
						case _: false;
					};
				};
				if (rTail == null && rStmts.length >= 1) {
					if (rStmts.length >= 2) {
						switch ([rStmts[rStmts.length - 2], rStmts[rStmts.length - 1]]) {
							case [SIf(ic, [SReturn(rv1, _)], null, isp), SReturn(rv2, _)] if (!isErrRet(rv1) && !isErrRet(rv2)):
								var prefix = rStmts.slice(0, rStmts.length - 2);
								var ifExpr = CoreAst.mkExpr(EExt(REIfExpr(ic, rv1, rv2)), rv2 != null ? rv2.ty : rv1.ty, isp);
								if (prefix.length == 0) return ifExpr;
								return CoreAst.mkExpr(EBlockExpr(prefix, ifExpr), ifExpr.ty, sp);
							case _:
						}
					}
					switch (rStmts[rStmts.length - 1]) {
						case SReturn(rv, _) if (rv != null && !isErrRet(rv) && rStmts.length == 2 && switch (rStmts[0]) { case SLocal(_, _, _, _, _): true; case _: false; }):
							var prefix = rStmts.slice(0, rStmts.length - 1);
							return CoreAst.mkExpr(EBlockExpr(prefix, rv), rv.ty, sp);
						case _:
					}
				}
				EBlockExpr(rStmts, rTail);
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(m, inner): RERef(m, rewriteExpr(inner, staticSigs, methodSigs));
					case REDeref(inner): REDeref(rewriteExpr(inner, staticSigs, methodSigs));
					case REClone(inner): REClone(rewriteExpr(inner, staticSigs, methodSigs));
					case REBorrowCall(inner, m): REBorrowCall(rewriteExpr(inner, staticSigs, methodSigs), m);
					case RERcRefCellNew(inner):
						var ri = rewriteExpr(inner, staticSigs, methodSigs);
						var isRcTy = function(t:Null<TType<RustTyExt>>):Bool {
							return t != null && switch (unwrapRefType(t).inner) {
								case TTyExt(RTRcRefCell(_)): true;
								case _: false;
							};
						};
						switch (ri.kind) {
							case EExt(REMatchArm(mSubj, mArms)):
								var subjOptRc = false;
								var mSubjTy = effectiveTypeOfExpr(mSubj);
								if (mSubjTy != null) switch (unwrapRefType(mSubjTy).inner) {
									case TTyNullable(si): subjOptRc = isRcTy(si);
									case _:
								}
								var anyRc = false;
								for (a in mArms) {
									var someBind:Null<String> = switch (a.pat) {
										case PEnum("Option", "Some", [PBind(bn, _)]): bn;
										case _: null;
									};
									var valIsBoundRc = subjOptRc && someBind != null && switch (a.value.kind) {
										case EIdent(vn) if (vn == someBind): true;
										case EExt(REClone(ci)) if (switch (ci.kind) { case EIdent(vn) if (vn == someBind): true; case _: false; }): true;
										case _: false;
									};
									if (valIsBoundRc || isRcTy(effectiveTypeOfExpr(a.value))) anyRc = true;
								}
								if (anyRc) {
									var isNoneTail = function(ex:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
										var cur = ex;
										while (cur != null) {
											switch (cur.kind) {
												case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): return true;
												case EBlockExpr(stmts, tail):
													if (tail != null) { cur = tail; }
													else if (stmts.length > 0) {
														switch (stmts[stmts.length - 1]) {
															case SExpr(le, _): cur = le;
															case _: return false;
														}
													} else return false;
												case _: return false;
											}
										}
										return false;
									};
									var anyOpt = false;
									for (a in mArms) {
										if (isNoneTail(a.value)) anyOpt = true;
									}
									var newArms = [];
									for (a in mArms) {
										var someBind:Null<String> = switch (a.pat) {
											case PEnum("Option", "Some", [PBind(bn, _)]): bn;
											case _: null;
										};
										var valIsBoundRc = subjOptRc && someBind != null && switch (a.value.kind) {
											case EIdent(vn) if (vn == someBind): true;
											case EExt(REClone(ci)) if (switch (ci.kind) { case EIdent(vn) if (vn == someBind): true; case _: false; }): true;
											case _: false;
										};
										var isRc = valIsBoundRc || isRcTy(effectiveTypeOfExpr(a.value));
										var newVal = if (anyOpt && isNoneTail(a.value)) {
											a.value;
										} else if (isDivergingExpr(a.value)) {
											a.value;
										} else {
											var rcVal = isRc ? a.value : CoreAst.mkExpr(EExt(RERcRefCellNew(a.value)), e.ty, a.value.span);
											anyOpt ? CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [rcVal]), TTyNullable(e.ty), a.value.span) : rcVal;
										};
										newArms.push({pat: a.pat, guard: a.guard, value: newVal});
									}
									if (anyOpt) {
										return CoreAst.mkExpr(EExt(REMatchArm(mSubj, newArms)), TTyNullable(e.ty), sp);
									}
									REMatchArm(mSubj, newArms);
								} else {
									RERcRefCellNew(ri);
								}
							case EExt(REIfExpr(c, t, f)) if (f != null):
								var tRc = isRcTy(effectiveTypeOfExpr(t));
								var fRc = isRcTy(effectiveTypeOfExpr(f));
								if (tRc || fRc) {
									var nt = (tRc || isDivergingExpr(t)) ? t : CoreAst.mkExpr(EExt(RERcRefCellNew(t)), e.ty, t.span);
									var nf = (fRc || isDivergingExpr(f)) ? f : CoreAst.mkExpr(EExt(RERcRefCellNew(f)), e.ty, f.span);
									REIfExpr(c, nt, nf);
								} else {
									RERcRefCellNew(ri);
								}
							case ECond(c, t, f):
								var tRc = isRcTy(effectiveTypeOfExpr(t));
								var fRc = isRcTy(effectiveTypeOfExpr(f));
								if (tRc || fRc) {
									var nt = (tRc || isDivergingExpr(t)) ? t : CoreAst.mkExpr(EExt(RERcRefCellNew(t)), e.ty, t.span);
									var nf = (fRc || isDivergingExpr(f)) ? f : CoreAst.mkExpr(EExt(RERcRefCellNew(f)), e.ty, f.span);
									return CoreAst.mkExpr(ECond(c, nt, nf), e.ty, sp);
								} else {
									RERcRefCellNew(ri);
								}
							case _:
								RERcRefCellNew(ri);
						}
					case REBoxNew(inner): REBoxNew(rewriteExpr(inner, staticSigs, methodSigs));
					case REPathCall(segs, pArgs):
						var rp:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (a in pArgs) rp.push(rewriteExpr(a, staticSigs, methodSigs));
						if (segs.length >= 2 && (segs[segs.length - 1] == "array_index_of" || segs[segs.length - 1] == "array_slice") && rp.length >= 1) {
							var a0 = rp[0];
							var a0Ref = switch (a0.kind) { case EExt(RERef(_, _)): true; case _: a0.ty != null && unwrapRefType(a0.ty).isRef; };
							if (!a0Ref) {
								var src = switch (a0.kind) { case EExt(REClone(inner)): inner; case _: a0; };
								rp[0] = CoreAst.mkExpr(EExt(RERef(false, src)), src.ty, a0.span);
							}
							if (segs[segs.length - 1] == "array_index_of" && rp.length >= 2) {
								var arrTy = effectiveTypeOfExpr(rp[0]);
								var elemTy = arrTy != null ? switch (unwrapRefType(arrTy).inner) { case TTyArray(et, _): et; case _: null; } : null;
								var elemIsOpt = elemTy != null && switch (elemTy) { case TTyNullable(_): true; case _: false; };
								var a1Ty = effectiveTypeOfExpr(rp[1]);
								if (elemTy != null && !elemIsOpt && a1Ty != null && !isNarrowedIdent(rp[1])) {
									switch (unwrapRefType(a1Ty).inner) {
										case TTyNullable(optIn):
											rp[1] = unwrapOptionExpr(rp[1], optIn, rp[1].span);
										case _:
									}
								}
							}
						}
						if (segs.length >= 2 && segs[segs.length - 1] == "str_from_char_code" && rp.length >= 1) {
							var rawA0 = switch (rp[0].kind) { case EExt(REClone(i)) | EExt(RERef(_, i)): i; case _: rp[0]; };
							var a0Ty = rawA0.ty != null ? rawA0.ty : effectiveTypeOfExpr(rp[0]);
							if (a0Ty != null) {
								switch (unwrapRefType(a0Ty).inner) {
									case TTyNullable(optIn):
										rp[0] = unwrapOptionExpr(rp[0], optIn, rp[0].span);
									case _:
								}
							}
						}
						REPathCall(segs, rp);
					case REStructLit(n, fields, spread):
						var sKey = n == "Self" && currentStructName != null ? currentStructName : n;
						var isAnonStruct = StringTools.startsWith(sKey, "AnonStruct_");
						var fMap = structFields.get(sKey);
						var rf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (f in fields) {
							var fv = rewriteExpr(f.value, staticSigs, methodSigs);
							if (fMap != null && fMap.exists(f.name) && !isAnonStruct) {
								var fTy = fMap.get(f.name);
								if (sKey == "BirResult::Ok" && f.name == "value" && e.ty != null) {
									switch (unwrapRefType(e.ty).inner) {
										case TTyNamed(_, "BirResult", [okTy, _]): fTy = okTy;
										case _:
									}
								} else if (sKey == "BirResult::Err" && f.name == "error" && e.ty != null) {
									switch (unwrapRefType(e.ty).inner) {
										case TTyNamed(_, "BirResult", [_, errTy]): fTy = errTy;
										case _:
									}
								}
								fv = coerceValueToTarget(fv, fTy);
								switch (fTy) {
									case TTyNullable(optInner):
										if (!isAlreadyOptionExpr(fv)) {
											var ufv = switch (fv.kind) { case EExt(RERef(_, inner)): inner; case _: fv; };
											fv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coerceValueToTarget(ufv, optInner)]), fTy, fv.span);
										}
									case _:
										switch (fv.kind) {
											case ECall(TCTFreeFunc("Some", _), [someInner]):
												fv = someInner;
											case _:
												var fvEff = effectiveTypeOfExpr(fv);
												if (fvEff != null && !isNarrowedIdent(fv)) {
													switch (unwrapRefType(fvEff).inner) {
														case TTyNullable(optIn):
															fv = unwrapOptionExpr(fv, optIn, fv.span);
														case _:
													}
												}
										}
								}
							}
							recordCoalescedParamDefault(fv);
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
									var okPayloadTy:Null<TType<RustTyExt>> = if (a.enumName == "Result" && rSubj.ty != null) {
										switch (unwrapRefType(rSubj.ty).inner) {
											case TTyResult(ot, _): ot;
											case TTyNamed(_, "Result", tps) if (tps.length >= 1): tps[0];
											case _: null;
										}
									} else null;
									var okIsOpt = okPayloadTy != null && switch (unwrapRefType(okPayloadTy).inner) {
										case TTyNullable(_): true;
										case _: false;
									};
									for (af in a.fields) {
										if (okPayloadTy != null) {
											localTypes.set(af.bind, okPayloadTy);
										}
										if (okIsOpt) {
											narrowedLocals.remove(af.bind);
										} else {
											narrowedLocals.set(af.bind, true);
										}
									}
								}
							}
							var rv = rewriteExpr(a.value, staticSigs, methodSigs);
							if (isFloatMatch) rv = coerceValueToTarget(rv, e.ty);
							narrowedLocals = prevN;
							localTypes = prevL;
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
							switch ([arms[0].pat, arms[1].pat, arms[1].value.kind]) {
								case [PEnum(_, "Some", _), PWildcard | PEnum(_, "None", []), EIdent(fbName)] if (coalescedParamDefaults.exists(fbName)):
									var defExpr = coalescedParamDefaults.get(fbName);
									var someDef = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [defExpr]), arms[1].value.ty, arms[1].value.span);
									var orCall = CoreAst.mkExpr(ECall(TCTMethod(arms[1].value, "or"), [someDef]), arms[1].value.ty, arms[1].value.span);
									var newArms = [arms[0], {pat: arms[1].pat, guard: arms[1].guard, value: orCall}];
									arms = newArms;
								case _:
							}
							var subjIdent = switch (subj.kind) {
								case EIdent(n): n;
								case EExt(REClone(inner)):
									switch (inner.kind) {
										case EIdent(n2): n2;
										case _: null;
									}
								case _: null;
							};
							var subjIsNonNull = subjIdent != null && localTypes.exists(subjIdent) && switch (unwrapRefType(localTypes.get(subjIdent)).inner) {
								case TTyScalar(_) | TTyFloat(_, _) | TTyNamed(_, _, _) | TTyArray(_, _): true;
								case _: false;
							};
							if (subjIdent != null && (narrowedLocals.exists(subjIdent) || subjIsNonNull)) {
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
							var isOkArm = switch (a.pat) { case PEnum(_, "Ok", _): true; case _: false; };
							if (bindNames.length > 0) {
								narrowedLocals = copyMapBool(narrowedLocals);
								localTypes = copyMapTy(localTypes);
								var okPayloadTy:Null<TType<RustTyExt>> = if (isOkArm && subj.ty != null) {
									switch (unwrapRefType(subj.ty).inner) {
										case TTyResult(ot, _): ot;
										case TTyNamed(_, "Result", tps) if (tps.length >= 1): tps[0];
										case _: null;
									}
								} else null;
								var okIsOpt = okPayloadTy != null && switch (unwrapRefType(okPayloadTy).inner) {
									case TTyNullable(_): true;
									case _: false;
								};
								for (bn in bindNames) {
									if (okPayloadTy != null) {
										localTypes.set(bn, okPayloadTy);
									}
									if (okIsOpt) {
										narrowedLocals.remove(bn);
									} else {
										markNarrowed(bn);
									}
								}
							}
							var rv = rewriteExpr(a.value, staticSigs, methodSigs);
							if (isFloatMatch) rv = coerceValueToTarget(rv, e.ty);
							narrowedLocals = prevN;
							localTypes = prevL;
							ra.push({
								pat: a.pat,
								guard: a.guard == null ? null : rewriteExpr(a.guard, staticSigs, methodSigs),
								value: rv
							});
						}
						var rSubj = rewriteExpr(subj, staticSigs, methodSigs);
						var subjIsRefOpt = rSubj.ty != null && switch (rSubj.ty) {
							case TTyExt(RTRef(_, _, TTyNullable(_))): true;
							case _: false;
						};
						if (!subjIsRefOpt) {
							var sEff = effectiveTypeOfExpr(rSubj);
							subjIsRefOpt = sEff != null && switch (sEff) {
								case TTyExt(RTRef(_, _, TTyNullable(_))): true;
								case _: false;
							};
						}
						if (subjIsRefOpt && switch (rSubj.kind) { case EExt(REClone(_)): false; case _: true; }) {
							rSubj = CoreAst.mkExpr(EExt(REClone(rSubj)), rSubj.ty, rSubj.span);
						}
						var matchIsOpt = (e.ty != null && switch (e.ty) { case TTyNullable(_): true; case _: false; });
						if (!matchIsOpt && e.ty == null) {
							for (arm in ra) {
								if (switch (arm.value.kind) { case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): true; case _: false; }) {
									matchIsOpt = true;
									break;
								}
							}
						}
						if (matchIsOpt) {
							var optInnerTy:Null<TType<RustTyExt>> = (e.ty != null) ? switch (e.ty) { case TTyNullable(it): it; case _: null; } : null;
							var optTarget:Null<TType<RustTyExt>> = (e.ty != null && switch (e.ty) { case TTyNullable(_): true; case _: false; })
								? e.ty
								: null;
							if (optTarget == null) {
								for (arm in ra) {
									if (!isDivergingExpr(arm.value) && !isAlreadyOptionExpr(arm.value) && arm.value.ty != null) {
										optInnerTy = arm.value.ty;
										optTarget = TTyNullable(arm.value.ty);
										break;
									}
								}
							}
							for (i in 0...ra.length) {
								var rv = ra[i].value;
								var shadowedSomeBind = false;
								switch ([ra[i].pat, rv.kind]) {
									case [PEnum(_, "Some", [PBind(bn, _)]), EIdent(vn)] if (bn == vn):
										shadowedSomeBind = true;
									case _:
								}
								if (shadowedSomeBind || (!isDivergingExpr(rv) && !isAlreadyOptionExpr(rv))) {
									var handled = false;
									switch (rv.kind) {
										case EExt(REIfExpr(ic, it, iff)) if (iff != null && (isAlreadyOptionExpr(it) || isAlreadyOptionExpr(iff))):
											var wrapBranch = function(br:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
												if (isDivergingExpr(br) || isAlreadyOptionExpr(br)) return br;
												var uBr = switch (br.kind) { case EExt(RERef(_, inner)): inner; case _: br; };
												var cBr = optInnerTy != null ? coerceValueToTarget(uBr, optInnerTy) : uBr;
												var wTy = optTarget != null ? optTarget : TTyNullable(cBr.ty);
												return CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [cBr]), wTy, br.span);
											};
											var wrappedTy = optTarget != null ? optTarget : TTyNullable(rv.ty);
											ra[i] = {pat: ra[i].pat, guard: ra[i].guard, value: CoreAst.mkExpr(EExt(REIfExpr(ic, wrapBranch(it), wrapBranch(iff))), wrappedTy, rv.span)};
											handled = true;
										case EExt(REStructEnumMatch(mSubj, mArms)):
											var isNoneTailS = function(ex:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
												var cur = ex;
												while (cur != null) {
													switch (cur.kind) {
														case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): return true;
														case EBlockExpr(stmts, tail):
															if (tail != null) cur = tail;
															else if (stmts.length > 0) switch (stmts[stmts.length - 1]) {
																case SExpr(le, _): cur = le;
																case _: return false;
															} else return false;
														case _: return false;
													}
												}
												return false;
											};
											var sHasNone = false;
											for (ma in mArms) if (isNoneTailS(ma.value)) sHasNone = true;
											if (sHasNone) {
												var wrappedTy = optTarget != null ? optTarget : TTyNullable(rv.ty);
												var newSArms:Array<RustStructEnumArm> = [];
												for (ma in mArms) {
													var mVal = if (isDivergingExpr(ma.value) || isNoneTailS(ma.value) || isAlreadyOptionExpr(ma.value)) {
														ma.value;
													} else {
														var uMv = switch (ma.value.kind) { case EExt(RERef(_, inner)): inner; case _: ma.value; };
														var cMv = optInnerTy != null ? coerceValueToTarget(uMv, optInnerTy) : uMv;
														CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [cMv]), wrappedTy, ma.value.span);
													};
													newSArms.push({enumName: ma.enumName, variantName: ma.variantName, fields: ma.fields, isWildcard: ma.isWildcard, value: mVal});
												}
												ra[i] = {pat: ra[i].pat, guard: ra[i].guard, value: CoreAst.mkExpr(EExt(REStructEnumMatch(mSubj, newSArms)), wrappedTy, rv.span)};
												handled = true;
											}
										case EExt(REMatchArm(mSubj, mArms)):
											var isNoneTailM = function(ex:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
												var cur = ex;
												while (cur != null) {
													switch (cur.kind) {
														case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): return true;
														case EBlockExpr(stmts, tail):
															if (tail != null) cur = tail;
															else if (stmts.length > 0) switch (stmts[stmts.length - 1]) {
																case SExpr(le, _): cur = le;
																case _: return false;
															} else return false;
														case _: return false;
													}
												}
												return false;
											};
											var mHasNone = false;
											for (ma in mArms) if (isNoneTailM(ma.value)) mHasNone = true;
											if (mHasNone) {
												var wrappedTy = optTarget != null ? optTarget : TTyNullable(rv.ty);
												var newMArms = [];
												for (ma in mArms) {
													var mVal = if (isDivergingExpr(ma.value) || isNoneTailM(ma.value) || isAlreadyOptionExpr(ma.value)) {
														ma.value;
													} else {
														var uMv = switch (ma.value.kind) { case EExt(RERef(_, inner)): inner; case _: ma.value; };
														var cMv = optInnerTy != null ? coerceValueToTarget(uMv, optInnerTy) : uMv;
														CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [cMv]), wrappedTy, ma.value.span);
													};
													newMArms.push({pat: ma.pat, guard: ma.guard, value: mVal});
												}
												ra[i] = {pat: ra[i].pat, guard: ra[i].guard, value: CoreAst.mkExpr(EExt(REMatchArm(mSubj, newMArms)), wrappedTy, rv.span)};
												handled = true;
											}
										case _:
									}
									if (!handled) {
										var tailExpr = rv;
										while (tailExpr != null) {
											switch (tailExpr.kind) {
												case EBlockExpr(_, bt) if (bt != null): tailExpr = bt;
												case EBlockExpr(bs, null) if (bs.length > 0):
													switch (bs[bs.length - 1]) {
														case SExpr(se, _): tailExpr = se;
														case _: tailExpr = null;
													}
												case _: break;
											}
										}
										var tailIsAlreadyOpt = tailExpr != null && switch (tailExpr.kind) {
											case EExt(REIfExpr(_, it, iff)) if (iff != null && (isAlreadyOptionExpr(it) || isAlreadyOptionExpr(iff))): true;
											case EExt(REMatchArm(_, mArms)):
												var anyOpt = false;
												for (ma in mArms) {
													if (isAlreadyOptionExpr(ma.value)) anyOpt = true;
													if (switch (ma.value.kind) { case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): true; case _: false; }) anyOpt = true;
													switch (ma.value.kind) {
														case EExt(REIfExpr(_, it2, iff2)) if (iff2 != null && (isAlreadyOptionExpr(it2) || isAlreadyOptionExpr(iff2))): anyOpt = true;
														case _:
													}
												}
												anyOpt;
											case _: tailExpr != rv && isAlreadyOptionExpr(tailExpr);
										};
										if (tailIsAlreadyOpt) {
											handled = true;
										}
									}
									if (!handled) {
										var unwrappedRv = switch (rv.kind) { case EExt(RERef(_, inner)): inner; case _: rv; };
										var coercedRv = (!shadowedSomeBind && optInnerTy != null) ? coerceValueToTarget(unwrappedRv, optInnerTy) : unwrappedRv;
										var wrappedTy = optTarget != null ? optTarget : TTyNullable(coercedRv.ty);
										var wrappedRv = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [coercedRv]), wrappedTy, rv.span);
										ra[i] = {pat: ra[i].pat, guard: ra[i].guard, value: wrappedRv};
									}
								}
							}
						}
						REMatchArm(rSubj, ra);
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
							if (tFloat && !fFloat && !isAlreadyOptionExpr(rf)) rf = coerceValueToTarget(rf, rt.ty);
							else if (fFloat && !tFloat && !isAlreadyOptionExpr(rt)) rt = coerceValueToTarget(rt, rf.ty);
							var eIsNullable = e.ty != null && switch (e.ty) { case TTyNullable(_): true; case _: false; };
							var branchOpt = rf != null && (isAlreadyOptionExpr(rt) || isAlreadyOptionExpr(rf));
							if (branchOpt && !eIsNullable) {
								var optInner = e.ty;
								if (optInner == null) {
									var tTy = effectiveTypeOfExpr(rt);
									var fTy = effectiveTypeOfExpr(rf);
									optInner = tTy != null ? switch (tTy) { case TTyNullable(i): i; case _: tTy; } : (fTy != null ? switch (fTy) { case TTyNullable(i): i; case _: fTy; } : null);
								}
								if (optInner != null) {
									return CoreAst.mkExpr(EExt(REIfExpr(rc, rt, rf)), TTyNullable(optInner), sp);
								}
							}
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
					case REStaticMutexGet(n):
						var mEntry = staticMutexConsts.get(n.toUpperCase());
						if (mEntry == null) mEntry = staticLazyConsts.get(n.toUpperCase());
						if (mEntry != null && mEntry.ty != null) {
							return {kind: EExt(REStaticMutexGet(n)), ty: mEntry.ty, span: sp};
						}
						REStaticMutexGet(n);
					case REStaticMutexSet(n, v):
						var rv = rewriteExpr(v, staticSigs, methodSigs);
						var mEntry = staticMutexConsts.get(n.toUpperCase());
						if (mEntry != null && mEntry.ty != null) {
							rv = coerceValueToTarget(rv, mEntry.ty);
						}
						REStaticMutexSet(n, rv);
					case REBlockUnit(stmts): REBlockUnit(rewriteStmts(stmts, staticSigs, methodSigs));
					case REUnsafe(stmts): REUnsafe(rewriteStmts(stmts, staticSigs, methodSigs));
					case REMoveClosure(ps, rt, body):
						var prevRet = currentRetTy;
						if (rt != null) currentRetTy = rt;
						var rBody = rewriteStmts(body, staticSigs, methodSigs);
						currentRetTy = prevRet;
						REMoveClosure(ps, rt, rBody);
					case REBorrowClosure(ps, rt, body):
						var prevRet = currentRetTy;
						if (rt != null) currentRetTy = rt;
						var rBody = rewriteStmts(body, staticSigs, methodSigs);
						currentRetTy = prevRet;
						REBorrowClosure(ps, rt, rBody);
					case other: other;
				});
			case other: other;
		};
		return {kind: kind, ty: e.ty, span: sp};
	}

	function extractRootIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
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

	function stmtsAssignToIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, target:String):Bool {
		for (s in stmts) {
			if (stmtAssignsToIdent(s, target)) return true;
		}
		return false;
	}

	function stmtAssignsToIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, target:String):Bool {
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

	function substReadIdentInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		fromName:String,
		toName:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) out.push(substReadIdentInStmt(s, fromName, toName));
		return out;
	}

	function substReadIdentInStmt(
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
					case RSRecFn(rn, rp, rr, rb):
						RSRecFn(rn, rp, rr, substReadIdentInStmts(rb, fromName, toName));
				});
			case _: s;
		};
	}

	function substReadIdentInExpr(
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
					case REBorrowClosure(ps, rt, body): REBorrowClosure(ps, rt, substReadIdentInStmts(body, fromName, toName));
					case other: other;
				});
			case other: other;
		};
		return {kind: kind, ty: e.ty, span: e.span};
	}

	function cloneSelfInReturnExpr(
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

	function exprReturnsNone(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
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

	function unwrapCloneRef(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EExt(REClone(inner)) | EExt(RERef(_, inner)): cur = inner;
				case _: break;
			}
		}
		return cur;
	}

	function tryRewriteOptionIfExpr(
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
					case EIdent(identName) if (isOptionLocal(identName)):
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
					case EIdent(identName) if (isOptionLocal(identName)):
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
					var rfInSome = rewriteExpr(f, staticSigs, methodSigs);
					narrowedLocals = prevN;
					localTypes = prevL;
					var rf = rewriteExpr(f, staticSigs, methodSigs);
					var innerIf = CoreAst.mkExpr(EExt(REIfExpr(guardExpr, rt, rfInSome)), outTy, sp);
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

	function isFieldAccessMatch(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, objName:String, fieldName:String):Bool {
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

	function substFieldInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		objName:String,
		fieldName:String,
		toName:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) out.push(substFieldInStmt(s, objName, fieldName, toName));
		return out;
	}

	function substFieldInStmt(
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
			case SDoWhile(b, c, sp):
				SDoWhile(substFieldInStmts(b, objName, fieldName, toName), substFieldInExpr(c, objName, fieldName, toName), sp);
			case SForIter(itN, it, b, sp):
				SForIter(itN, substFieldInExpr(it, objName, fieldName, toName), substFieldInStmts(b, objName, fieldName, toName), sp);
			case SForRange(itN, st, en, inc, b, sp):
				SForRange(itN, substFieldInExpr(st, objName, fieldName, toName), substFieldInExpr(en, objName, fieldName, toName), inc, substFieldInStmts(b, objName, fieldName, toName), sp);
			case STryCatch(tb, en, ct, cb, fb, sp):
				STryCatch(substFieldInStmts(tb, objName, fieldName, toName), en, ct, substFieldInStmts(cb, objName, fieldName, toName), fb == null ? null : substFieldInStmts(fb, objName, fieldName, toName), sp);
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
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(p, init, eb): RSLetElse(p, substFieldInExpr(init, objName, fieldName, toName), substFieldInStmts(eb, objName, fieldName, toName));
					case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g == null ? null : substFieldInExpr(g, objName, fieldName, toName), substFieldInStmts(b, objName, fieldName, toName));
					case RSMutAssign(t, v): RSMutAssign(t, substFieldInExpr(v, objName, fieldName, toName));
					case RSLoop(b): RSLoop(substFieldInStmts(b, objName, fieldName, toName));
					case RSExprTail(e): RSExprTail(substFieldInExpr(e, objName, fieldName, toName));
					case RSThrowPanic(v): RSThrowPanic(substFieldInExpr(v, objName, fieldName, toName));
					case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(substFieldInStmts(tb, objName, fieldName, toName), en, ct, substFieldInStmts(cb, objName, fieldName, toName));
					case RSTryCatchMultiPanic(tb, cs):
						RSTryCatchMultiPanic(substFieldInStmts(tb, objName, fieldName, toName), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: substFieldInStmts(c.body, objName, fieldName, toName)}]);
					case RSRecFn(rn, rp, rr, rb): RSRecFn(rn, rp, rr, substFieldInStmts(rb, objName, fieldName, toName));
				});
			case SBreak(_) | SContinue(_) | SComment(_): s;
		};
	}

	function substFieldInExpr(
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
				var isStr = r.ty != null && switch (unwrapRefType(r.ty).inner) {
					case TTyScalar(TSString): true;
					case TTyNullable(TTyScalar(TSString)): true;
					case _: false;
				};
				var identExpr = CoreAst.mkExpr(EIdent(toName), r.ty, r.span);
				var lenCall = if (isStr) {
					var refExpr = CoreAst.mkExpr(EExt(RERef(false, identExpr)), r.ty, r.span);
					CoreAst.mkExpr(EExt(REPathCall(["crate", "boring_rt", "str_utf16_len"], [refExpr])), CoreAst.int32Type(), e.span);
				} else {
					CoreAst.mkExpr(ECall(TCTMethod(identExpr, "len"), []), CoreAst.int32Type(), e.span);
				};
				if (isStr) lenCall.kind else ECast(lenCall, CoreAst.int32Type(), TCNumeric);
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
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(substFieldInExpr(subj, objName, fieldName, toName), [
					for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: substFieldInExpr(a.value, objName, fieldName, toName)}
				]));
			case EExt(REDeref(inner)): EExt(REDeref(substFieldInExpr(inner, objName, fieldName, toName)));
			case EExt(RETryOp(inner)): EExt(RETryOp(substFieldInExpr(inner, objName, fieldName, toName)));
			case EExt(REBoxNew(inner)): EExt(REBoxNew(substFieldInExpr(inner, objName, fieldName, toName)));
			case EExt(RERcRefCellNew(inner)): EExt(RERcRefCellNew(substFieldInExpr(inner, objName, fieldName, toName)));
			case EExt(REBorrowCall(inner, m)): EExt(REBorrowCall(substFieldInExpr(inner, objName, fieldName, toName), m));
			case EExt(REVecWithCapacity(inner)): EExt(REVecWithCapacity(substFieldInExpr(inner, objName, fieldName, toName)));
			case EExt(RESliceLit(elems)): EExt(RESliceLit([for (el in elems) substFieldInExpr(el, objName, fieldName, toName)]));
			case EExt(REPathCall(segs, pArgs)): EExt(REPathCall(segs, [for (a in pArgs) substFieldInExpr(a, objName, fieldName, toName)]));
			case EExt(REBlockUnit(stmts)): EExt(REBlockUnit(substFieldInStmts(stmts, objName, fieldName, toName)));
			case EExt(REUnsafe(stmts)): EExt(REUnsafe(substFieldInStmts(stmts, objName, fieldName, toName)));
			case EExt(REMoveClosure(ps, rt, body)): EExt(REMoveClosure(ps, rt, substFieldInStmts(body, objName, fieldName, toName)));
			case EExt(REBorrowClosure(ps, rt, body)): EExt(REBorrowClosure(ps, rt, substFieldInStmts(body, objName, fieldName, toName)));
			case EExt(REStaticMutexSet(n, v)): EExt(REStaticMutexSet(n, substFieldInExpr(v, objName, fieldName, toName)));
			case EBlockExpr(stmts, tail): EBlockExpr(substFieldInStmts(stmts, objName, fieldName, toName), tail == null ? null : substFieldInExpr(tail, objName, fieldName, toName));
			case ELambda(ps, rt, body):
				ELambda(ps, rt, switch (body) {
					case TLBExpr(be): TLBExpr(substFieldInExpr(be, objName, fieldName, toName));
					case TLBBlock(bs): TLBBlock(substFieldInStmts(bs, objName, fieldName, toName));
				});
			case ERecordLit(tn, fields):
				ERecordLit(tn, [for (f in fields) {name: f.name, value: substFieldInExpr(f.value, objName, fieldName, toName)}]);
			case other: other;
		};
		return {kind: kind, ty: e.ty, span: e.span};
	}

	function isMutableCollectionType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, isReadOnly): !isReadOnly;
			case TTyNamed(fullName, localName, _):
				var name = localName != null && localName.length > 0 ? localName : fullName;
				name == "Map"
				|| name == "StringMap"
				|| name == "IntMap"
				|| name == "ObjectMap"
				|| name == "EnumValueMap"
				|| name == "HashMap"
				|| name == "BTreeMap"
				|| name == "HashSet"
				|| name == "BTreeSet"
				|| name == "Bytes"
				|| name == "StringBuf";
			case TTyExt(RTRef(_, _, inner)): isMutableCollectionType(inner);
			case _: false;
		};
	}

	function isMutatingCollectionMethod(name:String):Bool {
		return name == "push"
			|| name == "pop"
			|| name == "shift"
			|| name == "unshift"
			|| name == "insert"
			|| name == "remove"
			|| name == "splice"
			|| name == "resize"
			|| name == "clear"
			|| name == "reverse"
			|| name == "sort"
			|| name == "sort_by"
			|| name == "set"
			|| name == "set_value"
			|| name == "add"
			|| name == "add_byte"
			|| name == "add_char"
			|| name == "add_string"
			|| name == "add_sub"
			|| name == "blit"
			|| name == "fill"
			|| name == "retain"
			|| name == "truncate"
			|| name == "append";
	}

	function staticLazyKeyForExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		if (e == null) return null;
		return switch (e.kind) {
			case EQualifiedIdent(modName, ident):
				var k1 = RustImports.toScreamingSnakeCase(modName) + "_" + RustImports.toScreamingSnakeCase(ident);
				if (staticLazyConsts.exists(k1)) k1
				else {
					var k2 = RustImports.toScreamingSnakeCase(modName) + "_IMPL__" + RustImports.toScreamingSnakeCase(ident);
					staticLazyConsts.exists(k2) ? k2 : null;
				}
			case EField(recv, ident):
				switch (recv.kind) {
					case EIdent(modName):
						var k1 = RustImports.toScreamingSnakeCase(modName) + "_" + RustImports.toScreamingSnakeCase(ident);
						if (staticLazyConsts.exists(k1)) k1
						else {
							var k2 = RustImports.toScreamingSnakeCase(modName) + "_IMPL__" + RustImports.toScreamingSnakeCase(ident);
							staticLazyConsts.exists(k2) ? k2 : null;
						}
					case _: null;
				}
			case EIdent(ident):
				var k = ident.toUpperCase();
				staticLazyConsts.exists(k) ? k : null;
			case _: null;
		};
	}

	function promoteStaticLazyKey(key:Null<String>):Void {
		if (key == null) return;
		var entry = staticLazyConsts.get(key);
		if (entry != null && isMutableCollectionType(entry.ty)) {
			staticLazyConsts.remove(key);
			staticMutexConsts.set(key, entry);
			promotedMutexStatics.set(entry.name, true);
		}
	}

	function promoteMutatedStaticCollections(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Void {
		for (f in prog.files) {
			for (d in f.decls) {
				scanDeclForStaticMutation(d);
			}
		}
	}

	function scanDeclForStaticMutation(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (d) {
			case DClass(sdecl):
				if (sdecl.ctor != null && sdecl.ctor.body != null) scanStmtsForStaticMutation(sdecl.ctor.body);
				for (m in sdecl.methods) if (m.body != null) scanStmtsForStaticMutation(m.body);
				for (m in sdecl.staticMethods) if (m.body != null) scanStmtsForStaticMutation(m.body);
			case DFunc(fn):
				if (fn.body != null) scanStmtsForStaticMutation(fn.body);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in helpers) if (h.body != null) scanStmtsForStaticMutation(h.body);
				for (sh in staticHelpers) if (sh.body != null) scanStmtsForStaticMutation(sh.body);
				for (tc in cases) scanStmtsForStaticMutation(tc.body);
			case DExt(RDAttr(_, inner)):
				scanDeclForStaticMutation(inner);
			case DExt(RDImplBlock(_, _, methods, _)):
				for (m in methods) if (m.body != null) scanStmtsForStaticMutation(m.body);
			case DExt(RDTraitImpl(_, _, _, methods)):
				for (m in methods) if (m.body != null) scanStmtsForStaticMutation(m.body);
			case _:
		}
	}

	function scanStmtsForStaticMutation(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _):
					if (init != null) scanExprForStaticMutation(init);
				case SAssign(target, _, value, _):
					scanExprForStaticMutation(target);
					scanExprForStaticMutation(value);
				case SExpr(e, _):
					scanExprForStaticMutation(e);
				case SIf(cond, thenB, elseB, _):
					scanExprForStaticMutation(cond);
					scanStmtsForStaticMutation(thenB);
					if (elseB != null) scanStmtsForStaticMutation(elseB);
				case SWhile(cond, body, _):
					scanExprForStaticMutation(cond);
					scanStmtsForStaticMutation(body);
				case SDoWhile(body, cond, _):
					scanStmtsForStaticMutation(body);
					scanExprForStaticMutation(cond);
				case SForIter(_, iter, body, _):
					scanExprForStaticMutation(iter);
					scanStmtsForStaticMutation(body);
				case SForRange(_, start, end, _, body, _):
					scanExprForStaticMutation(start);
					scanExprForStaticMutation(end);
					scanStmtsForStaticMutation(body);
				case SSwitch(subj, arms, def, _):
					scanExprForStaticMutation(subj);
					for (a in arms) {
						if (a.guard != null) scanExprForStaticMutation(a.guard);
						scanStmtsForStaticMutation(a.body);
					}
					if (def != null) scanStmtsForStaticMutation(def);
				case STryCatch(tb, _, _, cb, fb, _):
					scanStmtsForStaticMutation(tb);
					scanStmtsForStaticMutation(cb);
					if (fb != null) scanStmtsForStaticMutation(fb);
				case SReturn(v, _):
					if (v != null) scanExprForStaticMutation(v);
				case SThrow(v, _):
					scanExprForStaticMutation(v);
				case SBlock(inner, _):
					scanStmtsForStaticMutation(inner);
				case SExt(ext):
					switch (ext) {
						case RSLetElse(_, init, eb):
							scanExprForStaticMutation(init);
							scanStmtsForStaticMutation(eb);
						case RSMatchArmBlock(_, g, b):
							if (g != null) scanExprForStaticMutation(g);
							scanStmtsForStaticMutation(b);
						case RSMutAssign(t, v):
							scanExprForStaticMutation(t);
							scanExprForStaticMutation(v);
						case RSLoop(b):
							scanStmtsForStaticMutation(b);
						case RSExprTail(e) | RSThrowPanic(e):
							scanExprForStaticMutation(e);
						case RSTryCatchPanic(tb, _, _, cb):
							scanStmtsForStaticMutation(tb);
							scanStmtsForStaticMutation(cb);
						case RSTryCatchMultiPanic(tb, cs):
							scanStmtsForStaticMutation(tb);
							for (c in cs) scanStmtsForStaticMutation(c.body);
						case RSRecFn(_, _, _, rb):
							scanStmtsForStaticMutation(rb);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		}
	}

	function scanExprForStaticMutation(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
		if (e == null) return;
		switch (e.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, mName):
						if (isMutatingCollectionMethod(mName)) {
							promoteStaticLazyKey(staticLazyKeyForExpr(recv));
						}
						scanExprForStaticMutation(recv);
					case TCTClosure(callee):
						scanExprForStaticMutation(callee);
					case _:
				}
				for (a in args) scanExprForStaticMutation(a);
			case EField(recv, _):
				scanExprForStaticMutation(recv);
			case EIndex(recv, idx):
				scanExprForStaticMutation(recv);
				scanExprForStaticMutation(idx);
			case EUnary(_, op):
				scanExprForStaticMutation(op);
			case EBinary(_, l, r):
				scanExprForStaticMutation(l);
				scanExprForStaticMutation(r);
			case EArrayLit(es) | ETupleLit(es):
				for (el in es) scanExprForStaticMutation(el);
			case ERecordLit(_, fs):
				for (f in fs) scanExprForStaticMutation(f.value);
			case ECond(c, t, f):
				scanExprForStaticMutation(c);
				scanExprForStaticMutation(t);
				scanExprForStaticMutation(f);
			case ECast(inner, _, _):
				scanExprForStaticMutation(inner);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): scanExprForStaticMutation(be);
					case TLBBlock(bs): scanStmtsForStaticMutation(bs);
				}
			case EBlockExpr(stmts, tail):
				scanStmtsForStaticMutation(stmts);
				if (tail != null) scanExprForStaticMutation(tail);
			case EExt(REBlockUnit(stmts)) | EExt(REUnsafe(stmts)):
				scanStmtsForStaticMutation(stmts);
			case EExt(REMoveClosure(_, _, bs)) | EExt(REBorrowClosure(_, _, bs)):
				scanStmtsForStaticMutation(bs);
			case EExt(REMatchArm(subj, arms)):
				scanExprForStaticMutation(subj);
				for (a in arms) {
					if (a.guard != null) scanExprForStaticMutation(a.guard);
					scanExprForStaticMutation(a.value);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				scanExprForStaticMutation(subj);
				for (a in arms) scanExprForStaticMutation(a.value);
			case EExt(REIfExpr(c, t, f)):
				scanExprForStaticMutation(c);
				scanExprForStaticMutation(t);
				scanExprForStaticMutation(f);
			case EExt(RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | REBoxNew(x) | RERcRefCellNew(x) | REBorrowCall(x, _) | REVecWithCapacity(x) | REStaticMutexSet(_, x)):
				scanExprForStaticMutation(x);
			case EExt(REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es)):
				for (el in es) scanExprForStaticMutation(el);
			case EExt(REStructLit(_, fs, sp)):
				for (f in fs) scanExprForStaticMutation(f.value);
				if (sp != null) scanExprForStaticMutation(sp);
			case EExt(REStaticMutexGet(_)) | ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
		}
	}
}

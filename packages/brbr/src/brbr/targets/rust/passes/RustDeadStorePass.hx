package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private enum DefAssignResult {
	DAAssigned;
	DADiverges;
	DARead;
	DAUnassigned;
}

/**
 * Removes redundant pure initializers on `let mut` locals that are definitely
 * overwritten (or diverge) on every path before any read, and eliminates dead
 * pure assignments to non-escaping locals and dead field writes on non-escaping
 * local structs.
 */
class RustDeadStorePass {
	var pureZeroArgFns:Map<String, Bool> = new Map();

	function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustDeadStorePass();
		for (f in prog.files) {
			pass.collectPureZeroArgFnsInFile(f);
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			outFiles.push(pass.rewriteFile(f));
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

	function collectPureZeroArgFnsInFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Void {
		for (d in file.decls) {
			collectPureZeroArgFnsInDecl(d);
		}
	}

	function collectPureZeroArgFnsInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Void {
		switch (decl) {
			case DExt(RDAttr(_, inner)):
				collectPureZeroArgFnsInDecl(inner);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					if (m.params.length == 0 && !m.isAsync && isSinglePureReturnBody(m.body)) {
						pureZeroArgFns.set(typeName + "::" + m.name, true);
					}
				}
			case DClass(c):
				for (m in c.staticMethods) {
					if (m.params.length == 0 && !m.isAsync && isSinglePureReturnBody(m.body)) {
						pureZeroArgFns.set(c.name + "::" + m.name, true);
					}
				}
			case _:
		}
	}

	function isSinglePureReturnBody(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		if (body == null || body.length != 1) return false;
		return switch (body[0]) {
			case SReturn(e, _) if (e != null): isPureExpr(e, false);
			case SExt(RSExprTail(e)): isPureExpr(e, false);
			case SExpr(e, _): isPureExpr(e, false);
			case _: false;
		};
	}

	static function isConstLikeIdent(id:String):Bool {
		if (id == null || id.length == 0) return false;
		var hasUpper = false;
		for (i in 0...id.length) {
			var c = id.charCodeAt(i);
			if (c >= "A".code && c <= "Z".code) hasUpper = true;
			else if ((c >= "0".code && c <= "9".code) || c == "_".code) {}
			else return false;
		}
		return hasUpper;
	}

	function isPureExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		allowIdents:Bool
	):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case ELit(_): true;
			case EIdent("None"): true;
			case EIdent(id): allowIdents || isConstLikeIdent(id);
			case EQualifiedIdent(_, _): true;
			case EField(recv, _): allowIdents && isPureExpr(recv, true);
			case EUnary(op, inner): op != TUNeg && isPureExpr(inner, allowIdents);
			case EBinary(op, l, r): op != TBDiv && op != TBMod && isPureExpr(l, allowIdents) && isPureExpr(r, allowIdents);
			case ECast(inner, _, _): isPureExpr(inner, allowIdents);
			case ETupleLit(es) | EArrayLit(es):
				for (el in es) {
					if (!isPureExpr(el, allowIdents)) return false;
				}
				true;
			case ECall(TCTFreeFunc("None" | "Option::None", _), []): true;
			case ECall(TCTStaticMethod("Option", "None"), []): true;
			case ECall(TCTFreeFunc("Some" | "Option::Some", _), [a]): isPureExpr(a, allowIdents);
			case ECall(TCTMethod(recv, "to_string" | "clone"), []): isPureExpr(recv, allowIdents);
			case ECall(TCTStaticMethod(owner, name), []):
				pureZeroArgFns.exists(owner + "::" + name);
			case EExt(REPathCall(["Option", "None"], [])): true;
			case EExt(REPathCall(["None"], [])): true;
			case EExt(REPathCall(segs, [])) if (segs.length >= 2):
				pureZeroArgFns.exists(segs[segs.length - 2] + "::" + segs[segs.length - 1]);
			case EExt(REClone(inner)): isPureExpr(inner, allowIdents);
			case EExt(REStructLit(_, fields, spread)):
				if (spread != null && !isPureExpr(spread, allowIdents)) return false;
				for (f in fields) {
					if (!isPureExpr(f.value, allowIdents)) return false;
				}
				true;
			case EExt(REVecMacro(elems)) if (elems.length == 0): true;
			case _: false;
		};
	}

	function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (d in file.decls) {
			outDecls.push(rewriteDecl(d));
		}
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: outDecls
		};
	}

	function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner)));
			case DExt(RDImplBlock(typeName, tps, methods, consts)):
				DExt(RDImplBlock(typeName, tps, [for (m in methods) rewriteFunc(m)], consts));
			case DExt(RDTraitImpl(traitName, typeName, tps, methods)):
				DExt(RDTraitImpl(traitName, typeName, tps, [for (m in methods) rewriteFunc(m)]));
			case DFunc(fn):
				DFunc(rewriteFunc(fn));
			case DClass(c):
				DClass({
					fullName: c.fullName,
					name: c.name,
					visibility: c.visibility,
					isValueType: c.isValueType,
					isDataClass: c.isDataClass,
					isFinal: c.isFinal,
					typeParams: c.typeParams,
					superType: c.superType,
					interfaces: c.interfaces,
					ctor: c.ctor != null ? rewriteFunc(c.ctor) : null,
					fields: c.fields,
					methods: [for (m in c.methods) rewriteFunc(m)],
					statics: c.statics,
					staticMethods: [for (sm in c.staticMethods) rewriteFunc(sm)],
					span: c.span
				});
			case _: decl;
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null || fn.body.length == 0) return fn;
		var paramNames:Map<String, Bool> = new Map();
		for (p in fn.params) paramNames.set(p.name, true);
		var declaredLocals:Map<String, Bool> = new Map();
		var disqualified:Map<String, Bool> = new Map();
		for (p in fn.params) disqualified.set(p.name, true);
		collectLocalsAndDisqualifiedStmts(fn.body, declaredLocals, disqualified, false);

		var body1 = elideRedundantInitsStmts(fn.body);
		var emptyLive:Map<String, Bool> = new Map();
		var body2 = elimDeadStoresStmts(body1, emptyLive, emptyLive, emptyLive, declaredLocals, disqualified, false).stmts;
		var body3 = elideRedundantInitsStmts(body2);

		return {
			name: fn.name,
			visibility: fn.visibility,
			isStatic: fn.isStatic,
			isOverride: fn.isOverride,
			isAsync: fn.isAsync,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: body3,
			span: fn.span
		};
	}

	// ---- Local / escape collection ----

	function collectLocalsAndDisqualifiedStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		declared:Map<String, Bool>,
		disqualified:Map<String, Bool>,
		inClosure:Bool
	):Void {
		if (stmts == null) return;
		for (s in stmts) {
			collectLocalsAndDisqualifiedStmt(s, declared, disqualified, inClosure);
		}
	}

	function collectLocalsAndDisqualifiedStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		declared:Map<String, Bool>,
		disqualified:Map<String, Bool>,
		inClosure:Bool
	):Void {
		switch (s) {
			case SLocal(name, _, _, init, _):
				if (!inClosure && !declared.exists(name)) {
					declared.set(name, true);
				} else if (!inClosure && declared.exists(name)) {
					// Shadowed/re-declared inside the same function (e.g., per-loop-iteration):
					// still allowed if not escaped, since backward analysis clears live on SLocal.
				}
				if (init != null) collectLocalsAndDisqualifiedExpr(init, declared, disqualified, inClosure);
			case SAssign(t, _, v, _):
				collectLocalsAndDisqualifiedExpr(t, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(v, declared, disqualified, inClosure);
			case SExt(RSMutAssign(t, v)):
				collectLocalsAndDisqualifiedExpr(t, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(v, declared, disqualified, inClosure);
			case SExt(RSLetElse(pat, init, elseBody)):
				var binds:Array<String> = [];
				RustPatternUtil.collectPatternBindings(pat, binds);
				for (b in binds) disqualified.set(b, true);
				collectLocalsAndDisqualifiedExpr(init, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedStmts(elseBody, declared, disqualified, inClosure);
			case SExt(RSMatchArmBlock(pat, guard, body)):
				var binds:Array<String> = [];
				RustPatternUtil.collectPatternBindings(pat, binds);
				for (b in binds) disqualified.set(b, true);
				if (guard != null) collectLocalsAndDisqualifiedExpr(guard, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedStmts(body, declared, disqualified, inClosure);
			case SExt(RSLoop(body)):
				collectLocalsAndDisqualifiedStmts(body, declared, disqualified, inClosure);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				collectLocalsAndDisqualifiedExpr(e, declared, disqualified, inClosure);
			case SExt(RSTryCatchPanic(tb, errName, _, cb)):
				disqualified.set(errName, true);
				collectLocalsAndDisqualifiedStmts(tb, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedStmts(cb, declared, disqualified, inClosure);
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				collectLocalsAndDisqualifiedStmts(tb, declared, disqualified, inClosure);
				for (c in catches) {
					disqualified.set(c.errName, true);
					collectLocalsAndDisqualifiedStmts(c.body, declared, disqualified, inClosure);
				}
			case SExt(RSRecFn(_, params, _, body)):
				for (p in params) disqualified.set(p.name, true);
				collectLocalsAndDisqualifiedStmts(body, declared, disqualified, true);
			case SIf(c, t, e, _):
				collectLocalsAndDisqualifiedExpr(c, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedStmts(t, declared, disqualified, inClosure);
				if (e != null) collectLocalsAndDisqualifiedStmts(e, declared, disqualified, inClosure);
			case SWhile(c, b, _):
				collectLocalsAndDisqualifiedExpr(c, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedStmts(b, declared, disqualified, inClosure);
			case SForIter(name, iter, b, _):
				disqualified.set(name, true);
				collectLocalsAndDisqualifiedExpr(iter, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedStmts(b, declared, disqualified, inClosure);
			case SForRange(name, start, end, _, b, _):
				disqualified.set(name, true);
				collectLocalsAndDisqualifiedExpr(start, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(end, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedStmts(b, declared, disqualified, inClosure);
			case SDoWhile(b, c, _):
				collectLocalsAndDisqualifiedStmts(b, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(c, declared, disqualified, inClosure);
			case SSwitch(subj, arms, defaultArm, _):
				collectLocalsAndDisqualifiedExpr(subj, declared, disqualified, inClosure);
				for (a in arms) {
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pattern, binds);
					for (bn in binds) disqualified.set(bn, true);
					if (a.guard != null) collectLocalsAndDisqualifiedExpr(a.guard, declared, disqualified, inClosure);
					collectLocalsAndDisqualifiedStmts(a.body, declared, disqualified, inClosure);
				}
				if (defaultArm != null) collectLocalsAndDisqualifiedStmts(defaultArm, declared, disqualified, inClosure);
			case STryCatch(tb, errName, _, cb, fb, _):
				disqualified.set(errName, true);
				collectLocalsAndDisqualifiedStmts(tb, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedStmts(cb, declared, disqualified, inClosure);
				if (fb != null) collectLocalsAndDisqualifiedStmts(fb, declared, disqualified, inClosure);
			case SThrow(e, _):
				collectLocalsAndDisqualifiedExpr(e, declared, disqualified, inClosure);
			case SReturn(e, _):
				if (e != null) collectLocalsAndDisqualifiedExpr(e, declared, disqualified, inClosure);
			case SExpr(e, _):
				collectLocalsAndDisqualifiedExpr(e, declared, disqualified, inClosure);
			case SBlock(b, _):
				collectLocalsAndDisqualifiedStmts(b, declared, disqualified, inClosure);
			case SBreak(_) | SContinue(_):
			case _:
		}
	}

	function collectLocalsAndDisqualifiedExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		declared:Map<String, Bool>,
		disqualified:Map<String, Bool>,
		inClosure:Bool
	):Void {
		if (e == null) return;
		switch (e.kind) {
			case EIdent(id):
				if (inClosure) disqualified.set(id, true);
			case EExt(RERef(_, inner)):
				var root = rootIdentOf(inner);
				if (root != null) disqualified.set(root, true);
				collectLocalsAndDisqualifiedExpr(inner, declared, disqualified, inClosure);
			case EExt(REBorrowCall(inner, _)):
				var root = rootIdentOf(inner);
				if (root != null) disqualified.set(root, true);
				collectLocalsAndDisqualifiedExpr(inner, declared, disqualified, inClosure);
			case EExt(REMoveClosure(params, _, body)) | EExt(REBorrowClosure(params, _, body)):
				for (p in params) disqualified.set(p.name, true);
				collectLocalsAndDisqualifiedStmts(body, declared, disqualified, true);
			case EExt(REMatchArm(subj, arms)):
				collectLocalsAndDisqualifiedExpr(subj, declared, disqualified, inClosure);
				for (a in arms) {
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pat, binds);
					for (b in binds) disqualified.set(b, true);
					if (a.guard != null) collectLocalsAndDisqualifiedExpr(a.guard, declared, disqualified, inClosure);
					collectLocalsAndDisqualifiedExpr(a.value, declared, disqualified, inClosure);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				collectLocalsAndDisqualifiedExpr(subj, declared, disqualified, inClosure);
				for (a in arms) {
					for (f in a.fields) disqualified.set(f.bind, true);
					collectLocalsAndDisqualifiedExpr(a.value, declared, disqualified, inClosure);
				}
			case EExt(REIfExpr(c, t, f)):
				collectLocalsAndDisqualifiedExpr(c, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(t, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(f, declared, disqualified, inClosure);
			case EExt(REClone(inner) | REDeref(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REVecWithCapacity(inner) | REBoxNew(inner)):
				collectLocalsAndDisqualifiedExpr(inner, declared, disqualified, inClosure);
			case EExt(REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es)):
				for (el in es) collectLocalsAndDisqualifiedExpr(el, declared, disqualified, inClosure);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) collectLocalsAndDisqualifiedExpr(f.value, declared, disqualified, inClosure);
				if (spread != null) collectLocalsAndDisqualifiedExpr(spread, declared, disqualified, inClosure);
			case EExt(REUnsafe(b) | REBlockUnit(b)):
				collectLocalsAndDisqualifiedStmts(b, declared, disqualified, inClosure);
			case EExt(REStaticMutexSet(_, v)):
				collectLocalsAndDisqualifiedExpr(v, declared, disqualified, inClosure);
			case EBlockExpr(b, tail):
				collectLocalsAndDisqualifiedStmts(b, declared, disqualified, inClosure);
				if (tail != null) collectLocalsAndDisqualifiedExpr(tail, declared, disqualified, inClosure);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(r, _): collectLocalsAndDisqualifiedExpr(r, declared, disqualified, inClosure);
					case TCTClosure(c): collectLocalsAndDisqualifiedExpr(c, declared, disqualified, inClosure);
					case _:
				}
				for (a in args) collectLocalsAndDisqualifiedExpr(a, declared, disqualified, inClosure);
			case EField(r, _):
				collectLocalsAndDisqualifiedExpr(r, declared, disqualified, inClosure);
			case EIndex(r, idx):
				collectLocalsAndDisqualifiedExpr(r, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(idx, declared, disqualified, inClosure);
			case EBinary(_, l, r):
				collectLocalsAndDisqualifiedExpr(l, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(r, declared, disqualified, inClosure);
			case EUnary(_, inner):
				collectLocalsAndDisqualifiedExpr(inner, declared, disqualified, inClosure);
			case ECast(inner, _, _):
				collectLocalsAndDisqualifiedExpr(inner, declared, disqualified, inClosure);
			case ECond(c, t, e2):
				collectLocalsAndDisqualifiedExpr(c, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(t, declared, disqualified, inClosure);
				collectLocalsAndDisqualifiedExpr(e2, declared, disqualified, inClosure);
			case EArrayLit(es) | ETupleLit(es):
				for (el in es) collectLocalsAndDisqualifiedExpr(el, declared, disqualified, inClosure);
			case ERecordLit(_, fields):
				for (f in fields) collectLocalsAndDisqualifiedExpr(f.value, declared, disqualified, inClosure);
			case ELambda(params, _, body):
				for (p in params) disqualified.set(p.name, true);
				switch (body) {
					case TLBExpr(be): collectLocalsAndDisqualifiedExpr(be, declared, disqualified, true);
					case TLBBlock(bs): collectLocalsAndDisqualifiedStmts(bs, declared, disqualified, true);
				}
			case _:
		}
	}

	function rootIdentOf(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		var cur = e;
		while (cur != null) {
			switch (cur.kind) {
				case EIdent(id): return id;
				case EField(r, _): cur = r;
				case EIndex(r, _): cur = r;
				case EExt(REDeref(inner)) | EExt(RERef(_, inner)): cur = inner;
				case _: return null;
			}
		}
		return null;
	}

	// ---- Step A: Redundant let mut initializer elision ----

	function elideRedundantInitsStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		if (stmts == null) return stmts;
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (s) {
				case SLocal(name, ty, TMVar, init, span) if (init != null && ty != null && isPureExpr(init, false)):
					var da = defAssignStmts(name, stmts, i + 1);
					if (da == DAAssigned || da == DADiverges) {
						out.push(SLocal(name, ty, TMVar, null, span));
					} else {
						out.push(s);
					}
				case SIf(c, t, e, span):
					out.push(SIf(elideRedundantInitsExpr(c), elideRedundantInitsStmts(t), e != null ? elideRedundantInitsStmts(e) : null, span));
				case SWhile(c, b, span):
					out.push(SWhile(elideRedundantInitsExpr(c), elideRedundantInitsStmts(b), span));
				case SForIter(n, iter, b, span):
					out.push(SForIter(n, elideRedundantInitsExpr(iter), elideRedundantInitsStmts(b), span));
				case SForRange(n, start, end, inc, b, span):
					out.push(SForRange(n, elideRedundantInitsExpr(start), elideRedundantInitsExpr(end), inc, elideRedundantInitsStmts(b), span));
				case SDoWhile(b, c, span):
					out.push(SDoWhile(elideRedundantInitsStmts(b), elideRedundantInitsExpr(c), span));
				case SSwitch(subj, arms, defaultArm, span):
					var newArms = [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? elideRedundantInitsExpr(a.guard) : null, body: elideRedundantInitsStmts(a.body)}];
					out.push(SSwitch(elideRedundantInitsExpr(subj), newArms, defaultArm != null ? elideRedundantInitsStmts(defaultArm) : null, span));
				case STryCatch(tb, en, ct, cb, fb, span):
					out.push(STryCatch(elideRedundantInitsStmts(tb), en, ct, elideRedundantInitsStmts(cb), fb != null ? elideRedundantInitsStmts(fb) : null, span));
				case SBlock(b, span):
					out.push(SBlock(elideRedundantInitsStmts(b), span));
				case SExt(RSLoop(b)):
					out.push(SExt(RSLoop(elideRedundantInitsStmts(b))));
				case SExt(RSLetElse(pat, init, eb)):
					out.push(SExt(RSLetElse(pat, elideRedundantInitsExpr(init), elideRedundantInitsStmts(eb))));
				case SExt(RSMatchArmBlock(pat, guard, b)):
					out.push(SExt(RSMatchArmBlock(pat, guard != null ? elideRedundantInitsExpr(guard) : null, elideRedundantInitsStmts(b))));
				case SExt(RSTryCatchPanic(tb, en, ct, cb)):
					out.push(SExt(RSTryCatchPanic(elideRedundantInitsStmts(tb), en, ct, elideRedundantInitsStmts(cb))));
				case SExt(RSTryCatchMultiPanic(tb, catches)):
					out.push(SExt(RSTryCatchMultiPanic(elideRedundantInitsStmts(tb), [for (c in catches) {errName: c.errName, catchType: c.catchType, body: elideRedundantInitsStmts(c.body)}])));
				case SExt(RSExprTail(e)):
					out.push(SExt(RSExprTail(elideRedundantInitsExpr(e))));
				case SExpr(e, span):
					out.push(SExpr(elideRedundantInitsExpr(e), span));
				case SAssign(t, op, v, span):
					out.push(SAssign(t, op, elideRedundantInitsExpr(v), span));
				case SExt(RSMutAssign(t, v)):
					out.push(SExt(RSMutAssign(t, elideRedundantInitsExpr(v))));
				case _:
					out.push(s);
			}
			i = i + 1;
		}
		return out;
	}

	function elideRedundantInitsExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		if (e == null) return e;
		return switch (e.kind) {
			case EBlockExpr(b, tail):
				CoreAst.mkExpr(EBlockExpr(elideRedundantInitsStmts(b), tail != null ? elideRedundantInitsExpr(tail) : null), e.ty, e.span);
			case EExt(REBlockUnit(b)):
				CoreAst.mkExpr(EExt(REBlockUnit(elideRedundantInitsStmts(b))), e.ty, e.span);
			case EExt(REMatchArm(subj, arms)):
				var newArms = [for (a in arms) {pat: a.pat, guard: a.guard != null ? elideRedundantInitsExpr(a.guard) : null, value: elideRedundantInitsExpr(a.value)}];
				CoreAst.mkExpr(EExt(REMatchArm(elideRedundantInitsExpr(subj), newArms)), e.ty, e.span);
			case EExt(REStructEnumMatch(subj, arms)):
				var newArms:Array<RustStructEnumArm> = [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: elideRedundantInitsExpr(a.value)}];
				CoreAst.mkExpr(EExt(REStructEnumMatch(elideRedundantInitsExpr(subj), newArms)), e.ty, e.span);
			case EExt(REIfExpr(c, t, f)):
				CoreAst.mkExpr(EExt(REIfExpr(elideRedundantInitsExpr(c), elideRedundantInitsExpr(t), elideRedundantInitsExpr(f))), e.ty, e.span);
			case ECond(c, t, f):
				CoreAst.mkExpr(ECond(elideRedundantInitsExpr(c), elideRedundantInitsExpr(t), elideRedundantInitsExpr(f)), e.ty, e.span);
			case _: e;
		};
	}

	function combineBranchDA(a:DefAssignResult, b:DefAssignResult):DefAssignResult {
		if (a == DARead || b == DARead) return DARead;
		if (a == DADiverges && b == DADiverges) return DADiverges;
		if ((a == DAAssigned || a == DADiverges) && (b == DAAssigned || b == DADiverges)) return DAAssigned;
		return DAUnassigned;
	}

	function defAssignStmts(
		name:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int
	):DefAssignResult {
		if (stmts == null) return DAUnassigned;
		var i = startIdx;
		while (i < stmts.length) {
			var r = defAssignStmt(name, stmts[i]);
			if (r != DAUnassigned) return r;
			i = i + 1;
		}
		return DAUnassigned;
	}

	function defAssignStmt(
		name:String,
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):DefAssignResult {
		return switch (s) {
			case SAssign({kind: EIdent(n)}, null, rhs, _):
				if (exprMentionsIdent(rhs, name)) DARead
				else if (n == name) DAAssigned
				else DAUnassigned;
			case SExt(RSMutAssign({kind: EIdent(n)}, rhs)):
				if (exprMentionsIdent(rhs, name)) DARead
				else if (n == name) DAAssigned
				else DAUnassigned;
			case SIf(cond, thenB, elseB, _):
				if (exprMentionsIdent(cond, name)) return DARead;
				var t = defAssignStmts(name, thenB, 0);
				var e = elseB != null ? defAssignStmts(name, elseB, 0) : DAUnassigned;
				combineBranchDA(t, e);
			case SExpr(e, _) | SExt(RSExprTail(e)):
				defAssignExpr(name, e);
			case SBlock(b, _):
				defAssignStmts(name, b, 0);
			case SSwitch(subj, arms, defaultArm, _):
				if (exprMentionsIdent(subj, name)) return DARead;
				if (defaultArm == null && arms.length == 0) return DAUnassigned;
				var acc:Null<DefAssignResult> = null;
				var hasCatchAll = defaultArm != null;
				var hasSome = false;
				var hasNone = false;
				var hasOk = false;
				var hasErr = false;
				for (a in arms) {
					if (a.guard == null) {
						switch (a.pattern) {
							case PWildcard | PBind(_, _): hasCatchAll = true;
							case PEnum(_, "Some", _): hasSome = true;
							case PEnum(_, "None", _): hasNone = true;
							case PEnum(_, "Ok", _): hasOk = true;
							case PEnum(_, "Err", _): hasErr = true;
							case _:
						}
					}
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pattern, binds);
					if (binds.indexOf(name) >= 0) return DARead;
					if (a.guard != null && exprMentionsIdent(a.guard, name)) return DARead;
					var ar = defAssignStmts(name, a.body, 0);
					acc = acc == null ? ar : combineBranchDA(acc, ar);
				}
				if (defaultArm != null) {
					var dr = defAssignStmts(name, defaultArm, 0);
					acc = acc == null ? dr : combineBranchDA(acc, dr);
				}
				var exhaustive = hasCatchAll || (hasSome && hasNone) || (hasOk && hasErr);
				if (acc == null) DAUnassigned
				else if (acc == DARead) DARead
				else if (!exhaustive) DAUnassigned
				else acc;
			case SThrow(e, _):
				if (exprMentionsIdent(e, name)) DARead else DADiverges;
			case SReturn(rv, _):
				if (rv != null && exprMentionsIdent(rv, name)) DARead else DADiverges;
			case SBreak(_) | SContinue(_):
				DADiverges;
			case SExt(RSThrowPanic(e)):
				if (exprMentionsIdent(e, name)) DARead else DADiverges;
			case SLocal(n, _, _, init, _):
				if (n == name) DARead // conservative on shadow
				else if (init != null) defAssignExpr(name, init)
				else DAUnassigned;
			case SExt(RSLetElse(pat, init, elseB)):
				if (exprMentionsIdent(init, name)) return DARead;
				var eb = defAssignStmts(name, elseB, 0);
				if (eb == DARead) return DARead;
				var binds:Array<String> = [];
				RustPatternUtil.collectPatternBindings(pat, binds);
				if (binds.indexOf(name) >= 0) DARead else DAUnassigned;
			case _:
				stmtMentionsIdent(s, name) ? DARead : DAUnassigned;
		};
	}

	function defAssignExpr(
		name:String,
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):DefAssignResult {
		if (e == null) return DAUnassigned;
		return switch (e.kind) {
			case EBlockExpr(b, tail):
				var r = defAssignStmts(name, b, 0);
				if (r != DAUnassigned) r
				else if (tail != null) defAssignExpr(name, tail)
				else DAUnassigned;
			case EExt(REBlockUnit(b)):
				defAssignStmts(name, b, 0);
			case EExt(REIfExpr(c, t, f)) | ECond(c, t, f):
				if (exprMentionsIdent(c, name)) return DARead;
				combineBranchDA(defAssignExpr(name, t), defAssignExpr(name, f));
			case EExt(REMatchArm(subj, arms)):
				if (exprMentionsIdent(subj, name)) return DARead;
				if (arms.length == 0) return DAUnassigned;
				var acc:Null<DefAssignResult> = null;
				for (a in arms) {
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pat, binds);
					if (binds.indexOf(name) >= 0) return DARead;
					if (a.guard != null && exprMentionsIdent(a.guard, name)) return DARead;
					var ar = defAssignExpr(name, a.value);
					acc = acc == null ? ar : combineBranchDA(acc, ar);
				}
				acc != null ? acc : DAUnassigned;
			case EExt(REStructEnumMatch(subj, arms)):
				if (exprMentionsIdent(subj, name)) return DARead;
				if (arms.length == 0) return DAUnassigned;
				var acc:Null<DefAssignResult> = null;
				for (a in arms) {
					var shadows = false;
					if (a.fields != null) {
						for (f in a.fields) {
							if (f.bind == name) shadows = true;
						}
					}
					if (shadows) return DARead;
					var ar = defAssignExpr(name, a.value);
					acc = acc == null ? ar : combineBranchDA(acc, ar);
				}
				acc != null ? acc : DAUnassigned;
			case _:
				exprMentionsIdent(e, name) ? DARead : DAUnassigned;
		};
	}

	// ---- Step B: Dead local / dead field-write elimination ----

	function cloneLive(m:Map<String, Bool>):Map<String, Bool> {
		var out:Map<String, Bool> = new Map();
		for (k in m.keys()) out.set(k, true);
		return out;
	}

	function unionLiveInto(dst:Map<String, Bool>, src:Map<String, Bool>):Void {
		for (k in src.keys()) dst.set(k, true);
	}

	function elimDeadStoresStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		liveAfter:Map<String, Bool>,
		loopBreakLive:Map<String, Bool>,
		loopContLive:Map<String, Bool>,
		declared:Map<String, Bool>,
		disqualified:Map<String, Bool>,
		isMatchArmExpr:Bool
	):{stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, live:Map<String, Bool>} {
		var live = cloneLive(liveAfter);
		var rev:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = stmts.length - 1;
		while (i >= 0) {
			var s = stmts[i];
			switch (s) {
				case SLocal(name, ty, mut, init, span):
					live.remove(name);
					if (init != null) {
						var ni = elimDeadStoresExpr(init, live, loopBreakLive, loopContLive, declared, disqualified);
						markReadsExpr(ni.expr, live);
						rev.push(SLocal(name, ty, mut, ni.expr, span));
					} else {
						rev.push(s);
					}
				case SAssign({kind: EIdent(n)}, null, rhs, span):
					var isSafe = declared.exists(n) && !disqualified.exists(n);
					if (isSafe && !live.exists(n) && isPureExpr(rhs, true)) {
						// Drop dead pure assignment
					} else {
						live.remove(n);
						markReadsExpr(rhs, live);
						rev.push(SAssign(CoreAst.mkExpr(EIdent(n), null, span), null, rhs, span));
					}
				case SExt(RSMutAssign({kind: EIdent(n)}, rhs)):
					var isSafe = declared.exists(n) && !disqualified.exists(n);
					if (isSafe && !live.exists(n) && isPureExpr(rhs, true)) {
						// Drop dead pure assignment
					} else {
						live.remove(n);
						markReadsExpr(rhs, live);
						rev.push(s);
					}
				case SAssign({kind: EField({kind: EIdent(n)}, _)}, null, rhs, _):
					var isSafe = declared.exists(n) && !disqualified.exists(n);
					if (isSafe && !live.exists(n) && isPureExpr(rhs, true)) {
						// Drop dead field write on non-escaping local struct
					} else {
						markReadsExpr(rhs, live);
						live.set(n, true);
						rev.push(s);
					}
				case SExt(RSMutAssign({kind: EField({kind: EIdent(n)}, _)}, rhs)):
					var isSafe = declared.exists(n) && !disqualified.exists(n);
					if (isSafe && !live.exists(n) && isPureExpr(rhs, true)) {
						// Drop dead field write on non-escaping local struct
					} else {
						markReadsExpr(rhs, live);
						live.set(n, true);
						rev.push(s);
					}
				case SReturn(rv, span):
					live = new Map();
					if (rv != null) {
						var er = elimDeadStoresExpr(rv, live, loopBreakLive, loopContLive, declared, disqualified);
						live = er.live;
						rev.push(SReturn(er.expr, span));
					} else {
						rev.push(s);
					}
				case SExt(RSThrowPanic(e)):
					live = new Map();
					markReadsExpr(e, live);
					rev.push(s);
				case SBreak(_):
					live = cloneLive(loopBreakLive);
					rev.push(s);
				case SContinue(_):
					live = cloneLive(loopContLive);
					rev.push(s);
				case SIf(cond, thenB, elseB, span):
					var tRes = elimDeadStoresStmts(thenB, live, loopBreakLive, loopContLive, declared, disqualified, false);
					var eRes = elseB != null
						? elimDeadStoresStmts(elseB, live, loopBreakLive, loopContLive, declared, disqualified, false)
						: {stmts: null, live: cloneLive(live)};
					var merged = cloneLive(tRes.live);
					unionLiveInto(merged, eRes.live);
					markReadsExpr(cond, merged);
					live = merged;
					rev.push(SIf(cond, tRes.stmts, eRes.stmts, span));
				case SWhile(cond, body, span):
					var headerLive = cloneLive(live);
					markReadsExpr(cond, headerLive);
					markReadsStmts(body, headerLive);
					// Only outer variables can be live at the loop header; exclude vars declared strictly inside body.
					var bodyDecls:Map<String, Bool> = new Map();
					collectTopLevelDecls(body, bodyDecls);
					for (bd in bodyDecls.keys()) {
						if (!live.exists(bd) && !declared.exists(bd)) headerLive.remove(bd);
					}
					var bRes = elimDeadStoresStmts(body, headerLive, live, headerLive, declared, disqualified, false);
					live = headerLive;
					rev.push(SWhile(cond, bRes.stmts, span));
				case SExt(RSLoop(body)):
					var headerLive = cloneLive(live);
					markReadsStmts(body, headerLive);
					var bodyDecls:Map<String, Bool> = new Map();
					collectTopLevelDecls(body, bodyDecls);
					for (bd in bodyDecls.keys()) {
						if (!live.exists(bd) && !declared.exists(bd)) headerLive.remove(bd);
					}
					var bRes = elimDeadStoresStmts(body, headerLive, live, headerLive, declared, disqualified, false);
					live = headerLive;
					rev.push(SExt(RSLoop(bRes.stmts)));
				case SForIter(n, iter, body, span):
					var headerLive = cloneLive(live);
					markReadsStmts(body, headerLive);
					if (!live.exists(n)) headerLive.remove(n);
					var bodyDecls:Map<String, Bool> = new Map();
					collectTopLevelDecls(body, bodyDecls);
					for (bd in bodyDecls.keys()) {
						if (!live.exists(bd) && !declared.exists(bd)) headerLive.remove(bd);
					}
					var bRes = elimDeadStoresStmts(body, headerLive, live, headerLive, declared, disqualified, false);
					markReadsExpr(iter, headerLive);
					live = headerLive;
					rev.push(SForIter(n, iter, bRes.stmts, span));
				case SBlock(b, span):
					var bRes = elimDeadStoresStmts(b, live, loopBreakLive, loopContLive, declared, disqualified, false);
					live = bRes.live;
					rev.push(SBlock(bRes.stmts, span));
				case SSwitch(subj, arms, defaultArm, span):
					var merged = new Map<String, Bool>();
					var newArms = [];
					for (a in arms) {
						var ar = elimDeadStoresStmts(a.body, live, loopBreakLive, loopContLive, declared, disqualified, false);
						if (a.guard != null) markReadsExpr(a.guard, ar.live);
						var binds:Array<String> = [];
						RustPatternUtil.collectPatternBindings(a.pattern, binds);
						for (bn in binds) ar.live.remove(bn);
						unionLiveInto(merged, ar.live);
						newArms.push({pattern: a.pattern, guard: a.guard, body: ar.stmts});
					}
					var newDefault:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
					if (defaultArm != null) {
						var dr = elimDeadStoresStmts(defaultArm, live, loopBreakLive, loopContLive, declared, disqualified, false);
						unionLiveInto(merged, dr.live);
						newDefault = dr.stmts;
					} else {
						unionLiveInto(merged, live);
					}
					markReadsExpr(subj, merged);
					live = merged;
					rev.push(SSwitch(subj, newArms, newDefault, span));
				case SThrow(e, _):
					live = new Map();
					markReadsExpr(e, live);
					rev.push(s);
				case SExpr(e, span):
					var er = elimDeadStoresExpr(e, live, loopBreakLive, loopContLive, declared, disqualified);
					live = er.live;
					rev.push(SExpr(er.expr, span));
				case SExt(RSExprTail(e)):
					var er = elimDeadStoresExpr(e, live, loopBreakLive, loopContLive, declared, disqualified);
					live = er.live;
					rev.push(SExt(RSExprTail(er.expr)));
				case SExt(RSMatchArmBlock(pat, guard, body)):
					var br = elimDeadStoresStmts(body, live, loopBreakLive, loopContLive, declared, disqualified, false);
					if (guard != null) markReadsExpr(guard, br.live);
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(pat, binds);
					for (b in binds) br.live.remove(b);
					live = br.live;
					rev.push(SExt(RSMatchArmBlock(pat, guard, br.stmts)));
				case SExt(RSLetElse(pat, init, elseB)):
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(pat, binds);
					for (b in binds) live.remove(b);
					var eRes = elimDeadStoresStmts(elseB, live, loopBreakLive, loopContLive, declared, disqualified, false);
					var merged = cloneLive(live);
					unionLiveInto(merged, eRes.live);
					markReadsExpr(init, merged);
					live = merged;
					rev.push(SExt(RSLetElse(pat, init, eRes.stmts)));
				case SExt(RSTryCatchPanic(tb, errName, ct, cb)):
					var cRes = elimDeadStoresStmts(cb, live, loopBreakLive, loopContLive, declared, disqualified, false);
					cRes.live.remove(errName);
					var tRes = elimDeadStoresStmts(tb, live, loopBreakLive, loopContLive, declared, disqualified, false);
					unionLiveInto(tRes.live, cRes.live);
					live = tRes.live;
					rev.push(SExt(RSTryCatchPanic(tRes.stmts, errName, ct, cRes.stmts)));
				case SExt(RSTryCatchMultiPanic(tb, catches)):
					var merged = new Map<String, Bool>();
					var newCatches = [];
					for (c in catches) {
						var cr = elimDeadStoresStmts(c.body, live, loopBreakLive, loopContLive, declared, disqualified, false);
						cr.live.remove(c.errName);
						unionLiveInto(merged, cr.live);
						newCatches.push({errName: c.errName, catchType: c.catchType, body: cr.stmts});
					}
					var tRes = elimDeadStoresStmts(tb, live, loopBreakLive, loopContLive, declared, disqualified, false);
					unionLiveInto(merged, tRes.live);
					live = merged;
					rev.push(SExt(RSTryCatchMultiPanic(tRes.stmts, newCatches)));
				case _:
					markReadsStmt(s, live);
					rev.push(s);
			}
			i = i - 1;
		}
		rev.reverse();
		return {stmts: rev, live: live};
	}

	function elimDeadStoresExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		liveAfter:Map<String, Bool>,
		loopBreakLive:Map<String, Bool>,
		loopContLive:Map<String, Bool>,
		declared:Map<String, Bool>,
		disqualified:Map<String, Bool>
	):{expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, live:Map<String, Bool>} {
		var live = cloneLive(liveAfter);
		if (e == null) return {expr: e, live: live};
		return switch (e.kind) {
			case EBlockExpr(b, tail):
				if (tail != null) {
					var tr = elimDeadStoresExpr(tail, live, loopBreakLive, loopContLive, declared, disqualified);
					var br = elimDeadStoresStmts(b, tr.live, loopBreakLive, loopContLive, declared, disqualified, false);
					{expr: CoreAst.mkExpr(EBlockExpr(br.stmts, tr.expr), e.ty, e.span), live: br.live};
				} else {
					var br = elimDeadStoresStmts(b, live, loopBreakLive, loopContLive, declared, disqualified, false);
					{expr: CoreAst.mkExpr(EBlockExpr(br.stmts, null), e.ty, e.span), live: br.live};
				}
			case EExt(REBlockUnit(b)):
				var br = elimDeadStoresStmts(b, live, loopBreakLive, loopContLive, declared, disqualified, false);
				{expr: CoreAst.mkExpr(EExt(REBlockUnit(br.stmts)), e.ty, e.span), live: br.live};
			case EExt(REMatchArm(subj, arms)):
				var merged = new Map<String, Bool>();
				var newArms = [];
				for (a in arms) {
					var ar = elimDeadStoresExpr(a.value, live, loopBreakLive, loopContLive, declared, disqualified);
					if (a.guard != null) markReadsExpr(a.guard, ar.live);
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pat, binds);
					for (b in binds) ar.live.remove(b);
					unionLiveInto(merged, ar.live);
					newArms.push({pat: a.pat, guard: a.guard, value: ar.expr});
				}
				markReadsExpr(subj, merged);
				{expr: CoreAst.mkExpr(EExt(REMatchArm(subj, newArms)), e.ty, e.span), live: merged};
			case EExt(REStructEnumMatch(subj, arms)):
				var merged = new Map<String, Bool>();
				var newArms:Array<RustStructEnumArm> = [];
				for (a in arms) {
					var ar = elimDeadStoresExpr(a.value, live, loopBreakLive, loopContLive, declared, disqualified);
					if (a.fields != null) {
						for (f in a.fields) ar.live.remove(f.bind);
					}
					unionLiveInto(merged, ar.live);
					newArms.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: ar.expr});
				}
				markReadsExpr(subj, merged);
				{expr: CoreAst.mkExpr(EExt(REStructEnumMatch(subj, newArms)), e.ty, e.span), live: merged};
			case EExt(REIfExpr(c, t, f)):
				var tr = elimDeadStoresExpr(t, live, loopBreakLive, loopContLive, declared, disqualified);
				var fr = elimDeadStoresExpr(f, live, loopBreakLive, loopContLive, declared, disqualified);
				var merged = cloneLive(tr.live);
				unionLiveInto(merged, fr.live);
				markReadsExpr(c, merged);
				{expr: CoreAst.mkExpr(EExt(REIfExpr(c, tr.expr, fr.expr)), e.ty, e.span), live: merged};
			case ECond(c, t, f):
				var tr = elimDeadStoresExpr(t, live, loopBreakLive, loopContLive, declared, disqualified);
				var fr = elimDeadStoresExpr(f, live, loopBreakLive, loopContLive, declared, disqualified);
				var merged = cloneLive(tr.live);
				unionLiveInto(merged, fr.live);
				markReadsExpr(c, merged);
				{expr: CoreAst.mkExpr(ECond(c, tr.expr, fr.expr), e.ty, e.span), live: merged};
			case _:
				markReadsExpr(e, live);
				{expr: e, live: live};
		};
	}

	function collectTopLevelDecls(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		out:Map<String, Bool>
	):Void {
		if (stmts == null) return;
		for (s in stmts) {
			switch (s) {
				case SLocal(name, _, _, _, _):
					out.set(name, true);
				case SExt(RSLetElse(pat, _, _)):
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(pat, binds);
					for (b in binds) out.set(b, true);
				case _:
			}
		}
	}

	// ---- Mention / Read helpers ----

	function stmtMentionsIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		var m:Map<String, Bool> = new Map();
		markReadsStmt(s, m);
		return m.exists(name);
	}

	function exprMentionsIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		var m:Map<String, Bool> = new Map();
		markReadsExpr(e, m);
		return m.exists(name);
	}

	function markReadsStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, live:Map<String, Bool>):Void {
		if (stmts == null) return;
		for (s in stmts) markReadsStmt(s, live);
	}

	function markReadsStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, live:Map<String, Bool>):Void {
		switch (s) {
			case SLocal(_, _, _, init, _):
				if (init != null) markReadsExpr(init, live);
			case SAssign(t, _, v, _):
				markReadsExpr(t, live);
				markReadsExpr(v, live);
			case SExt(RSMutAssign(t, v)):
				markReadsExpr(t, live);
				markReadsExpr(v, live);
			case SIf(c, t, e, _):
				markReadsExpr(c, live);
				markReadsStmts(t, live);
				if (e != null) markReadsStmts(e, live);
			case SWhile(c, b, _):
				markReadsExpr(c, live);
				markReadsStmts(b, live);
			case SForIter(_, iter, b, _):
				markReadsExpr(iter, live);
				markReadsStmts(b, live);
			case SForRange(_, start, end, _, b, _):
				markReadsExpr(start, live);
				markReadsExpr(end, live);
				markReadsStmts(b, live);
			case SDoWhile(b, c, _):
				markReadsStmts(b, live);
				markReadsExpr(c, live);
			case SSwitch(subj, arms, defaultArm, _):
				markReadsExpr(subj, live);
				for (a in arms) {
					if (a.guard != null) markReadsExpr(a.guard, live);
					markReadsStmts(a.body, live);
				}
				if (defaultArm != null) markReadsStmts(defaultArm, live);
			case STryCatch(tb, _, _, cb, fb, _):
				markReadsStmts(tb, live);
				markReadsStmts(cb, live);
				if (fb != null) markReadsStmts(fb, live);
			case SThrow(e, _):
				markReadsExpr(e, live);
			case SReturn(e, _):
				if (e != null) markReadsExpr(e, live);
			case SExpr(e, _):
				markReadsExpr(e, live);
			case SBlock(b, _):
				markReadsStmts(b, live);
			case SExt(RSLoop(b)):
				markReadsStmts(b, live);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				markReadsExpr(e, live);
			case SExt(RSLetElse(_, init, eb)):
				markReadsExpr(init, live);
				markReadsStmts(eb, live);
			case SExt(RSMatchArmBlock(_, g, b)):
				if (g != null) markReadsExpr(g, live);
				markReadsStmts(b, live);
			case SExt(RSTryCatchPanic(tb, _, _, cb)):
				markReadsStmts(tb, live);
				markReadsStmts(cb, live);
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				markReadsStmts(tb, live);
				for (c in catches) markReadsStmts(c.body, live);
			case SExt(RSRecFn(_, _, _, b)):
				markReadsStmts(b, live);
			case SBreak(_) | SContinue(_):
			case _:
		}
	}

	function markReadsExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, live:Map<String, Bool>):Void {
		if (e == null) return;
		switch (e.kind) {
			case EIdent(id):
				live.set(id, true);
			case EField(r, _):
				markReadsExpr(r, live);
			case EIndex(r, idx):
				markReadsExpr(r, live);
				markReadsExpr(idx, live);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(r, _): markReadsExpr(r, live);
					case TCTClosure(c): markReadsExpr(c, live);
					case _:
				}
				for (a in args) markReadsExpr(a, live);
			case EBinary(_, l, r):
				markReadsExpr(l, live);
				markReadsExpr(r, live);
			case EUnary(_, inner):
				markReadsExpr(inner, live);
			case ECast(inner, _, _):
				markReadsExpr(inner, live);
			case ECond(c, t, f):
				markReadsExpr(c, live);
				markReadsExpr(t, live);
				markReadsExpr(f, live);
			case EArrayLit(es) | ETupleLit(es):
				for (el in es) markReadsExpr(el, live);
			case ERecordLit(_, fields):
				for (f in fields) markReadsExpr(f.value, live);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): markReadsExpr(be, live);
					case TLBBlock(bs): markReadsStmts(bs, live);
				}
			case EBlockExpr(b, tail):
				markReadsStmts(b, live);
				if (tail != null) markReadsExpr(tail, live);
			case EExt(RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBorrowCall(inner, _) | REVecWithCapacity(inner) | REBoxNew(inner)):
				markReadsExpr(inner, live);
			case EExt(REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es)):
				for (el in es) markReadsExpr(el, live);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) markReadsExpr(f.value, live);
				if (spread != null) markReadsExpr(spread, live);
			case EExt(REIfExpr(c, t, f)):
				markReadsExpr(c, live);
				markReadsExpr(t, live);
				markReadsExpr(f, live);
			case EExt(REMatchArm(subj, arms)):
				markReadsExpr(subj, live);
				for (a in arms) {
					if (a.guard != null) markReadsExpr(a.guard, live);
					markReadsExpr(a.value, live);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				markReadsExpr(subj, live);
				for (a in arms) markReadsExpr(a.value, live);
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b) | REUnsafe(b) | REBlockUnit(b)):
				markReadsStmts(b, live);
			case EExt(REStaticMutexSet(_, v)):
				markReadsExpr(v, live);
			case _:
		}
	}
}

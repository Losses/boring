package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

/**
 * Backward-liveness auto-clone pass for owned non-Copy Rust locals and
 * parameters used in move positions (call args, struct/array/tuple literals,
 * SLocal inits, SAssign rhs, SReturn values) while still live afterward.
 */
class RustAutoClonePass {
	var curLoopLocal:Map<String, Bool> = new Map();
	var outerBlockLive:Null<Map<String, Bool>> = null;
	var closureDepth:Int = 0;
	var tryDepth:Int = 0;
	var fnDeclCounts:Map<String, Int> = new Map();
	var fnParamNames:Map<String, Bool> = new Map();
	var mutRefParams:Map<String, Bool> = new Map();
	var closureCaptures:Map<String, Array<String>> = new Map();
	var curPreClonedCaptures:Null<Map<String, Bool>> = null;

	function incDeclCount(name:String, counts:Map<String, Int>):Void {
		if (name == "_") return;
		var prev = counts.get(name);
		counts.set(name, prev == null ? 1 : prev + 1);
	}

	function collectDeclCountsInExpr(
		e:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		counts:Map<String, Int>
	):Void {
		if (e == null) return;
		switch (e.kind) {
			case ECall(t, args):
				switch (t) {
					case TCTMethod(r, _): collectDeclCountsInExpr(r, counts);
					case TCTClosure(c): collectDeclCountsInExpr(c, counts);
					case _:
				}
				for (a in args) collectDeclCountsInExpr(a, counts);
			case EBinary(_, l, r):
				collectDeclCountsInExpr(l, counts);
				collectDeclCountsInExpr(r, counts);
			case EUnary(_, x) | ECast(x, _, _):
				collectDeclCountsInExpr(x, counts);
			case ECond(c, t, f):
				collectDeclCountsInExpr(c, counts);
				collectDeclCountsInExpr(t, counts);
				collectDeclCountsInExpr(f, counts);
			case EField(r, _):
				collectDeclCountsInExpr(r, counts);
			case EIndex(r, i):
				collectDeclCountsInExpr(r, counts);
				collectDeclCountsInExpr(i, counts);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectDeclCountsInExpr(el, counts);
			case EBlockExpr(stmts, tail):
				collectDeclCounts(stmts, counts);
				collectDeclCountsInExpr(tail, counts);
			case EExt(ext):
				switch (ext) {
					case RERef(_, inner) | REDeref(inner) | REClone(inner) | REBorrowCall(inner, _)
						| RERcRefCellNew(inner) | REBoxNew(inner) | RETryOp(inner) | REStaticMutexSet(_, inner):
						collectDeclCountsInExpr(inner, counts);
					case REPathCall(_, args) | REVecMacro(args) | REFormatMacro(_, args) | RESliceLit(args):
						for (a in args) collectDeclCountsInExpr(a, counts);
					case REStructLit(_, fields, spread):
						for (f in fields) collectDeclCountsInExpr(f.value, counts);
						collectDeclCountsInExpr(spread, counts);
					case REIfExpr(c, t, f):
						collectDeclCountsInExpr(c, counts);
						collectDeclCountsInExpr(t, counts);
						collectDeclCountsInExpr(f, counts);
					case REStructEnumMatch(subj, arms):
						collectDeclCountsInExpr(subj, counts);
						for (a in arms) collectDeclCountsInExpr(a.value, counts);
					case REMatchArm(subj, arms):
						collectDeclCountsInExpr(subj, counts);
						for (a in arms) {
							collectDeclCountsInExpr(a.guard, counts);
							collectDeclCountsInExpr(a.value, counts);
						}
					case REBlockUnit(stmts) | REUnsafe(stmts) | REMoveClosure(_, _, stmts) | REBorrowClosure(_, _, stmts):
						collectDeclCounts(stmts, counts);
					case _:
				}
			case _:
		}
	}

	function collectDeclCounts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		counts:Map<String, Int>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, init, _):
					incDeclCount(n, counts);
					collectDeclCountsInExpr(init, counts);
				case SAssign(t, _, v, _):
					collectDeclCountsInExpr(t, counts);
					collectDeclCountsInExpr(v, counts);
				case SExpr(e, _) | SThrow(e, _):
					collectDeclCountsInExpr(e, counts);
				case SReturn(e, _):
					collectDeclCountsInExpr(e, counts);
				case SIf(c, tb, eb, _):
					collectDeclCountsInExpr(c, counts);
					collectDeclCounts(tb, counts);
					if (eb != null) collectDeclCounts(eb, counts);
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					collectDeclCountsInExpr(c, counts);
					collectDeclCounts(b, counts);
				case SBlock(b, _):
					collectDeclCounts(b, counts);
				case SForIter(it, iter, b, _):
					incDeclCount(it, counts);
					collectDeclCountsInExpr(iter, counts);
					collectDeclCounts(b, counts);
				case SForRange(it, st, en, _, b, _):
					incDeclCount(it, counts);
					collectDeclCountsInExpr(st, counts);
					collectDeclCountsInExpr(en, counts);
					collectDeclCounts(b, counts);
				case SSwitch(subj, cases, def, _):
					collectDeclCountsInExpr(subj, counts);
					for (cs in cases) {
						var binds:Array<String> = [];
						brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(cs.pattern, binds);
						for (b in binds) incDeclCount(b, counts);
						collectDeclCountsInExpr(cs.guard, counts);
						collectDeclCounts(cs.body, counts);
					}
					if (def != null) collectDeclCounts(def, counts);
				case STryCatch(tb, _, _, cb, fb, _):
					collectDeclCounts(tb, counts);
					collectDeclCounts(cb, counts);
					if (fb != null) collectDeclCounts(fb, counts);
				case SExt(RSLetElse(_, init, eb)):
					collectDeclCountsInExpr(init, counts);
					collectDeclCounts(eb, counts);
				case SExt(RSMatchArmBlock(_, g, b)):
					collectDeclCountsInExpr(g, counts);
					collectDeclCounts(b, counts);
				case SExt(RSLoop(b)):
					collectDeclCounts(b, counts);
				case SExt(RSRecFn(_, _, _, rb)):
					collectDeclCounts(rb, counts);
				case SExt(RSMutAssign(t, v)):
					collectDeclCountsInExpr(t, counts);
					collectDeclCountsInExpr(v, counts);
				case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
					collectDeclCountsInExpr(e, counts);
				case SExt(RSTryCatchPanic(tb, _, _, cb)):
					collectDeclCounts(tb, counts);
					collectDeclCounts(cb, counts);
				case SExt(RSTryCatchMultiPanic(tb, catches)):
					collectDeclCounts(tb, counts);
					for (c in catches) collectDeclCounts(c.body, counts);
				case _:
			}
		}
	}

	function isUniqueFnLocal(name:String):Bool {
		if (name == "_" || fnParamNames.exists(name)) return false;
		var c = fnDeclCounts.get(name);
		return c != null && c == 1;
	}

	function enterLoopScope(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		extraName:Null<String>
	):Map<String, Bool> {
		var prev = curLoopLocal;
		var next = new Map<String, Bool>();
		var declared = new Map<String, Bool>();
		collectDeclaredLocals(body, declared);
		if (extraName != null && isUniqueFnLocal(extraName)) {
			next.set(extraName, true);
		}
		for (dn in declared.keys()) {
			if (isUniqueFnLocal(dn)) {
				next.set(dn, true);
			}
		}
		curLoopLocal = next;
		return prev;
	}

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return new RustAutoClonePass().runImpl(prog);
	}

	public static function runFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return new RustAutoClonePass().runFileImpl(file);
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			files.push(runFile(f));
		}
		return {
			target: prog.target,
			files: files,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	public function runFileImpl(
		f:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (d in f.decls) {
			decls.push(rewriteDecl(d));
		}
		return {
			moduleName: f.moduleName,
			outputPath: f.outputPath,
			isTest: f.isTest,
			headerComments: f.headerComments,
			imports: f.imports,
			requiredHelpers: f.requiredHelpers,
			decls: decls
		};
	}

	function effectiveOwnedType(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TType<RustTyExt>> {
		var ty = e.ty;
		switch (e.kind) {
			case EExt(REClone(_)) | ECall(TCTMethod(_, "clone"), []):
				while (ty != null) {
					switch (ty) {
						case TTyExt(RTRef(_, _, inner)): ty = inner;
						case _: break;
					}
				}
			case _:
		}
		return ty;
	}

	function isCopyOrRefType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return true;
		return switch (ty) {
			case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar | TSUnit | TSVoid | TSNever): true;
			case TTyFloat(_, _): true;
			case TTyExt(RTRef(_, _, _)): true;
			case TTyExt(RTSlice(false, _)): true;
			case TTyNullable(inner): isCopyOrRefType(inner);
			case _: false;
		};
	}

	function isCopyFieldAccessOf(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name;
			case EField(recv, _): isCopyFieldAccessOf(recv, name);
			case _: false;
		};
	}

	function exprOnlyReadsIdentCopyFields(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n != name;
			case EField(_, _):
				if (isCopyFieldAccessOf(e, name)) {
					isCopyOrRefType(e.ty);
				} else {
					true;
				}
			case EBinary(_, l, r): exprOnlyReadsIdentCopyFields(l, name) && exprOnlyReadsIdentCopyFields(r, name);
			case EUnary(_, inner) | ECast(inner, _, _): exprOnlyReadsIdentCopyFields(inner, name);
			case ECond(c, t, f):
				exprOnlyReadsIdentCopyFields(c, name)
				&& exprOnlyReadsIdentCopyFields(t, name)
				&& exprOnlyReadsIdentCopyFields(f, name);
			case EExt(REIfExpr(c, t, f)):
				exprOnlyReadsIdentCopyFields(c, name)
				&& exprOnlyReadsIdentCopyFields(t, name)
				&& exprOnlyReadsIdentCopyFields(f, name);
			case EBlockExpr(stmts, tail):
				stmts.length == 0 && tail != null && exprOnlyReadsIdentCopyFields(tail, name);
			case _: !exprUsesIdentAsNonCopy(e, name);
		};
	}

	function collectPatBindNames(p:TPattern<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Void {
		switch (p) {
			case PBind(n, _):
				if (n != "_") out.push(n);
			case PEnum(_, _, args):
				for (a in args) collectPatBindNames(a, out);
			case _:
		}
	}

	function canBorrowMatchSubject(
		subj:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		arms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>
	):Bool {
		var isPlace = switch (subj.kind) {
			case EIdent(_) | EField(_, _): true;
			case _: false;
		};
		if (!isPlace || isCopyOrRefType(subj.ty)) return false;
		var anyBind = false;
		for (a in arms) {
			var binds:Array<String> = [];
			collectPatBindNames(a.pat, binds);
			for (bn in binds) {
				anyBind = true;
				if (a.guard != null && !exprOnlyReadsIdentCopyFields(a.guard, bn)) return false;
				if (!exprOnlyReadsIdentCopyFields(a.value, bn)) return false;
			}
		}
		return anyBind;
	}

	function exprUsesIdentAsNonCopy(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name && !isCopyOrRefType(e.ty);
			case EField(recv, _): exprUsesIdentAsNonCopy(recv, name);
			case EIndex(recv, idx): exprUsesIdentAsNonCopy(recv, name) || exprUsesIdentAsNonCopy(idx, name);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprUsesIdentAsNonCopy(recv, name);
					case TCTClosure(c): exprUsesIdentAsNonCopy(c, name);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (exprUsesIdentAsNonCopy(a, name)) return true;
				false;
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (stmtUsesIdentAsNonCopy(s, name)) return true;
				tail != null && exprUsesIdentAsNonCopy(tail, name);
			case EBinary(_, l, r): exprUsesIdentAsNonCopy(l, name) || exprUsesIdentAsNonCopy(r, name);
			case EUnary(_, inner) | ECast(inner, _, _): exprUsesIdentAsNonCopy(inner, name);
			case ECond(c, t, f): exprUsesIdentAsNonCopy(c, name) || exprUsesIdentAsNonCopy(t, name) || exprUsesIdentAsNonCopy(f, name);
			case EExt(ext):
				switch (ext) {
					case REClone(inner) | RERef(_, inner) | REDeref(inner) | REBorrowCall(inner, _) | RERcRefCellNew(inner) | REBoxNew(inner) | REStaticMutexSet(_, inner):
						exprUsesIdentAsNonCopy(inner, name);
					case REBlockUnit(stmts):
						for (s in stmts) if (stmtUsesIdentAsNonCopy(s, name)) return true;
						false;
					case REPathCall(_, args) | REVecMacro(args) | REFormatMacro(_, args):
						for (a in args) if (exprUsesIdentAsNonCopy(a, name)) return true;
						false;
					case REStructLit(_, fields, spread):
						for (f in fields) if (exprUsesIdentAsNonCopy(f.value, name)) return true;
						spread != null && exprUsesIdentAsNonCopy(spread, name);
					case REIfExpr(c, t, f): exprUsesIdentAsNonCopy(c, name) || exprUsesIdentAsNonCopy(t, name) || exprUsesIdentAsNonCopy(f, name);
					case REStructEnumMatch(subj, arms):
						if (exprUsesIdentAsNonCopy(subj, name)) return true;
						for (a in arms) if (exprUsesIdentAsNonCopy(a.value, name)) return true;
						false;
					case REMatchArm(subj, arms):
						if (exprUsesIdentAsNonCopy(subj, name)) return true;
						for (a in arms) if (exprUsesIdentAsNonCopy(a.value, name)) return true;
						false;
					case _: false;
				}
			case _: false;
		};
	}

	function stmtUsesIdentAsNonCopy(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprUsesIdentAsNonCopy(init, name);
			case SAssign(t, _, v, _): exprUsesIdentAsNonCopy(t, name) || exprUsesIdentAsNonCopy(v, name);
			case SExpr(e, _): exprUsesIdentAsNonCopy(e, name);
			case SReturn(e, _): e != null && exprUsesIdentAsNonCopy(e, name);
			case SBlock(st, _):
				for (x in st) if (stmtUsesIdentAsNonCopy(x, name)) return true;
				false;
			case SIf(c, tb, eb, _):
				if (exprUsesIdentAsNonCopy(c, name)) return true;
				for (x in tb) if (stmtUsesIdentAsNonCopy(x, name)) return true;
				if (eb != null) for (x in eb) if (stmtUsesIdentAsNonCopy(x, name)) return true;
				false;
			case SWhile(c, b, _):
				if (exprUsesIdentAsNonCopy(c, name)) return true;
				for (x in b) if (stmtUsesIdentAsNonCopy(x, name)) return true;
				false;
			case SSwitch(subj, cases, def, _):
				if (exprUsesIdentAsNonCopy(subj, name)) return true;
				for (cs in cases) for (x in cs.body) if (stmtUsesIdentAsNonCopy(x, name)) return true;
				if (def != null) for (x in def) if (stmtUsesIdentAsNonCopy(x, name)) return true;
				false;
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, eb):
						if (exprUsesIdentAsNonCopy(init, name)) return true;
						for (x in eb) if (stmtUsesIdentAsNonCopy(x, name)) return true;
						false;
					case RSMatchArmBlock(_, g, b):
						if (g != null && exprUsesIdentAsNonCopy(g, name)) return true;
						for (x in b) if (stmtUsesIdentAsNonCopy(x, name)) return true;
						false;
					case RSMutAssign(t, v):
						exprUsesIdentAsNonCopy(t, name) || exprUsesIdentAsNonCopy(v, name);
					case RSLoop(b):
						for (x in b) if (stmtUsesIdentAsNonCopy(x, name)) return true;
						false;
					case RSExprTail(e) | RSThrowPanic(e):
						exprUsesIdentAsNonCopy(e, name);
					case RSTryCatchPanic(tb, _, _, cb):
						for (x in tb) if (stmtUsesIdentAsNonCopy(x, name)) return true;
						for (x in cb) if (stmtUsesIdentAsNonCopy(x, name)) return true;
						false;
					case RSTryCatchMultiPanic(tb, catches):
						for (x in tb) if (stmtUsesIdentAsNonCopy(x, name)) return true;
						for (c in catches) for (x in c.body) if (stmtUsesIdentAsNonCopy(x, name)) return true;
						false;
					case RSRecFn(_, _, _, b):
						for (x in b) if (stmtUsesIdentAsNonCopy(x, name)) return true;
						false;
				}
			case _: false;
		};
	}

	function rewriteDecl(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (d) {
			case DClass(s):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in s.methods) methods.push(rewriteFunc(m));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in s.staticMethods) staticMethods.push(rewriteFunc(sm));
				DClass({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor == null ? null : rewriteFunc(s.ctor),
					fields: s.fields,
					methods: methods,
					statics: s.statics,
					staticMethods: staticMethods,
					span: s.span
				});
			case DFunc(fn):
				DFunc(rewriteFunc(fn));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var rh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) rh.push(rewriteFunc(h));
				var rsh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sh in staticHelpers) rsh.push(rewriteFunc(sh));
				var rc:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					var nonCopy = new Map<String, Bool>();
					collectNonCopyLocals(tc.body, nonCopy);
					fnParamNames = new Map<String, Bool>();
					fnDeclCounts = new Map<String, Int>();
					collectDeclCounts(tc.body, fnDeclCounts);
					curLoopLocal = new Map<String, Bool>();
					var live = new Map<String, Bool>();
					rc.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rewriteStmts(tc.body, nonCopy, live, false),
						span: tc.span
					});
				}
				DTestSuite(name, rh, rsh, rc, span);
			case DExt(ext):
				DExt(switch (ext) {
					case RDAttr(attr, inner): RDAttr(attr, rewriteDecl(inner));
					case RDImplBlock(tn, tp, methods, consts):
						var rm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (m in methods) rm.push(rewriteFunc(m));
						RDImplBlock(tn, tp, rm, consts);
					case RDTraitImpl(tr, tn, tp, methods):
						var rm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (m in methods) rm.push(rewriteFunc(m));
						RDTraitImpl(tr, tn, tp, rm);
					case other: other;
				});
			case other: other;
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		var nonCopy = new Map<String, Bool>();
		fnParamNames = new Map<String, Bool>();
		mutRefParams = new Map<String, Bool>();
		for (p in fn.params) {
			fnParamNames.set(p.name, true);
			switch (p.ty) {
				case TTyExt(RTRef(true, _, _)) if (p.name != "self"):
					mutRefParams.set(p.name, true);
				case _:
			}
			if (p.name != "self" && !isCopyOrRefType(p.ty)) {
				nonCopy.set(p.name, true);
			}
		}
		collectNonCopyLocals(fn.body, nonCopy);
		fnDeclCounts = new Map<String, Int>();
		collectDeclCounts(fn.body, fnDeclCounts);
		curLoopLocal = new Map<String, Bool>();
		outerBlockLive = null;
		var live = new Map<String, Bool>();
		var newBody = rewriteStmts(fn.body, nonCopy, live, false);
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

	function collectNonCopyLocals(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		nonCopy:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, ty, _, init, _):
					var effTy = ty != null ? ty : (init != null ? init.ty : null);
					var isStructLitInit = init != null && switch (init.kind) {
						case EExt(REStructLit(_, fields, _)) if (fields.length > 0): true;
						case ERecordLit(_, fields) if (fields.length > 0): true;
						case _: false;
					};
					var isFakeUnit = effTy != null && isStructLitInit && switch (effTy) {
						case TTyScalar(TSUnit | TSVoid): true;
						case _: false;
					};
					if (isFakeUnit) {
						nonCopy.set(n, true);
					} else if (effTy != null && !isCopyOrRefType(effTy)) {
						nonCopy.set(n, true);
					} else if (effTy != null && isCopyOrRefType(effTy)) {
						nonCopy.remove(n);
					} else if (effTy == null && isStructLitInit) {
						nonCopy.set(n, true);
					}
				case SIf(_, tb, eb, _):
					collectNonCopyLocals(tb, nonCopy);
					if (eb != null) collectNonCopyLocals(eb, nonCopy);
				case SForIter(itN, it, b, _):
					if (it.ty != null) {
						switch (it.ty) {
							case TTyArray(elemTy, _):
								if (!isCopyOrRefType(elemTy)) {
									nonCopy.set(itN, true);
								}
							case _:
						}
					}
					collectNonCopyLocals(b, nonCopy);
				case SWhile(_, b, _) | SForRange(_, _, _, _, b, _) | SBlock(b, _):
					collectNonCopyLocals(b, nonCopy);
				case SSwitch(_, cases, def, _):
					for (cs in cases) collectNonCopyLocals(cs.body, nonCopy);
					if (def != null) collectNonCopyLocals(def, nonCopy);
				case SExt(RSLetElse(pat, init, eb)):
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(pat, binds);
					for (b in binds) {
						if (init.ty != null && !isCopyOrRefType(init.ty)) {
							nonCopy.set(b, true);
						}
					}
					collectNonCopyLocals(eb, nonCopy);
				case SExt(RSMatchArmBlock(_, _, b)) | SExt(RSLoop(b)):
					collectNonCopyLocals(b, nonCopy);
				case SExt(RSRecFn(_, _, _, rb)):
					collectNonCopyLocals(rb, nonCopy);
				case _:
			}
		}
	}

	function collectDeclaredLocals(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		declared:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, _, _):
					declared.set(n, true);
				case SIf(_, tb, eb, _):
					collectDeclaredLocals(tb, declared);
					if (eb != null) collectDeclaredLocals(eb, declared);
				case SWhile(_, b, _) | SBlock(b, _):
					collectDeclaredLocals(b, declared);
				case SForIter(it, _, b, _) | SForRange(it, _, _, _, b, _):
					declared.set(it, true);
					collectDeclaredLocals(b, declared);
				case SSwitch(_, cases, def, _):
					for (cs in cases) collectDeclaredLocals(cs.body, declared);
					if (def != null) collectDeclaredLocals(def, declared);
				case SExt(RSLetElse(_, _, eb)):
					collectDeclaredLocals(eb, declared);
				case SExt(RSMatchArmBlock(_, _, b)) | SExt(RSLoop(b)):
					collectDeclaredLocals(b, declared);
				case SExt(RSRecFn(_, _, _, rb)):
					collectDeclaredLocals(rb, declared);
				case SExpr(e, _) | SReturn(e, _):
					if (e != null) collectDeclaredLocalsExpr(e, declared);
				case SExt(RSExprTail(e)):
					collectDeclaredLocalsExpr(e, declared);
				case _:
			}
		}
	}

	function collectDeclaredLocalsExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		declared:Map<String, Bool>
	):Void {
		switch (e.kind) {
			case EBlockExpr(stmts, tail):
				collectDeclaredLocals(stmts, declared);
				if (tail != null) collectDeclaredLocalsExpr(tail, declared);
			case EExt(REIfExpr(c, t, f)):
				collectDeclaredLocalsExpr(c, declared);
				collectDeclaredLocalsExpr(t, declared);
				if (f != null) collectDeclaredLocalsExpr(f, declared);
			case EExt(REMatchArm(subj, arms)):
				collectDeclaredLocalsExpr(subj, declared);
				for (a in arms) collectDeclaredLocalsExpr(a.value, declared);
			case EExt(REStructEnumMatch(subj, arms)):
				collectDeclaredLocalsExpr(subj, declared);
				for (a in arms) collectDeclaredLocalsExpr(a.value, declared);
			case EExt(REMoveClosure(_, _, b)) | EExt(REBorrowClosure(_, _, b)) | EExt(REBlockUnit(b)):
				collectDeclaredLocals(b, declared);
			case _:
		}
	}

	function cloneMoveClosureCaptures(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		caps:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) cloneMoveClosureCapturesStmt(s, caps)];
	}

	function cloneMoveClosureCapturesStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		caps:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? cloneMoveClosureCapturesExpr(init, caps, true) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(t, op, cloneMoveClosureCapturesExpr(v, caps, true), sp);
			case SReturn(v, sp):
				SReturn(v != null ? cloneMoveClosureCapturesExpr(v, caps, true) : null, sp);
			case SExpr(e, sp):
				SExpr(cloneMoveClosureCapturesExpr(e, caps, false), sp);
			case SIf(c, tb, eb, sp):
				SIf(cloneMoveClosureCapturesExpr(c, caps, false), cloneMoveClosureCaptures(tb, caps), eb != null ? cloneMoveClosureCaptures(eb, caps) : null, sp);
			case SWhile(c, b, sp):
				SWhile(cloneMoveClosureCapturesExpr(c, caps, false), cloneMoveClosureCaptures(b, caps), sp);
			case SBlock(b, sp):
				SBlock(cloneMoveClosureCaptures(b, caps), sp);
			case SExt(RSMatchArmBlock(p, g, b)):
				SExt(RSMatchArmBlock(p, g, cloneMoveClosureCaptures(b, caps)));
			case SExt(RSLetElse(p, init, eb)):
				SExt(RSLetElse(p, cloneMoveClosureCapturesExpr(init, caps, true), cloneMoveClosureCaptures(eb, caps)));
			case SExt(RSLoop(b)):
				SExt(RSLoop(cloneMoveClosureCaptures(b, caps)));
			case _: s;
		};
	}

	function cloneMoveClosureCapturesExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		caps:Map<String, Bool>,
		inMovePos:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIdent(n) if (inMovePos && caps.exists(n)):
				CoreAst.mkExpr(EExt(REClone(e)), e.ty, e.span);
			case ECond(c, t, f):
				CoreAst.mkExpr(ECond(
					cloneMoveClosureCapturesExpr(c, caps, false),
					cloneMoveClosureCapturesExpr(t, caps, inMovePos),
					cloneMoveClosureCapturesExpr(f, caps, inMovePos)
				), e.ty, e.span);
			case EBlockExpr(bs, tail):
				CoreAst.mkExpr(EBlockExpr(
					cloneMoveClosureCaptures(bs, caps),
					tail != null ? cloneMoveClosureCapturesExpr(tail, caps, inMovePos) : null
				), e.ty, e.span);
			case EExt(REIfExpr(c, t, f)):
				CoreAst.mkExpr(EExt(REIfExpr(
					cloneMoveClosureCapturesExpr(c, caps, false),
					cloneMoveClosureCapturesExpr(t, caps, inMovePos),
					cloneMoveClosureCapturesExpr(f, caps, inMovePos)
				)), e.ty, e.span);
			case EExt(REMatchArm(subj, arms)):
				var na:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (a in arms) {
					var innerCaps = cloneMap(caps);
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(a.pat, binds);
					for (b in binds) innerCaps.remove(b);
					na.push({
						pat: a.pat,
						guard: a.guard != null ? cloneMoveClosureCapturesExpr(a.guard, innerCaps, false) : null,
						value: cloneMoveClosureCapturesExpr(a.value, innerCaps, inMovePos)
					});
				}
				CoreAst.mkExpr(EExt(REMatchArm(cloneMoveClosureCapturesExpr(subj, caps, true), na)), e.ty, e.span);
			case EExt(REStructEnumMatch(subj, arms)):
				var na:Array<RustStructEnumArm> = [];
				for (a in arms) {
					var innerCaps = cloneMap(caps);
					for (f in a.fields) if (f.bind != "_") innerCaps.remove(f.bind);
					na.push({
						enumName: a.enumName,
						variantName: a.variantName,
						fields: a.fields,
						isWildcard: a.isWildcard,
						value: cloneMoveClosureCapturesExpr(a.value, innerCaps, inMovePos)
					});
				}
				CoreAst.mkExpr(EExt(REStructEnumMatch(cloneMoveClosureCapturesExpr(subj, caps, true), na)), e.ty, e.span);
			case _: e;
		};
	}

	function cloneMap(m:Map<String, Bool>):Map<String, Bool> {
		var out = new Map<String, Bool>();
		for (k in m.keys()) out.set(k, true);
		return out;
	}

	function unionInto(dst:Map<String, Bool>, src:Map<String, Bool>):Void {
		for (k in src.keys()) dst.set(k, true);
	}

	function markReads(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, live:Map<String, Bool>):Void {
		switch (e.kind) {
			case EIdent(n):
				live.set(n, true);
				var caps = closureCaptures.get(n);
				if (caps != null) {
					for (c in caps) live.set(c, true);
				}
			case ECall(t, args):
				switch (t) {
					case TCTMethod(r, _): markReads(r, live);
					case TCTClosure(c): markReads(c, live);
					case _:
				}
				for (a in args) markReads(a, live);
			case EBinary(_, l, r): markReads(l, live); markReads(r, live);
			case EUnary(_, x): markReads(x, live);
			case ECast(x, _, _): markReads(x, live);
			case ECond(c, t, f): markReads(c, live); markReads(t, live); markReads(f, live);
			case EField(r, _): markReads(r, live);
			case EIndex(r, i): markReads(r, live); markReads(i, live);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) markReads(el, live);
			case ERecordLit(_, fields):
				for (f in fields) markReads(f.value, live);
			case EBlockExpr(stmts, tail):
				for (s in stmts) markStmtReads(s, live);
				if (tail != null) markReads(tail, live);
			case EExt(ext):
				switch (ext) {
					case RERef(_, inner) | REDeref(inner) | REClone(inner) | REBorrowCall(inner, _) | RERcRefCellNew(inner) | REBoxNew(inner):
						markReads(inner, live);
					case REPathCall(_, args) | REVecMacro(args) | REFormatMacro(_, args):
						for (a in args) markReads(a, live);
					case REStructLit(_, fields, spread):
						for (f in fields) markReads(f.value, live);
						if (spread != null) markReads(spread, live);
					case REStructEnumMatch(subj, arms):
						markReads(subj, live);
						for (a in arms) markReads(a.value, live);
					case REMatchArm(subj, arms):
						markReads(subj, live);
						for (a in arms) {
							if (a.guard != null) markReads(a.guard, live);
							markReads(a.value, live);
						}
					case REIfExpr(c, t, f):
						markReads(c, live); markReads(t, live); markReads(f, live);
					case REStaticMutexSet(_, v):
						markReads(v, live);
					case REBlockUnit(stmts):
						for (st in stmts) markStmtReads(st, live);
					case REMoveClosure(params, _, body) | REBorrowClosure(params, _, body):
						var innerLive = new Map<String, Bool>();
						for (st in body) markStmtReads(st, innerLive);
						for (p in params) innerLive.remove(p.name);
						unionInto(live, innerLive);
					case _:
				}
			case _:
		}
	}

	function markStmtReads(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, live:Map<String, Bool>):Void {
		switch (s) {
			case SLocal(_, _, _, init, _): if (init != null) markReads(init, live);
			case SAssign(t, _, v, _): markReads(t, live); markReads(v, live);
			case SExpr(e, _) | SThrow(e, _): markReads(e, live);
			case SReturn(e, _): if (e != null) markReads(e, live);
			case SIf(c, tb, eb, _):
				markReads(c, live);
				for (st in tb) markStmtReads(st, live);
				if (eb != null) for (st in eb) markStmtReads(st, live);
			case SWhile(c, b, _):
				markReads(c, live);
				for (st in b) markStmtReads(st, live);
			case SForIter(_, it, b, _):
				markReads(it, live);
				for (st in b) markStmtReads(st, live);
			case SForRange(_, st, en, _, b, _):
				markReads(st, live); markReads(en, live);
				for (sx in b) markStmtReads(sx, live);
			case SBlock(b, _):
				for (st in b) markStmtReads(st, live);
			case SSwitch(subj, cases, def, _):
				markReads(subj, live);
				for (cs in cases) {
					if (cs.guard != null) markReads(cs.guard, live);
					for (st in cs.body) markStmtReads(st, live);
				}
				if (def != null) for (st in def) markStmtReads(st, live);
			case SExt(RSLetElse(_, v, eb)):
				markReads(v, live);
				for (st in eb) markStmtReads(st, live);
			case SExt(RSMatchArmBlock(_, g, b)):
				if (g != null) markReads(g, live);
				for (st in b) markStmtReads(st, live);
			case SExt(RSLoop(b)):
				for (st in b) markStmtReads(st, live);
			case SExt(RSRecFn(_, params, _, rb)):
				var innerLive = new Map<String, Bool>();
				for (st in rb) markStmtReads(st, innerLive);
				for (p in params) innerLive.remove(p.name);
				unionInto(live, innerLive);
			case SExt(RSMutAssign(t, v)):
				markReads(t, live); markReads(v, live);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				markReads(e, live);
			case STryCatch(tb, _, _, cb, fb, _):
				for (st in tb) markStmtReads(st, live);
				for (st in cb) markStmtReads(st, live);
				if (fb != null) for (st in fb) markStmtReads(st, live);
			case SExt(RSTryCatchPanic(tb, _, _, cb)):
				for (st in tb) markStmtReads(st, live);
				for (st in cb) markStmtReads(st, live);
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				for (st in tb) markStmtReads(st, live);
				for (c in catches) for (st in c.body) markStmtReads(st, live);
			case _:
		}
	}

	function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		nonCopy:Map<String, Bool>,
		live:Map<String, Bool>,
		inLoop:Bool
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
		var savedClosures:Array<{name:String, prev:Null<Array<String>>}> = [];
		for (st in stmts) {
			switch (st) {
				case SLocal(n, _, _, init, _) if (init != null):
					switch (init.kind) {
						case EExt(REBorrowClosure(params, _, body)):
							var capMap = new Map<String, Bool>();
							for (bst in body) markStmtReads(bst, capMap);
							for (p in params) capMap.remove(p.name);
							var decls = new Map<String, Bool>();
							collectDeclaredLocals(body, decls);
							for (dn in decls.keys()) capMap.remove(dn);
							var capList = [for (k in capMap.keys()) k];
							if (capList.length > 0) {
								savedClosures.push({name: n, prev: closureCaptures.get(n)});
								closureCaptures.set(n, capList);
							}
						case _:
					}
				case _:
			}
		}
		var i = stmts.length - 1;
		while (i >= 0) {
			out.push(rewriteStmt(stmts[i], nonCopy, live, inLoop));
			i--;
		}
		var sci = savedClosures.length - 1;
		while (sci >= 0) {
			var sc = savedClosures[sci];
			if (sc.prev == null) closureCaptures.remove(sc.name);
			else closureCaptures.set(sc.name, sc.prev);
			sci--;
		}
		out.reverse();
		return out;
	}

	function rewriteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		nonCopy:Map<String, Bool>,
		live:Map<String, Bool>,
		inLoop:Bool
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				// In backward liveness, reads of `n` after this binding refer to the new
				// binding, whereas reads of `n` inside `init` refer to any outer binding.
				live.remove(n);
				if (outerBlockLive != null && outerBlockLive.exists(n)) {
					live.set(n, true);
				}
				var rInit = init == null ? null : rewriteExpr(init, nonCopy, live, true, inLoop);
				SLocal(n, ty, m, rInit, sp);
			case SAssign(t, op, v, sp):
				markReads(t, live);
				var rv = rewriteExpr(v, nonCopy, live, true, inLoop);
				SAssign(t, op, rv, sp);
			case SExpr(e, sp):
				SExpr(rewriteExpr(e, nonCopy, live, false, inLoop), sp);
			case SReturn(v, sp):
				var canMoveOnReturn = (closureDepth == 0);
				if (canMoveOnReturn) {
					var retKeys = [for (k in live.keys()) k];
					for (k in retKeys) live.remove(k);
				}
				SReturn(v == null ? null : rewriteExpr(v, nonCopy, live, true, canMoveOnReturn ? false : inLoop), sp);
			case SThrow(v, sp):
				var canMoveOnThrow = (closureDepth == 0 && tryDepth == 0);
				if (canMoveOnThrow) {
					var thrKeys = [for (k in live.keys()) k];
					for (k in thrKeys) live.remove(k);
				}
				SThrow(rewriteExpr(v, nonCopy, live, true, canMoveOnThrow ? false : inLoop), sp);
			case SIf(c, tb, eb, sp):
				var lThen = cloneMap(live);
				var lElse = cloneMap(live);
				var rTb = rewriteStmts(tb, nonCopy, lThen, inLoop);
				var rEb = eb == null ? null : rewriteStmts(eb, nonCopy, lElse, inLoop);
				unionInto(live, lThen);
				if (rEb != null) unionInto(live, lElse);
				var rC = rewriteExpr(c, nonCopy, live, false, inLoop);
				SIf(rC, rTb, rEb, sp);
			case SWhile(c, b, sp):
				var lLoop = cloneMap(live);
				markReads(c, lLoop);
				for (st in b) markStmtReads(st, lLoop);
				var prevLoop = enterLoopScope(b, null);
				var bodyLive = cloneMap(lLoop);
				for (ln in curLoopLocal.keys()) bodyLive.remove(ln);
				var rB = rewriteStmts(b, nonCopy, bodyLive, true);
				var condLive = cloneMap(lLoop);
				for (ln in curLoopLocal.keys()) condLive.remove(ln);
				var rC = rewriteExpr(c, nonCopy, condLive, false, true);
				curLoopLocal = prevLoop;
				unionInto(live, lLoop);
				SWhile(rC, rB, sp);
			case SForIter(itN, it, b, sp):
				var lLoop = cloneMap(live);
				for (st in b) markStmtReads(st, lLoop);
				var prevLoop = enterLoopScope(b, itN);
				var bodyLive = cloneMap(lLoop);
				for (ln in curLoopLocal.keys()) bodyLive.remove(ln);
				var rB = rewriteStmts(b, nonCopy, bodyLive, true);
				curLoopLocal = prevLoop;
				unionInto(live, lLoop);
				live.remove(itN);
				var rIt = rewriteExpr(it, nonCopy, live, true, inLoop);
				SForIter(itN, rIt, rB, sp);
			case SForRange(itN, st, en, inc, b, sp):
				var lLoop = cloneMap(live);
				for (sx in b) markStmtReads(sx, lLoop);
				var prevLoop = enterLoopScope(b, itN);
				var bodyLive = cloneMap(lLoop);
				for (ln in curLoopLocal.keys()) bodyLive.remove(ln);
				var rB = rewriteStmts(b, nonCopy, bodyLive, true);
				curLoopLocal = prevLoop;
				unionInto(live, lLoop);
				live.remove(itN);
				var rEn = rewriteExpr(en, nonCopy, live, false, inLoop);
				var rSt = rewriteExpr(st, nonCopy, live, false, inLoop);
				SForRange(itN, rSt, rEn, inc, rB, sp);
			case SBlock(b, sp):
				SBlock(rewriteStmts(b, nonCopy, live, inLoop), sp);
			case SSwitch(subj, cases, def, sp):
				var merged = cloneMap(live);
				var rc:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (cs in cases) {
					var lc = cloneMap(live);
					var armNonCopy = cloneMap(nonCopy);
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(cs.pattern, binds);
					var subjEffTy = effectiveOwnedType(subj);
					var subjIsCopyOrRef = subjEffTy != null && isCopyOrRefType(subjEffTy);
					for (b in binds) {
						lc.remove(b);
						if (subjIsCopyOrRef) {
							armNonCopy.remove(b);
						} else if (!armNonCopy.exists(b)) {
							armNonCopy.set(b, true);
						}
					}
					var rb = rewriteStmts(cs.body, armNonCopy, lc, inLoop);
					var rGuard = cs.guard == null ? null : rewriteExpr(cs.guard, armNonCopy, lc, false, inLoop);
					for (b in binds) lc.remove(b);
					unionInto(merged, lc);
					rc.push({pattern: cs.pattern, guard: rGuard, body: rb});
				}
				var rDef:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
				if (def != null) {
					var ld = cloneMap(live);
					rDef = rewriteStmts(def, nonCopy, ld, inLoop);
					unionInto(merged, ld);
				}
				unionInto(live, merged);
				var rSubj = rewriteExpr(subj, nonCopy, live, false, inLoop);
				SSwitch(rSubj, rc, rDef, sp);
			case SExt(RSLetElse(pat, init, eb)):
				var binds:Array<String> = [];
				brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(pat, binds);
				for (b in binds) live.remove(b);
				var le = cloneMap(live);
				var rEb = rewriteStmts(eb, nonCopy, le, inLoop);
				unionInto(live, le);
				var rInit = rewriteExpr(init, nonCopy, live, true, inLoop);
				SExt(RSLetElse(pat, rInit, rEb));
			case SExt(RSMatchArmBlock(pat, g, b)):
				var armNonCopy = cloneMap(nonCopy);
				var binds:Array<String> = [];
				brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(pat, binds);
				for (bn in binds) {
					if (!armNonCopy.exists(bn)) {
						armNonCopy.set(bn, true);
					}
				}
				var rB = rewriteStmts(b, armNonCopy, live, inLoop);
				var rG = g == null ? null : rewriteExpr(g, armNonCopy, live, false, inLoop);
				SExt(RSMatchArmBlock(pat, rG, rB));
			case SExt(RSLoop(b)):
				var lLoop = cloneMap(live);
				for (st in b) markStmtReads(st, lLoop);
				var prevLoop = enterLoopScope(b, null);
				var bodyLive = cloneMap(lLoop);
				for (ln in curLoopLocal.keys()) bodyLive.remove(ln);
				var rB = rewriteStmts(b, nonCopy, bodyLive, true);
				curLoopLocal = prevLoop;
				unionInto(live, lLoop);
				SExt(RSLoop(rB));
			case SExt(RSRecFn(rn, rp, rRet, rb)):
				var innerNonCopy = cloneMap(nonCopy);
				for (p in rp) {
					if (isCopyOrRefType(p.ty)) innerNonCopy.remove(p.name);
					else innerNonCopy.set(p.name, true);
				}
				collectNonCopyLocals(rb, innerNonCopy);
				var innerLive = new Map<String, Bool>();
				var prevRfLoop = curLoopLocal;
				curLoopLocal = new Map<String, Bool>();
				closureDepth++;
				var rBody = rewriteStmts(rb, innerNonCopy, innerLive, false);
				closureDepth--;
				curLoopLocal = prevRfLoop;
				for (p in rp) innerLive.remove(p.name);
				unionInto(live, innerLive);
				SExt(RSRecFn(rn, rp, rRet, rBody));
			case SExt(RSMutAssign(t, v)):
				markReads(t, live);
				var rV = rewriteExpr(v, nonCopy, live, true, inLoop);
				SExt(RSMutAssign(t, rV));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, nonCopy, live, true, inLoop)));
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(rewriteExpr(e, nonCopy, live, true, inLoop)));
			case STryCatch(tb, cn, ct, cb, fb, sp):
				var rFb = fb == null ? null : rewriteStmts(fb, nonCopy, live, inLoop);
				var lc = cloneMap(live);
				lc.remove(cn);
				var rCb = rewriteStmts(cb, nonCopy, lc, inLoop);
				var lt = cloneMap(live);
				unionInto(lt, lc);
				tryDepth++;
				var rTb = rewriteStmts(tb, nonCopy, lt, inLoop);
				tryDepth--;
				unionInto(live, lt);
				STryCatch(rTb, cn, ct, rCb, rFb, sp);
			case SExt(RSTryCatchPanic(tb, cn, ct, cb)):
				var lc = cloneMap(live);
				lc.remove(cn);
				var rCb = rewriteStmts(cb, nonCopy, lc, inLoop);
				var lt = cloneMap(live);
				unionInto(lt, lc);
				tryDepth++;
				var rTb = rewriteStmts(tb, nonCopy, lt, inLoop);
				tryDepth--;
				unionInto(live, lt);
				SExt(RSTryCatchPanic(rTb, cn, ct, rCb));
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				var merged = cloneMap(live);
				var rCatches = [];
				for (c in catches) {
					var lc = cloneMap(live);
					lc.remove(c.errName);
					var rBody = rewriteStmts(c.body, nonCopy, lc, inLoop);
					unionInto(merged, lc);
					rCatches.push({errName: c.errName, catchType: c.catchType, body: rBody});
				}
				tryDepth++;
				var rTb = rewriteStmts(tb, nonCopy, cloneMap(merged), inLoop);
				tryDepth--;
				unionInto(live, merged);
				SExt(RSTryCatchMultiPanic(rTb, rCatches));
			case other:
				other;
		};
	}

	function rewriteExprList(
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		nonCopy:Map<String, Bool>,
		live:Map<String, Bool>,
		inMovePos:Bool,
		inLoop:Bool
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out = new Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>();
		var i = args.length - 1;
		while (i >= 0) {
			out.push(rewriteExpr(args[i], nonCopy, live, inMovePos, inLoop));
			i--;
		}
		out.reverse();
		return out;
	}

	function isAlwaysCloneOnMoveTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRcRefCell(_)): true;
			case TTyNullable(TTyExt(RTRcRefCell(_))): true;
			case TTyNullable(TTyArray(_, false)): true;
			case TTyFn(_, _): true;
			case TTyNullable(TTyFn(_, _)): true;
			case _: false;
		};
	}

	function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		nonCopy:Map<String, Bool>,
		live:Map<String, Bool>,
		inMovePos:Bool,
		inLoop:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIdent(n):
				var shouldClone = inMovePos && nonCopy.exists(n) && ((inLoop && !curLoopLocal.exists(n)) || live.exists(n));
				live.set(n, true);
				if (shouldClone) {
					CoreAst.mkExpr(EExt(REClone(e)), e.ty, e.span);
				} else {
					e;
				}
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): markReads(recv, live);
					case TCTClosure(c): markReads(c, live);
					case _:
				}
				for (a in args) {
					switch (a.kind) {
						case EExt(RERef(_, _)): markReads(a, live);
						case _:
					}
				}
				var isOptIsOfType = switch (target) {
					case TCTStaticMethod("Std", "is_of_type") if (args.length == 2):
						args[0].ty != null && switch (args[0].ty) {
							case TTyNullable(_): true;
							case _: false;
						};
					case _: false;
				};
				var rArgs = if (isOptIsOfType) {
					var a1 = rewriteExpr(args[1], nonCopy, live, true, inLoop);
					var a0 = rewriteExpr(args[0], nonCopy, live, false, inLoop);
					[a0, a1];
				} else {
					rewriteExprList(args, nonCopy, live, true, inLoop);
				};
				var rTarget = switch (target) {
					case TCTMethod(recv, name):
						TCTMethod(rewriteExpr(recv, nonCopy, live, false, inLoop), name);
					case TCTClosure(c):
						TCTClosure(rewriteExpr(c, nonCopy, live, false, inLoop));
					case other: other;
				};
				CoreAst.mkExpr(ECall(rTarget, rArgs), e.ty, e.span);
			case EBinary(op, l, r):
				var rr = rewriteExpr(r, nonCopy, live, false, inLoop);
				var rl = rewriteExpr(l, nonCopy, live, false, inLoop);
				CoreAst.mkExpr(EBinary(op, rl, rr), e.ty, e.span);
			case EUnary(op, x):
				CoreAst.mkExpr(EUnary(op, rewriteExpr(x, nonCopy, live, false, inLoop)), e.ty, e.span);
			case ECast(x, ty, k):
				CoreAst.mkExpr(ECast(rewriteExpr(x, nonCopy, live, inMovePos, inLoop), ty, k), e.ty, e.span);
			case ECond(c, t, f):
				var lT = cloneMap(live);
				var lF = cloneMap(live);
				var rT = rewriteExpr(t, nonCopy, lT, inMovePos, inLoop);
				var rF = rewriteExpr(f, nonCopy, lF, inMovePos, inLoop);
				unionInto(live, lT);
				unionInto(live, lF);
				var rC = rewriteExpr(c, nonCopy, live, false, inLoop);
				CoreAst.mkExpr(ECond(rC, rT, rF), e.ty, e.span);
			case EField(r, n):
				var out = CoreAst.mkExpr(EField(rewriteExpr(r, nonCopy, live, false, inLoop), n), e.ty, e.span);
				if (inMovePos && isAlwaysCloneOnMoveTy(e.ty)) CoreAst.mkExpr(EExt(REClone(out)), e.ty, e.span) else out;
			case EIndex(r, i):
				var ri = rewriteExpr(i, nonCopy, live, false, inLoop);
				var rr = rewriteExpr(r, nonCopy, live, false, inLoop);
				var out = CoreAst.mkExpr(EIndex(rr, ri), e.ty, e.span);
				if (inMovePos && isAlwaysCloneOnMoveTy(e.ty)) CoreAst.mkExpr(EExt(REClone(out)), e.ty, e.span) else out;
			case EArrayLit(elems):
				CoreAst.mkExpr(EArrayLit(rewriteExprList(elems, nonCopy, live, true, inLoop)), e.ty, e.span);
			case ERecordLit(n, fields):
				var rf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				var i = fields.length - 1;
				while (i >= 0) {
					var f = fields[i];
					rf.push({name: f.name, value: rewriteExpr(f.value, nonCopy, live, true, inLoop)});
					i--;
				}
				rf.reverse();
				CoreAst.mkExpr(ERecordLit(n, rf), e.ty, e.span);
			case ETupleLit(elems):
				CoreAst.mkExpr(ETupleLit(rewriteExprList(elems, nonCopy, live, true, inLoop)), e.ty, e.span);
			case EBlockExpr(stmts, tail):
				var prevOuterBlockLive = outerBlockLive;
				var savedOuter = cloneMap(live);
				outerBlockLive = cloneMap(live);
				var blockNonCopy = cloneMap(nonCopy);
				collectNonCopyLocals(stmts, blockNonCopy);
				var prevPreCloned = curPreClonedCaptures;
				var isClosureCapWrap = tail != null && switch (tail.kind) {
					case EExt(REMoveClosure(_, _, _)): true;
					case _: false;
				};
				if (isClosureCapWrap) {
					var alreadyCloned = new Map<String, Bool>();
					for (st in stmts) {
						switch (st) {
							case SLocal(sn, null, TMVar, {kind: EExt(REClone({kind: EIdent(sm)}))}, _) if (sn == sm):
								alreadyCloned.set(sn, true);
							case SLocal("__self_cap", null, TMVar, {kind: EExt(REClone({kind: EIdent("self")}))}, _):
								alreadyCloned.set("self", true);
							case _:
						}
					}
					if (alreadyCloned.keys().hasNext()) {
						curPreClonedCaptures = alreadyCloned;
					}
				}
				var rTail = tail == null ? null : rewriteExpr(tail, blockNonCopy, live, inMovePos, inLoop);
				curPreClonedCaptures = prevPreCloned;
				var rStmts = rewriteStmts(stmts, blockNonCopy, live, inLoop);
				outerBlockLive = prevOuterBlockLive;
				unionInto(live, savedOuter);
				CoreAst.mkExpr(EBlockExpr(rStmts, rTail), e.ty, e.span);
			case EExt(ext):
				var rExt = switch (ext) {
					case RERef(m, inner):
						var effInner = switch (inner.kind) {
							case EExt(REMoveClosure(ps, rt, body)) if (m):
								CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, body)), inner.ty, inner.span);
							case _: inner;
						};
						RERef(m, rewriteExpr(effInner, nonCopy, live, false, inLoop));
					case REDeref(inner):
						REDeref(rewriteExpr(inner, nonCopy, live, false, inLoop));
					case REClone(inner):
						REClone(rewriteExpr(inner, nonCopy, live, false, inLoop));
					case REBorrowCall(inner, m):
						REBorrowCall(rewriteExpr(inner, nonCopy, live, false, inLoop), m);
					case RERcRefCellNew(inner):
						RERcRefCellNew(rewriteExpr(inner, nonCopy, live, true, inLoop));
					case REBoxNew(inner):
						REBoxNew(rewriteExpr(inner, nonCopy, live, true, inLoop));
					case REPathCall(segs, args):
						REPathCall(segs, rewriteExprList(args, nonCopy, live, true, inLoop));
					case REStructLit(n, fields, spread):
						var rSpread = spread == null ? null : rewriteExpr(spread, nonCopy, live, true, inLoop);
						var rf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						var i = fields.length - 1;
						while (i >= 0) {
							var f = fields[i];
							rf.push({name: f.name, value: rewriteExpr(f.value, nonCopy, live, true, inLoop)});
							i--;
						}
						rf.reverse();
						REStructLit(n, rf, rSpread);
					case REVecMacro(elems):
						REVecMacro(rewriteExprList(elems, nonCopy, live, true, inLoop));
					case REFormatMacro(fmt, args):
						REFormatMacro(fmt, rewriteExprList(args, nonCopy, live, false, inLoop));
					case REIfExpr(c, t, f):
						var lT = cloneMap(live);
						var lF = cloneMap(live);
						var rT = rewriteExpr(t, nonCopy, lT, inMovePos, inLoop);
						var rF = rewriteExpr(f, nonCopy, lF, inMovePos, inLoop);
						unionInto(live, lT);
						unionInto(live, lF);
						var rC = rewriteExpr(c, nonCopy, live, false, inLoop);
						REIfExpr(rC, rT, rF);
					case REStructEnumMatch(subj, arms):
						var merged = cloneMap(live);
						var ra:Array<RustStructEnumArm> = [];
						for (a in arms) {
							var armNonCopy = cloneMap(nonCopy);
							var binds:Array<String> = [];
							for (f in a.fields) {
								if (f.bind != "_") {
									binds.push(f.bind);
									if (!armNonCopy.exists(f.bind) && exprUsesIdentAsNonCopy(a.value, f.bind)) {
										armNonCopy.set(f.bind, true);
									}
								}
							}
							var la = cloneMap(live);
							for (b in binds) la.remove(b);
							var prevArmLoop = cloneMap(curLoopLocal);
							for (b in binds) curLoopLocal.set(b, true);
							var rv = rewriteExpr(a.value, armNonCopy, la, inMovePos, inLoop);
							curLoopLocal = prevArmLoop;
							for (b in binds) la.remove(b);
							unionInto(merged, la);
							ra.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rv});
						}
						unionInto(live, merged);
						REStructEnumMatch(rewriteExpr(subj, nonCopy, live, true, inLoop), ra);
					case REMatchArm(subj, arms):
						var merged = cloneMap(live);
						var ra:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (a in arms) {
							var la = cloneMap(live);
							var armNonCopy = cloneMap(nonCopy);
							var binds:Array<String> = [];
							brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(a.pat, binds);
							for (b in binds) {
								la.remove(b);
								if (!armNonCopy.exists(b) && (exprUsesIdentAsNonCopy(a.value, b) || subj.ty == null || !isCopyOrRefType(subj.ty))) {
									armNonCopy.set(b, true);
								}
							}
							var prevArmLoop = cloneMap(curLoopLocal);
							for (b in binds) curLoopLocal.set(b, true);
							var rv = rewriteExpr(a.value, armNonCopy, la, inMovePos, inLoop);
							var rg = a.guard == null ? null : rewriteExpr(a.guard, armNonCopy, la, false, inLoop);
							curLoopLocal = prevArmLoop;
							for (b in binds) la.remove(b);
							unionInto(merged, la);
							ra.push({pat: a.pat, guard: rg, value: rv});
						}
						unionInto(live, merged);
						var rSubj = if (canBorrowMatchSubject(subj, arms)) {
							var inner = rewriteExpr(subj, nonCopy, live, false, inLoop);
							var refTy = inner.ty != null ? TTyExt(RTRef(false, null, inner.ty)) : null;
							CoreAst.mkExpr(EExt(RERef(false, inner)), refTy, inner.span);
						} else {
							rewriteExpr(subj, nonCopy, live, true, inLoop);
						};
						REMatchArm(rSubj, ra);
					case REStaticMutexSet(n, v):
						REStaticMutexSet(n, rewriteExpr(v, nonCopy, live, true, inLoop));
					case REBlockUnit(stmts):
						var blockNonCopy = cloneMap(nonCopy);
						collectNonCopyLocals(stmts, blockNonCopy);
						REBlockUnit(rewriteStmts(stmts, blockNonCopy, live, inLoop));
					case REMoveClosure(params, retTy, body):
						var innerNonCopy = cloneMap(nonCopy);
						for (p in params) {
							if (isCopyOrRefType(p.ty)) innerNonCopy.remove(p.name);
							else innerNonCopy.set(p.name, true);
						}
						collectNonCopyLocals(body, innerNonCopy);
						var innerLive = new Map<String, Bool>();
						var preDeclared = new Map<String, Bool>();
						collectDeclaredLocals(body, preDeclared);
						for (k in nonCopy.keys()) {
							if (!preDeclared.exists(k)) innerLive.set(k, true);
						}
						for (p in params) innerLive.remove(p.name);
						var prevClLoop = curLoopLocal;
						curLoopLocal = new Map<String, Bool>();
						closureDepth++;
						var rBody = rewriteStmts(body, innerNonCopy, innerLive, true);
						closureDepth--;
						curLoopLocal = prevClLoop;
						var captured = new Map<String, Bool>();
						for (st in rBody) markStmtReads(st, captured);
						for (p in params) captured.remove(p.name);
						var closureDeclared = new Map<String, Bool>();
						collectDeclaredLocals(rBody, closureDeclared);
						for (dn in closureDeclared.keys()) captured.remove(dn);
						var capNonCopy = new Map<String, Bool>();
						for (cap in captured.keys()) {
							if (cap != "self" && cap != "__fn_guard" && !StringTools.startsWith(cap, "__arg") && (nonCopy.exists(cap) || mutRefParams.exists(cap))) {
								capNonCopy.set(cap, true);
							}
						}
						if (capNonCopy.keys().hasNext()) {
							rBody = cloneMoveClosureCaptures(rBody, capNonCopy);
						}
						var preStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (cap in captured.keys()) {
							if (cap == "__fn_guard" || StringTools.startsWith(cap, "__arg")) continue;
							if (curPreClonedCaptures != null && curPreClonedCaptures.exists(cap)) {
								live.set(cap, true);
								continue;
							}
							if (cap == "self") {
								var selfExpr = CoreAst.mkExpr(EIdent("self"), null, e.span);
								var selfClone = CoreAst.mkExpr(EExt(REClone(selfExpr)), null, e.span);
								preStmts.push(SLocal("__self_cap", null, TMVar, selfClone, e.span));
								rBody = substSelfInStmts(rBody, "__self_cap");
							} else if (nonCopy.exists(cap) && !mutRefParams.exists(cap) && (inLoop || live.exists(cap))) {
								var idExpr = CoreAst.mkExpr(EIdent(cap), null, e.span);
								var cloneExpr = CoreAst.mkExpr(EExt(REClone(idExpr)), null, e.span);
								preStmts.push(SLocal(cap, null, TMVar, cloneExpr, e.span));
							}
							live.set(cap, true);
						}
						if (preStmts.length > 0) {
							var closureExpr = CoreAst.mkExpr(EExt(REMoveClosure(params, retTy, rBody)), e.ty, e.span);
							return CoreAst.mkExpr(EBlockExpr(preStmts, closureExpr), e.ty, e.span);
						}
						REMoveClosure(params, retTy, rBody);
					case REBorrowClosure(params, retTy, body):
						var innerNonCopy = cloneMap(nonCopy);
						for (p in params) {
							if (isCopyOrRefType(p.ty)) innerNonCopy.remove(p.name);
							else innerNonCopy.set(p.name, true);
						}
						collectNonCopyLocals(body, innerNonCopy);
						var innerLive = new Map<String, Bool>();
						var prevClLoop = curLoopLocal;
						curLoopLocal = new Map<String, Bool>();
						closureDepth++;
						var rBody = rewriteStmts(body, innerNonCopy, innerLive, true);
						closureDepth--;
						curLoopLocal = prevClLoop;
						var captured = new Map<String, Bool>();
						for (st in rBody) markStmtReads(st, captured);
						for (p in params) captured.remove(p.name);
						var closureDeclared = new Map<String, Bool>();
						collectDeclaredLocals(rBody, closureDeclared);
						for (dn in closureDeclared.keys()) captured.remove(dn);
						for (cap in captured.keys()) {
							live.set(cap, true);
						}
						REBorrowClosure(params, retTy, rBody);
					case other: other;
				};
				CoreAst.mkExpr(EExt(rExt), e.ty, e.span);
			case _: e;
		};
	}

	function substSelfInStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, target:String):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) substSelfInStmt(s, target)];
	}

	function substSelfInStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, target:String):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? substSelfInExpr(init, target) : null, sp);
			case SExpr(e, sp):
				SExpr(substSelfInExpr(e, target), sp);
			case SReturn(e, sp):
				SReturn(e != null ? substSelfInExpr(e, target) : null, sp);
			case SThrow(e, sp):
				SThrow(substSelfInExpr(e, target), sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(substSelfInExpr(lhs, target), op, substSelfInExpr(rhs, target), sp);
			case SIf(c, tb, eb, sp):
				SIf(substSelfInExpr(c, target), substSelfInStmts(tb, target), eb != null ? substSelfInStmts(eb, target) : null, sp);
			case SWhile(c, body, sp):
				SWhile(substSelfInExpr(c, target), substSelfInStmts(body, target), sp);
			case SDoWhile(body, c, sp):
				SDoWhile(substSelfInStmts(body, target), substSelfInExpr(c, target), sp);
			case SForIter(itN, iter, body, sp):
				SForIter(itN, substSelfInExpr(iter, target), substSelfInStmts(body, target), sp);
			case SForRange(itN, st, en, inc, body, sp):
				SForRange(itN, substSelfInExpr(st, target), substSelfInExpr(en, target), inc, substSelfInStmts(body, target), sp);
			case SSwitch(subj, arms, def, sp):
				var na:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [
					for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? substSelfInExpr(a.guard, target) : null,
						body: substSelfInStmts(a.body, target)
					}
				];
				SSwitch(substSelfInExpr(subj, target), na, def != null ? substSelfInStmts(def, target) : null, sp);
			case STryCatch(tb, en, ct, cb, fb, sp):
				STryCatch(substSelfInStmts(tb, target), en, ct, substSelfInStmts(cb, target), fb != null ? substSelfInStmts(fb, target) : null, sp);
			case SBlock(body, sp):
				SBlock(substSelfInStmts(body, target), sp);
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(pat, init, elseBody):
						RSLetElse(pat, substSelfInExpr(init, target), substSelfInStmts(elseBody, target));
					case RSMatchArmBlock(pat, guard, body):
						RSMatchArmBlock(pat, guard != null ? substSelfInExpr(guard, target) : null, substSelfInStmts(body, target));
					case RSMutAssign(lhs, rhs):
						RSMutAssign(substSelfInExpr(lhs, target), substSelfInExpr(rhs, target));
					case RSLoop(body):
						RSLoop(substSelfInStmts(body, target));
					case RSExprTail(e):
						RSExprTail(substSelfInExpr(e, target));
					case RSThrowPanic(v):
						RSThrowPanic(substSelfInExpr(v, target));
					case RSTryCatchPanic(tb, en, ct, cb):
						RSTryCatchPanic(substSelfInStmts(tb, target), en, ct, substSelfInStmts(cb, target));
					case RSTryCatchMultiPanic(tb, catches):
						RSTryCatchMultiPanic(substSelfInStmts(tb, target), [
							for (c in catches) { errName: c.errName, catchType: c.catchType, body: substSelfInStmts(c.body, target) }
						]);
					case RSRecFn(fnName, ps, rt, body):
						RSRecFn(fnName, ps, rt, substSelfInStmts(body, target));
				});
			case SBreak(_) | SContinue(_) | SComment(_): s;
		};
	}

	function substSelfInExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, target:String):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var k = switch (e.kind) {
			case EIdent("self"): EIdent(target);
			case EField(obj, f): EField(substSelfInExpr(obj, target), f);
			case ECall(t, args):
				var rt = switch (t) {
					case TCTMethod(recv, m): TCTMethod(substSelfInExpr(recv, target), m);
					case TCTClosure(cl): TCTClosure(substSelfInExpr(cl, target));
					case other: other;
				};
				ECall(rt, [for (a in args) substSelfInExpr(a, target)]);
			case EBinary(op, l, r): EBinary(op, substSelfInExpr(l, target), substSelfInExpr(r, target));
			case EUnary(op, inner): EUnary(op, substSelfInExpr(inner, target));
			case EIndex(arr, idx): EIndex(substSelfInExpr(arr, target), substSelfInExpr(idx, target));
			case EArrayLit(elems): EArrayLit([for (el in elems) substSelfInExpr(el, target)]);
			case ETupleLit(elems): ETupleLit([for (el in elems) substSelfInExpr(el, target)]);
			case ERecordLit(tn, fields): ERecordLit(tn, [for (f in fields) { name: f.name, value: substSelfInExpr(f.value, target) }]);
			case ECond(c, t, f): ECond(substSelfInExpr(c, target), substSelfInExpr(t, target), substSelfInExpr(f, target));
			case ECast(inner, ty, ck): ECast(substSelfInExpr(inner, target), ty, ck);
			case ELambda(ps, rt, body):
				ELambda(ps, rt, switch (body) {
					case TLBExpr(be): TLBExpr(substSelfInExpr(be, target));
					case TLBBlock(bs): TLBBlock(substSelfInStmts(bs, target));
				});
			case EBlockExpr(stmts, tail): EBlockExpr(substSelfInStmts(stmts, target), tail != null ? substSelfInExpr(tail, target) : null);
			case EExt(ext):
				var re = switch (ext) {
					case RERef(isMut, inner): RERef(isMut, substSelfInExpr(inner, target));
					case REDeref(inner): REDeref(substSelfInExpr(inner, target));
					case REClone(inner): REClone(substSelfInExpr(inner, target));
					case RETryOp(inner): RETryOp(substSelfInExpr(inner, target));
					case REBorrowCall(inner, m): REBorrowCall(substSelfInExpr(inner, target), m);
					case RERcRefCellNew(inner): RERcRefCellNew(substSelfInExpr(inner, target));
					case REBoxNew(inner): REBoxNew(substSelfInExpr(inner, target));
					case REVecWithCapacity(cap): REVecWithCapacity(substSelfInExpr(cap, target));
					case REVecMacro(elems): REVecMacro([for (el in elems) substSelfInExpr(el, target)]);
					case RESliceLit(elems): RESliceLit([for (el in elems) substSelfInExpr(el, target)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) substSelfInExpr(a, target)]);
					case REPathCall(p, args): REPathCall(p, [for (a in args) substSelfInExpr(a, target)]);
					case REIfExpr(c, t, f): REIfExpr(substSelfInExpr(c, target), substSelfInExpr(t, target), substSelfInExpr(f, target));
					case REMatchArm(subj, arms):
						REMatchArm(substSelfInExpr(subj, target), [
							for (a in arms) { pat: a.pat, guard: a.guard != null ? substSelfInExpr(a.guard, target) : null, value: substSelfInExpr(a.value, target) }
						]);
					case REStructLit(tn, fields, spread):
						REStructLit(tn, [for (f in fields) { name: f.name, value: substSelfInExpr(f.value, target) }], spread != null ? substSelfInExpr(spread, target) : null);
					case REStructEnumMatch(subj, arms):
						REStructEnumMatch(substSelfInExpr(subj, target), [
							for (a in arms) { enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: substSelfInExpr(a.value, target) }
						]);
					case REMoveClosure(ps, rt, body): REMoveClosure(ps, rt, substSelfInStmts(body, target));
					case REBorrowClosure(ps, rt, body): REBorrowClosure(ps, rt, substSelfInStmts(body, target));
					case REUnsafe(body): REUnsafe(substSelfInStmts(body, target));
					case REBlockUnit(body): REBlockUnit(substSelfInStmts(body, target));
					case REStaticMutexSet(n, v): REStaticMutexSet(n, substSelfInExpr(v, target));
					case REStaticMutexGet(_): ext;
				};
				EExt(re);
			case other: other;
		};
		return CoreAst.mkExpr(k, e.ty, e.span);
	}

	function reborrowMutRefArgInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var shadowed = false;
		for (st in stmts) {
			if (shadowed) {
				out.push(st);
				continue;
			}
			out.push(switch (st) {
				case SLocal(n, ty, m, init, sp):
					var res = SLocal(n, ty, m, init != null ? reborrowMutRefArgInExpr(init, name) : null, sp);
					if (n == name) shadowed = true;
					res;
				case SAssign(lhs, op, rhs, sp): SAssign(reborrowMutRefArgInExpr(lhs, name), op, reborrowMutRefArgInExpr(rhs, name), sp);
				case SReturn(v, sp): SReturn(v != null ? reborrowMutRefArgInExpr(v, name) : null, sp);
				case SThrow(v, sp): SThrow(reborrowMutRefArgInExpr(v, name), sp);
				case SExpr(v, sp): SExpr(reborrowMutRefArgInExpr(v, name), sp);
				case SIf(c, t, f, sp): SIf(reborrowMutRefArgInExpr(c, name), reborrowMutRefArgInStmts(t, name), f != null ? reborrowMutRefArgInStmts(f, name) : null, sp);
				case SWhile(c, b, sp): SWhile(reborrowMutRefArgInExpr(c, name), reborrowMutRefArgInStmts(b, name), sp);
				case SDoWhile(b, c, sp): SDoWhile(reborrowMutRefArgInStmts(b, name), reborrowMutRefArgInExpr(c, name), sp);
				case SForIter(k, it, b, sp): SForIter(k, reborrowMutRefArgInExpr(it, name), k == name ? b : reborrowMutRefArgInStmts(b, name), sp);
				case SForRange(v, s0, e0, inc, b, sp): SForRange(v, reborrowMutRefArgInExpr(s0, name), reborrowMutRefArgInExpr(e0, name), inc, v == name ? b : reborrowMutRefArgInStmts(b, name), sp);
				case SSwitch(subj, arms, def, sp):
					SSwitch(reborrowMutRefArgInExpr(subj, name), [for (a in arms) {
						var binds:Array<String> = [];
						RustPatternUtil.collectPatternBindings(a.pattern, binds);
						var sh = binds.indexOf(name) >= 0;
						{
							pattern: a.pattern,
							guard: (!sh && a.guard != null) ? reborrowMutRefArgInExpr(a.guard, name) : a.guard,
							body: sh ? a.body : reborrowMutRefArgInStmts(a.body, name)
						};
					}], def != null ? reborrowMutRefArgInStmts(def, name) : null, sp);
				case STryCatch(tb, cn, ct, cb, fb, sp):
					STryCatch(reborrowMutRefArgInStmts(tb, name), cn, ct, cn == name ? cb : reborrowMutRefArgInStmts(cb, name), fb != null ? reborrowMutRefArgInStmts(fb, name) : null, sp);
				case SBlock(bs, sp): SBlock(reborrowMutRefArgInStmts(bs, name), sp);
				case SExt(ext):
					SExt(switch (ext) {
						case RSLetElse(pat, init, eb): RSLetElse(pat, reborrowMutRefArgInExpr(init, name), reborrowMutRefArgInStmts(eb, name));
						case RSMatchArmBlock(pat, g, b):
							var binds:Array<String> = [];
							RustPatternUtil.collectPatternBindings(pat, binds);
							var sh = binds.indexOf(name) >= 0;
							RSMatchArmBlock(pat, (!sh && g != null) ? reborrowMutRefArgInExpr(g, name) : g, sh ? b : reborrowMutRefArgInStmts(b, name));
						case RSMutAssign(lhs, rhs): RSMutAssign(reborrowMutRefArgInExpr(lhs, name), reborrowMutRefArgInExpr(rhs, name));
						case RSLoop(b): RSLoop(reborrowMutRefArgInStmts(b, name));
						case RSExprTail(v): RSExprTail(reborrowMutRefArgInExpr(v, name));
						case RSThrowPanic(v): RSThrowPanic(reborrowMutRefArgInExpr(v, name));
						case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(reborrowMutRefArgInStmts(tb, name), en, ct, en == name ? cb : reborrowMutRefArgInStmts(cb, name));
						case RSTryCatchMultiPanic(tb, cs):
							RSTryCatchMultiPanic(reborrowMutRefArgInStmts(tb, name), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: c.errName == name ? c.body : reborrowMutRefArgInStmts(c.body, name)}]);
						case RSRecFn(rn, ps, rt, b): RSRecFn(rn, ps, rt, rn == name ? b : reborrowMutRefArgInStmts(b, name));
						case other: other;
					});
				case other: other;
			});
		}
		return out;
	}

	function reborrowMutRefArgInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var wrapArg = function(a:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (a.kind) {
				case EIdent(id) if (id == name && switch (a.ty) { case TTyExt(RTRef(true, _, _)): true; case _: false; }):
					CoreAst.mkExpr(EExt(RERef(true, a)), a.ty, a.span);
				case _:
					reborrowMutRefArgInExpr(a, name);
			};
		};
		var k = switch (e.kind) {
			case ECall(t, args):
				var rt = switch (t) {
					case TCTMethod(recv, m): TCTMethod(reborrowMutRefArgInExpr(recv, name), m);
					case TCTClosure(cl): TCTClosure(reborrowMutRefArgInExpr(cl, name));
					case other: other;
				};
				ECall(rt, [for (a in args) wrapArg(a)]);
			case EBinary(op, l, r):
				EBinary(op, reborrowMutRefArgInExpr(l, name), reborrowMutRefArgInExpr(r, name));
			case EUnary(op, o):
				EUnary(op, reborrowMutRefArgInExpr(o, name));
			case EField(o, f):
				EField(reborrowMutRefArgInExpr(o, name), f);
			case EIndex(a, idx):
				EIndex(reborrowMutRefArgInExpr(a, name), reborrowMutRefArgInExpr(idx, name));
			case ECast(o, ty, ck):
				ECast(reborrowMutRefArgInExpr(o, name), ty, ck);
			case ECond(c, t, f):
				ECond(reborrowMutRefArgInExpr(c, name), reborrowMutRefArgInExpr(t, name), reborrowMutRefArgInExpr(f, name));
			case EArrayLit(es):
				EArrayLit([for (el in es) reborrowMutRefArgInExpr(el, name)]);
			case ETupleLit(es):
				ETupleLit([for (el in es) reborrowMutRefArgInExpr(el, name)]);
			case ERecordLit(tn, fs):
				ERecordLit(tn, [for (f in fs) {name: f.name, value: reborrowMutRefArgInExpr(f.value, name)}]);
			case EBlockExpr(stmts, tail):
				EBlockExpr(reborrowMutRefArgInStmts(stmts, name), tail != null ? reborrowMutRefArgInExpr(tail, name) : null);
			case ELambda(ps, rt, body):
				var sh = false;
				for (p in ps) if (p.name == name) { sh = true; break; }
				sh ? e.kind : ELambda(ps, rt, switch (body) {
					case TLBExpr(b): TLBExpr(reborrowMutRefArgInExpr(b, name));
					case TLBBlock(ss): TLBBlock(reborrowMutRefArgInStmts(ss, name));
				});
			case EExt(ext):
				EExt(switch (ext) {
					case REPathCall(p, args): REPathCall(p, [for (a in args) wrapArg(a)]);
					case REIfExpr(c, t, f): REIfExpr(reborrowMutRefArgInExpr(c, name), reborrowMutRefArgInExpr(t, name), reborrowMutRefArgInExpr(f, name));
					case REBlockUnit(ss): REBlockUnit(reborrowMutRefArgInStmts(ss, name));
					case REUnsafe(ss): REUnsafe(reborrowMutRefArgInStmts(ss, name));
					case RERef(m, inner): RERef(m, reborrowMutRefArgInExpr(inner, name));
					case REDeref(inner): REDeref(reborrowMutRefArgInExpr(inner, name));
					case REClone(inner): REClone(reborrowMutRefArgInExpr(inner, name));
					case RETryOp(inner): RETryOp(reborrowMutRefArgInExpr(inner, name));
					case REBoxNew(inner): REBoxNew(reborrowMutRefArgInExpr(inner, name));
					case RERcRefCellNew(inner): RERcRefCellNew(reborrowMutRefArgInExpr(inner, name));
					case REVecWithCapacity(inner): REVecWithCapacity(reborrowMutRefArgInExpr(inner, name));
					case REBorrowCall(inner, m): REBorrowCall(reborrowMutRefArgInExpr(inner, name), m);
					case REStaticMutexSet(sn, v): REStaticMutexSet(sn, reborrowMutRefArgInExpr(v, name));
					case REVecMacro(es): REVecMacro([for (el in es) reborrowMutRefArgInExpr(el, name)]);
					case RESliceLit(es): RESliceLit([for (el in es) reborrowMutRefArgInExpr(el, name)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) reborrowMutRefArgInExpr(a, name)]);
					case REStructLit(sn, fs, spread): REStructLit(sn, [for (f in fs) {name: f.name, value: reborrowMutRefArgInExpr(f.value, name)}], spread != null ? reborrowMutRefArgInExpr(spread, name) : null);
					case REMoveClosure(ps, rt, b):
						var sh = false;
						for (p in ps) if (p.name == name) { sh = true; break; }
						sh ? ext : REMoveClosure(ps, rt, reborrowMutRefArgInStmts(b, name));
					case REBorrowClosure(ps, rt, b):
						var sh = false;
						for (p in ps) if (p.name == name) { sh = true; break; }
						sh ? ext : REBorrowClosure(ps, rt, reborrowMutRefArgInStmts(b, name));
					case REMatchArm(subj, arms):
						REMatchArm(reborrowMutRefArgInExpr(subj, name), [
							for (a in arms) {
								var binds:Array<String> = [];
								RustPatternUtil.collectPatternBindings(a.pat, binds);
								var shadowed = binds.indexOf(name) >= 0;
								{
									pat: a.pat,
									guard: (!shadowed && a.guard != null) ? reborrowMutRefArgInExpr(a.guard, name) : a.guard,
									value: shadowed ? a.value : reborrowMutRefArgInExpr(a.value, name)
								};
							}
						]);
					case other: other;
				});
			case other: other;
		};
		return CoreAst.mkExpr(k, e.ty, e.span);
	}
}

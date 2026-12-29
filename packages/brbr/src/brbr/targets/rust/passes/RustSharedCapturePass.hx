package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;
import brbr.targets.rust.ast.RustPrinterStmt;

/**
 * Promotes non-`Rc<RefCell<...>>` local variables that are captured and mutated
 * by escaping `Rc<RefCell<move |...| ...>>` closures (and also referenced outside
 * that closure or by another closure) to `Rc<RefCell<T>>` so closures share the
 * underlying storage directly.
 */
class RustSharedCapturePass {
	public var lastPromotedCount:Int = 0;

	var passState:Null<RustPassState>;

	public function new(?state:RustPassState) {
		this.passState = state;
	}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustSharedCapturePass(state);
		var res = pass.runImpl(prog);
		if (state != null) state.lastSharedCapturePromotedCount = pass.lastPromotedCount;
		return res;
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		lastPromotedCount = 0;
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			outFiles.push(rewriteFile(f));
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

	function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (d in file.decls) {
			decls.push(rewriteDecl(d));
		}
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: decls
		};
	}

	function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DFunc(fn):
				DFunc(rewriteFunc(fn));
			case DClass(c):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) methods.push(rewriteFunc(m));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in c.staticMethods) staticMethods.push(rewriteFunc(sm));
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
					methods: methods,
					statics: c.statics,
					staticMethods: staticMethods,
					span: c.span
				});
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var outHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) outHelpers.push(rewriteFunc(h));
				var outStaticHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sh in staticHelpers) outStaticHelpers.push(rewriteFunc(sh));
				var outCases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					outCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rewriteStmtList(tc.body),
						span: tc.span
					});
				}
				DTestSuite(name, outHelpers, outStaticHelpers, outCases, span);
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner)));
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) outMethods.push(rewriteFunc(m));
				DExt(RDImplBlock(typeName, typeParams, outMethods, consts));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) outMethods.push(rewriteFunc(m));
				DExt(RDTraitImpl(traitName, typeName, typeParams, outMethods));
			case _:
				decl;
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: rewriteStmtList(fn.body),
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function isEligibleType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRcRefCell(_)) | TTyExt(RTRef(_, _, _)) | TTyExt(RTSlice(_, _)): false;
			case TTyNamed(_, n, _): !StringTools.startsWith(n, "dyn Fn");
			case TTyScalar(_) | TTyArray(_, _) | TTyNullable(_) | TTyTuple(_): true;
			case _: false;
		};
	}

	function isCopyType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): false;
			case TTyScalar(_): true;
			case _: false;
		};
	}

	function rewriteStmtList(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		// First recursively transform nested blocks / closures bottom-up.
		var pre:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			pre.push(rewriteNestedStmt(s));
		}

		// Find escaping closures directly in this stmt list (or nested exprs inside it).
		var promoted = new Map<String, TType<RustTyExt>>();
		var i = 0;
		while (i < pre.length) {
			switch (pre[i]) {
				case SLocal(name, ty, _, init, _) if (init != null && isEligibleType(ty)):
					var stats = {closureMutCount: 0, closureUseCount: 0, outerUseAfterFirstClosure: false, seenClosure: false};
					for (j in (i + 1)...pre.length) {
						scanStmtForCapture(pre[j], name, stats);
					}
					if (stats.closureMutCount > 0 && (stats.closureUseCount >= 2 || stats.outerUseAfterFirstClosure)) {
						promoted.set(name, ty);
						lastPromotedCount = lastPromotedCount + 1;
					}
				case _:
			}
			i = i + 1;
		}

		if (!promoted.iterator().hasNext()) {
			return pre;
		}

		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var active = new Map<String, TType<RustTyExt>>();
		i = 0;
		while (i < pre.length) {
			switch (pre[i]) {
				case SLocal(name, ty, mut, init, span) if (init != null && promoted.exists(name) && !active.exists(name)):
					var rInit = rewriteExpr(init, active);
					var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(ty));
					var wrappedInit = CoreAst.mkExpr(EExt(RERcRefCellNew(rInit)), cellTy, span);
					active.set(name, ty);
					out.push(SLocal(name, cellTy, TMLet, wrappedInit, span));
				case s:
					out.push(rewriteStmt(s, active));
			}
			i = i + 1;
		}
		return out;
	}

	function rewriteNestedStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, mut, init, sp):
				SLocal(n, ty, mut, init != null ? rewriteNestedExpr(init) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteNestedExpr(t), op, rewriteNestedExpr(v), sp);
			case SExpr(e, sp):
				SExpr(rewriteNestedExpr(e), sp);
			case SIf(c, tb, eb, sp):
				SIf(rewriteNestedExpr(c), rewriteStmtList(tb), eb != null ? rewriteStmtList(eb) : null, sp);
			case SWhile(c, b, sp):
				SWhile(rewriteNestedExpr(c), rewriteStmtList(b), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(rewriteStmtList(b), rewriteNestedExpr(c), sp);
			case SForIter(it, iter, b, sp):
				SForIter(it, rewriteNestedExpr(iter), rewriteStmtList(b), sp);
			case SForRange(it, st, en, inc, b, sp):
				SForRange(it, rewriteNestedExpr(st), rewriteNestedExpr(en), inc, rewriteStmtList(b), sp);
			case SBlock(b, sp):
				SBlock(rewriteStmtList(b), sp);
			case SSwitch(subj, arms, def, sp):
				var rArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in arms) {
					rArms.push({
						pattern: a.pattern,
						guard: a.guard != null ? rewriteNestedExpr(a.guard) : null,
						body: rewriteStmtList(a.body)
					});
				}
				SSwitch(rewriteNestedExpr(subj), rArms, def != null ? rewriteStmtList(def) : null, sp);
			case STryCatch(tb, en, ct, cb, fb, sp):
				STryCatch(rewriteStmtList(tb), en, ct, rewriteStmtList(cb), fb != null ? rewriteStmtList(fb) : null, sp);
			case SReturn(v, sp):
				SReturn(v != null ? rewriteNestedExpr(v) : null, sp);
			case SThrow(v, sp):
				SThrow(rewriteNestedExpr(v), sp);
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, rewriteNestedExpr(init), rewriteStmtList(eb)));
			case SExt(RSMatchArmBlock(pat, g, b)):
				SExt(RSMatchArmBlock(pat, g != null ? rewriteNestedExpr(g) : null, rewriteStmtList(b)));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(rewriteNestedExpr(t), rewriteNestedExpr(v)));
			case SExt(RSLoop(b)):
				SExt(RSLoop(rewriteStmtList(b)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteNestedExpr(e)));
			case _:
				s;
		};
	}

	function rewriteNestedExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EBlockExpr(stmts, tail):
				CoreAst.mkExpr(EBlockExpr(rewriteStmtList(stmts), tail != null ? rewriteNestedExpr(tail) : null), e.ty, e.span);
			case EExt(RERcRefCellNew(inner)):
				CoreAst.mkExpr(EExt(RERcRefCellNew(rewriteNestedExpr(inner))), e.ty, e.span);
			case EExt(REMoveClosure(ps, rt, b)):
				CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, rewriteStmtList(b))), e.ty, e.span);
			case EExt(REBorrowClosure(ps, rt, b)):
				CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, rewriteStmtList(b))), e.ty, e.span);
			case EExt(REBlockUnit(b)):
				CoreAst.mkExpr(EExt(REBlockUnit(rewriteStmtList(b))), e.ty, e.span);
			case EExt(REUnsafe(b)):
				CoreAst.mkExpr(EExt(REUnsafe(rewriteStmtList(b))), e.ty, e.span);
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, mn): TCTMethod(rewriteNestedExpr(r), mn);
					case TCTClosure(c): TCTClosure(rewriteNestedExpr(c));
					case _: t;
				};
				CoreAst.mkExpr(ECall(nt, args.map(rewriteNestedExpr)), e.ty, e.span);
			case EField(r, f):
				CoreAst.mkExpr(EField(rewriteNestedExpr(r), f), e.ty, e.span);
			case EIndex(r, idx):
				CoreAst.mkExpr(EIndex(rewriteNestedExpr(r), rewriteNestedExpr(idx)), e.ty, e.span);
			case EUnary(op, o):
				CoreAst.mkExpr(EUnary(op, rewriteNestedExpr(o)), e.ty, e.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, rewriteNestedExpr(l), rewriteNestedExpr(r)), e.ty, e.span);
			case ECond(c, t, el):
				CoreAst.mkExpr(ECond(rewriteNestedExpr(c), rewriteNestedExpr(t), rewriteNestedExpr(el)), e.ty, e.span);
			case ECast(i, ty, k):
				CoreAst.mkExpr(ECast(rewriteNestedExpr(i), ty, k), e.ty, e.span);
			case EArrayLit(es):
				CoreAst.mkExpr(EArrayLit(es.map(rewriteNestedExpr)), e.ty, e.span);
			case ETupleLit(es):
				CoreAst.mkExpr(ETupleLit(es.map(rewriteNestedExpr)), e.ty, e.span);
			case ERecordLit(name, fs):
				CoreAst.mkExpr(ERecordLit(name, fs.map(function(f) return {name: f.name, value: rewriteNestedExpr(f.value)})), e.ty, e.span);
			case ELambda(ps, rt, body):
				var nb = switch (body) {
					case TLBExpr(inner): TLBExpr(rewriteNestedExpr(inner));
					case TLBBlock(ss): TLBBlock(rewriteStmtList(ss));
				};
				CoreAst.mkExpr(ELambda(ps, rt, nb), e.ty, e.span);
			case EExt(RERef(m, i)):
				CoreAst.mkExpr(EExt(RERef(m, rewriteNestedExpr(i))), e.ty, e.span);
			case EExt(REDeref(i)):
				CoreAst.mkExpr(EExt(REDeref(rewriteNestedExpr(i))), e.ty, e.span);
			case EExt(REClone(i)):
				CoreAst.mkExpr(EExt(REClone(rewriteNestedExpr(i))), e.ty, e.span);
			case EExt(REBoxNew(i)):
				CoreAst.mkExpr(EExt(REBoxNew(rewriteNestedExpr(i))), e.ty, e.span);
			case EExt(RETryOp(i)):
				CoreAst.mkExpr(EExt(RETryOp(rewriteNestedExpr(i))), e.ty, e.span);
			case EExt(REBorrowCall(i, m)):
				CoreAst.mkExpr(EExt(REBorrowCall(rewriteNestedExpr(i), m)), e.ty, e.span);
			case EExt(REVecWithCapacity(i)):
				CoreAst.mkExpr(EExt(REVecWithCapacity(rewriteNestedExpr(i))), e.ty, e.span);
			case EExt(REVecMacro(es)):
				CoreAst.mkExpr(EExt(REVecMacro(es.map(rewriteNestedExpr))), e.ty, e.span);
			case EExt(RESliceLit(es)):
				CoreAst.mkExpr(EExt(RESliceLit(es.map(rewriteNestedExpr))), e.ty, e.span);
			case EExt(REFormatMacro(fmt, es)):
				CoreAst.mkExpr(EExt(REFormatMacro(fmt, es.map(rewriteNestedExpr))), e.ty, e.span);
			case EExt(REPathCall(p, es)):
				CoreAst.mkExpr(EExt(REPathCall(p, es.map(rewriteNestedExpr))), e.ty, e.span);
			case EExt(REStructLit(sn, fs, sp)):
				CoreAst.mkExpr(EExt(REStructLit(sn, fs.map(function(f) return {name: f.name, value: rewriteNestedExpr(f.value)}), sp != null ? rewriteNestedExpr(sp) : null)), e.ty, e.span);
			case EExt(REIfExpr(c, t, el)):
				CoreAst.mkExpr(EExt(REIfExpr(rewriteNestedExpr(c), rewriteNestedExpr(t), rewriteNestedExpr(el))), e.ty, e.span);
			case EExt(REMatchArm(subj, arms)):
				var nArms = arms.map(function(a) return {
					pat: a.pat,
					guard: a.guard != null ? rewriteNestedExpr(a.guard) : null,
					value: rewriteNestedExpr(a.value)
				});
				CoreAst.mkExpr(EExt(REMatchArm(rewriteNestedExpr(subj), nArms)), e.ty, e.span);
			case EExt(REStructEnumMatch(subj, arms)):
				var nArms:Array<RustStructEnumArm> = arms.map(function(a) return {
					enumName: a.enumName,
					variantName: a.variantName,
					fields: a.fields,
					isWildcard: a.isWildcard,
					value: rewriteNestedExpr(a.value)
				});
				CoreAst.mkExpr(EExt(REStructEnumMatch(rewriteNestedExpr(subj), nArms)), e.ty, e.span);
			case _:
				e;
		};
	}

	function scanStmtForCapture(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String,
		stats:{closureMutCount:Int, closureUseCount:Int, outerUseAfterFirstClosure:Bool, seenClosure:Bool}
	):Void {
		switch (s) {
			case SLocal(_, _, _, init, _):
				if (init != null) scanExprForCapture(init, name, stats);
			case SAssign(t, _, v, _):
				scanExprForCapture(t, name, stats);
				scanExprForCapture(v, name, stats);
			case SExpr(e, _):
				scanExprForCapture(e, name, stats);
			case SIf(c, tb, eb, _):
				scanExprForCapture(c, name, stats);
				for (x in tb) scanStmtForCapture(x, name, stats);
				if (eb != null) for (x in eb) scanStmtForCapture(x, name, stats);
			case SWhile(c, b, _):
				scanExprForCapture(c, name, stats);
				for (x in b) scanStmtForCapture(x, name, stats);
			case SDoWhile(b, c, _):
				for (x in b) scanStmtForCapture(x, name, stats);
				scanExprForCapture(c, name, stats);
			case SForIter(_, iter, b, _):
				scanExprForCapture(iter, name, stats);
				for (x in b) scanStmtForCapture(x, name, stats);
			case SForRange(_, st, en, _, b, _):
				scanExprForCapture(st, name, stats);
				scanExprForCapture(en, name, stats);
				for (x in b) scanStmtForCapture(x, name, stats);
			case SBlock(b, _):
				for (x in b) scanStmtForCapture(x, name, stats);
			case SSwitch(subj, arms, def, _):
				scanExprForCapture(subj, name, stats);
				for (a in arms) {
					if (a.guard != null) scanExprForCapture(a.guard, name, stats);
					for (x in a.body) scanStmtForCapture(x, name, stats);
				}
				if (def != null) for (x in def) scanStmtForCapture(x, name, stats);
			case SReturn(v, _):
				if (v != null) scanExprForCapture(v, name, stats);
			case SThrow(v, _):
				scanExprForCapture(v, name, stats);
			case STryCatch(tb, _, _, cb, fb, _):
				for (x in tb) scanStmtForCapture(x, name, stats);
				for (x in cb) scanStmtForCapture(x, name, stats);
				if (fb != null) for (x in fb) scanStmtForCapture(x, name, stats);
			case SExt(RSLetElse(_, init, eb)):
				scanExprForCapture(init, name, stats);
				for (x in eb) scanStmtForCapture(x, name, stats);
			case SExt(RSMatchArmBlock(_, g, b)):
				if (g != null) scanExprForCapture(g, name, stats);
				for (x in b) scanStmtForCapture(x, name, stats);
			case SExt(RSMutAssign(t, v)):
				scanExprForCapture(t, name, stats);
				scanExprForCapture(v, name, stats);
			case SExt(RSLoop(b)):
				for (x in b) scanStmtForCapture(x, name, stats);
			case SExt(RSExprTail(e)):
				scanExprForCapture(e, name, stats);
			case _:
		}
	}

	function scanExprForCapture(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String,
		stats:{closureMutCount:Int, closureUseCount:Int, outerUseAfterFirstClosure:Bool, seenClosure:Bool}
	):Void {
		switch (e.kind) {
			case EIdent(id) if (id == name):
				if (stats.seenClosure) stats.outerUseAfterFirstClosure = true;
			case EExt(RERcRefCellNew({kind: EExt(REMoveClosure(ps, _, b))})):
				var shadowed = false;
				for (p in ps) if (p.name == name) shadowed = true;
				if (!shadowed) {
					var uses = stmtsMentionIdent(b, name);
					if (uses) {
						stats.seenClosure = true;
						stats.closureUseCount = stats.closureUseCount + 1;
						if (RustPrinterStmt.stmtsMutateIdent(b, name)) {
							stats.closureMutCount = stats.closureMutCount + 1;
						}
					}
				}
			case EExt(REMoveClosure(ps, _, b)) | EExt(REBorrowClosure(ps, _, b)):
				var shadowed = false;
				for (p in ps) if (p.name == name) shadowed = true;
				if (!shadowed) {
					if (stmtsMentionIdent(b, name)) {
						stats.seenClosure = true;
						stats.closureUseCount = stats.closureUseCount + 1;
						if (RustPrinterStmt.stmtsMutateIdent(b, name)) {
							stats.closureMutCount = stats.closureMutCount + 1;
						}
					}
				}
			case EField(r, _): scanExprForCapture(r, name, stats);
			case EIndex(r, idx):
				scanExprForCapture(r, name, stats);
				scanExprForCapture(idx, name, stats);
			case ECall(t, args):
				switch (t) {
					case TCTMethod(r, _): scanExprForCapture(r, name, stats);
					case TCTClosure(c): scanExprForCapture(c, name, stats);
					case _:
				}
				for (a in args) scanExprForCapture(a, name, stats);
			case EUnary(_, o): scanExprForCapture(o, name, stats);
			case EBinary(_, l, r):
				scanExprForCapture(l, name, stats);
				scanExprForCapture(r, name, stats);
			case ECond(c, t, el):
				scanExprForCapture(c, name, stats);
				scanExprForCapture(t, name, stats);
				scanExprForCapture(el, name, stats);
			case ECast(i, _, _): scanExprForCapture(i, name, stats);
			case EArrayLit(es) | ETupleLit(es): for (x in es) scanExprForCapture(x, name, stats);
			case ERecordLit(_, fs): for (f in fs) scanExprForCapture(f.value, name, stats);
			case EBlockExpr(stmts, tail):
				for (x in stmts) scanStmtForCapture(x, name, stats);
				if (tail != null) scanExprForCapture(tail, name, stats);
			case EExt(RERef(_, i)) | EExt(REDeref(i)) | EExt(REClone(i)) | EExt(REBoxNew(i)) | EExt(RETryOp(i)) | EExt(REBorrowCall(i, _)) | EExt(RERcRefCellNew(i)) | EExt(REVecWithCapacity(i)):
				scanExprForCapture(i, name, stats);
			case EExt(REVecMacro(es)) | EExt(RESliceLit(es)) | EExt(REFormatMacro(_, es)) | EExt(REPathCall(_, es)):
				for (x in es) scanExprForCapture(x, name, stats);
			case EExt(REStructLit(_, fs, sp)):
				for (f in fs) scanExprForCapture(f.value, name, stats);
				if (sp != null) scanExprForCapture(sp, name, stats);
			case EExt(REIfExpr(c, t, el)):
				scanExprForCapture(c, name, stats);
				scanExprForCapture(t, name, stats);
				scanExprForCapture(el, name, stats);
			case EExt(REMatchArm(subj, arms)):
				scanExprForCapture(subj, name, stats);
				for (a in arms) {
					if (a.guard != null) scanExprForCapture(a.guard, name, stats);
					scanExprForCapture(a.value, name, stats);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				scanExprForCapture(subj, name, stats);
				for (a in arms) scanExprForCapture(a.value, name, stats);
			case EExt(REBlockUnit(b)) | EExt(REUnsafe(b)):
				for (x in b) scanStmtForCapture(x, name, stats);
			case _:
		}
	}

	function stmtsMentionIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, init, _) if (n == name):
					return init != null && exprMentionsIdent(init, name);
				case _:
					if (stmtMentionsIdent(s, name)) return true;
			}
		}
		return false;
	}

	function stmtMentionsIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprMentionsIdent(init, name);
			case SAssign(t, _, v, _): exprMentionsIdent(t, name) || exprMentionsIdent(v, name);
			case SExpr(e, _): exprMentionsIdent(e, name);
			case SIf(c, tb, eb, _): exprMentionsIdent(c, name) || stmtsMentionIdent(tb, name) || (eb != null && stmtsMentionIdent(eb, name));
			case SWhile(c, b, _): exprMentionsIdent(c, name) || stmtsMentionIdent(b, name);
			case SDoWhile(b, c, _): stmtsMentionIdent(b, name) || exprMentionsIdent(c, name);
			case SForIter(it, iter, b, _): exprMentionsIdent(iter, name) || (it != name && stmtsMentionIdent(b, name));
			case SForRange(it, st, en, _, b, _): exprMentionsIdent(st, name) || exprMentionsIdent(en, name) || (it != name && stmtsMentionIdent(b, name));
			case SBlock(b, _): stmtsMentionIdent(b, name);
			case SSwitch(subj, arms, def, _):
				if (exprMentionsIdent(subj, name)) return true;
				for (a in arms) if ((a.guard != null && exprMentionsIdent(a.guard, name)) || stmtsMentionIdent(a.body, name)) return true;
				def != null && stmtsMentionIdent(def, name);
			case SReturn(v, _): v != null && exprMentionsIdent(v, name);
			case SThrow(v, _): exprMentionsIdent(v, name);
			case STryCatch(tb, en, _, cb, fb, _): stmtsMentionIdent(tb, name) || (en != name && stmtsMentionIdent(cb, name)) || (fb != null && stmtsMentionIdent(fb, name));
			case SExt(RSLetElse(_, init, eb)): exprMentionsIdent(init, name) || stmtsMentionIdent(eb, name);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && exprMentionsIdent(g, name)) || stmtsMentionIdent(b, name);
			case SExt(RSMutAssign(t, v)): exprMentionsIdent(t, name) || exprMentionsIdent(v, name);
			case SExt(RSLoop(b)): stmtsMentionIdent(b, name);
			case SExt(RSExprTail(e)): exprMentionsIdent(e, name);
			case _: false;
		};
	}

	function exprMentionsIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(id): id == name;
			case EField(r, _): exprMentionsIdent(r, name);
			case EIndex(r, i): exprMentionsIdent(r, name) || exprMentionsIdent(i, name);
			case ECall(t, args):
				var th = switch (t) {
					case TCTMethod(r, _): exprMentionsIdent(r, name);
					case TCTClosure(c): exprMentionsIdent(c, name);
					case _: false;
				};
				if (th) return true;
				for (a in args) if (exprMentionsIdent(a, name)) return true;
				false;
			case EUnary(_, o): exprMentionsIdent(o, name);
			case EBinary(_, l, r): exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case ECond(c, t, el): exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(el, name);
			case ECast(i, _, _): exprMentionsIdent(i, name);
			case EArrayLit(es) | ETupleLit(es): for (x in es) if (exprMentionsIdent(x, name)) return true; false;
			case ERecordLit(_, fs): for (f in fs) if (exprMentionsIdent(f.value, name)) return true; false;
			case EBlockExpr(stmts, tail): stmtsMentionIdent(stmts, name) || (tail != null && exprMentionsIdent(tail, name));
			case EExt(RERef(_, i)) | EExt(REDeref(i)) | EExt(REClone(i)) | EExt(REBoxNew(i)) | EExt(RETryOp(i)) | EExt(REBorrowCall(i, _)) | EExt(RERcRefCellNew(i)) | EExt(REVecWithCapacity(i)):
				exprMentionsIdent(i, name);
			case EExt(REVecMacro(es)) | EExt(RESliceLit(es)) | EExt(REFormatMacro(_, es)) | EExt(REPathCall(_, es)):
				for (x in es) if (exprMentionsIdent(x, name)) return true; false;
			case EExt(REStructLit(_, fs, sp)):
				for (f in fs) if (exprMentionsIdent(f.value, name)) return true;
				sp != null && exprMentionsIdent(sp, name);
			case EExt(REIfExpr(c, t, el)): exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(el, name);
			case EExt(REMatchArm(subj, arms)):
				if (exprMentionsIdent(subj, name)) return true;
				for (a in arms) if ((a.guard != null && exprMentionsIdent(a.guard, name)) || exprMentionsIdent(a.value, name)) return true;
				false;
			case EExt(REStructEnumMatch(subj, arms)):
				if (exprMentionsIdent(subj, name)) return true;
				for (a in arms) if (exprMentionsIdent(a.value, name)) return true;
				false;
			case EExt(REMoveClosure(_, _, b)) | EExt(REBorrowClosure(_, _, b)) | EExt(REBlockUnit(b)) | EExt(REUnsafe(b)):
				stmtsMentionIdent(b, name);
			case _: false;
		};
	}

	function cloneMap(m:Map<String, TType<RustTyExt>>):Map<String, TType<RustTyExt>> {
		var out = new Map<String, TType<RustTyExt>>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	function mkBorrow(name:String, innerTy:TType<RustTyExt>, isMut:Bool, span:bir.IrAst.IrSpan):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(innerTy));
		var idExpr = CoreAst.mkExpr(EIdent(name), cellTy, span);
		var mName = isMut ? "borrow_mut" : "borrow";
		return CoreAst.mkExpr(ECall(TCTMethod(idExpr, mName), []), TTyExt(RTRef(isMut, null, innerTy)), span);
	}

	function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		active:Map<String, TType<RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var localActive = cloneMap(active);
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, mut, init, span):
					var isSelfClone = init != null && localActive.exists(name) && switch (init.kind) {
						case EExt(REClone({kind: EIdent(src)})): src == name;
						case _: false;
					};
					if (isSelfClone) {
						var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(localActive.get(name)));
						out.push(SLocal(name, cellTy, mut, init, span));
					} else {
						var isClosureInit = init != null && switch (init.kind) {
							case EExt(REMoveClosure(_, _, _) | REBorrowClosure(_, _, _)): true;
							case EBlockExpr(_, tail) if (tail != null):
								switch (tail.kind) {
									case EExt(REMoveClosure(_, _, _) | REBorrowClosure(_, _, _)): true;
									case _: false;
								}
							case _: false;
						};
						var initActive = if (isClosureInit && localActive.exists(name)) {
							var m = cloneMap(localActive);
							m.remove(name);
							m;
						} else {
							localActive;
						};
						var rInit = init != null ? rewriteExpr(init, initActive) : null;
						localActive.remove(name);
						out.push(SLocal(name, ty, mut, rInit, span));
					}
				case _:
					out.push(rewriteStmt(s, localActive));
			}
		}
		return out;
	}

	function rewriteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, TType<RustTyExt>>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, mut, init, sp):
				SLocal(n, ty, mut, init != null ? rewriteExpr(init, active) : null, sp);
			case SAssign(t, op, v, sp):
				switch (t.kind) {
					case EIdent(name) if (active.exists(name)):
						var innerTy = active.get(name);
						var rv = rewriteExpr(v, active);
						var lhs = CoreAst.mkExpr(EExt(REDeref(mkBorrow(name, innerTy, true, t.span))), innerTy, t.span);
						if (exprMentionsIdent(v, name)) {
							var tmpName = "__cap_tmp_" + name;
							var tmpStmt = SLocal(tmpName, innerTy, TMLet, rv, sp);
							var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), innerTy, sp);
							SBlock([tmpStmt, SAssign(lhs, op, tmpIdent, sp)], sp);
						} else {
							SAssign(lhs, op, rv, sp);
						}
					case EIndex({kind: EIdent(name)}, idx) if (active.exists(name)):
						var innerTy = active.get(name);
						var rIdx = rewriteExpr(idx, active);
						var rv = rewriteExpr(v, active);
						var preStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var lhsIdx = rIdx;
						var vMentionsName = exprMentionsIdent(v, name);
						if (exprMentionsIdent(idx, name) || vMentionsName) {
							var idxTmp = "__cap_tmp_idx_" + name;
							var idxTy = idx.ty != null ? idx.ty : rIdx.ty;
							preStmts.push(SLocal(idxTmp, idxTy, TMLet, rIdx, sp));
							lhsIdx = CoreAst.mkExpr(EIdent(idxTmp), idxTy, sp);
						}
						var rhsVal = rv;
						if (vMentionsName) {
							var valTmp = "__cap_tmp_" + name;
							var valTy = v.ty != null ? v.ty : rv.ty;
							preStmts.push(SLocal(valTmp, valTy, TMLet, rv, sp));
							rhsVal = CoreAst.mkExpr(EIdent(valTmp), valTy, sp);
						}
						var lhs = CoreAst.mkExpr(EIndex(mkBorrow(name, innerTy, true, t.span), lhsIdx), t.ty, t.span);
						var assignStmt = SAssign(lhs, op, rhsVal, sp);
						preStmts.length > 0 ? SBlock(preStmts.concat([assignStmt]), sp) : assignStmt;
					case EField({kind: EIdent(name)}, f) if (active.exists(name)):
						var innerTy = active.get(name);
						var rv = rewriteExpr(v, active);
						var lhs = CoreAst.mkExpr(EField(mkBorrow(name, innerTy, true, t.span), f), t.ty, t.span);
						if (exprMentionsIdent(v, name)) {
							var tmpName = "__cap_tmp_" + name;
							var valTy = v.ty != null ? v.ty : rv.ty;
							var tmpStmt = SLocal(tmpName, valTy, TMLet, rv, sp);
							var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), valTy, sp);
							SBlock([tmpStmt, SAssign(lhs, op, tmpIdent, sp)], sp);
						} else {
							SAssign(lhs, op, rv, sp);
						}
					case _:
						SAssign(rewriteExpr(t, active), op, rewriteExpr(v, active), sp);
				};
			case SExpr(e, sp):
				SExpr(rewriteExpr(e, active), sp);
			case SIf(c, tb, eb, sp):
				SIf(rewriteExpr(c, active), rewriteStmts(tb, active), eb != null ? rewriteStmts(eb, active) : null, sp);
			case SWhile(c, b, sp):
				SWhile(rewriteExpr(c, active), rewriteStmts(b, active), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(rewriteStmts(b, active), rewriteExpr(c, active), sp);
			case SForIter(it, iter, b, sp):
				var sub = cloneMap(active);
				sub.remove(it);
				SForIter(it, rewriteExpr(iter, active), rewriteStmts(b, sub), sp);
			case SForRange(it, st, en, inc, b, sp):
				var sub = cloneMap(active);
				sub.remove(it);
				SForRange(it, rewriteExpr(st, active), rewriteExpr(en, active), inc, rewriteStmts(b, sub), sp);
			case SBlock(b, sp):
				SBlock(rewriteStmts(b, active), sp);
			case SSwitch(subj, arms, def, sp):
				var rSubj = rewriteExpr(subj, active);
				var rArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in arms) {
					var sub = cloneMap(active);
					unshadowPattern(a.pattern, sub);
					rArms.push({
						pattern: a.pattern,
						guard: a.guard != null ? rewriteExpr(a.guard, sub) : null,
						body: rewriteStmts(a.body, sub)
					});
				}
				SSwitch(rSubj, rArms, def != null ? rewriteStmts(def, active) : null, sp);
			case STryCatch(tb, en, ct, cb, fb, sp):
				var sub = cloneMap(active);
				sub.remove(en);
				STryCatch(rewriteStmts(tb, active), en, ct, rewriteStmts(cb, sub), fb != null ? rewriteStmts(fb, active) : null, sp);
			case SReturn(v, sp):
				SReturn(v != null ? rewriteExpr(v, active) : null, sp);
			case SThrow(v, sp):
				SThrow(rewriteExpr(v, active), sp);
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, rewriteExpr(init, active), rewriteStmts(eb, active)));
			case SExt(RSMatchArmBlock(pat, g, b)):
				var sub = cloneMap(active);
				unshadowPattern(pat, sub);
				SExt(RSMatchArmBlock(pat, g != null ? rewriteExpr(g, sub) : null, rewriteStmts(b, sub)));
			case SExt(RSMutAssign(t, v)):
				switch (t.kind) {
					case EIdent(name) if (active.exists(name)):
						var innerTy = active.get(name);
						var rv = rewriteExpr(v, active);
						var lhs = CoreAst.mkExpr(EExt(REDeref(mkBorrow(name, innerTy, true, t.span))), innerTy, t.span);
						if (exprMentionsIdent(v, name)) {
							var tmpName = "__cap_tmp_" + name;
							var tmpStmt = SLocal(tmpName, innerTy, TMLet, rv, t.span);
							var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), innerTy, t.span);
							SBlock([tmpStmt, SExt(RSMutAssign(lhs, tmpIdent))], t.span);
						} else {
							SExt(RSMutAssign(lhs, rv));
						}
					case _:
						SExt(RSMutAssign(rewriteExpr(t, active), rewriteExpr(v, active)));
				};
			case SExt(RSLoop(b)):
				SExt(RSLoop(rewriteStmts(b, active)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, active)));
			case _:
				s;
		};
	}

	function unshadowPattern(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, TType<RustTyExt>>
	):Void {
		switch (pat) {
			case PBind(n, _): active.remove(n);
			case PEnum(_, _, args): for (a in args) unshadowPattern(a, active);
			case PRecord(fs): for (f in fs) unshadowPattern(f.pattern, active);
			case POr(ps): for (p in ps) unshadowPattern(p, active);
			case _:
		}
	}

	function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, TType<RustTyExt>>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIdent(name) if (active.exists(name)):
				var innerTy = active.get(name);
				if (isCopyType(innerTy)) {
					CoreAst.mkExpr(EExt(REDeref(mkBorrow(name, innerTy, false, e.span))), innerTy, e.span);
				} else {
					CoreAst.mkExpr(ECall(TCTMethod(mkBorrow(name, innerTy, false, e.span), "clone"), []), innerTy, e.span);
				}
			case ECall(TCTMethod({kind: EIdent(name)}, m), args) if (active.exists(name)):
				var innerTy = active.get(name);
				var isMut = m != "clone" && m != "len" && m != "is_empty" && m != "get" && m != "contains_key"
					&& (RustMutInferPass.isMutatingMethod(m) || RustMutInferPass.isAnyMutSelfMethodName(m, passState != null ? passState.mutSelfMethods : null));
				var preArgs:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var rArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var lastSelfRefIdx = -1;
				if (isMut) {
					var checkIdx = 0;
					for (a in args) {
						if (exprMentionsIdent(a, name)) {
							lastSelfRefIdx = checkIdx;
						}
						checkIdx = checkIdx + 1;
					}
				}
				var ai = 0;
				for (a in args) {
					var ra = rewriteExpr(a, active);
					if (isMut && ai <= lastSelfRefIdx) {
						var argTmp = "__cap_arg_" + ai;
						var argTy = a.ty != null ? a.ty : ra.ty;
						preArgs.push(SLocal(argTmp, argTy, TMLet, ra, a.span));
						rArgs.push(CoreAst.mkExpr(EIdent(argTmp), argTy, a.span));
					} else {
						rArgs.push(ra);
					}
					ai = ai + 1;
				}
				var callExpr = CoreAst.mkExpr(ECall(TCTMethod(mkBorrow(name, innerTy, isMut, e.span), m), rArgs), e.ty, e.span);
				if (preArgs.length > 0) {
					CoreAst.mkExpr(EBlockExpr(preArgs, callExpr), e.ty, e.span);
				} else {
					callExpr;
				}
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, mn): TCTMethod(rewriteExpr(r, active), mn);
					case TCTClosure(c): TCTClosure(rewriteExpr(c, active));
					case _: t;
				};
				var rArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) rArgs.push(rewriteExpr(a, active));
				CoreAst.mkExpr(ECall(nt, rArgs), e.ty, e.span);
			case EIndex({kind: EIdent(name)}, idx) if (active.exists(name)):
				var innerTy = active.get(name);
				CoreAst.mkExpr(EIndex(mkBorrow(name, innerTy, false, e.span), rewriteExpr(idx, active)), e.ty, e.span);
			case EIndex(r, idx):
				CoreAst.mkExpr(EIndex(rewriteExpr(r, active), rewriteExpr(idx, active)), e.ty, e.span);
			case EField({kind: EIdent(name)}, f) if (active.exists(name)):
				var innerTy = active.get(name);
				CoreAst.mkExpr(EField(mkBorrow(name, innerTy, false, e.span), f), e.ty, e.span);
			case EField(r, f):
				CoreAst.mkExpr(EField(rewriteExpr(r, active), f), e.ty, e.span);
			case EExt(RERef(isMut, {kind: EIdent(name)})) if (active.exists(name)):
				var innerTy = active.get(name);
				CoreAst.mkExpr(EExt(RERef(isMut, CoreAst.mkExpr(EExt(REDeref(mkBorrow(name, innerTy, isMut, e.span))), innerTy, e.span))), e.ty, e.span);
			case EExt(REClone({kind: EIdent(name)})) if (active.exists(name)):
				var innerTy = active.get(name);
				if (isCopyType(innerTy)) {
					CoreAst.mkExpr(EExt(REDeref(mkBorrow(name, innerTy, false, e.span))), innerTy, e.span);
				} else {
					CoreAst.mkExpr(ECall(TCTMethod(mkBorrow(name, innerTy, false, e.span), "clone"), []), innerTy, e.span);
				}
			case EExt(RERef(m, i)):
				CoreAst.mkExpr(EExt(RERef(m, rewriteExpr(i, active))), e.ty, e.span);
			case EExt(REDeref(i)):
				CoreAst.mkExpr(EExt(REDeref(rewriteExpr(i, active))), e.ty, e.span);
			case EExt(REClone(i)):
				CoreAst.mkExpr(EExt(REClone(rewriteExpr(i, active))), e.ty, e.span);
			case EExt(REBoxNew(i)):
				CoreAst.mkExpr(EExt(REBoxNew(rewriteExpr(i, active))), e.ty, e.span);
			case EExt(RETryOp(i)):
				CoreAst.mkExpr(EExt(RETryOp(rewriteExpr(i, active))), e.ty, e.span);
			case EExt(REBorrowCall(i, m)):
				CoreAst.mkExpr(EExt(REBorrowCall(rewriteExpr(i, active), m)), e.ty, e.span);
			case EExt(RERcRefCellNew(i)):
				CoreAst.mkExpr(EExt(RERcRefCellNew(rewriteExpr(i, active))), e.ty, e.span);
			case EExt(REVecWithCapacity(i)):
				CoreAst.mkExpr(EExt(REVecWithCapacity(rewriteExpr(i, active))), e.ty, e.span);
			case EExt(REMoveClosure(ps, rt, b)):
				var sub = cloneMap(active);
				for (p in ps) sub.remove(p.name);
				var declsInBody = new Map<String, Bool>();
				collectDeclaredLocalNames(b, declsInBody);
				for (dn in declsInBody.keys()) sub.remove(dn);
				var rBody = rewriteStmts(b, sub);
				var clStmt = CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, rBody)), e.ty, e.span);
				var preClones:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (vName in sub.keys()) {
					if (stmtsMentionIdent(b, vName)) {
						var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(sub.get(vName)));
						var cloneCall = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(vName), cellTy, e.span))), cellTy, e.span);
						preClones.push(SLocal(vName, cellTy, TMLet, cloneCall, e.span));
					}
				}
				if (preClones.length > 0) {
					CoreAst.mkExpr(EBlockExpr(preClones, clStmt), e.ty, e.span);
				} else {
					clStmt;
				}
			case EExt(REBorrowClosure(ps, rt, b)):
				var sub = cloneMap(active);
				for (p in ps) sub.remove(p.name);
				CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, rewriteStmts(b, sub))), e.ty, e.span);
			case EExt(REVecMacro(es)):
				CoreAst.mkExpr(EExt(REVecMacro(es.map(x -> rewriteExpr(x, active)))), e.ty, e.span);
			case EExt(RESliceLit(es)):
				CoreAst.mkExpr(EExt(RESliceLit(es.map(x -> rewriteExpr(x, active)))), e.ty, e.span);
			case EExt(REFormatMacro(fmt, es)):
				CoreAst.mkExpr(EExt(REFormatMacro(fmt, es.map(x -> rewriteExpr(x, active)))), e.ty, e.span);
			case EExt(REPathCall(segs, es)):
				CoreAst.mkExpr(EExt(REPathCall(segs, es.map(x -> rewriteExpr(x, active)))), e.ty, e.span);
			case EExt(REStructLit(tn, fs, sp)):
				CoreAst.mkExpr(EExt(REStructLit(tn, fs.map(f -> {name: f.name, value: rewriteExpr(f.value, active)}), sp != null ? rewriteExpr(sp, active) : null)), e.ty, e.span);
			case EExt(REIfExpr(c, t, el)):
				CoreAst.mkExpr(EExt(REIfExpr(rewriteExpr(c, active), rewriteExpr(t, active), rewriteExpr(el, active))), e.ty, e.span);
			case EExt(REMatchArm(subj, arms)):
				var rSubj = rewriteExpr(subj, active);
				var rArms = [];
				for (a in arms) {
					var sub = cloneMap(active);
					unshadowPattern(a.pat, sub);
					rArms.push({pat: a.pat, guard: a.guard != null ? rewriteExpr(a.guard, sub) : null, value: rewriteExpr(a.value, sub)});
				}
				CoreAst.mkExpr(EExt(REMatchArm(rSubj, rArms)), e.ty, e.span);
			case EExt(REStructEnumMatch(subj, arms)):
				var rSubj = rewriteExpr(subj, active);
				var rArms:Array<RustStructEnumArm> = [];
				for (a in arms) {
					var sub = cloneMap(active);
					for (f in a.fields) if (f.bind != "_") sub.remove(f.bind);
					rArms.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rewriteExpr(a.value, sub)});
				}
				CoreAst.mkExpr(EExt(REStructEnumMatch(rSubj, rArms)), e.ty, e.span);
			case EExt(REBlockUnit(b)):
				CoreAst.mkExpr(EExt(REBlockUnit(rewriteStmts(b, active))), e.ty, e.span);
			case EExt(REUnsafe(b)):
				CoreAst.mkExpr(EExt(REUnsafe(rewriteStmts(b, active))), e.ty, e.span);
			case EUnary(op, o):
				CoreAst.mkExpr(EUnary(op, rewriteExpr(o, active)), e.ty, e.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, rewriteExpr(l, active), rewriteExpr(r, active)), e.ty, e.span);
			case ECond(c, t, el):
				CoreAst.mkExpr(ECond(rewriteExpr(c, active), rewriteExpr(t, active), rewriteExpr(el, active)), e.ty, e.span);
			case ECast(i, ty, k):
				CoreAst.mkExpr(ECast(rewriteExpr(i, active), ty, k), e.ty, e.span);
			case EArrayLit(es):
				CoreAst.mkExpr(EArrayLit(es.map(x -> rewriteExpr(x, active))), e.ty, e.span);
			case ETupleLit(es):
				CoreAst.mkExpr(ETupleLit(es.map(x -> rewriteExpr(x, active))), e.ty, e.span);
			case ERecordLit(tn, fs):
				CoreAst.mkExpr(ERecordLit(tn, fs.map(f -> {name: f.name, value: rewriteExpr(f.value, active)})), e.ty, e.span);
			case EBlockExpr(stmts, tail):
				var localActive = cloneMap(active);
				var rStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (s in stmts) {
					switch (s) {
						case SLocal(name, ty, mut, init, sp):
							var isSelfClone = init != null && localActive.exists(name) && switch (init.kind) {
								case EExt(REClone({kind: EIdent(src)})): src == name;
								case _: false;
							};
							if (isSelfClone) {
								var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(localActive.get(name)));
								rStmts.push(SLocal(name, cellTy, mut, init, sp));
							} else {
								var rInit = init != null ? rewriteExpr(init, localActive) : null;
								localActive.remove(name);
								rStmts.push(SLocal(name, ty, mut, rInit, sp));
							}
						case _:
							rStmts.push(rewriteStmt(s, localActive));
					}
				}
				CoreAst.mkExpr(EBlockExpr(rStmts, tail != null ? rewriteExpr(tail, localActive) : null), e.ty, e.span);
			case _:
				e;
		};
	}

	function collectDeclaredLocalNames(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, out:Map<String, Bool>):Void {
		for (s in stmts) {
			collectDeclaredLocalNamesStmt(s, out);
		}
	}

	function collectDeclaredLocalNamesStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		switch (s) {
			case SLocal(name, _, _, init, _):
				out.set(name, true);
				if (init != null) collectDeclaredLocalNamesExpr(init, out);
			case SBlock(b, _):
				collectDeclaredLocalNames(b, out);
			case SIf(c, tb, eb, _):
				collectDeclaredLocalNamesExpr(c, out);
				collectDeclaredLocalNames(tb, out);
				if (eb != null) collectDeclaredLocalNames(eb, out);
			case SWhile(c, b, _):
				collectDeclaredLocalNamesExpr(c, out);
				collectDeclaredLocalNames(b, out);
			case SDoWhile(b, c, _):
				collectDeclaredLocalNames(b, out);
				collectDeclaredLocalNamesExpr(c, out);
			case SForIter(v, it, b, _):
				out.set(v, true);
				collectDeclaredLocalNamesExpr(it, out);
				collectDeclaredLocalNames(b, out);
			case SForRange(v, st, en, _, b, _):
				out.set(v, true);
				collectDeclaredLocalNamesExpr(st, out);
				collectDeclaredLocalNamesExpr(en, out);
				collectDeclaredLocalNames(b, out);
			case SSwitch(subj, arms, def, _):
				collectDeclaredLocalNamesExpr(subj, out);
				for (a in arms) collectDeclaredLocalNames(a.body, out);
				if (def != null) collectDeclaredLocalNames(def, out);
			case SExt(RSLoop(b)):
				collectDeclaredLocalNames(b, out);
			case SExpr(e, _) | SReturn(e, _):
				if (e != null) collectDeclaredLocalNamesExpr(e, out);
			case SExt(RSExprTail(e)):
				collectDeclaredLocalNamesExpr(e, out);
			case _:
		}
	}

	function collectDeclaredLocalNamesExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		switch (e.kind) {
			case EBlockExpr(stmts, tail):
				collectDeclaredLocalNames(stmts, out);
				if (tail != null) collectDeclaredLocalNamesExpr(tail, out);
			case EExt(REIfExpr(c, t, f)):
				collectDeclaredLocalNamesExpr(c, out);
				collectDeclaredLocalNamesExpr(t, out);
				if (f != null) collectDeclaredLocalNamesExpr(f, out);
			case EExt(REMatchArm(subj, arms)):
				collectDeclaredLocalNamesExpr(subj, out);
				for (a in arms) collectDeclaredLocalNamesExpr(a.value, out);
			case EExt(REStructEnumMatch(subj, arms)):
				collectDeclaredLocalNamesExpr(subj, out);
				for (a in arms) collectDeclaredLocalNamesExpr(a.value, out);
			case EExt(REMoveClosure(_, _, b)) | EExt(REBorrowClosure(_, _, b)) | EExt(REBlockUnit(b)):
				collectDeclaredLocalNames(b, out);
			case _:
		}
	}
}

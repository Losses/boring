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
		outFiles = liftFnMutCapturedMapParams(outFiles);
		outFiles = shareMutRefParamsWithClosures(outFiles);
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

		// Lift Vec parameters of local closures when mutably captured by inner closures.
		pre = liftLocalClosureMutCapturedVecParams(pre);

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

	static function stmtsMentionIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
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

	static function stmtMentionsIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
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

	static function exprMentionsIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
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
						var mutLhs = rewriteLValueRoot(t, active);
						var rv = rewriteExpr(v, active);
						if (mutLhs != null) {
							var rootName = lvalueRootName(t, active);
							if (rootName != null && exprMentionsIdent(v, rootName)) {
								var tmpName = "__cap_tmp_" + rootName;
								var valTy = v.ty != null ? v.ty : rv.ty;
								var tmpStmt = SLocal(tmpName, valTy, TMLet, rv, sp);
								var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), valTy, sp);
								SBlock([tmpStmt, SAssign(mutLhs, op, tmpIdent, sp)], sp);
							} else {
								SAssign(mutLhs, op, rv, sp);
							}
						} else {
							SAssign(rewriteExpr(t, active), op, rv, sp);
						}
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
						var mutLhs = rewriteLValueRoot(t, active);
						var rv = rewriteExpr(v, active);
						if (mutLhs != null) {
							var rootName = lvalueRootName(t, active);
							if (rootName != null && exprMentionsIdent(v, rootName)) {
								var tmpName = "__cap_tmp_" + rootName;
								var valTy = v.ty != null ? v.ty : rv.ty;
								var tmpStmt = SLocal(tmpName, valTy, TMLet, rv, t.span);
								var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), valTy, t.span);
								SBlock([tmpStmt, SExt(RSMutAssign(mutLhs, tmpIdent))], t.span);
							} else {
								SExt(RSMutAssign(mutLhs, rv));
							}
						} else {
							SExt(RSMutAssign(rewriteExpr(t, active), rv));
						}
				};
			case SExt(RSLoop(b)):
				SExt(RSLoop(rewriteStmts(b, active)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, active)));
			case _:
				s;
		};
	}

	function lvalueRootName(
		t:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, TType<RustTyExt>>
	):Null<String> {
		return switch (t.kind) {
			case EIdent(name) if (active.exists(name)): name;
			case EField(base, _): lvalueRootName(base, active);
			case EIndex(base, _): lvalueRootName(base, active);
			case EExt(REDeref(inner)): lvalueRootName(inner, active);
			case _: null;
		};
	}

	function rewriteLValueRoot(
		t:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, TType<RustTyExt>>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (t.kind) {
			case EIdent(name) if (active.exists(name)):
				var innerTy = active.get(name);
				mkBorrow(name, innerTy, true, t.span);
			case EField(base, f):
				var rBase = rewriteLValueRoot(base, active);
				rBase != null ? CoreAst.mkExpr(EField(rBase, f), t.ty, t.span) : null;
			case EIndex(base, idx):
				var rBase = rewriteLValueRoot(base, active);
				rBase != null ? CoreAst.mkExpr(EIndex(rBase, rewriteExpr(idx, active)), t.ty, t.span) : null;
			case EExt(REDeref(inner)):
				var rInner = rewriteLValueRoot(inner, active);
				rInner != null ? CoreAst.mkExpr(EExt(REDeref(rInner)), t.ty, t.span) : null;
			case _:
				null;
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
					if (vName == "__fn_guard" || StringTools.startsWith(vName, "__arg")) continue;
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

	function lcmUnwrapIndexedCloneExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<{arr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, idx:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> {
		if (e == null) return null;
		var inner = switch (e.kind) {
			case EExt(REClone(x)): x;
			case ECall(TCTMethod(x, "clone"), []): x;
			case _: e;
		};
		return switch (inner.kind) {
			case EIndex(arr, idx):
				switch (arr.kind) {
					case ECall(TCTMethod(r, "borrow"), []):
						{arr: CoreAst.mkExpr(ECall(TCTMethod(r, "borrow_mut"), []), arr.ty, arr.span), idx: idx};
					case EExt(REBorrowCall(r, false)):
						{arr: CoreAst.mkExpr(EExt(REBorrowCall(r, true)), arr.ty, arr.span), idx: idx};
					case EIdent(_):
						{arr: arr, idx: idx};
					case EField(_, _):
						{arr: arr, idx: idx};
					case _: null;
				}
			case _: null;
		};
	}

	function lcmCheckIndexedCloneCalls(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		fnName:String,
		paramIdx:Int
	):{total:Int, allIndexed:Bool} {
		var total = 0;
		var allIndexed = true;
		var scanStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>->Void = null;
		function scanExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (e == null) return;
			switch (e.kind) {
				case EBlockExpr(ss, tail):
					var handledHoisted = false;
					switch (tail != null ? tail.kind : null) {
						case ECall(TCTClosure({kind: EIdent(cn)}), args) if (cn == fnName):
							if (paramIdx < args.length) {
								var direct = lcmIsDirectOrClonedIdent(args[paramIdx]);
								if (direct != null) {
									for (st in ss) {
										switch (st) {
											case SLocal(ln, _, _, init, _) if (ln == direct && init != null):
												var hit = lcmUnwrapIndexedCloneExpr(init);
												if (hit != null) {
													total = total + 1;
													handledHoisted = true;
												}
											case _:
										}
									}
								}
							}
							if (!handledHoisted) {
								total = total + 1;
								if (paramIdx >= args.length || lcmUnwrapIndexedCloneExpr(args[paramIdx]) == null) {
									allIndexed = false;
								}
							}
							for (a in args) scanExpr(a);
							scanStmts(ss);
							return;
						case _:
					}
					scanStmts(ss);
					if (tail != null) scanExpr(tail);
				case ECall(TCTClosure({kind: EIdent(cn)}), args) if (cn == fnName):
					total = total + 1;
					if (paramIdx >= args.length || lcmUnwrapIndexedCloneExpr(args[paramIdx]) == null) {
						allIndexed = false;
					}
					for (a in args) scanExpr(a);
				case ECall(t, args):
					switch (t) {
						case TCTMethod(r, _): scanExpr(r);
						case TCTClosure(c): scanExpr(c);
						case _:
					}
					for (a in args) scanExpr(a);
				case EField(r, _): scanExpr(r);
				case EIndex(r, idx): scanExpr(r); scanExpr(idx);
				case EUnary(_, o): scanExpr(o);
				case EBinary(_, l, r): scanExpr(l); scanExpr(r);
				case ECond(c, t, el): scanExpr(c); scanExpr(t); scanExpr(el);
				case ECast(x, _, _): scanExpr(x);
				case EExt(REClone(x) | RERef(_, x) | REDeref(x) | RERcRefCellNew(x)): scanExpr(x);
				case EExt(REPathCall(_, args)): for (a in args) scanExpr(a);
				case EExt(REBlockUnit(ss) | REUnsafe(ss) | REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss)): scanStmts(ss);
				case EExt(REIfExpr(c, t, f)): scanExpr(c); scanExpr(t); scanExpr(f);
				case EExt(REMatchArm(subj, arms)):
					scanExpr(subj);
					for (a in arms) scanExpr(a.value);
				case EExt(REStructEnumMatch(subj, arms)):
					scanExpr(subj);
					for (a in arms) scanExpr(a.value);
				case EExt(REStructLit(_, fields, _)):
					for (f in fields) scanExpr(f.value);
				case _:
			}
		}
		scanStmts = function(list:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
			for (s in list) {
				switch (s) {
					case SLocal(_, _, _, init, _) if (init != null): scanExpr(init);
					case SAssign(t, _, v, _): scanExpr(t); scanExpr(v);
					case SExpr(e, _): scanExpr(e);
					case SReturn(v, _) if (v != null): scanExpr(v);
					case SIf(c, tb, eb, _):
						scanExpr(c); scanStmts(tb);
						if (eb != null) scanStmts(eb);
					case SWhile(c, b, _): scanExpr(c); scanStmts(b);
					case SDoWhile(b, c, _): scanStmts(b); scanExpr(c);
					case SForIter(_, it, b, _): scanExpr(it); scanStmts(b);
					case SForRange(_, st, en, _, b, _): scanExpr(st); scanExpr(en); scanStmts(b);
					case SSwitch(subj, arms, def, _):
						scanExpr(subj);
						for (a in arms) scanStmts(a.body);
						if (def != null) scanStmts(def);
					case SBlock(ss, _): scanStmts(ss);
					case SExt(RSLetElse(_, init, eb)): scanExpr(init); scanStmts(eb);
					case SExt(RSMatchArmBlock(_, g, b)):
						if (g != null) scanExpr(g);
						scanStmts(b);
					case SExt(RSMutAssign(t, v)): scanExpr(t); scanExpr(v);
					case SExt(RSLoop(b)): scanStmts(b);
					case SExt(RSExprTail(e)): scanExpr(e);
					case _:
				}
			}
		}
		scanStmts(stmts);
		return {total: total, allIndexed: allIndexed};
	}

	function lcmRewriteIndexedCloneCallers(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		fnName:String,
		paramIdx:Int,
		refMutTy:TType<RustTyExt>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		function rwExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			if (e == null) return null;
			return switch (e.kind) {
				case EBlockExpr(ss, tail):
					switch (tail != null ? tail.kind : null) {
						case ECall(TCTClosure({kind: EIdent(cn)}), args) if (cn == fnName && paramIdx < args.length):
							var direct = lcmIsDirectOrClonedIdent(args[paramIdx]);
							if (direct != null) {
								var hitTmp:Null<String> = null;
								var hitArg:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
								for (st in ss) {
									switch (st) {
										case SLocal(ln, _, _, init, sp) if (ln == direct && init != null):
											var hit = lcmUnwrapIndexedCloneExpr(init);
											if (hit != null) {
												hitTmp = ln;
												hitArg = CoreAst.mkExpr(EExt(RERef(true, CoreAst.mkExpr(EIndex(hit.arr, hit.idx), init.ty, sp))), refMutTy, sp);
											}
										case _:
									}
								}
								if (hitTmp != null && hitArg != null) {
									var nSs:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
									for (st in ss) {
										switch (st) {
											case SLocal(ln, _, _, _, _) if (ln == hitTmp):
											case other:
												nSs.push(lcmRewriteIndexedCloneCallers([other], fnName, paramIdx, refMutTy)[0]);
										}
									}
									var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
									var ai = 0;
									while (ai < args.length) {
										na.push(ai == paramIdx ? hitArg : rwExpr(args[ai]));
										ai = ai + 1;
									}
									var nTail = CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent(cn), tail.ty, tail.span)), na), tail.ty, tail.span);
									return CoreAst.mkExpr(EBlockExpr(nSs, nTail), e.ty, e.span);
								}
							}
						case _:
					}
					var rSs = lcmRewriteIndexedCloneCallers(ss, fnName, paramIdx, refMutTy);
					var rTail = tail != null ? rwExpr(tail) : null;
					CoreAst.mkExpr(EBlockExpr(rSs, rTail), e.ty, e.span);
				case ECall(TCTClosure({kind: EIdent(cn)}), args) if (cn == fnName && paramIdx < args.length):
					var hit = lcmUnwrapIndexedCloneExpr(args[paramIdx]);
					if (hit != null) {
						var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var ai = 0;
						while (ai < args.length) {
							if (ai == paramIdx) {
								na.push(CoreAst.mkExpr(EExt(RERef(true, CoreAst.mkExpr(EIndex(hit.arr, hit.idx), args[ai].ty, args[ai].span))), refMutTy, args[ai].span));
							} else {
								na.push(rwExpr(args[ai]));
							}
							ai = ai + 1;
						}
						CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent(cn), e.ty, e.span)), na), e.ty, e.span);
					} else {
						CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent(cn), e.ty, e.span)), [for (a in args) rwExpr(a)]), e.ty, e.span);
					}
				case ECall(t, args):
					var nt = switch (t) {
						case TCTMethod(r, m): TCTMethod(rwExpr(r), m);
						case TCTClosure(c): TCTClosure(rwExpr(c));
						case other: other;
					};
					CoreAst.mkExpr(ECall(nt, [for (a in args) rwExpr(a)]), e.ty, e.span);
				case EExt(REMoveClosure(ps, rt, b)):
					CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy))), e.ty, e.span);
				case EExt(REBorrowClosure(ps, rt, b)):
					CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy))), e.ty, e.span);
				case EExt(REBlockUnit(b)):
					CoreAst.mkExpr(EExt(REBlockUnit(lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy))), e.ty, e.span);
				case EExt(REUnsafe(b)):
					CoreAst.mkExpr(EExt(REUnsafe(lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy))), e.ty, e.span);
				case EExt(REIfExpr(c, t, f)):
					CoreAst.mkExpr(EExt(REIfExpr(rwExpr(c), rwExpr(t), rwExpr(f))), e.ty, e.span);
				case EExt(REMatchArm(subj, arms)):
					CoreAst.mkExpr(EExt(REMatchArm(rwExpr(subj), [for (a in arms) {pat: a.pat, guard: a.guard, value: rwExpr(a.value)}])), e.ty, e.span);
				case EExt(REStructEnumMatch(subj, arms)):
					CoreAst.mkExpr(EExt(REStructEnumMatch(rwExpr(subj), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rwExpr(a.value)}])), e.ty, e.span);
				case EExt(REPathCall(p, args)):
					CoreAst.mkExpr(EExt(REPathCall(p, [for (a in args) rwExpr(a)])), e.ty, e.span);
				case EExt(RERcRefCellNew(x)):
					CoreAst.mkExpr(EExt(RERcRefCellNew(rwExpr(x))), e.ty, e.span);
				case EExt(REClone(x)):
					CoreAst.mkExpr(EExt(REClone(rwExpr(x))), e.ty, e.span);
				case EExt(RERef(im, x)):
					CoreAst.mkExpr(EExt(RERef(im, rwExpr(x))), e.ty, e.span);
				case EExt(REDeref(x)):
					CoreAst.mkExpr(EExt(REDeref(rwExpr(x))), e.ty, e.span);
				case EExt(REStructLit(tn, fields, sp)):
					CoreAst.mkExpr(EExt(REStructLit(tn, [for (f in fields) {name: f.name, value: rwExpr(f.value)}], sp)), e.ty, e.span);
				case EField(r, f): CoreAst.mkExpr(EField(rwExpr(r), f), e.ty, e.span);
				case EIndex(r, idx): CoreAst.mkExpr(EIndex(rwExpr(r), rwExpr(idx)), e.ty, e.span);
				case EUnary(op, o): CoreAst.mkExpr(EUnary(op, rwExpr(o)), e.ty, e.span);
				case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, rwExpr(l), rwExpr(r)), e.ty, e.span);
				case ECond(c, t, el): CoreAst.mkExpr(ECond(rwExpr(c), rwExpr(t), rwExpr(el)), e.ty, e.span);
				case ECast(x, ty, sp): CoreAst.mkExpr(ECast(rwExpr(x), ty, sp), e.ty, e.span);
				case _: e;
			};
		}
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			switch (s) {
				case SLocal(n, ty, m, init, sp):
					out.push(SLocal(n, ty, m, init != null ? rwExpr(init) : null, sp));
				case SAssign(t, op, v, sp):
					out.push(SAssign(rwExpr(t), op, rwExpr(v), sp));
				case SExpr(e, sp):
					out.push(SExpr(rwExpr(e), sp));
				case SIf(c, t, el, sp):
					out.push(SIf(rwExpr(c), lcmRewriteIndexedCloneCallers(t, fnName, paramIdx, refMutTy), el != null ? lcmRewriteIndexedCloneCallers(el, fnName, paramIdx, refMutTy) : null, sp));
				case SWhile(c, b, sp):
					out.push(SWhile(rwExpr(c), lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy), sp));
				case SDoWhile(b, c, sp):
					out.push(SDoWhile(lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy), rwExpr(c), sp));
				case SForIter(n, it, b, sp):
					out.push(SForIter(n, rwExpr(it), lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy), sp));
				case SForRange(n, st, en, inc, b, sp):
					out.push(SForRange(n, rwExpr(st), rwExpr(en), inc, lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy), sp));
				case SSwitch(subj, arms, def, sp):
					out.push(SSwitch(rwExpr(subj), [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? rwExpr(a.guard) : null, body: lcmRewriteIndexedCloneCallers(a.body, fnName, paramIdx, refMutTy)}], def != null ? lcmRewriteIndexedCloneCallers(def, fnName, paramIdx, refMutTy) : null, sp));
				case SReturn(v, sp):
					out.push(SReturn(v != null ? rwExpr(v) : null, sp));
				case SBlock(ss, sp):
					out.push(SBlock(lcmRewriteIndexedCloneCallers(ss, fnName, paramIdx, refMutTy), sp));
				case SExt(ext):
					out.push(SExt(switch (ext) {
						case RSLetElse(p, init, eb): RSLetElse(p, rwExpr(init), lcmRewriteIndexedCloneCallers(eb, fnName, paramIdx, refMutTy));
						case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g != null ? rwExpr(g) : null, lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy));
						case RSMutAssign(t, v): RSMutAssign(rwExpr(t), rwExpr(v));
						case RSLoop(b): RSLoop(lcmRewriteIndexedCloneCallers(b, fnName, paramIdx, refMutTy));
						case RSExprTail(e): RSExprTail(rwExpr(e));
						case RSThrowPanic(v): RSThrowPanic(rwExpr(v));
						case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(lcmRewriteIndexedCloneCallers(tb, fnName, paramIdx, refMutTy), en, ct, lcmRewriteIndexedCloneCallers(cb, fnName, paramIdx, refMutTy));
						case RSTryCatchMultiPanic(tb, cs): RSTryCatchMultiPanic(lcmRewriteIndexedCloneCallers(tb, fnName, paramIdx, refMutTy), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: lcmRewriteIndexedCloneCallers(c.body, fnName, paramIdx, refMutTy)}]);
						case RSRecFn(rn, rp, rr, rb): RSRecFn(rn, rp, rr, lcmRewriteIndexedCloneCallers(rb, fnName, paramIdx, refMutTy));
					}));
				case other:
					out.push(other);
			}
		}
		return out;
	}

	function lcmIsDirectOrClonedIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EExt(REClone({kind: EIdent(n)})): n;
			case _: null;
		};
	}

	function lcmCollectLocalArgsInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		fnName:String,
		paramIdx:Int,
		out:Map<String, Bool>
	):Void {
		function scanExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (e == null) return;
			switch (e.kind) {
				case EBlockExpr(ss, tail):
					switch (tail != null ? tail.kind : null) {
						case ECall(TCTClosure({kind: EIdent(cn)}), args) if (cn == fnName && paramIdx < args.length):
							var direct = lcmIsDirectOrClonedIdent(args[paramIdx]);
							if (direct != null) {
								var mapped = false;
								for (st in ss) {
									switch (st) {
										case SLocal(ln, _, _, init, _) if (ln == direct && init != null):
											var orig = lcmIsDirectOrClonedIdent(init);
											if (orig != null) {
												out.set(orig, true);
												mapped = true;
											}
										case _:
									}
								}
								if (!mapped) out.set(direct, true);
							}
						case _:
					}
					lcmCollectLocalArgsInStmts(ss, fnName, paramIdx, out);
					if (tail != null) scanExpr(tail);
				case ECall(TCTClosure({kind: EIdent(cn)}), args) if (cn == fnName && paramIdx < args.length):
					var v = lcmIsDirectOrClonedIdent(args[paramIdx]);
					if (v != null) out.set(v, true);
					for (a in args) scanExpr(a);
				case ECall(t, args):
					switch (t) {
						case TCTMethod(r, _): scanExpr(r);
						case TCTClosure(c): scanExpr(c);
						case _:
					}
					for (a in args) scanExpr(a);
				case EField(r, _): scanExpr(r);
				case EIndex(r, idx): scanExpr(r); scanExpr(idx);
				case EUnary(_, o): scanExpr(o);
				case EBinary(_, l, r): scanExpr(l); scanExpr(r);
				case ECond(c, t, el): scanExpr(c); scanExpr(t); scanExpr(el);
				case ECast(i, _, _): scanExpr(i);
				case EArrayLit(es) | ETupleLit(es): for (x in es) scanExpr(x);
				case ERecordLit(_, fs): for (f in fs) scanExpr(f.value);
				case ELambda(_, _, bk):
					switch (bk) {
						case TLBExpr(x): scanExpr(x);
						case TLBBlock(ss): lcmCollectLocalArgsInStmts(ss, fnName, paramIdx, out);
					}
				case EExt(ext):
					switch (ext) {
						case RERef(_, x) | REDeref(x) | REClone(x) | REBoxNew(x) | RETryOp(x) | REBorrowCall(x, _) | RERcRefCellNew(x) | REVecWithCapacity(x):
							scanExpr(x);
						case REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es):
							for (x in es) scanExpr(x);
						case REIfExpr(c, t, el): scanExpr(c); scanExpr(t); scanExpr(el);
						case REStructLit(_, fs, sp):
							for (f in fs) scanExpr(f.value);
							if (sp != null) scanExpr(sp);
						case REMatchArm(subj, arms):
							scanExpr(subj);
							for (a in arms) {
								if (a.guard != null) scanExpr(a.guard);
								scanExpr(a.value);
							}
						case REStructEnumMatch(subj, arms):
							scanExpr(subj);
							for (a in arms) scanExpr(a.value);
						case REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss) | REBlockUnit(ss) | REUnsafe(ss):
							lcmCollectLocalArgsInStmts(ss, fnName, paramIdx, out);
						case REStaticMutexSet(_, v): scanExpr(v);
						case REStaticMutexGet(_):
					}
				case _:
			}
		}
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _): if (init != null) scanExpr(init);
				case SAssign(t, _, v, _): scanExpr(t); scanExpr(v);
				case SExpr(e, _): scanExpr(e);
				case SIf(c, t, el, _):
					scanExpr(c);
					lcmCollectLocalArgsInStmts(t, fnName, paramIdx, out);
					if (el != null) lcmCollectLocalArgsInStmts(el, fnName, paramIdx, out);
				case SWhile(c, b, _): scanExpr(c); lcmCollectLocalArgsInStmts(b, fnName, paramIdx, out);
				case SDoWhile(b, c, _): lcmCollectLocalArgsInStmts(b, fnName, paramIdx, out); scanExpr(c);
				case SForIter(_, it, b, _): scanExpr(it); lcmCollectLocalArgsInStmts(b, fnName, paramIdx, out);
				case SForRange(_, st, en, _, b, _): scanExpr(st); scanExpr(en); lcmCollectLocalArgsInStmts(b, fnName, paramIdx, out);
				case SSwitch(subj, arms, def, _):
					scanExpr(subj);
					for (a in arms) {
						if (a.guard != null) scanExpr(a.guard);
						lcmCollectLocalArgsInStmts(a.body, fnName, paramIdx, out);
					}
					if (def != null) lcmCollectLocalArgsInStmts(def, fnName, paramIdx, out);
				case STryCatch(tb, _, _, cb, fb, _):
					lcmCollectLocalArgsInStmts(tb, fnName, paramIdx, out);
					lcmCollectLocalArgsInStmts(cb, fnName, paramIdx, out);
					if (fb != null) lcmCollectLocalArgsInStmts(fb, fnName, paramIdx, out);
				case SReturn(v, _): if (v != null) scanExpr(v);
				case SThrow(v, _): scanExpr(v);
				case SBlock(ss, _): lcmCollectLocalArgsInStmts(ss, fnName, paramIdx, out);
				case SExt(ext):
					switch (ext) {
						case RSLetElse(_, init, eb): scanExpr(init); lcmCollectLocalArgsInStmts(eb, fnName, paramIdx, out);
						case RSMatchArmBlock(_, g, b): if (g != null) scanExpr(g); lcmCollectLocalArgsInStmts(b, fnName, paramIdx, out);
						case RSMutAssign(t, v): scanExpr(t); scanExpr(v);
						case RSLoop(b): lcmCollectLocalArgsInStmts(b, fnName, paramIdx, out);
						case RSExprTail(e): scanExpr(e);
						case RSThrowPanic(v): scanExpr(v);
						case RSTryCatchPanic(tb, _, _, cb):
							lcmCollectLocalArgsInStmts(tb, fnName, paramIdx, out);
							lcmCollectLocalArgsInStmts(cb, fnName, paramIdx, out);
						case RSTryCatchMultiPanic(tb, cs):
							lcmCollectLocalArgsInStmts(tb, fnName, paramIdx, out);
							for (c in cs) lcmCollectLocalArgsInStmts(c.body, fnName, paramIdx, out);
						case RSRecFn(_, _, _, rb): lcmCollectLocalArgsInStmts(rb, fnName, paramIdx, out);
					}
				case _:
			}
		}
	}

	function lcmPromoteAndRewriteCallers(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		fnName:String,
		paramIdx:Int,
		wantNames:Map<String, Bool>,
		outerActive:Map<String, TType<RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var active = cloneMap(outerActive);
		function makeRcCloneExpr(varName:String, innerTy:TType<RustTyExt>, sp:bir.IrAst.IrSpan):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(innerTy));
			return CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent(varName), cellTy, sp), "clone"), []), cellTy, sp);
		}
		function rwExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			if (e == null) return null;
			return switch (e.kind) {
				case EBlockExpr(ss, tail):
					var hoistedHit:Null<{tmpName:String, srcName:String}> = null;
					switch (tail != null ? tail.kind : null) {
						case ECall(TCTClosure({kind: EIdent(cn)}), args) if (cn == fnName && paramIdx < args.length):
							var direct = lcmIsDirectOrClonedIdent(args[paramIdx]);
							if (direct != null) {
								for (st in ss) {
									switch (st) {
										case SLocal(ln, _, _, init, _) if (ln == direct && init != null):
											var orig = lcmIsDirectOrClonedIdent(init);
											if (orig != null && active.exists(orig)) {
												hoistedHit = {tmpName: ln, srcName: orig};
											}
										case _:
									}
								}
							}
						case _:
					}
					if (hoistedHit != null) {
						var innerTy = active.get(hoistedHit.srcName);
						var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(innerTy));
						var nSs:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (st in ss) {
							switch (st) {
								case SLocal(ln, _, _, _, sp) if (ln == hoistedHit.tmpName):
									nSs.push(SLocal(ln, cellTy, TMLet, makeRcCloneExpr(hoistedHit.srcName, innerTy, sp), sp));
								case other:
									nSs.push(lcmPromoteAndRewriteCallers([other], fnName, paramIdx, wantNames, active)[0]);
							}
						}
						CoreAst.mkExpr(EBlockExpr(nSs, tail), e.ty, e.span);
					} else {
						var rSs = lcmPromoteAndRewriteCallers(ss, fnName, paramIdx, wantNames, active);
						var rTail = tail != null ? rwExpr(tail) : null;
						CoreAst.mkExpr(EBlockExpr(rSs, rTail), e.ty, e.span);
					}
				case ECall(TCTClosure({kind: EIdent(cn)}), args) if (cn == fnName && paramIdx < args.length):
					var direct = lcmIsDirectOrClonedIdent(args[paramIdx]);
					if (direct != null && active.exists(direct)) {
						var innerTy = active.get(direct);
						var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var ai = 0;
						while (ai < args.length) {
							na.push(ai == paramIdx ? makeRcCloneExpr(direct, innerTy, args[ai].span) : rwExpr(args[ai]));
							ai = ai + 1;
						}
						CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent(cn), e.ty, e.span)), na), e.ty, e.span);
					} else {
						CoreAst.mkExpr(ECall(TCTClosure(CoreAst.mkExpr(EIdent(cn), e.ty, e.span)), [for (a in args) rwExpr(a)]), e.ty, e.span);
					}
				case EExt(REMoveClosure(ps, rt, b)):
					CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active))), e.ty, e.span);
				case EExt(REBorrowClosure(ps, rt, b)):
					CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active))), e.ty, e.span);
				case EExt(REBlockUnit(b)):
					CoreAst.mkExpr(EExt(REBlockUnit(lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active))), e.ty, e.span);
				case EExt(REUnsafe(b)):
					CoreAst.mkExpr(EExt(REUnsafe(lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active))), e.ty, e.span);
				case ELambda(ps, rt, bk):
					var nb = switch (bk) {
						case TLBExpr(x): TLBExpr(rwExpr(x));
						case TLBBlock(ss): TLBBlock(lcmPromoteAndRewriteCallers(ss, fnName, paramIdx, wantNames, active));
					};
					CoreAst.mkExpr(ELambda(ps, rt, nb), e.ty, e.span);
				case ECall(t, args):
					var nt = switch (t) {
						case TCTMethod(r, mn): TCTMethod(rwExpr(r), mn);
						case TCTClosure(c): TCTClosure(rwExpr(c));
						case _: t;
					};
					CoreAst.mkExpr(ECall(nt, [for (a in args) rwExpr(a)]), e.ty, e.span);
				case EField(r, f): CoreAst.mkExpr(EField(rwExpr(r), f), e.ty, e.span);
				case EIndex(r, idx): CoreAst.mkExpr(EIndex(rwExpr(r), rwExpr(idx)), e.ty, e.span);
				case EUnary(op, o): CoreAst.mkExpr(EUnary(op, rwExpr(o)), e.ty, e.span);
				case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, rwExpr(l), rwExpr(r)), e.ty, e.span);
				case ECond(c, t, el): CoreAst.mkExpr(ECond(rwExpr(c), rwExpr(t), rwExpr(el)), e.ty, e.span);
				case ECast(i, ty, k): CoreAst.mkExpr(ECast(rwExpr(i), ty, k), e.ty, e.span);
				case EArrayLit(es): CoreAst.mkExpr(EArrayLit([for (x in es) rwExpr(x)]), e.ty, e.span);
				case ETupleLit(es): CoreAst.mkExpr(ETupleLit([for (x in es) rwExpr(x)]), e.ty, e.span);
				case ERecordLit(sn, fs): CoreAst.mkExpr(ERecordLit(sn, [for (f in fs) {name: f.name, value: rwExpr(f.value)}]), e.ty, e.span);
				case EExt(ext):
					var ne = switch (ext) {
						case RERef(m, x): RERef(m, rwExpr(x));
						case REDeref(x): REDeref(rwExpr(x));
						case REClone(x): REClone(rwExpr(x));
						case REBoxNew(x): REBoxNew(rwExpr(x));
						case RETryOp(x): RETryOp(rwExpr(x));
						case REBorrowCall(x, m): REBorrowCall(rwExpr(x), m);
						case RERcRefCellNew(x): RERcRefCellNew(rwExpr(x));
						case REVecWithCapacity(x): REVecWithCapacity(rwExpr(x));
						case REVecMacro(es): REVecMacro([for (x in es) rwExpr(x)]);
						case RESliceLit(es): RESliceLit([for (x in es) rwExpr(x)]);
						case REFormatMacro(fmt, es): REFormatMacro(fmt, [for (x in es) rwExpr(x)]);
						case REPathCall(p, es): REPathCall(p, [for (x in es) rwExpr(x)]);
						case REIfExpr(c, t, el): REIfExpr(rwExpr(c), rwExpr(t), rwExpr(el));
						case REStructLit(sn, fs, sp): REStructLit(sn, [for (f in fs) {name: f.name, value: rwExpr(f.value)}], sp != null ? rwExpr(sp) : null);
						case REMatchArm(subj, arms):
							REMatchArm(rwExpr(subj), [for (a in arms) {pat: a.pat, guard: a.guard != null ? rwExpr(a.guard) : null, value: rwExpr(a.value)}]);
						case REStructEnumMatch(subj, arms):
							REStructEnumMatch(rwExpr(subj), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rwExpr(a.value)}]);
						case REStaticMutexSet(n, v): REStaticMutexSet(n, rwExpr(v));
						case other: other;
					};
					CoreAst.mkExpr(EExt(ne), e.ty, e.span);
				case _:
					rewriteExpr(e, active);
			};
		}
		// Rewrite non-call reads of active locals using rewriteExpr.
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, _, init, sp) if (init != null && wantNames.exists(name) && !active.exists(name) && isEligibleType(ty)):
					var rInit = active.iterator().hasNext() ? rewriteExpr(init, active) : init;
					var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(ty));
					var wrapped = CoreAst.mkExpr(EExt(RERcRefCellNew(rInit)), cellTy, sp);
					active.set(name, ty);
					lastPromotedCount = lastPromotedCount + 1;
					out.push(SLocal(name, cellTy, TMLet, wrapped, sp));
				case SLocal(name, ty, mut, init, sp):
					var rInit = init != null ? rwExpr(init) : null;
					if (active.exists(name)) active.remove(name);
					out.push(SLocal(name, ty, mut, rInit, sp));
				case SAssign(t, op, v, sp):
					out.push(SAssign(rwExpr(t), op, rwExpr(v), sp));
				case SExpr(e, sp):
					out.push(SExpr(rwExpr(e), sp));
				case SIf(c, t, el, sp):
					out.push(SIf(rwExpr(c), lcmPromoteAndRewriteCallers(t, fnName, paramIdx, wantNames, active), el != null ? lcmPromoteAndRewriteCallers(el, fnName, paramIdx, wantNames, active) : null, sp));
				case SWhile(c, b, sp):
					out.push(SWhile(rwExpr(c), lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active), sp));
				case SDoWhile(b, c, sp):
					out.push(SDoWhile(lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active), rwExpr(c), sp));
				case SForIter(n, it, b, sp):
					out.push(SForIter(n, rwExpr(it), lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active), sp));
				case SForRange(n, st, en, inc, b, sp):
					out.push(SForRange(n, rwExpr(st), rwExpr(en), inc, lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active), sp));
				case SSwitch(subj, arms, def, sp):
					out.push(SSwitch(rwExpr(subj), [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? rwExpr(a.guard) : null, body: lcmPromoteAndRewriteCallers(a.body, fnName, paramIdx, wantNames, active)}], def != null ? lcmPromoteAndRewriteCallers(def, fnName, paramIdx, wantNames, active) : null, sp));
				case STryCatch(tb, en, ct, cb, fb, sp):
					out.push(STryCatch(lcmPromoteAndRewriteCallers(tb, fnName, paramIdx, wantNames, active), en, ct, lcmPromoteAndRewriteCallers(cb, fnName, paramIdx, wantNames, active), fb != null ? lcmPromoteAndRewriteCallers(fb, fnName, paramIdx, wantNames, active) : null, sp));
				case SReturn(v, sp):
					out.push(SReturn(v != null ? rwExpr(v) : null, sp));
				case SThrow(v, sp):
					out.push(SThrow(rwExpr(v), sp));
				case SBlock(ss, sp):
					out.push(SBlock(lcmPromoteAndRewriteCallers(ss, fnName, paramIdx, wantNames, active), sp));
				case SExt(ext):
					out.push(SExt(switch (ext) {
						case RSLetElse(p, init, eb): RSLetElse(p, rwExpr(init), lcmPromoteAndRewriteCallers(eb, fnName, paramIdx, wantNames, active));
						case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g != null ? rwExpr(g) : null, lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active));
						case RSMutAssign(t, v): RSMutAssign(rwExpr(t), rwExpr(v));
						case RSLoop(b): RSLoop(lcmPromoteAndRewriteCallers(b, fnName, paramIdx, wantNames, active));
						case RSExprTail(e): RSExprTail(rwExpr(e));
						case RSThrowPanic(v): RSThrowPanic(rwExpr(v));
						case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(lcmPromoteAndRewriteCallers(tb, fnName, paramIdx, wantNames, active), en, ct, lcmPromoteAndRewriteCallers(cb, fnName, paramIdx, wantNames, active));
						case RSTryCatchMultiPanic(tb, cs): RSTryCatchMultiPanic(lcmPromoteAndRewriteCallers(tb, fnName, paramIdx, wantNames, active), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: lcmPromoteAndRewriteCallers(c.body, fnName, paramIdx, wantNames, active)}]);
						case RSRecFn(rn, rp, rr, rb): RSRecFn(rn, rp, rr, lcmPromoteAndRewriteCallers(rb, fnName, paramIdx, wantNames, active));
					}));
				case other:
					out.push(other);
			}
		}
		return out;
	}

	function liftLocalClosureMutCapturedVecParams(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var cur = stmts;
		var i = 0;
		while (i < cur.length) {
			switch (cur[i]) {
				case SLocal(fnName, fnTy, fnMut, fnInit, fnSpan) if (fnInit != null):
					var isBorrow = false;
					var ps:Null<Array<TParam<RustTyExt>>> = null;
					var rt:Null<TType<RustTyExt>> = null;
					var body:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
					switch (fnInit.kind) {
						case EExt(REBorrowClosure(cps, crt, cb)):
							isBorrow = true; ps = cps; rt = crt; body = cb;
						case EExt(REMoveClosure(cps, crt, cb)):
							isBorrow = false; ps = cps; rt = crt; body = cb;
						case _:
					}
					if (ps != null && body != null) {
						var pi = 0;
						while (pi < ps.length) {
							var p = ps[pi];
							var isVec = switch (p.ty) {
								case TTyArray(_, _): true;
								case _: false;
							};
							if (isVec) {
								var stats = {closureMutCount: 0, closureUseCount: 0, outerUseAfterFirstClosure: false, seenClosure: false};
								for (bs in body) scanStmtForCapture(bs, p.name, stats);
								if (stats.closureMutCount > 0) {
									var after = cur.slice(i + 1);
									var wantNames = new Map<String, Bool>();
									lcmCollectLocalArgsInStmts(after, fnName, pi, wantNames);
									if (wantNames.iterator().hasNext()) {
										var innerTy = p.ty;
										var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(innerTy));
										var active = new Map<String, TType<RustTyExt>>();
										active.set(p.name, innerTy);
										var rwBody = [for (bs in body) rewriteStmt(bs, active)];
										var newPs = ps.copy();
										newPs[pi] = {
											name: p.name,
											label: p.label,
											ty: cellTy,
											isMutable: false,
											isInout: p.isInout,
											isOptional: p.isOptional,
											defaultExpr: p.defaultExpr,
											span: p.span
										};
										ps = newPs;
										body = rwBody;
										var newClosure = isBorrow
											? CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, body)), fnInit.ty, fnInit.span)
											: CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, body)), fnInit.ty, fnInit.span);
										var rwAfter = lcmPromoteAndRewriteCallers(after, fnName, pi, wantNames, new Map());
										cur = cur.slice(0, i).concat([SLocal(fnName, fnTy, fnMut, newClosure, fnSpan)]).concat(rwAfter);
										lastPromotedCount = lastPromotedCount + 1;
									} else {
										var idxInfo = lcmCheckIndexedCloneCalls(after, fnName, pi);
										if (idxInfo.total > 0 && idxInfo.allIndexed) {
											var innerTy = p.ty;
											var refMutTy:TType<RustTyExt> = TTyExt(RTRef(true, null, innerTy));
											var newPs = ps.copy();
											newPs[pi] = {
												name: p.name,
												label: p.label,
												ty: refMutTy,
												isMutable: false,
												isInout: p.isInout,
												isOptional: p.isOptional,
												defaultExpr: p.defaultExpr,
												span: p.span
											};
											ps = newPs;
											var newClosure = isBorrow
												? CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, body)), fnInit.ty, fnInit.span)
												: CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, body)), fnInit.ty, fnInit.span);
											var rwAfter = lcmRewriteIndexedCloneCallers(after, fnName, pi, refMutTy);
											cur = cur.slice(0, i).concat([SLocal(fnName, fnTy, fnMut, newClosure, fnSpan)]).concat(rwAfter);
											lastPromotedCount = lastPromotedCount + 1;
										}
									}
								}
							}
							pi = pi + 1;
						}
					}
				case _:
			}
			i = i + 1;
		}
		return cur;
	}

	static function isMapType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNamed(_, n, _) if (
				n == "HashMap" || n == "BoringOrderedMap" || n == "BTreeMap" || n == "Map" || n == "IntMap" || n == "StringMap"
				|| StringTools.endsWith(n, "::HashMap") || StringTools.endsWith(n, "::BoringOrderedMap") || StringTools.endsWith(n, "::BTreeMap")
			): true;
			case _: false;
		};
	}

	function lfmCallMatches(
		target:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>,
		ownerName:Null<String>,
		fnName:String
	):Bool {
		return switch (target) {
			case TCTStaticMethod(cls, m): m == fnName && (ownerName == null || cls == ownerName || StringTools.endsWith(cls, "::" + ownerName));
			case TCTFreeFunc(full, _):
				if (ownerName != null) {
					full == ownerName + "::" + fnName || StringTools.endsWith(full, "::" + ownerName + "::" + fnName);
				} else {
					full == fnName || StringTools.endsWith(full, "::" + fnName);
				}
			case _: false;
		};
	}

	function lfmPathCallMatches(
		segs:Array<String>,
		ownerName:Null<String>,
		fnName:String
	):Bool {
		if (segs.length == 0 || segs[segs.length - 1] != fnName) return false;
		if (ownerName == null) return segs.length == 1;
		return segs.length >= 2 && segs[segs.length - 2] == ownerName;
	}

	function lfmCollectLocalArgsInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		ownerName:Null<String>,
		fnName:String,
		paramIdx:Int,
		out:Map<String, Bool>
	):Void {
		function chkExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			switch (e.kind) {
				case ECall(target, args) if (lfmCallMatches(target, ownerName, fnName) && paramIdx < args.length):
					var d = lcmIsDirectOrClonedIdent(args[paramIdx]);
					if (d != null) out.set(d, true);
					for (a in args) chkExpr(a);
				case EExt(REPathCall(segs, args)) if (lfmPathCallMatches(segs, ownerName, fnName) && paramIdx < args.length):
					var d = lcmIsDirectOrClonedIdent(args[paramIdx]);
					if (d != null) out.set(d, true);
					for (a in args) chkExpr(a);
				case ECall(target, args):
					switch (target) {
						case TCTMethod(r, _): chkExpr(r);
						case TCTClosure(c): chkExpr(c);
						case _:
					}
					for (a in args) chkExpr(a);
				case EField(r, _): chkExpr(r);
				case EIndex(r, idx): chkExpr(r); chkExpr(idx);
				case EUnary(_, o) | ECast(o, _, _): chkExpr(o);
				case EBinary(_, l, r): chkExpr(l); chkExpr(r);
				case ECond(c, t, el): chkExpr(c); chkExpr(t); chkExpr(el);
				case EArrayLit(es) | ETupleLit(es): for (x in es) chkExpr(x);
				case ERecordLit(_, fs): for (f in fs) chkExpr(f.value);
				case EBlockExpr(ss, tail):
					lfmCollectLocalArgsInStmts(ss, ownerName, fnName, paramIdx, out);
					if (tail != null) chkExpr(tail);
				case ELambda(_, _, bk):
					switch (bk) {
						case TLBExpr(x): chkExpr(x);
						case TLBBlock(ss): lfmCollectLocalArgsInStmts(ss, ownerName, fnName, paramIdx, out);
					}
				case EExt(ext):
					switch (ext) {
						case RERef(_, x) | REDeref(x) | REClone(x) | REBoxNew(x) | RETryOp(x) | REBorrowCall(x, _) | RERcRefCellNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
							chkExpr(x);
						case REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es):
							for (x in es) chkExpr(x);
						case REIfExpr(c, t, el): chkExpr(c); chkExpr(t); chkExpr(el);
						case REStructLit(_, fs, sp):
							for (f in fs) chkExpr(f.value);
							if (sp != null) chkExpr(sp);
						case REMatchArm(subj, arms):
							chkExpr(subj);
							for (a in arms) { if (a.guard != null) chkExpr(a.guard); chkExpr(a.value); }
						case REStructEnumMatch(subj, arms):
							chkExpr(subj);
							for (a in arms) chkExpr(a.value);
						case REMoveClosure(_, _, b) | REBorrowClosure(_, _, b) | REBlockUnit(b) | REUnsafe(b):
							lfmCollectLocalArgsInStmts(b, ownerName, fnName, paramIdx, out);
						case _:
					}
				case _:
			}
		}
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _) if (init != null): chkExpr(init);
				case SAssign(t, _, v, _): chkExpr(t); chkExpr(v);
				case SExpr(e, _) | SThrow(e, _): chkExpr(e);
				case SIf(c, t, el, _):
					chkExpr(c);
					lfmCollectLocalArgsInStmts(t, ownerName, fnName, paramIdx, out);
					if (el != null) lfmCollectLocalArgsInStmts(el, ownerName, fnName, paramIdx, out);
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					chkExpr(c);
					lfmCollectLocalArgsInStmts(b, ownerName, fnName, paramIdx, out);
				case SForIter(_, it, b, _):
					chkExpr(it);
					lfmCollectLocalArgsInStmts(b, ownerName, fnName, paramIdx, out);
				case SForRange(_, st, en, _, b, _):
					chkExpr(st); chkExpr(en);
					lfmCollectLocalArgsInStmts(b, ownerName, fnName, paramIdx, out);
				case SSwitch(subj, arms, def, _):
					chkExpr(subj);
					for (a in arms) {
						if (a.guard != null) chkExpr(a.guard);
						lfmCollectLocalArgsInStmts(a.body, ownerName, fnName, paramIdx, out);
					}
					if (def != null) lfmCollectLocalArgsInStmts(def, ownerName, fnName, paramIdx, out);
				case STryCatch(tb, _, _, cb, fb, _):
					lfmCollectLocalArgsInStmts(tb, ownerName, fnName, paramIdx, out);
					lfmCollectLocalArgsInStmts(cb, ownerName, fnName, paramIdx, out);
					if (fb != null) lfmCollectLocalArgsInStmts(fb, ownerName, fnName, paramIdx, out);
				case SReturn(v, _) if (v != null): chkExpr(v);
				case SBlock(ss, _): lfmCollectLocalArgsInStmts(ss, ownerName, fnName, paramIdx, out);
				case SExt(ext):
					switch (ext) {
						case RSLetElse(_, init, eb):
							chkExpr(init);
							lfmCollectLocalArgsInStmts(eb, ownerName, fnName, paramIdx, out);
						case RSMatchArmBlock(_, g, b):
							if (g != null) chkExpr(g);
							lfmCollectLocalArgsInStmts(b, ownerName, fnName, paramIdx, out);
						case RSMutAssign(t, v): chkExpr(t); chkExpr(v);
						case RSLoop(b): lfmCollectLocalArgsInStmts(b, ownerName, fnName, paramIdx, out);
						case RSExprTail(e) | RSThrowPanic(e): chkExpr(e);
						case RSTryCatchPanic(tb, _, _, cb):
							lfmCollectLocalArgsInStmts(tb, ownerName, fnName, paramIdx, out);
							lfmCollectLocalArgsInStmts(cb, ownerName, fnName, paramIdx, out);
						case RSTryCatchMultiPanic(tb, cs):
							lfmCollectLocalArgsInStmts(tb, ownerName, fnName, paramIdx, out);
							for (c in cs) lfmCollectLocalArgsInStmts(c.body, ownerName, fnName, paramIdx, out);
						case RSRecFn(_, _, _, rb):
							lfmCollectLocalArgsInStmts(rb, ownerName, fnName, paramIdx, out);
					}
				case _:
			}
		}
	}

	function lfmRewriteCallersInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		ownerName:Null<String>,
		fnName:String,
		paramIdx:Int,
		wantNames:Map<String, Bool>,
		outerActive:Map<String, TType<RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var active = cloneMap(outerActive);
		function makeRcCloneExpr(varName:String, innerTy:TType<RustTyExt>, sp:bir.IrAst.IrSpan):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(innerTy));
			return CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent(varName), cellTy, sp), "clone"), []), cellTy, sp);
		}
		function rwExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (e.kind) {
				case ECall(target, args) if (lfmCallMatches(target, ownerName, fnName) && paramIdx < args.length):
					var direct = lcmIsDirectOrClonedIdent(args[paramIdx]);
					if (direct != null && active.exists(direct)) {
						var innerTy = active.get(direct);
						var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var ai = 0;
						while (ai < args.length) {
							na.push(ai == paramIdx ? makeRcCloneExpr(direct, innerTy, args[ai].span) : rwExpr(args[ai]));
							ai = ai + 1;
						}
						CoreAst.mkExpr(ECall(target, na), e.ty, e.span);
					} else {
						CoreAst.mkExpr(ECall(target, [for (a in args) rwExpr(a)]), e.ty, e.span);
					}
				case EExt(REPathCall(segs, args)) if (lfmPathCallMatches(segs, ownerName, fnName) && paramIdx < args.length):
					var direct = lcmIsDirectOrClonedIdent(args[paramIdx]);
					if (direct != null && active.exists(direct)) {
						var innerTy = active.get(direct);
						var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var ai = 0;
						while (ai < args.length) {
							na.push(ai == paramIdx ? makeRcCloneExpr(direct, innerTy, args[ai].span) : rwExpr(args[ai]));
							ai = ai + 1;
						}
						CoreAst.mkExpr(EExt(REPathCall(segs, na)), e.ty, e.span);
					} else {
						CoreAst.mkExpr(EExt(REPathCall(segs, [for (a in args) rwExpr(a)])), e.ty, e.span);
					}
				case EBlockExpr(ss, tail):
					CoreAst.mkExpr(EBlockExpr(lfmRewriteCallersInStmts(ss, ownerName, fnName, paramIdx, wantNames, active), tail != null ? rwExpr(tail) : null), e.ty, e.span);
				case EExt(REMoveClosure(ps, rt, b)):
					CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active))), e.ty, e.span);
				case EExt(REBorrowClosure(ps, rt, b)):
					CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active))), e.ty, e.span);
				case EExt(REBlockUnit(b)):
					CoreAst.mkExpr(EExt(REBlockUnit(lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active))), e.ty, e.span);
				case EExt(REUnsafe(b)):
					CoreAst.mkExpr(EExt(REUnsafe(lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active))), e.ty, e.span);
				case ELambda(ps, rt, bk):
					var nb = switch (bk) {
						case TLBExpr(x): TLBExpr(rwExpr(x));
						case TLBBlock(ss): TLBBlock(lfmRewriteCallersInStmts(ss, ownerName, fnName, paramIdx, wantNames, active));
					};
					CoreAst.mkExpr(ELambda(ps, rt, nb), e.ty, e.span);
				case ECall(t, args):
					var nt = switch (t) {
						case TCTMethod(r, mn): TCTMethod(rwExpr(r), mn);
						case TCTClosure(c): TCTClosure(rwExpr(c));
						case _: t;
					};
					CoreAst.mkExpr(ECall(nt, [for (a in args) rwExpr(a)]), e.ty, e.span);
				case EField(r, f): CoreAst.mkExpr(EField(rwExpr(r), f), e.ty, e.span);
				case EIndex(r, idx): CoreAst.mkExpr(EIndex(rwExpr(r), rwExpr(idx)), e.ty, e.span);
				case EUnary(op, o): CoreAst.mkExpr(EUnary(op, rwExpr(o)), e.ty, e.span);
				case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, rwExpr(l), rwExpr(r)), e.ty, e.span);
				case ECond(c, t, el): CoreAst.mkExpr(ECond(rwExpr(c), rwExpr(t), rwExpr(el)), e.ty, e.span);
				case ECast(i, ty, k): CoreAst.mkExpr(ECast(rwExpr(i), ty, k), e.ty, e.span);
				case EArrayLit(es): CoreAst.mkExpr(EArrayLit([for (x in es) rwExpr(x)]), e.ty, e.span);
				case ETupleLit(es): CoreAst.mkExpr(ETupleLit([for (x in es) rwExpr(x)]), e.ty, e.span);
				case ERecordLit(sn, fs): CoreAst.mkExpr(ERecordLit(sn, [for (f in fs) {name: f.name, value: rwExpr(f.value)}]), e.ty, e.span);
				case EExt(ext):
					var ne = switch (ext) {
						case RERef(m, x): RERef(m, rwExpr(x));
						case REDeref(x): REDeref(rwExpr(x));
						case REClone(x): REClone(rwExpr(x));
						case REBoxNew(x): REBoxNew(rwExpr(x));
						case RETryOp(x): RETryOp(rwExpr(x));
						case REBorrowCall(x, m): REBorrowCall(rwExpr(x), m);
						case RERcRefCellNew(x): RERcRefCellNew(rwExpr(x));
						case REVecWithCapacity(x): REVecWithCapacity(rwExpr(x));
						case REVecMacro(es): REVecMacro([for (x in es) rwExpr(x)]);
						case RESliceLit(es): RESliceLit([for (x in es) rwExpr(x)]);
						case REFormatMacro(fmt, es): REFormatMacro(fmt, [for (x in es) rwExpr(x)]);
						case REPathCall(p, es): REPathCall(p, [for (x in es) rwExpr(x)]);
						case REIfExpr(c, t, el): REIfExpr(rwExpr(c), rwExpr(t), rwExpr(el));
						case REStructLit(sn, fs, sp): REStructLit(sn, [for (f in fs) {name: f.name, value: rwExpr(f.value)}], sp != null ? rwExpr(sp) : null);
						case REMatchArm(subj, arms):
							REMatchArm(rwExpr(subj), [for (a in arms) {pat: a.pat, guard: a.guard != null ? rwExpr(a.guard) : null, value: rwExpr(a.value)}]);
						case REStructEnumMatch(subj, arms):
							REStructEnumMatch(rwExpr(subj), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rwExpr(a.value)}]);
						case REStaticMutexSet(n, v): REStaticMutexSet(n, rwExpr(v));
						case other: other;
					};
					CoreAst.mkExpr(EExt(ne), e.ty, e.span);
				case _:
					rewriteExpr(e, active);
			};
		}
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, _, init, sp) if (init != null && wantNames.exists(name) && !active.exists(name) && isMapType(ty)):
					var rInit = active.iterator().hasNext() ? rewriteExpr(init, active) : init;
					var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(ty));
					var wrapped = CoreAst.mkExpr(EExt(RERcRefCellNew(rInit)), cellTy, sp);
					active.set(name, ty);
					lastPromotedCount = lastPromotedCount + 1;
					out.push(SLocal(name, cellTy, TMLet, wrapped, sp));
				case SLocal(name, ty, mut, init, sp):
					var rInit = init != null ? rwExpr(init) : null;
					if (active.exists(name)) active.remove(name);
					out.push(SLocal(name, ty, mut, rInit, sp));
				case SAssign(t, op, v, sp):
					out.push(SAssign(rwExpr(t), op, rwExpr(v), sp));
				case SExpr(e, sp):
					out.push(SExpr(rwExpr(e), sp));
				case SIf(c, t, el, sp):
					out.push(SIf(rwExpr(c), lfmRewriteCallersInStmts(t, ownerName, fnName, paramIdx, wantNames, active), el != null ? lfmRewriteCallersInStmts(el, ownerName, fnName, paramIdx, wantNames, active) : null, sp));
				case SWhile(c, b, sp):
					out.push(SWhile(rwExpr(c), lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active), sp));
				case SDoWhile(b, c, sp):
					out.push(SDoWhile(lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active), rwExpr(c), sp));
				case SForIter(n, it, b, sp):
					out.push(SForIter(n, rwExpr(it), lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active), sp));
				case SForRange(n, st, en, inc, b, sp):
					out.push(SForRange(n, rwExpr(st), rwExpr(en), inc, lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active), sp));
				case SSwitch(subj, arms, def, sp):
					out.push(SSwitch(rwExpr(subj), [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? rwExpr(a.guard) : null, body: lfmRewriteCallersInStmts(a.body, ownerName, fnName, paramIdx, wantNames, active)}], def != null ? lfmRewriteCallersInStmts(def, ownerName, fnName, paramIdx, wantNames, active) : null, sp));
				case STryCatch(tb, en, ct, cb, fb, sp):
					out.push(STryCatch(lfmRewriteCallersInStmts(tb, ownerName, fnName, paramIdx, wantNames, active), en, ct, lfmRewriteCallersInStmts(cb, ownerName, fnName, paramIdx, wantNames, active), fb != null ? lfmRewriteCallersInStmts(fb, ownerName, fnName, paramIdx, wantNames, active) : null, sp));
				case SReturn(v, sp):
					out.push(SReturn(v != null ? rwExpr(v) : null, sp));
				case SThrow(v, sp):
					out.push(SThrow(rwExpr(v), sp));
				case SBlock(ss, sp):
					out.push(SBlock(lfmRewriteCallersInStmts(ss, ownerName, fnName, paramIdx, wantNames, active), sp));
				case SExt(ext):
					out.push(SExt(switch (ext) {
						case RSLetElse(p, init, eb): RSLetElse(p, rwExpr(init), lfmRewriteCallersInStmts(eb, ownerName, fnName, paramIdx, wantNames, active));
						case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g != null ? rwExpr(g) : null, lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active));
						case RSMutAssign(t, v): RSMutAssign(rwExpr(t), rwExpr(v));
						case RSLoop(b): RSLoop(lfmRewriteCallersInStmts(b, ownerName, fnName, paramIdx, wantNames, active));
						case RSExprTail(e): RSExprTail(rwExpr(e));
						case RSThrowPanic(v): RSThrowPanic(rwExpr(v));
						case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(lfmRewriteCallersInStmts(tb, ownerName, fnName, paramIdx, wantNames, active), en, ct, lfmRewriteCallersInStmts(cb, ownerName, fnName, paramIdx, wantNames, active));
						case RSTryCatchMultiPanic(tb, cs): RSTryCatchMultiPanic(lfmRewriteCallersInStmts(tb, ownerName, fnName, paramIdx, wantNames, active), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: lfmRewriteCallersInStmts(c.body, ownerName, fnName, paramIdx, wantNames, active)}]);
						case RSRecFn(rn, rp, rr, rb): RSRecFn(rn, rp, rr, lfmRewriteCallersInStmts(rb, ownerName, fnName, paramIdx, wantNames, active));
					}));
				case other:
					out.push(other);
			}
		}
		return out;
	}

	function liftFnMutCapturedMapParams(
		files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		var targets:Array<{ownerName:Null<String>, fnName:String, paramIdx:Int, innerTy:TType<RustTyExt>}> = [];
		function scanFn(ownerName:Null<String>, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (fn.body == null || fn.isOverride) return;
			var pi = 0;
			while (pi < fn.params.length) {
				var p = fn.params[pi];
				if (isMapType(p.ty)) {
					var stats = {closureMutCount: 0, closureUseCount: 0, outerUseAfterFirstClosure: false, seenClosure: false};
					for (bs in fn.body) scanStmtForCapture(bs, p.name, stats);
					if (stats.closureMutCount > 0) {
						targets.push({ownerName: ownerName, fnName: fn.name, paramIdx: pi, innerTy: p.ty});
					}
				}
				pi = pi + 1;
			}
		}
		function scanDecl(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
			switch (d) {
				case DFunc(fn): scanFn(null, fn);
				case DClass(c):
					for (m in c.methods) scanFn(c.name, m);
					for (sm in c.staticMethods) scanFn(c.name, sm);
				case DExt(RDAttr(_, inner)): scanDecl(inner);
				case DExt(RDImplBlock(tn, _, methods, _)):
					for (m in methods) scanFn(tn, m);
				case _:
			}
		}
		for (f in files) for (d in f.decls) scanDecl(d);
		if (targets.length == 0) return files;

		var cur = files;
		for (t in targets) {
			function rwTargetFn(ownerName:Null<String>, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
				if (fn.body == null) return fn;
				var body = fn.body;
				var ps = fn.params;
				if (ownerName == t.ownerName && fn.name == t.fnName && t.paramIdx < ps.length) {
					var p = ps[t.paramIdx];
					var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(t.innerTy));
					var active = new Map<String, TType<RustTyExt>>();
					active.set(p.name, t.innerTy);
					body = [for (bs in body) rewriteStmt(bs, active)];
					var newPs = ps.copy();
					newPs[t.paramIdx] = {
						name: p.name,
						label: p.label,
						ty: cellTy,
						isMutable: false,
						isInout: p.isInout,
						isOptional: p.isOptional,
						defaultExpr: p.defaultExpr,
						span: p.span
					};
					ps = newPs;
					lastPromotedCount = lastPromotedCount + 1;
				}
				var wantNames = new Map<String, Bool>();
				lfmCollectLocalArgsInStmts(body, t.ownerName, t.fnName, t.paramIdx, wantNames);
				if (wantNames.iterator().hasNext()) {
					body = lfmRewriteCallersInStmts(body, t.ownerName, t.fnName, t.paramIdx, wantNames, new Map());
				}
				return {
					name: fn.name,
					visibility: fn.visibility,
					typeParams: fn.typeParams,
					params: ps,
					retType: fn.retType,
					body: body,
					isStatic: fn.isStatic,
					isAsync: fn.isAsync,
					isOverride: fn.isOverride,
					span: fn.span
				};
			}
			function rwTargetDecl(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
				return switch (d) {
					case DFunc(fn): DFunc(rwTargetFn(null, fn));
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
							ctor: c.ctor,
							fields: c.fields,
							methods: [for (m in c.methods) rwTargetFn(c.name, m)],
							statics: c.statics,
							staticMethods: [for (sm in c.staticMethods) rwTargetFn(c.name, sm)],
							span: c.span
						});
					case DExt(RDAttr(attr, inner)): DExt(RDAttr(attr, rwTargetDecl(inner)));
					case DExt(RDImplBlock(tn, tp, methods, consts)):
						DExt(RDImplBlock(tn, tp, [for (m in methods) rwTargetFn(tn, m)], consts));
					case DExt(RDTraitImpl(tr, tn, tp, methods)):
						DExt(RDTraitImpl(tr, tn, tp, [for (m in methods) rwTargetFn(tn, m)]));
					case _: d;
				};
			}
			var nextFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (f in cur) {
				nextFiles.push({
					moduleName: f.moduleName,
					outputPath: f.outputPath,
					isTest: f.isTest,
					headerComments: f.headerComments,
					imports: f.imports,
					requiredHelpers: f.requiredHelpers,
					decls: [for (d in f.decls) rwTargetDecl(d)]
				});
			}
			cur = nextFiles;
		}
		return cur;
	}

	function shareMutRefParamsWithClosures(
		files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		function syncStmts(
			stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
			wbStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
		):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
			var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (s in stmts) {
				switch (s) {
					case SReturn(val, sp):
						for (w in wbStmts) out.push(w);
						out.push(SReturn(val, sp));
					case SIf(c, tb, eb, sp):
						out.push(SIf(c, syncStmts(tb, wbStmts), eb != null ? syncStmts(eb, wbStmts) : null, sp));
					case SWhile(c, b, sp):
						out.push(SWhile(c, syncStmts(b, wbStmts), sp));
					case SDoWhile(b, c, sp):
						out.push(SDoWhile(syncStmts(b, wbStmts), c, sp));
					case SForRange(it, st, en, inc, b, sp):
						out.push(SForRange(it, st, en, inc, syncStmts(b, wbStmts), sp));
					case SForIter(it, iter, b, sp):
						out.push(SForIter(it, iter, syncStmts(b, wbStmts), sp));
					case SBlock(b, sp):
						out.push(SBlock(syncStmts(b, wbStmts), sp));
					case SSwitch(subj, arms, def, sp):
						var nArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (a in arms) {
							nArms.push({pattern: a.pattern, guard: a.guard, body: syncStmts(a.body, wbStmts)});
						}
						out.push(SSwitch(subj, nArms, def != null ? syncStmts(def, wbStmts) : null, sp));
					case STryCatch(tb, en, ct, cb, fb, sp):
						out.push(STryCatch(syncStmts(tb, wbStmts), en, ct, syncStmts(cb, wbStmts), fb != null ? syncStmts(fb, wbStmts) : null, sp));
					case SExt(RSLoop(b)):
						out.push(SExt(RSLoop(syncStmts(b, wbStmts))));
					case SExt(RSMatchArmBlock(p, g, b)):
						out.push(SExt(RSMatchArmBlock(p, g, syncStmts(b, wbStmts))));
					case SExt(RSLetElse(p, init, eb)):
						out.push(SExt(RSLetElse(p, init, syncStmts(eb, wbStmts))));
					case SExt(RSTryCatchPanic(tb, en, ct, cb)):
						out.push(SExt(RSTryCatchPanic(syncStmts(tb, wbStmts), en, ct, syncStmts(cb, wbStmts))));
					case SExt(RSTryCatchMultiPanic(tb, cs)):
						var ncs = [for (c in cs) {errName: c.errName, catchType: c.catchType, body: syncStmts(c.body, wbStmts)}];
						out.push(SExt(RSTryCatchMultiPanic(syncStmts(tb, wbStmts), ncs)));
					case other:
						out.push(other);
				}
			}
			return out;
		}
		function rwFn(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
			if (fn.body == null || fn.isOverride) return fn;
			var matched:Array<{idx:Int, name:String, origName:String, innerTy:TType<RustTyExt>, refTy:TType<RustTyExt>}> = [];
			function stmtHasReturnUsingParam(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
				return switch (s) {
					case SReturn(v, _) if (v != null): exprMentionsIdent(v, name);
					case SIf(_, tb, eb, _):
						var hit = false;
						for (bs in tb) if (stmtHasReturnUsingParam(bs, name)) { hit = true; break; }
						if (!hit && eb != null) for (bs in eb) if (stmtHasReturnUsingParam(bs, name)) { hit = true; break; }
						hit;
					case SWhile(_, b, _) | SDoWhile(b, _, _) | SForRange(_, _, _, _, b, _) | SForIter(_, _, b, _) | SBlock(b, _):
						var hit = false;
						for (bs in b) if (stmtHasReturnUsingParam(bs, name)) { hit = true; break; }
						hit;
					case SSwitch(_, arms, def, _):
						var hit = false;
						for (a in arms) for (bs in a.body) if (stmtHasReturnUsingParam(bs, name)) { hit = true; break; }
						if (!hit && def != null) for (bs in def) if (stmtHasReturnUsingParam(bs, name)) { hit = true; break; }
						hit;
					case SExt(RSLoop(b)) | SExt(RSMatchArmBlock(_, _, b)):
						var hit = false;
						for (bs in b) if (stmtHasReturnUsingParam(bs, name)) { hit = true; break; }
						hit;
					case _: false;
				};
			}
			var stmtHasMutFieldBorrow:TStmt<RustStmtExt, RustExprExt, RustTyExt>->String->Bool = null;
			function exprHasMutFieldBorrow(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
				return switch (e.kind) {
					case EExt(RERef(true, {kind: EField(recv, _)})):
						switch (recv.kind) {
							case EIdent(n) if (n == name): true;
							case EExt(REDeref({kind: EIdent(n)})) if (n == name): true;
							case EField(inner, _): exprHasMutFieldBorrow(CoreAst.mkExpr(EExt(RERef(true, inner)), e.ty, e.span), name);
							case _: false;
						}
					case ECall(cal, args):
						(switch (cal) {
							case TCTMethod(r, _): exprHasMutFieldBorrow(r, name);
							case _: false;
						}) || {
							var hit = false;
							for (a in args) if (exprHasMutFieldBorrow(a, name)) { hit = true; break; }
							hit;
						};
					case EBlockExpr(st, tail):
						var hit = false;
						for (s in st) if (stmtHasMutFieldBorrow(s, name)) { hit = true; break; }
						hit || (tail != null && exprHasMutFieldBorrow(tail, name));
					case EExt(REBlockUnit(st)):
						var hit = false;
						for (s in st) if (stmtHasMutFieldBorrow(s, name)) { hit = true; break; }
						hit;
					case EExt(REIfExpr(c, t, f)):
						exprHasMutFieldBorrow(c, name) || exprHasMutFieldBorrow(t, name) || exprHasMutFieldBorrow(f, name);
					case EExt(REMatchArm(subj, arms)):
						var hit = exprHasMutFieldBorrow(subj, name);
						if (!hit) for (a in arms) if (exprHasMutFieldBorrow(a.value, name)) { hit = true; break; }
						hit;
					case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | ECast(inner, _, _):
						exprHasMutFieldBorrow(inner, name);
					case _: false;
				};
			}
			stmtHasMutFieldBorrow = function(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
				return switch (s) {
					case SLocal(_, _, _, init, _): init != null && exprHasMutFieldBorrow(init, name);
					case SAssign(t, _, v, _): exprHasMutFieldBorrow(t, name) || exprHasMutFieldBorrow(v, name);
					case SExpr(e, _): exprHasMutFieldBorrow(e, name);
					case SReturn(v, _): v != null && exprHasMutFieldBorrow(v, name);
					case SIf(c, tb, eb, _):
						var hit = exprHasMutFieldBorrow(c, name);
						if (!hit) for (bs in tb) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						if (!hit && eb != null) for (bs in eb) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SWhile(c, b, _):
						var hit = exprHasMutFieldBorrow(c, name);
						if (!hit) for (bs in b) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SDoWhile(b, c, _):
						var hit = exprHasMutFieldBorrow(c, name);
						if (!hit) for (bs in b) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SForRange(_, st, en, _, b, _):
						var hit = exprHasMutFieldBorrow(st, name) || exprHasMutFieldBorrow(en, name);
						if (!hit) for (bs in b) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SForIter(_, it, b, _):
						var hit = exprHasMutFieldBorrow(it, name);
						if (!hit) for (bs in b) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SBlock(b, _):
						var hit = false;
						for (bs in b) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SSwitch(subj, arms, def, _):
						var hit = exprHasMutFieldBorrow(subj, name);
						if (!hit) for (a in arms) for (bs in a.body) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						if (!hit && def != null) for (bs in def) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SExt(RSLoop(b)):
						var hit = false;
						for (bs in b) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SExt(RSMatchArmBlock(_, _, b)):
						var hit = false;
						for (bs in b) if (stmtHasMutFieldBorrow(bs, name)) { hit = true; break; }
						hit;
					case SExt(RSMutAssign(t, v)): exprHasMutFieldBorrow(t, name) || exprHasMutFieldBorrow(v, name);
					case _: false;
				};
			}
			var pi = 0;
			while (pi < fn.params.length) {
				var p = fn.params[pi];
				if (p.name == "self") {
					pi = pi + 1;
					continue;
				}
				var innerTy:Null<TType<RustTyExt>> = switch (p.ty) {
					case TTyExt(RTRef(true, _, inner)) if (isEligibleType(inner)): inner;
					case _: null;
				};
				if (innerTy != null) {
					var skipParam = false;
					for (bs in fn.body) if (stmtHasMutFieldBorrow(bs, p.name) || stmtHasReturnUsingParam(bs, p.name)) { skipParam = true; break; }
					if (!skipParam) {
						var stats = {closureMutCount: 0, closureUseCount: 0, outerUseAfterFirstClosure: false, seenClosure: false};
						for (bs in fn.body) scanStmtForCapture(bs, p.name, stats);
						if (stats.closureMutCount > 0 && (stats.closureUseCount >= 2 || stats.outerUseAfterFirstClosure)) {
							matched.push({idx: pi, name: p.name, origName: "__orig_mut_" + p.name, innerTy: innerTy, refTy: p.ty});
						}
					}
				}
				pi = pi + 1;
			}
			if (matched.length == 0) return fn;
			var newPs = fn.params.copy();
			var active = new Map<String, TType<RustTyExt>>();
			var initStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
			var wbStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (m in matched) {
				var p = newPs[m.idx];
				newPs[m.idx] = {
					name: m.origName,
					label: p.label,
					ty: p.ty,
					isMutable: p.isMutable,
					isInout: p.isInout,
					isOptional: p.isOptional,
					defaultExpr: p.defaultExpr,
					span: p.span
				};
				active.set(m.name, m.innerTy);
				var cellTy:TType<RustTyExt> = TTyExt(RTRcRefCell(m.innerTy));
				var origExpr = CoreAst.mkExpr(EIdent(m.origName), m.refTy, p.span);
				var derefOrig = CoreAst.mkExpr(EExt(REDeref(origExpr)), m.innerTy, p.span);
				var clonedOrig = CoreAst.mkExpr(EExt(REClone(derefOrig)), m.innerTy, p.span);
				initStmts.push(SLocal(m.name, cellTy, TMLet, CoreAst.mkExpr(EExt(RERcRefCellNew(clonedOrig)), cellTy, p.span), p.span));
				var cellIdent = CoreAst.mkExpr(EIdent(m.name), cellTy, p.span);
				var borrowCall = CoreAst.mkExpr(EExt(REBorrowCall(cellIdent, false)), m.innerTy, p.span);
				var borrowDeref = CoreAst.mkExpr(EExt(REDeref(borrowCall)), m.innerTy, p.span);
				var wbVal = CoreAst.mkExpr(EExt(REClone(borrowDeref)), m.innerTy, p.span);
				wbStmts.push(SAssign(derefOrig, null, wbVal, p.span));
				lastPromotedCount = lastPromotedCount + 1;
			}
			var rwBody = [for (bs in fn.body) rewriteStmt(bs, active)];
			var synced = syncStmts(rwBody, wbStmts);
			var finalBody = initStmts.concat(synced);
			var endsWithRet = synced.length > 0 && (switch (synced[synced.length - 1]) { case SReturn(_, _): true; case _: false; });
			if (!endsWithRet) {
				for (w in wbStmts) finalBody.push(w);
			}
			return {
				name: fn.name,
				visibility: fn.visibility,
				typeParams: fn.typeParams,
				params: newPs,
				retType: fn.retType,
				body: finalBody,
				isStatic: fn.isStatic,
				isAsync: fn.isAsync,
				isOverride: fn.isOverride,
				span: fn.span
			};
		}
		function rwDecl(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
			return switch (d) {
				case DFunc(fn): DFunc(rwFn(fn));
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
						ctor: c.ctor,
						fields: c.fields,
						methods: [for (m in c.methods) rwFn(m)],
						statics: c.statics,
						staticMethods: [for (sm in c.staticMethods) rwFn(sm)],
						span: c.span
					});
				case DExt(RDAttr(attr, inner)): DExt(RDAttr(attr, rwDecl(inner)));
				case DExt(RDImplBlock(tn, tp, methods, consts)):
					DExt(RDImplBlock(tn, tp, [for (m in methods) rwFn(m)], consts));
				case DExt(RDTraitImpl(tr, tn, tp, methods)):
					DExt(RDTraitImpl(tr, tn, tp, [for (m in methods) rwFn(m)]));
				case _: d;
			};
		}
		var out:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in files) {
			out.push({
				moduleName: f.moduleName,
				outputPath: f.outputPath,
				isTest: f.isTest,
				headerComments: f.headerComments,
				imports: f.imports,
				requiredHelpers: f.requiredHelpers,
				decls: [for (d in f.decls) rwDecl(d)]
			});
		}
		return out;
	}

	/**
	 * Rewrites `&mut <cell>.borrow()[<idx>].clone()` (and hoisted `let __argN = &mut <cell>.borrow()[<idx>].clone(); call(__argN, ...)`)
	 * to pass `&mut <cell>.borrow_mut()[<idx>]` directly into the call expression so mutations update the cell contents.
	 */
	public static function fixMutBorrowOfIndexedClone(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		function cellNameOfMutBorrow(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
			if (e == null) return null;
			var mutRefInner = switch (e.kind) {
				case EExt(RERef(true, x)): x;
				case _: null;
			};
			if (mutRefInner == null) return null;
			var clonedInner = mutRefInner;
			while (clonedInner != null) {
				switch (clonedInner.kind) {
					case EExt(REClone(x)): clonedInner = x;
					case ECall(TCTMethod(x, "clone"), []): clonedInner = x;
					case ECast(x, _, _): clonedInner = x;
					case _: break;
				}
			}
			if (clonedInner == null) return null;
			return switch (clonedInner.kind) {
				case EIndex(arr, _):
					var cellExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (arr.kind) {
						case EExt(REBorrowCall(r, _)): r;
						case ECall(TCTMethod(r, "borrow" | "borrow_mut"), []): r;
						case EExt(REDeref({kind: EExt(REBorrowCall(r, _))})): r;
						case EExt(REDeref({kind: ECall(TCTMethod(r, "borrow" | "borrow_mut"), [])})): r;
						case _: null;
					};
					if (cellExpr == null) null else switch (cellExpr.kind) {
						case EIdent(cn): cn;
						case _: null;
					};
				case _: null;
			};
		}

		function callHasCellConflict(
			target:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>,
			args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
			selfIdx:Int,
			cellName:String
		):Bool {
			switch (target) {
				case TCTMethod(r, _) if (exprMentionsIdent(r, cellName)): return true;
				case TCTClosure(c) if (exprMentionsIdent(c, cellName)): return true;
				case _:
			}
			var j = 0;
			while (j < args.length) {
				if (j != selfIdx && exprMentionsIdent(args[j], cellName)) return true;
				j++;
			}
			return false;
		}

		function tryUnwrapMutRefIndexedBorrowClone(
			e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
		):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
			if (e == null) return null;
			var mutRefInner = switch (e.kind) {
				case EExt(RERef(true, x)): x;
				case _: null;
			};
			if (mutRefInner == null) return null;
			var clonedInner = mutRefInner;
			while (clonedInner != null) {
				switch (clonedInner.kind) {
					case EExt(REClone(x)): clonedInner = x;
					case ECall(TCTMethod(x, "clone"), []): clonedInner = x;
					case ECast(x, _, _): clonedInner = x;
					case _: break;
				}
			}
			if (clonedInner == null) return null;
			return switch (clonedInner.kind) {
				case EIndex(arr, idx):
					var mutArr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (arr.kind) {
						case EExt(REBorrowCall(r, false)):
							CoreAst.mkExpr(EExt(REBorrowCall(r, true)), arr.ty, arr.span);
						case ECall(TCTMethod(r, "borrow"), []):
							CoreAst.mkExpr(ECall(TCTMethod(r, "borrow_mut"), []), arr.ty, arr.span);
						case EExt(REDeref({kind: EExt(REBorrowCall(r, false)), ty: bt, span: bsp})):
							CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EExt(REBorrowCall(r, true)), bt, bsp))), arr.ty, arr.span);
						case EExt(REDeref({kind: ECall(TCTMethod(r, "borrow"), []), ty: bt, span: bsp})):
							CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(ECall(TCTMethod(r, "borrow_mut"), []), bt, bsp))), arr.ty, arr.span);
						case _: null;
					};
					if (mutArr == null) {
						null;
					} else {
						CoreAst.mkExpr(EExt(RERef(true, CoreAst.mkExpr(EIndex(mutArr, idx), clonedInner.ty, clonedInner.span))), e.ty, e.span);
					}
				case _: null;
			};
		}

		var rwExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>->TExpr<RustStmtExt, RustExprExt, RustTyExt> = null;
		function rwStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
			var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (s in stmts) {
				out.push(switch (s) {
					case SLocal(n, ty, m, init, sp):
						SLocal(n, ty, m, init != null ? rwExpr(init) : null, sp);
					case SAssign(t, op, v, sp):
						SAssign(rwExpr(t), op, rwExpr(v), sp);
					case SExpr(e, sp):
						SExpr(rwExpr(e), sp);
					case SIf(c, tb, eb, sp):
						SIf(rwExpr(c), rwStmts(tb), eb != null ? rwStmts(eb) : null, sp);
					case SWhile(c, b, sp):
						SWhile(rwExpr(c), rwStmts(b), sp);
					case SDoWhile(b, c, sp):
						SDoWhile(rwStmts(b), rwExpr(c), sp);
					case SForIter(n, it, b, sp):
						SForIter(n, rwExpr(it), rwStmts(b), sp);
					case SForRange(n, st, en, inc, b, sp):
						SForRange(n, rwExpr(st), rwExpr(en), inc, rwStmts(b), sp);
					case SSwitch(subj, arms, def, sp):
						SSwitch(rwExpr(subj), [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? rwExpr(a.guard) : null, body: rwStmts(a.body)}], def != null ? rwStmts(def) : null, sp);
					case SReturn(v, sp):
						SReturn(v != null ? rwExpr(v) : null, sp);
					case SBlock(ss, sp):
						SBlock(rwStmts(ss), sp);
					case SExt(ext):
						SExt(switch (ext) {
							case RSLetElse(p, init, eb): RSLetElse(p, rwExpr(init), rwStmts(eb));
							case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g != null ? rwExpr(g) : null, rwStmts(b));
							case RSMutAssign(t, v): RSMutAssign(rwExpr(t), rwExpr(v));
							case RSLoop(b): RSLoop(rwStmts(b));
							case RSExprTail(e): RSExprTail(rwExpr(e));
							case RSThrowPanic(v): RSThrowPanic(rwExpr(v));
							case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(rwStmts(tb), en, ct, rwStmts(cb));
							case RSTryCatchMultiPanic(tb, cs): RSTryCatchMultiPanic(rwStmts(tb), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: rwStmts(c.body)}]);
							case RSRecFn(rn, rp, rr, rb): RSRecFn(rn, rp, rr, rwStmts(rb));
						});
					case other: other;
				});
			}
			return out;
		}
		rwExpr = function(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			if (e == null) return null;
			return switch (e.kind) {
				case EBlockExpr(ss, tail):
					var nextSs = rwStmts(ss);
					var nextTail = tail != null ? rwExpr(tail) : null;
					switch (nextTail != null ? nextTail.kind : null) {
						case ECall(target, args):
							var fixedByLocal = new Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>();
							var cellByLocal = new Map<String, String>();
							for (st in nextSs) {
								switch (st) {
									case SLocal(ln, _, _, init, _) if (init != null && StringTools.startsWith(ln, "__arg")):
										var fixed = tryUnwrapMutRefIndexedBorrowClone(init);
										var cell = cellNameOfMutBorrow(init);
										if (fixed != null && cell != null) {
											fixedByLocal.set(ln, fixed);
											cellByLocal.set(ln, cell);
										}
									case _:
								}
							}
							if (fixedByLocal.iterator().hasNext()) {
								var usedIdxs = new Map<String, Bool>();
								var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
								var ai = 0;
								while (ai < args.length) {
									var a = args[ai];
									var matchedName:Null<String> = switch (a.kind) {
										case EIdent(an) if (fixedByLocal.exists(an)): an;
										case _: null;
									};
									var canReplace = matchedName != null && !usedIdxs.exists(matchedName);
									if (canReplace) {
										var cell = cellByLocal.get(matchedName);
										if (callHasCellConflict(target, args, ai, cell)) canReplace = false;
										if (canReplace) {
											for (st in nextSs) {
												var isSelfDecl = switch (st) { case SLocal(ln, _, _, _, _): ln == matchedName; case _: false; };
												if (!isSelfDecl && stmtMentionsIdent(st, matchedName)) { canReplace = false; break; }
											}
										}
									}
									if (canReplace) {
										usedIdxs.set(matchedName, true);
										newArgs.push(fixedByLocal.get(matchedName));
									} else {
										newArgs.push(a);
									}
									ai++;
								}
								if (usedIdxs.iterator().hasNext()) {
									var filteredSs:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
									for (st in nextSs) {
										switch (st) {
											case SLocal(ln, _, _, _, _) if (usedIdxs.exists(ln)):
											case other: filteredSs.push(other);
										}
									}
									return CoreAst.mkExpr(EBlockExpr(filteredSs, CoreAst.mkExpr(ECall(target, newArgs), nextTail.ty, nextTail.span)), e.ty, e.span);
								}
							}
						case _:
					}
					CoreAst.mkExpr(EBlockExpr(nextSs, nextTail), e.ty, e.span);
				case ECall(target, args):
					var nt = switch (target) {
						case TCTMethod(r, m): TCTMethod(rwExpr(r), m);
						case TCTClosure(c): TCTClosure(rwExpr(c));
						case other: other;
					};
					var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
					var ai = 0;
					while (ai < args.length) {
						var a = args[ai];
						var fixed = tryUnwrapMutRefIndexedBorrowClone(a);
						var cell = cellNameOfMutBorrow(a);
						if (fixed != null && cell != null && !callHasCellConflict(target, args, ai, cell)) {
							na.push(fixed);
						} else {
							na.push(rwExpr(a));
						}
						ai++;
					}
					CoreAst.mkExpr(ECall(nt, na), e.ty, e.span);
				case EExt(REMoveClosure(ps, rt, b)):
					CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, rwStmts(b))), e.ty, e.span);
				case EExt(REBorrowClosure(ps, rt, b)):
					CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, rwStmts(b))), e.ty, e.span);
				case EExt(REBlockUnit(b)):
					CoreAst.mkExpr(EExt(REBlockUnit(rwStmts(b))), e.ty, e.span);
				case EExt(REUnsafe(b)):
					CoreAst.mkExpr(EExt(REUnsafe(rwStmts(b))), e.ty, e.span);
				case EExt(REIfExpr(c, t, f)):
					CoreAst.mkExpr(EExt(REIfExpr(rwExpr(c), rwExpr(t), f != null ? rwExpr(f) : null)), e.ty, e.span);
				case EExt(REMatchArm(subj, arms)):
					CoreAst.mkExpr(EExt(REMatchArm(rwExpr(subj), [for (a in arms) {pat: a.pat, guard: a.guard, value: rwExpr(a.value)}])), e.ty, e.span);
				case EExt(REStructEnumMatch(subj, arms)):
					CoreAst.mkExpr(EExt(REStructEnumMatch(rwExpr(subj), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rwExpr(a.value)}])), e.ty, e.span);
				case EExt(REPathCall(p, args)):
					CoreAst.mkExpr(EExt(REPathCall(p, [for (a in args) rwExpr(a)])), e.ty, e.span);
				case EExt(RERcRefCellNew(x)):
					CoreAst.mkExpr(EExt(RERcRefCellNew(rwExpr(x))), e.ty, e.span);
				case EExt(REClone(x)):
					CoreAst.mkExpr(EExt(REClone(rwExpr(x))), e.ty, e.span);
				case EExt(RERef(im, x)):
					CoreAst.mkExpr(EExt(RERef(im, rwExpr(x))), e.ty, e.span);
				case EExt(REDeref(x)):
					CoreAst.mkExpr(EExt(REDeref(rwExpr(x))), e.ty, e.span);
				case EExt(REBoxNew(x)):
					CoreAst.mkExpr(EExt(REBoxNew(rwExpr(x))), e.ty, e.span);
				case EExt(RETryOp(x)):
					CoreAst.mkExpr(EExt(RETryOp(rwExpr(x))), e.ty, e.span);
				case EExt(REBorrowCall(x, m)):
					CoreAst.mkExpr(EExt(REBorrowCall(rwExpr(x), m)), e.ty, e.span);
				case EExt(REStructLit(tn, fields, sp)):
					CoreAst.mkExpr(EExt(REStructLit(tn, [for (f in fields) {name: f.name, value: rwExpr(f.value)}], sp)), e.ty, e.span);
				case EField(r, f): CoreAst.mkExpr(EField(rwExpr(r), f), e.ty, e.span);
				case EIndex(r, idx): CoreAst.mkExpr(EIndex(rwExpr(r), rwExpr(idx)), e.ty, e.span);
				case EUnary(op, o): CoreAst.mkExpr(EUnary(op, rwExpr(o)), e.ty, e.span);
				case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, rwExpr(l), rwExpr(r)), e.ty, e.span);
				case ECond(c, t, el): CoreAst.mkExpr(ECond(rwExpr(c), rwExpr(t), rwExpr(el)), e.ty, e.span);
				case ECast(x, ty, sp): CoreAst.mkExpr(ECast(rwExpr(x), ty, sp), e.ty, e.span);
				case _: e;
			};
		};
		function rwFn(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
			return {
				name: fn.name,
				visibility: fn.visibility,
				typeParams: fn.typeParams,
				params: fn.params,
				retType: fn.retType,
				body: rwStmts(fn.body),
				isStatic: fn.isStatic,
				isAsync: fn.isAsync,
				isOverride: fn.isOverride,
				span: fn.span
			};
		}
		function rwDecl(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
			return switch (d) {
				case DFunc(fn): DFunc(rwFn(fn));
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
						ctor: c.ctor,
						fields: c.fields,
						methods: [for (m in c.methods) rwFn(m)],
						statics: c.statics,
						staticMethods: [for (sm in c.staticMethods) rwFn(sm)],
						span: c.span
					});
				case DExt(RDAttr(attr, inner)): DExt(RDAttr(attr, rwDecl(inner)));
				case DExt(RDImplBlock(tn, tp, methods, consts)):
					DExt(RDImplBlock(tn, tp, [for (m in methods) rwFn(m)], consts));
				case DExt(RDTraitImpl(tr, tn, tp, methods)):
					DExt(RDTraitImpl(tr, tn, tp, [for (m in methods) rwFn(m)]));
				case _: d;
			};
		}
		return {
			target: prog.target,
			files: [for (f in prog.files) {
				moduleName: f.moduleName,
				outputPath: f.outputPath,
				isTest: f.isTest,
				headerComments: f.headerComments,
				imports: f.imports,
				requiredHelpers: f.requiredHelpers,
				decls: [for (d in f.decls) rwDecl(d)]
			}],
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}
}

package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

/**
 * Unwraps non-escaping concrete `Rc<RefCell<T>>` fields inside `RDImmutableRcStruct`
 * structs (`struct S(Rc<SData>)`) to inline `std::cell::RefCell<T>` fields.
 *
 * Because `S` already holds `SData` behind an `Rc`/`Arc`, any concrete
 * `Rc<RefCell<T>>` field that is initialized with `Rc::new(RefCell::new(init))`
 * and only ever accessed via `.borrow()` / `.borrow_mut()` needs no separate
 * inner `Rc` heap allocation or refcount indirection.
 */
class RustInlineRefCellPass {
	public var lastInlinedFields:Int = 0;

	var structCounts:Map<String, Int> = new Map();
	var candidates:Map<String, TType<RustTyExt>> = new Map(); // "Struct.field" -> inner T
	var disqualified:Map<String, Bool> = new Map();
	var structFieldSet:Map<String, Map<String, Bool>> = new Map(); // Struct -> { field -> true }
	var structFieldNames:Map<String, Bool> = new Map(); // bare field names that are candidates
	var initedCount:Map<String, Int> = new Map();

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustInlineRefCellPass();
		return pass.runImpl(prog);
	}

	function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		for (file in prog.files) {
			for (decl in file.decls) {
				collectStructCounts(decl);
			}
		}
		for (file in prog.files) {
			for (decl in file.decls) {
				collectCandidates(decl);
			}
		}
		if (Lambda.count(candidates) == 0) {
			return prog;
		}
		// Ensure candidate bare field names don't collide across structs (conservative whole-program scan).
		var bareCounts:Map<String, Int> = new Map();
		for (k in candidates.keys()) {
			var dot = k.indexOf(".");
			var fn = k.substr(dot + 1);
			bareCounts.set(fn, (bareCounts.exists(fn) ? bareCounts.get(fn) : 0) + 1);
		}
		for (file in prog.files) {
			for (decl in file.decls) {
				scanDecl(decl);
			}
		}
		var active:Map<String, TType<RustTyExt>> = new Map();
		var activeStructFields:Map<String, Map<String, TType<RustTyExt>>> = new Map();
		for (k in candidates.keys()) {
			if (disqualified.exists(k)) continue;
			var dot = k.indexOf(".");
			var sn = k.substr(0, dot);
			var fn = k.substr(dot + 1);
			if (bareCounts.get(fn) != 1) continue;
			if (!initedCount.exists(k) || initedCount.get(k) < 1) continue;
			active.set(k, candidates.get(k));
			if (!activeStructFields.exists(sn)) activeStructFields.set(sn, new Map());
			activeStructFields.get(sn).set(fn, candidates.get(k));
			lastInlinedFields++;
		}
		if (lastInlinedFields == 0) {
			return prog;
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in prog.files) {
			outFiles.push(rewriteFile(file, activeStructFields));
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

	static function isConcreteCellInner(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyFn(_, _): false;
			case TTyNamed(_, nm, _) if (StringTools.startsWith(nm, "dyn ")): false;
			case _: true;
		};
	}

	function collectStructCounts(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(sdecl) | DExt(RDImmutableRcStruct(sdecl, _, _)):
				structCounts.set(sdecl.name, (structCounts.exists(sdecl.name) ? structCounts.get(sdecl.name) : 0) + 1);
			case DExt(RDAttr(_, inner)):
				collectStructCounts(inner);
			case _:
		}
	}

	function collectCandidates(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DExt(RDImmutableRcStruct(sdecl, _, _)):
				if (structCounts.get(sdecl.name) != 1) return;
				if (sdecl.typeParams.length > 0) return;
				for (f in sdecl.fields) {
					switch (f.ty) {
						case TTyExt(RTRcRefCell(inner)) if (isConcreteCellInner(inner)):
							var k = sdecl.name + "." + f.name;
							candidates.set(k, inner);
							structFieldNames.set(f.name, true);
							if (!structFieldSet.exists(sdecl.name)) structFieldSet.set(sdecl.name, new Map());
							structFieldSet.get(sdecl.name).set(f.name, true);
						case _:
					}
				}
			case DExt(RDAttr(_, inner)):
				collectCandidates(inner);
			case _:
		}
	}

	function disqualifyBare(fn:String):Void {
		for (k in candidates.keys()) {
			if (StringTools.endsWith(k, "." + fn)) {
				disqualified.set(k, true);
			}
		}
	}

	function scanDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(sdecl) | DExt(RDImmutableRcStruct(sdecl, _, _)):
				if (sdecl.ctor != null && sdecl.ctor.body != null) scanStmts(sdecl.ctor.body, sdecl.name);
				for (m in sdecl.methods) if (m.body != null) scanStmts(m.body, sdecl.name);
				for (sm in sdecl.staticMethods) if (sm.body != null) scanStmts(sm.body, sdecl.name);
				for (sf in sdecl.statics) if (sf.init != null) scanExpr(sf.init, sdecl.name, false);
			case DFunc(fn):
				if (fn.body != null) scanStmts(fn.body, "");
			case DExt(RDImplBlock(tn, _, methods, consts)):
				for (m in methods) if (m.body != null) scanStmts(m.body, tn);
				for (c in consts) if (c.init != null) scanExpr(c.init, tn, false);
			case DExt(RDTraitImpl(_, tn, _, methods)):
				for (m in methods) if (m.body != null) scanStmts(m.body, tn);
			case DExt(RDConstDecl(_, _, val, _)) | DExt(RDStaticLazyLock(_, _, val, _, _)):
				scanExpr(val, "", false);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in helpers) if (h.body != null) scanStmts(h.body, "");
				for (sh in staticHelpers) if (sh.body != null) scanStmts(sh.body, "");
				for (tc in cases) scanStmts(tc.body, "");
			case DExt(RDAttr(_, inner)):
				scanDecl(inner);
			case _:
		}
	}

	function scanStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, curStruct:String):Void {
		for (s in stmts) scanStmt(s, curStruct);
	}

	function scanStmt(st:TStmt<RustStmtExt, RustExprExt, RustTyExt>, curStruct:String):Void {
		switch (st) {
			case SLocal(_, _, _, init, _):
				if (init != null) scanExpr(init, curStruct, false);
			case SExpr(e, _) | SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				scanExpr(e, curStruct, false);
			case SReturn(e, _):
				if (e != null) scanExpr(e, curStruct, false);
			case SAssign(t, _, v, _) | SExt(RSMutAssign(t, v)):
				scanExpr(t, curStruct, false);
				scanExpr(v, curStruct, false);
			case SIf(c, tb, eb, _):
				scanExpr(c, curStruct, false);
				scanStmts(tb, curStruct);
				if (eb != null) scanStmts(eb, curStruct);
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				scanExpr(c, curStruct, false);
				scanStmts(b, curStruct);
			case SForRange(_, s, e, _, b, _):
				scanExpr(s, curStruct, false);
				scanExpr(e, curStruct, false);
				scanStmts(b, curStruct);
			case SForIter(_, src, b, _):
				scanExpr(src, curStruct, false);
				scanStmts(b, curStruct);
			case SSwitch(subj, arms, def, _):
				scanExpr(subj, curStruct, false);
				for (a in arms) {
					if (a.guard != null) scanExpr(a.guard, curStruct, false);
					scanStmts(a.body, curStruct);
				}
				if (def != null) scanStmts(def, curStruct);
			case SBlock(b, _) | SExt(RSLoop(b)):
				scanStmts(b, curStruct);
			case STryCatch(tb, _, _, cb, fb, _):
				scanStmts(tb, curStruct);
				scanStmts(cb, curStruct);
				if (fb != null) scanStmts(fb, curStruct);
			case SExt(RSLetElse(_, init, eb)):
				scanExpr(init, curStruct, false);
				scanStmts(eb, curStruct);
			case SExt(RSMatchArmBlock(_, g, b)):
				if (g != null) scanExpr(g, curStruct, false);
				scanStmts(b, curStruct);
			case SExt(RSTryCatchPanic(tb, _, _, cb)):
				scanStmts(tb, curStruct);
				scanStmts(cb, curStruct);
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				scanStmts(tb, curStruct);
				for (c in cs) scanStmts(c.body, curStruct);
			case SExt(RSRecFn(_, _, _, b)):
				scanStmts(b, curStruct);
			case SThrow(e, _):
				scanExpr(e, curStruct, false);
			case SBreak(_) | SContinue(_) | SComment(_) | SExt(_):
		}
	}

	function scanExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, curStruct:String, allowBorrowRecv:Bool):Void {
		switch (e.kind) {
			case EField(recv, fn):
				if (structFieldNames.exists(fn) && !allowBorrowRecv) {
					disqualifyBare(fn);
				}
				scanExpr(recv, curStruct, false);
			case ECall(TCTMethod(recv, m), args):
				var isBorrow = (m == "borrow" || m == "borrow_mut") && args.length == 0;
				scanExpr(recv, curStruct, isBorrow);
				for (a in args) scanExpr(a, curStruct, false);
			case ECall(TCTClosure(c), args):
				scanExpr(c, curStruct, false);
				for (a in args) scanExpr(a, curStruct, false);
			case ECall(_, args):
				for (a in args) scanExpr(a, curStruct, false);
			case EExt(REBorrowCall(recv, _)):
				scanExpr(recv, curStruct, true);
			case EExt(REStructLit(tn, fields, spread)):
				var baseName = StringTools.endsWith(tn, "Data") ? tn.substr(0, tn.length - 4) : null;
				var sfMap = baseName != null ? structFieldSet.get(baseName) : null;
				for (f in fields) {
					if (sfMap != null && sfMap.exists(f.name)) {
						var k = baseName + "." + f.name;
						switch (f.value.kind) {
							case EExt(RERcRefCellNew(raw)):
								initedCount.set(k, (initedCount.exists(k) ? initedCount.get(k) : 0) + 1);
								scanExpr(raw, curStruct, false);
							case _:
								disqualified.set(k, true);
								scanExpr(f.value, curStruct, false);
						}
					} else {
						scanExpr(f.value, curStruct, false);
					}
				}
				if (spread != null) scanExpr(spread, curStruct, false);
			case ERecordLit(tn, fields):
				var baseName = (tn != null && StringTools.endsWith(tn, "Data")) ? tn.substr(0, tn.length - 4) : null;
				var sfMap = baseName != null ? structFieldSet.get(baseName) : null;
				for (f in fields) {
					if (sfMap != null && sfMap.exists(f.name)) {
						var k = baseName + "." + f.name;
						switch (f.value.kind) {
							case EExt(RERcRefCellNew(raw)):
								initedCount.set(k, (initedCount.exists(k) ? initedCount.get(k) : 0) + 1);
								scanExpr(raw, curStruct, false);
							case _:
								disqualified.set(k, true);
								scanExpr(f.value, curStruct, false);
						}
					} else {
						scanExpr(f.value, curStruct, false);
					}
				}
			case EBinary(_, l, r):
				scanExpr(l, curStruct, false);
				scanExpr(r, curStruct, false);
			case EUnary(_, inner) | ECast(inner, _, _):
				scanExpr(inner, curStruct, false);
			case EIndex(t, idx):
				scanExpr(t, curStruct, false);
				scanExpr(idx, curStruct, false);
			case ECond(c, t, el):
				scanExpr(c, curStruct, false);
				scanExpr(t, curStruct, false);
				scanExpr(el, curStruct, false);
			case ETupleLit(es) | EArrayLit(es):
				for (x in es) scanExpr(x, curStruct, false);
			case EBlockExpr(stmts, tail):
				scanStmts(stmts, curStruct);
				if (tail != null) scanExpr(tail, curStruct, false);
			case ELambda(_, _, TLBBlock(b)):
				scanStmts(b, curStruct);
			case ELambda(_, _, TLBExpr(be)):
				scanExpr(be, curStruct, false);
			case EExt(RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REStaticMutexSet(_, inner) | REVecWithCapacity(inner)):
				scanExpr(inner, curStruct, false);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) scanExpr(a, curStruct, false);
			case EExt(REIfExpr(c, t, el)):
				scanExpr(c, curStruct, false);
				scanExpr(t, curStruct, false);
				scanExpr(el, curStruct, false);
			case EExt(REMatchArm(subj, arms)):
				scanExpr(subj, curStruct, false);
				for (a in arms) {
					if (a.guard != null) scanExpr(a.guard, curStruct, false);
					scanExpr(a.value, curStruct, false);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				scanExpr(subj, curStruct, false);
				for (a in arms) scanExpr(a.value, curStruct, false);
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b) | REUnsafe(b) | REBlockUnit(b)):
				scanStmts(b, curStruct);
			case _:
		}
	}

	function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, Map<String, TType<RustTyExt>>>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: [for (d in file.decls) rewriteDecl(d, active)]
		};
	}

	function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, Map<String, TType<RustTyExt>>>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DExt(RDImmutableRcStruct(sdecl, derives, useArc)):
				var fMap = active.get(sdecl.name);
				var newFields = fMap == null ? sdecl.fields : [for (f in sdecl.fields) {
					if (fMap.exists(f.name)) {
						var inner = fMap.get(f.name);
						{
							name: f.name,
							ty: TTyNamed("std::cell::RefCell", "std::cell::RefCell", [inner]),
							visibility: f.visibility,
							mutability: f.mutability,
							isStatic: f.isStatic,
							init: f.init,
							span: f.span
						};
					} else f;
				}];
				DExt(RDImmutableRcStruct({
					fullName: sdecl.fullName,
					name: sdecl.name,
					visibility: sdecl.visibility,
					isValueType: sdecl.isValueType,
					isDataClass: sdecl.isDataClass,
					isFinal: sdecl.isFinal,
					typeParams: sdecl.typeParams,
					superType: sdecl.superType,
					interfaces: sdecl.interfaces,
					ctor: sdecl.ctor == null ? null : rewriteFunc(sdecl.ctor, active),
					fields: newFields,
					methods: [for (m in sdecl.methods) rewriteFunc(m, active)],
					statics: sdecl.statics,
					staticMethods: [for (sm in sdecl.staticMethods) rewriteFunc(sm, active)],
					span: sdecl.span
				}, derives, useArc));
			case DClass(sdecl):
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
					ctor: sdecl.ctor == null ? null : rewriteFunc(sdecl.ctor, active),
					fields: sdecl.fields,
					methods: [for (m in sdecl.methods) rewriteFunc(m, active)],
					statics: sdecl.statics,
					staticMethods: [for (sm in sdecl.staticMethods) rewriteFunc(sm, active)],
					span: sdecl.span
				});
			case DFunc(fn):
				DFunc(rewriteFunc(fn, active));
			case DExt(RDImplBlock(tn, tps, methods, consts)):
				DExt(RDImplBlock(tn, tps, [for (m in methods) rewriteFunc(m, active)], consts));
			case DExt(RDTraitImpl(tr, tn, tps, methods)):
				DExt(RDTraitImpl(tr, tn, tps, [for (m in methods) rewriteFunc(m, active)]));
			case DExt(RDConstDecl(name, ty, val, vis)):
				DExt(RDConstDecl(name, ty, rewriteExpr(val, active), vis));
			case DExt(RDStaticLazyLock(name, ty, val, mode, ht)):
				DExt(RDStaticLazyLock(name, ty, rewriteExpr(val, active), mode, ht));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				DTestSuite(
					name,
					[for (h in helpers) rewriteFunc(h, active)],
					[for (sh in staticHelpers) rewriteFunc(sh, active)],
					[for (tc in cases) {
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: [for (s in tc.body) rewriteStmt(s, active)],
						span: tc.span
					}],
					span
				);
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner, active)));
			case _: decl;
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, Map<String, TType<RustTyExt>>>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: [for (s in fn.body) rewriteStmt(s, active)],
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function rewriteStmt(
		st:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, Map<String, TType<RustTyExt>>>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (st) {
			case SLocal(n, ty, mut, init, span):
				SLocal(n, ty, mut, init == null ? null : rewriteExpr(init, active), span);
			case SExpr(e, span):
				SExpr(rewriteExpr(e, active), span);
			case SReturn(e, span):
				SReturn(e == null ? null : rewriteExpr(e, active), span);
			case SAssign(t, op, v, span):
				SAssign(rewriteExpr(t, active), op, rewriteExpr(v, active), span);
			case SIf(c, tb, eb, span):
				SIf(rewriteExpr(c, active), [for (s in tb) rewriteStmt(s, active)], eb == null ? null : [for (s in eb) rewriteStmt(s, active)], span);
			case SWhile(c, b, span):
				SWhile(rewriteExpr(c, active), [for (s in b) rewriteStmt(s, active)], span);
			case SDoWhile(b, c, span):
				SDoWhile([for (s in b) rewriteStmt(s, active)], rewriteExpr(c, active), span);
			case SForRange(v, s, e, inc, b, span):
				SForRange(v, rewriteExpr(s, active), rewriteExpr(e, active), inc, [for (x in b) rewriteStmt(x, active)], span);
			case SForIter(it, src, b, span):
				SForIter(it, rewriteExpr(src, active), [for (s in b) rewriteStmt(s, active)], span);
			case SSwitch(subj, arms, def, span):
				SSwitch(rewriteExpr(subj, active), [for (a in arms) {
					pattern: a.pattern,
					guard: a.guard == null ? null : rewriteExpr(a.guard, active),
					body: [for (s in a.body) rewriteStmt(s, active)]
				}], def == null ? null : [for (s in def) rewriteStmt(s, active)], span);
			case SBlock(b, span):
				SBlock([for (s in b) rewriteStmt(s, active)], span);
			case STryCatch(tb, en, ct, cb, fb, span):
				STryCatch([for (s in tb) rewriteStmt(s, active)], en, ct, [for (s in cb) rewriteStmt(s, active)], fb == null ? null : [for (s in fb) rewriteStmt(s, active)], span);
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(rewriteExpr(t, active), rewriteExpr(v, active)));
			case SExt(RSLoop(b)):
				SExt(RSLoop([for (s in b) rewriteStmt(s, active)]));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, active)));
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(rewriteExpr(e, active)));
			case SExt(RSLetElse(p, init, eb)):
				SExt(RSLetElse(p, rewriteExpr(init, active), [for (s in eb) rewriteStmt(s, active)]));
			case SExt(RSMatchArmBlock(p, g, b)):
				SExt(RSMatchArmBlock(p, g == null ? null : rewriteExpr(g, active), [for (s in b) rewriteStmt(s, active)]));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic([for (s in tb) rewriteStmt(s, active)], en, ct, [for (s in cb) rewriteStmt(s, active)]));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				SExt(RSTryCatchMultiPanic([for (s in tb) rewriteStmt(s, active)], [for (c in cs) {errName: c.errName, catchType: c.catchType, body: [for (s in c.body) rewriteStmt(s, active)]}]));
			case SExt(RSRecFn(rn, rp, rr, b)):
				SExt(RSRecFn(rn, rp, rr, [for (s in b) rewriteStmt(s, active)]));
			case _: st;
		};
	}

	function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		active:Map<String, Map<String, TType<RustTyExt>>>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case EExt(REStructLit(tn, fields, spread)):
				var baseName = StringTools.endsWith(tn, "Data") ? tn.substr(0, tn.length - 4) : null;
				var fMap = baseName != null ? active.get(baseName) : null;
				EExt(REStructLit(tn, [for (f in fields) {
					var val = rewriteExpr(f.value, active);
					if (fMap != null && fMap.exists(f.name)) {
						switch (val.kind) {
							case EExt(RERcRefCellNew(raw)):
								var inner = fMap.get(f.name);
								val = CoreAst.mkExpr(
									EExt(REPathCall(["std", "cell", "RefCell", "new"], [raw])),
									TTyNamed("std::cell::RefCell", "std::cell::RefCell", [inner]),
									val.span
								);
							case _:
						}
					}
					{name: f.name, value: val};
				}], spread == null ? null : rewriteExpr(spread, active)));
			case ERecordLit(tn, fields):
				var baseName = (tn != null && StringTools.endsWith(tn, "Data")) ? tn.substr(0, tn.length - 4) : null;
				var fMap = baseName != null ? active.get(baseName) : null;
				ERecordLit(tn, [for (f in fields) {
					var val = rewriteExpr(f.value, active);
					if (fMap != null && fMap.exists(f.name)) {
						switch (val.kind) {
							case EExt(RERcRefCellNew(raw)):
								var inner = fMap.get(f.name);
								val = CoreAst.mkExpr(
									EExt(REPathCall(["std", "cell", "RefCell", "new"], [raw])),
									TTyNamed("std::cell::RefCell", "std::cell::RefCell", [inner]),
									val.span
								);
							case _:
						}
					}
					{name: f.name, value: val};
				}]);
			case EBlockExpr(stmts, tail):
				EBlockExpr([for (s in stmts) rewriteStmt(s, active)], tail == null ? null : rewriteExpr(tail, active));
			case ELambda(ps, rt, TLBBlock(b)):
				ELambda(ps, rt, TLBBlock([for (s in b) rewriteStmt(s, active)]));
			case ELambda(ps, rt, TLBExpr(be)):
				ELambda(ps, rt, TLBExpr(rewriteExpr(be, active)));
			case EExt(REMoveClosure(ps, rt, b)):
				EExt(REMoveClosure(ps, rt, [for (s in b) rewriteStmt(s, active)]));
			case EExt(REBorrowClosure(ps, rt, b)):
				EExt(REBorrowClosure(ps, rt, [for (s in b) rewriteStmt(s, active)]));
			case EExt(REUnsafe(b)):
				EExt(REUnsafe([for (s in b) rewriteStmt(s, active)]));
			case EExt(REBlockUnit(b)):
				EExt(REBlockUnit([for (s in b) rewriteStmt(s, active)]));
			case EBinary(op, l, r):
				EBinary(op, rewriteExpr(l, active), rewriteExpr(r, active));
			case EUnary(op, inner):
				EUnary(op, rewriteExpr(inner, active));
			case ECast(inner, t, k):
				ECast(rewriteExpr(inner, active), t, k);
			case EField(t, nm):
				EField(rewriteExpr(t, active), nm);
			case EIndex(t, idx):
				EIndex(rewriteExpr(t, active), rewriteExpr(idx, active));
			case ECond(c, t, el):
				ECond(rewriteExpr(c, active), rewriteExpr(t, active), rewriteExpr(el, active));
			case ECall(TCTMethod(r, m), args):
				ECall(TCTMethod(rewriteExpr(r, active), m), [for (a in args) rewriteExpr(a, active)]);
			case ECall(TCTClosure(c), args):
				ECall(TCTClosure(rewriteExpr(c, active)), [for (a in args) rewriteExpr(a, active)]);
			case ECall(t, args):
				ECall(t, [for (a in args) rewriteExpr(a, active)]);
			case ETupleLit(es): ETupleLit([for (x in es) rewriteExpr(x, active)]);
			case EArrayLit(es): EArrayLit([for (x in es) rewriteExpr(x, active)]);
			case EExt(RERef(m, inner)): EExt(RERef(m, rewriteExpr(inner, active)));
			case EExt(REDeref(inner)): EExt(REDeref(rewriteExpr(inner, active)));
			case EExt(REClone(inner)): EExt(REClone(rewriteExpr(inner, active)));
			case EExt(RETryOp(inner)): EExt(RETryOp(rewriteExpr(inner, active)));
			case EExt(RERcRefCellNew(inner)): EExt(RERcRefCellNew(rewriteExpr(inner, active)));
			case EExt(REBoxNew(inner)): EExt(REBoxNew(rewriteExpr(inner, active)));
			case EExt(REStaticMutexSet(nm, inner)): EExt(REStaticMutexSet(nm, rewriteExpr(inner, active)));
			case EExt(REBorrowCall(r, m)): EExt(REBorrowCall(rewriteExpr(r, active), m));
			case EExt(REPathCall(segs, args)): EExt(REPathCall(segs, [for (a in args) rewriteExpr(a, active)]));
			case EExt(REVecWithCapacity(inner)): EExt(REVecWithCapacity(rewriteExpr(inner, active)));
			case EExt(REVecMacro(es)): EExt(REVecMacro([for (x in es) rewriteExpr(x, active)]));
			case EExt(RESliceLit(es)): EExt(RESliceLit([for (x in es) rewriteExpr(x, active)]));
			case EExt(REFormatMacro(f, args)): EExt(REFormatMacro(f, [for (a in args) rewriteExpr(a, active)]));
			case EExt(REIfExpr(c, t, el)): EExt(REIfExpr(rewriteExpr(c, active), rewriteExpr(t, active), rewriteExpr(el, active)));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(rewriteExpr(subj, active), [for (a in arms) {
					pat: a.pat,
					guard: a.guard == null ? null : rewriteExpr(a.guard, active),
					value: rewriteExpr(a.value, active)
				}]));
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(rewriteExpr(subj, active), [for (a in arms) {
					enumName: a.enumName,
					variantName: a.variantName,
					fields: a.fields,
					isWildcard: a.isWildcard,
					value: rewriteExpr(a.value, active)
				}]));
			case _: e.kind;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}
}

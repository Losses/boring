package brbr.targets.rust.passes;

import bir.IrAst.IrSpan;
import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;
import brbr.targets.rust.RustImports;

private typedef RecCapInfo = {
	var outerName:String;
	var paramName:String;
	var outerTy:TType<RustTyExt>;
	var paramTy:TType<RustTyExt>;
	var isMut:Bool;
	var passMode:Int; // 0 = direct, 1 = &expr, 2 = &mut expr, 3 = &mut *expr, 4 = expr.clone()
}

private typedef RecFnInfo = {
	var name:String;
	var origParamCount:Int;
	var origParamTys:Array<TType<RustTyExt>>;
	var caps:Array<RecCapInfo>;
	var retTy:Null<TType<RustTyExt>>;
}

/**
 * Lowers self-recursive local `Rc<RefCell<dyn FnMut(...)>>` closures into plain
 * Rust local `fn` items taking any captured outer locals as explicit parameters,
 * and upgrades callback-only `Rc<RefCell<dyn FnMut(...)>>` parameters to
 * `&mut dyn FnMut(...)` so recursive and non-recursive callbacks avoid both
 * self-referential initializer errors (E0425) and runtime `RefCell` re-entrancy
 * panics.
 */
class RustRecClosurePass {
	var upgradedCallbacks:Map<String, Array<Int>> = new Map();
	var upgradedMethodCallbacks:Map<String, Array<Int>> = new Map();
	var upgradedCallbackFnTys:Map<String, Map<Int, TType<RustTyExt>>> = new Map();
	var recCounter:Int = 0;

	function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustRecClosurePass();
		var files1 = [for (f in prog.files) pass.upgradeCallbacksInFile(f)];
		var files2 = [for (f in files1) pass.rewriteRecClosuresInFile(f)];
		return {
			target: prog.target,
			packageDeps: prog.packageDeps,
			externBindings: prog.externBindings,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			accessGrants: prog.accessGrants,
			files: files2
		};
	}

	function upgradeCallbacksInFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls = [for (d in file.decls) upgradeCallbacksInDecl(d, "")];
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

	function upgradeCallbacksInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		ownerType:String
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DFunc(fn):
				DFunc(upgradeCallbacksInFunc(fn, ownerType));
			case DClass(c):
				var nm = [for (m in c.methods) upgradeCallbacksInFunc(m, c.name)];
				var nsm = [for (sm in c.staticMethods) upgradeCallbacksInFunc(sm, c.name)];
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
					ctor: c.ctor != null ? upgradeCallbacksInFunc(c.ctor, c.name) : null,
					fields: c.fields,
					methods: nm,
					statics: c.statics,
					staticMethods: nsm,
					span: c.span
				});
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, upgradeCallbacksInDecl(inner, ownerType)));
			case DExt(RDImplBlock(typeName, tps, methods, consts)):
				var nm = [for (m in methods) upgradeCallbacksInFunc(m, typeName)];
				DExt(RDImplBlock(typeName, tps, nm, consts));
			case DExt(RDTraitImpl(traitName, typeName, tps, methods)):
				var nm = [for (m in methods) upgradeCallbacksInFunc(m, typeName)];
				DExt(RDTraitImpl(traitName, typeName, tps, nm));
			case other:
				other;
		};
	}

	function upgradeCallbacksInFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		ownerType:String
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var idxs:Array<Int> = [];
		var upgradedNames = new Map<String, Bool>();
		var newParams:Array<TParam<RustTyExt>> = [];
		for (i in 0...fn.params.length) {
			var p = fn.params[i];
			var fnTy = extractRcRefCellFnTy(p.ty);
			if (fnTy != null && isParamOnlyBorrowCalled(fn.body, p.name)) {
				idxs.push(i);
				upgradedNames.set(p.name, true);
				newParams.push({
					name: p.name,
					label: p.label,
					ty: TTyExt(RTRef(true, null, fnTy)),
					isMutable: false,
					isOptional: p.isOptional,
					isInout: p.isInout,
					span: p.span
				});
			} else {
				newParams.push(p);
			}
		}
		if (idxs.length == 0) {
			return fn;
		}
		var hasSelf = fn.params.length > 0 && fn.params[0].name == "self";
		var methodIdxs:Array<Int> = [for (idx in idxs) hasSelf ? idx - 1 : idx];
		var fnTyMap = new Map<Int, TType<RustTyExt>>();
		for (idx in idxs) {
			var fTy = extractRcRefCellFnTy(fn.params[idx].ty);
			if (fTy != null) {
				fnTyMap.set(hasSelf ? idx - 1 : idx, fTy);
			}
		}
		if (ownerType != "") {
			upgradedCallbacks.set(ownerType + "::" + fn.name, idxs);
			upgradedCallbackFnTys.set(ownerType + "::" + fn.name, fnTyMap);
			if (hasSelf) {
				upgradedMethodCallbacks.set(ownerType + "::" + fn.name, methodIdxs);
			}
		}
		upgradedCallbacks.set(fn.name, idxs);
		upgradedCallbackFnTys.set(fn.name, fnTyMap);
		if (hasSelf) {
			upgradedMethodCallbacks.set(fn.name, methodIdxs);
		}
		var newBody = stripBorrowCallsInStmts(fn.body, upgradedNames);
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: newParams,
			retType: fn.retType,
			body: newBody,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function extractRcRefCellFnTy(ty:Null<TType<RustTyExt>>):Null<TType<RustTyExt>> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyExt(RTRcRefCell(inner)):
				switch (inner) {
					case TTyFn(_, _): inner;
					case TTyNamed(_, n, _) if (n == "FnMut" || StringTools.startsWith(n, "dyn FnMut(")): inner;
					case _: null;
				}
			case _: null;
		};
	}

	function isParamOnlyBorrowCalled(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		var ok = true;
		var sawCall = false;
		var checkStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> -> Void = null;
		function checkExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (!ok || e == null) return;
			switch (e.kind) {
				case EIdent(n) if (n == name):
					ok = false;
				case ECall(TCTClosure({kind: EExt(REBorrowCall({kind: EIdent(n)}, _))}), args) if (n == name):
					sawCall = true;
					for (a in args) checkExpr(a);
				case ECall(TCTClosure(c), args):
					checkExpr(c);
					for (a in args) checkExpr(a);
				case ECall(TCTMethod(r, _), args):
					checkExpr(r);
					for (a in args) checkExpr(a);
				case ECall(_, args):
					for (a in args) checkExpr(a);
				case EBinary(_, l, r):
					checkExpr(l);
					checkExpr(r);
				case EUnary(_, x) | ECast(x, _, _):
					checkExpr(x);
				case ECond(c, t, f):
					checkExpr(c);
					checkExpr(t);
					checkExpr(f);
				case EField(r, _):
					checkExpr(r);
				case EIndex(r, i):
					checkExpr(r);
					checkExpr(i);
				case EArrayLit(es):
					for (x in es) checkExpr(x);
				case EBlockExpr(ss, tail):
					var gName = extractFnGuardCallee(ss, tail);
					if (gName == name) {
						sawCall = true;
						for (st in ss) {
							switch (st) {
								case SLocal(ln, _, _, init, _) if (ln != "__fn_guard" && init != null):
									checkExpr(init);
								case _:
							}
						}
					} else {
						checkStmts(ss);
						if (tail != null) checkExpr(tail);
					}
				case EExt(RERcRefCellNew(x)):
					var capIds = new Map<String, Bool>();
					collectIdentsInExpr(x, capIds);
					if (capIds.exists(name)) {
						ok = false;
						return;
					}
					checkExpr(x);
				case EExt(RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | REBoxNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x) | REBorrowCall(x, _)):
					checkExpr(x);
				case EExt(REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es)):
					for (x in es) checkExpr(x);
				case EExt(REIfExpr(c, t, f)):
					checkExpr(c);
					checkExpr(t);
					if (f != null) checkExpr(f);
				case EExt(REMatchArm(subj, arms)):
					checkExpr(subj);
					for (a in arms) {
						if (a.guard != null) checkExpr(a.guard);
						checkExpr(a.value);
					}
				case EExt(REStructEnumMatch(subj, arms)):
					checkExpr(subj);
					for (a in arms) checkExpr(a.value);
				case EExt(REStructLit(_, fs, sp)):
					for (f in fs) checkExpr(f.value);
					if (sp != null) checkExpr(sp);
				case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b) | REBlockUnit(b) | REUnsafe(b)):
					checkStmts(b);
				case _:
			}
		}
		checkStmts = function(ss:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
			if (!ok) return;
			for (s in ss) {
				switch (s) {
					case SLocal(_, _, _, init, _):
						if (init != null) checkExpr(init);
					case SAssign(t, _, v, _):
						checkExpr(t);
						checkExpr(v);
					case SExpr(e, _) | SReturn(e, _) | SThrow(e, _):
						if (e != null) checkExpr(e);
					case SBlock(b, _):
						checkStmts(b);
					case SIf(c, tb, eb, _):
						checkExpr(c);
						checkStmts(tb);
						if (eb != null) checkStmts(eb);
					case SWhile(c, b, _):
						checkExpr(c);
						checkStmts(b);
					case SDoWhile(b, c, _):
						checkStmts(b);
						checkExpr(c);
					case SForIter(_, it, b, _):
						checkExpr(it);
						checkStmts(b);
					case SForRange(_, st, en, _, b, _):
						checkExpr(st);
						checkExpr(en);
						checkStmts(b);
					case SSwitch(subj, cases, def, _):
						checkExpr(subj);
						for (cs in cases) {
							if (cs.guard != null) checkExpr(cs.guard);
							checkStmts(cs.body);
						}
						if (def != null) checkStmts(def);
					case SExt(RSLetElse(_, init, eb)):
						checkExpr(init);
						checkStmts(eb);
					case SExt(RSMatchArmBlock(_, g, b)):
						if (g != null) checkExpr(g);
						checkStmts(b);
					case SExt(RSMutAssign(t, v)):
						checkExpr(t);
						checkExpr(v);
					case SExt(RSLoop(b)):
						checkStmts(b);
					case SExt(RSExprTail(e) | RSThrowPanic(e)):
						checkExpr(e);
					case SExt(RSTryCatchPanic(tb, _, _, cb)):
						checkStmts(tb);
						checkStmts(cb);
					case SExt(RSTryCatchMultiPanic(tb, cs)):
						checkStmts(tb);
						for (c in cs) checkStmts(c.body);
					case _:
				}
			}
		}
		checkStmts(stmts);
		return ok && sawCall;
	}

	function stripBorrowCallsInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		names:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) stripBorrowCallsInStmt(s, names)];
	}

	function stripBorrowCallsInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		names:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : stripBorrowCallsInExpr(init, names), sp);
			case SAssign(t, op, v, sp):
				SAssign(stripBorrowCallsInExpr(t, names), op, stripBorrowCallsInExpr(v, names), sp);
			case SExpr(e, sp):
				SExpr(stripBorrowCallsInExpr(e, names), sp);
			case SReturn(e, sp):
				SReturn(e == null ? null : stripBorrowCallsInExpr(e, names), sp);
			case SThrow(e, sp):
				SThrow(stripBorrowCallsInExpr(e, names), sp);
			case SBlock(b, sp):
				SBlock(stripBorrowCallsInStmts(b, names), sp);
			case SIf(c, tb, eb, sp):
				SIf(stripBorrowCallsInExpr(c, names), stripBorrowCallsInStmts(tb, names), eb == null ? null : stripBorrowCallsInStmts(eb, names), sp);
			case SWhile(c, b, sp):
				SWhile(stripBorrowCallsInExpr(c, names), stripBorrowCallsInStmts(b, names), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(stripBorrowCallsInStmts(b, names), stripBorrowCallsInExpr(c, names), sp);
			case SForIter(v, it, b, sp):
				SForIter(v, stripBorrowCallsInExpr(it, names), stripBorrowCallsInStmts(b, names), sp);
			case SForRange(v, st, en, inc, b, sp):
				SForRange(v, stripBorrowCallsInExpr(st, names), stripBorrowCallsInExpr(en, names), inc, stripBorrowCallsInStmts(b, names), sp);
			case SSwitch(subj, cases, def, sp):
				SSwitch(stripBorrowCallsInExpr(subj, names), [for (cs in cases) {
					pattern: cs.pattern,
					guard: cs.guard == null ? null : stripBorrowCallsInExpr(cs.guard, names),
					body: stripBorrowCallsInStmts(cs.body, names)
				}], def == null ? null : stripBorrowCallsInStmts(def, names), sp);
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, stripBorrowCallsInExpr(init, names), stripBorrowCallsInStmts(eb, names)));
			case SExt(RSMatchArmBlock(pat, g, b)):
				SExt(RSMatchArmBlock(pat, g == null ? null : stripBorrowCallsInExpr(g, names), stripBorrowCallsInStmts(b, names)));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(stripBorrowCallsInExpr(t, names), stripBorrowCallsInExpr(v, names)));
			case SExt(RSLoop(b)):
				SExt(RSLoop(stripBorrowCallsInStmts(b, names)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(stripBorrowCallsInExpr(e, names)));
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(stripBorrowCallsInExpr(e, names)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic(stripBorrowCallsInStmts(tb, names), en, ct, stripBorrowCallsInStmts(cb, names)));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				SExt(RSTryCatchMultiPanic(stripBorrowCallsInStmts(tb, names), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: stripBorrowCallsInStmts(c.body, names)}]));
			case other:
				other;
		};
	}

	function extractFnGuardCallee(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		tail:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>
	):Null<String> {
		if (tail == null) return null;
		var isGuardTail = switch (tail.kind) {
			case ECall(TCTClosure({kind: EIdent("__fn_guard")}), _): true;
			case _: false;
		};
		if (!isGuardTail) return null;
		for (st in stmts) {
			switch (st) {
				case SLocal("__fn_guard", _, _, {kind: EExt(REBorrowCall({kind: EIdent(cn)}, _))}, _):
					return cn;
				case _:
			}
		}
		return null;
	}

	function substFnGuardArg(
		a:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		argMap:Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (a.kind) {
			case EIdent(an) if (argMap.exists(an)): argMap.get(an);
			case EExt(REClone(inner)):
				var r = substFnGuardArg(inner, argMap);
				r != inner ? CoreAst.mkExpr(EExt(REClone(r)), a.ty, a.span) : a;
			case EExt(RERef(isMut, inner)):
				var r = substFnGuardArg(inner, argMap);
				r != inner ? CoreAst.mkExpr(EExt(RERef(isMut, r)), a.ty, a.span) : a;
			case EExt(REDeref(inner)):
				var r = substFnGuardArg(inner, argMap);
				r != inner ? CoreAst.mkExpr(EExt(REDeref(r)), a.ty, a.span) : a;
			case ECall(TCTFreeFunc(fnName, tp), cArgs) if (fnName == "Some" || fnName == "Option::Some" || fnName == "Ok" || fnName == "Err"):
				var changed = false;
				var nextArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (ca in cArgs) {
					var r = substFnGuardArg(ca, argMap);
					if (r != ca) changed = true;
					nextArgs.push(r);
				}
				changed ? CoreAst.mkExpr(ECall(TCTFreeFunc(fnName, tp), nextArgs), a.ty, a.span) : a;
			case _: a;
		};
	}

	function unwrapFnGuardArgs(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		tail:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var argMap = new Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>();
		for (st in stmts) {
			switch (st) {
				case SLocal(ln, _, _, init, _) if (ln != "__fn_guard" && init != null):
					argMap.set(ln, init);
				case _:
			}
		}
		return switch (tail.kind) {
			case ECall(TCTClosure(_), args):
				[for (a in args) substFnGuardArg(a, argMap)];
			case _: [];
		};
	}

	function stripBorrowCallsInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		names:Map<String, Bool>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case EBlockExpr(ss, tail) if (extractFnGuardCallee(ss, tail) != null && names.exists(extractFnGuardCallee(ss, tail))):
				var gn = extractFnGuardCallee(ss, tail);
				var gArgs = unwrapFnGuardArgs(ss, tail);
				ECall(TCTClosure(CoreAst.mkExpr(EIdent(gn), null, e.span)), [for (a in gArgs) stripBorrowCallsInExpr(a, names)]);
			case ECall(TCTClosure({kind: EExt(REBorrowCall(idExpr, _))}), args) if (switch (idExpr.kind) { case EIdent(n): names.exists(n); case _: false; }):
				ECall(TCTClosure(idExpr), [for (a in args) stripBorrowCallsInExpr(a, names)]);
			case ECall(TCTClosure(c), args):
				ECall(TCTClosure(stripBorrowCallsInExpr(c, names)), [for (a in args) stripBorrowCallsInExpr(a, names)]);
			case ECall(TCTMethod(r, m), args):
				ECall(TCTMethod(stripBorrowCallsInExpr(r, names), m), [for (a in args) stripBorrowCallsInExpr(a, names)]);
			case ECall(t, args):
				ECall(t, [for (a in args) stripBorrowCallsInExpr(a, names)]);
			case EBinary(op, l, r):
				EBinary(op, stripBorrowCallsInExpr(l, names), stripBorrowCallsInExpr(r, names));
			case EUnary(op, x):
				EUnary(op, stripBorrowCallsInExpr(x, names));
			case ECast(x, ty, k):
				ECast(stripBorrowCallsInExpr(x, names), ty, k);
			case ECond(c, t, f):
				ECond(stripBorrowCallsInExpr(c, names), stripBorrowCallsInExpr(t, names), stripBorrowCallsInExpr(f, names));
			case EField(r, n):
				EField(stripBorrowCallsInExpr(r, names), n);
			case EIndex(r, i):
				EIndex(stripBorrowCallsInExpr(r, names), stripBorrowCallsInExpr(i, names));
			case EArrayLit(es):
				EArrayLit([for (x in es) stripBorrowCallsInExpr(x, names)]);
			case EBlockExpr(ss, tail):
				EBlockExpr(stripBorrowCallsInStmts(ss, names), tail == null ? null : stripBorrowCallsInExpr(tail, names));
			case EExt(RERef(m, x)): EExt(RERef(m, stripBorrowCallsInExpr(x, names)));
			case EExt(REDeref(x)): EExt(REDeref(stripBorrowCallsInExpr(x, names)));
			case EExt(REClone(x)): EExt(REClone(stripBorrowCallsInExpr(x, names)));
			case EExt(RETryOp(x)): EExt(RETryOp(stripBorrowCallsInExpr(x, names)));
			case EExt(RERcRefCellNew(x)): EExt(RERcRefCellNew(stripBorrowCallsInExpr(x, names)));
			case EExt(REBoxNew(x)): EExt(REBoxNew(stripBorrowCallsInExpr(x, names)));
			case EExt(REVecWithCapacity(x)): EExt(REVecWithCapacity(stripBorrowCallsInExpr(x, names)));
			case EExt(REStaticMutexSet(n, x)): EExt(REStaticMutexSet(n, stripBorrowCallsInExpr(x, names)));
			case EExt(REBorrowCall(x, m)): EExt(REBorrowCall(stripBorrowCallsInExpr(x, names), m));
			case EExt(REVecMacro(es)): EExt(REVecMacro([for (x in es) stripBorrowCallsInExpr(x, names)]));
			case EExt(RESliceLit(es)): EExt(RESliceLit([for (x in es) stripBorrowCallsInExpr(x, names)]));
			case EExt(REFormatMacro(fmt, es)): EExt(REFormatMacro(fmt, [for (x in es) stripBorrowCallsInExpr(x, names)]));
			case EExt(REPathCall(segs, es)): EExt(REPathCall(segs, [for (x in es) stripBorrowCallsInExpr(x, names)]));
			case EExt(REIfExpr(c, t, f)): EExt(REIfExpr(stripBorrowCallsInExpr(c, names), stripBorrowCallsInExpr(t, names), f == null ? null : stripBorrowCallsInExpr(f, names)));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(stripBorrowCallsInExpr(subj, names), [for (a in arms) {
					pat: a.pat,
					guard: a.guard == null ? null : stripBorrowCallsInExpr(a.guard, names),
					value: stripBorrowCallsInExpr(a.value, names)
				}]));
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(stripBorrowCallsInExpr(subj, names), [for (a in arms) {
					enumName: a.enumName,
					variantName: a.variantName,
					fields: a.fields,
					isWildcard: a.isWildcard,
					value: stripBorrowCallsInExpr(a.value, names)
				}]));
			case EExt(REStructLit(tn, fs, sp)):
				EExt(REStructLit(tn, [for (f in fs) {name: f.name, value: stripBorrowCallsInExpr(f.value, names)}], sp == null ? null : stripBorrowCallsInExpr(sp, names)));
			case EExt(REMoveClosure(ps, rt, b)):
				var inner = cloneBoolMap(names);
				for (p in ps) inner.remove(p.name);
				EExt(REMoveClosure(ps, rt, stripBorrowCallsInStmts(b, inner)));
			case EExt(REBorrowClosure(ps, rt, b)):
				var inner = cloneBoolMap(names);
				for (p in ps) inner.remove(p.name);
				EExt(REBorrowClosure(ps, rt, stripBorrowCallsInStmts(b, inner)));
			case EExt(REBlockUnit(b)): EExt(REBlockUnit(stripBorrowCallsInStmts(b, names)));
			case EExt(REUnsafe(b)): EExt(REUnsafe(stripBorrowCallsInStmts(b, names)));
			case other: other;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}

	function rewriteRecClosuresInFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls = [for (d in file.decls) rewriteRecClosuresInDecl(d, "")];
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

	function rewriteRecClosuresInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		ownerType:String
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DFunc(fn):
				DFunc(rewriteRecClosuresInFunc(fn, ownerType));
			case DClass(c):
				var nm = [for (m in c.methods) rewriteRecClosuresInFunc(m, c.name)];
				var nsm = [for (sm in c.staticMethods) rewriteRecClosuresInFunc(sm, c.name)];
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
					ctor: c.ctor != null ? rewriteRecClosuresInFunc(c.ctor, c.name) : null,
					fields: c.fields,
					methods: nm,
					statics: c.statics,
					staticMethods: nsm,
					span: c.span
				});
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteRecClosuresInDecl(inner, ownerType)));
			case DExt(RDImplBlock(typeName, tps, methods, consts)):
				DExt(RDImplBlock(typeName, tps, [for (m in methods) rewriteRecClosuresInFunc(m, typeName)], consts));
			case DExt(RDTraitImpl(traitName, typeName, tps, methods)):
				DExt(RDTraitImpl(traitName, typeName, tps, [for (m in methods) rewriteRecClosuresInFunc(m, typeName)]));
			case other:
				other;
		};
	}

	function rewriteRecClosuresInFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		ownerType:String
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var localTypes = new Map<String, TType<RustTyExt>>();
		for (p in fn.params) {
			if (p.ty != null) localTypes.set(p.name, p.ty);
		}
		if (ownerType != "" && !fn.isStatic) {
			var selfTy = TTyNamed(null, ownerType, []);
			localTypes.set("self", TTyExt(RTRef(true, null, selfTy)));
		}
		var recFns = new Map<String, RecFnInfo>();
		var newBody = rewriteStmts(fn.body, localTypes, recFns, false);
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

	function getUpgradedCallbackIdxs(target:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>):Null<Array<Int>> {
		return switch (target) {
			case TCTStaticMethod(owner, name):
				var k = owner + "::" + name;
				if (upgradedCallbacks.exists(k)) upgradedCallbacks.get(k)
				else null;
			case TCTMethod(_, name):
				if (upgradedMethodCallbacks.exists(name)) upgradedMethodCallbacks.get(name)
				else {
					var sk = RustImports.toSnakeCase(name);
					if (upgradedMethodCallbacks.exists(sk)) upgradedMethodCallbacks.get(sk)
					else if (upgradedCallbacks.exists(name)) upgradedCallbacks.get(name)
					else null;
				}
			case TCTFreeFunc(name, _):
				if (upgradedCallbacks.exists(name)) upgradedCallbacks.get(name) else null;
			case _: null;
		};
	}

	function getUpgradedCallbackFnTy(target:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>, argIdx:Int):Null<TType<RustTyExt>> {
		var m:Null<Map<Int, TType<RustTyExt>>> = switch (target) {
			case TCTStaticMethod(owner, name):
				var k = owner + "::" + name;
				if (upgradedCallbackFnTys.exists(k)) upgradedCallbackFnTys.get(k)
				else null;
			case TCTMethod(_, name):
				if (upgradedCallbackFnTys.exists(name)) upgradedCallbackFnTys.get(name)
				else {
					var sk = RustImports.toSnakeCase(name);
					if (upgradedCallbackFnTys.exists(sk)) upgradedCallbackFnTys.get(sk) else null;
				}
			case TCTFreeFunc(name, _):
				if (upgradedCallbackFnTys.exists(name)) upgradedCallbackFnTys.get(name) else null;
			case _: null;
		};
		return m != null ? m.get(argIdx) : null;
	}

	function dynFnFirstParamIsNonNull(fnTy:Null<TType<RustTyExt>>):Bool {
		if (fnTy == null) return false;
		return switch (fnTy) {
			case TTyNamed(_, n, _) if (StringTools.startsWith(n, "dyn FnMut(")):
				var open = n.indexOf("(");
				var close = n.indexOf(")");
				if (open < 0 || close <= open + 1) return false;
				var inner = StringTools.trim(n.substr(open + 1, close - open - 1));
				var first = inner.split(",")[0];
				first != null && !StringTools.startsWith(StringTools.trim(first), "Option<");
			case _: false;
		};
	}

	function isAlreadyOptionExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		if (e.ty != null) {
			switch (e.ty) {
				case TTyNullable(_): return true;
				case _:
			}
		}
		return switch (e.kind) {
			case ELit(TLNull): true;
			case ECall(TCTFreeFunc("Some" | "Option::Some" | "None" | "Option::None", _), _): true;
			case EExt(REClone(inner)): isAlreadyOptionExpr(inner);
			case _: false;
		};
	}

	function coerceRecCallArgs(
		rArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		info:RecFnInfo
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (i in 0...rArgs.length) {
			var a = rArgs[i];
			if (i < info.origParamCount && info.origParamTys[i] != null) {
				switch (info.origParamTys[i]) {
					case TTyNullable(_) if (!isAlreadyOptionExpr(a)):
						out.push(CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [a]), info.origParamTys[i], a.span));
						continue;
					case _:
				}
			}
			out.push(a);
		}
		return out;
	}

	function unwrapClosureInit(init:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<{
		params:Array<TParam<RustTyExt>>,
		retTy:Null<TType<RustTyExt>>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	}> {
		if (init == null) return null;
		var cur = switch (init.kind) {
			case EExt(RERcRefCellNew(inner)): inner;
			case EExt(REMoveClosure(_, _, _) | REBorrowClosure(_, _, _)): init;
			case _: return null;
		};
		while (true) {
			switch (cur.kind) {
				case EBlockExpr(stmts, tail) if (tail != null):
					var allClones = true;
					for (st in stmts) {
						switch (st) {
							case SLocal(_, _, _, i, _) if (i != null):
								switch (i.kind) {
									case EExt(REClone(_)):
									case EExt(REPathCall(segs, _)) if (segs.length > 0 && segs[segs.length - 1] == "clone"):
									case ECall(TCTStaticMethod(_, "clone"), _):
									case ECall(TCTMethod(_, "clone"), _):
									case EIdent(_):
									case _: allClones = false;
								}
							case _: allClones = false;
						}
					}
					if (!allClones) return null;
					cur = tail;
				case EExt(REMoveClosure(ps, rt, b)) | EExt(REBorrowClosure(ps, rt, b)):
					return {params: ps, retTy: rt, body: b};
				case _:
					return null;
			}
		}
	}

	function isCopyTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSBool | TSChar | TSUnit | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
			case TTyExt(RTRef(false, _, _)): true;
			case _: false;
		};
	}

	function isRcRefCellTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRcRefCell(_)): true;
			case _: false;
		};
	}

	function buildCapInfo(
		name:String,
		outerTy:TType<RustTyExt>,
		insideRecFn:Bool
	):RecCapInfo {
		var paramName = name == "self" ? "__self_cap" : name;
		if (isRcRefCellTy(outerTy)) {
			return {
				outerName: name,
				paramName: paramName,
				outerTy: outerTy,
				paramTy: TTyExt(RTRef(false, null, outerTy)),
				isMut: false,
				passMode: insideRecFn ? 0 : 1
			};
		}
		return switch (outerTy) {
			case TTyExt(RTRef(true, _, _)):
				{
					outerName: name,
					paramName: paramName,
					outerTy: outerTy,
					paramTy: outerTy,
					isMut: false,
					passMode: insideRecFn ? 0 : 3
				};
			case TTyExt(RTRef(false, _, _)):
				{
					outerName: name,
					paramName: paramName,
					outerTy: outerTy,
					paramTy: outerTy,
					isMut: false,
					passMode: 0
				};
			case _:
				if (isCopyTy(outerTy)) {
					{
						outerName: name,
						paramName: paramName,
						outerTy: outerTy,
						paramTy: outerTy,
						isMut: false,
						passMode: 0
					};
				} else {
					{
						outerName: name,
						paramName: paramName,
						outerTy: outerTy,
						paramTy: outerTy,
						isMut: false,
						passMode: insideRecFn ? 0 : 4
					};
				}
		};
	}

	function makeCapArgExpr(
		cap:RecCapInfo,
		span:IrSpan,
		insideRecFn:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var baseName = insideRecFn ? cap.paramName : cap.outerName;
		var id = CoreAst.mkExpr(EIdent(baseName), cap.outerTy, span);
		if (insideRecFn) {
			// Already at the parameter's exact type (reborrow if &mut, clone if non-Copy value).
			return switch (cap.paramTy) {
				case TTyExt(RTRef(true, _, inner)):
					CoreAst.mkExpr(EExt(RERef(true, CoreAst.mkExpr(EExt(REDeref(id)), inner, span))), cap.paramTy, span);
				case TTyExt(RTRef(false, _, _)):
					id;
				case _ if (isCopyTy(cap.paramTy)):
					id;
				case _:
					CoreAst.mkExpr(EExt(REClone(id)), cap.paramTy, span);
			};
		}
		return switch (cap.passMode) {
			case 1: CoreAst.mkExpr(EExt(RERef(false, id)), cap.paramTy, span);
			case 2: CoreAst.mkExpr(EExt(RERef(true, id)), cap.paramTy, span);
			case 3:
				var inner = switch (cap.outerTy) {
					case TTyExt(RTRef(_, _, i)): i;
					case _: cap.outerTy;
				};
				CoreAst.mkExpr(EExt(RERef(true, CoreAst.mkExpr(EExt(REDeref(id)), inner, span))), cap.paramTy, span);
			case 4: CoreAst.mkExpr(EExt(REClone(id)), cap.paramTy, span);
			case _: id;
		};
	}

	function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		localTypes:Map<String, TType<RustTyExt>>,
		recFns:Map<String, RecFnInfo>,
		insideRecFn:Bool
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var closureBodies = new Map<String, Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>>();
		var forceRec = new Map<String, Bool>();
		for (s in stmts) {
			switch (s) {
				case SLocal(name, _, _, init, _):
					var cl = unwrapClosureInit(init);
					if (cl != null) {
						closureBodies.set(name, cl.body);
						if (!StringTools.startsWith(name, "__arg") && stmtsMentionIdent(cl.body, name)) {
							forceRec.set(name, true);
						}
					}
				case _:
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (rn in forceRec.keys()) {
				var body = closureBodies.get(rn);
				if (body == null) continue;
				var refs = new Map<String, Bool>();
				collectIdentsInStmts(body, refs);
				for (refName in refs.keys()) {
					if (closureBodies.exists(refName) && !forceRec.exists(refName)) {
						forceRec.set(refName, true);
						changed = true;
					}
				}
			}
		}
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			out.push(rewriteStmt(s, localTypes, recFns, insideRecFn, forceRec));
		}
		return out;
	}

	function rewriteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		localTypes:Map<String, TType<RustTyExt>>,
		recFns:Map<String, RecFnInfo>,
		insideRecFn:Bool,
		?forceRec:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(name, ty, m, init, sp):
				var cl = unwrapClosureInit(init);
				var isForcedRec = forceRec != null && forceRec.exists(name);
				if (cl != null && (isForcedRec || (!StringTools.startsWith(name, "__arg") && stmtsMentionIdent(cl.body, name)))) {
					// Collect free outer variables referenced by the closure body.
					var refs = new Map<String, Bool>();
					collectIdentsInStmts(cl.body, refs);
					refs.remove(name);
					for (p in cl.params) refs.remove(p.name);
					var decls = new Map<String, Bool>();
					collectDeclaredInStmts(cl.body, decls);
					for (dn in decls.keys()) refs.remove(dn);
					// Transitively include captures of any sibling recFn called inside.
					var extraRefs = new Map<String, Bool>();
					for (rn in refs.keys()) {
						if (recFns.exists(rn)) {
							var sib = recFns.get(rn);
							for (sc in sib.caps) {
								extraRefs.set(sc.outerName, true);
							}
						}
					}
					for (er in extraRefs.keys()) refs.set(er, true);
					// Build deterministic sorted capture list from available localTypes.
					var capNames:Array<String> = [];
					for (rn in refs.keys()) {
						if (localTypes.exists(rn) && !recFns.exists(rn)) {
							capNames.push(rn);
						}
					}
					capNames.sort((a, b) -> a < b ? -1 : (a > b ? 1 : 0));
					var caps:Array<RecCapInfo> = [for (cn in capNames) buildCapInfo(cn, localTypes.get(cn), insideRecFn)];
					var info:RecFnInfo = {
						name: name,
						origParamCount: cl.params.length,
						origParamTys: [for (p in cl.params) p.ty],
						caps: caps,
						retTy: cl.retTy
					};
					var innerRecFns = cloneRecMap(recFns);
					innerRecFns.set(name, info);
					var innerTypes = cloneTyMap(localTypes);
					for (p in cl.params) {
						if (p.ty != null) innerTypes.set(p.name, p.ty);
					}
					for (c in caps) {
						innerTypes.set(c.paramName, c.paramTy);
					}
					var needsSelfRename = false;
					for (c in caps) {
						if (c.outerName == "self") needsSelfRename = true;
					}
					var bodyRaw = needsSelfRename ? renameSelfInStmts(cl.body, "__self_cap") : cl.body;
					var rewrittenBody = rewriteStmts(bodyRaw, innerTypes, innerRecFns, true);
					var fullParams:Array<TParam<RustTyExt>> = [for (p in cl.params) p];
					for (c in caps) {
						var isRefParam = switch (c.paramTy) {
							case TTyExt(RTRef(_, _, _)): true;
							case _: false;
						};
						var needMut = c.isMut || (!isRefParam && stmtsMutBorrowIdent(rewrittenBody, c.paramName));
						fullParams.push({
							name: c.paramName,
							label: null,
							ty: c.paramTy,
							isMutable: needMut,
							isOptional: false,
							isInout: false,
							span: sp
						});
					}
					recFns.set(name, info);
					return SExt(RSRecFn(name, fullParams, cl.retTy, rewrittenBody));
				}
				var rInit = init == null ? null : rewriteExpr(init, localTypes, recFns, insideRecFn);
				var effTy = ty != null ? ty : (rInit != null ? rInit.ty : null);
				if (effTy != null) localTypes.set(name, effTy);
				SLocal(name, ty, m, rInit, sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteExpr(t, localTypes, recFns, insideRecFn), op, rewriteExpr(v, localTypes, recFns, insideRecFn), sp);
			case SExpr(e, sp):
				SExpr(rewriteExpr(e, localTypes, recFns, insideRecFn), sp);
			case SReturn(e, sp):
				SReturn(e == null ? null : rewriteExpr(e, localTypes, recFns, insideRecFn), sp);
			case SThrow(e, sp):
				SThrow(rewriteExpr(e, localTypes, recFns, insideRecFn), sp);
			case SBlock(b, sp):
				SBlock(rewriteStmts(b, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn), sp);
			case SIf(c, tb, eb, sp):
				SIf(
					rewriteExpr(c, localTypes, recFns, insideRecFn),
					rewriteStmts(tb, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn),
					eb == null ? null : rewriteStmts(eb, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn),
					sp
				);
			case SWhile(c, b, sp):
				SWhile(rewriteExpr(c, localTypes, recFns, insideRecFn), rewriteStmts(b, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(rewriteStmts(b, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn), rewriteExpr(c, localTypes, recFns, insideRecFn), sp);
			case SForIter(v, it, b, sp):
				var rit = rewriteExpr(it, localTypes, recFns, insideRecFn);
				var innerTy = cloneTyMap(localTypes);
				SForIter(v, rit, rewriteStmts(b, innerTy, cloneRecMap(recFns), insideRecFn), sp);
			case SForRange(v, st, en, inc, b, sp):
				var innerTy = cloneTyMap(localTypes);
				innerTy.set(v, TTyScalar(TSInt32));
				SForRange(v, rewriteExpr(st, localTypes, recFns, insideRecFn), rewriteExpr(en, localTypes, recFns, insideRecFn), inc, rewriteStmts(b, innerTy, cloneRecMap(recFns), insideRecFn), sp);
			case SSwitch(subj, cases, def, sp):
				SSwitch(
					rewriteExpr(subj, localTypes, recFns, insideRecFn),
					[for (cs in cases) {
						pattern: cs.pattern,
						guard: cs.guard == null ? null : rewriteExpr(cs.guard, localTypes, recFns, insideRecFn),
						body: rewriteStmts(cs.body, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn)
					}],
					def == null ? null : rewriteStmts(def, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn),
					sp
				);
			case SExt(RSLetElse(pat, init, eb)):
				var rInit = rewriteExpr(init, localTypes, recFns, insideRecFn);
				var rEb = rewriteStmts(eb, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn);
				SExt(RSLetElse(pat, rInit, rEb));
			case SExt(RSMatchArmBlock(pat, g, b)):
				SExt(RSMatchArmBlock(pat, g == null ? null : rewriteExpr(g, localTypes, recFns, insideRecFn), rewriteStmts(b, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn)));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(rewriteExpr(t, localTypes, recFns, insideRecFn), rewriteExpr(v, localTypes, recFns, insideRecFn)));
			case SExt(RSLoop(b)):
				SExt(RSLoop(rewriteStmts(b, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, localTypes, recFns, insideRecFn)));
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(rewriteExpr(e, localTypes, recFns, insideRecFn)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic(rewriteStmts(tb, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn), en, ct, rewriteStmts(cb, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn)));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				SExt(RSTryCatchMultiPanic(
					rewriteStmts(tb, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn),
					[for (c in cs) {errName: c.errName, catchType: c.catchType, body: rewriteStmts(c.body, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn)}]
				));
			case other:
				other;
		};
	}

	function extractRecFnIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, recFns:Map<String, RecFnInfo>):Null<String> {
		return switch (e.kind) {
			case EIdent(n) if (recFns.exists(n)): n;
			case EExt(REClone({kind: EIdent(n)})) if (recFns.exists(n)): n;
			case EExt(REBorrowCall({kind: EIdent(n)}, _)) if (recFns.exists(n)): n;
			case _: null;
		};
	}

	function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		localTypes:Map<String, TType<RustTyExt>>,
		recFns:Map<String, RecFnInfo>,
		insideRecFn:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case ECall(target, args):
				// Direct call to a lowered recursive local fn.
				var directRecName:Null<String> = switch (target) {
					case TCTClosure(c): extractRecFnIdent(c, recFns);
					case TCTFreeFunc(n, _) if (recFns.exists(n)): n;
					case _: null;
				};
				if (directRecName != null) {
					var info = recFns.get(directRecName);
					var rArgs = coerceRecCallArgs([for (a in args) rewriteExpr(a, localTypes, recFns, insideRecFn)], info);
					for (c in info.caps) {
						rArgs.push(makeCapArgExpr(c, e.span, insideRecFn));
					}
					return CoreAst.mkExpr(ECall(TCTFreeFunc(directRecName, null), rArgs), e.ty, e.span);
				}
				var upgradedIdxs = getUpgradedCallbackIdxs(target);
				var rArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (i in 0...args.length) {
					var a = args[i];
					if (upgradedIdxs != null && upgradedIdxs.indexOf(i) >= 0) {
						var rn = extractRecFnIdent(a, recFns);
						if (rn != null) {
							var info = recFns.get(rn);
							var cbFnTy = getUpgradedCallbackFnTy(target, i);
							var wrapFirstNonNull = dynFnFirstParamIsNonNull(cbFnTy);
							var synthParams:Array<TParam<RustTyExt>> = [];
							var callArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
							for (pi in 0...info.origParamCount) {
								var pn = "__rc" + pi;
								var pTy = info.origParamTys[pi];
								var unwrappedParamTy:Null<TType<RustTyExt>> = (pi == 0 && wrapFirstNonNull) ? switch (pTy) {
									case TTyNullable(inner): inner;
									case _: null;
								} : null;
								if (unwrappedParamTy != null) {
									synthParams.push({
										name: pn,
										label: null,
										ty: unwrappedParamTy,
										isMutable: false,
										isOptional: false,
										isInout: false,
										span: e.span
									});
									var idExpr = CoreAst.mkExpr(EIdent(pn), unwrappedParamTy, e.span);
									callArgs.push(CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [idExpr]), pTy, e.span));
								} else {
									synthParams.push({
										name: pn,
										label: null,
										ty: pTy,
										isMutable: false,
										isOptional: false,
										isInout: false,
										span: e.span
									});
									callArgs.push(CoreAst.mkExpr(EIdent(pn), pTy, e.span));
								}
							}
							for (c in info.caps) {
								callArgs.push(makeCapArgExpr(c, e.span, insideRecFn));
							}
							var callExpr = CoreAst.mkExpr(ECall(TCTFreeFunc(rn, null), callArgs), info.retTy, e.span);
							var clo = CoreAst.mkExpr(EExt(REBorrowClosure(synthParams, info.retTy, [SExt(RSExprTail(callExpr))])), null, e.span);
							rArgs.push(CoreAst.mkExpr(EExt(RERef(true, clo)), null, e.span));
							continue;
						}
						switch (a.kind) {
							case EExt(RERcRefCellNew(inner)):
								var rInner = rewriteExpr(inner, localTypes, recFns, insideRecFn);
								rArgs.push(CoreAst.mkExpr(EExt(RERef(true, rInner)), null, a.span));
								continue;
							case _:
								var baseArg = switch (a.kind) {
									case EExt(REClone(inner)): inner;
									case _: a;
								};
								var idTy = switch (baseArg.kind) {
									case EIdent(id) if (localTypes.exists(id)): localTypes.get(id);
									case _: null;
								};
								var argTy = idTy != null ? idTy : baseArg.ty;
								if (isRcRefCellTy(argTy) || (switch (argTy) { case TTyExt(RTRef(_, _, inner)): isRcRefCellTy(inner); case _: false; })) {
									var rBase = rewriteExpr(baseArg, localTypes, recFns, insideRecFn);
									var borrowMut = CoreAst.mkExpr(EExt(REBorrowCall(rBase, true)), null, a.span);
									var derefExpr = CoreAst.mkExpr(EExt(REDeref(borrowMut)), null, a.span);
									rArgs.push(CoreAst.mkExpr(EExt(RERef(true, derefExpr)), null, a.span));
									continue;
								}
						}
					}
					rArgs.push(rewriteExpr(a, localTypes, recFns, insideRecFn));
				}
				var rTarget = switch (target) {
					case TCTMethod(r, m): TCTMethod(rewriteExpr(r, localTypes, recFns, insideRecFn), m);
					case TCTClosure(c): TCTClosure(rewriteExpr(c, localTypes, recFns, insideRecFn));
					case other: other;
				};
				ECall(rTarget, rArgs);
			case EBinary(op, l, r):
				EBinary(op, rewriteExpr(l, localTypes, recFns, insideRecFn), rewriteExpr(r, localTypes, recFns, insideRecFn));
			case EUnary(op, x):
				EUnary(op, rewriteExpr(x, localTypes, recFns, insideRecFn));
			case ECast(x, ty, k):
				ECast(rewriteExpr(x, localTypes, recFns, insideRecFn), ty, k);
			case ECond(c, t, f):
				ECond(rewriteExpr(c, localTypes, recFns, insideRecFn), rewriteExpr(t, localTypes, recFns, insideRecFn), rewriteExpr(f, localTypes, recFns, insideRecFn));
			case EField(r, n):
				EField(rewriteExpr(r, localTypes, recFns, insideRecFn), n);
			case EIndex(r, i):
				EIndex(rewriteExpr(r, localTypes, recFns, insideRecFn), rewriteExpr(i, localTypes, recFns, insideRecFn));
			case EArrayLit(es):
				EArrayLit([for (x in es) rewriteExpr(x, localTypes, recFns, insideRecFn)]);
			case EBlockExpr(ss, tail):
				var gn = extractFnGuardCallee(ss, tail);
				if (gn != null && recFns.exists(gn)) {
					var info = recFns.get(gn);
					var gArgs = unwrapFnGuardArgs(ss, tail);
					var rArgs = coerceRecCallArgs([for (a in gArgs) rewriteExpr(a, localTypes, recFns, insideRecFn)], info);
					for (c in info.caps) {
						rArgs.push(makeCapArgExpr(c, e.span, insideRecFn));
					}
					return CoreAst.mkExpr(ECall(TCTFreeFunc(gn, null), rArgs), e.ty, e.span);
				}
				var innerTy = cloneTyMap(localTypes);
				var innerRec = cloneRecMap(recFns);
				var rSs = rewriteStmts(ss, innerTy, innerRec, insideRecFn);
				EBlockExpr(rSs, tail == null ? null : rewriteExpr(tail, innerTy, innerRec, insideRecFn));
			case EExt(RERef(m, x)): EExt(RERef(m, rewriteExpr(x, localTypes, recFns, insideRecFn)));
			case EExt(REDeref(x)): EExt(REDeref(rewriteExpr(x, localTypes, recFns, insideRecFn)));
			case EExt(REClone(x)): EExt(REClone(rewriteExpr(x, localTypes, recFns, insideRecFn)));
			case EExt(RETryOp(x)): EExt(RETryOp(rewriteExpr(x, localTypes, recFns, insideRecFn)));
			case EExt(RERcRefCellNew(x)): EExt(RERcRefCellNew(rewriteExpr(x, localTypes, recFns, insideRecFn)));
			case EExt(REBoxNew(x)): EExt(REBoxNew(rewriteExpr(x, localTypes, recFns, insideRecFn)));
			case EExt(REVecWithCapacity(x)): EExt(REVecWithCapacity(rewriteExpr(x, localTypes, recFns, insideRecFn)));
			case EExt(REStaticMutexSet(n, x)): EExt(REStaticMutexSet(n, rewriteExpr(x, localTypes, recFns, insideRecFn)));
			case EExt(REBorrowCall(x, m)): EExt(REBorrowCall(rewriteExpr(x, localTypes, recFns, insideRecFn), m));
			case EExt(REVecMacro(es)): EExt(REVecMacro([for (x in es) rewriteExpr(x, localTypes, recFns, insideRecFn)]));
			case EExt(RESliceLit(es)): EExt(RESliceLit([for (x in es) rewriteExpr(x, localTypes, recFns, insideRecFn)]));
			case EExt(REFormatMacro(fmt, es)): EExt(REFormatMacro(fmt, [for (x in es) rewriteExpr(x, localTypes, recFns, insideRecFn)]));
			case EExt(REPathCall(segs, es)): EExt(REPathCall(segs, [for (x in es) rewriteExpr(x, localTypes, recFns, insideRecFn)]));
			case EExt(REIfExpr(c, t, f)): EExt(REIfExpr(rewriteExpr(c, localTypes, recFns, insideRecFn), rewriteExpr(t, localTypes, recFns, insideRecFn), f == null ? null : rewriteExpr(f, localTypes, recFns, insideRecFn)));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(rewriteExpr(subj, localTypes, recFns, insideRecFn), [for (a in arms) {
					pat: a.pat,
					guard: a.guard == null ? null : rewriteExpr(a.guard, localTypes, recFns, insideRecFn),
					value: rewriteExpr(a.value, localTypes, recFns, insideRecFn)
				}]));
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(rewriteExpr(subj, localTypes, recFns, insideRecFn), [for (a in arms) {
					enumName: a.enumName,
					variantName: a.variantName,
					fields: a.fields,
					isWildcard: a.isWildcard,
					value: rewriteExpr(a.value, localTypes, recFns, insideRecFn)
				}]));
			case EExt(REStructLit(tn, fs, sp)):
				EExt(REStructLit(tn, [for (f in fs) {name: f.name, value: rewriteExpr(f.value, localTypes, recFns, insideRecFn)}], sp == null ? null : rewriteExpr(sp, localTypes, recFns, insideRecFn)));
			case EExt(REMoveClosure(ps, rt, b)):
				var innerTy = cloneTyMap(localTypes);
				for (p in ps) if (p.ty != null) innerTy.set(p.name, p.ty);
				EExt(REMoveClosure(ps, rt, rewriteStmts(b, innerTy, cloneRecMap(recFns), insideRecFn)));
			case EExt(REBorrowClosure(ps, rt, b)):
				var innerTy = cloneTyMap(localTypes);
				for (p in ps) if (p.ty != null) innerTy.set(p.name, p.ty);
				EExt(REBorrowClosure(ps, rt, rewriteStmts(b, innerTy, cloneRecMap(recFns), insideRecFn)));
			case EExt(REBlockUnit(b)): EExt(REBlockUnit(rewriteStmts(b, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn)));
			case EExt(REUnsafe(b)): EExt(REUnsafe(rewriteStmts(b, cloneTyMap(localTypes), cloneRecMap(recFns), insideRecFn)));
			case other: other;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}

	function renameSelfInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		target:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) renameSelfInStmt(s, target)];
	}

	function renameSelfInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		target:String
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : renameSelfInExpr(init, target), sp);
			case SAssign(t, op, v, sp):
				SAssign(renameSelfInExpr(t, target), op, renameSelfInExpr(v, target), sp);
			case SExpr(e, sp): SExpr(renameSelfInExpr(e, target), sp);
			case SReturn(e, sp): SReturn(e == null ? null : renameSelfInExpr(e, target), sp);
			case SThrow(e, sp): SThrow(renameSelfInExpr(e, target), sp);
			case SBlock(b, sp): SBlock(renameSelfInStmts(b, target), sp);
			case SIf(c, tb, eb, sp): SIf(renameSelfInExpr(c, target), renameSelfInStmts(tb, target), eb == null ? null : renameSelfInStmts(eb, target), sp);
			case SWhile(c, b, sp): SWhile(renameSelfInExpr(c, target), renameSelfInStmts(b, target), sp);
			case SDoWhile(b, c, sp): SDoWhile(renameSelfInStmts(b, target), renameSelfInExpr(c, target), sp);
			case SForIter(v, it, b, sp): SForIter(v, renameSelfInExpr(it, target), renameSelfInStmts(b, target), sp);
			case SForRange(v, st, en, inc, b, sp): SForRange(v, renameSelfInExpr(st, target), renameSelfInExpr(en, target), inc, renameSelfInStmts(b, target), sp);
			case SSwitch(subj, cases, def, sp):
				SSwitch(renameSelfInExpr(subj, target), [for (cs in cases) {
					pattern: cs.pattern,
					guard: cs.guard == null ? null : renameSelfInExpr(cs.guard, target),
					body: renameSelfInStmts(cs.body, target)
				}], def == null ? null : renameSelfInStmts(def, target), sp);
			case SExt(RSLetElse(pat, init, eb)): SExt(RSLetElse(pat, renameSelfInExpr(init, target), renameSelfInStmts(eb, target)));
			case SExt(RSMatchArmBlock(pat, g, b)): SExt(RSMatchArmBlock(pat, g == null ? null : renameSelfInExpr(g, target), renameSelfInStmts(b, target)));
			case SExt(RSMutAssign(t, v)): SExt(RSMutAssign(renameSelfInExpr(t, target), renameSelfInExpr(v, target)));
			case SExt(RSLoop(b)): SExt(RSLoop(renameSelfInStmts(b, target)));
			case SExt(RSExprTail(e)): SExt(RSExprTail(renameSelfInExpr(e, target)));
			case SExt(RSThrowPanic(e)): SExt(RSThrowPanic(renameSelfInExpr(e, target)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)): SExt(RSTryCatchPanic(renameSelfInStmts(tb, target), en, ct, renameSelfInStmts(cb, target)));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				SExt(RSTryCatchMultiPanic(renameSelfInStmts(tb, target), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: renameSelfInStmts(c.body, target)}]));
			case SExt(RSRecFn(rn, ps, rt, b)):
				SExt(RSRecFn(rn, ps, rt, renameSelfInStmts(b, target)));
			case other: other;
		};
	}

	function renameSelfInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		target:String
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case EIdent("self"): EIdent(target);
			case ECall(TCTMethod(r, m), args): ECall(TCTMethod(renameSelfInExpr(r, target), m), [for (a in args) renameSelfInExpr(a, target)]);
			case ECall(TCTClosure(c), args): ECall(TCTClosure(renameSelfInExpr(c, target)), [for (a in args) renameSelfInExpr(a, target)]);
			case ECall(t, args): ECall(t, [for (a in args) renameSelfInExpr(a, target)]);
			case EBinary(op, l, r): EBinary(op, renameSelfInExpr(l, target), renameSelfInExpr(r, target));
			case EUnary(op, x): EUnary(op, renameSelfInExpr(x, target));
			case ECast(x, ty, k): ECast(renameSelfInExpr(x, target), ty, k);
			case ECond(c, t, f): ECond(renameSelfInExpr(c, target), renameSelfInExpr(t, target), renameSelfInExpr(f, target));
			case EField(r, n): EField(renameSelfInExpr(r, target), n);
			case EIndex(r, i): EIndex(renameSelfInExpr(r, target), renameSelfInExpr(i, target));
			case EArrayLit(es): EArrayLit([for (x in es) renameSelfInExpr(x, target)]);
			case EBlockExpr(ss, tail): EBlockExpr(renameSelfInStmts(ss, target), tail == null ? null : renameSelfInExpr(tail, target));
			case EExt(RERef(m, x)): EExt(RERef(m, renameSelfInExpr(x, target)));
			case EExt(REDeref(x)): EExt(REDeref(renameSelfInExpr(x, target)));
			case EExt(REClone(x)): EExt(REClone(renameSelfInExpr(x, target)));
			case EExt(RETryOp(x)): EExt(RETryOp(renameSelfInExpr(x, target)));
			case EExt(RERcRefCellNew(x)): EExt(RERcRefCellNew(renameSelfInExpr(x, target)));
			case EExt(REBoxNew(x)): EExt(REBoxNew(renameSelfInExpr(x, target)));
			case EExt(REVecWithCapacity(x)): EExt(REVecWithCapacity(renameSelfInExpr(x, target)));
			case EExt(REStaticMutexSet(n, x)): EExt(REStaticMutexSet(n, renameSelfInExpr(x, target)));
			case EExt(REBorrowCall(x, m)): EExt(REBorrowCall(renameSelfInExpr(x, target), m));
			case EExt(REVecMacro(es)): EExt(REVecMacro([for (x in es) renameSelfInExpr(x, target)]));
			case EExt(RESliceLit(es)): EExt(RESliceLit([for (x in es) renameSelfInExpr(x, target)]));
			case EExt(REFormatMacro(fmt, es)): EExt(REFormatMacro(fmt, [for (x in es) renameSelfInExpr(x, target)]));
			case EExt(REPathCall(segs, es)): EExt(REPathCall(segs, [for (x in es) renameSelfInExpr(x, target)]));
			case EExt(REIfExpr(c, t, f)): EExt(REIfExpr(renameSelfInExpr(c, target), renameSelfInExpr(t, target), f == null ? null : renameSelfInExpr(f, target)));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(renameSelfInExpr(subj, target), [for (a in arms) {
					pat: a.pat,
					guard: a.guard == null ? null : renameSelfInExpr(a.guard, target),
					value: renameSelfInExpr(a.value, target)
				}]));
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(renameSelfInExpr(subj, target), [for (a in arms) {
					enumName: a.enumName,
					variantName: a.variantName,
					fields: a.fields,
					isWildcard: a.isWildcard,
					value: renameSelfInExpr(a.value, target)
				}]));
			case EExt(REStructLit(tn, fs, sp)):
				EExt(REStructLit(tn, [for (f in fs) {name: f.name, value: renameSelfInExpr(f.value, target)}], sp == null ? null : renameSelfInExpr(sp, target)));
			case EExt(REMoveClosure(ps, rt, b)): EExt(REMoveClosure(ps, rt, renameSelfInStmts(b, target)));
			case EExt(REBorrowClosure(ps, rt, b)): EExt(REBorrowClosure(ps, rt, renameSelfInStmts(b, target)));
			case EExt(REBlockUnit(b)): EExt(REBlockUnit(renameSelfInStmts(b, target)));
			case EExt(REUnsafe(b)): EExt(REUnsafe(renameSelfInStmts(b, target)));
			case other: other;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}

	function stmtsMentionIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		var m = new Map<String, Bool>();
		collectIdentsInStmts(stmts, m);
		return m.exists(name);
	}

	function collectIdentsInStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, out:Map<String, Bool>):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _): if (init != null) collectIdentsInExpr(init, out);
				case SAssign(t, _, v, _): collectIdentsInExpr(t, out); collectIdentsInExpr(v, out);
				case SExpr(e, _) | SReturn(e, _) | SThrow(e, _): if (e != null) collectIdentsInExpr(e, out);
				case SBlock(b, _): collectIdentsInStmts(b, out);
				case SIf(c, tb, eb, _): collectIdentsInExpr(c, out); collectIdentsInStmts(tb, out); if (eb != null) collectIdentsInStmts(eb, out);
				case SWhile(c, b, _): collectIdentsInExpr(c, out); collectIdentsInStmts(b, out);
				case SDoWhile(b, c, _): collectIdentsInStmts(b, out); collectIdentsInExpr(c, out);
				case SForIter(_, it, b, _): collectIdentsInExpr(it, out); collectIdentsInStmts(b, out);
				case SForRange(_, st, en, _, b, _): collectIdentsInExpr(st, out); collectIdentsInExpr(en, out); collectIdentsInStmts(b, out);
				case SSwitch(subj, cases, def, _):
					collectIdentsInExpr(subj, out);
					for (cs in cases) {
						if (cs.guard != null) collectIdentsInExpr(cs.guard, out);
						collectIdentsInStmts(cs.body, out);
					}
					if (def != null) collectIdentsInStmts(def, out);
				case SExt(RSLetElse(_, init, eb)): collectIdentsInExpr(init, out); collectIdentsInStmts(eb, out);
				case SExt(RSMatchArmBlock(_, g, b)): if (g != null) collectIdentsInExpr(g, out); collectIdentsInStmts(b, out);
				case SExt(RSMutAssign(t, v)): collectIdentsInExpr(t, out); collectIdentsInExpr(v, out);
				case SExt(RSLoop(b)): collectIdentsInStmts(b, out);
				case SExt(RSExprTail(e) | RSThrowPanic(e)): collectIdentsInExpr(e, out);
				case SExt(RSTryCatchPanic(tb, _, _, cb)): collectIdentsInStmts(tb, out); collectIdentsInStmts(cb, out);
				case SExt(RSTryCatchMultiPanic(tb, cs)): collectIdentsInStmts(tb, out); for (c in cs) collectIdentsInStmts(c.body, out);
				case _:
			}
		}
	}

	function collectIdentsInExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		if (e == null) return;
		switch (e.kind) {
			case EIdent(n): out.set(n, true);
			case ECall(t, args):
				switch (t) {
					case TCTMethod(r, _): collectIdentsInExpr(r, out);
					case TCTClosure(c): collectIdentsInExpr(c, out);
					case _:
				}
				for (a in args) collectIdentsInExpr(a, out);
			case EBinary(_, l, r): collectIdentsInExpr(l, out); collectIdentsInExpr(r, out);
			case EUnary(_, x) | ECast(x, _, _): collectIdentsInExpr(x, out);
			case ECond(c, t, f): collectIdentsInExpr(c, out); collectIdentsInExpr(t, out); collectIdentsInExpr(f, out);
			case EField(r, _): collectIdentsInExpr(r, out);
			case EIndex(r, i): collectIdentsInExpr(r, out); collectIdentsInExpr(i, out);
			case EArrayLit(es): for (x in es) collectIdentsInExpr(x, out);
			case EBlockExpr(ss, tail): collectIdentsInStmts(ss, out); if (tail != null) collectIdentsInExpr(tail, out);
			case EExt(RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | RERcRefCellNew(x) | REBoxNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x) | REBorrowCall(x, _)): collectIdentsInExpr(x, out);
			case EExt(REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es)): for (x in es) collectIdentsInExpr(x, out);
			case EExt(REIfExpr(c, t, f)): collectIdentsInExpr(c, out); collectIdentsInExpr(t, out); if (f != null) collectIdentsInExpr(f, out);
			case EExt(REMatchArm(subj, arms)):
				collectIdentsInExpr(subj, out);
				for (a in arms) {
					if (a.guard != null) collectIdentsInExpr(a.guard, out);
					collectIdentsInExpr(a.value, out);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				collectIdentsInExpr(subj, out);
				for (a in arms) collectIdentsInExpr(a.value, out);
			case EExt(REStructLit(_, fs, sp)):
				for (f in fs) collectIdentsInExpr(f.value, out);
				if (sp != null) collectIdentsInExpr(sp, out);
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b) | REBlockUnit(b) | REUnsafe(b)):
				collectIdentsInStmts(b, out);
			case _:
		}
	}

	function collectDeclaredInStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, out:Map<String, Bool>):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, init, _):
					out.set(n, true);
					if (init != null) collectDeclaredInExpr(init, out);
				case SBlock(b, _): collectDeclaredInStmts(b, out);
				case SIf(c, tb, eb, _):
					collectDeclaredInExpr(c, out);
					collectDeclaredInStmts(tb, out);
					if (eb != null) collectDeclaredInStmts(eb, out);
				case SWhile(c, b, _): collectDeclaredInExpr(c, out); collectDeclaredInStmts(b, out);
				case SDoWhile(b, c, _): collectDeclaredInStmts(b, out); collectDeclaredInExpr(c, out);
				case SForIter(v, it, b, _): out.set(v, true); collectDeclaredInExpr(it, out); collectDeclaredInStmts(b, out);
				case SForRange(v, st, en, _, b, _): out.set(v, true); collectDeclaredInExpr(st, out); collectDeclaredInExpr(en, out); collectDeclaredInStmts(b, out);
				case SSwitch(subj, cases, def, _):
					collectDeclaredInExpr(subj, out);
					for (cs in cases) {
						var binds:Array<String> = [];
						RustPatternUtil.collectPatternBindings(cs.pattern, binds);
						for (bn in binds) out.set(bn, true);
						collectDeclaredInStmts(cs.body, out);
					}
					if (def != null) collectDeclaredInStmts(def, out);
				case SExt(RSLetElse(pat, init, eb)):
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(pat, binds);
					for (bn in binds) out.set(bn, true);
					collectDeclaredInExpr(init, out);
					collectDeclaredInStmts(eb, out);
				case SExt(RSMatchArmBlock(pat, _, b)):
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(pat, binds);
					for (bn in binds) out.set(bn, true);
					collectDeclaredInStmts(b, out);
				case SExt(RSLoop(b)): collectDeclaredInStmts(b, out);
				case SExpr(e, _) | SReturn(e, _) | SThrow(e, _): if (e != null) collectDeclaredInExpr(e, out);
				case SExt(RSExprTail(e) | RSThrowPanic(e)): collectDeclaredInExpr(e, out);
				case SExt(RSTryCatchPanic(tb, en, _, cb)):
					collectDeclaredInStmts(tb, out);
					out.set(en, true);
					collectDeclaredInStmts(cb, out);
				case SExt(RSTryCatchMultiPanic(tb, cs)):
					collectDeclaredInStmts(tb, out);
					for (c in cs) {
						out.set(c.errName, true);
						collectDeclaredInStmts(c.body, out);
					}
				case _:
			}
		}
	}

	function collectDeclaredInExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		if (e == null) return;
		switch (e.kind) {
			case EBlockExpr(ss, tail):
				collectDeclaredInStmts(ss, out);
				if (tail != null) collectDeclaredInExpr(tail, out);
			case EExt(REIfExpr(c, t, f)):
				collectDeclaredInExpr(c, out);
				collectDeclaredInExpr(t, out);
				if (f != null) collectDeclaredInExpr(f, out);
			case EExt(REMatchArm(subj, arms)):
				collectDeclaredInExpr(subj, out);
				for (a in arms) {
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pat, binds);
					for (bn in binds) out.set(bn, true);
					collectDeclaredInExpr(a.value, out);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				collectDeclaredInExpr(subj, out);
				for (a in arms) {
					for (f in a.fields) out.set(f.bind, true);
					collectDeclaredInExpr(a.value, out);
				}
			case EExt(REMoveClosure(ps, _, b) | REBorrowClosure(ps, _, b)):
				for (p in ps) out.set(p.name, true);
				collectDeclaredInStmts(b, out);
			case EExt(REBlockUnit(b) | REUnsafe(b)):
				collectDeclaredInStmts(b, out);
			case _:
		}
	}

	function cloneBoolMap(m:Map<String, Bool>):Map<String, Bool> {
		var out = new Map<String, Bool>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	function cloneTyMap(m:Map<String, TType<RustTyExt>>):Map<String, TType<RustTyExt>> {
		var out = new Map<String, TType<RustTyExt>>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	function cloneRecMap(m:Map<String, RecFnInfo>):Map<String, RecFnInfo> {
		var out = new Map<String, RecFnInfo>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	function stmtsMutBorrowIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (st in stmts) {
			if (stmtMutBorrowIdent(st, name)) return true;
		}
		return false;
	}

	function stmtMutBorrowIdent(st:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (st) {
			case SLocal(_, _, _, init, _): init != null && exprMutBorrowIdent(init, name);
			case SAssign(t, _, v, _): exprMutBorrowIdent(t, name) || exprMutBorrowIdent(v, name);
			case SExpr(e, _): exprMutBorrowIdent(e, name);
			case SReturn(v, _): v != null && exprMutBorrowIdent(v, name);
			case SIf(c, t, f, _): exprMutBorrowIdent(c, name) || stmtsMutBorrowIdent(t, name) || (f != null && stmtsMutBorrowIdent(f, name));
			case SWhile(c, b, _): exprMutBorrowIdent(c, name) || stmtsMutBorrowIdent(b, name);
			case SDoWhile(b, c, _): stmtsMutBorrowIdent(b, name) || exprMutBorrowIdent(c, name);
			case SForIter(_, it, b, _): exprMutBorrowIdent(it, name) || stmtsMutBorrowIdent(b, name);
			case SForRange(_, st, en, _, b, _): exprMutBorrowIdent(st, name) || exprMutBorrowIdent(en, name) || stmtsMutBorrowIdent(b, name);
			case SThrow(v, _): exprMutBorrowIdent(v, name);
			case STryCatch(tb, _, _, cb, fb, _): stmtsMutBorrowIdent(tb, name) || stmtsMutBorrowIdent(cb, name) || (fb != null && stmtsMutBorrowIdent(fb, name));
			case SBlock(b, _): stmtsMutBorrowIdent(b, name);
			case SSwitch(subj, cases, def, _):
				if (exprMutBorrowIdent(subj, name)) return true;
				for (cs in cases) {
					if (cs.guard != null && exprMutBorrowIdent(cs.guard, name)) return true;
					if (stmtsMutBorrowIdent(cs.body, name)) return true;
				}
				def != null && stmtsMutBorrowIdent(def, name);
			case SExt(RSRecFn(_, _, _, b)): stmtsMutBorrowIdent(b, name);
			case SExt(RSLetElse(_, init, elseBody)): exprMutBorrowIdent(init, name) || stmtsMutBorrowIdent(elseBody, name);
			case SExt(RSMatchArmBlock(_, guard, b)): (guard != null && exprMutBorrowIdent(guard, name)) || stmtsMutBorrowIdent(b, name);
			case SExt(RSMutAssign(t, v)): exprMutBorrowIdent(t, name) || exprMutBorrowIdent(v, name);
			case SExt(RSLoop(b)): stmtsMutBorrowIdent(b, name);
			case SExt(RSExprTail(e)): exprMutBorrowIdent(e, name);
			case SExt(RSThrowPanic(v)): exprMutBorrowIdent(v, name);
			case SExt(RSTryCatchPanic(tb, _, _, cb)): stmtsMutBorrowIdent(tb, name) || stmtsMutBorrowIdent(cb, name);
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				if (stmtsMutBorrowIdent(tb, name)) return true;
				for (c in catches) if (stmtsMutBorrowIdent(c.body, name)) return true;
				false;
			case SBreak(_) | SContinue(_) | SComment(_): false;
		};
	}

	function exprMutBorrowIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EExt(RERef(true, {kind: EIdent(id)})) if (id == name): true;
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBoxNew(inner)) | EExt(RERcRefCellNew(inner)):
				exprMutBorrowIdent(inner, name);
			case EExt(REBorrowCall(r, m)):
				(m && switch (r.kind) { case EIdent(id): id == name; case _: false; }) || exprMutBorrowIdent(r, name);
			case EExt(REPathCall(_, args)):
				for (a in args) if (exprMutBorrowIdent(a, name)) return true;
				false;
			case EExt(REIfExpr(c, t, f)) | ECond(c, t, f):
				exprMutBorrowIdent(c, name) || exprMutBorrowIdent(t, name) || exprMutBorrowIdent(f, name);
			case EExt(REMatchArm(subj, arms)):
				if (exprMutBorrowIdent(subj, name)) return true;
				for (arm in arms) {
					if ((arm.guard != null && exprMutBorrowIdent(arm.guard, name)) || exprMutBorrowIdent(arm.value, name)) return true;
				}
				false;
			case EExt(REStructEnumMatch(subj, arms)):
				if (exprMutBorrowIdent(subj, name)) return true;
				for (arm in arms) {
					if (exprMutBorrowIdent(arm.value, name)) return true;
				}
				false;
			case EExt(REBlockUnit(ss)) | EExt(REUnsafe(ss)) | EExt(REMoveClosure(_, _, ss)) | EExt(REBorrowClosure(_, _, ss)):
				stmtsMutBorrowIdent(ss, name);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (exprMutBorrowIdent(f.value, name)) return true;
				spread != null && exprMutBorrowIdent(spread, name);
			case EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)) | EExt(REFormatMacro(_, elems)):
				for (el in elems) if (exprMutBorrowIdent(el, name)) return true;
				false;
			case ECall(t, args):
				var hit = switch (t) {
					case TCTMethod(r, _): exprMutBorrowIdent(r, name);
					case TCTClosure(c): exprMutBorrowIdent(c, name);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (exprMutBorrowIdent(a, name)) return true;
				false;
			case EBinary(_, l, r): exprMutBorrowIdent(l, name) || exprMutBorrowIdent(r, name);
			case EUnary(_, inner) | ECast(inner, _, _): exprMutBorrowIdent(inner, name);
			case EField(r, _): exprMutBorrowIdent(r, name);
			case EIndex(r, idx): exprMutBorrowIdent(r, name) || exprMutBorrowIdent(idx, name);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (exprMutBorrowIdent(el, name)) return true;
				false;
			case EBlockExpr(ss, tail): stmtsMutBorrowIdent(ss, name) || (tail != null && exprMutBorrowIdent(tail, name));
			case _: false;
		};
	}
}

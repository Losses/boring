package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt.RustDeclExt;
import brbr.targets.rust.ast.RustExt.RustExprExt;
import brbr.targets.rust.ast.RustExt.RustStmtExt;
import brbr.targets.rust.ast.RustExt.RustTyExt;

private typedef LocalClosureInfo = {
	name:String,
	params:Array<TParam<RustTyExt>>,
	retType:Null<TType<RustTyExt>>,
	body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
	borrowFnParams:Array<Int>
}

/**
 * AST pass that rewrites non-escaping, read-only local closures from
 * `Rc<RefCell<move |...| ...>>` to plain borrowing stack closures
 * (`|...| ...`). Also rewrites `Rc<RefCell<dyn Fn...>>` parameters on those
 * closures to `&mut dyn Fn...` when only called locally, allowing inline
 * predicate closures at their call sites to be emitted as `&mut |...| ...`
 * without cloning captured collections.
 */
private typedef BorrowFnMethodInfo = {
	key:String,
	className:String,
	methodName:String,
	borrowFnParams:Array<Int>
}

class RustClosureBorrowPass {
	public var lastRewrittenCount:Int = 0;

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustClosureBorrowPass();
		var res = pass.runImpl(prog);
		if (state != null) state.lastClosureBorrowRewrittenCount = pass.lastRewrittenCount;
		return res;
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		lastRewrittenCount = 0;
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			outFiles.push(rewriteFile(f));
		}
		outFiles = rewriteBorrowFnStaticMethods(outFiles);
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
						body: rewriteFuncBody(tc.body),
						span: tc.span
					});
				}
				DTestSuite(name, outHelpers, outStaticHelpers, outCases, span);
			case DExt(ext):
				switch (ext) {
					case RDAttr(attr, inner):
						DExt(RDAttr(attr, rewriteDecl(inner)));
					case RDImplBlock(typeName, typeParams, methods, consts):
						var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (m in methods) outMethods.push(rewriteFunc(m));
						DExt(RDImplBlock(typeName, typeParams, outMethods, consts));
					case RDTraitImpl(traitName, typeName, typeParams, methods):
						var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (m in methods) outMethods.push(rewriteFunc(m));
						DExt(RDTraitImpl(traitName, typeName, typeParams, outMethods));
					case RDConstDecl(_, _, _, _) | RDStaticLazyLock(_, _, _, _, _) | RDModDecl(_, _) | RDManualEqHash(_, _, _) | RDImmutableRcStruct(_, _, _):
						decl;
				};
			case DInterface(_) | DEnum(_) | DConst(_) | DTypeAlias(_, _, _, _, _):
				decl;
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) {
			return fn;
		}
		var newBody = rewriteFuncBody(fn.body);
		return {
			name: fn.name,
			visibility: fn.visibility,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: newBody,
			span: fn.span
		};
	}

	function rewriteFuncBody(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var closures = new Map<String, LocalClosureInfo>();
		var localCounts = new Map<String, Int>();
		collectTopLevelLocalClosures(body, closures, localCounts);
		if (!closures.iterator().hasNext()) {
			return body;
		}

		var mutatedInFn = new Map<String, Bool>();
		collectMutatedInStmts(body, mutatedInFn);

		var eligible = new Map<String, LocalClosureInfo>();
		for (name in closures.keys()) {
			var info = closures.get(name);
			if (localCounts.get(name) != 1) {
				continue;
			}
			var freeVars = collectFreeVarsInStmts(info.body, info.params);
			var hasMutatedCapture = false;
			for (fv in freeVars.keys()) {
				if (mutatedInFn.exists(fv) && !closures.exists(fv)) {
					hasMutatedCapture = true;
					break;
				}
			}
			if (!hasMutatedCapture) {
				eligible.set(name, info);
			}
		}

		for (name in eligible.keys()) {
			var info = eligible.get(name);
			var bParams:Array<Int> = [];
			for (pi in 0...info.params.length) {
				var p = info.params[pi];
				if (extractRcDynFnInner(p.ty) != null && isOnlyCalledInStmts(info.body, p.name, new Map())) {
					bParams.push(pi);
				}
			}
			info.borrowFnParams = bParams;
		}

		var changed = true;
		while (changed) {
			changed = false;
			var toRemove:Array<String> = [];
			for (name in eligible.keys()) {
				if (!isNonEscapingClosure(body, name, eligible)) {
					toRemove.push(name);
				}
			}
			for (r in toRemove) {
				eligible.remove(r);
				changed = true;
			}
		}

		var sharedVecCaptures = collectSharedMutVecCaptures(body, closures, eligible);
		if (sharedVecCaptures.iterator().hasNext()) {
			body = wrapSharedMutVecCaptures(body, sharedVecCaptures);
		}
		var sharedScalarCaptures = collectSharedMutScalarCaptures(body, closures, eligible);
		if (sharedScalarCaptures.iterator().hasNext()) {
			body = wrapSharedMutScalarCaptures(body, sharedScalarCaptures);
		}
		if (sharedVecCaptures.iterator().hasNext() || sharedScalarCaptures.iterator().hasNext()) {
			var wrappedLocals = new Map<String, Bool>();
			for (k in sharedVecCaptures.keys()) wrappedLocals.set(k, true);
			for (k in sharedScalarCaptures.keys()) wrappedLocals.set(k, true);
			var promotedAny = false;
			for (cname in closures.keys()) {
				if (eligible.exists(cname) || localCounts.get(cname) != 1) continue;
				var info = closures.get(cname);
				var fvs = collectFreeVarsInStmts(info.body, info.params);
				var hasUnwrappedMut = false;
				for (fv in fvs.keys()) {
					if (mutatedInFn.exists(fv) && !closures.exists(fv) && !wrappedLocals.exists(fv)) {
						hasUnwrappedMut = true;
						break;
					}
				}
				if (hasUnwrappedMut) continue;
				var wrappedInfo = findWrappedClosureInfo(body, cname);
				if (wrappedInfo != null) {
					eligible.set(cname, wrappedInfo);
					promotedAny = true;
				}
			}
			if (promotedAny) {
				for (name in eligible.keys()) {
					var info = eligible.get(name);
					var bParams:Array<Int> = [];
					for (pi in 0...info.params.length) {
						var p = info.params[pi];
						if (extractRcDynFnInner(p.ty) != null && isOnlyCalledInStmts(info.body, p.name, new Map())) {
							bParams.push(pi);
						}
					}
					info.borrowFnParams = bParams;
				}
				var recheck = true;
				while (recheck) {
					recheck = false;
					var toRemove:Array<String> = [];
					for (name in eligible.keys()) {
						if (!isNonEscapingClosure(body, name, eligible)) {
							toRemove.push(name);
						}
					}
					for (r in toRemove) {
						eligible.remove(r);
						recheck = true;
					}
				}
			}
		}
		if (!eligible.iterator().hasNext()) {
			return body;
		}

		for (_ in eligible.keys()) {
			lastRewrittenCount = lastRewrittenCount + 1;
		}
		return rewriteStmtsTop(body, eligible);
	}

	function extractRcDynFnInner(ty:Null<TType<RustTyExt>>):Null<TType<RustTyExt>> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TTyExt(RTRcRefCell(inner)):
				switch (inner) {
					case TTyNamed(_, n, _):
						StringTools.startsWith(n, "dyn Fn") ? inner : null;
					case _: null;
				};
			case _: null;
		};
	}

	function findWrappedClosureInfo(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		targetName:String
	):Null<LocalClosureInfo> {
		for (s in stmts) {
			switch (s) {
				case SLocal(name, _, _, init, _) if (name == targetName && init != null):
					var inner = switch (init.kind) {
						case EExt(RERcRefCellNew(x)): x;
						case _: null;
					};
					while (inner != null) {
						switch (inner.kind) {
							case EBlockExpr(_, tail) if (tail != null):
								inner = tail;
							case EExt(REMoveClosure(ps, rt, b)):
								return {
									name: name,
									params: ps,
									retType: rt,
									body: b,
									borrowFnParams: []
								};
							case _:
								inner = null;
						}
					}
					return null;
				case _:
			}
		}
		return null;
	}

	function collectTopLevelLocalClosures(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		closures:Map<String, LocalClosureInfo>,
		localCounts:Map<String, Int>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(name, _, _, init, _):
					localCounts.set(name, (localCounts.exists(name) ? localCounts.get(name) : 0) + 1);
					if (init != null) {
						switch (init.kind) {
							case EExt(RERcRefCellNew(inner)):
								switch (inner.kind) {
									case EExt(REMoveClosure(ps, rt, b)):
										closures.set(name, {
											name: name,
											params: ps,
											retType: rt,
											body: b,
											borrowFnParams: []
										});
									case _:
								}
							case _:
						}
					}
				case SIf(_, t, e, _):
					collectLocalCounts(t, localCounts);
					if (e != null) collectLocalCounts(e, localCounts);
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _) | SBlock(b, _):
					collectLocalCounts(b, localCounts);
				case SSwitch(_, arms, def, _):
					for (a in arms) collectLocalCounts(a.body, localCounts);
					if (def != null) collectLocalCounts(def, localCounts);
				case STryCatch(tb, _, _, cb, fb, _):
					collectLocalCounts(tb, localCounts);
					collectLocalCounts(cb, localCounts);
					if (fb != null) collectLocalCounts(fb, localCounts);
				case SExt(RSLoop(b)):
					collectLocalCounts(b, localCounts);
				case SExt(RSMatchArmBlock(_, _, b)):
					collectLocalCounts(b, localCounts);
				case SExt(RSTryCatchPanic(tb, _, _, cb)):
					collectLocalCounts(tb, localCounts);
					collectLocalCounts(cb, localCounts);
				case SExt(RSTryCatchMultiPanic(tb, catches)):
					collectLocalCounts(tb, localCounts);
					for (c in catches) collectLocalCounts(c.body, localCounts);
				case _:
			}
		}
	}

	function collectLocalCounts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		counts:Map<String, Int>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(name, _, _, _, _):
					counts.set(name, (counts.exists(name) ? counts.get(name) : 0) + 1);
				case SIf(_, t, e, _):
					collectLocalCounts(t, counts);
					if (e != null) collectLocalCounts(e, counts);
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _) | SBlock(b, _):
					collectLocalCounts(b, counts);
				case SSwitch(_, arms, def, _):
					for (a in arms) collectLocalCounts(a.body, counts);
					if (def != null) collectLocalCounts(def, counts);
				case STryCatch(tb, _, _, cb, fb, _):
					collectLocalCounts(tb, counts);
					collectLocalCounts(cb, counts);
					if (fb != null) collectLocalCounts(fb, counts);
				case SExt(RSLoop(b)):
					collectLocalCounts(b, counts);
				case SExt(RSMatchArmBlock(_, _, b)):
					collectLocalCounts(b, counts);
				case SExt(RSLetElse(_, _, eb)):
					collectLocalCounts(eb, counts);
				case SExt(RSTryCatchPanic(tb, _, _, cb)):
					collectLocalCounts(tb, counts);
					collectLocalCounts(cb, counts);
				case SExt(RSTryCatchMultiPanic(tb, catches)):
					collectLocalCounts(tb, counts);
					for (c in catches) collectLocalCounts(c.body, counts);
				case _:
			}
		}
	}

	function callTargetCalleeName(target:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (target) {
			case TCTFreeFunc(n, _): n;
			case TCTClosure(callee):
				switch (callee.kind) {
					case EIdent(n): n;
					case _: null;
				};
			case _: null;
		};
	}

	function isFnGuardCallBlock(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		targetName:String
	):Bool {
		return switch (e.kind) {
			case EBlockExpr(stmts, tail) if (tail != null && stmts.length > 0):
				var last = stmts[stmts.length - 1];
				var matchesGuard = switch (last) {
					case SLocal("__fn_guard", _, _, init, _) if (init != null):
						switch (init.kind) {
							case EExt(REBorrowCall(recv, _)):
								switch (recv.kind) {
									case EIdent(n): n == targetName;
									case _: false;
								};
							case _: false;
						};
					case _: false;
				};
				if (!matchesGuard) {
					false;
				} else {
					switch (tail.kind) {
						case ECall(target, _):
							callTargetCalleeName(target) == "__fn_guard";
						case _: false;
					};
				};
			case _: false;
		};
	}

	function isOnlyCalledInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		targetName:String,
		eligible:Map<String, LocalClosureInfo>
	):Bool {
		for (s in stmts) {
			if (!isOnlyCalledInStmt(s, targetName, eligible)) {
				return false;
			}
		}
		return true;
	}

	function isOnlyCalledInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		targetName:String,
		eligible:Map<String, LocalClosureInfo>
	):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _):
				init == null || isOnlyCalledInExpr(init, targetName, eligible);
			case SAssign(t, _, v, _):
				rootIdent(t) != targetName && isOnlyCalledInExpr(t, targetName, eligible) && isOnlyCalledInExpr(v, targetName, eligible);
			case SExpr(e, _):
				isOnlyCalledInExpr(e, targetName, eligible);
			case SIf(c, t, e, _):
				isOnlyCalledInExpr(c, targetName, eligible) && isOnlyCalledInStmts(t, targetName, eligible) && (e == null || isOnlyCalledInStmts(e, targetName, eligible));
			case SWhile(c, b, _):
				isOnlyCalledInExpr(c, targetName, eligible) && isOnlyCalledInStmts(b, targetName, eligible);
			case SDoWhile(b, c, _):
				isOnlyCalledInStmts(b, targetName, eligible) && isOnlyCalledInExpr(c, targetName, eligible);
			case SForIter(_, it, b, _):
				isOnlyCalledInExpr(it, targetName, eligible) && isOnlyCalledInStmts(b, targetName, eligible);
			case SForRange(_, st, en, _, b, _):
				isOnlyCalledInExpr(st, targetName, eligible) && isOnlyCalledInExpr(en, targetName, eligible) && isOnlyCalledInStmts(b, targetName, eligible);
			case SSwitch(subj, arms, def, _):
				if (!isOnlyCalledInExpr(subj, targetName, eligible)) return false;
				for (a in arms) {
					if (a.guard != null && !isOnlyCalledInExpr(a.guard, targetName, eligible)) return false;
					if (!isOnlyCalledInStmts(a.body, targetName, eligible)) return false;
				}
				def == null || isOnlyCalledInStmts(def, targetName, eligible);
			case STryCatch(tb, _, _, cb, fb, _):
				isOnlyCalledInStmts(tb, targetName, eligible) && isOnlyCalledInStmts(cb, targetName, eligible) && (fb == null || isOnlyCalledInStmts(fb, targetName, eligible));
			case SReturn(v, _):
				v == null || isOnlyCalledInExpr(v, targetName, eligible);
			case SThrow(v, _):
				isOnlyCalledInExpr(v, targetName, eligible);
			case SBlock(b, _):
				isOnlyCalledInStmts(b, targetName, eligible);
			case SBreak(_) | SContinue(_) | SComment(_):
				true;
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, eb):
						isOnlyCalledInExpr(init, targetName, eligible) && isOnlyCalledInStmts(eb, targetName, eligible);
					case RSMatchArmBlock(_, g, b):
						(g == null || isOnlyCalledInExpr(g, targetName, eligible)) && isOnlyCalledInStmts(b, targetName, eligible);
					case RSMutAssign(t, v):
						rootIdent(t) != targetName && isOnlyCalledInExpr(t, targetName, eligible) && isOnlyCalledInExpr(v, targetName, eligible);
					case RSLoop(b):
						isOnlyCalledInStmts(b, targetName, eligible);
					case RSExprTail(e) | RSThrowPanic(e):
						isOnlyCalledInExpr(e, targetName, eligible);
					case RSTryCatchPanic(tb, _, _, cb):
						isOnlyCalledInStmts(tb, targetName, eligible) && isOnlyCalledInStmts(cb, targetName, eligible);
					case RSTryCatchMultiPanic(tb, catches):
						if (!isOnlyCalledInStmts(tb, targetName, eligible)) return false;
						for (c in catches) {
							if (!isOnlyCalledInStmts(c.body, targetName, eligible)) return false;
						}
						true;
					case RSRecFn(_, _, _, b):
						isOnlyCalledInStmts(b, targetName, eligible);
				};
		};
	}

	function isOnlyCalledInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		targetName:String,
		eligible:Map<String, LocalClosureInfo>
	):Bool {
		if (isFnGuardCallBlock(e, targetName)) {
			switch (e.kind) {
				case EBlockExpr(stmts, tail):
					for (si in 0...(stmts.length - 1)) {
						if (!isOnlyCalledInStmt(stmts[si], targetName, eligible)) return false;
					}
					switch (tail.kind) {
						case ECall(_, args):
							for (a in args) {
								if (!isOnlyCalledInExpr(a, targetName, eligible)) return false;
							}
							return true;
						case _: return false;
					}
				case _: return false;
			}
		}
		return switch (e.kind) {
			case EIdent(n):
				n != targetName;
			case ECall(target, args):
				var calleeName = callTargetCalleeName(target);
				var targetOk = switch (target) {
					case TCTFreeFunc(n, _) if (n == targetName): true;
					case TCTClosure(callee):
						switch (callee.kind) {
							case EIdent(n) if (n == targetName): true;
							case _: isOnlyCalledInExpr(callee, targetName, eligible);
						};
					case TCTMethod(recv, _): isOnlyCalledInExpr(recv, targetName, eligible);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): true;
				};
				if (!targetOk) return false;
				for (ai in 0...args.length) {
					var a = args[ai];
					var allowedClosureArg = false;
					if (calleeName != null && eligible.exists(calleeName)) {
						var ci = eligible.get(calleeName);
						if (containsInt(ci.borrowFnParams, ai)) {
							allowedClosureArg = isInlineMoveClosureSafe(a, targetName, eligible);
						}
					}
					if (!allowedClosureArg && !isOnlyCalledInExpr(a, targetName, eligible)) {
						return false;
					}
				}
				true;
			case EBlockExpr(stmts, tail):
				var allowedTmps = new Map<String, Bool>();
				if (tail != null) {
					switch (tail.kind) {
						case EBlockExpr(innerStmts, innerTail) if (innerTail != null && innerStmts.length > 0):
							var lastGuard = innerStmts[innerStmts.length - 1];
							var guardTarget:Null<String> = switch (lastGuard) {
								case SLocal("__fn_guard", _, _, init, _) if (init != null):
									switch (init.kind) {
										case EExt(REBorrowCall(recv, _)):
											switch (recv.kind) {
												case EIdent(n): n;
												case _: null;
											};
										case _: null;
									};
								case _: null;
							};
							if (guardTarget != null && eligible.exists(guardTarget)) {
								var ci = eligible.get(guardTarget);
								switch (innerTail.kind) {
									case ECall(_, args):
										for (ai in 0...args.length) {
											if (containsInt(ci.borrowFnParams, ai)) {
												switch (args[ai].kind) {
													case EIdent(an): allowedTmps.set(an, true);
													case _:
												}
											}
										}
									case _:
								}
							}
						case _:
					}
				}
				for (st in stmts) {
					var okTmp = switch (st) {
						case SLocal(n, _, _, init, _) if (allowedTmps.exists(n) && init != null):
							isInlineMoveClosureSafe(init, targetName, eligible);
						case _: false;
					};
					if (!okTmp && !isOnlyCalledInStmt(st, targetName, eligible)) return false;
				}
				tail == null || isOnlyCalledInExpr(tail, targetName, eligible);
			case EBinary(_, l, r):
				isOnlyCalledInExpr(l, targetName, eligible) && isOnlyCalledInExpr(r, targetName, eligible);
			case EUnary(_, x) | EField(x, _) | ECast(x, _, _):
				isOnlyCalledInExpr(x, targetName, eligible);
			case EIndex(x, i):
				isOnlyCalledInExpr(x, targetName, eligible) && isOnlyCalledInExpr(i, targetName, eligible);
			case ECond(c, t, f):
				isOnlyCalledInExpr(c, targetName, eligible) && isOnlyCalledInExpr(t, targetName, eligible) && isOnlyCalledInExpr(f, targetName, eligible);
			case EArrayLit(es) | ETupleLit(es):
				for (x in es) if (!isOnlyCalledInExpr(x, targetName, eligible)) return false;
				true;
			case ERecordLit(_, fs):
				for (f in fs) if (!isOnlyCalledInExpr(f.value, targetName, eligible)) return false;
				true;
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(x): isOnlyCalledInExpr(x, targetName, eligible);
					case TLBBlock(ss): isOnlyCalledInStmts(ss, targetName, eligible);
				};
			case EExt(ext):
				switch (ext) {
					case RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | RERcRefCellNew(x) | REBorrowCall(x, _) | REBoxNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
						isOnlyCalledInExpr(x, targetName, eligible);
					case REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss) | REUnsafe(ss) | REBlockUnit(ss):
						isOnlyCalledInStmts(ss, targetName, eligible);
					case REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es):
						for (x in es) if (!isOnlyCalledInExpr(x, targetName, eligible)) return false;
						true;
					case REMatchArm(subj, arms):
						if (!isOnlyCalledInExpr(subj, targetName, eligible)) return false;
						for (a in arms) {
							if (a.guard != null && !isOnlyCalledInExpr(a.guard, targetName, eligible)) return false;
							if (!isOnlyCalledInExpr(a.value, targetName, eligible)) return false;
						}
						true;
					case REIfExpr(c, t, f):
						isOnlyCalledInExpr(c, targetName, eligible) && isOnlyCalledInExpr(t, targetName, eligible) && isOnlyCalledInExpr(f, targetName, eligible);
					case REStructLit(_, fs, sp):
						for (f in fs) if (!isOnlyCalledInExpr(f.value, targetName, eligible)) return false;
						sp == null || isOnlyCalledInExpr(sp, targetName, eligible);
					case REStructEnumMatch(subj, arms):
						if (!isOnlyCalledInExpr(subj, targetName, eligible)) return false;
						for (a in arms) if (!isOnlyCalledInExpr(a.value, targetName, eligible)) return false;
						true;
					case REStaticMutexGet(_):
						true;
				};
			case ELit(_) | EQualifiedIdent(_, _):
				true;
		};
	}

	function isInlineMoveClosureSafe(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		targetName:String,
		eligible:Map<String, LocalClosureInfo>
	):Bool {
		return switch (e.kind) {
			case EExt(RERcRefCellNew(inner)):
				switch (inner.kind) {
					case EExt(REMoveClosure(_, _, ss)):
						isOnlyCalledInStmts(ss, targetName, eligible);
					case _: false;
				};
			case EExt(REBorrowClosure(_, _, ss)):
				isOnlyCalledInStmts(ss, targetName, eligible);
			case _: false;
		};
	}

	function isNonEscapingClosure(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String,
		eligible:Map<String, LocalClosureInfo>
	):Bool {
		for (s in body) {
			var isOwnDecl = switch (s) {
				case SLocal(n, _, _, _, _) if (n == name): true;
				case _: false;
			};
			if (isOwnDecl) {
				continue;
			}
			if (!isOnlyCalledInStmt(s, name, eligible)) {
				return false;
			}
		}
		return true;
	}

	function isClosureBodyReadOnly(
		params:Array<TParam<RustTyExt>>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		eligible:Map<String, LocalClosureInfo>
	):Bool {
		var mutated = new Map<String, Bool>();
		collectMutatedInStmts(body, mutated);
		var freeVars = collectFreeVarsInStmts(body, params);
		for (fv in freeVars.keys()) {
			if (mutated.exists(fv) && !eligible.exists(fv)) {
				return false;
			}
		}
		return true;
	}

	function rewriteStmtsTop(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		eligible:Map<String, LocalClosureInfo>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			switch (s) {
				case SLocal(name, _, _, init, sp) if (eligible.exists(name) && init != null):
					var info = eligible.get(name);
					var newParams:Array<TParam<RustTyExt>> = [];
					var borrowParamNames = new Map<String, Bool>();
					for (pi in 0...info.params.length) {
						var p = info.params[pi];
						if (containsInt(info.borrowFnParams, pi)) {
							var inner = extractRcDynFnInner(p.ty);
							borrowParamNames.set(p.name, true);
							newParams.push({
								name: p.name,
								label: p.label,
								ty: inner != null ? TTyExt(RTRef(true, null, inner)) : p.ty,
								isMutable: false,
								isOptional: p.isOptional,
								isInout: p.isInout,
								defaultExpr: p.defaultExpr,
								span: p.span
							});
						} else {
							newParams.push(p);
						}
					}
					var newBody = rewriteStmtsInner(info.body, eligible, borrowParamNames);
					var closureExpr = CoreAst.mkExpr(EExt(REBorrowClosure(newParams, info.retType, newBody)), null, init.span);
					out.push(SLocal(name, null, TMLet, closureExpr, sp));
				case _:
					out.push(rewriteStmtInner(s, eligible, new Map()));
			}
		}
		return out;
	}

	function rewriteStmtsInner(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		eligible:Map<String, LocalClosureInfo>,
		directCalls:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			out.push(rewriteStmtInner(s, eligible, directCalls));
		}
		return out;
	}

	function rewriteStmtInner(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		eligible:Map<String, LocalClosureInfo>,
		directCalls:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? rewriteExprInner(init, eligible, directCalls) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteExprInner(t, eligible, directCalls), op, rewriteExprInner(v, eligible, directCalls), sp);
			case SExpr(e, sp):
				SExpr(rewriteExprInner(e, eligible, directCalls), sp);
			case SIf(c, t, e, sp):
				SIf(rewriteExprInner(c, eligible, directCalls), rewriteStmtsInner(t, eligible, directCalls), e != null ? rewriteStmtsInner(e, eligible, directCalls) : null, sp);
			case SWhile(c, b, sp):
				SWhile(rewriteExprInner(c, eligible, directCalls), rewriteStmtsInner(b, eligible, directCalls), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(rewriteStmtsInner(b, eligible, directCalls), rewriteExprInner(c, eligible, directCalls), sp);
			case SForIter(v, it, b, sp):
				SForIter(v, rewriteExprInner(it, eligible, directCalls), rewriteStmtsInner(b, eligible, directCalls), sp);
			case SForRange(v, st, en, inc, b, sp):
				SForRange(v, rewriteExprInner(st, eligible, directCalls), rewriteExprInner(en, eligible, directCalls), inc, rewriteStmtsInner(b, eligible, directCalls), sp);
			case SSwitch(subj, arms, def, sp):
				var na:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in arms) {
					na.push({
						pattern: a.pattern,
						guard: a.guard != null ? rewriteExprInner(a.guard, eligible, directCalls) : null,
						body: rewriteStmtsInner(a.body, eligible, directCalls)
					});
				}
				SSwitch(rewriteExprInner(subj, eligible, directCalls), na, def != null ? rewriteStmtsInner(def, eligible, directCalls) : null, sp);
			case STryCatch(tb, ev, et, cb, fb, sp):
				STryCatch(rewriteStmtsInner(tb, eligible, directCalls), ev, et, rewriteStmtsInner(cb, eligible, directCalls), fb != null ? rewriteStmtsInner(fb, eligible, directCalls) : null, sp);
			case SReturn(v, sp):
				SReturn(v != null ? rewriteExprInner(v, eligible, directCalls) : null, sp);
			case SThrow(v, sp):
				SThrow(rewriteExprInner(v, eligible, directCalls), sp);
			case SBlock(b, sp):
				SBlock(rewriteStmtsInner(b, eligible, directCalls), sp);
			case SBreak(_) | SContinue(_) | SComment(_):
				s;
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(pat, init, eb):
						RSLetElse(pat, rewriteExprInner(init, eligible, directCalls), rewriteStmtsInner(eb, eligible, directCalls));
					case RSMatchArmBlock(pat, g, b):
						RSMatchArmBlock(pat, g != null ? rewriteExprInner(g, eligible, directCalls) : null, rewriteStmtsInner(b, eligible, directCalls));
					case RSMutAssign(t, v):
						RSMutAssign(rewriteExprInner(t, eligible, directCalls), rewriteExprInner(v, eligible, directCalls));
					case RSLoop(b):
						RSLoop(rewriteStmtsInner(b, eligible, directCalls));
					case RSExprTail(e):
						RSExprTail(rewriteExprInner(e, eligible, directCalls));
					case RSThrowPanic(e):
						RSThrowPanic(rewriteExprInner(e, eligible, directCalls));
					case RSTryCatchPanic(tb, ev, et, cb):
						RSTryCatchPanic(rewriteStmtsInner(tb, eligible, directCalls), ev, et, rewriteStmtsInner(cb, eligible, directCalls));
					case RSTryCatchMultiPanic(tb, catches):
						var nc:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
						for (c in catches) {
							nc.push({errName: c.errName, catchType: c.catchType, body: rewriteStmtsInner(c.body, eligible, directCalls)});
						}
						RSTryCatchMultiPanic(rewriteStmtsInner(tb, eligible, directCalls), nc);
					case RSRecFn(rn, rp, rr, rb):
						RSRecFn(rn, rp, rr, rewriteStmtsInner(rb, eligible, directCalls));
				});
		};
	}

	function rewriteInlineClosureToRefBorrow(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		eligible:Map<String, LocalClosureInfo>,
		directCalls:Map<String, Bool>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (e.kind) {
			case EExt(RERcRefCellNew(inner)):
				switch (inner.kind) {
					case EExt(REMoveClosure(ps, rt, b)) if (isClosureBodyReadOnly(ps, b, eligible)):
						var nb = rewriteStmtsInner(b, eligible, directCalls);
						var bc = CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, nb)), null, inner.span);
						CoreAst.mkExpr(EExt(RERef(true, bc)), null, e.span);
					case _: null;
				};
			case _: null;
		};
	}

	function rewriteExprInner(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		eligible:Map<String, LocalClosureInfo>,
		directCalls:Map<String, Bool>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		switch (e.kind) {
			case EBlockExpr(stmts, tail) if (tail != null && stmts.length > 0):
				var last = stmts[stmts.length - 1];
				var guardTarget:Null<String> = switch (last) {
					case SLocal("__fn_guard", _, _, init, _) if (init != null):
						switch (init.kind) {
							case EExt(REBorrowCall(recv, _)):
								switch (recv.kind) {
									case EIdent(n): n;
									case _: null;
								};
							case _: null;
						};
					case _: null;
				};
				if (guardTarget != null && (eligible.exists(guardTarget) || directCalls.exists(guardTarget))) {
					switch (tail.kind) {
						case ECall(target, args):
							if (callTargetCalleeName(target) == "__fn_guard") {
								var bParams = eligible.exists(guardTarget) ? eligible.get(guardTarget).borrowFnParams : [];
								var borrowArgTmps = new Map<String, Bool>();
								var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
								for (ai in 0...args.length) {
									var a = args[ai];
									if (containsInt(bParams, ai)) {
										var inlineRw = rewriteInlineClosureToRefBorrow(a, eligible, directCalls);
										if (inlineRw != null) {
											newArgs.push(inlineRw);
											continue;
										}
										switch (a.kind) {
											case EIdent(an):
												borrowArgTmps.set(an, true);
											case _:
										}
									}
									newArgs.push(rewriteExprInner(a, eligible, directCalls));
								}
								var newStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
								for (si in 0...(stmts.length - 1)) {
									var st = stmts[si];
									var rewroteTmp = false;
									switch (st) {
										case SLocal(tn, _, _, tInit, tsp) if (borrowArgTmps.exists(tn) && tInit != null):
											var tmpRw = rewriteInlineClosureToRefBorrow(tInit, eligible, directCalls);
											if (tmpRw != null) {
												newStmts.push(SLocal(tn, null, TMLet, tmpRw, tsp));
												rewroteTmp = true;
											}
										case _:
									}
									if (!rewroteTmp) {
										newStmts.push(rewriteStmtInner(st, eligible, directCalls));
									}
								}
								var newCallee = CoreAst.mkExpr(EIdent(guardTarget), null, tail.span);
								var newCall = CoreAst.mkExpr(ECall(TCTClosure(newCallee), newArgs), tail.ty, tail.span);
								if (newStmts.length == 0) {
									return newCall;
								}
								return CoreAst.mkExpr(EBlockExpr(newStmts, newCall), e.ty, e.span);
							}
						case _:
					}
				}
			case _:
		}

		var kind = switch (e.kind) {
			case ECall(target, args):
				var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) na.push(rewriteExprInner(a, eligible, directCalls));
				var nt = switch (target) {
					case TCTMethod(recv, mn): TCTMethod(rewriteExprInner(recv, eligible, directCalls), mn);
					case TCTClosure(callee): TCTClosure(rewriteExprInner(callee, eligible, directCalls));
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): target;
				};
				ECall(nt, na);
			case EBlockExpr(stmts, tail):
				EBlockExpr(rewriteStmtsInner(stmts, eligible, directCalls), tail != null ? rewriteExprInner(tail, eligible, directCalls) : null);
			case EBinary(op, l, r):
				EBinary(op, rewriteExprInner(l, eligible, directCalls), rewriteExprInner(r, eligible, directCalls));
			case EUnary(op, x):
				EUnary(op, rewriteExprInner(x, eligible, directCalls));
			case EField(x, f):
				EField(rewriteExprInner(x, eligible, directCalls), f);
			case ECast(x, ty, ck):
				ECast(rewriteExprInner(x, eligible, directCalls), ty, ck);
			case EIndex(x, i):
				EIndex(rewriteExprInner(x, eligible, directCalls), rewriteExprInner(i, eligible, directCalls));
			case ECond(c, t, f):
				ECond(rewriteExprInner(c, eligible, directCalls), rewriteExprInner(t, eligible, directCalls), rewriteExprInner(f, eligible, directCalls));
			case EArrayLit(es):
				EArrayLit([for (x in es) rewriteExprInner(x, eligible, directCalls)]);
			case ETupleLit(es):
				ETupleLit([for (x in es) rewriteExprInner(x, eligible, directCalls)]);
			case ERecordLit(tn, fs):
				ERecordLit(tn, [for (f in fs) {name: f.name, value: rewriteExprInner(f.value, eligible, directCalls)}]);
			case ELambda(ps, rt, body):
				var nb = switch (body) {
					case TLBExpr(x): TLBExpr(rewriteExprInner(x, eligible, directCalls));
					case TLBBlock(ss): TLBBlock(rewriteStmtsInner(ss, eligible, directCalls));
				};
				ELambda(ps, rt, nb);
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(m, x): RERef(m, rewriteExprInner(x, eligible, directCalls));
					case REDeref(x): REDeref(rewriteExprInner(x, eligible, directCalls));
					case REClone(x): REClone(rewriteExprInner(x, eligible, directCalls));
					case RETryOp(x): RETryOp(rewriteExprInner(x, eligible, directCalls));
					case RERcRefCellNew(x): RERcRefCellNew(rewriteExprInner(x, eligible, directCalls));
					case REBorrowCall(x, m): REBorrowCall(rewriteExprInner(x, eligible, directCalls), m);
					case REBoxNew(x): REBoxNew(rewriteExprInner(x, eligible, directCalls));
					case REVecWithCapacity(x): REVecWithCapacity(rewriteExprInner(x, eligible, directCalls));
					case REStaticMutexSet(n, x): REStaticMutexSet(n, rewriteExprInner(x, eligible, directCalls));
					case REMoveClosure(ps, rt, ss): REMoveClosure(ps, rt, rewriteStmtsInner(ss, eligible, directCalls));
					case REBorrowClosure(ps, rt, ss): REBorrowClosure(ps, rt, rewriteStmtsInner(ss, eligible, directCalls));
					case REUnsafe(ss): REUnsafe(rewriteStmtsInner(ss, eligible, directCalls));
					case REBlockUnit(ss): REBlockUnit(rewriteStmtsInner(ss, eligible, directCalls));
					case REVecMacro(es): REVecMacro([for (x in es) rewriteExprInner(x, eligible, directCalls)]);
					case RESliceLit(es): RESliceLit([for (x in es) rewriteExprInner(x, eligible, directCalls)]);
					case REFormatMacro(fmt, es): REFormatMacro(fmt, [for (x in es) rewriteExprInner(x, eligible, directCalls)]);
					case REPathCall(segs, es): REPathCall(segs, [for (x in es) rewriteExprInner(x, eligible, directCalls)]);
					case REMatchArm(subj, arms):
						REMatchArm(rewriteExprInner(subj, eligible, directCalls), [for (a in arms) {
							pat: a.pat,
							guard: a.guard != null ? rewriteExprInner(a.guard, eligible, directCalls) : null,
							value: rewriteExprInner(a.value, eligible, directCalls)
						}]);
					case REIfExpr(c, t, f):
						REIfExpr(rewriteExprInner(c, eligible, directCalls), rewriteExprInner(t, eligible, directCalls), rewriteExprInner(f, eligible, directCalls));
					case REStructLit(tn, fs, sp):
						REStructLit(tn, [for (f in fs) {name: f.name, value: rewriteExprInner(f.value, eligible, directCalls)}], sp != null ? rewriteExprInner(sp, eligible, directCalls) : null);
					case REStructEnumMatch(subj, arms):
						REStructEnumMatch(rewriteExprInner(subj, eligible, directCalls), [for (a in arms) {
							enumName: a.enumName,
							variantName: a.variantName,
							fields: a.fields,
							isWildcard: a.isWildcard,
							value: rewriteExprInner(a.value, eligible, directCalls)
						}]);
					case REStaticMutexGet(n): REStaticMutexGet(n);
				});
			case other: other;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}

	function collectMutatedInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		mutated:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _):
					if (init != null) collectMutatedInExpr(init, mutated);
				case SAssign(t, _, v, _):
					var r = rootIdent(t);
					if (r != null) mutated.set(r, true);
					collectMutatedInExpr(t, mutated);
					collectMutatedInExpr(v, mutated);
				case SExpr(e, _):
					collectMutatedInExpr(e, mutated);
				case SIf(c, t, e, _):
					collectMutatedInExpr(c, mutated);
					collectMutatedInStmts(t, mutated);
					if (e != null) collectMutatedInStmts(e, mutated);
				case SWhile(c, b, _):
					collectMutatedInExpr(c, mutated);
					collectMutatedInStmts(b, mutated);
				case SDoWhile(b, c, _):
					collectMutatedInStmts(b, mutated);
					collectMutatedInExpr(c, mutated);
				case SForIter(_, it, b, _):
					collectMutatedInExpr(it, mutated);
					collectMutatedInStmts(b, mutated);
				case SForRange(_, st, en, _, b, _):
					collectMutatedInExpr(st, mutated);
					collectMutatedInExpr(en, mutated);
					collectMutatedInStmts(b, mutated);
				case SSwitch(subj, arms, def, _):
					collectMutatedInExpr(subj, mutated);
					for (a in arms) {
						if (a.guard != null) collectMutatedInExpr(a.guard, mutated);
						collectMutatedInStmts(a.body, mutated);
					}
					if (def != null) collectMutatedInStmts(def, mutated);
				case STryCatch(tb, _, _, cb, fb, _):
					collectMutatedInStmts(tb, mutated);
					collectMutatedInStmts(cb, mutated);
					if (fb != null) collectMutatedInStmts(fb, mutated);
				case SReturn(v, _):
					if (v != null) collectMutatedInExpr(v, mutated);
				case SThrow(v, _):
					collectMutatedInExpr(v, mutated);
				case SBlock(b, _):
					collectMutatedInStmts(b, mutated);
				case SBreak(_) | SContinue(_) | SComment(_):
				case SExt(ext):
					switch (ext) {
						case RSLetElse(_, init, eb):
							collectMutatedInExpr(init, mutated);
							collectMutatedInStmts(eb, mutated);
						case RSMatchArmBlock(_, g, b):
							if (g != null) collectMutatedInExpr(g, mutated);
							collectMutatedInStmts(b, mutated);
						case RSMutAssign(t, v):
							var r = rootIdent(t);
							if (r != null) mutated.set(r, true);
							collectMutatedInExpr(t, mutated);
							collectMutatedInExpr(v, mutated);
						case RSLoop(b):
							collectMutatedInStmts(b, mutated);
						case RSExprTail(e) | RSThrowPanic(e):
							collectMutatedInExpr(e, mutated);
						case RSTryCatchPanic(tb, _, _, cb):
							collectMutatedInStmts(tb, mutated);
							collectMutatedInStmts(cb, mutated);
						case RSTryCatchMultiPanic(tb, catches):
							collectMutatedInStmts(tb, mutated);
							for (c in catches) collectMutatedInStmts(c.body, mutated);
						case RSRecFn(_, _, _, b):
							collectMutatedInStmts(b, mutated);
					};
			}
		}
	}

	function collectMutatedInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		mutated:Map<String, Bool>
	):Void {
		switch (e.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, mn):
						if (isKnownMutatingMethod(mn)) {
							var r = rootIdent(recv);
							if (r != null) mutated.set(r, true);
						}
						collectMutatedInExpr(recv, mutated);
					case TCTClosure(callee):
						collectMutatedInExpr(callee, mutated);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
				}
				for (a in args) collectMutatedInExpr(a, mutated);
			case EBlockExpr(stmts, tail):
				collectMutatedInStmts(stmts, mutated);
				if (tail != null) collectMutatedInExpr(tail, mutated);
			case EBinary(_, l, r):
				collectMutatedInExpr(l, mutated);
				collectMutatedInExpr(r, mutated);
			case EUnary(_, x) | EField(x, _) | ECast(x, _, _):
				collectMutatedInExpr(x, mutated);
			case EIndex(x, i):
				collectMutatedInExpr(x, mutated);
				collectMutatedInExpr(i, mutated);
			case ECond(c, t, f):
				collectMutatedInExpr(c, mutated);
				collectMutatedInExpr(t, mutated);
				collectMutatedInExpr(f, mutated);
			case EArrayLit(es) | ETupleLit(es):
				for (x in es) collectMutatedInExpr(x, mutated);
			case ERecordLit(_, fs):
				for (f in fs) collectMutatedInExpr(f.value, mutated);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(x): collectMutatedInExpr(x, mutated);
					case TLBBlock(ss): collectMutatedInStmts(ss, mutated);
				};
			case EExt(ext):
				switch (ext) {
					case RERef(isMut, x):
						if (isMut) {
							var r = rootIdent(x);
							if (r != null) mutated.set(r, true);
						}
						collectMutatedInExpr(x, mutated);
					case REBorrowCall(x, isMut):
						if (isMut) {
							var r = rootIdent(x);
							if (r != null) mutated.set(r, true);
						}
						collectMutatedInExpr(x, mutated);
					case REDeref(x) | REClone(x) | RETryOp(x) | RERcRefCellNew(x) | REBoxNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
						collectMutatedInExpr(x, mutated);
					case REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss) | REUnsafe(ss) | REBlockUnit(ss):
						collectMutatedInStmts(ss, mutated);
					case REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es):
						for (x in es) collectMutatedInExpr(x, mutated);
					case REMatchArm(subj, arms):
						collectMutatedInExpr(subj, mutated);
						for (a in arms) {
							if (a.guard != null) collectMutatedInExpr(a.guard, mutated);
							collectMutatedInExpr(a.value, mutated);
						}
					case REIfExpr(c, t, f):
						collectMutatedInExpr(c, mutated);
						collectMutatedInExpr(t, mutated);
						collectMutatedInExpr(f, mutated);
					case REStructLit(_, fs, sp):
						for (f in fs) collectMutatedInExpr(f.value, mutated);
						if (sp != null) collectMutatedInExpr(sp, mutated);
					case REStructEnumMatch(subj, arms):
						collectMutatedInExpr(subj, mutated);
						for (a in arms) collectMutatedInExpr(a.value, mutated);
					case REStaticMutexGet(_):
				};
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
		}
	}

	function isKnownMutatingMethod(name:String):Bool {
		return name == "push" || name == "pop" || name == "shift" || name == "unshift" || name == "insert" || name == "remove"
			|| name == "clear" || name == "sort" || name == "sort_by" || name == "reverse"
			|| name == "retain" || name == "truncate" || name == "extend" || name == "swap"
			|| name == "drain" || name == "put" || name == "set" || name == "add"
			|| name == "push_str" || name == "append" || name == "resize";
	}

	function collectFreeVarsInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		params:Array<TParam<RustTyExt>>
	):Map<String, Bool> {
		var reads = new Map<String, Bool>();
		var declared = new Map<String, Bool>();
		for (p in params) declared.set(p.name, true);
		collectReadsAndDecls(stmts, reads, declared);
		var free = new Map<String, Bool>();
		for (r in reads.keys()) {
			if (!declared.exists(r)) {
				free.set(r, true);
			}
		}
		return free;
	}

	function cloneStrBoolMap(m:Map<String, Bool>):Map<String, Bool> {
		var out = new Map<String, Bool>();
		for (k in m.keys()) out.set(k, m.get(k));
		return out;
	}

	function collectReadsAndDecls(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		reads:Map<String, Bool>,
		declared:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, init, _):
					if (init != null) collectReadsInExpr(init, reads, declared);
					declared.set(n, true);
				case SAssign(t, _, v, _):
					collectReadsInExpr(t, reads, declared);
					collectReadsInExpr(v, reads, declared);
				case SExpr(e, _):
					collectReadsInExpr(e, reads, declared);
				case SIf(c, t, e, _):
					collectReadsInExpr(c, reads, declared);
					collectReadsAndDecls(t, reads, cloneStrBoolMap(declared));
					if (e != null) collectReadsAndDecls(e, reads, cloneStrBoolMap(declared));
				case SWhile(c, b, _):
					collectReadsInExpr(c, reads, declared);
					collectReadsAndDecls(b, reads, cloneStrBoolMap(declared));
				case SDoWhile(b, c, _):
					collectReadsAndDecls(b, reads, cloneStrBoolMap(declared));
					collectReadsInExpr(c, reads, declared);
				case SForIter(v, it, b, _):
					collectReadsInExpr(it, reads, declared);
					var inner = cloneStrBoolMap(declared);
					inner.set(v, true);
					collectReadsAndDecls(b, reads, inner);
				case SForRange(v, st, en, _, b, _):
					collectReadsInExpr(st, reads, declared);
					collectReadsInExpr(en, reads, declared);
					var inner = cloneStrBoolMap(declared);
					inner.set(v, true);
					collectReadsAndDecls(b, reads, inner);
				case SSwitch(subj, arms, def, _):
					collectReadsInExpr(subj, reads, declared);
					for (a in arms) {
						var inner = cloneStrBoolMap(declared);
						collectPatternBinds(a.pattern, inner);
						if (a.guard != null) collectReadsInExpr(a.guard, reads, inner);
						collectReadsAndDecls(a.body, reads, inner);
					}
					if (def != null) collectReadsAndDecls(def, reads, cloneStrBoolMap(declared));
				case STryCatch(tb, ev, _, cb, fb, _):
					collectReadsAndDecls(tb, reads, cloneStrBoolMap(declared));
					var cInner = cloneStrBoolMap(declared);
					cInner.set(ev, true);
					collectReadsAndDecls(cb, reads, cInner);
					if (fb != null) collectReadsAndDecls(fb, reads, cloneStrBoolMap(declared));
				case SReturn(v, _):
					if (v != null) collectReadsInExpr(v, reads, declared);
				case SThrow(v, _):
					collectReadsInExpr(v, reads, declared);
				case SBlock(b, _):
					collectReadsAndDecls(b, reads, cloneStrBoolMap(declared));
				case SBreak(_) | SContinue(_) | SComment(_):
				case SExt(ext):
					switch (ext) {
						case RSLetElse(pat, init, eb):
							collectReadsInExpr(init, reads, declared);
							collectReadsAndDecls(eb, reads, cloneStrBoolMap(declared));
							collectPatternBinds(pat, declared);
						case RSMatchArmBlock(pat, g, b):
							var inner = cloneStrBoolMap(declared);
							collectPatternBinds(pat, inner);
							if (g != null) collectReadsInExpr(g, reads, inner);
							collectReadsAndDecls(b, reads, inner);
						case RSMutAssign(t, v):
							collectReadsInExpr(t, reads, declared);
							collectReadsInExpr(v, reads, declared);
						case RSLoop(b):
							collectReadsAndDecls(b, reads, cloneStrBoolMap(declared));
						case RSExprTail(e) | RSThrowPanic(e):
							collectReadsInExpr(e, reads, declared);
						case RSTryCatchPanic(tb, ev, _, cb):
							collectReadsAndDecls(tb, reads, cloneStrBoolMap(declared));
							var cInner = cloneStrBoolMap(declared);
							cInner.set(ev, true);
							collectReadsAndDecls(cb, reads, cInner);
						case RSTryCatchMultiPanic(tb, catches):
							collectReadsAndDecls(tb, reads, cloneStrBoolMap(declared));
							for (c in catches) {
								var cInner = cloneStrBoolMap(declared);
								cInner.set(c.errName, true);
								collectReadsAndDecls(c.body, reads, cInner);
							}
						case RSRecFn(rn, _, _, b):
							declared.set(rn, true);
							collectReadsAndDecls(b, reads, cloneStrBoolMap(declared));
					};
			}
		}
	}

	function collectPatternBinds(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		declared:Map<String, Bool>
	):Void {
		switch (pat) {
			case PBind(n, _):
				declared.set(n, true);
			case PEnum(_, _, args):
				for (a in args) collectPatternBinds(a, declared);
			case PRecord(fields):
				for (f in fields) collectPatternBinds(f.pattern, declared);
			case POr(patterns):
				for (p in patterns) collectPatternBinds(p, declared);
			case PWildcard | PLit(_):
		}
	}

	function collectReadsInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		reads:Map<String, Bool>,
		declared:Map<String, Bool>
	):Void {
		switch (e.kind) {
			case EIdent(n):
				if (!declared.exists(n)) reads.set(n, true);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectReadsInExpr(recv, reads, declared);
					case TCTClosure(callee): collectReadsInExpr(callee, reads, declared);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
				}
				for (a in args) collectReadsInExpr(a, reads, declared);
			case EBlockExpr(stmts, tail):
				collectReadsAndDecls(stmts, reads, declared);
				if (tail != null) collectReadsInExpr(tail, reads, declared);
			case EBinary(_, l, r):
				collectReadsInExpr(l, reads, declared);
				collectReadsInExpr(r, reads, declared);
			case EUnary(_, x) | EField(x, _) | ECast(x, _, _):
				collectReadsInExpr(x, reads, declared);
			case EIndex(x, i):
				collectReadsInExpr(x, reads, declared);
				collectReadsInExpr(i, reads, declared);
			case ECond(c, t, f):
				collectReadsInExpr(c, reads, declared);
				collectReadsInExpr(t, reads, declared);
				collectReadsInExpr(f, reads, declared);
			case EArrayLit(es) | ETupleLit(es):
				for (x in es) collectReadsInExpr(x, reads, declared);
			case ERecordLit(_, fs):
				for (f in fs) collectReadsInExpr(f.value, reads, declared);
			case ELambda(ps, _, body):
				for (p in ps) declared.set(p.name, true);
				switch (body) {
					case TLBExpr(x): collectReadsInExpr(x, reads, declared);
					case TLBBlock(ss): collectReadsAndDecls(ss, reads, declared);
				};
			case EExt(ext):
				switch (ext) {
					case RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | RERcRefCellNew(x) | REBorrowCall(x, _) | REBoxNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
						collectReadsInExpr(x, reads, declared);
					case REMoveClosure(ps, _, ss) | REBorrowClosure(ps, _, ss):
						for (p in ps) declared.set(p.name, true);
						collectReadsAndDecls(ss, reads, declared);
					case REUnsafe(ss) | REBlockUnit(ss):
						collectReadsAndDecls(ss, reads, declared);
					case REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es):
						for (x in es) collectReadsInExpr(x, reads, declared);
					case REMatchArm(subj, arms):
						collectReadsInExpr(subj, reads, declared);
						for (a in arms) {
							collectPatternBinds(a.pat, declared);
							if (a.guard != null) collectReadsInExpr(a.guard, reads, declared);
							collectReadsInExpr(a.value, reads, declared);
						}
					case REIfExpr(c, t, f):
						collectReadsInExpr(c, reads, declared);
						collectReadsInExpr(t, reads, declared);
						collectReadsInExpr(f, reads, declared);
					case REStructLit(_, fs, sp):
						for (f in fs) collectReadsInExpr(f.value, reads, declared);
						if (sp != null) collectReadsInExpr(sp, reads, declared);
					case REStructEnumMatch(subj, arms):
						collectReadsInExpr(subj, reads, declared);
						for (a in arms) {
							for (f in a.fields) declared.set(f.bind, true);
							collectReadsInExpr(a.value, reads, declared);
						}
					case REStaticMutexGet(_):
				};
			case ELit(_) | EQualifiedIdent(_, _):
		}
	}

	function rootIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EField(inner, _): rootIdent(inner);
			case EIndex(inner, _): rootIdent(inner);
			case EExt(REDeref(inner)): rootIdent(inner);
			case _: null;
		};
	}

	function containsInt(arr:Array<Int>, val:Int):Bool {
		for (v in arr) {
			if (v == val) return true;
		}
		return false;
	}

	function rewriteBorrowFnStaticMethods(
		files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		var candidates = new Map<String, BorrowFnMethodInfo>();
		var ambiguous = new Map<String, Bool>();
		for (f in files) {
			for (d in f.decls) {
				collectBorrowFnCandidatesInDecl(d, candidates, ambiguous);
			}
		}
		for (amb in ambiguous.keys()) {
			candidates.remove(amb);
		}
		if (!candidates.iterator().hasNext()) {
			return files;
		}

		var seenCalls = new Map<String, Bool>();
		var emptyEligible = new Map<String, LocalClosureInfo>();
		for (f in files) {
			for (d in f.decls) {
				validateBorrowFnCallsInDecl(d, candidates, seenCalls, emptyEligible);
			}
		}
		var toRemove:Array<String> = [];
		for (k in candidates.keys()) {
			if (!seenCalls.exists(k)) {
				toRemove.push(k);
			}
		}
		for (k in toRemove) {
			candidates.remove(k);
		}
		if (!candidates.iterator().hasNext()) {
			return files;
		}

		var emptyDirect = new Map<String, Bool>();
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (d in f.decls) {
				outDecls.push(applyBorrowFnMethodRewriteInDecl(d, candidates, emptyEligible, emptyDirect));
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
		return outFiles;
	}

	function collectBorrowFnCandidatesInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		ambiguous:Map<String, Bool>
	):Void {
		switch (decl) {
			case DClass(c):
				for (sm in c.staticMethods) {
					maybeAddBorrowFnCandidate(c.name, sm, candidates, ambiguous);
				}
			case DExt(ext):
				switch (ext) {
					case RDAttr(_, inner):
						collectBorrowFnCandidatesInDecl(inner, candidates, ambiguous);
					case RDImplBlock(typeName, _, methods, _):
						for (m in methods) {
							if (m.params.length == 0 || m.params[0].name != "self") {
								maybeAddBorrowFnCandidate(typeName, m, candidates, ambiguous);
							}
						}
					case _:
				}
			case _:
		}
	}

	function maybeAddBorrowFnCandidate(
		className:String,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		ambiguous:Map<String, Bool>
	):Void {
		if (fn.visibility == TVPublic || fn.body == null) {
			return;
		}
		var bParams:Array<Int> = [];
		var emptyEligible = new Map<String, LocalClosureInfo>();
		for (pi in 0...fn.params.length) {
			var p = fn.params[pi];
			if (extractRcDynFnInner(p.ty) != null && isOnlyCalledInStmts(fn.body, p.name, emptyEligible)) {
				bParams.push(pi);
			}
		}
		if (bParams.length == 0) {
			return;
		}
		var key = className + "::" + fn.name;
		if (candidates.exists(key)) {
			ambiguous.set(key, true);
			return;
		}
		candidates.set(key, {
			key: key,
			className: className,
			methodName: fn.name,
			borrowFnParams: bParams
		});
	}

	function validateBorrowFnCallsInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		seenCalls:Map<String, Bool>,
		emptyEligible:Map<String, LocalClosureInfo>
	):Void {
		switch (decl) {
			case DFunc(fn):
				if (fn.body != null) validateBorrowFnCallsInStmts(fn.body, candidates, seenCalls, emptyEligible);
			case DClass(c):
				if (c.ctor != null && c.ctor.body != null) validateBorrowFnCallsInStmts(c.ctor.body, candidates, seenCalls, emptyEligible);
				for (m in c.methods) if (m.body != null) validateBorrowFnCallsInStmts(m.body, candidates, seenCalls, emptyEligible);
				for (sm in c.staticMethods) if (sm.body != null) validateBorrowFnCallsInStmts(sm.body, candidates, seenCalls, emptyEligible);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in helpers) if (h.body != null) validateBorrowFnCallsInStmts(h.body, candidates, seenCalls, emptyEligible);
				for (sh in staticHelpers) if (sh.body != null) validateBorrowFnCallsInStmts(sh.body, candidates, seenCalls, emptyEligible);
				for (tc in cases) validateBorrowFnCallsInStmts(tc.body, candidates, seenCalls, emptyEligible);
			case DExt(ext):
				switch (ext) {
					case RDAttr(_, inner):
						validateBorrowFnCallsInDecl(inner, candidates, seenCalls, emptyEligible);
					case RDImplBlock(_, _, methods, _):
						for (m in methods) if (m.body != null) validateBorrowFnCallsInStmts(m.body, candidates, seenCalls, emptyEligible);
					case RDTraitImpl(_, _, _, methods):
						for (m in methods) if (m.body != null) validateBorrowFnCallsInStmts(m.body, candidates, seenCalls, emptyEligible);
					case _:
				}
			case _:
		}
	}

	function validateBorrowFnCallsInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		candidates:Map<String, BorrowFnMethodInfo>,
		seenCalls:Map<String, Bool>,
		emptyEligible:Map<String, LocalClosureInfo>
	):Void {
		for (s in stmts) validateBorrowFnCallsInStmt(s, candidates, seenCalls, emptyEligible);
	}

	function validateBorrowFnCallsInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		seenCalls:Map<String, Bool>,
		emptyEligible:Map<String, LocalClosureInfo>
	):Void {
		switch (s) {
			case SLocal(_, _, _, init, _):
				if (init != null) validateBorrowFnCallsInExpr(init, candidates, seenCalls, emptyEligible);
			case SAssign(t, _, v, _):
				validateBorrowFnCallsInExpr(t, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInExpr(v, candidates, seenCalls, emptyEligible);
			case SExpr(e, _):
				validateBorrowFnCallsInExpr(e, candidates, seenCalls, emptyEligible);
			case SReturn(e, _):
				if (e != null) validateBorrowFnCallsInExpr(e, candidates, seenCalls, emptyEligible);
			case SIf(c, tb, eb, _):
				validateBorrowFnCallsInExpr(c, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInStmts(tb, candidates, seenCalls, emptyEligible);
				if (eb != null) validateBorrowFnCallsInStmts(eb, candidates, seenCalls, emptyEligible);
			case SWhile(c, b, _):
				validateBorrowFnCallsInExpr(c, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInStmts(b, candidates, seenCalls, emptyEligible);
			case SDoWhile(b, c, _):
				validateBorrowFnCallsInStmts(b, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInExpr(c, candidates, seenCalls, emptyEligible);
			case SForIter(_, iter, b, _):
				validateBorrowFnCallsInExpr(iter, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInStmts(b, candidates, seenCalls, emptyEligible);
			case SForRange(_, st, en, _, b, _):
				validateBorrowFnCallsInExpr(st, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInExpr(en, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInStmts(b, candidates, seenCalls, emptyEligible);
			case SSwitch(subj, arms, def, _):
				validateBorrowFnCallsInExpr(subj, candidates, seenCalls, emptyEligible);
				for (a in arms) {
					if (a.guard != null) validateBorrowFnCallsInExpr(a.guard, candidates, seenCalls, emptyEligible);
					validateBorrowFnCallsInStmts(a.body, candidates, seenCalls, emptyEligible);
				}
				if (def != null) validateBorrowFnCallsInStmts(def, candidates, seenCalls, emptyEligible);
			case STryCatch(tb, _, _, cb, fb, _):
				validateBorrowFnCallsInStmts(tb, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInStmts(cb, candidates, seenCalls, emptyEligible);
				if (fb != null) validateBorrowFnCallsInStmts(fb, candidates, seenCalls, emptyEligible);
			case SBlock(b, _):
				validateBorrowFnCallsInStmts(b, candidates, seenCalls, emptyEligible);
			case SBreak(_) | SContinue(_) | SComment(_):
			case SThrow(e, _):
				validateBorrowFnCallsInExpr(e, candidates, seenCalls, emptyEligible);
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, eb):
						validateBorrowFnCallsInExpr(init, candidates, seenCalls, emptyEligible);
						validateBorrowFnCallsInStmts(eb, candidates, seenCalls, emptyEligible);
					case RSMatchArmBlock(_, g, b):
						if (g != null) validateBorrowFnCallsInExpr(g, candidates, seenCalls, emptyEligible);
						validateBorrowFnCallsInStmts(b, candidates, seenCalls, emptyEligible);
					case RSMutAssign(t, v):
						validateBorrowFnCallsInExpr(t, candidates, seenCalls, emptyEligible);
						validateBorrowFnCallsInExpr(v, candidates, seenCalls, emptyEligible);
					case RSLoop(b):
						validateBorrowFnCallsInStmts(b, candidates, seenCalls, emptyEligible);
					case RSExprTail(e) | RSThrowPanic(e):
						validateBorrowFnCallsInExpr(e, candidates, seenCalls, emptyEligible);
					case RSTryCatchPanic(tb, _, _, cb):
						validateBorrowFnCallsInStmts(tb, candidates, seenCalls, emptyEligible);
						validateBorrowFnCallsInStmts(cb, candidates, seenCalls, emptyEligible);
					case RSTryCatchMultiPanic(tb, catches):
						validateBorrowFnCallsInStmts(tb, candidates, seenCalls, emptyEligible);
						for (c in catches) validateBorrowFnCallsInStmts(c.body, candidates, seenCalls, emptyEligible);
					case RSRecFn(_, _, _, b):
						validateBorrowFnCallsInStmts(b, candidates, seenCalls, emptyEligible);
				}
		}
	}

	function matchStaticCallKey(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>
	):Null<String> {
		return switch (e.kind) {
			case ECall(TCTStaticMethod(cls, m), _):
				var key = cls + "::" + m;
				candidates.exists(key) ? key : null;
			case EExt(REPathCall(segs, _)) if (segs.length >= 2):
				var key = segs[segs.length - 2] + "::" + segs[segs.length - 1];
				candidates.exists(key) ? key : null;
			case _: null;
		};
	}

	function validateCallArgsForCandidate(
		key:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		candidates:Map<String, BorrowFnMethodInfo>,
		seenCalls:Map<String, Bool>,
		emptyEligible:Map<String, LocalClosureInfo>
	):Void {
		var info = candidates.get(key);
		if (info == null) return;
		seenCalls.set(key, true);
		for (pi in info.borrowFnParams) {
			if (pi >= args.length) {
				candidates.remove(key);
				return;
			}
			var a = args[pi];
			var ok = switch (a.kind) {
				case EExt(RERcRefCellNew(inner)):
					switch (inner.kind) {
						case EExt(REMoveClosure(ps, _, b)) if (isClosureBodyReadOnly(ps, b, emptyEligible)): true;
						case _: false;
					}
				case _: false;
			};
			if (!ok) {
				candidates.remove(key);
				return;
			}
		}
	}

	function validateBorrowFnCallsInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		seenCalls:Map<String, Bool>,
		emptyEligible:Map<String, LocalClosureInfo>
	):Void {
		switch (e.kind) {
			case ECall(target, args):
				var key = matchStaticCallKey(e, candidates);
				if (key != null) {
					validateCallArgsForCandidate(key, args, candidates, seenCalls, emptyEligible);
				}
				switch (target) {
					case TCTMethod(recv, _): validateBorrowFnCallsInExpr(recv, candidates, seenCalls, emptyEligible);
					case TCTClosure(cl): validateBorrowFnCallsInExpr(cl, candidates, seenCalls, emptyEligible);
					case _:
				}
				for (a in args) validateBorrowFnCallsInExpr(a, candidates, seenCalls, emptyEligible);
			case EBlockExpr(stmts, tail):
				validateBorrowFnCallsInStmts(stmts, candidates, seenCalls, emptyEligible);
				if (tail != null) validateBorrowFnCallsInExpr(tail, candidates, seenCalls, emptyEligible);
			case EBinary(_, l, r):
				validateBorrowFnCallsInExpr(l, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInExpr(r, candidates, seenCalls, emptyEligible);
			case EUnary(_, x) | EField(x, _) | ECast(x, _, _):
				validateBorrowFnCallsInExpr(x, candidates, seenCalls, emptyEligible);
			case EIndex(x, i):
				validateBorrowFnCallsInExpr(x, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInExpr(i, candidates, seenCalls, emptyEligible);
			case ECond(c, t, f):
				validateBorrowFnCallsInExpr(c, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInExpr(t, candidates, seenCalls, emptyEligible);
				validateBorrowFnCallsInExpr(f, candidates, seenCalls, emptyEligible);
			case EArrayLit(es) | ETupleLit(es):
				for (x in es) validateBorrowFnCallsInExpr(x, candidates, seenCalls, emptyEligible);
			case ERecordLit(_, fs):
				for (f in fs) validateBorrowFnCallsInExpr(f.value, candidates, seenCalls, emptyEligible);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(x): validateBorrowFnCallsInExpr(x, candidates, seenCalls, emptyEligible);
					case TLBBlock(ss): validateBorrowFnCallsInStmts(ss, candidates, seenCalls, emptyEligible);
				}
			case EExt(ext):
				switch (ext) {
					case REPathCall(_, args):
						var key = matchStaticCallKey(e, candidates);
						if (key != null) {
							validateCallArgsForCandidate(key, args, candidates, seenCalls, emptyEligible);
						}
						for (a in args) validateBorrowFnCallsInExpr(a, candidates, seenCalls, emptyEligible);
					case RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | RERcRefCellNew(x) | REBorrowCall(x, _) | REBoxNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
						validateBorrowFnCallsInExpr(x, candidates, seenCalls, emptyEligible);
					case REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss) | REUnsafe(ss) | REBlockUnit(ss):
						validateBorrowFnCallsInStmts(ss, candidates, seenCalls, emptyEligible);
					case REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es):
						for (x in es) validateBorrowFnCallsInExpr(x, candidates, seenCalls, emptyEligible);
					case REMatchArm(subj, arms):
						validateBorrowFnCallsInExpr(subj, candidates, seenCalls, emptyEligible);
						for (a in arms) {
							if (a.guard != null) validateBorrowFnCallsInExpr(a.guard, candidates, seenCalls, emptyEligible);
							validateBorrowFnCallsInExpr(a.value, candidates, seenCalls, emptyEligible);
						}
					case REIfExpr(c, t, f):
						validateBorrowFnCallsInExpr(c, candidates, seenCalls, emptyEligible);
						validateBorrowFnCallsInExpr(t, candidates, seenCalls, emptyEligible);
						validateBorrowFnCallsInExpr(f, candidates, seenCalls, emptyEligible);
					case REStructLit(_, fs, sp):
						for (f in fs) validateBorrowFnCallsInExpr(f.value, candidates, seenCalls, emptyEligible);
						if (sp != null) validateBorrowFnCallsInExpr(sp, candidates, seenCalls, emptyEligible);
					case REStructEnumMatch(subj, arms):
						validateBorrowFnCallsInExpr(subj, candidates, seenCalls, emptyEligible);
						for (a in arms) validateBorrowFnCallsInExpr(a.value, candidates, seenCalls, emptyEligible);
					case REStaticMutexGet(_):
				}
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
		}
	}

	function applyBorrowFnMethodRewriteInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		emptyEligible:Map<String, LocalClosureInfo>,
		emptyDirect:Map<String, Bool>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DFunc(fn):
				DFunc(applyBorrowFnMethodRewriteInFunc(null, fn, candidates, emptyEligible, emptyDirect));
			case DClass(c):
				var ctor = c.ctor != null ? applyBorrowFnMethodRewriteInFunc(null, c.ctor, candidates, emptyEligible, emptyDirect) : null;
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) methods.push(applyBorrowFnMethodRewriteInFunc(null, m, candidates, emptyEligible, emptyDirect));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in c.staticMethods) staticMethods.push(applyBorrowFnMethodRewriteInFunc(c.name, sm, candidates, emptyEligible, emptyDirect));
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
					ctor: ctor,
					fields: c.fields,
					methods: methods,
					statics: c.statics,
					staticMethods: staticMethods,
					span: c.span
				});
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var oh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) oh.push(applyBorrowFnMethodRewriteInFunc(null, h, candidates, emptyEligible, emptyDirect));
				var osh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sh in staticHelpers) osh.push(applyBorrowFnMethodRewriteInFunc(null, sh, candidates, emptyEligible, emptyDirect));
				var oc:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					oc.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rewriteCallSitesInStmts(tc.body, candidates, emptyEligible, emptyDirect),
						span: tc.span
					});
				}
				DTestSuite(name, oh, osh, oc, span);
			case DExt(ext):
				switch (ext) {
					case RDAttr(attr, inner):
						DExt(RDAttr(attr, applyBorrowFnMethodRewriteInDecl(inner, candidates, emptyEligible, emptyDirect)));
					case RDImplBlock(typeName, typeParams, methods, consts):
						var om:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (m in methods) {
							var cls = (m.params.length == 0 || m.params[0].name != "self") ? typeName : null;
							om.push(applyBorrowFnMethodRewriteInFunc(cls, m, candidates, emptyEligible, emptyDirect));
						}
						DExt(RDImplBlock(typeName, typeParams, om, consts));
					case RDTraitImpl(traitName, typeName, typeParams, methods):
						var om:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (m in methods) om.push(applyBorrowFnMethodRewriteInFunc(null, m, candidates, emptyEligible, emptyDirect));
						DExt(RDTraitImpl(traitName, typeName, typeParams, om));
					case _: decl;
				}
			case _: decl;
		};
	}

	function applyBorrowFnMethodRewriteInFunc(
		ownerClass:Null<String>,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		emptyEligible:Map<String, LocalClosureInfo>,
		emptyDirect:Map<String, Bool>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		var key = ownerClass != null ? (ownerClass + "::" + fn.name) : null;
		var info = (key != null && candidates.exists(key)) ? candidates.get(key) : null;
		var newParams = fn.params;
		var bodyDirect = emptyDirect;
		if (info != null) {
			newParams = [];
			bodyDirect = new Map<String, Bool>();
			for (pi in 0...fn.params.length) {
				var p = fn.params[pi];
				if (containsInt(info.borrowFnParams, pi)) {
					var inner = extractRcDynFnInner(p.ty);
					if (inner != null) {
						bodyDirect.set(p.name, true);
						newParams.push({
							name: p.name,
							label: p.label,
							ty: TTyExt(RTRef(true, null, inner)),
							isMutable: p.isMutable,
							isOptional: p.isOptional,
							isInout: p.isInout,
							defaultExpr: p.defaultExpr,
							span: p.span
						});
						lastRewrittenCount = lastRewrittenCount + 1;
						continue;
					}
				}
				newParams.push(p);
			}
		}
		var newBody = fn.body;
		if (bodyDirect.iterator().hasNext()) {
			newBody = rewriteStmtsInner(newBody, emptyEligible, bodyDirect);
		}
		newBody = rewriteCallSitesInStmts(newBody, candidates, emptyEligible, emptyDirect);
		return {
			name: fn.name,
			visibility: fn.visibility,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			typeParams: fn.typeParams,
			params: newParams,
			retType: fn.retType,
			body: newBody,
			span: fn.span
		};
	}

	function rewriteCallSitesInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		candidates:Map<String, BorrowFnMethodInfo>,
		emptyEligible:Map<String, LocalClosureInfo>,
		emptyDirect:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) out.push(rewriteCallSitesInStmt(s, candidates, emptyEligible, emptyDirect));
		return out;
	}

	function rewriteCallSitesInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		emptyEligible:Map<String, LocalClosureInfo>,
		emptyDirect:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? rewriteCallSitesInExpr(init, candidates, emptyEligible, emptyDirect) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteCallSitesInExpr(t, candidates, emptyEligible, emptyDirect), op, rewriteCallSitesInExpr(v, candidates, emptyEligible, emptyDirect), sp);
			case SExpr(e, sp):
				SExpr(rewriteCallSitesInExpr(e, candidates, emptyEligible, emptyDirect), sp);
			case SReturn(e, sp):
				SReturn(e != null ? rewriteCallSitesInExpr(e, candidates, emptyEligible, emptyDirect) : null, sp);
			case SIf(c, tb, eb, sp):
				SIf(
					rewriteCallSitesInExpr(c, candidates, emptyEligible, emptyDirect),
					rewriteCallSitesInStmts(tb, candidates, emptyEligible, emptyDirect),
					eb != null ? rewriteCallSitesInStmts(eb, candidates, emptyEligible, emptyDirect) : null,
					sp
				);
			case SWhile(c, b, sp):
				SWhile(rewriteCallSitesInExpr(c, candidates, emptyEligible, emptyDirect), rewriteCallSitesInStmts(b, candidates, emptyEligible, emptyDirect), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(rewriteCallSitesInStmts(b, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(c, candidates, emptyEligible, emptyDirect), sp);
			case SForIter(v, iter, b, sp):
				SForIter(v, rewriteCallSitesInExpr(iter, candidates, emptyEligible, emptyDirect), rewriteCallSitesInStmts(b, candidates, emptyEligible, emptyDirect), sp);
			case SForRange(v, st, en, inc, b, sp):
				SForRange(v, rewriteCallSitesInExpr(st, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(en, candidates, emptyEligible, emptyDirect), inc, rewriteCallSitesInStmts(b, candidates, emptyEligible, emptyDirect), sp);
			case SSwitch(subj, arms, def, sp):
				var na = [];
				for (a in arms) {
					na.push({
						pattern: a.pattern,
						guard: a.guard != null ? rewriteCallSitesInExpr(a.guard, candidates, emptyEligible, emptyDirect) : null,
						body: rewriteCallSitesInStmts(a.body, candidates, emptyEligible, emptyDirect)
					});
				}
				SSwitch(rewriteCallSitesInExpr(subj, candidates, emptyEligible, emptyDirect), na, def != null ? rewriteCallSitesInStmts(def, candidates, emptyEligible, emptyDirect) : null, sp);
			case STryCatch(tb, ev, et, cb, fb, sp):
				STryCatch(rewriteCallSitesInStmts(tb, candidates, emptyEligible, emptyDirect), ev, et, rewriteCallSitesInStmts(cb, candidates, emptyEligible, emptyDirect), fb != null ? rewriteCallSitesInStmts(fb, candidates, emptyEligible, emptyDirect) : null, sp);
			case SBlock(b, sp):
				SBlock(rewriteCallSitesInStmts(b, candidates, emptyEligible, emptyDirect), sp);
			case SBreak(_) | SContinue(_) | SComment(_): s;
			case SThrow(e, sp):
				SThrow(rewriteCallSitesInExpr(e, candidates, emptyEligible, emptyDirect), sp);
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(p, init, eb):
						RSLetElse(p, rewriteCallSitesInExpr(init, candidates, emptyEligible, emptyDirect), rewriteCallSitesInStmts(eb, candidates, emptyEligible, emptyDirect));
					case RSMatchArmBlock(p, g, b):
						RSMatchArmBlock(p, g != null ? rewriteCallSitesInExpr(g, candidates, emptyEligible, emptyDirect) : null, rewriteCallSitesInStmts(b, candidates, emptyEligible, emptyDirect));
					case RSMutAssign(t, v):
						RSMutAssign(rewriteCallSitesInExpr(t, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(v, candidates, emptyEligible, emptyDirect));
					case RSLoop(b):
						RSLoop(rewriteCallSitesInStmts(b, candidates, emptyEligible, emptyDirect));
					case RSExprTail(e):
						RSExprTail(rewriteCallSitesInExpr(e, candidates, emptyEligible, emptyDirect));
					case RSThrowPanic(e):
						RSThrowPanic(rewriteCallSitesInExpr(e, candidates, emptyEligible, emptyDirect));
					case RSTryCatchPanic(tb, ev, et, cb):
						RSTryCatchPanic(rewriteCallSitesInStmts(tb, candidates, emptyEligible, emptyDirect), ev, et, rewriteCallSitesInStmts(cb, candidates, emptyEligible, emptyDirect));
					case RSTryCatchMultiPanic(tb, catches):
						var nc:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
						for (c in catches) nc.push({errName: c.errName, catchType: c.catchType, body: rewriteCallSitesInStmts(c.body, candidates, emptyEligible, emptyDirect)});
						RSTryCatchMultiPanic(rewriteCallSitesInStmts(tb, candidates, emptyEligible, emptyDirect), nc);
					case RSRecFn(rn, rp, rr, rb):
						RSRecFn(rn, rp, rr, rewriteCallSitesInStmts(rb, candidates, emptyEligible, emptyDirect));
				});
		};
	}

	function rewriteCallArgsForCandidate(
		key:Null<String>,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		candidates:Map<String, BorrowFnMethodInfo>,
		emptyEligible:Map<String, LocalClosureInfo>,
		emptyDirect:Map<String, Bool>
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var info = (key != null && candidates.exists(key)) ? candidates.get(key) : null;
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (ai in 0...args.length) {
			var a = args[ai];
			if (info != null && containsInt(info.borrowFnParams, ai)) {
				var rw = rewriteInlineClosureToRefBorrow(a, emptyEligible, emptyDirect);
				if (rw != null) {
					out.push(rw);
					continue;
				}
			}
			out.push(rewriteCallSitesInExpr(a, candidates, emptyEligible, emptyDirect));
		}
		return out;
	}

	function rewriteCallSitesInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Map<String, BorrowFnMethodInfo>,
		emptyEligible:Map<String, LocalClosureInfo>,
		emptyDirect:Map<String, Bool>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var k = switch (e.kind) {
			case ECall(target, args):
				var key = matchStaticCallKey(e, candidates);
				var rt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(rewriteCallSitesInExpr(recv, candidates, emptyEligible, emptyDirect), m);
					case TCTClosure(cl): TCTClosure(rewriteCallSitesInExpr(cl, candidates, emptyEligible, emptyDirect));
					case other: other;
				};
				ECall(rt, rewriteCallArgsForCandidate(key, args, candidates, emptyEligible, emptyDirect));
			case EBlockExpr(stmts, tail):
				EBlockExpr(rewriteCallSitesInStmts(stmts, candidates, emptyEligible, emptyDirect), tail != null ? rewriteCallSitesInExpr(tail, candidates, emptyEligible, emptyDirect) : null);
			case EBinary(op, l, r):
				EBinary(op, rewriteCallSitesInExpr(l, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(r, candidates, emptyEligible, emptyDirect));
			case EUnary(op, x):
				EUnary(op, rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
			case EField(x, f):
				EField(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect), f);
			case ECast(x, ty, ck):
				ECast(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect), ty, ck);
			case EIndex(x, i):
				EIndex(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(i, candidates, emptyEligible, emptyDirect));
			case ECond(c, t, f):
				ECond(rewriteCallSitesInExpr(c, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(t, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(f, candidates, emptyEligible, emptyDirect));
			case EArrayLit(es):
				var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (x in es) out.push(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
				EArrayLit(out);
			case ETupleLit(es):
				var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (x in es) out.push(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
				ETupleLit(out);
			case ERecordLit(n, fs):
				var out:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fs) out.push({name: f.name, value: rewriteCallSitesInExpr(f.value, candidates, emptyEligible, emptyDirect)});
				ERecordLit(n, out);
			case EExt(ext):
				EExt(switch (ext) {
					case REPathCall(segs, args):
						var key = matchStaticCallKey(e, candidates);
						REPathCall(segs, rewriteCallArgsForCandidate(key, args, candidates, emptyEligible, emptyDirect));
					case RERef(isMut, x): RERef(isMut, rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
					case REDeref(x): REDeref(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
					case REClone(x): REClone(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
					case RETryOp(x): RETryOp(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
					case RERcRefCellNew(x): RERcRefCellNew(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
					case REBorrowCall(x, m): REBorrowCall(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect), m);
					case REBoxNew(x): REBoxNew(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
					case REVecWithCapacity(x): REVecWithCapacity(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
					case REStaticMutexSet(n, x): REStaticMutexSet(n, rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
					case REMoveClosure(ps, rt, ss): REMoveClosure(ps, rt, rewriteCallSitesInStmts(ss, candidates, emptyEligible, emptyDirect));
					case REBorrowClosure(ps, rt, ss): REBorrowClosure(ps, rt, rewriteCallSitesInStmts(ss, candidates, emptyEligible, emptyDirect));
					case REUnsafe(ss): REUnsafe(rewriteCallSitesInStmts(ss, candidates, emptyEligible, emptyDirect));
					case REBlockUnit(ss): REBlockUnit(rewriteCallSitesInStmts(ss, candidates, emptyEligible, emptyDirect));
					case REVecMacro(es):
						var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (x in es) out.push(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
						REVecMacro(out);
					case RESliceLit(es):
						var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (x in es) out.push(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
						RESliceLit(out);
					case REFormatMacro(fmt, es):
						var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (x in es) out.push(rewriteCallSitesInExpr(x, candidates, emptyEligible, emptyDirect));
						REFormatMacro(fmt, out);
					case REMatchArm(subj, arms):
						var na:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (a in arms) na.push({pat: a.pat, guard: a.guard != null ? rewriteCallSitesInExpr(a.guard, candidates, emptyEligible, emptyDirect) : null, value: rewriteCallSitesInExpr(a.value, candidates, emptyEligible, emptyDirect)});
						REMatchArm(rewriteCallSitesInExpr(subj, candidates, emptyEligible, emptyDirect), na);
					case REIfExpr(c, t, f):
						REIfExpr(rewriteCallSitesInExpr(c, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(t, candidates, emptyEligible, emptyDirect), rewriteCallSitesInExpr(f, candidates, emptyEligible, emptyDirect));
					case REStructLit(n, fs, sp):
						var out:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (f in fs) out.push({name: f.name, value: rewriteCallSitesInExpr(f.value, candidates, emptyEligible, emptyDirect)});
						REStructLit(n, out, sp != null ? rewriteCallSitesInExpr(sp, candidates, emptyEligible, emptyDirect) : null);
					case REStructEnumMatch(subj, arms):
						var na:Array<brbr.targets.rust.ast.RustExt.RustStructEnumArm> = [];
						for (a in arms) na.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rewriteCallSitesInExpr(a.value, candidates, emptyEligible, emptyDirect)});
						REStructEnumMatch(rewriteCallSitesInExpr(subj, candidates, emptyEligible, emptyDirect), na);
					case other: other;
				});
			case other: other;
		};
		return CoreAst.mkExpr(k, e.ty, e.span);
	}

	function isMutatingVecMethod(m:String):Bool {
		return m == "push" || m == "pop" || m == "insert" || m == "remove" || m == "swap_remove"
			|| m == "clear" || m == "retain" || m == "truncate" || m == "sort" || m == "sort_by"
			|| m == "reverse" || m == "append" || m == "extend" || m == "swap" || m == "resize" || m == "resize_with"
			|| m == "set" || m == "splice" || m == "reserve";
	}

	function isCopyScalarType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyFloat(_, _): true;
			case TTyScalar(TSString | TSBytes | TSVoid): false;
			case TTyScalar(_): true;
			case _: false;
		};
	}

	function collectSharedMutScalarCaptures(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		closures:Map<String, LocalClosureInfo>,
		eligible:Map<String, LocalClosureInfo>
	):Map<String, Bool> {
		var scalarLocals = new Map<String, Bool>();
		for (s in body) {
			switch (s) {
				case SLocal(n, ty, _, init, _) if (init != null && isCopyScalarType(ty)):
					scalarLocals.set(n, true);
				case _:
			}
		}
		if (!scalarLocals.iterator().hasNext()) return new Map<String, Bool>();
		var out = new Map<String, Bool>();
		for (cname in closures.keys()) {
			if (eligible.exists(cname)) continue;
			var info = closures.get(cname);
			var cMut = new Map<String, Bool>();
			collectMutatedInStmts(info.body, cMut);
			var fvs = collectFreeVarsInStmts(info.body, info.params);
			for (fv in fvs.keys()) {
				if (scalarLocals.exists(fv) && cMut.exists(fv)) {
					out.set(fv, true);
				}
			}
		}
		return out;
	}

	function wrapSharedMutScalarCaptures(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		names:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) wrapSharedScalarStmt(s, names)];
	}

	function wrapSharedScalarStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		names:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, mut, init, sp):
				if (names.exists(n) && init != null) {
					var newTy = ty != null ? TTyExt(RTRcRefCell(ty)) : null;
					var newInit = CoreAst.mkExpr(EExt(RERcRefCellNew(wrapSharedScalarExpr(init, names))), newTy, sp);
					SLocal(n, newTy, TMLet, newInit, sp);
				} else {
					SLocal(n, ty, mut, init != null ? wrapSharedScalarExpr(init, names) : null, sp);
				}
			case SAssign(lhs, op, rhs, sp):
				var newLhs = switch (lhs.kind) {
					case EIdent(id) if (names.exists(id)):
						CoreAst.mkExpr(EExt(REDeref(wrapSharedVecBorrow(lhs, true))), lhs.ty, lhs.span);
					case _:
						wrapSharedScalarExpr(lhs, names);
				};
				SAssign(newLhs, op, wrapSharedScalarExpr(rhs, names), sp);
			case SExpr(e, sp): SExpr(wrapSharedScalarExpr(e, names), sp);
			case SReturn(e, sp): SReturn(e != null ? wrapSharedScalarExpr(e, names) : null, sp);
			case SIf(c, t, f, sp): SIf(wrapSharedScalarExpr(c, names), wrapSharedMutScalarCaptures(t, names), f != null ? wrapSharedMutScalarCaptures(f, names) : null, sp);
			case SWhile(c, b, sp): SWhile(wrapSharedScalarExpr(c, names), wrapSharedMutScalarCaptures(b, names), sp);
			case SDoWhile(b, c, sp): SDoWhile(wrapSharedMutScalarCaptures(b, names), wrapSharedScalarExpr(c, names), sp);
			case SForIter(v, it, b, sp): SForIter(v, wrapSharedScalarExpr(it, names), wrapSharedMutScalarCaptures(b, names), sp);
			case SForRange(v, st, en, inc, b, sp): SForRange(v, wrapSharedScalarExpr(st, names), wrapSharedScalarExpr(en, names), inc, wrapSharedMutScalarCaptures(b, names), sp);
			case SBlock(b, sp): SBlock(wrapSharedMutScalarCaptures(b, names), sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(wrapSharedScalarExpr(subj, names), [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? wrapSharedScalarExpr(a.guard, names) : null, body: wrapSharedMutScalarCaptures(a.body, names)}], def != null ? wrapSharedMutScalarCaptures(def, names) : null, sp);
			case SExt(ext):
				switch (ext) {
					case RSExprTail(e): SExt(RSExprTail(wrapSharedScalarExpr(e, names)));
					case RSLetElse(p, init, eb): SExt(RSLetElse(p, wrapSharedScalarExpr(init, names), wrapSharedMutScalarCaptures(eb, names)));
					case RSMatchArmBlock(p, g, b): SExt(RSMatchArmBlock(p, g != null ? wrapSharedScalarExpr(g, names) : null, wrapSharedMutScalarCaptures(b, names)));
					case RSMutAssign(t, v):
						var nt = switch (t.kind) {
							case EIdent(id) if (names.exists(id)):
								CoreAst.mkExpr(EExt(REDeref(wrapSharedVecBorrow(t, true))), t.ty, t.span);
							case _: wrapSharedScalarExpr(t, names);
						};
						SExt(RSMutAssign(nt, wrapSharedScalarExpr(v, names)));
					case RSLoop(b): SExt(RSLoop(wrapSharedMutScalarCaptures(b, names)));
					case RSThrowPanic(e): SExt(RSThrowPanic(wrapSharedScalarExpr(e, names)));
					case _: s;
				}
			case _: s;
		};
	}

	function wrapSharedScalarExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		names:Map<String, Bool>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIdent(id) if (names.exists(id)):
				CoreAst.mkExpr(EExt(REDeref(wrapSharedVecBorrow(e, false))), e.ty, e.span);
			case ECall(target, args):
				var na = [for (a in args) wrapSharedScalarExpr(a, names)];
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(wrapSharedScalarExpr(recv, names), m);
					case TCTClosure(cal): TCTClosure(wrapSharedScalarExpr(cal, names));
					case _: target;
				};
				CoreAst.mkExpr(ECall(nt, na), e.ty, e.span);
			case EField(recv, field):
				CoreAst.mkExpr(EField(wrapSharedScalarExpr(recv, names), field), e.ty, e.span);
			case EIndex(recv, idx):
				CoreAst.mkExpr(EIndex(wrapSharedScalarExpr(recv, names), wrapSharedScalarExpr(idx, names)), e.ty, e.span);
			case EArrayLit(elems):
				CoreAst.mkExpr(EArrayLit([for (el in elems) wrapSharedScalarExpr(el, names)]), e.ty, e.span);
			case ETupleLit(elems):
				CoreAst.mkExpr(ETupleLit([for (el in elems) wrapSharedScalarExpr(el, names)]), e.ty, e.span);
			case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, wrapSharedScalarExpr(l, names), wrapSharedScalarExpr(r, names)), e.ty, e.span);
			case EUnary(op, x): CoreAst.mkExpr(EUnary(op, wrapSharedScalarExpr(x, names)), e.ty, e.span);
			case ECond(c, t, f): CoreAst.mkExpr(ECond(wrapSharedScalarExpr(c, names), wrapSharedScalarExpr(t, names), wrapSharedScalarExpr(f, names)), e.ty, e.span);
			case ECast(x, ty, k): CoreAst.mkExpr(ECast(wrapSharedScalarExpr(x, names), ty, k), e.ty, e.span);
			case EBlockExpr(ss, tail): CoreAst.mkExpr(EBlockExpr(wrapSharedMutScalarCaptures(ss, names), tail != null ? wrapSharedScalarExpr(tail, names) : null), e.ty, e.span);
			case ERecordLit(tn, fs): CoreAst.mkExpr(ERecordLit(tn, [for (f in fs) {name: f.name, value: wrapSharedScalarExpr(f.value, names)}]), e.ty, e.span);
			case EExt(ext):
				var ne = switch (ext) {
					case RERef(isMut, inner): RERef(isMut, wrapSharedScalarExpr(inner, names));
					case REDeref(inner): REDeref(wrapSharedScalarExpr(inner, names));
					case REClone(inner): REClone(wrapSharedScalarExpr(inner, names));
					case RETryOp(inner): RETryOp(wrapSharedScalarExpr(inner, names));
					case REVecWithCapacity(inner): REVecWithCapacity(wrapSharedScalarExpr(inner, names));
					case REBoxNew(inner): REBoxNew(wrapSharedScalarExpr(inner, names));
					case RERcRefCellNew(inner): RERcRefCellNew(wrapSharedScalarExpr(inner, names));
					case REBorrowCall(inner, isMut): REBorrowCall(wrapSharedScalarExpr(inner, names), isMut);
					case REPathCall(segs, args): REPathCall(segs, [for (a in args) wrapSharedScalarExpr(a, names)]);
					case REVecMacro(args): REVecMacro([for (a in args) wrapSharedScalarExpr(a, names)]);
					case RESliceLit(args): RESliceLit([for (a in args) wrapSharedScalarExpr(a, names)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) wrapSharedScalarExpr(a, names)]);
					case REStructLit(tn, fs, sp): REStructLit(tn, [for (f in fs) {name: f.name, value: wrapSharedScalarExpr(f.value, names)}], sp != null ? wrapSharedScalarExpr(sp, names) : null);
					case REMatchArm(subj, arms): REMatchArm(wrapSharedScalarExpr(subj, names), [for (a in arms) {pat: a.pat, guard: a.guard != null ? wrapSharedScalarExpr(a.guard, names) : null, value: wrapSharedScalarExpr(a.value, names)}]);
					case REStructEnumMatch(subj, arms): REStructEnumMatch(wrapSharedScalarExpr(subj, names), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: wrapSharedScalarExpr(a.value, names)}]);
					case REIfExpr(c, t, f): REIfExpr(wrapSharedScalarExpr(c, names), wrapSharedScalarExpr(t, names), wrapSharedScalarExpr(f, names));
					case REMoveClosure(ps, rt, b):
						var fvs = collectFreeVarsInStmts(b, ps);
						var clones:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var innerNames = new Map<String, Bool>();
						for (k in names.keys()) {
							var shadowed = false;
							for (p in ps) if (p.name == k) { shadowed = true; break; }
							if (!shadowed) innerNames.set(k, true);
						}
						var clo = CoreAst.mkExpr(EExt(REMoveClosure(ps, rt, wrapSharedMutScalarCaptures(b, innerNames))), e.ty, e.span);
						for (fv in fvs.keys()) {
							if (innerNames.exists(fv)) {
								clones.push(SLocal(fv, null, TMLet, CoreAst.mkExpr(EExt(REPathCall(["std::rc::Rc", "clone"], [CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EIdent(fv), null, e.span))), null, e.span)])), null, e.span), e.span));
							}
						}
						return clones.length > 0 ? CoreAst.mkExpr(EBlockExpr(clones, clo), e.ty, e.span) : clo;
					case REBorrowClosure(ps, rt, b):
						var innerNames = new Map<String, Bool>();
						for (k in names.keys()) {
							var shadowed = false;
							for (p in ps) if (p.name == k) { shadowed = true; break; }
							if (!shadowed) innerNames.set(k, true);
						}
						REBorrowClosure(ps, rt, wrapSharedMutScalarCaptures(b, innerNames));
					case REBlockUnit(b): REBlockUnit(wrapSharedMutScalarCaptures(b, names));
					case _: ext;
				};
				CoreAst.mkExpr(EExt(ne), e.ty, e.span);
			case _: e;
		};
	}

	function collectSharedMutVecCaptures(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		closures:Map<String, LocalClosureInfo>,
		eligible:Map<String, LocalClosureInfo>
	):Map<String, Bool> {
		var vecLocals = new Map<String, Bool>();
		for (s in body) {
			switch (s) {
				case SLocal(n, ty, _, init, _) if (init != null && ty != null):
					switch (ty) {
						case TTyArray(_, _): vecLocals.set(n, true);
						case _:
					}
				case _:
			}
		}
		var out = new Map<String, Bool>();
		for (cname in closures.keys()) {
			if (eligible.exists(cname)) continue;
			var info = closures.get(cname);
			var cMut = new Map<String, Bool>();
			collectMutatedInStmts(info.body, cMut);
			var fvs = collectFreeVarsInStmts(info.body, info.params);
			for (fv in fvs.keys()) {
				if (vecLocals.exists(fv) && cMut.exists(fv)) {
					out.set(fv, true);
				}
			}
		}
		return out;
	}

	function wrapSharedMutVecCaptures(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		names:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) wrapSharedVecStmt(s, names)];
	}

	function wrapSharedVecBorrow(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, isMut:Bool):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return CoreAst.mkExpr(EExt(REBorrowCall(e, isMut)), e.ty, e.span);
	}

	function wrapSharedVecStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		names:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, mut, init, sp):
				if (names.exists(n) && init != null) {
					var newTy = ty != null ? TTyExt(RTRcRefCell(ty)) : null;
					var newInit = CoreAst.mkExpr(EExt(RERcRefCellNew(wrapSharedVecExpr(init, names))), newTy, sp);
					SLocal(n, newTy, TMLet, newInit, sp);
				} else {
					var nextInit = init;
					if (init != null) {
						switch (init.kind) {
							case EIdent(id) | EExt(REClone({kind: EIdent(id)})) if (names.exists(id)):
								var bareId = CoreAst.mkExpr(EIdent(id), null, init.span);
								nextInit = CoreAst.mkExpr(EExt(REClone(wrapSharedVecBorrow(bareId, false))), ty, init.span);
							case _:
								nextInit = wrapSharedVecExpr(init, names);
						}
					}
					SLocal(n, ty, mut, nextInit, sp);
				}
			case SAssign(lhs, op, rhs, sp):
				SAssign(wrapSharedVecMutTarget(lhs, names), op, wrapSharedVecExpr(rhs, names), sp);
			case SExpr(e, sp): SExpr(wrapSharedVecExpr(e, names), sp);
			case SReturn(e, sp):
				var re = e != null ? switch (e.kind) {
					case EIdent(id) if (names.exists(id)):
						CoreAst.mkExpr(EExt(REClone(wrapSharedVecBorrow(e, false))), e.ty, e.span);
					case _:
						wrapSharedVecExpr(e, names);
				} : null;
				SReturn(re, sp);
			case SIf(c, t, f, sp): SIf(wrapSharedVecExpr(c, names), wrapSharedMutVecCaptures(t, names), f != null ? wrapSharedMutVecCaptures(f, names) : null, sp);
			case SWhile(c, b, sp): SWhile(wrapSharedVecExpr(c, names), wrapSharedMutVecCaptures(b, names), sp);
			case SDoWhile(b, c, sp): SDoWhile(wrapSharedMutVecCaptures(b, names), wrapSharedVecExpr(c, names), sp);
			case SForIter(v, it, b, sp): SForIter(v, wrapSharedVecExpr(it, names), wrapSharedMutVecCaptures(b, names), sp);
			case SForRange(v, st, en, inc, b, sp): SForRange(v, wrapSharedVecExpr(st, names), wrapSharedVecExpr(en, names), inc, wrapSharedMutVecCaptures(b, names), sp);
			case SBlock(b, sp): SBlock(wrapSharedMutVecCaptures(b, names), sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(wrapSharedVecExpr(subj, names), [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? wrapSharedVecExpr(a.guard, names) : null, body: wrapSharedMutVecCaptures(a.body, names)}], def != null ? wrapSharedMutVecCaptures(def, names) : null, sp);
			case SExt(ext):
				switch (ext) {
					case RSExprTail(e): SExt(RSExprTail(wrapSharedVecExpr(e, names)));
					case RSMutAssign(lhs, rhs): SExt(RSMutAssign(wrapSharedVecMutTarget(lhs, names), wrapSharedVecExpr(rhs, names)));
					case RSLoop(b): SExt(RSLoop(wrapSharedMutVecCaptures(b, names)));
					case RSLetElse(pat, init, eb): SExt(RSLetElse(pat, wrapSharedVecExpr(init, names), wrapSharedMutVecCaptures(eb, names)));
					case RSMatchArmBlock(pat, g, b): SExt(RSMatchArmBlock(pat, g != null ? wrapSharedVecExpr(g, names) : null, wrapSharedMutVecCaptures(b, names)));
					case RSTryCatchPanic(tb, en, ct, cb): SExt(RSTryCatchPanic(wrapSharedMutVecCaptures(tb, names), en, ct, wrapSharedMutVecCaptures(cb, names)));
					case RSTryCatchMultiPanic(tb, cs): SExt(RSTryCatchMultiPanic(wrapSharedMutVecCaptures(tb, names), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: wrapSharedMutVecCaptures(c.body, names)}]));
					case _: s;
				}
			case _: s;
		};
	}

	function wrapSharedVecMutTarget(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		names:Map<String, Bool>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIdent(id) if (names.exists(id)):
				wrapSharedVecBorrow(e, true);
			case EExt(REBorrowCall(inner, false)):
				CoreAst.mkExpr(EExt(REBorrowCall(inner, true)), e.ty, e.span);
			case EIndex(r, idx):
				CoreAst.mkExpr(EIndex(wrapSharedVecMutTarget(r, names), wrapSharedVecExpr(idx, names)), e.ty, e.span);
			case EField(r, f):
				CoreAst.mkExpr(EField(wrapSharedVecMutTarget(r, names), f), e.ty, e.span);
			case _:
				wrapSharedVecExpr(e, names);
		};
	}

	function wrapSharedVecExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		names:Map<String, Bool>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case ECall(target, args):
				var na = [for (a in args) switch (a.kind) {
					case EIdent(id) if (names.exists(id)):
						CoreAst.mkExpr(EExt(REClone(wrapSharedVecBorrow(a, false))), a.ty, a.span);
					case _:
						wrapSharedVecExpr(a, names);
				}];
				var nt = switch (target) {
					case TCTMethod(recv, m):
						var nr = isMutatingVecMethod(m)
							? wrapSharedVecMutTarget(recv, names)
							: switch (recv.kind) {
								case EIdent(id) if (names.exists(id)): wrapSharedVecBorrow(recv, false);
								case _: wrapSharedVecExpr(recv, names);
							};
						TCTMethod(nr, m);
					case TCTClosure(cal): TCTClosure(wrapSharedVecExpr(cal, names));
					case _: target;
				};
				CoreAst.mkExpr(ECall(nt, na), e.ty, e.span);
			case EField(recv, field):
				CoreAst.mkExpr(EField(wrapSharedVecExpr(recv, names), field), e.ty, e.span);
			case EIndex(recv, idx):
				var nr = switch (recv.kind) {
					case EIdent(id) if (names.exists(id)): wrapSharedVecBorrow(recv, false);
					case _: wrapSharedVecExpr(recv, names);
				};
				CoreAst.mkExpr(EIndex(nr, wrapSharedVecExpr(idx, names)), e.ty, e.span);
			case EArrayLit(elems):
				CoreAst.mkExpr(EArrayLit([for (el in elems) wrapSharedVecExpr(el, names)]), e.ty, e.span);
			case ETupleLit(elems):
				CoreAst.mkExpr(ETupleLit([for (el in elems) wrapSharedVecExpr(el, names)]), e.ty, e.span);
			case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, wrapSharedVecExpr(l, names), wrapSharedVecExpr(r, names)), e.ty, e.span);
			case EUnary(op, x): CoreAst.mkExpr(EUnary(op, wrapSharedVecExpr(x, names)), e.ty, e.span);
			case ECond(c, t, f): CoreAst.mkExpr(ECond(wrapSharedVecExpr(c, names), wrapSharedVecExpr(t, names), wrapSharedVecExpr(f, names)), e.ty, e.span);
			case ECast(x, ty, k): CoreAst.mkExpr(ECast(wrapSharedVecExpr(x, names), ty, k), e.ty, e.span);
			case EBlockExpr(ss, tail): CoreAst.mkExpr(EBlockExpr(wrapSharedMutVecCaptures(ss, names), tail != null ? wrapSharedVecExpr(tail, names) : null), e.ty, e.span);
			case EExt(ext):
				var ne = switch (ext) {
					case RERef(isMut, inner):
						switch (inner.kind) {
							case EIdent(id) if (names.exists(id)):
								RERef(isMut, CoreAst.mkExpr(EExt(REDeref(wrapSharedVecBorrow(inner, isMut))), inner.ty, inner.span));
							case _: RERef(isMut, wrapSharedVecExpr(inner, names));
						}
					case REDeref(inner): REDeref(wrapSharedVecExpr(inner, names));
					case REClone(inner):
						switch (inner.kind) {
							case EIdent(id) if (names.exists(id)):
								REClone(wrapSharedVecBorrow(inner, false));
							case _: REClone(wrapSharedVecExpr(inner, names));
						}
					case RETryOp(inner): RETryOp(wrapSharedVecExpr(inner, names));
					case REVecWithCapacity(inner): REVecWithCapacity(wrapSharedVecExpr(inner, names));
					case REBoxNew(inner): REBoxNew(wrapSharedVecExpr(inner, names));
					case RERcRefCellNew(inner): RERcRefCellNew(wrapSharedVecExpr(inner, names));
					case REBorrowCall(inner, isMut): REBorrowCall(wrapSharedVecExpr(inner, names), isMut);
					case REPathCall(segs, args): REPathCall(segs, [for (a in args) wrapSharedVecExpr(a, names)]);
					case REVecMacro(args): REVecMacro([for (a in args) wrapSharedVecExpr(a, names)]);
					case RESliceLit(args): RESliceLit([for (a in args) wrapSharedVecExpr(a, names)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) wrapSharedVecExpr(a, names)]);
					case REStructLit(tn, fs, sp): REStructLit(tn, [for (f in fs) {
						var fv = switch (f.value.kind) {
							case EIdent(id) if (names.exists(id)):
								CoreAst.mkExpr(EExt(REClone(wrapSharedVecBorrow(f.value, false))), f.value.ty, f.value.span);
							case _:
								wrapSharedVecExpr(f.value, names);
						};
						{name: f.name, value: fv};
					}], sp != null ? wrapSharedVecExpr(sp, names) : null);
					case REMatchArm(subj, arms): REMatchArm(wrapSharedVecExpr(subj, names), [for (a in arms) {pat: a.pat, guard: a.guard != null ? wrapSharedVecExpr(a.guard, names) : null, value: wrapSharedVecExpr(a.value, names)}]);
					case REStructEnumMatch(subj, arms): REStructEnumMatch(wrapSharedVecExpr(subj, names), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: wrapSharedVecExpr(a.value, names)}]);
					case REIfExpr(c, t, f): REIfExpr(wrapSharedVecExpr(c, names), wrapSharedVecExpr(t, names), wrapSharedVecExpr(f, names));
					case REMoveClosure(ps, rt, b):
						var innerNames = cloneStrBoolMap(names);
						for (p in ps) innerNames.remove(p.name);
						REMoveClosure(ps, rt, wrapSharedMutVecCaptures(b, innerNames));
					case REBorrowClosure(ps, rt, b):
						var innerNames = cloneStrBoolMap(names);
						for (p in ps) innerNames.remove(p.name);
						REBorrowClosure(ps, rt, wrapSharedMutVecCaptures(b, innerNames));
					case REBlockUnit(b): REBlockUnit(wrapSharedMutVecCaptures(b, names));
					case _: ext;
				};
				CoreAst.mkExpr(EExt(ne), e.ty, e.span);
			case _: e;
		};
	}
}

package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt.RustDeclExt;
import brbr.targets.rust.ast.RustExt.RustExprExt;
import brbr.targets.rust.ast.RustExt.RustPatternUtil;
import brbr.targets.rust.ast.RustExt.RustStmtExt;
import brbr.targets.rust.ast.RustExt.RustTyExt;

/**
 * Widens immutable local bindings initialized from Haxe `Math.floor`,
 * `Math.ceil`, or `Math.round` (including conditional expressions whose
 * branches are such calls) from `i32` to `f64` when the local is cast back
 * to `f64` in the same block.
 *
 * In Haxe on JS and interp targets, `Math.floor`/`Math.ceil`/`Math.round`
 * retain full IEEE-754 double precision even when the Haxe signature types
 * them as `Int`. Unwrapping the premature `as i32` on the binding preserves
 * values above 2^31 - 1 for float comparisons and casts while keeping
 * explicit `as i32` casts at integer-typed uses.
 */
class RustMathFloatWidenPass {
	static final F64_TY:TType<RustTyExt> = TTyFloat(64, bir.IrTypes.FloatRole.FRNone);
	static final I32_TY:TType<RustTyExt> = TTyScalar(TSInt32);
	static var fnFloatParams:Map<String, Array<Bool>> = new Map<String, Array<Bool>>();
	static var ambiguousFnNames:Map<String, Bool> = new Map<String, Bool>();

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		fnFloatParams = new Map<String, Array<Bool>>();
		ambiguousFnNames = new Map<String, Bool>();
		collectProgramFloatParams(prog);
		var files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in prog.files) {
			var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (d in file.decls) {
				decls.push(rwDecl(d));
			}
			files.push({
				moduleName: file.moduleName,
				outputPath: file.outputPath,
				isTest: file.isTest,
				headerComments: file.headerComments,
				imports: file.imports,
				requiredHelpers: file.requiredHelpers,
				decls: decls
			});
		}
		return {
			target: prog.target,
			files: files,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			externBindings: prog.externBindings,
			accessGrants: prog.accessGrants
		};
	}

	static function boolArraysEqual(a:Array<Bool>, b:Array<Bool>):Bool {
		if (a.length != b.length) return false;
		for (i in 0...a.length) if (a[i] != b[i]) return false;
		return true;
	}

	static function recordFloatParams(key:String, flags:Array<Bool>, isBare:Bool):Void {
		if (isBare && ambiguousFnNames.exists(key)) return;
		var existing = fnFloatParams.get(key);
		if (existing == null) {
			fnFloatParams.set(key, flags);
		} else if (isBare && !boolArraysEqual(existing, flags)) {
			ambiguousFnNames.set(key, true);
			fnFloatParams.remove(key);
		}
	}

	static function recordFuncFloatParams(ownerFull:Null<String>, ownerShort:Null<String>, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var flags:Array<Bool> = [for (p in fn.params) isFloatTy(p.ty)];
		if (ownerFull != null && ownerFull.length > 0) recordFloatParams(ownerFull + "." + fn.name, flags, false);
		if (ownerShort != null && ownerShort.length > 0) recordFloatParams(ownerShort + "." + fn.name, flags, false);
		recordFloatParams(fn.name, flags, true);
	}

	static function collectDeclFloatParams(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (d) {
			case DClass(c):
				for (m in c.methods) recordFuncFloatParams(c.fullName, c.name, m);
				for (m in c.staticMethods) recordFuncFloatParams(c.fullName, c.name, m);
			case DFunc(fn):
				recordFuncFloatParams(null, null, fn);
			case DTestSuite(_, helpers, staticHelpers, _, _):
				for (h in helpers) recordFuncFloatParams(null, null, h);
				for (h in staticHelpers) recordFuncFloatParams(null, null, h);
			case DExt(RDAttr(_, inner)):
				collectDeclFloatParams(inner);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				var dot = typeName.lastIndexOf(".");
				var shortName = dot >= 0 ? typeName.substr(dot + 1) : typeName;
				for (m in methods) recordFuncFloatParams(typeName, shortName, m);
			case DExt(RDTraitImpl(_, typeName, _, methods)):
				var dot = typeName.lastIndexOf(".");
				var shortName = dot >= 0 ? typeName.substr(dot + 1) : typeName;
				for (m in methods) recordFuncFloatParams(typeName, shortName, m);
			case _:
		}
	}

	static function collectProgramFloatParams(prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		for (file in prog.files) {
			for (d in file.decls) {
				collectDeclFloatParams(d);
			}
		}
	}

	static function lookupCallFloatParams(t:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>):Null<Array<Bool>> {
		return switch (t) {
			case TCTFreeFunc(fnName, modName):
				var hit = (modName != null && modName.length > 0) ? fnFloatParams.get(modName + "." + fnName) : null;
				hit != null ? hit : fnFloatParams.get(fnName);
			case TCTStaticMethod(typeName, m):
				var hit = fnFloatParams.get(typeName + "." + m);
				if (hit != null) return hit;
				var dot = typeName.lastIndexOf(".");
				if (dot >= 0) {
					hit = fnFloatParams.get(typeName.substr(dot + 1) + "." + m);
					if (hit != null) return hit;
				}
				fnFloatParams.get(m);
			case TCTMethod(_, m):
				fnFloatParams.get(m);
			case _:
				null;
		};
	}

	static function lookupPathFloatParams(segments:Array<String>):Null<Array<Bool>> {
		if (segments.length == 0) return null;
		var hit = fnFloatParams.get(segments.join("."));
		if (hit != null) return hit;
		if (segments.length >= 2) {
			hit = fnFloatParams.get(segments[segments.length - 2] + "." + segments[segments.length - 1]);
			if (hit != null) return hit;
		}
		return fnFloatParams.get(segments[segments.length - 1]);
	}

	static function rwDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(c):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) methods.push(rwFunc(m));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.staticMethods) staticMethods.push(rwFunc(m));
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
					ctor: c.ctor != null ? rwFunc(c.ctor) : null,
					fields: c.fields,
					methods: methods,
					statics: c.statics,
					staticMethods: staticMethods,
					span: c.span
				});
			case DFunc(fn):
				DFunc(rwFunc(fn));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var nh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) nh.push(rwFunc(h));
				var nsh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in staticHelpers) nsh.push(rwFunc(h));
				var nc:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					nc.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rwStmtList(tc.body),
						span: tc.span
					});
				}
				DTestSuite(name, nh, nsh, nc, span);
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rwDecl(inner)));
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				var nm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) nm.push(rwFunc(m));
				DExt(RDImplBlock(typeName, typeParams, nm, consts));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				var nm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) nm.push(rwFunc(m));
				DExt(RDTraitImpl(traitName, typeName, typeParams, nm));
			case _: decl;
		};
	}

	static function rwFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: rwStmtList(fn.body),
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function isI32Ty(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSInt32): true;
			case _: false;
		};
	}

	static function isFloatTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyFloat(_, _): true;
			case _: false;
		};
	}

	static function isMathRoundingIntExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Bool {
		return switch (e.kind) {
			case ECast(inner, targetTy, TCNumeric):
				isI32Ty(targetTy) && isFloatTy(inner.ty) && switch (inner.kind) {
					case ECall(TCTMethod(_, "floor" | "ceil" | "round"), []): true;
					case _: false;
				};
			case ECond(_, thenExpr, elseExpr):
				isMathRoundingIntExpr(thenExpr) && isMathRoundingIntExpr(elseExpr);
			case EExt(REIfExpr(_, thenExpr, elseExpr)):
				isMathRoundingIntExpr(thenExpr) && isMathRoundingIntExpr(elseExpr);
			case _: false;
		};
	}

	static function stripMathIntCast(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case ECast(inner, targetTy, TCNumeric):
				if (isI32Ty(targetTy) && isFloatTy(inner.ty)) {
					CoreAst.mkExpr(inner.kind, F64_TY, e.span);
				} else {
					e;
				}
			case ECond(cond, thenExpr, elseExpr):
				CoreAst.mkExpr(
					ECond(cond, stripMathIntCast(thenExpr), stripMathIntCast(elseExpr)),
					F64_TY,
					e.span
				);
			case EExt(REIfExpr(cond, thenExpr, elseExpr)):
				CoreAst.mkExpr(
					EExt(REIfExpr(cond, stripMathIntCast(thenExpr), stripMathIntCast(elseExpr))),
					F64_TY,
					e.span
				);
			case _: e;
		};
	}

	static function rwStmtList(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (s) {
				case SLocal(name, ty, mutability, init, span):
					if (init != null && isI32Ty(ty != null ? ty : init.ty) && isMathRoundingIntExpr(init)) {
						var tail = stmts.slice(i + 1);
						if (!hasDisqualifyingUseInList(tail, name) && hasFloatCastUseInList(tail, name)) {
							out.push(SLocal(name, F64_TY, mutability, stripMathIntCast(init), span));
							var widened = widenVarInList(tail, name);
							for (ws in rwStmtList(widened)) {
								out.push(ws);
							}
							return out;
						}
					}
					out.push(rwStmt(s));
				case _:
					out.push(rwStmt(s));
			}
			i = i + 1;
		}
		return out;
	}

	static function rwStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(name, ty, mutability, init, span):
				SLocal(name, ty, mutability, init != null ? rwExpr(init) : null, span);
			case SAssign(target, op, value, span):
				SAssign(rwExpr(target), op, rwExpr(value), span);
			case SExpr(expr, span):
				SExpr(rwExpr(expr), span);
			case SIf(cond, thenBranch, elseBranch, span):
				SIf(rwExpr(cond), rwStmtList(thenBranch), elseBranch != null ? rwStmtList(elseBranch) : null, span);
			case SWhile(cond, body, span):
				SWhile(rwExpr(cond), rwStmtList(body), span);
			case SDoWhile(body, cond, span):
				SDoWhile(rwStmtList(body), rwExpr(cond), span);
			case SForIter(itemName, iter, body, span):
				SForIter(itemName, rwExpr(iter), rwStmtList(body), span);
			case SForRange(itemName, start, end, inclusive, body, span):
				SForRange(itemName, rwExpr(start), rwExpr(end), inclusive, rwStmtList(body), span);
			case SSwitch(subject, arms, defaultArm, span):
				var newArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in arms) {
					newArms.push({
						pattern: a.pattern,
						guard: a.guard != null ? rwExpr(a.guard) : null,
						body: rwStmtList(a.body)
					});
				}
				SSwitch(rwExpr(subject), newArms, defaultArm != null ? rwStmtList(defaultArm) : null, span);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				STryCatch(
					rwStmtList(tryBody),
					errName,
					catchType,
					rwStmtList(catchBody),
					finallyBody != null ? rwStmtList(finallyBody) : null,
					span
				);
			case SReturn(value, span):
				SReturn(value != null ? rwExpr(value) : null, span);
			case SThrow(value, span):
				SThrow(rwExpr(value), span);
			case SBlock(stmts, span):
				SBlock(rwStmtList(stmts), span);
			case SBreak(_) | SContinue(_) | SComment(_) | SExt(_): s;
		};
	}

	static function rwExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk = switch (e.kind) {
			case EField(recv, name): EField(rwExpr(recv), name);
			case EIndex(recv, idx): EIndex(rwExpr(recv), rwExpr(idx));
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, m): TCTMethod(rwExpr(recv), m);
					case TCTClosure(ce): TCTClosure(rwExpr(ce));
					case _: target;
				};
				var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) na.push(rwExpr(a));
				ECall(nt, na);
			case EUnary(op, operand): EUnary(op, rwExpr(operand));
			case EBinary(op, l, r): EBinary(op, rwExpr(l), rwExpr(r));
			case EArrayLit(elems):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) ne.push(rwExpr(el));
				EArrayLit(ne);
			case ETupleLit(elems):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) ne.push(rwExpr(el));
				ETupleLit(ne);
			case ERecordLit(tn, fields):
				var nf = [];
				for (f in fields) nf.push({ name: f.name, value: rwExpr(f.value) });
				ERecordLit(tn, nf);
			case ECond(c, t, f): ECond(rwExpr(c), rwExpr(t), rwExpr(f));
			case ECast(inner, ty, k): ECast(rwExpr(inner), ty, k);
			case ELambda(params, retType, body):
				var nb = switch (body) {
					case TLBExpr(be): TLBExpr(rwExpr(be));
					case TLBBlock(bs): TLBBlock(rwStmtList(bs));
				};
				ELambda(params, retType, nb);
			case EBlockExpr(stmts, tail):
				EBlockExpr(rwStmtList(stmts), tail != null ? rwExpr(tail) : null);
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(isMut, inner): RERef(isMut, rwExpr(inner));
					case REDeref(inner): REDeref(rwExpr(inner));
					case REClone(inner): REClone(rwExpr(inner));
					case _: ext;
				});
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): e.kind;
		};
		return CoreAst.mkExpr(nk, e.ty, e.span);
	}

	static function hasDisqualifyingUseInList(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, init, _):
					if (init != null && hasDisqualifyingUseInExpr(init, name)) return true;
					if (n == name) return false;
				case SAssign(target, _, value, _):
					if (switch (target.kind) { case EIdent(n): n == name; case _: false; }) return true;
					if (hasDisqualifyingUseInExpr(target, name)) return true;
					if (hasDisqualifyingUseInExpr(value, name)) return true;
				case SExpr(e, _):
					if (hasDisqualifyingUseInExpr(e, name)) return true;
				case SIf(c, t, f, _):
					if (hasDisqualifyingUseInExpr(c, name)) return true;
					if (hasDisqualifyingUseInList(t, name)) return true;
					if (f != null && hasDisqualifyingUseInList(f, name)) return true;
				case SWhile(c, b, _):
					if (hasDisqualifyingUseInExpr(c, name) || hasDisqualifyingUseInList(b, name)) return true;
				case SDoWhile(b, c, _):
					if (hasDisqualifyingUseInList(b, name) || hasDisqualifyingUseInExpr(c, name)) return true;
				case SForIter(itN, iter, b, _):
					if (hasDisqualifyingUseInExpr(iter, name)) return true;
					if (itN != name && hasDisqualifyingUseInList(b, name)) return true;
				case SForRange(itN, st, en, _, b, _):
					if (hasDisqualifyingUseInExpr(st, name) || hasDisqualifyingUseInExpr(en, name)) return true;
					if (itN != name && hasDisqualifyingUseInList(b, name)) return true;
				case SSwitch(subj, arms, def, _):
					if (hasDisqualifyingUseInExpr(subj, name)) return true;
					for (a in arms) {
						var binds:Array<String> = [];
						RustPatternUtil.collectPatternBindings(a.pattern, binds);
						if (binds.indexOf(name) >= 0) continue;
						if (a.guard != null && hasDisqualifyingUseInExpr(a.guard, name)) return true;
						if (hasDisqualifyingUseInList(a.body, name)) return true;
					}
					if (def != null && hasDisqualifyingUseInList(def, name)) return true;
				case SReturn(v, _):
					if (v != null && hasDisqualifyingUseInExpr(v, name)) return true;
				case SThrow(v, _):
					if (hasDisqualifyingUseInExpr(v, name)) return true;
				case SBlock(b, _):
					if (hasDisqualifyingUseInList(b, name)) return true;
				case STryCatch(tb, en, _, cb, fb, _):
					if (hasDisqualifyingUseInList(tb, name)) return true;
					if (en != name && hasDisqualifyingUseInList(cb, name)) return true;
					if (fb != null && hasDisqualifyingUseInList(fb, name)) return true;
				case SBreak(_) | SContinue(_) | SComment(_):
				case SExt(ext):
					switch (ext) {
						case RSLetElse(pat, init, elseBody):
							if (hasDisqualifyingUseInExpr(init, name)) return true;
							var binds:Array<String> = [];
							RustPatternUtil.collectPatternBindings(pat, binds);
							if (binds.indexOf(name) >= 0) return true;
							if (hasDisqualifyingUseInList(elseBody, name)) return true;
						case RSMatchArmBlock(pat, guard, body):
							var binds:Array<String> = [];
							RustPatternUtil.collectPatternBindings(pat, binds);
							if (binds.indexOf(name) < 0) {
								if (guard != null && hasDisqualifyingUseInExpr(guard, name)) return true;
								if (hasDisqualifyingUseInList(body, name)) return true;
							}
						case RSMutAssign(target, value):
							if (hasDisqualifyingUseInExpr(target, name) || hasDisqualifyingUseInExpr(value, name)) return true;
						case RSLoop(body):
							if (hasDisqualifyingUseInList(body, name)) return true;
						case RSExprTail(expr):
							if (hasDisqualifyingUseInExpr(expr, name)) return true;
						case RSThrowPanic(value):
							if (hasDisqualifyingUseInExpr(value, name)) return true;
						case RSTryCatchPanic(tryBody, errName, _, catchBody):
							if (hasDisqualifyingUseInList(tryBody, name)) return true;
							if (errName != name && hasDisqualifyingUseInList(catchBody, name)) return true;
						case RSTryCatchMultiPanic(tryBody, catches):
							if (hasDisqualifyingUseInList(tryBody, name)) return true;
							for (c in catches) {
								if (c.errName != name && hasDisqualifyingUseInList(c.body, name)) return true;
							}
						case RSRecFn(fnName, params, _, body):
							var shadowed = fnName == name;
							if (!shadowed) for (p in params) if (p.name == name) { shadowed = true; break; }
							if (!shadowed && hasDisqualifyingUseInList(body, name)) return true;
					}
			}
		}
		return false;
	}

	static function hasDisqualifyingUseInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (e.kind) {
			case EExt(RERef(_, inner)):
				switch (inner.kind) {
					case EIdent(n): n == name;
					case _: hasDisqualifyingUseInExpr(inner, name);
				};
			case EExt(REDeref(inner) | REClone(inner)):
				hasDisqualifyingUseInExpr(inner, name);
			case EField(recv, _): hasDisqualifyingUseInExpr(recv, name);
			case EIndex(r, i): hasDisqualifyingUseInExpr(r, name) || hasDisqualifyingUseInExpr(i, name);
			case ECall(t, args):
				var bad = switch (t) {
					case TCTMethod(r, _): hasDisqualifyingUseInExpr(r, name);
					case TCTClosure(ce): hasDisqualifyingUseInExpr(ce, name);
					case _: false;
				};
				if (bad) return true;
				for (a in args) if (hasDisqualifyingUseInExpr(a, name)) return true;
				false;
			case EUnary(_, op): hasDisqualifyingUseInExpr(op, name);
			case EBinary(_, l, r): hasDisqualifyingUseInExpr(l, name) || hasDisqualifyingUseInExpr(r, name);
			case EArrayLit(els) | ETupleLit(els):
				for (el in els) if (hasDisqualifyingUseInExpr(el, name)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (hasDisqualifyingUseInExpr(f.value, name)) return true;
				false;
			case ECond(c, t, f):
				hasDisqualifyingUseInExpr(c, name) || hasDisqualifyingUseInExpr(t, name) || hasDisqualifyingUseInExpr(f, name);
			case ECast(inner, _, _): hasDisqualifyingUseInExpr(inner, name);
			case ELambda(params, _, body):
				for (p in params) if (p.name == name) return false;
				switch (body) {
					case TLBExpr(be): hasDisqualifyingUseInExpr(be, name);
					case TLBBlock(bs): hasDisqualifyingUseInList(bs, name);
				};
			case EBlockExpr(stmts, tail):
				hasDisqualifyingUseInList(stmts, name) || (tail != null && hasDisqualifyingUseInExpr(tail, name));
			case EExt(REIfExpr(c, t, f)):
				hasDisqualifyingUseInExpr(c, name) || hasDisqualifyingUseInExpr(t, name) || hasDisqualifyingUseInExpr(f, name);
			case EExt(REStaticMutexGet(_)):
				false;
			case EExt(RETryOp(inner) | REBoxNew(inner) | RERcRefCellNew(inner) | REVecWithCapacity(inner) | REStaticMutexSet(_, inner)):
				hasDisqualifyingUseInExpr(inner, name);
			case EExt(REBorrowCall(recv, _)):
				switch (recv.kind) {
					case EIdent(n): n == name;
					case _: hasDisqualifyingUseInExpr(recv, name);
				};
			case EExt(REMoveClosure(params, _, body) | REBorrowClosure(params, _, body)):
				for (p in params) if (p.name == name) return false;
				hasDisqualifyingUseInList(body, name);
			case EExt(REVecMacro(elems) | RESliceLit(elems) | REFormatMacro(_, elems) | REPathCall(_, elems)):
				for (el in elems) if (hasDisqualifyingUseInExpr(el, name)) return true;
				false;
			case EExt(REMatchArm(subj, arms)):
				if (hasDisqualifyingUseInExpr(subj, name)) return true;
				for (a in arms) {
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pat, binds);
					if (binds.indexOf(name) >= 0) continue;
					if (a.guard != null && hasDisqualifyingUseInExpr(a.guard, name)) return true;
					if (hasDisqualifyingUseInExpr(a.value, name)) return true;
				}
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (hasDisqualifyingUseInExpr(f.value, name)) return true;
				spread != null && hasDisqualifyingUseInExpr(spread, name);
			case EExt(REUnsafe(body) | REBlockUnit(body)):
				hasDisqualifyingUseInList(body, name);
			case EExt(REStructEnumMatch(subj, arms)):
				if (hasDisqualifyingUseInExpr(subj, name)) return true;
				for (a in arms) {
					var shadowed = false;
					for (f in a.fields) if (f.bind == name) { shadowed = true; break; }
					if (!shadowed && hasDisqualifyingUseInExpr(a.value, name)) return true;
				}
				false;
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): false;
		};
	}

	static function hasFloatCastUseInList(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, init, _):
					if (init != null && hasFloatCastUseInExpr(init, name)) return true;
					if (n == name) return false;
				case SAssign(t, _, v, _):
					if (hasFloatCastUseInExpr(t, name) || hasFloatCastUseInExpr(v, name)) return true;
				case SExpr(e, _):
					if (hasFloatCastUseInExpr(e, name)) return true;
				case SIf(c, t, f, _):
					if (hasFloatCastUseInExpr(c, name) || hasFloatCastUseInList(t, name) || (f != null && hasFloatCastUseInList(f, name))) return true;
				case SWhile(c, b, _):
					if (hasFloatCastUseInExpr(c, name) || hasFloatCastUseInList(b, name)) return true;
				case SDoWhile(b, c, _):
					if (hasFloatCastUseInList(b, name) || hasFloatCastUseInExpr(c, name)) return true;
				case SForIter(itN, iter, b, _):
					if (hasFloatCastUseInExpr(iter, name)) return true;
					if (itN != name && hasFloatCastUseInList(b, name)) return true;
				case SForRange(itN, st, en, _, b, _):
					if (hasFloatCastUseInExpr(st, name) || hasFloatCastUseInExpr(en, name)) return true;
					if (itN != name && hasFloatCastUseInList(b, name)) return true;
				case SSwitch(subj, arms, def, _):
					if (hasFloatCastUseInExpr(subj, name)) return true;
					for (a in arms) {
						var binds:Array<String> = [];
						RustPatternUtil.collectPatternBindings(a.pattern, binds);
						if (binds.indexOf(name) >= 0) continue;
						if (a.guard != null && hasFloatCastUseInExpr(a.guard, name)) return true;
						if (hasFloatCastUseInList(a.body, name)) return true;
					}
					if (def != null && hasFloatCastUseInList(def, name)) return true;
				case SReturn(v, _):
					if (v != null && hasFloatCastUseInExpr(v, name)) return true;
				case SThrow(v, _):
					if (hasFloatCastUseInExpr(v, name)) return true;
				case SBlock(b, _):
					if (hasFloatCastUseInList(b, name)) return true;
				case STryCatch(tb, en, _, cb, fb, _):
					if (hasFloatCastUseInList(tb, name)) return true;
					if (en != name && hasFloatCastUseInList(cb, name)) return true;
					if (fb != null && hasFloatCastUseInList(fb, name)) return true;
				case SBreak(_) | SContinue(_) | SComment(_):
				case SExt(ext):
					switch (ext) {
						case RSLetElse(pat, init, elseBody):
							if (hasFloatCastUseInExpr(init, name)) return true;
							var binds:Array<String> = [];
							RustPatternUtil.collectPatternBindings(pat, binds);
							if (binds.indexOf(name) >= 0) return false;
							if (hasFloatCastUseInList(elseBody, name)) return true;
						case RSMatchArmBlock(pat, guard, body):
							var binds:Array<String> = [];
							RustPatternUtil.collectPatternBindings(pat, binds);
							if (binds.indexOf(name) < 0) {
								if (guard != null && hasFloatCastUseInExpr(guard, name)) return true;
								if (hasFloatCastUseInList(body, name)) return true;
							}
						case RSMutAssign(target, value):
							if (hasFloatCastUseInExpr(target, name) || hasFloatCastUseInExpr(value, name)) return true;
						case RSLoop(body):
							if (hasFloatCastUseInList(body, name)) return true;
						case RSExprTail(expr):
							if (hasFloatCastUseInExpr(expr, name)) return true;
						case RSThrowPanic(value):
							if (hasFloatCastUseInExpr(value, name)) return true;
						case RSTryCatchPanic(tryBody, errName, _, catchBody):
							if (hasFloatCastUseInList(tryBody, name)) return true;
							if (errName != name && hasFloatCastUseInList(catchBody, name)) return true;
						case RSTryCatchMultiPanic(tryBody, catches):
							if (hasFloatCastUseInList(tryBody, name)) return true;
							for (c in catches) {
								if (c.errName != name && hasFloatCastUseInList(c.body, name)) return true;
							}
						case RSRecFn(fnName, params, _, body):
							var shadowed = fnName == name;
							if (!shadowed) for (p in params) if (p.name == name) { shadowed = true; break; }
							if (!shadowed && hasFloatCastUseInList(body, name)) return true;
					}
			}
		}
		return false;
	}

	static function hasFloatCastUseInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (e.kind) {
			case ECast(inner, targetTy, TCNumeric):
				if (isFloatTy(targetTy) && switch (inner.kind) { case EIdent(n): n == name; case _: false; }) {
					true;
				} else {
					hasFloatCastUseInExpr(inner, name);
				}
			case ECast(inner, _, _):
				hasFloatCastUseInExpr(inner, name);
			case EField(r, _): hasFloatCastUseInExpr(r, name);
			case EIndex(r, i): hasFloatCastUseInExpr(r, name) || hasFloatCastUseInExpr(i, name);
			case ECall(t, args):
				var hit = switch (t) {
					case TCTMethod(r, _): hasFloatCastUseInExpr(r, name);
					case TCTClosure(ce): hasFloatCastUseInExpr(ce, name);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (hasFloatCastUseInExpr(a, name)) return true;
				false;
			case EUnary(_, op): hasFloatCastUseInExpr(op, name);
			case EBinary(_, l, r):
				if ((isFloatTy(r.ty) && switch (l.kind) { case EIdent(n): n == name; case _: false; })
					|| (isFloatTy(l.ty) && switch (r.kind) { case EIdent(n): n == name; case _: false; })) {
					true;
				} else {
					hasFloatCastUseInExpr(l, name) || hasFloatCastUseInExpr(r, name);
				}
			case EArrayLit(els) | ETupleLit(els):
				for (el in els) if (hasFloatCastUseInExpr(el, name)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (hasFloatCastUseInExpr(f.value, name)) return true;
				false;
			case ECond(c, t, f):
				hasFloatCastUseInExpr(c, name) || hasFloatCastUseInExpr(t, name) || hasFloatCastUseInExpr(f, name);
			case ELambda(params, _, body):
				for (p in params) if (p.name == name) return false;
				switch (body) {
					case TLBExpr(be): hasFloatCastUseInExpr(be, name);
					case TLBBlock(bs): hasFloatCastUseInList(bs, name);
				};
			case EBlockExpr(stmts, tail):
				hasFloatCastUseInList(stmts, name) || (tail != null && hasFloatCastUseInExpr(tail, name));
			case EExt(RERef(_, i) | REDeref(i) | REClone(i) | RETryOp(i) | REBoxNew(i) | RERcRefCellNew(i) | REBorrowCall(i, _) | REVecWithCapacity(i) | REStaticMutexSet(_, i)):
				hasFloatCastUseInExpr(i, name);
			case EExt(REIfExpr(c, t, f)):
				hasFloatCastUseInExpr(c, name) || hasFloatCastUseInExpr(t, name) || hasFloatCastUseInExpr(f, name);
			case EExt(REMoveClosure(params, _, body) | REBorrowClosure(params, _, body)):
				for (p in params) if (p.name == name) return false;
				hasFloatCastUseInList(body, name);
			case EExt(REVecMacro(elems) | RESliceLit(elems) | REFormatMacro(_, elems) | REPathCall(_, elems)):
				for (el in elems) if (hasFloatCastUseInExpr(el, name)) return true;
				false;
			case EExt(REMatchArm(subj, arms)):
				if (hasFloatCastUseInExpr(subj, name)) return true;
				for (a in arms) {
					var binds:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pat, binds);
					if (binds.indexOf(name) >= 0) continue;
					if (a.guard != null && hasFloatCastUseInExpr(a.guard, name)) return true;
					if (hasFloatCastUseInExpr(a.value, name)) return true;
				}
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (hasFloatCastUseInExpr(f.value, name)) return true;
				spread != null && hasFloatCastUseInExpr(spread, name);
			case EExt(REUnsafe(body) | REBlockUnit(body)):
				hasFloatCastUseInList(body, name);
			case EExt(REStructEnumMatch(subj, arms)):
				if (hasFloatCastUseInExpr(subj, name)) return true;
				for (a in arms) {
					var shadowed = false;
					for (f in a.fields) if (f.bind == name) { shadowed = true; break; }
					if (!shadowed && hasFloatCastUseInExpr(a.value, name)) return true;
				}
				false;
			case EExt(REStaticMutexGet(_)) | ELit(_) | EIdent(_) | EQualifiedIdent(_, _): false;
		};
	}

	static function widenVarInList(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (s) {
				case SLocal(n, ty, mut, init, span):
					out.push(SLocal(n, ty, mut, init != null ? widenVarInExpr(init, name) : null, span));
					if (n == name) {
						var j = i + 1;
						while (j < stmts.length) {
							out.push(stmts[j]);
							j = j + 1;
						}
						return out;
					}
				case SAssign(t, op, v, span):
					out.push(SAssign(widenVarInExpr(t, name), op, widenVarInExpr(v, name), span));
				case SExpr(e, span):
					out.push(SExpr(widenVarInExpr(e, name), span));
				case SIf(c, t, f, span):
					out.push(SIf(widenVarInExpr(c, name), widenVarInList(t, name), f != null ? widenVarInList(f, name) : null, span));
				case SWhile(c, b, span):
					out.push(SWhile(widenVarInExpr(c, name), widenVarInList(b, name), span));
				case SDoWhile(b, c, span):
					out.push(SDoWhile(widenVarInList(b, name), widenVarInExpr(c, name), span));
				case SForIter(itN, iter, b, span):
					out.push(SForIter(itN, widenVarInExpr(iter, name), itN != name ? widenVarInList(b, name) : b, span));
				case SForRange(itN, st, en, inc, b, span):
					out.push(SForRange(itN, widenVarInExpr(st, name), widenVarInExpr(en, name), inc, itN != name ? widenVarInList(b, name) : b, span));
				case SSwitch(subj, arms, def, span):
					var na:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (a in arms) {
						var binds:Array<String> = [];
						RustPatternUtil.collectPatternBindings(a.pattern, binds);
						if (binds.indexOf(name) >= 0) {
							na.push(a);
						} else {
							na.push({
								pattern: a.pattern,
								guard: a.guard != null ? widenVarInExpr(a.guard, name) : null,
								body: widenVarInList(a.body, name)
							});
						}
					}
					out.push(SSwitch(widenVarInExpr(subj, name), na, def != null ? widenVarInList(def, name) : null, span));
				case SReturn(v, span):
					out.push(SReturn(v != null ? widenVarInExpr(v, name) : null, span));
				case SThrow(v, span):
					out.push(SThrow(widenVarInExpr(v, name), span));
				case SBlock(b, span):
					out.push(SBlock(widenVarInList(b, name), span));
				case STryCatch(tb, en, ct, cb, fb, span):
					out.push(STryCatch(widenVarInList(tb, name), en, ct, en != name ? widenVarInList(cb, name) : cb, fb != null ? widenVarInList(fb, name) : null, span));
				case SBreak(_) | SContinue(_) | SComment(_):
					out.push(s);
				case SExt(ext):
					var nextExt = switch (ext) {
						case RSLetElse(pat, init, elseBody):
							RSLetElse(pat, widenVarInExpr(init, name), widenVarInList(elseBody, name));
						case RSMatchArmBlock(pat, guard, body):
							var binds:Array<String> = [];
							RustPatternUtil.collectPatternBindings(pat, binds);
							if (binds.indexOf(name) >= 0) {
								ext;
							} else {
								RSMatchArmBlock(pat, guard != null ? widenVarInExpr(guard, name) : null, widenVarInList(body, name));
							}
						case RSMutAssign(target, value):
							RSMutAssign(widenVarInExpr(target, name), widenVarInExpr(value, name));
						case RSLoop(body):
							RSLoop(widenVarInList(body, name));
						case RSExprTail(expr):
							RSExprTail(widenVarInExpr(expr, name));
						case RSThrowPanic(value):
							RSThrowPanic(widenVarInExpr(value, name));
						case RSTryCatchPanic(tryBody, errName, catchType, catchBody):
							RSTryCatchPanic(
								widenVarInList(tryBody, name),
								errName,
								catchType,
								errName != name ? widenVarInList(catchBody, name) : catchBody
							);
						case RSTryCatchMultiPanic(tryBody, catches):
							var nc = [];
							for (c in catches) {
								nc.push({
									errName: c.errName,
									catchType: c.catchType,
									body: c.errName != name ? widenVarInList(c.body, name) : c.body
								});
							}
							RSTryCatchMultiPanic(widenVarInList(tryBody, name), nc);
						case RSRecFn(fnName, params, retTy, body):
							var shadowed = fnName == name;
							if (!shadowed) for (p in params) if (p.name == name) { shadowed = true; break; }
							shadowed ? ext : RSRecFn(fnName, params, retTy, widenVarInList(body, name));
					};
					out.push(SExt(nextExt));
			}
			i = i + 1;
		}
		return out;
	}

	static function widenVarInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case ECast(inner, targetTy, TCNumeric):
				switch (inner.kind) {
					case EIdent(n) if (n == name):
						if (isFloatTy(targetTy)) {
							CoreAst.mkExpr(EIdent(name), F64_TY, e.span);
						} else {
							CoreAst.mkExpr(
								ECast(CoreAst.mkExpr(EIdent(name), F64_TY, inner.span), targetTy, TCNumeric),
								e.ty,
								e.span
							);
						}
					case _:
						CoreAst.mkExpr(ECast(widenVarInExpr(inner, name), targetTy, TCNumeric), e.ty, e.span);
				}
			case EIdent(n) if (n == name):
				CoreAst.mkExpr(
					ECast(CoreAst.mkExpr(EIdent(name), F64_TY, e.span), I32_TY, TCNumeric),
					I32_TY,
					e.span
				);
			case EField(r, fn): CoreAst.mkExpr(EField(widenVarInExpr(r, name), fn), e.ty, e.span);
			case EIndex(r, idx): CoreAst.mkExpr(EIndex(widenVarInExpr(r, name), widenVarInExpr(idx, name)), e.ty, e.span);
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, m): TCTMethod(widenVarInExpr(r, name), m);
					case TCTClosure(ce): TCTClosure(widenVarInExpr(ce, name));
					case _: t;
				};
				var paramFloats = lookupCallFloatParams(t);
				var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (ai in 0...args.length) {
					var a = args[ai];
					var expectsFloat = paramFloats != null && ai < paramFloats.length && paramFloats[ai];
					var isVar = switch (a.kind) { case EIdent(n): n == name; case _: false; };
					na.push((expectsFloat && isVar) ? CoreAst.mkExpr(EIdent(name), F64_TY, a.span) : widenVarInExpr(a, name));
				}
				CoreAst.mkExpr(ECall(nt, na), e.ty, e.span);
			case EExt(REPathCall(segments, args)):
				var paramFloats = lookupPathFloatParams(segments);
				var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (ai in 0...args.length) {
					var a = args[ai];
					var expectsFloat = paramFloats != null && ai < paramFloats.length && paramFloats[ai];
					var isVar = switch (a.kind) { case EIdent(n): n == name; case _: false; };
					na.push((expectsFloat && isVar) ? CoreAst.mkExpr(EIdent(name), F64_TY, a.span) : widenVarInExpr(a, name));
				}
				CoreAst.mkExpr(EExt(REPathCall(segments, na)), e.ty, e.span);
			case EUnary(op, operand): CoreAst.mkExpr(EUnary(op, widenVarInExpr(operand, name)), e.ty, e.span);
			case EBinary(op, l, r):
				var lIsVar = switch (l.kind) { case EIdent(n): n == name; case _: false; };
				var rIsVar = switch (r.kind) { case EIdent(n): n == name; case _: false; };
				var nl = (lIsVar && isFloatTy(r.ty)) ? CoreAst.mkExpr(EIdent(name), F64_TY, l.span) : widenVarInExpr(l, name);
				var nr = (rIsVar && isFloatTy(l.ty)) ? CoreAst.mkExpr(EIdent(name), F64_TY, r.span) : widenVarInExpr(r, name);
				CoreAst.mkExpr(EBinary(op, nl, nr), e.ty, e.span);
			case EArrayLit(els):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in els) ne.push(widenVarInExpr(el, name));
				CoreAst.mkExpr(EArrayLit(ne), e.ty, e.span);
			case ETupleLit(els):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in els) ne.push(widenVarInExpr(el, name));
				CoreAst.mkExpr(ETupleLit(ne), e.ty, e.span);
			case ERecordLit(tn, fields):
				var nf = [];
				for (f in fields) nf.push({ name: f.name, value: widenVarInExpr(f.value, name) });
				CoreAst.mkExpr(ERecordLit(tn, nf), e.ty, e.span);
			case ECond(c, t, f): CoreAst.mkExpr(ECond(widenVarInExpr(c, name), widenVarInExpr(t, name), widenVarInExpr(f, name)), e.ty, e.span);
			case ECast(inner, ty, k): CoreAst.mkExpr(ECast(widenVarInExpr(inner, name), ty, k), e.ty, e.span);
			case ELambda(params, retType, body):
				for (p in params) if (p.name == name) return e;
				var nb = switch (body) {
					case TLBExpr(be): TLBExpr(widenVarInExpr(be, name));
					case TLBBlock(bs): TLBBlock(widenVarInList(bs, name));
				};
				CoreAst.mkExpr(ELambda(params, retType, nb), e.ty, e.span);
			case EBlockExpr(stmts, tail):
				CoreAst.mkExpr(EBlockExpr(widenVarInList(stmts, name), tail != null ? widenVarInExpr(tail, name) : null), e.ty, e.span);
			case EExt(ext):
				var nextExt = switch (ext) {
					case RERef(isMut, i): RERef(isMut, widenVarInExpr(i, name));
					case REDeref(i): REDeref(widenVarInExpr(i, name));
					case REClone(i): REClone(widenVarInExpr(i, name));
					case RETryOp(i): RETryOp(widenVarInExpr(i, name));
					case REBoxNew(i): REBoxNew(widenVarInExpr(i, name));
					case RERcRefCellNew(i): RERcRefCellNew(widenVarInExpr(i, name));
					case REVecWithCapacity(i): REVecWithCapacity(widenVarInExpr(i, name));
					case REStaticMutexSet(sn, i): REStaticMutexSet(sn, widenVarInExpr(i, name));
					case REBorrowCall(recv, isMut): REBorrowCall(widenVarInExpr(recv, name), isMut);
					case REIfExpr(c, t, f): REIfExpr(widenVarInExpr(c, name), widenVarInExpr(t, name), widenVarInExpr(f, name));
					case REMoveClosure(params, retTy, body):
						var shadowed = false;
						for (p in params) if (p.name == name) { shadowed = true; break; }
						shadowed ? ext : REMoveClosure(params, retTy, widenVarInList(body, name));
					case REBorrowClosure(params, retTy, body):
						var shadowed = false;
						for (p in params) if (p.name == name) { shadowed = true; break; }
						shadowed ? ext : REBorrowClosure(params, retTy, widenVarInList(body, name));
					case REVecMacro(elems):
						var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) ne.push(widenVarInExpr(el, name));
						REVecMacro(ne);
					case RESliceLit(elems):
						var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) ne.push(widenVarInExpr(el, name));
						RESliceLit(ne);
					case REFormatMacro(fmt, elems):
						var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (el in elems) ne.push(widenVarInExpr(el, name));
						REFormatMacro(fmt, ne);
					case REMatchArm(subj, arms):
						var na = [];
						for (a in arms) {
							var binds:Array<String> = [];
							RustPatternUtil.collectPatternBindings(a.pat, binds);
							if (binds.indexOf(name) >= 0) {
								na.push(a);
							} else {
								na.push({
									pat: a.pat,
									guard: a.guard != null ? widenVarInExpr(a.guard, name) : null,
									value: widenVarInExpr(a.value, name)
								});
							}
						}
						REMatchArm(widenVarInExpr(subj, name), na);
					case REStructLit(sn, fields, spread):
						var nf = [];
						for (f in fields) nf.push({ name: f.name, value: widenVarInExpr(f.value, name) });
						REStructLit(sn, nf, spread != null ? widenVarInExpr(spread, name) : null);
					case REUnsafe(body): REUnsafe(widenVarInList(body, name));
					case REBlockUnit(body): REBlockUnit(widenVarInList(body, name));
					case REStructEnumMatch(subj, arms):
						var na = [];
						for (a in arms) {
							var shadowed = false;
							for (f in a.fields) if (f.bind == name) { shadowed = true; break; }
							if (shadowed) {
								na.push(a);
							} else {
								na.push({
									enumName: a.enumName,
									variantName: a.variantName,
									fields: a.fields,
									isWildcard: a.isWildcard,
									value: widenVarInExpr(a.value, name)
								});
							}
						}
						REStructEnumMatch(widenVarInExpr(subj, name), na);
					case REStaticMutexGet(_) | REPathCall(_, _): ext;
				};
				CoreAst.mkExpr(EExt(nextExt), e.ty, e.span);
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): e;
		};
	}
}

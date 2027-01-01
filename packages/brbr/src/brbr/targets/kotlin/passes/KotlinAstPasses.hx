package brbr.targets.kotlin.passes;

import brbr.targets.kotlin.ast.KotlinExt.KotlinDeclExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinExprExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinStmtExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinWhenCond;
import brbr.tast.CoreAst;

private typedef LocalBinding = {
	name:String,
	id:Int
}

/**
 * AST optimization passes for the Kotlin backend:
 * 1. Lexical `val` inference (`TMVar` -> `TMFinal` for never-reassigned initialized locals)
 * 2. Redundant `KENotNull` deduplication (`KENotNull(KENotNull(x))` -> `KENotNull(x)`)
 * 3. Top-level scalar `const val` promotion (`TMLet`/`TMFinal` -> `TMConst` for pure compile-time expressions)
 */
class KotlinAstPasses {
	public static function run(
		prog:TProgram<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TProgram<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextFiles = new Array<TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (file in prog.files) {
			nextFiles.push(runFile(file));
		}
		return {
			target: prog.target,
			files: nextFiles,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	public static function runFile(
		file:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextDecls = new Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (decl in file.decls) {
			nextDecls.push(optimizeDecl(decl, true));
		}
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: nextDecls
		};
	}

	public static function inferValStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var assigned = new Array<Bool>();
		var markScopes:Array<Array<LocalBinding>> = [[]];
		markStmts(stmts, markScopes, assigned);

		var nextId = [0];
		var rewriteScopes:Array<Array<LocalBinding>> = [[]];
		var out = rewriteValStmts(stmts, rewriteScopes, assigned, nextId);
		return rewriteRecursiveLocalLambdas(out, []);
	}

	static function rewriteRecursiveLocalLambdas(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		outerRefs:Array<{name:String, fnTy:TType<KotlinTyExt>}>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var activeSelfRefs = outerRefs.copy();
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, _, init, span) if (init != null):
					var isSelfRec = switch (init.kind) {
						case ELambda(params, _, body):
							var shadowed = false;
							for (p in params) {
								if (p.name == name) shadowed = true;
							}
							!shadowed && lambdaBodyMentionsName(body, name);
						case _:
							false;
					};
					var baseInit = rewriteSelfRefsInExpr(init, activeSelfRefs);
					if (isSelfRec) {
						var fnTy = ty != null ? ty : baseInit.ty;
						var nullableTy:TType<KotlinTyExt> = TTyNullable(fnTy);
						var selfPair = [{name: name, fnTy: fnTy}];
						var rewrittenInit = rewriteSelfRefsInExpr(baseInit, selfPair);
						if (activeSelfRefs.length > 0) {
							var merged = new Array<{name:String, fnTy:TType<KotlinTyExt>}>();
							for (a in activeSelfRefs) {
								if (a.name != name) merged.push(a);
							}
							merged.push({name: name, fnTy: fnTy});
							rewrittenInit = rewriteSelfRefsInExpr(baseInit, merged);
						}
						out.push(SLocal(name, nullableTy, TMVar, CoreAst.mkExpr(ELit(TLNull), nullableTy, span), span));
						out.push(SAssign(CoreAst.mkExpr(EIdent(name), nullableTy, span), null, rewrittenInit, span));
						var nextActive = new Array<{name:String, fnTy:TType<KotlinTyExt>}>();
						for (a in activeSelfRefs) {
							if (a.name != name) nextActive.push(a);
						}
						nextActive.push({name: name, fnTy: fnTy});
						activeSelfRefs = nextActive;
					} else {
						var nextActive2 = new Array<{name:String, fnTy:TType<KotlinTyExt>}>();
						for (a in activeSelfRefs) {
							if (a.name != name) nextActive2.push(a);
						}
						activeSelfRefs = nextActive2;
						out.push(rewriteRecursiveInStmt(s, activeSelfRefs, baseInit));
					}
				case _:
					out.push(rewriteRecursiveInStmt(s, activeSelfRefs, null));
			}
		}
		return out;
	}

	static function rewriteRecursiveInStmt(
		s:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		refs:Array<{name:String, fnTy:TType<KotlinTyExt>}>,
		overrideLocalInit:Null<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		inline function rwE(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
			return rewriteSelfRefsInExpr(e, refs);
		}
		return switch (s) {
			case SLocal(name, ty, mut, init, span):
				var nextInit = overrideLocalInit != null ? overrideLocalInit : (init != null ? rwE(init) : null);
				SLocal(name, ty, mut, nextInit, span);
			case SAssign(target, op, value, span):
				SAssign(rwE(target), op, rwE(value), span);
			case SExpr(expr, span):
				SExpr(rwE(expr), span);
			case SIf(cond, thenB, elseB, span):
				SIf(rwE(cond), rewriteRecursiveLocalLambdas(thenB, refs), elseB != null ? rewriteRecursiveLocalLambdas(elseB, refs) : null, span);
			case SWhile(cond, body, span):
				SWhile(rwE(cond), rewriteRecursiveLocalLambdas(body, refs), span);
			case SDoWhile(body, cond, span):
				SDoWhile(rewriteRecursiveLocalLambdas(body, refs), rwE(cond), span);
			case SForIter(itemName, iter, body, span):
				SForIter(itemName, rwE(iter), rewriteRecursiveLocalLambdas(body, refs), span);
			case SForRange(itemName, start, end, inclusive, body, span):
				SForRange(itemName, rwE(start), rwE(end), inclusive, rewriteRecursiveLocalLambdas(body, refs), span);
			case SSwitch(subject, arms, defaultArm, span):
				var nextArms = new Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (a in arms) {
					nextArms.push({
						pattern: a.pattern,
						guard: a.guard != null ? rwE(a.guard) : null,
						body: rewriteRecursiveLocalLambdas(a.body, refs)
					});
				}
				SSwitch(rwE(subject), nextArms, defaultArm != null ? rewriteRecursiveLocalLambdas(defaultArm, refs) : null, span);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				STryCatch(
					rewriteRecursiveLocalLambdas(tryBody, refs),
					errName,
					catchType,
					rewriteRecursiveLocalLambdas(catchBody, refs),
					finallyBody != null ? rewriteRecursiveLocalLambdas(finallyBody, refs) : null,
					span
				);
			case SReturn(value, span):
				SReturn(value != null ? rwE(value) : null, span);
			case SThrow(value, span):
				SThrow(rwE(value), span);
			case SBlock(stmts, span):
				SBlock(rewriteRecursiveLocalLambdas(stmts, refs), span);
			case SExt(KSSmartCastGuard(localName, targetType, body)):
				SExt(KSSmartCastGuard(localName, targetType, rewriteRecursiveLocalLambdas(body, refs)));
			case _:
				s;
		};
	}

	static function lambdaBodyMentionsName(
		body:TLambdaBody<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		name:String
	):Bool {
		return switch (body) {
			case TLBExpr(e): exprMentionsName(e, name);
			case TLBBlock(stmts): stmtsMentionName(stmts, name);
		};
	}

	static function stmtsMentionName(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			if (stmtMentionsName(s, name)) return true;
		}
		return false;
	}

	static function stmtMentionsName(
		s:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		name:String
	):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprMentionsName(init, name);
			case SAssign(t, _, v, _): exprMentionsName(t, name) || exprMentionsName(v, name);
			case SExpr(e, _): exprMentionsName(e, name);
			case SIf(c, t, e, _): exprMentionsName(c, name) || stmtsMentionName(t, name) || (e != null && stmtsMentionName(e, name));
			case SWhile(c, b, _): exprMentionsName(c, name) || stmtsMentionName(b, name);
			case SDoWhile(b, c, _): stmtsMentionName(b, name) || exprMentionsName(c, name);
			case SForIter(_, it, b, _): exprMentionsName(it, name) || stmtsMentionName(b, name);
			case SForRange(_, st, en, _, b, _): exprMentionsName(st, name) || exprMentionsName(en, name) || stmtsMentionName(b, name);
			case SSwitch(subj, arms, def, _):
				if (exprMentionsName(subj, name)) return true;
				for (a in arms) {
					if (a.guard != null && exprMentionsName(a.guard, name)) return true;
					if (stmtsMentionName(a.body, name)) return true;
				}
				def != null && stmtsMentionName(def, name);
			case STryCatch(tb, _, _, cb, fb, _):
				stmtsMentionName(tb, name) || stmtsMentionName(cb, name) || (fb != null && stmtsMentionName(fb, name));
			case SReturn(v, _): v != null && exprMentionsName(v, name);
			case SThrow(v, _): exprMentionsName(v, name);
			case SBlock(ss, _): stmtsMentionName(ss, name);
			case SExt(KSSmartCastGuard(_, _, b)): stmtsMentionName(b, name);
			case _: false;
		};
	}

	static function exprMentionsName(
		e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		name:String
	):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EIdent(n): n == name;
			case EField(r, _): exprMentionsName(r, name);
			case EIndex(r, i): exprMentionsName(r, name) || exprMentionsName(i, name);
			case ECall(target, args):
				var tHit = switch (target) {
					case TCTFreeFunc(n, _): n == name;
					case TCTMethod(r, _): exprMentionsName(r, name);
					case TCTStaticMethod(_, _) | TCTNew(_, _): false;
					case TCTClosure(te): exprMentionsName(te, name);
				};
				if (tHit) return true;
				for (a in args) {
					if (exprMentionsName(a, name)) return true;
				}
				false;
			case EBinary(_, l, r): exprMentionsName(l, name) || exprMentionsName(r, name);
			case EUnary(_, inner): exprMentionsName(inner, name);
			case ECond(c, t, el): exprMentionsName(c, name) || exprMentionsName(t, name) || exprMentionsName(el, name);
			case ECast(inner, _, _): exprMentionsName(inner, name);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) {
					if (exprMentionsName(el, name)) return true;
				}
				false;
			case ERecordLit(_, fields):
				for (f in fields) {
					if (exprMentionsName(f.value, name)) return true;
				}
				false;
			case ELambda(params, _, body):
				for (p in params) {
					if (p.name == name) return false;
				}
				lambdaBodyMentionsName(body, name);
			case EBlockExpr(stmts, tail):
				stmtsMentionName(stmts, name) || exprMentionsName(tail, name);
			case EExt(ext):
				switch (ext) {
					case KESafeCall(r, _): exprMentionsName(r, name);
					case KEElvis(l, r): exprMentionsName(l, name) || exprMentionsName(r, name);
					case KENotNull(inner): exprMentionsName(inner, name);
					case KEIsCheck(inner, _, _): exprMentionsName(inner, name);
					case KEArrayGet(r, i): exprMentionsName(r, name) || exprMentionsName(i, name);
					case KEWhenExpr(subj, branches, el):
						if (subj != null && exprMentionsName(subj, name)) return true;
						for (b in branches) {
							if (exprMentionsName(b.value, name)) return true;
						}
						el != null && exprMentionsName(el, name);
					case KELabeledCall(r, _, args):
						if (r != null && exprMentionsName(r, name)) return true;
						for (a in args) {
							if (exprMentionsName(a.value, name)) return true;
						}
						false;
					case KEClassRef(_): false;
				}
			case _: false;
		};
	}

	static function lookupSelfRef(
		refs:Array<{name:String, fnTy:TType<KotlinTyExt>}>,
		name:String
	):Null<TType<KotlinTyExt>> {
		for (r in refs) {
			if (r.name == name) return r.fnTy;
		}
		return null;
	}

	static function rewriteSelfRefsInExpr(
		e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		refs:Array<{name:String, fnTy:TType<KotlinTyExt>}>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (e == null) return e;
		inline function rw(x:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
			return rewriteSelfRefsInExpr(x, refs);
		}
		return switch (e.kind) {
			case EIdent(n):
				var fnTy = lookupSelfRef(refs, n);
				if (fnTy != null) {
					var nullableTy:TType<KotlinTyExt> = TTyNullable(fnTy);
					CoreAst.mkExpr(EExt(KENotNull(CoreAst.mkExpr(EIdent(n), nullableTy, e.span))), fnTy, e.span);
				} else {
					e;
				}
			case EField(r, f):
				CoreAst.mkExpr(EField(rw(r), f), e.ty, e.span);
			case EIndex(r, i):
				CoreAst.mkExpr(EIndex(rw(r), rw(i)), e.ty, e.span);
			case ECall(target, args):
				var nextArgs = [for (a in args) rw(a)];
				var nextTarget:TCallTarget<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = switch (target) {
					case TCTFreeFunc(n, _):
						var fnTy = lookupSelfRef(refs, n);
						if (fnTy != null) {
							var nullableTy:TType<KotlinTyExt> = TTyNullable(fnTy);
							TCTClosure(CoreAst.mkExpr(EExt(KENotNull(CoreAst.mkExpr(EIdent(n), nullableTy, e.span))), fnTy, e.span));
						} else {
							target;
						}
					case TCTMethod(r, m): TCTMethod(rw(r), m);
					case TCTStaticMethod(_, _) | TCTNew(_, _): target;
					case TCTClosure(te): TCTClosure(rw(te));
				};
				CoreAst.mkExpr(ECall(nextTarget, nextArgs), e.ty, e.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, rw(l), rw(r)), e.ty, e.span);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, rw(inner)), e.ty, e.span);
			case ECond(c, t, el):
				CoreAst.mkExpr(ECond(rw(c), rw(t), rw(el)), e.ty, e.span);
			case ECast(inner, t, k):
				CoreAst.mkExpr(ECast(rw(inner), t, k), e.ty, e.span);
			case EArrayLit(elems):
				CoreAst.mkExpr(EArrayLit([for (el in elems) rw(el)]), e.ty, e.span);
			case ETupleLit(elems):
				CoreAst.mkExpr(ETupleLit([for (el in elems) rw(el)]), e.ty, e.span);
			case ERecordLit(tn, fields):
				CoreAst.mkExpr(ERecordLit(tn, [for (f in fields) {name: f.name, value: rw(f.value)}]), e.ty, e.span);
			case ELambda(params, retTy, body):
				var filtered = new Array<{name:String, fnTy:TType<KotlinTyExt>}>();
				for (r in refs) {
					var shadowed = false;
					for (p in params) {
						if (p.name == r.name) shadowed = true;
					}
					if (!shadowed) filtered.push(r);
				}
				var nextBody = switch (body) {
					case TLBExpr(be): TLBExpr(rewriteSelfRefsInExpr(be, filtered));
					case TLBBlock(bs):
						TLBBlock(rewriteRecursiveLocalLambdas(bs, filtered));
				};
				CoreAst.mkExpr(ELambda(params, retTy, nextBody), e.ty, e.span);
			case EBlockExpr(stmts, tail):
				CoreAst.mkExpr(EBlockExpr(rewriteRecursiveLocalLambdas(stmts, refs), rw(tail)), e.ty, e.span);
			case EExt(ext):
				var nextExt = switch (ext) {
					case KESafeCall(r, m): KESafeCall(rw(r), m);
					case KEElvis(l, r): KEElvis(rw(l), rw(r));
					case KENotNull(inner): KENotNull(rw(inner));
					case KEIsCheck(inner, t, neg): KEIsCheck(rw(inner), t, neg);
					case KEArrayGet(r, i): KEArrayGet(rw(r), rw(i));
					case KEWhenExpr(subj, branches, el):
						var nSubj = subj != null ? rw(subj) : null;
						var nBr = [for (b in branches) {cond: b.cond, value: rw(b.value)}];
						var nEl = el != null ? rw(el) : null;
						KEWhenExpr(nSubj, nBr, nEl);
					case KELabeledCall(r, n, args):
						var nR = r != null ? rw(r) : null;
						var nArgs = [for (a in args) {label: a.label, value: rw(a.value)}];
						KELabeledCall(nR, n, nArgs);
					case KEClassRef(_): ext;
				};
				CoreAst.mkExpr(EExt(nextExt), e.ty, e.span);
			case _:
				e;
		};
	}

	private static function optimizeDecl(
		decl:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		isTopLevel:Bool
	):TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (decl) {
			case DClass(s):
				DClass(optimizeStruct(s));
			case DInterface(i):
				var nextMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (m in i.methods) {
					nextMethods.push(optimizeFunc(m));
				}
				DInterface({
					fullName: i.fullName,
					name: i.name,
					visibility: i.visibility,
					typeParams: i.typeParams,
					superInterfaces: i.superInterfaces,
					fields: i.fields,
					methods: nextMethods,
					span: i.span
				});
			case DEnum(_):
				decl;
			case DFunc(fn):
				DFunc(optimizeFunc(fn));
			case DConst(field):
				var nextField = optimizeField(field, isTopLevel);
				DConst(nextField);
			case DTypeAlias(_, _, _, _, _):
				decl;
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var nextHelpers = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (h in helpers) {
					nextHelpers.push(optimizeFunc(h));
				}
				var nextStaticHelpers = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (sh in staticHelpers) {
					nextStaticHelpers.push(optimizeFunc(sh));
				}
				var nextCases = new Array<TTestCase<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (c in cases) {
					nextCases.push({
						suiteName: c.suiteName,
						name: c.name,
						returnsResult: c.returnsResult,
						body: optimizeBody(c.body),
						span: c.span
					});
				}
				DTestSuite(name, nextHelpers, nextStaticHelpers, nextCases, span);
			case DExt(ext):
				DExt(optimizeDeclExt(ext, isTopLevel));
		};
	}

	private static function optimizeDeclExt(
		ext:KotlinDeclExt,
		isTopLevel:Bool
	):KotlinDeclExt {
		return switch (ext) {
			case KDDataClass(s):
				KDDataClass(optimizeStruct(s));
			case KDValueClass(name, typeParams, fieldName, underlying, companionMethods):
				var nextMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (m in companionMethods) {
					nextMethods.push(optimizeFunc(m));
				}
				KDValueClass(name, typeParams, fieldName, underlying, nextMethods);
			case KDSealedInterface(name, typeParams, members):
				var nextMembers = new Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (m in members) {
					nextMembers.push(optimizeDecl(m, false));
				}
				KDSealedInterface(name, typeParams, nextMembers);
			case KDSealedClass(name, typeParams, members):
				var nextMembers = new Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (m in members) {
					nextMembers.push(optimizeDecl(m, false));
				}
				KDSealedClass(name, typeParams, nextMembers);
			case KDCompanionObject(fields, methods):
				var nextFields = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (f in fields) {
					nextFields.push(optimizeField(f, false));
				}
				var nextMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (m in methods) {
					nextMethods.push(optimizeFunc(m));
				}
				KDCompanionObject(nextFields, nextMethods);
			case KDObjectDecl(name, fields, methods):
				var nextFields = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (f in fields) {
					nextFields.push(optimizeField(f, false));
				}
				var nextMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (m in methods) {
					nextMethods.push(optimizeFunc(m));
				}
				KDObjectDecl(name, nextFields, nextMethods);
			case KDAnnotation(name, args, inner):
				KDAnnotation(name, args, optimizeDecl(inner, isTopLevel));
			case KDPackageHeader(_):
				ext;
			case KDInternalAccessGrant(targetSymbol, inner):
				KDInternalAccessGrant(targetSymbol, optimizeDecl(inner, isTopLevel));
		};
	}

	private static function optimizeStruct(
		s:TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextFields = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (f in s.fields) {
			nextFields.push(optimizeField(f, false));
		}
		var nextMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (m in s.methods) {
			nextMethods.push(optimizeFunc(m));
		}
		var nextStatics = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (sf in s.statics) {
			nextStatics.push(optimizeField(sf, false));
		}
		var nextStaticMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (sm in s.staticMethods) {
			nextStaticMethods.push(optimizeFunc(sm));
		}
		var nextCtor = s.ctor == null ? null : optimizeFunc(s.ctor);
		var widenedFields = widenNullableCtorFields(nextCtor, nextFields, nextMethods);
		return {
			fullName: s.fullName,
			name: s.name,
			visibility: s.visibility,
			isValueType: s.isValueType,
			isDataClass: s.isDataClass,
			isFinal: s.isFinal,
			typeParams: s.typeParams,
			superType: s.superType,
			interfaces: s.interfaces,
			ctor: widenedFields.ctor,
			fields: widenedFields.fields,
			methods: widenedFields.methods,
			statics: nextStatics,
			staticMethods: nextStaticMethods,
			span: s.span
		};
	}

	private static function optimizeField(
		field:TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		promoteConst:Bool
	):TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextInit = field.init == null ? null : optimizeExpr(field.init);
		var nextMut = field.mutability;
		if (promoteConst && (nextMut == TMLet || nextMut == TMFinal) && nextInit != null) {
			if (isKotlinConstType(field.ty) && isPureConstExpr(nextInit)) {
				nextMut = TMConst;
			}
		}
		return {
			name: field.name,
			ty: field.ty,
			visibility: field.visibility,
			mutability: nextMut,
			isStatic: field.isStatic,
			init: nextInit,
			span: field.span
		};
	}

	private static function optimizeFunc(
		fn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextBody = fn.body == null ? null : shadowReassignedParams(fn.params, fn.body);
		if (nextBody != null) {
			nextBody = optimizeBody(nextBody);
			nextBody = propagateCoalescedParams(nextBody, fn.params);
		}
		var widenedRet = widenSafeReturnCall(fn.params, fn.retType, nextBody);
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: widenedRet.retType,
			body: widenedRet.body,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	private static function optimizeBody(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var closureWritten = new Map<String, Bool>();
		collectClosureWrittenStmts(stmts, false, closureWritten);
		var narrowed = narrowNullSafetyStmts(stmts, [], [], null, closureWritten);
		var inferred = inferValStmts(narrowed);
		return collapseStmts(inferred);
	}

	private static function collectClosureWrittenStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		inClosure:Bool,
		out:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _):
					if (init != null) collectClosureWrittenExpr(init, inClosure, out);
				case SAssign(target, _, value, _):
					if (inClosure) {
						switch (target.kind) {
							case EIdent(name): out.set(name, true);
							case _:
						}
					}
					collectClosureWrittenExpr(target, inClosure, out);
					collectClosureWrittenExpr(value, inClosure, out);
				case SExpr(expr, _):
					collectClosureWrittenExpr(expr, inClosure, out);
				case SIf(cond, thenB, elseB, _):
					collectClosureWrittenExpr(cond, inClosure, out);
					collectClosureWrittenStmts(thenB, inClosure, out);
					if (elseB != null) collectClosureWrittenStmts(elseB, inClosure, out);
				case SWhile(cond, body, _):
					collectClosureWrittenExpr(cond, inClosure, out);
					collectClosureWrittenStmts(body, inClosure, out);
				case SDoWhile(body, cond, _):
					collectClosureWrittenStmts(body, inClosure, out);
					collectClosureWrittenExpr(cond, inClosure, out);
				case SForIter(_, iter, body, _):
					collectClosureWrittenExpr(iter, inClosure, out);
					collectClosureWrittenStmts(body, inClosure, out);
				case SForRange(_, start, end, _, body, _):
					collectClosureWrittenExpr(start, inClosure, out);
					collectClosureWrittenExpr(end, inClosure, out);
					collectClosureWrittenStmts(body, inClosure, out);
				case SSwitch(subj, arms, defArm, _):
					collectClosureWrittenExpr(subj, inClosure, out);
					for (a in arms) {
						if (a.guard != null) collectClosureWrittenExpr(a.guard, inClosure, out);
						collectClosureWrittenStmts(a.body, inClosure, out);
					}
					if (defArm != null) collectClosureWrittenStmts(defArm, inClosure, out);
				case STryCatch(tryB, _, _, catchB, finB, _):
					collectClosureWrittenStmts(tryB, inClosure, out);
					collectClosureWrittenStmts(catchB, inClosure, out);
					if (finB != null) collectClosureWrittenStmts(finB, inClosure, out);
				case SReturn(val, _):
					if (val != null) collectClosureWrittenExpr(val, inClosure, out);
				case SThrow(val, _):
					collectClosureWrittenExpr(val, inClosure, out);
				case SBlock(inner, _):
					collectClosureWrittenStmts(inner, true, out);
				case SExt(ext):
					switch (ext) {
						case KSSmartCastGuard(_, _, body):
							collectClosureWrittenStmts(body, inClosure, out);
						case KSDeclStorage(_, _, init, _, _, _):
							if (init != null) collectClosureWrittenExpr(init, inClosure, out);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		}
	}

	private static function collectClosureWrittenExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		inClosure:Bool,
		out:Map<String, Bool>
	):Void {
		switch (expr.kind) {
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): collectClosureWrittenExpr(e, true, out);
					case TLBBlock(stmts): collectClosureWrittenStmts(stmts, true, out);
				}
			case EBlockExpr(stmts, tail):
				collectClosureWrittenStmts(stmts, true, out);
				if (tail != null) collectClosureWrittenExpr(tail, true, out);
			case EField(recv, _) | EUnary(_, recv) | ECast(recv, _, _):
				collectClosureWrittenExpr(recv, inClosure, out);
			case EIndex(recv, idx):
				collectClosureWrittenExpr(recv, inClosure, out);
				collectClosureWrittenExpr(idx, inClosure, out);
			case EBinary(_, l, r):
				collectClosureWrittenExpr(l, inClosure, out);
				collectClosureWrittenExpr(r, inClosure, out);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectClosureWrittenExpr(recv, inClosure, out);
					case TCTClosure(callee): collectClosureWrittenExpr(callee, inClosure, out);
					case _:
				}
				for (a in args) collectClosureWrittenExpr(a, inClosure, out);
			case ECond(c, t, e):
				collectClosureWrittenExpr(c, inClosure, out);
				collectClosureWrittenExpr(t, inClosure, out);
				collectClosureWrittenExpr(e, inClosure, out);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectClosureWrittenExpr(el, inClosure, out);
			case ERecordLit(_, fields):
				for (f in fields) collectClosureWrittenExpr(f.value, inClosure, out);
			case EExt(ext):
				switch (ext) {
					case KESafeCall(recv, _) | KENotNull(recv) | KEIsCheck(recv, _, _):
						collectClosureWrittenExpr(recv, inClosure, out);
					case KEElvis(l, r) | KEArrayGet(l, r):
						collectClosureWrittenExpr(l, inClosure, out);
						collectClosureWrittenExpr(r, inClosure, out);
					case KEWhenExpr(subj, branches, elseE):
						if (subj != null) collectClosureWrittenExpr(subj, inClosure, out);
						for (b in branches) collectClosureWrittenExpr(b.value, inClosure, out);
						if (elseE != null) collectClosureWrittenExpr(elseE, inClosure, out);
					case KELabeledCall(recv, _, args):
						if (recv != null) collectClosureWrittenExpr(recv, inClosure, out);
						for (a in args) collectClosureWrittenExpr(a.value, inClosure, out);
					case KEClassRef(_):
				}
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
		}
	}

	// ---- Pass 1: Lexical val inference ----

	private static function resolveBinding(
		scopes:Array<Array<LocalBinding>>,
		name:String
	):Int {
		var i = scopes.length - 1;
		while (i >= 0) {
			var frame = scopes[i];
			var j = frame.length - 1;
			while (j >= 0) {
				if (frame[j].name == name) {
					return frame[j].id;
				}
				j--;
			}
			i--;
		}
		return -1;
	}

	private static function pushShadow(
		scopes:Array<Array<LocalBinding>>,
		name:String
	):Void {
		scopes[scopes.length - 1].push({name: name, id: -1});
	}

	private static function markStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		scopes:Array<Array<LocalBinding>>,
		assigned:Array<Bool>
	):Void {
		for (stmt in stmts) {
			switch (stmt) {
				case SLocal(name, _, _, init, _):
					if (init != null) {
						markExpr(init, scopes, assigned);
					}
					var id = assigned.length;
					assigned.push(false);
					scopes[scopes.length - 1].push({name: name, id: id});
				case SAssign(target, _, value, _):
					switch (target.kind) {
						case EIdent(name):
							var id = resolveBinding(scopes, name);
							if (id >= 0) {
								assigned[id] = true;
							}
						case _:
							markExpr(target, scopes, assigned);
					}
					markExpr(value, scopes, assigned);
				case SExpr(expr, _):
					markExpr(expr, scopes, assigned);
				case SIf(cond, thenBranch, elseBranch, _):
					markExpr(cond, scopes, assigned);
					scopes.push([]);
					markStmts(thenBranch, scopes, assigned);
					scopes.pop();
					if (elseBranch != null) {
						scopes.push([]);
						markStmts(elseBranch, scopes, assigned);
						scopes.pop();
					}
				case SWhile(cond, body, _):
					markExpr(cond, scopes, assigned);
					scopes.push([]);
					markStmts(body, scopes, assigned);
					scopes.pop();
				case SDoWhile(body, cond, _):
					scopes.push([]);
					markStmts(body, scopes, assigned);
					scopes.pop();
					markExpr(cond, scopes, assigned);
				case SForIter(itemName, iter, body, _):
					markExpr(iter, scopes, assigned);
					scopes.push([]);
					pushShadow(scopes, itemName);
					markStmts(body, scopes, assigned);
					scopes.pop();
				case SForRange(itemName, start, end, _, body, _):
					markExpr(start, scopes, assigned);
					markExpr(end, scopes, assigned);
					scopes.push([]);
					pushShadow(scopes, itemName);
					markStmts(body, scopes, assigned);
					scopes.pop();
				case SSwitch(subject, arms, defaultArm, _):
					markExpr(subject, scopes, assigned);
					for (arm in arms) {
						scopes.push([]);
						markPattern(arm.pattern, scopes, assigned);
						if (arm.guard != null) {
							markExpr(arm.guard, scopes, assigned);
						}
						markStmts(arm.body, scopes, assigned);
						scopes.pop();
					}
					if (defaultArm != null) {
						scopes.push([]);
						markStmts(defaultArm, scopes, assigned);
						scopes.pop();
					}
				case STryCatch(tryBody, errName, _, catchBody, finallyBody, _):
					scopes.push([]);
					markStmts(tryBody, scopes, assigned);
					scopes.pop();
					scopes.push([]);
					pushShadow(scopes, errName);
					markStmts(catchBody, scopes, assigned);
					scopes.pop();
					if (finallyBody != null) {
						scopes.push([]);
						markStmts(finallyBody, scopes, assigned);
						scopes.pop();
					}
				case SReturn(value, _):
					if (value != null) {
						markExpr(value, scopes, assigned);
					}
				case SThrow(value, _):
					markExpr(value, scopes, assigned);
				case SBreak(_) | SContinue(_) | SComment(_):
				case SBlock(inner, _):
					scopes.push([]);
					markStmts(inner, scopes, assigned);
					scopes.pop();
				case SExt(ext):
					switch (ext) {
						case KSSmartCastGuard(_, _, body):
							scopes.push([]);
							markStmts(body, scopes, assigned);
							scopes.pop();
						case KSDeclStorage(name, _, init, _, _, _):
							if (init != null) {
								markExpr(init, scopes, assigned);
							}
							pushShadow(scopes, name);
					}
			}
		}
	}

	private static function markPattern(
		pattern:TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		scopes:Array<Array<LocalBinding>>,
		assigned:Array<Bool>
	):Void {
		switch (pattern) {
			case PWildcard:
			case PBind(name, _):
				pushShadow(scopes, name);
			case PLit(expr):
				markExpr(expr, scopes, assigned);
			case PEnum(_, _, args):
				for (a in args) {
					markPattern(a, scopes, assigned);
				}
			case PRecord(fields):
				for (f in fields) {
					markPattern(f.pattern, scopes, assigned);
				}
			case POr(patterns):
				for (p in patterns) {
					markPattern(p, scopes, assigned);
				}
		}
	}

	private static function markExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		scopes:Array<Array<LocalBinding>>,
		assigned:Array<Bool>
	):Void {
		switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
			case EField(recv, _):
				markExpr(recv, scopes, assigned);
			case EIndex(recv, index):
				markExpr(recv, scopes, assigned);
				markExpr(index, scopes, assigned);
			case ECall(target, args):
				switch (target) {
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
					case TCTMethod(recv, _):
						markExpr(recv, scopes, assigned);
					case TCTClosure(callee):
						markExpr(callee, scopes, assigned);
				}
				for (a in args) {
					markExpr(a, scopes, assigned);
				}
			case EUnary(_, operand):
				markExpr(operand, scopes, assigned);
			case EBinary(_, left, right):
				markExpr(left, scopes, assigned);
				markExpr(right, scopes, assigned);
			case EArrayLit(elems) | ETupleLit(elems):
				for (e in elems) {
					markExpr(e, scopes, assigned);
				}
			case ERecordLit(_, fields):
				for (f in fields) {
					markExpr(f.value, scopes, assigned);
				}
			case ECond(cond, thenExpr, elseExpr):
				markExpr(cond, scopes, assigned);
				markExpr(thenExpr, scopes, assigned);
				markExpr(elseExpr, scopes, assigned);
			case ECast(inner, _, _):
				markExpr(inner, scopes, assigned);
			case ELambda(params, _, body):
				scopes.push([]);
				for (p in params) {
					pushShadow(scopes, p.name);
				}
				switch (body) {
					case TLBExpr(inner):
						markExpr(inner, scopes, assigned);
					case TLBBlock(innerStmts):
						markStmts(innerStmts, scopes, assigned);
				}
				scopes.pop();
			case EBlockExpr(innerStmts, tail):
				scopes.push([]);
				markStmts(innerStmts, scopes, assigned);
				if (tail != null) {
					markExpr(tail, scopes, assigned);
				}
				scopes.pop();
			case EExt(ext):
				switch (ext) {
					case KESafeCall(recv, _):
						markExpr(recv, scopes, assigned);
					case KEElvis(left, right):
						markExpr(left, scopes, assigned);
						markExpr(right, scopes, assigned);
					case KENotNull(inner):
						markExpr(inner, scopes, assigned);
					case KEIsCheck(inner, _, _):
						markExpr(inner, scopes, assigned);
					case KEWhenExpr(subject, branches, elseExpr):
						if (subject != null) {
							markExpr(subject, scopes, assigned);
						}
						for (b in branches) {
							switch (b.cond) {
								case KWCExpr(ce):
									markExpr(ce, scopes, assigned);
								case KWCIs(_, _):
								case KWCIn(rc, _):
									markExpr(rc, scopes, assigned);
							}
							markExpr(b.value, scopes, assigned);
						}
						if (elseExpr != null) {
							markExpr(elseExpr, scopes, assigned);
						}
					case KELabeledCall(recv, _, args):
						if (recv != null) {
							markExpr(recv, scopes, assigned);
						}
						for (a in args) {
							markExpr(a.value, scopes, assigned);
						}
					case KEClassRef(_):
					case KEArrayGet(recv, index):
						markExpr(recv, scopes, assigned);
						markExpr(index, scopes, assigned);
				}
		}
	}

	private static function rewriteValStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		scopes:Array<Array<LocalBinding>>,
		assigned:Array<Bool>,
		nextId:Array<Int>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (stmt in stmts) {
			out.push(rewriteValStmt(stmt, scopes, assigned, nextId));
		}
		return out;
	}

	private static function rewriteValStmt(
		stmt:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		scopes:Array<Array<LocalBinding>>,
		assigned:Array<Bool>,
		nextId:Array<Int>
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mutability, init, span):
				var nextInit = init == null ? null : rewriteValExpr(init, scopes, assigned, nextId);
				var id = nextId[0];
				nextId[0] = id + 1;
				scopes[scopes.length - 1].push({name: name, id: id});
				var nextMut = mutability;
				if (mutability == TMVar && nextInit != null && !assigned[id]) {
					nextMut = TMFinal;
				} else if (mutability != TMVar && mutability != TMConst && assigned[id]) {
					nextMut = TMVar;
				}
				SLocal(name, ty, nextMut, nextInit, span);
			case SAssign(target, op, value, span):
				var nextTarget = switch (target.kind) {
					case EIdent(_):
						target;
					case _:
						rewriteValExpr(target, scopes, assigned, nextId);
				};
				var nextVal = rewriteValExpr(value, scopes, assigned, nextId);
				SAssign(nextTarget, op, nextVal, span);
			case SExpr(expr, span):
				SExpr(rewriteValExpr(expr, scopes, assigned, nextId), span);
			case SIf(cond, thenBranch, elseBranch, span):
				var nextCond = rewriteValExpr(cond, scopes, assigned, nextId);
				scopes.push([]);
				var nextThen = rewriteValStmts(thenBranch, scopes, assigned, nextId);
				scopes.pop();
				var nextElse = if (elseBranch == null) {
					null;
				} else {
					scopes.push([]);
					var e = rewriteValStmts(elseBranch, scopes, assigned, nextId);
					scopes.pop();
					e;
				};
				SIf(nextCond, nextThen, nextElse, span);
			case SWhile(cond, body, span):
				var nextCond = rewriteValExpr(cond, scopes, assigned, nextId);
				scopes.push([]);
				var nextBody = rewriteValStmts(body, scopes, assigned, nextId);
				scopes.pop();
				SWhile(nextCond, nextBody, span);
			case SDoWhile(body, cond, span):
				scopes.push([]);
				var nextBody = rewriteValStmts(body, scopes, assigned, nextId);
				scopes.pop();
				var nextCond = rewriteValExpr(cond, scopes, assigned, nextId);
				SDoWhile(nextBody, nextCond, span);
			case SForIter(itemName, iter, body, span):
				var nextIter = rewriteValExpr(iter, scopes, assigned, nextId);
				scopes.push([]);
				pushShadow(scopes, itemName);
				var nextBody = rewriteValStmts(body, scopes, assigned, nextId);
				scopes.pop();
				SForIter(itemName, nextIter, nextBody, span);
			case SForRange(itemName, start, end, inclusive, body, span):
				var nextStart = rewriteValExpr(start, scopes, assigned, nextId);
				var nextEnd = rewriteValExpr(end, scopes, assigned, nextId);
				scopes.push([]);
				pushShadow(scopes, itemName);
				var nextBody = rewriteValStmts(body, scopes, assigned, nextId);
				scopes.pop();
				SForRange(itemName, nextStart, nextEnd, inclusive, nextBody, span);
			case SSwitch(subject, arms, defaultArm, span):
				var nextSubject = rewriteValExpr(subject, scopes, assigned, nextId);
				var nextArms = new Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (arm in arms) {
					scopes.push([]);
					var nextPat = rewriteValPattern(arm.pattern, scopes, assigned, nextId);
					var nextGuard = arm.guard == null ? null : rewriteValExpr(arm.guard, scopes, assigned, nextId);
					var nextBody = rewriteValStmts(arm.body, scopes, assigned, nextId);
					scopes.pop();
					nextArms.push({
						pattern: nextPat,
						guard: nextGuard,
						body: nextBody
					});
				}
				var nextDefault = if (defaultArm == null) {
					null;
				} else {
					scopes.push([]);
					var d = rewriteValStmts(defaultArm, scopes, assigned, nextId);
					scopes.pop();
					d;
				};
				SSwitch(nextSubject, nextArms, nextDefault, span);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				scopes.push([]);
				var nextTry = rewriteValStmts(tryBody, scopes, assigned, nextId);
				scopes.pop();
				scopes.push([]);
				pushShadow(scopes, errName);
				var nextCatch = rewriteValStmts(catchBody, scopes, assigned, nextId);
				scopes.pop();
				var nextFinally = if (finallyBody == null) {
					null;
				} else {
					scopes.push([]);
					var f = rewriteValStmts(finallyBody, scopes, assigned, nextId);
					scopes.pop();
					f;
				};
				STryCatch(nextTry, errName, catchType, nextCatch, nextFinally, span);
			case SReturn(value, span):
				SReturn(value == null ? null : rewriteValExpr(value, scopes, assigned, nextId), span);
			case SThrow(value, span):
				SThrow(rewriteValExpr(value, scopes, assigned, nextId), span);
			case SBreak(_) | SContinue(_) | SComment(_):
				stmt;
			case SBlock(inner, span):
				scopes.push([]);
				var nextInner = rewriteValStmts(inner, scopes, assigned, nextId);
				scopes.pop();
				SBlock(nextInner, span);
			case SExt(ext):
				switch (ext) {
					case KSSmartCastGuard(localName, targetType, body):
						scopes.push([]);
						var nextBody = rewriteValStmts(body, scopes, assigned, nextId);
						scopes.pop();
						SExt(KSSmartCastGuard(localName, targetType, nextBody));
					case KSDeclStorage(name, ty, init, nullInitialized, extractsAtDecl, nullInitExtract):
						var nextInit = init == null ? null : rewriteValExpr(init, scopes, assigned, nextId);
						pushShadow(scopes, name);
						SExt(KSDeclStorage(name, ty, nextInit, nullInitialized, extractsAtDecl, nullInitExtract));
				}
		};
	}

	private static function rewriteValPattern(
		pattern:TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		scopes:Array<Array<LocalBinding>>,
		assigned:Array<Bool>,
		nextId:Array<Int>
	):TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (pattern) {
			case PWildcard:
				PWildcard;
			case PBind(name, isMutable):
				pushShadow(scopes, name);
				PBind(name, isMutable);
			case PLit(expr):
				PLit(rewriteValExpr(expr, scopes, assigned, nextId));
			case PEnum(enumName, variantName, args):
				var nextArgs = new Array<TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (a in args) {
					nextArgs.push(rewriteValPattern(a, scopes, assigned, nextId));
				}
				PEnum(enumName, variantName, nextArgs);
			case PRecord(fields):
				var nextFields = new Array<{name:String, pattern:TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
				for (f in fields) {
					nextFields.push({name: f.name, pattern: rewriteValPattern(f.pattern, scopes, assigned, nextId)});
				}
				PRecord(nextFields);
			case POr(patterns):
				var nextPats = new Array<TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (p in patterns) {
					nextPats.push(rewriteValPattern(p, scopes, assigned, nextId));
				}
				POr(nextPats);
		};
	}

	private static function rewriteValExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		scopes:Array<Array<LocalBinding>>,
		assigned:Array<Bool>,
		nextId:Array<Int>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextKind = switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				expr.kind;
			case EField(recv, name):
				EField(rewriteValExpr(recv, scopes, assigned, nextId), name);
			case EIndex(recv, index):
				EIndex(rewriteValExpr(recv, scopes, assigned, nextId), rewriteValExpr(index, scopes, assigned, nextId));
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
						target;
					case TCTMethod(recv, name):
						TCTMethod(rewriteValExpr(recv, scopes, assigned, nextId), name);
					case TCTClosure(callee):
						TCTClosure(rewriteValExpr(callee, scopes, assigned, nextId));
				};
				var nextArgs = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (a in args) {
					nextArgs.push(rewriteValExpr(a, scopes, assigned, nextId));
				}
				ECall(nextTarget, nextArgs);
			case EUnary(op, operand):
				EUnary(op, rewriteValExpr(operand, scopes, assigned, nextId));
			case EBinary(op, left, right):
				EBinary(op, rewriteValExpr(left, scopes, assigned, nextId), rewriteValExpr(right, scopes, assigned, nextId));
			case EArrayLit(elems):
				var nextElems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (e in elems) {
					nextElems.push(rewriteValExpr(e, scopes, assigned, nextId));
				}
				EArrayLit(nextElems);
			case ETupleLit(elems):
				var nextElems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (e in elems) {
					nextElems.push(rewriteValExpr(e, scopes, assigned, nextId));
				}
				ETupleLit(nextElems);
			case ERecordLit(typeName, fields):
				var nextFields = new Array<{name:String, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
				for (f in fields) {
					nextFields.push({name: f.name, value: rewriteValExpr(f.value, scopes, assigned, nextId)});
				}
				ERecordLit(typeName, nextFields);
			case ECond(cond, thenExpr, elseExpr):
				ECond(
					rewriteValExpr(cond, scopes, assigned, nextId),
					rewriteValExpr(thenExpr, scopes, assigned, nextId),
					rewriteValExpr(elseExpr, scopes, assigned, nextId)
				);
			case ECast(inner, targetType, castKind):
				ECast(rewriteValExpr(inner, scopes, assigned, nextId), targetType, castKind);
			case ELambda(params, retType, body):
				scopes.push([]);
				for (p in params) {
					pushShadow(scopes, p.name);
				}
				var nextBody = switch (body) {
					case TLBExpr(inner):
						TLBExpr(rewriteValExpr(inner, scopes, assigned, nextId));
					case TLBBlock(innerStmts):
						TLBBlock(rewriteValStmts(innerStmts, scopes, assigned, nextId));
				};
				scopes.pop();
				ELambda(params, retType, nextBody);
			case EBlockExpr(innerStmts, tail):
				scopes.push([]);
				var nextInner = rewriteValStmts(innerStmts, scopes, assigned, nextId);
				var nextTail = tail == null ? null : rewriteValExpr(tail, scopes, assigned, nextId);
				scopes.pop();
				EBlockExpr(nextInner, nextTail);
			case EExt(ext):
				EExt(switch (ext) {
					case KESafeCall(recv, member):
						KESafeCall(rewriteValExpr(recv, scopes, assigned, nextId), member);
					case KEElvis(left, right):
						KEElvis(rewriteValExpr(left, scopes, assigned, nextId), rewriteValExpr(right, scopes, assigned, nextId));
					case KENotNull(inner):
						KENotNull(rewriteValExpr(inner, scopes, assigned, nextId));
					case KEIsCheck(inner, target, negated):
						KEIsCheck(rewriteValExpr(inner, scopes, assigned, nextId), target, negated);
					case KEWhenExpr(subject, branches, elseExpr):
						var nextSub = subject == null ? null : rewriteValExpr(subject, scopes, assigned, nextId);
						var nextBranches = new Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
						for (b in branches) {
							var nextCond = switch (b.cond) {
								case KWCExpr(ce):
									KWCExpr(rewriteValExpr(ce, scopes, assigned, nextId));
								case KWCIs(_, _):
									b.cond;
								case KWCIn(rc, neg):
									KWCIn(rewriteValExpr(rc, scopes, assigned, nextId), neg);
							};
							nextBranches.push({cond: nextCond, value: rewriteValExpr(b.value, scopes, assigned, nextId)});
						}
						var nextElse = elseExpr == null ? null : rewriteValExpr(elseExpr, scopes, assigned, nextId);
						KEWhenExpr(nextSub, nextBranches, nextElse);
					case KELabeledCall(recv, name, args):
						var nextRecv = recv == null ? null : rewriteValExpr(recv, scopes, assigned, nextId);
						var nextArgs = new Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
						for (a in args) {
							nextArgs.push({label: a.label, value: rewriteValExpr(a.value, scopes, assigned, nextId)});
						}
						KELabeledCall(nextRecv, name, nextArgs);
					case KEClassRef(_):
						ext;
					case KEArrayGet(recv, index):
						KEArrayGet(rewriteValExpr(recv, scopes, assigned, nextId), rewriteValExpr(index, scopes, assigned, nextId));
				});
		};
		return CoreAst.mkExpr(nextKind, expr.ty, expr.span);
	}

	// ---- Pass 2: Redundant KENotNull deduplication ----

	private static function isDoubleFloorOrCeilExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):Bool {
		return switch (expr.kind) {
			case ECall(TCTStaticMethod("kotlin.math", "floor" | "ceil"), _): true;
			case ECond(_, t, e): isDoubleFloorOrCeilExpr(t) && isDoubleFloorOrCeilExpr(e);
			case _: false;
		};
	}

	private static function isNullableCondExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):Bool {
		return switch (expr.kind) {
			case ECond(_, t, e):
				switch (t.kind) {
					case ELit(TLNull): true;
					case _:
						switch (e.kind) {
							case ELit(TLNull): true;
							case _: false;
						}
				}
			case _: false;
		};
	}

	private static function floatWidthOf(
		ty:Null<TType<KotlinTyExt>>
	):Null<Int> {
		return switch (ty) {
			case TTyFloat(w, _): w;
			case _: null;
		};
	}

	private static function collapseStmt(
		stmt:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mutability, init, span):
				var nextInit = init == null ? null : optimizeExpr(init);
				var nextTy = switch (ty) {
					case TTyScalar(TSInt32) if (nextInit != null && isDoubleFloorOrCeilExpr(nextInit)):
						var fw = floatWidthOf(nextInit.ty);
						CoreAst.floatType(fw != null ? fw : 64, FRValue);
					case TTyNullable(_):
						ty;
					case _ if (ty != null && nextInit != null && isNullableCondExpr(nextInit)):
						TTyNullable(ty);
					case _:
						ty;
				};
				if (nextInit != null && isNullableCondExpr(nextInit)) {
					switch (nextInit.ty) {
						case TTyNullable(_):
						case _ if (nextInit.ty != null):
							nextInit = CoreAst.mkExpr(nextInit.kind, CoreAst.nullableType(nextInit.ty), nextInit.span);
						case _:
					}
				}
				SLocal(name, nextTy, mutability, nextInit, span);
			case SAssign(target, op, value, span):
				SAssign(optimizeExpr(target), op, optimizeExpr(value), span);
			case SExpr(expr, span):
				SExpr(optimizeExpr(expr), span);
			case SIf(cond, thenBranch, elseBranch, span):
				var nextThen = collapseStmts(thenBranch);
				var nextElse = elseBranch == null ? null : collapseStmts(elseBranch);
				SIf(optimizeExpr(cond), nextThen, nextElse, span);
			case SWhile(cond, body, span):
				SWhile(optimizeExpr(cond), collapseStmts(body), span);
			case SDoWhile(body, cond, span):
				SDoWhile(collapseStmts(body), optimizeExpr(cond), span);
			case SForIter(itemName, iter, body, span):
				SForIter(itemName, optimizeExpr(iter), collapseStmts(body), span);
			case SForRange(itemName, start, end, inclusive, body, span):
				SForRange(itemName, optimizeExpr(start), optimizeExpr(end), inclusive, collapseStmts(body), span);
			case SSwitch(subject, arms, defaultArm, span):
				var nextArms = new Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (arm in arms) {
					nextArms.push({
						pattern: collapsePattern(arm.pattern),
						guard: arm.guard == null ? null : optimizeExpr(arm.guard),
						body: collapseStmts(arm.body)
					});
				}
				SSwitch(optimizeExpr(subject), nextArms, defaultArm == null ? null : collapseStmts(defaultArm), span);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				STryCatch(
					collapseStmts(tryBody),
					errName,
					catchType,
					collapseStmts(catchBody),
					finallyBody == null ? null : collapseStmts(finallyBody),
					span
				);
			case SReturn(value, span):
				SReturn(value == null ? null : optimizeExpr(value), span);
			case SThrow(value, span):
				SThrow(optimizeExpr(value), span);
			case SBreak(_) | SContinue(_) | SComment(_):
				stmt;
			case SBlock(inner, span):
				SBlock(collapseStmts(inner), span);
			case SExt(ext):
				SExt(switch (ext) {
					case KSSmartCastGuard(localName, targetType, body):
						KSSmartCastGuard(localName, targetType, collapseStmts(body));
					case KSDeclStorage(name, ty, init, nullInitialized, extractsAtDecl, nullInitExtract):
						var nextInit = init == null ? null : optimizeExpr(init);
						var nextTy = switch (ty) {
							case TTyNullable(_): ty;
							case _ if (nextInit != null && isNullableCondExpr(nextInit)): TTyNullable(ty);
							case _: ty;
						};
						KSDeclStorage(name, nextTy, nextInit, nullInitialized, extractsAtDecl, nullInitExtract);
				});
		};
	}

	private static function isNonNullableLocalType(ty:Null<TType<KotlinTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyScalar(_) | TTyFloat(_, _) | TTyArray(_, _) | TTyTuple(_) | TTyResult(_, _):
				true;
			case _:
				false;
		};
	}

	private static function stmtsAlwaysExit(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Bool {
		if (stmts.length == 0) {
			return false;
		}
		return switch (stmts[stmts.length - 1]) {
			case SReturn(_, _) | SThrow(_, _) | SBreak(_) | SContinue(_): true;
			case SBlock(inner, _): stmtsAlwaysExit(inner);
			case _: false;
		};
	}

	private static function nullGuardIdent(cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Null<String> {
		return switch (cond.kind) {
			case EBinary(TBEq, left, right):
				switch [left.kind, right.kind] {
					case [EIdent(n), ELit(TLNull)] | [ELit(TLNull), EIdent(n)]: n;
					case _: null;
				}
			case _: null;
		};
	}

	private static function stripRedundantNullOps(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		nonNullVars:haxe.ds.StringMap<Bool>,
		finalVars:haxe.ds.StringMap<Bool>,
		okSmartCast:haxe.ds.StringMap<Bool>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextKind:TExprKind<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				expr.kind;
			case EUnary(op, operand):
				EUnary(op, stripRedundantNullOps(operand, nonNullVars, finalVars, okSmartCast));
			case EBinary(op, left, right):
				EBinary(op, stripRedundantNullOps(left, nonNullVars, finalVars, okSmartCast), stripRedundantNullOps(right, nonNullVars, finalVars, okSmartCast));
			case EArrayLit(elems):
				EArrayLit([for (e in elems) stripRedundantNullOps(e, nonNullVars, finalVars, okSmartCast)]);
			case ETupleLit(elems):
				ETupleLit([for (e in elems) stripRedundantNullOps(e, nonNullVars, finalVars, okSmartCast)]);
			case ERecordLit(typeName, fields):
				ERecordLit(typeName, [for (f in fields) {name: f.name, value: stripRedundantNullOps(f.value, nonNullVars, finalVars, okSmartCast)}]);
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTMethod(recv, m): TCTMethod(stripRedundantNullOps(recv, nonNullVars, finalVars, okSmartCast), m);
					case TCTClosure(callee): TCTClosure(stripRedundantNullOps(callee, nonNullVars, finalVars, okSmartCast));
					case _: target;
				};
				ECall(nextTarget, [for (a in args) stripRedundantNullOps(a, nonNullVars, finalVars, okSmartCast)]);
			case EField(recv, field):
				EField(stripRedundantNullOps(recv, nonNullVars, finalVars, okSmartCast), field);
			case EIndex(recv, index):
				EIndex(stripRedundantNullOps(recv, nonNullVars, finalVars, okSmartCast), stripRedundantNullOps(index, nonNullVars, finalVars, okSmartCast));
			case ECast(inner, ty, kind):
				// Smart-casted BoringResult.Ok: (subj as BoringResult.Ok<*>).value as T -> subj.value
				var simplified = switch (inner.kind) {
					case EField(fRecv, "value"):
						switch (fRecv.kind) {
							case ECast(subExpr, TTyNamed(nm, localNm, _), _) if (nm == "BoringResult.Ok" || localNm == "BoringResult.Ok" || StringTools.endsWith(nm, ".BoringResult.Ok")):
								switch (subExpr.kind) {
									case EIdent(sn) if (okSmartCast.exists(sn)):
										CoreAst.mkExpr(EField(subExpr, "value"), expr.ty, expr.span);
									case _: null;
								}
							case _: null;
						}
					case _: null;
				};
				if (simplified != null) {
					return simplified;
				}
				ECast(stripRedundantNullOps(inner, nonNullVars, finalVars, okSmartCast), ty, kind);
			case ECond(cond, thenExpr, elseExpr):
				ECond(
					stripRedundantNullOps(cond, nonNullVars, finalVars, okSmartCast),
					stripRedundantNullOps(thenExpr, nonNullVars, finalVars, okSmartCast),
					stripRedundantNullOps(elseExpr, nonNullVars, finalVars, okSmartCast)
				);
			case EBlockExpr(innerStmts, tail):
				var nextNN = nonNullVars.copy();
				var nextF = finalVars.copy();
				var nextOk = okSmartCast.copy();
				var outStmts = stripStmtsWithState(innerStmts, nextNN, nextF, nextOk);
				EBlockExpr(outStmts, tail == null ? null : stripRedundantNullOps(tail, nextNN, nextF, nextOk));
			case ELambda(params, retType, body):
				var nextBody = switch (body) {
					case TLBExpr(be): TLBExpr(stripRedundantNullOps(be, new haxe.ds.StringMap(), new haxe.ds.StringMap(), new haxe.ds.StringMap()));
					case TLBBlock(bs): TLBBlock(collapseStmts(bs));
				};
				ELambda(params, retType, nextBody);
			case EExt(ext):
				switch (ext) {
					case KENotNull(inner):
						var nextInner = stripRedundantNullOps(inner, nonNullVars, finalVars, okSmartCast);
						switch (nextInner.kind) {
							case EExt(KENotNull(_)):
								return nextInner;
							case EIdent(n) if (nonNullVars.exists(n)):
								return nextInner;
							case _:
								EExt(KENotNull(nextInner));
						}
					case KEElvis(left, right):
						var nextLeft = stripRedundantNullOps(left, nonNullVars, finalVars, okSmartCast);
						switch (nextLeft.kind) {
							case EIdent(n) if (nonNullVars.exists(n)):
								return nextLeft;
							case _:
								EExt(KEElvis(nextLeft, stripRedundantNullOps(right, nonNullVars, finalVars, okSmartCast)));
						}
					case KESafeCall(recv, member):
						EExt(KESafeCall(stripRedundantNullOps(recv, nonNullVars, finalVars, okSmartCast), member));
					case KEIsCheck(inner, target, negated):
						EExt(KEIsCheck(stripRedundantNullOps(inner, nonNullVars, finalVars, okSmartCast), target, negated));
					case KEWhenExpr(subject, branches, elseExpr):
						var nextSub = subject == null ? null : stripRedundantNullOps(subject, nonNullVars, finalVars, okSmartCast);
						var subName = nextSub != null ? switch (nextSub.kind) { case EIdent(n): n; case _: null; } : null;
						var nextBranches = new Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
						for (b in branches) {
							var nextCond = switch (b.cond) {
								case KWCExpr(ce): KWCExpr(stripRedundantNullOps(ce, nonNullVars, finalVars, okSmartCast));
								case KWCIs(_, _): b.cond;
								case KWCIn(rc, neg): KWCIn(stripRedundantNullOps(rc, nonNullVars, finalVars, okSmartCast), neg);
							};
							var branchOk = okSmartCast.copy();
							if (subName != null) {
								switch (b.cond) {
									case KWCIs(TTyNamed(nm, localNm, _), false) if (nm == "BoringResult.Ok" || localNm == "BoringResult.Ok" || StringTools.endsWith(nm, ".BoringResult.Ok")):
										branchOk.set(subName, true);
									case _:
								}
							}
							nextBranches.push({cond: nextCond, value: stripRedundantNullOps(b.value, nonNullVars, finalVars, branchOk)});
						}
						var nextElse = elseExpr == null ? null : stripRedundantNullOps(elseExpr, nonNullVars, finalVars, okSmartCast);
						EExt(KEWhenExpr(nextSub, nextBranches, nextElse));
					case KELabeledCall(recv, name, args):
						var nextRecv = recv == null ? null : stripRedundantNullOps(recv, nonNullVars, finalVars, okSmartCast);
						var nextArgs = [for (a in args) {label: a.label, value: stripRedundantNullOps(a.value, nonNullVars, finalVars, okSmartCast)}];
						EExt(KELabeledCall(nextRecv, name, nextArgs));
					case KEClassRef(_):
						expr.kind;
					case KEArrayGet(recv, index):
						EExt(KEArrayGet(stripRedundantNullOps(recv, nonNullVars, finalVars, okSmartCast), stripRedundantNullOps(index, nonNullVars, finalVars, okSmartCast)));
				};
		};
		return CoreAst.mkExpr(nextKind, expr.ty, expr.span);
	}

	private static function stripStmtsWithState(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		nonNullVars:haxe.ds.StringMap<Bool>,
		finalVars:haxe.ds.StringMap<Bool>,
		okSmartCast:haxe.ds.StringMap<Bool>,
		?widenedFloatVars:haxe.ds.StringMap<Int>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		if (widenedFloatVars == null) {
			widenedFloatVars = new haxe.ds.StringMap<Int>();
		}
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (s in stmts) {
			var next = switch (s) {
				case SLocal(name, ty, mutability, init, span):
					var nextInit = init == null ? null : stripRedundantNullOps(init, nonNullVars, finalVars, okSmartCast);
					var nextTy = switch (ty) {
						case TTyScalar(TSInt32) if (nextInit != null && isDoubleFloorOrCeilExpr(nextInit)):
							var fw = floatWidthOf(nextInit.ty);
							var resolvedW = fw != null ? fw : 64;
							widenedFloatVars.set(name, resolvedW);
							CoreAst.floatType(resolvedW, FRValue);
						case TTyNullable(_):
							widenedFloatVars.remove(name);
							ty;
						case _ if (ty != null && nextInit != null && isNullableCondExpr(nextInit)):
							widenedFloatVars.remove(name);
							TTyNullable(ty);
						case _:
							widenedFloatVars.remove(name);
							ty;
					};
					if (nextInit != null && isNullableCondExpr(nextInit)) {
						switch (nextInit.ty) {
							case TTyNullable(_):
							case _ if (nextInit.ty != null):
								nextInit = CoreAst.mkExpr(nextInit.kind, CoreAst.nullableType(nextInit.ty), nextInit.span);
							case _:
						}
					}
					var isFinal = mutability == TMFinal || mutability == TMLet || mutability == TMConst;
					var initNonNull = nextInit != null && isNonNullableLocalType(nextInit.ty);
					if (isFinal) finalVars.set(name, true) else finalVars.remove(name);
					if (isFinal && (isNonNullableLocalType(nextTy) || initNonNull)) nonNullVars.set(name, true) else nonNullVars.remove(name);
					SLocal(name, nextTy, mutability, nextInit, span);
				case SAssign(target, op, value, span):
					var nextVal = stripRedundantNullOps(value, nonNullVars, finalVars, okSmartCast);
					switch (target.kind) {
						case EIdent(tn) if (widenedFloatVars.exists(tn)):
							var fw = widenedFloatVars.get(tn);
							switch (nextVal.kind) {
								case ELit(TLInt(iv, _)):
									nextVal = CoreAst.mkExpr(ELit(TLFloat(Std.string(iv) + ".0", fw)), CoreAst.floatType(fw, FRValue), nextVal.span);
								case _:
							}
						case _:
					}
					SAssign(stripRedundantNullOps(target, nonNullVars, finalVars, okSmartCast), op, nextVal, span);
				case SExpr(expr, span):
					SExpr(stripRedundantNullOps(expr, nonNullVars, finalVars, okSmartCast), span);
				case SIf(cond, thenBranch, elseBranch, span):
					var nextCond = stripRedundantNullOps(cond, nonNullVars, finalVars, okSmartCast);
					var nextThen = stripStmtsWithState(thenBranch, nonNullVars.copy(), finalVars.copy(), okSmartCast.copy(), widenedFloatVars.copy());
					var nextElse = elseBranch == null ? null : stripStmtsWithState(elseBranch, nonNullVars.copy(), finalVars.copy(), okSmartCast.copy(), widenedFloatVars.copy());
					var guarded = nullGuardIdent(nextCond);
					if (guarded != null && finalVars.exists(guarded) && stmtsAlwaysExit(nextThen)) {
						nonNullVars.set(guarded, true);
					}
					SIf(nextCond, nextThen, nextElse, span);
				case SWhile(cond, body, span):
					SWhile(stripRedundantNullOps(cond, nonNullVars, finalVars, okSmartCast), stripStmtsWithState(body, nonNullVars.copy(), finalVars.copy(), okSmartCast.copy(), widenedFloatVars.copy()), span);
				case SDoWhile(body, cond, span):
					SDoWhile(stripStmtsWithState(body, nonNullVars.copy(), finalVars.copy(), okSmartCast.copy(), widenedFloatVars.copy()), stripRedundantNullOps(cond, nonNullVars, finalVars, okSmartCast), span);
				case SForIter(itemName, iter, body, span):
					var bNN = nonNullVars.copy(); bNN.remove(itemName);
					var bF = finalVars.copy(); bF.remove(itemName);
					SForIter(itemName, stripRedundantNullOps(iter, nonNullVars, finalVars, okSmartCast), stripStmtsWithState(body, bNN, bF, okSmartCast.copy(), widenedFloatVars.copy()), span);
				case SForRange(itemName, start, end, inclusive, body, span):
					var bNN = nonNullVars.copy(); bNN.set(itemName, true);
					var bF = finalVars.copy(); bF.set(itemName, true);
					SForRange(itemName, stripRedundantNullOps(start, nonNullVars, finalVars, okSmartCast), stripRedundantNullOps(end, nonNullVars, finalVars, okSmartCast), inclusive, stripStmtsWithState(body, bNN, bF, okSmartCast.copy(), widenedFloatVars.copy()), span);
				case SReturn(value, span):
					SReturn(value == null ? null : stripRedundantNullOps(value, nonNullVars, finalVars, okSmartCast), span);
				case SThrow(value, span):
					SThrow(stripRedundantNullOps(value, nonNullVars, finalVars, okSmartCast), span);
				case SBlock(inner, span):
					SBlock(stripStmtsWithState(inner, nonNullVars.copy(), finalVars.copy(), okSmartCast.copy(), widenedFloatVars.copy()), span);
				case _:
					collapseStmt(s);
			};
			out.push(next);
		}
		return out;
	}

	private static function collapseStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		return stripStmtsWithState(stmts, new haxe.ds.StringMap(), new haxe.ds.StringMap(), new haxe.ds.StringMap());
	}

	private static function collapsePattern(
		pattern:TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (pattern) {
			case PWildcard | PBind(_, _):
				pattern;
			case PLit(expr):
				PLit(optimizeExpr(expr));
			case PEnum(enumName, variantName, args):
				var nextArgs = new Array<TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (a in args) {
					nextArgs.push(collapsePattern(a));
				}
				PEnum(enumName, variantName, nextArgs);
			case PRecord(fields):
				var nextFields = new Array<{name:String, pattern:TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
				for (f in fields) {
					nextFields.push({name: f.name, pattern: collapsePattern(f.pattern)});
				}
				PRecord(nextFields);
			case POr(patterns):
				var nextPats = new Array<TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (p in patterns) {
					nextPats.push(collapsePattern(p));
				}
				POr(nextPats);
		};
	}

	private static function optimizeExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				expr;
			case EField(recv, name):
				CoreAst.mkExpr(EField(optimizeExpr(recv), name), expr.ty, expr.span);
			case EIndex(recv, index):
				CoreAst.mkExpr(EIndex(optimizeExpr(recv), optimizeExpr(index)), expr.ty, expr.span);
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
						target;
					case TCTMethod(recv, name):
						TCTMethod(optimizeExpr(recv), name);
					case TCTClosure(callee):
						TCTClosure(optimizeExpr(callee));
				};
				var nextArgs = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (a in args) {
					nextArgs.push(optimizeExpr(a));
				}
				CoreAst.mkExpr(ECall(nextTarget, nextArgs), expr.ty, expr.span);
			case EUnary(op, operand):
				CoreAst.mkExpr(EUnary(op, optimizeExpr(operand)), expr.ty, expr.span);
			case EBinary(op, left, right):
				CoreAst.mkExpr(EBinary(op, optimizeExpr(left), optimizeExpr(right)), expr.ty, expr.span);
			case EArrayLit(elems):
				var nextElems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (e in elems) {
					nextElems.push(optimizeExpr(e));
				}
				CoreAst.mkExpr(EArrayLit(nextElems), expr.ty, expr.span);
			case ETupleLit(elems):
				var nextElems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (e in elems) {
					nextElems.push(optimizeExpr(e));
				}
				CoreAst.mkExpr(ETupleLit(nextElems), expr.ty, expr.span);
			case ERecordLit(typeName, fields):
				var nextFields = new Array<{name:String, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
				for (f in fields) {
					nextFields.push({name: f.name, value: optimizeExpr(f.value)});
				}
				CoreAst.mkExpr(ERecordLit(typeName, nextFields), expr.ty, expr.span);
			case ECond(cond, thenExpr, elseExpr):
				CoreAst.mkExpr(ECond(optimizeExpr(cond), optimizeExpr(thenExpr), optimizeExpr(elseExpr)), expr.ty, expr.span);
			case ECast(inner, targetType, castKind):
				CoreAst.mkExpr(ECast(optimizeExpr(inner), targetType, castKind), expr.ty, expr.span);
			case ELambda(params, retType, body):
				var nextBody = switch (body) {
					case TLBExpr(inner):
						TLBExpr(optimizeExpr(inner));
					case TLBBlock(innerStmts):
						TLBBlock(collapseStmts(innerStmts));
				};
				CoreAst.mkExpr(ELambda(params, retType, nextBody), expr.ty, expr.span);
			case EBlockExpr(innerStmts, tail):
				CoreAst.mkExpr(EBlockExpr(collapseStmts(innerStmts), tail == null ? null : optimizeExpr(tail)), expr.ty, expr.span);
			case EExt(ext):
				switch (ext) {
					case KENotNull(inner):
						var nextInner = optimizeExpr(inner);
						switch (nextInner.kind) {
							case EExt(KENotNull(_)):
								nextInner;
							case _:
								CoreAst.mkExpr(EExt(KENotNull(nextInner)), expr.ty, expr.span);
						}
					case KESafeCall(recv, member):
						CoreAst.mkExpr(EExt(KESafeCall(optimizeExpr(recv), member)), expr.ty, expr.span);
					case KEElvis(left, right):
						CoreAst.mkExpr(EExt(KEElvis(optimizeExpr(left), optimizeExpr(right))), expr.ty, expr.span);
					case KEIsCheck(inner, target, negated):
						CoreAst.mkExpr(EExt(KEIsCheck(optimizeExpr(inner), target, negated)), expr.ty, expr.span);
					case KEWhenExpr(subject, branches, elseExpr):
						var nextSub = subject == null ? null : optimizeExpr(subject);
						var nextBranches = new Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
						for (b in branches) {
							var nextCond = switch (b.cond) {
								case KWCExpr(ce):
									KWCExpr(optimizeExpr(ce));
								case KWCIs(_, _):
									b.cond;
								case KWCIn(rc, neg):
									KWCIn(optimizeExpr(rc), neg);
							};
							nextBranches.push({cond: nextCond, value: optimizeExpr(b.value)});
						}
						var nextElse = elseExpr == null ? null : optimizeExpr(elseExpr);
						CoreAst.mkExpr(EExt(KEWhenExpr(nextSub, nextBranches, nextElse)), expr.ty, expr.span);
					case KELabeledCall(recv, name, args):
						var nextRecv = recv == null ? null : optimizeExpr(recv);
						var nextArgs = new Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
						for (a in args) {
							nextArgs.push({label: a.label, value: optimizeExpr(a.value)});
						}
						CoreAst.mkExpr(EExt(KELabeledCall(nextRecv, name, nextArgs)), expr.ty, expr.span);
					case KEClassRef(_):
						expr;
					case KEArrayGet(recv, index):
						CoreAst.mkExpr(EExt(KEArrayGet(optimizeExpr(recv), optimizeExpr(index))), expr.ty, expr.span);
				}
		};
	}

	// ---- Pass 3: const val promotion ----

	private static function isKotlinConstType(ty:TType<KotlinTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(scalar):
				switch (scalar) {
					case TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSString | TSChar:
						true;
					case TSVoid | TSBytes | TSNever | TSUnit:
						false;
				}
			case TTyFloat(_, _):
				true;
			case TTyNamed(_, _, _) | TTyParam(_) | TTyNullable(_) | TTyArray(_, _) | TTyTuple(_) | TTyFn(_, _) | TTyResult(_, _) | TTyExt(_):
				false;
		};
	}

	private static function isPureConstExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):Bool {
		return switch (expr.kind) {
			case ELit(lit):
				switch (lit) {
					case TLInt(_, _, _) | TLFloat(_, _) | TLBool(_) | TLString(_) | TLChar(_):
						true;
					case TLNull:
						false;
				}
			case EUnary(op, operand):
				switch (op) {
					case TUNeg | TUPlus | TUNot:
						isPureConstExpr(operand);
					case TUBitNot:
						false;
				}
			case EBinary(op, left, right):
				switch (op) {
					case TBAdd | TBSub | TBMul | TBDiv | TBMod | TBEq | TBNotEq | TBLt | TBLtEq | TBGt | TBGtEq | TBBoolAnd | TBBoolOr:
						isPureConstExpr(left) && isPureConstExpr(right);
					case TBBitAnd | TBBitOr | TBBitXor | TBShl | TBShr | TBUShr:
						false;
				}
			case EIdent(_) | EQualifiedIdent(_, _) | EField(_, _) | EIndex(_, _) | ECall(_, _) | EArrayLit(_) | ETupleLit(_) | ERecordLit(_, _) | ECond(_, _, _) | ECast(_, _, _) | ELambda(_, _, _) | EBlockExpr(_, _) | EExt(_):
				false;
		};
	}

	// ---- Pass 4: Smart-cast narrowing & null-initialized local dereference ----

	private static function isNonNullConstLit(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull): false;
			case ELit(_): true;
			case _: false;
		};
	}

	private static function extractNullCheckVar(
		cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		wantNotNull:Bool
	):Null<String> {
		var targetOp:TBinOp = wantNotNull ? TBNotEq : TBEq;
		return switch (cond.kind) {
			case EBinary(op, left, right) if (op == targetOp):
				switch [left.kind, right.kind] {
					case [EIdent(name), ELit(TLNull)]: name;
					case [ELit(TLNull), EIdent(name)]: name;
					case _: null;
				}
			case EBinary(TBEq, left, right) if (wantNotNull):
				switch [left.kind, right.kind] {
					case [EIdent(name), _] if (isNonNullConstLit(right)): name;
					case [_, EIdent(name)] if (isNonNullConstLit(left)): name;
					case _: null;
				}
			case EBinary(TBBoolOr, left, right) if (wantNotNull):
				var lName = extractNullCheckVar(left, true);
				var rName = extractNullCheckVar(right, true);
				(lName != null && lName == rName) ? lName : null;
			case _: null;
		};
	}

	private static function isKotlinNonNullTy(ty:TType<KotlinTyExt>):Bool {
		return switch (ty) {
			case TTyNullable(_): false;
			case _: true;
		};
	}

	private static function blockAlwaysExits(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Bool {
		if (stmts.length == 0) return false;
		return switch (stmts[stmts.length - 1]) {
			case SReturn(_, _) | SThrow(_, _): true;
			case SBlock(inner, _): blockAlwaysExits(inner);
			case _: false;
		};
	}

	private static function blockAssignsNonNull(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>, name:String):Bool {
		if (stmts.length == 0) return false;
		return switch (stmts[stmts.length - 1]) {
			case SAssign({kind: EIdent(n)}, _, val, _) if (n == name):
				switch (val.kind) {
					case ELit(TLNull): false;
					case _: isKotlinNonNullTy(val.ty);
				}
			case _: false;
		};
	}

	private static function namedTypeKey(ty:TType<KotlinTyExt>):Null<String> {
		return switch (ty) {
			case TTyNamed(full, _, _): full;
			case _: null;
		};
	}

	private static function stripSmartCastExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		subjName:String,
		variantFull:String
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.kind) {
			case ECast(inner, targetType, TCDowncast):
				var nextInner = stripSmartCastExpr(inner, subjName, variantFull);
				var targetKey = namedTypeKey(targetType);
				switch (nextInner.kind) {
					case EIdent(n) if (n == subjName && targetKey == variantFull && !StringTools.startsWith(variantFull, "BoringResult.")):
						CoreAst.mkExpr(nextInner.kind, targetType, nextInner.span);
					case _:
						CoreAst.mkExpr(ECast(nextInner, targetType, TCDowncast), expr.ty, expr.span);
				}
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTMethod(recv, name): TCTMethod(stripSmartCastExpr(recv, subjName, variantFull), name);
					case TCTClosure(callee): TCTClosure(stripSmartCastExpr(callee, subjName, variantFull));
					case _: target;
				};
				var nextArgs = [for (a in args) stripSmartCastExpr(a, subjName, variantFull)];
				CoreAst.mkExpr(ECall(nextTarget, nextArgs), expr.ty, expr.span);
			case EField(recv, name):
				CoreAst.mkExpr(EField(stripSmartCastExpr(recv, subjName, variantFull), name), expr.ty, expr.span);
			case EBlockExpr(innerStmts, tail):
				var nextStmts = [for (st in innerStmts) stripSmartCastStmt(st, subjName, variantFull)];
				CoreAst.mkExpr(EBlockExpr(nextStmts, tail == null ? null : stripSmartCastExpr(tail, subjName, variantFull)), expr.ty, expr.span);
			case _:
				expr;
		};
	}

	private static function stripSmartCastStmt(
		stmt:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		subjName:String,
		variantFull:String
	):TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mut, init, span):
				SLocal(name, ty, mut, init == null ? null : stripSmartCastExpr(init, subjName, variantFull), span);
			case SAssign(target, op, value, span):
				SAssign(target, op, stripSmartCastExpr(value, subjName, variantFull), span);
			case SReturn(value, span):
				SReturn(value == null ? null : stripSmartCastExpr(value, subjName, variantFull), span);
			case SExpr(e, span):
				SExpr(stripSmartCastExpr(e, subjName, variantFull), span);
			case SBlock(inner, span):
				SBlock([for (st in inner) stripSmartCastStmt(st, subjName, variantFull)], span);
			case _:
				stmt;
		};
	}

	private static function isGuaranteedNonNullExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		narrowed:Array<String>
	):Bool {
		return switch (expr.kind) {
			case EIdent(vname): narrowed.indexOf(vname) >= 0;
			case EField(_, "code"): true;
			case _: false;
		};
	}

	private static function narrowNullSafetyStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		narrowed:Array<String>,
		nullInits:Array<String>,
		?forcedNotNull:Array<String>,
		?closureWritten:Map<String, Bool>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var narrowed = narrowed.copy();
		var localNullInits = nullInits.copy();
		var localForced = forcedNotNull == null ? new Array<String>() : forcedNotNull.copy();
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, mut, init, span):
					var nextInit = init == null ? null : narrowNullSafetyExpr(init, narrowed, localNullInits, localForced, closureWritten);
					var nextTy = ty;
					var nIdx = narrowed.indexOf(name);
					if (nIdx >= 0) narrowed.splice(nIdx, 1);
					var fIdx = localForced.indexOf(name);
					if (fIdx >= 0) localForced.splice(fIdx, 1);
					if (init != null) {
						switch (init.kind) {
							case ELit(TLNull):
								if (localNullInits.indexOf(name) < 0) {
									localNullInits.push(name);
								}
								if (nextTy != null) {
									switch (nextTy) {
										case TTyNullable(_):
										case _: nextTy = CoreAst.nullableType(nextTy);
									}
								}
							case _:
								var idx = localNullInits.indexOf(name);
								if (idx >= 0) {
									localNullInits.splice(idx, 1);
								}
								if (nextTy != null && exprHasNullBranch(init)) {
									switch (nextTy) {
										case TTyNullable(_):
										case _: nextTy = CoreAst.nullableType(nextTy);
									}
									if (nextInit != null) {
										switch (nextInit.ty) {
											case TTyNullable(_):
											case _ if (nextInit.ty != null):
												nextInit = CoreAst.mkExpr(nextInit.kind, CoreAst.nullableType(nextInit.ty), nextInit.span);
											case _:
										}
									}
								}
						}
					}
					if (mut != TMVar && nextInit != null && ((nextTy != null && isKotlinNonNullTy(nextTy)) || isGuaranteedNonNullExpr(nextInit, narrowed))) {
						if (narrowed.indexOf(name) < 0) narrowed.push(name);
					}
					out.push(SLocal(name, nextTy, mut, nextInit, span));
				case SAssign(target, op, value, span):
					var nextTarget = narrowNullSafetyExpr(target, narrowed, localNullInits, null, closureWritten);
					var nextValue = narrowNullSafetyExpr(value, narrowed, localNullInits, localForced, closureWritten);
					switch (target.kind) {
						case EIdent(name):
							switch (value.kind) {
								case ELit(TLNull):
									if (localNullInits.indexOf(name) < 0) {
										localNullInits.push(name);
									}
									var fIdx = localForced.indexOf(name);
									if (fIdx >= 0) localForced.splice(fIdx, 1);
									var nIdx = narrowed.indexOf(name);
									if (nIdx >= 0) narrowed.splice(nIdx, 1);
								case _:
									var idx = localNullInits.indexOf(name);
									if (idx >= 0) {
										localNullInits.splice(idx, 1);
									}
									var fIdx = localForced.indexOf(name);
									if (fIdx >= 0) localForced.splice(fIdx, 1);
									if (!((nextValue.ty != null && isKotlinNonNullTy(nextValue.ty) && !exprHasNullBranch(nextValue)) || isGuaranteedNonNullExpr(nextValue, narrowed))) {
										var nIdx = narrowed.indexOf(name);
										if (nIdx >= 0) narrowed.splice(nIdx, 1);
									}
							}
						case _:
					}
					out.push(SAssign(nextTarget, op, nextValue, span));
				case SIf(cond, thenBranch, elseBranch, span):
					var nextCond = narrowNullSafetyExpr(cond, narrowed, localNullInits, localForced, closureWritten);
					var thenNarrowed = narrowed.copy();
					var nnThen = extractNullCheckVar(nextCond, true);
					if (nnThen != null && thenNarrowed.indexOf(nnThen) < 0 && (closureWritten == null || !closureWritten.exists(nnThen))) {
						thenNarrowed.push(nnThen);
					}
					var nextThen = narrowNullSafetyStmts(thenBranch, thenNarrowed, localNullInits, localForced, closureWritten);
					var nextElse:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>> = null;
					if (elseBranch != null) {
						var elseNarrowed = narrowed.copy();
						var nnElse = extractNullCheckVar(nextCond, false);
						if (nnElse != null && elseNarrowed.indexOf(nnElse) < 0 && (closureWritten == null || !closureWritten.exists(nnElse))) {
							elseNarrowed.push(nnElse);
						}
						nextElse = narrowNullSafetyStmts(elseBranch, elseNarrowed, localNullInits, localForced, closureWritten);
					}
					out.push(SIf(nextCond, nextThen, nextElse, span));
					if (elseBranch == null) {
						var nnAfter = extractNullCheckVar(nextCond, false);
						if (nnAfter != null && (blockAlwaysExits(nextThen) || blockAssignsNonNull(nextThen, nnAfter)) && (closureWritten == null || !closureWritten.exists(nnAfter))) {
							if (narrowed.indexOf(nnAfter) < 0) narrowed.push(nnAfter);
						}
					}
				case SBlock(inner, span):
					var assignedInBlock = collectBlockDefAssignedNonNull(inner, localNullInits);
					out.push(SBlock(narrowNullSafetyStmts(inner, narrowed, localNullInits, localForced, closureWritten), span));
					for (aname in assignedInBlock) {
						var aIdx = localNullInits.indexOf(aname);
						if (aIdx >= 0) localNullInits.splice(aIdx, 1);
						if (localForced.indexOf(aname) < 0) localForced.push(aname);
					}
				case SWhile(cond, body, span):
					var nextCond = narrowNullSafetyExpr(cond, narrowed, localNullInits, localForced, closureWritten);
					var bodyNarrowed = narrowed.copy();
					var nn = extractNullCheckVar(nextCond, true);
					if (nn != null && bodyNarrowed.indexOf(nn) < 0 && (closureWritten == null || !closureWritten.exists(nn))) {
						bodyNarrowed.push(nn);
					}
					out.push(SWhile(nextCond, narrowNullSafetyStmts(body, bodyNarrowed, localNullInits, localForced, closureWritten), span));
				case SDoWhile(body, cond, span):
					out.push(SDoWhile(narrowNullSafetyStmts(body, narrowed, localNullInits, localForced, closureWritten), narrowNullSafetyExpr(cond, narrowed, localNullInits, localForced, closureWritten), span));
				case SForIter(itemName, iter, body, span):
					out.push(SForIter(itemName, narrowNullSafetyExpr(iter, narrowed, localNullInits, localForced, closureWritten), narrowNullSafetyStmts(body, narrowed, localNullInits, localForced, closureWritten), span));
				case SForRange(itemName, start, end, inclusive, body, span):
					out.push(SForRange(itemName, narrowNullSafetyExpr(start, narrowed, localNullInits, localForced, closureWritten), narrowNullSafetyExpr(end, narrowed, localNullInits, localForced, closureWritten), inclusive, narrowNullSafetyStmts(body, narrowed, localNullInits, localForced, closureWritten), span));
				case SSwitch(subject, arms, defaultArm, span):
					var nextSubj = narrowNullSafetyExpr(subject, narrowed, localNullInits, localForced, closureWritten);
					var nextArms = new Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
					for (arm in arms) {
						nextArms.push({
							pattern: arm.pattern,
							guard: arm.guard == null ? null : narrowNullSafetyExpr(arm.guard, narrowed, localNullInits, localForced, closureWritten),
							body: narrowNullSafetyStmts(arm.body, narrowed, localNullInits, localForced, closureWritten)
						});
					}
					var nextDef = defaultArm == null ? null : narrowNullSafetyStmts(defaultArm, narrowed, localNullInits, localForced, closureWritten);
					var assignedInSwitch = collectSwitchDefAssignedNonNull(subject, arms, defaultArm, localNullInits);
					out.push(SSwitch(nextSubj, nextArms, nextDef, span));
					for (aname in assignedInSwitch) {
						var aIdx = localNullInits.indexOf(aname);
						if (aIdx >= 0) localNullInits.splice(aIdx, 1);
						if (localForced.indexOf(aname) < 0) localForced.push(aname);
					}
				case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
					out.push(STryCatch(
						narrowNullSafetyStmts(tryBody, narrowed, localNullInits, localForced, closureWritten),
						errName,
						catchType,
						narrowNullSafetyStmts(catchBody, narrowed, localNullInits, localForced, closureWritten),
						finallyBody == null ? null : narrowNullSafetyStmts(finallyBody, narrowed, localNullInits, localForced, closureWritten),
						span
					));
				case SReturn(value, span):
					out.push(SReturn(value == null ? null : narrowNullSafetyExpr(value, narrowed, localNullInits, localForced, closureWritten), span));
				case SThrow(value, span):
					out.push(SThrow(narrowNullSafetyExpr(value, narrowed, localNullInits, localForced, closureWritten), span));
				case SExpr(expr, span):
					out.push(SExpr(narrowNullSafetyExpr(expr, narrowed, localNullInits, localForced, closureWritten), span));
				case SBreak(_) | SContinue(_) | SComment(_):
					out.push(s);
				case SExt(ext):
					out.push(SExt(switch (ext) {
						case KSSmartCastGuard(localName, targetType, body):
							KSSmartCastGuard(localName, targetType, narrowNullSafetyStmts(body, narrowed, localNullInits, localForced, closureWritten));
						case KSDeclStorage(name, ty, init, nullInitialized, extractsAtDecl, nullInitExtract):
							var nextInit = init == null ? null : narrowNullSafetyExpr(init, narrowed, localNullInits, localForced, closureWritten);
							var nextTy = ty;
							var fIdx = localForced.indexOf(name);
							if (fIdx >= 0) localForced.splice(fIdx, 1);
							if (nullInitialized) {
								if (localNullInits.indexOf(name) < 0) localNullInits.push(name);
							} else {
								var nIdx = localNullInits.indexOf(name);
								if (nIdx >= 0) localNullInits.splice(nIdx, 1);
								if (nextInit != null && exprHasNullBranch(nextInit)) {
									switch (nextTy) {
										case TTyNullable(_):
										case _: nextTy = CoreAst.nullableType(nextTy);
									}
								}
								if (nextInit != null && (isKotlinNonNullTy(nextTy) || isGuaranteedNonNullExpr(nextInit, narrowed))) {
									if (narrowed.indexOf(name) < 0) narrowed.push(name);
								}
							}
							KSDeclStorage(name, nextTy, nextInit, nullInitialized, extractsAtDecl, nullInitExtract);
					}));
			}
		}
		return out;
	}

	private static function stmtsDefinitelyExit(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Bool {
		if (stmts.length == 0) return false;
		return switch (stmts[stmts.length - 1]) {
			case SReturn(_, _) | SThrow(_, _): true;
			case SBlock(inner, _): stmtsDefinitelyExit(inner);
			case _: false;
		};
	}

	private static function collectArmDefAssignedNonNull(
		body:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		candidates:Array<String>
	):Array<String> {
		var assigned = new Array<String>();
		for (s in body) {
			switch (s) {
				case SAssign(target, null, value, _):
					switch ([target.kind, value.kind]) {
						case [EIdent(name), ELit(TLNull)]:
							var idx = assigned.indexOf(name);
							if (idx >= 0) assigned.splice(idx, 1);
						case [EIdent(name), _] if (candidates.indexOf(name) >= 0):
							var isNonNull = value.ty != null && isKotlinNonNullTy(value.ty) && !exprHasNullBranch(value);
							if (isNonNull) {
								if (assigned.indexOf(name) < 0) assigned.push(name);
							} else {
								var idx = assigned.indexOf(name);
								if (idx >= 0) assigned.splice(idx, 1);
							}
						case _:
					}
				case SBlock(inner, _):
					for (n in collectBlockDefAssignedNonNull(inner, candidates)) {
						if (assigned.indexOf(n) < 0) assigned.push(n);
					}
				case SSwitch(subj, arms, defArm, _):
					for (n in collectSwitchDefAssignedNonNull(subj, arms, defArm, candidates)) {
						if (assigned.indexOf(n) < 0) assigned.push(n);
					}
				case _:
			}
		}
		return assigned;
	}

	private static function collectSwitchDefAssignedNonNull(
		subject:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		arms:Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		defaultArm:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>>,
		candidates:Array<String>
	):Array<String> {
		var hasExhaustiveThrow = switch (subject.kind) {
			case EField(_, "ordinal"): arms.length > 0;
			case _: false;
		};
		if (candidates.length == 0 || (defaultArm == null && !hasExhaustiveThrow)) return [];
		var common:Null<Array<String>> = null;
		var bodies = new Array<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>>();
		for (arm in arms) bodies.push(arm.body);
		if (defaultArm != null) bodies.push(defaultArm);
		for (body in bodies) {
			if (stmtsDefinitelyExit(body)) continue;
			var armAssigned = collectArmDefAssignedNonNull(body, candidates);
			if (common == null) {
				common = armAssigned;
			} else {
				var nextCommon = new Array<String>();
				for (n in common) {
					if (armAssigned.indexOf(n) >= 0) nextCommon.push(n);
				}
				common = nextCommon;
			}
			if (common.length == 0) return [];
		}
		return common == null ? [] : common;
	}

	private static function collectBlockDefAssignedNonNull(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		candidates:Array<String>
	):Array<String> {
		if (candidates.length == 0) return [];
		var assigned = new Array<String>();
		for (s in stmts) {
			switch (s) {
				case SSwitch(subj, arms, defArm, _):
					for (n in collectSwitchDefAssignedNonNull(subj, arms, defArm, candidates)) {
						if (assigned.indexOf(n) < 0) assigned.push(n);
					}
				case SBlock(inner, _):
					for (n in collectBlockDefAssignedNonNull(inner, candidates)) {
						if (assigned.indexOf(n) < 0) assigned.push(n);
					}
				case _:
			}
		}
		return assigned;
	}

	private static function narrowNullSafetyExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		narrowed:Array<String>,
		nullInits:Array<String>,
		?forcedNotNull:Array<String>,
		?closureWritten:Map<String, Bool>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.kind) {
			case EIdent(vname) if (forcedNotNull != null && forcedNotNull.indexOf(vname) >= 0):
				var baseTy = switch (expr.ty) {
					case TTyNullable(inner): inner;
					case _: expr.ty;
				};
				CoreAst.mkExpr(EExt(KENotNull(CoreAst.mkExpr(expr.kind, CoreAst.nullableType(baseTy), expr.span))), baseTy, expr.span);
			case EIdent(vname) if (nullInits.indexOf(vname) >= 0 && narrowed.indexOf(vname) < 0):
				switch (expr.ty) {
					case TTyNullable(_): expr;
					case _: CoreAst.mkExpr(expr.kind, CoreAst.nullableType(expr.ty), expr.span);
				}
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				expr;
			case EField(recv, name):
				var nextRecv = narrowNullSafetyExpr(recv, narrowed, nullInits, forcedNotNull, closureWritten);
				switch (nextRecv.kind) {
					case EIdent(vname) if (nullInits.indexOf(vname) >= 0 && narrowed.indexOf(vname) < 0):
						var asserted = CoreAst.mkExpr(EExt(KENotNull(nextRecv)), nextRecv.ty, nextRecv.span);
						CoreAst.mkExpr(EField(asserted, name), expr.ty, expr.span);
					case _:
						CoreAst.mkExpr(EField(nextRecv, name), expr.ty, expr.span);
				}
			case EIndex(recv, index):
				CoreAst.mkExpr(EIndex(narrowNullSafetyExpr(recv, narrowed, nullInits, forcedNotNull, closureWritten), narrowNullSafetyExpr(index, narrowed, nullInits, forcedNotNull, closureWritten)), expr.ty, expr.span);
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): target;
					case TCTMethod(recv, name):
						TCTMethod(narrowNullSafetyExpr(recv, narrowed, nullInits, forcedNotNull, closureWritten), name);
					case TCTClosure(callee):
						TCTClosure(narrowNullSafetyExpr(callee, narrowed, nullInits, forcedNotNull, closureWritten));
				};
				var nextArgs = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (a in args) {
					nextArgs.push(narrowNullSafetyExpr(a, narrowed, nullInits, forcedNotNull, closureWritten));
				}
				CoreAst.mkExpr(ECall(nextTarget, nextArgs), expr.ty, expr.span);
			case EUnary(op, operand):
				CoreAst.mkExpr(EUnary(op, narrowNullSafetyExpr(operand, narrowed, nullInits, forcedNotNull, closureWritten)), expr.ty, expr.span);
			case EBinary(op, left, right):
				var nextLeft = narrowNullSafetyExpr(left, narrowed, nullInits, forcedNotNull, closureWritten);
				var rightNarrowed = narrowed;
				if (op == TBBoolAnd) {
					var nnAnd = extractNullCheckVar(nextLeft, true);
					if (nnAnd != null && rightNarrowed.indexOf(nnAnd) < 0 && (closureWritten == null || !closureWritten.exists(nnAnd))) {
						rightNarrowed = rightNarrowed.copy();
						rightNarrowed.push(nnAnd);
					}
				} else if (op == TBBoolOr) {
					var nnOr = extractNullCheckVar(nextLeft, false);
					if (nnOr != null && rightNarrowed.indexOf(nnOr) < 0 && (closureWritten == null || !closureWritten.exists(nnOr))) {
						rightNarrowed = rightNarrowed.copy();
						rightNarrowed.push(nnOr);
					}
				}
				CoreAst.mkExpr(EBinary(op, nextLeft, narrowNullSafetyExpr(right, rightNarrowed, nullInits, forcedNotNull, closureWritten)), expr.ty, expr.span);
			case EArrayLit(elems):
				var nextElems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (e in elems) {
					nextElems.push(narrowNullSafetyExpr(e, narrowed, nullInits, forcedNotNull, closureWritten));
				}
				CoreAst.mkExpr(EArrayLit(nextElems), expr.ty, expr.span);
			case ETupleLit(elems):
				var nextElems = new Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (e in elems) {
					nextElems.push(narrowNullSafetyExpr(e, narrowed, nullInits, forcedNotNull, closureWritten));
				}
				CoreAst.mkExpr(ETupleLit(nextElems), expr.ty, expr.span);
			case ERecordLit(typeName, fields):
				var nextFields = new Array<{name:String, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
				for (f in fields) {
					nextFields.push({name: f.name, value: narrowNullSafetyExpr(f.value, narrowed, nullInits, forcedNotNull, closureWritten)});
				}
				CoreAst.mkExpr(ERecordLit(typeName, nextFields), expr.ty, expr.span);
			case ECond(cond, thenExpr, elseExpr):
				var nextCond = narrowNullSafetyExpr(cond, narrowed, nullInits, forcedNotNull, closureWritten);
				var thenNarrowed = narrowed.copy();
				var nnThen = extractNullCheckVar(nextCond, true);
				if (nnThen != null && thenNarrowed.indexOf(nnThen) < 0 && (closureWritten == null || !closureWritten.exists(nnThen))) {
					thenNarrowed.push(nnThen);
				}
				var elseNarrowed = narrowed.copy();
				var nnElse = extractNullCheckVar(nextCond, false);
				if (nnElse != null && elseNarrowed.indexOf(nnElse) < 0 && (closureWritten == null || !closureWritten.exists(nnElse))) {
					elseNarrowed.push(nnElse);
				}
				CoreAst.mkExpr(ECond(nextCond, narrowNullSafetyExpr(thenExpr, thenNarrowed, nullInits, forcedNotNull, closureWritten), narrowNullSafetyExpr(elseExpr, elseNarrowed, nullInits, forcedNotNull, closureWritten)), expr.ty, expr.span);
			case ECast(inner, targetType, castKind):
				CoreAst.mkExpr(ECast(narrowNullSafetyExpr(inner, narrowed, nullInits, forcedNotNull, closureWritten), targetType, castKind), expr.ty, expr.span);
			case ELambda(params, retType, body):
				var lamNarrowed = narrowed.copy();
				var lamNullInits = nullInits.copy();
				var lamForced = forcedNotNull == null ? null : forcedNotNull.copy();
				for (p in params) {
					var nIdx = lamNarrowed.indexOf(p.name);
					if (nIdx >= 0) lamNarrowed.splice(nIdx, 1);
					var niIdx = lamNullInits.indexOf(p.name);
					if (niIdx >= 0) lamNullInits.splice(niIdx, 1);
					if (lamForced != null) {
						var fIdx = lamForced.indexOf(p.name);
						if (fIdx >= 0) lamForced.splice(fIdx, 1);
					}
				}
				var nextBody = switch (body) {
					case TLBExpr(inner): TLBExpr(narrowNullSafetyExpr(inner, lamNarrowed, lamNullInits, lamForced, closureWritten));
					case TLBBlock(innerStmts): TLBBlock(narrowNullSafetyStmts(innerStmts, lamNarrowed, lamNullInits, lamForced, closureWritten));
				};
				CoreAst.mkExpr(ELambda(params, retType, nextBody), expr.ty, expr.span);
			case EBlockExpr(innerStmts, tail):
				CoreAst.mkExpr(EBlockExpr(narrowNullSafetyStmts(innerStmts, narrowed, nullInits, forcedNotNull, closureWritten), tail == null ? null : narrowNullSafetyExpr(tail, narrowed, nullInits, forcedNotNull, closureWritten)), expr.ty, expr.span);
			case EExt(ext):
				switch (ext) {
					case KESafeCall(recv, member):
						var nextRecv = narrowNullSafetyExpr(recv, narrowed, nullInits, forcedNotNull, closureWritten);
						switch (nextRecv.kind) {
							case EIdent(vname) if (narrowed.indexOf(vname) >= 0):
								CoreAst.mkExpr(EField(nextRecv, member), expr.ty, expr.span);
							case _:
								CoreAst.mkExpr(EExt(KESafeCall(nextRecv, member)), expr.ty, expr.span);
						}
					case KENotNull(inner):
						var nextInner = narrowNullSafetyExpr(inner, narrowed, nullInits, forcedNotNull, closureWritten);
						if (isGuaranteedNonNullExpr(nextInner, narrowed)) {
							nextInner;
						} else {
							CoreAst.mkExpr(EExt(KENotNull(nextInner)), expr.ty, expr.span);
						}
					case KEElvis(left, right):
						var nextLeft = narrowNullSafetyExpr(left, narrowed, nullInits, forcedNotNull, closureWritten);
						var nextRight = narrowNullSafetyExpr(right, narrowed, nullInits, forcedNotNull, closureWritten);
						if (isGuaranteedNonNullExpr(nextLeft, narrowed)) {
							nextLeft;
						} else {
							CoreAst.mkExpr(EExt(KEElvis(nextLeft, nextRight)), expr.ty, expr.span);
						}
					case KEIsCheck(inner, target, negated):
						CoreAst.mkExpr(EExt(KEIsCheck(narrowNullSafetyExpr(inner, narrowed, nullInits, forcedNotNull, closureWritten), target, negated)), expr.ty, expr.span);
					case KEWhenExpr(subject, branches, elseExpr):
						var nextSub = subject == null ? null : narrowNullSafetyExpr(subject, narrowed, nullInits, forcedNotNull, closureWritten);
						var subjName:Null<String> = nextSub == null ? null : switch (nextSub.kind) {
							case EIdent(sn): sn;
							case _: null;
						};
						var nextBranches = new Array<{cond:KotlinWhenCond, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
						for (b in branches) {
							var nextCond = switch (b.cond) {
								case KWCExpr(ce): KWCExpr(narrowNullSafetyExpr(ce, narrowed, nullInits, forcedNotNull, closureWritten));
								case KWCIs(_, _): b.cond;
								case KWCIn(rc, neg): KWCIn(narrowNullSafetyExpr(rc, narrowed, nullInits, forcedNotNull, closureWritten), neg);
							};
							var bVal = narrowNullSafetyExpr(b.value, narrowed, nullInits, forcedNotNull, closureWritten);
							if (subjName != null) {
								switch (b.cond) {
									case KWCIs(isTy, false):
										var isKey = namedTypeKey(isTy);
										if (isKey != null) bVal = stripSmartCastExpr(bVal, subjName, isKey);
									case _:
								}
							}
							nextBranches.push({cond: nextCond, value: bVal});
						}
						var nextElse = elseExpr == null ? null : narrowNullSafetyExpr(elseExpr, narrowed, nullInits, forcedNotNull, closureWritten);
						CoreAst.mkExpr(EExt(KEWhenExpr(nextSub, nextBranches, nextElse)), expr.ty, expr.span);
					case KELabeledCall(recv, name, args):
						var nextRecv = recv == null ? null : narrowNullSafetyExpr(recv, narrowed, nullInits, forcedNotNull, closureWritten);
						var nextArgs = new Array<{label:Null<String>, value:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>}>();
						for (a in args) {
							nextArgs.push({label: a.label, value: narrowNullSafetyExpr(a.value, narrowed, nullInits, forcedNotNull, closureWritten)});
						}
						CoreAst.mkExpr(EExt(KELabeledCall(nextRecv, name, nextArgs)), expr.ty, expr.span);
					case KEClassRef(_):
						expr;
					case KEArrayGet(recv, index):
						CoreAst.mkExpr(EExt(KEArrayGet(narrowNullSafetyExpr(recv, narrowed, nullInits, forcedNotNull, closureWritten), narrowNullSafetyExpr(index, narrowed, nullInits, forcedNotNull, closureWritten))), expr.ty, expr.span);
				}
		};
	}

	private static function unwrapNotNullExpr(
		e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (e.kind) {
			case EExt(KENotNull(inner)): unwrapNotNullExpr(inner);
			case _: e;
		};
	}

	private static function propagateCoalescedParams(
		body:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		params:Array<TParam<KotlinTyExt>>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		if (body.length < 2 || params.length == 0) return body;
		var paramSet = new haxe.ds.StringMap<Bool>();
		for (p in params) {
			if (!isKotlinNonNullTy(p.ty)) paramSet.set(p.name, true);
		}
		if (!paramSet.keys().hasNext()) return body;
		var resolved = new haxe.ds.StringMap<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (st in body) {
			switch (st) {
				case SLocal(lName, lTy, lMut, lInit, lSpan) if (lInit != null):
					var core = unwrapNotNullExpr(lInit);
					switch (core.kind) {
						case EExt(KEElvis(left, right)):
							var newRight = switch (right.kind) {
								case EIdent(rn) if (resolved.exists(rn)): resolved.get(rn);
								case _: right;
							};
							var changed = newRight != right;
							var newInit = changed
								? CoreAst.mkExpr(EExt(KEElvis(left, newRight)), isKotlinNonNullTy(newRight.ty) ? newRight.ty : core.ty, core.span)
								: lInit;
							out.push(SLocal(lName, lTy, lMut, newInit, lSpan));
							switch (left.kind) {
								case EIdent(ln) if (paramSet.exists(ln) && !resolved.exists(ln) && isKotlinNonNullTy(lTy)):
									resolved.set(ln, CoreAst.mkExpr(EIdent(lName), lTy, lSpan));
								case _:
							}
						case _:
							out.push(st);
					}
				case SAssign(lhs, null, rhs, aSpan):
					var core = unwrapNotNullExpr(rhs);
					switch (core.kind) {
						case EExt(KEElvis(left, right)):
							var newRight = switch (right.kind) {
								case EIdent(rn) if (resolved.exists(rn)): resolved.get(rn);
								case _: right;
							};
							var changed = newRight != right;
							var newRhs = changed
								? CoreAst.mkExpr(EExt(KEElvis(left, newRight)), isKotlinNonNullTy(newRight.ty) ? newRight.ty : core.ty, core.span)
								: rhs;
							out.push(SAssign(lhs, null, newRhs, aSpan));
							switch (left.kind) {
								case EIdent(ln) if (paramSet.exists(ln) && !resolved.exists(ln)):
									switch (lhs.kind) {
										case EField({kind: EIdent("this")}, _) if (isKotlinNonNullTy(lhs.ty)):
											resolved.set(ln, lhs);
										case _:
									}
								case _:
							}
						case _:
							out.push(st);
					}
				case _:
					out.push(st);
			}
		}
		return out;
	}

	private static function widenSafeReturnCall(
		params:Array<TParam<KotlinTyExt>>,
		retType:TType<KotlinTyExt>,
		body:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>>
	):{retType:TType<KotlinTyExt>, body:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>>} {
		if (body == null || body.length == 0 || params.length == 0) {
			return {retType: retType, body: body};
		}
		var nullableParams = new haxe.ds.StringMap<Bool>();
		for (p in params) {
			if (!isKotlinNonNullTy(p.ty)) nullableParams.set(p.name, true);
		}
		if (!nullableParams.keys().hasNext()) {
			return {retType: retType, body: body};
		}
		var isStringRet = switch (retType) {
			case TTyScalar(TSString) | TTyNullable(TTyScalar(TSString)): true;
			case _: false;
		};
		var nextRet = retType;
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (st in body) {
			switch (st) {
				case SReturn(val, rSpan) if (val != null):
					var rewritten = val;
					switch (val.kind) {
						case ECall(TCTMethod({kind: EExt(KENotNull(recv))}, mName), args):
							var isNullableParam = switch (recv.kind) {
								case EIdent(rn): nullableParams.exists(rn);
								case _: false;
							};
							if (isNullableParam && (!isKotlinNonNullTy(retType) || (isStringRet && mName == "toString"))) {
								if (isKotlinNonNullTy(nextRet)) {
									nextRet = CoreAst.nullableType(nextRet);
								}
								var nullLit = CoreAst.mkExpr(ELit(TLNull), nextRet, rSpan);
								var cond = CoreAst.mkExpr(EBinary(TBEq, recv, CoreAst.mkExpr(ELit(TLNull), recv.ty, recv.span)), CoreAst.boolType(), rSpan);
								var safeCall = CoreAst.mkExpr(ECall(TCTMethod(recv, mName), args), val.ty, val.span);
								rewritten = CoreAst.mkExpr(ECond(cond, nullLit, safeCall), nextRet, val.span);
							}
						case EBinary(TBAdd, {kind: ECall(TCTMethod({kind: EExt(KENotNull(recv))}, "toString"), [])}, rhs) if (isStringRet):
							var isNullableParam = switch (recv.kind) {
								case EIdent(rn): nullableParams.exists(rn);
								case _: false;
							};
							if (isNullableParam) {
								if (isKotlinNonNullTy(nextRet)) {
									nextRet = CoreAst.nullableType(nextRet);
								}
								var nullLit = CoreAst.mkExpr(ELit(TLNull), nextRet, rSpan);
								var cond = CoreAst.mkExpr(EBinary(TBEq, recv, CoreAst.mkExpr(ELit(TLNull), recv.ty, recv.span)), CoreAst.boolType(), rSpan);
								var lhsCall = CoreAst.mkExpr(ECall(TCTMethod(recv, "toString"), []), CoreAst.stringType(), val.span);
								var concat = CoreAst.mkExpr(EBinary(TBAdd, lhsCall, rhs), CoreAst.stringType(), val.span);
								rewritten = CoreAst.mkExpr(ECond(cond, nullLit, concat), nextRet, val.span);
							}
						case _:
					}
					out.push(SReturn(rewritten, rSpan));
				case _:
					out.push(st);
			}
		}
		return {retType: nextRet, body: out};
	}


	private static function removeDirectlyDereferencedFields(
		st:TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		widened:haxe.ds.StringMap<Bool>
	):Void {
		switch (st) {
			case SLocal(_, _, _, init, _) if (init != null):
				removeDereferencedFieldsInExpr(init, widened);
			case SAssign(lhs, _, rhs, _):
				removeDereferencedFieldsInExpr(lhs, widened);
				removeDereferencedFieldsInExpr(rhs, widened);
			case SExpr(e, _):
				removeDereferencedFieldsInExpr(e, widened);
			case SReturn(e, _) if (e != null):
				removeDereferencedFieldsInExpr(e, widened);
			case SIf(cond, thenB, elseB, _):
				removeDereferencedFieldsInExpr(cond, widened);
				for (x in thenB) removeDirectlyDereferencedFields(x, widened);
				if (elseB != null) for (x in elseB) removeDirectlyDereferencedFields(x, widened);
			case SWhile(cond, body, _):
				removeDereferencedFieldsInExpr(cond, widened);
				for (x in body) removeDirectlyDereferencedFields(x, widened);
			case SBlock(body, _):
				for (x in body) removeDirectlyDereferencedFields(x, widened);
			case SForIter(_, iter, body, _):
				removeDereferencedFieldsInExpr(iter, widened);
				for (x in body) removeDirectlyDereferencedFields(x, widened);
			case SForRange(_, start, end, _, body, _):
				removeDereferencedFieldsInExpr(start, widened);
				removeDereferencedFieldsInExpr(end, widened);
				for (x in body) removeDirectlyDereferencedFields(x, widened);
			case SSwitch(subj, arms, def, _):
				removeDereferencedFieldsInExpr(subj, widened);
				for (a in arms) for (x in a.body) removeDirectlyDereferencedFields(x, widened);
				if (def != null) for (x in def) removeDirectlyDereferencedFields(x, widened);
			case _:
		}
	}

	private static function removeDereferencedFieldsInExpr(
		e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		widened:haxe.ds.StringMap<Bool>
	):Void {
		if (e == null) return;
		switch (e.kind) {
			case ECall(TCTMethod(recv, _), args):
				switch (recv.kind) {
					case EField({kind: EIdent("this")}, fn): widened.remove(fn);
					case _: removeDereferencedFieldsInExpr(recv, widened);
				}
				for (a in args) removeDereferencedFieldsInExpr(a, widened);
			case ECall(TCTFreeFunc(_, _) | TCTNew(_, _), args):
				for (a in args) removeDereferencedFieldsInExpr(a, widened);
			case ECall(TCTStaticMethod(_, _), args):
				for (a in args) removeDereferencedFieldsInExpr(a, widened);
			case ECall(TCTClosure(callee), args):
				removeDereferencedFieldsInExpr(callee, widened);
				for (a in args) removeDereferencedFieldsInExpr(a, widened);
			case EField(recv, _):
				switch (recv.kind) {
					case EField({kind: EIdent("this")}, fn): widened.remove(fn);
					case _: removeDereferencedFieldsInExpr(recv, widened);
				}
			case EIndex(arr, idx):
				switch (arr.kind) {
					case EField({kind: EIdent("this")}, fn): widened.remove(fn);
					case _: removeDereferencedFieldsInExpr(arr, widened);
				}
				removeDereferencedFieldsInExpr(idx, widened);
			case EBinary(_, l, r):
				removeDereferencedFieldsInExpr(l, widened);
				removeDereferencedFieldsInExpr(r, widened);
			case EUnary(_, x):
				removeDereferencedFieldsInExpr(x, widened);
			case ECond(c, t, f):
				removeDereferencedFieldsInExpr(c, widened);
				removeDereferencedFieldsInExpr(t, widened);
				removeDereferencedFieldsInExpr(f, widened);
			case EBlockExpr(stmts, tail):
				for (x in stmts) removeDirectlyDereferencedFields(x, widened);
				if (tail != null) removeDereferencedFieldsInExpr(tail, widened);
			case _:
		}
	}

	private static function widenNullableCtorFields(
		ctor:Null<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):{
		ctor:Null<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	} {
		if (ctor == null || ctor.body == null || ctor.params.length == 0) {
			return {ctor: ctor, fields: fields, methods: methods};
		}
		var nullableParams = new haxe.ds.StringMap<Bool>();
		for (p in ctor.params) {
			var hasNonNullDefault = switch (p.defaultExpr) {
				case null | {kind: EConst(ICNull)}: false;
				case _: true;
			};
			if (!isKotlinNonNullTy(p.ty) && !hasNonNullDefault) nullableParams.set(p.name, true);
		}
		if (!nullableParams.keys().hasNext()) {
			return {ctor: ctor, fields: fields, methods: methods};
		}
		var widened = new haxe.ds.StringMap<Bool>();
		var nextCtorBody = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (st in ctor.body) {
			switch (st) {
				case SAssign(lhs, null, {kind: EExt(KENotNull(inner))}, aSpan):
					var fName:Null<String> = switch (lhs.kind) {
						case EField({kind: EIdent("this")}, n): n;
						case _: null;
					};
					var pName:Null<String> = switch (inner.kind) {
						case EIdent(n): n;
						case _: null;
					};
					if (fName != null && pName != null && nullableParams.exists(pName)) {
						widened.set(fName, true);
						var widenedLhs = isKotlinNonNullTy(lhs.ty)
							? CoreAst.mkExpr(lhs.kind, CoreAst.nullableType(lhs.ty), lhs.span)
							: lhs;
						nextCtorBody.push(SAssign(widenedLhs, null, inner, aSpan));
					} else {
						nextCtorBody.push(st);
					}
				case _:
					nextCtorBody.push(st);
			}
		}
		if (!widened.keys().hasNext()) {
			return {ctor: ctor, fields: fields, methods: methods};
		}
		// Do not widen fields that methods dereference directly without a null check
		// (outside the single-expression SReturn(this.f.m(...)) wrapper handled below).
		for (m in methods) {
			if (m.body != null) {
				for (st in m.body) {
					var skipRootArgs:Null<Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>> = switch (st) {
						case SReturn(val, _) if (val != null):
							switch (val.kind) {
								case ECall(TCTMethod(recv, _), args):
									switch (recv.kind) {
										case EField({kind: EIdent("this")}, fn) if (widened.exists(fn)): args;
										case _: null;
									}
								case _: null;
							}
						case _: null;
					};
					if (skipRootArgs != null) {
						for (arg in skipRootArgs) {
							removeDereferencedFieldsInExpr(arg, widened);
						}
					} else {
						removeDirectlyDereferencedFields(st, widened);
					}
				}
			}
		}
		if (!widened.keys().hasNext()) {
			return {ctor: ctor, fields: fields, methods: methods};
		}
		// Filter ctor body rewrites to only fields that remained widened.
		var finalCtorBody = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (i in 0...ctor.body.length) {
			var orig = ctor.body[i];
			var rewritten = nextCtorBody[i];
			var keepRewrite = switch (orig) {
				case SAssign(lhs, null, {kind: EExt(KENotNull(_))}, _):
					switch (lhs.kind) {
						case EField({kind: EIdent("this")}, fn): widened.exists(fn);
						case _: true;
					}
				case _: true;
			};
			finalCtorBody.push(keepRewrite ? rewritten : orig);
		}
		nextCtorBody = finalCtorBody;
		var nextFields = new Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (f in fields) {
			if (widened.exists(f.name) && isKotlinNonNullTy(f.ty)) {
				nextFields.push({
					name: f.name,
					ty: CoreAst.nullableType(f.ty),
					visibility: f.visibility,
					mutability: f.mutability,
					isStatic: f.isStatic,
					init: f.init,
					span: f.span
				});
			} else {
				nextFields.push(f);
			}
		}
		var nextMethods = new Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (m in methods) {
			var nextRet = m.retType;
			var nextBody = m.body;
			if (nextBody != null) {
				var outB = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
				for (st in nextBody) {
					switch (st) {
						case SReturn(val, rSpan) if (val != null):
							switch (val.kind) {
								case ECall(TCTMethod(recv, mName), args):
									var isWidenedRecv = switch (recv.kind) {
										case EField({kind: EIdent("this")}, fn): widened.exists(fn);
										case _: false;
									};
									if (isWidenedRecv) {
										if (isKotlinNonNullTy(nextRet)) {
											nextRet = CoreAst.nullableType(nextRet);
										}
										var nullLit = CoreAst.mkExpr(ELit(TLNull), nextRet, rSpan);
										var cond = CoreAst.mkExpr(EBinary(TBEq, recv, CoreAst.mkExpr(ELit(TLNull), recv.ty, recv.span)), CoreAst.boolType(), rSpan);
										var call = CoreAst.mkExpr(ECall(TCTMethod(recv, mName), args), val.ty, val.span);
										outB.push(SReturn(CoreAst.mkExpr(ECond(cond, nullLit, call), nextRet, val.span), rSpan));
									} else {
										outB.push(st);
									}
								case _:
									outB.push(st);
							}
						case _:
							outB.push(st);
					}
				}
				nextBody = outB;
			}
			nextMethods.push({
				name: m.name,
				visibility: m.visibility,
				typeParams: m.typeParams,
				params: m.params,
				retType: nextRet,
				body: nextBody,
				isStatic: m.isStatic,
				isAsync: m.isAsync,
				isOverride: m.isOverride,
				span: m.span
			});
		}
		var nextCtor:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> = {
			name: ctor.name,
			visibility: ctor.visibility,
			typeParams: ctor.typeParams,
			params: ctor.params,
			retType: ctor.retType,
			body: nextCtorBody,
			isStatic: ctor.isStatic,
			isAsync: ctor.isAsync,
			isOverride: ctor.isOverride,
			span: ctor.span
		};
		return {ctor: nextCtor, fields: nextFields, methods: nextMethods};
	}

	private static function exprHasNullBranch(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>
	):Bool {
		return switch (expr.kind) {
			case ELit(TLNull): true;
			case ECond(_, thenExpr, elseExpr):
				exprHasNullBranch(thenExpr) || exprHasNullBranch(elseExpr);
			case EBlockExpr(_, tail):
				tail != null && exprHasNullBranch(tail);
			case _: false;
		};
	}

	private static function shadowReassignedParams(
		params:Array<TParam<KotlinTyExt>>,
		body:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		if (params.length == 0 || body.length == 0) {
			return body;
		}
		var paramMap = new haxe.ds.StringMap<TParam<KotlinTyExt>>();
		for (p in params) {
			if (!p.isInout) {
				paramMap.set(p.name, p);
			}
		}
		var reassigned = new haxe.ds.StringMap<Bool>();
		collectReassignedParamNamesStmts(body, paramMap, new haxe.ds.StringMap<Bool>(), reassigned);
		var renames = new haxe.ds.StringMap<String>();
		var prefixStmts = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (p in params) {
			if (reassigned.exists(p.name)) {
				var shadowName = p.name + "_mut";
				while (paramMap.exists(shadowName) || stmtsMentionName(body, shadowName)) {
					shadowName = shadowName + "_";
				}
				renames.set(p.name, shadowName);
				prefixStmts.push(SLocal(
					shadowName,
					p.ty,
					TMVar,
					CoreAst.mkExpr(EIdent(p.name), p.ty, p.span),
					p.span
				));
			}
		}
		if (prefixStmts.length == 0) {
			return body;
		}
		var renamedBody = renameParamIdentsStmts(body, renames);
		for (st in renamedBody) {
			prefixStmts.push(st);
		}
		return prefixStmts;
	}

	private static function collectReassignedParamNamesStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		paramMap:haxe.ds.StringMap<TParam<KotlinTyExt>>,
		shadowed:haxe.ds.StringMap<Bool>,
		out:haxe.ds.StringMap<Bool>
	):Void {
		var localShadow = new haxe.ds.StringMap<Bool>();
		for (k in shadowed.keys()) {
			localShadow.set(k, true);
		}
		for (s in stmts) {
			switch (s) {
				case SLocal(name, _, _, init, _):
					if (init != null) {
						collectReassignedParamNamesExpr(init, paramMap, localShadow, out);
					}
					localShadow.set(name, true);
				case SAssign(target, _, value, _):
					switch (target.kind) {
						case EIdent(n) if (paramMap.exists(n) && !localShadow.exists(n)):
							out.set(n, true);
						case EExt(KENotNull({kind: EIdent(n)})) if (paramMap.exists(n) && !localShadow.exists(n)):
							out.set(n, true);
						case _:
							collectReassignedParamNamesExpr(target, paramMap, localShadow, out);
					}
					collectReassignedParamNamesExpr(value, paramMap, localShadow, out);
				case SIf(cond, thenB, elseB, _):
					collectReassignedParamNamesExpr(cond, paramMap, localShadow, out);
					collectReassignedParamNamesStmts(thenB, paramMap, localShadow, out);
					if (elseB != null) {
						collectReassignedParamNamesStmts(elseB, paramMap, localShadow, out);
					}
				case SWhile(cond, body, _):
					collectReassignedParamNamesExpr(cond, paramMap, localShadow, out);
					collectReassignedParamNamesStmts(body, paramMap, localShadow, out);
				case SDoWhile(body, cond, _):
					collectReassignedParamNamesStmts(body, paramMap, localShadow, out);
					collectReassignedParamNamesExpr(cond, paramMap, localShadow, out);
				case SForIter(item, iter, body, _):
					collectReassignedParamNamesExpr(iter, paramMap, localShadow, out);
					var innerShadow = copyStringMap(localShadow);
					innerShadow.set(item, true);
					collectReassignedParamNamesStmts(body, paramMap, innerShadow, out);
				case SForRange(item, start, end, _, body, _):
					collectReassignedParamNamesExpr(start, paramMap, localShadow, out);
					collectReassignedParamNamesExpr(end, paramMap, localShadow, out);
					var innerShadow = copyStringMap(localShadow);
					innerShadow.set(item, true);
					collectReassignedParamNamesStmts(body, paramMap, innerShadow, out);
				case SBlock(inner, _):
					collectReassignedParamNamesStmts(inner, paramMap, localShadow, out);
				case SSwitch(subject, arms, defaultArm, _):
					collectReassignedParamNamesExpr(subject, paramMap, localShadow, out);
					for (arm in arms) {
						if (arm.guard != null) {
							collectReassignedParamNamesExpr(arm.guard, paramMap, localShadow, out);
						}
						collectReassignedParamNamesStmts(arm.body, paramMap, localShadow, out);
					}
					if (defaultArm != null) {
						collectReassignedParamNamesStmts(defaultArm, paramMap, localShadow, out);
					}
				case STryCatch(tryBody, catchVar, _, catchBody, finallyBody, _):
					collectReassignedParamNamesStmts(tryBody, paramMap, localShadow, out);
					var innerShadow = copyStringMap(localShadow);
					if (catchVar != null) {
						innerShadow.set(catchVar, true);
					}
					collectReassignedParamNamesStmts(catchBody, paramMap, innerShadow, out);
					if (finallyBody != null) {
						collectReassignedParamNamesStmts(finallyBody, paramMap, localShadow, out);
					}
				case SReturn(val, _):
					if (val != null) {
						collectReassignedParamNamesExpr(val, paramMap, localShadow, out);
					}
				case SThrow(val, _):
					collectReassignedParamNamesExpr(val, paramMap, localShadow, out);
				case SExpr(e, _):
					collectReassignedParamNamesExpr(e, paramMap, localShadow, out);
				case SExt(ext):
					switch (ext) {
						case KSSmartCastGuard(_, _, body):
							collectReassignedParamNamesStmts(body, paramMap, localShadow, out);
						case KSDeclStorage(name, _, init, _, _, _):
							if (init != null) {
								collectReassignedParamNamesExpr(init, paramMap, localShadow, out);
							}
							localShadow.set(name, true);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		}
	}

	private static function collectReassignedParamNamesExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		paramMap:haxe.ds.StringMap<TParam<KotlinTyExt>>,
		shadowed:haxe.ds.StringMap<Bool>,
		out:haxe.ds.StringMap<Bool>
	):Void {
		switch (expr.kind) {
			case ELambda(params, _, body):
				var innerShadow = copyStringMap(shadowed);
				for (p in params) {
					innerShadow.set(p.name, true);
				}
				switch (body) {
					case TLBExpr(e):
						collectReassignedParamNamesExpr(e, paramMap, innerShadow, out);
					case TLBBlock(stmts):
						collectReassignedParamNamesStmts(stmts, paramMap, innerShadow, out);
				}
			case EBlockExpr(stmts, tail):
				collectReassignedParamNamesStmts(stmts, paramMap, shadowed, out);
				if (tail != null) {
					collectReassignedParamNamesExpr(tail, paramMap, shadowed, out);
				}
			case EField(recv, _):
				collectReassignedParamNamesExpr(recv, paramMap, shadowed, out);
			case EIndex(recv, idx):
				collectReassignedParamNamesExpr(recv, paramMap, shadowed, out);
				collectReassignedParamNamesExpr(idx, paramMap, shadowed, out);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _):
						collectReassignedParamNamesExpr(recv, paramMap, shadowed, out);
					case TCTClosure(callee):
						collectReassignedParamNamesExpr(callee, paramMap, shadowed, out);
					case _:
				}
				for (a in args) {
					collectReassignedParamNamesExpr(a, paramMap, shadowed, out);
				}
			case EUnary(_, op):
				collectReassignedParamNamesExpr(op, paramMap, shadowed, out);
			case EBinary(_, l, r):
				collectReassignedParamNamesExpr(l, paramMap, shadowed, out);
				collectReassignedParamNamesExpr(r, paramMap, shadowed, out);
			case ECond(c, t, e):
				collectReassignedParamNamesExpr(c, paramMap, shadowed, out);
				collectReassignedParamNamesExpr(t, paramMap, shadowed, out);
				collectReassignedParamNamesExpr(e, paramMap, shadowed, out);
			case ECast(inner, _, _):
				collectReassignedParamNamesExpr(inner, paramMap, shadowed, out);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) {
					collectReassignedParamNamesExpr(el, paramMap, shadowed, out);
				}
			case ERecordLit(_, fields):
				for (f in fields) {
					collectReassignedParamNamesExpr(f.value, paramMap, shadowed, out);
				}
			case EExt(ext):
				switch (ext) {
					case KENotNull(inner) | KESafeCall(inner, _) | KEIsCheck(inner, _, _):
						collectReassignedParamNamesExpr(inner, paramMap, shadowed, out);
					case KEElvis(l, r) | KEArrayGet(l, r):
						collectReassignedParamNamesExpr(l, paramMap, shadowed, out);
						collectReassignedParamNamesExpr(r, paramMap, shadowed, out);
					case KELabeledCall(recv, _, args):
						if (recv != null) {
							collectReassignedParamNamesExpr(recv, paramMap, shadowed, out);
						}
						for (a in args) {
							collectReassignedParamNamesExpr(a.value, paramMap, shadowed, out);
						}
					case KEWhenExpr(subject, branches, elseExpr):
						if (subject != null) {
							collectReassignedParamNamesExpr(subject, paramMap, shadowed, out);
						}
						for (b in branches) {
							switch (b.cond) {
								case KWCExpr(cExpr):
									collectReassignedParamNamesExpr(cExpr, paramMap, shadowed, out);
								case KWCIn(cExpr, _):
									collectReassignedParamNamesExpr(cExpr, paramMap, shadowed, out);
								case _:
							}
							collectReassignedParamNamesExpr(b.value, paramMap, shadowed, out);
						}
						if (elseExpr != null) {
							collectReassignedParamNamesExpr(elseExpr, paramMap, shadowed, out);
						}
					case KEClassRef(_):
				}
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
		}
	}

	private static function copyStringMap(m:haxe.ds.StringMap<Bool>):haxe.ds.StringMap<Bool> {
		var out = new haxe.ds.StringMap<Bool>();
		for (k in m.keys()) {
			out.set(k, true);
		}
		return out;
	}

	private static function renameParamIdentsStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		renames:haxe.ds.StringMap<String>
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var active = new haxe.ds.StringMap<String>();
		for (k in renames.keys()) {
			active.set(k, renames.get(k));
		}
		var out = new Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>();
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, mut, init, span):
					var nextInit = init == null ? null : renameParamIdentsExpr(init, active);
					active.remove(name);
					out.push(SLocal(name, ty, mut, nextInit, span));
				case SAssign(target, op, value, span):
					out.push(SAssign(renameParamIdentsExpr(target, active), op, renameParamIdentsExpr(value, active), span));
				case SIf(cond, thenB, elseB, span):
					out.push(SIf(
						renameParamIdentsExpr(cond, active),
						renameParamIdentsStmts(thenB, active),
						elseB == null ? null : renameParamIdentsStmts(elseB, active),
						span
					));
				case SWhile(cond, body, span):
					out.push(SWhile(renameParamIdentsExpr(cond, active), renameParamIdentsStmts(body, active), span));
				case SDoWhile(body, cond, span):
					out.push(SDoWhile(renameParamIdentsStmts(body, active), renameParamIdentsExpr(cond, active), span));
				case SForIter(item, iter, body, span):
					var nextIter = renameParamIdentsExpr(iter, active);
					var inner = copyRenameMap(active);
					inner.remove(item);
					out.push(SForIter(item, nextIter, renameParamIdentsStmts(body, inner), span));
				case SForRange(item, start, end, inc, body, span):
					var nextStart = renameParamIdentsExpr(start, active);
					var nextEnd = renameParamIdentsExpr(end, active);
					var inner = copyRenameMap(active);
					inner.remove(item);
					out.push(SForRange(item, nextStart, nextEnd, inc, renameParamIdentsStmts(body, inner), span));
				case SBlock(inner, span):
					out.push(SBlock(renameParamIdentsStmts(inner, active), span));
				case SSwitch(subject, arms, defaultArm, span):
					var nextSubj = renameParamIdentsExpr(subject, active);
					var nextArms:Array<TSwitchArm<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
					for (arm in arms) {
						var armActive = copyRenameMap(active);
						removePatternBindings(arm.pattern, armActive);
						nextArms.push({
							pattern: arm.pattern,
							guard: arm.guard == null ? null : renameParamIdentsExpr(arm.guard, armActive),
							body: renameParamIdentsStmts(arm.body, armActive)
						});
					}
					var nextDef = defaultArm == null ? null : renameParamIdentsStmts(defaultArm, active);
					out.push(SSwitch(nextSubj, nextArms, nextDef, span));
				case STryCatch(tryBody, catchVar, catchType, catchBody, finallyBody, span):
					var inner = copyRenameMap(active);
					if (catchVar != null) {
						inner.remove(catchVar);
					}
					out.push(STryCatch(
						renameParamIdentsStmts(tryBody, active),
						catchVar,
						catchType,
						renameParamIdentsStmts(catchBody, inner),
						finallyBody == null ? null : renameParamIdentsStmts(finallyBody, active),
						span
					));
				case SReturn(val, span):
					out.push(SReturn(val == null ? null : renameParamIdentsExpr(val, active), span));
				case SThrow(val, span):
					out.push(SThrow(renameParamIdentsExpr(val, active), span));
				case SExpr(e, span):
					out.push(SExpr(renameParamIdentsExpr(e, active), span));
				case SExt(ext):
					var nextExt = switch (ext) {
						case KSSmartCastGuard(ln, tgt, body):
							KSSmartCastGuard(ln, tgt, renameParamIdentsStmts(body, active));
						case KSDeclStorage(name, ty, init, nullInit, extractDecl, nullExtract):
							var nextInit = init == null ? null : renameParamIdentsExpr(init, active);
							active.remove(name);
							KSDeclStorage(name, ty, nextInit, nullInit, extractDecl, nullExtract);
					};
					out.push(SExt(nextExt));
				case SBreak(_) | SContinue(_) | SComment(_):
					out.push(s);
			}
		}
		return out;
	}

	private static function copyRenameMap(m:haxe.ds.StringMap<String>):haxe.ds.StringMap<String> {
		var out = new haxe.ds.StringMap<String>();
		for (k in m.keys()) {
			out.set(k, m.get(k));
		}
		return out;
	}

	private static function removePatternBindings(p:TPattern<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, renames:haxe.ds.StringMap<String>):Void {
		switch (p) {
			case PWildcard | PLit(_):
			case PBind(name, _):
				renames.remove(name);
			case PEnum(_, _, args):
				for (a in args) removePatternBindings(a, renames);
			case PRecord(fields):
				for (f in fields) removePatternBindings(f.pattern, renames);
			case POr(pats):
				for (sub in pats) removePatternBindings(sub, renames);
		}
	}

	private static function renameParamIdentsExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		renames:haxe.ds.StringMap<String>
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.kind) {
			case EIdent(name):
				var replacement = renames.get(name);
				replacement != null ? CoreAst.mkExpr(EIdent(replacement), expr.ty, expr.span) : expr;
			case ELambda(params, retTy, body):
				var inner = copyRenameMap(renames);
				for (p in params) {
					inner.remove(p.name);
				}
				var nextBody = switch (body) {
					case TLBExpr(e): TLBExpr(renameParamIdentsExpr(e, inner));
					case TLBBlock(stmts): TLBBlock(renameParamIdentsStmts(stmts, inner));
				};
				CoreAst.mkExpr(ELambda(params, retTy, nextBody), expr.ty, expr.span);
			case EBlockExpr(stmts, tail):
				var tailRenames = copyRenameMap(renames);
				for (st in stmts) {
					switch (st) {
						case SLocal(name, _, _, _, _):
							tailRenames.remove(name);
						case SExt(KSDeclStorage(name, _, _, _, _, _)):
							tailRenames.remove(name);
						case _:
					}
				}
				CoreAst.mkExpr(
					EBlockExpr(
						renameParamIdentsStmts(stmts, renames),
						tail == null ? null : renameParamIdentsExpr(tail, tailRenames)
					),
					expr.ty,
					expr.span
				);
			case EField(recv, name):
				CoreAst.mkExpr(EField(renameParamIdentsExpr(recv, renames), name), expr.ty, expr.span);
			case EIndex(recv, idx):
				CoreAst.mkExpr(EIndex(renameParamIdentsExpr(recv, renames), renameParamIdentsExpr(idx, renames)), expr.ty, expr.span);
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTMethod(recv, name): TCTMethod(renameParamIdentsExpr(recv, renames), name);
					case TCTClosure(callee): TCTClosure(renameParamIdentsExpr(callee, renames));
					case _: target;
				};
				CoreAst.mkExpr(ECall(nextTarget, [for (a in args) renameParamIdentsExpr(a, renames)]), expr.ty, expr.span);
			case EUnary(op, operand):
				CoreAst.mkExpr(EUnary(op, renameParamIdentsExpr(operand, renames)), expr.ty, expr.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, renameParamIdentsExpr(l, renames), renameParamIdentsExpr(r, renames)), expr.ty, expr.span);
			case ECond(c, t, e):
				CoreAst.mkExpr(
					ECond(
						renameParamIdentsExpr(c, renames),
						renameParamIdentsExpr(t, renames),
						renameParamIdentsExpr(e, renames)
					),
					expr.ty,
					expr.span
				);
			case ECast(inner, targetTy, kind):
				CoreAst.mkExpr(ECast(renameParamIdentsExpr(inner, renames), targetTy, kind), expr.ty, expr.span);
			case EArrayLit(elems):
				CoreAst.mkExpr(EArrayLit([for (el in elems) renameParamIdentsExpr(el, renames)]), expr.ty, expr.span);
			case ETupleLit(elems):
				CoreAst.mkExpr(ETupleLit([for (el in elems) renameParamIdentsExpr(el, renames)]), expr.ty, expr.span);
			case ERecordLit(tn, fields):
				CoreAst.mkExpr(ERecordLit(tn, [for (f in fields) {name: f.name, value: renameParamIdentsExpr(f.value, renames)}]), expr.ty, expr.span);
			case EExt(ext):
				var nextExt = switch (ext) {
					case KENotNull(inner): KENotNull(renameParamIdentsExpr(inner, renames));
					case KESafeCall(recv, member): KESafeCall(renameParamIdentsExpr(recv, renames), member);
					case KEIsCheck(inner, target, neg): KEIsCheck(renameParamIdentsExpr(inner, renames), target, neg);
					case KEElvis(l, r): KEElvis(renameParamIdentsExpr(l, renames), renameParamIdentsExpr(r, renames));
					case KEArrayGet(l, r): KEArrayGet(renameParamIdentsExpr(l, renames), renameParamIdentsExpr(r, renames));
					case KELabeledCall(recv, name, args):
						KELabeledCall(
							recv == null ? null : renameParamIdentsExpr(recv, renames),
							name,
							[for (a in args) {label: a.label, value: renameParamIdentsExpr(a.value, renames)}]
						);
					case KEWhenExpr(subject, branches, elseExpr):
						KEWhenExpr(
							subject == null ? null : renameParamIdentsExpr(subject, renames),
							[for (b in branches) {
								var nextCond = switch (b.cond) {
									case KWCExpr(cExpr):
										KWCExpr(renameParamIdentsExpr(cExpr, renames));
									case KWCIn(cExpr, neg):
										KWCIn(renameParamIdentsExpr(cExpr, renames), neg);
									case _:
										b.cond;
								};
								{cond: nextCond, value: renameParamIdentsExpr(b.value, renames)};
							}],
							elseExpr == null ? null : renameParamIdentsExpr(elseExpr, renames)
						);
					case KEClassRef(_): ext;
				};
				CoreAst.mkExpr(EExt(nextExt), expr.ty, expr.span);
			case ELit(_) | EQualifiedIdent(_, _):
				expr;
		};
	}
}

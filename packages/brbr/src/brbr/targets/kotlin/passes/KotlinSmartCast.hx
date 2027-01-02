package brbr.targets.kotlin.passes;

import brbr.tast.CoreAst;
import brbr.targets.kotlin.ast.KotlinExt.KotlinDeclExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinExprExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinStmtExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinTyExt;
import brbr.targets.kotlin.ast.KotlinExt.KotlinWhenCond;

typedef SmartCastEnv = {
	isFinalField:String->String->Bool,
	isSameUnit:String->Bool,
	dropClause:Null<String>
}

/**
 * Kotlin flow-sensitive TField smart-cast pass.
 *
 * Strips redundant `KENotNull(EField(EIdent(root), field))` inside guarded
 * branches when Kotlin itself proves the field read non-null:
 *   - `val` clause: field is declared `val` (final, no var/getter-only)
 *   - `closurewrite` clause: receiver root is not mutated in a capturing closure
 *   - `rebind` clause: receiver root is not rebound between guard and use
 *   - `sameunit` clause: declaring class resides in the same compilation unit
 *   - `open` / `getter`: vacuous in this backend (no `open` emitted; getter-only
 *     properties are Haxe `var` so `val` rejects them first)
 *
 * Each clause can be ablated with `-D kotlin_smartcast_drop=<clause>`.
 */
class KotlinSmartCast {
	public static function runFile(
		file:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		env:SmartCastEnv
	):TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextDecls:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		for (decl in file.decls) {
			nextDecls.push(processDecl(decl, env));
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

	static function processDecl(
		decl:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		env:SmartCastEnv
	):TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (decl) {
			case DClass(s):
				DClass(processStruct(s, env));
			case DInterface(i):
				var nextMethods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				for (m in i.methods) {
					nextMethods.push(processFunc(m, env));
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
			case DFunc(fn):
				DFunc(processFunc(fn, env));
			case DExt(ext):
				DExt(switch (ext) {
					case KDDataClass(s):
						KDDataClass(processStruct(s, env));
					case KDValueClass(name, typeParams, fieldName, underlying, companionMethods):
						KDValueClass(name, typeParams, fieldName, underlying, [for (m in companionMethods) processFunc(m, env)]);
					case KDSealedInterface(n, tp, members):
						KDSealedInterface(n, tp, [for (m in members) processDecl(m, env)]);
					case KDSealedClass(n, tp, members):
						KDSealedClass(n, tp, [for (m in members) processDecl(m, env)]);
					case KDCompanionObject(fields, methods):
						KDCompanionObject(fields, [for (m in methods) processFunc(m, env)]);
					case KDObjectDecl(name, fields, methods):
						KDObjectDecl(name, fields, [for (m in methods) processFunc(m, env)]);
					case KDAnnotation(name, args, inner):
						KDAnnotation(name, args, processDecl(inner, env));
					case KDInternalAccessGrant(sym, inner):
						KDInternalAccessGrant(sym, processDecl(inner, env));
					case KDPackageHeader(_):
						ext;
				});
			case DEnum(_) | DTypeAlias(_, _, _, _, _) | DConst(_) | DTestSuite(_, _, _, _, _):
				decl;
		};
	}

	static function processStruct(
		s:TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		env:SmartCastEnv
	):TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nextMethods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		for (m in s.methods) {
			nextMethods.push(processFunc(m, env));
		}
		var nextStaticMethods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		for (m in s.staticMethods) {
			nextStaticMethods.push(processFunc(m, env));
		}
		var nextCtor = s.ctor == null ? null : processFunc(s.ctor, env);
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
			ctor: nextCtor,
			fields: s.fields,
			methods: nextMethods,
			statics: s.statics,
			staticMethods: nextStaticMethods,
			span: s.span
		};
	}

	static function processFunc(
		fn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		env:SmartCastEnv
	):TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		if (fn.body == null) {
			return fn;
		}
		var nextBody = processFuncBody(fn.params, fn.body, env);
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: nextBody,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function processFuncBody(
		params:Array<TParam<KotlinTyExt>>,
		body:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		env:SmartCastEnv
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var localTypes = new Map<String, String>();
		for (p in params) {
			var tn = classNameOfType(p.ty);
			if (tn != null) {
				localTypes.set(p.name, tn);
			}
		}
		var closureWritten = new Map<String, Bool>();
		collectClosureWritesStmts(body, closureWritten);
		var guarded = new Map<String, Bool>();
		return rewriteStmts(body, guarded, localTypes, closureWritten, env);
	}

	static function classNameOfType(ty:Null<TType<KotlinTyExt>>):Null<String> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TTyNamed(fullName, localName, _): fullName.length > 0 ? fullName : localName;
			case TTyNullable(inner): classNameOfType(inner);
			case TTyExt(KTNonNull(inner)): classNameOfType(inner);
			case _: null;
		};
	}

	static function copyMap<T>(src:Map<String, T>):Map<String, T> {
		var dst = new Map<String, T>();
		for (k in src.keys()) {
			dst.set(k, src.get(k));
		}
		return dst;
	}

	static function fieldPathOfExpr(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(name): name;
			case EExt(KENotNull(inner)): fieldPathOfExpr(inner);
			case EField(recv, field):
				var base = fieldPathOfExpr(recv);
				base != null ? base + "." + field : null;
			case _: null;
		};
	}

	static function invalidateRoot(guarded:Map<String, Bool>, root:String):Void {
		var prefix = root + ".";
		var localKey = "#local:" + root;
		var toRemove:Array<String> = [];
		for (k in guarded.keys()) {
			if (k == root || StringTools.startsWith(k, prefix) || k == localKey) {
				toRemove.push(k);
			}
		}
		for (k in toRemove) {
			guarded.remove(k);
		}
	}

	static function collectClosureWritesStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		out:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _):
					if (init != null) collectClosureWritesExpr(init, out, false);
				case SAssign(target, _, value, _):
					collectClosureWritesExpr(target, out, false);
					collectClosureWritesExpr(value, out, false);
				case SExpr(expr, _):
					collectClosureWritesExpr(expr, out, false);
				case SIf(cond, thenB, elseB, _):
					collectClosureWritesExpr(cond, out, false);
					collectClosureWritesStmts(thenB, out);
					if (elseB != null) collectClosureWritesStmts(elseB, out);
				case SWhile(cond, body, _):
					collectClosureWritesExpr(cond, out, false);
					collectClosureWritesStmts(body, out);
				case SDoWhile(body, cond, _):
					collectClosureWritesStmts(body, out);
					collectClosureWritesExpr(cond, out, false);
				case SForIter(_, iter, body, _):
					collectClosureWritesExpr(iter, out, false);
					collectClosureWritesStmts(body, out);
				case SForRange(_, start, end, _, body, _):
					collectClosureWritesExpr(start, out, false);
					collectClosureWritesExpr(end, out, false);
					collectClosureWritesStmts(body, out);
				case SSwitch(subj, arms, defArm, _):
					collectClosureWritesExpr(subj, out, false);
					for (a in arms) {
						if (a.guard != null) collectClosureWritesExpr(a.guard, out, false);
						collectClosureWritesStmts(a.body, out);
					}
					if (defArm != null) collectClosureWritesStmts(defArm, out);
				case STryCatch(tryB, _, _, catchB, finB, _):
					collectClosureWritesStmts(tryB, out);
					collectClosureWritesStmts(catchB, out);
					if (finB != null) collectClosureWritesStmts(finB, out);
				case SReturn(val, _):
					if (val != null) collectClosureWritesExpr(val, out, false);
				case SThrow(val, _):
					collectClosureWritesExpr(val, out, false);
				case SBlock(inner, _):
					collectClosureWritesStmts(inner, out);
				case SExt(ext):
					switch (ext) {
						case KSSmartCastGuard(_, _, body):
							collectClosureWritesStmts(body, out);
						case KSDeclStorage(_, _, init, _, _, _):
							if (init != null) collectClosureWritesExpr(init, out, false);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		}
	}

	static function collectWritesInsideClosureStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		out:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SAssign(target, _, value, _):
					switch (target.kind) {
						case EIdent(name): out.set(name, true);
						case _:
					}
					collectClosureWritesExpr(value, out, true);
				case SLocal(_, _, _, init, _):
					if (init != null) collectClosureWritesExpr(init, out, true);
				case SExpr(expr, _):
					collectClosureWritesExpr(expr, out, true);
				case SIf(cond, thenB, elseB, _):
					collectClosureWritesExpr(cond, out, true);
					collectWritesInsideClosureStmts(thenB, out);
					if (elseB != null) collectWritesInsideClosureStmts(elseB, out);
				case SWhile(cond, body, _):
					collectClosureWritesExpr(cond, out, true);
					collectWritesInsideClosureStmts(body, out);
				case SDoWhile(body, cond, _):
					collectWritesInsideClosureStmts(body, out);
					collectClosureWritesExpr(cond, out, true);
				case SForIter(_, iter, body, _):
					collectClosureWritesExpr(iter, out, true);
					collectWritesInsideClosureStmts(body, out);
				case SForRange(_, start, end, _, body, _):
					collectClosureWritesExpr(start, out, true);
					collectClosureWritesExpr(end, out, true);
					collectWritesInsideClosureStmts(body, out);
				case SSwitch(subj, arms, defArm, _):
					collectClosureWritesExpr(subj, out, true);
					for (a in arms) {
						if (a.guard != null) collectClosureWritesExpr(a.guard, out, true);
						collectWritesInsideClosureStmts(a.body, out);
					}
					if (defArm != null) collectWritesInsideClosureStmts(defArm, out);
				case STryCatch(tryB, _, _, catchB, finB, _):
					collectWritesInsideClosureStmts(tryB, out);
					collectWritesInsideClosureStmts(catchB, out);
					if (finB != null) collectWritesInsideClosureStmts(finB, out);
				case SReturn(val, _):
					if (val != null) collectClosureWritesExpr(val, out, true);
				case SThrow(val, _):
					collectClosureWritesExpr(val, out, true);
				case SBlock(inner, _):
					collectWritesInsideClosureStmts(inner, out);
				case SExt(ext):
					switch (ext) {
						case KSSmartCastGuard(_, _, body):
							collectWritesInsideClosureStmts(body, out);
						case KSDeclStorage(_, _, init, _, _, _):
							if (init != null) collectClosureWritesExpr(init, out, true);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		}
	}

	static function collectClosureWritesExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		out:Map<String, Bool>,
		inClosure:Bool
	):Void {
		switch (expr.kind) {
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e):
						collectClosureWritesExpr(e, out, true);
					case TLBBlock(stmts):
						collectWritesInsideClosureStmts(stmts, out);
				}
			case EField(recv, _) | EUnary(_, recv) | ECast(recv, _, _):
				collectClosureWritesExpr(recv, out, inClosure);
			case EIndex(recv, idx):
				collectClosureWritesExpr(recv, out, inClosure);
				collectClosureWritesExpr(idx, out, inClosure);
			case EBinary(_, l, r):
				collectClosureWritesExpr(l, out, inClosure);
				collectClosureWritesExpr(r, out, inClosure);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectClosureWritesExpr(recv, out, inClosure);
					case TCTClosure(callee): collectClosureWritesExpr(callee, out, inClosure);
					case _:
				}
				for (a in args) collectClosureWritesExpr(a, out, inClosure);
			case ECond(c, t, e):
				collectClosureWritesExpr(c, out, inClosure);
				collectClosureWritesExpr(t, out, inClosure);
				collectClosureWritesExpr(e, out, inClosure);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectClosureWritesExpr(el, out, inClosure);
			case ERecordLit(_, fields):
				for (f in fields) collectClosureWritesExpr(f.value, out, inClosure);
			case EBlockExpr(stmts, tail):
				if (inClosure) collectWritesInsideClosureStmts(stmts, out) else collectClosureWritesStmts(stmts, out);
				if (tail != null) collectClosureWritesExpr(tail, out, inClosure);
			case EExt(ext):
				switch (ext) {
					case KESafeCall(recv, _) | KENotNull(recv) | KEIsCheck(recv, _, _):
						collectClosureWritesExpr(recv, out, inClosure);
					case KEElvis(l, r) | KEArrayGet(l, r):
						collectClosureWritesExpr(l, out, inClosure);
						collectClosureWritesExpr(r, out, inClosure);
					case KEWhenExpr(subj, branches, elseE):
						if (subj != null) collectClosureWritesExpr(subj, out, inClosure);
						for (b in branches) collectClosureWritesExpr(b.value, out, inClosure);
						if (elseE != null) collectClosureWritesExpr(elseE, out, inClosure);
					case KELabeledCall(recv, _, args):
						if (recv != null) collectClosureWritesExpr(recv, out, inClosure);
						for (a in args) collectClosureWritesExpr(a.value, out, inClosure);
					case KEClassRef(_):
				}
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
		}
	}

	static function collectAssignedLocals(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		out:Array<String>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SAssign(target, _, rhs, _):
					switch (target.kind) {
						case EIdent(name):
							if (out.indexOf(name) < 0) out.push(name);
						case EField(_, _):
							var path = fieldPathOfExpr(target);
							if (path != null && out.indexOf(path) < 0) out.push(path);
							collectAssignedLocalsInExpr(target, out);
						case _:
							collectAssignedLocalsInExpr(target, out);
					}
					collectAssignedLocalsInExpr(rhs, out);
				case SExpr(e, _):
					collectAssignedLocalsInExpr(e, out);
				case SLocal(_, _, _, init, _):
					if (init != null) collectAssignedLocalsInExpr(init, out);
				case SReturn(e, _):
					if (e != null) collectAssignedLocalsInExpr(e, out);
				case SThrow(e, _):
					collectAssignedLocalsInExpr(e, out);
				case SIf(cond, thenB, elseB, _):
					collectAssignedLocalsInExpr(cond, out);
					collectAssignedLocals(thenB, out);
					if (elseB != null) collectAssignedLocals(elseB, out);
				case SWhile(cond, body, _):
					collectAssignedLocalsInExpr(cond, out);
					collectAssignedLocals(body, out);
				case SDoWhile(body, cond, _):
					collectAssignedLocals(body, out);
					collectAssignedLocalsInExpr(cond, out);
				case SForIter(_, iter, body, _):
					collectAssignedLocalsInExpr(iter, out);
					collectAssignedLocals(body, out);
				case SForRange(_, s, e, _, body, _):
					collectAssignedLocalsInExpr(s, out);
					collectAssignedLocalsInExpr(e, out);
					collectAssignedLocals(body, out);
				case SBlock(body, _):
					collectAssignedLocals(body, out);
				case SSwitch(subj, arms, defArm, _):
					collectAssignedLocalsInExpr(subj, out);
					for (a in arms) {
						if (a.guard != null) collectAssignedLocalsInExpr(a.guard, out);
						collectAssignedLocals(a.body, out);
					}
					if (defArm != null) collectAssignedLocals(defArm, out);
				case STryCatch(tryB, _, _, catchB, finB, _):
					collectAssignedLocals(tryB, out);
					collectAssignedLocals(catchB, out);
					if (finB != null) collectAssignedLocals(finB, out);
				case SExt(ext):
					switch (ext) {
						case KSSmartCastGuard(_, _, body):
							collectAssignedLocals(body, out);
						case KSDeclStorage(_, _, init, _, _, _):
							if (init != null) collectAssignedLocalsInExpr(init, out);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		}
	}

	static function collectAssignedLocalsInExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		out:Array<String>
	):Void {
		switch (expr.kind) {
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e):
						collectAssignedLocalsInExpr(e, out);
					case TLBBlock(stmts):
						collectAssignedLocals(stmts, out);
				}
			case EField(recv, _) | EUnary(_, recv) | ECast(recv, _, _):
				collectAssignedLocalsInExpr(recv, out);
			case EIndex(recv, idx):
				collectAssignedLocalsInExpr(recv, out);
				collectAssignedLocalsInExpr(idx, out);
			case EBinary(_, l, r):
				collectAssignedLocalsInExpr(l, out);
				collectAssignedLocalsInExpr(r, out);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectAssignedLocalsInExpr(recv, out);
					case TCTClosure(callee): collectAssignedLocalsInExpr(callee, out);
					case _:
				}
				for (a in args) collectAssignedLocalsInExpr(a, out);
			case ECond(c, t, e):
				collectAssignedLocalsInExpr(c, out);
				collectAssignedLocalsInExpr(t, out);
				collectAssignedLocalsInExpr(e, out);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectAssignedLocalsInExpr(el, out);
			case ERecordLit(_, fields):
				for (f in fields) collectAssignedLocalsInExpr(f.value, out);
			case EBlockExpr(stmts, tail):
				collectAssignedLocals(stmts, out);
				if (tail != null) collectAssignedLocalsInExpr(tail, out);
			case EExt(ext):
				switch (ext) {
					case KESafeCall(recv, _) | KENotNull(recv) | KEIsCheck(recv, _, _):
						collectAssignedLocalsInExpr(recv, out);
					case KEElvis(l, r) | KEArrayGet(l, r):
						collectAssignedLocalsInExpr(l, out);
						collectAssignedLocalsInExpr(r, out);
					case KEWhenExpr(subj, branches, elseE):
						if (subj != null) collectAssignedLocalsInExpr(subj, out);
						for (b in branches) {
							switch (b.cond) {
								case KWCExpr(expr): collectAssignedLocalsInExpr(expr, out);
								case KWCIn(rangeOrColl, _): collectAssignedLocalsInExpr(rangeOrColl, out);
								case KWCIs(_, _):
							}
							collectAssignedLocalsInExpr(b.value, out);
						}
						if (elseE != null) collectAssignedLocalsInExpr(elseE, out);
					case KELabeledCall(recv, _, args):
						if (recv != null) collectAssignedLocalsInExpr(recv, out);
						for (a in args) collectAssignedLocalsInExpr(a.value, out);
					case KEClassRef(_):
				}
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
		}
	}

	static function collectLocalNullChecks(
		cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		wantNotEq:Bool,
		out:Array<String>
	):Void {
		var single = extractLocalNullCheck(cond, wantNotEq);
		if (single != null) {
			out.push(single);
			return;
		}
		switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r) if (wantNotEq):
				collectLocalNullChecks(l, true, out);
				collectLocalNullChecks(r, true, out);
			case EBinary(TBBoolOr, l, r) if (!wantNotEq):
				collectLocalNullChecks(l, false, out);
				collectLocalNullChecks(r, false, out);
			case _:
		}
	}

	static function extractLocalNullCheck(
		cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		wantNotEq:Bool
	):Null<String> {
		var wantOp:TBinOp = wantNotEq ? TBNotEq : TBEq;
		return switch (cond.kind) {
			case EBinary(op, left, right) if (op == wantOp):
				var targetExpr = switch (right.kind) {
					case ELit(TLNull): left;
					case _:
						switch (left.kind) {
							case ELit(TLNull): right;
							case _: null;
						}
				};
				if (targetExpr == null) {
					null;
				} else {
					switch (targetExpr.kind) {
						case EIdent(name): name;
						case _: null;
					}
				}
			case _:
				null;
		};
	}

	static function collectFieldNullChecks(
		cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		wantNotEq:Bool,
		out:Array<{root:String, field:String}>
	):Void {
		var single = extractFieldNullCheck(cond, wantNotEq);
		if (single != null) {
			out.push(single);
			return;
		}
		switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r) if (wantNotEq):
				collectFieldNullChecks(l, true, out);
				collectFieldNullChecks(r, true, out);
			case EBinary(TBBoolOr, l, r) if (!wantNotEq):
				collectFieldNullChecks(l, false, out);
				collectFieldNullChecks(r, false, out);
			case _:
		}
	}

	static function extractFieldNullCheck(
		cond:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		wantNotEq:Bool
	):Null<{root:String, field:String}> {
		var wantOp:TBinOp = wantNotEq ? TBNotEq : TBEq;
		return switch (cond.kind) {
			case EBinary(op, left, right) if (op == wantOp):
				var fieldExpr = switch (right.kind) {
					case ELit(TLNull): left;
					case _:
						switch (left.kind) {
							case ELit(TLNull): right;
							case _: null;
						}
				};
				if (fieldExpr == null) {
					null;
				} else {
					switch (fieldExpr.kind) {
						case EField({kind: EIdent(root)}, field):
							{root: root, field: field};
						case EField({kind: EExt(KENotNull({kind: EIdent(root)}))}, field):
							{root: root, field: field};
						case _:
							null;
					}
				}
			case _:
				null;
		};
	}

	static function stmtsDefinitelyExit(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Bool {
		if (stmts.length == 0) return false;
		return switch (stmts[stmts.length - 1]) {
			case SReturn(_, _) | SThrow(_, _): true;
			case SBlock(inner, _): stmtsDefinitelyExit(inner);
			case _: false;
		};
	}

	static function isSmartCastable(
		root:String,
		field:String,
		guarded:Map<String, Bool>,
		localTypes:Map<String, String>,
		closureWritten:Map<String, Bool>,
		env:SmartCastEnv
	):Bool {
		if (!guarded.exists(root + "." + field)) {
			return false;
		}
		var drop = env.dropClause;
		if (drop != "closurewrite" && closureWritten.exists(root)) {
			return false;
		}
		var clsName = localTypes.get(root);
		if (clsName == null) {
			return false;
		}
		if (drop != "val" && !env.isFinalField(clsName, field)) {
			return false;
		}
		if (drop != "sameunit" && !env.isSameUnit(clsName)) {
			return false;
		}
		return true;
	}

	static function rewriteStmts(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		guarded:Map<String, Bool>,
		localTypes:Map<String, String>,
		closureWritten:Map<String, Bool>,
		env:SmartCastEnv
	):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var curGuarded = copyMap(guarded);
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, mut, init, span):
					var nextInit = init == null ? null : rewriteExpr(init, curGuarded, localTypes, closureWritten, env);
					var tn = classNameOfType(ty);
					if (tn == null && nextInit != null) tn = classNameOfType(nextInit.ty);
					if (tn != null) localTypes.set(name, tn);
					if (env.dropClause != "rebind" && init != null) {
						var assigned:Array<String> = [];
						collectAssignedLocalsInExpr(init, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					invalidateRoot(curGuarded, name);
					out.push(SLocal(name, ty, mut, nextInit, span));
				case SAssign(target, op, value, span):
					var nextTarget = switch (target.kind) {
						case EField(recv, name):
							CoreAst.mkExpr(EField(rewriteExpr(recv, curGuarded, localTypes, closureWritten, env), name), target.ty, target.span);
						case _:
							rewriteExpr(target, curGuarded, localTypes, closureWritten, env);
					};
					var nextValue = rewriteExpr(value, curGuarded, localTypes, closureWritten, env);
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocalsInExpr(value, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
						switch (target.kind) {
							case EIdent(name):
								invalidateRoot(curGuarded, name);
							case EField(_, _):
								var path = fieldPathOfExpr(target);
								if (path != null) invalidateRoot(curGuarded, path);
							case _:
						}
					}
					out.push(SAssign(nextTarget, op, nextValue, span));
				case SExpr(expr, span):
					out.push(SExpr(rewriteExpr(expr, curGuarded, localTypes, closureWritten, env), span));
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocalsInExpr(expr, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
				case SIf(cond, thenB, elseB, span):
					var nextCond = rewriteExpr(cond, curGuarded, localTypes, closureWritten, env);
					if (env.dropClause != "rebind") {
						var condAssigned:Array<String> = [];
						collectAssignedLocalsInExpr(cond, condAssigned);
						for (a in condAssigned) invalidateRoot(curGuarded, a);
					}
					var condForIf = switch (nextCond.ty) {
						case TTyNullable(TTyScalar(TSBool)):
							CoreAst.mkExpr(EBinary(TBEq, nextCond, CoreAst.mkExpr(ELit(TLBool(true)), TTyScalar(TSBool), nextCond.span)), TTyScalar(TSBool), nextCond.span);
						case _:
							nextCond;
					};
					var thenGuarded = copyMap(curGuarded);
					var nnChecks:Array<{root:String, field:String}> = [];
					collectFieldNullChecks(nextCond, true, nnChecks);
					for (chk in nnChecks) {
						thenGuarded.set(chk.root + "." + chk.field, true);
					}
					var nnLocals:Array<String> = [];
					collectLocalNullChecks(nextCond, true, nnLocals);
					for (ln in nnLocals) {
						thenGuarded.set("#local:" + ln, true);
					}
					var nextThen = rewriteStmts(thenB, thenGuarded, copyMap(localTypes), closureWritten, env);
					var nextElse = if (elseB == null) {
						null;
					} else {
						var elseGuarded = copyMap(curGuarded);
						var eqChecks:Array<{root:String, field:String}> = [];
						collectFieldNullChecks(nextCond, false, eqChecks);
						for (chk in eqChecks) {
							elseGuarded.set(chk.root + "." + chk.field, true);
						}
						var eqLocals:Array<String> = [];
						collectLocalNullChecks(nextCond, false, eqLocals);
						for (ln in eqLocals) {
							elseGuarded.set("#local:" + ln, true);
						}
						rewriteStmts(elseB, elseGuarded, copyMap(localTypes), closureWritten, env);
					};
					out.push(SIf(condForIf, nextThen, nextElse, span));
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocals(thenB, assigned);
						if (elseB != null) collectAssignedLocals(elseB, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					if (elseB == null && stmtsDefinitelyExit(thenB)) {
						var exitChecks:Array<{root:String, field:String}> = [];
						collectFieldNullChecks(nextCond, false, exitChecks);
						for (chk in exitChecks) {
							curGuarded.set(chk.root + "." + chk.field, true);
						}
						var exitLocals:Array<String> = [];
						collectLocalNullChecks(nextCond, false, exitLocals);
						for (ln in exitLocals) {
							curGuarded.set("#local:" + ln, true);
						}
					}
				case SWhile(cond, body, span):
					var assigned:Array<String> = [];
					collectAssignedLocalsInExpr(cond, assigned);
					collectAssignedLocals(body, assigned);
					if (env.dropClause != "rebind") {
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					var nextCond = rewriteExpr(cond, curGuarded, localTypes, closureWritten, env);
					var nextBody = rewriteStmts(body, copyMap(curGuarded), copyMap(localTypes), closureWritten, env);
					out.push(SWhile(nextCond, nextBody, span));
				case SDoWhile(body, cond, span):
					var assigned:Array<String> = [];
					collectAssignedLocals(body, assigned);
					collectAssignedLocalsInExpr(cond, assigned);
					if (env.dropClause != "rebind") {
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					var nextBody = rewriteStmts(body, copyMap(curGuarded), copyMap(localTypes), closureWritten, env);
					var nextCond = rewriteExpr(cond, curGuarded, localTypes, closureWritten, env);
					out.push(SDoWhile(nextBody, nextCond, span));
				case SForIter(item, iter, body, span):
					var nextIter = rewriteExpr(iter, curGuarded, localTypes, closureWritten, env);
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocalsInExpr(iter, assigned);
						collectAssignedLocals(body, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					var bodyGuarded = copyMap(curGuarded);
					invalidateRoot(bodyGuarded, item);
					var nextBody = rewriteStmts(body, bodyGuarded, copyMap(localTypes), closureWritten, env);
					out.push(SForIter(item, nextIter, nextBody, span));
				case SForRange(item, start, end, incl, body, span):
					var nextStart = rewriteExpr(start, curGuarded, localTypes, closureWritten, env);
					var nextEnd = rewriteExpr(end, curGuarded, localTypes, closureWritten, env);
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocalsInExpr(start, assigned);
						collectAssignedLocalsInExpr(end, assigned);
						collectAssignedLocals(body, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					var bodyGuarded = copyMap(curGuarded);
					invalidateRoot(bodyGuarded, item);
					var nextBody = rewriteStmts(body, bodyGuarded, copyMap(localTypes), closureWritten, env);
					out.push(SForRange(item, nextStart, nextEnd, incl, nextBody, span));
				case SSwitch(subj, arms, defArm, span):
					var nextSubj = rewriteExpr(subj, curGuarded, localTypes, closureWritten, env);
					var nextArms = [];
					for (a in arms) {
						nextArms.push({
							pattern: a.pattern,
							guard: a.guard == null ? null : rewriteExpr(a.guard, curGuarded, localTypes, closureWritten, env),
							body: rewriteStmts(a.body, copyMap(curGuarded), copyMap(localTypes), closureWritten, env)
						});
					}
					var nextDef = defArm == null ? null : rewriteStmts(defArm, copyMap(curGuarded), copyMap(localTypes), closureWritten, env);
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocalsInExpr(subj, assigned);
						for (a in arms) {
							if (a.guard != null) collectAssignedLocalsInExpr(a.guard, assigned);
							collectAssignedLocals(a.body, assigned);
						}
						if (defArm != null) collectAssignedLocals(defArm, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					out.push(SSwitch(nextSubj, nextArms, nextDef, span));
				case STryCatch(tryB, errName, catchTy, catchB, finB, span):
					var nextTry = rewriteStmts(tryB, copyMap(curGuarded), copyMap(localTypes), closureWritten, env);
					var nextCatch = rewriteStmts(catchB, copyMap(curGuarded), copyMap(localTypes), closureWritten, env);
					var nextFin = finB == null ? null : rewriteStmts(finB, copyMap(curGuarded), copyMap(localTypes), closureWritten, env);
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocals(tryB, assigned);
						collectAssignedLocals(catchB, assigned);
						if (finB != null) collectAssignedLocals(finB, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					out.push(STryCatch(nextTry, errName, catchTy, nextCatch, nextFin, span));
				case SReturn(val, span):
					var nextVal = val == null ? null : rewriteExpr(val, curGuarded, localTypes, closureWritten, env);
					if (env.dropClause != "rebind" && val != null) {
						var assigned:Array<String> = [];
						collectAssignedLocalsInExpr(val, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					if (nextVal != null) {
						switch (nextVal.kind) {
							case EIdent(name) if (curGuarded.exists("#local:" + name) && !closureWritten.exists(name)):
								switch (nextVal.ty) {
									case TTyNullable(inner):
										nextVal = CoreAst.mkExpr(nextVal.kind, inner, nextVal.span);
									case _:
								}
							case _:
						}
					}
					out.push(SReturn(nextVal, span));
				case SThrow(val, span):
					out.push(SThrow(rewriteExpr(val, curGuarded, localTypes, closureWritten, env), span));
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocalsInExpr(val, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
				case SBlock(inner, span):
					var nextInner = rewriteStmts(inner, curGuarded, copyMap(localTypes), closureWritten, env);
					if (env.dropClause != "rebind") {
						var assigned:Array<String> = [];
						collectAssignedLocals(inner, assigned);
						for (a in assigned) invalidateRoot(curGuarded, a);
					}
					out.push(SBlock(nextInner, span));
				case SExt(ext):
					switch (ext) {
						case KSSmartCastGuard(ln, tty, body):
							out.push(SExt(KSSmartCastGuard(ln, tty, rewriteStmts(body, copyMap(curGuarded), copyMap(localTypes), closureWritten, env))));
						case KSDeclStorage(name, ty, init, nullInit, extDecl, nullExt):
							var nextInit = init == null ? null : rewriteExpr(init, curGuarded, localTypes, closureWritten, env);
							var tn = classNameOfType(ty);
							if (tn == null && nextInit != null) tn = classNameOfType(nextInit.ty);
							if (tn != null) localTypes.set(name, tn);
							invalidateRoot(curGuarded, name);
							out.push(SExt(KSDeclStorage(name, ty, nextInit, nullInit, extDecl, nullExt)));
					}
				case SBreak(_) | SContinue(_) | SComment(_):
					out.push(s);
			}
		}
		return out;
	}

	static function rewriteExpr(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		guarded:Map<String, Bool>,
		localTypes:Map<String, String>,
		closureWritten:Map<String, Bool>,
		env:SmartCastEnv
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (expr.kind) {
			case EExt(KENotNull(inner)):
				switch (inner.kind) {
					case EField({kind: EIdent(root)}, field) if (isSmartCastable(root, field, guarded, localTypes, closureWritten, env)):
						inner;
					case _:
						var rewritten = rewriteExpr(inner, guarded, localTypes, closureWritten, env);
						switch (rewritten.kind) {
							case EExt(KENotNull(_)):
								rewritten;
							case _:
								CoreAst.mkExpr(EExt(KENotNull(rewritten)), expr.ty, expr.span);
						}
				}
			case EExt(KESafeCall(recv, member)):
				CoreAst.mkExpr(EExt(KESafeCall(rewriteExpr(recv, guarded, localTypes, closureWritten, env), member)), expr.ty, expr.span);
			case EExt(KEElvis(l, r)):
				CoreAst.mkExpr(EExt(KEElvis(rewriteExpr(l, guarded, localTypes, closureWritten, env), rewriteExpr(r, guarded, localTypes, closureWritten, env))), expr.ty, expr.span);
			case EExt(KEArrayGet(l, r)):
				CoreAst.mkExpr(EExt(KEArrayGet(rewriteExpr(l, guarded, localTypes, closureWritten, env), rewriteExpr(r, guarded, localTypes, closureWritten, env))), expr.ty, expr.span);
			case EExt(KEIsCheck(inner, target, neg)):
				CoreAst.mkExpr(EExt(KEIsCheck(rewriteExpr(inner, guarded, localTypes, closureWritten, env), target, neg)), expr.ty, expr.span);
			case EExt(KEWhenExpr(subj, branches, elseE)):
				var nextSubj = subj == null ? null : rewriteExpr(subj, guarded, localTypes, closureWritten, env);
				var nextBranches = [for (b in branches) {cond: b.cond, value: rewriteExpr(b.value, guarded, localTypes, closureWritten, env)}];
				var nextElse = elseE == null ? null : rewriteExpr(elseE, guarded, localTypes, closureWritten, env);
				CoreAst.mkExpr(EExt(KEWhenExpr(nextSubj, nextBranches, nextElse)), expr.ty, expr.span);
			case EExt(KELabeledCall(recv, name, args)):
				var nextRecv = recv == null ? null : rewriteExpr(recv, guarded, localTypes, closureWritten, env);
				var nextArgs = [for (a in args) {label: a.label, value: rewriteExpr(a.value, guarded, localTypes, closureWritten, env)}];
				CoreAst.mkExpr(EExt(KELabeledCall(nextRecv, name, nextArgs)), expr.ty, expr.span);
			case EField(recv, name):
				var nextRecv = rewriteExpr(recv, guarded, localTypes, closureWritten, env);
				var rebuilt = CoreAst.mkExpr(EField(nextRecv, name), expr.ty, expr.span);
				var rootName:Null<String> = switch (nextRecv.kind) {
					case EIdent(r): r;
					case EExt(KENotNull({kind: EIdent(r)})): r;
					case _: null;
				};
				if (rootName != null && guarded.exists(rootName + "." + name) && !isSmartCastable(rootName, name, guarded, localTypes, closureWritten, env)) {
					var nonNullTy = switch (expr.ty) {
						case TTyNullable(inner): inner;
						case _: expr.ty;
					};
					CoreAst.mkExpr(EExt(KENotNull(rebuilt)), nonNullTy, expr.span);
				} else {
					rebuilt;
				}
			case EIndex(recv, idx):
				CoreAst.mkExpr(EIndex(rewriteExpr(recv, guarded, localTypes, closureWritten, env), rewriteExpr(idx, guarded, localTypes, closureWritten, env)), expr.ty, expr.span);
			case ECall(target, args):
				var nextTarget = switch (target) {
					case TCTMethod(recv, name): TCTMethod(rewriteExpr(recv, guarded, localTypes, closureWritten, env), name);
					case TCTClosure(callee): TCTClosure(rewriteExpr(callee, guarded, localTypes, closureWritten, env));
					case _: target;
				};
				var nextArgs = [for (a in args) rewriteExpr(a, guarded, localTypes, closureWritten, env)];
				CoreAst.mkExpr(ECall(nextTarget, nextArgs), expr.ty, expr.span);
			case EUnary(op, operand):
				CoreAst.mkExpr(EUnary(op, rewriteExpr(operand, guarded, localTypes, closureWritten, env)), expr.ty, expr.span);
			case EBinary(op, l, r):
				if ((op == TBEq || op == TBNotEq)) {
					var isNullCmp = switch (l.kind) {
						case ELit(TLNull): true;
						case _:
							switch (r.kind) {
								case ELit(TLNull): true;
								case _: false;
							}
					};
					if (isNullCmp) {
						return CoreAst.mkExpr(
							EBinary(
								op,
								rewriteNullCmpOperand(l, guarded, localTypes, closureWritten, env),
								rewriteNullCmpOperand(r, guarded, localTypes, closureWritten, env)
							),
							expr.ty,
							expr.span
						);
					}
				}
				var nextL = rewriteExpr(l, guarded, localTypes, closureWritten, env);
				var nextGuarded = guarded;
				if (op == TBBoolAnd) {
					var chks:Array<{root:String, field:String}> = [];
					collectFieldNullChecks(nextL, true, chks);
					if (chks.length > 0) {
						nextGuarded = copyMap(guarded);
						for (chk in chks) {
							nextGuarded.set(chk.root + "." + chk.field, true);
						}
					}
				} else if (op == TBBoolOr) {
					var chks:Array<{root:String, field:String}> = [];
					collectFieldNullChecks(nextL, false, chks);
					if (chks.length > 0) {
						nextGuarded = copyMap(guarded);
						for (chk in chks) {
							nextGuarded.set(chk.root + "." + chk.field, true);
						}
					}
				}
				var nextR = rewriteExpr(r, nextGuarded, localTypes, closureWritten, env);
				CoreAst.mkExpr(EBinary(op, nextL, nextR), expr.ty, expr.span);
			case ECond(c, t, e):
				var nextC = rewriteExpr(c, guarded, localTypes, closureWritten, env);
				var tGuarded = copyMap(guarded);
				var eGuarded = copyMap(guarded);
				var nns:Array<{root:String, field:String}> = [];
				collectFieldNullChecks(nextC, true, nns);
				for (chk in nns) tGuarded.set(chk.root + "." + chk.field, true);
				var eqs:Array<{root:String, field:String}> = [];
				collectFieldNullChecks(nextC, false, eqs);
				for (chk in eqs) eGuarded.set(chk.root + "." + chk.field, true);
				var condExpr = switch (nextC.ty) {
					case TTyNullable(TTyScalar(TSBool)):
						CoreAst.mkExpr(EBinary(TBEq, nextC, CoreAst.mkExpr(ELit(TLBool(true)), TTyScalar(TSBool), nextC.span)), TTyScalar(TSBool), nextC.span);
					case _:
						nextC;
				};
				CoreAst.mkExpr(ECond(condExpr, rewriteExpr(t, tGuarded, localTypes, closureWritten, env), rewriteExpr(e, eGuarded, localTypes, closureWritten, env)), expr.ty, expr.span);
			case ECast(inner, targetTy, kind):
				CoreAst.mkExpr(ECast(rewriteExpr(inner, guarded, localTypes, closureWritten, env), targetTy, kind), expr.ty, expr.span);
			case EArrayLit(elems):
				CoreAst.mkExpr(EArrayLit([for (el in elems) rewriteExpr(el, guarded, localTypes, closureWritten, env)]), expr.ty, expr.span);
			case ETupleLit(elems):
				CoreAst.mkExpr(ETupleLit([for (el in elems) rewriteExpr(el, guarded, localTypes, closureWritten, env)]), expr.ty, expr.span);
			case ERecordLit(tn, fields):
				CoreAst.mkExpr(ERecordLit(tn, [for (f in fields) {name: f.name, value: rewriteExpr(f.value, guarded, localTypes, closureWritten, env)}]), expr.ty, expr.span);
			case ELambda(params, retTy, body):
				var nextBody = switch (body) {
					case TLBExpr(e):
						TLBExpr(rewriteExpr(e, new Map(), copyMap(localTypes), closureWritten, env));
					case TLBBlock(stmts):
						TLBBlock(rewriteStmts(stmts, new Map(), copyMap(localTypes), closureWritten, env));
				};
				CoreAst.mkExpr(ELambda(params, retTy, nextBody), expr.ty, expr.span);
			case EBlockExpr(stmts, tail):
				var nextStmts = rewriteStmts(stmts, copyMap(guarded), copyMap(localTypes), closureWritten, env);
				var nextTail = tail == null ? null : rewriteExpr(tail, copyMap(guarded), copyMap(localTypes), closureWritten, env);
				CoreAst.mkExpr(EBlockExpr(nextStmts, nextTail), expr.ty, expr.span);
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _) | EExt(KEClassRef(_)):
				expr;
		};
	}

	static function rewriteNullCmpOperand(
		operand:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		guarded:Map<String, Bool>,
		localTypes:Map<String, String>,
		closureWritten:Map<String, Bool>,
		env:SmartCastEnv
	):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (operand.kind) {
			case EField(recv, name):
				var nextRecv = rewriteExpr(recv, guarded, localTypes, closureWritten, env);
				CoreAst.mkExpr(EField(nextRecv, name), operand.ty, operand.span);
			case EIndex(recv, idx):
				var nextRecv = rewriteExpr(recv, guarded, localTypes, closureWritten, env);
				var nextIdx = rewriteExpr(idx, guarded, localTypes, closureWritten, env);
				CoreAst.mkExpr(EIndex(nextRecv, nextIdx), operand.ty, operand.span);
			case EExt(KEArrayGet(recv, idx)):
				var nextRecv = rewriteExpr(recv, guarded, localTypes, closureWritten, env);
				var nextIdx = rewriteExpr(idx, guarded, localTypes, closureWritten, env);
				CoreAst.mkExpr(EExt(KEArrayGet(nextRecv, nextIdx)), operand.ty, operand.span);
			case _:
				operand;
		};
	}
}

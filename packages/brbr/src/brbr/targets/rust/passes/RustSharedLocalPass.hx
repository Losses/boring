package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef RcDynPromo = {
	name:String,
	typeName:String,
	innerTy:TType<RustTyExt>
}

private typedef VecAliasPromo = {
	origin:String,
	aliases:Array<String>,
	innerTy:TType<RustTyExt>
}

/**
 * Promotes local bindings to `Rc<RefCell<T>>` when value-cloning would break
 * shared-state aliasing semantics:
 *
 * 1. Local structs coerced to `Rc<RefCell<dyn Trait>>` (via `RERcRefCellNew`)
 *    that are either coerced more than once or accessed again afterwards.
 * 2. Local `Vec<...>` values aliased by another local (`let b = a.clone()`)
 *    where one binding is mutated via index assignment and the other binding
 *    is read afterwards.
 */
class RustSharedLocalPass {
	public var lastPromotedCount:Int = 0;

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustSharedLocalPass();
		var res = pass.runImpl(prog);
		if (state != null) state.lastSharedLocalPromotedCount = pass.lastPromotedCount;
		return res;
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		lastPromotedCount = 0;
		var mutSelfMethods = collectMutSelfMethods(prog);
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (decl in file.decls) {
				outDecls.push(rewriteDecl(decl, mutSelfMethods));
			}
			outFiles.push({
				moduleName: file.moduleName,
				outputPath: file.outputPath,
				isTest: file.isTest,
				headerComments: file.headerComments,
				imports: file.imports,
				requiredHelpers: file.requiredHelpers,
				decls: outDecls
			});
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

	function collectMutSelfMethods(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Map<String, Bool> {
		var out = new Map<String, Bool>();
		for (file in prog.files) {
			for (decl in file.decls) {
				scanDeclMethods(decl, out);
			}
		}
		return out;
	}

	function scanDeclMethods(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		out:Map<String, Bool>
	):Void {
		switch (decl) {
			case DExt(RDAttr(_, inner)):
				scanDeclMethods(inner, out);
			case DClass(c):
				recordMethods(c.name, c.methods, out);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				recordMethods(typeName, methods, out);
			case DExt(RDTraitImpl(_, typeName, _, methods)):
				recordMethods(typeName, methods, out);
			case _:
		}
	}

	function recordMethods(
		typeName:String,
		methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		out:Map<String, Bool>
	):Void {
		for (m in methods) {
			if (m.isStatic || m.params.length == 0) continue;
			var p0 = m.params[0];
			if (p0.name != "self") continue;
			var isMut = p0.isMutable;
			if (!isMut) {
				switch (p0.ty) {
					case TTyExt(RTRef(rm, _, _)): isMut = rm;
					case _:
				}
			}
			var key = typeName + "::" + m.name;
			if (isMut || !out.exists(key)) {
				out.set(key, isMut);
			}
		}
	}

	function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		mutSelfMethods:Map<String, Bool>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(c):
				var outMethods = [for (m in c.methods) rewriteFunc(m, mutSelfMethods)];
				var outStatic = [for (m in c.staticMethods) rewriteFunc(m, mutSelfMethods)];
				DClass({
					name: c.name,
					fullName: c.fullName,
					visibility: c.visibility,
					typeParams: c.typeParams,
					superType: c.superType,
					interfaces: c.interfaces,
					fields: c.fields,
					statics: c.statics,
					ctor: c.ctor == null ? null : rewriteFunc(c.ctor, mutSelfMethods),
					methods: outMethods,
					staticMethods: outStatic,
					isValueType: c.isValueType,
					isDataClass: c.isDataClass,
					isFinal: c.isFinal,
					span: c.span
				});
			case DFunc(fn):
				DFunc(rewriteFunc(fn, mutSelfMethods));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner, mutSelfMethods)));
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					outMethods.push(rewriteFunc(m, mutSelfMethods));
				}
				DExt(RDImplBlock(typeName, typeParams, outMethods, consts));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					outMethods.push(rewriteFunc(m, mutSelfMethods));
				}
				DExt(RDTraitImpl(traitName, typeName, typeParams, outMethods));
			case _: decl;
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		mutSelfMethods:Map<String, Bool>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null || fn.body.length == 0) return fn;
		var body = fn.body;

		var dynPromos = findRcDynPromos(body);
		if (dynPromos.length > 0) {
			lastPromotedCount = lastPromotedCount + dynPromos.length;
			body = applyRcDynPromos(body, dynPromos, mutSelfMethods);
		}

		var vecPromos = findVecAliasPromos(body);
		if (vecPromos.length > 0) {
			lastPromotedCount = lastPromotedCount + vecPromos.length;
			body = applyVecAliasPromos(body, vecPromos);
		}

		if (body == fn.body) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: body,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function unwrapCloneIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (expr.kind) {
			case EIdent(n): n;
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIdent(n): n;
					case _: null;
				}
			case _: null;
		};
	}

	function isRcDynTarget(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRcRefCell(inner)):
				switch (inner) {
					case TTyNamed(_, n, _): StringTools.startsWith(n, "dyn ");
					case _: false;
				}
			case _: false;
		};
	}

	function isConcreteNamedStruct(ty:Null<TType<RustTyExt>>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNamed(_, name, _):
				if (name == "" || StringTools.startsWith(name, "dyn ") || name == "String" || name == "Vec" || name == "Option" || name == "Result") {
					null;
				} else {
					name;
				}
			case _: null;
		};
	}

	function isVecType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_): true;
			case TTyNamed(_, name, _): name == "Vec";
			case _: false;
		};
	}

	// ---- Case 1: locals coerced to Rc<RefCell<dyn Trait>> ----

	function findRcDynPromos(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<RcDynPromo> {
		var promos:Array<RcDynPromo> = [];
		for (i in 0...body.length) {
			switch (body[i]) {
				case SLocal(name, ty, _, init, _):
					if (init == null || ty == null) continue;
					var typeName = isConcreteNamedStruct(ty);
					if (typeName == null) continue;
					if (hasShadowOrReassign(body, i + 1, name)) continue;
					var counts = {rcWrap: 0, otherSafe: 0, unsafe: 0};
					for (j in (i + 1)...body.length) {
						scanStmtForRcDyn(body[j], name, counts);
					}
					if (counts.unsafe == 0 && counts.rcWrap >= 1 && (counts.rcWrap >= 2 || counts.otherSafe >= 1)) {
						promos.push({name: name, typeName: typeName, innerTy: ty});
					}
				case _:
			}
		}
		return promos;
	}

	function hasShadowOrReassign(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		name:String
	):Bool {
		for (i in startIdx...body.length) {
			switch (body[i]) {
				case SLocal(n, _, _, _, _) if (n == name): return true;
				case SAssign(lhs, _, _, _):
					switch (lhs.kind) {
						case EIdent(n) if (n == name): return true;
						case _:
					}
				case SExt(RSMutAssign(lhs, _)):
					switch (lhs.kind) {
						case EIdent(n) if (n == name): return true;
						case _:
					}
				case _:
			}
		}
		return false;
	}

	function scanStmtForRcDyn(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String,
		counts:{rcWrap:Int, otherSafe:Int, unsafe:Int}
	):Void {
		switch (stmt) {
			case SLocal(_, _, _, init, _):
				if (init != null) scanExprForRcDyn(init, name, counts);
			case SExpr(e, _):
				scanExprForRcDyn(e, name, counts);
			case SReturn(e, _):
				if (e != null) scanExprForRcDyn(e, name, counts);
			case SAssign(lhs, _, rhs, _):
				switch (lhs.kind) {
					case EField(recv, _):
						var rName = switch (recv.kind) { case EIdent(n): n; case _: null; };
						if (rName == name) {
							counts.otherSafe = counts.otherSafe + 1;
						} else {
							scanExprForRcDyn(lhs, name, counts);
						}
					case _:
						scanExprForRcDyn(lhs, name, counts);
				}
				scanExprForRcDyn(rhs, name, counts);
			case SIf(cond, thenBody, elseBody, _):
				scanExprForRcDyn(cond, name, counts);
				for (s in thenBody) scanStmtForRcDyn(s, name, counts);
				if (elseBody != null) for (s in elseBody) scanStmtForRcDyn(s, name, counts);
			case SWhile(cond, wBody, _):
				scanExprForRcDyn(cond, name, counts);
				for (s in wBody) scanStmtForRcDyn(s, name, counts);
			case SBlock(bStmts, _):
				for (s in bStmts) scanStmtForRcDyn(s, name, counts);
			case SExt(RSMutAssign(lhs, rhs)):
				switch (lhs.kind) {
					case EField(recv, _):
						var rName = switch (recv.kind) { case EIdent(n): n; case _: null; };
						if (rName == name) {
							counts.otherSafe = counts.otherSafe + 1;
						} else {
							scanExprForRcDyn(lhs, name, counts);
						}
					case _:
						scanExprForRcDyn(lhs, name, counts);
				}
				scanExprForRcDyn(rhs, name, counts);
			case SExt(RSExprTail(e)):
				scanExprForRcDyn(e, name, counts);
			case SExt(RSLoop(lBody)):
				for (s in lBody) scanStmtForRcDyn(s, name, counts);
			case SBreak(_) | SContinue(_):
			case _:
				if (stmtMentionsIdent(stmt, name)) {
					counts.unsafe = counts.unsafe + 1;
				}
		}
	}

	function scanExprForRcDyn(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String,
		counts:{rcWrap:Int, otherSafe:Int, unsafe:Int}
	):Void {
		switch (expr.kind) {
			case EExt(RERcRefCellNew(inner)):
				var id = unwrapCloneIdent(inner);
				if (id == name && isRcDynTarget(expr.ty)) {
					counts.rcWrap = counts.rcWrap + 1;
					return;
				}
				scanExprForRcDyn(inner, name, counts);
			case ECall(TCTMethod(recv, _), args):
				var rName = switch (recv.kind) { case EIdent(n): n; case _: null; };
				if (rName == name) {
					counts.otherSafe = counts.otherSafe + 1;
				} else {
					scanExprForRcDyn(recv, name, counts);
				}
				for (a in args) scanExprForRcDyn(a, name, counts);
			case ECall(target, args):
				switch (target) {
					case TCTClosure(callee): scanExprForRcDyn(callee, name, counts);
					case TCTMethod(recv, _): scanExprForRcDyn(recv, name, counts);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
				}
				for (a in args) scanExprForRcDyn(a, name, counts);
			case EField(recv, _):
				var rName = switch (recv.kind) { case EIdent(n): n; case _: null; };
				if (rName == name) {
					counts.otherSafe = counts.otherSafe + 1;
					return;
				}
				scanExprForRcDyn(recv, name, counts);
			case EIdent(n) if (n == name):
				counts.unsafe = counts.unsafe + 1;
			case EBinary(_, l, r):
				scanExprForRcDyn(l, name, counts);
				scanExprForRcDyn(r, name, counts);
			case EUnary(_, inner):
				scanExprForRcDyn(inner, name, counts);
			case ECond(c, t, f):
				scanExprForRcDyn(c, name, counts);
				scanExprForRcDyn(t, name, counts);
				scanExprForRcDyn(f, name, counts);
			case EBlockExpr(stmts, tail):
				for (s in stmts) scanStmtForRcDyn(s, name, counts);
				if (tail != null) scanExprForRcDyn(tail, name, counts);
			case ECast(inner, _, _):
				scanExprForRcDyn(inner, name, counts);
			case EExt(ext):
				switch (ext) {
					case REClone(x) | RERef(_, x) | REDeref(x) | RETryOp(x) | REBoxNew(x) | REBorrowCall(x, _) | REVecWithCapacity(x):
						scanExprForRcDyn(x, name, counts);
					case REPathCall(_, args) | REFormatMacro(_, args) | REVecMacro(args) | RESliceLit(args):
						for (a in args) scanExprForRcDyn(a, name, counts);
					case REIfExpr(c, t, f):
						scanExprForRcDyn(c, name, counts);
						scanExprForRcDyn(t, name, counts);
						scanExprForRcDyn(f, name, counts);
					case REStructLit(_, fields, spread):
						for (f in fields) scanExprForRcDyn(f.value, name, counts);
						if (spread != null) scanExprForRcDyn(spread, name, counts);
					case REMatchArm(subj, arms):
						scanExprForRcDyn(subj, name, counts);
						for (a in arms) {
							if (a.guard != null) scanExprForRcDyn(a.guard, name, counts);
							scanExprForRcDyn(a.value, name, counts);
						}
					case REStructEnumMatch(subj, arms):
						scanExprForRcDyn(subj, name, counts);
						for (a in arms) scanExprForRcDyn(a.value, name, counts);
					case REBlockUnit(stmts):
						for (s in stmts) scanStmtForRcDyn(s, name, counts);
					case REMoveClosure(_, _, cBody) | REBorrowClosure(_, _, cBody):
						for (s in cBody) {
							if (stmtMentionsIdent(s, name)) {
								counts.unsafe = counts.unsafe + 1;
							}
						}
					case _:
				}
			case _:
		}
	}

	function applyRcDynPromos(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		promos:Array<RcDynPromo>,
		mutSelfMethods:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var byName = new Map<String, RcDynPromo>();
		for (p in promos) byName.set(p.name, p);
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (stmt in body) {
			switch (stmt) {
				case SLocal(name, _, _, init, span) if (byName.exists(name) && init != null):
					var p = byName.get(name);
					var rcTy = TTyExt(RTRcRefCell(p.innerTy));
					var wrappedInit = CoreAst.mkExpr(EExt(RERcRefCellNew(init)), rcTy, init.span);
					out.push(SLocal(name, rcTy, TMFinal, wrappedInit, span));
				case _:
					out.push(rewriteStmtForRcDyn(stmt, byName, mutSelfMethods));
			}
		}
		return out;
	}

	function rewriteStmtForRcDyn(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		byName:Map<String, RcDynPromo>,
		mutSelfMethods:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (stmt) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : rewriteExprForRcDyn(init, byName, mutSelfMethods), sp);
			case SExpr(e, sp):
				SExpr(rewriteExprForRcDyn(e, byName, mutSelfMethods), sp);
			case SReturn(e, sp):
				SReturn(e == null ? null : rewriteExprForRcDyn(e, byName, mutSelfMethods), sp);
			case SAssign(lhs, op, rhs, sp):
				var newLhs = switch (lhs.kind) {
					case EField(recv, fname):
						var rn = switch (recv.kind) { case EIdent(n): n; case _: null; };
						if (rn != null && byName.exists(rn)) {
							var p = byName.get(rn);
							var br = CoreAst.mkExpr(EExt(REBorrowCall(recv, true)), p.innerTy, recv.span);
							CoreAst.mkExpr(EField(br, fname), lhs.ty, lhs.span);
						} else {
							rewriteExprForRcDyn(lhs, byName, mutSelfMethods);
						}
					case _:
						rewriteExprForRcDyn(lhs, byName, mutSelfMethods);
				};
				SAssign(newLhs, op, rewriteExprForRcDyn(rhs, byName, mutSelfMethods), sp);
			case SIf(cond, thenBody, elseBody, sp):
				var nt = [for (s in thenBody) rewriteStmtForRcDyn(s, byName, mutSelfMethods)];
				var ne = elseBody == null ? null : [for (s in elseBody) rewriteStmtForRcDyn(s, byName, mutSelfMethods)];
				SIf(rewriteExprForRcDyn(cond, byName, mutSelfMethods), nt, ne, sp);
			case SWhile(cond, wBody, sp):
				var nw = [for (s in wBody) rewriteStmtForRcDyn(s, byName, mutSelfMethods)];
				SWhile(rewriteExprForRcDyn(cond, byName, mutSelfMethods), nw, sp);
			case SBlock(bStmts, sp):
				SBlock([for (s in bStmts) rewriteStmtForRcDyn(s, byName, mutSelfMethods)], sp);
			case SExt(RSMutAssign(lhs, rhs)):
				var newLhs = switch (lhs.kind) {
					case EField(recv, fname):
						var rn = switch (recv.kind) { case EIdent(n): n; case _: null; };
						if (rn != null && byName.exists(rn)) {
							var p = byName.get(rn);
							var br = CoreAst.mkExpr(EExt(REBorrowCall(recv, true)), p.innerTy, recv.span);
							CoreAst.mkExpr(EField(br, fname), lhs.ty, lhs.span);
						} else {
							rewriteExprForRcDyn(lhs, byName, mutSelfMethods);
						}
					case _:
						rewriteExprForRcDyn(lhs, byName, mutSelfMethods);
				};
				SExt(RSMutAssign(newLhs, rewriteExprForRcDyn(rhs, byName, mutSelfMethods)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExprForRcDyn(e, byName, mutSelfMethods)));
			case SExt(RSLoop(lBody)):
				SExt(RSLoop([for (s in lBody) rewriteStmtForRcDyn(s, byName, mutSelfMethods)]));
			case _: stmt;
		};
	}

	function rewriteExprForRcDyn(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		byName:Map<String, RcDynPromo>,
		mutSelfMethods:Map<String, Bool>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk = switch (expr.kind) {
			case EExt(RERcRefCellNew(inner)):
				var id = unwrapCloneIdent(inner);
				if (id != null && byName.exists(id) && isRcDynTarget(expr.ty)) {
					var p = byName.get(id);
					var identExpr = CoreAst.mkExpr(EIdent(id), TTyExt(RTRcRefCell(p.innerTy)), inner.span);
					EExt(REClone(identExpr));
				} else {
					EExt(RERcRefCellNew(rewriteExprForRcDyn(inner, byName, mutSelfMethods)));
				}
			case ECall(TCTMethod(recv, mName), args):
				var rn = switch (recv.kind) { case EIdent(n): n; case _: null; };
				var nArgs = [for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)];
				if (rn != null && byName.exists(rn)) {
					var p = byName.get(rn);
					var key = p.typeName + "::" + mName;
					var isMut = mutSelfMethods.exists(key) ? mutSelfMethods.get(key) : false;
					var br = CoreAst.mkExpr(EExt(REBorrowCall(recv, isMut)), p.innerTy, recv.span);
					ECall(TCTMethod(br, mName), nArgs);
				} else {
					ECall(TCTMethod(rewriteExprForRcDyn(recv, byName, mutSelfMethods), mName), nArgs);
				}
			case ECall(TCTClosure(callee), args):
				ECall(TCTClosure(rewriteExprForRcDyn(callee, byName, mutSelfMethods)), [for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)]);
			case ECall(TCTFreeFunc(fn, m), args):
				ECall(TCTFreeFunc(fn, m), [for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)]);
			case ECall(TCTStaticMethod(tn, m), args):
				ECall(TCTStaticMethod(tn, m), [for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)]);
			case ECall(TCTNew(tn, targs), args):
				ECall(TCTNew(tn, targs), [for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)]);
			case EField(recv, fname):
				var rn = switch (recv.kind) { case EIdent(n): n; case _: null; };
				if (rn != null && byName.exists(rn)) {
					var p = byName.get(rn);
					var br = CoreAst.mkExpr(EExt(REBorrowCall(recv, false)), p.innerTy, recv.span);
					EField(br, fname);
				} else {
					EField(rewriteExprForRcDyn(recv, byName, mutSelfMethods), fname);
				}
			case EBinary(op, l, r):
				EBinary(op, rewriteExprForRcDyn(l, byName, mutSelfMethods), rewriteExprForRcDyn(r, byName, mutSelfMethods));
			case EUnary(op, inner):
				EUnary(op, rewriteExprForRcDyn(inner, byName, mutSelfMethods));
			case ECond(c, t, f):
				ECond(rewriteExprForRcDyn(c, byName, mutSelfMethods), rewriteExprForRcDyn(t, byName, mutSelfMethods), rewriteExprForRcDyn(f, byName, mutSelfMethods));
			case EBlockExpr(stmts, tail):
				EBlockExpr([for (s in stmts) rewriteStmtForRcDyn(s, byName, mutSelfMethods)], tail == null ? null : rewriteExprForRcDyn(tail, byName, mutSelfMethods));
			case ECast(inner, ty, ck):
				ECast(rewriteExprForRcDyn(inner, byName, mutSelfMethods), ty, ck);
			case EExt(ext):
				EExt(switch (ext) {
					case REClone(x): REClone(rewriteExprForRcDyn(x, byName, mutSelfMethods));
					case RERef(m, x): RERef(m, rewriteExprForRcDyn(x, byName, mutSelfMethods));
					case REDeref(x): REDeref(rewriteExprForRcDyn(x, byName, mutSelfMethods));
					case RETryOp(x): RETryOp(rewriteExprForRcDyn(x, byName, mutSelfMethods));
					case REBoxNew(x): REBoxNew(rewriteExprForRcDyn(x, byName, mutSelfMethods));
					case REBorrowCall(x, m): REBorrowCall(rewriteExprForRcDyn(x, byName, mutSelfMethods), m);
					case REVecWithCapacity(x): REVecWithCapacity(rewriteExprForRcDyn(x, byName, mutSelfMethods));
					case REPathCall(segs, args): REPathCall(segs, [for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)]);
					case REVecMacro(args): REVecMacro([for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)]);
					case RESliceLit(args): RESliceLit([for (a in args) rewriteExprForRcDyn(a, byName, mutSelfMethods)]);
					case REIfExpr(c, t, f): REIfExpr(rewriteExprForRcDyn(c, byName, mutSelfMethods), rewriteExprForRcDyn(t, byName, mutSelfMethods), rewriteExprForRcDyn(f, byName, mutSelfMethods));
					case REStructLit(tn, fields, spread):
						REStructLit(tn, [for (f in fields) {name: f.name, value: rewriteExprForRcDyn(f.value, byName, mutSelfMethods)}], spread == null ? null : rewriteExprForRcDyn(spread, byName, mutSelfMethods));
					case REMatchArm(subj, arms):
						REMatchArm(rewriteExprForRcDyn(subj, byName, mutSelfMethods), [for (a in arms) {pat: a.pat, guard: a.guard == null ? null : rewriteExprForRcDyn(a.guard, byName, mutSelfMethods), value: rewriteExprForRcDyn(a.value, byName, mutSelfMethods)}]);
					case REStructEnumMatch(subj, arms):
						REStructEnumMatch(rewriteExprForRcDyn(subj, byName, mutSelfMethods), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rewriteExprForRcDyn(a.value, byName, mutSelfMethods)}]);
					case REBlockUnit(stmts):
						REBlockUnit([for (s in stmts) rewriteStmtForRcDyn(s, byName, mutSelfMethods)]);
					case _: ext;
				});
			case _: expr.kind;
		};
		return CoreAst.mkExpr(nk, expr.ty, expr.span);
	}

	// ---- Case 2: aliased local Vec with cross-mutation observation ----

	function findVecAliasPromos(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<VecAliasPromo> {
		var promos:Array<VecAliasPromo> = [];
		for (i in 0...body.length) {
			switch (body[i]) {
				case SLocal(origin, ty, _, init, _):
					if (init == null || ty == null || !isVecType(ty)) continue;
					if (hasShadowOrReassign(body, i + 1, origin)) continue;
					var aliases:Array<String> = [];
					for (j in (i + 1)...body.length) {
						switch (body[j]) {
							case SLocal(an, aty, _, ainit, _) if (ainit != null && isVecType(aty)):
								var src = unwrapCloneIdent(ainit);
								if (src == origin && !hasShadowOrReassign(body, j + 1, an)) {
									aliases.push(an);
								}
							case _:
						}
					}
					if (aliases.length == 0) continue;
					var group = [origin].concat(aliases);
					var hasMut = false;
					var hasCrossReadAfterMut = false;
					var mutatedBy:String = "";
					var safe = true;
					for (j in (i + 1)...body.length) {
						var st = body[j];
						switch (st) {
							case SLocal(an, _, _, ainit, _) if (aliases.indexOf(an) >= 0 && ainit != null && unwrapCloneIdent(ainit) == origin):
								continue;
							case SAssign(lhs, _, rhs, _):
								var root = indexRootIdent(lhs);
								if (root != null && group.indexOf(root) >= 0) {
									if (!hasMut) {
										hasMut = true;
										mutatedBy = root;
									}
									if (!exprOnlySafeVecUses(lhs, group, true) || !exprOnlySafeVecUses(rhs, group, false)) {
										safe = false;
									}
								} else {
									if (!exprOnlySafeVecUses(lhs, group, false) || !exprOnlySafeVecUses(rhs, group, false)) {
										safe = false;
									}
								}
							case SExt(RSMutAssign(lhs, rhs)):
								var root = indexRootIdent(lhs);
								if (root != null && group.indexOf(root) >= 0) {
									if (!hasMut) {
										hasMut = true;
										mutatedBy = root;
									}
									if (!exprOnlySafeVecUses(lhs, group, true) || !exprOnlySafeVecUses(rhs, group, false)) {
										safe = false;
									}
								} else {
									if (!exprOnlySafeVecUses(lhs, group, false) || !exprOnlySafeVecUses(rhs, group, false)) {
										safe = false;
									}
								}
							case _:
								if (!stmtOnlySafeVecUses(st, group)) {
									safe = false;
								}
								if (hasMut) {
									for (g in group) {
										if (g != mutatedBy && stmtMentionsIdent(st, g)) {
											hasCrossReadAfterMut = true;
										}
									}
								}
						}
						if (!safe) break;
					}
					if (safe && hasMut && hasCrossReadAfterMut) {
						promos.push({origin: origin, aliases: aliases, innerTy: ty});
					}
				case _:
			}
		}
		return promos;
	}

	function indexRootIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		var cur = expr;
		var sawIndex = false;
		while (cur != null) {
			switch (cur.kind) {
				case EIndex(recv, _):
					sawIndex = true;
					cur = recv;
				case EIdent(n):
					return sawIndex ? n : null;
				case _:
					return null;
			}
		}
		return null;
	}

	function stmtOnlySafeVecUses(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		group:Array<String>
	):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _):
				init == null || exprOnlySafeVecUses(init, group, false);
			case SExpr(e, _):
				exprOnlySafeVecUses(e, group, false);
			case SReturn(e, _):
				e == null || exprOnlySafeVecUses(e, group, false);
			case SIf(c, tb, eb, _):
				if (!exprOnlySafeVecUses(c, group, false)) return false;
				for (s in tb) if (!stmtOnlySafeVecUses(s, group)) return false;
				if (eb != null) for (s in eb) if (!stmtOnlySafeVecUses(s, group)) return false;
				true;
			case SWhile(c, wb, _):
				if (!exprOnlySafeVecUses(c, group, false)) return false;
				for (s in wb) if (!stmtOnlySafeVecUses(s, group)) return false;
				true;
			case SBlock(bs, _):
				for (s in bs) if (!stmtOnlySafeVecUses(s, group)) return false;
				true;
			case SExt(RSExprTail(e)):
				exprOnlySafeVecUses(e, group, false);
			case SBreak(_) | SContinue(_): true;
			case _:
				for (g in group) if (stmtMentionsIdent(stmt, g)) return false;
				true;
		};
	}

	function exprOnlySafeVecUses(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		group:Array<String>,
		allowIndexRoot:Bool
	):Bool {
		return switch (expr.kind) {
			case EIndex(recv, idx):
				var rOk = switch (recv.kind) {
					case EIdent(n) if (group.indexOf(n) >= 0): true;
					case _: exprOnlySafeVecUses(recv, group, true);
				};
				rOk && exprOnlySafeVecUses(idx, group, false);
			case EIdent(n) if (group.indexOf(n) >= 0):
				allowIndexRoot;
			case EBinary(_, l, r):
				exprOnlySafeVecUses(l, group, false) && exprOnlySafeVecUses(r, group, false);
			case EUnary(_, x) | ECast(x, _, _):
				exprOnlySafeVecUses(x, group, false);
			case ECall(target, args):
				var tOk = switch (target) {
					case TCTClosure(callee): exprOnlySafeVecUses(callee, group, false);
					case TCTMethod(recv, m):
						var rName = switch (recv.kind) { case EIdent(n): n; case _: null; };
						if (rName != null && group.indexOf(rName) >= 0) {
							m == "len" || m == "is_empty";
						} else {
							exprOnlySafeVecUses(recv, group, false);
						}
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): true;
				};
				if (!tOk) return false;
				for (a in args) if (!exprOnlySafeVecUses(a, group, false)) return false;
				true;
			case ECond(c, t, f):
				exprOnlySafeVecUses(c, group, false) && exprOnlySafeVecUses(t, group, false) && exprOnlySafeVecUses(f, group, false);
			case EExt(ext):
				switch (ext) {
					case REClone(x) | RERef(_, x) | REDeref(x) | RETryOp(x) | REBoxNew(x) | REBorrowCall(x, _) | REVecWithCapacity(x):
						exprOnlySafeVecUses(x, group, false);
					case REPathCall(_, args) | REFormatMacro(_, args) | REVecMacro(args) | RESliceLit(args):
						for (a in args) if (!exprOnlySafeVecUses(a, group, false)) return false;
						true;
					case REIfExpr(c, t, f):
						exprOnlySafeVecUses(c, group, false) && exprOnlySafeVecUses(t, group, false) && exprOnlySafeVecUses(f, group, false);
					case _:
						for (g in group) if (exprMentionsIdent(expr, g)) return false;
						true;
				}
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): true;
			case _:
				for (g in group) if (exprMentionsIdent(expr, g)) return false;
				true;
		};
	}

	function applyVecAliasPromos(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		promos:Array<VecAliasPromo>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var innerByName = new Map<String, TType<RustTyExt>>();
		var originByAlias = new Map<String, String>();
		for (p in promos) {
			innerByName.set(p.origin, p.innerTy);
			for (a in p.aliases) {
				innerByName.set(a, p.innerTy);
				originByAlias.set(a, p.origin);
			}
		}
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (stmt in body) {
			switch (stmt) {
				case SLocal(name, _, _, init, sp) if (innerByName.exists(name) && init != null):
					var innerTy = innerByName.get(name);
					var rcTy = TTyExt(RTRcRefCell(innerTy));
					if (originByAlias.exists(name)) {
						var origin = originByAlias.get(name);
						var originIdent = CoreAst.mkExpr(EIdent(origin), rcTy, init.span);
						out.push(SLocal(name, rcTy, TMFinal, CoreAst.mkExpr(EExt(REClone(originIdent)), rcTy, init.span), sp));
					} else {
						out.push(SLocal(name, rcTy, TMFinal, CoreAst.mkExpr(EExt(RERcRefCellNew(init)), rcTy, init.span), sp));
					}
				case _:
					out.push(rewriteStmtForVecAlias(stmt, innerByName));
			}
		}
		return out;
	}

	function rewriteStmtForVecAlias(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		innerByName:Map<String, TType<RustTyExt>>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (stmt) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : rewriteExprForVecAlias(init, innerByName, false), sp);
			case SExpr(e, sp):
				SExpr(rewriteExprForVecAlias(e, innerByName, false), sp);
			case SReturn(e, sp):
				SReturn(e == null ? null : rewriteExprForVecAlias(e, innerByName, false), sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(rewriteExprForVecAlias(lhs, innerByName, true), op, rewriteExprForVecAlias(rhs, innerByName, false), sp);
			case SExt(RSMutAssign(lhs, rhs)):
				SExt(RSMutAssign(rewriteExprForVecAlias(lhs, innerByName, true), rewriteExprForVecAlias(rhs, innerByName, false)));
			case SIf(c, tb, eb, sp):
				SIf(
					rewriteExprForVecAlias(c, innerByName, false),
					[for (s in tb) rewriteStmtForVecAlias(s, innerByName)],
					eb == null ? null : [for (s in eb) rewriteStmtForVecAlias(s, innerByName)],
					sp
				);
			case SWhile(c, wb, sp):
				SWhile(
					rewriteExprForVecAlias(c, innerByName, false),
					[for (s in wb) rewriteStmtForVecAlias(s, innerByName)],
					sp
				);
			case SBlock(bs, sp):
				SBlock([for (s in bs) rewriteStmtForVecAlias(s, innerByName)], sp);
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExprForVecAlias(e, innerByName, false)));
			case _: stmt;
		};
	}

	function rewriteExprForVecAlias(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		innerByName:Map<String, TType<RustTyExt>>,
		isMut:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk = switch (expr.kind) {
			case EIndex(recv, idx):
				var newRecv = switch (recv.kind) {
					case EIdent(n) if (innerByName.exists(n)):
						CoreAst.mkExpr(EExt(REBorrowCall(recv, isMut)), innerByName.get(n), recv.span);
					case _:
						rewriteExprForVecAlias(recv, innerByName, isMut);
				};
				EIndex(newRecv, rewriteExprForVecAlias(idx, innerByName, false));
			case ECall(TCTMethod(recv, m), args):
				var isMutM = switch (m) {
					case "push" | "pop" | "insert" | "remove" | "clear" | "truncate" | "retain" | "extend" | "append" | "swap" | "swap_remove" | "sort" | "sort_by" | "reverse": true;
					case _: false;
				};
				var newRecv = switch (recv.kind) {
					case EIdent(n) if (innerByName.exists(n) && (m == "len" || m == "is_empty")):
						CoreAst.mkExpr(EExt(REBorrowCall(recv, false)), innerByName.get(n), recv.span);
					case EIdent(n) if (innerByName.exists(n) && isMutM):
						CoreAst.mkExpr(EExt(REBorrowCall(recv, true)), innerByName.get(n), recv.span);
					case _:
						rewriteExprForVecAlias(recv, innerByName, isMutM);
				};
				ECall(TCTMethod(newRecv, m), [for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
			case ECall(TCTClosure(callee), args):
				ECall(TCTClosure(rewriteExprForVecAlias(callee, innerByName, false)), [for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
			case ECall(TCTFreeFunc(fn, m), args):
				ECall(TCTFreeFunc(fn, m), [for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
			case ECall(TCTStaticMethod(tn, m), args):
				ECall(TCTStaticMethod(tn, m), [for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
			case ECall(TCTNew(tn, targs), args):
				ECall(TCTNew(tn, targs), [for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
			case EBinary(op, l, r):
				EBinary(op, rewriteExprForVecAlias(l, innerByName, false), rewriteExprForVecAlias(r, innerByName, false));
			case EUnary(op, x):
				EUnary(op, rewriteExprForVecAlias(x, innerByName, false));
			case ECast(x, ty, ck):
				ECast(rewriteExprForVecAlias(x, innerByName, false), ty, ck);
			case ECond(c, t, f):
				ECond(rewriteExprForVecAlias(c, innerByName, false), rewriteExprForVecAlias(t, innerByName, false), rewriteExprForVecAlias(f, innerByName, false));
			case EExt(ext):
				EExt(switch (ext) {
					case REClone(x): REClone(rewriteExprForVecAlias(x, innerByName, false));
					case RERef(m, x): RERef(m, rewriteExprForVecAlias(x, innerByName, false));
					case REDeref(x): REDeref(rewriteExprForVecAlias(x, innerByName, false));
					case RETryOp(x): RETryOp(rewriteExprForVecAlias(x, innerByName, false));
					case REBoxNew(x): REBoxNew(rewriteExprForVecAlias(x, innerByName, false));
					case REBorrowCall(x, m): REBorrowCall(rewriteExprForVecAlias(x, innerByName, false), m);
					case REPathCall(segs, args): REPathCall(segs, [for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
					case REVecMacro(args): REVecMacro([for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
					case RESliceLit(args): RESliceLit([for (a in args) rewriteExprForVecAlias(a, innerByName, false)]);
					case REIfExpr(c, t, f): REIfExpr(rewriteExprForVecAlias(c, innerByName, false), rewriteExprForVecAlias(t, innerByName, false), rewriteExprForVecAlias(f, innerByName, false));
					case _: ext;
				});
			case _: expr.kind;
		};
		return CoreAst.mkExpr(nk, expr.ty, expr.span);
	}

	// ---- Ident mention helpers ----

	function stmtMentionsIdent(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _): init != null && exprMentionsIdent(init, name);
			case SExpr(e, _): exprMentionsIdent(e, name);
			case SReturn(e, _): e != null && exprMentionsIdent(e, name);
			case SAssign(l, _, r, _): exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case SIf(c, tb, eb, _):
				if (exprMentionsIdent(c, name)) return true;
				for (s in tb) if (stmtMentionsIdent(s, name)) return true;
				if (eb != null) for (s in eb) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SWhile(c, wb, _):
				if (exprMentionsIdent(c, name)) return true;
				for (s in wb) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SBlock(bs, _):
				for (s in bs) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SExt(RSMutAssign(l, r)): exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case SExt(RSExprTail(e)): exprMentionsIdent(e, name);
			case SExt(RSLoop(bs)):
				for (s in bs) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SExt(RSLetElse(_, init, eb)):
				if (exprMentionsIdent(init, name)) return true;
				for (s in eb) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SExt(RSMatchArmBlock(_, g, bs)):
				if (g != null && exprMentionsIdent(g, name)) return true;
				for (s in bs) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SExt(RSThrowPanic(e)): exprMentionsIdent(e, name);
			case SExt(RSTryCatchPanic(tb, _, _, cb)):
				for (s in tb) if (stmtMentionsIdent(s, name)) return true;
				for (s in cb) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				for (s in tb) if (stmtMentionsIdent(s, name)) return true;
				for (c in cs) for (s in c.body) if (stmtMentionsIdent(s, name)) return true;
				false;
			case _: false;
		};
	}

	function exprMentionsIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (expr.kind) {
			case EIdent(n): n == name;
			case EField(r, _): exprMentionsIdent(r, name);
			case EIndex(r, i): exprMentionsIdent(r, name) || exprMentionsIdent(i, name);
			case EBinary(_, l, r): exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case EUnary(_, x) | ECast(x, _, _): exprMentionsIdent(x, name);
			case ECond(c, t, f): exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(f, name);
			case ECall(t, args):
				var hit = switch (t) {
					case TCTClosure(callee): exprMentionsIdent(callee, name);
					case TCTMethod(recv, _): exprMentionsIdent(recv, name);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): false;
				};
				if (hit) return true;
				for (a in args) if (exprMentionsIdent(a, name)) return true;
				false;
			case EBlockExpr(stmts, tail):
				for (s in stmts) if (stmtMentionsIdent(s, name)) return true;
				tail != null && exprMentionsIdent(tail, name);
			case EExt(ext):
				switch (ext) {
					case REClone(x) | RERef(_, x) | REDeref(x) | RETryOp(x) | REBoxNew(x) | REBorrowCall(x, _) | REVecWithCapacity(x) | RERcRefCellNew(x) | REStaticMutexSet(_, x):
						exprMentionsIdent(x, name);
					case REPathCall(_, args) | REFormatMacro(_, args) | REVecMacro(args) | RESliceLit(args):
						for (a in args) if (exprMentionsIdent(a, name)) return true;
						false;
					case REIfExpr(c, t, f):
						exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(f, name);
					case REStructLit(_, fields, spread):
						for (f in fields) if (exprMentionsIdent(f.value, name)) return true;
						spread != null && exprMentionsIdent(spread, name);
					case REMatchArm(subj, arms):
						if (exprMentionsIdent(subj, name)) return true;
						for (a in arms) {
							if (a.guard != null && exprMentionsIdent(a.guard, name)) return true;
							if (exprMentionsIdent(a.value, name)) return true;
						}
						false;
					case REStructEnumMatch(subj, arms):
						if (exprMentionsIdent(subj, name)) return true;
						for (a in arms) if (exprMentionsIdent(a.value, name)) return true;
						false;
					case REBlockUnit(stmts) | REUnsafe(stmts) | REMoveClosure(_, _, stmts) | REBorrowClosure(_, _, stmts):
						for (s in stmts) if (stmtMentionsIdent(s, name)) return true;
						false;
					case _: false;
				}
			case _: false;
		};
	}
}

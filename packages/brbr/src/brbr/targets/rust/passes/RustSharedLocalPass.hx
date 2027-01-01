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
	var wbMutArrs:Array<String> = [];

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
			case DExt(RDImmutableRcStruct(c, _, _)):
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
			case DExt(RDImmutableRcStruct(c, derives, useArc)):
				var outMethods = [for (m in c.methods) rewriteFunc(m, mutSelfMethods)];
				var outStatic = [for (m in c.staticMethods) rewriteFunc(m, mutSelfMethods)];
				DExt(RDImmutableRcStruct({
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
				}, derives, useArc));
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

		wbMutArrs = [];
		var wbBody = rewriteAliasWritebacks(body);
		wbMutArrs = [];
		var outParams = fn.params;
		if (wbBody != body) {
			body = wbBody;
			var paramsChanged = false;
			var upgraded:Array<TParam<RustTyExt>> = [];
			for (p in fn.params) {
				var needsMutRef = switch (p.ty) {
					case TTyExt(RTRef(false, lt, inner)) if (p.name != "self"):
						var hit = false;
						for (s in body) {
							if (stmtMutatesContainerOrField(s, p.name)) {
								hit = true;
								break;
							}
						}
						hit;
					case _: false;
				};
				if (needsMutRef) {
					paramsChanged = true;
					var nextTy = switch (p.ty) {
						case TTyExt(RTRef(false, lt, inner)): TTyExt(RTRef(true, lt, inner));
						case t: t;
					};
					upgraded.push({
						name: p.name,
						label: p.label,
						ty: nextTy,
						isMutable: true,
						isOptional: p.isOptional,
						isInout: p.isInout,
						span: p.span,
						defaultExpr: p.defaultExpr
					});
				} else {
					upgraded.push(p);
				}
			}
			if (paramsChanged) {
				outParams = upgraded;
			}
		}

		if (body == fn.body && outParams == fn.params) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: outParams,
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
			case SThrow(e, _): exprMentionsIdent(e, name);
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
			case SDoWhile(wb, c, _):
				for (s in wb) if (stmtMentionsIdent(s, name)) return true;
				exprMentionsIdent(c, name);
			case SForIter(_, iter, wb, _):
				if (exprMentionsIdent(iter, name)) return true;
				for (s in wb) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SForRange(_, st, en, _, wb, _):
				if (exprMentionsIdent(st, name) || exprMentionsIdent(en, name)) return true;
				for (s in wb) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SSwitch(subj, arms, def, _):
				if (exprMentionsIdent(subj, name)) return true;
				for (a in arms) {
					if (a.guard != null && exprMentionsIdent(a.guard, name)) return true;
					for (s in a.body) if (stmtMentionsIdent(s, name)) return true;
				}
				if (def != null) for (s in def) if (stmtMentionsIdent(s, name)) return true;
				false;
			case STryCatch(tb, _, _, cb, fb, _):
				for (s in tb) if (stmtMentionsIdent(s, name)) return true;
				for (s in cb) if (stmtMentionsIdent(s, name)) return true;
				if (fb != null) for (s in fb) if (stmtMentionsIdent(s, name)) return true;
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
			case SExt(RSRecFn(_, _, _, bs)):
				for (s in bs) if (stmtMentionsIdent(s, name)) return true;
				false;
			case SBreak(_) | SContinue(_) | SComment(_): false;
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
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (exprMentionsIdent(el, name)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprMentionsIdent(f.value, name)) return true;
				false;
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): exprMentionsIdent(be, name);
					case TLBBlock(bs):
						for (s in bs) if (stmtMentionsIdent(s, name)) return true;
						false;
				};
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
					case REStaticMutexGet(_): false;
				}
			case ELit(_) | EQualifiedIdent(_, _): false;
		};
	}

	// ---- Case 3: Generic detached-clone writebacks ----

	function markBindingMutableInStmts(
		out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		targetName:String
	):Bool {
		var bi = out.length - 1;
		while (bi >= 0) {
			switch (out[bi]) {
				case SExt(RSLetElse(PEnum(en, vn, [PBind(b, false)]), leInit, leElse)) if (b == targetName):
					out[bi] = SExt(RSLetElse(PEnum(en, vn, [PBind(b, true)]), leInit, leElse));
					return true;
				case SLocal(ln, lt, TMFinal | TMLet, li, lsp) if (ln == targetName):
					out[bi] = SLocal(ln, lt, TMVar, li, lsp);
					return true;
				case _:
			}
			bi = bi - 1;
		}
		return false;
	}

	function rewriteAliasWritebacks(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var changed = false;
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var pendingIndexWbs:Array<{
			arrExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
			idxExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
			localName:String,
			elemTy:TType<RustTyExt>,
			lastMutIdx:Int
		}> = [];
		function flushPendingIndexWbs(upToIdx:Int):Void {
			if (pendingIndexWbs.length == 0) return;
			var nextPending = [];
			for (pw in pendingIndexWbs) {
				if (pw.lastMutIdx <= upToIdx) {
					var targetLhs = CoreAst.mkExpr(EIndex(makeBorrowMutExpr(pw.arrExpr), cloneSimpleExpr(pw.idxExpr)), pw.elemTy, null);
					var wbVal = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(pw.localName), pw.elemTy, null))), pw.elemTy, null);
					out.push(SAssign(targetLhs, null, wbVal, null));
					changed = true;
				} else {
					nextPending.push(pw);
				}
			}
			pendingIndexWbs = nextPending;
		}
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			// Recurse into nested blocks first.
			var rs = rewriteNestedWritebacksInStmt(s);
			if (rs != s) {
				changed = true;
				s = rs;
				if (wbMutArrs.length > 0) {
					var remaining:Array<String> = [];
					for (arrName in wbMutArrs) {
						if (markBindingMutableInStmts(out, arrName)) {
							changed = true;
						} else {
							remaining.push(arrName);
						}
					}
					wbMutArrs = remaining;
				}
			}

			// Pattern A: let opt = map.get(&k).cloned(); ... match opt { Option::Some(mut x) => { mutate(x); }, ... }
			if (i + 1 < stmts.length) {
				var mg = extractMapGetCloned(s);
				if (mg != null) {
					var matchedIdx = -1;
					var nextMatch:Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = null;
					var scan = i + 1;
					while (scan < stmts.length && scan <= i + 4) {
						if (stmtReassignsIdent(stmts[scan], mg.optName)) {
							break;
						}
						var candidate = injectMapWritebackIntoMatch(stmts[scan], mg);
						if (candidate != null) {
							matchedIdx = scan;
							nextMatch = candidate;
							break;
						}
						scan = scan + 1;
					}
					if (nextMatch != null && matchedIdx >= i + 1) {
						out.push(s);
						flushPendingIndexWbs(i);
						var mid = i + 1;
						while (mid < matchedIdx) {
							out.push(stmts[mid]);
							flushPendingIndexWbs(mid);
							mid = mid + 1;
						}
						out.push(nextMatch);
						flushPendingIndexWbs(matchedIdx);
						changed = true;
						i = matchedIdx + 1;
						continue;
					}
					// Pattern E: let mut opt = map.get(&k).cloned(); if opt.is_none() { ... } call(opt.as_mut(), ...);
					if (i + 2 < stmts.length && isNoneCheckOf(stmts[i + 1], mg.optName) && stmtUsesAsMutOf(stmts[i + 2], mg.optName)) {
						var keyIdentName:Null<String> = switch (mg.keyExpr.kind) {
							case EIdent(kn): kn;
							case _: null;
						};
						var guardStmt = keyIdentName != null ? cloneKeyInMapInsertStmt(stmts[i + 1], keyIdentName) : stmts[i + 1];
						out.push(s);
						flushPendingIndexWbs(i);
						out.push(guardStmt);
						flushPendingIndexWbs(i + 1);
						out.push(stmts[i + 2]);
						out.push(makeOptionMapWritebackStmt(mg));
						flushPendingIndexWbs(i + 2);
						changed = true;
						i = i + 3;
						continue;
					}
				}
			}

			// Pattern B: let mut entry = arr[idx].clone(); entry.f = ...;
			var ic = extractIndexCloneLocal(s);
			if (ic != null) {
				var endIdx = i + 1;
				var sawMut = false;
				while (endIdx < stmts.length) {
					if (isFieldMutationOf(stmts[endIdx], ic.localName) && !stmtMutatesIdentItself(stmts[endIdx], ic.localName)) {
						sawMut = true;
						endIdx = endIdx + 1;
					} else if (isReadOnlyGuardOf(stmts[endIdx], ic.localName)) {
						endIdx = endIdx + 1;
					} else if (!sawMut && switch (stmts[endIdx]) {
						case SLocal(ln, _, _, linit, _) if (ln != ic.localName && linit != null && !stmtMutatesContainerOrField(stmts[endIdx], ic.localName)): true;
						case SExt(RSLetElse(_, linit, _)) if (linit != null && !stmtMutatesContainerOrField(stmts[endIdx], ic.localName)): true;
						case SWhile(_, _, _) | SForRange(_, _, _, _, _, _) | SForIter(_, _, _, _) if (!stmtMutatesLocalOrPassesMut(stmts[endIdx], ic.localName) && !stmtMutatesContainerOrField(stmts[endIdx], ic.localName) && !stmtReassignsIdent(stmts[endIdx], ic.localName) && !stmtMayMoveIdent(stmts[endIdx], ic.localName)): true;
						case _: false;
					}) {
						endIdx = endIdx + 1;
					} else if (switch (stmts[endIdx]) {
						case SIf(_, tb, eb, _) if (!stmtMutatesIdentItself(stmts[endIdx], ic.localName) && !stmtReassignsIdent(stmts[endIdx], ic.localName) && !stmtMayMoveIdent(stmts[endIdx], ic.localName)):
							var anyMut = false;
							for (bs in tb) if (stmtMutatesContainerOrField(bs, ic.localName)) { anyMut = true; break; }
							if (!anyMut && eb != null) for (bs in eb) if (stmtMutatesContainerOrField(bs, ic.localName)) { anyMut = true; break; }
							anyMut;
						case _: false;
					}) {
						sawMut = true;
						endIdx = endIdx + 1;
					} else if (switch (stmts[endIdx]) {
						case SWhile(_, wb, _) | SForRange(_, _, _, _, wb, _) | SForIter(_, _, wb, _) if (!stmtMutatesIdentItself(stmts[endIdx], ic.localName) && !stmtReassignsIdent(stmts[endIdx], ic.localName) && !stmtMayMoveIdent(stmts[endIdx], ic.localName)):
							var anyMut = false;
							for (bs in wb) if (stmtMutatesContainerOrField(bs, ic.localName)) { anyMut = true; break; }
							anyMut;
						case _: false;
					}) {
						sawMut = true;
						endIdx = endIdx + 1;
					} else {
						break;
					}
				}
				if (sawMut) {
					var idxForWb = ic.idxExpr;
					if (!isSimpleIdxExpr(ic.idxExpr)) {
						var idxName = "__wb_idx_" + ic.localName;
						var idxTy = ic.idxExpr.ty;
						out.push(SLocal(idxName, idxTy, TMFinal, ic.idxExpr, null));
						var idxIdent = CoreAst.mkExpr(EIdent(idxName), idxTy, null);
						out.push(replaceIndexExprInLocal(s, idxIdent));
						idxForWb = idxIdent;
					} else {
						out.push(s);
					}
					flushPendingIndexWbs(i);
					var k = i + 1;
					while (k < endIdx) {
						out.push(stmts[k]);
						flushPendingIndexWbs(k);
						k = k + 1;
					}
					var targetLhs = CoreAst.mkExpr(EIndex(makeBorrowMutExpr(ic.arrExpr), cloneSimpleExpr(idxForWb)), ic.elemTy, null);
					var wbVal = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(ic.localName), ic.elemTy, null))), ic.elemTy, null);
					out.push(SAssign(targetLhs, null, wbVal, null));
					switch (ic.arrExpr.kind) {
						case EIdent(arrName):
							if (!markBindingMutableInStmts(out, arrName)) {
								if (wbMutArrs.indexOf(arrName) < 0) {
									wbMutArrs.push(arrName);
								}
							}
						case _:
					}
					changed = true;
					flushPendingIndexWbs(endIdx - 1);
					i = endIdx;
					continue;
				} else {
					var arrName:Null<String> = switch (ic.arrExpr.kind) {
						case EIdent(an): an;
						case _: null;
					};
					if (arrName != null && isSimpleIdxExpr(ic.idxExpr)) {
						var idxIdents:Array<String> = [];
						var idxHasUnknown = false;
						switch (ic.idxExpr.kind) {
							case ELit(_):
							case _:
								idxHasUnknown = !collectIdxRootIdents(ic.idxExpr, idxIdents);
						}
						var lastMutIdx = -1;
						var safe = !idxHasUnknown;
						var j = i + 1;
						while (safe && j < stmts.length) {
							if (idxIdents.length > 0 && stmtMayChangeAnyIdent(stmts[j], idxIdents)) {
								safe = false;
								break;
							}
							if (stmtReassignsIdent(stmts[j], ic.localName) || stmtMayMoveIdent(stmts[j], ic.localName)) {
								break;
							}
							if (stmtReassignsIdent(stmts[j], arrName)) {
								safe = false;
								break;
							}
							if (isFieldMutationOf(stmts[j], ic.localName) && !stmtMutatesIdentItself(stmts[j], ic.localName)) {
								lastMutIdx = j;
							} else if (stmtMutatesLocalOrPassesMut(stmts[j], ic.localName) || stmtMutatesContainerOrField(stmts[j], arrName)) {
								break;
							}
							j = j + 1;
						}
						if (safe && lastMutIdx >= i + 1) {
							pendingIndexWbs.push({
								arrExpr: ic.arrExpr,
								idxExpr: ic.idxExpr,
								localName: ic.localName,
								elemTy: ic.elemTy,
								lastMutIdx: lastMutIdx
							});
							if (!markBindingMutableInStmts(out, arrName)) {
								if (wbMutArrs.indexOf(arrName) < 0) {
									wbMutArrs.push(arrName);
								}
							}
						}
					}
				}
			}

			// Pattern C: map.insert(k, local.clone()); ... mutate(local) ...
			var mi = extractMapInsertLocalClone(s);
			if (mi != null) {
				var lastMutIdx = -1;
				var j = i + 1;
				while (j < stmts.length) {
					if (stmtReassignsIdent(stmts[j], mi.localName)) {
						break;
					}
					if (stmtMutatesLocalOrPassesMut(stmts[j], mi.localName)) {
						lastMutIdx = j;
					}
					j = j + 1;
				}
				if (lastMutIdx >= i + 1) {
					out.push(s);
					flushPendingIndexWbs(i);
					var mid = stmts.slice(i + 1, lastMutIdx + 1);
					var rMid = rewriteAliasWritebacks(mid);
					for (ms in rMid) {
						out.push(ms);
					}
					flushPendingIndexWbs(lastMutIdx);
					var wbCall = CoreAst.mkExpr(
						ECall(
							TCTMethod(mi.mapExpr, "insert"),
							[
								CoreAst.mkExpr(EExt(REClone(mi.keyExpr)), mi.keyExpr.ty, null),
								CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(mi.localName), mi.localTy, null))), mi.localTy, null)
							]
						),
						CoreAst.unitType(),
						null
					);
					out.push(SExpr(wbCall, null));
					changed = true;
					i = lastMutIdx + 1;
					continue;
				}
			}

			// Pattern E: let arr = vec![StructLit { ..., f: local.clone() }]; ... mutate(local) ...
			var vsl = extractVecStructLitLocalClones(s);
			if (vsl != null) {
				var wbEntries:Array<{arrName:String, elemIdx:Int, fieldName:String, localName:String, localTy:TType<RustTyExt>, lastMutIdx:Int}> = [];
				for (entry in vsl) {
					var lastMut = -1;
					var j = i + 1;
					while (j < stmts.length) {
						if (stmtReassignsIdent(stmts[j], entry.localName) || stmtReassignsIdent(stmts[j], entry.arrName)) {
							break;
						}
						if (stmtMutatesContainerOrField(stmts[j], entry.localName)) {
							lastMut = j;
						}
						j = j + 1;
					}
					if (lastMut >= i + 1) {
						wbEntries.push({
							arrName: entry.arrName,
							elemIdx: entry.elemIdx,
							fieldName: entry.fieldName,
							localName: entry.localName,
							localTy: entry.localTy,
							lastMutIdx: lastMut
						});
					}
				}
				if (wbEntries.length > 0) {
					var maxLastMut = i + 1;
					for (we in wbEntries) {
						if (we.lastMutIdx > maxLastMut) maxLastMut = we.lastMutIdx;
					}
					out.push(s);
					flushPendingIndexWbs(i);
					if (!markBindingMutableInStmts(out, wbEntries[0].arrName)) {
						if (wbMutArrs.indexOf(wbEntries[0].arrName) < 0) {
							wbMutArrs.push(wbEntries[0].arrName);
						}
					}
					var k = i + 1;
					while (k <= maxLastMut) {
						out.push(stmts[k]);
						for (we in wbEntries) {
							if (we.lastMutIdx == k) {
								var arrIdent = CoreAst.mkExpr(EIdent(we.arrName), null, null);
								var idxLit = CoreAst.mkExpr(ELit(TLInt(Std.string(we.elemIdx), 32, true)), CoreAst.int32Type(), null);
								var elemExpr = CoreAst.mkExpr(EIndex(arrIdent, idxLit), null, null);
								var fldLhs = CoreAst.mkExpr(EField(elemExpr, we.fieldName), we.localTy, null);
								var wbVal = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(we.localName), we.localTy, null))), we.localTy, null);
								out.push(SAssign(fldLhs, null, wbVal, null));
							}
						}
						flushPendingIndexWbs(k);
						k = k + 1;
					}
					changed = true;
					i = maxLastMut + 1;
					continue;
				}
			}

			out.push(s);
			flushPendingIndexWbs(i);
			i = i + 1;
		}
		flushPendingIndexWbs(stmts.length);

		// Pattern D: let mut v = self.<vec_field>.clone(); ... v.push/assign ... self.<method>(...)
		var selfAliases = collectSelfVecFieldAliases(out);
		if (selfAliases.length > 0) {
			var synced = injectSelfVecWritebacks(out, selfAliases);
			if (synced != out) {
				return synced;
			}
		}

		return changed ? out : stmts;
	}

	function rewriteNestedWritebacksInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SIf(c, tb, eb, sp):
				var ntb = rewriteAliasWritebacks(tb);
				var neb = eb == null ? null : rewriteAliasWritebacks(eb);
				(ntb != tb || neb != eb) ? SIf(c, ntb, neb, sp) : s;
			case SWhile(c, b, sp):
				var nb = rewriteAliasWritebacks(b);
				nb != b ? SWhile(c, nb, sp) : s;
			case SForRange(it, st, en, inc, b, sp):
				var nb = rewriteAliasWritebacks(b);
				nb != b ? SForRange(it, st, en, inc, nb, sp) : s;
			case SForIter(it, iter, b, sp):
				var nb = rewriteAliasWritebacks(b);
				nb != b ? SForIter(it, iter, nb, sp) : s;
			case SBlock(bs, sp):
				var nbs = rewriteAliasWritebacks(bs);
				nbs != bs ? SBlock(nbs, sp) : s;
			case SExt(RSLoop(bs)):
				var nbs = rewriteAliasWritebacks(bs);
				nbs != bs ? SExt(RSLoop(nbs)) : s;
			case SExt(RSMatchArmBlock(p, g, bs)):
				var nbs = rewriteAliasWritebacks(bs);
				nbs != bs ? SExt(RSMatchArmBlock(p, g, nbs)) : s;
			case SExt(RSLetElse(p, init, eb)):
				var neb = rewriteAliasWritebacks(eb);
				neb != eb ? SExt(RSLetElse(p, init, neb)) : s;
			case SSwitch(subj, arms, defArm, sp):
				var swChanged = false;
				var newArms = [];
				for (a in arms) {
					var nab = rewriteAliasWritebacks(a.body);
					if (nab != a.body) swChanged = true;
					newArms.push({pattern: a.pattern, guard: a.guard, body: nab});
				}
				var newDef = defArm == null ? null : rewriteAliasWritebacks(defArm);
				if (newDef != defArm) swChanged = true;
				swChanged ? SSwitch(subj, newArms, newDef, sp) : s;
			case SExpr(e, sp):
				var ne = rewriteNestedWritebacksInExpr(e);
				ne != e ? SExpr(ne, sp) : s;
			case SLocal(n, ty, m, init, sp) if (init != null):
				var ni = rewriteNestedWritebacksInExpr(init);
				ni != init ? SLocal(n, ty, m, ni, sp) : s;
			case SAssign(lhs, op, rhs, sp):
				var nr = rewriteNestedWritebacksInExpr(rhs);
				nr != rhs ? SAssign(lhs, op, nr, sp) : s;
			case SReturn(val, sp) if (val != null):
				var nv = rewriteNestedWritebacksInExpr(val);
				nv != val ? SReturn(nv, sp) : s;
			case _: s;
		};
	}

	function rewriteNestedWritebacksInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EBlockExpr(bs, tail):
				var nbs = rewriteAliasWritebacks(bs);
				var ntail = tail == null ? null : rewriteNestedWritebacksInExpr(tail);
				(nbs != bs || ntail != tail) ? CoreAst.mkExpr(EBlockExpr(nbs, ntail), e.ty, e.span) : e;
			case EExt(REBlockUnit(bs)):
				var nbs = rewriteAliasWritebacks(bs);
				nbs != bs ? CoreAst.mkExpr(EExt(REBlockUnit(nbs)), e.ty, e.span) : e;
			case EExt(REUnsafe(bs)):
				var nbs = rewriteAliasWritebacks(bs);
				nbs != bs ? CoreAst.mkExpr(EExt(REUnsafe(nbs)), e.ty, e.span) : e;
			case EExt(REMoveClosure(params, retType, body)):
				var nbody = rewriteAliasWritebacks(body);
				nbody != body ? CoreAst.mkExpr(EExt(REMoveClosure(params, retType, nbody)), e.ty, e.span) : e;
			case EExt(REBorrowClosure(params, retType, body)):
				var nbody = rewriteAliasWritebacks(body);
				nbody != body ? CoreAst.mkExpr(EExt(REBorrowClosure(params, retType, nbody)), e.ty, e.span) : e;
			case EExt(RERcRefCellNew(inner)):
				var ni = rewriteNestedWritebacksInExpr(inner);
				ni != inner ? CoreAst.mkExpr(EExt(RERcRefCellNew(ni)), e.ty, e.span) : e;
			case EExt(REClone(inner)):
				var ni = rewriteNestedWritebacksInExpr(inner);
				ni != inner ? CoreAst.mkExpr(EExt(REClone(ni)), e.ty, e.span) : e;
			case EExt(REPathCall(segments, args)):
				var aChanged = false;
				var newArgs = [];
				for (a in args) {
					var na = rewriteNestedWritebacksInExpr(a);
					if (na != a) aChanged = true;
					newArgs.push(na);
				}
				aChanged ? CoreAst.mkExpr(EExt(REPathCall(segments, newArgs)), e.ty, e.span) : e;
			case ECall(callee, args):
				var aChanged = false;
				var newArgs = [];
				for (a in args) {
					var na = rewriteNestedWritebacksInExpr(a);
					if (na != a) aChanged = true;
					newArgs.push(na);
				}
				aChanged ? CoreAst.mkExpr(ECall(callee, newArgs), e.ty, e.span) : e;
			case EExt(REStructEnumMatch(subj, arms)):
				var mChanged = false;
				var newArms = [];
				for (a in arms) {
					var nv = rewriteNestedWritebacksInExpr(a.value);
					if (nv != a.value) mChanged = true;
					newArms.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: nv});
				}
				mChanged ? CoreAst.mkExpr(EExt(REStructEnumMatch(subj, newArms)), e.ty, e.span) : e;
			case EExt(REMatchArm(subj, arms)):
				var mChanged = false;
				var newArms = [];
				for (a in arms) {
					var nv = rewriteNestedWritebacksInExpr(a.value);
					if (nv != a.value) mChanged = true;
					newArms.push({pat: a.pat, guard: a.guard, value: nv});
				}
				mChanged ? CoreAst.mkExpr(EExt(REMatchArm(subj, newArms)), e.ty, e.span) : e;
			case EExt(REIfExpr(c, t, f)):
				var nt = rewriteNestedWritebacksInExpr(t);
				var nf = f == null ? null : rewriteNestedWritebacksInExpr(f);
				(nt != t || nf != f) ? CoreAst.mkExpr(EExt(REIfExpr(c, nt, nf)), e.ty, e.span) : e;
			case ECond(c, t, f):
				var nt = rewriteNestedWritebacksInExpr(t);
				var nf = rewriteNestedWritebacksInExpr(f);
				(nt != t || nf != f) ? CoreAst.mkExpr(ECond(c, nt, nf), e.ty, e.span) : e;
			case _: e;
		};
	}

	function extractMapGetCloned(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Null<{optName:String, mapExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, keyExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> {
		return switch (s) {
			case SLocal(optName, _, _, init, _) if (init != null):
				var getExpr = switch (init.kind) {
					case ECall(TCTMethod(inner, "cloned"), []): inner;
					case EExt(REClone(inner)): inner;
					case _: init;
				};
				switch (getExpr.kind) {
					case ECall(TCTMethod(mapExpr, "get"), [arg]) if (isBorrowOrSimplePlaceExpr(mapExpr)):
						var kExpr = unwrapRefExpr(arg);
						if (isSimpleIdentOrClone(kExpr) || isSimplePlaceExpr(kExpr)) {
							{optName: optName, mapExpr: mapExpr, keyExpr: kExpr};
						} else {
							null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	function makeMapMutReceiver(
		mapExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (mapExpr.kind) {
			case ECall(TCTMethod(recv, "borrow"), []):
				CoreAst.mkExpr(EExt(REBorrowCall(recv, true)), mapExpr.ty, mapExpr.span);
			case EExt(REBorrowCall(recv, false)):
				CoreAst.mkExpr(EExt(REBorrowCall(recv, true)), mapExpr.ty, mapExpr.span);
			case _: mapExpr;
		};
	}

	function isStrOrRefToStrType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case TTyNamed(_, n, _): n == "str" || n == "String";
			case TTyExt(RTRef(_, _, inner)): isStrOrRefToStrType(inner);
			case _: false;
		};
	}

	function makeMapKeyOwnedExpr(keyExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		if (isStrOrRefToStrType(keyExpr.ty)) {
			return CoreAst.mkExpr(ECall(TCTMethod(keyExpr, "to_string"), []), CoreAst.stringType(), null);
		}
		return CoreAst.mkExpr(EExt(REClone(keyExpr)), keyExpr.ty, null);
	}

	function condChecksIsSomeOf(cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		var direct = extractIsSomeIdent(cond);
		if (direct != null && direct == name) return true;
		return switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r): condChecksIsSomeOf(l, name) || condChecksIsSomeOf(r, name);
			case _: false;
		};
	}

	function injectMapWritebackIntoMatch(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		mg:{optName:String, mapExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, keyExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>}
	):Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var makeWbStmt = function(bindName:String):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
			return SExpr(CoreAst.mkExpr(
				ECall(
					TCTMethod(makeMapMutReceiver(mg.mapExpr), "insert"),
					[
						makeMapKeyOwnedExpr(mg.keyExpr),
						CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(bindName), null, null))), null, null)
					]
				),
				CoreAst.unitType(),
				null
			), null);
		};
		return switch (s) {
			case SExpr({kind: EExt(REMatchArm(subj, arms)), ty: ety, span: esp}, sp):
				var isSubj = switch (unwrapCloneExpr(subj).kind) { case EIdent(n): n == mg.optName; case _: false; };
				if (!isSubj) {
					var nestedChanged = false;
					var newOuterArms = [];
					for (a in arms) {
						var nv = injectMapWritebackIntoExpr(a.value, mg, makeWbStmt);
						if (nv != null) {
							nestedChanged = true;
							newOuterArms.push({pat: a.pat, guard: a.guard, value: nv});
						} else {
							newOuterArms.push(a);
						}
					}
					return nestedChanged ? SExpr(CoreAst.mkExpr(EExt(REMatchArm(subj, newOuterArms)), ety, esp), sp) : null;
				}
				var changed = false;
				var newArms = [];
				for (a in arms) {
					var bindName:Null<String> = switch (a.pat) {
						case PEnum("Option", "Some", [PBind(bn, _)]): bn;
						case PEnum("", "Some", [PBind(bn, _)]): bn;
						case _: null;
					};
					if (bindName != null && (exprMutatesContainerOrField(a.value, bindName) || exprPassesMutRef(a.value, bindName))) {
						var newVal = appendStmtToExpr(a.value, makeWbStmt(bindName));
						newArms.push({pat: a.pat, guard: a.guard, value: newVal});
						changed = true;
					} else {
						newArms.push(a);
					}
				}
				changed ? SExpr(CoreAst.mkExpr(EExt(REMatchArm(subj, newArms)), ety, esp), sp) : null;
			case SExpr({kind: EExt(REStructEnumMatch(subj, arms)), ty: ety, span: esp}, sp):
				var isSubj = switch (unwrapCloneExpr(subj).kind) { case EIdent(n): n == mg.optName; case _: false; };
				if (!isSubj) return null;
				var changed = false;
				var newArms = [];
				for (a in arms) {
					var bindName:Null<String> = if (!a.isWildcard && a.enumName == "Option" && a.variantName == "Some" && a.fields.length == 1 && a.fields[0].bind != "_") {
						a.fields[0].bind;
					} else {
						null;
					};
					if (bindName != null && exprMutatesContainerOrField(a.value, bindName)) {
						var newVal = appendStmtToExpr(a.value, makeWbStmt(bindName));
						newArms.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: newVal});
						changed = true;
					} else {
						newArms.push(a);
					}
				}
				changed ? SExpr(CoreAst.mkExpr(EExt(REStructEnumMatch(subj, newArms)), ety, esp), sp) : null;
			case SSwitch(subj, arms, defaultArm, sp):
				var isSubj = switch (unwrapCloneExpr(subj).kind) { case EIdent(n): n == mg.optName; case _: false; };
				if (!isSubj) {
					var nestedChanged = false;
					var newOuterArms = [];
					for (a in arms) {
						var armChanged = false;
						var nb = [];
						for (bs in a.body) {
							var rep = injectMapWritebackIntoMatch(bs, mg);
							if (rep != null) {
								nb.push(rep);
								armChanged = true;
							} else {
								nb.push(bs);
							}
						}
						if (armChanged) nestedChanged = true;
						newOuterArms.push({pattern: a.pattern, guard: a.guard, body: armChanged ? nb : a.body});
					}
					var newDef = defaultArm;
					if (defaultArm != null) {
						var defChanged = false;
						var nd = [];
						for (bs in defaultArm) {
							var rep = injectMapWritebackIntoMatch(bs, mg);
							if (rep != null) {
								nd.push(rep);
								defChanged = true;
							} else {
								nd.push(bs);
							}
						}
						if (defChanged) {
							nestedChanged = true;
							newDef = nd;
						}
					}
					return nestedChanged ? SSwitch(subj, newOuterArms, newDef, sp) : null;
				}
				var changed = false;
				var newArms = [];
				for (a in arms) {
					var bindName:Null<String> = switch (a.pattern) {
						case PEnum("Option", "Some", [PBind(bn, _)]): bn;
						case PEnum("", "Some", [PBind(bn, _)]): bn;
						case _: null;
					};
					var muts = false;
					if (bindName != null) {
						for (bs in a.body) {
							if (stmtMutatesLocalOrPassesMut(bs, bindName)) {
								muts = true;
								break;
							}
						}
					}
					if (bindName != null && muts) {
						var newBody = a.body.copy();
						newBody.push(makeWbStmt(bindName));
						newArms.push({pattern: a.pattern, guard: a.guard, body: newBody});
						changed = true;
					} else {
						newArms.push(a);
					}
				}
				changed ? SSwitch(subj, newArms, defaultArm, sp) : null;
			case SIf(cond, thenBranch, elseBranch, sp):
				if (condChecksIsSomeOf(cond, mg.optName)) {
					var muts = false;
					for (bs in thenBranch) {
						if (stmtMutatesLocalOrPassesMut(bs, mg.optName)) {
							muts = true;
							break;
						}
					}
					if (muts) {
						var newThen = thenBranch.copy();
						newThen.push(makeWbStmt(mg.optName));
						return SIf(cond, newThen, elseBranch, sp);
					}
				}
				null;
			case _: null;
		};
	}

	function injectMapWritebackIntoExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		mg:{optName:String, mapExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, keyExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>},
		makeWbStmt:String->TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (e.kind) {
			case EBlockExpr(st, tail):
				var ch = false;
				var nst = [];
				for (bs in st) {
					var rep = injectMapWritebackIntoMatch(bs, mg);
					if (rep != null) {
						nst.push(rep);
						ch = true;
					} else {
						nst.push(bs);
					}
				}
				var ntail = tail;
				if (tail != null) {
					var rt = injectMapWritebackIntoExpr(tail, mg, makeWbStmt);
					if (rt != null) {
						ntail = rt;
						ch = true;
					}
				}
				ch ? CoreAst.mkExpr(EBlockExpr(nst, ntail), e.ty, e.span) : null;
			case EExt(REBlockUnit(st)):
				var ch = false;
				var nst = [];
				for (bs in st) {
					var rep = injectMapWritebackIntoMatch(bs, mg);
					if (rep != null) {
						nst.push(rep);
						ch = true;
					} else {
						nst.push(bs);
					}
				}
				ch ? CoreAst.mkExpr(EExt(REBlockUnit(nst)), e.ty, e.span) : null;
			case EExt(REMatchArm(subj, arms)):
				var isSubj = switch (unwrapCloneExpr(subj).kind) { case EIdent(n): n == mg.optName; case _: false; };
				if (isSubj) {
					var ch = false;
					var na = [];
					for (a in arms) {
						var bindName:Null<String> = switch (a.pat) {
							case PEnum("Option", "Some", [PBind(bn, _)]): bn;
							case PEnum("", "Some", [PBind(bn, _)]): bn;
							case _: null;
						};
						if (bindName != null && (exprMutatesContainerOrField(a.value, bindName) || exprPassesMutRef(a.value, bindName))) {
							na.push({pat: a.pat, guard: a.guard, value: appendStmtToExpr(a.value, makeWbStmt(bindName))});
							ch = true;
						} else {
							na.push(a);
						}
					}
					ch ? CoreAst.mkExpr(EExt(REMatchArm(subj, na)), e.ty, e.span) : null;
				} else {
					var ch = false;
					var na = [];
					for (a in arms) {
						var nv = injectMapWritebackIntoExpr(a.value, mg, makeWbStmt);
						if (nv != null) {
							ch = true;
							na.push({pat: a.pat, guard: a.guard, value: nv});
						} else {
							na.push(a);
						}
					}
					ch ? CoreAst.mkExpr(EExt(REMatchArm(subj, na)), e.ty, e.span) : null;
				}
			case _: null;
		};
	}

	function isNoneCheckOf(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SIf({kind: ECall(TCTMethod({kind: EIdent(n)}, "is_none"), [])}, _, _, _): n == name;
			case SIf({kind: EBinary(TBEq, {kind: EIdent(n)}, {kind: ELit(TLNull)})}, _, _, _): n == name;
			case SIf({kind: EBinary(TBEq, {kind: ELit(TLNull)}, {kind: EIdent(n)})}, _, _, _): n == name;
			case _: false;
		};
	}

	function stmtUsesAsMutOf(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SExpr(e, _): exprUsesAsMutOf(e, name);
			case SIf(_, tb, eb, _):
				for (bs in tb) if (stmtUsesAsMutOf(bs, name)) return true;
				if (eb != null) for (bs in eb) if (stmtUsesAsMutOf(bs, name)) return true;
				false;
			case _: false;
		};
	}

	function exprUsesAsMutOf(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, "as_mut"), []) if (switch (recv.kind) { case EIdent(n): n == name; case _: false; }): true;
			case ECall(TCTMethod(recv, mName), args):
				var recvInner = switch (recv.kind) {
					case EExt(REMatchArm(subj, _)): subj;
					case _: recv;
				};
				if ((mName == "push" || mName == "push_str" || mName == "pop" || mName == "insert" || mName == "remove" || mName == "clear" || mName == "extend" || mName == "append") && switch (unwrapContainerRecv(recvInner).kind) { case EIdent(n): n == name; case _: false; }) return true;
				if (exprUsesAsMutOf(recv, name)) return true;
				for (a in args) if (exprUsesAsMutOf(a, name) || exprPassesMutRef(a, name) || switch (unwrapMutRefInner(a).kind) { case EIdent(n): n == name; case _: false; }) return true;
				false;
			case ECall(_, args):
				for (a in args) if (exprUsesAsMutOf(a, name) || exprPassesMutRef(a, name) || switch (unwrapMutRefInner(a).kind) { case EIdent(n): n == name; case _: false; }) return true;
				false;
			case EExt(REPathCall(_, args)):
				for (a in args) if (exprUsesAsMutOf(a, name) || exprPassesMutRef(a, name) || switch (unwrapMutRefInner(a).kind) { case EIdent(n): n == name; case _: false; }) return true;
				false;
			case EExt(REMatchArm(subj, _)): exprUsesAsMutOf(subj, name);
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)): exprUsesAsMutOf(inner, name);
			case EBlockExpr(bs, tail):
				for (x in bs) if (stmtUsesAsMutOf(x, name)) return true;
				tail != null && exprUsesAsMutOf(tail, name);
			case _: false;
		};
	}

	function cloneKeyInMapInsertStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		keyName:String
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SIf(cond, tb, eb, sp):
				var ntb = [for (bs in tb) cloneKeyInMapInsertStmt(bs, keyName)];
				var neb = eb != null ? [for (bs in eb) cloneKeyInMapInsertStmt(bs, keyName)] : null;
				SIf(cond, ntb, neb, sp);
			case SExpr({kind: ECall(TCTMethod(recv, "insert"), [kArg, vArg]), ty: ety, span: esp}, sp):
				var nk = switch (kArg.kind) {
					case EIdent(n) if (n == keyName):
						CoreAst.mkExpr(EExt(REClone(kArg)), kArg.ty, kArg.span);
					case _: kArg;
				};
				SExpr(CoreAst.mkExpr(ECall(TCTMethod(recv, "insert"), [nk, vArg]), ety, esp), sp);
			case _: s;
		};
	}

	function makeOptionMapWritebackStmt(
		mg:{optName:String, mapExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, keyExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>}
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		var optClone = CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(mg.optName), null, null))), null, null);
		var insertCall = CoreAst.mkExpr(
			ECall(
				TCTMethod(makeMapMutReceiver(mg.mapExpr), "insert"),
				[
					CoreAst.mkExpr(EExt(REClone(mg.keyExpr)), mg.keyExpr.ty, null),
					CoreAst.mkExpr(EIdent("__wb_val"), null, null)
				]
			),
			CoreAst.unitType(),
			null
		);
		return SSwitch(
			optClone,
			[
				{pattern: PEnum("Option", "Some", [PBind("__wb_val", false)]), guard: null, body: [SExpr(insertCall, null)]},
				{pattern: PWildcard, guard: null, body: []}
			],
			null,
			null
		);
	}

	function extractIsSomeIdent(cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (cond.kind) {
			case ECall(TCTMethod({kind: EIdent(n)}, "is_some"), []): n;
			case ECall(TCTMethod({kind: EExt(REClone({kind: EIdent(n)}))}, "is_some"), []): n;
			case ECall(TCTMethod({kind: EExt(RERef(_, {kind: EIdent(n)}))}, "is_some"), []): n;
			case EBinary(TBNotEq, {kind: EIdent(n)}, {kind: ELit(TLNull)}): n;
			case EBinary(TBNotEq, {kind: ELit(TLNull)}, {kind: EIdent(n)}): n;
			case _: null;
		};
	}

	function extractIndexCloneLocal(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Null<{localName:String, elemTy:TType<RustTyExt>, arrExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, idxExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> {
		return switch (s) {
			case SLocal(localName, elemTy, _, init, _) if (init != null):
				var effTy = elemTy != null ? elemTy : init.ty;
				var innerTy = switch (effTy) {
					case TTyExt(RTRef(_, _, t)): t;
					case _: effTy;
				};
				if (isConcreteNamedStruct(innerTy) == null) return null;
				var inner = unwrapCloneExpr(unwrapRefExpr(unwrapCloneExpr(init)));
				switch (inner.kind) {
					case EIndex(arrExpr, idxExpr):
						if (isBorrowOrSimplePlaceExpr(arrExpr)) {
							{localName: localName, elemTy: innerTy, arrExpr: arrExpr, idxExpr: idxExpr};
						} else {
							null;
						}
					case _: null;
				}
			case _: null;
		};
	}

	function replaceIdxInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		newIdx:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIndex(arrExpr, _):
				CoreAst.mkExpr(EIndex(arrExpr, newIdx), e.ty, e.span);
			case EExt(REClone(inner)):
				CoreAst.mkExpr(EExt(REClone(replaceIdxInExpr(inner, newIdx))), e.ty, e.span);
			case EExt(RERef(isMut, inner)):
				CoreAst.mkExpr(EExt(RERef(isMut, replaceIdxInExpr(inner, newIdx))), e.ty, e.span);
			case _: e;
		};
	}

	function replaceIndexExprInLocal(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		newIdx:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp) if (init != null):
				SLocal(n, ty, m, replaceIdxInExpr(init, newIdx), sp);
			case _: s;
		};
	}

	function extractMapInsertLocalClone(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Null<{mapExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, keyExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, localName:String, localTy:TType<RustTyExt>}> {
		return switch (s) {
			case SExpr({kind: ECall(TCTMethod(mapExpr, "insert"), [kArg, vArg])}, _) if (isSimplePlaceExpr(mapExpr) && isSimpleIdentOrClone(kArg)):
				switch (vArg.kind) {
					case EExt(REClone({kind: EIdent(ln), ty: lty})) if (isConcreteNamedStruct(lty) != null):
						{mapExpr: mapExpr, keyExpr: unwrapCloneExpr(kArg), localName: ln, localTy: lty};
					case _: null;
				}
			case SExpr({kind: EBlockExpr([SLocal(tmp, lty, _, {kind: EExt(REClone({kind: EIdent(ln)}))}, _)], {kind: ECall(TCTMethod(mapExpr, "insert"), [kArg, {kind: EIdent(vName)}])})}, _)
				if (tmp == vName && isSimplePlaceExpr(mapExpr) && isSimpleIdentOrClone(kArg) && isConcreteNamedStruct(lty) != null):
				{mapExpr: mapExpr, keyExpr: unwrapCloneExpr(kArg), localName: ln, localTy: lty};
			case _: null;
		};
	}

	function collectSelfVecFieldAliases(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<{localName:String, fieldName:String, ty:TType<RustTyExt>}> {
		var out:Array<{localName:String, fieldName:String, ty:TType<RustTyExt>}> = [];
		for (s in stmts) {
			switch (s) {
				case SLocal(localName, ty, TMVar, init, _) if (init != null && isVecType(ty)):
					var inner = unwrapCloneExpr(init);
					switch (inner.kind) {
						case EField({kind: EIdent("self")}, fieldName):
							out.push({localName: localName, fieldName: fieldName, ty: ty});
						case _:
					}
				case _:
			}
		}
		return out;
	}

	function injectSelfVecWritebacks(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		aliases:Array<{localName:String, fieldName:String, ty:TType<RustTyExt>}>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var mutated = new Map<String, Bool>();
		var hasAnyMut = false;
		for (a in aliases) {
			for (s in stmts) {
				if (stmtMutatesContainerOrField(s, a.localName)) {
					mutated.set(a.localName, true);
					hasAnyMut = true;
					break;
				}
			}
		}
		if (!hasAnyMut) return stmts;
		var active:Array<{localName:String, fieldName:String, ty:TType<RustTyExt>}> = [];
		for (a in aliases) if (mutated.exists(a.localName)) active.push(a);
		var dirty = new Map<String, Bool>();
		var changed = false;
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			var res = injectSelfVecWritebacksStmt(s, active, dirty);
			if (res.changed) changed = true;
			for (ns in res.stmts) out.push(ns);
		}
		return changed ? out : stmts;
	}

	function injectSelfVecWritebacksStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		active:Array<{localName:String, fieldName:String, ty:TType<RustTyExt>}>,
		dirty:Map<String, Bool>
	):{stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, changed:Bool} {
		var prefix:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var isReturn = switch (s) { case SReturn(_, _): true; case _: false; };
		var needsFlush = isReturn || stmtCallsSelfMethod(s);
		if (needsFlush) {
			for (a in active) {
				if (dirty.exists(a.localName)) {
					prefix.push(SAssign(
						CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), null, null), a.fieldName), a.ty, null),
						null,
						CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(a.localName), a.ty, null))), a.ty, null),
						null
					));
					dirty.remove(a.localName);
				}
			}
		}
		switch (s) {
			case SIf(c, tb, eb, sp):
				var tbDirty = new Map<String, Bool>();
				for (k in dirty.keys()) tbDirty.set(k, true);
				var ntb:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var subChanged = false;
				for (ts in tb) {
					var tr = injectSelfVecWritebacksStmt(ts, active, tbDirty);
					if (tr.changed) subChanged = true;
					for (x in tr.stmts) ntb.push(x);
				}
				var neb:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
				if (eb != null) {
					var ebDirty = new Map<String, Bool>();
					for (k in dirty.keys()) ebDirty.set(k, true);
					neb = [];
					for (es in eb) {
						var er = injectSelfVecWritebacksStmt(es, active, ebDirty);
						if (er.changed) subChanged = true;
						for (x in er.stmts) neb.push(x);
					}
					for (k in ebDirty.keys()) dirty.set(k, true);
				}
				for (k in tbDirty.keys()) dirty.set(k, true);
				if (subChanged || prefix.length > 0) {
					prefix.push(SIf(c, ntb, neb, sp));
					return {stmts: prefix, changed: true};
				}
				return {stmts: [s], changed: false};
			case SWhile(c, b, sp):
				var bDirty = new Map<String, Bool>();
				for (k in dirty.keys()) bDirty.set(k, true);
				for (a in active) {
					for (bs in b) {
						if (stmtMutatesContainerOrField(bs, a.localName)) bDirty.set(a.localName, true);
					}
				}
				var nb:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var subChanged = false;
				for (bs in b) {
					var br = injectSelfVecWritebacksStmt(bs, active, bDirty);
					if (br.changed) subChanged = true;
					for (x in br.stmts) nb.push(x);
				}
				for (k in bDirty.keys()) dirty.set(k, true);
				if (subChanged || prefix.length > 0) {
					prefix.push(SWhile(c, nb, sp));
					return {stmts: prefix, changed: true};
				}
				return {stmts: [s], changed: false};
			case _:
				for (a in active) {
					if (stmtMutatesContainerOrField(s, a.localName)) {
						dirty.set(a.localName, true);
					}
				}
				if (prefix.length > 0) {
					prefix.push(s);
					return {stmts: prefix, changed: true};
				}
				return {stmts: [s], changed: false};
		}
	}

	function stmtCallsSelfMethod(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (s) {
			case SExpr(e, _) | SReturn(e, _): e != null && exprCallsSelfMethod(e);
			case SThrow(e, _): exprCallsSelfMethod(e);
			case SLocal(_, _, _, init, _): init != null && exprCallsSelfMethod(init);
			case SAssign(t, _, rhs, _): exprCallsSelfMethod(t) || exprCallsSelfMethod(rhs);
			case SExt(RSMutAssign(t, rhs)): exprCallsSelfMethod(t) || exprCallsSelfMethod(rhs);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)): exprCallsSelfMethod(e);
			case SExt(RSLetElse(_, init, eb)):
				if (exprCallsSelfMethod(init)) return true;
				for (es in eb) if (stmtCallsSelfMethod(es)) return true;
				false;
			case SExt(RSMatchArmBlock(_, g, bs)):
				if (g != null && exprCallsSelfMethod(g)) return true;
				for (bsItem in bs) if (stmtCallsSelfMethod(bsItem)) return true;
				false;
			case SExt(RSTryCatchPanic(tb, _, _, cb)):
				for (ts in tb) if (stmtCallsSelfMethod(ts)) return true;
				for (cs in cb) if (stmtCallsSelfMethod(cs)) return true;
				false;
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				for (ts in tb) if (stmtCallsSelfMethod(ts)) return true;
				for (c in catches) for (cs in c.body) if (stmtCallsSelfMethod(cs)) return true;
				false;
			case SExt(RSRecFn(_, _, _, bs)):
				for (bsItem in bs) if (stmtCallsSelfMethod(bsItem)) return true;
				false;
			case SIf(c, tb, eb, _):
				if (exprCallsSelfMethod(c)) return true;
				for (ts in tb) if (stmtCallsSelfMethod(ts)) return true;
				if (eb != null) for (es in eb) if (stmtCallsSelfMethod(es)) return true;
				false;
			case SWhile(c, b, _):
				if (exprCallsSelfMethod(c)) return true;
				for (bs in b) if (stmtCallsSelfMethod(bs)) return true;
				false;
			case SDoWhile(b, c, _):
				for (bs in b) if (stmtCallsSelfMethod(bs)) return true;
				exprCallsSelfMethod(c);
			case SForIter(_, iter, b, _):
				if (exprCallsSelfMethod(iter)) return true;
				for (bs in b) if (stmtCallsSelfMethod(bs)) return true;
				false;
			case SForRange(_, st, en, _, b, _):
				if (exprCallsSelfMethod(st) || exprCallsSelfMethod(en)) return true;
				for (bs in b) if (stmtCallsSelfMethod(bs)) return true;
				false;
			case SSwitch(subj, arms, def, _):
				if (exprCallsSelfMethod(subj)) return true;
				for (a in arms) {
					if (a.guard != null && exprCallsSelfMethod(a.guard)) return true;
					for (bs in a.body) if (stmtCallsSelfMethod(bs)) return true;
				}
				if (def != null) for (bs in def) if (stmtCallsSelfMethod(bs)) return true;
				false;
			case STryCatch(tb, _, _, cb, fb, _):
				for (ts in tb) if (stmtCallsSelfMethod(ts)) return true;
				for (cs in cb) if (stmtCallsSelfMethod(cs)) return true;
				if (fb != null) for (fs in fb) if (stmtCallsSelfMethod(fs)) return true;
				false;
			case SBlock(bs, _):
				for (bsItem in bs) if (stmtCallsSelfMethod(bsItem)) return true;
				false;
			case SExt(RSLoop(bs)):
				for (bsItem in bs) if (stmtCallsSelfMethod(bsItem)) return true;
				false;
			case SBreak(_) | SContinue(_) | SComment(_): false;
		};
	}

	function exprCallsSelfMethod(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod({kind: EIdent("self")}, _), _): true;
			case ECall(TCTMethod(r, _), args):
				if (exprCallsSelfMethod(r)) return true;
				for (a in args) if (exprCallsSelfMethod(a)) return true;
				false;
			case ECall(TCTClosure(cal), args):
				if (exprCallsSelfMethod(cal)) return true;
				for (a in args) if (exprCallsSelfMethod(a)) return true;
				false;
			case ECall(_, args):
				for (a in args) if (exprCallsSelfMethod(a)) return true;
				false;
			case EField(r, _): exprCallsSelfMethod(r);
			case EIndex(r, i): exprCallsSelfMethod(r) || exprCallsSelfMethod(i);
			case EUnary(_, x) | ECast(x, _, _): exprCallsSelfMethod(x);
			case EBinary(_, l, r): exprCallsSelfMethod(l) || exprCallsSelfMethod(r);
			case ECond(c, t, f): exprCallsSelfMethod(c) || exprCallsSelfMethod(t) || exprCallsSelfMethod(f);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (exprCallsSelfMethod(el)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprCallsSelfMethod(f.value)) return true;
				false;
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): exprCallsSelfMethod(be);
					case TLBBlock(bs):
						for (s in bs) if (stmtCallsSelfMethod(s)) return true;
						false;
				};
			case EBlockExpr(bs, tail):
				for (s in bs) if (stmtCallsSelfMethod(s)) return true;
				tail != null && exprCallsSelfMethod(tail);
			case EExt(ext):
				switch (ext) {
					case RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | REBoxNew(x) | REBorrowCall(x, _) | RERcRefCellNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
						exprCallsSelfMethod(x);
					case REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args) | REPathCall(_, args):
						for (a in args) if (exprCallsSelfMethod(a)) return true;
						false;
					case REStructLit(_, fields, spread):
						for (f in fields) if (exprCallsSelfMethod(f.value)) return true;
						spread != null && exprCallsSelfMethod(spread);
					case REBlockUnit(bs) | REUnsafe(bs) | REMoveClosure(_, _, bs) | REBorrowClosure(_, _, bs):
						for (s in bs) if (stmtCallsSelfMethod(s)) return true;
						false;
					case REMatchArm(subj, arms):
						if (exprCallsSelfMethod(subj)) return true;
						for (a in arms) {
							if (a.guard != null && exprCallsSelfMethod(a.guard)) return true;
							if (exprCallsSelfMethod(a.value)) return true;
						}
						false;
					case REIfExpr(c, t, f):
						exprCallsSelfMethod(c) || exprCallsSelfMethod(t) || exprCallsSelfMethod(f);
					case REStructEnumMatch(subj, arms):
						if (exprCallsSelfMethod(subj)) return true;
						for (a in arms) if (exprCallsSelfMethod(a.value)) return true;
						false;
					case REStaticMutexGet(_): false;
				};
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): false;
		};
	}

	function makeBorrowMutExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(REDeref(inner)):
				CoreAst.mkExpr(EExt(REDeref(makeBorrowMutExpr(inner))), e.ty, e.span);
			case ECall(TCTMethod(recv, "borrow"), []):
				CoreAst.mkExpr(ECall(TCTMethod(recv, "borrow_mut"), []), e.ty, e.span);
			case EExt(REBorrowCall(recv, false)):
				CoreAst.mkExpr(EExt(REBorrowCall(recv, true)), e.ty, e.span);
			case _: e;
		};
	}

	function isBorrowOrSimplePlaceExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EExt(REDeref(inner)): isBorrowOrSimplePlaceExpr(inner);
			case EExt(RERef(_, inner)): isBorrowOrSimplePlaceExpr(inner);
			case ECall(TCTMethod(recv, "borrow"), []): isSimplePlaceExpr(recv);
			case EExt(REBorrowCall(recv, false)): isSimplePlaceExpr(recv);
			case _: isSimplePlaceExpr(e);
		};
	}

	function isSimplePlaceExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RERef(_, inner)) | ECast(inner, _, _): isSimplePlaceExpr(inner);
			case EField(recv, _): isSimplePlaceExpr(recv);
			case _: false;
		};
	}

	function isSimpleIdentOrClone(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case ELit(TLString(_)): true;
			case ECall(TCTMethod({kind: ELit(TLString(_))}, "to_string"), []): true;
			case EField(recv, _): isSimpleIdentOrClone(recv);
			case EIndex(arr, idx): isBorrowOrSimplePlaceExpr(arr) && isSimpleIdxExpr(idx);
			case EExt(REClone(inner)): isSimpleIdentOrClone(inner);
			case EExt(REDeref(inner)): isSimpleIdentOrClone(inner);
			case EExt(RERef(_, inner)): isSimpleIdentOrClone(inner);
			case _: false;
		};
	}

	function unwrapRefExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(RERef(_, inner)): unwrapRefExpr(inner);
			case EExt(REDeref(inner)): unwrapRefExpr(inner);
			case _: e;
		};
	}

	function unwrapCloneExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(REClone(inner)): inner;
			case ECall(TCTMethod(inner, "clone"), []): inner;
			case _: e;
		};
	}

	function isSimpleIdxExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_) | ELit(_): true;
			case EExt(REClone(inner)): isSimpleIdxExpr(inner);
			case EField(recv, _): isSimplePlaceExpr(recv);
			case ECast(inner, _, _): isSimpleIdxExpr(inner);
			case _: false;
		};
	}

	function collectIdxRootIdents(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Bool {
		return switch (e.kind) {
			case ELit(_): true;
			case EIdent(n):
				if (out.indexOf(n) < 0) out.push(n);
				true;
			case EExt(REClone(inner)): collectIdxRootIdents(inner, out);
			case EField(recv, _): collectIdxRootIdents(recv, out);
			case ECast(inner, _, _): collectIdxRootIdents(inner, out);
			case _: false;
		};
	}

	function stmtReassignsIdentRecursive(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		if (stmtReassignsIdent(s, name)) return true;
		return switch (s) {
			case SIf(_, tb, eb, _):
				for (bs in tb) if (stmtReassignsIdentRecursive(bs, name)) return true;
				if (eb != null) for (bs in eb) if (stmtReassignsIdentRecursive(bs, name)) return true;
				false;
			case SWhile(_, b, _):
				for (bs in b) if (stmtReassignsIdentRecursive(bs, name)) return true;
				false;
			case SForRange(_, _, _, _, b, _):
				for (bs in b) if (stmtReassignsIdentRecursive(bs, name)) return true;
				false;
			case SForIter(_, _, b, _):
				for (bs in b) if (stmtReassignsIdentRecursive(bs, name)) return true;
				false;
			case SBlock(bs, _):
				for (x in bs) if (stmtReassignsIdentRecursive(x, name)) return true;
				false;
			case SExt(RSLoop(bs)):
				for (x in bs) if (stmtReassignsIdentRecursive(x, name)) return true;
				false;
			case SExt(RSMatchArmBlock(_, _, bs)):
				for (x in bs) if (stmtReassignsIdentRecursive(x, name)) return true;
				false;
			case SSwitch(_, arms, defArm, _):
				for (a in arms) {
					for (x in a.body) if (stmtReassignsIdentRecursive(x, name)) return true;
				}
				if (defArm != null) {
					for (x in defArm) if (stmtReassignsIdentRecursive(x, name)) return true;
				}
				false;
			case _: false;
		};
	}

	function stmtMayChangeAnyIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, names:Array<String>):Bool {
		for (n in names) {
			if (
				stmtReassignsIdentRecursive(s, n)
				|| stmtMutatesLocalOrPassesMut(s, n)
				|| stmtMayMoveIdent(s, n)
				|| (n == "self" && stmtCallsSelfMethod(s))
			) {
				return true;
			}
		}
		return false;
	}

	function cloneSimpleExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return CoreAst.mkExpr(e.kind, e.ty, e.span);
	}

	function isFieldMutationOf(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SAssign({kind: EField({kind: EIdent(n)}, _)}, _, _, _) if (n == name): true;
			case SExt(RSMutAssign({kind: EField({kind: EIdent(n)}, _)}, _)) if (n == name): true;
			case SExpr({kind: ECall(TCTMethod({kind: EField({kind: EIdent(n)}, _)}, mName), _)}, _) if (n == name && (mName == "push" || mName == "push_str" || mName == "pop" || mName == "insert" || mName == "remove" || mName == "clear" || mName == "extend" || mName == "append" || mName == "swap" || mName == "swap_remove" || mName == "resize_with" || mName == "resize" || mName == "truncate" || mName == "retain" || mName == "sort" || mName == "sort_by" || mName == "sort_unstable" || mName == "reverse" || mName == "dedup" || mName == "drain")): true;
			case _: false;
		};
	}

	function stmtMutatesIdentItself(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SAssign({kind: EIdent(n)}, _, _, _) if (n == name): true;
			case SExt(RSMutAssign({kind: EIdent(n)}, _)) if (n == name): true;
			case _: false;
		};
	}

	function stmtReassignsIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(n, _, _, _, _) if (n == name): true;
			case SAssign({kind: EIdent(n)}, _, _, _) if (n == name): true;
			case SExt(RSMutAssign({kind: EIdent(n)}, _)) if (n == name): true;
			case _: false;
		};
	}

	function stmtMayMoveIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprMayMoveIdent(init, name);
			case SAssign(_, _, value, _): exprMayMoveIdent(value, name);
			case SExt(RSMutAssign(_, value)): exprMayMoveIdent(value, name);
			case SExpr(e, _): exprMayMoveIdent(e, name);
			case SReturn(value, _): value != null && exprMayMoveIdent(value, name);
			case SIf(cond, tb, eb, _):
				if (exprMayMoveIdent(cond, name)) return true;
				for (bs in tb) if (stmtMayMoveIdent(bs, name)) return true;
				if (eb != null) for (bs in eb) if (stmtMayMoveIdent(bs, name)) return true;
				false;
			case SWhile(cond, b, _):
				if (exprMayMoveIdent(cond, name)) return true;
				for (bs in b) if (stmtMayMoveIdent(bs, name)) return true;
				false;
			case SBlock(bs, _):
				for (x in bs) if (stmtMayMoveIdent(x, name)) return true;
				false;
			case SSwitch(subj, arms, defArm, _):
				if (exprMayMoveIdent(subj, name)) return true;
				for (a in arms) for (x in a.body) if (stmtMayMoveIdent(x, name)) return true;
				if (defArm != null) for (x in defArm) if (stmtMayMoveIdent(x, name)) return true;
				false;
			case _: false;
		};
	}

	function exprMayMoveIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name;
			case EExt(REClone(_)) | EExt(RERef(_, _)): false;
			case EField(_, _) | EIndex(_, _): false;
			case ECall(TCTMethod(recv, _), args):
				for (a in args) if (exprMayMoveIdent(a, name)) return true;
				exprMayMoveIdent(recv, name);
			case ECall(_, args):
				for (a in args) if (exprMayMoveIdent(a, name)) return true;
				false;
			case EExt(REPathCall(_, args)):
				for (a in args) if (exprMayMoveIdent(a, name)) return true;
				false;
			case EBlockExpr(bs, tail):
				for (x in bs) if (stmtMayMoveIdent(x, name)) return true;
				tail != null && exprMayMoveIdent(tail, name);
			case _: false;
		};
	}

	function isReadOnlyGuardOf(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SIf(_, tb, null, _):
				if (stmtMutatesLocalOrPassesMut(s, name) || stmtReassignsIdent(s, name)) return false;
				tb.length > 0 && switch (tb[tb.length - 1]) {
					case SReturn(_, _): true;
					case _: false;
				};
			case _: false;
		};
	}

	function stmtMutatesLocalOrPassesMut(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		if (stmtMutatesContainerOrField(s, name)) return true;
		return switch (s) {
			case SWhile(_, b, _):
				for (bs in b) if (stmtMutatesLocalOrPassesMut(bs, name)) return true;
				false;
			case SForRange(_, _, _, _, b, _):
				for (bs in b) if (stmtMutatesLocalOrPassesMut(bs, name)) return true;
				false;
			case SForIter(_, _, b, _):
				for (bs in b) if (stmtMutatesLocalOrPassesMut(bs, name)) return true;
				false;
			case SIf(_, tb, eb, _):
				for (bs in tb) if (stmtMutatesLocalOrPassesMut(bs, name)) return true;
				if (eb != null) for (bs in eb) if (stmtMutatesLocalOrPassesMut(bs, name)) return true;
				false;
			case SBlock(bs, _):
				for (x in bs) if (stmtMutatesLocalOrPassesMut(x, name)) return true;
				false;
			case SExt(RSLoop(bs)):
				for (x in bs) if (stmtMutatesLocalOrPassesMut(x, name)) return true;
				false;
			case SExt(RSMatchArmBlock(_, _, bs)):
				for (x in bs) if (stmtMutatesLocalOrPassesMut(x, name)) return true;
				false;
			case SSwitch(_, arms, defArm, _):
				for (a in arms) {
					for (x in a.body) if (stmtMutatesLocalOrPassesMut(x, name)) return true;
				}
				if (defArm != null) {
					for (x in defArm) if (stmtMutatesLocalOrPassesMut(x, name)) return true;
				}
				false;
			case SExpr(e, _): exprPassesMutRef(e, name);
			case _: false;
		};
	}

	function unwrapMutRefInner(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(REClone(inner)) | EExt(REDeref(inner)) | ECast(inner, _, _): unwrapMutRefInner(inner);
			case _: e;
		};
	}

	function exprPassesMutRef(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EExt(RERef(true, inner)):
				switch (unwrapMutRefInner(inner).kind) {
					case EIdent(n) if (n == name): true;
					case EExt(REMatchArm(subj, _)):
						switch (unwrapMutRefInner(subj).kind) {
							case EIdent(n) if (n == name): true;
							case _: false;
						}
					case _: false;
				}
			case ECall(_, args):
				for (a in args) if (exprPassesMutRef(a, name)) return true;
				false;
			case EExt(REPathCall(_, args)):
				for (a in args) if (exprPassesMutRef(a, name)) return true;
				false;
			case EBlockExpr(bs, tail):
				for (s in bs) if (stmtMutatesLocalOrPassesMut(s, name)) return true;
				tail != null && exprPassesMutRef(tail, name);
			case EExt(REBlockUnit(bs)):
				for (s in bs) if (stmtMutatesLocalOrPassesMut(s, name)) return true;
				false;
			case EExt(REMatchArm(_, arms)):
				for (a in arms) if (exprPassesMutRef(a.value, name)) return true;
				false;
			case EExt(REStructEnumMatch(_, arms)):
				for (a in arms) if (exprPassesMutRef(a.value, name)) return true;
				false;
			case _: false;
		};
	}

	function stmtMutatesContainerOrField(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SAssign({kind: EIndex(recv, _) | EField(recv, _)}, _, _, _) if (switch (unwrapContainerRecv(recv).kind) { case EIdent(n): n == name; case _: false; }): true;
			case SExt(RSMutAssign({kind: EIndex(recv, _) | EField(recv, _)}, _)) if (switch (unwrapContainerRecv(recv).kind) { case EIdent(n): n == name; case _: false; }): true;
			case SExpr(e, _): exprMutatesContainerOrField(e, name);
			case SIf(_, tb, eb, _):
				for (bs in tb) if (stmtMutatesContainerOrField(bs, name)) return true;
				if (eb != null) for (bs in eb) if (stmtMutatesContainerOrField(bs, name)) return true;
				false;
			case SWhile(_, b, _):
				for (bs in b) if (stmtMutatesContainerOrField(bs, name)) return true;
				false;
			case SForRange(_, _, _, _, b, _):
				for (bs in b) if (stmtMutatesContainerOrField(bs, name)) return true;
				false;
			case SForIter(_, _, b, _):
				for (bs in b) if (stmtMutatesContainerOrField(bs, name)) return true;
				false;
			case SBlock(bs, _):
				for (x in bs) if (stmtMutatesContainerOrField(x, name)) return true;
				false;
			case SExt(RSLoop(bs)):
				for (x in bs) if (stmtMutatesContainerOrField(x, name)) return true;
				false;
			case SExt(RSMatchArmBlock(_, _, bs)):
				for (x in bs) if (stmtMutatesContainerOrField(x, name)) return true;
				false;
			case SSwitch(_, arms, defArm, _):
				for (a in arms) {
					for (x in a.body) if (stmtMutatesContainerOrField(x, name)) return true;
				}
				if (defArm != null) {
					for (x in defArm) if (stmtMutatesContainerOrField(x, name)) return true;
				}
				false;
			case _: false;
		};
	}

	function unwrapContainerRecv(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EField(inner, _) | ECast(inner, _, _): unwrapContainerRecv(inner);
			case _: e;
		};
	}

	function exprMutatesContainerOrField(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, mName), args):
				if (mName == "push" || mName == "push_str" || mName == "pop" || mName == "insert" || mName == "remove" || mName == "clear" || mName == "extend" || mName == "append" || mName == "swap" || mName == "swap_remove" || mName == "resize_with" || mName == "resize" || mName == "truncate" || mName == "retain" || mName == "sort" || mName == "sort_by" || mName == "sort_unstable" || mName == "reverse" || mName == "dedup" || mName == "drain") {
					switch (unwrapContainerRecv(recv).kind) {
						case EIdent(n) if (n == name): return true;
						case _:
					}
				}
				for (a in args) if (exprPassesMutRef(a, name)) return true;
				false;
			case ECall(_, args):
				for (a in args) if (exprPassesMutRef(a, name)) return true;
				false;
			case EExt(REPathCall(_, args)):
				for (a in args) if (exprPassesMutRef(a, name)) return true;
				false;
			case EBlockExpr(bs, tail):
				for (s in bs) if (stmtMutatesContainerOrField(s, name)) return true;
				tail != null && exprMutatesContainerOrField(tail, name);
			case EExt(REBlockUnit(bs)):
				for (s in bs) if (stmtMutatesContainerOrField(s, name)) return true;
				false;
			case EExt(REMatchArm(_, arms)):
				for (a in arms) if (exprMutatesContainerOrField(a.value, name)) return true;
				false;
			case EExt(REIfExpr(_, t, f)):
				exprMutatesContainerOrField(t, name) || (f != null && exprMutatesContainerOrField(f, name));
			case ECond(_, t, f):
				exprMutatesContainerOrField(t, name) || exprMutatesContainerOrField(f, name);
			case EExt(REStructEnumMatch(_, arms)):
				for (a in arms) if (exprMutatesContainerOrField(a.value, name)) return true;
				false;
			case _: false;
		};
	}

	function extractVecStructLitLocalClones(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Null<Array<{arrName:String, elemIdx:Int, fieldName:String, localName:String, localTy:TType<RustTyExt>}>> {
		return switch (s) {
			case SLocal(arrName, _, _, init, _) if (init != null):
				var elems:Null<Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>> = switch (init.kind) {
					case EExt(REVecMacro(es)): es;
					case EArrayLit(es): es;
					case _: null;
				};
				if (elems == null || elems.length == 0) return null;
				var found:Array<{arrName:String, elemIdx:Int, fieldName:String, localName:String, localTy:TType<RustTyExt>}> = [];
				var ei = 0;
				while (ei < elems.length) {
					switch (elems[ei].kind) {
						case EExt(REStructLit(_, fields, _)):
							for (f in fields) {
								switch (f.value.kind) {
									case EExt(REClone({kind: EIdent(ln), ty: lty})) if (ln != arrName && isConcreteNamedStruct(lty) != null):
										found.push({arrName: arrName, elemIdx: ei, fieldName: f.name, localName: ln, localTy: lty});
									case _:
								}
							}
						case _:
					}
					ei = ei + 1;
				}
				found.length > 0 ? found : null;
			case _: null;
		};
	}

	function appendStmtToExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(REBlockUnit(bs)):
				var nb = bs.copy();
				nb.push(stmt);
				CoreAst.mkExpr(EExt(REBlockUnit(nb)), e.ty, e.span);
			case EBlockExpr(bs, tail):
				var nb = bs.copy();
				if (tail != null) nb.push(SExpr(tail, tail.span));
				nb.push(stmt);
				CoreAst.mkExpr(EExt(REBlockUnit(nb)), e.ty, e.span);
			case _:
				CoreAst.mkExpr(EExt(REBlockUnit([SExpr(e, e.span), stmt])), e.ty, e.span);
		};
	}
}

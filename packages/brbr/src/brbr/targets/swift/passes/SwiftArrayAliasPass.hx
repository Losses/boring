package brbr.targets.swift.passes;

import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;

private typedef IdHelper = {
	cls:String,
	method:String,
	isStatic:Bool,
	paramName:String,
	elemTy:TType<SwiftTyExt>,
	origArrTy:TType<SwiftTyExt>,
	vis:TVisibility,
	span:bir.IrAst.IrSpan
}

private typedef CtorFieldLink = {
	cls:String,
	paramIdx:Int,
	paramName:String,
	fieldName:String,
	elemTy:TType<SwiftTyExt>,
	origArrTy:TType<SwiftTyExt>
}

private typedef PromotedLocalInfo = {
	elemTy:TType<SwiftTyExt>,
	origArrTy:TType<SwiftTyExt>
}

/**
 * Promotes local Haxe `Array<T>` / `ReadOnlyArray<T>` bindings that are both
 * mutated and aliased (via local copy, identity-returning helper, class field
 * assignment, or class constructor storage) to `BoringArray<T>` reference
 * storage while keeping external `[T]` API signatures intact.
 */
class SwiftArrayAliasPass {
	static function boringArrayTy(elemTy:TType<SwiftTyExt>):TType<SwiftTyExt> {
		return TTyNamed("BoringArray", "BoringArray", [elemTy]);
	}

	static function isMutatingMethod(name:String):Bool {
		return name == "append" || name == "push" || name == "insert" || name == "remove"
			|| name == "pop" || name == "shift" || name == "unshift" || name == "reverse" || name == "sort";
	}

	static function extractArrayElem(ty:TType<SwiftTyExt>):Null<TType<SwiftTyExt>> {
		return switch (ty) {
			case TTyArray(et, _): et;
			case _: null;
		};
	}

	static function extractClassName(ty:TType<SwiftTyExt>):Null<String> {
		return switch (ty) {
			case TTyNamed(_, localName, _): localName;
			case _: null;
		};
	}

	static function unwrapClass(decl:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Null<TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		return switch (decl) {
			case DClass(cls) if (!cls.isValueType && cls.ctor != null): cls;
			case DExt(SDAccessControl(_, inner)): unwrapClass(inner);
			case _: null;
		};
	}

	static function isIdentityArrayFunc(fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Null<{paramName:String, elemTy:TType<SwiftTyExt>, origArrTy:TType<SwiftTyExt>}> {
		if (fn.params.length != 1) return null;
		var p = fn.params[0];
		var pElem = extractArrayElem(p.ty);
		var rElem = extractArrayElem(fn.retType);
		if (pElem == null || rElem == null) return null;
		if (fn.body == null || fn.body.length != 1) return null;
		return switch (fn.body[0]) {
			case SReturn(rv, _) if (rv != null):
				switch (rv.kind) {
					case EIdent(n) if (n == p.name):
						{paramName: p.name, elemTy: pElem, origArrTy: p.ty};
					case _: null;
				}
			case _: null;
		};
	}

	static function collectCtorLinks(
		cls:TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Array<CtorFieldLink> {
		var out:Array<CtorFieldLink> = [];
		if (cls.ctor == null || cls.ctor.body == null) return out;
		for (st in cls.ctor.body) {
			switch (st) {
				case SAssign(target, null, val, _):
					switch (target.kind) {
						case EField(recv, fname):
							switch (recv.kind) {
								case EIdent("self"):
									switch (val.kind) {
										case EIdent(pname):
											for (pi in 0...cls.ctor.params.length) {
												var cp = cls.ctor.params[pi];
												var et = extractArrayElem(cp.ty);
												if (cp.name == pname && et != null) {
													out.push({
														cls: cls.name,
														paramIdx: pi,
														paramName: pname,
														fieldName: fname,
														elemTy: et,
														origArrTy: cp.ty
													});
												}
											}
										case _:
									}
								case _:
							}
						case _:
					}
				case _:
			}
		}
		return out;
	}

	static function isMutatedInExpr(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, name:String):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EExt(SEInOut(inner)):
				switch (inner.kind) {
					case EIdent(n) if (n == name): true;
					case _: isMutatedInExpr(inner, name);
				}
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, mname):
						var recvHit = switch (recv.kind) {
							case EIdent(n) if (n == name && isMutatingMethod(mname)): true;
							case _: isMutatedInExpr(recv, name);
						};
						recvHit;
					case TCTClosure(callee): isMutatedInExpr(callee, name);
					case _: false;
				};
				if (!hit) {
					for (a in args) {
						if (isMutatedInExpr(a, name)) { hit = true; break; }
					}
				}
				hit;
			case EExt(SELabeledCall(callee, args)):
				var hit = switch (callee) {
					case TCTMethod(recv, mname):
						switch (recv.kind) {
							case EIdent(n) if (n == name && isMutatingMethod(mname)): true;
							case _: isMutatedInExpr(recv, name);
						}
					case TCTClosure(cl): isMutatedInExpr(cl, name);
					case _: false;
				};
				if (!hit) {
					for (a in args) {
						if (isMutatedInExpr(a.value, name)) { hit = true; break; }
					}
				}
				hit;
			case EField(recv, _): isMutatedInExpr(recv, name);
			case EIndex(recv, idx): isMutatedInExpr(recv, name) || isMutatedInExpr(idx, name);
			case EBinary(_, l, r): isMutatedInExpr(l, name) || isMutatedInExpr(r, name);
			case EUnary(_, inner): isMutatedInExpr(inner, name);
			case ECond(c, t, f): isMutatedInExpr(c, name) || isMutatedInExpr(t, name) || isMutatedInExpr(f, name);
			case EExt(SENilCoalesce(l, r)): isMutatedInExpr(l, name) || isMutatedInExpr(r, name);
			case EExt(SEForceUnwrap(inner)) | EExt(SETryExpr(_, inner)) | EExt(SEIsCheck(inner, _)): isMutatedInExpr(inner, name);
			case EExt(SEOptionalChain(recv, _)): isMutatedInExpr(recv, name);
			case EExt(SEStringInterp(_, exprs)):
				var hit = false;
				for (ex in exprs) if (isMutatedInExpr(ex, name)) { hit = true; break; }
				hit;
			case EArrayLit(elems) | ETupleLit(elems):
				var hit = false;
				for (ex in elems) if (isMutatedInExpr(ex, name)) { hit = true; break; }
				hit;
			case ECast(inner, _, _): isMutatedInExpr(inner, name);
			case _: false;
		};
	}

	static function isMutatedInStmts(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		for (st in stmts) {
			switch (st) {
				case SLocal(_, _, _, init, _):
					if (init != null && isMutatedInExpr(init, name)) return true;
				case SAssign(target, _, val, _):
					switch (target.kind) {
						case EIndex(recv, idx):
							switch (recv.kind) {
								case EIdent(n) if (n == name): return true;
								case _:
							}
							if (isMutatedInExpr(recv, name) || isMutatedInExpr(idx, name)) return true;
						case _:
							if (isMutatedInExpr(target, name)) return true;
					}
					if (isMutatedInExpr(val, name)) return true;
				case SExpr(e, _):
					if (isMutatedInExpr(e, name)) return true;
				case SReturn(e, _):
					if (e != null && isMutatedInExpr(e, name)) return true;
				case SIf(cond, tb, eb, _):
					if (isMutatedInExpr(cond, name) || isMutatedInStmts(tb, name)) return true;
					if (eb != null && isMutatedInStmts(eb, name)) return true;
				case SWhile(cond, body, _):
					if (isMutatedInExpr(cond, name) || isMutatedInStmts(body, name)) return true;
				case SDoWhile(body, cond, _):
					if (isMutatedInExpr(cond, name) || isMutatedInStmts(body, name)) return true;
				case SSwitch(subj, arms, def, _):
					if (isMutatedInExpr(subj, name)) return true;
					for (a in arms) if (isMutatedInStmts(a.body, name)) return true;
					if (def != null && isMutatedInStmts(def, name)) return true;
				case SBlock(body, _):
					if (isMutatedInStmts(body, name)) return true;
				case _:
			}
		}
		return false;
	}

	static function matchIdentityCall(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		idHelpers:Array<IdHelper>,
		currentCls:String
	):Null<{helper:IdHelper, argName:String}> {
		return switch (e.kind) {
			case ECall(target, args) if (args.length == 1):
				var argName = switch (args[0].kind) {
					case EIdent(n): n;
					case _: null;
				};
				if (argName == null) return null;
				switch (target) {
					case TCTStaticMethod(tn, mn):
						for (h in idHelpers) {
							if (h.isStatic && h.cls == tn && h.method == mn) return {helper: h, argName: argName};
						}
						null;
					case TCTFreeFunc(mn, _):
						for (h in idHelpers) {
							if (h.isStatic && h.cls == currentCls && h.method == mn) return {helper: h, argName: argName};
						}
						null;
					case _: null;
				}
			case _: null;
		};
	}

	static function fieldKey(cls:String, field:String):String {
		return cls + "::" + field;
	}

	static function extractArrayElemAny(ty:TType<SwiftTyExt>):Null<{elemTy:TType<SwiftTyExt>, isNullable:Bool}> {
		return switch (ty) {
			case TTyArray(et, _): {elemTy: et, isNullable: false};
			case TTyNullable(TTyArray(et, _)): {elemTy: et, isNullable: true};
			case _: null;
		};
	}

	static function isClassArrayField(
		classes:Map<String, TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		clsName:String,
		fieldName:String
	):Null<{elemTy:TType<SwiftTyExt>, origArrTy:TType<SwiftTyExt>, isNullable:Bool}> {
		var cls = classes.get(clsName);
		if (cls == null) return null;
		for (f in cls.fields) {
			if (!f.isStatic && f.name == fieldName) {
				var info = extractArrayElemAny(f.ty);
				if (info != null) return {elemTy: info.elemTy, origArrTy: f.ty, isNullable: info.isNullable};
			}
		}
		return null;
	}

	static function rewriteExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		promoted:Map<String, PromotedLocalInfo>,
		idHelpers:Array<IdHelper>,
		usedHelpers:Map<String, IdHelper>,
		promotedFields:Map<String, {cls:String, field:String, elemTy:TType<SwiftTyExt>, origArrTy:TType<SwiftTyExt>}>,
		ctorLinksByCls:Map<String, Array<CtorFieldLink>>,
		currentCls:String,
		keepRawIdent:Bool
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (e == null) return null;
		var info = switch (e.kind) {
			case EIdent(n): promoted.get(n);
			case _: null;
		};
		if (info != null) {
			if (keepRawIdent) {
				return e;
			}
			return CoreAst.mkExpr(EField(CoreAst.mkExpr(e.kind, boringArrayTy(info.elemTy), e.span), "items"), info.origArrTy, e.span);
		}
		var newKind = switch (e.kind) {
			case EExt(SEInOut(inner)):
				switch (inner.kind) {
					case EIdent(n) if (promoted.exists(n)):
						var pi = promoted.get(n);
						var itemsExpr = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent(n), boringArrayTy(pi.elemTy), inner.span), "items"), pi.origArrTy, inner.span);
						EExt(SEInOut(itemsExpr));
					case _:
						EExt(SEInOut(rewriteExpr(inner, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)));
				}
			case ECall(target, args):
				var newTarget = target;
				var keepArgsRaw = false;
				switch (target) {
					case TCTMethod(recv, mname):
						var recvIsPromoted = switch (recv.kind) {
							case EIdent(n): promoted.exists(n);
							case _: false;
						};
						newTarget = TCTMethod(
							rewriteExpr(recv, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, recvIsPromoted),
							mname
						);
					case TCTClosure(callee):
						newTarget = TCTClosure(rewriteExpr(callee, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false));
					case TCTNew(tn, _):
						var links = ctorLinksByCls.get(tn);
						if (links != null) {
							var newArgs = [for (ai in 0...args.length) {
								var raw = false;
								for (lk in links) {
									if (lk.paramIdx == ai && promotedFields.exists(fieldKey(tn, lk.fieldName))) {
										raw = true;
										break;
									}
								}
								rewriteExpr(args[ai], promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, raw);
							}];
							return CoreAst.mkExpr(ECall(target, newArgs), e.ty, e.span);
						}
					case TCTStaticMethod(tn, mn):
						for (h in idHelpers) {
							if (h.isStatic && h.cls == tn && h.method == mn && args.length == 1) {
								switch (args[0].kind) {
									case EIdent(an) if (promoted.exists(an)):
										keepArgsRaw = true;
										usedHelpers.set(h.cls + "::" + h.method, h);
									case _:
								}
							}
						}
					case TCTFreeFunc(mn, _):
						for (h in idHelpers) {
							if (h.isStatic && h.cls == currentCls && h.method == mn && args.length == 1) {
								switch (args[0].kind) {
									case EIdent(an) if (promoted.exists(an)):
										keepArgsRaw = true;
										usedHelpers.set(h.cls + "::" + h.method, h);
									case _:
								}
							}
						}
				}
				var newArgs = [for (a in args) rewriteExpr(a, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, keepArgsRaw)];
				ECall(newTarget, newArgs);
			case EExt(SELabeledCall(callee, args)):
				var newCallee = switch (callee) {
					case TCTMethod(recv, mname):
						var recvIsPromoted = switch (recv.kind) {
							case EIdent(n): promoted.exists(n);
							case _: false;
						};
						TCTMethod(
							rewriteExpr(recv, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, recvIsPromoted),
							mname
						);
					case TCTClosure(cl):
						TCTClosure(rewriteExpr(cl, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false));
					case _: callee;
				};
				var newArgs = [for (a in args) {
					label: a.label,
					value: rewriteExpr(a.value, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)
				}];
				EExt(SELabeledCall(newCallee, newArgs));
			case EField(recv, fname):
				var keepRecv = (fname == "count" || fname == "length" || fname == "isEmpty" || fname == "first" || fname == "last");
				EField(rewriteExpr(recv, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, keepRecv), fname);
			case EIndex(recv, idx):
				EIndex(
					rewriteExpr(recv, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, true),
					rewriteExpr(idx, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)
				);
			case EBinary(op, l, r):
				EBinary(op,
					rewriteExpr(l, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
					rewriteExpr(r, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false));
			case EUnary(op, inner):
				EUnary(op, rewriteExpr(inner, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false));
			case ECond(c, t, f):
				ECond(
					rewriteExpr(c, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
					rewriteExpr(t, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
					rewriteExpr(f, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)
				);
			case EExt(SENilCoalesce(l, r)):
				EExt(SENilCoalesce(
					rewriteExpr(l, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
					rewriteExpr(r, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)
				));
			case EExt(SEForceUnwrap(inner)):
				EExt(SEForceUnwrap(rewriteExpr(inner, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)));
			case EExt(SETryExpr(k, inner)):
				EExt(SETryExpr(k, rewriteExpr(inner, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)));
			case EExt(SEIsCheck(inner, ty)):
				EExt(SEIsCheck(rewriteExpr(inner, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false), ty));
			case EExt(SEOptionalChain(recv, m)):
				EExt(SEOptionalChain(rewriteExpr(recv, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false), m));
			case EExt(SEStringInterp(parts, exprs)):
				EExt(SEStringInterp(parts, [for (ex in exprs) rewriteExpr(ex, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)]));
			case EArrayLit(elems):
				EArrayLit([for (ex in elems) rewriteExpr(ex, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)]);
			case ETupleLit(elems):
				ETupleLit([for (ex in elems) rewriteExpr(ex, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)]);
			case ERecordLit(typeName, fields):
				ERecordLit(typeName, [for (f in fields) {name: f.name, value: rewriteExpr(f.value, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false)}]);
			case ECast(inner, ty, ck):
				ECast(rewriteExpr(inner, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false), ty, ck);
			case _: e.kind;
		};
		return CoreAst.mkExpr(newKind, e.ty, e.span);
	}

	static function rewriteStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		promoted:Map<String, PromotedLocalInfo>,
		directSources:Map<String, Bool>,
		idHelpers:Array<IdHelper>,
		usedHelpers:Map<String, IdHelper>,
		promotedFields:Map<String, {cls:String, field:String, elemTy:TType<SwiftTyExt>, origArrTy:TType<SwiftTyExt>}>,
		ctorLinksByCls:Map<String, Array<CtorFieldLink>>,
		currentCls:String
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		for (st in stmts) {
			switch (st) {
				case SLocal(name, ty, mut, init, sp):
					if (promoted.exists(name) && init != null) {
						var pi = promoted.get(name);
						var newTy = boringArrayTy(pi.elemTy);
						if (directSources.exists(name)) {
							var newInit = rewriteExpr(init, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false);
							var wrapped = CoreAst.mkExpr(ECall(TCTNew("BoringArray", []), [newInit]), newTy, init.span);
							out.push(SLocal(name, newTy, TMLet, wrapped, sp));
						} else {
							var newInit = rewriteExpr(init, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, true);
							out.push(SLocal(name, newTy, TMLet, newInit, sp));
						}
					} else {
						var newInit = init == null ? null : rewriteExpr(init, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false);
						out.push(SLocal(name, ty, mut, newInit, sp));
					}
				case SAssign(target, op, val, sp):
					// Check promoted class field assignment: holder.values = mutable -> holder.__set_values(mutable)
					if (op == null) {
						switch (target.kind) {
							case EField(recv, fname):
								var recvCls = extractClassName(recv.ty);
								var valName = switch (val.kind) { case EIdent(n): n; case _: null; };
								if (recvCls != null && valName != null && promoted.exists(valName) && promotedFields.exists(fieldKey(recvCls, fname))) {
									var call = CoreAst.mkExpr(
										ECall(TCTMethod(recv, "__set_" + fname), [CoreAst.mkExpr(EIdent(valName), boringArrayTy(promoted.get(valName).elemTy), val.span)]),
										CoreAst.voidType(),
										sp
									);
									out.push(SExpr(call, sp));
									continue;
								}
							case EIndex(recv, idx):
								var rName = switch (recv.kind) { case EIdent(n): n; case _: null; };
								if (rName != null && promoted.exists(rName)) {
									var pi = promoted.get(rName);
									var itemsExpr = CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent(rName), boringArrayTy(pi.elemTy), recv.span), "items"), pi.origArrTy, recv.span);
									var newIdx = rewriteExpr(idx, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false);
									var newVal = rewriteExpr(val, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false);
									out.push(SAssign(CoreAst.mkExpr(EIndex(itemsExpr, newIdx), target.ty, target.span), null, newVal, sp));
									continue;
								}
							case _:
						}
					}
					out.push(SAssign(
						rewriteExpr(target, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
						op,
						rewriteExpr(val, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
						sp
					));
				case SExpr(e, sp):
					out.push(SExpr(rewriteExpr(e, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false), sp));
				case SReturn(e, sp):
					out.push(SReturn(e == null ? null : rewriteExpr(e, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false), sp));
				case SIf(cond, tb, eb, sp):
					out.push(SIf(
						rewriteExpr(cond, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
						rewriteStmts(tb, promoted, directSources, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls),
						eb == null ? null : rewriteStmts(eb, promoted, directSources, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls),
						sp
					));
				case SWhile(cond, body, sp):
					out.push(SWhile(
						rewriteExpr(cond, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
						rewriteStmts(body, promoted, directSources, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls),
						sp
					));
				case SDoWhile(body, cond, sp):
					out.push(SDoWhile(
						rewriteStmts(body, promoted, directSources, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls),
						rewriteExpr(cond, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
						sp
					));
				case SSwitch(subj, arms, def, sp):
					var newArms = [for (a in arms) {
						pattern: a.pattern,
						guard: a.guard == null ? null : rewriteExpr(a.guard, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
						body: rewriteStmts(a.body, promoted, directSources, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls)
					}];
					var newDef = def == null ? null : rewriteStmts(def, promoted, directSources, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls);
					out.push(SSwitch(
						rewriteExpr(subj, promoted, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls, false),
						newArms,
						newDef,
						sp
					));
				case SBlock(body, sp):
					out.push(SBlock(rewriteStmts(body, promoted, directSources, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls), sp));
				case _:
					out.push(st);
			}
		}
		return out;
	}

	static function processFunc(
		fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		currentCls:String,
		classes:Map<String, TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		idHelpers:Array<IdHelper>,
		usedHelpers:Map<String, IdHelper>,
		promotedFields:Map<String, {cls:String, field:String, elemTy:TType<SwiftTyExt>, origArrTy:TType<SwiftTyExt>}>,
		ctorLinksByCls:Map<String, Array<CtorFieldLink>>
	):Void {
		if (fn.body == null || fn.body.length == 0) return;
		var locals = new Map<String, PromotedLocalInfo>();
		for (st in fn.body) {
			switch (st) {
				case SLocal(name, ty, _, init, _) if (init != null):
					var et = extractArrayElem(ty);
					if (et != null) {
						locals.set(name, {elemTy: et, origArrTy: ty});
					}
				case _:
			}
		}
		if (!locals.keys().hasNext()) return;

		var promoted = new Map<String, PromotedLocalInfo>();
		var directSources = new Map<String, Bool>();

		// Step 1: Identify mutated locals that are aliased locally, returned via identity helper,
		// passed to a class ctor storing the array, or assigned to a class array field.
		for (st in fn.body) {
			switch (st) {
				case SLocal(vName, vTy, _, init, _) if (init != null && extractArrayElem(vTy) != null):
					var srcName:Null<String> = switch (init.kind) {
						case EIdent(n) if (locals.exists(n)): n;
						case _:
							var idm = matchIdentityCall(init, idHelpers, currentCls);
							if (idm != null && locals.exists(idm.argName)) idm.argName else null;
					};
					if (srcName != null && isMutatedInStmts(fn.body, srcName)) {
						var srcInfo = locals.get(srcName);
						promoted.set(srcName, srcInfo);
						directSources.set(srcName, true);
						promoted.set(vName, locals.get(vName));
					}
				case SAssign(target, null, val, _):
					switch (target.kind) {
						case EField(recv, fname):
							var recvCls = extractClassName(recv.ty);
							var valName = switch (val.kind) { case EIdent(n): n; case _: null; };
							if (recvCls != null && valName != null && locals.exists(valName) && isMutatedInStmts(fn.body, valName)) {
								var af = isClassArrayField(classes, recvCls, fname);
								if (af != null) {
									promoted.set(valName, locals.get(valName));
									directSources.set(valName, true);
									promotedFields.set(fieldKey(recvCls, fname), {cls: recvCls, field: fname, elemTy: af.elemTy, origArrTy: af.origArrTy});
								}
							}
						case _:
					}
				case _:
			}
			// Check ctor calls inside SLocal initializers or SExpr
			var ctorInit:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = switch (st) {
				case SLocal(_, _, _, init, _): init;
				case SExpr(e, _): e;
				case _: null;
			};
			if (ctorInit != null) {
				switch (ctorInit.kind) {
					case ECall(TCTNew(tn, _), args):
						var links = ctorLinksByCls.get(tn);
						if (links != null) {
							for (lk in links) {
								if (lk.paramIdx < args.length) {
									switch (args[lk.paramIdx].kind) {
										case EIdent(an) if (locals.exists(an) && isMutatedInStmts(fn.body, an)):
											promoted.set(an, locals.get(an));
											directSources.set(an, true);
											promotedFields.set(fieldKey(tn, lk.fieldName), {cls: tn, field: lk.fieldName, elemTy: lk.elemTy, origArrTy: lk.origArrTy});
										case _:
									}
								}
							}
						}
					case _:
				}
			}
		}

		if (!promoted.keys().hasNext()) return;
		fn.body = rewriteStmts(fn.body, promoted, directSources, idHelpers, usedHelpers, promotedFields, ctorLinksByCls, currentCls);
	}

	static function rewriteSelfFieldToBackingExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		fieldName:String,
		backingName:String,
		baTy:TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (e == null) return null;
		var rw = (x) -> rewriteSelfFieldToBackingExpr(x, fieldName, backingName, baTy);
		return switch (e.kind) {
			case EField(recv, fname) if (fname == fieldName && switch (recv.kind) { case EIdent("self"): true; case _: false; }):
				CoreAst.mkExpr(EField(recv, backingName), baTy, e.span);
			case ECall(target, args):
				var nTarget = switch (target) {
					case TCTMethod(recv, mn): TCTMethod(rw(recv), mn);
					case TCTClosure(cl): TCTClosure(rw(cl));
					case _: target;
				};
				CoreAst.mkExpr(ECall(nTarget, [for (a in args) rw(a)]), e.ty, e.span);
			case EExt(SELabeledCall(callee, args)):
				var nCallee = switch (callee) {
					case TCTMethod(recv, mn): TCTMethod(rw(recv), mn);
					case TCTClosure(cl): TCTClosure(rw(cl));
					case _: callee;
				};
				CoreAst.mkExpr(EExt(SELabeledCall(nCallee, [for (a in args) {label: a.label, value: rw(a.value)}])), e.ty, e.span);
			case EField(recv, fn): CoreAst.mkExpr(EField(rw(recv), fn), e.ty, e.span);
			case EIndex(recv, idx): CoreAst.mkExpr(EIndex(rw(recv), rw(idx)), e.ty, e.span);
			case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, rw(l), rw(r)), e.ty, e.span);
			case EUnary(op, inner): CoreAst.mkExpr(EUnary(op, rw(inner)), e.ty, e.span);
			case ECond(c, t, f): CoreAst.mkExpr(ECond(rw(c), rw(t), rw(f)), e.ty, e.span);
			case ECast(inner, ty, ck): CoreAst.mkExpr(ECast(rw(inner), ty, ck), e.ty, e.span);
			case EExt(SEInOut(inner)): CoreAst.mkExpr(EExt(SEInOut(rw(inner))), e.ty, e.span);
			case EExt(SEForceUnwrap(inner)): CoreAst.mkExpr(EExt(SEForceUnwrap(rw(inner))), e.ty, e.span);
			case EExt(SENilCoalesce(l, r)): CoreAst.mkExpr(EExt(SENilCoalesce(rw(l), rw(r))), e.ty, e.span);
			case EExt(SETryExpr(k, inner)): CoreAst.mkExpr(EExt(SETryExpr(k, rw(inner))), e.ty, e.span);
			case EExt(SEIsCheck(inner, ty)): CoreAst.mkExpr(EExt(SEIsCheck(rw(inner), ty)), e.ty, e.span);
			case EExt(SEOptionalChain(recv, op)): CoreAst.mkExpr(EExt(SEOptionalChain(rw(recv), op)), e.ty, e.span);
			case EArrayLit(es): CoreAst.mkExpr(EArrayLit([for (x in es) rw(x)]), e.ty, e.span);
			case ETupleLit(es): CoreAst.mkExpr(ETupleLit([for (x in es) rw(x)]), e.ty, e.span);
			case ERecordLit(typeName, fields): CoreAst.mkExpr(ERecordLit(typeName, [for (f in fields) {name: f.name, value: rw(f.value)}]), e.ty, e.span);
			case _: e;
		};
	}

	static function rewriteSelfFieldToBackingStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		fieldName:String,
		backingName:String,
		baTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var rw = (x) -> rewriteSelfFieldToBackingExpr(x, fieldName, backingName, baTy);
		var rws = (ss) -> rewriteSelfFieldToBackingStmts(ss, fieldName, backingName, baTy);
		var out:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		for (st in stmts) {
			out.push(switch (st) {
				case SLocal(n, ty, m, init, sp): SLocal(n, ty, m, init == null ? null : rw(init), sp);
				case SAssign(t, op, v, sp): SAssign(rw(t), op, rw(v), sp);
				case SExpr(e, sp): SExpr(rw(e), sp);
				case SReturn(e, sp): SReturn(e == null ? null : rw(e), sp);
				case SIf(c, tb, eb, sp): SIf(rw(c), rws(tb), eb == null ? null : rws(eb), sp);
				case SWhile(c, b, sp): SWhile(rw(c), rws(b), sp);
				case SDoWhile(b, c, sp): SDoWhile(rws(b), rw(c), sp);
				case SForIter(n, it, b, sp): SForIter(n, rw(it), rws(b), sp);
				case SForRange(n, s, e, inc, b, sp): SForRange(n, rw(s), rw(e), inc, rws(b), sp);
				case SBlock(b, sp): SBlock(rws(b), sp);
				case _: st;
			});
		}
		return out;
	}

	static function applyPromotedField(
		cls:TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		fieldName:String,
		elemTy:TType<SwiftTyExt>,
		origArrTy:TType<SwiftTyExt>
	):Void {
		var isNullable = switch (origArrTy) { case TTyNullable(_): true; case _: false; };
		var innerArrTy = switch (origArrTy) { case TTyNullable(inner): inner; case _: origArrTy; };
		var backingName = "_" + fieldName;
		var baTy = isNullable ? TTyNullable(boringArrayTy(elemTy)) : boringArrayTy(elemTy);
		var origField:Null<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = null;
		for (f in cls.fields) {
			if (!f.isStatic && f.name == fieldName) {
				origField = f;
				break;
			}
		}
		if (origField == null) return;
		var sp = origField.span;

		// Add private backing field `_field: BoringArray<T>` (or `BoringArray<T>?`)
		cls.fields.push({
			name: backingName,
			ty: baTy,
			visibility: TVPrivate,
			mutability: TMVar,
			isStatic: false,
			init: null,
			span: sp
		});

		var selfExpr = CoreAst.mkExpr(EIdent("self"), TTyNamed(cls.name, cls.name, []), sp);
		var backingExpr = CoreAst.mkExpr(EField(selfExpr, backingName), baTy, sp);
		var nonNullBacking = isNullable ? CoreAst.mkExpr(EExt(SEForceUnwrap(backingExpr)), boringArrayTy(elemTy), sp) : backingExpr;
		var itemsExpr = CoreAst.mkExpr(EField(nonNullBacking, "items"), innerArrTy, sp);

		// Add getter `get_field() -> [T]` (or `[T]?`)
		var getterBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = if (isNullable) {
			[SIf(
				CoreAst.mkExpr(EBinary(TBNotEq, backingExpr, CoreAst.mkExpr(ELit(TLNull), baTy, sp)), CoreAst.boolType(), sp),
				[SReturn(itemsExpr, sp)],
				[SReturn(CoreAst.mkExpr(ELit(TLNull), origArrTy, sp), sp)],
				sp
			)];
		} else {
			[SReturn(itemsExpr, sp)];
		};
		cls.methods.push({
			name: "get_" + fieldName,
			visibility: TVPrivate,
			typeParams: [],
			params: [],
			retType: origArrTy,
			body: getterBody,
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: sp
		});

		// Add setter `set_field(_ newValue: [T])` (or `[T]?`)
		var newValIdent = CoreAst.mkExpr(EIdent("newValue"), origArrTy, sp);
		var setterBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = if (isNullable) {
			[SIf(
				CoreAst.mkExpr(EBinary(TBNotEq, newValIdent, CoreAst.mkExpr(ELit(TLNull), origArrTy, sp)), CoreAst.boolType(), sp),
				[SAssign(backingExpr, null, CoreAst.mkExpr(ECall(TCTNew("BoringArray", []), [CoreAst.mkExpr(EExt(SEForceUnwrap(newValIdent)), innerArrTy, sp)]), boringArrayTy(elemTy), sp), sp)],
				[SAssign(backingExpr, null, CoreAst.mkExpr(ELit(TLNull), baTy, sp), sp)],
				sp
			)];
		} else {
			[SAssign(backingExpr, null, CoreAst.mkExpr(ECall(TCTNew("BoringArray", []), [newValIdent]), baTy, sp), sp)];
		};
		cls.methods.push({
			name: "set_" + fieldName,
			visibility: TVPrivate,
			typeParams: [],
			params: [{name: "newValue", label: null, ty: origArrTy, isMutable: false, isOptional: false, isInout: false, span: sp}],
			retType: CoreAst.voidType(),
			body: setterBody,
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: sp
		});

		// Add shared-reference setter `__set_field(_ value: BoringArray<T>)` matching field visibility
		cls.methods.push({
			name: "__set_" + fieldName,
			visibility: origField.visibility,
			typeParams: [],
			params: [{name: "value", label: null, ty: baTy, isMutable: false, isOptional: false, isInout: false, span: sp}],
			retType: CoreAst.voidType(),
			body: [SAssign(backingExpr, null, CoreAst.mkExpr(EIdent("value"), baTy, sp), sp)],
			isStatic: false,
			isAsync: false,
			isOverride: false,
			span: sp
		});

		// Rewrite ctor assignment `self.field = expr` -> `self._field = BoringArray(expr)` (or `nil` for nullable)
		// and add an internal BoringArray overload `internal init(_ p: BoringArray<T>)`
		if (cls.ctor != null && cls.ctor.body != null) {
			var newBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
			var altParams:Array<TParam<SwiftTyExt>> = [for (p in cls.ctor.params) {
				name: p.name, label: p.label, ty: p.ty, isMutable: p.isMutable, isOptional: p.isOptional, isInout: p.isInout, span: p.span
			}];
			var altBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
			var addedAlt = false;
			for (st in cls.ctor.body) {
				switch (st) {
					case SAssign(target, null, val, ssp):
						switch (target.kind) {
							case EField(recv, fname) if (fname == fieldName):
								switch (recv.kind) {
									case EIdent("self"):
										var isNullLit = switch (val.kind) { case ELit(TLNull): true; case _: false; };
										if (isNullable && isNullLit) {
											newBody.push(SAssign(backingExpr, null, val, ssp));
											altBody.push(SAssign(backingExpr, null, val, ssp));
											continue;
										}
										newBody.push(SAssign(
											backingExpr,
											null,
											CoreAst.mkExpr(ECall(TCTNew("BoringArray", []), [val]), baTy, val.span),
											ssp
										));
										switch (val.kind) {
											case EIdent(pn):
												for (pi in 0...altParams.length) {
													if (altParams[pi].name == pn) {
														altParams[pi].ty = baTy;
														addedAlt = true;
													}
												}
											case _:
										}
										altBody.push(SAssign(backingExpr, null, val, ssp));
										continue;
									case _:
								}
							case _:
						}
					case _:
				}
				newBody.push(st);
				altBody.push(st);
			}
			cls.ctor.body = rewriteSelfFieldToBackingStmts(newBody, fieldName, backingName, baTy);
			if (addedAlt) {
				cls.methods.push({
					name: "init",
					visibility: cls.ctor.visibility,
					typeParams: [],
					params: altParams,
					retType: CoreAst.voidType(),
					body: rewriteSelfFieldToBackingStmts(altBody, fieldName, backingName, baTy),
					isStatic: false,
					isAsync: false,
					isOverride: false,
					span: cls.ctor.span
				});
			}
		}
		// Rewrite local aliases `var x: [T]? = self.field` inside methods of this class
		// to share the same `BoringArray<T>?` reference box without copying.
		if (isNullable) {
			for (m in cls.methods) {
				if (m.body == null) continue;
				m.body = rewriteNullableFieldAliasLocalsInStmts(m.body, fieldName, backingName, baTy, boringArrayTy(elemTy), innerArrTy);
			}
		}
	}

	static function rewriteNullableFieldAliasLocalsInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		fieldName:String,
		backingName:String,
		nullBaTy:TType<SwiftTyExt>,
		baTy:TType<SwiftTyExt>,
		innerArrTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var aliasNames = new Map<String, Bool>();
		var out:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		for (st in stmts) {
			switch (st) {
				case SLocal(n, ty, mut, init, sp) if (init != null):
					var isMatch = switch (ty) {
						case TTyNullable(TTyArray(_, _)):
							switch (init.kind) {
								case EField(recv, fname) if (fname == fieldName):
									switch (recv.kind) { case EIdent("self"): true; case _: false; };
								case _: false;
							};
						case _: false;
					};
					if (isMatch) {
						aliasNames.set(n, true);
						var newInit = switch (init.kind) {
							case EField(recv, _): CoreAst.mkExpr(EField(recv, backingName), nullBaTy, init.span);
							case _: init;
						};
						out.push(SLocal(n, nullBaTy, mut, newInit, sp));
					} else {
						out.push(SLocal(n, ty, mut, rewriteNullableAliasExpr(init, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
					}
				case SAssign(t, op, v, sp):
					var skipWriteback = switch (t.kind) {
						case EField(recv, fname) if (fname == fieldName):
							var isSelf = switch (recv.kind) { case EIdent("self"): true; case _: false; };
							var isAliasUnwrap = switch (v.kind) {
								case EExt(SEForceUnwrap(inner)):
									switch (inner.kind) { case EIdent(an): aliasNames.exists(an); case _: false; };
								case EIdent(an): aliasNames.exists(an);
								case _: false;
							};
							isSelf && isAliasUnwrap;
						case _: false;
					};
					if (!skipWriteback) {
						out.push(SAssign(
							rewriteNullableAliasExpr(t, aliasNames, fieldName, backingName, baTy, innerArrTy),
							op,
							rewriteNullableAliasExpr(v, aliasNames, fieldName, backingName, baTy, innerArrTy),
							sp
						));
					}
				case SExpr(e, sp):
					out.push(SExpr(rewriteNullableAliasExpr(e, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
				case SReturn(e, sp):
					out.push(SReturn(e == null ? null : rewriteNullableAliasExpr(e, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
				case SIf(c, tb, eb, sp):
					var hasAlias = aliasNames.keys().hasNext();
					var newTb = hasAlias ? rewriteNullableAliasStmtsInner(tb, aliasNames, fieldName, backingName, baTy, innerArrTy) : rewriteNullableFieldAliasLocalsInStmts(tb, fieldName, backingName, nullBaTy, baTy, innerArrTy);
					var newEb = eb == null ? null : (hasAlias ? rewriteNullableAliasStmtsInner(eb, aliasNames, fieldName, backingName, baTy, innerArrTy) : rewriteNullableFieldAliasLocalsInStmts(eb, fieldName, backingName, nullBaTy, baTy, innerArrTy));
					out.push(SIf(rewriteNullableAliasExpr(c, aliasNames, fieldName, backingName, baTy, innerArrTy), newTb, newEb, sp));
				case SBlock(b, sp):
					var newB = aliasNames.keys().hasNext() ? rewriteNullableAliasStmtsInner(b, aliasNames, fieldName, backingName, baTy, innerArrTy) : rewriteNullableFieldAliasLocalsInStmts(b, fieldName, backingName, nullBaTy, baTy, innerArrTy);
					out.push(SBlock(newB, sp));
				case SWhile(c, b, sp):
					var newB = aliasNames.keys().hasNext() ? rewriteNullableAliasStmtsInner(b, aliasNames, fieldName, backingName, baTy, innerArrTy) : rewriteNullableFieldAliasLocalsInStmts(b, fieldName, backingName, nullBaTy, baTy, innerArrTy);
					out.push(SWhile(rewriteNullableAliasExpr(c, aliasNames, fieldName, backingName, baTy, innerArrTy), newB, sp));
				case SDoWhile(b, c, sp):
					var newB = aliasNames.keys().hasNext() ? rewriteNullableAliasStmtsInner(b, aliasNames, fieldName, backingName, baTy, innerArrTy) : rewriteNullableFieldAliasLocalsInStmts(b, fieldName, backingName, nullBaTy, baTy, innerArrTy);
					out.push(SDoWhile(newB, rewriteNullableAliasExpr(c, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
				case SSwitch(subj, arms, def, sp):
					var hasAlias = aliasNames.keys().hasNext();
					var newArms = [for (a in arms) {
						pattern: a.pattern,
						guard: a.guard == null ? null : rewriteNullableAliasExpr(a.guard, aliasNames, fieldName, backingName, baTy, innerArrTy),
						body: hasAlias ? rewriteNullableAliasStmtsInner(a.body, aliasNames, fieldName, backingName, baTy, innerArrTy) : rewriteNullableFieldAliasLocalsInStmts(a.body, fieldName, backingName, nullBaTy, baTy, innerArrTy)
					}];
					var newDef = def == null ? null : (hasAlias ? rewriteNullableAliasStmtsInner(def, aliasNames, fieldName, backingName, baTy, innerArrTy) : rewriteNullableFieldAliasLocalsInStmts(def, fieldName, backingName, nullBaTy, baTy, innerArrTy));
					out.push(SSwitch(rewriteNullableAliasExpr(subj, aliasNames, fieldName, backingName, baTy, innerArrTy), newArms, newDef, sp));
				case _:
					out.push(st);
			}
		}
		return out;
	}

	static function rewriteNullableAliasStmtsInner(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		aliasNames:Map<String, Bool>,
		fieldName:String,
		backingName:String,
		baTy:TType<SwiftTyExt>,
		innerArrTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (!aliasNames.keys().hasNext()) return stmts;
		var out:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		for (st in stmts) {
			switch (st) {
				case SLocal(n, ty, mut, init, sp):
					out.push(SLocal(n, ty, mut, init == null ? null : rewriteNullableAliasExpr(init, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
				case SAssign(t, op, v, sp):
					var skipWriteback = switch (t.kind) {
						case EField(recv, fname) if (fname == fieldName):
							var isSelf = switch (recv.kind) { case EIdent("self"): true; case _: false; };
							var isAliasUnwrap = switch (v.kind) {
								case EExt(SEForceUnwrap(inner)):
									switch (inner.kind) { case EIdent(an): aliasNames.exists(an); case _: false; };
								case EIdent(an): aliasNames.exists(an);
								case _: false;
							};
							isSelf && isAliasUnwrap;
						case _: false;
					};
					if (!skipWriteback) {
						out.push(SAssign(
							rewriteNullableAliasExpr(t, aliasNames, fieldName, backingName, baTy, innerArrTy),
							op,
							rewriteNullableAliasExpr(v, aliasNames, fieldName, backingName, baTy, innerArrTy),
							sp
						));
					}
				case SExpr(e, sp):
					out.push(SExpr(rewriteNullableAliasExpr(e, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
				case SReturn(e, sp):
					out.push(SReturn(e == null ? null : rewriteNullableAliasExpr(e, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
				case SIf(c, tb, eb, sp):
					var newTb = rewriteNullableAliasStmtsInner(tb, aliasNames, fieldName, backingName, baTy, innerArrTy);
					var newEb = eb == null ? null : rewriteNullableAliasStmtsInner(eb, aliasNames, fieldName, backingName, baTy, innerArrTy);
					out.push(SIf(rewriteNullableAliasExpr(c, aliasNames, fieldName, backingName, baTy, innerArrTy), newTb, newEb, sp));
				case SBlock(b, sp):
					out.push(SBlock(rewriteNullableAliasStmtsInner(b, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
				case SWhile(c, b, sp):
					out.push(SWhile(rewriteNullableAliasExpr(c, aliasNames, fieldName, backingName, baTy, innerArrTy), rewriteNullableAliasStmtsInner(b, aliasNames, fieldName, backingName, baTy, innerArrTy), sp));
				case _:
					out.push(st);
			}
		}
		return out;
	}

	static function rewriteNullableAliasExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		aliasNames:Map<String, Bool>,
		fieldName:String,
		backingName:String,
		baTy:TType<SwiftTyExt>,
		innerArrTy:TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (e == null || !aliasNames.keys().hasNext()) return e;
		var rw = (x) -> rewriteNullableAliasExpr(x, aliasNames, fieldName, backingName, baTy, innerArrTy);
		return switch (e.kind) {
			case ECall(target, args):
				var nTarget = switch (target) {
					case TCTMethod(recv, mn):
						var isAliasForce = switch (recv.kind) {
							case EExt(SEForceUnwrap(inner)):
								switch (inner.kind) { case EIdent(an): aliasNames.exists(an); case _: false; };
							case _: false;
						};
						if (isAliasForce && isMutatingMethod(mn)) {
							TCTMethod(CoreAst.mkExpr(EField(recv, "items"), innerArrTy, recv.span), mn);
						} else {
							TCTMethod(rw(recv), mn);
						}
					case TCTClosure(cl): TCTClosure(rw(cl));
					case _: target;
				};
				CoreAst.mkExpr(ECall(nTarget, [for (a in args) rw(a)]), e.ty, e.span);
			case EExt(SELabeledCall(callee, args)):
				var nCallee = switch (callee) {
					case TCTMethod(recv, mn): TCTMethod(rw(recv), mn);
					case TCTClosure(cl): TCTClosure(rw(cl));
					case _: callee;
				};
				CoreAst.mkExpr(EExt(SELabeledCall(nCallee, [for (a in args) {label: a.label, value: rw(a.value)}])), e.ty, e.span);
			case EField(recv, fn):
				var isAliasForce = switch (recv.kind) {
					case EExt(SEForceUnwrap(inner)):
						switch (inner.kind) { case EIdent(an): aliasNames.exists(an); case _: false; };
					case _: false;
				};
				if (isAliasForce && (fn == "count" || fn == "length" || fn == "isEmpty" || fn == "first" || fn == "last")) {
					e;
				} else {
					CoreAst.mkExpr(EField(rw(recv), fn), e.ty, e.span);
				}
			case EExt(SEForceUnwrap(inner)):
				var isAlias = switch (inner.kind) { case EIdent(an): aliasNames.exists(an); case _: false; };
				if (isAlias) {
					CoreAst.mkExpr(EField(e, "items"), innerArrTy, e.span);
				} else {
					CoreAst.mkExpr(EExt(SEForceUnwrap(rw(inner))), e.ty, e.span);
				}
			case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, rw(l), rw(r)), e.ty, e.span);
			case EUnary(op, inner): CoreAst.mkExpr(EUnary(op, rw(inner)), e.ty, e.span);
			case ECond(c, t, f): CoreAst.mkExpr(ECond(rw(c), rw(t), rw(f)), e.ty, e.span);
			case ECast(inner, ty, ck): CoreAst.mkExpr(ECast(rw(inner), ty, ck), e.ty, e.span);
			case EIndex(recv, idx): CoreAst.mkExpr(EIndex(rw(recv), rw(idx)), e.ty, e.span);
			case EArrayLit(es): CoreAst.mkExpr(EArrayLit([for (x in es) rw(x)]), e.ty, e.span);
			case ETupleLit(es): CoreAst.mkExpr(ETupleLit([for (x in es) rw(x)]), e.ty, e.span);
			case ERecordLit(typeName, fields): CoreAst.mkExpr(ERecordLit(typeName, [for (f in fields) {name: f.name, value: rw(f.value)}]), e.ty, e.span);
			case _: e;
		};
	}

	public static function run(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		var classes = new Map<String, TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var idHelpers:Array<IdHelper> = [];
		var ctorLinksByCls = new Map<String, Array<CtorFieldLink>>();

		for (file in prog.files) {
			for (decl in file.decls) {
				var cls = unwrapClass(decl);
				if (cls == null) continue;
				classes.set(cls.name, cls);
				for (m in cls.staticMethods) {
					var id = isIdentityArrayFunc(m);
					if (id != null) {
						idHelpers.push({
							cls: cls.name,
							method: m.name,
							isStatic: true,
							paramName: id.paramName,
							elemTy: id.elemTy,
							origArrTy: id.origArrTy,
							vis: m.visibility,
							span: m.span
						});
					}
				}
				var links = collectCtorLinks(cls);
				if (links.length > 0) {
					ctorLinksByCls.set(cls.name, links);
				}
			}
		}

		var usedHelpers = new Map<String, IdHelper>();
		var promotedFields = new Map<String, {cls:String, field:String, elemTy:TType<SwiftTyExt>, origArrTy:TType<SwiftTyExt>}>();

		for (file in prog.files) {
			for (decl in file.decls) {
				var cls = unwrapClass(decl);
				if (cls == null) continue;
				for (m in cls.staticMethods) {
					processFunc(m, cls.name, classes, idHelpers, usedHelpers, promotedFields, ctorLinksByCls);
				}
				for (m in cls.methods) {
					processFunc(m, cls.name, classes, idHelpers, usedHelpers, promotedFields, ctorLinksByCls);
				}
			}
		}

		for (pf in promotedFields) {
			var cls = classes.get(pf.cls);
			if (cls != null) {
				applyPromotedField(cls, pf.field, pf.elemTy, pf.origArrTy);
			}
		}

		for (h in usedHelpers) {
			var cls = classes.get(h.cls);
			if (cls != null) {
				var baTy = boringArrayTy(h.elemTy);
				cls.staticMethods.push({
					name: h.method,
					visibility: h.vis,
					typeParams: [],
					params: [{name: h.paramName, label: null, ty: baTy, isMutable: false, isOptional: false, isInout: false, span: h.span}],
					retType: baTy,
					body: [SReturn(CoreAst.mkExpr(EIdent(h.paramName), baTy, h.span), h.span)],
					isStatic: true,
					isAsync: false,
					isOverride: false,
					span: h.span
				});
			}
		}
	}
}

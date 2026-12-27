package brbr.passes;

import bir.IrAst;
import bir.IrModule;
import bir.IrTypes;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Rewrites:
 * 1. Bare enum constructor values passed to `Result.mapErr(Enum.Ctor)` into
 *    explicit 1-argument lambdas `(_e) => Enum.Ctor(_e)` so Kotlin/Rust/Dart
 *    emit valid callable expressions for variant constructors.
 * 2. Value-position `beep.propagate` blocks (`var __try = ...; if (err) return __try else ok`)
 *    hoisted into the enclosing statement list so early `return` always exits
 *    the enclosing function directly.
 */
class ResultPropagatePass {
	public static var lastRewrittenCount:Int = 0;
	static var currentFnRetTy:IrType = TVoid;

	public static function run(view:IrView, _ctx:CompileContext):Void {
		var count = 0;
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.ctor != null) {
							count += rewriteField(cls.ctor);
						}
						for (f in cls.fields) {
							count += rewriteField(f);
						}
						for (f in cls.statics) {
							count += rewriteField(f);
						}
					case _:
				}
			}
		}
		lastRewrittenCount = count;
	}

	static function rewriteField(f:IrField):Int {
		var count = 0;
		switch (f.kind) {
			case IFKMethod(func):
				if (func.body != null) {
					var prev = currentFnRetTy;
					currentFnRetTy = func.retTy;
					func.body = rewriteExpr(func.body, function() count++);
					currentFnRetTy = prev;
				}
			case IFKVar(_, _):
		}
		return count;
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, span:IrSpan):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: span,
			floatRole: FRNone,
			useMode: UMRead
		};
	}

	static function rewriteExpr(expr:IrExpr, bump:Void->Void):IrExpr {
		if (expr == null) return expr;
		var newKind = switch (expr.kind) {
			case EBlock(stmts):
				var out:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length) {
					var s = rewriteExpr(stmts[i], bump);
					var hoisted:Array<IrExpr> = [];
					s = hoistPropagateFromStmt(s, hoisted, bump);
					var hi = 0;
					while (hi < hoisted.length) {
						out.push(hoisted[hi]);
						hi = hi + 1;
					}
					out.push(s);
					i = i + 1;
				}
				EBlock(out);
			case ECall(callee, args):
				var c2 = rewriteExpr(callee, bump);
				var a2:Array<IrExpr> = [];
				var i = 0;
				while (i < args.length) {
					a2.push(rewriteExpr(args[i], bump));
					i = i + 1;
				}
				// Rewrite Result.mapErr(Enum.Ctor) -> Result.mapErr(fn(_e) => Enum.Ctor(_e))
				var resTy = expr.ty;
				switch (c2.kind) {
					case EField(recv, "mapErr", false) if (a2.length == 1):
						var errInTy:IrType = switch (recv.ty) {
							case TEnum(_, [_, e]): e;
							case _: TVoid;
						};
						switch (a2[0].kind) {
							case EField(enumTypeExpr, _, true):
								var isEnumCtor = switch (enumTypeExpr.ty) {
									case TEnum(_, _): true;
									case _: false;
								};
								switch (enumTypeExpr.kind) {
									case ETypeExpr(enFull) if (isEnumCtor):
										var paramVar:IrVar = {
											id: 900001,
											name: "_err",
											ty: errInTy,
											isMutable: false,
											isInout: false,
											isCaptured: false,
											floatRole: FRNone,
											useMode: UMRead,
											span: a2[0].span,
											ownership: OKOwned,
											nonEscapingMut: false
										};
										var callCtor = mkExpr(
											ECall(a2[0], [mkExpr(ELocal(paramVar), errInTy, a2[0].span)]),
											TEnum(enFull, []),
											a2[0].span
										);
										var fnBody = mkExpr(EBlock([mkExpr(EReturn(callCtor), TVoid, a2[0].span)]), TEnum(enFull, []), a2[0].span);
										var fnExpr:IrFunc = {
											args: [paramVar],
											retTy: TEnum(enFull, []),
											body: fnBody,
											span: a2[0].span,
											resultEscape: REValueResult
										};
										a2[0] = mkExpr(EFunction(fnExpr), TFn([{name: "_err", ty: errInTy, isOptional: false}], TEnum(enFull, [])), a2[0].span);
										bump();
										// Also refine TVoid error type in mapErr result/callee if needed.
										switch (resTy) {
											case TEnum(rName, [okTy, TVoid]):
												resTy = TEnum(rName, [okTy, TEnum(enFull, [])]);
											case _:
										}
									case ETypeExpr(_) if (!isEnumCtor):
										var fnRetTy = switch (a2[0].ty) {
											case TFn(_, r): r;
											case _: TVoid;
										};
										var paramVar:IrVar = {
											id: 900002,
											name: "_err",
											ty: errInTy,
											isMutable: false,
											isInout: false,
											isCaptured: false,
											floatRole: FRNone,
											useMode: UMRead,
											span: a2[0].span,
											ownership: OKOwned,
											nonEscapingMut: false
										};
										var callFn = mkExpr(
											ECall(a2[0], [mkExpr(ELocal(paramVar), errInTy, a2[0].span)]),
											fnRetTy,
											a2[0].span
										);
										var fnBody = mkExpr(EBlock([mkExpr(EReturn(callFn), TVoid, a2[0].span)]), fnRetTy, a2[0].span);
										var fnExpr:IrFunc = {
											args: [paramVar],
											retTy: fnRetTy,
											body: fnBody,
											span: a2[0].span,
											resultEscape: REValueResult
										};
										a2[0] = mkExpr(EFunction(fnExpr), TFn([{name: "_err", ty: errInTy, isOptional: false}], fnRetTy), a2[0].span);
										bump();
										switch (resTy) {
											case TEnum(rName, [okTy, TVoid]) if (fnRetTy != TVoid):
												resTy = TEnum(rName, [okTy, fnRetTy]);
											case _:
										}
									case _:
								}
							case _:
						}
					case EField(_, "okOr", false) if (a2.length == 1):
						switch (resTy) {
							case TEnum(rName, [okTy, TVoid]):
								resTy = TEnum(rName, [okTy, a2[0].ty]);
							case _:
						}
					case _:
				}
				return mkExpr(ECall(c2, a2), resTy, expr.span);
			case EVar(v, init):
				var init2 = init != null ? rewriteExpr(init, bump) : null;
				var v2 = v;
				if (init2 != null) {
					switch (v.ty) {
						case TEnum(rName, [_, TVoid]):
							switch (init2.ty) {
								case TEnum(iName, [iOk, iErr]) if (iName == rName && iErr != TVoid):
									v2 = {
										id: v.id,
										name: v.name,
										ty: init2.ty,
										isMutable: v.isMutable,
										isInout: v.isInout,
										isCaptured: v.isCaptured,
										floatRole: v.floatRole,
										useMode: v.useMode,
										span: v.span,
										ownership: v.ownership,
										nonEscapingMut: v.nonEscapingMut
									};
								case _:
							}
						case _:
					}
				}
				EVar(v2, init2);
			case EBinOp(op, l, r):
				EBinOp(op, rewriteExpr(l, bump), rewriteExpr(r, bump));
			case EUnOp(op, post, e):
				EUnOp(op, post, rewriteExpr(e, bump));
			case EIf(c, t, e):
				EIf(rewriteExpr(c, bump), rewriteExpr(t, bump), e != null ? rewriteExpr(e, bump) : null);
			case EWhile(c, b, normal):
				EWhile(rewriteExpr(c, bump), rewriteExpr(b, bump), normal);
			case ERangeFor(v, s, e, b):
				ERangeFor(v, rewriteExpr(s, bump), rewriteExpr(e, bump), rewriteExpr(b, bump));
			case EReturn(v):
				EReturn(v != null ? rewriteExpr(v, bump) : null);
			case EField(t, n, isStatic):
				EField(rewriteExpr(t, bump), n, isStatic);
			case EArray(t, i):
				EArray(rewriteExpr(t, bump), rewriteExpr(i, bump));
			case EArrayDecl(elems):
				var out:Array<IrExpr> = [];
				for (el in elems) out.push(rewriteExpr(el, bump));
				EArrayDecl(out);
			case EFunction(fn):
				var fn2:IrFunc = {
					args: fn.args,
					retTy: fn.retTy,
					body: fn.body != null ? rewriteExpr(fn.body, bump) : null,
					span: fn.span,
					resultEscape: fn.resultEscape
				};
				EFunction(fn2);
			case EMeta(m, e):
				EMeta(m, rewriteExpr(e, bump));
			case EEnumIndex(e):
				EEnumIndex(rewriteExpr(e, bump));
			case EEnumParameter(e, en, ct, pi):
				EEnumParameter(rewriteExpr(e, bump), en, ct, pi);
			case _:
				expr.kind;
		};
		return {
			kind: newKind,
			ty: expr.ty,
			span: expr.span,
			floatRole: expr.floatRole,
			useMode: expr.useMode
		};
	}

	static function hoistPropagateFromStmt(stmt:IrExpr, hoisted:Array<IrExpr>, bump:Void->Void):IrExpr {
		return switch (stmt.kind) {
			case EVar(v, init) if (init != null):
				var init2 = hoistPropagateFromExpr(init, hoisted, bump);
				mkExpr(EVar(v, init2), stmt.ty, stmt.span);
			case EBinOp(BOAssign, l, r):
				var r2 = hoistPropagateFromExpr(r, hoisted, bump);
				mkExpr(EBinOp(BOAssign, l, r2), stmt.ty, stmt.span);
			case EReturn(v) if (v != null):
				var v2 = hoistPropagateFromExpr(v, hoisted, bump);
				mkExpr(EReturn(v2), stmt.ty, stmt.span);
			case _:
				stmt;
		};
	}

	static function hoistPropagateFromExpr(expr:IrExpr, hoisted:Array<IrExpr>, bump:Void->Void):IrExpr {
		if (expr == null) return expr;
		return switch (expr.kind) {
			case EBlock(stmts) if (stmts.length == 1):
				hoistPropagateFromExpr(stmts[0], hoisted, bump);
			case EBlock(stmts) if (stmts.length == 2):
				var isDeadTypeBind = switch (stmts[0].kind) {
					case EVar(_, init) if (init != null):
						switch (init.kind) {
							case ETypeExpr(_): true;
							case _: false;
						}
					case _: false;
				};
				if (isDeadTypeBind) {
					return hoistPropagateFromExpr(stmts[1], hoisted, bump);
				}
				switch (stmts[1].kind) {
					case EMeta(m, inner) if (m.name == "beep.propagate"):
						switch (inner.kind) {
							case EIf(cond, thenB, elseE) if (elseE != null):
								var varStmt = stmts[0];
								var fixedThen = thenB;
								var fixedElse = elseE;
								switch (varStmt.kind) {
									case EVar(v, _) if (v.ty != TVoid):
										fixedElse = rewriteEnumParamTargetTy(elseE, v.id, v.ty);
										fixedThen = rewritePropagateReturn(thenB, v);
									case _:
								}
								hoisted.push(varStmt);
								hoisted.push(mkExpr(EIf(cond, fixedThen, null), TVoid, stmts[1].span));
								bump();
								fixedElse;
							case _:
								expr;
						}
					case _:
						expr;
				}
			case EMeta(m, inner):
				mkExpr(EMeta(m, hoistPropagateFromExpr(inner, hoisted, bump)), expr.ty, expr.span);
			case EBinOp(op, l, r):
				var l2 = hoistPropagateFromExpr(l, hoisted, bump);
				var r2 = hoistPropagateFromExpr(r, hoisted, bump);
				mkExpr(EBinOp(op, l2, r2), expr.ty, expr.span);
			case ECall(c, args):
				var a2:Array<IrExpr> = [];
				for (a in args) a2.push(hoistPropagateFromExpr(a, hoisted, bump));
				mkExpr(ECall(c, a2), expr.ty, expr.span);
			case _:
				expr;
		};
	}

	static function rewriteEnumParamTargetTy(expr:IrExpr, targetId:Int, newTy:IrType):IrExpr {
		return switch (expr.kind) {
			case EEnumParameter(t, en, ct, pi):
				switch (t.kind) {
					case ELocal(v) if (v.id == targetId):
						var v2:IrVar = {
							id: v.id,
							name: v.name,
							ty: newTy,
							isMutable: v.isMutable,
							isInout: v.isInout,
							isCaptured: v.isCaptured,
							floatRole: v.floatRole,
							useMode: v.useMode,
							span: v.span,
							ownership: v.ownership,
							nonEscapingMut: v.nonEscapingMut
						};
						mkExpr(EEnumParameter(mkExpr(ELocal(v2), newTy, t.span), en, ct, pi), expr.ty, expr.span);
					case _:
						expr;
				}
			case _:
				expr;
		};
	}

	static function isResultEnumName(n:String):Bool {
		return n == "Result" || n == "std.Result" || (n.length > 7 && n.substr(n.length - 7) == ".Result");
	}

	static function rewritePropagateReturn(thenExpr:IrExpr, v:IrVar):IrExpr {
		var rName:Null<String> = null;
		var innerErrTy:IrType = TVoid;
		switch (v.ty) {
			case TEnum(en, ea) if (isResultEnumName(en) && ea.length >= 2 && ea[1] != TVoid):
				rName = en;
				innerErrTy = ea[1];
			case _:
		}
		var outerIsResult = switch (currentFnRetTy) {
			case TEnum(on, _) if (isResultEnumName(on)): true;
			case _: false;
		};
		if (rName == null || !outerIsResult) return thenExpr;
		return switch (thenExpr.kind) {
			case EBlock(stmts):
				var out:Array<IrExpr> = [];
				for (s in stmts) out.push(rewritePropagateReturn(s, v));
				mkExpr(EBlock(out), thenExpr.ty, thenExpr.span);
			case EReturn(retVal) if (retVal != null):
				switch (retVal.kind) {
					case ELocal(rv) if (rv.id == v.id):
						var errParam = mkExpr(EEnumParameter(mkExpr(ELocal(v), v.ty, retVal.span), rName, "Err", 0), innerErrTy, retVal.span);
						var errCtor = mkExpr(
							EField(mkExpr(ETypeExpr(rName), TEnum(rName, []), retVal.span), "Err", true),
							TFn([{name: "e", ty: innerErrTy, isOptional: false}], currentFnRetTy),
							retVal.span
						);
						var wrapped = mkExpr(ECall(errCtor, [errParam]), currentFnRetTy, retVal.span);
						mkExpr(EReturn(wrapped), TVoid, thenExpr.span);
					case _:
						thenExpr;
				}
			case _:
				thenExpr;
		};
	}
}

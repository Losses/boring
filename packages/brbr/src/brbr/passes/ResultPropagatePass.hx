package brbr.passes;

import bir.IrAst;
import bir.IrModule;
import bir.IrTypes;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Rewrites:
 * 1. Bare enum constructor values passed to `Result.mapErr(Enum.Ctor)` into
 *    explicit 1-argument lambdas `(_err) => Enum.Ctor(_err)` so Kotlin/Rust/Dart
 *    emit valid callable expressions for variant constructors.
 * 2. Value-position `result.propagate` blocks (`var __try = ...; if (err) return __try else ok`)
 *    hoisted into the enclosing statement list so early `return` always exits
 *    the enclosing function directly.
 */
@:allow(brbr.BrbrPassesTests)
class ResultPropagatePass {
	public static inline final PROPAGATE_META:String = "result.propagate";

	public static var lastRewrittenCount:Int = 0;

	public static function run(view:IrView, _ctx:CompileContext):Void {
		var nextId = scanMaxVarId(view.program) + 1;
		var allocId = function():Int {
			var id = nextId;
			nextId = nextId + 1;
			return id;
		};
		var count = 0;
		var bump = function():Void {
			count = count + 1;
		};
		for (mod in view.program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.ctor != null) {
							rewriteField(cls.ctor, allocId, bump);
						}
						for (f in cls.fields) {
							rewriteField(f, allocId, bump);
						}
						for (f in cls.statics) {
							rewriteField(f, allocId, bump);
						}
					case IDInterface(iface):
						if (iface.ctor != null) {
							rewriteField(iface.ctor, allocId, bump);
						}
						for (f in iface.fields) {
							rewriteField(f, allocId, bump);
						}
						for (f in iface.statics) {
							rewriteField(f, allocId, bump);
						}
					case IDAbstract(abs):
						for (f in abs.fields) {
							rewriteField(f, allocId, bump);
						}
						for (f in abs.statics) {
							rewriteField(f, allocId, bump);
						}
					case _:
				}
			}
		}
		lastRewrittenCount = count;
	}

	static function scanMaxVarId(program:IrProgram):Int {
		var maxId = 0;
		function bumpVar(v:IrVar):Void {
			if (v != null && v.id > maxId) maxId = v.id;
		}
		function visitExpr(e:IrExpr):IrExpr {
			if (e == null) return e;
			switch (e.kind) {
				case ELocal(v):
					bumpVar(v);
				case EVar(v, _):
					bumpVar(v);
				case ERangeFor(v, _, _, _):
					bumpVar(v);
				case ETry(_, catches):
					for (c in catches) bumpVar(c.local);
				case EFunction(fn):
					for (a in fn.args) bumpVar(a);
				case _:
			}
			return ExprNorm.mapChildren(e, visitExpr);
		}
		function visitField(f:IrField):Void {
			if (f.init != null) visitExpr(f.init);
			switch (f.kind) {
				case IFKMethod(func):
					for (a in func.args) bumpVar(a);
					if (func.body != null) visitExpr(func.body);
				case IFKVar(_, _):
			}
		}
		for (mod in program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.ctor != null) visitField(cls.ctor);
						for (f in cls.fields) visitField(f);
						for (f in cls.statics) visitField(f);
					case IDInterface(iface):
						if (iface.ctor != null) visitField(iface.ctor);
						for (f in iface.fields) visitField(f);
						for (f in iface.statics) visitField(f);
					case IDAbstract(abs):
						for (f in abs.fields) visitField(f);
						for (f in abs.statics) visitField(f);
					case _:
				}
			}
		}
		return maxId;
	}

	static function rewriteField(f:IrField, allocId:Void->Int, bump:Void->Void):Void {
		if (f.init != null) {
			f.init = hoistBodyIfNeeded(rewriteExpr(f.init, TVoid, allocId, bump, new Map<Int, IrType>()), TVoid, allocId, bump);
		}
		switch (f.kind) {
			case IFKMethod(func):
				if (func.body != null) {
					func.body = hoistBodyIfNeeded(rewriteExpr(func.body, func.retTy, allocId, bump, new Map<Int, IrType>()), func.retTy, allocId, bump);
				}
			case IFKVar(_, _):
		}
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

	static function rewriteExpr(
		expr:IrExpr,
		fnRetTy:IrType,
		allocId:Void->Int,
		bump:Void->Void,
		upgradedVarTypes:Map<Int, IrType>
	):IrExpr {
		if (expr == null) return expr;
		switch (expr.kind) {
			case EBlock(stmts):
				var out:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length) {
					var s = rewriteExpr(stmts[i], fnRetTy, allocId, bump, upgradedVarTypes);
					var hoisted:Array<IrExpr> = [];
					s = hoistPropagateFromStmt(s, hoisted, fnRetTy, allocId, bump);
					var hi = 0;
					while (hi < hoisted.length) {
						out.push(hoisted[hi]);
						hi = hi + 1;
					}
					out.push(s);
					i = i + 1;
				}
				return {
					kind: EBlock(out),
					ty: expr.ty,
					span: expr.span,
					floatRole: expr.floatRole,
					useMode: expr.useMode
				};
			case ECall(callee, args):
				var c2 = rewriteExpr(callee, fnRetTy, allocId, bump, upgradedVarTypes);
				var a2:Array<IrExpr> = [];
				var i = 0;
				while (i < args.length) {
					a2.push(rewriteExpr(args[i], fnRetTy, allocId, bump, upgradedVarTypes));
					i = i + 1;
				}
				var resTy = expr.ty;
				switch (c2.kind) {
					case EField(recv, "mapErr", false) if (a2.length == 1):
						var errInTy:IrType = switch (recv.ty) {
							case TEnum(_, [_, e]): e;
							case _: TVoid;
						};
						switch (a2[0].kind) {
							case EField(enumTypeExpr, _, true):
								var errTypeParams:Array<IrType> = switch (enumTypeExpr.ty) {
									case TEnum(_, ps): ps;
									case _: null;
								};
								var isEnumCtor = errTypeParams != null;
								switch (enumTypeExpr.kind) {
									case ETypeExpr(enFull) if (isEnumCtor):
										var wrappedErrTy = TEnum(enFull, errTypeParams);
										var paramVar:IrVar = {
											id: allocId(),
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
											wrappedErrTy,
											a2[0].span
										);
										var fnBody = mkExpr(EBlock([mkExpr(EReturn(callCtor), TVoid, a2[0].span)]), wrappedErrTy, a2[0].span);
										var fnExpr:IrFunc = {
											args: [paramVar],
											retTy: wrappedErrTy,
											body: fnBody,
											span: a2[0].span,
											resultEscape: REValueResult
										};
										a2[0] = mkExpr(EFunction(fnExpr), TFn([{name: "_err", ty: errInTy, isOptional: false}], wrappedErrTy), a2[0].span);
										bump();
										switch (resTy) {
											case TEnum(rName, [okTy, TVoid]):
												resTy = TEnum(rName, [okTy, wrappedErrTy]);
											case _:
										}
									case ETypeExpr(_) if (!isEnumCtor):
										var mapperRetTy = switch (a2[0].ty) {
											case TFn(_, r): r;
											case _: TVoid;
										};
										var paramVar:IrVar = {
											id: allocId(),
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
											mapperRetTy,
											a2[0].span
										);
										var fnBody = mkExpr(EBlock([mkExpr(EReturn(callFn), TVoid, a2[0].span)]), mapperRetTy, a2[0].span);
										var fnExpr:IrFunc = {
											args: [paramVar],
											retTy: mapperRetTy,
											body: fnBody,
											span: a2[0].span,
											resultEscape: REValueResult
										};
										a2[0] = mkExpr(EFunction(fnExpr), TFn([{name: "_err", ty: errInTy, isOptional: false}], mapperRetTy), a2[0].span);
										bump();
										switch (resTy) {
											case TEnum(rName, [okTy, TVoid]) if (mapperRetTy != TVoid):
												resTy = TEnum(rName, [okTy, mapperRetTy]);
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
			case ELocal(v):
				var upgraded = upgradedVarTypes.get(v.id);
				if (upgraded != null) {
					var v2:IrVar = {
						id: v.id,
						name: v.name,
						ty: upgraded,
						isMutable: v.isMutable,
						isInout: v.isInout,
						isCaptured: v.isCaptured,
						floatRole: v.floatRole,
						useMode: v.useMode,
						span: v.span,
						ownership: v.ownership,
						nonEscapingMut: v.nonEscapingMut
					};
					return {
						kind: ELocal(v2),
						ty: upgraded,
						span: expr.span,
						floatRole: expr.floatRole,
						useMode: expr.useMode
					};
				}
				return expr;
			case EVar(v, init):
				var init2 = init != null ? rewriteExpr(init, fnRetTy, allocId, bump, upgradedVarTypes) : null;
				var v2 = v;
				if (init2 != null) {
					switch (v.ty) {
						case TEnum(rName, [_, TVoid]):
							switch (init2.ty) {
								case TEnum(iName, [_, iErr]) if (iName == rName && iErr != TVoid):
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
									upgradedVarTypes.set(v.id, init2.ty);
								case _:
							}
						case _:
					}
				}
				return {
					kind: EVar(v2, init2),
					ty: expr.ty,
					span: expr.span,
					floatRole: expr.floatRole,
					useMode: expr.useMode
				};
			case EFunction(fn):
				var fn2:IrFunc = {
					args: fn.args,
					retTy: fn.retTy,
					body: fn.body != null ? hoistBodyIfNeeded(rewriteExpr(fn.body, fn.retTy, allocId, bump, upgradedVarTypes), fn.retTy, allocId, bump) : null,
					span: fn.span,
					resultEscape: fn.resultEscape,
					flowFrame: fn.flowFrame,
					deferStack: fn.deferStack
				};
				return {
					kind: EFunction(fn2),
					ty: expr.ty,
					span: expr.span,
					floatRole: expr.floatRole,
					useMode: expr.useMode
				};
			case _:
				return ExprNorm.mapChildren(expr, function(child) {
					return rewriteExpr(child, fnRetTy, allocId, bump, upgradedVarTypes);
				});
		}
	}

	static function isPureTrivialExpr(e:IrExpr):Bool {
		return switch (ExprNorm.stripMeta(e).kind) {
			case EConst(_) | ETypeExpr(_) | ELocal(_): true;
			case _: false;
		};
	}

	static function spillIfNeeded(e:IrExpr, hoisted:Array<IrExpr>, allocId:Void->Int):IrExpr {
		if (isPureTrivialExpr(e)) return e;
		var tmpId = allocId();
		var tmp:IrVar = {
			id: tmpId,
			name: "__boring_try_tmp_" + tmpId,
			ty: e.ty,
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: UMRead,
			span: e.span,
			ownership: OKOwned,
			nonEscapingMut: false
		};
		hoisted.push(mkExpr(EVar(tmp, e), TVoid, e.span));
		return mkExpr(ELocal(tmp), e.ty, e.span);
	}

	static function isRefAssignSubjectTy(ty:IrType):Bool {
		return switch (ty) {
			case TClass(_, _) | TInterface(_, _): true;
			case TNull(inner): isRefAssignSubjectTy(inner);
			case TTypedef(_, _, _, target): isRefAssignSubjectTy(target);
			case TAbstract(_, _, underlying): isRefAssignSubjectTy(underlying);
			case _: false;
		};
	}

	static function spillAssignTargetIfNeeded(lhs:IrExpr, hoisted:Array<IrExpr>, allocId:Void->Int):IrExpr {
		return switch (lhs.kind) {
			case EField(subj, fieldName, isStatic):
				var s2 = (isStatic || !isRefAssignSubjectTy(subj.ty))
					? spillAssignTargetIfNeeded(subj, hoisted, allocId)
					: spillIfNeeded(subj, hoisted, allocId);
				s2 == subj ? lhs : mkExpr(EField(s2, fieldName, isStatic), lhs.ty, lhs.span);
			case EArray(subj, idx):
				var s2 = isRefAssignSubjectTy(subj.ty)
					? spillIfNeeded(subj, hoisted, allocId)
					: spillAssignTargetIfNeeded(subj, hoisted, allocId);
				var i2 = spillIfNeeded(idx, hoisted, allocId);
				(s2 == subj && i2 == idx) ? lhs : mkExpr(EArray(s2, i2), lhs.ty, lhs.span);
			case EMeta(m, inner):
				mkExpr(EMeta(m, spillAssignTargetIfNeeded(inner, hoisted, allocId)), lhs.ty, lhs.span);
			case _:
				lhs;
		};
	}

	static function spillCalleeIfNeeded(callee:IrExpr, hoisted:Array<IrExpr>, allocId:Void->Int):IrExpr {
		return switch (callee.kind) {
			case EField(recv, fieldName, false):
				var r2 = spillIfNeeded(recv, hoisted, allocId);
				r2 == recv ? callee : mkExpr(EField(r2, fieldName, false), callee.ty, callee.span);
			case EMeta(m, inner):
				mkExpr(EMeta(m, spillCalleeIfNeeded(inner, hoisted, allocId)), callee.ty, callee.span);
			case _:
				spillIfNeeded(callee, hoisted, allocId);
		};
	}

	static function hoistExprList(
		elems:Array<IrExpr>,
		hoisted:Array<IrExpr>,
		fnRetTy:IrType,
		allocId:Void->Int,
		bump:Void->Void
	):Array<IrExpr> {
		var out:Array<IrExpr> = [];
		var i = 0;
		while (i < elems.length) {
			var elemHoisted:Array<IrExpr> = [];
			var e2 = hoistPropagateFromExpr(elems[i], elemHoisted, fnRetTy, allocId, bump);
			if (elemHoisted.length > 0) {
				var j = 0;
				while (j < out.length) {
					out[j] = spillIfNeeded(out[j], hoisted, allocId);
					j = j + 1;
				}
				for (h in elemHoisted) hoisted.push(h);
			}
			out.push(e2);
			i = i + 1;
		}
		return out;
	}

	static function hoistCallWithSpill(
		callee:IrExpr,
		args:Array<IrExpr>,
		hoisted:Array<IrExpr>,
		fnRetTy:IrType,
		allocId:Void->Int,
		bump:Void->Void
	):{callee:IrExpr, args:Array<IrExpr>} {
		var c2 = hoistPropagateFromExpr(callee, hoisted, fnRetTy, allocId, bump);
		var a2:Array<IrExpr> = [];
		var i = 0;
		while (i < args.length) {
			var argHoisted:Array<IrExpr> = [];
			var ae = hoistPropagateFromExpr(args[i], argHoisted, fnRetTy, allocId, bump);
			if (argHoisted.length > 0) {
				c2 = spillCalleeIfNeeded(c2, hoisted, allocId);
				var j = 0;
				while (j < a2.length) {
					a2[j] = spillIfNeeded(a2[j], hoisted, allocId);
					j = j + 1;
				}
				for (h in argHoisted) hoisted.push(h);
			}
			a2.push(ae);
			i = i + 1;
		}
		return {callee: c2, args: a2};
	}

	static function wrapWithHoisted(expr:IrExpr, localHoisted:Array<IrExpr>):IrExpr {
		if (localHoisted.length == 0) return expr;
		var stmts = localHoisted.copy();
		stmts.push(expr);
		return mkExpr(EBlock(stmts), expr.ty, expr.span);
	}

	static function hoistBodyIfNeeded(
		body:IrExpr,
		fnRetTy:IrType,
		allocId:Void->Int,
		bump:Void->Void
	):IrExpr {
		if (body == null) return body;
		switch (body.kind) {
			case EBlock(_):
				return body;
			case _:
				var localHoisted:Array<IrExpr> = [];
				var b2 = hoistPropagateFromStmt(body, localHoisted, fnRetTy, allocId, bump);
				return wrapWithHoisted(b2, localHoisted);
		}
	}

	static function hoistPropagateFromStmt(
		stmt:IrExpr,
		hoisted:Array<IrExpr>,
		fnRetTy:IrType,
		allocId:Void->Int,
		bump:Void->Void
	):IrExpr {
		return switch (stmt.kind) {
			case EVar(v, init) if (init != null):
				var init2 = hoistPropagateFromExpr(init, hoisted, fnRetTy, allocId, bump);
				mkExpr(EVar(v, init2), stmt.ty, stmt.span);
			case EBinOp(BOAssign, l, r):
				var l2 = hoistPropagateFromExpr(l, hoisted, fnRetTy, allocId, bump);
				var rHoisted:Array<IrExpr> = [];
				var r2 = hoistPropagateFromExpr(r, rHoisted, fnRetTy, allocId, bump);
				if (rHoisted.length > 0) {
					l2 = spillAssignTargetIfNeeded(l2, hoisted, allocId);
					for (h in rHoisted) hoisted.push(h);
				}
				mkExpr(EBinOp(BOAssign, l2, r2), stmt.ty, stmt.span);
			case EBinOp(BOAssignOp(op), l, r):
				var l2 = hoistPropagateFromExpr(l, hoisted, fnRetTy, allocId, bump);
				var rHoisted:Array<IrExpr> = [];
				var r2 = hoistPropagateFromExpr(r, rHoisted, fnRetTy, allocId, bump);
				if (rHoisted.length > 0) {
					l2 = spillAssignTargetIfNeeded(l2, hoisted, allocId);
					for (h in rHoisted) hoisted.push(h);
				}
				mkExpr(EBinOp(BOAssignOp(op), l2, r2), stmt.ty, stmt.span);
			case EThrow(v):
				var v2 = hoistPropagateFromExpr(v, hoisted, fnRetTy, allocId, bump);
				mkExpr(EThrow(v2), stmt.ty, stmt.span);
			case EReturn(v) if (v != null):
				var v2 = hoistPropagateFromExpr(v, hoisted, fnRetTy, allocId, bump);
				mkExpr(EReturn(v2), stmt.ty, stmt.span);
			case EIf(cond, thenB, elseB):
				var cond2 = hoistPropagateFromExpr(cond, hoisted, fnRetTy, allocId, bump);
				var then2 = hoistBodyIfNeeded(thenB, fnRetTy, allocId, bump);
				var else2 = elseB != null ? hoistBodyIfNeeded(elseB, fnRetTy, allocId, bump) : null;
				mkExpr(EIf(cond2, then2, else2), stmt.ty, stmt.span);
			case EWhile(cond, body, isDoWhile):
				var body2 = hoistBodyIfNeeded(body, fnRetTy, allocId, bump);
				var condHoisted:Array<IrExpr> = [];
				var cond2 = hoistPropagateFromExpr(cond, condHoisted, fnRetTy, allocId, bump);
				if (condHoisted.length == 0) {
					mkExpr(EWhile(cond2, body2, isDoWhile), stmt.ty, stmt.span);
				} else {
					var checkStmts:Array<IrExpr> = [];
					for (h in condHoisted) checkStmts.push(h);
					var notCond = mkExpr(EUnOp(UONot, false, cond2), TBool, cond.span);
					checkStmts.push(mkExpr(EIf(notCond, mkExpr(EBreak, TVoid, cond.span), null), TVoid, cond.span));
					if (!isDoWhile) {
						checkStmts.push(body2);
						mkExpr(EWhile(mkExpr(EConst(ICBool(true)), TBool, cond.span), mkExpr(EBlock(checkStmts), TVoid, stmt.span), false), stmt.ty, stmt.span);
					} else {
						var firstId = allocId();
						var firstVar:IrVar = {
							id: firstId,
							name: "__boring_do_first_" + firstId,
							ty: TBool,
							isMutable: true,
							isInout: false,
							isCaptured: false,
							floatRole: FRNone,
							useMode: UMRead,
							span: stmt.span,
							ownership: OKOwned,
							nonEscapingMut: false
						};
						hoisted.push(mkExpr(EVar(firstVar, mkExpr(EConst(ICBool(true)), TBool, stmt.span)), TBool, stmt.span));
						var notFirst = mkExpr(EUnOp(UONot, false, mkExpr(ELocal(firstVar), TBool, stmt.span)), TBool, stmt.span);
						var loopStmts:Array<IrExpr> = [
							mkExpr(EIf(notFirst, mkExpr(EBlock(checkStmts), TVoid, cond.span), null), TVoid, cond.span),
							mkExpr(EBinOp(BOAssign, mkExpr(ELocal(firstVar), TBool, stmt.span), mkExpr(EConst(ICBool(false)), TBool, stmt.span)), TBool, stmt.span),
							body2
						];
						mkExpr(EWhile(mkExpr(EConst(ICBool(true)), TBool, stmt.span), mkExpr(EBlock(loopStmts), TVoid, stmt.span), false), stmt.ty, stmt.span);
					}
				}
			case ECall(c, args):
				var res = hoistCallWithSpill(c, args, hoisted, fnRetTy, allocId, bump);
				mkExpr(ECall(res.callee, res.args), stmt.ty, stmt.span);
			case ESwitch(subj, cases, def, isExh):
				var subj2 = hoistPropagateFromExpr(subj, hoisted, fnRetTy, allocId, bump);
				var cases2 = [];
				for (cs in cases) {
					cases2.push({
						values: cs.values,
						body: hoistBodyIfNeeded(cs.body, fnRetTy, allocId, bump),
						span: cs.span
					});
				}
				var def2 = def != null ? hoistBodyIfNeeded(def, fnRetTy, allocId, bump) : null;
				mkExpr(ESwitch(subj2, cases2, def2, isExh), stmt.ty, stmt.span);
			case ERangeFor(iv, startExpr, endExpr, body):
				var s2 = hoistPropagateFromExpr(startExpr, hoisted, fnRetTy, allocId, bump);
				var eHoisted:Array<IrExpr> = [];
				var e2 = hoistPropagateFromExpr(endExpr, eHoisted, fnRetTy, allocId, bump);
				if (eHoisted.length > 0) {
					s2 = spillIfNeeded(s2, hoisted, allocId);
					for (h in eHoisted) hoisted.push(h);
				}
				var body2 = hoistBodyIfNeeded(body, fnRetTy, allocId, bump);
				mkExpr(ERangeFor(iv, s2, e2, body2), stmt.ty, stmt.span);
			case ETry(tryBody, catches):
				var tryBody2 = hoistBodyIfNeeded(tryBody, fnRetTy, allocId, bump);
				var catches2 = [];
				for (ct in catches) {
					catches2.push({
						local: ct.local,
						body: hoistBodyIfNeeded(ct.body, fnRetTy, allocId, bump),
						span: ct.span
					});
				}
				mkExpr(ETry(tryBody2, catches2), stmt.ty, stmt.span);
			case _:
				hoistPropagateFromExpr(stmt, hoisted, fnRetTy, allocId, bump);
		};
	}

	static function hoistPropagateFromExpr(
		expr:IrExpr,
		hoisted:Array<IrExpr>,
		fnRetTy:IrType,
		allocId:Void->Int,
		bump:Void->Void
	):IrExpr {
		if (expr == null) return expr;
		return switch (expr.kind) {
			case EBlock(stmts) if (stmts.length == 1):
				hoistPropagateFromExpr(stmts[0], hoisted, fnRetTy, allocId, bump);
			case EBlock(stmts) if (stmts.length >= 2):
				var lastIdx = stmts.length - 1;
				var prevIdx = stmts.length - 2;
				var isDeadTypeBind = stmts.length == 2 && switch (stmts[0].kind) {
					case EVar(_, init) if (init != null):
						switch (init.kind) {
							case ETypeExpr(_): true;
							case _: false;
						}
					case _: false;
				};
				if (isDeadTypeBind) {
					return hoistPropagateFromExpr(stmts[1], hoisted, fnRetTy, allocId, bump);
				}
				switch (stmts[lastIdx].kind) {
					case EMeta(m, inner) if (m.name == PROPAGATE_META):
						switch (inner.kind) {
							case EIf(cond, thenB, elseE) if (elseE != null):
								var i = 0;
								while (i < prevIdx) {
									var leadHoisted:Array<IrExpr> = [];
									var lead2 = hoistPropagateFromStmt(stmts[i], leadHoisted, fnRetTy, allocId, bump);
									for (h in leadHoisted) hoisted.push(h);
									hoisted.push(lead2);
									i = i + 1;
								}
								var varStmt = stmts[prevIdx];
								var fixedThen = thenB;
								var fixedElse = elseE;
								switch (varStmt.kind) {
									case EVar(v, vInit) if (vInit != null):
										var vInitHoisted:Array<IrExpr> = [];
										var vInit2 = hoistPropagateFromExpr(vInit, vInitHoisted, fnRetTy, allocId, bump);
										for (h in vInitHoisted) hoisted.push(h);
										varStmt = mkExpr(EVar(v, vInit2), varStmt.ty, varStmt.span);
										if (v.ty != TVoid) {
											fixedElse = rewriteEnumParamTargetTy(elseE, v.id, v.ty);
											fixedThen = rewritePropagateReturn(thenB, v, fnRetTy);
										}
									case EVar(v, _) if (v.ty != TVoid):
										fixedElse = rewriteEnumParamTargetTy(elseE, v.id, v.ty);
										fixedThen = rewritePropagateReturn(thenB, v, fnRetTy);
									case _:
								}
								hoisted.push(varStmt);
								hoisted.push(mkExpr(EIf(cond, fixedThen, null), TVoid, stmts[lastIdx].span));
								bump();
								fixedElse;
							case _:
								expr;
						}
					case _:
						var anyHoisted = false;
						var leadOut:Array<IrExpr> = [];
						var i = 0;
						while (i < lastIdx) {
							var sHoisted:Array<IrExpr> = [];
							var s2 = hoistPropagateFromStmt(stmts[i], sHoisted, fnRetTy, allocId, bump);
							if (sHoisted.length > 0) {
								anyHoisted = true;
								for (h in sHoisted) leadOut.push(h);
							}
							leadOut.push(s2);
							i = i + 1;
						}
						var innerHoisted:Array<IrExpr> = [];
						var tail2 = hoistPropagateFromExpr(stmts[lastIdx], innerHoisted, fnRetTy, allocId, bump);
						if (anyHoisted || innerHoisted.length > 0) {
							var renamePairs:Array<{oldId:Int, newVar:IrVar}> = [];
							var freshenedLead:Array<IrExpr> = [];
							for (s in leadOut) {
								var renamed = renameVarRefsInExpr(s, renamePairs);
								switch (renamed.kind) {
									case EVar(v, vInit):
										var freshVar:IrVar = {
											id: allocId(),
											name: v.name + "__rp_" + Std.string(renamePairs.length),
											ty: v.ty,
											isMutable: v.isMutable,
											isInout: v.isInout,
											isCaptured: v.isCaptured,
											floatRole: v.floatRole,
											useMode: v.useMode,
											span: v.span,
											ownership: v.ownership,
											nonEscapingMut: v.nonEscapingMut
										};
										renamePairs.push({oldId: v.id, newVar: freshVar});
										freshenedLead.push(mkExpr(EVar(freshVar, vInit), renamed.ty, renamed.span));
									case _:
										freshenedLead.push(renamed);
								}
							}
							for (s in freshenedLead) hoisted.push(s);
							for (h in innerHoisted) hoisted.push(renameVarRefsInExpr(h, renamePairs));
							renameVarRefsInExpr(tail2, renamePairs);
						} else {
							expr;
						}
				}
			case EMeta(m, inner):
				mkExpr(EMeta(m, hoistPropagateFromExpr(inner, hoisted, fnRetTy, allocId, bump)), expr.ty, expr.span);
			case EBinOp(op, l, r) if (op == BOBoolAnd || op == BOBoolOr):
				var l2 = hoistPropagateFromExpr(l, hoisted, fnRetTy, allocId, bump);
				var rHoisted:Array<IrExpr> = [];
				var r2 = hoistPropagateFromExpr(r, rHoisted, fnRetTy, allocId, bump);
				if (rHoisted.length > 0) {
					rHoisted.push(r2);
					var rBlock = mkExpr(EBlock(rHoisted), TBool, r.span);
					if (op == BOBoolAnd) {
						mkExpr(EIf(l2, rBlock, mkExpr(EConst(ICBool(false)), TBool, expr.span)), TBool, expr.span);
					} else {
						mkExpr(EIf(l2, mkExpr(EConst(ICBool(true)), TBool, expr.span), rBlock), TBool, expr.span);
					}
				} else {
					mkExpr(EBinOp(op, l2, r2), expr.ty, expr.span);
				}
			case EBinOp(BOAssign, l, r):
				var l2 = hoistPropagateFromExpr(l, hoisted, fnRetTy, allocId, bump);
				var rHoisted:Array<IrExpr> = [];
				var r2 = hoistPropagateFromExpr(r, rHoisted, fnRetTy, allocId, bump);
				if (rHoisted.length > 0) {
					l2 = spillAssignTargetIfNeeded(l2, hoisted, allocId);
					for (h in rHoisted) hoisted.push(h);
				}
				mkExpr(EBinOp(BOAssign, l2, r2), expr.ty, expr.span);
			case EBinOp(BOAssignOp(op), l, r):
				var l2 = hoistPropagateFromExpr(l, hoisted, fnRetTy, allocId, bump);
				var rHoisted:Array<IrExpr> = [];
				var r2 = hoistPropagateFromExpr(r, rHoisted, fnRetTy, allocId, bump);
				if (rHoisted.length > 0) {
					l2 = spillAssignTargetIfNeeded(l2, hoisted, allocId);
					for (h in rHoisted) hoisted.push(h);
				}
				mkExpr(EBinOp(BOAssignOp(op), l2, r2), expr.ty, expr.span);
			case EBinOp(op, l, r):
				var l2 = hoistPropagateFromExpr(l, hoisted, fnRetTy, allocId, bump);
				var rHoisted:Array<IrExpr> = [];
				var r2 = hoistPropagateFromExpr(r, rHoisted, fnRetTy, allocId, bump);
				if (rHoisted.length > 0) {
					l2 = spillIfNeeded(l2, hoisted, allocId);
					for (h in rHoisted) hoisted.push(h);
				}
				mkExpr(EBinOp(op, l2, r2), expr.ty, expr.span);
			case ECall(c, args):
				var res = hoistCallWithSpill(c, args, hoisted, fnRetTy, allocId, bump);
				mkExpr(ECall(res.callee, res.args), expr.ty, expr.span);
			case ENew(cls, typeParams, args):
				var a2 = hoistExprList(args, hoisted, fnRetTy, allocId, bump);
				mkExpr(ENew(cls, typeParams, a2), expr.ty, expr.span);
			case EArray(subj, idx):
				var s2 = hoistPropagateFromExpr(subj, hoisted, fnRetTy, allocId, bump);
				var idxHoisted:Array<IrExpr> = [];
				var i2 = hoistPropagateFromExpr(idx, idxHoisted, fnRetTy, allocId, bump);
				if (idxHoisted.length > 0) {
					s2 = spillIfNeeded(s2, hoisted, allocId);
					for (h in idxHoisted) hoisted.push(h);
				}
				mkExpr(EArray(s2, i2), expr.ty, expr.span);
			case EField(subj, fieldName, isStatic):
				var s2 = hoistPropagateFromExpr(subj, hoisted, fnRetTy, allocId, bump);
				mkExpr(EField(s2, fieldName, isStatic), expr.ty, expr.span);
			case EUnOp(op, post, operand):
				var o2 = hoistPropagateFromExpr(operand, hoisted, fnRetTy, allocId, bump);
				mkExpr(EUnOp(op, post, o2), expr.ty, expr.span);
			case ECast(inner, targetTy, castKind):
				var i2 = hoistPropagateFromExpr(inner, hoisted, fnRetTy, allocId, bump);
				mkExpr(ECast(i2, targetTy, castKind), expr.ty, expr.span);
			case EEnumIndex(operand):
				var o2 = hoistPropagateFromExpr(operand, hoisted, fnRetTy, allocId, bump);
				mkExpr(EEnumIndex(o2), expr.ty, expr.span);
			case EEnumParameter(inner, en, ct, pi):
				var i2 = hoistPropagateFromExpr(inner, hoisted, fnRetTy, allocId, bump);
				mkExpr(EEnumParameter(i2, en, ct, pi), expr.ty, expr.span);
			case EThrow(v):
				var v2 = hoistPropagateFromExpr(v, hoisted, fnRetTy, allocId, bump);
				mkExpr(EThrow(v2), expr.ty, expr.span);
			case EArrayDecl(elems):
				var e2 = hoistExprList(elems, hoisted, fnRetTy, allocId, bump);
				mkExpr(EArrayDecl(e2), expr.ty, expr.span);
			case EObjectDecl(typeId, fields):
				var fExprs:Array<IrExpr> = [];
				for (f in fields) fExprs.push(f.expr);
				var hoistedExprs = hoistExprList(fExprs, hoisted, fnRetTy, allocId, bump);
				var outFields = [];
				var i = 0;
				while (i < fields.length) {
					outFields.push({name: fields[i].name, expr: hoistedExprs[i], span: fields[i].span});
					i = i + 1;
				}
				mkExpr(EObjectDecl(typeId, outFields), expr.ty, expr.span);
			case EIf(cond, thenB, elseB):
				var cond2 = hoistPropagateFromExpr(cond, hoisted, fnRetTy, allocId, bump);
				var thenHoisted:Array<IrExpr> = [];
				var then2 = hoistPropagateFromExpr(thenB, thenHoisted, fnRetTy, allocId, bump);
				then2 = wrapWithHoisted(then2, thenHoisted);
				var else2 = elseB;
				if (elseB != null) {
					var elseHoisted:Array<IrExpr> = [];
					else2 = hoistPropagateFromExpr(elseB, elseHoisted, fnRetTy, allocId, bump);
					else2 = wrapWithHoisted(else2, elseHoisted);
				}
				mkExpr(EIf(cond2, then2, else2), expr.ty, expr.span);
			case ESwitch(subj, cases, def, isExh):
				var subj2 = hoistPropagateFromExpr(subj, hoisted, fnRetTy, allocId, bump);
				var cases2 = [];
				for (cs in cases) {
					var vals2:Array<IrExpr> = [];
					for (val in cs.values) {
						var vHoisted:Array<IrExpr> = [];
						var val2 = hoistPropagateFromExpr(val, vHoisted, fnRetTy, allocId, bump);
						vals2.push(wrapWithHoisted(val2, vHoisted));
					}
					var cHoisted:Array<IrExpr> = [];
					var cb2 = hoistPropagateFromExpr(cs.body, cHoisted, fnRetTy, allocId, bump);
					cb2 = wrapWithHoisted(cb2, cHoisted);
					cases2.push({
						values: vals2,
						body: cb2,
						span: cs.span
					});
				}
				var def2 = def;
				if (def != null) {
					var dHoisted:Array<IrExpr> = [];
					def2 = hoistPropagateFromExpr(def, dHoisted, fnRetTy, allocId, bump);
					def2 = wrapWithHoisted(def2, dHoisted);
				}
				mkExpr(ESwitch(subj2, cases2, def2, isExh), expr.ty, expr.span);
			case ETry(body, catches):
				var bodyHoisted:Array<IrExpr> = [];
				var body2 = hoistPropagateFromExpr(body, bodyHoisted, fnRetTy, allocId, bump);
				body2 = wrapWithHoisted(body2, bodyHoisted);
				var outCatches = [];
				for (ct in catches) {
					var cHoisted:Array<IrExpr> = [];
					var cb2 = hoistPropagateFromExpr(ct.body, cHoisted, fnRetTy, allocId, bump);
					cb2 = wrapWithHoisted(cb2, cHoisted);
					outCatches.push({local: ct.local, body: cb2, span: ct.span});
				}
				mkExpr(ETry(body2, outCatches), expr.ty, expr.span);
			case _:
				expr;
		};
	}

	static function renameVarRefsInExpr(expr:IrExpr, renamePairs:Array<{oldId:Int, newVar:IrVar}>):IrExpr {
		if (expr == null || renamePairs.length == 0) return expr;
		return switch (expr.kind) {
			case ELocal(v):
				var i = renamePairs.length - 1;
				while (i >= 0) {
					if (renamePairs[i].oldId == v.id) {
						return ExprNorm.cloneExpr(expr, ELocal(renamePairs[i].newVar));
					}
					i = i - 1;
				}
				expr;
			case _:
				ExprNorm.mapChildren(expr, function(child) {
					return renameVarRefsInExpr(child, renamePairs);
				});
		};
	}

	static function rewriteEnumParamTargetTy(expr:IrExpr, targetId:Int, newTy:IrType):IrExpr {
		if (expr == null) return expr;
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
						ExprNorm.mapChildren(expr, function(child) {
							return rewriteEnumParamTargetTy(child, targetId, newTy);
						});
				}
			case _:
				ExprNorm.mapChildren(expr, function(child) {
					return rewriteEnumParamTargetTy(child, targetId, newTy);
				});
		};
	}

	static function isResultEnumName(n:String):Bool {
		return n == "Result" || n == "std.Result" || (n.length > 7 && n.substr(n.length - 7) == ".Result");
	}

	static function rewritePropagateReturn(thenExpr:IrExpr, v:IrVar, fnRetTy:IrType):IrExpr {
		var rName:Null<String> = null;
		var innerErrTy:IrType = TVoid;
		switch (v.ty) {
			case TEnum(en, ea) if (isResultEnumName(en) && ea.length >= 2 && ea[1] != TVoid):
				rName = en;
				innerErrTy = ea[1];
			case _:
		}
		var outerIsResult = switch (fnRetTy) {
			case TEnum(on, _) if (isResultEnumName(on)): true;
			case _: false;
		};
		if (rName == null || !outerIsResult) return thenExpr;
		var rTypeArgs:Array<IrType> = switch (fnRetTy) {
			case TEnum(_, ea) if (ea.length > 0): ea;
			case _: switch (v.ty) { case TEnum(_, ea): ea; case _: []; };
		};
		return switch (thenExpr.kind) {
			case EBlock(stmts):
				var out:Array<IrExpr> = [];
				for (s in stmts) out.push(rewritePropagateReturn(s, v, fnRetTy));
				mkExpr(EBlock(out), thenExpr.ty, thenExpr.span);
			case EReturn(retVal) if (retVal != null):
				switch (retVal.kind) {
					case ELocal(rv) if (rv.id == v.id):
						var errParam = mkExpr(EEnumParameter(mkExpr(ELocal(v), v.ty, retVal.span), rName, "Err", 0), innerErrTy, retVal.span);
						var errCtor = mkExpr(
							EField(mkExpr(ETypeExpr(rName), TEnum(rName, rTypeArgs), retVal.span), "Err", true),
							TFn([{name: "e", ty: innerErrTy, isOptional: false}], fnRetTy),
							retVal.span
						);
						var wrapped = mkExpr(ECall(errCtor, [errParam]), fnRetTy, retVal.span);
						mkExpr(EReturn(wrapped), TVoid, thenExpr.span);
					case _:
						thenExpr;
				}
			case _:
				thenExpr;
		};
	}
}

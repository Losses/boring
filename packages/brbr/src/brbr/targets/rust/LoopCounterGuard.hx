package brbr.targets.rust;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.IrType;
import brbr.policy.PolicyQueries;

/**
 * Keeps the counter of a counted array loop addressable across the loop.
 *
 * The shared pipeline lowering rewrites the (counter declaration, while)
 * pair of an array traversal into the interval form with a fresh counter
 * and drops the original binding. A loop whose tail still reads or writes
 * that binding would then reference a name that no longer exists. The
 * guard rewrites the canonical increment of such a pair into the
 * equivalent compound assignment, so the pair no longer matches the
 * lowering and the emitter keeps the while form with a mutable counter
 * binding.
 *
 * Pure Boring migration of `rustcompiler/LoopCounterGuard.hx`
 * operating on `bir.IrAst.IrExpr` and `bir.IrModule.IrSymtab`.
 */
class LoopCounterGuard {
	/**
	 * Rewrites the canonical increment of every counted loop whose tail
	 * still references the counter.
	 */
	public static function prepare(root:Null<IrExpr>, symtab:IrSymtab):Void {
		if (root == null) {
			return;
		}
		walk(root, symtab);
	}

	static function walk(e:IrExpr, symtab:IrSymtab):Void {
		switch (e.kind) {
			case EBlock(stmts):
				scanBlock(stmts, symtab);
			case _:
		}
		iterChildren(e, function(child) walk(child, symtab));
	}

	static function iterChildren(e:IrExpr, fn:IrExpr->Void):Void {
		switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
			case EArray(target, index):
				fn(target);
				fn(index);
			case EBinOp(_, lhs, rhs):
				fn(lhs);
				fn(rhs);
			case EUnOp(_, _, operand):
				fn(operand);
			case EField(target, _, _):
				fn(target);
			case ECall(callee, args):
				fn(callee);
				for (a in args) {
					fn(a);
				}
			case ENew(_, _, args):
				for (a in args) {
					fn(a);
				}
			case EFunction(func):
				if (func.body != null) {
					fn(func.body);
				}
			case EVar(_, init):
				if (init != null) {
					fn(init);
				}
			case EBlock(stmts):
				for (s in stmts) {
					fn(s);
				}
			case EIf(cond, thenBranch, elseBranch):
				fn(cond);
				fn(thenBranch);
				if (elseBranch != null) {
					fn(elseBranch);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				fn(startExpr);
				fn(endExpr);
				fn(body);
			case EWhile(cond, body, _):
				fn(cond);
				fn(body);
			case ESwitch(subject, cases, defaultBody, _):
				fn(subject);
				for (c in cases) {
					for (v in c.values) {
						fn(v);
					}
					fn(c.body);
				}
				if (defaultBody != null) {
					fn(defaultBody);
				}
			case ETry(body, catches):
				fn(body);
				for (c in catches) {
					fn(c.body);
				}
			case EReturn(value):
				if (value != null) {
					fn(value);
				}
			case EThrow(value):
				fn(value);
			case ECast(expr, _, _):
				fn(expr);
			case EArrayDecl(elements):
				for (el in elements) {
					fn(el);
				}
			case EObjectDecl(_, fields):
				for (f in fields) {
					fn(f.expr);
				}
			case EMeta(_, inner):
				fn(inner);
			case EEnumIndex(expr):
				fn(expr);
			case EEnumParameter(expr, _, _, _):
				fn(expr);
		}
	}

	static function scanBlock(stmts:Array<IrExpr>, symtab:IrSymtab):Void {
		var i = 0;
		while (i < stmts.length) {
			final stmt = stmts[i];
			if (stmt == null) {
				i++;
				continue;
			}
			final counter = counterDecl(stmt);
			if (counter == null) {
				i++;
				continue;
			}
			if (i + 1 < stmts.length) {
				final pairBody = matchedLoopBody(stmts[i + 1], counter, null, symtab);
				if (pairBody != null) {
					protect(counter, pairBody);
					i += 2;
					continue;
				}
				if (i + 2 < stmts.length) {
					final subject = hoistedArraySubject(stmts[i + 1], symtab);
					if (subject != null) {
						final tripleBody = matchedLoopBody(stmts[i + 2], counter, subject, symtab);
						if (tripleBody != null) {
							protect(counter, tripleBody);
							i += 3;
							continue;
						}
					}
				}
			}
			i++;
		}
	}

	static function isArrayType(ty:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, params):
				(fullName == "Array" || fullName == "std.Array") && params.length == 1;
			case _:
				false;
		};
	}

	static function counterDecl(stmt:IrExpr):Null<IrVar> {
		return switch (stmt.kind) {
			case EVar(v, init) if (init != null):
				switch (PolicyQueries.stripWrap(init).kind) {
					case EConst(ICInt(0)): v;
					case _: null;
				}
			case _: null;
		};
	}

	static function hoistedArraySubject(stmt:IrExpr, symtab:IrSymtab):Null<IrVar> {
		return switch (stmt.kind) {
			case EVar(v, init) if (init != null && isArrayType(v.ty, symtab)): v;
			case _: null;
		};
	}

	/**
	 * Returns the loop body statements when the statement is the while
	 * half of the shape the shared pipeline lowering rewrites. The pair
	 * form passes a null subject and accepts any array receiver; the
	 * hoisted form passes the hoisted subject and requires the receiver
	 * to be that local.
	 */
	static function matchedLoopBody(stmt:IrExpr, counter:IrVar, subject:Null<IrVar>, symtab:IrSymtab):Null<Array<IrExpr>> {
		final cond = switch (stmt.kind) {
			case EWhile(cond, _, false): cond;
			case _: null;
		};
		if (cond == null) {
			return null;
		}
		var recvId = -1;
		switch (PolicyQueries.stripWrap(cond).kind) {
			case EBinOp(BOLt, left, right):
				switch [left.kind, right.kind] {
					case [ELocal(c), EField(recv, fieldName, false)] if (c.id == counter.id && fieldName == "length"):
						switch (recv.kind) {
							case ELocal(r) if (isArrayType(r.ty, symtab)):
								if (subject == null || r.id == subject.id) {
									recvId = r.id;
								}
							case _:
						}
					case _:
				}
			case _:
		}
		if (recvId < 0) {
			return null;
		}
		final bodyStmts = switch (stmt.kind) {
			case EWhile(_, body, _):
				switch (body.kind) {
					case EBlock(s): s;
					case _: null;
				}
			case _: null;
		};
		if (bodyStmts == null || bodyStmts.length < 2) {
			return null;
		}
		switch (bodyStmts[0].kind) {
			case EVar(_, captureInit) if (captureInit != null):
				switch (PolicyQueries.stripWrap(captureInit).kind) {
					case EArray({kind: ELocal(r)}, {kind: ELocal(idx)}) if (r.id == recvId && idx.id == counter.id):
					case _: return null;
				}
			case _: return null;
		}
		switch (bodyStmts[1].kind) {
			case EUnOp(UOIncrement, _, {kind: ELocal(c)}) if (c.id == counter.id):
			case _: return null;
		}
		return bodyStmts;
	}

	/**
	 * Rewrites the canonical increment when the loop tail still references
	 * the counter. The compound assignment keeps the increment's meaning
	 * and stops the pair from matching the shared lowering, so the binding
	 * survives into the emitted while form.
	 */
	static function protect(counter:IrVar, body:Array<IrExpr>):Void {
		final tail = body.slice(2);
		for (stmt in tail) {
			if (PolicyQueries.mentionsLocal(stmt, counter)) {
				rewriteIncrement(body);
				return;
			}
		}
	}

	static function rewriteIncrement(body:Array<IrExpr>):Void {
		final increment = body[1];
		final subject = switch (increment.kind) {
			case EUnOp(_, _, s): s;
			case _: null;
		};
		if (subject == null) {
			return;
		}
		final one:IrExpr = {
			kind: EConst(ICInt(1)),
			ty: increment.ty,
			span: increment.span,
			floatRole: increment.floatRole,
			useMode: increment.useMode
		};
		body[1] = {
			kind: EBinOp(BOAssignOp(BOAdd), subject, one),
			ty: increment.ty,
			span: increment.span,
			floatRole: increment.floatRole,
			useMode: increment.useMode
		};
	}
}

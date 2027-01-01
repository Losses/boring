package brbr.targets.rust;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrExpr;
import bir.IrAst.IrSwitchCase;

/**
 * Rust-only fusion for locals whose first use is a total match assignment.
 *
 * Pure Boring migration of `rustcompiler/DeadInitializerMatchFusion.hx`
 * operating on `bir.IrAst.IrExpr` and typed `Array<Int>` in place of `Map`.
 */
class DeadInitializerMatchFusion {
	public static function fuseDeadInitializerMatch(
		stmts:Array<IrExpr>,
		unwrap:IrExpr->IrExpr,
		?sunkVarIds:Array<Int>
	):Array<IrExpr> {
		final out:Array<IrExpr> = [];
		var i = 0;
		while (i < stmts.length) {
			if (i + 1 < stmts.length) {
				final declaration = stmts[i];
				switch (declaration.kind) {
					case EVar(v, init) if (init != null && isDiscardableInitializer(unwrap(init))):
						final following = stmts[i + 1];
						final assigned = assignmentTo(following, v.id, unwrap);
						if (assigned != null && !readsLocal(assigned, v.id)) {
							out.push({
								kind: EVar(v, assigned),
								ty: declaration.ty,
								span: declaration.span,
								floatRole: declaration.floatRole,
								useMode: declaration.useMode
							});
							i += 2;
							continue;
						}
						final match = switch (unwrap(following).kind) {
							case ESwitch(subj, cases, def, isExhaustive) if (def == null && !readsLocal(subj, v.id)):
								final fused = fusedCases(cases, v.id, unwrap);
								fused == null ? null : {
									subj: subj,
									cases: fused,
									isExhaustive: isExhaustive,
									ty: v.ty,
									span: following.span,
									floatRole: following.floatRole,
									useMode: following.useMode
								};
							case _: null;
						};
						if (match != null) {
							final switchExpr:IrExpr = {
								kind: ESwitch(match.subj, match.cases, null, match.isExhaustive),
								ty: match.ty,
								span: match.span,
								floatRole: match.floatRole,
								useMode: match.useMode
							};
							out.push({
								kind: EVar(v, switchExpr),
								ty: declaration.ty,
								span: declaration.span,
								floatRole: declaration.floatRole,
								useMode: declaration.useMode
							});
							i += 2;
							continue;
						}
						final forward = forwardAssignment(stmts, i, v.id, unwrap);
						if (forward != null) {
							if (sunkVarIds != null && sunkVarIds.indexOf(v.id) < 0) {
								sunkVarIds.push(v.id);
							}
							for (k in (i + 1)...stmts.length) {
								if (k == forward.index) {
									out.push({
										kind: EVar(v, forward.rhs),
										ty: declaration.ty,
										span: stmts[k].span,
										floatRole: stmts[k].floatRole,
										useMode: stmts[k].useMode
									});
								} else {
									out.push(stmts[k]);
								}
							}
							i = stmts.length;
							continue;
						}
					case _:
				}
			}
			out.push(stmts[i]);
			i++;
		}
		return out;
	}

	/**
	 * The first later top-level assignment to the local, with no read of
	 * the local between the declaration and that assignment: the constant
	 * initializer is then never observed. The declaration sinks to the
	 * assignment position and takes the assigned value, so statement order
	 * is unchanged and a right side may name locals declared in between.
	 * (DeadConstantInitSink)
	 */
	static function forwardAssignment(
		stmts:Array<IrExpr>,
		from:Int,
		id:Int,
		unwrap:IrExpr->IrExpr
	):Null<{index:Int, rhs:IrExpr}> {
		var j = from + 1;
		while (j < stmts.length) {
			final assigned = assignmentTo(stmts[j], id, unwrap);
			if (assigned != null) {
				return readsLocal(assigned, id) ? null : {index: j, rhs: assigned};
			}
			if (readsLocal(stmts[j], id)) {
				return null;
			}
			j++;
		}
		return null;
	}

	static function assignmentTo(e:IrExpr, id:Int, unwrap:IrExpr->IrExpr):Null<IrExpr> {
		return switch (unwrap(e).kind) {
			case EBinOp(BOAssign, lhs, rhs):
				switch (unwrap(lhs).kind) {
					case ELocal(v) if (v.id == id): rhs;
					case _: null;
				}
			case _: null;
		};
	}

	static function fusedCases(
		cases:Array<IrSwitchCase>,
		id:Int,
		unwrap:IrExpr->IrExpr
	):Null<Array<IrSwitchCase>> {
		final result:Array<IrSwitchCase> = [];
		for (c in cases) {
			final payload:Array<IrExpr> = [];
			final state:{value:Null<IrExpr>, valid:Bool} = {value: null, valid: true};
			function visit(s:IrExpr):Void {
				switch (s.kind) {
					case EBlock(stmts):
						for (inner in stmts) {
							visit(inner);
						}
					case EMeta(_, inner):
						visit(inner);
					case EVar(_, init) if (init != null):
						if (state.value != null || readsLocal(init, id)) {
							state.valid = false;
						} else {
							switch (unwrap(init).kind) {
								case EEnumParameter(_, _, _, _) | ELocal(_):
									payload.push(s);
								case _:
									state.valid = false;
							}
						}
					case _:
						final assigned = assignmentTo(s, id, unwrap);
						if (assigned == null || state.value != null || readsLocal(assigned, id)) {
							state.valid = false;
						} else {
							state.value = assigned;
						}
				}
			}
			visit(c.body);
			final value = state.value;
			if (!state.valid || value == null) {
				return null;
			}
			final replacement:IrExpr = if (payload.length == 0) {
				value;
			} else {
				final replacementBody = payload.concat([{
					kind: value.kind,
					ty: value.ty,
					span: value.span,
					floatRole: value.floatRole,
					useMode: value.useMode
				}]);
				{
					kind: EBlock(replacementBody),
					ty: value.ty,
					span: c.body.span,
					floatRole: value.floatRole,
					useMode: value.useMode
				};
			};
			result.push({
				values: c.values,
				body: replacement,
				span: c.span
			});
		}
		return result;
	}

	/**
	 * Only constant initializers may be dropped. Any other initializer can
	 * carry observable work or a value that later statements read through
	 * the local before the match runs.
	 */
	static function isDiscardableInitializer(init:IrExpr):Bool {
		return switch (init.kind) {
			case EConst(_): true;
			case _: false;
		};
	}

	/**
	 * The initializer is dropped by the fusion, so every consumed right
	 * side must not read the local it initializes.
	 */
	static function readsLocal(e:IrExpr, id:Int):Bool {
		var found = false;
		function scan(node:IrExpr):Void {
			if (found) {
				return;
			}
			switch (node.kind) {
				case ELocal(v) if (v.id == id):
					found = true;
					return;
				case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
				case EArray(target, index):
					scan(target);
					scan(index);
				case EBinOp(_, lhs, rhs):
					scan(lhs);
					scan(rhs);
				case EUnOp(_, _, operand):
					scan(operand);
				case EField(target, _, _):
					scan(target);
				case ECall(callee, args):
					scan(callee);
					for (a in args) {
						scan(a);
					}
				case ENew(_, _, args):
					for (a in args) {
						scan(a);
					}
				case EFunction(func):
					if (func.body != null) {
						scan(func.body);
					}
				case EVar(_, init):
					if (init != null) {
						scan(init);
					}
				case EBlock(stmts):
					for (s in stmts) {
						scan(s);
					}
				case EIf(cond, thenBranch, elseBranch):
					scan(cond);
					scan(thenBranch);
					if (elseBranch != null) {
						scan(elseBranch);
					}
				case ERangeFor(_, startExpr, endExpr, body):
					scan(startExpr);
					scan(endExpr);
					scan(body);
				case EWhile(cond, body, _):
					scan(cond);
					scan(body);
				case ESwitch(subject, cases, defaultBody, _):
					scan(subject);
					for (c in cases) {
						for (v in c.values) {
							scan(v);
						}
						scan(c.body);
					}
					if (defaultBody != null) {
						scan(defaultBody);
					}
				case ETry(body, catches):
					scan(body);
					for (c in catches) {
						scan(c.body);
					}
				case EReturn(value):
					if (value != null) {
						scan(value);
					}
				case EThrow(value):
					scan(value);
				case ECast(expr, _, _):
					scan(expr);
				case EArrayDecl(elements):
					for (el in elements) {
						scan(el);
					}
				case EObjectDecl(_, fields):
					for (f in fields) {
						scan(f.expr);
					}
				case EMeta(_, inner):
					scan(inner);
				case EEnumIndex(expr):
					scan(expr);
				case EEnumParameter(expr, _, _, _):
					scan(expr);
			}
		}
		scan(e);
		return found;
	}
}

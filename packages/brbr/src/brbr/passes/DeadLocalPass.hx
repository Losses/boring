package brbr.passes;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrUnOp;
import bir.IrModule.IrProgram;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Drops unread local declarations (and their rewritable dead writes) from
 * complete statement scopes inside `bir.IrExpr`.
 *
 * Migrated from `packages/compiler/DeadLocalElimination.hx` with zero
 * `haxe.macro.*` and zero `haxe.ds.Map` (uses `Array<Int>` for write-only ids).
 */
class DeadLocalPass {
	public static var lastDroppedCount:Int = 0;

	public static function run(view:IrView, ctx:CompileContext):Void {
		var res = rewriteProgramReturning(view.program, true);
		view.program = res.program;
		lastDroppedCount = res.dropped;
	}

	public static function rewriteProgram(program:IrProgram, writeGuard:Bool = true):Int {
		return rewriteProgramReturning(program, writeGuard).dropped;
	}

	public static function rewriteProgramReturning(program:IrProgram, writeGuard:Bool = true):{program:IrProgram, dropped:Int} {
		var dropped = 0;
		var mi = 0;
		while (mi < program.modules.length) {
			var di = 0;
			while (di < program.modules[mi].decls.length) {
				var updated = switch (program.modules[mi].decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							var cr = rewriteField(d.ctor, writeGuard);
							d.ctor = cr.field;
							dropped = dropped + cr.dropped;
						}
						var fr = rewriteFields(d.fields, writeGuard);
						d.fields = fr.fields;
						dropped = dropped + fr.dropped;
						var sr = rewriteFields(d.statics, writeGuard);
						d.statics = sr.fields;
						dropped = dropped + sr.dropped;
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							var cr = rewriteField(d.ctor, writeGuard);
							d.ctor = cr.field;
							dropped = dropped + cr.dropped;
						}
						var fr = rewriteFields(d.fields, writeGuard);
						d.fields = fr.fields;
						dropped = dropped + fr.dropped;
						var sr = rewriteFields(d.statics, writeGuard);
						d.statics = sr.fields;
						dropped = dropped + sr.dropped;
						IDInterface(d);
					case IDAbstract(d):
						var fr = rewriteFields(d.fields, writeGuard);
						d.fields = fr.fields;
						dropped = dropped + fr.dropped;
						var sr = rewriteFields(d.statics, writeGuard);
						d.statics = sr.fields;
						dropped = dropped + sr.dropped;
						IDAbstract(d);
					case other:
						other;
				};
				program.modules[mi].decls[di] = updated;
				di = di + 1;
			}
			mi = mi + 1;
		}
		return {program: program, dropped: dropped};
	}

	static function rewriteFields(fields:Array<IrField>, writeGuard:Bool):{fields:Array<IrField>, dropped:Int} {
		var dropped = 0;
		var i = 0;
		while (i < fields.length) {
			var r = rewriteField(fields[i], writeGuard);
			fields[i] = r.field;
			dropped = dropped + r.dropped;
			i = i + 1;
		}
		return {fields: fields, dropped: dropped};
	}

	static function rewriteField(field:IrField, writeGuard:Bool):{field:IrField, dropped:Int} {
		var dropped = 0;
		switch (field.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				if (func.body != null) {
					var writeOnlyLocals:Array<Int> = [];
					var res = rewriteExprWithState(func.body, writeGuard, writeOnlyLocals, null);
					func.body = res.expr;
					field.kind = IFKMethod(func);
					dropped = res.dropped;
				}
		}
		return {field: field, dropped: dropped};
	}

	public static function filterStmts(
		stmts:Array<IrExpr>,
		writeGuard:Bool = true,
		?keepDeclaration:IrExpr->Bool
	):Array<IrExpr> {
		var writeOnlyLocals:Array<Int> = [];
		return filterStmtsWithState(stmts, writeGuard, writeOnlyLocals, keepDeclaration).stmts;
	}

	public static function rewriteExpr(
		e:IrExpr,
		writeGuard:Bool = true,
		?keepDeclaration:IrExpr->Bool
	):IrExpr {
		var writeOnlyLocals:Array<Int> = [];
		return rewriteExprWithState(e, writeGuard, writeOnlyLocals, keepDeclaration).expr;
	}

	static function rewriteExprWithState(
		e:IrExpr,
		writeGuard:Bool,
		writeOnlyLocals:Array<Int>,
		keepDeclaration:Null<IrExpr->Bool>
	):{expr:IrExpr, dropped:Int} {
		var dropped = 0;
		function walk(node:IrExpr, isValuePos:Bool):IrExpr {
			switch (node.kind) {
				case EBlock(stmts):
					var f = filterStmtsWithState(stmts, writeGuard, writeOnlyLocals, keepDeclaration, isValuePos);
					dropped = dropped + f.dropped;
					var mapped:Array<IrExpr> = [];
					var i = 0;
					while (i < f.stmts.length) {
						var childValPos = isValuePos && i == f.stmts.length - 1;
						mapped.push(walk(f.stmts[i], childValPos));
						i = i + 1;
					}
					return ExprNorm.cloneExpr(node, EBlock(mapped));
				case EVar(v, init):
					var init2 = init != null ? walk(init, true) : null;
					return ExprNorm.cloneExpr(node, EVar(v, init2));
				case EReturn(v):
					var v2 = v != null ? walk(v, true) : null;
					return ExprNorm.cloneExpr(node, EReturn(v2));
				case EIf(cond, thenE, elseE):
					var c2 = walk(cond, true);
					var t2 = walk(thenE, isValuePos);
					var e2 = elseE != null ? walk(elseE, isValuePos) : null;
					return ExprNorm.cloneExpr(node, EIf(c2, t2, e2));
				case EWhile(cond, body, isDoWhile):
					return ExprNorm.cloneExpr(node, EWhile(walk(cond, true), walk(body, false), isDoWhile));
				case ERangeFor(iv, s, en, body):
					return ExprNorm.cloneExpr(node, ERangeFor(iv, walk(s, true), walk(en, true), walk(body, false)));
				case _:
					return ExprNorm.mapChildren(node, function(c) return walk(c, true));
			}
		}
		var out = walk(e, e.ty != null && e.ty != TVoid);
		return {expr: out, dropped: dropped};
	}

	static function filterStmtsWithState(
		stmts:Array<IrExpr>,
		writeGuard:Bool,
		writeOnlyLocals:Array<Int>,
		keepDeclaration:Null<IrExpr->Bool>,
		isValuePos:Bool = false
	):{stmts:Array<IrExpr>, dropped:Int} {
		if (stmts.length == 0) {
			return {stmts: stmts, dropped: 0};
		}
		var out:Array<IrExpr> = [];
		var dropped = 0;
		var i = 0;
		while (i < stmts.length) {
			var stmt = stmts[i];
			if (writeGuard) {
				var writeVal = writeOnlyAssignment(stmt, writeOnlyLocals);
				if (writeVal != null) {
					dropped = dropped + 1;
					var isTailValue = isValuePos && i == stmts.length - 1;
					if (isTailValue || !isSideEffectFree(writeVal)) {
						out.push(writeVal);
					}
					i = i + 1;
					continue;
				}
			}
			switch (stmt.kind) {
				case EVar(v, init):
					var reads = 0;
					var writes = 0;
					var j = i + 1;
					while (j < stmts.length) {
						reads = reads + countReads(stmts[j], v.id);
						if (writeGuard) {
							writes = writes + countWrites(stmts[j], v.id);
						}
						j = j + 1;
					}
					if (init == null || reads > 0) {
						out.push(stmt);
						i = i + 1;
						continue;
					}
					if (writes > 0 && !allWritesRewritable(stmts, i + 1, v.id)) {
						out.push(stmt);
						i = i + 1;
						continue;
					}
					if (!isSideEffectFree(init)) {
						if (keepDeclaration != null && keepDeclaration(init)) {
							out.push(stmt);
							i = i + 1;
							continue;
						}
						out.push(init);
					}
					if (writes > 0) {
						addUniqueInt(writeOnlyLocals, v.id);
					}
					dropped = dropped + 1;
				case _:
					out.push(stmt);
			}
			i = i + 1;
		}
		return {stmts: out, dropped: dropped};
	}

	static function writeOnlyAssignment(stmt:IrExpr, writeOnlyLocals:Array<Int>):Null<IrExpr> {
		return switch (ExprNorm.stripMeta(stmt).kind) {
			case EBinOp(BOAssign, t, val):
				switch (ExprNorm.stripMeta(t).kind) {
					case ELocal(v) if (containsInt(writeOnlyLocals, v.id) && countWrites(val, v.id) == 0):
						val;
					case _:
						null;
				}
			case _:
				null;
		};
	}

	static function allWritesRewritable(stmts:Array<IrExpr>, from:Int, id:Int):Bool {
		var j = from;
		while (j < stmts.length) {
			if (!statementWritesRewritable(stmts[j], id)) {
				return false;
			}
			j = j + 1;
		}
		return true;
	}

	static function blockWritesRewritable(e:IrExpr, id:Int):Bool {
		return switch (ExprNorm.stripMeta(e).kind) {
			case EBlock(stmts):
				allWritesRewritable(stmts, 0, id);
			case _:
				countWrites(e, id) == 0;
		};
	}

	static function statementWritesRewritable(stmt:IrExpr, id:Int):Bool {
		return switch (ExprNorm.stripMeta(stmt).kind) {
			case EBinOp(BOAssign, t, val) if (isLocalTarget(t, id)):
				countWrites(val, id) == 0;
			case EBlock(stmts):
				allWritesRewritable(stmts, 0, id);
			case EIf(cond, thenBranch, elseBranch):
				countWrites(cond, id) == 0
				&& blockWritesRewritable(thenBranch, id)
				&& (elseBranch == null || blockWritesRewritable(elseBranch, id));
			case EWhile(cond, body, _):
				countWrites(cond, id) == 0 && blockWritesRewritable(body, id);
			case ERangeFor(_, startExpr, endExpr, body):
				countWrites(startExpr, id) == 0
				&& countWrites(endExpr, id) == 0
				&& blockWritesRewritable(body, id);
			case ESwitch(subject, cases, defaultBody, _):
				if (countWrites(subject, id) > 0) {
					false;
				} else {
					var ok = true;
					var ci = 0;
					while (ci < cases.length && ok) {
						var c = cases[ci];
						var vi = 0;
						while (vi < c.values.length && ok) {
							if (countWrites(c.values[vi], id) > 0) {
								ok = false;
							}
							vi = vi + 1;
						}
						if (ok && !blockWritesRewritable(c.body, id)) {
							ok = false;
						}
						ci = ci + 1;
					}
					ok && (defaultBody == null || blockWritesRewritable(defaultBody, id));
				}
			case ETry(body, catches):
				if (!blockWritesRewritable(body, id)) {
					false;
				} else {
					var ci = 0;
					while (ci < catches.length) {
						if (!blockWritesRewritable(catches[ci].body, id)) {
							return false;
						}
						ci = ci + 1;
					}
					true;
				}
			case _:
				countWrites(stmt, id) == 0;
		};
	}

	static function countReads(e:IrExpr, id:Int):Int {
		var count = 0;
		switch (e.kind) {
			case ELocal(v) if (v.id == id):
				count = 1;
			case EVar(v, init):
				if (v.id != id && init != null) {
					count = count + countReads(init, id);
				}
			case EBinOp(BOAssign, t, val):
				count = count + countReads(val, id);
				count = count + (isLocalTarget(t, id) ? 0 : countReads(t, id));
				return count;
			case EBinOp(BOAssignOp(_), t, val):
				count = count + countReads(val, id);
				count = count + countReads(t, id);
				return count;
			case EUnOp(UOIncrement, _, t) | EUnOp(UODecrement, _, t):
				count = count + countReads(t, id);
				return count;
			case _:
				ExprNorm.iterChildren(e, function(child:IrExpr) {
					count = count + countReads(child, id);
				});
		}
		return count;
	}

	static function countWrites(e:IrExpr, id:Int):Int {
		var count = 0;
		switch (e.kind) {
			case EBinOp(BOAssign, t, val):
				count = count + (isLocalTarget(t, id) ? 1 : countWrites(t, id));
				count = count + countWrites(val, id);
				return count;
			case EBinOp(BOAssignOp(_), t, val):
				count = count + (isLocalTarget(t, id) ? 1 : countWrites(t, id));
				count = count + countWrites(val, id);
				return count;
			case EUnOp(UOIncrement, _, t) | EUnOp(UODecrement, _, t):
				count = count + (isLocalTarget(t, id) ? 1 : countWrites(t, id));
				return count;
			case EVar(v, init):
				if (v.id != id && init != null) {
					count = count + countWrites(init, id);
				}
			case _:
				ExprNorm.iterChildren(e, function(child:IrExpr) {
					count = count + countWrites(child, id);
				});
		}
		return count;
	}

	static function isLocalTarget(t:IrExpr, id:Int):Bool {
		return switch (ExprNorm.stripMeta(t).kind) {
			case ELocal(v): v.id == id;
			case _: false;
		};
	}

	public static function isSideEffectFree(e:IrExpr):Bool {
		return switch (e.kind) {
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EFunction(_):
				true;
			case EMeta(_, inner):
				isSideEffectFree(inner);
			case ECast(inner, _, castKind):
				castKind == CKTransparent && isSideEffectFree(inner);
			case EField(subj, _, isStatic):
				isStatic && switch (ExprNorm.stripMeta(subj).kind) {
					case ETypeExpr(_): true;
					case _: false;
				};
			case EArray(_, _):
				false;
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (!isSideEffectFree(stmts[i])) {
						return false;
					}
					i = i + 1;
				}
				true;
			case EVar(_, init):
				init == null || isSideEffectFree(init);
			case EArrayDecl(elems):
				var i = 0;
				while (i < elems.length) {
					if (!isSideEffectFree(elems[i])) {
						return false;
					}
					i = i + 1;
				}
				true;
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (!isSideEffectFree(fields[i].expr)) {
						return false;
					}
					i = i + 1;
				}
				true;
			case _:
				false;
		};
	}

	static function containsInt(items:Array<Int>, value:Int):Bool {
		var i = 0;
		while (i < items.length) {
			if (items[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function addUniqueInt(items:Array<Int>, value:Int):Void {
		if (!containsInt(items, value)) {
			items.push(value);
		}
	}
}

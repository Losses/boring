package brbr.targets.rust;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrSpan;
import bir.IrModule.IrSymtab;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;

/** The static path a write reaches, plus the index expressions on the way. */
typedef WriteTarget = {
	path:String,
	extras:Array<IrExpr>
};

typedef TaintedPathEntry = {
	path:String,
	localIds:Array<Int>
};

/** Tainted locals per static path: a local whose value derives from a read. */
typedef AuditState = {
	tainted:Array<TaintedPathEntry>
};

/**
 * Rejects a compound operation on a shared static (policy P-1a).
 *
 * A ThreadSafeShared static is emitted as Mutex<T> or LazyLock<Mutex<T>>,
 * and every access takes the lock on its own. A function that reads a value
 * out of such a static and then writes a value derived from that read back
 * into it has two separate lock acquisitions with user work between them, so
 * another thread can interleave the read and the write.
 *
 * Pure Boring migration of `rustcompiler/RustStaticCompound.hx`
 * using `bir.IrAst`, `bir.IrModule.IrSymtab`, `CompileContext`, and typed Arrays.
 */
class RustStaticCompound {
	/** Member names whose call on a static receiver writes through the lock. */
	static final MUTATING_MEMBERS:Array<String> = [
		"add",
		"addByte",
		"addChar",
		"blit",
		"clear",
		"fill",
		"finish",
		"getBytes",
		"insert",
		"pop",
		"push",
		"remove",
		"removeAt",
		"resize",
		"reverse",
		"set",
		"shift",
		"sort",
		"splice",
		"unshift",
		"writeAscii"
	];

	/**
	 * Audits one function body. `isShared` answers whether a static field is a
	 * ThreadSafeShared realization. The caller supplies the realization check
	 * so this audit and the item renderer cannot disagree.
	 */
	public static function audit(
		body:Null<IrExpr>,
		symtab:IrSymtab,
		ctx:CompileContext,
		isShared:IrClassDecl->IrField->Bool
	):Void {
		if (body == null) {
			return;
		}
		final state:AuditState = {tainted: []};
		walk(body, state, symtab, ctx, isShared);
	}

	static function findStaticField(
		target:IrExpr,
		fieldName:String,
		isStatic:Bool,
		symtab:IrSymtab
	):Null<{cls:IrClassDecl, field:IrField}> {
		if (!isStatic) {
			return null;
		}
		final node = PolicyQueries.stripWrap(target);
		final fullName = switch (node.kind) {
			case ETypeExpr(name): name;
			case _: null;
		};
		if (fullName == null) {
			return null;
		}
		final cls = symtab.findClass(fullName);
		if (cls == null) {
			return null;
		}
		final field = PolicyQueries.findStaticField(cls, fieldName);
		if (field == null) {
			return null;
		}
		return {cls: cls, field: field};
	}

	static function walk(
		e:Null<IrExpr>,
		state:AuditState,
		symtab:IrSymtab,
		ctx:CompileContext,
		isShared:IrClassDecl->IrField->Bool
	):Void {
		if (e == null) {
			return;
		}
		final node = PolicyQueries.stripWrap(e);
		switch (node.kind) {
			case EFunction(nested):
				if (nested.body != null) {
					final nestedState:AuditState = {tainted: []};
					walk(nested.body, nestedState, symtab, ctx, isShared);
				}
				return;
			case EVar(v, init):
				if (init != null) {
					taint(v.id, init, state, symtab, isShared);
					walk(init, state, symtab, ctx, isShared);
				}
			case EBinOp(BOAssign, lhs, rhs):
				final target = writeTarget(lhs, symtab, isShared);
				if (target != null) {
					checkWrite(target.path, [rhs].concat(target.extras), lhs.span, state, symtab, ctx, isShared);
				} else {
					switch (PolicyQueries.stripWrap(lhs).kind) {
						case ELocal(v):
							taint(v.id, rhs, state, symtab, isShared);
						case _:
					}
				}
				walk(lhs, state, symtab, ctx, isShared);
				walk(rhs, state, symtab, ctx, isShared);
			case EBinOp(BOAssignOp(_), lhs, rhs):
				final target = writeTarget(lhs, symtab, isShared);
				if (target != null) {
					checkWrite(target.path, [rhs].concat(target.extras), lhs.span, state, symtab, ctx, isShared);
				}
				walk(lhs, state, symtab, ctx, isShared);
				walk(rhs, state, symtab, ctx, isShared);
			case ECall(fn, args):
				final receiver = mutatingReceiver(fn);
				if (receiver != null) {
					final target = writeTarget(receiver, symtab, isShared);
					if (target != null) {
						checkWrite(target.path, args.concat(target.extras), node.span, state, symtab, ctx, isShared);
					}
				}
				walk(fn, state, symtab, ctx, isShared);
				for (arg in args) {
					walk(arg, state, symtab, ctx, isShared);
				}
			case EIf(condition, ifBody, elseBody):
				walk(condition, state, symtab, ctx, isShared);
				walk(ifBody, state, symtab, ctx, isShared);
				if (elseBody != null) {
					walk(elseBody, state, symtab, ctx, isShared);
				}
			case EWhile(condition, body, _):
				walk(condition, state, symtab, ctx, isShared);
				walk(body, state, symtab, ctx, isShared);
			case ERangeFor(_, startExpr, endExpr, body):
				walk(startExpr, state, symtab, ctx, isShared);
				walk(endExpr, state, symtab, ctx, isShared);
				walk(body, state, symtab, ctx, isShared);
			case EBlock(statements):
				for (statement in statements) {
					walk(statement, state, symtab, ctx, isShared);
				}
			case ESwitch(subject, cases, defaultCase, _):
				walk(subject, state, symtab, ctx, isShared);
				for (branch in cases) {
					for (value in branch.values) {
						walk(value, state, symtab, ctx, isShared);
					}
					walk(branch.body, state, symtab, ctx, isShared);
				}
				if (defaultCase != null) {
					walk(defaultCase, state, symtab, ctx, isShared);
				}
			case ETry(tryBody, catches):
				walk(tryBody, state, symtab, ctx, isShared);
				for (caught in catches) {
					walk(caught.body, state, symtab, ctx, isShared);
				}
			case EReturn(value):
				if (value != null) {
					walk(value, state, symtab, ctx, isShared);
				}
			case EThrow(value):
				walk(value, state, symtab, ctx, isShared);
			case EMeta(_, inner):
				walk(inner, state, symtab, ctx, isShared);
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
			case EArray(target, index):
				walk(target, state, symtab, ctx, isShared);
				walk(index, state, symtab, ctx, isShared);
			case EBinOp(_, lhs, rhs):
				walk(lhs, state, symtab, ctx, isShared);
				walk(rhs, state, symtab, ctx, isShared);
			case EUnOp(_, _, operand):
				walk(operand, state, symtab, ctx, isShared);
			case EField(target, _, _):
				walk(target, state, symtab, ctx, isShared);
			case ENew(_, _, args):
				for (arg in args) {
					walk(arg, state, symtab, ctx, isShared);
				}
			case ECast(expr, _, _):
				walk(expr, state, symtab, ctx, isShared);
			case EArrayDecl(elements):
				for (el in elements) {
					walk(el, state, symtab, ctx, isShared);
				}
			case EObjectDecl(_, fields):
				for (f in fields) {
					walk(f.expr, state, symtab, ctx, isShared);
				}
			case EEnumIndex(expr):
				walk(expr, state, symtab, ctx, isShared);
			case EEnumParameter(expr, _, _, _):
				walk(expr, state, symtab, ctx, isShared);
		}
	}

	static function writeTarget(e:IrExpr, symtab:IrSymtab, isShared:IrClassDecl->IrField->Bool):Null<WriteTarget> {
		final node = PolicyQueries.stripWrap(e);
		return switch (node.kind) {
			case EField(target, fieldName, true):
				final sf = findStaticField(target, fieldName, true, symtab);
				if (sf != null && isShared(sf.cls, sf.field)) {
					{path: staticKey(sf.cls, sf.field), extras: []};
				} else {
					null;
				}
			case EArray(container, index):
				final root = staticRoot(container, symtab, isShared);
				if (root == null) null else {path: root.path, extras: [index].concat(root.extras)};
			case EField(subject, _, false):
				staticRoot(subject, symtab, isShared);
			case _:
				null;
		};
	}

	static function staticRoot(e:IrExpr, symtab:IrSymtab, isShared:IrClassDecl->IrField->Bool):Null<WriteTarget> {
		final node = PolicyQueries.stripWrap(e);
		return switch (node.kind) {
			case EField(target, fieldName, true):
				final sf = findStaticField(target, fieldName, true, symtab);
				if (sf != null && isShared(sf.cls, sf.field)) {
					{path: staticKey(sf.cls, sf.field), extras: []};
				} else {
					null;
				}
			case EArray(container, index):
				final inner = staticRoot(container, symtab, isShared);
				if (inner == null) null else {path: inner.path, extras: [index].concat(inner.extras)};
			case _:
				null;
		};
	}

	static function mutatingReceiver(fn:IrExpr):Null<IrExpr> {
		final node = PolicyQueries.stripWrap(fn);
		return switch (node.kind) {
			case EField(receiver, fieldName, false) if (MUTATING_MEMBERS.indexOf(fieldName) >= 0):
				receiver;
			case _:
				null;
		};
	}

	static function taint(
		id:Int,
		value:Null<IrExpr>,
		state:AuditState,
		symtab:IrSymtab,
		isShared:IrClassDecl->IrField->Bool
	):Void {
		if (value == null) {
			return;
		}
		for (path in pathsReadBy(value, state, symtab, isShared)) {
			var idx = -1;
			var i = 0;
			while (i < state.tainted.length) {
				if (state.tainted[i].path == path) {
					idx = i;
					break;
				}
				i = i + 1;
			}
			if (idx < 0) {
				idx = state.tainted.length;
				state.tainted.push({path: path, localIds: []});
			}
			if (state.tainted[idx].localIds.indexOf(id) < 0) {
				state.tainted[idx].localIds.push(id);
			}
		}
	}

	static function checkWrite(
		path:String,
		values:Array<IrExpr>,
		span:IrSpan,
		state:AuditState,
		symtab:IrSymtab,
		ctx:CompileContext,
		isShared:IrClassDecl->IrField->Bool
	):Void {
		for (value in values) {
			if (value == null) {
				continue;
			}
			if (pathsReadBy(value, state, symtab, isShared).indexOf(path) >= 0) {
				ctx.error(ruleText(path), span);
				return;
			}
		}
	}

	static function pathsReadBy(
		e:IrExpr,
		state:AuditState,
		symtab:IrSymtab,
		isShared:IrClassDecl->IrField->Bool
	):Array<String> {
		final out:Array<String> = [];
		collectReads(e, out, state, symtab, isShared);
		return out;
	}

	static function addUnique(out:Array<String>, path:String):Void {
		if (out.indexOf(path) < 0) {
			out.push(path);
		}
	}

	static function collectReads(
		e:Null<IrExpr>,
		out:Array<String>,
		state:AuditState,
		symtab:IrSymtab,
		isShared:IrClassDecl->IrField->Bool
	):Void {
		if (e == null) {
			return;
		}
		final node = PolicyQueries.stripWrap(e);
		switch (node.kind) {
			case EFunction(_):
				return;
			case EField(target, fieldName, true):
				final sf = findStaticField(target, fieldName, true, symtab);
				if (sf != null && isShared(sf.cls, sf.field)) {
					addUnique(out, staticKey(sf.cls, sf.field));
				}
			case ELocal(v):
				for (entry in state.tainted) {
					if (entry.localIds.indexOf(v.id) >= 0) {
						addUnique(out, entry.path);
					}
				}
			case ECall(fn, args):
				if (mutatingReceiver(fn) != null) {
					for (arg in args) {
						collectReads(arg, out, state, symtab, isShared);
					}
					return;
				}
				collectReads(fn, out, state, symtab, isShared);
				for (arg in args) {
					collectReads(arg, out, state, symtab, isShared);
				}
			case EConst(_) | ETypeExpr(_) | EBreak | EContinue:
			case EArray(target, index):
				collectReads(target, out, state, symtab, isShared);
				collectReads(index, out, state, symtab, isShared);
			case EBinOp(_, lhs, rhs):
				collectReads(lhs, out, state, symtab, isShared);
				collectReads(rhs, out, state, symtab, isShared);
			case EUnOp(_, _, operand):
				collectReads(operand, out, state, symtab, isShared);
			case EField(target, _, false):
				collectReads(target, out, state, symtab, isShared);
			case ENew(_, _, args):
				for (arg in args) {
					collectReads(arg, out, state, symtab, isShared);
				}
			case EVar(_, init):
				if (init != null) {
					collectReads(init, out, state, symtab, isShared);
				}
			case EBlock(stmts):
				for (s in stmts) {
					collectReads(s, out, state, symtab, isShared);
				}
			case EIf(cond, thenBranch, elseBranch):
				collectReads(cond, out, state, symtab, isShared);
				collectReads(thenBranch, out, state, symtab, isShared);
				if (elseBranch != null) {
					collectReads(elseBranch, out, state, symtab, isShared);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				collectReads(startExpr, out, state, symtab, isShared);
				collectReads(endExpr, out, state, symtab, isShared);
				collectReads(body, out, state, symtab, isShared);
			case EWhile(cond, body, _):
				collectReads(cond, out, state, symtab, isShared);
				collectReads(body, out, state, symtab, isShared);
			case ESwitch(subject, cases, defaultBody, _):
				collectReads(subject, out, state, symtab, isShared);
				for (c in cases) {
					for (v in c.values) {
						collectReads(v, out, state, symtab, isShared);
					}
					collectReads(c.body, out, state, symtab, isShared);
				}
				if (defaultBody != null) {
					collectReads(defaultBody, out, state, symtab, isShared);
				}
			case ETry(body, catches):
				collectReads(body, out, state, symtab, isShared);
				for (c in catches) {
					collectReads(c.body, out, state, symtab, isShared);
				}
			case EReturn(value):
				if (value != null) {
					collectReads(value, out, state, symtab, isShared);
				}
			case EThrow(value):
				collectReads(value, out, state, symtab, isShared);
			case ECast(expr, _, _):
				collectReads(expr, out, state, symtab, isShared);
			case EArrayDecl(elements):
				for (el in elements) {
					collectReads(el, out, state, symtab, isShared);
				}
			case EObjectDecl(_, fields):
				for (f in fields) {
					collectReads(f.expr, out, state, symtab, isShared);
				}
			case EMeta(_, inner):
				collectReads(inner, out, state, symtab, isShared);
			case EEnumIndex(expr):
				collectReads(expr, out, state, symtab, isShared);
			case EEnumParameter(expr, _, _, _):
				collectReads(expr, out, state, symtab, isShared);
		}
	}

	static function staticKey(cls:IrClassDecl, field:IrField):String {
		return cls.fullName + "." + field.name;
	}

	/** The diagnostic text: what happened, why it is unsafe, and the fix. */
	public static function ruleText(label:String):String {
		return "static "
			+ label
			+ " is shared through a Mutex and this function writes a value derived from a read of it. Each access takes the lock on its own, so the read and the write are separate operations and another thread can interleave them. Build the new value once and assign the static in a single write, or move the read into a separate function. (P-1a compound operation)";
	}
}

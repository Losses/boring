package brbr.passes;

import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypeDecl;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Normalizes Beep-style enum tag switches (`ESwitch(enumVal, [ICString(tagName)])`)
 * into the canonical Boring ADT switch form (`ESwitch(EEnumIndex(enumVal), [EEnumIndex(ICInt(ctorIdx))])`)
 * consumed by the Kotlin, Dart, and Swift targets.
 */
class EnumSwitchNormPass {
	public static var lastNormalizedCount:Int = 0;

	public static function run(view:IrView, ctx:CompileContext):Void {
		var count = 0;
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				count = count + normDecl(mod.decls[di], view);
				di = di + 1;
			}
			mi = mi + 1;
		}
		lastNormalizedCount = count;
	}

	static function normDecl(decl:IrTypeDecl, view:IrView):Int {
		var count = 0;
		switch (decl) {
			case IDClass(d):
				if (d.ctor != null) {
					count = count + normField(d.ctor, view);
				}
				var fi = 0;
				while (fi < d.fields.length) {
					count = count + normField(d.fields[fi], view);
					fi = fi + 1;
				}
				var si = 0;
				while (si < d.statics.length) {
					count = count + normField(d.statics[si], view);
					si = si + 1;
				}
			case IDAbstract(d):
				var fi = 0;
				while (fi < d.fields.length) {
					count = count + normField(d.fields[fi], view);
					fi = fi + 1;
				}
				var ai = 0;
				while (ai < d.statics.length) {
					count = count + normField(d.statics[ai], view);
					ai = ai + 1;
				}
			case IDEnum(_), IDInterface(_), IDTypedef(_):
		}
		return count;
	}

	static function normField(field:IrField, view:IrView):Int {
		var count = 0;
		switch (field.kind) {
			case IFKVar(_, _):
				if (field.init != null) {
					var r = normExpr(field.init, view);
					field.init = r.expr;
					count = count + r.count;
				}
			case IFKMethod(func):
				if (func.body != null) {
					var r = normExpr(func.body, view);
					func.body = r.expr;
					count = count + r.count;
				}
		}
		return count;
	}

	static function enumFullNameOf(ty:IrType):Null<String> {
		return switch (ty) {
			case TEnum(fullName, _): fullName;
			case TAbstract(_, _, underlying): enumFullNameOf(underlying);
			case TTypedef(_, _, _, target): enumFullNameOf(target);
			case TNull(inner): enumFullNameOf(inner);
			case _: null;
		};
	}

	static function findCtorIndex(en:IrEnumDecl, name:String):Int {
		var i = 0;
		while (i < en.ctors.length) {
			if (en.ctors[i].name == name) {
				return en.ctors[i].index;
			}
			i = i + 1;
		}
		return -1;
	}

	static function mkExpr(kind:IrExprKind, ty:IrType, template:IrExpr):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: template.span,
			floatRole: template.floatRole,
			useMode: template.useMode
		};
	}

	static function tryNormEnumSwitch(
		subject:IrExpr,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		isExhaustive:Bool,
		outer:IrExpr,
		view:IrView
	):Null<IrExpr> {
		if (cases.length == 0) {
			return null;
		}
		var enFull = enumFullNameOf(subject.ty);
		if (enFull == null) {
			return null;
		}
		var en = view.getEnum(enFull);
		if (en == null) {
			return null;
		}
		var newCases:Array<IrSwitchCase> = [];
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			if (c.values.length == 0) {
				return null;
			}
			var newVals:Array<IrExpr> = [];
			var vi = 0;
			while (vi < c.values.length) {
				var v = c.values[vi];
				var tagName:Null<String> = switch (v.kind) {
					case EConst(ICString(s)): s;
					case _: null;
				};
				if (tagName == null) {
					return null;
				}
				var idx = findCtorIndex(en, tagName);
				if (idx < 0) {
					return null;
				}
				var intExpr = mkExpr(EConst(ICInt(idx)), TInt(32), v);
				newVals.push(mkExpr(EEnumIndex(intExpr), TInt(32), v));
				vi = vi + 1;
			}
			newCases.push({
				values: newVals,
				body: c.body,
				span: c.span
			});
			ci = ci + 1;
		}
		var newSubj = mkExpr(EEnumIndex(subject), TInt(32), subject);
		return mkExpr(ESwitch(newSubj, newCases, defaultBody, isExhaustive), outer.ty, outer);
	}

	static function normExpr(expr:IrExpr, view:IrView):{expr:IrExpr, count:Int} {
		var count = 0;
		var kind = expr.kind;
		var newKind:IrExprKind = switch (kind) {
			case EConst(_), ELocal(_), ETypeExpr(_), EBreak, EContinue:
				kind;
			case EBlock(stmts):
				var out:Array<IrExpr> = [];
				var i = 0;
				while (i < stmts.length) {
					var r = normExpr(stmts[i], view);
					out.push(r.expr);
					count = count + r.count;
					i = i + 1;
				}
				EBlock(out);
			case EVar(v, init):
				if (init != null) {
					var r = normExpr(init, view);
					count = count + r.count;
					EVar(v, r.expr);
				} else {
					kind;
				}
			case EIf(cond, thenB, elseB):
				var rc = normExpr(cond, view);
				var rt = normExpr(thenB, view);
				count = count + rc.count + rt.count;
				if (elseB != null) {
					var re = normExpr(elseB, view);
					count = count + re.count;
					EIf(rc.expr, rt.expr, re.expr);
				} else {
					EIf(rc.expr, rt.expr, null);
				}
			case EWhile(cond, body, isDoWhile):
				var rc = normExpr(cond, view);
				var rb = normExpr(body, view);
				count = count + rc.count + rb.count;
				EWhile(rc.expr, rb.expr, isDoWhile);
			case ERangeFor(v, s, e, body):
				var rs = normExpr(s, view);
				var re = normExpr(e, view);
				var rb = normExpr(body, view);
				count = count + rs.count + re.count + rb.count;
				ERangeFor(v, rs.expr, re.expr, rb.expr);
			case ESwitch(subj, cases, defBody, isEx):
				var rs = normExpr(subj, view);
				count = count + rs.count;
				var nCases:Array<IrSwitchCase> = [];
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					var nVals:Array<IrExpr> = [];
					var vi = 0;
					while (vi < c.values.length) {
						var rv = normExpr(c.values[vi], view);
						nVals.push(rv.expr);
						count = count + rv.count;
						vi = vi + 1;
					}
					var rb = normExpr(c.body, view);
					count = count + rb.count;
					nCases.push({
						values: nVals,
						body: rb.expr,
						span: c.span
					});
					ci = ci + 1;
				}
				var nDef:Null<IrExpr> = null;
				if (defBody != null) {
					var rd = normExpr(defBody, view);
					nDef = rd.expr;
					count = count + rd.count;
				}
				var converted = tryNormEnumSwitch(rs.expr, nCases, nDef, isEx, expr, view);
				if (converted != null) {
					count = count + 1;
					converted.kind;
				} else {
					ESwitch(rs.expr, nCases, nDef, isEx);
				}
			case EReturn(val):
				if (val != null) {
					var r = normExpr(val, view);
					count = count + r.count;
					EReturn(r.expr);
				} else {
					kind;
				}
			case EThrow(val):
				var r = normExpr(val, view);
				count = count + r.count;
				EThrow(r.expr);
			case ETry(body, catches):
				var rb = normExpr(body, view);
				count = count + rb.count;
				var nCatches = [];
				var ci = 0;
				while (ci < catches.length) {
					var c = catches[ci];
					var rc = normExpr(c.body, view);
					count = count + rc.count;
					nCatches.push({local: c.local, body: rc.expr, span: c.span});
					ci = ci + 1;
				}
				ETry(rb.expr, nCatches);
			case EFunction(fn):
				var ai = 0;
				while (ai < fn.args.length) {
					if (fn.args[ai].defaultExpr != null) {
						var ra = normExpr(fn.args[ai].defaultExpr, view);
						count = count + ra.count;
						fn.args[ai].defaultExpr = ra.expr;
					}
					ai = ai + 1;
				}
				if (fn.body != null) {
					var rb = normExpr(fn.body, view);
					count = count + rb.count;
					fn.body = rb.expr;
				}
				EFunction(fn);
			case EBinOp(op, lhs, rhs):
				var rl = normExpr(lhs, view);
				var rr = normExpr(rhs, view);
				count = count + rl.count + rr.count;
				EBinOp(op, rl.expr, rr.expr);
			case EUnOp(op, post, inner):
				var r = normExpr(inner, view);
				count = count + r.count;
				EUnOp(op, post, r.expr);
			case ECall(callee, args):
				var rc = normExpr(callee, view);
				count = count + rc.count;
				var nArgs:Array<IrExpr> = [];
				var ai = 0;
				while (ai < args.length) {
					var ra = normExpr(args[ai], view);
					nArgs.push(ra.expr);
					count = count + ra.count;
					ai = ai + 1;
				}
				ECall(rc.expr, nArgs);
			case EField(target, name, isStatic):
				var r = normExpr(target, view);
				count = count + r.count;
				EField(r.expr, name, isStatic);
			case EArray(target, index):
				var rt = normExpr(target, view);
				var ri = normExpr(index, view);
				count = count + rt.count + ri.count;
				EArray(rt.expr, ri.expr);
			case EArrayDecl(elems):
				var out:Array<IrExpr> = [];
				var i = 0;
				while (i < elems.length) {
					var r = normExpr(elems[i], view);
					out.push(r.expr);
					count = count + r.count;
					i = i + 1;
				}
				EArrayDecl(out);
			case EObjectDecl(typeId, fields):
				var out = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					var r = normExpr(f.expr, view);
					count = count + r.count;
					out.push({name: f.name, expr: r.expr, span: f.span});
					i = i + 1;
				}
				EObjectDecl(typeId, out);
			case ENew(fullName, typeArgs, args):
				var nArgs:Array<IrExpr> = [];
				var ai = 0;
				while (ai < args.length) {
					var ra = normExpr(args[ai], view);
					nArgs.push(ra.expr);
					count = count + ra.count;
					ai = ai + 1;
				}
				ENew(fullName, typeArgs, nArgs);
			case ECast(inner, targetTy, castKind):
				var r = normExpr(inner, view);
				count = count + r.count;
				ECast(r.expr, targetTy, castKind);
			case EEnumIndex(inner):
				var r = normExpr(inner, view);
				count = count + r.count;
				EEnumIndex(r.expr);
			case EEnumParameter(inner, enName, ctorName, idx):
				var r = normExpr(inner, view);
				count = count + r.count;
				EEnumParameter(r.expr, enName, ctorName, idx);
			case EMeta(meta, inner):
				var r = normExpr(inner, view);
				count = count + r.count;
				EMeta(meta, r.expr);
		};
		return {expr: mkExpr(newKind, expr.ty, expr), count: count};
	}
}

package brbr.passes;

import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrTypeDecl;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Normalizes trailing value expressions in non-void method/function bodies
 * into explicit `EReturn(expr)` nodes in Layer 2 BIR so individual target
 * backends do not duplicate nested-block tail-return wrapping logic.
 */
class TailReturnNormPass {
	public static var lastWrappedCount:Int = 0;

	static function isIifeTarget(ctx:CompileContext):Bool {
		return ctx.usesIifeTailReturn();
	}

	public static function run(view:IrView, ctx:CompileContext):Void {
		var iife = isIifeTarget(ctx);
		var count = 0;
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				count = count + normDecl(mod.decls[di], iife);
				di = di + 1;
			}
			mi = mi + 1;
		}
		lastWrappedCount = count;
	}

	static function isVoidTy(ty:IrType):Bool {
		return switch (ty) {
			case TVoid: true;
			case TAbstract("Void", _, _): true;
			case _: false;
		};
	}

	static function normDecl(decl:IrTypeDecl, iife:Bool):Int {
		var count = 0;
		switch (decl) {
			case IDClass(d):
				if (d.ctor != null) {
					count = count + normField(d.ctor, iife);
				}
				var fi = 0;
				while (fi < d.fields.length) {
					count = count + normField(d.fields[fi], iife);
					fi = fi + 1;
				}
				var si = 0;
				while (si < d.statics.length) {
					count = count + normField(d.statics[si], iife);
					si = si + 1;
				}
			case IDAbstract(d):
				var afi = 0;
				while (afi < d.fields.length) {
					count = count + normField(d.fields[afi], iife);
					afi = afi + 1;
				}
				var ai = 0;
				while (ai < d.statics.length) {
					count = count + normField(d.statics[ai], iife);
					ai = ai + 1;
				}
			case IDEnum(_), IDInterface(_), IDTypedef(_):
		}
		return count;
	}

	static function normField(field:IrField, iife:Bool):Int {
		return switch (field.kind) {
			case IFKMethod(func):
				if (func.body != null) {
					var nested = normNested(func.body, iife);
					var total = nested.count;
					var body = nested.expr;
					if (!isVoidTy(func.retTy)) {
						var r = wrapTailExpr(body);
						body = r.expr;
						total = total + r.count;
					}
					func.body = body;
					total;
				} else {
					0;
				}
			case IFKVar(_, _):
				if (field.init != null) {
					var r = normNested(field.init, iife);
					field.init = r.expr;
					r.count;
				} else {
					0;
				}
		};
	}

	static function mkExpr(orig:IrExpr, kind:IrExprKind):IrExpr {
		return {
			kind: kind,
			ty: orig.ty,
			span: orig.span,
			floatRole: orig.floatRole,
			useMode: orig.useMode
		};
	}

	static function normNested(expr:IrExpr, iife:Bool):{expr:IrExpr, count:Int} {
		return switch (expr.kind) {
			case EBlock(stmts):
				var changed = 0;
				var out = [];
				for (s in stmts) {
					var r = normNested(s, iife);
					changed = changed + r.count;
					out.push(r.expr);
				}
				{expr: changed > 0 ? mkExpr(expr, EBlock(out)) : expr, count: changed};
			case EVar(v, init) if (init != null):
				var r = normNested(init, iife);
				var newInit = r.expr;
				var changed = r.count;
				if (iife && !isVoidTy(newInit.ty)) {
					switch (newInit.kind) {
						case EBlock(_) | ESwitch(_, _, _, _):
							var wr = wrapTailExpr(newInit);
							newInit = wr.expr;
							changed = changed + wr.count;
						case _:
					}
				}
				{expr: changed > 0 ? mkExpr(expr, EVar(v, newInit)) : expr, count: changed};
			case EReturn(val) if (val != null):
				var r = normNested(val, iife);
				var newVal = r.expr;
				var changed = r.count;
				if (iife && !isVoidTy(newVal.ty)) {
					switch (newVal.kind) {
						case EBlock(_) | ESwitch(_, _, _, _):
							var wr = wrapTailExpr(newVal);
							newVal = wr.expr;
							changed = changed + wr.count;
						case _:
					}
				}
				{expr: changed > 0 ? mkExpr(expr, EReturn(newVal)) : expr, count: changed};
			case EFunction(fn):
				var total = 0;
				var ai = 0;
				while (ai < fn.args.length) {
					if (fn.args[ai].defaultExpr != null) {
						var dr = normNested(fn.args[ai].defaultExpr, iife);
						fn.args[ai].defaultExpr = dr.expr;
						total = total + dr.count;
					}
					ai = ai + 1;
				}
				if (fn.body != null) {
					var r = normNested(fn.body, iife);
					total = total + r.count;
					var newBody = r.expr;
					if (!isVoidTy(fn.retTy)) {
						var wr = wrapTailExpr(newBody);
						newBody = wr.expr;
						total = total + wr.count;
					}
					fn.body = newBody;
				}
				{expr: expr, count: total};
			case ESwitch(subj, cases, def, isExh):
				var sr = normNested(subj, iife);
				var changed = sr.count;
				var newCases = [];
				for (c in cases) {
					var cr = normNested(c.body, iife);
					changed = changed + cr.count;
					newCases.push({values: c.values, span: c.span, body: cr.expr});
				}
				var newDef = def;
				if (def != null) {
					var dr = normNested(def, iife);
					changed = changed + dr.count;
					newDef = dr.expr;
				}
				{expr: changed > 0 ? mkExpr(expr, ESwitch(sr.expr, newCases, newDef, isExh)) : expr, count: changed};
			case EIf(cond, tb, eb):
				var cr = normNested(cond, iife);
				var tr = normNested(tb, iife);
				var changed = cr.count + tr.count;
				var newEb = eb;
				if (eb != null) {
					var er = normNested(eb, iife);
					changed = changed + er.count;
					newEb = er.expr;
				}
				{expr: changed > 0 ? mkExpr(expr, EIf(cr.expr, tr.expr, newEb)) : expr, count: changed};
			case ECall(callee, args):
				var cr = normNested(callee, iife);
				var changed = cr.count;
				var newArgs = [];
				for (a in args) {
					var ar = normNested(a, iife);
					changed = changed + ar.count;
					newArgs.push(ar.expr);
				}
				{expr: changed > 0 ? mkExpr(expr, ECall(cr.expr, newArgs)) : expr, count: changed};
			case EWhile(cond, body, isDoWhile):
				var cr = normNested(cond, iife);
				var br = normNested(body, iife);
				var changed = cr.count + br.count;
				{expr: changed > 0 ? mkExpr(expr, EWhile(cr.expr, br.expr, isDoWhile)) : expr, count: changed};
			case ERangeFor(iterVar, startExpr, endExpr, body):
				var sr = normNested(startExpr, iife);
				var er = normNested(endExpr, iife);
				var br = normNested(body, iife);
				var changed = sr.count + er.count + br.count;
				{expr: changed > 0 ? mkExpr(expr, ERangeFor(iterVar, sr.expr, er.expr, br.expr)) : expr, count: changed};
			case ETry(body, catches):
				var br = normNested(body, iife);
				var changed = br.count;
				var newCatches = [];
				for (ct in catches) {
					var cr = normNested(ct.body, iife);
					changed = changed + cr.count;
					newCatches.push({local: ct.local, body: cr.expr, span: ct.span});
				}
				{expr: changed > 0 ? mkExpr(expr, ETry(br.expr, newCatches)) : expr, count: changed};
			case EMeta(meta, inner):
				var ir = normNested(inner, iife);
				{expr: ir.count > 0 ? mkExpr(expr, EMeta(meta, ir.expr)) : expr, count: ir.count};
			case _:
				var changed = 0;
				var mapped = ExprNorm.mapChildren(expr, function(child) {
					var r = normNested(child, iife);
					changed = changed + r.count;
					return r.expr;
				});
				{expr: changed > 0 ? mapped : expr, count: changed};
		};
	}

	static function wrapTailExpr(expr:IrExpr):{expr:IrExpr, count:Int} {
		return switch (expr.kind) {
			case EBlock(stmts) if (stmts.length > 0):
				var lastIdx = stmts.length - 1;
				var r = wrapTailExpr(stmts[lastIdx]);
				if (r.count == 0) {
					{expr: expr, count: 0};
				} else {
					var out = stmts.copy();
					out[lastIdx] = r.expr;
					{
						expr: {
							kind: EBlock(out),
							ty: expr.ty,
							span: expr.span,
							floatRole: expr.floatRole,
							useMode: expr.useMode
						},
						count: r.count
					};
				}
			case EMeta(meta, inner):
				var r = wrapTailExpr(inner);
				if (r.count == 0) {
					{expr: expr, count: 0};
				} else {
					{
						expr: {
							kind: EMeta(meta, r.expr),
							ty: expr.ty,
							span: expr.span,
							floatRole: expr.floatRole,
							useMode: expr.useMode
						},
						count: r.count
					};
				}
			case ESwitch(subj, cases, defaultCase, isExhaustive):
				var changed = 0;
				var newCases = [];
				for (c in cases) {
					var cr = wrapTailExpr(c.body);
					changed = changed + cr.count;
					newCases.push({
						values: c.values,
						span: c.span,
						body: cr.expr
					});
				}
				var newDef = defaultCase;
				if (defaultCase != null) {
					var dr = wrapTailExpr(defaultCase);
					changed = changed + dr.count;
					newDef = dr.expr;
				}
				if (changed == 0) {
					{expr: expr, count: 0};
				} else {
					{
						expr: {
							kind: ESwitch(subj, newCases, newDef, isExhaustive),
							ty: expr.ty,
							span: expr.span,
							floatRole: expr.floatRole,
							useMode: expr.useMode
						},
						count: changed
					};
				}
			case EIf(cond, thenB, elseB) if (elseB != null):
				var tr = wrapTailExpr(thenB);
				var er = wrapTailExpr(elseB);
				var changed = tr.count + er.count;
				if (changed == 0) {
					{expr: expr, count: 0};
				} else {
					{
						expr: {
							kind: EIf(cond, tr.expr, er.expr),
							ty: expr.ty,
							span: expr.span,
							floatRole: expr.floatRole,
							useMode: expr.useMode
						},
						count: changed
					};
				}
			case ETry(body, catches):
				var br = wrapTailExpr(body);
				var changed = br.count;
				var newCatches = [];
				for (ct in catches) {
					var cr = wrapTailExpr(ct.body);
					changed = changed + cr.count;
					newCatches.push({local: ct.local, body: cr.expr, span: ct.span});
				}
				if (changed == 0) {
					{expr: expr, count: 0};
				} else {
					{
						expr: {
							kind: ETry(br.expr, newCatches),
							ty: expr.ty,
							span: expr.span,
							floatRole: expr.floatRole,
							useMode: expr.useMode
						},
						count: changed
					};
				}
			case EBlock(_), EReturn(_), EThrow(_), EBreak, EContinue, EVar(_, _),
				EWhile(_, _, _), ERangeFor(_, _, _, _),
				EIf(_, _, _):
				{expr: expr, count: 0};
			case EBinOp(BOAssign, _, _) if (isVoidTy(expr.ty)):
				{expr: expr, count: 0};
			case _:
				{
					expr: {
						kind: EReturn(expr),
						ty: TVoid,
						span: expr.span,
						floatRole: expr.floatRole,
						useMode: expr.useMode
					},
					count: 1
				};
		};
	}
}

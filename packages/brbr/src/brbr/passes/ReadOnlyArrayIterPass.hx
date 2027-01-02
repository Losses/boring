package brbr.passes;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.UseMode;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Normalizes typer's `ReadOnlyArray` iterator while-loop pattern:
 *   `while (target.iterator()) { var item: T; ...body }`
 * into a standard index loop matching `Array<T>` lowering:
 *   `{ var _g = 0; var _g1 = target; while (_g < _g1.length) { var item = _g1[_g++]; ...body } }`
 *
 * Keeps `packages/typer` unchanged while ensuring all 5 brbr targets compile
 * `for (item in roArray)` identically.
 */
class ReadOnlyArrayIterPass {
	public static var lastExpandedCount:Int = 0;

	var nextVarId:Int;
	public var expandedCount:Int;

	public function new(startVarId:Int = -1) {
		this.nextVarId = startVarId;
		this.expandedCount = 0;
	}

	public static function run(view:IrView, ctx:CompileContext):Void {
		var pass = new ReadOnlyArrayIterPass(scanMaxVarId(view.program) + 1);
		view.program = pass.expandProgramReturning(view.program, view.symtab);
		lastExpandedCount = pass.expandedCount;
	}

	public function expandProgramReturning(program:IrProgram, symtab:IrSymtab):IrProgram {
		if (nextVarId < 0) {
			nextVarId = scanMaxVarId(program) + 1;
		}
		var mi = 0;
		while (mi < program.modules.length) {
			var di = 0;
			while (di < program.modules[mi].decls.length) {
				var updated = switch (program.modules[mi].decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							d.ctor = expandField(d.ctor, symtab);
						}
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							d.ctor = expandField(d.ctor, symtab);
						}
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDInterface(d);
					case IDAbstract(d):
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDAbstract(d);
					case other:
						other;
				};
				program.modules[mi].decls[di] = updated;
				di = di + 1;
			}
			mi = mi + 1;
		}
		return program;
	}

	function expandFields(fields:Array<IrField>, symtab:IrSymtab):Array<IrField> {
		var i = 0;
		while (i < fields.length) {
			fields[i] = expandField(fields[i], symtab);
			i = i + 1;
		}
		return fields;
	}

	function expandField(field:IrField, symtab:IrSymtab):IrField {
		if (field.init != null) {
			field.init = walk(field.init, symtab);
		}
		switch (field.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				if (func.body != null) {
					func.body = walk(func.body, symtab);
					field.kind = IFKMethod(func);
				}
		}
		return field;
	}

	static function isReadOnlyArrayType(ty:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(ty, symtab)) {
			case TClass(fullName, params) if ((fullName == "std.ReadOnlyArray" || fullName == "ReadOnlyArray") && params.length == 1):
				true;
			case _:
				false;
		};
	}

	function matchReadOnlyTarget(cond:IrExpr, symtab:IrSymtab):Null<IrExpr> {
		return switch (cond.kind) {
			case ECall(callee, args) if (args.length == 0):
				switch (callee.kind) {
					case EField(target, "iterator", false) if (isReadOnlyArrayType(target.ty, symtab)):
						target;
					case _: null;
				}
			case _: null;
		};
	}

	function walk(e:IrExpr, symtab:IrSymtab):IrExpr {
		switch (e.kind) {
			case EWhile(cond, body, false):
				var target = matchReadOnlyTarget(cond, symtab);
				if (target != null) {
					switch (body.kind) {
						case EBlock(stmts) if (stmts.length >= 1):
							switch (stmts[0].kind) {
								case EVar(itemVar, null):
									expandedCount = expandedCount + 1;
									var walkedTarget = walk(target, symtab);
									var rest:Array<IrExpr> = [];
									var ri = 1;
									while (ri < stmts.length) {
										rest.push(walk(stmts[ri], symtab));
										ri = ri + 1;
									}
									return lowerToIndexLoop(walkedTarget, itemVar, rest, e.span);
								case _:
							}
						case _:
					}
				}
				return mkExpr(EWhile(walk(cond, symtab), walk(body, symtab), false), e.ty, e.span);
			case EWhile(cond, body, isDo):
				return mkExpr(EWhile(walk(cond, symtab), walk(body, symtab), isDo), e.ty, e.span);
			case EBlock(stmts):
				return mkExpr(EBlock(walkAll(stmts, symtab)), e.ty, e.span);
			case EVar(v, init):
				return mkExpr(EVar(v, init != null ? walk(init, symtab) : null), e.ty, e.span);
			case EIf(cond, thenB, elseB):
				return mkExpr(EIf(walk(cond, symtab), walk(thenB, symtab), elseB != null ? walk(elseB, symtab) : null), e.ty, e.span);
			case EReturn(val):
				return mkExpr(EReturn(val != null ? walk(val, symtab) : null), e.ty, e.span);
			case EThrow(val):
				return mkExpr(EThrow(walk(val, symtab)), e.ty, e.span);
			case ECall(callee, args):
				return mkExpr(ECall(walk(callee, symtab), walkAll(args, symtab)), e.ty, e.span);
			case EField(target, name, isStatic):
				return mkExpr(EField(walk(target, symtab), name, isStatic), e.ty, e.span);
			case EArray(target, idx):
				return mkExpr(EArray(walk(target, symtab), walk(idx, symtab)), e.ty, e.span);
			case EArrayDecl(elems):
				return mkExpr(EArrayDecl(walkAll(elems, symtab)), e.ty, e.span);
			case EObjectDecl(typeId, fields):
				var out = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					out.push({name: f.name, expr: walk(f.expr, symtab), span: f.span});
					i = i + 1;
				}
				return mkExpr(EObjectDecl(typeId, out), e.ty, e.span);
			case EBinOp(op, lhs, rhs):
				return mkExpr(EBinOp(op, walk(lhs, symtab), walk(rhs, symtab)), e.ty, e.span);
			case EUnOp(op, post, operand):
				return mkExpr(EUnOp(op, post, walk(operand, symtab)), e.ty, e.span);
			case ENew(cls, tps, args):
				return mkExpr(ENew(cls, tps, walkAll(args, symtab)), e.ty, e.span);
			case EFunction(func):
				if (func.args != null) {
					var ai = 0;
					while (ai < func.args.length) {
						if (func.args[ai] != null && func.args[ai].defaultExpr != null) {
							func.args[ai].defaultExpr = walk(func.args[ai].defaultExpr, symtab);
						}
						ai = ai + 1;
					}
				}
				if (func.body != null) {
					func.body = walk(func.body, symtab);
				}
				return mkExpr(EFunction(func), e.ty, e.span);
			case ERangeFor(v, start, end, body):
				return mkExpr(ERangeFor(v, walk(start, symtab), walk(end, symtab), walk(body, symtab)), e.ty, e.span);
			case ESwitch(subj, cases, defBody, exh):
				var outCases = [];
				var ci = 0;
				while (ci < cases.length) {
					var c = cases[ci];
					outCases.push({
						values: walkAll(c.values, symtab),
						body: walk(c.body, symtab),
						span: c.span
					});
					ci = ci + 1;
				}
				return mkExpr(ESwitch(walk(subj, symtab), outCases, defBody != null ? walk(defBody, symtab) : null, exh), e.ty, e.span);
			case ETry(body, catches):
				var outCatches = [];
				var ci = 0;
				while (ci < catches.length) {
					var ct = catches[ci];
					outCatches.push({
						local: ct.local,
						body: walk(ct.body, symtab),
						span: ct.span
					});
					ci = ci + 1;
				}
				return mkExpr(ETry(walk(body, symtab), outCatches), e.ty, e.span);
			case ECast(inner, targetTy, isSafe):
				return mkExpr(ECast(walk(inner, symtab), targetTy, isSafe), e.ty, e.span);
			case EMeta(meta, inner):
				return mkExpr(EMeta(meta, walk(inner, symtab)), e.ty, e.span);
			case EEnumParameter(inner, ctor, idx, fieldName):
				return mkExpr(EEnumParameter(walk(inner, symtab), ctor, idx, fieldName), e.ty, e.span);
			case EEnumIndex(inner):
				return mkExpr(EEnumIndex(walk(inner, symtab)), e.ty, e.span);
			case _:
				return e;
		}
	}

	function walkAll(exprs:Array<IrExpr>, symtab:IrSymtab):Array<IrExpr> {
		var out:Array<IrExpr> = [];
		var i = 0;
		while (i < exprs.length) {
			out.push(walk(exprs[i], symtab));
			i = i + 1;
		}
		return out;
	}

	function lowerToIndexLoop(target:IrExpr, itemVar:IrVar, rest:Array<IrExpr>, span:IrSpan):IrExpr {
		var idxVar:IrVar = {
			id: nextVarId++,
			name: "_g",
			ty: TInt(32),
			isMutable: true,
			isInout: false,
			isCaptured: false,
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMReadWrite,
			span: span
		};
		var arrVar:IrVar = {
			id: nextVarId++,
			name: "_g1",
			ty: target.ty,
			isMutable: false,
			isInout: false,
			isCaptured: false,
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMRead,
			span: span
		};
		var zeroExpr = mkExpr(EConst(ICInt(0)), TInt(32), span);
		var initIdx = mkExpr(EVar(idxVar, zeroExpr), TVoid, span);
		var initArr = mkExpr(EVar(arrVar, target), TVoid, span);
		var cond = mkExpr(
			EBinOp(
				IrBinOp.BOLt,
				mkLocal(idxVar, span),
				mkExpr(EField(mkLocal(arrVar, span), "length", false), TInt(32), span)
			),
			TBool,
			span
		);
		var incIdx = mkExpr(EUnOp(IrUnOp.UOIncrement, true, mkLocal(idxVar, span)), TInt(32), span);
		var elemRead = mkExpr(EArray(mkLocal(arrVar, span), incIdx), itemVar.ty, span);
		var bodyStmts:Array<IrExpr> = [mkExpr(EVar(itemVar, elemRead), TVoid, span)];
		var ri = 0;
		while (ri < rest.length) {
			bodyStmts.push(rest[ri]);
			ri = ri + 1;
		}
		var loop = mkExpr(EWhile(cond, mkExpr(EBlock(bodyStmts), TVoid, span), false), TVoid, span);
		return mkExpr(EBlock([initIdx, initArr, loop]), TVoid, span);
	}

	static function mkLocal(v:IrVar, span:IrSpan):IrExpr {
		return mkExpr(ELocal(v), v.ty, span);
	}

	static function mkExpr(kind:bir.IrAst.IrExprKind, ty:IrType, span:IrSpan):IrExpr {
		return {
			kind: kind,
			ty: ty,
			span: span,
			floatRole: FloatRole.FRNone,
			useMode: UseMode.UMNone
		};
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
}

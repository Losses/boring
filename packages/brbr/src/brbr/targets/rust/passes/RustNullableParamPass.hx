package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

/**
 * Promotes non-nullable owned reference/enum/string/array parameters to `Option<T>`
 * when any call site in the program passes `null`/`None` for that parameter.
 * Must run before `RustCallNormalizePass` so `param != null` lowers to `param.is_some()`
 * with narrowing, and non-null call-site args wrap in `Some(...)`.
 */
class RustNullableParamPass {
	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var staticNullArgs = new Map<String, Bool>();
		var methodNullArgs = new Map<String, Bool>();
		for (f in prog.files) {
			for (d in f.decls) {
				scanDecl(d, staticNullArgs, methodNullArgs);
			}
		}
		var hasAny = false;
		for (_ in staticNullArgs.keys()) {
			hasAny = true;
			break;
		}
		if (!hasAny) {
			for (_ in methodNullArgs.keys()) {
				hasAny = true;
				break;
			}
		}
		if (!hasAny) {
			return prog;
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (d in f.decls) {
				outDecls.push(promoteDecl(d, staticNullArgs, methodNullArgs));
			}
			outFiles.push({
				moduleName: f.moduleName,
				outputPath: f.outputPath,
				isTest: f.isTest,
				headerComments: f.headerComments,
				imports: f.imports,
				requiredHelpers: f.requiredHelpers,
				decls: outDecls
			});
		}
		return {
			target: prog.target,
			files: outFiles,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	static function isNullOrNone(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull) | EIdent("None") | EQualifiedIdent("Option", "None"): true;
			case _: false;
		};
	}

	static function canPromoteToOption(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(_): false;
			case TTyNamed(_, _, _) | TTyArray(_, _) | TTyExt(RTRcRefCell(_)) | TTyScalar(TSString): true;
			case _: false;
		};
	}

	static function receiverTypeName(recv:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		if (recv.ty == null) return null;
		return switch (recv.ty) {
			case TTyNamed(_, n, _): n;
			case TTyExt(RTRef(_, _, inner)):
				switch (inner) {
					case TTyNamed(_, n, _): n;
					case TTyExt(RTRcRefCell(TTyNamed(_, n, _))): n;
					case _: null;
				}
			case TTyExt(RTRcRefCell(TTyNamed(_, n, _))): n;
			case _: null;
		};
	}

	static function scanDecl(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		staticNullArgs:Map<String, Bool>,
		methodNullArgs:Map<String, Bool>
	):Void {
		switch (d) {
			case DClass(sdecl):
				if (sdecl.ctor != null) scanStmts(sdecl.ctor.body, staticNullArgs, methodNullArgs);
				for (m in sdecl.methods) scanStmts(m.body, staticNullArgs, methodNullArgs);
				for (m in sdecl.staticMethods) scanStmts(m.body, staticNullArgs, methodNullArgs);
				for (f in sdecl.fields) if (f.init != null) scanExpr(f.init, staticNullArgs, methodNullArgs);
				for (f in sdecl.statics) if (f.init != null) scanExpr(f.init, staticNullArgs, methodNullArgs);
			case DFunc(fn):
				scanStmts(fn.body, staticNullArgs, methodNullArgs);
			case DConst(field):
				if (field.init != null) scanExpr(field.init, staticNullArgs, methodNullArgs);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in helpers) scanStmts(h.body, staticNullArgs, methodNullArgs);
				for (sh in staticHelpers) scanStmts(sh.body, staticNullArgs, methodNullArgs);
				for (tc in cases) scanStmts(tc.body, staticNullArgs, methodNullArgs);
			case DExt(RDAttr(_, inner)):
				scanDecl(inner, staticNullArgs, methodNullArgs);
			case DExt(RDImplBlock(_, _, methods, consts)):
				for (m in methods) scanStmts(m.body, staticNullArgs, methodNullArgs);
				for (c in consts) if (c.init != null) scanExpr(c.init, staticNullArgs, methodNullArgs);
			case DExt(RDTraitImpl(_, _, _, methods)):
				for (m in methods) scanStmts(m.body, staticNullArgs, methodNullArgs);
			case DExt(RDConstDecl(_, _, value, _)):
				scanExpr(value, staticNullArgs, methodNullArgs);
			case DExt(RDStaticLazyLock(_, _, init, _, _)):
				scanExpr(init, staticNullArgs, methodNullArgs);
			case _:
		}
	}

	static function scanStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		staticNullArgs:Map<String, Bool>,
		methodNullArgs:Map<String, Bool>
	):Void {
		for (s in stmts) {
			scanStmt(s, staticNullArgs, methodNullArgs);
		}
	}

	static function scanStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		staticNullArgs:Map<String, Bool>,
		methodNullArgs:Map<String, Bool>
	):Void {
		switch (s) {
			case SLocal(_, _, _, init, _):
				if (init != null) scanExpr(init, staticNullArgs, methodNullArgs);
			case SAssign(lhs, _, rhs, _):
				scanExpr(lhs, staticNullArgs, methodNullArgs);
				scanExpr(rhs, staticNullArgs, methodNullArgs);
			case SExpr(e, _):
				scanExpr(e, staticNullArgs, methodNullArgs);
			case SReturn(e, _):
				if (e != null) scanExpr(e, staticNullArgs, methodNullArgs);
			case SThrow(e, _):
				scanExpr(e, staticNullArgs, methodNullArgs);
			case SIf(cond, tb, eb, _):
				scanExpr(cond, staticNullArgs, methodNullArgs);
				scanStmts(tb, staticNullArgs, methodNullArgs);
				if (eb != null) scanStmts(eb, staticNullArgs, methodNullArgs);
			case SWhile(cond, body, _):
				scanExpr(cond, staticNullArgs, methodNullArgs);
				scanStmts(body, staticNullArgs, methodNullArgs);
			case SDoWhile(body, cond, _):
				scanStmts(body, staticNullArgs, methodNullArgs);
				scanExpr(cond, staticNullArgs, methodNullArgs);
			case SForIter(_, iter, body, _):
				scanExpr(iter, staticNullArgs, methodNullArgs);
				scanStmts(body, staticNullArgs, methodNullArgs);
			case SForRange(_, st, en, _, body, _):
				scanExpr(st, staticNullArgs, methodNullArgs);
				scanExpr(en, staticNullArgs, methodNullArgs);
				scanStmts(body, staticNullArgs, methodNullArgs);
			case SSwitch(subj, cases, def, _):
				scanExpr(subj, staticNullArgs, methodNullArgs);
				for (c in cases) {
					if (c.guard != null) scanExpr(c.guard, staticNullArgs, methodNullArgs);
					scanStmts(c.body, staticNullArgs, methodNullArgs);
				}
				if (def != null) scanStmts(def, staticNullArgs, methodNullArgs);
			case STryCatch(tb, _, _, cb, fin, _):
				scanStmts(tb, staticNullArgs, methodNullArgs);
				scanStmts(cb, staticNullArgs, methodNullArgs);
				if (fin != null) scanStmts(fin, staticNullArgs, methodNullArgs);
			case SBlock(body, _):
				scanStmts(body, staticNullArgs, methodNullArgs);
			case SExt(RSLetElse(_, init, elseBody)):
				scanExpr(init, staticNullArgs, methodNullArgs);
				scanStmts(elseBody, staticNullArgs, methodNullArgs);
			case SExt(RSMatchArmBlock(_, guard, body)):
				if (guard != null) scanExpr(guard, staticNullArgs, methodNullArgs);
				scanStmts(body, staticNullArgs, methodNullArgs);
			case SExt(RSMutAssign(target, val)):
				scanExpr(target, staticNullArgs, methodNullArgs);
				scanExpr(val, staticNullArgs, methodNullArgs);
			case _:
		}
	}

	static function scanExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		staticNullArgs:Map<String, Bool>,
		methodNullArgs:Map<String, Bool>
	):Void {
		switch (e.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTStaticMethod(cls, fn):
						for (i in 0...args.length) {
							if (isNullOrNone(args[i])) staticNullArgs.set(cls + "::" + fn + "#" + i, true);
						}
					case TCTNew(cls, _):
						for (i in 0...args.length) {
							if (isNullOrNone(args[i])) staticNullArgs.set(cls + "::new#" + i, true);
						}
					case TCTMethod(recv, fn):
						var rn = receiverTypeName(recv);
						if (rn != null) {
							for (i in 0...args.length) {
								if (isNullOrNone(args[i])) methodNullArgs.set(rn + "." + fn + "#" + i, true);
							}
						}
						scanExpr(recv, staticNullArgs, methodNullArgs);
					case TCTClosure(callee):
						scanExpr(callee, staticNullArgs, methodNullArgs);
					case _:
				}
				for (a in args) scanExpr(a, staticNullArgs, methodNullArgs);
			case EExt(REPathCall(segs, args)):
				if (segs.length >= 2) {
					var cls = segs[segs.length - 2];
					var fn = segs[segs.length - 1];
					for (i in 0...args.length) {
						if (isNullOrNone(args[i])) staticNullArgs.set(cls + "::" + fn + "#" + i, true);
					}
				}
				for (a in args) scanExpr(a, staticNullArgs, methodNullArgs);
			case EBinary(_, l, r):
				scanExpr(l, staticNullArgs, methodNullArgs);
				scanExpr(r, staticNullArgs, methodNullArgs);
			case EUnary(_, inner):
				scanExpr(inner, staticNullArgs, methodNullArgs);
			case EField(obj, _):
				scanExpr(obj, staticNullArgs, methodNullArgs);
			case EIndex(arr, idx):
				scanExpr(arr, staticNullArgs, methodNullArgs);
				scanExpr(idx, staticNullArgs, methodNullArgs);
			case EArrayLit(elems):
				for (el in elems) scanExpr(el, staticNullArgs, methodNullArgs);
			case ETupleLit(elems):
				for (el in elems) scanExpr(el, staticNullArgs, methodNullArgs);
			case ECond(cond, t, f):
				scanExpr(cond, staticNullArgs, methodNullArgs);
				scanExpr(t, staticNullArgs, methodNullArgs);
				scanExpr(f, staticNullArgs, methodNullArgs);
			case ECast(inner, _):
				scanExpr(inner, staticNullArgs, methodNullArgs);
			case ELambda(_, _, lbody):
				switch (lbody) {
					case TLBExpr(be): scanExpr(be, staticNullArgs, methodNullArgs);
					case TLBBlock(bs): scanStmts(bs, staticNullArgs, methodNullArgs);
				}
			case EBlockExpr(stmts, tail):
				scanStmts(stmts, staticNullArgs, methodNullArgs);
				if (tail != null) scanExpr(tail, staticNullArgs, methodNullArgs);
			case EExt(REMoveClosure(_, _, body)) | EExt(REBorrowClosure(_, _, body)):
				scanStmts(body, staticNullArgs, methodNullArgs);
			case EExt(REBlockUnit(stmts)):
				scanStmts(stmts, staticNullArgs, methodNullArgs);
			case EExt(REIfExpr(cond, tb, eb)):
				scanExpr(cond, staticNullArgs, methodNullArgs);
				scanExpr(tb, staticNullArgs, methodNullArgs);
				scanExpr(eb, staticNullArgs, methodNullArgs);
			case EExt(REMatchArm(subj, arms)):
				scanExpr(subj, staticNullArgs, methodNullArgs);
				for (a in arms) {
					if (a.guard != null) scanExpr(a.guard, staticNullArgs, methodNullArgs);
					scanExpr(a.value, staticNullArgs, methodNullArgs);
				}
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) scanExpr(f.value, staticNullArgs, methodNullArgs);
				if (spread != null) scanExpr(spread, staticNullArgs, methodNullArgs);
			case EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)):
				for (el in elems) scanExpr(el, staticNullArgs, methodNullArgs);
			case EExt(REVecWithCapacity(cap)):
				scanExpr(cap, staticNullArgs, methodNullArgs);
			case EExt(REFormatMacro(_, args)):
				for (a in args) scanExpr(a, staticNullArgs, methodNullArgs);
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner))
				| EExt(RETryOp(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REBoxNew(inner))
				| EExt(RERcRefCellNew(inner)):
				scanExpr(inner, staticNullArgs, methodNullArgs);
			case EExt(REUnsafe(stmts)):
				scanStmts(stmts, staticNullArgs, methodNullArgs);
			case EExt(REStaticMutexSet(_, val)):
				scanExpr(val, staticNullArgs, methodNullArgs);
			case _:
		}
	}

	static function promoteDecl(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		staticNullArgs:Map<String, Bool>,
		methodNullArgs:Map<String, Bool>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (d) {
			case DClass(sdecl):
				var ctor = sdecl.ctor == null ? null : promoteFunc(sdecl.ctor, sdecl.name + "::new", staticNullArgs);
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.methods) methods.push(promoteFunc(m, sdecl.name + "." + m.name, methodNullArgs));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.staticMethods) staticMethods.push(promoteFunc(m, sdecl.name + "::" + m.name, staticNullArgs));
				DClass({
					fullName: sdecl.fullName,
					name: sdecl.name,
					visibility: sdecl.visibility,
					isValueType: sdecl.isValueType,
					isDataClass: sdecl.isDataClass,
					isFinal: sdecl.isFinal,
					typeParams: sdecl.typeParams,
					superType: sdecl.superType,
					interfaces: sdecl.interfaces,
					ctor: ctor,
					fields: sdecl.fields,
					methods: methods,
					statics: sdecl.statics,
					staticMethods: staticMethods,
					span: sdecl.span
				});
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, promoteDecl(inner, staticNullArgs, methodNullArgs)));
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				var rm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					var key = m.isStatic ? (typeName + "::" + m.name) : (typeName + "." + m.name);
					var map = m.isStatic ? staticNullArgs : methodNullArgs;
					rm.push(promoteFunc(m, key, map));
				}
				DExt(RDImplBlock(typeName, typeParams, rm, consts));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				var rm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					var key = m.isStatic ? (typeName + "::" + m.name) : (typeName + "." + m.name);
					var map = m.isStatic ? staticNullArgs : methodNullArgs;
					rm.push(promoteFunc(m, key, map));
				}
				DExt(RDTraitImpl(traitName, typeName, typeParams, rm));
			case _:
				d;
		};
	}

	static function promoteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		keyPrefix:String,
		nullArgs:Map<String, Bool>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var changed = false;
		var outParams:Array<TParam<RustTyExt>> = [];
		var argIdx = 0;
		for (p in fn.params) {
			if (p.name == "self") {
				outParams.push(p);
				continue;
			}
			if (nullArgs.exists(keyPrefix + "#" + argIdx) && canPromoteToOption(p.ty)) {
				changed = true;
				outParams.push({
					name: p.name,
					label: p.label,
					ty: TTyNullable(p.ty),
					isOptional: true,
					isMutable: p.isMutable,
					isInout: p.isInout,
					defaultExpr: p.defaultExpr,
					span: p.span
				});
			} else {
				outParams.push(p);
			}
			argIdx++;
		}
		if (!changed) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: outParams,
			retType: fn.retType,
			body: fn.body,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}
}

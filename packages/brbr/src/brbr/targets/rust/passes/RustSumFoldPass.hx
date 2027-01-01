package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef SumFnInfo = {
	elemTy:TType<RustTyExt>,
	elemTag:String,
	zeroLit:TExpr<RustStmtExt, RustExprExt, RustTyExt>
}

private typedef SumUseScan = {
	ok:Bool,
	pushCount:Int,
	readCount:Int,
	readStmtIdx:Int,
	lastPushStmtIdx:Int,
	matchedSumFn:Null<SumFnInfo>
}

/**
 * AST pass that:
 * 1. Fuses non-escaping local `Vec<T>` buffers whose only write is `.push(expr)`
 *    and whose only read is a single call to a pure linear sum function
 *    (`fn(&Vec<T>) -> T`, `T` in `f64 | f32 | i32 | i64`) into a scalar
 *    accumulator preserving exact sequential addition order.
 * 2. Demotes immutable local `Vec<T>` bindings initialized from 1..16 Copy
 *    constants whose only uses are `.len()` and read-only indexing into
 *    slice literals (`&[c0, c1, ...]`), avoiding heap allocation.
 */
class RustSumFoldPass {
	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustSumFoldPass();
		return pass.runImpl(prog);
	}

	var sumFns:Map<String, SumFnInfo> = new Map();

	public function new() {}

	function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		for (f in prog.files) {
			for (d in f.decls) {
				collectSumFnsInDecl(d);
			}
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			outFiles.push(rewriteFile(f));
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

	static function scalarTagOfType(ty:Null<TType<RustTyExt>>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyFloat(64, _): "f64";
			case TTyFloat(32, _): "f32";
			case TTyScalar(TSInt32): "i32";
			case TTyScalar(TSInt64): "i64";
			case TTyNamed(_, nm, []):
				if (nm == "f64" || nm == "f32" || nm == "i32" || nm == "i64") nm else null;
			case _: null;
		};
	}

	static function vecElemScalarTag(ty:Null<TType<RustTyExt>>):Null<{tag:String, elemTy:TType<RustTyExt>}> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyArray(elem, false):
				var t = scalarTagOfType(elem);
				t != null ? {tag: t, elemTy: elem} : null;
			case TTyNamed(_, nm, [elem]) if (nm == "Vec" || nm == "std::vec::Vec"):
				var t = scalarTagOfType(elem);
				t != null ? {tag: t, elemTy: elem} : null;
			case _: null;
		};
	}

	static function unwrapVecParamTag(ty:Null<TType<RustTyExt>>):Null<{tag:String, elemTy:TType<RustTyExt>}> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyExt(RTRef(false, _, inner)): vecElemScalarTag(inner);
			case _: vecElemScalarTag(ty);
		};
	}

	static function makeZeroLit(tag:String, elemTy:TType<RustTyExt>, span:bir.IrAst.IrSpan):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (tag) {
			case "f64": CoreAst.mkExpr(ELit(TLFloat("0.0", 64)), elemTy, span);
			case "f32": CoreAst.mkExpr(ELit(TLFloat("0.0", 32)), elemTy, span);
			case "i64": CoreAst.mkExpr(ELit(TLInt("0", 64, true)), elemTy, span);
			case _: CoreAst.mkExpr(ELit(TLInt("0", 32, true)), elemTy, span);
		};
	}

	static function isZeroLitExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLFloat(v, _)): v == "0" || v == "0.0" || v == "0.0f64" || v == "0.0f32";
			case ELit(TLInt(v, _, _)): v == "0";
			case _: false;
		};
	}

	function collectSumFnsInDecl(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (d) {
			case DClass(c):
				for (sm in c.staticMethods) {
					var info = matchLinearSumFunc(sm);
					if (info != null) {
						sumFns.set(c.name + "::" + sm.name, info);
						sumFns.set(c.name + "." + sm.name, info);
					}
				}
			case DFunc(fn):
				var info = matchLinearSumFunc(fn);
				if (info != null) {
					sumFns.set(fn.name, info);
				}
			case DExt(RDAttr(_, inner)):
				collectSumFnsInDecl(inner);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					var info = matchLinearSumFunc(m);
					if (info != null) {
						sumFns.set(typeName + "::" + m.name, info);
						sumFns.set(typeName + "." + m.name, info);
					}
				}
			case _:
		}
	}

	function matchLinearSumFunc(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Null<SumFnInfo> {
		if (fn.body == null || fn.params.length != 1) return null;
		var param = fn.params[0];
		var pTag = unwrapVecParamTag(param.ty);
		var rTag = scalarTagOfType(fn.retType);
		if (pTag == null || rTag == null || pTag.tag != rTag) return null;
		var sumExpr = unwrapSingleReturnOrTail(fn.body);
		if (sumExpr == null) {
			// Check single zero-arg local closure wrapper:
			// let [mut] c = [Rc::new(RefCell::new(] || -> T { return <sum-block>; } [))]; return c();
			if (fn.body.length == 2) {
				var cName:Null<String> = null;
				var cBody:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
				switch (fn.body[0]) {
					case SLocal(n, _, _, init, _) if (init != null):
						var unwrapped = switch (init.kind) {
							case EExt(RERcRefCellNew(inner)): inner;
							case _: init;
						};
						switch (unwrapped.kind) {
							case EExt(REBorrowClosure(ps, _, b)) | EExt(REMoveClosure(ps, _, b)) if (ps.length == 0):
								cName = n;
								cBody = b;
							case _:
						}
					case _:
				}
				if (cName != null && cBody != null) {
					var ret = unwrapSingleReturnOrTail([fn.body[1]]);
					var callsC = ret != null && switch (ret.kind) {
						case ECall(TCTFreeFunc(n, _), args) if (n == cName && args.length == 0): true;
						case ECall(TCTClosure({kind: EIdent(n)}), args) if (n == cName && args.length == 0): true;
						case _: false;
					};
					if (callsC) {
						sumExpr = unwrapSingleReturnOrTail(cBody);
					}
				}
			}
		}
		if (sumExpr == null) return null;
		if (!isLinearSumBlockExpr(sumExpr, param.name)) return null;
		return {
			elemTy: pTag.elemTy,
			elemTag: pTag.tag,
			zeroLit: makeZeroLit(pTag.tag, pTag.elemTy, fn.span)
		};
	}

	static function unwrapSingleReturnOrTail(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (stmts.length != 1) return null;
		return switch (stmts[0]) {
			case SReturn(v, _) if (v != null): v;
			case SExt(RSExprTail(v)): v;
			case SExpr(v, _): v;
			case _: null;
		};
	}

	static function isLenOfIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, srcName:String):Bool {
		var unwrapped = switch (e.kind) {
			case ECast(inner, _, _): inner;
			case _: e;
		};
		return switch (unwrapped.kind) {
			case ECall(TCTMethod(recv, "len"), args) if (args.length == 0):
				isIdentOrDeref(recv, srcName);
			case _: false;
		};
	}

	static function isIdentOrDeref(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name;
			case EExt(REDeref(inner)) | EExt(RERef(false, inner)): isIdentOrDeref(inner, name);
			case _: false;
		};
	}

	static function isIndexOfSrc(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, srcName:String, idxName:String):Bool {
		return switch (e.kind) {
			case EIndex(recv, idx):
				if (!isIdentOrDeref(recv, srcName)) return false;
				switch (idx.kind) {
					case EIdent(n): n == idxName;
					case ECast({kind: EIdent(n)}, _, _): n == idxName;
					case _: false;
				}
			case _: false;
		};
	}

	static function isLinearSumBlockExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, paramName:String):Bool {
		var stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = null;
		var tail:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		switch (e.kind) {
			case EBlockExpr(ss, t):
				stmts = ss;
				tail = t;
			case _:
				return false;
		}
		if (stmts == null || tail == null || stmts.length < 2) return false;
		var srcName = paramName;
		var pos = 0;
		// Optional alias: `let _pipe_src = param;`
		if (stmts.length >= 3) {
			switch (stmts[0]) {
				case SLocal(n, _, _, init, _) if (init != null && isIdentOrDeref(init, paramName)):
					srcName = n;
					pos = 1;
				case _:
			}
		}
		if (stmts.length - pos != 2) return false;
		var sumName:Null<String> = null;
		switch (stmts[pos]) {
			case SLocal(n, _, _, init, _) if (init != null && isZeroLitExpr(init)):
				sumName = n;
			case _:
				return false;
		}
		if (sumName == null) return false;
		switch (tail.kind) {
			case EIdent(tn) if (tn == sumName):
			case _:
				return false;
		}
		switch (stmts[pos + 1]) {
			case SForRange(idxName, start, end, false, body, _) if (isZeroLitExpr(start) && isLenOfIdent(end, srcName)):
				if (body.length == 2) {
					var itemName:Null<String> = null;
					switch (body[0]) {
						case SLocal(n, _, _, init, _) if (init != null && isIndexOfSrc(init, srcName, idxName)):
							itemName = n;
						case _:
							return false;
					}
					if (itemName == null) return false;
					return isAddAssignToIdent(body[1], sumName, itemName);
				} else if (body.length == 1) {
					return isAddAssignIndex(body[0], sumName, srcName, idxName);
				}
				return false;
			case _:
				return false;
		}
	}

	static function isAddAssignToIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, sumName:String, itemName:String):Bool {
		return switch (s) {
			case SAssign(lhs, TBAdd, rhs, _) if (isIdentOrDeref(lhs, sumName)):
				switch (rhs.kind) {
					case EIdent(rn): rn == itemName;
					case _: false;
				}
			case SAssign(lhs, null, rhs, _) | SExt(RSMutAssign(lhs, rhs)) if (isIdentOrDeref(lhs, sumName)):
				switch (rhs.kind) {
					case EBinary(TBAdd, l, r):
						isIdentOrDeref(l, sumName) && switch (r.kind) { case EIdent(rn): rn == itemName; case _: false; };
					case _: false;
				}
			case _: false;
		};
	}

	static function isAddAssignIndex(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, sumName:String, srcName:String, idxName:String):Bool {
		return switch (s) {
			case SAssign(lhs, TBAdd, rhs, _) if (isIdentOrDeref(lhs, sumName)):
				isIndexOfSrc(rhs, srcName, idxName);
			case SAssign(lhs, null, rhs, _) | SExt(RSMutAssign(lhs, rhs)) if (isIdentOrDeref(lhs, sumName)):
				switch (rhs.kind) {
					case EBinary(TBAdd, l, r):
						isIdentOrDeref(l, sumName) && isIndexOfSrc(r, srcName, idxName);
					case _: false;
				}
			case _: false;
		};
	}

	function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (d in file.decls) {
			outDecls.push(rewriteDecl(d));
		}
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: outDecls
		};
	}

	function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(c):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) methods.push(rewriteFunc(m));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in c.staticMethods) staticMethods.push(rewriteFunc(sm));
				DClass({
					fullName: c.fullName,
					name: c.name,
					visibility: c.visibility,
					isValueType: c.isValueType,
					isDataClass: c.isDataClass,
					isFinal: c.isFinal,
					typeParams: c.typeParams,
					superType: c.superType,
					interfaces: c.interfaces,
					ctor: c.ctor != null ? rewriteFunc(c.ctor) : null,
					fields: c.fields,
					methods: methods,
					statics: c.statics,
					staticMethods: staticMethods,
					span: c.span
				});
			case DFunc(fn):
				DFunc(rewriteFunc(fn));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var newHelpers = [for (h in helpers) rewriteFunc(h)];
				var newStatics = [for (sh in staticHelpers) rewriteFunc(sh)];
				var newCases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					newCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rewriteStmts(tc.body),
						span: tc.span
					});
				}
				DTestSuite(name, newHelpers, newStatics, newCases, span);
			case DExt(ext):
				DExt(switch (ext) {
					case RDAttr(attr, inner): RDAttr(attr, rewriteDecl(inner));
					case RDImplBlock(tn, tp, methods, consts):
						RDImplBlock(tn, tp, [for (m in methods) rewriteFunc(m)], consts);
					case RDTraitImpl(tr, tn, tp, methods):
						RDTraitImpl(tr, tn, tp, [for (m in methods) rewriteFunc(m)]);
					case _: ext;
				});
			case _: decl;
		};
	}

	function rewriteFunc(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: rewriteStmts(fn.body),
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function isEmptyVecOrWithCap(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EArrayLit(elems): elems.length == 0;
			case EExt(REVecMacro(elems)): elems.length == 0;
			case EExt(REVecWithCapacity(_)): true;
			case ECall(TCTNew(tn, _), args) if (args.length == 0):
				tn == "Vec" || tn == "std::vec::Vec";
			case ECall(TCTStaticMethod(cls, mn), _):
				(cls == "Vec" || cls == "std::vec::Vec") && (mn == "new" || mn == "with_capacity");
			case ECall(TCTFreeFunc(fn, _), _):
				fn == "Vec::new" || fn == "Vec::with_capacity" || fn == "std::vec::Vec::new" || fn == "std::vec::Vec::with_capacity";
			case EExt(REPathCall(segs, _)):
				(segs.length == 2 && segs[0] == "Vec" && (segs[1] == "new" || segs[1] == "with_capacity"))
				|| (segs.length == 4 && segs[0] == "std" && segs[1] == "vec" && segs[2] == "Vec" && (segs[3] == "new" || segs[3] == "with_capacity"));
			case _: false;
		};
	}

	function matchSumFnCall(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, vecName:String, elemTag:String):Null<SumFnInfo> {
		var key:Null<String> = null;
		var args:Null<Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>> = null;
		switch (e.kind) {
			case ECall(target, callArgs):
				args = callArgs;
				switch (target) {
					case TCTStaticMethod(cls, mn):
						key = cls + "::" + mn;
					case TCTFreeFunc(fnName, _):
						key = fnName;
					case _:
				}
			case EExt(REPathCall(segs, callArgs)):
				args = callArgs;
				if (segs.length >= 2) {
					key = segs[segs.length - 2] + "::" + segs[segs.length - 1];
				} else if (segs.length == 1) {
					key = segs[0];
				}
			case _:
		}
		if (key == null || args == null || args.length != 1) return null;
		var info = sumFns.get(key);
		if (info == null || info.elemTag != elemTag) return null;
		var isVecArg = switch (args[0].kind) {
			case EIdent(n): n == vecName;
			case EExt(RERef(false, {kind: EIdent(n)})): n == vecName;
			case _: false;
		};
		return isVecArg ? info : null;
	}

	function rewriteStmts(
		rawStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var stmts = [for (s in rawStmts) recurseIntoStmt(s)];
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SLocal(vName, vTy, _, init, span) if (init != null && isEmptyVecOrWithCap(init)):
					var elemInfo = vecElemScalarTag(vTy);
					if (elemInfo != null && sumFns.iterator().hasNext() && i + 1 < stmts.length) {
						var scan = scanForSumFoldUses(stmts, i + 1, vName, elemInfo.tag);
						if (scan.ok && scan.readCount == 1 && scan.lastPushStmtIdx < scan.readStmtIdx && scan.matchedSumFn != null) {
							var accName = "__sum_" + vName;
							var zeroLit = makeZeroLit(elemInfo.tag, elemInfo.elemTy, span);
							stmts[i] = SLocal(accName, elemInfo.elemTy, TMVar, zeroLit, span);
							for (j in (i + 1)...stmts.length) {
								stmts[j] = replaceSumFoldInStmt(stmts[j], vName, accName, elemInfo.tag);
							}
							i++;
							continue;
						}
					}
				case _:
			}
			switch (stmts[i]) {
				case SLocal(kName, kTy, TMLet, init, span) if (init != null):
					var elems = extractSmallCopyVecLit(init, kTy);
					if (elems != null && i + 1 < stmts.length && isReadOnlyLenOrIndexVec(stmts, i + 1, kName)) {
						var sliceTy:Null<TType<RustTyExt>> = switch (kTy) {
							case TTyArray(elemTy, _): TTyExt(RTSlice(false, elemTy));
							case TTyNamed(_, nm, args) if (args.length == 1 && (nm == "Vec" || nm == "std::vec::Vec")): TTyExt(RTSlice(false, args[0]));
							case _: null;
						};
						stmts[i] = SLocal(kName, sliceTy, TMLet, CoreAst.mkExpr(EExt(RESliceLit(elems)), sliceTy, init.span), span);
					}
				case _:
			}
			i++;
		}
		return stmts;
	}

	static function isCopyLiteralOrUnitVariant(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLInt(_, _, _) | TLFloat(_, _) | TLBool(_) | TLChar(_)): true;
			case EUnary(TUNeg, inner):
				switch (inner.kind) {
					case ELit(TLInt(_, _, _) | TLFloat(_, _)): true;
					case _: false;
				}
			case EQualifiedIdent(_, _): true;
			case EIdent(n): n.indexOf("::") > 0;
			case _: false;
		};
	}

	static function extractSmallCopyVecLit(
		init:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		ty:Null<TType<RustTyExt>>
	):Null<Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>> {
		var isVec = switch (ty) {
			case TTyArray(_, false): true;
			case TTyNamed(_, nm, args) if (args.length == 1): nm == "Vec" || nm == "std::vec::Vec";
			case _: false;
		};
		if (!isVec) return null;
		var elems:Null<Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>> = switch (init.kind) {
			case EExt(REVecMacro(es)) | EArrayLit(es): es;
			case _: null;
		};
		if (elems == null || elems.length < 1 || elems.length > 16) return null;
		for (el in elems) {
			if (!isCopyLiteralOrUnitVariant(el)) return null;
		}
		return elems;
	}

	static function isReadOnlyLenOrIndexVec(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		name:String
	):Bool {
		var ok = true;
		var checkStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>->Void = null;
		function checkExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, isLhs:Bool):Void {
			if (!ok || e == null) return;
			switch (e.kind) {
				case EIdent(n) if (n == name):
					ok = false;
				case EIndex(recv, idx):
					switch (recv.kind) {
						case EIdent(n) if (n == name):
							if (isLhs) ok = false;
							checkExpr(idx, false);
						case _:
							checkExpr(recv, isLhs);
							checkExpr(idx, false);
					}
				case ECall(TCTMethod(recv, "len"), args) if (args.length == 0):
					switch (recv.kind) {
						case EIdent(n) if (n == name):
							// Allowed read-only length query.
						case _:
							checkExpr(recv, false);
					}
				case ECall(target, args):
					switch (target) {
						case TCTMethod(recv, _): checkExpr(recv, false);
						case TCTClosure(cal): checkExpr(cal, false);
						case _:
					}
					for (a in args) checkExpr(a, false);
				case EField(r, _): checkExpr(r, isLhs);
				case EUnary(_, x) | ECast(x, _, _): checkExpr(x, false);
				case EBinary(_, l, r): checkExpr(l, false); checkExpr(r, false);
				case ECond(c, t, f): checkExpr(c, false); checkExpr(t, false); checkExpr(f, false);
				case EArrayLit(es) | ETupleLit(es): for (x in es) checkExpr(x, false);
				case ERecordLit(_, fs): for (f in fs) checkExpr(f.value, false);
				case ELambda(_, _, body):
					switch (body) {
						case TLBExpr(x): checkExpr(x, false);
						case TLBBlock(ss): for (s in ss) checkStmt(s);
					}
				case EBlockExpr(ss, tail):
					for (s in ss) checkStmt(s);
					if (tail != null) checkExpr(tail, false);
				case EExt(ext):
					switch (ext) {
						case RERef(isMut, x):
							if (isMut) checkExpr(x, true) else checkExpr(x, false);
						case REDeref(x) | REClone(x) | RETryOp(x) | RERcRefCellNew(x) | REBorrowCall(x, _) | REBoxNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
							checkExpr(x, false);
						case REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es):
							for (x in es) checkExpr(x, false);
						case REIfExpr(c, t, f): checkExpr(c, false); checkExpr(t, false); checkExpr(f, false);
						case REMatchArm(subj, arms):
							checkExpr(subj, false);
							for (a in arms) {
								if (a.guard != null) checkExpr(a.guard, false);
								checkExpr(a.value, false);
							}
						case REStructEnumMatch(subj, arms):
							checkExpr(subj, false);
							for (a in arms) checkExpr(a.value, false);
						case REStructLit(_, fs, sp):
							for (f in fs) checkExpr(f.value, false);
							if (sp != null) checkExpr(sp, false);
						case REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss):
							// Do not demote if captured by closure.
							for (s in ss) checkStmt(s);
						case REUnsafe(ss) | REBlockUnit(ss):
							for (s in ss) checkStmt(s);
						case REStaticMutexGet(_):
					}
				case ELit(_) | EQualifiedIdent(_, _) | EIdent(_):
			}
		}
		checkStmt = function(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (!ok) return;
			switch (s) {
				case SLocal(_, _, _, init, _): if (init != null) checkExpr(init, false);
				case SAssign(t, _, v, _): checkExpr(t, true); checkExpr(v, false);
				case SExpr(e, _): checkExpr(e, false);
				case SReturn(e, _): if (e != null) checkExpr(e, false);
				case SThrow(e, _): checkExpr(e, false);
				case SIf(c, t, f, _):
					checkExpr(c, false);
					for (x in t) checkStmt(x);
					if (f != null) for (x in f) checkStmt(x);
				case SWhile(c, b, _): checkExpr(c, false); for (x in b) checkStmt(x);
				case SDoWhile(b, c, _): for (x in b) checkStmt(x); checkExpr(c, false);
				case SForIter(_, it, b, _): checkExpr(it, false); for (x in b) checkStmt(x);
				case SForRange(_, st, en, _, b, _): checkExpr(st, false); checkExpr(en, false); for (x in b) checkStmt(x);
				case SBlock(b, _): for (x in b) checkStmt(x);
				case SSwitch(subj, arms, def, _):
					checkExpr(subj, false);
					for (a in arms) {
						if (a.guard != null) checkExpr(a.guard, false);
						for (x in a.body) checkStmt(x);
					}
					if (def != null) for (x in def) checkStmt(x);
				case STryCatch(tb, _, _, cb, fb, _):
					for (x in tb) checkStmt(x);
					for (x in cb) checkStmt(x);
					if (fb != null) for (x in fb) checkStmt(x);
				case SExt(ext):
					switch (ext) {
						case RSLetElse(_, init, eb): checkExpr(init, false); for (x in eb) checkStmt(x);
						case RSMatchArmBlock(_, g, b): if (g != null) checkExpr(g, false); for (x in b) checkStmt(x);
						case RSMutAssign(t, v): checkExpr(t, true); checkExpr(v, false);
						case RSLoop(b) | RSRecFn(_, _, _, b): for (x in b) checkStmt(x);
						case RSExprTail(e) | RSThrowPanic(e): checkExpr(e, false);
						case RSTryCatchPanic(tb, _, _, cb): for (x in tb) checkStmt(x); for (x in cb) checkStmt(x);
						case RSTryCatchMultiPanic(tb, cs):
							for (x in tb) checkStmt(x);
							for (c in cs) for (x in c.body) checkStmt(x);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		};
		for (j in startIdx...stmts.length) {
			switch (stmts[j]) {
				case SLocal(n, _, _, init, _) if (n == name):
					if (init != null) checkExpr(init, false);
					break;
				case _:
					checkStmt(stmts[j]);
			}
			if (!ok) return false;
		}
		return ok;
	}

	function scanForSumFoldUses(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		vecName:String,
		elemTag:String
	):SumUseScan {
		var res:SumUseScan = {
			ok: true,
			pushCount: 0,
			readCount: 0,
			readStmtIdx: -1,
			lastPushStmtIdx: -1,
			matchedSumFn: null
		};
		var curTopIdx = startIdx;
		var checkStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>->Bool->Void = null;

		function checkExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, inClosure:Bool):Void {
			if (!res.ok || e == null) return;
			if (!inClosure) {
				var sumMatch = matchSumFnCall(e, vecName, elemTag);
				if (sumMatch != null) {
					res.readCount = res.readCount + 1;
					res.readStmtIdx = curTopIdx;
					res.matchedSumFn = sumMatch;
					return;
				}
			}
			switch (e.kind) {
				case EIdent(n) if (n == vecName):
					res.ok = false;
				case ECall(target, args):
					switch (target) {
						case TCTMethod(recv, _): checkExpr(recv, inClosure);
						case TCTClosure(cal): checkExpr(cal, inClosure);
						case _:
					}
					for (a in args) checkExpr(a, inClosure);
				case EField(r, _): checkExpr(r, inClosure);
				case EIndex(r, idx): checkExpr(r, inClosure); checkExpr(idx, inClosure);
				case EUnary(_, x) | ECast(x, _, _): checkExpr(x, inClosure);
				case EBinary(_, l, r): checkExpr(l, inClosure); checkExpr(r, inClosure);
				case ECond(c, t, f): checkExpr(c, inClosure); checkExpr(t, inClosure); checkExpr(f, inClosure);
				case EArrayLit(es) | ETupleLit(es): for (x in es) checkExpr(x, inClosure);
				case ERecordLit(_, fs): for (f in fs) checkExpr(f.value, inClosure);
				case ELambda(_, _, body):
					switch (body) {
						case TLBExpr(x): checkExpr(x, true);
						case TLBBlock(ss): for (s in ss) checkStmt(s, true);
					}
				case EBlockExpr(ss, tail):
					for (s in ss) checkStmt(s, inClosure);
					if (tail != null) checkExpr(tail, inClosure);
				case EExt(ext):
					switch (ext) {
						case RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | RERcRefCellNew(x) | REBorrowCall(x, _) | REBoxNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
							checkExpr(x, inClosure);
						case REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es) | REPathCall(_, es):
							for (x in es) checkExpr(x, inClosure);
						case REIfExpr(c, t, f): checkExpr(c, inClosure); checkExpr(t, inClosure); checkExpr(f, inClosure);
						case REMatchArm(subj, arms):
							checkExpr(subj, inClosure);
							for (a in arms) {
								if (a.guard != null) checkExpr(a.guard, inClosure);
								checkExpr(a.value, inClosure);
							}
						case REStructEnumMatch(subj, arms):
							checkExpr(subj, inClosure);
							for (a in arms) checkExpr(a.value, inClosure);
						case REStructLit(_, fs, sp):
							for (f in fs) checkExpr(f.value, inClosure);
							if (sp != null) checkExpr(sp, inClosure);
						case REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss):
							for (s in ss) checkStmt(s, true);
						case REUnsafe(ss) | REBlockUnit(ss):
							for (s in ss) checkStmt(s, inClosure);
						case REStaticMutexGet(_):
					}
				case ELit(_) | EQualifiedIdent(_, _) | EIdent(_):
			}
		}

		checkStmt = function(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, inClosure:Bool):Void {
			if (!res.ok) return;
			switch (s) {
				case SExpr(e, _):
					if (!inClosure) {
						switch (e.kind) {
							case ECall(TCTMethod(recv, "push"), args) if (args.length == 1 && switch (recv.kind) { case EIdent(n): n == vecName; case _: false; }):
								checkExpr(args[0], false);
								res.pushCount = res.pushCount + 1;
								res.lastPushStmtIdx = curTopIdx;
								return;
							case ECall(TCTMethod(recv, "reserve" | "reserve_exact"), args) if (args.length == 1 && switch (recv.kind) { case EIdent(n): n == vecName; case _: false; }):
								checkExpr(args[0], false);
								return;
							case _:
						}
					}
					checkExpr(e, inClosure);
				case SLocal(n, _, _, init, _):
					if (n == vecName) {
						res.ok = false;
						return;
					}
					if (init != null) checkExpr(init, inClosure);
				case SAssign(t, _, v, _): checkExpr(t, inClosure); checkExpr(v, inClosure);
				case SReturn(e, _): if (e != null) checkExpr(e, inClosure);
				case SThrow(e, _): checkExpr(e, inClosure);
				case SIf(c, t, f, _):
					checkExpr(c, inClosure);
					for (x in t) checkStmt(x, inClosure);
					if (f != null) for (x in f) checkStmt(x, inClosure);
				case SWhile(c, b, _): checkExpr(c, inClosure); for (x in b) checkStmt(x, inClosure);
				case SDoWhile(b, c, _): for (x in b) checkStmt(x, inClosure); checkExpr(c, inClosure);
				case SForIter(_, it, b, _): checkExpr(it, inClosure); for (x in b) checkStmt(x, inClosure);
				case SForRange(_, st, en, _, b, _): checkExpr(st, inClosure); checkExpr(en, inClosure); for (x in b) checkStmt(x, inClosure);
				case SBlock(b, _): for (x in b) checkStmt(x, inClosure);
				case SSwitch(subj, arms, def, _):
					checkExpr(subj, inClosure);
					for (a in arms) {
						if (a.guard != null) checkExpr(a.guard, inClosure);
						for (x in a.body) checkStmt(x, inClosure);
					}
					if (def != null) for (x in def) checkStmt(x, inClosure);
				case STryCatch(tb, _, _, cb, fb, _):
					for (x in tb) checkStmt(x, inClosure);
					for (x in cb) checkStmt(x, inClosure);
					if (fb != null) for (x in fb) checkStmt(x, inClosure);
				case SExt(ext):
					switch (ext) {
						case RSLetElse(_, init, eb): checkExpr(init, inClosure); for (x in eb) checkStmt(x, inClosure);
						case RSMatchArmBlock(_, g, b): if (g != null) checkExpr(g, inClosure); for (x in b) checkStmt(x, inClosure);
						case RSMutAssign(t, v): checkExpr(t, inClosure); checkExpr(v, inClosure);
						case RSLoop(b) | RSRecFn(_, _, _, b): for (x in b) checkStmt(x, inClosure);
						case RSExprTail(e) | RSThrowPanic(e): checkExpr(e, inClosure);
						case RSTryCatchPanic(tb, _, _, cb): for (x in tb) checkStmt(x, inClosure); for (x in cb) checkStmt(x, inClosure);
						case RSTryCatchMultiPanic(tb, cs):
							for (x in tb) checkStmt(x, inClosure);
							for (c in cs) for (x in c.body) checkStmt(x, inClosure);
					}
				case SBreak(_) | SContinue(_) | SComment(_):
			}
		};

		for (j in startIdx...stmts.length) {
			curTopIdx = j;
			checkStmt(stmts[j], false);
			if (!res.ok) break;
		}
		return res;
	}

	function replaceSumFoldInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		vecName:String,
		accName:String,
		elemTag:String
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SExpr(e, sp):
				switch (e.kind) {
					case ECall(TCTMethod(recv, "push"), args) if (args.length == 1 && switch (recv.kind) { case EIdent(n): n == vecName; case _: false; }):
						var accIdent = CoreAst.mkExpr(EIdent(accName), null, sp);
						SAssign(accIdent, TBAdd, args[0], sp);
					case ECall(TCTMethod(recv, "reserve" | "reserve_exact"), args) if (args.length == 1 && switch (recv.kind) { case EIdent(n): n == vecName; case _: false; }):
						SBlock([], sp);
					case _:
						SExpr(replaceSumFoldInExpr(e, vecName, accName, elemTag), sp);
				}
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? replaceSumFoldInExpr(init, vecName, accName, elemTag) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(replaceSumFoldInExpr(t, vecName, accName, elemTag), op, replaceSumFoldInExpr(v, vecName, accName, elemTag), sp);
			case SReturn(e, sp):
				SReturn(e != null ? replaceSumFoldInExpr(e, vecName, accName, elemTag) : null, sp);
			case SThrow(e, sp):
				SThrow(replaceSumFoldInExpr(e, vecName, accName, elemTag), sp);
			case SIf(c, t, f, sp):
				SIf(
					replaceSumFoldInExpr(c, vecName, accName, elemTag),
					[for (x in t) replaceSumFoldInStmt(x, vecName, accName, elemTag)],
					f != null ? [for (x in f) replaceSumFoldInStmt(x, vecName, accName, elemTag)] : null,
					sp
				);
			case SWhile(c, b, sp):
				SWhile(replaceSumFoldInExpr(c, vecName, accName, elemTag), [for (x in b) replaceSumFoldInStmt(x, vecName, accName, elemTag)], sp);
			case SDoWhile(b, c, sp):
				SDoWhile([for (x in b) replaceSumFoldInStmt(x, vecName, accName, elemTag)], replaceSumFoldInExpr(c, vecName, accName, elemTag), sp);
			case SForIter(it, src, b, sp):
				SForIter(it, replaceSumFoldInExpr(src, vecName, accName, elemTag), [for (x in b) replaceSumFoldInStmt(x, vecName, accName, elemTag)], sp);
			case SForRange(it, st, en, inc, b, sp):
				SForRange(it, replaceSumFoldInExpr(st, vecName, accName, elemTag), replaceSumFoldInExpr(en, vecName, accName, elemTag), inc, [for (x in b) replaceSumFoldInStmt(x, vecName, accName, elemTag)], sp);
			case SBlock(b, sp):
				SBlock([for (x in b) replaceSumFoldInStmt(x, vecName, accName, elemTag)], sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(
					replaceSumFoldInExpr(subj, vecName, accName, elemTag),
					[for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? replaceSumFoldInExpr(a.guard, vecName, accName, elemTag) : null,
						body: [for (x in a.body) replaceSumFoldInStmt(x, vecName, accName, elemTag)]
					}],
					def != null ? [for (x in def) replaceSumFoldInStmt(x, vecName, accName, elemTag)] : null,
					sp
				);
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(p, init, eb): RSLetElse(p, replaceSumFoldInExpr(init, vecName, accName, elemTag), [for (x in eb) replaceSumFoldInStmt(x, vecName, accName, elemTag)]);
					case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g != null ? replaceSumFoldInExpr(g, vecName, accName, elemTag) : null, [for (x in b) replaceSumFoldInStmt(x, vecName, accName, elemTag)]);
					case RSMutAssign(t, v): RSMutAssign(replaceSumFoldInExpr(t, vecName, accName, elemTag), replaceSumFoldInExpr(v, vecName, accName, elemTag));
					case RSLoop(b): RSLoop([for (x in b) replaceSumFoldInStmt(x, vecName, accName, elemTag)]);
					case RSExprTail(e): RSExprTail(replaceSumFoldInExpr(e, vecName, accName, elemTag));
					case RSThrowPanic(e): RSThrowPanic(replaceSumFoldInExpr(e, vecName, accName, elemTag));
					case RSTryCatchPanic(tb, en, ct, cb):
						RSTryCatchPanic([for (x in tb) replaceSumFoldInStmt(x, vecName, accName, elemTag)], en, ct, [for (x in cb) replaceSumFoldInStmt(x, vecName, accName, elemTag)]);
					case RSTryCatchMultiPanic(tb, cs):
						RSTryCatchMultiPanic([for (x in tb) replaceSumFoldInStmt(x, vecName, accName, elemTag)], [for (c in cs) {errName: c.errName, catchType: c.catchType, body: [for (x in c.body) replaceSumFoldInStmt(x, vecName, accName, elemTag)]}]);
					case RSRecFn(rn, rp, rr, rb):
						RSRecFn(rn, rp, rr, [for (x in rb) replaceSumFoldInStmt(x, vecName, accName, elemTag)]);
				});
			case STryCatch(tb, en, ct, cb, fb, sp):
				STryCatch(
					[for (x in tb) replaceSumFoldInStmt(x, vecName, accName, elemTag)],
					en, ct,
					[for (x in cb) replaceSumFoldInStmt(x, vecName, accName, elemTag)],
					fb != null ? [for (x in fb) replaceSumFoldInStmt(x, vecName, accName, elemTag)] : null,
					sp
				);
			case SBreak(_) | SContinue(_) | SComment(_): s;
		};
	}

	function replaceSumFoldInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		vecName:String,
		accName:String,
		elemTag:String
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var sumMatch = matchSumFnCall(e, vecName, elemTag);
		if (sumMatch != null) {
			return CoreAst.mkExpr(EIdent(accName), sumMatch.elemTy, e.span);
		}
		var kind = switch (e.kind) {
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(r, m): TCTMethod(replaceSumFoldInExpr(r, vecName, accName, elemTag), m);
					case TCTClosure(c): TCTClosure(replaceSumFoldInExpr(c, vecName, accName, elemTag));
					case _: target;
				};
				ECall(nt, [for (a in args) replaceSumFoldInExpr(a, vecName, accName, elemTag)]);
			case EField(r, f): EField(replaceSumFoldInExpr(r, vecName, accName, elemTag), f);
			case EIndex(r, idx): EIndex(replaceSumFoldInExpr(r, vecName, accName, elemTag), replaceSumFoldInExpr(idx, vecName, accName, elemTag));
			case EUnary(op, x): EUnary(op, replaceSumFoldInExpr(x, vecName, accName, elemTag));
			case EBinary(op, l, r): EBinary(op, replaceSumFoldInExpr(l, vecName, accName, elemTag), replaceSumFoldInExpr(r, vecName, accName, elemTag));
			case ECast(x, t, ck): ECast(replaceSumFoldInExpr(x, vecName, accName, elemTag), t, ck);
			case ECond(c, t, f): ECond(replaceSumFoldInExpr(c, vecName, accName, elemTag), replaceSumFoldInExpr(t, vecName, accName, elemTag), replaceSumFoldInExpr(f, vecName, accName, elemTag));
			case EArrayLit(es): EArrayLit([for (x in es) replaceSumFoldInExpr(x, vecName, accName, elemTag)]);
			case ETupleLit(es): ETupleLit([for (x in es) replaceSumFoldInExpr(x, vecName, accName, elemTag)]);
			case ERecordLit(tn, fs): ERecordLit(tn, [for (f in fs) {name: f.name, value: replaceSumFoldInExpr(f.value, vecName, accName, elemTag)}]);
			case EBlockExpr(ss, tail):
				EBlockExpr(
					[for (x in ss) replaceSumFoldInStmt(x, vecName, accName, elemTag)],
					tail != null ? replaceSumFoldInExpr(tail, vecName, accName, elemTag) : null
				);
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(m, x): RERef(m, replaceSumFoldInExpr(x, vecName, accName, elemTag));
					case REDeref(x): REDeref(replaceSumFoldInExpr(x, vecName, accName, elemTag));
					case REClone(x): REClone(replaceSumFoldInExpr(x, vecName, accName, elemTag));
					case RETryOp(x): RETryOp(replaceSumFoldInExpr(x, vecName, accName, elemTag));
					case RERcRefCellNew(x): RERcRefCellNew(replaceSumFoldInExpr(x, vecName, accName, elemTag));
					case REBorrowCall(x, m): REBorrowCall(replaceSumFoldInExpr(x, vecName, accName, elemTag), m);
					case REBoxNew(x): REBoxNew(replaceSumFoldInExpr(x, vecName, accName, elemTag));
					case REVecWithCapacity(x): REVecWithCapacity(replaceSumFoldInExpr(x, vecName, accName, elemTag));
					case REStaticMutexSet(n, x): REStaticMutexSet(n, replaceSumFoldInExpr(x, vecName, accName, elemTag));
					case REVecMacro(es): REVecMacro([for (x in es) replaceSumFoldInExpr(x, vecName, accName, elemTag)]);
					case RESliceLit(es): RESliceLit([for (x in es) replaceSumFoldInExpr(x, vecName, accName, elemTag)]);
					case REFormatMacro(fmt, es): REFormatMacro(fmt, [for (x in es) replaceSumFoldInExpr(x, vecName, accName, elemTag)]);
					case REPathCall(segs, es): REPathCall(segs, [for (x in es) replaceSumFoldInExpr(x, vecName, accName, elemTag)]);
					case REIfExpr(c, t, f): REIfExpr(replaceSumFoldInExpr(c, vecName, accName, elemTag), replaceSumFoldInExpr(t, vecName, accName, elemTag), replaceSumFoldInExpr(f, vecName, accName, elemTag));
					case REMatchArm(subj, arms):
						REMatchArm(replaceSumFoldInExpr(subj, vecName, accName, elemTag), [for (a in arms) {
							pat: a.pat,
							guard: a.guard != null ? replaceSumFoldInExpr(a.guard, vecName, accName, elemTag) : null,
							value: replaceSumFoldInExpr(a.value, vecName, accName, elemTag)
						}]);
					case REStructEnumMatch(subj, arms):
						REStructEnumMatch(replaceSumFoldInExpr(subj, vecName, accName, elemTag), [for (a in arms) {
							enumName: a.enumName,
							variantName: a.variantName,
							fields: a.fields,
							isWildcard: a.isWildcard,
							value: replaceSumFoldInExpr(a.value, vecName, accName, elemTag)
						}]);
					case REStructLit(tn, fs, sp):
						REStructLit(tn, [for (f in fs) {name: f.name, value: replaceSumFoldInExpr(f.value, vecName, accName, elemTag)}], sp != null ? replaceSumFoldInExpr(sp, vecName, accName, elemTag) : null);
					case REUnsafe(ss): REUnsafe([for (x in ss) replaceSumFoldInStmt(x, vecName, accName, elemTag)]);
					case REBlockUnit(ss): REBlockUnit([for (x in ss) replaceSumFoldInStmt(x, vecName, accName, elemTag)]);
					case REMoveClosure(_, _, _) | REBorrowClosure(_, _, _) | REStaticMutexGet(_): ext;
				});
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _) | ELambda(_, _, _): e.kind;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}

	function recurseIntoStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? recurseIntoExpr(init) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(recurseIntoExpr(t), op, recurseIntoExpr(v), sp);
			case SExpr(e, sp):
				SExpr(recurseIntoExpr(e), sp);
			case SReturn(e, sp):
				SReturn(e != null ? recurseIntoExpr(e) : null, sp);
			case SThrow(e, sp):
				SThrow(recurseIntoExpr(e), sp);
			case SIf(c, t, f, sp):
				SIf(recurseIntoExpr(c), rewriteStmts(t), f != null ? rewriteStmts(f) : null, sp);
			case SWhile(c, b, sp):
				SWhile(recurseIntoExpr(c), rewriteStmts(b), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(rewriteStmts(b), recurseIntoExpr(c), sp);
			case SForIter(it, src, b, sp):
				SForIter(it, recurseIntoExpr(src), rewriteStmts(b), sp);
			case SForRange(it, st, en, inc, b, sp):
				SForRange(it, recurseIntoExpr(st), recurseIntoExpr(en), inc, rewriteStmts(b), sp);
			case SBlock(b, sp):
				SBlock(rewriteStmts(b), sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(
					recurseIntoExpr(subj),
					[for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? recurseIntoExpr(a.guard) : null,
						body: rewriteStmts(a.body)
					}],
					def != null ? rewriteStmts(def) : null,
					sp
				);
			case STryCatch(tb, en, ct, cb, fb, sp):
				STryCatch(rewriteStmts(tb), en, ct, rewriteStmts(cb), fb != null ? rewriteStmts(fb) : null, sp);
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(p, init, eb): RSLetElse(p, recurseIntoExpr(init), rewriteStmts(eb));
					case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g != null ? recurseIntoExpr(g) : null, rewriteStmts(b));
					case RSMutAssign(t, v): RSMutAssign(recurseIntoExpr(t), recurseIntoExpr(v));
					case RSLoop(b): RSLoop(rewriteStmts(b));
					case RSExprTail(e): RSExprTail(recurseIntoExpr(e));
					case RSThrowPanic(e): RSThrowPanic(recurseIntoExpr(e));
					case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(rewriteStmts(tb), en, ct, rewriteStmts(cb));
					case RSTryCatchMultiPanic(tb, cs): RSTryCatchMultiPanic(rewriteStmts(tb), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: rewriteStmts(c.body)}]);
					case RSRecFn(rn, rp, rr, rb): RSRecFn(rn, rp, rr, rewriteStmts(rb));
				});
			case SBreak(_) | SContinue(_) | SComment(_): s;
		};
	}

	function recurseIntoExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(r, m): TCTMethod(recurseIntoExpr(r), m);
					case TCTClosure(c): TCTClosure(recurseIntoExpr(c));
					case _: target;
				};
				ECall(nt, [for (a in args) recurseIntoExpr(a)]);
			case EField(r, f): EField(recurseIntoExpr(r), f);
			case EIndex(r, idx): EIndex(recurseIntoExpr(r), recurseIntoExpr(idx));
			case EUnary(op, x): EUnary(op, recurseIntoExpr(x));
			case EBinary(op, l, r): EBinary(op, recurseIntoExpr(l), recurseIntoExpr(r));
			case ECast(x, t, ck): ECast(recurseIntoExpr(x), t, ck);
			case ECond(c, t, f): ECond(recurseIntoExpr(c), recurseIntoExpr(t), recurseIntoExpr(f));
			case EArrayLit(es): EArrayLit([for (x in es) recurseIntoExpr(x)]);
			case ETupleLit(es): ETupleLit([for (x in es) recurseIntoExpr(x)]);
			case ERecordLit(tn, fs): ERecordLit(tn, [for (f in fs) {name: f.name, value: recurseIntoExpr(f.value)}]);
			case ELambda(ps, rt, body):
				ELambda(ps, rt, switch (body) {
					case TLBExpr(x): TLBExpr(recurseIntoExpr(x));
					case TLBBlock(ss): TLBBlock(rewriteStmts(ss));
				});
			case EBlockExpr(ss, tail):
				EBlockExpr(rewriteStmts(ss), tail != null ? recurseIntoExpr(tail) : null);
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(m, x): RERef(m, recurseIntoExpr(x));
					case REDeref(x): REDeref(recurseIntoExpr(x));
					case REClone(x): REClone(recurseIntoExpr(x));
					case RETryOp(x): RETryOp(recurseIntoExpr(x));
					case RERcRefCellNew(x): RERcRefCellNew(recurseIntoExpr(x));
					case REBorrowCall(x, m): REBorrowCall(recurseIntoExpr(x), m);
					case REBoxNew(x): REBoxNew(recurseIntoExpr(x));
					case REVecWithCapacity(x): REVecWithCapacity(recurseIntoExpr(x));
					case REStaticMutexSet(n, x): REStaticMutexSet(n, recurseIntoExpr(x));
					case REVecMacro(es): REVecMacro([for (x in es) recurseIntoExpr(x)]);
					case RESliceLit(es): RESliceLit([for (x in es) recurseIntoExpr(x)]);
					case REFormatMacro(fmt, es): REFormatMacro(fmt, [for (x in es) recurseIntoExpr(x)]);
					case REPathCall(segs, es): REPathCall(segs, [for (x in es) recurseIntoExpr(x)]);
					case REIfExpr(c, t, f): REIfExpr(recurseIntoExpr(c), recurseIntoExpr(t), recurseIntoExpr(f));
					case REMatchArm(subj, arms):
						REMatchArm(recurseIntoExpr(subj), [for (a in arms) {
							pat: a.pat,
							guard: a.guard != null ? recurseIntoExpr(a.guard) : null,
							value: recurseIntoExpr(a.value)
						}]);
					case REStructEnumMatch(subj, arms):
						REStructEnumMatch(recurseIntoExpr(subj), [for (a in arms) {
							enumName: a.enumName,
							variantName: a.variantName,
							fields: a.fields,
							isWildcard: a.isWildcard,
							value: recurseIntoExpr(a.value)
						}]);
					case REStructLit(tn, fs, sp):
						REStructLit(tn, [for (f in fs) {name: f.name, value: recurseIntoExpr(f.value)}], sp != null ? recurseIntoExpr(sp) : null);
					case REMoveClosure(ps, rt, ss): REMoveClosure(ps, rt, rewriteStmts(ss));
					case REBorrowClosure(ps, rt, ss): REBorrowClosure(ps, rt, rewriteStmts(ss));
					case REUnsafe(ss): REUnsafe(rewriteStmts(ss));
					case REBlockUnit(ss): REBlockUnit(rewriteStmts(ss));
					case REStaticMutexGet(_): ext;
				});
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): e.kind;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}
}

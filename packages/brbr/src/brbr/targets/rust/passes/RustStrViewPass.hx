package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private enum StrViewKind {
	SVKPlain;
	SVKOption;
}

/**
 * Promotes immutable local `String` / `Option<String>` bindings initialized
 * from `crate::boring_rt::str_char_at` to borrowed `&str` / `Option<&str>`
 * views using `crate::boring_rt::str_char_at_view` when every use in the
 * remainder of the block is strictly read-only and the source root is not
 * mutated while the view is live.
 */
class RustStrViewPass {
	public var lastPromotedCount:Int = 0;
	public var lastOptStrReturnCount:Int = 0;
	public var lastOptStrConsumerCount:Int = 0;

	var borrowParamStatus:Map<String, Map<Int, Bool>> = new Map();
	var optStrReturnFuncs:Map<String, Bool> = new Map();
	var optStrConsumerParams:Map<String, Map<Int, Bool>> = new Map();
	var ambiguousFreeFuncs:Map<String, Bool> = new Map();
	var unresolvedMethodNames:Map<String, Bool> = new Map();
	var curModuleName:String = "";

	static final readOnlyStrMethods:Map<String, Bool> = [
		"len" => true,
		"is_empty" => true,
		"as_str" => true,
		"as_bytes" => true,
		"chars" => true,
		"bytes" => true,
		"char_indices" => true,
		"encode_utf16" => true,
		"lines" => true,
		"split" => true,
		"split_whitespace" => true,
		"split_once" => true,
		"rsplit" => true,
		"rsplit_once" => true,
		"contains" => true,
		"starts_with" => true,
		"ends_with" => true,
		"find" => true,
		"rfind" => true,
		"trim" => true,
		"trim_start" => true,
		"trim_end" => true,
		"to_string" => true,
		"to_owned" => true,
		"to_lowercase" => true,
		"to_uppercase" => true,
		"parse" => true,
		"eq_ignore_ascii_case" => true,
		"is_ascii" => true,
		"repeat" => true,
		"replace" => true,
		"replacen" => true,
		"strip_prefix" => true,
		"strip_suffix" => true,
		"get" => true,
	];

	static final readOnlyRtHelpers:Map<String, Bool> = [
		"str_char_at" => true,
		"str_char_at_view" => true,
		"str_char_code_at" => true,
		"str_char_code_at_opt" => true,
		"str_substring" => true,
		"str_substring_view" => true,
		"str_substr" => true,
		"str_substr_from" => true,
		"str_utf16_len" => true,
		"str_index_of" => true,
		"str_index_of_from" => true,
		"str_last_index_of" => true,
		"str_last_index_of_from" => true,
		"str_starts_with" => true,
		"str_ends_with" => true,
		"str_split" => true,
		"parse_float" => true,
		"parse_int" => true,
	];

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustStrViewPass();
		return pass.runImpl(prog);
	}

	function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		borrowParamStatus = new Map();
		optStrReturnFuncs = new Map();
		optStrConsumerParams = new Map();
		ambiguousFreeFuncs = new Map();
		unresolvedMethodNames = new Map();
		var freeFuncCounts = new Map<String, Int>();
		for (file in prog.files) {
			for (decl in file.decls) {
				collectBorrowParamsDecl(decl);
				collectOptStrPreScanDecl(decl, freeFuncCounts);
			}
		}
		for (fnName in freeFuncCounts.keys()) {
			var cnt = freeFuncCounts.get(fnName);
			if (cnt != null && cnt > 1) ambiguousFreeFuncs.set(fnName, true);
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (decl in file.decls) {
				outDecls.push(rewriteDecl(decl));
			}
			outFiles.push({
				moduleName: file.moduleName,
				outputPath: file.outputPath,
				isTest: file.isTest,
				headerComments: file.headerComments,
				imports: file.imports,
				requiredHelpers: file.requiredHelpers,
				decls: outDecls
			});
		}
		// Promote Option<String> functions returning views of their single &str param -> Option<&str>,
		// and read-only &Option<String> consumer params -> Option<&str>.
		var filesAfterSig:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in outFiles) {
			curModuleName = file.moduleName != null ? file.moduleName : "";
			var declsAfterSig:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (decl in file.decls) {
				declsAfterSig.push(promoteOptStrSigsDecl(decl));
			}
			filesAfterSig.push({
				moduleName: file.moduleName,
				outputPath: file.outputPath,
				isTest: file.isTest,
				headerComments: file.headerComments,
				imports: file.imports,
				requiredHelpers: file.requiredHelpers,
				decls: declsAfterSig
			});
		}
		curModuleName = "";
		if (lastOptStrReturnCount > 0 || lastOptStrConsumerCount > 0) {
			var finalFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (file in filesAfterSig) {
				curModuleName = file.moduleName != null ? file.moduleName : "";
				var finalDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (decl in file.decls) {
					finalDecls.push(rewriteOptStrCallsDecl(decl));
				}
				finalFiles.push({
					moduleName: file.moduleName,
					outputPath: file.outputPath,
					isTest: file.isTest,
					headerComments: file.headerComments,
					imports: file.imports,
					requiredHelpers: file.requiredHelpers,
					decls: finalDecls
				});
			}
			curModuleName = "";
			filesAfterSig = finalFiles;
		}
		if (lastPromotedCount == 0 && lastOptStrReturnCount == 0 && lastOptStrConsumerCount == 0) {
			return prog;
		}
		return {
			target: prog.target,
			files: filesAfterSig,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	function isBorrowedStrTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(false, _, TTyScalar(TSString))): true;
			case TTyExt(RTRef(false, _, TTyNamed(_, "str" | "String", []))): true;
			case _: false;
		};
	}

	function recordFuncBorrowParams(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var pmap = borrowParamStatus.get(fn.name);
		if (pmap == null) {
			pmap = new Map<Int, Bool>();
			borrowParamStatus.set(fn.name, pmap);
		}
		var offset = 0;
		for (i in 0...fn.params.length) {
			if (i == 0 && fn.params[i].name == "self") {
				offset = 1;
				continue;
			}
			var argIdx = i - offset;
			var ok = isBorrowedStrTy(fn.params[i].ty);
			if (!pmap.exists(argIdx)) {
				pmap.set(argIdx, ok);
			} else if (!ok) {
				pmap.set(argIdx, false);
			}
		}
	}

	function isParamBorrowedStr(calleeName:String, argIdx:Int):Bool {
		var pmap = borrowParamStatus.get(calleeName);
		if (pmap == null) return false;
		return pmap.get(argIdx) == true;
	}

	function collectBorrowParamsDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(s):
				if (s.ctor != null) recordFuncBorrowParams(s.ctor);
				for (m in s.methods) recordFuncBorrowParams(m);
				for (sm in s.staticMethods) recordFuncBorrowParams(sm);
			case DFunc(fn):
				recordFuncBorrowParams(fn);
			case DExt(RDAttr(_, inner)):
				collectBorrowParamsDecl(inner);
			case DExt(RDImplBlock(_, _, methods, _)):
				for (m in methods) recordFuncBorrowParams(m);
			case DExt(RDTraitImpl(_, _, _, methods)):
				for (m in methods) recordFuncBorrowParams(m);
			case DExt(RDImmutableRcStruct(s, _, _)):
				if (s.ctor != null) recordFuncBorrowParams(s.ctor);
				for (m in s.methods) recordFuncBorrowParams(m);
				for (sm in s.staticMethods) recordFuncBorrowParams(sm);
			case _:
		}
	}

	function rewriteDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(s):
				DClass({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor != null ? rewriteFunc(s.ctor) : null,
					fields: s.fields,
					methods: [for (m in s.methods) rewriteFunc(m)],
					statics: s.statics,
					staticMethods: [for (sm in s.staticMethods) rewriteFunc(sm)],
					span: s.span
				});
			case DFunc(fn):
				DFunc(rewriteFunc(fn));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner)));
			case DExt(RDImplBlock(tn, tp, methods, consts)):
				DExt(RDImplBlock(tn, tp, [for (m in methods) rewriteFunc(m)], consts));
			case DExt(RDTraitImpl(tr, tn, tp, methods)):
				DExt(RDTraitImpl(tr, tn, tp, [for (m in methods) rewriteFunc(m)]));
			case DExt(RDImmutableRcStruct(s, der, useArc)):
				DExt(RDImmutableRcStruct({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor != null ? rewriteFunc(s.ctor) : null,
					fields: s.fields,
					methods: [for (m in s.methods) rewriteFunc(m)],
					statics: s.statics,
					staticMethods: [for (sm in s.staticMethods) rewriteFunc(sm)],
					span: s.span
				}, der, useArc));
			case _:
				decl;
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

	function isPlainStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case TTyNamed(_, "String" | "std::string::String", []): true;
			case _: false;
		};
	}

	function isOptionStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(inner): isPlainStringTy(inner);
			case TTyNamed(_, "Option", [inner]): isPlainStringTy(inner);
			case _: false;
		};
	}

	function isStrCharAtCall(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EExt(REPathCall(segs, args)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && segs[2] == "str_char_at" && args.length == 2):
				true;
			case _:
				false;
		};
	}

	function isNoneExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull): true;
			case EIdent("None"): true;
			case EQualifiedIdent(_, "None"): true;
			case _: false;
		};
	}

	function unwrapSomeArg(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (e.kind) {
			case ECall(TCTFreeFunc("Some", _), [arg]): arg;
			case EExt(REPathCall(["Some"], [arg])): arg;
			case EExt(REPathCall(["Option", "Some"], [arg])): arg;
			case _: null;
		};
	}

	function collectViewInitRoots(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, kind:StrViewKind, roots:Map<String, Bool>):Bool {
		if (e == null) return false;
		return switch (kind) {
			case SVKPlain:
				if (isStrCharAtCall(e)) {
					switch (e.kind) {
						case EExt(REPathCall(_, args)):
							var r = rootIdentOf(args[0]);
							if (r == null) return false;
							roots.set(r, true);
							return true;
						case _: return false;
					}
				}
				false;
			case SVKOption:
				if (isNoneExpr(e)) return true;
				var someArg = unwrapSomeArg(e);
				if (someArg != null) {
					return collectViewInitRoots(someArg, SVKPlain, roots);
				}
				switch (e.kind) {
					case ECond(_, t, el):
						collectViewInitRoots(t, SVKOption, roots) && collectViewInitRoots(el, SVKOption, roots);
					case EExt(REIfExpr(_, t, el)):
						collectViewInitRoots(t, SVKOption, roots) && collectViewInitRoots(el, SVKOption, roots);
					case EExt(REMatchArm(_, arms)):
						if (arms.length == 0) return false;
						for (a in arms) {
							if (!collectViewInitRoots(a.value, SVKOption, roots)) return false;
						}
						true;
					case _:
						false;
				}
		};
	}

	function rootIdentOf(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EExt(RERef(_, inner) | REDeref(inner) | REClone(inner)): rootIdentOf(inner);
			case EField(recv, _): rootIdentOf(recv);
			case EIndex(recv, _): rootIdentOf(recv);
			case _: null;
		};
	}

	function rewriteViewInit(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk = switch (e.kind) {
			case EExt(REPathCall(segs, args)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && segs[2] == "str_char_at" && args.length == 2):
				EExt(REPathCall(["crate", "boring_rt", "str_char_at_view"], args));
			case ECall(TCTFreeFunc("Some", m), [arg]):
				ECall(TCTFreeFunc("Some", m), [rewriteViewInit(arg)]);
			case EExt(REPathCall(segs, [arg])) if ((segs.length == 1 && segs[0] == "Some") || (segs.length == 2 && segs[0] == "Option" && segs[1] == "Some")):
				EExt(REPathCall(segs, [rewriteViewInit(arg)]));
			case ECond(c, t, el):
				ECond(c, rewriteViewInit(t), rewriteViewInit(el));
			case EExt(REIfExpr(c, t, el)):
				EExt(REIfExpr(c, rewriteViewInit(t), rewriteViewInit(el)));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(subj, [for (a in arms) {pat: a.pat, guard: a.guard, value: rewriteViewInit(a.value)}]));
			case _:
				e.kind;
		};
		return {kind: nk, ty: e.ty, span: e.span};
	}

	function stmtsMutateRoot(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, roots:Map<String, Bool>):Bool {
		for (s in stmts) {
			if (stmtMutatesRoot(s, roots)) return true;
		}
		return false;
	}

	function stmtMutatesRoot(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, roots:Map<String, Bool>):Bool {
		return switch (s) {
			case SAssign(t, _, v, _):
				var rt = rootIdentOf(t);
				(rt != null && roots.exists(rt)) || exprMutatesRoot(v, roots);
			case SExt(RSMutAssign(t, v)):
				var rt = rootIdentOf(t);
				(rt != null && roots.exists(rt)) || exprMutatesRoot(v, roots);
			case SLocal(_, _, _, init, _):
				init != null && exprMutatesRoot(init, roots);
			case SExpr(e, _):
				exprMutatesRoot(e, roots);
			case SReturn(e, _):
				e != null && exprMutatesRoot(e, roots);
			case SIf(c, t, el, _):
				exprMutatesRoot(c, roots) || stmtsMutateRoot(t, roots) || (el != null && stmtsMutateRoot(el, roots));
			case SWhile(c, b, _):
				exprMutatesRoot(c, roots) || stmtsMutateRoot(b, roots);
			case SForRange(_, a, b, _, body, _):
				exprMutatesRoot(a, roots) || exprMutatesRoot(b, roots) || stmtsMutateRoot(body, roots);
			case SForIter(_, it, body, _):
				exprMutatesRoot(it, roots) || stmtsMutateRoot(body, roots);
			case SBlock(b, _):
				stmtsMutateRoot(b, roots);
			case SExt(RSLoop(b)):
				stmtsMutateRoot(b, roots);
			case SExt(RSExprTail(e)):
				exprMutatesRoot(e, roots);
			case SSwitch(subj, arms, defArm, _):
				if (exprMutatesRoot(subj, roots)) return true;
				for (a in arms) {
					if ((a.guard != null && exprMutatesRoot(a.guard, roots)) || stmtsMutateRoot(a.body, roots)) return true;
				}
				defArm != null && stmtsMutateRoot(defArm, roots);
			case _:
				false;
		};
	}

	function exprMutatesRoot(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, roots:Map<String, Bool>):Bool {
		return switch (e.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				false;
			case EField(recv, _):
				exprMutatesRoot(recv, roots);
			case EIndex(recv, idx):
				exprMutatesRoot(recv, roots) || exprMutatesRoot(idx, roots);
			case ECall(target, args):
				for (a in args) {
					if (exprMutatesRoot(a, roots)) return true;
				}
				switch (target) {
					case TCTMethod(recv, m):
						if (m == "push" || m == "push_str" || m == "pop" || m == "insert" || m == "remove" || m == "clear" || m == "truncate" || m == "retain" || m == "sort" || m == "borrow_mut") {
							var r = rootIdentOf(recv);
							if (r != null && roots.exists(r)) return true;
						}
						exprMutatesRoot(recv, roots);
					case TCTClosure(callee):
						exprMutatesRoot(callee, roots);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
						false;
				}
			case EUnary(_, operand):
				exprMutatesRoot(operand, roots);
			case EBinary(_, l, r):
				exprMutatesRoot(l, roots) || exprMutatesRoot(r, roots);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) {
					if (exprMutatesRoot(el, roots)) return true;
				}
				false;
			case ERecordLit(_, fields):
				for (f in fields) {
					if (exprMutatesRoot(f.value, roots)) return true;
				}
				false;
			case ECond(c, t, el):
				exprMutatesRoot(c, roots) || exprMutatesRoot(t, roots) || exprMutatesRoot(el, roots);
			case ECast(inner, _, _):
				exprMutatesRoot(inner, roots);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): exprMutatesRoot(be, roots);
					case TLBBlock(ss): stmtsMutateRoot(ss, roots);
				}
			case EBlockExpr(ss, tail):
				stmtsMutateRoot(ss, roots) || (tail != null && exprMutatesRoot(tail, roots));
			case EExt(ext):
				switch (ext) {
					case RERef(isMut, inner):
						var r = rootIdentOf(inner);
						(isMut && r != null && roots.exists(r)) || exprMutatesRoot(inner, roots);
					case REBorrowCall(recv, isMut):
						var r = rootIdentOf(recv);
						(isMut && r != null && roots.exists(r)) || exprMutatesRoot(recv, roots);
					case REDeref(inner) | REClone(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REVecWithCapacity(inner) | REStaticMutexSet(_, inner):
						exprMutatesRoot(inner, roots);
					case REStaticMutexGet(_):
						false;
					case REVecMacro(elems) | RESliceLit(elems):
						for (el in elems) {
							if (exprMutatesRoot(el, roots)) return true;
						}
						false;
					case REFormatMacro(_, args) | REPathCall(_, args):
						for (a in args) {
							if (exprMutatesRoot(a, roots)) return true;
						}
						false;
					case REStructLit(_, fields, spread):
						for (f in fields) {
							if (exprMutatesRoot(f.value, roots)) return true;
						}
						spread != null && exprMutatesRoot(spread, roots);
					case REIfExpr(c, t, el):
						exprMutatesRoot(c, roots) || exprMutatesRoot(t, roots) || exprMutatesRoot(el, roots);
					case REMatchArm(subj, arms):
						if (exprMutatesRoot(subj, roots)) return true;
						for (a in arms) {
							if ((a.guard != null && exprMutatesRoot(a.guard, roots)) || exprMutatesRoot(a.value, roots)) return true;
						}
						false;
					case REStructEnumMatch(subj, arms):
						if (exprMutatesRoot(subj, roots)) return true;
						for (a in arms) {
							if (exprMutatesRoot(a.value, roots)) return true;
						}
						false;
					case REBlockUnit(ss) | REUnsafe(ss) | REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss):
						stmtsMutateRoot(ss, roots);
				}
		};
	}

	function usesSafeInStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String, kind:StrViewKind):Bool {
		for (s in stmts) {
			if (!usesSafeInStmt(s, name, kind)) return false;
		}
		return true;
	}

	function usesSafeInStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String, kind:StrViewKind):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _):
				init == null || usesSafeInExpr(init, name, kind, false);
			case SAssign(t, op, v, _):
				if (identEq(t, name)) return false;
				if (kind == SVKPlain && op == TBAdd && isRefOrIdent(v, name)) {
					return true;
				}
				usesSafeInExpr(t, name, kind, false) && usesSafeInExpr(v, name, kind, false);
			case SExt(RSMutAssign(t, v)):
				if (identEq(t, name)) return false;
				usesSafeInExpr(t, name, kind, false) && usesSafeInExpr(v, name, kind, false);
			case SExpr(e, _):
				usesSafeInExpr(e, name, kind, false);
			case SReturn(e, _):
				e == null || usesSafeInExpr(e, name, kind, false);
			case SIf(c, t, el, _):
				usesSafeInExpr(c, name, kind, false) && usesSafeInStmts(t, name, kind) && (el == null || usesSafeInStmts(el, name, kind));
			case SWhile(c, b, _):
				usesSafeInExpr(c, name, kind, false) && usesSafeInStmts(b, name, kind);
			case SForRange(_, a, b, _, body, _):
				usesSafeInExpr(a, name, kind, false) && usesSafeInExpr(b, name, kind, false) && usesSafeInStmts(body, name, kind);
			case SForIter(_, it, body, _):
				usesSafeInExpr(it, name, kind, false) && usesSafeInStmts(body, name, kind);
			case SBlock(b, _):
				usesSafeInStmts(b, name, kind);
			case SExt(RSLoop(b)):
				usesSafeInStmts(b, name, kind);
			case SExt(RSExprTail(e)):
				usesSafeInExpr(e, name, kind, false);
			case SSwitch(subj, arms, defArm, _):
				if (kind == SVKOption && isRefOrIdent(subj, name)) {
					for (a in arms) {
						var bind = matchSomeBind(a.pattern);
						if (bind != null) {
							if (a.guard != null && !usesSafeInExpr(a.guard, bind, SVKPlain, false)) return false;
							if (!usesSafeInStmts(a.body, bind, SVKPlain)) return false;
						} else {
							if (a.guard != null && !usesSafeInExpr(a.guard, name, kind, false)) return false;
							if (!usesSafeInStmts(a.body, name, kind)) return false;
						}
					}
					return defArm == null || usesSafeInStmts(defArm, name, kind);
				}
				if (!usesSafeInExpr(subj, name, kind, false)) return false;
				for (a in arms) {
					if ((a.guard != null && !usesSafeInExpr(a.guard, name, kind, false)) || !usesSafeInStmts(a.body, name, kind)) return false;
				}
				defArm == null || usesSafeInStmts(defArm, name, kind);
			case _:
				!stmtMentionsIdent(s, name);
		};
	}

	function usesSafeInExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, kind:StrViewKind, allowReadOnly:Bool):Bool {
		if (e == null) return true;
		return switch (e.kind) {
			case EIdent(id):
				id != name || allowReadOnly;
			case EExt(RERef(false, {kind: EIdent(id)})):
				id != name || allowReadOnly;
			case EExt(RERef(true, inner)):
				!exprMentionsIdent(inner, name);
			case ECall(TCTMethod(recv, m), args):
				if (isRefOrIdent(recv, name)) {
					if (kind == SVKPlain && readOnlyStrMethods.exists(m) && m != "to_string" && m != "to_owned") {
						for (a in args) if (!usesSafeInExpr(a, name, kind, false)) return false;
						return true;
					}
					if (kind == SVKOption && (m == "is_some" || m == "is_none")) {
						for (a in args) if (!usesSafeInExpr(a, name, kind, false)) return false;
						return true;
					}
					return false;
				}
				if (kind == SVKPlain && m == "push_str" && args.length == 1 && isRefOrIdent(args[0], name)) {
					return usesSafeInExpr(recv, name, kind, false);
				}
				if (!usesSafeInExpr(recv, name, kind, false)) return false;
				for (i in 0...args.length) {
					var argOk = kind == SVKPlain && isParamBorrowedStr(m, i) && isRefOrIdent(args[i], name);
					if (!argOk && !usesSafeInExpr(args[i], name, kind, false)) return false;
				}
				true;
			case ECall(TCTStaticMethod(_, fn), args):
				for (i in 0...args.length) {
					var argOk = kind == SVKPlain && isParamBorrowedStr(fn, i) && isRefOrToStringOf(args[i], name);
					if (!argOk && !usesSafeInExpr(args[i], name, kind, false)) return false;
				}
				true;
			case ECall(TCTFreeFunc(fn, _), args):
				for (i in 0...args.length) {
					var argOk = kind == SVKPlain && isParamBorrowedStr(fn, i) && isRefOrToStringOf(args[i], name);
					if (!argOk && !usesSafeInExpr(args[i], name, kind, false)) return false;
				}
				true;
			case EExt(REPathCall(segs, args)):
				var fn = segs.length > 0 ? segs[segs.length - 1] : "";
				var isRtRead = segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && readOnlyRtHelpers.exists(fn);
				for (i in 0...args.length) {
					var argOk = kind == SVKPlain && ((isRtRead && i == 0) || isParamBorrowedStr(fn, i)) && isRefOrToStringOf(args[i], name);
					if (!argOk && !usesSafeInExpr(args[i], name, kind, false)) return false;
				}
				true;
			case EBinary(TBEq | TBNotEq, l, r) if (kind == SVKPlain):
				var lOk = isRefOrIdent(l, name) || isAsStrOf(l, name) || usesSafeInExpr(l, name, kind, false);
				var rOk = isRefOrIdent(r, name) || isAsStrOf(r, name) || usesSafeInExpr(r, name, kind, false);
				lOk && rOk;
			case EBinary(_, l, r):
				usesSafeInExpr(l, name, kind, false) && usesSafeInExpr(r, name, kind, false);
			case EUnary(_, inner):
				usesSafeInExpr(inner, name, kind, false);
			case ECond(c, t, el):
				usesSafeInExpr(c, name, kind, false) && usesSafeInExpr(t, name, kind, false) && usesSafeInExpr(el, name, kind, false);
			case EExt(REIfExpr(c, t, el)):
				usesSafeInExpr(c, name, kind, false) && usesSafeInExpr(t, name, kind, false) && usesSafeInExpr(el, name, kind, false);
			case EExt(REMatchArm(subj, arms)):
				if (kind == SVKOption && isRefOrDerefOrIdent(subj, name)) {
					for (a in arms) {
						var bind = matchSomeBind(a.pat);
						if (bind != null) {
							if (a.guard != null && !usesSafeInExpr(a.guard, bind, SVKPlain, false)) return false;
							if (!usesSafeInExpr(a.value, bind, SVKPlain, false)) return false;
						} else {
							if (a.guard != null && !usesSafeInExpr(a.guard, name, kind, false)) return false;
							if (!usesSafeInExpr(a.value, name, kind, false)) return false;
						}
					}
					return true;
				}
				if (!usesSafeInExpr(subj, name, kind, false)) return false;
				for (a in arms) {
					if ((a.guard != null && !usesSafeInExpr(a.guard, name, kind, false)) || !usesSafeInExpr(a.value, name, kind, false)) return false;
				}
				true;
			case EBlockExpr(ss, tail):
				usesSafeInStmts(ss, name, kind) && (tail == null || usesSafeInExpr(tail, name, kind, false));
			case EExt(REBorrowCall(recv, false)):
				usesSafeInExpr(recv, name, kind, allowReadOnly);
			case EExt(REFormatMacro(_, args)):
				for (a in args) if (!usesSafeInExpr(a, name, kind, kind == SVKPlain)) return false;
				true;
			case _:
				!exprMentionsIdent(e, name);
		};
	}

	function matchSomeBind(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (pat) {
			case PEnum(_, vname, [PBind(b, _)]) if (vname == "Some" || vname == "Option::Some"): b;
			case _: null;
		};
	}

	function identEq(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(id): id == name;
			case _: false;
		};
	}

	function isRefOrIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(id): id == name;
			case EExt(RERef(false, {kind: EIdent(id)})): id == name;
			case EExt(REBorrowCall({kind: EIdent(id)}, false)): id == name;
			case _: false;
		};
	}

	function isRefOrDerefOrIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(id): id == name;
			case EExt(RERef(false, inner) | REDeref(inner) | REClone(inner) | REBorrowCall(inner, false)): isRefOrDerefOrIdent(inner, name);
			case _: false;
		};
	}

	function isRefOrToStringOf(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(id): id == name;
			case EExt(RERef(false, inner) | REBorrowCall(inner, false)): isRefOrToStringOf(inner, name);
			case ECall(TCTMethod(recv, "to_string" | "to_owned" | "as_str"), []): isRefOrToStringOf(recv, name);
			case _: false;
		};
	}

	function isAsStrOf(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, "as_str"), []): isRefOrIdent(recv, name);
			case _: false;
		};
	}

	function exprMentionsIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EIdent(id): id == name;
			case EExt(RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner) | REBorrowCall(inner, _)): exprMentionsIdent(inner, name);
			case ECall(TCTMethod(recv, _), args):
				if (exprMentionsIdent(recv, name)) return true;
				for (a in args) if (exprMentionsIdent(a, name)) return true;
				false;
			case ECall(_, args) | EExt(REPathCall(_, args)) | EExt(REFormatMacro(_, args)):
				for (a in args) if (exprMentionsIdent(a, name)) return true;
				false;
			case EBinary(_, l, r): exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case EUnary(_, inner): exprMentionsIdent(inner, name);
			case EField(recv, _): exprMentionsIdent(recv, name);
			case EIndex(recv, idx): exprMentionsIdent(recv, name) || exprMentionsIdent(idx, name);
			case ECond(c, t, el) | EExt(REIfExpr(c, t, el)):
				exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(el, name);
			case EBlockExpr(ss, tail):
				for (s in ss) if (stmtMentionsIdent(s, name)) return true;
				tail != null && exprMentionsIdent(tail, name);
			case EExt(REMatchArm(subj, arms)):
				if (exprMentionsIdent(subj, name)) return true;
				for (a in arms) {
					if ((a.guard != null && exprMentionsIdent(a.guard, name)) || exprMentionsIdent(a.value, name)) return true;
				}
				false;
			case EArrayLit(es) | ETupleLit(es) | EExt(REVecMacro(es)) | EExt(RESliceLit(es)):
				for (x in es) if (exprMentionsIdent(x, name)) return true;
				false;
			case ERecordLit(_, fields) | EExt(REStructLit(_, fields, _)):
				for (f in fields) if (exprMentionsIdent(f.value, name)) return true;
				false;
			case ECast(inner, _, _): exprMentionsIdent(inner, name);
			case _: false;
		};
	}

	function stmtMentionsIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprMentionsIdent(init, name);
			case SAssign(t, _, v, _) | SExt(RSMutAssign(t, v)): exprMentionsIdent(t, name) || exprMentionsIdent(v, name);
			case SExpr(e, _): exprMentionsIdent(e, name);
			case SReturn(e, _): e != null && exprMentionsIdent(e, name);
			case SIf(c, t, el, _):
				if (exprMentionsIdent(c, name)) return true;
				for (st in t) if (stmtMentionsIdent(st, name)) return true;
				if (el != null) for (st in el) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SWhile(c, b, _):
				if (exprMentionsIdent(c, name)) return true;
				for (st in b) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SBlock(b, _) | SExt(RSLoop(b)):
				for (st in b) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SExt(RSExprTail(e)): exprMentionsIdent(e, name);
			case _: true;
		};
	}

	function rewriteOptMatchOnPromotedStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String, isPlain:Bool = false):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) rewriteOptMatchOnPromotedStmt(s, name, isPlain)];
	}

	function rewriteOptMatchOnPromotedStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String, isPlain:Bool):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : rewriteOptMatchOnPromotedExpr(init, name, isPlain), sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteOptMatchOnPromotedExpr(t, name, isPlain), op, rewriteOptMatchOnPromotedExpr(v, name, isPlain), sp);
			case SExpr(e, sp):
				SExpr(rewriteOptMatchOnPromotedExpr(e, name, isPlain), sp);
			case SReturn(e, sp):
				SReturn(e == null ? null : rewriteOptMatchOnPromotedExpr(e, name, isPlain), sp);
			case SIf(c, t, el, sp):
				SIf(rewriteOptMatchOnPromotedExpr(c, name, isPlain), rewriteOptMatchOnPromotedStmts(t, name, isPlain), el == null ? null : rewriteOptMatchOnPromotedStmts(el, name, isPlain), sp);
			case SWhile(c, b, sp):
				SWhile(rewriteOptMatchOnPromotedExpr(c, name, isPlain), rewriteOptMatchOnPromotedStmts(b, name, isPlain), sp);
			case SForRange(v, a, b, inc, body, sp):
				SForRange(v, rewriteOptMatchOnPromotedExpr(a, name, isPlain), rewriteOptMatchOnPromotedExpr(b, name, isPlain), inc, rewriteOptMatchOnPromotedStmts(body, name, isPlain), sp);
			case SForIter(v, it, body, sp):
				SForIter(v, rewriteOptMatchOnPromotedExpr(it, name, isPlain), rewriteOptMatchOnPromotedStmts(body, name, isPlain), sp);
			case SBlock(b, sp):
				SBlock(rewriteOptMatchOnPromotedStmts(b, name, isPlain), sp);
			case SExt(RSLoop(b)):
				SExt(RSLoop(rewriteOptMatchOnPromotedStmts(b, name, isPlain)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteOptMatchOnPromotedExpr(e, name, isPlain)));
			case SSwitch(subj, arms, defArm, sp):
				var ns = isRefOrIdent(subj, name) ? CoreAst.mkExpr(EIdent(name), subj.ty, subj.span) : rewriteOptMatchOnPromotedExpr(subj, name, isPlain);
				SSwitch(ns, [for (a in arms) {
					pattern: a.pattern,
					guard: a.guard == null ? null : rewriteOptMatchOnPromotedExpr(a.guard, name, isPlain),
					body: rewriteOptMatchOnPromotedStmts(a.body, name, isPlain)
				}], defArm == null ? null : rewriteOptMatchOnPromotedStmts(defArm, name, isPlain), sp);
			case _: s;
		};
	}

	function rewriteOptMatchOnPromotedExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String, isPlain:Bool):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var strRefTy:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyNamed("", "str", [])));
		var nk = switch (e.kind) {
			case EIdent(id) if (isPlain && id == name):
				return {kind: EIdent(id), ty: strRefTy, span: e.span};
			case ECall(TCTMethod(recv, "as_str"), []) if (isRefOrIdent(recv, name)):
				return {kind: EIdent(name), ty: strRefTy, span: e.span};
			case EExt(REMatchArm(subj, arms)):
				var ns = isRefOrDerefOrIdent(subj, name) ? CoreAst.mkExpr(EIdent(name), subj.ty, subj.span) : rewriteOptMatchOnPromotedExpr(subj, name, isPlain);
				EExt(REMatchArm(ns, [for (a in arms) {
					var bind = matchSomeBind(a.pat);
					var val = bind != null ? rewriteOptMatchOnPromotedExpr(a.value, bind, true) : rewriteOptMatchOnPromotedExpr(a.value, name, isPlain);
					{
						pat: a.pat,
						guard: a.guard == null ? null : (bind != null ? rewriteOptMatchOnPromotedExpr(a.guard, bind, true) : rewriteOptMatchOnPromotedExpr(a.guard, name, isPlain)),
						value: val
					};
				}]));
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, m): TCTMethod(rewriteOptMatchOnPromotedExpr(r, name, isPlain), m);
					case _: t;
				};
				var fnName = switch (t) {
					case TCTStaticMethod(_, fn): fn;
					case TCTFreeFunc(fn, _): fn;
					case TCTMethod(_, m): m;
					case _: "";
				};
				var nargs = [for (i in 0...args.length) {
					var a = args[i];
					if (isPlain && fnName != "" && isParamBorrowedStr(fnName, i) && isRefOrToStringOf(a, name)) {
						CoreAst.mkExpr(EIdent(name), strRefTy, a.span);
					} else {
						rewriteOptMatchOnPromotedExpr(a, name, isPlain);
					}
				}];
				ECall(nt, nargs);
			case EBinary(op, l, r):
				EBinary(op, rewriteOptMatchOnPromotedExpr(l, name, isPlain), rewriteOptMatchOnPromotedExpr(r, name, isPlain));
			case ECond(c, t, el):
				ECond(rewriteOptMatchOnPromotedExpr(c, name, isPlain), rewriteOptMatchOnPromotedExpr(t, name, isPlain), rewriteOptMatchOnPromotedExpr(el, name, isPlain));
			case EExt(REIfExpr(c, t, el)):
				EExt(REIfExpr(rewriteOptMatchOnPromotedExpr(c, name, isPlain), rewriteOptMatchOnPromotedExpr(t, name, isPlain), rewriteOptMatchOnPromotedExpr(el, name, isPlain)));
			case EBlockExpr(ss, tail):
				EBlockExpr(rewriteOptMatchOnPromotedStmts(ss, name, isPlain), tail == null ? null : rewriteOptMatchOnPromotedExpr(tail, name, isPlain));
			case _: e.kind;
		};
		return {kind: nk, ty: e.ty, span: e.span};
	}

	function rewriteStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (s) {
				case SLocal(name, ty, TMLet, init, sp) if (init != null && (isPlainStringTy(ty) || isOptionStringTy(ty))):
					var kind = isPlainStringTy(ty) ? SVKPlain : SVKOption;
					var roots = new Map<String, Bool>();
					var rest = stmts.slice(i + 1);
					if (collectViewInitRoots(init, kind, roots) && !stmtsMutateRoot(rest, roots) && usesSafeInStmts(rest, name, kind)) {
						var strRefTy:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyNamed("", "str", [])));
						var newTy = kind == SVKPlain ? strRefTy : TTyNullable(strRefTy);
						var newInit = rewriteViewInit(init);
						out.push(SLocal(name, newTy, TMLet, newInit, sp));
						lastPromotedCount = lastPromotedCount + 1;
						var nextRest = rewriteStmts(rewriteOptMatchOnPromotedStmts(rest, name, kind == SVKPlain));
						for (ns in nextRest) out.push(ns);
						return out;
					}
					out.push(s);
				case SIf(c, t, el, sp):
					out.push(SIf(c, rewriteStmts(t), el == null ? null : rewriteStmts(el), sp));
				case SWhile(c, b, sp):
					out.push(SWhile(c, rewriteStmts(b), sp));
				case SForRange(v, a, b, inc, body, sp):
					out.push(SForRange(v, a, b, inc, rewriteStmts(body), sp));
				case SForIter(v, it, body, sp):
					out.push(SForIter(v, it, rewriteStmts(body), sp));
				case SBlock(b, sp):
					out.push(SBlock(rewriteStmts(b), sp));
				case SExt(RSLoop(b)):
					out.push(SExt(RSLoop(rewriteStmts(b))));
				case SSwitch(subj, arms, defArm, sp):
					out.push(SSwitch(subj, [for (a in arms) {pattern: a.pattern, guard: a.guard, body: rewriteStmts(a.body)}], defArm == null ? null : rewriteStmts(defArm), sp));
				case _:
					out.push(s);
			}
			i = i + 1;
		}
		return out;
	}

	function isRefOptionStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(false, _, inner)): isOptionStringTy(inner);
			case _: false;
		};
	}

	function isRefTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(_, _, _)): true;
			case _: false;
		};
	}

	function isOptStrViewReturnExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, paramName:String):Bool {
		if (e == null) return false;
		if (isNoneExpr(e)) return true;
		var someArg = unwrapSomeArg(e);
		if (someArg != null) {
			return switch (someArg.kind) {
				case EExt(REPathCall(segs, args)) if (segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && (segs[2] == "str_char_at" || segs[2] == "str_char_at_view") && args.length == 2):
					rootIdentOf(args[0]) == paramName;
				case _: false;
			};
		}
		return switch (e.kind) {
			case ECond(_, t, el) | EExt(REIfExpr(_, t, el)):
				isOptStrViewReturnExpr(t, paramName) && isOptStrViewReturnExpr(el, paramName);
			case EExt(REMatchArm(_, arms)):
				if (arms.length == 0) return false;
				for (a in arms) {
					if (!isOptStrViewReturnExpr(a.value, paramName)) return false;
				}
				true;
			case _: false;
		};
	}

	function bodyReturnsOnlyOptStrView(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, paramName:String):Bool {
		var sawReturn = false;
		for (s in stmts) {
			switch (s) {
				case SReturn(e, _):
					if (e == null || !isOptStrViewReturnExpr(e, paramName)) return false;
					sawReturn = true;
				case SExt(RSExprTail(e)):
					if (!isOptStrViewReturnExpr(e, paramName)) return false;
					sawReturn = true;
				case SIf(_, t, el, _):
					if (bodyReturnsOnlyOptStrView(t, paramName)) sawReturn = true;
					else if (stmtsHaveReturn(t)) return false;
					if (el != null) {
						if (bodyReturnsOnlyOptStrView(el, paramName)) sawReturn = true;
						else if (stmtsHaveReturn(el)) return false;
					}
				case SBlock(b, _):
					if (bodyReturnsOnlyOptStrView(b, paramName)) sawReturn = true;
					else if (stmtsHaveReturn(b)) return false;
				case _:
					if (stmtsHaveReturn([s])) return false;
			}
		}
		return sawReturn;
	}

	function stmtsHaveReturn(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
		for (s in stmts) {
			switch (s) {
				case SReturn(_, _): return true;
				case SIf(_, t, el, _):
					if (stmtsHaveReturn(t) || (el != null && stmtsHaveReturn(el))) return true;
				case SWhile(_, b, _) | SForRange(_, _, _, _, b, _) | SForIter(_, _, b, _) | SBlock(b, _) | SExt(RSLoop(b)):
					if (stmtsHaveReturn(b)) return true;
				case SSwitch(_, arms, defArm, _):
					for (a in arms) if (stmtsHaveReturn(a.body)) return true;
					if (defArm != null && stmtsHaveReturn(defArm)) return true;
				case _:
			}
		}
		return false;
	}

	function rewriteOptStrReturnStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) switch (s) {
			case SReturn(e, sp) if (e != null): SReturn(rewriteViewInit(e), sp);
			case SExt(RSExprTail(e)): SExt(RSExprTail(rewriteViewInit(e)));
			case SIf(c, t, el, sp): SIf(c, rewriteOptStrReturnStmts(t), el == null ? null : rewriteOptStrReturnStmts(el), sp);
			case SBlock(b, sp): SBlock(rewriteOptStrReturnStmts(b), sp);
			case _: s;
		}];
	}

	function isCloneDerefOf(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EExt(REClone({kind: EExt(REDeref(inner))})): identEq(inner, name);
			case EExt(REClone(inner)): identEq(inner, name);
			case ECall(TCTMethod({kind: EExt(REDeref(inner))}, "clone"), []): identEq(inner, name);
			case ECall(TCTMethod(inner, "clone"), []): identEq(inner, name);
			case _: false;
		};
	}

	function consumerUsesOptStrSafelyInStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (i in 0...stmts.length) {
			var s = stmts[i];
			switch (s) {
				case SExt(RSLetElse(pat, init, elseBody)):
					var bind = matchSomeBind(pat);
					if (bind != null && isCloneDerefOf(init, name)) {
						if (!consumerUsesOptStrSafelyInStmts(elseBody, name)) return false;
						var rest = stmts.slice(i + 1);
						return usesSafeInStmts(rest, bind, SVKPlain) && consumerUsesOptStrSafelyInStmts(rest, name);
					}
					if (!usesSafeInExpr(init, name, SVKOption, false) || !consumerUsesOptStrSafelyInStmts(elseBody, name)) return false;
				case _:
					if (!consumerUsesOptStrSafelyInStmt(s, name)) return false;
			}
		}
		return true;
	}

	function consumerUsesOptStrSafelyInStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SExt(RSLetElse(pat, init, elseBody)):
				var bind = matchSomeBind(pat);
				if (bind != null && isCloneDerefOf(init, name)) {
					return consumerUsesOptStrSafelyInStmts(elseBody, name);
				}
				usesSafeInExpr(init, name, SVKOption, false) && consumerUsesOptStrSafelyInStmts(elseBody, name);
			case SLocal(_, _, _, init, _):
				init == null || usesSafeInExpr(init, name, SVKOption, false);
			case SReturn(e, _):
				e == null || usesSafeInExpr(e, name, SVKOption, false);
			case SExpr(e, _) | SExt(RSExprTail(e)):
				usesSafeInExpr(e, name, SVKOption, false);
			case SIf(c, t, el, _):
				usesSafeInExpr(c, name, SVKOption, false) && consumerUsesOptStrSafelyInStmts(t, name) && (el == null || consumerUsesOptStrSafelyInStmts(el, name));
			case SBlock(b, _):
				consumerUsesOptStrSafelyInStmts(b, name);
			case _:
				usesSafeInStmt(s, name, SVKOption);
		};
	}

	function rewriteConsumerOptStrStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var strRefTy:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyNamed("", "str", [])));
		var optStrTy:TType<RustTyExt> = TTyNullable(strRefTy);
		return [for (s in stmts) switch (s) {
			case SExt(RSLetElse(pat, init, elseBody)) if (matchSomeBind(pat) != null && isCloneDerefOf(init, name)):
				var bind = matchSomeBind(pat);
				SExt(RSLetElse(pat, CoreAst.mkExpr(EIdent(name), optStrTy, init.span), rewriteConsumerOptStrStmts(elseBody, name)));
			case SExt(RSLetElse(pat, init, elseBody)):
				SExt(RSLetElse(pat, rewriteOptMatchOnPromotedExpr(init, name, false), rewriteConsumerOptStrStmts(elseBody, name)));
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : rewriteOptMatchOnPromotedExpr(init, name, false), sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(rewriteOptMatchOnPromotedExpr(lhs, name, false), op, rewriteOptMatchOnPromotedExpr(rhs, name, false), sp);
			case SIf(c, t, el, sp):
				SIf(rewriteOptMatchOnPromotedExpr(c, name, false), rewriteConsumerOptStrStmts(t, name), el == null ? null : rewriteConsumerOptStrStmts(el, name), sp);
			case SWhile(c, b, sp):
				SWhile(rewriteOptMatchOnPromotedExpr(c, name, false), rewriteConsumerOptStrStmts(b, name), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(rewriteConsumerOptStrStmts(b, name), rewriteOptMatchOnPromotedExpr(c, name, false), sp);
			case SForIter(k, it, b, sp):
				SForIter(k, rewriteOptMatchOnPromotedExpr(it, name, false), k == name ? b : rewriteConsumerOptStrStmts(b, name), sp);
			case SForRange(v, st, en, inc, b, sp):
				SForRange(v, rewriteOptMatchOnPromotedExpr(st, name, false), rewriteOptMatchOnPromotedExpr(en, name, false), inc, v == name ? b : rewriteConsumerOptStrStmts(b, name), sp);
			case SSwitch(subj, arms, def, sp):
				var nArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [for (a in arms) {
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustPatternUtil.collectPatternBindings(a.pattern, binds);
					var sh = binds.indexOf(name) >= 0;
					{
						pattern: a.pattern,
						guard: sh || a.guard == null ? a.guard : rewriteOptMatchOnPromotedExpr(a.guard, name, false),
						body: sh ? a.body : rewriteConsumerOptStrStmts(a.body, name)
					};
				}];
				SSwitch(rewriteOptMatchOnPromotedExpr(subj, name, false), nArms, def == null ? null : rewriteConsumerOptStrStmts(def, name), sp);
			case STryCatch(tb, cn, ct, cb, fb, sp):
				STryCatch(rewriteConsumerOptStrStmts(tb, name), cn, ct, cn == name ? cb : rewriteConsumerOptStrStmts(cb, name), fb == null ? null : rewriteConsumerOptStrStmts(fb, name), sp);
			case SReturn(e, sp) if (e != null):
				SReturn(rewriteOptMatchOnPromotedExpr(e, name, false), sp);
			case SThrow(e, sp):
				SThrow(rewriteOptMatchOnPromotedExpr(e, name, false), sp);
			case SExpr(e, sp):
				SExpr(rewriteOptMatchOnPromotedExpr(e, name, false), sp);
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteOptMatchOnPromotedExpr(e, name, false)));
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(rewriteOptMatchOnPromotedExpr(e, name, false)));
			case SExt(RSMutAssign(lhs, rhs)):
				SExt(RSMutAssign(rewriteOptMatchOnPromotedExpr(lhs, name, false), rewriteOptMatchOnPromotedExpr(rhs, name, false)));
			case SExt(RSLoop(b)):
				SExt(RSLoop(rewriteConsumerOptStrStmts(b, name)));
			case SExt(RSMatchArmBlock(pat, g, b)):
				var binds:Array<String> = [];
				brbr.targets.rust.ast.RustPatternUtil.collectPatternBindings(pat, binds);
				var sh = binds.indexOf(name) >= 0;
				SExt(RSMatchArmBlock(pat, sh || g == null ? g : rewriteOptMatchOnPromotedExpr(g, name, false), sh ? b : rewriteConsumerOptStrStmts(b, name)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic(rewriteConsumerOptStrStmts(tb, name), en, ct, en == name ? cb : rewriteConsumerOptStrStmts(cb, name)));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				SExt(RSTryCatchMultiPanic(rewriteConsumerOptStrStmts(tb, name), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: c.errName == name ? c.body : rewriteConsumerOptStrStmts(c.body, name)}]));
			case SExt(RSRecFn(rn, ps, rt, b)):
				SExt(RSRecFn(rn, ps, rt, rn == name ? b : rewriteConsumerOptStrStmts(b, name)));
			case SBlock(b, sp):
				SBlock(rewriteConsumerOptStrStmts(b, name), sp);
			case _: s;
		}];
	}

	function promoteOptStrSigsDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(s):
				DClass({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor,
					fields: s.fields,
					methods: [for (m in s.methods) promoteOptStrSigFunc(s.name, m)],
					statics: s.statics,
					staticMethods: [for (sm in s.staticMethods) promoteOptStrSigFunc(s.name, sm)],
					span: s.span
				});
			case DFunc(fn):
				DFunc(promoteOptStrSigFunc("", fn));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, promoteOptStrSigsDecl(inner)));
			case DExt(RDImplBlock(tn, tp, methods, consts)):
				DExt(RDImplBlock(tn, tp, [for (m in methods) promoteOptStrSigFunc(tn, m)], consts));
			case DExt(RDImmutableRcStruct(s, der, useArc)):
				DExt(RDImmutableRcStruct({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor,
					fields: s.fields,
					methods: [for (m in s.methods) promoteOptStrSigFunc(s.name, m)],
					statics: s.statics,
					staticMethods: [for (sm in s.staticMethods) promoteOptStrSigFunc(s.name, sm)],
					span: s.span
				}, der, useArc));
			case _: decl;
		};
	}

	static function receiverStructName(ty:Null<TType<RustTyExt>>):String {
		if (ty == null) return "";
		return switch (ty) {
			case TTyExt(RTRef(_, _, inner)): receiverStructName(inner);
			case TTyExt(RTBox(inner) | RTRcRefCell(inner) | RTArcMutex(inner)): receiverStructName(inner);
			case TTyNamed(_, nm, _):
				var idx = nm.lastIndexOf("::");
				var s = idx >= 0 ? nm.substr(idx + 2) : nm;
				var dotIdx = s.lastIndexOf(".");
				dotIdx >= 0 ? s.substr(dotIdx + 1) : s;
			case _: "";
		};
	}

	function isBorrowedOptStrTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(inner): isBorrowedStrTy(inner);
			case TTyNamed(_, "Option", [inner]): isBorrowedStrTy(inner);
			case _: false;
		};
	}

	function optStrFuncKey(owner:String, modName:String, fnName:String):String {
		if (owner != "") return owner + "::" + fnName;
		if (modName != "") return modName + "::" + fnName;
		return fnName;
	}

	function collectOptStrPreScanDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>, freeFuncCounts:Map<String, Int>):Void {
		switch (decl) {
			case DClass(s):
				if (s.ctor != null && s.ctor.body != null) collectUnresolvedMethodsStmts(s.ctor.body);
				for (m in s.methods) if (m.body != null) collectUnresolvedMethodsStmts(m.body);
				for (sm in s.staticMethods) if (sm.body != null) collectUnresolvedMethodsStmts(sm.body);
			case DFunc(fn):
				var prev = freeFuncCounts.get(fn.name);
				freeFuncCounts.set(fn.name, (prev == null ? 0 : prev) + 1);
				if (fn.body != null) collectUnresolvedMethodsStmts(fn.body);
			case DExt(RDAttr(_, inner)):
				collectOptStrPreScanDecl(inner, freeFuncCounts);
			case DExt(RDImplBlock(_, _, methods, _)):
				for (m in methods) if (m.body != null) collectUnresolvedMethodsStmts(m.body);
			case DExt(RDTraitImpl(_, _, _, methods)):
				for (m in methods) if (m.body != null) collectUnresolvedMethodsStmts(m.body);
			case DExt(RDImmutableRcStruct(s, _, _)):
				if (s.ctor != null && s.ctor.body != null) collectUnresolvedMethodsStmts(s.ctor.body);
				for (m in s.methods) if (m.body != null) collectUnresolvedMethodsStmts(m.body);
				for (sm in s.staticMethods) if (sm.body != null) collectUnresolvedMethodsStmts(sm.body);
			case _:
		}
	}

	function collectUnresolvedMethodsStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _) if (init != null): collectUnresolvedMethodsExpr(init);
				case SAssign(t, _, v, _): collectUnresolvedMethodsExpr(t); collectUnresolvedMethodsExpr(v);
				case SExt(RSMutAssign(t, v)): collectUnresolvedMethodsExpr(t); collectUnresolvedMethodsExpr(v);
				case SExpr(e, _) | SExt(RSExprTail(e)): collectUnresolvedMethodsExpr(e);
				case SReturn(e, _) if (e != null): collectUnresolvedMethodsExpr(e);
				case SIf(c, t, el, _):
					collectUnresolvedMethodsExpr(c);
					collectUnresolvedMethodsStmts(t);
					if (el != null) collectUnresolvedMethodsStmts(el);
				case SWhile(c, b, _): collectUnresolvedMethodsExpr(c); collectUnresolvedMethodsStmts(b);
				case SDoWhile(b, c, _): collectUnresolvedMethodsStmts(b); collectUnresolvedMethodsExpr(c);
				case SForRange(_, a, b, _, body, _):
					collectUnresolvedMethodsExpr(a); collectUnresolvedMethodsExpr(b); collectUnresolvedMethodsStmts(body);
				case SForIter(_, it, body, _):
					collectUnresolvedMethodsExpr(it); collectUnresolvedMethodsStmts(body);
				case SBlock(b, _) | SExt(RSLoop(b)): collectUnresolvedMethodsStmts(b);
				case SExt(RSLetElse(_, init, eb)): collectUnresolvedMethodsExpr(init); collectUnresolvedMethodsStmts(eb);
				case SSwitch(subj, arms, def, _):
					collectUnresolvedMethodsExpr(subj);
					for (a in arms) {
						if (a.guard != null) collectUnresolvedMethodsExpr(a.guard);
						collectUnresolvedMethodsStmts(a.body);
					}
					if (def != null) collectUnresolvedMethodsStmts(def);
				case _:
			}
		}
	}

	function collectUnresolvedMethodsExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
		if (e == null) return;
		switch (e.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, m):
						if (receiverStructName(recv.ty) == "") unresolvedMethodNames.set(m, true);
						collectUnresolvedMethodsExpr(recv);
					case TCTClosure(cal):
						collectUnresolvedMethodsExpr(cal);
					case _:
				}
				for (a in args) collectUnresolvedMethodsExpr(a);
			case EExt(REPathCall(_, args)) | EExt(REVecMacro(args)) | EExt(RESliceLit(args)) | EExt(REFormatMacro(_, args)):
				for (a in args) collectUnresolvedMethodsExpr(a);
			case EBinary(_, l, r): collectUnresolvedMethodsExpr(l); collectUnresolvedMethodsExpr(r);
			case EUnary(_, x) | ECast(x, _, _) | EExt(RERef(_, x)) | EExt(REDeref(x)) | EExt(REClone(x)): collectUnresolvedMethodsExpr(x);
			case EField(recv, _): collectUnresolvedMethodsExpr(recv);
			case EIndex(recv, idx): collectUnresolvedMethodsExpr(recv); collectUnresolvedMethodsExpr(idx);
			case ECond(c, t, el) | EExt(REIfExpr(c, t, el)):
				collectUnresolvedMethodsExpr(c); collectUnresolvedMethodsExpr(t); collectUnresolvedMethodsExpr(el);
			case EBlockExpr(ss, tail):
				collectUnresolvedMethodsStmts(ss);
				if (tail != null) collectUnresolvedMethodsExpr(tail);
			case EExt(REMatchArm(subj, arms)):
				collectUnresolvedMethodsExpr(subj);
				for (a in arms) {
					if (a.guard != null) collectUnresolvedMethodsExpr(a.guard);
					collectUnresolvedMethodsExpr(a.value);
				}
			case EExt(REStructLit(_, fs, sp)):
				for (f in fs) collectUnresolvedMethodsExpr(f.value);
				if (sp != null) collectUnresolvedMethodsExpr(sp);
			case EArrayLit(es) | ETupleLit(es): for (x in es) collectUnresolvedMethodsExpr(x);
			case ERecordLit(_, fs): for (f in fs) collectUnresolvedMethodsExpr(f.value);
			case ELambda(_, _, TLBBlock(b)): collectUnresolvedMethodsStmts(b);
			case ELambda(_, _, TLBExpr(be)): collectUnresolvedMethodsExpr(be);
			case EExt(REBlockUnit(ss)): collectUnresolvedMethodsStmts(ss);
			case _:
		}
	}

	function promoteOptStrSigFunc(owner:String, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		var methodHasUnresolvedCall = owner != "" && unresolvedMethodNames.exists(fn.name);
		var strRefTy:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyNamed("", "str", [])));
		var optStrTy:TType<RustTyExt> = TTyNullable(strRefTy);
		var retType = fn.retType;
		var body = fn.body;
		var params = fn.params;
		var changed = false;

		// A: Promote Option<String> return built purely from str_char_at/view of the single &str param.
		if (!methodHasUnresolvedCall && isOptionStringTy(retType)) {
			var refCount = 0;
			var strParamName:Null<String> = null;
			for (p in params) {
				if (isRefTy(p.ty) || p.name == "self") {
					refCount += 1;
					if (p.name != "self" && isBorrowedStrTy(p.ty)) strParamName = p.name;
				}
			}
			if (refCount == 1 && strParamName != null && bodyReturnsOnlyOptStrView(body, strParamName)) {
				retType = optStrTy;
				body = rewriteOptStrReturnStmts(body);
				changed = true;
				lastOptStrReturnCount += 1;
				var rkey = optStrFuncKey(owner, curModuleName, fn.name);
				optStrReturnFuncs.set(rkey, true);
			}
		}

		// B: Promote read-only &Option<String> params -> Option<&str>.
		var newParams:Array<TParam<RustTyExt>> = [];
		var offset = 0;
		for (i in 0...params.length) {
			var p = params[i];
			if (i == 0 && p.name == "self") {
				offset = 1;
				newParams.push(p);
				continue;
			}
			var argIdx = i - offset;
			if (!methodHasUnresolvedCall && !p.isMutable && !p.isInout && isRefOptionStringTy(p.ty) && consumerUsesOptStrSafelyInStmts(body, p.name)) {
				newParams.push({
					name: p.name,
					label: p.label,
					ty: optStrTy,
					isMutable: p.isMutable,
					isOptional: p.isOptional,
					isInout: p.isInout,
					span: p.span,
					defaultExpr: p.defaultExpr
				});
				body = rewriteConsumerOptStrStmts(body, p.name);
				changed = true;
				lastOptStrConsumerCount += 1;
				var key = optStrFuncKey(owner, curModuleName, fn.name);
				var cmap = optStrConsumerParams.get(key);
				if (cmap == null) {
					cmap = new Map<Int, Bool>();
					optStrConsumerParams.set(key, cmap);
				}
				cmap.set(argIdx, true);
			} else {
				newParams.push(p);
			}
		}
		if (!changed) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: newParams,
			retType: retType,
			body: body,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function isOptStrReturnCall(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case ECall(TCTStaticMethod(owner, fn), _):
				owner != "" && optStrReturnFuncs.exists(owner + "::" + fn);
			case ECall(TCTMethod(recv, m), _):
				var owner = receiverStructName(recv.ty);
				owner != "" && optStrReturnFuncs.exists(owner + "::" + m);
			case ECall(TCTFreeFunc(fn, m), _):
				if (m != null && m != "") {
					optStrReturnFuncs.exists(m + "::" + fn);
				} else if (!ambiguousFreeFuncs.exists(fn)) {
					if (curModuleName != "" && optStrReturnFuncs.exists(curModuleName + "::" + fn)) true
					else optStrReturnFuncs.exists(fn);
				} else {
					false;
				}
			case EExt(REPathCall(segs, _)):
				if (segs.length >= 2) {
					var fn = segs[segs.length - 1];
					var owner = segs[segs.length - 2];
					optStrReturnFuncs.exists(owner + "::" + fn);
				} else if (segs.length == 1 && !ambiguousFreeFuncs.exists(segs[0])) {
					var fn = segs[0];
					if (curModuleName != "" && optStrReturnFuncs.exists(curModuleName + "::" + fn)) true
					else optStrReturnFuncs.exists(fn);
				} else {
					false;
				}
			case _: false;
		};
	}

	function isConsumerOptStrArg(owner:String, modName:String, fnName:String, argIdx:Int, isMethodOrQualified:Bool):Bool {
		if (owner != "") {
			var cmap = optStrConsumerParams.get(owner + "::" + fnName);
			return cmap != null && cmap.get(argIdx) == true;
		}
		if (isMethodOrQualified) return false;
		if (modName != "") {
			var mmap = optStrConsumerParams.get(modName + "::" + fnName);
			if (mmap != null && mmap.get(argIdx) == true) return true;
		}
		if (ambiguousFreeFuncs.exists(fnName)) return false;
		if (curModuleName != "") {
			var curMap = optStrConsumerParams.get(curModuleName + "::" + fnName);
			if (curMap != null && curMap.get(argIdx) == true) return true;
		}
		var gmap = optStrConsumerParams.get(fnName);
		return gmap != null && gmap.get(argIdx) == true;
	}

	function wrapOptStrToOwned(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var optStringTy:TType<RustTyExt> = TTyNullable(TTyNamed("", "String", []));
		var lam:TExpr<RustStmtExt, RustExprExt, RustTyExt> = CoreAst.mkExpr(
			ELambda(
				[{name: "s", label: null, ty: TTyExt(RTRef(false, null, TTyNamed("", "str", []))), isMutable: false, isOptional: false, isInout: false, span: e.span, defaultExpr: null}],
				TTyNamed("", "String", []),
				TLBExpr(CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent("s"), TTyExt(RTRef(false, null, TTyNamed("", "str", []))), e.span), "to_string"), []), TTyNamed("", "String", []), e.span))
			),
			TTyNamed("", "String", []),
			e.span
		);
		return CoreAst.mkExpr(ECall(TCTMethod(e, "map"), [lam]), optStringTy, e.span);
	}

	function rewriteOptStrCallsDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(s):
				DClass({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor != null ? rewriteOptStrCallsFunc(s.ctor) : null,
					fields: s.fields,
					methods: [for (m in s.methods) rewriteOptStrCallsFunc(m)],
					statics: s.statics,
					staticMethods: [for (sm in s.staticMethods) rewriteOptStrCallsFunc(sm)],
					span: s.span
				});
			case DFunc(fn):
				DFunc(rewriteOptStrCallsFunc(fn));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteOptStrCallsDecl(inner)));
			case DExt(RDImplBlock(tn, tp, methods, consts)):
				DExt(RDImplBlock(tn, tp, [for (m in methods) rewriteOptStrCallsFunc(m)], consts));
			case DExt(RDTraitImpl(tr, tn, tp, methods)):
				DExt(RDTraitImpl(tr, tn, tp, [for (m in methods) rewriteOptStrCallsFunc(m)]));
			case DExt(RDImmutableRcStruct(s, der, useArc)):
				DExt(RDImmutableRcStruct({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor != null ? rewriteOptStrCallsFunc(s.ctor) : null,
					fields: s.fields,
					methods: [for (m in s.methods) rewriteOptStrCallsFunc(m)],
					statics: s.statics,
					staticMethods: [for (sm in s.staticMethods) rewriteOptStrCallsFunc(sm)],
					span: s.span
				}, der, useArc));
			case _: decl;
		};
	}

	function rewriteOptStrCallsFunc(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: rewriteOptStrCallsStmts(fn.body, isBorrowedOptStrTy(fn.retType)),
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function rewriteOptStrRhsIfNeeded(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, expectOwned:Bool):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return rewriteOptStrExprWithMode(e, !expectOwned);
	}

	function rewriteOptStrCallsStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, retAllowView:Bool):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) switch (s) {
			case SLocal(n, ty, m, init, sp) if (init != null):
				SLocal(n, ty, m, rewriteOptStrExprWithMode(init, isBorrowedOptStrTy(ty)), sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteOptStrViewSafeExpr(t), op, rewriteOptStrExprWithMode(v, isBorrowedOptStrTy(t.ty)), sp);
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(rewriteOptStrViewSafeExpr(t), rewriteOptStrExprWithMode(v, isBorrowedOptStrTy(t.ty))));
			case SExpr(e, sp):
				SExpr(rewriteOptStrViewSafeExpr(e), sp);
			case SReturn(e, sp) if (e != null):
				SReturn(rewriteOptStrExprWithMode(e, retAllowView), sp);
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteOptStrExprWithMode(e, retAllowView)));
			case SIf(c, t, el, sp):
				SIf(rewriteOptStrCallsExpr(c), rewriteOptStrCallsStmts(t, retAllowView), el == null ? null : rewriteOptStrCallsStmts(el, retAllowView), sp);
			case SWhile(c, b, sp):
				SWhile(rewriteOptStrCallsExpr(c), rewriteOptStrCallsStmts(b, retAllowView), sp);
			case SForRange(v, a, b, inc, body, sp):
				SForRange(v, rewriteOptStrCallsExpr(a), rewriteOptStrCallsExpr(b), inc, rewriteOptStrCallsStmts(body, retAllowView), sp);
			case SForIter(v, it, body, sp):
				SForIter(v, rewriteOptStrCallsExpr(it), rewriteOptStrCallsStmts(body, retAllowView), sp);
			case SBlock(b, sp): SBlock(rewriteOptStrCallsStmts(b, retAllowView), sp);
			case SExt(RSLoop(b)): SExt(RSLoop(rewriteOptStrCallsStmts(b, retAllowView)));
			case SExt(RSLetElse(pat, init, elseBody)):
				SExt(RSLetElse(pat, rewriteOptStrCallsExpr(init), rewriteOptStrCallsStmts(elseBody, retAllowView)));
			case SSwitch(subj, arms, defArm, sp):
				SSwitch(rewriteOptStrCallsExpr(subj), [for (a in arms) {
					pattern: a.pattern,
					guard: a.guard == null ? null : rewriteOptStrCallsExpr(a.guard),
					body: rewriteOptStrCallsStmts(a.body, retAllowView)
				}], defArm == null ? null : rewriteOptStrCallsStmts(defArm, retAllowView), sp);
			case _: s;
		}];
	}

	function rewriteOptStrCallArgs(owner:String, modName:String, fnName:String, args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, isMethodOrQualified:Bool):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var strRefTy:TType<RustTyExt> = TTyExt(RTRef(false, null, TTyNamed("", "str", [])));
		var optStrTy:TType<RustTyExt> = TTyNullable(strRefTy);
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (i in 0...args.length) {
			var a = args[i];
			if (isConsumerOptStrArg(owner, modName, fnName, i, isMethodOrQualified)) {
				switch (a.kind) {
					case EExt(RERef(false, inner)):
						var ni = rewriteOptStrViewSafeExpr(inner);
						if (isOptStrReturnCall(ni)) {
							out.push(ni);
						} else {
							out.push(CoreAst.mkExpr(ECall(TCTMethod(ni, "as_deref"), []), optStrTy, a.span));
						}
					case _:
						out.push(rewriteOptStrViewSafeExpr(a));
				}
			} else {
				out.push(rewriteOptStrCallsExpr(a));
			}
		}
		return out;
	}

	function isBorrowedOptStrRecvMethod(m:String):Bool {
		return switch (m) {
			case "is_some" | "is_none" | "as_deref" | "as_ref": true;
			case _: false;
		};
	}

	function rewriteOptStrViewSafeExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return rewriteOptStrExprWithMode(e, true);
	}

	function rewriteOptStrCallsExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return rewriteOptStrExprWithMode(e, false);
	}

	function rewriteOptStrExprWithMode(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, allowView:Bool):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk = switch (e.kind) {
			case ECall(TCTStaticMethod(owner, fn), args):
				ECall(TCTStaticMethod(owner, fn), rewriteOptStrCallArgs(owner, "", fn, args, true));
			case ECall(TCTFreeFunc(fn, m), args):
				ECall(TCTFreeFunc(fn, m), rewriteOptStrCallArgs("", m != null ? m : "", fn, args, false));
			case ECall(TCTMethod(recv, m), args):
				var owner = receiverStructName(recv.ty);
				var nrecv = isBorrowedOptStrRecvMethod(m) ? rewriteOptStrViewSafeExpr(recv) : rewriteOptStrCallsExpr(recv);
				var nargs = owner != ""
					? rewriteOptStrCallArgs(owner, "", m, args, true)
					: [for (a in args) rewriteOptStrCallsExpr(a)];
				ECall(TCTMethod(nrecv, m), nargs);
			case EExt(REPathCall(segs, args)):
				if (segs.length >= 2) {
					var fn = segs[segs.length - 1];
					var owner = segs[segs.length - 2];
					EExt(REPathCall(segs, rewriteOptStrCallArgs(owner, "", fn, args, true)));
				} else if (segs.length == 1) {
					EExt(REPathCall(segs, rewriteOptStrCallArgs("", "", segs[0], args, false)));
				} else {
					EExt(REPathCall(segs, [for (a in args) rewriteOptStrCallsExpr(a)]));
				}
			case EBinary(op, l, r):
				EBinary(op, rewriteOptStrCallsExpr(l), rewriteOptStrCallsExpr(r));
			case EUnary(op, inner):
				EUnary(op, rewriteOptStrCallsExpr(inner));
			case EExt(RERef(m, inner)):
				EExt(RERef(m, rewriteOptStrCallsExpr(inner)));
			case EExt(REDeref(inner)):
				EExt(REDeref(rewriteOptStrCallsExpr(inner)));
			case EExt(REClone(inner)):
				EExt(REClone(rewriteOptStrCallsExpr(inner)));
			case ECond(c, t, el):
				ECond(rewriteOptStrCallsExpr(c), rewriteOptStrExprWithMode(t, allowView), rewriteOptStrExprWithMode(el, allowView));
			case EExt(REIfExpr(c, t, el)):
				EExt(REIfExpr(rewriteOptStrCallsExpr(c), rewriteOptStrExprWithMode(t, allowView), rewriteOptStrExprWithMode(el, allowView)));
			case EBlockExpr(ss, tail):
				EBlockExpr(rewriteOptStrCallsStmts(ss, allowView), tail == null ? null : rewriteOptStrExprWithMode(tail, allowView));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(rewriteOptStrCallsExpr(subj), [for (a in arms) {
					pat: a.pat,
					guard: a.guard == null ? null : rewriteOptStrCallsExpr(a.guard),
					value: rewriteOptStrExprWithMode(a.value, allowView)
				}]));
			case EExt(REStructLit(tn, fs, sp)):
				EExt(REStructLit(tn, [for (f in fs) {name: f.name, value: rewriteOptStrCallsExpr(f.value)}], sp == null ? null : rewriteOptStrCallsExpr(sp)));
			case ERecordLit(tn, fs):
				ERecordLit(tn, [for (f in fs) {name: f.name, value: rewriteOptStrCallsExpr(f.value)}]);
			case EArrayLit(es):
				EArrayLit([for (x in es) rewriteOptStrCallsExpr(x)]);
			case ETupleLit(es):
				ETupleLit([for (x in es) rewriteOptStrCallsExpr(x)]);
			case EExt(REVecMacro(es)):
				EExt(REVecMacro([for (x in es) rewriteOptStrCallsExpr(x)]));
			case EExt(RESliceLit(es)):
				EExt(RESliceLit([for (x in es) rewriteOptStrCallsExpr(x)]));
			case EExt(REFormatMacro(fmt, es)):
				EExt(REFormatMacro(fmt, [for (x in es) rewriteOptStrCallsExpr(x)]));
			case _: e.kind;
		};
		var ne:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {kind: nk, ty: e.ty, span: e.span};
		if (!allowView && isOptStrReturnCall(ne)) {
			return wrapOptStrToOwned(ne);
		}
		return ne;
	}
}

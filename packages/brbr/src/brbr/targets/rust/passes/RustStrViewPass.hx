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

	var borrowParamStatus:Map<String, Map<Int, Bool>> = new Map();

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
		for (file in prog.files) {
			for (decl in file.decls) {
				collectBorrowParamsDecl(decl);
			}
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
		if (lastPromotedCount == 0) {
			return prog;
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
			case EExt(RERef(true, inner)):
				var r = rootIdentOf(inner);
				(r != null && roots.exists(r)) || exprMutatesRoot(inner, roots);
			case EExt(REBorrowCall(recv, true)):
				var r = rootIdentOf(recv);
				(r != null && roots.exists(r)) || exprMutatesRoot(recv, roots);
			case ECall(TCTMethod(recv, m), args):
				if (m == "push" || m == "push_str" || m == "pop" || m == "insert" || m == "remove" || m == "clear" || m == "truncate" || m == "retain" || m == "sort" || m == "borrow_mut") {
					var r = rootIdentOf(recv);
					if (r != null && roots.exists(r)) return true;
				}
				for (a in args) {
					if (exprMutatesRoot(a, roots)) return true;
				}
				exprMutatesRoot(recv, roots);
			case ECall(_, args):
				for (a in args) {
					if (exprMutatesRoot(a, roots)) return true;
				}
				false;
			case EExt(REPathCall(_, args)):
				for (a in args) {
					if (exprMutatesRoot(a, roots)) return true;
				}
				false;
			case EBinary(_, l, r):
				exprMutatesRoot(l, roots) || exprMutatesRoot(r, roots);
			case ECond(c, t, el):
				exprMutatesRoot(c, roots) || exprMutatesRoot(t, roots) || exprMutatesRoot(el, roots);
			case EExt(REIfExpr(c, t, el)):
				exprMutatesRoot(c, roots) || exprMutatesRoot(t, roots) || exprMutatesRoot(el, roots);
			case EExt(REMatchArm(subj, arms)):
				if (exprMutatesRoot(subj, roots)) return true;
				for (a in arms) {
					if ((a.guard != null && exprMutatesRoot(a.guard, roots)) || exprMutatesRoot(a.value, roots)) return true;
				}
				false;
			case EBlockExpr(ss, tail):
				stmtsMutateRoot(ss, roots) || (tail != null && exprMutatesRoot(tail, roots));
			case _:
				false;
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
					var argOk = kind == SVKPlain && isParamBorrowedStr(fn, i) && isRefOrIdent(args[i], name);
					if (!argOk && !usesSafeInExpr(args[i], name, kind, false)) return false;
				}
				true;
			case ECall(TCTFreeFunc(fn, _), args):
				for (i in 0...args.length) {
					var argOk = kind == SVKPlain && isParamBorrowedStr(fn, i) && isRefOrIdent(args[i], name);
					if (!argOk && !usesSafeInExpr(args[i], name, kind, false)) return false;
				}
				true;
			case EExt(REPathCall(segs, args)):
				var fn = segs.length > 0 ? segs[segs.length - 1] : "";
				var isRtRead = segs.length == 3 && segs[0] == "crate" && segs[1] == "boring_rt" && readOnlyRtHelpers.exists(fn);
				for (i in 0...args.length) {
					var argOk = kind == SVKPlain && ((isRtRead && i == 0) || isParamBorrowedStr(fn, i)) && isRefOrIdent(args[i], name);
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
				if (kind == SVKOption && isRefOrIdent(subj, name)) {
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
				var ns = isRefOrIdent(subj, name) ? CoreAst.mkExpr(EIdent(name), subj.ty, subj.span) : rewriteOptMatchOnPromotedExpr(subj, name, isPlain);
				EExt(REMatchArm(ns, [for (a in arms) {
					pat: a.pat,
					guard: a.guard == null ? null : rewriteOptMatchOnPromotedExpr(a.guard, name, isPlain),
					value: rewriteOptMatchOnPromotedExpr(a.value, name, isPlain)
				}]));
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, m): TCTMethod(rewriteOptMatchOnPromotedExpr(r, name, isPlain), m);
					case _: t;
				};
				ECall(nt, [for (a in args) rewriteOptMatchOnPromotedExpr(a, name, isPlain)]);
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
}

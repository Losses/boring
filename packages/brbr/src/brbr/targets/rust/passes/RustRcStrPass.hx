package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef RcStrFieldInfo = {
	structName:String,
	fieldName:String,
	ctorParamIdx:Int,
	paramIsOption:Bool,
	useArc:Bool
}

/**
 * Promotes immutable `String` fields inside `RDImmutableRcStruct` structs
 * to `std::rc::Rc<str>` (or `std::sync::Arc<str>` when `useArc` is true).
 *
 * All checks are completely generic:
 * - Only operates on structs already wrapped as `RDImmutableRcStruct`
 *   (guaranteed immutable, no field mutations, no `&mut self` methods).
 * - Only promotes plain `String` fields whose constructor parameter maps
 *   directly as `String` or `Option<String>`.
 * - Forwarding a promoted field (or its `.clone()`) into another promoted
 *   constructor parameter with matching `useArc` emits a zero-allocation
 *   reference-count bump and avoids cloning a heap `String`.
 * - Non-promoted owned `String` sinks coerce via `.to_string()`, read-only
 *   `&str` operations rely on `Deref<Target = str>`, and comparisons borrow
 *   via `as_str()` so `==` works with both `&str` and `String`.
 */
class RustRcStrPass {
	public var lastPromotedFieldCount:Int = 0;

	var activeFields:Map<String, RcStrFieldInfo> = new Map();
	var activeStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>> = new Map();
	var structUseArc:Map<String, Bool> = new Map();
	var ctorParamByStruct:Map<String, Map<Int, RcStrFieldInfo>> = new Map();
	var refStringParamsByMethod:Map<String, Map<Int, Bool>> = new Map();
	var refStringParamsByFreeFunc:Map<String, Map<Int, Bool>> = new Map();
	var curStruct:String = "";
	var curCtorParams:Map<String, RcStrFieldInfo> = new Map();

	static final readOnlyStrMethods:Map<String, Bool> = [
		"len" => true,
		"is_empty" => true,
		"as_str" => true,
		"as_bytes" => true,
		"chars" => true,
		"bytes" => true,
		"char_indices" => true,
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

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustRcStrPass();
		return pass.runImpl(prog);
	}

	function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		activeFields = new Map();
		activeStructs = new Map();
		structUseArc = new Map();
		ctorParamByStruct = new Map();

		// 1. Collect all RDImmutableRcStruct declarations and eligible String fields
		for (file in prog.files) {
			for (decl in file.decls) {
				collectRcStruct(decl);
			}
		}

		// 2. Conservative disqualification: skip any field that is referenced in a
		//    generic/non-local pattern or struct literal outside its own ctor, or
		//    whose ctor mapping is ambiguous.
		var disqualified = new Map<String, Bool>();
		for (file in prog.files) {
			for (decl in file.decls) {
				scanDeclDisqual(decl, disqualified);
			}
		}
		for (k in disqualified.keys()) {
			var info = activeFields.get(k);
			if (info != null) {
				activeFields.remove(k);
				var pm = ctorParamByStruct.get(info.structName);
				if (pm != null) pm.remove(info.ctorParamIdx);
			}
		}

		var count = 0;
		for (_ in activeFields.keys()) count++;
		lastPromotedFieldCount = count;
		if (count == 0) return prog;

		// 3. Rewrite struct declarations, ctor params, and all call/read sites
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in prog.files) {
			outFiles.push(rewriteFile(file));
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

	static function fieldKey(structName:String, fieldName:String):String {
		return structName + "." + fieldName;
	}

	static function shortTypeName(name:String):String {
		if (name == null) return "";
		var dot = name.lastIndexOf(".");
		var colon = name.lastIndexOf("::");
		var idx = dot > colon ? dot : colon;
		return idx >= 0 ? name.substr(idx + (idx == colon ? 2 : 1)) : name;
	}

	static function isPlainStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case TTyNamed(_, "String", args) if (args.length == 0): true;
			case _: false;
		};
	}

	static function isOptStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(inner): isPlainStringTy(inner);
			case TTyNamed(_, "Option", [inner]): isPlainStringTy(inner);
			case _: false;
		};
	}

	static function rcStrTy(useArc:Bool):TType<RustTyExt> {
		var rcName = useArc ? "std::sync::Arc" : "std::rc::Rc";
		return TTyNamed(rcName, rcName, [TTyNamed("str", "str", [])]);
	}

	static function intoRcStrTy(useArc:Bool):TType<RustTyExt> {
		return TTyNamed("impl Into", "impl Into", [rcStrTy(useArc)]);
	}

	static function optRcStrTy(useArc:Bool):TType<RustTyExt> {
		return TTyNamed("Option", "Option", [rcStrTy(useArc)]);
	}

	static function rcFromExpr(inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>, useArc:Bool):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rcName = useArc ? "std::sync::Arc::<str>::from" : "std::rc::Rc::<str>::from";
		return {
			kind: EExt(REPathCall([rcName], [inner])),
			ty: rcStrTy(useArc),
			span: inner.span
		};
	}

	static function isStructNameInType(ty:Null<TType<RustTyExt>>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNamed(_, local, _): shortTypeName(local);
			case TTyExt(RTRef(_, _, inner)): isStructNameInType(inner);
			case TTyExt(RTBox(inner) | RTRcRefCell(inner) | RTArcMutex(inner)): isStructNameInType(inner);
			case _: null;
		};
	}

	function collectRcStruct(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DExt(RDImmutableRcStruct(sdecl, _, useArc)):
				if (sdecl.ctor == null) return;
				var ctor = sdecl.ctor;
				if (ctor.body == null) return;
				var paramIdxByName = new Map<String, Int>();
				var paramByName = new Map<String, TParam<RustTyExt>>();
				for (i in 0...ctor.params.length) {
					var p = ctor.params[i];
					paramIdxByName.set(p.name, i);
					paramByName.set(p.name, p);
				}
				// Find direct `SData { ... }` literal returned by ctor
				var ctorFieldInits = findCtorStructLitFields(ctor.body, sdecl.name);
				if (ctorFieldInits == null) return;

				var promotedForStruct = new Map<Int, RcStrFieldInfo>();
				var usedParamIndices = new Map<Int, Bool>();
				var hasAny = false;

				for (f in sdecl.fields) {
					if (!isPlainStringTy(f.ty)) continue;
					var initExpr = ctorFieldInits.get(f.name);
					if (initExpr == null) continue;
					// Match direct param or `match opt_p { Some(x) => x, _ => ... }`
					var matchedParam = matchCtorFieldParam(initExpr, paramByName);
					if (matchedParam == null) continue;
					var pIdx = paramIdxByName.get(matchedParam.name);
					if (pIdx == null) continue;
					if (usedParamIndices.exists(pIdx)) {
						// Allow one parameter to feed multiple String fields (for example text + display_text default).
					}
					var pIsOpt = isOptStringTy(matchedParam.ty);
					if (!isPlainStringTy(matchedParam.ty) && !pIsOpt) continue;
					var info:RcStrFieldInfo = {
						structName: sdecl.name,
						fieldName: f.name,
						ctorParamIdx: pIdx,
						paramIsOption: pIsOpt,
						useArc: useArc
					};
					activeFields.set(fieldKey(sdecl.name, f.name), info);
					promotedForStruct.set(pIdx, info);
					usedParamIndices.set(pIdx, true);
					hasAny = true;
				}
				if (hasAny) {
					activeStructs.set(sdecl.name, sdecl);
					structUseArc.set(sdecl.name, useArc);
					ctorParamByStruct.set(sdecl.name, promotedForStruct);
				}
			case DExt(RDAttr(_, inner)):
				collectRcStruct(inner);
			case _:
		}
	}

	function findCtorStructLitFields(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		structName:String
	):Null<Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>> {
		var dataName = structName + "Data";
		var found:Null<Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>> = null;
		function visitExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (found != null) return;
			switch (e.kind) {
				case EExt(REStructLit(tn, fields, null)) if (shortTypeName(tn) == dataName):
					var m = new Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>();
					for (f in fields) m.set(f.name, f.value);
					found = m;
				case EExt(REPathCall(_, [inner])) | ECall(_, [inner]):
					visitExpr(inner);
				case EExt(REClone(inner) | REBoxNew(inner)):
					visitExpr(inner);
				case _:
			}
		}
		for (s in stmts) {
			switch (s) {
				case SReturn(e, _) if (e != null): visitExpr(e);
				case SExt(RSExprTail(e)) | SExpr(e, _): visitExpr(e);
				case _:
			}
		}
		return found;
	}

	function matchCtorFieldParam(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		paramByName:Map<String, TParam<RustTyExt>>
	):Null<TParam<RustTyExt>> {
		return switch (e.kind) {
			case EIdent(id) if (paramByName.exists(id)):
				paramByName.get(id);
			case EExt(REClone({kind: EIdent(id)})) if (paramByName.exists(id)):
				paramByName.get(id);
			case EExt(REMatchArm(subj, arms)):
				switch (subj.kind) {
					case EIdent(id) if (paramByName.exists(id)):
						var p = paramByName.get(id);
						if (!isOptStringTy(p.ty)) null else if (arms.length == 2) p else null;
					case _: null;
				}
			case _: null;
		};
	}

	function scanDeclDisqual(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		disqualified:Map<String, Bool>
	):Void {
		switch (decl) {
			case DExt(RDImmutableRcStruct(sdecl, _, _)):
				var prev = curStruct;
				curStruct = sdecl.name;
				if (sdecl.ctor != null) scanFuncDisqual(sdecl.ctor, true, disqualified);
				for (m in sdecl.methods) {
					recordFuncRefStringParams(m, true);
					scanFuncDisqual(m, false, disqualified);
				}
				for (m in sdecl.staticMethods) {
					recordFuncRefStringParams(m, true);
					scanFuncDisqual(m, false, disqualified);
				}
				curStruct = prev;
			case DClass(sdecl):
				var prev = curStruct;
				curStruct = sdecl.name;
				if (sdecl.ctor != null) scanFuncDisqual(sdecl.ctor, true, disqualified);
				for (m in sdecl.methods) {
					recordFuncRefStringParams(m, true);
					scanFuncDisqual(m, false, disqualified);
				}
				for (m in sdecl.staticMethods) {
					recordFuncRefStringParams(m, true);
					scanFuncDisqual(m, false, disqualified);
				}
				curStruct = prev;
			case DExt(RDImplBlock(tn, _, methods, _)):
				var prev = curStruct;
				curStruct = shortTypeName(tn);
				for (m in methods) {
					recordFuncRefStringParams(m, true);
					scanFuncDisqual(m, m.name == "new", disqualified);
				}
				curStruct = prev;
			case DExt(RDTraitImpl(_, tn, _, methods)):
				var prev = curStruct;
				curStruct = shortTypeName(tn);
				for (m in methods) {
					recordFuncRefStringParams(m, true);
					scanFuncDisqual(m, false, disqualified);
				}
				curStruct = prev;
			case DFunc(fn):
				recordFuncRefStringParams(fn, false);
				scanFuncDisqual(fn, false, disqualified);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in helpers) {
					recordFuncRefStringParams(h, false);
					scanFuncDisqual(h, false, disqualified);
				}
				for (h in staticHelpers) {
					recordFuncRefStringParams(h, false);
					scanFuncDisqual(h, false, disqualified);
				}
				for (tc in cases) {
					scanStmtsDisqual(tc.body, disqualified);
				}
			case DExt(RDConstDecl(_, _, value, _)):
				scanExprDisqual(value, disqualified);
			case DExt(RDStaticLazyLock(_, _, init, _, _)):
				scanExprDisqual(init, disqualified);
			case DExt(RDAttr(_, inner)):
				scanDeclDisqual(inner, disqualified);
			case _:
		}
	}

	function recordFuncRefStringParams(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>, isMethod:Bool):Void {
		if (fn == null || fn.params == null) return;
		var targetMap = isMethod ? refStringParamsByMethod : refStringParamsByFreeFunc;
		var key = fn.name;
		for (i in 0...fn.params.length) {
			var p = fn.params[i];
			if (isRefPlainStringTy(p.ty)) {
				var pm = targetMap.get(key);
				if (pm == null) {
					pm = new Map();
					targetMap.set(key, pm);
				}
				pm.set(i, true);
			}
		}
	}

	static function isRefPlainStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(false, _, inner)): isPlainStringTy(inner);
			case _: false;
		};
	}

	function scanFuncDisqual(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		isCtor:Bool,
		disqualified:Map<String, Bool>
	):Void {
		if (fn.body == null) return;
		// Check if any field of curStruct is used with a `String` field ctor whose
		// param is Option<String> with a complex fallback we cannot easily rewrite
		if (isCtor && activeStructs.exists(curStruct)) {
			var pm = ctorParamByStruct.get(curStruct);
			if (pm != null) {
				var ctorFieldInits = findCtorStructLitFields(fn.body, curStruct);
				if (ctorFieldInits != null) {
					for (pIdx in pm.keys()) {
						var info = pm.get(pIdx);
						var initExpr = ctorFieldInits.get(info.fieldName);
						if (initExpr == null) {
							disqualified.set(fieldKey(info.structName, info.fieldName), true);
						} else if (info.paramIsOption) {
							switch (initExpr.kind) {
								case EExt(REMatchArm(_, arms)) if (arms.length == 2):
									var fb = arms[1].value;
									var ok = switch (fb.kind) {
										case ELit(TLString(_)): true;
										case ECall(TCTMethod({kind: EIdent(_)}, "to_string"), []): true;
										case ECall(TCTMethod({kind: ELit(TLString(_))}, "to_string"), []): true;
										case EIdent(fid):
											var pMatch = false;
											for (p in fn.params) {
												if (p.name == fid && ctorParamIsRcStr(curStruct, p.name, fn.params)) {
													pMatch = true;
													break;
												}
											}
											pMatch;
										case _: false;
									};
									if (!ok) disqualified.set(fieldKey(info.structName, info.fieldName), true);
								case _:
									disqualified.set(fieldKey(info.structName, info.fieldName), true);
							}
						}
					}
				}
			}
		}
		scanStmtsDisqual(fn.body, disqualified);
	}

	function ctorParamIsRcStr(structName:String, paramName:String, params:Array<TParam<RustTyExt>>):Bool {
		var pm = ctorParamByStruct.get(structName);
		if (pm == null) return false;
		for (i in 0...params.length) {
			if (params[i].name == paramName && pm.exists(i)) {
				var info = pm.get(i);
				return info != null && !info.paramIsOption;
			}
		}
		return false;
	}

	function scanStmtsDisqual(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		disqualified:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SExpr(e, _) | SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
					scanExprDisqual(e, disqualified);
				case SReturn(e, _) if (e != null):
					scanExprDisqual(e, disqualified);
				case SLocal(_, _, _, init, _) if (init != null):
					scanExprDisqual(init, disqualified);
				case SAssign(t, _, v, _):
					scanExprDisqual(t, disqualified);
					scanExprDisqual(v, disqualified);
				case SExt(RSMutAssign(t, v)):
					scanExprDisqual(t, disqualified);
					scanExprDisqual(v, disqualified);
				case SIf(c, tb, eb, _):
					scanExprDisqual(c, disqualified);
					scanStmtsDisqual(tb, disqualified);
					if (eb != null) scanStmtsDisqual(eb, disqualified);
				case SWhile(c, b, _):
					scanExprDisqual(c, disqualified);
					scanStmtsDisqual(b, disqualified);
				case SDoWhile(b, c, _):
					scanStmtsDisqual(b, disqualified);
					scanExprDisqual(c, disqualified);
				case SForIter(_, it, b, _):
					scanExprDisqual(it, disqualified);
					scanStmtsDisqual(b, disqualified);
				case SForRange(_, st, en, _, b, _):
					scanExprDisqual(st, disqualified);
					scanExprDisqual(en, disqualified);
					scanStmtsDisqual(b, disqualified);
				case SBlock(b, _) | SExt(RSLoop(b)) | SExt(RSRecFn(_, _, _, b)):
					scanStmtsDisqual(b, disqualified);
				case SSwitch(subj, arms, def, _):
					scanExprDisqual(subj, disqualified);
					for (a in arms) {
						if (a.guard != null) scanExprDisqual(a.guard, disqualified);
						scanStmtsDisqual(a.body, disqualified);
					}
					if (def != null) scanStmtsDisqual(def, disqualified);
				case SExt(RSLetElse(_, init, eb)):
					scanExprDisqual(init, disqualified);
					scanStmtsDisqual(eb, disqualified);
				case SExt(RSMatchArmBlock(_, g, b)):
					if (g != null) scanExprDisqual(g, disqualified);
					scanStmtsDisqual(b, disqualified);
				case STryCatch(tb, _, _, cb, fb, _):
					scanStmtsDisqual(tb, disqualified);
					scanStmtsDisqual(cb, disqualified);
					if (fb != null) scanStmtsDisqual(fb, disqualified);
				case SExt(RSTryCatchPanic(tb, _, _, cb)):
					scanStmtsDisqual(tb, disqualified);
					scanStmtsDisqual(cb, disqualified);
				case SExt(RSTryCatchMultiPanic(tb, cs)):
					scanStmtsDisqual(tb, disqualified);
					for (c in cs) scanStmtsDisqual(c.body, disqualified);
				case _:
			}
		}
	}

	function scanExprDisqual(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		disqualified:Map<String, Bool>
	):Void {
		switch (e.kind) {
			case EExt(REStructLit(tn, fields, _)):
				var sn = shortTypeName(tn);
				if (StringTools.endsWith(sn, "Data")) {
					var base = sn.substr(0, sn.length - 4);
					if (activeStructs.exists(base) && curStruct != base) {
						for (f in fields) {
							var k = fieldKey(base, f.name);
							if (activeFields.exists(k)) disqualified.set(k, true);
						}
					}
				}
				for (f in fields) scanExprDisqual(f.value, disqualified);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(r, _): scanExprDisqual(r, disqualified);
					case TCTClosure(c): scanExprDisqual(c, disqualified);
					case _:
				}
				for (a in args) scanExprDisqual(a, disqualified);
			case EExt(REPathCall(_, args) | REFormatMacro(_, args) | REVecMacro(args) | RESliceLit(args)):
				for (a in args) scanExprDisqual(a, disqualified);
			case EBinary(_, l, r):
				scanExprDisqual(l, disqualified);
				scanExprDisqual(r, disqualified);
			case EUnary(_, inner) | EExt(RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REBorrowCall(inner, _) | REStaticMutexSet(_, inner)):
				scanExprDisqual(inner, disqualified);
			case EExt(REIfExpr(c, t, el)) | ECond(c, t, el):
				scanExprDisqual(c, disqualified);
				scanExprDisqual(t, disqualified);
				scanExprDisqual(el, disqualified);
			case EExt(REMatchArm(subj, arms)):
				scanExprDisqual(subj, disqualified);
				for (a in arms) {
					if (a.guard != null) scanExprDisqual(a.guard, disqualified);
					scanExprDisqual(a.value, disqualified);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				scanExprDisqual(subj, disqualified);
				for (a in arms) scanExprDisqual(a.value, disqualified);
			case EIndex(t, idx):
				scanExprDisqual(t, disqualified);
				scanExprDisqual(idx, disqualified);
			case EField(t, _):
				scanExprDisqual(t, disqualified);
			case EBlockExpr(stmts, tail):
				scanStmtsDisqual(stmts, disqualified);
				if (tail != null) scanExprDisqual(tail, disqualified);
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b) | REUnsafe(b) | REBlockUnit(b)) | ELambda(_, _, TLBBlock(b)):
				scanStmtsDisqual(b, disqualified);
			case ELambda(_, _, TLBExpr(be)):
				scanExprDisqual(be, disqualified);
			case ERecordLit(_, fields):
				for (f in fields) scanExprDisqual(f.value, disqualified);
			case ETupleLit(es) | EArrayLit(es):
				for (x in es) scanExprDisqual(x, disqualified);
			case _:
		}
	}

	function fieldRcInfo(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<RcStrFieldInfo> {
		return switch (e.kind) {
			case EField(recv, fName):
				var sn = isStructNameInType(recv.ty);
				if (sn != null) activeFields.get(fieldKey(sn, fName)) else null;
			case EExt(REClone(inner)):
				fieldRcInfo(inner);
			case _: null;
		};
	}

	function isRcStrExprWithArc(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, useArc:Bool):Bool {
		var info = fieldRcInfo(e);
		if (info != null && info.useArc == useArc) return true;
		return switch (e.kind) {
			case EIdent(id) if (curCtorParams.exists(id)):
				var p = curCtorParams.get(id);
				p != null && !p.paramIsOption && p.useArc == useArc;
			case EExt(REClone(inner)):
				isRcStrExprWithArc(inner, useArc);
			case _: false;
		};
	}

	function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			headerComments: file.headerComments,
			imports: file.imports,
			decls: [for (d in file.decls) rewriteDecl(d)],
			requiredHelpers: file.requiredHelpers,
			isTest: file.isTest
		};
	}

	function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DExt(RDImmutableRcStruct(sdecl, derives, useArc)):
				var prevStruct = curStruct;
				curStruct = sdecl.name;
				var pm = ctorParamByStruct.get(sdecl.name);
				var newFields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [for (f in sdecl.fields) {
					var info = activeFields.get(fieldKey(sdecl.name, f.name));
					if (info != null) {
						{name: f.name, ty: rcStrTy(info.useArc), visibility: f.visibility, mutability: f.mutability, isStatic: f.isStatic, init: f.init, span: f.span};
					} else {
						f;
					}
				}];
				var newCtor = sdecl.ctor;
				if (newCtor != null && pm != null) {
					var prevParams = curCtorParams;
					curCtorParams = new Map();
					var newParams:Array<TParam<RustTyExt>> = [];
					var intoBindings:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (i in 0...newCtor.params.length) {
						var p = newCtor.params[i];
						var info = pm.get(i);
						if (info != null) {
							curCtorParams.set(p.name, info);
							if (info.paramIsOption) {
								newParams.push({name: p.name, label: p.label, ty: optRcStrTy(info.useArc), isMutable: p.isMutable, isOptional: p.isOptional, isInout: p.isInout, span: p.span, defaultExpr: p.defaultExpr});
							} else {
								var rcTy = rcStrTy(info.useArc);
								newParams.push({name: p.name, label: p.label, ty: intoRcStrTy(info.useArc), isMutable: p.isMutable, isOptional: p.isOptional, isInout: p.isInout, span: p.span, defaultExpr: p.defaultExpr});
								var identExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {kind: EIdent(p.name), ty: intoRcStrTy(info.useArc), span: p.span};
								var intoCall:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {kind: ECall(TCTMethod(identExpr, "into"), []), ty: rcTy, span: p.span};
								intoBindings.push(SLocal(p.name, rcTy, TMLet, intoCall, p.span));
							}
						} else {
							newParams.push(p);
						}
					}
					var newBody = newCtor.body == null ? null : rewriteCtorBody(sdecl.name, newCtor.body);
					if (newBody != null && intoBindings.length > 0) {
						newBody = intoBindings.concat(newBody);
					}
					newCtor = {
						name: newCtor.name,
						visibility: newCtor.visibility,
						typeParams: newCtor.typeParams,
						params: newParams,
						retType: newCtor.retType,
						body: newBody,
						isStatic: newCtor.isStatic,
						isAsync: newCtor.isAsync,
						isOverride: newCtor.isOverride,
						span: newCtor.span
					};
					curCtorParams = prevParams;
				} else if (newCtor != null) {
					newCtor = rewriteFunc(newCtor);
				}
				var newMethods = [for (m in sdecl.methods) rewriteFunc(m)];
				var newStaticMethods = [for (m in sdecl.staticMethods) rewriteFunc(m)];
				curStruct = prevStruct;
				DExt(RDImmutableRcStruct({
					fullName: sdecl.fullName,
					name: sdecl.name,
					visibility: sdecl.visibility,
					isValueType: sdecl.isValueType,
					isDataClass: sdecl.isDataClass,
					isFinal: sdecl.isFinal,
					typeParams: sdecl.typeParams,
					superType: sdecl.superType,
					interfaces: sdecl.interfaces,
					ctor: newCtor,
					fields: newFields,
					methods: newMethods,
					statics: sdecl.statics,
					staticMethods: newStaticMethods,
					span: sdecl.span
				}, derives, useArc));
			case DClass(sdecl):
				var prev = curStruct;
				curStruct = sdecl.name;
				var ns:TStructDecl<RustStmtExt, RustExprExt, RustTyExt> = {
					fullName: sdecl.fullName,
					name: sdecl.name,
					visibility: sdecl.visibility,
					isValueType: sdecl.isValueType,
					isDataClass: sdecl.isDataClass,
					isFinal: sdecl.isFinal,
					typeParams: sdecl.typeParams,
					superType: sdecl.superType,
					interfaces: sdecl.interfaces,
					ctor: sdecl.ctor == null ? null : rewriteFunc(sdecl.ctor),
					fields: sdecl.fields,
					methods: [for (m in sdecl.methods) rewriteFunc(m)],
					statics: sdecl.statics,
					staticMethods: [for (m in sdecl.staticMethods) rewriteFunc(m)],
					span: sdecl.span
				};
				curStruct = prev;
				DClass(ns);
			case DExt(RDImplBlock(tn, tps, methods, consts)):
				var prev = curStruct;
				curStruct = shortTypeName(tn);
				var res = DExt(RDImplBlock(tn, tps, [for (m in methods) rewriteFunc(m)], consts));
				curStruct = prev;
				res;
			case DExt(RDTraitImpl(tr, tn, tps, methods)):
				var prev = curStruct;
				curStruct = shortTypeName(tn);
				var res = DExt(RDTraitImpl(tr, tn, tps, [for (m in methods) rewriteFunc(m)]));
				curStruct = prev;
				res;
			case DFunc(fn):
				DFunc(rewriteFunc(fn));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				DTestSuite(
					name,
					[for (h in helpers) rewriteFunc(h)],
					[for (h in staticHelpers) rewriteFunc(h)],
					[for (tc in cases) {
						name: tc.name,
						suiteName: tc.suiteName,
						returnsResult: tc.returnsResult,
						body: [for (s in tc.body) rewriteStmt(s)],
						span: tc.span
					}],
					span
				);
			case DExt(RDConstDecl(name, ty, value, visibility)):
				DExt(RDConstDecl(name, ty, rewriteExpr(value, true), visibility));
			case DExt(RDStaticLazyLock(name, ty, init, mode, harnessTestThreads)):
				DExt(RDStaticLazyLock(name, ty, rewriteExpr(init, true), mode, harnessTestThreads));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner)));
			case _: decl;
		};
	}

	function rewriteCtorBody(
		structName:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var dataName = structName + "Data";
		function rwExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (e.kind) {
				case EExt(REStructLit(tn, fields, spread)) if (shortTypeName(tn) == dataName):
					var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
					for (f in fields) {
						var info = activeFields.get(fieldKey(structName, f.name));
						if (info != null) {
							nf.push({name: f.name, value: rewriteCtorFieldInit(f.value, info.useArc)});
						} else {
							nf.push({name: f.name, value: rewriteExpr(f.value, true)});
						}
					}
					{kind: EExt(REStructLit(tn, nf, spread == null ? null : rewriteExpr(spread, false))), ty: e.ty, span: e.span};
				case EExt(REPathCall(segs, [inner])):
					{kind: EExt(REPathCall(segs, [rwExpr(inner)])), ty: e.ty, span: e.span};
				case ECall(t, [inner]):
					{kind: ECall(t, [rwExpr(inner)]), ty: e.ty, span: e.span};
				case EExt(REClone(inner)):
					{kind: EExt(REClone(rwExpr(inner))), ty: e.ty, span: e.span};
				case EExt(REBoxNew(inner)):
					{kind: EExt(REBoxNew(rwExpr(inner))), ty: e.ty, span: e.span};
				case _:
					rewriteExpr(e, false);
			};
		}
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			switch (s) {
				case SReturn(e, sp) if (e != null): out.push(SReturn(rwExpr(e), sp));
				case SExt(RSExprTail(e)): out.push(SExt(RSExprTail(rwExpr(e))));
				case SExpr(e, sp): out.push(SExpr(rwExpr(e), sp));
				case _: out.push(rewriteStmt(s));
			}
		}
		return out;
	}

	function rewriteCtorFieldInit(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		useArc:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIdent(id) if (curCtorParams.exists(id)):
				{kind: e.kind, ty: rcStrTy(useArc), span: e.span};
			case EExt(REClone({kind: EIdent(id)})) if (curCtorParams.exists(id)):
				{kind: e.kind, ty: rcStrTy(useArc), span: e.span};
			case EExt(REMatchArm(subj, arms)) if (arms.length == 2):
				var fb = arms[1].value;
				var newFb = switch (fb.kind) {
					case EIdent(id) if (curCtorParams.exists(id)):
						{kind: fb.kind, ty: rcStrTy(useArc), span: fb.span};
					case ELit(TLString(_)):
						rcFromExpr(fb, useArc);
					case ECall(TCTMethod(lit = {kind: ELit(TLString(_))}, "to_string"), []):
						rcFromExpr(lit, useArc);
					case _:
						rcFromExpr(rewriteExpr(fb, true), useArc);
				};
				var newArms = [
					{pat: arms[0].pat, guard: arms[0].guard, value: arms[0].value},
					{pat: arms[1].pat, guard: arms[1].guard, value: newFb}
				];
				{kind: EExt(REMatchArm(subj, newArms)), ty: rcStrTy(useArc), span: e.span};
			case _:
				rcFromExpr(rewriteExpr(e, true), useArc);
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: [for (s in fn.body) rewriteStmt(s)],
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function rewriteStmt(
		st:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (st) {
			case SLocal(nm, ty, mut, init, sp):
				SLocal(nm, ty, mut, init == null ? null : rewriteExpr(init, true), sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteExpr(t, false), op, rewriteExpr(v, true), sp);
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(rewriteExpr(t, false), rewriteExpr(v, true)));
			case SExpr(e, sp):
				SExpr(rewriteExpr(e, false), sp);
			case SReturn(e, sp):
				SReturn(e == null ? null : rewriteExpr(e, true), sp);
			case SIf(c, tb, eb, sp):
				SIf(rewriteExpr(c, false), [for (s in tb) rewriteStmt(s)], eb == null ? null : [for (s in eb) rewriteStmt(s)], sp);
			case SWhile(c, b, sp):
				SWhile(rewriteExpr(c, false), [for (s in b) rewriteStmt(s)], sp);
			case SDoWhile(b, c, sp):
				SDoWhile([for (s in b) rewriteStmt(s)], rewriteExpr(c, false), sp);
			case STryCatch(tb, en, ct, cb, fb, sp):
				STryCatch([for (s in tb) rewriteStmt(s)], en, ct, [for (s in cb) rewriteStmt(s)], fb == null ? null : [for (s in fb) rewriteStmt(s)], sp);
			case SForIter(item, it, b, sp):
				SForIter(item, rewriteExpr(it, false), [for (s in b) rewriteStmt(s)], sp);
			case SForRange(item, s, en, inc, b, sp):
				SForRange(item, rewriteExpr(s, false), rewriteExpr(en, false), inc, [for (x in b) rewriteStmt(x)], sp);
			case SBlock(b, sp):
				SBlock([for (s in b) rewriteStmt(s)], sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(
					rewriteExpr(subj, false),
					[for (a in arms) {pattern: a.pattern, guard: a.guard == null ? null : rewriteExpr(a.guard, false), body: [for (s in a.body) rewriteStmt(s)]}],
					def == null ? null : [for (s in def) rewriteStmt(s)],
					sp
				);
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, rewriteExpr(init, false), [for (s in eb) rewriteStmt(s)]));
			case SExt(RSMatchArmBlock(pat, g, b)):
				SExt(RSMatchArmBlock(pat, g == null ? null : rewriteExpr(g, false), [for (s in b) rewriteStmt(s)]));
			case SExt(RSLoop(b)):
				SExt(RSLoop([for (s in b) rewriteStmt(s)]));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, true)));
			case SExt(RSThrowPanic(v)):
				SExt(RSThrowPanic(rewriteExpr(v, true)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic([for (s in tb) rewriteStmt(s)], en, ct, [for (s in cb) rewriteStmt(s)]));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				SExt(RSTryCatchMultiPanic([for (s in tb) rewriteStmt(s)], [for (c in cs) {errName: c.errName, catchType: c.catchType, body: [for (s in c.body) rewriteStmt(s)]}]));
			case SExt(RSRecFn(nm, ps, rt, b)):
				SExt(RSRecFn(nm, ps, rt, [for (s in b) rewriteStmt(s)]));
			case _: st;
		};
	}

	function rewriteCtorArg(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		info:RcStrFieldInfo
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		if (!info.paramIsOption) {
			if (isRcStrExprWithArc(arg, info.useArc)) {
				// Zero-allocation Rc<str> / Arc<str> pass-through!
				return switch (arg.kind) {
					case EExt(REClone(inner)):
						{kind: EExt(REClone(rewriteExpr(inner, false))), ty: rcStrTy(info.useArc), span: arg.span};
					case _:
						{kind: EExt(REClone(rewriteExpr(arg, false))), ty: rcStrTy(info.useArc), span: arg.span};
				};
			}
			// Also handle direct `"lit".to_string()` -> `Rc::<str>::from("lit")`
			// and elide redundant `.clone()` / `.to_string()` before `Rc/Arc::<str>::from`.
			return rcFromBorrowedOrOwned(arg, info.useArc);
		} else {
			// Option<Rc<str>> parameter
			return switch (arg.kind) {
				case EIdent("None") | EExt(REPathCall(["Option", "None"], [])):
					arg;
				case ECall(TCTFreeFunc("Some", _), [inner]):
					{kind: ECall(TCTFreeFunc("Some", null), [rewritePlainRcArg(inner, info.useArc)]), ty: optRcStrTy(info.useArc), span: arg.span};
				case EExt(REPathCall(["Some"], [inner])):
					{kind: EExt(REPathCall(["Some"], [rewritePlainRcArg(inner, info.useArc)])), ty: optRcStrTy(info.useArc), span: arg.span};
				case EExt(REPathCall(["Option", "Some"], [inner])):
					{kind: EExt(REPathCall(["Option", "Some"], [rewritePlainRcArg(inner, info.useArc)])), ty: optRcStrTy(info.useArc), span: arg.span};
				case _:
					var rcFromFn:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
						kind: EIdent(info.useArc ? "std::sync::Arc::<str>::from" : "std::rc::Rc::<str>::from"),
						ty: optRcStrTy(info.useArc),
						span: arg.span
					};
					{kind: ECall(TCTMethod(rewriteExpr(arg, true), "map"), [rcFromFn]), ty: optRcStrTy(info.useArc), span: arg.span};
			};
		}
	}

	function tryBorrowStrForRcFrom(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var strRefTy:TType<RustTyExt> = TTyExt(RTRef(false, "", TTyScalar(TSString)));
		return switch (arg.kind) {
			case ELit(TLString(_)):
				arg;
			case ECall(TCTMethod(lit = {kind: ELit(TLString(_))}, "to_string"), []):
				lit;
			case EExt(REClone(inner)) if (isPlainStringTy(inner.ty)):
				var rwInner = rewriteExpr(inner, false);
				if (isPlainStringTy(rwInner.ty)) {
					{kind: ECall(TCTMethod(rwInner, "as_str"), []), ty: strRefTy, span: arg.span};
				} else {
					null;
				}
			case ECall(TCTMethod(inner, "clone" | "to_string"), []) if (isPlainStringTy(inner.ty)):
				var rwInner = rewriteExpr(inner, false);
				if (isPlainStringTy(rwInner.ty)) {
					{kind: ECall(TCTMethod(rwInner, "as_str"), []), ty: strRefTy, span: arg.span};
				} else {
					null;
				}
			case ECall(TCTMethod(inner, "to_string"), []) if (switch (inner.ty) { case TTyExt(RTRef(_, _, TTyScalar(TSString))): true; case _: false; }):
				rewriteExpr(inner, false);
			case ECall(TCTMethod(inner, "as_str"), []):
				tryBorrowStrForRcFrom(inner);
			case EExt(REPathCall(["String", "new"], [])):
				{kind: ELit(TLString("")), ty: strRefTy, span: arg.span};
			case EExt(REMatchArm(subj, arms)) if (arms.length == 2 && arms[0].guard == null && arms[1].guard == null):
				var optInner:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (subj.kind) {
					case EExt(REClone(x)): x;
					case ECall(TCTMethod(x, "clone"), []): x;
					case _: null;
				};
				var isOptStr = optInner != null && (isOptStringTy(optInner.ty) || switch (optInner.ty) {
					case TTyExt(RTRef(_, _, refInner)): isOptStringTy(refInner);
					case _: false;
				});
				var someBind:Null<String> = switch (arms[0].pat) {
					case PEnum(en, "Some", [PBind(bn, false)]) if (en == "Option" || en == ""): bn;
					case _: null;
				};
				var noneOk = switch (arms[1].pat) {
					case PWildcard: true;
					case PEnum(en, "None", []) if (en == "Option" || en == ""): true;
					case _: false;
				};
				if (isOptStr && someBind != null && noneOk && switch (arms[0].value.kind) { case EIdent(v) if (v == someBind): true; case _: false; }) {
					var fb = tryBorrowStrForRcFrom(arms[1].value);
					if (fb != null) {
						var rwOpt = rewriteExpr(optInner, false);
						var asDeref:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
							kind: ECall(TCTMethod(rwOpt, "as_deref"), []),
							ty: TTyNamed("Option", "Option", [strRefTy]),
							span: subj.span
						};
						var newArms = [
							{pat: arms[0].pat, guard: null, value: {kind: EIdent(someBind), ty: strRefTy, span: arms[0].value.span}},
							{pat: arms[1].pat, guard: null, value: fb}
						];
						{kind: EExt(REMatchArm(asDeref, newArms)), ty: strRefTy, span: arg.span};
					} else {
						null;
					}
				} else {
					null;
				}
			case ECond(cond, thenE, elseE) if (elseE != null):
				var bt = tryBorrowStrForRcFrom(thenE);
				var be = bt != null ? tryBorrowStrForRcFrom(elseE) : null;
				if (bt != null && be != null) {
					{kind: ECond(rewriteExpr(cond, false), bt, be), ty: strRefTy, span: arg.span};
				} else {
					null;
				}
			case _:
				null;
		};
	}

	function rcFromBorrowedOrOwned(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		useArc:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var borrowed = tryBorrowStrForRcFrom(arg);
		if (borrowed != null) {
			return rcFromExpr(borrowed, useArc);
		}
		return rcFromExpr(rewriteExpr(arg, true), useArc);
	}

	function rewritePlainRcArg(
		inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		useArc:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		if (isRcStrExprWithArc(inner, useArc)) {
			return switch (inner.kind) {
				case EExt(REClone(x)):
					{kind: EExt(REClone(rewriteExpr(x, false))), ty: rcStrTy(useArc), span: inner.span};
				case _:
					{kind: EExt(REClone(rewriteExpr(inner, false))), ty: rcStrTy(useArc), span: inner.span};
			};
		}
		return rcFromBorrowedOrOwned(inner, useArc);
	}

	function toOwnedStringExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return {
			kind: ECall(TCTMethod(e, "to_string"), []),
			ty: TTyScalar(TSString),
			span: e.span
		};
	}

	function asStrExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return {
			kind: ECall(TCTMethod(e, "as_ref"), []),
			ty: TTyExt(RTRef(false, "", TTyScalar(TSString))),
			span: e.span
		};
	}

	function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		needOwnedString:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		// Unwrap promoted field reads / clones directly
		var fInfo = fieldRcInfo(e);
		if (fInfo != null) {
			var inner = switch (e.kind) {
				case EExt(REClone(x)): x;
				case _: e;
			};
			var rwInner = switch (inner.kind) {
				case EField(recv, fName):
					{kind: EField(rewriteExpr(recv, false), fName), ty: rcStrTy(fInfo.useArc), span: inner.span};
				case _: inner;
			};
			return if (needOwnedString) toOwnedStringExpr(rwInner) else rwInner;
		}

		var newKind = switch (e.kind) {
			case ECall(target, args):
				var ctorCls:Null<String> = null;
				switch (target) {
					case TCTStaticMethod(cls, "new"): ctorCls = shortTypeName(cls);
					case TCTNew(cls, _): ctorCls = shortTypeName(cls);
					case TCTMethod(r, mName):
						var rInfo = fieldRcInfo(r);
						if (rInfo != null && readOnlyStrMethods.exists(mName)) {
							var nr = rewriteExpr(r, false);
							var mapped = mName == "as_str" ? "as_ref" : mName;
							return {kind: ECall(TCTMethod(nr, mapped), [for (a in args) rewriteExpr(a, true)]), ty: e.ty, span: e.span};
						}
						if (rInfo != null && mName == "clone") {
							var nr = rewriteExpr(r, false);
							return if (needOwnedString) toOwnedStringExpr(nr) else {kind: ECall(TCTMethod(nr, "clone"), []), ty: rcStrTy(rInfo.useArc), span: e.span};
						}
					case _:
				}
				if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
				var pm = ctorCls != null ? ctorParamByStruct.get(ctorCls) : null;
				if (pm != null) {
					var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (i in 0...args.length) {
						var pInfo = pm.get(i);
						if (pInfo != null) {
							newArgs.push(rewriteCtorArg(args[i], pInfo));
						} else {
							newArgs.push(rewriteExpr(args[i], true));
						}
					}
					ECall(target, newArgs);
				} else {
					var nt = switch (target) {
						case TCTMethod(r, nm): TCTMethod(rewriteExpr(r, false), nm);
						case TCTClosure(c): TCTClosure(rewriteExpr(c, false));
						case _: target;
					};
					var mNameForRef = switch (target) { case TCTMethod(_, nm): nm; case _: ""; };
					var isBorrowStrHelper = switch (target) {
						case TCTFreeFunc(fnName, _):
							fnName.indexOf("boring_rt::str_") >= 0 || StringTools.startsWith(fnName, "str_");
						case TCTStaticMethod(clsName, fnName):
							clsName.indexOf("boring_rt") >= 0 && StringTools.startsWith(fnName, "str_");
						case TCTMethod(_, "push_str"):
							true;
						case _: false;
					};
					var coerceAllRefArgs = (mNameForRef == "put" || mNameForRef == "insert" || mNameForRef == "set");
					var refStringParamMap:Null<Map<Int, Bool>> = switch (target) {
						case TCTMethod(_, nm): refStringParamsByMethod.get(nm);
						case TCTStaticMethod(_, nm): refStringParamsByMethod.get(nm);
						case TCTFreeFunc(fnName, _): refStringParamsByFreeFunc.get(shortTypeName(fnName));
						case _: null;
					};
					var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (i in 0...args.length) {
						var a = args[i];
						var needCoerce = coerceAllRefArgs || (refStringParamMap != null && refStringParamMap.exists(i));
						switch (a.kind) {
							case EExt(RERef(false, inner)) if (needCoerce && fieldRcInfo(inner) != null):
								newArgs.push({kind: EExt(RERef(false, toOwnedStringExpr(rewriteExpr(inner, false)))), ty: a.ty, span: a.span});
							case _:
								newArgs.push(rewriteExpr(a, !isBorrowStrHelper));
						}
					}
					ECall(nt, newArgs);
				}
			case EExt(REPathCall(segs, args)):
				var ctorCls:Null<String> = null;
				if (segs.length >= 2 && segs[segs.length - 1] == "new") {
					ctorCls = shortTypeName(segs[segs.length - 2]);
				}
				if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
				var pm = ctorCls != null ? ctorParamByStruct.get(ctorCls) : null;
				if (pm != null) {
					var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (i in 0...args.length) {
						var pInfo = pm.get(i);
						if (pInfo != null) {
							newArgs.push(rewriteCtorArg(args[i], pInfo));
						} else {
							newArgs.push(rewriteExpr(args[i], true));
						}
					}
					EExt(REPathCall(segs, newArgs));
				} else {
					var lastSeg = segs.length > 0 ? segs[segs.length - 1] : "";
					var isBorrowStrHelper = StringTools.startsWith(lastSeg, "str_") && segs.indexOf("boring_rt") >= 0;
					var refStringParamMap:Null<Map<Int, Bool>> = segs.length >= 2
						? refStringParamsByMethod.get(lastSeg)
						: refStringParamsByFreeFunc.get(lastSeg);
					var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (i in 0...args.length) {
						var a = args[i];
						var needCoerce = refStringParamMap != null && refStringParamMap.exists(i);
						switch (a.kind) {
							case EExt(RERef(false, inner)) if (needCoerce && fieldRcInfo(inner) != null):
								newArgs.push({kind: EExt(RERef(false, toOwnedStringExpr(rewriteExpr(inner, false)))), ty: a.ty, span: a.span});
							case _:
								newArgs.push(rewriteExpr(a, !isBorrowStrHelper));
						}
					}
					EExt(REPathCall(segs, newArgs));
				}
			case EBinary(op, l, r):
				var isCmp = (op == TBEq || op == TBNotEq || op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq);
				var nl = rewriteExpr(l, false);
				var nr = rewriteExpr(r, false);
				if (isCmp) {
					if (fieldRcInfo(l) != null) nl = asStrExpr(nl);
					else switch (l.kind) {
						case EExt(RERef(false, inner)) if (fieldRcInfo(inner) != null):
							nl = asStrExpr(rewriteExpr(inner, false));
						case _:
					}
					if (fieldRcInfo(r) != null) nr = asStrExpr(nr);
					else switch (r.kind) {
						case EExt(RERef(false, inner)) if (fieldRcInfo(inner) != null):
							nr = asStrExpr(rewriteExpr(inner, false));
						case _:
					}
				}
				EBinary(op, nl, nr);
			case EUnary(op, inner):
				EUnary(op, rewriteExpr(inner, false));
			case EExt(RERef(false, inner)):
				EExt(RERef(false, rewriteExpr(inner, false)));
			case EExt(RERef(true, inner)):
				EExt(RERef(true, rewriteExpr(inner, false)));
			case EExt(REDeref(inner)):
				EExt(REDeref(rewriteExpr(inner, false)));
			case EExt(REClone(inner)):
				EExt(REClone(rewriteExpr(inner, false)));
			case EExt(RETryOp(inner)):
				EExt(RETryOp(rewriteExpr(inner, needOwnedString)));
			case EExt(RERcRefCellNew(inner)):
				EExt(RERcRefCellNew(rewriteExpr(inner, true)));
			case EExt(REBoxNew(inner)):
				EExt(REBoxNew(rewriteExpr(inner, true)));
			case EExt(REStaticMutexSet(nm, inner)):
				EExt(REStaticMutexSet(nm, rewriteExpr(inner, true)));
			case EExt(REBorrowCall(r, isMut)):
				EExt(REBorrowCall(rewriteExpr(r, false), isMut));
			case EExt(REFormatMacro(fmt, args)):
				EExt(REFormatMacro(fmt, [for (a in args) rewriteExpr(a, false)]));
			case EExt(REVecMacro(es)):
				EExt(REVecMacro([for (x in es) rewriteExpr(x, true)]));
			case EExt(RESliceLit(es)):
				EExt(RESliceLit([for (x in es) rewriteExpr(x, true)]));
			case EExt(REIfExpr(c, t, el)):
				EExt(REIfExpr(rewriteExpr(c, false), rewriteExpr(t, needOwnedString), rewriteExpr(el, needOwnedString)));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(rewriteExpr(subj, false), [for (a in arms) {pat: a.pat, guard: a.guard == null ? null : rewriteExpr(a.guard, false), value: rewriteExpr(a.value, needOwnedString)}]));
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(rewriteExpr(subj, false), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rewriteExpr(a.value, needOwnedString)}]));
			case EExt(REStructLit(tn, fields, spread)):
				EExt(REStructLit(tn, [for (f in fields) {name: f.name, value: rewriteExpr(f.value, true)}], spread == null ? null : rewriteExpr(spread, false)));
			case EIndex(t, idx):
				EIndex(rewriteExpr(t, false), rewriteExpr(idx, false));
			case EField(t, nm):
				EField(rewriteExpr(t, false), nm);
			case EBlockExpr(stmts, tail):
				EBlockExpr([for (s in stmts) rewriteStmt(s)], tail == null ? null : rewriteExpr(tail, needOwnedString));
			case ELambda(ps, rt, TLBBlock(b)):
				ELambda(ps, rt, TLBBlock([for (s in b) rewriteStmt(s)]));
			case ELambda(ps, rt, TLBExpr(be)):
				ELambda(ps, rt, TLBExpr(rewriteExpr(be, false)));
			case ECond(c, t, el):
				ECond(rewriteExpr(c, false), rewriteExpr(t, needOwnedString), rewriteExpr(el, needOwnedString));
			case ERecordLit(tn, fields):
				ERecordLit(tn, [for (f in fields) {name: f.name, value: rewriteExpr(f.value, true)}]);
			case EExt(REMoveClosure(ps, rt, b)):
				EExt(REMoveClosure(ps, rt, [for (s in b) rewriteStmt(s)]));
			case EExt(REBorrowClosure(ps, rt, b)):
				EExt(REBorrowClosure(ps, rt, [for (s in b) rewriteStmt(s)]));
			case EExt(REUnsafe(b)):
				EExt(REUnsafe([for (s in b) rewriteStmt(s)]));
			case EExt(REBlockUnit(b)):
				EExt(REBlockUnit([for (s in b) rewriteStmt(s)]));
			case ETupleLit(es):
				ETupleLit([for (x in es) rewriteExpr(x, true)]);
			case EArrayLit(es):
				EArrayLit([for (x in es) rewriteExpr(x, true)]);
			case _: e.kind;
		};
		return {kind: newKind, ty: e.ty, span: e.span};
	}
}

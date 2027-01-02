package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef StaticFieldKey = String; // "StructName.fieldName"

private enum FieldStrKind {
	FSKPlain;
	FSKOption;
}

private typedef StaticFieldInfo = {
	structName:String,
	fieldName:String,
	kind:FieldStrKind,
	ctorParamIdx:Int
}

/**
 * Whole-program static string promotion pass.
 *
 * Promotes provably static `String`, `Option<String>`, and local `Vec<String>`
 * values to `&'static str`, `Option<&'static str>`, and `Vec<&'static str>` so
 * literal strings never heap-allocate or clone.
 *
 * Runs before `RustImmutableRcPass` so structs whose only remaining heap fields
 * were static strings are automatically unboxed to plain value types.
 */
class RustStaticStrPass {
	static final strMutatingMethods:Map<String, Bool> = [
		"push" => true,
		"push_str" => true,
		"insert" => true,
		"insert_str" => true,
		"clear" => true,
		"truncate" => true,
		"retain" => true,
		"drain" => true,
		"replace_range" => true,
		"pop" => true,
		"remove" => true,
		"split_off" => true,
		"reserve" => true,
		"reserve_exact" => true,
		"shrink_to_fit" => true,
		"extend" => true,
	];

	static final vecNonPushMutMethods:Map<String, Bool> = [
		"pop" => true,
		"insert" => true,
		"remove" => true,
		"swap_remove" => true,
		"clear" => true,
		"retain" => true,
		"truncate" => true,
		"sort" => true,
		"sort_by" => true,
		"sort_unstable" => true,
		"sort_unstable_by" => true,
		"reverse" => true,
		"append" => true,
		"extend" => true,
		"extend_from_slice" => true,
		"swap" => true,
		"get_mut" => true,
		"resize" => true,
		"dedup" => true,
		"drain" => true,
		"splice" => true,
		"split_off" => true,
		"reserve" => true,
		"shrink_to_fit" => true,
		"set" => true,
	];

	static final readOnlyStrMethods:Map<String, Bool> = [
		"len" => true,
		"is_empty" => true,
		"as_str" => true,
		"as_bytes" => true,
		"bytes" => true,
		"chars" => true,
		"encode_utf16" => true,
		"find" => true,
		"rfind" => true,
		"contains" => true,
		"starts_with" => true,
		"ends_with" => true,
		"trim" => true,
		"trim_start" => true,
		"trim_end" => true,
		"is_ascii" => true,
		"eq_ignore_ascii_case" => true,
		"split" => true,
		"split_once" => true,
		"strip_prefix" => true,
		"strip_suffix" => true,
		"lines" => true,
		"to_lowercase" => true,
		"to_uppercase" => true,
	];

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustStaticStrPass();
		return pass.runImpl(prog);
	}

	var allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>> = new Map();
	var classCounts:Map<String, Int> = new Map();
	var ctorCallCounts:Map<String, Int> = new Map();
	var fieldCandidates:Map<StaticFieldKey, StaticFieldInfo> = new Map();
	var activeFields:Map<StaticFieldKey, StaticFieldInfo> = new Map();
	var funcSigParams:Map<String, Array<TParam<RustTyExt>>> = new Map();
	var funcCounts:Map<String, Int> = new Map();
	var funcCallCounts:Map<String, Int> = new Map();
	var funcDecls:Map<String, TFunc<RustStmtExt, RustExprExt, RustTyExt>> = new Map();
	var activeFuncParams:Map<String, Map<Int, FieldStrKind>> = new Map();
	var curFuncStaticParams:Map<String, FieldStrKind> = new Map();

	public function new() {}

	static function staticStrType():TType<RustTyExt> {
		return TTyExt(RTRef(false, "'static", TTyScalar(TSString)));
	}

	static function staticOptStrType():TType<RustTyExt> {
		return TTyNullable(staticStrType());
	}

	static function vecStaticStrType():TType<RustTyExt> {
		return TTyArray(staticStrType(), false);
	}

	static function isPlainStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case TTyNamed(_, name, []) if (name == "String" || name == "std::string::String"): true;
			case _: false;
		};
	}

	static function isOptStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(inner): isPlainStringTy(inner);
			case _: false;
		};
	}

	static function isVecStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(elem, false): isPlainStringTy(elem);
			case TTyNamed(_, name, [elem]) if (name == "Vec" || name == "std::vec::Vec"): isPlainStringTy(elem);
			case _: false;
		};
	}

	static function isAnyStrRefOrStatic(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed(_, "str", []))): true;
			case TTyExt(RTRef(false, _, TTyNamed(_, "String", []))): true;
			case _: false;
		};
	}

	static function isOptStrRefOrStatic(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(inner): isAnyStrRefOrStatic(inner);
			case _: false;
		};
	}

	static function shortTypeName(raw:String):String {
		var idx = raw.lastIndexOf(".");
		if (idx >= 0) raw = raw.substr(idx + 1);
		idx = raw.lastIndexOf("::");
		if (idx >= 0) raw = raw.substr(idx + 2);
		return raw;
	}

	static function fieldKey(sName:String, fName:String):StaticFieldKey {
		return sName + "." + fName;
	}

	function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		// Step 1: Collect structs, ctor call counts, and function signatures.
		for (file in prog.files) {
			for (decl in file.decls) {
				collectDecls(decl);
			}
		}
		for (file in prog.files) {
			for (decl in file.decls) {
				scanCtorCallsInDecl(decl);
			}
		}

		// Step 2: Build initial candidate set of struct fields.
		for (sName in allStructs.keys()) {
			if (classCounts.get(sName) != 1) continue;
			if (!ctorCallCounts.exists(sName) || ctorCallCounts.get(sName) == 0) continue;
			var sdecl = allStructs.get(sName);
			if (sdecl == null) continue;
			if (sdecl.isValueType || sdecl.typeParams.length > 0) continue;
			if (sdecl.superType != null || sdecl.interfaces.length > 0) continue;
			if (sdecl.ctor == null) continue;
			if (StringTools.endsWith(sName, "_Impl_")) continue;

			// Map field name -> matching ctor parameter index (conservative: exact name match + same type + no default/Option mismatch)
			var ctor = sdecl.ctor;
			var paramByName = new Map<String, Int>();
			for (pi in 0...ctor.params.length) {
				paramByName.set(ctor.params[pi].name, pi);
			}

			// Verify ctor assigns `f: f` (or `f: match f { Some(v) => v, _ => "..." }`) directly
			var ctorFields = extractCtorStructLitFields(ctor, sName);
			if (ctorFields == null) continue;

			for (f in sdecl.fields) {
				var fk:Null<FieldStrKind> = null;
				if (isPlainStringTy(f.ty)) fk = FSKPlain;
				else if (isOptStringTy(f.ty)) fk = FSKOption;
				if (fk == null) continue;
				if (!paramByName.exists(f.name)) continue;
				var pi = paramByName.get(f.name);
				var p = ctor.params[pi];
				var pOk = (fk == FSKPlain && isPlainStringTy(p.ty)) || (fk == FSKOption && isOptStringTy(p.ty));
				if (!pOk) continue;
				if (!ctorFields.exists(f.name)) continue;
				var initExpr = ctorFields.get(f.name);
				if (!isDirectParamIdent(initExpr, f.name)) continue;

				var key = fieldKey(sName, f.name);
				var info:StaticFieldInfo = {
					structName: sName,
					fieldName: f.name,
					kind: fk,
					ctorParamIdx: pi
				};
				fieldCandidates.set(key, info);
				activeFields.set(key, info);
			}
		}

		// Step 2b: Build initial candidate set of non-trait, non-ctor function String/Option<String> params.
		for (fnKey in funcDecls.keys()) {
			if (funcCounts.get(fnKey) != 1) continue;
			if (!funcCallCounts.exists(fnKey) || funcCallCounts.get(fnKey) == 0) continue;
			var fn = funcDecls.get(fnKey);
			if (fn == null || fn.body == null || fn.typeParams.length > 0) continue;
			if (fn.name == "new" || fn.name == "main") continue;
			var pmap = new Map<Int, FieldStrKind>();
			var hasAny = false;
			for (pi in 0...fn.params.length) {
				var p = fn.params[pi];
				if (p.name == "self" || p.isInout || p.isMutable) continue;
				if (isPlainStringTy(p.ty)) {
					pmap.set(pi, FSKPlain);
					hasAny = true;
				} else if (isOptStringTy(p.ty)) {
					pmap.set(pi, FSKOption);
					hasAny = true;
				}
			}
			if (hasAny) {
				activeFuncParams.set(fnKey, pmap);
			}
		}

		// Step 3: Joint fixed-point elimination of non-static struct fields and function params.
		var iter = 0;
		while (iter < 12) {
			var removed = 0;
			var toRemove = new Map<StaticFieldKey, Bool>();
			var toRemoveParams = new Map<String, Bool>();
			for (file in prog.files) {
				for (decl in file.decls) {
					checkDeclForFieldDisqual(decl, toRemove, toRemoveParams);
				}
			}
			for (k in toRemove.keys()) {
				if (activeFields.exists(k)) {
					activeFields.remove(k);
					removed++;
				}
			}
			for (pk in toRemoveParams.keys()) {
				var hashIdx = pk.lastIndexOf("#");
				if (hashIdx > 0) {
					var fk = pk.substr(0, hashIdx);
					var pidx = Std.parseInt(pk.substr(hashIdx + 1));
					if (pidx != null && activeFuncParams.exists(fk)) {
						var pm = activeFuncParams.get(fk);
						if (pm != null && pm.exists(pidx)) {
							pm.remove(pidx);
							removed++;
							var anyLeft = false;
							for (_ in pm.keys()) { anyLeft = true; break; }
							if (!anyLeft) activeFuncParams.remove(fk);
						}
					}
				}
			}
			if (removed == 0) break;
			iter++;
		}

		// Step 4: Rewrite program (promoted struct fields + ctor params + local static strings + local Vec<String>).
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

	function registerFuncDecl(fnKey:String, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Void {
		funcSigParams.set(fnKey, fn.params);
		var prev = funcCounts.exists(fnKey) ? funcCounts.get(fnKey) : 0;
		funcCounts.set(fnKey, (prev == null ? 0 : prev) + 1);
		funcDecls.set(fnKey, fn);
	}

	function bumpFuncCall(fnKey:String):Void {
		var prev = funcCallCounts.exists(fnKey) ? funcCallCounts.get(fnKey) : 0;
		funcCallCounts.set(fnKey, (prev == null ? 0 : prev) + 1);
	}

	function collectDecls(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(sdecl):
				var prev = classCounts.exists(sdecl.name) ? classCounts.get(sdecl.name) : 0;
				classCounts.set(sdecl.name, (prev == null ? 0 : prev) + 1);
				allStructs.set(sdecl.name, sdecl);
				if (sdecl.ctor != null) {
					funcSigParams.set(sdecl.name + ".new", sdecl.ctor.params);
				}
				for (m in sdecl.methods) {
					registerFuncDecl(sdecl.name + "." + m.name, m);
				}
				for (m in sdecl.staticMethods) {
					registerFuncDecl(sdecl.name + "." + m.name, m);
				}
			case DFunc(fn):
				registerFuncDecl(fn.name, fn);
			case DExt(RDAttr(_, inner)):
				collectDecls(inner);
			case DExt(RDImplBlock(tName, _, methods, _)):
				for (m in methods) {
					registerFuncDecl(tName + "." + m.name, m);
				}
			case _:
		}
	}

	function extractCtorStructLitFields(
		ctor:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		sName:String
	):Null<Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>> {
		if (ctor.body == null) return null;
		for (st in ctor.body) {
			var res = findStructLitInStmt(st, sName);
			if (res != null) return res;
		}
		return null;
	}

	function findStructLitInStmt(
		st:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		sName:String
	):Null<Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>> {
		return switch (st) {
			case SReturn(e, _) if (e != null): findStructLitInExpr(e, sName);
			case SExt(RSExprTail(e)): findStructLitInExpr(e, sName);
			case _: null;
		};
	}

	function findStructLitInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		sName:String
	):Null<Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>> {
		return switch (e.kind) {
			case EExt(REStructLit(tn, fields, spread)) if ((tn == "Self" || tn == sName) && spread == null):
				var m = new Map<String, TExpr<RustStmtExt, RustExprExt, RustTyExt>>();
				for (f in fields) m.set(f.name, f.value);
				m;
			case _: null;
		};
	}

	static function isDirectParamIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, pName:String):Bool {
		return switch (e.kind) {
			case EIdent(id): id == pName;
			case EExt(REClone({kind: EIdent(id)})): id == pName;
			case _: false;
		};
	}

	function scanCtorCallsInDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(sdecl):
				if (sdecl.ctor != null && sdecl.ctor.body != null) scanStmtsForCtors(sdecl.ctor.body, sdecl.name, true);
				for (m in sdecl.methods) if (m.body != null) scanStmtsForCtors(m.body, sdecl.name, false);
				for (m in sdecl.staticMethods) if (m.body != null) scanStmtsForCtors(m.body, sdecl.name, false);
			case DFunc(fn):
				if (fn.body != null) scanStmtsForCtors(fn.body, "", false);
			case DExt(RDAttr(_, inner)):
				scanCtorCallsInDecl(inner);
			case DExt(RDImplBlock(tName, _, methods, _)):
				for (m in methods) if (m.body != null) scanStmtsForCtors(m.body, tName, m.name == "new");
			case DExt(RDTraitImpl(_, tName, _, methods)):
				for (m in methods) if (m.body != null) scanStmtsForCtors(m.body, tName, m.name == "new");
			case DExt(RDConstDecl(_, _, val, _)):
				scanExprForCtors(val, "", false);
			case DExt(RDStaticLazyLock(_, _, init, _, _)):
				scanExprForCtors(init, "", false);
			case _:
		}
	}

	function scanStmtsForCtors(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, curStruct:String, inSelfCtor:Bool = false):Void {
		for (st in stmts) scanStmtForCtors(st, curStruct, inSelfCtor);
	}

	function scanStmtForCtors(st:TStmt<RustStmtExt, RustExprExt, RustTyExt>, curStruct:String, inSelfCtor:Bool = false):Void {
		switch (st) {
			case SLocal(_, _, _, init, _): if (init != null) scanExprForCtors(init, curStruct, inSelfCtor);
			case SExpr(e, _): scanExprForCtors(e, curStruct, inSelfCtor);
			case SReturn(e, _): if (e != null) scanExprForCtors(e, curStruct, inSelfCtor);
			case SAssign(t, _, v, _): scanExprForCtors(t, curStruct, inSelfCtor); scanExprForCtors(v, curStruct, inSelfCtor);
			case SIf(c, tb, eb, _):
				scanExprForCtors(c, curStruct, inSelfCtor);
				scanStmtsForCtors(tb, curStruct, inSelfCtor);
				if (eb != null) scanStmtsForCtors(eb, curStruct, inSelfCtor);
			case SWhile(c, b, _): scanExprForCtors(c, curStruct, inSelfCtor); scanStmtsForCtors(b, curStruct, inSelfCtor);
			case SDoWhile(b, c, _): scanStmtsForCtors(b, curStruct, inSelfCtor); scanExprForCtors(c, curStruct, inSelfCtor);
			case SForIter(_, it, b, _): scanExprForCtors(it, curStruct, inSelfCtor); scanStmtsForCtors(b, curStruct, inSelfCtor);
			case SBlock(b, _): scanStmtsForCtors(b, curStruct, inSelfCtor);
			case SSwitch(subj, arms, defArm, _):
				scanExprForCtors(subj, curStruct, inSelfCtor);
				for (a in arms) {
					if (a.guard != null) scanExprForCtors(a.guard, curStruct, inSelfCtor);
					scanStmtsForCtors(a.body, curStruct, inSelfCtor);
				}
				if (defArm != null) scanStmtsForCtors(defArm, curStruct, inSelfCtor);
			case STryCatch(tb, _, _, cb, fb, _):
				scanStmtsForCtors(tb, curStruct, inSelfCtor);
				scanStmtsForCtors(cb, curStruct, inSelfCtor);
				if (fb != null) scanStmtsForCtors(fb, curStruct, inSelfCtor);
			case SExt(RSLetElse(_, init, eb)): scanExprForCtors(init, curStruct, inSelfCtor); scanStmtsForCtors(eb, curStruct, inSelfCtor);
			case SExt(RSMatchArmBlock(_, g, b)): if (g != null) scanExprForCtors(g, curStruct, inSelfCtor); scanStmtsForCtors(b, curStruct, inSelfCtor);
			case SExt(RSMutAssign(t, v)): scanExprForCtors(t, curStruct, inSelfCtor); scanExprForCtors(v, curStruct, inSelfCtor);
			case SExt(RSLoop(b)): scanStmtsForCtors(b, curStruct, inSelfCtor);
			case SExt(RSExprTail(e)): scanExprForCtors(e, curStruct, inSelfCtor);
			case SExt(RSThrowPanic(v)): scanExprForCtors(v, curStruct, inSelfCtor);
			case SExt(RSTryCatchPanic(tb, _, _, cb)): scanStmtsForCtors(tb, curStruct, inSelfCtor); scanStmtsForCtors(cb, curStruct, inSelfCtor);
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				scanStmtsForCtors(tb, curStruct, inSelfCtor);
				for (c in cs) scanStmtsForCtors(c.body, curStruct, inSelfCtor);
			case SExt(RSRecFn(_, _, _, b)): scanStmtsForCtors(b, curStruct, inSelfCtor);
			case _:
		}
	}

	function bumpCtorCount(rawName:String):Void {
		var nm = shortTypeName(rawName);
		var prev = ctorCallCounts.exists(nm) ? ctorCallCounts.get(nm) : 0;
		ctorCallCounts.set(nm, (prev == null ? 0 : prev) + 1);
	}

	function scanExprForCtors(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, curStruct:String, inSelfCtor:Bool = false):Void {
		switch (e.kind) {
			case ECall(target, args):
				var ctorCls:Null<String> = null;
				switch (target) {
					case TCTStaticMethod(cls, "new"): ctorCls = shortTypeName(cls);
					case TCTStaticMethod(cls, mn):
						var sn = shortTypeName(cls);
						if (sn == "Self" && curStruct != "") sn = curStruct;
						bumpFuncCall(sn + "." + mn);
					case TCTNew(cls, _): ctorCls = shortTypeName(cls);
					case TCTFreeFunc(fn, _):
						bumpFuncCall(fn);
					case TCTMethod(r, mn):
						var sn = structNameOfType(r.ty);
						if (sn != null) bumpFuncCall(sn + "." + mn);
						scanExprForCtors(r, curStruct, inSelfCtor);
					case TCTClosure(c): scanExprForCtors(c, curStruct, inSelfCtor);
				}
				if (ctorCls != null) {
					if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
					bumpCtorCount(ctorCls);
				}
				for (a in args) scanExprForCtors(a, curStruct, inSelfCtor);
			case EExt(REPathCall(segs, args)):
				if (segs.length >= 2 && segs[segs.length - 1] == "new") {
					var ctorCls = shortTypeName(segs[segs.length - 2]);
					if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
					bumpCtorCount(ctorCls);
				} else if (segs.length >= 2) {
					var cls = shortTypeName(segs[segs.length - 2]);
					if (cls == "Self" && curStruct != "") cls = curStruct;
					bumpFuncCall(cls + "." + segs[segs.length - 1]);
				} else if (segs.length == 1) {
					bumpFuncCall(segs[0]);
				}
				for (a in args) scanExprForCtors(a, curStruct, inSelfCtor);
			case EExt(REStructLit(tn, fields, spread)):
				var sn = shortTypeName(tn);
				if (sn == "Self" && curStruct != "") sn = curStruct;
				if (!(inSelfCtor && (tn == "Self" || sn == curStruct))) {
					bumpCtorCount(sn);
				}
				for (f in fields) scanExprForCtors(f.value, curStruct, inSelfCtor);
				if (spread != null) scanExprForCtors(spread, curStruct, inSelfCtor);
			case EBinary(_, l, r): scanExprForCtors(l, curStruct, inSelfCtor); scanExprForCtors(r, curStruct, inSelfCtor);
			case EUnary(_, inner): scanExprForCtors(inner, curStruct, inSelfCtor);
			case EField(t, _): scanExprForCtors(t, curStruct, inSelfCtor);
			case EIndex(t, idx): scanExprForCtors(t, curStruct, inSelfCtor); scanExprForCtors(idx, curStruct, inSelfCtor);
			case ECast(inner, _, _): scanExprForCtors(inner, curStruct, inSelfCtor);
			case EBlockExpr(stmts, tail): scanStmtsForCtors(stmts, curStruct, inSelfCtor); if (tail != null) scanExprForCtors(tail, curStruct, inSelfCtor);
			case ELambda(_, _, TLBBlock(b)): scanStmtsForCtors(b, curStruct, inSelfCtor);
			case ELambda(_, _, TLBExpr(bodyExpr)): scanExprForCtors(bodyExpr, curStruct, inSelfCtor);
			case ECond(c, t, el): scanExprForCtors(c, curStruct, inSelfCtor); scanExprForCtors(t, curStruct, inSelfCtor); scanExprForCtors(el, curStruct, inSelfCtor);
			case ERecordLit(_, fields): for (f in fields) scanExprForCtors(f.value, curStruct, inSelfCtor);
			case ETupleLit(es) | EArrayLit(es): for (x in es) scanExprForCtors(x, curStruct, inSelfCtor);
			case EExt(RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REStaticMutexSet(_, inner)):
				scanExprForCtors(inner, curStruct, inSelfCtor);
			case EExt(REBorrowCall(r, _)): scanExprForCtors(r, curStruct, inSelfCtor);
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b)): scanStmtsForCtors(b, curStruct, inSelfCtor);
			case EExt(REVecMacro(es) | RESliceLit(es) | REFormatMacro(_, es)): for (x in es) scanExprForCtors(x, curStruct, inSelfCtor);
			case EExt(REVecWithCapacity(cap)): scanExprForCtors(cap, curStruct, inSelfCtor);
			case EExt(REMatchArm(subj, arms)):
				scanExprForCtors(subj, curStruct, inSelfCtor);
				for (a in arms) { if (a.guard != null) scanExprForCtors(a.guard, curStruct, inSelfCtor); scanExprForCtors(a.value, curStruct, inSelfCtor); }
			case EExt(REIfExpr(c, t, el)): scanExprForCtors(c, curStruct, inSelfCtor); scanExprForCtors(t, curStruct, inSelfCtor); scanExprForCtors(el, curStruct, inSelfCtor);
			case EExt(REStructEnumMatch(subj, arms)):
				scanExprForCtors(subj, curStruct, inSelfCtor);
				for (a in arms) scanExprForCtors(a.value, curStruct, inSelfCtor);
			case EExt(REUnsafe(b) | REBlockUnit(b)): scanStmtsForCtors(b, curStruct, inSelfCtor);
			case _:
		}
	}

	function unwrapStrLit(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case ELit(TLString(s)): s;
			case ECall(TCTMethod(r, "to_string"), []):
				switch (r.kind) {
					case ELit(TLString(s)): s;
					case _: null;
				}
			case ECall(TCTStaticMethod("String", "new"), []): "";
			case EExt(REPathCall(["String", "new"], [])): "";
			case _: null;
		};
	}

	function isStaticFieldRead(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<StaticFieldInfo> {
		return switch (e.kind) {
			case EExt(REClone(inner)): isStaticFieldRead(inner);
			case EExt(RERef(false, inner)): isStaticFieldRead(inner);
			case EField(recv, fName):
				var sName = structNameOfType(recv.ty);
				if (sName == null) return null;
				var key = fieldKey(sName, fName);
				activeFields.exists(key) ? activeFields.get(key) : null;
			case _: null;
		};
	}

	function staticReadKind(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, strCands:Map<String, Bool>):Null<FieldStrKind> {
		var sf = isStaticFieldRead(e);
		if (sf != null) return sf.kind;
		return switch (e.kind) {
			case EIdent(id) | EExt(REClone({kind: EIdent(id)})) | EExt(RERef(false, {kind: EIdent(id)})):
				if (strCands.exists(id)) FSKPlain;
				else if (curFuncStaticParams.exists(id)) curFuncStaticParams.get(id);
				else null;
			case _: null;
		};
	}

	function structNameOfType(ty:Null<TType<RustTyExt>>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyExt(RTRef(_, _, inner)): structNameOfType(inner);
			case TTyExt(RTBox(inner) | RTRcRefCell(inner) | RTArcMutex(inner)): structNameOfType(inner);
			case TTyNamed(_, nm, []): shortTypeName(nm);
			case _: null;
		};
	}

	function isStaticParamPlainExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(id): curFuncStaticParams.get(id) == FSKPlain;
			case _: false;
		};
	}

	function isStaticParamOptExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(id): curFuncStaticParams.get(id) == FSKOption;
			case _: false;
		};
	}

	function isStaticPlainStrExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, ?staticLocals:Map<String, Bool>):Bool {
		if (unwrapStrLit(e) != null) return true;
		return switch (e.kind) {
			case EIdent(id) if (staticLocals != null && staticLocals.exists(id)): true;
			case EIdent(id) if (curFuncStaticParams.get(id) == FSKPlain): true;
			case EExt(REClone(inner)) | ECall(TCTMethod(inner, "clone"), []): isStaticPlainStrExpr(inner, staticLocals);
			case EExt(REIfExpr(_, t, el)): isStaticPlainStrExpr(t, staticLocals) && isStaticPlainStrExpr(el, staticLocals);
			case EExt(REMatchArm(subj, arms)):
				var optStaticSubj = isStaticOptStrExpr(subj, staticLocals);
				var ok = arms.length > 0;
				for (a in arms) {
					var armLocals = staticLocals;
					if (optStaticSubj) {
						switch (a.pat) {
							case PEnum(_, vn, [PBind(bn, _)]) if (vn == "Some" || vn == "Option::Some"):
								armLocals = new Map<String, Bool>();
								if (staticLocals != null) for (k in staticLocals.keys()) armLocals.set(k, true);
								armLocals.set(bn, true);
							case _:
						}
					}
					if (!isStaticPlainStrExpr(a.value, armLocals)) { ok = false; break; }
				}
				ok;
			case EExt(REStructEnumMatch(_, arms)):
				var ok = arms.length > 0;
				for (a in arms) {
					if (!isStaticPlainStrExpr(a.value, staticLocals)) { ok = false; break; }
				}
				ok;
			case EField(recv, fName):
				var sName = structNameOfType(recv.ty);
				if (sName == null) false;
				else {
					var info = activeFields.get(fieldKey(sName, fName));
					info != null && info.kind == FSKPlain;
				}
			case _: false;
		};
	}

	function isStaticOptStrExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, ?staticLocals:Map<String, Bool>):Bool {
		return switch (e.kind) {
			case ELit(TLNull): true;
			case EIdent("None"): true;
			case EIdent(id) if (curFuncStaticParams.get(id) == FSKOption): true;
			case EExt(REPathCall(["Option", "None"], [])) | EExt(REPathCall(["None"], [])): true;
			case ECall(TCTFreeFunc("Some", _), [a]): isStaticPlainStrExpr(a, staticLocals);
			case EExt(REPathCall(["Some"], [a])) | EExt(REPathCall(["Option", "Some"], [a])): isStaticPlainStrExpr(a, staticLocals);
			case EExt(REClone(inner)) | ECall(TCTMethod(inner, "clone"), []): isStaticOptStrExpr(inner, staticLocals);
			case EExt(REIfExpr(_, t, el)): isStaticOptStrExpr(t, staticLocals) && isStaticOptStrExpr(el, staticLocals);
			case EExt(REMatchArm(_, arms)):
				var ok = arms.length > 0;
				for (a in arms) {
					if (!isStaticOptStrExpr(a.value, staticLocals)) { ok = false; break; }
				}
				ok;
			case EExt(REStructEnumMatch(_, arms)):
				var ok = arms.length > 0;
				for (a in arms) {
					if (!isStaticOptStrExpr(a.value, staticLocals)) { ok = false; break; }
				}
				ok;
			case EField(recv, fName):
				var sName = structNameOfType(recv.ty);
				if (sName == null) false;
				else {
					var info = activeFields.get(fieldKey(sName, fName));
					info != null && info.kind == FSKOption;
				}
			case _: false;
		};
	}

	function enterFuncStaticParams(fnKey:String, params:Array<TParam<RustTyExt>>):Map<String, FieldStrKind> {
		var prev = curFuncStaticParams;
		curFuncStaticParams = new Map<String, FieldStrKind>();
		var pm = activeFuncParams.get(fnKey);
		if (pm != null && params != null) {
			for (pi in pm.keys()) {
				if (pi >= 0 && pi < params.length) {
					curFuncStaticParams.set(params[pi].name, pm.get(pi));
				}
			}
		}
		return prev;
	}

	function checkOneFuncDisqual(
		fnKey:String,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		curStruct:String,
		inCtor:Bool,
		toRemove:Map<StaticFieldKey, Bool>,
		toRemoveParams:Map<String, Bool>
	):Void {
		if (fn.body == null) return;
		var prev = enterFuncStaticParams(fnKey, fn.params);
		var prevKey = curFuncKey;
		curFuncKey = fnKey;
		curFuncParams = fn.params;
		var ls = analyzeLocalStaticStrs(fn.body, fn.params);
		checkStmtsForFieldDisqual(fn.body, curStruct, inCtor, toRemove, toRemoveParams, ls);
		curFuncStaticParams = prev;
		curFuncKey = prevKey;
		curFuncParams = null;
	}

	var curFuncKey:String = "";
	var curFuncParams:Null<Array<TParam<RustTyExt>>> = null;

	function checkDeclForFieldDisqual(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		toRemove:Map<StaticFieldKey, Bool>,
		toRemoveParams:Map<String, Bool>
	):Void {
		switch (decl) {
			case DClass(sdecl):
				if (sdecl.ctor != null) checkOneFuncDisqual("", sdecl.ctor, sdecl.name, true, toRemove, toRemoveParams);
				for (m in sdecl.methods) checkOneFuncDisqual(sdecl.name + "." + m.name, m, sdecl.name, false, toRemove, toRemoveParams);
				for (m in sdecl.staticMethods) checkOneFuncDisqual(sdecl.name + "." + m.name, m, sdecl.name, false, toRemove, toRemoveParams);
				for (f in sdecl.statics) if (f.init != null) checkExprForFieldDisqual(f.init, sdecl.name, false, true, toRemove, toRemoveParams, null);
			case DFunc(fn):
				checkOneFuncDisqual(fn.name, fn, "", false, toRemove, toRemoveParams);
			case DExt(RDAttr(_, inner)):
				checkDeclForFieldDisqual(inner, toRemove, toRemoveParams);
			case DExt(RDImplBlock(tName, _, methods, _)):
				for (m in methods) checkOneFuncDisqual(tName + "." + m.name, m, tName, false, toRemove, toRemoveParams);
			case DExt(RDTraitImpl(_, tName, _, methods)):
				for (m in methods) checkOneFuncDisqual("", m, tName, false, toRemove, toRemoveParams);
			case DExt(RDConstDecl(_, _, val, _)):
				checkExprForFieldDisqual(val, "", false, true, toRemove, toRemoveParams, null);
			case DExt(RDStaticLazyLock(_, _, init, _, _)):
				checkExprForFieldDisqual(init, "", false, true, toRemove, toRemoveParams, null);
			case _:
		}
	}

	function checkStmtsForFieldDisqual(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		curStruct:String,
		inCtor:Bool,
		toRemove:Map<StaticFieldKey, Bool>,
		toRemoveParams:Map<String, Bool>,
		?localStaticStrs:Map<String, Bool>
	):Void {
		for (st in stmts) {
			switch (st) {
				case SLocal(name, ty, _, init, _):
					if (init != null) {
						var sinkOwned = (isPlainStringTy(ty) || isOptStringTy(ty) || !isAnyStrRefOrStatic(ty) && !isOptStrRefOrStatic(ty))
							&& !(localStaticStrs != null && localStaticStrs.exists(name));
						checkExprForFieldDisqual(init, curStruct, inCtor, sinkOwned, toRemove, toRemoveParams, localStaticStrs);
					}
				case SExpr(e, _):
					checkExprForFieldDisqual(e, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
				case SReturn(e, _):
					if (e != null) checkExprForFieldDisqual(e, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
				case SAssign(t, _, v, _) | SExt(RSMutAssign(t, v)):
					switch (t.kind) {
						case EField(recv, fName):
							var sName = structNameOfType(recv.ty);
							if (sName != null) {
								var key = fieldKey(sName, fName);
								if (activeFields.exists(key)) toRemove.set(key, true);
							}
						case EIdent(id) if (curFuncStaticParams.exists(id)):
							disqualifyCurFuncParam(id, toRemoveParams);
						case _:
					}
					checkExprForFieldDisqual(t, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
					checkExprForFieldDisqual(v, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
				case SIf(c, tb, eb, _):
					checkExprForFieldDisqual(c, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
					checkStmtsForFieldDisqual(tb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
					if (eb != null) checkStmtsForFieldDisqual(eb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SWhile(c, b, _):
					checkExprForFieldDisqual(c, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
					checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SDoWhile(b, c, _):
					checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
					checkExprForFieldDisqual(c, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
				case STryCatch(tb, _, _, cb, fb, _):
					checkStmtsForFieldDisqual(tb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
					checkStmtsForFieldDisqual(cb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
					if (fb != null) checkStmtsForFieldDisqual(fb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SForIter(_, it, b, _):
					checkExprForFieldDisqual(it, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
					checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SForRange(_, start, end, _, b, _):
					checkExprForFieldDisqual(start, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
					checkExprForFieldDisqual(end, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
					checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SBlock(b, _):
					checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SSwitch(subj, arms, defArm, _):
					var subjBinds = false;
					for (a in arms) {
						if (patternHasBinding(a.pattern)) {
							subjBinds = true;
							break;
						}
					}
					checkExprForFieldDisqual(subj, curStruct, inCtor, subjBinds, toRemove, toRemoveParams, localStaticStrs);
					for (a in arms) {
						if (a.guard != null) checkExprForFieldDisqual(a.guard, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
						checkStmtsForFieldDisqual(a.body, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
					}
					if (defArm != null) checkStmtsForFieldDisqual(defArm, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SExt(RSLetElse(pat, init, eb)):
					checkExprForFieldDisqual(init, curStruct, inCtor, patternHasBinding(pat), toRemove, toRemoveParams, localStaticStrs);
					checkStmtsForFieldDisqual(eb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SExt(RSMatchArmBlock(_, g, b)):
					if (g != null) checkExprForFieldDisqual(g, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
					checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SExt(RSLoop(b)) | SExt(RSRecFn(_, _, _, b)):
					checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SExt(RSExprTail(e)):
					checkExprForFieldDisqual(e, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
				case SExt(RSThrowPanic(v)):
					checkExprForFieldDisqual(v, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
				case SExt(RSTryCatchPanic(tb, _, _, cb)):
					checkStmtsForFieldDisqual(tb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
					checkStmtsForFieldDisqual(cb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case SExt(RSTryCatchMultiPanic(tb, cs)):
					checkStmtsForFieldDisqual(tb, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
					for (c in cs) checkStmtsForFieldDisqual(c.body, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				case _:
			}
		}
	}

	function disqualifyCurFuncParam(paramName:String, toRemoveParams:Map<String, Bool>):Void {
		if (curFuncKey == "" || curFuncParams == null) return;
		for (pi in 0...curFuncParams.length) {
			if (curFuncParams[pi].name == paramName) {
				toRemoveParams.set(curFuncKey + "#" + pi, true);
			}
		}
	}

	function checkCallArgs(
		fnKey:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		isInstanceMethod:Bool,
		toRemoveParams:Map<String, Bool>,
		?localStaticStrs:Map<String, Bool>
	):Array<Bool> {
		var handled:Array<Bool> = [for (_ in 0...args.length) false];
		var pm = activeFuncParams.get(fnKey);
		if (pm == null) return handled;
		var offset = isInstanceMethod ? 1 : 0;
		for (i in 0...args.length) {
			var pi = i + offset;
			if (!pm.exists(pi)) continue;
			var kind = pm.get(pi);
			var ok = kind == FSKPlain ? isStaticPlainStrExpr(args[i], localStaticStrs) : isStaticOptStrExpr(args[i], localStaticStrs);
			if (!ok) {
				toRemoveParams.set(fnKey + "#" + pi, true);
			} else {
				handled[i] = true;
			}
		}
		return handled;
	}

	function checkCtorArgs(
		sName:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		toRemove:Map<StaticFieldKey, Bool>,
		?localStaticStrs:Map<String, Bool>
	):Array<Bool> {
		var argConsumedByStatic:Array<Bool> = [for (_ in 0...args.length) false];
		var sdecl = allStructs.get(sName);
		if (sdecl == null || sdecl.ctor == null) return argConsumedByStatic;
		for (f in sdecl.fields) {
			var key = fieldKey(sName, f.name);
			if (!activeFields.exists(key)) continue;
			var info = activeFields.get(key);
			if (info.ctorParamIdx < 0 || info.ctorParamIdx >= args.length) {
				toRemove.set(key, true);
				continue;
			}
			var a = args[info.ctorParamIdx];
			var ok = info.kind == FSKPlain ? isStaticPlainStrExpr(a, localStaticStrs) : isStaticOptStrExpr(a, localStaticStrs);
			if (!ok) {
				toRemove.set(key, true);
			} else {
				argConsumedByStatic[info.ctorParamIdx] = true;
			}
		}
		return argConsumedByStatic;
	}

	function checkExprForFieldDisqual(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		curStruct:String,
		inCtor:Bool,
		inOwnedSink:Bool,
		toRemove:Map<StaticFieldKey, Bool>,
		toRemoveParams:Map<String, Bool>,
		?localStaticStrs:Map<String, Bool>
	):Void {
		// If a promoted field or param is read directly inside an owned non-static sink, disqualify it.
		if (inOwnedSink) {
			var sf = isStaticFieldRead(e);
			if (sf != null) {
				toRemove.set(fieldKey(sf.structName, sf.fieldName), true);
			}
			switch (e.kind) {
				case EIdent(id) | EExt(REClone({kind: EIdent(id)})) | EExt(RERef(false, {kind: EIdent(id)})) if (curFuncStaticParams.exists(id)):
					disqualifyCurFuncParam(id, toRemoveParams);
				case _:
			}
		}

		switch (e.kind) {
			case ECall(target, args):
				var ctorCls:Null<String> = null;
				var fnKey:Null<String> = null;
				var isInst = false;
				switch (target) {
					case TCTStaticMethod(cls, "new"): ctorCls = shortTypeName(cls);
					case TCTStaticMethod(cls, mn):
						var sn = shortTypeName(cls);
						if (sn == "Self" && curStruct != "") sn = curStruct;
						fnKey = sn + "." + mn;
					case TCTNew(cls, _): ctorCls = shortTypeName(cls);
					case TCTFreeFunc(fn, _): fnKey = fn;
					case TCTMethod(r, mName):
						if (strMutatingMethods.exists(mName)) {
							var sfMut = isStaticFieldRead(r);
							if (sfMut != null) toRemove.set(fieldKey(sfMut.structName, sfMut.fieldName), true);
							switch (r.kind) {
								case EIdent(id) if (curFuncStaticParams.exists(id)):
									disqualifyCurFuncParam(id, toRemoveParams);
								case _:
							}
						}
						var recvSafe = readOnlyStrMethods.exists(mName) || mName == "clone" || mName == "is_some" || mName == "is_none";
						checkExprForFieldDisqual(r, curStruct, inCtor, !recvSafe, toRemove, toRemoveParams, localStaticStrs);
						var sn = structNameOfType(r.ty);
						if (sn != null) {
							fnKey = sn + "." + mName;
							isInst = true;
						} else {
							var suffix = "." + mName;
							for (fk in activeFuncParams.keys()) {
								if (fk.length > suffix.length && fk.substr(fk.length - suffix.length) == suffix) {
									var pm = activeFuncParams.get(fk);
									if (pm != null) {
										for (pi in pm.keys()) {
											toRemoveParams.set(fk + "#" + pi, true);
										}
									}
								}
							}
						}
					case TCTClosure(c):
						checkExprForFieldDisqual(c, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
				}
				if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
				if (ctorCls != null && allStructs.exists(ctorCls)) {
					var handled = checkCtorArgs(ctorCls, args, toRemove, localStaticStrs);
					for (i in 0...args.length) {
						if (!handled[i]) checkExprForFieldDisqual(args[i], curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
					}
				} else if (fnKey != null && activeFuncParams.exists(fnKey)) {
					var handled = checkCallArgs(fnKey, args, isInst, toRemoveParams, localStaticStrs);
					for (i in 0...args.length) {
						if (!handled[i]) checkExprForFieldDisqual(args[i], curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
					}
				} else {
					for (a in args) {
						checkExprForFieldDisqual(a, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
					}
				}
			case EExt(REPathCall(segs, args)):
				var ctorCls:Null<String> = null;
				var fnKey:Null<String> = null;
				if (segs.length >= 2 && segs[segs.length - 1] == "new") {
					ctorCls = shortTypeName(segs[segs.length - 2]);
				} else if (segs.length >= 2) {
					var cls = shortTypeName(segs[segs.length - 2]);
					if (cls == "Self" && curStruct != "") cls = curStruct;
					fnKey = cls + "." + segs[segs.length - 1];
				} else if (segs.length == 1) {
					fnKey = segs[0];
				}
				if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
				if (ctorCls != null && allStructs.exists(ctorCls)) {
					var handled = checkCtorArgs(ctorCls, args, toRemove, localStaticStrs);
					for (i in 0...args.length) {
						if (!handled[i]) checkExprForFieldDisqual(args[i], curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
					}
				} else if (fnKey != null && activeFuncParams.exists(fnKey)) {
					var handled = checkCallArgs(fnKey, args, false, toRemoveParams, localStaticStrs);
					for (i in 0...args.length) {
						if (!handled[i]) checkExprForFieldDisqual(args[i], curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
					}
				} else {
					for (a in args) {
						checkExprForFieldDisqual(a, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
					}
				}
			case EExt(REStructLit(tn, fields, spread)):
				var sn = (tn == "Self" && curStruct != "") ? curStruct : shortTypeName(tn);
				for (f in fields) {
					var key = fieldKey(sn, f.name);
					if (activeFields.exists(key)) {
						var info = activeFields.get(key);
						var matchesCtorParam = false;
						if (inCtor && sn == curStruct) {
							var sdecl = allStructs.get(sn);
							if (sdecl != null && sdecl.ctor != null && info.ctorParamIdx >= 0 && info.ctorParamIdx < sdecl.ctor.params.length) {
								var pName = sdecl.ctor.params[info.ctorParamIdx].name;
								matchesCtorParam = switch (f.value.kind) {
									case EIdent(id): id == pName;
									case _: false;
								};
							}
						}
						if (matchesCtorParam) {
							// Direct pass-through of tracked ctor param in S::new; allowed.
							continue;
						}
						var ok = info.kind == FSKPlain ? isStaticPlainStrExpr(f.value, localStaticStrs) : isStaticOptStrExpr(f.value, localStaticStrs);
						if (!ok) toRemove.set(key, true);
					} else {
						checkExprForFieldDisqual(f.value, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
					}
				}
				if (spread != null) checkExprForFieldDisqual(spread, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case EBinary(op, l, r):
				var isCmp = (op == TBEq || op == TBNotEq || op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq);
				if (isCmp) {
					var lf = isStaticFieldRead(l);
					var rf = isStaticFieldRead(r);
					if (lf != null) {
						var ok = lf.kind == FSKPlain ? isStaticPlainStrExpr(r, localStaticStrs) : isStaticOptStrExpr(r, localStaticStrs);
						if (!ok) toRemove.set(fieldKey(lf.structName, lf.fieldName), true);
					}
					if (rf != null) {
						var ok = rf.kind == FSKPlain ? isStaticPlainStrExpr(l, localStaticStrs) : isStaticOptStrExpr(l, localStaticStrs);
						if (!ok) toRemove.set(fieldKey(rf.structName, rf.fieldName), true);
					}
					var lp:Null<FieldStrKind> = switch (l.kind) { case EIdent(id) if (curFuncStaticParams.exists(id)): curFuncStaticParams.get(id); case _: null; };
					var rp:Null<FieldStrKind> = switch (r.kind) { case EIdent(id) if (curFuncStaticParams.exists(id)): curFuncStaticParams.get(id); case _: null; };
					if (lp != null) {
						var ok = lp == FSKPlain ? isStaticPlainStrExpr(r, localStaticStrs) : isStaticOptStrExpr(r, localStaticStrs);
						if (!ok) switch (l.kind) { case EIdent(id): disqualifyCurFuncParam(id, toRemoveParams); case _: }
					}
					if (rp != null) {
						var ok = rp == FSKPlain ? isStaticPlainStrExpr(l, localStaticStrs) : isStaticOptStrExpr(l, localStaticStrs);
						if (!ok) switch (r.kind) { case EIdent(id): disqualifyCurFuncParam(id, toRemoveParams); case _: }
					}
				}
				checkExprForFieldDisqual(l, curStruct, inCtor, !isCmp, toRemove, toRemoveParams, localStaticStrs);
				checkExprForFieldDisqual(r, curStruct, inCtor, !isCmp, toRemove, toRemoveParams, localStaticStrs);
			case EUnary(_, inner):
				checkExprForFieldDisqual(inner, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case EExt(RERef(true, inner)):
				var sf = isStaticFieldRead(inner);
				if (sf != null) toRemove.set(fieldKey(sf.structName, sf.fieldName), true);
				switch (inner.kind) {
					case EIdent(id) if (curFuncStaticParams.exists(id)):
						disqualifyCurFuncParam(id, toRemoveParams);
					case _:
				}
				checkExprForFieldDisqual(inner, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case EExt(RERef(false, inner)):
				checkExprForFieldDisqual(inner, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REClone(inner)):
				checkExprForFieldDisqual(inner, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REFormatMacro(_, args)):
				for (a in args) checkExprForFieldDisqual(a, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REIfExpr(c, t, el)):
				checkExprForFieldDisqual(c, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
				checkExprForFieldDisqual(t, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
				checkExprForFieldDisqual(el, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REMatchArm(subj, arms)):
				var subjBinds = false;
				for (a in arms) {
					if (patternHasBinding(a.pat)) {
						subjBinds = true;
						break;
					}
				}
				var subjIsStaticOpt = switch (subj.kind) {
					case EIdent(id) if (curFuncStaticParams.get(id) == FSKOption): true;
					case _: false;
				};
				if (!(subjIsStaticOpt && inOwnedSink)) {
					checkExprForFieldDisqual(subj, curStruct, inCtor, subjBinds && !subjIsStaticOpt, toRemove, toRemoveParams, localStaticStrs);
				} else {
					disqualifyCurFuncParam(switch (subj.kind) { case EIdent(id): id; case _: ""; }, toRemoveParams);
				}
				for (a in arms) {
					if (a.guard != null) checkExprForFieldDisqual(a.guard, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
					checkExprForFieldDisqual(a.value, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				checkExprForFieldDisqual(subj, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
				for (a in arms) checkExprForFieldDisqual(a.value, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REVecMacro(es) | RESliceLit(es)):
				for (x in es) checkExprForFieldDisqual(x, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
			case EBlockExpr(stmts, tail):
				checkStmtsForFieldDisqual(stmts, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
				if (tail != null) checkExprForFieldDisqual(tail, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
			case ETupleLit(es) | EArrayLit(es):
				for (x in es) checkExprForFieldDisqual(x, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
			case EIndex(t, idx):
				checkExprForFieldDisqual(t, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
				checkExprForFieldDisqual(idx, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case EField(t, _):
				checkExprForFieldDisqual(t, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REDeref(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REStaticMutexSet(_, inner)):
				checkExprForFieldDisqual(inner, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REBorrowCall(r, _)):
				checkExprForFieldDisqual(r, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b)) | ELambda(_, _, TLBBlock(b)):
				checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
			case ELambda(_, _, TLBExpr(bodyExpr)):
				checkExprForFieldDisqual(bodyExpr, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
			case ECond(c, t, el):
				checkExprForFieldDisqual(c, curStruct, inCtor, false, toRemove, toRemoveParams, localStaticStrs);
				checkExprForFieldDisqual(t, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
				checkExprForFieldDisqual(el, curStruct, inCtor, inOwnedSink, toRemove, toRemoveParams, localStaticStrs);
			case ERecordLit(_, fields):
				for (f in fields) checkExprForFieldDisqual(f.value, curStruct, inCtor, true, toRemove, toRemoveParams, localStaticStrs);
			case EExt(REUnsafe(b) | REBlockUnit(b)):
				checkStmtsForFieldDisqual(b, curStruct, inCtor, toRemove, toRemoveParams, localStaticStrs);
			case _:
		}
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
			case DClass(sdecl):
				var newFields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var promotedParams = new Map<String, FieldStrKind>();
				for (f in sdecl.fields) {
					var key = fieldKey(sdecl.name, f.name);
					if (activeFields.exists(key)) {
						var info = activeFields.get(key);
						promotedParams.set(f.name, info.kind);
						newFields.push({
							name: f.name,
							ty: info.kind == FSKPlain ? staticStrType() : staticOptStrType(),
							visibility: f.visibility,
							mutability: f.mutability,
							isStatic: f.isStatic,
							init: f.init,
							span: f.span
						});
					} else {
						newFields.push(f);
					}
				}
				var newCtor:Null<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = null;
				if (sdecl.ctor != null) {
					var c = sdecl.ctor;
					var newParams:Array<TParam<RustTyExt>> = [];
					for (p in c.params) {
						if (promotedParams.exists(p.name)) {
							var pk = promotedParams.get(p.name);
							newParams.push({
								name: p.name,
								label: p.label,
								ty: pk == FSKPlain ? staticStrType() : staticOptStrType(),
								isMutable: p.isMutable,
								isOptional: p.isOptional,
								isInout: p.isInout,
								span: p.span,
								defaultExpr: p.defaultExpr
							});
						} else {
							newParams.push(p);
						}
					}
					var cBody = c.body == null ? null : rewriteFuncBody(c.body, newParams, sdecl.name, true);
					newCtor = {
						name: c.name,
						visibility: c.visibility,
						typeParams: c.typeParams,
						params: newParams,
						retType: c.retType,
						body: cBody,
						isStatic: c.isStatic,
						isAsync: c.isAsync,
						isOverride: c.isOverride,
						span: c.span
					};
				}
				var newMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.methods) {
					newMethods.push(rewriteFunc(m, sdecl.name, sdecl.name + "." + m.name));
				}
				var newStaticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.staticMethods) {
					newStaticMethods.push(rewriteFunc(m, sdecl.name, sdecl.name + "." + m.name));
				}
				var newStatics:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var emptyStr = new Map<String, Bool>();
				var emptyVec = new Map<String, Bool>();
				for (f in sdecl.statics) {
					newStatics.push({
						name: f.name,
						ty: f.ty,
						visibility: f.visibility,
						mutability: f.mutability,
						isStatic: f.isStatic,
						init: f.init == null ? null : rewriteExpr(f.init, emptyStr, emptyVec, sdecl.name, false),
						span: f.span
					});
				}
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
					ctor: newCtor,
					fields: newFields,
					methods: newMethods,
					statics: newStatics,
					staticMethods: newStaticMethods,
					span: sdecl.span
				});
			case DFunc(fn):
				DFunc(rewriteFunc(fn, "", fn.name));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner)));
			case DExt(RDImplBlock(tn, tps, methods, consts)):
				var nm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) nm.push(rewriteFunc(m, tn, tn + "." + m.name));
				var nc:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var emptyStr = new Map<String, Bool>();
				var emptyVec = new Map<String, Bool>();
				for (f in consts) {
					nc.push({
						name: f.name,
						ty: f.ty,
						visibility: f.visibility,
						mutability: f.mutability,
						isStatic: f.isStatic,
						init: f.init == null ? null : rewriteExpr(f.init, emptyStr, emptyVec, tn, false),
						span: f.span
					});
				}
				DExt(RDImplBlock(tn, tps, nm, nc));
			case DExt(RDTraitImpl(tr, tn, tps, methods)):
				var nm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) nm.push(rewriteFunc(m, tn, ""));
				DExt(RDTraitImpl(tr, tn, tps, nm));
			case DExt(RDConstDecl(nm, ty, val, vis)):
				DExt(RDConstDecl(nm, ty, rewriteExpr(val, new Map(), new Map(), "", false), vis));
			case DExt(RDStaticLazyLock(nm, ty, init, mode, hThreads)):
				DExt(RDStaticLazyLock(nm, ty, rewriteExpr(init, new Map(), new Map(), "", false), mode, hThreads));
			case _: decl;
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		curStruct:String,
		fnKey:String
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var pm = fnKey != "" ? activeFuncParams.get(fnKey) : null;
		var newParams:Array<TParam<RustTyExt>> = fn.params;
		if (pm != null) {
			newParams = [];
			for (pi in 0...fn.params.length) {
				var p = fn.params[pi];
				if (pm.exists(pi)) {
					var pk = pm.get(pi);
					newParams.push({
						name: p.name,
						label: p.label,
						ty: pk == FSKPlain ? staticStrType() : staticOptStrType(),
						isMutable: p.isMutable,
						isOptional: p.isOptional,
						isInout: p.isInout,
						span: p.span,
						defaultExpr: p.defaultExpr
					});
				} else {
					newParams.push(p);
				}
			}
		}
		var prev = enterFuncStaticParams(fnKey, newParams);
		var body = fn.body == null ? null : rewriteFuncBody(fn.body, newParams, curStruct, false);
		curFuncStaticParams = prev;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: newParams,
			retType: fn.retType,
			body: body,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function analyzeLocalStaticStrs(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		params:Array<TParam<RustTyExt>>
	):Map<String, Bool> {
		var localStrCands = new Map<String, Bool>();
		var localVecCands = new Map<String, Bool>();
		var seenAny = new Map<String, Int>();
		collectLocalCandidates(body, params, localStrCands, localVecCands, seenAny);
		var vecRefAliases = new Map<String, String>();
		collectVecRefAliases(body, seenAny, localVecCands, vecRefAliases);
		runLocalDisqualFixedPoint(body, localStrCands, localVecCands, vecRefAliases);
		return localStrCands;
	}

	function runLocalDisqualFixedPoint(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		localStrCands:Map<String, Bool>,
		localVecCands:Map<String, Bool>,
		vecRefAliases:Map<String, String>
	):Void {
		if (!localStrCands.keys().hasNext() && !localVecCands.keys().hasNext()) return;
		var maxIters = 0;
		for (_ in localStrCands.keys()) maxIters++;
		for (_ in localVecCands.keys()) maxIters++;
		for (_ in vecRefAliases.keys()) maxIters++;
		var iter = 0;
		while (iter <= maxIters) {
			var before = 0;
			for (_ in localStrCands.keys()) before++;
			for (_ in localVecCands.keys()) before++;
			for (_ in vecRefAliases.keys()) before++;
			disqualifyLocalsInStmts(body, localStrCands, localVecCands, vecRefAliases);
			var deadAliases:Array<String> = [];
			for (a in vecRefAliases.keys()) {
				var tgt = vecRefAliases.get(a);
				if (tgt == null || !localVecCands.exists(tgt)) deadAliases.push(a);
			}
			for (a in deadAliases) vecRefAliases.remove(a);
			var after = 0;
			for (_ in localStrCands.keys()) after++;
			for (_ in localVecCands.keys()) after++;
			for (_ in vecRefAliases.keys()) after++;
			if (after == before || after == 0) break;
			iter++;
		}
	}

	function rewriteFuncBody(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		params:Array<TParam<RustTyExt>>,
		curStruct:String,
		inCtor:Bool
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		// Analyze local static String & Vec<String> variables inside this function.
		var localStrCands = new Map<String, Bool>();
		var localVecCands = new Map<String, Bool>();
		var seenAny = new Map<String, Int>();
		collectLocalCandidates(body, params, localStrCands, localVecCands, seenAny);
		var vecRefAliases = new Map<String, String>();
		collectVecRefAliases(body, seenAny, localVecCands, vecRefAliases);
		// Disqualify locals that receive dynamic values or escape to owned String/Vec<String> sinks.
		runLocalDisqualFixedPoint(body, localStrCands, localVecCands, vecRefAliases);
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (st in body) {
			out.push(rewriteStmt(st, localStrCands, localVecCands, vecRefAliases, curStruct, inCtor));
		}
		return out;
	}

	static function isRefVecStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(false, _, inner)): isVecStringTy(inner);
			case _: false;
		};
	}

	function collectVecRefAliases(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		seenAny:Map<String, Int>,
		vecCands:Map<String, Bool>,
		vecRefAliases:Map<String, String>
	):Void {
		for (st in stmts) {
			switch (st) {
				case SLocal(name, ty, mut, init, _):
					var isImm = (mut == TMLet || mut == TMConst || mut == TMFinal);
					if (isImm && init != null && isRefVecStringTy(ty) && !vecCands.exists(name)) {
						switch (init.kind) {
							case EExt(RERef(false, {kind: EIdent(tgt)})) if (vecCands.exists(tgt)):
								vecRefAliases.set(name, tgt);
							case _:
						}
					}
				case SIf(_, tb, eb, _):
					collectVecRefAliases(tb, seenAny, vecCands, vecRefAliases);
					if (eb != null) collectVecRefAliases(eb, seenAny, vecCands, vecRefAliases);
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _) | SBlock(b, _) | SExt(RSLoop(b)):
					collectVecRefAliases(b, seenAny, vecCands, vecRefAliases);
				case SSwitch(_, arms, defArm, _):
					for (a in arms) collectVecRefAliases(a.body, seenAny, vecCands, vecRefAliases);
					if (defArm != null) collectVecRefAliases(defArm, seenAny, vecCands, vecRefAliases);
				case STryCatch(tb, _, _, cb, fb, _):
					collectVecRefAliases(tb, seenAny, vecCands, vecRefAliases);
					collectVecRefAliases(cb, seenAny, vecCands, vecRefAliases);
					if (fb != null) collectVecRefAliases(fb, seenAny, vecCands, vecRefAliases);
				case SExt(RSLetElse(_, _, eb)):
					collectVecRefAliases(eb, seenAny, vecCands, vecRefAliases);
				case SExt(RSMatchArmBlock(_, _, b)):
					collectVecRefAliases(b, seenAny, vecCands, vecRefAliases);
				case _:
			}
		}
	}

	function collectLocalCandidates(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		params:Array<TParam<RustTyExt>>,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		seenAny:Map<String, Int>
	):Void {
		if (params != null) {
			for (p in params) bumpSeen(seenAny, p.name);
		}
		scanLocalDecls(stmts, strCands, vecCands, seenAny);
		// Drop shadowed duplicate names to stay 100% sound.
		for (k in seenAny.keys()) {
			if (seenAny.get(k) > 1) {
				strCands.remove(k);
				vecCands.remove(k);
			}
		}
	}

	static function bumpSeen(seenAny:Map<String, Int>, name:String):Void {
		if (name == null || name == "" || name == "_") return;
		var prev = seenAny.exists(name) ? seenAny.get(name) : 0;
		seenAny.set(name, (prev == null ? 0 : prev) + 1);
	}

	static function patternHasBinding(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (pat) {
			case PBind(name, _): name != null && name != "" && name != "_";
			case PEnum(_, _, args):
				var found = false;
				for (a in args) if (patternHasBinding(a)) { found = true; break; }
				found;
			case PRecord(fields):
				var found = false;
				for (f in fields) if (patternHasBinding(f.pattern)) { found = true; break; }
				found;
			case POr(patterns):
				var found = false;
				for (p in patterns) if (patternHasBinding(p)) { found = true; break; }
				found;
			case PWildcard | PLit(_): false;
		};
	}

	function collectPatternBindings(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		seenAny:Map<String, Int>
	):Void {
		switch (pat) {
			case PBind(name, _):
				bumpSeen(seenAny, name);
			case PEnum(_, _, args):
				for (a in args) collectPatternBindings(a, seenAny);
			case PRecord(fields):
				for (f in fields) collectPatternBindings(f.pattern, seenAny);
			case POr(patterns):
				if (patterns.length > 0) collectPatternBindings(patterns[0], seenAny);
			case PWildcard | PLit(_):
		}
	}

	function scanLocalDecls(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		seenAny:Map<String, Int>
	):Void {
		for (st in stmts) {
			switch (st) {
				case SLocal(name, ty, _, init, _):
					bumpSeen(seenAny, name);
					if (init != null && isPlainStringTy(ty)) {
						if (isStaticPlainStrExpr(init)) {
							strCands.set(name, true);
						}
					} else if (init != null && isVecStringTy(ty)) {
						if (isEmptyOrStaticVecInit(init)) {
							vecCands.set(name, true);
						}
					}
					if (init != null) scanExprForDecls(init, strCands, vecCands, seenAny);
				case SExpr(e, _) | SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
					scanExprForDecls(e, strCands, vecCands, seenAny);
				case SReturn(e, _):
					if (e != null) scanExprForDecls(e, strCands, vecCands, seenAny);
				case SAssign(t, _, v, _) | SExt(RSMutAssign(t, v)):
					scanExprForDecls(t, strCands, vecCands, seenAny);
					scanExprForDecls(v, strCands, vecCands, seenAny);
				case SIf(c, tb, eb, _):
					scanExprForDecls(c, strCands, vecCands, seenAny);
					scanLocalDecls(tb, strCands, vecCands, seenAny);
					if (eb != null) scanLocalDecls(eb, strCands, vecCands, seenAny);
				case SWhile(c, b, _):
					scanExprForDecls(c, strCands, vecCands, seenAny);
					scanLocalDecls(b, strCands, vecCands, seenAny);
				case SDoWhile(b, c, _):
					scanLocalDecls(b, strCands, vecCands, seenAny);
					scanExprForDecls(c, strCands, vecCands, seenAny);
				case SForIter(itemName, iter, b, _):
					bumpSeen(seenAny, itemName);
					scanExprForDecls(iter, strCands, vecCands, seenAny);
					scanLocalDecls(b, strCands, vecCands, seenAny);
				case SForRange(itemName, start, end, _, b, _):
					bumpSeen(seenAny, itemName);
					scanExprForDecls(start, strCands, vecCands, seenAny);
					scanExprForDecls(end, strCands, vecCands, seenAny);
					scanLocalDecls(b, strCands, vecCands, seenAny);
				case SBlock(b, _):
					scanLocalDecls(b, strCands, vecCands, seenAny);
				case STryCatch(tb, errName, _, cb, fb, _):
					bumpSeen(seenAny, errName);
					scanLocalDecls(tb, strCands, vecCands, seenAny);
					scanLocalDecls(cb, strCands, vecCands, seenAny);
					if (fb != null) scanLocalDecls(fb, strCands, vecCands, seenAny);
				case SSwitch(subj, arms, defArm, _):
					scanExprForDecls(subj, strCands, vecCands, seenAny);
					for (a in arms) {
						collectPatternBindings(a.pattern, seenAny);
						if (a.guard != null) scanExprForDecls(a.guard, strCands, vecCands, seenAny);
						scanLocalDecls(a.body, strCands, vecCands, seenAny);
					}
					if (defArm != null) scanLocalDecls(defArm, strCands, vecCands, seenAny);
				case SExt(RSLoop(b)):
					scanLocalDecls(b, strCands, vecCands, seenAny);
				case SExt(RSLetElse(pat, init, b)):
					collectPatternBindings(pat, seenAny);
					scanExprForDecls(init, strCands, vecCands, seenAny);
					scanLocalDecls(b, strCands, vecCands, seenAny);
				case SExt(RSMatchArmBlock(pat, g, b)):
					collectPatternBindings(pat, seenAny);
					if (g != null) scanExprForDecls(g, strCands, vecCands, seenAny);
					scanLocalDecls(b, strCands, vecCands, seenAny);
				case SExt(RSRecFn(fnName, fnParams, _, b)):
					bumpSeen(seenAny, fnName);
					for (p in fnParams) bumpSeen(seenAny, p.name);
					scanLocalDecls(b, strCands, vecCands, seenAny);
				case SExt(RSTryCatchPanic(tb, errName, _, cb)):
					bumpSeen(seenAny, errName);
					scanLocalDecls(tb, strCands, vecCands, seenAny);
					scanLocalDecls(cb, strCands, vecCands, seenAny);
				case SExt(RSTryCatchMultiPanic(tb, cs)):
					scanLocalDecls(tb, strCands, vecCands, seenAny);
					for (c in cs) {
						bumpSeen(seenAny, c.errName);
						scanLocalDecls(c.body, strCands, vecCands, seenAny);
					}
				case _:
			}
		}
	}

	function scanExprForDecls(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		seenAny:Map<String, Int>
	):Void {
		switch (e.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(r, _): scanExprForDecls(r, strCands, vecCands, seenAny);
					case TCTClosure(c): scanExprForDecls(c, strCands, vecCands, seenAny);
					case _:
				}
				for (a in args) scanExprForDecls(a, strCands, vecCands, seenAny);
			case EBinary(_, l, r):
				scanExprForDecls(l, strCands, vecCands, seenAny);
				scanExprForDecls(r, strCands, vecCands, seenAny);
			case EUnary(_, inner):
				scanExprForDecls(inner, strCands, vecCands, seenAny);
			case EField(t, _):
				scanExprForDecls(t, strCands, vecCands, seenAny);
			case EIndex(t, idx):
				scanExprForDecls(t, strCands, vecCands, seenAny);
				scanExprForDecls(idx, strCands, vecCands, seenAny);
			case ECast(inner, _, _):
				scanExprForDecls(inner, strCands, vecCands, seenAny);
			case ECond(c, t, el):
				scanExprForDecls(c, strCands, vecCands, seenAny);
				scanExprForDecls(t, strCands, vecCands, seenAny);
				scanExprForDecls(el, strCands, vecCands, seenAny);
			case ERecordLit(_, fields):
				for (f in fields) scanExprForDecls(f.value, strCands, vecCands, seenAny);
			case ETupleLit(es) | EArrayLit(es):
				for (x in es) scanExprForDecls(x, strCands, vecCands, seenAny);
			case EBlockExpr(stmts, tail):
				scanLocalDecls(stmts, strCands, vecCands, seenAny);
				if (tail != null) scanExprForDecls(tail, strCands, vecCands, seenAny);
			case ELambda(params, _, body):
				for (p in params) bumpSeen(seenAny, p.name);
				switch (body) {
					case TLBBlock(b): scanLocalDecls(b, strCands, vecCands, seenAny);
					case TLBExpr(be): scanExprForDecls(be, strCands, vecCands, seenAny);
				}
			case EExt(REMoveClosure(params, _, b) | REBorrowClosure(params, _, b)):
				for (p in params) bumpSeen(seenAny, p.name);
				scanLocalDecls(b, strCands, vecCands, seenAny);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) scanExprForDecls(a, strCands, vecCands, seenAny);
			case EExt(REVecWithCapacity(cap)):
				scanExprForDecls(cap, strCands, vecCands, seenAny);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) scanExprForDecls(f.value, strCands, vecCands, seenAny);
				if (spread != null) scanExprForDecls(spread, strCands, vecCands, seenAny);
			case EExt(RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REStaticMutexSet(_, inner)):
				scanExprForDecls(inner, strCands, vecCands, seenAny);
			case EExt(REBorrowCall(r, _)):
				scanExprForDecls(r, strCands, vecCands, seenAny);
			case EExt(REMatchArm(subj, arms)):
				scanExprForDecls(subj, strCands, vecCands, seenAny);
				for (a in arms) {
					collectPatternBindings(a.pat, seenAny);
					if (a.guard != null) scanExprForDecls(a.guard, strCands, vecCands, seenAny);
					scanExprForDecls(a.value, strCands, vecCands, seenAny);
				}
			case EExt(REIfExpr(c, t, el)):
				scanExprForDecls(c, strCands, vecCands, seenAny);
				scanExprForDecls(t, strCands, vecCands, seenAny);
				scanExprForDecls(el, strCands, vecCands, seenAny);
			case EExt(REStructEnumMatch(subj, arms)):
				scanExprForDecls(subj, strCands, vecCands, seenAny);
				for (a in arms) scanExprForDecls(a.value, strCands, vecCands, seenAny);
			case EExt(REUnsafe(b) | REBlockUnit(b)):
				scanLocalDecls(b, strCands, vecCands, seenAny);
			case _:
		}
	}

	function isEmptyOrStaticVecInit(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EArrayLit(es) | EExt(REVecMacro(es)):
				for (x in es) if (!isStaticPlainStrExpr(x)) return false;
				true;
			case EExt(REVecWithCapacity(_)): true;
			case _: false;
		};
	}

	static function dropVecAlias(id:String, vecCands:Map<String, Bool>, vecRefAliases:Map<String, String>):Void {
		if (vecRefAliases.exists(id)) {
			var tgt = vecRefAliases.get(id);
			if (tgt != null) vecCands.remove(tgt);
			vecRefAliases.remove(id);
		}
	}

	function disqualifyLocalsInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		vecRefAliases:Map<String, String>
	):Void {
		for (st in stmts) {
			switch (st) {
				case SLocal(name, ty, _, init, _):
					if (init != null) {
						var isTrackedAlias = vecRefAliases.exists(name) && (switch (init.kind) {
							case EExt(RERef(false, {kind: EIdent(id)})): vecRefAliases.get(name) == id && vecCands.exists(id);
							case _: false;
						});
						if (!isTrackedAlias) {
							switch (init.kind) {
								case EExt(RERef(false, {kind: EIdent(id)})) if (vecCands.exists(id)):
									vecCands.remove(id);
								case _:
							}
							disqualifyLocalsInExpr(init, strCands, vecCands, vecRefAliases, true);
						}
					}
				case SExpr(e, _):
					disqualifyLocalsInExpr(e, strCands, vecCands, vecRefAliases, false);
				case SReturn(e, _):
					if (e != null) disqualifyLocalsInExpr(e, strCands, vecCands, vecRefAliases, true);
				case SAssign(t, op, v, _):
					switch (t.kind) {
						case EIdent(id) if (strCands.exists(id)):
							if (op != null || !isStaticPlainStrExpr(v, strCands)) strCands.remove(id);
							else disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, false);
						case EIdent(id) if (vecCands.exists(id)):
							vecCands.remove(id);
							disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, true);
						case EIdent(id) if (vecRefAliases.exists(id)):
							dropVecAlias(id, vecCands, vecRefAliases);
							disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, true);
						case _:
							disqualifyLocalsInExpr(t, strCands, vecCands, vecRefAliases, false);
							disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, true);
					}
				case SExt(RSMutAssign(t, v)):
					switch (t.kind) {
						case EIdent(id) if (strCands.exists(id)):
							if (!isStaticPlainStrExpr(v, strCands)) strCands.remove(id);
							else disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, false);
						case EIdent(id) if (vecCands.exists(id)):
							vecCands.remove(id);
							disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, true);
						case EIdent(id) if (vecRefAliases.exists(id)):
							dropVecAlias(id, vecCands, vecRefAliases);
							disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, true);
						case _:
							disqualifyLocalsInExpr(t, strCands, vecCands, vecRefAliases, false);
							disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, true);
					}
				case SIf(c, tb, eb, _):
					disqualifyLocalsInExpr(c, strCands, vecCands, vecRefAliases, false);
					disqualifyLocalsInStmts(tb, strCands, vecCands, vecRefAliases);
					if (eb != null) disqualifyLocalsInStmts(eb, strCands, vecCands, vecRefAliases);
				case SWhile(c, b, _):
					disqualifyLocalsInExpr(c, strCands, vecCands, vecRefAliases, false);
					disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
				case SDoWhile(b, c, _):
					disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
					disqualifyLocalsInExpr(c, strCands, vecCands, vecRefAliases, false);
				case STryCatch(tb, _, _, cb, fb, _):
					disqualifyLocalsInStmts(tb, strCands, vecCands, vecRefAliases);
					disqualifyLocalsInStmts(cb, strCands, vecCands, vecRefAliases);
					if (fb != null) disqualifyLocalsInStmts(fb, strCands, vecCands, vecRefAliases);
				case SForIter(_, it, b, _):
					disqualifyLocalsInExpr(it, strCands, vecCands, vecRefAliases, false);
					disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
				case SForRange(_, start, end, _, b, _):
					disqualifyLocalsInExpr(start, strCands, vecCands, vecRefAliases, false);
					disqualifyLocalsInExpr(end, strCands, vecCands, vecRefAliases, false);
					disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
				case SBlock(b, _):
					disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
				case SSwitch(subj, arms, defArm, _):
					disqualifyLocalsInExpr(subj, strCands, vecCands, vecRefAliases, false);
					for (a in arms) {
						if (a.guard != null) disqualifyLocalsInExpr(a.guard, strCands, vecCands, vecRefAliases, false);
						disqualifyLocalsInStmts(a.body, strCands, vecCands, vecRefAliases);
					}
					if (defArm != null) disqualifyLocalsInStmts(defArm, strCands, vecCands, vecRefAliases);
				case SExt(RSLetElse(_, init, eb)):
					disqualifyLocalsInExpr(init, strCands, vecCands, vecRefAliases, false);
					disqualifyLocalsInStmts(eb, strCands, vecCands, vecRefAliases);
				case SExt(RSMatchArmBlock(_, g, b)):
					if (g != null) disqualifyLocalsInExpr(g, strCands, vecCands, vecRefAliases, false);
					disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
				case SExt(RSLoop(b)):
					disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
				case SExt(RSExprTail(e)):
					disqualifyLocalsInExpr(e, strCands, vecCands, vecRefAliases, true);
				case SExt(RSThrowPanic(v)):
					disqualifyLocalsInExpr(v, strCands, vecCands, vecRefAliases, true);
				case SExt(RSTryCatchPanic(tb, _, _, cb)):
					disqualifyLocalsInStmts(tb, strCands, vecCands, vecRefAliases);
					disqualifyLocalsInStmts(cb, strCands, vecCands, vecRefAliases);
				case SExt(RSTryCatchMultiPanic(tb, cs)):
					disqualifyLocalsInStmts(tb, strCands, vecCands, vecRefAliases);
					for (c in cs) disqualifyLocalsInStmts(c.body, strCands, vecCands, vecRefAliases);
				case SExt(RSRecFn(_, _, _, b)):
					disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
				case _:
			}
		}
	}

	function disqualifyLocalsInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		vecRefAliases:Map<String, String>,
		inOwnedSink:Bool
	):Void {
		if (inOwnedSink) {
			switch (e.kind) {
				case EIdent(id):
					strCands.remove(id);
					vecCands.remove(id);
					dropVecAlias(id, vecCands, vecRefAliases);
				case EExt(REClone({kind: EIdent(id)})):
					strCands.remove(id);
					vecCands.remove(id);
					dropVecAlias(id, vecCands, vecRefAliases);
				case _:
			}
		}
		switch (e.kind) {
			case ECall(target, args):
				var ctorCls:Null<String> = null;
				var fnKey:Null<String> = null;
				var isInst = false;
				switch (target) {
					case TCTStaticMethod(cls, "new"): ctorCls = shortTypeName(cls);
					case TCTStaticMethod(cls, mn):
						fnKey = shortTypeName(cls) + "." + mn;
					case TCTNew(cls, _): ctorCls = shortTypeName(cls);
					case TCTFreeFunc(fn, _): fnKey = fn;
					case TCTMethod(r, mName):
						var sn = structNameOfType(r.ty);
						if (sn != null) {
							fnKey = sn + "." + mName;
							isInst = true;
						}
						switch (r.kind) {
							case EIdent(id) if (vecCands.exists(id)):
								if (mName == "push" && args.length == 1 && isStaticPlainStrExpr(args[0], strCands)) {
									disqualifyLocalsInExpr(args[0], strCands, vecCands, vecRefAliases, false);
									return;
								} else if (mName == "len" || mName == "is_empty") {
									return;
								} else {
									vecCands.remove(id);
								}
							case EIdent(id) if (vecRefAliases.exists(id)):
								if (mName == "len" || mName == "is_empty") {
									return;
								} else {
									dropVecAlias(id, vecCands, vecRefAliases);
								}
							case EIdent(id) if (strCands.exists(id)):
								if (strMutatingMethods.exists(mName) || (!readOnlyStrMethods.exists(mName) && mName != "clone")) {
									strCands.remove(id);
								}
							case _:
								disqualifyLocalsInExpr(r, strCands, vecCands, vecRefAliases, false);
						}
					case TCTClosure(c):
						disqualifyLocalsInExpr(c, strCands, vecCands, vecRefAliases, false);
				}
				if (ctorCls != null && allStructs.exists(ctorCls)) {
					var sdecl = allStructs.get(ctorCls);
					var staticParamIdx = new Map<Int, Bool>();
					if (sdecl != null) {
						for (f in sdecl.fields) {
							var info = activeFields.get(fieldKey(ctorCls, f.name));
							if (info != null) staticParamIdx.set(info.ctorParamIdx, true);
						}
					}
					for (i in 0...args.length) {
						disqualifyLocalsInExpr(args[i], strCands, vecCands, vecRefAliases, !staticParamIdx.exists(i));
					}
				} else if (fnKey != null && activeFuncParams.exists(fnKey)) {
					var pm = activeFuncParams.get(fnKey);
					var off = isInst ? 1 : 0;
					for (i in 0...args.length) {
						var isStatic = pm != null && pm.exists(i + off);
						disqualifyLocalsInExpr(args[i], strCands, vecCands, vecRefAliases, !isStatic);
					}
				} else {
					for (a in args) disqualifyLocalsInExpr(a, strCands, vecCands, vecRefAliases, true);
				}
			case EExt(REPathCall(segs, args)):
				var ctorCls:Null<String> = null;
				var fnKey:Null<String> = null;
				if (segs.length >= 2 && segs[segs.length - 1] == "new") {
					ctorCls = shortTypeName(segs[segs.length - 2]);
				} else if (segs.length >= 2) {
					fnKey = shortTypeName(segs[segs.length - 2]) + "." + segs[segs.length - 1];
				} else if (segs.length == 1) {
					fnKey = segs[0];
				}
				if (ctorCls != null && allStructs.exists(ctorCls)) {
					var sdecl = allStructs.get(ctorCls);
					var staticParamIdx = new Map<Int, Bool>();
					if (sdecl != null) {
						for (f in sdecl.fields) {
							var info = activeFields.get(fieldKey(ctorCls, f.name));
							if (info != null) staticParamIdx.set(info.ctorParamIdx, true);
						}
					}
					for (i in 0...args.length) {
						disqualifyLocalsInExpr(args[i], strCands, vecCands, vecRefAliases, !staticParamIdx.exists(i));
					}
				} else if (fnKey != null && activeFuncParams.exists(fnKey)) {
					var pm = activeFuncParams.get(fnKey);
					for (i in 0...args.length) {
						var isStatic = pm != null && pm.exists(i);
						disqualifyLocalsInExpr(args[i], strCands, vecCands, vecRefAliases, !isStatic);
					}
				} else {
					for (a in args) disqualifyLocalsInExpr(a, strCands, vecCands, vecRefAliases, true);
				}
			case EBinary(op, l, r):
				var isCmp = (op == TBEq || op == TBNotEq || op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq);
				disqualifyLocalsInExpr(l, strCands, vecCands, vecRefAliases, !isCmp);
				disqualifyLocalsInExpr(r, strCands, vecCands, vecRefAliases, !isCmp);
			case EExt(RERef(true, {kind: EIdent(id)})):
				strCands.remove(id);
				vecCands.remove(id);
				dropVecAlias(id, vecCands, vecRefAliases);
			case EExt(RERef(false, inner)):
				disqualifyLocalsInExpr(inner, strCands, vecCands, vecRefAliases, false);
			case EExt(REClone(inner)):
				disqualifyLocalsInExpr(inner, strCands, vecCands, vecRefAliases, inOwnedSink);
			case EExt(REFormatMacro(_, args)):
				for (a in args) disqualifyLocalsInExpr(a, strCands, vecCands, vecRefAliases, false);
			case EExt(REIfExpr(c, t, el)):
				disqualifyLocalsInExpr(c, strCands, vecCands, vecRefAliases, false);
				disqualifyLocalsInExpr(t, strCands, vecCands, vecRefAliases, inOwnedSink);
				disqualifyLocalsInExpr(el, strCands, vecCands, vecRefAliases, inOwnedSink);
			case EExt(REMatchArm(subj, arms)):
				disqualifyLocalsInExpr(subj, strCands, vecCands, vecRefAliases, false);
				for (a in arms) {
					if (a.guard != null) disqualifyLocalsInExpr(a.guard, strCands, vecCands, vecRefAliases, false);
					disqualifyLocalsInExpr(a.value, strCands, vecCands, vecRefAliases, inOwnedSink);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				disqualifyLocalsInExpr(subj, strCands, vecCands, vecRefAliases, false);
				for (a in arms) disqualifyLocalsInExpr(a.value, strCands, vecCands, vecRefAliases, inOwnedSink);
			case EIndex(t, idx):
				// Reading from a candidate Vec<String> is fine only when the result is not moved into an owned sink (e.g. v[0].clone() -> String).
				disqualifyLocalsInExpr(t, strCands, vecCands, vecRefAliases, inOwnedSink);
				disqualifyLocalsInExpr(idx, strCands, vecCands, vecRefAliases, false);
			case EBlockExpr(stmts, tail):
				disqualifyLocalsInStmts(stmts, strCands, vecCands, vecRefAliases);
				if (tail != null) disqualifyLocalsInExpr(tail, strCands, vecCands, vecRefAliases, inOwnedSink);
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b)) | ELambda(_, _, TLBBlock(b)):
				disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
			case ELambda(_, _, TLBExpr(bodyExpr)):
				disqualifyLocalsInExpr(bodyExpr, strCands, vecCands, vecRefAliases, false);
			case ECond(c, t, el):
				disqualifyLocalsInExpr(c, strCands, vecCands, vecRefAliases, false);
				disqualifyLocalsInExpr(t, strCands, vecCands, vecRefAliases, inOwnedSink);
				disqualifyLocalsInExpr(el, strCands, vecCands, vecRefAliases, inOwnedSink);
			case ERecordLit(_, fields):
				for (f in fields) disqualifyLocalsInExpr(f.value, strCands, vecCands, vecRefAliases, true);
			case EExt(REUnsafe(b) | REBlockUnit(b)):
				disqualifyLocalsInStmts(b, strCands, vecCands, vecRefAliases);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) disqualifyLocalsInExpr(f.value, strCands, vecCands, vecRefAliases, true);
				if (spread != null) disqualifyLocalsInExpr(spread, strCands, vecCands, vecRefAliases, false);
			case ETupleLit(es) | EArrayLit(es) | EExt(REVecMacro(es) | RESliceLit(es)):
				for (x in es) disqualifyLocalsInExpr(x, strCands, vecCands, vecRefAliases, true);
			case EUnary(_, inner) | EExt(REDeref(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REStaticMutexSet(_, inner)):
				disqualifyLocalsInExpr(inner, strCands, vecCands, vecRefAliases, inOwnedSink);
			case EExt(REBorrowCall(r, _)):
				disqualifyLocalsInExpr(r, strCands, vecCands, vecRefAliases, false);
			case EField(t, _):
				disqualifyLocalsInExpr(t, strCands, vecCands, vecRefAliases, false);
			case _:
		}
	}

	function stripToStr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, strCands:Map<String, Bool>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case ECall(TCTMethod(r, "to_string"), []):
				switch (r.kind) {
					case ELit(TLString(_)):
						{kind: r.kind, ty: staticStrType(), span: e.span};
					case _: e;
				}
			case ECall(TCTStaticMethod("String", "new"), []) | EExt(REPathCall(["String", "new"], [])):
				{kind: ELit(TLString("")), ty: staticStrType(), span: e.span};
			case ELit(TLString(_)):
				{kind: e.kind, ty: staticStrType(), span: e.span};
			case EExt(REClone(inner)) | ECall(TCTMethod(inner, "clone"), []):
				var u = stripToStr(inner, strCands);
				switch (u.kind) {
					case EIdent(id) if (strCands.exists(id) || curFuncStaticParams.get(id) == FSKPlain):
						{kind: u.kind, ty: staticStrType(), span: u.span};
					case EField(recv, fName):
						var sName = structNameOfType(recv.ty);
						if (sName != null && activeFields.exists(fieldKey(sName, fName))) {kind: u.kind, ty: staticStrType(), span: u.span} else {kind: e.kind, ty: e.ty, span: e.span};
					case _: u;
				}
			case EExt(REIfExpr(c, t, el)):
				{kind: EExt(REIfExpr(c, stripToStr(t, strCands), stripToStr(el, strCands))), ty: staticStrType(), span: e.span};
			case EExt(REMatchArm(subj, arms)):
				var na = [for (a in arms) {pat: a.pat, guard: a.guard, value: stripToStr(a.value, strCands)}];
				{kind: EExt(REMatchArm(subj, na)), ty: staticStrType(), span: e.span};
			case EExt(REStructEnumMatch(subj, arms)):
				var na = [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: stripToStr(a.value, strCands)}];
				{kind: EExt(REStructEnumMatch(subj, na)), ty: staticStrType(), span: e.span};
			case _: e;
		};
	}

	function stripToOptStr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, strCands:Map<String, Bool>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case ECall(TCTFreeFunc("Some", _), [a]):
				{kind: ECall(TCTFreeFunc("Some", null), [stripToStr(a, strCands)]), ty: staticOptStrType(), span: e.span};
			case EExt(REPathCall(["Some"], [a])):
				{kind: EExt(REPathCall(["Some"], [stripToStr(a, strCands)])), ty: staticOptStrType(), span: e.span};
			case EExt(REPathCall(["Option", "Some"], [a])):
				{kind: EExt(REPathCall(["Option", "Some"], [stripToStr(a, strCands)])), ty: staticOptStrType(), span: e.span};
			case EExt(REClone(inner)) | ECall(TCTMethod(inner, "clone"), []):
				var u = stripToOptStr(inner, strCands);
				switch (u.kind) {
					case EIdent(id) if (curFuncStaticParams.get(id) == FSKOption):
						{kind: u.kind, ty: staticOptStrType(), span: u.span};
					case EField(recv, fName):
						var sName = structNameOfType(recv.ty);
						if (sName != null && activeFields.exists(fieldKey(sName, fName))) {kind: u.kind, ty: staticOptStrType(), span: u.span} else {kind: e.kind, ty: e.ty, span: e.span};
					case _: u;
				}
			case EExt(REIfExpr(c, t, el)):
				{kind: EExt(REIfExpr(c, stripToOptStr(t, strCands), stripToOptStr(el, strCands))), ty: staticOptStrType(), span: e.span};
			case EExt(REMatchArm(subj, arms)):
				var na = [for (a in arms) {pat: a.pat, guard: a.guard, value: stripToOptStr(a.value, strCands)}];
				{kind: EExt(REMatchArm(subj, na)), ty: staticOptStrType(), span: e.span};
			case EExt(REStructEnumMatch(subj, arms)):
				var na = [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: stripToOptStr(a.value, strCands)}];
				{kind: EExt(REStructEnumMatch(subj, na)), ty: staticOptStrType(), span: e.span};
			case _: e;
		};
	}

	function rewriteStmt(
		st:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		vecRefAliases:Map<String, String>,
		curStruct:String,
		inCtor:Bool
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (st) {
			case SLocal(name, ty, mut, init, span):
				if (strCands.exists(name) && init != null) {
					SLocal(name, staticStrType(), mut, stripToStr(init, strCands), span);
				} else if (vecCands.exists(name) && init != null) {
					var rwInit = rewriteExpr(init, strCands, vecCands, curStruct, inCtor);
					var strippedInit = switch (rwInit.kind) {
						case EExt(REVecMacro(elems)):
							{kind: EExt(REVecMacro([for (el in elems) stripToStr(el, strCands)])), ty: vecStaticStrType(), span: rwInit.span};
						case EArrayLit(elems):
							{kind: EArrayLit([for (el in elems) stripToStr(el, strCands)]), ty: vecStaticStrType(), span: rwInit.span};
						case _: rwInit;
					};
					SLocal(name, vecStaticStrType(), mut, strippedInit, span);
				} else if (vecRefAliases.exists(name) && init != null && isRefVecStringTy(ty) && (switch (init.kind) { case EExt(RERef(false, {kind: EIdent(tgt)})): vecCands.exists(tgt) && vecRefAliases.get(name) == tgt; case _: false; })) {
					SLocal(name, TTyExt(RTRef(false, "", vecStaticStrType())), mut, rewriteExpr(init, strCands, vecCands, curStruct, inCtor), span);
				} else {
					SLocal(name, ty, mut, init == null ? null : rewriteExpr(init, strCands, vecCands, curStruct, inCtor), span);
				}
			case SAssign(t, op, v, span):
				switch (t.kind) {
					case EIdent(id) if (strCands.exists(id)):
						SAssign(t, op, stripToStr(v, strCands), span);
					case _:
						SAssign(rewriteExpr(t, strCands, vecCands, curStruct, inCtor), op, rewriteExpr(v, strCands, vecCands, curStruct, inCtor), span);
				}
			case SExt(RSMutAssign(t, v)):
				switch (t.kind) {
					case EIdent(id) if (strCands.exists(id)):
						SExt(RSMutAssign(t, stripToStr(v, strCands)));
					case _:
						SExt(RSMutAssign(rewriteExpr(t, strCands, vecCands, curStruct, inCtor), rewriteExpr(v, strCands, vecCands, curStruct, inCtor)));
				}
			case SExpr(e, span):
				SExpr(rewriteExpr(e, strCands, vecCands, curStruct, inCtor), span);
			case SReturn(e, span):
				SReturn(e == null ? null : rewriteExpr(e, strCands, vecCands, curStruct, inCtor), span);
			case SIf(c, tb, eb, span):
				SIf(
					rewriteExpr(c, strCands, vecCands, curStruct, inCtor),
					[for (s in tb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)],
					eb == null ? null : [for (s in eb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)],
					span
				);
			case SWhile(c, b, span):
				SWhile(rewriteExpr(c, strCands, vecCands, curStruct, inCtor), [for (s in b) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)], span);
			case SDoWhile(b, c, span):
				SDoWhile([for (s in b) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)], rewriteExpr(c, strCands, vecCands, curStruct, inCtor), span);
			case STryCatch(tb, en, ct, cb, fb, span):
				STryCatch(
					[for (s in tb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)],
					en,
					ct,
					[for (s in cb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)],
					fb == null ? null : [for (s in fb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)],
					span
				);
			case SForIter(itemName, it, b, span):
				SForIter(itemName, rewriteExpr(it, strCands, vecCands, curStruct, inCtor), [for (s in b) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)], span);
			case SForRange(itemName, start, end, inclusive, b, span):
				SForRange(itemName, rewriteExpr(start, strCands, vecCands, curStruct, inCtor), rewriteExpr(end, strCands, vecCands, curStruct, inCtor), inclusive, [for (s in b) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)], span);
			case SBlock(b, span):
				SBlock([for (s in b) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)], span);
			case SSwitch(subj, arms, defArm, span):
				SSwitch(
					rewriteExpr(subj, strCands, vecCands, curStruct, inCtor),
					[for (a in arms) {pattern: a.pattern, guard: a.guard == null ? null : rewriteExpr(a.guard, strCands, vecCands, curStruct, inCtor), body: [for (s in a.body) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)]}],
					defArm == null ? null : [for (s in defArm) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)],
					span
				);
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, rewriteExpr(init, strCands, vecCands, curStruct, inCtor), [for (s in eb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)]));
			case SExt(RSMatchArmBlock(pat, g, b)):
				SExt(RSMatchArmBlock(pat, g == null ? null : rewriteExpr(g, strCands, vecCands, curStruct, inCtor), [for (s in b) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)]));
			case SExt(RSLoop(b)):
				SExt(RSLoop([for (s in b) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)]));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, strCands, vecCands, curStruct, inCtor)));
			case SExt(RSThrowPanic(v)):
				SExt(RSThrowPanic(rewriteExpr(v, strCands, vecCands, curStruct, inCtor)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic([for (s in tb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)], en, ct, [for (s in cb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)]));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				SExt(RSTryCatchMultiPanic([for (s in tb) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)], [for (c in cs) {errName: c.errName, catchType: c.catchType, body: [for (s in c.body) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)]}]));
			case SExt(RSRecFn(nm, ps, rt, b)):
				SExt(RSRecFn(nm, ps, rt, [for (s in b) rewriteStmt(s, strCands, vecCands, vecRefAliases, curStruct, inCtor)]));
			case _: st;
		};
	}

	function rewriteCtorCallArgs(
		ctorCls:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		curStruct:String,
		inCtor:Bool
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var sdecl = allStructs.get(ctorCls);
		var kindByIdx = new Map<Int, FieldStrKind>();
		if (sdecl != null) {
			for (f in sdecl.fields) {
				var info = activeFields.get(fieldKey(ctorCls, f.name));
				if (info != null) kindByIdx.set(info.ctorParamIdx, info.kind);
			}
		}
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (i in 0...args.length) {
			if (kindByIdx.exists(i)) {
				var k = kindByIdx.get(i);
				out.push(k == FSKPlain ? stripToStr(args[i], strCands) : stripToOptStr(args[i], strCands));
			} else {
				out.push(rewriteExpr(args[i], strCands, vecCands, curStruct, inCtor));
			}
		}
		return out;
	}

	function rewriteFuncCallArgs(
		fnKey:String,
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		isInstanceMethod:Bool,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		curStruct:String,
		inCtor:Bool
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var pm = activeFuncParams.get(fnKey);
		if (pm == null) return [for (a in args) rewriteExpr(a, strCands, vecCands, curStruct, inCtor)];
		var off = isInstanceMethod ? 1 : 0;
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (i in 0...args.length) {
			var pi = i + off;
			if (pm.exists(pi)) {
				var k = pm.get(pi);
				out.push(k == FSKPlain ? stripToStr(args[i], strCands) : stripToOptStr(args[i], strCands));
			} else {
				out.push(rewriteExpr(args[i], strCands, vecCands, curStruct, inCtor));
			}
		}
		return out;
	}

	function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		strCands:Map<String, Bool>,
		vecCands:Map<String, Bool>,
		curStruct:String,
		inCtor:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var newKind = switch (e.kind) {
			case ECall(target, args):
				var ctorCls:Null<String> = null;
				var fnKey:Null<String> = null;
				var isInst = false;
				switch (target) {
					case TCTStaticMethod(cls, "new"): ctorCls = shortTypeName(cls);
					case TCTStaticMethod(cls, mn):
						var sn = shortTypeName(cls);
						if (sn == "Self" && curStruct != "") sn = curStruct;
						fnKey = sn + "." + mn;
					case TCTNew(cls, _): ctorCls = shortTypeName(cls);
					case TCTFreeFunc(fn, _): fnKey = fn;
					case TCTMethod(r, "as_str") if (args.length == 0):
						var sf = isStaticFieldRead(r);
						var isLocalStr = switch (r.kind) {
							case EIdent(id): strCands.exists(id) || curFuncStaticParams.get(id) == FSKPlain;
							case EIndex({kind: EIdent(id)}, _): vecCands.exists(id);
							case _: false;
						};
						if ((sf != null && sf.kind == FSKPlain) || isLocalStr) {
							return rewriteExpr(r, strCands, vecCands, curStruct, inCtor);
						}
					case TCTMethod(r, "clone") if (args.length == 0):
						var sf = isStaticFieldRead(r);
						var pKind:Null<FieldStrKind> = switch (r.kind) { case EIdent(id): curFuncStaticParams.get(id); case _: null; };
						var isLocalStr = switch (r.kind) { case EIdent(id): strCands.exists(id); case _: false; };
						if (sf != null || isLocalStr || pKind != null) {
							var rw = rewriteExpr(r, strCands, vecCands, curStruct, inCtor);
							var ty = sf != null ? (sf.kind == FSKPlain ? staticStrType() : staticOptStrType())
								: (pKind != null ? (pKind == FSKPlain ? staticStrType() : staticOptStrType()) : staticStrType());
							return {kind: rw.kind, ty: ty, span: e.span};
						}
					case TCTMethod(r, "push") if (args.length == 1 && (switch (r.kind) { case EIdent(id): vecCands.exists(id); case _: false; })):
						return {kind: ECall(TCTMethod(r, "push"), [stripToStr(args[0], strCands)]), ty: e.ty, span: e.span};
					case TCTMethod(r, mn):
						var sn = structNameOfType(r.ty);
						if (sn != null) {
							fnKey = sn + "." + mn;
							isInst = true;
						}
					case _:
				}
				if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
				if (ctorCls != null && allStructs.exists(ctorCls)) {
					ECall(target, rewriteCtorCallArgs(ctorCls, args, strCands, vecCands, curStruct, inCtor));
				} else if (fnKey != null && activeFuncParams.exists(fnKey)) {
					var nt = switch (target) {
						case TCTMethod(r, nm): TCTMethod(rewriteExpr(r, strCands, vecCands, curStruct, inCtor), nm);
						case TCTClosure(c): TCTClosure(rewriteExpr(c, strCands, vecCands, curStruct, inCtor));
						case _: target;
					};
					ECall(nt, rewriteFuncCallArgs(fnKey, args, isInst, strCands, vecCands, curStruct, inCtor));
				} else {
					var nt = switch (target) {
						case TCTMethod(r, nm): TCTMethod(rewriteExpr(r, strCands, vecCands, curStruct, inCtor), nm);
						case TCTClosure(c): TCTClosure(rewriteExpr(c, strCands, vecCands, curStruct, inCtor));
						case _: target;
					};
					ECall(nt, [for (a in args) rewriteExpr(a, strCands, vecCands, curStruct, inCtor)]);
				}
			case EExt(REPathCall(segs, args)):
				var ctorCls:Null<String> = null;
				var fnKey:Null<String> = null;
				if (segs.length >= 2 && segs[segs.length - 1] == "new") {
					ctorCls = shortTypeName(segs[segs.length - 2]);
				} else if (segs.length >= 2) {
					var cls = shortTypeName(segs[segs.length - 2]);
					if (cls == "Self" && curStruct != "") cls = curStruct;
					fnKey = cls + "." + segs[segs.length - 1];
				} else if (segs.length == 1) {
					fnKey = segs[0];
				}
				if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
				if (ctorCls != null && allStructs.exists(ctorCls)) {
					EExt(REPathCall(segs, rewriteCtorCallArgs(ctorCls, args, strCands, vecCands, curStruct, inCtor)));
				} else if (fnKey != null && activeFuncParams.exists(fnKey)) {
					EExt(REPathCall(segs, rewriteFuncCallArgs(fnKey, args, false, strCands, vecCands, curStruct, inCtor)));
				} else {
					EExt(REPathCall(segs, [for (a in args) rewriteExpr(a, strCands, vecCands, curStruct, inCtor)]));
				}
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIdent(id) if (strCands.exists(id)):
						return {kind: inner.kind, ty: staticStrType(), span: e.span};
					case EIdent(id) if (curFuncStaticParams.exists(id)):
						var pk = curFuncStaticParams.get(id);
						return {kind: inner.kind, ty: pk == FSKPlain ? staticStrType() : staticOptStrType(), span: e.span};
					case EField(recv, fName):
						var sName = structNameOfType(recv.ty);
						if (sName != null && activeFields.exists(fieldKey(sName, fName))) {
							var info = activeFields.get(fieldKey(sName, fName));
							return {kind: inner.kind, ty: info.kind == FSKPlain ? staticStrType() : staticOptStrType(), span: e.span};
						}
						EExt(REClone(rewriteExpr(inner, strCands, vecCands, curStruct, inCtor)));
					case _:
						EExt(REClone(rewriteExpr(inner, strCands, vecCands, curStruct, inCtor)));
				}
			case EBinary(op, l, r):
				var isCmp = (op == TBEq || op == TBNotEq || op == TBLt || op == TBLtEq || op == TBGt || op == TBGtEq);
				if (isCmp) {
					var lKind = staticReadKind(l, strCands);
					var rKind = staticReadKind(r, strCands);
					var nl = if (rKind == FSKPlain && lKind == null && isStaticPlainStrExpr(l, strCands)) stripToStr(l, strCands)
						else if (rKind == FSKOption && lKind == null && isStaticOptStrExpr(l, strCands)) stripToOptStr(l, strCands)
						else rewriteExpr(l, strCands, vecCands, curStruct, inCtor);
					var nr = if (lKind == FSKPlain && rKind == null && isStaticPlainStrExpr(r, strCands)) stripToStr(r, strCands)
						else if (lKind == FSKOption && rKind == null && isStaticOptStrExpr(r, strCands)) stripToOptStr(r, strCands)
						else rewriteExpr(r, strCands, vecCands, curStruct, inCtor);
					EBinary(op, nl, nr);
				} else {
					EBinary(op, rewriteExpr(l, strCands, vecCands, curStruct, inCtor), rewriteExpr(r, strCands, vecCands, curStruct, inCtor));
				}
			case EUnary(op, inner):
				EUnary(op, rewriteExpr(inner, strCands, vecCands, curStruct, inCtor));
			case EExt(RERef(isMut, inner)):
				EExt(RERef(isMut, rewriteExpr(inner, strCands, vecCands, curStruct, inCtor)));
			case EExt(REDeref(inner)):
				EExt(REDeref(rewriteExpr(inner, strCands, vecCands, curStruct, inCtor)));
			case EExt(RETryOp(inner)):
				EExt(RETryOp(rewriteExpr(inner, strCands, vecCands, curStruct, inCtor)));
			case EExt(RERcRefCellNew(inner)):
				EExt(RERcRefCellNew(rewriteExpr(inner, strCands, vecCands, curStruct, inCtor)));
			case EExt(REBoxNew(inner)):
				EExt(REBoxNew(rewriteExpr(inner, strCands, vecCands, curStruct, inCtor)));
			case EExt(REStaticMutexSet(nm, inner)):
				EExt(REStaticMutexSet(nm, rewriteExpr(inner, strCands, vecCands, curStruct, inCtor)));
			case EExt(REBorrowCall(r, isMut)):
				EExt(REBorrowCall(rewriteExpr(r, strCands, vecCands, curStruct, inCtor), isMut));
			case EExt(REFormatMacro(fmt, args)):
				EExt(REFormatMacro(fmt, [for (a in args) rewriteExpr(a, strCands, vecCands, curStruct, inCtor)]));
			case EExt(REVecMacro(es)):
				EExt(REVecMacro([for (x in es) rewriteExpr(x, strCands, vecCands, curStruct, inCtor)]));
			case EExt(RESliceLit(es)):
				EExt(RESliceLit([for (x in es) rewriteExpr(x, strCands, vecCands, curStruct, inCtor)]));
			case EExt(REIfExpr(c, t, el)):
				EExt(REIfExpr(rewriteExpr(c, strCands, vecCands, curStruct, inCtor), rewriteExpr(t, strCands, vecCands, curStruct, inCtor), rewriteExpr(el, strCands, vecCands, curStruct, inCtor)));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(rewriteExpr(subj, strCands, vecCands, curStruct, inCtor), [for (a in arms) {pat: a.pat, guard: a.guard == null ? null : rewriteExpr(a.guard, strCands, vecCands, curStruct, inCtor), value: rewriteExpr(a.value, strCands, vecCands, curStruct, inCtor)}]));
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(rewriteExpr(subj, strCands, vecCands, curStruct, inCtor), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rewriteExpr(a.value, strCands, vecCands, curStruct, inCtor)}]));
			case EExt(REStructLit(tn, fields, spread)):
				var sn = (tn == "Self" && curStruct != "") ? curStruct : shortTypeName(tn);
				var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) {
					var info = activeFields.get(fieldKey(sn, f.name));
					if (info != null && !(inCtor && sn == curStruct)) {
						nf.push({name: f.name, value: info.kind == FSKPlain ? stripToStr(f.value, strCands) : stripToOptStr(f.value, strCands)});
					} else {
						nf.push({name: f.name, value: rewriteExpr(f.value, strCands, vecCands, curStruct, inCtor)});
					}
				}
				EExt(REStructLit(tn, nf, spread == null ? null : rewriteExpr(spread, strCands, vecCands, curStruct, inCtor)));
			case EIndex(t, idx):
				var nt = rewriteExpr(t, strCands, vecCands, curStruct, inCtor);
				var nidx = rewriteExpr(idx, strCands, vecCands, curStruct, inCtor);
				switch (t.kind) {
					case EIdent(id) if (vecCands.exists(id)):
						return {kind: EIndex(nt, nidx), ty: staticStrType(), span: e.span};
					case _:
				}
				EIndex(nt, nidx);
			case EField(t, nm):
				var nt = rewriteExpr(t, strCands, vecCands, curStruct, inCtor);
				var sn = structNameOfType(nt.ty);
				if (sn != null && activeFields.exists(fieldKey(sn, nm))) {
					var info = activeFields.get(fieldKey(sn, nm));
					return {kind: EField(nt, nm), ty: info.kind == FSKPlain ? staticStrType() : staticOptStrType(), span: e.span};
				}
				EField(nt, nm);
			case EIdent(id) if (strCands.exists(id)):
				return {kind: e.kind, ty: staticStrType(), span: e.span};
			case EBlockExpr(stmts, tail):
				EBlockExpr([for (s in stmts) rewriteStmt(s, strCands, vecCands, new Map(), curStruct, inCtor)], tail == null ? null : rewriteExpr(tail, strCands, vecCands, curStruct, inCtor));
			case ELambda(ps, rt, TLBBlock(b)):
				ELambda(ps, rt, TLBBlock([for (s in b) rewriteStmt(s, strCands, vecCands, new Map(), curStruct, inCtor)]));
			case ELambda(ps, rt, TLBExpr(bodyExpr)):
				ELambda(ps, rt, TLBExpr(rewriteExpr(bodyExpr, strCands, vecCands, curStruct, inCtor)));
			case ECond(c, t, el):
				ECond(rewriteExpr(c, strCands, vecCands, curStruct, inCtor), rewriteExpr(t, strCands, vecCands, curStruct, inCtor), rewriteExpr(el, strCands, vecCands, curStruct, inCtor));
			case ERecordLit(tn, fields):
				ERecordLit(tn, [for (f in fields) {name: f.name, value: rewriteExpr(f.value, strCands, vecCands, curStruct, inCtor)}]);
			case EExt(REMoveClosure(ps, rt, b)):
				EExt(REMoveClosure(ps, rt, [for (s in b) rewriteStmt(s, strCands, vecCands, new Map(), curStruct, inCtor)]));
			case EExt(REBorrowClosure(ps, rt, b)):
				EExt(REBorrowClosure(ps, rt, [for (s in b) rewriteStmt(s, strCands, vecCands, new Map(), curStruct, inCtor)]));
			case EExt(REUnsafe(b)):
				EExt(REUnsafe([for (s in b) rewriteStmt(s, strCands, vecCands, new Map(), curStruct, inCtor)]));
			case EExt(REBlockUnit(b)):
				EExt(REBlockUnit([for (s in b) rewriteStmt(s, strCands, vecCands, new Map(), curStruct, inCtor)]));
			case ETupleLit(es):
				ETupleLit([for (x in es) rewriteExpr(x, strCands, vecCands, curStruct, inCtor)]);
			case EArrayLit(es):
				EArrayLit([for (x in es) rewriteExpr(x, strCands, vecCands, curStruct, inCtor)]);
			case _: e.kind;
		};
		return {kind: newKind, ty: e.ty, span: e.span};
	}
}

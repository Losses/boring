package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef ArcParamInfo = {
	paramIdx:Int,
	paramName:String,
	elemTy:TType<RustTyExt>,
	isPublic:Bool
}

/**
 * Eliminates deep clones when a constructor parameter is only consumed by
 * `std::sync::Arc::from(param)`.
 *
 * Rewrites `fn new(p: &[T] | &Vec<T>, ...)` to `fn new(p: Arc<[T]>, ...)` and
 * moves `p` directly into the `Arc<[T]>` field. Call sites that already hold
 * an `Arc<[T]>` (for example `&x.field` or `x.field`) emit `Arc::clone(&...)`
 * for an O(1) refcount bump without cloning all elements; call sites with
 * `&Vec<T>` emit `Arc::from(arg.as_slice())`, and all other slice/vec callers
 * emit `Arc::from(arg)`.
 */
class RustArcPassthroughPass {
	public var lastRewrittenParams:Int = 0;

	var structCounts:Map<String, Int> = new Map();
	var structFieldTypes:Map<String, TType<RustTyExt>> = new Map();
	var ctorParams:Map<String, Array<ArcParamInfo>> = new Map();
	var ctorParamByIdx:Map<String, Map<Int, ArcParamInfo>> = new Map();

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustArcPassthroughPass();
		return pass.runImpl(prog);
	}

	function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		// Step 1: Collect structs and field types.
		for (file in prog.files) {
			for (decl in file.decls) {
				collectStructDecl(decl);
			}
		}

		// Step 2: Identify unambiguous constructors with Arc::from-only slice/vec ref params.
		for (file in prog.files) {
			for (decl in file.decls) {
				collectCandidateCtors(decl);
			}
		}

		if (lastRewrittenParams == 0) {
			return prog;
		}

		// Step 3: Rewrite constructors and call sites across the whole program.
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

	static function shortName(raw:String):String {
		var idx = raw.lastIndexOf(".");
		if (idx >= 0) raw = raw.substr(idx + 1);
		idx = raw.lastIndexOf("::");
		if (idx >= 0) raw = raw.substr(idx + 2);
		return raw;
	}

	static function fieldKey(sName:String, fName:String):String {
		return sName + "." + fName;
	}

	function structNameOfType(ty:Null<TType<RustTyExt>>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyExt(RTRef(_, _, inner)): structNameOfType(inner);
			case TTyExt(RTBox(inner) | RTRcRefCell(inner) | RTArcMutex(inner)): structNameOfType(inner);
			case TTyNamed(_, nm, []): shortName(nm);
			case _: null;
		};
	}

	function collectStructDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(sdecl):
				recordStruct(sdecl);
			case DExt(RDImmutableRcStruct(sdecl, _, _)):
				recordStruct(sdecl);
			case DExt(RDAttr(_, inner)):
				collectStructDecl(inner);
			case _:
		}
	}

	function recordStruct(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var prev = structCounts.exists(sdecl.name) ? structCounts.get(sdecl.name) : 0;
		structCounts.set(sdecl.name, (prev == null ? 0 : prev) + 1);
		for (f in sdecl.fields) {
			structFieldTypes.set(fieldKey(sdecl.name, f.name), f.ty);
		}
	}

	function collectCandidateCtors(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(sdecl):
				inspectCtor(sdecl);
			case DExt(RDImmutableRcStruct(sdecl, _, _)):
				inspectCtor(sdecl);
			case DExt(RDImplBlock(typeName, typeParams, methods, _)):
				if (typeParams.length == 0 && structCounts.get(typeName) == 1 && !StringTools.endsWith(typeName, "_Impl_")) {
					for (m in methods) {
						if (m.name == "new" && m.body != null) {
							inspectCtorFunc(typeName, m);
						}
					}
				}
			case DExt(RDAttr(_, inner)):
				collectCandidateCtors(inner);
			case _:
		}
	}

	static function extractRefSliceElem(ty:Null<TType<RustTyExt>>):Null<TType<RustTyExt>> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyExt(RTRef(false, _, TTyArray(elem, false))): elem;
			case TTyExt(RTRef(false, _, TTyExt(RTSlice(false, elem)))): elem;
			case TTyExt(RTSlice(false, elem)): elem;
			case TTyExt(RTRef(false, _, TTyNamed(_, nm, [elem]))) if (nm == "Vec" || nm == "std::vec::Vec"): elem;
			case _: null;
		};
	}

	function inspectCtor(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		if (structCounts.get(sdecl.name) != 1) return;
		if (sdecl.typeParams.length > 0) return;
		if (sdecl.ctor == null || sdecl.ctor.body == null) return;
		if (StringTools.endsWith(sdecl.name, "_Impl_")) return;
		inspectCtorFunc(sdecl.name, sdecl.ctor);
	}

	function inspectCtorFunc(structName:String, ctor:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Void {
		if (ctor.body == null) return;
		if (ctor.visibility == TVPublic) return;
		var isPub = false;
		var matched:Array<ArcParamInfo> = ctorParams.exists(structName) ? ctorParams.get(structName) : [];
		if (matched == null) matched = [];
		var byIdx = ctorParamByIdx.exists(structName) ? ctorParamByIdx.get(structName) : new Map<Int, ArcParamInfo>();
		if (byIdx == null) byIdx = new Map<Int, ArcParamInfo>();
		for (pi in 0...ctor.params.length) {
			if (byIdx.exists(pi)) continue;
			var p = ctor.params[pi];
			var elem = extractRefSliceElem(p.ty);
			if (elem == null) continue;
			if (isParamOnlyArcFrom(ctor.body, p.name)) {
				var info:ArcParamInfo = {paramIdx: pi, paramName: p.name, elemTy: elem, isPublic: isPub};
				matched.push(info);
				byIdx.set(pi, info);
				lastRewrittenParams++;
			}
		}
		if (matched.length > 0) {
			ctorParams.set(structName, matched);
			ctorParamByIdx.set(structName, byIdx);
		}
	}

	function isParamOnlyArcFrom(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, pName:String):Bool {
		var counts = {arcUses: 0, otherUses: 0};
		for (st in stmts) scanStmtUses(st, pName, counts);
		return counts.arcUses >= 1 && counts.otherUses == 0;
	}

	function scanStmtUses(st:TStmt<RustStmtExt, RustExprExt, RustTyExt>, pName:String, counts:{arcUses:Int, otherUses:Int}):Void {
		switch (st) {
			case SLocal(n, _, _, init, _):
				if (n == pName) counts.otherUses++;
				if (init != null) scanExprUses(init, pName, counts);
			case SReturn(e, _):
				if (e != null) scanExprUses(e, pName, counts);
			case SExpr(e, _) | SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				scanExprUses(e, pName, counts);
			case SAssign(t, _, v, _) | SExt(RSMutAssign(t, v)):
				scanExprUses(t, pName, counts);
				scanExprUses(v, pName, counts);
			case SIf(c, tb, eb, _):
				scanExprUses(c, pName, counts);
				for (s in tb) scanStmtUses(s, pName, counts);
				if (eb != null) for (s in eb) scanStmtUses(s, pName, counts);
			case SBlock(b, _) | SExt(RSLoop(b)):
				for (s in b) scanStmtUses(s, pName, counts);
			case _:
				counts.otherUses++;
		}
	}

	function scanExprUses(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, pName:String, counts:{arcUses:Int, otherUses:Int}):Void {
		switch (e.kind) {
			case ECast(inner, TTyArray(_, true), _):
				switch (inner.kind) {
					case EIdent(id) if (id == pName):
						counts.arcUses++;
						return;
					case _:
				}
				scanExprUses(inner, pName, counts);
			case EIdent(id) if (id == pName):
				counts.otherUses++;
			case ECall(target, args):
				switch (target) {
					case TCTMethod(r, _): scanExprUses(r, pName, counts);
					case TCTClosure(c): scanExprUses(c, pName, counts);
					case _:
				}
				for (a in args) scanExprUses(a, pName, counts);
			case EExt(REPathCall(segs, args)) if (segs.length == 4 && segs[0] == "std" && segs[1] == "sync" && segs[2] == "Arc" && segs[3] == "from" && args.length == 1):
				switch (args[0].kind) {
					case EIdent(id) if (id == pName):
						counts.arcUses++;
						return;
					case _:
				}
				scanExprUses(args[0], pName, counts);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) scanExprUses(a, pName, counts);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) scanExprUses(f.value, pName, counts);
				if (spread != null) scanExprUses(spread, pName, counts);
			case EExt(RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REStaticMutexSet(_, inner)):
				scanExprUses(inner, pName, counts);
			case EExt(REBorrowCall(r, _)):
				scanExprUses(r, pName, counts);
			case EExt(REIfExpr(c, t, el)):
				scanExprUses(c, pName, counts);
				scanExprUses(t, pName, counts);
				scanExprUses(el, pName, counts);
			case EExt(REMatchArm(subj, arms)):
				scanExprUses(subj, pName, counts);
				for (a in arms) {
					if (a.guard != null) scanExprUses(a.guard, pName, counts);
					scanExprUses(a.value, pName, counts);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				scanExprUses(subj, pName, counts);
				for (a in arms) scanExprUses(a.value, pName, counts);
			case EBinary(_, l, r):
				scanExprUses(l, pName, counts);
				scanExprUses(r, pName, counts);
			case EUnary(_, inner):
				scanExprUses(inner, pName, counts);
			case EField(t, _):
				scanExprUses(t, pName, counts);
			case EIndex(t, idx):
				scanExprUses(t, pName, counts);
				scanExprUses(idx, pName, counts);
			case ECond(c, t, el):
				scanExprUses(c, pName, counts);
				scanExprUses(t, pName, counts);
				scanExprUses(el, pName, counts);
			case ERecordLit(_, fields):
				for (f in fields) scanExprUses(f.value, pName, counts);
			case ETupleLit(es) | EArrayLit(es):
				for (x in es) scanExprUses(x, pName, counts);
			case EBlockExpr(stmts, tail):
				for (s in stmts) scanStmtUses(s, pName, counts);
				if (tail != null) scanExprUses(tail, pName, counts);
			case ELambda(_, _, _) | EExt(REMoveClosure(_, _, _) | REBorrowClosure(_, _, _)):
				counts.otherUses++;
			case _:
		}
	}

	function resolveExprType(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, locals:Map<String, TType<RustTyExt>>):Null<TType<RustTyExt>> {
		return switch (e.kind) {
			case EIdent(id) if (locals.exists(id)): locals.get(id);
			case EField(recv, fName):
				var rt = resolveExprType(recv, locals);
				var sn = structNameOfType(rt);
				if (sn != null) {
					var fk = fieldKey(sn, fName);
					if (structFieldTypes.exists(fk)) structFieldTypes.get(fk) else e.ty;
				} else e.ty;
			case EExt(REDeref(inner)):
				var it = resolveExprType(inner, locals);
				switch (it) {
					case TTyExt(RTRef(_, _, innerTy)): innerTy;
					case _: e.ty;
				}
			case _: e.ty;
		};
	}

	function isArcSliceType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, true): true;
			case TTyNamed(_, nm, [_]) if (nm == "Arc" || nm == "std::sync::Arc"): true;
			case _: false;
		};
	}

	function isVecType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, false): true;
			case TTyNamed(_, nm, [_]) if (nm == "Vec" || nm == "std::vec::Vec"): true;
			case _: false;
		};
	}

	function rewriteCallArg(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		elemTy:TType<RustTyExt>,
		locals:Map<String, TType<RustTyExt>>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var arcTy:TType<RustTyExt> = TTyArray(elemTy, true);
		switch (arg.kind) {
			case EExt(RERef(false, inner)):
				switch (inner.kind) {
					case EExt(REVecMacro(elems)):
						var arrLit = CoreAst.mkExpr(EArrayLit(elems), null, inner.span);
						return CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [arrLit])), arcTy, arg.span);
					case EArrayLit(elems):
						var arrLit = CoreAst.mkExpr(EArrayLit(elems), null, inner.span);
						return CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [arrLit])), arcTy, arg.span);
					case _:
				}
				var innerTy = resolveExprType(inner, locals);
				if (isArcSliceType(innerTy)) {
					return CoreAst.mkExpr(
						EExt(REPathCall(["std", "sync", "Arc", "clone"], [CoreAst.mkExpr(EExt(RERef(false, inner)), null, arg.span)])),
						arcTy,
						arg.span
					);
				}
				if (isVecType(innerTy)) {
					var asSlice = CoreAst.mkExpr(ECall(TCTMethod(inner, "as_slice"), []), null, arg.span);
					return CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [asSlice])), arcTy, arg.span);
				}
				if (innerTy != null) {
					switch (innerTy) {
						case TTyExt(RTRef(false, _, refInner)) if (isArcSliceType(refInner)):
							return CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "clone"], [inner])), arcTy, arg.span);
						case TTyExt(RTRef(false, _, refInner)) if (isVecType(refInner)):
							var asSlice = CoreAst.mkExpr(ECall(TCTMethod(inner, "as_slice"), []), null, arg.span);
							return CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [asSlice])), arcTy, arg.span);
						case _:
					}
				}
			case _:
		}
		var argTy = resolveExprType(arg, locals);
		if (isArcSliceType(argTy)) {
			return CoreAst.mkExpr(
				EExt(REPathCall(["std", "sync", "Arc", "clone"], [CoreAst.mkExpr(EExt(RERef(false, arg)), null, arg.span)])),
				arcTy,
				arg.span
			);
		}
		if (argTy != null) {
			switch (argTy) {
				case TTyExt(RTRef(false, _, innerTy)) if (isArcSliceType(innerTy)):
					return CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "clone"], [arg])), arcTy, arg.span);
				case TTyExt(RTRef(false, _, innerTy)) if (isVecType(innerTy)):
					var asSlice = CoreAst.mkExpr(ECall(TCTMethod(arg, "as_slice"), []), null, arg.span);
					return CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [asSlice])), arcTy, arg.span);
				case _:
			}
		}
		return CoreAst.mkExpr(EExt(REPathCall(["std", "sync", "Arc", "from"], [arg])), arcTy, arg.span);
	}

	function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (d in file.decls) decls.push(rewriteDecl(d));
		return {
			moduleName: file.moduleName,
			outputPath: file.outputPath,
			isTest: file.isTest,
			headerComments: file.headerComments,
			imports: file.imports,
			requiredHelpers: file.requiredHelpers,
			decls: decls
		};
	}

	function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(sdecl):
				DClass(rewriteStruct(sdecl));
			case DExt(RDImmutableRcStruct(sdecl, derives, useArc)):
				DExt(RDImmutableRcStruct(rewriteStruct(sdecl), derives, useArc));
			case DFunc(fn):
				DFunc(rewriteFunc(fn, "", false));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner)));
			case DExt(RDImplBlock(tn, tps, methods, consts)):
				var nm = [for (m in methods) rewriteFunc(m, tn, m.name == "new" && ctorParams.exists(tn))];
				var nc = [for (f in consts) {
					name: f.name,
					ty: f.ty,
					visibility: f.visibility,
					mutability: f.mutability,
					isStatic: f.isStatic,
					init: f.init == null ? null : rewriteExpr(f.init, tn, new Map(), null),
					span: f.span
				}];
				DExt(RDImplBlock(tn, tps, nm, nc));
			case DExt(RDTraitImpl(tr, tn, tps, methods)):
				DExt(RDTraitImpl(tr, tn, tps, [for (m in methods) rewriteFunc(m, tn, false)]));
			case DExt(RDConstDecl(nm, ty, val, vis)):
				DExt(RDConstDecl(nm, ty, rewriteExpr(val, "", new Map(), null), vis));
			case DExt(RDStaticLazyLock(nm, ty, init, mode, hThreads)):
				DExt(RDStaticLazyLock(nm, ty, rewriteExpr(init, "", new Map(), null), mode, hThreads));
			case _: decl;
		};
	}

	function rewriteStruct(
		sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>
	):TStructDecl<RustStmtExt, RustExprExt, RustTyExt> {
		var isPromotedCtor = ctorParams.exists(sdecl.name);
		var newCtor = sdecl.ctor != null ? rewriteFunc(sdecl.ctor, sdecl.name, isPromotedCtor) : null;
		var newMethods = [for (m in sdecl.methods) rewriteFunc(m, sdecl.name, false)];
		var newStaticMethods = [for (m in sdecl.staticMethods) rewriteFunc(m, sdecl.name, false)];
		var newStatics = [for (f in sdecl.statics) {
			name: f.name,
			ty: f.ty,
			visibility: f.visibility,
			mutability: f.mutability,
			isStatic: f.isStatic,
			init: f.init == null ? null : rewriteExpr(f.init, sdecl.name, new Map(), null),
			span: f.span
		}];
		return {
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
			fields: sdecl.fields,
			methods: newMethods,
			statics: newStatics,
			staticMethods: newStaticMethods,
			span: sdecl.span
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		curStruct:String,
		isPromotedCtor:Bool
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var stripSet:Null<Map<String, TType<RustTyExt>>> = null;
		var intoBindings:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var newParams = fn.params;
		if (isPromotedCtor && ctorParamByIdx.exists(curStruct)) {
			var byIdx = ctorParamByIdx.get(curStruct);
			stripSet = new Map<String, TType<RustTyExt>>();
			newParams = [];
			for (pi in 0...fn.params.length) {
				var p = fn.params[pi];
				if (byIdx != null && byIdx.exists(pi)) {
					var info = byIdx.get(pi);
					var arcTy:TType<RustTyExt> = TTyArray(info.elemTy, true);
					var paramTy:TType<RustTyExt> = info.isPublic
						? TTyNamed("impl Into", "impl Into", [arcTy])
						: arcTy;
					stripSet.set(p.name, arcTy);
					if (info.isPublic) {
						var intoCall = CoreAst.mkExpr(
							ECall(TCTMethod(CoreAst.mkExpr(EIdent(p.name), null, p.span), "into"), []),
							arcTy,
							p.span
						);
						intoBindings.push(SLocal(p.name, arcTy, TMLet, intoCall, p.span));
					}
					newParams.push({
						name: p.name,
						label: p.label,
						ty: paramTy,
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
		var locals = new Map<String, TType<RustTyExt>>();
		for (p in newParams) {
			if (p.ty != null) locals.set(p.name, stripSet != null && stripSet.exists(p.name) ? stripSet.get(p.name) : p.ty);
		}
		var newBody:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
		if (fn.body != null) {
			newBody = [];
			for (b in intoBindings) newBody.push(b);
			for (s in fn.body) newBody.push(rewriteStmt(s, curStruct, locals, stripSet));
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: newParams,
			retType: fn.retType,
			body: newBody,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function cloneLocals(m:Map<String, TType<RustTyExt>>):Map<String, TType<RustTyExt>> {
		var out = new Map<String, TType<RustTyExt>>();
		for (k in m.keys()) {
			var v = m.get(k);
			if (v != null) out.set(k, v);
		}
		return out;
	}

	function rewriteStmt(
		st:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		curStruct:String,
		locals:Map<String, TType<RustTyExt>>,
		stripSet:Null<Map<String, TType<RustTyExt>>>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (st) {
			case SLocal(n, ty, mut, init, span):
				var nextInit = init == null ? null : rewriteExpr(init, curStruct, locals, stripSet);
				if (ty != null) locals.set(n, ty);
				SLocal(n, ty, mut, nextInit, span);
			case SExpr(e, span):
				SExpr(rewriteExpr(e, curStruct, locals, stripSet), span);
			case SReturn(e, span):
				SReturn(e == null ? null : rewriteExpr(e, curStruct, locals, stripSet), span);
			case SAssign(t, op, v, span):
				SAssign(rewriteExpr(t, curStruct, locals, stripSet), op, rewriteExpr(v, curStruct, locals, stripSet), span);
			case SIf(c, tb, eb, span):
				var nc = rewriteExpr(c, curStruct, locals, stripSet);
				var tl = cloneLocals(locals);
				var ntb = [for (s in tb) rewriteStmt(s, curStruct, tl, stripSet)];
				var neb = eb == null ? null : {
					var el = cloneLocals(locals);
					[for (s in eb) rewriteStmt(s, curStruct, el, stripSet)];
				};
				SIf(nc, ntb, neb, span);
			case SWhile(c, b, span):
				var bl = cloneLocals(locals);
				SWhile(rewriteExpr(c, curStruct, locals, stripSet), [for (s in b) rewriteStmt(s, curStruct, bl, stripSet)], span);
			case SDoWhile(b, c, span):
				var bl = cloneLocals(locals);
				SDoWhile([for (s in b) rewriteStmt(s, curStruct, bl, stripSet)], rewriteExpr(c, curStruct, locals, stripSet), span);
			case SForIter(it, src, b, span):
				var nsrc = rewriteExpr(src, curStruct, locals, stripSet);
				var bl = cloneLocals(locals);
				bl.remove(it);
				SForIter(it, nsrc, [for (s in b) rewriteStmt(s, curStruct, bl, stripSet)], span);
			case SForRange(it, s, e, inc, b, span):
				var ns = rewriteExpr(s, curStruct, locals, stripSet);
				var ne = rewriteExpr(e, curStruct, locals, stripSet);
				var bl = cloneLocals(locals);
				bl.remove(it);
				SForRange(it, ns, ne, inc, [for (st2 in b) rewriteStmt(st2, curStruct, bl, stripSet)], span);
			case SBlock(b, span):
				var bl = cloneLocals(locals);
				SBlock([for (s in b) rewriteStmt(s, curStruct, bl, stripSet)], span);
			case SSwitch(subj, arms, defArm, span):
				var ns = rewriteExpr(subj, curStruct, locals, stripSet);
				var na = [for (a in arms) {
					var al = cloneLocals(locals);
					{pattern: a.pattern, guard: a.guard == null ? null : rewriteExpr(a.guard, curStruct, al, stripSet), body: [for (s in a.body) rewriteStmt(s, curStruct, al, stripSet)]};
				}];
				var nd = defArm == null ? null : {
					var dl = cloneLocals(locals);
					[for (s in defArm) rewriteStmt(s, curStruct, dl, stripSet)];
				};
				SSwitch(ns, na, nd, span);
			case STryCatch(tb, en, ct, cb, fb, span):
				var tl = cloneLocals(locals);
				var cl = cloneLocals(locals);
				var fl = cloneLocals(locals);
				STryCatch([for (s in tb) rewriteStmt(s, curStruct, tl, stripSet)], en, ct, [for (s in cb) rewriteStmt(s, curStruct, cl, stripSet)], fb == null ? null : [for (s in fb) rewriteStmt(s, curStruct, fl, stripSet)], span);
			case SExt(RSLetElse(pat, init, eb)):
				var ni = rewriteExpr(init, curStruct, locals, stripSet);
				var el = cloneLocals(locals);
				SExt(RSLetElse(pat, ni, [for (s in eb) rewriteStmt(s, curStruct, el, stripSet)]));
			case SExt(RSMatchArmBlock(pat, g, b)):
				var al = cloneLocals(locals);
				SExt(RSMatchArmBlock(pat, g == null ? null : rewriteExpr(g, curStruct, al, stripSet), [for (s in b) rewriteStmt(s, curStruct, al, stripSet)]));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(rewriteExpr(t, curStruct, locals, stripSet), rewriteExpr(v, curStruct, locals, stripSet)));
			case SExt(RSLoop(b)):
				var bl = cloneLocals(locals);
				SExt(RSLoop([for (s in b) rewriteStmt(s, curStruct, bl, stripSet)]));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, curStruct, locals, stripSet)));
			case SExt(RSThrowPanic(v)):
				SExt(RSThrowPanic(rewriteExpr(v, curStruct, locals, stripSet)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				var tl = cloneLocals(locals);
				var cl = cloneLocals(locals);
				SExt(RSTryCatchPanic([for (s in tb) rewriteStmt(s, curStruct, tl, stripSet)], en, ct, [for (s in cb) rewriteStmt(s, curStruct, cl, stripSet)]));
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				var tl = cloneLocals(locals);
				SExt(RSTryCatchMultiPanic([for (s in tb) rewriteStmt(s, curStruct, tl, stripSet)], [for (c in cs) {
					var cl = cloneLocals(locals);
					{errName: c.errName, catchType: c.catchType, body: [for (s in c.body) rewriteStmt(s, curStruct, cl, stripSet)]};
				}]));
			case SExt(RSRecFn(rn, rp, rr, rb)):
				var rl = cloneLocals(locals);
				for (p in rp) if (p.ty != null) rl.set(p.name, p.ty);
				SExt(RSRecFn(rn, rp, rr, [for (s in rb) rewriteStmt(s, curStruct, rl, stripSet)]));
			case _: st;
		};
	}

	function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		curStruct:String,
		locals:Map<String, TType<RustTyExt>>,
		stripSet:Null<Map<String, TType<RustTyExt>>>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case ECast(inner, targetTy, castKind) if (stripSet != null):
				switch (targetTy) {
					case TTyArray(_, true):
						switch (inner.kind) {
							case EIdent(id) if (stripSet.exists(id)):
								return CoreAst.mkExpr(EIdent(id), stripSet.get(id), e.span);
							case _:
								ECast(rewriteExpr(inner, curStruct, locals, stripSet), targetTy, castKind);
						}
					case _:
						ECast(rewriteExpr(inner, curStruct, locals, stripSet), targetTy, castKind);
				}
			case ECast(inner, targetTy, castKind):
				ECast(rewriteExpr(inner, curStruct, locals, stripSet), targetTy, castKind);
			case ECall(target, args):
				var ctorCls:Null<String> = null;
				switch (target) {
					case TCTStaticMethod(cls, "new"): ctorCls = shortName(cls);
					case TCTNew(cls, _): ctorCls = shortName(cls);
					case _:
				}
				if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
				var nextTarget = switch (target) {
					case TCTMethod(r, nm): TCTMethod(rewriteExpr(r, curStruct, locals, stripSet), nm);
					case TCTClosure(c): TCTClosure(rewriteExpr(c, curStruct, locals, stripSet));
					case _: target;
				};
				var byIdx = ctorCls != null ? ctorParamByIdx.get(ctorCls) : null;
				var nextArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (i in 0...args.length) {
					var a = rewriteExpr(args[i], curStruct, locals, stripSet);
					if (byIdx != null && byIdx.exists(i)) {
						var info = byIdx.get(i);
						nextArgs.push(rewriteCallArg(a, info.elemTy, locals));
					} else {
						nextArgs.push(a);
					}
				}
				ECall(nextTarget, nextArgs);
			case EExt(REPathCall(segs, args)) if (stripSet != null && segs.length == 4 && segs[0] == "std" && segs[1] == "sync" && segs[2] == "Arc" && segs[3] == "from" && args.length == 1):
				switch (args[0].kind) {
					case EIdent(id) if (stripSet.exists(id)):
						return CoreAst.mkExpr(EIdent(id), stripSet.get(id), e.span);
					case _:
						EExt(REPathCall(segs, [rewriteExpr(args[0], curStruct, locals, stripSet)]));
				}
			case EExt(REPathCall(segs, args)):
				var ctorCls:Null<String> = null;
				if (segs.length >= 2 && segs[segs.length - 1] == "new") {
					ctorCls = shortName(segs[segs.length - 2]);
				}
				if (ctorCls == "Self" && curStruct != "") ctorCls = curStruct;
				var byIdx = ctorCls != null ? ctorParamByIdx.get(ctorCls) : null;
				var nextArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (i in 0...args.length) {
					var a = rewriteExpr(args[i], curStruct, locals, stripSet);
					if (byIdx != null && byIdx.exists(i)) {
						var info = byIdx.get(i);
						nextArgs.push(rewriteCallArg(a, info.elemTy, locals));
					} else {
						nextArgs.push(a);
					}
				}
				EExt(REPathCall(segs, nextArgs));
			case EBinary(op, l, r): EBinary(op, rewriteExpr(l, curStruct, locals, stripSet), rewriteExpr(r, curStruct, locals, stripSet));
			case EUnary(op, inner): EUnary(op, rewriteExpr(inner, curStruct, locals, stripSet));
			case EField(t, nm): EField(rewriteExpr(t, curStruct, locals, stripSet), nm);
			case EIndex(t, idx): EIndex(rewriteExpr(t, curStruct, locals, stripSet), rewriteExpr(idx, curStruct, locals, stripSet));
			case ECond(c, t, el): ECond(rewriteExpr(c, curStruct, locals, stripSet), rewriteExpr(t, curStruct, locals, stripSet), rewriteExpr(el, curStruct, locals, stripSet));
			case ERecordLit(tn, fields): ERecordLit(tn, [for (f in fields) {name: f.name, value: rewriteExpr(f.value, curStruct, locals, stripSet)}]);
			case ETupleLit(es): ETupleLit([for (x in es) rewriteExpr(x, curStruct, locals, stripSet)]);
			case EArrayLit(es): EArrayLit([for (x in es) rewriteExpr(x, curStruct, locals, stripSet)]);
			case EBlockExpr(stmts, tail):
				var bl = cloneLocals(locals);
				EBlockExpr([for (s in stmts) rewriteStmt(s, curStruct, bl, stripSet)], tail == null ? null : rewriteExpr(tail, curStruct, bl, stripSet));
			case ELambda(ps, rt, TLBBlock(b)):
				var bl = cloneLocals(locals);
				for (p in ps) if (p.ty != null) bl.set(p.name, p.ty);
				ELambda(ps, rt, TLBBlock([for (s in b) rewriteStmt(s, curStruct, bl, stripSet)]));
			case ELambda(ps, rt, TLBExpr(be)):
				var bl = cloneLocals(locals);
				for (p in ps) if (p.ty != null) bl.set(p.name, p.ty);
				ELambda(ps, rt, TLBExpr(rewriteExpr(be, curStruct, bl, stripSet)));
			case EExt(RERef(m, inner)): EExt(RERef(m, rewriteExpr(inner, curStruct, locals, stripSet)));
			case EExt(REDeref(inner)): EExt(REDeref(rewriteExpr(inner, curStruct, locals, stripSet)));
			case EExt(REClone(inner)): EExt(REClone(rewriteExpr(inner, curStruct, locals, stripSet)));
			case EExt(RETryOp(inner)): EExt(RETryOp(rewriteExpr(inner, curStruct, locals, stripSet)));
			case EExt(RERcRefCellNew(inner)): EExt(RERcRefCellNew(rewriteExpr(inner, curStruct, locals, stripSet)));
			case EExt(REBoxNew(inner)): EExt(REBoxNew(rewriteExpr(inner, curStruct, locals, stripSet)));
			case EExt(REStaticMutexSet(nm, inner)): EExt(REStaticMutexSet(nm, rewriteExpr(inner, curStruct, locals, stripSet)));
			case EExt(REBorrowCall(r, m)): EExt(REBorrowCall(rewriteExpr(r, curStruct, locals, stripSet), m));
			case EExt(REVecMacro(es)): EExt(REVecMacro([for (x in es) rewriteExpr(x, curStruct, locals, stripSet)]));
			case EExt(RESliceLit(es)): EExt(RESliceLit([for (x in es) rewriteExpr(x, curStruct, locals, stripSet)]));
			case EExt(REFormatMacro(fmt, args)): EExt(REFormatMacro(fmt, [for (a in args) rewriteExpr(a, curStruct, locals, stripSet)]));
			case EExt(REIfExpr(c, t, el)): EExt(REIfExpr(rewriteExpr(c, curStruct, locals, stripSet), rewriteExpr(t, curStruct, locals, stripSet), rewriteExpr(el, curStruct, locals, stripSet)));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(rewriteExpr(subj, curStruct, locals, stripSet), [for (a in arms) {
					var al = cloneLocals(locals);
					{pat: a.pat, guard: a.guard == null ? null : rewriteExpr(a.guard, curStruct, al, stripSet), value: rewriteExpr(a.value, curStruct, al, stripSet)};
				}]));
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(rewriteExpr(subj, curStruct, locals, stripSet), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rewriteExpr(a.value, curStruct, locals, stripSet)}]));
			case EExt(REStructLit(tn, fields, spread)):
				EExt(REStructLit(tn, [for (f in fields) {name: f.name, value: rewriteExpr(f.value, curStruct, locals, stripSet)}], spread == null ? null : rewriteExpr(spread, curStruct, locals, stripSet)));
			case EExt(REMoveClosure(ps, rt, b)):
				var bl = cloneLocals(locals);
				for (p in ps) if (p.ty != null) bl.set(p.name, p.ty);
				EExt(REMoveClosure(ps, rt, [for (s in b) rewriteStmt(s, curStruct, bl, stripSet)]));
			case EExt(REBorrowClosure(ps, rt, b)):
				var bl = cloneLocals(locals);
				for (p in ps) if (p.ty != null) bl.set(p.name, p.ty);
				EExt(REBorrowClosure(ps, rt, [for (s in b) rewriteStmt(s, curStruct, bl, stripSet)]));
			case EExt(REUnsafe(b)):
				var bl = cloneLocals(locals);
				EExt(REUnsafe([for (s in b) rewriteStmt(s, curStruct, bl, stripSet)]));
			case EExt(REBlockUnit(b)):
				var bl = cloneLocals(locals);
				EExt(REBlockUnit([for (s in b) rewriteStmt(s, curStruct, bl, stripSet)]));
			case _: e.kind;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}
}

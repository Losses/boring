package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef RcCandidateInfo = {
	sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>,
	derives:Array<String>,
	fieldMap:Map<String, TType<RustTyExt>>,
	useArc:Bool
}

/**
 * Wraps immutable heavy class structs in `pub struct S(std::rc::Rc<SData>);`
 * with `impl std::ops::Deref for S { type Target = SData; ... }`.
 *
 * All eligibility checks are 100% generic:
 * - non-value, non-data class with no type parameters, superclass, or interfaces
 * - non-empty fields, has a `::new` constructor, unique struct name in program
 * - contains at least one heap-allocating field (String, Vec, map/table, Option<heap>,
 *   Box/Rc/Arc, or non-Copy struct) so cloning otherwise heap-allocates
 * - no field mutations (`s.f = ...`, `&mut s.f`, `&mut self` methods, or mutating
 *   method calls on `s.f`) anywhere in the program
 * - no struct-literal construction outside its own `impl S` and no spread syntax
 * - no record destructuring pattern on `S`
 * - not stored in or transitively reachable from any `static` / `const` declaration
 *   (keeps `LazyLock` statics `Send + Sync`)
 */
class RustImmutableRcPass {
	public var lastWrappedCount:Int = 0;
	public var lastWrappedNames:Array<String> = [];
	var curMutSelfMethods:Map<String, Bool> = new Map();
	var convertedStatics:Map<String, Bool> = new Map();

	static final mutatingMethods:Map<String, Bool> = [
		"push" => true,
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
		"push_str" => true,
		"get_mut" => true,
		"set" => true,
		"put" => true,
		"add" => true,
		"delete" => true,
		"resize" => true,
		"dedup" => true,
		"drain" => true,
		"splice" => true,
		"split_off" => true,
		"reserve" => true,
		"shrink_to_fit" => true,
		"replace" => true,
		"take" => true,
		"update" => true,
		"entry" => true,
	];

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustImmutableRcPass();
		var res = pass.runImpl(prog, state);
		if (state != null) {
			state.lastImmutableRcWrappedCount = pass.lastWrappedCount;
			state.lastImmutableRcWrappedNames = pass.lastWrappedNames;
		}
		return res;
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var classCounts = new Map<String, Int>();
		var allStructs = new Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>();
		var structDerives = new Map<String, Array<String>>();
		var unitEnumNames = new Map<String, Bool>();
		var candidates:Array<RcCandidateInfo> = [];

		for (file in prog.files) {
			for (decl in file.decls) {
				collectDecls(decl, classCounts, allStructs, structDerives, unitEnumNames, []);
			}
		}

		var allowThreadLocalStatics = state != null;
		var staticReachable = collectStaticReachableTypes(prog, allStructs, allowThreadLocalStatics);
		curMutSelfMethods = new Map();
		convertedStatics = new Map();
		for (name in allStructs.keys()) {
			var sd = allStructs.get(name);
			if (sd != null) {
				for (m in sd.methods) {
					if (funcHasMutSelf(m)) curMutSelfMethods.set(name + "." + m.name, true);
				}
			}
		}
		var disqualified = new Map<String, Bool>();

		for (file in prog.files) {
			for (decl in file.decls) {
				scanDeclDisqualifications(decl, disqualified, "");
			}
		}

		var vecElemTypes = collectVecElementTypes(prog);
		var wrappedSet = new Map<String, RcCandidateInfo>();
		for (name in allStructs.keys()) {
			if (classCounts.get(name) != 1) continue;
			if (disqualified.exists(name)) continue;
			var sdecl = allStructs.get(name);
			if (sdecl == null) continue;
			if (!isStructCandidate(sdecl)) continue;
			var derives = structDerives.exists(name) ? structDerives.get(name) : [];
			if (derives == null) derives = [];
			if (derives.indexOf("Clone") < 0) continue;
			if (!structHasHeapField(sdecl, allStructs, new Map())) continue;
			if (sdecl.fields.length <= 4 && !structHasDirectAllocField(sdecl)) continue;
			if (vecElemTypes.exists(name) && isCheapUnboxedVecElem(sdecl, allStructs, new Map())) continue;
			var useArc = staticReachable.exists(name);
			if (useArc && !structIsDefinitelySendSync(sdecl, allStructs, unitEnumNames, new Map())) continue;
			var fm = new Map<String, TType<RustTyExt>>();
			for (f in sdecl.fields) {
				fm.set(f.name, f.ty);
			}
			var info:RcCandidateInfo = {
				sdecl: sdecl,
				derives: derives,
				fieldMap: fm,
				useArc: useArc
			};
			candidates.push(info);
			wrappedSet.set(name, info);
		}

		// Do not wrap immutable structs whose fields are all Copy or O(1) refcounted
		// handles (Rc/Arc/already-wrapped Rc structs) with at most 2 non-Copy fields:
		// wrapping them adds a heap allocation per construction to save 1-2 refcount bumps.
		var kept:Array<RcCandidateInfo> = [];
		for (info in candidates) {
			if (!structHasDirectAllocField(info.sdecl) && isFlatCheapRefWrapper(info.sdecl, allStructs, wrappedSet, unitEnumNames)) {
				wrappedSet.remove(info.sdecl.name);
			} else {
				kept.push(info);
			}
		}
		candidates = kept;

		lastWrappedCount = candidates.length;
		lastWrappedNames = [];
		for (c in candidates) {
			lastWrappedNames.push(c.sdecl.name);
		}

		if (candidates.length == 0) {
			return prog;
		}

		if (allowThreadLocalStatics) {
			for (file in prog.files) {
				for (decl in file.decls) {
					markConvertedLazyStatics(decl, allStructs, wrappedSet, state);
				}
			}
		}

		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in prog.files) {
			outFiles.push(rewriteFile(file, wrappedSet, unitEnumNames));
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

	function collectDecls(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		classCounts:Map<String, Int>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		structDerives:Map<String, Array<String>>,
		unitEnumNames:Map<String, Bool>,
		activeDerives:Array<String>
	):Void {
		switch (decl) {
			case DClass(sdecl):
				var prev = classCounts.exists(sdecl.name) ? classCounts.get(sdecl.name) : 0;
				classCounts.set(sdecl.name, (prev == null ? 0 : prev) + 1);
				allStructs.set(sdecl.name, sdecl);
				if (activeDerives.length > 0) {
					var merged = structDerives.exists(sdecl.name) ? structDerives.get(sdecl.name) : [];
					if (merged == null) merged = [];
					for (d in activeDerives) {
						if (merged.indexOf(d) < 0) merged.push(d);
					}
					structDerives.set(sdecl.name, merged);
				}
			case DEnum(edecl):
				var allUnit = true;
				for (v in edecl.variants) {
					if (v.fields.length > 0) {
						allUnit = false;
						break;
					}
				}
				if (allUnit) {
					unitEnumNames.set(edecl.name, true);
				}
			case DExt(RDAttr(attr, inner)):
				var nextDerives = activeDerives.copy();
				switch (attr) {
					case RADerive(traits):
						for (t in traits) {
							if (nextDerives.indexOf(t) < 0) nextDerives.push(t);
						}
					case _:
				}
				collectDecls(inner, classCounts, allStructs, structDerives, unitEnumNames, nextDerives);
			case _:
		}
	}

	function isStructCandidate(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		if (sdecl.isValueType) return false;
		if (sdecl.typeParams.length > 0) return false;
		if (sdecl.superType != null || sdecl.interfaces.length > 0) return false;
		if (sdecl.fields.length == 0) return false;
		if (sdecl.ctor == null) return false;
		if (StringTools.endsWith(sdecl.name, "_Impl_")) return false;
		for (f in sdecl.fields) {
			if (typeMentionsStruct(f.ty, sdecl.name)) return false;
		}
		for (m in sdecl.methods) {
			if (funcHasMutSelf(m)) return false;
		}
		return true;
	}

	function funcHasMutSelf(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		for (p in fn.params) {
			if (p.name == "self" && p.isMutable) return true;
			if (p.name == "self") {
				switch (p.ty) {
					case TTyExt(RTRef(true, _, _)): return true;
					case _:
				}
			}
		}
		return false;
	}

	function isKnownCopyType(
		ty:Null<TType<RustTyExt>>,
		unitEnumNames:Map<String, Bool>
	):Bool {
		if (ty == null) return true;
		return switch (ty) {
			case TTyScalar(TSString | TSBytes): false;
			case TTyScalar(_): true;
			case TTyFloat(_, _): true;
			case TTyExt(RTRef(false, _, _)): true;
			case TTyNullable(inner): isKnownCopyType(inner, unitEnumNames);
			case TTyNamed(_, name, []):
				if (name == "String" || name == "std::string::String") return false;
				unitEnumNames.exists(name);
			case _: false;
		};
	}

	function isHeapType(
		ty:Null<TType<RustTyExt>>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		visiting:Map<String, Bool>
	):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString | TSBytes): true;
			case TTyArray(_, _): true;
			case TTyNullable(inner): isHeapType(inner, allStructs, visiting);
			case TTyTuple(elems):
				for (e in elems) {
					if (isHeapType(e, allStructs, visiting)) return true;
				}
				false;
			case TTyResult(ok, err):
				isHeapType(ok, allStructs, visiting) || isHeapType(err, allStructs, visiting);
			case TTyExt(RTBox(_) | RTRcRefCell(_) | RTArcMutex(_)): true;
			case TTyExt(RTRef(_, _, _)): false;
			case TTyNamed(_, name, args):
				if (
					name == "String"
					|| name == "std::string::String"
					|| name == "Vec"
					|| name == "std::vec::Vec"
					|| name == "HashMap"
					|| name == "std::collections::HashMap"
					|| name == "BoringOrderedMap"
					|| StringTools.endsWith(name, "::BoringOrderedMap")
					|| name == "BTreeMap"
					|| name == "std::collections::BTreeMap"
					|| name == "HashSet"
					|| name == "std::collections::HashSet"
					|| name == "BTreeSet"
					|| name == "std::collections::BTreeSet"
					|| name == "SortedMapTable"
					|| name == "SortedSetTable"
					|| StringTools.endsWith(name, "::SortedMapTable")
					|| StringTools.endsWith(name, "::SortedSetTable")
					|| name == "Box"
					|| name == "std::boxed::Box"
					|| name == "Rc"
					|| name == "std::rc::Rc"
					|| name == "Arc"
					|| name == "std::sync::Arc"
				) {
					return true;
				}
				for (a in args) {
					if (isHeapType(a, allStructs, visiting)) return true;
				}
				if (allStructs.exists(name) && !visiting.exists(name)) {
					var s = allStructs.get(name);
					if (s != null) {
						return structHasHeapField(s, allStructs, visiting);
					}
				}
				false;
			case _: false;
		};
	}

	function structHasHeapField(
		sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		visiting:Map<String, Bool>
	):Bool {
		if (visiting.exists(sdecl.name)) return false;
		visiting.set(sdecl.name, true);
		for (f in sdecl.fields) {
			if (isHeapType(f.ty, allStructs, visiting)) {
				visiting.remove(sdecl.name);
				return true;
			}
		}
		visiting.remove(sdecl.name);
		return false;
	}

	function structHasDirectAllocField(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		for (f in sdecl.fields) {
			if (isDirectAllocType(f.ty)) {
				return true;
			}
		}
		return false;
	}

	function isFlatCheapRefWrapper(
		sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>
	):Bool {
		var nonCopyCount = 0;
		for (f in sdecl.fields) {
			if (isKnownCopyType(f.ty, unitEnumNames)) continue;
			if (!isHeapType(f.ty, allStructs, new Map())) {
				// Still check it isn't an unknown external non-Copy type
				var isKnownFlat = switch (f.ty) {
					case TTyNamed(_, nm, []): allStructs.exists(nm) || unitEnumNames.exists(nm);
					case TTyNullable(TTyNamed(_, nm, [])): allStructs.exists(nm) || unitEnumNames.exists(nm);
					case _: false;
				};
				if (isKnownFlat) continue;
			}
			if (isO1RefCountType(f.ty, wrappedSet, unitEnumNames)) {
				nonCopyCount = nonCopyCount + 1;
				if (nonCopyCount > 2) return false;
			} else {
				return false;
			}
		}
		return true;
	}

	function isO1RefCountType(
		ty:Null<TType<RustTyExt>>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>
	):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, true): true;
			case TTyNullable(inner):
				isKnownCopyType(inner, unitEnumNames) || isO1RefCountType(inner, wrappedSet, unitEnumNames);
			case TTyNamed(_, name, _):
				name == "Rc"
				|| name == "std::rc::Rc"
				|| name == "Arc"
				|| name == "std::sync::Arc"
				|| wrappedSet.exists(name);
			case _: false;
		};
	}

	function isCheapUnboxedVecElem(
		sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		visiting:Map<String, Bool>
	):Bool {
		if (structHasNonStringHeapField(sdecl, allStructs, visiting)) return false;
		var optStrings = 0;
		for (f in sdecl.fields) {
			switch (f.ty) {
				case TTyScalar(TSString):
					return false;
				case TTyNamed(_, name, _) if (name == "String" || name == "std::string::String"):
					return false;
				case TTyNullable(TTyScalar(TSString)):
					optStrings++;
				case TTyNullable(TTyNamed(_, name, _)) if (name == "String" || name == "std::string::String"):
					optStrings++;
				case TTyNamed(_, name, _):
					if (allStructs.exists(name)) {
						var sub = allStructs.get(name);
						if (sub != null && structHasHeapField(sub, allStructs, new Map())) {
							return false;
						}
					}
				case _:
			}
		}
		return optStrings <= 1;
	}

	function structHasNonStringHeapField(
		sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		visiting:Map<String, Bool>
	):Bool {
		if (visiting.exists(sdecl.name)) return false;
		visiting.set(sdecl.name, true);
		for (f in sdecl.fields) {
			if (isNonStringHeapType(f.ty, allStructs, visiting)) {
				visiting.remove(sdecl.name);
				return true;
			}
		}
		visiting.remove(sdecl.name);
		return false;
	}

	function isNonStringHeapType(
		ty:Null<TType<RustTyExt>>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		visiting:Map<String, Bool>
	):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): false;
			case TTyScalar(TSBytes): true;
			case TTyArray(_, _): true;
			case TTyNullable(inner): isNonStringHeapType(inner, allStructs, visiting);
			case TTyTuple(elems):
				for (e in elems) {
					if (isNonStringHeapType(e, allStructs, visiting)) return true;
				}
				false;
			case TTyResult(ok, err):
				isNonStringHeapType(ok, allStructs, visiting) || isNonStringHeapType(err, allStructs, visiting);
			case TTyExt(RTBox(_) | RTRcRefCell(_) | RTArcMutex(_)): true;
			case TTyExt(RTRef(_, _, _)): false;
			case TTyNamed(_, name, args):
				if (name == "String" || name == "std::string::String") return false;
				if (
					name == "Vec"
					|| name == "std::vec::Vec"
					|| name == "HashMap"
					|| name == "std::collections::HashMap"
					|| name == "BoringOrderedMap"
					|| StringTools.endsWith(name, "::BoringOrderedMap")
					|| name == "BTreeMap"
					|| name == "std::collections::BTreeMap"
					|| name == "HashSet"
					|| name == "std::collections::HashSet"
					|| name == "BTreeSet"
					|| name == "std::collections::BTreeSet"
					|| name == "SortedMapTable"
					|| name == "SortedSetTable"
					|| StringTools.endsWith(name, "::SortedMapTable")
					|| StringTools.endsWith(name, "::SortedSetTable")
					|| name == "Box"
					|| name == "std::boxed::Box"
					|| name == "Rc"
					|| name == "std::rc::Rc"
					|| name == "Arc"
					|| name == "std::sync::Arc"
				) {
					return true;
				}
				for (a in args) {
					if (isNonStringHeapType(a, allStructs, visiting)) return true;
				}
				if (allStructs.exists(name) && !visiting.exists(name)) {
					var s = allStructs.get(name);
					if (s != null) {
						return structHasNonStringHeapField(s, allStructs, visiting);
					}
				}
				false;
			case _: false;
		};
	}

	function collectVecElementTypes(prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Map<String, Bool> {
		var out = new Map<String, Bool>();
		for (file in prog.files) {
			for (decl in file.decls) {
				scanDeclVecElems(decl, out);
			}
		}
		return out;
	}

	function scanTypeVecElems(ty:Null<TType<RustTyExt>>, out:Map<String, Bool>):Void {
		if (ty == null) return;
		switch (ty) {
			case TTyArray(elem, _):
				var nm = unwrapStructName(elem);
				if (nm != null) out.set(nm, true);
				scanTypeVecElems(elem, out);
			case TTyNamed(_, name, args):
				if ((name == "Vec" || name == "std::vec::Vec") && args.length > 0) {
					var nm = unwrapStructName(args[0]);
					if (nm != null) out.set(nm, true);
				}
				for (a in args) scanTypeVecElems(a, out);
			case TTyNullable(inner):
				scanTypeVecElems(inner, out);
			case TTyTuple(elems):
				for (e in elems) scanTypeVecElems(e, out);
			case TTyResult(ok, err):
				scanTypeVecElems(ok, out);
				scanTypeVecElems(err, out);
			case TTyExt(RTRef(_, _, inner) | RTBox(inner) | RTRcRefCell(inner) | RTArcMutex(inner) | RTSlice(_, inner)):
				scanTypeVecElems(inner, out);
			case _:
		}
	}

	function scanDeclVecElems(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		switch (decl) {
			case DClass(s):
				for (f in s.fields) scanTypeVecElems(f.ty, out);
				for (st in s.statics) scanTypeVecElems(st.ty, out);
				if (s.ctor != null) scanFuncVecElems(s.ctor, out);
				for (m in s.methods) scanFuncVecElems(m, out);
				for (sm in s.staticMethods) scanFuncVecElems(sm, out);
			case DEnum(e):
				for (v in e.variants) {
					for (vf in v.fields) scanTypeVecElems(vf.ty, out);
				}
			case DFunc(fn):
				scanFuncVecElems(fn, out);
			case DExt(RDAttr(_, inner)):
				scanDeclVecElems(inner, out);
			case _:
		}
	}

	function scanFuncVecElems(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>, out:Map<String, Bool>):Void {
		for (p in fn.params) scanTypeVecElems(p.ty, out);
		scanTypeVecElems(fn.retType, out);
	}

	function isDirectAllocType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case TTyArray(_, false): true;
			case TTyNullable(inner): isDirectAllocType(inner);
			case TTyTuple(elems):
				for (e in elems) {
					if (isDirectAllocType(e)) return true;
				}
				false;
			case TTyResult(ok, err): isDirectAllocType(ok) || isDirectAllocType(err);
			case TTyExt(RTBox(_)): true;
			case TTyNamed(_, name, _):
				name == "String"
				|| name == "std::string::String"
				|| name == "Vec"
				|| name == "std::vec::Vec"
				|| name == "HashMap"
				|| name == "std::collections::HashMap"
				|| name == "BoringOrderedMap"
				|| StringTools.endsWith(name, "::BoringOrderedMap")
				|| name == "BTreeMap"
				|| name == "std::collections::BTreeMap"
				|| name == "HashSet"
				|| name == "std::collections::HashSet"
				|| name == "BTreeSet"
				|| name == "std::collections::BTreeSet"
				|| name == "Box"
				|| name == "std::boxed::Box";
			case _: false;
		};
	}

	function isDefinitelySendSync(
		ty:Null<TType<RustTyExt>>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		unitEnumNames:Map<String, Bool>,
		visiting:Map<String, Bool>
	):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(_): true;
			case TTyFloat(_, _): true;
			case TTyArray(elem, _): isDefinitelySendSync(elem, allStructs, unitEnumNames, visiting);
			case TTyNullable(inner): isDefinitelySendSync(inner, allStructs, unitEnumNames, visiting);
			case TTyTuple(elems):
				for (e in elems) {
					if (!isDefinitelySendSync(e, allStructs, unitEnumNames, visiting)) return false;
				}
				true;
			case TTyResult(ok, err):
				isDefinitelySendSync(ok, allStructs, unitEnumNames, visiting)
				&& isDefinitelySendSync(err, allStructs, unitEnumNames, visiting);
			case TTyExt(RTRef(_, _, inner) | RTBox(inner) | RTArcMutex(inner) | RTSlice(_, inner)):
				isDefinitelySendSync(inner, allStructs, unitEnumNames, visiting);
			case TTyExt(RTRcRefCell(_)): false;
			case TTyNamed(_, name, args):
				if (
					name == "Rc"
					|| name == "std::rc::Rc"
					|| name == "RefCell"
					|| name == "std::cell::RefCell"
					|| name == "Cell"
					|| name == "std::cell::Cell"
					|| name == "SortedMapTable"
					|| name == "SortedSetTable"
					|| StringTools.endsWith(name, "::SortedMapTable")
					|| StringTools.endsWith(name, "::SortedSetTable")
					|| name.indexOf("FnMut") >= 0
					|| name.indexOf("dyn ") >= 0
				) {
					return false;
				}
				if (
					name == "String"
					|| name == "std::string::String"
					|| name == "bool"
					|| name == "i8"
					|| name == "i16"
					|| name == "i32"
					|| name == "i64"
					|| name == "i128"
					|| name == "isize"
					|| name == "u8"
					|| name == "u16"
					|| name == "u32"
					|| name == "u64"
					|| name == "u128"
					|| name == "usize"
					|| name == "f32"
					|| name == "f64"
					|| name == "char"
					|| name == "()"
				) {
					return args.length == 0;
				}
				if (
					name == "Vec"
					|| name == "std::vec::Vec"
					|| name == "Option"
					|| name == "std::option::Option"
					|| name == "Result"
					|| name == "std::result::Result"
					|| name == "Box"
					|| name == "std::boxed::Box"
					|| name == "Arc"
					|| name == "std::sync::Arc"
					|| name == "HashMap"
					|| name == "std::collections::HashMap"
					|| name == "BoringOrderedMap"
					|| StringTools.endsWith(name, "::BoringOrderedMap")
					|| name == "BTreeMap"
					|| name == "std::collections::BTreeMap"
					|| name == "HashSet"
					|| name == "std::collections::HashSet"
					|| name == "BTreeSet"
					|| name == "std::collections::BTreeSet"
				) {
					for (a in args) {
						if (!isDefinitelySendSync(a, allStructs, unitEnumNames, visiting)) return false;
					}
					return true;
				}
				if (args.length == 0 && unitEnumNames.exists(name)) return true;
				if (allStructs.exists(name)) {
					var s = allStructs.get(name);
					if (s != null) {
						return structIsDefinitelySendSync(s, allStructs, unitEnumNames, visiting);
					}
				}
				false;
			case _: false;
		};
	}

	function structIsDefinitelySendSync(
		sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		unitEnumNames:Map<String, Bool>,
		visiting:Map<String, Bool>
	):Bool {
		if (visiting.exists(sdecl.name)) return true;
		visiting.set(sdecl.name, true);
		for (f in sdecl.fields) {
			if (!isDefinitelySendSync(f.ty, allStructs, unitEnumNames, visiting)) {
				visiting.remove(sdecl.name);
				return false;
			}
		}
		visiting.remove(sdecl.name);
		return true;
	}

	function typeMentionsStruct(ty:Null<TType<RustTyExt>>, name:String):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNamed(_, n, args):
				if (n == name) return true;
				for (a in args) if (typeMentionsStruct(a, name)) return true;
				false;
			case TTyArray(e, _) | TTyNullable(e): typeMentionsStruct(e, name);
			case TTyTuple(elems):
				for (e in elems) if (typeMentionsStruct(e, name)) return true;
				false;
			case TTyResult(ok, err): typeMentionsStruct(ok, name) || typeMentionsStruct(err, name);
			case TTyExt(RTRef(_, _, i) | RTBox(i) | RTRcRefCell(i) | RTArcMutex(i) | RTSlice(_, i)):
				typeMentionsStruct(i, name);
			case _: false;
		};
	}

	function collectTypeNames(ty:Null<TType<RustTyExt>>, out:Array<String>):Void {
		if (ty == null) return;
		switch (ty) {
			case TTyNamed(_, n, args):
				if (out.indexOf(n) < 0) out.push(n);
				for (a in args) collectTypeNames(a, out);
			case TTyArray(e, _) | TTyNullable(e): collectTypeNames(e, out);
			case TTyTuple(elems):
				for (e in elems) collectTypeNames(e, out);
			case TTyResult(ok, err):
				collectTypeNames(ok, out);
				collectTypeNames(err, out);
			case TTyExt(RTRef(_, _, i) | RTBox(i) | RTRcRefCell(i) | RTArcMutex(i) | RTSlice(_, i)):
				collectTypeNames(i, out);
			case _:
		}
	}

	function collectStaticReachableTypes(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		allowThreadLocalStatics:Bool
	):Map<String, Bool> {
		var queue:Array<String> = [];
		var seen = new Map<String, Bool>();
		var pushType = function(ty:Null<TType<RustTyExt>>):Void {
			var names:Array<String> = [];
			collectTypeNames(ty, names);
			for (n in names) {
				if (!seen.exists(n)) {
					seen.set(n, true);
					queue.push(n);
				}
			}
		};
		for (file in prog.files) {
			for (decl in file.decls) {
				scanDeclForStatics(decl, pushType, allowThreadLocalStatics);
			}
		}
		var qi = 0;
		while (qi < queue.length) {
			var n = queue[qi];
			qi = qi + 1;
			if (allStructs.exists(n)) {
				var s = allStructs.get(n);
				if (s != null) {
					for (f in s.fields) {
						pushType(f.ty);
					}
				}
			}
		}
		return seen;
	}

	function scanDeclForStatics(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		pushType:Null<TType<RustTyExt>>->Void,
		allowThreadLocalStatics:Bool
	):Void {
		switch (decl) {
			case DConst(field):
				pushType(field.ty);
			case DExt(RDStaticLazyLock(_, ty, _, mode, _)):
				if (!allowThreadLocalStatics || mode != RSMImmutableLazy) {
					pushType(ty);
				}
			case DExt(RDConstDecl(_, ty, _, _)):
				pushType(ty);
			case DClass(sdecl):
				for (sf in sdecl.statics) {
					pushType(sf.ty);
				}
			case DExt(RDAttr(_, inner)):
				scanDeclForStatics(inner, pushType, allowThreadLocalStatics);
			case _:
		}
	}

	function markConvertedLazyStatics(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		wrappedSet:Map<String, RcCandidateInfo>,
		state:Null<RustPassState>
	):Void {
		switch (decl) {
			case DExt(RDStaticLazyLock(name, ty, _, mode, _)) if (mode == RSMImmutableLazy):
				if (typeReachesRcStruct(ty, allStructs, wrappedSet)) {
					convertedStatics.set(name, true);
					if (state != null) {
						state.threadLocalStatics.set(name, true);
					}
				}
			case DExt(RDAttr(_, inner)):
				markConvertedLazyStatics(inner, allStructs, wrappedSet, state);
			case _:
		}
	}

	function typeReachesRcStruct(
		ty:Null<TType<RustTyExt>>,
		allStructs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		wrappedSet:Map<String, RcCandidateInfo>
	):Bool {
		var names:Array<String> = [];
		collectTypeNames(ty, names);
		var seen = new Map<String, Bool>();
		var qi = 0;
		while (qi < names.length) {
			var n = names[qi];
			qi = qi + 1;
			if (seen.exists(n)) continue;
			seen.set(n, true);
			if (wrappedSet.exists(n)) {
				var info = wrappedSet.get(n);
				if (info != null && !info.useArc) {
					return true;
				}
			}
			if (allStructs.exists(n)) {
				var s = allStructs.get(n);
				if (s != null) {
					for (f in s.fields) {
						collectTypeNames(f.ty, names);
					}
				}
			}
		}
		return false;
	}

	function unwrapStructName(ty:Null<TType<RustTyExt>>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNamed(_, name, []): name;
			case TTyExt(RTRef(_, _, inner)): unwrapStructName(inner);
			case _: null;
		};
	}

	function scanDeclDisqualifications(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		disqualified:Map<String, Bool>,
		currentStruct:String
	):Void {
		switch (decl) {
			case DClass(sdecl):
				if (sdecl.ctor != null) scanFuncDisq(sdecl.ctor, disqualified, sdecl.name);
				for (m in sdecl.methods) scanFuncDisq(m, disqualified, sdecl.name);
				for (sm in sdecl.staticMethods) scanFuncDisq(sm, disqualified, sdecl.name);
				for (f in sdecl.fields) {
					if (f.init != null) scanExprDisq(f.init, disqualified, sdecl.name);
				}
			case DFunc(fn):
				scanFuncDisq(fn, disqualified, currentStruct);
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in helpers) scanFuncDisq(h, disqualified, currentStruct);
				for (sh in staticHelpers) scanFuncDisq(sh, disqualified, currentStruct);
				for (tc in cases) scanStmtsDisq(tc.body, disqualified, currentStruct);
			case DExt(RDAttr(_, inner)):
				scanDeclDisqualifications(inner, disqualified, currentStruct);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					if (funcHasMutSelf(m)) disqualified.set(typeName, true);
					scanFuncDisq(m, disqualified, typeName);
				}
			case DExt(RDTraitImpl(_, typeName, _, methods)):
				for (m in methods) {
					if (funcHasMutSelf(m)) disqualified.set(typeName, true);
					scanFuncDisq(m, disqualified, typeName);
				}
			case DExt(RDStaticLazyLock(_, _, init, _, _)):
				scanExprDisq(init, disqualified, "");
			case DExt(RDConstDecl(_, _, val, _)):
				scanExprDisq(val, disqualified, "");
			case _:
		}
	}

	function scanFuncDisq(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		disqualified:Map<String, Bool>,
		currentStruct:String
	):Void {
		if (fn.body != null) scanStmtsDisq(fn.body, disqualified, currentStruct);
	}

	function scanStmtsDisq(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		disqualified:Map<String, Bool>,
		currentStruct:String
	):Void {
		for (s in stmts) scanStmtDisq(s, disqualified, currentStruct);
	}

	function scanStmtDisq(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		disqualified:Map<String, Bool>,
		currentStruct:String
	):Void {
		switch (stmt) {
			case SLocal(_, _, _, init, _):
				if (init != null) scanExprDisq(init, disqualified, currentStruct);
			case SAssign(target, _, val, _):
				disqualifyFieldChain(target, disqualified, currentStruct);
				scanExprDisq(target, disqualified, currentStruct);
				scanExprDisq(val, disqualified, currentStruct);
			case SExpr(e, _) | SReturn(e, _) | SThrow(e, _):
				if (e != null) scanExprDisq(e, disqualified, currentStruct);
			case SIf(cond, thenBody, elseBody, _):
				scanExprDisq(cond, disqualified, currentStruct);
				scanStmtsDisq(thenBody, disqualified, currentStruct);
				if (elseBody != null) scanStmtsDisq(elseBody, disqualified, currentStruct);
			case SWhile(cond, body, _) | SDoWhile(body, cond, _):
				scanExprDisq(cond, disqualified, currentStruct);
				scanStmtsDisq(body, disqualified, currentStruct);
			case SForIter(_, iter, body, _):
				scanExprDisq(iter, disqualified, currentStruct);
				scanStmtsDisq(body, disqualified, currentStruct);
			case SForRange(_, start, end, _, body, _):
				scanExprDisq(start, disqualified, currentStruct);
				scanExprDisq(end, disqualified, currentStruct);
				scanStmtsDisq(body, disqualified, currentStruct);
			case SSwitch(subject, arms, defaultBody, _):
				scanExprDisq(subject, disqualified, currentStruct);
				for (a in arms) {
					scanPatDisq(a.pattern, subject.ty, disqualified);
					if (a.guard != null) scanExprDisq(a.guard, disqualified, currentStruct);
					scanStmtsDisq(a.body, disqualified, currentStruct);
				}
				if (defaultBody != null) scanStmtsDisq(defaultBody, disqualified, currentStruct);
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				scanStmtsDisq(tryBody, disqualified, currentStruct);
				scanStmtsDisq(catchBody, disqualified, currentStruct);
				if (finallyBody != null) scanStmtsDisq(finallyBody, disqualified, currentStruct);
			case SBlock(body, _):
				scanStmtsDisq(body, disqualified, currentStruct);
			case SBreak(_) | SContinue(_) | SComment(_):
			case SExt(RSMutAssign(target, val)):
				disqualifyFieldChain(target, disqualified, currentStruct);
				scanExprDisq(target, disqualified, currentStruct);
				scanExprDisq(val, disqualified, currentStruct);
			case SExt(RSLetElse(pat, init, elseBody)):
				scanPatDisq(pat, init.ty, disqualified);
				scanExprDisq(init, disqualified, currentStruct);
				scanStmtsDisq(elseBody, disqualified, currentStruct);
			case SExt(RSMatchArmBlock(pat, guard, body)):
				scanPatDisq(pat, null, disqualified);
				if (guard != null) scanExprDisq(guard, disqualified, currentStruct);
				scanStmtsDisq(body, disqualified, currentStruct);
			case SExt(RSLoop(body)):
				scanStmtsDisq(body, disqualified, currentStruct);
			case SExt(RSExprTail(e) | RSThrowPanic(e)):
				scanExprDisq(e, disqualified, currentStruct);
			case SExt(RSTryCatchPanic(tryBody, _, _, catchBody)):
				scanStmtsDisq(tryBody, disqualified, currentStruct);
				scanStmtsDisq(catchBody, disqualified, currentStruct);
			case SExt(RSTryCatchMultiPanic(tryBody, catches)):
				scanStmtsDisq(tryBody, disqualified, currentStruct);
				for (c in catches) scanStmtsDisq(c.body, disqualified, currentStruct);
			case SExt(RSRecFn(_, _, _, b)):
				scanStmtsDisq(b, disqualified, currentStruct);
		}
	}

	function scanPatDisq(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		subjTy:Null<TType<RustTyExt>>,
		disqualified:Map<String, Bool>
	):Void {
		switch (pat) {
			case PRecord(_):
				var tn = unwrapStructName(subjTy);
				if (tn != null) disqualified.set(tn, true);
			case POr(pats):
				for (p in pats) scanPatDisq(p, subjTy, disqualified);
			case PEnum(_, _, args):
				for (a in args) scanPatDisq(a, null, disqualified);
			case _:
		}
	}

	function disqualifyFieldChain(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		disqualified:Map<String, Bool>,
		currentStruct:String = ""
	):Void {
		var cur = expr;
		while (cur != null) {
			switch (cur.kind) {
				case EField(obj, _):
					var tn = unwrapStructName(obj.ty);
					if (tn == "Self" && currentStruct != "") tn = currentStruct;
					if (tn != null) disqualified.set(tn, true);
					cur = obj;
				case EIndex(recv, _):
					cur = recv;
				case EExt(REDeref(inner) | REClone(inner)):
					cur = inner;
				case _:
					cur = null;
			}
		}
	}

	function isInteriorMutableBorrowRecv(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRcRefCell(_)): true;
			case TTyFn(_, _): true;
			case TTyNamed(_, name, _):
				name == "RefCell"
				|| name == "std::cell::RefCell"
				|| name == "Rc"
				|| name == "std::rc::Rc";
			case _: false;
		};
	}

	function scanExprDisq(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		disqualified:Map<String, Bool>,
		currentStruct:String
	):Void {
		if (expr == null) return;
		switch (expr.kind) {
			case EField(target, _):
				scanExprDisq(target, disqualified, currentStruct);
			case EIndex(recv, idx):
				scanExprDisq(recv, disqualified, currentStruct);
				scanExprDisq(idx, disqualified, currentStruct);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, methodName):
						var recvStruct = unwrapStructName(recv.ty);
						if (mutatingMethods.exists(methodName) || (recvStruct != null && curMutSelfMethods.exists(recvStruct + "." + methodName))) {
							disqualifyFieldChain(recv, disqualified, currentStruct);
						}
						scanExprDisq(recv, disqualified, currentStruct);
					case TCTClosure(callee):
						scanExprDisq(callee, disqualified, currentStruct);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
				}
				for (a in args) scanExprDisq(a, disqualified, currentStruct);
			case EBinary(_, lhs, rhs):
				scanExprDisq(lhs, disqualified, currentStruct);
				scanExprDisq(rhs, disqualified, currentStruct);
			case EUnary(_, operand):
				scanExprDisq(operand, disqualified, currentStruct);
			case ECond(cond, t, f):
				scanExprDisq(cond, disqualified, currentStruct);
				scanExprDisq(t, disqualified, currentStruct);
				scanExprDisq(f, disqualified, currentStruct);
			case ECast(inner, _, _):
				scanExprDisq(inner, disqualified, currentStruct);
			case EArrayLit(elems) | ETupleLit(elems):
				for (e in elems) scanExprDisq(e, disqualified, currentStruct);
			case ERecordLit(typeName, fields):
				for (f in fields) scanExprDisq(f.value, disqualified, currentStruct);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): scanExprDisq(e, disqualified, currentStruct);
					case TLBBlock(stmts): scanStmtsDisq(stmts, disqualified, currentStruct);
				}
			case EBlockExpr(stmts, tail):
				scanStmtsDisq(stmts, disqualified, currentStruct);
				if (tail != null) scanExprDisq(tail, disqualified, currentStruct);
			case EExt(RERef(isMut, inner)):
				if (isMut) {
					disqualifyFieldChain(inner, disqualified, currentStruct);
				}
				scanExprDisq(inner, disqualified, currentStruct);
			case EExt(REDeref(inner) | REClone(inner) | RETryOp(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | REVecWithCapacity(inner)):
				scanExprDisq(inner, disqualified, currentStruct);
			case EExt(REBorrowCall(recv, isMut)):
				if (isMut && !isInteriorMutableBorrowRecv(recv.ty)) {
					switch (recv.kind) {
						case EField(obj, _):
							var tn = unwrapStructName(obj.ty);
							if (tn != null) disqualified.set(tn, true);
						case _:
					}
				}
				scanExprDisq(recv, disqualified, currentStruct);
			case EExt(REMoveClosure(_, _, body) | REBorrowClosure(_, _, body) | REUnsafe(body) | REBlockUnit(body)):
				scanStmtsDisq(body, disqualified, currentStruct);
			case EExt(REVecMacro(elems) | RESliceLit(elems)):
				for (e in elems) scanExprDisq(e, disqualified, currentStruct);
			case EExt(REFormatMacro(_, args) | REPathCall(_, args)):
				for (a in args) scanExprDisq(a, disqualified, currentStruct);
			case EExt(REMatchArm(subj, arms)):
				scanExprDisq(subj, disqualified, currentStruct);
				for (a in arms) {
					scanPatDisq(a.pat, subj.ty, disqualified);
					if (a.guard != null) scanExprDisq(a.guard, disqualified, currentStruct);
					scanExprDisq(a.value, disqualified, currentStruct);
				}
			case EExt(REStructEnumMatch(subj, arms)):
				scanExprDisq(subj, disqualified, currentStruct);
				for (a in arms) scanExprDisq(a.value, disqualified, currentStruct);
			case EExt(REIfExpr(cond, t, e)):
				scanExprDisq(cond, disqualified, currentStruct);
				scanExprDisq(t, disqualified, currentStruct);
				scanExprDisq(e, disqualified, currentStruct);
			case EExt(REStructLit(typeName, fields, spread)):
				var resolved = typeName == "Self" ? currentStruct : typeName;
				if (spread != null) {
					disqualified.set(resolved, true);
				}
				for (f in fields) scanExprDisq(f.value, disqualified, currentStruct);
				if (spread != null) scanExprDisq(spread, disqualified, currentStruct);
			case EExt(REStaticMutexSet(_, val)):
				scanExprDisq(val, disqualified, currentStruct);
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _) | EExt(REStaticMutexGet(_)):
		}
	}

	function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (decl in file.decls) {
			outDecls.push(rewriteDecl(decl, wrappedSet, unitEnumNames, ""));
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
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>,
		currentStruct:String
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(sdecl):
				var rewritten = rewriteStructDecl(sdecl, wrappedSet, unitEnumNames);
				if (wrappedSet.exists(sdecl.name)) {
					var info = wrappedSet.get(sdecl.name);
					DExt(RDImmutableRcStruct(rewritten, [], info != null && info.useArc));
				} else {
					DClass(rewritten);
				}
			case DExt(RDAttr(RADerive(derives), DClass(sdecl))):
				var rewritten = rewriteStructDecl(sdecl, wrappedSet, unitEnumNames);
				if (wrappedSet.exists(sdecl.name)) {
					var info = wrappedSet.get(sdecl.name);
					DExt(RDImmutableRcStruct(rewritten, derives, info != null && info.useArc));
				} else {
					DExt(RDAttr(RADerive(derives), DClass(rewritten)));
				}
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, rewriteDecl(inner, wrappedSet, unitEnumNames, currentStruct)));
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				var outMethods = [for (m in methods) rewriteFunc(m, wrappedSet, unitEnumNames, typeName)];
				DExt(RDImplBlock(typeName, typeParams, outMethods, consts));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				var outMethods = [for (m in methods) rewriteFunc(m, wrappedSet, unitEnumNames, typeName)];
				DExt(RDTraitImpl(traitName, typeName, typeParams, outMethods));
			case DFunc(fn):
				DFunc(rewriteFunc(fn, wrappedSet, unitEnumNames, currentStruct));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var outHelpers = [for (h in helpers) rewriteFunc(h, wrappedSet, unitEnumNames, currentStruct)];
				var outStatic = [for (sh in staticHelpers) rewriteFunc(sh, wrappedSet, unitEnumNames, currentStruct)];
				var outCases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [
					for (tc in cases) {
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rewriteStmts(tc.body, wrappedSet, unitEnumNames, currentStruct),
						span: tc.span
					}
				];
				DTestSuite(name, outHelpers, outStatic, outCases, span);
			case DExt(RDStaticLazyLock(name, ty, init, mode, htt)):
				var newInit = rewriteExpr(init, wrappedSet, unitEnumNames, currentStruct, false);
				var newMode = convertedStatics.exists(name) ? RSMThreadAffine : mode;
				DExt(RDStaticLazyLock(name, ty, newInit, newMode, htt));
			case _:
				decl;
		};
	}

	function rewriteStructDecl(
		sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>
	):TStructDecl<RustStmtExt, RustExprExt, RustTyExt> {
		var outCtor = sdecl.ctor == null ? null : rewriteFunc(sdecl.ctor, wrappedSet, unitEnumNames, sdecl.name);
		var outMethods = [for (m in sdecl.methods) rewriteFunc(m, wrappedSet, unitEnumNames, sdecl.name)];
		var outStaticMethods = [for (sm in sdecl.staticMethods) rewriteFunc(sm, wrappedSet, unitEnumNames, sdecl.name)];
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
			ctor: outCtor,
			fields: sdecl.fields,
			methods: outMethods,
			statics: sdecl.statics,
			staticMethods: outStaticMethods,
			span: sdecl.span
		};
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>,
		currentStruct:String
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: rewriteStmts(fn.body, wrappedSet, unitEnumNames, currentStruct),
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>,
		currentStruct:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			out.push(rewriteStmt(s, wrappedSet, unitEnumNames, currentStruct));
		}
		return out;
	}

	function rewriteStmt(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>,
		currentStruct:String
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mut, init, span):
				var ni = init == null ? null : rewriteExpr(init, wrappedSet, unitEnumNames, currentStruct, false);
				SLocal(name, ty, mut, ni, span);
			case SAssign(target, op, val, span):
				SAssign(
					rewriteExpr(target, wrappedSet, unitEnumNames, currentStruct, true),
					op,
					rewriteExpr(val, wrappedSet, unitEnumNames, currentStruct, false),
					span
				);
			case SExpr(e, span):
				SExpr(rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, true), span);
			case SReturn(e, span):
				SReturn(e == null ? null : rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false), span);
			case SThrow(e, span):
				SThrow(rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false), span);
			case SIf(cond, thenBody, elseBody, span):
				SIf(
					rewriteExpr(cond, wrappedSet, unitEnumNames, currentStruct, false),
					rewriteStmts(thenBody, wrappedSet, unitEnumNames, currentStruct),
					elseBody == null ? null : rewriteStmts(elseBody, wrappedSet, unitEnumNames, currentStruct),
					span
				);
			case SWhile(cond, body, span):
				SWhile(
					rewriteExpr(cond, wrappedSet, unitEnumNames, currentStruct, false),
					rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct),
					span
				);
			case SDoWhile(body, cond, span):
				SDoWhile(
					rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct),
					rewriteExpr(cond, wrappedSet, unitEnumNames, currentStruct, false),
					span
				);
			case SForIter(itemName, iter, body, span):
				SForIter(
					itemName,
					rewriteExpr(iter, wrappedSet, unitEnumNames, currentStruct, false),
					rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct),
					span
				);
			case SForRange(itemName, start, end, inclusive, body, span):
				SForRange(
					itemName,
					rewriteExpr(start, wrappedSet, unitEnumNames, currentStruct, false),
					rewriteExpr(end, wrappedSet, unitEnumNames, currentStruct, false),
					inclusive,
					rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct),
					span
				);
			case SSwitch(subject, arms, defaultBody, span):
				var na:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [
					for (a in arms) {
						pattern: a.pattern,
						guard: a.guard == null ? null : rewriteExpr(a.guard, wrappedSet, unitEnumNames, currentStruct, false),
						body: rewriteStmts(a.body, wrappedSet, unitEnumNames, currentStruct)
					}
				];
				SSwitch(
					rewriteExpr(subject, wrappedSet, unitEnumNames, currentStruct, false),
					na,
					defaultBody == null ? null : rewriteStmts(defaultBody, wrappedSet, unitEnumNames, currentStruct),
					span
				);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				STryCatch(
					rewriteStmts(tryBody, wrappedSet, unitEnumNames, currentStruct),
					errName,
					catchType,
					rewriteStmts(catchBody, wrappedSet, unitEnumNames, currentStruct),
					finallyBody == null ? null : rewriteStmts(finallyBody, wrappedSet, unitEnumNames, currentStruct),
					span
				);
			case SBlock(body, span):
				SBlock(rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct), span);
			case SBreak(_) | SContinue(_) | SComment(_):
				stmt;
			case SExt(RSMutAssign(target, val)):
				SExt(RSMutAssign(
					rewriteExpr(target, wrappedSet, unitEnumNames, currentStruct, true),
					rewriteExpr(val, wrappedSet, unitEnumNames, currentStruct, false)
				));
			case SExt(RSLetElse(pat, init, elseBody)):
				SExt(RSLetElse(
					pat,
					rewriteExpr(init, wrappedSet, unitEnumNames, currentStruct, false),
					rewriteStmts(elseBody, wrappedSet, unitEnumNames, currentStruct)
				));
			case SExt(RSMatchArmBlock(pat, guard, body)):
				SExt(RSMatchArmBlock(
					pat,
					guard == null ? null : rewriteExpr(guard, wrappedSet, unitEnumNames, currentStruct, false),
					rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct)
				));
			case SExt(RSLoop(body)):
				SExt(RSLoop(rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false)));
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false)));
			case SExt(RSTryCatchPanic(tryBody, errName, catchType, catchBody)):
				SExt(RSTryCatchPanic(
					rewriteStmts(tryBody, wrappedSet, unitEnumNames, currentStruct),
					errName,
					catchType,
					rewriteStmts(catchBody, wrappedSet, unitEnumNames, currentStruct)
				));
			case SExt(RSTryCatchMultiPanic(tryBody, catches)):
				SExt(RSTryCatchMultiPanic(
					rewriteStmts(tryBody, wrappedSet, unitEnumNames, currentStruct),
					[
						for (c in catches) {
							errName: c.errName,
							catchType: c.catchType,
							body: rewriteStmts(c.body, wrappedSet, unitEnumNames, currentStruct)
						}
					]
				));
			case SExt(RSRecFn(rn, rp, rr, rb)):
				SExt(RSRecFn(rn, rp, rr, rewriteStmts(rb, wrappedSet, unitEnumNames, currentStruct)));
		};
	}

	/**
	 * `inBorrowCtx == true` means the caller only borrows/reads through a place (does NOT move out).
	 * When `inBorrowCtx == false`, reading a non-Copy field on an Rc-wrapped struct gets `.clone()`
	 * to avoid `E0507: cannot move out of dereference of S`.
	 */
	function rewriteExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		wrappedSet:Map<String, RcCandidateInfo>,
		unitEnumNames:Map<String, Bool>,
		currentStruct:String,
		inBorrowCtx:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		if (expr == null) return expr;
		var nk = switch (expr.kind) {
			case EField(target, fieldName):
				var nt = rewriteExpr(target, wrappedSet, unitEnumNames, currentStruct, true);
				var res:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {kind: EField(nt, fieldName), ty: expr.ty, span: expr.span};
				if (!inBorrowCtx) {
					var tn = unwrapStructName(target.ty);
					if (tn != null && wrappedSet.exists(tn)) {
						var info = wrappedSet.get(tn);
						var fTy = info != null && info.fieldMap.exists(fieldName) ? info.fieldMap.get(fieldName) : expr.ty;
						if (!isKnownCopyType(fTy, unitEnumNames)) {
							return {kind: EExt(REClone(res)), ty: expr.ty, span: expr.span};
						}
					}
				}
				return res;
			case EIndex(recv, idx):
				EIndex(
					rewriteExpr(recv, wrappedSet, unitEnumNames, currentStruct, true),
					rewriteExpr(idx, wrappedSet, unitEnumNames, currentStruct, false)
				);
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(recv, name):
						TCTMethod(rewriteExpr(recv, wrappedSet, unitEnumNames, currentStruct, true), name);
					case TCTClosure(callee):
						TCTClosure(rewriteExpr(callee, wrappedSet, unitEnumNames, currentStruct, true));
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
						target;
				};
				var na = [for (a in args) rewriteExpr(a, wrappedSet, unitEnumNames, currentStruct, false)];
				ECall(nt, na);
			case EBinary(op, lhs, rhs):
				var borrowsOperands = switch (op) {
					case TBEq | TBNotEq | TBLt | TBLtEq | TBGt | TBGtEq: true;
					case _: false;
				};
				EBinary(
					op,
					rewriteExpr(lhs, wrappedSet, unitEnumNames, currentStruct, borrowsOperands),
					rewriteExpr(rhs, wrappedSet, unitEnumNames, currentStruct, borrowsOperands)
				);
			case EUnary(op, operand):
				EUnary(op, rewriteExpr(operand, wrappedSet, unitEnumNames, currentStruct, false));
			case ECond(cond, t, f):
				ECond(
					rewriteExpr(cond, wrappedSet, unitEnumNames, currentStruct, false),
					rewriteExpr(t, wrappedSet, unitEnumNames, currentStruct, inBorrowCtx),
					rewriteExpr(f, wrappedSet, unitEnumNames, currentStruct, inBorrowCtx)
				);
			case ECast(inner, targetTy, castKind):
				ECast(rewriteExpr(inner, wrappedSet, unitEnumNames, currentStruct, false), targetTy, castKind);
			case EArrayLit(elems):
				EArrayLit([for (e in elems) rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false)]);
			case ETupleLit(elems):
				ETupleLit([for (e in elems) rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false)]);
			case ERecordLit(typeName, fields):
				var nf = [
					for (f in fields) {
						name: f.name,
						value: rewriteExpr(f.value, wrappedSet, unitEnumNames, currentStruct, false)
					}
				];
				if (typeName != null) {
					var resolved = typeName == "Self" ? currentStruct : typeName;
					if (wrappedSet.exists(resolved)) {
						var info = wrappedSet.get(resolved);
						var dataLit:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
							kind: EExt(REStructLit(resolved + "Data", nf, null)),
							ty: expr.ty,
							span: expr.span
						};
						if (resolved == currentStruct) {
							var ptrPath = (info != null && info.useArc) ? ["std", "sync", "Arc", "new"] : ["std", "rc", "Rc", "new"];
							var ptrNew:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
								kind: EExt(REPathCall(ptrPath, [dataLit])),
								ty: expr.ty,
								span: expr.span
							};
							return {
								kind: EExt(REPathCall(["Self"], [ptrNew])),
								ty: expr.ty,
								span: expr.span
							};
						}
						return {
							kind: EExt(REPathCall([resolved, "__from_data"], [dataLit])),
							ty: expr.ty,
							span: expr.span
						};
					}
				}
				ERecordLit(typeName, nf);
			case ELambda(params, retTy, body):
				var nb = switch (body) {
					case TLBExpr(e): TLBExpr(rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false));
					case TLBBlock(stmts): TLBBlock(rewriteStmts(stmts, wrappedSet, unitEnumNames, currentStruct));
				};
				ELambda(params, retTy, nb);
			case EBlockExpr(stmts, tail):
				EBlockExpr(
					rewriteStmts(stmts, wrappedSet, unitEnumNames, currentStruct),
					tail == null ? null : rewriteExpr(tail, wrappedSet, unitEnumNames, currentStruct, inBorrowCtx)
				);
			case EExt(RERef(isMut, inner)):
				EExt(RERef(isMut, rewriteExpr(inner, wrappedSet, unitEnumNames, currentStruct, true)));
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIdent(n) if (convertedStatics.exists(n)):
						EExt(REStaticMutexGet(n));
					case _:
						EExt(REClone(rewriteExpr(inner, wrappedSet, unitEnumNames, currentStruct, true)));
				}
			case EExt(REDeref(inner)):
				EExt(REDeref(rewriteExpr(inner, wrappedSet, unitEnumNames, currentStruct, true)));
			case EExt(RETryOp(inner)):
				EExt(RETryOp(rewriteExpr(inner, wrappedSet, unitEnumNames, currentStruct, false)));
			case EExt(RERcRefCellNew(inner)):
				EExt(RERcRefCellNew(rewriteExpr(inner, wrappedSet, unitEnumNames, currentStruct, false)));
			case EExt(REBoxNew(inner)):
				EExt(REBoxNew(rewriteExpr(inner, wrappedSet, unitEnumNames, currentStruct, false)));
			case EExt(REVecWithCapacity(inner)):
				EExt(REVecWithCapacity(rewriteExpr(inner, wrappedSet, unitEnumNames, currentStruct, false)));
			case EExt(REBorrowCall(recv, isMut)):
				EExt(REBorrowCall(rewriteExpr(recv, wrappedSet, unitEnumNames, currentStruct, true), isMut));
			case EExt(REMoveClosure(params, retTy, body)):
				EExt(REMoveClosure(params, retTy, rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct)));
			case EExt(REBorrowClosure(params, retTy, body)):
				EExt(REBorrowClosure(params, retTy, rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct)));
			case EExt(REUnsafe(body)):
				EExt(REUnsafe(rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct)));
			case EExt(REBlockUnit(body)):
				EExt(REBlockUnit(rewriteStmts(body, wrappedSet, unitEnumNames, currentStruct)));
			case EExt(REVecMacro(elems)):
				EExt(REVecMacro([for (e in elems) rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false)]));
			case EExt(RESliceLit(elems)):
				EExt(RESliceLit([for (e in elems) rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, false)]));
			case EExt(REFormatMacro(fmt, args)):
				EExt(REFormatMacro(fmt, [for (a in args) rewriteExpr(a, wrappedSet, unitEnumNames, currentStruct, true)]));
			case EExt(REPathCall(segments, args)):
				EExt(REPathCall(segments, [for (a in args) rewriteExpr(a, wrappedSet, unitEnumNames, currentStruct, false)]));
			case EExt(REMatchArm(subj, arms)):
				EExt(REMatchArm(
					rewriteExpr(subj, wrappedSet, unitEnumNames, currentStruct, false),
					[
						for (a in arms) {
							pat: a.pat,
							guard: a.guard == null ? null : rewriteExpr(a.guard, wrappedSet, unitEnumNames, currentStruct, false),
							value: rewriteExpr(a.value, wrappedSet, unitEnumNames, currentStruct, inBorrowCtx)
						}
					]
				));
			case EExt(REStructEnumMatch(subj, arms)):
				EExt(REStructEnumMatch(
					rewriteExpr(subj, wrappedSet, unitEnumNames, currentStruct, false),
					[
						for (a in arms) {
							enumName: a.enumName,
							variantName: a.variantName,
							fields: a.fields,
							isWildcard: a.isWildcard,
							value: rewriteExpr(a.value, wrappedSet, unitEnumNames, currentStruct, inBorrowCtx)
						}
					]
				));
			case EExt(REIfExpr(cond, t, e)):
				EExt(REIfExpr(
					rewriteExpr(cond, wrappedSet, unitEnumNames, currentStruct, false),
					rewriteExpr(t, wrappedSet, unitEnumNames, currentStruct, inBorrowCtx),
					rewriteExpr(e, wrappedSet, unitEnumNames, currentStruct, inBorrowCtx)
				));
			case EExt(REStructLit(typeName, fields, spread)):
				var nf = [
					for (f in fields) {
						name: f.name,
						value: rewriteExpr(f.value, wrappedSet, unitEnumNames, currentStruct, false)
					}
				];
				var resolved = typeName == "Self" ? currentStruct : typeName;
				if (spread == null && wrappedSet.exists(resolved)) {
					var info = wrappedSet.get(resolved);
					var dataLit:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
						kind: EExt(REStructLit(resolved + "Data", nf, null)),
						ty: expr.ty,
						span: expr.span
					};
					if (resolved == currentStruct) {
						var ptrPath = (info != null && info.useArc) ? ["std", "sync", "Arc", "new"] : ["std", "rc", "Rc", "new"];
						var ptrNew:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
							kind: EExt(REPathCall(ptrPath, [dataLit])),
							ty: expr.ty,
							span: expr.span
						};
						return {
							kind: EExt(REPathCall(["Self"], [ptrNew])),
							ty: expr.ty,
							span: expr.span
						};
					}
					return {
						kind: EExt(REPathCall([resolved, "__from_data"], [dataLit])),
						ty: expr.ty,
						span: expr.span
					};
				}
				EExt(REStructLit(typeName, nf, spread == null ? null : rewriteExpr(spread, wrappedSet, unitEnumNames, currentStruct, false)));
			case EExt(REStaticMutexSet(name, val)):
				EExt(REStaticMutexSet(name, rewriteExpr(val, wrappedSet, unitEnumNames, currentStruct, false)));
			case EIdent(n) if (convertedStatics.exists(n)):
				EExt(REStaticMutexGet(n));
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _) | EExt(REStaticMutexGet(_)):
				expr.kind;
		};
		return {kind: nk, ty: expr.ty, span: expr.span};
	}
}

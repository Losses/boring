package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.RustLivenessMove;
import brbr.targets.rust.ast.RustExt;

private typedef BindingCell = {
	name:String,
	mutated:Bool
}

private typedef ScopeFrame = {
	bindings:Array<BindingCell>
}

private typedef RewriteStmtEntry = {
	kind:RewriteStmtKind,
	stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
	cell:Null<BindingCell>
}

private enum RewriteStmtKind {
	RSKLocal(name:String, ty:Null<TType<RustTyExt>>, mutability:TMutability, init:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, span:bir.IrAst.IrSpan);
	RSKLetElse(pattern:TPattern<RustStmtExt, RustExprExt, RustTyExt>, init:TExpr<RustStmtExt, RustExprExt, RustTyExt>, elseBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, cells:Array<BindingCell>);
	RSKOther;
}

/**
 * Ownership decision for a root binding in Rust lowering, aligned with
 * `bir.analysis.PlaceBorrow`, `bir.analysis.OwnershipSummary`, and the
 * `Rc<RefCell<...>>` sharing passes (`RustSharedCellPass`,
 * `RustSharedCapturePass`, `RustSharedLocalPass`).
 *
 * - `RODReadOnly`: never mutated through an exclusive path; emit immutable
 *   `let` / `&self` / `&T`.
 * - `RODExclusiveMut`: mutated through `SAssign`, `RSMutAssign`,
 *   `RERef(true, _)`, `REBorrowCall(_, true)`, or a mutating method call on
 *   a non-`RefCell` place; emit `let mut` / `&mut self` / `&mut T`.
 * - `RODSharedInteriorMut`: backed by `Rc<RefCell<T>>`; mutation goes
 *   through `.borrow_mut()`.
 */
enum RustOwnershipDecision {
	RODReadOnly;
	RODExclusiveMut;
	RODSharedInteriorMut;
}

/**
 * Infers exact `mut` requirements for Rust local bindings, parameters, and
 * pattern bindings using lexically scoped mutation tracking.
 *
 * Marks bindings mutated via `SAssign`, `RSMutAssign`, `RERef(true, _)`, or
 * `REBorrowCall(_, true)` (resolving root identifiers through `EField`,
 * `EIndex`, `REDeref`, and `RERef`), while clearing spurious `mut` flags on
 * bindings that are never mutated. Shared mutable fields and containers are
 * managed upstream through `bir.analysis.PlaceBorrow`, `OwnershipSummary`, and
 * `RustSharedCellPass` (`Rc<RefCell<T>>`).
 */
class RustMutInferPass {
	public var mutSelfMethods:Map<String, Bool> = new Map();
	public var localsOnly:Bool = false;

	public static function isAnyMutSelfMethodName(name:String, ?mutSelfMap:Map<String, Bool>):Bool {
		if (isMutatingMethod(name)) return true;
		if (mutSelfMap == null) return false;
		var suffix = "." + name;
		for (k in mutSelfMap.keys()) {
			if (StringTools.endsWith(k, suffix)) return true;
		}
		return false;
	}

	public function new(?localsOnly:Bool) {
		if (localsOnly != null) this.localsOnly = localsOnly;
	}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState,
		localsOnly:Bool = false
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustMutInferPass(localsOnly);
		if (state != null) pass.mutSelfMethods = state.mutSelfMethods;
		var res = pass.runImpl(prog);
		if (state != null) state.mutSelfMethods = pass.mutSelfMethods;
		return res;
	}

	public static function runFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState,
		localsOnly:Bool = false
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustMutInferPass(localsOnly);
		if (state != null) pass.mutSelfMethods = state.mutSelfMethods;
		var res = pass.runFileImpl(file);
		if (state != null) state.mutSelfMethods = pass.mutSelfMethods;
		return res;
	}

	public static function runStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		?mutSelfMap:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var pass = new RustMutInferPass();
		if (mutSelfMap != null) pass.mutSelfMethods = mutSelfMap;
		return pass.runStmtsImpl(stmts);
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		mutSelfMethods = new Map();
		for (f in prog.files) {
			for (d in f.decls) {
				collectMutSelfMethods(d);
			}
		}
		var files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			files.push(runFileImpl(f));
		}
		var definedTraits = new Map<String, Bool>();
		var traitMethodMut = new Map<String, Bool>();
		if (!localsOnly) {
			for (f in files) {
				for (d in f.decls) {
					collectTraitInfo(d, definedTraits, traitMethodMut);
				}
			}
		}
		if (Lambda.count(definedTraits) > 0) {
			var alignedFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (f in files) {
				var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (d in f.decls) {
					decls.push(alignTraitDecl(d, definedTraits, traitMethodMut));
				}
				alignedFiles.push({
					moduleName: f.moduleName,
					outputPath: f.outputPath,
					isTest: f.isTest,
					headerComments: f.headerComments,
					imports: f.imports,
					requiredHelpers: f.requiredHelpers,
					decls: decls
				});
			}
			files = alignedFiles;
		}
		if (!localsOnly) {
			files = propagateMutParams(files);
		}
		var mutSliceMap = new Map<String, Array<Int>>();
		for (f in files) {
			for (d in f.decls) {
				collectMutSliceParams(d, mutSliceMap);
			}
		}
		if (Lambda.count(mutSliceMap) > 0) {
			var upgraded = false;
			var nextFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (f in files) {
				var res = upgradeMutSliceCallsInFile(f, mutSliceMap);
				if (res.changed) upgraded = true;
				nextFiles.push(res.file);
			}
			files = nextFiles;
			if (upgraded) {
				var prevLocalsOnly = localsOnly;
				localsOnly = true;
				var reinferred:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (f in files) {
					reinferred.push(runFileImpl(f));
				}
				files = reinferred;
				localsOnly = prevLocalsOnly;
			}
		}
		return {
			target: prog.target,
			files: files,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	function collectMutSelfMethods(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Void {
		switch (d) {
			case DClass(sdecl):
				for (m in sdecl.methods) {
					if (m.params.length > 0 && m.params[0].name == "self") {
						var isMut = m.params[0].isMutable || switch (m.params[0].ty) {
							case TTyExt(RTRef(rm, _, _)): rm;
							case _: false;
						};
						if (isMut) {
							mutSelfMethods.set(sdecl.name + "." + m.name, true);
						}
					}
				}
			case DExt(RDAttr(_, inner)):
				collectMutSelfMethods(inner);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					if (m.params.length > 0 && m.params[0].name == "self") {
						var isMut = m.params[0].isMutable || switch (m.params[0].ty) {
							case TTyExt(RTRef(rm, _, _)): rm;
							case _: false;
						};
						if (isMut) {
							mutSelfMethods.set(typeName + "." + m.name, true);
						}
					}
				}
			case DExt(RDTraitImpl(_, typeName, _, methods)):
				for (m in methods) {
					if (m.params.length > 0 && m.params[0].name == "self") {
						var isMut = m.params[0].isMutable || switch (m.params[0].ty) {
							case TTyExt(RTRef(rm, _, _)): rm;
							case _: false;
						};
						if (isMut) {
							mutSelfMethods.set(typeName + "." + m.name, true);
						}
					}
				}
			case _:
		}
	}

	var localTypeMap:Map<String, String> = new Map();

	function isMutatingMethodForRecv(
		recv:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		if (isMutatingMethod(name)) return true;
		var cur = recv;
		while (true) {
			switch (cur.kind) {
				case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(REBorrowCall(inner, _)):
					cur = inner;
				case _: break;
			}
		}
		var ty = cur.ty;
		var rName:Null<String> = ty == null ? null : switch (ty) {
			case TTyNamed(_, n, _): n;
			case TTyExt(RTRef(_, _, TTyNamed(_, n, _))): n;
			case _: null;
		};
		if (rName == null) {
			switch (cur.kind) {
				case EIdent(id): rName = localTypeMap.get(id);
				case _:
			}
		}
		return rName != null && mutSelfMethods.exists(rName + "." + name);
	}

	function collectTraitInfo(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		definedTraits:Map<String, Bool>,
		traitMethodMut:Map<String, Bool>
	):Void {
		switch (d) {
			case DInterface(idecl):
				definedTraits.set(idecl.name, true);
			case DExt(RDAttr(_, inner)):
				collectTraitInfo(inner, definedTraits, traitMethodMut);
			case DExt(RDTraitImpl(traitName, _, _, methods)):
				for (m in methods) {
					if (m.params.length > 0 && m.params[0].name == "self") {
						var key = traitName + "." + m.name;
						var isMut = m.params[0].isMutable || switch (m.params[0].ty) {
							case TTyExt(RTRef(rm, _, _)): rm;
							case _: false;
						};
						if (isMut && m.body != null) {
							traitMethodMut.set(key, true);
						} else if (!traitMethodMut.exists(key)) {
							traitMethodMut.set(key, false);
						}
					}
				}
			case _:
		}
	}

	function alignTraitMethodSelf(
		m:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		wantMut:Bool
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (m.params.length == 0 || m.params[0].name != "self") {
			return m;
		}
		var p0 = m.params[0];
		var newTy = switch (p0.ty) {
			case TTyExt(RTRef(_, lt, inner)): TTyExt(RTRef(wantMut, lt, inner));
			case other: other;
		};
		var newParams:Array<TParam<RustTyExt>> = [];
		for (i in 0...m.params.length) {
			var p = m.params[i];
			newParams.push(i == 0 ? {
				name: p.name,
				label: p.label,
				ty: newTy,
				isMutable: wantMut,
				isOptional: p.isOptional,
				isInout: p.isInout,
				defaultExpr: p.defaultExpr,
				span: p.span
			} : p);
		}
		return {
			name: m.name,
			visibility: m.visibility,
			typeParams: m.typeParams,
			params: newParams,
			retType: m.retType,
			body: m.body,
			isStatic: m.isStatic,
			isAsync: m.isAsync,
			isOverride: m.isOverride,
			span: m.span
		};
	}

	function alignTraitDecl(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		definedTraits:Map<String, Bool>,
		traitMethodMut:Map<String, Bool>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (d) {
			case DInterface(idecl):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in idecl.methods) {
					var wantMut = traitMethodMut.get(idecl.name + "." + m.name) == true;
					methods.push(alignTraitMethodSelf(m, wantMut));
				}
				DInterface({
					fullName: idecl.fullName,
					name: idecl.name,
					visibility: idecl.visibility,
					typeParams: idecl.typeParams,
					superInterfaces: idecl.superInterfaces,
					fields: idecl.fields,
					methods: methods,
					span: idecl.span
				});
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, alignTraitDecl(inner, definedTraits, traitMethodMut)));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)) if (definedTraits.exists(traitName)):
				var rMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					var wantMut = traitMethodMut.get(traitName + "." + m.name) == true;
					rMethods.push(alignTraitMethodSelf(m, wantMut));
				}
				DExt(RDTraitImpl(traitName, typeName, typeParams, rMethods));
			case _:
				d;
		};
	}

	public function runFileImpl(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (d in file.decls) {
			decls.push(rewriteDecl(d));
		}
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

	public function runStmtsImpl(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var scope:Array<ScopeFrame> = [];
		return rewriteStmtList(stmts, scope);
	}

	function pushFrame(scope:Array<ScopeFrame>):ScopeFrame {
		var frame:ScopeFrame = {bindings: []};
		scope.push(frame);
		return frame;
	}

	function popFrame(scope:Array<ScopeFrame>):Void {
		if (scope.length > 0) {
			scope.pop();
		}
	}

	function bind(frame:ScopeFrame, name:String):BindingCell {
		var cell:BindingCell = {name: name, mutated: false};
		frame.bindings.push(cell);
		return cell;
	}

	function lookup(scope:Array<ScopeFrame>, name:String):Null<BindingCell> {
		var i = scope.length - 1;
		while (i >= 0) {
			var bindings = scope[i].bindings;
			var j = bindings.length - 1;
			while (j >= 0) {
				if (bindings[j].name == name) {
					return bindings[j];
				}
				j--;
			}
			i--;
		}
		return null;
	}

	public static function isSharedInteriorMutType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyExt(RTRcRefCell(_)): true;
			case TTyExt(RTRef(_, _, inner)): isSharedInteriorMutType(inner);
			case TTyNullable(inner): isSharedInteriorMutType(inner);
			case _: false;
		};
	}

	/**
	 * Classifies the ownership requirement of a mutated place expression.
	 * If any dereference along the place chain is backed by `Rc<RefCell<T>>`,
	 * mutation uses interior mutability (`.borrow_mut()`) and the outer root
	 * binding stays free of writeback or alias-rewrite patches.
	 */
	function classifyMutatedPlaceOwnership(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):RustOwnershipDecision {
		var cur = expr;
		var isRootSlot = true;
		while (true) {
			if (!isRootSlot && isSharedInteriorMutType(cur.ty)) {
				return RODSharedInteriorMut;
			}
			isRootSlot = false;
			switch (cur.kind) {
				case EField(recv, _) | EIndex(recv, _):
					cur = recv;
				case EExt(REDeref(inner)) | EExt(RERef(_, inner)) | EExt(REClone(inner)):
					cur = inner;
				case _:
					break;
			}
		}
		return RODExclusiveMut;
	}

	function markMutatedRoot(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, scope:Array<ScopeFrame>):Void {
		var root = extractRootIdent(expr);
		if (root == null) {
			return;
		}
		// Only root reassignment or direct exclusive mutation marks the root `mut`.
		// Mutations nested inside an `Rc<RefCell<T>>` field/local go through `.borrow_mut()`.
		var isDirectRoot = switch (expr.kind) {
			case EIdent(_): true;
			case _: false;
		};
		if (!isDirectRoot && classifyMutatedPlaceOwnership(expr) == RODSharedInteriorMut) {
			return;
		}
		var cell = lookup(scope, root);
		if (cell != null) {
			cell.mutated = true;
		}
	}

	public static function isMutatingMethod(name:String):Bool {
		if (RustLivenessMove.isReadOnlyRootMethod(name)) {
			return false;
		}
		return switch (name) {
			case "push" | "pop" | "clear" | "truncate" | "insert" | "remove"
				| "swap_remove" | "extend" | "extend_from_slice" | "append" | "retain" | "sort"
				| "sort_by" | "reverse" | "resize" | "drain" | "splice"
				| "dedup" | "push_str" | "set" | "put" | "entry_push" | "add" | "add_str"
				| "add_char" | "add_byte" | "add_bytes" | "write_byte"
				| "write_bytes" | "u8" | "u16" | "u32" | "f64" | "str"
				| "tag" | "bool" | "emit_bits" | "bytes_str_list" | "raw"
				| "intern" | "unshift" | "shift" | "blit" | "copy_from_slice"
				| "set_float" | "set_double":
				true;
			case _:
				false;
		};
	}

	function extractRootIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		var cur = expr;
		while (true) {
			switch (cur.kind) {
				case EIdent(name):
					return name;
				case EField(recv, _):
					cur = recv;
				case EIndex(recv, _):
					cur = recv;
				case EExt(REDeref(inner)):
					cur = inner;
				case EExt(RERef(_, inner)):
					cur = inner;
				case EExt(REClone(inner)):
					cur = inner;
				case ECall(TCTFreeFunc("Some" | "Option::Some", _), [inner]):
					cur = inner;
				case EExt(REStructLit("Option::Some", [{value: inner}], null)):
					cur = inner;
				case EExt(REMatchArm(subj, arms)) if (arms.length == 2):
					var isOptUnwrap = false;
					var someBind:Null<String> = null;
					var someVal:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
					var hasNoneUnreach = false;
					for (a in arms) {
						if (a.guard != null) {
							someBind = null;
							hasNoneUnreach = false;
							break;
						}
						switch (a.pat) {
							case PEnum("Option" | "", "Some", [PBind(bn, _)]):
								someBind = bn;
								someVal = a.value;
							case PEnum("Option" | "", "None", []) | PWildcard:
								switch (a.value.kind) {
									case ECall(TCTFreeFunc("unreachable!" | "panic!", _), _) | EExt(REPathCall(["unreachable!" | "panic!"], _)):
										hasNoneUnreach = true;
									case _:
								}
							case _:
						}
					}
					if (someBind != null && someVal != null && hasNoneUnreach) {
						switch (someVal.kind) {
							case EIdent(vn) if (vn == someBind):
								isOptUnwrap = true;
							case _:
						}
					}
					if (isOptUnwrap) {
						cur = subj;
					} else {
						return null;
					}
				case EExt(REMatchArm(subj, _)):
					cur = subj;
				case ECast(inner, _, _):
					cur = inner;
				case EBlockExpr([], inner) if (inner != null):
					cur = inner;
				case _:
					return null;
			}
		}
	}

	function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(sdecl):
				var ctor = sdecl.ctor == null ? null : rewriteFunc(sdecl.ctor);
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in sdecl.methods) {
					methods.push(rewriteFunc(m));
				}
				if (!localsOnly) propagateMutSelfMethods(methods);
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in sdecl.staticMethods) {
					staticMethods.push(rewriteFunc(sm));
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
					ctor: ctor,
					fields: rewriteFields(sdecl.fields),
					methods: methods,
					statics: rewriteFields(sdecl.statics),
					staticMethods: staticMethods,
					span: sdecl.span
				});
			case DInterface(idecl):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in idecl.methods) {
					methods.push(rewriteFunc(m));
				}
				DInterface({
					fullName: idecl.fullName,
					name: idecl.name,
					visibility: idecl.visibility,
					typeParams: idecl.typeParams,
					superInterfaces: idecl.superInterfaces,
					fields: idecl.fields,
					methods: methods,
					span: idecl.span
				});
			case DEnum(edecl):
				DEnum(edecl);
			case DFunc(fn):
				DFunc(rewriteFunc(fn));
			case DConst(field):
				DConst(rewriteField(field));
			case DTypeAlias(name, visibility, typeParams, target, span):
				DTypeAlias(name, visibility, typeParams, target, span);
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var rHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) {
					rHelpers.push(rewriteFunc(h));
				}
				var rStaticHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sh in staticHelpers) {
					rStaticHelpers.push(rewriteFunc(sh));
				}
				var rCases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					rCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: runStmts(tc.body),
						span: tc.span
					});
				}
				DTestSuite(name, rHelpers, rStaticHelpers, rCases, span);
			case DExt(ext):
				DExt(rewriteDeclExt(ext));
		};
	}

	function rewriteDeclExt(ext:RustDeclExt):RustDeclExt {
		return switch (ext) {
			case RDAttr(attr, inner):
				RDAttr(attr, rewriteDecl(inner));
			case RDImplBlock(typeName, typeParams, methods, consts):
				var rMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					rMethods.push(rewriteFunc(m));
				}
				if (!localsOnly) propagateMutSelfMethods(rMethods);
				RDImplBlock(typeName, typeParams, rMethods, rewriteFields(consts));
			case RDTraitImpl(traitName, typeName, typeParams, methods):
				var rMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					rMethods.push(rewriteFunc(m));
				}
				RDTraitImpl(traitName, typeName, typeParams, rMethods);
			case RDConstDecl(name, ty, value, visibility):
				var scope:Array<ScopeFrame> = [];
				RDConstDecl(name, ty, rewriteExpr(value, scope), visibility);
			case RDStaticLazyLock(name, ty, init, mode, harnessTestThreads):
				var scope:Array<ScopeFrame> = [];
				RDStaticLazyLock(name, ty, rewriteExpr(init, scope), mode, harnessTestThreads);
			case RDModDecl(name, isPublic):
				RDModDecl(name, isPublic);
			case RDManualEqHash(typeName, typeParams, fields):
				RDManualEqHash(typeName, typeParams, fields);
			case RDImmutableRcStruct(sdecl, derives, useArc):
				RDImmutableRcStruct(sdecl, derives, useArc);
		};
	}

	function rewriteFields(
		fields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TField<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in fields) {
			out.push(rewriteField(f));
		}
		return out;
	}

	function rewriteField(
		field:TField<RustStmtExt, RustExprExt, RustTyExt>
	):TField<RustStmtExt, RustExprExt, RustTyExt> {
		var scope:Array<ScopeFrame> = [];
		var init = field.init == null ? null : rewriteExpr(field.init, scope);
		return {
			name: field.name,
			ty: field.ty,
			visibility: field.visibility,
			mutability: field.mutability,
			isStatic: field.isStatic,
			init: init,
			span: field.span
		};
	}

	function propagateMutSelfMethods(methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>):Void {
		var changed = true;
		while (changed) {
			changed = false;
			var mutNames:Array<String> = [];
			for (m in methods) {
				if (m.params.length > 0 && m.params[0].name == "self" && m.params[0].isMutable) {
					mutNames.push(m.name);
				}
			}
			for (mi in 0...methods.length) {
				var m = methods[mi];
				if (m.body == null || m.params.length == 0 || m.params[0].name != "self" || m.params[0].isMutable) {
					continue;
				}
				if (stmtsCallSelfMethod(m.body, mutNames)) {
					var newParams:Array<TParam<RustTyExt>> = [];
					for (pi in 0...m.params.length) {
						var p = m.params[pi];
						newParams.push(pi == 0 ? {
							name: p.name,
							label: p.label,
							ty: p.ty,
							isMutable: true,
							isOptional: p.isOptional,
							isInout: p.isInout,
							defaultExpr: p.defaultExpr,
							span: p.span
						} : p);
					}
					methods[mi] = {
						name: m.name,
						visibility: m.visibility,
						typeParams: m.typeParams,
						params: newParams,
						retType: m.retType,
						body: m.body,
						isStatic: m.isStatic,
						isAsync: m.isAsync,
						isOverride: m.isOverride,
						span: m.span
					};
					changed = true;
				}
			}
		}
	}

	function stmtsCallSelfMethod(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, mutNames:Array<String>):Bool {
		for (s in stmts) {
			if (stmtCallsSelfMethod(s, mutNames)) return true;
		}
		return false;
	}

	function stmtCallsSelfMethod(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, mutNames:Array<String>):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprCallsSelfMethod(init, mutNames);
			case SAssign(t, _, v, _): exprCallsSelfMethod(t, mutNames) || exprCallsSelfMethod(v, mutNames);
			case SExpr(e, _): exprCallsSelfMethod(e, mutNames);
			case SIf(c, tb, eb, _): exprCallsSelfMethod(c, mutNames) || stmtsCallSelfMethod(tb, mutNames) || (eb != null && stmtsCallSelfMethod(eb, mutNames));
			case SWhile(c, b, _): exprCallsSelfMethod(c, mutNames) || stmtsCallSelfMethod(b, mutNames);
			case SDoWhile(b, c, _): stmtsCallSelfMethod(b, mutNames) || exprCallsSelfMethod(c, mutNames);
			case SForIter(_, it, b, _): exprCallsSelfMethod(it, mutNames) || stmtsCallSelfMethod(b, mutNames);
			case SForRange(_, start, end, _, b, _): exprCallsSelfMethod(start, mutNames) || exprCallsSelfMethod(end, mutNames) || stmtsCallSelfMethod(b, mutNames);
			case SReturn(v, _): v != null && exprCallsSelfMethod(v, mutNames);
			case SBlock(b, _): stmtsCallSelfMethod(b, mutNames);
			case SThrow(v, _): exprCallsSelfMethod(v, mutNames);
			case STryCatch(tb, _, _, cb, fb, _): stmtsCallSelfMethod(tb, mutNames) || stmtsCallSelfMethod(cb, mutNames) || (fb != null && stmtsCallSelfMethod(fb, mutNames));
			case SSwitch(subj, cases, def, _):
				if (exprCallsSelfMethod(subj, mutNames)) return true;
				for (cs in cases) {
					if ((cs.guard != null && exprCallsSelfMethod(cs.guard, mutNames)) || stmtsCallSelfMethod(cs.body, mutNames)) return true;
				}
				def != null && stmtsCallSelfMethod(def, mutNames);
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, eb): exprCallsSelfMethod(init, mutNames) || stmtsCallSelfMethod(eb, mutNames);
					case RSMatchArmBlock(_, g, b): (g != null && exprCallsSelfMethod(g, mutNames)) || stmtsCallSelfMethod(b, mutNames);
					case RSMutAssign(t, v): exprCallsSelfMethod(t, mutNames) || exprCallsSelfMethod(v, mutNames);
					case RSLoop(b): stmtsCallSelfMethod(b, mutNames);
					case RSExprTail(e) | RSThrowPanic(e): exprCallsSelfMethod(e, mutNames);
					case RSTryCatchPanic(tb, _, _, cb): stmtsCallSelfMethod(tb, mutNames) || stmtsCallSelfMethod(cb, mutNames);
					case RSTryCatchMultiPanic(tb, catches):
						if (stmtsCallSelfMethod(tb, mutNames)) return true;
						for (c in catches) if (stmtsCallSelfMethod(c.body, mutNames)) return true;
						false;
					case RSRecFn(_, _, _, b): stmtsCallSelfMethod(b, mutNames);
				};
			case SBreak(_) | SContinue(_) | SComment(_): false;
		};
	}

	function exprCallsSelfMethod(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, mutNames:Array<String>):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, name), args):
				var isSelf = switch (recv.kind) {
					case EIdent("self"): true;
					case _: false;
				};
				if (isSelf && mutNames.indexOf(name) >= 0) return true;
				if (exprCallsSelfMethod(recv, mutNames)) return true;
				for (a in args) if (exprCallsSelfMethod(a, mutNames)) return true;
				false;
			case ECall(target, args):
				var tHit = switch (target) {
					case TCTMethod(r, _): exprCallsSelfMethod(r, mutNames);
					case TCTClosure(c): exprCallsSelfMethod(c, mutNames);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) if (exprCallsSelfMethod(a, mutNames)) return true;
				false;
			case EBinary(_, l, r): exprCallsSelfMethod(l, mutNames) || exprCallsSelfMethod(r, mutNames);
			case EUnary(_, x): exprCallsSelfMethod(x, mutNames);
			case ECast(x, _, _): exprCallsSelfMethod(x, mutNames);
			case ECond(c, t, f): exprCallsSelfMethod(c, mutNames) || exprCallsSelfMethod(t, mutNames) || exprCallsSelfMethod(f, mutNames);
			case EField(r, _): exprCallsSelfMethod(r, mutNames);
			case EIndex(r, i): exprCallsSelfMethod(r, mutNames) || exprCallsSelfMethod(i, mutNames);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (exprCallsSelfMethod(el, mutNames)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprCallsSelfMethod(f.value, mutNames)) return true;
				false;
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): exprCallsSelfMethod(be, mutNames);
					case TLBBlock(bs): stmtsCallSelfMethod(bs, mutNames);
				};
			case EBlockExpr(stmts, tail):
				stmtsCallSelfMethod(stmts, mutNames) || (tail != null && exprCallsSelfMethod(tail, mutNames));
			case EExt(ext):
				switch (ext) {
					case REMatchArm(subj, arms):
						if (exprCallsSelfMethod(subj, mutNames)) return true;
						for (a in arms) {
							if ((a.guard != null && exprCallsSelfMethod(a.guard, mutNames)) || exprCallsSelfMethod(a.value, mutNames)) return true;
						}
						false;
					case REStructEnumMatch(subj, arms):
						if (exprCallsSelfMethod(subj, mutNames)) return true;
						for (a in arms) if (exprCallsSelfMethod(a.value, mutNames)) return true;
						false;
					case REIfExpr(c, t, el):
						exprCallsSelfMethod(c, mutNames) || exprCallsSelfMethod(t, mutNames) || exprCallsSelfMethod(el, mutNames);
					case REBlockUnit(ss) | REUnsafe(ss) | REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss):
						stmtsCallSelfMethod(ss, mutNames);
					case REClone(x) | RERef(_, x) | REDeref(x) | REBoxNew(x) | RETryOp(x) | REBorrowCall(x, _) | RERcRefCellNew(x) | REVecWithCapacity(x) | REStaticMutexSet(_, x):
						exprCallsSelfMethod(x, mutNames);
					case REVecMacro(elems) | RESliceLit(elems) | REFormatMacro(_, elems) | REPathCall(_, elems):
						for (el in elems) if (exprCallsSelfMethod(el, mutNames)) return true;
						false;
					case REStructLit(_, fields, spread):
						for (f in fields) if (exprCallsSelfMethod(f.value, mutNames)) return true;
						spread != null && exprCallsSelfMethod(spread, mutNames);
					case REStaticMutexGet(_): false;
				};
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): false;
		};
	}

	function recordLocalType(name:String, ty:Null<TType<RustTyExt>>):Void {
		if (ty == null) return;
		var n:Null<String> = switch (ty) {
			case TTyNamed(_, tn, _): tn;
			case TTyExt(RTRef(_, _, TTyNamed(_, tn, _))): tn;
			case _: null;
		};
		if (n != null) {
			localTypeMap.set(name, n);
		}
	}

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) {
			return fn;
		}
		var prevTypeMap = localTypeMap;
		localTypeMap = new Map();
		var scope:Array<ScopeFrame> = [];
		var frame = pushFrame(scope);
		var paramCells:Array<BindingCell> = [];
		for (p in fn.params) {
			paramCells.push(bind(frame, p.name));
			recordLocalType(p.name, p.ty);
		}
		var body = rewriteStmtList(fn.body, scope);
		localTypeMap = prevTypeMap;
		var params:Array<TParam<RustTyExt>> = [];
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			var isOwnedParam = switch (p.ty) {
				case TTyExt(RTRef(_, _, _)) | TTyExt(RTSlice(_, _)): false;
				case _: true;
			};
			params.push({
				name: p.name,
				label: p.label,
				ty: p.ty,
				isMutable: localsOnly ? (p.isMutable || (isOwnedParam && paramCells[i].mutated)) : paramCells[i].mutated,
				isOptional: p.isOptional,
				isInout: p.isInout,
				defaultExpr: p.defaultExpr,
				span: p.span
			});
			i++;
		}
		popFrame(scope);
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: params,
			retType: fn.retType,
			body: body,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function rewriteStmtList(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		scope:Array<ScopeFrame>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var frame = pushFrame(scope);
		var entries:Array<RewriteStmtEntry> = [];
		for (stmt in stmts) {
			switch (stmt) {
				case SLocal(name, ty, mutability, init, span):
					var rInit = init == null ? null : rewriteExpr(init, scope);
					var cell = bind(frame, name);
					recordLocalType(name, ty != null ? ty : (rInit != null ? rInit.ty : null));
					entries.push({
						kind: RSKLocal(name, ty, mutability, rInit, span),
						stmt: stmt,
						cell: cell
					});
				case SExt(RSLetElse(pattern, init, elseBody)):
					var rInit = rewriteExpr(init, scope);
					var rElse = rewriteStmtList(elseBody, scope);
					var patCells:Array<BindingCell> = [];
					collectPatternBindings(pattern, frame, patCells);
					entries.push({
						kind: RSKLetElse(pattern, rInit, rElse, patCells),
						stmt: stmt,
						cell: null
					});
				case _:
					entries.push({
						kind: RSKOther,
						stmt: rewriteStmt(stmt, scope),
						cell: null
					});
			}
		}
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (entry in entries) {
			switch (entry.kind) {
				case RSKLocal(name, ty, mutability, init, span):
					var cell = entry.cell;
					var newMut:TMutability = switch (mutability) {
						case TMConst: TMConst;
						case TMFinal: (cell != null && cell.mutated) ? TMVar : TMFinal;
						case TMLet | TMVar: (cell != null && cell.mutated) ? TMVar : TMLet;
					};
					out.push(SLocal(name, ty, newMut, init, span));
				case RSKLetElse(pattern, init, elseBody, cells):
					var cursor = {idx: 0};
					var rPat = applyPatternBindings(pattern, cells, cursor, scope);
					out.push(SExt(RSLetElse(rPat, init, elseBody)));
				case RSKOther:
					out.push(entry.stmt);
			}
		}
		popFrame(scope);
		return out;
	}

	function rewriteStmt(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		scope:Array<ScopeFrame>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mutability, init, span):
				var rInit = init == null ? null : rewriteExpr(init, scope);
				SLocal(name, ty, mutability, rInit, span);
			case SAssign(target, op, value, span):
				markMutatedRoot(target, scope);
				var rTarget = rewriteExpr(target, scope);
				var rValue = rewriteExpr(value, scope);
				SAssign(rTarget, op, rValue, span);
			case SExpr(expr, span):
				SExpr(rewriteExpr(expr, scope), span);
			case SIf(cond, thenBranch, elseBranch, span):
				var rCond = rewriteExpr(cond, scope);
				var rThen = rewriteStmtList(thenBranch, scope);
				var rElse = elseBranch == null ? null : rewriteStmtList(elseBranch, scope);
				SIf(rCond, rThen, rElse, span);
			case SWhile(cond, body, span):
				var rCond = rewriteExpr(cond, scope);
				var rBody = rewriteStmtList(body, scope);
				SWhile(rCond, rBody, span);
			case SDoWhile(body, cond, span):
				var rBody = rewriteStmtList(body, scope);
				var rCond = rewriteExpr(cond, scope);
				SDoWhile(rBody, rCond, span);
			case SForIter(itemName, iter, body, span):
				var rIter = rewriteExpr(iter, scope);
				var frame = pushFrame(scope);
				bind(frame, itemName);
				var rBody = rewriteStmtList(body, scope);
				popFrame(scope);
				SForIter(itemName, rIter, rBody, span);
			case SForRange(itemName, start, end, inclusive, body, span):
				var rStart = rewriteExpr(start, scope);
				var rEnd = rewriteExpr(end, scope);
				var frame = pushFrame(scope);
				bind(frame, itemName);
				var rBody = rewriteStmtList(body, scope);
				popFrame(scope);
				SForRange(itemName, rStart, rEnd, inclusive, rBody, span);
			case SSwitch(subject, arms, defaultArm, span):
				var rSubject = rewriteExpr(subject, scope);
				var rArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (arm in arms) {
					var frame = pushFrame(scope);
					var patCells:Array<BindingCell> = [];
					collectPatternBindings(arm.pattern, frame, patCells);
					var rGuard = arm.guard == null ? null : rewriteExpr(arm.guard, scope);
					var rBody = rewriteStmtList(arm.body, scope);
					var cursor = {idx: 0};
					var rPat = applyPatternBindings(arm.pattern, patCells, cursor, scope);
					popFrame(scope);
					rArms.push({pattern: rPat, guard: rGuard, body: rBody});
				}
				var rDefault = defaultArm == null ? null : rewriteStmtList(defaultArm, scope);
				SSwitch(rSubject, rArms, rDefault, span);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				var rTry = rewriteStmtList(tryBody, scope);
				var frame = pushFrame(scope);
				bind(frame, errName);
				var rCatch = rewriteStmtList(catchBody, scope);
				popFrame(scope);
				var rFinally = finallyBody == null ? null : rewriteStmtList(finallyBody, scope);
				STryCatch(rTry, errName, catchType, rCatch, rFinally, span);
			case SReturn(value, span):
				SReturn(value == null ? null : rewriteExpr(value, scope), span);
			case SThrow(value, span):
				SThrow(rewriteExpr(value, scope), span);
			case SBreak(span):
				SBreak(span);
			case SContinue(span):
				SContinue(span);
			case SBlock(stmts, span):
				if (stmts.length == 2) {
					switch ([stmts[0], stmts[1]]) {
						case [SLocal(bName, _, _, {kind: EExt(REClone({kind: EIndex(arrExpr, _)}))}, _), SAssign({kind: EIndex({kind: EIdent(aName)}, _)}, _, _, _)] if (bName == aName):
							markMutatedRoot(arrExpr, scope);
						case _:
					}
				}
				SBlock(rewriteStmtList(stmts, scope), span);
			case SComment(text):
				SComment(text);
			case SExt(ext):
				SExt(rewriteStmtExt(ext, scope));
		};
	}

	function rewriteStmtExt(ext:RustStmtExt, scope:Array<ScopeFrame>):RustStmtExt {
		return switch (ext) {
			case RSLetElse(pattern, init, elseBody):
				var rInit = rewriteExpr(init, scope);
				var rElse = rewriteStmtList(elseBody, scope);
				var frame = pushFrame(scope);
				var patCells:Array<BindingCell> = [];
				collectPatternBindings(pattern, frame, patCells);
				var cursor = {idx: 0};
				var rPat = applyPatternBindings(pattern, patCells, cursor, scope);
				popFrame(scope);
				RSLetElse(rPat, rInit, rElse);
			case RSMatchArmBlock(pattern, guard, body):
				var frame = pushFrame(scope);
				var patCells:Array<BindingCell> = [];
				collectPatternBindings(pattern, frame, patCells);
				var rGuard = guard == null ? null : rewriteExpr(guard, scope);
				var rBody = rewriteStmtList(body, scope);
				var cursor = {idx: 0};
				var rPat = applyPatternBindings(pattern, patCells, cursor, scope);
				popFrame(scope);
				RSMatchArmBlock(rPat, rGuard, rBody);
			case RSMutAssign(target, value):
				markMutatedRoot(target, scope);
				RSMutAssign(rewriteExpr(target, scope), rewriteExpr(value, scope));
			case RSLoop(body):
				RSLoop(rewriteStmtList(body, scope));
			case RSExprTail(expr):
				RSExprTail(rewriteExpr(expr, scope));
			case RSThrowPanic(value):
				RSThrowPanic(rewriteExpr(value, scope));
			case RSTryCatchPanic(tryBody, errName, catchType, catchBody):
				var rTry = rewriteStmtList(tryBody, scope);
				var frame = pushFrame(scope);
				bind(frame, errName);
				var rCatch = rewriteStmtList(catchBody, scope);
				popFrame(scope);
				RSTryCatchPanic(rTry, errName, catchType, rCatch);
			case RSTryCatchMultiPanic(tryBody, catches):
				var rTry = rewriteStmtList(tryBody, scope);
				var rCatches = [];
				for (c in catches) {
					var frame = pushFrame(scope);
					bind(frame, c.errName);
					var rBody = rewriteStmtList(c.body, scope);
					popFrame(scope);
					rCatches.push({errName: c.errName, catchType: c.catchType, body: rBody});
				}
				RSTryCatchMultiPanic(rTry, rCatches);
		case RSRecFn(rn, rp, rr, rb):
			RSRecFn(rn, rp, rr, rewriteStmtList(rb, scope));
		};
	}

	function collectPatternBindings(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		frame:ScopeFrame,
		out:Array<BindingCell>
	):Void {
		switch (pat) {
			case PWildcard | PLit(_):
			case PBind(name, _):
				out.push(bind(frame, name));
			case PEnum(_, _, args):
				for (a in args) {
					collectPatternBindings(a, frame, out);
				}
			case PRecord(fields):
				for (f in fields) {
					collectPatternBindings(f.pattern, frame, out);
				}
			case POr(patterns):
				for (p in patterns) {
					collectPatternBindings(p, frame, out);
				}
		}
	}

	function applyPatternBindings(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<BindingCell>,
		cursor:{idx:Int},
		scope:Array<ScopeFrame>
	):TPattern<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (pat) {
			case PWildcard:
				PWildcard;
			case PBind(name, _):
				var isMut = cursor.idx < cells.length ? cells[cursor.idx].mutated : false;
				cursor.idx++;
				PBind(name, isMut);
			case PLit(expr):
				PLit(rewriteExpr(expr, scope));
			case PEnum(enumName, variantName, args):
				var rArgs:Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) {
					rArgs.push(applyPatternBindings(a, cells, cursor, scope));
				}
				PEnum(enumName, variantName, rArgs);
			case PRecord(fields):
				var rFields:Array<{name:String, pattern:TPattern<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) {
					rFields.push({
						name: f.name,
						pattern: applyPatternBindings(f.pattern, cells, cursor, scope)
					});
				}
				PRecord(rFields);
			case POr(patterns):
				var rPats:Array<TPattern<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (p in patterns) {
					rPats.push(applyPatternBindings(p, cells, cursor, scope));
				}
				POr(rPats);
		};
	}

	function rewriteExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		scope:Array<ScopeFrame>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var rKind:TExprKind<RustStmtExt, RustExprExt, RustTyExt> = switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				expr.kind;
			case EField(recv, name):
				EField(rewriteExpr(recv, scope), name);
			case EIndex(recv, index):
				EIndex(rewriteExpr(recv, scope), rewriteExpr(index, scope));
			case ECall(target, args):
				var rTarget:TCallTarget<RustStmtExt, RustExprExt, RustTyExt> = switch (target) {
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
						target;
					case TCTMethod(recv, name):
						if (isMutatingMethodForRecv(recv, name)) {
							markMutatedRoot(recv, scope);
						}
						TCTMethod(rewriteExpr(recv, scope), name);
					case TCTClosure(callee):
						markMutatedRoot(callee, scope);
						TCTClosure(rewriteExpr(callee, scope));
				};
				ECall(rTarget, rewriteExprList(args, scope));
			case EUnary(op, operand):
				EUnary(op, rewriteExpr(operand, scope));
			case EBinary(op, left, right):
				EBinary(op, rewriteExpr(left, scope), rewriteExpr(right, scope));
			case EArrayLit(elems):
				EArrayLit(rewriteExprList(elems, scope));
			case ETupleLit(elems):
				ETupleLit(rewriteExprList(elems, scope));
			case ERecordLit(typeName, fields):
				var rFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) {
					rFields.push({name: f.name, value: rewriteExpr(f.value, scope)});
				}
				ERecordLit(typeName, rFields);
			case ECond(cond, thenExpr, elseExpr):
				ECond(rewriteExpr(cond, scope), rewriteExpr(thenExpr, scope), rewriteExpr(elseExpr, scope));
			case ECast(inner, targetType, castKind):
				ECast(rewriteExpr(inner, scope), targetType, castKind);
			case ELambda(params, retType, body):
				var frame = pushFrame(scope);
				var pCells:Array<BindingCell> = [];
				for (p in params) {
					pCells.push(bind(frame, p.name));
				}
				var rBody:TLambdaBody<RustStmtExt, RustExprExt, RustTyExt> = switch (body) {
					case TLBExpr(bExpr):
						TLBExpr(rewriteExpr(bExpr, scope));
					case TLBBlock(stmts):
						TLBBlock(rewriteStmtList(stmts, scope));
				};
				var rParams:Array<TParam<RustTyExt>> = [];
				var i = 0;
				while (i < params.length) {
					var p = params[i];
					rParams.push({
						name: p.name,
						label: p.label,
						ty: p.ty,
						isMutable: pCells[i].mutated,
						isOptional: p.isOptional,
						isInout: p.isInout,
						defaultExpr: p.defaultExpr,
						span: p.span
					});
					i++;
				}
				popFrame(scope);
				ELambda(rParams, retType, rBody);
			case EBlockExpr(stmts, tail):
				var frame = pushFrame(scope);
				var rEntries:Array<RewriteStmtEntry> = [];
				for (s in stmts) {
					switch (s) {
						case SLocal(name, ty, mutability, init, span):
							var rInit = init == null ? null : rewriteExpr(init, scope);
							var cell = bind(frame, name);
							rEntries.push({
								kind: RSKLocal(name, ty, mutability, rInit, span),
								stmt: s,
								cell: cell
							});
						case SExt(RSLetElse(pattern, init, elseBody)):
							var rInit = rewriteExpr(init, scope);
							var rElse = rewriteStmtList(elseBody, scope);
							var patCells:Array<BindingCell> = [];
							collectPatternBindings(pattern, frame, patCells);
							rEntries.push({
								kind: RSKLetElse(pattern, rInit, rElse, patCells),
								stmt: s,
								cell: null
							});
						case _:
							rEntries.push({
								kind: RSKOther,
								stmt: rewriteStmt(s, scope),
								cell: null
							});
					}
				}
				var rTail = tail == null ? null : rewriteExpr(tail, scope);
				var rStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (entry in rEntries) {
					switch (entry.kind) {
						case RSKLocal(name, ty, mutability, init, span):
							var cell = entry.cell;
							var newMut:TMutability = switch (mutability) {
								case TMConst: TMConst;
								case TMFinal: (cell != null && cell.mutated) ? TMVar : TMFinal;
								case TMLet | TMVar: (cell != null && cell.mutated) ? TMVar : TMLet;
							};
							rStmts.push(SLocal(name, ty, newMut, init, span));
						case RSKLetElse(pattern, init, elseBody, cells):
							var cursor = {idx: 0};
							var rPat = applyPatternBindings(pattern, cells, cursor, scope);
							rStmts.push(SExt(RSLetElse(rPat, init, elseBody)));
						case RSKOther:
							rStmts.push(entry.stmt);
					}
				}
				popFrame(scope);
				EBlockExpr(rStmts, rTail);
			case EExt(ext):
				EExt(rewriteExprExt(ext, scope));
		};
		return {
			kind: rKind,
			ty: expr.ty,
			span: expr.span
		};
	}

	function rewriteExprExt(ext:RustExprExt, scope:Array<ScopeFrame>):RustExprExt {
		return switch (ext) {
			case RERef(isMut, inner):
				if (isMut) {
					markMutatedRoot(inner, scope);
				}
				RERef(isMut, rewriteExpr(inner, scope));
			case REDeref(inner):
				REDeref(rewriteExpr(inner, scope));
			case REClone(inner):
				REClone(rewriteExpr(inner, scope));
			case REMoveClosure(params, retType, body):
				var frame = pushFrame(scope);
				var pCells:Array<BindingCell> = [];
				for (p in params) {
					pCells.push(bind(frame, p.name));
				}
				var rBody = rewriteStmtList(body, scope);
				var rParams:Array<TParam<RustTyExt>> = [];
				var i = 0;
				while (i < params.length) {
					var p = params[i];
					rParams.push({
						name: p.name,
						label: p.label,
						ty: p.ty,
						isMutable: pCells[i].mutated,
						isOptional: p.isOptional,
						isInout: p.isInout,
						defaultExpr: p.defaultExpr,
						span: p.span
					});
					i++;
				}
				popFrame(scope);
				REMoveClosure(rParams, retType, rBody);
			case REBorrowClosure(params, retType, body):
				var frame = pushFrame(scope);
				var pCells:Array<BindingCell> = [];
				for (p in params) {
					pCells.push(bind(frame, p.name));
				}
				var rBody = rewriteStmtList(body, scope);
				var rParams:Array<TParam<RustTyExt>> = [];
				var i = 0;
				while (i < params.length) {
					var p = params[i];
					rParams.push({
						name: p.name,
						label: p.label,
						ty: p.ty,
						isMutable: pCells[i].mutated,
						isOptional: p.isOptional,
						isInout: p.isInout,
						defaultExpr: p.defaultExpr,
						span: p.span
					});
					i++;
				}
				popFrame(scope);
				REBorrowClosure(rParams, retType, rBody);
			case RETryOp(inner):
				RETryOp(rewriteExpr(inner, scope));
			case RERcRefCellNew(inner):
				RERcRefCellNew(rewriteExpr(inner, scope));
			case REBorrowCall(recv, isMut):
				if (isMut) {
					markMutatedRoot(recv, scope);
				}
				REBorrowCall(rewriteExpr(recv, scope), isMut);
			case REVecMacro(elems):
				REVecMacro(rewriteExprList(elems, scope));
			case RESliceLit(elems):
				RESliceLit(rewriteExprList(elems, scope));
			case REVecWithCapacity(cap):
				REVecWithCapacity(rewriteExpr(cap, scope));
			case REFormatMacro(fmt, args):
				REFormatMacro(fmt, rewriteExprList(args, scope));
			case REMatchArm(subject, arms):
				var rSubject = rewriteExpr(subject, scope);
				var rArms:Array<{
					pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
					guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
					value:TExpr<RustStmtExt, RustExprExt, RustTyExt>
				}> = [];
				for (arm in arms) {
					var frame = pushFrame(scope);
					var patCells:Array<BindingCell> = [];
					collectPatternBindings(arm.pat, frame, patCells);
					var rGuard = arm.guard == null ? null : rewriteExpr(arm.guard, scope);
					var rVal = rewriteExpr(arm.value, scope);
					var cursor = {idx: 0};
					var rPat = applyPatternBindings(arm.pat, patCells, cursor, scope);
					popFrame(scope);
					rArms.push({pat: rPat, guard: rGuard, value: rVal});
				}
				REMatchArm(rSubject, rArms);
			case REIfExpr(cond, thenExpr, elseExpr):
				REIfExpr(rewriteExpr(cond, scope), rewriteExpr(thenExpr, scope), rewriteExpr(elseExpr, scope));
			case REStructLit(typeName, fields, spread):
				var rFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) {
					rFields.push({name: f.name, value: rewriteExpr(f.value, scope)});
				}
				var rSpread = spread == null ? null : rewriteExpr(spread, scope);
				REStructLit(typeName, rFields, rSpread);
			case REPathCall(segments, args):
				REPathCall(segments, rewriteExprList(args, scope));
			case REUnsafe(body):
				REUnsafe(rewriteStmtList(body, scope));
			case REBoxNew(inner):
				REBoxNew(rewriteExpr(inner, scope));
			case REStructEnumMatch(subject, arms):
				var rSubject = rewriteExpr(subject, scope);
				var rArms:Array<RustStructEnumArm> = [];
				for (arm in arms) {
					var frame = pushFrame(scope);
					for (f in arm.fields) {
						if (f.bind != "_") {
							bind(frame, f.bind);
						}
					}
					var rVal = rewriteExpr(arm.value, scope);
					popFrame(scope);
					rArms.push({
						enumName: arm.enumName,
						variantName: arm.variantName,
						fields: arm.fields,
						isWildcard: arm.isWildcard,
						value: rVal
					});
				}
				REStructEnumMatch(rSubject, rArms);
			case REStaticMutexGet(name):
				REStaticMutexGet(name);
			case REStaticMutexSet(name, value):
				REStaticMutexSet(name, rewriteExpr(value, scope));
			case REBlockUnit(stmts):
				REBlockUnit(rewriteStmtList(stmts, scope));
		};
	}

	function isMutPropCandidateType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyArray(_, _): true;
			case TTyNullable(inner): isMutPropCandidateType(inner);
			case TTyNamed(_, name, _):
				switch (name) {
					case "i8" | "i16" | "i32" | "i64" | "i128" | "isize"
						| "u8" | "u16" | "u32" | "u64" | "u128" | "usize"
						| "f32" | "f64" | "bool" | "char" | "()" | "TiqianFloat"
						| "SortedMapTable" | "SortedSetTable": false;
					case _: true;
				};
			case _: false;
		};
	}

	function isMutPropCandidateParam(p:TParam<RustTyExt>):Bool {
		if (p.name == "self" || p.isInout) {
			return false;
		}
		return isMutPropCandidateType(p.ty);
	}

	function isMutPropCalleeParam(p:TParam<RustTyExt>):Bool {
		if (p.name == "self" || p.isInout) {
			return false;
		}
		return switch (p.ty) {
			case TTyExt(RTRef(true, _, _)): true;
			case _: p.isMutable && isMutPropCandidateParam(p);
		};
	}

	function addMutParamIdx(map:Map<String, Array<Int>>, key:String, idx:Int):Bool {
		var arr = map.get(key);
		if (arr == null) {
			map.set(key, [idx]);
			return true;
		}
		for (existing in arr) {
			if (existing == idx) {
				return false;
			}
		}
		arr.push(idx);
		return true;
	}

	function collectMutPropCalleeFunc(
		key:String,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		isStatic:Bool,
		map:Map<String, Array<Int>>
	):Void {
		var off = (!isStatic && fn.params.length > 0 && fn.params[0].name == "self") ? 1 : 0;
		var i = off;
		while (i < fn.params.length) {
			if (isMutPropCalleeParam(fn.params[i])) {
				addMutParamIdx(map, key, i - off);
			}
			i++;
		}
	}

	function collectMutPropDecl(
		moduleName:String,
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		map:Map<String, Array<Int>>
	):Void {
		switch (d) {
			case DFunc(fn):
				collectMutPropCalleeFunc(moduleName + "::" + fn.name, fn, true, map);
			case DClass(sdecl):
				for (sm in sdecl.staticMethods) {
					collectMutPropCalleeFunc(sdecl.name + "." + sm.name, sm, true, map);
				}
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					if (m.isStatic) {
						collectMutPropCalleeFunc(typeName + "." + m.name, m, true, map);
					}
				}
			case DExt(RDAttr(_, inner)):
				collectMutPropDecl(moduleName, inner, map);
			case _:
		}
	}

	function propagateMutParams(
		files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		var map = new Map<String, Array<Int>>();
		for (f in files) {
			for (d in f.decls) {
				collectMutPropDecl(f.moduleName, d, map);
			}
		}
		if (Lambda.count(map) == 0) {
			return files;
		}
		function directIdentArg(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
			return switch (e.kind) {
				case EIdent(n): n;
				case EExt(RERef(_, inner)):
					switch (inner.kind) {
						case EIdent(n): n;
						case _: null;
					}
				case _: null;
			};
		}
		function findMutIdxsInBody(
			moduleName:String,
			body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
			paramNames:Map<String, Int>,
			out:Map<String, Bool>
		):Void {
			var visitStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>->Void = null;
			function checkArgs(key:Null<String>, args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Void {
				if (key == null) return;
				var idxs = map.get(key);
				if (idxs == null) return;
				for (idx in idxs) {
					if (idx >= 0 && idx < args.length) {
						var nm = directIdentArg(args[idx]);
						if (nm != null && paramNames.exists(nm)) {
							out.set(nm, true);
						}
					}
				}
			}
			function visitExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
				switch (e.kind) {
					case ECall(target, args):
						var key:Null<String> = switch (target) {
							case TCTStaticMethod(tn, mn): tn + "." + mn;
							case TCTFreeFunc(mn, modName): (modName != null ? modName : moduleName) + "::" + mn;
							case TCTMethod(r, _):
								visitExpr(r);
								null;
							case TCTClosure(c):
								visitExpr(c);
								null;
							case TCTNew(_, _): null;
						};
						checkArgs(key, args);
						for (a in args) visitExpr(a);
					case EExt(ext):
						switch (ext) {
							case REPathCall(segments, args):
								var key:Null<String> = if (segments.length == 2) {
									segments[0] + "." + segments[1];
								} else if (segments.length == 1) {
									moduleName + "::" + segments[0];
								} else null;
								checkArgs(key, args);
								for (a in args) visitExpr(a);
							case RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner)
								| RERcRefCellNew(inner) | REBorrowCall(inner, _) | REBoxNew(inner):
								visitExpr(inner);
							case REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss) | REUnsafe(ss) | REBlockUnit(ss):
								for (s in ss) visitStmt(s);
							case REVecMacro(el) | RESliceLit(el) | REFormatMacro(_, el):
								for (elItem in el) visitExpr(elItem);
							case REVecWithCapacity(cap): visitExpr(cap);
							case REMatchArm(subj, arms):
								visitExpr(subj);
								for (arm in arms) {
									if (arm.guard != null) visitExpr(arm.guard);
									visitExpr(arm.value);
								}
							case REIfExpr(c, t, el):
								visitExpr(c); visitExpr(t); visitExpr(el);
							case REStructLit(_, fl, sp):
								for (f in fl) visitExpr(f.value);
								if (sp != null) visitExpr(sp);
							case REStructEnumMatch(subj, arms):
								visitExpr(subj);
								for (arm in arms) visitExpr(arm.value);
							case REStaticMutexSet(_, v): visitExpr(v);
							case REStaticMutexGet(_):
						}
					case EField(r, _): visitExpr(r);
					case EIndex(r, idx): visitExpr(r); visitExpr(idx);
					case EUnary(_, o): visitExpr(o);
					case EBinary(_, l, r): visitExpr(l); visitExpr(r);
					case EArrayLit(el) | ETupleLit(el): for (x in el) visitExpr(x);
					case ERecordLit(_, fl): for (f in fl) visitExpr(f.value);
					case ECond(c, t, el): visitExpr(c); visitExpr(t); visitExpr(el);
					case ECast(inner, _, _): visitExpr(inner);
					case ELambda(_, _, TLBExpr(b)): visitExpr(b);
					case ELambda(_, _, TLBBlock(ss)): for (s in ss) visitStmt(s);
					case EBlockExpr(ss, tail):
						for (s in ss) visitStmt(s);
						if (tail != null) visitExpr(tail);
					case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				}
			}
			visitStmt = function(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Void {
				switch (s) {
					case SLocal(_, _, _, init, _): if (init != null) visitExpr(init);
					case SAssign(t, _, v, _): visitExpr(t); visitExpr(v);
					case SExpr(e, _): visitExpr(e);
					case SIf(c, tb, eb, _):
						visitExpr(c);
						for (x in tb) visitStmt(x);
						if (eb != null) for (x in eb) visitStmt(x);
					case SWhile(c, b, _): visitExpr(c); for (x in b) visitStmt(x);
					case SDoWhile(b, c, _): for (x in b) visitStmt(x); visitExpr(c);
					case SForIter(_, iter, b, _): visitExpr(iter); for (x in b) visitStmt(x);
					case SForRange(_, st, en, _, b, _): visitExpr(st); visitExpr(en); for (x in b) visitStmt(x);
					case SSwitch(subj, arms, def, _):
						visitExpr(subj);
						for (arm in arms) {
							if (arm.guard != null) visitExpr(arm.guard);
							for (x in arm.body) visitStmt(x);
						}
						if (def != null) for (x in def) visitStmt(x);
					case STryCatch(tb, _, _, cb, fb, _):
						for (x in tb) visitStmt(x);
						for (x in cb) visitStmt(x);
						if (fb != null) for (x in fb) visitStmt(x);
					case SReturn(v, _): if (v != null) visitExpr(v);
					case SThrow(v, _): visitExpr(v);
					case SBlock(ss, _): for (x in ss) visitStmt(x);
					case SBreak(_) | SContinue(_) | SComment(_):
					case SExt(ext):
						switch (ext) {
							case RSLetElse(_, init, eb): visitExpr(init); for (x in eb) visitStmt(x);
							case RSMatchArmBlock(_, g, b): if (g != null) visitExpr(g); for (x in b) visitStmt(x);
							case RSMutAssign(t, v): visitExpr(t); visitExpr(v);
							case RSLoop(b): for (x in b) visitStmt(x);
							case RSExprTail(e): visitExpr(e);
							case RSThrowPanic(v): visitExpr(v);
							case RSTryCatchPanic(tb, _, _, cb): for (x in tb) visitStmt(x); for (x in cb) visitStmt(x);
							case RSTryCatchMultiPanic(tb, cs):
								for (x in tb) visitStmt(x);
								for (c in cs) for (x in c.body) visitStmt(x);
							case RSRecFn(_, _, _, b):
								for (x in b) visitStmt(x);
						}
				}
			};
			for (s in body) visitStmt(s);
		}
		var changed = true;
		var curFiles = files;
		while (changed) {
			changed = false;
			var nextFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			function rewriteFn(
				moduleName:String,
				calleeKey:Null<String>,
				isStatic:Bool,
				fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
			):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
				if (fn.body == null) return fn;
				var off = (!isStatic && fn.params.length > 0 && fn.params[0].name == "self") ? 1 : 0;
				var candMap = new Map<String, Int>();
				var i = off;
				while (i < fn.params.length) {
					var p = fn.params[i];
					if (!p.isMutable && isMutPropCandidateParam(p)) {
						candMap.set(p.name, i);
					}
					i++;
				}
				if (Lambda.count(candMap) == 0) return fn;
				var mark = new Map<String, Bool>();
				findMutIdxsInBody(moduleName, fn.body, candMap, mark);
				if (Lambda.count(mark) == 0) return fn;
				var newParams:Array<TParam<RustTyExt>> = [];
				var pi = 0;
				while (pi < fn.params.length) {
					var p = fn.params[pi];
					if (mark.exists(p.name) && pi >= off) {
						changed = true;
						if (calleeKey != null) {
							addMutParamIdx(map, calleeKey, pi - off);
						}
						newParams.push({
							name: p.name,
							label: p.label,
							ty: p.ty,
							isMutable: true,
							isOptional: p.isOptional,
							isInout: p.isInout,
							defaultExpr: p.defaultExpr,
							span: p.span
						});
					} else {
						newParams.push(p);
					}
					pi++;
				}
				return {
					name: fn.name, visibility: fn.visibility, typeParams: fn.typeParams, params: newParams,
					retType: fn.retType, body: fn.body, isStatic: fn.isStatic, isAsync: fn.isAsync,
					isOverride: fn.isOverride, span: fn.span
				};
			}
			function rewritePropDecl(
				moduleName:String,
				d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
			):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
				return switch (d) {
					case DFunc(fn):
						DFunc(rewriteFn(moduleName, moduleName + "::" + fn.name, true, fn));
					case DClass(s):
						DClass({
							fullName: s.fullName, name: s.name, visibility: s.visibility, isValueType: s.isValueType,
							isDataClass: s.isDataClass, isFinal: s.isFinal, typeParams: s.typeParams, superType: s.superType,
							interfaces: s.interfaces, ctor: s.ctor != null ? rewriteFn(moduleName, null, false, s.ctor) : null,
							fields: s.fields,
							methods: s.methods.map(function(m) return rewriteFn(moduleName, null, false, m)),
							statics: s.statics,
							staticMethods: s.staticMethods.map(function(sm) return rewriteFn(moduleName, s.name + "." + sm.name, true, sm)),
							span: s.span
						});
					case DExt(RDImplBlock(tn, tp, ms, wt)):
						DExt(RDImplBlock(tn, tp, ms.map(function(m) return rewriteFn(moduleName, m.isStatic ? tn + "." + m.name : null, m.isStatic, m)), wt));
					case DExt(RDTraitImpl(tr, tn, tp, ms)):
						DExt(RDTraitImpl(tr, tn, tp, ms.map(function(m) return rewriteFn(moduleName, null, m.isStatic, m))));
					case DExt(RDAttr(a, inner)):
						DExt(RDAttr(a, rewritePropDecl(moduleName, inner)));
					case _: d;
				};
			}
			for (f in curFiles) {
				nextFiles.push({
					moduleName: f.moduleName, outputPath: f.outputPath, isTest: f.isTest,
					headerComments: f.headerComments, imports: f.imports, requiredHelpers: f.requiredHelpers,
					decls: f.decls.map(function(d) return rewritePropDecl(f.moduleName, d))
				});
			}
			curFiles = nextFiles;
		}
		return curFiles;
	}

	function collectMutSliceParams(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		out:Map<String, Array<Int>>
	):Void {
		var record = function(key:String, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>, offset:Int):Void {
			var idxs:Array<Int> = [];
			var pi = offset;
			while (pi < fn.params.length) {
				var p = fn.params[pi];
				var isMutSlice = p.isMutable && (switch (p.ty) {
					case TTyExt(RTSlice(_, _)): true;
					case _: false;
				});
				if (isMutSlice) {
					idxs.push(pi - offset);
				}
				pi++;
			}
			if (idxs.length > 0) {
				out.set(key, idxs);
			}
		};
		switch (d) {
			case DClass(sdecl):
				for (m in sdecl.methods) {
					var off = (m.params.length > 0 && m.params[0].name == "self") ? 1 : 0;
					record(sdecl.name + "::" + m.name, m, off);
				}
				for (sm in sdecl.staticMethods) {
					record(sdecl.name + "::" + sm.name, sm, 0);
				}
			case DFunc(fn):
				record(fn.name, fn, 0);
			case DExt(RDAttr(_, inner)):
				collectMutSliceParams(inner, out);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					var off = (m.params.length > 0 && m.params[0].name == "self") ? 1 : 0;
					record(typeName + "::" + m.name, m, off);
				}
			case DExt(RDTraitImpl(_, typeName, _, methods)):
				for (m in methods) {
					var off = (m.params.length > 0 && m.params[0].name == "self") ? 1 : 0;
					record(typeName + "::" + m.name, m, off);
				}
			case _:
		}
	}

	function upgradeMutSliceCallsInFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		mutSliceMap:Map<String, Array<Int>>
	):{file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>, changed:Bool} {
		var changed = false;
		var upStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>->TStmt<RustStmtExt, RustExprExt, RustTyExt> = null;
		function upExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (e.kind) {
				case ECall(target, args):
					var nArgs = args.map(upExpr);
					var key:Null<String> = switch (target) {
						case TCTStaticMethod(tn, mn): tn + "::" + mn;
						case TCTMethod(recv, mn):
							var rName:Null<String> = recv.ty != null ? switch (recv.ty) {
								case TTyNamed(_, n, _): n;
								case TTyExt(RTRef(_, _, TTyNamed(_, n, _))): n;
								case TTyExt(RTRcRefCell(TTyNamed(_, n, _))): n;
								case _: null;
							} : null;
							rName != null ? (rName + "::" + mn) : null;
						case TCTFreeFunc(mn, _): mn;
						case _: null;
					};
					var idxs = key != null ? mutSliceMap.get(key) : null;
					if (idxs != null) {
						for (idx in idxs) {
							if (idx >= 0 && idx < nArgs.length) {
								var a = nArgs[idx];
								nArgs[idx] = switch (a.kind) {
									case EExt(RERef(false, inner)):
										changed = true;
										var uw = RustBorrowRewritePass.unwrapSelfCapMoveClosure(inner);
										CoreAst.mkExpr(EExt(RERef(true, uw)), TTyExt(RTRef(true, null, uw.ty)), a.span);
									case EExt(RERef(true, inner)):
										var uw = RustBorrowRewritePass.unwrapSelfCapMoveClosure(inner);
										if (uw != inner) {
											changed = true;
											CoreAst.mkExpr(EExt(RERef(true, uw)), a.ty, a.span);
										} else {
											a;
										}
									case _:
										changed = true;
										var uw = RustBorrowRewritePass.unwrapSelfCapMoveClosure(a);
										CoreAst.mkExpr(EExt(RERef(true, uw)), TTyExt(RTRef(true, null, uw.ty)), a.span);
								};
							}
						}
					}
					var nTarget = switch (target) {
						case TCTMethod(r, mn): TCTMethod(upExpr(r), mn);
						case TCTClosure(c): TCTClosure(upExpr(c));
						case _: target;
					};
					CoreAst.mkExpr(ECall(nTarget, nArgs), e.ty, e.span);
				case EBlockExpr(stmts, tail):
					CoreAst.mkExpr(EBlockExpr(stmts.map(upStmt), tail != null ? upExpr(tail) : null), e.ty, e.span);
				case EField(r, f): CoreAst.mkExpr(EField(upExpr(r), f), e.ty, e.span);
				case EIndex(r, i): CoreAst.mkExpr(EIndex(upExpr(r), upExpr(i)), e.ty, e.span);
				case EUnary(op, o): CoreAst.mkExpr(EUnary(op, upExpr(o)), e.ty, e.span);
				case EBinary(op, l, r): CoreAst.mkExpr(EBinary(op, upExpr(l), upExpr(r)), e.ty, e.span);
				case ECond(c, t, el): CoreAst.mkExpr(ECond(upExpr(c), upExpr(t), upExpr(el)), e.ty, e.span);
				case ECast(inner, ty, k): CoreAst.mkExpr(ECast(upExpr(inner), ty, k), e.ty, e.span);
				case EArrayLit(el): CoreAst.mkExpr(EArrayLit(el.map(upExpr)), e.ty, e.span);
				case ETupleLit(el): CoreAst.mkExpr(ETupleLit(el.map(upExpr)), e.ty, e.span);
				case ERecordLit(tn, fl):
					CoreAst.mkExpr(ERecordLit(tn, fl.map(function(fi) return {name: fi.name, value: upExpr(fi.value)})), e.ty, e.span);
				case ELambda(ps, rt, TLBExpr(b)): CoreAst.mkExpr(ELambda(ps, rt, TLBExpr(upExpr(b))), e.ty, e.span);
				case ELambda(ps, rt, TLBBlock(bs)): CoreAst.mkExpr(ELambda(ps, rt, TLBBlock(bs.map(upStmt))), e.ty, e.span);
				case EExt(RERef(isMut, inner)): CoreAst.mkExpr(EExt(RERef(isMut, upExpr(inner))), e.ty, e.span);
				case EExt(REDeref(inner)): CoreAst.mkExpr(EExt(REDeref(upExpr(inner))), e.ty, e.span);
				case EExt(REClone(inner)): CoreAst.mkExpr(EExt(REClone(upExpr(inner))), e.ty, e.span);
				case EExt(REIfExpr(c, t, el)): CoreAst.mkExpr(EExt(REIfExpr(upExpr(c), upExpr(t), upExpr(el))), e.ty, e.span);
				case EExt(REBlockUnit(bs)): CoreAst.mkExpr(EExt(REBlockUnit(bs.map(upStmt))), e.ty, e.span);
				case EExt(REMatchArm(subj, arms)):
					CoreAst.mkExpr(EExt(REMatchArm(upExpr(subj), arms.map(function(a) return {pat: a.pat, guard: a.guard != null ? upExpr(a.guard) : null, value: upExpr(a.value)}))), e.ty, e.span);
				case EExt(REStructEnumMatch(subj, arms)):
					CoreAst.mkExpr(EExt(REStructEnumMatch(upExpr(subj), arms.map(function(a) return {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: upExpr(a.value)}))), e.ty, e.span);
				case EExt(REBoxNew(inner)): CoreAst.mkExpr(EExt(REBoxNew(upExpr(inner))), e.ty, e.span);
				case _: e;
			};
		}
		upStmt = function(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (s) {
				case SLocal(n, ty, mut, init, sp): SLocal(n, ty, mut, init != null ? upExpr(init) : null, sp);
				case SAssign(t, op, v, sp): SAssign(upExpr(t), op, upExpr(v), sp);
				case SExpr(e, sp): SExpr(upExpr(e), sp);
				case SIf(c, tb, eb, sp): SIf(upExpr(c), tb.map(upStmt), eb != null ? eb.map(upStmt) : null, sp);
				case SWhile(c, b, sp): SWhile(upExpr(c), b.map(upStmt), sp);
				case SDoWhile(b, c, sp): SDoWhile(b.map(upStmt), upExpr(c), sp);
				case SForIter(it, iter, b, sp): SForIter(it, upExpr(iter), b.map(upStmt), sp);
				case SForRange(it, st, en, inc, b, sp): SForRange(it, upExpr(st), upExpr(en), inc, b.map(upStmt), sp);
				case SBlock(b, sp): SBlock(b.map(upStmt), sp);
				case SReturn(v, sp): SReturn(v != null ? upExpr(v) : null, sp);
				case SSwitch(subj, arms, def, sp):
					SSwitch(upExpr(subj), arms.map(function(a) return {pattern: a.pattern, guard: a.guard != null ? upExpr(a.guard) : null, body: a.body.map(upStmt)}), def != null ? def.map(upStmt) : null, sp);
				case SExt(RSLetElse(pat, init, eb)): SExt(RSLetElse(pat, upExpr(init), eb.map(upStmt)));
				case SExt(RSMutAssign(t, v)): SExt(RSMutAssign(upExpr(t), upExpr(v)));
				case _: s;
			};
		};
		function upFn(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
			return {
				name: fn.name, visibility: fn.visibility, typeParams: fn.typeParams, params: fn.params,
				retType: fn.retType, body: fn.body != null ? fn.body.map(upStmt) : null,
				isStatic: fn.isStatic, isAsync: fn.isAsync, isOverride: fn.isOverride, span: fn.span
			};
		}
		function upDecl(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
			return switch (d) {
				case DClass(s): DClass({fullName: s.fullName, name: s.name, visibility: s.visibility, isValueType: s.isValueType, isDataClass: s.isDataClass, isFinal: s.isFinal, typeParams: s.typeParams, superType: s.superType, interfaces: s.interfaces, ctor: s.ctor != null ? upFn(s.ctor) : null, fields: s.fields, methods: s.methods.map(upFn), statics: s.statics, staticMethods: s.staticMethods.map(upFn), span: s.span});
				case DFunc(fn): DFunc(upFn(fn));
				case DExt(RDAttr(a, inner)): DExt(RDAttr(a, upDecl(inner)));
				case DExt(RDImplBlock(tn, tp, ms, wt)): DExt(RDImplBlock(tn, tp, ms.map(upFn), wt));
				case DExt(RDTraitImpl(tr, tn, tp, ms)): DExt(RDTraitImpl(tr, tn, tp, ms.map(upFn)));
				case _: d;
			};
		}
		return {
			file: {
				moduleName: file.moduleName, outputPath: file.outputPath, isTest: file.isTest,
				headerComments: file.headerComments, imports: file.imports, requiredHelpers: file.requiredHelpers,
				decls: file.decls.map(upDecl)
			},
			changed: changed
		};
	}

	function rewriteExprList(
		exprs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		scope:Array<ScopeFrame>
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (e in exprs) {
			out.push(rewriteExpr(e, scope));
		}
		return out;
	}
}

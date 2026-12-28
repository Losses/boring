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
 * Infers exact `mut` requirements for Rust local bindings, parameters, and
 * pattern bindings using lexically scoped mutation tracking.
 *
 * Marks bindings mutated via `SAssign`, `RSMutAssign`, `RERef(true, _)`, or
 * `REBorrowCall(_, true)` (resolving root identifiers through `EField`,
 * `EIndex`, `REDeref`, and `RERef`), while clearing spurious `mut` flags on
 * bindings that are never mutated.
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
			files.push(runFile(f));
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
					reinferred.push(runFile(f));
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

	function markMutatedRoot(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>, scope:Array<ScopeFrame>):Void {
		var root = extractRootIdent(expr);
		if (root == null) {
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
				| "dedup" | "push_str" | "set" | "put" | "add" | "add_str"
				| "add_char" | "add_byte" | "add_bytes" | "write_byte"
				| "write_bytes" | "u8" | "u16" | "u32" | "f64" | "str"
				| "tag" | "bool" | "emit_bits" | "bytes_str_list" | "raw"
				| "intern" | "unshift" | "shift" | "blit" | "copy_from_slice":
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
							case PEnum("Option" | "", "None", []):
								switch (a.value.kind) {
									case ECall(TCTFreeFunc("unreachable!", _), []) | EExt(REPathCall(["unreachable!"], [])):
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
			case SForIter(_, it, b, _): exprCallsSelfMethod(it, mutNames) || stmtsCallSelfMethod(b, mutNames);
			case SForRange(_, start, end, _, b, _): exprCallsSelfMethod(start, mutNames) || exprCallsSelfMethod(end, mutNames) || stmtsCallSelfMethod(b, mutNames);
			case SReturn(v, _): v != null && exprCallsSelfMethod(v, mutNames);
			case SBlock(b, _): stmtsCallSelfMethod(b, mutNames);
			case SThrow(v, _): exprCallsSelfMethod(v, mutNames);
			case SSwitch(subj, cases, def, _):
				if (exprCallsSelfMethod(subj, mutNames)) return true;
				for (cs in cases) {
					if ((cs.guard != null && exprCallsSelfMethod(cs.guard, mutNames)) || stmtsCallSelfMethod(cs.body, mutNames)) return true;
				}
				def != null && stmtsCallSelfMethod(def, mutNames);
			case _: false;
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
			case _: false;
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
		var bodyIn = (!localsOnly && fn.params.length > 0 && fn.params[0].name == "self")
			? rewriteSelfFieldOptionAliases(fn.body)
			: fn.body;
		if (!localsOnly) {
			bodyIn = rewriteIndexedMutWritebacks(bodyIn);
		}
		var body = rewriteStmtList(bodyIn, scope);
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
						| "f32" | "f64" | "bool" | "char" | "()" | "TiqianFloat": false;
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
					record(m.name, m, off);
					record(sdecl.name + "." + m.name, m, off);
				}
				for (sm in sdecl.staticMethods) {
					record(sdecl.name + "." + sm.name, sm, 0);
				}
			case DFunc(fn):
				record(fn.name, fn, 0);
			case DExt(RDAttr(_, inner)):
				collectMutSliceParams(inner, out);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					var off = (m.params.length > 0 && m.params[0].name == "self") ? 1 : 0;
					record(m.name, m, off);
					record(typeName + "." + m.name, m, off);
				}
			case DExt(RDTraitImpl(_, typeName, _, methods)):
				for (m in methods) {
					var off = (m.params.length > 0 && m.params[0].name == "self") ? 1 : 0;
					record(m.name, m, off);
					record(typeName + "." + m.name, m, off);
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
						case TCTStaticMethod(tn, mn): tn + "." + mn;
						case TCTMethod(_, mn): mn;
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
										CoreAst.mkExpr(EExt(RERef(true, inner)), TTyExt(RTRef(true, null, inner.ty)), a.span);
									case EExt(RERef(true, _)):
										a;
									case _:
										changed = true;
										CoreAst.mkExpr(EExt(RERef(true, a)), TTyExt(RTRef(true, null, a.ty)), a.span);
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

	function rewriteSelfFieldOptionAliases(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		var aliases = new Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}>();
		while (i < stmts.length) {
			var s = stmts[i];
			var promoted = false;
			switch (s) {
				case SLocal(localName, ty, _, init, sp) if (localName != "self" && init != null && ty != null && switch (ty) { case TTyNullable(_): true; case _: false; }):
					var selfField:Null<{fieldName:String, fieldTy:TType<RustTyExt>}> = switch (init.kind) {
						case EField({kind: EIdent("self")}, f): {fieldName: f, fieldTy: init.ty != null ? init.ty : ty};
						case EExt(REClone({kind: EField({kind: EIdent("self")}, f), ty: innerTy})): {fieldName: f, fieldTy: innerTy != null ? innerTy : ty};
						case _: null;
					};
					if (selfField != null) {
						var rest = stmts.slice(i + 1);
						if (!stmtsReassignIdent(rest, localName)
							&& !stmtsReassignSelfField(rest, selfField.fieldName)
							&& !stmtsCallOtherSelfMethod(rest)
							&& stmtsHaveMutCallOnAlias(rest, localName)) {
							aliases.set(localName, {fieldName: selfField.fieldName, selfFieldTy: selfField.fieldTy, span: sp});
							promoted = true;
						}
					}
				case SLocal(localName, _, _, _, _) if (aliases.exists(localName)):
					s = substAliasInStmt(s, aliases);
					aliases.remove(localName);
				case _:
			}
			if (!promoted) {
				out.push(Lambda.count(aliases) > 0 ? substAliasInStmt(s, aliases) : s);
			}
			i = i + 1;
		}
		return out;
	}

	function cloneAliasMap(
		aliases:Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}>
	):Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}> {
		var out = new Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}>();
		for (k in aliases.keys()) {
			out.set(k, aliases.get(k));
		}
		return out;
	}

	function stripPatternShadows(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		aliases:Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}>
	):Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}> {
		var out = cloneAliasMap(aliases);
		removePatternNames(pat, out);
		return out;
	}

	function removePatternNames(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		aliases:Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}>
	):Void {
		switch (pat) {
			case PWildcard | PLit(_):
			case PBind(name, _):
				aliases.remove(name);
			case PEnum(_, _, args):
				for (a in args) removePatternNames(a, aliases);
			case PRecord(fields):
				for (f in fields) removePatternNames(f.pattern, aliases);
			case POr(patterns):
				for (p in patterns) removePatternNames(p, aliases);
			case _:
		}
	}

	function substAliasInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		aliases:Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var cur = cloneAliasMap(aliases);
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			switch (s) {
				case SLocal(localName, _, _, _, _) if (cur.exists(localName)):
					out.push(substAliasInStmt(s, cur));
					cur.remove(localName);
				case _:
					out.push(Lambda.count(cur) > 0 ? substAliasInStmt(s, cur) : s);
			}
		}
		return out;
	}

	function stmtsCallOtherSelfMethod(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
		for (s in stmts) {
			if (stmtCallsOtherSelfMethod(s)) return true;
		}
		return false;
	}

	function stmtCallsOtherSelfMethod(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprCallsOtherSelfMethod(init);
			case SAssign(t, _, v, _): exprCallsOtherSelfMethod(t) || exprCallsOtherSelfMethod(v);
			case SExpr(e, _): exprCallsOtherSelfMethod(e);
			case SIf(c, tb, eb, _): exprCallsOtherSelfMethod(c) || stmtsCallOtherSelfMethod(tb) || (eb != null && stmtsCallOtherSelfMethod(eb));
			case SWhile(c, b, _) | SDoWhile(b, c, _): exprCallsOtherSelfMethod(c) || stmtsCallOtherSelfMethod(b);
			case SForIter(_, iter, b, _): exprCallsOtherSelfMethod(iter) || stmtsCallOtherSelfMethod(b);
			case SForRange(_, st, en, _, b, _): exprCallsOtherSelfMethod(st) || exprCallsOtherSelfMethod(en) || stmtsCallOtherSelfMethod(b);
			case SBlock(b, _) | SExt(RSLoop(b)): stmtsCallOtherSelfMethod(b);
			case SSwitch(subj, arms, def, _):
				if (exprCallsOtherSelfMethod(subj)) return true;
				for (a in arms) if ((a.guard != null && exprCallsOtherSelfMethod(a.guard)) || stmtsCallOtherSelfMethod(a.body)) return true;
				def != null && stmtsCallOtherSelfMethod(def);
			case SReturn(v, _): v != null && exprCallsOtherSelfMethod(v);
			case SThrow(v, _): exprCallsOtherSelfMethod(v);
			case SExt(RSMutAssign(t, v)): exprCallsOtherSelfMethod(t) || exprCallsOtherSelfMethod(v);
			case SExt(RSExprTail(e)): exprCallsOtherSelfMethod(e);
			case SExt(RSLetElse(_, init, eb)): exprCallsOtherSelfMethod(init) || stmtsCallOtherSelfMethod(eb);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && exprCallsOtherSelfMethod(g)) || stmtsCallOtherSelfMethod(b);
			case _: false;
		};
	}

	function exprCallsOtherSelfMethod(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod({kind: EIdent("self")}, _), _): true;
			case ECall(TCTMethod(recv, _), args):
				if (exprCallsOtherSelfMethod(recv)) return true;
				for (a in args) if (exprCallsOtherSelfMethod(a)) return true;
				false;
			case ECall(TCTClosure(c), args):
				if (exprCallsOtherSelfMethod(c)) return true;
				for (a in args) if (exprCallsOtherSelfMethod(a)) return true;
				false;
			case ECall(_, args):
				for (a in args) if (exprCallsOtherSelfMethod(a)) return true;
				false;
			case EField(r, _): exprCallsOtherSelfMethod(r);
			case EIndex(r, idx): exprCallsOtherSelfMethod(r) || exprCallsOtherSelfMethod(idx);
			case EUnary(_, o): exprCallsOtherSelfMethod(o);
			case EBinary(_, l, r): exprCallsOtherSelfMethod(l) || exprCallsOtherSelfMethod(r);
			case ECond(c, t, el) | EExt(REIfExpr(c, t, el)): exprCallsOtherSelfMethod(c) || exprCallsOtherSelfMethod(t) || exprCallsOtherSelfMethod(el);
			case ECast(inner, _, _): exprCallsOtherSelfMethod(inner);
			case EBlockExpr(ss, tail): stmtsCallOtherSelfMethod(ss) || (tail != null && exprCallsOtherSelfMethod(tail));
			case EExt(REBlockUnit(ss)) | EExt(REUnsafe(ss)): stmtsCallOtherSelfMethod(ss);
			case EExt(REMatchArm(subj, arms)):
				if (exprCallsOtherSelfMethod(subj)) return true;
				for (a in arms) if ((a.guard != null && exprCallsOtherSelfMethod(a.guard)) || exprCallsOtherSelfMethod(a.value)) return true;
				false;
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REBoxNew(inner)):
				exprCallsOtherSelfMethod(inner);
			case _: false;
		};
	}

	function stmtsReassignIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (s in stmts) {
			if (stmtReassignsIdent(s, name)) return true;
		}
		return false;
	}

	function stmtReassignsIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SAssign({kind: EIdent(n)}, _, _, _) if (n == name): true;
			case SAssign(_, _, v, _): exprReassignsIdent(v, name);
			case SExt(RSMutAssign({kind: EIdent(n)}, _)) if (n == name): true;
			case SExt(RSMutAssign(_, v)): exprReassignsIdent(v, name);
			case SLocal(_, _, _, init, _): init != null && exprReassignsIdent(init, name);
			case SExpr(e, _) | SExt(RSExprTail(e)) | SThrow(e, _): exprReassignsIdent(e, name);
			case SReturn(v, _): v != null && exprReassignsIdent(v, name);
			case SIf(c, tb, eb, _): exprReassignsIdent(c, name) || stmtsReassignIdent(tb, name) || (eb != null && stmtsReassignIdent(eb, name));
			case SWhile(c, b, _) | SDoWhile(b, c, _): exprReassignsIdent(c, name) || stmtsReassignIdent(b, name);
			case SBlock(b, _) | SExt(RSLoop(b)): stmtsReassignIdent(b, name);
			case SForIter(it, iter, b, _) if (it != name): exprReassignsIdent(iter, name) || stmtsReassignIdent(b, name);
			case SForRange(it, st, en, _, b, _) if (it != name): exprReassignsIdent(st, name) || exprReassignsIdent(en, name) || stmtsReassignIdent(b, name);
			case SSwitch(subj, arms, def, _):
				if (exprReassignsIdent(subj, name)) return true;
				var hit = false;
				for (a in arms) {
					if ((a.guard != null && exprReassignsIdent(a.guard, name)) || stmtsReassignIdent(a.body, name)) { hit = true; break; }
				}
				hit || (def != null && stmtsReassignIdent(def, name));
			case SExt(RSLetElse(_, init, eb)): exprReassignsIdent(init, name) || stmtsReassignIdent(eb, name);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && exprReassignsIdent(g, name)) || stmtsReassignIdent(b, name);
			case _: false;
		};
	}

	function exprReassignsIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EBlockExpr(ss, tail): stmtsReassignIdent(ss, name) || (tail != null && exprReassignsIdent(tail, name));
			case EExt(REBlockUnit(ss)) | EExt(REUnsafe(ss)): stmtsReassignIdent(ss, name);
			case EExt(REMatchArm(subj, arms)):
				if (exprReassignsIdent(subj, name)) return true;
				for (a in arms) if ((a.guard != null && exprReassignsIdent(a.guard, name)) || exprReassignsIdent(a.value, name)) return true;
				false;
			case EExt(REIfExpr(c, t, el)) | ECond(c, t, el): exprReassignsIdent(c, name) || exprReassignsIdent(t, name) || exprReassignsIdent(el, name);
			case ECall(t, args):
				var rHit = switch (t) {
					case TCTMethod(r, _): exprReassignsIdent(r, name);
					case TCTClosure(c): exprReassignsIdent(c, name);
					case _: false;
				};
				if (rHit) return true;
				for (a in args) if (exprReassignsIdent(a, name)) return true;
				false;
			case EBinary(_, l, r): exprReassignsIdent(l, name) || exprReassignsIdent(r, name);
			case EUnary(_, o) | ECast(o, _, _) | EField(o, _): exprReassignsIdent(o, name);
			case EIndex(r, idx): exprReassignsIdent(r, name) || exprReassignsIdent(idx, name);
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REBoxNew(inner)):
				exprReassignsIdent(inner, name);
			case EArrayLit(elems) | EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)):
				for (el in elems) if (exprReassignsIdent(el, name)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprReassignsIdent(f.value, name)) return true;
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (exprReassignsIdent(f.value, name)) return true;
				spread != null && exprReassignsIdent(spread, name);
			case EExt(REMoveClosure(_, _, body)) | EExt(REBorrowClosure(_, _, body)):
				stmtsReassignIdent(body, name);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(inner): exprReassignsIdent(inner, name);
					case TLBBlock(ss): stmtsReassignIdent(ss, name);
				};
			case _: false;
		};
	}

	function stmtsReassignSelfField(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, fieldName:String):Bool {
		for (s in stmts) {
			if (stmtReassignsSelfField(s, fieldName)) return true;
		}
		return false;
	}

	function stmtReassignsSelfField(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, fieldName:String):Bool {
		return switch (s) {
			case SAssign({kind: EField({kind: EIdent("self")}, f)}, _, _, _) if (f == fieldName): true;
			case SAssign(_, _, v, _): exprReassignsSelfField(v, fieldName);
			case SExt(RSMutAssign({kind: EField({kind: EIdent("self")}, f)}, _)) if (f == fieldName): true;
			case SExt(RSMutAssign(_, v)): exprReassignsSelfField(v, fieldName);
			case SLocal(_, _, _, init, _): init != null && exprReassignsSelfField(init, fieldName);
			case SExpr(e, _) | SExt(RSExprTail(e)) | SThrow(e, _): exprReassignsSelfField(e, fieldName);
			case SReturn(v, _): v != null && exprReassignsSelfField(v, fieldName);
			case SIf(c, tb, eb, _): exprReassignsSelfField(c, fieldName) || stmtsReassignSelfField(tb, fieldName) || (eb != null && stmtsReassignSelfField(eb, fieldName));
			case SWhile(c, b, _) | SDoWhile(b, c, _): exprReassignsSelfField(c, fieldName) || stmtsReassignSelfField(b, fieldName);
			case SBlock(b, _) | SExt(RSLoop(b)): stmtsReassignSelfField(b, fieldName);
			case SForIter(_, iter, b, _): exprReassignsSelfField(iter, fieldName) || stmtsReassignSelfField(b, fieldName);
			case SForRange(_, st, en, _, b, _): exprReassignsSelfField(st, fieldName) || exprReassignsSelfField(en, fieldName) || stmtsReassignSelfField(b, fieldName);
			case SSwitch(subj, arms, def, _):
				if (exprReassignsSelfField(subj, fieldName)) return true;
				var hit = false;
				for (a in arms) {
					if ((a.guard != null && exprReassignsSelfField(a.guard, fieldName)) || stmtsReassignSelfField(a.body, fieldName)) { hit = true; break; }
				}
				hit || (def != null && stmtsReassignSelfField(def, fieldName));
			case SExt(RSLetElse(_, init, eb)): exprReassignsSelfField(init, fieldName) || stmtsReassignSelfField(eb, fieldName);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && exprReassignsSelfField(g, fieldName)) || stmtsReassignSelfField(b, fieldName);
			case _: false;
		};
	}

	function exprReassignsSelfField(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, fieldName:String):Bool {
		return switch (e.kind) {
			case EBlockExpr(ss, tail): stmtsReassignSelfField(ss, fieldName) || (tail != null && exprReassignsSelfField(tail, fieldName));
			case EExt(REBlockUnit(ss)) | EExt(REUnsafe(ss)): stmtsReassignSelfField(ss, fieldName);
			case EExt(REMatchArm(subj, arms)):
				if (exprReassignsSelfField(subj, fieldName)) return true;
				for (a in arms) if ((a.guard != null && exprReassignsSelfField(a.guard, fieldName)) || exprReassignsSelfField(a.value, fieldName)) return true;
				false;
			case EExt(REIfExpr(c, t, el)) | ECond(c, t, el): exprReassignsSelfField(c, fieldName) || exprReassignsSelfField(t, fieldName) || exprReassignsSelfField(el, fieldName);
			case ECall(t, args):
				var rHit = switch (t) {
					case TCTMethod(r, _): exprReassignsSelfField(r, fieldName);
					case TCTClosure(c): exprReassignsSelfField(c, fieldName);
					case _: false;
				};
				if (rHit) return true;
				for (a in args) if (exprReassignsSelfField(a, fieldName)) return true;
				false;
			case EBinary(_, l, r): exprReassignsSelfField(l, fieldName) || exprReassignsSelfField(r, fieldName);
			case EUnary(_, o) | ECast(o, _, _) | EField(o, _): exprReassignsSelfField(o, fieldName);
			case EIndex(r, idx): exprReassignsSelfField(r, fieldName) || exprReassignsSelfField(idx, fieldName);
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REBoxNew(inner)):
				exprReassignsSelfField(inner, fieldName);
			case EArrayLit(elems) | EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)):
				for (el in elems) if (exprReassignsSelfField(el, fieldName)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprReassignsSelfField(f.value, fieldName)) return true;
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (exprReassignsSelfField(f.value, fieldName)) return true;
				spread != null && exprReassignsSelfField(spread, fieldName);
			case EExt(REMoveClosure(_, _, body)) | EExt(REBorrowClosure(_, _, body)):
				stmtsReassignSelfField(body, fieldName);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(inner): exprReassignsSelfField(inner, fieldName);
					case TLBBlock(ss): stmtsReassignSelfField(ss, fieldName);
				};
			case _: false;
		};
	}

	function stmtsHaveMutCallOnAlias(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (s in stmts) {
			if (stmtHasMutCallOnAlias(s, name)) return true;
		}
		return false;
	}

	function stmtHasMutCallOnAlias(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprHasMutCallOnAlias(init, name);
			case SAssign(t, _, v, _): exprHasMutCallOnAlias(t, name) || exprHasMutCallOnAlias(v, name);
			case SExpr(e, _): exprHasMutCallOnAlias(e, name);
			case SIf(c, tb, eb, _): exprHasMutCallOnAlias(c, name) || stmtsHaveMutCallOnAlias(tb, name) || (eb != null && stmtsHaveMutCallOnAlias(eb, name));
			case SWhile(c, b, _) | SDoWhile(b, c, _): exprHasMutCallOnAlias(c, name) || stmtsHaveMutCallOnAlias(b, name);
			case SForIter(_, iter, b, _): exprHasMutCallOnAlias(iter, name) || stmtsHaveMutCallOnAlias(b, name);
			case SForRange(_, st, en, _, b, _): exprHasMutCallOnAlias(st, name) || exprHasMutCallOnAlias(en, name) || stmtsHaveMutCallOnAlias(b, name);
			case SBlock(b, _) | SExt(RSLoop(b)): stmtsHaveMutCallOnAlias(b, name);
			case SSwitch(subj, arms, def, _):
				if (exprHasMutCallOnAlias(subj, name)) return true;
				for (a in arms) if ((a.guard != null && exprHasMutCallOnAlias(a.guard, name)) || stmtsHaveMutCallOnAlias(a.body, name)) return true;
				def != null && stmtsHaveMutCallOnAlias(def, name);
			case SReturn(v, _): v != null && exprHasMutCallOnAlias(v, name);
			case SThrow(v, _): exprHasMutCallOnAlias(v, name);
			case SExt(RSMutAssign(t, v)): exprHasMutCallOnAlias(t, name) || exprHasMutCallOnAlias(v, name);
			case SExt(RSExprTail(e)): exprHasMutCallOnAlias(e, name);
			case SExt(RSLetElse(_, init, eb)): exprHasMutCallOnAlias(init, name) || stmtsHaveMutCallOnAlias(eb, name);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && exprHasMutCallOnAlias(g, name)) || stmtsHaveMutCallOnAlias(b, name);
			case _: false;
		};
	}

	function exprHasMutCallOnAlias(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, mName), args):
				if (extractRootIdent(recv) == name && isMutatingMethodForRecv(recv, mName)) return true;
				if (exprHasMutCallOnAlias(recv, name)) return true;
				for (a in args) if (exprHasMutCallOnAlias(a, name)) return true;
				false;
			case ECall(TCTClosure(c), args):
				if (exprHasMutCallOnAlias(c, name)) return true;
				for (a in args) if (exprHasMutCallOnAlias(a, name)) return true;
				false;
			case ECall(_, args):
				for (a in args) if (exprHasMutCallOnAlias(a, name)) return true;
				false;
			case EBlockExpr(ss, tail):
				stmtsHaveMutCallOnAlias(ss, name) || (tail != null && exprHasMutCallOnAlias(tail, name));
			case EExt(REMatchArm(subj, arms)):
				if (exprHasMutCallOnAlias(subj, name)) return true;
				for (a in arms) if ((a.guard != null && exprHasMutCallOnAlias(a.guard, name)) || exprHasMutCallOnAlias(a.value, name)) return true;
				false;
			case EExt(REIfExpr(c, t, el)):
				exprHasMutCallOnAlias(c, name) || exprHasMutCallOnAlias(t, name) || exprHasMutCallOnAlias(el, name);
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REBoxNew(inner)):
				exprHasMutCallOnAlias(inner, name);
			case EExt(REBlockUnit(ss)) | EExt(REUnsafe(ss)):
				stmtsHaveMutCallOnAlias(ss, name);
			case _: false;
		};
	}

	function substAliasInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		aliases:Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, mut, init, sp):
				SLocal(n, ty, mut, init != null ? substAliasInExpr(init, aliases) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(substAliasInExpr(t, aliases), op, substAliasInExpr(v, aliases), sp);
			case SExpr(e, sp):
				SExpr(substAliasInExpr(e, aliases), sp);
			case SIf(c, tb, eb, sp):
				SIf(substAliasInExpr(c, aliases), substAliasInStmts(tb, aliases), eb != null ? substAliasInStmts(eb, aliases) : null, sp);
			case SWhile(c, b, sp):
				SWhile(substAliasInExpr(c, aliases), substAliasInStmts(b, aliases), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(substAliasInStmts(b, aliases), substAliasInExpr(c, aliases), sp);
			case SForIter(it, iter, b, sp):
				var sub = cloneAliasMap(aliases);
				sub.remove(it);
				SForIter(it, substAliasInExpr(iter, aliases), substAliasInStmts(b, sub), sp);
			case SForRange(it, st, en, inc, b, sp):
				var sub = cloneAliasMap(aliases);
				sub.remove(it);
				SForRange(it, substAliasInExpr(st, aliases), substAliasInExpr(en, aliases), inc, substAliasInStmts(b, sub), sp);
			case SBlock(b, sp):
				SBlock(substAliasInStmts(b, aliases), sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(
					substAliasInExpr(subj, aliases),
					arms.map(a -> {
						var armAliases = stripPatternShadows(a.pattern, aliases);
						{pattern: a.pattern, guard: a.guard != null ? substAliasInExpr(a.guard, armAliases) : null, body: substAliasInStmts(a.body, armAliases)};
					}),
					def != null ? substAliasInStmts(def, aliases) : null,
					sp
				);
			case SReturn(v, sp):
				SReturn(v != null ? substAliasInExpr(v, aliases) : null, sp);
			case SThrow(v, sp):
				SThrow(substAliasInExpr(v, aliases), sp);
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(substAliasInExpr(t, aliases), substAliasInExpr(v, aliases)));
			case SExt(RSLoop(b)):
				SExt(RSLoop(substAliasInStmts(b, aliases)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(substAliasInExpr(e, aliases)));
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, substAliasInExpr(init, aliases), substAliasInStmts(eb, aliases)));
			case SExt(RSMatchArmBlock(pat, g, b)):
				var armAliases = stripPatternShadows(pat, aliases);
				SExt(RSMatchArmBlock(pat, g != null ? substAliasInExpr(g, armAliases) : null, substAliasInStmts(b, armAliases)));
			case _: s;
		};
	}

	function substAliasInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		aliases:Map<String, {fieldName:String, selfFieldTy:TType<RustTyExt>, span:bir.IrAst.IrSpan}>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIdent(name) if (aliases.exists(name)):
				var info = aliases.get(name);
				CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent("self"), null, e.span), info.fieldName), e.ty != null ? e.ty : info.selfFieldTy, e.span);
			case EField(r, f):
				CoreAst.mkExpr(EField(substAliasInExpr(r, aliases), f), e.ty, e.span);
			case EIndex(r, idx):
				CoreAst.mkExpr(EIndex(substAliasInExpr(r, aliases), substAliasInExpr(idx, aliases)), e.ty, e.span);
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, mn): TCTMethod(substAliasInExpr(r, aliases), mn);
					case TCTClosure(c): TCTClosure(substAliasInExpr(c, aliases));
					case _: t;
				};
				CoreAst.mkExpr(ECall(nt, args.map(a -> substAliasInExpr(a, aliases))), e.ty, e.span);
			case EUnary(op, o):
				CoreAst.mkExpr(EUnary(op, substAliasInExpr(o, aliases)), e.ty, e.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, substAliasInExpr(l, aliases), substAliasInExpr(r, aliases)), e.ty, e.span);
			case ECond(c, t, el):
				CoreAst.mkExpr(ECond(substAliasInExpr(c, aliases), substAliasInExpr(t, aliases), substAliasInExpr(el, aliases)), e.ty, e.span);
			case ECast(inner, ty, k):
				CoreAst.mkExpr(ECast(substAliasInExpr(inner, aliases), ty, k), e.ty, e.span);
			case EArrayLit(es):
				CoreAst.mkExpr(EArrayLit(es.map(x -> substAliasInExpr(x, aliases))), e.ty, e.span);
			case ETupleLit(es):
				CoreAst.mkExpr(ETupleLit(es.map(x -> substAliasInExpr(x, aliases))), e.ty, e.span);
			case ERecordLit(tn, fs):
				CoreAst.mkExpr(ERecordLit(tn, fs.map(f -> {name: f.name, value: substAliasInExpr(f.value, aliases)})), e.ty, e.span);
			case EBlockExpr(ss, tail):
				var cur = cloneAliasMap(aliases);
				var outSs:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (st in ss) {
					switch (st) {
						case SLocal(localName, _, _, _, _) if (cur.exists(localName)):
							outSs.push(substAliasInStmt(st, cur));
							cur.remove(localName);
						case _:
							outSs.push(Lambda.count(cur) > 0 ? substAliasInStmt(st, cur) : st);
					}
				}
				CoreAst.mkExpr(EBlockExpr(outSs, tail != null ? (Lambda.count(cur) > 0 ? substAliasInExpr(tail, cur) : tail) : null), e.ty, e.span);
			case EExt(RERef(m, inner)):
				CoreAst.mkExpr(EExt(RERef(m, substAliasInExpr(inner, aliases))), e.ty, e.span);
			case EExt(REDeref(inner)):
				CoreAst.mkExpr(EExt(REDeref(substAliasInExpr(inner, aliases))), e.ty, e.span);
			case EExt(REClone(inner)):
				CoreAst.mkExpr(EExt(REClone(substAliasInExpr(inner, aliases))), e.ty, e.span);
			case EExt(REBoxNew(inner)):
				CoreAst.mkExpr(EExt(REBoxNew(substAliasInExpr(inner, aliases))), e.ty, e.span);
			case EExt(RETryOp(inner)):
				CoreAst.mkExpr(EExt(RETryOp(substAliasInExpr(inner, aliases))), e.ty, e.span);
			case EExt(REBorrowCall(inner, m)):
				CoreAst.mkExpr(EExt(REBorrowCall(substAliasInExpr(inner, aliases), m)), e.ty, e.span);
			case EExt(RERcRefCellNew(inner)):
				CoreAst.mkExpr(EExt(RERcRefCellNew(substAliasInExpr(inner, aliases))), e.ty, e.span);
			case EExt(REVecWithCapacity(inner)):
				CoreAst.mkExpr(EExt(REVecWithCapacity(substAliasInExpr(inner, aliases))), e.ty, e.span);
			case EExt(REVecMacro(es)):
				CoreAst.mkExpr(EExt(REVecMacro(es.map(x -> substAliasInExpr(x, aliases)))), e.ty, e.span);
			case EExt(RESliceLit(es)):
				CoreAst.mkExpr(EExt(RESliceLit(es.map(x -> substAliasInExpr(x, aliases)))), e.ty, e.span);
			case EExt(REFormatMacro(fmt, es)):
				CoreAst.mkExpr(EExt(REFormatMacro(fmt, es.map(x -> substAliasInExpr(x, aliases)))), e.ty, e.span);
			case EExt(REPathCall(segs, es)):
				CoreAst.mkExpr(EExt(REPathCall(segs, es.map(x -> substAliasInExpr(x, aliases)))), e.ty, e.span);
			case EExt(REStructLit(tn, fs, sp)):
				CoreAst.mkExpr(EExt(REStructLit(tn, fs.map(f -> {name: f.name, value: substAliasInExpr(f.value, aliases)}), sp != null ? substAliasInExpr(sp, aliases) : null)), e.ty, e.span);
			case EExt(REIfExpr(c, t, el)):
				CoreAst.mkExpr(EExt(REIfExpr(substAliasInExpr(c, aliases), substAliasInExpr(t, aliases), substAliasInExpr(el, aliases))), e.ty, e.span);
			case EExt(REMatchArm(subj, arms)):
				CoreAst.mkExpr(EExt(REMatchArm(
					substAliasInExpr(subj, aliases),
					arms.map(a -> {
						var armAliases = stripPatternShadows(a.pat, aliases);
						{pat: a.pat, guard: a.guard != null ? substAliasInExpr(a.guard, armAliases) : null, value: substAliasInExpr(a.value, armAliases)};
					})
				)), e.ty, e.span);
			case EExt(REStructEnumMatch(subj, arms)):
				CoreAst.mkExpr(EExt(REStructEnumMatch(
					substAliasInExpr(subj, aliases),
					arms.map(a -> {
						var armAliases = cloneAliasMap(aliases);
						for (f in a.fields) armAliases.remove(f.bind);
						{enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: substAliasInExpr(a.value, armAliases)};
					})
				)), e.ty, e.span);
			case EExt(REBlockUnit(ss)):
				CoreAst.mkExpr(EExt(REBlockUnit(substAliasInStmts(ss, aliases))), e.ty, e.span);
			case EExt(REUnsafe(ss)):
				CoreAst.mkExpr(EExt(REUnsafe(substAliasInStmts(ss, aliases))), e.ty, e.span);
			case _: e;
		};
	}

	/**
	 * Preserves reference-mutation semantics when a non-Copy element is copied
	 * out of an indexed container (`let x = arr[i]; ...`) and mutated through
	 * field writes, index writes, or mutating method calls (e.g. `x.field = v`,
	 * `x.items.push(v)`). Inserts owned writebacks `arr[i] = x.clone();` before
	 * returns/breaks/continues (after mutation) and at block fallthrough so
	 * Rust never silently drops edits while avoiding holding `&mut arr[i]`
	 * across unrelated `&mut self` calls.
	 */
	function rewriteIndexedMutWritebacks(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var rec:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			rec.push(switch (s) {
				case SIf(c, tb, eb, sp):
					SIf(c, rewriteIndexedMutWritebacks(tb), eb != null ? rewriteIndexedMutWritebacks(eb) : null, sp);
				case SWhile(c, b, sp):
					SWhile(c, rewriteIndexedMutWritebacks(b), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(rewriteIndexedMutWritebacks(b), c, sp);
				case SForIter(it, iter, b, sp):
					SForIter(it, iter, rewriteIndexedMutWritebacks(b), sp);
				case SForRange(it, st, en, inc, b, sp):
					SForRange(it, st, en, inc, rewriteIndexedMutWritebacks(b), sp);
				case SBlock(b, sp):
					SBlock(rewriteIndexedMutWritebacks(b), sp);
				case SSwitch(subj, arms, def, sp):
					SSwitch(
						subj,
						arms.map(a -> {pattern: a.pattern, guard: a.guard, body: rewriteIndexedMutWritebacks(a.body)}),
						def != null ? rewriteIndexedMutWritebacks(def) : null,
						sp
					);
				case SExt(RSLoop(b)):
					SExt(RSLoop(rewriteIndexedMutWritebacks(b)));
				case SExt(RSLetElse(pat, init, eb)):
					SExt(RSLetElse(pat, init, rewriteIndexedMutWritebacks(eb)));
				case SExt(RSMatchArmBlock(pat, g, b)):
					SExt(RSMatchArmBlock(pat, g, rewriteIndexedMutWritebacks(b)));
				case _: s;
			});
		}
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < rec.length) {
			var s = rec[i];
			out.push(s);
			switch (s) {
				case SLocal(localName, ty, _, init, sp) if (localName != "self" && init != null):
					var elemTy = ty != null ? ty : init.ty;
					var idxInfo = unwrapIndexedPlace(init);
					if (idxInfo != null && isNonCopyCompositeTy(elemTy)) {
						var recvRoot = extractRootIdent(idxInfo.recv);
						var rest = rec.slice(i + 1);
						if (recvRoot != null
							&& recvRoot != localName
							&& isSimplePureIndexExpr(idxInfo.index)
							&& !stmtsReassignIdent(rest, localName)
							&& !stmtsReassignIdent(rest, recvRoot)
							&& !stmtsReassignAnyIdent(rest, collectExprIdents(idxInfo.index))
							&& !stmtsHaveMutCallOnAlias(rest, recvRoot)
							&& !stmtsHaveMutCallOnPlace(rest, idxInfo.recv)
							&& !(recvRoot == "self" && stmtsCallOtherSelfMethod(rest))
							&& !stmtsShadowIdent(rest, recvRoot)
							&& !stmtsShadowAnyIdent(rest, collectExprIdents(idxInfo.index))
							&& stmtsMutateThroughLocal(rest, localName)) {
							var wbStmt = SAssign(
								CoreAst.mkExpr(EIndex(idxInfo.recv, idxInfo.index), elemTy, sp),
								null,
								CoreAst.mkExpr(EExt(REClone(CoreAst.mkExpr(EIdent(localName), elemTy, sp))), elemTy, sp),
								sp
							);
							var rwRest = insertWritebacksInStmts(rest, localName, wbStmt, false);
							if (rwRest.mayHaveMutated && !rwRest.shadowed && !stmtsAlwaysExit(rwRest.stmts)) {
								pushWritebackOnce(rwRest.stmts, localName, wbStmt);
							}
							rec = rec.slice(0, i + 1).concat(rwRest.stmts);
						}
					}
				case _:
			}
			i = i + 1;
		}
		return out;
	}

	function unwrapIndexedPlace(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Null<{recv:TExpr<RustStmtExt, RustExprExt, RustTyExt>, index:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> {
		var cur = switch (e.kind) {
			case EExt(REClone(inner)): inner;
			case _: e;
		};
		return switch (cur.kind) {
			case EIndex(recv, idx) if (isDirectPlaceForWriteback(recv)): {recv: recv, index: idx};
			case _: null;
		};
	}

	function isDirectPlaceForWriteback(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case EField(r, _): isDirectPlaceForWriteback(r);
			case EIndex(r, _): isDirectPlaceForWriteback(r);
			case EExt(REDeref(inner)): isDirectPlaceForWriteback(inner);
			case _: false;
		};
	}

	function isSimplePureIndexExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_) | ELit(_): true;
			case EField(r, _): isSimplePureIndexExpr(r);
			case ECast(inner, _, _): isSimplePureIndexExpr(inner);
			case _: false;
		};
	}

	function isNonCopyCompositeTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNamed(_, _, _) | TTyArray(_, _) | TTyNullable(_): true;
			case _: false;
		};
	}

	function collectExprIdents(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Array<String> {
		var out:Array<String> = [];
		function walk(x:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			switch (x.kind) {
				case EIdent(n): out.push(n);
				case EField(r, _): walk(r);
				case ECast(inner, _, _): walk(inner);
				case _:
			}
		}
		walk(e);
		return out;
	}

	function stmtsReassignAnyIdent(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		names:Array<String>
	):Bool {
		for (n in names) {
			if (stmtsReassignIdent(stmts, n)) return true;
		}
		return false;
	}

	function stmtsMutateThroughLocal(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			if (stmtMutatesThroughLocal(s, name)) return true;
		}
		return false;
	}

	function stmtMutatesThroughLocal(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (s) {
			case SAssign(t, _, v, _):
				var isFieldOrIdxWrite = switch (t.kind) {
					case EField(_, _) | EIndex(_, _): extractRootIdent(t) == name;
					case _: false;
				};
				isFieldOrIdxWrite || exprMutatesThroughLocal(t, name) || exprMutatesThroughLocal(v, name);
			case SExt(RSMutAssign(t, v)):
				var isFieldOrIdxWrite = switch (t.kind) {
					case EField(_, _) | EIndex(_, _): extractRootIdent(t) == name;
					case _: false;
				};
				isFieldOrIdxWrite || exprMutatesThroughLocal(t, name) || exprMutatesThroughLocal(v, name);
			case SLocal(_, _, _, init, _): init != null && exprMutatesThroughLocal(init, name);
			case SExpr(e, _) | SExt(RSExprTail(e)) | SThrow(e, _): exprMutatesThroughLocal(e, name);
			case SReturn(v, _): v != null && exprMutatesThroughLocal(v, name);
			case SIf(c, tb, eb, _):
				exprMutatesThroughLocal(c, name) || stmtsMutateThroughLocal(tb, name) || (eb != null && stmtsMutateThroughLocal(eb, name));
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				exprMutatesThroughLocal(c, name) || stmtsMutateThroughLocal(b, name);
			case SForIter(_, iter, b, _): exprMutatesThroughLocal(iter, name) || stmtsMutateThroughLocal(b, name);
			case SForRange(_, st, en, _, b, _): exprMutatesThroughLocal(st, name) || exprMutatesThroughLocal(en, name) || stmtsMutateThroughLocal(b, name);
			case SBlock(b, _) | SExt(RSLoop(b)): stmtsMutateThroughLocal(b, name);
			case SSwitch(subj, arms, def, _):
				if (exprMutatesThroughLocal(subj, name)) return true;
				for (a in arms) if ((a.guard != null && exprMutatesThroughLocal(a.guard, name)) || stmtsMutateThroughLocal(a.body, name)) return true;
				def != null && stmtsMutateThroughLocal(def, name);
			case SExt(RSLetElse(_, init, eb)): exprMutatesThroughLocal(init, name) || stmtsMutateThroughLocal(eb, name);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && exprMutatesThroughLocal(g, name)) || stmtsMutateThroughLocal(b, name);
			case _: false;
		};
	}

	function exprMutatesThroughLocal(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, mName), args):
				if (extractRootIdent(recv) == name && isMutatingMethodForRecv(recv, mName)) return true;
				if (exprMutatesThroughLocal(recv, name)) return true;
				for (a in args) if (exprMutatesThroughLocal(a, name)) return true;
				false;
			case ECall(TCTClosure(c), args):
				if (exprMutatesThroughLocal(c, name)) return true;
				for (a in args) if (exprMutatesThroughLocal(a, name)) return true;
				false;
			case ECall(_, args):
				for (a in args) if (exprMutatesThroughLocal(a, name)) return true;
				false;
			case EBlockExpr(ss, tail): stmtsMutateThroughLocal(ss, name) || (tail != null && exprMutatesThroughLocal(tail, name));
			case EExt(REBlockUnit(ss)) | EExt(REUnsafe(ss)): stmtsMutateThroughLocal(ss, name);
			case EExt(REMatchArm(subj, arms)):
				if (exprMutatesThroughLocal(subj, name)) return true;
				for (a in arms) if ((a.guard != null && exprMutatesThroughLocal(a.guard, name)) || exprMutatesThroughLocal(a.value, name)) return true;
				false;
			case EExt(REIfExpr(c, t, el)) | ECond(c, t, el):
				exprMutatesThroughLocal(c, name) || exprMutatesThroughLocal(t, name) || exprMutatesThroughLocal(el, name);
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REBoxNew(inner)):
				exprMutatesThroughLocal(inner, name);
			case _: false;
		};
	}

	function pushWritebackOnce(
		out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		localName:String,
		wbStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Void {
		var k = out.length - 1;
		while (k >= 0 && isAnyWritebackStmt(out[k])) {
			if (isWritebackForLocal(out[k], localName, wbStmt)) {
				return;
			}
			k = k - 1;
		}
		out.push(wbStmt);
	}

	function isAnyWritebackStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (s) {
			case SAssign({kind: EIndex(_, _)}, null, v, _):
				switch (v.kind) {
					case EIdent(_) | EExt(REClone({kind: EIdent(_)})): true;
					case _: false;
				};
			case _: false;
		};
	}

	function exprKeyForWriteback(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EField(r, f):
				var rk = exprKeyForWriteback(r);
				rk != null ? rk + "." + f : null;
			case EIndex(r, idx):
				var rk = exprKeyForWriteback(r);
				var ik = exprKeyForWriteback(idx);
				rk != null && ik != null ? rk + "[" + ik + "]" : null;
			case ECast(inner, _, _): exprKeyForWriteback(inner);
			case EExt(REDeref(inner)):
				var ik = exprKeyForWriteback(inner);
				ik != null ? "*" + ik : null;
			case EExt(REClone(inner)): exprKeyForWriteback(inner);
			case ELit(TLInt(v, _)): "i:" + v;
			case ELit(TLString(v)): "s:" + v;
			case ELit(TLBool(v)): "b:" + Std.string(v);
			case _: null;
		};
	}

	function patternBindsIdent(
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (pat) {
			case PWildcard | PLit(_): false;
			case PBind(n, _): n == name;
			case PEnum(_, _, args):
				for (a in args) if (patternBindsIdent(a, name)) return true;
				false;
			case PRecord(fields):
				for (f in fields) if (patternBindsIdent(f.pattern, name)) return true;
				false;
			case POr(patterns):
				for (p in patterns) if (patternBindsIdent(p, name)) return true;
				false;
		};
	}

	function stmtsShadowIdent(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, _, _) if (n == name): return true;
				case SExt(RSLetElse(pattern, _, _)):
					if (patternBindsIdent(pattern, name)) return true;
				case _:
			}
		}
		return false;
	}

	function stmtsShadowAnyIdent(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		names:Array<String>
	):Bool {
		for (n in names) {
			if (stmtsShadowIdent(stmts, n)) return true;
		}
		return false;
	}

	function stmtsHaveMutCallOnPlace(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		place:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Bool {
		var key = exprKeyForWriteback(place);
		if (key == null) return false;
		for (s in stmts) {
			if (stmtHasMutCallOnPlace(s, key)) return true;
		}
		return false;
	}

	function stmtHasMutCallOnPlace(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		key:String
	):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprHasMutCallOnPlace(init, key);
			case SAssign(t, _, v, _): exprHasMutCallOnPlace(t, key) || exprHasMutCallOnPlace(v, key);
			case SExpr(e, _) | SExt(RSExprTail(e)) | SThrow(e, _): exprHasMutCallOnPlace(e, key);
			case SReturn(v, _): v != null && exprHasMutCallOnPlace(v, key);
			case SIf(c, tb, eb, _): exprHasMutCallOnPlace(c, key) || stmtsHaveMutCallOnPlaceKey(tb, key) || (eb != null && stmtsHaveMutCallOnPlaceKey(eb, key));
			case SWhile(c, b, _) | SDoWhile(b, c, _): exprHasMutCallOnPlace(c, key) || stmtsHaveMutCallOnPlaceKey(b, key);
			case SBlock(b, _) | SExt(RSLoop(b)): stmtsHaveMutCallOnPlaceKey(b, key);
			case SForIter(_, iter, b, _): exprHasMutCallOnPlace(iter, key) || stmtsHaveMutCallOnPlaceKey(b, key);
			case SForRange(_, st, en, _, b, _): exprHasMutCallOnPlace(st, key) || exprHasMutCallOnPlace(en, key) || stmtsHaveMutCallOnPlaceKey(b, key);
			case SSwitch(subj, arms, def, _):
				if (exprHasMutCallOnPlace(subj, key)) return true;
				for (a in arms) if ((a.guard != null && exprHasMutCallOnPlace(a.guard, key)) || stmtsHaveMutCallOnPlaceKey(a.body, key)) return true;
				def != null && stmtsHaveMutCallOnPlaceKey(def, key);
			case SExt(RSMutAssign(t, v)): exprHasMutCallOnPlace(t, key) || exprHasMutCallOnPlace(v, key);
			case SExt(RSLetElse(_, init, eb)): exprHasMutCallOnPlace(init, key) || stmtsHaveMutCallOnPlaceKey(eb, key);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && exprHasMutCallOnPlace(g, key)) || stmtsHaveMutCallOnPlaceKey(b, key);
			case _: false;
		};
	}

	function stmtsHaveMutCallOnPlaceKey(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		key:String
	):Bool {
		for (s in stmts) if (stmtHasMutCallOnPlace(s, key)) return true;
		return false;
	}

	function exprHasMutCallOnPlace(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		key:String
	):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, mName), args):
				var recvKey = exprKeyForWriteback(recv);
				var keyMatches = recvKey != null && recvKey == key;
				var isMut = isMutatingMethodForRecv(recv, mName) || (keyMatches && isAnyMutSelfMethodName(mName));
				if (keyMatches && isMut) return true;
				if (exprHasMutCallOnPlace(recv, key)) return true;
				for (a in args) if (exprHasMutCallOnPlace(a, key)) return true;
				false;
			case ECall(t, args):
				var hit = switch (t) { case TCTClosure(c): exprHasMutCallOnPlace(c, key); case _: false; };
				if (hit) return true;
				for (a in args) if (exprHasMutCallOnPlace(a, key)) return true;
				false;
			case EBlockExpr(ss, tail): stmtsHaveMutCallOnPlaceKey(ss, key) || (tail != null && exprHasMutCallOnPlace(tail, key));
			case EExt(REBlockUnit(ss)) | EExt(REUnsafe(ss)): stmtsHaveMutCallOnPlaceKey(ss, key);
			case EExt(REMatchArm(subj, arms)):
				if (exprHasMutCallOnPlace(subj, key)) return true;
				for (a in arms) if ((a.guard != null && exprHasMutCallOnPlace(a.guard, key)) || exprHasMutCallOnPlace(a.value, key)) return true;
				false;
			case EExt(REIfExpr(c, t, el)) | ECond(c, t, el): exprHasMutCallOnPlace(c, key) || exprHasMutCallOnPlace(t, key) || exprHasMutCallOnPlace(el, key);
			case EBinary(_, l, r): exprHasMutCallOnPlace(l, key) || exprHasMutCallOnPlace(r, key);
			case EUnary(_, o) | ECast(o, _, _) | EField(o, _): exprHasMutCallOnPlace(o, key);
			case EIndex(r, idx): exprHasMutCallOnPlace(r, key) || exprHasMutCallOnPlace(idx, key);
			case EExt(RERef(_, inner)) | EExt(REDeref(inner)) | EExt(REClone(inner)) | EExt(RETryOp(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REBoxNew(inner)):
				exprHasMutCallOnPlace(inner, key);
			case EArrayLit(elems) | EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)):
				for (el in elems) if (exprHasMutCallOnPlace(el, key)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (exprHasMutCallOnPlace(f.value, key)) return true;
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (exprHasMutCallOnPlace(f.value, key)) return true;
				spread != null && exprHasMutCallOnPlace(spread, key);
			case EExt(REMoveClosure(_, _, body)) | EExt(REBorrowClosure(_, _, body)):
				stmtsHaveMutCallOnPlaceKey(body, key);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(inner): exprHasMutCallOnPlace(inner, key);
					case TLBBlock(ss): stmtsHaveMutCallOnPlaceKey(ss, key);
				};
			case _: false;
		};
	}

	function isWritebackForLocal(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		localName:String,
		expectedWb:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	):Bool {
		var expectedLhsKey:Null<String> = switch (expectedWb) {
			case SAssign(et, null, _, _): exprKeyForWriteback(et);
			case _: null;
		};
		return switch (s) {
			case SAssign(t = {kind: EIndex(_, _)}, null, v, _):
				var lhsMatches = expectedLhsKey != null && exprKeyForWriteback(t) == expectedLhsKey;
				var rhsMatches = switch (v.kind) {
					case EIdent(n): n == localName;
					case EExt(REClone({kind: EIdent(n)})): n == localName;
					case _: false;
				};
				lhsMatches && rhsMatches;
			case _: false;
		};
	}

	function insertWritebacksInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		localName:String,
		wbStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		mutIn:Bool
	):{stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, mayHaveMutated:Bool, shadowed:Bool} {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var mut = mutIn;
		var shadowed = false;
		for (si in 0...stmts.length) {
			var s = stmts[si];
			if (shadowed) {
				out.push(s);
				continue;
			}
			switch (s) {
				case SLocal(n, _, _, init, _) if (n == localName):
					if (init != null && exprMutatesThroughLocal(init, localName)) {
						mut = true;
					}
					if (mut) pushWritebackOnce(out, localName, wbStmt);
					out.push(s);
					shadowed = true;
				case SReturn(_, _):
					if (mut) pushWritebackOnce(out, localName, wbStmt);
					out.push(s);
				case SBreak(_) | SContinue(_):
					if (mut) pushWritebackOnce(out, localName, wbStmt);
					out.push(s);
				case SIf(c, tb, eb, sp):
					var rt = insertWritebacksInStmts(tb, localName, wbStmt, mut);
					var re = eb != null ? insertWritebacksInStmts(eb, localName, wbStmt, mut) : null;
					out.push(SIf(c, rt.stmts, re != null ? re.stmts : null, sp));
					mut = mut || rt.mayHaveMutated || (re != null && re.mayHaveMutated);
				case SWhile(c, b, sp):
					var rb = insertWritebacksInStmts(b, localName, wbStmt, mut || stmtsMutateThroughLocal(b, localName));
					out.push(SWhile(c, rb.stmts, sp));
					mut = mut || rb.mayHaveMutated;
				case SDoWhile(b, c, sp):
					var rb = insertWritebacksInStmts(b, localName, wbStmt, mut || stmtsMutateThroughLocal(b, localName));
					out.push(SDoWhile(rb.stmts, c, sp));
					mut = mut || rb.mayHaveMutated;
				case SForIter(it, iter, b, sp):
					var rb = insertWritebacksInStmts(b, localName, wbStmt, mut || stmtsMutateThroughLocal(b, localName));
					out.push(SForIter(it, iter, rb.stmts, sp));
					mut = mut || rb.mayHaveMutated;
				case SForRange(it, st, en, inc, b, sp):
					var rb = insertWritebacksInStmts(b, localName, wbStmt, mut || stmtsMutateThroughLocal(b, localName));
					out.push(SForRange(it, st, en, inc, rb.stmts, sp));
					mut = mut || rb.mayHaveMutated;
				case SBlock(b, sp):
					var rb = insertWritebacksInStmts(b, localName, wbStmt, mut);
					out.push(SBlock(rb.stmts, sp));
					mut = mut || rb.mayHaveMutated;
				case SSwitch(subj, arms, def, sp):
					var anyArmMut = false;
					var newArms = arms.map(a -> {
						var ra = insertWritebacksInStmts(a.body, localName, wbStmt, mut);
						if (ra.mayHaveMutated) anyArmMut = true;
						{pattern: a.pattern, guard: a.guard, body: ra.stmts};
					});
					var newDef = def != null ? insertWritebacksInStmts(def, localName, wbStmt, mut) : null;
					if (newDef != null && newDef.mayHaveMutated) anyArmMut = true;
					out.push(SSwitch(subj, newArms, newDef != null ? newDef.stmts : null, sp));
					mut = mut || anyArmMut;
				case SExt(RSLoop(b)):
					var rb = insertWritebacksInStmts(b, localName, wbStmt, mut || stmtsMutateThroughLocal(b, localName));
					out.push(SExt(RSLoop(rb.stmts)));
					mut = mut || rb.mayHaveMutated;
				case SExt(RSLetElse(pat, init, eb)):
					var re = insertWritebacksInStmts(eb, localName, wbStmt, mut);
					out.push(SExt(RSLetElse(pat, init, re.stmts)));
					mut = mut || re.mayHaveMutated;
				case SExt(RSMatchArmBlock(pat, g, b)):
					var rb = insertWritebacksInStmts(b, localName, wbStmt, mut);
					out.push(SExt(RSMatchArmBlock(pat, g, rb.stmts)));
					mut = mut || rb.mayHaveMutated;
				case _:
					out.push(s);
					if (stmtMutatesThroughLocal(s, localName)) {
						mut = true;
					}
			}
		}
		return {stmts: out, mayHaveMutated: mut, shadowed: shadowed};
	}

	function stmtsAlwaysExit(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
		if (stmts.length == 0) return false;
		return switch (stmts[stmts.length - 1]) {
			case SReturn(_, _) | SBreak(_) | SContinue(_) | SThrow(_, _): true;
			case SIf(_, tb, eb, _): eb != null && stmtsAlwaysExit(tb) && stmtsAlwaysExit(eb);
			case SBlock(b, _): stmtsAlwaysExit(b);
			case _: false;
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

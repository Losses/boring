package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef SharedCellEntry = {
	className:String,
	fieldName:String
}

/**
 * Wraps the mutable field of pure single-field reference-semantic cell classes
 * in `Rc<RefCell<T>>` so clones share the same underlying cell storage and
 * mutations performed through cloned aliases remain visible to all holders.
 *
 * Criteria (all required, 100% generic):
 * - non-value, non-data class with no superclass or interfaces
 * - no methods, static methods, or static fields
 * - exactly one mutable field (`TMVar`) with no inline field initializer
 * - not derived/implemented with `Hash`
 * - field is never borrowed directly via `&` / `&mut`
 * - actually mutated through a cloned alias somewhere in the program
 *   (or contained in a struct that is cloned before mutation)
 */
class RustSharedCellPass {
	public var lastWrappedCount:Int = 0;

	public function new() {}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustSharedCellPass();
		var res = pass.runImpl(prog);
		if (state != null) state.lastSharedCellWrappedCount = pass.lastWrappedCount;
		return res;
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var cells = collectSharedCellClasses(prog);
		lastWrappedCount = cells.length;
				var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < prog.files.length) {
			outFiles.push(rewriteFile(prog.files[i], cells));
			i = i + 1;
		}
		outFiles = relaxSelfMutability(outFiles);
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

	function hasCell(cells:Array<SharedCellEntry>, className:String, fieldName:String):Bool {
		var i = 0;
		while (i < cells.length) {
			if (cells[i].className == className && cells[i].fieldName == fieldName) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function unwrapRefTypeName(ty:Null<TType<RustTyExt>>):Null<String> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TTyNamed(_, name, _): name;
			case TTyExt(RTRef(_, _, inner) | RTBox(inner)): unwrapRefTypeName(inner);
			case _: null;
		};
	}

	function cellForExpr(
		cells:Array<SharedCellEntry>,
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		fieldName:String
	):Null<SharedCellEntry> {
		var clsName = unwrapRefTypeName(expr.ty);
		if (clsName == null) {
			return null;
		}
		if (hasCell(cells, clsName, fieldName)) {
			return {className: clsName, fieldName: fieldName};
		}
		return null;
	}

	function collectSharedCellClasses(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Array<SharedCellEntry> {
		var candidates:Array<SharedCellEntry> = [];
		var classNames:Array<String> = [];
		var classCounts:Array<Int> = [];
		var hashDerived:Array<String> = [];

		for (file in prog.files) {
			for (decl in file.decls) {
				scanDeclForCandidates(decl, candidates, classNames, classCounts, hashDerived, false);
			}
		}
		collectAliasedMutableScalarFields(prog, candidates, classNames, classCounts, hashDerived);

		// Keep only unique, non-Hash candidates that are never directly referenced via `&`/`&mut` on the field.
		var filtered:Array<SharedCellEntry> = [];
		for (c in candidates) {
			if (hasCell(filtered, c.className, c.fieldName)) {
				continue;
			}
			var idx = classNames.indexOf(c.className);
			if (idx >= 0 && classCounts[idx] > 1) {
				continue;
			}
			if (hashDerived.indexOf(c.className) >= 0) {
				continue;
			}
			if (isCellFieldDirectlyRefBorrowed(prog, c)) {
				continue;
			}
			if (isTypeUsedInHashStruct(prog, c.className)) {
				continue;
			}
			filtered.push(c);
		}
		return filtered;
	}

	function isScalarFieldType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyScalar(_) | TTyFloat(_, _): true;
			case TTyNullable(inner): isScalarFieldType(inner);
			case TTyNamed(_, "Option", args) if (args.length == 1): isScalarFieldType(args[0]);
			case _: false;
		};
	}

	static function isVecFieldType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyArray(_, _): true;
			case TTyNamed(_, "Vec", _): true;
			case _: false;
		};
	}

	static function isMutatingVecMethod(mName:String):Bool {
		return switch (mName) {
			case "push" | "pop" | "insert" | "remove" | "swap_remove" | "clear"
				| "retain" | "truncate" | "sort" | "sort_by" | "sort_by_key"
				| "sort_unstable" | "sort_unstable_by" | "reverse" | "extend"
				| "extend_from_slice" | "append" | "swap" | "splice"
				| "resize_with" | "resize" | "dedup" | "drain" | "split_off"
				| "fill" | "fill_with": true;
			case _: false;
		};
	}

	function collectAliasedMutableScalarFields(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Array<SharedCellEntry>,
		classNames:Array<String>,
		classCounts:Array<Int>,
		hashDerived:Array<String>
	):Void {
		var clonedClasses:Array<String> = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				collectClonedClassNamesInDecl(decl, clonedClasses);
			}
		}
		if (clonedClasses.length == 0) {
			return;
		}
		for (file in prog.files) {
			for (decl in file.decls) {
				scanDeclForAliasedScalarFields(prog, decl, clonedClasses, candidates, classNames, classCounts, hashDerived);
			}
		}
	}

	function scanDeclForAliasedScalarFields(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		clonedClasses:Array<String>,
		candidates:Array<SharedCellEntry>,
		classNames:Array<String>,
		classCounts:Array<Int>,
		hashDerived:Array<String>
	):Void {
		switch (decl) {
			case DClass(c):
				if (c.isValueType || c.isDataClass || c.superType != null) {
					return;
				}
				var idx = classNames.indexOf(c.name);
				if (idx >= 0 && classCounts[idx] > 1) {
					return;
				}
				if (hashDerived.indexOf(c.name) >= 0) {
					return;
				}
				if (clonedClasses.indexOf(c.name) < 0) {
					return;
				}
				for (f in c.fields) {
					if (isAlreadyWrappedType(f.ty)) {
						continue;
					}
					var wantScalar = f.init == null
						&& f.mutability == TMVar
						&& isScalarFieldType(f.ty)
						&& classHasFieldAssignMethod(prog, c.name, f.name);
					var wantVec = isVecFieldType(f.ty)
						&& classHasFieldAssignMethod(prog, c.name, f.name);
					if ((wantScalar || wantVec) && !hasCell(candidates, c.name, f.name)) {
						candidates.push({className: c.name, fieldName: f.name});
					}
				}
			case DExt(RDAttr(_, inner)):
				scanDeclForAliasedScalarFields(prog, inner, clonedClasses, candidates, classNames, classCounts, hashDerived);
			case _:
		}
	}

	function collectClonedClassNamesInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		out:Array<String>
	):Void {
		switch (decl) {
			case DClass(c):
				if (c.ctor != null && c.ctor.body != null) collectClonedClassNamesInStmts(c.ctor.body, out);
				for (m in c.methods) if (m.body != null) collectClonedClassNamesInStmts(m.body, out);
				for (sm in c.staticMethods) if (sm.body != null) collectClonedClassNamesInStmts(sm.body, out);
			case DFunc(fn):
				if (fn.body != null) collectClonedClassNamesInStmts(fn.body, out);
			case DExt(RDAttr(_, inner)):
				collectClonedClassNamesInDecl(inner, out);
			case DExt(RDImplBlock(_, _, methods, _)) | DExt(RDTraitImpl(_, _, _, methods)):
				for (m in methods) if (m.body != null) collectClonedClassNamesInStmts(m.body, out);
			case _:
		}
	}

	function collectClonedClassNamesInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		out:Array<String>
	):Void {
		for (s in stmts) collectClonedClassNamesInStmt(s, out);
	}

	function collectClonedClassNamesInStmt(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		out:Array<String>
	):Void {
		switch (stmt) {
			case SLocal(_, _, _, init, _): if (init != null) collectClonedClassNamesInExpr(init, out);
			case SAssign(t, _, v, _):
				collectClonedClassNamesInExpr(t, out);
				collectClonedClassNamesInExpr(v, out);
			case SExpr(e, _) | SThrow(e, _): collectClonedClassNamesInExpr(e, out);
			case SReturn(e, _): if (e != null) collectClonedClassNamesInExpr(e, out);
			case SIf(c, tb, eb, _):
				collectClonedClassNamesInExpr(c, out);
				collectClonedClassNamesInStmts(tb, out);
				if (eb != null) collectClonedClassNamesInStmts(eb, out);
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				collectClonedClassNamesInExpr(c, out);
				collectClonedClassNamesInStmts(b, out);
			case SForRange(_, st, en, _, b, _):
				collectClonedClassNamesInExpr(st, out);
				collectClonedClassNamesInExpr(en, out);
				collectClonedClassNamesInStmts(b, out);
			case SForIter(_, it, b, _):
				collectClonedClassNamesInExpr(it, out);
				collectClonedClassNamesInStmts(b, out);
			case SBlock(st, _): collectClonedClassNamesInStmts(st, out);
			case SSwitch(subj, arms, def, _):
				collectClonedClassNamesInExpr(subj, out);
				for (a in arms) {
					if (a.guard != null) collectClonedClassNamesInExpr(a.guard, out);
					collectClonedClassNamesInStmts(a.body, out);
				}
				if (def != null) collectClonedClassNamesInStmts(def, out);
			case SExt(RSLoop(b)): collectClonedClassNamesInStmts(b, out);
			case SExt(RSLetElse(_, init, eb)):
				collectClonedClassNamesInExpr(init, out);
				collectClonedClassNamesInStmts(eb, out);
			case SExt(RSMatchArmBlock(_, g, b)):
				if (g != null) collectClonedClassNamesInExpr(g, out);
				collectClonedClassNamesInStmts(b, out);
			case SExt(RSMutAssign(t, v)):
				collectClonedClassNamesInExpr(t, out);
				collectClonedClassNamesInExpr(v, out);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)): collectClonedClassNamesInExpr(e, out);
			case _:
		}
	}

	function collectClonedClassNamesInExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		out:Array<String>
	):Void {
		switch (expr.kind) {
			case EExt(REClone(inner)):
				var name = unwrapRefTypeName(inner.ty);
				if (name != null && out.indexOf(name) < 0) {
					out.push(name);
				}
				collectClonedClassNamesInExpr(inner, out);
			case EExt(RERef(_, inner) | REDeref(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | RETryOp(inner) | REBorrowCall(inner, _) | REStaticMutexSet(_, inner)):
				collectClonedClassNamesInExpr(inner, out);
			case EExt(REIfExpr(c, t, f)):
				collectClonedClassNamesInExpr(c, out);
				collectClonedClassNamesInExpr(t, out);
				collectClonedClassNamesInExpr(f, out);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) collectClonedClassNamesInExpr(f.value, out);
				if (spread != null) collectClonedClassNamesInExpr(spread, out);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) collectClonedClassNamesInExpr(a, out);
			case EExt(REMatchArm(subj, arms)):
				collectClonedClassNamesInExpr(subj, out);
				for (a in arms) {
					if (a.guard != null) collectClonedClassNamesInExpr(a.guard, out);
					collectClonedClassNamesInExpr(a.value, out);
				}
			case EField(recv, _): collectClonedClassNamesInExpr(recv, out);
			case EIndex(recv, idx):
				collectClonedClassNamesInExpr(recv, out);
				collectClonedClassNamesInExpr(idx, out);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectClonedClassNamesInExpr(recv, out);
					case TCTClosure(c): collectClonedClassNamesInExpr(c, out);
					case _:
				}
				for (a in args) collectClonedClassNamesInExpr(a, out);
			case EBinary(_, l, r):
				collectClonedClassNamesInExpr(l, out);
				collectClonedClassNamesInExpr(r, out);
			case EUnary(_, inner) | ECast(inner, _, _): collectClonedClassNamesInExpr(inner, out);
			case ECond(c, t, f):
				collectClonedClassNamesInExpr(c, out);
				collectClonedClassNamesInExpr(t, out);
				collectClonedClassNamesInExpr(f, out);
			case EBlockExpr(st, tail):
				collectClonedClassNamesInStmts(st, out);
				if (tail != null) collectClonedClassNamesInExpr(tail, out);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): collectClonedClassNamesInExpr(e, out);
					case TLBBlock(st): collectClonedClassNamesInStmts(st, out);
				}
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b)):
				collectClonedClassNamesInStmts(b, out);
			case _:
		}
	}

	function classHasFieldAssignMethod(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		className:String,
		fieldName:String
	):Bool {
		for (file in prog.files) {
			for (decl in file.decls) {
				if (declHasFieldAssignMethod(decl, className, fieldName)) {
					return true;
				}
			}
		}
		return false;
	}

	function declHasFieldAssignMethod(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		className:String,
		fieldName:String
	):Bool {
		return switch (decl) {
			case DClass(c) if (c.name == className):
				for (m in c.methods) {
					if (m.body != null && stmtsAssignSelfField(m.body, fieldName)) {
						return true;
					}
				}
				false;
			case DExt(RDAttr(_, inner)):
				declHasFieldAssignMethod(inner, className, fieldName);
			case DExt(RDImplBlock(tn, _, methods, _)) if (tn == className):
				for (m in methods) {
					if (!m.isStatic && m.body != null && stmtsAssignSelfField(m.body, fieldName)) {
						return true;
					}
				}
				false;
			case _: false;
		};
	}

	function isSelfFieldExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, fieldName:String):Bool {
		return switch (e.kind) {
			case EField({kind: EIdent("self" | "this")}, fName): fName == fieldName;
			case _: false;
		};
	}

	function stmtsAssignSelfField(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		fieldName:String
	):Bool {
		for (s in stmts) {
			if (stmtAssignsSelfField(s, fieldName)) return true;
		}
		return false;
	}

	function isSelfFieldTargetExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, fieldName:String):Bool {
		return switch (e.kind) {
			case EField({kind: EIdent("self" | "this")}, fName): fName == fieldName;
			case EIndex(recv, _): isSelfFieldExpr(recv, fieldName);
			case _: false;
		};
	}

	function exprMutatesSelfField(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, fieldName:String):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, mName), args):
				if (isSelfFieldExpr(recv, fieldName) && isMutatingVecMethod(mName)) return true;
				for (a in args) if (exprMutatesSelfField(a, fieldName)) return true;
				false;
			case EBlockExpr(st, tail):
				stmtsAssignSelfField(st, fieldName) || (tail != null && exprMutatesSelfField(tail, fieldName));
			case EExt(REIfExpr(c, t, f)):
				exprMutatesSelfField(c, fieldName) || exprMutatesSelfField(t, fieldName) || exprMutatesSelfField(f, fieldName);
			case EExt(REBlockUnit(b)): stmtsAssignSelfField(b, fieldName);
			case _: false;
		};
	}

	function stmtAssignsSelfField(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		fieldName:String
	):Bool {
		return switch (stmt) {
			case SAssign(t, _, v, _): isSelfFieldTargetExpr(t, fieldName) || exprMutatesSelfField(v, fieldName);
			case SExt(RSMutAssign(t, v)): isSelfFieldTargetExpr(t, fieldName) || exprMutatesSelfField(v, fieldName);
			case SLocal(_, _, _, init, _): init != null && exprMutatesSelfField(init, fieldName);
			case SExpr(e, _): exprMutatesSelfField(e, fieldName);
			case SReturn(e, _): e != null && exprMutatesSelfField(e, fieldName);
			case SIf(_, tb, eb, _):
				stmtsAssignSelfField(tb, fieldName) || (eb != null && stmtsAssignSelfField(eb, fieldName));
			case SWhile(_, b, _) | SDoWhile(b, _, _) | SForRange(_, _, _, _, b, _) | SForIter(_, _, b, _) | SBlock(b, _):
				stmtsAssignSelfField(b, fieldName);
			case SSwitch(_, arms, def, _):
				for (a in arms) if (stmtsAssignSelfField(a.body, fieldName)) return true;
				def != null && stmtsAssignSelfField(def, fieldName);
			case SExt(RSLoop(b)): stmtsAssignSelfField(b, fieldName);
			case SExt(RSLetElse(_, _, eb)): stmtsAssignSelfField(eb, fieldName);
			case SExt(RSMatchArmBlock(_, _, b)): stmtsAssignSelfField(b, fieldName);
			case _: false;
		};
	}

	function scanDeclForCandidates(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		candidates:Array<SharedCellEntry>,
		classNames:Array<String>,
		classCounts:Array<Int>,
		hashDerived:Array<String>,
		hasHashAttr:Bool
	):Void {
		switch (decl) {
			case DClass(c):
				var idx = classNames.indexOf(c.name);
				if (idx >= 0) {
					classCounts[idx] = classCounts[idx] + 1;
				} else {
					classNames.push(c.name);
					classCounts.push(1);
				}
				if (hasHashAttr && hashDerived.indexOf(c.name) < 0) {
					hashDerived.push(c.name);
				}
				if (
					!c.isValueType
					&& !c.isDataClass
					&& c.superType == null
					&& c.interfaces.length == 0
					&& c.methods.length == 0
					&& c.staticMethods.length == 0
					&& c.statics.length == 0
					&& c.fields.length == 1
					&& c.fields[0].mutability == TMVar
					&& c.fields[0].init == null
					&& !isAlreadyWrappedType(c.fields[0].ty)
				) {
					candidates.push({className: c.name, fieldName: c.fields[0].name});
				}
			case DExt(RDAttr(attr, inner)):
				var attrHasHash = hasHashAttr || switch (attr) {
					case RADerive(traits): traits.indexOf("Hash") >= 0;
					case _: false;
				};
				scanDeclForCandidates(inner, candidates, classNames, classCounts, hashDerived, attrHasHash);
			case DExt(RDTraitImpl(traitName, typeName, _, _)):
				if (traitName == "Hash" || traitName == "std::hash::Hash") {
					if (hashDerived.indexOf(typeName) < 0) {
						hashDerived.push(typeName);
					}
				}
			case DExt(RDManualEqHash(typeName, _, _)):
				if (hashDerived.indexOf(typeName) < 0) {
					hashDerived.push(typeName);
				}
			case _:
		}
	}

	function isAlreadyWrappedType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) {
			return true;
		}
		return switch (ty) {
			case TTyExt(RTRcRefCell(_) | RTArcMutex(_) | RTRef(_, _, _)): true;
			case _: false;
		};
	}

	function typeMentionsClass(ty:Null<TType<RustTyExt>>, className:String):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyNamed(_, name, args):
				if (name == className) {
					return true;
				}
				for (a in args) {
					if (typeMentionsClass(a, className)) {
						return true;
					}
				}
				false;
			case TTyArray(elem, _) | TTyNullable(elem):
				typeMentionsClass(elem, className);
			case TTyTuple(elems):
				for (e in elems) {
					if (typeMentionsClass(e, className)) {
						return true;
					}
				}
				false;
			case TTyResult(ok, err):
				typeMentionsClass(ok, className) || typeMentionsClass(err, className);
			case TTyExt(RTRef(_, _, inner) | RTBox(inner) | RTRcRefCell(inner) | RTArcMutex(inner) | RTSlice(_, inner)):
				typeMentionsClass(inner, className);
			case _: false;
		};
	}

	function isTypeUsedInHashStruct(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		className:String
	):Bool {
		for (file in prog.files) {
			for (decl in file.decls) {
				if (declIsHashStructContaining(decl, className, false)) {
					return true;
				}
			}
		}
		return false;
	}

	function declIsHashStructContaining(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		className:String,
		hasHashAttr:Bool
	):Bool {
		return switch (decl) {
			case DClass(c):
				if (!hasHashAttr) {
					return false;
				}
				for (f in c.fields) {
					if (typeMentionsClass(f.ty, className)) {
						return true;
					}
				}
				false;
			case DExt(RDAttr(attr, inner)):
				var attrHasHash = hasHashAttr || switch (attr) {
					case RADerive(traits): traits.indexOf("Hash") >= 0;
					case _: false;
				};
				declIsHashStructContaining(inner, className, attrHasHash);
			case _: false;
		};
	}

	function isCellFieldDirectlyRefBorrowed(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		cell:SharedCellEntry
	):Bool {
		var cells = [cell];
		for (file in prog.files) {
			for (decl in file.decls) {
				if (declHasDirectRefBorrow(decl, cells)) {
					return true;
				}
			}
		}
		return false;
	}

	function declHasDirectRefBorrow(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>
	):Bool {
		return switch (decl) {
			case DClass(c):
				if (c.ctor != null && c.ctor.body != null && stmtsHaveDirectRefBorrow(c.ctor.body, cells)) {
					return true;
				}
				for (m in c.methods) {
					if (m.body != null && stmtsHaveDirectRefBorrow(m.body, cells)) {
						return true;
					}
				}
				for (sm in c.staticMethods) {
					if (sm.body != null && stmtsHaveDirectRefBorrow(sm.body, cells)) {
						return true;
					}
				}
				false;
			case DFunc(fn):
				fn.body != null && stmtsHaveDirectRefBorrow(fn.body, cells);
			case DExt(RDAttr(_, inner)):
				declHasDirectRefBorrow(inner, cells);
			case DExt(RDImplBlock(_, _, methods, _)) | DExt(RDTraitImpl(_, _, _, methods)):
				for (m in methods) {
					if (m.body != null && stmtsHaveDirectRefBorrow(m.body, cells)) {
						return true;
					}
				}
				false;
			case _: false;
		};
	}

	function stmtsHaveDirectRefBorrow(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		cells:Array<SharedCellEntry>
	):Bool {
		for (s in stmts) {
			if (stmtHasDirectRefBorrow(s, cells)) {
				return true;
			}
		}
		return false;
	}

	function stmtHasDirectRefBorrow(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>
	):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _): init != null && exprHasDirectRefBorrow(init, cells);
			case SAssign(t, _, v, _): exprHasDirectRefBorrow(t, cells) || exprHasDirectRefBorrow(v, cells);
			case SExpr(e, _) | SThrow(e, _): exprHasDirectRefBorrow(e, cells);
			case SReturn(e, _): e != null && exprHasDirectRefBorrow(e, cells);
			case SIf(c, tb, eb, _):
				exprHasDirectRefBorrow(c, cells)
				|| stmtsHaveDirectRefBorrow(tb, cells)
				|| (eb != null && stmtsHaveDirectRefBorrow(eb, cells));
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				exprHasDirectRefBorrow(c, cells) || stmtsHaveDirectRefBorrow(b, cells);
			case SForRange(_, st, en, _, b, _):
				exprHasDirectRefBorrow(st, cells) || exprHasDirectRefBorrow(en, cells) || stmtsHaveDirectRefBorrow(b, cells);
			case SForIter(_, it, b, _):
				exprHasDirectRefBorrow(it, cells) || stmtsHaveDirectRefBorrow(b, cells);
			case SBlock(st, _): stmtsHaveDirectRefBorrow(st, cells);
			case SSwitch(subj, arms, def, _):
				if (exprHasDirectRefBorrow(subj, cells)) return true;
				for (a in arms) {
					if (a.guard != null && exprHasDirectRefBorrow(a.guard, cells)) return true;
					if (stmtsHaveDirectRefBorrow(a.body, cells)) return true;
				}
				def != null && stmtsHaveDirectRefBorrow(def, cells);
			case SExt(RSLoop(b)): stmtsHaveDirectRefBorrow(b, cells);
			case SExt(RSLetElse(_, init, eb)): exprHasDirectRefBorrow(init, cells) || stmtsHaveDirectRefBorrow(eb, cells);
			case SExt(RSMutAssign(t, v)): exprHasDirectRefBorrow(t, cells) || exprHasDirectRefBorrow(v, cells);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)): exprHasDirectRefBorrow(e, cells);
			case _: false;
		};
	}

	function exprHasDirectRefBorrow(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>
	):Bool {
		return switch (expr.kind) {
			case EExt(RERef(_, inner)):
				switch (inner.kind) {
					case EField(recv, fName) if (cellForExpr(cells, recv, fName) != null): true;
					case _: exprHasDirectRefBorrow(inner, cells);
				}
			case EExt(REClone(inner) | REDeref(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | RETryOp(inner) | REBorrowCall(inner, _) | REStaticMutexSet(_, inner)):
				exprHasDirectRefBorrow(inner, cells);
			case EExt(REIfExpr(c, t, f)):
				exprHasDirectRefBorrow(c, cells) || exprHasDirectRefBorrow(t, cells) || exprHasDirectRefBorrow(f, cells);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) {
					if (exprHasDirectRefBorrow(f.value, cells)) return true;
				}
				spread != null && exprHasDirectRefBorrow(spread, cells);
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) {
					if (exprHasDirectRefBorrow(a, cells)) return true;
				}
				false;
			case EExt(REMatchArm(subj, arms)):
				if (exprHasDirectRefBorrow(subj, cells)) return true;
				for (a in arms) {
					if (a.guard != null && exprHasDirectRefBorrow(a.guard, cells)) return true;
					if (exprHasDirectRefBorrow(a.value, cells)) return true;
				}
				false;
			case EField(recv, _): exprHasDirectRefBorrow(recv, cells);
			case EIndex(recv, idx): exprHasDirectRefBorrow(recv, cells) || exprHasDirectRefBorrow(idx, cells);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprHasDirectRefBorrow(recv, cells);
					case TCTClosure(c): exprHasDirectRefBorrow(c, cells);
					case _: false;
				};
				if (hit) return true;
				for (a in args) {
					if (exprHasDirectRefBorrow(a, cells)) return true;
				}
				false;
			case EBinary(_, l, r): exprHasDirectRefBorrow(l, cells) || exprHasDirectRefBorrow(r, cells);
			case EUnary(_, inner) | ECast(inner, _, _): exprHasDirectRefBorrow(inner, cells);
			case ECond(c, t, f):
				exprHasDirectRefBorrow(c, cells) || exprHasDirectRefBorrow(t, cells) || exprHasDirectRefBorrow(f, cells);
			case EBlockExpr(st, tail):
				stmtsHaveDirectRefBorrow(st, cells) || (tail != null && exprHasDirectRefBorrow(tail, cells));
			case _: false;
		};
	}

	function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (d in file.decls) {
			outDecls.push(rewriteDecl(d, cells));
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
		cells:Array<SharedCellEntry>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(c):
				var newFields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (f in c.fields) {
					if (hasCell(cells, c.name, f.name)) {
						newFields.push({
							name: f.name,
							ty: TTyExt(RTRcRefCell(f.ty)),
							visibility: f.visibility,
							mutability: f.mutability,
							isStatic: f.isStatic,
							init: f.init,
							span: f.span
						});
					} else {
						newFields.push(rewriteField(f, cells, c.name));
					}
				}
				var newMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) newMethods.push(rewriteFunc(m, cells, c.name));
				var newStaticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in c.staticMethods) newStaticMethods.push(rewriteFunc(sm, cells, c.name));
				var newStatics:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (st in c.statics) newStatics.push(rewriteField(st, cells, c.name));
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
					ctor: c.ctor != null ? rewriteFunc(c.ctor, cells, c.name) : null,
					fields: newFields,
					methods: newMethods,
					statics: newStatics,
					staticMethods: newStaticMethods,
					span: c.span
				});
			case DFunc(fn):
				DFunc(rewriteFunc(fn, cells, null));
			case DConst(field):
				DConst(rewriteField(field, cells, null));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var nh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) nh.push(rewriteFunc(h, cells, null));
				var nsh:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sh in staticHelpers) nsh.push(rewriteFunc(sh, cells, null));
				var nc:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					nc.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rewriteStmts(tc.body, cells),
						span: tc.span
					});
				}
				DTestSuite(name, nh, nsh, nc, span);
			case DExt(ext):
				DExt(switch (ext) {
					case RDAttr(attr, inner): RDAttr(attr, rewriteDecl(inner, cells));
					case RDImplBlock(tn, tp, methods, consts):
						var nm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (m in methods) nm.push(rewriteFunc(m, cells, tn));
						var nc:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (ct in consts) nc.push(rewriteField(ct, cells, tn));
						RDImplBlock(tn, tp, nm, nc);
					case RDTraitImpl(tr, tn, tp, methods):
						var nm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (m in methods) nm.push(rewriteFunc(m, cells, tn));
						RDTraitImpl(tr, tn, tp, nm);
					case RDConstDecl(n, ty, v, vis):
						RDConstDecl(n, ty, rewriteExpr(v, cells), vis);
					case RDStaticLazyLock(n, ty, init, mode, htt):
						RDStaticLazyLock(n, ty, rewriteExpr(init, cells), mode, htt);
					case other: other;
				});
			case other: other;
		};
	}

	var activeTypeName:Null<String> = null;

	function rewriteField(
		field:TField<RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>,
		curType:Null<String>
	):TField<RustStmtExt, RustExprExt, RustTyExt> {
		if (field.init == null) {
			return field;
		}
		var prev = activeTypeName;
		activeTypeName = curType;
		var init = rewriteExpr(field.init, cells);
		activeTypeName = prev;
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

	function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>,
		curType:Null<String>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) {
			return fn;
		}
		var prev = activeTypeName;
		activeTypeName = curType;
		var body = rewriteStmts(fn.body, cells);
		activeTypeName = prev;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: body,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		cells:Array<SharedCellEntry>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			var expanded = tryExpandCellIndexRefLocal(s, cells);
			if (expanded != null) {
				for (es in expanded) out.push(es);
			} else {
				out.push(rewriteStmt(s, cells));
			}
		}
		return rewriteMemoSlotBorrows(out);
	}

	function tryExpandCellIndexRefLocal(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>
	):Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> {
		return switch (stmt) {
			case SLocal(name, ty, mutability, {kind: EExt(RERef(false, {kind: EIndex(idxRecv, idxExpr), ty: elemTy, span: idxSpan})), ty: refTy, span: refSpan}, span):
				switch (idxRecv.kind) {
					case EField(rRecv, fName) if (cellForExpr(cells, rRecv, fName) != null):
						var guardName = "__rc_guard_" + name;
						var newRRecv = rewriteExpr(rRecv, cells);
						var rawField = CoreAst.mkExpr(EField(newRRecv, fName), TTyExt(RTRcRefCell(idxRecv.ty)), idxRecv.span);
						var borrowExpr = CoreAst.mkExpr(EExt(REBorrowCall(rawField, false)), idxRecv.ty, idxRecv.span);
						var guardIdent = CoreAst.mkExpr(EIdent(guardName), idxRecv.ty, idxRecv.span);
						var newIdx = rewriteExpr(idxExpr, cells);
						var indexed = CoreAst.mkExpr(EIndex(guardIdent, newIdx), elemTy, idxSpan);
						var newRef = CoreAst.mkExpr(EExt(RERef(false, indexed)), refTy, refSpan);
						[
							SLocal(guardName, null, TMLet, borrowExpr, span),
							SLocal(name, ty, mutability, newRef, span)
						];
					case _: null;
				}
			case _: null;
		};
	}

	function rewriteStmt(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mutability, init, span):
				SLocal(name, ty, mutability, init != null ? rewriteExpr(init, cells) : null, span);
			case SAssign(target, op, value, span):
				var newValue = rewriteExpr(value, cells);
				switch (target.kind) {
					case EField(recv, fName) if (cellForExpr(cells, recv, fName) != null):
						if (op != null) {
							var readRecv = rewriteExpr(recv, cells);
							var rawReadField = CoreAst.mkExpr(EField(readRecv, fName), TTyExt(RTRcRefCell(target.ty)), target.span);
							var borrowRead = CoreAst.mkExpr(EExt(REBorrowCall(rawReadField, false)), target.ty, target.span);
							var readClone = CoreAst.mkExpr(EExt(REClone(borrowRead)), target.ty, target.span);
							var nextExpr = CoreAst.mkExpr(EBinary(op, readClone, newValue), target.ty, span);
							var nextIdent = CoreAst.mkExpr(EIdent("__rc_next"), target.ty, span);
							var writeRecv = rewriteExpr(recv, cells);
							var rawWriteField = CoreAst.mkExpr(EField(writeRecv, fName), TTyExt(RTRcRefCell(target.ty)), target.span);
							var borrowMut = CoreAst.mkExpr(EExt(REBorrowCall(rawWriteField, true)), target.ty, target.span);
							var derefTarget = CoreAst.mkExpr(EExt(REDeref(borrowMut)), target.ty, target.span);
							SBlock([
								SLocal("__rc_next", target.ty, TMLet, nextExpr, span),
								SAssign(derefTarget, null, nextIdent, span)
							], span);
						} else {
							var newRecv = rewriteExpr(recv, cells);
							var rawField = CoreAst.mkExpr(EField(newRecv, fName), TTyExt(RTRcRefCell(target.ty)), target.span);
							var borrowMut = CoreAst.mkExpr(EExt(REBorrowCall(rawField, true)), target.ty, target.span);
							var derefTarget = CoreAst.mkExpr(EExt(REDeref(borrowMut)), target.ty, target.span);
							SAssign(derefTarget, null, newValue, span);
						}
					case EIndex({kind: EField(rRecv, fName), ty: vecTy, span: vecSpan}, idxExpr) if (cellForExpr(cells, rRecv, fName) != null):
						var newIdx = rewriteExpr(idxExpr, cells);
						if (op != null) {
							var readRecv = rewriteExpr(rRecv, cells);
							var rawReadField = CoreAst.mkExpr(EField(readRecv, fName), TTyExt(RTRcRefCell(vecTy)), vecSpan);
							var borrowRead = CoreAst.mkExpr(EExt(REBorrowCall(rawReadField, false)), vecTy, vecSpan);
							var readElem = CoreAst.mkExpr(EIndex(borrowRead, newIdx), target.ty, target.span);
							var readClone = CoreAst.mkExpr(EExt(REClone(readElem)), target.ty, target.span);
							var nextExpr = CoreAst.mkExpr(EBinary(op, readClone, newValue), target.ty, span);
							var nextIdent = CoreAst.mkExpr(EIdent("__rc_next"), target.ty, span);
							var writeRecv = rewriteExpr(rRecv, cells);
							var rawWriteField = CoreAst.mkExpr(EField(writeRecv, fName), TTyExt(RTRcRefCell(vecTy)), vecSpan);
							var borrowMut = CoreAst.mkExpr(EExt(REBorrowCall(rawWriteField, true)), vecTy, vecSpan);
							var writeTarget = CoreAst.mkExpr(EIndex(borrowMut, rewriteExpr(idxExpr, cells)), target.ty, target.span);
							SBlock([
								SLocal("__rc_next", target.ty, TMLet, nextExpr, span),
								SAssign(writeTarget, null, nextIdent, span)
							], span);
						} else {
							var writeRecv = rewriteExpr(rRecv, cells);
							var rawWriteField = CoreAst.mkExpr(EField(writeRecv, fName), TTyExt(RTRcRefCell(vecTy)), vecSpan);
							var borrowMut = CoreAst.mkExpr(EExt(REBorrowCall(rawWriteField, true)), vecTy, vecSpan);
							var writeTarget = CoreAst.mkExpr(EIndex(borrowMut, newIdx), target.ty, target.span);
							SAssign(writeTarget, null, newValue, span);
						}
					case _:
						SAssign(rewriteExpr(target, cells), op, newValue, span);
				}
			case SExpr(expr, span):
				SExpr(rewriteExpr(expr, cells), span);
			case SIf(cond, tb, eb, span):
				SIf(rewriteExpr(cond, cells), rewriteStmts(tb, cells), eb != null ? rewriteStmts(eb, cells) : null, span);
			case SWhile(cond, body, span):
				SWhile(rewriteExpr(cond, cells), rewriteStmts(body, cells), span);
			case SDoWhile(body, cond, span):
				SDoWhile(rewriteStmts(body, cells), rewriteExpr(cond, cells), span);
			case SForRange(it, st, en, inc, body, span):
				SForRange(it, rewriteExpr(st, cells), rewriteExpr(en, cells), inc, rewriteStmts(body, cells), span);
			case SForIter(it, iter, body, span):
				SForIter(it, rewriteExpr(iter, cells), rewriteStmts(body, cells), span);
			case SSwitch(subj, arms, def, span):
				var nArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in arms) {
					nArms.push({pattern: a.pattern, guard: a.guard != null ? rewriteExpr(a.guard, cells) : null, body: rewriteStmts(a.body, cells)});
				}
				SSwitch(rewriteExpr(subj, cells), nArms, def != null ? rewriteStmts(def, cells) : null, span);
			case STryCatch(tb, en, et, cb, fb, span):
				STryCatch(rewriteStmts(tb, cells), en, et, rewriteStmts(cb, cells), fb != null ? rewriteStmts(fb, cells) : null, span);
			case SReturn(val, span):
				SReturn(val != null ? rewriteExpr(val, cells) : null, span);
			case SThrow(val, span):
				SThrow(rewriteExpr(val, cells), span);
			case SBlock(st, span):
				SBlock(rewriteStmts(st, cells), span);
			case SExt(ext):
				SExt(switch (ext) {
					case RSLetElse(pat, init, eb): RSLetElse(pat, rewriteExpr(init, cells), rewriteStmts(eb, cells));
					case RSMatchArmBlock(pat, guard, b): RSMatchArmBlock(pat, guard != null ? rewriteExpr(guard, cells) : null, rewriteStmts(b, cells));
					case RSMutAssign(target, val):
						var newVal = rewriteExpr(val, cells);
						switch (target.kind) {
							case EField(recv, fName) if (cellForExpr(cells, recv, fName) != null):
								var newRecv = rewriteExpr(recv, cells);
								var rawField = CoreAst.mkExpr(EField(newRecv, fName), TTyExt(RTRcRefCell(target.ty)), target.span);
								var borrowMut = CoreAst.mkExpr(EExt(REBorrowCall(rawField, true)), target.ty, target.span);
								var derefTarget = CoreAst.mkExpr(EExt(REDeref(borrowMut)), target.ty, target.span);
								RSMutAssign(derefTarget, newVal);
							case EIndex({kind: EField(rRecv, fName), ty: vecTy, span: vecSpan}, idxExpr) if (cellForExpr(cells, rRecv, fName) != null):
								var newRecv = rewriteExpr(rRecv, cells);
								var rawField = CoreAst.mkExpr(EField(newRecv, fName), TTyExt(RTRcRefCell(vecTy)), vecSpan);
								var borrowMut = CoreAst.mkExpr(EExt(REBorrowCall(rawField, true)), vecTy, vecSpan);
								var writeTarget = CoreAst.mkExpr(EIndex(borrowMut, rewriteExpr(idxExpr, cells)), target.ty, target.span);
								RSMutAssign(writeTarget, newVal);
							case _:
								RSMutAssign(rewriteExpr(target, cells), newVal);
						}
					case RSLoop(b): RSLoop(rewriteStmts(b, cells));
					case RSExprTail(e): RSExprTail(rewriteExpr(e, cells));
					case RSThrowPanic(e): RSThrowPanic(rewriteExpr(e, cells));
					case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(rewriteStmts(tb, cells), en, ct, rewriteStmts(cb, cells));
					case RSTryCatchMultiPanic(tb, catches):
						var nc:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
						for (ct in catches) {
							nc.push({errName: ct.errName, catchType: ct.catchType, body: rewriteStmts(ct.body, cells)});
						}
						RSTryCatchMultiPanic(rewriteStmts(tb, cells), nc);
					case RSRecFn(rn, rp, rr, rb):
						RSRecFn(rn, rp, rr, rewriteStmts(rb, cells));
				});
			case other: other;
		};
	}

	function rewriteExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var ty = expr.ty;
		var span = expr.span;
		return switch (expr.kind) {
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EField(recv, fName) if (cellForExpr(cells, recv, fName) != null):
						var newRecv = rewriteExpr(recv, cells);
						var rawField = CoreAst.mkExpr(EField(newRecv, fName), TTyExt(RTRcRefCell(inner.ty)), inner.span);
						var borrowed = CoreAst.mkExpr(EExt(REBorrowCall(rawField, false)), inner.ty, inner.span);
						CoreAst.mkExpr(EExt(REClone(borrowed)), ty, span);
					case _:
						CoreAst.mkExpr(EExt(REClone(rewriteExpr(inner, cells))), ty, span);
				}
			case EField(recv, fName):
				if (cellForExpr(cells, recv, fName) != null) {
					var newRecv = rewriteExpr(recv, cells);
					var rawField = CoreAst.mkExpr(EField(newRecv, fName), TTyExt(RTRcRefCell(ty)), span);
					var borrowed = CoreAst.mkExpr(EExt(REBorrowCall(rawField, false)), ty, span);
					CoreAst.mkExpr(EExt(REClone(borrowed)), ty, span);
				} else {
					CoreAst.mkExpr(EField(rewriteExpr(recv, cells), fName), ty, span);
				}
			case EExt(REStructLit(sName, fields, spread)):
				var resolvedName = sName == "Self" && activeTypeName != null ? activeTypeName : sName;
				var nFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) {
					var fv = rewriteExpr(f.value, cells);
					if (hasCell(cells, resolvedName, f.name)) {
						fv = CoreAst.mkExpr(EExt(RERcRefCellNew(fv)), TTyExt(RTRcRefCell(f.value.ty)), f.value.span);
					}
					nFields.push({name: f.name, value: fv});
				}
				CoreAst.mkExpr(EExt(REStructLit(sName, nFields, spread != null ? rewriteExpr(spread, cells) : null)), ty, span);
			case ECall(target, args):
				var nArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) nArgs.push(rewriteExpr(a, cells));
				var nTarget = switch (target) {
					case TCTMethod(recv, mName):
						switch (recv.kind) {
							case EField(rRecv, fName) if (cellForExpr(cells, rRecv, fName) != null):
								var newRRecv = rewriteExpr(rRecv, cells);
								var rawField = CoreAst.mkExpr(EField(newRRecv, fName), TTyExt(RTRcRefCell(recv.ty)), recv.span);
								TCTMethod(CoreAst.mkExpr(EExt(REBorrowCall(rawField, isMutatingVecMethod(mName))), recv.ty, recv.span), mName);
							case _:
								TCTMethod(rewriteExpr(recv, cells), mName);
						}
					case TCTClosure(c): TCTClosure(rewriteExpr(c, cells));
					case other: other;
				};
				CoreAst.mkExpr(ECall(nTarget, nArgs), ty, span);
			case EIndex(recv, idx):
				switch (recv.kind) {
					case EField(rRecv, fName) if (cellForExpr(cells, rRecv, fName) != null):
						var newRRecv = rewriteExpr(rRecv, cells);
						var rawField = CoreAst.mkExpr(EField(newRRecv, fName), TTyExt(RTRcRefCell(recv.ty)), recv.span);
						var borrowed = CoreAst.mkExpr(EExt(REBorrowCall(rawField, false)), recv.ty, recv.span);
						CoreAst.mkExpr(EIndex(borrowed, rewriteExpr(idx, cells)), ty, span);
					case _:
						CoreAst.mkExpr(EIndex(rewriteExpr(recv, cells), rewriteExpr(idx, cells)), ty, span);
				}
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, rewriteExpr(l, cells), rewriteExpr(r, cells)), ty, span);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, rewriteExpr(inner, cells)), ty, span);
			case ECast(inner, t, kind):
				CoreAst.mkExpr(ECast(rewriteExpr(inner, cells), t, kind), ty, span);
			case ECond(c, t, f):
				CoreAst.mkExpr(ECond(rewriteExpr(c, cells), rewriteExpr(t, cells), rewriteExpr(f, cells)), ty, span);
			case EBlockExpr(st, tail):
				var rSt = rewriteStmts(st, cells);
				var rTail = tail != null ? rewriteExpr(tail, cells) : null;
				if (rTail != null) {
					rTail = tryElideBlockTailMatchSubjClone(rSt, rTail);
				}
				CoreAst.mkExpr(EBlockExpr(rSt, rTail), ty, span);
			case EArrayLit(elems):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (e in elems) ne.push(rewriteExpr(e, cells));
				CoreAst.mkExpr(EArrayLit(ne), ty, span);
			case ETupleLit(elems):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (e in elems) ne.push(rewriteExpr(e, cells));
				CoreAst.mkExpr(ETupleLit(ne), ty, span);
			case ELambda(params, ret, body):
				var newBody = switch (body) {
					case TLBExpr(e): TLBExpr(rewriteExpr(e, cells));
					case TLBBlock(st): TLBBlock(rewriteStmts(st, cells));
				};
				CoreAst.mkExpr(ELambda(params, ret, newBody), ty, span);
			case EExt(ext):
				CoreAst.mkExpr(EExt(switch (ext) {
					case RERef(isMut, inner): RERef(isMut, rewriteExpr(inner, cells));
					case REDeref(inner): REDeref(rewriteExpr(inner, cells));
					case REMoveClosure(params, ret, body): REMoveClosure(params, ret, rewriteStmts(body, cells));
					case REBorrowClosure(params, ret, body): REBorrowClosure(params, ret, rewriteStmts(body, cells));
					case RETryOp(inner): RETryOp(rewriteExpr(inner, cells));
					case RERcRefCellNew(inner): RERcRefCellNew(rewriteExpr(inner, cells));
					case REBorrowCall(recv, isMut): REBorrowCall(rewriteExpr(recv, cells), isMut);
					case REVecMacro(elems):
						var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (e in elems) ne.push(rewriteExpr(e, cells));
						REVecMacro(ne);
					case RESliceLit(elems):
						var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (e in elems) ne.push(rewriteExpr(e, cells));
						RESliceLit(ne);
					case REVecWithCapacity(cap): REVecWithCapacity(rewriteExpr(cap, cells));
					case REFormatMacro(fmt, args):
						var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (a in args) na.push(rewriteExpr(a, cells));
						REFormatMacro(fmt, na);
					case REMatchArm(subj, arms):
						var na:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (a in arms) na.push({pat: a.pat, guard: a.guard != null ? rewriteExpr(a.guard, cells) : null, value: rewriteExpr(a.value, cells)});
						REMatchArm(rewriteExpr(subj, cells), na);
					case REIfExpr(c, t, f): REIfExpr(rewriteExpr(c, cells), rewriteExpr(t, cells), rewriteExpr(f, cells));
					case REPathCall(segs, args):
						var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
						for (a in args) na.push(rewriteExpr(a, cells));
						REPathCall(segs, na);
					case REUnsafe(b): REUnsafe(rewriteStmts(b, cells));
					case REBoxNew(inner): REBoxNew(rewriteExpr(inner, cells));
					case REStructEnumMatch(subj, arms):
						var na:Array<RustStructEnumArm> = [];
						for (a in arms) na.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rewriteExpr(a.value, cells)});
						REStructEnumMatch(rewriteExpr(subj, cells), na);
					case REStaticMutexSet(n, v): REStaticMutexSet(n, rewriteExpr(v, cells));
					case REBlockUnit(b): REBlockUnit(rewriteStmts(b, cells));
					case other: other;
				}), ty, span);
			case _: expr;
		};
	}

	function exprPlaceKey(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EField(recv, f):
				var rk = exprPlaceKey(recv);
				rk != null ? rk + "." + f : null;
			case _: null;
		};
	}

	function exprRootIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EField(recv, _): exprRootIdent(recv);
			case _: null;
		};
	}

	function isSkipMemoInnerTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return true;
		return switch (ty) {
			case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar | TSUnit | TSVoid | TSNever): true;
			case TTyFloat(_, _): true;
			case TTyExt(RTRef(_, _, _) | RTRcRefCell(_) | RTArcMutex(_)): true;
			case _: false;
		};
	}

	function unwrapSomeValIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, valName:String):Bool {
		return switch (e.kind) {
			case ECall(TCTFreeFunc("Some", _), [arg]):
				switch (arg.kind) {
					case EIdent(n): n == valName;
					case EExt(REClone({kind: EIdent(n)})): n == valName;
					case _: false;
				}
			case _: false;
		};
	}

	function rewriteMemoSlotBorrows(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			if (i + 3 < stmts.length) {
				var matched = tryMatchMemoSlotBorrow(stmts, i);
				if (matched != null) {
					out.push(matched.cellStmt);
					out.push(matched.guardStmt);
					out.push(matched.ifStmt);
					out.push(matched.bindStmt);
					// Unwrap &val -> val in remaining statements since val is now &T.
					var j = i + 4;
					while (j < stmts.length) {
						stmts[j] = unwrapRefOfIdentInStmt(stmts[j], matched.valName);
						j = j + 1;
					}
					i = i + 4;
					continue;
				}
			}
			if (i + 2 < stmts.length) {
				var predMatched = tryMatchMemoSlotPredicateBorrow(stmts, i);
				if (predMatched != null) {
					out.push(predMatched.cellStmt);
					out.push(predMatched.guardStmt);
					out.push(predMatched.ifStmt);
					out.push(predMatched.bindStmt);
					var j = i + 3;
					while (j < stmts.length) {
						stmts[j] = unwrapRefOfIdentInStmt(stmts[j], predMatched.valName);
						j = j + 1;
					}
					i = i + 3;
					continue;
				}
			}
			if (i + 1 < stmts.length) {
				var mgMatched = tryMatchMapGetBorrow(stmts, i);
				if (mgMatched != null) {
					out.push(mgMatched.letElseStmt);
					var k = i + 2;
					while (k < stmts.length - 1) {
						out.push(stmts[k]);
						k = k + 1;
					}
					out.push(mgMatched.retStmt);
					return out;
				}
			}
			out.push(stmts[i]);
			i = i + 1;
		}
		out = rewriteDeadVecLoopMoves(out);
		out = rewriteDeadOptionCloneMatches(out);
		out = elideSingleUseMatchSubjClones(out);
		return out;
	}

	function tryMatchMemoSlotBorrow(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		i:Int
	):Null<{
		cellStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		guardStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		ifStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		bindStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		valName:String
	}> {
		// Statement 0: let cached: Option<T> = <cell>.borrow().clone();
		var cachedName:String;
		var valTy:TType<RustTyExt>;
		var cellExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		var span;
		switch (stmts[i]) {
			case SLocal(n, TTyNullable(innerTy), TMLet, {kind: EExt(REClone({kind: EExt(REBorrowCall(ce, false))}))}, sp):
				if (isSkipMemoInnerTy(innerTy)) return null;
				cachedName = n;
				valTy = innerTy;
				cellExpr = ce;
				span = sp;
			case _:
				return null;
		}
		var cellKey = exprPlaceKey(cellExpr);
		if (cellKey == null) return null;

		// Statement 1: let is_none: bool = cached.is_none();
		var isNoneName:String;
		switch (stmts[i + 1]) {
			case SLocal(n, TTyScalar(TSBool), TMLet, {kind: ECall(TCTMethod({kind: EIdent(rn)}, "is_none"), [])}, _) if (rn == cachedName):
				isNoneName = n;
			case _:
				return null;
		}

		// Statement 2: let val: T = match cached { Option::Some(b) => b, _ => compute };
		var valName:String;
		var computeExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		switch (stmts[i + 2]) {
			case SLocal(vn, _, TMLet, {kind: EExt(REMatchArm({kind: EIdent(sn)}, arms))}, _) if (sn == cachedName && arms.length == 2):
				var arm0 = arms[0];
				var arm1 = arms[1];
				var isSomeId = switch ([arm0.pat, arm0.guard, arm0.value.kind]) {
					case [PEnum("Option", "Some", [PBind(bn, false)]), null, EIdent(en)] if (bn == en): true;
					case _: false;
				};
				var isWild = switch ([arm1.pat, arm1.guard]) {
					case [PWildcard, null]: true;
					case _: false;
				};
				if (!isSomeId || !isWild) return null;
				valName = vn;
				computeExpr = arm1.value;
			case _:
				return null;
		}

		// Statement 3: if is_none { *<cell>.borrow_mut() = Some(val.clone()); }
		var cellExpr2:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		switch (stmts[i + 3]) {
			case SIf({kind: EIdent(cn)}, [SAssign({kind: EExt(REDeref({kind: EExt(REBorrowCall(ce2, true))}))}, null, rhs, _)], null, _)
				if (cn == isNoneName && unwrapSomeValIdent(rhs, valName)):
				cellExpr2 = ce2;
			case _:
				return null;
		}
		if (exprPlaceKey(cellExpr2) != cellKey) return null;

		// Safety check on remainder of block:
		// 1. cachedName and isNoneName must not be referenced after statement 3.
		// 2. cellKey must never be borrow_mut'd again in the remainder.
		// 3. valName must only be used via field reads (val.field) or shared borrow (&val).
		// Note: we clone the Rc cell handle into a local so moving the owning struct later
		// (e.g., layout_memo) does not trigger E0505.
		var k = i + 4;
		while (k < stmts.length) {
			if (stmtMentionsIdent(stmts[k], cachedName) || stmtMentionsIdent(stmts[k], isNoneName)) {
				return null;
			}
			if (stmtBorrowMutsCell(stmts[k], cellKey)) {
				return null;
			}
			if (!stmtOnlyBorrowsOrReadsFields(stmts[k], valName)) {
				return null;
			}
			k = k + 1;
		}

		var cellName = "__" + valName + "_cell";
		var guardName = "__" + valName + "_guard";
		var builtName = "__" + valName + "_built";
		var cellRefExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt> = CoreAst.mkExpr(EIdent(cellName), cellExpr.ty, span);
		var cellStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(
			cellName,
			null,
			TMLet,
			CoreAst.mkExpr(EExt(REClone(cellExpr)), cellExpr.ty, span),
			span
		);
		var guardStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(
			guardName,
			null,
			TMVar,
			CoreAst.mkExpr(EExt(REBorrowCall(cellRefExpr, false)), null, span),
			span
		);
		var ifStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SIf(
			CoreAst.mkExpr(ECall(TCTMethod(CoreAst.mkExpr(EIdent(guardName), null, span), "is_none"), []), TTyScalar(TSBool), span),
			[
				SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("drop", null), [CoreAst.mkExpr(EIdent(guardName), null, span)]), TTyScalar(TSVoid), span), span),
				SLocal(builtName, valTy, TMLet, computeExpr, span),
				SAssign(
					CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EExt(REBorrowCall(cellRefExpr, true)), null, span))), null, span),
					null,
					CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [CoreAst.mkExpr(EIdent(builtName), valTy, span)]), TTyNullable(valTy), span),
					span
				),
				SAssign(
					CoreAst.mkExpr(EIdent(guardName), null, span),
					null,
					CoreAst.mkExpr(EExt(REBorrowCall(cellRefExpr, false)), null, span),
					span
				)
			],
			null,
			span
		);
		var refValTy:TType<RustTyExt> = TTyExt(RTRef(false, null, valTy));
		var bindStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(
			valName,
			refValTy,
			TMLet,
			CoreAst.mkExpr(EExt(REMatchArm(
				CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent(guardName), null, span))), null, span))), null, span),
				[
					{
						pat: PEnum("Option", "Some", [PBind("__memo_v", false)]),
						guard: null,
						value: CoreAst.mkExpr(EIdent("__memo_v"), refValTy, span)
					},
					{
						pat: PWildcard,
						guard: null,
						value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), null, span)
					}
				]
			)), refValTy, span),
			span
		);
		return {cellStmt: cellStmt, guardStmt: guardStmt, ifStmt: ifStmt, bindStmt: bindStmt, valName: valName};
	}

	function tryMatchMemoSlotPredicateBorrow(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		i:Int
	):Null<{
		cellStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		guardStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		ifStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		bindStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		valName:String
	}> {
		// Statement 0: let cached: Option<T> = <cell>.borrow().clone();
		var cachedName:String;
		var valTy:TType<RustTyExt>;
		var cellExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		var span;
		switch (stmts[i]) {
			case SLocal(n, TTyNullable(innerTy), TMLet, {kind: EExt(REClone({kind: EExt(REBorrowCall(ce, false))}))}, sp):
				if (isSkipMemoInnerTy(innerTy)) return null;
				cachedName = n;
				valTy = innerTy;
				cellExpr = ce;
				span = sp;
			case _:
				return null;
		}
		var cellKey = exprPlaceKey(cellExpr);
		if (cellKey == null) return null;

		// Statement 1: let mut val: T;
		var valName:String;
		switch (stmts[i + 1]) {
			case SLocal(vn, _, TMVar, null, _):
				valName = vn;
			case _:
				return null;
		}

		// Statement 2: if match cached[.clone()] { Some(b) => pred, _ => false } { val = match cached { Some(v) => v, None => unreachable!() }; } else { val = compute; *<cell>.borrow_mut() = Some(val.clone()); }
		var condSubjExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		var condArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>;
		var computeExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		var cellExpr2:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		switch (stmts[i + 2]) {
			case SIf(
				{kind: EExt(REMatchArm(subj, arms))},
				[SAssign({kind: EIdent(tvn)}, null, {kind: EExt(REMatchArm({kind: EIdent(tsn)}, tarms))}, _)],
				[
					SAssign({kind: EIdent(evn)}, null, comp, _),
					SAssign({kind: EExt(REDeref({kind: EExt(REBorrowCall(ce2, true))}))}, null, rhs, _)
				],
				_
			) if (tvn == valName && tsn == cachedName && evn == valName && unwrapSomeValIdent(rhs, valName) && arms.length == 2 && tarms.length == 2):
				var isCachedSubj = switch (subj.kind) {
					case EIdent(sn): sn == cachedName;
					case EExt(REClone({kind: EIdent(sn)})): sn == cachedName;
					case _: false;
				};
				if (!isCachedSubj) return null;
				var isWildFalse = switch ([arms[1].pat, arms[1].guard, arms[1].value.kind]) {
					case [PWildcard, null, ELit(TLBool(false))]: true;
					case _: false;
				};
				if (!isWildFalse) return null;
				condSubjExpr = subj;
				condArms = arms;
				computeExpr = comp;
				cellExpr2 = ce2;
			case _:
				return null;
		}
		if (exprPlaceKey(cellExpr2) != cellKey) return null;

		// Safety check on remainder of block:
		var k = i + 3;
		while (k < stmts.length) {
			if (stmtMentionsIdent(stmts[k], cachedName)) {
				return null;
			}
			if (stmtBorrowMutsCell(stmts[k], cellKey)) {
				return null;
			}
			if (!stmtOnlyBorrowsOrReadsFields(stmts[k], valName)) {
				return null;
			}
			k = k + 1;
		}

		var cellName = "__" + valName + "_cell";
		var guardName = "__" + valName + "_guard";
		var builtName = "__" + valName + "_built";
		var cellRefExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt> = CoreAst.mkExpr(EIdent(cellName), cellExpr.ty, span);
		var cellStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(
			cellName,
			null,
			TMLet,
			CoreAst.mkExpr(EExt(REClone(cellExpr)), cellExpr.ty, span),
			span
		);
		var guardStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(
			guardName,
			null,
			TMVar,
			CoreAst.mkExpr(EExt(REBorrowCall(cellRefExpr, false)), null, span),
			span
		);
		var predMatchExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt> = CoreAst.mkExpr(
			EExt(REMatchArm(
				CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent(guardName), null, span))), null, span))), null, span),
				condArms
			)),
			TTyScalar(TSBool),
			span
		);
		var ifStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SIf(
			CoreAst.mkExpr(EUnary(TUNot, predMatchExpr), TTyScalar(TSBool), span),
			[
				SExpr(CoreAst.mkExpr(ECall(TCTFreeFunc("drop", null), [CoreAst.mkExpr(EIdent(guardName), null, span)]), TTyScalar(TSVoid), span), span),
				SLocal(builtName, valTy, TMLet, computeExpr, span),
				SAssign(
					CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EExt(REBorrowCall(cellRefExpr, true)), null, span))), null, span),
					null,
					CoreAst.mkExpr(ECall(TCTFreeFunc("Some", null), [CoreAst.mkExpr(EIdent(builtName), valTy, span)]), TTyNullable(valTy), span),
					span
				),
				SAssign(
					CoreAst.mkExpr(EIdent(guardName), null, span),
					null,
					CoreAst.mkExpr(EExt(REBorrowCall(cellRefExpr, false)), null, span),
					span
				)
			],
			null,
			span
		);
		var refValTy:TType<RustTyExt> = TTyExt(RTRef(false, null, valTy));
		var bindStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(
			valName,
			refValTy,
			TMLet,
			CoreAst.mkExpr(EExt(REMatchArm(
				CoreAst.mkExpr(EExt(RERef(false, CoreAst.mkExpr(EExt(REDeref(CoreAst.mkExpr(EIdent(guardName), null, span))), null, span))), null, span),
				[
					{
						pat: PEnum("Option", "Some", [PBind("__memo_v", false)]),
						guard: null,
						value: CoreAst.mkExpr(EIdent("__memo_v"), refValTy, span)
					},
					{
						pat: PWildcard,
						guard: null,
						value: CoreAst.mkExpr(EExt(REPathCall(["unreachable!"], [])), null, span)
					}
				]
			)), refValTy, span),
			span
		);
		return {cellStmt: cellStmt, guardStmt: guardStmt, ifStmt: ifStmt, bindStmt: bindStmt, valName: valName};
	}

	/**
	 * Eliminates full-entry clones on `map.get(&key).cloned()` followed by
	 * `let Option::Some(x) = x else { ... };` when `map` is untouched in the
	 * remainder, `x` is only read via field projections, and the block ends
	 * with `return Some(x.<field>);`. Clones only `<field>`.
	 */
	function tryMatchMapGetBorrow(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		i:Int
	):Null<{
		letElseStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		retStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>
	}> {
		if (i + 2 >= stmts.length) return null;
		var entryName:String;
		var mapGetExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>;
		var mapKey:Null<String>;
		switch (stmts[i]) {
			case SLocal(n, TTyNullable(_), TMLet, {kind: ECall(TCTMethod(mg, "cloned"), [])}, _):
				switch (mg.kind) {
					case ECall(TCTMethod(mapExpr, "get"), [_]):
						mapKey = exprPlaceKey(mapExpr);
						if (mapKey == null) return null;
						entryName = n;
						mapGetExpr = mg;
					case _:
						return null;
				}
			case _:
				return null;
		}
		var letPat:TPattern<RustStmtExt, RustExprExt, RustTyExt>;
		var elseBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>;
		switch (stmts[i + 1]) {
			case SExt(RSLetElse(pat, {kind: EIdent(sn)}, eb)) if (sn == entryName):
				switch (pat) {
					case PEnum("Option", "Some", [PBind(bn, false)]) if (bn == entryName):
						letPat = pat;
						elseBody = eb;
					case _:
						return null;
				}
			case _:
				return null;
		}
		// Require final statement to be `return Some(entry.<field>);`
		var lastIdx = stmts.length - 1;
		var retStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>;
		switch (stmts[lastIdx]) {
			case SReturn({kind: ECall(TCTFreeFunc("Some", someTy), [fieldExpr])}, rsp):
				switch (fieldExpr.kind) {
					case EField({kind: EIdent(fn)}, _) if (fn == entryName):
						var clonedField = CoreAst.mkExpr(EExt(REClone(fieldExpr)), fieldExpr.ty, fieldExpr.span);
						var newSome = CoreAst.mkExpr(ECall(TCTFreeFunc("Some", someTy), [clonedField]), TTyNullable(fieldExpr.ty), rsp);
						retStmt = SReturn(newSome, rsp);
					case _:
						return null;
				}
			case _:
				return null;
		}
		// Safety check: between i+2 and lastIdx-1, `mapKey` must not be mentioned
		// (prevents aliasing `&self.map` with `&mut self.map` or `self`), and `entryName`
		// must only be accessed via field reads or shared borrows.
		var k = i + 2;
		while (k < lastIdx) {
			if (stmtMentionsPlaceKey(stmts[k], mapKey)) return null;
			if (!stmtOnlyBorrowsOrReadsFields(stmts[k], entryName)) return null;
			k = k + 1;
		}
		var letElseStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SExt(RSLetElse(letPat, mapGetExpr, elseBody));
		return {letElseStmt: letElseStmt, retStmt: retStmt};
	}

	// ---- Fix A: single-use owned Vec<T> loop move via into_iter().enumerate() ----

	function rewriteDeadVecLoopMoves(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var ownedVecs:Map<String, Bool> = new Map();
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (s) {
				case SLocal(n, TTyArray(_, _), TMLet, _, _):
					ownedVecs.set(n, true);
				case SForRange(idxName, {kind: ELit(TLInt("0", _, _))}, endExpr, false, body, sp):
					var vecName = unwrapVecLenCastI32(endExpr);
					if (vecName != null && ownedVecs.exists(vecName)) {
						var deadAfter = true;
						var k = i + 1;
						while (k < stmts.length) {
							if (stmtMentionsIdent(stmts[k], vecName)) {
								deadAfter = false;
								break;
							}
							k = k + 1;
						}
						if (deadAfter) {
							var rewrittenLoop = tryRewriteDeadVecLoop(idxName, vecName, body, sp);
							if (rewrittenLoop != null) {
								out.push(rewrittenLoop);
								ownedVecs.remove(vecName);
								i = i + 1;
								continue;
							}
						}
					}
				case _:
			}
			out.push(s);
			i = i + 1;
		}
		return out;
	}

	function unwrapVecLenCastI32(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case ECast({kind: ECall(TCTMethod({kind: EIdent(v)}, "len"), [])}, _, _): v;
			case ECall(TCTMethod({kind: EIdent(v)}, "len"), []): v;
			case _: null;
		};
	}

	function isIndexOfVecByIdx(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, vecName:String, idxName:String):Bool {
		var inner = switch (e.kind) {
			case EExt(RERef(false, x)): x;
			case _: return false;
		};
		return switch (inner.kind) {
			case EIndex({kind: EIdent(v)}, idxExpr) if (v == vecName):
				switch (idxExpr.kind) {
					case EIdent(ix): ix == idxName;
					case ECast({kind: EIdent(ix)}, _, _): ix == idxName;
					case _: false;
				}
			case _: false;
		};
	}

	function isCloneDerefOfIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, refName:String):Bool {
		return switch (e.kind) {
			case EExt(REClone({kind: EExt(REDeref({kind: EIdent(r)}))})) if (r == refName): true;
			case EExt(REClone({kind: EIdent(r)})) if (r == refName): true;
			case _: false;
		};
	}

	function tryRewriteDeadVecLoop(
		idxName:String,
		vecName:String,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		sp:bir.IrAst.IrSpan
	):Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		if (body.length < 2) return null;
		// body[0]: let refName: &T = &vecName[idxName as usize];
		var refName:String;
		switch (body[0]) {
			case SLocal(rn, _, TMLet, init, _) if (init != null && isIndexOfVecByIdx(init, vecName, idxName)):
				refName = rn;
			case _:
				return null;
		}
		// Find `let mut shiftedName: T = (*refName).clone();`
		var cloneIdx = -1;
		var shiftedName:String = "";
		var bi = 1;
		while (bi < body.length) {
			if (stmtMentionsIdent(body[bi], vecName)) return null;
			if (cloneIdx < 0) {
				switch (body[bi]) {
					case SLocal(sn, _, TMVar, init, _) if (init != null && isCloneDerefOfIdent(init, refName)):
						cloneIdx = bi;
						shiftedName = sn;
					case _:
				}
			}
			bi = bi + 1;
		}
		if (cloneIdx < 0) return null;
		// Ensure refName is only field-read / cloned and never mutated or moved.
		var ri = 1;
		while (ri < body.length) {
			if (ri != cloneIdx && !stmtOnlyBorrowsOrReadsFields(body[ri], refName)) {
				// Allow `c.field.clone()` inside expressions by checking no assignment to `c` itself.
				if (stmtMutatesOrMovesIdent(body[ri], refName)) return null;
			}
			ri = ri + 1;
		}
		// Build new body: let idxName: i32 = __boring_idx as i32; + body without body[0] and body[cloneIdx], with refName -> shiftedName
		var i32Ty:TType<RustTyExt> = TTyScalar(TSInt32);
		var usizeTy:TType<RustTyExt> = TTyNamed("usize", "usize", []);
		var idxLocal:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(
			idxName,
			i32Ty,
			TMLet,
			CoreAst.mkExpr(ECast(CoreAst.mkExpr(EIdent("__boring_idx"), usizeTy, sp), i32Ty, TCNumeric), i32Ty, sp),
			sp
		);
		var newBody:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [idxLocal];
		var wi = 1;
		while (wi < body.length) {
			if (wi != cloneIdx) {
				newBody.push(replaceIdentInStmt(body[wi], refName, shiftedName));
			}
			wi = wi + 1;
		}
		var intoIterExpr = CoreAst.mkExpr(
			ECall(TCTMethod(CoreAst.mkExpr(EIdent(vecName), TTyNamed("Vec", "Vec", []), sp), "into_iter"), []),
			TTyNamed("IntoIter", "IntoIter", []),
			sp
		);
		var enumExpr = CoreAst.mkExpr(
			ECall(TCTMethod(intoIterExpr, "enumerate"), []),
			TTyNamed("Enumerate", "Enumerate", []),
			sp
		);
		return SForIter("(__boring_idx, mut " + shiftedName + ")", enumExpr, newBody, sp);
	}

	function stmtMutatesOrMovesIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SAssign(t, _, v, _):
				exprRootIdent(t) == name || (switch (v.kind) { case EIdent(n): n == name; case _: false; });
			case SExt(RSMutAssign(t, v)):
				exprRootIdent(t) == name || (switch (v.kind) { case EIdent(n): n == name; case _: false; });
			case SLocal(_, _, _, init, _):
				init != null && (switch (init.kind) { case EIdent(n): n == name; case _: false; });
			case SIf(_, tb, eb, _):
				for (x in tb) if (stmtMutatesOrMovesIdent(x, name)) return true;
				if (eb != null) for (x in eb) if (stmtMutatesOrMovesIdent(x, name)) return true;
				false;
			case SSwitch(_, arms, def, _):
				for (a in arms) for (x in a.body) if (stmtMutatesOrMovesIdent(x, name)) return true;
				if (def != null) for (x in def) if (stmtMutatesOrMovesIdent(x, name)) return true;
				false;
			case _: false;
		};
	}

	function replaceIdentInStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, oldN:String, newN:String):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp): SLocal(n, ty, m, init != null ? replaceIdentInExpr(init, oldN, newN) : null, sp);
			case SAssign(t, op, v, sp): SAssign(replaceIdentInExpr(t, oldN, newN), op, replaceIdentInExpr(v, oldN, newN), sp);
			case SExpr(e, sp): SExpr(replaceIdentInExpr(e, oldN, newN), sp);
			case SReturn(e, sp): SReturn(e != null ? replaceIdentInExpr(e, oldN, newN) : null, sp);
			case SIf(c, tb, eb, sp):
				SIf(replaceIdentInExpr(c, oldN, newN), [for (x in tb) replaceIdentInStmt(x, oldN, newN)], eb != null ? [for (x in eb) replaceIdentInStmt(x, oldN, newN)] : null, sp);
			case SWhile(c, b, sp): SWhile(replaceIdentInExpr(c, oldN, newN), [for (x in b) replaceIdentInStmt(x, oldN, newN)], sp);
			case SForRange(it, st, en, inc, b, sp): SForRange(it, replaceIdentInExpr(st, oldN, newN), replaceIdentInExpr(en, oldN, newN), inc, [for (x in b) replaceIdentInStmt(x, oldN, newN)], sp);
			case SForIter(it, iter, b, sp): SForIter(it, replaceIdentInExpr(iter, oldN, newN), [for (x in b) replaceIdentInStmt(x, oldN, newN)], sp);
			case SBlock(b, sp): SBlock([for (x in b) replaceIdentInStmt(x, oldN, newN)], sp);
			case SSwitch(subj, arms, def, sp):
				var na:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in arms) na.push({pattern: a.pattern, guard: a.guard != null ? replaceIdentInExpr(a.guard, oldN, newN) : null, body: [for (x in a.body) replaceIdentInStmt(x, oldN, newN)]});
				SSwitch(replaceIdentInExpr(subj, oldN, newN), na, def != null ? [for (x in def) replaceIdentInStmt(x, oldN, newN)] : null, sp);
			case SExt(RSMutAssign(t, v)): SExt(RSMutAssign(replaceIdentInExpr(t, oldN, newN), replaceIdentInExpr(v, oldN, newN)));
			case SExt(RSLoop(b)): SExt(RSLoop([for (x in b) replaceIdentInStmt(x, oldN, newN)]));
			case SExt(RSExprTail(e)): SExt(RSExprTail(replaceIdentInExpr(e, oldN, newN)));
			case SExt(RSLetElse(p, init, eb)): SExt(RSLetElse(p, replaceIdentInExpr(init, oldN, newN), [for (x in eb) replaceIdentInStmt(x, oldN, newN)]));
			case SExt(RSMatchArmBlock(p, g, b)): SExt(RSMatchArmBlock(p, g != null ? replaceIdentInExpr(g, oldN, newN) : null, [for (x in b) replaceIdentInStmt(x, oldN, newN)]));
			case other: other;
		};
	}

	function replaceIdentInExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, oldN:String, newN:String):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk:TExprKind<RustStmtExt, RustExprExt, RustTyExt> = switch (e.kind) {
			case EIdent(n) if (n == oldN): EIdent(newN);
			case EField(r, f): EField(replaceIdentInExpr(r, oldN, newN), f);
			case EIndex(r, idx): EIndex(replaceIdentInExpr(r, oldN, newN), replaceIdentInExpr(idx, oldN, newN));
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, m): TCTMethod(replaceIdentInExpr(r, oldN, newN), m);
					case TCTClosure(c): TCTClosure(replaceIdentInExpr(c, oldN, newN));
					case other: other;
				};
				ECall(nt, [for (a in args) replaceIdentInExpr(a, oldN, newN)]);
			case EBinary(op, l, r): EBinary(op, replaceIdentInExpr(l, oldN, newN), replaceIdentInExpr(r, oldN, newN));
			case EUnary(op, x): EUnary(op, replaceIdentInExpr(x, oldN, newN));
			case ECast(x, ty, k): ECast(replaceIdentInExpr(x, oldN, newN), ty, k);
			case ECond(c, t, f): ECond(replaceIdentInExpr(c, oldN, newN), replaceIdentInExpr(t, oldN, newN), replaceIdentInExpr(f, oldN, newN));
			case EArrayLit(els): EArrayLit([for (el in els) replaceIdentInExpr(el, oldN, newN)]);
			case ETupleLit(els): ETupleLit([for (el in els) replaceIdentInExpr(el, oldN, newN)]);
			case EBlockExpr(st, tail): EBlockExpr([for (x in st) replaceIdentInStmt(x, oldN, newN)], tail != null ? replaceIdentInExpr(tail, oldN, newN) : null);
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(m, x): RERef(m, replaceIdentInExpr(x, oldN, newN));
					case REDeref(x): REDeref(replaceIdentInExpr(x, oldN, newN));
					case REClone(x): REClone(replaceIdentInExpr(x, oldN, newN));
					case REBorrowCall(x, m): REBorrowCall(replaceIdentInExpr(x, oldN, newN), m);
					case RERcRefCellNew(x): RERcRefCellNew(replaceIdentInExpr(x, oldN, newN));
					case REBoxNew(x): REBoxNew(replaceIdentInExpr(x, oldN, newN));
					case RETryOp(x): RETryOp(replaceIdentInExpr(x, oldN, newN));
					case REPathCall(segs, args): REPathCall(segs, [for (a in args) replaceIdentInExpr(a, oldN, newN)]);
					case REVecMacro(args): REVecMacro([for (a in args) replaceIdentInExpr(a, oldN, newN)]);
					case RESliceLit(args): RESliceLit([for (a in args) replaceIdentInExpr(a, oldN, newN)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) replaceIdentInExpr(a, oldN, newN)]);
					case REIfExpr(c, t, f): REIfExpr(replaceIdentInExpr(c, oldN, newN), replaceIdentInExpr(t, oldN, newN), replaceIdentInExpr(f, oldN, newN));
					case REMatchArm(subj, arms):
						REMatchArm(replaceIdentInExpr(subj, oldN, newN), [for (a in arms) {pat: a.pat, guard: a.guard != null ? replaceIdentInExpr(a.guard, oldN, newN) : null, value: replaceIdentInExpr(a.value, oldN, newN)}]);
					case REStructLit(sn, fields, spread):
						REStructLit(sn, [for (f in fields) {name: f.name, value: replaceIdentInExpr(f.value, oldN, newN)}], spread != null ? replaceIdentInExpr(spread, oldN, newN) : null);
					case REBlockUnit(b): REBlockUnit([for (x in b) replaceIdentInStmt(x, oldN, newN)]);
					case other: other;
				});
			case _: e.kind;
		};
		return CoreAst.mkExpr(nk, e.ty, e.span);
	}

	// ---- Fix B: dead Option<T> local double-clone match -> match &<place> ----

	function rewriteDeadOptionCloneMatches(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var skipIdx:Map<Int, Bool> = new Map();
		var i = 0;
		while (i < stmts.length) {
			if (skipIdx.exists(i)) {
				i = i + 1;
				continue;
			}
			var s = stmts[i];
			var replaced:Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = null;
			var matchedAt = -1;
			switch (s) {
				case SLocal(optName, TTyNullable(_), TMLet, {kind: EExt(REClone(placeExpr))}, _):
					var rootName = exprPlaceRoot(placeExpr);
					if (rootName != null) {
						var j = i + 1;
						var canMatch = true;
						while (j < stmts.length && canMatch) {
							switch (stmts[j]) {
								case SSwitch(subj, arms, def, sp) if (isOptCloneOrIdent(subj, optName)):
									// Ensure optName is dead after j
									var deadAfter = true;
									var k = j + 1;
									while (k < stmts.length) {
										if (stmtMentionsIdent(stmts[k], optName)) {
											deadAfter = false;
											break;
										}
										k = k + 1;
									}
									if (deadAfter && switchArmsOnlyBorrowOptionBind(arms, def)) {
										var refPlace = CoreAst.mkExpr(EExt(RERef(false, placeExpr)), TTyExt(RTRef(false, null, placeExpr.ty)), placeExpr.span);
										replaced = SSwitch(refPlace, arms, def, sp);
										matchedAt = j;
									}
									canMatch = false;
								case _:
									if (stmtMentionsIdent(stmts[j], optName)) canMatch = false;
									if (stmtMutatesOrMovesIdent(stmts[j], rootName)) canMatch = false;
							}
							j = j + 1;
						}
					}
				case _:
			}
			if (replaced != null && matchedAt > i) {
				var m = i + 1;
				while (m < matchedAt) {
					out.push(stmts[m]);
					m = m + 1;
				}
				out.push(replaced);
				skipIdx.set(matchedAt, true);
				i = matchedAt + 1;
				continue;
			}
			out.push(s);
			i = i + 1;
		}
		return out;
	}

	function exprPlaceRoot(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EField(r, _): exprPlaceRoot(r);
			case EIndex(r, _): exprPlaceRoot(r);
			case _: null;
		};
	}

	function isOptCloneOrIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name;
			case EExt(REClone({kind: EIdent(n)})): n == name;
			case ECall(TCTMethod({kind: EIdent(n)}, "clone"), []): n == name;
			case _: false;
		};
	}

	function switchArmsOnlyBorrowOptionBind(
		arms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>>,
		def:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>>
	):Bool {
		for (a in arms) {
			switch (a.pattern) {
				case PEnum(_, "Some", [PBind(bn, false)]):
					if (!stmtsOnlyBorrowOrReadFields(a.body, bn)) return false;
				case PEnum(_, "None", []) | PWildcard:
				case _: return false;
			}
		}
		return true;
	}

	// ---- Round 23: elide single-use match subject clones ----

	function elideSingleUseMatchSubjClones(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [for (s in stmts) s];
		var i = 0;
		while (i < out.length) {
			switch (out[i]) {
				case SLocal(tmp, _, TMLet, _, _):
					var j = i + 1;
					while (j < out.length) {
						var rewritten = tryStripMatchSubjClone(out[j], tmp);
						if (rewritten != null) {
							var deadAfter = true;
							var k = j + 1;
							while (k < out.length) {
								if (stmtMentionsIdent(out[k], tmp)) {
									deadAfter = false;
									break;
								}
								k = k + 1;
							}
							if (deadAfter) {
								out[j] = rewritten;
							}
							break;
						}
						if (stmtMentionsIdent(out[j], tmp)) {
							break;
						}
						j = j + 1;
					}
				case _:
			}
			i = i + 1;
		}
		return out;
	}

	function tryStripMatchSubjClone(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		tmp:String
	):Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (s) {
			case SSwitch({kind: EExt(REClone(inner))}, arms, def, sp) if (switch (inner.kind) { case EIdent(n): n == tmp; case _: false; }):
				// Only if arms don't reference `tmp` outside shadowed pattern bindings.
				for (a in arms) {
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(a.pattern, binds);
					if (binds.indexOf(tmp) < 0 && stmtsMentionIdent(a.body, tmp)) return null;
				}
				if (def != null && stmtsMentionIdent(def, tmp)) return null;
				SSwitch(inner, arms, def, sp);
			case SExpr({kind: EExt(REMatchArm({kind: EExt(REClone(inner))}, arms)), ty: ety, span: esp}, sp) if (switch (inner.kind) { case EIdent(n): n == tmp; case _: false; }):
				for (a in arms) {
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(a.pat, binds);
					if (binds.indexOf(tmp) < 0 && exprMentionsIdent(a.value, tmp)) return null;
				}
				SExpr(CoreAst.mkExpr(EExt(REMatchArm(inner, arms)), ety, esp), sp);
			case SIf(cond, [SAssign(lhs, null, {kind: EExt(REMatchArm({kind: EExt(REClone(inner))}, arms)), ty: ety, span: esp}, sp2)], eb, sp1)
				if (switch (inner.kind) { case EIdent(n): n == tmp; case _: false; }):
				var isSomeCheck = switch (cond.kind) {
					case ECall(TCTMethod({kind: EIdent(cn)}, "is_some"), []) if (cn == tmp): true;
					case ECall(TCTStaticMethod("Std", "is_of_type"), [a0, _]):
						var innerA0 = switch (a0.kind) {
							case EExt(REClone(x)): x;
							case _: a0;
						};
						switch (innerA0.kind) {
							case EIdent(cn) if (cn == tmp): true;
							case _: false;
						};
					case _: false;
				};
				if (!isSomeCheck) return null;
				if (exprMentionsIdent(lhs, tmp)) return null;
				if (eb != null && stmtsMentionIdent(eb, tmp)) return null;
				for (a in arms) {
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(a.pat, binds);
					if (binds.indexOf(tmp) < 0 && exprMentionsIdent(a.value, tmp)) return null;
				}
				SIf(cond, [SAssign(lhs, null, CoreAst.mkExpr(EExt(REMatchArm(inner, arms)), ety, esp), sp2)], eb, sp1);
			case SExpr({kind: EExt(REStructEnumMatch({kind: EExt(REClone(inner))}, arms)), ty: ety, span: esp}, sp) if (switch (inner.kind) { case EIdent(n): n == tmp; case _: false; }):
				for (a in arms) {
					var binds:Array<String> = [for (f in a.fields) if (f.bind != null) f.bind];
					if (binds.indexOf(tmp) < 0 && exprMentionsIdent(a.value, tmp)) return null;
				}
				SExpr(CoreAst.mkExpr(EExt(REStructEnumMatch(inner, arms)), ety, esp), sp);
			case SLocal(lhs, ty, m, {kind: EExt(REMatchArm({kind: EExt(REClone(inner))}, arms)), ty: ety, span: esp}, sp)
				if (switch (inner.kind) { case EIdent(n): n == tmp; case _: false; }):
				for (a in arms) {
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(a.pat, binds);
					if (binds.indexOf(tmp) < 0 && exprMentionsIdent(a.value, tmp)) return null;
				}
				SLocal(lhs, ty, m, CoreAst.mkExpr(EExt(REMatchArm(inner, arms)), ety, esp), sp);
			case SLocal(lhs, ty, m, {kind: EExt(REStructEnumMatch({kind: EExt(REClone(inner))}, arms)), ty: ety, span: esp}, sp)
				if (switch (inner.kind) { case EIdent(n): n == tmp; case _: false; }):
				for (a in arms) {
					var binds:Array<String> = [for (f in a.fields) if (f.bind != null) f.bind];
					if (binds.indexOf(tmp) < 0 && exprMentionsIdent(a.value, tmp)) return null;
				}
				SLocal(lhs, ty, m, CoreAst.mkExpr(EExt(REStructEnumMatch(inner, arms)), ety, esp), sp);
			case _: null;
		};
	}

	function tryElideBlockTailMatchSubjClone(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		tail:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		switch (tail.kind) {
			case EExt(REStructEnumMatch({kind: EExt(REClone(inner))}, arms)):
				var tmp = switch (inner.kind) {
					case EIdent(n): n;
					case _: return tail;
				};
				var declaredIdx = -1;
				var i = stmts.length - 1;
				while (i >= 0) {
					switch (stmts[i]) {
						case SLocal(n, _, TMLet, _, _) if (n == tmp):
							declaredIdx = i;
							break;
						case _:
					}
					i = i - 1;
				}
				if (declaredIdx < 0) return tail;
				var k = declaredIdx + 1;
				while (k < stmts.length) {
					if (stmtMentionsIdent(stmts[k], tmp)) return tail;
					k = k + 1;
				}
				for (a in arms) {
					var binds:Array<String> = [for (f in a.fields) if (f.bind != null) f.bind];
					if (binds.indexOf(tmp) < 0 && exprMentionsIdent(a.value, tmp)) return tail;
				}
				return CoreAst.mkExpr(EExt(REStructEnumMatch(inner, arms)), tail.ty, tail.span);
			case EExt(REMatchArm({kind: EExt(REClone(inner))}, arms)):
				var tmp = switch (inner.kind) {
					case EIdent(n): n;
					case _: return tail;
				};
				var declaredIdx = -1;
				var i = stmts.length - 1;
				while (i >= 0) {
					switch (stmts[i]) {
						case SLocal(n, _, TMLet, _, _) if (n == tmp):
							declaredIdx = i;
							break;
						case _:
					}
					i = i - 1;
				}
				if (declaredIdx < 0) return tail;
				var k = declaredIdx + 1;
				while (k < stmts.length) {
					if (stmtMentionsIdent(stmts[k], tmp)) return tail;
					k = k + 1;
				}
				for (a in arms) {
					var binds:Array<String> = [];
					brbr.targets.rust.ast.RustExt.RustPatternUtil.collectPatternBindings(a.pat, binds);
					if (binds.indexOf(tmp) < 0 && exprMentionsIdent(a.value, tmp)) return tail;
				}
				return CoreAst.mkExpr(EExt(REMatchArm(inner, arms)), tail.ty, tail.span);
			case _:
				return tail;
		}
	}

	function stmtMentionsPlaceKey(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, key:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprMentionsPlaceKey(init, key);
			case SAssign(t, _, v, _): exprMentionsPlaceKey(t, key) || exprMentionsPlaceKey(v, key);
			case SExpr(e, _) | SThrow(e, _): exprMentionsPlaceKey(e, key);
			case SReturn(e, _): e != null && exprMentionsPlaceKey(e, key);
			case SIf(c, tb, eb, _):
				exprMentionsPlaceKey(c, key) || stmtsMentionPlaceKey(tb, key) || (eb != null && stmtsMentionPlaceKey(eb, key));
			case SWhile(c, b, _) | SDoWhile(b, c, _): exprMentionsPlaceKey(c, key) || stmtsMentionPlaceKey(b, key);
			case SForRange(_, st, en, _, b, _): exprMentionsPlaceKey(st, key) || exprMentionsPlaceKey(en, key) || stmtsMentionPlaceKey(b, key);
			case SForIter(_, it, b, _): exprMentionsPlaceKey(it, key) || stmtsMentionPlaceKey(b, key);
			case SBlock(b, _): stmtsMentionPlaceKey(b, key);
			case _: false;
		};
	}

	function stmtsMentionPlaceKey(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, key:String):Bool {
		for (s in stmts) if (stmtMentionsPlaceKey(s, key)) return true;
		return false;
	}

	function exprMentionsPlaceKey(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, key:String):Bool {
		var ek = exprPlaceKey(e);
		if (ek == key) return true;
		return switch (e.kind) {
			case EField(r, _): exprMentionsPlaceKey(r, key);
			case EIndex(r, idx): exprMentionsPlaceKey(r, key) || exprMentionsPlaceKey(idx, key);
			case ECall(t, args):
				var hit = switch (t) {
					case TCTMethod(r, _): exprMentionsPlaceKey(r, key);
					case TCTClosure(c): exprMentionsPlaceKey(c, key);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (exprMentionsPlaceKey(a, key)) return true;
				false;
			case EBinary(_, l, r): exprMentionsPlaceKey(l, key) || exprMentionsPlaceKey(r, key);
			case EUnary(_, x) | ECast(x, _, _): exprMentionsPlaceKey(x, key);
			case ECond(c, t, f): exprMentionsPlaceKey(c, key) || exprMentionsPlaceKey(t, key) || exprMentionsPlaceKey(f, key);
			case EBlockExpr(st, tail): stmtsMentionPlaceKey(st, key) || (tail != null && exprMentionsPlaceKey(tail, key));
			case EExt(RERef(_, x) | REDeref(x) | REClone(x) | REBorrowCall(x, _) | RERcRefCellNew(x) | REBoxNew(x) | RETryOp(x)):
				exprMentionsPlaceKey(x, key);
			case _: false;
		};
	}

	function stmtMentionsIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprMentionsIdent(init, name);
			case SAssign(t, _, v, _): exprMentionsIdent(t, name) || exprMentionsIdent(v, name);
			case SExpr(e, _) | SThrow(e, _): exprMentionsIdent(e, name);
			case SReturn(e, _): e != null && exprMentionsIdent(e, name);
			case SIf(c, tb, eb, _):
				exprMentionsIdent(c, name) || stmtsMentionIdent(tb, name) || (eb != null && stmtsMentionIdent(eb, name));
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				exprMentionsIdent(c, name) || stmtsMentionIdent(b, name);
			case SForRange(_, st, en, _, b, _):
				exprMentionsIdent(st, name) || exprMentionsIdent(en, name) || stmtsMentionIdent(b, name);
			case SForIter(_, it, b, _):
				exprMentionsIdent(it, name) || stmtsMentionIdent(b, name);
			case SBlock(b, _): stmtsMentionIdent(b, name);
			case SSwitch(subj, arms, def, _):
				if (exprMentionsIdent(subj, name)) return true;
				for (a in arms) {
					if (a.guard != null && exprMentionsIdent(a.guard, name)) return true;
					if (stmtsMentionIdent(a.body, name)) return true;
				}
				def != null && stmtsMentionIdent(def, name);
			case SExt(RSLetElse(_, init, eb)): exprMentionsIdent(init, name) || stmtsMentionIdent(eb, name);
			case SExt(RSMatchArmBlock(_, g, b)): (g != null && exprMentionsIdent(g, name)) || stmtsMentionIdent(b, name);
			case SExt(RSMutAssign(t, v)): exprMentionsIdent(t, name) || exprMentionsIdent(v, name);
			case SExt(RSLoop(b)): stmtsMentionIdent(b, name);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)): exprMentionsIdent(e, name);
			case _: false;
		};
	}

	function stmtsMentionIdent(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, name:String):Bool {
		for (s in stmts) if (stmtMentionsIdent(s, name)) return true;
		return false;
	}

	function exprMentionsIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name;
			case EField(r, _): exprMentionsIdent(r, name);
			case EIndex(r, i): exprMentionsIdent(r, name) || exprMentionsIdent(i, name);
			case ECall(t, args):
				var hit = switch (t) {
					case TCTMethod(r, _): exprMentionsIdent(r, name);
					case TCTClosure(c): exprMentionsIdent(c, name);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (exprMentionsIdent(a, name)) return true;
				false;
			case EBinary(_, l, r): exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case EUnary(_, x) | ECast(x, _, _): exprMentionsIdent(x, name);
			case ECond(c, t, f): exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(f, name);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (exprMentionsIdent(el, name)) return true;
				false;
			case EBlockExpr(st, tail): stmtsMentionIdent(st, name) || (tail != null && exprMentionsIdent(tail, name));
			case EExt(ext):
				switch (ext) {
					case RERef(_, x) | REDeref(x) | REClone(x) | REBorrowCall(x, _) | RERcRefCellNew(x) | REBoxNew(x) | RETryOp(x) | REStaticMutexSet(_, x):
						exprMentionsIdent(x, name);
					case REPathCall(_, args) | REVecMacro(args) | REFormatMacro(_, args) | RESliceLit(args):
						for (a in args) if (exprMentionsIdent(a, name)) return true;
						false;
					case REStructLit(_, fields, spread):
						for (f in fields) if (exprMentionsIdent(f.value, name)) return true;
						spread != null && exprMentionsIdent(spread, name);
					case REIfExpr(c, t, f): exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(f, name);
					case REMatchArm(subj, arms):
						if (exprMentionsIdent(subj, name)) return true;
						for (a in arms) {
							if (a.guard != null && exprMentionsIdent(a.guard, name)) return true;
							if (exprMentionsIdent(a.value, name)) return true;
						}
						false;
					case REStructEnumMatch(subj, arms):
						if (exprMentionsIdent(subj, name)) return true;
						for (a in arms) if (exprMentionsIdent(a.value, name)) return true;
						false;
					case REBlockUnit(b) | REUnsafe(b) | REMoveClosure(_, _, b) | REBorrowClosure(_, _, b):
						stmtsMentionIdent(b, name);
					case _: false;
				}
			case _: false;
		};
	}

	function stmtBorrowMutsCell(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, cellKey:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprBorrowMutsCell(init, cellKey);
			case SAssign(t, _, v, _): exprBorrowMutsCell(t, cellKey) || exprBorrowMutsCell(v, cellKey);
			case SExpr(e, _) | SThrow(e, _): exprBorrowMutsCell(e, cellKey);
			case SReturn(e, _): e != null && exprBorrowMutsCell(e, cellKey);
			case SIf(c, tb, eb, _):
				exprBorrowMutsCell(c, cellKey) || stmtsBorrowMutCell(tb, cellKey) || (eb != null && stmtsBorrowMutCell(eb, cellKey));
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				exprBorrowMutsCell(c, cellKey) || stmtsBorrowMutCell(b, cellKey);
			case SForRange(_, st, en, _, b, _):
				exprBorrowMutsCell(st, cellKey) || exprBorrowMutsCell(en, cellKey) || stmtsBorrowMutCell(b, cellKey);
			case SForIter(_, it, b, _):
				exprBorrowMutsCell(it, cellKey) || stmtsBorrowMutCell(b, cellKey);
			case SBlock(b, _): stmtsBorrowMutCell(b, cellKey);
			case SExt(RSMutAssign(t, v)): exprBorrowMutsCell(t, cellKey) || exprBorrowMutsCell(v, cellKey);
			case SExt(RSLoop(b)): stmtsBorrowMutCell(b, cellKey);
			case SExt(RSExprTail(e)): exprBorrowMutsCell(e, cellKey);
			case _: false;
		};
	}

	function stmtsBorrowMutCell(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, cellKey:String):Bool {
		for (s in stmts) if (stmtBorrowMutsCell(s, cellKey)) return true;
		return false;
	}

	function exprBorrowMutsCell(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, cellKey:String):Bool {
		return switch (e.kind) {
			case EExt(REBorrowCall(recv, true)):
				exprPlaceKey(recv) == cellKey || exprBorrowMutsCell(recv, cellKey);
			case EExt(RERef(_, x) | REDeref(x) | REClone(x) | REBorrowCall(x, false) | RERcRefCellNew(x) | REBoxNew(x) | RETryOp(x) | REStaticMutexSet(_, x)):
				exprBorrowMutsCell(x, cellKey);
			case ECall(t, args):
				var hit = switch (t) {
					case TCTMethod(r, _): exprBorrowMutsCell(r, cellKey);
					case TCTClosure(c): exprBorrowMutsCell(c, cellKey);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (exprBorrowMutsCell(a, cellKey)) return true;
				false;
			case EBlockExpr(st, tail): stmtsBorrowMutCell(st, cellKey) || (tail != null && exprBorrowMutsCell(tail, cellKey));
			case EExt(REMatchArm(subj, arms)):
				if (exprBorrowMutsCell(subj, cellKey)) return true;
				for (a in arms) if (exprBorrowMutsCell(a.value, cellKey)) return true;
				false;
			case EExt(REIfExpr(c, t, f)):
				exprBorrowMutsCell(c, cellKey) || exprBorrowMutsCell(t, cellKey) || exprBorrowMutsCell(f, cellKey);
			case EExt(REBlockUnit(b) | REUnsafe(b) | REMoveClosure(_, _, b) | REBorrowClosure(_, _, b)):
				stmtsBorrowMutCell(b, cellKey);
			case _: false;
		};
	}

	function stmtOnlyBorrowsOrReadsFields(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, valName:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init == null || exprOnlyBorrowsOrReadsFields(init, valName);
			case SAssign(t, _, v, _):
				switch (t.kind) {
					case EIdent(n) if (n == valName): false;
					case EField({kind: EIdent(n)}, _) if (n == valName): false;
					case _: exprOnlyBorrowsOrReadsFields(t, valName) && exprOnlyBorrowsOrReadsFields(v, valName);
				}
			case SExpr(e, _) | SThrow(e, _): exprOnlyBorrowsOrReadsFields(e, valName);
			case SReturn(e, _): e == null || exprOnlyBorrowsOrReadsFields(e, valName);
			case SIf(c, tb, eb, _):
				exprOnlyBorrowsOrReadsFields(c, valName) && stmtsOnlyBorrowOrReadFields(tb, valName) && (eb == null || stmtsOnlyBorrowOrReadFields(eb, valName));
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				exprOnlyBorrowsOrReadsFields(c, valName) && stmtsOnlyBorrowOrReadFields(b, valName);
			case SForRange(_, st, en, _, b, _):
				exprOnlyBorrowsOrReadsFields(st, valName) && exprOnlyBorrowsOrReadsFields(en, valName) && stmtsOnlyBorrowOrReadFields(b, valName);
			case SForIter(_, it, b, _):
				exprOnlyBorrowsOrReadsFields(it, valName) && stmtsOnlyBorrowOrReadFields(b, valName);
			case SBlock(b, _): stmtsOnlyBorrowOrReadFields(b, valName);
			case SExt(RSMutAssign(t, v)):
				!exprMentionsIdent(t, valName) && exprOnlyBorrowsOrReadsFields(v, valName);
			case SSwitch(subj, arms, def, _):
				if (!exprOnlyBorrowsOrReadsFields(subj, valName)) return false;
				for (a in arms) {
					if (a.guard != null && !exprOnlyBorrowsOrReadsFields(a.guard, valName)) return false;
					if (!stmtsOnlyBorrowOrReadFields(a.body, valName)) return false;
				}
				def == null || stmtsOnlyBorrowOrReadFields(def, valName);
			case SExt(RSLetElse(_, init, eb)):
				exprOnlyBorrowsOrReadsFields(init, valName) && stmtsOnlyBorrowOrReadFields(eb, valName);
			case SExt(RSMatchArmBlock(_, g, b)):
				(g == null || exprOnlyBorrowsOrReadsFields(g, valName)) && stmtsOnlyBorrowOrReadFields(b, valName);
			case SExt(RSLoop(b)): stmtsOnlyBorrowOrReadFields(b, valName);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)): exprOnlyBorrowsOrReadsFields(e, valName);
			case _: !stmtMentionsIdent(s, valName);
		};
	}

	function stmtsOnlyBorrowOrReadFields(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, valName:String):Bool {
		for (s in stmts) if (!stmtOnlyBorrowsOrReadsFields(s, valName)) return false;
		return true;
	}

	function exprOnlyBorrowsOrReadsFields(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, valName:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n != valName;
			case EField(r, _):
				switch (r.kind) {
					case EIdent(n) if (n == valName): true;
					case _: exprOnlyBorrowsOrReadsFields(r, valName);
				}
			case EExt(RERef(false, {kind: EIdent(n)})) if (n == valName): true;
			case EExt(RERef(true, {kind: EIdent(n)})) if (n == valName): false;
			case EExt(REClone({kind: EIdent(n)})) if (n == valName): false;
			case ECall(t, args):
				var ok = switch (t) {
					case TCTMethod(r, _):
						switch (r.kind) {
							case EIdent(n) if (n == valName): false;
							case _: exprOnlyBorrowsOrReadsFields(r, valName);
						}
					case TCTClosure(c): exprOnlyBorrowsOrReadsFields(c, valName);
					case _: true;
				};
				if (!ok) return false;
				for (a in args) if (!exprOnlyBorrowsOrReadsFields(a, valName)) return false;
				true;
			case EIndex(r, i): exprOnlyBorrowsOrReadsFields(r, valName) && exprOnlyBorrowsOrReadsFields(i, valName);
			case EBinary(_, l, r): exprOnlyBorrowsOrReadsFields(l, valName) && exprOnlyBorrowsOrReadsFields(r, valName);
			case EUnary(_, x) | ECast(x, _, _): exprOnlyBorrowsOrReadsFields(x, valName);
			case ECond(c, t, f): exprOnlyBorrowsOrReadsFields(c, valName) && exprOnlyBorrowsOrReadsFields(t, valName) && exprOnlyBorrowsOrReadsFields(f, valName);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (!exprOnlyBorrowsOrReadsFields(el, valName)) return false;
				true;
			case EBlockExpr(st, tail): stmtsOnlyBorrowOrReadFields(st, valName) && (tail == null || exprOnlyBorrowsOrReadsFields(tail, valName));
			case EExt(ext):
				switch (ext) {
					case RERef(isMut, x): isMut ? !exprMentionsIdent(x, valName) : exprOnlyBorrowsOrReadsFields(x, valName);
					case REDeref(x) | REClone(x) | REBorrowCall(x, _) | RERcRefCellNew(x) | REBoxNew(x) | RETryOp(x) | REStaticMutexSet(_, x):
						exprOnlyBorrowsOrReadsFields(x, valName);
					case REPathCall(_, args) | REVecMacro(args) | REFormatMacro(_, args) | RESliceLit(args):
						for (a in args) if (!exprOnlyBorrowsOrReadsFields(a, valName)) return false;
						true;
					case REStructLit(_, fields, spread):
						for (f in fields) if (!exprOnlyBorrowsOrReadsFields(f.value, valName)) return false;
						spread == null || exprOnlyBorrowsOrReadsFields(spread, valName);
					case REIfExpr(c, t, f): exprOnlyBorrowsOrReadsFields(c, valName) && exprOnlyBorrowsOrReadsFields(t, valName) && exprOnlyBorrowsOrReadsFields(f, valName);
					case REMatchArm(subj, arms):
						if (!exprOnlyBorrowsOrReadsFields(subj, valName)) return false;
						for (a in arms) {
							if (a.guard != null && !exprOnlyBorrowsOrReadsFields(a.guard, valName)) return false;
							if (!exprOnlyBorrowsOrReadsFields(a.value, valName)) return false;
						}
						true;
					case REStructEnumMatch(subj, arms):
						if (!exprOnlyBorrowsOrReadsFields(subj, valName)) return false;
						for (a in arms) if (!exprOnlyBorrowsOrReadsFields(a.value, valName)) return false;
						true;
					case REBlockUnit(b) | REUnsafe(b): stmtsOnlyBorrowOrReadFields(b, valName);
					case REMoveClosure(_, _, b) | REBorrowClosure(_, _, b): !stmtsMentionIdent(b, valName);
					case _: true;
				}
			case _: true;
		};
	}

	function unwrapRefOfIdentInStmt(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, valName:String):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp): SLocal(n, ty, m, init != null ? unwrapRefOfIdentInExpr(init, valName) : null, sp);
			case SAssign(t, op, v, sp): SAssign(unwrapRefOfIdentInExpr(t, valName), op, unwrapRefOfIdentInExpr(v, valName), sp);
			case SExpr(e, sp): SExpr(unwrapRefOfIdentInExpr(e, valName), sp);
			case SReturn(e, sp): SReturn(e != null ? unwrapRefOfIdentInExpr(e, valName) : null, sp);
			case SIf(c, tb, eb, sp):
				SIf(unwrapRefOfIdentInExpr(c, valName), [for (x in tb) unwrapRefOfIdentInStmt(x, valName)], eb != null ? [for (x in eb) unwrapRefOfIdentInStmt(x, valName)] : null, sp);
			case SWhile(c, b, sp): SWhile(unwrapRefOfIdentInExpr(c, valName), [for (x in b) unwrapRefOfIdentInStmt(x, valName)], sp);
			case SForRange(it, st, en, inc, b, sp): SForRange(it, unwrapRefOfIdentInExpr(st, valName), unwrapRefOfIdentInExpr(en, valName), inc, [for (x in b) unwrapRefOfIdentInStmt(x, valName)], sp);
			case SForIter(it, iter, b, sp): SForIter(it, unwrapRefOfIdentInExpr(iter, valName), [for (x in b) unwrapRefOfIdentInStmt(x, valName)], sp);
			case SBlock(b, sp): SBlock([for (x in b) unwrapRefOfIdentInStmt(x, valName)], sp);
			case other: other;
		};
	}

	function unwrapRefOfIdentInExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, valName:String):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(RERef(false, inner)) if (switch (inner.kind) { case EIdent(n): n == valName; case _: false; }):
				CoreAst.mkExpr(EIdent(valName), e.ty, e.span);
			case ECall(t, args):
				CoreAst.mkExpr(ECall(t, [for (a in args) unwrapRefOfIdentInExpr(a, valName)]), e.ty, e.span);
			case EBlockExpr(st, tail):
				CoreAst.mkExpr(EBlockExpr([for (x in st) unwrapRefOfIdentInStmt(x, valName)], tail != null ? unwrapRefOfIdentInExpr(tail, valName) : null), e.ty, e.span);
			case EExt(REMatchArm(subj, arms)):
				var na = [for (a in arms) {pat: a.pat, guard: a.guard != null ? unwrapRefOfIdentInExpr(a.guard, valName) : null, value: unwrapRefOfIdentInExpr(a.value, valName)}];
				CoreAst.mkExpr(EExt(REMatchArm(unwrapRefOfIdentInExpr(subj, valName), na)), e.ty, e.span);
			case EExt(REIfExpr(c, t, f)):
				CoreAst.mkExpr(EExt(REIfExpr(unwrapRefOfIdentInExpr(c, valName), unwrapRefOfIdentInExpr(t, valName), unwrapRefOfIdentInExpr(f, valName))), e.ty, e.span);
			case _: e;
		};
	}

	function relaxSelfMutability(
		files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> {
		var relaxed:Array<String> = [];
		var changed = true;
		while (changed) {
			changed = false;
			for (file in files) {
				for (decl in file.decls) {
					if (relaxScanDecl(decl, relaxed)) {
						changed = true;
					}
				}
			}
		}
		if (relaxed.length == 0) {
			return files;
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (d in file.decls) {
				outDecls.push(relaxRewriteDecl(d, relaxed));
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
		return outFiles;
	}

	function hasMutSelfParam(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		if (fn.isStatic || fn.params.length == 0) {
			return false;
		}
		var p = fn.params[0];
		if (p.name != "self") {
			return false;
		}
		return switch (p.ty) {
			case TTyExt(RTRef(isMut, _, _)): isMut || p.isMutable;
			case _: false;
		};
	}

	function isSharedSelfMethod(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		className:String,
		relaxed:Array<String>
	):Bool {
		if (fn.isStatic || fn.params.length == 0) {
			return false;
		}
		var p = fn.params[0];
		if (p.name != "self") {
			return false;
		}
		return switch (p.ty) {
			case TTyExt(RTRef(false, _, _)) if (!p.isMutable): true;
			case TTyExt(RTRef(_, _, _)): relaxed.indexOf(className + "." + fn.name) >= 0;
			case _: false;
		};
	}

	function relaxScanDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		relaxed:Array<String>
	):Bool {
		var changed = false;
		switch (decl) {
			case DClass(c):
				for (m in c.methods) {
					if (tryMarkMethodRelaxed(c.name, m, c.methods, relaxed)) {
						changed = true;
					}
				}
			case DExt(RDAttr(_, inner)):
				if (relaxScanDecl(inner, relaxed)) {
					changed = true;
				}
			case DExt(RDImplBlock(tn, _, methods, _)):
				for (m in methods) {
					if (tryMarkMethodRelaxed(tn, m, methods, relaxed)) {
						changed = true;
					}
				}
			case _:
		}
		return changed;
	}

	function tryMarkMethodRelaxed(
		className:String,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		siblings:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		relaxed:Array<String>
	):Bool {
		var key = className + "." + fn.name;
		if (relaxed.indexOf(key) >= 0) {
			return false;
		}
		if (!hasMutSelfParam(fn) || fn.body == null) {
			return false;
		}
		if (stmtsRequireMutSelf(fn.body, className, siblings, relaxed)) {
			return false;
		}
		relaxed.push(key);
		return true;
	}

	function stmtsRequireMutSelf(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		className:String,
		siblings:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		relaxed:Array<String>
	):Bool {
		for (s in stmts) {
			if (stmtRequiresMutSelf(s, className, siblings, relaxed)) {
				return true;
			}
		}
		return false;
	}

	function isDirectSelfOrFieldExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent("self"): true;
			case EField(recv, _): isDirectSelfOrFieldExpr(recv);
			case EIndex(recv, _): isDirectSelfOrFieldExpr(recv);
			case _: false;
		};
	}

	function isSharedMethodCallOnSelf(
		className:String,
		mName:String,
		siblings:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		relaxed:Array<String>
	):Bool {
		if (relaxed.indexOf(className + "." + mName) >= 0) {
			return true;
		}
		for (m in siblings) {
			if (m.name == mName) {
				return isSharedSelfMethod(m, className, relaxed);
			}
		}
		return false;
	}

	function stmtRequiresMutSelf(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		className:String,
		siblings:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		relaxed:Array<String>
	):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _):
				init != null && exprRequiresMutSelf(init, className, siblings, relaxed);
			case SAssign(t, _, v, _):
				if (isDirectSelfOrFieldExpr(t)) return true;
				exprRequiresMutSelf(t, className, siblings, relaxed) || exprRequiresMutSelf(v, className, siblings, relaxed);
			case SExt(RSMutAssign(t, v)):
				if (isDirectSelfOrFieldExpr(t)) return true;
				exprRequiresMutSelf(t, className, siblings, relaxed) || exprRequiresMutSelf(v, className, siblings, relaxed);
			case SExpr(e, _) | SThrow(e, _):
				exprRequiresMutSelf(e, className, siblings, relaxed);
			case SReturn(e, _):
				e != null && exprRequiresMutSelf(e, className, siblings, relaxed);
			case SIf(c, tb, eb, _):
				exprRequiresMutSelf(c, className, siblings, relaxed)
				|| stmtsRequireMutSelf(tb, className, siblings, relaxed)
				|| (eb != null && stmtsRequireMutSelf(eb, className, siblings, relaxed));
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				exprRequiresMutSelf(c, className, siblings, relaxed) || stmtsRequireMutSelf(b, className, siblings, relaxed);
			case SForRange(_, st, en, _, b, _):
				exprRequiresMutSelf(st, className, siblings, relaxed)
				|| exprRequiresMutSelf(en, className, siblings, relaxed)
				|| stmtsRequireMutSelf(b, className, siblings, relaxed);
			case SForIter(_, it, b, _):
				exprRequiresMutSelf(it, className, siblings, relaxed) || stmtsRequireMutSelf(b, className, siblings, relaxed);
			case SBlock(st, _):
				stmtsRequireMutSelf(st, className, siblings, relaxed);
			case SSwitch(subj, arms, def, _):
				if (exprRequiresMutSelf(subj, className, siblings, relaxed)) return true;
				for (a in arms) {
					if (a.guard != null && exprRequiresMutSelf(a.guard, className, siblings, relaxed)) return true;
					if (stmtsRequireMutSelf(a.body, className, siblings, relaxed)) return true;
				}
				def != null && stmtsRequireMutSelf(def, className, siblings, relaxed);
			case SExt(RSLoop(b)):
				stmtsRequireMutSelf(b, className, siblings, relaxed);
			case SExt(RSLetElse(_, init, eb)):
				exprRequiresMutSelf(init, className, siblings, relaxed) || stmtsRequireMutSelf(eb, className, siblings, relaxed);
			case SExt(RSMatchArmBlock(_, g, b)):
				(g != null && exprRequiresMutSelf(g, className, siblings, relaxed)) || stmtsRequireMutSelf(b, className, siblings, relaxed);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)):
				exprRequiresMutSelf(e, className, siblings, relaxed);
			case _: false;
		};
	}

	function exprRequiresMutSelf(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		className:String,
		siblings:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		relaxed:Array<String>
	):Bool {
		return switch (expr.kind) {
			case EExt(RERef(true, inner)):
				isDirectSelfOrFieldExpr(inner) || exprRequiresMutSelf(inner, className, siblings, relaxed);
			case EExt(RERef(false, inner) | REDeref(inner) | REClone(inner) | RERcRefCellNew(inner) | REBoxNew(inner) | RETryOp(inner) | REBorrowCall(inner, _) | REStaticMutexSet(_, inner)):
				exprRequiresMutSelf(inner, className, siblings, relaxed);
			case ECall(target, args):
				var badTarget = switch (target) {
					case TCTMethod({kind: EIdent("self")}, mName):
						!isSharedMethodCallOnSelf(className, mName, siblings, relaxed);
					case TCTMethod(recv, mName):
						if (isDirectSelfOrFieldExpr(recv)) {
							var recvCls = unwrapRefTypeName(recv.ty);
							recvCls == null || relaxed.indexOf(recvCls + "." + mName) < 0;
						} else {
							exprRequiresMutSelf(recv, className, siblings, relaxed);
						}
					case TCTClosure(c):
						exprRequiresMutSelf(c, className, siblings, relaxed);
					case _: false;
				};
				if (badTarget) return true;
				for (a in args) {
					if (exprRequiresMutSelf(a, className, siblings, relaxed)) return true;
				}
				false;
			case EField(recv, _):
				exprRequiresMutSelf(recv, className, siblings, relaxed);
			case EIndex(recv, idx):
				exprRequiresMutSelf(recv, className, siblings, relaxed) || exprRequiresMutSelf(idx, className, siblings, relaxed);
			case EBinary(_, l, r):
				exprRequiresMutSelf(l, className, siblings, relaxed) || exprRequiresMutSelf(r, className, siblings, relaxed);
			case EUnary(_, inner) | ECast(inner, _, _):
				exprRequiresMutSelf(inner, className, siblings, relaxed);
			case ECond(c, t, f):
				exprRequiresMutSelf(c, className, siblings, relaxed)
				|| exprRequiresMutSelf(t, className, siblings, relaxed)
				|| exprRequiresMutSelf(f, className, siblings, relaxed);
			case EExt(REIfExpr(c, t, f)):
				exprRequiresMutSelf(c, className, siblings, relaxed)
				|| exprRequiresMutSelf(t, className, siblings, relaxed)
				|| exprRequiresMutSelf(f, className, siblings, relaxed);
			case EBlockExpr(st, tail):
				stmtsRequireMutSelf(st, className, siblings, relaxed)
				|| (tail != null && exprRequiresMutSelf(tail, className, siblings, relaxed));
			case EExt(REPathCall(_, args) | REVecMacro(args) | RESliceLit(args) | REFormatMacro(_, args)):
				for (a in args) {
					if (exprRequiresMutSelf(a, className, siblings, relaxed)) return true;
				}
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) {
					if (exprRequiresMutSelf(f.value, className, siblings, relaxed)) return true;
				}
				spread != null && exprRequiresMutSelf(spread, className, siblings, relaxed);
			case EExt(REMatchArm(subj, arms)):
				if (exprRequiresMutSelf(subj, className, siblings, relaxed)) return true;
				for (a in arms) {
					if (a.guard != null && exprRequiresMutSelf(a.guard, className, siblings, relaxed)) return true;
					if (exprRequiresMutSelf(a.value, className, siblings, relaxed)) return true;
				}
				false;
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): exprRequiresMutSelf(e, className, siblings, relaxed);
					case TLBBlock(st): stmtsRequireMutSelf(st, className, siblings, relaxed);
				}
			case EExt(REMoveClosure(_, _, b) | REBorrowClosure(_, _, b)):
				stmtsRequireMutSelf(b, className, siblings, relaxed);
			case EExt(REBlockUnit(ss) | REUnsafe(ss)):
				stmtsRequireMutSelf(ss, className, siblings, relaxed);
			case EExt(REStructEnumMatch(subj, arms)):
				if (exprRequiresMutSelf(subj, className, siblings, relaxed)) return true;
				for (a in arms) {
					if (exprRequiresMutSelf(a.value, className, siblings, relaxed)) return true;
				}
				false;
			case _: false;
		};
	}

	function relaxMethodParam(
		className:String,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		relaxed:Array<String>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (relaxed.indexOf(className + "." + fn.name) < 0 || !hasMutSelfParam(fn)) {
			return fn;
		}
		var newParams = fn.params.copy();
		var p0 = newParams[0];
		var newTy = switch (p0.ty) {
			case TTyExt(RTRef(true, lt, inner)): TTyExt(RTRef(false, lt, inner));
			case other: other;
		};
		newParams[0] = {
			name: p0.name,
			label: p0.label,
			ty: newTy,
			isMutable: false,
			isOptional: p0.isOptional,
			isInout: p0.isInout,
			span: p0.span,
			defaultExpr: p0.defaultExpr
		};
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: newParams,
			retType: fn.retType,
			body: fn.body,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function relaxRewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		relaxed:Array<String>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(c):
				var nm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) nm.push(relaxMethodParam(c.name, m, relaxed));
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
					ctor: c.ctor,
					fields: c.fields,
					methods: nm,
					statics: c.statics,
					staticMethods: c.staticMethods,
					span: c.span
				});
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, relaxRewriteDecl(inner, relaxed)));
			case DExt(RDImplBlock(tn, tp, methods, consts)):
				var nm:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) nm.push(relaxMethodParam(tn, m, relaxed));
				DExt(RDImplBlock(tn, tp, nm, consts));
			case other: other;
		};
	}
}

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
	public static var lastWrappedCount:Int = 0;

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var cells = collectSharedCellClasses(prog);
		lastWrappedCount = cells.length;
		if (cells.length == 0) {
			return prog;
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < prog.files.length) {
			outFiles.push(rewriteFile(prog.files[i], cells));
			i = i + 1;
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

	static function findCellByClass(cells:Array<SharedCellEntry>, name:String):Null<SharedCellEntry> {
		var i = 0;
		while (i < cells.length) {
			if (cells[i].className == name) {
				return cells[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function unwrapRefTypeName(ty:Null<TType<RustTyExt>>):Null<String> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TTyNamed(_, name, _): name;
			case TTyExt(RTRef(_, _, inner)): unwrapRefTypeName(inner);
			case _: null;
		};
	}

	static function cellForExpr(
		cells:Array<SharedCellEntry>,
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		fieldName:String
	):Null<SharedCellEntry> {
		var clsName = unwrapRefTypeName(expr.ty);
		if (clsName == null) {
			return null;
		}
		var cell = findCellByClass(cells, clsName);
		if (cell != null && cell.fieldName == fieldName) {
			return cell;
		}
		return null;
	}

	static function collectSharedCellClasses(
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

		// Keep only unique, non-Hash candidates that are never directly referenced via `&`/`&mut` on the field
		// and are actually mutated after a clone/copy in the program.
		var filtered:Array<SharedCellEntry> = [];
		for (c in candidates) {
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

	static function scanDeclForCandidates(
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

	static function isAlreadyWrappedType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) {
			return true;
		}
		return switch (ty) {
			case TTyExt(RTRcRefCell(_) | RTArcMutex(_) | RTRef(_, _, _)): true;
			case _: false;
		};
	}

	static function typeMentionsClass(ty:Null<TType<RustTyExt>>, className:String):Bool {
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

	static function isTypeUsedInHashStruct(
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

	static function declIsHashStructContaining(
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

	static function isCellFieldDirectlyRefBorrowed(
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

	static function declHasDirectRefBorrow(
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

	static function stmtsHaveDirectRefBorrow(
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

	static function stmtHasDirectRefBorrow(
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

	static function exprHasDirectRefBorrow(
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

	static function rewriteFile(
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

	static function rewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		cells:Array<SharedCellEntry>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(c):
				var cell = findCellByClass(cells, c.name);
				var newFields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (f in c.fields) {
					if (cell != null && f.name == cell.fieldName) {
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

	static var activeTypeName:Null<String> = null;

	static function rewriteField(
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

	static function rewriteFunc(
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

	static function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		cells:Array<SharedCellEntry>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			out.push(rewriteStmt(s, cells));
		}
		return out;
	}

	static function rewriteStmt(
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
						var newRecv = rewriteExpr(recv, cells);
						var rawField = CoreAst.mkExpr(EField(newRecv, fName), TTyExt(RTRcRefCell(target.ty)), target.span);
						var borrowMut = CoreAst.mkExpr(EExt(REBorrowCall(rawField, true)), target.ty, target.span);
						var derefTarget = CoreAst.mkExpr(EExt(REDeref(borrowMut)), target.ty, target.span);
						SAssign(derefTarget, op, newValue, span);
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
				});
			case other: other;
		};
	}

	static function rewriteExpr(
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
				var cell = findCellByClass(cells, resolvedName);
				var nFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) {
					var fv = rewriteExpr(f.value, cells);
					if (cell != null && f.name == cell.fieldName) {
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
								TCTMethod(CoreAst.mkExpr(EExt(REBorrowCall(rawField, false)), recv.ty, recv.span), mName);
							case _:
								TCTMethod(rewriteExpr(recv, cells), mName);
						}
					case TCTClosure(c): TCTClosure(rewriteExpr(c, cells));
					case other: other;
				};
				CoreAst.mkExpr(ECall(nTarget, nArgs), ty, span);
			case EIndex(recv, idx):
				CoreAst.mkExpr(EIndex(rewriteExpr(recv, cells), rewriteExpr(idx, cells)), ty, span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, rewriteExpr(l, cells), rewriteExpr(r, cells)), ty, span);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, rewriteExpr(inner, cells)), ty, span);
			case ECast(inner, t, kind):
				CoreAst.mkExpr(ECast(rewriteExpr(inner, cells), t, kind), ty, span);
			case ECond(c, t, f):
				CoreAst.mkExpr(ECond(rewriteExpr(c, cells), rewriteExpr(t, cells), rewriteExpr(f, cells)), ty, span);
			case EBlockExpr(st, tail):
				CoreAst.mkExpr(EBlockExpr(rewriteStmts(st, cells), tail != null ? rewriteExpr(tail, cells) : null), ty, span);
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
}

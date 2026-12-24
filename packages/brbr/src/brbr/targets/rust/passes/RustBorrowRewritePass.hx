package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt.RustDeclExt;
import brbr.targets.rust.ast.RustExt.RustExprExt;
import brbr.targets.rust.ast.RustExt.RustStmtExt;
import brbr.targets.rust.ast.RustExt.RustTyExt;

private typedef RewriteEntry = {
	moduleName:String,
	ownerName:Null<String>,
	isStatic:Bool,
	name:String,
	rewrittenParams:Array<Int>
}

private typedef DisqualState = {
	paramName:String,
	disqualified:Bool
}

/**
 * AST pass that rewrites read-only non-Copy parameters on internal/private
 * Rust functions and methods to shared borrows (`&T`), updates internal call
 * sites to pass `&arg` (stripping redundant `clone()`), and simplifies
 * `RERef(false, REClone(x))` and double shared-borrow patterns everywhere.
 */
class RustBorrowRewritePass {
	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var entries:Array<RewriteEntry> = [];
		var i = 0;
		while (i < prog.files.length) {
			collectFileCandidates(prog.files[i], entries);
			i = i + 1;
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var fi = 0;
		while (fi < prog.files.length) {
			outFiles.push(rewriteFile(prog.files[fi], entries));
			fi = fi + 1;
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

	public static function runFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var entries:Array<RewriteEntry> = [];
		collectFileCandidates(file, entries);
		return rewriteFile(file, entries);
	}

	static function isInternalVisibility(vis:TVisibility):Bool {
		return switch (vis) {
			case TVPrivate | TVInternal | TVPackage: true;
			case TVPublic: false;
		};
	}

	static function isNonCopyCandidateType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(scalar):
				switch (scalar) {
					case TSString | TSBytes: true;
					case TSVoid | TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64
						| TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar | TSNever | TSUnit:
						false;
				};
			case TTyFloat(_, _):
				false;
			case TTyNamed(_, _, _):
				true;
			case TTyArray(_, _):
				true;
			case TTyTuple(elems):
				var i = 0;
				while (i < elems.length) {
					if (isNonCopyCandidateType(elems[i])) {
						return true;
					}
					i = i + 1;
				}
				false;
			case TTyNullable(inner):
				isNonCopyCandidateType(inner);
			case TTyResult(ok, err):
				isNonCopyCandidateType(ok) || isNonCopyCandidateType(err);
			case TTyParam(_):
				false;
			case TTyFn(_, _):
				false;
			case TTyExt(ext):
				switch (ext) {
					case RTBox(_): true;
					case RTRef(_, _, _) | RTRcRefCell(_) | RTArcMutex(_) | RTSlice(_, _) | RTNamedWithLifetime(_, _, _):
						false;
				};
		};
	}

	static function collectFileCandidates(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		var i = 0;
		while (i < file.decls.length) {
			collectDeclCandidates(file.moduleName, file.decls[i], entries);
			i = i + 1;
		}
	}

	static function collectDeclCandidates(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		switch (decl) {
			case DFunc(fn):
				if (fn.name != "main") {
					maybeRecordFunc(moduleName, null, true, fn, entries);
				}
			case DClass(c):
				var mi = 0;
				while (mi < c.methods.length) {
					maybeRecordFunc(moduleName, c.name, false, c.methods[mi], entries);
					mi = mi + 1;
				}
				var smi = 0;
				while (smi < c.staticMethods.length) {
					maybeRecordFunc(moduleName, c.name, true, c.staticMethods[smi], entries);
					smi = smi + 1;
				}
			case DExt(RDImplBlock(typeName, _, methods, _)):
				var i = 0;
				while (i < methods.length) {
					var m = methods[i];
					maybeRecordFunc(moduleName, typeName, m.isStatic, m, entries);
					i = i + 1;
				}
			case DExt(RDAttr(_, inner)):
				collectDeclCandidates(moduleName, inner, entries);
			case DExt(RDTraitImpl(_, _, _, _))
				| DExt(RDConstDecl(_, _, _, _))
				| DExt(RDStaticLazyLock(_, _, _, _, _))
				| DExt(RDModDecl(_, _))
				| DInterface(_)
				| DEnum(_)
				| DConst(_)
				| DTypeAlias(_, _, _, _, _)
				| DTestSuite(_, _, _, _, _):
		}
	}

	static function maybeRecordFunc(
		moduleName:String,
		ownerName:Null<String>,
		isStatic:Bool,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		if (!isInternalVisibility(fn.visibility) || fn.body == null) {
			return;
		}
		var rewrittenParams:Array<Int> = [];
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (!p.isMutable && !p.isInout && isNonCopyCandidateType(p.ty)) {
				if (!isParamDisqualified(p.name, fn.body)) {
					rewrittenParams.push(i);
				}
			}
			i = i + 1;
		}
		if (rewrittenParams.length > 0) {
			entries.push({
				moduleName: moduleName,
				ownerName: ownerName,
				isStatic: isStatic,
				name: fn.name,
				rewrittenParams: rewrittenParams
			});
		}
	}

	static function isParamDisqualified(
		paramName:String,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		var state:DisqualState = {
			paramName: paramName,
			disqualified: false
		};
		checkStmts(body, state);
		return state.disqualified;
	}

	static function checkStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		state:DisqualState
	):Void {
		var i = 0;
		while (i < stmts.length && !state.disqualified) {
			checkStmt(stmts[i], state);
			i = i + 1;
		}
	}

	static function checkStmt(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		state:DisqualState
	):Void {
		if (state.disqualified) {
			return;
		}
		switch (stmt) {
			case SLocal(_, _, _, init, _):
				if (init != null) {
					checkValueMoveOrStore(init, state);
					checkExpr(init, state);
				}
			case SAssign(target, _, value, _):
				if (exprRootIdent(target) == state.paramName) {
					state.disqualified = true;
					return;
				}
				checkExpr(target, state);
				checkValueMoveOrStore(value, state);
				checkExpr(value, state);
			case SExpr(expr, _):
				checkExpr(expr, state);
			case SIf(cond, thenBranch, elseBranch, _):
				checkExpr(cond, state);
				checkStmts(thenBranch, state);
				if (elseBranch != null) {
					checkStmts(elseBranch, state);
				}
			case SWhile(cond, body, _):
				checkExpr(cond, state);
				checkStmts(body, state);
			case SDoWhile(body, cond, _):
				checkStmts(body, state);
				checkExpr(cond, state);
			case SForIter(_, iter, body, _):
				if (exprRootIdent(iter) == state.paramName) {
					state.disqualified = true;
					return;
				}
				checkExpr(iter, state);
				checkStmts(body, state);
			case SForRange(_, start, end, _, body, _):
				checkExpr(start, state);
				checkExpr(end, state);
				checkStmts(body, state);
			case SSwitch(subject, arms, defaultArm, _):
				checkExpr(subject, state);
				var i = 0;
				while (i < arms.length && !state.disqualified) {
					var arm = arms[i];
					if (arm.guard != null) {
						checkExpr(arm.guard, state);
					}
					checkStmts(arm.body, state);
					i = i + 1;
				}
				if (defaultArm != null) {
					checkStmts(defaultArm, state);
				}
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				checkStmts(tryBody, state);
				checkStmts(catchBody, state);
				if (finallyBody != null) {
					checkStmts(finallyBody, state);
				}
			case SReturn(value, _):
				if (value != null) {
					checkValueMoveOrStore(value, state);
					checkExpr(value, state);
				}
			case SThrow(value, _):
				checkValueMoveOrStore(value, state);
				checkExpr(value, state);
			case SBreak(_) | SContinue(_) | SComment(_):
			case SBlock(stmts, _):
				checkStmts(stmts, state);
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, elseBody):
						checkValueMoveOrStore(init, state);
						checkExpr(init, state);
						checkStmts(elseBody, state);
					case RSMatchArmBlock(_, guard, body):
						if (guard != null) {
							checkExpr(guard, state);
						}
						checkStmts(body, state);
					case RSMutAssign(target, value):
						if (exprRootIdent(target) == state.paramName) {
							state.disqualified = true;
							return;
						}
						checkExpr(target, state);
						checkValueMoveOrStore(value, state);
						checkExpr(value, state);
					case RSLoop(body):
						checkStmts(body, state);
					case RSExprTail(expr):
						checkValueMoveOrStore(expr, state);
						checkExpr(expr, state);
					case RSThrowPanic(value):
						checkValueMoveOrStore(value, state);
						checkExpr(value, state);
					case RSTryCatchPanic(tryBody, _, _, catchBody):
						checkStmts(tryBody, state);
						checkStmts(catchBody, state);
					case RSTryCatchMultiPanic(tryBody, catches):
						checkStmts(tryBody, state);
						for (c in catches) {
							checkStmts(c.body, state);
						}
				}
		}
	}

	static function checkExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		state:DisqualState
	):Void {
		if (state.disqualified) {
			return;
		}
		switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
			case EField(recv, _):
				checkExpr(recv, state);
			case EIndex(recv, index):
				checkExpr(recv, state);
				checkExpr(index, state);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _):
						checkExpr(recv, state);
					case TCTClosure(callee):
						checkExpr(callee, state);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
				}
				var i = 0;
				while (i < args.length && !state.disqualified) {
					checkCallArg(args[i], state);
					checkExpr(args[i], state);
					i = i + 1;
				}
			case EUnary(_, operand):
				checkExpr(operand, state);
			case EBinary(_, left, right):
				checkExpr(left, state);
				checkExpr(right, state);
			case EArrayLit(elems) | ETupleLit(elems):
				var i = 0;
				while (i < elems.length && !state.disqualified) {
					checkValueMoveOrStore(elems[i], state);
					checkExpr(elems[i], state);
					i = i + 1;
				}
			case ERecordLit(_, fields):
				var i = 0;
				while (i < fields.length && !state.disqualified) {
					checkValueMoveOrStore(fields[i].value, state);
					checkExpr(fields[i].value, state);
					i = i + 1;
				}
			case ECond(cond, thenExpr, elseExpr):
				checkExpr(cond, state);
				checkExpr(thenExpr, state);
				checkExpr(elseExpr, state);
			case ECast(inner, _, _):
				checkExpr(inner, state);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(bodyExpr):
						checkExpr(bodyExpr, state);
					case TLBBlock(stmts):
						checkStmts(stmts, state);
				}
			case EBlockExpr(stmts, tail):
				checkStmts(stmts, state);
				if (tail != null) {
					checkExpr(tail, state);
				}
			case EExt(ext):
				switch (ext) {
					case RERef(isMut, inner):
						if (isMut && exprRootIdent(inner) == state.paramName) {
							state.disqualified = true;
							return;
						}
						checkExpr(inner, state);
					case REDeref(inner) | REClone(inner) | RETryOp(inner) | REVecWithCapacity(inner):
						checkExpr(inner, state);
					case RERcRefCellNew(inner):
						checkValueMoveOrStore(inner, state);
						checkExpr(inner, state);
					case REBorrowCall(recv, isMut):
						if (isMut && exprRootIdent(recv) == state.paramName) {
							state.disqualified = true;
							return;
						}
						checkExpr(recv, state);
					case REMoveClosure(_, _, body):
						if (stmtsMentionIdent(body, state.paramName)) {
							state.disqualified = true;
							return;
						}
					case REVecMacro(elems):
						var i = 0;
						while (i < elems.length && !state.disqualified) {
							checkValueMoveOrStore(elems[i], state);
							checkExpr(elems[i], state);
							i = i + 1;
						}
					case RESliceLit(elems):
						var i = 0;
						while (i < elems.length && !state.disqualified) {
							checkExpr(elems[i], state);
							i = i + 1;
						}
					case REFormatMacro(_, args):
						var i = 0;
						while (i < args.length && !state.disqualified) {
							checkExpr(args[i], state);
							i = i + 1;
						}
					case REMatchArm(subject, arms):
						checkExpr(subject, state);
						var i = 0;
						while (i < arms.length && !state.disqualified) {
							var arm = arms[i];
							if (arm.guard != null) {
								checkExpr(arm.guard, state);
							}
							checkExpr(arm.value, state);
							i = i + 1;
						}
					case REIfExpr(cond, thenExpr, elseExpr):
						checkExpr(cond, state);
						checkExpr(thenExpr, state);
						checkExpr(elseExpr, state);
					case REStructLit(_, fields, spread):
						var i = 0;
						while (i < fields.length && !state.disqualified) {
							checkValueMoveOrStore(fields[i].value, state);
							checkExpr(fields[i].value, state);
							i = i + 1;
						}
						if (spread != null) {
							checkValueMoveOrStore(spread, state);
							checkExpr(spread, state);
						}
					case REPathCall(_, args):
						var i = 0;
						while (i < args.length && !state.disqualified) {
							checkCallArg(args[i], state);
							checkExpr(args[i], state);
							i = i + 1;
						}
					case REUnsafe(body):
						checkStmts(body, state);
					case REBoxNew(inner):
						checkValueMoveOrStore(inner, state);
						checkExpr(inner, state);
					case REStructEnumMatch(subject, arms):
						checkExpr(subject, state);
						var i = 0;
						while (i < arms.length && !state.disqualified) {
							checkExpr(arms[i].value, state);
							i = i + 1;
						}
					case REStaticMutexGet(_):
					case REStaticMutexSet(_, value):
						checkValueMoveOrStore(value, state);
						checkExpr(value, state);
					case REBlockUnit(body):
						checkStmts(body, state);
				}
		}
	}

	static function checkCallArg(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		state:DisqualState
	):Void {
		switch (arg.kind) {
			case EIdent(name):
				if (name == state.paramName) {
					state.disqualified = true;
				}
			case EExt(RERef(false, _)):
			case _:
		}
	}

	static function checkValueMoveOrStore(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		state:DisqualState
	):Void {
		if (state.disqualified) {
			return;
		}
		switch (expr.kind) {
			case EIdent(name):
				if (name == state.paramName) {
					state.disqualified = true;
				}
			case ECond(_, thenExpr, elseExpr):
				checkValueMoveOrStore(thenExpr, state);
				checkValueMoveOrStore(elseExpr, state);
			case EBlockExpr(stmts, tail):
				if (stmts.length > 0) {
					switch (stmts[stmts.length - 1]) {
						case SExt(RSExprTail(lastExpr)):
							checkValueMoveOrStore(lastExpr, state);
						case _:
					}
				}
				if (tail != null) {
					checkValueMoveOrStore(tail, state);
				}
			case EExt(REIfExpr(_, thenExpr, elseExpr)):
				checkValueMoveOrStore(thenExpr, state);
				checkValueMoveOrStore(elseExpr, state);
			case EExt(REMatchArm(_, arms)):
				var i = 0;
				while (i < arms.length && !state.disqualified) {
					checkValueMoveOrStore(arms[i].value, state);
					i = i + 1;
				}
			case _:
		}
	}

	static function exprRootIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (expr.kind) {
			case EIdent(name): name;
			case EField(recv, _): exprRootIdent(recv);
			case EIndex(recv, _): exprRootIdent(recv);
			case EExt(REDeref(inner)): exprRootIdent(inner);
			case EExt(RERef(_, inner)): exprRootIdent(inner);
			case _: null;
		};
	}

	static function stmtsMentionIdent(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		var i = 0;
		while (i < stmts.length) {
			if (stmtMentionsIdent(stmts[i], name)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function stmtMentionsIdent(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _):
				init != null && exprMentionsIdent(init, name);
			case SAssign(target, _, value, _):
				exprMentionsIdent(target, name) || exprMentionsIdent(value, name);
			case SExpr(expr, _):
				exprMentionsIdent(expr, name);
			case SIf(cond, thenBranch, elseBranch, _):
				exprMentionsIdent(cond, name)
					|| stmtsMentionIdent(thenBranch, name)
					|| (elseBranch != null && stmtsMentionIdent(elseBranch, name));
			case SWhile(cond, body, _):
				exprMentionsIdent(cond, name) || stmtsMentionIdent(body, name);
			case SDoWhile(body, cond, _):
				stmtsMentionIdent(body, name) || exprMentionsIdent(cond, name);
			case SForIter(_, iter, body, _):
				exprMentionsIdent(iter, name) || stmtsMentionIdent(body, name);
			case SForRange(_, start, end, _, body, _):
				exprMentionsIdent(start, name) || exprMentionsIdent(end, name) || stmtsMentionIdent(body, name);
			case SSwitch(subject, arms, defaultArm, _):
				if (exprMentionsIdent(subject, name)) {
					return true;
				}
				var i = 0;
				while (i < arms.length) {
					var arm = arms[i];
					if ((arm.guard != null && exprMentionsIdent(arm.guard, name)) || stmtsMentionIdent(arm.body, name)) {
						return true;
					}
					i = i + 1;
				}
				defaultArm != null && stmtsMentionIdent(defaultArm, name);
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				stmtsMentionIdent(tryBody, name)
					|| stmtsMentionIdent(catchBody, name)
					|| (finallyBody != null && stmtsMentionIdent(finallyBody, name));
			case SReturn(value, _):
				value != null && exprMentionsIdent(value, name);
			case SThrow(value, _):
				exprMentionsIdent(value, name);
			case SBreak(_) | SContinue(_) | SComment(_):
				false;
			case SBlock(stmts, _):
				stmtsMentionIdent(stmts, name);
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, elseBody):
						exprMentionsIdent(init, name) || stmtsMentionIdent(elseBody, name);
					case RSMatchArmBlock(_, guard, body):
						(guard != null && exprMentionsIdent(guard, name)) || stmtsMentionIdent(body, name);
					case RSMutAssign(target, value):
						exprMentionsIdent(target, name) || exprMentionsIdent(value, name);
					case RSLoop(body):
						stmtsMentionIdent(body, name);
					case RSExprTail(expr):
						exprMentionsIdent(expr, name);
					case RSThrowPanic(value):
						exprMentionsIdent(value, name);
					case RSTryCatchPanic(tryBody, _, _, catchBody):
						stmtsMentionIdent(tryBody, name) || stmtsMentionIdent(catchBody, name);
					case RSTryCatchMultiPanic(tryBody, catches):
						var hit = stmtsMentionIdent(tryBody, name);
						if (!hit) {
							for (c in catches) {
								if (stmtsMentionIdent(c.body, name)) {
									hit = true;
									break;
								}
							}
						}
						hit;
				};
		};
	}

	static function exprMentionsIdent(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(n): n == name;
			case ELit(_) | EQualifiedIdent(_, _): false;
			case EField(recv, _): exprMentionsIdent(recv, name);
			case EIndex(recv, index): exprMentionsIdent(recv, name) || exprMentionsIdent(index, name);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprMentionsIdent(recv, name);
					case TCTClosure(callee): exprMentionsIdent(callee, name);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): false;
				};
				if (hit) {
					return true;
				}
				exprsMentionIdent(args, name);
			case EUnary(_, operand): exprMentionsIdent(operand, name);
			case EBinary(_, left, right): exprMentionsIdent(left, name) || exprMentionsIdent(right, name);
			case EArrayLit(elems) | ETupleLit(elems): exprsMentionIdent(elems, name);
			case ERecordLit(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (exprMentionsIdent(fields[i].value, name)) {
						return true;
					}
					i = i + 1;
				}
				false;
			case ECond(cond, thenExpr, elseExpr):
				exprMentionsIdent(cond, name) || exprMentionsIdent(thenExpr, name) || exprMentionsIdent(elseExpr, name);
			case ECast(inner, _, _):
				exprMentionsIdent(inner, name);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(b): exprMentionsIdent(b, name);
					case TLBBlock(stmts): stmtsMentionIdent(stmts, name);
				};
			case EBlockExpr(stmts, tail):
				stmtsMentionIdent(stmts, name) || (tail != null && exprMentionsIdent(tail, name));
			case EExt(ext):
				switch (ext) {
					case RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner)
						| RERcRefCellNew(inner) | REBorrowCall(inner, _) | REVecWithCapacity(inner):
						exprMentionsIdent(inner, name);
					case REMoveClosure(_, _, body) | REUnsafe(body) | REBlockUnit(body):
						stmtsMentionIdent(body, name);
					case REBoxNew(inner) | REStaticMutexSet(_, inner):
						exprMentionsIdent(inner, name);
					case REStaticMutexGet(_):
						false;
					case REStructEnumMatch(subject, arms):
						if (exprMentionsIdent(subject, name)) {
							return true;
						}
						var i = 0;
						while (i < arms.length) {
							if (exprMentionsIdent(arms[i].value, name)) {
								return true;
							}
							i = i + 1;
						}
						false;
					case REVecMacro(elems) | RESliceLit(elems) | REFormatMacro(_, elems) | REPathCall(_, elems):
						exprsMentionIdent(elems, name);
					case REMatchArm(subject, arms):
						if (exprMentionsIdent(subject, name)) {
							return true;
						}
						var i = 0;
						while (i < arms.length) {
							var arm = arms[i];
							if ((arm.guard != null && exprMentionsIdent(arm.guard, name)) || exprMentionsIdent(arm.value, name)) {
								return true;
							}
							i = i + 1;
						}
						false;
					case REIfExpr(cond, thenExpr, elseExpr):
						exprMentionsIdent(cond, name) || exprMentionsIdent(thenExpr, name) || exprMentionsIdent(elseExpr, name);
					case REStructLit(_, fields, spread):
						var i = 0;
						while (i < fields.length) {
							if (exprMentionsIdent(fields[i].value, name)) {
								return true;
							}
							i = i + 1;
						}
						spread != null && exprMentionsIdent(spread, name);
				};
		};
	}

	static function exprsMentionIdent(
		exprs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		var i = 0;
		while (i < exprs.length) {
			if (exprMentionsIdent(exprs[i], name)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function findEntry(
		entries:Array<RewriteEntry>,
		moduleName:Null<String>,
		ownerName:Null<String>,
		isStatic:Bool,
		name:String
	):Null<RewriteEntry> {
		var i = 0;
		while (i < entries.length) {
			var e = entries[i];
			if (e.name == name && e.isStatic == isStatic && e.ownerName == ownerName) {
				if (moduleName == null || e.moduleName == moduleName) {
					return e;
				}
			}
			i = i + 1;
		}
		return null;
	}

	static function findUniqueMethodEntry(
		entries:Array<RewriteEntry>,
		name:String
	):Null<RewriteEntry> {
		var found:Null<RewriteEntry> = null;
		var i = 0;
		while (i < entries.length) {
			var e = entries[i];
			if (!e.isStatic && e.ownerName != null && e.name == name) {
				if (found != null) {
					return null;
				}
				found = e;
			}
			i = i + 1;
		}
		return found;
	}

	static function containsInt(arr:Array<Int>, value:Int):Bool {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function rewriteFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < file.decls.length) {
			outDecls.push(rewriteDecl(file.moduleName, file.decls[i], entries));
			i = i + 1;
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
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DFunc(fn):
				var entry = findEntry(entries, moduleName, null, true, fn.name);
				DFunc(rewriteFunc(fn, entry, moduleName, entries));
			case DClass(c):
				var outFields:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var fi = 0;
				while (fi < c.fields.length) {
					outFields.push(rewriteField(c.fields[fi], moduleName, entries));
					fi = fi + 1;
				}
				var outStatics:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var si = 0;
				while (si < c.statics.length) {
					outStatics.push(rewriteField(c.statics[si], moduleName, entries));
					si = si + 1;
				}
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var mi = 0;
				while (mi < c.methods.length) {
					var m = c.methods[mi];
					var entry = findEntry(entries, moduleName, c.name, false, m.name);
					outMethods.push(rewriteFunc(m, entry, moduleName, entries));
					mi = mi + 1;
				}
				var outStaticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var smi = 0;
				while (smi < c.staticMethods.length) {
					var sm = c.staticMethods[smi];
					var entry = findEntry(entries, moduleName, c.name, true, sm.name);
					outStaticMethods.push(rewriteFunc(sm, entry, moduleName, entries));
					smi = smi + 1;
				}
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
					ctor: c.ctor != null ? rewriteFunc(c.ctor, null, moduleName, entries) : null,
					fields: outFields,
					methods: outMethods,
					statics: outStatics,
					staticMethods: outStaticMethods,
					span: c.span
				});
			case DConst(field):
				DConst(rewriteField(field, moduleName, entries));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var outHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var hi = 0;
				while (hi < helpers.length) {
					outHelpers.push(rewriteFunc(helpers[hi], null, moduleName, entries));
					hi = hi + 1;
				}
				var outStaticHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var shi = 0;
				while (shi < staticHelpers.length) {
					outStaticHelpers.push(rewriteFunc(staticHelpers[shi], null, moduleName, entries));
					shi = shi + 1;
				}
				var outCases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var ci = 0;
				while (ci < cases.length) {
					var tc = cases[ci];
					outCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: rewriteStmts(tc.body, moduleName, entries),
						span: tc.span
					});
					ci = ci + 1;
				}
				DTestSuite(name, outHelpers, outStaticHelpers, outCases, span);
			case DExt(ext):
				switch (ext) {
					case RDAttr(attr, inner):
						DExt(RDAttr(attr, rewriteDecl(moduleName, inner, entries)));
					case RDImplBlock(typeName, typeParams, methods, consts):
						var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var mi = 0;
						while (mi < methods.length) {
							var m = methods[mi];
							var entry = findEntry(entries, moduleName, typeName, m.isStatic, m.name);
							outMethods.push(rewriteFunc(m, entry, moduleName, entries));
							mi = mi + 1;
						}
						var outConsts:Array<TField<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var ci = 0;
						while (ci < consts.length) {
							outConsts.push(rewriteField(consts[ci], moduleName, entries));
							ci = ci + 1;
						}
						DExt(RDImplBlock(typeName, typeParams, outMethods, outConsts));
					case RDTraitImpl(traitName, typeName, typeParams, methods):
						var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
						var mi = 0;
						while (mi < methods.length) {
							outMethods.push(rewriteFunc(methods[mi], null, moduleName, entries));
							mi = mi + 1;
						}
						DExt(RDTraitImpl(traitName, typeName, typeParams, outMethods));
					case RDConstDecl(name, ty, value, vis):
						DExt(RDConstDecl(name, ty, rewriteExpr(value, moduleName, entries), vis));
					case RDStaticLazyLock(name, ty, init, mode, harnessTestThreads):
						DExt(RDStaticLazyLock(name, ty, rewriteExpr(init, moduleName, entries), mode, harnessTestThreads));
					case RDModDecl(_, _):
						decl;
				};
			case DInterface(_) | DEnum(_) | DTypeAlias(_, _, _, _, _):
				decl;
		};
	}

	static function rewriteField(
		field:TField<RustStmtExt, RustExprExt, RustTyExt>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):TField<RustStmtExt, RustExprExt, RustTyExt> {
		return {
			name: field.name,
			ty: field.ty,
			visibility: field.visibility,
			mutability: field.mutability,
			isStatic: field.isStatic,
			init: field.init != null ? rewriteExpr(field.init, moduleName, entries) : null,
			span: field.span
		};
	}

	static function rewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entry:Null<RewriteEntry>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var outParams:Array<TParam<RustTyExt>> = [];
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			var newTy = (entry != null && containsInt(entry.rewrittenParams, i))
				? TTyExt(RTRef(false, null, p.ty))
				: p.ty;
			outParams.push({
				name: p.name,
				label: p.label,
				ty: newTy,
				isMutable: p.isMutable,
				isOptional: p.isOptional,
				isInout: p.isInout,
				span: p.span
			});
			i = i + 1;
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: outParams,
			retType: fn.retType,
			body: fn.body != null ? rewriteStmts(fn.body, moduleName, entries) : null,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function rewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			out.push(rewriteStmt(stmts[i], moduleName, entries));
			i = i + 1;
		}
		return out;
	}

	static function rewriteStmt(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (stmt) {
			case SLocal(name, ty, mutability, init, span):
				SLocal(name, ty, mutability, init != null ? rewriteExpr(init, moduleName, entries) : null, span);
			case SAssign(target, op, value, span):
				SAssign(rewriteExpr(target, moduleName, entries), op, rewriteExpr(value, moduleName, entries), span);
			case SExpr(expr, span):
				SExpr(rewriteExpr(expr, moduleName, entries), span);
			case SIf(cond, thenBranch, elseBranch, span):
				SIf(
					rewriteExpr(cond, moduleName, entries),
					rewriteStmts(thenBranch, moduleName, entries),
					elseBranch != null ? rewriteStmts(elseBranch, moduleName, entries) : null,
					span
				);
			case SWhile(cond, body, span):
				SWhile(rewriteExpr(cond, moduleName, entries), rewriteStmts(body, moduleName, entries), span);
			case SDoWhile(body, cond, span):
				SDoWhile(rewriteStmts(body, moduleName, entries), rewriteExpr(cond, moduleName, entries), span);
			case SForIter(itemName, iter, body, span):
				SForIter(itemName, rewriteExpr(iter, moduleName, entries), rewriteStmts(body, moduleName, entries), span);
			case SForRange(itemName, start, end, inclusive, body, span):
				SForRange(
					itemName,
					rewriteExpr(start, moduleName, entries),
					rewriteExpr(end, moduleName, entries),
					inclusive,
					rewriteStmts(body, moduleName, entries),
					span
				);
			case SSwitch(subject, arms, defaultArm, span):
				var outArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var i = 0;
				while (i < arms.length) {
					var arm = arms[i];
					outArms.push({
						pattern: arm.pattern,
						guard: arm.guard != null ? rewriteExpr(arm.guard, moduleName, entries) : null,
						body: rewriteStmts(arm.body, moduleName, entries)
					});
					i = i + 1;
				}
				SSwitch(
					rewriteExpr(subject, moduleName, entries),
					outArms,
					defaultArm != null ? rewriteStmts(defaultArm, moduleName, entries) : null,
					span
				);
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				STryCatch(
					rewriteStmts(tryBody, moduleName, entries),
					errName,
					catchType,
					rewriteStmts(catchBody, moduleName, entries),
					finallyBody != null ? rewriteStmts(finallyBody, moduleName, entries) : null,
					span
				);
			case SReturn(value, span):
				SReturn(value != null ? rewriteExpr(value, moduleName, entries) : null, span);
			case SThrow(value, span):
				SThrow(rewriteExpr(value, moduleName, entries), span);
			case SBreak(_) | SContinue(_) | SComment(_):
				stmt;
			case SBlock(stmts, span):
				SBlock(rewriteStmts(stmts, moduleName, entries), span);
			case SExt(ext):
				switch (ext) {
					case RSLetElse(pat, init, elseBody):
						SExt(RSLetElse(pat, rewriteExpr(init, moduleName, entries), rewriteStmts(elseBody, moduleName, entries)));
					case RSMatchArmBlock(pat, guard, body):
						SExt(RSMatchArmBlock(pat, guard != null ? rewriteExpr(guard, moduleName, entries) : null, rewriteStmts(body, moduleName, entries)));
					case RSMutAssign(target, value):
						SExt(RSMutAssign(rewriteExpr(target, moduleName, entries), rewriteExpr(value, moduleName, entries)));
					case RSLoop(body):
						SExt(RSLoop(rewriteStmts(body, moduleName, entries)));
					case RSExprTail(expr):
						SExt(RSExprTail(rewriteExpr(expr, moduleName, entries)));
					case RSThrowPanic(value):
						SExt(RSThrowPanic(rewriteExpr(value, moduleName, entries)));
					case RSTryCatchPanic(tryBody, errName, catchType, catchBody):
						SExt(RSTryCatchPanic(
							rewriteStmts(tryBody, moduleName, entries),
							errName,
							catchType,
							rewriteStmts(catchBody, moduleName, entries)
						));
					case RSTryCatchMultiPanic(tryBody, catches):
						var outCatches = [];
						for (c in catches) {
							outCatches.push({
								errName: c.errName,
								catchType: c.catchType,
								body: rewriteStmts(c.body, moduleName, entries)
							});
						}
						SExt(RSTryCatchMultiPanic(
							rewriteStmts(tryBody, moduleName, entries),
							outCatches
						));
				};
		};
	}

	static function rewriteExpr(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind:TExprKind<RustStmtExt, RustExprExt, RustTyExt> = switch (expr.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				expr.kind;
			case EField(recv, name):
				EField(rewriteExpr(recv, moduleName, entries), name);
			case EIndex(recv, index):
				EIndex(rewriteExpr(recv, moduleName, entries), rewriteExpr(index, moduleName, entries));
			case ECall(target, args):
				var outTarget = switch (target) {
					case TCTMethod(recv, name):
						TCTMethod(rewriteExpr(recv, moduleName, entries), name);
					case TCTClosure(callee):
						TCTClosure(rewriteExpr(callee, moduleName, entries));
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
						target;
				};
				var callEntry:Null<RewriteEntry> = switch (outTarget) {
					case TCTFreeFunc(name, modName):
						findEntry(entries, modName != null ? modName : moduleName, null, true, name);
					case TCTStaticMethod(typeName, name):
						findEntry(entries, null, typeName, true, name);
					case TCTMethod(_, name):
						findUniqueMethodEntry(entries, name);
					case TCTClosure(_) | TCTNew(_, _):
						null;
				};
				var outArgs = rewriteCallArgs(args, callEntry, moduleName, entries);
				ECall(outTarget, outArgs);
			case EUnary(op, operand):
				EUnary(op, rewriteExpr(operand, moduleName, entries));
			case EBinary(op, left, right):
				EBinary(op, rewriteExpr(left, moduleName, entries), rewriteExpr(right, moduleName, entries));
			case EArrayLit(elems):
				EArrayLit(rewriteExprs(elems, moduleName, entries));
			case ETupleLit(elems):
				ETupleLit(rewriteExprs(elems, moduleName, entries));
			case ERecordLit(typeName, fields):
				var outFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				var i = 0;
				while (i < fields.length) {
					outFields.push({name: fields[i].name, value: rewriteExpr(fields[i].value, moduleName, entries)});
					i = i + 1;
				}
				ERecordLit(typeName, outFields);
			case ECond(cond, thenExpr, elseExpr):
				ECond(
					rewriteExpr(cond, moduleName, entries),
					rewriteExpr(thenExpr, moduleName, entries),
					rewriteExpr(elseExpr, moduleName, entries)
				);
			case ECast(inner, targetType, castKind):
				ECast(rewriteExpr(inner, moduleName, entries), targetType, castKind);
			case ELambda(params, retType, body):
				var outBody = switch (body) {
					case TLBExpr(b): TLBExpr(rewriteExpr(b, moduleName, entries));
					case TLBBlock(stmts): TLBBlock(rewriteStmts(stmts, moduleName, entries));
				};
				ELambda(params, retType, outBody);
			case EBlockExpr(stmts, tail):
				EBlockExpr(
					rewriteStmts(stmts, moduleName, entries),
					tail != null ? rewriteExpr(tail, moduleName, entries) : null
				);
			case EExt(ext):
				rewriteExtExpr(ext, moduleName, entries);
		};
		return {
			kind: kind,
			ty: expr.ty,
			span: expr.span
		};
	}

	static function rewriteExtExpr(
		ext:RustExprExt,
		moduleName:String,
		entries:Array<RewriteEntry>
	):TExprKind<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (ext) {
			case RERef(isMut, inner):
				var rewritten = rewriteExpr(inner, moduleName, entries);
				if (!isMut) {
					switch (rewritten.kind) {
						case EExt(REClone(clonedInner)):
							return EExt(RERef(false, clonedInner));
						case EExt(RERef(false, refInner)):
							return EExt(RERef(false, refInner));
						case _:
					}
				}
				EExt(RERef(isMut, rewritten));
			case REDeref(inner):
				EExt(REDeref(rewriteExpr(inner, moduleName, entries)));
			case REClone(inner):
				EExt(REClone(rewriteExpr(inner, moduleName, entries)));
			case REMoveClosure(params, retType, body):
				EExt(REMoveClosure(params, retType, rewriteStmts(body, moduleName, entries)));
			case RETryOp(inner):
				EExt(RETryOp(rewriteExpr(inner, moduleName, entries)));
			case RERcRefCellNew(inner):
				EExt(RERcRefCellNew(rewriteExpr(inner, moduleName, entries)));
			case REBorrowCall(recv, isMut):
				EExt(REBorrowCall(rewriteExpr(recv, moduleName, entries), isMut));
			case REVecMacro(elems):
				EExt(REVecMacro(rewriteExprs(elems, moduleName, entries)));
			case RESliceLit(elems):
				EExt(RESliceLit(rewriteExprs(elems, moduleName, entries)));
			case REVecWithCapacity(cap):
				EExt(REVecWithCapacity(rewriteExpr(cap, moduleName, entries)));
			case REFormatMacro(fmt, args):
				EExt(REFormatMacro(fmt, rewriteExprs(args, moduleName, entries)));
			case REMatchArm(subject, arms):
				var outArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				var i = 0;
				while (i < arms.length) {
					var arm = arms[i];
					outArms.push({
						pat: arm.pat,
						guard: arm.guard != null ? rewriteExpr(arm.guard, moduleName, entries) : null,
						value: rewriteExpr(arm.value, moduleName, entries)
					});
					i = i + 1;
				}
				EExt(REMatchArm(rewriteExpr(subject, moduleName, entries), outArms));
			case REIfExpr(cond, thenExpr, elseExpr):
				EExt(REIfExpr(
					rewriteExpr(cond, moduleName, entries),
					rewriteExpr(thenExpr, moduleName, entries),
					rewriteExpr(elseExpr, moduleName, entries)
				));
			case REStructLit(typeName, fields, spread):
				var outFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				var i = 0;
				while (i < fields.length) {
					outFields.push({name: fields[i].name, value: rewriteExpr(fields[i].value, moduleName, entries)});
					i = i + 1;
				}
				EExt(REStructLit(
					typeName,
					outFields,
					spread != null ? rewriteExpr(spread, moduleName, entries) : null
				));
			case REPathCall(segments, args):
				var callEntry:Null<RewriteEntry> = null;
				if (segments.length == 2) {
					callEntry = findEntry(entries, null, segments[0], true, segments[1]);
				} else if (segments.length == 1) {
					callEntry = findEntry(entries, moduleName, null, true, segments[0]);
				}
				EExt(REPathCall(segments, rewriteCallArgs(args, callEntry, moduleName, entries)));
			case REUnsafe(body):
				EExt(REUnsafe(rewriteStmts(body, moduleName, entries)));
			case REBoxNew(inner):
				EExt(REBoxNew(rewriteExpr(inner, moduleName, entries)));
			case REStructEnumMatch(subject, arms):
				var rSubj = rewriteExpr(subject, moduleName, entries);
				var rArms:Array<brbr.targets.rust.ast.RustExt.RustStructEnumArm> = [];
				for (arm in arms) {
					rArms.push({
						enumName: arm.enumName,
						variantName: arm.variantName,
						fields: arm.fields,
						isWildcard: arm.isWildcard,
						value: rewriteExpr(arm.value, moduleName, entries)
					});
				}
				EExt(REStructEnumMatch(rSubj, rArms));
			case REStaticMutexGet(name):
				EExt(REStaticMutexGet(name));
			case REStaticMutexSet(name, value):
				EExt(REStaticMutexSet(name, rewriteExpr(value, moduleName, entries)));
			case REBlockUnit(body):
				EExt(REBlockUnit(rewriteStmts(body, moduleName, entries)));
		};
	}

	static function rewriteExprs(
		exprs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < exprs.length) {
			out.push(rewriteExpr(exprs[i], moduleName, entries));
			i = i + 1;
		}
		return out;
	}

	static function rewriteCallArgs(
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		entry:Null<RewriteEntry>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			var rewritten = rewriteExpr(args[i], moduleName, entries);
			if (entry != null && containsInt(entry.rewrittenParams, i)) {
				out.push(borrowArg(rewritten));
			} else {
				out.push(rewritten);
			}
			i = i + 1;
		}
		return out;
	}

	static function borrowArg(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (arg.kind) {
			case EExt(RERef(false, _)):
				arg;
			case EExt(REClone(inner)):
				{
					kind: EExt(RERef(false, inner)),
					ty: TTyExt(RTRef(false, null, inner.ty)),
					span: arg.span
				};
			case _:
				{
					kind: EExt(RERef(false, arg)),
					ty: TTyExt(RTRef(false, null, arg.ty)),
					span: arg.span
				};
		};
	}
}

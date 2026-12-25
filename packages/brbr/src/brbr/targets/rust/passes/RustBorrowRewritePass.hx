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
		var readOnlyProg:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> = {
			target: prog.target,
			files: outFiles,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
		return rewriteMutRefParams(readOnlyProg);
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
				| DExt(RDManualEqHash(_, _, _))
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
		if (fn.body == null || (!isStatic && !isInternalVisibility(fn.visibility))) {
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
					case REPathCall(segments, args):
						var lastSeg = segments.length > 0 ? segments[segments.length - 1] : "";
						var borrowsFirstArg = lastSeg == "str_char_code_at" || lastSeg == "str_char_at" || lastSeg == "parse_float" || lastSeg == "parse_int";
						var i = 0;
						while (i < args.length && !state.disqualified) {
							if (!(i == 0 && borrowsFirstArg)) {
								checkCallArg(args[i], state);
							}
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
					case RDModDecl(_, _) | RDManualEqHash(_, _, _):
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
				defaultExpr: p.defaultExpr,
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
				var rSubj = rewriteExpr(subject, moduleName, entries);
				if (outArms.length == 2 && outArms[0].guard == null && outArms[1].guard == null) {
					switch ([outArms[0].pat, outArms[0].value.kind, outArms[1].pat, rSubj.kind]) {
						case [PEnum("Option", "Some", [PBind(bn, _)]), EIdent(vn), PWildcard | PEnum("Option", "None", []), EIdent(_)] if (bn == vn):
							rSubj = CoreAst.mkExpr(EExt(REClone(rSubj)), rSubj.ty, rSubj.span);
						case _:
					}
				}
				EExt(REMatchArm(rSubj, outArms));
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

	static function isMutRefCandidateType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyArray(_, _): true;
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

	static function rewriteMutRefParams(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var entries:Array<RewriteEntry> = [];
		var fi = 0;
		while (fi < prog.files.length) {
			var file = prog.files[fi];
			for (decl in file.decls) {
				collectMutRefDecl(file.moduleName, decl, entries);
			}
			fi = fi + 1;
		}
		if (entries.length == 0) {
			return prog;
		}
		// Fixpoint: disqualify any param that is directly assigned, returned,
		// stored, or passed to a non-mutRef callee position.
		var changed = true;
		while (changed) {
			changed = false;
			var nextEntries:Array<RewriteEntry> = [];
			var fi2 = 0;
			while (fi2 < prog.files.length) {
				var file = prog.files[fi2];
				for (decl in file.decls) {
					var kept = filterMutRefDecl(file.moduleName, decl, entries);
					for (k in kept) {
						nextEntries.push(k);
					}
				}
				fi2 = fi2 + 1;
			}
			if (mutEntriesCount(nextEntries) != mutEntriesCount(entries)) {
				changed = true;
			}
			entries = nextEntries;
		}
		if (entries.length == 0) {
			return prog;
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (decl in file.decls) {
				outDecls.push(applyMutRefDecl(file.moduleName, decl, entries));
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

	static function mutEntriesCount(entries:Array<RewriteEntry>):Int {
		var total = 0;
		for (e in entries) {
			total = total + e.rewrittenParams.length;
		}
		return total;
	}

	static function collectMutRefDecl(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		switch (decl) {
			case DFunc(fn):
				if (fn.name != "main") {
					maybeRecordMutRefFunc(moduleName, null, true, fn, entries);
				}
			case DClass(c):
				for (m in c.methods) {
					maybeRecordMutRefFunc(moduleName, c.name, false, m, entries);
				}
				for (sm in c.staticMethods) {
					maybeRecordMutRefFunc(moduleName, c.name, true, sm, entries);
				}
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					maybeRecordMutRefFunc(moduleName, typeName, m.isStatic, m, entries);
				}
			case DExt(RDAttr(_, inner)):
				collectMutRefDecl(moduleName, inner, entries);
			case _:
		}
	}

	static function maybeRecordMutRefFunc(
		moduleName:String,
		ownerName:Null<String>,
		isStatic:Bool,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		if (fn.body == null) {
			return;
		}
		var rewrittenParams:Array<Int> = [];
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (p.name != "self" && p.isMutable && !p.isInout && isMutRefCandidateType(p.ty)) {
				rewrittenParams.push(i);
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

	static function filterMutRefDecl(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Array<RewriteEntry> {
		var out:Array<RewriteEntry> = [];
		switch (decl) {
			case DFunc(fn):
				var e = findEntry(entries, moduleName, null, true, fn.name);
				if (e != null) {
					var kept = filterMutRefFunc(fn, e, moduleName, entries);
					if (kept != null) out.push(kept);
				}
			case DClass(c):
				for (m in c.methods) {
					var e = findEntry(entries, moduleName, c.name, false, m.name);
					if (e != null) {
						var kept = filterMutRefFunc(m, e, moduleName, entries);
						if (kept != null) out.push(kept);
					}
				}
				for (sm in c.staticMethods) {
					var e = findEntry(entries, moduleName, c.name, true, sm.name);
					if (e != null) {
						var kept = filterMutRefFunc(sm, e, moduleName, entries);
						if (kept != null) out.push(kept);
					}
				}
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					var e = findEntry(entries, moduleName, typeName, m.isStatic, m.name);
					if (e != null) {
						var kept = filterMutRefFunc(m, e, moduleName, entries);
						if (kept != null) out.push(kept);
					}
				}
			case DExt(RDAttr(_, inner)):
				return filterMutRefDecl(moduleName, inner, entries);
			case _:
		}
		return out;
	}

	static function filterMutRefFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entry:RewriteEntry,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Null<RewriteEntry> {
		if (fn.body == null) {
			return null;
		}
		var keptParams:Array<Int> = [];
		for (idx in entry.rewrittenParams) {
			var p = fn.params[idx];
			if (isMutRefParamValid(p.name, fn.body, moduleName, entries)) {
				keptParams.push(idx);
			}
		}
		if (keptParams.length == 0) {
			return null;
		}
		return {
			moduleName: entry.moduleName,
			ownerName: entry.ownerName,
			isStatic: entry.isStatic,
			name: entry.name,
			rewrittenParams: keptParams
		};
	}

	static function isMutRefParamValid(
		paramName:String,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Bool {
		var ok = true;
		var visitStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>->Void = null;
		function checkVal(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (!ok) return;
			switch (expr.kind) {
				case EIdent(n) if (n == paramName):
					ok = false;
				case EExt(REClone(inner)):
					checkVal(inner);
				case _:
			}
		}
		function visitExpr(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (!ok) return;
			switch (expr.kind) {
				case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				case EField(recv, _):
					visitExpr(recv);
				case EIndex(recv, index):
					visitExpr(recv);
					visitExpr(index);
				case ECall(target, args):
					var callEntry:Null<RewriteEntry> = switch (target) {
						case TCTFreeFunc(name, modName):
							findEntry(entries, modName != null ? modName : moduleName, null, true, name);
						case TCTStaticMethod(typeName, name):
							findEntry(entries, null, typeName, true, name);
						case TCTMethod(recv, name):
							visitExpr(recv);
							findUniqueMethodEntry(entries, name);
						case TCTClosure(callee):
							visitExpr(callee);
							null;
						case TCTNew(_, _):
							null;
					};
					var ai = 0;
					while (ai < args.length && ok) {
						var a = args[ai];
						var isAllowedMutRef = callEntry != null && containsInt(callEntry.rewrittenParams, ai);
						if (!isAllowedMutRef) {
							checkVal(a);
						}
						visitExpr(a);
						ai = ai + 1;
					}
				case EUnary(_, op):
					visitExpr(op);
				case EBinary(_, l, r):
					visitExpr(l);
					visitExpr(r);
				case EArrayLit(elems) | ETupleLit(elems):
					for (e in elems) {
						checkVal(e);
						visitExpr(e);
					}
				case ERecordLit(_, fields):
					for (f in fields) {
						checkVal(f.value);
						visitExpr(f.value);
					}
				case ECond(c, t, e):
					visitExpr(c);
					visitExpr(t);
					visitExpr(e);
				case ECast(inner, _, _):
					visitExpr(inner);
				case ELambda(_, _, bodyKind):
					switch (bodyKind) {
						case TLBExpr(e): visitExpr(e);
						case TLBBlock(ss): for (s in ss) visitStmt(s);
					}
				case EBlockExpr(ss, tail):
					for (s in ss) visitStmt(s);
					if (tail != null) visitExpr(tail);
				case EExt(ext):
					switch (ext) {
						case RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner)
							| RERcRefCellNew(inner) | REBorrowCall(inner, _) | REBoxNew(inner):
							visitExpr(inner);
						case REMoveClosure(_, _, ss) | REUnsafe(ss) | REBlockUnit(ss):
							for (s in ss) visitStmt(s);
						case REVecMacro(elems) | RESliceLit(elems):
							for (e in elems) {
								checkVal(e);
								visitExpr(e);
							}
						case REVecWithCapacity(cap):
							visitExpr(cap);
						case REFormatMacro(_, args):
							for (a in args) visitExpr(a);
						case REMatchArm(subj, arms):
							visitExpr(subj);
							for (arm in arms) {
								if (arm.guard != null) visitExpr(arm.guard);
								visitExpr(arm.value);
							}
						case REIfExpr(c, t, e):
							visitExpr(c);
							visitExpr(t);
							visitExpr(e);
						case REStructLit(_, fields, spread):
							for (f in fields) {
								checkVal(f.value);
								visitExpr(f.value);
							}
							if (spread != null) visitExpr(spread);
						case REPathCall(segments, args):
							var ce:Null<RewriteEntry> = null;
							if (segments.length == 2) {
								ce = findEntry(entries, null, segments[0], true, segments[1]);
							} else if (segments.length == 1) {
								ce = findEntry(entries, moduleName, null, true, segments[0]);
							}
							var ai = 0;
							while (ai < args.length && ok) {
								if (!(ce != null && containsInt(ce.rewrittenParams, ai))) {
									checkVal(args[ai]);
								}
								visitExpr(args[ai]);
								ai = ai + 1;
							}
						case REStructEnumMatch(subj, arms):
							visitExpr(subj);
							for (arm in arms) visitExpr(arm.value);
						case REStaticMutexGet(_):
						case REStaticMutexSet(_, v):
							checkVal(v);
							visitExpr(v);
					}
			}
		}
		visitStmt = function(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (!ok) return;
			switch (stmt) {
				case SLocal(_, _, _, init, _):
					if (init != null) {
						checkVal(init);
						visitExpr(init);
					}
				case SAssign(target, _, value, _):
					switch (target.kind) {
						case EIdent(n) if (n == paramName):
							ok = false;
							return;
						case _:
					}
					visitExpr(target);
					checkVal(value);
					visitExpr(value);
				case SExpr(e, _):
					visitExpr(e);
				case SIf(c, t, el, _):
					visitExpr(c);
					for (s in t) visitStmt(s);
					if (el != null) for (s in el) visitStmt(s);
				case SWhile(c, b, _):
					visitExpr(c);
					for (s in b) visitStmt(s);
				case SDoWhile(b, c, _):
					for (s in b) visitStmt(s);
					visitExpr(c);
				case SForIter(_, iter, b, _):
					visitExpr(iter);
					for (s in b) visitStmt(s);
				case SForRange(_, st, en, _, b, _):
					visitExpr(st);
					visitExpr(en);
					for (s in b) visitStmt(s);
				case SSwitch(subj, arms, def, _):
					visitExpr(subj);
					for (arm in arms) {
						if (arm.guard != null) visitExpr(arm.guard);
						for (s in arm.body) visitStmt(s);
					}
					if (def != null) for (s in def) visitStmt(s);
				case STryCatch(tb, _, _, cb, fb, _):
					for (s in tb) visitStmt(s);
					for (s in cb) visitStmt(s);
					if (fb != null) for (s in fb) visitStmt(s);
				case SReturn(v, _):
					if (v != null) {
						checkVal(v);
						visitExpr(v);
					}
				case SThrow(v, _):
					checkVal(v);
					visitExpr(v);
				case SBreak(_) | SContinue(_) | SComment(_):
				case SBlock(ss, _):
					for (s in ss) visitStmt(s);
				case SExt(ext):
					switch (ext) {
						case RSLetElse(_, init, eb):
							checkVal(init);
							visitExpr(init);
							for (s in eb) visitStmt(s);
						case RSMatchArmBlock(_, g, b):
							if (g != null) visitExpr(g);
							for (s in b) visitStmt(s);
						case RSMutAssign(t, v):
							switch (t.kind) {
								case EIdent(n) if (n == paramName):
									ok = false;
									return;
								case _:
							}
							visitExpr(t);
							checkVal(v);
							visitExpr(v);
						case RSLoop(b):
							for (s in b) visitStmt(s);
						case RSExprTail(e):
							visitExpr(e);
						case RSThrowPanic(v):
							checkVal(v);
							visitExpr(v);
						case RSTryCatchPanic(tb, _, _, cb):
							for (s in tb) visitStmt(s);
							for (s in cb) visitStmt(s);
						case RSTryCatchMultiPanic(tb, cs):
							for (s in tb) visitStmt(s);
							for (c in cs) for (s in c.body) visitStmt(s);
					}
			}
		}
		for (s in body) {
			visitStmt(s);
			if (!ok) break;
		}
		return ok;
	}

	static function applyMutRefDecl(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>,
		rewriteParams:Bool = true
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DFunc(fn):
				var e = rewriteParams ? findEntry(entries, moduleName, null, true, fn.name) : null;
				DFunc(applyMutRefFunc(fn, e, moduleName, entries));
			case DClass(c):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) {
					outMethods.push(applyMutRefFunc(m, rewriteParams ? findEntry(entries, moduleName, c.name, false, m.name) : null, moduleName, entries));
				}
				var outStatic:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in c.staticMethods) {
					outStatic.push(applyMutRefFunc(sm, rewriteParams ? findEntry(entries, moduleName, c.name, true, sm.name) : null, moduleName, entries));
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
					ctor: c.ctor != null ? applyMutRefFunc(c.ctor, null, moduleName, entries) : null,
					fields: c.fields,
					methods: outMethods,
					statics: c.statics,
					staticMethods: outStatic,
					span: c.span
				});
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					outMethods.push(applyMutRefFunc(m, rewriteParams ? findEntry(entries, moduleName, typeName, m.isStatic, m.name) : null, moduleName, entries));
				}
				DExt(RDImplBlock(typeName, typeParams, outMethods, consts));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, applyMutRefDecl(moduleName, inner, entries, rewriteParams)));
			case _:
				decl;
		};
	}

	static function applyMutRefFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entry:Null<RewriteEntry>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var outParams:Array<TParam<RustTyExt>> = [];
		var mutRefNames:Array<String> = [];
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (entry != null && containsInt(entry.rewrittenParams, i)) {
				mutRefNames.push(p.name);
				var alreadyMutRef = switch (p.ty) {
					case TTyExt(RTRef(true, _, _)): true;
					case _: false;
				};
				if (alreadyMutRef) {
					outParams.push(p);
				} else {
					outParams.push({
						name: p.name,
						label: p.label,
						ty: TTyExt(RTRef(true, null, p.ty)),
						isMutable: false,
						isOptional: p.isOptional,
						isInout: p.isInout,
						defaultExpr: p.defaultExpr,
						span: p.span
					});
				}
			} else {
				switch (p.ty) {
					case TTyExt(RTRef(true, _, _)): mutRefNames.push(p.name);
					case _:
				}
				outParams.push(p);
			}
			i = i + 1;
		}
		var rwStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>->TStmt<RustStmtExt, RustExprExt, RustTyExt> = null;
		function rwExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
			var kind:TExprKind<RustStmtExt, RustExprExt, RustTyExt> = switch (e.kind) {
				case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): e.kind;
				case EField(r, n): EField(rwExpr(r), n);
				case EIndex(r, idx): EIndex(rwExpr(r), rwExpr(idx));
				case ECall(target, args):
					var outTarget = switch (target) {
						case TCTMethod(r, n): TCTMethod(rwExpr(r), n);
						case TCTClosure(c): TCTClosure(rwExpr(c));
						case _: target;
					};
					var ce:Null<RewriteEntry> = switch (outTarget) {
						case TCTFreeFunc(n, mn): findEntry(entries, mn != null ? mn : moduleName, null, true, n);
						case TCTStaticMethod(tn, n): findEntry(entries, null, tn, true, n);
						case TCTMethod(_, n): findUniqueMethodEntry(entries, n);
						case _: null;
					};
					var outArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
					var ai = 0;
					while (ai < args.length) {
						var ra = rwExpr(args[ai]);
						if (ce != null && containsInt(ce.rewrittenParams, ai)) {
							outArgs.push(wrapMutRefArg(ra, mutRefNames));
						} else {
							outArgs.push(ra);
						}
						ai = ai + 1;
					}
					ECall(outTarget, outArgs);
				case EUnary(op, x): EUnary(op, rwExpr(x));
				case EBinary(op, l, r): EBinary(op, rwExpr(l), rwExpr(r));
				case EArrayLit(es): EArrayLit([for (x in es) rwExpr(x)]);
				case ETupleLit(es): ETupleLit([for (x in es) rwExpr(x)]);
				case ERecordLit(tn, fs): ERecordLit(tn, [for (f in fs) {name: f.name, value: rwExpr(f.value)}]);
				case ECond(c, t, el): ECond(rwExpr(c), rwExpr(t), rwExpr(el));
				case ECast(inner, tt, ck): ECast(rwExpr(inner), tt, ck);
				case ELambda(ps, rt, bk):
					var nb = switch (bk) {
						case TLBExpr(x): TLBExpr(rwExpr(x));
						case TLBBlock(ss): TLBBlock([for (s in ss) rwStmt(s)]);
					};
					ELambda(ps, rt, nb);
				case EBlockExpr(ss, tail): EBlockExpr([for (s in ss) rwStmt(s)], tail != null ? rwExpr(tail) : null);
				case EExt(ext):
					EExt(switch (ext) {
						case RERef(m, x): RERef(m, rwExpr(x));
						case REDeref(x): REDeref(rwExpr(x));
						case REClone(x): REClone(rwExpr(x));
						case REMoveClosure(ps, rt, ss): REMoveClosure(ps, rt, [for (s in ss) rwStmt(s)]);
						case RETryOp(x): RETryOp(rwExpr(x));
						case RERcRefCellNew(x): RERcRefCellNew(rwExpr(x));
						case REBorrowCall(x, m): REBorrowCall(rwExpr(x), m);
						case REVecMacro(es): REVecMacro([for (x in es) rwExpr(x)]);
						case RESliceLit(es): RESliceLit([for (x in es) rwExpr(x)]);
						case REVecWithCapacity(cap): REVecWithCapacity(rwExpr(cap));
						case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) rwExpr(a)]);
						case REMatchArm(subj, arms):
							REMatchArm(rwExpr(subj), [for (a in arms) {pat: a.pat, guard: a.guard != null ? rwExpr(a.guard) : null, value: rwExpr(a.value)}]);
						case REIfExpr(c, t, el): REIfExpr(rwExpr(c), rwExpr(t), rwExpr(el));
						case REStructLit(tn, fs, sp):
							REStructLit(tn, [for (f in fs) {name: f.name, value: rwExpr(f.value)}], sp != null ? rwExpr(sp) : null);
						case REPathCall(segs, args):
							var ce:Null<RewriteEntry> = null;
							if (segs.length >= 2) {
								ce = findEntry(entries, null, segs[segs.length - 2], true, segs[segs.length - 1]);
							} else if (segs.length == 1) {
								ce = findEntry(entries, moduleName, null, true, segs[0]);
							}
							var outArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
							var ai = 0;
							while (ai < args.length) {
								var ra = rwExpr(args[ai]);
								if (ce != null && containsInt(ce.rewrittenParams, ai)) {
									outArgs.push(wrapMutRefArg(ra, mutRefNames));
								} else {
									outArgs.push(ra);
								}
								ai = ai + 1;
							}
							REPathCall(segs, outArgs);
						case REUnsafe(ss): REUnsafe([for (s in ss) rwStmt(s)]);
						case REBoxNew(x): REBoxNew(rwExpr(x));
						case REStructEnumMatch(subj, arms):
							REStructEnumMatch(rwExpr(subj), [for (a in arms) {enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: rwExpr(a.value)}]);
						case REStaticMutexGet(n): REStaticMutexGet(n);
						case REStaticMutexSet(n, v): REStaticMutexSet(n, rwExpr(v));
						case REBlockUnit(ss): REBlockUnit([for (s in ss) rwStmt(s)]);
					});
			};
			return {kind: kind, ty: e.ty, span: e.span};
		}
		rwStmt = function(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (s) {
				case SLocal(n, ty, m, init, sp): SLocal(n, ty, m, init != null ? rwExpr(init) : null, sp);
				case SAssign(t, op, v, sp): SAssign(rwExpr(t), op, rwExpr(v), sp);
				case SExpr(e, sp): SExpr(rwExpr(e), sp);
				case SIf(c, t, el, sp): SIf(rwExpr(c), [for (x in t) rwStmt(x)], el != null ? [for (x in el) rwStmt(x)] : null, sp);
				case SWhile(c, b, sp): SWhile(rwExpr(c), [for (x in b) rwStmt(x)], sp);
				case SDoWhile(b, c, sp): SDoWhile([for (x in b) rwStmt(x)], rwExpr(c), sp);
				case SForIter(n, it, b, sp): SForIter(n, rwExpr(it), [for (x in b) rwStmt(x)], sp);
				case SForRange(n, st, en, inc, b, sp): SForRange(n, rwExpr(st), rwExpr(en), inc, [for (x in b) rwStmt(x)], sp);
				case SSwitch(subj, arms, def, sp):
					SSwitch(rwExpr(subj), [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? rwExpr(a.guard) : null, body: [for (x in a.body) rwStmt(x)]}], def != null ? [for (x in def) rwStmt(x)] : null, sp);
				case STryCatch(tb, en, ct, cb, fb, sp):
					STryCatch([for (x in tb) rwStmt(x)], en, ct, [for (x in cb) rwStmt(x)], fb != null ? [for (x in fb) rwStmt(x)] : null, sp);
				case SReturn(v, sp): SReturn(v != null ? rwExpr(v) : null, sp);
				case SThrow(v, sp): SThrow(rwExpr(v), sp);
				case SBreak(_) | SContinue(_) | SComment(_): s;
				case SBlock(ss, sp): SBlock([for (x in ss) rwStmt(x)], sp);
				case SExt(ext):
					SExt(switch (ext) {
						case RSLetElse(p, init, eb): RSLetElse(p, rwExpr(init), [for (x in eb) rwStmt(x)]);
						case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g != null ? rwExpr(g) : null, [for (x in b) rwStmt(x)]);
						case RSMutAssign(t, v): RSMutAssign(rwExpr(t), rwExpr(v));
						case RSLoop(b): RSLoop([for (x in b) rwStmt(x)]);
						case RSExprTail(e): RSExprTail(rwExpr(e));
						case RSThrowPanic(v): RSThrowPanic(rwExpr(v));
						case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic([for (x in tb) rwStmt(x)], en, ct, [for (x in cb) rwStmt(x)]);
						case RSTryCatchMultiPanic(tb, cs): RSTryCatchMultiPanic([for (x in tb) rwStmt(x)], [for (c in cs) {errName: c.errName, catchType: c.catchType, body: [for (x in c.body) rwStmt(x)]}]);
					});
			};
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: outParams,
			retType: fn.retType,
			body: fn.body != null ? [for (s in fn.body) rwStmt(s)] : null,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	public static function syncMutRefCallArgs(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var entries:Array<RewriteEntry> = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				collectExistingMutRefDecl(file.moduleName, decl, entries);
			}
		}
		if (entries.length == 0) {
			return prog;
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (file in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (decl in file.decls) {
				outDecls.push(applyMutRefDecl(file.moduleName, decl, entries, false));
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

	static function collectExistingMutRefDecl(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		var recordFn = function(ownerName:Null<String>, isStatic:Bool, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Void {
			var idxs:Array<Int> = [];
			var start = (!isStatic && fn.params.length > 0 && fn.params[0].name == "self") ? 1 : 0;
			var pi = start;
			while (pi < fn.params.length) {
				var isMutRef = switch (fn.params[pi].ty) {
					case TTyExt(RTRef(isMut, _, _)): isMut || fn.params[pi].isMutable;
					case _: false;
				};
				if (isMutRef) {
					idxs.push(pi - start);
				}
				pi = pi + 1;
			}
			if (idxs.length > 0) {
				entries.push({
					moduleName: moduleName,
					ownerName: ownerName,
					isStatic: isStatic,
					name: fn.name,
					rewrittenParams: idxs
				});
			}
		};
		switch (decl) {
			case DFunc(fn):
				recordFn(null, true, fn);
			case DClass(c):
				for (m in c.methods) recordFn(c.name, false, m);
				for (sm in c.staticMethods) recordFn(c.name, true, sm);
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) recordFn(typeName, m.isStatic, m);
			case DExt(RDAttr(_, inner)):
				collectExistingMutRefDecl(moduleName, inner, entries);
			case _:
		}
	}

	static function wrapMutRefArg(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		mutRefNames:Array<String>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (arg.kind) {
			case EExt(RERef(true, _)):
				arg;
			case EExt(RERef(false, inner)):
				{
					kind: EExt(RERef(true, inner)),
					ty: TTyExt(RTRef(true, null, inner.ty)),
					span: arg.span
				};
			case EIdent(n) if (mutRefNames.indexOf(n) >= 0):
				arg;
			case EExt(REClone(inner)):
				{
					kind: EExt(RERef(true, inner)),
					ty: TTyExt(RTRef(true, null, inner.ty)),
					span: arg.span
				};
			case _:
				{
					kind: EExt(RERef(true, arg)),
					ty: TTyExt(RTRef(true, null, arg.ty)),
					span: arg.span
				};
		};
	}
}

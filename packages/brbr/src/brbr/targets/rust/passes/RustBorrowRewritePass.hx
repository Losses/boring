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
	paramOffset:Int,
	rewrittenParams:Array<Int>
}

private typedef DisqualState = {
	paramName:String,
	disqualified:Bool,
	?selfOwnerName:Null<String>,
	?selfIsStatic:Bool,
	?selfFnName:String,
	?selfParamOffset:Int,
	?selfParamIndex:Int
}

/**
 * AST pass that rewrites read-only non-Copy parameters on internal/private
 * Rust functions and methods to shared borrows (`&T`), updates internal call
 * sites to pass `&arg` (stripping redundant `clone()`), and simplifies
 * `RERef(false, REClone(x))` and double shared-borrow patterns everywhere.
 */
class RustBorrowRewritePass {
	public var lastRewrittenCount:Int = 0;
	var activeTraitMethodNames:Map<String, Bool> = new Map();
	var instanceMethodNameCounts:Map<String, Int> = new Map();

	var passState:RustPassState;
	var populateByValBeforeFilter:Bool = false;

	public function new(?state:RustPassState, ?populateByVal:Bool = false) {
		this.passState = state != null ? state : new RustPassState();
		this.populateByValBeforeFilter = populateByVal;
	}

	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState,
		?populateByVal:Bool = false
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustBorrowRewritePass(state, populateByVal);
		var res = pass.runImpl(prog);
		if (state != null) state.lastBorrowRewrittenCount = pass.lastRewrittenCount;
		return res;
	}

	public static function runFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustBorrowRewritePass(state);
		var res = pass.runFileImpl(file);
		if (state != null) state.lastBorrowRewrittenCount = pass.lastRewrittenCount;
		return res;
	}

	public static function syncMutRefCallArgs(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return new RustBorrowRewritePass(state).syncMutRefCallArgsImpl(prog);
	}

	public static function rewriteLocalBorrows(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustBorrowRewritePass(state);
		var res = pass.rewriteLocalBorrowsImpl(prog);
		if (state != null) state.lastLocalBorrowCount = pass.lastLocalBorrowCount;
		return res;
	}

	public static function rewriteOptionRefParams(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return new RustBorrowRewritePass(state).rewriteOptionRefParamsImpl(prog);
	}

	public static function rewriteTraitVecParams(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		?state:RustPassState
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var pass = new RustBorrowRewritePass(state);
		var res = pass.rewriteTraitVecParamsImpl(prog);
		if (state != null) state.lastTraitVecBorrowCount = pass.lastTraitVecBorrowCount;
		return res;
	}

	public function runImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		activeTraitMethodNames = collectTraitMethodNames(prog);
		populateInstanceMethodCounts(prog);
		var entries:Array<RewriteEntry> = [];
		var i = 0;
		while (i < prog.files.length) {
			collectFileCandidates(prog.files[i], entries);
			i = i + 1;
		}
		entries = filterUniquePublicMethodEntries(prog, entries);
		activeTraitMethodNames = new Map();
		lastRewrittenCount = entries.length;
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

	public function runFileImpl(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		instanceMethodNameCounts = new Map();
		for (d in file.decls) {
			countInstanceMethodsInDecl(d, instanceMethodNameCounts);
		}
		var entries:Array<RewriteEntry> = [];
		collectFileCandidates(file, entries);
		return rewriteFile(file, entries);
	}

	function populateInstanceMethodCounts(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Void {
		instanceMethodNameCounts = new Map();
		for (f in prog.files) {
			for (d in f.decls) {
				countInstanceMethodsInDecl(d, instanceMethodNameCounts);
			}
		}
	}

	function isInternalVisibility(vis:TVisibility):Bool {
		return switch (vis) {
			case TVPrivate | TVInternal | TVPackage: true;
			case TVPublic: false;
		};
	}

	function isNonCopyCandidateType(ty:TType<RustTyExt>):Bool {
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
				var hasParam = (switch (ok) { case TTyParam(_): true; case _: false; })
					|| (switch (err) { case TTyParam(_): true; case _: false; });
				!hasParam && (isNonCopyCandidateType(ok) || isNonCopyCandidateType(err));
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

	function collectFileCandidates(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		var i = 0;
		while (i < file.decls.length) {
			collectDeclCandidates(file.moduleName, file.decls[i], entries);
			i = i + 1;
		}
	}

	function collectDeclCandidates(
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
				if (c.ctor != null && isInternalVisibility(c.ctor.visibility)) {
					maybeRecordFunc(moduleName, c.name, true, c.ctor, entries);
				}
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
				| DExt(RDImmutableRcStruct(_, _, _))
				| DInterface(_)
				| DEnum(_)
				| DConst(_)
				| DTypeAlias(_, _, _, _, _)
				| DTestSuite(_, _, _, _, _):
		}
	}

	function collectTraitMethodNames(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Map<String, Bool> {
		var names:Map<String, Bool> = new Map();
		var stdNames = [
			"to_string", "clone", "fmt", "eq", "ne", "hash", "default", "drop",
			"from", "into", "try_from", "try_into", "new", "cmp", "partial_cmp",
			"len", "is_empty", "iter", "into_iter", "next", "deref", "deref_mut",
			"as_ref", "as_mut", "borrow", "borrow_mut"
		];
		for (n in stdNames) {
			names.set(n, true);
		}
		for (f in prog.files) {
			for (d in f.decls) {
				collectTraitMethodNamesFromDecl(d, names);
			}
		}
		return names;
	}

	function collectTraitMethodNamesFromDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		names:Map<String, Bool>
	):Void {
		switch (decl) {
			case DInterface(idecl):
				for (m in idecl.methods) {
					names.set(m.name, true);
				}
			case DExt(RDTraitImpl(_, _, _, methods)):
				for (m in methods) {
					names.set(m.name, true);
				}
			case DExt(RDAttr(_, inner)):
				collectTraitMethodNamesFromDecl(inner, names);
			case _:
		}
	}

	function filterUniquePublicMethodEntries(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Array<RewriteEntry> {
		var counts:Map<String, Int> = new Map();
		for (f in prog.files) {
			for (d in f.decls) {
				countInstanceMethodsInDecl(d, counts);
			}
		}
		var out:Array<RewriteEntry> = [];
		for (e in entries) {
			if (!e.isStatic && e.ownerName != null) {
				var c = counts.exists(e.name) ? counts.get(e.name) : 0;
				if (c > 1) {
					continue;
				}
			}
			out.push(e);
		}
		return out;
	}

	function countInstanceMethodsInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		counts:Map<String, Int>
	):Void {
		switch (decl) {
			case DClass(c):
				for (m in c.methods) {
					counts.set(m.name, (counts.exists(m.name) ? counts.get(m.name) : 0) + 1);
				}
			case DExt(RDImplBlock(_, _, methods, _)):
				for (m in methods) {
					if (!m.isStatic) {
						counts.set(m.name, (counts.exists(m.name) ? counts.get(m.name) : 0) + 1);
					}
				}
			case DExt(RDAttr(_, inner)):
				countInstanceMethodsInDecl(inner, counts);
			case _:
		}
	}

	function maybeRecordFunc(
		moduleName:String,
		ownerName:Null<String>,
		isStatic:Bool,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		if (fn.body == null) {
			return;
		}
		if (!isStatic && !isInternalVisibility(fn.visibility)) {
			if (ownerName == null || activeTraitMethodNames.exists(fn.name)) {
				return;
			}
		}
		var paramOffset = (!isStatic && fn.params.length > 0 && fn.params[0].name == "self") ? 1 : 0;
		var rewrittenParams:Array<Int> = [];
		var i = paramOffset;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (!p.isMutable && !p.isInout && isNonCopyCandidateType(p.ty)) {
				if (!isParamDisqualified(p.name, fn.body, ownerName, isStatic, fn.name, paramOffset, i)) {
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
				paramOffset: paramOffset,
				rewrittenParams: rewrittenParams
			});
		}
	}

	function isParamDisqualified(
		paramName:String,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		?selfOwnerName:Null<String>,
		?selfIsStatic:Bool = false,
		?selfFnName:String,
		?selfParamOffset:Int = 0,
		?selfParamIndex:Int = -1
	):Bool {
		var state:DisqualState = {
			paramName: paramName,
			disqualified: false,
			selfOwnerName: selfOwnerName,
			selfIsStatic: selfIsStatic,
			selfFnName: selfFnName,
			selfParamOffset: selfParamOffset,
			selfParamIndex: selfParamIndex
		};
		checkStmts(body, state);
		return state.disqualified;
	}

	function checkStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		state:DisqualState
	):Void {
		var i = 0;
		while (i < stmts.length && !state.disqualified) {
			checkStmt(stmts[i], state);
			i = i + 1;
		}
	}

	function checkStmt(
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
					case RSRecFn(_, _, _, b):
						checkStmts(b, state);
				}
		}
	}

	function checkExpr(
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
					case TCTMethod(recv, methodName):
						switch (recv.kind) {
							case EIdent(n) if (n == state.paramName && isConsumingMethod(methodName)):
								state.disqualified = true;
								return;
							case _:
						}
						checkExpr(recv, state);
					case TCTClosure(callee):
						checkExpr(callee, state);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
				}
				var isSelfCall = state.selfFnName != null && isSameCallTarget(target, state.selfOwnerName, state.selfIsStatic == true, state.selfFnName);
				var selfOffset = state.selfParamOffset != null ? state.selfParamOffset : 0;
				var selfIdx = state.selfParamIndex != null ? state.selfParamIndex : -1;
				var i = 0;
				while (i < args.length && !state.disqualified) {
					if (isSelfCall && (i + selfOffset) == selfIdx && isDirectOrClonedParamIdent(args[i], state.paramName)) {
						// Self-recursive same-position passthrough stays read-only once rewritten to `&T`.
					} else {
						checkCallArg(args[i], state);
						checkExpr(args[i], state);
					}
					i = i + 1;
				}
			case EUnary(_, operand):
				checkExpr(operand, state);
			case EBinary(op, left, right):
				if (op == TBEq || op == TBNotEq) {
					var leftIsStr = left.ty != null && switch (left.ty) { case TTyScalar(TSString): true; case _: false; };
					var rightIsStr = right.ty != null && switch (right.ty) { case TTyScalar(TSString): true; case _: false; };
					if ((isDirectParamIdent(left, state.paramName) && !leftIsStr) || (isDirectParamIdent(right, state.paramName) && !rightIsStr)) {
						state.disqualified = true;
						return;
					}
				}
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
						var rcCur:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = inner;
						while (rcCur != null) {
							switch (rcCur.kind) {
								case EBlockExpr(_, tail):
									rcCur = tail;
								case EExt(REBorrowClosure(_, _, body)) | EExt(REMoveClosure(_, _, body)):
									if (stmtsMentionIdent(body, state.paramName)) {
										state.disqualified = true;
										return;
									}
									rcCur = null;
								case _:
									rcCur = null;
							}
						}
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
					case REBorrowClosure(_, _, body):
						checkStmts(body, state);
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
							checkValueMoveOrStore(arm.value, state);
							checkExpr(arm.value, state);
							i = i + 1;
						}
					case REIfExpr(cond, thenExpr, elseExpr):
						checkExpr(cond, state);
						checkValueMoveOrStore(thenExpr, state);
						checkExpr(thenExpr, state);
						if (elseExpr != null) {
							checkValueMoveOrStore(elseExpr, state);
							checkExpr(elseExpr, state);
						}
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
						var borrowsFirstArg = lastSeg == "str_char_code_at" || lastSeg == "str_char_code_at_opt" || lastSeg == "str_substr" || lastSeg == "str_substr_from" || lastSeg == "str_split" || lastSeg == "str_char_at" || lastSeg == "str_char_at_view" || lastSeg == "str_substring" || lastSeg == "str_substring_view" || lastSeg == "str_index_of" || lastSeg == "str_index_of_from" || lastSeg == "str_last_index_of" || lastSeg == "str_last_index_of_from" || lastSeg == "str_starts_with" || lastSeg == "str_ends_with" || lastSeg == "parse_float" || lastSeg == "parse_int";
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

	function checkCallArg(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		state:DisqualState
	):Void {
		switch (arg.kind) {
			case EExt(RERef(false, _)):
			case _:
				checkValueMoveOrStore(arg, state);
		}
	}

	function checkValueMoveOrStore(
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
			case EExt(RERcRefCellNew(inner)):
				checkValueMoveOrStore(inner, state);
			case EExt(REMoveClosure(_, _, body)):
				if (stmtsMentionIdent(body, state.paramName)) {
					state.disqualified = true;
				}
			case EExt(REBorrowClosure(_, _, _)):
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

	function isDirectParamIdent(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		paramName:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(name): name == paramName;
			case _: false;
		};
	}

	function isDirectOrClonedParamIdent(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		paramName:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(name): name == paramName;
			case EExt(REClone({kind: EIdent(name)})): name == paramName;
			case _: false;
		};
	}

	function isSameCallTarget(
		target:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>,
		ownerName:Null<String>,
		isStatic:Bool,
		fnName:String
	):Bool {
		if (fnName == null || fnName == "") {
			return false;
		}
		return switch (target) {
			case TCTFreeFunc(_, name):
				ownerName == null && name == fnName;
			case TCTStaticMethod(cls, methodName):
				ownerName != null && isStatic && methodName == fnName && (cls == ownerName || StringTools.endsWith(cls, "." + ownerName));
			case TCTMethod(recv, methodName):
				ownerName != null && !isStatic && methodName == fnName && switch (recv.kind) {
					case EIdent("self"): true;
					case _: false;
				};
			case _:
				false;
		};
	}

	function isConsumingMethod(methodName:String):Bool {
		return switch (methodName) {
			case "map" | "and_then" | "or_else" | "unwrap" | "unwrap_or" | "unwrap_or_else"
				| "ok_or" | "ok_or_else" | "into_iter" | "into_vec" | "into_boxed_slice"
				| "into_string" | "into_bytes":
				true;
			case _:
				false;
		};
	}

	function exprRootIdent(expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (expr.kind) {
			case EIdent(name): name;
			case EField(recv, _): exprRootIdent(recv);
			case EIndex(recv, _): exprRootIdent(recv);
			case EExt(REDeref(inner)): exprRootIdent(inner);
			case EExt(RERef(_, inner)): exprRootIdent(inner);
			case _: null;
		};
	}

	function stmtsMentionIdent(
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

	function stmtMentionsIdent(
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
					case RSRecFn(_, _, _, b):
						stmtsMentionIdent(b, name);
				};
		};
	}

	function exprMentionsIdent(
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
					case REMoveClosure(_, _, body) | REBorrowClosure(_, _, body) | REUnsafe(body) | REBlockUnit(body):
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

	function exprsMentionIdent(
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

	function findEntry(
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

	function findUniqueMethodEntry(
		entries:Array<RewriteEntry>,
		name:String
	):Null<RewriteEntry> {
		if (instanceMethodNameCounts.exists(name) && instanceMethodNameCounts.get(name) > 1) {
			return null;
		}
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

	function findFreeFuncEntry(
		entries:Array<RewriteEntry>,
		modName:Null<String>,
		callerModule:String,
		name:String
	):Null<RewriteEntry> {
		if (modName != null) {
			var exact = findEntry(entries, modName, null, true, name);
			if (exact != null) return exact;
		}
		var local = findEntry(entries, callerModule, null, true, name);
		if (local != null) return local;
		var found:Null<RewriteEntry> = null;
		var i = 0;
		while (i < entries.length) {
			var e = entries[i];
			if (e.isStatic && e.ownerName == null && e.name == name) {
				if (found != null) return null;
				found = e;
			}
			i = i + 1;
		}
		return found;
	}

	function containsInt(arr:Array<Int>, value:Int):Bool {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == value) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	function rewriteFile(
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

	function rewriteDecl(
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
					ctor: c.ctor != null ? rewriteFunc(c.ctor, findEntry(entries, moduleName, c.name, true, c.ctor.name), moduleName, entries) : null,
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
					case RDModDecl(_, _) | RDManualEqHash(_, _, _) | RDImmutableRcStruct(_, _, _):
						decl;
				};
			case DInterface(_) | DEnum(_) | DTypeAlias(_, _, _, _, _):
				decl;
		};
	}

	function rewriteField(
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

	function rewriteFunc(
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

	function rewriteStmts(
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

	function rewriteStmt(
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
					case RSRecFn(rn, rp, rr, rb):
						SExt(RSRecFn(rn, rp, rr, rewriteStmts(rb, moduleName, entries)));
				};
		};
	}

	function rewriteExpr(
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
					case TCTNew(typeName, _):
						findEntry(entries, null, typeName, true, "new");
					case TCTClosure(_):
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

	function rewriteExtExpr(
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
			case REBorrowClosure(params, retType, body):
				EExt(REBorrowClosure(params, retType, rewriteStmts(body, moduleName, entries)));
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

	function rewriteExprs(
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

	function isCopyPrimitiveTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(s): s != TSString;
			case TTyNamed(_, name, _):
				switch (name) {
					case "i8" | "i16" | "i32" | "i64" | "i128" | "isize"
						| "u8" | "u16" | "u32" | "u64" | "u128" | "usize"
						| "f32" | "f64" | "bool" | "char" | "()" | "TiqianFloat": true;
					case _: false;
				};
			case _: false;
		};
	}

	function rewriteCallArgs(
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		entry:Null<RewriteEntry>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			var rewritten = rewriteExpr(args[i], moduleName, entries);
			if (entry != null && containsInt(entry.rewrittenParams, i + entry.paramOffset) && !isCopyPrimitiveTy(rewritten.ty)) {
				out.push(borrowArg(rewritten));
			} else {
				out.push(rewritten);
			}
			i = i + 1;
		}
		return out;
	}

	function borrowArg(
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

	function isMutRefCandidateType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyArray(_, _): true;
			case TTyNullable(inner): isMutRefCandidateType(inner);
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

	function rewriteMutRefParams(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		populateInstanceMethodCounts(prog);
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
		if (populateByValBeforeFilter) {
			byValParamMap = new Map();
			for (file in prog.files) {
				for (decl in file.decls) {
					collectByValParamsDecl(file.moduleName, decl);
				}
			}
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

	function mutEntriesCount(entries:Array<RewriteEntry>):Int {
		var total = 0;
		for (e in entries) {
			total = total + e.rewrittenParams.length;
		}
		return total;
	}

	function collectMutRefDecl(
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

	function maybeRecordMutRefFunc(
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
			var selfOff = (!isStatic && fn.params.length > 0 && fn.params[0].name == "self") ? 1 : 0;
			entries.push({
				moduleName: moduleName,
				ownerName: ownerName,
				isStatic: isStatic,
				name: fn.name,
				paramOffset: selfOff,
				rewrittenParams: rewrittenParams
			});
		}
	}

	function filterMutRefDecl(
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

	function filterMutRefFunc(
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
			paramOffset: entry.paramOffset,
			rewrittenParams: keptParams
		};
	}

	function isMutRefParamValid(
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
				case EExt(REClone(_)):
					// `(&mut T).clone()` is type-safe via auto-deref in Rust and does not move the reference.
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
					var byValFlags:Null<Array<Bool>> = switch (target) {
						case TCTFreeFunc(n, mn): lookupByValParamFlags(mn != null ? mn : moduleName, null, n);
						case TCTStaticMethod(tn, n): lookupByValParamFlags(moduleName, tn, n);
						case _: null;
					};
					var ai = 0;
					while (ai < args.length && ok) {
						var a = args[ai];
						var isAllowedMutRef = callEntry != null && containsInt(callEntry.rewrittenParams, ai + callEntry.paramOffset);
						var isAllowedByValClone = byValFlags != null && ai < byValFlags.length && byValFlags[ai] && (switch (a.kind) {
							case EIdent(n) if (n == paramName): true;
							case _: false;
						});
						if (!isAllowedMutRef && !isAllowedByValClone) {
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
							| REBorrowCall(inner, _) | REBoxNew(inner):
							visitExpr(inner);
						case RERcRefCellNew(inner):
							var rcCur:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = inner;
							while (rcCur != null) {
								switch (rcCur.kind) {
									case EBlockExpr(_, tail):
										rcCur = tail;
									case EExt(REBorrowClosure(_, _, ss)) | EExt(REMoveClosure(_, _, ss)):
										if (stmtsMentionIdent(ss, paramName)) {
											ok = false;
											return;
										}
										rcCur = null;
									case _:
										rcCur = null;
								}
							}
							visitExpr(inner);
						case REMoveClosure(_, _, ss):
							if (stmtsMentionIdent(ss, paramName)) {
								ok = false;
								return;
							}
						case REBorrowClosure(_, _, ss):
							for (s in ss) visitStmt(s);
						case REUnsafe(ss) | REBlockUnit(ss):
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
							if (segments.length >= 2) {
								ce = findEntry(entries, null, segments[segments.length - 2], true, segments[segments.length - 1]);
							} else if (segments.length == 1) {
								ce = findEntry(entries, moduleName, null, true, segments[0]);
							}
							var pathByValFlags:Null<Array<Bool>> = if (segments.length >= 2) {
								lookupByValParamFlags(moduleName, segments[segments.length - 2], segments[segments.length - 1]);
							} else if (segments.length == 1) {
								lookupByValParamFlags(moduleName, null, segments[0]);
							} else {
								null;
							};
							var ai = 0;
							while (ai < args.length && ok) {
								var isAllowedMutRef = ce != null && containsInt(ce.rewrittenParams, ai);
								var isAllowedByValClone = pathByValFlags != null && ai < pathByValFlags.length && pathByValFlags[ai] && (switch (args[ai].kind) {
									case EIdent(n) if (n == paramName): true;
									case _: false;
								});
								if (!isAllowedMutRef && !isAllowedByValClone) {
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
						case RSLetElse(pat, init, eb):
							var isOptionUnwrap = switch (init.kind) {
								case EIdent(n) if (n == paramName):
									switch (pat) {
										case PEnum(_, "Some", args) if (args.length == 1):
											switch (args[0]) {
												case PBind(_, _): true;
												case _: false;
											}
										case _: false;
									}
								case _: false;
							};
							if (!isOptionUnwrap) {
								checkVal(init);
							}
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
						case RSRecFn(_, _, _, b):
							for (s in b) visitStmt(s);
					}
			}
		}
		for (s in body) {
			visitStmt(s);
			if (!ok) break;
		}
		return ok;
	}

	function applyMutRefDecl(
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

	function applyMutRefFunc(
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
					var byValFlags:Null<Array<Bool>> = switch (outTarget) {
						case TCTFreeFunc(n, mn): lookupByValParamFlags(mn != null ? mn : moduleName, null, n);
						case TCTStaticMethod(tn, n): lookupByValParamFlags(moduleName, tn, n);
						case _: null;
					};
					var outArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
					var ai = 0;
					while (ai < args.length) {
						var ra = rwExpr(args[ai]);
						if (ce != null && containsInt(ce.rewrittenParams, ai + ce.paramOffset)) {
							outArgs.push(wrapMutRefArg(ra, mutRefNames));
						} else if (byValFlags != null && ai < byValFlags.length && byValFlags[ai]) {
							outArgs.push(derefCloneIfMutRefIdent(ra, mutRefNames));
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
				case EBlockExpr(ss, tail):
					var savedMut = mutRefNames.copy();
					var rSs:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (s in ss) {
						rSs.push(rwStmt(s));
						switch (s) {
							case SLocal(ln, _, _, _, _):
								var idx = mutRefNames.indexOf(ln);
								if (idx >= 0) mutRefNames.splice(idx, 1);
							case _:
						}
					}
					var rTail = tail != null ? rwExpr(tail) : null;
					mutRefNames = savedMut;
					EBlockExpr(rSs, rTail);
				case EExt(ext):
					EExt(switch (ext) {
						case RERef(m, x):
							var rx = rwExpr(x);
							if (m) {
								switch (rx.kind) {
									case EBlockExpr(
										[SLocal("__self_cap", _, _, {kind: EExt(REClone({kind: EIdent("self") | EExt(REDeref({kind: EIdent("self")}))}))}, _)],
										{kind: EExt(REMoveClosure(ps, rt, body)), ty: cTy, span: cSpan}
									):
										var bc = CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, renameIdentInStmts(body, "__self_cap", "self"))), cTy, cSpan);
										RERef(true, bc);
									case _: RERef(m, rx);
								};
							} else {
								RERef(m, rx);
							}
						case REDeref(x): REDeref(rwExpr(x));
						case REClone(x): REClone(rwExpr(x));
						case REMoveClosure(ps, rt, ss): REMoveClosure(ps, rt, [for (s in ss) rwStmt(s)]);
						case REBorrowClosure(ps, rt, ss): REBorrowClosure(ps, rt, [for (s in ss) rwStmt(s)]);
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
							var byValFlags:Null<Array<Bool>> = if (segs.length >= 2) {
								lookupByValParamFlags(moduleName, segs[segs.length - 2], segs[segs.length - 1]);
							} else if (segs.length == 1) {
								lookupByValParamFlags(moduleName, null, segs[0]);
							} else {
								null;
							};
							var outArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
							var ai = 0;
							while (ai < args.length) {
								var ra = rwExpr(args[ai]);
								if (ce != null && containsInt(ce.rewrittenParams, ai)) {
									outArgs.push(wrapMutRefArg(ra, mutRefNames));
								} else if (byValFlags != null && ai < byValFlags.length && byValFlags[ai]) {
									outArgs.push(derefCloneIfMutRefIdent(ra, mutRefNames));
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
		function rwStmtList(ss:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
			var saved = mutRefNames.copy();
			var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (s in ss) {
				var rwS = rwStmt(s);
				out.push(rwS);
				switch (rwS) {
					case SExt(RSLetElse(p, init, _)):
						var i = mutRefNames.length - 1;
						while (i >= 0) {
							if (orPatternBinds(p, mutRefNames[i])) {
								mutRefNames.splice(i, 1);
							}
							i--;
						}
					case SLocal(ln, _, _, _, _):
						var idx = mutRefNames.indexOf(ln);
						if (idx >= 0) {
							mutRefNames.splice(idx, 1);
						}
					case _:
				}
			}
			mutRefNames = saved;
			return out;
		}
		rwStmt = function(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
			return switch (s) {
				case SLocal(n, ty, m, init, sp): SLocal(n, ty, m, init != null ? rwExpr(init) : null, sp);
				case SAssign(t, op, v, sp): SAssign(rwExpr(t), op, rwExpr(v), sp);
				case SExpr(e, sp): SExpr(rwExpr(e), sp);
				case SIf(c, t, el, sp): SIf(rwExpr(c), rwStmtList(t), el != null ? rwStmtList(el) : null, sp);
				case SWhile(c, b, sp): SWhile(rwExpr(c), rwStmtList(b), sp);
				case SDoWhile(b, c, sp): SDoWhile(rwStmtList(b), rwExpr(c), sp);
				case SForIter(n, it, b, sp): SForIter(n, rwExpr(it), rwStmtList(b), sp);
				case SForRange(n, st, en, inc, b, sp): SForRange(n, rwExpr(st), rwExpr(en), inc, rwStmtList(b), sp);
				case SSwitch(subj, arms, def, sp):
					SSwitch(rwExpr(subj), [for (a in arms) {pattern: a.pattern, guard: a.guard != null ? rwExpr(a.guard) : null, body: rwStmtList(a.body)}], def != null ? rwStmtList(def) : null, sp);
				case STryCatch(tb, en, ct, cb, fb, sp):
					STryCatch(rwStmtList(tb), en, ct, rwStmtList(cb), fb != null ? rwStmtList(fb) : null, sp);
				case SReturn(v, sp): SReturn(v != null ? rwExpr(v) : null, sp);
				case SThrow(v, sp): SThrow(rwExpr(v), sp);
				case SBreak(_) | SContinue(_) | SComment(_): s;
				case SBlock(ss, sp): SBlock(rwStmtList(ss), sp);
				case SExt(ext):
					SExt(switch (ext) {
						case RSLetElse(p, init, eb): RSLetElse(p, rwExpr(init), rwStmtList(eb));
						case RSMatchArmBlock(p, g, b): RSMatchArmBlock(p, g != null ? rwExpr(g) : null, rwStmtList(b));
						case RSMutAssign(t, v): RSMutAssign(rwExpr(t), rwExpr(v));
						case RSLoop(b): RSLoop(rwStmtList(b));
						case RSExprTail(e): RSExprTail(rwExpr(e));
						case RSThrowPanic(v): RSThrowPanic(rwExpr(v));
						case RSTryCatchPanic(tb, en, ct, cb): RSTryCatchPanic(rwStmtList(tb), en, ct, rwStmtList(cb));
						case RSTryCatchMultiPanic(tb, cs): RSTryCatchMultiPanic(rwStmtList(tb), [for (c in cs) {errName: c.errName, catchType: c.catchType, body: rwStmtList(c.body)}]);
						case RSRecFn(rn, rp, rr, rb): RSRecFn(rn, rp, rr, rwStmtList(rb));
					});
			};
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: outParams,
			retType: fn.retType,
			body: fn.body != null ? rwStmtList(fn.body) : null,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	function exprIsMutTargetOfIdent(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		var cur = e;
		while (cur != null) {
			switch (cur.kind) {
				case EIdent(n):
					return n == name;
				case EExt(REDeref(inner)) | EExt(RERef(_, inner)) | EExt(REClone(inner)) | EExt(REBorrowCall(inner, _)):
					cur = inner;
				case EExt(REMatchArm(subj, _)):
					cur = subj;
				case _:
					return false;
			}
		}
		return false;
	}

	function exprMutRefBorrowsIdent(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EExt(RERef(true, inner)):
				var cur = inner;
				while (cur != null) {
					switch (cur.kind) {
						case EExt(REClone(x)) | EField(x, _):
							cur = x;
						case ECall(TCTFreeFunc(fn, _), args) if ((fn == "Some" || fn == "Option::Some") && args.length == 1):
							cur = args[0];
						case EExt(REStructLit("Option::Some", fs, null)) if (fs.length == 1):
							cur = fs[0].value;
						case _:
							break;
					}
				}
				switch (cur.kind) {
					case EIdent(n) if (n == name): true;
					case _: exprMutRefBorrowsIdent(inner, name);
				}
			case EExt(RERef(false, inner)) | EExt(REDeref(inner)) | EExt(RETryOp(inner)) | EExt(REClone(inner)) | EExt(REBoxNew(inner)) | EExt(RERcRefCellNew(inner)):
				exprMutRefBorrowsIdent(inner, name);
			case EExt(REPathCall(_, args)) | EExt(REVecMacro(args)) | EExt(REFormatMacro(_, args)) | EArrayLit(args) | ETupleLit(args):
				var found = false;
				for (a in args) if (exprMutRefBorrowsIdent(a, name)) { found = true; break; }
				found;
			case EExt(REMatchArm(subj, arms)):
				var found = exprMutRefBorrowsIdent(subj, name);
				if (!found) for (a in arms) if (exprMutRefBorrowsIdent(a.value, name)) { found = true; break; }
				found;
			case EExt(REStructEnumMatch(subj, arms)):
				var found = exprMutRefBorrowsIdent(subj, name);
				if (!found) for (a in arms) if (exprMutRefBorrowsIdent(a.value, name)) { found = true; break; }
				found;
			case EExt(REIfExpr(c, t, el)):
				exprMutRefBorrowsIdent(c, name) || exprMutRefBorrowsIdent(t, name) || (el != null && exprMutRefBorrowsIdent(el, name));
			case EExt(REBlockUnit(ss)):
				stmtsMutRefBorrowIdent(ss, name);
			case EExt(REUnsafe(ss)):
				stmtsMutRefBorrowIdent(ss, name);
			case EExt(REStructLit(_, fs, sp)):
				var found = sp != null && exprMutRefBorrowsIdent(sp, name);
				if (!found) for (f in fs) if (exprMutRefBorrowsIdent(f.value, name)) { found = true; break; }
				found;
			case EExt(REStaticMutexSet(_, v)):
				exprMutRefBorrowsIdent(v, name);
			case ECall(target, args):
				var found = switch (target) {
					case TCTMethod(r, mn):
						var recvName:Null<String> = r.ty == null ? null : switch (r.ty) {
							case TTyNamed(_, n, _): n;
							case TTyExt(RTRef(_, _, TTyNamed(_, n, _))): n;
							case _: null;
						};
						var isMutMethod = if (recvName == "SortedMapTable" || recvName == "SortedSetTable") {
							false;
						} else if (recvName != null && (passState.mutSelfMethods == null || !passState.mutSelfMethods.exists(recvName + "." + mn))) {
							RustMutInferPass.isMutatingMethod(mn);
						} else if (recvName != null) {
							true;
						} else {
							RustMutInferPass.isAnyMutSelfMethodName(mn, passState.mutSelfMethods);
						};
						exprMutRefBorrowsIdent(r, name) || (
							isMutMethod
							&& exprIsMutTargetOfIdent(r, name)
						);
					case TCTClosure(c): exprMutRefBorrowsIdent(c, name);
					case _: false;
				};
				if (!found) for (a in args) if (exprMutRefBorrowsIdent(a, name)) { found = true; break; }
				found;
			case EField(r, _) | EUnary(_, r) | ECast(r, _, _): exprMutRefBorrowsIdent(r, name);
			case EIndex(r, idx) | EBinary(_, r, idx): exprMutRefBorrowsIdent(r, name) || exprMutRefBorrowsIdent(idx, name);
			case ECond(c, t, el): exprMutRefBorrowsIdent(c, name) || exprMutRefBorrowsIdent(t, name) || exprMutRefBorrowsIdent(el, name);
			case ERecordLit(_, fs):
				var found = false;
				for (f in fs) if (exprMutRefBorrowsIdent(f.value, name)) { found = true; break; }
				found;
			case ELambda(_, _, bk):
				switch (bk) {
					case TLBExpr(x): exprMutRefBorrowsIdent(x, name);
					case TLBBlock(ss): stmtsMutRefBorrowIdent(ss, name);
				}
			case EBlockExpr(ss, tail):
				stmtsMutRefBorrowIdent(ss, name) || (tail != null && exprMutRefBorrowsIdent(tail, name));
			case _: false;
		};
	}

	function stmtsMutRefBorrowIdent(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			var hit = switch (s) {
				case SLocal(_, _, _, init, _): init != null && exprMutRefBorrowsIdent(init, name);
				case SAssign(t, _, v, _): exprMutRefBorrowsIdent(t, name) || exprMutRefBorrowsIdent(v, name);
				case SExpr(e, _) | SThrow(e, _): exprMutRefBorrowsIdent(e, name);
				case SReturn(v, _): v != null && exprMutRefBorrowsIdent(v, name);
				case SIf(c, t, el, _): exprMutRefBorrowsIdent(c, name) || stmtsMutRefBorrowIdent(t, name) || (el != null && stmtsMutRefBorrowIdent(el, name));
				case SWhile(c, b, _): exprMutRefBorrowsIdent(c, name) || stmtsMutRefBorrowIdent(b, name);
				case SDoWhile(b, c, _): stmtsMutRefBorrowIdent(b, name) || exprMutRefBorrowsIdent(c, name);
				case SForIter(_, it, b, _): exprMutRefBorrowsIdent(it, name) || stmtsMutRefBorrowIdent(b, name);
				case SForRange(_, st, en, _, b, _): exprMutRefBorrowsIdent(st, name) || exprMutRefBorrowsIdent(en, name) || stmtsMutRefBorrowIdent(b, name);
				case SSwitch(subj, arms, def, _):
					var f = exprMutRefBorrowsIdent(subj, name);
					if (!f) for (a in arms) if ((a.guard != null && exprMutRefBorrowsIdent(a.guard, name)) || stmtsMutRefBorrowIdent(a.body, name)) { f = true; break; }
					f || (def != null && stmtsMutRefBorrowIdent(def, name));
				case STryCatch(tb, _, _, cb, fb, _):
					stmtsMutRefBorrowIdent(tb, name) || stmtsMutRefBorrowIdent(cb, name) || (fb != null && stmtsMutRefBorrowIdent(fb, name));
				case SBlock(ss, _): stmtsMutRefBorrowIdent(ss, name);
				case SExt(ext):
					switch (ext) {
						case RSLetElse(_, init, eb): exprMutRefBorrowsIdent(init, name) || stmtsMutRefBorrowIdent(eb, name);
						case RSMatchArmBlock(_, g, b): (g != null && exprMutRefBorrowsIdent(g, name)) || stmtsMutRefBorrowIdent(b, name);
						case RSMutAssign(t, v): exprMutRefBorrowsIdent(t, name) || exprMutRefBorrowsIdent(v, name);
						case RSLoop(b): stmtsMutRefBorrowIdent(b, name);
						case RSExprTail(e) | RSThrowPanic(e): exprMutRefBorrowsIdent(e, name);
						case RSTryCatchPanic(tb, _, _, cb): stmtsMutRefBorrowIdent(tb, name) || stmtsMutRefBorrowIdent(cb, name);
						case RSTryCatchMultiPanic(tb, cs):
							var f = stmtsMutRefBorrowIdent(tb, name);
							if (!f) for (c in cs) if (stmtsMutRefBorrowIdent(c.body, name)) { f = true; break; }
							f;
						case RSRecFn(_, _, _, b): stmtsMutRefBorrowIdent(b, name);
					}
				case SBreak(_) | SContinue(_) | SComment(_): false;
			};
			if (hit) return true;
		}
		return false;
	}

	function isMutStructUpgradeType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNamed(_, name, _):
				if (name == "" || StringTools.startsWith(name, "dyn ")) {
					false;
				} else {
					switch (name) {
						case "i8" | "i16" | "i32" | "i64" | "i128" | "isize"
							| "u8" | "u16" | "u32" | "u64" | "u128" | "usize"
							| "f32" | "f64" | "bool" | "char" | "()" | "TiqianFloat"
							| "String" | "Vec" | "Option" | "Result"
							| "Rc" | "Arc" | "RefCell" | "Cell" | "Mutex" | "Box"
							| "HashMap" | "BTreeMap" | "HashSet" | "BTreeSet"
							| "BoringOrderedMap"
							| "SortedMapTable" | "SortedSetTable":
							false;
						case _: true;
					};
				}
			case _: false;
		};
	}

	function isMutParamSafeForMutRef(
		paramName:String,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		var unsafe = false;
		var visitStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> -> Void = null;
		function exprIsBareIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
			return switch (e.kind) {
				case EIdent(n): n == paramName;
				case EExt(REClone(inner)): exprIsBareIdent(inner);
				case _: false;
			};
		}
		function visitExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (unsafe || e == null) return;
			switch (e.kind) {
				case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				case EField(r, _): visitExpr(r);
				case EIndex(r, idx): visitExpr(r); visitExpr(idx);
				case ECall(target, args):
					switch (target) {
						case TCTMethod(r, mn):
							if (exprIsBareIdent(r) && isConsumingMethod(mn)) {
								unsafe = true;
								return;
							}
							visitExpr(r);
						case TCTClosure(c): visitExpr(c);
						case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
					}
					var hasByValFlags = switch (target) {
						case TCTFreeFunc(_, _) | TCTStaticMethod(_, _): true;
						case _: false;
					};
					for (a in args) {
						if (!hasByValFlags && exprIsBareIdent(a)) {
							unsafe = true;
							return;
						}
						visitExpr(a);
					}
				case EUnary(_, op): visitExpr(op);
				case EBinary(op, l, r):
					if ((op == TBEq || op == TBNotEq) && (exprIsBareIdent(l) || exprIsBareIdent(r))) {
						unsafe = true;
						return;
					}
					visitExpr(l);
					visitExpr(r);
				case EArrayLit(es) | ETupleLit(es):
					for (x in es) {
						if (exprIsBareIdent(x)) { unsafe = true; return; }
						visitExpr(x);
					}
				case ERecordLit(_, fs):
					for (f in fs) {
						if (exprIsBareIdent(f.value)) { unsafe = true; return; }
						visitExpr(f.value);
					}
				case ECond(c, t, el):
					visitExpr(c); visitExpr(t); visitExpr(el);
				case ECast(inner, _, _): visitExpr(inner);
				case ELambda(_, _, bk):
					switch (bk) {
						case TLBExpr(x): visitExpr(x);
						case TLBBlock(ss): visitStmts(ss);
					}
				case EBlockExpr(ss, tail):
					visitStmts(ss);
					if (tail != null) visitExpr(tail);
				case EExt(ext):
					switch (ext) {
						case RERef(_, x) | REDeref(x) | REClone(x) | RETryOp(x) | REVecWithCapacity(x):
							visitExpr(x);
						case RERcRefCellNew(x) | REBoxNew(x):
							if (exprIsBareIdent(x)) { unsafe = true; return; }
							visitExpr(x);
						case REBorrowCall(x, _): visitExpr(x);
						case REMoveClosure(params, _, ss):
							var shadowed = false;
							for (p in params) if (p.name == paramName) { shadowed = true; break; }
							if (!shadowed && stmtsMentionIdent(ss, paramName)) {
								unsafe = true;
								return;
							}
						case REBorrowClosure(_, _, ss): visitStmts(ss);
						case REVecMacro(es) | RESliceLit(es):
							for (x in es) {
								if (exprIsBareIdent(x)) { unsafe = true; return; }
								visitExpr(x);
							}
						case REFormatMacro(_, args):
							for (a in args) visitExpr(a);
						case REPathCall(_, args):
							for (a in args) {
								if (exprIsBareIdent(a)) { unsafe = true; return; }
								visitExpr(a);
							}
						case REMatchArm(subj, arms):
							visitExpr(subj);
							for (a in arms) {
								if (a.guard != null) visitExpr(a.guard);
								visitExpr(a.value);
							}
						case REIfExpr(c, t, el):
							visitExpr(c); visitExpr(t); visitExpr(el);
						case REStructLit(_, fs, sp):
							for (f in fs) {
								if (exprIsBareIdent(f.value)) { unsafe = true; return; }
								visitExpr(f.value);
							}
							if (sp != null) visitExpr(sp);
						case REUnsafe(ss) | REBlockUnit(ss): visitStmts(ss);
						case REStructEnumMatch(subj, arms):
							visitExpr(subj);
							for (a in arms) visitExpr(a.value);
						case REStaticMutexGet(_):
						case REStaticMutexSet(_, v):
							if (exprIsBareIdent(v)) { unsafe = true; return; }
							visitExpr(v);
					}
			}
		}
		visitStmts = function(ss:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
			for (s in ss) {
				if (unsafe) return;
				switch (s) {
					case SLocal(ln, _, _, init, _):
						if (init != null) {
							var isShadowClone = ln == paramName && switch (init.kind) {
								case EExt(REClone({kind: EIdent(n)})) if (n == paramName): true;
								case _: false;
							};
							if (isShadowClone) {
								return;
							}
							if (exprIsBareIdent(init)) { unsafe = true; return; }
							visitExpr(init);
						}
					case SAssign(t, _, v, _):
						switch (t.kind) {
							case EIdent(n) if (n == paramName): unsafe = true; return;
							case _:
						}
						if (exprIsBareIdent(v)) { unsafe = true; return; }
						visitExpr(t);
						visitExpr(v);
					case SExpr(e, _): visitExpr(e);
					case SReturn(v, _):
						if (v != null) {
							if (exprIsBareIdent(v)) { unsafe = true; return; }
							visitExpr(v);
						}
					case SThrow(e, _):
						if (exprIsBareIdent(e)) { unsafe = true; return; }
						visitExpr(e);
					case SIf(c, t, el, _):
						visitExpr(c);
						visitStmts(t);
						if (el != null) visitStmts(el);
					case SWhile(c, b, _): visitExpr(c); visitStmts(b);
					case SDoWhile(b, c, _): visitStmts(b); visitExpr(c);
					case SForIter(_, it, b, _): visitExpr(it); visitStmts(b);
					case SForRange(_, st, en, _, b, _): visitExpr(st); visitExpr(en); visitStmts(b);
					case SSwitch(subj, arms, def, _):
						visitExpr(subj);
						for (a in arms) {
							if (a.guard != null) visitExpr(a.guard);
							visitStmts(a.body);
						}
						if (def != null) visitStmts(def);
					case STryCatch(tb, _, _, cb, fb, _):
						visitStmts(tb);
						visitStmts(cb);
						if (fb != null) visitStmts(fb);
					case SBlock(bs, _): visitStmts(bs);
					case SExt(ext):
						switch (ext) {
							case RSLetElse(_, init, eb): visitExpr(init); visitStmts(eb);
							case RSMatchArmBlock(_, g, b): if (g != null) visitExpr(g); visitStmts(b);
							case RSMutAssign(t, v):
								switch (t.kind) {
									case EIdent(n) if (n == paramName): unsafe = true; return;
									case _:
								}
								if (exprIsBareIdent(v)) { unsafe = true; return; }
								visitExpr(t);
								visitExpr(v);
							case RSLoop(b): visitStmts(b);
							case RSExprTail(e):
								if (exprIsBareIdent(e)) { unsafe = true; return; }
								visitExpr(e);
							case RSThrowPanic(e):
								if (exprIsBareIdent(e)) { unsafe = true; return; }
								visitExpr(e);
							case RSTryCatchPanic(tb, _, _, cb): visitStmts(tb); visitStmts(cb);
							case RSTryCatchMultiPanic(tb, cs):
								visitStmts(tb);
								for (c in cs) visitStmts(c.body);
							case RSRecFn(_, _, _, b): visitStmts(b);
						}
					case SBreak(_) | SContinue(_) | SComment(_):
				}
			}
		}
		visitStmts(body);
		return !unsafe;
	}

	function upgradeImmutRefParamsInFn(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):{ fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>, changed:Bool } {
		if (fn.body == null) return { fn: fn, changed: false };
		var changed = false;
		var outParams:Array<TParam<RustTyExt>> = [];
		for (p in fn.params) {
			switch (p.ty) {
				case TTyExt(RTRef(false, lt, inner)) if (
					(switch (inner) {
						case TTyNamed(_, "SortedMapTable" | "SortedSetTable", _): false;
						case _: true;
					})
					&& stmtsMutRefBorrowIdent(fn.body, p.name)
				):
					changed = true;
					outParams.push({
						name: p.name,
						label: p.label,
						ty: TTyExt(RTRef(true, lt, inner)),
						isMutable: true,
						isOptional: p.isOptional,
						isInout: p.isInout,
						defaultExpr: p.defaultExpr,
						span: p.span
					});
				case TTyNamed(_, _, _) if (
					p.name != "self"
					&& !p.isInout
					&& p.isMutable
					&& isMutStructUpgradeType(p.ty)
					&& stmtsMutRefBorrowIdent(fn.body, p.name)
					&& isMutParamSafeForMutRef(p.name, fn.body)
				):
					changed = true;
					outParams.push({
						name: p.name,
						label: p.label,
						ty: TTyExt(RTRef(true, null, p.ty)),
						isMutable: true,
						isOptional: p.isOptional,
						isInout: p.isInout,
						defaultExpr: p.defaultExpr,
						span: p.span
					});
				case _:
					outParams.push(p);
			}
		}
		if (!changed) return { fn: fn, changed: false };
		return {
			fn: {
				name: fn.name,
				visibility: fn.visibility,
				typeParams: fn.typeParams,
				params: outParams,
				retType: fn.retType,
				body: fn.body,
				isStatic: fn.isStatic,
				isAsync: fn.isAsync,
				isOverride: fn.isOverride,
				span: fn.span
			},
			changed: true
		};
	}

	function upgradeImmutRefParamsInDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):{ decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>, changed:Bool } {
		return switch (decl) {
			case DFunc(fn):
				var r = upgradeImmutRefParamsInFn(fn);
				{ decl: DFunc(r.fn), changed: r.changed };
			case DClass(c):
				var ch = false;
				var nm = [for (m in c.methods) { var r = upgradeImmutRefParamsInFn(m); if (r.changed) ch = true; r.fn; }];
				var nsm = [for (m in c.staticMethods) { var r = upgradeImmutRefParamsInFn(m); if (r.changed) ch = true; r.fn; }];
				{ decl: ch ? DClass({
					name: c.name, fullName: c.fullName, visibility: c.visibility, typeParams: c.typeParams,
					superType: c.superType, interfaces: c.interfaces, fields: c.fields, statics: c.statics,
					ctor: c.ctor, methods: nm, staticMethods: nsm,
					isValueType: c.isValueType, isDataClass: c.isDataClass, isFinal: c.isFinal, span: c.span
				}) : decl, changed: ch };
			case DExt(RDImplBlock(tn, tps, methods, w)):
				var ch = false;
				var nm = [for (m in methods) { var r = upgradeImmutRefParamsInFn(m); if (r.changed) ch = true; r.fn; }];
				{ decl: ch ? DExt(RDImplBlock(tn, tps, nm, w)) : decl, changed: ch };
			case DExt(RDAttr(attr, inner)):
				var r = upgradeImmutRefParamsInDecl(inner);
				{ decl: r.changed ? DExt(RDAttr(attr, r.decl)) : decl, changed: r.changed };
			case _: { decl: decl, changed: false };
		};
	}

	public function syncMutRefCallArgsImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var curFiles = prog.files;
		var iter = 0;
		while (iter < 8) {
			iter = iter + 1;
			var entries:Array<RewriteEntry> = [];
			byValParamMap = new Map();
			for (file in curFiles) {
				for (decl in file.decls) {
					collectExistingMutRefDecl(file.moduleName, decl, entries);
					collectByValParamsDecl(file.moduleName, decl);
				}
			}
			if (entries.length == 0) {
				break;
			}
			var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (file in curFiles) {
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
			curFiles = outFiles;
			var upgradedAny = false;
			var nextFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (file in curFiles) {
				var nextDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (decl in file.decls) {
					var r = upgradeImmutRefParamsInDecl(decl);
					if (r.changed) upgradedAny = true;
					nextDecls.push(r.decl);
				}
				nextFiles.push({
					moduleName: file.moduleName,
					outputPath: file.outputPath,
					isTest: file.isTest,
					headerComments: file.headerComments,
					imports: file.imports,
					requiredHelpers: file.requiredHelpers,
					decls: nextDecls
				});
			}
			curFiles = nextFiles;
			if (!upgradedAny) {
				break;
			}
		}
		return {
			target: prog.target,
			files: curFiles,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
	}

	var byValParamMap:Map<String, Array<Bool>> = new Map();

	function collectByValParamsDecl(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):Void {
		var recordFn = function(ownerName:Null<String>, isStatic:Bool, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):Void {
			var start = (!isStatic && fn.params.length > 0 && fn.params[0].name == "self") ? 1 : 0;
			var flags:Array<Bool> = [];
			var pi = start;
			while (pi < fn.params.length) {
				var isRef = switch (fn.params[pi].ty) {
					case TTyExt(RTRef(_, _, _)): true;
					case _: false;
				};
				flags.push(!isRef);
				pi = pi + 1;
			}
			var key = ownerName != null ? (ownerName + "::" + fn.name) : (moduleName + "::" + fn.name);
			byValParamMap.set(key, flags);
			if (ownerName == null) {
				byValParamMap.set("::" + fn.name, flags);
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
				collectByValParamsDecl(moduleName, inner);
			case _:
		}
	}

	function lookupByValParamFlags(
		moduleName:String,
		ownerName:Null<String>,
		name:String
	):Null<Array<Bool>> {
		if (ownerName != null) {
			var k = ownerName + "::" + name;
			if (byValParamMap.exists(k)) return byValParamMap.get(k);
		}
		var mk = moduleName + "::" + name;
		if (byValParamMap.exists(mk)) return byValParamMap.get(mk);
		var gk = "::" + name;
		if (byValParamMap.exists(gk)) return byValParamMap.get(gk);
		return null;
	}

	function derefCloneIfMutRefIdent(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		mutRefNames:Array<String>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (arg.kind) {
			case EIdent(n) if (mutRefNames.indexOf(n) >= 0):
				var deref:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
					kind: EExt(REDeref(arg)),
					ty: arg.ty,
					span: arg.span
				};
				{
					kind: EExt(REClone(deref)),
					ty: arg.ty,
					span: arg.span
				};
			case _:
				arg;
		};
	}

	function collectExistingMutRefDecl(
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
					paramOffset: 0,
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

	public static function unwrapSelfCapMoveClosure(
		expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (expr.kind) {
			case EBlockExpr(
				[SLocal("__self_cap", _, _, {kind: EExt(REClone({kind: EIdent("self") | EExt(REDeref({kind: EIdent("self")}))}))}, _)],
				{kind: EExt(REMoveClosure(ps, rt, body)), ty: cTy, span: cSpan}
			):
				var helper = new RustBorrowRewritePass();
				CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, helper.renameIdentInStmts(body, "__self_cap", "self"))), cTy, cSpan);
			case _:
				expr;
		};
	}

	function wrapMutRefArg(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		mutRefNames:Array<String>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (arg.kind) {
			case EExt(RERef(true, inner)):
				switch (inner.kind) {
					case EBlockExpr(
						[SLocal("__self_cap", _, _, {kind: EExt(REClone({kind: EIdent("self") | EExt(REDeref({kind: EIdent("self")}))}))}, _)],
						{kind: EExt(REMoveClosure(ps, rt, body)), ty: cTy, span: cSpan}
					):
						var bc = CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, renameIdentInStmts(body, "__self_cap", "self"))), cTy, cSpan);
						{
							kind: EExt(RERef(true, bc)),
							ty: arg.ty,
							span: arg.span
						};
					case _: arg;
				};
			case EExt(RERef(false, inner)):
				{
					kind: EExt(RERef(true, inner)),
					ty: TTyExt(RTRef(true, null, inner.ty)),
					span: arg.span
				};
			case EIdent(n) if (mutRefNames.indexOf(n) >= 0):
				arg;
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIdent(n) if (mutRefNames.indexOf(n) >= 0):
						inner;
					case _:
						{
							kind: EExt(RERef(true, inner)),
							ty: TTyExt(RTRef(true, null, inner.ty)),
							span: arg.span
						};
				};
			case EBlockExpr(
				[SLocal("__self_cap", _, _, {kind: EExt(REClone({kind: EIdent("self") | EExt(REDeref({kind: EIdent("self")}))}))}, _)],
				{kind: EExt(REMoveClosure(ps, rt, body)), ty: cTy, span: cSpan}
			):
				var bc = CoreAst.mkExpr(EExt(REBorrowClosure(ps, rt, renameIdentInStmts(body, "__self_cap", "self"))), cTy, cSpan);
				{
					kind: EExt(RERef(true, bc)),
					ty: TTyExt(RTRef(true, null, cTy)),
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

	function renameIdentInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		fromName:String,
		toName:String
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) renameIdentInStmt(s, fromName, toName)];
	}

	function renameIdentInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		fromName:String,
		toName:String
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? renameIdentInExpr(init, fromName, toName) : null, sp);
			case SExpr(e, sp):
				SExpr(renameIdentInExpr(e, fromName, toName), sp);
			case SReturn(e, sp):
				SReturn(e != null ? renameIdentInExpr(e, fromName, toName) : null, sp);
			case SThrow(e, sp):
				SThrow(renameIdentInExpr(e, fromName, toName), sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(renameIdentInExpr(lhs, fromName, toName), op, renameIdentInExpr(rhs, fromName, toName), sp);
			case SIf(c, tb, eb, sp):
				SIf(renameIdentInExpr(c, fromName, toName), renameIdentInStmts(tb, fromName, toName), eb != null ? renameIdentInStmts(eb, fromName, toName) : null, sp);
			case SWhile(c, body, sp):
				SWhile(renameIdentInExpr(c, fromName, toName), renameIdentInStmts(body, fromName, toName), sp);
			case SDoWhile(body, c, sp):
				SDoWhile(renameIdentInStmts(body, fromName, toName), renameIdentInExpr(c, fromName, toName), sp);
			case SForIter(n, it, body, sp):
				SForIter(n, renameIdentInExpr(it, fromName, toName), n == fromName ? body : renameIdentInStmts(body, fromName, toName), sp);
			case SForRange(n, st, en, inc, body, sp):
				SForRange(n, renameIdentInExpr(st, fromName, toName), renameIdentInExpr(en, fromName, toName), inc, n == fromName ? body : renameIdentInStmts(body, fromName, toName), sp);
			case SSwitch(subj, arms, def, sp):
				var outArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in arms) {
					var bound = orPatternBinds(a.pattern, fromName);
					outArms.push({
						pattern: a.pattern,
						guard: bound || a.guard == null ? a.guard : renameIdentInExpr(a.guard, fromName, toName),
						body: bound ? a.body : renameIdentInStmts(a.body, fromName, toName)
					});
				}
				SSwitch(renameIdentInExpr(subj, fromName, toName), outArms, def != null ? renameIdentInStmts(def, fromName, toName) : null, sp);
			case STryCatch(tb, en, et, cb, fin, sp):
				STryCatch(renameIdentInStmts(tb, fromName, toName), en, et, en == fromName ? cb : renameIdentInStmts(cb, fromName, toName), fin != null ? renameIdentInStmts(fin, fromName, toName) : null, sp);
			case SBlock(body, sp):
				SBlock(renameIdentInStmts(body, fromName, toName), sp);
			case SBreak(_) | SContinue(_) | SComment(_): s;
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, renameIdentInExpr(init, fromName, toName), renameIdentInStmts(eb, fromName, toName)));
			case SExt(RSMatchArmBlock(pat, g, b)):
				var bound = orPatternBinds(pat, fromName);
				SExt(RSMatchArmBlock(pat, bound || g == null ? g : renameIdentInExpr(g, fromName, toName), bound ? b : renameIdentInStmts(b, fromName, toName)));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(renameIdentInExpr(t, fromName, toName), renameIdentInExpr(v, fromName, toName)));
			case SExt(RSLoop(b)):
				SExt(RSLoop(renameIdentInStmts(b, fromName, toName)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(renameIdentInExpr(e, fromName, toName)));
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(renameIdentInExpr(e, fromName, toName)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic(renameIdentInStmts(tb, fromName, toName), en, ct, en == fromName ? cb : renameIdentInStmts(cb, fromName, toName)));
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				var nc:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
				for (c in catches) {
					nc.push({errName: c.errName, catchType: c.catchType, body: c.errName == fromName ? c.body : renameIdentInStmts(c.body, fromName, toName)});
				}
				SExt(RSTryCatchMultiPanic(renameIdentInStmts(tb, fromName, toName), nc));
			case SExt(RSRecFn(fnName, params, retTy, body)):
				var shadowed = fnName == fromName;
				if (!shadowed) {
					for (p in params) if (p.name == fromName) shadowed = true;
				}
				SExt(RSRecFn(fnName, params, retTy, shadowed ? body : renameIdentInStmts(body, fromName, toName)));
		};
	}

	function renameIdentInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		fromName:String,
		toName:String
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var k = switch (e.kind) {
			case EIdent(n) if (n == fromName): EIdent(toName);
			case EField(obj, f): EField(renameIdentInExpr(obj, fromName, toName), f);
			case ECall(t, args):
				var rt = switch (t) {
					case TCTMethod(recv, m): TCTMethod(renameIdentInExpr(recv, fromName, toName), m);
					case TCTClosure(cl): TCTClosure(renameIdentInExpr(cl, fromName, toName));
					case other: other;
				};
				ECall(rt, [for (a in args) renameIdentInExpr(a, fromName, toName)]);
			case EBinary(op, l, r): EBinary(op, renameIdentInExpr(l, fromName, toName), renameIdentInExpr(r, fromName, toName));
			case EUnary(op, inner): EUnary(op, renameIdentInExpr(inner, fromName, toName));
			case EIndex(arr, idx): EIndex(renameIdentInExpr(arr, fromName, toName), renameIdentInExpr(idx, fromName, toName));
			case EArrayLit(elems): EArrayLit([for (el in elems) renameIdentInExpr(el, fromName, toName)]);
			case ETupleLit(elems): ETupleLit([for (el in elems) renameIdentInExpr(el, fromName, toName)]);
			case ERecordLit(tn, fields):
				var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) nf.push({name: f.name, value: renameIdentInExpr(f.value, fromName, toName)});
				ERecordLit(tn, nf);
			case ECond(c, t, f): ECond(renameIdentInExpr(c, fromName, toName), renameIdentInExpr(t, fromName, toName), renameIdentInExpr(f, fromName, toName));
			case ECast(inner, ty, ck): ECast(renameIdentInExpr(inner, fromName, toName), ty, ck);
			case ELambda(ps, rt, body):
				var shadowed = false;
				for (p in ps) if (p.name == fromName) shadowed = true;
				if (shadowed) e.kind else ELambda(ps, rt, switch (body) {
					case TLBExpr(be): TLBExpr(renameIdentInExpr(be, fromName, toName));
					case TLBBlock(bs): TLBBlock(renameIdentInStmts(bs, fromName, toName));
				});
			case EBlockExpr(ss, tail): EBlockExpr(renameIdentInStmts(ss, fromName, toName), tail != null ? renameIdentInExpr(tail, fromName, toName) : null);
			case EExt(ext):
				EExt(switch (ext) {
					case RERef(isMut, inner): RERef(isMut, renameIdentInExpr(inner, fromName, toName));
					case REDeref(inner): REDeref(renameIdentInExpr(inner, fromName, toName));
					case REClone(inner): REClone(renameIdentInExpr(inner, fromName, toName));
					case RETryOp(inner): RETryOp(renameIdentInExpr(inner, fromName, toName));
					case REBorrowCall(inner, m): REBorrowCall(renameIdentInExpr(inner, fromName, toName), m);
					case RERcRefCellNew(inner): RERcRefCellNew(renameIdentInExpr(inner, fromName, toName));
					case REBoxNew(inner): REBoxNew(renameIdentInExpr(inner, fromName, toName));
					case REVecWithCapacity(inner): REVecWithCapacity(renameIdentInExpr(inner, fromName, toName));
					case REVecMacro(elems): REVecMacro([for (el in elems) renameIdentInExpr(el, fromName, toName)]);
					case RESliceLit(elems): RESliceLit([for (el in elems) renameIdentInExpr(el, fromName, toName)]);
					case REFormatMacro(fmt, args): REFormatMacro(fmt, [for (a in args) renameIdentInExpr(a, fromName, toName)]);
					case REPathCall(p, args): REPathCall(p, [for (a in args) renameIdentInExpr(a, fromName, toName)]);
					case REStructLit(sn, fields, spread):
						var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (f in fields) nf.push({name: f.name, value: renameIdentInExpr(f.value, fromName, toName)});
						REStructLit(sn, nf, spread != null ? renameIdentInExpr(spread, fromName, toName) : null);
					case REMatchArm(subj, arms):
						var na:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
						for (a in arms) {
							var bound = orPatternBinds(a.pat, fromName);
							na.push({
								pat: a.pat,
								guard: bound || a.guard == null ? a.guard : renameIdentInExpr(a.guard, fromName, toName),
								value: bound ? a.value : renameIdentInExpr(a.value, fromName, toName)
							});
						}
						REMatchArm(renameIdentInExpr(subj, fromName, toName), na);
					case REStructEnumMatch(subj, arms):
						var na:Array<brbr.targets.rust.ast.RustExt.RustStructEnumArm> = [];
						for (a in arms) {
							var bound = false;
							for (f in a.fields) if (f.bind == fromName) bound = true;
							na.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: bound ? a.value : renameIdentInExpr(a.value, fromName, toName)});
						}
						REStructEnumMatch(renameIdentInExpr(subj, fromName, toName), na);
					case REIfExpr(c, t, f): REIfExpr(renameIdentInExpr(c, fromName, toName), renameIdentInExpr(t, fromName, toName), renameIdentInExpr(f, fromName, toName));
					case REMoveClosure(ps, rt, body):
						var shadowed = false;
						for (p in ps) if (p.name == fromName) shadowed = true;
						REMoveClosure(ps, rt, shadowed ? body : renameIdentInStmts(body, fromName, toName));
					case REBorrowClosure(ps, rt, body):
						var shadowed = false;
						for (p in ps) if (p.name == fromName) shadowed = true;
						REBorrowClosure(ps, rt, shadowed ? body : renameIdentInStmts(body, fromName, toName));
					case REUnsafe(body): REUnsafe(renameIdentInStmts(body, fromName, toName));
					case REBlockUnit(body): REBlockUnit(renameIdentInStmts(body, fromName, toName));
					case REStaticMutexSet(n, v): REStaticMutexSet(n, renameIdentInExpr(v, fromName, toName));
					case REStaticMutexGet(_): ext;
				});
			case other: other;
		};
		return CoreAst.mkExpr(k, e.ty, e.span);
	}

	public var lastLocalBorrowCount:Int = 0;

	public function rewriteLocalBorrowsImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		lastLocalBorrowCount = 0;
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (d in f.decls) {
				outDecls.push(lbRewriteDecl(d));
			}
			outFiles.push({
				moduleName: f.moduleName,
				outputPath: f.outputPath,
				isTest: f.isTest,
				headerComments: f.headerComments,
				imports: f.imports,
				requiredHelpers: f.requiredHelpers,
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

	function lbRewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DFunc(fn):
				DFunc(lbRewriteFunc(fn));
			case DClass(c):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) methods.push(lbRewriteFunc(m));
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in c.staticMethods) staticMethods.push(lbRewriteFunc(sm));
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
					ctor: c.ctor == null ? null : lbRewriteFunc(c.ctor),
					fields: c.fields,
					methods: methods,
					statics: c.statics,
					staticMethods: staticMethods,
					span: c.span
				});
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) outMethods.push(lbRewriteFunc(m));
				DExt(RDImplBlock(typeName, typeParams, outMethods, consts));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) outMethods.push(lbRewriteFunc(m));
				DExt(RDTraitImpl(traitName, typeName, typeParams, outMethods));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, lbRewriteDecl(inner)));
			case _:
				decl;
		};
	}

	function lbRewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		var inScope = new Map<String, Bool>();
		for (p in fn.params) {
			inScope.set(p.name, true);
		}
		var newBody = lbRewriteStmts(fn.body, inScope);
		return {
			name: fn.name,
			visibility: fn.visibility,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: newBody,
			span: fn.span
		};
	}

	function lbIsEligibleType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString | TSBytes): true;
			case TTyArray(_, _): true;
			case TTyNamed(_, _, _): true;
			case _: false;
		};
	}

	function lbUnwrapClone(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(REClone(inner)): lbUnwrapClone(inner);
			case _: e;
		};
	}

	function lbPurePlaceRoot(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Null<String> {
		return switch (e.kind) {
			case EIdent(n):
				if (passState.lazyLockStatics.exists(n)
					|| passState.threadLocalStatics.exists(n)) {
					null;
				} else {
					n;
				}
			case EField(recv, _): lbPurePlaceRoot(recv);
			case EExt(REDeref(inner)): lbPurePlaceRoot(inner);
			case EIndex(recv, idx):
				var isSimpleIdx = switch (idx.kind) {
					case EIdent(_) | ELit(_) | ECast(_, _, _) | EBinary(_, _, _) | EBlockExpr(_, _): true;
					case _: false;
				};
				isSimpleIdx ? lbPurePlaceRoot(recv) : null;
			case _: null;
		};
	}

	function lbIsReadOnlyMethod(m:String):Bool {
		return switch (m) {
			case "len" | "size" | "is_empty" | "is_some" | "is_none"
				| "has" | "get" | "at" | "key_at" | "value_at"
				| "contains" | "contains_key" | "as_str" | "as_bytes"
				| "encode_utf16" | "to_string" | "clone" | "iter"
				| "borrow" | "starts_with" | "ends_with":
				true;
			case _:
				false;
		};
	}

	function lbIsRootMutatedInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		root:String
	):Bool {
		for (s in stmts) {
			if (lbIsRootMutatedInStmt(s, root)) return true;
		}
		return false;
	}

	function lbIsBareRootMove(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		root:String
	):Bool {
		return switch (e.kind) {
			case EIdent(id): id == root;
			case _: false;
		};
	}

	function lbIsRootMutatedInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		root:String
	):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _):
				init != null && (lbIsBareRootMove(init, root) || lbIsRootMutatedInExpr(init, root));
			case SAssign(target, _, value, _):
				exprRootIdent(target) == root || lbIsRootMutatedInExpr(target, root) || lbIsBareRootMove(value, root) || lbIsRootMutatedInExpr(value, root);
			case SExpr(e, _): lbIsRootMutatedInExpr(e, root);
			case SReturn(v, _): v != null && (lbIsBareRootMove(v, root) || lbIsRootMutatedInExpr(v, root));
			case SThrow(v, _): lbIsRootMutatedInExpr(v, root);
			case SIf(c, tb, eb, _):
				lbIsRootMutatedInExpr(c, root) || lbIsRootMutatedInStmts(tb, root) || (eb != null && lbIsRootMutatedInStmts(eb, root));
			case SWhile(c, b, _):
				lbIsRootMutatedInExpr(c, root) || lbIsRootMutatedInStmts(b, root);
			case SDoWhile(b, c, _):
				lbIsRootMutatedInStmts(b, root) || lbIsRootMutatedInExpr(c, root);
			case SForIter(_, it, b, _):
				lbIsRootMutatedInExpr(it, root) || lbIsRootMutatedInStmts(b, root);
			case SForRange(_, st, en, _, b, _):
				lbIsRootMutatedInExpr(st, root) || lbIsRootMutatedInExpr(en, root) || lbIsRootMutatedInStmts(b, root);
			case SSwitch(subj, arms, def, _):
				if (lbIsRootMutatedInExpr(subj, root)) return true;
				for (a in arms) {
					if (a.guard != null && lbIsRootMutatedInExpr(a.guard, root)) return true;
					if (lbIsRootMutatedInStmts(a.body, root)) return true;
				}
				def != null && lbIsRootMutatedInStmts(def, root);
			case SBlock(b, _): lbIsRootMutatedInStmts(b, root);
			case SExt(RSLetElse(_, init, eb)):
				lbIsRootMutatedInExpr(init, root) || lbIsRootMutatedInStmts(eb, root);
			case SExt(RSMatchArmBlock(_, g, b)):
				(g != null && lbIsRootMutatedInExpr(g, root)) || lbIsRootMutatedInStmts(b, root);
			case SExt(RSMutAssign(t, v)):
				exprRootIdent(t) == root || lbIsRootMutatedInExpr(t, root) || lbIsRootMutatedInExpr(v, root);
			case SExt(RSLoop(b)): lbIsRootMutatedInStmts(b, root);
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)): lbIsRootMutatedInExpr(e, root);
			case STryCatch(tb, _, _, cb, fin, _):
				lbIsRootMutatedInStmts(tb, root) || lbIsRootMutatedInStmts(cb, root) || (fin != null && lbIsRootMutatedInStmts(fin, root));
			case SExt(RSTryCatchPanic(tb, _, _, cb)):
				lbIsRootMutatedInStmts(tb, root) || lbIsRootMutatedInStmts(cb, root);
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				if (lbIsRootMutatedInStmts(tb, root)) return true;
				for (c in catches) if (lbIsRootMutatedInStmts(c.body, root)) return true;
				false;
			case SExt(RSRecFn(_, _, _, b)):
				lbIsRootMutatedInStmts(b, root);
			case SBreak(_) | SContinue(_) | SComment(_): false;
			case _: true;
		};
	}

	function lbIsRootMutatedInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		root:String
	):Bool {
		return switch (e.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _): false;
			case EField(recv, _): lbIsRootMutatedInExpr(recv, root);
			case EIndex(recv, idx): lbIsRootMutatedInExpr(recv, root) || lbIsRootMutatedInExpr(idx, root);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, m):
						(exprRootIdent(recv) == root && !lbIsReadOnlyMethod(m)) || lbIsRootMutatedInExpr(recv, root);
					case TCTClosure(c): lbIsRootMutatedInExpr(c, root);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (lbIsBareRootMove(a, root) || lbIsRootMutatedInExpr(a, root)) return true;
				false;
			case EUnary(_, op): lbIsRootMutatedInExpr(op, root);
			case EBinary(_, l, r): lbIsRootMutatedInExpr(l, root) || lbIsRootMutatedInExpr(r, root);
			case EArrayLit(elems) | ETupleLit(elems):
				for (x in elems) if (lbIsBareRootMove(x, root) || lbIsRootMutatedInExpr(x, root)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (lbIsBareRootMove(f.value, root) || lbIsRootMutatedInExpr(f.value, root)) return true;
				false;
			case ECond(c, t, f):
				lbIsRootMutatedInExpr(c, root) || lbIsBareRootMove(t, root) || lbIsBareRootMove(f, root) || lbIsRootMutatedInExpr(t, root) || lbIsRootMutatedInExpr(f, root);
			case ECast(inner, _, _): lbIsRootMutatedInExpr(inner, root);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): lbIsRootMutatedInExpr(be, root);
					case TLBBlock(bs): lbIsRootMutatedInStmts(bs, root);
				}
			case EBlockExpr(stmts, tail):
				lbIsRootMutatedInStmts(stmts, root) || (tail != null && lbIsRootMutatedInExpr(tail, root));
			case EExt(ext):
				switch (ext) {
					case RERef(isMut, inner):
						(isMut && exprRootIdent(inner) == root) || lbIsRootMutatedInExpr(inner, root);
					case REBorrowCall(recv, isMut):
						(isMut && exprRootIdent(recv) == root) || lbIsRootMutatedInExpr(recv, root);
					case REDeref(inner) | REClone(inner) | RETryOp(inner) | REVecWithCapacity(inner) | RERcRefCellNew(inner) | REBoxNew(inner):
						lbIsRootMutatedInExpr(inner, root);
					case REVecMacro(elems) | RESliceLit(elems) | REFormatMacro(_, elems) | REPathCall(_, elems):
						for (x in elems) if (lbIsBareRootMove(x, root) || lbIsRootMutatedInExpr(x, root)) return true;
						false;
					case REMatchArm(subj, arms):
						if (lbIsRootMutatedInExpr(subj, root)) return true;
						for (a in arms) {
							if (a.guard != null && lbIsRootMutatedInExpr(a.guard, root)) return true;
							if (lbIsRootMutatedInExpr(a.value, root)) return true;
						}
						false;
					case REIfExpr(c, t, f):
						lbIsRootMutatedInExpr(c, root) || lbIsBareRootMove(t, root) || lbIsBareRootMove(f, root) || lbIsRootMutatedInExpr(t, root) || lbIsRootMutatedInExpr(f, root);
					case REStructLit(_, fields, spread):
						for (f in fields) if (lbIsBareRootMove(f.value, root) || lbIsRootMutatedInExpr(f.value, root)) return true;
						spread != null && (lbIsBareRootMove(spread, root) || lbIsRootMutatedInExpr(spread, root));
					case REUnsafe(body) | REBlockUnit(body): lbIsRootMutatedInStmts(body, root);
					case REStructEnumMatch(subj, arms):
						if (lbIsRootMutatedInExpr(subj, root)) return true;
						for (a in arms) if (lbIsRootMutatedInExpr(a.value, root)) return true;
						false;
					case REMoveClosure(_, _, body) | REBorrowClosure(_, _, body): lbIsRootMutatedInStmts(body, root);
					case REStaticMutexSet(_, v): lbIsRootMutatedInExpr(v, root);
					case REStaticMutexGet(_): false;
				}
		};
	}

	function lbHasStringBareCloneInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			if (lbHasStringBareCloneInStmt(s, name)) return true;
		}
		return false;
	}

	function lbHasStringBareCloneInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (s) {
			case SLocal(_, lhsTy, _, init, _):
				if (init == null) return false;
				var lhsIsStr = switch (lhsTy) {
					case TTyScalar(TSString): true;
					case TTyNamed(_, nm, []): nm == "String" || nm == "std::string::String";
					case _: false;
				};
				if (lhsIsStr) {
					switch (init.kind) {
						case EIdent(n) if (n == name): return true;
						case _:
					}
				}
				lbHasStringBareCloneInExpr(init, name);
			case SAssign(_, _, value, _):
				lbHasStringBareCloneInExpr(value, name);
			case SExpr(e, _):
				lbHasStringBareCloneInExpr(e, name);
			case SReturn(v, _):
				v != null && lbHasStringBareCloneInExpr(v, name);
			case SIf(c, tb, eb, _):
				lbHasStringBareCloneInExpr(c, name)
					|| lbHasStringBareCloneInStmts(tb, name)
					|| (eb != null && lbHasStringBareCloneInStmts(eb, name));
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				lbHasStringBareCloneInExpr(c, name) || lbHasStringBareCloneInStmts(b, name);
			case SForIter(_, it, b, _):
				lbHasStringBareCloneInExpr(it, name) || lbHasStringBareCloneInStmts(b, name);
			case SForRange(_, st, en, _, b, _):
				lbHasStringBareCloneInExpr(st, name) || lbHasStringBareCloneInExpr(en, name) || lbHasStringBareCloneInStmts(b, name);
			case SBlock(b, _):
				lbHasStringBareCloneInStmts(b, name);
			case SSwitch(subj, arms, def, _):
				if (lbHasStringBareCloneInExpr(subj, name)) return true;
				for (a in arms) {
					if (a.guard != null && lbHasStringBareCloneInExpr(a.guard, name)) return true;
					if (lbHasStringBareCloneInStmts(a.body, name)) return true;
				}
				def != null && lbHasStringBareCloneInStmts(def, name);
			case SExt(RSExprTail(e)): lbHasStringBareCloneInExpr(e, name);
			case SExt(RSLoop(b)): lbHasStringBareCloneInStmts(b, name);
			case SExt(RSLetElse(_, init, eb)):
				lbHasStringBareCloneInExpr(init, name) || lbHasStringBareCloneInStmts(eb, name);
			case SExt(RSMatchArmBlock(_, g, b)):
				(g != null && lbHasStringBareCloneInExpr(g, name)) || lbHasStringBareCloneInStmts(b, name);
			case SExt(RSMutAssign(_, v)): lbHasStringBareCloneInExpr(v, name);
			case _: false;
		};
	}

	function lbHasStringBareCloneInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (e.kind) {
			case EExt(RERef(false, _)): false;
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIdent(n) if (n == name): true;
					case _: lbHasStringBareCloneInExpr(inner, name);
				}
			case EBlockExpr(stmts, tail):
				lbHasStringBareCloneInStmts(stmts, name) || (tail != null && lbHasStringBareCloneInExpr(tail, name));
			case EExt(REBlockUnit(stmts)):
				lbHasStringBareCloneInStmts(stmts, name);
			case EExt(REIfExpr(c, te, ee)):
				lbHasStringBareCloneInExpr(c, name) || lbHasStringBareCloneInExpr(te, name) || lbHasStringBareCloneInExpr(ee, name);
			case ECond(c, te, ee):
				lbHasStringBareCloneInExpr(c, name) || lbHasStringBareCloneInExpr(te, name) || lbHasStringBareCloneInExpr(ee, name);
			case ECall(t, args):
				var hit = switch (t) {
					case TCTMethod(r, m):
						if (m == "clone" || m == "to_string" || m == "to_owned") {
							switch (r.kind) {
								case EIdent(n) if (n == name): true;
								case _: lbHasStringBareCloneInExpr(r, name);
							}
						} else {
							lbHasStringBareCloneInExpr(r, name);
						}
					case TCTClosure(c): lbHasStringBareCloneInExpr(c, name);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (lbHasStringBareCloneInExpr(a, name)) return true;
				false;
			case EExt(REMatchArm(subj, arms)):
				if (lbHasStringBareCloneInExpr(subj, name)) return true;
				for (a in arms) if (lbHasStringBareCloneInExpr(a.value, name)) return true;
				false;
			case EBinary(_, l, r):
				lbHasStringBareCloneInExpr(l, name) || lbHasStringBareCloneInExpr(r, name);
			case EUnary(_, o) | ECast(o, _, _) | EField(o, _):
				lbHasStringBareCloneInExpr(o, name);
			case EIndex(r, idx):
				lbHasStringBareCloneInExpr(r, name) || lbHasStringBareCloneInExpr(idx, name);
			case EExt(REPathCall(_, args)) | EExt(REFormatMacro(_, args)) | EExt(REVecMacro(args)) | EArrayLit(args) | ETupleLit(args):
				for (a in args) if (lbHasStringBareCloneInExpr(a, name)) return true;
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (lbHasStringBareCloneInExpr(f.value, name)) return true;
				spread != null && lbHasStringBareCloneInExpr(spread, name);
			case _: false;
		};
	}

	function lbIsLocalDisqualifiedInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		var state:DisqualState = { paramName: name, disqualified: false };
		for (s in stmts) {
			if (state.disqualified) return true;
			checkStmt(s, state);
			if (state.disqualified) return true;
			if (lbHasBareCloneInStmt(s, name)) return true;
		}
		return state.disqualified;
	}

	function lbHasBareCloneInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && lbHasBareCloneInExpr(init, name);
			case SAssign(t, _, v, _): lbHasBareCloneInExpr(t, name) || lbHasBareCloneInExpr(v, name);
			case SExpr(e, _): lbHasBareCloneInExpr(e, name);
			case SReturn(v, _): v != null && lbHasBareCloneInExpr(v, name);
			case SThrow(v, _): lbHasBareCloneInExpr(v, name);
			case SIf(c, tb, eb, _):
				if (lbHasBareCloneInExpr(c, name)) return true;
				for (x in tb) if (lbHasBareCloneInStmt(x, name)) return true;
				if (eb != null) for (x in eb) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SWhile(c, b, _) | SDoWhile(b, c, _):
				if (lbHasBareCloneInExpr(c, name)) return true;
				for (x in b) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SForIter(itN, it, b, _):
				if (lbHasBareCloneInExpr(it, name)) return true;
				if (itN != name) for (x in b) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SForRange(itN, st, en, _, b, _):
				if (lbHasBareCloneInExpr(st, name) || lbHasBareCloneInExpr(en, name)) return true;
				if (itN != name) for (x in b) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case STryCatch(tb, cn, _, cb, fb, _):
				for (x in tb) if (lbHasBareCloneInStmt(x, name)) return true;
				if (cn != name) for (x in cb) if (lbHasBareCloneInStmt(x, name)) return true;
				if (fb != null) for (x in fb) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SExt(RSTryCatchPanic(tb, en, _, cb)):
				for (x in tb) if (lbHasBareCloneInStmt(x, name)) return true;
				if (en != name) for (x in cb) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SExt(RSTryCatchMultiPanic(tb, cs)):
				for (x in tb) if (lbHasBareCloneInStmt(x, name)) return true;
				for (c in cs) if (c.errName != name) for (x in c.body) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SExt(RSRecFn(rn, _, _, b)):
				if (rn != name) for (x in b) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SBlock(b, _):
				for (x in b) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SSwitch(subj, arms, def, _):
				if (lbHasBareCloneInExpr(subj, name)) return true;
				for (a in arms) {
					if (a.guard != null && lbHasBareCloneInExpr(a.guard, name)) return true;
					for (x in a.body) if (lbHasBareCloneInStmt(x, name)) return true;
				}
				if (def != null) for (x in def) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SExt(RSLetElse(_, init, eb)):
				if (lbHasBareCloneInExpr(init, name)) return true;
				for (x in eb) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SExt(RSMatchArmBlock(_, g, b)):
				if (g != null && lbHasBareCloneInExpr(g, name)) return true;
				for (x in b) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case SExt(RSExprTail(e)) | SExt(RSThrowPanic(e)): lbHasBareCloneInExpr(e, name);
			case SExt(RSMutAssign(t, v)): lbHasBareCloneInExpr(t, name) || lbHasBareCloneInExpr(v, name);
			case SExt(RSLoop(b)):
				for (x in b) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case _: false;
		};
	}

	function lbHasBareCloneInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String
	):Bool {
		return switch (e.kind) {
			case EExt(RERef(false, inner)):
				switch (inner.kind) {
					case EExt(REClone(ci)):
						switch (ci.kind) {
							case EIdent(n) if (n == name): false;
							case _: lbHasBareCloneInExpr(ci, name);
						}
					case _: lbHasBareCloneInExpr(inner, name);
				}
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIdent(n) if (n == name): false;
					case _: lbHasBareCloneInExpr(inner, name);
				}
			case EField(r, _): lbHasBareCloneInExpr(r, name);
			case EIndex(r, i): lbHasBareCloneInExpr(r, name) || lbHasBareCloneInExpr(i, name);
			case ECall(t, args):
				var hit = switch (t) {
					case TCTMethod(r, _): lbHasBareCloneInExpr(r, name);
					case TCTClosure(c): lbHasBareCloneInExpr(c, name);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (lbHasBareCloneInExpr(a, name)) return true;
				false;
			case EBinary(_, l, r): lbHasBareCloneInExpr(l, name) || lbHasBareCloneInExpr(r, name);
			case EUnary(_, o) | ECast(o, _, _): lbHasBareCloneInExpr(o, name);
			case ECond(c, t, f): lbIsBareRootMove(t, name) || lbIsBareRootMove(f, name) || lbHasBareCloneInExpr(c, name) || lbHasBareCloneInExpr(t, name) || lbHasBareCloneInExpr(f, name);
			case EBlockExpr(st, tail):
				for (x in st) if (lbHasBareCloneInStmt(x, name)) return true;
				tail != null && lbHasBareCloneInExpr(tail, name);
			case EArrayLit(elems) | ETupleLit(elems):
				for (x in elems) if (lbHasBareCloneInExpr(x, name)) return true;
				false;
			case ERecordLit(_, fields):
				for (f in fields) if (lbHasBareCloneInExpr(f.value, name)) return true;
				false;
			case EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)) | EExt(REFormatMacro(_, elems)) | EExt(REPathCall(_, elems)):
				for (x in elems) if (lbHasBareCloneInExpr(x, name)) return true;
				false;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) if (lbHasBareCloneInExpr(f.value, name)) return true;
				spread != null && lbHasBareCloneInExpr(spread, name);
			case EExt(REIfExpr(c, t, f)): lbIsBareRootMove(t, name) || lbIsBareRootMove(f, name) || lbHasBareCloneInExpr(c, name) || lbHasBareCloneInExpr(t, name) || lbHasBareCloneInExpr(f, name);
			case EExt(REMatchArm(subj, arms)):
				if (lbHasBareCloneInExpr(subj, name)) return true;
				for (a in arms) {
					if (a.guard != null && lbHasBareCloneInExpr(a.guard, name)) return true;
					if (lbHasBareCloneInExpr(a.value, name)) return true;
				}
				false;
			case EExt(REStructEnumMatch(subj, arms)):
				if (lbHasBareCloneInExpr(subj, name)) return true;
				for (a in arms) if (lbHasBareCloneInExpr(a.value, name)) return true;
				false;
			case EExt(RERef(true, inner)) | EExt(REDeref(inner)) | EExt(RETryOp(inner)) | EExt(RERcRefCellNew(inner)) | EExt(REBoxNew(inner)) | EExt(REVecWithCapacity(inner)) | EExt(REBorrowCall(inner, _)) | EExt(REStaticMutexSet(_, inner)):
				lbHasBareCloneInExpr(inner, name);
			case EExt(REBlockUnit(st)) | EExt(REUnsafe(st)):
				for (x in st) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case ELambda(ps, _, body):
				var sh = false;
				for (p in ps) if (p.name == name) { sh = true; break; }
				sh ? false : switch (body) {
					case TLBExpr(b): lbHasBareCloneInExpr(b, name);
					case TLBBlock(ss):
						for (x in ss) if (lbHasBareCloneInStmt(x, name)) return true;
						false;
				};
			case EExt(REMoveClosure(ps, _, ss)) | EExt(REBorrowClosure(ps, _, ss)):
				var sh = false;
				for (p in ps) if (p.name == name) { sh = true; break; }
				if (!sh) for (x in ss) if (lbHasBareCloneInStmt(x, name)) return true;
				false;
			case _: false;
		};
	}

	function lbRewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		inScope:Map<String, Bool>,
		?tailBox:Null<{val:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>}> = null
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var curScope = new Map<String, Bool>();
		for (k in inScope.keys()) curScope.set(k, inScope.get(k));
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			switch (s) {
				case SLocal(name, ty, mutability, init, sp)
					if ((mutability == TMLet || mutability == TMFinal) && init != null && lbIsEligibleType(ty)):
					var place = lbUnwrapClone(init);
					var root = lbPurePlaceRoot(place);
					var canBorrow = root != null && root != name && curScope.exists(root);
					if (canBorrow) {
						var isPlaceShape = switch (place.kind) {
							case EField(_, _) | EIndex(_, _) | EIdent(_) | EExt(REDeref(_)): true;
							case _: false;
						};
						if (isPlaceShape) {
							var rest = stmts.slice(i + 1);
							var tailExpr = tailBox == null ? null : tailBox.val;
							var isStringTy = switch (ty) {
								case TTyScalar(TSString): true;
								case TTyNamed(_, nm, []): nm == "String" || nm == "std::string::String";
								case _: false;
							};
							var strBlocked = isStringTy && (lbHasStringBareCloneInStmts(rest, name) || (tailExpr != null && lbHasStringBareCloneInExpr(tailExpr, name)));
							if (!strBlocked && !lbIsRootMutatedInStmts(rest, root) && !lbIsLocalDisqualifiedInStmts(rest, name) && (tailExpr == null || (!lbIsRootMutatedInExpr(tailExpr, root) && !lbIsLocalDisqualifiedInStmts([SExpr(tailExpr, null)], name)))) {
								var refTy:TType<RustTyExt> = TTyExt(RTRef(false, null, ty));
								var refInit:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {
									kind: EExt(RERef(false, place)),
									ty: refTy,
									span: init.span
								};
								out.push(SLocal(name, refTy, TMLet, refInit, sp));
								curScope.set(name, true);
								lastLocalBorrowCount = lastLocalBorrowCount + 1;
								var rewrittenRest = lbRewriteBorrowUsesInStmts(rest, name, refTy);
								if (tailBox != null && tailBox.val != null) {
									tailBox.val = lbRewriteBorrowUsesInExpr(tailBox.val, name, refTy);
								}
								var recRest = lbRewriteStmts(rewrittenRest, curScope, tailBox);
								for (rs in recRest) out.push(rs);
								return out;
							}
						}
					}
					out.push(SLocal(name, ty, mutability, lbRewriteExpr(init, curScope), sp));
					curScope.set(name, true);
				case SLocal(name, ty, mutability, init, sp):
					out.push(SLocal(name, ty, mutability, init == null ? null : lbRewriteExpr(init, curScope), sp));
					curScope.set(name, true);
				case SExpr(e, sp):
					out.push(SExpr(lbRewriteExpr(e, curScope), sp));
				case SReturn(v, sp):
					out.push(SReturn(v == null ? null : lbRewriteExpr(v, curScope), sp));
				case SIf(c, tb, eb, sp):
					out.push(SIf(lbRewriteExpr(c, curScope), lbRewriteStmts(tb, curScope), eb == null ? null : lbRewriteStmts(eb, curScope), sp));
				case SWhile(c, b, sp):
					out.push(SWhile(lbRewriteExpr(c, curScope), lbRewriteStmts(b, curScope), sp));
				case SDoWhile(b, c, sp):
					out.push(SDoWhile(lbRewriteStmts(b, curScope), lbRewriteExpr(c, curScope), sp));
				case SForIter(itN, it, b, sp):
					var bs = new Map<String, Bool>();
					for (k in curScope.keys()) bs.set(k, curScope.get(k));
					bs.set(itN, true);
					out.push(SForIter(itN, lbRewriteExpr(it, curScope), lbRewriteStmts(b, bs), sp));
				case SForRange(itN, st, en, inc, b, sp):
					var bs = new Map<String, Bool>();
					for (k in curScope.keys()) bs.set(k, curScope.get(k));
					bs.set(itN, true);
					out.push(SForRange(itN, lbRewriteExpr(st, curScope), lbRewriteExpr(en, curScope), inc, lbRewriteStmts(b, bs), sp));
				case SBlock(b, sp):
					out.push(SBlock(lbRewriteStmts(b, curScope), sp));
				case SSwitch(subj, arms, def, sp):
					var nArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (a in arms) {
						nArms.push({ pattern: a.pattern, guard: a.guard, body: lbRewriteStmts(a.body, curScope) });
					}
					out.push(SSwitch(lbRewriteExpr(subj, curScope), nArms, def == null ? null : lbRewriteStmts(def, curScope), sp));
				case SExt(RSLoop(b)):
					out.push(SExt(RSLoop(lbRewriteStmts(b, curScope))));
				case SExt(RSLetElse(pat, init, eb)):
					out.push(SExt(RSLetElse(pat, lbRewriteExpr(init, curScope), lbRewriteStmts(eb, curScope))));
				case SExt(RSMatchArmBlock(pat, g, b)):
					out.push(SExt(RSMatchArmBlock(pat, g == null ? null : lbRewriteExpr(g, curScope), lbRewriteStmts(b, curScope))));
				case SExt(RSExprTail(e)):
					out.push(SExt(RSExprTail(lbRewriteExpr(e, curScope))));
				case SExt(RSThrowPanic(e)):
					out.push(SExt(RSThrowPanic(lbRewriteExpr(e, curScope))));
				case SExt(RSMutAssign(t, v)):
					out.push(SExt(RSMutAssign(lbRewriteExpr(t, curScope), lbRewriteExpr(v, curScope))));
				case SExt(RSTryCatchPanic(tb, en, ct, cb)):
					var cs = new Map<String, Bool>();
					for (k in curScope.keys()) cs.set(k, curScope.get(k));
					cs.set(en, true);
					out.push(SExt(RSTryCatchPanic(lbRewriteStmts(tb, curScope), en, ct, lbRewriteStmts(cb, cs))));
				case SExt(RSTryCatchMultiPanic(tb, catches)):
					var nc:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
					for (c in catches) {
						var cs = new Map<String, Bool>();
						for (k in curScope.keys()) cs.set(k, curScope.get(k));
						cs.set(c.errName, true);
						nc.push({errName: c.errName, catchType: c.catchType, body: lbRewriteStmts(c.body, cs)});
					}
					out.push(SExt(RSTryCatchMultiPanic(lbRewriteStmts(tb, curScope), nc)));
				case SExt(RSRecFn(rn, ps, rt, b)):
					var rs = new Map<String, Bool>();
					for (k in curScope.keys()) rs.set(k, curScope.get(k));
					rs.set(rn, true);
					for (p in ps) rs.set(p.name, true);
					out.push(SExt(RSRecFn(rn, ps, rt, lbRewriteStmts(b, rs))));
				case SAssign(t, op, v, sp):
					out.push(SAssign(lbRewriteExpr(t, curScope), op, lbRewriteExpr(v, curScope), sp));
				case SThrow(e, sp):
					out.push(SThrow(lbRewriteExpr(e, curScope), sp));
				case STryCatch(tb, cn, ct, cb, fb, sp):
					var cs = new Map<String, Bool>();
					for (k in curScope.keys()) cs.set(k, curScope.get(k));
					cs.set(cn, true);
					out.push(STryCatch(lbRewriteStmts(tb, curScope), cn, ct, lbRewriteStmts(cb, cs), fb == null ? null : lbRewriteStmts(fb, curScope), sp));
				case _:
					out.push(s);
			}
			i = i + 1;
		}
		return out;
	}

	function lbRewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		inScope:Map<String, Bool>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case ECall(target, args):
				var newTarget = switch (target) {
					case TCTMethod(recv, m): TCTMethod(lbRewriteExpr(recv, inScope), m);
					case TCTClosure(c): TCTClosure(lbRewriteExpr(c, inScope));
					case _: target;
				};
				var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) newArgs.push(lbRewriteExpr(a, inScope));
				ECall(newTarget, newArgs);
			case EExt(REPathCall(path, args)):
				var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) newArgs.push(lbRewriteExpr(a, inScope));
				EExt(REPathCall(path, newArgs));
			case EBlockExpr(stmts, tail):
				var bs = new Map<String, Bool>();
				for (k in inScope.keys()) bs.set(k, inScope.get(k));
				var tailBox = {val: tail};
				var newStmts = lbRewriteStmts(stmts, bs, tailBox);
				var newTail = tailBox.val == null ? null : lbRewriteExpr(tailBox.val, bs);
				EBlockExpr(newStmts, newTail);
			case ELambda(params, retType, body):
				var bs = new Map<String, Bool>();
				for (k in inScope.keys()) bs.set(k, inScope.get(k));
				for (p in params) bs.set(p.name, true);
				var newBody = switch (body) {
					case TLBExpr(b): TLBExpr(lbRewriteExpr(b, bs));
					case TLBBlock(stmts): TLBBlock(lbRewriteStmts(stmts, bs));
				};
				ELambda(params, retType, newBody);
			case EExt(REBorrowClosure(params, retType, body)):
				var bs = new Map<String, Bool>();
				for (k in inScope.keys()) bs.set(k, inScope.get(k));
				for (p in params) bs.set(p.name, true);
				EExt(REBorrowClosure(params, retType, lbRewriteStmts(body, bs)));
			case EExt(REMoveClosure(params, retType, body)):
				var bs = new Map<String, Bool>();
				for (k in inScope.keys()) bs.set(k, inScope.get(k));
				for (p in params) bs.set(p.name, true);
				EExt(REMoveClosure(params, retType, lbRewriteStmts(body, bs)));
			case EExt(RERcRefCellNew(inner)):
				EExt(RERcRefCellNew(lbRewriteExpr(inner, inScope)));
			case EExt(REBoxNew(inner)):
				EExt(REBoxNew(lbRewriteExpr(inner, inScope)));
			case EExt(REIfExpr(c, te, ee)):
				EExt(REIfExpr(lbRewriteExpr(c, inScope), lbRewriteExpr(te, inScope), lbRewriteExpr(ee, inScope)));
			case EExt(REBlockUnit(stmts)):
				EExt(REBlockUnit(lbRewriteStmts(stmts, inScope)));
			case EExt(REMatchArm(subj, arms)):
				var newArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (a in arms) {
					newArms.push({ pat: a.pat, guard: a.guard, value: lbRewriteExpr(a.value, inScope) });
				}
				EExt(REMatchArm(lbRewriteExpr(subj, inScope), newArms));
			case _:
				return e;
		};
		return { kind: kind, ty: e.ty, span: e.span };
	}

	function lbRewriteBorrowUsesInStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String,
		refTy:TType<RustTyExt>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var shadowed = false;
		for (s in stmts) {
			if (shadowed) {
				out.push(s);
				continue;
			}
			out.push(lbRewriteBorrowUsesInStmt(s, name, refTy));
			switch (s) {
				case SLocal(n, _, _, _, _) if (n == name):
					shadowed = true;
				case _:
			}
		}
		return out;
	}

	function lbRewriteBorrowUsesInStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String,
		refTy:TType<RustTyExt>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init == null ? null : lbRewriteBorrowUsesInExpr(init, name, refTy), sp);
			case SAssign(t, op, v, sp):
				SAssign(lbRewriteBorrowUsesInExpr(t, name, refTy), op, lbRewriteBorrowUsesInExpr(v, name, refTy), sp);
			case SExpr(e, sp): SExpr(lbRewriteBorrowUsesInExpr(e, name, refTy), sp);
			case SReturn(v, sp): SReturn(v == null ? null : lbRewriteBorrowUsesInExpr(v, name, refTy), sp);
			case SThrow(v, sp): SThrow(lbRewriteBorrowUsesInExpr(v, name, refTy), sp);
			case SIf(c, tb, eb, sp):
				SIf(lbRewriteBorrowUsesInExpr(c, name, refTy), lbRewriteBorrowUsesInStmts(tb, name, refTy), eb == null ? null : lbRewriteBorrowUsesInStmts(eb, name, refTy), sp);
			case SWhile(c, b, sp):
				SWhile(lbRewriteBorrowUsesInExpr(c, name, refTy), lbRewriteBorrowUsesInStmts(b, name, refTy), sp);
			case SDoWhile(b, c, sp):
				SDoWhile(lbRewriteBorrowUsesInStmts(b, name, refTy), lbRewriteBorrowUsesInExpr(c, name, refTy), sp);
			case SForIter(itN, it, b, sp):
				SForIter(itN, lbRewriteBorrowUsesInExpr(it, name, refTy), itN == name ? b : lbRewriteBorrowUsesInStmts(b, name, refTy), sp);
			case SForRange(itN, st, en, inc, b, sp):
				SForRange(itN, lbRewriteBorrowUsesInExpr(st, name, refTy), lbRewriteBorrowUsesInExpr(en, name, refTy), inc, itN == name ? b : lbRewriteBorrowUsesInStmts(b, name, refTy), sp);
			case SBlock(b, sp): SBlock(lbRewriteBorrowUsesInStmts(b, name, refTy), sp);
			case SSwitch(subj, arms, def, sp):
				var nArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in arms) {
					var bound = orPatternBinds(a.pattern, name);
					nArms.push({
						pattern: a.pattern,
						guard: bound || a.guard == null ? a.guard : lbRewriteBorrowUsesInExpr(a.guard, name, refTy),
						body: bound ? a.body : lbRewriteBorrowUsesInStmts(a.body, name, refTy)
					});
				}
				SSwitch(lbRewriteBorrowUsesInExpr(subj, name, refTy), nArms, def == null ? null : lbRewriteBorrowUsesInStmts(def, name, refTy), sp);
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, lbRewriteBorrowUsesInExpr(init, name, refTy), lbRewriteBorrowUsesInStmts(eb, name, refTy)));
			case SExt(RSMatchArmBlock(pat, g, b)):
				var bound = orPatternBinds(pat, name);
				SExt(RSMatchArmBlock(pat, bound || g == null ? g : lbRewriteBorrowUsesInExpr(g, name, refTy), bound ? b : lbRewriteBorrowUsesInStmts(b, name, refTy)));
			case SExt(RSLoop(b)): SExt(RSLoop(lbRewriteBorrowUsesInStmts(b, name, refTy)));
			case SExt(RSMutAssign(t, v)): SExt(RSMutAssign(lbRewriteBorrowUsesInExpr(t, name, refTy), lbRewriteBorrowUsesInExpr(v, name, refTy)));
			case SExt(RSExprTail(e)): SExt(RSExprTail(lbRewriteBorrowUsesInExpr(e, name, refTy)));
			case SExt(RSThrowPanic(e)): SExt(RSThrowPanic(lbRewriteBorrowUsesInExpr(e, name, refTy)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic(lbRewriteBorrowUsesInStmts(tb, name, refTy), en, ct, en == name ? cb : lbRewriteBorrowUsesInStmts(cb, name, refTy)));
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				var nc:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
				for (c in catches) nc.push({errName: c.errName, catchType: c.catchType, body: c.errName == name ? c.body : lbRewriteBorrowUsesInStmts(c.body, name, refTy)});
				SExt(RSTryCatchMultiPanic(lbRewriteBorrowUsesInStmts(tb, name, refTy), nc));
			case SExt(RSRecFn(fnName, params, retTy, b)):
				var shadowed = fnName == name;
				if (!shadowed) for (p in params) if (p.name == name) shadowed = true;
				SExt(RSRecFn(fnName, params, retTy, shadowed ? b : lbRewriteBorrowUsesInStmts(b, name, refTy)));
			case _: s;
		};
	}

	function lbRewriteBorrowUsesInExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String,
		refTy:TType<RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk:TExprKind<RustStmtExt, RustExprExt, RustTyExt> = switch (e.kind) {
			case EIdent(n) if (n == name):
				return { kind: EIdent(n), ty: refTy, span: e.span };
			case EExt(RERef(false, inner)):
				switch (inner.kind) {
					case EIdent(n) if (n == name):
						return { kind: EIdent(n), ty: refTy, span: e.span };
					case EExt(REClone(ci)):
						switch (ci.kind) {
							case EIdent(n) if (n == name):
								return { kind: EIdent(n), ty: refTy, span: e.span };
							case _: EExt(RERef(false, lbRewriteBorrowUsesInExpr(inner, name, refTy)));
						}
					case _: EExt(RERef(false, lbRewriteBorrowUsesInExpr(inner, name, refTy)));
				}
			case EField(r, fn): EField(lbRewriteBorrowUsesInExpr(r, name, refTy), fn);
			case EIndex(r, i): EIndex(lbRewriteBorrowUsesInExpr(r, name, refTy), lbRewriteBorrowUsesInExpr(i, name, refTy));
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, m): TCTMethod(lbRewriteBorrowUsesInExpr(r, name, refTy), m);
					case TCTClosure(c): TCTClosure(lbRewriteBorrowUsesInExpr(c, name, refTy));
					case _: t;
				};
				var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) na.push(lbRewriteBorrowUsesInExpr(a, name, refTy));
				ECall(nt, na);
			case EBinary(op, l, r): EBinary(op, lbRewriteBorrowUsesInExpr(l, name, refTy), lbRewriteBorrowUsesInExpr(r, name, refTy));
			case EUnary(op, o): EUnary(op, lbRewriteBorrowUsesInExpr(o, name, refTy));
			case ECast(o, ty, k): ECast(lbRewriteBorrowUsesInExpr(o, name, refTy), ty, k);
			case ECond(c, t, f): ECond(lbRewriteBorrowUsesInExpr(c, name, refTy), lbRewriteBorrowUsesInExpr(t, name, refTy), lbRewriteBorrowUsesInExpr(f, name, refTy));
			case EBlockExpr(st, tail):
				var blockShadowed = false;
				for (s in st) {
					switch (s) {
						case SLocal(n, _, _, _, _) if (n == name): blockShadowed = true;
						case _:
					}
				}
				EBlockExpr(lbRewriteBorrowUsesInStmts(st, name, refTy), blockShadowed || tail == null ? tail : lbRewriteBorrowUsesInExpr(tail, name, refTy));
			case EArrayLit(elems):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (x in elems) ne.push(lbRewriteBorrowUsesInExpr(x, name, refTy));
				EArrayLit(ne);
			case ETupleLit(elems):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (x in elems) ne.push(lbRewriteBorrowUsesInExpr(x, name, refTy));
				ETupleLit(ne);
			case EExt(REVecMacro(elems)):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (x in elems) ne.push(lbRewriteBorrowUsesInExpr(x, name, refTy));
				EExt(REVecMacro(ne));
			case EExt(REPathCall(segs, args)):
				var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) na.push(lbRewriteBorrowUsesInExpr(a, name, refTy));
				EExt(REPathCall(segs, na));
			case EExt(REFormatMacro(fmt, args)):
				var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) na.push(lbRewriteBorrowUsesInExpr(a, name, refTy));
				EExt(REFormatMacro(fmt, na));
			case EExt(REStructLit(sn, fields, spread)):
				var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) nf.push({ name: f.name, value: lbRewriteBorrowUsesInExpr(f.value, name, refTy) });
				EExt(REStructLit(sn, nf, spread == null ? null : lbRewriteBorrowUsesInExpr(spread, name, refTy)));
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIdent(n) if (n == name):
						EExt(REClone(CoreAst.mkExpr(EExt(REDeref({ kind: EIdent(n), ty: refTy, span: inner.span })), inner.ty, inner.span)));
					case _:
						EExt(REClone(lbRewriteBorrowUsesInExpr(inner, name, refTy)));
				}
			case EExt(REDeref(inner)): EExt(REDeref(lbRewriteBorrowUsesInExpr(inner, name, refTy)));
			case EExt(RERef(true, inner)): EExt(RERef(true, lbRewriteBorrowUsesInExpr(inner, name, refTy)));
			case EExt(REIfExpr(c, t, f)): EExt(REIfExpr(lbRewriteBorrowUsesInExpr(c, name, refTy), lbRewriteBorrowUsesInExpr(t, name, refTy), lbRewriteBorrowUsesInExpr(f, name, refTy)));
			case EExt(REMatchArm(subj, arms)):
				var na:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (a in arms) {
					var bound = orPatternBinds(a.pat, name);
					na.push({
						pat: a.pat,
						guard: bound || a.guard == null ? a.guard : lbRewriteBorrowUsesInExpr(a.guard, name, refTy),
						value: bound ? a.value : lbRewriteBorrowUsesInExpr(a.value, name, refTy)
					});
				}
				EExt(REMatchArm(lbRewriteBorrowUsesInExpr(subj, name, refTy), na));
			case EExt(REStructEnumMatch(subj, arms)):
				var na:Array<brbr.targets.rust.ast.RustExt.RustStructEnumArm> = [];
				for (a in arms) {
					var bound = false;
					for (f in a.fields) if (f.bind == name) bound = true;
					na.push({ enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: bound ? a.value : lbRewriteBorrowUsesInExpr(a.value, name, refTy) });
				}
				EExt(REStructEnumMatch(lbRewriteBorrowUsesInExpr(subj, name, refTy), na));
			case ERecordLit(tn, fields):
				var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) nf.push({ name: f.name, value: lbRewriteBorrowUsesInExpr(f.value, name, refTy) });
				ERecordLit(tn, nf);
			case ELambda(ps, rt, body):
				var shadowed = false;
				for (p in ps) if (p.name == name) shadowed = true;
				if (shadowed) e.kind else ELambda(ps, rt, switch (body) {
					case TLBExpr(be): TLBExpr(lbRewriteBorrowUsesInExpr(be, name, refTy));
					case TLBBlock(bs): TLBBlock(lbRewriteBorrowUsesInStmts(bs, name, refTy));
				});
			case EExt(RETryOp(inner)): EExt(RETryOp(lbRewriteBorrowUsesInExpr(inner, name, refTy)));
			case EExt(RERcRefCellNew(inner)): EExt(RERcRefCellNew(lbRewriteBorrowUsesInExpr(inner, name, refTy)));
			case EExt(REBoxNew(inner)): EExt(REBoxNew(lbRewriteBorrowUsesInExpr(inner, name, refTy)));
			case EExt(REVecWithCapacity(inner)): EExt(REVecWithCapacity(lbRewriteBorrowUsesInExpr(inner, name, refTy)));
			case EExt(REBorrowCall(r, m)): EExt(REBorrowCall(lbRewriteBorrowUsesInExpr(r, name, refTy), m));
			case EExt(RESliceLit(elems)):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (x in elems) ne.push(lbRewriteBorrowUsesInExpr(x, name, refTy));
				EExt(RESliceLit(ne));
			case EExt(REMoveClosure(ps, rt, b)):
				var shadowed = false;
				for (p in ps) if (p.name == name) shadowed = true;
				EExt(REMoveClosure(ps, rt, shadowed ? b : lbRewriteBorrowUsesInStmts(b, name, refTy)));
			case EExt(REBorrowClosure(ps, rt, b)):
				var shadowed = false;
				for (p in ps) if (p.name == name) shadowed = true;
				EExt(REBorrowClosure(ps, rt, shadowed ? b : lbRewriteBorrowUsesInStmts(b, name, refTy)));
			case EExt(REUnsafe(b)): EExt(REUnsafe(lbRewriteBorrowUsesInStmts(b, name, refTy)));
			case EExt(REBlockUnit(b)): EExt(REBlockUnit(lbRewriteBorrowUsesInStmts(b, name, refTy)));
			case EExt(REStaticMutexSet(n, v)): EExt(REStaticMutexSet(n, lbRewriteBorrowUsesInExpr(v, name, refTy)));
			case _: e.kind;
		};
		return { kind: nk, ty: e.ty, span: e.span };
	}

	/**
	 * Converts read-only `&Option<T>` parameters (for non-Copy `T`) to `Option<&T>`.
	 * At call sites:
	 *   - `&Some((*a).clone())` -> `Some(a)`
	 *   - `&Some(x.clone())` / `&Some(x)` -> `Some(&x)`
	 *   - `&None` -> `None`
	 *   - `&opt_param` (when `opt_param` is also converted) -> `opt_param`
	 *   - `&other_opt` -> `other_opt.as_ref()`
	 * Inside the callee, strips redundant `(*p).clone()` / `*p` / `p.clone()` in
	 * `match` / `let ... else` scrutinees since `Option<&T>` is `Copy`.
	 */
	public function rewriteOptionRefParamsImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		populateInstanceMethodCounts(prog);
		var entries:Array<RewriteEntry> = [];
		for (f in prog.files) {
			for (d in f.decls) {
				orCollectDecl(f.moduleName, d, entries);
			}
		}
		if (entries.length == 0) {
			return prog;
		}
		// Fixed-point disqualification: drop any param used in a way incompatible
		// with `Option<&T>` (including forwarding to a non-converted `&Option<T>` param).
		var changed = true;
		while (changed) {
			changed = false;
			for (f in prog.files) {
				for (d in f.decls) {
					if (orFilterDecl(f.moduleName, d, entries)) {
						changed = true;
					}
				}
			}
		}
		var active:Array<RewriteEntry> = [];
		for (e in entries) {
			if (e.rewrittenParams.length > 0) {
				active.push(e);
			}
		}
		if (active.length == 0) {
			return prog;
		}
		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (d in f.decls) {
				outDecls.push(orRewriteDecl(f.moduleName, d, active));
			}
			outFiles.push({
				moduleName: f.moduleName,
				outputPath: f.outputPath,
				isTest: f.isTest,
				headerComments: f.headerComments,
				imports: f.imports,
				requiredHelpers: f.requiredHelpers,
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

	function orOptionRefInner(ty:Null<TType<RustTyExt>>):Null<TType<RustTyExt>> {
		if (ty == null) {
			return null;
		}
		return switch (ty) {
			case TTyExt(RTRef(false, _, TTyNullable(inner))) if (isNonCopyCandidateType(inner)):
				inner;
			case TTyNullable(inner) if (isNonCopyCandidateType(inner)):
				inner;
			case _:
				null;
		};
	}

	function orIsOwnedOptionTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyNullable(inner): isNonCopyCandidateType(inner);
			case _: false;
		};
	}

	function orCollectDecl(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		switch (decl) {
			case DFunc(fn):
				orMaybeRecordFunc(moduleName, null, true, fn, entries);
			case DClass(c):
				for (m in c.methods) {
					orMaybeRecordFunc(moduleName, c.name, false, m, entries);
				}
				for (sm in c.staticMethods) {
					orMaybeRecordFunc(moduleName, c.name, true, sm, entries);
				}
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					orMaybeRecordFunc(moduleName, typeName, m.isStatic, m, entries);
				}
			case DExt(RDAttr(_, inner)):
				orCollectDecl(moduleName, inner, entries);
			case _:
		}
	}

	function orMaybeRecordFunc(
		moduleName:String,
		ownerName:Null<String>,
		isStatic:Bool,
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Void {
		if (fn.body == null) {
			return;
		}
		var paramOffset = (!isStatic && fn.params.length > 0 && fn.params[0].name == "self") ? 1 : 0;
		var params:Array<Int> = [];
		var i = paramOffset;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (!p.isMutable && !p.isInout && orOptionRefInner(p.ty) != null) {
				if (!orIsOwnedOptionTy(p.ty) || isInternalVisibility(fn.visibility)) {
					params.push(i);
				}
			}
			i = i + 1;
		}
		if (params.length > 0) {
			entries.push({
				moduleName: moduleName,
				ownerName: ownerName,
				isStatic: isStatic,
				name: fn.name,
				paramOffset: paramOffset,
				rewrittenParams: params
			});
		}
	}

	function orFilterDecl(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):Bool {
		var changed = false;
		switch (decl) {
			case DFunc(fn):
				var entry = findEntry(entries, moduleName, null, true, fn.name);
				if (entry != null && orFilterFunc(fn, entry, moduleName, entries)) changed = true;
			case DClass(c):
				for (m in c.methods) {
					var entry = findEntry(entries, moduleName, c.name, false, m.name);
					if (entry != null && orFilterFunc(m, entry, moduleName, entries)) changed = true;
				}
				for (sm in c.staticMethods) {
					var entry = findEntry(entries, moduleName, c.name, true, sm.name);
					if (entry != null && orFilterFunc(sm, entry, moduleName, entries)) changed = true;
				}
			case DExt(RDImplBlock(typeName, _, methods, _)):
				for (m in methods) {
					var entry = findEntry(entries, moduleName, typeName, m.isStatic, m.name);
					if (entry != null && orFilterFunc(m, entry, moduleName, entries)) changed = true;
				}
			case DExt(RDAttr(_, inner)):
				if (orFilterDecl(moduleName, inner, entries)) changed = true;
			case _:
		}
		return changed;
	}

	function orFilterFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entry:RewriteEntry,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Bool {
		if (fn.body == null || entry.rewrittenParams.length == 0) {
			return false;
		}
		var kept:Array<Int> = [];
		var removed = false;
		for (idx in entry.rewrittenParams) {
			var pName = fn.params[idx].name;
			if (orStmtsAllowOptionRef(fn.body, pName, moduleName, entries)) {
				kept.push(idx);
			} else {
				removed = true;
			}
		}
		if (removed) {
			entry.rewrittenParams = kept;
		}
		return removed;
	}

	function orPatternBinds(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (pat) {
			case PBind(bn, _): bn == name;
			case PEnum(_, _, args):
				for (a in args) {
					if (orPatternBinds(a, name)) return true;
				}
				false;
			case PRecord(fields):
				for (f in fields) {
					if (orPatternBinds(f.pattern, name)) return true;
				}
				false;
			case POr(pats):
				for (p in pats) {
					if (orPatternBinds(p, name)) return true;
				}
				false;
			case _:
				false;
		};
	}

	function orPatternBoundNames(pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, out:Array<String>):Void {
		switch (pat) {
			case PBind(n, _):
				if (n != "_" && out.indexOf(n) < 0) out.push(n);
			case PEnum(_, _, subs) | POr(subs):
				for (s in subs) orPatternBoundNames(s, out);
			case PRecord(fields):
				for (f in fields) orPatternBoundNames(f.pattern, out);
			case _:
		}
	}

	function orExprAllowsBorrowedBinding(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		bound:String
	):Bool {
		return switch (e.kind) {
			case EIdent(n):
				n != bound;
			case ECall(TCTMethod(recv, mn), args):
				var recvOk = switch (recv.kind) {
					case EIdent(n) if (n == bound): !brbr.targets.rust.passes.RustMutInferPass.isAnyMutSelfMethodName(mn, passState.mutSelfMethods);
					case _: orExprAllowsBorrowedBinding(recv, bound);
				};
				if (!recvOk) return false;
				for (a in args) {
					if (!orExprAllowsBorrowedBinding(a, bound)) return false;
				}
				true;
			case ECall(target, args):
				switch (target) {
					case TCTClosure(c): if (!orExprAllowsBorrowedBinding(c, bound)) return false;
					case _:
				}
				for (a in args) {
					if (!orExprAllowsBorrowedBinding(a, bound)) return false;
				}
				true;
			case EExt(REPathCall(_, args)) | EExt(REVecMacro(args)) | EExt(RESliceLit(args)) | EExt(REFormatMacro(_, args)):
				for (a in args) {
					if (!orExprAllowsBorrowedBinding(a, bound)) return false;
				}
				true;
			case EField(o, _):
				switch (o.kind) {
					case EIdent(n) if (n == bound): true;
					case _: orExprAllowsBorrowedBinding(o, bound);
				};
			case EIndex(a, idx):
				var aOk = switch (a.kind) {
					case EIdent(n) if (n == bound): true;
					case _: orExprAllowsBorrowedBinding(a, bound);
				};
				aOk && orExprAllowsBorrowedBinding(idx, bound);
			case EBinary(_, l, r):
				orExprAllowsBorrowedBinding(l, bound) && orExprAllowsBorrowedBinding(r, bound);
			case EUnary(_, o) | ECast(o, _, _) | EExt(RETryOp(o)) | EExt(REBorrowCall(o, _)):
				orExprAllowsBorrowedBinding(o, bound);
			case ECond(c, t, f) | EExt(REIfExpr(c, t, f)):
				orExprAllowsBorrowedBinding(c, bound) && orExprAllowsBorrowedBinding(t, bound) && orExprAllowsBorrowedBinding(f, bound);
			case EExt(RERef(false, inner)):
				switch (inner.kind) {
					case EIdent(n) if (n == bound): true;
					case _: orExprAllowsBorrowedBinding(inner, bound);
				};
			case EExt(REClone(inner)) | EExt(REDeref(inner)) | EExt(RERef(_, inner)):
				!orExprMentionsIdent(inner, bound);
			case EExt(RERcRefCellNew(inner)) | EExt(REBoxNew(inner)) | EExt(REVecWithCapacity(inner)):
				orExprAllowsBorrowedBinding(inner, bound);
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) {
					if (!orExprAllowsBorrowedBinding(f.value, bound)) return false;
				}
				spread == null || orExprAllowsBorrowedBinding(spread, bound);
			case EExt(REStructEnumMatch(subj, arms)):
				if (!orExprAllowsBorrowedBinding(subj, bound)) return false;
				for (a in arms) {
					if (!orExprAllowsBorrowedBinding(a.value, bound)) return false;
				}
				true;
			case EExt(REStaticMutexSet(_, v)):
				orExprAllowsBorrowedBinding(v, bound);
			case EExt(REMoveClosure(_, _, st)) | EExt(REBorrowClosure(_, _, st)):
				orStmtsAllowBorrowedBinding(st, bound);
			case EBlockExpr(st, tail):
				orStmtsAllowBorrowedBinding(st, bound) && (tail == null || orExprAllowsBorrowedBinding(tail, bound));
			case EExt(REBlockUnit(st)) | EExt(REUnsafe(st)):
				orStmtsAllowBorrowedBinding(st, bound);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) {
					if (!orExprAllowsBorrowedBinding(el, bound)) return false;
				}
				true;
			case EExt(REMatchArm(subj, arms)):
				if (!orExprAllowsBorrowedBinding(subj, bound)) return false;
				for (a in arms) {
					if (!orPatternBinds(a.pat, bound)) {
						if (a.guard != null && !orExprAllowsBorrowedBinding(a.guard, bound)) return false;
						if (!orExprAllowsBorrowedBinding(a.value, bound)) return false;
					}
				}
				true;
			case _:
				true;
		};
	}

	function orStmtsAllowBorrowedBinding(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		bound:String
	):Bool {
		for (s in stmts) {
			var ok = switch (s) {
				case SLocal(_, _, _, init, _):
					init == null || orExprAllowsBorrowedBinding(init, bound);
				case SAssign(l, _, r, _):
					orExprAllowsBorrowedBinding(l, bound) && orExprAllowsBorrowedBinding(r, bound);
				case SExpr(e, _) | SThrow(e, _) | SExt(RSExprTail(e)):
					orExprAllowsBorrowedBinding(e, bound);
				case SReturn(e, _):
					e == null || orExprAllowsBorrowedBinding(e, bound);
				case SIf(c, tb, eb, _):
					orExprAllowsBorrowedBinding(c, bound)
					&& orStmtsAllowBorrowedBinding(tb, bound)
					&& (eb == null || orStmtsAllowBorrowedBinding(eb, bound));
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					orExprAllowsBorrowedBinding(c, bound) && orStmtsAllowBorrowedBinding(b, bound);
				case SForIter(_, it, b, _):
					orExprAllowsBorrowedBinding(it, bound) && orStmtsAllowBorrowedBinding(b, bound);
				case SForRange(_, st, en, _, b, _):
					orExprAllowsBorrowedBinding(st, bound) && orExprAllowsBorrowedBinding(en, bound) && orStmtsAllowBorrowedBinding(b, bound);
				case SBlock(b, _) | SExt(RSLoop(b)):
					orStmtsAllowBorrowedBinding(b, bound);
				case SExt(RSThrowPanic(e)):
					orExprAllowsBorrowedBinding(e, bound);
				case SExt(RSTryCatchPanic(tb, en, _, cb)):
					orStmtsAllowBorrowedBinding(tb, bound) && (en == bound || orStmtsAllowBorrowedBinding(cb, bound));
				case SExt(RSTryCatchMultiPanic(tb, cs)):
					var cOk = orStmtsAllowBorrowedBinding(tb, bound);
					if (cOk) {
						for (c in cs) {
							if (c.errName != bound && !orStmtsAllowBorrowedBinding(c.body, bound)) { cOk = false; break; }
						}
					}
					cOk;
				case SExt(RSRecFn(rn, _, _, b)):
					rn == bound || orStmtsAllowBorrowedBinding(b, bound);
				case SExt(RSMatchArmBlock(pat, g, b)):
					orPatternBinds(pat, bound) || ((g == null || orExprAllowsBorrowedBinding(g, bound)) && orStmtsAllowBorrowedBinding(b, bound));
				case STryCatch(tb, cn, _, cb, fb, _):
					orStmtsAllowBorrowedBinding(tb, bound)
					&& (cn == bound || orStmtsAllowBorrowedBinding(cb, bound))
					&& (fb == null || orStmtsAllowBorrowedBinding(fb, bound));
				case SExt(RSMutAssign(t, v)):
					orExprAllowsBorrowedBinding(t, bound) && orExprAllowsBorrowedBinding(v, bound);
				case SExt(RSLetElse(_, init, eb)):
					orExprAllowsBorrowedBinding(init, bound) && orStmtsAllowBorrowedBinding(eb, bound);
				case SSwitch(subj, cases, def, _):
					var sOk = orExprAllowsBorrowedBinding(subj, bound);
					if (sOk) {
						for (c in cases) {
							if (!orPatternBinds(c.pattern, bound)) {
								if (c.guard != null && !orExprAllowsBorrowedBinding(c.guard, bound)) { sOk = false; break; }
								if (!orStmtsAllowBorrowedBinding(c.body, bound)) { sOk = false; break; }
							}
						}
					}
					sOk && (def == null || orStmtsAllowBorrowedBinding(def, bound));
				case _:
					true;
			};
			if (!ok) return false;
		}
		return true;
	}

	function orIsParamOrUnwrappedScrutinee(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name;
			case EExt(REDeref(inner)) | EExt(REClone(inner)):
				orIsParamOrUnwrappedScrutinee(inner, name);
			case ECall(TCTMethod(inner, "as_ref"), []):
				orIsParamOrUnwrappedScrutinee(inner, name);
			case _:
				false;
		};
	}

	function orExprMentionsIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, target:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == target;
			case ELit(_): false;
			case EField(o, _): orExprMentionsIdent(o, target);
			case EIndex(a, idx): orExprMentionsIdent(a, target) || orExprMentionsIdent(idx, target);
			case EBinary(_, l, r): orExprMentionsIdent(l, target) || orExprMentionsIdent(r, target);
			case EUnary(_, o) | ECast(o, _, _) | EExt(RETryOp(o)) | EExt(REClone(o)) | EExt(REDeref(o)) | EExt(RERef(_, o)) | EExt(REBorrowCall(o, _)) | EExt(RERcRefCellNew(o)) | EExt(REBoxNew(o)) | EExt(REVecWithCapacity(o)):
				orExprMentionsIdent(o, target);
			case ECond(c, t, f) | EExt(REIfExpr(c, t, f)):
				orExprMentionsIdent(c, target) || orExprMentionsIdent(t, target) || orExprMentionsIdent(f, target);
			case ECall(callTarget, args):
				var tMentions = switch (callTarget) {
					case TCTMethod(r, _): orExprMentionsIdent(r, target);
					case TCTClosure(c): orExprMentionsIdent(c, target);
					case _: false;
				};
				if (tMentions) return true;
				for (a in args) if (orExprMentionsIdent(a, target)) return true;
				false;
			case EExt(REPathCall(_, args)) | EExt(REVecMacro(args)) | EExt(RESliceLit(args)) | EExt(REFormatMacro(_, args)) | EArrayLit(args) | ETupleLit(args):
				for (a in args) if (orExprMentionsIdent(a, target)) return true;
				false;
			case _: true;
		};
	}

	function orStmtsAllowOptionRef(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Bool {
		for (si in 0...stmts.length) {
			var s = stmts[si];
			switch (s) {
				case SExt(RSLetElse(pat, init, elseBody)):
					if (!orExprAllowsOptionRef(init, name, moduleName, entries, true)) return false;
					if (!orStmtsAllowOptionRef(elseBody, name, moduleName, entries)) return false;
					if (orPatternBinds(pat, name)) {
						var initBase = init;
						while (true) {
							switch (initBase.kind) {
								case EExt(REClone(inner)) | EExt(RERef(_, inner)) | EExt(REDeref(inner)):
									initBase = inner;
								case _:
									break;
							}
						}
						var shadowsSelf = switch (initBase.kind) {
							case EIdent(n) if (n == name): true;
							case _: false;
						};
						return shadowsSelf ? orStmtsAllowBorrowedBinding(stmts.slice(si + 1), name) : true;
					}
				case _:
					if (!orStmtAllowsOptionRef(s, name, moduleName, entries)) return false;
			}
		}
		return true;
	}

	function orStmtAllowsOptionRef(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		name:String,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _):
				init == null || orExprAllowsOptionRef(init, name, moduleName, entries, false);
			case SAssign(lhs, _, rhs, _):
				orExprAllowsOptionRef(lhs, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(rhs, name, moduleName, entries, false);
			case SExpr(e, _):
				orExprAllowsOptionRef(e, name, moduleName, entries, false);
			case SReturn(e, _):
				e == null || orExprAllowsOptionRef(e, name, moduleName, entries, false);
			case SThrow(e, _):
				orExprAllowsOptionRef(e, name, moduleName, entries, false);
			case SIf(cond, tb, eb, _):
				orExprAllowsOptionRef(cond, name, moduleName, entries, false)
				&& orStmtsAllowOptionRef(tb, name, moduleName, entries)
				&& (eb == null || orStmtsAllowOptionRef(eb, name, moduleName, entries));
			case SWhile(cond, body, _):
				orExprAllowsOptionRef(cond, name, moduleName, entries, false)
				&& orStmtsAllowOptionRef(body, name, moduleName, entries);
			case SDoWhile(body, cond, _):
				orStmtsAllowOptionRef(body, name, moduleName, entries)
				&& orExprAllowsOptionRef(cond, name, moduleName, entries, false);
			case SForIter(_, iter, body, _):
				orExprAllowsOptionRef(iter, name, moduleName, entries, false)
				&& orStmtsAllowOptionRef(body, name, moduleName, entries);
			case SForRange(_, st, en, _, body, _):
				orExprAllowsOptionRef(st, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(en, name, moduleName, entries, false)
				&& orStmtsAllowOptionRef(body, name, moduleName, entries);
			case SSwitch(subj, cases, def, _):
				var isSubjParam = orIsParamOrUnwrappedScrutinee(subj, name);
				if (!orExprAllowsOptionRef(subj, name, moduleName, entries, true)) return false;
				for (c in cases) {
					var shadows = orPatternBinds(c.pattern, name);
					if (isSubjParam) {
						var boundNames:Array<String> = [];
						orPatternBoundNames(c.pattern, boundNames);
						for (bn in boundNames) {
							if (c.guard != null && !orExprAllowsBorrowedBinding(c.guard, bn)) return false;
							if (!orStmtsAllowBorrowedBinding(c.body, bn)) return false;
						}
					}
					if (!shadows) {
						if (c.guard != null && !orExprAllowsOptionRef(c.guard, name, moduleName, entries, false)) return false;
						if (!orStmtsAllowOptionRef(c.body, name, moduleName, entries)) return false;
					}
				}
				if (def != null && !orStmtsAllowOptionRef(def, name, moduleName, entries)) return false;
				true;
			case SBlock(body, _):
				orStmtsAllowOptionRef(body, name, moduleName, entries);
			case SExt(RSMatchArmBlock(pat, guard, body)):
				if (orPatternBinds(pat, name)) return true;
				(guard == null || orExprAllowsOptionRef(guard, name, moduleName, entries, false))
				&& orStmtsAllowOptionRef(body, name, moduleName, entries);
			case SExt(RSMutAssign(t, v)):
				orExprAllowsOptionRef(t, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(v, name, moduleName, entries, false);
			case SExt(RSLoop(body)):
				orStmtsAllowOptionRef(body, name, moduleName, entries);
			case SExt(RSExprTail(expr)):
				orExprAllowsOptionRef(expr, name, moduleName, entries, false);
			case SExt(RSTryCatchPanic(tryBody, _, _, catchBody)):
				orStmtsAllowOptionRef(tryBody, name, moduleName, entries)
				&& orStmtsAllowOptionRef(catchBody, name, moduleName, entries);
			case SExt(RSTryCatchMultiPanic(tryBody, catches)):
				if (!orStmtsAllowOptionRef(tryBody, name, moduleName, entries)) return false;
				for (c in catches) {
					if (!orStmtsAllowOptionRef(c.body, name, moduleName, entries)) return false;
				}
				true;
			case STryCatch(tb, _, _, cb, fin, _):
				orStmtsAllowOptionRef(tb, name, moduleName, entries)
				&& orStmtsAllowOptionRef(cb, name, moduleName, entries)
				&& (fin == null || orStmtsAllowOptionRef(fin, name, moduleName, entries));
			case SExt(RSLetElse(_, init, elseBody)):
				(orIsParamOrUnwrappedScrutinee(init, name) || orExprAllowsOptionRef(init, name, moduleName, entries, false))
				&& orStmtsAllowOptionRef(elseBody, name, moduleName, entries);
			case SExt(RSThrowPanic(expr)):
				orExprAllowsOptionRef(expr, name, moduleName, entries, false);
			case SExt(RSRecFn(fnName, params, _, body)):
				if (fnName == name) return true;
				for (p in params) if (p.name == name) return true;
				orStmtsAllowOptionRef(body, name, moduleName, entries);
			case SBreak(_) | SContinue(_) | SComment(_):
				true;
			case _:
				false;
		};
	}

	function orCheckCallArgs(
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		entry:Null<RewriteEntry>,
		name:String,
		moduleName:String,
		entries:Array<RewriteEntry>
	):Bool {
		var i = 0;
		while (i < args.length) {
			var allowedHere = entry != null && containsInt(entry.rewrittenParams, i + entry.paramOffset);
			if (!orExprAllowsOptionRef(args[i], name, moduleName, entries, allowedHere)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	function orExprAllowsOptionRef(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		name:String,
		moduleName:String,
		entries:Array<RewriteEntry>,
		allowBareParam:Bool
	):Bool {
		return switch (e.kind) {
			case EIdent(n):
				n != name || allowBareParam;
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, m):
						var allowRecv = (m == "is_some" || m == "is_none" || m == "as_ref") && args.length == 0;
						if (!orExprAllowsOptionRef(recv, name, moduleName, entries, allowRecv)) return false;
						var callEntry = findUniqueMethodEntry(entries, m);
						orCheckCallArgs(args, callEntry, name, moduleName, entries);
					case TCTStaticMethod(cls, fn):
						var callEntry = findEntry(entries, null, cls, true, fn);
						orCheckCallArgs(args, callEntry, name, moduleName, entries);
					case TCTFreeFunc(fn, modName):
						var callEntry = findFreeFuncEntry(entries, modName, moduleName, fn);
						orCheckCallArgs(args, callEntry, name, moduleName, entries);
					case TCTClosure(c):
						orExprAllowsOptionRef(c, name, moduleName, entries, false)
						&& orCheckCallArgs(args, null, name, moduleName, entries);
					case _:
						orCheckCallArgs(args, null, name, moduleName, entries);
				};
			case EExt(REPathCall(segs, args)):
				var callEntry:Null<RewriteEntry> = null;
				if (segs.length == 2) {
					callEntry = findEntry(entries, null, segs[0], true, segs[1]);
				} else if (segs.length == 1) {
					callEntry = findEntry(entries, moduleName, null, true, segs[0]);
				}
				orCheckCallArgs(args, callEntry, name, moduleName, entries);
			case EExt(REMatchArm(subj, arms)):
				var isSubjParam = orIsParamOrUnwrappedScrutinee(subj, name);
				if (!orExprAllowsOptionRef(subj, name, moduleName, entries, true)) return false;
				for (a in arms) {
					if (isSubjParam) {
						var boundNames:Array<String> = [];
						orPatternBoundNames(a.pat, boundNames);
						for (bn in boundNames) {
							if (a.guard != null && !orExprAllowsBorrowedBinding(a.guard, bn)) return false;
							if (!orExprAllowsBorrowedBinding(a.value, bn)) return false;
						}
					}
					if (!orPatternBinds(a.pat, name)) {
						if (a.guard != null && !orExprAllowsOptionRef(a.guard, name, moduleName, entries, false)) return false;
						if (!orExprAllowsOptionRef(a.value, name, moduleName, entries, false)) return false;
					}
				}
				true;
			case EExt(REDeref(inner)) | EExt(REClone(inner)):
				if (allowBareParam && orIsParamOrUnwrappedScrutinee(inner, name)) {
					true;
				} else {
					orExprAllowsOptionRef(inner, name, moduleName, entries, false);
				}
			case EExt(RERef(false, inner)):
				if (allowBareParam && orIsParamOrUnwrappedScrutinee(inner, name)) {
					true;
				} else {
					orExprAllowsOptionRef(inner, name, moduleName, entries, false);
				}
			case EExt(RERef(true, inner)):
				orExprAllowsOptionRef(inner, name, moduleName, entries, false);
			case EExt(REIfExpr(c, t, f)):
				orExprAllowsOptionRef(c, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(t, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(f, name, moduleName, entries, false);
			case EBinary(_, l, r):
				orExprAllowsOptionRef(l, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(r, name, moduleName, entries, false);
			case EUnary(_, o):
				orExprAllowsOptionRef(o, name, moduleName, entries, false);
			case EField(o, _):
				orExprAllowsOptionRef(o, name, moduleName, entries, false);
			case EIndex(a, idx):
				orExprAllowsOptionRef(a, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(idx, name, moduleName, entries, false);
			case ECast(o, _, _):
				orExprAllowsOptionRef(o, name, moduleName, entries, false);
			case ECond(c, t, f):
				orExprAllowsOptionRef(c, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(t, name, moduleName, entries, false)
				&& orExprAllowsOptionRef(f, name, moduleName, entries, false);
			case EBlockExpr(st, tail):
				orStmtsAllowOptionRef(st, name, moduleName, entries)
				&& (tail == null || orExprAllowsOptionRef(tail, name, moduleName, entries, false));
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) {
					if (!orExprAllowsOptionRef(el, name, moduleName, entries, false)) return false;
				}
				true;
			case ERecordLit(_, fields):
				for (f in fields) {
					if (!orExprAllowsOptionRef(f.value, name, moduleName, entries, false)) return false;
				}
				true;
			case ELambda(ps, _, body):
				var sh = false;
				for (p in ps) if (p.name == name) { sh = true; break; }
				sh ? true : switch (body) {
					case TLBExpr(b): orExprAllowsOptionRef(b, name, moduleName, entries, false);
					case TLBBlock(ss): orStmtsAllowOptionRef(ss, name, moduleName, entries);
				};
			case EExt(REVecMacro(elems)) | EExt(RESliceLit(elems)):
				for (el in elems) {
					if (!orExprAllowsOptionRef(el, name, moduleName, entries, false)) return false;
				}
				true;
			case EExt(REFormatMacro(_, args)):
				for (a in args) {
					if (!orExprAllowsOptionRef(a, name, moduleName, entries, false)) return false;
				}
				true;
			case EExt(REStructLit(_, fields, spread)):
				for (f in fields) {
					if (!orExprAllowsOptionRef(f.value, name, moduleName, entries, false)) return false;
				}
				spread == null || orExprAllowsOptionRef(spread, name, moduleName, entries, false);
			case EExt(RETryOp(inner)) | EExt(RERcRefCellNew(inner)) | EExt(REBoxNew(inner)) | EExt(REVecWithCapacity(inner)):
				orExprAllowsOptionRef(inner, name, moduleName, entries, false);
			case EExt(REBorrowCall(recv, _)):
				orExprAllowsOptionRef(recv, name, moduleName, entries, false);
			case EExt(REStaticMutexSet(_, v)):
				orExprAllowsOptionRef(v, name, moduleName, entries, false);
			case EExt(REBlockUnit(st)) | EExt(REUnsafe(st)) | EExt(REMoveClosure(_, _, st)) | EExt(REBorrowClosure(_, _, st)):
				orStmtsAllowOptionRef(st, name, moduleName, entries);
			case EExt(REStructEnumMatch(subj, arms)):
				if (!orExprAllowsOptionRef(subj, name, moduleName, entries, false)) return false;
				for (a in arms) {
					if (!orExprAllowsOptionRef(a.value, name, moduleName, entries, false)) return false;
				}
				true;
			case _:
				true;
		};
	}

	function orRewriteDecl(
		moduleName:String,
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Array<RewriteEntry>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DFunc(fn):
				var entry = findEntry(entries, moduleName, null, true, fn.name);
				DFunc(orRewriteFunc(fn, entry, moduleName, entries));
			case DClass(c):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in c.methods) {
					var entry = findEntry(entries, moduleName, c.name, false, m.name);
					outMethods.push(orRewriteFunc(m, entry, moduleName, entries));
				}
				var outStatic:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in c.staticMethods) {
					var entry = findEntry(entries, moduleName, c.name, true, sm.name);
					outStatic.push(orRewriteFunc(sm, entry, moduleName, entries));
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
					ctor: c.ctor != null ? orRewriteFunc(c.ctor, null, moduleName, entries) : null,
					fields: c.fields,
					methods: outMethods,
					statics: c.statics,
					staticMethods: outStatic,
					span: c.span
				});
			case DExt(RDImplBlock(typeName, tps, methods, consts)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					var entry = findEntry(entries, moduleName, typeName, m.isStatic, m.name);
					outMethods.push(orRewriteFunc(m, entry, moduleName, entries));
				}
				DExt(RDImplBlock(typeName, tps, outMethods, consts));
			case DExt(RDTraitImpl(traitName, typeName, tps, methods)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					outMethods.push(orRewriteFunc(m, null, moduleName, entries));
				}
				DExt(RDTraitImpl(traitName, typeName, tps, outMethods));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, orRewriteDecl(moduleName, inner, entries)));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var outHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) outHelpers.push(orRewriteFunc(h, null, moduleName, entries));
				var outStaticHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sh in staticHelpers) outStaticHelpers.push(orRewriteFunc(sh, null, moduleName, entries));
				var outCases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					outCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: orRewriteStmts(tc.body, moduleName, entries, []),
						span: tc.span
					});
				}
				DTestSuite(name, outHelpers, outStaticHelpers, outCases, span);
			case _:
				decl;
		};
	}

	var curOptRefTypes:Map<String, TType<RustTyExt>> = new Map();

	function orRewriteFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entry:Null<RewriteEntry>,
		moduleName:String,
		entries:Array<RewriteEntry>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var outParams:Array<TParam<RustTyExt>> = [];
		var optRefParams:Array<String> = [];
		var prevOptRefTypes = curOptRefTypes;
		curOptRefTypes = new Map();
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			var newTy = p.ty;
			if (entry != null && containsInt(entry.rewrittenParams, i)) {
				var inner = orOptionRefInner(p.ty);
				if (inner != null) {
					newTy = TTyNullable(TTyExt(RTRef(false, null, inner)));
					optRefParams.push(p.name);
					curOptRefTypes.set(p.name, newTy);
				}
			}
			outParams.push({
				name: p.name, label: p.label, ty: newTy, isMutable: p.isMutable,
				isOptional: p.isOptional, isInout: p.isInout, defaultExpr: p.defaultExpr, span: p.span
			});
			i = i + 1;
		}
		var body = fn.body != null ? orRewriteStmts(fn.body, moduleName, entries, optRefParams) : null;
		curOptRefTypes = prevOptRefTypes;
		return {
			name: fn.name, visibility: fn.visibility, typeParams: fn.typeParams,
			params: outParams, retType: fn.retType,
			body: body,
			isStatic: fn.isStatic, isAsync: fn.isAsync, isOverride: fn.isOverride, span: fn.span
		};
	}

	function orUnwrapScrutinee(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		optRefParams:Array<String>
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (e.kind) {
			case EExt(REDeref(inner)) | EExt(REClone(inner)) | ECall(TCTMethod(inner, "as_ref"), []):
				switch (inner.kind) {
					case EIdent(n) if (optRefParams.indexOf(n) >= 0):
						inner;
					case _:
						var deep = orUnwrapScrutinee(inner, optRefParams);
						deep != null ? deep : null;
				};
			case _:
				null;
		};
	}

	function orShadowNames(names:Array<String>, pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>):Array<String> {
		if (names == null || names.length == 0) return names;
		var next:Array<String> = [];
		for (n in names) {
			if (!orPatternBinds(pat, n)) next.push(n);
		}
		return next;
	}

	function orAddBorrowed(
		existing:Array<String>,
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>
	):Array<String> {
		var bound:Array<String> = [];
		orPatternBoundNames(pat, bound);
		if (bound.length == 0) return existing;
		var next:Array<String> = existing != null ? existing.copy() : [];
		for (bn in bound) {
			if (next.indexOf(bn) < 0) next.push(bn);
		}
		return next;
	}

	function orIsOptRefIdent(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		optRefParams:Array<String>
	):Bool {
		return switch (e.kind) {
			case EIdent(n): optRefParams.indexOf(n) >= 0;
			case _: false;
		};
	}

	function orRewriteOptionArg(
		arg:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		moduleName:String,
		entries:Array<RewriteEntry>,
		optRefParams:Array<String>,
		?borrowedBindings:Array<String>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var unwrapped = switch (arg.kind) {
			case EExt(RERef(false, inner)):
				switch (inner.kind) {
					case EExt(REClone(ci)): ci;
					case _: inner;
				};
			case EExt(REClone(ci)): ci;
			case _: arg;
		};
		switch (unwrapped.kind) {
			case EIdent("None") | EQualifiedIdent("Option", "None"):
				return unwrapped;
			case EIdent(n) if (optRefParams.indexOf(n) >= 0):
				return unwrapped;
			case ECall(TCTFreeFunc("Some", tp), [val]):
				var rVal = orRewriteExpr(val, moduleName, entries, optRefParams, borrowedBindings);
				var borrowed = orBorrowOptionInner(rVal);
				return { kind: ECall(TCTFreeFunc("Some", tp), [borrowed]), ty: arg.ty, span: arg.span };
			case EExt(REPathCall(segs, [val])) if (segs.length == 1 && segs[0] == "Some"):
				var rVal = orRewriteExpr(val, moduleName, entries, optRefParams, borrowedBindings);
				var borrowed = orBorrowOptionInner(rVal);
				return { kind: EExt(REPathCall(segs, [borrowed])), ty: arg.ty, span: arg.span };
			case _:
				var rArg = orRewriteExpr(unwrapped, moduleName, entries, optRefParams, borrowedBindings);
				var isOptStr = rArg.ty != null && switch (rArg.ty) {
					case TTyNullable(TTyScalar(TSString)): true;
					case _: false;
				};
				var refMethod = isOptStr ? "as_deref" : "as_ref";
				return { kind: ECall(TCTMethod(rArg, refMethod), []), ty: arg.ty, span: arg.span };
		}
	}

	function orBorrowOptionInner(
		val:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (val.kind) {
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EExt(REDeref(refExpr)):
						refExpr;
					case _:
						{ kind: EExt(RERef(false, inner)), ty: TTyExt(RTRef(false, null, inner.ty)), span: val.span };
				};
			case EExt(RERef(false, _)):
				val;
			case _:
				{ kind: EExt(RERef(false, val)), ty: TTyExt(RTRef(false, null, val.ty)), span: val.span };
		};
	}

	function orRewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		moduleName:String,
		entries:Array<RewriteEntry>,
		optRefParams:Array<String>,
		?borrowedBindings:Array<String>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var curParams = optRefParams;
		var curBorrowed = borrowedBindings;
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (s in stmts) {
			switch (s) {
				case SExt(RSLetElse(pat, init, elseBody)):
					var rInit = orRewriteExpr(init, moduleName, entries, curParams, curBorrowed);
					var unwrapped = orUnwrapScrutinee(rInit, curParams);
					if (unwrapped != null) rInit = unwrapped;
					var isOptRef = orIsOptRefIdent(rInit, curParams);
					out.push(SExt(RSLetElse(pat, rInit, orRewriteStmts(elseBody, moduleName, entries, curParams, curBorrowed))));
					if (curParams.length > 0) {
						curParams = orShadowNames(curParams, pat);
					}
					if (isOptRef) {
						curBorrowed = orAddBorrowed(curBorrowed, pat);
					} else if (curBorrowed != null && curBorrowed.length > 0) {
						curBorrowed = orShadowNames(curBorrowed, pat);
					}
				case SLocal(n, ty, m, init, sp):
					var rInit = init != null ? orRewriteExpr(init, moduleName, entries, curParams, curBorrowed) : null;
					out.push(SLocal(n, ty, m, rInit, sp));
					if (curParams.indexOf(n) >= 0) {
						curParams = [for (p in curParams) if (p != n) p];
					}
					if (curBorrowed != null && curBorrowed.indexOf(n) >= 0) {
						curBorrowed = [for (b in curBorrowed) if (b != n) b];
					}
				case _:
					out.push(orRewriteStmt(s, moduleName, entries, curParams, curBorrowed));
			}
		}
		return out;
	}

	function orRewriteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		moduleName:String,
		entries:Array<RewriteEntry>,
		optRefParams:Array<String>,
		?borrowedBindings:Array<String>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? orRewriteExpr(init, moduleName, entries, optRefParams, borrowedBindings) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(orRewriteExpr(t, moduleName, entries, optRefParams, borrowedBindings), op, orRewriteExpr(v, moduleName, entries, optRefParams, borrowedBindings), sp);
			case SExpr(e, sp):
				SExpr(orRewriteExpr(e, moduleName, entries, optRefParams, borrowedBindings), sp);
			case SReturn(e, sp):
				SReturn(e != null ? orRewriteExpr(e, moduleName, entries, optRefParams, borrowedBindings) : null, sp);
			case SThrow(e, sp):
				SThrow(orRewriteExpr(e, moduleName, entries, optRefParams, borrowedBindings), sp);
			case SIf(c, tb, eb, sp):
				SIf(orRewriteExpr(c, moduleName, entries, optRefParams, borrowedBindings), orRewriteStmts(tb, moduleName, entries, optRefParams, borrowedBindings), eb != null ? orRewriteStmts(eb, moduleName, entries, optRefParams, borrowedBindings) : null, sp);
			case SWhile(c, body, sp):
				SWhile(orRewriteExpr(c, moduleName, entries, optRefParams, borrowedBindings), orRewriteStmts(body, moduleName, entries, optRefParams, borrowedBindings), sp);
			case SDoWhile(body, c, sp):
				SDoWhile(orRewriteStmts(body, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(c, moduleName, entries, optRefParams, borrowedBindings), sp);
			case SForIter(n, it, body, sp):
				SForIter(n, orRewriteExpr(it, moduleName, entries, optRefParams, borrowedBindings), orRewriteStmts(body, moduleName, entries, optRefParams, borrowedBindings), sp);
			case SForRange(n, st, en, inc, body, sp):
				SForRange(n, orRewriteExpr(st, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(en, moduleName, entries, optRefParams, borrowedBindings), inc, orRewriteStmts(body, moduleName, entries, optRefParams, borrowedBindings), sp);
			case SSwitch(subj, cases, def, sp):
				var rSubj = orRewriteExpr(subj, moduleName, entries, optRefParams, borrowedBindings);
				var unwrapped = orUnwrapScrutinee(rSubj, optRefParams);
				if (unwrapped != null) rSubj = orRewriteExpr(unwrapped, moduleName, entries, optRefParams, borrowedBindings);
				var isOptRef = orIsOptRefIdent(rSubj, optRefParams);
				var outCases:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (c in cases) {
					var innerParams = optRefParams.length > 0 ? orShadowNames(optRefParams, c.pattern) : optRefParams;
					var innerBorrowed = isOptRef ? orAddBorrowed(borrowedBindings, c.pattern) : orShadowNames(borrowedBindings, c.pattern);
					outCases.push({
						pattern: c.pattern,
						guard: c.guard != null ? orRewriteExpr(c.guard, moduleName, entries, innerParams, innerBorrowed) : null,
						body: orRewriteStmts(c.body, moduleName, entries, innerParams, innerBorrowed)
					});
				}
				SSwitch(rSubj, outCases, def != null ? orRewriteStmts(def, moduleName, entries, optRefParams, borrowedBindings) : null, sp);
			case SBlock(body, sp):
				SBlock(orRewriteStmts(body, moduleName, entries, optRefParams, borrowedBindings), sp);
			case SExt(RSMatchArmBlock(pat, guard, body)):
				var innerParams = optRefParams.length > 0 ? orShadowNames(optRefParams, pat) : optRefParams;
				var innerBorrowed = orShadowNames(borrowedBindings, pat);
				SExt(RSMatchArmBlock(pat, guard != null ? orRewriteExpr(guard, moduleName, entries, innerParams, innerBorrowed) : null, orRewriteStmts(body, moduleName, entries, innerParams, innerBorrowed)));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(orRewriteExpr(t, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(v, moduleName, entries, optRefParams, borrowedBindings)));
			case SExt(RSLoop(body)):
				SExt(RSLoop(orRewriteStmts(body, moduleName, entries, optRefParams, borrowedBindings)));
			case SExt(RSExprTail(expr)):
				SExt(RSExprTail(orRewriteExpr(expr, moduleName, entries, optRefParams, borrowedBindings)));
			case SExt(RSThrowPanic(expr)):
				SExt(RSThrowPanic(orRewriteExpr(expr, moduleName, entries, optRefParams, borrowedBindings)));
			case SExt(RSRecFn(rn, ps, rt, body)):
				var innerParams = optRefParams != null ? optRefParams.filter(function(p) return p != rn && ps.filter(function(pp) return pp.name == p).length == 0) : optRefParams;
				var innerBorrowed = borrowedBindings != null ? borrowedBindings.filter(function(p) return p != rn && ps.filter(function(pp) return pp.name == p).length == 0) : borrowedBindings;
				SExt(RSRecFn(rn, ps, rt, orRewriteStmts(body, moduleName, entries, innerParams, innerBorrowed)));
			case SExt(RSTryCatchPanic(tryBody, en, ct, catchBody)):
				SExt(RSTryCatchPanic(orRewriteStmts(tryBody, moduleName, entries, optRefParams, borrowedBindings), en, ct, orRewriteStmts(catchBody, moduleName, entries, optRefParams, borrowedBindings)));
			case SExt(RSTryCatchMultiPanic(tryBody, catches)):
				var nc:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
				for (c in catches) {
					nc.push({errName: c.errName, catchType: c.catchType, body: orRewriteStmts(c.body, moduleName, entries, optRefParams, borrowedBindings)});
				}
				SExt(RSTryCatchMultiPanic(orRewriteStmts(tryBody, moduleName, entries, optRefParams, borrowedBindings), nc));
			case STryCatch(tb, en, et, cb, fin, sp):
				STryCatch(orRewriteStmts(tb, moduleName, entries, optRefParams, borrowedBindings), en, et, orRewriteStmts(cb, moduleName, entries, optRefParams, borrowedBindings), fin != null ? orRewriteStmts(fin, moduleName, entries, optRefParams, borrowedBindings) : null, sp);
			case _:
				s;
		};
	}

	function orRewriteCallArgs(
		args:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		entry:Null<RewriteEntry>,
		moduleName:String,
		entries:Array<RewriteEntry>,
		optRefParams:Array<String>,
		?borrowedBindings:Array<String>
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < args.length) {
			if (entry != null && containsInt(entry.rewrittenParams, i + entry.paramOffset)) {
				out.push(orRewriteOptionArg(args[i], moduleName, entries, optRefParams, borrowedBindings));
			} else {
				out.push(orRewriteExpr(args[i], moduleName, entries, optRefParams, borrowedBindings));
			}
			i = i + 1;
		}
		return out;
	}

	function orRewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		moduleName:String,
		entries:Array<RewriteEntry>,
		optRefParams:Array<String>,
		?borrowedBindings:Array<String>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk:TExprKind<RustStmtExt, RustExprExt, RustTyExt> = switch (e.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(r, "as_ref") if (args.length == 0):
						var rr = orRewriteExpr(r, moduleName, entries, optRefParams, borrowedBindings);
						if (orIsOptRefIdent(rr, optRefParams)) return rr;
					case _:
				}
				var nt = switch (target) {
					case TCTMethod(r, m): TCTMethod(orRewriteExpr(r, moduleName, entries, optRefParams, borrowedBindings), m);
					case TCTClosure(c): TCTClosure(orRewriteExpr(c, moduleName, entries, optRefParams, borrowedBindings));
					case _: target;
				};
				var callEntry:Null<RewriteEntry> = switch (target) {
					case TCTMethod(_, m): findUniqueMethodEntry(entries, m);
					case TCTStaticMethod(cls, fn): findEntry(entries, null, cls, true, fn);
					case TCTFreeFunc(fn, modName): findFreeFuncEntry(entries, modName, moduleName, fn);
					case _: null;
				};
				ECall(nt, orRewriteCallArgs(args, callEntry, moduleName, entries, optRefParams, borrowedBindings));
			case EExt(REPathCall(segs, args)):
				var callEntry:Null<RewriteEntry> = null;
				if (segs.length == 2) {
					callEntry = findEntry(entries, null, segs[0], true, segs[1]);
				} else if (segs.length == 1) {
					callEntry = findEntry(entries, moduleName, null, true, segs[0]);
				}
				EExt(REPathCall(segs, orRewriteCallArgs(args, callEntry, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REMatchArm(subj, arms)):
				var rSubj = orRewriteExpr(subj, moduleName, entries, optRefParams, borrowedBindings);
				var unwrapped = orUnwrapScrutinee(rSubj, optRefParams);
				if (unwrapped != null) rSubj = orRewriteExpr(unwrapped, moduleName, entries, optRefParams, borrowedBindings);
				var isOptRef = orIsOptRefIdent(rSubj, optRefParams);
				var outArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (a in arms) {
					var innerParams = optRefParams.length > 0 ? orShadowNames(optRefParams, a.pat) : optRefParams;
					var innerBorrowed = isOptRef ? orAddBorrowed(borrowedBindings, a.pat) : orShadowNames(borrowedBindings, a.pat);
					outArms.push({
						pat: a.pat,
						guard: a.guard != null ? orRewriteExpr(a.guard, moduleName, entries, innerParams, innerBorrowed) : null,
						value: orRewriteExpr(a.value, moduleName, entries, innerParams, innerBorrowed)
					});
				}
				EExt(REMatchArm(rSubj, outArms));
			case EExt(REIfExpr(c, t, f)):
				EExt(REIfExpr(orRewriteExpr(c, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(t, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(f, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(RERef(false, inner)):
				switch (inner.kind) {
					case EIdent(n) if (borrowedBindings != null && borrowedBindings.indexOf(n) >= 0):
						return inner;
					case _:
						EExt(RERef(false, orRewriteExpr(inner, moduleName, entries, optRefParams, borrowedBindings)));
				};
			case EExt(RERef(m, inner)): EExt(RERef(m, orRewriteExpr(inner, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REDeref(inner)): EExt(REDeref(orRewriteExpr(inner, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REClone(inner)): EExt(REClone(orRewriteExpr(inner, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(RETryOp(inner)): EExt(RETryOp(orRewriteExpr(inner, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(RERcRefCellNew(inner)): EExt(RERcRefCellNew(orRewriteExpr(inner, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REBoxNew(inner)): EExt(REBoxNew(orRewriteExpr(inner, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REVecWithCapacity(inner)): EExt(REVecWithCapacity(orRewriteExpr(inner, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REBorrowCall(r, m)): EExt(REBorrowCall(orRewriteExpr(r, moduleName, entries, optRefParams, borrowedBindings), m));
			case EExt(REStaticMutexSet(n, v)): EExt(REStaticMutexSet(n, orRewriteExpr(v, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REBlockUnit(st)): EExt(REBlockUnit(orRewriteStmts(st, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REUnsafe(st)): EExt(REUnsafe(orRewriteStmts(st, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REMoveClosure(ps, rt, st)): EExt(REMoveClosure(ps, rt, orRewriteStmts(st, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REBorrowClosure(ps, rt, st)): EExt(REBorrowClosure(ps, rt, orRewriteStmts(st, moduleName, entries, optRefParams, borrowedBindings)));
			case EExt(REVecMacro(elems)):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) ne.push(orRewriteExpr(el, moduleName, entries, optRefParams, borrowedBindings));
				EExt(REVecMacro(ne));
			case EExt(RESliceLit(elems)):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) ne.push(orRewriteExpr(el, moduleName, entries, optRefParams, borrowedBindings));
				EExt(RESliceLit(ne));
			case EExt(REFormatMacro(fmt, args)):
				var na:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) na.push(orRewriteExpr(a, moduleName, entries, optRefParams, borrowedBindings));
				EExt(REFormatMacro(fmt, na));
			case EExt(REStructLit(sn, fields, spread)):
				var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) nf.push({name: f.name, value: orRewriteExpr(f.value, moduleName, entries, optRefParams, borrowedBindings)});
				EExt(REStructLit(sn, nf, spread != null ? orRewriteExpr(spread, moduleName, entries, optRefParams, borrowedBindings) : null));
			case EExt(REStructEnumMatch(subj, arms)):
				var na:Array<brbr.targets.rust.ast.RustExt.RustStructEnumArm> = [];
				for (a in arms) na.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: orRewriteExpr(a.value, moduleName, entries, optRefParams, borrowedBindings)});
				EExt(REStructEnumMatch(orRewriteExpr(subj, moduleName, entries, optRefParams, borrowedBindings), na));
			case EBinary(op, l, r): EBinary(op, orRewriteExpr(l, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(r, moduleName, entries, optRefParams, borrowedBindings));
			case EUnary(op, o): EUnary(op, orRewriteExpr(o, moduleName, entries, optRefParams, borrowedBindings));
			case EField(o, f): EField(orRewriteExpr(o, moduleName, entries, optRefParams, borrowedBindings), f);
			case EIndex(a, idx): EIndex(orRewriteExpr(a, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(idx, moduleName, entries, optRefParams, borrowedBindings));
			case ECast(o, ty, k): ECast(orRewriteExpr(o, moduleName, entries, optRefParams, borrowedBindings), ty, k);
			case ECond(c, t, f): ECond(orRewriteExpr(c, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(t, moduleName, entries, optRefParams, borrowedBindings), orRewriteExpr(f, moduleName, entries, optRefParams, borrowedBindings));
			case EBlockExpr(st, tail):
				EBlockExpr(orRewriteStmts(st, moduleName, entries, optRefParams, borrowedBindings), tail != null ? orRewriteExpr(tail, moduleName, entries, optRefParams, borrowedBindings) : null);
			case EArrayLit(elems):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) ne.push(orRewriteExpr(el, moduleName, entries, optRefParams, borrowedBindings));
				EArrayLit(ne);
			case ETupleLit(elems):
				var ne:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) ne.push(orRewriteExpr(el, moduleName, entries, optRefParams, borrowedBindings));
				ETupleLit(ne);
			case ERecordLit(tn, fields):
				var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) nf.push({name: f.name, value: orRewriteExpr(f.value, moduleName, entries, optRefParams, borrowedBindings)});
				ERecordLit(tn, nf);
			case ELambda(ps, rt, body):
				var pNames = [for (p in ps) p.name];
				var innerParams = optRefParams != null ? optRefParams.filter(function(n) return pNames.indexOf(n) < 0) : optRefParams;
				var innerBorrowed = borrowedBindings != null ? borrowedBindings.filter(function(n) return pNames.indexOf(n) < 0) : borrowedBindings;
				ELambda(ps, rt, switch (body) {
					case TLBExpr(b): TLBExpr(orRewriteExpr(b, moduleName, entries, innerParams, innerBorrowed));
					case TLBBlock(ss): TLBBlock(orRewriteStmts(ss, moduleName, entries, innerParams, innerBorrowed));
				});
			case EIdent(n) if (optRefParams != null && optRefParams.indexOf(n) >= 0 && curOptRefTypes.exists(n)):
				return { kind: e.kind, ty: curOptRefTypes.get(n), span: e.span };
			case _: e.kind;
		};
		return { kind: nk, ty: e.ty, span: e.span };
	}

	// ---- Closed-world trait method Vec<T> parameter borrowing ----

	public var lastTraitVecBorrowCount:Int = 0;

	public function rewriteTraitVecParamsImpl(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		lastTraitVecBorrowCount = 0;
		var traitDefs:Map<String, TInterfaceDecl<RustStmtExt, RustExprExt, RustTyExt>> = new Map();
		var traitImpls:Map<String, Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>> = new Map();
		var traitMethodNameCount:Map<String, Int> = new Map();
		var nonTraitMethodCounts:Map<String, Int> = new Map();

		for (f in prog.files) {
			for (d in f.decls) {
				tvCollectDecl(d, traitDefs, traitImpls, traitMethodNameCount, nonTraitMethodCounts);
			}
		}

		// Map methodName -> {traitName, rewrittenParams (indices including self=0), origTys (index -> orig Vec<T>)}
		var entries:Map<String, {
			traitName:String,
			paramOffset:Int,
			rewrittenParams:Array<Int>,
			origTys:Map<Int, TType<RustTyExt>>
		}> = new Map();

		for (traitName => idecl in traitDefs) {
			var implList = traitImpls.get(traitName);
			if (implList == null || implList.length == 0) continue;
			for (tm in idecl.methods) {
				var sigKey = tm.name + "/" + tm.params.length;
				var tmCount = traitMethodNameCount.exists(sigKey) ? traitMethodNameCount.get(sigKey) : 0;
				var ntCount = nonTraitMethodCounts.exists(sigKey) ? nonTraitMethodCounts.get(sigKey) : 0;
				if (tmCount != 1 || ntCount > 0) continue;
				if (tm.params.length == 0 || tm.params[0].name != "self") continue;

				var matchedImpls:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var allHaveBody = true;
				for (im in implList) {
					if (im.name == tm.name && im.params.length == tm.params.length) {
						if (im.body == null) {
							allHaveBody = false;
						} else {
							matchedImpls.push(im);
						}
					}
				}
				if (!allHaveBody || matchedImpls.length == 0) continue;

				var rewritten:Array<Int> = [];
				var origTys:Map<Int, TType<RustTyExt>> = new Map();
				var pi = 1;
				while (pi < tm.params.length) {
					var p = tm.params[pi];
					var isNonCopyVecOrStr = switch (p.ty) {
						case TTyArray(elemTy, _): isNonCopyCandidateType(elemTy);
						case TTyScalar(TSString): true;
						case _: false;
					};
					if (isNonCopyVecOrStr && !p.isMutable && !p.isInout) {
						var anyReadOnly = false;
						var anyMutatesBinding = false;
						for (im in matchedImpls) {
							var ip = im.params[pi];
							if (ip.isMutable || ip.isInout) {
								anyMutatesBinding = true;
							} else if (!isParamDisqualified(ip.name, im.body)) {
								anyReadOnly = true;
							}
						}
						if (anyReadOnly && !anyMutatesBinding) {
							rewritten.push(pi);
							origTys.set(pi, p.ty);
						}
					}
					pi = pi + 1;
				}
				if (rewritten.length > 0) {
					entries.set(sigKey, {
						traitName: traitName,
						paramOffset: 1,
						rewrittenParams: rewritten,
						origTys: origTys
					});
					lastTraitVecBorrowCount = lastTraitVecBorrowCount + rewritten.length;
				}
			}
		}

		if (lastTraitVecBorrowCount == 0) {
			return prog;
		}

		var outFiles:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			var outDecls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
			for (d in f.decls) {
				outDecls.push(tvRewriteDecl(d, entries));
			}
			outFiles.push({
				moduleName: f.moduleName,
				outputPath: f.outputPath,
				isTest: f.isTest,
				headerComments: f.headerComments,
				imports: f.imports,
				requiredHelpers: f.requiredHelpers,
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

	function tvCollectDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		traitDefs:Map<String, TInterfaceDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		traitImpls:Map<String, Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>>,
		traitMethodNameCount:Map<String, Int>,
		nonTraitMethodCounts:Map<String, Int>
	):Void {
		switch (decl) {
			case DInterface(idecl):
				traitDefs.set(idecl.name, idecl);
				for (m in idecl.methods) {
					var sk = m.name + "/" + m.params.length;
					traitMethodNameCount.set(sk, (traitMethodNameCount.exists(sk) ? traitMethodNameCount.get(sk) : 0) + 1);
				}
			case DExt(RDTraitImpl(traitName, _, _, methods)):
				var list = traitImpls.get(traitName);
				if (list == null) {
					list = [];
					traitImpls.set(traitName, list);
				}
				for (m in methods) {
					list.push(m);
				}
			case DClass(c):
				for (m in c.methods) {
					var sk = m.name + "/" + m.params.length;
					nonTraitMethodCounts.set(sk, (nonTraitMethodCounts.exists(sk) ? nonTraitMethodCounts.get(sk) : 0) + 1);
				}
			case DExt(RDImplBlock(_, _, methods, _)):
				for (m in methods) {
					if (!m.isStatic) {
						var sk = m.name + "/" + m.params.length;
						nonTraitMethodCounts.set(sk, (nonTraitMethodCounts.exists(sk) ? nonTraitMethodCounts.get(sk) : 0) + 1);
					}
				}
			case DExt(RDAttr(_, inner)):
				tvCollectDecl(inner, traitDefs, traitImpls, traitMethodNameCount, nonTraitMethodCounts);
			case _:
		}
	}

	function tvRewriteDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		entries:Map<String, {
			traitName:String,
			paramOffset:Int,
			rewrittenParams:Array<Int>,
			origTys:Map<Int, TType<RustTyExt>>
		}>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DInterface(idecl):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in idecl.methods) {
					var entry = entries.get(m.name + "/" + m.params.length);
					if (entry != null && entry.traitName == idecl.name) {
						outMethods.push(tvRewriteTraitSig(m, entry.rewrittenParams));
					} else {
						outMethods.push(m);
					}
				}
				DInterface({
					fullName: idecl.fullName,
					name: idecl.name,
					visibility: idecl.visibility,
					typeParams: idecl.typeParams,
					superInterfaces: idecl.superInterfaces,
					fields: idecl.fields,
					methods: outMethods,
					span: idecl.span
				});
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				var outMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					var entry = entries.get(m.name + "/" + m.params.length);
					if (entry != null && entry.traitName == traitName) {
						var nm = tvRewriteTraitImplMethod(m, entry.rewrittenParams, entry.origTys, entries);
						outMethods.push(nm);
					} else {
						outMethods.push(tvRewriteFuncCalls(m, entries));
					}
				}
				DExt(RDTraitImpl(traitName, typeName, typeParams, outMethods));
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				DExt(RDImplBlock(typeName, typeParams, [for (m in methods) tvRewriteFuncCalls(m, entries)], consts));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, tvRewriteDecl(inner, entries)));
			case DFunc(fn):
				DFunc(tvRewriteFuncCalls(fn, entries));
			case DClass(c):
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
					ctor: c.ctor != null ? tvRewriteFuncCalls(c.ctor, entries) : null,
					fields: c.fields,
					methods: [for (m in c.methods) tvRewriteFuncCalls(m, entries)],
					statics: c.statics,
					staticMethods: [for (sm in c.staticMethods) tvRewriteFuncCalls(sm, entries)],
					span: c.span
				});
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var nc:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (tc in cases) {
					nc.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: tvRewriteStmts(tc.body, entries, []),
						span: tc.span
					});
				}
				DTestSuite(name, [for (h in helpers) tvRewriteFuncCalls(h, entries)], [for (sh in staticHelpers) tvRewriteFuncCalls(sh, entries)], nc, span);
			case _: decl;
		};
	}

	function tvRewriteTraitSig(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		rewrittenParams:Array<Int>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var outParams:Array<TParam<RustTyExt>> = [];
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (containsInt(rewrittenParams, i)) {
				outParams.push({
					name: p.name,
					label: p.label,
					ty: TTyExt(RTRef(false, null, p.ty)),
					isMutable: p.isMutable,
					isOptional: p.isOptional,
					isInout: p.isInout,
					span: p.span,
					defaultExpr: p.defaultExpr
				});
			} else {
				outParams.push(p);
			}
			i = i + 1;
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			typeParams: fn.typeParams,
			params: outParams,
			retType: fn.retType,
			body: fn.body,
			span: fn.span
		};
	}

	function tvRewriteTraitImplMethod(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		rewrittenParams:Array<Int>,
		origTys:Map<Int, TType<RustTyExt>>,
		entries:Map<String, {
			traitName:String,
			paramOffset:Int,
			rewrittenParams:Array<Int>,
			origTys:Map<Int, TType<RustTyExt>>
		}>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var outParams:Array<TParam<RustTyExt>> = [];
		var prelude:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var candidateBorrowed:Array<String> = [];
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if (containsInt(rewrittenParams, i)) {
				outParams.push({
					name: p.name,
					label: p.label,
					ty: TTyExt(RTRef(false, null, p.ty)),
					isMutable: p.isMutable,
					isOptional: p.isOptional,
					isInout: p.isInout,
					span: p.span,
					defaultExpr: p.defaultExpr
				});
				candidateBorrowed.push(p.name);
			} else {
				outParams.push(p);
			}
			i = i + 1;
		}
		var newBody:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
		if (fn.body != null) {
			var candidateBody = tvRewriteStmts(fn.body, entries, []);
			var borrowedNames:Array<String> = [];
			var j = 0;
			while (j < fn.params.length) {
				var p = fn.params[j];
				if (containsInt(rewrittenParams, j)) {
					var origTy = origTys.get(j);
					if (isParamDisqualified(p.name, candidateBody)) {
						var idExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt> = {kind: EIdent(p.name), ty: TTyExt(RTRef(false, null, origTy)), span: fn.span};
						var isStr = switch (origTy) { case TTyScalar(TSString): true; case _: false; };
						var ownedExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt> = isStr
							? {kind: ECall(TCTMethod(idExpr, "to_string"), []), ty: origTy, span: fn.span}
							: {kind: EExt(REClone(idExpr)), ty: origTy, span: fn.span};
						prelude.push(SLocal(p.name, origTy, TMLet, ownedExpr, fn.span));
					} else {
						borrowedNames.push(p.name);
					}
				}
				j = j + 1;
			}
			var rewrittenBody = borrowedNames.length > 0 ? tvRewriteStmts(fn.body, entries, borrowedNames) : candidateBody;
			newBody = prelude.length > 0 ? prelude.concat(rewrittenBody) : rewrittenBody;
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			typeParams: fn.typeParams,
			params: outParams,
			retType: fn.retType,
			body: newBody,
			span: fn.span
		};
	}

	function tvRewriteFuncCalls(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		entries:Map<String, {
			traitName:String,
			paramOffset:Int,
			rewrittenParams:Array<Int>,
			origTys:Map<Int, TType<RustTyExt>>
		}>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: tvRewriteStmts(fn.body, entries, []),
			span: fn.span
		};
	}

	function tvRewriteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		entries:Map<String, {
			traitName:String,
			paramOffset:Int,
			rewrittenParams:Array<Int>,
			origTys:Map<Int, TType<RustTyExt>>
		}>,
		borrowedNames:Array<String>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return [for (s in stmts) tvRewriteStmt(s, entries, borrowedNames)];
	}

	function tvRewriteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		entries:Map<String, {
			traitName:String,
			paramOffset:Int,
			rewrittenParams:Array<Int>,
			origTys:Map<Int, TType<RustTyExt>>
		}>,
		borrowedNames:Array<String>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? tvRewriteExpr(init, entries, borrowedNames) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(tvRewriteExpr(t, entries, borrowedNames), op, tvRewriteExpr(v, entries, borrowedNames), sp);
			case SExpr(e, sp):
				SExpr(tvRewriteExpr(e, entries, borrowedNames), sp);
			case SReturn(e, sp):
				SReturn(e != null ? tvRewriteExpr(e, entries, borrowedNames) : null, sp);
			case SThrow(e, sp):
				SThrow(tvRewriteExpr(e, entries, borrowedNames), sp);
			case SIf(c, tb, eb, sp):
				SIf(tvRewriteExpr(c, entries, borrowedNames), tvRewriteStmts(tb, entries, borrowedNames), eb != null ? tvRewriteStmts(eb, entries, borrowedNames) : null, sp);
			case SWhile(c, body, sp):
				SWhile(tvRewriteExpr(c, entries, borrowedNames), tvRewriteStmts(body, entries, borrowedNames), sp);
			case SDoWhile(body, c, sp):
				SDoWhile(tvRewriteStmts(body, entries, borrowedNames), tvRewriteExpr(c, entries, borrowedNames), sp);
			case SForIter(n, it, body, sp):
				SForIter(n, tvRewriteExpr(it, entries, borrowedNames), tvRewriteStmts(body, entries, borrowedNames), sp);
			case SForRange(n, st, en, inc, body, sp):
				SForRange(n, tvRewriteExpr(st, entries, borrowedNames), tvRewriteExpr(en, entries, borrowedNames), inc, tvRewriteStmts(body, entries, borrowedNames), sp);
			case SSwitch(subj, cases, def, sp):
				var oc:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (c in cases) {
					oc.push({
						pattern: c.pattern,
						guard: c.guard != null ? tvRewriteExpr(c.guard, entries, borrowedNames) : null,
						body: tvRewriteStmts(c.body, entries, borrowedNames)
					});
				}
				SSwitch(tvRewriteExpr(subj, entries, borrowedNames), oc, def != null ? tvRewriteStmts(def, entries, borrowedNames) : null, sp);
			case SBlock(body, sp):
				SBlock(tvRewriteStmts(body, entries, borrowedNames), sp);
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, tvRewriteExpr(init, entries, borrowedNames), tvRewriteStmts(eb, entries, borrowedNames)));
			case SExt(RSMatchArmBlock(pat, g, b)):
				SExt(RSMatchArmBlock(pat, g != null ? tvRewriteExpr(g, entries, borrowedNames) : null, tvRewriteStmts(b, entries, borrowedNames)));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(tvRewriteExpr(t, entries, borrowedNames), tvRewriteExpr(v, entries, borrowedNames)));
			case SExt(RSLoop(b)):
				SExt(RSLoop(tvRewriteStmts(b, entries, borrowedNames)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(tvRewriteExpr(e, entries, borrowedNames)));
			case SExt(RSTryCatchPanic(tb, en, ct, cb)):
				SExt(RSTryCatchPanic(tvRewriteStmts(tb, entries, borrowedNames), en, ct, tvRewriteStmts(cb, entries, borrowedNames)));
			case SExt(RSTryCatchMultiPanic(tb, catches)):
				var nc:Array<{errName:String, catchType:Null<TType<RustTyExt>>, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>}> = [];
				for (c in catches) {
					nc.push({errName: c.errName, catchType: c.catchType, body: tvRewriteStmts(c.body, entries, borrowedNames)});
				}
				SExt(RSTryCatchMultiPanic(tvRewriteStmts(tb, entries, borrowedNames), nc));
			case STryCatch(tb, en, et, cb, fin, sp):
				STryCatch(tvRewriteStmts(tb, entries, borrowedNames), en, et, tvRewriteStmts(cb, entries, borrowedNames), fin != null ? tvRewriteStmts(fin, entries, borrowedNames) : null, sp);
			case SExt(RSThrowPanic(e)):
				SExt(RSThrowPanic(tvRewriteExpr(e, entries, borrowedNames)));
			case SExt(RSRecFn(fnName, params, retTy, b)):
				var nextBorrowed = borrowedNames.filter(function(n) {
					if (n == fnName) return false;
					for (p in params) if (p.name == n) return false;
					return true;
				});
				SExt(RSRecFn(fnName, params, retTy, tvRewriteStmts(b, entries, nextBorrowed)));
			case _: s;
		};
	}

	function tvRewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		entries:Map<String, {
			traitName:String,
			paramOffset:Int,
			rewrittenParams:Array<Int>,
			origTys:Map<Int, TType<RustTyExt>>
		}>,
		borrowedNames:Array<String>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var nk:TExprKind<RustStmtExt, RustExprExt, RustTyExt> = switch (e.kind) {
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(r, m): TCTMethod(tvRewriteExpr(r, entries, borrowedNames), m);
					case TCTClosure(c): TCTClosure(tvRewriteExpr(c, entries, borrowedNames));
					case _: target;
				};
				var callEntry = switch (target) {
					case TCTMethod(_, m): entries.get(m + "/" + (args.length + 1));
					case _: null;
				};
				var outArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				var i = 0;
				while (i < args.length) {
					var a = tvRewriteExpr(args[i], entries, borrowedNames);
					if (callEntry != null && containsInt(callEntry.rewrittenParams, i + callEntry.paramOffset)) {
						outArgs.push(switch (a.kind) {
							case EExt(REClone(inner)):
								switch (inner.kind) {
									case EIdent(n) if (borrowedNames.indexOf(n) >= 0): inner;
									case _: {kind: EExt(RERef(false, inner)), ty: TTyExt(RTRef(false, null, inner.ty)), span: a.span};
								}
							case EExt(RERef(false, _)): a;
							case EIdent(n) if (borrowedNames.indexOf(n) >= 0): a;
							case _: {kind: EExt(RERef(false, a)), ty: TTyExt(RTRef(false, null, a.ty)), span: a.span};
						});
					} else {
						outArgs.push(a);
					}
					i = i + 1;
				}
				ECall(nt, outArgs);
			case EExt(RERef(false, inner)):
				switch (inner.kind) {
					case EIdent(n) if (borrowedNames.indexOf(n) >= 0):
						return inner;
					case _:
						EExt(RERef(false, tvRewriteExpr(inner, entries, borrowedNames)));
				};
			case EExt(RERef(m, inner)): EExt(RERef(m, tvRewriteExpr(inner, entries, borrowedNames)));
			case EExt(REDeref(inner)): EExt(REDeref(tvRewriteExpr(inner, entries, borrowedNames)));
			case EExt(REClone(inner)): EExt(REClone(tvRewriteExpr(inner, entries, borrowedNames)));
			case EExt(RETryOp(inner)): EExt(RETryOp(tvRewriteExpr(inner, entries, borrowedNames)));
			case EExt(RERcRefCellNew(inner)): EExt(RERcRefCellNew(tvRewriteExpr(inner, entries, borrowedNames)));
			case EExt(REBoxNew(inner)): EExt(REBoxNew(tvRewriteExpr(inner, entries, borrowedNames)));
			case EExt(REVecWithCapacity(inner)): EExt(REVecWithCapacity(tvRewriteExpr(inner, entries, borrowedNames)));
			case EExt(REBorrowCall(r, m)): EExt(REBorrowCall(tvRewriteExpr(r, entries, borrowedNames), m));
			case EExt(REStaticMutexSet(n, v)): EExt(REStaticMutexSet(n, tvRewriteExpr(v, entries, borrowedNames)));
			case EExt(REBlockUnit(st)): EExt(REBlockUnit(tvRewriteStmts(st, entries, borrowedNames)));
			case EExt(REUnsafe(st)): EExt(REUnsafe(tvRewriteStmts(st, entries, borrowedNames)));
			case EExt(REMoveClosure(ps, rt, st)): EExt(REMoveClosure(ps, rt, tvRewriteStmts(st, entries, borrowedNames)));
			case EExt(REBorrowClosure(ps, rt, st)): EExt(REBorrowClosure(ps, rt, tvRewriteStmts(st, entries, borrowedNames)));
			case EExt(REPathCall(segs, args)): EExt(REPathCall(segs, [for (a in args) tvRewriteExpr(a, entries, borrowedNames)]));
			case EExt(REVecMacro(elems)): EExt(REVecMacro([for (el in elems) tvRewriteExpr(el, entries, borrowedNames)]));
			case EExt(RESliceLit(elems)): EExt(RESliceLit([for (el in elems) tvRewriteExpr(el, entries, borrowedNames)]));
			case EExt(REFormatMacro(fmt, args)): EExt(REFormatMacro(fmt, [for (a in args) tvRewriteExpr(a, entries, borrowedNames)]));
			case EExt(REStructLit(sn, fields, spread)):
				var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) nf.push({name: f.name, value: tvRewriteExpr(f.value, entries, borrowedNames)});
				EExt(REStructLit(sn, nf, spread != null ? tvRewriteExpr(spread, entries, borrowedNames) : null));
			case EExt(REMatchArm(subj, arms)):
				var na:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (a in arms) na.push({pat: a.pat, guard: a.guard != null ? tvRewriteExpr(a.guard, entries, borrowedNames) : null, value: tvRewriteExpr(a.value, entries, borrowedNames)});
				EExt(REMatchArm(tvRewriteExpr(subj, entries, borrowedNames), na));
			case EExt(REIfExpr(c, t, f)):
				EExt(REIfExpr(tvRewriteExpr(c, entries, borrowedNames), tvRewriteExpr(t, entries, borrowedNames), tvRewriteExpr(f, entries, borrowedNames)));
			case EExt(REStructEnumMatch(subj, arms)):
				var na:Array<brbr.targets.rust.ast.RustExt.RustStructEnumArm> = [];
				for (a in arms) na.push({enumName: a.enumName, variantName: a.variantName, fields: a.fields, isWildcard: a.isWildcard, value: tvRewriteExpr(a.value, entries, borrowedNames)});
				EExt(REStructEnumMatch(tvRewriteExpr(subj, entries, borrowedNames), na));
			case EBinary(op, l, r): EBinary(op, tvRewriteExpr(l, entries, borrowedNames), tvRewriteExpr(r, entries, borrowedNames));
			case EUnary(op, o): EUnary(op, tvRewriteExpr(o, entries, borrowedNames));
			case EField(o, f): EField(tvRewriteExpr(o, entries, borrowedNames), f);
			case EIndex(a, idx): EIndex(tvRewriteExpr(a, entries, borrowedNames), tvRewriteExpr(idx, entries, borrowedNames));
			case ECast(o, ty, k): ECast(tvRewriteExpr(o, entries, borrowedNames), ty, k);
			case ECond(c, t, f): ECond(tvRewriteExpr(c, entries, borrowedNames), tvRewriteExpr(t, entries, borrowedNames), tvRewriteExpr(f, entries, borrowedNames));
			case EBlockExpr(st, tail):
				EBlockExpr(tvRewriteStmts(st, entries, borrowedNames), tail != null ? tvRewriteExpr(tail, entries, borrowedNames) : null);
			case EArrayLit(elems): EArrayLit([for (el in elems) tvRewriteExpr(el, entries, borrowedNames)]);
			case ETupleLit(elems): ETupleLit([for (el in elems) tvRewriteExpr(el, entries, borrowedNames)]);
			case ERecordLit(tn, fields):
				var nf:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) nf.push({name: f.name, value: tvRewriteExpr(f.value, entries, borrowedNames)});
				ERecordLit(tn, nf);
			case ELambda(ps, rt, body):
				var nextBorrowed = borrowedNames.filter(function(n) {
					for (p in ps) if (p.name == n) return false;
					return true;
				});
				ELambda(ps, rt, switch (body) {
					case TLBExpr(be): TLBExpr(tvRewriteExpr(be, entries, nextBorrowed));
					case TLBBlock(bs): TLBBlock(tvRewriteStmts(bs, entries, nextBorrowed));
				});
			case EExt(REStaticMutexGet(_)): e.kind;
			case _: e.kind;
		};
		return {kind: nk, ty: e.ty, span: e.span};
	}
}

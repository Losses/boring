package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

private typedef ExprResult = {
	expr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
	live:Array<String>
}

private typedef StmtsResult = {
	stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
	live:Array<String>
}

private typedef StmtResult = {
	stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
	live:Array<String>
}

/**
 * Backward-liveness REClone elision pass for the Rust Target AST.
 *
 * Elides REClone on:
 *   1. Freshly constructed owned rvalue literals and constructors.
 *   2. Owned non-reference locals at their last use within the same non-loop
 *      scope (never inside a loop for outer variables, and never when the same
 *      variable is read again later in the same expression).
 */
class RustCloneElidePass {
	public static function run(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var files = new Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>();
		for (file in prog.files) {
			files.push(runFile(file));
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

	public static function runFile(
		file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls = new Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>();
		for (decl in file.decls) {
			decls.push(transformDecl(decl));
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

	public static function runStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		return transformStmts(stmts, [], []).stmts;
	}

	static function transformDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(s):
				var methods = new Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>();
				for (m in s.methods) {
					methods.push(transformFunc(m));
				}
				var staticMethods = new Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>();
				for (sm in s.staticMethods) {
					staticMethods.push(transformFunc(sm));
				}
				var fields = new Array<TField<RustStmtExt, RustExprExt, RustTyExt>>();
				for (f in s.fields) {
					fields.push(transformField(f));
				}
				var statics = new Array<TField<RustStmtExt, RustExprExt, RustTyExt>>();
				for (st in s.statics) {
					statics.push(transformField(st));
				}
				DClass({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor != null ? transformFunc(s.ctor) : null,
					fields: fields,
					methods: methods,
					statics: statics,
					staticMethods: staticMethods,
					span: s.span
				});
			case DInterface(iface):
				var methods = new Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>();
				for (m in iface.methods) {
					methods.push(transformFunc(m));
				}
				DInterface({
					fullName: iface.fullName,
					name: iface.name,
					visibility: iface.visibility,
					typeParams: iface.typeParams,
					superInterfaces: iface.superInterfaces,
					fields: iface.fields,
					methods: methods,
					span: iface.span
				});
			case DEnum(_):
				decl;
			case DFunc(fn):
				DFunc(transformFunc(fn));
			case DConst(field):
				DConst(transformField(field));
			case DTypeAlias(_, _, _, _, _):
				decl;
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var newHelpers = new Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>();
				for (h in helpers) {
					newHelpers.push(transformFunc(h));
				}
				var newStaticHelpers = new Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>();
				for (sh in staticHelpers) {
					newStaticHelpers.push(transformFunc(sh));
				}
				var newCases = new Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>>();
				for (tc in cases) {
					newCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: transformStmts(tc.body, [], []).stmts,
						span: tc.span
					});
				}
				DTestSuite(name, newHelpers, newStaticHelpers, newCases, span);
			case DExt(ext):
				DExt(transformDeclExt(ext));
		};
	}

	static function transformDeclExt(ext:RustDeclExt):RustDeclExt {
		return switch (ext) {
			case RDAttr(attr, inner):
				RDAttr(attr, transformDecl(inner));
			case RDImplBlock(typeName, typeParams, methods, consts):
				var newMethods = new Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>();
				for (m in methods) {
					newMethods.push(transformFunc(m));
				}
				var newConsts = new Array<TField<RustStmtExt, RustExprExt, RustTyExt>>();
				for (c in consts) {
					newConsts.push(transformField(c));
				}
				RDImplBlock(typeName, typeParams, newMethods, newConsts);
			case RDTraitImpl(traitName, typeName, typeParams, methods):
				var newMethods = new Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>();
				for (m in methods) {
					newMethods.push(transformFunc(m));
				}
				RDTraitImpl(traitName, typeName, typeParams, newMethods);
			case RDConstDecl(name, ty, value, visibility):
				RDConstDecl(name, ty, transformExpr(value, [], []).expr, visibility);
			case RDStaticLazyLock(name, ty, init, mode, harnessTestThreads):
				RDStaticLazyLock(name, ty, transformExpr(init, [], []).expr, mode, harnessTestThreads);
			case RDModDecl(_, _) | RDManualEqHash(_, _, _) | RDImmutableRcStruct(_, _, _):
				ext;
		};
	}

	static function transformField(
		field:TField<RustStmtExt, RustExprExt, RustTyExt>
	):TField<RustStmtExt, RustExprExt, RustTyExt> {
		if (field.init == null) {
			return field;
		}
		return {
			name: field.name,
			ty: field.ty,
			visibility: field.visibility,
			mutability: field.mutability,
			isStatic: field.isStatic,
			init: transformExpr(field.init, [], []).expr,
			span: field.span
		};
	}

	static function transformFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) {
			return fn;
		}
		var ownedParams = new Array<String>();
		for (param in fn.params) {
			if (!isBorrowedType(param.ty)) {
				ownedParams = setAdd(ownedParams, param.name);
			}
		}
		var res = transformStmts(fn.body, [], ownedParams);
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: res.stmts,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function transformStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		liveAfter:Array<String>,
		ownedInScope:Array<String>,
		?returnOwnedScope:Array<String>
	):StmtsResult {
		var n = stmts.length;
		if (n == 0) {
			return {stmts: [], live: setCopy(liveAfter)};
		}
		var effectiveRetOwned = returnOwnedScope != null ? returnOwnedScope : ownedInScope;
		// Compute owned local sets forward so each statement sees only locals
		// declared strictly before it in the current scope.
		var ownedBefore = new Array<Array<String>>();
		var retOwnedBefore = new Array<Array<String>>();
		var curOwned = setCopy(ownedInScope);
		var curRetOwned = setCopy(effectiveRetOwned);
		for (i in 0...n) {
			ownedBefore.push(setCopy(curOwned));
			retOwnedBefore.push(setCopy(curRetOwned));
			switch (stmts[i]) {
				case SLocal(name, ty, _, init, _):
					if (isOwnedLocal(ty, init)) {
						curOwned = setAdd(curOwned, name);
						curRetOwned = setAdd(curRetOwned, name);
					} else {
						curOwned = setRemove(curOwned, name);
						curRetOwned = setRemove(curRetOwned, name);
					}
				case _:
			}
		}
		var reversed = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
		var live = setCopy(liveAfter);
		var prevLiveAfter = setCopy(liveAfter);
		var idx = n - 1;
		while (idx >= 0) {
			var curLiveAfter = setCopy(live);
			var hoisted = tryHoistOptionCheck(stmts[idx], reversed, prevLiveAfter, ownedBefore[idx]);
			if (hoisted != null) {
				reversed[reversed.length - 1] = hoisted.updatedIf;
				var matchRes = transformStmt(hoisted.matchStmt, hoisted.liveBeforeIf, ownedBefore[idx], retOwnedBefore[idx]);
				reversed.push(matchRes.stmt);
				var checkRes = transformStmt(hoisted.checkStmt, matchRes.live, ownedBefore[idx], retOwnedBefore[idx]);
				reversed.push(checkRes.stmt);
				prevLiveAfter = curLiveAfter;
				live = checkRes.live;
				idx--;
				continue;
			}
			var res = switch (stmts[idx]) {
				case SLocal(name, ty, mutability, init, span) if (init != null && setContains(live, name) && hasPriorReadInBlock(stmts, idx, name, init)):
					var initRes = transformExpr(init, live, ownedBefore[idx]);
					{stmt: SLocal(name, ty, mutability, initRes.expr, span), live: setAdd(initRes.live, name)};
				case SLocal(name, ty, mutability, init, span) if (setContains(live, name) && hasPriorReadInBlock(stmts, idx, name, null)):
					var innerRes = transformStmt(stmts[idx], live, ownedBefore[idx], retOwnedBefore[idx]);
					{stmt: innerRes.stmt, live: setAdd(innerRes.live, name)};
				case _:
					transformStmt(stmts[idx], live, ownedBefore[idx], retOwnedBefore[idx]);
			};
			reversed.push(res.stmt);
			prevLiveAfter = curLiveAfter;
			live = res.live;
			idx--;
		}
		reversed.reverse();
		return {stmts: reversed, live: live};
	}

	static function unwrapCloneIdentName(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(name): name;
			case EExt(REClone(inner)): unwrapCloneIdentName(inner);
			case _: null;
		};
	}

	static function tryHoistOptionCheck(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		reversed:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		liveAfterIf:Array<String>,
		ownedScope:Array<String>
	):Null<{checkStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, matchStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>, updatedIf:TStmt<RustStmtExt, RustExprExt, RustTyExt>, liveBeforeIf:Array<String>}> {
		if (reversed.length == 0) {
			return null;
		}
		var nextStmt = reversed[reversed.length - 1];
		return switch ([stmt, nextStmt]) {
			case [
				SLocal(x, xTy, xMut, matchExpr, span),
				SIf(cond, thenBranch, null, ifSpan)
			]:
				switch ([matchExpr.kind, cond.kind]) {
					case [
						EExt(REMatchArm(subj, arms)),
						ECall(TCTMethod(recv, checkName), [])
					] if (checkName == "is_none" || checkName == "is_some"):
						var optName = unwrapCloneIdentName(subj);
						var recvName = unwrapCloneIdentName(recv);
						if (optName == null || recvName != optName || optName == x) {
							return null;
						}
						if (!setContains(ownedScope, optName) || setContains(liveAfterIf, optName)) {
							return null;
						}
						var thenReads = collectStmtsReads(thenBranch);
						if (setContains(thenReads, optName)) {
							return null;
						}
						for (arm in arms) {
							var armBinds = addPatternBindings([], arm.pat);
							if (!setContains(armBinds, optName)) {
								if (setContains(collectExprReads(arm.value), optName)) {
									return null;
								}
								if (arm.guard != null && setContains(collectExprReads(arm.guard), optName)) {
									return null;
								}
							}
						}
						var checkVar = "__" + optName + "_" + checkName;
						if (setContains(liveAfterIf, checkVar) || setContains(thenReads, checkVar)) {
							return null;
						}
						var rawOptExpr = CoreAst.mkExpr(EIdent(optName), subj.ty, subj.span);
						var newMatchExpr = CoreAst.mkExpr(EExt(REMatchArm(rawOptExpr, arms)), matchExpr.ty, matchExpr.span);
						var checkCall = CoreAst.mkExpr(
							ECall(TCTMethod(CoreAst.mkExpr(EIdent(optName), recv.ty, recv.span), checkName), []),
							TTyScalar(TSBool),
							ifSpan
						);
						var checkStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(checkVar, TTyScalar(TSBool), TMLet, checkCall, ifSpan);
						var matchStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SLocal(x, xTy, xMut, newMatchExpr, span);
						var updatedIf:TStmt<RustStmtExt, RustExprExt, RustTyExt> = SIf(
							CoreAst.mkExpr(EIdent(checkVar), TTyScalar(TSBool), ifSpan),
							thenBranch,
							null,
							ifSpan
						);
						var liveBeforeIf = setAdd(setUnion(liveAfterIf, thenReads), checkVar);
						{checkStmt: checkStmt, matchStmt: matchStmt, updatedIf: updatedIf, liveBeforeIf: liveBeforeIf};
					case _: null;
				}
			case _: null;
		};
	}

	static function transformStmt(
		stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		liveAfter:Array<String>,
		ownedScope:Array<String>,
		?returnOwnedScope:Array<String>
	):StmtResult {
		var effectiveRetOwned = returnOwnedScope != null ? returnOwnedScope : ownedScope;
		return switch (stmt) {
			case SLocal(name, ty, mutability, init, span):
				var liveWithoutLocal = setRemove(liveAfter, name);
				if (init == null) {
					{stmt: stmt, live: liveWithoutLocal};
				} else {
					var res = transformExpr(init, liveWithoutLocal, ownedScope);
					{stmt: SLocal(name, ty, mutability, res.expr, span), live: res.live};
				}
			case SAssign(target, op, value, span):
				var liveForVal = setCopy(liveAfter);
				switch (target.kind) {
					case EIdent(name) if (op == null):
						liveForVal = setRemove(liveForVal, name);
						var valRes = transformExpr(value, liveForVal, ownedScope);
						{stmt: SAssign(target, op, valRes.expr, span), live: valRes.live};
					case _:
						var valRes = transformExpr(value, liveForVal, ownedScope);
						var targetRes = transformExpr(target, valRes.live, ownedScope);
						{stmt: SAssign(targetRes.expr, op, valRes.expr, span), live: targetRes.live};
				}
			case SExpr(expr, span):
				var res = transformExpr(expr, liveAfter, ownedScope);
				{stmt: SExpr(res.expr, span), live: res.live};
			case SIf(cond, thenBranch, elseBranch, span):
				var thenRes = transformStmts(thenBranch, liveAfter, ownedScope, effectiveRetOwned);
				var newElse:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
				var liveElse = setCopy(liveAfter);
				if (elseBranch != null) {
					var elseRes = transformStmts(elseBranch, liveAfter, ownedScope, effectiveRetOwned);
					newElse = elseRes.stmts;
					liveElse = elseRes.live;
				}
				var afterCond = setUnion(thenRes.live, liveElse);
				var condRes = transformExpr(cond, afterCond, ownedScope);
				{stmt: SIf(condRes.expr, thenRes.stmts, newElse, span), live: condRes.live};
			case SWhile(cond, body, span):
				var loopReads = collectExprReads(cond);
				loopReads = setUnion(loopReads, collectStmtsReads(body));
				var liveInside = setUnion(liveAfter, loopReads);
				var liveBody = setRemoveAll(liveInside, collectShadowedBeforeReadNames(body));
				var bodyRes = transformStmts(body, liveBody, [], effectiveRetOwned);
				var condRes = transformExpr(cond, setUnion(liveInside, bodyRes.live), []);
				{stmt: SWhile(condRes.expr, bodyRes.stmts, span), live: setUnion(liveInside, condRes.live)};
			case SDoWhile(body, cond, span):
				var loopReads = collectExprReads(cond);
				loopReads = setUnion(loopReads, collectStmtsReads(body));
				var liveInside = setUnion(liveAfter, loopReads);
				var condRes = transformExpr(cond, liveInside, []);
				var liveBody = setRemoveAll(setUnion(liveInside, condRes.live), collectShadowedBeforeReadNames(body));
				var bodyRes = transformStmts(body, liveBody, [], effectiveRetOwned);
				{stmt: SDoWhile(bodyRes.stmts, condRes.expr, span), live: setUnion(liveInside, bodyRes.live)};
			case SForIter(itemName, iter, body, span):
				var bodyReads = collectStmtsReads(body);
				var liveInside = setUnion(liveAfter, setRemove(bodyReads, itemName));
				var liveBody = setRemoveAll(liveInside, collectShadowedBeforeReadNames(body));
				var bodyRes = transformStmts(body, liveBody, [], effectiveRetOwned);
				var iterRes = transformExpr(iter, setUnion(liveInside, bodyRes.live), ownedScope);
				{stmt: SForIter(itemName, iterRes.expr, bodyRes.stmts, span), live: iterRes.live};
			case SForRange(itemName, start, end, inclusive, body, span):
				var bodyReads = collectStmtsReads(body);
				var liveInside = setUnion(liveAfter, setRemove(bodyReads, itemName));
				var liveBody = setRemoveAll(liveInside, collectShadowedBeforeReadNames(body));
				var bodyRes = transformStmts(body, liveBody, [], effectiveRetOwned);
				var endRes = transformExpr(end, setUnion(liveInside, bodyRes.live), ownedScope);
				var startRes = transformExpr(start, endRes.live, ownedScope);
				{stmt: SForRange(itemName, startRes.expr, endRes.expr, inclusive, bodyRes.stmts, span), live: startRes.live};
			case SSwitch(subject, arms, defaultArm, span):
				var branchLive = new Array<String>();
				var newArms = new Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>>();
				var ownedSubject = isOwnedMatchSubject(subject, ownedScope);
				for (arm in arms) {
					var armOwned = ownedSubject
						? addPatternBindings(ownedScope, arm.pattern)
						: removePatternBindings(ownedScope, arm.pattern);
					var armRetOwned = ownedSubject
						? addPatternBindings(effectiveRetOwned, arm.pattern)
						: removePatternBindings(effectiveRetOwned, arm.pattern);
					var bodyRes = transformStmts(arm.body, liveAfter, armOwned, armRetOwned);
					var curLive = bodyRes.live;
					var newGuard = arm.guard;
					if (newGuard != null) {
						var gRes = transformExpr(newGuard, curLive, armOwned);
						newGuard = gRes.expr;
						curLive = gRes.live;
					}
					curLive = removePatternBindings(curLive, arm.pattern);
					branchLive = setUnion(branchLive, curLive);
					newArms.push({pattern: arm.pattern, guard: newGuard, body: bodyRes.stmts});
				}
				var newDefault:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
				if (defaultArm != null) {
					var defRes = transformStmts(defaultArm, liveAfter, ownedScope, effectiveRetOwned);
					newDefault = defRes.stmts;
					branchLive = setUnion(branchLive, defRes.live);
				} else {
					branchLive = setUnion(branchLive, liveAfter);
				}
				var subjRes = transformExpr(subject, branchLive, ownedScope);
				{stmt: SSwitch(subjRes.expr, newArms, newDefault, span), live: subjRes.live};
			case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
				var finLive = setCopy(liveAfter);
				var newFinally:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
				if (finallyBody != null) {
					var fRes = transformStmts(finallyBody, liveAfter, ownedScope, effectiveRetOwned);
					newFinally = fRes.stmts;
					finLive = fRes.live;
				}
				var catchOwned = setRemove(ownedScope, errName);
				var catchRetOwned = setRemove(effectiveRetOwned, errName);
				var catchRes = transformStmts(catchBody, finLive, catchOwned, catchRetOwned);
				var tryRes = transformStmts(tryBody, setUnion(finLive, catchRes.live), ownedScope, effectiveRetOwned);
				{
					stmt: STryCatch(tryRes.stmts, errName, catchType, catchRes.stmts, newFinally, span),
					live: tryRes.live
				};
			case SReturn(value, span):
				if (value == null) {
					{stmt: stmt, live: []};
				} else {
					var res = transformExpr(value, [], effectiveRetOwned);
					{stmt: SReturn(res.expr, span), live: res.live};
				}
			case SThrow(value, span):
				var res = transformExpr(value, [], effectiveRetOwned);
				{stmt: SThrow(res.expr, span), live: res.live};
			case SBreak(_) | SContinue(_) | SComment(_):
				{stmt: stmt, live: setCopy(liveAfter)};
			case SBlock(stmts, span):
				var res = transformStmts(stmts, liveAfter, ownedScope, effectiveRetOwned);
				{stmt: SBlock(res.stmts, span), live: res.live};
			case SExt(ext):
				transformStmtExt(ext, liveAfter, ownedScope, effectiveRetOwned);
		};
	}

	static function transformStmtExt(
		ext:RustStmtExt,
		liveAfter:Array<String>,
		ownedScope:Array<String>,
		?returnOwnedScope:Array<String>
	):StmtResult {
		var effectiveRetOwned = returnOwnedScope != null ? returnOwnedScope : ownedScope;
		return switch (ext) {
			case RSLetElse(pattern, init, elseBody):
				var liveWithoutBinds = removePatternBindings(liveAfter, pattern);
				var elseRes = transformStmts(elseBody, [], ownedScope, effectiveRetOwned);
				var initRes = transformExpr(init, setUnion(liveWithoutBinds, elseRes.live), ownedScope);
				{stmt: SExt(RSLetElse(pattern, initRes.expr, elseRes.stmts)), live: initRes.live};
			case RSMatchArmBlock(pattern, guard, body):
				var armOwned = removePatternBindings(ownedScope, pattern);
				var armRetOwned = removePatternBindings(effectiveRetOwned, pattern);
				var bodyRes = transformStmts(body, liveAfter, armOwned, armRetOwned);
				var curLive = bodyRes.live;
				var newGuard = guard;
				if (newGuard != null) {
					var gRes = transformExpr(newGuard, curLive, armOwned);
					newGuard = gRes.expr;
					curLive = gRes.live;
				}
				curLive = removePatternBindings(curLive, pattern);
				{stmt: SExt(RSMatchArmBlock(pattern, newGuard, bodyRes.stmts)), live: curLive};
			case RSMutAssign(target, value):
				var valRes = transformExpr(value, liveAfter, ownedScope);
				var targetRes = transformExpr(target, valRes.live, ownedScope);
				{stmt: SExt(RSMutAssign(targetRes.expr, valRes.expr)), live: targetRes.live};
			case RSLoop(body):
				var loopReads = collectStmtsReads(body);
				var liveInside = setUnion(liveAfter, loopReads);
				var bodyRes = transformStmts(body, liveInside, [], effectiveRetOwned);
				{stmt: SExt(RSLoop(bodyRes.stmts)), live: setUnion(liveInside, bodyRes.live)};
			case RSExprTail(expr):
				var res = transformExpr(expr, liveAfter, ownedScope);
				{stmt: SExt(RSExprTail(res.expr)), live: res.live};
			case RSThrowPanic(value):
				var res = transformExpr(value, [], ownedScope);
				{stmt: SExt(RSThrowPanic(res.expr)), live: res.live};
			case RSTryCatchPanic(tryBody, errName, catchType, catchBody):
				var catchRes = transformStmts(catchBody, liveAfter, setRemove(ownedScope, errName));
				var tryRes = transformStmts(tryBody, setUnion(liveAfter, catchRes.live), ownedScope);
				{stmt: SExt(RSTryCatchPanic(tryRes.stmts, errName, catchType, catchRes.stmts)), live: tryRes.live};
			case RSTryCatchMultiPanic(tryBody, catches):
				var unionLive = liveAfter;
				var outCatches = [];
				for (c in catches) {
					var cRes = transformStmts(c.body, liveAfter, setRemove(ownedScope, c.errName));
					unionLive = setUnion(unionLive, cRes.live);
					outCatches.push({errName: c.errName, catchType: c.catchType, body: cRes.stmts});
				}
				var tryRes = transformStmts(tryBody, unionLive, ownedScope);
				{stmt: SExt(RSTryCatchMultiPanic(tryRes.stmts, outCatches)), live: tryRes.live};
			case RSRecFn(_, _, _, _):
				{stmt: SExt(ext), live: liveAfter};
		};
	}

	static function transformExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		liveAfter:Array<String>,
		ownedScope:Array<String>
	):ExprResult {
		return switch (e.kind) {
			case ELit(_):
				{expr: e, live: setCopy(liveAfter)};
			case EIdent(name):
				{expr: e, live: setAdd(liveAfter, name)};
			case EQualifiedIdent(_, _):
				{expr: e, live: setCopy(liveAfter)};
			case EField(recv, name):
				var r = transformExpr(unwrapReceiverClone(recv), liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EField(r.expr, name), e.ty, e.span), live: r.live};
			case EIndex(recv, index):
				var ir = transformExpr(index, liveAfter, ownedScope);
				var rr = transformExpr(unwrapReceiverClone(recv), ir.live, ownedScope);
				{expr: CoreAst.mkExpr(EIndex(rr.expr, ir.expr), e.ty, e.span), live: rr.live};
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, "clone") if (args.length == 0):
						if (isFreshRvalue(recv)) {
							return transformExpr(recv, liveAfter, ownedScope);
						}
						switch (recv.kind) {
							case EIdent(name):
								var canElide = setContains(ownedScope, name) && !setContains(liveAfter, name);
								var newLive = setAdd(liveAfter, name);
								if (canElide) {
									return {expr: recv, live: newLive};
								} else {
									return {expr: e, live: newLive};
								}
							case _:
								var r = transformExpr(recv, liveAfter, ownedScope);
								return {expr: CoreAst.mkExpr(ECall(TCTMethod(r.expr, "clone"), []), e.ty, e.span), live: r.live};
						}
					case _:
				}
				var targetReads = switch (target) {
					case TCTMethod(recv, _): collectExprReads(recv);
					case TCTClosure(callee): collectExprReads(callee);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): [];
				};
				var argsRes = transformExprArrayBackward(args, setUnion(liveAfter, targetReads), ownedScope);
				var tRes = transformCallTarget(target, argsRes.live, ownedScope);
				{expr: CoreAst.mkExpr(ECall(tRes.target, argsRes.exprs), e.ty, e.span), live: tRes.live};
			case EUnary(op, operand):
				var r = transformExpr(operand, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EUnary(op, r.expr), e.ty, e.span), live: r.live};
			case EBinary(op, left, right):
				var rr = transformExpr(right, liveAfter, ownedScope);
				var lr = transformExpr(left, rr.live, ownedScope);
				{expr: CoreAst.mkExpr(EBinary(op, lr.expr, rr.expr), e.ty, e.span), live: lr.live};
			case EArrayLit(elems):
				var r = transformExprArrayBackward(elems, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EArrayLit(r.exprs), e.ty, e.span), live: r.live};
			case ETupleLit(elems):
				var r = transformExprArrayBackward(elems, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(ETupleLit(r.exprs), e.ty, e.span), live: r.live};
			case ERecordLit(typeName, fields):
				var curLive = setCopy(liveAfter);
				var rev = new Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>();
				var i = fields.length - 1;
				while (i >= 0) {
					var f = fields[i];
					var fr = transformExpr(f.value, curLive, ownedScope);
					rev.push({name: f.name, value: fr.expr});
					curLive = fr.live;
					i--;
				}
				rev.reverse();
				{expr: CoreAst.mkExpr(ERecordLit(typeName, rev), e.ty, e.span), live: curLive};
			case ECond(cond, thenExpr, elseExpr):
				var tr = transformExpr(thenExpr, liveAfter, ownedScope);
				var er = transformExpr(elseExpr, liveAfter, ownedScope);
				var cr = transformExpr(cond, setUnion(tr.live, er.live), ownedScope);
				{expr: CoreAst.mkExpr(ECond(cr.expr, tr.expr, er.expr), e.ty, e.span), live: cr.live};
			case ECast(expr, targetType, castKind):
				var r = transformExpr(expr, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(ECast(r.expr, targetType, castKind), e.ty, e.span), live: r.live};
			case ELambda(params, retType, body):
				var reads = switch (body) {
					case TLBExpr(bExpr): collectExprReads(bExpr);
					case TLBBlock(bStmts): collectStmtsReads(bStmts);
				};
				for (p in params) {
					reads = setRemove(reads, p.name);
				}
				var newBody:TLambdaBody<RustStmtExt, RustExprExt, RustTyExt> = switch (body) {
					case TLBExpr(bExpr): TLBExpr(transformExpr(bExpr, [], []).expr);
					case TLBBlock(bStmts): TLBBlock(transformStmts(bStmts, [], []).stmts);
				};
				{expr: CoreAst.mkExpr(ELambda(params, retType, newBody), e.ty, e.span), live: setUnion(liveAfter, reads)};
			case EBlockExpr(stmts, tail):
				var tailLive = setCopy(liveAfter);
				var newTail = tail;
				if (newTail != null) {
					var tr = transformExpr(newTail, tailLive, ownedScope);
					newTail = tr.expr;
					tailLive = tr.live;
				}
				var sr = transformStmts(stmts, tailLive, ownedScope);
				{expr: CoreAst.mkExpr(EBlockExpr(sr.stmts, newTail), e.ty, e.span), live: sr.live};
			case EExt(ext):
				transformExprExt(e, ext, liveAfter, ownedScope);
		};
	}

	static function transformExprExt(
		outer:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		ext:RustExprExt,
		liveAfter:Array<String>,
		ownedScope:Array<String>
	):ExprResult {
		return switch (ext) {
			case REClone(inner):
				if (isFreshRvalue(inner)) {
					return transformExpr(inner, liveAfter, ownedScope);
				}
				switch (inner.kind) {
					case EIdent(name):
						var canElide = setContains(ownedScope, name) && !setContains(liveAfter, name);
						var newLive = setAdd(liveAfter, name);
						if (canElide) {
							{expr: inner, live: newLive};
						} else {
							{expr: outer, live: newLive};
						}
					case _:
						var r = transformExpr(inner, liveAfter, ownedScope);
						{expr: CoreAst.mkExpr(EExt(REClone(r.expr)), outer.ty, outer.span), live: r.live};
				}
			case RERef(isMut, inner):
				if (!isMut) {
					var unwrappedRefClone:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = switch (inner.kind) {
						case EExt(REClone(cloned)) if (isSimpleBorrowPlace(cloned)): cloned;
						case ECall(TCTMethod(cloned, "clone"), []) if (isSimpleBorrowPlace(cloned)): cloned;
						case _: null;
					};
					if (unwrappedRefClone != null) {
						var r = transformExpr(unwrappedRefClone, liveAfter, ownedScope);
						return {expr: CoreAst.mkExpr(EExt(RERef(false, r.expr)), outer.ty, outer.span), live: r.live};
					}
				}
				var r = transformExpr(inner, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(RERef(isMut, r.expr)), outer.ty, outer.span), live: r.live};
			case REDeref(inner):
				var r = transformExpr(inner, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REDeref(r.expr)), outer.ty, outer.span), live: r.live};
			case REMoveClosure(params, retType, body):
				var reads = collectStmtsReads(body);
				for (p in params) {
					reads = setRemove(reads, p.name);
				}
				var newBody = transformStmts(body, [], []).stmts;
				{
					expr: CoreAst.mkExpr(EExt(REMoveClosure(params, retType, newBody)), outer.ty, outer.span),
					live: setUnion(liveAfter, reads)
				};
			case REBorrowClosure(params, retType, body):
				var reads = collectStmtsReads(body);
				for (p in params) {
					reads = setRemove(reads, p.name);
				}
				var newBody = transformStmts(body, [], []).stmts;
				{
					expr: CoreAst.mkExpr(EExt(REBorrowClosure(params, retType, newBody)), outer.ty, outer.span),
					live: setUnion(liveAfter, reads)
				};
			case RETryOp(inner):
				var r = transformExpr(inner, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(RETryOp(r.expr)), outer.ty, outer.span), live: r.live};
			case RERcRefCellNew(inner):
				var r = transformExpr(inner, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(RERcRefCellNew(r.expr)), outer.ty, outer.span), live: r.live};
			case REBorrowCall(recv, isMut):
				var r = transformExpr(recv, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REBorrowCall(r.expr, isMut)), outer.ty, outer.span), live: r.live};
			case REVecMacro(elems):
				var r = transformExprArrayBackward(elems, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REVecMacro(r.exprs)), outer.ty, outer.span), live: r.live};
			case RESliceLit(elems):
				var r = transformExprArrayBackward(elems, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(RESliceLit(r.exprs)), outer.ty, outer.span), live: r.live};
			case REVecWithCapacity(cap):
				var r = transformExpr(cap, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REVecWithCapacity(r.expr)), outer.ty, outer.span), live: r.live};
			case REFormatMacro(fmt, args):
				var r = transformExprArrayBackward(args, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REFormatMacro(fmt, r.exprs)), outer.ty, outer.span), live: r.live};
			case REMatchArm(subject, arms):
				var branchLive = new Array<String>();
				var newArms = new Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>();
				var ownedSubject = isOwnedMatchSubject(subject, ownedScope);
				for (arm in arms) {
					var armOwned = ownedSubject
						? addPatternBindings(ownedScope, arm.pat)
						: removePatternBindings(ownedScope, arm.pat);
					var vRes = transformExpr(arm.value, liveAfter, armOwned);
					var curLive = vRes.live;
					var newGuard = arm.guard;
					if (newGuard != null) {
						var gRes = transformExpr(newGuard, curLive, armOwned);
						newGuard = gRes.expr;
						curLive = gRes.live;
					}
					curLive = removePatternBindings(curLive, arm.pat);
					branchLive = setUnion(branchLive, curLive);
					newArms.push({pat: arm.pat, guard: newGuard, value: vRes.expr});
				}
				var subjRes = transformExpr(subject, branchLive, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REMatchArm(subjRes.expr, newArms)), outer.ty, outer.span), live: subjRes.live};
			case REIfExpr(cond, thenExpr, elseExpr):
				var tr = transformExpr(thenExpr, liveAfter, ownedScope);
				var er = transformExpr(elseExpr, liveAfter, ownedScope);
				var cr = transformExpr(cond, setUnion(tr.live, er.live), ownedScope);
				{expr: CoreAst.mkExpr(EExt(REIfExpr(cr.expr, tr.expr, er.expr)), outer.ty, outer.span), live: cr.live};
			case REStructLit(typeName, fields, spread):
				var curLive = setCopy(liveAfter);
				var newSpread = spread;
				if (newSpread != null) {
					var sr = transformExpr(newSpread, curLive, ownedScope);
					newSpread = sr.expr;
					curLive = sr.live;
				}
				var rev = new Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}>();
				var i = fields.length - 1;
				while (i >= 0) {
					var f = fields[i];
					var fr = transformExpr(f.value, curLive, ownedScope);
					rev.push({name: f.name, value: fr.expr});
					curLive = fr.live;
					i--;
				}
				rev.reverse();
				{expr: CoreAst.mkExpr(EExt(REStructLit(typeName, rev, newSpread)), outer.ty, outer.span), live: curLive};
			case REPathCall(segments, args):
				if (args.length == 1 && isArcFromSegments(segments)) {
					switch (args[0].kind) {
						case ECall(TCTMethod(vecIdent = {kind: EIdent(name), ty: vecTy}, "as_slice"), [])
							if (ownedScope.indexOf(name) >= 0 && liveAfter.indexOf(name) < 0 && isOwnedVecTy(vecTy)):
							return {
								expr: CoreAst.mkExpr(
									EExt(REPathCall(segments, [vecIdent])),
									outer.ty,
									outer.span
								),
								live: setAdd(liveAfter, name)
							};
						case _:
					}
				}
				if (args.length == 1 && isRcOrArcStrFromSegments(segments)) {
					switch (args[0].kind) {
						case ECall(TCTMethod(lit = {kind: ELit(TLString(_))}, "to_string"), []):
							return {
								expr: CoreAst.mkExpr(
									EExt(REPathCall(segments, [lit])),
									outer.ty,
									outer.span
								),
								live: liveAfter
							};
						case EExt(REClone(cloned)) if (isPlainStringTy(cloned.ty)):
							var r = transformExpr(cloned, liveAfter, ownedScope);
							var asStr = CoreAst.mkExpr(ECall(TCTMethod(r.expr, "as_str"), []), TTyExt(RTRef(false, "", TTyScalar(TSString))), cloned.span);
							return {
								expr: CoreAst.mkExpr(EExt(REPathCall(segments, [asStr])), outer.ty, outer.span),
								live: r.live
							};
						case ECall(TCTMethod(cloned, "clone"), []) if (isPlainStringTy(cloned.ty)):
							var r = transformExpr(cloned, liveAfter, ownedScope);
							var asStr = CoreAst.mkExpr(ECall(TCTMethod(r.expr, "as_str"), []), TTyExt(RTRef(false, "", TTyScalar(TSString))), cloned.span);
							return {
								expr: CoreAst.mkExpr(EExt(REPathCall(segments, [asStr])), outer.ty, outer.span),
								live: r.live
							};
						case _:
					}
				}
				var r = transformExprArrayBackward(args, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REPathCall(segments, r.exprs)), outer.ty, outer.span), live: r.live};
			case REUnsafe(body):
				var r = transformStmts(body, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REUnsafe(r.stmts)), outer.ty, outer.span), live: r.live};
			case REBoxNew(inner):
				var r = transformExpr(inner, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REBoxNew(r.expr)), outer.ty, outer.span), live: r.live};
			case REStructEnumMatch(subject, arms):
				var branchLive = new Array<String>();
				var newArms = new Array<RustStructEnumArm>();
				var ownedSubject = isOwnedMatchSubject(subject, ownedScope);
				for (arm in arms) {
					var armOwned = setCopy(ownedScope);
					for (f in arm.fields) {
						if (f.bind != "_") {
							armOwned = ownedSubject
								? setAdd(armOwned, f.bind)
								: setRemove(armOwned, f.bind);
						}
					}
					var vRes = transformExpr(arm.value, liveAfter, armOwned);
					var curLive = vRes.live;
					for (f in arm.fields) {
						if (f.bind != "_") {
							curLive = setRemove(curLive, f.bind);
						}
					}
					branchLive = setUnion(branchLive, curLive);
					newArms.push({
						enumName: arm.enumName,
						variantName: arm.variantName,
						fields: arm.fields,
						isWildcard: arm.isWildcard,
						value: vRes.expr
					});
				}
				var subjRes = transformExpr(subject, branchLive, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REStructEnumMatch(subjRes.expr, newArms)), outer.ty, outer.span), live: subjRes.live};
			case REStaticMutexGet(_):
				{expr: outer, live: setCopy(liveAfter)};
			case REStaticMutexSet(name, value):
				var r = transformExpr(value, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REStaticMutexSet(name, r.expr)), outer.ty, outer.span), live: r.live};
			case REBlockUnit(stmts):
				var r = transformStmts(stmts, liveAfter, ownedScope);
				{expr: CoreAst.mkExpr(EExt(REBlockUnit(r.stmts)), outer.ty, outer.span), live: r.live};
		};
	}

	static function transformCallTarget(
		target:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>,
		liveAfter:Array<String>,
		ownedScope:Array<String>
	):{target:TCallTarget<RustStmtExt, RustExprExt, RustTyExt>, live:Array<String>} {
		return switch (target) {
			case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _):
				{target: target, live: setCopy(liveAfter)};
			case TCTMethod(recv, name):
				var effRecv = isBorrowOnlyMethod(name) ? unwrapReceiverClone(recv) : recv;
				var r = transformExpr(effRecv, liveAfter, ownedScope);
				{target: TCTMethod(r.expr, name), live: r.live};
			case TCTClosure(callee):
				var r = transformExpr(callee, liveAfter, ownedScope);
				{target: TCTClosure(r.expr), live: r.live};
		};
	}

	static function isArcFromSegments(segments:Array<String>):Bool {
		var n = segments.length;
		if (n == 4 && segments[0] == "std" && segments[1] == "sync" && segments[2] == "Arc" && segments[3] == "from") {
			return true;
		}
		if (n == 2 && segments[0] == "Arc" && segments[1] == "from") {
			return true;
		}
		return false;
	}

	static function isRcOrArcStrFromSegments(segments:Array<String>):Bool {
		var joined = segments.join("::");
		return joined == "std::rc::Rc::<str>::from"
			|| joined == "std::sync::Arc::<str>::from"
			|| joined == "Rc::<str>::from"
			|| joined == "Arc::<str>::from";
	}

	static function isPlainStringTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case TTyNamed(_, name, []): name == "String" || name == "std::string::String";
			case _: false;
		};
	}

	static function isSimpleBorrowPlace(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case EField(target, _): isSimpleBorrowPlace(target);
			case _: false;
		};
	}

	static function isOwnedVecTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, false): true;
			case TTyNamed(_, nm, [_]) if (nm == "Vec" || nm == "std::vec::Vec"): true;
			case _: false;
		};
	}

	static function isBorrowOnlyMethod(name:String):Bool {
		return switch (name) {
			case "len" | "is_empty" | "is_some" | "is_none" | "iter" | "get" | "first" | "last"
				| "contains" | "contains_key" | "binary_search"
				| "starts_with" | "ends_with"
				| "as_slice" | "as_str" | "as_bytes" | "chars" | "bytes": true;
			case _: false;
		};
	}

	static function unwrapReceiverClone(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIdent(_) | EField(_, _) | EIndex(_, _): unwrapReceiverClone(inner);
					case _: e;
				}
			case _: e;
		};
	}

	static function transformExprArrayBackward(
		exprs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		liveAfter:Array<String>,
		ownedScope:Array<String>
	):{exprs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, live:Array<String>} {
		var curLive = setCopy(liveAfter);
		var rev = new Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>();
		var i = exprs.length - 1;
		while (i >= 0) {
			var r = transformExpr(exprs[i], curLive, ownedScope);
			rev.push(r.expr);
			curLive = r.live;
			i--;
		}
		rev.reverse();
		return {exprs: rev, live: curLive};
	}

	static function isOwnedLocal(
		ty:Null<TType<RustTyExt>>,
		init:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		if (ty != null) {
			return !isBorrowedType(ty);
		}
		if (init != null) {
			return switch (init.kind) {
				case EExt(RERef(_, _)) | EExt(REBorrowCall(_, _)): false;
				case _: true;
			};
		}
		return false;
	}

	static function isBorrowedType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyExt(RTRef(_, _, _)) | TTyExt(RTSlice(_, _)): true;
			case _: false;
		};
	}

	static function isFreshRvalue(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(_) | EArrayLit(_) | ETupleLit(_) | ERecordLit(_, _): true;
			case EExt(REStructLit(_, _, _)) | EExt(REVecMacro(_)) | EExt(REVecWithCapacity(_)): true;
			case _: false;
		};
	}

	static function collectStmtsReads(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<String> {
		var reads = new Array<String>();
		for (s in stmts) {
			reads = setUnion(reads, collectStmtReads(s));
		}
		return reads;
	}

	static function collectStmtReads(stmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>):Array<String> {
		return switch (stmt) {
			case SLocal(_, _, _, init, _): init != null ? collectExprReads(init) : [];
			case SAssign(target, _, value, _): setUnion(collectExprReads(target), collectExprReads(value));
			case SExpr(expr, _): collectExprReads(expr);
			case SIf(cond, thenBranch, elseBranch, _):
				var r = setUnion(collectExprReads(cond), collectStmtsReads(thenBranch));
				elseBranch != null ? setUnion(r, collectStmtsReads(elseBranch)) : r;
			case SWhile(cond, body, _): setUnion(collectExprReads(cond), collectStmtsReads(body));
			case SDoWhile(body, cond, _): setUnion(collectStmtsReads(body), collectExprReads(cond));
			case SForIter(_, iter, body, _): setUnion(collectExprReads(iter), collectStmtsReads(body));
			case SForRange(_, start, end, _, body, _):
				setUnion(setUnion(collectExprReads(start), collectExprReads(end)), collectStmtsReads(body));
			case SSwitch(subject, arms, defaultArm, _):
				var r = collectExprReads(subject);
				for (arm in arms) {
					if (arm.guard != null) {
						r = setUnion(r, collectExprReads(arm.guard));
					}
					r = setUnion(r, collectStmtsReads(arm.body));
				}
				defaultArm != null ? setUnion(r, collectStmtsReads(defaultArm)) : r;
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				var r = setUnion(collectStmtsReads(tryBody), collectStmtsReads(catchBody));
				finallyBody != null ? setUnion(r, collectStmtsReads(finallyBody)) : r;
			case SReturn(value, _): value != null ? collectExprReads(value) : [];
			case SThrow(value, _): collectExprReads(value);
			case SBreak(_) | SContinue(_) | SComment(_): [];
			case SBlock(stmts, _): collectStmtsReads(stmts);
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, elseBody): setUnion(collectExprReads(init), collectStmtsReads(elseBody));
					case RSMatchArmBlock(_, guard, body):
						var r = collectStmtsReads(body);
						guard != null ? setUnion(r, collectExprReads(guard)) : r;
					case RSMutAssign(target, value): setUnion(collectExprReads(target), collectExprReads(value));
					case RSLoop(body): collectStmtsReads(body);
					case RSExprTail(expr): collectExprReads(expr);
					case RSThrowPanic(value): collectExprReads(value);
					case RSTryCatchPanic(tryBody, _, _, catchBody): setUnion(collectStmtsReads(tryBody), collectStmtsReads(catchBody));
					case RSTryCatchMultiPanic(tryBody, catches):
						var u = collectStmtsReads(tryBody);
						for (c in catches) {
							u = setUnion(u, collectStmtsReads(c.body));
						}
						u;
					case RSRecFn(_, _, _, b):
						collectStmtsReads(b);
				};
		};
	}

	static function collectExprReads(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Array<String> {
		return switch (e.kind) {
			case ELit(_) | EQualifiedIdent(_, _): [];
			case EIdent(name): [name];
			case EField(recv, _): collectExprReads(recv);
			case EIndex(recv, index): setUnion(collectExprReads(recv), collectExprReads(index));
			case ECall(target, args):
				var r = switch (target) {
					case TCTMethod(recv, _): collectExprReads(recv);
					case TCTClosure(callee): collectExprReads(callee);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): [];
				};
				for (a in args) {
					r = setUnion(r, collectExprReads(a));
				}
				r;
			case EUnary(_, operand): collectExprReads(operand);
			case EBinary(_, left, right): setUnion(collectExprReads(left), collectExprReads(right));
			case EArrayLit(elems) | ETupleLit(elems):
				var r = new Array<String>();
				for (el in elems) {
					r = setUnion(r, collectExprReads(el));
				}
				r;
			case ERecordLit(_, fields):
				var r = new Array<String>();
				for (f in fields) {
					r = setUnion(r, collectExprReads(f.value));
				}
				r;
			case ECond(cond, thenExpr, elseExpr):
				setUnion(collectExprReads(cond), setUnion(collectExprReads(thenExpr), collectExprReads(elseExpr)));
			case ECast(expr, _, _): collectExprReads(expr);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(bExpr): collectExprReads(bExpr);
					case TLBBlock(bStmts): collectStmtsReads(bStmts);
				};
			case EBlockExpr(stmts, tail):
				var r = collectStmtsReads(stmts);
				tail != null ? setUnion(r, collectExprReads(tail)) : r;
			case EExt(ext):
				switch (ext) {
					case RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner)
						| RERcRefCellNew(inner) | REBorrowCall(inner, _) | REVecWithCapacity(inner):
						collectExprReads(inner);
					case REMoveClosure(_, _, body) | REBorrowClosure(_, _, body): collectStmtsReads(body);
					case REVecMacro(elems) | RESliceLit(elems):
						var r = new Array<String>();
						for (el in elems) {
							r = setUnion(r, collectExprReads(el));
						}
						r;
					case REFormatMacro(_, args) | REPathCall(_, args):
						var r = new Array<String>();
						for (a in args) {
							r = setUnion(r, collectExprReads(a));
						}
						r;
					case REMatchArm(subject, arms):
						var r = collectExprReads(subject);
						for (arm in arms) {
							if (arm.guard != null) {
								r = setUnion(r, collectExprReads(arm.guard));
							}
							r = setUnion(r, collectExprReads(arm.value));
						}
						r;
					case REIfExpr(cond, thenExpr, elseExpr):
						setUnion(collectExprReads(cond), setUnion(collectExprReads(thenExpr), collectExprReads(elseExpr)));
					case REStructLit(_, fields, spread):
						var r = spread != null ? collectExprReads(spread) : [];
						for (f in fields) {
							r = setUnion(r, collectExprReads(f.value));
						}
						r;
					case REUnsafe(body): collectStmtsReads(body);
					case REBoxNew(inner): collectExprReads(inner);
					case REStructEnumMatch(subject, arms):
						var r = collectExprReads(subject);
						for (arm in arms) {
							r = setUnion(r, collectExprReads(arm.value));
						}
						r;
					case REStaticMutexGet(_): [];
					case REStaticMutexSet(_, value): collectExprReads(value);
					case REBlockUnit(stmts): collectStmtsReads(stmts);
				};
		};
	}

	static function isRefTy(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyExt(RTRef(_, _, _)): true;
			case _: false;
		};
	}

	static function isOwnedMatchSubject(
		subject:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		ownedScope:Array<String>
	):Bool {
		if (isRefTy(subject.ty)) {
			return false;
		}
		return switch (subject.kind) {
			case EExt(RERef(_, _)) | EExt(REBorrowCall(_, _)) | EExt(REDeref(_)) | EField(_, _) | EIndex(_, _):
				false;
			case EIdent(name):
				setContains(ownedScope, name);
			case EExt(REClone(_)) | EExt(REBoxNew(_)) | EExt(RERcRefCellNew(_)) | EExt(REStructLit(_, _, _)) | ERecordLit(_, _) | ETupleLit(_) | EArrayLit(_) | ELit(_):
				true;
			case ECall(TCTMethod(_, m), _) if (m == "as_ref" || m == "as_mut" || m == "borrow" || m == "borrow_mut" || m == "deref" || m == "deref_mut"):
				false;
			case ECall(TCTMethod(_, m), _) if (m == "clone" || m == "to_owned" || m == "to_string"):
				true;
			case _:
				subject.ty != null && !isRefTy(subject.ty);
		};
	}

	static function addPatternBindings(
		base:Array<String>,
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>
	):Array<String> {
		return switch (pat) {
			case PWildcard | PLit(_): setCopy(base);
			case PBind(name, _): setAdd(base, name);
			case PEnum(_, _, args):
				var cur = setCopy(base);
				for (a in args) {
					cur = addPatternBindings(cur, a);
				}
				cur;
			case PRecord(fields):
				var cur = setCopy(base);
				for (f in fields) {
					cur = addPatternBindings(cur, f.pattern);
				}
				cur;
			case POr(patterns):
				var cur = setCopy(base);
				for (p in patterns) {
					cur = addPatternBindings(cur, p);
				}
				cur;
		};
	}

	static function removePatternBindings(
		base:Array<String>,
		pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>
	):Array<String> {
		return switch (pat) {
			case PWildcard | PLit(_): setCopy(base);
			case PBind(name, _): setRemove(base, name);
			case PEnum(_, _, args):
				var cur = setCopy(base);
				for (a in args) {
					cur = removePatternBindings(cur, a);
				}
				cur;
			case PRecord(fields):
				var cur = setCopy(base);
				for (f in fields) {
					cur = removePatternBindings(cur, f.pattern);
				}
				cur;
			case POr(patterns):
				var cur = setCopy(base);
				for (p in patterns) {
					cur = removePatternBindings(cur, p);
				}
				cur;
		};
	}

	static function setCopy(s:Array<String>):Array<String> {
		var out = new Array<String>();
		for (item in s) {
			out.push(item);
		}
		return out;
	}

	static function setContains(s:Array<String>, name:String):Bool {
		for (item in s) {
			if (item == name) {
				return true;
			}
		}
		return false;
	}

	static function setAdd(s:Array<String>, name:String):Array<String> {
		if (setContains(s, name)) {
			return setCopy(s);
		}
		var out = setCopy(s);
		out.push(name);
		return out;
	}

	static function setRemove(s:Array<String>, name:String):Array<String> {
		var out = new Array<String>();
		for (item in s) {
			if (item != name) {
				out.push(item);
			}
		}
		return out;
	}

	static function hasPriorReadInBlock(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		localIdx:Int,
		name:String,
		init:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>
	):Bool {
		if (init != null && setContains(collectExprReads(init), name)) {
			return true;
		}
		for (k in 0...localIdx) {
			if (setContains(collectStmtReads(stmts[k]), name)) {
				return true;
			}
		}
		return false;
	}

	static function collectShadowedBeforeReadNames(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<String> {
		var shadowed = new Array<String>();
		var readBeforeShadow = new Array<String>();
		for (s in stmts) {
			switch (s) {
				case SLocal(name, _, _, init, _):
					if (init != null) {
						for (r in collectExprReads(init)) {
							if (!setContains(shadowed, r) && !setContains(readBeforeShadow, r)) {
								readBeforeShadow.push(r);
							}
						}
					}
					if (!setContains(shadowed, name) && !setContains(readBeforeShadow, name)) {
						shadowed.push(name);
					}
				case _:
					for (r in collectStmtReads(s)) {
						if (!setContains(shadowed, r) && !setContains(readBeforeShadow, r)) {
							readBeforeShadow.push(r);
						}
					}
			}
		}
		return shadowed;
	}

	static function setRemoveAll(s:Array<String>, names:Array<String>):Array<String> {
		if (names.length == 0) {
			return s;
		}
		var out = new Array<String>();
		for (item in s) {
			if (!setContains(names, item)) {
				out.push(item);
			}
		}
		return out;
	}

	static function setUnion(a:Array<String>, b:Array<String>):Array<String> {
		var out = setCopy(a);
		for (item in b) {
			if (!setContains(out, item)) {
				out.push(item);
			}
		}
		return out;
	}

	/**
	 * Infers non-generic plain-value structs and enums whose fields are all Copy
	 * (fixed point), adds `Copy` to their `#[derive(Clone, ...)]` attributes, and
	 * elides redundant `.clone()` calls on owned Copy values and Copy struct fields.
	 */
	public static function addCopyDerivesAndElide(
		prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>
	):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var structCounts = new Map<String, Int>();
		var enumCounts = new Map<String, Int>();
		var dropTypes = new Map<String, Bool>();
		var rcTypes = new Map<String, Bool>();
		var lazyLockNames = new Map<String, Bool>();
		var structDefs = new Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>();
		var structDerives = new Map<String, Array<String>>();
		var enumDefs = new Map<String, TEnumDecl<RustTyExt>>();
		var enumDerives = new Map<String, Array<String>>();
		var fieldTypes = new Map<String, TType<RustTyExt>>();
		var shortFieldCounts = new Map<String, Int>();
		var shortFieldTypes = new Map<String, TType<RustTyExt>>();
		var seenStructKeys = new Map<String, Bool>();

		for (file in prog.files) {
			for (decl in file.decls) {
				collectCopyInfo(decl, file.moduleName, structCounts, enumCounts, dropTypes, rcTypes, lazyLockNames, structDefs, structDerives, enumDefs, enumDerives, fieldTypes, shortFieldCounts, shortFieldTypes, seenStructKeys, null);
			}
		}
		for (sk in shortFieldTypes.keys()) {
			var dot = sk.indexOf(".");
			if (dot > 0) {
				var sname = sk.substr(0, dot);
				if (shortFieldCounts.get(sname) == 1) {
					fieldTypes.set("#" + sk, shortFieldTypes.get(sk));
				}
			}
		}

		var copySet = new Map<String, Bool>();
		var changed = true;
		while (changed) {
			changed = false;
			for (name in enumDefs.keys()) {
				if (copySet.exists(name)) continue;
				if (enumCounts.get(name) != 1 || dropTypes.exists(name) || rcTypes.exists(name)) continue;
				var ed = enumDefs.get(name);
				if (ed == null || ed.typeParams.length > 0) continue;
				var der = enumDerives.get(name);
				if (der == null || der.indexOf("Clone") < 0) continue;
				var allCopy = true;
				for (v in ed.variants) {
					for (ft in v.fields) {
						if (!isCopyType(ft.ty, copySet)) {
							allCopy = false;
							break;
						}
					}
					if (!allCopy) break;
				}
				if (allCopy) {
					copySet.set(name, true);
					changed = true;
				}
			}
			for (name in structDefs.keys()) {
				if (copySet.exists(name)) continue;
				if (structCounts.get(name) != 1 || dropTypes.exists(name) || rcTypes.exists(name)) continue;
				var sd = structDefs.get(name);
				if (sd == null || sd.typeParams.length > 0 || sd.superType != null) continue;
				var der = structDerives.get(name);
				if (der == null || der.indexOf("Clone") < 0) continue;
				var allCopy = true;
				for (f in sd.fields) {
					if (f.isStatic) continue;
					if (!isCopyType(f.ty, copySet)) {
						allCopy = false;
						break;
					}
				}
				if (allCopy) {
					copySet.set(name, true);
					changed = true;
				}
			}
		}

		var outFiles = new Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>();
		for (file in prog.files) {
			var outDecls = new Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>();
			for (decl in file.decls) {
				outDecls.push(applyCopyDecl(decl, file.moduleName, copySet, fieldTypes, lazyLockNames));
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

	static function copyTypeKey(fullName:Null<String>, modName:Null<String>, shortName:String):String {
		if (fullName != null && fullName != "") return fullName;
		if (modName != null && modName != "") {
			if (modName == shortName || StringTools.endsWith(modName, "." + shortName)) return modName;
			return modName + "." + shortName;
		}
		return shortName;
	}

	static function collectCopyInfo(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		modName:String,
		structCounts:Map<String, Int>,
		enumCounts:Map<String, Int>,
		dropTypes:Map<String, Bool>,
		rcTypes:Map<String, Bool>,
		lazyLockNames:Map<String, Bool>,
		structDefs:Map<String, TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		structDerives:Map<String, Array<String>>,
		enumDefs:Map<String, TEnumDecl<RustTyExt>>,
		enumDerives:Map<String, Array<String>>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		shortFieldCounts:Map<String, Int>,
		shortFieldTypes:Map<String, TType<RustTyExt>>,
		seenStructKeys:Map<String, Bool>,
		activeDerives:Null<Array<String>>
	):Void {
		switch (decl) {
			case DClass(sdecl):
				var key = copyTypeKey(sdecl.fullName, modName, sdecl.name);
				var prev = structCounts.exists(key) ? structCounts.get(key) : 0;
				structCounts.set(key, (prev == null ? 0 : prev) + 1);
				if (!seenStructKeys.exists(key)) {
					seenStructKeys.set(key, true);
					var sprev = shortFieldCounts.exists(sdecl.name) ? shortFieldCounts.get(sdecl.name) : 0;
					shortFieldCounts.set(sdecl.name, (sprev == null ? 0 : sprev) + 1);
				}
				structDefs.set(key, sdecl);
				if (activeDerives != null) structDerives.set(key, activeDerives);
				for (f in sdecl.fields) {
					if (!f.isStatic) {
						var sn = RustImports.toSnakeCase(f.name);
						fieldTypes.set(key + "." + f.name, f.ty);
						fieldTypes.set(key + "." + sn, f.ty);
						shortFieldTypes.set(sdecl.name + "." + f.name, f.ty);
						shortFieldTypes.set(sdecl.name + "." + sn, f.ty);
					}
				}
			case DEnum(edecl):
				var key = copyTypeKey(edecl.fullName, modName, edecl.name);
				var prev = enumCounts.exists(key) ? enumCounts.get(key) : 0;
				enumCounts.set(key, (prev == null ? 0 : prev) + 1);
				enumDefs.set(key, edecl);
				if (activeDerives != null) enumDerives.set(key, activeDerives);
			case DExt(RDAttr(attr, inner)):
				var nextDer = activeDerives;
				switch (attr) {
					case RADerive(traits): nextDer = traits;
					case _:
				}
				collectCopyInfo(inner, modName, structCounts, enumCounts, dropTypes, rcTypes, lazyLockNames, structDefs, structDerives, enumDefs, enumDerives, fieldTypes, shortFieldCounts, shortFieldTypes, seenStructKeys, nextDer);
			case DExt(RDStaticLazyLock(name, _, _, _, _)):
				lazyLockNames.set(name, true);
			case DExt(RDTraitImpl(traitName, typeName, _, _)):
				if (traitName == "Drop" || StringTools.endsWith(traitName, "::Drop")) {
					dropTypes.set(copyTypeKey(null, modName, typeName), true);
					dropTypes.set(typeName, true);
				}
			case DExt(RDImmutableRcStruct(sdecl, _, _)):
				var key = copyTypeKey(sdecl.fullName, modName, sdecl.name);
				rcTypes.set(key, true);
				rcTypes.set(sdecl.name, true);
				if (!seenStructKeys.exists(key)) {
					seenStructKeys.set(key, true);
					var sprev = shortFieldCounts.exists(sdecl.name) ? shortFieldCounts.get(sdecl.name) : 0;
					shortFieldCounts.set(sdecl.name, (sprev == null ? 0 : sprev) + 1);
				}
				for (f in sdecl.fields) {
					if (!f.isStatic) {
						var sn = RustImports.toSnakeCase(f.name);
						fieldTypes.set(key + "." + f.name, f.ty);
						fieldTypes.set(key + "." + sn, f.ty);
						shortFieldTypes.set(sdecl.name + "." + f.name, f.ty);
						shortFieldTypes.set(sdecl.name + "." + sn, f.ty);
					}
				}
			case _:
		}
	}

	static function isCopyType(ty:Null<TType<RustTyExt>>, copySet:Map<String, Bool>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSVoid | TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar | TSUnit): true;
			case TTyFloat(_, _): true;
			case TTyNamed(mod, localName, args):
				if (args.length != 0) return false;
				var key = copyTypeKey(null, mod, localName);
				if (mod != null && mod != "") copySet.exists(key) else copySet.exists(localName);
			case TTyNullable(inner):
				isCopyType(inner, copySet);
			case TTyTuple(elems):
				var ok = true;
				for (el in elems) {
					if (!isCopyType(el, copySet)) {
						ok = false;
						break;
					}
				}
				ok;
			case TTyExt(RTRef(false, _, _)): true;
			case _: false;
		};
	}

	static function isStaticStrType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(false, lt, TTyScalar(TSString))) if (lt == "'static" || lt == "static"): true;
			case TTyExt(RTRef(false, lt, TTyNamed(_, "str", []))) if (lt == "'static" || lt == "static"): true;
			case TTyNullable(inner): isStaticStrType(inner);
			case TTyNamed(_, "Option", [inner]): isStaticStrType(inner);
			case _: false;
		};
	}

	static function isOwnedValueCopyType(ty:Null<TType<RustTyExt>>, copySet:Map<String, Bool>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(_, _, _)): isStaticStrType(ty);
			case _: isCopyType(ty, copySet);
		};
	}

	static function isRefLikeType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(_, _, _) | RTRcRefCell(_) | RTArcMutex(_)): true;
			case _: false;
		};
	}

	static function withCopyDerive(traits:Array<String>):Array<String> {
		if (traits.indexOf("Copy") >= 0) return traits;
		var out = new Array<String>();
		var inserted = false;
		for (t in traits) {
			out.push(t);
			if (t == "Clone" && !inserted) {
				out.push("Copy");
				inserted = true;
			}
		}
		if (!inserted) out.push("Copy");
		return out;
	}

	static function copyDeclTargetKey(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		modName:String
	):Null<String> {
		return switch (decl) {
			case DClass(sd): copyTypeKey(sd.fullName, modName, sd.name);
			case DEnum(ed): copyTypeKey(ed.fullName, modName, ed.name);
			case DExt(RDAttr(_, inner)): copyDeclTargetKey(inner, modName);
			case _: null;
		};
	}

	static var currentCopyMod:String = "";

	static function applyCopyDecl(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		modName:String,
		copySet:Map<String, Bool>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		lazyLockNames:Map<String, Bool>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var refNames = new Map<String, Bool>();
		for (k in lazyLockNames.keys()) refNames.set(k, true);
		var prevMod = currentCopyMod;
		currentCopyMod = modName;
		var out = applyCopyDeclInner(decl, modName, copySet, fieldTypes, refNames);
		currentCopyMod = prevMod;
		return out;
	}

	static function applyCopyDeclInner(
		decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		modName:String,
		copySet:Map<String, Bool>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		baseRefs:Map<String, Bool>
	):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DExt(RDAttr(RADerive(traits), inner)):
				var targetKey = copyDeclTargetKey(inner, modName);
				var nextTraits = (targetKey != null && copySet.exists(targetKey)) ? withCopyDerive(traits) : traits;
				DExt(RDAttr(RADerive(nextTraits), applyCopyDeclInner(inner, modName, copySet, fieldTypes, baseRefs)));
			case DExt(RDAttr(attr, inner)):
				DExt(RDAttr(attr, applyCopyDeclInner(inner, modName, copySet, fieldTypes, baseRefs)));
			case DClass(s):
				DClass({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor != null ? applyCopyFunc(s.ctor, copySet, fieldTypes, baseRefs) : null,
					fields: s.fields,
					methods: [for (m in s.methods) applyCopyFunc(m, copySet, fieldTypes, baseRefs)],
					statics: s.statics,
					staticMethods: [for (sm in s.staticMethods) applyCopyFunc(sm, copySet, fieldTypes, baseRefs)],
					span: s.span
				});
			case DFunc(fn):
				DFunc(applyCopyFunc(fn, copySet, fieldTypes, baseRefs));
			case DExt(RDImplBlock(typeName, typeParams, methods, consts)):
				DExt(RDImplBlock(typeName, typeParams, [for (m in methods) applyCopyFunc(m, copySet, fieldTypes, baseRefs)], consts));
			case DExt(RDTraitImpl(traitName, typeName, typeParams, methods)):
				DExt(RDTraitImpl(traitName, typeName, typeParams, [for (m in methods) applyCopyFunc(m, copySet, fieldTypes, baseRefs)]));
			case DExt(RDImmutableRcStruct(s, derives, useArc)):
				DExt(RDImmutableRcStruct({
					fullName: s.fullName,
					name: s.name,
					visibility: s.visibility,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor != null ? applyCopyFunc(s.ctor, copySet, fieldTypes, baseRefs) : null,
					fields: s.fields,
					methods: [for (m in s.methods) applyCopyFunc(m, copySet, fieldTypes, baseRefs)],
					statics: s.statics,
					staticMethods: [for (sm in s.staticMethods) applyCopyFunc(sm, copySet, fieldTypes, baseRefs)],
					span: s.span
				}, derives, useArc));
			case _: decl;
		};
	}

	static function applyCopyFunc(
		fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>,
		copySet:Map<String, Bool>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		baseRefs:Map<String, Bool>
	):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		if (fn.body == null) return fn;
		var localTypes = new Map<String, TType<RustTyExt>>();
		var refNames = copyMap(baseRefs);
		for (p in fn.params) {
			localTypes.set(p.name, p.ty);
			if (isRefLikeType(p.ty)) {
				refNames.set(p.name, true);
			}
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: applyCopyStmts(fn.body, copySet, fieldTypes, localTypes, refNames),
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function copyMap<T>(src:Map<String, T>):Map<String, T> {
		var dst = new Map<String, T>();
		for (k in src.keys()) dst.set(k, src.get(k));
		return dst;
	}

	static function applyCopyStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		copySet:Map<String, Bool>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		localTypes:Map<String, TType<RustTyExt>>,
		refNames:Map<String, Bool>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var curTypes = copyMap(localTypes);
		var curRefs = copyMap(refNames);
		var out = new Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>();
		for (s in stmts) {
			out.push(applyCopyStmt(s, copySet, fieldTypes, curTypes, curRefs));
		}
		return out;
	}

	static function applyCopyStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		copySet:Map<String, Bool>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		localTypes:Map<String, TType<RustTyExt>>,
		refNames:Map<String, Bool>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(name, ty, mut, init, span):
				var ni = init != null ? applyCopyExpr(init, copySet, fieldTypes, localTypes, refNames, false) : null;
				var resolvedTy = ty != null ? ty : (ni != null ? ni.ty : null);
				if (resolvedTy != null) {
					localTypes.set(name, resolvedTy);
					if (isRefLikeType(resolvedTy)) refNames.set(name, true) else refNames.remove(name);
				} else {
					localTypes.remove(name);
					refNames.set(name, true);
				}
				SLocal(name, ty, mut, ni, span);
			case SAssign(lhs, op, rhs, span):
				SAssign(
					applyCopyExpr(lhs, copySet, fieldTypes, localTypes, refNames, true),
					op,
					applyCopyExpr(rhs, copySet, fieldTypes, localTypes, refNames, false),
					span
				);
			case SExpr(e, span):
				SExpr(applyCopyExpr(e, copySet, fieldTypes, localTypes, refNames, false), span);
			case SReturn(e, span):
				SReturn(e != null ? applyCopyExpr(e, copySet, fieldTypes, localTypes, refNames, false) : null, span);
			case SIf(cond, thenB, elseB, span):
				SIf(
					applyCopyExpr(cond, copySet, fieldTypes, localTypes, refNames, false),
					applyCopyStmts(thenB, copySet, fieldTypes, localTypes, refNames),
					elseB != null ? applyCopyStmts(elseB, copySet, fieldTypes, localTypes, refNames) : null,
					span
				);
			case SWhile(cond, body, span):
				SWhile(
					applyCopyExpr(cond, copySet, fieldTypes, localTypes, refNames, false),
					applyCopyStmts(body, copySet, fieldTypes, localTypes, refNames),
					span
				);
			case SForIter(item, iter, body, span):
				var newIter = applyCopyExpr(iter, copySet, fieldTypes, localTypes, refNames, false);
				var bRefs = copyMap(refNames);
				var bTypes = copyMap(localTypes);
				bRefs.set(item, true);
				var iterElemTy = iterElemTyOfExpr(newIter, fieldTypes, localTypes);
				if (iterElemTy != null) {
					bTypes.set(item, iterElemTy);
				} else {
					bTypes.remove(item);
				}
				SForIter(item, newIter, applyCopyStmts(body, copySet, fieldTypes, bTypes, bRefs), span);
			case SForRange(item, startE, endE, inclusive, body, span):
				var bRefs = copyMap(refNames);
				var bTypes = copyMap(localTypes);
				bRefs.set(item, true);
				bTypes.remove(item);
				SForRange(item, applyCopyExpr(startE, copySet, fieldTypes, localTypes, refNames, false), applyCopyExpr(endE, copySet, fieldTypes, localTypes, refNames, false), inclusive, applyCopyStmts(body, copySet, fieldTypes, bTypes, bRefs), span);
			case SSwitch(subj, arms, defArm, span):
				var ns = applyCopyExpr(subj, copySet, fieldTypes, localTypes, refNames, false);
				var na = [];
				for (a in arms) {
					var aRefs = copyMap(refNames);
					var aTypes = copyMap(localTypes);
					var bNames:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pattern, bNames);
					for (bn in bNames) {
						aRefs.set(bn, true);
						aTypes.remove(bn);
					}
					na.push({
						pattern: a.pattern,
						guard: a.guard != null ? applyCopyExpr(a.guard, copySet, fieldTypes, aTypes, aRefs, false) : null,
						body: applyCopyStmts(a.body, copySet, fieldTypes, aTypes, aRefs)
					});
				}
				var nd = defArm != null ? applyCopyStmts(defArm, copySet, fieldTypes, localTypes, refNames) : null;
				SSwitch(ns, na, nd, span);
			case SBlock(body, span):
				SBlock(applyCopyStmts(body, copySet, fieldTypes, localTypes, refNames), span);
			case SExt(RSLetElse(pat, init, elseBody)):
				var ni = applyCopyExpr(init, copySet, fieldTypes, localTypes, refNames, false);
				var bNames:Array<String> = [];
				RustPatternUtil.collectPatternBindings(pat, bNames);
				for (bn in bNames) {
					refNames.set(bn, true);
					localTypes.remove(bn);
				}
				SExt(RSLetElse(pat, ni, applyCopyStmts(elseBody, copySet, fieldTypes, localTypes, refNames)));
			case SExt(RSMatchArmBlock(pat, guard, body)):
				var bRefs = copyMap(refNames);
				var bTypes = copyMap(localTypes);
				var bNames:Array<String> = [];
				RustPatternUtil.collectPatternBindings(pat, bNames);
				for (bn in bNames) {
					bRefs.set(bn, true);
					bTypes.remove(bn);
				}
				SExt(RSMatchArmBlock(pat, guard != null ? applyCopyExpr(guard, copySet, fieldTypes, bTypes, bRefs, false) : null, applyCopyStmts(body, copySet, fieldTypes, bTypes, bRefs)));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(applyCopyExpr(t, copySet, fieldTypes, localTypes, refNames, true), applyCopyExpr(v, copySet, fieldTypes, localTypes, refNames, false)));
			case SExt(RSLoop(body)):
				SExt(RSLoop(applyCopyStmts(body, copySet, fieldTypes, localTypes, refNames)));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(applyCopyExpr(e, copySet, fieldTypes, localTypes, refNames, false)));
			case SExt(RSThrowPanic(v)):
				SExt(RSThrowPanic(applyCopyExpr(v, copySet, fieldTypes, localTypes, refNames, false)));
			case _: s;
		};
	}

	static function structNameOfTy(ty:Null<TType<RustTyExt>>, curMod:String):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNamed(mod, localName, []):
				copyTypeKey(null, (mod != null && mod != "") ? mod : curMod, localName);
			case TTyExt(RTRef(_, _, inner)): structNameOfTy(inner, curMod);
			case _: null;
		};
	}

	static function elemTyOfTy(ty:Null<TType<RustTyExt>>):Null<TType<RustTyExt>> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyArray(elem, _): elem;
			case TTyExt(RTSlice(_, elem)): elem;
			case TTyExt(RTRef(_, _, inner)): elemTyOfTy(inner);
			case TTyNamed(_, "Vec" | "std::vec::Vec", [elem]): elem;
			case _: null;
		};
	}

	static function iterElemTyOfExpr(
		iter:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		localTypes:Map<String, TType<RustTyExt>>
	):Null<TType<RustTyExt>> {
		var t = resolveExprTy(iter, fieldTypes, localTypes);
		var el = elemTyOfTy(t);
		if (el != null) return el;
		return switch (iter.kind) {
			case ECall(TCTMethod(recv, m), []) if (m == "iter" || m == "into_iter" || m == "iter_mut"):
				elemTyOfTy(resolveExprTy(recv, fieldTypes, localTypes));
			case EExt(RERef(_, inner)):
				iterElemTyOfExpr(inner, fieldTypes, localTypes);
			case _: null;
		};
	}

	static function lookupFieldTy(fieldTypes:Map<String, TType<RustTyExt>>, structName:String, fname:String):Null<TType<RustTyExt>> {
		var k1 = structName + "." + fname;
		if (fieldTypes.exists(k1)) return fieldTypes.get(k1);
		var sn = RustImports.toSnakeCase(fname);
		var k2 = structName + "." + sn;
		if (fieldTypes.exists(k2)) return fieldTypes.get(k2);
		var norm = structName.indexOf("::") >= 0 ? structName.split("::").join(".") : structName;
		if (norm != structName) {
			var n1 = norm + "." + fname;
			if (fieldTypes.exists(n1)) return fieldTypes.get(n1);
			var n2 = norm + "." + sn;
			if (fieldTypes.exists(n2)) return fieldTypes.get(n2);
		}
		var dot = norm.lastIndexOf(".");
		var shortName = dot >= 0 ? norm.substr(dot + 1) : norm;
		var s1 = "#" + shortName + "." + fname;
		if (fieldTypes.exists(s1)) return fieldTypes.get(s1);
		var s2 = "#" + shortName + "." + sn;
		if (fieldTypes.exists(s2)) return fieldTypes.get(s2);
		return null;
	}

	static function resolveExprTy(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		localTypes:Map<String, TType<RustTyExt>>
	):Null<TType<RustTyExt>> {
		if (e == null) return null;
		return switch (e.kind) {
			case EIdent(name):
				localTypes.exists(name) ? localTypes.get(name) : e.ty;
			case EField(recv, fname):
				var rTy = resolveExprTy(recv, fieldTypes, localTypes);
				var rs = structNameOfTy(rTy, currentCopyMod);
				if (rs != null) {
					var fTy = lookupFieldTy(fieldTypes, rs, fname);
					if (fTy != null) return fTy;
				}
				e.ty;
			case EIndex(arr, _):
				var aTy = resolveExprTy(arr, fieldTypes, localTypes);
				var elTy = elemTyOfTy(aTy);
				elTy != null ? elTy : e.ty;
			case EExt(REDeref(inner)):
				var iTy = resolveExprTy(inner, fieldTypes, localTypes);
				if (iTy != null) {
					switch (iTy) {
						case TTyExt(RTRef(_, _, innerTy)): innerTy;
						case _: e.ty;
					}
				} else e.ty;
			case _:
				e.ty;
		};
	}

	static function canElideCopyClone(
		inner:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		outerTy:Null<TType<RustTyExt>>,
		copySet:Map<String, Bool>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		localTypes:Map<String, TType<RustTyExt>>,
		refNames:Map<String, Bool>,
		inMutRef:Bool
	):Bool {
		if (inMutRef) return false;
		return switch (inner.kind) {
			case EIdent(name):
				if (refNames.exists(name)) return false;
				var ty = localTypes.exists(name) ? localTypes.get(name) : (inner.ty != null ? inner.ty : outerTy);
				isOwnedValueCopyType(ty, copySet);
			case EField(_, _):
				var fTy = resolveExprTy(inner, fieldTypes, localTypes);
				fTy != null ? isOwnedValueCopyType(fTy, copySet) : isOwnedValueCopyType(outerTy, copySet);
			case EIndex(_, _):
				var elTy = resolveExprTy(inner, fieldTypes, localTypes);
				isOwnedValueCopyType(elTy != null ? elTy : outerTy, copySet);
			case ELit(_):
				true;
			case EQualifiedIdent(_, _):
				isOwnedValueCopyType(inner.ty != null ? inner.ty : outerTy, copySet);
			case _:
				false;
		};
	}

	static function applyCopyExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		copySet:Map<String, Bool>,
		fieldTypes:Map<String, TType<RustTyExt>>,
		localTypes:Map<String, TType<RustTyExt>>,
		refNames:Map<String, Bool>,
		inMutRef:Bool
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		if (e == null) return e;
		return switch (e.kind) {
			case EExt(REClone(inner)):
				if (canElideCopyClone(inner, e.ty, copySet, fieldTypes, localTypes, refNames, inMutRef)) {
					applyCopyExpr(inner, copySet, fieldTypes, localTypes, refNames, inMutRef);
				} else {
					CoreAst.mkExpr(EExt(REClone(applyCopyExpr(inner, copySet, fieldTypes, localTypes, refNames, false))), e.ty, e.span);
				}
			case ECall(TCTMethod(recv, "clone"), []) if (canElideCopyClone(recv, e.ty, copySet, fieldTypes, localTypes, refNames, inMutRef)):
				applyCopyExpr(recv, copySet, fieldTypes, localTypes, refNames, inMutRef);
			case ECall(target, args):
				var nt = switch (target) {
					case TCTMethod(r, m): TCTMethod(applyCopyExpr(r, copySet, fieldTypes, localTypes, refNames, false), m);
					case TCTClosure(fn): TCTClosure(applyCopyExpr(fn, copySet, fieldTypes, localTypes, refNames, false));
					case _: target;
				};
				CoreAst.mkExpr(ECall(nt, [for (a in args) applyCopyExpr(a, copySet, fieldTypes, localTypes, refNames, false)]), e.ty, e.span);
			case EField(r, n):
				CoreAst.mkExpr(EField(applyCopyExpr(r, copySet, fieldTypes, localTypes, refNames, inMutRef), n), e.ty, e.span);
			case EIndex(r, idx):
				CoreAst.mkExpr(EIndex(applyCopyExpr(r, copySet, fieldTypes, localTypes, refNames, inMutRef), applyCopyExpr(idx, copySet, fieldTypes, localTypes, refNames, false)), e.ty, e.span);
			case EUnary(op, o):
				CoreAst.mkExpr(EUnary(op, applyCopyExpr(o, copySet, fieldTypes, localTypes, refNames, inMutRef)), e.ty, e.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, applyCopyExpr(l, copySet, fieldTypes, localTypes, refNames, false), applyCopyExpr(r, copySet, fieldTypes, localTypes, refNames, false)), e.ty, e.span);
			case EArrayLit(elems):
				CoreAst.mkExpr(EArrayLit([for (el in elems) applyCopyExpr(el, copySet, fieldTypes, localTypes, refNames, false)]), e.ty, e.span);
			case ETupleLit(elems):
				CoreAst.mkExpr(ETupleLit([for (el in elems) applyCopyExpr(el, copySet, fieldTypes, localTypes, refNames, false)]), e.ty, e.span);
			case ERecordLit(tn, fields):
				CoreAst.mkExpr(ERecordLit(tn, [for (f in fields) {name: f.name, value: applyCopyExpr(f.value, copySet, fieldTypes, localTypes, refNames, false)}]), e.ty, e.span);
			case ECond(c, t, el):
				CoreAst.mkExpr(ECond(
					applyCopyExpr(c, copySet, fieldTypes, localTypes, refNames, false),
					applyCopyExpr(t, copySet, fieldTypes, localTypes, refNames, false),
					applyCopyExpr(el, copySet, fieldTypes, localTypes, refNames, false)
				), e.ty, e.span);
			case ECast(x, tt, ck):
				CoreAst.mkExpr(ECast(applyCopyExpr(x, copySet, fieldTypes, localTypes, refNames, false), tt, ck), e.ty, e.span);
			case EBlockExpr(stmts, tail):
				var bTypes = copyMap(localTypes);
				var bRefs = copyMap(refNames);
				var ns = applyCopyStmts(stmts, copySet, fieldTypes, bTypes, bRefs);
				var nt = tail != null ? applyCopyExpr(tail, copySet, fieldTypes, bTypes, bRefs, false) : null;
				CoreAst.mkExpr(EBlockExpr(ns, nt), e.ty, e.span);
			case EExt(RERef(isMut, inner)):
				CoreAst.mkExpr(EExt(RERef(isMut, applyCopyExpr(inner, copySet, fieldTypes, localTypes, refNames, isMut))), e.ty, e.span);
			case EExt(REDeref(inner)):
				CoreAst.mkExpr(EExt(REDeref(applyCopyExpr(inner, copySet, fieldTypes, localTypes, refNames, inMutRef))), e.ty, e.span);
			case EExt(RETryOp(inner)):
				CoreAst.mkExpr(EExt(RETryOp(applyCopyExpr(inner, copySet, fieldTypes, localTypes, refNames, false))), e.ty, e.span);
			case EExt(REVecMacro(elems)):
				CoreAst.mkExpr(EExt(REVecMacro([for (el in elems) applyCopyExpr(el, copySet, fieldTypes, localTypes, refNames, false)])), e.ty, e.span);
			case EExt(RESliceLit(elems)):
				CoreAst.mkExpr(EExt(RESliceLit([for (el in elems) applyCopyExpr(el, copySet, fieldTypes, localTypes, refNames, false)])), e.ty, e.span);
			case EExt(REFormatMacro(fmt, args)):
				CoreAst.mkExpr(EExt(REFormatMacro(fmt, [for (a in args) applyCopyExpr(a, copySet, fieldTypes, localTypes, refNames, false)])), e.ty, e.span);
			case EExt(REIfExpr(c, t, el)):
				CoreAst.mkExpr(EExt(REIfExpr(
					applyCopyExpr(c, copySet, fieldTypes, localTypes, refNames, false),
					applyCopyExpr(t, copySet, fieldTypes, localTypes, refNames, false),
					applyCopyExpr(el, copySet, fieldTypes, localTypes, refNames, false)
				)), e.ty, e.span);
			case EExt(REMatchArm(subj, arms)):
				var ns = applyCopyExpr(subj, copySet, fieldTypes, localTypes, refNames, false);
				var na = [];
				for (a in arms) {
					var aRefs = copyMap(refNames);
					var aTypes = copyMap(localTypes);
					var bNames:Array<String> = [];
					RustPatternUtil.collectPatternBindings(a.pat, bNames);
					for (bn in bNames) {
						aRefs.set(bn, true);
						aTypes.remove(bn);
					}
					na.push({
						pat: a.pat,
						guard: a.guard != null ? applyCopyExpr(a.guard, copySet, fieldTypes, aTypes, aRefs, false) : null,
						value: applyCopyExpr(a.value, copySet, fieldTypes, aTypes, aRefs, false)
					});
				}
				CoreAst.mkExpr(EExt(REMatchArm(ns, na)), e.ty, e.span);
			case EExt(REStructLit(tn, fields, spread)):
				CoreAst.mkExpr(EExt(REStructLit(
					tn,
					[for (f in fields) {name: f.name, value: applyCopyExpr(f.value, copySet, fieldTypes, localTypes, refNames, false)}],
					spread != null ? applyCopyExpr(spread, copySet, fieldTypes, localTypes, refNames, false) : null
				)), e.ty, e.span);
			case EExt(REPathCall(segs, args)):
				CoreAst.mkExpr(EExt(REPathCall(segs, [for (a in args) applyCopyExpr(a, copySet, fieldTypes, localTypes, refNames, false)])), e.ty, e.span);
			case EExt(REBoxNew(inner)):
				CoreAst.mkExpr(EExt(REBoxNew(applyCopyExpr(inner, copySet, fieldTypes, localTypes, refNames, false))), e.ty, e.span);
			case EExt(RERcRefCellNew(inner)):
				CoreAst.mkExpr(EExt(RERcRefCellNew(applyCopyExpr(inner, copySet, fieldTypes, localTypes, refNames, false))), e.ty, e.span);
			case EExt(REBorrowCall(recv, isMut)):
				CoreAst.mkExpr(EExt(REBorrowCall(applyCopyExpr(recv, copySet, fieldTypes, localTypes, refNames, isMut), isMut)), e.ty, e.span);
			case EExt(REMoveClosure(params, retType, body)):
				var cTypes = copyMap(localTypes);
				var cRefs = copyMap(refNames);
				for (p in params) {
					cTypes.set(p.name, p.ty);
					if (isRefLikeType(p.ty)) cRefs.set(p.name, true) else cRefs.remove(p.name);
				}
				CoreAst.mkExpr(EExt(REMoveClosure(params, retType, applyCopyStmts(body, copySet, fieldTypes, cTypes, cRefs))), e.ty, e.span);
			case EExt(REBorrowClosure(params, retType, body)):
				var cTypes = copyMap(localTypes);
				var cRefs = copyMap(refNames);
				for (p in params) {
					cTypes.set(p.name, p.ty);
					if (isRefLikeType(p.ty)) cRefs.set(p.name, true) else cRefs.remove(p.name);
				}
				CoreAst.mkExpr(EExt(REBorrowClosure(params, retType, applyCopyStmts(body, copySet, fieldTypes, cTypes, cRefs))), e.ty, e.span);
			case ELambda(params, retType, body):
				var cTypes = copyMap(localTypes);
				var cRefs = copyMap(refNames);
				for (p in params) {
					cTypes.set(p.name, p.ty);
					if (isRefLikeType(p.ty)) cRefs.set(p.name, true) else cRefs.remove(p.name);
				}
				var nb:TLambdaBody<RustStmtExt, RustExprExt, RustTyExt> = switch (body) {
					case TLBExpr(bx): TLBExpr(applyCopyExpr(bx, copySet, fieldTypes, cTypes, cRefs, false));
					case TLBBlock(bs): TLBBlock(applyCopyStmts(bs, copySet, fieldTypes, cTypes, cRefs));
				};
				CoreAst.mkExpr(ELambda(params, retType, nb), e.ty, e.span);
			case _: e;
		};
	}
}

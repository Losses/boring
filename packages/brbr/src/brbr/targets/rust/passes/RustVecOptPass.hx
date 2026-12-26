package brbr.targets.rust.passes;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

class RustVecOptPass {
	public static function run(prog:TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TProgram<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in prog.files) {
			files.push(runFile(f));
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

	public static function runFile(file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		var decls:Array<TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (d in file.decls) {
			decls.push(runDecl(d));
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

	public static function runStmts(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var minLen = new MinLenMap();
		return runStmtsWithState(stmts, minLen);
	}

	static function runDecl(decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt> {
		return switch (decl) {
			case DClass(s):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in s.methods) {
					methods.push(runFunc(m));
				}
				var staticMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sm in s.staticMethods) {
					staticMethods.push(runFunc(sm));
				}
				var ctor = s.ctor != null ? runFunc(s.ctor) : null;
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
					ctor: ctor,
					fields: s.fields,
					methods: methods,
					statics: s.statics,
					staticMethods: staticMethods,
					span: s.span
				});
			case DInterface(i):
				var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in i.methods) {
					methods.push(runFunc(m));
				}
				DInterface({
					fullName: i.fullName,
					name: i.name,
					visibility: i.visibility,
					typeParams: i.typeParams,
					superInterfaces: i.superInterfaces,
					fields: i.fields,
					methods: methods,
					span: i.span
				});
			case DEnum(_):
				decl;
			case DFunc(fn):
				DFunc(runFunc(fn));
			case DConst(_):
				decl;
			case DTypeAlias(_, _, _, _, _):
				decl;
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var newHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (h in helpers) {
					newHelpers.push(runFunc(h));
				}
				var newStatics:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (sh in staticHelpers) {
					newStatics.push(runFunc(sh));
				}
				var newCases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (c in cases) {
					newCases.push({
						suiteName: c.suiteName,
						name: c.name,
						returnsResult: c.returnsResult,
						body: runStmts(c.body),
						span: c.span
					});
				}
				DTestSuite(name, newHelpers, newStatics, newCases, span);
			case DExt(ext):
				DExt(runDeclExt(ext));
		};
	}

	static function runDeclExt(ext:RustDeclExt):RustDeclExt {
		return switch (ext) {
			case RDAttr(attr, inner):
				RDAttr(attr, runDecl(inner));
			case RDImplBlock(typeName, typeParams, methods, consts):
				var newMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					newMethods.push(runFunc(m));
				}
				RDImplBlock(typeName, typeParams, newMethods, consts);
			case RDTraitImpl(traitName, typeName, typeParams, methods):
				var newMethods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (m in methods) {
					newMethods.push(runFunc(m));
				}
				RDTraitImpl(traitName, typeName, typeParams, newMethods);
			case RDConstDecl(_, _, _, _) | RDStaticLazyLock(_, _, _, _, _) | RDModDecl(_, _) | RDManualEqHash(_, _, _) | RDImmutableRcStruct(_, _, _):
				ext;
		};
	}

	static function runFunc(fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>):TFunc<RustStmtExt, RustExprExt, RustTyExt> {
		var body = fn.body != null ? runStmts(fn.body) : null;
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

	static function runStmtsWithState(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		minLen:MinLenMap
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var i = 0;
		while (i < stmts.length) {
			var stmt = stmts[i];
			switch (stmt) {
				case SLocal(name, ty, mutability, init, span):
					var nextInit = init != null ? rewriteExpr(init, minLen) : null;
					if (nextInit != null && isEmptyVecExpr(nextInit) && i + 1 < stmts.length) {
						var straightLinePushCount = countLeadingPushes(stmts, i + 1, name);
						if (straightLinePushCount >= 2) {
							var capLit:TExpr<RustStmtExt, RustExprExt, RustTyExt> = CoreAst.mkExpr(
								ELit(TLInt(Std.string(straightLinePushCount), 32, true)),
								CoreAst.int32Type(),
								span
							);
							nextInit = CoreAst.mkExpr(EExt(REVecWithCapacity(capLit)), nextInit.ty, nextInit.span);
						} else {
							var cap = tryPromoteCapacity(name, stmts[i + 1], span);
							if (cap == null) {
								var skipped:Array<String> = [];
								var j = i + 1;
								while (j < stmts.length) {
									switch (stmts[j]) {
										case SLocal(other, _, _, oInit, _) if (other != name && (oInit == null || !exprMentionsIdent(oInit, name))):
											skipped.push(other);
											j++;
										case _:
											break;
									}
								}
								if (j > i + 1 && j < stmts.length) {
									var cand = tryPromoteCapacity(name, stmts[j], span);
									if (cand != null) {
										var usesSkipped = false;
										for (sn in skipped) {
											if (exprMentionsIdent(cand, sn)) {
												usesSkipped = true;
												break;
											}
										}
										if (!usesSkipped) {
											cap = cand;
										}
									}
								}
							}
							if (cap == null) {
								cap = tryPromoteWhileCapacity(name, stmts, i + 1, span);
							}
							if (cap != null) {
								nextInit = CoreAst.mkExpr(EExt(REVecWithCapacity(cap)), nextInit.ty, nextInit.span);
							}
						}
					}
					updateMinLenForInit(minLen, name, nextInit);
					out.push(SLocal(name, ty, mutability, nextInit, span));
				case SAssign(target, op, value, span):
					var nextTarget = rewriteExpr(target, minLen);
					var nextValue = rewriteExpr(value, minLen);
					switch (nextTarget.kind) {
						case EIdent(name):
							minLen.remove(name);
						case _:
					}
					out.push(SAssign(nextTarget, op, nextValue, span));
				case SExpr(expr, span):
					var nextExpr = rewriteExpr(expr, minLen);
					updateMinLenForExpr(minLen, nextExpr);
					out.push(SExpr(nextExpr, span));
				case SIf(cond, thenBranch, elseBranch, span):
					var nextCond = rewriteExpr(cond, minLen);
					var thenState = cloneMap(minLen);
					var nextThen = runStmtsWithState(thenBranch, thenState);
					var nextElse:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
					var elseState = cloneMap(minLen);
					if (elseBranch != null) {
						nextElse = runStmtsWithState(elseBranch, elseState);
					}
					invalidateDivergent(minLen, thenState);
					if (elseBranch != null) {
						invalidateDivergent(minLen, elseState);
					}
					out.push(SIf(nextCond, nextThen, nextElse, span));
				case SWhile(cond, body, span):
					var nextCond = rewriteExpr(cond, minLen);
					var bodyMut = collectMutatedVecs(body);
					invalidateList(minLen, bodyMut);
					var bodyState = cloneMap(minLen);
					var nextBody = runStmtsWithState(body, bodyState);
					invalidateList(minLen, bodyMut);
					out.push(SWhile(nextCond, nextBody, span));
				case SDoWhile(body, cond, span):
					var bodyMut = collectMutatedVecs(body);
					invalidateList(minLen, bodyMut);
					var bodyState = cloneMap(minLen);
					var nextBody = runStmtsWithState(body, bodyState);
					var nextCond = rewriteExpr(cond, minLen);
					invalidateList(minLen, bodyMut);
					out.push(SDoWhile(nextBody, nextCond, span));
				case SForIter(itemName, iter, body, span):
					var nextIter = rewriteExpr(iter, minLen);
					var bodyMut = collectMutatedVecs(body);
					invalidateList(minLen, bodyMut);
					var bodyState = cloneMap(minLen);
					var nextBody = runStmtsWithState(body, bodyState);
					invalidateList(minLen, bodyMut);
					out.push(SForIter(itemName, nextIter, nextBody, span));
				case SForRange(itemName, start, end, inclusive, body, span):
					var nextStart = rewriteExpr(start, minLen);
					var nextEnd = rewriteExpr(end, minLen);
					var bodyMut = collectMutatedVecs(body);
					invalidateList(minLen, bodyMut);
					var bodyState = cloneMap(minLen);
					var nextBody = runStmtsWithState(body, bodyState);
					invalidateList(minLen, bodyMut);
					out.push(SForRange(itemName, nextStart, nextEnd, inclusive, nextBody, span));
				case SSwitch(subject, arms, defaultArm, span):
					var nextSubj = rewriteExpr(subject, minLen);
					var nextArms:Array<TSwitchArm<RustStmtExt, RustExprExt, RustTyExt>> = [];
					for (a in arms) {
						var armState = cloneMap(minLen);
						var nextGuard = a.guard != null ? rewriteExpr(a.guard, armState) : null;
						var nextArmBody = runStmtsWithState(a.body, armState);
						invalidateDivergent(minLen, armState);
						nextArms.push({
							pattern: a.pattern,
							guard: nextGuard,
							body: nextArmBody
						});
					}
					var nextDefault:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>> = null;
					if (defaultArm != null) {
						var defState = cloneMap(minLen);
						nextDefault = runStmtsWithState(defaultArm, defState);
						invalidateDivergent(minLen, defState);
					}
					out.push(SSwitch(nextSubj, nextArms, nextDefault, span));
				case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
					var tryState = cloneMap(minLen);
					var nextTry = runStmtsWithState(tryBody, tryState);
					var catchState = cloneMap(minLen);
					var nextCatch = runStmtsWithState(catchBody, catchState);
					invalidateDivergent(minLen, tryState);
					invalidateDivergent(minLen, catchState);
					var nextFinally = finallyBody != null ? runStmtsWithState(finallyBody, minLen) : null;
					out.push(STryCatch(nextTry, errName, catchType, nextCatch, nextFinally, span));
				case SReturn(value, span):
					var nextVal = value != null ? rewriteExpr(value, minLen) : null;
					out.push(SReturn(nextVal, span));
				case SThrow(value, span):
					out.push(SThrow(rewriteExpr(value, minLen), span));
				case SBreak(_) | SContinue(_) | SComment(_):
					out.push(stmt);
				case SBlock(blockStmts, span):
					var blockState = cloneMap(minLen);
					var nextBlock = runStmtsWithState(blockStmts, blockState);
					invalidateDivergent(minLen, blockState);
					out.push(SBlock(nextBlock, span));
				case SExt(ext):
					out.push(SExt(runStmtExt(ext, minLen)));
			}
			i++;
		}
		return out;
	}

	static function runStmtExt(ext:RustStmtExt, minLen:MinLenMap):RustStmtExt {
		return switch (ext) {
			case RSLetElse(pattern, init, elseBody):
				var nextInit = rewriteExpr(init, minLen);
				var elseState = cloneMap(minLen);
				var nextElse = runStmtsWithState(elseBody, elseState);
				invalidateDivergent(minLen, elseState);
				RSLetElse(pattern, nextInit, nextElse);
			case RSMatchArmBlock(pattern, guard, body):
				var armState = cloneMap(minLen);
				var nextGuard = guard != null ? rewriteExpr(guard, armState) : null;
				var nextBody = runStmtsWithState(body, armState);
				invalidateDivergent(minLen, armState);
				RSMatchArmBlock(pattern, nextGuard, nextBody);
			case RSMutAssign(target, value):
				var nextTarget = rewriteExpr(target, minLen);
				var nextValue = rewriteExpr(value, minLen);
				switch (nextTarget.kind) {
					case EIdent(name):
						minLen.remove(name);
					case _:
				}
				RSMutAssign(nextTarget, nextValue);
			case RSLoop(body):
				var bodyMut = collectMutatedVecs(body);
				invalidateList(minLen, bodyMut);
				var bodyState = cloneMap(minLen);
				var nextBody = runStmtsWithState(body, bodyState);
				invalidateList(minLen, bodyMut);
				RSLoop(nextBody);
			case RSExprTail(expr):
				RSExprTail(rewriteExpr(expr, minLen));
			case RSThrowPanic(value):
				RSThrowPanic(rewriteExpr(value, minLen));
			case RSTryCatchPanic(tryBody, errName, catchType, catchBody):
				var nextTry = runStmtsWithState(tryBody, cloneMap(minLen));
				var nextCatch = runStmtsWithState(catchBody, cloneMap(minLen));
				RSTryCatchPanic(nextTry, errName, catchType, nextCatch);
			case RSTryCatchMultiPanic(tryBody, catches):
				var nextTry = runStmtsWithState(tryBody, cloneMap(minLen));
				var nextCatches = [];
				for (c in catches) {
					nextCatches.push({errName: c.errName, catchType: c.catchType, body: runStmtsWithState(c.body, cloneMap(minLen))});
				}
				RSTryCatchMultiPanic(nextTry, nextCatches);
		};
	}

	static function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		minLen:MinLenMap
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var kind = switch (e.kind) {
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				e.kind;
			case EField(recv, name):
				EField(rewriteExpr(recv, minLen), name);
			case EIndex(recv, index):
				EIndex(rewriteExpr(recv, minLen), rewriteExpr(index, minLen));
			case ECall(target, args):
				var newArgs:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (a in args) {
					newArgs.push(rewriteExpr(a, minLen));
				}
				switch (target) {
					case TCTFreeFunc(fnName, _):
						if ((fnName == "boring_vec_get_checked" || fnName == "vec_get_checked") && newArgs.length == 2) {
							if (isInBoundsConstIndex(newArgs[0], newArgs[1], minLen)) {
								return CoreAst.mkExpr(EIndex(newArgs[0], newArgs[1]), e.ty, e.span);
							}
						}
						ECall(target, newArgs);
					case TCTMethod(recv, name):
						var newRecv = rewriteExpr(recv, minLen);
						ECall(TCTMethod(newRecv, name), newArgs);
					case TCTStaticMethod(_, _) | TCTNew(_, _):
						ECall(target, newArgs);
					case TCTClosure(callee):
						ECall(TCTClosure(rewriteExpr(callee, minLen)), newArgs);
				}
			case EUnary(op, operand):
				EUnary(op, rewriteExpr(operand, minLen));
			case EBinary(op, left, right):
				EBinary(op, rewriteExpr(left, minLen), rewriteExpr(right, minLen));
			case EArrayLit(elems):
				EArrayLit(rewriteExprArray(elems, minLen));
			case ETupleLit(elems):
				ETupleLit(rewriteExprArray(elems, minLen));
			case ERecordLit(typeName, fields):
				var newFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) {
					newFields.push({name: f.name, value: rewriteExpr(f.value, minLen)});
				}
				ERecordLit(typeName, newFields);
			case ECond(cond, thenExpr, elseExpr):
				ECond(rewriteExpr(cond, minLen), rewriteExpr(thenExpr, minLen), rewriteExpr(elseExpr, minLen));
			case ECast(expr, targetType, castKind):
				ECast(rewriteExpr(expr, minLen), targetType, castKind);
			case ELambda(params, retType, body):
				var newBody = switch (body) {
					case TLBExpr(be):
						TLBExpr(rewriteExpr(be, cloneMap(minLen)));
					case TLBBlock(bStmts):
						TLBBlock(runStmtsWithState(bStmts, cloneMap(minLen)));
				};
				ELambda(params, retType, newBody);
			case EBlockExpr(stmts, tail):
				var blockState = cloneMap(minLen);
				var newStmts = runStmtsWithState(stmts, blockState);
				var newTail = tail != null ? rewriteExpr(tail, blockState) : null;
				EBlockExpr(newStmts, newTail);
			case EExt(ext):
				EExt(rewriteExprExt(ext, minLen));
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}

	static function rewriteExprExt(ext:RustExprExt, minLen:MinLenMap):RustExprExt {
		return switch (ext) {
			case RERef(isMut, inner):
				RERef(isMut, rewriteExpr(inner, minLen));
			case REDeref(inner):
				REDeref(rewriteExpr(inner, minLen));
			case REClone(inner):
				REClone(rewriteExpr(inner, minLen));
			case REMoveClosure(params, retType, body):
				REMoveClosure(params, retType, runStmtsWithState(body, cloneMap(minLen)));
			case REBorrowClosure(params, retType, body):
				REBorrowClosure(params, retType, runStmtsWithState(body, cloneMap(minLen)));
			case RETryOp(inner):
				RETryOp(rewriteExpr(inner, minLen));
			case RERcRefCellNew(inner):
				RERcRefCellNew(rewriteExpr(inner, minLen));
			case REBorrowCall(recv, isMut):
				REBorrowCall(rewriteExpr(recv, minLen), isMut);
			case REVecMacro(elems):
				REVecMacro(rewriteExprArray(elems, minLen));
			case RESliceLit(elems):
				RESliceLit(rewriteExprArray(elems, minLen));
			case REVecWithCapacity(cap):
				REVecWithCapacity(rewriteExpr(cap, minLen));
			case REFormatMacro(fmt, args):
				REFormatMacro(fmt, rewriteExprArray(args, minLen));
			case REMatchArm(subject, arms):
				var newSubj = rewriteExpr(subject, minLen);
				var newArms:Array<{pat:TPattern<RustStmtExt, RustExprExt, RustTyExt>, guard:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (a in arms) {
					var armState = cloneMap(minLen);
					var newGuard = a.guard != null ? rewriteExpr(a.guard, armState) : null;
					newArms.push({pat: a.pat, guard: newGuard, value: rewriteExpr(a.value, armState)});
				}
				REMatchArm(newSubj, newArms);
			case REIfExpr(cond, thenExpr, elseExpr):
				REIfExpr(rewriteExpr(cond, minLen), rewriteExpr(thenExpr, cloneMap(minLen)), rewriteExpr(elseExpr, cloneMap(minLen)));
			case REStructLit(typeName, fields, spread):
				var newFields:Array<{name:String, value:TExpr<RustStmtExt, RustExprExt, RustTyExt>}> = [];
				for (f in fields) {
					newFields.push({name: f.name, value: rewriteExpr(f.value, minLen)});
				}
				var newSpread = spread != null ? rewriteExpr(spread, minLen) : null;
				REStructLit(typeName, newFields, newSpread);
			case REPathCall(segments, args):
				REPathCall(segments, rewriteExprArray(args, minLen));
			case REUnsafe(body):
				REUnsafe(runStmtsWithState(body, cloneMap(minLen)));
			case REBoxNew(inner):
				REBoxNew(rewriteExpr(inner, minLen));
			case REStructEnumMatch(subject, arms):
				var nextSubj = rewriteExpr(subject, minLen);
				var nextArms:Array<RustStructEnumArm> = [];
				for (arm in arms) {
					nextArms.push({
						enumName: arm.enumName,
						variantName: arm.variantName,
						fields: arm.fields,
						isWildcard: arm.isWildcard,
						value: rewriteExpr(arm.value, cloneMap(minLen))
					});
				}
				REStructEnumMatch(nextSubj, nextArms);
			case REStaticMutexGet(name):
				REStaticMutexGet(name);
			case REStaticMutexSet(name, value):
				REStaticMutexSet(name, rewriteExpr(value, minLen));
			case REBlockUnit(stmts):
				REBlockUnit(runStmtsWithState(stmts, cloneMap(minLen)));
		};
	}

	static function rewriteExprArray(
		elems:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>,
		minLen:MinLenMap
	):Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var out:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (el in elems) {
			out.push(rewriteExpr(el, minLen));
		}
		return out;
	}

	static function isEmptyVecExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EArrayLit(elems): elems.length == 0;
			case EExt(REVecMacro(elems)): elems.length == 0;
			case ECall(TCTNew(typeName, _), args) if (args.length == 0):
				typeName == "Vec" || typeName == "std::vec::Vec";
			case EExt(REPathCall(segs, args)) if (args.length == 0):
				(segs.length == 2 && segs[0] == "Vec" && segs[1] == "new")
				|| (segs.length == 4 && segs[0] == "std" && segs[1] == "vec" && segs[2] == "Vec" && segs[3] == "new");
			case _: false;
		};
	}

	static function countLeadingPushes(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		vecName:String
	):Int {
		var count = 0;
		var j = startIdx;
		while (j < stmts.length) {
			switch (stmts[j]) {
				case SExpr(e, _):
					switch (e.kind) {
						case ECall(TCTMethod(recv, "push"), args) if (args.length == 1 && isIdentExpr(recv, vecName)):
							count++;
						case _:
							break;
					}
				case _:
					break;
			}
			j++;
		}
		return count;
	}

	static function tryPromoteCapacity(
		vecName:String,
		nextStmt:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		span:bir.IrAst.IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (nextStmt) {
			case SForRange(_, start, end, inclusive, body, _):
				if (!exprMentionsIdent(start, vecName)
					&& !exprMentionsIdent(end, vecName)
					&& bodyUnconditionallyPushesTo(body, vecName)) {
					var spanLen:TExpr<RustStmtExt, RustExprExt, RustTyExt> = if (isZeroIntLit(start)) {
						end;
					} else {
						CoreAst.mkExpr(EBinary(TBSub, end, start), end.ty, span);
					};
					if (inclusive) {
						var oneLit = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), span);
						CoreAst.mkExpr(EBinary(TBAdd, spanLen, oneLit), end.ty, span);
					} else {
						spanLen;
					}
				} else {
					null;
				}
			case SForIter(_, src, body, _):
				if (!exprMentionsIdent(src, vecName) && bodyUnconditionallyPushesTo(body, vecName)) {
					CoreAst.mkExpr(ECall(TCTMethod(src, "len"), []), CoreAst.uint64Type(), span);
				} else {
					null;
				}
			case _:
				null;
		};
	}

	static function tryPromoteWhileCapacity(
		vecName:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		span:bir.IrAst.IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (startIdx + 1 >= stmts.length) {
			return null;
		}
		var counterName:Null<String> = null;
		var startExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		switch (stmts[startIdx]) {
			case SLocal(n, _, _, init, _) if (n != vecName && init != null && !exprMentionsIdent(init, vecName)):
				counterName = n;
				startExpr = init;
			case _:
				return null;
		}
		return switch (stmts[startIdx + 1]) {
			case SWhile(cond, body, _):
				var bound = matchWhileCounterBound(cond, counterName);
				if (bound == null
					|| exprMentionsIdent(bound.end, vecName)
					|| exprMentionsIdent(bound.end, counterName)
					|| !bodyUnconditionallyPushesTo(body, vecName)
					|| !bodyIncrementsCounterByOne(body, counterName)) {
					null;
				} else {
					var spanLen:TExpr<RustStmtExt, RustExprExt, RustTyExt> = if (isZeroIntLit(startExpr)) {
						bound.end;
					} else {
						CoreAst.mkExpr(EBinary(TBSub, bound.end, startExpr), bound.end.ty, span);
					};
					if (bound.inclusive) {
						var oneLit = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), CoreAst.int32Type(), span);
						CoreAst.mkExpr(EBinary(TBAdd, spanLen, oneLit), bound.end.ty, span);
					} else {
						spanLen;
					}
				}
			case _:
				null;
		};
	}

	static function matchWhileCounterBound(
		cond:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		counterName:String
	):Null<{end:TExpr<RustStmtExt, RustExprExt, RustTyExt>, inclusive:Bool}> {
		return switch (cond.kind) {
			case EBinary(TBLt, left, right) if (isIdentExpr(left, counterName)):
				{end: right, inclusive: false};
			case EBinary(TBLtEq, left, right) if (isIdentExpr(left, counterName)):
				{end: right, inclusive: true};
			case _:
				null;
		};
	}

	static function bodyIncrementsCounterByOne(
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		counterName:String
	):Bool {
		if (body.length == 0) {
			return false;
		}
		var sawInc = false;
		for (s in body) {
			switch (s) {
				case SAssign(target, op, value, _) if (isIdentExpr(target, counterName)):
					var isAddOne = (op == TBAdd && isOneIntLit(value))
						|| (op == null && switch (value.kind) {
							case EBinary(TBAdd, l, r): (isIdentExpr(l, counterName) && isOneIntLit(r)) || (isOneIntLit(l) && isIdentExpr(r, counterName));
							case _: false;
						});
					if (!isAddOne) return false;
					sawInc = true;
				case SExt(RSMutAssign(target, value)) if (isIdentExpr(target, counterName)):
					var isAddOne = switch (value.kind) {
						case EBinary(TBAdd, l, r): (isIdentExpr(l, counterName) && isOneIntLit(r)) || (isOneIntLit(l) && isIdentExpr(r, counterName));
						case _: false;
					};
					if (!isAddOne) return false;
					sawInc = true;
				case SExpr(e, _):
					switch (e.kind) {
						case EBlockExpr(inner, _) if (bodyIncrementsCounterByOne(inner, counterName)):
							sawInc = true;
						case _:
					}
				case SIf(_, thenB, elseB, _):
					if (bodyMentionsAssignTo(thenB, counterName) || (elseB != null && bodyMentionsAssignTo(elseB, counterName))) {
						return false;
					}
				case SWhile(_, inner, _) | SDoWhile(inner, _, _) | SForIter(_, _, inner, _) | SForRange(_, _, _, _, inner, _) | SBlock(inner, _):
					if (bodyMentionsAssignTo(inner, counterName)) {
						return false;
					}
				case _:
			}
		}
		return sawInc;
	}

	static function isOneIntLit(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLInt(v, _, _)): v == "1";
			case _: false;
		};
	}

	static function bodyMentionsAssignTo(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SAssign(t, _, _, _) if (isIdentExpr(t, name)): return true;
				case SExt(RSMutAssign(t, _)) if (isIdentExpr(t, name)): return true;
				case SIf(_, th, el, _):
					if (bodyMentionsAssignTo(th, name) || (el != null && bodyMentionsAssignTo(el, name))) return true;
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _) | SBlock(b, _):
					if (bodyMentionsAssignTo(b, name)) return true;
				case _:
			}
		}
		return false;
	}

	static function bodyUnconditionallyPushesTo(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, vecName:String):Bool {
		var sawPush = false;
		var i = 0;
		while (i < body.length) {
			var s = body[i];
			switch (s) {
				case SExpr(e, _):
					if (isPushCallOn(e, vecName)) {
						sawPush = true;
					} else if (isShrinkingOrUnknownVecCall(e, vecName)) {
						return false;
					}
				case SAssign(target, _, _, _):
					if (isIdentExpr(target, vecName)) {
						return false;
					}
				case SExt(RSMutAssign(target, _)):
					if (isIdentExpr(target, vecName)) {
						return false;
					}
				case SBreak(_) | SContinue(_) | SReturn(_, _) | SThrow(_, _):
					if (!sawPush) {
						return false;
					}
				case SIf(_, thenBranch, elseBranch, _):
					if (elseBranch != null
						&& bodyUnconditionallyPushesTo(thenBranch, vecName)
						&& bodyUnconditionallyPushesTo(elseBranch, vecName)) {
						sawPush = true;
					} else {
						var muts = collectMutatedVecs(thenBranch);
						if (containsStr(muts, vecName)) {
							return false;
						}
						if (elseBranch != null && containsStr(collectMutatedVecs(elseBranch), vecName)) {
							return false;
						}
					}
				case SWhile(_, inner, _) | SDoWhile(inner, _, _) | SForIter(_, _, inner, _) | SForRange(_, _, _, _, inner, _) | SBlock(inner, _):
					if (containsStr(collectMutatedVecs(inner), vecName)) {
						return false;
					}
				case SSwitch(_, arms, defaultArm, _):
					var allPush = defaultArm != null && bodyUnconditionallyPushesTo(defaultArm, vecName);
					if (allPush) {
						for (a in arms) {
							if (!bodyUnconditionallyPushesTo(a.body, vecName)) {
								allPush = false;
								break;
							}
						}
					}
					if (allPush) {
						sawPush = true;
					} else {
						for (a in arms) {
							if (containsStr(collectMutatedVecs(a.body), vecName)) {
								return false;
							}
						}
						if (defaultArm != null && containsStr(collectMutatedVecs(defaultArm), vecName)) {
							return false;
						}
					}
				case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
					if (containsStr(collectMutatedVecs(tryBody), vecName)
						|| containsStr(collectMutatedVecs(catchBody), vecName)
						|| (finallyBody != null && containsStr(collectMutatedVecs(finallyBody), vecName))) {
						return false;
					}
				case SExt(RSLoop(inner)):
					if (containsStr(collectMutatedVecs(inner), vecName)) {
						return false;
					}
				case SLocal(_, _, _, _, _) | SComment(_) | SExt(_):
			}
			i++;
		}
		return sawPush;
	}

	static function isPushCallOn(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, vecName:String):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, "push"), _):
				isIdentExpr(recv, vecName);
			case _:
				false;
		};
	}

	static function isShrinkingOrUnknownVecCall(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, vecName:String):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, name), _):
				isIdentExpr(recv, vecName) && isLengthChangingMethod(name);
			case _:
				false;
		};
	}

	static function isLengthChangingMethod(name:String):Bool {
		return name == "pop"
			|| name == "clear"
			|| name == "truncate"
			|| name == "resize"
			|| name == "retain"
			|| name == "remove"
			|| name == "swap_remove"
			|| name == "drain"
			|| name == "split_off"
			|| name == "append";
	}

	static function isIdentExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name;
			case _: false;
		};
	}

	static function isZeroIntLit(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLInt(value, _, _)): value == "0";
			case _: false;
		};
	}

	static function parseNonNegConstInt(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<Int> {
		return switch (e.kind) {
			case ELit(TLInt(value, _, _)):
				var v = Std.parseInt(value);
				if (v != null && v >= 0) v else null;
			case _:
				null;
		};
	}

	static function isInBoundsConstIndex(
		vecExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		idxExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		minLen:MinLenMap
	):Bool {
		return switch (vecExpr.kind) {
			case EIdent(name):
				if (!minLen.exists(name)) {
					false;
				} else {
					var len = minLen.get(name);
					var idx = parseNonNegConstInt(idxExpr);
					idx != null && len != null && idx >= 0 && idx < len;
				}
			case _:
				false;
		};
	}

	static function updateMinLenForInit(
		minLen:MinLenMap,
		name:String,
		init:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		if (init == null) {
			minLen.remove(name);
			return;
		}
		switch (init.kind) {
			case EArrayLit(elems):
				minLen.set(name, elems.length);
			case EExt(REVecMacro(elems)):
				minLen.set(name, elems.length);
			case EExt(REVecWithCapacity(_)):
				minLen.set(name, 0);
			case _:
				minLen.remove(name);
		}
	}

	static function updateMinLenForExpr(minLen:MinLenMap, e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (e.kind) {
			case ECall(TCTMethod(recv, name), args):
				switch (recv.kind) {
					case EIdent(vecName):
						if (name == "push") {
							if (minLen.exists(vecName)) {
								var cur = minLen.get(vecName);
								if (cur != null) {
									minLen.set(vecName, cur + 1);
								}
							}
						} else if (name == "pop") {
							if (minLen.exists(vecName)) {
								var cur = minLen.get(vecName);
								if (cur != null && cur > 0) {
									minLen.set(vecName, cur - 1);
								} else {
									minLen.remove(vecName);
								}
							}
						} else if (name == "clear") {
							minLen.set(vecName, 0);
						} else if (name == "truncate") {
							if (args.length == 1 && minLen.exists(vecName)) {
								var k = parseNonNegConstInt(args[0]);
								var cur = minLen.get(vecName);
								if (k != null && cur != null) {
									minLen.set(vecName, k < cur ? k : cur);
								} else {
									minLen.remove(vecName);
								}
							} else {
								minLen.remove(vecName);
							}
						} else if (isLengthChangingMethod(name)) {
							minLen.remove(vecName);
						}
					case _:
				}
			case _:
		}
	}

	static function collectMutatedVecs(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<String> {
		var out:Array<String> = [];
		for (s in stmts) {
			switch (s) {
				case SAssign(target, _, _, _):
					switch (target.kind) {
						case EIdent(name): pushUnique(out, name);
						case _:
					}
				case SExpr(e, _):
					switch (e.kind) {
						case ECall(TCTMethod(recv, name), _):
							if (name == "push" || isLengthChangingMethod(name)) {
								switch (recv.kind) {
									case EIdent(v): pushUnique(out, v);
									case _:
								}
							}
						case _:
					}
				case SIf(_, t, e, _):
					addAllUnique(out, collectMutatedVecs(t));
					if (e != null) {
						addAllUnique(out, collectMutatedVecs(e));
					}
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _) | SBlock(b, _):
					addAllUnique(out, collectMutatedVecs(b));
				case SSwitch(_, arms, def, _):
					for (a in arms) {
						addAllUnique(out, collectMutatedVecs(a.body));
					}
					if (def != null) {
						addAllUnique(out, collectMutatedVecs(def));
					}
				case STryCatch(tb, _, _, cb, fb, _):
					addAllUnique(out, collectMutatedVecs(tb));
					addAllUnique(out, collectMutatedVecs(cb));
					if (fb != null) {
						addAllUnique(out, collectMutatedVecs(fb));
					}
				case SExt(RSMutAssign(target, _)):
					switch (target.kind) {
						case EIdent(name): pushUnique(out, name);
						case _:
					}
				case SExt(RSLoop(b)):
					addAllUnique(out, collectMutatedVecs(b));
				case SExt(RSLetElse(_, _, eb)):
					addAllUnique(out, collectMutatedVecs(eb));
				case SExt(RSMatchArmBlock(_, _, b)):
					addAllUnique(out, collectMutatedVecs(b));
				case SExt(RSThrowPanic(_)):
				case SExt(RSTryCatchPanic(tb, _, _, cb)):
					addAllUnique(out, collectMutatedVecs(tb));
					addAllUnique(out, collectMutatedVecs(cb));
				case SExt(RSTryCatchMultiPanic(tb, catches)):
					addAllUnique(out, collectMutatedVecs(tb));
					for (c in catches) {
						addAllUnique(out, collectMutatedVecs(c.body));
					}
				case SLocal(_, _, _, _, _) | SReturn(_, _) | SThrow(_, _) | SBreak(_) | SContinue(_) | SComment(_) | SExt(RSExprTail(_)):
			}
		}
		return out;
	}

	static function exprMentionsIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case ELit(_) | EQualifiedIdent(_, _):
				false;
			case EIdent(n):
				n == name;
			case EField(recv, _):
				exprMentionsIdent(recv, name);
			case EIndex(recv, idx):
				exprMentionsIdent(recv, name) || exprMentionsIdent(idx, name);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprMentionsIdent(recv, name);
					case TCTClosure(callee): exprMentionsIdent(callee, name);
					case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): false;
				};
				if (hit) {
					true;
				} else {
					var found = false;
					for (a in args) {
						if (exprMentionsIdent(a, name)) {
							found = true;
							break;
						}
					}
					found;
				}
			case EUnary(_, op):
				exprMentionsIdent(op, name);
			case EBinary(_, l, r):
				exprMentionsIdent(l, name) || exprMentionsIdent(r, name);
			case EArrayLit(elems) | ETupleLit(elems):
				var found = false;
				for (el in elems) {
					if (exprMentionsIdent(el, name)) {
						found = true;
						break;
					}
				}
				found;
			case ERecordLit(_, fields):
				var found = false;
				for (f in fields) {
					if (exprMentionsIdent(f.value, name)) {
						found = true;
						break;
					}
				}
				found;
			case ECond(c, t, el):
				exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(el, name);
			case ECast(ex, _, _):
				exprMentionsIdent(ex, name);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): exprMentionsIdent(be, name);
					case TLBBlock(_): true;
				}
			case EBlockExpr(_, tail):
				tail != null && exprMentionsIdent(tail, name);
			case EExt(ext):
				switch (ext) {
					case RERef(_, i) | REDeref(i) | REClone(i) | RETryOp(i) | RERcRefCellNew(i) | REBorrowCall(i, _) | REVecWithCapacity(i):
						exprMentionsIdent(i, name);
					case REVecMacro(elems) | RESliceLit(elems) | REFormatMacro(_, elems) | REPathCall(_, elems):
						var found = false;
						for (el in elems) {
							if (exprMentionsIdent(el, name)) {
								found = true;
								break;
							}
						}
						found;
					case REIfExpr(c, t, el):
						exprMentionsIdent(c, name) || exprMentionsIdent(t, name) || exprMentionsIdent(el, name);
					case REMatchArm(s, _):
						exprMentionsIdent(s, name);
					case REStructLit(_, fields, spread):
						var found = spread != null && exprMentionsIdent(spread, name);
						if (!found) {
							for (f in fields) {
								if (exprMentionsIdent(f.value, name)) {
									found = true;
									break;
								}
							}
						}
						found;
					case REMoveClosure(_, _, _) | REBorrowClosure(_, _, _) | REUnsafe(_) | REBlockUnit(_):
						true;
					case REBoxNew(inner) | REStaticMutexSet(_, inner):
						exprMentionsIdent(inner, name);
					case REStaticMutexGet(_):
						false;
					case REStructEnumMatch(subject, arms):
						var hit = exprMentionsIdent(subject, name);
						if (!hit) {
							for (arm in arms) {
								if (exprMentionsIdent(arm.value, name)) {
									hit = true;
									break;
								}
							}
						}
						hit;
				}
		};
	}

	static function cloneMap(src:MinLenMap):MinLenMap {
		var dst = new MinLenMap();
		for (k in src.keys()) {
			var v = src.get(k);
			if (v != null) {
				dst.set(k, v);
			}
		}
		return dst;
	}

	static function invalidateDivergent(outer:MinLenMap, inner:MinLenMap):Void {
		var toRemove:Array<String> = [];
		for (k in outer.keys()) {
			if (!inner.exists(k) || inner.get(k) != outer.get(k)) {
				toRemove.push(k);
			}
		}
		for (k in toRemove) {
			outer.remove(k);
		}
	}

	static function invalidateList(map:MinLenMap, names:Array<String>):Void {
		for (n in names) {
			map.remove(n);
		}
	}

	static function pushUnique(arr:Array<String>, item:String):Void {
		if (!containsStr(arr, item)) {
			arr.push(item);
		}
	}

	static function addAllUnique(dst:Array<String>, src:Array<String>):Void {
		for (s in src) {
			pushUnique(dst, s);
		}
	}

	static function containsStr(arr:Array<String>, item:String):Bool {
		for (s in arr) {
			if (s == item) {
				return true;
			}
		}
		return false;
	}
}

private class MinLenMap {
	final keyList:Array<String>;
	final valList:Array<Int>;

	public function new() {
		keyList = [];
		valList = [];
	}

	function indexOf(key:String):Int {
		var i = 0;
		while (i < keyList.length) {
			if (keyList[i] == key) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	public function exists(key:String):Bool {
		return indexOf(key) >= 0;
	}

	public function get(key:String):Null<Int> {
		var idx = indexOf(key);
		if (idx < 0) {
			return null;
		}
		return valList[idx];
	}

	public function set(key:String, value:Int):Void {
		var idx = indexOf(key);
		if (idx >= 0) {
			valList[idx] = value;
		} else {
			keyList.push(key);
			valList.push(value);
		}
	}

	public function remove(key:String):Void {
		var idx = indexOf(key);
		if (idx >= 0) {
			var last = keyList.length - 1;
			if (idx != last) {
				keyList[idx] = keyList[last];
				valList[idx] = valList[last];
			}
			keyList.pop();
			valList.pop();
		}
	}

	public function keys():Array<String> {
		var out:Array<String> = [];
		var i = 0;
		while (i < keyList.length) {
			out.push(keyList[i]);
			i = i + 1;
		}
		return out;
	}
}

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
			var fusedGroupPush = tryFuseSortedMapGroupPush(stmts, i);
			if (fusedGroupPush != null) {
				out.push(fusedGroupPush);
				i += 4;
				continue;
			}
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
					var clonePushSrc = (nextInit != null && isOwnedVecType(ty) && i + 1 < stmts.length) ? extractPureVecCloneSrc(nextInit) : null;
					if (clonePushSrc != null && exprMentionsIdent(clonePushSrc, name)) {
						clonePushSrc = null;
					}
					var clonePushCount = clonePushSrc != null ? countLeadingPushes(stmts, i + 1, name) : 0;
					if (clonePushSrc != null && clonePushCount >= 1) {
						var usizeTy:TType<RustTyExt> = TTyNamed("", "usize", []);
						var srcLen = CoreAst.mkExpr(ECall(TCTMethod(clonePushSrc, "len"), []), usizeTy, span);
						var addLit = CoreAst.mkExpr(ELit(TLInt(Std.string(clonePushCount), 32, true)), CoreAst.int32Type(), span);
						var addCast = CoreAst.mkExpr(ECast(addLit, usizeTy, TCNumeric), usizeTy, span);
						var capExpr = CoreAst.mkExpr(ECall(TCTMethod(srcLen, "saturating_add"), [addCast]), usizeTy, span);
						var withCapCall = CoreAst.mkExpr(EExt(REPathCall(["Vec", "with_capacity"], [capExpr])), nextInit.ty, span);
						out.push(SLocal(name, ty, mutability, withCapCall, span));
						var vecIdent = CoreAst.mkExpr(EIdent(name), ty, span);
						var srcSlice = CoreAst.mkExpr(ECall(TCTMethod(clonePushSrc, "as_slice"), []), null, span);
						var extendCall = CoreAst.mkExpr(ECall(TCTMethod(vecIdent, "extend_from_slice"), [srcSlice]), CoreAst.voidType(), span);
						out.push(SExpr(extendCall, span));
					} else {
						out.push(SLocal(name, ty, mutability, nextInit, span));
					}
					if (nextInit != null && isSortedTableBuilderInit(nextInit) && i + 1 < stmts.length) {
						var bCap = tryPromoteSortedBuilderReserve(name, stmts, i + 1, span);
						if (bCap != null) {
							var bIdent = CoreAst.mkExpr(EIdent(name), ty, span);
							var reserveCall = CoreAst.mkExpr(
								ECall(TCTMethod(bIdent, "reserve"), [bCap]),
								CoreAst.voidType(),
								span
							);
							out.push(SExpr(reserveCall, span));
						}
					}
				case SAssign(target, op, value, span):
					var nextTarget = rewriteExpr(target, minLen);
					var nextValue = rewriteExpr(value, minLen);
					switch (nextTarget.kind) {
						case EIdent(name):
							minLen.remove(name);
							if (op == null) {
								var concatRhs = extractArrayConcatSelfRhs(nextValue, name);
								if (concatRhs != null && !exprMentionsIdent(concatRhs, name)) {
									var rhsIdent = CoreAst.mkExpr(EIdent("__rhs"), concatRhs.ty, span);
									var mutRefRhs = CoreAst.mkExpr(EExt(RERef(true, rhsIdent)), null, span);
									var appendCall = CoreAst.mkExpr(ECall(TCTMethod(nextTarget, "append"), [mutRefRhs]), CoreAst.voidType(), span);
									out.push(SBlock([
										SLocal("__rhs", null, TMVar, concatRhs, span),
										SExpr(appendCall, span)
									], span));
									i++;
									continue;
								}
							}
						case _:
					}
					out.push(SAssign(nextTarget, op, nextValue, span));
				case SExt(RSMutAssign(target, value)):
					var nextTarget = rewriteExpr(target, minLen);
					var nextValue = rewriteExpr(value, minLen);
					switch (nextTarget.kind) {
						case EIdent(name):
							minLen.remove(name);
							var concatRhs = extractArrayConcatSelfRhs(nextValue, name);
							if (concatRhs != null && !exprMentionsIdent(concatRhs, name)) {
								var noSpan = nextTarget.span;
								var rhsIdent = CoreAst.mkExpr(EIdent("__rhs"), concatRhs.ty, noSpan);
								var mutRefRhs = CoreAst.mkExpr(EExt(RERef(true, rhsIdent)), null, noSpan);
								var appendCall = CoreAst.mkExpr(ECall(TCTMethod(nextTarget, "append"), [mutRefRhs]), CoreAst.voidType(), noSpan);
								out.push(SBlock([
									SLocal("__rhs", null, TMVar, concatRhs, noSpan),
									SExpr(appendCall, noSpan)
								], noSpan));
								i++;
								continue;
							}
						case _:
					}
					out.push(SExt(RSMutAssign(nextTarget, nextValue)));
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
		return RustStaticStrVecOpt.promoteStmts(out);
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
		case RSRecFn(rn, rp, rr, rb):
			RSRecFn(rn, rp, rr, runStmtsWithState(rb, cloneMap(minLen)));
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

	static function extractArrayConcatSelfRhs(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		vecName:String
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		var args:Null<Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>>> = switch (e.kind) {
			case ECall(TCTFreeFunc(fn, _), callArgs) if (fn == "crate::boring_rt::array_concat" || fn == "boring_rt::array_concat" || fn == "array_concat"):
				callArgs;
			case ECall(TCTStaticMethod(cls, "array_concat"), callArgs) if (cls == "crate::boring_rt" || cls == "boring_rt"):
				callArgs;
			case EExt(REPathCall(segs, callArgs)) if (segs.length >= 2 && segs[segs.length - 1] == "array_concat" && segs[segs.length - 2] == "boring_rt"):
				callArgs;
			case _: null;
		};
		if (args == null || args.length != 2) return null;
		var firstArg = args[0];
		while (firstArg != null) {
			switch (firstArg.kind) {
				case EExt(RERef(false, inner)) | EExt(REClone(inner)):
					firstArg = inner;
				case _:
					break;
			}
		}
		var isSelfFirst = switch (firstArg.kind) {
			case EIdent(n): n == vecName;
			case _: false;
		};
		return (isSelfFirst && isOwnedVecType(args[1].ty)) ? args[1] : null;
	}

	static function isOwnedVecType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, _): true;
			case TTyNamed(_, nm, args) if (args.length == 1): nm == "Vec" || nm == "std::vec::Vec";
			case _: false;
		};
	}

	static function isPureVecPlace(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case EIdent(_): true;
			case EField(recv, _): isPureVecPlace(recv);
			case _: false;
		};
	}

	static function extractPureVecCloneSrc(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (e.kind) {
			case EExt(REClone(inner)) if (isPureVecPlace(inner)): inner;
			case ECall(TCTMethod(inner, "clone"), args) if (args.length == 0 && isPureVecPlace(inner)): inner;
			case _: null;
		};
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

	static function countBlockPushes(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		vecName:String
	):{count:Int, ok:Bool} {
		var count = 0;
		for (st in stmts) {
			switch (st) {
				case SLocal(n, _, _, init, _) if (n != vecName && (init == null || !exprMentionsIdent(init, vecName))):
					// Local binding unrelated to vecName does not affect push count.
				case SExpr(e, _):
					switch (e.kind) {
						case ECall(TCTMethod(recv, "push"), args) if (args.length == 1 && isIdentExpr(recv, vecName)):
							count++;
						case _:
							return {count: count, ok: false};
					}
				case _:
					return {count: count, ok: false};
			}
		}
		return {count: count, ok: true};
	}

	static function extractConstUpperBound(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<Int> {
		var direct = parseNonNegConstInt(e);
		if (direct != null) return direct;
		return switch (e.kind) {
			case ECond(cond, t, f) | EExt(REIfExpr(cond, t, f)):
				var ft = parseNonNegConstInt(f);
				var tt = parseNonNegConstInt(t);
				switch (cond.kind) {
					case EBinary(TBLt, lhs, rhs):
						var rk = parseNonNegConstInt(rhs);
						if (rk != null && ft != null && ft == rk && exprEqualsSimple(lhs, t)) rk else null;
					case EBinary(TBLtEq, lhs, rhs):
						var rk = parseNonNegConstInt(rhs);
						if (rk != null && ft != null && ft == rk && exprEqualsSimple(lhs, t)) rk else null;
					case EBinary(TBGt, lhs, rhs):
						var rk = parseNonNegConstInt(rhs);
						if (rk != null && tt != null && tt == rk && exprEqualsSimple(lhs, f)) rk else null;
					case _: null;
				}
			case _: null;
		};
	}

	static function exprEqualsSimple(
		a:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		b:TExpr<RustStmtExt, RustExprExt, RustTyExt>
	):Bool {
		return switch ([a.kind, b.kind]) {
			case [EIdent(x), EIdent(y)]: x == y;
			case [ELit(TLInt(x, _, _)), ELit(TLInt(y, _, _))]: x == y;
			case [EField(ra, fa), EField(rb, fb)]: fa == fb && exprEqualsSimple(ra, rb);
			case [ECall(TCTMethod(ra, ma), aa), ECall(TCTMethod(rb, mb), ab)] if (ma == mb && aa.length == 0 && ab.length == 0):
				exprEqualsSimple(ra, rb);
			case [ECast(ia, _, _), _]: exprEqualsSimple(ia, b);
			case [_, ECast(ib, _, _)]: exprEqualsSimple(a, ib);
			case _: false;
		};
	}

	static function countLeadingPushes(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		vecName:String
	):Int {
		var count = 0;
		var localBounds = new Map<String, Int>();
		var j = startIdx;
		while (j < stmts.length) {
			switch (stmts[j]) {
				case SLocal(n, _, _, init, _) if (n != vecName && (init == null || !exprMentionsIdent(init, vecName))):
					if (init != null) {
						var ub = extractConstUpperBound(init);
						if (ub != null && ub >= 0 && ub <= 16) {
							localBounds.set(n, ub);
						} else {
							localBounds.remove(n);
						}
					}
				case SExpr(e, _):
					switch (e.kind) {
						case ECall(TCTMethod(recv, "push"), args) if (args.length == 1 && isIdentExpr(recv, vecName)):
							count++;
						case _:
							break;
					}
				case SIf(_, thenBranch, elseBranch, _):
					var t = countBlockPushes(thenBranch, vecName);
					var e = elseBranch != null ? countBlockPushes(elseBranch, vecName) : {count: 0, ok: true};
					if (t.ok && e.ok && (t.count > 0 || e.count > 0) && count + (t.count > e.count ? t.count : e.count) <= 16) {
						count += (t.count > e.count ? t.count : e.count);
					} else {
						break;
					}
				case SSwitch(_, arms, def, _):
					var maxArm = 0;
					var allOk = true;
					for (arm in arms) {
						var ar = countBlockPushes(arm.body, vecName);
						if (!ar.ok) {
							allOk = false;
							break;
						}
						if (ar.count > maxArm) maxArm = ar.count;
					}
					if (allOk && def != null) {
						var dr = countBlockPushes(def, vecName);
						if (!dr.ok) {
							allOk = false;
						} else if (dr.count > maxArm) {
							maxArm = dr.count;
						}
					}
					if (allOk && maxArm > 0 && count + maxArm <= 16) {
						count += maxArm;
					} else {
						break;
					}
				case SForRange(_, start, end, inclusive, body, _):
					var startVal = parseNonNegConstInt(start);
					var endVal:Null<Int> = parseNonNegConstInt(end);
					if (endVal == null) {
						switch (end.kind) {
							case EIdent(en) if (localBounds.exists(en)):
								endVal = localBounds.get(en);
							case _:
						}
					}
					if (startVal != null && endVal != null) {
						var iters = endVal - startVal + (inclusive ? 1 : 0);
						var br = countBlockPushes(body, vecName);
						if (br.ok && br.count > 0 && iters >= 0 && count + iters * br.count <= 16) {
							count += iters * br.count;
						} else {
							break;
						}
					} else {
						break;
					}
				case SBlock(inner, _):
					var innerCount = countLeadingPushes(inner, 0, vecName);
					if (innerCount > 0 && count + innerCount <= 16) {
						count += innerCount;
					} else {
						break;
					}
				case _:
					break;
			}
			j++;
		}
		return count;
	}

	static function isPureCapacityExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ELit(_) | EIdent(_):
				true;
			case EField(recv, _):
				isPureCapacityExpr(recv);
			case EUnary(_, inner):
				isPureCapacityExpr(inner);
			case EBinary(_, lhs, rhs):
				isPureCapacityExpr(lhs) && isPureCapacityExpr(rhs);
			case ECall(TCTMethod(recv, "len" | "size"), args) if (args.length == 0):
				isPureCapacityExpr(recv);
			case EExt(REDeref(inner) | RERef(_, inner) | REClone(inner)):
				isPureCapacityExpr(inner);
			case ECast(inner, _, _):
				isPureCapacityExpr(inner);
			case _:
				false;
		};
	}

	static function unwrapLenCast(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case ECast(inner, _, _) if (switch (inner.kind) {
				case ECall(TCTMethod(_, "len" | "size"), args): args.length == 0;
				case _: false;
			}):
				inner;
			case _:
				e;
		};
	}

	static function isLenCallExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(_, "len" | "size"), args): args.length == 0;
			case _: false;
		};
	}

	static function mkSafeRangeCapacity(
		start:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		end:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		inclusive:Bool,
		span:bir.IrAst.IrSpan
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		var usizeTy:TType<RustTyExt> = TTyNamed("", "usize", []);
		var i64Ty = CoreAst.int64Type();
		var zeroI64 = CoreAst.mkExpr(ELit(TLInt("0", 64, true)), i64Ty, span);
		var oneUsize = CoreAst.mkExpr(ELit(TLInt("1", 32, true)), usizeTy, span);
		var baseCap:TExpr<RustStmtExt, RustExprExt, RustTyExt> = if (isZeroIntLit(start)) {
			var unwrapped = inclusive ? end : unwrapLenCast(end);
			if (!inclusive && isLenCallExpr(unwrapped)) {
				unwrapped;
			} else {
				var endI64 = CoreAst.mkExpr(ECast(unwrapped, i64Ty, TCNumeric), i64Ty, span);
				var clamped = CoreAst.mkExpr(ECall(TCTMethod(endI64, "max"), [zeroI64]), i64Ty, span);
				CoreAst.mkExpr(ECast(clamped, usizeTy, TCNumeric), usizeTy, span);
			}
		} else {
			var endI64 = CoreAst.mkExpr(ECast(end, i64Ty, TCNumeric), i64Ty, span);
			var startI64 = CoreAst.mkExpr(ECast(start, i64Ty, TCNumeric), i64Ty, span);
			var diff = CoreAst.mkExpr(ECall(TCTMethod(endI64, "saturating_sub"), [startI64]), i64Ty, span);
			var clamped = CoreAst.mkExpr(ECall(TCTMethod(diff, "max"), [zeroI64]), i64Ty, span);
			CoreAst.mkExpr(ECast(clamped, usizeTy, TCNumeric), usizeTy, span);
		};
		if (inclusive) {
			return CoreAst.mkExpr(ECall(TCTMethod(baseCap, "saturating_add"), [oneUsize]), usizeTy, span);
		}
		return baseCap;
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
					&& isPureCapacityExpr(start)
					&& isPureCapacityExpr(end)
					&& bodyUnconditionallyPushesTo(body, vecName)) {
					mkSafeRangeCapacity(start, end, inclusive, span);
				} else {
					var nested = tryPromoteNestedFlattenCapacity(vecName, start, end, body, span);
					if (nested != null) {
						nested;
					} else if (!inclusive
						&& !exprMentionsIdent(start, vecName)
						&& !exprMentionsIdent(end, vecName)
						&& isPureCapacityExpr(start)
						&& isPureCapacityExpr(end)
						&& isZeroIntLit(start)
						&& isLenCallExpr(unwrapLenCast(end))
						&& bodyLikelyPushesEachIter(body, vecName)) {
						mkSafeRangeCapacity(start, end, false, span);
					} else {
						null;
					}
				}
			case SForIter(_, src, body, _):
				if (!exprMentionsIdent(src, vecName) && isPureCapacityExpr(src) && bodyUnconditionallyPushesTo(body, vecName)) {
					CoreAst.mkExpr(ECall(TCTMethod(src, "len"), []), CoreAst.uint64Type(), span);
				} else {
					null;
				}
			case _:
				null;
		};
	}

	static function tryPromoteNestedFlattenCapacity(
		vecName:String,
		outerStart:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		outerEnd:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		span:bir.IrAst.IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (!isZeroIntLit(outerStart) || body.length != 2) return null;
		var outerSrc:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		var elemName:Null<String> = null;
		switch (body[0]) {
			case SLocal(n, _, _, init, _) if (n != vecName && init != null):
				elemName = n;
				var unwrappedInit = switch (init.kind) {
					case EExt(RERef(_, inner)) | EExt(REClone(inner)): inner;
					case _: init;
				};
				switch (unwrappedInit.kind) {
					case EIndex(src, _) if (!exprMentionsIdent(src, vecName)):
						outerSrc = src;
					case _:
						return null;
				}
			case _:
				return null;
		}
		if (outerSrc == null || elemName == null || !isPureCapacityExpr(outerSrc)) return null;
		var innerFieldName:Null<String> = null;
		switch (body[1]) {
			case SForRange(_, innerStart, innerEnd, false, innerBody, _) if (isZeroIntLit(innerStart) && bodyUnconditionallyPushesTo(innerBody, vecName)):
				var unwrappedEnd = switch (innerEnd.kind) {
					case ECast(inner, _, _): inner;
					case _: innerEnd;
				};
				switch (unwrappedEnd.kind) {
					case ECall(TCTMethod(recv, "len"), []):
						switch (recv.kind) {
							case EField(base, fn) if (isIdentExpr(base, elemName)):
								innerFieldName = fn;
							case _:
								return null;
						}
					case _:
						return null;
				}
			case _:
				return null;
		}
		if (innerFieldName == null) return null;
		var usizeTy:TType<RustTyExt> = TTyNamed("", "usize", []);
		var u64Ty = CoreAst.uint64Type();
		var capName = "__brbr_cap_" + vecName;
		var idxName = "__brbr_i_" + vecName;
		var zeroLit = CoreAst.mkExpr(ELit(TLInt("0", 64, false)), u64Ty, span);
		var idxExpr = CoreAst.mkExpr(EIdent(idxName), CoreAst.int32Type(), span);
		var idxUsize = CoreAst.mkExpr(ECast(idxExpr, usizeTy, TCNumeric), usizeTy, span);
		var elemExpr = CoreAst.mkExpr(EIndex(outerSrc, idxUsize), null, span);
		var fieldExpr = CoreAst.mkExpr(EField(elemExpr, innerFieldName), null, span);
		var innerLenExpr = CoreAst.mkExpr(ECall(TCTMethod(fieldExpr, "len"), []), usizeTy, span);
		var innerLenU64 = CoreAst.mkExpr(ECast(innerLenExpr, u64Ty, TCNumeric), u64Ty, span);
		var capIdent = CoreAst.mkExpr(EIdent(capName), u64Ty, span);
		var i64Ty = CoreAst.int64Type();
		var zeroI64 = CoreAst.mkExpr(ELit(TLInt("0", 64, true)), i64Ty, span);
		var outerEndI64 = CoreAst.mkExpr(ECast(outerEnd, i64Ty, TCNumeric), i64Ty, span);
		var outerEndClamped = CoreAst.mkExpr(ECall(TCTMethod(outerEndI64, "max"), [zeroI64]), i64Ty, span);
		var outerEndUsize = CoreAst.mkExpr(ECast(outerEndClamped, usizeTy, TCNumeric), usizeTy, span);
		var outerSrcLen = CoreAst.mkExpr(ECall(TCTMethod(outerSrc, "len"), []), usizeTy, span);
		var safeOuterEnd = CoreAst.mkExpr(ECall(TCTMethod(outerEndUsize, "min"), [outerSrcLen]), usizeTy, span);
		return CoreAst.mkExpr(EBlockExpr([
			SLocal(capName, u64Ty, TMVar, zeroLit, span),
			SForRange(idxName, outerStart, safeOuterEnd, false, [
				SAssign(capIdent, TBAdd, innerLenU64, span)
			], span)
		], capIdent), u64Ty, span);
	}

	static function tryPromoteWhileCapacity(
		vecName:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		span:bir.IrAst.IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		// Unwrap SBlock emitted for Haxe `for (x in arr)` loops:
		// { let mut _g = 0; let _g1 = &arr; while _g < _g1.len() as i32 { ... } }
		if (startIdx < stmts.length) {
			switch (stmts[startIdx]) {
				case SBlock(inner, _):
					if (inner.length == 3) {
						var counterName:Null<String> = null;
						var startExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
						var arrName:Null<String> = null;
						var arrExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
						switch (inner[0]) {
							case SLocal(n, _, _, init, _) if (n != vecName && init != null && !exprMentionsIdent(init, vecName)):
								counterName = n;
								startExpr = init;
							case _:
						}
						switch (inner[1]) {
							case SLocal(n, _, _, init, _) if (n != vecName && init != null && !exprMentionsIdent(init, vecName)):
								var unwrapped = switch (init.kind) {
									case EExt(RERef(false, innerInit)): innerInit;
									case _: init;
								};
								if (isPureCapacityExpr(unwrapped)) {
									arrName = n;
									arrExpr = unwrapped;
								}
							case _:
						}
						if (counterName != null && arrName != null && arrExpr != null && startExpr != null) {
							switch (inner[2]) {
								case SWhile(cond, body, _):
									var bound = matchWhileCounterBound(cond, counterName);
									if (bound != null
										&& !exprMentionsIdent(bound.end, vecName)
										&& !exprMentionsIdent(bound.end, counterName)
										&& bodyUnconditionallyPushesTo(body, vecName)
										&& bodyIncrementsCounterByOne(body, counterName)) {
										var endExpr = unwrapLenCast(bound.end);
										switch (endExpr.kind) {
											case ECall(TCTMethod(recv, "len" | "size"), args) if (args.length == 0 && isIdentExpr(recv, arrName)):
												var lenCall = CoreAst.mkExpr(ECall(TCTMethod(arrExpr, "len"), []), CoreAst.uint64Type(), span);
												if (isZeroIntLit(startExpr) && !bound.inclusive) {
													return lenCall;
												}
											case _:
										}
									}
								case _:
							}
						}
					}
				case _:
			}
		}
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
					mkSafeRangeCapacity(startExpr, bound.end, bound.inclusive, span);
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

	static function isAddOneExpr(
		value:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		counterName:String
	):Bool {
		return switch (value.kind) {
			case EBinary(TBAdd, l, r):
				(isIdentExpr(l, counterName) && isOneIntLit(r)) || (isOneIntLit(l) && isIdentExpr(r, counterName));
			case ECall(TCTStaticMethod(tyName, "wrapping_add"), [l, r])
				if (tyName == "i32" || tyName == "i64" || tyName == "isize" || tyName == "usize" || tyName == "u32" || tyName == "u64"):
				(isIdentExpr(l, counterName) && isOneIntLit(r)) || (isOneIntLit(l) && isIdentExpr(r, counterName));
			case EExt(REPathCall(segs, [l, r]))
				if (segs.length == 2 && segs[1] == "wrapping_add"
					&& (segs[0] == "i32" || segs[0] == "i64" || segs[0] == "isize" || segs[0] == "usize" || segs[0] == "u32" || segs[0] == "u64")):
				(isIdentExpr(l, counterName) && isOneIntLit(r)) || (isOneIntLit(l) && isIdentExpr(r, counterName));
			case ECall(TCTMethod(recv, "wrapping_add"), [r]):
				isIdentExpr(recv, counterName) && isOneIntLit(r);
			case _: false;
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
						|| (op == null && isAddOneExpr(value, counterName));
					if (!isAddOne) return false;
					sawInc = true;
				case SExt(RSMutAssign(target, value)) if (isIdentExpr(target, counterName)):
					if (!isAddOneExpr(value, counterName)) return false;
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
				case SBlock(inner, _):
					if (bodyMentionsAssignTo(inner, counterName)) {
						if (!sawInc && bodyIncrementsCounterByOne(inner, counterName)) {
							sawInc = true;
						} else {
							return false;
						}
					}
				case SWhile(_, inner, _) | SDoWhile(inner, _, _) | SForIter(_, _, inner, _) | SForRange(_, _, _, _, inner, _):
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

	static function exprLikelyPushes(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, vecName:String):Int {
		if (isPushCallOn(e, vecName)) return 1;
		if (isShrinkingOrUnknownVecCall(e, vecName)) return -1;
		return switch (e.kind) {
			case EBlockExpr(inner, _) | EExt(REBlockUnit(inner)):
				if (bodyLikelyPushesEachIter(inner, vecName)) 1
				else if (containsStr(collectMutatedVecs(inner), vecName)) -1
				else 0;
			case EExt(REIfExpr(_, thenE, elseE)):
				var tr = exprLikelyPushes(thenE, vecName);
				var er = exprLikelyPushes(elseE, vecName);
				if (tr < 0 || er < 0) -1
				else if (tr > 0 && er > 0) 1
				else 0;
			case EExt(REStructEnumMatch(_, arms)):
				var pushArms = 0;
				for (a in arms) {
					var r = exprLikelyPushes(a.value, vecName);
					if (r < 0) return -1;
					if (r > 0) pushArms++;
				}
				pushArms > 0 ? 1 : 0;
			case EExt(REMatchArm(_, arms)):
				var pushArms = 0;
				for (a in arms) {
					var r = exprLikelyPushes(a.value, vecName);
					if (r < 0) return -1;
					if (r > 0) pushArms++;
				}
				pushArms > 0 ? 1 : 0;
			case _:
				0;
		};
	}

	static function bodyFilterPushes(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, vecName:String):Bool {
		var sawCondPush = false;
		for (s in body) {
			switch (s) {
				case SAssign(target, _, _, _) | SExt(RSMutAssign(target, _)):
					if (isIdentExpr(target, vecName)) return false;
				case SIf(_, thenBranch, elseBranch, _):
					if (bodyUnconditionallyPushesTo(thenBranch, vecName)) {
						sawCondPush = true;
					} else if (containsStr(collectMutatedVecs(thenBranch), vecName)) {
						return false;
					}
					if (elseBranch != null) {
						if (bodyUnconditionallyPushesTo(elseBranch, vecName)) {
							sawCondPush = true;
						} else if (containsStr(collectMutatedVecs(elseBranch), vecName)) {
							return false;
						}
					}
				case SExpr(e, _) | SExt(RSExprTail(e)):
					var r = exprLikelyPushes(e, vecName);
					if (r < 0) return false;
					if (r > 0) sawCondPush = true;
				case SBlock(inner, _):
					if (bodyFilterPushes(inner, vecName)) {
						sawCondPush = true;
					} else if (containsStr(collectMutatedVecs(inner), vecName)) {
						return false;
					}
				case SLocal(_, _, _, init, _):
					if (init != null && exprMentionsIdent(init, vecName)) return false;
				case _:
					if (containsStr(collectMutatedVecs([s]), vecName)) return false;
			}
		}
		return sawCondPush;
	}

	static function bodyLikelyPushesEachIter(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, vecName:String):Bool {
		var sawPush = false;
		for (s in body) {
			switch (s) {
				case SExpr(e, _) | SExt(RSExprTail(e)):
					var r = exprLikelyPushes(e, vecName);
					if (r < 0) return false;
					if (r > 0) sawPush = true;
				case SAssign(target, _, _, _) | SExt(RSMutAssign(target, _)):
					if (isIdentExpr(target, vecName)) return false;
				case SIf(_, thenBranch, elseBranch, _):
					if (elseBranch != null
						&& bodyLikelyPushesEachIter(thenBranch, vecName)
						&& bodyLikelyPushesEachIter(elseBranch, vecName)) {
						sawPush = true;
					} else {
						if (containsStr(collectMutatedVecs(thenBranch), vecName)) return false;
						if (elseBranch != null && containsStr(collectMutatedVecs(elseBranch), vecName)) return false;
					}
				case SForRange(_, _, _, _, inner, _) | SForIter(_, _, inner, _):
					if (bodyLikelyPushesEachIter(inner, vecName)) {
						sawPush = true;
					} else if (containsStr(collectMutatedVecs(inner), vecName)) {
						return false;
					}
				case SBlock(inner, _):
					if (bodyLikelyPushesEachIter(inner, vecName)) {
						sawPush = true;
					} else if (containsStr(collectMutatedVecs(inner), vecName)) {
						return false;
					}
				case SSwitch(_, arms, defaultArm, _):
					var pushArms = 0;
					var bad = false;
					for (a in arms) {
						if (bodyLikelyPushesEachIter(a.body, vecName)) {
							pushArms++;
						} else if (containsStr(collectMutatedVecs(a.body), vecName)) {
							bad = true;
							break;
						}
					}
					if (!bad && defaultArm != null) {
						if (bodyLikelyPushesEachIter(defaultArm, vecName)) {
							pushArms++;
						} else if (containsStr(collectMutatedVecs(defaultArm), vecName)) {
							bad = true;
						}
					}
					if (bad) return false;
					if (pushArms > 0) sawPush = true;
				case SWhile(_, inner, _) | SDoWhile(inner, _, _) | SExt(RSLoop(inner)):
					if (containsStr(collectMutatedVecs(inner), vecName)) return false;
				case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
					if (bodyLikelyPushesEachIter(tryBody, vecName)) {
						sawPush = true;
					} else if (containsStr(collectMutatedVecs(tryBody), vecName)) {
						return false;
					}
					if (containsStr(collectMutatedVecs(catchBody), vecName)
						|| (finallyBody != null && containsStr(collectMutatedVecs(finallyBody), vecName))) {
						return false;
					}
				case SExt(RSTryCatchPanic(tryBody, _, _, catchBody)):
					if (bodyLikelyPushesEachIter(tryBody, vecName)) {
						sawPush = true;
					} else if (containsStr(collectMutatedVecs(tryBody), vecName)) {
						return false;
					}
					if (containsStr(collectMutatedVecs(catchBody), vecName)) {
						return false;
					}
				case SExt(RSMatchArmBlock(_, _, armBody)):
					if (bodyLikelyPushesEachIter(armBody, vecName)) {
						sawPush = true;
					} else if (containsStr(collectMutatedVecs(armBody), vecName)) {
						return false;
					}
				case SLocal(_, _, _, _, _) | SBreak(_) | SContinue(_) | SReturn(_, _) | SThrow(_, _) | SComment(_) | SExt(_):
			}
		}
		return sawPush;
	}

	static function isSortedTableBuilderInit(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (e.kind) {
			case ECall(TCTStaticMethod(cls, "builder"), args) if (args.length == 0):
				StringTools.endsWith(cls, "SortedMapTable") || StringTools.endsWith(cls, "SortedSetTable");
			case EExt(REPathCall(segs, args)) if (args.length == 0 && segs.length >= 2 && segs[segs.length - 1] == "builder"):
				var cls = segs[segs.length - 2];
				cls == "SortedMapTable" || cls == "SortedSetTable";
			case _:
				false;
		};
	}

	static function tryPromoteSortedBuilderReserve(
		builderName:String,
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		startIdx:Int,
		span:bir.IrAst.IrSpan
	):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		if (startIdx >= stmts.length) return null;
		var usizeTy:TType<RustTyExt> = TTyNamed("", "usize", []);
		return switch (stmts[startIdx]) {
			case SForRange(_, start, end, inclusive, body, _):
				if (!exprMentionsIdent(start, builderName)
					&& !exprMentionsIdent(end, builderName)
					&& isPureCapacityExpr(start)
					&& isPureCapacityExpr(end)
					&& bodyUnconditionallyPutsTo(body, builderName)) {
					mkSafeRangeCapacity(start, end, inclusive, span);
				} else {
					null;
				}
			case SForIter(_, src, body, _):
				if (!exprMentionsIdent(src, builderName) && isPureCapacityExpr(src) && bodyUnconditionallyPutsTo(body, builderName)) {
					CoreAst.mkExpr(ECall(TCTMethod(src, "len"), []), usizeTy, span);
				} else {
					null;
				}
			case SBlock(inner, _) if (inner.length == 3):
				var counterName:Null<String> = null;
				var startExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
				var arrName:Null<String> = null;
				var arrExpr:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
				switch (inner[0]) {
					case SLocal(n, _, _, init, _) if (n != builderName && init != null && !exprMentionsIdent(init, builderName)):
						counterName = n;
						startExpr = init;
					case _:
				}
				switch (inner[1]) {
					case SLocal(n, _, _, init, _) if (n != builderName && init != null && !exprMentionsIdent(init, builderName)):
						var unwrapped = switch (init.kind) {
							case EExt(RERef(false, innerInit)): innerInit;
							case _: init;
						};
						if (isPureCapacityExpr(unwrapped)) {
							arrName = n;
							arrExpr = unwrapped;
						}
					case _:
				}
				if (counterName != null && arrName != null && arrExpr != null && startExpr != null) {
					switch (inner[2]) {
						case SWhile(cond, body, _):
							var bound = matchWhileCounterBound(cond, counterName);
							if (bound != null
								&& !exprMentionsIdent(bound.end, builderName)
								&& !exprMentionsIdent(bound.end, counterName)
								&& bodyUnconditionallyPutsTo(body, builderName)
								&& bodyIncrementsCounterByOne(body, counterName)) {
								var endExpr = unwrapLenCast(bound.end);
								switch (endExpr.kind) {
									case ECall(TCTMethod(recv, "len" | "size"), args) if (args.length == 0 && isIdentExpr(recv, arrName)):
										if (isZeroIntLit(startExpr) && !bound.inclusive) {
											CoreAst.mkExpr(ECall(TCTMethod(arrExpr, "len"), []), usizeTy, span);
										} else {
											null;
										}
									case _: null;
								}
							} else {
								null;
							}
						case _: null;
					}
				} else {
					null;
				}
			case _:
				null;
		};
	}

	static function bodyUnconditionallyPutsTo(body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, builderName:String):Bool {
		var sawPut = false;
		for (s in body) {
			switch (s) {
				case SExpr(e, _):
					if (isPutCallOn(e, builderName)) {
						sawPut = true;
					}
				case SAssign(target, _, _, _) | SExt(RSMutAssign(target, _)):
					if (isIdentExpr(target, builderName)) return false;
				case SBreak(_) | SContinue(_) | SReturn(_, _) | SThrow(_, _):
					if (!sawPut) return false;
				case SIf(_, thenBranch, elseBranch, _):
					if (elseBranch != null
						&& bodyUnconditionallyPutsTo(thenBranch, builderName)
						&& bodyUnconditionallyPutsTo(elseBranch, builderName)) {
						sawPut = true;
					}
				case SBlock(inner, _):
					if (bodyUnconditionallyPutsTo(inner, builderName)) {
						sawPut = true;
					}
				case _:
			}
		}
		return sawPut;
	}

	static function isPutCallOn(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, builderName:String):Bool {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, "put"), _):
				isIdentExpr(recv, builderName);
			case _:
				false;
		};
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
				case SLocal(_, _, _, _, _) | SReturn(_, _) | SThrow(_, _) | SBreak(_) | SContinue(_) | SComment(_) | SExt(RSExprTail(_)) | SExt(RSRecFn(_, _, _, _)):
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

	static function tryFuseSortedMapGroupPush(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		idx:Int
	):Null<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		if (idx + 3 >= stmts.length) {
			return null;
		}
		var builderName:Null<String> = null;
		var bucketName:Null<String> = null;
		var getKeyArg:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		var getSpan = null;
		switch (stmts[idx]) {
			case SLocal(bName, bTy, _, init, sp) if (init != null && isOptionOfVecType(bTy)):
				switch (init.kind) {
					case ECall(TCTMethod(recv, "get"), args) if (args.length == 1):
						switch (recv.kind) {
							case EIdent(bn):
								builderName = bn;
								bucketName = bName;
								getKeyArg = args[0];
								getSpan = sp;
							case _:
						}
					case _:
				}
			case _:
		}
		if (builderName == null || bucketName == null || getKeyArg == null) {
			return null;
		}
		var nextName:Null<String> = null;
		switch (stmts[idx + 1]) {
			case SLocal(nName, _, _, init, _) if (init != null):
				switch (init.kind) {
					case EExt(REMatchArm(subj, arms)) if (arms.length == 2):
						var subjMatches = switch (subj.kind) {
							case EIdent(sn): sn == bucketName;
							case _: false;
						};
						if (subjMatches) {
							var a0 = arms[0];
							var a1 = arms[1];
							var someBind:Null<String> = switch (a0.pat) {
								case PEnum(_, "Some", ps) if (ps.length == 1):
									switch (ps[0]) {
										case PBind(vn, _): vn;
										case _: null;
									}
								case _: null;
							};
							var valMatchesBind = someBind != null && a0.guard == null && switch (a0.value.kind) {
								case EIdent(vn): vn == someBind;
								case _: false;
							};
							var wildIsEmptyVec = a1.guard == null && switch (a1.pat) {
								case PWildcard: isEmptyVecExpr(a1.value);
								case _: false;
							};
							if (valMatchesBind && wildIsEmptyVec) {
								nextName = nName;
							}
						}
					case _:
				}
			case _:
		}
		if (nextName == null) {
			return null;
		}
		var itemArg:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = null;
		switch (stmts[idx + 2]) {
			case SExpr(e, _):
				switch (e.kind) {
					case ECall(TCTMethod(recv, "push"), args) if (args.length == 1):
						switch (recv.kind) {
							case EIdent(rn) if (rn == nextName):
								itemArg = args[0];
							case _:
						}
					case _:
				}
			case _:
		}
		if (itemArg == null) {
			return null;
		}
		var putOk = switch (stmts[idx + 3]) {
			case SExpr(e, _):
				switch (e.kind) {
					case ECall(TCTMethod(recv, "put"), args) if (args.length == 2):
						var recvOk = switch (recv.kind) {
							case EIdent(rn): rn == builderName;
							case _: false;
						};
						var keyOk = exprSimpleKeyName(args[0]) != null && exprSimpleKeyName(args[0]) == exprSimpleKeyName(getKeyArg);
						var valOk = switch (args[1].kind) {
							case EExt(RERef(false, inner)):
								switch (inner.kind) {
									case EIdent(vn): vn == nextName;
									case _: false;
								}
							case EIdent(vn): vn == nextName;
							case _: false;
						};
						recvOk && keyOk && valOk;
					case _: false;
				}
			case _: false;
		};
		if (!putOk) {
			return null;
		}
		for (k in (idx + 4)...stmts.length) {
			if (stmtMentionsIdent(stmts[k], bucketName) || stmtMentionsIdent(stmts[k], nextName)) {
				return null;
			}
		}
		var keyArgForCall = switch (getKeyArg.kind) {
			case EExt(RERef(false, _)): getKeyArg;
			case _: CoreAst.mkExpr(EExt(RERef(false, getKeyArg)), getKeyArg.ty, getKeyArg.span);
		};
		var builderIdent = CoreAst.mkExpr(EIdent(builderName), null, getSpan);
		var entryPushCall = CoreAst.mkExpr(
			ECall(TCTMethod(builderIdent, "entry_push"), [keyArgForCall, itemArg]),
			CoreAst.voidType(),
			getSpan
		);
		return SExpr(entryPushCall, getSpan);
	}

	static function isOptionOfVecType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) {
			return false;
		}
		return switch (ty) {
			case TTyNullable(TTyArray(_, _)): true;
			case TTyNamed(_, "Option", args) if (args.length == 1):
				switch (args[0]) {
					case TTyArray(_, _): true;
					case TTyNamed(_, "Vec", _): true;
					case _: false;
				}
			case _: false;
		};
	}

	static function exprSimpleKeyName(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EExt(RERef(false, inner)): exprSimpleKeyName(inner);
			case _: null;
		};
	}

	static function stmtMentionsIdent(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (s) {
			case SLocal(_, _, _, init, _): init != null && exprMentionsIdent(init, name);
			case SAssign(t, _, v, _): exprMentionsIdent(t, name) || exprMentionsIdent(v, name);
			case SExpr(e, _): exprMentionsIdent(e, name);
			case SReturn(e, _): e != null && exprMentionsIdent(e, name);
			case SThrow(e, _): exprMentionsIdent(e, name);
			case SIf(c, tb, eb, _):
				if (exprMentionsIdent(c, name)) return true;
				for (st in tb) if (stmtMentionsIdent(st, name)) return true;
				if (eb != null) for (st in eb) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SWhile(c, b, _):
				if (exprMentionsIdent(c, name)) return true;
				for (st in b) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SDoWhile(b, c, _):
				if (exprMentionsIdent(c, name)) return true;
				for (st in b) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SForIter(_, it, b, _):
				if (exprMentionsIdent(it, name)) return true;
				for (st in b) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SForRange(_, st0, en0, _, b, _):
				if (exprMentionsIdent(st0, name) || exprMentionsIdent(en0, name)) return true;
				for (st in b) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SBlock(b, _):
				for (st in b) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SSwitch(subj, arms, def, _):
				if (exprMentionsIdent(subj, name)) return true;
				for (a in arms) {
					if (a.guard != null && exprMentionsIdent(a.guard, name)) return true;
					for (st in a.body) if (stmtMentionsIdent(st, name)) return true;
				}
				if (def != null) for (st in def) if (stmtMentionsIdent(st, name)) return true;
				false;
			case STryCatch(tb, _, _, cb, fb, _):
				for (st in tb) if (stmtMentionsIdent(st, name)) return true;
				for (st in cb) if (stmtMentionsIdent(st, name)) return true;
				if (fb != null) for (st in fb) if (stmtMentionsIdent(st, name)) return true;
				false;
			case SBreak(_) | SContinue(_) | SComment(_): false;
			case SExt(ext):
				switch (ext) {
					case RSExprTail(e) | RSThrowPanic(e): exprMentionsIdent(e, name);
					case RSMutAssign(t, v): exprMentionsIdent(t, name) || exprMentionsIdent(v, name);
					case RSLoop(b):
						for (st in b) if (stmtMentionsIdent(st, name)) return true;
						false;
					case RSLetElse(_, init, eb):
						if (exprMentionsIdent(init, name)) return true;
						for (st in eb) if (stmtMentionsIdent(st, name)) return true;
						false;
					case RSMatchArmBlock(_, g, b):
						if (g != null && exprMentionsIdent(g, name)) return true;
						for (st in b) if (stmtMentionsIdent(st, name)) return true;
						false;
					case RSTryCatchPanic(tb, _, _, cb):
						for (st in tb) if (stmtMentionsIdent(st, name)) return true;
						for (st in cb) if (stmtMentionsIdent(st, name)) return true;
						false;
					case RSTryCatchMultiPanic(tb, catches):
						for (st in tb) if (stmtMentionsIdent(st, name)) return true;
						for (c in catches) for (st in c.body) if (stmtMentionsIdent(st, name)) return true;
						false;
					case RSRecFn(_, _, _, b):
						for (st in b) if (stmtMentionsIdent(st, name)) return true;
						false;
				};
		};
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

class RustStaticStrVecOpt {
	public static function staticStrType():TType<RustTyExt> {
		return TTyExt(RTRef(false, "static", TTyNamed("str", "str", [])));
	}

	public static function isStringType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSString): true;
			case TTyNamed("String", _, args) if (args.length == 0): true;
			case _: false;
		};
	}

	public static function isVecStringType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(elem, _): isStringType(elem);
			case TTyNamed("Vec", _, args) if (args.length == 1): isStringType(args[0]);
			case _: false;
		};
	}

	static function isRefToVecStringType(ty:Null<TType<RustTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyExt(RTRef(false, _, inner)): isVecStringType(inner);
			case _: false;
		};
	}

	static function unwrapLitToString(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>> {
		return switch (e.kind) {
			case ECall(TCTMethod(recv, "to_string"), args) if (args.length == 0):
				switch (recv.kind) {
					case ELit(TLString(_)): recv;
					case _: null;
				}
			case ELit(TLString(_)):
				e;
			case _:
				null;
		};
	}

	static function isInitEligible(init:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return switch (init.kind) {
			case EArrayLit(elems) if (elems.length == 0): true;
			case EExt(REVecMacro(elems)):
				for (el in elems) {
					if (unwrapLitToString(el) == null) return false;
				}
				true;
			case EExt(REVecWithCapacity(_)):
				true;
			case _:
				false;
		};
	}

	static function vecStaticStrType(origTy:TType<RustTyExt>):TType<RustTyExt> {
		return switch (origTy) {
			case TTyArray(_, isMut): TTyArray(staticStrType(), isMut);
			case TTyNamed("Vec", local, _): TTyNamed("Vec", local, [staticStrType()]);
			case _: TTyArray(staticStrType(), true);
		};
	}

	static function isIdentNamed(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, name:String):Bool {
		return switch (e.kind) {
			case EIdent(n): n == name;
			case _: false;
		};
	}

	static function isAnyIdent(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, names:Array<String>):Bool {
		return switch (e.kind) {
			case EIdent(n): names.indexOf(n) >= 0;
			case _: false;
		};
	}

	static function exprMentionsAny(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, names:Array<String>):Bool {
		var found = false;
		function check(node:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (found || node == null) return;
			switch (node.kind) {
				case EIdent(n):
					if (names.indexOf(n) >= 0) found = true;
				case EField(recv, _):
					check(recv);
				case EIndex(recv, idx):
					check(recv);
					check(idx);
				case ECall(target, args):
					switch (target) {
						case TCTMethod(recv, _): check(recv);
						case TCTClosure(callee): check(callee);
						case _:
					}
					for (a in args) check(a);
				case EUnary(_, op): check(op);
				case EBinary(_, l, r): check(l); check(r);
				case ECast(inner, _, _): check(inner);
				case ECond(c, t, f): check(c); check(t); check(f);
				case EArrayLit(es) | ETupleLit(es): for (x in es) check(x);
				case ERecordLit(_, fs): for (f in fs) check(f.value);
				case EExt(ext):
					switch (ext) {
						case RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner)
							| RERcRefCellNew(inner) | REBorrowCall(inner, _) | REBoxNew(inner):
							check(inner);
						case REVecMacro(es) | RESliceLit(es) | REPathCall(_, es):
							for (x in es) check(x);
						case REVecWithCapacity(cap): check(cap);
						case REFormatMacro(_, args): for (a in args) check(a);
						case REIfExpr(c, t, f): check(c); check(t); check(f);
						case REStructLit(_, fs, sp):
							for (f in fs) check(f.value);
							if (sp != null) check(sp);
						case REStaticMutexSet(_, v): check(v);
						case REStaticMutexGet(_):
						case REBlockUnit(ss) | REUnsafe(ss) | REMoveClosure(_, _, ss) | REBorrowClosure(_, _, ss):
							for (s in ss) if (stmtMentionsAny(s, names)) found = true;
						case REMatchArm(subj, arms):
							check(subj);
							for (a in arms) {
								if (a.guard != null) check(a.guard);
								check(a.value);
							}
						case REStructEnumMatch(subj, arms):
							check(subj);
							for (a in arms) check(a.value);
					}
				case ELit(_) | EQualifiedIdent(_, _):
				case EBlockExpr(ss, tail):
					for (s in ss) if (stmtMentionsAny(s, names)) found = true;
					if (tail != null) check(tail);
				case ELambda(_, _, body):
					switch (body) {
						case TLBExpr(be): check(be);
						case TLBBlock(ss): for (s in ss) if (stmtMentionsAny(s, names)) found = true;
					}
			}
		}
		check(e);
		return found;
	}

	static function stmtMentionsAny(s:TStmt<RustStmtExt, RustExprExt, RustTyExt>, names:Array<String>):Bool {
		var found = false;
		function chkE(e:Null<TExpr<RustStmtExt, RustExprExt, RustTyExt>>):Void {
			if (!found && e != null && exprMentionsAny(e, names)) found = true;
		}
		function chkS(ss:Null<Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>>):Void {
			if (!found && ss != null) {
				for (x in ss) {
					if (stmtMentionsAny(x, names)) {
						found = true;
						return;
					}
				}
			}
		}
		switch (s) {
			case SLocal(_, _, _, init, _): chkE(init);
			case SAssign(t, _, v, _): chkE(t); chkE(v);
			case SExpr(e, _): chkE(e);
			case SIf(c, t, f, _): chkE(c); chkS(t); chkS(f);
			case SWhile(c, b, _): chkE(c); chkS(b);
			case SDoWhile(b, c, _): chkS(b); chkE(c);
			case SForIter(_, it, b, _): chkE(it); chkS(b);
			case SForRange(_, a, b, _, body, _): chkE(a); chkE(b); chkS(body);
			case SSwitch(subj, arms, def, _):
				chkE(subj);
				for (a in arms) { chkE(a.guard); chkS(a.body); }
				chkS(def);
			case STryCatch(t, _, _, c, f, _): chkS(t); chkS(c); chkS(f);
			case SReturn(v, _): chkE(v);
			case SThrow(v, _): chkE(v);
			case SBlock(ss, _): chkS(ss);
			case SBreak(_) | SContinue(_) | SComment(_):
			case SExt(ext):
				switch (ext) {
					case RSLetElse(_, init, eb): chkE(init); chkS(eb);
					case RSMatchArmBlock(_, g, b): chkE(g); chkS(b);
					case RSMutAssign(t, v): chkE(t); chkE(v);
					case RSLoop(b): chkS(b);
					case RSExprTail(e) | RSThrowPanic(e): chkE(e);
					case RSTryCatchPanic(t, _, _, c): chkS(t); chkS(c);
					case RSTryCatchMultiPanic(t, cs):
						chkS(t);
						for (c in cs) chkS(c.body);
					case RSRecFn(_, _, _, b):
						chkS(b);
				}
		}
		return found;
	}

	static function isStrElemRead(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, vecAliases:Array<String>):Bool {
		return switch (e.kind) {
			case EExt(REClone(inner)):
				switch (inner.kind) {
					case EIndex(recv, _): isAnyIdent(recv, vecAliases);
					case _: false;
				}
			case EIndex(recv, _): isAnyIdent(recv, vecAliases);
			case _: false;
		};
	}

	static function isSafeStrElemUse(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		elemAliases:Array<String>
	):Bool {
		var ok = true;
		function check(node:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (!ok || node == null) return;
			switch (node.kind) {
				case EIdent(n):
					if (elemAliases.indexOf(n) >= 0) ok = false;
				case ECall(TCTMethod(recv, m), args):
					if (isAnyIdent(recv, elemAliases) && (m == "as_str" || m == "len" || m == "is_empty") && args.length == 0) {
						return;
					}
					switch (recv.kind) {
						case EIdent(n) if (elemAliases.indexOf(n) >= 0):
							ok = false;
							return;
						case _:
							check(recv);
					}
					for (a in args) check(a);
				case EBinary(op, l, r) if (op == TBEq || op == TBNotEq):
					var lIsElem = isElemOrAsStr(l, elemAliases);
					var rIsElem = isElemOrAsStr(r, elemAliases);
					var lIsLit = isStrLit(l);
					var rIsLit = isStrLit(r);
					if ((lIsElem && rIsLit) || (rIsElem && lIsLit) || (lIsElem && rIsElem)) {
						return;
					}
					check(l);
					check(r);
				case EField(recv, _): check(recv);
				case EIndex(recv, idx): check(recv); check(idx);
				case EUnary(_, op): check(op);
				case EBinary(_, l, r): check(l); check(r);
				case ECast(inner, _, _): check(inner);
				case ECond(c, t, f): check(c); check(t); check(f);
				case EArrayLit(es) | ETupleLit(es): for (x in es) check(x);
				case ERecordLit(_, fs): for (f in fs) check(f.value);
				case ECall(target, args):
					switch (target) {
						case TCTClosure(callee): check(callee);
						case TCTMethod(recv, _): check(recv);
						case _:
					}
					for (a in args) check(a);
				case EExt(ext):
					switch (ext) {
						case RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner)
							| RERcRefCellNew(inner) | REBorrowCall(inner, _) | REBoxNew(inner):
							check(inner);
						case REVecMacro(es) | RESliceLit(es) | REPathCall(_, es):
							for (x in es) check(x);
						case REVecWithCapacity(cap): check(cap);
						case REFormatMacro(_, args): for (a in args) check(a);
						case REIfExpr(c, t, f): check(c); check(t); check(f);
						case REStructLit(_, fs, sp):
							for (f in fs) check(f.value);
							if (sp != null) check(sp);
						case REStaticMutexSet(_, v): check(v);
						case REStaticMutexGet(_):
						case REBlockUnit(_) | REUnsafe(_) | REMoveClosure(_, _, _) | REBorrowClosure(_, _, _)
							| REMatchArm(_, _) | REStructEnumMatch(_, _):
							if (exprMentionsAny(node, elemAliases)) ok = false;
					}
				case ELit(_) | EQualifiedIdent(_, _):
				case ELambda(_, _, _) | EBlockExpr(_, _):
					if (exprMentionsAny(node, elemAliases)) ok = false;
			}
		}
		check(e);
		return ok;
	}

	static function isStrLit(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		return unwrapLitToString(e) != null;
	}

	static function isElemOrAsStr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, elemAliases:Array<String>):Bool {
		return switch (e.kind) {
			case EIdent(n): elemAliases.indexOf(n) >= 0;
			case ECall(TCTMethod(recv, "as_str"), args) if (args.length == 0):
				isAnyIdent(recv, elemAliases);
			case _: false;
		};
	}

	public static function promoteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>
	):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		var out = stmts;
		var i = 0;
		while (i < out.length) {
			switch (out[i]) {
				case SLocal(vecName, ty, mutability, init, span)
					if (init != null && isVecStringType(ty) && isInitEligible(init) && i + 1 < out.length):
					var vecAliases:Array<String> = [vecName];
					var elemAliases:Array<String> = [];
					var tail = out.slice(i + 1);
					if (canPromoteStmts(tail, vecName, vecAliases, elemAliases)) {
						var nextInit = rewriteInit(init);
						var newOut:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> = out.slice(0, i);
						newOut.push(SLocal(vecName, vecStaticStrType(ty), mutability, nextInit, span));
						for (ts in tail) {
							newOut.push(rewriteStmt(ts, vecName, vecAliases, elemAliases));
						}
						out = newOut;
					}
				case _:
			}
			i++;
		}
		return out;
	}

	static function canPromoteStmts(
		stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>,
		vecName:String,
		vecAliases:Array<String>,
		elemAliases:Array<String>
	):Bool {
		for (s in stmts) {
			if (!canPromoteStmt(s, vecName, vecAliases, elemAliases)) return false;
		}
		return true;
	}

	static function canPromoteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		vecName:String,
		vecAliases:Array<String>,
		elemAliases:Array<String>
	):Bool {
		return switch (s) {
			case SLocal(name, ty, _, init, _):
				if (init == null) return true;
				if (ty == null || isRefToVecStringType(ty)) {
					switch (init.kind) {
						case EExt(RERef(false, inner)) if (isAnyIdent(inner, vecAliases)):
							if (vecAliases.indexOf(name) < 0) vecAliases.push(name);
							return true;
						case _:
					}
				}
				if ((ty == null || isStringType(ty)) && isStrElemRead(init, vecAliases)) {
					if (elemAliases.indexOf(name) < 0) elemAliases.push(name);
					return true;
				}
				canPromoteExpr(init, vecName, vecAliases, elemAliases);
			case SExpr(e, _):
				canPromoteExpr(e, vecName, vecAliases, elemAliases);
			case SAssign(t, _, v, _):
				!exprMentionsAny(t, vecAliases) && !exprMentionsAny(t, elemAliases)
					&& canPromoteExpr(v, vecName, vecAliases, elemAliases);
			case SIf(c, t, f, _):
				canPromoteExpr(c, vecName, vecAliases, elemAliases)
					&& canPromoteStmts(t, vecName, vecAliases, elemAliases)
					&& (f == null || canPromoteStmts(f, vecName, vecAliases, elemAliases));
			case SWhile(c, b, _):
				canPromoteExpr(c, vecName, vecAliases, elemAliases)
					&& canPromoteStmts(b, vecName, vecAliases, elemAliases);
			case SDoWhile(b, c, _):
				canPromoteStmts(b, vecName, vecAliases, elemAliases)
					&& canPromoteExpr(c, vecName, vecAliases, elemAliases);
			case SForRange(_, a, b, _, body, _):
				canPromoteExpr(a, vecName, vecAliases, elemAliases)
					&& canPromoteExpr(b, vecName, vecAliases, elemAliases)
					&& canPromoteStmts(body, vecName, vecAliases, elemAliases);
			case SBlock(ss, _):
				canPromoteStmts(ss, vecName, vecAliases, elemAliases);
			case SReturn(v, _):
				v == null || canPromoteExpr(v, vecName, vecAliases, elemAliases);
			case SThrow(v, _):
				canPromoteExpr(v, vecName, vecAliases, elemAliases);
			case SBreak(_) | SContinue(_) | SComment(_):
				true;
			case SSwitch(subj, arms, def, _):
				if (!canPromoteExpr(subj, vecName, vecAliases, elemAliases)) return false;
				for (a in arms) {
					if (a.guard != null && !canPromoteExpr(a.guard, vecName, vecAliases, elemAliases)) return false;
					if (!canPromoteStmts(a.body, vecName, vecAliases, elemAliases)) return false;
				}
				def == null || canPromoteStmts(def, vecName, vecAliases, elemAliases);
			case SExt(RSLetElse(_, init, eb)):
				canPromoteExpr(init, vecName, vecAliases, elemAliases)
					&& canPromoteStmts(eb, vecName, vecAliases, elemAliases);
			case SExt(RSMutAssign(t, v)):
				!exprMentionsAny(t, vecAliases) && !exprMentionsAny(t, elemAliases)
					&& canPromoteExpr(v, vecName, vecAliases, elemAliases);
			case SExt(RSLoop(b)):
				canPromoteStmts(b, vecName, vecAliases, elemAliases);
			case SExt(RSExprTail(e)):
				canPromoteExpr(e, vecName, vecAliases, elemAliases);
			case _:
				!stmtMentionsAny(s, vecAliases) && !stmtMentionsAny(s, elemAliases);
		};
	}

	static function canPromoteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		vecName:String,
		vecAliases:Array<String>,
		elemAliases:Array<String>
	):Bool {
		if (!exprMentionsAny(e, vecAliases) && !exprMentionsAny(e, elemAliases)) return true;
		if (exprMentionsAny(e, elemAliases) && !isSafeStrElemUse(e, elemAliases)) return false;
		var ok = true;
		function check(node:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
			if (!ok || node == null) return;
			switch (node.kind) {
				case EIdent(n):
					if (vecAliases.indexOf(n) >= 0) ok = false;
				case ECall(TCTMethod(recv, "push"), args) if (isIdentNamed(recv, vecName) && args.length == 1):
					if (unwrapLitToString(args[0]) == null) ok = false;
				case ECall(TCTMethod(recv, m), args) if (isAnyIdent(recv, vecAliases) && (m == "len" || m == "is_empty") && args.length == 0):
				case ECall(TCTMethod(recv, _), args):
					check(recv);
					for (a in args) check(a);
				case ECall(target, args):
					switch (target) {
						case TCTClosure(callee): check(callee);
						case _:
					}
					for (a in args) check(a);
				case EField(recv, _): check(recv);
				case EIndex(recv, idx): check(recv); check(idx);
				case EUnary(_, op): check(op);
				case EBinary(_, l, r): check(l); check(r);
				case ECast(inner, _, _): check(inner);
				case ECond(c, t, f): check(c); check(t); check(f);
				case EArrayLit(es) | ETupleLit(es): for (x in es) check(x);
				case ERecordLit(_, fs): for (f in fs) check(f.value);
				case EExt(ext):
					switch (ext) {
						case RERef(_, inner) | REDeref(inner) | REClone(inner) | RETryOp(inner)
							| RERcRefCellNew(inner) | REBorrowCall(inner, _) | REBoxNew(inner):
							check(inner);
						case REVecMacro(es) | RESliceLit(es) | REPathCall(_, es):
							for (x in es) check(x);
						case REVecWithCapacity(cap): check(cap);
						case REFormatMacro(_, args): for (a in args) check(a);
						case REIfExpr(c, t, f): check(c); check(t); check(f);
						case REStructLit(_, fs, sp):
							for (f in fs) check(f.value);
							if (sp != null) check(sp);
						case REStaticMutexSet(_, v): check(v);
						case REStaticMutexGet(_):
						case REBlockUnit(_) | REUnsafe(_) | REMoveClosure(_, _, _) | REBorrowClosure(_, _, _)
							| REMatchArm(_, _) | REStructEnumMatch(_, _):
							if (exprMentionsAny(node, vecAliases)) ok = false;
					}
				case ELit(_) | EQualifiedIdent(_, _):
				case ELambda(_, _, _) | EBlockExpr(_, _):
					if (exprMentionsAny(node, vecAliases)) ok = false;
			}
		}
		check(e);
		return ok;
	}

	static function rewriteInit(init:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (init.kind) {
			case EExt(REVecMacro(elems)):
				var nextElems:Array<TExpr<RustStmtExt, RustExprExt, RustTyExt>> = [];
				for (el in elems) {
					var lit = unwrapLitToString(el);
					nextElems.push(lit != null ? lit : el);
				}
				CoreAst.mkExpr(EExt(REVecMacro(nextElems)), vecStaticStrType(init.ty), init.span);
			case _:
				CoreAst.mkExpr(init.kind, vecStaticStrType(init.ty), init.span);
		};
	}

	static function rewriteStmt(
		s:TStmt<RustStmtExt, RustExprExt, RustTyExt>,
		vecName:String,
		vecAliases:Array<String>,
		elemAliases:Array<String>
	):TStmt<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (s) {
			case SLocal(name, ty, mutability, init, span):
				if (init != null && vecAliases.indexOf(name) >= 0 && (ty == null || isRefToVecStringType(ty))) {
					var newRefTy = TTyExt(RTRef(false, null, vecStaticStrType(switch (ty) {
						case TTyExt(RTRef(_, _, inner)): inner;
						case _: ty != null ? ty : TTyArray(TTyScalar(TSString), true);
					})));
					return SLocal(name, newRefTy, mutability, init, span);
				}
				if (init != null && elemAliases.indexOf(name) >= 0 && (ty == null || isStringType(ty))) {
					var unwrapped = switch (init.kind) {
						case EExt(REClone(inner)): inner;
						case _: init;
					};
					return SLocal(name, staticStrType(), mutability, CoreAst.mkExpr(unwrapped.kind, staticStrType(), unwrapped.span), span);
				}
				SLocal(name, ty, mutability, init != null ? rewriteExpr(init, vecName, elemAliases) : null, span);
			case SExpr(e, span):
				SExpr(rewriteExpr(e, vecName, elemAliases), span);
			case SAssign(t, op, v, span):
				SAssign(t, op, rewriteExpr(v, vecName, elemAliases), span);
			case SIf(c, t, f, span):
				SIf(
					rewriteExpr(c, vecName, elemAliases),
					[for (x in t) rewriteStmt(x, vecName, vecAliases, elemAliases)],
					f != null ? [for (x in f) rewriteStmt(x, vecName, vecAliases, elemAliases)] : null,
					span
				);
			case SWhile(c, b, span):
				SWhile(
					rewriteExpr(c, vecName, elemAliases),
					[for (x in b) rewriteStmt(x, vecName, vecAliases, elemAliases)],
					span
				);
			case SDoWhile(b, c, span):
				SDoWhile(
					[for (x in b) rewriteStmt(x, vecName, vecAliases, elemAliases)],
					rewriteExpr(c, vecName, elemAliases),
					span
				);
			case SForRange(it, a, b, inc, body, span):
				SForRange(
					it,
					rewriteExpr(a, vecName, elemAliases),
					rewriteExpr(b, vecName, elemAliases),
					inc,
					[for (x in body) rewriteStmt(x, vecName, vecAliases, elemAliases)],
					span
				);
			case SBlock(ss, span):
				SBlock([for (x in ss) rewriteStmt(x, vecName, vecAliases, elemAliases)], span);
			case SReturn(v, span):
				SReturn(v != null ? rewriteExpr(v, vecName, elemAliases) : null, span);
			case SThrow(v, span):
				SThrow(rewriteExpr(v, vecName, elemAliases), span);
			case SSwitch(subj, arms, def, span):
				var nextArms = [];
				for (a in arms) {
					nextArms.push({
						pattern: a.pattern,
						guard: a.guard != null ? rewriteExpr(a.guard, vecName, elemAliases) : null,
						body: [for (x in a.body) rewriteStmt(x, vecName, vecAliases, elemAliases)]
					});
				}
				SSwitch(
					rewriteExpr(subj, vecName, elemAliases),
					nextArms,
					def != null ? [for (x in def) rewriteStmt(x, vecName, vecAliases, elemAliases)] : null,
					span
				);
			case SExt(RSLetElse(pat, init, eb)):
				SExt(RSLetElse(pat, rewriteExpr(init, vecName, elemAliases), [for (x in eb) rewriteStmt(x, vecName, vecAliases, elemAliases)]));
			case SExt(RSMutAssign(t, v)):
				SExt(RSMutAssign(t, rewriteExpr(v, vecName, elemAliases)));
			case SExt(RSLoop(b)):
				SExt(RSLoop([for (x in b) rewriteStmt(x, vecName, vecAliases, elemAliases)]));
			case SExt(RSExprTail(e)):
				SExt(RSExprTail(rewriteExpr(e, vecName, elemAliases)));
			case _:
				s;
		};
	}

	static function rewriteExpr(
		e:TExpr<RustStmtExt, RustExprExt, RustTyExt>,
		vecName:String,
		elemAliases:Array<String>
	):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EIdent(n) if (elemAliases.indexOf(n) >= 0):
				CoreAst.mkExpr(e.kind, staticStrType(), e.span);
			case ECall(TCTMethod(recv, "push"), args) if (isIdentNamed(recv, vecName) && args.length == 1):
				var lit = unwrapLitToString(args[0]);
				if (lit != null) {
					CoreAst.mkExpr(ECall(TCTMethod(recv, "push"), [lit]), e.ty, e.span);
				} else {
					e;
				}
			case ECall(TCTMethod(recv, "as_str"), args) if (isAnyIdent(recv, elemAliases) && args.length == 0):
				CoreAst.mkExpr(recv.kind, staticStrType(), e.span);
			case ECall(TCTMethod(recv, m), args):
				CoreAst.mkExpr(ECall(TCTMethod(rewriteExpr(recv, vecName, elemAliases), m), [for (a in args) rewriteExpr(a, vecName, elemAliases)]), e.ty, e.span);
			case ECall(target, args):
				CoreAst.mkExpr(ECall(target, [for (a in args) rewriteExpr(a, vecName, elemAliases)]), e.ty, e.span);
			case EField(recv, name):
				CoreAst.mkExpr(EField(rewriteExpr(recv, vecName, elemAliases), name), e.ty, e.span);
			case EIndex(recv, idx):
				CoreAst.mkExpr(EIndex(rewriteExpr(recv, vecName, elemAliases), rewriteExpr(idx, vecName, elemAliases)), e.ty, e.span);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, rewriteExpr(inner, vecName, elemAliases)), e.ty, e.span);
			case EBinary(op, l, r) if (op == TBEq || op == TBNotEq):
				var lIsElem = isElemOrAsStr(l, elemAliases);
				var rIsElem = isElemOrAsStr(r, elemAliases);
				var lLit = unwrapLitToString(l);
				var rLit = unwrapLitToString(r);
				if (lIsElem && rLit != null) {
					CoreAst.mkExpr(EBinary(op, rewriteExpr(l, vecName, elemAliases), rLit), e.ty, e.span);
				} else if (rIsElem && lLit != null) {
					CoreAst.mkExpr(EBinary(op, lLit, rewriteExpr(r, vecName, elemAliases)), e.ty, e.span);
				} else {
					CoreAst.mkExpr(EBinary(op, rewriteExpr(l, vecName, elemAliases), rewriteExpr(r, vecName, elemAliases)), e.ty, e.span);
				}
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, rewriteExpr(l, vecName, elemAliases), rewriteExpr(r, vecName, elemAliases)), e.ty, e.span);
			case ECast(inner, t, k):
				CoreAst.mkExpr(ECast(rewriteExpr(inner, vecName, elemAliases), t, k), e.ty, e.span);
			case ECond(c, t, f):
				CoreAst.mkExpr(ECond(rewriteExpr(c, vecName, elemAliases), rewriteExpr(t, vecName, elemAliases), rewriteExpr(f, vecName, elemAliases)), e.ty, e.span);
			case EExt(REIfExpr(c, t, f)):
				CoreAst.mkExpr(EExt(REIfExpr(rewriteExpr(c, vecName, elemAliases), rewriteExpr(t, vecName, elemAliases), rewriteExpr(f, vecName, elemAliases))), e.ty, e.span);
			case EExt(REClone(inner)):
				CoreAst.mkExpr(EExt(REClone(rewriteExpr(inner, vecName, elemAliases))), e.ty, e.span);
			case EExt(RERef(isMut, inner)):
				CoreAst.mkExpr(EExt(RERef(isMut, rewriteExpr(inner, vecName, elemAliases))), e.ty, e.span);
			case EExt(REFormatMacro(fmt, args)):
				CoreAst.mkExpr(EExt(REFormatMacro(fmt, [for (a in args) rewriteExpr(a, vecName, elemAliases)])), e.ty, e.span);
			case _:
				e;
		};
	}
}

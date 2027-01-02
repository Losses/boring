package brbr.passes;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.UseMode;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;

/**
 * Closed-list inline array operation expansion pass over `bir.IrExpr`.
 *
 * Migrated from `packages/compiler/PipelineExpander.hx`:
 * Lowers inline literal-callback array calls (`map`, `filter`, `forEach`,
 * `any`, `all`, `firstOrNull`, `sumOf`, `mapNotNull`, `flatMap`,
 * `associate`, `sortedBy`, `groupBy`) into explicit structured loops
 * (`ERangeFor`, `EVar`, `EIf`, `EBlock`).
 */
class PipelineExpandPass {
	public static var lastExpandedCount:Int = 0;

	var nextVarId:Int;
	public var expandedCount:Int;

	public function new(startVarId:Int = -1) {
		this.nextVarId = startVarId;
		this.expandedCount = 0;
	}

	public static function isSupportedOp(name:String):Bool {
		return switch (name) {
			case "map" | "mapWithIndex" | "filter" | "forEach" | "any" | "all" | "firstOrNull"
				| "sumOf" | "sumOfFloat" | "sumOfInt" | "mapNotNull" | "flatMap" | "associate" | "sortedBy" | "sortBy" | "groupBy":
				true;
			case _:
				false;
		};
	}

	public static function run(view:IrView, ctx:CompileContext):Void {
		var pass = new PipelineExpandPass(scanMaxVarId(view.program) + 1);
		view.program = pass.expandProgramReturning(view.program, view.symtab);
		lastExpandedCount = pass.expandedCount;
	}

	public function expandProgram(program:IrProgram, symtab:IrSymtab):Int {
		expandProgramReturning(program, symtab);
		return expandedCount;
	}

	public function expandProgramReturning(program:IrProgram, symtab:IrSymtab):IrProgram {
		if (nextVarId < 0) {
			nextVarId = scanMaxVarId(program) + 1;
		}
		var mi = 0;
		while (mi < program.modules.length) {
			var di = 0;
			while (di < program.modules[mi].decls.length) {
				var updated = switch (program.modules[mi].decls[di]) {
					case IDClass(d):
						if (d.ctor != null) {
							d.ctor = expandField(d.ctor, symtab);
						}
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDClass(d);
					case IDInterface(d):
						if (d.ctor != null) {
							d.ctor = expandField(d.ctor, symtab);
						}
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDInterface(d);
					case IDAbstract(d):
						d.fields = expandFields(d.fields, symtab);
						d.statics = expandFields(d.statics, symtab);
						IDAbstract(d);
					case other:
						other;
				};
				program.modules[mi].decls[di] = updated;
				di = di + 1;
			}
			mi = mi + 1;
		}
		return program;
	}

	function expandFields(fields:Array<IrField>, symtab:IrSymtab):Array<IrField> {
		var i = 0;
		while (i < fields.length) {
			fields[i] = expandField(fields[i], symtab);
			i = i + 1;
		}
		return fields;
	}

	function expandField(field:IrField, symtab:IrSymtab):IrField {
		if (field.init != null) {
			field.init = expandExpr(field.init, symtab);
		}
		switch (field.kind) {
			case IFKVar(_, _):
			case IFKMethod(func):
				if (func.body != null) {
					func.body = expandExpr(func.body, symtab, func.retTy);
					field.kind = IFKMethod(func);
				}
		}
		return field;
	}

	public function expandExpr(e:IrExpr, symtab:IrSymtab, ?expectedRetTy:IrType):IrExpr {
		function rewrite(node:IrExpr):IrExpr {
			switch (node.kind) {
				case EFunction(fn):
					var nextArgs:Array<IrVar> = [];
					var ai = 0;
					while (ai < fn.args.length) {
						var a = fn.args[ai];
						nextArgs.push(a.defaultExpr != null ? ExprNorm.cloneVarWithDefault(a, expandExpr(a.defaultExpr, symtab, a.ty)) : a);
						ai = ai + 1;
					}
					return ExprNorm.cloneExpr(node, EFunction({
						args: nextArgs,
						retTy: fn.retTy,
						body: fn.body != null ? expandExpr(fn.body, symtab, fn.retTy) : null,
						resultEscape: fn.resultEscape,
						flowFrame: fn.flowFrame,
						deferStack: fn.deferStack,
						span: fn.span
					}));
				case EReturn(retExpr) if (retExpr != null && expectedRetTy != null && !isUnknownOrDynTy(expectedRetTy) && !expectedRetTy.match(TVoid)):
					var innerRet = ExprNorm.stripWrap(retExpr);
					switch (innerRet.kind) {
						case ECall(callee, args) if (args.length == 1):
							switch (ExprNorm.stripWrap(callee).kind) {
								case EField(target, opName, false) if (opName == "mapWithIndex"):
									var elemTy = ExprNorm.arrayElementType(target.ty, symtab);
									var mapLambda = extractTwoArgLambda(args[0]);
									if (ExprNorm.arrayElementType(expectedRetTy, symtab) != null && elemTy != null && mapLambda != null && mapLambda.body != null) {
										var body = unwrapDirectTrailingReturn(unwrapSingleReturnBody(mapLambda.body));
										if (!containsReturn(body)) {
											expandedCount = expandedCount + 1;
											var expanded = expandMapWithIndex(expectedRetTy, rewrite(target), elemTy, mapLambda.args[0], mapLambda.args[1], rewrite(body), mapLambda.retTy, innerRet.span);
											return { kind: EReturn(expanded), ty: node.ty, span: node.span, floatRole: node.floatRole, useMode: node.useMode };
										}
									}
								case _:
							}
						case _:
					}
				case ECall(callee, args) if (args.length == 1):
					switch (ExprNorm.stripWrap(callee).kind) {
						case EField(target, outerOp, false) if (isFusableOuterOp(outerOp)):
							var fused = tryFuseChain(node, outerOp, args[0], target, symtab, rewrite);
							if (fused != null) {
								expandedCount = expandedCount + 1;
								return fused;
							}
						case _:
					}
				case _:
			}
			var mapped = ExprNorm.mapChildren(node, rewrite);
			return switch (mapped.kind) {
				case ECall(callee, args) if (args.length == 1):
					switch (ExprNorm.stripWrap(callee).kind) {
						case EField(target, opName, false) if (opName == "sortBy"):
							var elemTy = ExprNorm.arrayElementType(target.ty, symtab);
							var cmpLambda = extractTwoArgLambda(args[0]);
							if (elemTy == null || cmpLambda == null || cmpLambda.body == null) {
								mapped;
							} else {
								expandedCount = expandedCount + 1;
								expandSortBy(mapped.ty, target, elemTy, args[0], mapped.span);
							}
						case EField(target, opName, false) if (opName == "mapWithIndex"):
							var elemTy = ExprNorm.arrayElementType(target.ty, symtab);
							var mapLambda = extractTwoArgLambda(args[0]);
							if (elemTy == null || mapLambda == null || mapLambda.body == null) {
								mapped;
							} else {
								var body = unwrapDirectTrailingReturn(unwrapSingleReturnBody(mapLambda.body));
								if (containsReturn(body)) {
									mapped;
								} else {
									expandedCount = expandedCount + 1;
									expandMapWithIndex(mapped.ty, target, elemTy, mapLambda.args[0], mapLambda.args[1], body, mapLambda.retTy, mapped.span);
								}
							}
						case EField(target, opName, false) if (isSupportedOp(opName)):
							var elemTy = ExprNorm.arrayElementType(target.ty, symtab);
							var lambda = extractSingleArgLambda(args[0]);
							if (elemTy == null || lambda == null || lambda.body == null) {
								mapped;
							} else {
								var lowered = expandOp(opName, mapped, target, elemTy, lambda, symtab);
								if (lowered != null) {
									expandedCount = expandedCount + 1;
									lowered;
								} else {
									mapped;
								}
							}
						case _:
							mapped;
					}
				case _:
					mapped;
			};
		}
		return rewrite(e);
	}

	static function isFusableOuterOp(name:String):Bool {
		return switch (name) {
			case "map" | "filter" | "sumOf" | "sumOfFloat" | "sumOfInt" | "groupBy": true;
			case _: false;
		};
	}

	function tryFuseChain(
		outerCall:IrExpr,
		outerOp:String,
		outerArg:IrExpr,
		target:IrExpr,
		symtab:IrSymtab,
		rewrite:IrExpr->IrExpr
	):Null<IrExpr> {
		var innerNode = ExprNorm.stripWrap(target);
		return switch (innerNode.kind) {
			case ECall(innerCallee, innerArgs) if (innerArgs.length == 1):
				switch (ExprNorm.stripWrap(innerCallee).kind) {
					case EField(innerArr, innerOp, false):
						if (!((innerOp == "filter" && (outerOp == "map" || outerOp == "filter" || outerOp == "groupBy" || outerOp == "sumOf" || outerOp == "sumOfFloat" || outerOp == "sumOfInt"))
							|| (innerOp == "map" && outerOp == "map"))) {
							return null;
						}
						var innerElemTy = ExprNorm.arrayElementType(innerArr.ty, symtab);
						var midElemTy = ExprNorm.arrayElementType(innerNode.ty, symtab);
						var innerLambda = extractSingleArgLambda(innerArgs[0]);
						var outerLambda = extractSingleArgLambda(outerArg);
						if (innerElemTy == null || midElemTy == null || innerLambda == null || outerLambda == null
							|| innerLambda.body == null || outerLambda.body == null) {
							return null;
						}
						var innerBody = unwrapTailReturns(unwrapSingleReturnBody(innerLambda.body));
						var outerBody = unwrapTailReturns(unwrapSingleReturnBody(outerLambda.body));
						if (!isFusionSafeExpr(innerBody) || !isFusionSafeExpr(outerBody)) {
							return null;
						}
						var arr = rewrite(innerArr);
						innerBody = rewrite(innerBody);
						outerBody = rewrite(outerBody);
						var span = outerCall.span;
						var resTy = outerCall.ty;
						var used = collectUsedPipeNames(innerBody);
						var outerUsed = collectUsedPipeNames(outerBody);
						for (k in outerUsed.keys()) used.set(k, true);
						var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
						var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
						var inParam = innerLambda.args[0];
						var outParam = outerLambda.args[0];
						if (innerOp == "filter" && outerOp == "map") {
							var out = freshPipeVar("_pipe_out", used, resTy, false, span);
							var item = freshPipeVar("_pipe_item", used, innerElemTy, false, span);
							var cond = substituteLocal(innerBody, inParam.id, mkLocal(item, span));
							var mapped = substituteLocal(outerBody, outParam.id, mkLocal(item, span));
							var pushStmt = mkMethodCall(mkLocal(out, span), "push", [mapped], TVoid, span);
							var loopBody = mkBlock([
								mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), innerElemTy, span), span),
								mkExpr(EIf(cond, pushStmt, null), TVoid, span)
							], TVoid, span);
							var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
							mkBlock([
								mkVarDecl(src, arr, span),
								mkVarDecl(out, mkExpr(EArrayDecl([]), resTy, span), span),
								loop,
								mkLocal(out, span)
							], resTy, span);
						} else if (innerOp == "filter" && outerOp == "filter") {
							var out = freshPipeVar("_pipe_out", used, resTy, false, span);
							var item = freshPipeVar("_pipe_item", used, innerElemTy, false, span);
							var cond1 = substituteLocal(innerBody, inParam.id, mkLocal(item, span));
							var cond2 = substituteLocal(outerBody, outParam.id, mkLocal(item, span));
							var pushStmt = mkMethodCall(mkLocal(out, span), "push", [mkLocal(item, span)], TVoid, span);
							var innerIf = mkExpr(EIf(cond2, pushStmt, null), TVoid, span);
							var loopBody = mkBlock([
								mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), innerElemTy, span), span),
								mkExpr(EIf(cond1, innerIf, null), TVoid, span)
							], TVoid, span);
							var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
							mkBlock([
								mkVarDecl(src, arr, span),
								mkVarDecl(out, mkExpr(EArrayDecl([]), resTy, span), span),
								loop,
								mkLocal(out, span)
							], resTy, span);
						} else if (innerOp == "filter" && outerOp == "groupBy") {
							var builderTy = sortedMapBuilderType(resTy);
							var useBuilder = builderTy != null;
							var outTy = useBuilder ? builderTy : resTy;
							var out = freshPipeVar("_pipe_groups", used, outTy, true, span);
							var item = freshPipeVar("_pipe_item", used, innerElemTy, false, span);
							var cond = substituteLocal(innerBody, inParam.id, mkLocal(item, span));
							var pairBody = extractKeyValuePair(outerBody);
							var rawKeyExpr = pairBody != null ? pairBody.keyExpr : outerBody;
							var rawValExpr = pairBody != null ? pairBody.valExpr : null;
							var valTy = rawValExpr != null ? rawValExpr.ty : innerElemTy;
							var key = freshPipeVar("_pipe_key", used, rawKeyExpr.ty, false, span);
							var bucketTy = TClass("Array", [valTy]);
							var bucket = freshPipeVar("_pipe_bucket", used, TNull(bucketTy), false, span);
							var nextBucket = freshPipeVar("_pipe_next", used, bucketTy, true, span);
							var keyInit = substituteLocal(rawKeyExpr, outParam.id, mkLocal(item, span));
							var pushVal = rawValExpr != null ? substituteLocal(rawValExpr, outParam.id, mkLocal(item, span)) : mkLocal(item, span);
							var isPresent = mkExpr(EBinOp(BONotEq, mkLocal(bucket, span), mkExpr(EConst(ICNull), TNull(bucketTy), span)), TBool, span);
							var unwrapBucket = mkExpr(
								EIf(isPresent, mkExpr(ELocal(bucket), bucketTy, span), mkExpr(EArrayDecl([]), bucketTy, span)),
								bucketTy,
								span
							);
							var pushStmt = mkMethodCall(mkLocal(nextBucket, span), "push", [pushVal], TVoid, span);
							var putStmt = mkMethodCall(mkLocal(out, span), useBuilder ? "put" : "set", [mkLocal(key, span), mkLocal(nextBucket, span)], TVoid, span);
							var insertBlock = mkBlock([
								mkVarDecl(key, keyInit, span),
								mkVarDecl(bucket, mkMethodCall(mkLocal(out, span), "get", [mkLocal(key, span)], TNull(bucketTy), span), span),
								mkVarDecl(nextBucket, unwrapBucket, span),
								pushStmt,
								putStmt
							], TVoid, span);
							var loopBody = mkBlock([
								mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), innerElemTy, span), span),
								mkExpr(EIf(cond, insertBlock, null), TVoid, span)
							], TVoid, span);
							var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
							var mapInit = useBuilder ? mkMapBuilderInit(builderTy, span) : mkMapInit(resTy, span);
							var resultExpr = useBuilder ? mkMethodCall(mkLocal(out, span), "build", [], resTy, span) : mkLocal(out, span);
							mkBlock([
								mkVarDecl(src, arr, span),
								mkVarDecl(out, mapInit, span),
								loop,
								resultExpr
							], resTy, span);
						} else if (innerOp == "map" && outerOp == "map") {
							var out = freshPipeVar("_pipe_out", used, resTy, false, span);
							var item = freshPipeVar("_pipe_item", used, innerElemTy, false, span);
							var mid = freshPipeVar("_pipe_mid", used, midElemTy, false, span);
							var midInit = substituteLocal(innerBody, inParam.id, mkLocal(item, span));
							var mapped = substituteLocal(outerBody, outParam.id, mkLocal(mid, span));
							var pushStmt = mkMethodCall(mkLocal(out, span), "push", [mapped], TVoid, span);
							var loopBody = mkBlock([
								mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), innerElemTy, span), span),
								mkVarDecl(mid, midInit, span),
								pushStmt
							], TVoid, span);
							var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
							mkBlock([
								mkVarDecl(src, arr, span),
								mkVarDecl(out, mkExpr(EArrayDecl([]), resTy, span), span),
								loop,
								mkLocal(out, span)
							], resTy, span);
						} else {
							var isFloat = switch (resTy) {
								case TFloat(_): true;
								case _: false;
							};
							var acc = freshPipeVar("_pipe_sum", used, resTy, true, span);
							if (isFloat) {
								acc.floatRole = FRAccumulator;
							}
							var item = freshPipeVar("_pipe_item", used, innerElemTy, false, span);
							var cond = substituteLocal(innerBody, inParam.id, mkLocal(item, span));
							var val = substituteLocal(outerBody, outParam.id, mkLocal(item, span));
							var addStmt = mkExpr(EBinOp(BOAssignOp(BOAdd), mkLocal(acc, span), val), resTy, span);
							var initZero = isFloat ? mkExpr(EConst(ICFloat("0.0")), resTy, span) : mkInt(0, span);
							var loopBody = mkBlock([
								mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), innerElemTy, span), span),
								mkExpr(EIf(cond, addStmt, null), TVoid, span)
							], TVoid, span);
							var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
							mkBlock([
								mkVarDecl(src, arr, span),
								mkVarDecl(acc, initZero, span),
								loop,
								mkLocal(acc, span)
							], resTy, span);
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	static function unwrapDirectTrailingReturn(e:IrExpr):IrExpr {
		var cur = ExprNorm.stripWrap(e);
		return switch (cur.kind) {
			case EReturn(v) if (v != null):
				v;
			case EBlock(stmts) if (stmts.length > 0):
				var last = ExprNorm.stripWrap(stmts[stmts.length - 1]);
				switch (last.kind) {
					case EReturn(v) if (v != null):
						var next = stmts.copy();
						next[next.length - 1] = v;
						mkBlock(next, v.ty, cur.span);
					case _:
						cur;
				}
			case _:
				cur;
		};
	}

	static function isVoidOrErrorTy(ty:IrType):Bool {
		return switch (ty) {
			case TVoid | TError: true;
			case _: false;
		};
	}

	static function unwrapTailReturns(e:IrExpr):IrExpr {
		var cur = ExprNorm.stripWrap(e);
		return switch (cur.kind) {
			case EReturn(v) if (v != null):
				unwrapTailReturns(v);
			case EIf(cond, thenE, elseE) if (elseE != null):
				var t2 = unwrapTailReturns(thenE);
				var e2 = unwrapTailReturns(elseE);
				var ifTy = isVoidOrErrorTy(t2.ty) ? e2.ty : t2.ty;
				mkExpr(EIf(cond, t2, e2), ifTy, cur.span);
			case EBlock(stmts) if (stmts.length > 0):
				if (stmts.length >= 2) {
					var last = ExprNorm.stripWrap(stmts[stmts.length - 1]);
					var prev = ExprNorm.stripWrap(stmts[stmts.length - 2]);
					switch (prev.kind) {
						case EIf(cond, thenE, null) if (hasReturnTail(thenE)):
							var then2 = unwrapTailReturns(thenE);
							var last2 = unwrapTailReturns(last);
							var foldedTy = isVoidOrErrorTy(then2.ty) ? last2.ty : then2.ty;
							var folded = mkExpr(EIf(cond, then2, last2), foldedTy, cur.span);
							if (stmts.length == 2) {
								return folded;
							}
							var prefix = stmts.slice(0, stmts.length - 2);
							prefix.push(folded);
							return unwrapTailReturns(mkBlock(prefix, foldedTy, cur.span));
						case _:
					}
				}
				var next = stmts.copy();
				next[next.length - 1] = unwrapTailReturns(next[next.length - 1]);
				mkBlock(next, next[next.length - 1].ty, cur.span);
			case _:
				cur;
		};
	}

	static function hasReturnTail(e:IrExpr):Bool {
		var cur = ExprNorm.stripWrap(e);
		return switch (cur.kind) {
			case EReturn(v): v != null;
			case EBlock(stmts) if (stmts.length > 0): hasReturnTail(stmts[stmts.length - 1]);
			case _: false;
		};
	}

	static function isFusionSafeExpr(e:IrExpr):Bool {
		var safe = true;
		function check(node:IrExpr):IrExpr {
			if (!safe) return node;
			switch (node.kind) {
				case EBinOp(BOAssign, _, _) | EBinOp(BOAssignOp(_), _, _)
					| EUnOp(UOIncrement, _, _) | EUnOp(UODecrement, _, _)
					| ENew(_, _, _)
					| EReturn(_) | EThrow(_) | EBreak | EContinue
					| EWhile(_, _, _) | ERangeFor(_, _, _, _):
					safe = false;
					return node;
				case ECall(_, _):
					safe = false;
					return node;
				case _:
					return ExprNorm.mapChildren(node, check);
			}
		}
		check(e);
		return safe;
	}

	function expandOp(
		opName:String,
		callExpr:IrExpr,
		arrayExpr:IrExpr,
		elemTy:IrType,
		lambda:IrFunc,
		symtab:IrSymtab
	):Null<IrExpr> {
		var span = callExpr.span;
		var paramVar = lambda.args[0];
		var body = lambda.body;
		if (body == null) {
			return null;
		}
		body = unwrapDirectTrailingReturn(unwrapSingleReturnBody(body));
		if (containsReturn(body)) {
			return null;
		}
		return switch (opName) {
			case "map":
				expandMap(callExpr.ty, arrayExpr, elemTy, paramVar, body, lambda.retTy, span);
			case "filter":
				expandFilter(callExpr.ty, arrayExpr, elemTy, paramVar, body, span);
			case "forEach":
				expandForEach(arrayExpr, elemTy, paramVar, body, span);
			case "any":
				expandAny(arrayExpr, elemTy, paramVar, body, span);
			case "all":
				expandAll(arrayExpr, elemTy, paramVar, body, span);
			case "firstOrNull":
				expandFirstOrNull(callExpr.ty, arrayExpr, elemTy, paramVar, body, span);
			case "sumOf" | "sumOfFloat" | "sumOfInt":
				expandSumOf(callExpr.ty, arrayExpr, elemTy, paramVar, body, span);
			case "mapNotNull":
				expandMapNotNull(callExpr.ty, arrayExpr, elemTy, paramVar, body, symtab, span);
			case "flatMap":
				expandFlatMap(callExpr.ty, arrayExpr, elemTy, paramVar, body, symtab, span);
			case "associate":
				expandAssociate(callExpr.ty, arrayExpr, elemTy, paramVar, body, span);
			case "sortedBy":
				expandSortedBy(callExpr.ty, arrayExpr, elemTy, paramVar, body, span);
			case "groupBy":
				expandGroupBy(callExpr.ty, arrayExpr, elemTy, paramVar, body, span);
			case _:
				null;
		};
	}

	function expandMap(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, lambdaRetTy:IrType, span:IrSpan):IrExpr {
		var inferredBodyTy = inferBodyReturnTy(body);
		var mapElemTy = inferredBodyTy != null ? inferredBodyTy : body.ty;
		if (isUnknownOrDynTy(mapElemTy) || mapElemTy.match(TVoid)) {
			if (!isUnknownOrDynTy(lambdaRetTy) && !lambdaRetTy.match(TVoid)) {
				mapElemTy = lambdaRetTy;
			}
		}
		var actualResTy = (isUnknownOrDynTy(resTy) || resTy.match(TVoid)) ? TClass("Array", [mapElemTy]) : resTy;
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var out = freshPipeVar("_pipe_out", used, actualResTy, false, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var mappedBody = substituteLocal(body, p.id, mkLocal(item, span));
		var pushStmt = mkMethodCall(mkLocal(out, span), "push", [mappedBody], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			pushStmt
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mkExpr(EArrayDecl([]), actualResTy, span), span),
			loop,
			mkLocal(out, span)
		], actualResTy, span);
	}

	function expandMapWithIndex(resTy:IrType, arr:IrExpr, elemTy:IrType, pElem:IrVar, pIdx:IrVar, body:IrExpr, lambdaRetTy:IrType, span:IrSpan):IrExpr {
		var inferredBodyTy = inferBodyReturnTy(body);
		var mapElemTy = inferredBodyTy != null ? inferredBodyTy : body.ty;
		if (isUnknownOrDynTy(mapElemTy) || mapElemTy.match(TVoid)) {
			if (!isUnknownOrDynTy(lambdaRetTy) && !lambdaRetTy.match(TVoid)) {
				mapElemTy = lambdaRetTy;
			}
		}
		var actualResTy = (isUnknownOrDynTy(resTy) || resTy.match(TVoid)) ? TClass("Array", [mapElemTy]) : resTy;
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var out = freshPipeVar("_pipe_out", used, actualResTy, false, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var withElem = substituteLocal(body, pElem.id, mkLocal(item, span));
		var mappedBody = substituteLocal(withElem, pIdx.id, mkLocal(idx, span));
		var pushStmt = mkMethodCall(mkLocal(out, span), "push", [mappedBody], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			pushStmt
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mkExpr(EArrayDecl([]), actualResTy, span), span),
			loop,
			mkLocal(out, span)
		], actualResTy, span);
	}

	function expandFilter(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var out = freshPipeVar("_pipe_out", used, resTy, false, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var cond = substituteLocal(body, p.id, mkLocal(item, span));
		var pushStmt = mkMethodCall(mkLocal(out, span), "push", [mkLocal(item, span)], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkExpr(EIf(cond, pushStmt, null), TVoid, span)
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mkExpr(EArrayDecl([]), resTy, span), span),
			loop,
			mkLocal(out, span)
		], resTy, span);
	}

	function expandForEach(arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			substituteLocal(body, p.id, mkLocal(item, span))
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			loop
		], TVoid, span);
	}

	function expandAny(arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var found = freshPipeVar("_pipe_any", used, TBool, true, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var cond = substituteLocal(body, p.id, mkLocal(item, span));
		var setAndBreak = mkBlock([
			mkAssign(mkLocal(found, span), mkBool(true, span), span),
			mkExpr(EBreak, TVoid, span)
		], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkExpr(EIf(cond, setAndBreak, null), TVoid, span)
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(found, mkBool(false, span), span),
			loop,
			mkLocal(found, span)
		], TBool, span);
	}

	function expandAll(arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var ok = freshPipeVar("_pipe_all", used, TBool, true, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var cond = mkExpr(EUnOp(UONot, false, substituteLocal(body, p.id, mkLocal(item, span))), TBool, span);
		var setAndBreak = mkBlock([
			mkAssign(mkLocal(ok, span), mkBool(false, span), span),
			mkExpr(EBreak, TVoid, span)
		], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkExpr(EIf(cond, setAndBreak, null), TVoid, span)
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(ok, mkBool(true, span), span),
			loop,
			mkLocal(ok, span)
		], TBool, span);
	}

	function expandFirstOrNull(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var out = freshPipeVar("_pipe_first", used, resTy, true, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var cond = substituteLocal(body, p.id, mkLocal(item, span));
		var setAndBreak = mkBlock([
			mkAssign(mkLocal(out, span), mkLocal(item, span), span),
			mkExpr(EBreak, TVoid, span)
		], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkExpr(EIf(cond, setAndBreak, null), TVoid, span)
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mkExpr(EConst(ICNull), resTy, span), span),
			loop,
			mkLocal(out, span)
		], resTy, span);
	}

	function expandSumOf(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var isFloat = switch (resTy) {
			case TFloat(_): true;
			case _: false;
		};
		var acc = freshPipeVar("_pipe_sum", used, resTy, true, span);
		if (isFloat) {
			acc.floatRole = FRAccumulator;
		}
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var val = substituteLocal(body, p.id, mkLocal(item, span));
		var addStmt = mkExpr(EBinOp(BOAssignOp(BOAdd), mkLocal(acc, span), val), resTy, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			addStmt
		], TVoid, span);
		var initZero = isFloat ? mkExpr(EConst(ICFloat("0.0")), resTy, span) : mkInt(0, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(acc, initZero, span),
			loop,
			mkLocal(acc, span)
		], resTy, span);
	}

	function isUnknownOrDynTy(ty:IrType):Bool {
		return switch (ty) {
			case TVoid | TError: true;
			case TClass("Dynamic", _): true;
			case _: false;
		};
	}

	function inferBodyReturnTy(body:IrExpr):Null<IrType> {
		if (!isUnknownOrDynTy(body.ty)) {
			return body.ty;
		}
		var found:Null<IrType> = null;
		function walk(e:IrExpr):Void {
			if (found != null) return;
			switch (e.kind) {
				case EReturn(v) if (v != null):
					if (!isUnknownOrDynTy(v.ty)) {
						found = v.ty;
					}
				case EBlock(stmts):
					var i = 0;
					while (i < stmts.length) {
						walk(stmts[i]);
						i = i + 1;
					}
				case EIf(_, t, f):
					walk(t);
					if (f != null) walk(f);
				case ESwitch(_, cases, def, _):
					var ci = 0;
					while (ci < cases.length) {
						walk(cases[ci].body);
						ci = ci + 1;
					}
					if (def != null) walk(def);
				case EMeta(_, inner) | ECast(inner, _, _):
					walk(inner);
				case _:
			}
		}
		walk(body);
		return found;
	}

	function expandMapNotNull(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, symtab:IrSymtab, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var out = freshPipeVar("_pipe_out", used, resTy, false, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var resElemTy = ExprNorm.arrayElementType(resTy, symtab);
		var inferredBodyTy = inferBodyReturnTy(body);
		var candTy = if (inferredBodyTy != null) {
			switch (inferredBodyTy) {
				case TNull(_): inferredBodyTy;
				case t: TNull(t);
			}
		} else if (resElemTy != null) {
			TNull(resElemTy);
		} else {
			body.ty;
		};
		var cand = freshPipeVar("_pipe_cand", used, candTy, false, span);
		var mapped = substituteLocal(body, p.id, mkLocal(item, span));
		var notNull = mkExpr(EBinOp(BONotEq, mkLocal(cand, span), mkExpr(EConst(ICNull), TNull(IrQueries.unwrapNull(candTy, symtab)), span)), TBool, span);
		var pushStmt = mkMethodCall(mkLocal(out, span), "push", [mkLocal(cand, span)], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkVarDecl(cand, mapped, span),
			mkExpr(EIf(notNull, pushStmt, null), TVoid, span)
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mkExpr(EArrayDecl([]), resTy, span), span),
			loop,
			mkLocal(out, span)
		], resTy, span);
	}

	function expandFlatMap(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, symtab:IrSymtab, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var inferredBodyTy = inferBodyReturnTy(body);
		var subTy = inferredBodyTy != null ? inferredBodyTy : body.ty;
		var actualResTy = isUnknownOrDynTy(resTy) ? subTy : resTy;
		var out = freshPipeVar("_pipe_out", used, actualResTy, false, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var innerIdx = freshPipeVar("_pipe_j", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var sub = freshPipeVar("_pipe_sub", used, subTy, false, span);
		var innerElemTy = ExprNorm.arrayElementType(subTy, symtab);
		var elemReadTy = innerElemTy != null ? innerElemTy : TError;
		var subInit = substituteLocal(body, p.id, mkLocal(item, span));
		switch (subInit.kind) {
			case EReturn(v) if (v != null):
				subInit = v;
			case EBlock(stmts) if (stmts.length > 0):
				var last = stmts[stmts.length - 1];
				switch (last.kind) {
					case EReturn(v) if (v != null):
						var nextStmts = stmts.copy();
						nextStmts[nextStmts.length - 1] = v;
						subInit = {kind: EBlock(nextStmts), ty: subInit.ty, span: subInit.span, floatRole: subInit.floatRole, useMode: subInit.useMode};
					case _:
				}
			case _:
		}
		var pushStmt = mkMethodCall(mkLocal(out, span), "push", [mkArrayRead(mkLocal(sub, span), mkLocal(innerIdx, span), elemReadTy, span)], TVoid, span);
		var innerLoop = mkRangeFor(innerIdx, mkInt(0, span), mkField(mkLocal(sub, span), "length", TInt(32), span), pushStmt, span);
		var outerBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkVarDecl(sub, subInit, span),
			innerLoop
		], TVoid, span);
		var outerLoop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), outerBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mkExpr(EArrayDecl([]), actualResTy, span), span),
			outerLoop,
			mkLocal(out, span)
		], actualResTy, span);
	}

	function expandAssociate(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var builderTy = sortedMapBuilderType(resTy);
		var useBuilder = builderTy != null;
		var outTy = useBuilder ? builderTy : resTy;
		var out = freshPipeVar("_pipe_map", used, outTy, true, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var pairBody = extractKeyValuePair(body);
		var rawKeyExpr = pairBody != null ? pairBody.keyExpr : body;
		var rawValExpr = pairBody != null ? pairBody.valExpr : null;
		var key = freshPipeVar("_pipe_key", used, rawKeyExpr.ty, false, span);
		var keyInit = substituteLocal(rawKeyExpr, p.id, mkLocal(item, span));
		var valInit = rawValExpr != null ? substituteLocal(rawValExpr, p.id, mkLocal(item, span)) : mkLocal(item, span);
		var setStmt = mkMethodCall(mkLocal(out, span), useBuilder ? "put" : "set", [mkLocal(key, span), valInit], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkVarDecl(key, keyInit, span),
			setStmt
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		var mapInit = useBuilder ? mkMapBuilderInit(builderTy, span) : mkMapInit(resTy, span);
		var resultExpr = useBuilder ? mkMethodCall(mkLocal(out, span), "build", [], resTy, span) : mkLocal(out, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mapInit, span),
			loop,
			resultExpr
		], resTy, span);
	}

	function expandSortedBy(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var out = freshPipeVar("_pipe_sorted", used, resTy, false, span);
		var keysTy = TClass("Array", [body.ty]);
		var keys = freshPipeVar("_pipe_keys", used, keysTy, false, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var jdx = freshPipeVar("_pipe_j", used, TInt(32), true, span);
		var curItem = freshPipeVar("_pipe_cur", used, elemTy, false, span);
		var curKey = freshPipeVar("_pipe_cur_k", used, body.ty, false, span);
		// Precompute keys once into a parallel array, then insertion sort preserving stability.
		var copyLoopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkMethodCall(mkLocal(out, span), "push", [mkLocal(item, span)], TVoid, span),
			mkMethodCall(mkLocal(keys, span), "push", [substituteLocal(body, p.id, mkLocal(item, span))], TVoid, span)
		], TVoid, span);
		var copyLoop = mkRangeFor(
			idx,
			mkInt(0, span),
			mkField(mkLocal(src, span), "length", TInt(32), span),
			copyLoopBody,
			span
		);
		var shiftBody = mkBlock([
			mkAssign(
				mkArrayRead(mkLocal(out, span), mkExpr(EBinOp(BOAdd, mkLocal(jdx, span), mkInt(1, span)), TInt(32), span), elemTy, span),
				mkArrayRead(mkLocal(out, span), mkLocal(jdx, span), elemTy, span),
				span
			),
			mkAssign(
				mkArrayRead(mkLocal(keys, span), mkExpr(EBinOp(BOAdd, mkLocal(jdx, span), mkInt(1, span)), TInt(32), span), body.ty, span),
				mkArrayRead(mkLocal(keys, span), mkLocal(jdx, span), body.ty, span),
				span
			),
			mkAssign(mkLocal(jdx, span), mkExpr(EBinOp(BOSub, mkLocal(jdx, span), mkInt(1, span)), TInt(32), span), span)
		], TVoid, span);
		var whileCond = mkExpr(
			EBinOp(
				BOBoolAnd,
				mkExpr(EBinOp(BOGtEq, mkLocal(jdx, span), mkInt(0, span)), TBool, span),
				mkExpr(
					EBinOp(
						BOGt,
						mkArrayRead(mkLocal(keys, span), mkLocal(jdx, span), body.ty, span),
						mkLocal(curKey, span)
					),
					TBool,
					span
				)
			),
			TBool,
			span
		);
		var sortIdx = freshPipeVar("_pipe_si", used, TInt(32), false, span);
		var sortBody = mkBlock([
			mkVarDecl(curItem, mkArrayRead(mkLocal(out, span), mkLocal(sortIdx, span), elemTy, span), span),
			mkVarDecl(curKey, mkArrayRead(mkLocal(keys, span), mkLocal(sortIdx, span), body.ty, span), span),
			mkVarDecl(jdx, mkExpr(EBinOp(BOSub, mkLocal(sortIdx, span), mkInt(1, span)), TInt(32), span), span),
			mkExpr(EWhile(whileCond, shiftBody, false), TVoid, span),
			mkAssign(
				mkArrayRead(mkLocal(out, span), mkExpr(EBinOp(BOAdd, mkLocal(jdx, span), mkInt(1, span)), TInt(32), span), elemTy, span),
				mkLocal(curItem, span),
				span
			),
			mkAssign(
				mkArrayRead(mkLocal(keys, span), mkExpr(EBinOp(BOAdd, mkLocal(jdx, span), mkInt(1, span)), TInt(32), span), body.ty, span),
				mkLocal(curKey, span),
				span
			)
		], TVoid, span);
		var sortLoop = mkRangeFor(sortIdx, mkInt(1, span), mkField(mkLocal(out, span), "length", TInt(32), span), sortBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mkExpr(EArrayDecl([]), resTy, span), span),
			mkVarDecl(keys, mkExpr(EArrayDecl([]), keysTy, span), span),
			copyLoop,
			sortLoop,
			mkLocal(out, span)
		], resTy, span);
	}

	function expandGroupBy(resTy:IrType, arr:IrExpr, elemTy:IrType, p:IrVar, body:IrExpr, span:IrSpan):IrExpr {
		var used = collectUsedPipeNames(body);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var builderTy = sortedMapBuilderType(resTy);
		var useBuilder = builderTy != null;
		var outTy = useBuilder ? builderTy : resTy;
		var out = freshPipeVar("_pipe_groups", used, outTy, true, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var item = freshPipeVar("_pipe_item", used, elemTy, false, span);
		var pairBody = extractKeyValuePair(body);
		var rawKeyExpr = pairBody != null ? pairBody.keyExpr : body;
		var rawValExpr = pairBody != null ? pairBody.valExpr : null;
		var valTy = rawValExpr != null ? rawValExpr.ty : elemTy;
		var key = freshPipeVar("_pipe_key", used, rawKeyExpr.ty, false, span);
		var bucketTy = TClass("Array", [valTy]);
		var bucket = freshPipeVar("_pipe_bucket", used, TNull(bucketTy), false, span);
		var nextBucket = freshPipeVar("_pipe_next", used, bucketTy, true, span);
		var keyInit = substituteLocal(rawKeyExpr, p.id, mkLocal(item, span));
		var pushVal = rawValExpr != null ? substituteLocal(rawValExpr, p.id, mkLocal(item, span)) : mkLocal(item, span);
		var isPresent = mkExpr(EBinOp(BONotEq, mkLocal(bucket, span), mkExpr(EConst(ICNull), TNull(bucketTy), span)), TBool, span);
		var unwrapBucket = mkExpr(
			EIf(isPresent, mkExpr(ELocal(bucket), bucketTy, span), mkExpr(EArrayDecl([]), bucketTy, span)),
			bucketTy,
			span
		);
		var pushStmt = mkMethodCall(mkLocal(nextBucket, span), "push", [pushVal], TVoid, span);
		var putStmt = mkMethodCall(mkLocal(out, span), useBuilder ? "put" : "set", [mkLocal(key, span), mkLocal(nextBucket, span)], TVoid, span);
		var loopBody = mkBlock([
			mkVarDecl(item, mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span), span),
			mkVarDecl(key, keyInit, span),
			mkVarDecl(bucket, mkMethodCall(mkLocal(out, span), "get", [mkLocal(key, span)], TNull(bucketTy), span), span),
			mkVarDecl(nextBucket, unwrapBucket, span),
			pushStmt,
			putStmt
		], TVoid, span);
		var loop = mkRangeFor(idx, mkInt(0, span), mkField(mkLocal(src, span), "length", TInt(32), span), loopBody, span);
		var mapInit = useBuilder ? mkMapBuilderInit(builderTy, span) : mkMapInit(resTy, span);
		var resultExpr = useBuilder ? mkMethodCall(mkLocal(out, span), "build", [], resTy, span) : mkLocal(out, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(out, mapInit, span),
			loop,
			resultExpr
		], resTy, span);
	}

	static function unwrapSingleReturnBody(body:IrExpr):IrExpr {
		var cur = ExprNorm.stripWrap(body);
		var guard = 0;
		while (guard < 8) {
			guard = guard + 1;
			switch (cur.kind) {
				case EReturn(v) if (v != null):
					cur = ExprNorm.stripWrap(v);
				case EBlock(stmts) if (stmts.length == 1):
					cur = ExprNorm.stripWrap(stmts[0]);
				case _:
					break;
			}
		}
		return cur;
	}

	static function extractKeyValuePair(body:IrExpr):Null<{keyExpr:IrExpr, valExpr:IrExpr}> {
		var cur = unwrapSingleReturnBody(body);
		return switch (cur.kind) {
			case EObjectDecl(_, fields) if (fields.length == 2):
				var keyExpr:Null<IrExpr> = null;
				var valExpr:Null<IrExpr> = null;
				var fi = 0;
				while (fi < fields.length) {
					if (fields[fi].name == "key") keyExpr = fields[fi].expr;
					else if (fields[fi].name == "value") valExpr = fields[fi].expr;
					fi = fi + 1;
				}
				keyExpr != null && valExpr != null ? {keyExpr: keyExpr, valExpr: valExpr} : null;
			case _: null;
		};
	}

	static function sortedMapBuilderType(resTy:IrType):Null<IrType> {
		return switch (resTy) {
			case TClass("std.SortedMap" | "runtime.SortedMapTable", params):
				TClass("std.SortedMapBuilder", params);
			case _: null;
		};
	}

	static function mkMapBuilderInit(builderTy:IrType, span:IrSpan):IrExpr {
		var target = mkExpr(ETypeExpr("std.SortedMap"), TTypeRef(TClass("std.SortedMap", [])), span);
		return mkExpr(ECall(mkExpr(EField(target, "builder", true), TFn([], builderTy), span), []), builderTy, span);
	}

	static function mkMapInit(resTy:IrType, span:IrSpan):IrExpr {
		var mapTypeName = switch (resTy) {
			case TClass(name, _): name;
			case _: "std.SortedMap";
		};
		var newExpr = mkExpr(ENew(mapTypeName, [], []), resTy, span);
		return mkExpr(EMeta({name: ":mapInit", params: []}, newExpr), resTy, span);
	}

	function expandSortBy(resTy:IrType, arr:IrExpr, elemTy:IrType, cmpExpr:IrExpr, span:IrSpan):IrExpr {
		var actualResTy = (isUnknownOrDynTy(resTy) || resTy.match(TVoid)) ? arr.ty : resTy;
		var used = collectUsedPipeNames(cmpExpr);
		var src = freshPipeVar("_pipe_src", used, arr.ty, false, span);
		var out = freshPipeVar("_pipe_sorted", used, actualResTy, false, span);
		var cmp = freshPipeVar("_pipe_cmp", used, cmpExpr.ty, false, span);
		var idx = freshPipeVar("_pipe_i", used, TInt(32), false, span);
		var sortIdx = freshPipeVar("_pipe_si", used, TInt(32), false, span);
		var jdx = freshPipeVar("_pipe_j", used, TInt(32), true, span);
		var curItem = freshPipeVar("_pipe_cur", used, elemTy, false, span);
		// Stable insertion sort using the user's 2-arg comparator closure.
		var copyLoop = mkRangeFor(
			idx,
			mkInt(0, span),
			mkField(mkLocal(src, span), "length", TInt(32), span),
			mkMethodCall(mkLocal(out, span), "push", [mkArrayRead(mkLocal(src, span), mkLocal(idx, span), elemTy, span)], TVoid, span),
			span
		);
		var shiftBody = mkBlock([
			mkAssign(
				mkArrayRead(mkLocal(out, span), mkExpr(EBinOp(BOAdd, mkLocal(jdx, span), mkInt(1, span)), TInt(32), span), elemTy, span),
				mkArrayRead(mkLocal(out, span), mkLocal(jdx, span), elemTy, span),
				span
			),
			mkAssign(mkLocal(jdx, span), mkExpr(EBinOp(BOSub, mkLocal(jdx, span), mkInt(1, span)), TInt(32), span), span)
		], TVoid, span);
		var cmpRetTy:IrType = switch (cmpExpr.ty) {
			case TFn(_, rt): rt;
			case _: TInt(32);
		};
		var orderingEnumName:Null<String> = switch (cmpRetTy) {
			case TEnum(enName, _) if (enName == "Ordering" || StringTools.endsWith(enName, ".Ordering")): enName;
			case _: null;
		};
		var cmpCall = mkExpr(
			ECall(
				mkLocal(cmp, span),
				[mkArrayRead(mkLocal(out, span), mkLocal(jdx, span), elemTy, span), mkLocal(curItem, span)]
			),
			orderingEnumName != null ? cmpRetTy : TInt(32),
			span
		);
		var isGreaterExpr = if (orderingEnumName != null) {
			var greaterRef = mkExpr(
				EField(mkExpr(ETypeExpr(orderingEnumName), TTypeRef(cmpRetTy), span), "Greater", true),
				cmpRetTy,
				span
			);
			mkExpr(EBinOp(BOEq, cmpCall, greaterRef), TBool, span);
		} else {
			mkExpr(EBinOp(BOGt, cmpCall, mkInt(0, span)), TBool, span);
		};
		var whileCond = mkExpr(
			EBinOp(
				BOBoolAnd,
				mkExpr(EBinOp(BOGtEq, mkLocal(jdx, span), mkInt(0, span)), TBool, span),
				isGreaterExpr
			),
			TBool,
			span
		);
		var sortBody = mkBlock([
			mkVarDecl(curItem, mkArrayRead(mkLocal(out, span), mkLocal(sortIdx, span), elemTy, span), span),
			mkVarDecl(jdx, mkExpr(EBinOp(BOSub, mkLocal(sortIdx, span), mkInt(1, span)), TInt(32), span), span),
			mkExpr(EWhile(whileCond, shiftBody, false), TVoid, span),
			mkAssign(
				mkArrayRead(mkLocal(out, span), mkExpr(EBinOp(BOAdd, mkLocal(jdx, span), mkInt(1, span)), TInt(32), span), elemTy, span),
				mkLocal(curItem, span),
				span
			)
		], TVoid, span);
		var sortLoop = mkRangeFor(sortIdx, mkInt(1, span), mkField(mkLocal(out, span), "length", TInt(32), span), sortBody, span);
		return mkBlock([
			mkVarDecl(src, arr, span),
			mkVarDecl(cmp, cmpExpr, span),
			mkVarDecl(out, mkExpr(EArrayDecl([]), actualResTy, span), span),
			copyLoop,
			sortLoop,
			mkLocal(out, span)
		], actualResTy, span);
	}

	static function extractSingleArgLambda(arg:IrExpr):Null<IrFunc> {
		return switch (ExprNorm.stripWrap(arg).kind) {
			case EFunction(func) if (func.args.length == 1 && func.body != null): func;
			case _: null;
		};
	}

	static function extractTwoArgLambda(arg:IrExpr):Null<IrFunc> {
		return switch (ExprNorm.stripWrap(arg).kind) {
			case EFunction(func) if (func.args.length == 2 && func.body != null): func;
			case _: null;
		};
	}

	static function substituteLocal(e:IrExpr, varId:Int, replacement:IrExpr):IrExpr {
		function walk(node:IrExpr):IrExpr {
			return switch (node.kind) {
				case ELocal(v) if (v.id == varId):
					ExprNorm.cloneExpr(node, replacement.kind);
				case _: ExprNorm.mapChildren(node, walk);
			};
		}
		return walk(e);
	}

	static function collectUsedPipeNames(e:IrExpr):Map<String, Bool> {
		var used = new Map<String, Bool>();
		function walk(node:IrExpr):IrExpr {
			switch (node.kind) {
				case EVar(v, _) if (StringTools.startsWith(v.name, "_pipe_")):
					used.set(v.name, true);
				case ERangeFor(iv, _, _, _) if (StringTools.startsWith(iv.name, "_pipe_")):
					used.set(iv.name, true);
				case _:
			}
			return ExprNorm.mapChildren(node, walk);
		}
		walk(e);
		return used;
	}

	function freshPipeVar(base:String, used:Map<String, Bool>, ty:IrType, isMutable:Bool, span:IrSpan):IrVar {
		var chosen = base;
		var suffix = 1;
		while (used.exists(chosen)) {
			chosen = base + "_" + Std.string(suffix);
			suffix = suffix + 1;
		}
		used.set(chosen, true);
		return freshVar(chosen, ty, isMutable, span);
	}

	function freshVar(name:String, ty:IrType, isMutable:Bool, span:IrSpan):IrVar {
		var id = nextVarId;
		nextVarId = nextVarId + 1;
		return {
			id: id,
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: false,
			isCaptured: false,
			floatRole: FRNone,
			useMode: isMutable ? UMReadWrite : UMRead,
			span: span
		};
	}

	static function mkExpr(kind:bir.IrAst.IrExprKind, ty:IrType, span:IrSpan):IrExpr {
		return {kind: kind, ty: ty, span: span, floatRole: FRNone, useMode: UMRead};
	}

	static function mkLocal(v:IrVar, span:IrSpan):IrExpr {
		return mkExpr(ELocal(v), v.ty, span);
	}

	static function mkInt(value:Int, span:IrSpan):IrExpr {
		return mkExpr(EConst(ICInt(value)), TInt(32), span);
	}

	static function mkBool(value:Bool, span:IrSpan):IrExpr {
		return mkExpr(EConst(ICBool(value)), TBool, span);
	}

	static function mkVarDecl(v:IrVar, init:IrExpr, span:IrSpan):IrExpr {
		return mkExpr(EVar(v, init), TVoid, span);
	}

	static function mkAssign(lhs:IrExpr, rhs:IrExpr, span:IrSpan):IrExpr {
		return mkExpr(EBinOp(BOAssign, lhs, rhs), lhs.ty, span);
	}

	static function mkField(target:IrExpr, fieldName:String, ty:IrType, span:IrSpan):IrExpr {
		return mkExpr(EField(target, fieldName, false), ty, span);
	}

	static function mkArrayRead(arr:IrExpr, idx:IrExpr, elemTy:IrType, span:IrSpan):IrExpr {
		return mkExpr(EArray(arr, idx), elemTy, span);
	}

	static function mkMethodCall(target:IrExpr, name:String, args:Array<IrExpr>, retTy:IrType, span:IrSpan):IrExpr {
		var fnArgs = [for (a in args) {name: "", ty: a.ty, isOptional: false}];
		return mkExpr(ECall(mkField(target, name, TFn(fnArgs, retTy), span), args), retTy, span);
	}

	static function mkRangeFor(iterVar:IrVar, startExpr:IrExpr, endExpr:IrExpr, body:IrExpr, span:IrSpan):IrExpr {
		return mkExpr(ERangeFor(iterVar, startExpr, endExpr, body), TVoid, span);
	}

	static function mkBlock(stmts:Array<IrExpr>, ty:IrType, span:IrSpan):IrExpr {
		return mkExpr(EBlock(stmts), ty, span);
	}

	static function containsReturn(e:IrExpr):Bool {
		var found = false;
		function walk(node:IrExpr):Void {
			if (found || node == null) return;
			switch (node.kind) {
				case EReturn(_):
					found = true;
					return;
				case EFunction(_):
					return;
				case _:
					ExprNorm.iterChildren(node, walk);
			}
		}
		walk(e);
		return found;
	}

	static function scanMaxVarId(program:IrProgram):Int {
		var maxId = 0;
		function bumpVar(v:IrVar):Void {
			if (v != null && v.id > maxId) maxId = v.id;
		}
		function visitExpr(e:IrExpr):IrExpr {
			if (e == null) return e;
			switch (e.kind) {
				case ELocal(v):
					bumpVar(v);
				case EVar(v, _):
					bumpVar(v);
				case ERangeFor(v, _, _, _):
					bumpVar(v);
				case ETry(_, catches):
					for (c in catches) bumpVar(c.local);
				case EFunction(fn):
					for (a in fn.args) bumpVar(a);
				case _:
			}
			return ExprNorm.mapChildren(e, visitExpr);
		}
		function visitField(f:IrField):Void {
			if (f.init != null) visitExpr(f.init);
			switch (f.kind) {
				case IFKMethod(func):
					for (a in func.args) bumpVar(a);
					if (func.body != null) visitExpr(func.body);
				case IFKVar(_, _):
			}
		}
		for (mod in program.modules) {
			for (decl in mod.decls) {
				switch (decl) {
					case IDClass(cls):
						if (cls.ctor != null) visitField(cls.ctor);
						for (f in cls.fields) visitField(f);
						for (f in cls.statics) visitField(f);
					case IDInterface(iface):
						if (iface.ctor != null) visitField(iface.ctor);
						for (f in iface.fields) visitField(f);
						for (f in iface.statics) visitField(f);
					case IDAbstract(abs):
						for (f in abs.fields) visitField(f);
						for (f in abs.statics) visitField(f);
					case _:
				}
			}
		}
		return maxId;
	}
}

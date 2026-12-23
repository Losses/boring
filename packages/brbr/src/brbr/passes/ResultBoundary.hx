package brbr.passes;

import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.IrType;

typedef ResultTypeArgs = {
	ok:IrType,
	err:IrType
};

typedef ResultCtorCall = {
	name:String,
	isOk:Bool,
	arg:IrExpr
};

typedef ResultPropagation = {
	subject:IrExpr,
	okType:IrType,
	errType:IrType,
	errVarId:Int,
	mapFn:Null<IrExpr>,
	errSpan:IrSpan,
	preamble:Array<IrExpr>,
	callExpr:IrExpr
};

enum ResultExpectedKind {
	Value;
	ThrowingResult;
	NonThrowingClosure;
}

enum ResultCallLowering {
	EmitDirect;
	EmitDirectThrowing;
	Capture;
	CaptureThrowing;
}

enum ResultReturnKind {
	ROk(arg:IrExpr);
	RErr(arg:IrExpr);
	RPropagate(info:ResultPropagation);
	RDirectCall(expr:IrExpr);
	RValue(expr:IrExpr);
}

typedef ResultBoundarySnapshot = {
	currentResultParams:Null<ResultTypeArgs>,
	functionTypeExpected:Bool,
	nonThrowingClosureDepth:Int,
	suppressResultPropTryDepth:Int
};

/**
 * Per-function and per-closure tracking for `std.Result<T, E>` to
 * target-native throw and throws lowering over BIR expressions.
 */
class ResultBoundaryContext {
	public var currentResultParams:Null<ResultTypeArgs> = null;
	public var functionTypeExpected:Bool = false;
	public var nonThrowingClosureDepth:Int = 0;
	public var suppressResultPropTryDepth:Int = 0;
	public var resultTempCounter:Int = 0;

	public final directResultLocals:Array<Int> = [];
	public final unboxedResultLocals:Array<Int> = [];
	public final stdResultPayloadIds:Array<Int> = [];

	public function new() {}

	public function inThrowingResult():Bool {
		return currentResultParams != null && nonThrowingClosureDepth == 0;
	}

	public function expectedKindForCall(expectFunctionType:Bool = false):ResultExpectedKind {
		if (expectFunctionType || functionTypeExpected) {
			return Value;
		}
		if (nonThrowingClosureDepth > 0) {
			return NonThrowingClosure;
		}
		if (currentResultParams != null) {
			return ThrowingResult;
		}
		return Value;
	}

	public function save():ResultBoundarySnapshot {
		return {
			currentResultParams: currentResultParams,
			functionTypeExpected: functionTypeExpected,
			nonThrowingClosureDepth: nonThrowingClosureDepth,
			suppressResultPropTryDepth: suppressResultPropTryDepth
		};
	}

	public function restore(snapshot:ResultBoundarySnapshot):Void {
		currentResultParams = snapshot.currentResultParams;
		functionTypeExpected = snapshot.functionTypeExpected;
		nonThrowingClosureDepth = snapshot.nonThrowingClosureDepth;
		suppressResultPropTryDepth = snapshot.suppressResultPropTryDepth;
	}

	public function nextTempId():Int {
		resultTempCounter = resultTempCounter + 1;
		return resultTempCounter;
	}

	public function markDirectResultLocal(id:Int):Void {
		addUniqueId(directResultLocals, id);
	}

	public function isDirectResultLocal(id:Int):Bool {
		return hasId(directResultLocals, id);
	}

	public function markUnboxedResultLocal(id:Int):Void {
		addUniqueId(unboxedResultLocals, id);
	}

	public function isUnboxedResultLocal(id:Int):Bool {
		return hasId(unboxedResultLocals, id);
	}

	public function markPayloadId(id:Int):Void {
		addUniqueId(stdResultPayloadIds, id);
	}

	public function isPayloadId(id:Int):Bool {
		return hasId(stdResultPayloadIds, id);
	}

	static function addUniqueId(ids:Array<Int>, id:Int):Void {
		if (!hasId(ids, id)) {
			ids.push(id);
		}
	}

	static function hasId(ids:Array<Int>, id:Int):Bool {
		var i = 0;
		while (i < ids.length) {
			if (ids[i] == id) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
}

/**
 * Shared classification and lowering decisions for `std.Result<T, E>`
 * boundaries on BIR AST and types, with zero `haxe.macro` dependencies.
 */
class ResultBoundary {
	public static function isStdResultName(fullName:String):Bool {
		return fullName == "std.Result";
	}

	public static function stdResultParams(t:Null<IrType>, ?symtab:IrSymtab):Null<ResultTypeArgs> {
		if (t == null) {
			return null;
		}
		var resolved:IrType = symtab != null ? IrQueries.follow(t, symtab) : t;
		return switch (resolved) {
			case TEnum(fullName, params) if (isStdResultName(fullName) && params.length == 2):
				{ok: params[0], err: params[1]};
			case _:
				null;
		};
	}

	public static function isStdResultType(t:Null<IrType>, ?symtab:IrSymtab):Bool {
		return stdResultParams(t, symtab) != null;
	}

	public static function stripWraps(e:IrExpr, stripTypedCasts:Bool = true):IrExpr {
		var cur = e;
		while (true) {
			switch (cur.kind) {
				case EMeta(_, inner):
					cur = inner;
				case ECast(inner, _, _) if (stripTypedCasts):
					cur = inner;
				case _:
					return cur;
			}
		}
	}

	public static function isResultConstructor(e:IrExpr, stripTypedCasts:Bool = true):Bool {
		return matchResultCtorCall(e, stripTypedCasts) != null;
	}

	public static function matchResultCtorCall(e:IrExpr, stripTypedCasts:Bool = true):Null<ResultCtorCall> {
		var inner = stripWraps(e, stripTypedCasts);
		return switch (inner.kind) {
			case ECall(fn, args) if (args.length == 1):
				switch (stripWraps(fn, stripTypedCasts).kind) {
					case EField(target, fieldName, isStatic) if (isStatic && (fieldName == "Ok" || fieldName == "Err")):
						switch (stripWraps(target, stripTypedCasts).kind) {
							case ETypeExpr(fullName) if (isStdResultName(fullName)):
								{name: fieldName, isOk: fieldName == "Ok", arg: args[0]};
							case _:
								null;
						}
					case _:
						null;
				}
			case _:
				null;
		};
	}

	public static function isInlineHostStaticClass(fullName:String):Bool {
		return fullName == "std.Fs"
			|| fullName == "std.Env"
			|| fullName == "std.Process"
			|| fullName == "std.UStringPlatform"
			|| fullName == "Std"
			|| StringTools.endsWith(fullName, "_Impl_");
	}

	public static function isDirectResultCall(
		e:Null<IrExpr>,
		?ctx:ResultBoundaryContext,
		?symtab:IrSymtab,
		requireMethodField:Bool = false,
		stripTypedCasts:Bool = true
	):Bool {
		if (e == null) {
			return false;
		}
		var inner = stripWraps(e, stripTypedCasts);
		if (!isStdResultType(inner.ty, symtab)) {
			return false;
		}
		return switch (inner.kind) {
			case ECall(fn, _):
				switch (stripWraps(fn, stripTypedCasts).kind) {
					case EField(target, fieldName, isStatic):
						if (isStatic && (fieldName == "Ok" || fieldName == "Err")) {
							switch (stripWraps(target, stripTypedCasts).kind) {
								case ETypeExpr(fullName) if (isStdResultName(fullName)):
									return false;
								case _:
							}
						}
						if (requireMethodField) {
							isMethodFieldType(fn.ty, symtab);
						} else {
							true;
						}
					case ELocal(v):
						ctx != null ? ctx.isDirectResultLocal(v.id) : !requireMethodField;
					case _:
						!requireMethodField;
				}
			case _:
				false;
		};
	}

	static function isMethodFieldType(ty:IrType, ?symtab:IrSymtab):Bool {
		var resolved:IrType = symtab != null ? IrQueries.follow(ty, symtab) : ty;
		return switch (resolved) {
			case TFn(_, _): true;
			case _: false;
		};
	}

	public static function isDirectResultBlock(
		e:IrExpr,
		?ctx:ResultBoundaryContext,
		?symtab:IrSymtab,
		requireMethodField:Bool = false,
		stripTypedCasts:Bool = true
	):Bool {
		return switch (stripWraps(e, stripTypedCasts).kind) {
			case EBlock(stmts) if (stmts.length > 0):
				isDirectResultCall(stmts[stmts.length - 1], ctx, symtab, requireMethodField, stripTypedCasts);
			case _:
				isDirectResultCall(e, ctx, symtab, requireMethodField, stripTypedCasts);
		};
	}

	public static function decideCallLowering(
		expected:ResultExpectedKind,
		isDirect:Bool
	):ResultCallLowering {
		if (!isDirect) {
			return EmitDirect;
		}
		return switch (expected) {
			case ThrowingResult: CaptureThrowing;
			case Value | NonThrowingClosure: Capture;
		};
	}

	public static function classifyResultReturn(
		ret:IrExpr,
		?ctx:ResultBoundaryContext,
		?symtab:IrSymtab,
		stripTypedCasts:Bool = true,
		?customDirect:IrExpr->Bool
	):ResultReturnKind {
		var inner = stripWraps(ret, stripTypedCasts);
		var ctor:Null<ResultCtorCall> = matchResultCtorCall(inner, stripTypedCasts);
		if (ctor != null) {
			return ctor.isOk ? ROk(ctor.arg) : RErr(ctor.arg);
		}
		var prop:Null<ResultPropagation> = matchResultPropagation(inner, symtab, true, false, stripTypedCasts);
		if (prop != null) {
			return RPropagate(prop);
		}
		var isDirect = customDirect != null ? customDirect(inner) : isDirectResultCall(inner, ctx, symtab, false, stripTypedCasts);
		if (isDirect) {
			return RDirectCall(inner);
		}
		return RValue(inner);
	}

	public static function flattenBlockStmts(e:IrExpr, stripTypedCasts:Bool = true):Array<IrExpr> {
		var out:Array<IrExpr> = [];
		function walk(cur:IrExpr):Void {
			var inner = stripWraps(cur, stripTypedCasts);
			switch (inner.kind) {
				case EBlock(stmts):
					var i = 0;
					while (i < stmts.length) {
						walk(stmts[i]);
						i = i + 1;
					}
				case _:
					out.push(inner);
			}
		}
		walk(e);
		return out;
	}

	/**
	 * Matches a `std.Result` propagation switch lowered from
	 * `ResultTools.propagate` or `ResultTools.propagateWith`.
	 * Accepts either a bare `ESwitch` or a 2-statement `EBlock([EVar(tmp, init), ESwitch(tmp, ...)])`.
	 */
	public static function matchResultPropagation(
		e:IrExpr,
		?symtab:IrSymtab,
		requireLocalSubject:Bool = true,
		allowDirectEnumParam:Bool = false,
		stripTypedCasts:Bool = true
	):Null<ResultPropagation> {
		var inner = stripWraps(e, stripTypedCasts);
		var tempId = -1;
		var initExpr:Null<IrExpr> = null;
		var swExpr:Null<IrExpr> = null;
		switch (inner.kind) {
			case EBlock(stmts) if (stmts.length == 2):
				switch (stripWraps(stmts[0], stripTypedCasts).kind) {
					case EVar(v, init) if (init != null && isStdResultType(v.ty, symtab)):
						tempId = v.id;
						initExpr = init;
					case _:
						return null;
				}
				swExpr = stripWraps(stmts[1], stripTypedCasts);
			case ESwitch(_, _, _, _):
				swExpr = inner;
			case _:
				return null;
		}
		var swSubj:Null<IrExpr> = null;
		var swCases:Null<Array<IrSwitchCase>> = null;
		switch (swExpr.kind) {
			case ESwitch(subj, cases, defaultBody, _) if (defaultBody == null && cases.length == 2):
				swSubj = stripWraps(subj, stripTypedCasts);
				swCases = cases;
			case _:
				return null;
		}
		var se:Null<IrExpr> = switch (swSubj.kind) {
			case EEnumIndex(x): stripWraps(x, stripTypedCasts);
			case _: swSubj;
		};
		if (se == null) {
			return null;
		}
		if (tempId >= 0) {
			switch (se.kind) {
				case ELocal(v) if (v.id == tempId):
				case _: return null;
			}
		} else {
			initExpr = se;
		}
		if (initExpr == null) {
			return null;
		}
		var resolvedInitTy:IrType = symtab != null ? IrQueries.follow(initExpr.ty, symtab) : initExpr.ty;
		var enumFullName:Null<String> = switch (resolvedInitTy) {
			case TEnum(fullName, _): fullName;
			case _: null;
		};
		if (enumFullName == null) {
			return null;
		}
		var matched:Null<ResultPropagation> = matchResultPropagationSwitch(
			initExpr,
			enumFullName,
			swCases,
			null,
			symtab,
			tempId < 0 ? requireLocalSubject : false,
			allowDirectEnumParam,
			stripTypedCasts
		);
		if (matched == null) {
			return null;
		}
		var preamble:Array<IrExpr> = [];
		var callExpr = stripWraps(initExpr, stripTypedCasts);
		switch (callExpr.kind) {
			case EBlock(initStmts) if (initStmts.length >= 1):
				var i = 0;
				while (i < initStmts.length - 1) {
					preamble.push(initStmts[i]);
					i = i + 1;
				}
				callExpr = stripWraps(initStmts[initStmts.length - 1], stripTypedCasts);
			case _:
		}
		matched.preamble = preamble;
		matched.callExpr = callExpr;
		if (tempId >= 0) {
			matched.errSpan = e.span;
		}
		return matched;
	}

	/**
	 * Matches an already-deconstructed `std.Result` propagation `ESwitch`
	 * where `Ok` (index 0) returns the payload and `Err` (index 1) returns
	 * `Err(e)` or `Err(mapFn(e))`.
	 */
	public static function matchResultPropagationSwitch(
		se:IrExpr,
		enumFullName:String,
		cases:Array<IrSwitchCase>,
		defaultBody:Null<IrExpr>,
		?symtab:IrSymtab,
		requireLocalSubject:Bool = true,
		allowDirectEnumParam:Bool = false,
		stripTypedCasts:Bool = true
	):Null<ResultPropagation> {
		if (defaultBody != null || cases.length != 2 || !isStdResultName(enumFullName)) {
			return null;
		}
		var rp:Null<ResultTypeArgs> = stdResultParams(se.ty, symtab);
		if (rp == null) {
			return null;
		}
		var okCase:Null<IrSwitchCase> = null;
		var errCase:Null<IrSwitchCase> = null;
		var ci = 0;
		while (ci < cases.length) {
			var c = cases[ci];
			if (c.values.length != 1) {
				return null;
			}
			switch (stripWraps(c.values[0], stripTypedCasts).kind) {
				case EConst(ICInt(0)):
					okCase = c;
				case EConst(ICInt(1)):
					errCase = c;
				case _:
					return null;
			}
			ci = ci + 1;
		}
		if (okCase == null || errCase == null) {
			return null;
		}
		var subjectLocal = switch (se.kind) {
			case ELocal(l): l.id;
			case _: -1;
		};
		if (requireLocalSubject && subjectLocal < 0) {
			return null;
		}

		function unpackArm(armExpr:IrExpr, expectedCtor:String):Null<{vid:Int, tail:IrExpr, directParam:Bool}> {
			var boundIds:Array<Int> = [];
			var lastBoundId = -1;
			var tail:Null<IrExpr> = null;
			var stmts = flattenBlockStmts(armExpr, stripTypedCasts);
			var si = 0;
			while (si < stmts.length) {
				var s = stmts[si];
				switch (s.kind) {
					case EVar(v, init) if (init != null):
						switch (stripWraps(init, stripTypedCasts).kind) {
							case EEnumParameter(se2, en2, ctor2, 0) if (isStdResultName(en2) && ctor2 == expectedCtor):
								if (subjectLocal >= 0 && requireLocalSubject) {
									switch (stripWraps(se2, stripTypedCasts).kind) {
										case ELocal(l2) if (l2.id == subjectLocal):
											boundIds.push(v.id);
											lastBoundId = v.id;
										case _:
											return null;
									}
								} else {
									boundIds.push(v.id);
									lastBoundId = v.id;
								}
							case ELocal(src) if (boundIds.indexOf(src.id) >= 0):
								boundIds.push(v.id);
								lastBoundId = v.id;
							case _:
								return null;
						}
					case _:
						if (tail != null) {
							return null;
						}
						tail = s;
				}
				si = si + 1;
			}
			if (tail == null) {
				return null;
			}
			if (lastBoundId < 0) {
				if (!allowDirectEnumParam) {
					return null;
				}
				return {vid: -1, tail: tail, directParam: true};
			}
			return {vid: lastBoundId, tail: tail, directParam: false};
		}

		var okArm:Null<{vid:Int, tail:IrExpr, directParam:Bool}> = unpackArm(okCase.body, "Ok");
		if (okArm == null) {
			return null;
		}
		var okTail = stripWraps(okArm.tail, stripTypedCasts);
		var okMatches = if (okArm.directParam) {
			switch (okTail.kind) {
				case EEnumParameter(_, en, ctor, 0) if (isStdResultName(en) && ctor == "Ok"): true;
				case _: false;
			}
		} else {
			switch (okTail.kind) {
				case ELocal(l) if (l.id == okArm.vid): true;
				case _: false;
			}
		};
		if (!okMatches) {
			return null;
		}

		var errArm:Null<{vid:Int, tail:IrExpr, directParam:Bool}> = unpackArm(errCase.body, "Err");
		if (errArm == null) {
			return null;
		}
		var retInner:Null<IrExpr> = switch (stripWraps(errArm.tail, stripTypedCasts).kind) {
			case EReturn(r) if (r != null): stripWraps(r, stripTypedCasts);
			case _: null;
		};
		if (retInner == null) {
			return null;
		}
		var errCtor:Null<ResultCtorCall> = matchResultCtorCall(retInner, stripTypedCasts);
		if (errCtor == null || errCtor.isOk) {
			return null;
		}
		var errArg = stripWraps(errCtor.arg, stripTypedCasts);

		function matchesErrVar(expr:IrExpr):Bool {
			return if (errArm.directParam) {
				switch (expr.kind) {
					case EEnumParameter(_, en, ctor, 0) if (isStdResultName(en) && ctor == "Err"): true;
					case _: false;
				}
			} else {
				switch (expr.kind) {
					case ELocal(l) if (l.id == errArm.vid): true;
					case _: false;
				}
			};
		}

		var mapFn:Null<IrExpr> = null;
		if (matchesErrVar(errArg)) {
			mapFn = null;
		} else {
			switch (errArg.kind) {
				case ECall(fn, args) if (args.length == 1 && matchesErrVar(stripWraps(args[0], stripTypedCasts))):
					mapFn = stripWraps(fn, stripTypedCasts);
				case _:
					return null;
			}
		}

		return {
			subject: se,
			okType: rp.ok,
			errType: rp.err,
			errVarId: errArm.vid,
			mapFn: mapFn,
			errSpan: retInner.span,
			preamble: [],
			callExpr: se
		};
	}
}

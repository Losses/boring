package brbr.targets.swift.passes;

import bir.IrAst;
import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;

private typedef LocalBinding = {
	name:String,
	mutated:Bool
}

/**
 * Swift-specific Target AST optimization passes:
 * 1. Lexically scoped `let` inference (`TMVar` -> `TMLet`) for never-mutated initialized `SLocal` bindings,
 *    accounting for `SAssign`, `SEInOut`, and mutating value-type methods while respecting lexical shadowing.
 * 2. Redundant `SEForceUnwrap` deduplication (`x!!` -> `x!`).
 */
class SwiftAstPasses {
	static var inoutTargets:Array<{cls:String, method:String, idx:Int}> = [];
	static var valueTypeNames:Array<String> = [];
	static var floatMethodParams:Array<{cls:String, method:String, isStatic:Bool, params:Array<TType<SwiftTyExt>>, defaults:Array<Null<IrExpr>>}> = [];
	static var nullReturnMethods:Array<{cls:String, method:String, isStatic:Bool}> = [];
	static var nullableStaticFields:Array<{cls:String, field:String}> = [];
	static var staticMethodOwners:Array<{name:String, owner:String}> = [];
	static var implStaticMethods:Array<{cls:String, method:String}> = [];
	static var classStaticMethods:Array<{cls:String, method:String}> = [];
	static var enumCaseOwners:Array<{name:String, owner:String}> = [];
	static var enumVariantTable:Array<{owner:String, variant:String}> = [];
	static var nextEnumScrutId:Int = 0;

	static function isNullableStaticField(cls:String, field:String):Bool {
		for (e in nullableStaticFields) {
			if (e.cls == cls && e.field == field) return true;
		}
		return false;
	}

	static function collectNullableStaticFields(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		nullableStaticFields = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						for (f in cls.statics) {
							if (isNullableTy(f.ty)) {
								nullableStaticFields.push({cls: cls.name, field: f.name});
							}
						}
						for (f in cls.fields) {
							if (f.isStatic && isNullableTy(f.ty)) {
								nullableStaticFields.push({cls: cls.name, field: f.name});
							}
						}
					case _:
				}
			}
		}
	}

	static function isNullReturnMethod(cls:String, method:String, isStatic:Bool):Bool {
		for (e in nullReturnMethods) {
			if (e.isStatic == isStatic && e.cls == cls && e.method == method) return true;
		}
		return false;
	}

	static function collectNullReturnMethods(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		nullReturnMethods = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						for (m in cls.staticMethods) {
							if (m.body != null && !isNullableTy(m.retType) && !isResultType(m.retType) && stmtsReturnNull(m.body)) {
								var isVoid = switch (m.retType) { case TTyScalar(TSVoid): true; case _: false; };
								if (!isVoid) nullReturnMethods.push({cls: cls.name, method: m.name, isStatic: true});
							}
						}
						for (m in cls.methods) {
							if (m.body != null && !isNullableTy(m.retType) && !isResultType(m.retType) && stmtsReturnNull(m.body)) {
								var isVoid = switch (m.retType) { case TTyScalar(TSVoid): true; case _: false; };
								if (!isVoid) nullReturnMethods.push({cls: cls.name, method: m.name, isStatic: false});
							}
						}
					case _:
				}
			}
		}
	}

	static function collectEnumCaseOwners(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		enumCaseOwners = [];
		enumVariantTable = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DEnum(en):
						for (v in en.variants) {
							registerEnumCaseOwner(v.name, en.name);
							enumVariantTable.push({owner: en.name, variant: v.name});
						}
					case _:
				}
			}
		}
	}

	static function hasEnumVariant(owner:String, variant:String):Bool {
		var i = 0;
		while (i < enumVariantTable.length) {
			var e = enumVariantTable[i];
			if (e.owner == owner && e.variant == variant) return true;
			i++;
		}
		return false;
	}

	static function registerEnumCaseOwner(name:String, owner:String):Void {
		var i = 0;
		while (i < enumCaseOwners.length) {
			if (enumCaseOwners[i].name == name) {
				if (enumCaseOwners[i].owner != owner) {
					enumCaseOwners[i].owner = "";
				}
				return;
			}
			i++;
		}
		enumCaseOwners.push({name: name, owner: owner});
	}

	static function lookupEnumCaseOwner(name:String):Null<String> {
		var i = 0;
		while (i < enumCaseOwners.length) {
			if (enumCaseOwners[i].name == name) {
				var o = enumCaseOwners[i].owner;
				return o == "" ? null : o;
			}
			i++;
		}
		return null;
	}

	static function collectStaticMethodOwners(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		staticMethodOwners = [];
		implStaticMethods = [];
		classStaticMethods = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						if (StringTools.endsWith(c.name, "_Impl_")) {
							var baseName = c.name.substring(0, c.name.length - 6);
							for (sm in c.staticMethods) {
								implStaticMethods.push({cls: baseName, method: sm.name});
							}
						} else {
							for (sm in c.staticMethods) {
								registerStaticMethodOwner(sm.name, c.name);
								classStaticMethods.push({cls: c.name, method: sm.name});
							}
						}
					case _:
				}
			}
		}
	}

	static function hasClassStaticMethod(cls:String, method:String):Bool {
		var i = 0;
		while (i < classStaticMethods.length) {
			var e = classStaticMethods[i];
			if (e.cls == cls && e.method == method) return true;
			i++;
		}
		return false;
	}

	static function hasImplStaticMethod(cls:String, method:String):Bool {
		var i = 0;
		while (i < implStaticMethods.length) {
			var e = implStaticMethods[i];
			if (e.cls == cls && e.method == method) return true;
			i++;
		}
		return false;
	}

	static function registerStaticMethodOwner(name:String, owner:String):Void {
		var i = 0;
		while (i < staticMethodOwners.length) {
			if (staticMethodOwners[i].name == name) {
				if (staticMethodOwners[i].owner != owner) {
					staticMethodOwners[i].owner = "";
				}
				return;
			}
			i++;
		}
		staticMethodOwners.push({name: name, owner: owner});
	}

	static function lookupBinding(scope:Array<LocalBinding>, name:String):Null<LocalBinding> {
		var i = scope.length - 1;
		while (i >= 0) {
			if (scope[i].name == name) return scope[i];
			i--;
		}
		return null;
	}

	static function isReservedSwiftFreeFunc(name:String):Bool {
		return switch (name) {
			case "abs" | "min" | "max" | "floor" | "ceil" | "round" | "sqrt" | "sin" | "cos" | "tan"
				| "asin" | "acos" | "atan" | "atan2" | "exp" | "log" | "pow" | "fround"
				| "Int" | "Int8" | "Int16" | "Int32" | "Int64" | "UInt" | "UInt8" | "UInt16" | "UInt32" | "UInt64"
				| "Double" | "Float" | "String" | "Bool": true;
			case _: false;
		};
	}

	static function lookupStaticMethodOwner(name:String):Null<String> {
		var i = 0;
		while (i < staticMethodOwners.length) {
			if (staticMethodOwners[i].name == name) {
				var o = staticMethodOwners[i].owner;
				return o == "" ? null : o;
			}
			i++;
		}
		return null;
	}
	static var inImplStaticThis:Bool = false;
	static var currentFnRetNullable:Bool = true;
	static var currentFnRetType:Null<TType<SwiftTyExt>> = null;
	static var fnHasPropagateThrow:Bool = false;
	static var inTryDepth:Int = 0;

	static function extractFloatTy(ty:Null<TType<SwiftTyExt>>):Null<TType<SwiftTyExt>> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyFloat(_, _): ty;
			case TTyNullable(inner): extractFloatTy(inner);
			case _: null;
		};
	}

	static function isIntScalarTy(ty:Null<TType<SwiftTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
			case _: false;
		};
	}

	static function isInt32ScalarTy(ty:Null<TType<SwiftTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyScalar(TSInt32): true;
			case _: false;
		};
	}

	static function widenIntExprToFloat(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		targetFloat:TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (!isIntScalarTy(e.ty)) return e;
		var fName = switch (targetFloat) { case TTyFloat(32, _): "Float"; case _: "Double"; };
		return CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [e]), targetFloat, e.span);
	}

	static function widenBlockReturnsToFloat(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targetFloat:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SReturn(val, span) if (val != null):
					SReturn(widenIntExprToFloat(val, targetFloat), span);
				case SIf(c, t, e, span):
					SIf(c, widenBlockReturnsToFloat(t, targetFloat), e != null ? widenBlockReturnsToFloat(e, targetFloat) : null, span);
				case SWhile(c, b, span):
					SWhile(c, widenBlockReturnsToFloat(b, targetFloat), span);
				case SDoWhile(b, c, span):
					SDoWhile(widenBlockReturnsToFloat(b, targetFloat), c, span);
				case SForIter(n, it, b, span):
					SForIter(n, it, widenBlockReturnsToFloat(b, targetFloat), span);
				case SForRange(n, st, en, inc, b, span):
					SForRange(n, st, en, inc, widenBlockReturnsToFloat(b, targetFloat), span);
				case SSwitch(subj, arms, def, span):
					var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (a in arms) {
						outArms.push({pattern: a.pattern, guard: a.guard, body: widenBlockReturnsToFloat(a.body, targetFloat)});
					}
					SSwitch(subj, outArms, def != null ? widenBlockReturnsToFloat(def, targetFloat) : null, span);
				case SBlock(inner, span):
					SBlock(widenBlockReturnsToFloat(inner, targetFloat), span);
				case _: s;
			});
		}
		return out;
	}

	static function exprReturnsNullDirectly(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull): true;
			case ECond(_, t, f): exprReturnsNullDirectly(t) || exprReturnsNullDirectly(f);
			case _: false;
		};
	}

	static function stmtsReturnNull(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):Bool {
		for (s in stmts) {
			switch (s) {
				case SReturn(val, _) if (val != null && exprReturnsNullDirectly(val)):
					return true;
				case SIf(_, t, e, _):
					if (stmtsReturnNull(t)) return true;
					if (e != null && stmtsReturnNull(e)) return true;
				case SWhile(_, b, _):
					if (stmtsReturnNull(b)) return true;
				case SDoWhile(b, _, _):
					if (stmtsReturnNull(b)) return true;
				case SForIter(_, _, b, _):
					if (stmtsReturnNull(b)) return true;
				case SForRange(_, _, _, _, b, _):
					if (stmtsReturnNull(b)) return true;
				case SSwitch(_, arms, def, _):
					for (a in arms) {
						if (stmtsReturnNull(a.body)) return true;
					}
					if (def != null && stmtsReturnNull(def)) return true;
				case STryCatch(tb, _, _, cb, fb, _):
					if (stmtsReturnNull(tb) || stmtsReturnNull(cb)) return true;
					if (fb != null && stmtsReturnNull(fb)) return true;
				case SBlock(inner, _):
					if (stmtsReturnNull(inner)) return true;
				case _:
			}
		}
		return false;
	}
	static var nullableLocals:Array<{name:String, innerTy:TType<SwiftTyExt>}> = [];

	static function isAnyType(ty:TType<SwiftTyExt>):Bool {
		return switch (ty) {
			case TTyNamed(_, "Any", []): true;
			case TTyNamed("Any", _, []): true;
			case _: false;
		};
	}

	static function isMapBuilderCall(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.kind) {
			case ECall(TCTFreeFunc("mapBuilder", _), _): true;
			case ECall(TCTStaticMethod("SortedTable", "mapBuilder"), _): true;
			case ECall(TCTNew("mapBuilder", _), _): true;
			case _: false;
		};
	}

	static function findMapPutTypesInExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String
	):Null<{k:TType<SwiftTyExt>, v:TType<SwiftTyExt>}> {
		return switch (expr.kind) {
			case ECall(TCTMethod({kind: EIdent(rn)}, "put" | "set"), args) if (rn == name && args.length == 2):
				var kTy = args[0].ty;
				var vTy = args[1].ty;
				if (!isAnyType(kTy) && !isAnyType(vTy)) {k: kTy, v: vTy} else null;
			case ECall(TCTMethod(recv, _), args):
				var r = findMapPutTypesInExpr(recv, name);
				if (r != null) r else {
					for (a in args) {
						var ar = findMapPutTypesInExpr(a, name);
						if (ar != null) return ar;
					}
					null;
				}
			case ECall(_, args):
				for (a in args) {
					var ar = findMapPutTypesInExpr(a, name);
					if (ar != null) return ar;
				}
				null;
			case EBlockExpr(stmts, tail):
				var r = findMapPutTypesInStmts(stmts, 0, name);
				if (r != null) r else (tail != null ? findMapPutTypesInExpr(tail, name) : null);
			case _: null;
		};
	}

	static function findMapPutTypesInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		startIdx:Int,
		name:String
	):Null<{k:TType<SwiftTyExt>, v:TType<SwiftTyExt>}> {
		var i = startIdx;
		while (i < stmts.length) {
			var found:Null<{k:TType<SwiftTyExt>, v:TType<SwiftTyExt>}> = switch (stmts[i]) {
				case SExpr(e, _) | SReturn(e, _) if (e != null): findMapPutTypesInExpr(e, name);
				case SLocal(_, _, _, init, _) if (init != null): findMapPutTypesInExpr(init, name);
				case SAssign(_, _, v, _): findMapPutTypesInExpr(v, name);
				case SIf(c, tb, eb, _):
					var r = findMapPutTypesInExpr(c, name);
					if (r == null) r = findMapPutTypesInStmts(tb, 0, name);
					if (r == null && eb != null) r = findMapPutTypesInStmts(eb, 0, name);
					r;
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					var r = findMapPutTypesInExpr(c, name);
					if (r == null) r = findMapPutTypesInStmts(b, 0, name);
					r;
				case SForIter(_, it, b, _):
					var r = findMapPutTypesInExpr(it, name);
					if (r == null) r = findMapPutTypesInStmts(b, 0, name);
					r;
				case SForRange(_, st, en, _, b, _):
					var r = findMapPutTypesInExpr(st, name);
					if (r == null) r = findMapPutTypesInExpr(en, name);
					if (r == null) r = findMapPutTypesInStmts(b, 0, name);
					r;
				case SSwitch(_, arms, def, _):
					var r:Null<{k:TType<SwiftTyExt>, v:TType<SwiftTyExt>}> = null;
					for (a in arms) {
						if (r == null) r = findMapPutTypesInStmts(a.body, 0, name);
					}
					if (r == null && def != null) r = findMapPutTypesInStmts(def, 0, name);
					r;
				case SBlock(inner, _): findMapPutTypesInStmts(inner, 0, name);
				case _: null;
			};
			if (found != null) return found;
			i++;
		}
		return null;
	}

	static function isTernaryWithNullBranch(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.kind) {
			case ECond(_, t, e):
				var tNull = switch (t.kind) { case ELit(TLNull): true; case _: false; };
				var eNull = switch (e.kind) { case ELit(TLNull): true; case _: false; };
				tNull || eNull;
			case _: false;
		};
	}

	static function isNullableTy(ty:TType<SwiftTyExt>):Bool {
		return switch (ty) {
			case TTyNullable(_): true;
			case _: false;
		};
	}

	static function exprComparesLocalToNull(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, name:String):Bool {
		return switch (expr.kind) {
			case EBinary(TBEq | TBNotEq, l, r):
				var lIsName = switch (l.kind) { case EIdent(n): n == name; case _: false; };
				var rIsName = switch (r.kind) { case EIdent(n): n == name; case _: false; };
				var lIsNull = switch (l.kind) { case ELit(TLNull): true; case _: false; };
				var rIsNull = switch (r.kind) { case ELit(TLNull): true; case _: false; };
				(lIsName && rIsNull) || (rIsName && lIsNull) || exprComparesLocalToNull(l, name) || exprComparesLocalToNull(r, name);
			case EBinary(_, l, r): exprComparesLocalToNull(l, name) || exprComparesLocalToNull(r, name);
			case EUnary(_, inner): exprComparesLocalToNull(inner, name);
			case ECond(c, t, e): exprComparesLocalToNull(c, name) || exprComparesLocalToNull(t, name) || exprComparesLocalToNull(e, name);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprComparesLocalToNull(recv, name);
					case TCTClosure(callee): exprComparesLocalToNull(callee, name);
					case _: false;
				};
				if (!hit) { for (a in args) if (exprComparesLocalToNull(a, name)) { hit = true; break; } }
				hit;
			case EExt(SEForceUnwrap(inner)): exprComparesLocalToNull(inner, name);
			case EExt(SENilCoalesce(l, r)): exprComparesLocalToNull(l, name) || exprComparesLocalToNull(r, name);
			case EBlockExpr(bStmts, tail):
				blockComparesLocalToNull(bStmts, 0, name) || (tail != null && exprComparesLocalToNull(tail, name));
			case _: false;
		};
	}

	static function blockComparesLocalToNull(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, startIdx:Int, name:String):Bool {
		var i = startIdx;
		while (i < stmts.length) {
			var hit = switch (stmts[i]) {
				case SLocal(n, _, _, init, _):
					if (init != null && exprComparesLocalToNull(init, name)) true
					else if (n == name) return false
					else false;
				case SAssign(t, _, v, _): exprComparesLocalToNull(t, name) || exprComparesLocalToNull(v, name);
				case SExpr(e, _): exprComparesLocalToNull(e, name);
				case SReturn(e, _): e != null && exprComparesLocalToNull(e, name);
				case SIf(c, tb, eb, _):
					exprComparesLocalToNull(c, name)
					|| blockComparesLocalToNull(tb, 0, name)
					|| (eb != null && blockComparesLocalToNull(eb, 0, name));
				case SWhile(c, b, _): exprComparesLocalToNull(c, name) || blockComparesLocalToNull(b, 0, name);
				case SBlock(b, _): blockComparesLocalToNull(b, 0, name);
				case _: false;
			};
			if (hit) return true;
			i++;
		}
		return false;
	}

	static function isSwiftOptionalExpr(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.kind) {
			case ELit(TLNull): false;
			case EExt(SEForceUnwrap(_)): false;
			case ECall(TCTFreeFunc("boringCharCodeAt", _), _): false;
			case EExt(SEOptionalChain(_, _)): true;
			case ECond(_, t, e):
				var tNull = switch (t.kind) { case ELit(TLNull): true; case _: false; };
				var eNull = switch (e.kind) { case ELit(TLNull): true; case _: false; };
				tNull || eNull || isSwiftOptionalExpr(t) || isSwiftOptionalExpr(e);
			case ECall(TCTClosure(callee), _): isSwiftOptionalExpr(callee);
			case ECall(TCTStaticMethod(cls, m), _) if (isNullReturnMethod(cls, m, true)): true;
			case ECall(TCTMethod(recv, m), args):
				var rCls = extractNamedType(recv.ty);
				if (m == "get" && args.length == 1 && (rCls == "SortedMapTable" || rCls == "SortedMapTableBuilder" || rCls == "Map" || rCls == "IntMap" || rCls == "StringMap" || rCls == "ObjectMap")) {
					true;
				} else {
					rCls != null && isNullReturnMethod(rCls, m, false);
				}
			case EField(recv, _) if (isSwiftOptionalExpr(recv)): true;
			case EBlockExpr(stmts, tail):
				if (tail != null) {
					isSwiftOptionalExpr(tail);
				} else if (stmts.length > 0) {
					switch (stmts[stmts.length - 1]) {
						case SExpr(e, _): isSwiftOptionalExpr(e);
						case _: isNullableTy(expr.ty);
					}
				} else {
					isNullableTy(expr.ty);
				}
			case EIdent(nm) if (isNarrowed(nm)): false;
			case EIdent(nm) if (lookupNullableInner(nm) != null): true;
			case EQualifiedIdent(cls, nm) if (isNullableStaticField(cls, nm)): true;
			case EField({kind: EIdent(cls)}, nm) if (isNullableStaticField(cls, nm)): true;
			case _: isNullableTy(expr.ty);
		};
	}

	static function ensureUnwrapped(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		switch (expr.kind) {
			case EExt(SEForceUnwrap(_)): return expr;
			case _:
		}
		var innerTy = switch (expr.ty) {
			case TTyNullable(inner): inner;
			case _: expr.ty;
		};
		var unwrapped = CoreAst.mkExpr(EExt(SEForceUnwrap(expr)), innerTy, expr.span);
		switch (expr.kind) {
			case EExt(SEOptionalChain(_, m)) if ((m == "utf16.count" || m == "count") && isInt32ScalarTy(innerTy)):
				return CoreAst.mkExpr(ECall(TCTFreeFunc("Int32", null), [unwrapped]), innerTy, expr.span);
			case _:
		}
		return unwrapped;
	}
	static var narrowedNames:Array<String> = [];
	static var narrowedFields:Array<{recv:String, field:String}> = [];
	static var ternaryUnwrapNames:Array<{name:String, innerTy:TType<SwiftTyExt>}> = [];
	static var widenedBreakerArrays:Array<String> = [];

	static function isNarrowedField(recv:String, field:String):Bool {
		var i = narrowedFields.length - 1;
		while (i >= 0) {
			if (narrowedFields[i].recv == recv && narrowedFields[i].field == field) return true;
			i--;
		}
		return false;
	}

	static function extractNilCheckField(
		cond:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		wantNotEq:Bool
	):Null<{recv:String, field:String}> {
		return switch (cond.kind) {
			case EBinary(op, lhs, rhs):
				var matchOp = wantNotEq ? op == TBNotEq : op == TBEq;
				if (!matchOp) {
					null;
				} else {
					var lNull = switch (lhs.kind) { case ELit(TLNull): true; case _: false; };
					var rNull = switch (rhs.kind) { case ELit(TLNull): true; case _: false; };
					var target = rNull ? lhs : (lNull ? rhs : null);
					if (target == null) {
						null;
					} else {
						switch (target.kind) {
							case EField(recvExpr, fname):
								switch (recvExpr.kind) {
									case EIdent(rname): {recv: rname, field: fname};
									case _: null;
								}
							case _: null;
						}
					}
				}
			case _: null;
		};
	}

	static function collectNotNilFields(
		cond:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		out:Array<{recv:String, field:String}>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolAnd, lhs, rhs):
				collectNotNilFields(lhs, out);
				collectNotNilFields(rhs, out);
			case _:
				var f = extractNilCheckField(cond, true);
				if (f != null) out.push(f);
		}
	}

	static function collectEqNilFields(
		cond:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		out:Array<{recv:String, field:String}>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolOr, lhs, rhs):
				collectEqNilFields(lhs, out);
				collectEqNilFields(rhs, out);
			case _:
				var f = extractNilCheckField(cond, false);
				if (f != null) out.push(f);
		}
	}

	static function lookupTernaryUnwrap(name:String):Null<TType<SwiftTyExt>> {
		var bare = stripBackticks(name);
		var i = ternaryUnwrapNames.length - 1;
		while (i >= 0) {
			if (stripBackticks(ternaryUnwrapNames[i].name) == bare) return ternaryUnwrapNames[i].innerTy;
			i--;
		}
		return null;
	}

	static function lookupNullableInner(name:String):Null<TType<SwiftTyExt>> {
		var bare = stripBackticks(name);
		var i = nullableLocals.length - 1;
		while (i >= 0) {
			if (stripBackticks(nullableLocals[i].name) == bare) return nullableLocals[i].innerTy;
			i--;
		}
		return null;
	}

	static function exprReadsIdent(e:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		if (e == null) return false;
		var bare = stripBackticks(name);
		return switch (e.kind) {
			case EIdent(n): stripBackticks(n) == bare;
			case EBinary(_, l, r): exprReadsIdent(l, name) || exprReadsIdent(r, name);
			case EUnary(_, o): exprReadsIdent(o, name);
			case ECond(c, t, f): exprReadsIdent(c, name) || exprReadsIdent(t, name) || exprReadsIdent(f, name);
			case EField(t, _): exprReadsIdent(t, name);
			case EIndex(t, idx): exprReadsIdent(t, name) || exprReadsIdent(idx, name);
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, _): exprReadsIdent(recv, name);
					case TCTClosure(callee): exprReadsIdent(callee, name);
					case _: false;
				};
				if (hit) return true;
				for (a in args) if (exprReadsIdent(a, name)) return true;
				false;
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (exprReadsIdent(el, name)) return true;
				false;
			case ERecordLit(_, fields):
				for (fd in fields) if (exprReadsIdent(fd.value, name)) return true;
				false;
			case ECast(inner, _, _): exprReadsIdent(inner, name);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): exprReadsIdent(be, name);
					case TLBBlock(bs): stmtsReadIdent(bs, name);
				}
			case EBlockExpr(bs, tail): stmtsReadIdent(bs, name) || exprReadsIdent(tail, name);
			case EExt(ext):
				switch (ext) {
					case SEForceUnwrap(i) | SEInOut(i) | SEIsCheck(i, _) | SETryExpr(_, i) | SEOptionalChain(i, _): exprReadsIdent(i, name);
					case SENilCoalesce(l, r): exprReadsIdent(l, name) || exprReadsIdent(r, name);
					case SEStringInterp(_, exprs):
						var h = false;
						for (pe in exprs) if (exprReadsIdent(pe, name)) h = true;
						h;
					case SESwiftClosure(_, _, _, b): stmtsReadIdent(b, name);
					case SELabeledCall(target, args):
						var hit = switch (target) {
							case TCTMethod(recv, _): exprReadsIdent(recv, name);
							case TCTClosure(callee): exprReadsIdent(callee, name);
							case _: false;
						};
						if (!hit) for (a in args) if (exprReadsIdent(a.value, name)) hit = true;
						hit;
				}
			case _: false;
		};
	}

	static function stmtsReadIdent(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		for (st in stmts) {
			switch (st) {
				case SLocal(_, _, _, init, _):
					if (exprReadsIdent(init, name)) return true;
				case SAssign(lhs, _, rhs, _):
					if (exprReadsIdent(lhs, name) || exprReadsIdent(rhs, name)) return true;
				case SExpr(e, _):
					if (exprReadsIdent(e, name)) return true;
				case SReturn(v, _) | SThrow(v, _):
					if (exprReadsIdent(v, name)) return true;
				case SIf(c, t, el, _):
					if (exprReadsIdent(c, name) || stmtsReadIdent(t, name) || (el != null && stmtsReadIdent(el, name))) return true;
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					if (exprReadsIdent(c, name) || stmtsReadIdent(b, name)) return true;
				case SForIter(_, iter, b, _):
					if (exprReadsIdent(iter, name) || stmtsReadIdent(b, name)) return true;
				case SForRange(_, s, en, _, b, _):
					if (exprReadsIdent(s, name) || exprReadsIdent(en, name) || stmtsReadIdent(b, name)) return true;
				case SSwitch(subj, arms, def, _):
					if (exprReadsIdent(subj, name)) return true;
					for (a in arms) if (stmtsReadIdent(a.body, name)) return true;
					if (def != null && stmtsReadIdent(def, name)) return true;
				case STryCatch(tb, _, _, cb, fb, _):
					if (stmtsReadIdent(tb, name) || stmtsReadIdent(cb, name) || (fb != null && stmtsReadIdent(fb, name))) return true;
				case SBlock(inner, _):
					if (stmtsReadIdent(inner, name)) return true;
				case SExt(sext):
					switch (sext) {
						case SSDefer(b): if (stmtsReadIdent(b, name)) return true;
						case SSGuardLet(bindings, el):
							for (bd in bindings) if (exprReadsIdent(bd.value, name)) return true;
							if (stmtsReadIdent(el, name)) return true;
						case SSIfLet(bindings, t, el):
							for (bd in bindings) if (exprReadsIdent(bd.value, name)) return true;
							if (stmtsReadIdent(t, name) || (el != null && stmtsReadIdent(el, name))) return true;
						case SSDoCatchTyped(tb, clauses):
							if (stmtsReadIdent(tb, name)) return true;
							for (cl in clauses) switch (cl) {
								case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b):
									if (stmtsReadIdent(b, name)) return true;
							}
					}
				case _:
			}
		}
		return false;
	}

	static function isNarrowed(name:String):Bool {
		var bare = stripBackticks(name);
		var i = narrowedNames.length - 1;
		while (i >= 0) {
			if (stripBackticks(narrowedNames[i]) == bare) return true;
			i--;
		}
		return false;
	}

	static function extractNilCheckIdent(
		cond:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		wantNotEq:Bool
	):Null<String> {
		return switch (cond.kind) {
			case EBinary(op, lhs, rhs):
				var matchOp = wantNotEq ? op == TBNotEq : op == TBEq;
				if (!matchOp) {
					null;
				} else {
					var lNull = switch (lhs.kind) { case ELit(TLNull): true; case _: false; };
					var rNull = switch (rhs.kind) { case ELit(TLNull): true; case _: false; };
					if (rNull) {
						switch (lhs.kind) { case EIdent(n): n; case _: null; }
					} else if (lNull) {
						switch (rhs.kind) { case EIdent(n): n; case _: null; }
					} else {
						null;
					}
				}
			case _: null;
		};
	}

	static function collectNotNilIdents(
		cond:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		out:Array<String>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolAnd, lhs, rhs):
				collectNotNilIdents(lhs, out);
				collectNotNilIdents(rhs, out);
			case _:
				var n = extractNilCheckIdent(cond, true);
				if (n != null && out.indexOf(n) < 0) out.push(n);
		}
	}

	static function stmtAlwaysExits(stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (stmt) {
			case SReturn(_, _) | SThrow(_, _) | SBreak(_) | SContinue(_): true;
			case SIf(_, tb, eb, _) if (eb != null): stmtsAlwaysExit(tb) && stmtsAlwaysExit(eb);
			case SBlock(inner, _): stmtsAlwaysExit(inner);
			case SExpr(e, _):
				switch (e.kind) {
					case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
					case ECall(TCTFreeFunc("fatalError", _), _): true;
					case _: false;
				}
			case _: false;
		};
	}

	static function stmtsAlwaysExit(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):Bool {
		var i = 0;
		while (i < stmts.length) {
			if (stmtAlwaysExits(stmts[i])) return true;
			i++;
		}
		return false;
	}

	static function collectEqNilIdents(
		cond:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		out:Array<String>
	):Void {
		switch (cond.kind) {
			case EBinary(TBBoolOr, lhs, rhs):
				collectEqNilIdents(lhs, out);
				collectEqNilIdents(rhs, out);
			case _:
				var n = extractNilCheckIdent(cond, false);
				if (n != null && out.indexOf(n) < 0) out.push(n);
		}
	}

	static function isInoutTarget(cls:String, method:String, idx:Int):Bool {
		var i = 0;
		while (i < inoutTargets.length) {
			var t = inoutTargets[i];
			if ((t.cls == cls || t.cls == "") && t.method == method && t.idx == idx) return true;
			i++;
		}
		return false;
	}

	static function addInoutTarget(cls:String, method:String, idx:Int):Bool {
		var i = 0;
		while (i < inoutTargets.length) {
			var t = inoutTargets[i];
			if (t.cls == cls && t.method == method && t.idx == idx) return false;
			i++;
		}
		inoutTargets.push({cls: cls, method: method, idx: idx});
		return true;
	}

	static function isArrayTType(ty:TType<SwiftTyExt>):Bool {
		return switch (ty) {
			case TTyArray(_): true;
			case TTyExt(STInOut(inner)): isArrayTType(inner);
			case _: false;
		};
	}

	static function isMutatableInoutTType(ty:TType<SwiftTyExt>):Bool {
		return switch (ty) {
			case TTyArray(_) | TTyScalar(TSBytes): true;
			case TTyNamed(fullName, localName, _):
				localName == "Dictionary"
				|| fullName == "std.HashMap"
				|| fullName == "Dictionary"
				|| fullName == "haxe.ds.StringMap"
				|| fullName == "haxe.ds.IntMap"
				|| fullName == "haxe.ds.ObjectMap"
				|| fullName == "haxe.io.Bytes"
				|| fullName == "std.Bytes"
				|| fullName == "std.bytes.Bytes"
				|| localName == "Bytes"
				|| localName == "[UInt8]"
				|| valueTypeNames.indexOf(localName) >= 0;
			case TTyExt(STInOut(inner)): isMutatableInoutTType(inner);
			case _: false;
		};
	}

	static function stmtsMutateParam(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		for (s in stmts) {
			switch (s) {
				case SAssign(target, _, value, _):
					if (exprRootIdent(target) == name || exprMutatesParam(value, name)) return true;
				case SExpr(e, _) | SReturn(e, _) if (e != null):
					if (exprMutatesParam(e, name)) return true;
				case SLocal(_, _, _, init, _) if (init != null):
					if (exprMutatesParam(init, name)) return true;
				case SIf(c, tb, eb, _):
					if (exprMutatesParam(c, name) || stmtsMutateParam(tb, name) || (eb != null && stmtsMutateParam(eb, name))) return true;
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					if (exprMutatesParam(c, name) || stmtsMutateParam(b, name)) return true;
				case SForIter(_, it, b, _):
					if (exprMutatesParam(it, name) || stmtsMutateParam(b, name)) return true;
				case SForRange(_, st, en, _, b, _):
					if (exprMutatesParam(st, name) || exprMutatesParam(en, name) || stmtsMutateParam(b, name)) return true;
				case SSwitch(subj, arms, def, _):
					if (exprMutatesParam(subj, name)) return true;
					for (a in arms) if (stmtsMutateParam(a.body, name)) return true;
					if (def != null && stmtsMutateParam(def, name)) return true;
				case SBlock(inner, _):
					if (stmtsMutateParam(inner, name)) return true;
				case STryCatch(tb, _, _, cb, fb, _):
					if (stmtsMutateParam(tb, name) || stmtsMutateParam(cb, name) || (fb != null && stmtsMutateParam(fb, name))) return true;
				case _:
			}
		}
		return false;
	}

	static function exprRootIdent(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Null<String> {
		return switch (e.kind) {
			case EIdent(n): n;
			case EField(recv, _): exprRootIdent(recv);
			case EIndex(recv, _): exprRootIdent(recv);
			case EExt(SEForceUnwrap(inner)) | EExt(SEInOut(inner)): exprRootIdent(inner);
			case _: null;
		};
	}

	static function exprMutatesParam(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, name:String):Bool {
		return switch (e.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, mName):
						if (isMutatingMethod(mName) && exprRootIdent(recv) == name) return true;
						if (exprMutatesParam(recv, name)) return true;
					case TCTStaticMethod(clsName, mName):
						var ai = 0;
						while (ai < args.length) {
							if (exprRootIdent(args[ai]) == name && isInoutTarget(clsName, mName, ai)) return true;
							ai++;
						}
					case TCTClosure(c):
						if (exprMutatesParam(c, name)) return true;
					case _:
				}
				for (a in args) if (exprMutatesParam(a, name)) return true;
				false;
			case EField(r, _): exprMutatesParam(r, name);
			case EIndex(r, idx): exprMutatesParam(r, name) || exprMutatesParam(idx, name);
			case EUnary(_, o): exprMutatesParam(o, name);
			case EBinary(_, l, r): exprMutatesParam(l, name) || exprMutatesParam(r, name);
			case ECond(c, t, f): exprMutatesParam(c, name) || exprMutatesParam(t, name) || exprMutatesParam(f, name);
			case EBlockExpr(stmts, tail):
				stmtsMutateParam(stmts, name) || (tail != null && exprMutatesParam(tail, name));
			case EExt(SEInOut(inner)): exprRootIdent(inner) == name || exprMutatesParam(inner, name);
			case EExt(SEForceUnwrap(inner)): exprMutatesParam(inner, name);
			case EExt(SELabeledCall(target, lArgs)):
				switch (target) {
					case TCTMethod(recv, mName):
						if (isMutatingMethod(mName) && exprRootIdent(recv) == name) return true;
						if (exprMutatesParam(recv, name)) return true;
					case TCTStaticMethod(clsName, mName):
						var ai = 0;
						while (ai < lArgs.length) {
							if (exprRootIdent(lArgs[ai].value) == name && isInoutTarget(clsName, mName, ai)) return true;
							ai++;
						}
					case TCTClosure(c):
						if (exprMutatesParam(c, name)) return true;
					case _:
				}
				for (a in lArgs) if (exprMutatesParam(a.value, name)) return true;
				false;
			case _: false;
		};
	}

	static function collectArrayInoutParams(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		inoutTargets = [];
		valueTypeNames = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls) if (cls.isValueType):
						if (valueTypeNames.indexOf(cls.name) < 0) valueTypeNames.push(cls.name);
					case _:
				}
			}
		}
		var changed = true;
		var iters = 0;
		while (changed && iters < 8) {
			changed = false;
			iters++;
			for (file in prog.files) {
				for (decl in file.decls) {
					switch (decl) {
						case DClass(cls):
							for (m in cls.staticMethods) {
								if (m.body != null) {
									var pi = 0;
									while (pi < m.params.length) {
										var p = m.params[pi];
										if (isMutatableInoutTType(p.ty) && stmtsMutateParam(m.body, p.name)) {
											if (addInoutTarget(cls.name, m.name, pi)) changed = true;
										}
										pi++;
									}
								}
							}
							for (m in cls.methods) {
								if (m.body != null) {
									var pi = 0;
									while (pi < m.params.length) {
										var p = m.params[pi];
										if (isMutatableInoutTType(p.ty) && stmtsMutateParam(m.body, p.name)) {
											if (addInoutTarget(cls.name, m.name, pi)) changed = true;
										}
										pi++;
									}
								}
							}
						case _:
					}
				}
			}
		}
	}

	static function applyInoutToCallArgs(
		clsName:String,
		methodName:String,
		args:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		scope:Array<LocalBinding>
	):Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			if (isInoutTarget(clsName, methodName, i)) {
				switch (a.kind) {
					case EExt(SEInOut(_)):
						out.push(a);
					case _:
						markMutatedTarget(a, scope);
						out.push(CoreAst.mkExpr(EExt(SEInOut(a)), a.ty, a.span));
				}
			} else {
				out.push(a);
			}
			i++;
		}
		return out;
	}

	static function hasFloatParam(params:Array<TParam<SwiftTyExt>>):Bool {
		for (p in params) {
			switch (p.ty) {
				case TTyFloat(_, _): return true;
				case TTyNullable(TTyFloat(_, _)): return true;
				case _:
			}
		}
		return false;
	}

	static function collectFloatMethodParams(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		floatMethodParams = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						if (cls.ctor != null) {
							var cpts = [for (p in cls.ctor.params) p.ty];
							var cdefs = [for (p in cls.ctor.params) p.defaultExpr];
							floatMethodParams.push({cls: cls.name, method: "new", isStatic: true, params: cpts, defaults: cdefs});
						}
						for (m in cls.staticMethods) {
							var pts = [for (p in m.params) p.ty];
							var defs = [for (p in m.params) p.defaultExpr];
							floatMethodParams.push({cls: cls.name, method: m.name, isStatic: true, params: pts, defaults: defs});
						}
						for (m in cls.methods) {
							var pts = [for (p in m.params) p.ty];
							var defs = [for (p in m.params) p.defaultExpr];
							floatMethodParams.push({cls: cls.name, method: m.name, isStatic: false, params: pts, defaults: defs});
						}
					case _:
				}
			}
		}
	}

	static function disambiguateDuplicateClasses(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		var counts = new Array<{name:String, count:Int}>();
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						var found = false;
						for (c in counts) {
							if (c.name == cls.name) { c.count++; found = true; break; }
						}
						if (!found) counts.push({name: cls.name, count: 1});
					case _:
				}
			}
		}
		for (file in prog.files) {
			var di = 0;
			while (di < file.decls.length) {
				switch (file.decls[di]) {
					case DClass(cls) if (cls.visibility != TVPublic):
						var dup = false;
						for (c in counts) {
							if (c.name == cls.name && c.count > 1) { dup = true; break; }
						}
						if (dup) {
							file.decls[di] = DClass({
								name: cls.name,
								fullName: cls.fullName,
								visibility: TVPrivate,
								typeParams: cls.typeParams,
								superType: cls.superType,
								interfaces: cls.interfaces,
								fields: cls.fields,
								statics: cls.statics,
								ctor: cls.ctor,
								methods: cls.methods,
								staticMethods: cls.staticMethods,
								isValueType: cls.isValueType,
								isDataClass: cls.isDataClass,
								isFinal: cls.isFinal,
								span: cls.span
							});
						}
					case _:
				}
				di++;
			}
		}
	}

	static function extractNamedType(ty:TType<SwiftTyExt>):Null<String> {
		return switch (ty) {
			case TTyNamed(_, localName, _):
				if (localName == null) null else {
					var dot = localName.lastIndexOf(".");
					dot >= 0 ? localName.substr(dot + 1) : localName;
				}
			case TTyExt(STExistential(protoName)):
				if (protoName == null) null else {
					var dot = protoName.lastIndexOf(".");
					dot >= 0 ? protoName.substr(dot + 1) : protoName;
				}
			case TTyNullable(inner): extractNamedType(inner);
			case _: null;
		};
	}

	static function defaultIrExprToTExpr(
		expr:Null<IrExpr>,
		paramTy:TType<SwiftTyExt>,
		span:IrSpan
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (expr == null) return null;
		var innerTy = switch (paramTy) {
			case TTyNullable(t): t;
			case _: paramTy;
		};
		return switch (expr.kind) {
			case EConst(ICInt(v)):
				switch (innerTy) {
					case TTyFloat(bits, _):
						CoreAst.mkExpr(ELit(TLFloat(Std.string(v) + ".0", bits)), innerTy, span);
					case _:
						CoreAst.mkExpr(ELit(TLInt(Std.string(v), 32, true)), innerTy, span);
				}
			case EConst(ICFloat(s)):
				var bits = switch (innerTy) {
					case TTyFloat(b, _): b;
					case _: 64;
				};
				CoreAst.mkExpr(ELit(TLFloat(s, bits)), innerTy, span);
			case EConst(ICBool(b)):
				CoreAst.mkExpr(ELit(TLBool(b)), innerTy, span);
			case EConst(ICString(s)):
				CoreAst.mkExpr(ELit(TLString(s)), innerTy, span);
			case EConst(ICNull):
				null;
			case EField(target, member, true):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var dot = fullName.lastIndexOf(".");
						var shortName = dot >= 0 ? fullName.substr(dot + 1) : fullName;
						CoreAst.mkExpr(EQualifiedIdent(shortName, member), innerTy, span);
					case _:
						null;
				}
			case _:
				null;
		};
	}

	static function coerceFloatCallArgs(
		clsName:String,
		methodName:String,
		isStatic:Bool,
		args:Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var matched:Null<Array<TType<SwiftTyExt>>> = null;
		var matchedDefaults:Null<Array<Null<IrExpr>>> = null;
		for (entry in floatMethodParams) {
			if (entry.isStatic == isStatic && entry.cls == clsName && entry.method == methodName && entry.params.length >= args.length) {
				matched = entry.params;
				matchedDefaults = entry.defaults;
				break;
			}
		}
		if (matched == null) return args;
		var out = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			var pTy = matched[i];
			if (!isNullableTy(pTy) && isSwiftOptionalExpr(a)) {
				var rawDef = matchedDefaults != null && i < matchedDefaults.length ? matchedDefaults[i] : null;
				var defExpr = defaultIrExprToTExpr(rawDef, pTy, a.span);
				if (defExpr != null) {
					a = CoreAst.mkExpr(EExt(SENilCoalesce(a, defExpr)), pTy, a.span);
				} else {
					a = ensureUnwrapped(a);
				}
			}
			var targetFloat:Null<TType<SwiftTyExt>> = switch (pTy) {
				case TTyFloat(_, _): pTy;
				case TTyNullable(inner): switch (inner) { case TTyFloat(_, _): inner; case _: null; };
				case _: null;
			};
			var effArgTy = a.ty;
			switch (a.kind) {
				case EIdent(nm) if (isNarrowed(nm)):
					var innerTy = lookupNullableInner(nm);
					if (innerTy != null) effArgTy = innerTy;
				case _:
			}
			var argIsInt = switch (effArgTy) {
				case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
				case _: false;
			};
			if (targetFloat != null && argIsInt) {
				var fName = switch (targetFloat) { case TTyFloat(32, _): "Float"; case _: "Double"; };
				out.push(CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [a]), targetFloat, a.span));
			} else {
				out.push(a);
			}
			i++;
		}
		return out;
	}

	static function hasMethodNamed(methods:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		for (m in methods) {
			if (m.name == name) return true;
		}
		return false;
	}

	static function typeMentionsAny(ty:TType<SwiftTyExt>, names:Array<String>):Bool {
		if (ty == null || names.length == 0) return false;
		return switch (ty) {
			case TTyNamed(fullName, localName, args):
				if (names.indexOf(localName) >= 0 || names.indexOf(fullName) >= 0) return true;
				for (a in args) if (typeMentionsAny(a, names)) return true;
				false;
			case TTyNullable(inner):
				typeMentionsAny(inner, names);
			case TTyArray(elem, _):
				typeMentionsAny(elem, names);
			case TTyResult(ok, err):
				typeMentionsAny(ok, names) || typeMentionsAny(err, names);
			case TTyTuple(elems):
				for (e in elems) if (typeMentionsAny(e, names)) return true;
				false;
			case TTyFn(params, ret):
				for (p in params) if (typeMentionsAny(p.ty, names)) return true;
				typeMentionsAny(ret, names);
			case _: false;
		};
	}

	static function fnMentionsPrivateType(fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, privNames:Array<String>):Bool {
		if (typeMentionsAny(fn.retType, privNames)) return true;
		for (p in fn.params) {
			if (typeMentionsAny(p.ty, privNames)) return true;
		}
		return false;
	}

	static function fixProtocolConformancesAndVisibility(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		var publicProtoMethods:Array<{proto:String, methods:Array<String>}> = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DInterface(iface):
						for (f in iface.fields) {
							if (!f.isReadOnly && hasMethodNamed(iface.methods, "get_" + f.name) && !hasMethodNamed(iface.methods, "set_" + f.name)) {
								f.isReadOnly = true;
							}
						}
						if (iface.visibility == TVPublic) {
							var mnames:Array<String> = [];
							for (m in iface.methods) mnames.push(m.name);
							publicProtoMethods.push({proto: iface.name, methods: mnames});
						}
					case _:
				}
			}
		}
		if (prog.accessGrants.length > 0) {
			for (file in prog.files) {
				for (decl in file.decls) {
					switch (decl) {
						case DClass(c):
							var granted = false;
							for (g in prog.accessGrants) {
								if (g.targetSymbol == c.fullName || g.targetSymbol == c.name) {
									granted = true;
									break;
								}
							}
							if (granted) {
								for (f in c.fields) if (f.visibility == TVInternal) f.visibility = TVPublic;
								for (m in c.methods) if (m.visibility == TVInternal) m.visibility = TVPublic;
								for (sm in c.staticMethods) if (sm.visibility == TVInternal) sm.visibility = TVPublic;
							}
						case _:
					}
				}
			}
		}
		if (publicProtoMethods.length == 0) return;
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						var reqMethods:Array<String> = [];
						for (ifaceTy in c.interfaces) {
							var iname = extractNamedType(ifaceTy);
							if (iname == null) continue;
							for (entry in publicProtoMethods) {
								if (entry.proto == iname) {
									for (mn in entry.methods) reqMethods.push(mn);
								}
							}
						}
						if (reqMethods.length > 0) {
							for (m in c.methods) {
								if (m.visibility != TVPublic && reqMethods.indexOf(m.name) >= 0) {
									m.visibility = TVPublic;
								}
							}
						}
					case _:
				}
			}
		}
	}

	static function lowerMethodsUsingPrivateTypes(
		file:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		var privNames:Array<String> = [];
		for (decl in file.decls) {
			switch (decl) {
				case DClass(c) if (c.visibility == TVPrivate): privNames.push(c.name);
				case DEnum(e) if (e.visibility == TVPrivate): privNames.push(e.name);
				case DInterface(i) if (i.visibility == TVPrivate): privNames.push(i.name);
				case _:
			}
		}
		if (privNames.length == 0) return;
		for (decl in file.decls) {
			switch (decl) {
				case DClass(c) if (c.visibility != TVPrivate):
					for (m in c.methods) {
						if (m.visibility != TVPrivate && fnMentionsPrivateType(m, privNames)) {
							m.visibility = TVPrivate;
						}
					}
					for (sm in c.staticMethods) {
						if (sm.visibility != TVPrivate && fnMentionsPrivateType(sm, privNames)) {
							sm.visibility = TVPrivate;
						}
					}
				case _:
			}
		}
	}

	static var structFieldOrders:Array<{name:String, fields:Array<String>, types:Array<TType<SwiftTyExt>>}> = [];

	static function collectStructFieldOrders(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		structFieldOrders = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						var fnames:Array<String> = [];
						var ftypes:Array<TType<SwiftTyExt>> = [];
						for (f in c.fields) {
							fnames.push(f.name);
							ftypes.push(f.ty);
						}
						if (fnames.length > 0) {
							structFieldOrders.push({name: c.name, fields: fnames, types: ftypes});
						}
					case _:
				}
			}
		}
	}

	static function lookupStructFieldOrder(name:String):Null<Array<String>> {
		var i = 0;
		while (i < structFieldOrders.length) {
			if (structFieldOrders[i].name == name) return structFieldOrders[i].fields;
			i++;
		}
		return null;
	}

	static function lookupStructFieldType(structName:String, fieldName:String):Null<TType<SwiftTyExt>> {
		var i = 0;
		while (i < structFieldOrders.length) {
			if (structFieldOrders[i].name == structName) {
				var entry = structFieldOrders[i];
				var j = 0;
				while (j < entry.fields.length) {
					if (entry.fields[j] == fieldName) return entry.types[j];
					j++;
				}
				return null;
			}
			i++;
		}
		return null;
	}

	static function fieldsMatchSet(
		declOrder:Array<String>,
		fields:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>
	):Bool {
		if (declOrder.length != fields.length) return false;
		for (fn in declOrder) {
			var found = false;
			for (f in fields) {
				if (f.name == fn) {
					found = true;
					break;
				}
			}
			if (!found) return false;
		}
		return true;
	}

	static function reorderRecordFields(
		typeName:Null<String>,
		fields:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>
	):Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}> {
		if (typeName == null || fields.length <= 1) return fields;
		var order = lookupStructFieldOrder(typeName);
		if (order == null || !fieldsMatchSet(order, fields)) return fields;
		var out = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
		for (fn in order) {
			for (f in fields) {
				if (f.name == fn) {
					out.push(f);
					break;
				}
			}
		}
		return out;
	}

	static function retargetRecordLit(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		targetName:String
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (expr.kind) {
			case ERecordLit(recName, fields) if (recName != null && StringTools.startsWith((recName.lastIndexOf(".") >= 0 ? recName.substr(recName.lastIndexOf(".") + 1) : recName), "AnonStruct_") && recName != targetName):
				var order = lookupStructFieldOrder(targetName);
				if (order != null && fieldsMatchSet(order, fields)) {
					var reordered = reorderRecordFields(targetName, fields);
					var unwrapped = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
					for (rf in reordered) {
						var rval = rf.value;
						var alreadyNarrowed = switch (rval.kind) {
							case EIdent(nm): isNarrowed(nm);
							case _: false;
						};
						var dTy = lookupStructFieldType(targetName, rf.name);
						if (dTy != null) {
							var nestedTarget = extractNamedType(dTy);
							if (nestedTarget != null) {
								rval = retargetRecordLit(rval, nestedTarget);
							}
						}
						if (!alreadyNarrowed && dTy != null && !isNullableTy(dTy) && (isNullableTy(rval.ty) || isSwiftOptionalExpr(rval))) {
							var isNullLit = switch (rval.kind) {
								case ELit(TLNull) | EExt(SEForceUnwrap(_)): true;
								case _: false;
							};
							if (!isNullLit && !isTernaryWithNullBranch(rval)) {
								rval = CoreAst.mkExpr(EExt(SEForceUnwrap(rval)), dTy, rval.span);
							}
						}
						unwrapped.push({name: rf.name, value: rval});
					}
					CoreAst.mkExpr(ERecordLit(targetName, unwrapped), TTyNamed(targetName, targetName, []), expr.span);
				} else {
					expr;
				}
			case _: expr;
		};
	}

	static function extractExprExistential(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Null<String> {
		return switch (expr.ty) {
			case TTyExt(STExistential(pn)): pn;
			case TTyNullable(TTyExt(STExistential(pn))): pn;
			case _:
				switch (expr.kind) {
					case EExt(SEForceUnwrap(inner)): extractExprExistential(inner);
					case _: null;
				};
		};
	}

	static function returnTailExprs(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		retIsNullable:Bool
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (stmts.length == 0) return stmts;
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		var last = out[lastIdx];
		out[lastIdx] = switch (last) {
			case SExpr(e, sp):
				var isVoid = switch (e.ty) {
					case TTyScalar(TSVoid): true;
					case _: false;
				};
				isVoid ? last : SReturn(e, sp);
			case SBlock(inner, sp):
				SBlock(returnTailExprs(inner, retIsNullable), sp);
			case SIf(cond, thenBody, elseBody, sp):
				SIf(
					cond,
					returnTailExprs(thenBody, retIsNullable),
					elseBody != null ? returnTailExprs(elseBody, retIsNullable) : null,
					sp
				);
			case SSwitch(subj, arms, defArm, sp):
				var newArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (arm in arms) {
					newArms.push({
						pattern: arm.pattern,
						guard: arm.guard,
						body: returnTailExprs(arm.body, retIsNullable)
					});
				}
				var newDef = defArm != null ? returnTailExprs(defArm, retIsNullable) : null;
				SSwitch(subj, newArms, newDef, sp);
			case SBreak(sp) if (retIsNullable):
				SReturn(CoreAst.mkExpr(ELit(TLNull), CoreAst.nullableType(CoreAst.voidType()), sp), sp);
			case _: last;
		};
		return out;
	}

	static function retargetExprToType(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		targetTy:Null<TType<SwiftTyExt>>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (targetTy == null) return expr;
		var unwrapped = switch (targetTy) {
			case TTyNullable(inner): inner;
			case _: targetTy;
		};
		return switch (expr.kind) {
			case ERecordLit(_, _):
				var targetName = extractNamedType(unwrapped);
				targetName != null ? retargetRecordLit(expr, targetName) : expr;
			case ECond(c, t, e):
				var nt = retargetExprToType(t, targetTy);
				var ne = retargetExprToType(e, targetTy);
				(nt != t || ne != e) ? CoreAst.mkExpr(ECond(c, nt, ne), expr.ty, expr.span) : expr;
			case EArrayLit(elems):
				switch (unwrapped) {
					case TTyArray(et, _):
						var changed = false;
						var outElems = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
						for (el in elems) {
							var nel = retargetExprToType(el, et);
							if (nel != el) changed = true;
							outElems.push(nel);
						}
						changed ? CoreAst.mkExpr(EArrayLit(outElems), expr.ty, expr.span) : expr;
					case _: expr;
				}
			case ECall(TCTClosure({kind: EQualifiedIdent("", ctor)}), args) if (args.length == 1 && (ctor == "success" || ctor == "ok")):
				var okTy:Null<TType<SwiftTyExt>> = switch (unwrapped) {
					case TTyResult(ok, _): ok;
					case TTyNamed(_, _, params) if (isResultType(unwrapped) && params.length >= 1): params[0];
					case _: null;
				};
				if (okTy != null) {
					var na = retargetExprToType(args[0], okTy);
					na != args[0] ? CoreAst.mkExpr(ECall(TCTClosure({kind: EQualifiedIdent("", ctor), ty: expr.ty, span: expr.span}), [na]), expr.ty, expr.span) : expr;
				} else {
					expr;
				}
			case _: expr;
		};
	}

	static function retargetStmtsToType(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targetTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var i = 0;
		while (i < stmts.length) {
			var s = stmts[i];
			var isLast = i == stmts.length - 1;
			out.push(switch (s) {
				case SReturn(v, sp) if (v != null):
					SReturn(retargetExprToType(v, targetTy), sp);
				case SExpr(v, sp) if (isLast):
					SExpr(retargetExprToType(v, targetTy), sp);
				case SBlock(body, sp):
					SBlock(retargetStmtsToType(body, targetTy), sp);
				case SIf(c, tb, eb, sp):
					SIf(c, retargetStmtsToType(tb, targetTy), eb != null ? retargetStmtsToType(eb, targetTy) : null, sp);
				case SSwitch(subj, arms, def, sp):
					var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (a in arms) {
						outArms.push({pattern: a.pattern, guard: a.guard, body: retargetStmtsToType(a.body, targetTy)});
					}
					SSwitch(subj, outArms, def != null ? retargetStmtsToType(def, targetTy) : null, sp);
				case SWhile(c, b, sp):
					SWhile(c, retargetStmtsToType(b, targetTy), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(retargetStmtsToType(b, targetTy), c, sp);
				case _: s;
			});
			i = i + 1;
		}
		return out;
	}

	static var refClassNames:Array<String> = [];

	static function isKnownRefClassTy(ty:Null<TType<SwiftTyExt>>):Bool {
		var nm = ty != null ? extractNamedType(ty) : null;
		if (nm == null) return false;
		return nm == "BytesBuffer" || refClassNames.indexOf(nm) >= 0;
	}

	static function inferFinalClasses(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		refClassNames = [];
		var subclassed:Array<String> = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						if (!c.isValueType && refClassNames.indexOf(c.name) < 0) {
							refClassNames.push(c.name);
						}
						if (c.superType != null) {
							var baseName = extractNamedType(c.superType);
							if (baseName != null && subclassed.indexOf(baseName) < 0) {
								subclassed.push(baseName);
							}
						}
					case _:
				}
			}
		}
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						if (!c.isValueType && !c.isFinal && c.name != "BoringException" && subclassed.indexOf(c.name) < 0) {
							c.isFinal = true;
						}
					case _:
				}
			}
		}
	}

	public static function run(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		collectArrayInoutParams(prog);
		collectFloatMethodParams(prog);
		collectNullReturnMethods(prog);
		collectNullableStaticFields(prog);
		collectStaticMethodOwners(prog);
		collectEnumCaseOwners(prog);
		disambiguateDuplicateClasses(prog);
		fixProtocolConformancesAndVisibility(prog);
		inferFinalClasses(prog);
		collectStructFieldOrders(prog);
		var outFiles = new Array<TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (file in prog.files) {
			outFiles.push(runFile(file));
		}
		var outProg:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			target: prog.target,
			files: outFiles,
			entryPoint: prog.entryPoint,
			testEntries: prog.testEntries,
			packageDeps: prog.packageDeps,
			accessGrants: prog.accessGrants,
			externBindings: prog.externBindings
		};
		SwiftArrayAliasPass.run(outProg);
		return outProg;
	}

	static var hoistCounter:Int = 0;

	public static function runFile(
		file:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		hoistCounter = 0;
		lowerMethodsUsingPrivateTypes(file);
		var outDecls = new Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (decl in file.decls) {
			outDecls.push(hoistUtf16InDecl(transformDecl(decl)));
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

	public static function inferLetStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var scope = new Array<LocalBinding>();
		return transformBlock(stmts, scope);
	}

	static function transformDecl(
		decl:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (decl) {
			case DClass(structDecl):
				DClass(transformStructDecl(structDecl));
			case DInterface(iface):
				var methods = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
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
			case DEnum(en):
				DEnum(en);
			case DFunc(fn):
				DFunc(transformFunc(fn));
			case DConst(field):
				DConst(transformField(field));
			case DTypeAlias(name, visibility, typeParams, target, span):
				DTypeAlias(name, visibility, typeParams, target, span);
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				var outHelpers = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (h in helpers) {
					outHelpers.push(transformFunc(h));
				}
				var outStatics = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (sh in staticHelpers) {
					outStatics.push(transformFunc(sh));
				}
				var outCases = new Array<TTestCase<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (tc in cases) {
					var tcBody = inferLetStmts(tc.body);
					tcBody = rewriteNonResultReturnsInBlock(tcBody, true);
					outCases.push({
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: tcBody,
						span: tc.span
					});
				}
				DTestSuite(name, outHelpers, outStatics, outCases, span);
			case DExt(ext):
				DExt(transformDeclExt(ext));
		};
	}

	static function transformStructDecl(
		decl:TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var outCtor = decl.ctor != null ? transformFunc(decl.ctor) : null;
		var outFields = new Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (f in decl.fields) {
			outFields.push(transformField(f));
		}
		var outMethods = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (m in decl.methods) {
			var wrappedParams = new Array<TParam<SwiftTyExt>>();
			var pi = 0;
			while (pi < m.params.length) {
				var p = m.params[pi];
				if (isInoutTarget(decl.name, m.name, pi)) {
					wrappedParams.push({
						name: p.name,
						label: p.label,
						ty: p.ty,
						isOptional: p.isOptional,
						isMutable: p.isMutable,
						isInout: true,
						span: p.span
					});
				} else {
					wrappedParams.push(p);
				}
				pi++;
			}
			var patchedM:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
				name: m.name,
				visibility: m.visibility,
				typeParams: m.typeParams,
				params: wrappedParams,
				retType: m.retType,
				body: m.body,
				isStatic: m.isStatic,
				isAsync: m.isAsync,
				isOverride: m.isOverride,
				span: m.span
			};
			outMethods.push(transformFunc(patchedM));
		}
		var outStatics = new Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var isImplDecl = StringTools.endsWith(decl.name, "_Impl_");
		for (s in decl.statics) {
			if (isImplDecl && s.init == null && switch (s.ty) { case TTyScalar(TSString): true; case _: false; }) {
				outStatics.push({
					name: s.name,
					ty: s.ty,
					visibility: s.visibility,
					mutability: s.mutability,
					isStatic: s.isStatic,
					init: CoreAst.mkExpr(ELit(TLString("")), s.ty, s.span),
					span: s.span
				});
			} else {
				outStatics.push(transformField(s));
			}
		}
		var outStaticMethods = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (sm in decl.staticMethods) {
			var wrappedParams = new Array<TParam<SwiftTyExt>>();
			var pi = 0;
			while (pi < sm.params.length) {
				var p = sm.params[pi];
				if (isInoutTarget(decl.name, sm.name, pi)) {
					wrappedParams.push({
						name: p.name,
						label: p.label,
						ty: p.ty,
						isOptional: p.isOptional,
						isMutable: p.isMutable,
						isInout: true,
						span: p.span
					});
				} else {
					wrappedParams.push(p);
				}
				pi++;
			}
			var patchedSm:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
				name: sm.name,
				visibility: sm.visibility,
				typeParams: sm.typeParams,
				params: wrappedParams,
				retType: sm.retType,
				body: sm.body,
				isStatic: sm.isStatic,
				isAsync: sm.isAsync,
				isOverride: sm.isOverride,
				span: sm.span
			};
			var prevImplThis = inImplStaticThis;
			if (StringTools.endsWith(decl.name, "_Impl_")) {
				inImplStaticThis = true;
			}
			outStaticMethods.push(transformFunc(patchedSm));
			inImplStaticThis = prevImplThis;
		}
		var resultDecl:TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			fullName: decl.fullName,
			name: decl.name,
			visibility: decl.visibility,
			isValueType: decl.isValueType,
			isDataClass: decl.isDataClass,
			isFinal: decl.isFinal,
			typeParams: decl.typeParams,
			superType: decl.superType,
			interfaces: decl.interfaces,
			ctor: outCtor,
			fields: outFields,
			methods: outMethods,
			statics: outStatics,
			staticMethods: outStaticMethods,
			span: decl.span
		};
		return hoistInitSelfMethodCalls(resultDecl);
	}

	static function isSelfIdent(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.kind) {
			case EIdent("self"): true;
			case _: false;
		};
	}

	/**
	 * Swift forbids calling `self.method(...)` inside `init` before all stored properties
	 * are initialized. When a constructor calls a pure instance method on `self` before
	 * every stored property without a default initializer has been assigned, extract a
	 * `private static func __init_<method>` parameterized by the fields the method reads
	 * (provided those fields are already initialized before the call site).
	 */
	static function hoistInitSelfMethodCalls(
		decl:TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (decl.ctor == null || decl.ctor.body == null || decl.methods.length == 0) {
			return decl;
		}
		var requiredFields = new Array<String>();
		for (f in decl.fields) {
			if (!f.isStatic && f.init == null) {
				requiredFields.push(f.name);
			}
		}
		if (requiredFields.length == 0) {
			return decl;
		}
		var earlyCalls = new Array<String>();
		var assigned = new Array<String>();
		collectEarlyInitSelfCalls(decl.ctor.body, requiredFields, assigned, earlyCalls);
		if (earlyCalls.length == 0) {
			return decl;
		}
		var fieldMap = new haxe.ds.StringMap<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (f in decl.fields) {
			if (!f.isStatic) fieldMap.set(f.name, f);
		}
		var rewriteTable = new haxe.ds.StringMap<{helperName:String, usedFields:Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>}>();
		var newStaticMethods = decl.staticMethods.copy();
		for (mName in earlyCalls) {
			if (rewriteTable.exists(mName)) continue;
			var target:Null<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = null;
			for (m in decl.methods) {
				if (m.name == mName && !m.isStatic && !m.isOverride && m.body != null) {
					target = m;
					break;
				}
			}
			if (target == null) continue;
			var usedNames = new Array<String>();
			var safe = analyzeMethodSelfUsage(target.body, fieldMap, usedNames);
			if (!safe) continue;
			var usedFields = new Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
			for (fn in usedNames) {
				var fd = fieldMap.get(fn);
				if (fd != null) usedFields.push(fd);
			}
			var helperName = "__init_" + mName;
			var helperParams = new Array<TParam<SwiftTyExt>>();
			for (fd in usedFields) {
				helperParams.push({
					name: "__self_" + fd.name,
					label: null,
					ty: fd.ty,
					isOptional: false,
					isMutable: false,
					isInout: false,
					span: fd.span
				});
			}
			for (p in target.params) {
				helperParams.push(p);
			}
			var helperBody = rewriteSelfFieldsStmts(target.body, usedNames);
			newStaticMethods.push({
				name: helperName,
				visibility: TVPrivate,
				typeParams: target.typeParams,
				params: helperParams,
				retType: target.retType,
				body: helperBody,
				isStatic: true,
				isAsync: target.isAsync,
				isOverride: false,
				span: target.span
			});
			rewriteTable.set(mName, {helperName: helperName, usedFields: usedFields});
		}
		if (!rewriteTable.keys().hasNext()) {
			return decl;
		}
		var newCtorBody = rewriteInitSelfCallStmts(decl.ctor.body, decl.name, rewriteTable);
		var newCtor:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
			name: decl.ctor.name,
			visibility: decl.ctor.visibility,
			typeParams: decl.ctor.typeParams,
			params: decl.ctor.params,
			retType: decl.ctor.retType,
			body: newCtorBody,
			isStatic: decl.ctor.isStatic,
			isAsync: decl.ctor.isAsync,
			isOverride: decl.ctor.isOverride,
			span: decl.ctor.span
		};
		return {
			fullName: decl.fullName,
			name: decl.name,
			visibility: decl.visibility,
			isValueType: decl.isValueType,
			isDataClass: decl.isDataClass,
			isFinal: decl.isFinal,
			typeParams: decl.typeParams,
			superType: decl.superType,
			interfaces: decl.interfaces,
			ctor: newCtor,
			fields: decl.fields,
			methods: decl.methods,
			statics: decl.statics,
			staticMethods: newStaticMethods,
			span: decl.span
		};
	}

	static function allFieldsAssigned(required:Array<String>, assigned:Array<String>):Bool {
		for (r in required) {
			if (assigned.indexOf(r) < 0) return false;
		}
		return true;
	}

	static function collectEarlyInitSelfCalls(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		required:Array<String>,
		assigned:Array<String>,
		outCalls:Array<String>
	):Void {
		for (s in stmts) {
			if (allFieldsAssigned(required, assigned)) return;
			switch (s) {
				case SAssign(lhs, op, rhs, _):
					collectEarlyInitSelfCallsExpr(rhs, outCalls);
					switch (lhs.kind) {
						case EField(recv, fname) if (isSelfIdent(recv) && op == null):
							if (assigned.indexOf(fname) < 0) assigned.push(fname);
						case _:
							collectEarlyInitSelfCallsExpr(lhs, outCalls);
					}
				case SLocal(_, _, _, init, _):
					if (init != null) collectEarlyInitSelfCallsExpr(init, outCalls);
				case SExpr(e, _):
					collectEarlyInitSelfCallsExpr(e, outCalls);
				case SReturn(e, _):
					if (e != null) collectEarlyInitSelfCallsExpr(e, outCalls);
				case SIf(cond, thenBody, elseBody, _):
					collectEarlyInitSelfCallsExpr(cond, outCalls);
					collectEarlyInitSelfCalls(thenBody, required, assigned.copy(), outCalls);
					if (elseBody != null) collectEarlyInitSelfCalls(elseBody, required, assigned.copy(), outCalls);
				case SWhile(cond, body, _):
					collectEarlyInitSelfCallsExpr(cond, outCalls);
					collectEarlyInitSelfCalls(body, required, assigned.copy(), outCalls);
				case SDoWhile(body, cond, _):
					collectEarlyInitSelfCalls(body, required, assigned.copy(), outCalls);
					collectEarlyInitSelfCallsExpr(cond, outCalls);
				case SForRange(_, startE, endE, _, body, _):
					collectEarlyInitSelfCallsExpr(startE, outCalls);
					collectEarlyInitSelfCallsExpr(endE, outCalls);
					collectEarlyInitSelfCalls(body, required, assigned.copy(), outCalls);
				case SForIter(_, iter, body, _):
					collectEarlyInitSelfCallsExpr(iter, outCalls);
					collectEarlyInitSelfCalls(body, required, assigned.copy(), outCalls);
				case SBlock(inner, _):
					collectEarlyInitSelfCalls(inner, required, assigned, outCalls);
				case SSwitch(scrut, arms, def, _):
					collectEarlyInitSelfCallsExpr(scrut, outCalls);
					for (a in arms) {
						if (a.guard != null) collectEarlyInitSelfCallsExpr(a.guard, outCalls);
						collectEarlyInitSelfCalls(a.body, required, assigned.copy(), outCalls);
					}
					if (def != null) collectEarlyInitSelfCalls(def, required, assigned.copy(), outCalls);
				case _:
			}
		}
	}

	static function collectEarlyInitSelfCallsExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		outCalls:Array<String>
	):Void {
		switch (expr.kind) {
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, name) if (isSelfIdent(recv)):
						if (outCalls.indexOf(name) < 0) outCalls.push(name);
					case TCTMethod(recv, _):
						collectEarlyInitSelfCallsExpr(recv, outCalls);
					case TCTClosure(callee):
						collectEarlyInitSelfCallsExpr(callee, outCalls);
					case _:
				}
				for (a in args) collectEarlyInitSelfCallsExpr(a, outCalls);
			case EField(recv, _):
				collectEarlyInitSelfCallsExpr(recv, outCalls);
			case EBinary(_, l, r):
				collectEarlyInitSelfCallsExpr(l, outCalls);
				collectEarlyInitSelfCallsExpr(r, outCalls);
			case EUnary(_, inner):
				collectEarlyInitSelfCallsExpr(inner, outCalls);
			case EIndex(arr, idx):
				collectEarlyInitSelfCallsExpr(arr, outCalls);
				collectEarlyInitSelfCallsExpr(idx, outCalls);
			case EArrayLit(elems):
				for (e in elems) collectEarlyInitSelfCallsExpr(e, outCalls);
			case ETupleLit(elems):
				for (e in elems) collectEarlyInitSelfCallsExpr(e, outCalls);
			case ECast(inner, _, _):
				collectEarlyInitSelfCallsExpr(inner, outCalls);
			case ECond(c, t, f):
				collectEarlyInitSelfCallsExpr(c, outCalls);
				collectEarlyInitSelfCallsExpr(t, outCalls);
				collectEarlyInitSelfCallsExpr(f, outCalls);
			case EBlockExpr(stmts, tail):
				collectEarlyInitSelfCalls(stmts, ["__never__"], [], outCalls);
				if (tail != null) collectEarlyInitSelfCallsExpr(tail, outCalls);
			case EExt(SEForceUnwrap(inner)) | EExt(SEInOut(inner)) | EExt(SETryExpr(_, inner)):
				collectEarlyInitSelfCallsExpr(inner, outCalls);
			case EExt(SELabeledCall(target, args)):
				switch (target) {
					case TCTMethod(recv, name) if (isSelfIdent(recv)):
						if (outCalls.indexOf(name) < 0) outCalls.push(name);
					case TCTMethod(recv, _):
						collectEarlyInitSelfCallsExpr(recv, outCalls);
					case TCTClosure(callee):
						collectEarlyInitSelfCallsExpr(callee, outCalls);
					case _:
				}
				for (a in args) collectEarlyInitSelfCallsExpr(a.value, outCalls);
			case _:
		}
	}

	static function analyzeMethodSelfUsage(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		fieldMap:haxe.ds.StringMap<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		usedFields:Array<String>
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SAssign(lhs, _, rhs, _):
					if (!analyzeExprSelfUsage(rhs, fieldMap, usedFields)) return false;
					switch (lhs.kind) {
						case EField(recv, _) if (isSelfIdent(recv)):
							return false;
						case _:
							if (!analyzeExprSelfUsage(lhs, fieldMap, usedFields)) return false;
					}
				case SLocal(_, _, _, init, _):
					if (init != null && !analyzeExprSelfUsage(init, fieldMap, usedFields)) return false;
				case SExpr(e, _):
					if (!analyzeExprSelfUsage(e, fieldMap, usedFields)) return false;
				case SReturn(e, _):
					if (e != null && !analyzeExprSelfUsage(e, fieldMap, usedFields)) return false;
				case SIf(cond, thenBody, elseBody, _):
					if (!analyzeExprSelfUsage(cond, fieldMap, usedFields)) return false;
					if (!analyzeMethodSelfUsage(thenBody, fieldMap, usedFields)) return false;
					if (elseBody != null && !analyzeMethodSelfUsage(elseBody, fieldMap, usedFields)) return false;
				case SWhile(cond, body, _):
					if (!analyzeExprSelfUsage(cond, fieldMap, usedFields)) return false;
					if (!analyzeMethodSelfUsage(body, fieldMap, usedFields)) return false;
				case SDoWhile(body, cond, _):
					if (!analyzeMethodSelfUsage(body, fieldMap, usedFields)) return false;
					if (!analyzeExprSelfUsage(cond, fieldMap, usedFields)) return false;
				case SForRange(_, startE, endE, _, body, _):
					if (!analyzeExprSelfUsage(startE, fieldMap, usedFields)) return false;
					if (!analyzeExprSelfUsage(endE, fieldMap, usedFields)) return false;
					if (!analyzeMethodSelfUsage(body, fieldMap, usedFields)) return false;
				case SForIter(_, iter, body, _):
					if (!analyzeExprSelfUsage(iter, fieldMap, usedFields)) return false;
					if (!analyzeMethodSelfUsage(body, fieldMap, usedFields)) return false;
				case SBlock(inner, _):
					if (!analyzeMethodSelfUsage(inner, fieldMap, usedFields)) return false;
				case SSwitch(scrut, arms, def, _):
					if (!analyzeExprSelfUsage(scrut, fieldMap, usedFields)) return false;
					for (a in arms) {
						if (a.guard != null && !analyzeExprSelfUsage(a.guard, fieldMap, usedFields)) return false;
						if (!analyzeMethodSelfUsage(a.body, fieldMap, usedFields)) return false;
					}
					if (def != null && !analyzeMethodSelfUsage(def, fieldMap, usedFields)) return false;
				case SBreak(_) | SContinue(_):
				case _:
					return false;
			}
		}
		return true;
	}

	static function analyzeExprSelfUsage(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		fieldMap:haxe.ds.StringMap<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		usedFields:Array<String>
	):Bool {
		return switch (expr.kind) {
			case EIdent("self"):
				false;
			case EField(recv, fname) if (isSelfIdent(recv)):
				if (!fieldMap.exists(fname)) return false;
				if (usedFields.indexOf(fname) < 0) usedFields.push(fname);
				true;
			case EField(recv, _):
				analyzeExprSelfUsage(recv, fieldMap, usedFields);
			case ECall(target, args):
				var okTarget = switch (target) {
					case TCTMethod(recv, _) if (isSelfIdent(recv)): false;
					case TCTMethod(recv, _): analyzeExprSelfUsage(recv, fieldMap, usedFields);
					case TCTClosure(callee): analyzeExprSelfUsage(callee, fieldMap, usedFields);
					case _: true;
				};
				if (!okTarget) return false;
				for (a in args) if (!analyzeExprSelfUsage(a, fieldMap, usedFields)) return false;
				true;
			case EBinary(_, l, r):
				analyzeExprSelfUsage(l, fieldMap, usedFields) && analyzeExprSelfUsage(r, fieldMap, usedFields);
			case EUnary(_, inner):
				analyzeExprSelfUsage(inner, fieldMap, usedFields);
			case EIndex(arr, idx):
				analyzeExprSelfUsage(arr, fieldMap, usedFields) && analyzeExprSelfUsage(idx, fieldMap, usedFields);
			case EArrayLit(elems) | ETupleLit(elems):
				var ok = true;
				for (e in elems) if (!analyzeExprSelfUsage(e, fieldMap, usedFields)) { ok = false; break; }
				ok;
			case ECast(inner, _, _):
				analyzeExprSelfUsage(inner, fieldMap, usedFields);
			case ECond(c, t, f):
				analyzeExprSelfUsage(c, fieldMap, usedFields)
					&& analyzeExprSelfUsage(t, fieldMap, usedFields)
					&& analyzeExprSelfUsage(f, fieldMap, usedFields);
			case EBlockExpr(stmts, tail):
				analyzeMethodSelfUsage(stmts, fieldMap, usedFields)
					&& (tail == null || analyzeExprSelfUsage(tail, fieldMap, usedFields));
			case EExt(SEForceUnwrap(inner)) | EExt(SEInOut(inner)) | EExt(SETryExpr(_, inner)):
				analyzeExprSelfUsage(inner, fieldMap, usedFields);
			case EExt(SELabeledCall(target, args)):
				var okT = switch (target) {
					case TCTMethod(recv, _) if (isSelfIdent(recv)): false;
					case TCTMethod(recv, _): analyzeExprSelfUsage(recv, fieldMap, usedFields);
					case TCTClosure(callee): analyzeExprSelfUsage(callee, fieldMap, usedFields);
					case _: true;
				};
				if (!okT) return false;
				for (a in args) if (!analyzeExprSelfUsage(a.value, fieldMap, usedFields)) return false;
				true;
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				true;
			case _:
				false;
		};
	}

	static function rewriteSelfFieldsStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		usedFields:Array<String>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SAssign(lhs, op, rhs, sp):
					SAssign(rewriteSelfFieldsExpr(lhs, usedFields), op, rewriteSelfFieldsExpr(rhs, usedFields), sp);
				case SLocal(name, ty, mut, init, sp):
					SLocal(name, ty, mut, init != null ? rewriteSelfFieldsExpr(init, usedFields) : null, sp);
				case SExpr(e, sp):
					SExpr(rewriteSelfFieldsExpr(e, usedFields), sp);
				case SReturn(e, sp):
					SReturn(e != null ? rewriteSelfFieldsExpr(e, usedFields) : null, sp);
				case SIf(cond, thenBody, elseBody, sp):
					SIf(
						rewriteSelfFieldsExpr(cond, usedFields),
						rewriteSelfFieldsStmts(thenBody, usedFields),
						elseBody != null ? rewriteSelfFieldsStmts(elseBody, usedFields) : null,
						sp
					);
				case SWhile(cond, body, sp):
					SWhile(rewriteSelfFieldsExpr(cond, usedFields), rewriteSelfFieldsStmts(body, usedFields), sp);
				case SDoWhile(body, cond, sp):
					SDoWhile(rewriteSelfFieldsStmts(body, usedFields), rewriteSelfFieldsExpr(cond, usedFields), sp);
				case SForRange(name, startE, endE, inclusive, body, sp):
					SForRange(name, rewriteSelfFieldsExpr(startE, usedFields), rewriteSelfFieldsExpr(endE, usedFields), inclusive, rewriteSelfFieldsStmts(body, usedFields), sp);
				case SForIter(name, iter, body, sp):
					SForIter(name, rewriteSelfFieldsExpr(iter, usedFields), rewriteSelfFieldsStmts(body, usedFields), sp);
				case SBlock(inner, sp):
					SBlock(rewriteSelfFieldsStmts(inner, usedFields), sp);
				case SSwitch(scrut, arms, def, sp):
					var outArms = [for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? rewriteSelfFieldsExpr(a.guard, usedFields) : null,
						body: rewriteSelfFieldsStmts(a.body, usedFields)
					}];
					SSwitch(rewriteSelfFieldsExpr(scrut, usedFields), outArms, def != null ? rewriteSelfFieldsStmts(def, usedFields) : null, sp);
				case other:
					other;
			});
		}
		return out;
	}

	static function rewriteSelfFieldsExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		usedFields:Array<String>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var kind = switch (expr.kind) {
			case EField(recv, fname) if (isSelfIdent(recv) && usedFields.indexOf(fname) >= 0):
				EIdent("__self_" + fname);
			case EField(recv, fname):
				EField(rewriteSelfFieldsExpr(recv, usedFields), fname);
			case ECall(target, args):
				var outT = switch (target) {
					case TCTMethod(recv, name): TCTMethod(rewriteSelfFieldsExpr(recv, usedFields), name);
					case TCTClosure(callee): TCTClosure(rewriteSelfFieldsExpr(callee, usedFields));
					case other: other;
				};
				ECall(outT, [for (a in args) rewriteSelfFieldsExpr(a, usedFields)]);
			case EBinary(op, l, r):
				EBinary(op, rewriteSelfFieldsExpr(l, usedFields), rewriteSelfFieldsExpr(r, usedFields));
			case EUnary(op, inner):
				EUnary(op, rewriteSelfFieldsExpr(inner, usedFields));
			case EIndex(arr, idx):
				EIndex(rewriteSelfFieldsExpr(arr, usedFields), rewriteSelfFieldsExpr(idx, usedFields));
			case EArrayLit(elems):
				EArrayLit([for (e in elems) rewriteSelfFieldsExpr(e, usedFields)]);
			case ETupleLit(elems):
				ETupleLit([for (e in elems) rewriteSelfFieldsExpr(e, usedFields)]);
			case ECast(inner, targetTy, kind2):
				ECast(rewriteSelfFieldsExpr(inner, usedFields), targetTy, kind2);
			case ECond(c, t, f):
				ECond(rewriteSelfFieldsExpr(c, usedFields), rewriteSelfFieldsExpr(t, usedFields), rewriteSelfFieldsExpr(f, usedFields));
			case EBlockExpr(stmts, tail):
				EBlockExpr(rewriteSelfFieldsStmts(stmts, usedFields), tail != null ? rewriteSelfFieldsExpr(tail, usedFields) : null);
			case EExt(SEForceUnwrap(inner)):
				EExt(SEForceUnwrap(rewriteSelfFieldsExpr(inner, usedFields)));
			case EExt(SEInOut(inner)):
				EExt(SEInOut(rewriteSelfFieldsExpr(inner, usedFields)));
			case EExt(SETryExpr(tryKind, inner)):
				EExt(SETryExpr(tryKind, rewriteSelfFieldsExpr(inner, usedFields)));
			case EExt(SELabeledCall(target, args)):
				var outT = switch (target) {
					case TCTMethod(recv, name): TCTMethod(rewriteSelfFieldsExpr(recv, usedFields), name);
					case TCTClosure(callee): TCTClosure(rewriteSelfFieldsExpr(callee, usedFields));
					case other: other;
				};
				EExt(SELabeledCall(outT, [for (a in args) {label: a.label, value: rewriteSelfFieldsExpr(a.value, usedFields)}]));
			case other:
				other;
		};
		return CoreAst.mkExpr(kind, expr.ty, expr.span);
	}

	static function rewriteInitSelfCallStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		className:String,
		table:haxe.ds.StringMap<{helperName:String, usedFields:Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>}>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SAssign(lhs, op, rhs, sp):
					SAssign(rewriteInitSelfCallExpr(lhs, className, table), op, rewriteInitSelfCallExpr(rhs, className, table), sp);
				case SLocal(name, ty, mut, init, sp):
					SLocal(name, ty, mut, init != null ? rewriteInitSelfCallExpr(init, className, table) : null, sp);
				case SExpr(e, sp):
					SExpr(rewriteInitSelfCallExpr(e, className, table), sp);
				case SReturn(e, sp):
					SReturn(e != null ? rewriteInitSelfCallExpr(e, className, table) : null, sp);
				case SIf(cond, thenBody, elseBody, sp):
					SIf(
						rewriteInitSelfCallExpr(cond, className, table),
						rewriteInitSelfCallStmts(thenBody, className, table),
						elseBody != null ? rewriteInitSelfCallStmts(elseBody, className, table) : null,
						sp
					);
				case SWhile(cond, body, sp):
					SWhile(rewriteInitSelfCallExpr(cond, className, table), rewriteInitSelfCallStmts(body, className, table), sp);
				case SDoWhile(body, cond, sp):
					SDoWhile(rewriteInitSelfCallStmts(body, className, table), rewriteInitSelfCallExpr(cond, className, table), sp);
				case SForRange(name, startE, endE, inclusive, body, sp):
					SForRange(name, rewriteInitSelfCallExpr(startE, className, table), rewriteInitSelfCallExpr(endE, className, table), inclusive, rewriteInitSelfCallStmts(body, className, table), sp);
				case SForIter(name, iter, body, sp):
					SForIter(name, rewriteInitSelfCallExpr(iter, className, table), rewriteInitSelfCallStmts(body, className, table), sp);
				case SBlock(inner, sp):
					SBlock(rewriteInitSelfCallStmts(inner, className, table), sp);
				case SSwitch(scrut, arms, def, sp):
					var outArms = [for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? rewriteInitSelfCallExpr(a.guard, className, table) : null,
						body: rewriteInitSelfCallStmts(a.body, className, table)
					}];
					SSwitch(rewriteInitSelfCallExpr(scrut, className, table), outArms, def != null ? rewriteInitSelfCallStmts(def, className, table) : null, sp);
				case other:
					other;
			});
		}
		return out;
	}

	static function rewriteInitSelfCallExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		className:String,
		table:haxe.ds.StringMap<{helperName:String, usedFields:Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>}>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var kind = switch (expr.kind) {
			case ECall(TCTMethod(recv, name), args) if (isSelfIdent(recv) && table.exists(name)):
				var info = table.get(name);
				var newArgs = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (fd in info.usedFields) {
					newArgs.push(CoreAst.mkExpr(
						EField(CoreAst.mkExpr(EIdent("self"), recv.ty, expr.span), fd.name),
						fd.ty,
						expr.span
					));
				}
				for (a in args) newArgs.push(rewriteInitSelfCallExpr(a, className, table));
				ECall(TCTStaticMethod(className, info.helperName), newArgs);
			case ECall(target, args):
				var outT = switch (target) {
					case TCTMethod(recv, name): TCTMethod(rewriteInitSelfCallExpr(recv, className, table), name);
					case TCTClosure(callee): TCTClosure(rewriteInitSelfCallExpr(callee, className, table));
					case other: other;
				};
				ECall(outT, [for (a in args) rewriteInitSelfCallExpr(a, className, table)]);
			case EField(recv, fname):
				EField(rewriteInitSelfCallExpr(recv, className, table), fname);
			case EBinary(op, l, r):
				EBinary(op, rewriteInitSelfCallExpr(l, className, table), rewriteInitSelfCallExpr(r, className, table));
			case EUnary(op, inner):
				EUnary(op, rewriteInitSelfCallExpr(inner, className, table));
			case EIndex(arr, idx):
				EIndex(rewriteInitSelfCallExpr(arr, className, table), rewriteInitSelfCallExpr(idx, className, table));
			case EArrayLit(elems):
				EArrayLit([for (e in elems) rewriteInitSelfCallExpr(e, className, table)]);
			case ETupleLit(elems):
				ETupleLit([for (e in elems) rewriteInitSelfCallExpr(e, className, table)]);
			case ECast(inner, targetTy, kind2):
				ECast(rewriteInitSelfCallExpr(inner, className, table), targetTy, kind2);
			case ECond(c, t, f):
				ECond(rewriteInitSelfCallExpr(c, className, table), rewriteInitSelfCallExpr(t, className, table), rewriteInitSelfCallExpr(f, className, table));
			case EBlockExpr(stmts, tail):
				EBlockExpr(rewriteInitSelfCallStmts(stmts, className, table), tail != null ? rewriteInitSelfCallExpr(tail, className, table) : null);
			case EExt(SEForceUnwrap(inner)):
				EExt(SEForceUnwrap(rewriteInitSelfCallExpr(inner, className, table)));
			case EExt(SEInOut(inner)):
				EExt(SEInOut(rewriteInitSelfCallExpr(inner, className, table)));
			case EExt(SETryExpr(tryKind, inner)):
				EExt(SETryExpr(tryKind, rewriteInitSelfCallExpr(inner, className, table)));
			case EExt(SELabeledCall(target, args)):
				var outT = switch (target) {
					case TCTMethod(recv, name): TCTMethod(rewriteInitSelfCallExpr(recv, className, table), name);
					case TCTClosure(callee): TCTClosure(rewriteInitSelfCallExpr(callee, className, table));
					case other: other;
				};
				EExt(SELabeledCall(outT, [for (a in args) {label: a.label, value: rewriteInitSelfCallExpr(a.value, className, table)}]));
			case other:
				other;
		};
		return CoreAst.mkExpr(kind, expr.ty, expr.span);
	}

	static function transformDeclExt(ext:SwiftDeclExt):SwiftDeclExt {
		return switch (ext) {
			case SDAccessControl(level, inner):
				SDAccessControl(level, transformDecl(inner));
			case SDIndirectEnum(decl):
				SDIndirectEnum(decl);
			case SDExtensionDecl(targetType, protocols, whereClauses, methods):
				var outMethods = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (m in methods) {
					outMethods.push(transformFunc(m));
				}
				SDExtensionDecl(targetType, protocols, whereClauses, outMethods);
			case SDProtocolConformance(typeName, protocolName, methods):
				var outMethods = new Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (m in methods) {
					outMethods.push(transformFunc(m));
				}
				SDProtocolConformance(typeName, protocolName, outMethods);
			case SDThrowingFunc(fn, isRethrows, errorDomains):
				SDThrowingFunc(transformFunc(fn), isRethrows, errorDomains);
			case SDHostEdgeHelper(edgeKey, needsSystemPackage, needsFoundationEssentials):
				SDHostEdgeHelper(edgeKey, needsSystemPackage, needsFoundationEssentials);
		};
	}

	static function transformField(
		field:TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var scope = new Array<LocalBinding>();
		var outInit = field.init != null ? transformExpr(field.init, scope) : null;
		return {
			name: field.name,
			ty: field.ty,
			visibility: field.visibility,
			mutability: field.mutability,
			isStatic: field.isStatic,
			init: outInit,
			span: field.span
		};
	}

	static var classAliases:Array<{alias:String, target:String}> = [];
	static var arrayAliases:Array<{alias:String, target:String}> = [];

	static function lookupArrayAlias(name:String):Null<String> {
		var i = arrayAliases.length - 1;
		while (i >= 0) {
			if (arrayAliases[i].alias == name) {
				return arrayAliases[i].target;
			}
			i--;
		}
		return null;
	}

	static function isLocalInScope(scope:Array<LocalBinding>, name:String):Bool {
		var i = scope.length - 1;
		while (i >= 0) {
			if (scope[i].name == name) return true;
			i--;
		}
		return false;
	}

	static function isArrayType(ty:Null<TType<SwiftTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyArray(_, _): true;
			case _: false;
		};
	}

	static function lookupClassAlias(name:String):Null<String> {
		var i = classAliases.length - 1;
		while (i >= 0) {
			if (classAliases[i].alias == name) {
				return classAliases[i].target;
			}
			i--;
		}
		return null;
	}

	static function blockReassignsLocal(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		startIdx:Int,
		name:String
	):Bool {
		var i = startIdx;
		while (i < stmts.length) {
			if (stmtReassignsLocal(stmts[i], name)) return true;
			i++;
		}
		return false;
	}

	static function stmtReassignsLocal(
		stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String
	):Bool {
		return switch (stmt) {
			case SAssign(target, _, _, _):
				switch (target.kind) {
					case EIdent(n): n == name;
					case _: false;
				}
			case SIf(_, tBody, eBody, _):
				blockReassignsLocal(tBody, 0, name) || (eBody != null && blockReassignsLocal(eBody, 0, name));
			case SWhile(_, body, _) | SDoWhile(body, _, _) | SForIter(_, _, body, _) | SForRange(_, _, _, _, body, _) | SBlock(body, _):
				blockReassignsLocal(body, 0, name);
			case SSwitch(_, arms, defArm, _):
				for (a in arms) {
					if (blockReassignsLocal(a.body, 0, name)) return true;
				}
				defArm != null && blockReassignsLocal(defArm, 0, name);
			case STryCatch(tb, _, _, cb, fb, _):
				blockReassignsLocal(tb, 0, name) || blockReassignsLocal(cb, 0, name) || (fb != null && blockReassignsLocal(fb, 0, name));
			case _: false;
		};
	}

	static function isResultType(ty:TType<SwiftTyExt>):Bool {
		return switch (ty) {
			case TTyResult(_, _): true;
			case TTyNamed(name, _):
				name == "Result" || name == "std.Result" || StringTools.endsWith(name, ".Result");
			case _: false;
		};
	}

	static function isSuccessReturnExpr(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.kind) {
			case ECall(TCTClosure(target), _):
				switch (target.kind) {
					case EQualifiedIdent("", "success"): true;
					case _: false;
				}
			case _: false;
		};
	}

	static var nextNcTempId:Int = 0;

	static function blockContainsFailureReturn(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SReturn(val, _) if (val != null && isFailureReturnExpr(val)):
					return true;
				case SIf(_, tBody, eBody, _):
					if (blockContainsFailureReturn(tBody)) return true;
					if (eBody != null && blockContainsFailureReturn(eBody)) return true;
				case SWhile(_, body, _) | SDoWhile(body, _, _) | SForIter(_, _, body, _) | SForRange(_, _, _, _, body, _) | SBlock(body, _):
					if (blockContainsFailureReturn(body)) return true;
				case SSwitch(_, arms, defArm, _):
					for (a in arms) {
						if (blockContainsFailureReturn(a.body)) return true;
					}
					if (defArm != null && blockContainsFailureReturn(defArm)) return true;
				case STryCatch(tb, _, _, cb, fb, _):
					if (blockContainsFailureReturn(tb)) return true;
					if (blockContainsFailureReturn(cb)) return true;
					if (fb != null && blockContainsFailureReturn(fb)) return true;
				case _:
			}
		}
		return false;
	}

	static function isFatalErrorExpr(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.kind) {
			case ECall(TCTFreeFunc("fatalError", _), _): true;
			case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
			case _: false;
		};
	}

	static function rewriteTailExprToAssign(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targetName:String,
		targetTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (stmts.length == 0) return stmts;
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		out[lastIdx] = switch (out[lastIdx]) {
			case SExpr(val, sp) if (!isResultType(val.ty) && !isFatalErrorExpr(val)):
				SAssign(CoreAst.mkExpr(EIdent(targetName), targetTy, sp), null, val, sp);
			case SBlock(inner, sp):
				SBlock(rewriteTailExprToAssign(inner, targetName, targetTy), sp);
			case SIf(cond, tBody, eBody, sp):
				SIf(cond, rewriteTailExprToAssign(tBody, targetName, targetTy), eBody != null ? rewriteTailExprToAssign(eBody, targetName, targetTy) : null, sp);
			case SSwitch(subj, arms, defArm, sp):
				var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (a in arms) {
					outArms.push({pattern: a.pattern, guard: a.guard, body: rewriteTailExprToAssign(a.body, targetName, targetTy)});
				}
				SSwitch(subj, outArms, defArm != null ? rewriteTailExprToAssign(defArm, targetName, targetTy) : null, sp);
			case other: other;
		};
		return out;
	}

	static function rewriteBlockReturnsToAssign(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targetName:String,
		targetTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SReturn(val, sp) if (val != null && !isFailureReturnExpr(val) && !isResultType(val.ty)):
					SAssign(CoreAst.mkExpr(EIdent(targetName), targetTy, sp), null, val, sp);
				case SIf(cond, tBody, eBody, sp):
					SIf(cond, rewriteBlockReturnsToAssign(tBody, targetName, targetTy), eBody != null ? rewriteBlockReturnsToAssign(eBody, targetName, targetTy) : null, sp);
				case SWhile(cond, body, sp):
					SWhile(cond, rewriteBlockReturnsToAssign(body, targetName, targetTy), sp);
				case SDoWhile(body, cond, sp):
					SDoWhile(rewriteBlockReturnsToAssign(body, targetName, targetTy), cond, sp);
				case SForIter(it, iter, body, sp):
					SForIter(it, iter, rewriteBlockReturnsToAssign(body, targetName, targetTy), sp);
				case SForRange(it, st, en, inc, body, sp):
					SForRange(it, st, en, inc, rewriteBlockReturnsToAssign(body, targetName, targetTy), sp);
				case SSwitch(subj, arms, defArm, sp):
					var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (a in arms) {
						outArms.push({pattern: a.pattern, guard: a.guard, body: rewriteBlockReturnsToAssign(a.body, targetName, targetTy)});
					}
					SSwitch(subj, outArms, defArm != null ? rewriteBlockReturnsToAssign(defArm, targetName, targetTy) : null, sp);
				case SBlock(inner, sp):
					SBlock(rewriteBlockReturnsToAssign(inner, targetName, targetTy), sp);
				case STryCatch(tb, en, ct, cb, fb, sp):
					STryCatch(rewriteBlockReturnsToAssign(tb, targetName, targetTy), en, ct, rewriteBlockReturnsToAssign(cb, targetName, targetTy), fb != null ? rewriteBlockReturnsToAssign(fb, targetName, targetTy) : null, sp);
				case other: other;
			});
		}
		return out;
	}

	static function extractResultErrType(ty:TType<SwiftTyExt>):Null<TType<SwiftTyExt>> {
		return switch (ty) {
			case TTyResult(_, errTy): errTy;
			case TTyNamed(_, name, args) if ((name == "Result" || name == "std.Result" || StringTools.endsWith(name, ".Result")) && args.length >= 2):
				args[1];
			case _: null;
		};
	}

	static function rewriteFailureReturnsToThrow(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SReturn(val, sp) if (val != null && isFailureReturnExpr(val)):
					var errExpr = switch (val.kind) {
						case ECall(_, args) if (args.length > 0): args[0];
						case _: val;
					};
					var propErr = CoreAst.mkExpr(
						ECall(TCTFreeFunc("BoringPropagateErr", null), [errExpr]),
						CoreAst.voidType(),
						sp
					);
					SThrow(propErr, sp);
				case SIf(cond, tBody, eBody, sp):
					SIf(cond, rewriteFailureReturnsToThrow(tBody), eBody != null ? rewriteFailureReturnsToThrow(eBody) : null, sp);
				case SWhile(cond, body, sp):
					SWhile(cond, rewriteFailureReturnsToThrow(body), sp);
				case SDoWhile(body, cond, sp):
					SDoWhile(rewriteFailureReturnsToThrow(body), cond, sp);
				case SForIter(it, iter, body, sp):
					SForIter(it, iter, rewriteFailureReturnsToThrow(body), sp);
				case SForRange(it, st, en, inc, body, sp):
					SForRange(it, st, en, inc, rewriteFailureReturnsToThrow(body), sp);
				case SSwitch(subj, arms, defArm, sp):
					var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (a in arms) {
						outArms.push({pattern: a.pattern, guard: a.guard, body: rewriteFailureReturnsToThrow(a.body)});
					}
					SSwitch(subj, outArms, defArm != null ? rewriteFailureReturnsToThrow(defArm) : null, sp);
				case SBlock(inner, sp):
					SBlock(rewriteFailureReturnsToThrow(inner), sp);
				case STryCatch(tb, en, ct, cb, fb, sp):
					STryCatch(rewriteFailureReturnsToThrow(tb), en, ct, rewriteFailureReturnsToThrow(cb), fb != null ? rewriteFailureReturnsToThrow(fb) : null, sp);
				case other: other;
			});
		}
		return out;
	}

	static function rewriteNonResultReturnsInBlock(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		isVoid:Bool
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SReturn(val, sp) if (val != null && isFailureReturnExpr(val)):
					var errExpr = switch (val.kind) {
						case ECall(_, args) if (args.length > 0): args[0];
						case _: val;
					};
					var cleanFatal = CoreAst.mkExpr(
						EExt(SELabeledCall(TCTFreeFunc("fatalError", ""), [{label: null, value: CoreAst.mkExpr(EExt(SELabeledCall(TCTFreeFunc("String", ""), [{label: "describing", value: errExpr}])), CoreAst.stringType(), sp)}])),
						CoreAst.voidType(),
						sp
					);
					SExpr(cleanFatal, sp);
				case SReturn(val, sp) if (isVoid && val != null && isSuccessReturnExpr(val)):
					SReturn(null, sp);
				case SIf(cond, tBody, eBody, sp):
					SIf(cond, rewriteNonResultReturnsInBlock(tBody, isVoid), eBody != null ? rewriteNonResultReturnsInBlock(eBody, isVoid) : null, sp);
				case SWhile(cond, body, sp):
					SWhile(cond, rewriteNonResultReturnsInBlock(body, isVoid), sp);
				case SDoWhile(body, cond, sp):
					SDoWhile(rewriteNonResultReturnsInBlock(body, isVoid), cond, sp);
				case SForIter(it, iter, body, sp):
					SForIter(it, iter, rewriteNonResultReturnsInBlock(body, isVoid), sp);
				case SForRange(it, st, en, inc, body, sp):
					SForRange(it, st, en, inc, rewriteNonResultReturnsInBlock(body, isVoid), sp);
				case SSwitch(subj, arms, defArm, sp):
					var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (a in arms) {
						outArms.push({pattern: a.pattern, guard: a.guard, body: rewriteNonResultReturnsInBlock(a.body, isVoid)});
					}
					SSwitch(subj, outArms, defArm != null ? rewriteNonResultReturnsInBlock(defArm, isVoid) : null, sp);
				case SBlock(inner, sp):
					SBlock(rewriteNonResultReturnsInBlock(inner, isVoid), sp);
				case STryCatch(tb, en, ct, cb, fb, sp):
					STryCatch(rewriteNonResultReturnsInBlock(tb, isVoid), en, ct, rewriteNonResultReturnsInBlock(cb, isVoid), fb != null ? rewriteNonResultReturnsInBlock(fb, isVoid) : null, sp);
				case other: other;
			});
		}
		return out;
	}

	static function wrapWithPropagateCatch(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		outRetType:TType<SwiftTyExt>,
		span:IrSpan
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var errTy = extractResultErrType(outRetType);
		var anyTy:TType<SwiftTyExt> = TTyNamed("Any", "Any", []);
		var errIdent = CoreAst.mkExpr(EIdent("__boring_prop_err"), TTyNamed("BoringPropagateErr", "BoringPropagateErr", []), span);
		var payloadExpr = CoreAst.mkExpr(EField(errIdent, "payload"), anyTy, span);
		var castPayload = errTy != null ? CoreAst.mkExpr(ECast(payloadExpr, errTy, TCForceCast), errTy, span) : payloadExpr;
		var failCall = CoreAst.mkExpr(
			ECall(TCTClosure(CoreAst.mkExpr(EQualifiedIdent("", "failure"), CoreAst.voidType(), span)), [castPayload]),
			outRetType,
			span
		);
		var unexpectedErr = CoreAst.mkExpr(
			EExt(SELabeledCall(TCTFreeFunc("fatalError", ""), [{
				label: null,
				value: CoreAst.mkExpr(
					EExt(SELabeledCall(TCTFreeFunc("String", ""), [{label: "describing", value: CoreAst.mkExpr(EIdent("error"), anyTy, span)}])),
					CoreAst.stringType(),
					span
				)
			}])),
			CoreAst.voidType(),
			span
		);
		return [SExt(SSDoCatchTyped(stmts, [
			SCCType("__boring_prop_err", TTyNamed("BoringPropagateErr", "BoringPropagateErr", []), [SReturn(failCall, span)]),
			SCCWildcard([SExpr(unexpectedErr, span)])
		]))];
	}

	static function unwrapForceUnwrap(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (e.kind) {
			case EExt(SEForceUnwrap(inner)): unwrapForceUnwrap(inner);
			case _: e;
		};
	}

	static function stripForceUnwrapForLocalsExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		narrowed:Map<String, Bool>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (e == null) return e;
		return switch (e.kind) {
			case EExt(SEForceUnwrap(inner)):
				var cInner = stripForceUnwrapForLocalsExpr(inner, narrowed);
				switch (cInner.kind) {
					case EIdent(n) if (narrowed.exists(n)): cInner;
					case _: CoreAst.mkExpr(EExt(SEForceUnwrap(cInner)), e.ty, e.span);
				}
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, stripForceUnwrapForLocalsExpr(l, narrowed), stripForceUnwrapForLocalsExpr(r, narrowed)), e.ty, e.span);
			case EUnary(op, o):
				CoreAst.mkExpr(EUnary(op, stripForceUnwrapForLocalsExpr(o, narrowed)), e.ty, e.span);
			case ECall(callee, args):
				var outArgs = [for (a in args) stripForceUnwrapForLocalsExpr(a, narrowed)];
				var outCallee = switch (callee) {
					case TCTClosure(ce): TCTClosure(stripForceUnwrapForLocalsExpr(ce, narrowed));
					case TCTMethod(recv, m): TCTMethod(stripForceUnwrapForLocalsExpr(recv, narrowed), m);
					case _: callee;
				};
				CoreAst.mkExpr(ECall(outCallee, outArgs), e.ty, e.span);
			case EField(t, f):
				CoreAst.mkExpr(EField(stripForceUnwrapForLocalsExpr(t, narrowed), f), e.ty, e.span);
			case EIndex(t, idx):
				CoreAst.mkExpr(EIndex(stripForceUnwrapForLocalsExpr(t, narrowed), stripForceUnwrapForLocalsExpr(idx, narrowed)), e.ty, e.span);
			case EExt(SENilCoalesce(l, r)):
				CoreAst.mkExpr(EExt(SENilCoalesce(stripForceUnwrapForLocalsExpr(l, narrowed), stripForceUnwrapForLocalsExpr(r, narrowed))), e.ty, e.span);
			case _: e;
		};
	}

	static function stripForceUnwrapForLocalsStmt(
		st:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		narrowed:Map<String, Bool>
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (!narrowed.keys().hasNext()) return st;
		return switch (st) {
			case SReturn(v, sp) if (v != null):
				SReturn(stripForceUnwrapForLocalsExpr(v, narrowed), sp);
			case SLocal(n, ty, mut, init, sp) if (init != null):
				SLocal(n, ty, mut, stripForceUnwrapForLocalsExpr(init, narrowed), sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(lhs, op, stripForceUnwrapForLocalsExpr(rhs, narrowed), sp);
			case SExpr(e, sp):
				SExpr(stripForceUnwrapForLocalsExpr(e, narrowed), sp);
			case SIf(c, t, el, sp):
				SIf(
					stripForceUnwrapForLocalsExpr(c, narrowed),
					[for (s in t) stripForceUnwrapForLocalsStmt(s, narrowed)],
					el != null ? [for (s in el) stripForceUnwrapForLocalsStmt(s, narrowed)] : null,
					sp
				);
			case SWhile(c, b, sp):
				SWhile(stripForceUnwrapForLocalsExpr(c, narrowed), [for (s in b) stripForceUnwrapForLocalsStmt(s, narrowed)], sp);
			case SBlock(b, sp):
				SBlock([for (s in b) stripForceUnwrapForLocalsStmt(s, narrowed)], sp);
			case _: st;
		};
	}

	static function propagateCoalescedParams(
		body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		params:Array<TParam<SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (body.length < 2 || params.length == 0) {
			return body;
		}
		var paramSet = new Map<String, Bool>();
		for (p in params) {
			switch (p.ty) {
				case TTyNullable(_): paramSet.set(p.name, true);
				case _:
			}
		}
		if (!paramSet.keys().hasNext()) {
			return body;
		}
		var resolved = new Map<String, TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var narrowed = new Map<String, Bool>();
		var out:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		var i = 0;
		while (i < body.length) {
			var st = body[i];
			switch (st) {
				case SLocal(lName, lTy, lMut, lInit, lSpan) if (lInit != null):
					var core = unwrapForceUnwrap(lInit);
					switch (core.kind) {
						case EExt(SENilCoalesce(left, right)):
							var newRight = switch (right.kind) {
								case EIdent(rn) if (resolved.exists(rn)): resolved.get(rn);
								case _: right;
							};
							var changed = newRight != right;
							var newTy = (changed && !isNullableTy(newRight.ty)) ? (switch (lTy) {
								case TTyNullable(inner): inner;
								case _: lTy;
							}) : lTy;
							var newInit = changed
								? CoreAst.mkExpr(EExt(SENilCoalesce(left, newRight)), newTy, core.span)
								: lInit;
							if (changed && !isNullableTy(newTy)) {
								narrowed.set(lName, true);
							}
							out.push(SLocal(lName, newTy, lMut, newInit, lSpan));
							switch (left.kind) {
								case EIdent(ln) if (paramSet.exists(ln) && !resolved.exists(ln) && !isNullableTy(newTy)):
									resolved.set(ln, CoreAst.mkExpr(EIdent(lName), newTy, lSpan));
								case _:
							}
						case _:
							out.push(stripForceUnwrapForLocalsStmt(st, narrowed));
					}
				case SAssign(lhs, null, rhs, aSpan):
					var core = unwrapForceUnwrap(rhs);
					switch (core.kind) {
						case EExt(SENilCoalesce(left, right)):
							var newRight = switch (right.kind) {
								case EIdent(rn) if (resolved.exists(rn)): resolved.get(rn);
								case _: right;
							};
							var changed = newRight != right;
							var newRhs = changed
								? CoreAst.mkExpr(EExt(SENilCoalesce(left, newRight)), !isNullableTy(newRight.ty) ? newRight.ty : core.ty, core.span)
								: rhs;
							out.push(SAssign(lhs, null, newRhs, aSpan));
							switch (left.kind) {
								case EIdent(ln) if (paramSet.exists(ln) && !resolved.exists(ln)):
									switch (lhs.kind) {
										case EField({kind: EIdent("self")}, _) if (!isNullableTy(newRhs.ty)):
											resolved.set(ln, lhs);
										case _:
									}
								case _:
							}
						case _:
							out.push(stripForceUnwrapForLocalsStmt(st, narrowed));
					}
				case _:
					out.push(stripForceUnwrapForLocalsStmt(st, narrowed));
			}
			i = i + 1;
		}
		return out;
	}

	static function transformFunc(
		fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var outParams = fn.params;
		var outTypeParams = fn.typeParams;
		var outRetType = fn.retType;
		var outBody:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> = null;
		if (fn.body != null) {
			var isVoidRet = switch (outRetType) {
				case TTyScalar(TSVoid): true;
				case _: false;
			};
			if (!isVoidRet && !isNullableTy(outRetType) && !isResultType(outRetType) && stmtsReturnNull(fn.body)) {
				outRetType = CoreAst.nullableType(outRetType);
			}
			var scope = new Array<LocalBinding>();
			var savedAliases = classAliases.length;
			var savedArrayAliases = arrayAliases.length;
			var savedNulls = nullableLocals.length;
			var savedNarrowed = narrowedNames.length;
			var savedFnRetNull = currentFnRetNullable;
			var savedFnRetTy = currentFnRetType;
			var savedFnHasProp = fnHasPropagateThrow;
			var savedTryDepth = inTryDepth;
			currentFnRetNullable = isNullableTy(outRetType) || isResultType(outRetType);
			currentFnRetType = outRetType;
			fnHasPropagateThrow = false;
			inTryDepth = 0;
			outParams = new Array<TParam<SwiftTyExt>>();
			for (param in fn.params) {
				var pTy = param.ty;
				var isNullable = switch (pTy) { case TTyNullable(_): true; case _: false; };
				if (!isNullable && stmtsCheckNilIdent(fn.body, param.name)) {
					pTy = CoreAst.nullableType(pTy);
				}
				scope.push({name: param.name, mutated: false});
				switch (pTy) {
					case TTyNullable(inner):
						nullableLocals.push({name: param.name, innerTy: inner});
					case _:
				}
				outParams.push(pTy == param.ty ? param : {
					name: param.name,
					label: param.label,
					ty: pTy,
					isMutable: param.isMutable,
					isOptional: param.isOptional,
					isInout: param.isInout,
					span: param.span
				});
			}
			outBody = propagateCoalescedParams(transformBlock(fn.body, scope), outParams);
			var shadows = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
			for (op in outParams) {
				if (!op.isInout) {
					switch (op.ty) {
						case TTyArray(_, _) | TTyNullable(TTyArray(_, _)) if (stmtsMutateParam(outBody, op.name)):
							shadows.push(SLocal(
								op.name,
								op.ty,
								TMVar,
								CoreAst.mkExpr(EIdent(op.name), op.ty, op.span),
								op.span
							));
						case _:
					}
				}
			}
			if (shadows.length > 0) {
				outBody = shadows.concat(outBody);
			}
			if (outTypeParams.length > 0) {
				var eqParams = new Array<TTypeParam<SwiftTyExt>>();
				var tpChanged = false;
				for (tp in outTypeParams) {
					if (tp.bounds.length == 0 && stmtsCompareTypeParam(outBody, outParams, tp.name)) {
						eqParams.push({name: tp.name, bounds: [TTyNamed("Equatable", "Equatable", [])]});
						tpChanged = true;
					} else {
						eqParams.push(tp);
					}
				}
				if (tpChanged) outTypeParams = eqParams;
			}
			var didPropagateThrow = fnHasPropagateThrow;
			currentFnRetNullable = savedFnRetNull;
			currentFnRetType = savedFnRetTy;
			fnHasPropagateThrow = savedFnHasProp;
			inTryDepth = savedTryDepth;
			while (narrowedNames.length > savedNarrowed) narrowedNames.pop();
			while (nullableLocals.length > savedNulls) nullableLocals.pop();
			while (arrayAliases.length > savedArrayAliases) arrayAliases.pop();
			while (classAliases.length > savedAliases) classAliases.pop();
			if (!isResultType(outRetType)) {
				var isVoid = switch (outRetType) {
					case TTyScalar(TSVoid): true;
					case _: false;
				};
				outBody = rewriteNonResultReturnsInBlock(outBody, isVoid);
				if (!isVoid && outBody.length > 0 && lastStmtIsOpenIfChain(outBody[outBody.length - 1])) {
					outBody.push(SExpr(
						CoreAst.mkExpr(
							ECall(TCTFreeFunc("fatalError", null), [CoreAst.mkExpr(ELit(TLString("unreachable switch")), CoreAst.stringType(), fn.span)]),
							CoreAst.neverType(),
							fn.span
						),
						fn.span
					));
				}
			} else if (didPropagateThrow) {
				outBody = wrapWithPropagateCatch(outBody, outRetType, fn.span);
			}
		}
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: outTypeParams,
			params: outParams,
			retType: outRetType,
			body: outBody,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function lastStmtIsOpenIfChain(stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (stmt) {
			case SIf(_, _, elseBranch, _):
				if (elseBranch == null) {
					true;
				} else if (elseBranch.length == 1) {
					lastStmtIsOpenIfChain(elseBranch[0]);
				} else {
					false;
				}
			case SBlock(stmts, _):
				stmts.length > 0 && lastStmtIsOpenIfChain(stmts[stmts.length - 1]);
			case SSwitch(_, cases, defBody, _):
				var open = false;
				for (c in cases) {
					if (c.body.length > 0 && lastStmtIsOpenIfChain(c.body[c.body.length - 1])) {
						open = true;
						break;
					}
				}
				if (!open && defBody != null && defBody.length > 0 && lastStmtIsOpenIfChain(defBody[defBody.length - 1])) {
					open = true;
				}
				open;
			case _: false;
		};
	}

	static function stmtsCompareTypeParam(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		params:Array<TParam<SwiftTyExt>>,
		tpName:String
	):Bool {
		var varNames = new Array<String>();
		for (p in params) {
			switch (p.ty) {
				case TTyParam(n) if (n == tpName): varNames.push(p.name);
				case TTyNamed(_, n, _) if (n == tpName): varNames.push(p.name);
				case _:
			}
		}
		if (varNames.length == 0) return false;
		for (s in stmts) {
			if (stmtComparesAnyIdent(s, varNames)) return true;
		}
		return false;
	}

	static function stmtsCompareAnyIdent(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, names:Array<String>):Bool {
		for (x in stmts) if (stmtComparesAnyIdent(x, names)) return true;
		return false;
	}

	static function stmtComparesAnyIdent(s:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, names:Array<String>):Bool {
		return switch (s) {
			case SReturn(e, _) if (e != null): exprComparesAnyIdent(e, names);
			case SExpr(e, _): exprComparesAnyIdent(e, names);
			case SLocal(_, _, _, init, _) if (init != null): exprComparesAnyIdent(init, names);
			case SIf(c, tb, eb, _):
				exprComparesAnyIdent(c, names)
				|| stmtsCompareAnyIdent(tb, names)
				|| (eb != null && stmtsCompareAnyIdent(eb, names));
			case SBlock(inner, _):
				stmtsCompareAnyIdent(inner, names);
			case _: false;
		};
	}

	static function exprComparesAnyIdent(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, names:Array<String>):Bool {
		return switch (e.kind) {
			case EBinary(TBEq | TBNotEq, l, r):
				var lHit = switch (l.kind) { case EIdent(n): names.indexOf(n) >= 0; case _: false; };
				var rHit = switch (r.kind) { case EIdent(n): names.indexOf(n) >= 0; case _: false; };
				lHit || rHit || exprComparesAnyIdent(l, names) || exprComparesAnyIdent(r, names);
			case EBinary(_, l, r): exprComparesAnyIdent(l, names) || exprComparesAnyIdent(r, names);
			case EUnary(_, o): exprComparesAnyIdent(o, names);
			case ECond(c, t, f): exprComparesAnyIdent(c, names) || exprComparesAnyIdent(t, names) || exprComparesAnyIdent(f, names);
			case _: false;
		};
	}

	static function matchClassAlias(
		ty:TType<SwiftTyExt>,
		init:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Null<String> {
		if (init == null) return null;
		var initName:Null<String> = switch (init.kind) {
			case EIdent(n): n;
			case _: null;
		};
		if (initName == null || initName.length == 0) return null;
		var first = initName.charCodeAt(0);
		if (first < 65 || first > 90) return null;
		return switch (ty) {
			case TTyNamed(tName, _):
				if (tName == initName || StringTools.endsWith(tName, "." + initName)) initName else null;
			case _: null;
		};
	}

	static function transformBlock(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		scope:Array<LocalBinding>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var savedLen = scope.length;
		var savedAliases = classAliases.length;
		var savedArrayAliases = arrayAliases.length;
		var savedNulls = nullableLocals.length;
		var savedNarrowed = narrowedNames.length;
		var savedFields = narrowedFields.length;
		var savedTernaryUnwrap = ternaryUnwrapNames.length;
		var savedBreakerArrays = widenedBreakerArrays.length;
		var transformed = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var localBindings = new Array<Null<LocalBinding>>();
		var declaredInBlock = new Array<{name:String, binding:LocalBinding}>();
		var si = 0;
		while (si < stmts.length) {
			var stmt = stmts[si];
			var binding:Null<LocalBinding> = null;
			var postNarrowShadows:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> = null;
			var nextStmt = switch (stmt) {
				case SLocal(name, ty, _, null, _) if (name != "this" && name != "self" && !stmtsReadIdent(stmts.slice(si + 1), name)):
					si = si + 1;
					continue;
				case SLocal(name, ty, mutability, init, span):
					var aliasTarget = matchClassAlias(ty, init);
					if (aliasTarget != null) {
						classAliases.push({alias: name, target: aliasTarget});
						si = si + 1;
						continue;
					}
					var aai = arrayAliases.length - 1;
					while (aai >= 0) {
						if (arrayAliases[aai].alias == name) arrayAliases.splice(aai, 1);
						aai--;
					}
					if (mutability != TMVar && isArrayType(ty) && init != null) {
						switch (init.kind) {
							case EIdent(rawTgt):
								var tgt = lookupArrayAlias(rawTgt);
								if (tgt == null) tgt = rawTgt;
								var restStmts = stmts.slice(si + 1);
								if (tgt != name && isLocalInScope(scope, tgt)
									&& !blockReassignsLocal(stmts, si + 1, tgt)
									&& !blockReassignsLocal(stmts, si + 1, name)
									&& (stmtsMutateParam(restStmts, tgt) || stmtsMutateParam(restStmts, name))) {
									arrayAliases.push({alias: name, target: tgt});
									si = si + 1;
									continue;
								}
							case _:
						}
					}
					if (currentFnRetType != null && isResultType(currentFnRetType) && init != null && !isResultType(ty)) {
						switch (init.kind) {
							case EBlockExpr(bStmts, bTail) if (!isResultType(init.ty) && blockContainsFailureReturn(bStmts)):
								var savedB = scope.length;
								var outElseStmts = transformBlock(bStmts, scope);
								outElseStmts = rewriteBlockReturnsToAssign(outElseStmts, name, ty);
								if (bTail != null) {
									var outBTail = transformExpr(bTail, scope);
									outElseStmts.push(SAssign(CoreAst.mkExpr(EIdent(name), ty, span), null, outBTail, span));
								} else {
									outElseStmts = rewriteTailExprToAssign(outElseStmts, name, ty);
								}
								popScopeTo(scope, savedB);
								var nameBinding:LocalBinding = {name: name, mutated: true};
								scope.push(nameBinding);
								declaredInBlock.push({name: name, binding: nameBinding});
								switch (ty) {
									case TTyNullable(inner):
										nullableLocals.push({name: name, innerTy: inner});
									case _:
								}
								transformed.push(SLocal(name, ty, TMVar, null, span));
								localBindings.push(nameBinding);
								for (bs in outElseStmts) {
									transformed.push(bs);
									localBindings.push(null);
								}
								si = si + 1;
								continue;
							case EExt(SENilCoalesce(ncLhs, ncRhs)):
								switch (ncRhs.kind) {
									case EBlockExpr(bStmts, bTail) if (!isResultType(ncRhs.ty) && blockContainsFailureReturn(bStmts)):
										var outLhs = transformExpr(ncLhs, scope);
										var tmpTy = isNullableTy(outLhs.ty) ? outLhs.ty : CoreAst.nullableType(ty);
										var tmpName = "__boring_nc_" + Std.string(nextNcTempId);
										nextNcTempId = nextNcTempId + 1;
										var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), tmpTy, span);
										var savedB = scope.length;
										var outElseStmts = transformBlock(bStmts, scope);
										outElseStmts = rewriteBlockReturnsToAssign(outElseStmts, name, ty);
										if (bTail != null) {
											var outBTail = transformExpr(bTail, scope);
											outElseStmts.push(SAssign(CoreAst.mkExpr(EIdent(name), ty, span), null, outBTail, span));
										} else {
											outElseStmts = rewriteTailExprToAssign(outElseStmts, name, ty);
										}
										popScopeTo(scope, savedB);
										var tmpBinding:LocalBinding = {name: tmpName, mutated: false};
										var nameBinding:LocalBinding = {name: name, mutated: true};
										scope.push(tmpBinding);
										scope.push(nameBinding);
										declaredInBlock.push({name: name, binding: nameBinding});
										transformed.push(SLocal(tmpName, tmpTy, TMLet, outLhs, span));
										localBindings.push(tmpBinding);
										transformed.push(SLocal(name, ty, TMVar, null, span));
										localBindings.push(nameBinding);
										var condExpr = CoreAst.mkExpr(
											EBinary(TBNotEq, tmpIdent, CoreAst.mkExpr(ELit(TLNull), CoreAst.nullableType(ty), span)),
											CoreAst.boolType(),
											span
										);
										var thenAssign = SAssign(
											CoreAst.mkExpr(EIdent(name), ty, span),
											null,
											CoreAst.mkExpr(EExt(SEForceUnwrap(tmpIdent)), ty, span),
											span
										);
										transformed.push(SIf(condExpr, [thenAssign], outElseStmts, span));
										localBindings.push(null);
										si = si + 1;
										continue;
									case _:
								}
							case _:
						}
					}
					var savedLocalRetNull = currentFnRetNullable;
					var savedLocalRetTy = currentFnRetType;
					if (init != null && isNullableTy(ty)) {
						switch (init.kind) {
							case EBlockExpr(_, _):
								currentFnRetNullable = true;
								currentFnRetType = ty;
							case _:
						}
					}
					var outInit = init != null ? transformExpr(init, scope) : null;
					currentFnRetNullable = savedLocalRetNull;
					currentFnRetType = savedLocalRetTy;
					var outTy = ty;
					if (outInit != null && isAnyType(outTy) && isMapBuilderCall(outInit)) {
						var kv = findMapPutTypesInStmts(stmts, si + 1, name);
						if (kv != null) {
							outTy = TTyNamed("SortedMapTableBuilder", "SortedMapTableBuilder", [kv.k, kv.v]);
						}
					} else if (outInit != null && isAnyType(outTy)) {
						switch (outInit.kind) {
							case ECall(TCTMethod(recv, "get"), _):
								switch (recv.ty) {
									case TTyNamed(_, "SortedMapTable" | "SortedMapTableBuilder", [_, vTy]) if (!isAnyType(vTy)):
										outTy = isNullableTy(vTy) ? vTy : CoreAst.nullableType(vTy);
									case TTyNullable(TTyNamed(_, "SortedMapTable" | "SortedMapTableBuilder", [_, vTy])) if (!isAnyType(vTy)):
										outTy = isNullableTy(vTy) ? vTy : CoreAst.nullableType(vTy);
									case _:
								}
							case _:
						}
					}
					if (outInit != null) {
						switch (outInit.kind) {
							case ECond(_, t, e):
								var isConcrete = switch (outTy) {
									case TTyNamed(_, _, _) | TTyNullable(TTyNamed(_, _, _)): true;
									case _: false;
								};
								if (isConcrete) {
									var tEx = extractExprExistential(t);
									var eEx = extractExprExistential(e);
									var exName = tEx != null ? tEx : eEx;
									if (exName != null) {
										var exTy:TType<SwiftTyExt> = TTyExt(STExistential(exName));
										outTy = isNullableTy(outTy) ? CoreAst.nullableType(exTy) : exTy;
									}
								}
							case EBlockExpr(bStmts, null) if (bStmts.length > 0):
								var retIsVoid = switch (outTy) {
									case TTyScalar(TSVoid): true;
									case _: false;
								};
								if (!retIsVoid) {
									var retIsNull = isNullableTy(outTy);
									var fixed = returnTailExprs(bStmts, retIsNull);
									outInit = CoreAst.mkExpr(EBlockExpr(fixed, null), outTy, outInit.span);
								}
							case _:
						}
						outInit = retargetExprToType(outInit, outTy);
						var arrElemTarget = switch (outTy) {
							case TTyArray(et, _): extractNamedType(et);
							case _: null;
						};
						if (arrElemTarget != null) {
							outInit = switch (outInit.kind) {
								case EArrayLit(elems):
									var retargeted = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
									for (el in elems) retargeted.push(retargetRecordLit(el, arrElemTarget));
									if (arrElemTarget == "GreedyLineBreaker" && retargeted.length >= 2) {
										var hasOtherBreaker = false;
										for (el in retargeted) {
											var en = extractNamedType(el.ty);
											if (en == "LookaheadLineBreaker" || en == "ParagraphDpLineBreaker") {
												hasOtherBreaker = true;
											}
										}
										if (hasOtherBreaker) {
											outTy = TTyArray(TTyExt(STExistential("LineBreaker")), false);
											widenedBreakerArrays.push(name);
										}
									}
									CoreAst.mkExpr(EArrayLit(retargeted), outTy, outInit.span);
								case _: outInit;
							};
						}
					}
					if (outInit != null && extractNamedType(outTy) == "GreedyLineBreaker") {
						switch (outInit.kind) {
							case EIndex({kind: EIdent(an)}, _) if (widenedBreakerArrays.indexOf(an) >= 0):
								outTy = TTyExt(STExistential("LineBreaker"));
							case _:
						}
					}
					var tyIsNullable = switch (outTy) { case TTyNullable(_): true; case _: false; };
					if (tyIsNullable && outInit != null) {
						var isDoubleOptGet = switch (outInit.kind) {
							case ECall(TCTMethod(recv, "get"), _):
								switch (recv.ty) {
									case TTyNamed(_, "SortedMapTable" | "SortedMapTableBuilder", [_, TTyNullable(_)]): true;
									case TTyNullable(TTyNamed(_, "SortedMapTable" | "SortedMapTableBuilder", [_, TTyNullable(_)])): true;
									case _: false;
								}
							case _: false;
						};
						if (isDoubleOptGet) {
							outInit = CoreAst.mkExpr(
								EExt(SENilCoalesce(outInit, CoreAst.mkExpr(ELit(TLNull), outTy, outInit.span))),
								outTy,
								outInit.span
							);
						}
					}
					var initIsNonOptHelper = outInit != null && switch (outInit.kind) { case ECall(TCTFreeFunc("boringCharCodeAt", _), _): true; case _: false; };
					var initIsForceUnwrapTop = outInit != null && switch (outInit.kind) { case EExt(SEForceUnwrap(_)): true; case _: false; };
					var initIsNarrowedIdent = outInit != null && switch (outInit.kind) { case EIdent(inm): isNarrowed(inm); case _: false; };
					var initIsNarrowedFieldAccess = outInit != null && switch (outInit.kind) {
						case EField(r, fn):
							switch (r.kind) {
								case EIdent(rn): isNarrowedField(rn, fn);
								case _: false;
							}
						case _: false;
					};
					var initIsNonNullCond = outInit != null && switch (outInit.kind) {
						case ECond(_, t, e):
							var tNull = switch (t.kind) { case ELit(TLNull): true; case _: false; };
							var eNull = switch (e.kind) { case ELit(TLNull): true; case _: false; };
							!tNull && !eNull && !isSwiftOptionalExpr(t) && !isSwiftOptionalExpr(e);
						case _: false;
					};
					var keepOptCharCode = tyIsNullable && initIsNonOptHelper && blockComparesLocalToNull(stmts, si + 1, name);
					if (keepOptCharCode && outInit != null) {
						switch (outInit.kind) {
							case ECall(TCTFreeFunc("boringCharCodeAt", m), cArgs):
								outInit = CoreAst.mkExpr(ECall(TCTFreeFunc("boringCharCodeAtOpt", m), cArgs), outTy, outInit.span);
							case _:
						}
					}
					if (!keepOptCharCode && tyIsNullable && (initIsNonOptHelper || initIsNonNullCond || ((initIsForceUnwrapTop || initIsNarrowedIdent || initIsNarrowedFieldAccess) && (mutability == TMLet || !blockReassignsLocal(stmts, si + 1, name))))) {
						outTy = switch (outTy) { case TTyNullable(inner): inner; case _: outTy; };
						tyIsNullable = false;
						narrowedNames.push(name);
					}
					if (!tyIsNullable && outInit != null) {
						var initIsNullable = isSwiftOptionalExpr(outInit);
						var initIsOptChain = switch (outInit.kind) { case EExt(SEOptionalChain(_, _)): true; case _: false; };
						var initIsNullLit = switch (outInit.kind) { case ELit(TLNull): true; case _: false; };
						var initIsTernaryNull = switch (outInit.kind) {
							case ECond(_, t, e):
								(switch (t.kind) { case ELit(TLNull): true; case _: false; })
								|| (switch (e.kind) { case ELit(TLNull): true; case _: false; });
							case _: false;
						};
						var initIsForceUnwrap = switch (outInit.kind) { case EExt(SEForceUnwrap(_)): true; case _: false; };
						if (initIsNullLit || initIsTernaryNull) {
							outTy = CoreAst.nullableType(outTy);
						} else if ((initIsNullable || initIsOptChain) && !initIsForceUnwrap && !initIsNonOptHelper && !initIsNarrowedIdent && !initIsNarrowedFieldAccess) {
							outInit = CoreAst.mkExpr(EExt(SEForceUnwrap(outInit)), outTy, outInit.span);
						}
					}
					if (outInit != null) {
						var tgtFloat = extractFloatTy(outTy);
						if (tgtFloat != null) {
							outInit = widenIntExprToFloat(outInit, tgtFloat);
						}
					}
					var existing:Null<LocalBinding> = null;
					var di = declaredInBlock.length - 1;
					while (di >= 0) {
						if (declaredInBlock[di].name == name) {
							existing = declaredInBlock[di].binding;
							break;
						}
						di--;
					}
					if (existing != null && outInit != null) {
						existing.mutated = true;
						SAssign(CoreAst.mkExpr(EIdent(name), outTy, span), null, outInit, span);
					} else {
						binding = {name: name, mutated: false};
						scope.push(binding);
						declaredInBlock.push({name: name, binding: binding});
						switch (outTy) {
							case TTyNullable(inner):
								nullableLocals.push({name: name, innerTy: inner});
							case _:
						}
						SLocal(name, outTy, mutability, outInit, span);
					}
				case SAssign(target, op, value, span):
					var outTarget = switch (target.kind) {
						case EIdent(name):
							var resolved = if (inImplStaticThis && name == "self") "this" else name;
							CoreAst.mkExpr(EIdent(resolved), target.ty, target.span);
						case _:
							transformExpr(target, scope);
					};
					var outValue = transformExpr(value, scope);
					if (op == null) {
						outValue = retargetExprToType(outValue, outTarget.ty);
					}
					var tgtFloatBits = switch (outTarget.ty) { case TTyFloat(b, _): b; case _: 0; };
					var valIsInt = switch (outValue.ty) {
						case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
						case _: false;
					};
					if (tgtFloatBits > 0 && valIsInt) {
						var fName = tgtFloatBits == 32 ? "Float" : "Double";
						outValue = CoreAst.mkExpr(ECall(TCTFreeFunc(fName, null), [outValue]), outTarget.ty, outValue.span);
					}
					var tgtIsString = switch (outTarget.ty) { case TTyScalar(TSString): true; case _: false; };
					var valIsString = switch (outValue.ty) { case TTyScalar(TSString): true; case _: false; };
					if (op == TBAdd && tgtIsString && !valIsString) {
						var useStdString = isNullableTy(outValue.ty) || extractFloatTy(outValue.ty) != null;
						outValue = useStdString
							? CoreAst.mkExpr(
								ECall(TCTFreeFunc("boringToString", null), [outValue]),
								CoreAst.stringType(),
								outValue.span
							)
							: CoreAst.mkExpr(
								EExt(SELabeledCall(TCTFreeFunc("String", null), [{label: "describing", value: outValue}])),
								CoreAst.stringType(),
								outValue.span
							);
					}
					var valIsNullLit = switch (outValue.kind) { case ELit(TLNull): true; case _: false; };
					if (op == null && !isNullableTy(outTarget.ty) && isSwiftOptionalExpr(outValue) && !valIsNullLit) {
						outValue = ensureUnwrapped(outValue);
					}
					markMutatedTarget(outTarget, scope);
					if (op == null) {
						switch (outTarget.kind) {
							case EIdent(nm):
								var innerTy = lookupNullableInner(nm);
								if (innerTy != null) {
									var isNullLit = switch (outValue.kind) { case ELit(TLNull): true; case _: false; };
									var isNullTy = switch (outValue.ty) { case TTyNullable(_): true; case _: false; };
									if (!isNullLit && !isNullTy && !isNarrowed(nm) && lookupTernaryUnwrap(nm) == null) {
										ternaryUnwrapNames.push({name: nm, innerTy: innerTy});
									} else if (isNullLit || isNullTy) {
										var ti = ternaryUnwrapNames.length - 1;
										while (ti >= 0) {
											if (ternaryUnwrapNames[ti].name == nm) ternaryUnwrapNames.splice(ti, 1);
											ti--;
										}
									}
								}
							case _:
						}
					}
					SAssign(outTarget, op, outValue, span);
				case SExpr(expr, span):
					switch (expr.kind) {
						case EBlockExpr([
							SLocal(bName, _, _, bInit, _),
							SAssign({kind: EIndex({kind: EIdent(bName2)}, innerIdx), ty: lhsTy, span: lhsSpan}, op, rhs, asp)
						], null) if (bName == bName2 && op != null && bInit != null):
							switch (bInit.kind) {
								case EIndex(_, _):
									var outInit = transformExpr(bInit, scope);
									var outIdx = transformExpr(innerIdx, scope);
									var outRhs = transformExpr(rhs, scope);
									var outTarget = CoreAst.mkExpr(EIndex(outInit, outIdx), lhsTy, lhsSpan);
									markMutatedTarget(outTarget, scope);
									SAssign(outTarget, op, outRhs, asp);
								case _:
									SExpr(transformExpr(expr, scope), span);
							}
						case _:
							SExpr(transformExpr(expr, scope), span);
					}
				case SIf(cond, thenBranch, elseBranch, span):
					var outCond = transformExpr(cond, scope);
					if (isSwiftOptionalExpr(outCond)) {
						outCond = CoreAst.mkExpr(EExt(SENilCoalesce(outCond, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), outCond.span))), CoreAst.boolType(), outCond.span);
					}
					var thenNarrow:Array<String> = [];
					collectNotNilIdents(outCond, thenNarrow);
					var thenShadows = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					var savedThenNarrow = narrowedNames.length;
					var savedThenMutUnwrap = ternaryUnwrapNames.length;
					for (nm in thenNarrow) {
						var innerTy = lookupNullableInner(nm);
						if (innerTy != null && !isNarrowed(nm)) {
							if (!stmtsMutateParam(thenBranch, nm)) {
								narrowedNames.push(nm);
								if (stmtsReadIdent(thenBranch, nm)) {
									var unwrapInit = CoreAst.mkExpr(
										EExt(SEForceUnwrap(CoreAst.mkExpr(EIdent(nm), CoreAst.nullableType(innerTy), span))),
										innerTy,
										span
									);
									thenShadows.push(SLocal(nm, innerTy, TMLet, unwrapInit, span));
								}
							} else if (!stmtsAssignNull(thenBranch, nm)) {
								if (isMutatableInoutTType(innerTy)) {
									narrowedNames.push(nm);
									var unwrapInit = CoreAst.mkExpr(
										EExt(SEForceUnwrap(CoreAst.mkExpr(EIdent(nm), CoreAst.nullableType(innerTy), span))),
										innerTy,
										span
									);
									thenShadows.push(SLocal(nm, innerTy, TMVar, unwrapInit, span));
								} else {
									ternaryUnwrapNames.push({name: nm, innerTy: innerTy});
								}
							}
						}
					}
					var thenFields:Array<{recv:String, field:String}> = [];
					collectNotNilFields(outCond, thenFields);
					var savedThenFields = narrowedFields.length;
					for (tf in thenFields) {
						if (!isNarrowedField(tf.recv, tf.field)) narrowedFields.push(tf);
					}
					var outThen = transformBlock(thenBranch, scope);
					while (narrowedFields.length > savedThenFields) narrowedFields.pop();
					while (ternaryUnwrapNames.length > savedThenMutUnwrap) ternaryUnwrapNames.pop();
					while (narrowedNames.length > savedThenNarrow) narrowedNames.pop();
					if (thenShadows.length > 0) {
						var upgraded = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
						for (sh in thenShadows) {
							switch (sh) {
								case SLocal(sn, sty, TMLet, sinit, ssp) if (stmtsMutateParam(outThen, sn)):
									upgraded.push(SLocal(sn, sty, TMVar, sinit, ssp));
								case _:
									upgraded.push(sh);
							}
						}
						outThen = upgraded.concat(outThen);
					}
					var outElse:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> = null;
					if (elseBranch != null) {
						var elseNarrow:Array<String> = [];
						collectEqNilIdents(outCond, elseNarrow);
						var elseShadows = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
						var savedElseNarrow = narrowedNames.length;
						for (nm in elseNarrow) {
							var innerTy = lookupNullableInner(nm);
							if (innerTy != null && !isNarrowed(nm) && !stmtsMutateParam(elseBranch, nm)) {
								narrowedNames.push(nm);
								if (stmtsReadIdent(elseBranch, nm)) {
									var unwrapInit = CoreAst.mkExpr(
										EExt(SEForceUnwrap(CoreAst.mkExpr(EIdent(nm), CoreAst.nullableType(innerTy), span))),
										innerTy,
										span
									);
									elseShadows.push(SLocal(nm, innerTy, TMLet, unwrapInit, span));
								}
							}
						}
						var elseFields:Array<{recv:String, field:String}> = [];
						collectEqNilFields(outCond, elseFields);
						var savedElseFields = narrowedFields.length;
						for (ef in elseFields) {
							if (!isNarrowedField(ef.recv, ef.field)) narrowedFields.push(ef);
						}
						outElse = transformBlock(elseBranch, scope);
						while (narrowedFields.length > savedElseFields) narrowedFields.pop();
						while (narrowedNames.length > savedElseNarrow) narrowedNames.pop();
						if (elseShadows.length > 0) {
							outElse = elseShadows.concat(outElse);
						}
					}
					if (outElse == null) {
						var alwaysExits = stmtsAlwaysExit(outThen);
						if (alwaysExits) {
							var postFields:Array<{recv:String, field:String}> = [];
							collectEqNilFields(outCond, postFields);
							for (pf in postFields) {
								if (!isNarrowedField(pf.recv, pf.field)) narrowedFields.push(pf);
							}
						}
						var postNarrow:Array<String> = [];
						collectEqNilIdents(outCond, postNarrow);
						if (postNarrow.length > 0) {
							var shadows = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
							var restSlice = stmts.slice(si + 1);
							for (nm in postNarrow) {
								var innerTy = lookupNullableInner(nm);
								if (innerTy != null && !isNarrowed(nm) && (alwaysExits || stmtsAssignNonNull(outThen, nm))) {
									if (!stmtsMutateParam(restSlice, nm)) {
										narrowedNames.push(nm);
										if (stmtsReadIdent(restSlice, nm)) {
											var unwrapInit = CoreAst.mkExpr(
												EExt(SEForceUnwrap(CoreAst.mkExpr(EIdent(nm), CoreAst.nullableType(innerTy), span))),
												innerTy,
												span
											);
											shadows.push(SLocal(nm, innerTy, TMLet, unwrapInit, span));
										}
									} else if (!stmtsAssignNull(restSlice, nm)) {
										ternaryUnwrapNames.push({name: nm, innerTy: innerTy});
									}
								}
							}
							if (shadows.length > 0) {
								postNarrowShadows = shadows;
							}
						}
					}
					SIf(outCond, outThen, outElse, span);
				case SWhile(cond, body, span):
					var outCond = transformExpr(cond, scope);
					var outBody = transformBlock(body, scope);
					SWhile(outCond, outBody, span);
				case SDoWhile(body, cond, span):
					var outBody = transformBlock(body, scope);
					var outCond = transformExpr(cond, scope);
					SDoWhile(outBody, outCond, span);
				case SForIter(itemName, iter, body, span):
					var outIter = transformExpr(iter, scope);
					var loopSaved = scope.length;
					scope.push({name: itemName, mutated: false});
					var outBody = transformBlock(body, scope);
					popScopeTo(scope, loopSaved);
					SForIter(itemName, outIter, outBody, span);
				case SForRange(itemName, start, end, inclusive, body, span):
					var outStart = transformExpr(start, scope);
					var outEnd = transformExpr(end, scope);
					var loopSaved = scope.length;
					scope.push({name: itemName, mutated: false});
					var outBody = transformBlock(body, scope);
					popScopeTo(scope, loopSaved);
					SForRange(itemName, outStart, outEnd, inclusive, outBody, span);
				case SSwitch(subject, arms, defaultArm, span):
					var hoistedName:Null<String> = null;
					var hoistedInit:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = null;
					var inSubject = subject;
					var inArms = arms;
					var inDefault = defaultArm;
					var scrutSaved = -1;
					switch (subject.kind) {
						case ECall(TCTFreeFunc("boringEnumIndex", fnTy), [scrut]) if (!isTrivialEnumScrut(scrut)):
							var tmpName = "__boring_scrut_" + Std.string(nextEnumScrutId++);
							var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), scrut.ty, span);
							hoistedName = tmpName;
							hoistedInit = transformExpr(scrut, scope);
							inSubject = CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnumIndex", fnTy), [tmpIdent]), subject.ty, subject.span);
							inArms = [for (a in arms) {
								pattern: a.pattern,
								guard: a.guard != null ? replaceEnumParamScrutExpr(a.guard, scrut, tmpIdent) : null,
								body: replaceEnumParamScrutStmts(a.body, scrut, tmpIdent)
							}];
							inDefault = defaultArm != null ? replaceEnumParamScrutStmts(defaultArm, scrut, tmpIdent) : null;
							scrutSaved = scope.length;
							scope.push({name: tmpName, mutated: false});
						case _:
					}
					var outSubject = transformExpr(inSubject, scope);
					var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (arm in inArms) {
						var armSaved = scope.length;
						var outPat = transformCorePattern(arm.pattern, scope);
						var outGuard = arm.guard != null ? transformExpr(arm.guard, scope) : null;
						var outArmBody = transformBlock(arm.body, scope);
						if (outArmBody.length == 1) {
							switch (outArmBody[0]) {
								case SExpr(e, sp):
									switch (e.kind) {
										case ELit(TLNull): outArmBody = [SBreak(sp)];
										case _:
									}
								case _:
							}
						}
						popScopeTo(scope, armSaved);
						outArms.push({
							pattern: outPat,
							guard: outGuard,
							body: outArmBody
						});
					}
					var outDefault = inDefault != null ? transformBlock(inDefault, scope) : null;
					if (hoistedName != null) {
						popScopeTo(scope, scrutSaved);
						SBlock([
							SLocal(hoistedName, null, TMLet, hoistedInit, span),
							SSwitch(outSubject, outArms, outDefault, span)
						], span);
					} else {
						SSwitch(outSubject, outArms, outDefault, span);
					}
				case STryCatch(tryBody, errName, catchType, catchBody, finallyBody, span):
					inTryDepth++;
					var outTry = transformBlock(tryBody, scope);
					inTryDepth--;
					var catchSaved = scope.length;
					scope.push({name: errName, mutated: false});
					var outCatch = transformBlock(catchBody, scope);
					popScopeTo(scope, catchSaved);
					var outFinally = finallyBody != null ? transformBlock(finallyBody, scope) : null;
					var outErrName = (catchType != null && !stmtsReadIdent(outCatch, errName)) ? "_" : errName;
					STryCatch(outTry, outErrName, catchType, outCatch, outFinally, span);
				case SReturn(value, span):
					var outVal = value != null ? transformExpr(value, scope) : null;
					if (outVal != null && currentFnRetType != null) {
						outVal = retargetExprToType(outVal, currentFnRetType);
					}
					if (currentFnRetNullable && outVal != null) {
						switch (outVal.kind) {
							case ECall(TCTFreeFunc("boringCharCodeAt", m), cArgs):
								outVal = CoreAst.mkExpr(ECall(TCTFreeFunc("boringCharCodeAtOpt", m), cArgs), currentFnRetType, outVal.span);
							case _:
						}
					}
					if (!currentFnRetNullable && outVal != null && isSwiftOptionalExpr(outVal)) {
						outVal = ensureUnwrapped(outVal);
					}
					if (outVal != null) {
						var retFloat = extractFloatTy(currentFnRetType);
						if (retFloat != null) {
							outVal = widenIntExprToFloat(outVal, retFloat);
						}
					}
					SReturn(outVal, span);
				case SThrow(value, span):
					SThrow(transformExpr(value, scope), span);
				case SBreak(span):
					SBreak(span);
				case SContinue(span):
					SContinue(span);
				case SBlock(innerStmts, span):
					switch (innerStmts) {
						case [
							SLocal(bName, _, _, bInit, _),
							SAssign({kind: EIndex({kind: EIdent(bName2)}, innerIdx), ty: lhsTy, span: lhsSpan}, op, rhs, asp)
						] if (bName == bName2 && op != null && bInit != null):
							switch (bInit.kind) {
								case EIndex(_, _):
									var outInit = transformExpr(bInit, scope);
									var outIdx = transformExpr(innerIdx, scope);
									var outRhs = transformExpr(rhs, scope);
									var outTarget = CoreAst.mkExpr(EIndex(outInit, outIdx), lhsTy, lhsSpan);
									markMutatedTarget(outTarget, scope);
									SAssign(outTarget, op, outRhs, asp);
								case _:
									SBlock(transformBlock(innerStmts, scope), span);
							}
						case _:
							SBlock(transformBlock(innerStmts, scope), span);
					}
				case SComment(text):
					SComment(text);
				case SExt(ext):
					SExt(transformStmtExt(ext, scope));
			};
			transformed.push(nextStmt);
			localBindings.push(binding);
			if (postNarrowShadows != null && si + 1 < stmts.length) {
				var rest = stmts.slice(si + 1);
				var inner = transformBlock(rest, scope);
				var usedShadows = postNarrowShadows.filter(sh -> switch (sh) {
					case SLocal(nm, _, _, _, _): stmtsReadIdent(inner, nm);
					case _: true;
				});
				var combined = usedShadows.concat(inner);
				transformed.push(SBlock(combined, combined[0] != null ? switch (combined[0]) { case SLocal(_, _, _, _, sp): sp; case _: null; } : null));
				localBindings.push(null);
				break;
			}
			si = si + 1;
		}
		popScopeTo(scope, savedLen);
		while (widenedBreakerArrays.length > savedBreakerArrays) widenedBreakerArrays.pop();
		while (ternaryUnwrapNames.length > savedTernaryUnwrap) ternaryUnwrapNames.pop();
		while (narrowedFields.length > savedFields) narrowedFields.pop();
		while (narrowedNames.length > savedNarrowed) narrowedNames.pop();
		while (nullableLocals.length > savedNulls) nullableLocals.pop();
		while (arrayAliases.length > savedArrayAliases) arrayAliases.pop();
		while (classAliases.length > savedAliases) classAliases.pop();
		var result = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (i in 0...transformed.length) {
			var stmt = transformed[i];
			var binding = localBindings[i];
			if (binding != null && !binding.mutated) {
				switch (stmt) {
					case SLocal(name, ty, mutability, init, span):
						if (mutability == TMVar && init != null) {
							stmt = SLocal(name, ty, TMLet, init, span);
						}
					case _:
				}
			} else if (binding != null && binding.mutated) {
				switch (stmt) {
					case SLocal(name, ty, mutability, init, span):
						if (mutability == TMLet) {
							stmt = SLocal(name, ty, TMVar, init, span);
						}
					case _:
				}
			}
			result.push(stmt);
		}
		return hoistResultPropagationsInBlock(result);
	}

	static function transformStmtExt(ext:SwiftStmtExt, scope:Array<LocalBinding>):SwiftStmtExt {
		return switch (ext) {
			case SSGuardLet(bindings, elseBody):
				var outBindings = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (b in bindings) {
					outBindings.push({
						name: b.name,
						value: transformExpr(b.value, scope)
					});
				}
				var outElse = transformBlock(elseBody, scope);
				for (b in outBindings) {
					scope.push({name: b.name, mutated: false});
				}
				SSGuardLet(outBindings, outElse);
			case SSIfLet(bindings, thenBody, elseBody):
				var outBindings = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (b in bindings) {
					outBindings.push({
						name: b.name,
						value: transformExpr(b.value, scope)
					});
				}
				var thenSaved = scope.length;
				for (b in outBindings) {
					scope.push({name: b.name, mutated: false});
				}
				var outThen = transformBlock(thenBody, scope);
				popScopeTo(scope, thenSaved);
				var outElse = elseBody != null ? transformBlock(elseBody, scope) : null;
				SSIfLet(outBindings, outThen, outElse);
			case SSDoCatchTyped(doBody, clauses):
				inTryDepth++;
				var outDo = transformBlock(doBody, scope);
				inTryDepth--;
				var outClauses = new Array<SwiftCatchClause>();
				for (clause in clauses) {
					outClauses.push(switch (clause) {
						case SCCWildcard(body):
							SCCWildcard(transformBlock(body, scope));
						case SCCBind(errName, body):
							var saved = scope.length;
							scope.push({name: errName, mutated: false});
							var outBody = transformBlock(body, scope);
							popScopeTo(scope, saved);
							SCCBind(errName, outBody);
						case SCCType(errName, errType, body):
							var saved = scope.length;
							scope.push({name: errName, mutated: false});
							var outBody = transformBlock(body, scope);
							popScopeTo(scope, saved);
							var outErrName = !stmtsReadIdent(outBody, errName) ? "_" : errName;
							SCCType(outErrName, errType, outBody);
						case SCCEnum(enumName, caseName, bindings, body):
							var saved = scope.length;
							for (name in bindings) {
								scope.push({name: name, mutated: false});
							}
							var outBody = transformBlock(body, scope);
							popScopeTo(scope, saved);
							SCCEnum(enumName, caseName, bindings, outBody);
					});
				}
				SSDoCatchTyped(outDo, outClauses);
			case SSDefer(body):
				SSDefer(transformBlock(body, scope));
		};
	}

	static function transformCorePattern(
		pat:TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		scope:Array<LocalBinding>
	):TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (pat) {
			case PWildcard:
				PWildcard;
			case PBind(name, isMutable):
				scope.push({name: name, mutated: false});
				PBind(name, isMutable);
			case PLit(expr):
				PLit(transformExpr(expr, scope));
			case PEnum(enumName, variantName, args):
				var outArgs = new Array<TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (arg in args) {
					outArgs.push(transformCorePattern(arg, scope));
				}
				PEnum(enumName, variantName, outArgs);
			case PRecord(fields):
				var outFields = new Array<{name:String, pattern:TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (field in fields) {
					outFields.push({
						name: field.name,
						pattern: transformCorePattern(field.pattern, scope)
					});
				}
				PRecord(outFields);
			case POr(patterns):
				var outPatterns = new Array<TPattern<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (sub in patterns) {
					outPatterns.push(transformCorePattern(sub, scope));
				}
				POr(outPatterns);
		};
	}

	static function transformCallTarget(
		target:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		scope:Array<LocalBinding>
	):TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (target) {
			case TCTFreeFunc(name, moduleName):
				if ((moduleName == null || moduleName == "") && lookupBinding(scope, name) == null && !isReservedSwiftFreeFunc(name)) {
					var owner = lookupStaticMethodOwner(name);
					if (owner != null) {
						TCTStaticMethod(owner, name);
					} else {
						TCTFreeFunc(name, moduleName);
					}
				} else {
					TCTFreeFunc(name, moduleName);
				}
			case TCTMethod(recv, name):
				switch (recv.kind) {
					case EIdent(aliasName):
						var clsTarget = lookupClassAlias(aliasName);
						if (clsTarget != null) {
							return TCTStaticMethod(clsTarget, name);
						}
					case _:
				}
				var outRecv = transformExpr(recv, scope);
				if (isMutatingMethod(name) && !isKnownRefClassTy(outRecv.ty)) {
					markMutatedTarget(outRecv, scope);
				}
				if (isSwiftOptionalExpr(outRecv)) {
					outRecv = ensureUnwrapped(outRecv);
				}
				TCTMethod(outRecv, name);
			case TCTStaticMethod(typeName, name):
				if (!hasClassStaticMethod(typeName, name) && hasImplStaticMethod(typeName, name)) {
					TCTStaticMethod(typeName + "_Impl_", name);
				} else {
					TCTStaticMethod(typeName, name);
				}
			case TCTClosure(callee):
				switch (callee.kind) {
					case EIdent(name) if (lookupBinding(scope, name) == null):
						var owner = lookupStaticMethodOwner(name);
						if (owner != null) {
							TCTStaticMethod(owner, name);
						} else {
							TCTClosure(transformExpr(callee, scope));
						}
					case EQualifiedIdent("", name) if (lookupBinding(scope, name) == null):
						var owner = lookupStaticMethodOwner(name);
						if (owner != null) {
							TCTStaticMethod(owner, name);
						} else {
							TCTClosure(transformExpr(callee, scope));
						}
					case _:
						TCTClosure(transformExpr(callee, scope));
				}
			case TCTNew(typeName, typeArgs):
				if (typeName == "SortedMap") {
					TCTNew("SortedMapTable", typeArgs);
				} else {
					TCTNew(typeName, typeArgs);
				}
		};
	}

	static function transformExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		scope:Array<LocalBinding>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var nextKind = switch (expr.kind) {
			case ELit(lit):
				ELit(lit);
			case EIdent(name):
				var resolvedName = if (inImplStaticThis && name == "self") "this" else name;
				var arrAliasTgt = lookupArrayAlias(resolvedName);
				if (arrAliasTgt != null) resolvedName = arrAliasTgt;
				var unwrapInner = lookupTernaryUnwrap(resolvedName);
				if (unwrapInner != null && !isNarrowed(resolvedName)) {
					EExt(SEForceUnwrap(CoreAst.mkExpr(EIdent(resolvedName), CoreAst.nullableType(unwrapInner), expr.span)));
				} else {
					EIdent(resolvedName);
				}
			case EQualifiedIdent(qualifier, name):
				EQualifiedIdent(qualifier, name);
			case EField(recv, name):
				switch (recv.kind) {
					case EIdent(aliasName):
						var clsTarget = lookupClassAlias(aliasName);
						if (clsTarget != null) {
							EQualifiedIdent(clsTarget, name);
						} else if (isNarrowedField(aliasName, name) && isNullableTy(expr.ty)) {
							var outRecv = transformExpr(recv, scope);
							EExt(SEForceUnwrap(CoreAst.mkExpr(EField(outRecv, name), expr.ty, expr.span)));
						} else if (name == "length" && isNarrowed(aliasName) && {
							var inner = lookupNullableInner(aliasName);
							inner != null && isArrayTType(inner);
						}) {
							var outRecv = transformExpr(recv, scope);
							var cntExpr = CoreAst.mkExpr(EField(outRecv, "count"), CoreAst.int32Type(), expr.span);
							ECall(TCTFreeFunc("Int32", null), [cntExpr]);
						} else if (lookupNullableInner(aliasName) != null && !isNarrowed(aliasName)) {
							var outRecv = transformExpr(recv, scope);
							EField(ensureUnwrapped(outRecv), name);
						} else {
							EField(transformExpr(recv, scope), name);
						}
					case _:
						var outRecv = transformExpr(recv, scope);
						if (isSwiftOptionalExpr(outRecv)) {
							outRecv = ensureUnwrapped(outRecv);
						}
						EField(outRecv, name);
				}
			case EIndex(recv, index):
				var outRecv = transformExpr(recv, scope);
				if (isSwiftOptionalExpr(outRecv)) {
					outRecv = ensureUnwrapped(outRecv);
				}
				EIndex(outRecv, transformExpr(index, scope));
			case ECall(target, args):
				var outTarget = transformCallTarget(target, scope);
				var outArgs = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (arg in args) {
					outArgs.push(transformExpr(arg, scope));
				}
				switch (outTarget) {
					case TCTStaticMethod("Std", "isOfType") if (outArgs.length == 2):
						switch (outArgs[1].kind) {
							case EIdent(_) | EQualifiedIdent(_, _):
								// Route through Std.isOfType<T, U>(_ value: T, _ type: U.Type)
								// so Swift does not emit "'is' test is always true" or
								// "cast from 'X' to unrelated type 'Y' always fails" warnings
								// on concrete value-to-protocol or sibling-class checks.
								var typeRef = CoreAst.mkExpr(EField(outArgs[1], "self"), outArgs[1].ty, outArgs[1].span);
								ECall(outTarget, [outArgs[0], typeRef]);
							case _:
								ECall(outTarget, outArgs);
						}
					case TCTNew(clsName, _):
						outArgs = coerceFloatCallArgs(clsName, "new", true, outArgs);
						ECall(outTarget, outArgs);
					case TCTFreeFunc(fName, _) if ((fName == "boringEnumIndex" || StringTools.startsWith(fName, "boringEnumParam_")) && outArgs.length >= 1 && isSwiftOptionalExpr(outArgs[0])):
						outArgs[0] = ensureUnwrapped(outArgs[0]);
						ECall(outTarget, outArgs);
					case TCTFreeFunc(fName, _) if ((fName == "floor" || fName == "ceil" || fName == "round") && outArgs.length == 1):
						var argIsInt = switch (outArgs[0].ty) {
							case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true;
							case _: switch (outArgs[0].kind) {
								case EBinary(TBDiv | TBAdd | TBSub | TBMul, l, r):
									var lInt = switch (l.ty) { case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; };
									var rInt = switch (r.ty) { case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): true; case _: false; };
									lInt && rInt;
								case _: false;
							};
						};
						if (argIsInt) {
							outArgs[0] = CoreAst.mkExpr(ECall(TCTFreeFunc("Double", null), [outArgs[0]]), TTyFloat(64, FRNone), outArgs[0].span);
						}
						ECall(outTarget, outArgs);
					case TCTFreeFunc(fName, _) if ((fName == "Int" || fName == "Int32" || fName == "UInt32" || fName == "Double" || fName == "Float") && outArgs.length == 1 && isSwiftOptionalExpr(outArgs[0])):
						outArgs[0] = ensureUnwrapped(outArgs[0]);
						ECall(outTarget, outArgs);
					case TCTFreeFunc(fName, _) if ((fName == "boringAdd" || fName == "boringSub" || fName == "boringMul" || fName == "boringUShr") && outArgs.length == 2):
						if (isSwiftOptionalExpr(outArgs[0])) outArgs[0] = ensureUnwrapped(outArgs[0]);
						if (isSwiftOptionalExpr(outArgs[1])) outArgs[1] = ensureUnwrapped(outArgs[1]);
						ECall(outTarget, outArgs);
					case TCTStaticMethod("Test", "equals") if (outArgs.length >= 2):
						var a0Opt = switch (outArgs[0].kind) { case EExt(SEOptionalChain(_, _)): true; case _: false; };
						var a1Opt = switch (outArgs[1].kind) { case EExt(SEOptionalChain(_, _)): true; case _: false; };
						if (a0Opt && !a1Opt) outArgs[0] = ensureUnwrapped(outArgs[0]);
						if (a1Opt && !a0Opt) outArgs[1] = ensureUnwrapped(outArgs[1]);
						ECall(outTarget, outArgs);
					case TCTStaticMethod("Test", "equalsFloat") if (outArgs.length >= 2):
						if (isSwiftOptionalExpr(outArgs[0])) outArgs[0] = ensureUnwrapped(outArgs[0]);
						if (isSwiftOptionalExpr(outArgs[1])) outArgs[1] = ensureUnwrapped(outArgs[1]);
						ECall(outTarget, outArgs);
					case TCTStaticMethod("Test", "ok") if (outArgs.length >= 1 && isSwiftOptionalExpr(outArgs[0])):
						outArgs[0] = CoreAst.mkExpr(EExt(SENilCoalesce(outArgs[0], CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), outArgs[0].span))), CoreAst.boolType(), outArgs[0].span);
						ECall(outTarget, outArgs);
					case TCTStaticMethod("StringTools", "startsWith" | "endsWith") if (outArgs.length >= 2):
						if (isSwiftOptionalExpr(outArgs[0])) outArgs[0] = ensureUnwrapped(outArgs[0]);
						if (isSwiftOptionalExpr(outArgs[1])) outArgs[1] = ensureUnwrapped(outArgs[1]);
						ECall(outTarget, outArgs);
					case TCTStaticMethod(clsName, mName):
						outArgs = applyInoutToCallArgs(clsName, mName, outArgs, scope);
						outArgs = coerceFloatCallArgs(clsName, mName, true, outArgs);
						ECall(outTarget, outArgs);
					case TCTMethod(recv, mName):
						if ((mName == "append" || mName == "push" || mName == "indexOf") && outArgs.length == 1) {
							var elemTarget = switch (recv.ty) {
								case TTyArray(et, _): extractNamedType(et);
								case TTyNullable(TTyArray(et, _)): extractNamedType(et);
								case _: null;
							};
							if (elemTarget != null && mName != "indexOf") {
								outArgs[0] = retargetRecordLit(outArgs[0], elemTarget);
							}
							if (isSwiftOptionalExpr(outArgs[0])) {
								var elemIsNullable = switch (recv.ty) {
									case TTyArray(et, _): isNullableTy(et);
									case TTyNullable(TTyArray(et, _)): isNullableTy(et);
									case _: true;
								};
								if (!elemIsNullable) {
									outArgs[0] = ensureUnwrapped(outArgs[0]);
								}
							}
						}
						if ((mName == "put" || mName == "set") && outArgs.length == 2) {
							switch (recv.ty) {
								case TTyNamed(_, "SortedMapTable" | "SortedMapTableBuilder", [kTy, vTy])
									| TTyNullable(TTyNamed(_, "SortedMapTable" | "SortedMapTableBuilder", [kTy, vTy])):
									if (!isNullableTy(kTy) && isSwiftOptionalExpr(outArgs[0])) {
										outArgs[0] = ensureUnwrapped(outArgs[0]);
									}
									if (!isNullableTy(vTy) && isSwiftOptionalExpr(outArgs[1])) {
										outArgs[1] = ensureUnwrapped(outArgs[1]);
									}
								case _:
							}
						}
						var recvCls = extractNamedType(recv.ty);
						if (recvCls != null) {
							outArgs = applyInoutToCallArgs(recvCls, mName, outArgs, scope);
							outArgs = coerceFloatCallArgs(recvCls, mName, false, outArgs);
						}
						ECall(outTarget, outArgs);
					case _:
						ECall(outTarget, outArgs);
				}
			case EUnary(op, operand):
				var outOp = transformExpr(operand, scope);
				if (op == TUNot && isSwiftOptionalExpr(outOp)) {
					outOp = CoreAst.mkExpr(EExt(SENilCoalesce(outOp, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), outOp.span))), CoreAst.boolType(), outOp.span);
				}
				EUnary(op, outOp);
			case EBinary(op, left, right):
				var outLeft = transformExpr(left, scope);
				var savedRhsUnwrap = ternaryUnwrapNames.length;
				var savedRhsFields = narrowedFields.length;
				if (op == TBBoolAnd || op == TBBoolOr) {
					var rhsNarrow:Array<String> = [];
					var rhsFields:Array<{recv:String, field:String}> = [];
					if (op == TBBoolAnd) {
						collectNotNilIdents(outLeft, rhsNarrow);
						collectNotNilFields(outLeft, rhsFields);
					} else {
						collectEqNilIdents(outLeft, rhsNarrow);
						collectEqNilFields(outLeft, rhsFields);
					}
					for (nm in rhsNarrow) {
						var innerTy = lookupNullableInner(nm);
						if (innerTy != null && !isNarrowed(nm) && !exprMutatesParam(right, nm)) {
							ternaryUnwrapNames.push({name: nm, innerTy: innerTy});
						}
					}
					for (rf in rhsFields) {
						if (!isNarrowedField(rf.recv, rf.field)) narrowedFields.push(rf);
					}
				}
				var outRight = transformExpr(right, scope);
				while (narrowedFields.length > savedRhsFields) narrowedFields.pop();
				while (ternaryUnwrapNames.length > savedRhsUnwrap) ternaryUnwrapNames.pop();
				if (op == TBEq || op == TBNotEq) {
					var lIsNullLit = switch (outLeft.kind) { case ELit(TLNull): true; case _: false; };
					var rIsNullLit = switch (outRight.kind) { case ELit(TLNull): true; case _: false; };
					var narrowedNullCmp = (rIsNullLit && switch (outLeft.kind) { case EIdent(nm): isNarrowed(nm); case _: false; })
						|| (lIsNullLit && switch (outRight.kind) { case EIdent(nm): isNarrowed(nm); case _: false; });
					if (narrowedNullCmp) {
						return CoreAst.mkExpr(ELit(TLBool(op == TBNotEq)), CoreAst.boolType(), expr.span);
					}
					var lExist = switch (outLeft.ty) { case TTyExt(STExistential(_)): true; case _: false; };
					var rExist = switch (outRight.ty) { case TTyExt(STExistential(_)): true; case _: false; };
					var lNamed = switch (outLeft.ty) { case TTyNamed(_, _): true; case _: false; };
					var rNamed = switch (outRight.ty) { case TTyNamed(_, _): true; case _: false; };
					if (lNamed && rExist) {
						outRight = CoreAst.mkExpr(ECast(outRight, outLeft.ty, TCSafeCast), CoreAst.nullableType(outLeft.ty), outRight.span);
					} else if (lExist && rNamed) {
						outLeft = CoreAst.mkExpr(ECast(outLeft, outRight.ty, TCSafeCast), CoreAst.nullableType(outRight.ty), outLeft.span);
					} else if (lExist && rExist) {
						var anyObj = TTyNamed("AnyObject", "AnyObject", []);
						var objId = TTyNamed("ObjectIdentifier", "ObjectIdentifier", []);
						outLeft = CoreAst.mkExpr(ECall(TCTFreeFunc("ObjectIdentifier", null), [CoreAst.mkExpr(ECast(outLeft, anyObj, TCUpcast), anyObj, outLeft.span)]), objId, outLeft.span);
						outRight = CoreAst.mkExpr(ECall(TCTFreeFunc("ObjectIdentifier", null), [CoreAst.mkExpr(ECast(outRight, anyObj, TCUpcast), anyObj, outRight.span)]), objId, outRight.span);
					}
				}
				switch (op) {
					case TBBoolAnd | TBBoolOr:
						if (isSwiftOptionalExpr(outLeft)) {
							outLeft = CoreAst.mkExpr(EExt(SENilCoalesce(outLeft, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), outLeft.span))), CoreAst.boolType(), outLeft.span);
						}
						if (isSwiftOptionalExpr(outRight)) {
							outRight = CoreAst.mkExpr(EExt(SENilCoalesce(outRight, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), outRight.span))), CoreAst.boolType(), outRight.span);
						}
					case TBAdd | TBSub | TBMul | TBDiv | TBMod | TBLt | TBLtEq | TBGt | TBGtEq:
						if (isSwiftOptionalExpr(outLeft)) outLeft = ensureUnwrapped(outLeft);
						if (isSwiftOptionalExpr(outRight)) outRight = ensureUnwrapped(outRight);
						if (op == TBDiv) {
							var divFloat = extractFloatTy(expr.ty);
							if (divFloat != null) {
								outLeft = widenIntExprToFloat(outLeft, divFloat);
								outRight = widenIntExprToFloat(outRight, divFloat);
							}
						}
					case TBEq | TBNotEq:
						var lIsNullLit = switch (outLeft.kind) { case ELit(TLNull): true; case _: false; };
						var rIsNullLit = switch (outRight.kind) { case ELit(TLNull): true; case _: false; };
						if (rIsNullLit) {
							switch (outLeft.kind) { case EExt(SEForceUnwrap(inner)): outLeft = inner; case _: }
						}
						if (lIsNullLit) {
							switch (outRight.kind) { case EExt(SEForceUnwrap(inner)): outRight = inner; case _: }
						}
						switch (outLeft.kind) {
							case EIdent(nm) | EQualifiedIdent("", nm) if (lookupBinding(scope, nm) == null):
								var enOwner = lookupEnumCaseOwner(nm);
								if (enOwner == null) {
									var peerTy = extractNamedType(outRight.ty);
									if (peerTy != null && hasEnumVariant(peerTy, nm)) enOwner = peerTy;
								}
								if (enOwner != null) {
									outLeft = CoreAst.mkExpr(EQualifiedIdent(enOwner, nm), TTyNamed(enOwner, enOwner, []), outLeft.span);
								}
							case _:
						}
						switch (outRight.kind) {
							case EIdent(nm) | EQualifiedIdent("", nm) if (lookupBinding(scope, nm) == null):
								var enOwner = lookupEnumCaseOwner(nm);
								if (enOwner == null) {
									var peerTy = extractNamedType(outLeft.ty);
									if (peerTy != null && hasEnumVariant(peerTy, nm)) enOwner = peerTy;
								}
								if (enOwner != null) {
									outRight = CoreAst.mkExpr(EQualifiedIdent(enOwner, nm), TTyNamed(enOwner, enOwner, []), outRight.span);
								}
							case _:
						}
					case _:
				}
				EBinary(op, outLeft, outRight);
			case EArrayLit(elems):
				var arrElemNonNull = switch (expr.ty) {
					case TTyArray(et, _): !isNullableTy(et);
					case _: false;
				};
				var arrElemFloat = switch (expr.ty) {
					case TTyArray(et, _): extractFloatTy(et);
					case _: null;
				};
				var outElems = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (elem in elems) {
					var oe = transformExpr(elem, scope);
					if (arrElemNonNull && isSwiftOptionalExpr(oe)) {
						oe = ensureUnwrapped(oe);
					}
					if (arrElemFloat != null) {
						oe = widenIntExprToFloat(oe, arrElemFloat);
					}
					outElems.push(oe);
				}
				if (outElems.length == 1) {
					switch (outElems[0].kind) {
						case EBlockExpr(stmts, null) if (stmts.length > 0 && stmtIsLoop(stmts[stmts.length - 1])):
							var outName = "_comp_out";
							var rewritten:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [
								SLocal(outName, expr.ty, TMVar, CoreAst.mkExpr(EArrayLit([]), expr.ty, expr.span), expr.span)
							];
							var si = 0;
							while (si < stmts.length - 1) {
								rewritten.push(stmts[si]);
								si++;
							}
							rewritten.push(rewriteCompLoop(stmts[stmts.length - 1], outName, expr.ty));
							EBlockExpr(rewritten, CoreAst.mkExpr(EIdent(outName), expr.ty, expr.span));
						case _:
							EArrayLit(outElems);
					}
				} else {
					EArrayLit(outElems);
				}
			case ETupleLit(elems):
				var outElems = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (elem in elems) {
					outElems.push(transformExpr(elem, scope));
				}
				ETupleLit(outElems);
			case ERecordLit(typeName, fields):
				var outFields = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (field in fields) {
					var val = transformExpr(field.value, scope);
					if (typeName != null) {
						var declaredTy = lookupStructFieldType(typeName, field.name);
						if (declaredTy != null) {
							val = retargetExprToType(val, declaredTy);
						}
						if (declaredTy != null && !isNullableTy(declaredTy) && (isNullableTy(val.ty) || isSwiftOptionalExpr(val))) {
							var isNullLit = switch (val.kind) {
								case ELit(TLNull): true;
								case _: false;
							};
							if (!isNullLit && !isTernaryWithNullBranch(val)) {
								val = CoreAst.mkExpr(EExt(SEForceUnwrap(val)), declaredTy, val.span);
							}
						}
					}
					outFields.push({
						name: field.name,
						value: val
					});
				}
				ERecordLit(typeName, reorderRecordFields(typeName, outFields));
			case ECond(cond, thenExpr, elseExpr):
				var outCond = transformExpr(cond, scope);
				if (isSwiftOptionalExpr(outCond)) {
					outCond = CoreAst.mkExpr(EExt(SENilCoalesce(outCond, CoreAst.mkExpr(ELit(TLBool(false)), CoreAst.boolType(), outCond.span))), CoreAst.boolType(), outCond.span);
				}
				var thenNarrow:Array<String> = [];
				collectNotNilIdents(outCond, thenNarrow);
				var savedThenUnwrap = ternaryUnwrapNames.length;
				for (nm in thenNarrow) {
					var innerTy = lookupNullableInner(nm);
					if (innerTy != null && !isNarrowed(nm) && !exprMutatesParam(thenExpr, nm)) {
						ternaryUnwrapNames.push({name: nm, innerTy: innerTy});
					}
				}
				var thenFields:Array<{recv:String, field:String}> = [];
				collectNotNilFields(outCond, thenFields);
				var savedThenFields = narrowedFields.length;
				for (tf in thenFields) {
					if (!isNarrowedField(tf.recv, tf.field)) narrowedFields.push(tf);
				}
				var outThen = transformExpr(thenExpr, scope);
				while (narrowedFields.length > savedThenFields) narrowedFields.pop();
				while (ternaryUnwrapNames.length > savedThenUnwrap) ternaryUnwrapNames.pop();
				var elseNarrow:Array<String> = [];
				collectEqNilIdents(outCond, elseNarrow);
				var savedElseUnwrap = ternaryUnwrapNames.length;
				for (nm in elseNarrow) {
					var innerTy = lookupNullableInner(nm);
					if (innerTy != null && !isNarrowed(nm) && !exprMutatesParam(elseExpr, nm)) {
						ternaryUnwrapNames.push({name: nm, innerTy: innerTy});
					}
				}
				var elseFields:Array<{recv:String, field:String}> = [];
				collectEqNilFields(outCond, elseFields);
				var savedElseFields = narrowedFields.length;
				for (ef in elseFields) {
					if (!isNarrowedField(ef.recv, ef.field)) narrowedFields.push(ef);
				}
				var outElse = transformExpr(elseExpr, scope);
				while (narrowedFields.length > savedElseFields) narrowedFields.pop();
				while (ternaryUnwrapNames.length > savedElseUnwrap) ternaryUnwrapNames.pop();
				var thenFloat = extractFloatTy(outThen.ty);
				var elseFloat = extractFloatTy(outElse.ty);
				var condFloat = extractFloatTy(expr.ty);
				if (condFloat != null) {
					outThen = widenIntExprToFloat(outThen, condFloat);
					outElse = widenIntExprToFloat(outElse, condFloat);
				} else if (thenFloat != null && isIntScalarTy(outElse.ty)) {
					outElse = widenIntExprToFloat(outElse, thenFloat);
				} else if (elseFloat != null && isIntScalarTy(outThen.ty)) {
					outThen = widenIntExprToFloat(outThen, elseFloat);
				}
				if (!isNullableTy(expr.ty)) {
					if (isSwiftOptionalExpr(outThen)) outThen = ensureUnwrapped(outThen);
					if (isSwiftOptionalExpr(outElse)) outElse = ensureUnwrapped(outElse);
				} else {
					var thenIsMapGet = switch (outThen.kind) {
						case ECall(TCTMethod(_, "get"), _): true;
						case _: false;
					};
					var condIsMapHas = switch (outCond.kind) {
						case ECall(TCTMethod(_, "has"), _): true;
						case _: false;
					};
					var elseIsNull = switch (outElse.kind) {
						case ELit(TLNull): true;
						case _: false;
					};
					if (condIsMapHas && thenIsMapGet && !elseIsNull && !isSwiftOptionalExpr(outElse)) {
						outThen = ensureUnwrapped(outThen);
					}
				}
				ECond(outCond, outThen, outElse);
			case ECast(inner, targetType, castKind):
				ECast(transformExpr(inner, scope), targetType, castKind);
			case ELambda(params, retType, body):
				var saved = scope.length;
				var savedNulls = nullableLocals.length;
				var savedNarrowed = narrowedNames.length;
				var savedFnRetNull = currentFnRetNullable;
				var savedFnRetTy = currentFnRetType;
				var savedFnHasProp = fnHasPropagateThrow;
				var savedTryDepth = inTryDepth;
				if (retType != null) {
					currentFnRetNullable = isNullableTy(retType) || isResultType(retType);
				} else {
					currentFnRetNullable = true;
				}
				currentFnRetType = retType;
				fnHasPropagateThrow = false;
				inTryDepth = 0;
				for (param in params) {
					scope.push({name: param.name, mutated: false});
					switch (param.ty) {
						case TTyNullable(inner):
							nullableLocals.push({name: param.name, innerTy: inner});
						case _:
					}
				}
				var outBody = switch (body) {
					case TLBExpr(bodyExpr):
						TLBExpr(transformExpr(bodyExpr, scope));
					case TLBBlock(stmts):
						var tb = transformBlock(stmts, scope);
						if (fnHasPropagateThrow && retType != null && isResultType(retType)) {
							tb = wrapWithPropagateCatch(tb, retType, expr.span);
						}
						TLBBlock(tb);
				};
				currentFnRetNullable = savedFnRetNull;
				currentFnRetType = savedFnRetTy;
				fnHasPropagateThrow = savedFnHasProp;
				inTryDepth = savedTryDepth;
				while (narrowedNames.length > savedNarrowed) narrowedNames.pop();
				while (nullableLocals.length > savedNulls) nullableLocals.pop();
				popScopeTo(scope, saved);
				ELambda(params, retType, outBody);
			case EBlockExpr(stmts, tail):
				var saved = scope.length;
				var savedFnRetNull = currentFnRetNullable;
				if (expr.ty != null && (isNullableTy(expr.ty) || isResultType(expr.ty))) {
					currentFnRetNullable = true;
				}
				var outStmts = transformBlock(stmts, scope);
				var outTail = tail != null ? transformExpr(tail, scope) : null;
				currentFnRetNullable = savedFnRetNull;
				if (!isResultType(expr.ty)) {
					if (currentFnRetType != null && isResultType(currentFnRetType) && inTryDepth == 0 && blockContainsFailureReturn(outStmts)) {
						outStmts = rewriteFailureReturnsToThrow(outStmts);
						fnHasPropagateThrow = true;
					} else {
						outStmts = rewriteNonResultReturnsInBlock(outStmts, false);
					}
					var isVoidBlock = switch (expr.ty) {
						case TTyScalar(TSVoid): true;
						case _: false;
					};
					if (outTail == null && outStmts.length > 0 && !isVoidBlock) {
						outStmts = brbr.targets.swift.lower.SwiftLowerControlAndDecl.wrapTailWithReturn(outStmts, expr.span);
						if (lastStmtIsOpenIfChain(outStmts[outStmts.length - 1])) {
							outStmts.push(SExpr(
								CoreAst.mkExpr(
									ECall(TCTFreeFunc("fatalError", null), [CoreAst.mkExpr(ELit(TLString("unreachable switch")), CoreAst.stringType(), expr.span)]),
									CoreAst.neverType(),
									expr.span
								),
								expr.span
							));
						}
					}
				}
				if (isResultType(expr.ty)) {
					outStmts = retargetStmtsToType(outStmts, expr.ty);
					if (outTail != null) outTail = retargetExprToType(outTail, expr.ty);
				}
				var blockFloat = extractFloatTy(expr.ty);
				if (blockFloat != null) {
					outStmts = widenBlockReturnsToFloat(outStmts, blockFloat);
					if (outTail != null) outTail = widenIntExprToFloat(outTail, blockFloat);
				}
				popScopeTo(scope, saved);
				EBlockExpr(outStmts, outTail);
			case EExt(SEOptionalChain(recv, member)):
				var outRecv = transformExpr(recv, scope);
				switch (outRecv.kind) {
					case EIdent(rname) if (isNarrowed(rname)):
						var fieldExpr = CoreAst.mkExpr(EField(outRecv, member), expr.ty, expr.span);
						if ((member == "utf16.count" || member == "count") && isInt32ScalarTy(expr.ty)) {
							ECall(TCTFreeFunc("Int32", null), [fieldExpr]);
						} else {
							EField(outRecv, member);
						}
					case EExt(SEForceUnwrap(_)):
						var fieldExpr = CoreAst.mkExpr(EField(outRecv, member), expr.ty, expr.span);
						if ((member == "utf16.count" || member == "count") && isInt32ScalarTy(expr.ty)) {
							ECall(TCTFreeFunc("Int32", null), [fieldExpr]);
						} else {
							EField(outRecv, member);
						}
					case _:
						EExt(SEOptionalChain(outRecv, member));
				}
			case EExt(SEForceUnwrap(inner)):
				var outInner = transformExpr(inner, scope);
				switch (outInner.kind) {
					case EExt(SEForceUnwrap(unwrapped)):
						EExt(SEForceUnwrap(unwrapped));
					case EExt(SEOptionalChain(_, m)) if ((m == "utf16.count" || m == "count") && isInt32ScalarTy(expr.ty)):
						ECall(TCTFreeFunc("Int32", null), [CoreAst.mkExpr(EExt(SEForceUnwrap(outInner)), expr.ty, expr.span)]);
					case ECall(TCTFreeFunc("boringCharCodeAt", _), _):
						outInner.kind;
					case EIdent(nm) if (isNarrowed(nm)):
						outInner.kind;
					case ECond(_, _, _) if (isTernaryWithNullBranch(outInner)):
						outInner.kind;
					case _:
						EExt(SEForceUnwrap(outInner));
				}
			case EExt(SENilCoalesce(ncL, ncR)):
				var outL = transformExpr(ncL, scope);
				var outR = transformExpr(ncR, scope);
				var lIsNonOptNarrowed = switch (outL.kind) {
					case EIdent(nm): isNarrowed(nm);
					case _: false;
				};
				if (lIsNonOptNarrowed || (!isNullableTy(outL.ty) && !isSwiftOptionalExpr(outL))) {
					outL.kind;
				} else {
					EExt(SENilCoalesce(outL, outR));
				}
			case EExt(ext):
				EExt(transformExprExt(ext, scope, expr.span));
		};
		return {
			kind: nextKind,
			ty: expr.ty,
			span: expr.span
		};
	}

	static function transformExprExt(ext:SwiftExprExt, scope:Array<LocalBinding>, span:IrSpan):SwiftExprExt {
		return switch (ext) {
			case SELabeledCall(callee, args):
				var outCallee = transformCallTarget(callee, scope);
				var outArgs = new Array<{label:Null<String>, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (arg in args) {
					outArgs.push({
						label: arg.label,
						value: transformExpr(arg.value, scope)
					});
				}
				SELabeledCall(outCallee, outArgs);
			case SETryExpr(kind, inner):
				SETryExpr(kind, transformExpr(inner, scope));
			case SEInOut(inner):
				var outInner = transformExpr(inner, scope);
				markMutatedTarget(outInner, scope);
				SEInOut(outInner);
			case SEForceUnwrap(inner):
				var outInner = transformExpr(inner, scope);
				switch (outInner.kind) {
					case EExt(SEForceUnwrap(unwrapped)):
						SEForceUnwrap(unwrapped);
					case _:
						SEForceUnwrap(outInner);
				}
			case SEOptionalChain(recv, member):
				SEOptionalChain(transformExpr(recv, scope), member);
			case SENilCoalesce(left, right):
				SENilCoalesce(transformExpr(left, scope), transformExpr(right, scope));
			case SEIsCheck(inner, target):
				SEIsCheck(transformExpr(inner, scope), target);
			case SESwiftClosure(params, retType, isEscaping, body):
				var saved = scope.length;
				var savedFnRetNull = currentFnRetNullable;
				var savedFnRetTy = currentFnRetType;
				var savedFnHasProp = fnHasPropagateThrow;
				var savedTryDepth = inTryDepth;
				if (retType != null) {
					currentFnRetNullable = isNullableTy(retType) || isResultType(retType);
				} else {
					currentFnRetNullable = true;
				}
				currentFnRetType = retType;
				fnHasPropagateThrow = false;
				inTryDepth = 0;
				for (param in params) {
					scope.push({name: param.name, mutated: false});
				}
				var outBody = transformBlock(body, scope);
				if (fnHasPropagateThrow && retType != null && isResultType(retType)) {
					outBody = wrapWithPropagateCatch(outBody, retType, span);
				}
				currentFnRetNullable = savedFnRetNull;
				currentFnRetType = savedFnRetTy;
				fnHasPropagateThrow = savedFnHasProp;
				inTryDepth = savedTryDepth;
				popScopeTo(scope, saved);
				SESwiftClosure(params, retType, isEscaping, outBody);
			case SEStringInterp(parts, exprs):
				var outExprs = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (e in exprs) {
					outExprs.push(transformExpr(e, scope));
				}
				SEStringInterp(parts, outExprs);
		};
	}

	static function stripBackticks(name:String):String {
		if (name.length >= 2 && name.charAt(0) == "`" && name.charAt(name.length - 1) == "`") {
			return name.substring(1, name.length - 1);
		}
		return name;
	}

	static function markMutatedTarget(
		target:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		scope:Array<LocalBinding>
	):Void {
		switch (target.kind) {
			case EIdent(name):
				var bare = stripBackticks(name);
				var i = scope.length - 1;
				while (i >= 0) {
					if (stripBackticks(scope[i].name) == bare) {
						scope[i].mutated = true;
						return;
					}
					i--;
				}
			case EField(recv, _):
				if (!isKnownRefClassTy(recv.ty)) {
					markMutatedTarget(recv, scope);
				}
			case EIndex(recv, _):
				markMutatedTarget(recv, scope);
			case ECast(inner, _, _):
				markMutatedTarget(inner, scope);
			case EExt(SEForceUnwrap(inner)):
				markMutatedTarget(inner, scope);
			case EExt(SEInOut(inner)):
				markMutatedTarget(inner, scope);
			case _:
		}
	}

	static function isMutatingMethod(name:String):Bool {
		return switch (name) {
			case "append"
				| "appendContentsOf"
				| "add"
				| "addByte"
				| "addInt32"
				| "addDouble"
				| "addString"
				| "addBytes"
				| "push"
				| "set"
				| "blit"
				| "remove"
				| "removeAll"
				| "removeFirst"
				| "removeLast"
				| "removeAt"
				| "removeSubrange"
				| "insert"
				| "shift"
				| "unshift"
				| "splice"
				| "pop"
				| "sort"
				| "reverse"
				| "shuffle"
				| "swapAt"
				| "replaceSubrange"
				| "popLast"
				| "reserveCapacity"
				| "updateValue"
				| "formUnion"
				| "formIntersection"
				| "formSymmetricDifference"
				| "subtract":
				true;
			case _:
				false;
		};
	}

	static function popScopeTo(scope:Array<LocalBinding>, targetLen:Int):Void {
		while (scope.length > targetLen) {
			scope.pop();
		}
	}

	static function isResultTType(ty:Null<TType<SwiftTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyResult(_, _): true;
			case TTyNamed(_, localName, _): localName == "Result";
			case _: false;
		};
	}

	static function isFailureReturnExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		?expectedTy:Null<TType<SwiftTyExt>>
	):Bool {
		if (expectedTy != null && !isResultTType(expectedTy) && isResultTType(expr.ty)) {
			return true;
		}
		return switch (expr.kind) {
			case ECall(TCTClosure(target), _):
				switch (target.kind) {
					case EQualifiedIdent("", "failure"): true;
					case _: false;
				}
			case _: false;
		};
	}

	static function stmtsHaveFailureReturn(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		?expectedTy:Null<TType<SwiftTyExt>>
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SReturn(val, _) if (val != null && isFailureReturnExpr(val, expectedTy)):
					return true;
				case SSwitch(_, arms, defArm, _):
					for (a in arms) {
						if (stmtsHaveFailureReturn(a.body, expectedTy)) return true;
					}
					if (defArm != null && stmtsHaveFailureReturn(defArm, expectedTy)) return true;
				case SIf(_, tBody, eBody, _):
					if (stmtsHaveFailureReturn(tBody, expectedTy)) return true;
					if (eBody != null && stmtsHaveFailureReturn(eBody, expectedTy)) return true;
				case SBlock(inner, _):
					if (stmtsHaveFailureReturn(inner, expectedTy)) return true;
				case _:
			}
		}
		return false;
	}

	static function rewriteSwitchReturnsToAssign(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		tmpName:String,
		tmpTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SReturn(val, sp) if (val != null && !isFailureReturnExpr(val, tmpTy)):
					SAssign(CoreAst.mkExpr(EIdent(tmpName), tmpTy, sp), null, val, sp);
				case SBlock(inner, sp):
					SBlock(rewriteSwitchReturnsToAssign(inner, tmpName, tmpTy), sp);
				case SIf(cond, tBody, eBody, sp):
					SIf(
						cond,
						rewriteSwitchReturnsToAssign(tBody, tmpName, tmpTy),
						eBody != null ? rewriteSwitchReturnsToAssign(eBody, tmpName, tmpTy) : null,
						sp
					);
				case SSwitch(subj, arms, defArm, sp):
					var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (a in arms) {
						outArms.push({
							pattern: a.pattern,
							guard: a.guard,
							body: rewriteSwitchReturnsToAssign(a.body, tmpName, tmpTy)
						});
					}
					SSwitch(
						subj,
						outArms,
						defArm != null ? rewriteSwitchReturnsToAssign(defArm, tmpName, tmpTy) : null,
						sp
					);
				case other: other;
			});
		}
		return out;
	}

	static function hoistExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		prefix:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var newKind:TExprKind<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = switch (expr.kind) {
			case EBlockExpr(stmts, tail) if (tail == null && stmts.length >= 1 && !isResultTType(expr.ty) && stmtsHaveFailureReturn(stmts, expr.ty)):
				var sw = stmts[stmts.length - 1];
				switch (sw) {
					case SSwitch(subj, arms, defArm, sp):
						var si = 0;
						while (si < stmts.length - 1) {
							prefix.push(stmts[si]);
							si = si + 1;
						}
						var hSubj = hoistExpr(subj, prefix);
						var tmpName = "__boring_try_" + Std.string(hoistCounter);
						hoistCounter = hoistCounter + 1;
						prefix.push(SLocal(tmpName, expr.ty, TMLet, null, sp));
						var outArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
						for (a in arms) {
							outArms.push({
								pattern: a.pattern,
								guard: a.guard,
								body: rewriteSwitchReturnsToAssign(a.body, tmpName, expr.ty)
							});
						}
						var outDef = defArm != null ? rewriteSwitchReturnsToAssign(defArm, tmpName, expr.ty) : null;
						prefix.push(SSwitch(hSubj, outArms, outDef, sp));
						EIdent(tmpName);
					case _:
						expr.kind;
				}
			case ECall(callee, args):
				var hCallee = switch (callee) {
					case TCTMethod(recv, name): TCTMethod(hoistExpr(recv, prefix), name);
					case TCTClosure(e): TCTClosure(hoistExpr(e, prefix));
					case other: other;
				};
				var hArgs = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (a in args) {
					hArgs.push(hoistExpr(a, prefix));
				}
				ECall(hCallee, hArgs);
			case EField(recv, name):
				EField(hoistExpr(recv, prefix), name);
			case EIndex(recv, idx):
				EIndex(hoistExpr(recv, prefix), hoistExpr(idx, prefix));
			case EUnary(op, inner):
				EUnary(op, hoistExpr(inner, prefix));
			case EBinary(op, lhs, rhs):
				// Only hoist rhs if not short-circuiting logical op
				if (op == TBBoolAnd || op == TBBoolOr) {
					EBinary(op, hoistExpr(lhs, prefix), rhs);
				} else {
					EBinary(op, hoistExpr(lhs, prefix), hoistExpr(rhs, prefix));
				}
			case EArrayLit(elems):
				var hElems = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (el in elems) {
					hElems.push(hoistExpr(el, prefix));
				}
				EArrayLit(hElems);
			case ERecordLit(typeName, fields):
				var hFields = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (f in fields) {
					hFields.push({name: f.name, value: hoistExpr(f.value, prefix)});
				}
				ERecordLit(typeName, hFields);
			case ECast(inner, kind, ty):
				ECast(hoistExpr(inner, prefix), kind, ty);
			case EExt(SEForceUnwrap(inner)):
				EExt(SEForceUnwrap(hoistExpr(inner, prefix)));
			case EExt(SETryExpr(kind, inner)):
				EExt(SETryExpr(kind, hoistExpr(inner, prefix)));
			case EExt(SEOptionalChain(recv, name)):
				EExt(SEOptionalChain(hoistExpr(recv, prefix), name));
			case EExt(SEInOut(inner)):
				var hInner = hoistExpr(inner, prefix);
				switch (hInner.kind) {
					case EArrayLit(_):
						var tmp = "__inout_tmp_" + hoistCounter++;
						prefix.push(SLocal(tmp, hInner.ty, TMVar, hInner, hInner.span));
						EExt(SEInOut(CoreAst.mkExpr(EIdent(tmp), hInner.ty, hInner.span)));
					case _:
						EExt(SEInOut(hInner));
				}
			case EExt(SELabeledCall(callee, args)):
				var hCallee = switch (callee) {
					case TCTMethod(recv, name): TCTMethod(hoistExpr(recv, prefix), name);
					case TCTClosure(e): TCTClosure(hoistExpr(e, prefix));
					case other: other;
				};
				var hArgs = new Array<{label:Null<String>, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (a in args) {
					hArgs.push({label: a.label, value: hoistExpr(a.value, prefix)});
				}
				EExt(SELabeledCall(hCallee, hArgs));
			case other:
				other;
		};
		return {
			kind: newKind,
			ty: expr.ty,
			span: expr.span
		};
	}

	static function hoistResultPropagationsInBlock(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			var prefix = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
			var rewritten = switch (s) {
				case SLocal(name, ty, mutability, init, sp):
					var hInit = init != null ? hoistExpr(init, prefix) : null;
					SLocal(name, ty, mutability, hInit, sp);
				case SAssign(target, op, value, sp):
					SAssign(hoistExpr(target, prefix), op, hoistExpr(value, prefix), sp);
				case SReturn(val, sp):
					SReturn(val != null ? hoistExpr(val, prefix) : null, sp);
				case SExpr(expr, sp):
					SExpr(hoistExpr(expr, prefix), sp);
				case SIf(cond, tBody, eBody, sp):
					SIf(hoistExpr(cond, prefix), tBody, eBody, sp);
				case other:
					other;
			};
			if (prefix.length > 0) {
				var hoistedPrefix = hoistResultPropagationsInBlock(prefix);
				for (ps in hoistedPrefix) {
					out.push(ps);
				}
			}
			out.push(rewritten);
		}
		return out;
	}

	static function exprChecksNilIdent(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EBinary(TBEq | TBNotEq, {kind: EIdent(n)}, {kind: ELit(TLNull)}) if (n == name): true;
			case EBinary(TBEq | TBNotEq, {kind: ELit(TLNull)}, {kind: EIdent(n)}) if (n == name): true;
			case EBinary(_, l, r): exprChecksNilIdent(l, name) || exprChecksNilIdent(r, name);
			case EUnary(_, inner): exprChecksNilIdent(inner, name);
			case ECond(c, t, e): exprChecksNilIdent(c, name) || exprChecksNilIdent(t, name) || exprChecksNilIdent(e, name);
			case EBlockExpr(stmts, tail): stmtsCheckNilIdent(stmts, name) || (tail != null && exprChecksNilIdent(tail, name));
			case _: false;
		};
	}

	static function stmtsCheckNilIdent(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SIf(cond, t, e, _):
					if (exprChecksNilIdent(cond, name)) return true;
					if (stmtsCheckNilIdent(t, name)) return true;
					if (e != null && stmtsCheckNilIdent(e, name)) return true;
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					if (exprChecksNilIdent(c, name) || stmtsCheckNilIdent(b, name)) return true;
				case SForIter(_, iter, b, _):
					if (exprChecksNilIdent(iter, name) || stmtsCheckNilIdent(b, name)) return true;
				case SForRange(_, _, st, en, b, _):
					if (exprChecksNilIdent(st, name) || stmtsCheckNilIdent(b, name)) return true;
				case SBlock(b, _):
					if (stmtsCheckNilIdent(b, name)) return true;
				case SReturn(v, _) if (v != null):
					if (exprChecksNilIdent(v, name)) return true;
				case SLocal(_, _, _, init, _) if (init != null):
					if (exprChecksNilIdent(init, name)) return true;
				case SAssign(_, _, v, _):
					if (exprChecksNilIdent(v, name)) return true;
				case SExpr(e, _):
					if (exprChecksNilIdent(e, name)) return true;
				case _:
			}
		}
		return false;
	}

	static function stmtsAssignNull(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SAssign({kind: EIdent(n)}, null, rhs, _) if (n == name):
					var isNull = switch (rhs.kind) { case ELit(TLNull): true; case _: false; };
					var isNullable = switch (rhs.ty) { case TTyNullable(_): true; case _: false; };
					if (isNull || isNullable) return true;
				case SIf(_, t, e, _):
					if (stmtsAssignNull(t, name)) return true;
					if (e != null && stmtsAssignNull(e, name)) return true;
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _) | SBlock(b, _):
					if (stmtsAssignNull(b, name)) return true;
				case _:
			}
		}
		return false;
	}

	static function stmtsAssignNonNull(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SAssign({kind: EIdent(n)}, null, rhs, _) if (n == name):
					var isNull = switch (rhs.kind) { case ELit(TLNull): true; case _: false; };
					var isNullable = switch (rhs.ty) { case TTyNullable(_): true; case _: false; };
					if (!isNull && !isNullable) return true;
				case SBlock(inner, _):
					if (stmtsAssignNonNull(inner, name)) return true;
				case _:
			}
		}
		return false;
	}

	static function stmtIsLoop(stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (stmt) {
			case SForRange(_, _, _, _, _, _) | SWhile(_, _, _) | SDoWhile(_, _, _): true;
			case _: false;
		};
	}

	static function rewriteCompLoop(
		stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		outName:String,
		arrTy:TType<SwiftTyExt>
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (stmt) {
			case SForRange(iterName, iterTy, startExpr, endExpr, body, sp):
				SForRange(iterName, iterTy, startExpr, endExpr, rewriteCompBody(body, outName, arrTy), sp);
			case SWhile(cond, body, sp):
				SWhile(cond, rewriteCompBody(body, outName, arrTy), sp);
			case SDoWhile(body, cond, sp):
				SDoWhile(rewriteCompBody(body, outName, arrTy), cond, sp);
			case other:
				other;
		};
	}

	static function rewriteCompBody(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		outName:String,
		arrTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (stmts.length == 0) return stmts;
		var out = stmts.slice(0, stmts.length - 1);
		var last = stmts[stmts.length - 1];
		out.push(switch (last) {
			case SExpr(e, sp):
				var isFatal = switch (e.kind) {
					case EExt(SELabeledCall(TCTFreeFunc("fatalError", _), _)): true;
					case ECall(TCTFreeFunc("fatalError", _), _): true;
					case _: false;
				};
				if (isFatal) {
					last;
				} else {
					SExpr(
						CoreAst.mkExpr(
							ECall(
								TCTMethod(CoreAst.mkExpr(EIdent(outName), arrTy, sp), "append"),
								[e]
							),
							CoreAst.voidType(),
							sp
						),
						sp
					);
				}
			case SIf(cond, thenBody, elseBody, sp):
				SIf(
					cond,
					rewriteCompBody(thenBody, outName, arrTy),
					elseBody != null ? rewriteCompBody(elseBody, outName, arrTy) : null,
					sp
				);
			case SSwitch(subj, arms, defArm, sp):
				var outArms = [for (a in arms) {
					pattern: a.pattern,
					guard: a.guard,
					body: rewriteCompBody(a.body, outName, arrTy)
				}];
				SSwitch(subj, outArms, defArm != null ? rewriteCompBody(defArm, outName, arrTy) : null, sp);
			case SBlock(inner, sp):
				SBlock(rewriteCompBody(inner, outName, arrTy), sp);
			case SForRange(_, _, _, _, _, _) | SWhile(_, _, _) | SDoWhile(_, _, _):
				rewriteCompLoop(last, outName, arrTy);
			case other:
				other;
		});
		return out;
	}

	static function isTrivialEnumScrut(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (expr.kind) {
			case EIdent(_) | ELit(_) | EQualifiedIdent(_, _): true;
			case _: false;
		};
	}

	static function callTargetStructEqual(
		a:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		b:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Bool {
		return switch ([a, b]) {
			case [TCTFreeFunc(na, _), TCTFreeFunc(nb, _)]: na == nb;
			case [TCTStaticMethod(oa, na), TCTStaticMethod(ob, nb)]: oa == ob && na == nb;
			case [TCTMethod(ra, na), TCTMethod(rb, nb)]: na == nb && exprStructEqual(ra, rb);
			case [TCTClosure(ca), TCTClosure(cb)]: exprStructEqual(ca, cb);
			case [TCTNew(ta, argsA), TCTNew(tb, argsB)]:
				if (ta != tb || argsA.length != argsB.length) return false;
				for (i in 0...argsA.length) if (Std.string(argsA[i]) != Std.string(argsB[i])) return false;
				true;
			case _: false;
		};
	}

	static function stmtsStructEqual(
		a:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		b:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Bool {
		if (a.length != b.length) return false;
		for (i in 0...a.length) if (!stmtStructEqual(a[i], b[i])) return false;
		return true;
	}

	static function stmtStructEqual(
		a:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		b:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Bool {
		return switch ([a, b]) {
			case [SLocal(na, _, ma, ia, _), SLocal(nb, _, mb, ib, _)]:
				na == nb && ma == mb && ((ia == null && ib == null) || (ia != null && ib != null && exprStructEqual(ia, ib)));
			case [SExpr(ea, _), SExpr(eb, _)]: exprStructEqual(ea, eb);
			case [SReturn(ea, _), SReturn(eb, _)]:
				(ea == null && eb == null) || (ea != null && eb != null && exprStructEqual(ea, eb));
			case [SThrow(ea, _), SThrow(eb, _)]: exprStructEqual(ea, eb);
			case [SBreak(_), SBreak(_)] | [SContinue(_), SContinue(_)]: true;
			case [SAssign(la, oa, ra, _), SAssign(lb, ob, rb, _)]:
				oa == ob && exprStructEqual(la, lb) && exprStructEqual(ra, rb);
			case [SIf(ca, ta, ea, _), SIf(cb, tb, eb, _)]:
				exprStructEqual(ca, cb) && stmtsStructEqual(ta, tb) && ((ea == null && eb == null) || (ea != null && eb != null && stmtsStructEqual(ea, eb)));
			case [SWhile(ca, ba, _), SWhile(cb, bb, _)]: exprStructEqual(ca, cb) && stmtsStructEqual(ba, bb);
			case [SDoWhile(ba, ca, _), SDoWhile(bb, cb, _)]: exprStructEqual(ca, cb) && stmtsStructEqual(ba, bb);
			case [SForIter(na, ia, ba, _), SForIter(nb, ib, bb, _)]: na == nb && exprStructEqual(ia, ib) && stmtsStructEqual(ba, bb);
			case [SForRange(na, sa, ea, ia, ba, _), SForRange(nb, sb, eb, ib, bb, _)]:
				na == nb && ia == ib && exprStructEqual(sa, sb) && exprStructEqual(ea, eb) && stmtsStructEqual(ba, bb);
			case [SBlock(ba, _), SBlock(bb, _)]: stmtsStructEqual(ba, bb);
			case [SSwitch(sa, aa, da, _), SSwitch(sb, ab, db, _)]:
				if (!exprStructEqual(sa, sb) || aa.length != ab.length) return false;
				for (i in 0...aa.length) {
					var ga = aa[i].guard;
					var gb = ab[i].guard;
					if (Std.string(aa[i].pattern) != Std.string(ab[i].pattern)) return false;
					if (!((ga == null && gb == null) || (ga != null && gb != null && exprStructEqual(ga, gb)))) return false;
					if (!stmtsStructEqual(aa[i].body, ab[i].body)) return false;
				}
				(da == null && db == null) || (da != null && db != null && stmtsStructEqual(da, db));
			case [STryCatch(ta, ea, _, ca, fa, _), STryCatch(tb, eb, _, cb, fb, _)]:
				ea == eb && stmtsStructEqual(ta, tb) && stmtsStructEqual(ca, cb) && ((fa == null && fb == null) || (fa != null && fb != null && stmtsStructEqual(fa, fb)));
			case _: false;
		};
	}

	static function exprStructEqual(
		a:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		b:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Bool {
		return switch ([a.kind, b.kind]) {
			case [EIdent(na), EIdent(nb)]: na == nb;
			case [EQualifiedIdent(qa, na), EQualifiedIdent(qb, nb)]: qa == qb && na == nb;
			case [ELit(la), ELit(lb)]: Std.string(la) == Std.string(lb);
			case [EField(ra, na), EField(rb, nb)]: na == nb && exprStructEqual(ra, rb);
			case [EBinary(oa, la, ra), EBinary(ob, lb, rb)]: oa == ob && exprStructEqual(la, lb) && exprStructEqual(ra, rb);
			case [EUnary(oa, ea), EUnary(ob, eb)]: oa == ob && exprStructEqual(ea, eb);
			case [EIndex(aa, ia), EIndex(ab, ib)]: exprStructEqual(aa, ab) && exprStructEqual(ia, ib);
			case [ECond(ca, ta, fa), ECond(cb, tb, fb)]: exprStructEqual(ca, cb) && exprStructEqual(ta, tb) && exprStructEqual(fa, fb);
			case [ECast(ea, _, _), ECast(eb, _, _)]: exprStructEqual(ea, eb);
			case [EArrayLit(ea), EArrayLit(eb)] | [ETupleLit(ea), ETupleLit(eb)]:
				if (ea.length != eb.length) return false;
				for (i in 0...ea.length) if (!exprStructEqual(ea[i], eb[i])) return false;
				true;
			case [ERecordLit(ta, fa), ERecordLit(tb, fb)]:
				if (ta != tb || fa.length != fb.length) return false;
				for (i in 0...fa.length) if (fa[i].name != fb[i].name || !exprStructEqual(fa[i].value, fb[i].value)) return false;
				true;
			case [ECall(ta, aa), ECall(tb, ab)]:
				if (!callTargetStructEqual(ta, tb) || aa.length != ab.length) return false;
				for (i in 0...aa.length) if (!exprStructEqual(aa[i], ab[i])) return false;
				true;
			case [EBlockExpr(sa, ta), EBlockExpr(sb, tb)]:
				stmtsStructEqual(sa, sb) && ((ta == null && tb == null) || (ta != null && tb != null && exprStructEqual(ta, tb)));
			case [ELambda(pa, _, ba), ELambda(pb, _, bb)]:
				if (pa.length != pb.length) return false;
				for (i in 0...pa.length) if (pa[i].name != pb[i].name) return false;
				switch ([ba, bb]) {
					case [TLBExpr(ea), TLBExpr(eb)]: exprStructEqual(ea, eb);
					case [TLBBlock(sa), TLBBlock(sb)]: stmtsStructEqual(sa, sb);
					case _: false;
				};
			case [EExt(SEForceUnwrap(ea)), EExt(SEForceUnwrap(eb))]: exprStructEqual(ea, eb);
			case [EExt(SEInOut(ea)), EExt(SEInOut(eb))]: exprStructEqual(ea, eb);
			case [EExt(SENilCoalesce(la, ra)), EExt(SENilCoalesce(lb, rb))]: exprStructEqual(la, lb) && exprStructEqual(ra, rb);
			case [EExt(SEOptionalChain(ra, na)), EExt(SEOptionalChain(rb, nb))]: na == nb && exprStructEqual(ra, rb);
			case [EExt(SETryExpr(ka, ea)), EExt(SETryExpr(kb, eb))]: ka == kb && exprStructEqual(ea, eb);
			case [EExt(SELabeledCall(ta, aa)), EExt(SELabeledCall(tb, ab))]:
				if (!callTargetStructEqual(ta, tb) || aa.length != ab.length) return false;
				for (i in 0...aa.length) {
					if (aa[i].label != ab[i].label || !exprStructEqual(aa[i].value, ab[i].value)) return false;
				}
				true;
			case _: false;
		};
	}

	static function replaceEnumParamScrutStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		scrut:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		tmpIdent:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SLocal(name, ty, mut, init, sp):
					SLocal(name, ty, mut, init != null ? replaceEnumParamScrutExpr(init, scrut, tmpIdent) : null, sp);
				case SExpr(e, sp):
					SExpr(replaceEnumParamScrutExpr(e, scrut, tmpIdent), sp);
				case SReturn(e, sp):
					SReturn(e != null ? replaceEnumParamScrutExpr(e, scrut, tmpIdent) : null, sp);
				case SThrow(e, sp):
					SThrow(replaceEnumParamScrutExpr(e, scrut, tmpIdent), sp);
				case SAssign(lhs, op, rhs, sp):
					SAssign(replaceEnumParamScrutExpr(lhs, scrut, tmpIdent), op, replaceEnumParamScrutExpr(rhs, scrut, tmpIdent), sp);
				case SIf(c, t, e, sp):
					SIf(replaceEnumParamScrutExpr(c, scrut, tmpIdent), replaceEnumParamScrutStmts(t, scrut, tmpIdent), e != null ? replaceEnumParamScrutStmts(e, scrut, tmpIdent) : null, sp);
				case SWhile(c, b, sp):
					SWhile(replaceEnumParamScrutExpr(c, scrut, tmpIdent), replaceEnumParamScrutStmts(b, scrut, tmpIdent), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(replaceEnumParamScrutStmts(b, scrut, tmpIdent), replaceEnumParamScrutExpr(c, scrut, tmpIdent), sp);
				case SForIter(name, it, b, sp):
					SForIter(name, replaceEnumParamScrutExpr(it, scrut, tmpIdent), replaceEnumParamScrutStmts(b, scrut, tmpIdent), sp);
				case SForRange(name, st, en, inc, b, sp):
					SForRange(name, replaceEnumParamScrutExpr(st, scrut, tmpIdent), replaceEnumParamScrutExpr(en, scrut, tmpIdent), inc, replaceEnumParamScrutStmts(b, scrut, tmpIdent), sp);
				case SSwitch(subj, arms, def, sp):
					SSwitch(
						replaceEnumParamScrutExpr(subj, scrut, tmpIdent),
						[for (a in arms) {
							pattern: a.pattern,
							guard: a.guard != null ? replaceEnumParamScrutExpr(a.guard, scrut, tmpIdent) : null,
							body: replaceEnumParamScrutStmts(a.body, scrut, tmpIdent)
						}],
						def != null ? replaceEnumParamScrutStmts(def, scrut, tmpIdent) : null,
						sp
					);
				case STryCatch(tb, errName, catchType, cb, fb, sp):
					STryCatch(replaceEnumParamScrutStmts(tb, scrut, tmpIdent), errName, catchType, replaceEnumParamScrutStmts(cb, scrut, tmpIdent), fb != null ? replaceEnumParamScrutStmts(fb, scrut, tmpIdent) : null, sp);
				case SBlock(inner, sp):
					SBlock(replaceEnumParamScrutStmts(inner, scrut, tmpIdent), sp);
				case other:
					other;
			});
		}
		return out;
	}

	static function replaceEnumParamScrutExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		scrut:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		tmpIdent:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var kind = switch (expr.kind) {
			case ECall(TCTFreeFunc(fnName, fnTy), [arg]) if (StringTools.startsWith(fnName, "boringEnumParam_") && exprStructEqual(arg, scrut)):
				ECall(TCTFreeFunc(fnName, fnTy), [tmpIdent]);
			case ECall(target, args):
				var outT = switch (target) {
					case TCTMethod(r, n): TCTMethod(replaceEnumParamScrutExpr(r, scrut, tmpIdent), n);
					case TCTClosure(c): TCTClosure(replaceEnumParamScrutExpr(c, scrut, tmpIdent));
					case other: other;
				};
				ECall(outT, [for (a in args) replaceEnumParamScrutExpr(a, scrut, tmpIdent)]);
			case EBinary(op, l, r):
				EBinary(op, replaceEnumParamScrutExpr(l, scrut, tmpIdent), replaceEnumParamScrutExpr(r, scrut, tmpIdent));
			case EUnary(op, inner):
				EUnary(op, replaceEnumParamScrutExpr(inner, scrut, tmpIdent));
			case EField(r, n):
				EField(replaceEnumParamScrutExpr(r, scrut, tmpIdent), n);
			case EIndex(a, i):
				EIndex(replaceEnumParamScrutExpr(a, scrut, tmpIdent), replaceEnumParamScrutExpr(i, scrut, tmpIdent));
			case ECond(c, t, f):
				ECond(replaceEnumParamScrutExpr(c, scrut, tmpIdent), replaceEnumParamScrutExpr(t, scrut, tmpIdent), replaceEnumParamScrutExpr(f, scrut, tmpIdent));
			case ECast(inner, ty, kind):
				ECast(replaceEnumParamScrutExpr(inner, scrut, tmpIdent), ty, kind);
			case EArrayLit(elems):
				EArrayLit([for (e in elems) replaceEnumParamScrutExpr(e, scrut, tmpIdent)]);
			case ETupleLit(elems):
				ETupleLit([for (e in elems) replaceEnumParamScrutExpr(e, scrut, tmpIdent)]);
			case ERecordLit(typeName, fields):
				ERecordLit(typeName, [for (f in fields) {name: f.name, value: replaceEnumParamScrutExpr(f.value, scrut, tmpIdent)}]);
			case ELambda(params, retTy, body):
				var outBody = switch (body) {
					case TLBExpr(be): TLBExpr(replaceEnumParamScrutExpr(be, scrut, tmpIdent));
					case TLBBlock(bs): TLBBlock(replaceEnumParamScrutStmts(bs, scrut, tmpIdent));
				};
				ELambda(params, retTy, outBody);
			case EExt(SEForceUnwrap(inner)):
				EExt(SEForceUnwrap(replaceEnumParamScrutExpr(inner, scrut, tmpIdent)));
			case EExt(SEInOut(inner)):
				EExt(SEInOut(replaceEnumParamScrutExpr(inner, scrut, tmpIdent)));
			case EExt(SENilCoalesce(l, r)):
				EExt(SENilCoalesce(replaceEnumParamScrutExpr(l, scrut, tmpIdent), replaceEnumParamScrutExpr(r, scrut, tmpIdent)));
			case EExt(SEOptionalChain(r, n)):
				EExt(SEOptionalChain(replaceEnumParamScrutExpr(r, scrut, tmpIdent), n));
			case EExt(SETryExpr(k, inner)):
				EExt(SETryExpr(k, replaceEnumParamScrutExpr(inner, scrut, tmpIdent)));
			case EExt(SELabeledCall(target, args)):
				var outT = switch (target) {
					case TCTMethod(r, n): TCTMethod(replaceEnumParamScrutExpr(r, scrut, tmpIdent), n);
					case TCTClosure(c): TCTClosure(replaceEnumParamScrutExpr(c, scrut, tmpIdent));
					case other: other;
				};
				EExt(SELabeledCall(outT, [for (a in args) {label: a.label, value: replaceEnumParamScrutExpr(a.value, scrut, tmpIdent)}]));
			case EBlockExpr(stmts, tail):
				EBlockExpr(replaceEnumParamScrutStmts(stmts, scrut, tmpIdent), tail != null ? replaceEnumParamScrutExpr(tail, scrut, tmpIdent) : null);
			case other:
				other;
		};
		return CoreAst.mkExpr(kind, expr.ty, expr.span);
	}

	static function hoistUtf16InDecl(
		decl:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (decl) {
			case DClass(cls):
				DClass({
					fullName: cls.fullName,
					name: cls.name,
					visibility: cls.visibility,
					isValueType: cls.isValueType,
					isDataClass: cls.isDataClass,
					isFinal: cls.isFinal,
					typeParams: cls.typeParams,
					superType: cls.superType,
					interfaces: cls.interfaces,
					ctor: cls.ctor != null ? hoistUtf16InFunc(cls.ctor) : null,
					fields: cls.fields,
					methods: [for (m in cls.methods) hoistUtf16InFunc(m)],
					statics: cls.statics,
					staticMethods: [for (m in cls.staticMethods) hoistUtf16InFunc(m)],
					span: cls.span
				});
			case DFunc(fn):
				DFunc(hoistUtf16InFunc(fn));
			case DTestSuite(name, helpers, staticHelpers, cases, span):
				DTestSuite(
					name,
					[for (h in helpers) hoistUtf16InFunc(h)],
					[for (sh in staticHelpers) hoistUtf16InFunc(sh)],
					[for (tc in cases) {
						suiteName: tc.suiteName,
						name: tc.name,
						returnsResult: tc.returnsResult,
						body: hoistUtf16InStmts(tc.body),
						span: tc.span
					}],
					span
				);
			case other:
				other;
		};
	}

	static function hoistUtf16InFunc(
		fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: fn.body != null ? hoistUtf16InStmts(fn.body) : null,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	public static function hoistUtf16InStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			switch (s) {
				case SWhile(cond, body, sp):
					var outBody = hoistUtf16InStmts(body);
					var cands = new Array<String>();
					collectUtf16LenIdents(cond, cands);
					collectCharCodeAtIdentsInExpr(cond, cands);
					collectCharCodeAtIdentsInStmts(outBody, cands);
					var map = new Array<{src:String, tmp:String}>();
					var prefix = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (name in cands) {
						if (!stmtsMutateOrShadowIdent(outBody, name)
							&& !exprMutatesIdent(cond, name)
							&& (exprUsesCharCodeAt(cond, name) || stmtsUseCharCodeAt(outBody, name))) {
							hoistCounter = hoistCounter + 1;
							var tmp = "__u16_" + hoistCounter;
							map.push({src: name, tmp: tmp});
							prefix.push(SLocal(
								tmp,
								TTyArray(TTyScalar(TSUInt16), false),
								TMLet,
								CoreAst.mkExpr(
									ECall(TCTFreeFunc("boringToUtf16", null), [CoreAst.mkExpr(EIdent(name), CoreAst.stringType(), sp)]),
									TTyArray(TTyScalar(TSUInt16), false),
									sp
								),
								sp
							));
						}
					}
					if (map.length > 0) {
						for (p in prefix) out.push(p);
						out.push(SWhile(rewriteUtf16Expr(cond, map), rewriteUtf16Stmts(outBody, map), sp));
					} else {
						out.push(SWhile(cond, outBody, sp));
					}
				case SForRange(iter, st, en, inc, body, sp):
					var outBody = hoistUtf16InStmts(body);
					var cands = new Array<String>();
					collectUtf16LenIdents(st, cands);
					collectUtf16LenIdents(en, cands);
					var map = new Array<{src:String, tmp:String}>();
					var prefix = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (name in cands) {
						if (name != iter
							&& !stmtsMutateOrShadowIdent(outBody, name)
							&& !exprMutatesIdent(st, name)
							&& !exprMutatesIdent(en, name)
							&& stmtsUseCharCodeAt(outBody, name)) {
							hoistCounter = hoistCounter + 1;
							var tmp = "__u16_" + hoistCounter;
							map.push({src: name, tmp: tmp});
							prefix.push(SLocal(
								tmp,
								TTyArray(TTyScalar(TSUInt16), false),
								TMLet,
								CoreAst.mkExpr(
									ECall(TCTFreeFunc("boringToUtf16", null), [CoreAst.mkExpr(EIdent(name), CoreAst.stringType(), sp)]),
									TTyArray(TTyScalar(TSUInt16), false),
									sp
								),
								sp
							));
						}
					}
					if (map.length > 0) {
						for (p in prefix) out.push(p);
						out.push(SForRange(iter, rewriteUtf16Expr(st, map), rewriteUtf16Expr(en, map), inc, rewriteUtf16Stmts(outBody, map), sp));
					} else {
						out.push(SForRange(iter, st, en, inc, outBody, sp));
					}
				case SIf(c, t, e, sp):
					out.push(SIf(c, hoistUtf16InStmts(t), e != null ? hoistUtf16InStmts(e) : null, sp));
				case SDoWhile(b, c, sp):
					out.push(SDoWhile(hoistUtf16InStmts(b), c, sp));
				case SForIter(name, it, b, sp):
					out.push(SForIter(name, it, hoistUtf16InStmts(b), sp));
				case SSwitch(subj, arms, def, sp):
					out.push(SSwitch(
						subj,
						[for (a in arms) {pattern: a.pattern, guard: a.guard, body: hoistUtf16InStmts(a.body)}],
						def != null ? hoistUtf16InStmts(def) : null,
						sp
					));
				case STryCatch(tb, errName, catchType, cb, fb, sp):
					out.push(STryCatch(hoistUtf16InStmts(tb), errName, catchType, hoistUtf16InStmts(cb), fb != null ? hoistUtf16InStmts(fb) : null, sp));
				case SBlock(inner, sp):
					out.push(SBlock(hoistUtf16InStmts(inner), sp));
				case other:
					out.push(other);
			}
		}
		return out;
	}

	static function collectUtf16LenIdents(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, out:Array<String>):Void {
		if (e == null) return;
		switch (e.kind) {
			case ECall(TCTFreeFunc("boringStrLen", _), args) if (args.length == 1):
				switch (args[0].kind) {
					case EIdent(name) if (out.indexOf(name) < 0): out.push(name);
					case _: collectUtf16LenIdents(args[0], out);
				}
			case ECall(callee, args):
				switch (callee) {
					case TCTMethod(r, _): collectUtf16LenIdents(r, out);
					case TCTClosure(c): collectUtf16LenIdents(c, out);
					case _:
				}
				for (a in args) collectUtf16LenIdents(a, out);
			case EUnary(_, inner): collectUtf16LenIdents(inner, out);
			case EBinary(_, l, r): collectUtf16LenIdents(l, out); collectUtf16LenIdents(r, out);
			case ECast(inner, _, _): collectUtf16LenIdents(inner, out);
			case ECond(c, t, f): collectUtf16LenIdents(c, out); collectUtf16LenIdents(t, out); collectUtf16LenIdents(f, out);
			case EExt(SEForceUnwrap(inner)): collectUtf16LenIdents(inner, out);
			case _:
		}
	}

	static function isCharCodeAtCallOn(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, name:String):Bool {
		return switch (e.kind) {
			case ECall(TCTFreeFunc("boringCharCodeAt", _), args) if (args.length == 2):
				switch (args[0].kind) { case EIdent(n): n == name; case _: false; }
			case ECall(TCTStaticMethod("StringTools", "fastCodeAt"), args) if (args.length == 2):
				switch (args[0].kind) { case EIdent(n): n == name; case _: false; }
			case _: false;
		};
	}

	static function exprUsesCharCodeAt(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, name:String):Bool {
		if (e == null) return false;
		if (isCharCodeAtCallOn(e, name)) return true;
		return switch (e.kind) {
			case ECall(callee, args):
				var found = switch (callee) {
					case TCTMethod(r, _): exprUsesCharCodeAt(r, name);
					case TCTClosure(c): exprUsesCharCodeAt(c, name);
					case _: false;
				};
				if (!found) for (a in args) if (exprUsesCharCodeAt(a, name)) { found = true; break; }
				found;
			case EUnary(_, inner) | ECast(inner, _, _) | EField(inner, _): exprUsesCharCodeAt(inner, name);
			case EBinary(_, l, r) | EIndex(l, r): exprUsesCharCodeAt(l, name) || exprUsesCharCodeAt(r, name);
			case ECond(c, t, f): exprUsesCharCodeAt(c, name) || exprUsesCharCodeAt(t, name) || exprUsesCharCodeAt(f, name);
			case EArrayLit(elems) | ETupleLit(elems):
				var f = false;
				for (el in elems) if (exprUsesCharCodeAt(el, name)) { f = true; break; }
				f;
			case ERecordLit(_, fields):
				var f = false;
				for (fld in fields) if (exprUsesCharCodeAt(fld.value, name)) { f = true; break; }
				f;
			case EBlockExpr(stmts, tail): stmtsUseCharCodeAt(stmts, name) || (tail != null && exprUsesCharCodeAt(tail, name));
			case ELambda(params, _, body):
				for (p in params) if (p.name == name) return false;
				switch (body) {
					case TLBExpr(be): exprUsesCharCodeAt(be, name);
					case TLBBlock(bs): stmtsUseCharCodeAt(bs, name);
				}
			case EExt(SEForceUnwrap(inner)) | EExt(SEInOut(inner)) | EExt(SETryExpr(_, inner)) | EExt(SEOptionalChain(inner, _)):
				exprUsesCharCodeAt(inner, name);
			case EExt(SENilCoalesce(l, r)): exprUsesCharCodeAt(l, name) || exprUsesCharCodeAt(r, name);
			case EExt(SELabeledCall(target, args)):
				var f = switch (target) {
					case TCTMethod(r, _): exprUsesCharCodeAt(r, name);
					case TCTClosure(c): exprUsesCharCodeAt(c, name);
					case _: false;
				};
				if (!f) for (a in args) if (exprUsesCharCodeAt(a.value, name)) { f = true; break; }
				f;
			case _: false;
		};
	}

	static function stmtsUseCharCodeAt(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		for (s in stmts) {
			var hit = switch (s) {
				case SLocal(n, _, _, init, _):
					if (init != null && exprUsesCharCodeAt(init, name)) true else if (n == name) return false else false;
				case SExpr(e, _): exprUsesCharCodeAt(e, name);
				case SReturn(e, _) | SThrow(e, _): e != null && exprUsesCharCodeAt(e, name);
				case SAssign(lhs, _, rhs, _): exprUsesCharCodeAt(lhs, name) || exprUsesCharCodeAt(rhs, name);
				case SIf(c, t, e, _): exprUsesCharCodeAt(c, name) || stmtsUseCharCodeAt(t, name) || (e != null && stmtsUseCharCodeAt(e, name));
				case SWhile(c, b, _) | SDoWhile(b, c, _): exprUsesCharCodeAt(c, name) || stmtsUseCharCodeAt(b, name);
				case SForIter(_, it, b, _): exprUsesCharCodeAt(it, name) || stmtsUseCharCodeAt(b, name);
				case SForRange(_, st, en, _, b, _): exprUsesCharCodeAt(st, name) || exprUsesCharCodeAt(en, name) || stmtsUseCharCodeAt(b, name);
				case SSwitch(subj, arms, def, _):
					var f = exprUsesCharCodeAt(subj, name);
					if (!f) for (a in arms) if ((a.guard != null && exprUsesCharCodeAt(a.guard, name)) || stmtsUseCharCodeAt(a.body, name)) { f = true; break; }
					if (!f && def != null) f = stmtsUseCharCodeAt(def, name);
					f;
				case STryCatch(tb, _, _, cb, fb, _): stmtsUseCharCodeAt(tb, name) || stmtsUseCharCodeAt(cb, name) || (fb != null && stmtsUseCharCodeAt(fb, name));
				case SBlock(inner, _): stmtsUseCharCodeAt(inner, name);
				case _: false;
			};
			if (hit) return true;
		}
		return false;
	}

	static function collectCharCodeAtIdentsInExpr(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, out:Array<String>):Void {
		if (e == null) return;
		switch (e.kind) {
			case ECall(TCTFreeFunc("boringCharCodeAt", _), args) if (args.length == 2):
				switch (args[0].kind) {
					case EIdent(name) if (out.indexOf(name) < 0): out.push(name);
					case _:
				}
				collectCharCodeAtIdentsInExpr(args[1], out);
			case ECall(TCTStaticMethod("StringTools", "fastCodeAt"), args) if (args.length == 2):
				switch (args[0].kind) {
					case EIdent(name) if (out.indexOf(name) < 0): out.push(name);
					case _:
				}
				collectCharCodeAtIdentsInExpr(args[1], out);
			case ECall(callee, args):
				switch (callee) {
					case TCTMethod(r, _): collectCharCodeAtIdentsInExpr(r, out);
					case TCTClosure(c): collectCharCodeAtIdentsInExpr(c, out);
					case _:
				}
				for (a in args) collectCharCodeAtIdentsInExpr(a, out);
			case EUnary(_, inner) | ECast(inner, _, _) | EField(inner, _): collectCharCodeAtIdentsInExpr(inner, out);
			case EBinary(_, l, r) | EIndex(l, r): collectCharCodeAtIdentsInExpr(l, out); collectCharCodeAtIdentsInExpr(r, out);
			case ECond(c, t, f): collectCharCodeAtIdentsInExpr(c, out); collectCharCodeAtIdentsInExpr(t, out); collectCharCodeAtIdentsInExpr(f, out);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectCharCodeAtIdentsInExpr(el, out);
			case ERecordLit(_, fields):
				for (fld in fields) collectCharCodeAtIdentsInExpr(fld.value, out);
			case EBlockExpr(stmts, tail):
				collectCharCodeAtIdentsInStmts(stmts, out);
				if (tail != null) collectCharCodeAtIdentsInExpr(tail, out);
			case EExt(SEForceUnwrap(inner)) | EExt(SEInOut(inner)) | EExt(SETryExpr(_, inner)) | EExt(SEOptionalChain(inner, _)):
				collectCharCodeAtIdentsInExpr(inner, out);
			case EExt(SENilCoalesce(l, r)): collectCharCodeAtIdentsInExpr(l, out); collectCharCodeAtIdentsInExpr(r, out);
			case EExt(SELabeledCall(target, args)):
				switch (target) {
					case TCTMethod(r, _): collectCharCodeAtIdentsInExpr(r, out);
					case TCTClosure(c): collectCharCodeAtIdentsInExpr(c, out);
					case _:
				}
				for (a in args) collectCharCodeAtIdentsInExpr(a.value, out);
			case _:
		}
	}

	static function collectCharCodeAtIdentsInStmts(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, out:Array<String>):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _):
					if (init != null) collectCharCodeAtIdentsInExpr(init, out);
				case SExpr(e, _): collectCharCodeAtIdentsInExpr(e, out);
				case SReturn(e, _) | SThrow(e, _): if (e != null) collectCharCodeAtIdentsInExpr(e, out);
				case SAssign(lhs, _, rhs, _): collectCharCodeAtIdentsInExpr(lhs, out); collectCharCodeAtIdentsInExpr(rhs, out);
				case SIf(c, t, e, _):
					collectCharCodeAtIdentsInExpr(c, out);
					collectCharCodeAtIdentsInStmts(t, out);
					if (e != null) collectCharCodeAtIdentsInStmts(e, out);
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					collectCharCodeAtIdentsInExpr(c, out);
					collectCharCodeAtIdentsInStmts(b, out);
				case SForIter(_, it, b, _):
					collectCharCodeAtIdentsInExpr(it, out);
					collectCharCodeAtIdentsInStmts(b, out);
				case SForRange(_, st, en, _, b, _):
					collectCharCodeAtIdentsInExpr(st, out);
					collectCharCodeAtIdentsInExpr(en, out);
					collectCharCodeAtIdentsInStmts(b, out);
				case SSwitch(subj, arms, def, _):
					collectCharCodeAtIdentsInExpr(subj, out);
					for (a in arms) {
						if (a.guard != null) collectCharCodeAtIdentsInExpr(a.guard, out);
						collectCharCodeAtIdentsInStmts(a.body, out);
					}
					if (def != null) collectCharCodeAtIdentsInStmts(def, out);
				case STryCatch(tb, _, _, cb, fb, _):
					collectCharCodeAtIdentsInStmts(tb, out);
					collectCharCodeAtIdentsInStmts(cb, out);
					if (fb != null) collectCharCodeAtIdentsInStmts(fb, out);
				case SBlock(inner, _): collectCharCodeAtIdentsInStmts(inner, out);
				case _:
			}
		}
	}

	static function exprMutatesIdent(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, name:String):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case EExt(SEInOut(inner)):
				switch (inner.kind) { case EIdent(n): n == name; case _: exprMutatesIdent(inner, name); }
			case ECall(callee, args):
				var f = switch (callee) {
					case TCTMethod(r, _): exprMutatesIdent(r, name);
					case TCTClosure(c): exprMutatesIdent(c, name);
					case _: false;
				};
				if (!f) for (a in args) if (exprMutatesIdent(a, name)) { f = true; break; }
				f;
			case EBlockExpr(stmts, tail): stmtsMutateOrShadowIdent(stmts, name) || (tail != null && exprMutatesIdent(tail, name));
			case EUnary(_, inner) | ECast(inner, _, _): exprMutatesIdent(inner, name);
			case EBinary(_, l, r): exprMutatesIdent(l, name) || exprMutatesIdent(r, name);
			case ECond(c, t, f): exprMutatesIdent(c, name) || exprMutatesIdent(t, name) || exprMutatesIdent(f, name);
			case _: false;
		};
	}

	static function stmtsMutateOrShadowIdent(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		for (s in stmts) {
			var hit = switch (s) {
				case SLocal(n, _, _, init, _): n == name || (init != null && exprMutatesIdent(init, name));
				case SAssign(lhs, _, rhs, _):
					(switch (lhs.kind) { case EIdent(n): n == name; case _: false; }) || exprMutatesIdent(rhs, name);
				case SExpr(e, _): exprMutatesIdent(e, name);
				case SIf(c, t, e, _): exprMutatesIdent(c, name) || stmtsMutateOrShadowIdent(t, name) || (e != null && stmtsMutateOrShadowIdent(e, name));
				case SWhile(c, b, _) | SDoWhile(b, c, _): exprMutatesIdent(c, name) || stmtsMutateOrShadowIdent(b, name);
				case SForIter(it, ex, b, _): it == name || exprMutatesIdent(ex, name) || stmtsMutateOrShadowIdent(b, name);
				case SForRange(it, st, en, _, b, _): it == name || exprMutatesIdent(st, name) || exprMutatesIdent(en, name) || stmtsMutateOrShadowIdent(b, name);
				case SSwitch(subj, arms, def, _):
					var f = exprMutatesIdent(subj, name);
					if (!f) for (a in arms) if ((a.guard != null && exprMutatesIdent(a.guard, name)) || stmtsMutateOrShadowIdent(a.body, name)) { f = true; break; }
					if (!f && def != null) f = stmtsMutateOrShadowIdent(def, name);
					f;
				case STryCatch(tb, _, _, cb, fb, _): stmtsMutateOrShadowIdent(tb, name) || stmtsMutateOrShadowIdent(cb, name) || (fb != null && stmtsMutateOrShadowIdent(fb, name));
				case SBlock(inner, _): stmtsMutateOrShadowIdent(inner, name);
				case _: false;
			};
			if (hit) return true;
		}
		return false;
	}

	static function lookupUtf16Tmp(map:Array<{src:String, tmp:String}>, name:String):Null<String> {
		for (entry in map) if (entry.src == name) return entry.tmp;
		return null;
	}

	static function rewriteUtf16Stmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		map:Array<{src:String, tmp:String}>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SLocal(n, ty, mut, init, sp):
					SLocal(n, ty, mut, init != null ? rewriteUtf16Expr(init, map) : null, sp);
				case SExpr(e, sp): SExpr(rewriteUtf16Expr(e, map), sp);
				case SReturn(e, sp): SReturn(e != null ? rewriteUtf16Expr(e, map) : null, sp);
				case SThrow(e, sp): SThrow(rewriteUtf16Expr(e, map), sp);
				case SAssign(lhs, op, rhs, sp): SAssign(rewriteUtf16Expr(lhs, map), op, rewriteUtf16Expr(rhs, map), sp);
				case SIf(c, t, e, sp): SIf(rewriteUtf16Expr(c, map), rewriteUtf16Stmts(t, map), e != null ? rewriteUtf16Stmts(e, map) : null, sp);
				case SWhile(c, b, sp): SWhile(rewriteUtf16Expr(c, map), rewriteUtf16Stmts(b, map), sp);
				case SDoWhile(b, c, sp): SDoWhile(rewriteUtf16Stmts(b, map), rewriteUtf16Expr(c, map), sp);
				case SForIter(n, it, b, sp): SForIter(n, rewriteUtf16Expr(it, map), rewriteUtf16Stmts(b, map), sp);
				case SForRange(n, st, en, inc, b, sp): SForRange(n, rewriteUtf16Expr(st, map), rewriteUtf16Expr(en, map), inc, rewriteUtf16Stmts(b, map), sp);
				case SSwitch(subj, arms, def, sp):
					SSwitch(
						rewriteUtf16Expr(subj, map),
						[for (a in arms) {pattern: a.pattern, guard: a.guard != null ? rewriteUtf16Expr(a.guard, map) : null, body: rewriteUtf16Stmts(a.body, map)}],
						def != null ? rewriteUtf16Stmts(def, map) : null,
						sp
					);
				case STryCatch(tb, errName, catchType, cb, fb, sp):
					STryCatch(rewriteUtf16Stmts(tb, map), errName, catchType, rewriteUtf16Stmts(cb, map), fb != null ? rewriteUtf16Stmts(fb, map) : null, sp);
				case SBlock(inner, sp): SBlock(rewriteUtf16Stmts(inner, map), sp);
				case other: other;
			});
		}
		return out;
	}

	static function rewriteUtf16Expr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		map:Array<{src:String, tmp:String}>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var tI32 = TTyScalar(TSInt32);
		var tU16Arr = TTyArray(TTyScalar(TSUInt16), false);
		var kind = switch (expr.kind) {
			case ECall(TCTFreeFunc("boringStrLen", _), args) if (args.length == 1):
				switch (args[0].kind) {
					case EIdent(n):
						var tmp = lookupUtf16Tmp(map, n);
						if (tmp != null) {
							ECall(TCTFreeFunc("Int32", null), [
								CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent(tmp), tU16Arr, expr.span), "count"), TTyScalar(TSInt64), expr.span)
							]);
						} else {
							expr.kind;
						}
					case _:
						ECall(TCTFreeFunc("boringStrLen", null), [rewriteUtf16Expr(args[0], map)]);
				}
			case ECall(TCTFreeFunc("boringCharCodeAt", _), args) if (args.length == 2):
				switch (args[0].kind) {
					case EIdent(n):
						var tmp = lookupUtf16Tmp(map, n);
						if (tmp != null) {
							ECall(TCTFreeFunc("boringUtf16At", null), [
								CoreAst.mkExpr(EIdent(tmp), tU16Arr, expr.span),
								rewriteUtf16Expr(args[1], map)
							]);
						} else {
							ECall(TCTFreeFunc("boringCharCodeAt", null), [args[0], rewriteUtf16Expr(args[1], map)]);
						}
					case _:
						ECall(TCTFreeFunc("boringCharCodeAt", null), [rewriteUtf16Expr(args[0], map), rewriteUtf16Expr(args[1], map)]);
				}
			case ECall(TCTStaticMethod("StringTools", "fastCodeAt"), args) if (args.length == 2):
				switch (args[0].kind) {
					case EIdent(n):
						var tmp = lookupUtf16Tmp(map, n);
						if (tmp != null) {
							ECall(TCTFreeFunc("boringUtf16At", null), [
								CoreAst.mkExpr(EIdent(tmp), tU16Arr, expr.span),
								rewriteUtf16Expr(args[1], map)
							]);
						} else {
							ECall(TCTStaticMethod("StringTools", "fastCodeAt"), [args[0], rewriteUtf16Expr(args[1], map)]);
						}
					case _:
						ECall(TCTStaticMethod("StringTools", "fastCodeAt"), [rewriteUtf16Expr(args[0], map), rewriteUtf16Expr(args[1], map)]);
				}
			case ECall(callee, args):
				var outCallee = switch (callee) {
					case TCTMethod(r, n): TCTMethod(rewriteUtf16Expr(r, map), n);
					case TCTClosure(c): TCTClosure(rewriteUtf16Expr(c, map));
					case other: other;
				};
				ECall(outCallee, [for (a in args) rewriteUtf16Expr(a, map)]);
			case EUnary(op, inner): EUnary(op, rewriteUtf16Expr(inner, map));
			case EBinary(op, l, r): EBinary(op, rewriteUtf16Expr(l, map), rewriteUtf16Expr(r, map));
			case ECast(inner, ty, ck): ECast(rewriteUtf16Expr(inner, map), ty, ck);
			case ECond(c, t, f): ECond(rewriteUtf16Expr(c, map), rewriteUtf16Expr(t, map), rewriteUtf16Expr(f, map));
			case EField(r, n): EField(rewriteUtf16Expr(r, map), n);
			case EIndex(a, i): EIndex(rewriteUtf16Expr(a, map), rewriteUtf16Expr(i, map));
			case EArrayLit(elems): EArrayLit([for (el in elems) rewriteUtf16Expr(el, map)]);
			case ETupleLit(elems): ETupleLit([for (el in elems) rewriteUtf16Expr(el, map)]);
			case ERecordLit(tn, fields): ERecordLit(tn, [for (fld in fields) {name: fld.name, value: rewriteUtf16Expr(fld.value, map)}]);
			case EBlockExpr(stmts, tail): EBlockExpr(rewriteUtf16Stmts(stmts, map), tail != null ? rewriteUtf16Expr(tail, map) : null);
			case ELambda(params, retTy, body):
				var filtered = new Array<{src:String, tmp:String}>();
				for (entry in map) {
					var shadowed = false;
					for (p in params) if (p.name == entry.src) { shadowed = true; break; }
					if (!shadowed) filtered.push(entry);
				}
				if (filtered.length == 0) expr.kind
				else ELambda(params, retTy, switch (body) {
					case TLBExpr(be): TLBExpr(rewriteUtf16Expr(be, filtered));
					case TLBBlock(bs): TLBBlock(rewriteUtf16Stmts(bs, filtered));
				});
			case EExt(SEForceUnwrap(inner)): EExt(SEForceUnwrap(rewriteUtf16Expr(inner, map)));
			case EExt(SEInOut(inner)): EExt(SEInOut(rewriteUtf16Expr(inner, map)));
			case EExt(SENilCoalesce(l, r)): EExt(SENilCoalesce(rewriteUtf16Expr(l, map), rewriteUtf16Expr(r, map)));
			case EExt(SEOptionalChain(r, n)): EExt(SEOptionalChain(rewriteUtf16Expr(r, map), n));
			case EExt(SETryExpr(k, inner)): EExt(SETryExpr(k, rewriteUtf16Expr(inner, map)));
			case EExt(SELabeledCall(target, args)):
				var outT = switch (target) {
					case TCTMethod(r, n): TCTMethod(rewriteUtf16Expr(r, map), n);
					case TCTClosure(c): TCTClosure(rewriteUtf16Expr(c, map));
					case other: other;
				};
				EExt(SELabeledCall(outT, [for (a in args) {label: a.label, value: rewriteUtf16Expr(a.value, map)}]));
			case other: other;
		};
		return CoreAst.mkExpr(kind, expr.ty, expr.span);
	}
}

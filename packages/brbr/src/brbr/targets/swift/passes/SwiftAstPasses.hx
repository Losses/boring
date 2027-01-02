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
	static var forwardedArrayWritebacks:Array<{cls:String, method:String, isStatic:Bool, paramName:String, ctxName:String, fieldName:String, ty:TType<SwiftTyExt>}> = [];
	static var valueTypeNames:Array<String> = [];
	static var floatMethodParams:Array<{cls:String, method:String, isStatic:Bool, params:Array<TType<SwiftTyExt>>, defaults:Array<Null<IrExpr>>}> = [];
	static var nullReturnMethods:Array<{cls:String, method:String, isStatic:Bool}> = [];
	static var nullableStaticFields:Array<{cls:String, field:String}> = [];
	static var nullableInstanceFields:Array<{cls:String, field:String}> = [];
	static var staticMethodOwners:Array<{name:String, owner:String}> = [];
	static var implStaticMethods:Array<{cls:String, method:String}> = [];
	static var classStaticMethods:Array<{cls:String, method:String}> = [];
	static var enumCaseOwners:Array<{name:String, owner:String}> = [];
	static var enumVariantTable:Array<{owner:String, variant:String}> = [];
	static var payloadEnumOwners:Array<String> = [];
	static var nullaryEnumVariants:Array<{owner:String, variant:String}> = [];
	static var nextEnumScrutId:Int = 0;

	static function isNullableStaticField(cls:String, field:String):Bool {
		for (e in nullableStaticFields) {
			if (e.cls == cls && e.field == field) return true;
		}
		return false;
	}

	static function isNullableInstanceField(cls:String, field:String):Bool {
		for (entry in nullableInstanceFields) {
			if (entry.cls == cls && entry.field == field) return true;
		}
		return false;
	}

	static function isExprFieldNullable(recv:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, field:String, exprTy:TType<SwiftTyExt>):Bool {
		if (isNullableTy(exprTy)) return true;
		var rCls = extractNamedType(recv.ty);
		return rCls != null && isNullableInstanceField(rCls, field);
	}

	static function collectNullableStaticFields(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		nullableStaticFields = [];
		nullableInstanceFields = [];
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
							} else if (!f.isStatic && isNullableTy(f.ty)) {
								nullableInstanceFields.push({cls: cls.name, field: f.name});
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
		payloadEnumOwners = [];
		nullaryEnumVariants = [];
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DEnum(en) | DExt(SDIndirectEnum(en)):
						var hasPayload = en.isIndirect;
						for (v in en.variants) {
							registerEnumCaseOwner(v.name, en.name);
							enumVariantTable.push({owner: en.name, variant: v.name});
							if (v.fields.length > 0) {
								hasPayload = true;
							} else {
								nullaryEnumVariants.push({owner: en.name, variant: v.name});
							}
						}
						if (hasPayload && payloadEnumOwners.indexOf(en.name) < 0) {
							payloadEnumOwners.push(en.name);
						}
					case _:
				}
			}
		}
	}

	static function enumShortNameOf(s:String):String {
		var d = s.lastIndexOf(".");
		return d >= 0 ? s.substr(d + 1) : s;
	}

	static function isNullaryPayloadEnumExpr(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		var owner:Null<String> = null;
		var variant:Null<String> = null;
		switch (e.kind) {
			case EQualifiedIdent(o, v) if (o != ""):
				owner = o;
				variant = v;
			case EField({kind: EIdent(o)}, v) if (o != ""):
				owner = o;
				variant = v;
			case _:
				return false;
		}
		var shortOwner = enumShortNameOf(owner);
		var isPayload = false;
		for (po in payloadEnumOwners) {
			if (po == owner || enumShortNameOf(po) == shortOwner) {
				isPayload = true;
				break;
			}
		}
		if (!isPayload) return false;
		for (nv in nullaryEnumVariants) {
			if ((nv.owner == owner || enumShortNameOf(nv.owner) == shortOwner) && nv.variant == variant) {
				return true;
			}
		}
		return false;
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
				var tNull = switch (t.kind) { case ELit(TLNull): true; case _: isTernaryWithNullBranch(t); };
				var eNull = switch (e.kind) { case ELit(TLNull): true; case _: isTernaryWithNullBranch(e); };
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
				if (m == "get" && args.length == 1 && (rCls == "SortedMapTable" || rCls == "SortedMapTableBuilder" || rCls == "Map" || rCls == "IntMap" || rCls == "StringMap" || rCls == "ObjectMap" || rCls == "HashMap" || rCls == "Dictionary")) {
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
			case EField(recv, nm) if (isExprFieldNullable(recv, nm, expr.ty)): true;
			case _: isNullableTy(expr.ty);
		};
	}

	static function defaultValueForSwiftType(
		ty:TType<SwiftTyExt>,
		span:IrSpan
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		return switch (ty) {
			case TTyScalar(TSInt8): CoreAst.mkExpr(ELit(TLInt("0", 8, true)), ty, span);
			case TTyScalar(TSInt16): CoreAst.mkExpr(ELit(TLInt("0", 16, true)), ty, span);
			case TTyScalar(TSInt32): CoreAst.mkExpr(ELit(TLInt("0", 32, true)), ty, span);
			case TTyScalar(TSInt64): CoreAst.mkExpr(ELit(TLInt("0", 64, true)), ty, span);
			case TTyScalar(TSUInt8): CoreAst.mkExpr(ELit(TLInt("0", 8, false)), ty, span);
			case TTyScalar(TSUInt16): CoreAst.mkExpr(ELit(TLInt("0", 16, false)), ty, span);
			case TTyScalar(TSUInt32): CoreAst.mkExpr(ELit(TLInt("0", 32, false)), ty, span);
			case TTyScalar(TSUInt64): CoreAst.mkExpr(ELit(TLInt("0", 64, false)), ty, span);
			case TTyFloat(bits, _): CoreAst.mkExpr(ELit(TLFloat("0.0", bits)), ty, span);
			case TTyScalar(TSBool): CoreAst.mkExpr(ELit(TLBool(false)), ty, span);
			case TTyScalar(TSString): CoreAst.mkExpr(ELit(TLString("")), ty, span);
			case TTyArray(_, _): CoreAst.mkExpr(EArrayLit([]), ty, span);
			case _: null;
		};
	}

	static function unwrapRecordFieldExpr(
		rval:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		targetTy:TType<SwiftTyExt>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return CoreAst.mkExpr(EExt(SEForceUnwrap(rval)), targetTy, rval.span);
	}

	static function ensureUnwrapped(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		switch (expr.kind) {
			case EExt(SEForceUnwrap(_)) | EExt(SENilCoalesce(_, _)): return expr;
			case _:
		}
		var innerTy = switch (expr.ty) {
			case TTyNullable(inner): inner;
			case _: expr.ty;
		};
		var unwrapped = CoreAst.mkExpr(EExt(SEForceUnwrap(expr)), innerTy, expr.span);
		return unwrapped;
	}
	static var narrowedNames:Array<String> = [];
	static var narrowedFields:Array<{recv:String, field:String}> = [];
	static var ternaryUnwrapNames:Array<{name:String, innerTy:TType<SwiftTyExt>}> = [];
	static var widenedPolyArrays:Array<{name:String, proto:String}> = [];
	static var classProtocols:Map<String, Array<String>> = new Map<String, Array<String>>();

	static function collectClassProtocols(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		classProtocols = new Map<String, Array<String>>();
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						var protos = new Array<String>();
						for (ifaceTy in cls.interfaces) {
							var iname = extractNamedType(ifaceTy);
							if (iname != null && protos.indexOf(iname) < 0) {
								protos.push(iname);
							}
						}
						if (protos.length > 0) {
							classProtocols.set(cls.name, protos);
							if (cls.fullName != null && cls.fullName.length > 0 && cls.fullName != cls.name) {
								classProtocols.set(cls.fullName, protos);
							}
						}
					case _:
				}
			}
		}
	}

	static function findCommonProtocol(classNames:Array<String>):Null<String> {
		if (classNames.length < 2) return null;
		var common:Null<Array<String>> = null;
		for (cn in classNames) {
			var protos = classProtocols.get(cn);
			if (protos == null || protos.length == 0) return null;
			if (common == null) {
				common = protos.copy();
			} else {
				common = [for (p in common) if (protos.indexOf(p) >= 0) p];
				if (common.length == 0) return null;
			}
		}
		if (common == null || common.length == 0) return null;
		return common[0];
	}

	static function lookupWidenedPolyArray(name:String):Null<String> {
		var i = widenedPolyArrays.length - 1;
		while (i >= 0) {
			if (widenedPolyArrays[i].name == name) return widenedPolyArrays[i].proto;
			i--;
		}
		return null;
	}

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
									case EExt(SEForceUnwrap(inner)):
										switch (inner.kind) {
											case EIdent(rname): {recv: rname, field: fname};
											case _: null;
										}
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
				case SExt(SSGuardLet(bindings, eb)):
					for (bd in bindings) if (exprMutatesParam(bd.value, name)) return true;
					if (stmtsMutateParam(eb, name)) return true;
				case SExt(SSIfLet(bindings, tb, eb)):
					for (bd in bindings) if (exprMutatesParam(bd.value, name)) return true;
					if (stmtsMutateParam(tb, name) || (eb != null && stmtsMutateParam(eb, name))) return true;
				case SExt(SSDoCatchTyped(db, clauses)):
					if (stmtsMutateParam(db, name)) return true;
					for (cl in clauses) {
						switch (cl) {
							case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b):
								if (stmtsMutateParam(b, name)) return true;
						}
					}
				case SExt(SSDefer(b)):
					if (stmtsMutateParam(b, name)) return true;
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
						var recvCls = extractNamedType(recv.ty);
						if (recvCls != null) {
							var ai = 0;
							while (ai < args.length) {
								if (exprRootIdent(args[ai]) == name && isInoutTarget(recvCls, mName, ai)) return true;
								ai++;
							}
						}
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
			case EArrayLit(elems) | ETupleLit(elems):
				var hit = false;
				for (el in elems) if (exprMutatesParam(el, name)) { hit = true; break; }
				hit;
			case ERecordLit(_, fields):
				var hit = false;
				for (f in fields) if (exprMutatesParam(f.value, name)) { hit = true; break; }
				hit;
			case ECond(c, t, f): exprMutatesParam(c, name) || exprMutatesParam(t, name) || exprMutatesParam(f, name);
			case ECast(inner, _, _): exprMutatesParam(inner, name);
			case EBlockExpr(stmts, tail):
				stmtsMutateParam(stmts, name) || (tail != null && exprMutatesParam(tail, name));
			case EExt(SEInOut(inner)): exprRootIdent(inner) == name || exprMutatesParam(inner, name);
			case EExt(SEForceUnwrap(inner)) | EExt(SETryExpr(_, inner)) | EExt(SEIsCheck(inner, _)):
				exprMutatesParam(inner, name);
			case EExt(SEOptionalChain(recv, _)): exprMutatesParam(recv, name);
			case EExt(SENilCoalesce(l, r)): exprMutatesParam(l, name) || exprMutatesParam(r, name);
			case EExt(SEStringInterp(_, exprs)):
				var hit = false;
				for (el in exprs) if (exprMutatesParam(el, name)) { hit = true; break; }
				hit;
			case EExt(SELabeledCall(target, lArgs)):
				switch (target) {
					case TCTMethod(recv, mName):
						if (isMutatingMethod(mName) && exprRootIdent(recv) == name) return true;
						if (exprMutatesParam(recv, name)) return true;
						var recvCls = extractNamedType(recv.ty);
						if (recvCls != null) {
							var ai = 0;
							while (ai < lArgs.length) {
								if (exprRootIdent(lArgs[ai].value) == name && isInoutTarget(recvCls, mName, ai)) return true;
								ai++;
							}
						}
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

	static function findForwardedCtorArrayBinding(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		paramName:String
	):Null<{ctxName:String, fieldName:String}> {
		for (s in stmts) {
			switch (s) {
				case SLocal(ctxName, ctxTy, _, init, _) if (init != null):
					var ctxCls = extractNamedType(ctxTy);
					if (ctxCls != null && valueTypeNames.indexOf(ctxCls) < 0) {
						switch (init.kind) {
							case ERecordLit(_, fields):
								for (f in fields) {
									if (f.name != null && f.name.length > 0) {
										switch (f.value.kind) {
											case EIdent(n) if (n == paramName):
												return {ctxName: ctxName, fieldName: f.name};
											case _:
										}
									}
								}
							case EExt(SELabeledCall(TCTNew(newCls, _), lArgs)) if (newCls == ctxCls):
								for (a in lArgs) {
									if (a.label != null && a.label.length > 0) {
										switch (a.value.kind) {
											case EIdent(n) if (n == paramName):
												return {ctxName: ctxName, fieldName: a.label};
											case _:
										}
									}
								}
							case _:
						}
					}
				case _:
			}
		}
		return null;
	}

	static function exprUsesCtxRef(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		ctxName:String,
		fieldName:String
	):Bool {
		return switch (e.kind) {
			case ECall(target, args):
				var hit = switch (target) {
					case TCTMethod(recv, mName):
						(exprRootIdent(recv) == ctxName && isMutatingMethod(mName))
						|| exprUsesCtxRef(recv, ctxName, fieldName);
					case TCTClosure(c): exprUsesCtxRef(c, ctxName, fieldName);
					case _: false;
				};
				if (hit) return true;
				for (a in args) {
					switch (a.kind) {
						case EIdent(n) if (n == ctxName): return true;
						case _: if (exprUsesCtxRef(a, ctxName, fieldName)) return true;
					}
				}
				false;
			case EExt(SELabeledCall(target, lArgs)):
				var hit = switch (target) {
					case TCTMethod(recv, mName):
						(exprRootIdent(recv) == ctxName && isMutatingMethod(mName))
						|| exprUsesCtxRef(recv, ctxName, fieldName);
					case TCTClosure(c): exprUsesCtxRef(c, ctxName, fieldName);
					case _: false;
				};
				if (hit) return true;
				for (a in lArgs) {
					switch (a.value.kind) {
						case EIdent(n) if (n == ctxName): return true;
						case _: if (exprUsesCtxRef(a.value, ctxName, fieldName)) return true;
					}
				}
				false;
			case EField(r, _): exprUsesCtxRef(r, ctxName, fieldName);
			case EIndex(r, idx): exprUsesCtxRef(r, ctxName, fieldName) || exprUsesCtxRef(idx, ctxName, fieldName);
			case EUnary(_, o): exprUsesCtxRef(o, ctxName, fieldName);
			case EBinary(_, l, r): exprUsesCtxRef(l, ctxName, fieldName) || exprUsesCtxRef(r, ctxName, fieldName);
			case ECond(c, t, f): exprUsesCtxRef(c, ctxName, fieldName) || exprUsesCtxRef(t, ctxName, fieldName) || exprUsesCtxRef(f, ctxName, fieldName);
			case ECast(inner, _, _) | EExt(SEForceUnwrap(inner)) | EExt(SEInOut(inner)) | EExt(SETryExpr(_, inner)):
				exprUsesCtxRef(inner, ctxName, fieldName);
			case _: false;
		};
	}

	static function stmtsUseCtxRef(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		ctxName:String,
		fieldName:String
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SAssign(lhs, _, rhs, _):
					if (exprRootIdent(lhs) == ctxName || exprUsesCtxRef(rhs, ctxName, fieldName)) return true;
				case SExpr(e, _) | SReturn(e, _) if (e != null):
					if (exprUsesCtxRef(e, ctxName, fieldName)) return true;
				case SLocal(_, _, _, init, _) if (init != null):
					if (exprUsesCtxRef(init, ctxName, fieldName)) return true;
				case SIf(c, tb, eb, _):
					if (exprUsesCtxRef(c, ctxName, fieldName) || stmtsUseCtxRef(tb, ctxName, fieldName) || (eb != null && stmtsUseCtxRef(eb, ctxName, fieldName))) return true;
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					if (exprUsesCtxRef(c, ctxName, fieldName) || stmtsUseCtxRef(b, ctxName, fieldName)) return true;
				case SSwitch(subj, arms, def, _):
					if (exprUsesCtxRef(subj, ctxName, fieldName)) return true;
					for (a in arms) if (stmtsUseCtxRef(a.body, ctxName, fieldName)) return true;
					if (def != null && stmtsUseCtxRef(def, ctxName, fieldName)) return true;
				case SBlock(inner, _):
					if (stmtsUseCtxRef(inner, ctxName, fieldName)) return true;
				case _:
			}
		}
		return false;
	}

	static function addForwardedArrayWriteback(
		cls:String,
		method:String,
		isStatic:Bool,
		paramName:String,
		ctxName:String,
		fieldName:String,
		ty:TType<SwiftTyExt>
	):Void {
		for (wb in forwardedArrayWritebacks) {
			if (wb.cls == cls && wb.method == method && wb.isStatic == isStatic && wb.paramName == paramName) return;
		}
		forwardedArrayWritebacks.push({
			cls: cls,
			method: method,
			isStatic: isStatic,
			paramName: paramName,
			ctxName: ctxName,
			fieldName: fieldName,
			ty: ty
		});
	}

	static function applyForwardedArrayWritebacks(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		if (forwardedArrayWritebacks.length == 0) return;
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						for (m in cls.staticMethods) {
							if (m.body == null) continue;
							for (wb in forwardedArrayWritebacks) {
								if (wb.isStatic && wb.cls == cls.name && wb.method == m.name) {
									var sp = m.span;
									var wbStmt = SAssign(
										CoreAst.mkExpr(EIdent(wb.paramName), wb.ty, sp),
										null,
										CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent(wb.ctxName), TTyNamed(wb.ctxName, wb.ctxName, []), sp), wb.fieldName), wb.ty, sp),
										sp
									);
									m.body = appendWritebackBeforeExits(m.body, wb.ctxName, wbStmt);
									m.body.push(wbStmt);
								}
							}
						}
						for (m in cls.methods) {
							if (m.body == null) continue;
							for (wb in forwardedArrayWritebacks) {
								if (!wb.isStatic && wb.cls == cls.name && wb.method == m.name) {
									var sp = m.span;
									var wbStmt = SAssign(
										CoreAst.mkExpr(EIdent(wb.paramName), wb.ty, sp),
										null,
										CoreAst.mkExpr(EField(CoreAst.mkExpr(EIdent(wb.ctxName), TTyNamed(wb.ctxName, wb.ctxName, []), sp), wb.fieldName), wb.ty, sp),
										sp
									);
									m.body = appendWritebackBeforeExits(m.body, wb.ctxName, wbStmt);
									m.body.push(wbStmt);
								}
							}
						}
					case _:
				}
			}
		}
	}

	static function collectArrayInoutParams(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		inoutTargets = [];
		forwardedArrayWritebacks = [];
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
		var maxIters = 1024;
		while (changed) {
			if (iters >= maxIters) {
				throw "collectArrayInoutParams failed to reach fixpoint after " + maxIters + " iterations";
			}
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
										} else if (isArrayTType(p.ty)) {
											var fwd = findForwardedCtorArrayBinding(m.body, p.name);
											if (fwd != null && stmtsUseCtxRef(m.body, fwd.ctxName, fwd.fieldName)) {
												if (addInoutTarget(cls.name, m.name, pi)) changed = true;
												addForwardedArrayWriteback(cls.name, m.name, true, p.name, fwd.ctxName, fwd.fieldName, p.ty);
											}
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
										} else if (isArrayTType(p.ty)) {
											var fwd = findForwardedCtorArrayBinding(m.body, p.name);
											if (fwd != null && stmtsUseCtxRef(m.body, fwd.ctxName, fwd.fieldName)) {
												if (addInoutTarget(cls.name, m.name, pi)) changed = true;
												addForwardedArrayWriteback(cls.name, m.name, false, p.name, fwd.ctxName, fwd.fieldName, p.ty);
											}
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
						var innerTy:Null<TType<SwiftTyExt>> = switch (a.kind) {
							case EExt(SEForceUnwrap(_)): null;
							case EIdent(nm):
								var declared = lookupNullableInner(nm);
								declared != null ? declared : (switch (a.ty) { case TTyNullable(t): t; case _: null; });
							case _:
								switch (a.ty) { case TTyNullable(t): t; case _: null; };
						};
						var inner = if (innerTy != null) {
							CoreAst.mkExpr(EExt(SEForceUnwrap(a)), innerTy, a.span);
						} else {
							a;
						};
						out.push(CoreAst.mkExpr(EExt(SEInOut(inner)), inner.ty, a.span));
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
					case DFunc(fn):
						var fpts = [for (p in fn.params) p.ty];
						var fdefs = [for (p in fn.params) p.defaultExpr];
						floatMethodParams.push({cls: "", method: fn.name, isStatic: true, params: fpts, defaults: fdefs});
					case _:
				}
			}
		}
	}

	static function enumVariantsMatch(
		a:TEnumDecl<SwiftTyExt>,
		b:TEnumDecl<SwiftTyExt>
	):Bool {
		if (a.variants.length != b.variants.length) return false;
		var i = 0;
		while (i < a.variants.length) {
			var va = a.variants[i];
			var vb = b.variants[i];
			if (va.name != vb.name || va.index != vb.index || va.fields.length != vb.fields.length) return false;
			var fi = 0;
			while (fi < va.fields.length) {
				if (va.fields[fi].name != vb.fields[fi].name) return false;
				if (Std.string(va.fields[fi].ty) != Std.string(vb.fields[fi].ty)) return false;
				fi++;
			}
			i++;
		}
		return true;
	}

	static function deduplicateIdenticalEnums(prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Void {
		var seen:Array<TEnumDecl<SwiftTyExt>> = [];
		for (file in prog.files) {
			var kept = new Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
			for (decl in file.decls) {
				switch (decl) {
					case DEnum(en) if (en.visibility == TVPublic):
						var isDup = false;
						for (prev in seen) {
							if (prev.name == en.name && enumVariantsMatch(prev, en)) {
								isDup = true;
								break;
							}
						}
						if (!isDup) {
							seen.push(en);
							kept.push(decl);
						}
					case _:
						kept.push(decl);
				}
			}
			file.decls = kept;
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
			a = retargetExprToType(a, pTy);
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
	static var anonAliases:Map<String, String> = new Map();

	static function isAnonStructName(name:Null<String>):Bool {
		if (name == null) return false;
		var shortName = name.lastIndexOf(".") >= 0 ? name.substr(name.lastIndexOf(".") + 1) : name;
		return StringTools.startsWith(shortName, "AnonStruct_");
	}

	static function shortAnonName(name:String):String {
		return name.lastIndexOf(".") >= 0 ? name.substr(name.lastIndexOf(".") + 1) : name;
	}

	static function stripTicks(name:String):String {
		if (name.length >= 2 && StringTools.startsWith(name, "`") && StringTools.endsWith(name, "`")) {
			return name.substr(1, name.length - 2);
		}
		return name;
	}

	public static var activeTestImportModule:String = "";

	static function stripTestImportPrefix(tyStr:String):String {
		if (activeTestImportModule.length == 0) return tyStr;
		return StringTools.replace(tyStr, activeTestImportModule + ".", "");
	}

	static function findBestRealClassForFields(
		fieldNames:Array<String>,
		requireNullableExtras:Bool,
		fieldTypes:Array<TType<SwiftTyExt>>
	):Null<String> {
		if (fieldTypes.length != fieldNames.length) return null;
		var bestName:Null<String> = null;
		var bestExtra = 999999;
		var bestTypeMatches = -1;
		var bestAmbiguous = false;
		var normInput = [for (fn in fieldNames) stripTicks(fn)];
		for (entry in structFieldOrders) {
			if (isAnonStructName(entry.name)) continue;
			if (entry.fields.length < normInput.length) continue;
			var normEntry = [for (fn in entry.fields) stripTicks(fn)];
			var allMatch = true;
			var typeMatches = 0;
			for (ii in 0...normInput.length) {
				var fn = normInput[ii];
				var ej = normEntry.indexOf(fn);
				if (ej < 0) {
					allMatch = false;
					break;
				}
				if (ii < fieldTypes.length && ej < entry.types.length) {
					var inTy = stripTestImportPrefix(brbr.targets.swift.ast.SwiftPrinterType.printType(fieldTypes[ii]));
					var enTy = stripTestImportPrefix(brbr.targets.swift.ast.SwiftPrinterType.printType(entry.types[ej]));
					if (inTy == enTy) {
						typeMatches++;
					} else if (
						enTy != inTy + "?"
						&& inTy != enTy + "?"
						&& !(StringTools.startsWith(inTy, "[") && StringTools.endsWith(inTy, "?]") && enTy == inTy.substr(0, inTy.length - 2) + "]")
						&& inTy != "Any" && inTy != "Any?" && enTy != "Any" && enTy != "Any?"
						&& inTy != "[Any]" && enTy != "[Any]"
						&& !StringTools.startsWith(inTy, "AnonStruct_") && !StringTools.startsWith(enTy, "AnonStruct_")
						&& !StringTools.startsWith(inTy, "[AnonStruct_") && !StringTools.startsWith(enTy, "[AnonStruct_")
					) {
						allMatch = false;
						break;
					}
				}
			}
			if (!allMatch) continue;
			if (requireNullableExtras) {
				var extrasNullable = true;
				for (i in 0...normEntry.length) {
					if (normInput.indexOf(normEntry[i]) < 0 && !isNullableTy(entry.types[i])) {
						extrasNullable = false;
						break;
					}
				}
				if (!extrasNullable) continue;
			}
			var extra = normEntry.length - normInput.length;
			if (extra < bestExtra || (extra == bestExtra && typeMatches > bestTypeMatches)) {
				bestExtra = extra;
				bestTypeMatches = typeMatches;
				bestName = entry.name;
				bestAmbiguous = false;
			} else if (extra == bestExtra && typeMatches == bestTypeMatches && entry.name != bestName) {
				bestAmbiguous = true;
			}
		}
		return bestAmbiguous ? null : bestName;
	}

	static function collectMissingAnonInExpr(
		expr:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		definedNames:Map<String, Bool>
	):Void {
		if (expr == null) return;
		switch (expr.kind) {
			case ERecordLit(rn, rfields):
				if (rn != null && isAnonStructName(rn)) {
					var key = shortAnonName(rn);
					if (!definedNames.exists(key) && !anonAliases.exists(key)) {
						var fnames = [for (rf in rfields) rf.name];
						var ftypes = [for (rf in rfields) rf.value.ty];
						var match = findBestRealClassForFields(fnames, true, ftypes);
						if (match != null) {
							anonAliases.set(key, match);
						}
					}
				}
				for (rf in rfields) collectMissingAnonInExpr(rf.value, definedNames);
			case EField(recv, _): collectMissingAnonInExpr(recv, definedNames);
			case EIndex(recv, idx):
				collectMissingAnonInExpr(recv, definedNames);
				collectMissingAnonInExpr(idx, definedNames);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(recv, _): collectMissingAnonInExpr(recv, definedNames);
					case TCTClosure(callee): collectMissingAnonInExpr(callee, definedNames);
					case _:
				}
				for (a in args) collectMissingAnonInExpr(a, definedNames);
			case EBinary(_, lhs, rhs):
				collectMissingAnonInExpr(lhs, definedNames);
				collectMissingAnonInExpr(rhs, definedNames);
			case EUnary(_, inner):
				collectMissingAnonInExpr(inner, definedNames);
			case ECast(inner, _, _): collectMissingAnonInExpr(inner, definedNames);
			case ECond(cond, t, f):
				collectMissingAnonInExpr(cond, definedNames);
				collectMissingAnonInExpr(t, definedNames);
				collectMissingAnonInExpr(f, definedNames);
			case EBlockExpr(stmts, tail):
				collectMissingAnonInStmts(stmts, definedNames);
				if (tail != null) collectMissingAnonInExpr(tail, definedNames);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectMissingAnonInExpr(el, definedNames);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): collectMissingAnonInExpr(be, definedNames);
					case TLBBlock(bs): collectMissingAnonInStmts(bs, definedNames);
				}
			case EExt(ext):
				switch (ext) {
					case SEForceUnwrap(inner) | SEInOut(inner) | SEIsCheck(inner, _) | SETryExpr(_, inner) | SEOptionalChain(inner, _):
						collectMissingAnonInExpr(inner, definedNames);
					case SELabeledCall(target, args):
						switch (target) {
							case TCTMethod(recv, _): collectMissingAnonInExpr(recv, definedNames);
							case TCTClosure(callee): collectMissingAnonInExpr(callee, definedNames);
							case _:
						}
						for (a in args) collectMissingAnonInExpr(a.value, definedNames);
					case SENilCoalesce(lhs, rhs):
						collectMissingAnonInExpr(lhs, definedNames);
						collectMissingAnonInExpr(rhs, definedNames);
					case SESwiftClosure(_, _, _, body):
						collectMissingAnonInStmts(body, definedNames);
					case SEStringInterp(_, exprs):
						for (pe in exprs) collectMissingAnonInExpr(pe, definedNames);
				}
			case _:
		}
	}

	static function collectMissingAnonInStmt(
		st:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		definedNames:Map<String, Bool>
	):Void {
		switch (st) {
			case SLocal(_, _, _, init, _):
				if (init != null) collectMissingAnonInExpr(init, definedNames);
			case SAssign(lhs, _, rhs, _):
				collectMissingAnonInExpr(lhs, definedNames);
				collectMissingAnonInExpr(rhs, definedNames);
			case SExpr(e, _):
				collectMissingAnonInExpr(e, definedNames);
			case SReturn(e, _):
				if (e != null) collectMissingAnonInExpr(e, definedNames);
			case SThrow(e, _):
				collectMissingAnonInExpr(e, definedNames);
			case SIf(cond, thenB, elseB, _):
				collectMissingAnonInExpr(cond, definedNames);
				collectMissingAnonInStmts(thenB, definedNames);
				if (elseB != null) collectMissingAnonInStmts(elseB, definedNames);
			case SWhile(cond, body, _):
				collectMissingAnonInExpr(cond, definedNames);
				collectMissingAnonInStmts(body, definedNames);
			case SDoWhile(body, cond, _):
				collectMissingAnonInStmts(body, definedNames);
				collectMissingAnonInExpr(cond, definedNames);
			case SForIter(_, iter, body, _):
				collectMissingAnonInExpr(iter, definedNames);
				collectMissingAnonInStmts(body, definedNames);
			case SForRange(_, start, end, _, body, _):
				collectMissingAnonInExpr(start, definedNames);
				collectMissingAnonInExpr(end, definedNames);
				collectMissingAnonInStmts(body, definedNames);
			case SSwitch(subj, arms, def, _):
				collectMissingAnonInExpr(subj, definedNames);
				for (a in arms) {
					if (a.guard != null) collectMissingAnonInExpr(a.guard, definedNames);
					collectMissingAnonInStmts(a.body, definedNames);
				}
				if (def != null) collectMissingAnonInStmts(def, definedNames);
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				collectMissingAnonInStmts(tryBody, definedNames);
				collectMissingAnonInStmts(catchBody, definedNames);
				if (finallyBody != null) collectMissingAnonInStmts(finallyBody, definedNames);
			case SBlock(stmts, _):
				collectMissingAnonInStmts(stmts, definedNames);
			case SExt(ext):
				switch (ext) {
					case SSGuardLet(bindings, elseBody):
						for (b in bindings) collectMissingAnonInExpr(b.value, definedNames);
						collectMissingAnonInStmts(elseBody, definedNames);
					case SSIfLet(bindings, thenBody, elseBody):
						for (b in bindings) collectMissingAnonInExpr(b.value, definedNames);
						collectMissingAnonInStmts(thenBody, definedNames);
						if (elseBody != null) collectMissingAnonInStmts(elseBody, definedNames);
					case SSDoCatchTyped(doBody, clauses):
						collectMissingAnonInStmts(doBody, definedNames);
						for (c in clauses) switch (c) {
							case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b):
								collectMissingAnonInStmts(b, definedNames);
						}
					case SSDefer(body):
						collectMissingAnonInStmts(body, definedNames);
				}
			case _:
		}
	}

	static function collectMissingAnonInStmts(
		stmts:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>>,
		definedNames:Map<String, Bool>
	):Void {
		if (stmts == null) return;
		for (s in stmts) collectMissingAnonInStmt(s, definedNames);
	}

	static function rewriteAnonType(ty:Null<TType<SwiftTyExt>>):Null<TType<SwiftTyExt>> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNamed(fq, localName, targs):
				var key = shortAnonName(localName);
				var mapped = anonAliases.get(key);
				var newArgs = [for (a in targs) rewriteAnonType(a)];
				if (mapped != null) {
					TTyNamed(mapped, mapped, newArgs);
				} else {
					var fqKey = shortAnonName(fq);
					var fqMapped = anonAliases.get(fqKey);
					if (fqMapped != null) TTyNamed(fqMapped, fqMapped, newArgs) else TTyNamed(fq, localName, newArgs);
				}
			case TTyNullable(inner): TTyNullable(rewriteAnonType(inner));
			case TTyArray(elem, isRo): TTyArray(rewriteAnonType(elem), isRo);
			case TTyTuple(elems): TTyTuple([for (e in elems) rewriteAnonType(e)]);
			case TTyFn(params, ret):
				TTyFn([for (p in params) {name: p.name, ty: rewriteAnonType(p.ty), isOptional: p.isOptional}], rewriteAnonType(ret));
			case TTyResult(ok, err): TTyResult(rewriteAnonType(ok), rewriteAnonType(err));
			case TTyExt(ext):
				switch (ext) {
					case STImplicitUnwrap(inner): TTyExt(STImplicitUnwrap(rewriteAnonType(inner)));
					case STInOut(inner): TTyExt(STInOut(rewriteAnonType(inner)));
					case STEscaping(fnTy): TTyExt(STEscaping(rewriteAnonType(fnTy)));
					case STArraySlice(elem): TTyExt(STArraySlice(rewriteAnonType(elem)));
					case STExistential(_): ty;
				}
			case _: ty;
		};
	}

	static function rewriteAnonCallTarget(
		target:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (target) {
			case TCTMethod(recv, m): TCTMethod(rewriteAnonExpr(recv), m);
			case TCTStaticMethod(cls, m):
				var mappedCls = isAnonStructName(cls) && anonAliases.exists(shortAnonName(cls)) ? anonAliases.get(shortAnonName(cls)) : cls;
				TCTStaticMethod(mappedCls, m);
			case TCTFreeFunc(fn, mod): TCTFreeFunc(fn, mod);
			case TCTClosure(callee): TCTClosure(rewriteAnonExpr(callee));
			case TCTNew(tn, targs):
				var mappedTn = isAnonStructName(tn) && anonAliases.exists(shortAnonName(tn)) ? anonAliases.get(shortAnonName(tn)) : tn;
				TCTNew(mappedTn, [for (t in targs) rewriteAnonType(t)]);
		};
	}

	static function rewriteAnonParam(p:TParam<SwiftTyExt>):TParam<SwiftTyExt> {
		return {
			name: p.name,
			label: p.label,
			ty: rewriteAnonType(p.ty),
			isMutable: p.isMutable,
			isOptional: p.isOptional,
			isInout: p.isInout,
			span: p.span,
			defaultExpr: p.defaultExpr
		};
	}

	static function rewriteAnonExpr(
		expr:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		if (expr == null) return null;
		var outTy = rewriteAnonType(expr.ty);
		var outKind:TExprKind<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = switch (expr.kind) {
			case ERecordLit(rn, rfields):
				var rwFields = [for (rf in rfields) {name: rf.name, value: rewriteAnonExpr(rf.value)}];
				var target:Null<String> = null;
				if (rn != null && isAnonStructName(rn)) {
					target = anonAliases.get(shortAnonName(rn));
				}
				if (target != null) {
					var tmp = CoreAst.mkExpr(ERecordLit(rn, rwFields), TTyNamed(target, target, []), expr.span);
					return retargetRecordLit(tmp, target);
				}
				ERecordLit(rn, rwFields);
			case EField(recv, name): EField(rewriteAnonExpr(recv), name);
			case EIndex(recv, idx): EIndex(rewriteAnonExpr(recv), rewriteAnonExpr(idx));
			case ECall(target, args):
				ECall(rewriteAnonCallTarget(target), [for (a in args) rewriteAnonExpr(a)]);
			case EBinary(op, lhs, rhs): EBinary(op, rewriteAnonExpr(lhs), rewriteAnonExpr(rhs));
			case EUnary(op, inner): EUnary(op, rewriteAnonExpr(inner));
			case ECast(inner, ty, kind): ECast(rewriteAnonExpr(inner), rewriteAnonType(ty), kind);
			case ECond(cond, t, f): ECond(rewriteAnonExpr(cond), rewriteAnonExpr(t), rewriteAnonExpr(f));
			case EBlockExpr(stmts, tail): EBlockExpr(rewriteAnonStmts(stmts), tail != null ? rewriteAnonExpr(tail) : null);
			case EArrayLit(elems): EArrayLit([for (el in elems) rewriteAnonExpr(el)]);
			case ETupleLit(elems): ETupleLit([for (el in elems) rewriteAnonExpr(el)]);
			case ELambda(params, ret, body):
				var newBody = switch (body) {
					case TLBExpr(be): TLBExpr(rewriteAnonExpr(be));
					case TLBBlock(bs): TLBBlock(rewriteAnonStmts(bs));
				};
				ELambda([for (p in params) rewriteAnonParam(p)], rewriteAnonType(ret), newBody);
			case EExt(ext):
				switch (ext) {
					case SEForceUnwrap(inner): EExt(SEForceUnwrap(rewriteAnonExpr(inner)));
					case SEInOut(inner): EExt(SEInOut(rewriteAnonExpr(inner)));
					case SEIsCheck(inner, ty): EExt(SEIsCheck(rewriteAnonExpr(inner), rewriteAnonType(ty)));
					case SETryExpr(kind, inner): EExt(SETryExpr(kind, rewriteAnonExpr(inner)));
					case SEOptionalChain(inner, fld): EExt(SEOptionalChain(rewriteAnonExpr(inner), fld));
					case SENilCoalesce(lhs, rhs): EExt(SENilCoalesce(rewriteAnonExpr(lhs), rewriteAnonExpr(rhs)));
					case SELabeledCall(target, args):
						EExt(SELabeledCall(rewriteAnonCallTarget(target), [for (a in args) {label: a.label, value: rewriteAnonExpr(a.value)}]));
					case SESwiftClosure(params, ret, isEsc, body):
						EExt(SESwiftClosure([for (p in params) rewriteAnonParam(p)], rewriteAnonType(ret), isEsc, rewriteAnonStmts(body)));
					case SEStringInterp(parts, exprs):
						EExt(SEStringInterp(parts, [for (pe in exprs) rewriteAnonExpr(pe)]));
				}
			case _: expr.kind;
		};
		return CoreAst.mkExpr(outKind, outTy, expr.span);
	}

	static function rewriteAnonStmt(
		st:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (st) {
			case SLocal(name, ty, mut, init, sp):
				SLocal(name, rewriteAnonType(ty), mut, init != null ? rewriteAnonExpr(init) : null, sp);
			case SAssign(lhs, op, rhs, sp):
				SAssign(rewriteAnonExpr(lhs), op, rewriteAnonExpr(rhs), sp);
			case SExpr(e, sp):
				SExpr(rewriteAnonExpr(e), sp);
			case SReturn(e, sp):
				SReturn(e != null ? rewriteAnonExpr(e) : null, sp);
			case SThrow(e, sp):
				SThrow(rewriteAnonExpr(e), sp);
			case SIf(cond, thenB, elseB, sp):
				SIf(rewriteAnonExpr(cond), rewriteAnonStmts(thenB), elseB != null ? rewriteAnonStmts(elseB) : null, sp);
			case SWhile(cond, body, sp):
				SWhile(rewriteAnonExpr(cond), rewriteAnonStmts(body), sp);
			case SDoWhile(body, cond, sp):
				SDoWhile(rewriteAnonStmts(body), rewriteAnonExpr(cond), sp);
			case SForIter(name, iter, body, sp):
				SForIter(name, rewriteAnonExpr(iter), rewriteAnonStmts(body), sp);
			case SForRange(name, start, end, inc, body, sp):
				SForRange(name, rewriteAnonExpr(start), rewriteAnonExpr(end), inc, rewriteAnonStmts(body), sp);
			case SSwitch(subj, arms, def, sp):
				SSwitch(
					rewriteAnonExpr(subj),
					[for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? rewriteAnonExpr(a.guard) : null,
						body: rewriteAnonStmts(a.body)
					}],
					def != null ? rewriteAnonStmts(def) : null,
					sp
				);
			case STryCatch(tryBody, errName, catchTy, catchBody, finallyBody, sp):
				STryCatch(rewriteAnonStmts(tryBody), errName, rewriteAnonType(catchTy), rewriteAnonStmts(catchBody), finallyBody != null ? rewriteAnonStmts(finallyBody) : null, sp);
			case SBlock(stmts, sp):
				SBlock(rewriteAnonStmts(stmts), sp);
			case SExt(ext):
				switch (ext) {
					case SSGuardLet(bindings, elseBody):
						SExt(SSGuardLet([for (b in bindings) {name: b.name, value: rewriteAnonExpr(b.value)}], rewriteAnonStmts(elseBody)));
					case SSIfLet(bindings, thenBody, elseBody):
						SExt(SSIfLet([for (b in bindings) {name: b.name, value: rewriteAnonExpr(b.value)}], rewriteAnonStmts(thenBody), elseBody != null ? rewriteAnonStmts(elseBody) : null));
					case SSDoCatchTyped(doBody, clauses):
						SExt(SSDoCatchTyped(rewriteAnonStmts(doBody), [for (c in clauses) switch (c) {
							case SCCWildcard(b): SCCWildcard(rewriteAnonStmts(b));
							case SCCBind(en, b): SCCBind(en, rewriteAnonStmts(b));
							case SCCType(en, et, b): SCCType(en, rewriteAnonType(et), rewriteAnonStmts(b));
							case SCCEnum(en, cn, bs, b): SCCEnum(en, cn, bs, rewriteAnonStmts(b));
						}]));
					case SSDefer(b): SExt(SSDefer(rewriteAnonStmts(b)));
				}
			case _: st;
		};
	}

	static function rewriteAnonStmts(
		stmts:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>>
	):Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> {
		if (stmts == null) return null;
		return [for (s in stmts) rewriteAnonStmt(s)];
	}

	static function rewriteAnonFunc(
		fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: [for (p in fn.params) rewriteAnonParam(p)],
			retType: rewriteAnonType(fn.retType),
			body: fn.body != null ? rewriteAnonStmts(fn.body) : null,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function rewriteAnonField(
		f:TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return {
			name: f.name,
			ty: rewriteAnonType(f.ty),
			visibility: f.visibility,
			mutability: f.mutability,
			isStatic: f.isStatic,
			init: f.init != null ? rewriteAnonExpr(f.init) : null,
			span: f.span
		};
	}

	static function resolveAnonStructAliases(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		anonAliases = new Map();
		var definedNames = new Map<String, Bool>();
		for (entry in structFieldOrders) {
			definedNames.set(shortAnonName(entry.name), true);
		}
		for (entry in structFieldOrders) {
			if (!isAnonStructName(entry.name)) continue;
			var key = shortAnonName(entry.name);
			if (anonAliases.exists(key)) continue;
			var match = findBestRealClassForFields(entry.fields, true, entry.types);
			if (match != null) {
				anonAliases.set(key, match);
			}
		}
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						for (f in c.fields) if (f.init != null) collectMissingAnonInExpr(f.init, definedNames);
						for (f in c.statics) if (f.init != null) collectMissingAnonInExpr(f.init, definedNames);
						if (c.ctor != null && c.ctor.body != null) collectMissingAnonInStmts(c.ctor.body, definedNames);
						for (m in c.methods) if (m.body != null) collectMissingAnonInStmts(m.body, definedNames);
						for (m in c.staticMethods) if (m.body != null) collectMissingAnonInStmts(m.body, definedNames);
					case DFunc(fn):
						if (fn.body != null) collectMissingAnonInStmts(fn.body, definedNames);
					case DConst(f):
						if (f.init != null) collectMissingAnonInExpr(f.init, definedNames);
					case _:
				}
			}
		}
		// Deduplicate remaining defined AnonStruct_* shapes whose normalized field signatures match.
		var sigToName = new Map<String, String>();
		for (entry in structFieldOrders) {
			if (!isAnonStructName(entry.name)) continue;
			var key = shortAnonName(entry.name);
			if (anonAliases.exists(key)) continue;
			var parts = new Array<String>();
			for (i in 0...entry.fields.length) {
				var normTy = rewriteAnonType(entry.types[i]);
				parts.push(stripTicks(entry.fields[i]) + ":" + brbr.targets.swift.ast.SwiftPrinterType.printType(normTy));
			}
			parts.sort(function(a, b) return a < b ? -1 : (a > b ? 1 : 0));
			var sig = parts.join("|");
			if (sigToName.exists(sig)) {
				var canonical = sigToName.get(sig);
				if (canonical != null && canonical != key) {
					anonAliases.set(key, canonical);
				}
			} else {
				sigToName.set(sig, key);
			}
		}
		var hasAny = false;
		for (_ in anonAliases.keys()) { hasAny = true; break; }
		if (!hasAny) return;
		for (file in prog.files) {
			var newDecls = new Array<TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						if (isAnonStructName(c.name) && anonAliases.exists(shortAnonName(c.name))) {
							continue;
						}
						c.fields = [for (f in c.fields) rewriteAnonField(f)];
						c.statics = [for (f in c.statics) rewriteAnonField(f)];
						if (c.ctor != null) c.ctor = rewriteAnonFunc(c.ctor);
						c.methods = [for (m in c.methods) rewriteAnonFunc(m)];
						c.staticMethods = [for (m in c.staticMethods) rewriteAnonFunc(m)];
						newDecls.push(DClass(c));
					case DFunc(fn):
						newDecls.push(DFunc(rewriteAnonFunc(fn)));
					case DConst(f):
						newDecls.push(DConst(rewriteAnonField(f)));
					case DEnum(en):
						en.variants = [for (v in en.variants) {
							name: v.name,
							index: v.index,
							fields: [for (vf in v.fields) {name: vf.name, ty: rewriteAnonType(vf.ty)}],
							span: v.span
						}];
						newDecls.push(DEnum(en));
					case DExt(SDIndirectEnum(en)):
						en.variants = [for (v in en.variants) {
							name: v.name,
							index: v.index,
							fields: [for (vf in v.fields) {name: vf.name, ty: rewriteAnonType(vf.ty)}],
							span: v.span
						}];
						newDecls.push(DExt(SDIndirectEnum(en)));
					case _:
						newDecls.push(decl);
				}
			}
			file.decls = newDecls;
		}
	}

	static var structFieldAliases:Map<String, String> = new Map();

	static function collectStructFieldOrders(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		structFieldOrders = [];
		structFieldAliases = new Map();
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
					case DTypeAlias(aliasName, _, _, target, _):
						switch (target) {
							case TTyNamed(_, targetName, _):
								structFieldAliases.set(aliasName, targetName);
								var dot = aliasName.lastIndexOf(".");
								if (dot >= 0) {
									structFieldAliases.set(aliasName.substr(dot + 1), targetName);
								}
							case _:
						}
					case _:
				}
			}
		}
	}

	static function resolveStructAliasName(name:String):String {
		var cur = name;
		var hops = 0;
		while (hops < 8) {
			var next:Null<String> = structFieldAliases.get(cur);
			if (next == null) {
				var dot = cur.lastIndexOf(".");
				if (dot >= 0) {
					next = structFieldAliases.get(cur.substr(dot + 1));
				}
			}
			if (next == null || next == cur) break;
			cur = next;
			hops++;
		}
		return cur;
	}

	static function lookupStructFieldOrder(name:String):Null<Array<String>> {
		var resolved = resolveStructAliasName(name);
		var i = 0;
		while (i < structFieldOrders.length) {
			if (structFieldOrders[i].name == resolved) return structFieldOrders[i].fields;
			i++;
		}
		var dot = resolved.lastIndexOf(".");
		if (dot >= 0) {
			var short = resolved.substr(dot + 1);
			i = 0;
			while (i < structFieldOrders.length) {
				if (structFieldOrders[i].name == short) return structFieldOrders[i].fields;
				i++;
			}
		}
		return null;
	}

	static function lookupStructFieldType(structName:String, fieldName:String):Null<TType<SwiftTyExt>> {
		var resolved = resolveStructAliasName(structName);
		var normField = stripTicks(fieldName);
		var i = 0;
		while (i < structFieldOrders.length) {
			if (structFieldOrders[i].name == resolved) {
				var entry = structFieldOrders[i];
				var j = 0;
				while (j < entry.fields.length) {
					if (stripTicks(entry.fields[j]) == normField) return entry.types[j];
					j++;
				}
				return null;
			}
			i++;
		}
		var dot = resolved.lastIndexOf(".");
		if (dot >= 0) {
			var short = resolved.substr(dot + 1);
			i = 0;
			while (i < structFieldOrders.length) {
				if (structFieldOrders[i].name == short) {
					var entry = structFieldOrders[i];
					var j = 0;
					while (j < entry.fields.length) {
						if (stripTicks(entry.fields[j]) == normField) return entry.types[j];
						j++;
					}
					return null;
				}
				i++;
			}
		}
		return null;
	}

	static function fieldsMatchSet(
		declOrder:Array<String>,
		fields:Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>
	):Bool {
		if (declOrder.length != fields.length) return false;
		for (fn in declOrder) {
			var normFn = stripTicks(fn);
			var found = false;
			for (f in fields) {
				if (stripTicks(f.name) == normFn) {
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
			var normFn = stripTicks(fn);
			for (f in fields) {
				if (stripTicks(f.name) == normFn) {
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
				if (targetName == "EnumRecord") {
					var pairTy:TType<SwiftTyExt> = TTyArray(TTyNamed("", "Any", []), false);
					var entries = [for (f in fields) CoreAst.mkExpr(
						EArrayLit([
							CoreAst.mkExpr(ELit(TLString(f.name)), TTyScalar(TSString), expr.span),
							f.value
						]),
						pairTy,
						expr.span
					)];
					return CoreAst.mkExpr(
						ECall(TCTStaticMethod("EnumRecord", "fromEntries"), [
							CoreAst.mkExpr(EArrayLit(entries), TTyArray(pairTy, false), expr.span)
						]),
						TTyNamed(targetName, targetName, []),
						expr.span
					);
				}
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
								case ELit(TLNull) | EExt(SEForceUnwrap(_)) | EExt(SENilCoalesce(_, _)): true;
								case _: false;
							};
							if (!isNullLit && !isTernaryWithNullBranch(rval)) {
								rval = unwrapRecordFieldExpr(rval, dTy);
							}
						}
						unwrapped.push({name: rf.name, value: rval});
					}
					CoreAst.mkExpr(ERecordLit(targetName, unwrapped), TTyNamed(targetName, targetName, []), expr.span);
				} else if (order != null && fields.length > 0 && fields.length < order.length) {
					var allPresentInOrder = true;
					for (f in fields) {
						var found = false;
						for (fn in order) {
							if (fn == f.name) { found = true; break; }
						}
						if (!found) { allPresentInOrder = false; break; }
					}
					var filled = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
					var canFill = allPresentInOrder;
					if (canFill) {
						for (fn in order) {
							var matchField:Null<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}> = null;
							for (f in fields) {
								if (f.name == fn) { matchField = f; break; }
							}
							var dTy = lookupStructFieldType(targetName, fn);
							if (matchField != null) {
								var rval = matchField.value;
								var alreadyNarrowed = switch (rval.kind) {
									case EIdent(nm): isNarrowed(nm);
									case _: false;
								};
								if (dTy != null) {
									var nestedTarget = extractNamedType(dTy);
									if (nestedTarget != null) rval = retargetRecordLit(rval, nestedTarget);
								}
								if (!alreadyNarrowed && dTy != null && !isNullableTy(dTy) && (isNullableTy(rval.ty) || isSwiftOptionalExpr(rval))) {
									var isNullLit = switch (rval.kind) {
										case ELit(TLNull) | EExt(SEForceUnwrap(_)) | EExt(SENilCoalesce(_, _)): true;
										case _: false;
									};
									if (!isNullLit && !isTernaryWithNullBranch(rval)) {
										rval = unwrapRecordFieldExpr(rval, dTy);
									}
								}
								filled.push({name: fn, value: rval});
							} else if (dTy != null && isNullableTy(dTy)) {
								filled.push({name: fn, value: CoreAst.mkExpr(ELit(TLNull), dTy, expr.span)});
							} else {
								canFill = false;
								break;
							}
						}
					}
					if (canFill) {
						CoreAst.mkExpr(ERecordLit(targetName, filled), TTyNamed(targetName, targetName, []), expr.span);
					} else {
						expr;
					}
				} else {
					expr;
				}
			case ERecordLit(recName, fields) if (recName != null && (recName == targetName || (recName.lastIndexOf(".") >= 0 ? recName.substr(recName.lastIndexOf(".") + 1) : recName) == targetName)):
				var didUnwrap = false;
				var unwrapped = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (rf in fields) {
					var rval = rf.value;
					var alreadyNarrowed = switch (rval.kind) {
						case EIdent(nm): isNarrowed(nm);
						case _: false;
					};
					var dTy = lookupStructFieldType(targetName, rf.name);
					if (dTy != null) {
						var nestedTarget = extractNamedType(dTy);
						if (nestedTarget != null) {
							var nr = retargetRecordLit(rval, nestedTarget);
							if (nr != rval) {
								rval = nr;
								didUnwrap = true;
							}
						}
					}
					if (!alreadyNarrowed && dTy != null && !isNullableTy(dTy) && (isNullableTy(rval.ty) || isSwiftOptionalExpr(rval))) {
						var isNullLit = switch (rval.kind) {
							case ELit(TLNull) | EExt(SEForceUnwrap(_)) | EExt(SENilCoalesce(_, _)): true;
							case _: false;
						};
						if (!isNullLit && !isTernaryWithNullBranch(rval)) {
							rval = unwrapRecordFieldExpr(rval, dTy);
							didUnwrap = true;
						}
					}
					unwrapped.push({name: rf.name, value: rval});
				}
				didUnwrap ? CoreAst.mkExpr(ERecordLit(recName, unwrapped), expr.ty, expr.span) : expr;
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
			case EBlockExpr(stmts, tail):
				var nStmts = retargetStmtsToType(stmts, targetTy);
				var nTail = tail != null ? retargetExprToType(tail, targetTy) : null;
				CoreAst.mkExpr(EBlockExpr(nStmts, nTail), expr.ty, expr.span);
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

	static function promoteMutatedRecordsToClasses(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		var aliasTargets = new haxe.ds.StringMap<String>();
		for (file in prog.files) {
			for (decl in file.decls) {
				var innerDecl = switch (decl) {
					case DExt(SDAccessControl(_, d)): d;
					case d: d;
				};
				switch (innerDecl) {
					case DTypeAlias(aliasName, _, _, targetTy, _):
						var tgt = extractNamedType(targetTy);
						if (tgt != null && tgt != aliasName) {
							aliasTargets.set(aliasName, tgt);
						}
					case _:
				}
			}
		}
		var mutatedTypes = new Array<String>();
		for (file in prog.files) {
			for (decl in file.decls) {
				collectMutatedFieldTypesDecl(decl, mutatedTypes);
			}
		}
		if (mutatedTypes.length == 0) return;
		var expanded = mutatedTypes.copy();
		var mi = 0;
		while (mi < expanded.length) {
			var cur = expanded[mi];
			var visited = new Array<String>();
			while (aliasTargets.exists(cur) && visited.indexOf(cur) < 0) {
				visited.push(cur);
				var next = aliasTargets.get(cur);
				if (next == null) break;
				if (expanded.indexOf(next) < 0) expanded.push(next);
				cur = next;
			}
			mi++;
		}
		mutatedTypes = expanded;
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(c):
						if (c.isValueType
							&& c.isDataClass
							&& c.ctor == null
							&& c.methods.length == 0
							&& c.staticMethods.length == 0
							&& c.statics.length == 0
							&& c.superType == null
							&& c.interfaces.length == 0
							&& mutatedTypes.indexOf(c.name) >= 0) {
							c.isValueType = false;
							c.isDataClass = false;
							c.isFinal = true;
						}
					case _:
				}
			}
		}
	}

	static function collectMutatedFieldTypesDecl(
		decl:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		out:Array<String>
	):Void {
		switch (decl) {
			case DFunc(fn):
				if (fn.body != null) {
					var env:Array<{name:String, ty:Null<TType<SwiftTyExt>>}> = [for (p in fn.params) {name: p.name, ty: p.ty}];
					collectMutatedFieldTypesStmts(fn.body, env, out);
				}
			case DClass(c):
				if (c.ctor != null && c.ctor.body != null) {
					var env:Array<{name:String, ty:Null<TType<SwiftTyExt>>}> = [for (p in c.ctor.params) {name: p.name, ty: p.ty}];
					collectMutatedFieldTypesStmts(c.ctor.body, env, out);
				}
				for (m in c.methods) {
					if (m.body != null) {
						var env:Array<{name:String, ty:Null<TType<SwiftTyExt>>}> = [for (p in m.params) {name: p.name, ty: p.ty}];
						collectMutatedFieldTypesStmts(m.body, env, out);
					}
				}
				for (m in c.staticMethods) {
					if (m.body != null) {
						var env:Array<{name:String, ty:Null<TType<SwiftTyExt>>}> = [for (p in m.params) {name: p.name, ty: p.ty}];
						collectMutatedFieldTypesStmts(m.body, env, out);
					}
				}
			case DExt(SDAccessControl(_, inner)):
				collectMutatedFieldTypesDecl(inner, out);
			case _:
		}
	}

	static function collectMutatedFieldTypesStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		outerEnv:Array<{name:String, ty:Null<TType<SwiftTyExt>>}>,
		out:Array<String>
	):Void {
		var env = outerEnv.copy();
		for (s in stmts) {
			switch (s) {
				case SLocal(nm, ty, _, init, _):
					if (init != null) collectMutatedFieldTypesExpr(init, env, out);
					env.push({name: nm, ty: ty});
				case SAssign(lhs, _, rhs, _):
					switch (lhs.kind) {
						case EField(recv, _):
							var tName = recv.ty != null ? extractNamedType(recv.ty) : null;
							if (tName == null) {
								switch (recv.kind) {
									case EIdent(rn):
										var i = env.length - 1;
										while (i >= 0) {
											if (env[i].name == rn && env[i].ty != null) {
												tName = extractNamedType(env[i].ty);
												break;
											}
											i = i - 1;
										}
									case _:
								}
							}
							if (tName != null && out.indexOf(tName) < 0) out.push(tName);
						case _:
					}
					collectMutatedFieldTypesExpr(lhs, env, out);
					collectMutatedFieldTypesExpr(rhs, env, out);
				case SIf(c, t, e, _):
					collectMutatedFieldTypesExpr(c, env, out);
					collectMutatedFieldTypesStmts(t, env, out);
					if (e != null) collectMutatedFieldTypesStmts(e, env, out);
				case SWhile(c, b, _):
					collectMutatedFieldTypesExpr(c, env, out);
					collectMutatedFieldTypesStmts(b, env, out);
				case SDoWhile(b, c, _):
					collectMutatedFieldTypesStmts(b, env, out);
					collectMutatedFieldTypesExpr(c, env, out);
				case SForIter(_, it, b, _):
					collectMutatedFieldTypesExpr(it, env, out);
					collectMutatedFieldTypesStmts(b, env, out);
				case SForRange(_, st, en, _, b, _):
					collectMutatedFieldTypesExpr(st, env, out);
					collectMutatedFieldTypesExpr(en, env, out);
					collectMutatedFieldTypesStmts(b, env, out);
				case SSwitch(subj, arms, def, _):
					collectMutatedFieldTypesExpr(subj, env, out);
					for (a in arms) collectMutatedFieldTypesStmts(a.body, env, out);
					if (def != null) collectMutatedFieldTypesStmts(def, env, out);
				case STryCatch(tb, _, _, cb, fb, _):
					collectMutatedFieldTypesStmts(tb, env, out);
					collectMutatedFieldTypesStmts(cb, env, out);
					if (fb != null) collectMutatedFieldTypesStmts(fb, env, out);
				case SBlock(inner, _):
					collectMutatedFieldTypesStmts(inner, env, out);
				case SReturn(val, _):
					if (val != null) collectMutatedFieldTypesExpr(val, env, out);
				case SExpr(e, _):
					collectMutatedFieldTypesExpr(e, env, out);
				case SExt(SSIfLet(bs, tb, eb)):
					var innerEnv = env.copy();
					for (b in bs) {
						collectMutatedFieldTypesExpr(b.value, env, out);
						innerEnv.push({name: b.name, ty: b.value.ty});
					}
					collectMutatedFieldTypesStmts(tb, innerEnv, out);
					if (eb != null) collectMutatedFieldTypesStmts(eb, env, out);
				case SExt(SSGuardLet(bs, eb)):
					for (b in bs) {
						collectMutatedFieldTypesExpr(b.value, env, out);
						env.push({name: b.name, ty: b.value.ty});
					}
					collectMutatedFieldTypesStmts(eb, env, out);
				case SExt(SSDoCatchTyped(db, cs)):
					collectMutatedFieldTypesStmts(db, env, out);
					for (c in cs) switch (c) {
						case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b):
							collectMutatedFieldTypesStmts(b, env, out);
					}
				case SExt(SSDefer(b)):
					collectMutatedFieldTypesStmts(b, env, out);
				case _:
			}
		}
	}

	static function collectMutatedFieldTypesExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		env:Array<{name:String, ty:Null<TType<SwiftTyExt>>}>,
		out:Array<String>
	):Void {
		switch (expr.kind) {
			case EBlockExpr(inner, tail):
				collectMutatedFieldTypesStmts(inner, env, out);
				if (tail != null) collectMutatedFieldTypesExpr(tail, env, out);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): collectMutatedFieldTypesExpr(e, env, out);
					case TLBBlock(ss): collectMutatedFieldTypesStmts(ss, env, out);
				}
			case EExt(SESwiftClosure(_, _, _, ss)):
				collectMutatedFieldTypesStmts(ss, env, out);
			case ECall(tgt, args):
				switch (tgt) {
					case TCTMethod(r, _): collectMutatedFieldTypesExpr(r, env, out);
					case TCTClosure(c): collectMutatedFieldTypesExpr(c, env, out);
					case _:
				}
				for (a in args) collectMutatedFieldTypesExpr(a, env, out);
			case EExt(SELabeledCall(tgt, args)):
				switch (tgt) {
					case TCTMethod(r, _): collectMutatedFieldTypesExpr(r, env, out);
					case TCTClosure(c): collectMutatedFieldTypesExpr(c, env, out);
					case _:
				}
				for (a in args) collectMutatedFieldTypesExpr(a.value, env, out);
			case EField(r, _) | EUnary(_, r) | ECast(r, _, _):
				collectMutatedFieldTypesExpr(r, env, out);
			case EIndex(r, i) | EBinary(_, r, i):
				collectMutatedFieldTypesExpr(r, env, out);
				collectMutatedFieldTypesExpr(i, env, out);
			case ECond(c, t, f):
				collectMutatedFieldTypesExpr(c, env, out);
				collectMutatedFieldTypesExpr(t, env, out);
				collectMutatedFieldTypesExpr(f, env, out);
			case EArrayLit(es) | ETupleLit(es):
				for (e in es) collectMutatedFieldTypesExpr(e, env, out);
			case ERecordLit(_, fs):
				for (f in fs) collectMutatedFieldTypesExpr(f.value, env, out);
			case _:
		}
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
		deduplicateIdenticalEnums(prog);
		fixProtocolConformancesAndVisibility(prog);
		collectClassProtocols(prog);
		promoteMutatedRecordsToClasses(prog);
		inferFinalClasses(prog);
		collectStructFieldOrders(prog);
		resolveAnonStructAliases(prog);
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
		fixInoutClosureExclusivity(outProg);
		boxMutatedDictParams(outProg);
		boxMutatedArrayParams(outProg);
		writebackDictLookupMutations(outProg);
		applyForwardedArrayWritebacks(outProg);
		promoteFieldsReferencedByTests(outProg);
		return outProg;
	}

	static function isDictType(ty:Null<TType<SwiftTyExt>>):Bool {
		return switch (ty) {
			case TTyNamed(_, "Dictionary", args) if (args.length == 2): true;
			case _: false;
		};
	}

	static function wrapDictRefType(ty:TType<SwiftTyExt>):TType<SwiftTyExt> {
		return switch (ty) {
			case TTyNamed(_, "Dictionary", args) if (args.length == 2):
				TTyNamed("BoringDictRef", "BoringDictRef", args);
			case _: ty;
		};
	}

	static function stmtsSubscriptMutateInClosure(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String,
		inClosure:Bool
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SAssign({kind: EIndex({kind: EIdent(n)}, _)}, _, _, _) if (inClosure && n == name):
					return true;
				case SIf(c, tb, eb, _):
					if (exprSubscriptMutateInClosure(c, name, inClosure)) return true;
					if (stmtsSubscriptMutateInClosure(tb, name, inClosure)) return true;
					if (eb != null && stmtsSubscriptMutateInClosure(eb, name, inClosure)) return true;
				case SWhile(c, b, _):
					if (exprSubscriptMutateInClosure(c, name, inClosure)) return true;
					if (stmtsSubscriptMutateInClosure(b, name, inClosure)) return true;
				case SDoWhile(b, c, _):
					if (stmtsSubscriptMutateInClosure(b, name, inClosure)) return true;
					if (exprSubscriptMutateInClosure(c, name, inClosure)) return true;
				case SForIter(_, it, b, _):
					if (exprSubscriptMutateInClosure(it, name, inClosure)) return true;
					if (stmtsSubscriptMutateInClosure(b, name, inClosure)) return true;
				case SForRange(_, st, en, _, b, _):
					if (exprSubscriptMutateInClosure(st, name, inClosure)) return true;
					if (exprSubscriptMutateInClosure(en, name, inClosure)) return true;
					if (stmtsSubscriptMutateInClosure(b, name, inClosure)) return true;
				case SSwitch(subj, arms, def, _):
					if (exprSubscriptMutateInClosure(subj, name, inClosure)) return true;
					for (a in arms) if (stmtsSubscriptMutateInClosure(a.body, name, inClosure)) return true;
					if (def != null && stmtsSubscriptMutateInClosure(def, name, inClosure)) return true;
				case SBlock(b, _):
					if (stmtsSubscriptMutateInClosure(b, name, inClosure)) return true;
				case SLocal(_, _, _, init, _):
					if (init != null && exprSubscriptMutateInClosure(init, name, inClosure)) return true;
				case SExpr(e, _):
					if (exprSubscriptMutateInClosure(e, name, inClosure)) return true;
				case SReturn(e, _):
					if (e != null && exprSubscriptMutateInClosure(e, name, inClosure)) return true;
				case SAssign(_, _, v, _):
					if (exprSubscriptMutateInClosure(v, name, inClosure)) return true;
				case _:
			}
		}
		return false;
	}

	static function exprSubscriptMutateInClosure(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String,
		inClosure:Bool
	):Bool {
		return switch (e.kind) {
			case ELambda(_, _, TLBBlock(b)):
				stmtsSubscriptMutateInClosure(b, name, true);
			case ELambda(_, _, TLBExpr(inner)):
				exprSubscriptMutateInClosure(inner, name, true);
			case EExt(SESwiftClosure(_, _, _, b)):
				stmtsSubscriptMutateInClosure(b, name, true);
			case EBlockExpr(b, tail):
				stmtsSubscriptMutateInClosure(b, name, inClosure) || (tail != null && exprSubscriptMutateInClosure(tail, name, inClosure));
			case ECall(target, args):
				var tHit = switch (target) {
					case TCTMethod(r, _): exprSubscriptMutateInClosure(r, name, inClosure);
					case TCTClosure(c): exprSubscriptMutateInClosure(c, name, inClosure);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) if (exprSubscriptMutateInClosure(a, name, inClosure)) return true;
				false;
			case EExt(SELabeledCall(target, args)):
				var tHit = switch (target) {
					case TCTMethod(r, _): exprSubscriptMutateInClosure(r, name, inClosure);
					case TCTClosure(c): exprSubscriptMutateInClosure(c, name, inClosure);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) if (exprSubscriptMutateInClosure(a.value, name, inClosure)) return true;
				false;
			case ECond(c, t, f):
				exprSubscriptMutateInClosure(c, name, inClosure) || exprSubscriptMutateInClosure(t, name, inClosure) || exprSubscriptMutateInClosure(f, name, inClosure);
			case _: false;
		};
	}

	static function collectLocalDictDeclsInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		out:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, ty, _, init, _) if (isDictType(ty) && init != null):
					out.set(n, true);
				case SIf(_, tb, eb, _):
					collectLocalDictDeclsInStmts(tb, out);
					if (eb != null) collectLocalDictDeclsInStmts(eb, out);
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _):
					collectLocalDictDeclsInStmts(b, out);
				case SSwitch(_, arms, def, _):
					for (a in arms) collectLocalDictDeclsInStmts(a.body, out);
					if (def != null) collectLocalDictDeclsInStmts(def, out);
				case SBlock(b, _):
					collectLocalDictDeclsInStmts(b, out);
				case STryCatch(tb, _, _, cb, fb, _):
					collectLocalDictDeclsInStmts(tb, out);
					collectLocalDictDeclsInStmts(cb, out);
					if (fb != null) collectLocalDictDeclsInStmts(fb, out);
				case SExt(SSGuardLet(_, eb)):
					collectLocalDictDeclsInStmts(eb, out);
				case SExt(SSIfLet(_, tb, eb)):
					collectLocalDictDeclsInStmts(tb, out);
					if (eb != null) collectLocalDictDeclsInStmts(eb, out);
				case SExt(SSDoCatchTyped(db, clauses)):
					collectLocalDictDeclsInStmts(db, out);
					for (cl in clauses) {
						switch (cl) {
							case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b):
								collectLocalDictDeclsInStmts(b, out);
						}
					}
				case SExt(SSDefer(b)):
					collectLocalDictDeclsInStmts(b, out);
				case _:
			}
		}
	}

	static function collectLocalDictVarsInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targetMethodNames:Array<{cls:String, method:String, paramIdx:Int, unsafe:Bool}>,
		localDictDecls:Map<String, Bool>,
		out:Array<String>,
		checkSafety:Bool
	):Void {
		for (s in stmts) {
			switch (s) {
				case SExpr(e, _): collectLocalDictVarsInExpr(e, targetMethodNames, localDictDecls, out, checkSafety);
				case SLocal(_, _, _, init, _): if (init != null) collectLocalDictVarsInExpr(init, targetMethodNames, localDictDecls, out, checkSafety);
				case SReturn(e, _): if (e != null) collectLocalDictVarsInExpr(e, targetMethodNames, localDictDecls, out, checkSafety);
				case SAssign(lhs, _, v, _):
					collectLocalDictVarsInExpr(lhs, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInExpr(v, targetMethodNames, localDictDecls, out, checkSafety);
				case SIf(c, tb, eb, _):
					collectLocalDictVarsInExpr(c, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInStmts(tb, targetMethodNames, localDictDecls, out, checkSafety);
					if (eb != null) collectLocalDictVarsInStmts(eb, targetMethodNames, localDictDecls, out, checkSafety);
				case SWhile(c, b, _):
					collectLocalDictVarsInExpr(c, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
				case SDoWhile(b, c, _):
					collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInExpr(c, targetMethodNames, localDictDecls, out, checkSafety);
				case SForIter(_, it, b, _):
					collectLocalDictVarsInExpr(it, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
				case SForRange(_, st, en, _, b, _):
					collectLocalDictVarsInExpr(st, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInExpr(en, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
				case SSwitch(subj, arms, def, _):
					collectLocalDictVarsInExpr(subj, targetMethodNames, localDictDecls, out, checkSafety);
					for (a in arms) {
						if (a.guard != null) collectLocalDictVarsInExpr(a.guard, targetMethodNames, localDictDecls, out, checkSafety);
						collectLocalDictVarsInStmts(a.body, targetMethodNames, localDictDecls, out, checkSafety);
					}
					if (def != null) collectLocalDictVarsInStmts(def, targetMethodNames, localDictDecls, out, checkSafety);
				case SBlock(b, _):
					collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
				case STryCatch(tb, _, _, cb, fb, _):
					collectLocalDictVarsInStmts(tb, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInStmts(cb, targetMethodNames, localDictDecls, out, checkSafety);
					if (fb != null) collectLocalDictVarsInStmts(fb, targetMethodNames, localDictDecls, out, checkSafety);
				case SExt(SSGuardLet(bindings, eb)):
					for (bd in bindings) collectLocalDictVarsInExpr(bd.value, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInStmts(eb, targetMethodNames, localDictDecls, out, checkSafety);
				case SExt(SSIfLet(bindings, tb, eb)):
					for (bd in bindings) collectLocalDictVarsInExpr(bd.value, targetMethodNames, localDictDecls, out, checkSafety);
					collectLocalDictVarsInStmts(tb, targetMethodNames, localDictDecls, out, checkSafety);
					if (eb != null) collectLocalDictVarsInStmts(eb, targetMethodNames, localDictDecls, out, checkSafety);
				case SExt(SSDoCatchTyped(db, clauses)):
					collectLocalDictVarsInStmts(db, targetMethodNames, localDictDecls, out, checkSafety);
					for (cl in clauses) {
						switch (cl) {
							case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b):
								collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
						}
					}
				case SExt(SSDefer(b)):
					collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
				case _:
			}
		}
	}

	static function collectLocalDictVarsInExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		targetMethodNames:Array<{cls:String, method:String, paramIdx:Int, unsafe:Bool}>,
		localDictDecls:Map<String, Bool>,
		out:Array<String>,
		checkSafety:Bool
	):Void {
		switch (e.kind) {
			case ECall(TCTStaticMethod(cls, method), args):
				for (tm in targetMethodNames) {
					if (tm.cls == cls && tm.method == method) {
						if (tm.paramIdx >= args.length) {
							if (checkSafety) tm.unsafe = true;
						} else {
							switch (args[tm.paramIdx].kind) {
								case EIdent(an) if (localDictDecls.exists(an)):
									if (out.indexOf(an) < 0) out.push(an);
								case _:
									if (checkSafety) tm.unsafe = true;
							}
						}
					}
				}
				for (a in args) collectLocalDictVarsInExpr(a, targetMethodNames, localDictDecls, out, checkSafety);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(r, _): collectLocalDictVarsInExpr(r, targetMethodNames, localDictDecls, out, checkSafety);
					case TCTClosure(c): collectLocalDictVarsInExpr(c, targetMethodNames, localDictDecls, out, checkSafety);
					case _:
				}
				for (a in args) collectLocalDictVarsInExpr(a, targetMethodNames, localDictDecls, out, checkSafety);
			case EExt(SELabeledCall(TCTStaticMethod(cls, method), args)):
				for (tm in targetMethodNames) {
					if (tm.cls == cls && tm.method == method) {
						if (tm.paramIdx >= args.length) {
							if (checkSafety) tm.unsafe = true;
						} else {
							switch (args[tm.paramIdx].value.kind) {
								case EIdent(an) if (localDictDecls.exists(an)):
									if (out.indexOf(an) < 0) out.push(an);
								case _:
									if (checkSafety) tm.unsafe = true;
							}
						}
					}
				}
				for (a in args) collectLocalDictVarsInExpr(a.value, targetMethodNames, localDictDecls, out, checkSafety);
			case EExt(SELabeledCall(target, args)):
				switch (target) {
					case TCTMethod(r, _): collectLocalDictVarsInExpr(r, targetMethodNames, localDictDecls, out, checkSafety);
					case TCTClosure(c): collectLocalDictVarsInExpr(c, targetMethodNames, localDictDecls, out, checkSafety);
					case _:
				}
				for (a in args) collectLocalDictVarsInExpr(a.value, targetMethodNames, localDictDecls, out, checkSafety);
			case EBlockExpr(b, tail):
				collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
				if (tail != null) collectLocalDictVarsInExpr(tail, targetMethodNames, localDictDecls, out, checkSafety);
			case ELambda(_, _, TLBBlock(b)):
				collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
			case ELambda(_, _, TLBExpr(inner)):
				collectLocalDictVarsInExpr(inner, targetMethodNames, localDictDecls, out, checkSafety);
			case EExt(SESwiftClosure(_, _, _, b)):
				collectLocalDictVarsInStmts(b, targetMethodNames, localDictDecls, out, checkSafety);
			case EExt(SENilCoalesce(l, r)):
				collectLocalDictVarsInExpr(l, targetMethodNames, localDictDecls, out, checkSafety);
				collectLocalDictVarsInExpr(r, targetMethodNames, localDictDecls, out, checkSafety);
			case EExt(SEInOut(inner)) | EExt(SETryExpr(_, inner)) | EExt(SEForceUnwrap(inner)):
				collectLocalDictVarsInExpr(inner, targetMethodNames, localDictDecls, out, checkSafety);
			case EExt(SEStringInterp(_, exprs)):
				for (ex in exprs) collectLocalDictVarsInExpr(ex, targetMethodNames, localDictDecls, out, checkSafety);
			case ECond(c, t, f):
				collectLocalDictVarsInExpr(c, targetMethodNames, localDictDecls, out, checkSafety);
				collectLocalDictVarsInExpr(t, targetMethodNames, localDictDecls, out, checkSafety);
				collectLocalDictVarsInExpr(f, targetMethodNames, localDictDecls, out, checkSafety);
			case EBinary(_, l, r):
				collectLocalDictVarsInExpr(l, targetMethodNames, localDictDecls, out, checkSafety);
				collectLocalDictVarsInExpr(r, targetMethodNames, localDictDecls, out, checkSafety);
			case EUnary(_, operand):
				collectLocalDictVarsInExpr(operand, targetMethodNames, localDictDecls, out, checkSafety);
			case EField(r, _):
				collectLocalDictVarsInExpr(r, targetMethodNames, localDictDecls, out, checkSafety);
			case EIndex(r, idx):
				collectLocalDictVarsInExpr(r, targetMethodNames, localDictDecls, out, checkSafety);
				collectLocalDictVarsInExpr(idx, targetMethodNames, localDictDecls, out, checkSafety);
			case ECast(inner, _, _):
				collectLocalDictVarsInExpr(inner, targetMethodNames, localDictDecls, out, checkSafety);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectLocalDictVarsInExpr(el, targetMethodNames, localDictDecls, out, checkSafety);
			case _:
		}
	}

	static function rewriteDictLocalDecls(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		names:Array<String>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			out.push(switch (s) {
				case SLocal(n, ty, mut, init, sp) if (names.indexOf(n) >= 0 && isDictType(ty) && init != null):
					var boxedTy = wrapDictRefType(ty);
					var boxedInit = CoreAst.mkExpr(
						ECall(TCTNew("BoringDictRef", []), [init]),
						boxedTy,
						init.span
					);
					SLocal(n, boxedTy, mut, boxedInit, sp);
				case SIf(c, tb, eb, sp):
					SIf(c, rewriteDictLocalDecls(tb, names), eb != null ? rewriteDictLocalDecls(eb, names) : null, sp);
				case SWhile(c, b, sp):
					SWhile(c, rewriteDictLocalDecls(b, names), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(rewriteDictLocalDecls(b, names), c, sp);
				case SForIter(k, it, b, sp):
					SForIter(k, it, rewriteDictLocalDecls(b, names), sp);
				case SForRange(v, st, en, step, b, sp):
					SForRange(v, st, en, step, rewriteDictLocalDecls(b, names), sp);
				case SSwitch(subj, arms, def, sp):
					var outArms = [for (a in arms) {pattern: a.pattern, guard: a.guard, body: rewriteDictLocalDecls(a.body, names)}];
					SSwitch(subj, outArms, def != null ? rewriteDictLocalDecls(def, names) : null, sp);
				case SBlock(b, sp):
					SBlock(rewriteDictLocalDecls(b, names), sp);
				case STryCatch(tb, ex, ety, cb, fb, sp):
					STryCatch(
						rewriteDictLocalDecls(tb, names),
						ex,
						ety,
						rewriteDictLocalDecls(cb, names),
						fb != null ? rewriteDictLocalDecls(fb, names) : null,
						sp
					);
				case SExt(SSGuardLet(bindings, eb)):
					SExt(SSGuardLet(bindings, rewriteDictLocalDecls(eb, names)));
				case SExt(SSIfLet(bindings, tb, eb)):
					SExt(SSIfLet(bindings, rewriteDictLocalDecls(tb, names), eb != null ? rewriteDictLocalDecls(eb, names) : null));
				case SExt(SSDoCatchTyped(db, clauses)):
					var outClauses = [for (cl in clauses) switch (cl) {
						case SCCWildcard(b): SCCWildcard(rewriteDictLocalDecls(b, names));
						case SCCBind(n, b): SCCBind(n, rewriteDictLocalDecls(b, names));
						case SCCType(n, t, b): SCCType(n, t, rewriteDictLocalDecls(b, names));
						case SCCEnum(en, vn, bs, b): SCCEnum(en, vn, bs, rewriteDictLocalDecls(b, names));
					}];
					SExt(SSDoCatchTyped(rewriteDictLocalDecls(db, names), outClauses));
				case SExt(SSDefer(b)):
					SExt(SSDefer(rewriteDictLocalDecls(b, names)));
				case _: s;
			});
		}
		return out;
	}

	static function forEachProgramBody(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		fn:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>->Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Void {
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						for (m in cls.staticMethods) {
							if (m.body != null) m.body = fn(m.body);
						}
						for (m in cls.methods) {
							if (m.body != null) m.body = fn(m.body);
						}
						if (cls.ctor != null && cls.ctor.body != null) {
							cls.ctor.body = fn(cls.ctor.body);
						}
					case DTestSuite(_, helpers, staticHelpers, cases, _):
						for (h in helpers) {
							if (h.body != null) h.body = fn(h.body);
						}
						for (sh in staticHelpers) {
							if (sh.body != null) sh.body = fn(sh.body);
						}
						for (tc in cases) {
							tc.body = fn(tc.body);
						}
					case DFunc(f):
						if (f.body != null) f.body = fn(f.body);
					case _:
				}
			}
		}
	}

	static function boxMutatedDictParams(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		var candidates = new Array<{cls:String, method:String, paramIdx:Int, unsafe:Bool}>();
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						for (m in cls.staticMethods) {
							if (m.body == null) continue;
							var pi = 0;
							while (pi < m.params.length) {
								var p = m.params[pi];
								if (isDictType(p.ty) && stmtsSubscriptMutateInClosure(m.body, p.name, false)) {
									candidates.push({cls: cls.name, method: m.name, paramIdx: pi, unsafe: false});
								}
								pi = pi + 1;
							}
						}
					case _:
				}
			}
		}
		if (candidates.length == 0) return;
		forEachProgramBody(prog, function(body) {
			var localDictDecls = new Map<String, Bool>();
			collectLocalDictDeclsInStmts(body, localDictDecls);
			var unused = new Array<String>();
			collectLocalDictVarsInStmts(body, candidates, localDictDecls, unused, true);
			return body;
		});
		var safeTargets = [for (c in candidates) if (!c.unsafe) c];
		if (safeTargets.length == 0) return;
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						for (m in cls.staticMethods) {
							for (st in safeTargets) {
								if (st.cls == cls.name && st.method == m.name && st.paramIdx < m.params.length) {
									m.params[st.paramIdx].ty = wrapDictRefType(m.params[st.paramIdx].ty);
								}
							}
						}
					case _:
				}
			}
		}
		forEachProgramBody(prog, function(body) {
			var localDictDecls = new Map<String, Bool>();
			collectLocalDictDeclsInStmts(body, localDictDecls);
			var localNames = new Array<String>();
			collectLocalDictVarsInStmts(body, safeTargets, localDictDecls, localNames, false);
			return localNames.length > 0 ? rewriteDictLocalDecls(body, localNames) : body;
		});
	}

	static function isArrayRefCandidate(ty:Null<TType<SwiftTyExt>>):Bool {
		return switch (ty) {
			case TTyArray(_, _): true;
			case TTyNamed(_, "Array", args) if (args.length == 1): true;
			case _: false;
		};
	}

	static function wrapArrayRefType(ty:TType<SwiftTyExt>):TType<SwiftTyExt> {
		return switch (ty) {
			case TTyArray(et, _):
				TTyNamed("BoringArrayRef", "BoringArrayRef", [et]);
			case TTyNamed(_, "Array", args) if (args.length == 1):
				TTyNamed("BoringArrayRef", "BoringArrayRef", args);
			case _: ty;
		};
	}

	static function isArrayMutatingMethod(name:String):Bool {
		return name == "append" || name == "push" || name == "insert" || name == "remove"
			|| name == "removeLast" || name == "removeAll" || name == "popLast";
	}

	static function stmtsArrayMutateInClosure(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String,
		inClosure:Bool
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SAssign({kind: EIndex({kind: EIdent(n)}, _)}, _, _, _) if (inClosure && n == name):
					return true;
				case SIf(c, tb, eb, _):
					if (exprArrayMutateInClosure(c, name, inClosure)) return true;
					if (stmtsArrayMutateInClosure(tb, name, inClosure)) return true;
					if (eb != null && stmtsArrayMutateInClosure(eb, name, inClosure)) return true;
				case SWhile(c, b, _):
					if (exprArrayMutateInClosure(c, name, inClosure)) return true;
					if (stmtsArrayMutateInClosure(b, name, inClosure)) return true;
				case SDoWhile(b, c, _):
					if (stmtsArrayMutateInClosure(b, name, inClosure)) return true;
					if (exprArrayMutateInClosure(c, name, inClosure)) return true;
				case SForIter(_, it, b, _):
					if (exprArrayMutateInClosure(it, name, inClosure)) return true;
					if (stmtsArrayMutateInClosure(b, name, inClosure)) return true;
				case SForRange(_, st, en, _, b, _):
					if (exprArrayMutateInClosure(st, name, inClosure)) return true;
					if (exprArrayMutateInClosure(en, name, inClosure)) return true;
					if (stmtsArrayMutateInClosure(b, name, inClosure)) return true;
				case SSwitch(subj, arms, def, _):
					if (exprArrayMutateInClosure(subj, name, inClosure)) return true;
					for (a in arms) if (stmtsArrayMutateInClosure(a.body, name, inClosure)) return true;
					if (def != null && stmtsArrayMutateInClosure(def, name, inClosure)) return true;
				case SBlock(b, _):
					if (stmtsArrayMutateInClosure(b, name, inClosure)) return true;
				case SLocal(_, _, _, init, _):
					if (init != null && exprArrayMutateInClosure(init, name, inClosure)) return true;
				case SExpr(e, _):
					if (exprArrayMutateInClosure(e, name, inClosure)) return true;
				case SReturn(e, _):
					if (e != null && exprArrayMutateInClosure(e, name, inClosure)) return true;
				case SAssign(_, _, v, _):
					if (exprArrayMutateInClosure(v, name, inClosure)) return true;
				case _:
			}
		}
		return false;
	}

	static function exprArrayMutateInClosure(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String,
		inClosure:Bool
	):Bool {
		return switch (e.kind) {
			case ELambda(_, _, TLBBlock(b)):
				stmtsArrayMutateInClosure(b, name, true);
			case ELambda(_, _, TLBExpr(inner)):
				exprArrayMutateInClosure(inner, name, true);
			case EExt(SESwiftClosure(_, _, _, b)):
				stmtsArrayMutateInClosure(b, name, true);
			case EBlockExpr(b, tail):
				stmtsArrayMutateInClosure(b, name, inClosure) || (tail != null && exprArrayMutateInClosure(tail, name, inClosure));
			case ECall(TCTMethod({kind: EIdent(n)}, m), _) if (inClosure && n == name && isArrayMutatingMethod(m)):
				true;
			case ECall(target, args):
				var tHit = switch (target) {
					case TCTMethod(r, _): exprArrayMutateInClosure(r, name, inClosure);
					case TCTClosure(c): exprArrayMutateInClosure(c, name, inClosure);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) if (exprArrayMutateInClosure(a, name, inClosure)) return true;
				false;
			case EExt(SELabeledCall(target, args)):
				var tHit = switch (target) {
					case TCTMethod(r, _): exprArrayMutateInClosure(r, name, inClosure);
					case TCTClosure(c): exprArrayMutateInClosure(c, name, inClosure);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) if (exprArrayMutateInClosure(a.value, name, inClosure)) return true;
				false;
			case ECond(c, t, f):
				exprArrayMutateInClosure(c, name, inClosure) || exprArrayMutateInClosure(t, name, inClosure) || exprArrayMutateInClosure(f, name, inClosure);
			case _: false;
		};
	}

	static function wrapFnTypeParam(ty:TType<SwiftTyExt>, paramIdx:Int):TType<SwiftTyExt> {
		return switch (ty) {
			case TTyFn(params, ret) if (paramIdx < params.length):
				var outParams = new Array<{name:String, ty:TType<SwiftTyExt>, isOptional:Bool}>();
				var i = 0;
				while (i < params.length) {
					var p = params[i];
					if (i == paramIdx && isArrayRefCandidate(p.ty)) {
						outParams.push({name: p.name, ty: wrapArrayRefType(p.ty), isOptional: p.isOptional});
					} else {
						outParams.push(p);
					}
					i = i + 1;
				}
				TTyFn(outParams, ret);
			case _: ty;
		};
	}

	static function isBoxedArrayTarget(
		targets:Array<{fnName:String, paramIdx:Int}>,
		calleeName:String,
		paramIdx:Int
	):Bool {
		for (t in targets) {
			if (t.fnName == calleeName && t.paramIdx == paramIdx) return true;
		}
		return false;
	}

	static function collectArrayRefCallArgsInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targets:Array<{fnName:String, paramIdx:Int}>,
		shadowed:Array<String>,
		out:Array<String>
	):Void {
		var localShadow = shadowed.copy();
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _):
					if (init != null) collectArrayRefCallArgsInExpr(init, targets, localShadow, out);
				case SExpr(e, _):
					collectArrayRefCallArgsInExpr(e, targets, localShadow, out);
				case SReturn(e, _):
					if (e != null) collectArrayRefCallArgsInExpr(e, targets, localShadow, out);
				case SAssign(lhs, _, rhs, _):
					collectArrayRefCallArgsInExpr(lhs, targets, localShadow, out);
					collectArrayRefCallArgsInExpr(rhs, targets, localShadow, out);
				case SIf(c, tb, eb, _):
					collectArrayRefCallArgsInExpr(c, targets, localShadow, out);
					collectArrayRefCallArgsInStmts(tb, targets, localShadow, out);
					if (eb != null) collectArrayRefCallArgsInStmts(eb, targets, localShadow, out);
				case SWhile(c, b, _):
					collectArrayRefCallArgsInExpr(c, targets, localShadow, out);
					collectArrayRefCallArgsInStmts(b, targets, localShadow, out);
				case SDoWhile(b, c, _):
					collectArrayRefCallArgsInStmts(b, targets, localShadow, out);
					collectArrayRefCallArgsInExpr(c, targets, localShadow, out);
				case SForIter(k, it, b, _):
					collectArrayRefCallArgsInExpr(it, targets, localShadow, out);
					var bodyShadow = localShadow.copy();
					if (bodyShadow.indexOf(k) < 0) bodyShadow.push(k);
					collectArrayRefCallArgsInStmts(b, targets, bodyShadow, out);
				case SForRange(v, st, en, _, b, _):
					collectArrayRefCallArgsInExpr(st, targets, localShadow, out);
					collectArrayRefCallArgsInExpr(en, targets, localShadow, out);
					var bodyShadow = localShadow.copy();
					if (bodyShadow.indexOf(v) < 0) bodyShadow.push(v);
					collectArrayRefCallArgsInStmts(b, targets, bodyShadow, out);
				case SSwitch(subj, arms, def, _):
					collectArrayRefCallArgsInExpr(subj, targets, localShadow, out);
					for (a in arms) {
						if (a.guard != null) collectArrayRefCallArgsInExpr(a.guard, targets, localShadow, out);
						collectArrayRefCallArgsInStmts(a.body, targets, localShadow, out);
					}
					if (def != null) collectArrayRefCallArgsInStmts(def, targets, localShadow, out);
				case STryCatch(tb, cn, _, cb, fb, _):
					collectArrayRefCallArgsInStmts(tb, targets, localShadow, out);
					var catchShadow = localShadow.copy();
					if (cn != null && catchShadow.indexOf(cn) < 0) catchShadow.push(cn);
					collectArrayRefCallArgsInStmts(cb, targets, catchShadow, out);
					if (fb != null) collectArrayRefCallArgsInStmts(fb, targets, localShadow, out);
				case SThrow(e, _):
					collectArrayRefCallArgsInExpr(e, targets, localShadow, out);
				case SBlock(b, _):
					collectArrayRefCallArgsInStmts(b, targets, localShadow, out);
				case SExt(ext):
					switch (ext) {
						case SSGuardLet(bs, eb):
							for (b in bs) {
								collectArrayRefCallArgsInExpr(b.value, targets, localShadow, out);
								if (localShadow.indexOf(b.name) < 0) localShadow.push(b.name);
							}
							collectArrayRefCallArgsInStmts(eb, targets, localShadow, out);
						case SSIfLet(bs, tb, eb):
							var thenShadow = localShadow.copy();
							for (b in bs) {
								collectArrayRefCallArgsInExpr(b.value, targets, thenShadow, out);
								if (thenShadow.indexOf(b.name) < 0) thenShadow.push(b.name);
							}
							collectArrayRefCallArgsInStmts(tb, targets, thenShadow, out);
							if (eb != null) collectArrayRefCallArgsInStmts(eb, targets, localShadow, out);
						case SSDoCatchTyped(db, cs):
							collectArrayRefCallArgsInStmts(db, targets, localShadow, out);
							for (c in cs) {
								var catchShadow = localShadow.copy();
								var cb = switch (c) {
									case SCCWildcard(b): b;
									case SCCBind(en, b):
										if (catchShadow.indexOf(en) < 0) catchShadow.push(en);
										b;
									case SCCType(en, _, b):
										if (catchShadow.indexOf(en) < 0) catchShadow.push(en);
										b;
									case SCCEnum(en, _, binds, b):
										if (en != null && catchShadow.indexOf(en) < 0) catchShadow.push(en);
										for (bn in binds) if (catchShadow.indexOf(bn) < 0) catchShadow.push(bn);
										b;
								};
								collectArrayRefCallArgsInStmts(cb, targets, catchShadow, out);
							}
						case SSDefer(b):
							collectArrayRefCallArgsInStmts(b, targets, localShadow, out);
					}
				case _:
			}
		}
	}

	static function collectArrayRefCallArgsInExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		targets:Array<{fnName:String, paramIdx:Int}>,
		shadowed:Array<String>,
		out:Array<String>
	):Void {
		switch (e.kind) {
			case ECall(target, args):
				var calleeName:Null<String> = switch (target) {
					case TCTClosure({kind: EIdent(cn)}): cn;
					case _: null;
				};
				if (calleeName != null) {
					var i = 0;
					while (i < args.length) {
						if (isBoxedArrayTarget(targets, calleeName, i)) {
							switch (args[i].kind) {
								case EIdent(an) if (shadowed.indexOf(an) < 0 && out.indexOf(an) < 0):
									out.push(an);
								case _:
							}
						}
						i = i + 1;
					}
				}
				switch (target) {
					case TCTMethod(r, _): collectArrayRefCallArgsInExpr(r, targets, shadowed, out);
					case TCTClosure(c): collectArrayRefCallArgsInExpr(c, targets, shadowed, out);
					case _:
				}
				for (a in args) collectArrayRefCallArgsInExpr(a, targets, shadowed, out);
			case EExt(SELabeledCall(target, args)):
				var calleeName:Null<String> = switch (target) {
					case TCTClosure({kind: EIdent(cn)}): cn;
					case _: null;
				};
				if (calleeName != null) {
					var i = 0;
					while (i < args.length) {
						if (isBoxedArrayTarget(targets, calleeName, i)) {
							switch (args[i].value.kind) {
								case EIdent(an) if (shadowed.indexOf(an) < 0 && out.indexOf(an) < 0):
									out.push(an);
								case _:
							}
						}
						i = i + 1;
					}
				}
				switch (target) {
					case TCTMethod(r, _): collectArrayRefCallArgsInExpr(r, targets, shadowed, out);
					case TCTClosure(c): collectArrayRefCallArgsInExpr(c, targets, shadowed, out);
					case _:
				}
				for (a in args) collectArrayRefCallArgsInExpr(a.value, targets, shadowed, out);
			case EBlockExpr(b, tail):
				collectArrayRefCallArgsInStmts(b, targets, shadowed, out);
				if (tail != null) collectArrayRefCallArgsInExpr(tail, targets, shadowed, out);
			case ELambda(params, _, TLBBlock(b)):
				var bodyShadow = shadowed.copy();
				for (p in params) if (bodyShadow.indexOf(p.name) < 0) bodyShadow.push(p.name);
				collectArrayRefCallArgsInStmts(b, targets, bodyShadow, out);
			case ELambda(params, _, TLBExpr(inner)):
				var bodyShadow = shadowed.copy();
				for (p in params) if (bodyShadow.indexOf(p.name) < 0) bodyShadow.push(p.name);
				collectArrayRefCallArgsInExpr(inner, targets, bodyShadow, out);
			case EExt(SESwiftClosure(params, _, _, b)):
				var bodyShadow = shadowed.copy();
				for (p in params) if (bodyShadow.indexOf(p.name) < 0) bodyShadow.push(p.name);
				collectArrayRefCallArgsInStmts(b, targets, bodyShadow, out);
			case ECond(c, t, f):
				collectArrayRefCallArgsInExpr(c, targets, shadowed, out);
				collectArrayRefCallArgsInExpr(t, targets, shadowed, out);
				collectArrayRefCallArgsInExpr(f, targets, shadowed, out);
			case EBinary(_, l, r):
				collectArrayRefCallArgsInExpr(l, targets, shadowed, out);
				collectArrayRefCallArgsInExpr(r, targets, shadowed, out);
			case EUnary(_, operand):
				collectArrayRefCallArgsInExpr(operand, targets, shadowed, out);
			case EField(recv, _):
				collectArrayRefCallArgsInExpr(recv, targets, shadowed, out);
			case EIndex(recv, idx):
				collectArrayRefCallArgsInExpr(recv, targets, shadowed, out);
				collectArrayRefCallArgsInExpr(idx, targets, shadowed, out);
			case ECast(inner, _, _):
				collectArrayRefCallArgsInExpr(inner, targets, shadowed, out);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectArrayRefCallArgsInExpr(el, targets, shadowed, out);
			case _:
		}
	}

	static function rewriteBoxedArrayArgsInExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		targets:Array<{fnName:String, paramIdx:Int}>,
		boxedVars:Map<String, TType<SwiftTyExt>>,
		calledVars:Array<String>,
		keepAsRef:Bool
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var kind = switch (e.kind) {
			case EIdent(n) if (!keepAsRef && boxedVars.exists(n)):
				var origTy = boxedVars.get(n);
				var refExpr = CoreAst.mkExpr(EIdent(n), wrapArrayRefType(origTy), e.span);
				return CoreAst.mkExpr(EField(refExpr, "value"), origTy, e.span);
			case ECall(target, args):
				var calleeName:Null<String> = switch (target) {
					case TCTClosure({kind: EIdent(cn)}): cn;
					case _: null;
				};
				var newTarget = switch (target) {
					case TCTMethod(r, m):
						var recvKeep = (m == "append" || m == "count");
						TCTMethod(rewriteBoxedArrayArgsInExpr(r, targets, boxedVars, calledVars, recvKeep), m);
					case TCTClosure(c):
						TCTClosure(rewriteBoxedArrayArgsInExpr(c, targets, boxedVars, calledVars, false));
					case _: target;
				};
				var outArgs = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				var i = 0;
				while (i < args.length) {
					var argKeep = calleeName != null && isBoxedArrayTarget(targets, calleeName, i);
					outArgs.push(rewriteBoxedArrayArgsInExpr(args[i], targets, boxedVars, calledVars, argKeep));
					i = i + 1;
				}
				ECall(newTarget, outArgs);
			case EExt(SELabeledCall(target, args)):
				var calleeName:Null<String> = switch (target) {
					case TCTClosure({kind: EIdent(cn)}): cn;
					case _: null;
				};
				var newTarget = switch (target) {
					case TCTMethod(r, m):
						var recvKeep = (m == "append" || m == "count");
						TCTMethod(rewriteBoxedArrayArgsInExpr(r, targets, boxedVars, calledVars, recvKeep), m);
					case TCTClosure(c):
						TCTClosure(rewriteBoxedArrayArgsInExpr(c, targets, boxedVars, calledVars, false));
					case _: target;
				};
				var outArgs = new Array<{label:Null<String>, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				var i = 0;
				while (i < args.length) {
					var argKeep = calleeName != null && isBoxedArrayTarget(targets, calleeName, i);
					outArgs.push({label: args[i].label, value: rewriteBoxedArrayArgsInExpr(args[i].value, targets, boxedVars, calledVars, argKeep)});
					i = i + 1;
				}
				EExt(SELabeledCall(newTarget, outArgs));
			case EField(recv, fname):
				var recvKeep = fname == "count" || fname == "value";
				EField(rewriteBoxedArrayArgsInExpr(recv, targets, boxedVars, calledVars, recvKeep), fname);
			case EIndex(recv, idx):
				EIndex(
					rewriteBoxedArrayArgsInExpr(recv, targets, boxedVars, calledVars, true),
					rewriteBoxedArrayArgsInExpr(idx, targets, boxedVars, calledVars, false)
				);
			case EBinary(op, l, r):
				EBinary(
					op,
					rewriteBoxedArrayArgsInExpr(l, targets, boxedVars, calledVars, false),
					rewriteBoxedArrayArgsInExpr(r, targets, boxedVars, calledVars, false)
				);
			case EUnary(op, operand):
				EUnary(op, rewriteBoxedArrayArgsInExpr(operand, targets, boxedVars, calledVars, false));
			case ECond(c, t, f):
				ECond(
					rewriteBoxedArrayArgsInExpr(c, targets, boxedVars, calledVars, false),
					rewriteBoxedArrayArgsInExpr(t, targets, boxedVars, calledVars, false),
					rewriteBoxedArrayArgsInExpr(f, targets, boxedVars, calledVars, false)
				);
			case ECast(inner, ty, kind2):
				ECast(rewriteBoxedArrayArgsInExpr(inner, targets, boxedVars, calledVars, false), ty, kind2);
			case EArrayLit(elems):
				EArrayLit([for (el in elems) rewriteBoxedArrayArgsInExpr(el, targets, boxedVars, calledVars, false)]);
			case ETupleLit(elems):
				ETupleLit([for (el in elems) rewriteBoxedArrayArgsInExpr(el, targets, boxedVars, calledVars, false)]);
			case EBlockExpr(b, tail):
				var nb = rewriteBoxedArrayArgsInStmts(b, targets, boxedVars, calledVars);
				var nt = tail != null ? rewriteBoxedArrayArgsInExpr(tail, targets, boxedVars, calledVars, false) : null;
				EBlockExpr(nb, nt);
			case ELambda(params, ret, TLBBlock(b)):
				var innerBoxed = copyTyMapExcluding(boxedVars, [for (p in params) p.name]);
				ELambda(params, ret, TLBBlock(rewriteBoxedArrayArgsInStmts(b, targets, innerBoxed, calledVars)));
			case ELambda(params, ret, TLBExpr(inner)):
				var innerBoxed = copyTyMapExcluding(boxedVars, [for (p in params) p.name]);
				ELambda(params, ret, TLBExpr(rewriteBoxedArrayArgsInExpr(inner, targets, innerBoxed, calledVars, false)));
			case EExt(SESwiftClosure(params, ret, isEsc, b)):
				var innerBoxed = copyTyMapExcluding(boxedVars, [for (p in params) p.name]);
				EExt(SESwiftClosure(params, ret, isEsc, rewriteBoxedArrayArgsInStmts(b, targets, innerBoxed, calledVars)));
			case EExt(SEForceUnwrap(inner)):
				EExt(SEForceUnwrap(rewriteBoxedArrayArgsInExpr(inner, targets, boxedVars, calledVars, false)));
			case _: e.kind;
		};
		return CoreAst.mkExpr(kind, e.ty, e.span);
	}

	static function copyTyMapExcluding(
		src:Map<String, TType<SwiftTyExt>>,
		excluded:Array<String>
	):Map<String, TType<SwiftTyExt>> {
		var dst = new Map<String, TType<SwiftTyExt>>();
		for (k in src.keys()) {
			if (excluded.indexOf(k) < 0) dst.set(k, src.get(k));
		}
		return dst;
	}

	static function rewriteBoxedArrayArgsInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		targets:Array<{fnName:String, paramIdx:Int}>,
		outerBoxed:Map<String, TType<SwiftTyExt>>,
		calledVars:Array<String>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var activeBoxed = copyTyMapExcluding(outerBoxed, []);
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			switch (s) {
				case SLocal(n, ty, mut, init, sp):
					var newInit = init != null ? rewriteBoxedArrayArgsInExpr(init, targets, activeBoxed, calledVars, false) : null;
					var shouldBox = isArrayRefCandidate(ty) && newInit != null && calledVars.indexOf(n) >= 0;
					if (shouldBox) {
						var boxedTy = wrapArrayRefType(ty);
						var boxedInit = CoreAst.mkExpr(
							ECall(TCTNew("BoringArrayRef", []), [newInit]),
							boxedTy,
							newInit.span
						);
						activeBoxed.set(n, ty);
						out.push(SLocal(n, boxedTy, mut, boxedInit, sp));
					} else {
						if (activeBoxed.exists(n)) activeBoxed.remove(n);
						out.push(SLocal(n, ty, mut, newInit, sp));
					}
				case SExpr(e, sp):
					out.push(SExpr(rewriteBoxedArrayArgsInExpr(e, targets, activeBoxed, calledVars, false), sp));
				case SReturn(e, sp):
					out.push(SReturn(e != null ? rewriteBoxedArrayArgsInExpr(e, targets, activeBoxed, calledVars, false) : null, sp));
				case SAssign(lhs, op, rhs, sp):
					out.push(SAssign(
						rewriteBoxedArrayArgsInExpr(lhs, targets, activeBoxed, calledVars, false),
						op,
						rewriteBoxedArrayArgsInExpr(rhs, targets, activeBoxed, calledVars, false),
						sp
					));
				case SIf(c, tb, eb, sp):
					out.push(SIf(
						rewriteBoxedArrayArgsInExpr(c, targets, activeBoxed, calledVars, false),
						rewriteBoxedArrayArgsInStmts(tb, targets, activeBoxed, calledVars),
						eb != null ? rewriteBoxedArrayArgsInStmts(eb, targets, activeBoxed, calledVars) : null,
						sp
					));
				case SWhile(c, b, sp):
					out.push(SWhile(
						rewriteBoxedArrayArgsInExpr(c, targets, activeBoxed, calledVars, false),
						rewriteBoxedArrayArgsInStmts(b, targets, activeBoxed, calledVars),
						sp
					));
				case SDoWhile(b, c, sp):
					out.push(SDoWhile(
						rewriteBoxedArrayArgsInStmts(b, targets, activeBoxed, calledVars),
						rewriteBoxedArrayArgsInExpr(c, targets, activeBoxed, calledVars, false),
						sp
					));
				case SForIter(k, it, b, sp):
					var innerBoxed = copyTyMapExcluding(activeBoxed, [k]);
					out.push(SForIter(
						k,
						rewriteBoxedArrayArgsInExpr(it, targets, activeBoxed, calledVars, false),
						rewriteBoxedArrayArgsInStmts(b, targets, innerBoxed, calledVars),
						sp
					));
				case SForRange(v, st, en, step, b, sp):
					var innerBoxed = copyTyMapExcluding(activeBoxed, [v]);
					out.push(SForRange(
						v,
						rewriteBoxedArrayArgsInExpr(st, targets, activeBoxed, calledVars, false),
						rewriteBoxedArrayArgsInExpr(en, targets, activeBoxed, calledVars, false),
						step,
						rewriteBoxedArrayArgsInStmts(b, targets, innerBoxed, calledVars),
						sp
					));
				case SSwitch(subj, arms, def, sp):
					var outArms = [for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? rewriteBoxedArrayArgsInExpr(a.guard, targets, activeBoxed, calledVars, false) : null,
						body: rewriteBoxedArrayArgsInStmts(a.body, targets, activeBoxed, calledVars)
					}];
					out.push(SSwitch(
						rewriteBoxedArrayArgsInExpr(subj, targets, activeBoxed, calledVars, false),
						outArms,
						def != null ? rewriteBoxedArrayArgsInStmts(def, targets, activeBoxed, calledVars) : null,
						sp
					));
				case STryCatch(tb, cn, ct, cb, fb, sp):
					var catchBoxed = cn != null ? copyTyMapExcluding(activeBoxed, [cn]) : activeBoxed;
					out.push(STryCatch(
						rewriteBoxedArrayArgsInStmts(tb, targets, activeBoxed, calledVars),
						cn,
						ct,
						rewriteBoxedArrayArgsInStmts(cb, targets, catchBoxed, calledVars),
						fb != null ? rewriteBoxedArrayArgsInStmts(fb, targets, activeBoxed, calledVars) : null,
						sp
					));
				case SThrow(e, sp):
					out.push(SThrow(rewriteBoxedArrayArgsInExpr(e, targets, activeBoxed, calledVars, false), sp));
				case SBlock(b, sp):
					out.push(SBlock(rewriteBoxedArrayArgsInStmts(b, targets, activeBoxed, calledVars), sp));
				case SExt(ext):
					out.push(SExt(switch (ext) {
						case SSGuardLet(bs, eb):
							var outBs = [];
							for (b in bs) {
								outBs.push({name: b.name, value: rewriteBoxedArrayArgsInExpr(b.value, targets, activeBoxed, calledVars, false)});
								if (activeBoxed.exists(b.name)) activeBoxed.remove(b.name);
							}
							SSGuardLet(outBs, rewriteBoxedArrayArgsInStmts(eb, targets, activeBoxed, calledVars));
						case SSIfLet(bs, tb, eb):
							var thenBoxed = copyTyMapExcluding(activeBoxed, []);
							var outBs = [];
							for (b in bs) {
								outBs.push({name: b.name, value: rewriteBoxedArrayArgsInExpr(b.value, targets, thenBoxed, calledVars, false)});
								if (thenBoxed.exists(b.name)) thenBoxed.remove(b.name);
							}
							SSIfLet(
								outBs,
								rewriteBoxedArrayArgsInStmts(tb, targets, thenBoxed, calledVars),
								eb != null ? rewriteBoxedArrayArgsInStmts(eb, targets, activeBoxed, calledVars) : null
							);
						case SSDoCatchTyped(db, cs):
							var outCs = [for (c in cs) switch (c) {
								case SCCWildcard(b): SCCWildcard(rewriteBoxedArrayArgsInStmts(b, targets, activeBoxed, calledVars));
								case SCCBind(en, b): SCCBind(en, rewriteBoxedArrayArgsInStmts(b, targets, copyTyMapExcluding(activeBoxed, [en]), calledVars));
								case SCCType(en, et, b): SCCType(en, et, rewriteBoxedArrayArgsInStmts(b, targets, copyTyMapExcluding(activeBoxed, [en]), calledVars));
								case SCCEnum(en, cn, binds, b):
									var excl = binds.copy();
									if (en != null) excl.push(en);
									SCCEnum(en, cn, binds, rewriteBoxedArrayArgsInStmts(b, targets, copyTyMapExcluding(activeBoxed, excl), calledVars));
							}];
							SSDoCatchTyped(rewriteBoxedArrayArgsInStmts(db, targets, activeBoxed, calledVars), outCs);
						case SSDefer(b):
							SSDefer(rewriteBoxedArrayArgsInStmts(b, targets, activeBoxed, calledVars));
					}));
				case _:
					out.push(s);
			}
		}
		return out;
	}

	static function collectNestedArrayDeclNames(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		out:Map<String, Bool>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, _, _):
					out.set(n, true);
				case SIf(_, tb, eb, _):
					collectNestedArrayDeclNames(tb, out);
					if (eb != null) collectNestedArrayDeclNames(eb, out);
				case SWhile(_, b, _) | SDoWhile(b, _, _):
					collectNestedArrayDeclNames(b, out);
				case SForIter(k, _, b, _):
					out.set(k, true);
					collectNestedArrayDeclNames(b, out);
				case SForRange(v, _, _, _, b, _):
					out.set(v, true);
					collectNestedArrayDeclNames(b, out);
				case SSwitch(_, arms, def, _):
					for (a in arms) collectNestedArrayDeclNames(a.body, out);
					if (def != null) collectNestedArrayDeclNames(def, out);
				case SBlock(b, _):
					collectNestedArrayDeclNames(b, out);
				case STryCatch(tb, ex, _, cb, fb, _):
					collectNestedArrayDeclNames(tb, out);
					if (ex != null) out.set(ex, true);
					collectNestedArrayDeclNames(cb, out);
					if (fb != null) collectNestedArrayDeclNames(fb, out);
				case SExt(SSGuardLet(bindings, eb)):
					for (bd in bindings) out.set(bd.name, true);
					collectNestedArrayDeclNames(eb, out);
				case SExt(SSIfLet(bindings, tb, eb)):
					for (bd in bindings) out.set(bd.name, true);
					collectNestedArrayDeclNames(tb, out);
					if (eb != null) collectNestedArrayDeclNames(eb, out);
				case SExt(SSDoCatchTyped(db, clauses)):
					collectNestedArrayDeclNames(db, out);
					for (cl in clauses) {
						switch (cl) {
							case SCCWildcard(b): collectNestedArrayDeclNames(b, out);
							case SCCBind(n, b): out.set(n, true); collectNestedArrayDeclNames(b, out);
							case SCCType(n, _, b): out.set(n, true); collectNestedArrayDeclNames(b, out);
							case SCCEnum(_, _, bs, b):
								for (bn in bs) out.set(bn, true);
								collectNestedArrayDeclNames(b, out);
						}
					}
				case SExt(SSDefer(b)):
					collectNestedArrayDeclNames(b, out);
				case _:
			}
		}
	}

	static function checkArrayClosureCallSafetyInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		candidates:Array<{fnName:String, paramIdx:Int, unsafe:Bool}>,
		directLocals:Map<String, Int>,
		nestedShadowed:Map<String, Bool>,
		shadowed:Array<String>,
		out:Array<String>
	):Void {
		var localShadow = shadowed.copy();
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, init, _):
					if (init != null) checkArrayClosureCallSafetyInExpr(init, candidates, directLocals, nestedShadowed, localShadow, out);
					if (localShadow.indexOf(n) < 0 && !directLocals.exists(n)) localShadow.push(n);
				case SExpr(e, _):
					checkArrayClosureCallSafetyInExpr(e, candidates, directLocals, nestedShadowed, localShadow, out);
				case SReturn(e, _):
					if (e != null) checkArrayClosureCallSafetyInExpr(e, candidates, directLocals, nestedShadowed, localShadow, out);
				case SAssign(lhs, _, rhs, _):
					checkArrayClosureCallSafetyInExpr(lhs, candidates, directLocals, nestedShadowed, localShadow, out);
					checkArrayClosureCallSafetyInExpr(rhs, candidates, directLocals, nestedShadowed, localShadow, out);
				case SIf(c, tb, eb, _):
					checkArrayClosureCallSafetyInExpr(c, candidates, directLocals, nestedShadowed, localShadow, out);
					checkArrayClosureCallSafetyInStmts(tb, candidates, directLocals, nestedShadowed, localShadow, out);
					if (eb != null) checkArrayClosureCallSafetyInStmts(eb, candidates, directLocals, nestedShadowed, localShadow, out);
				case SWhile(c, b, _):
					checkArrayClosureCallSafetyInExpr(c, candidates, directLocals, nestedShadowed, localShadow, out);
					checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, localShadow, out);
				case SDoWhile(b, c, _):
					checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, localShadow, out);
					checkArrayClosureCallSafetyInExpr(c, candidates, directLocals, nestedShadowed, localShadow, out);
				case SForIter(k, it, b, _):
					checkArrayClosureCallSafetyInExpr(it, candidates, directLocals, nestedShadowed, localShadow, out);
					var bs = localShadow.copy();
					if (bs.indexOf(k) < 0) bs.push(k);
					checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, bs, out);
				case SForRange(v, st, en, _, b, _):
					checkArrayClosureCallSafetyInExpr(st, candidates, directLocals, nestedShadowed, localShadow, out);
					checkArrayClosureCallSafetyInExpr(en, candidates, directLocals, nestedShadowed, localShadow, out);
					var bs = localShadow.copy();
					if (bs.indexOf(v) < 0) bs.push(v);
					checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, bs, out);
				case SSwitch(subj, arms, def, _):
					checkArrayClosureCallSafetyInExpr(subj, candidates, directLocals, nestedShadowed, localShadow, out);
					for (a in arms) checkArrayClosureCallSafetyInStmts(a.body, candidates, directLocals, nestedShadowed, localShadow, out);
					if (def != null) checkArrayClosureCallSafetyInStmts(def, candidates, directLocals, nestedShadowed, localShadow, out);
				case SBlock(b, _):
					checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, localShadow, out);
				case STryCatch(tb, _, _, cb, fb, _):
					checkArrayClosureCallSafetyInStmts(tb, candidates, directLocals, nestedShadowed, localShadow, out);
					checkArrayClosureCallSafetyInStmts(cb, candidates, directLocals, nestedShadowed, localShadow, out);
					if (fb != null) checkArrayClosureCallSafetyInStmts(fb, candidates, directLocals, nestedShadowed, localShadow, out);
				case SExt(SSGuardLet(bindings, eb)):
					for (bd in bindings) checkArrayClosureCallSafetyInExpr(bd.value, candidates, directLocals, nestedShadowed, localShadow, out);
					checkArrayClosureCallSafetyInStmts(eb, candidates, directLocals, nestedShadowed, localShadow, out);
				case SExt(SSIfLet(bindings, tb, eb)):
					for (bd in bindings) checkArrayClosureCallSafetyInExpr(bd.value, candidates, directLocals, nestedShadowed, localShadow, out);
					checkArrayClosureCallSafetyInStmts(tb, candidates, directLocals, nestedShadowed, localShadow, out);
					if (eb != null) checkArrayClosureCallSafetyInStmts(eb, candidates, directLocals, nestedShadowed, localShadow, out);
				case SExt(SSDoCatchTyped(db, clauses)):
					checkArrayClosureCallSafetyInStmts(db, candidates, directLocals, nestedShadowed, localShadow, out);
					for (cl in clauses) {
						switch (cl) {
							case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b):
								checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, localShadow, out);
						}
					}
				case SExt(SSDefer(b)):
					checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, localShadow, out);
				case _:
			}
		}
	}

	static function checkArrayClosureCallSafetyInExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		candidates:Array<{fnName:String, paramIdx:Int, unsafe:Bool}>,
		directLocals:Map<String, Int>,
		nestedShadowed:Map<String, Bool>,
		shadowed:Array<String>,
		out:Array<String>
	):Void {
		switch (e.kind) {
			case ECall(target, args):
				var calleeName:Null<String> = switch (target) {
					case TCTClosure({kind: EIdent(cn)}): cn;
					case _: null;
				};
				if (calleeName != null) {
					for (cand in candidates) {
						if (cand.fnName != calleeName) continue;
						if (cand.paramIdx >= args.length) {
							cand.unsafe = true;
							continue;
						}
						switch (args[cand.paramIdx].kind) {
							case EIdent(an) if (shadowed.indexOf(an) < 0 && directLocals.get(an) == 1 && !nestedShadowed.exists(an)):
								if (out.indexOf(an) < 0) out.push(an);
							case _:
								cand.unsafe = true;
						}
					}
				}
				switch (target) {
					case TCTMethod(r, _): checkArrayClosureCallSafetyInExpr(r, candidates, directLocals, nestedShadowed, shadowed, out);
					case TCTClosure(c): checkArrayClosureCallSafetyInExpr(c, candidates, directLocals, nestedShadowed, shadowed, out);
					case _:
				}
				for (a in args) checkArrayClosureCallSafetyInExpr(a, candidates, directLocals, nestedShadowed, shadowed, out);
			case EExt(SELabeledCall(target, args)):
				var calleeName:Null<String> = switch (target) {
					case TCTClosure({kind: EIdent(cn)}): cn;
					case _: null;
				};
				if (calleeName != null) {
					for (cand in candidates) {
						if (cand.fnName != calleeName) continue;
						if (cand.paramIdx >= args.length) {
							cand.unsafe = true;
							continue;
						}
						switch (args[cand.paramIdx].value.kind) {
							case EIdent(an) if (shadowed.indexOf(an) < 0 && directLocals.get(an) == 1 && !nestedShadowed.exists(an)):
								if (out.indexOf(an) < 0) out.push(an);
							case _:
								cand.unsafe = true;
						}
					}
				}
				switch (target) {
					case TCTMethod(r, _): checkArrayClosureCallSafetyInExpr(r, candidates, directLocals, nestedShadowed, shadowed, out);
					case TCTClosure(c): checkArrayClosureCallSafetyInExpr(c, candidates, directLocals, nestedShadowed, shadowed, out);
					case _:
				}
				for (a in args) checkArrayClosureCallSafetyInExpr(a.value, candidates, directLocals, nestedShadowed, shadowed, out);
			case EBlockExpr(b, tail):
				checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, shadowed, out);
				if (tail != null) checkArrayClosureCallSafetyInExpr(tail, candidates, directLocals, nestedShadowed, shadowed, out);
			case ELambda(params, _, TLBBlock(b)):
				var bs = shadowed.copy();
				for (p in params) if (bs.indexOf(p.name) < 0) bs.push(p.name);
				checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, bs, out);
			case ELambda(params, _, TLBExpr(inner)):
				var bs = shadowed.copy();
				for (p in params) if (bs.indexOf(p.name) < 0) bs.push(p.name);
				checkArrayClosureCallSafetyInExpr(inner, candidates, directLocals, nestedShadowed, bs, out);
			case EExt(SESwiftClosure(params, _, _, b)):
				var bs = shadowed.copy();
				for (p in params) if (bs.indexOf(p.name) < 0) bs.push(p.name);
				checkArrayClosureCallSafetyInStmts(b, candidates, directLocals, nestedShadowed, bs, out);
			case ECond(c, t, f):
				checkArrayClosureCallSafetyInExpr(c, candidates, directLocals, nestedShadowed, shadowed, out);
				checkArrayClosureCallSafetyInExpr(t, candidates, directLocals, nestedShadowed, shadowed, out);
				checkArrayClosureCallSafetyInExpr(f, candidates, directLocals, nestedShadowed, shadowed, out);
			case EBinary(_, l, r):
				checkArrayClosureCallSafetyInExpr(l, candidates, directLocals, nestedShadowed, shadowed, out);
				checkArrayClosureCallSafetyInExpr(r, candidates, directLocals, nestedShadowed, shadowed, out);
			case EUnary(_, operand):
				checkArrayClosureCallSafetyInExpr(operand, candidates, directLocals, nestedShadowed, shadowed, out);
			case EField(recv, _):
				checkArrayClosureCallSafetyInExpr(recv, candidates, directLocals, nestedShadowed, shadowed, out);
			case EIndex(recv, idx):
				checkArrayClosureCallSafetyInExpr(recv, candidates, directLocals, nestedShadowed, shadowed, out);
				checkArrayClosureCallSafetyInExpr(idx, candidates, directLocals, nestedShadowed, shadowed, out);
			case ECast(inner, _, _):
				checkArrayClosureCallSafetyInExpr(inner, candidates, directLocals, nestedShadowed, shadowed, out);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) checkArrayClosureCallSafetyInExpr(el, candidates, directLocals, nestedShadowed, shadowed, out);
			case _:
		}
	}

	static function boxLocalArrayClosuresInBlock(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var candidates = new Array<{fnName:String, paramIdx:Int, unsafe:Bool}>();
		var directLocals = new Map<String, Int>();
		var nestedShadowed = new Map<String, Bool>();
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			var nextStmt = switch (s) {
				case SLocal(fnName, fnTy, mut, init, sp) if (init != null):
					if (isArrayRefCandidate(fnTy)) {
						var prev = directLocals.get(fnName);
						directLocals.set(fnName, prev != null ? prev + 1 : 1);
					}
					switch (init.kind) {
						case ELambda(params, ret, TLBBlock(body)):
							var pi = 0;
							while (pi < params.length) {
								var p = params[pi];
								if (isArrayRefCandidate(p.ty) && stmtsArrayMutateInClosure(body, p.name, false)) {
									candidates.push({fnName: fnName, paramIdx: pi, unsafe: false});
								}
								pi = pi + 1;
							}
							var newBody = boxLocalArrayClosuresInBlock(body);
							var newInit = CoreAst.mkExpr(ELambda(params, ret, TLBBlock(newBody)), init.ty, init.span);
							SLocal(fnName, fnTy, mut, newInit, sp);
						case EExt(SESwiftClosure(params, ret, isEsc, body)):
							var pi = 0;
							while (pi < params.length) {
								var p = params[pi];
								if (isArrayRefCandidate(p.ty) && stmtsArrayMutateInClosure(body, p.name, false)) {
									candidates.push({fnName: fnName, paramIdx: pi, unsafe: false});
								}
								pi = pi + 1;
							}
							var newBody = boxLocalArrayClosuresInBlock(body);
							var newInit = CoreAst.mkExpr(EExt(SESwiftClosure(params, ret, isEsc, newBody)), init.ty, init.span);
							SLocal(fnName, fnTy, mut, newInit, sp);
						case _: s;
					}
				case SBlock(b, sp):
					collectNestedArrayDeclNames(b, nestedShadowed);
					SBlock(boxLocalArrayClosuresInBlock(b), sp);
				case SIf(c, tb, eb, sp):
					collectNestedArrayDeclNames(tb, nestedShadowed);
					if (eb != null) collectNestedArrayDeclNames(eb, nestedShadowed);
					SIf(c, boxLocalArrayClosuresInBlock(tb), eb != null ? boxLocalArrayClosuresInBlock(eb) : null, sp);
				case SWhile(c, b, sp):
					collectNestedArrayDeclNames(b, nestedShadowed);
					SWhile(c, boxLocalArrayClosuresInBlock(b), sp);
				case SDoWhile(b, c, sp):
					collectNestedArrayDeclNames(b, nestedShadowed);
					SDoWhile(boxLocalArrayClosuresInBlock(b), c, sp);
				case SForIter(k, it, b, sp):
					nestedShadowed.set(k, true);
					collectNestedArrayDeclNames(b, nestedShadowed);
					SForIter(k, it, boxLocalArrayClosuresInBlock(b), sp);
				case SForRange(v, st, en, step, b, sp):
					nestedShadowed.set(v, true);
					collectNestedArrayDeclNames(b, nestedShadowed);
					SForRange(v, st, en, step, boxLocalArrayClosuresInBlock(b), sp);
				case SSwitch(subj, arms, def, sp):
					var outArms = [for (a in arms) {
						collectNestedArrayDeclNames(a.body, nestedShadowed);
						{pattern: a.pattern, guard: a.guard, body: boxLocalArrayClosuresInBlock(a.body)};
					}];
					if (def != null) collectNestedArrayDeclNames(def, nestedShadowed);
					SSwitch(subj, outArms, def != null ? boxLocalArrayClosuresInBlock(def) : null, sp);
				case _: s;
			};
			out.push(nextStmt);
		}
		if (candidates.length == 0) return out;
		var prelimVars = new Array<String>();
		checkArrayClosureCallSafetyInStmts(out, candidates, directLocals, nestedShadowed, [], prelimVars);
		var safeCandidates = [for (c in candidates) if (!c.unsafe) c];
		if (safeCandidates.length == 0) return out;
		var targets = [for (c in safeCandidates) {fnName: c.fnName, paramIdx: c.paramIdx}];
		var safeOut = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in out) {
			var updated = switch (s) {
				case SLocal(fnName, fnTy, mut, init, sp) if (init != null):
					switch (init.kind) {
						case ELambda(params, ret, TLBBlock(body)):
							var newFnTy = fnTy;
							var newExprTy = init.ty;
							var changed = false;
							for (t in targets) {
								if (t.fnName == fnName && t.paramIdx < params.length) {
									params[t.paramIdx].ty = wrapArrayRefType(params[t.paramIdx].ty);
									newFnTy = wrapFnTypeParam(newFnTy, t.paramIdx);
									newExprTy = wrapFnTypeParam(newExprTy, t.paramIdx);
									changed = true;
								}
							}
							changed ? SLocal(fnName, newFnTy, mut, CoreAst.mkExpr(ELambda(params, ret, TLBBlock(body)), newExprTy, init.span), sp) : s;
						case EExt(SESwiftClosure(params, ret, isEsc, body)):
							var newFnTy = fnTy;
							var newExprTy = init.ty;
							var changed = false;
							for (t in targets) {
								if (t.fnName == fnName && t.paramIdx < params.length) {
									params[t.paramIdx].ty = wrapArrayRefType(params[t.paramIdx].ty);
									newFnTy = wrapFnTypeParam(newFnTy, t.paramIdx);
									newExprTy = wrapFnTypeParam(newExprTy, t.paramIdx);
									changed = true;
								}
							}
							changed ? SLocal(fnName, newFnTy, mut, CoreAst.mkExpr(EExt(SESwiftClosure(params, ret, isEsc, body)), newExprTy, init.span), sp) : s;
						case _: s;
					}
				case _: s;
			};
			safeOut.push(updated);
		}
		var calledVars = new Array<String>();
		checkArrayClosureCallSafetyInStmts(safeOut, safeCandidates, directLocals, nestedShadowed, [], calledVars);
		if (calledVars.length == 0) return safeOut;
		return rewriteBoxedArrayArgsInStmts(safeOut, targets, new Map<String, TType<SwiftTyExt>>(), calledVars);
	}

	static function boxMutatedArrayParams(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		for (file in prog.files) {
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						for (m in cls.staticMethods) {
							if (m.body != null) m.body = boxLocalArrayClosuresInBlock(m.body);
						}
						for (m in cls.methods) {
							if (m.body != null) m.body = boxLocalArrayClosuresInBlock(m.body);
						}
					case DTestSuite(_, helpers, staticHelpers, cases, _):
						for (h in helpers) {
							if (h.body != null) h.body = boxLocalArrayClosuresInBlock(h.body);
						}
						for (sh in staticHelpers) {
							if (sh.body != null) sh.body = boxLocalArrayClosuresInBlock(sh.body);
						}
						for (tc in cases) {
							tc.body = boxLocalArrayClosuresInBlock(tc.body);
						}
					case DFunc(fn):
						if (fn.body != null) fn.body = boxLocalArrayClosuresInBlock(fn.body);
					case _:
				}
			}
		}
	}

	static function extractClassShortName(ty:Null<TType<SwiftTyExt>>):Null<String> {
		if (ty == null) return null;
		return switch (ty) {
			case TTyNamed(fullName, name, _):
				var raw = (name != null && name.length > 0) ? name : fullName;
				if (raw == null) null;
				else {
					var dot = raw.lastIndexOf(".");
					dot >= 0 ? raw.substr(dot + 1) : raw;
				}
			case TTyNullable(inner): extractClassShortName(inner);
			case _: null;
		};
	}

	static function copyStrMap(src:Map<String, String>):Map<String, String> {
		var dst = new Map<String, String>();
		for (k in src.keys()) dst.set(k, src.get(k));
		return dst;
	}

	static function collectTestFieldRefsInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		refs:Map<String, Bool>,
		localTypes:Map<String, String>
	):Void {
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, _, init, _):
					var sn = extractClassShortName(ty);
					if (sn == null && init != null) sn = extractClassShortName(init.ty);
					if (sn != null) localTypes.set(name, sn);
					if (init != null) collectTestFieldRefsInExpr(init, refs, localTypes);
				case SExpr(e, _):
					collectTestFieldRefsInExpr(e, refs, localTypes);
				case SReturn(e, _):
					if (e != null) collectTestFieldRefsInExpr(e, refs, localTypes);
				case SAssign(lhs, _, rhs, _):
					collectTestFieldRefsInExpr(lhs, refs, localTypes);
					collectTestFieldRefsInExpr(rhs, refs, localTypes);
				case SIf(c, tb, eb, _):
					collectTestFieldRefsInExpr(c, refs, localTypes);
					collectTestFieldRefsInStmts(tb, refs, copyStrMap(localTypes));
					if (eb != null) collectTestFieldRefsInStmts(eb, refs, copyStrMap(localTypes));
				case SWhile(c, b, _):
					collectTestFieldRefsInExpr(c, refs, localTypes);
					collectTestFieldRefsInStmts(b, refs, copyStrMap(localTypes));
				case SDoWhile(b, c, _):
					collectTestFieldRefsInStmts(b, refs, copyStrMap(localTypes));
					collectTestFieldRefsInExpr(c, refs, localTypes);
				case SForIter(k, it, b, _):
					collectTestFieldRefsInExpr(it, refs, localTypes);
					var bodyTypes = copyStrMap(localTypes);
					bodyTypes.remove(k);
					collectTestFieldRefsInStmts(b, refs, bodyTypes);
				case SForRange(v, st, en, _, b, _):
					collectTestFieldRefsInExpr(st, refs, localTypes);
					collectTestFieldRefsInExpr(en, refs, localTypes);
					var bodyTypes = copyStrMap(localTypes);
					bodyTypes.remove(v);
					collectTestFieldRefsInStmts(b, refs, bodyTypes);
				case SSwitch(subj, arms, def, _):
					collectTestFieldRefsInExpr(subj, refs, localTypes);
					for (a in arms) {
						if (a.guard != null) collectTestFieldRefsInExpr(a.guard, refs, localTypes);
						collectTestFieldRefsInStmts(a.body, refs, copyStrMap(localTypes));
					}
					if (def != null) collectTestFieldRefsInStmts(def, refs, copyStrMap(localTypes));
				case SBlock(b, _):
					collectTestFieldRefsInStmts(b, refs, copyStrMap(localTypes));
				case STryCatch(tb, ex, _, cb, fb, _):
					collectTestFieldRefsInStmts(tb, refs, copyStrMap(localTypes));
					var catchTypes = copyStrMap(localTypes);
					if (ex != null) catchTypes.remove(ex);
					collectTestFieldRefsInStmts(cb, refs, catchTypes);
					if (fb != null) collectTestFieldRefsInStmts(fb, refs, copyStrMap(localTypes));
				case SExt(SSGuardLet(bindings, elseBody)):
					var guardAfter = copyStrMap(localTypes);
					for (b in bindings) {
						collectTestFieldRefsInExpr(b.value, refs, localTypes);
						var sn = extractClassShortName(b.value.ty);
						if (sn != null) guardAfter.set(b.name, sn);
					}
					collectTestFieldRefsInStmts(elseBody, refs, copyStrMap(localTypes));
					for (k in guardAfter.keys()) localTypes.set(k, guardAfter.get(k));
				case SExt(SSIfLet(bindings, thenBody, elseBody)):
					var thenTypes = copyStrMap(localTypes);
					for (b in bindings) {
						collectTestFieldRefsInExpr(b.value, refs, localTypes);
						var sn = extractClassShortName(b.value.ty);
						if (sn != null) thenTypes.set(b.name, sn);
					}
					collectTestFieldRefsInStmts(thenBody, refs, thenTypes);
					if (elseBody != null) collectTestFieldRefsInStmts(elseBody, refs, copyStrMap(localTypes));
				case SExt(SSDefer(body)):
					collectTestFieldRefsInStmts(body, refs, copyStrMap(localTypes));
				case SExt(SSDoCatchTyped(doBody, clauses)):
					collectTestFieldRefsInStmts(doBody, refs, copyStrMap(localTypes));
					for (cl in clauses) {
						switch (cl) {
							case SCCWildcard(b):
								collectTestFieldRefsInStmts(b, refs, copyStrMap(localTypes));
							case SCCBind(n, b) | SCCType(n, _, b):
								var clTypes = copyStrMap(localTypes);
								clTypes.remove(n);
								collectTestFieldRefsInStmts(b, refs, clTypes);
							case SCCEnum(_, _, bs, b):
								var clTypes = copyStrMap(localTypes);
								for (bn in bs) clTypes.remove(bn);
								collectTestFieldRefsInStmts(b, refs, clTypes);
						}
					}
				case _:
			}
		}
	}

	static function collectTestFieldRefsInExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		refs:Map<String, Bool>,
		localTypes:Map<String, String>
	):Void {
		switch (e.kind) {
			case EField(recv, fname):
				var clsName = extractClassShortName(recv.ty);
				if (clsName == null) {
					switch (recv.kind) {
						case EIdent(vname): clsName = localTypes.get(vname);
						case _:
					}
				}
				if (clsName != null) refs.set(clsName + "." + fname, true);
				collectTestFieldRefsInExpr(recv, refs, localTypes);
			case ECall(target, args):
				switch (target) {
					case TCTMethod(r, _): collectTestFieldRefsInExpr(r, refs, localTypes);
					case TCTClosure(c): collectTestFieldRefsInExpr(c, refs, localTypes);
					case _:
				}
				for (a in args) collectTestFieldRefsInExpr(a, refs, localTypes);
			case EExt(SELabeledCall(target, args)):
				switch (target) {
					case TCTMethod(r, _): collectTestFieldRefsInExpr(r, refs, localTypes);
					case TCTClosure(c): collectTestFieldRefsInExpr(c, refs, localTypes);
					case _:
				}
				for (a in args) collectTestFieldRefsInExpr(a.value, refs, localTypes);
			case EExt(SEOptionalChain(recv, member)):
				var clsName = extractClassShortName(recv.ty);
				if (clsName == null) {
					switch (recv.kind) {
						case EIdent(vname): clsName = localTypes.get(vname);
						case _:
					}
				}
				if (clsName != null) refs.set(clsName + "." + member, true);
				collectTestFieldRefsInExpr(recv, refs, localTypes);
			case EExt(SENilCoalesce(l, r)):
				collectTestFieldRefsInExpr(l, refs, localTypes);
				collectTestFieldRefsInExpr(r, refs, localTypes);
			case EExt(SEInOut(inner)) | EExt(SETryExpr(_, inner)) | EExt(SEIsCheck(inner, _)) | EExt(SEForceUnwrap(inner)):
				collectTestFieldRefsInExpr(inner, refs, localTypes);
			case EExt(SEStringInterp(_, exprs)):
				for (ex in exprs) collectTestFieldRefsInExpr(ex, refs, localTypes);
			case EBlockExpr(b, tail):
				var innerTypes = copyStrMap(localTypes);
				collectTestFieldRefsInStmts(b, refs, innerTypes);
				if (tail != null) collectTestFieldRefsInExpr(tail, refs, innerTypes);
			case ELambda(params, _, TLBBlock(b)):
				var innerTypes = copyStrMap(localTypes);
				for (p in params) {
					var sn = extractClassShortName(p.ty);
					if (sn != null) innerTypes.set(p.name, sn) else innerTypes.remove(p.name);
				}
				collectTestFieldRefsInStmts(b, refs, innerTypes);
			case ELambda(params, _, TLBExpr(inner)):
				var innerTypes = copyStrMap(localTypes);
				for (p in params) {
					var sn = extractClassShortName(p.ty);
					if (sn != null) innerTypes.set(p.name, sn) else innerTypes.remove(p.name);
				}
				collectTestFieldRefsInExpr(inner, refs, innerTypes);
			case EExt(SESwiftClosure(params, _, _, b)):
				var innerTypes = copyStrMap(localTypes);
				for (p in params) {
					var sn = extractClassShortName(p.ty);
					if (sn != null) innerTypes.set(p.name, sn) else innerTypes.remove(p.name);
				}
				collectTestFieldRefsInStmts(b, refs, innerTypes);
			case EBinary(_, l, r):
				collectTestFieldRefsInExpr(l, refs, localTypes);
				collectTestFieldRefsInExpr(r, refs, localTypes);
			case EUnary(_, operand):
				collectTestFieldRefsInExpr(operand, refs, localTypes);
			case ECond(c, t, f):
				collectTestFieldRefsInExpr(c, refs, localTypes);
				collectTestFieldRefsInExpr(t, refs, localTypes);
				collectTestFieldRefsInExpr(f, refs, localTypes);
			case EIndex(r, idx):
				collectTestFieldRefsInExpr(r, refs, localTypes);
				collectTestFieldRefsInExpr(idx, refs, localTypes);
			case ECast(inner, _, _):
				collectTestFieldRefsInExpr(inner, refs, localTypes);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) collectTestFieldRefsInExpr(el, refs, localTypes);
			case _:
		}
	}

	static function collectTestFieldRefsInFunc(
		fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		refs:Map<String, Bool>
	):Void {
		if (fn.body == null) return;
		var localTypes = new Map<String, String>();
		for (p in fn.params) {
			var sn = extractClassShortName(p.ty);
			if (sn != null) localTypes.set(p.name, sn);
		}
		collectTestFieldRefsInStmts(fn.body, refs, localTypes);
	}

	static function promoteFieldsReferencedByTests(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		var refs = new Map<String, Bool>();
		for (file in prog.files) {
			if (!file.isTest) continue;
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls):
						for (m in cls.staticMethods) collectTestFieldRefsInFunc(m, refs);
						for (m in cls.methods) collectTestFieldRefsInFunc(m, refs);
					case DTestSuite(_, helpers, staticHelpers, cases, _):
						for (h in helpers) collectTestFieldRefsInFunc(h, refs);
						for (sh in staticHelpers) collectTestFieldRefsInFunc(sh, refs);
						for (tc in cases) collectTestFieldRefsInStmts(tc.body, refs, new Map<String, String>());
					case DFunc(fn):
						collectTestFieldRefsInFunc(fn, refs);
					case _:
				}
			}
		}
		var neededTypes = new Map<String, Bool>();
		for (file in prog.files) {
			if (file.isTest) continue;
			for (decl in file.decls) {
				switch (decl) {
					case DClass(cls) if (cls.visibility == TVPublic):
						var dot = cls.name.lastIndexOf(".");
						var shortName = dot >= 0 ? cls.name.substr(dot + 1) : cls.name;
						for (f in cls.fields) {
							if (f.visibility == TVInternal && (refs.exists(shortName + "." + f.name) || refs.exists(cls.name + "." + f.name))) {
								f.visibility = TVPublic;
								collectReferencedNamedTypes(f.ty, neededTypes);
							}
						}
					case _:
				}
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (file in prog.files) {
				if (file.isTest) continue;
				for (decl in file.decls) {
					switch (decl) {
						case DClass(cls) if (cls.visibility == TVInternal):
							var dot = cls.name.lastIndexOf(".");
							var shortName = dot >= 0 ? cls.name.substr(dot + 1) : cls.name;
							if (neededTypes.exists(cls.name) || neededTypes.exists(shortName)) {
								cls.visibility = TVPublic;
								changed = true;
								for (f in cls.fields) {
									if (f.visibility == TVPublic) collectReferencedNamedTypes(f.ty, neededTypes);
								}
							}
						case DEnum(en) if (en.visibility == TVInternal):
							var dot = en.name.lastIndexOf(".");
							var shortName = dot >= 0 ? en.name.substr(dot + 1) : en.name;
							if (neededTypes.exists(en.name) || neededTypes.exists(shortName)) {
								en.visibility = TVPublic;
								changed = true;
								for (v in en.variants) {
									for (p in v.fields) collectReferencedNamedTypes(p.ty, neededTypes);
								}
							}
						case _:
					}
				}
			}
		}
	}

	static function collectReferencedNamedTypes(ty:TType<SwiftTyExt>, out:Map<String, Bool>):Void {
		if (ty == null) return;
		switch (ty) {
			case TTyNamed(fullName, localName, typeArgs):
				if (fullName != null && fullName.length > 0) out.set(fullName, true);
				if (localName != null && localName.length > 0) out.set(localName, true);
				for (a in typeArgs) collectReferencedNamedTypes(a, out);
			case TTyNullable(inner):
				collectReferencedNamedTypes(inner, out);
			case TTyArray(elem, _):
				collectReferencedNamedTypes(elem, out);
			case TTyTuple(elems):
				for (e in elems) collectReferencedNamedTypes(e, out);
			case TTyFn(params, ret):
				for (p in params) collectReferencedNamedTypes(p.ty, out);
				collectReferencedNamedTypes(ret, out);
			case TTyResult(ok, err):
				collectReferencedNamedTypes(ok, out);
				collectReferencedNamedTypes(err, out);
			case _:
		}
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
						case TTyArray(_, _) | TTyNullable(TTyArray(_, _))
							| TTyNamed(_, "Dictionary", _) | TTyNullable(TTyNamed(_, "Dictionary", _))
							if (stmtsMutateParam(outBody, op.name)):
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
			case SIf(_, thenBranch, elseBranch, _):
				var thenOpen = thenBranch.length > 0 && lastStmtIsOpenIfChain(thenBranch[thenBranch.length - 1]);
				if (elseBranch == null) {
					true;
				} else {
					var elseOpen = elseBranch.length > 0 && lastStmtIsOpenIfChain(elseBranch[elseBranch.length - 1]);
					thenOpen || elseOpen;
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

	static function lookupLocalClosureMask(
		localInout:Array<{name:String, mask:Array<Bool>}>,
		name:String
	):Null<Array<Bool>> {
		for (entry in localInout) {
			if (entry.name == name) return entry.mask;
		}
		return null;
	}

	static function exprPassesIdentToLocalInout(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		identName:String,
		localInout:Array<{name:String, mask:Array<Bool>}>
	):Bool {
		return switch (e.kind) {
			case ECall(target, args):
				var calleeName:Null<String> = switch (target) {
					case TCTFreeFunc(n, null): n;
					case TCTClosure(c): switch (c.kind) { case EIdent(n): n; case _: null; };
					case _: null;
				};
				if (calleeName != null) {
					var mask = lookupLocalClosureMask(localInout, calleeName);
					if (mask != null) {
						for (ai in 0...args.length) {
							if (ai < mask.length && mask[ai] && exprRootIdent(args[ai]) == identName) return true;
						}
					}
				}
				var hit = false;
				for (a in args) if (exprPassesIdentToLocalInout(a, identName, localInout)) { hit = true; break; }
				hit;
			case EBlockExpr(ss, tail):
				stmtsPassIdentToLocalInout(ss, identName, localInout)
					|| (tail != null && exprPassesIdentToLocalInout(tail, identName, localInout));
			case ECond(c, t, f):
				exprPassesIdentToLocalInout(c, identName, localInout)
					|| exprPassesIdentToLocalInout(t, identName, localInout)
					|| exprPassesIdentToLocalInout(f, identName, localInout);
			case EBinary(_, l, r):
				exprPassesIdentToLocalInout(l, identName, localInout)
					|| exprPassesIdentToLocalInout(r, identName, localInout);
			case EUnary(_, o) | ECast(o, _, _) | EField(o, _):
				exprPassesIdentToLocalInout(o, identName, localInout);
			case EIndex(r, idx):
				exprPassesIdentToLocalInout(r, identName, localInout)
					|| exprPassesIdentToLocalInout(idx, identName, localInout);
			case EExt(SEInOut(inner)) | EExt(SEForceUnwrap(inner)) | EExt(SETryExpr(_, inner)):
				exprPassesIdentToLocalInout(inner, identName, localInout);
			case EArrayLit(elems) | ETupleLit(elems):
				var hit = false;
				for (el in elems) if (exprPassesIdentToLocalInout(el, identName, localInout)) { hit = true; break; }
				hit;
			case ERecordLit(_, fields):
				var hit = false;
				for (f in fields) if (exprPassesIdentToLocalInout(f.value, identName, localInout)) { hit = true; break; }
				hit;
			case ELambda(_, _, TLBBlock(b)):
				stmtsPassIdentToLocalInout(b, identName, localInout);
			case ELambda(_, _, TLBExpr(be)):
				exprPassesIdentToLocalInout(be, identName, localInout);
			case _: false;
		};
	}

	static function stmtsPassIdentToLocalInout(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		identName:String,
		localInout:Array<{name:String, mask:Array<Bool>}>
	):Bool {
		for (s in stmts) {
			switch (s) {
				case SExpr(e, _) | SReturn(e, _) if (e != null):
					if (exprPassesIdentToLocalInout(e, identName, localInout)) return true;
				case SLocal(_, _, _, init, _) if (init != null):
					if (exprPassesIdentToLocalInout(init, identName, localInout)) return true;
				case SAssign(_, _, v, _):
					if (exprPassesIdentToLocalInout(v, identName, localInout)) return true;
				case SIf(c, tb, eb, _):
					if (exprPassesIdentToLocalInout(c, identName, localInout)
						|| stmtsPassIdentToLocalInout(tb, identName, localInout)
						|| (eb != null && stmtsPassIdentToLocalInout(eb, identName, localInout))) return true;
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					if (exprPassesIdentToLocalInout(c, identName, localInout)
						|| stmtsPassIdentToLocalInout(b, identName, localInout)) return true;
				case SForIter(_, it, b, _):
					if (exprPassesIdentToLocalInout(it, identName, localInout)
						|| stmtsPassIdentToLocalInout(b, identName, localInout)) return true;
				case SForRange(_, st, en, _, b, _):
					if (exprPassesIdentToLocalInout(st, identName, localInout)
						|| exprPassesIdentToLocalInout(en, identName, localInout)
						|| stmtsPassIdentToLocalInout(b, identName, localInout)) return true;
				case SSwitch(subj, arms, def, _):
					if (exprPassesIdentToLocalInout(subj, identName, localInout)) return true;
					for (a in arms) if (stmtsPassIdentToLocalInout(a.body, identName, localInout)) return true;
					if (def != null && stmtsPassIdentToLocalInout(def, identName, localInout)) return true;
				case SBlock(inner, _):
					if (stmtsPassIdentToLocalInout(inner, identName, localInout)) return true;
				case _:
			}
		}
		return false;
	}

	static function rewriteLocalInoutExpr(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		localInout:Array<{name:String, mask:Array<Bool>}>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var nk = switch (e.kind) {
			case ECall(target, args):
				var outArgs = [for (a in args) rewriteLocalInoutExpr(a, localInout)];
				var calleeName:Null<String> = switch (target) {
					case TCTFreeFunc(n, null): n;
					case TCTClosure(c): switch (c.kind) { case EIdent(n): n; case _: null; };
					case _: null;
				};
				if (calleeName != null) {
					var mask = lookupLocalClosureMask(localInout, calleeName);
					if (mask != null) {
						for (ai in 0...outArgs.length) {
							if (ai < mask.length && mask[ai]) {
								var already = switch (outArgs[ai].kind) {
									case EExt(SEInOut(_)): true;
									case _: false;
								};
								if (!already && exprRootIdent(outArgs[ai]) != null) {
									outArgs[ai] = CoreAst.mkExpr(EExt(SEInOut(outArgs[ai])), outArgs[ai].ty, outArgs[ai].span);
								}
							}
						}
					}
				}
				ECall(target, outArgs);
			case EBlockExpr(ss, tail):
				EBlockExpr(
					[for (st in ss) rewriteLocalInoutStmt(st, localInout)],
					tail != null ? rewriteLocalInoutExpr(tail, localInout) : null
				);
			case ECond(c, t, f):
				ECond(rewriteLocalInoutExpr(c, localInout), rewriteLocalInoutExpr(t, localInout), rewriteLocalInoutExpr(f, localInout));
			case EBinary(op, l, r):
				EBinary(op, rewriteLocalInoutExpr(l, localInout), rewriteLocalInoutExpr(r, localInout));
			case EUnary(op, o): EUnary(op, rewriteLocalInoutExpr(o, localInout));
			case ECast(o, t, ck): ECast(rewriteLocalInoutExpr(o, localInout), t, ck);
			case EField(o, f): EField(rewriteLocalInoutExpr(o, localInout), f);
			case EIndex(r, idx): EIndex(rewriteLocalInoutExpr(r, localInout), rewriteLocalInoutExpr(idx, localInout));
			case EArrayLit(elems): EArrayLit([for (el in elems) rewriteLocalInoutExpr(el, localInout)]);
			case ETupleLit(elems): ETupleLit([for (el in elems) rewriteLocalInoutExpr(el, localInout)]);
			case ERecordLit(tn, fields):
				ERecordLit(tn, [for (f in fields) {name: f.name, value: rewriteLocalInoutExpr(f.value, localInout)}]);
			case EExt(SEInOut(inner)): EExt(SEInOut(rewriteLocalInoutExpr(inner, localInout)));
			case EExt(SEForceUnwrap(inner)): EExt(SEForceUnwrap(rewriteLocalInoutExpr(inner, localInout)));
			case EExt(SETryExpr(k, inner)): EExt(SETryExpr(k, rewriteLocalInoutExpr(inner, localInout)));
			case ELambda(ps, rt, TLBBlock(b)):
				ELambda(ps, rt, TLBBlock([for (st in b) rewriteLocalInoutStmt(st, localInout)]));
			case ELambda(ps, rt, TLBExpr(be)):
				ELambda(ps, rt, TLBExpr(rewriteLocalInoutExpr(be, localInout)));
			case _: e.kind;
		};
		return CoreAst.mkExpr(nk, e.ty, e.span);
	}

	static function rewriteLocalInoutStmt(
		s:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		localInout:Array<{name:String, mask:Array<Bool>}>
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (s) {
			case SExpr(e, sp): SExpr(rewriteLocalInoutExpr(e, localInout), sp);
			case SReturn(e, sp): SReturn(e != null ? rewriteLocalInoutExpr(e, localInout) : null, sp);
			case SLocal(n, ty, m, init, sp):
				SLocal(n, ty, m, init != null ? rewriteLocalInoutExpr(init, localInout) : null, sp);
			case SAssign(t, op, v, sp):
				SAssign(rewriteLocalInoutExpr(t, localInout), op, rewriteLocalInoutExpr(v, localInout), sp);
			case SIf(c, tb, eb, sp):
				SIf(
					rewriteLocalInoutExpr(c, localInout),
					[for (st in tb) rewriteLocalInoutStmt(st, localInout)],
					eb != null ? [for (st in eb) rewriteLocalInoutStmt(st, localInout)] : null,
					sp
				);
			case SWhile(c, b, sp):
				SWhile(rewriteLocalInoutExpr(c, localInout), [for (st in b) rewriteLocalInoutStmt(st, localInout)], sp);
			case SDoWhile(b, c, sp):
				SDoWhile([for (st in b) rewriteLocalInoutStmt(st, localInout)], rewriteLocalInoutExpr(c, localInout), sp);
			case SForIter(it, col, b, sp):
				SForIter(it, rewriteLocalInoutExpr(col, localInout), [for (st in b) rewriteLocalInoutStmt(st, localInout)], sp);
			case SForRange(it, st, en, inc, b, sp):
				SForRange(
					it,
					rewriteLocalInoutExpr(st, localInout),
					rewriteLocalInoutExpr(en, localInout),
					inc,
					[for (x in b) rewriteLocalInoutStmt(x, localInout)],
					sp
				);
			case SSwitch(subj, arms, def, sp):
				SSwitch(
					rewriteLocalInoutExpr(subj, localInout),
					[for (a in arms) {pattern: a.pattern, guard: a.guard, body: [for (st in a.body) rewriteLocalInoutStmt(st, localInout)]}],
					def != null ? [for (st in def) rewriteLocalInoutStmt(st, localInout)] : null,
					sp
				);
			case SBlock(inner, sp):
				SBlock([for (st in inner) rewriteLocalInoutStmt(st, localInout)], sp);
			case _: s;
		};
	}

	static function promoteLocalClosureInout(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var localInout = new Array<{name:String, mask:Array<Bool>}>();
		for (s in stmts) {
			switch (s) {
				case SLocal(n, _, _, init, _) if (init != null):
					switch (init.kind) {
						case ELambda(ps, _, TLBBlock(_)):
							var mask = [for (_ in ps) false];
							localInout.push({name: n, mask: mask});
						case _:
					}
				case _:
			}
		}
		if (localInout.length == 0) return stmts;
		var anyInout = false;
		var changed = true;
		var iters = 0;
		while (changed && iters < 6) {
			changed = false;
			iters++;
			for (s in stmts) {
				switch (s) {
					case SLocal(n, _, _, init, _) if (init != null):
						switch (init.kind) {
							case ELambda(ps, _, TLBBlock(body)):
								var mask = lookupLocalClosureMask(localInout, n);
								if (mask != null) {
									for (pi in 0...ps.length) {
										if (!mask[pi] && isMutatableInoutTType(ps[pi].ty)) {
											if (stmtsMutateParam(body, ps[pi].name) || stmtsPassIdentToLocalInout(body, ps[pi].name, localInout)) {
												mask[pi] = true;
												changed = true;
												anyInout = true;
											}
										}
									}
								}
							case _:
						}
					case _:
				}
			}
		}
		if (!anyInout) return stmts;
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			switch (s) {
				case SLocal(n, ty, m, init, sp) if (init != null):
					switch (init.kind) {
						case ELambda(ps, rt, TLBBlock(body)):
							var mask = lookupLocalClosureMask(localInout, n);
							var rwBody = [for (st in body) rewriteLocalInoutStmt(st, localInout)];
							if (mask != null) {
								var hasM = false;
								for (b in mask) if (b) { hasM = true; break; }
								if (hasM) {
									var newPs = new Array<TParam<SwiftTyExt>>();
									for (pi in 0...ps.length) {
										var p = ps[pi];
										newPs.push({
											name: p.name,
											label: p.label,
											ty: p.ty,
											isMutable: p.isMutable,
											isOptional: p.isOptional,
											isInout: p.isInout || mask[pi],
											span: p.span
										});
									}
									var newTy = switch (ty) {
										case TTyFn(fps, ret):
											var newFps = new Array<TFnParamType<SwiftTyExt>>();
											for (pi in 0...fps.length) {
												var fp = fps[pi];
												var fpTy = (pi < mask.length && mask[pi]) ? TTyExt(STInOut(fp.ty)) : fp.ty;
												newFps.push({name: fp.name, ty: fpTy, isOptional: fp.isOptional});
											}
											TTyFn(newFps, ret);
										case _: ty;
									};
									var newInit = CoreAst.mkExpr(ELambda(newPs, rt, TLBBlock(rwBody)), newTy, init.span);
									out.push(SLocal(n, newTy, m, newInit, sp));
									continue;
								}
							}
							var newInit = CoreAst.mkExpr(ELambda(ps, rt, TLBBlock(rwBody)), init.ty, init.span);
							out.push(SLocal(n, ty, m, newInit, sp));
						case _:
							out.push(rewriteLocalInoutStmt(s, localInout));
					}
				case _:
					out.push(rewriteLocalInoutStmt(s, localInout));
			}
		}
		return out;
	}

	static function transformBlock(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		scope:Array<LocalBinding>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		stmts = promoteLocalClosureInout(stmts);
		var savedLen = scope.length;
		var savedAliases = classAliases.length;
		var savedArrayAliases = arrayAliases.length;
		var savedNulls = nullableLocals.length;
		var savedNarrowed = narrowedNames.length;
		var savedFields = narrowedFields.length;
		var savedTernaryUnwrap = ternaryUnwrapNames.length;
		var savedPolyArrays = widenedPolyArrays.length;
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
									if (retargeted.length >= 2) {
										var elemClasses = new Array<String>();
										var hasDistinct = false;
										var allNamed = true;
										for (el in retargeted) {
											var en = extractNamedType(el.ty);
											if (en == null) {
												allNamed = false;
												break;
											}
											if (en != arrElemTarget) hasDistinct = true;
											if (elemClasses.indexOf(en) < 0) elemClasses.push(en);
										}
										if (allNamed && hasDistinct) {
											var commonProto = findCommonProtocol(elemClasses);
											if (commonProto != null) {
												outTy = TTyArray(TTyExt(STExistential(commonProto)), false);
												widenedPolyArrays.push({name: name, proto: commonProto});
											}
										}
									}
									CoreAst.mkExpr(EArrayLit(retargeted), outTy, outInit.span);
								case _: outInit;
							};
						}
					}
					if (outInit != null) {
						switch (outInit.kind) {
							case EIndex({kind: EIdent(an)}, _):
								var wp = lookupWidenedPolyArray(an);
								if (wp != null) {
									outTy = isNullableTy(outTy)
										? CoreAst.nullableType(TTyExt(STExistential(wp)))
										: TTyExt(STExistential(wp));
								}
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
					if (!tyIsNullable && !isNarrowed(name)) {
						narrowedNames.push(name);
					}
					if (!tyIsNullable && outInit != null) {
						var initIsNullable = isSwiftOptionalExpr(outInit);
						var initIsOptChain = switch (outInit.kind) { case EExt(SEOptionalChain(_, _)): true; case _: false; };
						var initIsNullLit = switch (outInit.kind) { case ELit(TLNull): true; case _: false; };
						var initIsTernaryNull = isTernaryWithNullBranch(outInit);
						var initIsForceUnwrap = switch (outInit.kind) { case EExt(SEForceUnwrap(_)): true; case _: false; };
						if (initIsNullLit || initIsTernaryNull) {
							outTy = CoreAst.nullableType(outTy);
							narrowedNames.remove(name);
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
					} else if (existing != null && outInit == null) {
						si = si + 1;
						continue;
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
								ternaryUnwrapNames.push({name: nm, innerTy: innerTy});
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
		while (widenedPolyArrays.length > savedPolyArrays) widenedPolyArrays.pop();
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
						} else if (isNarrowedField(aliasName, name) && isExprFieldNullable(recv, name, expr.ty)) {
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
					case EExt(SEForceUnwrap(inner)):
						var outRecv = transformExpr(recv, scope);
						var innerAlias = switch (inner.kind) {
							case EIdent(rn): rn;
							case _: null;
						};
						if (innerAlias != null && isNarrowedField(innerAlias, name) && isExprFieldNullable(inner, name, expr.ty)) {
							EExt(SEForceUnwrap(CoreAst.mkExpr(EField(outRecv, name), expr.ty, expr.span)));
						} else {
							EField(outRecv, name);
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
					case TCTFreeFunc(fName, _) if (fName == "boringEnumIndex" && outArgs.length == 1 && isSwiftOptionalExpr(outArgs[0])):
						var optArg = outArgs[0];
						switch (optArg.kind) {
							case EIdent(_):
								var cond = CoreAst.mkExpr(EBinary(TBNotEq, optArg, CoreAst.mkExpr(ELit(TLNull), optArg.ty, optArg.span)), CoreAst.boolType(), optArg.span);
								var callNonNil = CoreAst.mkExpr(ECall(outTarget, [ensureUnwrapped(optArg)]), expr.ty, expr.span);
								ECond(cond, callNonNil, CoreAst.mkExpr(ELit(TLInt("-1", 32, true)), expr.ty, expr.span));
							case _:
								outArgs[0] = ensureUnwrapped(optArg);
								ECall(outTarget, outArgs);
						}
					case TCTFreeFunc(fName, _) if (StringTools.startsWith(fName, "boringEnumParam_") && outArgs.length >= 1 && isSwiftOptionalExpr(outArgs[0])):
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
					case TCTFreeFunc(fName, _):
						outArgs = coerceFloatCallArgs("", fName, true, outArgs);
						ECall(outTarget, outArgs);
					case TCTClosure(callee):
						var effCallee = callee;
						switch (callee.kind) {
							case EIdent(nm) if (isNarrowed(nm)):
								var unwrappedCalleeTy = switch (callee.ty) {
									case TTyNullable(inner): inner;
									case _: lookupNullableInner(nm);
								};
								if (unwrappedCalleeTy != null) {
									effCallee = CoreAst.mkExpr(callee.kind, unwrappedCalleeTy, callee.span);
									outTarget = TCTClosure(effCallee);
								}
							case _:
						}
						switch (effCallee.ty) {
							case TTyFn(paramTys, _) if (paramTys.length >= outArgs.length):
								for (ai in 0...outArgs.length) {
									if (extractNamedType(paramTys[ai].ty) == "EnumRecord") {
										outArgs[ai] = retargetRecordLit(outArgs[ai], "EnumRecord");
									}
								}
							case _:
						}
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
						if (!lIsNullLit && !rIsNullLit && !isSwiftOptionalExpr(outLeft) && !isSwiftOptionalExpr(outRight)) {
							if (isNullaryPayloadEnumExpr(outLeft) || isNullaryPayloadEnumExpr(outRight)) {
								var i32Ty = TTyScalar(TSInt32);
								outLeft = CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnumIndex", null), [outLeft]), i32Ty, outLeft.span);
								outRight = CoreAst.mkExpr(ECall(TCTFreeFunc("boringEnumIndex", null), [outRight]), i32Ty, outRight.span);
							}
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
							var isIntLit = switch (val.kind) {
								case ELit(TLInt(_)): true;
								case _: false;
							};
							if (!isIntLit) {
								switch ([declaredTy, val.ty]) {
									case [TTyFloat(64, _), TTyScalar(TSInt32 | TSInt64 | TSInt16 | TSInt8 | TSUInt32 | TSUInt64 | TSUInt16 | TSUInt8)]:
										val = CoreAst.mkExpr(ECall(TCTFreeFunc("Double", null), [val]), TTyFloat(64, FRNone), val.span);
									case [TTyFloat(32, _), TTyScalar(TSInt32 | TSInt64 | TSInt16 | TSInt8 | TSUInt32 | TSUInt64 | TSUInt16 | TSUInt8)]:
										val = CoreAst.mkExpr(ECall(TCTFreeFunc("Float", null), [val]), TTyFloat(32, FRNone), val.span);
									case _:
								}
							}
						}
						var alreadyNarrowed = switch (val.kind) {
							case EIdent(nm): isNarrowed(nm);
							case EExt(SEForceUnwrap(_)): true;
							case _: false;
						};
						if (!alreadyNarrowed && declaredTy != null && !isNullableTy(declaredTy) && (isNullableTy(val.ty) || isSwiftOptionalExpr(val))) {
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
					var thenNullLike = (switch (outThen.kind) { case ELit(TLNull): true; case _: false; }) || isTernaryWithNullBranch(outThen);
					var elseNullLike = (switch (outElse.kind) { case ELit(TLNull): true; case _: false; }) || isTernaryWithNullBranch(outElse);
					if (!thenNullLike && !elseNullLike) {
						if (isSwiftOptionalExpr(outThen)) outThen = ensureUnwrapped(outThen);
						if (isSwiftOptionalExpr(outElse)) outElse = ensureUnwrapped(outElse);
					}
				} else {
					var thenIsMapGet = switch (outThen.kind) {
						case ECall(TCTMethod(_, "get"), _): true;
						case _: false;
					};
					var condIsMapHas = switch (outCond.kind) {
						case ECall(TCTMethod(_, "has" | "exists"), _): true;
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
						} else if (retType != null && !isResultType(retType)) {
							var isVoidLambda = switch (retType) {
								case TTyScalar(TSVoid): true;
								case _: false;
							};
							if (!isVoidLambda && tb.length > 0 && lastStmtIsOpenIfChain(tb[tb.length - 1])) {
								tb.push(SExpr(
									CoreAst.mkExpr(
										ECall(TCTFreeFunc("fatalError", null), [CoreAst.mkExpr(ELit(TLString("unreachable switch")), CoreAst.stringType(), expr.span)]),
										CoreAst.neverType(),
										expr.span
									),
									expr.span
								));
							}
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
				| "setFloat"
				| "setDouble"
				| "blit"
				| "remove"
				| "removeValue"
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
				// Only hoist full expressions on rhs if not short-circuiting logical op;
				// still hoist side-effect-free inout empty literals on rhs.
				if (op == TBBoolAnd || op == TBBoolOr) {
					EBinary(op, hoistExpr(lhs, prefix), hoistInoutLiteralsOnly(rhs, prefix));
				} else {
					EBinary(op, hoistExpr(lhs, prefix), hoistExpr(rhs, prefix));
				}
			case ECond(cond, thenExpr, elseExpr):
				ECond(hoistExpr(cond, prefix), hoistInoutLiteralsOnly(thenExpr, prefix), hoistInoutLiteralsOnly(elseExpr, prefix));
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
					case EArrayLit(_) | ERecordLit(_, _) | ECall(_, _):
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

	static function hoistInoutLiteralsOnly(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		prefix:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var newKind:TExprKind<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = switch (expr.kind) {
			case ECall(callee, args):
				var hArgs = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (a in args) {
					hArgs.push(hoistInoutLiteralsOnly(a, prefix));
				}
				ECall(callee, hArgs);
			case EBinary(op, lhs, rhs):
				EBinary(op, hoistInoutLiteralsOnly(lhs, prefix), hoistInoutLiteralsOnly(rhs, prefix));
			case EUnary(op, inner):
				EUnary(op, hoistInoutLiteralsOnly(inner, prefix));
			case ECond(c, t, e):
				ECond(hoistInoutLiteralsOnly(c, prefix), hoistInoutLiteralsOnly(t, prefix), hoistInoutLiteralsOnly(e, prefix));
			case ERecordLit(typeName, fields):
				var hFields = new Array<{name:String, value:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
				for (f in fields) {
					hFields.push({name: f.name, value: hoistInoutLiteralsOnly(f.value, prefix)});
				}
				ERecordLit(typeName, hFields);
			case EArrayLit(elems):
				var hElems = new Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
				for (el in elems) {
					hElems.push(hoistInoutLiteralsOnly(el, prefix));
				}
				EArrayLit(hElems);
			case EExt(SEInOut(inner)):
				switch (inner.kind) {
					case EArrayLit(elems) if (elems.length == 0):
						var tmp = "__inout_tmp_" + hoistCounter++;
						prefix.push(SLocal(tmp, inner.ty, TMVar, inner, inner.span));
						EExt(SEInOut(CoreAst.mkExpr(EIdent(tmp), inner.ty, inner.span)));
					case ERecordLit(null, fields) if (fields.length == 0):
						var tmp = "__inout_tmp_" + hoistCounter++;
						prefix.push(SLocal(tmp, inner.ty, TMVar, inner, inner.span));
						EExt(SEInOut(CoreAst.mkExpr(EIdent(tmp), inner.ty, inner.span)));
					case _:
						expr.kind;
				}
			case EExt(SEForceUnwrap(inner)):
				EExt(SEForceUnwrap(hoistInoutLiteralsOnly(inner, prefix)));
			case EExt(SETryExpr(kind, inner)):
				EExt(SETryExpr(kind, hoistInoutLiteralsOnly(inner, prefix)));
			case other:
				other;
		};
		return CoreAst.mkExpr(newKind, expr.ty, expr.span);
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
					SIf(hoistExpr(cond, prefix), hoistResultPropagationsInBlock(tBody), eBody != null ? hoistResultPropagationsInBlock(eBody) : null, sp);
				case SWhile(cond, body, sp):
					SWhile(hoistExpr(cond, prefix), hoistResultPropagationsInBlock(body), sp);
				case SDoWhile(body, cond, sp):
					SDoWhile(hoistResultPropagationsInBlock(body), hoistExpr(cond, prefix), sp);
				case SForIter(itemName, iter, body, sp):
					SForIter(itemName, hoistExpr(iter, prefix), hoistResultPropagationsInBlock(body), sp);
				case SForRange(itemName, start, end, inclusive, body, sp):
					SForRange(itemName, hoistExpr(start, prefix), hoistExpr(end, prefix), inclusive, hoistResultPropagationsInBlock(body), sp);
				case SBlock(inner, sp):
					SBlock(hoistResultPropagationsInBlock(inner), sp);
				case SSwitch(subj, arms, defArm, sp):
					var hArms = new Array<TSwitchArm<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
					for (a in arms) {
						hArms.push({
							pattern: a.pattern,
							guard: a.guard,
							body: hoistResultPropagationsInBlock(a.body)
						});
					}
					SSwitch(hoistExpr(subj, prefix), hArms, defArm != null ? hoistResultPropagationsInBlock(defArm) : null, sp);
				case STryCatch(tryBody, errName, errTy, catchBody, finallyBody, sp):
					STryCatch(
						hoistResultPropagationsInBlock(tryBody),
						errName,
						errTy,
						hoistResultPropagationsInBlock(catchBody),
						finallyBody != null ? hoistResultPropagationsInBlock(finallyBody) : null,
						sp
					);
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
				case SForRange(_, st, en, _, b, _):
					if (exprChecksNilIdent(st, name) || exprChecksNilIdent(en, name) || stmtsCheckNilIdent(b, name)) return true;
				case SSwitch(subj, arms, defB, _):
					if (exprChecksNilIdent(subj, name)) return true;
					for (arm in arms) {
						if (arm.guard != null && exprChecksNilIdent(arm.guard, name)) return true;
						if (stmtsCheckNilIdent(arm.body, name)) return true;
					}
					if (defB != null && stmtsCheckNilIdent(defB, name)) return true;
				case STryCatch(tb, _, _, cb, fb, _):
					if (stmtsCheckNilIdent(tb, name) || stmtsCheckNilIdent(cb, name)) return true;
					if (fb != null && stmtsCheckNilIdent(fb, name)) return true;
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

	static var exCounter:Int = 0;

	static function fixInoutClosureExclusivity(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		exCounter = 0;
		for (file in prog.files) {
			var i = 0;
			while (i < file.decls.length) {
				file.decls[i] = fixExDecl(file.decls[i]);
				i = i + 1;
			}
		}
	}

	static function fixExDecl(
		decl:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (decl) {
			case DFunc(fn):
				if (fn.body == null) decl else DFunc(fixExFunc(fn));
			case DClass(st):
				DClass({
					fullName: st.fullName,
					name: st.name,
					visibility: st.visibility,
					isValueType: st.isValueType,
					isDataClass: st.isDataClass,
					isFinal: st.isFinal,
					typeParams: st.typeParams,
					superType: st.superType,
					interfaces: st.interfaces,
					ctor: st.ctor != null ? fixExFunc(st.ctor) : null,
					fields: st.fields,
					methods: [for (m in st.methods) fixExFunc(m)],
					statics: st.statics,
					staticMethods: [for (m in st.staticMethods) fixExFunc(m)],
					span: st.span
				});
			case DExt(SDAccessControl(lvl, inner)):
				DExt(SDAccessControl(lvl, fixExDecl(inner)));
			case DExt(SDThrowingFunc(fn, isRe, errs)):
				DExt(SDThrowingFunc(fixExFunc(fn), isRe, errs));
			case DExt(SDExtensionDecl(t, p, w, ms)):
				DExt(SDExtensionDecl(t, p, w, [for (m in ms) fixExFunc(m)]));
			case DExt(SDProtocolConformance(t, p, ms)):
				DExt(SDProtocolConformance(t, p, [for (m in ms) fixExFunc(m)]));
			case other: other;
		};
	}

	static function fixExFunc(
		fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		if (fn.body == null) return fn;
		return {
			name: fn.name,
			visibility: fn.visibility,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: fixExStmts(fn.body),
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			span: fn.span
		};
	}

	static function fixExStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			var expanded = tryRewriteInoutClosureStmt(s);
			if (expanded != null) {
				for (es in expanded) out.push(es);
			} else {
				out.push(fixExStmtChildren(s));
			}
		}
		return out;
	}

	static function fixExStmtChildren(
		s:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		return switch (s) {
			case SIf(c, t, e, sp): SIf(c, fixExStmts(t), e != null ? fixExStmts(e) : null, sp);
			case SWhile(c, b, sp): SWhile(c, fixExStmts(b), sp);
			case SDoWhile(b, c, sp): SDoWhile(fixExStmts(b), c, sp);
			case SForIter(n, it, b, sp): SForIter(n, it, fixExStmts(b), sp);
			case SForRange(n, st, en, inc, b, sp): SForRange(n, st, en, inc, fixExStmts(b), sp);
			case SSwitch(subj, arms, defArm, sp):
				var outArms = [for (a in arms) {pattern: a.pattern, guard: a.guard, body: fixExStmts(a.body)}];
				SSwitch(subj, outArms, defArm != null ? fixExStmts(defArm) : null, sp);
			case STryCatch(tb, cn, ct, cb, fb, sp):
				STryCatch(fixExStmts(tb), cn, ct, fixExStmts(cb), fb != null ? fixExStmts(fb) : null, sp);
			case SBlock(inner, sp): SBlock(fixExStmts(inner), sp);
			case SExt(SSGuardLet(bs, eb)): SExt(SSGuardLet(bs, fixExStmts(eb)));
			case SExt(SSIfLet(bs, tb, eb)): SExt(SSIfLet(bs, fixExStmts(tb), eb != null ? fixExStmts(eb) : null));
			case SExt(SSDoCatchTyped(db, cs)):
				var outCs = [for (c in cs) switch (c) {
					case SCCWildcard(b): SCCWildcard(fixExStmts(b));
					case SCCBind(en, b): SCCBind(en, fixExStmts(b));
					case SCCType(en, et, b): SCCType(en, et, fixExStmts(b));
					case SCCEnum(en, cn, bs, b): SCCEnum(en, cn, bs, fixExStmts(b));
				}];
				SExt(SSDoCatchTyped(fixExStmts(db), outCs));
			case SExt(SSDefer(b)): SExt(SSDefer(fixExStmts(b)));
			case other: other;
		};
	}

	static function tryRewriteInoutClosureStmt(
		s:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> {
		var callExpr:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = null;
		var mode = 0; // 1=SLocal, 2=SReturn, 3=SExpr
		var localName = "";
		var localTy:Null<TType<SwiftTyExt>> = null;
		var localMut:TMutability = TMLet;
		var span:IrSpan = CoreAst.emptySpan();
		switch (s) {
			case SLocal(n, ty, mut, init, sp) if (init != null):
				callExpr = init;
				mode = 1;
				localName = n;
				localTy = ty;
				localMut = mut;
				span = sp;
			case SReturn(val, sp) if (val != null):
				callExpr = val;
				mode = 2;
				span = sp;
			case SExpr(e, sp):
				callExpr = e;
				mode = 3;
				span = sp;
			case _:
				return null;
		}
		var args:Null<Array<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>> = switch (callExpr.kind) {
			case ECall(_, a): a;
			case _: null;
		};
		if (args == null || args.length < 2) return null;

		var inoutFields:Array<{argIdx:Int, base:String, field:String, fieldExpr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}> = [];
		var closureArgIdxs:Array<Int> = [];
		var ai = 0;
		while (ai < args.length) {
			switch (args[ai].kind) {
				case EExt(SEInOut(inner)):
					switch (inner.kind) {
						case EField(recv, fname):
							switch (recv.kind) {
								case EIdent(bname):
									inoutFields.push({argIdx: ai, base: bname, field: fname, fieldExpr: inner});
								case _:
							}
						case _:
					}
				case ELambda(_, _, _) | EExt(SESwiftClosure(_, _, _, _)):
					closureArgIdxs.push(ai);
				case _:
			}
			ai = ai + 1;
		}
		if (inoutFields.length == 0 || closureArgIdxs.length == 0) return null;

		// Find base names that appear in both an inout field arg and a closure arg.
		var conflictBases:Array<String> = [];
		for (inf in inoutFields) {
			var usedInClosure = false;
			for (ci in closureArgIdxs) {
				if (exprReferencesIdent(args[ci], inf.base)) {
					usedInClosure = true;
					break;
				}
			}
			if (usedInClosure && conflictBases.indexOf(inf.base) < 0) {
				conflictBases.push(inf.base);
			}
		}
		if (conflictBases.length == 0) return null;

		// Check if every conflict base is only read (never passed inout or mutated) inside closures.
		var allReadOnly = true;
		for (b in conflictBases) {
			for (ci in closureArgIdxs) {
				if (closureMutatesIdent(args[ci], b)) {
					allReadOnly = false;
					break;
				}
			}
			if (!allReadOnly) break;
		}

		var newArgs = args.copy();
		var before = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var after = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();

		if (allReadOnly) {
			for (b in conflictBases) {
				exCounter = exCounter + 1;
				var capName = "__ex_cap_" + b + "_" + exCounter;
				before.push(SLocal(capName, null, TMLet, CoreAst.mkExpr(EIdent(b), null, span), span));
				for (ci in closureArgIdxs) {
					newArgs[ci] = renameIdentInExpr(newArgs[ci], b, capName);
				}
			}
		} else {
			for (inf in inoutFields) {
				if (conflictBases.indexOf(inf.base) < 0) continue;
				exCounter = exCounter + 1;
				var id = exCounter;
				var tmpName = "__ex_" + inf.field + "_" + id;
				var tmpIdent = CoreAst.mkExpr(EIdent(tmpName), inf.fieldExpr.ty, span);
				before.push(SLocal(tmpName, null, TMVar, inf.fieldExpr, span));
				newArgs[inf.argIdx] = CoreAst.mkExpr(EExt(SEInOut(tmpIdent)), args[inf.argIdx].ty, span);
				var fieldMayMutateInClosure = false;
				for (ci in closureArgIdxs) {
					if (closureMayMutateField(args[ci], inf.base, inf.field)) {
						fieldMayMutateInClosure = true;
						break;
					}
				}
				var isArr = switch (inf.fieldExpr.ty) {
					case TTyArray(_, _): true;
					case _: false;
				};
				var isMap = switch (inf.fieldExpr.ty) {
					case TTyNamed(_, "Dictionary", _): true;
					case _: false;
				};
				if (!fieldMayMutateInClosure) {
					after.push(SAssign(inf.fieldExpr, null, tmpIdent, span));
				} else if (isArr) {
					var lenName = "__ex_len_" + id;
					var tInt = TTyNamed("", "Int", []);
					var tmpCount = CoreAst.mkExpr(EField(tmpIdent, "count"), tInt, span);
					var fieldCount = CoreAst.mkExpr(EField(inf.fieldExpr, "count"), tInt, span);
					var lenIdent = CoreAst.mkExpr(EIdent(lenName), tInt, span);
					before.push(SLocal(lenName, null, TMLet, tmpCount, span));
					var idxIdent = CoreAst.mkExpr(EIdent("__ex_i_" + id), tInt, span);
					var prefixRange = CoreAst.mkExpr(EIdent("0..<Swift.min(" + lenName + ", Swift.min(" + tmpName + ".count, " + inf.base + "." + inf.field + ".count))"), tInt, span);
					var overwriteAssign = SAssign(
						CoreAst.mkExpr(EIndex(inf.fieldExpr, idxIdent), tInt, span),
						null,
						CoreAst.mkExpr(EIndex(tmpIdent, idxIdent), tInt, span),
						span
					);
					after.push(SForIter("__ex_i_" + id, prefixRange, [overwriteAssign], span));
					var truncCond = CoreAst.mkExpr(
						EBinary(TBBoolAnd,
							CoreAst.mkExpr(EBinary(TBLt, tmpCount, lenIdent), TTyScalar(TSBool), span),
							CoreAst.mkExpr(EBinary(TBLt, tmpCount, fieldCount), TTyScalar(TSBool), span)
						),
						TTyScalar(TSBool),
						span
					);
					var truncRange = CoreAst.mkExpr(EIdent(tmpName + ".count..<Swift.min(" + inf.base + "." + inf.field + ".count, " + lenName + ")"), tInt, span);
					var truncCall = CoreAst.mkExpr(ECall(TCTMethod(inf.fieldExpr, "removeSubrange"), [truncRange]), TTyScalar(TSUnit), span);
					after.push(SIf(truncCond, [SExpr(truncCall, span)], null, span));
					var appendCond = CoreAst.mkExpr(EBinary(TBGt, tmpCount, lenIdent), TTyScalar(TSBool), span);
					var rangeExpr = CoreAst.mkExpr(EIdent(lenName + "..<" + tmpName + ".count"), tInt, span);
					var appendCall = CoreAst.mkExpr(
						ECall(TCTMethod(inf.fieldExpr, "append"), [CoreAst.mkExpr(EIndex(tmpIdent, idxIdent), tInt, span)]),
						TTyScalar(TSUnit),
						span
					);
					after.push(SIf(appendCond, [SForIter("__ex_i_" + id, rangeExpr, [SExpr(appendCall, span)], span)], null, span));
				} else if (isMap) {
					var tAny = TTyNamed("", "Any", []);
					var keysName = "__ex_keys_" + id;
					var keysInit = CoreAst.mkExpr(ECall(TCTFreeFunc("Array", null), [CoreAst.mkExpr(EField(tmpIdent, "keys"), tAny, span)]), tAny, span);
					before.push(SLocal(keysName, null, TMLet, keysInit, span));
					var kIdent = CoreAst.mkExpr(EIdent("__ex_k_" + id), tAny, span);
					var vIdent = CoreAst.mkExpr(EIdent("__ex_v_" + id), tAny, span);
					var fieldLookup = CoreAst.mkExpr(EIndex(inf.fieldExpr, kIdent), TTyNullable(tAny), span);
					after.push(SForIter(
						"(__ex_k_" + id + ", __ex_v_" + id + ")",
						tmpIdent,
						[SAssign(fieldLookup, null, vIdent, span)],
						span
					));
					var tmpLookup = CoreAst.mkExpr(EIndex(tmpIdent, kIdent), TTyNullable(tAny), span);
					var isRemovedCond = CoreAst.mkExpr(EBinary(TBEq, tmpLookup, CoreAst.mkExpr(ELit(TLNull), TTyNullable(tAny), span)), TTyScalar(TSBool), span);
					var removeCall = CoreAst.mkExpr(ECall(TCTMethod(inf.fieldExpr, "removeValue"), [CoreAst.mkExpr(EIdent("forKey: __ex_k_" + id), tAny, span)]), TTyScalar(TSUnit), span);
					after.push(SForIter(
						"__ex_k_" + id,
						CoreAst.mkExpr(EIdent(keysName), tAny, span),
						[SIf(isRemovedCond, [SExpr(removeCall, span)], null, span)],
						span
					));
				} else {
					after.push(SAssign(inf.fieldExpr, null, tmpIdent, span));
				}
			}
		}

		var newCall = switch (callExpr.kind) {
			case ECall(tgt, _): CoreAst.mkExpr(ECall(tgt, newArgs), callExpr.ty, callExpr.span);
			case _: callExpr;
		};
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (bs in before) out.push(bs);
		if (mode == 1) {
			out.push(SLocal(localName, localTy, localMut, newCall, span));
			for (as in after) out.push(as);
		} else if (mode == 2) {
			if (after.length == 0) {
				out.push(SReturn(newCall, span));
			} else {
				exCounter = exCounter + 1;
				var retName = "__ex_ret_" + exCounter;
				out.push(SLocal(retName, callExpr.ty, TMLet, newCall, span));
				for (as in after) out.push(as);
				out.push(SReturn(CoreAst.mkExpr(EIdent(retName), callExpr.ty, span), span));
			}
		} else {
			out.push(SExpr(newCall, span));
			for (as in after) out.push(as);
		}
		return out;
	}

	static function exprReferencesIdent(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(nm): nm == name;
			case ELit(_) | EQualifiedIdent(_, _): false;
			case EField(r, _): exprReferencesIdent(r, name);
			case EIndex(r, i): exprReferencesIdent(r, name) || exprReferencesIdent(i, name);
			case ECall(tgt, args):
				var tHit = switch (tgt) {
					case TCTMethod(r, _): exprReferencesIdent(r, name);
					case TCTClosure(c): exprReferencesIdent(c, name);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) if (exprReferencesIdent(a, name)) return true;
				false;
			case EUnary(_, x) | ECast(x, _, _): exprReferencesIdent(x, name);
			case EBinary(_, l, r): exprReferencesIdent(l, name) || exprReferencesIdent(r, name);
			case ECond(c, t, f): exprReferencesIdent(c, name) || exprReferencesIdent(t, name) || exprReferencesIdent(f, name);
			case EArrayLit(es) | ETupleLit(es):
				for (e in es) if (exprReferencesIdent(e, name)) return true;
				false;
			case ERecordLit(_, fs):
				for (f in fs) if (exprReferencesIdent(f.value, name)) return true;
				false;
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): exprReferencesIdent(e, name);
					case TLBBlock(ss): stmtsReferenceIdent(ss, name);
				};
			case EBlockExpr(ss, tail): stmtsReferenceIdent(ss, name) || (tail != null && exprReferencesIdent(tail, name));
			case EExt(ext):
				switch (ext) {
					case SELabeledCall(tgt, args):
						var tHit = switch (tgt) {
							case TCTMethod(r, _): exprReferencesIdent(r, name);
							case TCTClosure(c): exprReferencesIdent(c, name);
							case _: false;
						};
						if (tHit) return true;
						for (a in args) if (exprReferencesIdent(a.value, name)) return true;
						false;
					case SETryExpr(_, x) | SEInOut(x) | SEForceUnwrap(x) | SEOptionalChain(x, _) | SEIsCheck(x, _):
						exprReferencesIdent(x, name);
					case SENilCoalesce(l, r): exprReferencesIdent(l, name) || exprReferencesIdent(r, name);
					case SESwiftClosure(_, _, _, body): stmtsReferenceIdent(body, name);
					case SEStringInterp(_, es):
						for (e in es) if (exprReferencesIdent(e, name)) return true;
						false;
				};
		};
	}

	static function stmtsReferenceIdent(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			var hit = switch (s) {
				case SLocal(_, _, _, init, _): init != null && exprReferencesIdent(init, name);
				case SAssign(t, _, v, _): exprReferencesIdent(t, name) || exprReferencesIdent(v, name);
				case SExpr(e, _): exprReferencesIdent(e, name);
				case SIf(c, t, e, _): exprReferencesIdent(c, name) || stmtsReferenceIdent(t, name) || (e != null && stmtsReferenceIdent(e, name));
				case SWhile(c, b, _): exprReferencesIdent(c, name) || stmtsReferenceIdent(b, name);
				case SDoWhile(b, c, _): stmtsReferenceIdent(b, name) || exprReferencesIdent(c, name);
				case SForIter(_, it, b, _): exprReferencesIdent(it, name) || stmtsReferenceIdent(b, name);
				case SForRange(_, st, en, _, b, _): exprReferencesIdent(st, name) || exprReferencesIdent(en, name) || stmtsReferenceIdent(b, name);
				case SSwitch(subj, arms, def, _):
					if (exprReferencesIdent(subj, name)) true else {
						var ah = false;
						for (a in arms) if ((a.guard != null && exprReferencesIdent(a.guard, name)) || stmtsReferenceIdent(a.body, name)) { ah = true; break; }
						ah || (def != null && stmtsReferenceIdent(def, name));
					};
				case STryCatch(tb, _, _, cb, fb, _): stmtsReferenceIdent(tb, name) || stmtsReferenceIdent(cb, name) || (fb != null && stmtsReferenceIdent(fb, name));
				case SReturn(v, _): v != null && exprReferencesIdent(v, name);
				case SThrow(v, _): exprReferencesIdent(v, name);
				case SBlock(ss, _): stmtsReferenceIdent(ss, name);
				case SBreak(_) | SContinue(_) | SComment(_): false;
				case SExt(ext):
					switch (ext) {
						case SSGuardLet(bs, eb):
							var bh = false;
							for (b in bs) if (exprReferencesIdent(b.value, name)) { bh = true; break; }
							bh || stmtsReferenceIdent(eb, name);
						case SSIfLet(bs, tb, eb):
							var bh = false;
							for (b in bs) if (exprReferencesIdent(b.value, name)) { bh = true; break; }
							bh || stmtsReferenceIdent(tb, name) || (eb != null && stmtsReferenceIdent(eb, name));
						case SSDoCatchTyped(db, cs):
							if (stmtsReferenceIdent(db, name)) true else {
								var ch = false;
								for (c in cs) {
									var cb = switch (c) {
										case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b): b;
									};
									if (stmtsReferenceIdent(cb, name)) { ch = true; break; }
								}
								ch;
							};
						case SSDefer(b): stmtsReferenceIdent(b, name);
					};
			};
			if (hit) return true;
		}
		return false;
	}

	static function lvalueMutatesField(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		base:String,
		field:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(nm): nm == base;
			case EField(r, fn):
				switch (r.kind) {
					case EIdent(nm) if (nm == base): fn == field;
					case _: lvalueMutatesField(r, base, field);
				};
			case EIndex(r, _): lvalueMutatesField(r, base, field);
			case EExt(SEForceUnwrap(x) | SEOptionalChain(x, _)): lvalueMutatesField(x, base, field);
			case _: exprRootIdent(expr) == base;
		};
	}

	static function closureMayMutateField(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		base:String,
		field:String
	):Bool {
		return switch (expr.kind) {
			case EExt(SEInOut(inner)):
				lvalueMutatesField(inner, base, field) || closureMayMutateField(inner, base, field);
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): closureMayMutateField(e, base, field);
					case TLBBlock(ss): stmtsClosureMayMutateField(ss, base, field);
				};
			case EExt(SESwiftClosure(_, _, _, body)):
				stmtsClosureMayMutateField(body, base, field);
			case ECall(tgt, args):
				var tHit = switch (tgt) {
					case TCTMethod(r, _): lvalueMutatesField(r, base, field) || closureMayMutateField(r, base, field);
					case TCTClosure(c): closureMayMutateField(c, base, field);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) {
					var passesObj = switch (a.kind) {
						case EIdent(nm): nm == base;
						case _: false;
					};
					if (passesObj || closureMayMutateField(a, base, field)) return true;
				}
				false;
			case EExt(SELabeledCall(tgt, args)):
				var tHit = switch (tgt) {
					case TCTMethod(r, _): lvalueMutatesField(r, base, field) || closureMayMutateField(r, base, field);
					case TCTClosure(c): closureMayMutateField(c, base, field);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) {
					var passesObj = switch (a.value.kind) {
						case EIdent(nm): nm == base;
						case _: false;
					};
					if (passesObj || closureMayMutateField(a.value, base, field)) return true;
				}
				false;
			case EField(r, _): closureMayMutateField(r, base, field);
			case EIndex(r, i): closureMayMutateField(r, base, field) || closureMayMutateField(i, base, field);
			case EUnary(_, x) | ECast(x, _, _): closureMayMutateField(x, base, field);
			case EBinary(_, l, r): closureMayMutateField(l, base, field) || closureMayMutateField(r, base, field);
			case ECond(c, t, f): closureMayMutateField(c, base, field) || closureMayMutateField(t, base, field) || closureMayMutateField(f, base, field);
			case EArrayLit(es) | ETupleLit(es):
				for (e in es) if (closureMayMutateField(e, base, field)) return true;
				false;
			case ERecordLit(_, fs):
				for (f in fs) if (closureMayMutateField(f.value, base, field)) return true;
				false;
			case EBlockExpr(ss, tail): stmtsClosureMayMutateField(ss, base, field) || (tail != null && closureMayMutateField(tail, base, field));
			case EExt(SETryExpr(_, x) | SEForceUnwrap(x) | SEOptionalChain(x, _) | SEIsCheck(x, _)):
				closureMayMutateField(x, base, field);
			case EExt(SENilCoalesce(l, r)): closureMayMutateField(l, base, field) || closureMayMutateField(r, base, field);
			case EExt(SEStringInterp(_, es)):
				for (e in es) if (closureMayMutateField(e, base, field)) return true;
				false;
			case EIdent(_) | ELit(_) | EQualifiedIdent(_, _): false;
		};
	}

	static function stmtsClosureMayMutateField(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		base:String,
		field:String
	):Bool {
		for (s in stmts) {
			var hit = switch (s) {
				case SAssign(t, _, v, _):
					lvalueMutatesField(t, base, field) || closureMayMutateField(t, base, field) || closureMayMutateField(v, base, field);
				case SLocal(_, _, _, init, _): init != null && closureMayMutateField(init, base, field);
				case SExpr(e, _): closureMayMutateField(e, base, field);
				case SIf(c, t, e, _): closureMayMutateField(c, base, field) || stmtsClosureMayMutateField(t, base, field) || (e != null && stmtsClosureMayMutateField(e, base, field));
				case SWhile(c, b, _): closureMayMutateField(c, base, field) || stmtsClosureMayMutateField(b, base, field);
				case SDoWhile(b, c, _): stmtsClosureMayMutateField(b, base, field) || closureMayMutateField(c, base, field);
				case SForIter(_, it, b, _): closureMayMutateField(it, base, field) || stmtsClosureMayMutateField(b, base, field);
				case SForRange(_, st, en, _, b, _): closureMayMutateField(st, base, field) || closureMayMutateField(en, base, field) || stmtsClosureMayMutateField(b, base, field);
				case SSwitch(subj, arms, def, _):
					if (closureMayMutateField(subj, base, field)) true else {
						var ah = false;
						for (a in arms) if ((a.guard != null && closureMayMutateField(a.guard, base, field)) || stmtsClosureMayMutateField(a.body, base, field)) { ah = true; break; }
						ah || (def != null && stmtsClosureMayMutateField(def, base, field));
					};
				case STryCatch(tb, _, _, cb, fb, _): stmtsClosureMayMutateField(tb, base, field) || stmtsClosureMayMutateField(cb, base, field) || (fb != null && stmtsClosureMayMutateField(fb, base, field));
				case SReturn(v, _): v != null && closureMayMutateField(v, base, field);
				case SThrow(v, _): closureMayMutateField(v, base, field);
				case SBlock(ss, _): stmtsClosureMayMutateField(ss, base, field);
				case SBreak(_) | SContinue(_) | SComment(_): false;
				case SExt(ext):
					switch (ext) {
						case SSGuardLet(bs, eb):
							var bh = false;
							for (b in bs) if (closureMayMutateField(b.value, base, field)) { bh = true; break; }
							bh || stmtsClosureMayMutateField(eb, base, field);
						case SSIfLet(bs, tb, eb):
							var bh = false;
							for (b in bs) if (closureMayMutateField(b.value, base, field)) { bh = true; break; }
							bh || stmtsClosureMayMutateField(tb, base, field) || (eb != null && stmtsClosureMayMutateField(eb, base, field));
						case SSDoCatchTyped(db, cs):
							if (stmtsClosureMayMutateField(db, base, field)) true else {
								var ch = false;
								for (c in cs) {
									var cb = switch (c) {
										case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b): b;
									};
									if (stmtsClosureMayMutateField(cb, base, field)) { ch = true; break; }
								}
								ch;
							};
						case SSDefer(b): stmtsClosureMayMutateField(b, base, field);
					};
			};
			if (hit) return true;
		}
		return false;
	}

	static function closureMutatesIdent(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String
	):Bool {
		return switch (expr.kind) {
			case EExt(SEInOut(inner)):
				switch (inner.kind) {
					case EIdent(nm) if (nm == name): true;
					case EField({kind: EIdent(nm)}, _) if (nm == name): true;
					case _: closureMutatesIdent(inner, name);
				};
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): closureMutatesIdent(e, name);
					case TLBBlock(ss): stmtsClosureMutateIdent(ss, name);
				};
			case EExt(SESwiftClosure(_, _, _, body)):
				stmtsClosureMutateIdent(body, name);
			case ECall(tgt, args):
				var tHit = switch (tgt) {
					case TCTMethod(r, _): exprRootIdent(r) == name || closureMutatesIdent(r, name);
					case TCTClosure(c): closureMutatesIdent(c, name);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) {
					var passesObj = switch (a.kind) {
						case EIdent(nm): nm == name;
						case _: false;
					};
					if (passesObj || closureMutatesIdent(a, name)) return true;
				}
				false;
			case EExt(SELabeledCall(tgt, args)):
				var tHit = switch (tgt) {
					case TCTMethod(r, _): exprRootIdent(r) == name || closureMutatesIdent(r, name);
					case TCTClosure(c): closureMutatesIdent(c, name);
					case _: false;
				};
				if (tHit) return true;
				for (a in args) {
					var passesObj = switch (a.value.kind) {
						case EIdent(nm): nm == name;
						case _: false;
					};
					if (passesObj || closureMutatesIdent(a.value, name)) return true;
				}
				false;
			case EField(r, _): closureMutatesIdent(r, name);
			case EIndex(r, i): closureMutatesIdent(r, name) || closureMutatesIdent(i, name);
			case EUnary(_, x) | ECast(x, _, _): closureMutatesIdent(x, name);
			case EBinary(_, l, r): closureMutatesIdent(l, name) || closureMutatesIdent(r, name);
			case ECond(c, t, f): closureMutatesIdent(c, name) || closureMutatesIdent(t, name) || closureMutatesIdent(f, name);
			case EArrayLit(es) | ETupleLit(es):
				for (e in es) if (closureMutatesIdent(e, name)) return true;
				false;
			case ERecordLit(_, fs):
				for (f in fs) if (closureMutatesIdent(f.value, name)) return true;
				false;
			case EBlockExpr(ss, tail): stmtsClosureMutateIdent(ss, name) || (tail != null && closureMutatesIdent(tail, name));
			case EExt(SETryExpr(_, x) | SEForceUnwrap(x) | SEOptionalChain(x, _) | SEIsCheck(x, _)):
				closureMutatesIdent(x, name);
			case EExt(SENilCoalesce(l, r)): closureMutatesIdent(l, name) || closureMutatesIdent(r, name);
			case EExt(SEStringInterp(_, es)):
				for (e in es) if (closureMutatesIdent(e, name)) return true;
				false;
			case EIdent(_) | ELit(_) | EQualifiedIdent(_, _): false;
		};
	}

	static function stmtsClosureMutateIdent(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String
	):Bool {
		for (s in stmts) {
			var hit = switch (s) {
				case SAssign(t, _, v, _):
					var lHit = switch (t.kind) {
						case EIdent(nm) if (nm == name): true;
						case EField({kind: EIdent(nm)}, _) if (nm == name): true;
						case _: closureMutatesIdent(t, name);
					};
					lHit || closureMutatesIdent(v, name);
				case SLocal(_, _, _, init, _): init != null && closureMutatesIdent(init, name);
				case SExpr(e, _): closureMutatesIdent(e, name);
				case SIf(c, t, e, _): closureMutatesIdent(c, name) || stmtsClosureMutateIdent(t, name) || (e != null && stmtsClosureMutateIdent(e, name));
				case SWhile(c, b, _): closureMutatesIdent(c, name) || stmtsClosureMutateIdent(b, name);
				case SDoWhile(b, c, _): stmtsClosureMutateIdent(b, name) || closureMutatesIdent(c, name);
				case SForIter(_, it, b, _): closureMutatesIdent(it, name) || stmtsClosureMutateIdent(b, name);
				case SForRange(_, st, en, _, b, _): closureMutatesIdent(st, name) || closureMutatesIdent(en, name) || stmtsClosureMutateIdent(b, name);
				case SSwitch(subj, arms, def, _):
					if (closureMutatesIdent(subj, name)) true else {
						var ah = false;
						for (a in arms) if ((a.guard != null && closureMutatesIdent(a.guard, name)) || stmtsClosureMutateIdent(a.body, name)) { ah = true; break; }
						ah || (def != null && stmtsClosureMutateIdent(def, name));
					};
				case STryCatch(tb, _, _, cb, fb, _): stmtsClosureMutateIdent(tb, name) || stmtsClosureMutateIdent(cb, name) || (fb != null && stmtsClosureMutateIdent(fb, name));
				case SReturn(v, _): v != null && closureMutatesIdent(v, name);
				case SThrow(v, _): closureMutatesIdent(v, name);
				case SBlock(ss, _): stmtsClosureMutateIdent(ss, name);
				case SBreak(_) | SContinue(_) | SComment(_): false;
				case SExt(ext):
					switch (ext) {
						case SSGuardLet(bs, eb):
							var bh = false;
							for (b in bs) if (closureMutatesIdent(b.value, name)) { bh = true; break; }
							bh || stmtsClosureMutateIdent(eb, name);
						case SSIfLet(bs, tb, eb):
							var bh = false;
							for (b in bs) if (closureMutatesIdent(b.value, name)) { bh = true; break; }
							bh || stmtsClosureMutateIdent(tb, name) || (eb != null && stmtsClosureMutateIdent(eb, name));
						case SSDoCatchTyped(db, cs):
							if (stmtsClosureMutateIdent(db, name)) true else {
								var ch = false;
								for (c in cs) {
									var cb = switch (c) {
										case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b): b;
									};
									if (stmtsClosureMutateIdent(cb, name)) { ch = true; break; }
								}
								ch;
							};
						case SSDefer(b): stmtsClosureMutateIdent(b, name);
					};
			};
			if (hit) return true;
		}
		return false;
	}

	static function renameIdentInExpr(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		oldName:String,
		newName:String
	):TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var kind = switch (expr.kind) {
			case EIdent(nm) if (nm == oldName): EIdent(newName);
			case EField(r, n): EField(renameIdentInExpr(r, oldName, newName), n);
			case EIndex(r, i): EIndex(renameIdentInExpr(r, oldName, newName), renameIdentInExpr(i, oldName, newName));
			case ECall(tgt, args):
				var nt = switch (tgt) {
					case TCTMethod(r, n): TCTMethod(renameIdentInExpr(r, oldName, newName), n);
					case TCTClosure(c): TCTClosure(renameIdentInExpr(c, oldName, newName));
					case other: other;
				};
				ECall(nt, [for (a in args) renameIdentInExpr(a, oldName, newName)]);
			case EUnary(op, x): EUnary(op, renameIdentInExpr(x, oldName, newName));
			case EBinary(op, l, r): EBinary(op, renameIdentInExpr(l, oldName, newName), renameIdentInExpr(r, oldName, newName));
			case ECast(x, ty, ck): ECast(renameIdentInExpr(x, oldName, newName), ty, ck);
			case ECond(c, t, f): ECond(renameIdentInExpr(c, oldName, newName), renameIdentInExpr(t, oldName, newName), renameIdentInExpr(f, oldName, newName));
			case EArrayLit(es): EArrayLit([for (e in es) renameIdentInExpr(e, oldName, newName)]);
			case ETupleLit(es): ETupleLit([for (e in es) renameIdentInExpr(e, oldName, newName)]);
			case ERecordLit(tn, fs): ERecordLit(tn, [for (f in fs) {name: f.name, value: renameIdentInExpr(f.value, oldName, newName)}]);
			case ELambda(ps, rt, body):
				var shadowed = false;
				for (p in ps) if (p.name == oldName) { shadowed = true; break; }
				if (shadowed) expr.kind else ELambda(ps, rt, switch (body) {
					case TLBExpr(e): TLBExpr(renameIdentInExpr(e, oldName, newName));
					case TLBBlock(ss): TLBBlock(renameIdentInStmts(ss, oldName, newName));
				});
			case EBlockExpr(ss, tail): EBlockExpr(renameIdentInStmts(ss, oldName, newName), tail != null ? renameIdentInExpr(tail, oldName, newName) : null);
			case EExt(ext):
				switch (ext) {
					case SELabeledCall(tgt, args):
						var nt = switch (tgt) {
							case TCTMethod(r, n): TCTMethod(renameIdentInExpr(r, oldName, newName), n);
							case TCTClosure(c): TCTClosure(renameIdentInExpr(c, oldName, newName));
							case other: other;
						};
						EExt(SELabeledCall(nt, [for (a in args) {label: a.label, value: renameIdentInExpr(a.value, oldName, newName)}]));
					case SETryExpr(k, x): EExt(SETryExpr(k, renameIdentInExpr(x, oldName, newName)));
					case SEInOut(x): EExt(SEInOut(renameIdentInExpr(x, oldName, newName)));
					case SEForceUnwrap(x): EExt(SEForceUnwrap(renameIdentInExpr(x, oldName, newName)));
					case SEOptionalChain(r, n): EExt(SEOptionalChain(renameIdentInExpr(r, oldName, newName), n));
					case SEIsCheck(x, ty): EExt(SEIsCheck(renameIdentInExpr(x, oldName, newName), ty));
					case SENilCoalesce(l, r): EExt(SENilCoalesce(renameIdentInExpr(l, oldName, newName), renameIdentInExpr(r, oldName, newName)));
					case SESwiftClosure(ps, rt, esc, body):
						var shadowed = false;
						for (p in ps) if (p.name == oldName) { shadowed = true; break; }
						if (shadowed) expr.kind else EExt(SESwiftClosure(ps, rt, esc, renameIdentInStmts(body, oldName, newName)));
					case SEStringInterp(pts, es): EExt(SEStringInterp(pts, [for (e in es) renameIdentInExpr(e, oldName, newName)]));
				};
			case other: other;
		};
		return CoreAst.mkExpr(kind, expr.ty, expr.span);
	}

	static function renameIdentInStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		oldName:String,
		newName:String
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		var shadowed = false;
		for (s in stmts) {
			if (shadowed) {
				out.push(s);
				continue;
			}
			switch (s) {
				case SLocal(n, ty, mut, init, sp):
					out.push(SLocal(n, ty, mut, init != null ? renameIdentInExpr(init, oldName, newName) : null, sp));
					if (n == oldName) shadowed = true;
				case SAssign(t, op, v, sp):
					out.push(SAssign(renameIdentInExpr(t, oldName, newName), op, renameIdentInExpr(v, oldName, newName), sp));
				case SExpr(e, sp):
					out.push(SExpr(renameIdentInExpr(e, oldName, newName), sp));
				case SIf(c, t, e, sp):
					out.push(SIf(renameIdentInExpr(c, oldName, newName), renameIdentInStmts(t, oldName, newName), e != null ? renameIdentInStmts(e, oldName, newName) : null, sp));
				case SWhile(c, b, sp):
					out.push(SWhile(renameIdentInExpr(c, oldName, newName), renameIdentInStmts(b, oldName, newName), sp));
				case SDoWhile(b, c, sp):
					out.push(SDoWhile(renameIdentInStmts(b, oldName, newName), renameIdentInExpr(c, oldName, newName), sp));
				case SForIter(n, it, b, sp):
					out.push(SForIter(n, renameIdentInExpr(it, oldName, newName), n == oldName ? b : renameIdentInStmts(b, oldName, newName), sp));
				case SForRange(n, st, en, inc, b, sp):
					out.push(SForRange(n, renameIdentInExpr(st, oldName, newName), renameIdentInExpr(en, oldName, newName), inc, n == oldName ? b : renameIdentInStmts(b, oldName, newName), sp));
				case SSwitch(subj, arms, def, sp):
					out.push(SSwitch(
						renameIdentInExpr(subj, oldName, newName),
						[for (a in arms) {pattern: a.pattern, guard: a.guard != null ? renameIdentInExpr(a.guard, oldName, newName) : null, body: renameIdentInStmts(a.body, oldName, newName)}],
						def != null ? renameIdentInStmts(def, oldName, newName) : null,
						sp
					));
				case STryCatch(tb, cn, ct, cb, fb, sp):
					out.push(STryCatch(renameIdentInStmts(tb, oldName, newName), cn, ct, cn == oldName ? cb : renameIdentInStmts(cb, oldName, newName), fb != null ? renameIdentInStmts(fb, oldName, newName) : null, sp));
				case SReturn(v, sp):
					out.push(SReturn(v != null ? renameIdentInExpr(v, oldName, newName) : null, sp));
				case SThrow(v, sp):
					out.push(SThrow(renameIdentInExpr(v, oldName, newName), sp));
				case SBlock(ss, sp):
					out.push(SBlock(renameIdentInStmts(ss, oldName, newName), sp));
				case SExt(ext):
					switch (ext) {
						case SSGuardLet(bs, eb):
							var newBs = [];
							var shInGuard = false;
							for (b in bs) {
								newBs.push({name: b.name, value: shInGuard ? b.value : renameIdentInExpr(b.value, oldName, newName)});
								if (b.name == oldName) shInGuard = true;
							}
							out.push(SExt(SSGuardLet(newBs, shInGuard ? eb : renameIdentInStmts(eb, oldName, newName))));
							if (shInGuard) shadowed = true;
						case SSIfLet(bs, tb, eb):
							var newBs = [];
							var shInIf = false;
							for (b in bs) {
								newBs.push({name: b.name, value: shInIf ? b.value : renameIdentInExpr(b.value, oldName, newName)});
								if (b.name == oldName) shInIf = true;
							}
							out.push(SExt(SSIfLet(newBs, shInIf ? tb : renameIdentInStmts(tb, oldName, newName), eb != null ? renameIdentInStmts(eb, oldName, newName) : null)));
						case SSDoCatchTyped(db, cs):
							out.push(SExt(SSDoCatchTyped(renameIdentInStmts(db, oldName, newName), [for (c in cs) switch (c) {
								case SCCWildcard(b): SCCWildcard(renameIdentInStmts(b, oldName, newName));
								case SCCBind(en, b): SCCBind(en, en == oldName ? b : renameIdentInStmts(b, oldName, newName));
								case SCCType(en, et, b): SCCType(en, et, en == oldName ? b : renameIdentInStmts(b, oldName, newName));
								case SCCEnum(en, cn, bs, b): SCCEnum(en, cn, bs, (en == oldName || bs.indexOf(oldName) >= 0) ? b : renameIdentInStmts(b, oldName, newName));
							}])));
						case SSDefer(b):
							out.push(SExt(SSDefer(renameIdentInStmts(b, oldName, newName))));
					}
				case other:
					out.push(other);
			}
		}
		return out;
	}

	static function writebackDictLookupMutations(
		prog:TProgram<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		for (file in prog.files) {
			for (decl in file.decls) {
				writebackDictDecl(decl);
			}
		}
	}

	static function writebackDictDecl(
		decl:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		switch (decl) {
			case DClass(cls):
				if (cls.ctor != null && cls.ctor.body != null) {
					var mv = initialMutableVars(cls.ctor.params);
					cls.ctor.body = writebackDictStmts(cls.ctor.body, mv, []);
				}
				for (m in cls.methods) {
					if (m.body != null) {
						var mv = initialMutableVars(m.params);
						m.body = writebackDictStmts(m.body, mv, []);
					}
				}
				for (m in cls.staticMethods) {
					if (m.body != null) {
						var mv = initialMutableVars(m.params);
						m.body = writebackDictStmts(m.body, mv, []);
					}
				}
			case DTestSuite(_, helpers, staticHelpers, cases, _):
				for (h in helpers) {
					if (h.body != null) {
						var mv = initialMutableVars(h.params);
						h.body = writebackDictStmts(h.body, mv, []);
					}
				}
				for (h in staticHelpers) {
					if (h.body != null) {
						var mv = initialMutableVars(h.params);
						h.body = writebackDictStmts(h.body, mv, []);
					}
				}
				for (c in cases) {
					if (c.body != null) {
						c.body = writebackDictStmts(c.body, [], []);
					}
				}
			case DExt(SDAccessControl(_, inner)):
				writebackDictDecl(inner);
			case _:
		}
	}

	static function initialMutableVars(
		params:Array<TParam<SwiftTyExt>>
	):Array<String> {
		var out = new Array<String>();
		for (p in params) {
			if (p.isInout || p.isMutable) {
				out.push(p.name);
			}
		}
		return out;
	}

	static function isValueTypeForWriteback(ty:Null<TType<SwiftTyExt>>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyNullable(inner): isValueTypeForWriteback(inner);
			case TTyArray(_, _): true;
			case TTyScalar(TSBytes): true;
			case TTyNamed(_, nm, _):
				nm == "Array" || valueTypeNames.indexOf(nm) >= 0;
			case _: false;
		};
	}

	static function isDictBaseMutable(
		dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		mutableVars:Array<String>
	):Bool {
		return switch (dict.kind) {
			case EIdent(nm): mutableVars.indexOf(nm) >= 0;
			case EField(recv, _):
				switch (recv.kind) {
					case EIdent("self"): true;
					case EIdent(nm):
						if (mutableVars.indexOf(nm) >= 0) true;
						else {
							var clsName = extractNamedType(recv.ty);
							clsName != null && valueTypeNames.indexOf(clsName) < 0 && refClassNames.indexOf(clsName) >= 0;
						}
					case _: isDictBaseMutable(recv, mutableVars);
				};
			case _: false;
		};
	}

	static function makeDictWritebackStmt(
		dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		key:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		localName:String,
		unwrapVal:Bool,
		valTy:TType<SwiftTyExt>,
		span:bir.IrAst.IrSpan
	):TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt> {
		var idxTarget = key != null ? CoreAst.mkExpr(EIndex(dict, key), valTy, span) : dict;
		var valIdent = CoreAst.mkExpr(EIdent(localName), valTy, span);
		var rhs = unwrapVal ? CoreAst.mkExpr(EExt(SEForceUnwrap(valIdent)), valTy, span) : valIdent;
		var assign = SAssign(idxTarget, null, rhs, span);
		if (!unwrapVal) return assign;
		var cond = CoreAst.mkExpr(EBinary(TBNotEq, valIdent, CoreAst.mkExpr(ELit(TLNull), valTy, span)), TTyScalar(TSBool), span);
		return SIf(cond, [assign], null, span);
	}

	static function appendWritebackBeforeExits(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		localName:String,
		writeback:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var mutated = false;
		for (s in stmts) {
			switch (s) {
				case SReturn(_, _) | SBreak(_) | SContinue(_):
					if (mutated) {
						out.push(writeback);
					}
					out.push(s);
				case SIf(c, tb, eb, sp):
					var tbHas = stmtsMutateParam(tb, localName);
					var ebHas = eb != null && stmtsMutateParam(eb, localName);
					if (tbHas || ebHas) {
						var newTb = appendWritebackBeforeExits(tb, localName, writeback);
						var newEb = eb != null ? appendWritebackBeforeExits(eb, localName, writeback) : null;
						out.push(SIf(c, newTb, newEb, sp));
						mutated = true;
					} else {
						out.push(s);
					}
				case SBlock(inner, sp):
					if (stmtsMutateParam(inner, localName)) {
						out.push(SBlock(appendWritebackBeforeExits(inner, localName, writeback), sp));
						mutated = true;
					} else {
						out.push(s);
					}
				case _:
					if (stmtsMutateParam([s], localName)) {
						mutated = true;
					}
					out.push(s);
			}
		}
		return out;
	}

	static function condChecksNotNil(
		cond:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String
	):Bool {
		return switch (cond.kind) {
			case EBinary(TBBoolAnd, l, r):
				condChecksNotNil(l, name) || condChecksNotNil(r, name);
			case EBinary(TBNotEq, {kind: EIdent(nm)}, {kind: ELit(TLNull)}) if (nm == name):
				true;
			case EBinary(TBNotEq, {kind: ELit(TLNull)}, {kind: EIdent(nm)}) if (nm == name):
				true;
			case _: false;
		};
	}

	static function isShadowUnwrapNilCheck(
		cond:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		thenBody:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String
	):Bool {
		if (thenBody.length == 0 || !condChecksNotNil(cond, name)) return false;
		for (s in thenBody) {
			switch (s) {
				case SLocal(n, _, mut, init, _):
					if (mut == TMVar && n == name && init != null) {
						switch (init.kind) {
							case EExt(SEForceUnwrap({kind: EIdent(nm)})) if (nm == name):
								return true;
							case _:
						}
					}
				case _:
					break;
			}
		}
		return false;
	}

	static function exprMentionsAnyName(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		names:Array<String>
	):Bool {
		if (names.length == 0) return false;
		return switch (e.kind) {
			case EIdent(nm): names.indexOf(nm) >= 0;
			case EField(r, _): exprMentionsAnyName(r, names);
			case EIndex(r, idx): exprMentionsAnyName(r, names) || exprMentionsAnyName(idx, names);
			case EUnary(_, o): exprMentionsAnyName(o, names);
			case EBinary(_, l, r): exprMentionsAnyName(l, names) || exprMentionsAnyName(r, names);
			case EExt(SEForceUnwrap(inner)) | EExt(SEInOut(inner)): exprMentionsAnyName(inner, names);
			case _: false;
		};
	}

	static function lookupLocalType(
		localTypes:Array<{name:String, ty:TType<SwiftTyExt>}>,
		name:String
	):Null<TType<SwiftTyExt>> {
		var i = localTypes.length - 1;
		while (i >= 0) {
			if (localTypes[i].name == name) return localTypes[i].ty;
			i--;
		}
		return null;
	}

	static function exprAccessesSameDict(
		e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Bool {
		return switch [e.kind, dict.kind] {
			case [EIdent(n1), EIdent(n2)] if (n1 == n2): true;
			case [EField(_, f1), EField(_, f2)] if (f1 == f2): true;
			case [EField(r, _), _]: exprAccessesSameDict(r, dict);
			case [EIndex(r, idx), _]: exprAccessesSameDict(r, dict) || exprAccessesSameDict(idx, dict);
			case [ECall(target, args), _]:
				var hit = switch (target) {
					case TCTMethod(r, _): exprAccessesSameDict(r, dict);
					case TCTClosure(c): exprAccessesSameDict(c, dict);
					case _: false;
				};
				if (!hit) {
					for (a in args) {
						if (exprAccessesSameDict(a, dict)) { hit = true; break; }
					}
				}
				hit;
			case [EUnary(_, o), _]: exprAccessesSameDict(o, dict);
			case [EBinary(_, l, r), _]: exprAccessesSameDict(l, dict) || exprAccessesSameDict(r, dict);
			case [ECond(c, t, f), _]: exprAccessesSameDict(c, dict) || exprAccessesSameDict(t, dict) || exprAccessesSameDict(f, dict);
			case [ECast(inner, _, _), _]: exprAccessesSameDict(inner, dict);
			case [EBlockExpr(stmts, tail), _]:
				stmtsAccessSameDict(stmts, dict) || (tail != null && exprAccessesSameDict(tail, dict));
			case [EExt(SEForceUnwrap(inner)) | EExt(SEInOut(inner)) | EExt(SETryExpr(_, inner)) | EExt(SEIsCheck(inner, _)), _]:
				exprAccessesSameDict(inner, dict);
			case [EExt(SEOptionalChain(r, _)), _]: exprAccessesSameDict(r, dict);
			case [EExt(SENilCoalesce(l, r)), _]: exprAccessesSameDict(l, dict) || exprAccessesSameDict(r, dict);
			case [EExt(SELabeledCall(target, lArgs)), _]:
				var hit = switch (target) {
					case TCTMethod(r, _): exprAccessesSameDict(r, dict);
					case TCTClosure(c): exprAccessesSameDict(c, dict);
					case _: false;
				};
				if (!hit) {
					for (a in lArgs) {
						if (exprAccessesSameDict(a.value, dict)) { hit = true; break; }
					}
				}
				hit;
			case [EArrayLit(elems) | ETupleLit(elems), _]:
				var hit = false;
				for (el in elems) if (exprAccessesSameDict(el, dict)) { hit = true; break; }
				hit;
			case [ERecordLit(_, fields), _]:
				var hit = false;
				for (f in fields) if (exprAccessesSameDict(f.value, dict)) { hit = true; break; }
				hit;
			case _: false;
		};
	}

	static function stmtsAccessSameDict(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Bool {
		for (s in stmts) {
			var hit = switch (s) {
				case SLocal(_, _, _, init, _) if (init != null): exprAccessesSameDict(init, dict);
				case SAssign(lhs, _, rhs, _): exprAccessesSameDict(lhs, dict) || exprAccessesSameDict(rhs, dict);
				case SExpr(e, _): exprAccessesSameDict(e, dict);
				case SReturn(e, _) if (e != null): exprAccessesSameDict(e, dict);
				case SIf(c, tb, eb, _):
					exprAccessesSameDict(c, dict) || stmtsAccessSameDict(tb, dict) || (eb != null && stmtsAccessSameDict(eb, dict));
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					exprAccessesSameDict(c, dict) || stmtsAccessSameDict(b, dict);
				case SForIter(_, it, b, _):
					exprAccessesSameDict(it, dict) || stmtsAccessSameDict(b, dict);
				case SForRange(_, st, en, _, b, _):
					exprAccessesSameDict(st, dict) || exprAccessesSameDict(en, dict) || stmtsAccessSameDict(b, dict);
				case SSwitch(subj, arms, def, _):
					var ah = exprAccessesSameDict(subj, dict);
					if (!ah) for (a in arms) if (stmtsAccessSameDict(a.body, dict)) { ah = true; break; }
					ah || (def != null && stmtsAccessSameDict(def, dict));
				case SBlock(inner, _): stmtsAccessSameDict(inner, dict);
				case _: false;
			};
			if (hit) return true;
		}
		return false;
	}

	static function stmtsContainEarlyExit(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Bool {
		for (s in stmts) {
			var hit = switch (s) {
				case SReturn(_, _) | SThrow(_, _): true;
				case SIf(_, tb, eb, _): stmtsContainEarlyExit(tb) || (eb != null && stmtsContainEarlyExit(eb));
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForIter(_, _, b, _) | SForRange(_, _, _, _, b, _):
					stmtsContainEarlyExit(b);
				case SSwitch(_, arms, def, _):
					var ah = false;
					for (a in arms) if (stmtsContainEarlyExit(a.body)) { ah = true; break; }
					ah || (def != null && stmtsContainEarlyExit(def));
				case SBlock(inner, _): stmtsContainEarlyExit(inner);
				case STryCatch(tb, _, _, cb, fb, _):
					stmtsContainEarlyExit(tb) || stmtsContainEarlyExit(cb) || (fb != null && stmtsContainEarlyExit(fb));
				case SExt(SSGuardLet(_, eb)): stmtsContainEarlyExit(eb);
				case SExt(SSIfLet(_, tb, eb)): stmtsContainEarlyExit(tb) || (eb != null && stmtsContainEarlyExit(eb));
				case SExt(SSDoCatchTyped(db, clauses)):
					var ch = stmtsContainEarlyExit(db);
					if (!ch) for (cl in clauses) {
						switch (cl) {
							case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b):
								if (stmtsContainEarlyExit(b)) { ch = true; break; }
						}
					}
					ch;
				case SExt(SSDefer(b)): stmtsContainEarlyExit(b);
				case _: false;
			};
			if (hit) return true;
		}
		return false;
	}

	static function writebackDictLoop(
		body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		mutableVars:Array<String>,
		bindings:Array<{name:String, dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, key:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, ty:TType<SwiftTyExt>, isNullable:Bool}>,
		localTypes:Array<{name:String, ty:TType<SwiftTyExt>}>,
		sp:bir.IrAst.IrSpan
	):{body:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, after:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>} {
		var innerBindings = new Array<{name:String, dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, key:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, ty:TType<SwiftTyExt>, isNullable:Bool}>();
		var hoisted = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		var hasEarlyExit = stmtsContainEarlyExit(body);
		for (b in bindings) {
			if (!hasEarlyExit && !b.isNullable && b.key != null && stmtsMutateParam(body, b.name) && !stmtsAccessSameDict(body, b.dict)) {
				hoisted.push(makeDictWritebackStmt(b.dict, b.key, b.name, false, b.ty, sp));
			} else {
				innerBindings.push(b);
			}
		}
		var newBody = writebackDictStmtsWithState(body, mutableVars, innerBindings, localTypes).stmts;
		return {body: newBody, after: hoisted};
	}

	static function writebackDictStmts(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		outerMutable:Array<String>,
		outerBindings:Array<{name:String, dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, key:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, ty:TType<SwiftTyExt>, isNullable:Bool}>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		return writebackDictStmtsWithState(stmts, outerMutable, outerBindings, []).stmts;
	}

	static function isWritebackContainerType(ty:Null<TType<SwiftTyExt>>):Bool {
		return isDictType(ty) || isArrayType(ty);
	}

	static function writebackDictStmtsWithState(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		outerMutable:Array<String>,
		outerBindings:Array<{name:String, dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, key:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, ty:TType<SwiftTyExt>, isNullable:Bool}>,
		outerTypes:Array<{name:String, ty:TType<SwiftTyExt>}>
	):{stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, bindings:Array<{name:String, dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, key:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, ty:TType<SwiftTyExt>, isNullable:Bool}>} {
		var mutableVars = outerMutable.copy();
		var bindings = outerBindings.copy();
		var localTypes = outerTypes.copy();
		var declaredHere = new Array<String>();
		var out = new Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>();
		for (s in stmts) {
			switch (s) {
				case SLocal(name, ty, mut, init, sp):
					if (mut == TMVar && mutableVars.indexOf(name) < 0) {
						mutableVars.push(name);
					}
					if (declaredHere.indexOf(name) < 0) {
						declaredHere.push(name);
					}
					localTypes = [for (lt in localTypes) if (lt.name != name) lt];
					localTypes.push({name: name, ty: ty});
					var kept = false;
					if (mut == TMVar && init != null) {
						switch (init.kind) {
							case EIndex(dict, key) if (isWritebackContainerType(dict.ty) && isValueTypeForWriteback(ty) && isDictBaseMutable(dict, mutableVars)):
								var isNull = switch (ty) { case TTyNullable(_): true; case _: false; };
								var baseTy = switch (ty) { case TTyNullable(inner): inner; case _: ty; };
								bindings = [for (b in bindings) if (b.name != name) b];
								bindings.push({name: name, dict: dict, key: key, ty: baseTy, isNullable: isNull});
								kept = true;
							case EField(_, _) if (isValueTypeForWriteback(ty) && isDictBaseMutable(init, mutableVars)):
								var isNull = switch (ty) { case TTyNullable(_): true; case _: false; };
								var baseTy = switch (ty) { case TTyNullable(inner): inner; case _: ty; };
								bindings = [for (b in bindings) if (b.name != name) b];
								bindings.push({name: name, dict: init, key: null, ty: baseTy, isNullable: isNull});
								kept = true;
							case _:
						}
					}
					if (!kept) {
						bindings = [for (b in bindings) if (b.name != name) b];
					}
					out.push(s);
				case SAssign(lhs, op, rhs, sp):
					out.push(s);
					var addedStore = false;
					if (op == null) {
						switch (lhs.kind) {
							case EIndex(dict, key) if (isWritebackContainerType(dict.ty) && isDictBaseMutable(dict, mutableVars)):
								switch (rhs.kind) {
									case EIdent(name) if (mutableVars.indexOf(name) >= 0):
										var rhsTy = lookupLocalType(localTypes, name);
										if (rhsTy == null) rhsTy = rhs.ty;
										if (isValueTypeForWriteback(rhsTy)) {
											var isNull = switch (rhsTy) { case TTyNullable(_): true; case _: false; };
											var baseTy = switch (rhsTy) { case TTyNullable(inner): inner; case _: rhsTy; };
											bindings = [for (b in bindings) if (b.name != name) b];
											bindings.push({name: name, dict: dict, key: key, ty: baseTy, isNullable: isNull});
											addedStore = true;
										}
									case _:
								}
							case _:
						}
					}
					if (!addedStore) {
						var lhsRoot = exprRootIdent(lhs);
						var lhsIsBareIdent = switch (lhs.kind) { case EIdent(_): true; case _: false; };
						var remaining:Array<{name:String, dict:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>, key:Null<TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, ty:TType<SwiftTyExt>, isNullable:Bool}> = [];
						for (b in bindings) {
							var baseInvalidated = (lhsRoot != null && (exprMentionsAnyName(b.dict, [lhsRoot]) || (b.key != null && exprMentionsAnyName(b.key, [lhsRoot]))))
								|| (lhsRoot != null && lhsRoot == b.name && lhsIsBareIdent);
							if (baseInvalidated) {
								continue;
							}
							if ((lhsRoot == b.name && !lhsIsBareIdent) || exprMutatesParam(rhs, b.name)) {
								out.push(makeDictWritebackStmt(b.dict, b.key, b.name, b.isNullable, b.ty, sp));
							}
							remaining.push(b);
						}
						bindings = remaining;
					}
				case SIf(cond, thenBody, elseBody, sp):
					var matched = new Array<{name:String, wb:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>}>();
					for (b in bindings) {
						if (b.isNullable && isShadowUnwrapNilCheck(cond, thenBody, b.name) && stmtsMutateParam(thenBody, b.name)) {
							matched.push({name: b.name, wb: makeDictWritebackStmt(b.dict, b.key, b.name, false, b.ty, sp)});
						}
					}
					if (matched.length > 0) {
						var inner = writebackDictStmtsWithState(thenBody, mutableVars, bindings, localTypes).stmts;
						for (m in matched) {
							inner = appendWritebackBeforeExits(inner, m.name, m.wb);
						}
						var endsWithExit = inner.length > 0 && switch (inner[inner.length - 1]) {
							case SReturn(_, _) | SBreak(_) | SContinue(_) | SThrow(_, _): true;
							case _: false;
						};
						if (!endsWithExit) {
							for (m in matched) {
								inner.push(m.wb);
							}
						}
						var newElse = elseBody != null ? writebackDictStmtsWithState(elseBody, mutableVars, bindings, localTypes).stmts : null;
						out.push(SIf(cond, inner, newElse, sp));
					} else {
						var newThen = writebackDictStmtsWithState(thenBody, mutableVars, bindings, localTypes).stmts;
						var newElse = elseBody != null ? writebackDictStmtsWithState(elseBody, mutableVars, bindings, localTypes).stmts : null;
						out.push(SIf(cond, newThen, newElse, sp));
					}
				case SWhile(c, b, sp):
					var lr = writebackDictLoop(b, mutableVars, bindings, localTypes, sp);
					out.push(SWhile(c, lr.body, sp));
					for (wb in lr.after) out.push(wb);
				case SDoWhile(b, c, sp):
					var lr = writebackDictLoop(b, mutableVars, bindings, localTypes, sp);
					out.push(SDoWhile(lr.body, c, sp));
					for (wb in lr.after) out.push(wb);
				case SForIter(n, it, b, sp):
					var lr = writebackDictLoop(b, mutableVars, bindings, localTypes, sp);
					out.push(SForIter(n, it, lr.body, sp));
					for (wb in lr.after) out.push(wb);
				case SForRange(n, st, en, inc, b, sp):
					var lr = writebackDictLoop(b, mutableVars, bindings, localTypes, sp);
					out.push(SForRange(n, st, en, inc, lr.body, sp));
					for (wb in lr.after) out.push(wb);
				case SSwitch(subj, arms, def, sp):
					var newArms = [for (a in arms) {pattern: a.pattern, guard: a.guard, body: writebackDictStmtsWithState(a.body, mutableVars, bindings, localTypes).stmts}];
					var newDef = def != null ? writebackDictStmtsWithState(def, mutableVars, bindings, localTypes).stmts : null;
					out.push(SSwitch(subj, newArms, newDef, sp));
				case SBlock(inner, sp):
					var res = writebackDictStmtsWithState(inner, mutableVars, bindings, localTypes);
					out.push(SBlock(res.stmts, sp));
					var innerDecls = new Array<String>();
					for (st in inner) {
						switch (st) {
							case SLocal(nm, _, _, _, _):
								if (innerDecls.indexOf(nm) < 0) innerDecls.push(nm);
							case _:
						}
					}
					for (b in res.bindings) {
						if (innerDecls.indexOf(b.name) < 0
							&& outerMutable.concat([for (d in declaredHere) d]).indexOf(b.name) >= 0
							&& !exprMentionsAnyName(b.dict, innerDecls)
							&& (b.key == null || !exprMentionsAnyName(b.key, innerDecls))) {
							bindings = [for (existing in bindings) if (existing.name != b.name) existing];
							bindings.push(b);
						}
					}
				case SReturn(val, sp) if (val != null):
					switch (val.kind) {
						case EBlockExpr(inner, tail):
							var res = writebackDictStmtsWithState(inner, mutableVars, bindings, localTypes);
							out.push(SReturn(CoreAst.mkExpr(EBlockExpr(res.stmts, tail), val.ty, val.span), sp));
						case _:
							out.push(s);
					}
				case SExpr(e, sp):
					var handledBlockExpr = false;
					switch (e.kind) {
						case EBlockExpr(inner, tail):
							var res = writebackDictStmtsWithState(inner, mutableVars, bindings, localTypes);
							var innerDecls = new Array<String>();
							for (st in inner) {
								switch (st) {
									case SLocal(nm, _, _, _, _):
										if (innerDecls.indexOf(nm) < 0) innerDecls.push(nm);
									case _:
								}
							}
							for (b in res.bindings) {
								if (innerDecls.indexOf(b.name) < 0
									&& outerMutable.concat([for (d in declaredHere) d]).indexOf(b.name) >= 0
									&& !exprMentionsAnyName(b.dict, innerDecls)
									&& (b.key == null || !exprMentionsAnyName(b.key, innerDecls))) {
									bindings = [for (existing in bindings) if (existing.name != b.name) existing];
									bindings.push(b);
								}
							}
							out.push(SExpr(CoreAst.mkExpr(EBlockExpr(res.stmts, tail), e.ty, e.span), sp));
							handledBlockExpr = true;
						case _:
					}
					if (!handledBlockExpr) {
						out.push(s);
						for (b in bindings) {
							if (exprMutatesParam(e, b.name)) {
								out.push(makeDictWritebackStmt(b.dict, b.key, b.name, b.isNullable, b.ty, sp));
							}
						}
					}
				case STryCatch(tb, cn, ct, cb, fb, sp):
					var newTry = writebackDictStmtsWithState(tb, mutableVars, bindings, localTypes).stmts;
					var catchBindings = cn != null ? [for (b in bindings) if (b.name != cn) b] : bindings;
					var newCatch = writebackDictStmtsWithState(cb, mutableVars, catchBindings, localTypes).stmts;
					var newFin = fb != null ? writebackDictStmtsWithState(fb, mutableVars, bindings, localTypes).stmts : null;
					out.push(STryCatch(newTry, cn, ct, newCatch, newFin, sp));
				case SExt(ext):
					switch (ext) {
						case SSGuardLet(bs, eb):
							var newEb = writebackDictStmtsWithState(eb, mutableVars, bindings, localTypes).stmts;
							for (b in bs) {
								bindings = [for (existing in bindings) if (existing.name != b.name) existing];
							}
							out.push(SExt(SSGuardLet(bs, newEb)));
						case SSIfLet(bs, tb, eb):
							var thenBindings = [for (existing in bindings) {
								var sh = false;
								for (b in bs) if (b.name == existing.name) { sh = true; break; }
								if (!sh) existing;
							}];
							var newTb = writebackDictStmtsWithState(tb, mutableVars, thenBindings, localTypes).stmts;
							var newEb = eb != null ? writebackDictStmtsWithState(eb, mutableVars, bindings, localTypes).stmts : null;
							out.push(SExt(SSIfLet(bs, newTb, newEb)));
						case SSDoCatchTyped(db, cs):
							var newDb = writebackDictStmtsWithState(db, mutableVars, bindings, localTypes).stmts;
							var newCs = [for (c in cs) switch (c) {
								case SCCWildcard(b): SCCWildcard(writebackDictStmtsWithState(b, mutableVars, bindings, localTypes).stmts);
								case SCCBind(en, b): SCCBind(en, writebackDictStmtsWithState(b, mutableVars, [for (ex in bindings) if (ex.name != en) ex], localTypes).stmts);
								case SCCType(en, et, b): SCCType(en, et, writebackDictStmtsWithState(b, mutableVars, [for (ex in bindings) if (ex.name != en) ex], localTypes).stmts);
								case SCCEnum(en, cn, bns, b):
									var cb = [for (ex in bindings) if (ex.name != en && bns.indexOf(ex.name) < 0) ex];
									SCCEnum(en, cn, bns, writebackDictStmtsWithState(b, mutableVars, cb, localTypes).stmts);
							}];
							out.push(SExt(SSDoCatchTyped(newDb, newCs)));
						case SSDefer(b):
							out.push(SExt(SSDefer(writebackDictStmtsWithState(b, mutableVars, bindings, localTypes).stmts)));
					}
				case _:
					out.push(s);
			}
		}
		return {stmts: out, bindings: bindings};
	}
}

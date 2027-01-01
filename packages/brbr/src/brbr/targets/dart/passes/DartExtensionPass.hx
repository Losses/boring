package brbr.targets.dart.passes;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrField;
import bir.IrAst.IrFunc;
import bir.IrModule.IrModule;
import bir.IrTypes.IrType;
import brbr.ir.IrView;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt.DartDeclExt;
import brbr.targets.dart.ast.DartExt.DartExprExt;
import brbr.targets.dart.ast.DartExt.DartStmtExt;
import brbr.targets.dart.ast.DartExt.DartTyExt;
import brbr.targets.dart.ast.DartExt.TDartPattern;

typedef ExtensionEntry = {
	clsFullName:String,
	clsName:String,
	field:IrField,
	func:IrFunc,
	receiverKey:String,
	receiverShort:String,
	promoted:Bool
}

/**
 * Library-scoped grouping and collision resolution for Dart `@:extension`
 * static methods (docs/specs/features/10-static-extension.md).
 *
 * Groups all `@:extension` static functions in one module over the same
 * receiver type into a single `extension <Receiver>Extension on <Receiver>`
 * declaration. Because Dart extensions cannot overload a member name, the
 * first declaration (source order) wins the extension spelling; any later
 * declaration with the same `(receiver, memberName)` stays in its declaring
 * class as a `static` method and keeps the class-qualified call form.
 */
class DartExtensionPass {
	public static function hasExtensionMeta(f:IrField):Bool {
		return IrView.hasMeta(f.meta, ":extension") || IrView.hasMeta(f.meta, "extension");
	}

	static function receiverTypeInfo(ty:IrType):Null<{key:String, short:String}> {
		return switch (ty) {
			case TClass(fullName, _) | TInterface(fullName, _) | TEnum(fullName, _):
				{key: fullName, short: shortName(fullName)};
			case TAbstract(fullName, _, _):
				{key: fullName, short: shortName(fullName)};
			case TTypedef(_, fullName, _, _):
				{key: fullName, short: shortName(fullName)};
			case TTypeRef(inner):
				receiverTypeInfo(inner);
			case _:
				null;
		};
	}

	static function shortName(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot >= 0 && dot + 1 < fullName.length ? fullName.substr(dot + 1) : fullName;
	}

	public static function analyzeModule(mod:IrModule):Array<ExtensionEntry> {
		var entries:Array<ExtensionEntry> = [];
		var seen = new Map<String, Bool>();
		for (decl in mod.decls) {
			switch (decl) {
				case IDClass(cls):
					for (sf in cls.statics) {
						if (!hasExtensionMeta(sf) || sf.isExtern) continue;
						switch (sf.kind) {
							case IFKMethod(func) if (func.args.length >= 1):
								var info = receiverTypeInfo(func.args[0].ty);
								if (info == null) continue;
								var collisionKey = info.key + "::" + sf.name;
								var promoted = !seen.exists(collisionKey);
								if (promoted) seen.set(collisionKey, true);
								entries.push({
									clsFullName: cls.fullName,
									clsName: cls.name,
									field: sf,
									func: func,
									receiverKey: info.key,
									receiverShort: info.short,
									promoted: promoted
								});
							case _:
						}
					}
				case _:
			}
		}
		return entries;
	}

	public static function isPromotedExtension(
		view:IrView,
		clsName:String,
		methodName:String
	):Bool {
		var entry = view.getType(clsName);
		var modName = entry != null ? entry.moduleName : null;
		var targetMod:Null<IrModule> = null;
		if (modName != null) {
			for (m in view.program.modules) {
				if (m.name == modName) {
					targetMod = m;
					break;
				}
			}
		}
		if (targetMod == null) {
			for (m in view.program.modules) {
				for (d in m.decls) {
					switch (d) {
						case IDClass(cls) if (cls.fullName == clsName || cls.name == clsName):
							targetMod = m;
							break;
						case _:
					}
				}
				if (targetMod != null) break;
			}
		}
		if (targetMod == null) return false;
		var plan = analyzeModule(targetMod);
		for (e in plan) {
			if (e.field.name == methodName && (e.clsFullName == clsName || e.clsName == clsName)) {
				return e.promoted;
			}
		}
		return false;
	}

	public static function moduleHasPromotedExtension(mod:IrModule):Bool {
		var plan = analyzeModule(mod);
		for (e in plan) {
			if (e.promoted) return true;
		}
		return false;
	}

	/**
	 * Post-processes the lowered Dart declarations of a single module:
	 * moves promoted `@:extension` static methods out of their holder classes
	 * into library-scoped `DDExtensionDecl` blocks grouped by receiver type,
	 * turns colliding fallback holders into `final class`, and drops empty
	 * holder classes.
	 */
	public static function applyToModuleDecls(
		mod:IrModule,
		decls:Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>>,
		?view:IrView
	):Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>> {
		var plan = analyzeModule(mod);
		if (plan.length == 0) {
			return decls;
		}
		var promotedMap = new Map<String, ExtensionEntry>();
		var collidingClasses = new Map<String, Bool>();
		for (e in plan) {
			var k = e.clsName + "::" + e.field.name;
			if (e.promoted) {
				promotedMap.set(k, e);
			} else {
				collidingClasses.set(e.clsName, true);
			}
		}

		// Preserve receiver group order from source declarations.
		var groupOrder:Array<String> = [];
		var groupOnType = new Map<String, TType<DartTyExt>>();
		var groupExtName = new Map<String, String>();
		var groupMethods = new Map<String, Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>>();

		var out:Array<TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>> = [];
		for (d in decls) {
			switch (d) {
				case DClass(s):
					var keptMethods:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>> = [];
					var movedAny = false;
					for (m in s.staticMethods) {
						var k = s.name + "::" + m.name;
						var pe = promotedMap.get(k);
						if (pe != null && m.params.length >= 1) {
							movedAny = true;
							var gKey = pe.receiverKey;
							if (!groupMethods.exists(gKey)) {
								groupOrder.push(gKey);
								var receiverMod:Null<String> = null;
								if (view != null) {
									var re = view.getType(pe.receiverKey);
									if (re != null) {
										receiverMod = re.moduleName;
									} else if (pe.receiverKey.indexOf(".") >= 0) {
										if (view.getModule(pe.receiverKey) != null) {
											receiverMod = pe.receiverKey;
										} else {
											var parentMod = brbr.pipeline.SymbolOwnershipTable.moduleOf(pe.receiverKey);
											if (parentMod != "" && view.getModule(parentMod) != null) {
												receiverMod = parentMod;
											}
										}
									}
								}
								var onTy = m.params[0].ty;
								if (receiverMod != null && receiverMod != "" && receiverMod != mod.name) {
									var rPrefix = brbr.targets.dart.DartImports.activePrefixOfReadOnly(receiverMod);
									if (rPrefix != "") {
										onTy = switch (onTy) {
											case TTyNamed(mName, nm, targs) if (nm.indexOf(".") < 0):
												TTyNamed(mName, rPrefix + "." + nm, targs);
											case _:
												onTy;
										};
									}
								}
								groupOnType.set(gKey, onTy);
								var modShort = shortName(mod.name);
								groupExtName.set(gKey, modShort + pe.receiverShort + "Extension");
								groupMethods.set(gKey, []);
							}
							var firstParam = m.params[0].name;
							var restParams = m.params.slice(1);
							var nextBody = m.body == null ? null : replaceIdentStmts(m.body, firstParam, "this");
							groupMethods.get(gKey).push({
								name: m.name,
								visibility: m.visibility,
								typeParams: m.typeParams,
								params: restParams,
								retType: m.retType,
								body: nextBody,
								isStatic: false,
								isAsync: m.isAsync,
								isOverride: false,
								span: m.span
							});
						} else {
							keptMethods.push(m);
						}
					}
					var isEmptyHolder = movedAny
						&& s.ctor == null
						&& s.fields.length == 0
						&& s.methods.length == 0
						&& s.statics.length == 0
						&& keptMethods.length == 0;
					if (!isEmptyHolder) {
						var isFinalClass = s.isFinal || collidingClasses.exists(s.name);
						out.push(DClass({
							fullName: s.fullName,
							name: s.name,
							visibility: s.visibility,
							isValueType: s.isValueType,
							isDataClass: s.isDataClass,
							isFinal: isFinalClass,
							typeParams: s.typeParams,
							superType: s.superType,
							interfaces: s.interfaces,
							ctor: s.ctor,
							fields: s.fields,
							methods: s.methods,
							statics: s.statics,
							staticMethods: keptMethods,
							span: s.span
						}));
					}
				case _:
					out.push(d);
			}
		}

		for (gKey in groupOrder) {
			var methods = groupMethods.get(gKey);
			var onType = groupOnType.get(gKey);
			var extName = groupExtName.get(gKey);
			if (methods != null && methods.length > 0 && onType != null && extName != null) {
				out.push(DExt(DDExtensionDecl(extName, onType, methods)));
			}
		}
		return out;
	}

	static function corePatternBinds(p:TPattern<DartStmtExt, DartExprExt, DartTyExt>, name:String):Bool {
		return switch (p) {
			case PWildcard | PLit(_): false;
			case PBind(n, _): n == name;
			case PEnum(_, _, args):
				for (a in args) if (corePatternBinds(a, name)) return true;
				false;
			case PRecord(fields):
				for (f in fields) if (corePatternBinds(f.pattern, name)) return true;
				false;
			case POr(pats):
				for (sub in pats) if (corePatternBinds(sub, name)) return true;
				false;
		};
	}

	static function dartPatternBinds(p:TDartPattern, name:String):Bool {
		return switch (p) {
			case DPWildcard | DPLit(_): false;
			case DPBind(n, _): n == name;
			case DPObject(_, _, fields):
				for (f in fields) if (dartPatternBinds(f.pattern, name)) return true;
				false;
			case DPOr(pats):
				for (sub in pats) if (dartPatternBinds(sub, name)) return true;
				false;
		};
	}

	static function replaceIdentStmts(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>,
		from:String,
		to:String
	):Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> {
		var out:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>> = [];
		var shadowed = false;
		for (s in stmts) {
			if (shadowed) {
				out.push(s);
				continue;
			}
			out.push(switch (s) {
				case SLocal(n, ty, mut, init, sp):
					var next = SLocal(n, ty, mut, init == null ? null : replaceIdentExpr(init, from, to), sp);
					if (n == from) shadowed = true;
					next;
				case SAssign(t, op, v, sp):
					SAssign(replaceIdentExpr(t, from, to), op, replaceIdentExpr(v, from, to), sp);
				case SExpr(e, sp):
					SExpr(replaceIdentExpr(e, from, to), sp);
				case SIf(c, tb, eb, sp):
					SIf(
						replaceIdentExpr(c, from, to),
						replaceIdentStmts(tb, from, to),
						eb == null ? null : replaceIdentStmts(eb, from, to),
						sp
					);
				case SWhile(c, b, sp):
					SWhile(replaceIdentExpr(c, from, to), replaceIdentStmts(b, from, to), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(replaceIdentStmts(b, from, to), replaceIdentExpr(c, from, to), sp);
				case SForIter(it, iter, b, sp):
					SForIter(it, replaceIdentExpr(iter, from, to), it == from ? b : replaceIdentStmts(b, from, to), sp);
				case SForRange(it, st, en, inc, b, sp):
					SForRange(it, replaceIdentExpr(st, from, to), replaceIdentExpr(en, from, to), inc, it == from ? b : replaceIdentStmts(b, from, to), sp);
				case SSwitch(subj, arms, defB, sp):
					var nextArms = [for (a in arms)
						corePatternBinds(a.pattern, from)
							? a
							: {
								pattern: a.pattern,
								guard: a.guard == null ? null : replaceIdentExpr(a.guard, from, to),
								body: replaceIdentStmts(a.body, from, to)
							}
					];
					SSwitch(replaceIdentExpr(subj, from, to), nextArms, defB == null ? null : replaceIdentStmts(defB, from, to), sp);
				case STryCatch(tb, en, cty, cb, fb, sp):
					STryCatch(
						replaceIdentStmts(tb, from, to),
						en,
						cty,
						en == from ? cb : replaceIdentStmts(cb, from, to),
						fb == null ? null : replaceIdentStmts(fb, from, to),
						sp
					);
				case SReturn(v, sp):
					SReturn(v == null ? null : replaceIdentExpr(v, from, to), sp);
				case SThrow(v, sp):
					SThrow(replaceIdentExpr(v, from, to), sp);
				case SBlock(inner, sp):
					SBlock(replaceIdentStmts(inner, from, to), sp);
				case SExt(ext):
					switch (ext) {
						case DSLateVar(n, ty, init):
							var next = SExt(DSLateVar(n, ty, init == null ? null : replaceIdentExpr(init, from, to)));
							if (n == from) shadowed = true;
							next;
						case DSSwitchPattern(subj, arms, defB):
							var nextArms = [for (a in arms)
								dartPatternBinds(a.pattern, from)
									? a
									: {
										pattern: a.pattern,
										guard: a.guard == null ? null : replaceIdentExpr(a.guard, from, to),
										body: replaceIdentStmts(a.body, from, to)
									}
							];
							SExt(DSSwitchPattern(
								replaceIdentExpr(subj, from, to),
								nextArms,
								defB == null ? null : replaceIdentStmts(defB, from, to)
							));
					}
				case SBreak(_) | SContinue(_) | SComment(_):
					s;
			});
		}
		return out;
	}

	static function replaceIdentExpr(
		expr:TExpr<DartStmtExt, DartExprExt, DartTyExt>,
		from:String,
		to:String
	):TExpr<DartStmtExt, DartExprExt, DartTyExt> {
		return switch (expr.kind) {
			case EIdent(n) if (n == from):
				CoreAst.mkExpr(EIdent(to), expr.ty, expr.span);
			case EField(r, n):
				CoreAst.mkExpr(EField(replaceIdentExpr(r, from, to), n), expr.ty, expr.span);
			case EIndex(r, i):
				CoreAst.mkExpr(EIndex(replaceIdentExpr(r, from, to), replaceIdentExpr(i, from, to)), expr.ty, expr.span);
			case EBinary(op, l, r):
				CoreAst.mkExpr(EBinary(op, replaceIdentExpr(l, from, to), replaceIdentExpr(r, from, to)), expr.ty, expr.span);
			case EUnary(op, inner):
				CoreAst.mkExpr(EUnary(op, replaceIdentExpr(inner, from, to)), expr.ty, expr.span);
			case ECall(t, args):
				var nextT = switch (t) {
					case TCTMethod(r, n): TCTMethod(replaceIdentExpr(r, from, to), n);
					case TCTClosure(c): TCTClosure(replaceIdentExpr(c, from, to));
					case _: t;
				};
				CoreAst.mkExpr(ECall(nextT, [for (a in args) replaceIdentExpr(a, from, to)]), expr.ty, expr.span);
			case ECond(c, t, e):
				CoreAst.mkExpr(ECond(replaceIdentExpr(c, from, to), replaceIdentExpr(t, from, to), replaceIdentExpr(e, from, to)), expr.ty, expr.span);
			case ECast(inner, ty, k):
				CoreAst.mkExpr(ECast(replaceIdentExpr(inner, from, to), ty, k), expr.ty, expr.span);
			case EArrayLit(els):
				CoreAst.mkExpr(EArrayLit([for (el in els) replaceIdentExpr(el, from, to)]), expr.ty, expr.span);
			case ETupleLit(els):
				CoreAst.mkExpr(ETupleLit([for (el in els) replaceIdentExpr(el, from, to)]), expr.ty, expr.span);
			case ERecordLit(tn, fs):
				CoreAst.mkExpr(ERecordLit(tn, [for (f in fs) {name: f.name, value: replaceIdentExpr(f.value, from, to)}]), expr.ty, expr.span);
			case ELambda(ps, rt, body):
				var shadows = false;
				for (p in ps) if (p.name == from) shadows = true;
				if (shadows) {
					expr;
				} else {
					var nb = switch (body) {
						case TLBExpr(e): TLBExpr(replaceIdentExpr(e, from, to));
						case TLBBlock(ss): TLBBlock(replaceIdentStmts(ss, from, to));
					};
					CoreAst.mkExpr(ELambda(ps, rt, nb), expr.ty, expr.span);
				}
			case EBlockExpr(ss, tail):
				var tailShadowed = false;
				for (s in ss) {
					switch (s) {
						case SLocal(n, _, _, _, _) if (n == from): tailShadowed = true;
						case SExt(DSLateVar(n, _, _)) if (n == from): tailShadowed = true;
						case _:
					}
				}
				CoreAst.mkExpr(
					EBlockExpr(
						replaceIdentStmts(ss, from, to),
						tail == null ? null : (tailShadowed ? tail : replaceIdentExpr(tail, from, to))
					),
					expr.ty,
					expr.span
				);
			case EExt(ext):
				var nextExt = switch (ext) {
					case DENullAssert(inner): DENullAssert(replaceIdentExpr(inner, from, to));
					case DEIsCheck(inner, ty, neg): DEIsCheck(replaceIdentExpr(inner, from, to), ty, neg);
					case DEIfNull(l, r): DEIfNull(replaceIdentExpr(l, from, to), replaceIdentExpr(r, from, to));
					case DEIntDiv(l, r): DEIntDiv(replaceIdentExpr(l, from, to), replaceIdentExpr(r, from, to));
					case DEConditionalAccess(r, n): DEConditionalAccess(replaceIdentExpr(r, from, to), n);
					case DECascade(recv, ops): DECascade(replaceIdentExpr(recv, from, to), [for (o in ops) replaceIdentExpr(o, from, to)]);
					case DEPrefixedRef(_, _): ext;
					case DEConstLit(inner): DEConstLit(replaceIdentExpr(inner, from, to));
					case DESwitchExpr(subj, arms):
						DESwitchExpr(
							replaceIdentExpr(subj, from, to),
							[for (a in arms) dartPatternBinds(a.pattern, from) ? a : {pattern: a.pattern, value: replaceIdentExpr(a.value, from, to)}]
						);
				};
				CoreAst.mkExpr(EExt(nextExt), expr.ty, expr.span);
			case ELit(_) | EIdent(_) | EQualifiedIdent(_, _):
				expr;
		};
	}
}

package beep;

import std.HashMap;
import bir.analysis.OwnershipSummary;
import bir.analysis.OwnershipSummary.OwnershipSummaryHooks;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrField;
import bir.IrModule.IrSymtab;
import bir.IrTypes.IrType;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;

/**
 * Send/Sync classification for `@host class` declarations (WU-16).
 * - Pure read-only (`&self` only, all fields `Sendable` / `@pureHost`) -> `Send + Sync`.
 * - Mutable (`mut self` / `inout self` / `@writes` or mutable/non-Sendable fields) -> `!Send + !Sync`.
 */
enum HostSendSyncKind {
	HSSPureSendSync;
	HSSMutableNonSend;
}

typedef HostClassSummary = {
	moduleName:String,
	name:String,
	sendSync:HostSendSyncKind,
	reason:String
}

typedef RecordOwnershipInfo = {
	moduleName:String,
	name:String,
	containsCowContainer:Bool,
	containsL3Handle:Bool,
	isSendSync:Bool
}

typedef LocalOwnershipInfo = {
	fnKey:String,
	localName:String,
	containsCowContainer:Bool,
	nonEscapingMut:Bool,
	isMutContainer:Bool,
	escapes:Bool
}

typedef OwnershipReport = {
	hostClasses:HashMap<String, HostClassSummary>,
	hostClassOrder:Array<String>,
	records:HashMap<String, RecordOwnershipInfo>,
	recordOrder:Array<String>,
	locals:Array<LocalOwnershipInfo>
}

typedef LocalBindInfo = {
	name:String,
	ty:Null<TypeExpr>,
	resolvedTy:Null<BeepType>,
	isClosure:Bool,
	closureTarget:Null<String>,
	closureDeps:Array<String>,
	aliasOf:Null<String>,
	isMutContainer:Bool,
	isL3Handle:Bool,
	span:Span
}

typedef FnScopeFrame = {
	bindings:HashMap<String, LocalBindInfo>,
	names:Array<String>,
	isClosure:Bool
}

typedef EscapeState = {
	varNames:Array<String>,
	escaped:HashMap<String, Bool>,
	aliasEdges:HashMap<String, Array<String>>,
	recordedLocals:HashMap<String, LocalBindInfo>
}

/**
 * Pure Beep ownership, L3-in-L2, closure-cycle, CoW container, and `@host class`
 * `Send + Sync` checker (WU-16).
 *
 * Delegates CoW container classification directly to `bir.analysis.OwnershipSummary`
 * via a thin adapter without importing `beep.Vm`, `beep.BbcWriter`, `beep.VmExec`,
 * or `beep.TypeVm`.
 */
class TyperOwnership {
	static inline var MAX_DEPTH:Int = 24;

	static function makeErr(kind:BeepTypeErrorKind, message:String, span:Span):BeepTypeError {
		return {
			kind: kind,
			message: message,
			span: span
		};
	}

	static function hasAttr(attrs:Array<Attr>, name:String):Bool {
		var i = 0;
		while (i < attrs.length) {
			if (attrs[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function createOwnershipSummaryAdapter():OwnershipSummary {
		var hooks:OwnershipSummaryHooks = {
			isMutableRefParamType: function(_:IrType):Bool { return false; },
			isStructRefCandidateType: function(_:IrType):Bool { return false; },
			isNullArrayParamType: function(_:IrType):Bool { return false; },
			usesHandleIdentity: function(_:IrClassDecl):Bool { return false; },
			isVirtualOrInterfaceMethod: function(_:IrClassDecl, _:IrField, _:Bool):Bool { return false; },
			isMutatingTraitMethod: function(_:String):Bool { return false; },
			isExternField: function(_:IrField):Bool { return false; },
			interfaceMethodKey: function(ifaceMod:String, clsName:String, fieldName:String):String {
				return ifaceMod + "." + clsName + "::" + fieldName;
			}
		};
		return new OwnershipSummary(new IrSymtab([], []), hooks);
	}

	static function isCowContainerName(name:String):Bool {
		if (name == "String") {
			return true;
		}
		var summary = createOwnershipSummaryAdapter();
		return summary.containsCowContainer(TClass(name, []));
	}

	static function isMutContainerName(name:String):Bool {
		return name == "MutArray" || name == "MutMap";
	}

	static function isL2ContainerName(name:String):Bool {
		return name == "Array"
			|| name == "Map"
			|| name == "Set"
			|| name == "MutArray"
			|| name == "MutMap";
	}

	static function isSafeMutContainerMethod(name:String):Bool {
		return name == "freeze"
			|| name == "len"
			|| name == "isEmpty"
			|| name == "get"
			|| name == "contains"
			|| name == "keys"
			|| name == "values"
			|| name == "push"
			|| name == "pop"
			|| name == "set"
			|| name == "insert"
			|| name == "remove"
			|| name == "clear"
			|| name == "extend"
			|| name == "clone"
			|| name == "first"
			|| name == "last";
	}

	static function isMutContainerInsertMethod(name:String):Bool {
		return name == "push" || name == "set" || name == "insert" || name == "extend";
	}

	static function baseTypeNameOfPath(path:Array<String>):String {
		if (path.length == 0) return "";
		return path[path.length - 1];
	}

	static function hasTypeSymbol(key:String, symbols:SymbolTable):Bool {
		return lookupTypeDecl(key, symbols) != null;
	}

	static function typeExprKey(modName:String, path:Array<String>, symbols:SymbolTable):String {
		if (path.length == 1) {
			var localKey = modName + "." + path[0];
			if (hasTypeSymbol(localKey, symbols)) {
				return localKey;
			}
			var mod = symbols.modules.get(modName);
			if (mod != null) {
				var imported = mod.importedSymbols.get(path[0]);
				if (imported != null) {
					return imported.moduleName + "." + imported.name;
				}
			}
			return localKey;
		}
		var joined = path.join(".");
		if (hasTypeSymbol(joined, symbols)) {
			return joined;
		}
		var lastDot = path.length - 1;
		var modPath = path.slice(0, lastDot).join(".");
		var symName = path[lastDot];
		var mod2 = symbols.modules.get(modName);
		if (mod2 != null) {
			var ns = mod2.importAliases.get(modPath);
			if (ns != null) {
				var nsKey = ns + "." + symName;
				if (hasTypeSymbol(nsKey, symbols)) {
					return nsKey;
				}
			}
		}
		return joined;
	}

	static function lookupHostClassKey(modName:String, path:Array<String>, report:OwnershipReport, symbols:SymbolTable):Null<String> {
		var key = typeExprKey(modName, path, symbols);
		if (report.hostClasses.exists(key)) {
			return key;
		}
		var shortName = baseTypeNameOfPath(path);
		var i = 0;
		while (i < report.hostClassOrder.length) {
			var hk = report.hostClassOrder[i];
			var hs = report.hostClasses.get(hk);
			if (hs != null && hs.name == shortName && hs.moduleName == modName) {
				return hk;
			}
			i = i + 1;
		}
		return null;
	}

	static function moduleNameOfKey(key:String, fallback:String):String {
		var dotIdx = key.lastIndexOf(".");
		if (dotIdx <= 0) return fallback;
		return key.substr(0, dotIdx);
	}

	static function lookupTypeDecl(key:String, symbols:SymbolTable):Null<TopDecl> {
		var dotIdx = key.lastIndexOf(".");
		if (dotIdx <= 0 || dotIdx >= key.length - 1) return null;
		var modName = key.substr(0, dotIdx);
		var symName = key.substr(dotIdx + 1);
		var mod = symbols.modules.get(modName);
		if (mod == null) return null;
		var sym = mod.symbols.get(symName);
		if (sym == null) return null;
		return sym.decl;
	}

	static function collectHostClassDecls(mod:ModuleDecl, modName:String, out:Array<{ moduleName:String, decl:HostClassDecl }>):Void {
		var i = 0;
		while (i < mod.decls.length) {
			switch (mod.decls[i]) {
				case DHostClass(hc):
					out.push({ moduleName: modName, decl: hc });
				case DExtern(ext):
					switch (ext.inner) {
						case DHostClass(hc):
							out.push({ moduleName: modName, decl: hc });
						default:
					}
				default:
			}
			i = i + 1;
		}
	}

	static function methodMutatesHostSelf(fn:FnDecl):Bool {
		if (fn.effect == EWrites || hasAttr(fn.attrs, "mut")) {
			return true;
		}
		var i = 0;
		while (i < fn.params.length) {
			var p = fn.params[i];
			if ((p.isSelf || p.name == "self") && (p.isMut || p.isInout)) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function fieldMarkedMutable(f:FieldDecl):Bool {
		if (hasAttr(f.attrs, "mut") || hasAttr(f.attrs, "var")) {
			return true;
		}
		return false;
	}

	static function typeExprContainsNonSendable(
		ty:TypeExpr,
		modName:String,
		symbols:SymbolTable,
		report:OwnershipReport,
		visiting:HashMap<String, Bool>,
		depth:Int
	):Null<String> {
		if (depth > MAX_DEPTH) return null;
		switch (ty) {
			case TyNamed(path, args, _):
				var base = baseTypeNameOfPath(path);
				if (isMutContainerName(base)) {
					return base;
				}
				var hk = lookupHostClassKey(modName, path, report, symbols);
				if (hk != null) {
					var hs = report.hostClasses.get(hk);
					if (hs != null && hs.sendSync == HSSMutableNonSend) {
						return hs.name;
					}
				}
				var ai = 0;
				while (ai < args.length) {
					var badArg = typeExprContainsNonSendable(args[ai], modName, symbols, report, visiting, depth + 1);
					if (badArg != null) return badArg;
					ai = ai + 1;
				}
				var key = typeExprKey(modName, path, symbols);
				if (!visiting.exists(key)) {
					var decl = lookupTypeDecl(key, symbols);
					if (decl != null) {
						visiting.set(key, true);
						var declModName = moduleNameOfKey(key, modName);
						var res:Null<String> = null;
						switch (decl) {
							case DRecord(r):
								var fi = 0;
								while (fi < r.fields.length && res == null) {
									res = typeExprContainsNonSendable(r.fields[fi].ty, declModName, symbols, report, visiting, depth + 1);
									fi = fi + 1;
								}
							case DEnum(e):
								var vi = 0;
								while (vi < e.variants.length && res == null) {
									switch (e.variants[vi].payload) {
										case PVUnit:
										case PVTuple(ts):
											var ti = 0;
											while (ti < ts.length && res == null) {
												res = typeExprContainsNonSendable(ts[ti], declModName, symbols, report, visiting, depth + 1);
												ti = ti + 1;
											}
										case PVNamed(fs):
											var nfi = 0;
											while (nfi < fs.length && res == null) {
												res = typeExprContainsNonSendable(fs[nfi].ty, declModName, symbols, report, visiting, depth + 1);
												nfi = nfi + 1;
											}
									}
									vi = vi + 1;
								}
							case DTypeAlias(ta):
								res = typeExprContainsNonSendable(ta.target, declModName, symbols, report, visiting, depth + 1);
							default:
						}
						if (res != null) return res;
					}
				}
				return null;
			case TyTuple(items, _):
				var i = 0;
				while (i < items.length) {
					var bad = typeExprContainsNonSendable(items[i], modName, symbols, report, visiting, depth + 1);
					if (bad != null) return bad;
					i = i + 1;
				}
				return null;
			case TyRecord(fields, _):
				var i = 0;
				while (i < fields.length) {
					var bad = typeExprContainsNonSendable(fields[i].ty, modName, symbols, report, visiting, depth + 1);
					if (bad != null) return bad;
					i = i + 1;
				}
				return null;
			case TyUnion(l, r, _):
				var bl = typeExprContainsNonSendable(l, modName, symbols, report, visiting, depth + 1);
				if (bl != null) return bl;
				return typeExprContainsNonSendable(r, modName, symbols, report, visiting, depth + 1);
			case TyInout(inner, _):
				return typeExprContainsNonSendable(inner, modName, symbols, report, visiting, depth + 1);
			default:
				return null;
		}
	}

	static function classifyAllHostClasses(symbols:SymbolTable, report:OwnershipReport):Void {
		var hostDecls:Array<{ moduleName:String, decl:HostClassDecl }> = [];
		var mi = 0;
		while (mi < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[mi];
			var mod = symbols.modules.get(modName);
			if (mod != null) {
				collectHostClassDecls(mod.ast, modName, hostDecls);
			}
			mi = mi + 1;
		}

		// Pass 1: classify direct mutability from methods and field attributes.
		var i = 0;
		while (i < hostDecls.length) {
			var entry = hostDecls[i];
			var hc = entry.decl;
			var key = entry.moduleName + "." + hc.name;
			var reason = "";
			var isMut = false;
			var isPureAttr = hasAttr(hc.attrs, "pureHost");

			var mIdx = 0;
			while (mIdx < hc.methods.length) {
				if (methodMutatesHostSelf(hc.methods[mIdx])) {
					isMut = true;
					reason = "mutating method " + hc.methods[mIdx].name;
					break;
				}
				mIdx = mIdx + 1;
			}
			if (!isMut) {
				var fIdx = 0;
				while (fIdx < hc.fields.length) {
					var f = hc.fields[fIdx];
					if (fieldMarkedMutable(f)) {
						isMut = true;
						reason = "mutable field " + f.name;
						break;
					}
					fIdx = fIdx + 1;
				}
			}
			if (isMut && isPureAttr) {
				reason = reason + " (overrides @pureHost)";
			}
			report.hostClasses.set(key, {
				moduleName: entry.moduleName,
				name: hc.name,
				sendSync: isMut ? HSSMutableNonSend : HSSPureSendSync,
				reason: isMut ? reason : (isPureAttr ? "@pureHost read-only" : "read-only &self and Sendable fields")
			});
			report.hostClassOrder.push(key);
			i = i + 1;
		}

		// Pass 2: fixed-point propagation for fields referencing mutable containers or non-Sendable types.
		var changed = true;
		var iter = 0;
		while (changed && iter < 16) {
			changed = false;
			iter = iter + 1;
			var hi = 0;
			while (hi < hostDecls.length) {
				var entry = hostDecls[hi];
				var hc = entry.decl;
				var key = entry.moduleName + "." + hc.name;
				var hs = report.hostClasses.get(key);
				if (hs != null && hs.sendSync == HSSPureSendSync) {
					var fi = 0;
					while (fi < hc.fields.length) {
						var f = hc.fields[fi];
						if (!hasAttr(f.attrs, "pureHost")) {
							var visiting = new HashMap<String, Bool>();
							visiting.set(key, true);
							var bad = typeExprContainsNonSendable(f.ty, entry.moduleName, symbols, report, visiting, 0);
							if (bad != null) {
								hs.sendSync = HSSMutableNonSend;
								hs.reason = "non-Sendable field " + f.name + " (" + bad + ")";
								changed = true;
								break;
							}
						}
						fi = fi + 1;
					}
				}
				hi = hi + 1;
			}
		}
	}

	/**
	 * Returns true if a BeepType recursively contains a CoW container
	 * (`Array`, `Map`, `Set`, `String`, `Bytes`, `MutArray`, `MutMap`).
	 */
	public static function typeContainsCowContainer(
		ty:BeepType,
		program:TypedProgram,
		visiting:HashMap<String, Bool>,
		depth:Int = 0
	):Bool {
		if (depth > MAX_DEPTH) return false;
		switch (ty) {
			case BTString | BTBytes:
				return true;
			case BTNamed(modName, name, args):
				if (isCowContainerName(name)) {
					return true;
				}
				var ai = 0;
				while (ai < args.length) {
					if (typeContainsCowContainer(args[ai], program, visiting, depth + 1)) {
						return true;
					}
					ai = ai + 1;
				}
				var key = modName + "." + name;
				if (!visiting.exists(key)) {
					var tm = program.modules.get(modName);
					if (tm != null) {
						var ts = tm.typeSchemes.get(name);
						if (ts != null) {
							visiting.set(key, true);
							if (ts.isAlias && ts.aliasTarget != null) {
								if (typeContainsCowContainer(ts.aliasTarget, program, visiting, depth + 1)) {
									return true;
								}
							}
							var fi = 0;
							while (fi < ts.fields.length) {
								if (typeContainsCowContainer(ts.fields[fi].ty, program, visiting, depth + 1)) {
									return true;
								}
								fi = fi + 1;
							}
							var vi = 0;
							while (vi < ts.variants.length) {
								switch (ts.variants[vi].payload) {
									case BVPUnit:
									case BVPTuple(types):
										var ti = 0;
										while (ti < types.length) {
											if (typeContainsCowContainer(types[ti], program, visiting, depth + 1)) {
												return true;
											}
											ti = ti + 1;
										}
									case BVPNamed(fields):
										var nfi = 0;
										while (nfi < fields.length) {
											if (typeContainsCowContainer(fields[nfi].ty, program, visiting, depth + 1)) {
												return true;
											}
											nfi = nfi + 1;
										}
								}
								vi = vi + 1;
							}
						}
					}
				}
				return false;
			case BTTuple(items):
				var i = 0;
				while (i < items.length) {
					if (typeContainsCowContainer(items[i], program, visiting, depth + 1)) {
						return true;
					}
					i = i + 1;
				}
				return false;
			case BTRecord(fields):
				var i = 0;
				while (i < fields.length) {
					if (typeContainsCowContainer(fields[i].ty, program, visiting, depth + 1)) {
						return true;
					}
					i = i + 1;
				}
				return false;
			case BTInout(inner):
				return typeContainsCowContainer(inner, program, visiting, depth + 1);
			case BTUnion(members):
				var i = 0;
				while (i < members.length) {
					if (typeContainsCowContainer(members[i], program, visiting, depth + 1)) {
						return true;
					}
					i = i + 1;
				}
				return false;
			default:
				return false;
		}
	}

	static function typeExprContainsCowContainer(
		ty:TypeExpr,
		modName:String,
		symbols:SymbolTable,
		visiting:HashMap<String, Bool>,
		depth:Int
	):Bool {
		if (depth > MAX_DEPTH) return false;
		switch (ty) {
			case TyNamed(path, args, _):
				var base = baseTypeNameOfPath(path);
				if (isCowContainerName(base)) return true;
				var ai = 0;
				while (ai < args.length) {
					if (typeExprContainsCowContainer(args[ai], modName, symbols, visiting, depth + 1)) {
						return true;
					}
					ai = ai + 1;
				}
				var key = typeExprKey(modName, path, symbols);
				if (!visiting.exists(key)) {
					var decl = lookupTypeDecl(key, symbols);
					if (decl != null) {
						visiting.set(key, true);
						var declModName = moduleNameOfKey(key, modName);
						switch (decl) {
							case DRecord(r):
								var fi = 0;
								while (fi < r.fields.length) {
									if (typeExprContainsCowContainer(r.fields[fi].ty, declModName, symbols, visiting, depth + 1)) {
										return true;
									}
									fi = fi + 1;
								}
							case DEnum(e):
								var vi = 0;
								while (vi < e.variants.length) {
									switch (e.variants[vi].payload) {
										case PVUnit:
										case PVTuple(ts):
											var ti = 0;
											while (ti < ts.length) {
												if (typeExprContainsCowContainer(ts[ti], declModName, symbols, visiting, depth + 1)) {
													return true;
												}
												ti = ti + 1;
											}
										case PVNamed(fs):
											var nfi = 0;
											while (nfi < fs.length) {
												if (typeExprContainsCowContainer(fs[nfi].ty, declModName, symbols, visiting, depth + 1)) {
													return true;
												}
												nfi = nfi + 1;
											}
									}
									vi = vi + 1;
								}
							case DTypeAlias(ta):
								return typeExprContainsCowContainer(ta.target, declModName, symbols, visiting, depth + 1);
							default:
						}
					}
				}
				return false;
			case TyTuple(items, _):
				var i = 0;
				while (i < items.length) {
					if (typeExprContainsCowContainer(items[i], modName, symbols, visiting, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case TyRecord(fields, _):
				var i = 0;
				while (i < fields.length) {
					if (typeExprContainsCowContainer(fields[i].ty, modName, symbols, visiting, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case TyUnion(l, r, _):
				return typeExprContainsCowContainer(l, modName, symbols, visiting, depth + 1)
					|| typeExprContainsCowContainer(r, modName, symbols, visiting, depth + 1);
			case TyInout(inner, _):
				return typeExprContainsCowContainer(inner, modName, symbols, visiting, depth + 1);
			default:
				return false;
		}
	}

	static function typeExprContainsL3(
		ty:TypeExpr,
		modName:String,
		symbols:SymbolTable,
		report:OwnershipReport,
		visiting:HashMap<String, Bool>,
		depth:Int
	):Null<String> {
		if (depth > MAX_DEPTH) return null;
		switch (ty) {
			case TyNamed(path, args, _):
				var hk = lookupHostClassKey(modName, path, report, symbols);
				if (hk != null) {
					var hs = report.hostClasses.get(hk);
					if (hs != null && hs.sendSync == HSSMutableNonSend) {
						return hs.name;
					}
				}
				var ai = 0;
				while (ai < args.length) {
					var badArg = typeExprContainsL3(args[ai], modName, symbols, report, visiting, depth + 1);
					if (badArg != null) return badArg;
					ai = ai + 1;
				}
				var key = typeExprKey(modName, path, symbols);
				if (!visiting.exists(key)) {
					var decl = lookupTypeDecl(key, symbols);
					if (decl != null) {
						visiting.set(key, true);
						var declModName = moduleNameOfKey(key, modName);
						switch (decl) {
							case DRecord(r):
								var fi = 0;
								while (fi < r.fields.length) {
									var bad = typeExprContainsL3(r.fields[fi].ty, declModName, symbols, report, visiting, depth + 1);
									if (bad != null) return bad;
									fi = fi + 1;
								}
							case DEnum(e):
								var vi = 0;
								while (vi < e.variants.length) {
									switch (e.variants[vi].payload) {
										case PVUnit:
										case PVTuple(ts):
											var ti = 0;
											while (ti < ts.length) {
												var bad = typeExprContainsL3(ts[ti], declModName, symbols, report, visiting, depth + 1);
												if (bad != null) return bad;
												ti = ti + 1;
											}
										case PVNamed(fs):
											var nfi = 0;
											while (nfi < fs.length) {
												var bad = typeExprContainsL3(fs[nfi].ty, declModName, symbols, report, visiting, depth + 1);
												if (bad != null) return bad;
												nfi = nfi + 1;
											}
									}
									vi = vi + 1;
								}
							case DTypeAlias(ta):
								return typeExprContainsL3(ta.target, declModName, symbols, report, visiting, depth + 1);
							default:
						}
					}
				}
				return null;
			case TyTuple(items, _):
				var i = 0;
				while (i < items.length) {
					var bad = typeExprContainsL3(items[i], modName, symbols, report, visiting, depth + 1);
					if (bad != null) return bad;
					i = i + 1;
				}
				return null;
			case TyRecord(fields, _):
				var i = 0;
				while (i < fields.length) {
					var bad = typeExprContainsL3(fields[i].ty, modName, symbols, report, visiting, depth + 1);
					if (bad != null) return bad;
					i = i + 1;
				}
				return null;
			case TyUnion(l, r, _):
				var bl = typeExprContainsL3(l, modName, symbols, report, visiting, depth + 1);
				if (bl != null) return bl;
				return typeExprContainsL3(r, modName, symbols, report, visiting, depth + 1);
			case TyInout(inner, _):
				return typeExprContainsL3(inner, modName, symbols, report, visiting, depth + 1);
			default:
				return null;
		}
	}

	static function checkL3InL2TypeExpr(
		ty:TypeExpr,
		modName:String,
		symbols:SymbolTable,
		report:OwnershipReport,
		errors:Array<BeepTypeError>,
		contextLabel:String,
		span:Span
	):Void {
		checkL3InL2TypeExprImpl(ty, modName, symbols, report, errors, contextLabel, span, new HashMap<String, Bool>());
	}

	static function checkL3InL2TypeExprImpl(
		ty:TypeExpr,
		modName:String,
		symbols:SymbolTable,
		report:OwnershipReport,
		errors:Array<BeepTypeError>,
		contextLabel:String,
		span:Span,
		visiting:HashMap<String, Bool>
	):Void {
		switch (ty) {
			case TyNamed(path, args, _):
				var base = baseTypeNameOfPath(path);
				if (isL2ContainerName(base)) {
					var ai = 0;
					while (ai < args.length) {
						var bad = typeExprContainsL3(args[ai], modName, symbols, report, new HashMap<String, Bool>(), 0);
						if (bad != null) {
							errors.push(makeErr(
								TEL3InL2,
								"cannot store mutable L3 handle '" + bad + "' inside L2 container '" + base + "' (" + contextLabel + ")",
								span
							));
						}
						ai = ai + 1;
					}
				} else {
					var key = typeExprKey(modName, path, symbols);
					if (!visiting.exists(key)) {
						var decl = lookupTypeDecl(key, symbols);
						switch (decl) {
							case DTypeAlias(ta):
								visiting.set(key, true);
								var declModName = moduleNameOfKey(key, modName);
								checkL3InL2TypeExprImpl(ta.target, declModName, symbols, report, errors, contextLabel, span, visiting);
							default:
						}
					}
					var ai2 = 0;
					while (ai2 < args.length) {
						checkL3InL2TypeExprImpl(args[ai2], modName, symbols, report, errors, contextLabel, span, visiting);
						ai2 = ai2 + 1;
					}
				}
			case TyTuple(items, _):
				var i = 0;
				while (i < items.length) {
					checkL3InL2TypeExprImpl(items[i], modName, symbols, report, errors, contextLabel, span, visiting);
					i = i + 1;
				}
			case TyRecord(fields, _):
				var i = 0;
				while (i < fields.length) {
					var bad = typeExprContainsL3(fields[i].ty, modName, symbols, report, new HashMap<String, Bool>(), 0);
					if (bad != null) {
						errors.push(makeErr(
							TEL3InL2,
							"cannot store mutable L3 handle '" + bad + "' inside inline record field '" + fields[i].name + "' (" + contextLabel + ")",
							fields[i].span
						));
					}
					i = i + 1;
				}
			case TyUnion(l, r, _):
				checkL3InL2TypeExprImpl(l, modName, symbols, report, errors, contextLabel, span, visiting);
				checkL3InL2TypeExprImpl(r, modName, symbols, report, errors, contextLabel, span, visiting);
			case TyInout(inner, _):
				checkL3InL2TypeExprImpl(inner, modName, symbols, report, errors, contextLabel, span, visiting);
			default:
		}
	}

	static function collectRecordAndEnumSummaries(
		symbols:SymbolTable,
		report:OwnershipReport,
		errors:Array<BeepTypeError>
	):Void {
		var mi = 0;
		while (mi < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[mi];
			var mod = symbols.modules.get(modName);
			if (mod == null) {
				mi = mi + 1;
				continue;
			}
			var di = 0;
			while (di < mod.ast.decls.length) {
				switch (mod.ast.decls[di]) {
					case DRecord(r):
						var key = modName + "." + r.name;
						var hasCow = false;
						var hasL3 = false;
						var hasNonSend = false;
						var fi = 0;
						while (fi < r.fields.length) {
							var f = r.fields[fi];
							if (!hasCow && typeExprContainsCowContainer(f.ty, modName, symbols, new HashMap<String, Bool>(), 0)) {
								hasCow = true;
							}
							var badL3 = typeExprContainsL3(f.ty, modName, symbols, report, new HashMap<String, Bool>(), 0);
							if (badL3 != null) {
								hasL3 = true;
								hasNonSend = true;
								errors.push(makeErr(
									TEL3InL2,
									"cannot store mutable L3 handle '" + badL3 + "' in L2 record '" + r.name + "." + f.name + "'",
									f.span
								));
							} else {
								checkL3InL2TypeExpr(f.ty, modName, symbols, report, errors, r.name + "." + f.name, f.span);
							}
							if (!hasNonSend && typeExprContainsNonSendable(f.ty, modName, symbols, report, new HashMap<String, Bool>(), 0) != null) {
								hasNonSend = true;
							}
							fi = fi + 1;
						}
						report.records.set(key, {
							moduleName: modName,
							name: r.name,
							containsCowContainer: hasCow,
							containsL3Handle: hasL3,
							isSendSync: !hasNonSend
						});
						report.recordOrder.push(key);
					case DEnum(e):
						var vi = 0;
						while (vi < e.variants.length) {
							var v = e.variants[vi];
							switch (v.payload) {
								case PVUnit:
								case PVTuple(ts):
									var ti = 0;
									while (ti < ts.length) {
										var badL3 = typeExprContainsL3(ts[ti], modName, symbols, report, new HashMap<String, Bool>(), 0);
										if (badL3 != null) {
											errors.push(makeErr(
												TEL3InL2,
												"cannot store mutable L3 handle '" + badL3 + "' in L2 enum variant '" + e.name + "." + v.name + "'",
												v.span
											));
										} else {
											checkL3InL2TypeExpr(ts[ti], modName, symbols, report, errors, e.name + "." + v.name, v.span);
										}
										ti = ti + 1;
									}
								case PVNamed(fs):
									var nfi = 0;
									while (nfi < fs.length) {
										var nf = fs[nfi];
										var badL3 = typeExprContainsL3(nf.ty, modName, symbols, report, new HashMap<String, Bool>(), 0);
										if (badL3 != null) {
											errors.push(makeErr(
												TEL3InL2,
												"cannot store mutable L3 handle '" + badL3 + "' in L2 enum variant '" + e.name + "." + v.name + "." + nf.name + "'",
												nf.span
											));
										} else {
											checkL3InL2TypeExpr(nf.ty, modName, symbols, report, errors, e.name + "." + v.name + "." + nf.name, nf.span);
										}
										nfi = nfi + 1;
									}
							}
							vi = vi + 1;
						}
					default:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
	}

	static function lookupBind(scopes:Array<FnScopeFrame>, name:String):Null<LocalBindInfo> {
		var i = scopes.length - 1;
		while (i >= 0) {
			var b = scopes[i].bindings.get(name);
			if (b != null) return b;
			i = i - 1;
		}
		return null;
	}

	static function pushBind(scopes:Array<FnScopeFrame>, b:LocalBindInfo):Void {
		if (scopes.length == 0) {
			scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
		}
		var top = scopes[scopes.length - 1];
		if (!top.bindings.exists(b.name)) {
			top.names.push(b.name);
		}
		top.bindings.set(b.name, b);
	}

	static function popScopeAndRecord(scopes:Array<FnScopeFrame>, esc:EscapeState):Void {
		if (scopes.length == 0) return;
		var popped = scopes.pop();
		if (popped != null) {
			var i = 0;
			while (i < popped.names.length) {
				var nm = popped.names[i];
				var b = popped.bindings.get(nm);
				if (b != null) {
					esc.recordedLocals.set(nm, b);
				}
				i = i + 1;
			}
		}
	}

	static function lookupTypeDeclByName(typeName:String, modName:String, symbols:SymbolTable):Null<TopDecl> {
		var direct = lookupTypeDecl(typeName, symbols);
		if (direct != null) return direct;
		var qual = lookupTypeDecl(modName + "." + typeName, symbols);
		if (qual != null) return qual;
		var mi = 0;
		while (mi < symbols.moduleOrder.length) {
			var mn = symbols.moduleOrder[mi];
			var found = lookupTypeDecl(mn + "." + typeName, symbols);
			if (found != null) return found;
			mi = mi + 1;
		}
		return null;
	}

	static function lookupFieldTypeExpr(ownerTy:TypeExpr, fieldName:String, modName:String, symbols:SymbolTable):Null<TypeExpr> {
		switch (ownerTy) {
			case TyNamed(path, _, _):
				var full = path.join(".");
				var decl = lookupTypeDeclByName(full, modName, symbols);
				if (decl == null && path.length > 0) {
					decl = lookupTypeDeclByName(path[path.length - 1], modName, symbols);
				}
				if (decl == null) return null;
				switch (decl) {
					case DRecord(r):
						var fi = 0;
						while (fi < r.fields.length) {
							if (r.fields[fi].name == fieldName) return r.fields[fi].ty;
							fi = fi + 1;
						}
					case DHostClass(hc):
						var fi = 0;
						while (fi < hc.fields.length) {
							if (hc.fields[fi].name == fieldName) return hc.fields[fi].ty;
							fi = fi + 1;
						}
					default:
				}
				return null;
			default:
				return null;
		}
	}

	static function inferExprTypeExpr(
		expr:Expr,
		scopes:Array<FnScopeFrame>,
		modName:String,
		symbols:SymbolTable,
		depth:Int = 0
	):Null<TypeExpr> {
		if (depth > MAX_DEPTH) return null;
		switch (expr) {
			case EIdent(name, _):
				var b = lookupBind(scopes, name);
				if (b != null) return b.ty;
				return null;
			case EField(obj, fieldName, _):
				var ownerTy = inferExprTypeExpr(obj, scopes, modName, symbols, depth + 1);
				if (ownerTy != null) {
					return lookupFieldTypeExpr(ownerTy, fieldName, modName, symbols);
				}
				return null;
			case EIndex(obj, _, _):
				var ownerTy = inferExprTypeExpr(obj, scopes, modName, symbols, depth + 1);
				if (ownerTy != null) {
					switch (ownerTy) {
						case TyNamed(_, args, _):
							if (args.length == 1) return args[0];
							if (args.length >= 2) return args[1];
						default:
					}
				}
				return null;
			default:
				return null;
		}
	}

	static function exprIsMutContainerReceiver(
		expr:Expr,
		scopes:Array<FnScopeFrame>,
		modName:String,
		symbols:SymbolTable,
		depth:Int = 0
	):Bool {
		if (depth > MAX_DEPTH) return false;
		switch (expr) {
			case EIdent(rname, _):
				var rb = lookupBind(scopes, rname);
				return rb != null && rb.isMutContainer;
			case EField(_, _, _) | EIndex(_, _, _):
				var resolvedTy = inferExprTypeExpr(expr, scopes, modName, symbols, depth + 1);
				if (resolvedTy != null && typeExprIsMutContainer(resolvedTy)) {
					return true;
				}
				return false;
			default:
				return false;
		}
	}

	static function exprContainsMutContainer(expr:Expr, scopes:Array<FnScopeFrame>, depth:Int = 0):Bool {
		if (depth > MAX_DEPTH) return false;
		if (isMutContainerInitExpr(expr)) return true;
		switch (expr) {
			case EIdent(name, _):
				var b = lookupBind(scopes, name);
				return b != null && b.isMutContainer;
			case ETuple(items, _) | EArray(items, _):
				var i = 0;
				while (i < items.length) {
					if (exprContainsMutContainer(items[i], scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					if (exprContainsMutContainer(entries[i].key, scopes, depth + 1)) return true;
					if (exprContainsMutContainer(entries[i].value, scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					if (exprContainsMutContainer(fields[i].value, scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case EBlock(_, tail, _):
				return tail != null && exprContainsMutContainer(tail, scopes, depth + 1);
			case EIf(_, thenB, elseB, _):
				if (thenB.length > 0) {
					switch (thenB[thenB.length - 1]) {
						case SExpr(e, _):
							if (exprContainsMutContainer(e, scopes, depth + 1)) return true;
						case SReturn(v, _):
							if (v != null && exprContainsMutContainer(v, scopes, depth + 1)) return true;
						default:
					}
				}
				return elseB != null && exprContainsMutContainer(elseB, scopes, depth + 1);
			case EMatch(_, arms, _):
				var i = 0;
				while (i < arms.length) {
					if (exprContainsMutContainer(arms[i].body, scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			default:
				return false;
		}
	}

	static function bindPatternOwnership(
		pat:Pattern,
		srcExpr:Null<Expr>,
		srcTy:Null<TypeExpr>,
		scopes:Array<FnScopeFrame>,
		modName:String,
		symbols:SymbolTable,
		report:OwnershipReport,
		span:Span,
		esc:Null<EscapeState> = null
	):Void {
		var tyIsL3 = srcTy != null && typeExprContainsL3(srcTy, modName, symbols, report, new HashMap<String, Bool>(), 0) != null;
		var tyIsMut = srcTy != null && typeExprIsMutContainer(srcTy);
		switch (pat) {
			case PTuple(pats, _):
				switch (srcExpr) {
					case ETuple(items, _):
						var i = 0;
						while (i < pats.length) {
							var subExpr:Null<Expr> = i < items.length ? items[i] : null;
							bindPatternOwnership(pats[i], subExpr, null, scopes, modName, symbols, report, span, esc);
							i = i + 1;
						}
						return;
					default:
				}
			default:
		}
		var isL3 = tyIsL3 || (srcExpr != null && exprContainsL3Handle(srcExpr, scopes) != null);
		var isMut = tyIsMut || (srcExpr != null && exprContainsMutContainer(srcExpr, scopes));
		var isClos = srcExpr != null && isClosureOrAliasExpr(srcExpr, scopes);
		var pnames:Array<String> = [];
		bindPatternNames(pat, pnames);
		var pi = 0;
		while (pi < pnames.length) {
			var pname = pnames[pi];
			pushBind(scopes, {
				name: pname,
				ty: null,
				resolvedTy: null,
				isClosure: isClos,
				closureTarget: null,
				closureDeps: [],
				aliasOf: null,
				isMutContainer: isMut,
				isL3Handle: isL3,
				span: span
			});
			if (esc != null && esc.varNames.indexOf(pname) < 0) {
				esc.varNames.push(pname);
			}
			pi = pi + 1;
		}
	}

	static function bindPatternNames(pat:Pattern, out:Array<String>):Void {
		switch (pat) {
			case PIdent(name, _):
				if (name != "_") out.push(name);
			case PTuple(items, _):
				var i = 0;
				while (i < items.length) {
					bindPatternNames(items[i], out);
					i = i + 1;
				}
			case PVariant(_, args, named, _):
				var i = 0;
				while (i < args.length) {
					bindPatternNames(args[i], out);
					i = i + 1;
				}
				var j = 0;
				while (j < named.length) {
					var nf = named[j];
					if (nf.pat != null) {
						bindPatternNames(nf.pat, out);
					} else if (nf.name != "_") {
						out.push(nf.name);
					}
					j = j + 1;
				}
			case PRecord(_, fields, _, _):
				var i = 0;
				while (i < fields.length) {
					var rf = fields[i];
					if (rf.pat != null) {
						bindPatternNames(rf.pat, out);
					} else if (rf.name != "_") {
						out.push(rf.name);
					}
					i = i + 1;
				}
			case POr(left, _, _):
				bindPatternNames(left, out);
			case PWildcard(_) | PLit(_, _):
		}
	}

	static function collectFreeIdentsInExpr(
		expr:Expr,
		bound:Array<String>,
		out:Array<String>
	):Void {
		switch (expr) {
			case EIdent(name, _):
				if (bound.indexOf(name) < 0) {
					if (out.indexOf(name) < 0) out.push(name);
				}
			case EField(obj, _, _):
				collectFreeIdentsInExpr(obj, bound, out);
			case EIndex(obj, idx, _):
				collectFreeIdentsInExpr(obj, bound, out);
				collectFreeIdentsInExpr(idx, bound, out);
			case ECall(callee, _, args, _):
				collectFreeIdentsInExpr(callee, bound, out);
				var i = 0;
				while (i < args.length) {
					collectFreeIdentsInExpr(args[i].value, bound, out);
					i = i + 1;
				}
			case EUnary(_, op, _):
				collectFreeIdentsInExpr(op, bound, out);
			case EBinary(_, l, r, _):
				collectFreeIdentsInExpr(l, bound, out);
				collectFreeIdentsInExpr(r, bound, out);
			case ETry(op, _) | EAwait(op, _) | ESpawn(op, _) | EJoin(op, _) | EAs(op, _, _):
				collectFreeIdentsInExpr(op, bound, out);
			case EInterpString(parts, _):
				var i = 0;
				while (i < parts.length) {
					switch (parts[i]) {
						case SPExpr(e): collectFreeIdentsInExpr(e, bound, out);
						case SPLit(_):
					}
					i = i + 1;
				}
			case EBlock(stmts, tail, _):
				var inner = cloneBoolMap(bound);
				collectFreeIdentsInStmts(stmts, inner, out);
				if (tail != null) collectFreeIdentsInExpr(tail, inner, out);
			case EIf(cond, thenB, elseB, _):
				collectFreeIdentsInExpr(cond, bound, out);
				var innerThen = cloneBoolMap(bound);
				collectFreeIdentsInStmts(thenB, innerThen, out);
				if (elseB != null) collectFreeIdentsInExpr(elseB, bound, out);
			case EMatch(scrut, arms, _):
				collectFreeIdentsInExpr(scrut, bound, out);
				var i = 0;
				while (i < arms.length) {
					var inner = cloneBoolMap(bound);
					var pnames:Array<String> = [];
					bindPatternNames(arms[i].pattern, pnames);
					var pi = 0;
					while (pi < pnames.length) {
						if (inner.indexOf(pnames[pi]) < 0) inner.push(pnames[pi]);
						pi = pi + 1;
					}
					if (arms[i].guard != null) collectFreeIdentsInExpr(arms[i].guard, inner, out);
					collectFreeIdentsInExpr(arms[i].body, inner, out);
					i = i + 1;
				}
			case ERace(arms, _):
				var i = 0;
				while (i < arms.length) {
					if (arms[i].awaitExpr != null) collectFreeIdentsInExpr(arms[i].awaitExpr, bound, out);
					var inner = cloneBoolMap(bound);
					var pnames:Array<String> = [];
					bindPatternNames(arms[i].pattern, pnames);
					var pi = 0;
					while (pi < pnames.length) {
						if (inner.indexOf(pnames[pi]) < 0) inner.push(pnames[pi]);
						pi = pi + 1;
					}
					if (arms[i].guard != null) collectFreeIdentsInExpr(arms[i].guard, inner, out);
					collectFreeIdentsInExpr(arms[i].body, inner, out);
					i = i + 1;
				}
			case EClosure(params, _, _, body, _):
				var inner = cloneBoolMap(bound);
				var i = 0;
				while (i < params.length) {
					if (inner.indexOf(params[i].name) < 0) inner.push(params[i].name);
					i = i + 1;
				}
				switch (body) {
					case FExpr(e): collectFreeIdentsInExpr(e, inner, out);
					case FBlock(stmts): collectFreeIdentsInStmts(stmts, inner, out);
				}
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					collectFreeIdentsInExpr(fields[i].value, bound, out);
					i = i + 1;
				}
			case EArray(items, _) | ETuple(items, _):
				var i = 0;
				while (i < items.length) {
					collectFreeIdentsInExpr(items[i], bound, out);
					i = i + 1;
				}
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					collectFreeIdentsInExpr(entries[i].key, bound, out);
					collectFreeIdentsInExpr(entries[i].value, bound, out);
					i = i + 1;
				}
			case EReturn(v, _) | EBreak(v, _):
				if (v != null) collectFreeIdentsInExpr(v, bound, out);
			case EFlowBlock(_, _, body, _):
				var inner = cloneBoolMap(bound);
				collectFreeIdentsInStmts(body, inner, out);
			default:
		}
	}

	static function collectFreeIdentsInStmts(
		stmts:Array<Stmt>,
		bound:Array<String>,
		out:Array<String>
	):Void {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SLet(pat, _, init, elseB, _):
					collectFreeIdentsInExpr(init, bound, out);
					var pnames:Array<String> = [];
					bindPatternNames(pat, pnames);
					var pi = 0;
					while (pi < pnames.length) {
						if (bound.indexOf(pnames[pi]) < 0) bound.push(pnames[pi]);
						pi = pi + 1;
					}
					if (elseB != null) {
						var eb = cloneBoolMap(bound);
						collectFreeIdentsInStmts(elseB, eb, out);
					}
				case SVar(name, _, init, _):
					collectFreeIdentsInExpr(init, bound, out);
					if (bound.indexOf(name) < 0) bound.push(name);
				case SAssign(target, _, value, _):
					collectFreeIdentsInExpr(target, bound, out);
					collectFreeIdentsInExpr(value, bound, out);
				case SExpr(e, _):
					collectFreeIdentsInExpr(e, bound, out);
				case SReturn(v, _) | SBreak(v, _):
					if (v != null) collectFreeIdentsInExpr(v, bound, out);
				case SDefer(st, _):
					collectFreeIdentsInStmts([st], cloneBoolMap(bound), out);
				case SFor(pat, iter, body, _):
					collectFreeIdentsInExpr(iter, bound, out);
					var inner = cloneBoolMap(bound);
					var pnames:Array<String> = [];
					bindPatternNames(pat, pnames);
					var pi = 0;
					while (pi < pnames.length) {
						if (inner.indexOf(pnames[pi]) < 0) inner.push(pnames[pi]);
						pi = pi + 1;
					}
					collectFreeIdentsInStmts(body, inner, out);
				case SWhile(cond, body, _):
					collectFreeIdentsInExpr(cond, bound, out);
					collectFreeIdentsInStmts(body, cloneBoolMap(bound), out);
				case SLoop(body, _):
					collectFreeIdentsInStmts(body, cloneBoolMap(bound), out);
				case SCheckpoint(label, _):
					collectFreeIdentsInExpr(label, bound, out);
				case SEmit(port, value, _):
					collectFreeIdentsInExpr(port, bound, out);
					collectFreeIdentsInExpr(value, bound, out);
				case SContinue(_):
			}
			i = i + 1;
		}
	}

	static function cloneBoolMap(src:Array<String>):Array<String> {
		return src.copy();
	}

	static function isMutContainerInitExpr(expr:Expr):Bool {
		switch (expr) {
			case ECall(callee, _, _, _):
				switch (callee) {
					case EField(obj, _, _):
						switch (obj) {
							case EIdent(n, _):
								return isMutContainerName(n);
							default:
						}
					case EIdent(n, _):
						return isMutContainerName(n);
					default:
				}
			default:
		}
		return false;
	}

	static function isStateExpr(expr:Expr):Bool {
		switch (expr) {
			case EIdent("state", _):
				return true;
			case EField(obj, _, _):
				return isStateExpr(obj);
			case EIndex(obj, _, _):
				return isStateExpr(obj);
			default:
				return false;
		}
	}

	static function isClosureOrAliasExpr(expr:Expr, scopes:Array<FnScopeFrame>, depth:Int = 0):Bool {
		if (depth > MAX_DEPTH) return false;
		switch (expr) {
			case EClosure(_, _, _, _, _):
				return true;
			case EIdent(name, _):
				var b = lookupBind(scopes, name);
				return b != null && (b.isClosure || b.closureTarget != null);
			case ETuple(items, _) | EArray(items, _):
				var i = 0;
				while (i < items.length) {
					if (isClosureOrAliasExpr(items[i], scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					if (isClosureOrAliasExpr(fields[i].value, scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					if (isClosureOrAliasExpr(entries[i].key, scopes, depth + 1)) return true;
					if (isClosureOrAliasExpr(entries[i].value, scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case ECall(_, _, args, _):
				var i = 0;
				while (i < args.length) {
					if (isClosureOrAliasExpr(args[i].value, scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			case EBlock(_, tail, _):
				if (tail != null) return isClosureOrAliasExpr(tail, scopes, depth + 1);
				return false;
			case EIf(_, thenB, elseB, _):
				if (thenB.length > 0) {
					switch (thenB[thenB.length - 1]) {
						case SExpr(e, _):
							if (isClosureOrAliasExpr(e, scopes, depth + 1)) return true;
						case SReturn(v, _):
							if (v != null && isClosureOrAliasExpr(v, scopes, depth + 1)) return true;
						default:
					}
				}
				if (elseB != null) return isClosureOrAliasExpr(elseB, scopes, depth + 1);
				return false;
			case EMatch(_, arms, _):
				var i = 0;
				while (i < arms.length) {
					if (isClosureOrAliasExpr(arms[i].body, scopes, depth + 1)) return true;
					i = i + 1;
				}
				return false;
			default:
				return false;
		}
	}

	static function resolveAliasRoot(name:String, scopes:Array<FnScopeFrame>, depth:Int = 0):String {
		if (depth > MAX_DEPTH) return name;
		var b = lookupBind(scopes, name);
		if (b != null && b.aliasOf != null && b.aliasOf != name) {
			return resolveAliasRoot(b.aliasOf, scopes, depth + 1);
		}
		return name;
	}

	static function addEscapeEdge(esc:EscapeState, from:String, to:String):Void {
		if (from == to) return;
		var list = esc.aliasEdges.get(from);
		if (list == null) {
			list = [];
			esc.aliasEdges.set(from, list);
		}
		if (list.indexOf(to) < 0) {
			list.push(to);
		}
	}

	static function markEscaped(esc:EscapeState, name:String, depth:Int = 0):Void {
		if (depth > MAX_DEPTH) return;
		if (esc.escaped.exists(name)) return;
		esc.escaped.set(name, true);
		var list = esc.aliasEdges.get(name);
		if (list != null) {
			var i = 0;
			while (i < list.length) {
				markEscaped(esc, list[i], depth + 1);
				i = i + 1;
			}
		}
	}

	static function detectClosureCycle(
		startName:String,
		depsMap:HashMap<String, Array<String>>,
		visiting:HashMap<String, Bool>,
		target:String,
		depth:Int
	):Bool {
		if (depth > MAX_DEPTH) return false;
		var deps = depsMap.get(startName);
		if (deps == null) return false;
		var i = 0;
		while (i < deps.length) {
			var dep = deps[i];
			if (dep == target) return true;
			if (!visiting.exists(dep)) {
				visiting.set(dep, true);
				if (detectClosureCycle(dep, depsMap, visiting, target, depth + 1)) {
					return true;
				}
			}
			i = i + 1;
		}
		return false;
	}

	static function checkExprOwnership(
		expr:Expr,
		scopes:Array<FnScopeFrame>,
		modName:String,
		symbols:SymbolTable,
		report:OwnershipReport,
		errors:Array<BeepTypeError>,
		esc:EscapeState,
		depsMap:HashMap<String, Array<String>>,
		inEscapePos:Bool,
		inIsland:Bool
	):Void {
		switch (expr) {
			case EIdent(name, _):
				if (inEscapePos) {
					markEscaped(esc, name);
				}
			case EClosure(params, retTy, _, body, span):
				var bound:Array<String> = [];
				var pi = 0;
				while (pi < params.length) {
					if (bound.indexOf(params[pi].name) < 0) bound.push(params[pi].name);
					if (params[pi].ty != null) {
						checkL3InL2TypeExpr(params[pi].ty, modName, symbols, report, errors, "closure param " + params[pi].name, params[pi].span);
					}
					pi = pi + 1;
				}
				if (retTy != null) {
					checkL3InL2TypeExpr(retTy, modName, symbols, report, errors, "closure return", span);
				}
				var free:Array<String> = [];
				switch (body) {
					case FExpr(e): collectFreeIdentsInExpr(e, bound, free);
					case FBlock(stmts): collectFreeIdentsInStmts(stmts, bound, free);
				}
				// Check L3-in-L2 capture inside closure environment.
				var fi = 0;
				while (fi < free.length) {
					var fname = free[fi];
					var b = lookupBind(scopes, fname);
					if (b != null) {
						if (b.isL3Handle) {
							errors.push(makeErr(
								TEL3InL2,
								"cannot capture mutable L3 handle '" + fname + "' inside closure environment",
								span
							));
						}
						markEscaped(esc, fname);
					}
					fi = fi + 1;
				}
				// Push closure scope and recurse into body.
				var innerFrame:FnScopeFrame = {
					bindings: new HashMap<String, LocalBindInfo>(),
					names: [],
					isClosure: true
				};
				var p2 = 0;
				while (p2 < params.length) {
					var p = params[p2];
					var isL3P = p.ty != null && typeExprContainsL3(p.ty, modName, symbols, report, new HashMap<String, Bool>(), 0) != null;
					var pInfo:LocalBindInfo = {
						name: p.name,
						ty: p.ty,
						resolvedTy: null,
						isClosure: false,
						closureTarget: null,
						closureDeps: [],
						aliasOf: null,
						isMutContainer: p.ty != null && typeExprIsMutContainer(p.ty),
						isL3Handle: isL3P,
						span: p.span
					};
					innerFrame.bindings.set(p.name, pInfo);
					innerFrame.names.push(p.name);
					p2 = p2 + 1;
				}
				scopes.push(innerFrame);
				switch (body) {
					case FExpr(e):
						checkExprOwnership(e, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
					case FBlock(stmts):
						checkStmtsOwnership(stmts, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
				}
				popScopeAndRecord(scopes, esc);
			case ECall(callee, typeArgs, args, span):
				var tai = 0;
				while (tai < typeArgs.length) {
					checkL3InL2TypeExpr(typeArgs[tai], modName, symbols, report, errors, "call type argument", span);
					tai = tai + 1;
				}
				var isSafeMethod = false;
				var isMutInsert = false;
				var receiverIsMutContainer = false;
				var receiverIsState = false;
				switch (callee) {
					case EField(obj, methodName, _):
						isSafeMethod = isSafeMutContainerMethod(methodName);
						isMutInsert = isMutContainerInsertMethod(methodName);
						receiverIsState = isStateExpr(obj);
						receiverIsMutContainer = exprIsMutContainerReceiver(obj, scopes, modName, symbols, 0);
						if (!isSafeMethod) {
							checkExprOwnership(obj, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
						}
					default:
						checkExprOwnership(callee, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
				}
				var ai = 0;
				while (ai < args.length) {
					var a = args[ai].value;
					if ((isMutInsert && (receiverIsMutContainer || receiverIsState)) && isClosureOrAliasExpr(a, scopes)) {
						errors.push(makeErr(
							TEClosureInMutContainer,
							"cannot store escaping closure inside mutable L2 container or island state collection",
							args[ai].span
						));
					}
					if (isMutInsert && (receiverIsMutContainer || receiverIsState)) {
						var badArgL3 = exprContainsL3Handle(a, scopes);
						if (badArgL3 != null) {
							errors.push(makeErr(
								TEL3InL2,
								"cannot store mutable L3 handle '" + badArgL3 + "' inside mutable L2 container",
								args[ai].span
							));
						}
					}
					checkExprOwnership(a, scopes, modName, symbols, report, errors, esc, depsMap, !isSafeMethod || isMutInsert, inIsland);
					ai = ai + 1;
				}
			case EArray(items, span):
				var i = 0;
				while (i < items.length) {
					var badL3 = exprContainsL3Handle(items[i], scopes);
					if (badL3 != null) {
						errors.push(makeErr(
							TEL3InL2,
							"cannot store mutable L3 handle '" + badL3 + "' inside Array literal",
							span
						));
					}
					checkExprOwnership(items[i], scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
					i = i + 1;
				}
			case EMap(entries, span):
				var i = 0;
				while (i < entries.length) {
					var badKeyL3 = exprContainsL3Handle(entries[i].key, scopes);
					if (badKeyL3 != null) {
						errors.push(makeErr(
							TEL3InL2,
							"cannot store mutable L3 handle '" + badKeyL3 + "' as Map key",
							span
						));
					}
					var badL3 = exprContainsL3Handle(entries[i].value, scopes);
					if (badL3 != null) {
						errors.push(makeErr(
							TEL3InL2,
							"cannot store mutable L3 handle '" + badL3 + "' inside Map literal",
							span
						));
					}
					checkExprOwnership(entries[i].key, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
					checkExprOwnership(entries[i].value, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
					i = i + 1;
				}
			case ERecordInit(_, fields, span):
				var i = 0;
				while (i < fields.length) {
					var badL3 = exprContainsL3Handle(fields[i].value, scopes);
					if (badL3 != null) {
						errors.push(makeErr(
							TEL3InL2,
							"cannot store mutable L3 handle '" + badL3 + "' inside record field '" + fields[i].name + "'",
							fields[i].span
						));
					}
					checkExprOwnership(fields[i].value, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
					i = i + 1;
				}
			case ETuple(items, span):
				var i = 0;
				while (i < items.length) {
					var badL3 = exprContainsL3Handle(items[i], scopes);
					if (badL3 != null) {
						errors.push(makeErr(
							TEL3InL2,
							"cannot store mutable L3 handle '" + badL3 + "' inside Tuple literal",
							span
						));
					}
					checkExprOwnership(items[i], scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
					i = i + 1;
				}
			case EBlock(stmts, tail, _):
				scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
				checkStmtsOwnership(stmts, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
				if (tail != null) {
					checkExprOwnership(tail, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
				}
				popScopeAndRecord(scopes, esc);
			case EIf(cond, thenB, elseB, _):
				checkExprOwnership(cond, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
				scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
				checkStmtsOwnership(thenB, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
				popScopeAndRecord(scopes, esc);
				if (elseB != null) {
					checkExprOwnership(elseB, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
				}
			case EMatch(scrut, arms, _):
				checkExprOwnership(scrut, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
				var i = 0;
				while (i < arms.length) {
					scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
					bindPatternOwnership(arms[i].pattern, scrut, null, scopes, modName, symbols, report, arms[i].span, esc);
					if (arms[i].guard != null) {
						checkExprOwnership(arms[i].guard, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
					}
					checkExprOwnership(arms[i].body, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
					popScopeAndRecord(scopes, esc);
					i = i + 1;
				}
			case ERace(arms, _):
				var i = 0;
				while (i < arms.length) {
					if (arms[i].awaitExpr != null) checkExprOwnership(arms[i].awaitExpr, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
					scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
					bindPatternOwnership(arms[i].pattern, arms[i].awaitExpr, null, scopes, modName, symbols, report, arms[i].span, esc);
					if (arms[i].guard != null) {
						checkExprOwnership(arms[i].guard, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
					}
					checkExprOwnership(arms[i].body, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
					popScopeAndRecord(scopes, esc);
					i = i + 1;
				}
			case EReturn(v, _):
				if (v != null) {
					checkExprOwnership(v, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
				}
			case EBreak(v, _):
				if (v != null) {
					checkExprOwnership(v, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
				}
			case ESpawn(target, span):
				var bad = exprContainsL3Handle(target, scopes);
				if (bad != null) {
					errors.push(makeErr(
						TENonSendableAcrossIsland,
						"cannot send mutable @host class '" + bad + "' across island boundary",
						span
					));
				}
				checkExprOwnership(target, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
			case EField(obj, _, _):
				checkExprOwnership(obj, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
			case EIndex(obj, idx, _):
				checkExprOwnership(obj, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
				checkExprOwnership(idx, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
			case EUnary(_, op, _) | ETry(op, _) | EAwait(op, _) | EJoin(op, _) | EAs(op, _, _):
				checkExprOwnership(op, scopes, modName, symbols, report, errors, esc, depsMap, inEscapePos, inIsland);
			case EBinary(_, l, r, _):
				checkExprOwnership(l, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
				checkExprOwnership(r, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
			case EInterpString(parts, _):
				var i = 0;
				while (i < parts.length) {
					switch (parts[i]) {
						case SPExpr(e):
							checkExprOwnership(e, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
						case SPLit(_):
					}
					i = i + 1;
				}
			case EFlowBlock(_, _, body, _):
				scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
				checkStmtsOwnership(body, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
				popScopeAndRecord(scopes, esc);
			default:
		}
	}

	static function exprContainsL3Handle(expr:Expr, scopes:Array<FnScopeFrame>, depth:Int = 0):Null<String> {
		if (depth > MAX_DEPTH) return null;
		switch (expr) {
			case EIdent(name, _):
				var b = lookupBind(scopes, name);
				if (b != null && b.isL3Handle) {
					return name;
				}
				return null;
			case ETuple(items, _) | EArray(items, _):
				var i = 0;
				while (i < items.length) {
					var bad = exprContainsL3Handle(items[i], scopes, depth + 1);
					if (bad != null) return bad;
					i = i + 1;
				}
				return null;
			case EMap(entries, _):
				var i = 0;
				while (i < entries.length) {
					var bk = exprContainsL3Handle(entries[i].key, scopes, depth + 1);
					if (bk != null) return bk;
					var bv = exprContainsL3Handle(entries[i].value, scopes, depth + 1);
					if (bv != null) return bv;
					i = i + 1;
				}
				return null;
			case ERecordInit(_, fields, _):
				var i = 0;
				while (i < fields.length) {
					var bad = exprContainsL3Handle(fields[i].value, scopes, depth + 1);
					if (bad != null) return bad;
					i = i + 1;
				}
				return null;
			case ECall(_, _, args, _):
				var i = 0;
				while (i < args.length) {
					var bad = exprContainsL3Handle(args[i].value, scopes, depth + 1);
					if (bad != null) return bad;
					i = i + 1;
				}
				return null;
			case EBlock(_, tail, _):
				if (tail != null) return exprContainsL3Handle(tail, scopes, depth + 1);
				return null;
			case EIf(_, thenB, elseB, _):
				if (thenB.length > 0) {
					switch (thenB[thenB.length - 1]) {
						case SExpr(e, _):
							var bt = exprContainsL3Handle(e, scopes, depth + 1);
							if (bt != null) return bt;
						case SReturn(v, _):
							if (v != null) {
								var br = exprContainsL3Handle(v, scopes, depth + 1);
								if (br != null) return br;
							}
						default:
					}
				}
				if (elseB != null) return exprContainsL3Handle(elseB, scopes, depth + 1);
				return null;
			case EMatch(_, arms, _):
				var i = 0;
				while (i < arms.length) {
					var bad = exprContainsL3Handle(arms[i].body, scopes, depth + 1);
					if (bad != null) return bad;
					i = i + 1;
				}
				return null;
			case EField(obj, _, _):
				return exprContainsL3Handle(obj, scopes, depth + 1);
			default:
				return null;
		}
	}

	static function typeExprIsMutContainer(ty:TypeExpr):Bool {
		switch (ty) {
			case TyNamed(path, _, _):
				return isMutContainerName(baseTypeNameOfPath(path));
			default:
				return false;
		}
	}

	static function checkLocalBinding(
		name:String,
		ty:Null<TypeExpr>,
		init:Expr,
		span:Span,
		scopes:Array<FnScopeFrame>,
		modName:String,
		symbols:SymbolTable,
		report:OwnershipReport,
		errors:Array<BeepTypeError>,
		esc:EscapeState,
		depsMap:HashMap<String, Array<String>>,
		inIsland:Bool
	):Void {
		if (ty != null) {
			checkL3InL2TypeExpr(ty, modName, symbols, report, errors, "local binding " + name, span);
		}
		var isMutCont = (ty != null && typeExprIsMutContainer(ty)) || isMutContainerInitExpr(init);
		var isL3 = ty != null && typeExprContainsL3(ty, modName, symbols, report, new HashMap<String, Bool>(), 0) != null;
		var aliasOf:Null<String> = null;
		var isClosure = false;
		var closureTarget:Null<String> = null;
		var closureDeps:Array<String> = [];

		switch (init) {
			case EIdent(srcName, _):
				aliasOf = srcName;
				addEscapeEdge(esc, name, srcName);
				var srcBind = lookupBind(scopes, srcName);
				if (srcBind != null) {
					if (srcBind.isL3Handle) isL3 = true;
					if (srcBind.isMutContainer) isMutCont = true;
					if (srcBind.isClosure || srcBind.closureTarget != null) {
						closureTarget = srcBind.closureTarget != null ? srcBind.closureTarget : srcName;
					}
				}
			case EClosure(params, _, _, body, cSpan):
				isClosure = true;
				var bound:Array<String> = [];
				var pi = 0;
				while (pi < params.length) {
					if (bound.indexOf(params[pi].name) < 0) bound.push(params[pi].name);
					pi = pi + 1;
				}
				var free:Array<String> = [];
				switch (body) {
					case FExpr(e): collectFreeIdentsInExpr(e, bound, free);
					case FBlock(stmts): collectFreeIdentsInStmts(stmts, bound, free);
				}
				var fi = 0;
				while (fi < free.length) {
					var fname = free[fi];
					var resolved = resolveAliasRoot(fname, scopes);
					if (fname == name || resolved == name) {
						errors.push(makeErr(
							TEClosureCycle,
							"closure '" + name + "' cannot capture itself (reference a static fn instead)",
							cSpan
						));
					} else {
						var fb = lookupBind(scopes, fname);
						if (fb != null && (fb.isClosure || fb.closureTarget != null)) {
							var depTarget = fb.closureTarget != null ? fb.closureTarget : fname;
							if (closureDeps.indexOf(depTarget) < 0) closureDeps.push(depTarget);
						}
					}
					fi = fi + 1;
				}
				depsMap.set(name, closureDeps);
				if (closureDeps.length > 0 && detectClosureCycle(name, depsMap, new HashMap<String, Bool>(), name, 0)) {
					errors.push(makeErr(
						TEClosureCycle,
						"mutually recursive closure capture cycle involving '" + name + "' (reference a static fn instead)",
						cSpan
					));
				}
			default:
		}

		// Record local binding before checking init? For closures we already checked
		// direct self-capture against `name`, and for expressions we want outer scope
		// visibility on `init` first.
		checkExprOwnership(init, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);

		pushBind(scopes, {
			name: name,
			ty: ty,
			resolvedTy: null,
			isClosure: isClosure,
			closureTarget: closureTarget,
			closureDeps: closureDeps,
			aliasOf: aliasOf,
			isMutContainer: isMutCont,
			isL3Handle: isL3,
			span: span
		});
		if (esc.varNames.indexOf(name) < 0) {
			esc.varNames.push(name);
		}
	}

	static function checkStmtsOwnership(
		stmts:Array<Stmt>,
		scopes:Array<FnScopeFrame>,
		modName:String,
		symbols:SymbolTable,
		report:OwnershipReport,
		errors:Array<BeepTypeError>,
		esc:EscapeState,
		depsMap:HashMap<String, Array<String>>,
		inIsland:Bool
	):Void {
		var i = 0;
		while (i < stmts.length) {
			switch (stmts[i]) {
				case SLet(pat, ty, init, elseB, span):
					switch (pat) {
						case PIdent(name, _):
							checkLocalBinding(name, ty, init, span, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
						default:
							checkExprOwnership(init, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
							bindPatternOwnership(pat, init, ty, scopes, modName, symbols, report, span, esc);
					}
					if (elseB != null) {
						scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
						checkStmtsOwnership(elseB, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
						popScopeAndRecord(scopes, esc);
					}
				case SVar(name, ty, init, span):
					checkLocalBinding(name, ty, init, span, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
				case SAssign(target, _, value, span):
					// Detect storing escaping closure or L3 handle into mutable container / island state.
					var targetIsContainerOrState = isStateExpr(target);
					switch (target) {
						case EIndex(obj, _, _):
							if (isStateExpr(obj) || exprIsMutContainerReceiver(obj, scopes, modName, symbols, 0)) {
								targetIsContainerOrState = true;
							}
						case EIdent(tname, _):
							// Assigning a closure to an existing closure/alias creates a potential cycle edge,
							// and assigning an identifier propagates escape edges and ownership flags.
							var tb = lookupBind(scopes, tname);
							switch (value) {
								case EIdent(srcName, _):
									addEscapeEdge(esc, tname, srcName);
									var srcBind = lookupBind(scopes, srcName);
									if (tb != null && srcBind != null) {
										if (srcBind.isMutContainer) tb.isMutContainer = true;
										if (srcBind.isL3Handle) tb.isL3Handle = true;
										if (srcBind.isClosure || srcBind.closureTarget != null) {
											tb.closureTarget = srcBind.closureTarget != null ? srcBind.closureTarget : srcName;
										}
									}
								case EClosure(params, _, _, body, cSpan):
									if (tb != null && (tb.isClosure || tb.closureTarget != null)) {
										var bound:Array<String> = [];
										var pi = 0;
										while (pi < params.length) {
											if (bound.indexOf(params[pi].name) < 0) bound.push(params[pi].name);
											pi = pi + 1;
										}
										var free:Array<String> = [];
										switch (body) {
											case FExpr(e): collectFreeIdentsInExpr(e, bound, free);
											case FBlock(bs): collectFreeIdentsInStmts(bs, bound, free);
										}
										var newDeps:Array<String> = [];
										var fi = 0;
										while (fi < free.length) {
											var fname = free[fi];
											var resolved = resolveAliasRoot(fname, scopes);
											if (fname == tname || resolved == tname) {
												errors.push(makeErr(
													TEClosureCycle,
													"closure '" + tname + "' cannot capture itself via assignment (reference a static fn instead)",
													cSpan
												));
											} else {
												var fb = lookupBind(scopes, fname);
												if (fb != null && (fb.isClosure || fb.closureTarget != null)) {
													var depTarget = fb.closureTarget != null ? fb.closureTarget : fname;
													if (newDeps.indexOf(depTarget) < 0) newDeps.push(depTarget);
												}
											}
											fi = fi + 1;
										}
										tb.closureDeps = newDeps;
										depsMap.set(tname, newDeps);
										if (newDeps.length > 0 && detectClosureCycle(tname, depsMap, new HashMap<String, Bool>(), tname, 0)) {
											errors.push(makeErr(
												TEClosureCycle,
												"mutually recursive closure capture cycle involving '" + tname + "' (reference a static fn instead)",
												cSpan
											));
										}
									}
								default:
							}
						default:
					}
					if (targetIsContainerOrState && isClosureOrAliasExpr(value, scopes)) {
						errors.push(makeErr(
							TEClosureInMutContainer,
							"cannot store escaping closure inside mutable L2 container or island state",
							span
						));
					}
					if (targetIsContainerOrState) {
						var badL3 = exprContainsL3Handle(value, scopes);
						if (badL3 != null) {
							errors.push(makeErr(
								TEL3InL2,
								"cannot store mutable L3 handle '" + badL3 + "' inside mutable L2 container",
								span
							));
						}
					}
					checkExprOwnership(target, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
					checkExprOwnership(value, scopes, modName, symbols, report, errors, esc, depsMap, targetIsContainerOrState, inIsland);
				case SExpr(e, _):
					checkExprOwnership(e, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
				case SReturn(v, _):
					if (v != null) {
						checkExprOwnership(v, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
					}
				case SBreak(v, _):
					if (v != null) {
						checkExprOwnership(v, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
					}
				case SDefer(st, _):
					checkStmtsOwnership([st], scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
				case SFor(pat, iter, body, span):
					checkExprOwnership(iter, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
					scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
					bindPatternOwnership(pat, iter, null, scopes, modName, symbols, report, span, esc);
					checkStmtsOwnership(body, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
					popScopeAndRecord(scopes, esc);
				case SWhile(cond, body, _):
					checkExprOwnership(cond, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
					scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
					checkStmtsOwnership(body, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
					popScopeAndRecord(scopes, esc);
				case SLoop(body, _):
					scopes.push({ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false });
					checkStmtsOwnership(body, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
					popScopeAndRecord(scopes, esc);
				case SCheckpoint(label, _):
					checkExprOwnership(label, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
				case SEmit(port, value, span):
					var badL3 = exprContainsL3Handle(value, scopes);
					if (badL3 != null) {
						errors.push(makeErr(
							TENonSendableAcrossIsland,
							"cannot emit mutable @host class '" + badL3 + "' across island port",
							span
						));
					}
					checkExprOwnership(port, scopes, modName, symbols, report, errors, esc, depsMap, false, inIsland);
					checkExprOwnership(value, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
				case SContinue(_):
			}
			i = i + 1;
		}
	}

	static function checkFnOwnership(
		fn:FnDecl,
		fnKey:String,
		modName:String,
		symbols:SymbolTable,
		program:TypedProgram,
		report:OwnershipReport,
		errors:Array<BeepTypeError>,
		inIsland:Bool
	):Void {
		var scopes:Array<FnScopeFrame> = [
			{ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false }
		];
		var esc:EscapeState = {
			varNames: [],
			escaped: new HashMap<String, Bool>(),
			aliasEdges: new HashMap<String, Array<String>>(),
			recordedLocals: new HashMap<String, LocalBindInfo>()
		};
		var depsMap = new HashMap<String, Array<String>>();

		var pi = 0;
		while (pi < fn.params.length) {
			var p = fn.params[pi];
			var isMutC = p.ty != null && typeExprIsMutContainer(p.ty);
			var isL3 = p.ty != null && typeExprContainsL3(p.ty, modName, symbols, report, new HashMap<String, Bool>(), 0) != null;
			if (p.ty != null) {
				checkL3InL2TypeExpr(p.ty, modName, symbols, report, errors, fnKey + "." + p.name, p.span);
			}
			pushBind(scopes, {
				name: p.name,
				ty: p.ty,
				resolvedTy: null,
				isClosure: false,
				closureTarget: null,
				closureDeps: [],
				aliasOf: null,
				isMutContainer: isMutC,
				isL3Handle: isL3,
				span: p.span
			});
			pi = pi + 1;
		}

		if (fn.retType != null) {
			checkL3InL2TypeExpr(fn.retType, modName, symbols, report, errors, fnKey + " return", fn.span);
		}

		if (fn.body != null) {
			switch (fn.body) {
				case FExpr(e):
					checkExprOwnership(e, scopes, modName, symbols, report, errors, esc, depsMap, true, inIsland);
				case FBlock(stmts):
					checkStmtsOwnership(stmts, scopes, modName, symbols, report, errors, esc, depsMap, inIsland);
			}
		}

		// Record local ownership metadata (`containsCowContainer`, `nonEscapingMut`).
		var tm = program.modules.get(modName);
		var typedFn = tm != null ? tm.fns.get(fn.name) : null;
		var top = scopes[0];
		var li = 0;
		while (li < esc.varNames.length) {
			var vname = esc.varNames[li];
			var b = top.bindings.get(vname);
			if (b == null) {
				b = esc.recordedLocals.get(vname);
			}
			var isMutC = b != null && b.isMutContainer;
			var hasCow = b != null && b.ty != null
				? typeExprContainsCowContainer(b.ty, modName, symbols, new HashMap<String, Bool>(), 0)
				: isMutC;
			if (!hasCow && typedFn != null) {
				var vi = 0;
				while (vi < typedFn.vars.length) {
					if (typedFn.vars[vi].name == vname) {
						hasCow = typeContainsCowContainer(typedFn.vars[vi].ty, program, new HashMap<String, Bool>(), 0);
						break;
					}
					vi = vi + 1;
				}
			}
			var didEscape = esc.escaped.exists(vname);
			report.locals.push({
				fnKey: fnKey,
				localName: vname,
				containsCowContainer: hasCow,
				nonEscapingMut: isMutC && !didEscape,
				isMutContainer: isMutC,
				escapes: didEscape
			});
			li = li + 1;
		}
	}

	static function checkIslandSendable(
		isl:IslandDecl,
		modName:String,
		symbols:SymbolTable,
		program:TypedProgram,
		report:OwnershipReport,
		errors:Array<BeepTypeError>
	):Void {
		var i = 0;
		while (i < isl.members.length) {
			switch (isl.members[i]) {
				case IMInPort(name, ty, span):
					var bad = typeExprContainsNonSendable(ty, modName, symbols, report, new HashMap<String, Bool>(), 0);
					if (bad != null) {
						errors.push(makeErr(
							TENonSendableAcrossIsland,
							"island '" + isl.name + "' in port '" + name + "' cannot carry non-Sendable type '" + bad + "'",
							span
						));
					}
				case IMOutPort(name, ty, span):
					var bad = typeExprContainsNonSendable(ty, modName, symbols, report, new HashMap<String, Bool>(), 0);
					if (bad != null) {
						errors.push(makeErr(
							TENonSendableAcrossIsland,
							"island '" + isl.name + "' out port '" + name + "' cannot carry non-Sendable type '" + bad + "'",
							span
						));
					}
				case IMState(fields, _):
					var fi = 0;
					while (fi < fields.length) {
						var f = fields[fi];
						var bad = typeExprContainsL3(f.ty, modName, symbols, report, new HashMap<String, Bool>(), 0);
						if (bad != null) {
							errors.push(makeErr(
								TEL3InL2,
								"island '" + isl.name + "' state field '" + f.name + "' cannot hold mutable L3 handle '" + bad + "'",
								f.span
							));
						}
						fi = fi + 1;
					}
				case IMHandler(_, port, param, body, span):
					var scopes:Array<FnScopeFrame> = [
						{ bindings: new HashMap<String, LocalBindInfo>(), names: [], isClosure: false }
					];
					var esc:EscapeState = {
						varNames: [],
						escaped: new HashMap<String, Bool>(),
						aliasEdges: new HashMap<String, Array<String>>(),
						recordedLocals: new HashMap<String, LocalBindInfo>()
					};
					var depsMap = new HashMap<String, Array<String>>();
					if (param != null) {
						if (param.ty != null) {
							var bad = typeExprContainsNonSendable(param.ty, modName, symbols, report, new HashMap<String, Bool>(), 0);
							if (bad != null) {
								errors.push(makeErr(
									TENonSendableAcrossIsland,
									"island '" + isl.name + "' handler '" + port + "' cannot accept non-Sendable type '" + bad + "'",
									param.span
								));
							}
						}
						pushBind(scopes, {
							name: param.name,
							ty: param.ty,
							resolvedTy: null,
							isClosure: false,
							closureTarget: null,
							closureDeps: [],
							aliasOf: null,
							isMutContainer: param.ty != null && typeExprIsMutContainer(param.ty),
							isL3Handle: param.ty != null && typeExprContainsL3(param.ty, modName, symbols, report, new HashMap<String, Bool>(), 0) != null,
							span: param.span
						});
					}
					checkStmtsOwnership(body, scopes, modName, symbols, report, errors, esc, depsMap, true);
				case IMMethod(fn):
					checkFnOwnership(fn, modName + "." + isl.name + "." + fn.name, modName, symbols, program, report, errors, true);
				case IMUses(usesName, ty, span):
					var bad = typeExprContainsNonSendable(ty, modName, symbols, report, new HashMap<String, Bool>(), 0);
					if (bad != null) {
						errors.push(makeErr(
							TENonSendableAcrossIsland,
							"island '" + isl.name + "' uses '" + usesName + "' cannot hold non-Sendable type '" + bad + "'",
							span
						));
					}
				case IMConst(_):
				case IMGraph(_):
				case IMIsland(sub):
					checkIslandSendable(sub, modName, symbols, program, report, errors);
			}
			i = i + 1;
		}
	}

	public static function findHostClassInfo(report:OwnershipReport, modName:String, name:String):Null<HostClassSummary> {
		return report.hostClasses.get(modName + "." + name);
	}

	public static function findRecordInfo(report:OwnershipReport, modName:String, name:String):Null<RecordOwnershipInfo> {
		return report.records.get(modName + "." + name);
	}

	public static function findLocalInfo(report:OwnershipReport, fnKey:String, localName:String):Null<LocalOwnershipInfo> {
		var i = 0;
		while (i < report.locals.length) {
			var info = report.locals[i];
			if (info.fnKey == fnKey && info.localName == localName) {
				return info;
			}
			i = i + 1;
		}
		return null;
	}

	public static function isHostClassSendSync(report:OwnershipReport, modName:String, name:String):Bool {
		var info = findHostClassInfo(report, modName, name);
		return info != null && info.sendSync == HSSPureSendSync;
	}

	/**
	 * Runs all WU-16 ownership, L3-in-L2, static closure-cycle, CoW container,
	 * `nonEscapingMut`, and `@host class` `Send + Sync` checks across `symbols`.
	 */
	public static function checkProgram(
		symbols:SymbolTable,
		program:TypedProgram,
		errors:Array<BeepTypeError>
	):OwnershipReport {
		var report:OwnershipReport = {
			hostClasses: new HashMap<String, HostClassSummary>(),
			hostClassOrder: [],
			records: new HashMap<String, RecordOwnershipInfo>(),
			recordOrder: [],
			locals: []
		};

		classifyAllHostClasses(symbols, report);
		collectRecordAndEnumSummaries(symbols, report, errors);

		var mi = 0;
		while (mi < symbols.moduleOrder.length) {
			var modName = symbols.moduleOrder[mi];
			var mod = symbols.modules.get(modName);
			if (mod != null) {
				var di = 0;
				while (di < mod.ast.decls.length) {
					switch (mod.ast.decls[di]) {
						case DFn(fn):
							checkFnOwnership(fn, modName + "." + fn.name, modName, symbols, program, report, errors, false);
						case DRecord(r):
							var rmi = 0;
							while (rmi < r.methods.length) {
								checkFnOwnership(r.methods[rmi], modName + "." + r.name + "." + r.methods[rmi].name, modName, symbols, program, report, errors, false);
								rmi = rmi + 1;
							}
						case DEnum(e):
							var emi = 0;
							while (emi < e.methods.length) {
								checkFnOwnership(e.methods[emi], modName + "." + e.name + "." + e.methods[emi].name, modName, symbols, program, report, errors, false);
								emi = emi + 1;
							}
						case DIsland(isl):
							checkIslandSendable(isl, modName, symbols, program, report, errors);
						default:
					}
					di = di + 1;
				}
			}
			mi = mi + 1;
		}

		return report;
	}
}

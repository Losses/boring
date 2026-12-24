package brbr.targets.swift;

import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrTypeDecl;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;

typedef FallibilityEntry = {
	key:String,
	domains:Array<String>
}

typedef FallibilityBody = {
	key:String,
	body:IrExpr
}

typedef FallibilityInterfaceEdge = {
	ifaceKey:String,
	implKey:String
}

/**
 * Computes the throw set of every function in source scope, the Swift side
 * of features/06. Swift propagates faults through `throws` signatures, so
 * emission needs the fallibility of every function before any body renders.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftFallibility.hx`:
 * instance-based tables backed by typed Arrays (no mutable static globals,
 * no generic map APIs, no macro APIs).
 */
class SwiftFallibility {
	/** The synthetic error domain of the test-host raise. */
	public static final TEST_FAILURE = "swift.TestFailure";
	static final RETHROWN = "swift.RethrownError";
	static final CATCH_ALL = "*";
	static final INFECTION_SOURCE = "std.UStringException";

	/** The std.Fs operations whose failure raises (stdlib/17). */
	static final THROWING_FS_OPS:Array<String> = [
		"readText",
		"writeText",
		"appendText",
		"makeDirs",
		"readDir",
		"deleteFile",
		"deleteTree",
		"rename"
	];

	final escaping:Array<FallibilityEntry>;
	final resultReturning:Array<String>;
	final bodies:Array<FallibilityBody>;
	final interfaceEdges:Array<FallibilityInterfaceEdge>;
	final localFunctionIds:Array<Int>;

	public function new() {
		this.escaping = [];
		this.resultReturning = [];
		this.bodies = [];
		this.interfaceEdges = [];
		this.localFunctionIds = [];
	}

	public function reset():Void {
		while (escaping.length > 0) escaping.pop();
		while (resultReturning.length > 0) resultReturning.pop();
		while (bodies.length > 0) bodies.pop();
		while (interfaceEdges.length > 0) interfaceEdges.pop();
		while (localFunctionIds.length > 0) localFunctionIds.pop();
	}

	/** The unique key of one function; a null class name keys the shared table. */
	public static function funcKey(module:String, className:Null<String>, name:String, isStatic:Bool):String {
		var base = className == null ? module : module + "." + className;
		return base + "." + name + (isStatic ? ":static" : ":instance");
	}

	public static function routedFuncKey(module:String, className:String, name:String, isStatic:Bool):String {
		var routed = routedModule(module, name);
		var cname = routed == module ? className : residentClassName(routed);
		return funcKey(routed, cname, name, isStatic);
	}

	public static function residentClassName(module:String):String {
		return module.substr(module.lastIndexOf(".") + 1);
	}

	public static function routedModule(module:String, name:String):String {
		return switch (module) {
			case "std.UStringRT": "runtime.UString";
			case "std.Graphemes": "runtime.Graphemes";
			case _: module;
		};
	}

	static function isTestAssertion(name:String):Bool {
		return name == "ok" || name == "fail" || StringTools.startsWith(name, "equals");
	}

	/**
	 * Collects every function body across all modules in `view.program` and
	 * runs the fixed-point propagation loop.
	 */
	public function collect(view:IrView):Void {
		reset();
		var mi = 0;
		while (mi < view.program.modules.length) {
			var mod = view.program.modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				var decl:IrTypeDecl = mod.decls[di];
				switch (decl) {
					case IDClass(cls):
						if (!IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)) {
							collectClass(moduleOf(cls.fullName), cls, view.symtab);
						}
					case _:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		resolve(view.symtab);
	}

	function collectClass(moduleName:String, cls:IrClassDecl, symtab:IrSymtab):Void {
		var si = 0;
		while (si < cls.statics.length) {
			addBody(moduleName, cls.name, cls.statics[si], true, symtab);
			si = si + 1;
		}
		var fi = 0;
		while (fi < cls.fields.length) {
			addBody(moduleName, cls.name, cls.fields[fi], false, symtab);
			fi = fi + 1;
		}
		if (cls.ctor != null) {
			addBody(moduleName, cls.name, cls.ctor, false, symtab);
		}
		var ii = 0;
		while (ii < cls.interfaces.length) {
			var ifaceName = switch (cls.interfaces[ii]) {
				case TInterface(fullName, _) | TClass(fullName, _): fullName;
				case _: null;
			};
			if (ifaceName != null) {
				var ifaceCls = symtab.findClass(ifaceName);
				if (ifaceCls != null) {
					var ifaceMod = moduleOf(ifaceCls.fullName);
					var ifi = 0;
					while (ifi < ifaceCls.fields.length) {
						interfaceEdges.push({
							ifaceKey: funcKey(ifaceMod, ifaceCls.name, ifaceCls.fields[ifi].name, false),
							implKey: funcKey(moduleName, cls.name, ifaceCls.fields[ifi].name, false)
						});
						ifi = ifi + 1;
					}
				}
			}
			ii = ii + 1;
		}
	}

	function addBody(module:String, className:String, field:IrField, isStatic:Bool, symtab:IrSymtab):Void {
		switch (field.kind) {
			case IFKMethod(func):
				var key = funcKey(module, className, field.name, isStatic);
				if (isStdResultType(func.retTy, symtab) && resultReturning.indexOf(key) < 0) {
					resultReturning.push(key);
					addUnique(getOrCreateDomains(key), RETHROWN);
				}
				if (func.body != null) {
					bodies.push({key: key, body: func.body});
				}
			case IFKVar(_, _):
		}
	}

	function resolve(symtab:IrSymtab):Void {
		var changed = true;
		while (changed) {
			changed = false;
			var bi = 0;
			while (bi < bodies.length) {
				var entry = bodies[bi];
				var infections:Array<String> = [];
				scanExpr(entry.body, [], infections, symtab);
				var current = getOrCreateDomains(entry.key);
				var ii = 0;
				while (ii < infections.length) {
					var domain = infections[ii];
					if (current.indexOf(domain) < 0) {
						current.push(domain);
						changed = true;
					}
					ii = ii + 1;
				}
				bi = bi + 1;
			}
			var ei = 0;
			while (ei < interfaceEdges.length) {
				var edge = interfaceEdges[ei];
				var from = findDomains(edge.implKey);
				if (from != null && from.length > 0) {
					var to = getOrCreateDomains(edge.ifaceKey);
					var di = 0;
					while (di < from.length) {
						if (to.indexOf(from[di]) < 0) {
							to.push(from[di]);
							changed = true;
						}
						di = di + 1;
					}
				}
				ei = ei + 1;
			}
		}
	}

	function scanExpr(e:IrExpr, absorbed:Array<String>, infections:Array<String>, symtab:IrSymtab):Void {
		switch (e.kind) {
			case ETry(body, catches):
				var caught = absorbed.copy();
				var ci = 0;
				while (ci < catches.length) {
					var domain = classDomainOf(catches[ci].local.ty, symtab);
					if (domain != null && caught.indexOf(domain) < 0) {
						caught.push(domain);
					}
					ci = ci + 1;
				}
				if (hasCatchAll(catches, symtab)) {
					if (caught.indexOf(CATCH_ALL) < 0) {
						caught.push(CATCH_ALL);
					}
				} else {
					addUnique(infections, RETHROWN);
				}
				scanExpr(body, caught, infections, symtab);
				ci = 0;
				while (ci < catches.length) {
					scanExpr(catches[ci].body, absorbed, infections, symtab);
					ci = ci + 1;
				}
			case EThrow(value):
				var domain = classDomainOf(value.ty, symtab);
				if (domain == null) {
					domain = RETHROWN;
				}
				if (absorbed.indexOf(domain) < 0 && absorbed.indexOf(CATCH_ALL) < 0) {
					addUnique(infections, domain);
				}
				scanExpr(value, absorbed, infections, symtab);
			case ECall(fn, args):
				scanCall(fn, absorbed, infections, symtab);
				scanExpr(fn, absorbed, infections, symtab);
				var ai = 0;
				while (ai < args.length) {
					scanExpr(args[ai], absorbed, infections, symtab);
					ai = ai + 1;
				}
			case ENew(classFullName, _, args):
				var cls = symtab.findClass(classFullName);
				var mod = cls != null ? moduleOf(cls.fullName) : moduleOf(classFullName);
				var name = cls != null ? cls.name : shortNameOf(classFullName);
				var ctorDomains = findDomains(funcKey(mod, name, "new", false));
				if (ctorDomains != null) {
					var di = 0;
					while (di < ctorDomains.length) {
						infect(infections, absorbed, ctorDomains[di]);
						di = di + 1;
					}
				}
				var ai = 0;
				while (ai < args.length) {
					scanExpr(args[ai], absorbed, infections, symtab);
					ai = ai + 1;
				}
			case EVar(v, init):
				if (init != null) {
					switch (init.kind) {
						case EFunction(_):
							if (localFunctionIds.indexOf(v.id) < 0) {
								localFunctionIds.push(v.id);
							}
						case _:
					}
					scanExpr(init, absorbed, infections, symtab);
				}
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					scanExpr(stmts[i], absorbed, infections, symtab);
					i = i + 1;
				}
			case EIf(cond, thenBranch, elseBranch):
				scanExpr(cond, absorbed, infections, symtab);
				scanExpr(thenBranch, absorbed, infections, symtab);
				if (elseBranch != null) {
					scanExpr(elseBranch, absorbed, infections, symtab);
				}
			case ERangeFor(_, startExpr, endExpr, body):
				scanExpr(startExpr, absorbed, infections, symtab);
				scanExpr(endExpr, absorbed, infections, symtab);
				scanExpr(body, absorbed, infections, symtab);
			case EWhile(cond, body, _):
				scanExpr(cond, absorbed, infections, symtab);
				scanExpr(body, absorbed, infections, symtab);
			case ESwitch(subject, cases, defaultBody, _):
				scanExpr(subject, absorbed, infections, symtab);
				var ci = 0;
				while (ci < cases.length) {
					var vi = 0;
					while (vi < cases[ci].values.length) {
						scanExpr(cases[ci].values[vi], absorbed, infections, symtab);
						vi = vi + 1;
					}
					scanExpr(cases[ci].body, absorbed, infections, symtab);
					ci = ci + 1;
				}
				if (defaultBody != null) {
					scanExpr(defaultBody, absorbed, infections, symtab);
				}
			case EBinOp(_, lhs, rhs):
				scanExpr(lhs, absorbed, infections, symtab);
				scanExpr(rhs, absorbed, infections, symtab);
			case EUnOp(_, _, operand):
				scanExpr(operand, absorbed, infections, symtab);
			case EArray(target, index):
				scanExpr(target, absorbed, infections, symtab);
				scanExpr(index, absorbed, infections, symtab);
			case EField(target, _, _):
				scanExpr(target, absorbed, infections, symtab);
			case EReturn(value):
				if (value != null) {
					scanExpr(value, absorbed, infections, symtab);
				}
			case ECast(inner, _, _):
				scanExpr(inner, absorbed, infections, symtab);
			case EMeta(_, inner):
				scanExpr(inner, absorbed, infections, symtab);
			case EArrayDecl(elements):
				var i = 0;
				while (i < elements.length) {
					scanExpr(elements[i], absorbed, infections, symtab);
					i = i + 1;
				}
			case EObjectDecl(_, fields):
				var i = 0;
				while (i < fields.length) {
					scanExpr(fields[i].expr, absorbed, infections, symtab);
					i = i + 1;
				}
			case EFunction(func):
				if (func.body != null) {
					scanExpr(func.body, absorbed, infections, symtab);
				}
			case EEnumIndex(inner) | EEnumParameter(inner, _, _, _):
				scanExpr(inner, absorbed, infections, symtab);
			case EConst(_) | ELocal(_) | ETypeExpr(_) | EBreak | EContinue:
		}
	}

	function scanCall(fn:IrExpr, absorbed:Array<String>, infections:Array<String>, symtab:IrSymtab):Void {
		switch (fn.kind) {
			case EField(subj, fieldName, true):
				var targetFullName:Null<String> = switch (subj.kind) {
					case ETypeExpr(fullName): fullName;
					case _:
						switch (IrQueries.follow(subj.ty, symtab)) {
							case TClass(fullName, _) | TInterface(fullName, _): fullName;
							case _: null;
						}
				};
				if (targetFullName != null) {
					var mod = moduleOf(targetFullName);
					var name = shortNameOf(targetFullName);
					if (SwiftTestBinding.isTestPlatformExtern(mod) && fieldName == "raise") {
						infect(infections, absorbed, TEST_FAILURE);
						return;
					}
					if (SwiftTestBinding.isTestExternModule(mod, fieldName)) {
						infect(infections, absorbed, TEST_FAILURE);
						return;
					}
					if ((targetFullName == "std.Fs" || mod == "std.Fs") && THROWING_FS_OPS.indexOf(fieldName) >= 0) {
						infect(infections, absorbed, "std.FsException");
						return;
					}
					if ((targetFullName == "std.Process" || mod == "std.Process") && fieldName == "run") {
						infect(infections, absorbed, "haxe.Exception");
						return;
					}
					var callee = findDomains(routedFuncKey(mod, name, fieldName, true));
					if (callee != null) {
						var di = 0;
						while (di < callee.length) {
							infect(infections, absorbed, callee[di]);
							di = di + 1;
						}
					}
				}
			case EField(subj, fieldName, false):
				if (isStringBufMethodCall(subj, fieldName, symtab)) {
					infect(infections, absorbed, INFECTION_SOURCE);
					return;
				}
				if (isThrowingThunkField(subj.ty, fieldName, symtab)) {
					infect(infections, absorbed, RETHROWN);
				}
				var ownerFullName:Null<String> = switch (IrQueries.follow(IrQueries.unwrapNull(subj.ty, symtab), symtab)) {
					case TClass(fullName, _) | TInterface(fullName, _): fullName;
					case _: null;
				};
				if (ownerFullName != null) {
					var mod = moduleOf(ownerFullName);
					var name = shortNameOf(ownerFullName);
					var callee = findDomains(funcKey(mod, name, fieldName, false));
					if (callee != null) {
						var di = 0;
						while (di < callee.length) {
							infect(infections, absorbed, callee[di]);
							di = di + 1;
						}
					}
				}
			case ELocal(v):
				if (localFunctionIds.indexOf(v.id) < 0 && isThrowingThunk(v.ty, symtab)) {
					infect(infections, absorbed, RETHROWN);
				}
			case _:
		}
	}

	static function isStdResultType(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(IrQueries.unwrapNull(t, symtab), symtab)) {
			case TEnum(fullName, params):
				(fullName == "std.Result" || fullName == "Result") && params.length == 2;
			case _:
				false;
		};
	}

	static function isThrowingThunk(t:Null<IrType>, symtab:IrSymtab):Bool {
		if (t == null) {
			return false;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TFn(args, ret):
				isStdResultType(ret, symtab) || (args.length == 0 && isVoidType(ret, symtab));
			case _:
				false;
		};
	}

	static function isVoidType(t:IrType, symtab:IrSymtab):Bool {
		return switch (IrQueries.follow(t, symtab)) {
			case TVoid: true;
			case TAbstract(fullName, _, _): fullName == "Void" || fullName == "StdTypes.Void";
			case _: false;
		};
	}

	static function isThrowingThunkField(targetTy:Null<IrType>, fieldName:String, symtab:IrSymtab):Bool {
		if (targetTy == null) {
			return false;
		}
		var followed = IrQueries.follow(IrQueries.unwrapNull(targetTy, symtab), symtab);
		return switch (followed) {
			case TClass(fullName, _):
				var cls = symtab.findClass(fullName);
				if (cls == null) {
					false;
				} else {
					var found = false;
					var i = 0;
					while (i < cls.fields.length) {
						var f = cls.fields[i];
						if (!f.isStatic && f.name == fieldName) {
							switch (f.kind) {
								case IFKVar(_, _):
									found = isThrowingThunk(f.ty, symtab);
								case _:
							}
						}
						i = i + 1;
					}
					found;
				}
			case _:
				false;
		};
	}

	static function infect(infections:Array<String>, absorbed:Array<String>, domain:String):Void {
		if (absorbed.indexOf(CATCH_ALL) >= 0) {
			return;
		}
		if (absorbed.indexOf(domain) < 0) {
			addUnique(infections, domain);
		}
	}

	public function routedCallThrows(module:String, className:String, name:String, isStatic:Bool):Bool {
		var routed = routedModule(module, name);
		var cname = routed == module ? className : residentClassName(routed);
		return isThrowing(routed, cname, name, isStatic);
	}

	public function staticCallThrows(cls:IrClassDecl, name:String):Bool {
		var mod = moduleOf(cls.fullName);
		if (SwiftTestBinding.isTestExternModule(mod, name)) {
			return isTestAssertion(name);
		}
		if (mod == "std.UStringPlatform" || SwiftTestBinding.isTestPlatformExtern(mod)) {
			return false;
		}
		if (cls.fullName == "std.Fs" || mod == "std.Fs") {
			return THROWING_FS_OPS.indexOf(name) >= 0;
		}
		if ((cls.fullName == "std.Process" || mod == "std.Process") && name == "run") {
			return true;
		}
		var routed = routedModule(mod, name);
		var cname = routed == mod ? cls.name : residentClassName(routed);
		return isThrowing(routed, cname, name, true);
	}

	public static function isStringBufMethodCall(subj:IrExpr, name:String, symtab:IrSymtab):Bool {
		if (name != "add" && name != "addChar" && name != "toString") {
			return false;
		}
		return switch (IrQueries.follow(subj.ty, symtab)) {
			case TClass(fullName, _): fullName == "std.StringBuf" || fullName == "StringBuf";
			case _: false;
		};
	}

	static function hasCatchAll(catches:Array<IrCatch>, symtab:IrSymtab):Bool {
		var i = 0;
		while (i < catches.length) {
			switch (IrQueries.follow(catches[i].local.ty, symtab)) {
				case TClass(fullName, _) if (fullName == "haxe.Exception"):
					return true;
				case TAbstract(fullName, _, _) if (fullName == "Dynamic"):
					return true;
				case _:
			}
			i = i + 1;
		}
		return false;
	}

	static function classDomainOf(t:Null<IrType>, symtab:IrSymtab):Null<String> {
		if (t == null) {
			return null;
		}
		return switch (IrQueries.follow(t, symtab)) {
			case TClass(fullName, _) | TInterface(fullName, _): fullName;
			case _: null;
		};
	}

	/** Whether a function can throw anything that escapes it. */
	public function isThrowing(module:String, className:Null<String>, name:String, isStatic:Bool):Bool {
		var key = funcKey(module, className, name, isStatic);
		if (resultReturning.indexOf(key) >= 0) {
			return true;
		}
		var set = findDomains(key);
		return set != null && set.length > 0;
	}

	/** Whether a function returns std.Result<T, E> and lowers to throws -> T. */
	public function isResultReturning(module:String, className:Null<String>, name:String, isStatic:Bool):Bool {
		return resultReturning.indexOf(funcKey(module, className, name, isStatic)) >= 0;
	}

	/** Whether a call to the named function needs the `try` marker. */
	public function callThrows(module:String, className:Null<String>, name:String, isStatic:Bool):Bool {
		return isThrowing(module, className, name, isStatic);
	}

	function findDomains(key:String):Null<Array<String>> {
		var i = 0;
		while (i < escaping.length) {
			if (escaping[i].key == key) {
				return escaping[i].domains;
			}
			i = i + 1;
		}
		return null;
	}

	function getOrCreateDomains(key:String):Array<String> {
		var existing = findDomains(key);
		if (existing != null) {
			return existing;
		}
		var fresh:Array<String> = [];
		escaping.push({key: key, domains: fresh});
		return fresh;
	}

	static function addUnique(items:Array<String>, value:String):Void {
		if (items.indexOf(value) < 0) {
			items.push(value);
		}
	}

	static function moduleOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(0, dot);
	}

	static function shortNameOf(fullName:String):String {
		var dot = fullName.lastIndexOf(".");
		return dot < 0 ? fullName : fullName.substr(dot + 1);
	}
}

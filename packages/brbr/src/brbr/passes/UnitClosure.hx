package brbr.passes;

import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrTypes.IrType;
import bir.IrModule.IrModule;
import brbr.ir.IrView;

/**
 * Shared compilation-unit closure helper.
 *
 * A main module with no `@:mainOnly` marker that is transitively reachable
 * only from `@:test` roots (and never from main roots) is reclassified into
 * the tests unit so release builds do not ship test-only support types.
 */
class UnitClosure {
	public static function computeTestUnitModules(
		modules:Array<IrModule>,
		testRoots:Array<String>,
		residentModules:Array<String>
	):Array<String> {
		var result:Array<String> = [];
		if (testRoots.length == 0) {
			return result;
		}
		var typeNames:Array<String> = [];
		var typeMods:Array<String> = [];
		var ti = 0;
		while (ti < modules.length) {
			var mod = modules[ti];
			var di = 0;
			while (di < mod.decls.length) {
				var fullName = switch (mod.decls[di]) {
					case IDClass(cls): cls.fullName;
					case IDInterface(iface): iface.fullName;
					case IDEnum(en): en.fullName;
					case IDTypedef(def): def.fullName;
					case IDAbstract(abs): abs.fullName;
				};
				if (fullName.length > 0 && typeNames.indexOf(fullName) < 0) {
					typeNames.push(fullName);
					typeMods.push(mod.name);
				}
				di = di + 1;
			}
			ti = ti + 1;
		}

		var depNames:Array<String> = [];
		var depLists:Array<Array<String>> = [];
		var mainOnly:Array<String> = [];
		var mi = 0;
		while (mi < modules.length) {
			var mod = modules[mi];
			var deps:Array<String> = [];
			collectModuleDeps(mod, typeNames, typeMods, deps);
			depNames.push(mod.name);
			depLists.push(deps);
			if (moduleHasMainOnly(mod)) {
				mainOnly.push(mod.name);
			}
			mi = mi + 1;
		}

		var i = 0;
		while (i < testRoots.length) {
			if (result.indexOf(testRoots[i]) < 0) {
				result.push(testRoots[i]);
			}
			i = i + 1;
		}

		var testReachable = computeReachable(testRoots, depNames, depLists);

		var mainRoots:Array<String> = [];
		var mj = 0;
		while (mj < modules.length) {
			var modName = modules[mj].name;
			if (result.indexOf(modName) < 0 && residentModules.indexOf(modName) < 0) {
				if (mainOnly.indexOf(modName) >= 0 || testReachable.indexOf(modName) < 0) {
					mainRoots.push(modName);
				}
			}
			mj = mj + 1;
		}
		var mainClosure = computeReachable(mainRoots, depNames, depLists);

		var rk = 0;
		while (rk < modules.length) {
			var modName = modules[rk].name;
			if (result.indexOf(modName) < 0 && residentModules.indexOf(modName) < 0
				&& testReachable.indexOf(modName) >= 0
				&& mainClosure.indexOf(modName) < 0) {
				result.push(modName);
			}
			rk = rk + 1;
		}
		return result;
	}

	static function computeReachable(roots:Array<String>, names:Array<String>, lists:Array<Array<String>>):Array<String> {
		var visited:Array<String> = [];
		var queue:Array<String> = [];
		var i = 0;
		while (i < roots.length) {
			var r = roots[i];
			if (visited.indexOf(r) < 0) {
				visited.push(r);
				queue.push(r);
			}
			i = i + 1;
		}
		var head = 0;
		while (head < queue.length) {
			var cur = queue[head];
			head = head + 1;
			var idx = names.indexOf(cur);
			if (idx < 0) {
				continue;
			}
			var deps = lists[idx];
			var j = 0;
			while (j < deps.length) {
				var d = deps[j];
				if (visited.indexOf(d) < 0) {
					visited.push(d);
					queue.push(d);
				}
				j = j + 1;
			}
		}
		return visited;
	}

	static function moduleHasMainOnly(mod:IrModule):Bool {
		var i = 0;
		while (i < mod.decls.length) {
			var has = switch (mod.decls[i]) {
				case IDClass(cls): IrView.hasMeta(cls.meta, ":mainOnly");
				case IDInterface(iface): IrView.hasMeta(iface.meta, ":mainOnly");
				case IDEnum(en): IrView.hasMeta(en.meta, ":mainOnly");
				case IDTypedef(def): IrView.hasMeta(def.meta, ":mainOnly");
				case IDAbstract(abs): IrView.hasMeta(abs.meta, ":mainOnly");
			};
			if (has) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function addDep(selfMod:String, targetMod:String, out:Array<String>):Void {
		if (targetMod.length == 0 || targetMod == selfMod || out.indexOf(targetMod) >= 0) {
			return;
		}
		out.push(targetMod);
	}

	static function resolveTypeModule(fullName:String, typeNames:Array<String>, typeMods:Array<String>):String {
		var idx = typeNames.indexOf(fullName);
		if (idx >= 0) {
			return typeMods[idx];
		}
		return fullName;
	}

	static function addTypeDep(selfMod:String, fullName:String, typeNames:Array<String>, typeMods:Array<String>, out:Array<String>):Void {
		addDep(selfMod, resolveTypeModule(fullName, typeNames, typeMods), out);
	}

	static function collectModuleDeps(mod:IrModule, typeNames:Array<String>, typeMods:Array<String>, out:Array<String>):Void {
		var ii = 0;
		while (ii < mod.imports.length) {
			addDep(mod.name, mod.imports[ii], out);
			ii = ii + 1;
		}
		var di = 0;
		while (di < mod.decls.length) {
			switch (mod.decls[di]) {
				case IDClass(cls) | IDInterface(cls):
					if (cls.superClass != null) {
						collectTypeDeps(mod.name, cls.superClass, typeNames, typeMods, out);
					}
					var ifi = 0;
					while (ifi < cls.interfaces.length) {
						collectTypeDeps(mod.name, cls.interfaces[ifi], typeNames, typeMods, out);
						ifi = ifi + 1;
					}
					if (cls.ctor != null) {
						collectFieldDeps(mod.name, cls.ctor, typeNames, typeMods, out);
					}
					var fi = 0;
					while (fi < cls.fields.length) {
						collectFieldDeps(mod.name, cls.fields[fi], typeNames, typeMods, out);
						fi = fi + 1;
					}
					var si = 0;
					while (si < cls.statics.length) {
						collectFieldDeps(mod.name, cls.statics[si], typeNames, typeMods, out);
						si = si + 1;
					}
				case IDEnum(en):
					var ci = 0;
					while (ci < en.ctors.length) {
						var ctor = en.ctors[ci];
						collectTypeDeps(mod.name, ctor.ty, typeNames, typeMods, out);
						var ai = 0;
						while (ai < ctor.args.length) {
							collectTypeDeps(mod.name, ctor.args[ai].ty, typeNames, typeMods, out);
							ai = ai + 1;
						}
						ci = ci + 1;
					}
				case IDTypedef(def):
					collectTypeDeps(mod.name, def.target, typeNames, typeMods, out);
				case IDAbstract(abs):
					collectTypeDeps(mod.name, abs.underlying, typeNames, typeMods, out);
					var tpi = 0;
					while (tpi < abs.typeParams.length) {
						var ci = 0;
						while (ci < abs.typeParams[tpi].constraints.length) {
							collectTypeDeps(mod.name, abs.typeParams[tpi].constraints[ci], typeNames, typeMods, out);
							ci = ci + 1;
						}
						tpi = tpi + 1;
					}
					var fti = 0;
					while (fti < abs.fromTypes.length) {
						collectTypeDeps(mod.name, abs.fromTypes[fti], typeNames, typeMods, out);
						fti = fti + 1;
					}
					var tti = 0;
					while (tti < abs.toTypes.length) {
						collectTypeDeps(mod.name, abs.toTypes[tti], typeNames, typeMods, out);
						tti = tti + 1;
					}
					var fi = 0;
					while (fi < abs.fields.length) {
						collectFieldDeps(mod.name, abs.fields[fi], typeNames, typeMods, out);
						fi = fi + 1;
					}
					var si = 0;
					while (si < abs.statics.length) {
						collectFieldDeps(mod.name, abs.statics[si], typeNames, typeMods, out);
						si = si + 1;
					}
			}
			di = di + 1;
		}
	}

	static function collectFieldDeps(selfMod:String, field:IrField, typeNames:Array<String>, typeMods:Array<String>, out:Array<String>):Void {
		collectTypeDeps(selfMod, field.ty, typeNames, typeMods, out);
		if (field.init != null) {
			collectExprDeps(selfMod, field.init, typeNames, typeMods, out);
		}
		switch (field.kind) {
			case IFKMethod(func):
				collectTypeDeps(selfMod, func.retTy, typeNames, typeMods, out);
				var i = 0;
				while (i < func.args.length) {
					collectTypeDeps(selfMod, func.args[i].ty, typeNames, typeMods, out);
					if (func.args[i].defaultExpr != null) {
						collectExprDeps(selfMod, func.args[i].defaultExpr, typeNames, typeMods, out);
					}
					i = i + 1;
				}
				if (func.body != null) {
					collectExprDeps(selfMod, func.body, typeNames, typeMods, out);
				}
			case IFKVar(_, _):
		}
	}

	static function collectExprDeps(selfMod:String, expr:IrExpr, typeNames:Array<String>, typeMods:Array<String>, out:Array<String>):Void {
		collectTypeDeps(selfMod, expr.ty, typeNames, typeMods, out);
		switch (expr.kind) {
			case ETypeExpr(fullName):
				addTypeDep(selfMod, fullName, typeNames, typeMods, out);
			case ENew(fullName, _, args):
				addTypeDep(selfMod, fullName, typeNames, typeMods, out);
				var ai = 0;
				while (ai < args.length) {
					collectExprDeps(selfMod, args[ai], typeNames, typeMods, out);
					ai = ai + 1;
				}
			case _:
				ExprNorm.iterChildren(expr, function(child:IrExpr):Void {
					collectExprDeps(selfMod, child, typeNames, typeMods, out);
				});
		}
	}

	static function collectTypeDeps(selfMod:String, ty:IrType, typeNames:Array<String>, typeMods:Array<String>, out:Array<String>):Void {
		switch (ty) {
			case TClass(fullName, params) | TInterface(fullName, params) | TEnum(fullName, params):
				addTypeDep(selfMod, fullName, typeNames, typeMods, out);
				var i = 0;
				while (i < params.length) {
					collectTypeDeps(selfMod, params[i], typeNames, typeMods, out);
					i = i + 1;
				}
			case TAbstract(fullName, params, underlying):
				addTypeDep(selfMod, fullName, typeNames, typeMods, out);
				var i = 0;
				while (i < params.length) {
					collectTypeDeps(selfMod, params[i], typeNames, typeMods, out);
					i = i + 1;
				}
				if (underlying != null) {
					collectTypeDeps(selfMod, underlying, typeNames, typeMods, out);
				}
			case TTypedef(_, fullName, params, target):
				addTypeDep(selfMod, fullName, typeNames, typeMods, out);
				var i = 0;
				while (i < params.length) {
					collectTypeDeps(selfMod, params[i], typeNames, typeMods, out);
					i = i + 1;
				}
				if (target != null) {
					collectTypeDeps(selfMod, target, typeNames, typeMods, out);
				}
			case TFn(args, ret):
				var i = 0;
				while (i < args.length) {
					collectTypeDeps(selfMod, args[i].ty, typeNames, typeMods, out);
					i = i + 1;
				}
				collectTypeDeps(selfMod, ret, typeNames, typeMods, out);
			case TNull(inner) | TTypeRef(inner):
				collectTypeDeps(selfMod, inner, typeNames, typeMods, out);
			case TAnon(_, fields):
				var i = 0;
				while (i < fields.length) {
					collectTypeDeps(selfMod, fields[i].ty, typeNames, typeMods, out);
					i = i + 1;
				}
			case _:
		}
	}
}

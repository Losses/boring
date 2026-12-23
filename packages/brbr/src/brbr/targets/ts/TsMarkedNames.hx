package brbr.targets.ts;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrField;
import bir.IrModule.IrModule;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.IrTypeUtil;
import brbr.ir.IrView;
import brbr.pipeline.CompileContext;
import brbr.policy.PolicyQueries;

typedef MarkedKeyOwners = {
	key:String,
	owners:Array<String>
}

typedef ModuleNaturalOwner = {
	module:String,
	owner:String
}

typedef ContestedOwnerEntry = {
	key:String,
	owner:String
}

/**
 * Emitted-name resolution for marked statics (features/10) whose natural name
 * at module scope is claimed by more than one declaring class in one Haxe
 * module. TypeScript gives a module file one namespace, so two
 * `export function f` declarations collide (TS2323/TS2393); the class
 * qualifier is the only thing that still tells the declarations apart. P-21
 * rules the target family: a legal natural name wins and every other
 * claimant mangles deterministically, the mangle being the declaring class
 * name plus the member name. Declaration and reference resolve through one
 * function, so a call site and its declaration always agree.
 */
class TsMarkedNames {
	public static final FIELD_MARKER_ERROR:String = "top-level markers on fields accept static final constants only";

	final contestedOwners:Array<ContestedOwnerEntry>;

	public function new() {
		this.contestedOwners = [];
	}

	public function reset():Void {
		while (contestedOwners.length > 0) {
			contestedOwners.pop();
		}
	}

	public static function isTopLevel(field:IrField):Bool {
		return IrView.hasMeta(field.meta, ":topLevel");
	}

	public static function isExtension(field:IrField):Bool {
		return IrView.hasMeta(field.meta, ":extension");
	}

	public static function isMarked(field:IrField):Bool {
		return isTopLevel(field) || isExtension(field);
	}

	/**
	 * Pre-scan every emitted class before lowering and record the names
	 * at module scope that more than one class claims.
	 */
	public function scan(modules:Array<IrModule>, view:IrView, ctx:CompileContext):Void {
		reset();
		var ownersByKey:Array<MarkedKeyOwners> = [];
		var moduleNaturalOwners:Array<ModuleNaturalOwner> = [];

		var mi = 0;
		while (mi < modules.length) {
			var mod = modules[mi];
			var di = 0;
			while (di < mod.decls.length) {
				switch (mod.decls[di]) {
					case IDClass(cls):
						if (!emits(mod.name, cls, view, ctx)) {
							di = di + 1;
							continue;
						}
						var marked:Array<String> = [];
						var si = 0;
						while (si < cls.statics.length) {
							if (isMarked(cls.statics[si])) {
								marked.push(cls.statics[si].name);
							}
							si = si + 1;
						}
						if (marked.length == 0) {
							di = di + 1;
							continue;
						}
						if (moduleBase(mod.name) == cls.name) {
							setModuleNaturalOwner(moduleNaturalOwners, mod.name, cls.name);
						}
						var ni = 0;
						while (ni < marked.length) {
							var key = mod.name + "::" + marked[ni];
							addOwner(ownersByKey, key, cls.name);
							ni = ni + 1;
						}
					case IDInterface(_), IDEnum(_), IDAbstract(_), IDTypedef(_):
				}
				di = di + 1;
			}
			mi = mi + 1;
		}

		var ki = 0;
		while (ki < ownersByKey.length) {
			var entry = ownersByKey[ki];
			if (entry.owners.length >= 2) {
				sortStrings(entry.owners);
				var modName = entry.key.substr(0, entry.key.lastIndexOf("::"));
				var winner = findModuleNaturalOwner(moduleNaturalOwners, modName);
				if (winner == null || entry.owners.indexOf(winner) < 0) {
					winner = entry.owners[0];
				}
				contestedOwners.push({key: entry.key, owner: winner});
			}
			ki = ki + 1;
		}
	}

	/**
	 * The emitted name of one marked static at module scope: the natural member
	 * name while the module's marked names are unique, the declaring class
	 * name plus the member name for every claimant but the natural owner once
	 * two classes claim the same name.
	 */
	public function emittedName(module:String, owner:String, name:String):String {
		var key = module + "::" + name;
		var i = 0;
		while (i < contestedOwners.length) {
			if (contestedOwners[i].key == key) {
				return contestedOwners[i].owner == owner ? name : owner + "_" + name;
			}
			i = i + 1;
		}
		return name;
	}

	/** Whether one class reaches the emitted tree, mirroring classDecl. */
	static function emits(moduleName:String, cls:IrClassDecl, view:IrView, ctx:CompileContext):Bool {
		if (IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.EXTERN)
			|| IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.INTERFACE)
			|| IrTypeUtil.hasFlag(cls.metaFlags, DeclMetaFlags.VALUE_TYPE)) {
			return false;
		}
		var pos = view.getPosInfos(cls.span);
		return TsImports.isResidentModule(moduleName)
			|| TsImports.isGuaranteedStdModule(moduleName)
			|| ctx.target.sourceRoots.length == 0
			|| PolicyQueries.inSourceScope(pos.file, ctx.target.sourceRoots);
	}

	static function moduleBase(module:String):String {
		var dot = module.lastIndexOf(".");
		return dot < 0 ? module : module.substr(dot + 1);
	}

	static function addOwner(list:Array<MarkedKeyOwners>, key:String, owner:String):Void {
		var i = 0;
		while (i < list.length) {
			if (list[i].key == key) {
				if (list[i].owners.indexOf(owner) < 0) {
					list[i].owners.push(owner);
				}
				return;
			}
			i = i + 1;
		}
		list.push({key: key, owners: [owner]});
	}

	static function setModuleNaturalOwner(list:Array<ModuleNaturalOwner>, module:String, owner:String):Void {
		var i = 0;
		while (i < list.length) {
			if (list[i].module == module) {
				list[i].owner = owner;
				return;
			}
			i = i + 1;
		}
		list.push({module: module, owner: owner});
	}

	static function findModuleNaturalOwner(list:Array<ModuleNaturalOwner>, module:String):Null<String> {
		var i = 0;
		while (i < list.length) {
			if (list[i].module == module) {
				return list[i].owner;
			}
			i = i + 1;
		}
		return null;
	}

	static function sortStrings(items:Array<String>):Void {
		var a = 1;
		while (a < items.length) {
			var cur = items[a];
			var b = a - 1;
			while (b >= 0 && items[b] > cur) {
				items[b + 1] = items[b];
				b = b - 1;
			}
			items[b + 1] = cur;
			a = a + 1;
		}
	}
}

package brbr.ir;

import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrModule.IrSymbolEntry;
import bir.IrModule.IrSymtab;
import bir.IrQueries;
import bir.IrTypes.CastKind;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrType;

/**
 * Resolved source position replacing Context.getPosInfos().
 */
typedef SourcePosInfo = {
	file:String,
	min:Int,
	max:Int,
	line:Int,
	col:Int
}

/**
 * Read-only convenience facade and symbol/module index over a loaded
 * `bir.IrProgram` and `bir.IrSymtab`.
 *
 * Replaces macro-time `Context.follow`, `Context.getType`,
 * `Context.getModule`, and `Context.getPosInfos` with pure stateless queries
 * backed by sorted Arrays (zero `haxe.ds.Map`, zero `haxe.macro.*`).
 */
class IrView {
	public var program:IrProgram;
	public final symtab:IrSymtab;
	var fileIdxs:Array<Int>;
	var filePaths:Array<String>;

	public function new(program:IrProgram) {
		this.program = program;
		this.symtab = IrSymtab.fromProgram(program);
		this.fileIdxs = [];
		this.filePaths = [];
		var i = 0;
		while (i < program.modules.length) {
			this.fileIdxs.push(program.modules[i].fileIdx);
			this.filePaths.push(program.modules[i].filePath);
			i = i + 1;
		}
	}

	/** Follows named typedef aliases without erasing nominal identity from the original IrType. */
	public function follow(ty:IrType):IrType {
		return IrQueries.follow(ty, symtab);
	}

	/** Follows typedef aliases and abstracts down to their underlying representation. */
	public function followWithAbstracts(ty:IrType):IrType {
		return IrQueries.followWithAbstracts(ty, symtab);
	}

	/** Strips outer Null<T> wrappers. */
	public function unwrapNull(ty:IrType):IrType {
		return IrQueries.unwrapNull(ty, symtab);
	}

	/** Returns true when the type is directly nullable (Null<T>). */
	public function isNullable(ty:IrType):Bool {
		return IrQueries.isNullable(ty, symtab);
	}

	/** Stateless assignability check replacing Context.unify. */
	public function isAssignableTo(from:IrType, to:IrType):Bool {
		return IrQueries.isAssignableTo(from, to, symtab);
	}

	/** Delegates directly to bir.IrQueries.structUnifiesWith. */
	public function structUnifiesWith(litFields:Array<IrAnonField>, targetFields:Array<IrAnonField>):Bool {
		return IrQueries.structUnifiesWith(litFields, targetFields, symtab);
	}

	/** Classifies a cast expression into CastKind without Context.unify. */
	public function classifyCast(innerTy:IrType, targetTy:IrType, isArrayBoundary:Bool):CastKind {
		return IrQueries.classifyCast(innerTy, targetTy, isArrayBoundary, symtab);
	}

	/** Looks up a symbol entry by fully qualified name (replaces Context.getType). */
	public function getType(fullName:String):Null<IrSymbolEntry> {
		return symtab.findByName(fullName);
	}

	/** Looks up a symbol entry by numeric typeId. */
	public function getTypeById(typeId:Int):Null<IrSymbolEntry> {
		return symtab.findByTypeId(typeId);
	}

	/** Looks up a class or interface declaration by fully qualified name. */
	public function getClass(fullName:String):Null<IrClassDecl> {
		return symtab.findClass(fullName);
	}

	/** Looks up an enum declaration by fully qualified name. */
	public function getEnum(fullName:String):Null<IrEnumDecl> {
		return symtab.findEnum(fullName);
	}

	/** Looks up an abstract declaration by fully qualified name. */
	public function getAbstract(fullName:String):Null<IrAbstractDecl> {
		return symtab.findAbstract(fullName);
	}

	/** Looks up a typedef declaration by fully qualified name. */
	public function getTypedef(fullName:String):Null<IrTypedefDecl> {
		return symtab.findTypedef(fullName);
	}

	/** Looks up a module by name (replaces Context.getModule). */
	public function getModule(moduleName:String):Null<IrModule> {
		var i = 0;
		while (i < program.modules.length) {
			if (program.modules[i].name == moduleName) {
				return program.modules[i];
			}
			i = i + 1;
		}
		return null;
	}

	/** Lists all declarations belonging to a module in deterministic declOrder. */
	public function getModuleDecls(moduleName:String):Array<IrTypeDecl> {
		var mod = getModule(moduleName);
		if (mod == null) {
			return [];
		}
		return mod.decls.copy();
	}

	/** Looks up a static DATA table by name within a specific module. */
	public function getModuleDataTable(moduleName:String, name:String):Null<IrDataTable> {
		var mod = getModule(moduleName);
		if (mod == null) {
			return null;
		}
		var ti = 0;
		while (ti < mod.dataTables.length) {
			if (mod.dataTables[ti].name == name) {
				return mod.dataTables[ti];
			}
			ti = ti + 1;
		}
		return null;
	}

	/** Looks up a static DATA table by name across all modules. */
	public function getDataTable(name:String):Null<IrDataTable> {
		var mi = 0;
		while (mi < program.modules.length) {
			var tables = program.modules[mi].dataTables;
			var ti = 0;
			while (ti < tables.length) {
				if (tables[ti].name == name) {
					return tables[ti];
				}
				ti = ti + 1;
			}
			mi = mi + 1;
		}
		return null;
	}

	/** Resolves an IrSpan to file/min/max/line/col (replaces Context.getPosInfos). */
	public function getPosInfos(span:IrSpan):SourcePosInfo {
		var file = "";
		var i = 0;
		while (i < fileIdxs.length) {
			if (fileIdxs[i] == span.fileIdx) {
				file = filePaths[i];
				break;
			}
			i = i + 1;
		}
		return {
			file: file,
			min: span.start,
			max: span.end,
			line: span.line,
			col: span.col
		};
	}

	/** Returns the source span of a declared symbol, or null when missing. */
	public function sourcePosOf(fullName:String):Null<IrSpan> {
		return IrQueries.sourcePosOf(symtab, fullName);
	}

	/** Lists all declarations in all modules sorted by (moduleIndex, declOrder). */
	public function allDeclsInOrder():Array<IrSymbolEntry> {
		var out:Array<IrSymbolEntry> = [];
		var i = 0;
		while (i < symtab.entries.length) {
			out.push(symtab.entries[i]);
			i = i + 1;
		}
		return out;
	}

	/** Returns true if a metadata array contains an annotation with the given name. */
	public static function hasMeta(meta:Array<IrMetaEntry>, name:String):Bool {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	/** Returns the first metadata entry matching name, or null. */
	public static function findMeta(meta:Array<IrMetaEntry>, name:String):Null<IrMetaEntry> {
		var i = 0;
		while (i < meta.length) {
			if (meta[i].name == name) {
				return meta[i];
			}
			i = i + 1;
		}
		return null;
	}

	/** Builds a canonical IrType for a declaration entry's own nominal reference. */
	public static function symbolType(entry:IrSymbolEntry):IrType {
		return switch (entry.decl) {
			case IDClass(d): TClass(d.fullName, []);
			case IDInterface(d): TInterface(d.fullName, []);
			case IDEnum(d): TEnum(d.fullName, []);
			case IDAbstract(d): TAbstract(d.fullName, [], d.underlying);
			case IDTypedef(d): TTypedef(d.typeId, d.fullName, [], d.target);
		};
	}
}

package bir;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;

import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;
import bir.IrTypes.ResultEscapeKind;

/**
 * Value kinds stored in the .bir DATA section (static tables such as
 * DataTables and GraphemeData).
 */
enum IrDataKind {
	DKInts;
	DKStrings;
	DKFloats;
	DKBytes;
}

/**
 * Named static table entry in the .bir DATA section.
 */
typedef IrDataTable = {
	name:String,
	kind:IrDataKind,
	intValues:Array<Int>,
	stringValues:Array<String>,
	floatValues:Array<String>,
	byteValues:Array<Int>,
	declOrder:Int
}

/**
 * Single .bir module unit containing declarations, imports, and static DATA tables.
 */
typedef IrModule = {
	name:String,
	fileIdx:Int,
	filePath:String,
	imports:Array<String>,
	decls:Array<IrTypeDecl>,
	dataTables:Array<IrDataTable>,
	span:IrSpan
}

/**
 * Complete multi-module .bir program.
 */
typedef IrProgram = {
	formatVersion:Int,
	modules:Array<IrModule>,
	mainModule:Null<String>,
	mainType:Null<String>,
	?ownership:OwnershipKind,
	?resultEscape:ResultEscapeKind,
	?nonEscapingMut:Bool,
	?containsCowContainer:Bool,
	?originTag:RecordOriginTag
}

/**
 * Symbol table entry mapping a typeId and fullName to its declaration.
 */
typedef IrSymbolEntry = {
	typeId:Int,
	fullName:String,
	moduleName:String,
	decl:IrTypeDecl,
	declOrder:Int,
	span:IrSpan
}

/**
 * Read-only symbol table built from an IrModule or IrProgram.
 * Uses plain sorted/indexed Arrays so packages/bir has zero Map dependencies.
 */
class IrSymtab {
	public final entries:Array<IrSymbolEntry>;
	public final dataTableNames:Array<String>;

	public function new(entries:Array<IrSymbolEntry>, dataTableNames:Array<String>) {
		this.entries = entries;
		this.dataTableNames = dataTableNames;
	}

	public static function fromModule(mod:IrModule):IrSymtab {
		var entries:Array<IrSymbolEntry> = [];
		var dataNames:Array<String> = [];
		appendModule(mod, entries, dataNames);
		return new IrSymtab(entries, dataNames);
	}

	public static function fromProgram(prog:IrProgram):IrSymtab {
		var entries:Array<IrSymbolEntry> = [];
		var dataNames:Array<String> = [];
		var i = 0;
		while (i < prog.modules.length) {
			appendModule(prog.modules[i], entries, dataNames);
			i = i + 1;
		}
		return new IrSymtab(entries, dataNames);
	}

	static function appendModule(mod:IrModule, entries:Array<IrSymbolEntry>, dataNames:Array<String>):Void {
		var i = 0;
		while (i < mod.decls.length) {
			var decl = mod.decls[i];
			switch (decl) {
				case IDClass(d):
					entries.push({
						typeId: d.typeId,
						fullName: d.fullName,
						moduleName: mod.name,
						decl: decl,
						declOrder: d.declOrder,
						span: d.span
					});
				case IDInterface(d):
					entries.push({
						typeId: d.typeId,
						fullName: d.fullName,
						moduleName: mod.name,
						decl: decl,
						declOrder: d.declOrder,
						span: d.span
					});
				case IDEnum(d):
					entries.push({
						typeId: d.typeId,
						fullName: d.fullName,
						moduleName: mod.name,
						decl: decl,
						declOrder: d.declOrder,
						span: d.span
					});
				case IDAbstract(d):
					entries.push({
						typeId: d.typeId,
						fullName: d.fullName,
						moduleName: mod.name,
						decl: decl,
						declOrder: d.declOrder,
						span: d.span
					});
				case IDTypedef(d):
					entries.push({
						typeId: d.typeId,
						fullName: d.fullName,
						moduleName: mod.name,
						decl: decl,
						declOrder: d.declOrder,
						span: d.span
					});
			}
			i = i + 1;
		}
		var j = 0;
		while (j < mod.dataTables.length) {
			dataNames.push(mod.dataTables[j].name);
			j = j + 1;
		}
	}

	public function hasByName(fullName:String):Bool {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].fullName == fullName) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	public function findByName(fullName:String):Null<IrSymbolEntry> {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].fullName == fullName) {
				return entries[i];
			}
			i = i + 1;
		}
		return null;
	}

	public function findByTypeId(typeId:Int):Null<IrSymbolEntry> {
		var i = 0;
		while (i < entries.length) {
			if (entries[i].typeId == typeId) {
				return entries[i];
			}
			i = i + 1;
		}
		return null;
	}

	public function findClass(fullName:String):Null<IrClassDecl> {
		var entry = findByName(fullName);
		if (entry == null) {
			return null;
		}
		return switch (entry.decl) {
			case IDClass(d): d;
			case IDInterface(d): d;
			case IDEnum(_), IDAbstract(_), IDTypedef(_): null;
		};
	}

	public function findEnum(fullName:String):Null<IrEnumDecl> {
		var entry = findByName(fullName);
		if (entry == null) {
			return null;
		}
		return switch (entry.decl) {
			case IDEnum(d): d;
			case IDClass(_), IDInterface(_), IDAbstract(_), IDTypedef(_): null;
		};
	}

	public function findAbstract(fullName:String):Null<IrAbstractDecl> {
		var entry = findByName(fullName);
		if (entry == null) {
			return null;
		}
		return switch (entry.decl) {
			case IDAbstract(d): d;
			case IDClass(_), IDInterface(_), IDEnum(_), IDTypedef(_): null;
		};
	}

	public function findTypedef(fullName:String):Null<IrTypedefDecl> {
		var entry = findByName(fullName);
		if (entry == null) {
			return null;
		}
		return switch (entry.decl) {
			case IDTypedef(d): d;
			case IDClass(_), IDInterface(_), IDEnum(_), IDAbstract(_): null;
		};
	}

	public function hasDataTable(name:String):Bool {
		var i = 0;
		while (i < dataTableNames.length) {
			if (dataTableNames[i] == name) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}
}

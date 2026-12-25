package bir;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrAst.IrSpan;
import bir.IrAst.IrTypeDecl;

import bir.IrTypes.BirResult;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;
import bir.IrTypes.ResultEscapeKind;
import haxe.crypto.Sha256;
import haxe.io.Bytes;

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
	declOrder:Int,
	?tableId:Int,
	?chunkSize:Int,
	?isExported:Bool,
	?sha256Prefix16:Bytes
}

/**
 * Digest entry for an exported DATA table contributing to module signatureHash.
 */
typedef IrExportedDataDigest = {
	?tableId:Int,
	name:String,
	sha256Prefix16:Bytes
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

/**
 * Chunking, digest, and hex utilities for IrDataTable (DATA 0x0005).
 */
class IrDataTableUtil {
	public static inline var SHA256_PREFIX_BYTES:Int = 16;

	public static function elementCount(dt:IrDataTable):Int {
		return switch (dt.kind) {
			case DKInts: dt.intValues.length;
			case DKStrings: dt.stringValues.length;
			case DKFloats: dt.floatValues.length;
			case DKBytes: dt.byteValues.length;
		};
	}

	public static function effectiveChunkSize(dt:IrDataTable):Int {
		if (dt.chunkSize != null && dt.chunkSize > 0) {
			return dt.chunkSize;
		}
		var count = elementCount(dt);
		return count > 0 ? count : 1;
	}

	public static function chunkCount(dt:IrDataTable):Int {
		var count = elementCount(dt);
		if (count == 0) {
			return 0;
		}
		var cs = effectiveChunkSize(dt);
		return Std.int((count - 1) / cs) + 1;
	}

	public static function getByteChunk(dt:IrDataTable, chunkIndex:Int):Array<Int> {
		var out:Array<Int> = [];
		var total = dt.byteValues.length;
		if (chunkIndex < 0 || total == 0) {
			return out;
		}
		var cs = effectiveChunkSize(dt);
		var start = chunkIndex * cs;
		if (start < 0 || start >= total) {
			return out;
		}
		var end = (cs > total - start) ? total : start + cs;
		var i = start;
		while (i < end) {
			out.push(dt.byteValues[i]);
			i = i + 1;
		}
		return out;
	}

	public static function getIntChunk(dt:IrDataTable, chunkIndex:Int):Array<Int> {
		var out:Array<Int> = [];
		var total = dt.intValues.length;
		if (chunkIndex < 0 || total == 0) {
			return out;
		}
		var cs = effectiveChunkSize(dt);
		var start = chunkIndex * cs;
		if (start < 0 || start >= total) {
			return out;
		}
		var end = (cs > total - start) ? total : start + cs;
		var i = start;
		while (i < end) {
			out.push(dt.intValues[i]);
			i = i + 1;
		}
		return out;
	}

	public static function getStringChunk(dt:IrDataTable, chunkIndex:Int):Array<String> {
		var out:Array<String> = [];
		var total = dt.stringValues.length;
		if (chunkIndex < 0 || total == 0) {
			return out;
		}
		var cs = effectiveChunkSize(dt);
		var start = chunkIndex * cs;
		if (start < 0 || start >= total) {
			return out;
		}
		var end = (cs > total - start) ? total : start + cs;
		var i = start;
		while (i < end) {
			out.push(dt.stringValues[i]);
			i = i + 1;
		}
		return out;
	}

	public static function getFloatChunk(dt:IrDataTable, chunkIndex:Int):Array<String> {
		var out:Array<String> = [];
		var total = dt.floatValues.length;
		if (chunkIndex < 0 || total == 0) {
			return out;
		}
		var cs = effectiveChunkSize(dt);
		var start = chunkIndex * cs;
		if (start < 0 || start >= total) {
			return out;
		}
		var end = (cs > total - start) ? total : start + cs;
		var i = start;
		while (i < end) {
			out.push(dt.floatValues[i]);
			i = i + 1;
		}
		return out;
	}

	public static function forEachByteChunk(dt:IrDataTable, fn:Int->Array<Int>->Void):Void {
		if (dt.kind != DKBytes) {
			return;
		}
		var n = chunkCount(dt);
		var i = 0;
		while (i < n) {
			fn(i, getByteChunk(dt, i));
			i = i + 1;
		}
	}

	public static function payloadBytes(dt:IrDataTable):Bytes {
		switch (dt.kind) {
			case DKBytes:
				var out = Bytes.alloc(dt.byteValues.length);
				var i = 0;
				while (i < dt.byteValues.length) {
					out.set(i, dt.byteValues[i] & 0xFF);
					i = i + 1;
				}
				return out;
			case DKInts:
				var out = Bytes.alloc(dt.intValues.length * 4);
				var i = 0;
				while (i < dt.intValues.length) {
					var v = dt.intValues[i];
					var off = i * 4;
					out.set(off, v & 0xFF);
					out.set(off + 1, (v >>> 8) & 0xFF);
					out.set(off + 2, (v >>> 16) & 0xFF);
					out.set(off + 3, (v >>> 24) & 0xFF);
					i = i + 1;
				}
				return out;
			case DKStrings:
				return encodeStringArrayPayload(dt.stringValues);
			case DKFloats:
				return encodeStringArrayPayload(dt.floatValues);
		}
	}

	static function encodeStringArrayPayload(items:Array<String>):Bytes {
		var chunks:Array<Bytes> = [];
		var total = 0;
		var i = 0;
		while (i < items.length) {
			var b = Bytes.ofString(items[i]);
			chunks.push(b);
			total = total + 4 + b.length;
			i = i + 1;
		}
		var out = Bytes.alloc(total);
		var pos = 0;
		var j = 0;
		while (j < chunks.length) {
			var cb = chunks[j];
			var len = cb.length;
			out.set(pos, len & 0xFF);
			out.set(pos + 1, (len >>> 8) & 0xFF);
			out.set(pos + 2, (len >>> 16) & 0xFF);
			out.set(pos + 3, (len >>> 24) & 0xFF);
			out.blit(pos + 4, cb, 0, len);
			pos = pos + 4 + len;
			j = j + 1;
		}
		return out;
	}

	public static function computeSha256Prefix16(dt:IrDataTable):Bytes {
		var full = Sha256.make(payloadBytes(dt));
		var prefix = Bytes.alloc(SHA256_PREFIX_BYTES);
		prefix.blit(0, full, 0, SHA256_PREFIX_BYTES);
		return prefix;
	}

	public static function bytesEqual(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) {
			return false;
		}
		var i = 0;
		while (i < a.length) {
			if (a.get(i) != b.get(i)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	public static function bytesToHex(b:Bytes):String {
		var digits = "0123456789abcdef";
		var parts:Array<String> = [];
		var i = 0;
		while (i < b.length) {
			var v = b.get(i);
			parts.push(digits.charAt((v >>> 4) & 0xF));
			parts.push(digits.charAt(v & 0xF));
			i = i + 1;
		}
		return parts.join("");
	}

	public static function hexToBytes(hex:String):BirResult<Bytes, String> {
		if ((hex.length & 1) != 0) {
			return Err("odd-length hex string for sha256Prefix16: " + Std.string(hex.length));
		}
		var out = Bytes.alloc(Std.int(hex.length / 2));
		var i = 0;
		while (i < out.length) {
			var hi = hexNibble(hex.charCodeAt(i * 2));
			var lo = hexNibble(hex.charCodeAt(i * 2 + 1));
			if (hi < 0 || lo < 0) {
				return Err("invalid hex digit in sha256Prefix16");
			}
			out.set(i, (hi << 4) | lo);
			i = i + 1;
		}
		return Ok(out);
	}

	static function hexNibble(code:Null<Int>):Int {
		if (code == null) {
			return -1;
		}
		var c:Int = code;
		if (c >= 48 && c <= 57) return c - 48;
		if (c >= 97 && c <= 102) return c - 87;
		if (c >= 65 && c <= 70) return c - 55;
		return -1;
	}

	public static function exportedTableDigests(tables:Array<IrDataTable>):Array<IrExportedDataDigest> {
		var out:Array<IrExportedDataDigest> = [];
		var i = 0;
		while (i < tables.length) {
			var dt = tables[i];
			if (dt.isExported == true) {
				var digest = dt.sha256Prefix16 != null ? dt.sha256Prefix16 : computeSha256Prefix16(dt);
				out.push({
					tableId: dt.tableId,
					name: dt.name,
					sha256Prefix16: digest
				});
			}
			i = i + 1;
		}
		return out;
	}
}

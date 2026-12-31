package bir;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrDeferEntryDesc;
import bir.IrAst.IrDeferStackDesc;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFlowFrameDesc;
import bir.IrAst.IrFunc;
import bir.IrAst.IrMetaEntry;
import bir.IrAst.IrObjectField;
import bir.IrAst.IrSpan;
import bir.IrAst.IrSwitchCase;
import bir.IrAst.IrTypeDecl;
import bir.IrAst.IrUnOp;
import bir.IrAst.IrVar;
import bir.IrAst.IrAbstractDecl;
import bir.IrAst.IrTypedefDecl;
import bir.IrModule.IrDataKind;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrDataTableUtil;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.BirResult;
import bir.IrTypes.CastKind;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrAnonField;
import bir.IrTypes.IrFnArg;
import bir.IrTypes.IrType;
import bir.IrTypes.IrTypeParamInfo;
import bir.IrTypes.IrTypeUtil;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;
import bir.IrTypes.ReprRole;
import bir.IrTypes.ResultEscapeKind;
import bir.IrTypes.UseMode;

/**
 * Flat Int-indexed JSON arena used internally by BirCodec so decoding and
 * encoding never clone recursive JSON subtrees across value-semantic targets
 * (e.g., Rust). Passed by reference; every node handle is a 4-byte Copy Int.
 */
private class JsonArena {
	// Node kind tags: 0=null, 1=bool, 2=int, 3=str, 4=arr, 5=obj.

	public var kinds:Array<Int>;
	public var bools:Array<Bool>;
	public var ints:Array<Int>;
	public var strs:Array<String>;
	public var starts:Array<Int>;
	public var lens:Array<Int>;
	public var arrItems:Array<Int>;
	public var objKeys:Array<String>;
	public var objVals:Array<Int>;

	public function new() {
		kinds = [];
		bools = [];
		ints = [];
		strs = [];
		starts = [];
		lens = [];
		arrItems = [];
		objKeys = [];
		objVals = [];
	}

	public function addNull():Int {
		var id = kinds.length;
		kinds.push(0);
		bools.push(false);
		ints.push(0);
		strs.push("");
		starts.push(0);
		lens.push(0);
		return id;
	}

	public function addBool(v:Bool):Int {
		var id = kinds.length;
		kinds.push(1);
		bools.push(v);
		ints.push(0);
		strs.push("");
		starts.push(0);
		lens.push(0);
		return id;
	}

	public function addInt(v:Int):Int {
		var id = kinds.length;
		kinds.push(2);
		bools.push(false);
		ints.push(v);
		strs.push("");
		starts.push(0);
		lens.push(0);
		return id;
	}

	public function addStr(v:String):Int {
		var id = kinds.length;
		kinds.push(3);
		bools.push(false);
		ints.push(0);
		strs.push(v);
		starts.push(0);
		lens.push(0);
		return id;
	}

	public function addArr(items:Array<Int>):Int {
		var start = arrItems.length;
		var i = 0;
		while (i < items.length) {
			arrItems.push(items[i]);
			i = i + 1;
		}
		var id = kinds.length;
		kinds.push(4);
		bools.push(false);
		ints.push(0);
		strs.push("");
		starts.push(start);
		lens.push(items.length);
		return id;
	}

	public function addObj(keys:Array<String>, vals:Array<Int>):Int {
		var start = objKeys.length;
		var i = 0;
		while (i < keys.length) {
			objKeys.push(keys[i]);
			objVals.push(vals[i]);
			i = i + 1;
		}
		var id = kinds.length;
		kinds.push(5);
		bools.push(false);
		ints.push(0);
		strs.push("");
		starts.push(start);
		lens.push(keys.length);
		return id;
	}
}

/**
 * Deterministic canonical JSONL encoder and decoder for .bir programs and modules.
 * Format: one JSON object per line with a leading "rec" tag:
 *   header -> module -> decl* -> data* -> end
 */
class BirCodec {
	public static inline var FORMAT_TAG:String = "bir-jsonl";
	public static inline var FORMAT_VERSION:Int = 1;

	public static function encodeModule(mod:IrModule):String {
		var prog:IrProgram = {
			formatVersion: FORMAT_VERSION,
			modules: [mod],
			mainModule: null,
			mainType: null
		};
		return encodeProgram(prog);
	}

	public static function decodeModule(jsonl:String):BirResult<IrModule, String> {
		return switch (decodeProgram(jsonl)) {
			case Err(msg): Err(msg);
			case Ok(prog):
				if (prog.modules.length != 1) {
					Err("expected exactly 1 module in JSONL, got " + Std.string(prog.modules.length));
				} else {
					Ok(prog.modules[0]);
				}
		};
	}

	public static function encodeProgram(prog:IrProgram):String {
		var lines:Array<String> = [];
		var declCount = 0;
		var dataCount = 0;

		var ha = new JsonArena();
		var hKeys:Array<String> = ["rec", "format", "version", "mainModule", "mainType"];
		var hVals:Array<Int> = [
			ha.addStr("header"),
			ha.addStr(FORMAT_TAG),
			ha.addInt(prog.formatVersion),
			optStr(ha, prog.mainModule),
			optStr(ha, prog.mainType)
		];
		if (prog.ownership != null) {
			hKeys.push("ownership");
			hVals.push(ha.addStr(IrTypeUtil.ownershipToString(prog.ownership)));
		}
		if (prog.resultEscape != null) {
			hKeys.push("resultEscape");
			hVals.push(ha.addStr(IrTypeUtil.resultEscapeToString(prog.resultEscape)));
		}
		if (prog.nonEscapingMut != null) {
			hKeys.push("nonEscapingMut");
			hVals.push(ha.addBool(prog.nonEscapingMut));
		}
		if (prog.containsCowContainer != null) {
			hKeys.push("containsCowContainer");
			hVals.push(ha.addBool(prog.containsCowContainer));
		}
		if (prog.originTag != null) {
			hKeys.push("originTag");
			hVals.push(ha.addStr(IrTypeUtil.recordOriginTagToString(prog.originTag)));
		}
		lines.push(stringify(ha, ha.addObj(hKeys, hVals)));

		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var ma = new JsonArena();
			var mKeys:Array<String> = ["rec", "name", "fileIdx", "filePath", "imports", "span"];
			var mVals:Array<Int> = [
				ma.addStr("module"),
				ma.addStr(mod.name),
				ma.addInt(mod.fileIdx),
				ma.addStr(mod.filePath),
				strArray(ma, mod.imports),
				encSpan(ma, mod.span)
			];
			lines.push(stringify(ma, ma.addObj(mKeys, mVals)));

			var di = 0;
			while (di < mod.decls.length) {
				var da = new JsonArena();
				var dKeys:Array<String> = ["rec", "module", "decl"];
				var dVals:Array<Int> = [
					da.addStr("decl"),
					da.addStr(mod.name),
					encDecl(da, mod.decls[di])
				];
				lines.push(stringify(da, da.addObj(dKeys, dVals)));
				declCount = declCount + 1;
				di = di + 1;
			}

			var ti = 0;
			while (ti < mod.dataTables.length) {
				var ta = new JsonArena();
				var tKeys:Array<String> = ["rec", "module", "table"];
				var tVals:Array<Int> = [
					ta.addStr("data"),
					ta.addStr(mod.name),
					encDataTable(ta, mod.dataTables[ti])
				];
				lines.push(stringify(ta, ta.addObj(tKeys, tVals)));
				dataCount = dataCount + 1;
				ti = ti + 1;
			}
			mi = mi + 1;
		}

		var ea = new JsonArena();
		var eKeys:Array<String> = ["rec", "moduleCount", "declCount", "dataTableCount"];
		var eVals:Array<Int> = [
			ea.addStr("end"),
			ea.addInt(prog.modules.length),
			ea.addInt(declCount),
			ea.addInt(dataCount)
		];
		lines.push(stringify(ea, ea.addObj(eKeys, eVals)));

		return lines.join("\n") + "\n";
	}

	public static function newProgramDecoder():BirStreamDecoder {
		return new BirStreamDecoder();
	}

	public static function decodeProgram(jsonl:String):BirResult<IrProgram, String> {
		var dec = new BirStreamDecoder();
		var start = 0;
		var len = jsonl.length;
		while (start <= len) {
			var nl = jsonl.indexOf("\n", start);
			var line:String;
			if (nl < 0) {
				line = jsonl.substring(start, len);
				start = len + 1;
			} else {
				line = jsonl.substring(start, nl);
				start = nl + 1;
			}
			switch (dec.feedLine(line)) {
				case Err(msg): return Err(msg);
				case Ok(_):
			}
		}
		return dec.finish();
	}

	/** @private Internal single-line decoder used by BirStreamDecoder. */
	@:allow(bir.BirStreamDecoder)
	static function decodeLineInto(
		rawLine:String,
		lineNum:Int,
		state:BirStreamDecoder
	):BirResult<Bool, String> {
		var line = trimRightCR(rawLine);
		if (line.length == 0) {
			return Ok(true);
		}
		var arena = new JsonArena();
		var obj = switch (parseJson(arena, line)) {
			case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
			case Ok(id):
				if (arena.kinds[id] != 5) {
					return Err("line " + Std.string(lineNum) + ": expected JSON object");
				}
				id;
		};
		var recTag = switch (reqStr(arena, obj, "rec")) {
			case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
			case Ok(s): s;
		};
		if (recTag == "header") {
			if (state.sawHeader) {
				return Err("line " + Std.string(lineNum) + ": duplicate header record");
			}
			var fmt = switch (reqStr(arena, obj, "format")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(s): s;
			};
			if (fmt != FORMAT_TAG) {
				return Err("line " + Std.string(lineNum) + ": unsupported format " + fmt);
			}
			state.formatVersion = switch (reqInt(arena, obj, "version")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			state.mainModule = switch (getOptStr(arena, obj, "mainModule")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			state.mainType = switch (getOptStr(arena, obj, "mainType")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			var ownStr = switch (getOptFieldStr(arena, obj, "ownership")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			if (ownStr != null) {
				var own = IrTypeUtil.ownershipFromString(ownStr);
				if (own == null) return Err("line " + Std.string(lineNum) + ": unknown ownership " + ownStr);
				state.ownership = own;
			}
			var reStr = switch (getOptFieldStr(arena, obj, "resultEscape")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			if (reStr != null) {
				var re = IrTypeUtil.resultEscapeFromString(reStr);
				if (re == null) return Err("line " + Std.string(lineNum) + ": unknown resultEscape " + reStr);
				state.resultEscape = re;
			}
			state.nonEscapingMut = switch (getOptFieldBool(arena, obj, "nonEscapingMut")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			state.containsCowContainer = switch (getOptFieldBool(arena, obj, "containsCowContainer")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			var otStr = switch (getOptFieldStr(arena, obj, "originTag")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			if (otStr != null) {
				var ot = IrTypeUtil.recordOriginTagFromString(otStr);
				if (ot == null) return Err("line " + Std.string(lineNum) + ": unknown originTag " + otStr);
				state.originTag = ot;
			}
			state.sawHeader = true;
		} else if (recTag == "module") {
			if (!state.sawHeader) {
				return Err("line " + Std.string(lineNum) + ": module record before header");
			}
			var name = switch (reqStr(arena, obj, "name")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(s): s;
			};
			var fileIdx = switch (reqInt(arena, obj, "fileIdx")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			var filePath = switch (reqStr(arena, obj, "filePath")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(s): s;
			};
			var imports = switch (reqStrArray(arena, obj, "imports")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(a): a;
			};
			var span = switch (reqVal(arena, obj, "span")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(sv):
					switch (decSpan(arena, sv)) {
						case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
						case Ok(sp): sp;
					}
			};
			state.lastModuleIdx = state.modules.length;
			state.modules.push({
				name: name,
				fileIdx: fileIdx,
				filePath: filePath,
				imports: imports,
				decls: [],
				dataTables: [],
				span: span
			});
		} else if (recTag == "decl") {
			var modName = switch (reqStr(arena, obj, "module")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(s): s;
			};
			var targetIdx = -1;
			if (state.lastModuleIdx >= 0 && state.lastModuleIdx < state.modules.length && state.modules[state.lastModuleIdx].name == modName) {
				targetIdx = state.lastModuleIdx;
			} else {
				targetIdx = findModuleIndex(state.modules, modName);
				if (targetIdx >= 0) {
					state.lastModuleIdx = targetIdx;
				}
			}
			if (targetIdx < 0) {
				return Err("line " + Std.string(lineNum) + ": decl references unknown module " + modName);
			}
			var declVal = switch (reqVal(arena, obj, "decl")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			switch (decDecl(arena, declVal)) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(d):
					state.modules[targetIdx].decls.push(d);
					state.declCount = state.declCount + 1;
			}
		} else if (recTag == "data") {
			var modName = switch (reqStr(arena, obj, "module")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(s): s;
			};
			var targetIdx = -1;
			if (state.lastModuleIdx >= 0 && state.lastModuleIdx < state.modules.length && state.modules[state.lastModuleIdx].name == modName) {
				targetIdx = state.lastModuleIdx;
			} else {
				targetIdx = findModuleIndex(state.modules, modName);
				if (targetIdx >= 0) {
					state.lastModuleIdx = targetIdx;
				}
			}
			if (targetIdx < 0) {
				return Err("line " + Std.string(lineNum) + ": data references unknown module " + modName);
			}
			var tblVal = switch (reqVal(arena, obj, "table")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			switch (decDataTable(arena, tblVal)) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(dt):
					state.modules[targetIdx].dataTables.push(dt);
					state.dataCount = state.dataCount + 1;
			}
		} else if (recTag == "end") {
			var expectedMods = switch (reqInt(arena, obj, "moduleCount")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			var expectedDecls = switch (reqInt(arena, obj, "declCount")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			var expectedData = switch (reqInt(arena, obj, "dataTableCount")) {
				case Err(msg): return Err("line " + Std.string(lineNum) + ": " + msg);
				case Ok(v): v;
			};
			if (expectedMods != state.modules.length || expectedDecls != state.declCount || expectedData != state.dataCount) {
				return Err("line " + Std.string(lineNum) + ": end record counts do not match stream");
			}
			state.sawEnd = true;
		} else {
			return Err("line " + Std.string(lineNum) + ": unknown record tag " + recTag);
		}
		return Ok(true);
	}

	// ---- Encoders ----

	static function optStr(a:JsonArena, s:Null<String>):Int {
		return s == null ? a.addNull() : a.addStr(s);
	}

	static function strArray(a:JsonArena, items:Array<String>):Int {
		var out:Array<Int> = [];
		var i = 0;
		while (i < items.length) {
			out.push(a.addStr(items[i]));
			i = i + 1;
		}
		return a.addArr(out);
	}

	static function intArray(a:JsonArena, items:Array<Int>):Int {
		var out:Array<Int> = [];
		var i = 0;
		while (i < items.length) {
			out.push(a.addInt(items[i]));
			i = i + 1;
		}
		return a.addArr(out);
	}

	static function encSpan(a:JsonArena, sp:IrSpan):Int {
		return a.addObj(
			["fileIdx", "start", "end", "line", "col"],
			[a.addInt(sp.fileIdx), a.addInt(sp.start), a.addInt(sp.end), a.addInt(sp.line), a.addInt(sp.col)]
		);
	}

	static function encMeta(a:JsonArena, m:IrMetaEntry):Int {
		return a.addObj(["name", "params"], [a.addStr(m.name), strArray(a, m.params)]);
	}

	static function encMetaList(a:JsonArena, items:Array<IrMetaEntry>):Int {
		var out:Array<Int> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encMeta(a, items[i]));
			i = i + 1;
		}
		return a.addArr(out);
	}

	static function encTypeParam(a:JsonArena, tp:IrTypeParamInfo):Int {
		var cs:Array<Int> = [];
		var i = 0;
		while (i < tp.constraints.length) {
			cs.push(encType(a, tp.constraints[i]));
			i = i + 1;
		}
		return a.addObj(
			["name", "ownerId", "constraints"],
			[a.addStr(tp.name), a.addInt(tp.ownerId), a.addArr(cs)]
		);
	}

	static function encTypeParamList(a:JsonArena, items:Array<IrTypeParamInfo>):Int {
		var out:Array<Int> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encTypeParam(a, items[i]));
			i = i + 1;
		}
		return a.addArr(out);
	}

	static function encTypeList(a:JsonArena, items:Array<IrType>):Int {
		var out:Array<Int> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encType(a, items[i]));
			i = i + 1;
		}
		return a.addArr(out);
	}

	static function encType(a:JsonArena, ty:IrType):Int {
		return switch (ty) {
			case TVoid: a.addObj(["k"], [a.addStr("void")]);
			case TBool: a.addObj(["k"], [a.addStr("bool")]);
			case TInt(width): a.addObj(["k", "w"], [a.addStr("int"), a.addInt(width)]);
			case TFloat(role): a.addObj(["k", "r"], [a.addStr("float"), a.addStr(IrTypeUtil.floatRoleToString(role))]);
			case TString: a.addObj(["k"], [a.addStr("string")]);
			case TNull(inner): a.addObj(["k", "t"], [a.addStr("null"), encType(a, inner)]);
			case TClass(name, params): a.addObj(["k", "n", "p"], [a.addStr("class"), a.addStr(name), encTypeList(a, params)]);
			case TInterface(name, params): a.addObj(["k", "n", "p"], [a.addStr("interface"), a.addStr(name), encTypeList(a, params)]);
			case TEnum(name, params): a.addObj(["k", "n", "p"], [a.addStr("enum"), a.addStr(name), encTypeList(a, params)]);
			case TAbstract(name, params, underlying):
				a.addObj(["k", "n", "p", "u"], [a.addStr("abstract"), a.addStr(name), encTypeList(a, params), encType(a, underlying)]);
			case TTypedef(typeId, name, params, target):
				a.addObj(
					["k", "id", "n", "p", "t"],
					[a.addStr("typedef"), a.addInt(typeId), a.addStr(name), encTypeList(a, params), encType(a, target)]
				);
			case TAnon(typeId, fields):
				var fs:Array<Int> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					var fKeys = ["n", "t", "opt", "fin"];
					var fVals = [a.addStr(f.name), encType(a, f.ty), a.addBool(f.isOptional), a.addBool(f.isFinal)];
					if (f.declOrder != null) {
						fKeys.push("declOrder");
						fVals.push(a.addInt(f.declOrder));
					}
					if (f.originTag != null) {
						fKeys.push("originTag");
						fVals.push(a.addStr(IrTypeUtil.recordOriginTagToString(f.originTag)));
					}
					fs.push(a.addObj(fKeys, fVals));
					i = i + 1;
				}
				a.addObj(["k", "id", "f"], [a.addStr("anon"), a.addInt(typeId), a.addArr(fs)]);
			case TFn(args, ret):
				var as:Array<Int> = [];
				var i = 0;
				while (i < args.length) {
					var arg = args[i];
					as.push(a.addObj(
						["n", "t", "opt"],
						[a.addStr(arg.name), encType(a, arg.ty), a.addBool(arg.isOptional)]
					));
					i = i + 1;
				}
				a.addObj(["k", "a", "r"], [a.addStr("fn"), a.addArr(as), encType(a, ret)]);
			case TParam(info):
				a.addObj(["k", "i"], [a.addStr("param"), encTypeParam(a, info)]);
			case TTypeRef(target):
				a.addObj(["k", "t"], [a.addStr("typeref"), encType(a, target)]);
			case TError:
				a.addObj(["k"], [a.addStr("error")]);
		};
	}

	static function encClassKind(a:JsonArena, ck:IrClassKind):Int {
		return switch (ck) {
			case CKNormal: a.addObj(["k"], [a.addStr("normal")]);
			case CKAbstractImpl(name): a.addObj(["k", "n"], [a.addStr("abstract_impl"), a.addStr(name)]);
			case CKExtension: a.addObj(["k"], [a.addStr("extension")]);
			case CKTopLevel: a.addObj(["k"], [a.addStr("top_level")]);
		};
	}

	static function encDecl(a:JsonArena, decl:IrTypeDecl):Int {
		return switch (decl) {
			case IDClass(d): encClassDecl(a, "class", d);
			case IDInterface(d): encClassDecl(a, "interface", d);
			case IDEnum(d): encEnumDecl(a, d);
			case IDAbstract(d): encAbstractDecl(a, d);
			case IDTypedef(d): encTypedefDecl(a, d);
		};
	}

	static function encClassDecl(a:JsonArena, kind:String, d:IrClassDecl):Int {
		var keys = [
			"k", "typeId", "fullName", "pack", "name", "meta", "metaFlags",
			"reprRole", "capFlags", "classKind", "typeParams", "superClass",
			"interfaces", "ctor", "fields", "statics", "declOrder", "span"
		];
		var vals = [
			a.addStr(kind),
			a.addInt(d.typeId),
			a.addStr(d.fullName),
			strArray(a, d.pack),
			a.addStr(d.name),
			encMetaList(a, d.meta),
			a.addInt(d.metaFlags),
			a.addStr(IrTypeUtil.reprRoleToString(d.reprRole)),
			a.addInt(d.capFlags),
			encClassKind(a, d.classKind),
			encTypeParamList(a, d.typeParams),
			d.superClass == null ? a.addNull() : encType(a, d.superClass),
			encTypeList(a, d.interfaces),
			d.ctor == null ? a.addNull() : encField(a, d.ctor),
			encFieldList(a, d.fields),
			encFieldList(a, d.statics),
			a.addInt(d.declOrder),
			encSpan(a, d.span)
		];
		if (d.containsCowContainer != null) {
			keys.push("containsCowContainer");
			vals.push(a.addBool(d.containsCowContainer));
		}
		if (d.originTag != null) {
			keys.push("originTag");
			vals.push(a.addStr(IrTypeUtil.recordOriginTagToString(d.originTag)));
		}
		return a.addObj(keys, vals);
	}

	static function encEnumDecl(a:JsonArena, d:IrEnumDecl):Int {
		var cs:Array<Int> = [];
		var i = 0;
		while (i < d.ctors.length) {
			var c = d.ctors[i];
			cs.push(a.addObj(
				["name", "index", "args", "ty", "declOrder", "span"],
				[a.addStr(c.name), a.addInt(c.index), encVarList(a, c.args), encType(a, c.ty), a.addInt(c.declOrder), encSpan(a, c.span)]
			));
			i = i + 1;
		}
		var keys = [
			"k", "typeId", "fullName", "pack", "name", "meta", "metaFlags",
			"reprRole", "capFlags", "typeParams", "ctors", "declOrder", "span"
		];
		var vals = [
			a.addStr("enum"),
			a.addInt(d.typeId),
			a.addStr(d.fullName),
			strArray(a, d.pack),
			a.addStr(d.name),
			encMetaList(a, d.meta),
			a.addInt(d.metaFlags),
			a.addStr(IrTypeUtil.reprRoleToString(d.reprRole)),
			a.addInt(d.capFlags),
			encTypeParamList(a, d.typeParams),
			a.addArr(cs),
			a.addInt(d.declOrder),
			encSpan(a, d.span)
		];
		if (d.containsCowContainer != null) {
			keys.push("containsCowContainer");
			vals.push(a.addBool(d.containsCowContainer));
		}
		return a.addObj(keys, vals);
	}

	static function encAbstractDecl(a:JsonArena, d:IrAbstractDecl):Int {
		return a.addObj(
			[
				"k", "typeId", "fullName", "implFullName", "pack", "name", "meta", "metaFlags",
				"reprRole", "capFlags", "typeParams", "underlying", "fromTypes", "toTypes",
				"fields", "statics", "declOrder", "span"
			],
			[
				a.addStr("abstract"),
				a.addInt(d.typeId),
				a.addStr(d.fullName),
				a.addStr(d.implFullName),
				strArray(a, d.pack),
				a.addStr(d.name),
				encMetaList(a, d.meta),
				a.addInt(d.metaFlags),
				a.addStr(IrTypeUtil.reprRoleToString(d.reprRole)),
				a.addInt(d.capFlags),
				encTypeParamList(a, d.typeParams),
				encType(a, d.underlying),
				encTypeList(a, d.fromTypes),
				encTypeList(a, d.toTypes),
				encFieldList(a, d.fields),
				encFieldList(a, d.statics),
				a.addInt(d.declOrder),
				encSpan(a, d.span)
			]
		);
	}

	static function encTypedefDecl(a:JsonArena, d:IrTypedefDecl):Int {
		return a.addObj(
			["k", "typeId", "fullName", "pack", "name", "meta", "metaFlags", "typeParams", "target", "declOrder", "span"],
			[
				a.addStr("typedef"),
				a.addInt(d.typeId),
				a.addStr(d.fullName),
				strArray(a, d.pack),
				a.addStr(d.name),
				encMetaList(a, d.meta),
				a.addInt(d.metaFlags),
				encTypeParamList(a, d.typeParams),
				encType(a, d.target),
				a.addInt(d.declOrder),
				encSpan(a, d.span)
			]
		);
	}

	static function encFieldList(a:JsonArena, items:Array<IrField>):Int {
		var out:Array<Int> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encField(a, items[i]));
			i = i + 1;
		}
		return a.addArr(out);
	}

	static function encField(a:JsonArena, f:IrField):Int {
		var kindVal = switch (f.kind) {
			case IFKVar(isFinal, isConst):
				a.addObj(["k", "isFinal", "isConst"], [a.addStr("var"), a.addBool(isFinal), a.addBool(isConst)]);
			case IFKMethod(func):
				a.addObj(["k", "func"], [a.addStr("method"), encFunc(a, func)]);
		};
		return a.addObj(
			[
				"name", "meta", "isPublic", "isStatic", "isFinal", "isInline",
				"isOverride", "isExtern", "ty", "kind", "init", "declOrder", "span"
			],
			[
				a.addStr(f.name),
				encMetaList(a, f.meta),
				a.addBool(f.isPublic),
				a.addBool(f.isStatic),
				a.addBool(f.isFinal),
				a.addBool(f.isInline),
				a.addBool(f.isOverride),
				a.addBool(f.isExtern),
				encType(a, f.ty),
				kindVal,
				f.init == null ? a.addNull() : encExpr(a, f.init),
				a.addInt(f.declOrder),
				encSpan(a, f.span)
			]
		);
	}

	static function encVar(a:JsonArena, v:IrVar):Int {
		var keys = ["id", "name", "ty", "isMutable", "isInout", "isCaptured", "floatRole", "useMode", "span"];
		var vals = [
			a.addInt(v.id),
			a.addStr(v.name),
			encType(a, v.ty),
			a.addBool(v.isMutable),
			a.addBool(v.isInout),
			a.addBool(v.isCaptured),
			a.addStr(IrTypeUtil.floatRoleToString(v.floatRole)),
			a.addStr(IrTypeUtil.useModeToString(v.useMode)),
			encSpan(a, v.span)
		];
		if (v.isOptional == true) {
			keys.push("isOptional");
			vals.push(a.addBool(true));
		}
		if (v.defaultExpr != null) {
			keys.push("defaultExpr");
			vals.push(encExpr(a, v.defaultExpr));
		}
		if (v.ownership != null) {
			keys.push("ownership");
			vals.push(a.addStr(IrTypeUtil.ownershipToString(v.ownership)));
		}
		if (v.nonEscapingMut != null) {
			keys.push("nonEscapingMut");
			vals.push(a.addBool(v.nonEscapingMut));
		}
		return a.addObj(keys, vals);
	}

	static function encVarList(a:JsonArena, items:Array<IrVar>):Int {
		var out:Array<Int> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encVar(a, items[i]));
			i = i + 1;
		}
		return a.addArr(out);
	}

	static function encFlowFrame(a:JsonArena, ff:IrFlowFrameDesc):Int {
		var liveRows:Array<Int> = [];
		var i = 0;
		while (i < ff.liveVarIdsByState.length) {
			liveRows.push(intArray(a, ff.liveVarIdsByState[i]));
			i = i + 1;
		}
		return a.addObj(
			["stateCount", "liveVarIdsByState", "suspendSpanLines"],
			[a.addInt(ff.stateCount), a.addArr(liveRows), intArray(a, ff.suspendSpanLines)]
		);
	}

	static function encDeferStack(a:JsonArena, ds:IrDeferStackDesc):Int {
		var entries:Array<Int> = [];
		var i = 0;
		while (i < ds.entries.length) {
			var e = ds.entries[i];
			entries.push(a.addObj(
				["id", "scopeDepth", "capturedVarIds", "span"],
				[a.addInt(e.id), a.addInt(e.scopeDepth), intArray(a, e.capturedVarIds), encSpan(a, e.span)]
			));
			i = i + 1;
		}
		return a.addObj(["entries"], [a.addArr(entries)]);
	}

	static function encFunc(a:JsonArena, fn:IrFunc):Int {
		var keys = ["args", "retTy", "body", "span"];
		var vals = [
			encVarList(a, fn.args),
			encType(a, fn.retTy),
			fn.body == null ? a.addNull() : encExpr(a, fn.body),
			encSpan(a, fn.span)
		];
		if (fn.resultEscape != null) {
			keys.push("resultEscape");
			vals.push(a.addStr(IrTypeUtil.resultEscapeToString(fn.resultEscape)));
		}
		if (fn.flowFrame != null) {
			keys.push("flowFrame");
			vals.push(encFlowFrame(a, fn.flowFrame));
		}
		if (fn.deferStack != null) {
			keys.push("deferStack");
			vals.push(encDeferStack(a, fn.deferStack));
		}
		return a.addObj(keys, vals);
	}

	static function encExprList(a:JsonArena, items:Array<IrExpr>):Int {
		var out:Array<Int> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encExpr(a, items[i]));
			i = i + 1;
		}
		return a.addArr(out);
	}

	static function encExpr(a:JsonArena, e:IrExpr):Int {
		var keys = ["kind", "ty", "span", "floatRole", "useMode"];
		var vals = [
			encExprKind(a, e.kind),
			encType(a, e.ty),
			encSpan(a, e.span),
			a.addStr(IrTypeUtil.floatRoleToString(e.floatRole)),
			a.addStr(IrTypeUtil.useModeToString(e.useMode))
		];
		if (e.typeArgs != null && e.typeArgs.length > 0) {
			keys.push("typeArgs");
			vals.push(encTypeList(a, e.typeArgs));
		}
		return a.addObj(keys, vals);
	}

	static function encExprKind(a:JsonArena, ek:IrExprKind):Int {
		return switch (ek) {
			case EConst(c): a.addObj(["k", "c"], [a.addStr("const"), encConst(a, c)]);
			case ELocal(v): a.addObj(["k", "v"], [a.addStr("local"), encVar(a, v)]);
			case EArray(target, idx): a.addObj(["k", "t", "i"], [a.addStr("array"), encExpr(a, target), encExpr(a, idx)]);
			case EBinOp(op, lhs, rhs): a.addObj(["k", "op", "l", "r"], [a.addStr("binop"), encBinOp(a, op), encExpr(a, lhs), encExpr(a, rhs)]);
			case EUnOp(op, post, operand): a.addObj(["k", "op", "post", "o"], [a.addStr("unop"), a.addStr(unOpToString(op)), a.addBool(post), encExpr(a, operand)]);
			case EField(target, name, isStatic): a.addObj(["k", "t", "n", "s"], [a.addStr("field"), encExpr(a, target), a.addStr(name), a.addBool(isStatic)]);
			case ETypeExpr(fullName): a.addObj(["k", "n"], [a.addStr("type_expr"), a.addStr(fullName)]);
			case ECall(callee, args): a.addObj(["k", "c", "a"], [a.addStr("call"), encExpr(a, callee), encExprList(a, args)]);
			case ENew(cls, tps, args): a.addObj(["k", "c", "tp", "a"], [a.addStr("new"), a.addStr(cls), encTypeList(a, tps), encExprList(a, args)]);
			case EFunction(fn): a.addObj(["k", "f"], [a.addStr("fn"), encFunc(a, fn)]);
			case EVar(v, init): a.addObj(["k", "v", "i"], [a.addStr("var"), encVar(a, v), init == null ? a.addNull() : encExpr(a, init)]);
			case EBlock(stmts): a.addObj(["k", "s"], [a.addStr("block"), encExprList(a, stmts)]);
			case EIf(cond, th, el): a.addObj(["k", "c", "t", "e"], [a.addStr("if"), encExpr(a, cond), encExpr(a, th), el == null ? a.addNull() : encExpr(a, el)]);
			case ERangeFor(iterVar, st, en, body):
				a.addObj(["k", "v", "s", "e", "b"], [a.addStr("range_for"), encVar(a, iterVar), encExpr(a, st), encExpr(a, en), encExpr(a, body)]);
			case EWhile(cond, body, isDo):
				a.addObj(["k", "c", "b", "do"], [a.addStr("while"), encExpr(a, cond), encExpr(a, body), a.addBool(isDo)]);
			case ESwitch(subj, cases, defB, ex):
				var cs:Array<Int> = [];
				var i = 0;
				while (i < cases.length) {
					var c = cases[i];
					cs.push(a.addObj(["v", "b", "span"], [encExprList(a, c.values), encExpr(a, c.body), encSpan(a, c.span)]));
					i = i + 1;
				}
				a.addObj(["k", "s", "c", "d", "ex"], [a.addStr("switch"), encExpr(a, subj), a.addArr(cs), defB == null ? a.addNull() : encExpr(a, defB), a.addBool(ex)]);
			case ETry(body, catches):
				var cs:Array<Int> = [];
				var i = 0;
				while (i < catches.length) {
					var c = catches[i];
					cs.push(a.addObj(["v", "b", "span"], [encVar(a, c.local), encExpr(a, c.body), encSpan(a, c.span)]));
					i = i + 1;
				}
				a.addObj(["k", "b", "c"], [a.addStr("try"), encExpr(a, body), a.addArr(cs)]);
			case EReturn(v): a.addObj(["k", "v"], [a.addStr("return"), v == null ? a.addNull() : encExpr(a, v)]);
			case EBreak: a.addObj(["k"], [a.addStr("break")]);
			case EContinue: a.addObj(["k"], [a.addStr("continue")]);
			case EThrow(v): a.addObj(["k", "v"], [a.addStr("throw"), encExpr(a, v)]);
			case ECast(inner, targetTy, ck):
				a.addObj(["k", "e", "t", "ck"], [a.addStr("cast"), encExpr(a, inner), encType(a, targetTy), a.addStr(IrTypeUtil.castKindToString(ck))]);
			case EArrayDecl(elems): a.addObj(["k", "e"], [a.addStr("array_decl"), encExprList(a, elems)]);
			case EObjectDecl(typeId, fields):
				var fs:Array<Int> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					fs.push(a.addObj(["n", "e", "span"], [a.addStr(f.name), encExpr(a, f.expr), encSpan(a, f.span)]));
					i = i + 1;
				}
				a.addObj(["k", "id", "f"], [a.addStr("object_decl"), a.addInt(typeId), a.addArr(fs)]);
			case EMeta(m, inner): a.addObj(["k", "m", "e"], [a.addStr("meta"), encMeta(a, m), encExpr(a, inner)]);
			case EEnumIndex(inner): a.addObj(["k", "e"], [a.addStr("enum_index"), encExpr(a, inner)]);
			case EEnumParameter(inner, en, ct, pi):
				a.addObj(["k", "e", "en", "ct", "pi"], [a.addStr("enum_param"), encExpr(a, inner), a.addStr(en), a.addStr(ct), a.addInt(pi)]);
		};
	}

	static function encConst(a:JsonArena, c:IrConst):Int {
		return switch (c) {
			case ICInt(v): a.addObj(["k", "v"], [a.addStr("int"), a.addInt(v)]);
			case ICFloat(v): a.addObj(["k", "v"], [a.addStr("float"), a.addStr(v)]);
			case ICString(v): a.addObj(["k", "v"], [a.addStr("string"), a.addStr(v)]);
			case ICBool(v): a.addObj(["k", "v"], [a.addStr("bool"), a.addBool(v)]);
			case ICNull: a.addObj(["k"], [a.addStr("null")]);
			case ICThis: a.addObj(["k"], [a.addStr("this")]);
			case ICSuper: a.addObj(["k"], [a.addStr("super")]);
		};
	}

	static function encBinOp(a:JsonArena, op:IrBinOp):Int {
		return switch (op) {
			case BOAssignOp(inner): a.addObj(["k", "op"], [a.addStr("assign_op"), encBinOp(a, inner)]);
			case _: a.addObj(["k"], [a.addStr(binOpToString(op))]);
		};
	}

	static function encDataTable(a:JsonArena, dt:IrDataTable):Int {
		var kindStr = switch (dt.kind) {
			case DKInts: "ints";
			case DKStrings: "strings";
			case DKFloats: "floats";
			case DKBytes: "bytes";
		};
		var keys:Array<String> = ["name", "kind", "intValues", "stringValues", "floatValues", "byteValues", "declOrder"];
		var vals:Array<Int> = [a.addStr(dt.name), a.addStr(kindStr), intArray(a, dt.intValues), strArray(a, dt.stringValues), strArray(a, dt.floatValues), intArray(a, dt.byteValues), a.addInt(dt.declOrder)];
		if (dt.tableId != null) {
			keys.push("tableId");
			vals.push(a.addInt(dt.tableId));
		}
		if (dt.chunkSize != null) {
			keys.push("chunkSize");
			vals.push(a.addInt(dt.chunkSize));
		}
		if (dt.isExported != null) {
			keys.push("isExported");
			vals.push(a.addBool(dt.isExported));
		}
		if (dt.sha256Prefix16 != null) {
			keys.push("sha256Prefix16");
			vals.push(a.addStr(IrDataTableUtil.bytesToHex(dt.sha256Prefix16)));
		}
		return a.addObj(keys, vals);
	}

	static function binOpToString(op:IrBinOp):String {
		return switch (op) {
			case BOAdd: "add";
			case BOSub: "sub";
			case BOMul: "mul";
			case BODiv: "div";
			case BOMod: "mod";
			case BOAssign: "assign";
			case BOEq: "eq";
			case BONotEq: "neq";
			case BOLt: "lt";
			case BOLtEq: "lte";
			case BOGt: "gt";
			case BOGtEq: "gte";
			case BOAnd: "and";
			case BOOr: "or";
			case BOXor: "xor";
			case BOBoolAnd: "bool_and";
			case BOBoolOr: "bool_or";
			case BOShl: "shl";
			case BOShr: "shr";
			case BOUShr: "ushr";
			case BOAssignOp(_): "assign_op";
			case BOInterval: "interval";
			case BOArrow: "arrow";
		};
	}

	static function binOpFromString(s:String):Null<IrBinOp> {
		return switch (s) {
			case "add": BOAdd;
			case "sub": BOSub;
			case "mul": BOMul;
			case "div": BODiv;
			case "mod": BOMod;
			case "assign": BOAssign;
			case "eq": BOEq;
			case "neq": BONotEq;
			case "lt": BOLt;
			case "lte": BOLtEq;
			case "gt": BOGt;
			case "gte": BOGtEq;
			case "and": BOAnd;
			case "or": BOOr;
			case "xor": BOXor;
			case "bool_and": BOBoolAnd;
			case "bool_or": BOBoolOr;
			case "shl": BOShl;
			case "shr": BOShr;
			case "ushr": BOUShr;
			case "interval": BOInterval;
			case "arrow": BOArrow;
			case _: null;
		};
	}

	static function unOpToString(op:IrUnOp):String {
		return switch (op) {
			case UOIncrement: "inc";
			case UODecrement: "dec";
			case UONot: "not";
			case UONeg: "neg";
			case UONegBits: "neg_bits";
			case UOSpread: "spread";
		};
	}

	static function unOpFromString(s:String):Null<IrUnOp> {
		return switch (s) {
			case "inc": UOIncrement;
			case "dec": UODecrement;
			case "not": UONot;
			case "neg": UONeg;
			case "neg_bits": UONegBits;
			case "spread": UOSpread;
			case _: null;
		};
	}

	// ---- Decoders (zero-clone flat arena reads) ----

	static function findModuleIndex(modules:Array<IrModule>, name:String):Int {
		var i = 0;
		while (i < modules.length) {
			if (modules[i].name == name) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	static function asObj(a:JsonArena, id:Int):BirResult<Int, String> {
		return a.kinds[id] == 5 ? Ok(id) : Err("expected object");
	}

	static function asArr(a:JsonArena, id:Int):BirResult<Int, String> {
		return a.kinds[id] == 4 ? Ok(id) : Err("expected array");
	}

	static function findField(a:JsonArena, objId:Int, key:String):Int {
		var start = a.starts[objId];
		var end = start + a.lens[objId];
		var i = start;
		while (i < end) {
			if (a.objKeys[i] == key) {
				return a.objVals[i];
			}
			i = i + 1;
		}
		return -1;
	}

	static function reqVal(a:JsonArena, objId:Int, key:String):BirResult<Int, String> {
		var id = findField(a, objId, key);
		return id < 0 ? Err("missing field: " + key) : Ok(id);
	}

	static function reqStr(a:JsonArena, objId:Int, key:String):BirResult<String, String> {
		return switch (reqVal(a, objId, key)) {
			case Err(m): Err(m);
			case Ok(id):
				a.kinds[id] == 3 ? Ok(a.strs[id]) : Err("expected string for field: " + key);
		};
	}

	static function getOptStr(a:JsonArena, objId:Int, key:String):BirResult<Null<String>, String> {
		return switch (reqVal(a, objId, key)) {
			case Err(m): Err(m);
			case Ok(id):
				var k = a.kinds[id];
				if (k == 0) Ok(null);
				else if (k == 3) Ok(a.strs[id]);
				else Err("expected string or null for field: " + key);
		};
	}

	static function getOptFieldStr(a:JsonArena, objId:Int, key:String):BirResult<Null<String>, String> {
		var id = findField(a, objId, key);
		if (id < 0) return Ok(null);
		var k = a.kinds[id];
		if (k == 0) return Ok(null);
		if (k == 3) return Ok(a.strs[id]);
		return Err("expected string or null for field: " + key);
	}

	static function getOptFieldBool(a:JsonArena, objId:Int, key:String):BirResult<Null<Bool>, String> {
		var id = findField(a, objId, key);
		if (id < 0) return Ok(null);
		var k = a.kinds[id];
		if (k == 0) return Ok(null);
		if (k == 1) return Ok(a.bools[id]);
		return Err("expected bool or null for field: " + key);
	}

	static function getOptFieldInt(a:JsonArena, objId:Int, key:String):BirResult<Null<Int>, String> {
		var id = findField(a, objId, key);
		if (id < 0) return Ok(null);
		var k = a.kinds[id];
		if (k == 0) return Ok(null);
		if (k == 2) return Ok(a.ints[id]);
		return Err("expected int or null for field: " + key);
	}

	static function reqInt(a:JsonArena, objId:Int, key:String):BirResult<Int, String> {
		return switch (reqVal(a, objId, key)) {
			case Err(m): Err(m);
			case Ok(id):
				a.kinds[id] == 2 ? Ok(a.ints[id]) : Err("expected int for field: " + key);
		};
	}

	static function reqBool(a:JsonArena, objId:Int, key:String):BirResult<Bool, String> {
		return switch (reqVal(a, objId, key)) {
			case Err(m): Err(m);
			case Ok(id):
				a.kinds[id] == 1 ? Ok(a.bools[id]) : Err("expected bool for field: " + key);
		};
	}

	static function reqStrArray(a:JsonArena, objId:Int, key:String):BirResult<Array<String>, String> {
		return switch (reqVal(a, objId, key)) {
			case Err(m): Err(m);
			case Ok(id):
				if (a.kinds[id] != 4) {
					return Err("expected array");
				}
				var start = a.starts[id];
				var end = start + a.lens[id];
				var out:Array<String> = [];
				var i = start;
				while (i < end) {
					var itemId = a.arrItems[i];
					if (a.kinds[itemId] != 3) {
						return Err("expected string element in " + key);
					}
					out.push(a.strs[itemId]);
					i = i + 1;
				}
				Ok(out);
		};
	}

	static function reqIntArray(a:JsonArena, objId:Int, key:String):BirResult<Array<Int>, String> {
		return switch (reqVal(a, objId, key)) {
			case Err(m): Err(m);
			case Ok(id):
				if (a.kinds[id] != 4) {
					return Err("expected array");
				}
				var start = a.starts[id];
				var end = start + a.lens[id];
				var out:Array<Int> = [];
				var i = start;
				while (i < end) {
					var itemId = a.arrItems[i];
					if (a.kinds[itemId] != 2) {
						return Err("expected int element in " + key);
					}
					out.push(a.ints[itemId]);
					i = i + 1;
				}
				Ok(out);
		};
	}

	static function decSpan(a:JsonArena, id:Int):BirResult<IrSpan, String> {
		var o = switch (asObj(a, id)) {
			case Err(m): return Err(m);
			case Ok(f): f;
		};
		var fileIdx = switch (reqInt(a, o, "fileIdx")) { case Err(m): return Err(m); case Ok(x): x; };
		var start = switch (reqInt(a, o, "start")) { case Err(m): return Err(m); case Ok(x): x; };
		var end = switch (reqInt(a, o, "end")) { case Err(m): return Err(m); case Ok(x): x; };
		var line = switch (reqInt(a, o, "line")) { case Err(m): return Err(m); case Ok(x): x; };
		var col = switch (reqInt(a, o, "col")) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({fileIdx: fileIdx, start: start, end: end, line: line, col: col});
	}

	static function decMeta(a:JsonArena, id:Int):BirResult<IrMetaEntry, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(f): f; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var params = switch (reqStrArray(a, o, "params")) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({name: name, params: params});
	}

	static function decMetaList(a:JsonArena, id:Int):BirResult<Array<IrMetaEntry>, String> {
		var arrId = switch (asArr(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var start = a.starts[arrId];
		var end = start + a.lens[arrId];
		var out:Array<IrMetaEntry> = [];
		var i = start;
		while (i < end) {
			switch (decMeta(a, a.arrItems[i])) {
				case Err(m): return Err(m);
				case Ok(mEntry): out.push(mEntry);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decTypeParam(a:JsonArena, id:Int):BirResult<IrTypeParamInfo, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(f): f; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var ownerId = switch (reqInt(a, o, "ownerId")) { case Err(m): return Err(m); case Ok(x): x; };
		var cv = switch (reqVal(a, o, "constraints")) { case Err(m): return Err(m); case Ok(x): x; };
		var cs = switch (decTypeList(a, cv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({name: name, ownerId: ownerId, constraints: cs});
	}

	static function decTypeParamList(a:JsonArena, id:Int):BirResult<Array<IrTypeParamInfo>, String> {
		var arrId = switch (asArr(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var start = a.starts[arrId];
		var end = start + a.lens[arrId];
		var out:Array<IrTypeParamInfo> = [];
		var i = start;
		while (i < end) {
			switch (decTypeParam(a, a.arrItems[i])) {
				case Err(m): return Err(m);
				case Ok(tp): out.push(tp);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decTypeList(a:JsonArena, id:Int):BirResult<Array<IrType>, String> {
		var arrId = switch (asArr(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var start = a.starts[arrId];
		var end = start + a.lens[arrId];
		var out:Array<IrType> = [];
		var i = start;
		while (i < end) {
			switch (decType(a, a.arrItems[i])) {
				case Err(m): return Err(m);
				case Ok(t): out.push(t);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decType(a:JsonArena, id:Int):BirResult<IrType, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(f): f; };
		var k = switch (reqStr(a, o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "void": Ok(TVoid);
			case "bool": Ok(TBool);
			case "int":
				switch (reqInt(a, o, "w")) { case Err(m): Err(m); case Ok(w): Ok(TInt(w)); }
			case "float":
				switch (reqStr(a, o, "r")) {
					case Err(m): Err(m);
					case Ok(rs):
						var r = IrTypeUtil.floatRoleFromString(rs);
						r == null ? Err("invalid float role: " + rs) : Ok(TFloat(r));
				}
			case "string": Ok(TString);
			case "null":
				switch (reqVal(a, o, "t")) {
					case Err(m): Err(m);
					case Ok(tv):
						switch (decType(a, tv)) { case Err(m): Err(m); case Ok(t): Ok(TNull(t)); }
				}
			case "class":
				var n = switch (reqStr(a, o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(a, o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decTypeList(a, pv)) { case Err(m): Err(m); case Ok(ps): Ok(TClass(n, ps)); }
			case "interface":
				var n = switch (reqStr(a, o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(a, o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decTypeList(a, pv)) { case Err(m): Err(m); case Ok(ps): Ok(TInterface(n, ps)); }
			case "enum":
				var n = switch (reqStr(a, o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(a, o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decTypeList(a, pv)) { case Err(m): Err(m); case Ok(ps): Ok(TEnum(n, ps)); }
			case "abstract":
				var n = switch (reqStr(a, o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(a, o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				var uv = switch (reqVal(a, o, "u")) { case Err(m): return Err(m); case Ok(x): x; };
				var ps = switch (decTypeList(a, pv)) { case Err(m): return Err(m); case Ok(x): x; };
				var u = switch (decType(a, uv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(TAbstract(n, ps, u));
			case "typedef":
				var tid = switch (reqInt(a, o, "id")) { case Err(m): return Err(m); case Ok(x): x; };
				var n = switch (reqStr(a, o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(a, o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				var tv = switch (reqVal(a, o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var ps = switch (decTypeList(a, pv)) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decType(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(TTypedef(tid, n, ps, t));
			case "anon":
				var tid = switch (reqInt(a, o, "id")) { case Err(m): return Err(m); case Ok(x): x; };
				var fv = switch (reqVal(a, o, "f")) { case Err(m): return Err(m); case Ok(x): x; };
				var arrId = switch (asArr(a, fv)) { case Err(m): return Err(m); case Ok(x): x; };
				var fStart = a.starts[arrId];
				var fEnd = fStart + a.lens[arrId];
				var fs:Array<IrAnonField> = [];
				var i = fStart;
				while (i < fEnd) {
					var fo = switch (asObj(a, a.arrItems[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var fn = switch (reqStr(a, fo, "n")) { case Err(m): return Err(m); case Ok(x): x; };
					var ftv = switch (reqVal(a, fo, "t")) { case Err(m): return Err(m); case Ok(x): x; };
					var ft = switch (decType(a, ftv)) { case Err(m): return Err(m); case Ok(x): x; };
					var opt = switch (reqBool(a, fo, "opt")) { case Err(m): return Err(m); case Ok(x): x; };
					var fin = switch (reqBool(a, fo, "fin")) { case Err(m): return Err(m); case Ok(x): x; };
					var fDeclOrder = switch (getOptFieldInt(a, fo, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
					var fOriginStr = switch (getOptFieldStr(a, fo, "originTag")) { case Err(m): return Err(m); case Ok(x): x; };
					var fOrigin:Null<RecordOriginTag> = null;
					if (fOriginStr != null) {
						fOrigin = IrTypeUtil.recordOriginTagFromString(fOriginStr);
						if (fOrigin == null) return Err("unknown originTag: " + fOriginStr);
					}
					var af:IrAnonField = {name: fn, ty: ft, isOptional: opt, isFinal: fin};
					if (fDeclOrder != null) af.declOrder = fDeclOrder;
					if (fOrigin != null) af.originTag = fOrigin;
					fs.push(af);
					i = i + 1;
				}
				Ok(TAnon(tid, fs));
			case "fn":
				var av = switch (reqVal(a, o, "a")) { case Err(m): return Err(m); case Ok(x): x; };
				var arrId = switch (asArr(a, av)) { case Err(m): return Err(m); case Ok(x): x; };
				var aStart = a.starts[arrId];
				var aEnd = aStart + a.lens[arrId];
				var args:Array<IrFnArg> = [];
				var i = aStart;
				while (i < aEnd) {
					var ao = switch (asObj(a, a.arrItems[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var an = switch (reqStr(a, ao, "n")) { case Err(m): return Err(m); case Ok(x): x; };
					var atv = switch (reqVal(a, ao, "t")) { case Err(m): return Err(m); case Ok(x): x; };
					var at = switch (decType(a, atv)) { case Err(m): return Err(m); case Ok(x): x; };
					var opt = switch (reqBool(a, ao, "opt")) { case Err(m): return Err(m); case Ok(x): x; };
					args.push({name: an, ty: at, isOptional: opt});
					i = i + 1;
				}
				var rv = switch (reqVal(a, o, "r")) { case Err(m): return Err(m); case Ok(x): x; };
				var ret = switch (decType(a, rv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(TFn(args, ret));
			case "param":
				var iv = switch (reqVal(a, o, "i")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decTypeParam(a, iv)) { case Err(m): Err(m); case Ok(tp): Ok(TParam(tp)); }
			case "typeref":
				var tv = switch (reqVal(a, o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decType(a, tv)) { case Err(m): Err(m); case Ok(t): Ok(TTypeRef(t)); }
			case "error": Ok(TError);
			case _: Err("unknown type tag: " + k);
		};
	}

	static function decClassKind(a:JsonArena, id:Int):BirResult<IrClassKind, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(a, o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "normal": Ok(CKNormal);
			case "abstract_impl":
				switch (reqStr(a, o, "n")) { case Err(m): Err(m); case Ok(n): Ok(CKAbstractImpl(n)); }
			case "extension": Ok(CKExtension);
			case "top_level": Ok(CKTopLevel);
			case _: Err("unknown classKind: " + k);
		};
	}

	static function decDecl(a:JsonArena, id:Int):BirResult<IrTypeDecl, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(a, o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "class":
				switch (decClassDecl(a, o)) { case Err(m): Err(m); case Ok(d): Ok(IDClass(d)); }
			case "interface":
				switch (decClassDecl(a, o)) { case Err(m): Err(m); case Ok(d): Ok(IDInterface(d)); }
			case "enum":
				switch (decEnumDecl(a, o)) { case Err(m): Err(m); case Ok(d): Ok(IDEnum(d)); }
			case "abstract":
				switch (decAbstractDecl(a, o)) { case Err(m): Err(m); case Ok(d): Ok(IDAbstract(d)); }
			case "typedef":
				switch (decTypedefDecl(a, o)) { case Err(m): Err(m); case Ok(d): Ok(IDTypedef(d)); }
			case _: Err("unknown decl kind: " + k);
		};
	}

	static function decClassDecl(a:JsonArena, o:Int):BirResult<IrClassDecl, String> {
		var typeId = switch (reqInt(a, o, "typeId")) { case Err(m): return Err(m); case Ok(x): x; };
		var fullName = switch (reqStr(a, o, "fullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var pack = switch (reqStrArray(a, o, "pack")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(a, o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(a, mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var metaFlags = switch (reqInt(a, o, "metaFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var rrStr = switch (reqStr(a, o, "reprRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var reprRole = IrTypeUtil.reprRoleFromString(rrStr);
		if (reprRole == null) return Err("unknown reprRole: " + rrStr);
		var capFlags = switch (reqInt(a, o, "capFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var ckv = switch (reqVal(a, o, "classKind")) { case Err(m): return Err(m); case Ok(x): x; };
		var classKind = switch (decClassKind(a, ckv)) { case Err(m): return Err(m); case Ok(x): x; };
		var tpv = switch (reqVal(a, o, "typeParams")) { case Err(m): return Err(m); case Ok(x): x; };
		var typeParams = switch (decTypeParamList(a, tpv)) { case Err(m): return Err(m); case Ok(x): x; };
		var scv = switch (reqVal(a, o, "superClass")) { case Err(m): return Err(m); case Ok(x): x; };
		var superClass:Null<IrType> = a.kinds[scv] == 0
			? null
			: switch (decType(a, scv)) { case Err(m): return Err(m); case Ok(x): x; };
		var iv = switch (reqVal(a, o, "interfaces")) { case Err(m): return Err(m); case Ok(x): x; };
		var interfaces = switch (decTypeList(a, iv)) { case Err(m): return Err(m); case Ok(x): x; };
		var ctorv = switch (reqVal(a, o, "ctor")) { case Err(m): return Err(m); case Ok(x): x; };
		var ctor:Null<IrField> = a.kinds[ctorv] == 0
			? null
			: switch (decField(a, ctorv)) { case Err(m): return Err(m); case Ok(x): x; };
		var fv = switch (reqVal(a, o, "fields")) { case Err(m): return Err(m); case Ok(x): x; };
		var fields = switch (decFieldList(a, fv)) { case Err(m): return Err(m); case Ok(x): x; };
		var sv = switch (reqVal(a, o, "statics")) { case Err(m): return Err(m); case Ok(x): x; };
		var statics = switch (decFieldList(a, sv)) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(a, o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(a, o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
		var cow = switch (getOptFieldBool(a, o, "containsCowContainer")) { case Err(m): return Err(m); case Ok(x): x; };
		var otStr = switch (getOptFieldStr(a, o, "originTag")) { case Err(m): return Err(m); case Ok(x): x; };
		var ot:Null<RecordOriginTag> = null;
		if (otStr != null) {
			ot = IrTypeUtil.recordOriginTagFromString(otStr);
			if (ot == null) return Err("unknown originTag: " + otStr);
		}
		var out:IrClassDecl = {
			typeId: typeId,
			fullName: fullName,
			pack: pack,
			name: name,
			meta: meta,
			metaFlags: metaFlags,
			reprRole: reprRole,
			capFlags: capFlags,
			classKind: classKind,
			typeParams: typeParams,
			superClass: superClass,
			interfaces: interfaces,
			ctor: ctor,
			fields: fields,
			statics: statics,
			declOrder: declOrder,
			span: span
		};
		if (cow != null) out.containsCowContainer = cow;
		if (ot != null) out.originTag = ot;
		return Ok(out);
	}

	static function decEnumDecl(a:JsonArena, o:Int):BirResult<IrEnumDecl, String> {
		var typeId = switch (reqInt(a, o, "typeId")) { case Err(m): return Err(m); case Ok(x): x; };
		var fullName = switch (reqStr(a, o, "fullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var pack = switch (reqStrArray(a, o, "pack")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(a, o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(a, mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var metaFlags = switch (reqInt(a, o, "metaFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var rrStr = switch (reqStr(a, o, "reprRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var reprRole = IrTypeUtil.reprRoleFromString(rrStr);
		if (reprRole == null) return Err("unknown reprRole: " + rrStr);
		var capFlags = switch (reqInt(a, o, "capFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var tpv = switch (reqVal(a, o, "typeParams")) { case Err(m): return Err(m); case Ok(x): x; };
		var typeParams = switch (decTypeParamList(a, tpv)) { case Err(m): return Err(m); case Ok(x): x; };
		var cv = switch (reqVal(a, o, "ctors")) { case Err(m): return Err(m); case Ok(x): x; };
		var carrId = switch (asArr(a, cv)) { case Err(m): return Err(m); case Ok(x): x; };
		var cStart = a.starts[carrId];
		var cEnd = cStart + a.lens[carrId];
		var ctors:Array<IrEnumCtor> = [];
		var i = cStart;
		while (i < cEnd) {
			var co = switch (asObj(a, a.arrItems[i])) { case Err(m): return Err(m); case Ok(x): x; };
			var cn = switch (reqStr(a, co, "name")) { case Err(m): return Err(m); case Ok(x): x; };
			var ci = switch (reqInt(a, co, "index")) { case Err(m): return Err(m); case Ok(x): x; };
			var cav = switch (reqVal(a, co, "args")) { case Err(m): return Err(m); case Ok(x): x; };
			var cargs = switch (decVarList(a, cav)) { case Err(m): return Err(m); case Ok(x): x; };
			var ctv = switch (reqVal(a, co, "ty")) { case Err(m): return Err(m); case Ok(x): x; };
			var cty = switch (decType(a, ctv)) { case Err(m): return Err(m); case Ok(x): x; };
			var cdo = switch (reqInt(a, co, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
			var cspv = switch (reqVal(a, co, "span")) { case Err(m): return Err(m); case Ok(x): x; };
			var cspan = switch (decSpan(a, cspv)) { case Err(m): return Err(m); case Ok(x): x; };
			ctors.push({name: cn, index: ci, args: cargs, ty: cty, declOrder: cdo, span: cspan});
			i = i + 1;
		}
		var declOrder = switch (reqInt(a, o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(a, o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
		var cow = switch (getOptFieldBool(a, o, "containsCowContainer")) { case Err(m): return Err(m); case Ok(x): x; };
		var out:IrEnumDecl = {
			typeId: typeId,
			fullName: fullName,
			pack: pack,
			name: name,
			meta: meta,
			metaFlags: metaFlags,
			reprRole: reprRole,
			capFlags: capFlags,
			typeParams: typeParams,
			ctors: ctors,
			declOrder: declOrder,
			span: span
		};
		if (cow != null) out.containsCowContainer = cow;
		return Ok(out);
	}

	static function decAbstractDecl(a:JsonArena, o:Int):BirResult<IrAbstractDecl, String> {
		var typeId = switch (reqInt(a, o, "typeId")) { case Err(m): return Err(m); case Ok(x): x; };
		var fullName = switch (reqStr(a, o, "fullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var implFullName = switch (reqStr(a, o, "implFullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var pack = switch (reqStrArray(a, o, "pack")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(a, o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(a, mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var metaFlags = switch (reqInt(a, o, "metaFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var rrStr = switch (reqStr(a, o, "reprRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var reprRole = IrTypeUtil.reprRoleFromString(rrStr);
		if (reprRole == null) return Err("unknown reprRole: " + rrStr);
		var capFlags = switch (reqInt(a, o, "capFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var tpv = switch (reqVal(a, o, "typeParams")) { case Err(m): return Err(m); case Ok(x): x; };
		var typeParams = switch (decTypeParamList(a, tpv)) { case Err(m): return Err(m); case Ok(x): x; };
		var uv = switch (reqVal(a, o, "underlying")) { case Err(m): return Err(m); case Ok(x): x; };
		var underlying = switch (decType(a, uv)) { case Err(m): return Err(m); case Ok(x): x; };
		var frv = switch (reqVal(a, o, "fromTypes")) { case Err(m): return Err(m); case Ok(x): x; };
		var fromTypes = switch (decTypeList(a, frv)) { case Err(m): return Err(m); case Ok(x): x; };
		var tov = switch (reqVal(a, o, "toTypes")) { case Err(m): return Err(m); case Ok(x): x; };
		var toTypes = switch (decTypeList(a, tov)) { case Err(m): return Err(m); case Ok(x): x; };
		var fv = switch (reqVal(a, o, "fields")) { case Err(m): return Err(m); case Ok(x): x; };
		var fields = switch (decFieldList(a, fv)) { case Err(m): return Err(m); case Ok(x): x; };
		var sv = switch (reqVal(a, o, "statics")) { case Err(m): return Err(m); case Ok(x): x; };
		var statics = switch (decFieldList(a, sv)) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(a, o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(a, o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({
			typeId: typeId,
			fullName: fullName,
			implFullName: implFullName,
			pack: pack,
			name: name,
			meta: meta,
			metaFlags: metaFlags,
			reprRole: reprRole,
			capFlags: capFlags,
			typeParams: typeParams,
			underlying: underlying,
			fromTypes: fromTypes,
			toTypes: toTypes,
			fields: fields,
			statics: statics,
			declOrder: declOrder,
			span: span
		});
	}

	static function decTypedefDecl(a:JsonArena, o:Int):BirResult<IrTypedefDecl, String> {
		var typeId = switch (reqInt(a, o, "typeId")) { case Err(m): return Err(m); case Ok(x): x; };
		var fullName = switch (reqStr(a, o, "fullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var pack = switch (reqStrArray(a, o, "pack")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(a, o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(a, mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var metaFlags = switch (reqInt(a, o, "metaFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var tpv = switch (reqVal(a, o, "typeParams")) { case Err(m): return Err(m); case Ok(x): x; };
		var typeParams = switch (decTypeParamList(a, tpv)) { case Err(m): return Err(m); case Ok(x): x; };
		var tv = switch (reqVal(a, o, "target")) { case Err(m): return Err(m); case Ok(x): x; };
		var target = switch (decType(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(a, o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(a, o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({
			typeId: typeId,
			fullName: fullName,
			pack: pack,
			name: name,
			meta: meta,
			metaFlags: metaFlags,
			typeParams: typeParams,
			target: target,
			declOrder: declOrder,
			span: span
		});
	}

	static function decFieldList(a:JsonArena, id:Int):BirResult<Array<IrField>, String> {
		var arrId = switch (asArr(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var start = a.starts[arrId];
		var end = start + a.lens[arrId];
		var out:Array<IrField> = [];
		var i = start;
		while (i < end) {
			switch (decField(a, a.arrItems[i])) {
				case Err(m): return Err(m);
				case Ok(f): out.push(f);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decField(a:JsonArena, id:Int):BirResult<IrField, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(a, o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(a, mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var isPublic = switch (reqBool(a, o, "isPublic")) { case Err(m): return Err(m); case Ok(x): x; };
		var isStatic = switch (reqBool(a, o, "isStatic")) { case Err(m): return Err(m); case Ok(x): x; };
		var isFinal = switch (reqBool(a, o, "isFinal")) { case Err(m): return Err(m); case Ok(x): x; };
		var isInline = switch (reqBool(a, o, "isInline")) { case Err(m): return Err(m); case Ok(x): x; };
		var isOverride = switch (reqBool(a, o, "isOverride")) { case Err(m): return Err(m); case Ok(x): x; };
		var isExtern = switch (reqBool(a, o, "isExtern")) { case Err(m): return Err(m); case Ok(x): x; };
		var tv = switch (reqVal(a, o, "ty")) { case Err(m): return Err(m); case Ok(x): x; };
		var ty = switch (decType(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
		var kv = switch (reqVal(a, o, "kind")) { case Err(m): return Err(m); case Ok(x): x; };
		var ko = switch (asObj(a, kv)) { case Err(m): return Err(m); case Ok(x): x; };
		var kk = switch (reqStr(a, ko, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		var kind:IrFieldKind = switch (kk) {
			case "var":
				var vf = switch (reqBool(a, ko, "isFinal")) { case Err(m): return Err(m); case Ok(x): x; };
				var vc = switch (reqBool(a, ko, "isConst")) { case Err(m): return Err(m); case Ok(x): x; };
				IFKVar(vf, vc);
			case "method":
				var fnv = switch (reqVal(a, ko, "func")) { case Err(m): return Err(m); case Ok(x): x; };
				var fn = switch (decFunc(a, fnv)) { case Err(m): return Err(m); case Ok(x): x; };
				IFKMethod(fn);
			case _: return Err("unknown field kind: " + kk);
		};
		var iv = switch (reqVal(a, o, "init")) { case Err(m): return Err(m); case Ok(x): x; };
		var init:Null<IrExpr> = a.kinds[iv] == 0
			? null
			: switch (decExpr(a, iv)) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(a, o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(a, o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({
			name: name,
			meta: meta,
			isPublic: isPublic,
			isStatic: isStatic,
			isFinal: isFinal,
			isInline: isInline,
			isOverride: isOverride,
			isExtern: isExtern,
			ty: ty,
			kind: kind,
			init: init,
			declOrder: declOrder,
			span: span
		});
	}

	static function decVar(a:JsonArena, id:Int):BirResult<IrVar, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var vid = switch (reqInt(a, o, "id")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var tv = switch (reqVal(a, o, "ty")) { case Err(m): return Err(m); case Ok(x): x; };
		var ty = switch (decType(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
		var isMutable = switch (reqBool(a, o, "isMutable")) { case Err(m): return Err(m); case Ok(x): x; };
		var isInout = switch (reqBool(a, o, "isInout")) { case Err(m): return Err(m); case Ok(x): x; };
		var isCaptured = switch (reqBool(a, o, "isCaptured")) { case Err(m): return Err(m); case Ok(x): x; };
		var frStr = switch (reqStr(a, o, "floatRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var floatRole = IrTypeUtil.floatRoleFromString(frStr);
		if (floatRole == null) return Err("unknown floatRole: " + frStr);
		var umStr = switch (reqStr(a, o, "useMode")) { case Err(m): return Err(m); case Ok(x): x; };
		var useMode = IrTypeUtil.useModeFromString(umStr);
		if (useMode == null) return Err("unknown useMode: " + umStr);
		var spv = switch (reqVal(a, o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
		var optId = findField(a, o, "isOptional");
		var isOptional:Null<Bool> = null;
		if (optId >= 0) {
			var optKind = a.kinds[optId];
			if (optKind == 1) {
				isOptional = a.bools[optId];
			} else if (optKind != 0) {
				return Err("expected bool for field: isOptional");
			}
		}
		var defId = findField(a, o, "defaultExpr");
		var defaultExpr:Null<IrExpr> = null;
		if (defId >= 0 && a.kinds[defId] != 0) {
			switch (decExpr(a, defId)) {
				case Err(m): return Err("invalid defaultExpr: " + m);
				case Ok(de): defaultExpr = de;
			}
		}
		var out:IrVar = {
			id: vid,
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: isInout,
			isCaptured: isCaptured,
			floatRole: floatRole,
			useMode: useMode,
			span: span,
			defaultExpr: null
		};
		if (isOptional == true) {
			out.isOptional = true;
		}
		if (defaultExpr != null) {
			out.defaultExpr = defaultExpr;
		}
		var ownStr = switch (getOptFieldStr(a, o, "ownership")) { case Err(m): return Err(m); case Ok(x): x; };
		if (ownStr != null) {
			var own = IrTypeUtil.ownershipFromString(ownStr);
			if (own == null) return Err("unknown ownership: " + ownStr);
			out.ownership = own;
		}
		var nem = switch (getOptFieldBool(a, o, "nonEscapingMut")) { case Err(m): return Err(m); case Ok(x): x; };
		if (nem != null) {
			out.nonEscapingMut = nem;
		}
		return Ok(out);
	}

	static function decVarList(a:JsonArena, id:Int):BirResult<Array<IrVar>, String> {
		var arrId = switch (asArr(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var start = a.starts[arrId];
		var end = start + a.lens[arrId];
		var out:Array<IrVar> = [];
		var i = start;
		while (i < end) {
			switch (decVar(a, a.arrItems[i])) {
				case Err(m): return Err(m);
				case Ok(vr): out.push(vr);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decFlowFrame(a:JsonArena, id:Int):BirResult<IrFlowFrameDesc, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var stateCount = switch (reqInt(a, o, "stateCount")) { case Err(m): return Err(m); case Ok(x): x; };
		var lv = switch (reqVal(a, o, "liveVarIdsByState")) { case Err(m): return Err(m); case Ok(x): x; };
		var outerArr = switch (asArr(a, lv)) { case Err(m): return Err(m); case Ok(x): x; };
		var liveRows:Array<Array<Int>> = [];
		var oStart = a.starts[outerArr];
		var oEnd = oStart + a.lens[outerArr];
		var oi = oStart;
		while (oi < oEnd) {
			var innerArr = switch (asArr(a, a.arrItems[oi])) { case Err(m): return Err(m); case Ok(x): x; };
			var row:Array<Int> = [];
			var iStart = a.starts[innerArr];
			var iEnd = iStart + a.lens[innerArr];
			var ii = iStart;
			while (ii < iEnd) {
				var itemId = a.arrItems[ii];
				if (a.kinds[itemId] != 2) return Err("expected int element in liveVarIdsByState");
				row.push(a.ints[itemId]);
				ii = ii + 1;
			}
			liveRows.push(row);
			oi = oi + 1;
		}
		var suspendSpanLines = switch (reqIntArray(a, o, "suspendSpanLines")) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({
			stateCount: stateCount,
			liveVarIdsByState: liveRows,
			suspendSpanLines: suspendSpanLines
		});
	}

	static function decDeferStack(a:JsonArena, id:Int):BirResult<IrDeferStackDesc, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var ev = switch (reqVal(a, o, "entries")) { case Err(m): return Err(m); case Ok(x): x; };
		var arrId = switch (asArr(a, ev)) { case Err(m): return Err(m); case Ok(x): x; };
		var entries:Array<IrDeferEntryDesc> = [];
		var start = a.starts[arrId];
		var end = start + a.lens[arrId];
		var i = start;
		while (i < end) {
			var eo = switch (asObj(a, a.arrItems[i])) { case Err(m): return Err(m); case Ok(x): x; };
			var eid = switch (reqInt(a, eo, "id")) { case Err(m): return Err(m); case Ok(x): x; };
			var scopeDepth = switch (reqInt(a, eo, "scopeDepth")) { case Err(m): return Err(m); case Ok(x): x; };
			var capturedVarIds = switch (reqIntArray(a, eo, "capturedVarIds")) { case Err(m): return Err(m); case Ok(x): x; };
			var spv = switch (reqVal(a, eo, "span")) { case Err(m): return Err(m); case Ok(x): x; };
			var esp = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
			entries.push({
				id: eid,
				scopeDepth: scopeDepth,
				capturedVarIds: capturedVarIds,
				span: esp
			});
			i = i + 1;
		}
		return Ok({entries: entries});
	}

	static function decFunc(a:JsonArena, id:Int):BirResult<IrFunc, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var av = switch (reqVal(a, o, "args")) { case Err(m): return Err(m); case Ok(x): x; };
		var args = switch (decVarList(a, av)) { case Err(m): return Err(m); case Ok(x): x; };
		var rv = switch (reqVal(a, o, "retTy")) { case Err(m): return Err(m); case Ok(x): x; };
		var retTy = switch (decType(a, rv)) { case Err(m): return Err(m); case Ok(x): x; };
		var bv = switch (reqVal(a, o, "body")) { case Err(m): return Err(m); case Ok(x): x; };
		var body:Null<IrExpr> = a.kinds[bv] == 0
			? null
			: switch (decExpr(a, bv)) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(a, o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
		var out:IrFunc = {args: args, retTy: retTy, body: body, span: span};
		var reStr = switch (getOptFieldStr(a, o, "resultEscape")) { case Err(m): return Err(m); case Ok(x): x; };
		if (reStr != null) {
			var re = IrTypeUtil.resultEscapeFromString(reStr);
			if (re == null) return Err("unknown resultEscape: " + reStr);
			out.resultEscape = re;
		}
		var ffId = findField(a, o, "flowFrame");
		if (ffId >= 0 && a.kinds[ffId] != 0) {
			switch (decFlowFrame(a, ffId)) {
				case Err(m): return Err("invalid flowFrame: " + m);
				case Ok(ff): out.flowFrame = ff;
			}
		}
		var dsId = findField(a, o, "deferStack");
		if (dsId >= 0 && a.kinds[dsId] != 0) {
			switch (decDeferStack(a, dsId)) {
				case Err(m): return Err("invalid deferStack: " + m);
				case Ok(ds): out.deferStack = ds;
			}
		}
		return Ok(out);
	}

	static function decExprList(a:JsonArena, id:Int):BirResult<Array<IrExpr>, String> {
		var arrId = switch (asArr(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var start = a.starts[arrId];
		var end = start + a.lens[arrId];
		var out:Array<IrExpr> = [];
		var i = start;
		while (i < end) {
			switch (decExpr(a, a.arrItems[i])) {
				case Err(m): return Err(m);
				case Ok(e): out.push(e);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decExpr(a:JsonArena, id:Int):BirResult<IrExpr, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var kv = switch (reqVal(a, o, "kind")) { case Err(m): return Err(m); case Ok(x): x; };
		var kind = switch (decExprKind(a, kv)) { case Err(m): return Err(m); case Ok(x): x; };
		var tv = switch (reqVal(a, o, "ty")) { case Err(m): return Err(m); case Ok(x): x; };
		var ty = switch (decType(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(a, o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
		var frStr = switch (reqStr(a, o, "floatRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var floatRole = IrTypeUtil.floatRoleFromString(frStr);
		if (floatRole == null) return Err("unknown floatRole: " + frStr);
		var umStr = switch (reqStr(a, o, "useMode")) { case Err(m): return Err(m); case Ok(x): x; };
		var useMode = IrTypeUtil.useModeFromString(umStr);
		if (useMode == null) return Err("unknown useMode: " + umStr);
		var taId = findField(a, o, "typeArgs");
		if (taId >= 0 && a.kinds[taId] != 0) {
			var typeArgs = switch (decTypeList(a, taId)) { case Err(m): return Err(m); case Ok(x): x; };
			return Ok({kind: kind, ty: ty, span: span, floatRole: floatRole, useMode: useMode, typeArgs: typeArgs});
		}
		return Ok({kind: kind, ty: ty, span: span, floatRole: floatRole, useMode: useMode});
	}

	static function decExprKind(a:JsonArena, id:Int):BirResult<IrExprKind, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(a, o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "const":
				var cv = switch (reqVal(a, o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decConst(a, cv)) { case Err(m): Err(m); case Ok(c): Ok(EConst(c)); }
			case "local":
				var vv = switch (reqVal(a, o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decVar(a, vv)) { case Err(m): Err(m); case Ok(vr): Ok(ELocal(vr)); }
			case "array":
				var tv = switch (reqVal(a, o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var iv = switch (reqVal(a, o, "i")) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decExpr(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
				var i = switch (decExpr(a, iv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EArray(t, i));
			case "binop":
				var opv = switch (reqVal(a, o, "op")) { case Err(m): return Err(m); case Ok(x): x; };
				var op = switch (decBinOp(a, opv)) { case Err(m): return Err(m); case Ok(x): x; };
				var lv = switch (reqVal(a, o, "l")) { case Err(m): return Err(m); case Ok(x): x; };
				var rv = switch (reqVal(a, o, "r")) { case Err(m): return Err(m); case Ok(x): x; };
				var l = switch (decExpr(a, lv)) { case Err(m): return Err(m); case Ok(x): x; };
				var r = switch (decExpr(a, rv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EBinOp(op, l, r));
			case "unop":
				var ops = switch (reqStr(a, o, "op")) { case Err(m): return Err(m); case Ok(x): x; };
				var op = unOpFromString(ops);
				if (op == null) return Err("unknown unop: " + ops);
				var post = switch (reqBool(a, o, "post")) { case Err(m): return Err(m); case Ok(x): x; };
				var ov = switch (reqVal(a, o, "o")) { case Err(m): return Err(m); case Ok(x): x; };
				var operand = switch (decExpr(a, ov)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EUnOp(op, post, operand));
			case "field":
				var tv = switch (reqVal(a, o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decExpr(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
				var n = switch (reqStr(a, o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var s = switch (reqBool(a, o, "s")) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EField(t, n, s));
			case "type_expr":
				switch (reqStr(a, o, "n")) { case Err(m): Err(m); case Ok(n): Ok(ETypeExpr(n)); }
			case "call":
				var cv = switch (reqVal(a, o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var av = switch (reqVal(a, o, "a")) { case Err(m): return Err(m); case Ok(x): x; };
				var c = switch (decExpr(a, cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var args = switch (decExprList(a, av)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ECall(c, args));
			case "new":
				var c = switch (reqStr(a, o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var tpv = switch (reqVal(a, o, "tp")) { case Err(m): return Err(m); case Ok(x): x; };
				var av = switch (reqVal(a, o, "a")) { case Err(m): return Err(m); case Ok(x): x; };
				var tp = switch (decTypeList(a, tpv)) { case Err(m): return Err(m); case Ok(x): x; };
				var args = switch (decExprList(a, av)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ENew(c, tp, args));
			case "fn":
				var fv = switch (reqVal(a, o, "f")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decFunc(a, fv)) { case Err(m): Err(m); case Ok(f): Ok(EFunction(f)); }
			case "var":
				var vv = switch (reqVal(a, o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				var vr = switch (decVar(a, vv)) { case Err(m): return Err(m); case Ok(x): x; };
				var iv = switch (reqVal(a, o, "i")) { case Err(m): return Err(m); case Ok(x): x; };
				var init:Null<IrExpr> = a.kinds[iv] == 0
					? null
					: switch (decExpr(a, iv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EVar(vr, init));
			case "block":
				var sv = switch (reqVal(a, o, "s")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decExprList(a, sv)) { case Err(m): Err(m); case Ok(s): Ok(EBlock(s)); }
			case "if":
				var cv = switch (reqVal(a, o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var tv = switch (reqVal(a, o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var ev = switch (reqVal(a, o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var c = switch (decExpr(a, cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decExpr(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
				var e:Null<IrExpr> = a.kinds[ev] == 0
					? null
					: switch (decExpr(a, ev)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EIf(c, t, e));
			case "range_for":
				var vv = switch (reqVal(a, o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				var sv = switch (reqVal(a, o, "s")) { case Err(m): return Err(m); case Ok(x): x; };
				var ev = switch (reqVal(a, o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var bv = switch (reqVal(a, o, "b")) { case Err(m): return Err(m); case Ok(x): x; };
				var vr = switch (decVar(a, vv)) { case Err(m): return Err(m); case Ok(x): x; };
				var s = switch (decExpr(a, sv)) { case Err(m): return Err(m); case Ok(x): x; };
				var e = switch (decExpr(a, ev)) { case Err(m): return Err(m); case Ok(x): x; };
				var b = switch (decExpr(a, bv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ERangeFor(vr, s, e, b));
			case "while":
				var cv = switch (reqVal(a, o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var bv = switch (reqVal(a, o, "b")) { case Err(m): return Err(m); case Ok(x): x; };
				var isDo = switch (reqBool(a, o, "do")) { case Err(m): return Err(m); case Ok(x): x; };
				var c = switch (decExpr(a, cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var b = switch (decExpr(a, bv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EWhile(c, b, isDo));
			case "switch":
				var sv = switch (reqVal(a, o, "s")) { case Err(m): return Err(m); case Ok(x): x; };
				var subj = switch (decExpr(a, sv)) { case Err(m): return Err(m); case Ok(x): x; };
				var cv = switch (reqVal(a, o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var carrId = switch (asArr(a, cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var cStart = a.starts[carrId];
				var cEnd = cStart + a.lens[carrId];
				var cases:Array<IrSwitchCase> = [];
				var i = cStart;
				while (i < cEnd) {
					var co = switch (asObj(a, a.arrItems[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var valsV = switch (reqVal(a, co, "v")) { case Err(m): return Err(m); case Ok(x): x; };
					var vals = switch (decExprList(a, valsV)) { case Err(m): return Err(m); case Ok(x): x; };
					var bodyV = switch (reqVal(a, co, "b")) { case Err(m): return Err(m); case Ok(x): x; };
					var body = switch (decExpr(a, bodyV)) { case Err(m): return Err(m); case Ok(x): x; };
					var spV = switch (reqVal(a, co, "span")) { case Err(m): return Err(m); case Ok(x): x; };
					var sp = switch (decSpan(a, spV)) { case Err(m): return Err(m); case Ok(x): x; };
					cases.push({values: vals, body: body, span: sp});
					i = i + 1;
				}
				var dv = switch (reqVal(a, o, "d")) { case Err(m): return Err(m); case Ok(x): x; };
				var defB:Null<IrExpr> = a.kinds[dv] == 0
					? null
					: switch (decExpr(a, dv)) { case Err(m): return Err(m); case Ok(x): x; };
				var ex = switch (reqBool(a, o, "ex")) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ESwitch(subj, cases, defB, ex));
			case "try":
				var bv = switch (reqVal(a, o, "b")) { case Err(m): return Err(m); case Ok(x): x; };
				var body = switch (decExpr(a, bv)) { case Err(m): return Err(m); case Ok(x): x; };
				var cv = switch (reqVal(a, o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var carrId = switch (asArr(a, cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var cStart = a.starts[carrId];
				var cEnd = cStart + a.lens[carrId];
				var catches:Array<IrCatch> = [];
				var i = cStart;
				while (i < cEnd) {
					var co = switch (asObj(a, a.arrItems[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var vv = switch (reqVal(a, co, "v")) { case Err(m): return Err(m); case Ok(x): x; };
					var vr = switch (decVar(a, vv)) { case Err(m): return Err(m); case Ok(x): x; };
					var cbv = switch (reqVal(a, co, "b")) { case Err(m): return Err(m); case Ok(x): x; };
					var cb = switch (decExpr(a, cbv)) { case Err(m): return Err(m); case Ok(x): x; };
					var spv = switch (reqVal(a, co, "span")) { case Err(m): return Err(m); case Ok(x): x; };
					var sp = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
					catches.push({local: vr, body: cb, span: sp});
					i = i + 1;
				}
				Ok(ETry(body, catches));
			case "return":
				var vv = switch (reqVal(a, o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				var val:Null<IrExpr> = a.kinds[vv] == 0
					? null
					: switch (decExpr(a, vv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EReturn(val));
			case "break": Ok(EBreak);
			case "continue": Ok(EContinue);
			case "throw":
				var vv = switch (reqVal(a, o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decExpr(a, vv)) { case Err(m): Err(m); case Ok(e): Ok(EThrow(e)); }
			case "cast":
				var ev = switch (reqVal(a, o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var tv = switch (reqVal(a, o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var cks = switch (reqStr(a, o, "ck")) { case Err(m): return Err(m); case Ok(x): x; };
				var ck = IrTypeUtil.castKindFromString(cks);
				if (ck == null) return Err("unknown castKind: " + cks);
				var e = switch (decExpr(a, ev)) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decType(a, tv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ECast(e, t, ck));
			case "array_decl":
				var ev = switch (reqVal(a, o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decExprList(a, ev)) { case Err(m): Err(m); case Ok(es): Ok(EArrayDecl(es)); }
			case "object_decl":
				var oid = switch (reqInt(a, o, "id")) { case Err(m): return Err(m); case Ok(x): x; };
				var fv = switch (reqVal(a, o, "f")) { case Err(m): return Err(m); case Ok(x): x; };
				var farrId = switch (asArr(a, fv)) { case Err(m): return Err(m); case Ok(x): x; };
				var fStart = a.starts[farrId];
				var fEnd = fStart + a.lens[farrId];
				var fields:Array<IrObjectField> = [];
				var i = fStart;
				while (i < fEnd) {
					var fo = switch (asObj(a, a.arrItems[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var fn = switch (reqStr(a, fo, "n")) { case Err(m): return Err(m); case Ok(x): x; };
					var fev = switch (reqVal(a, fo, "e")) { case Err(m): return Err(m); case Ok(x): x; };
					var fe = switch (decExpr(a, fev)) { case Err(m): return Err(m); case Ok(x): x; };
					var spv = switch (reqVal(a, fo, "span")) { case Err(m): return Err(m); case Ok(x): x; };
					var sp = switch (decSpan(a, spv)) { case Err(m): return Err(m); case Ok(x): x; };
					fields.push({name: fn, expr: fe, span: sp});
					i = i + 1;
				}
				Ok(EObjectDecl(oid, fields));
			case "meta":
				var mv = switch (reqVal(a, o, "m")) { case Err(m): return Err(m); case Ok(x): x; };
				var mEntry = switch (decMeta(a, mv)) { case Err(m): return Err(m); case Ok(x): x; };
				var ev = switch (reqVal(a, o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var e = switch (decExpr(a, ev)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EMeta(mEntry, e));
			case "enum_index":
				var ev = switch (reqVal(a, o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decExpr(a, ev)) { case Err(m): Err(m); case Ok(e): Ok(EEnumIndex(e)); }
			case "enum_param":
				var ev = switch (reqVal(a, o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var e = switch (decExpr(a, ev)) { case Err(m): return Err(m); case Ok(x): x; };
				var en = switch (reqStr(a, o, "en")) { case Err(m): return Err(m); case Ok(x): x; };
				var ct = switch (reqStr(a, o, "ct")) { case Err(m): return Err(m); case Ok(x): x; };
				var pi = switch (reqInt(a, o, "pi")) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EEnumParameter(e, en, ct, pi));
			case _: Err("unknown expr kind: " + k);
		};
	}

	static function decConst(a:JsonArena, id:Int):BirResult<IrConst, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(a, o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "int": switch (reqInt(a, o, "v")) { case Err(m): Err(m); case Ok(n): Ok(ICInt(n)); }
			case "float": switch (reqStr(a, o, "v")) { case Err(m): Err(m); case Ok(s): Ok(ICFloat(s)); }
			case "string": switch (reqStr(a, o, "v")) { case Err(m): Err(m); case Ok(s): Ok(ICString(s)); }
			case "bool": switch (reqBool(a, o, "v")) { case Err(m): Err(m); case Ok(b): Ok(ICBool(b)); }
			case "null": Ok(ICNull);
			case "this": Ok(ICThis);
			case "super": Ok(ICSuper);
			case _: Err("unknown const kind: " + k);
		};
	}

	static function decBinOp(a:JsonArena, id:Int):BirResult<IrBinOp, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(a, o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		if (k == "assign_op") {
			var innerV = switch (reqVal(a, o, "op")) { case Err(m): return Err(m); case Ok(x): x; };
			return switch (decBinOp(a, innerV)) { case Err(m): Err(m); case Ok(op): Ok(BOAssignOp(op)); };
		}
		var op = binOpFromString(k);
		return op == null ? Err("unknown binop: " + k) : Ok(op);
	}

	static function decDataTable(a:JsonArena, id:Int):BirResult<IrDataTable, String> {
		var o = switch (asObj(a, id)) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(a, o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var ks = switch (reqStr(a, o, "kind")) { case Err(m): return Err(m); case Ok(x): x; };
		var kind:IrDataKind = switch (ks) {
			case "ints": DKInts;
			case "strings": DKStrings;
			case "floats": DKFloats;
			case "bytes": DKBytes;
			case _: return Err("unknown data kind: " + ks);
		};
		var intValues = switch (reqIntArray(a, o, "intValues")) { case Err(m): return Err(m); case Ok(x): x; };
		var stringValues = switch (reqStrArray(a, o, "stringValues")) { case Err(m): return Err(m); case Ok(x): x; };
		var floatValues = switch (reqStrArray(a, o, "floatValues")) { case Err(m): return Err(m); case Ok(x): x; };
		var byteValues = switch (reqIntArray(a, o, "byteValues")) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(a, o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var tableId = switch (getOptFieldInt(a, o, "tableId")) { case Err(m): return Err(m); case Ok(x): x; };
		var chunkSize = switch (getOptFieldInt(a, o, "chunkSize")) { case Err(m): return Err(m); case Ok(x): x; };
		var isExported = switch (getOptFieldBool(a, o, "isExported")) { case Err(m): return Err(m); case Ok(x): x; };
		var shaHex = switch (getOptFieldStr(a, o, "sha256Prefix16")) { case Err(m): return Err(m); case Ok(x): x; };
		var dt:IrDataTable = {
			name: name,
			kind: kind,
			intValues: intValues,
			stringValues: stringValues,
			floatValues: floatValues,
			byteValues: byteValues,
			declOrder: declOrder
		};
		if (tableId != null) dt.tableId = tableId;
		if (chunkSize != null) dt.chunkSize = chunkSize;
		if (isExported != null) dt.isExported = isExported;
		if (shaHex != null) {
			switch (IrDataTableUtil.hexToBytes(shaHex)) {
				case Err(m): return Err(m);
				case Ok(b): dt.sha256Prefix16 = b;
			}
		}
		return Ok(dt);
	}

	// ---- Deterministic JSON stringifier ----

	static function stringify(a:JsonArena, id:Int):String {
		var parts:Array<String> = [];
		writeJson(a, id, parts);
		return parts.join("");
	}

	static function writeJson(a:JsonArena, id:Int, out:Array<String>):Void {
		var k = a.kinds[id];
		if (k == 0) {
			out.push("null");
		} else if (k == 1) {
			out.push(a.bools[id] ? "true" : "false");
		} else if (k == 2) {
			out.push(Std.string(a.ints[id]));
		} else if (k == 3) {
			writeEscapedString(a.strs[id], out);
		} else if (k == 4) {
			out.push("[");
			var start = a.starts[id];
			var len = a.lens[id];
			var i = 0;
			while (i < len) {
				if (i > 0) out.push(",");
				writeJson(a, a.arrItems[start + i], out);
				i = i + 1;
			}
			out.push("]");
		} else if (k == 5) {
			out.push("{");
			var start = a.starts[id];
			var len = a.lens[id];
			var i = 0;
			while (i < len) {
				if (i > 0) out.push(",");
				writeEscapedString(a.objKeys[start + i], out);
				out.push(":");
				writeJson(a, a.objVals[start + i], out);
				i = i + 1;
			}
			out.push("}");
		}
	}

	static function writeEscapedString(s:String, out:Array<String>):Void {
		out.push("\"");
		var i = 0;
		while (i < s.length) {
			var ch = s.charCodeAt(i);
			if (ch == 34) {
				out.push("\\\"");
			} else if (ch == 92) {
				out.push("\\\\");
			} else if (ch == 10) {
				out.push("\\n");
			} else if (ch == 13) {
				out.push("\\r");
			} else if (ch == 9) {
				out.push("\\t");
			} else if (ch == 8) {
				out.push("\\b");
			} else if (ch == 12) {
				out.push("\\f");
			} else if (ch != null && ch < 32) {
				out.push("\\u00" + hexByte(ch));
			} else {
				out.push(s.charAt(i));
			}
			i = i + 1;
		}
		out.push("\"");
	}

	static function hexByte(n:Int):String {
		var hex = "0123456789abcdef";
		return hex.charAt((n >> 4) & 0xF) + hex.charAt(n & 0xF);
	}

	static function trimRightCR(s:String):String {
		if (s.length > 0 && s.charCodeAt(s.length - 1) == 13) {
			return s.substr(0, s.length - 1);
		}
		return s;
	}

	// ---- Pure Boring JSON parser ----

	static function parseJson(a:JsonArena, input:String):BirResult<Int, String> {
		var pos = [0];
		skipWs(input, pos);
		var res = parseValue(a, input, pos);
		switch (res) {
			case Err(m): return Err(m);
			case Ok(id):
				skipWs(input, pos);
				if (pos[0] != input.length) {
					return Err("trailing characters at offset " + Std.string(pos[0]));
				}
				return Ok(id);
		}
	}

	static function skipWs(s:String, pos:Array<Int>):Void {
		while (pos[0] < s.length) {
			var c = s.charCodeAt(pos[0]);
			if (c == 32 || c == 9 || c == 10 || c == 13) {
				pos[0] = pos[0] + 1;
			} else {
				return;
			}
		}
	}

	static function parseValue(a:JsonArena, s:String, pos:Array<Int>):BirResult<Int, String> {
		skipWs(s, pos);
		if (pos[0] >= s.length) {
			return Err("unexpected end of JSON");
		}
		var c = s.charCodeAt(pos[0]);
		if (c == 123) return parseObject(a, s, pos);
		if (c == 91) return parseArray(a, s, pos);
		if (c == 34) return parseStringVal(a, s, pos);
		if (c == 116) return parseLiteral(a, s, pos, "true", 1, true);
		if (c == 102) return parseLiteral(a, s, pos, "false", 1, false);
		if (c == 110) return parseLiteral(a, s, pos, "null", 0, false);
		if (c == 45 || (c != null && c >= 48 && c <= 57)) return parseIntVal(a, s, pos);
		return Err("unexpected character at offset " + Std.string(pos[0]));
	}

	static function parseLiteral(a:JsonArena, s:String, pos:Array<Int>, lit:String, kind:Int, boolVal:Bool):BirResult<Int, String> {
		if (s.substr(pos[0], lit.length) == lit) {
			pos[0] = pos[0] + lit.length;
			return Ok(kind == 1 ? a.addBool(boolVal) : a.addNull());
		}
		return Err("expected " + lit + " at offset " + Std.string(pos[0]));
	}

	static function parseObject(a:JsonArena, s:String, pos:Array<Int>):BirResult<Int, String> {
		pos[0] = pos[0] + 1;
		skipWs(s, pos);
		var keys:Array<String> = [];
		var vals:Array<Int> = [];
		if (pos[0] < s.length && s.charCodeAt(pos[0]) == 125) {
			pos[0] = pos[0] + 1;
			return Ok(a.addObj(keys, vals));
		}
		while (true) {
			skipWs(s, pos);
			if (pos[0] >= s.length || s.charCodeAt(pos[0]) != 34) {
				return Err("expected string key at offset " + Std.string(pos[0]));
			}
			var key = switch (parseRawString(s, pos)) {
				case Err(m): return Err(m);
				case Ok(k): k;
			};
			skipWs(s, pos);
			if (pos[0] >= s.length || s.charCodeAt(pos[0]) != 58) {
				return Err("expected ':' at offset " + Std.string(pos[0]));
			}
			pos[0] = pos[0] + 1;
			var val = switch (parseValue(a, s, pos)) {
				case Err(m): return Err(m);
				case Ok(v): v;
			};
			keys.push(key);
			vals.push(val);
			skipWs(s, pos);
			if (pos[0] >= s.length) {
				return Err("unterminated object");
			}
			var sep = s.charCodeAt(pos[0]);
			if (sep == 125) {
				pos[0] = pos[0] + 1;
				return Ok(a.addObj(keys, vals));
			}
			if (sep != 44) {
				return Err("expected ',' or '}' at offset " + Std.string(pos[0]));
			}
			pos[0] = pos[0] + 1;
		}
	}

	static function parseArray(a:JsonArena, s:String, pos:Array<Int>):BirResult<Int, String> {
		pos[0] = pos[0] + 1;
		skipWs(s, pos);
		var items:Array<Int> = [];
		if (pos[0] < s.length && s.charCodeAt(pos[0]) == 93) {
			pos[0] = pos[0] + 1;
			return Ok(a.addArr(items));
		}
		while (true) {
			var val = switch (parseValue(a, s, pos)) {
				case Err(m): return Err(m);
				case Ok(v): v;
			};
			items.push(val);
			skipWs(s, pos);
			if (pos[0] >= s.length) {
				return Err("unterminated array");
			}
			var sep = s.charCodeAt(pos[0]);
			if (sep == 93) {
				pos[0] = pos[0] + 1;
				return Ok(a.addArr(items));
			}
			if (sep != 44) {
				return Err("expected ',' or ']' at offset " + Std.string(pos[0]));
			}
			pos[0] = pos[0] + 1;
		}
	}

	static function parseStringVal(a:JsonArena, s:String, pos:Array<Int>):BirResult<Int, String> {
		return switch (parseRawString(s, pos)) {
			case Err(m): Err(m);
			case Ok(str): Ok(a.addStr(str));
		};
	}

	static function parseRawString(s:String, pos:Array<Int>):BirResult<String, String> {
		pos[0] = pos[0] + 1;
		var runStart = pos[0];
		var hasEscape = false;
		var out:Array<String> = [];
		while (pos[0] < s.length) {
			var cur = pos[0];
			var c = s.charCodeAt(cur);
			pos[0] = cur + 1;
			if (c == 34) {
				if (!hasEscape) {
					return Ok(s.substring(runStart, cur));
				}
				if (cur > runStart) {
					out.push(s.substring(runStart, cur));
				}
				return Ok(out.join(""));
			}
			if (c != null && c < 0x20) {
				return Err("unescaped control character in string at offset " + Std.string(cur));
			}
			if (c == 92) {
				hasEscape = true;
				if (cur > runStart) {
					out.push(s.substring(runStart, cur));
				}
				if (pos[0] >= s.length) {
					return Err("unterminated escape sequence");
				}
				var esc = s.charCodeAt(pos[0]);
				pos[0] = pos[0] + 1;
				if (esc == 34) out.push("\"");
				else if (esc == 92) out.push("\\");
				else if (esc == 47) out.push("/");
				else if (esc == 110) out.push("\n");
				else if (esc == 114) out.push("\r");
				else if (esc == 116) out.push("\t");
				else if (esc == 98) out.push(String.fromCharCode(8));
				else if (esc == 102) out.push(String.fromCharCode(12));
				else if (esc == 117) {
					if (pos[0] + 4 > s.length) {
						return Err("truncated \\u escape");
					}
					var hex = s.substr(pos[0], 4);
					pos[0] = pos[0] + 4;
					var cp = parseHex4(hex);
					if (cp < 0) {
						return Err("invalid \\u escape: " + hex);
					}
					if (cp >= 0xD800 && cp <= 0xDBFF) {
						if (pos[0] + 6 > s.length || s.charCodeAt(pos[0]) != 92 || s.charCodeAt(pos[0] + 1) != 117) {
							return Err("unpaired high surrogate: \\u" + hex);
						}
						var lowHex = s.substr(pos[0] + 2, 4);
						var low = parseHex4(lowHex);
						if (low < 0) {
							return Err("invalid \\u escape: " + lowHex);
						}
						if (low < 0xDC00 || low > 0xDFFF) {
							return Err("expected low surrogate after \\u" + hex + ", got \\u" + lowHex);
						}
						pos[0] = pos[0] + 6;
						var scalar = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
						out.push(String.fromCharCode(scalar));
					} else if (cp >= 0xDC00 && cp <= 0xDFFF) {
						return Err("unpaired low surrogate: \\u" + hex);
					} else {
						out.push(String.fromCharCode(cp));
					}
				} else {
					return Err("invalid escape sequence at offset " + Std.string(pos[0]));
				}
				runStart = pos[0];
			}
		}
		return Err("unterminated string");
	}

	static function parseHex4(h:String):Int {
		var val = 0;
		var i = 0;
		while (i < 4) {
			var c = h.charCodeAt(i);
			var d = -1;
			if (c != null && c >= 48 && c <= 57) d = c - 48;
			else if (c != null && c >= 97 && c <= 102) d = 10 + (c - 97);
			else if (c != null && c >= 65 && c <= 70) d = 10 + (c - 65);
			if (d < 0) return -1;
			val = (val << 4) | d;
			i = i + 1;
		}
		return val;
	}

	static function parseIntVal(a:JsonArena, s:String, pos:Array<Int>):BirResult<Int, String> {
		var start = pos[0];
		if (s.charCodeAt(pos[0]) == 45) {
			pos[0] = pos[0] + 1;
		}
		var digitStart = pos[0];
		while (pos[0] < s.length) {
			var c = s.charCodeAt(pos[0]);
			if (c != null && c >= 48 && c <= 57) {
				pos[0] = pos[0] + 1;
			} else {
				break;
			}
		}
		if (pos[0] == digitStart) {
			return Err("invalid integer at offset " + Std.string(start));
		}
		var text = s.substr(start, pos[0] - start);
		var n = Std.parseInt(text);
		if (n == null) {
			var u = parseUnsigned32AsInt32(text);
			if (u == null) {
				return Err("integer overflow: " + text);
			}
			return Ok(a.addInt(u));
		}
		return Ok(a.addInt(n));
	}

	/**
	 * Parses unsigned 32-bit decimal integers in [2147483648, 4294967295]
	 * into their signed 32-bit two's-complement bit pattern without
	 * overflowing signed 32-bit Haxe Int arithmetic (used on targets such as
	 * eval/--interp where Std.parseInt returns null above Int32.MAX).
	 */
	static function parseUnsigned32AsInt32(text:String):Null<Int> {
		if (text.length == 0 || text.charCodeAt(0) == 45) {
			return null;
		}
		var i = 0;
		while (i < text.length - 1 && text.charCodeAt(i) == 48) {
			i = i + 1;
		}
		var digits = text.substr(i);
		if (digits.length > 10 || digits.length < 10) {
			return null;
		}
		var hi = Std.parseInt(digits.substr(0, 9));
		var loCode = digits.charCodeAt(9);
		if (hi == null || loCode == null || loCode < 48 || loCode > 57) {
			return null;
		}
		var lo = loCode - 48;
		if (hi < 214748364 || (hi == 214748364 && lo < 8)) {
			return null;
		}
		if (hi > 429496729 || (hi == 429496729 && lo > 5)) {
			return null;
		}
		var d = hi - 214748364;
		var q = lo - 8;
		if (q < 0) {
			d = d - 1;
			q = q + 10;
		}
		return (-2147483647 - 1) + (d * 10 + q);
	}
}

/**
 * Incremental line-by-line decoder for BIR JSONL programs.
 * Feeds one JSONL line at a time so multi-hundred-MiB files never need to be
 * loaded into a single contiguous string.
 */
class BirStreamDecoder {
	public var sawHeader:Bool;
	public var sawEnd:Bool;
	public var formatVersion:Int;
	public var mainModule:Null<String>;
	public var mainType:Null<String>;
	public var ownership:Null<OwnershipKind>;
	public var resultEscape:Null<ResultEscapeKind>;
	public var nonEscapingMut:Null<Bool>;
	public var containsCowContainer:Null<Bool>;
	public var originTag:Null<RecordOriginTag>;
	public var modules:Array<IrModule>;
	public var declCount:Int;
	public var dataCount:Int;
	public var lastModuleIdx:Int;
	var lineNum:Int;

	public function new() {
		sawHeader = false;
		sawEnd = false;
		formatVersion = BirCodec.FORMAT_VERSION;
		mainModule = null;
		mainType = null;
		ownership = null;
		resultEscape = null;
		nonEscapingMut = null;
		containsCowContainer = null;
		originTag = null;
		modules = [];
		declCount = 0;
		dataCount = 0;
		lastModuleIdx = -1;
		lineNum = 0;
	}

	public function feedLine(rawLine:String):BirResult<Bool, String> {
		lineNum = lineNum + 1;
		return BirCodec.decodeLineInto(rawLine, lineNum, this);
	}

	public function finish():BirResult<IrProgram, String> {
		if (!sawHeader) {
			return Err("missing header record");
		}
		if (!sawEnd) {
			return Err("missing end record");
		}
		var out:IrProgram = {
			formatVersion: formatVersion,
			modules: modules,
			mainModule: mainModule,
			mainType: mainType
		};
		if (ownership != null) out.ownership = ownership;
		if (resultEscape != null) out.resultEscape = resultEscape;
		if (nonEscapingMut != null) out.nonEscapingMut = nonEscapingMut;
		if (containsCowContainer != null) out.containsCowContainer = containsCowContainer;
		if (originTag != null) out.originTag = originTag;
		return Ok(out);
	}
}

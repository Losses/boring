package bir;

import bir.IrAst.IrBinOp;
import bir.IrAst.IrCatch;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumCtor;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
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
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;

/**
 * Strongly-typed JSON AST used internally by BirCodec so decoding never
 * depends on untyped casts or haxe.Json.
 */
enum JsonVal {
	JNull;
	JBool(v:Bool);
	JInt(v:Int);
	JStr(v:String);
	JArr(items:Array<JsonVal>);
	JObj(fields:Array<JsonField>);
}

typedef JsonField = {
	key:String,
	val:JsonVal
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

		var header:Array<JsonField> = [
			jf("rec", JStr("header")),
			jf("format", JStr(FORMAT_TAG)),
			jf("version", JInt(prog.formatVersion)),
			jf("mainModule", optStr(prog.mainModule)),
			jf("mainType", optStr(prog.mainType))
		];
		lines.push(stringify(JObj(header)));

		var mi = 0;
		while (mi < prog.modules.length) {
			var mod = prog.modules[mi];
			var modObj:Array<JsonField> = [
				jf("rec", JStr("module")),
				jf("name", JStr(mod.name)),
				jf("fileIdx", JInt(mod.fileIdx)),
				jf("filePath", JStr(mod.filePath)),
				jf("imports", strArray(mod.imports)),
				jf("span", encSpan(mod.span))
			];
			lines.push(stringify(JObj(modObj)));

			var di = 0;
			while (di < mod.decls.length) {
				var declLine:Array<JsonField> = [
					jf("rec", JStr("decl")),
					jf("module", JStr(mod.name)),
					jf("decl", encDecl(mod.decls[di]))
				];
				lines.push(stringify(JObj(declLine)));
				declCount = declCount + 1;
				di = di + 1;
			}

			var ti = 0;
			while (ti < mod.dataTables.length) {
				var dataLine:Array<JsonField> = [
					jf("rec", JStr("data")),
					jf("module", JStr(mod.name)),
					jf("table", encDataTable(mod.dataTables[ti]))
				];
				lines.push(stringify(JObj(dataLine)));
				dataCount = dataCount + 1;
				ti = ti + 1;
			}
			mi = mi + 1;
		}

		var endObj:Array<JsonField> = [
			jf("rec", JStr("end")),
			jf("moduleCount", JInt(prog.modules.length)),
			jf("declCount", JInt(declCount)),
			jf("dataTableCount", JInt(dataCount))
		];
		lines.push(stringify(JObj(endObj)));

		return lines.join("\n") + "\n";
	}

	public static function decodeProgram(jsonl:String):BirResult<IrProgram, String> {
		var rawLines = jsonl.split("\n");
		var sawHeader = false;
		var sawEnd = false;
		var formatVersion = FORMAT_VERSION;
		var mainModule:Null<String> = null;
		var mainType:Null<String> = null;
		var modules:Array<IrModule> = [];
		var declCount = 0;
		var dataCount = 0;

		var li = 0;
		while (li < rawLines.length) {
			var line = trimRightCR(rawLines[li]);
			li = li + 1;
			if (line.length == 0) {
				continue;
			}
			var parsed = parseJson(line);
			var obj = switch (parsed) {
				case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
				case Ok(v):
					switch (v) {
						case JObj(fields): fields;
						case _: return Err("line " + Std.string(li) + ": expected JSON object");
					}
			};
			var recTag = switch (reqStr(obj, "rec")) {
				case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
				case Ok(s): s;
			};
			if (recTag == "header") {
				if (sawHeader) {
					return Err("line " + Std.string(li) + ": duplicate header record");
				}
				var fmt = switch (reqStr(obj, "format")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(s): s;
				};
				if (fmt != FORMAT_TAG) {
					return Err("line " + Std.string(li) + ": unsupported format " + fmt);
				}
				formatVersion = switch (reqInt(obj, "version")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				mainModule = switch (getOptStr(obj, "mainModule")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				mainType = switch (getOptStr(obj, "mainType")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				sawHeader = true;
			} else if (recTag == "module") {
				if (!sawHeader) {
					return Err("line " + Std.string(li) + ": module record before header");
				}
				var name = switch (reqStr(obj, "name")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(s): s;
				};
				var fileIdx = switch (reqInt(obj, "fileIdx")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				var filePath = switch (reqStr(obj, "filePath")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(s): s;
				};
				var imports = switch (reqStrArray(obj, "imports")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(a): a;
				};
				var span = switch (reqVal(obj, "span")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(sv):
						switch (decSpan(sv)) {
							case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
							case Ok(sp): sp;
						}
				};
				modules.push({
					name: name,
					fileIdx: fileIdx,
					filePath: filePath,
					imports: imports,
					decls: [],
					dataTables: [],
					span: span
				});
			} else if (recTag == "decl") {
				var modName = switch (reqStr(obj, "module")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(s): s;
				};
				var targetMod = findModuleByName(modules, modName);
				if (targetMod == null) {
					return Err("line " + Std.string(li) + ": decl references unknown module " + modName);
				}
				var declVal = switch (reqVal(obj, "decl")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				switch (decDecl(declVal)) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(d):
						targetMod.decls.push(d);
						declCount = declCount + 1;
				}
			} else if (recTag == "data") {
				var modName = switch (reqStr(obj, "module")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(s): s;
				};
				var targetMod = findModuleByName(modules, modName);
				if (targetMod == null) {
					return Err("line " + Std.string(li) + ": data references unknown module " + modName);
				}
				var tblVal = switch (reqVal(obj, "table")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				switch (decDataTable(tblVal)) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(dt):
						targetMod.dataTables.push(dt);
						dataCount = dataCount + 1;
				}
			} else if (recTag == "end") {
				var expectedMods = switch (reqInt(obj, "moduleCount")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				var expectedDecls = switch (reqInt(obj, "declCount")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				var expectedData = switch (reqInt(obj, "dataTableCount")) {
					case Err(msg): return Err("line " + Std.string(li) + ": " + msg);
					case Ok(v): v;
				};
				if (expectedMods != modules.length || expectedDecls != declCount || expectedData != dataCount) {
					return Err("line " + Std.string(li) + ": end record counts do not match stream");
				}
				sawEnd = true;
			} else {
				return Err("line " + Std.string(li) + ": unknown record tag " + recTag);
			}
		}

		if (!sawHeader) {
			return Err("missing header record");
		}
		if (!sawEnd) {
			return Err("missing end record");
		}
		return Ok({
			formatVersion: formatVersion,
			modules: modules,
			mainModule: mainModule,
			mainType: mainType
		});
	}

	// ---- Encoders ----

	static function jf(key:String, val:JsonVal):JsonField {
		return {key: key, val: val};
	}

	static function optStr(s:Null<String>):JsonVal {
		return s == null ? JNull : JStr(s);
	}

	static function strArray(items:Array<String>):JsonVal {
		var out:Array<JsonVal> = [];
		var i = 0;
		while (i < items.length) {
			out.push(JStr(items[i]));
			i = i + 1;
		}
		return JArr(out);
	}

	static function intArray(items:Array<Int>):JsonVal {
		var out:Array<JsonVal> = [];
		var i = 0;
		while (i < items.length) {
			out.push(JInt(items[i]));
			i = i + 1;
		}
		return JArr(out);
	}

	static function encSpan(sp:IrSpan):JsonVal {
		return JObj([
			jf("fileIdx", JInt(sp.fileIdx)),
			jf("start", JInt(sp.start)),
			jf("end", JInt(sp.end)),
			jf("line", JInt(sp.line)),
			jf("col", JInt(sp.col))
		]);
	}

	static function encMeta(m:IrMetaEntry):JsonVal {
		return JObj([jf("name", JStr(m.name)), jf("params", strArray(m.params))]);
	}

	static function encMetaList(items:Array<IrMetaEntry>):JsonVal {
		var out:Array<JsonVal> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encMeta(items[i]));
			i = i + 1;
		}
		return JArr(out);
	}

	static function encTypeParam(tp:IrTypeParamInfo):JsonVal {
		var cs:Array<JsonVal> = [];
		var i = 0;
		while (i < tp.constraints.length) {
			cs.push(encType(tp.constraints[i]));
			i = i + 1;
		}
		return JObj([
			jf("name", JStr(tp.name)),
			jf("ownerId", JInt(tp.ownerId)),
			jf("constraints", JArr(cs))
		]);
	}

	static function encTypeParamList(items:Array<IrTypeParamInfo>):JsonVal {
		var out:Array<JsonVal> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encTypeParam(items[i]));
			i = i + 1;
		}
		return JArr(out);
	}

	static function encTypeList(items:Array<IrType>):JsonVal {
		var out:Array<JsonVal> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encType(items[i]));
			i = i + 1;
		}
		return JArr(out);
	}

	static function encType(ty:IrType):JsonVal {
		return switch (ty) {
			case TVoid: JObj([jf("k", JStr("void"))]);
			case TBool: JObj([jf("k", JStr("bool"))]);
			case TInt(width): JObj([jf("k", JStr("int")), jf("w", JInt(width))]);
			case TFloat(role): JObj([jf("k", JStr("float")), jf("r", JStr(IrTypeUtil.floatRoleToString(role)))]);
			case TString: JObj([jf("k", JStr("string"))]);
			case TNull(inner): JObj([jf("k", JStr("null")), jf("t", encType(inner))]);
			case TClass(name, params): JObj([jf("k", JStr("class")), jf("n", JStr(name)), jf("p", encTypeList(params))]);
			case TInterface(name, params): JObj([jf("k", JStr("interface")), jf("n", JStr(name)), jf("p", encTypeList(params))]);
			case TEnum(name, params): JObj([jf("k", JStr("enum")), jf("n", JStr(name)), jf("p", encTypeList(params))]);
			case TAbstract(name, params, underlying):
				JObj([jf("k", JStr("abstract")), jf("n", JStr(name)), jf("p", encTypeList(params)), jf("u", encType(underlying))]);
			case TTypedef(typeId, name, params, target):
				JObj([
					jf("k", JStr("typedef")),
					jf("id", JInt(typeId)),
					jf("n", JStr(name)),
					jf("p", encTypeList(params)),
					jf("t", encType(target))
				]);
			case TAnon(typeId, fields):
				var fs:Array<JsonVal> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					fs.push(JObj([
						jf("n", JStr(f.name)),
						jf("t", encType(f.ty)),
						jf("opt", JBool(f.isOptional)),
						jf("fin", JBool(f.isFinal))
					]));
					i = i + 1;
				}
				JObj([jf("k", JStr("anon")), jf("id", JInt(typeId)), jf("f", JArr(fs))]);
			case TFn(args, ret):
				var as:Array<JsonVal> = [];
				var i = 0;
				while (i < args.length) {
					var a = args[i];
					as.push(JObj([
						jf("n", JStr(a.name)),
						jf("t", encType(a.ty)),
						jf("opt", JBool(a.isOptional))
					]));
					i = i + 1;
				}
				JObj([jf("k", JStr("fn")), jf("a", JArr(as)), jf("r", encType(ret))]);
			case TParam(info):
				JObj([jf("k", JStr("param")), jf("i", encTypeParam(info))]);
			case TTypeRef(target):
				JObj([jf("k", JStr("typeref")), jf("t", encType(target))]);
			case TError:
				JObj([jf("k", JStr("error"))]);
		};
	}

	static function encClassKind(ck:IrClassKind):JsonVal {
		return switch (ck) {
			case CKNormal: JObj([jf("k", JStr("normal"))]);
			case CKAbstractImpl(name): JObj([jf("k", JStr("abstract_impl")), jf("n", JStr(name))]);
			case CKExtension: JObj([jf("k", JStr("extension"))]);
			case CKTopLevel: JObj([jf("k", JStr("top_level"))]);
		};
	}

	static function encDecl(decl:IrTypeDecl):JsonVal {
		return switch (decl) {
			case IDClass(d): encClassDecl("class", d);
			case IDInterface(d): encClassDecl("interface", d);
			case IDEnum(d): encEnumDecl(d);
			case IDAbstract(d): encAbstractDecl(d);
			case IDTypedef(d): encTypedefDecl(d);
		};
	}

	static function encClassDecl(kind:String, d:IrClassDecl):JsonVal {
		return JObj([
			jf("k", JStr(kind)),
			jf("typeId", JInt(d.typeId)),
			jf("fullName", JStr(d.fullName)),
			jf("pack", strArray(d.pack)),
			jf("name", JStr(d.name)),
			jf("meta", encMetaList(d.meta)),
			jf("metaFlags", JInt(d.metaFlags)),
			jf("reprRole", JStr(IrTypeUtil.reprRoleToString(d.reprRole))),
			jf("capFlags", JInt(d.capFlags)),
			jf("classKind", encClassKind(d.classKind)),
			jf("typeParams", encTypeParamList(d.typeParams)),
			jf("superClass", d.superClass == null ? JNull : encType(d.superClass)),
			jf("interfaces", encTypeList(d.interfaces)),
			jf("ctor", d.ctor == null ? JNull : encField(d.ctor)),
			jf("fields", encFieldList(d.fields)),
			jf("statics", encFieldList(d.statics)),
			jf("declOrder", JInt(d.declOrder)),
			jf("span", encSpan(d.span))
		]);
	}

	static function encEnumDecl(d:IrEnumDecl):JsonVal {
		var cs:Array<JsonVal> = [];
		var i = 0;
		while (i < d.ctors.length) {
			var c = d.ctors[i];
			cs.push(JObj([
				jf("name", JStr(c.name)),
				jf("index", JInt(c.index)),
				jf("args", encVarList(c.args)),
				jf("ty", encType(c.ty)),
				jf("declOrder", JInt(c.declOrder)),
				jf("span", encSpan(c.span))
			]));
			i = i + 1;
		}
		return JObj([
			jf("k", JStr("enum")),
			jf("typeId", JInt(d.typeId)),
			jf("fullName", JStr(d.fullName)),
			jf("pack", strArray(d.pack)),
			jf("name", JStr(d.name)),
			jf("meta", encMetaList(d.meta)),
			jf("metaFlags", JInt(d.metaFlags)),
			jf("reprRole", JStr(IrTypeUtil.reprRoleToString(d.reprRole))),
			jf("capFlags", JInt(d.capFlags)),
			jf("typeParams", encTypeParamList(d.typeParams)),
			jf("ctors", JArr(cs)),
			jf("declOrder", JInt(d.declOrder)),
			jf("span", encSpan(d.span))
		]);
	}

	static function encAbstractDecl(d:IrAbstractDecl):JsonVal {
		return JObj([
			jf("k", JStr("abstract")),
			jf("typeId", JInt(d.typeId)),
			jf("fullName", JStr(d.fullName)),
			jf("implFullName", JStr(d.implFullName)),
			jf("pack", strArray(d.pack)),
			jf("name", JStr(d.name)),
			jf("meta", encMetaList(d.meta)),
			jf("metaFlags", JInt(d.metaFlags)),
			jf("reprRole", JStr(IrTypeUtil.reprRoleToString(d.reprRole))),
			jf("capFlags", JInt(d.capFlags)),
			jf("typeParams", encTypeParamList(d.typeParams)),
			jf("underlying", encType(d.underlying)),
			jf("fromTypes", encTypeList(d.fromTypes)),
			jf("toTypes", encTypeList(d.toTypes)),
			jf("fields", encFieldList(d.fields)),
			jf("statics", encFieldList(d.statics)),
			jf("declOrder", JInt(d.declOrder)),
			jf("span", encSpan(d.span))
		]);
	}

	static function encTypedefDecl(d:IrTypedefDecl):JsonVal {
		return JObj([
			jf("k", JStr("typedef")),
			jf("typeId", JInt(d.typeId)),
			jf("fullName", JStr(d.fullName)),
			jf("pack", strArray(d.pack)),
			jf("name", JStr(d.name)),
			jf("meta", encMetaList(d.meta)),
			jf("metaFlags", JInt(d.metaFlags)),
			jf("typeParams", encTypeParamList(d.typeParams)),
			jf("target", encType(d.target)),
			jf("declOrder", JInt(d.declOrder)),
			jf("span", encSpan(d.span))
		]);
	}

	static function encFieldList(items:Array<IrField>):JsonVal {
		var out:Array<JsonVal> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encField(items[i]));
			i = i + 1;
		}
		return JArr(out);
	}

	static function encField(f:IrField):JsonVal {
		var kindVal = switch (f.kind) {
			case IFKVar(isFinal, isConst):
				JObj([jf("k", JStr("var")), jf("isFinal", JBool(isFinal)), jf("isConst", JBool(isConst))]);
			case IFKMethod(func):
				JObj([jf("k", JStr("method")), jf("func", encFunc(func))]);
		};
		return JObj([
			jf("name", JStr(f.name)),
			jf("meta", encMetaList(f.meta)),
			jf("isPublic", JBool(f.isPublic)),
			jf("isStatic", JBool(f.isStatic)),
			jf("isFinal", JBool(f.isFinal)),
			jf("isInline", JBool(f.isInline)),
			jf("isOverride", JBool(f.isOverride)),
			jf("isExtern", JBool(f.isExtern)),
			jf("ty", encType(f.ty)),
			jf("kind", kindVal),
			jf("init", f.init == null ? JNull : encExpr(f.init)),
			jf("declOrder", JInt(f.declOrder)),
			jf("span", encSpan(f.span))
		]);
	}

	static function encVar(v:IrVar):JsonVal {
		return JObj([
			jf("id", JInt(v.id)),
			jf("name", JStr(v.name)),
			jf("ty", encType(v.ty)),
			jf("isMutable", JBool(v.isMutable)),
			jf("isInout", JBool(v.isInout)),
			jf("isCaptured", JBool(v.isCaptured)),
			jf("floatRole", JStr(IrTypeUtil.floatRoleToString(v.floatRole))),
			jf("useMode", JStr(IrTypeUtil.useModeToString(v.useMode))),
			jf("span", encSpan(v.span))
		]);
	}

	static function encVarList(items:Array<IrVar>):JsonVal {
		var out:Array<JsonVal> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encVar(items[i]));
			i = i + 1;
		}
		return JArr(out);
	}

	static function encFunc(fn:IrFunc):JsonVal {
		return JObj([
			jf("args", encVarList(fn.args)),
			jf("retTy", encType(fn.retTy)),
			jf("body", fn.body == null ? JNull : encExpr(fn.body)),
			jf("span", encSpan(fn.span))
		]);
	}

	static function encExprList(items:Array<IrExpr>):JsonVal {
		var out:Array<JsonVal> = [];
		var i = 0;
		while (i < items.length) {
			out.push(encExpr(items[i]));
			i = i + 1;
		}
		return JArr(out);
	}

	static function encExpr(e:IrExpr):JsonVal {
		return JObj([
			jf("kind", encExprKind(e.kind)),
			jf("ty", encType(e.ty)),
			jf("span", encSpan(e.span)),
			jf("floatRole", JStr(IrTypeUtil.floatRoleToString(e.floatRole))),
			jf("useMode", JStr(IrTypeUtil.useModeToString(e.useMode)))
		]);
	}

	static function encExprKind(ek:IrExprKind):JsonVal {
		return switch (ek) {
			case EConst(c): JObj([jf("k", JStr("const")), jf("c", encConst(c))]);
			case ELocal(v): JObj([jf("k", JStr("local")), jf("v", encVar(v))]);
			case EArray(target, idx): JObj([jf("k", JStr("array")), jf("t", encExpr(target)), jf("i", encExpr(idx))]);
			case EBinOp(op, lhs, rhs): JObj([jf("k", JStr("binop")), jf("op", encBinOp(op)), jf("l", encExpr(lhs)), jf("r", encExpr(rhs))]);
			case EUnOp(op, post, operand): JObj([jf("k", JStr("unop")), jf("op", JStr(unOpToString(op))), jf("post", JBool(post)), jf("o", encExpr(operand))]);
			case EField(target, name, isStatic): JObj([jf("k", JStr("field")), jf("t", encExpr(target)), jf("n", JStr(name)), jf("s", JBool(isStatic))]);
			case ETypeExpr(fullName): JObj([jf("k", JStr("type_expr")), jf("n", JStr(fullName))]);
			case ECall(callee, args): JObj([jf("k", JStr("call")), jf("c", encExpr(callee)), jf("a", encExprList(args))]);
			case ENew(cls, tps, args): JObj([jf("k", JStr("new")), jf("c", JStr(cls)), jf("tp", encTypeList(tps)), jf("a", encExprList(args))]);
			case EFunction(fn): JObj([jf("k", JStr("fn")), jf("f", encFunc(fn))]);
			case EVar(v, init): JObj([jf("k", JStr("var")), jf("v", encVar(v)), jf("i", init == null ? JNull : encExpr(init))]);
			case EBlock(stmts): JObj([jf("k", JStr("block")), jf("s", encExprList(stmts))]);
			case EIf(cond, th, el): JObj([jf("k", JStr("if")), jf("c", encExpr(cond)), jf("t", encExpr(th)), jf("e", el == null ? JNull : encExpr(el))]);
			case ERangeFor(iterVar, st, en, body):
				JObj([jf("k", JStr("range_for")), jf("v", encVar(iterVar)), jf("s", encExpr(st)), jf("e", encExpr(en)), jf("b", encExpr(body))]);
			case EWhile(cond, body, isDo):
				JObj([jf("k", JStr("while")), jf("c", encExpr(cond)), jf("b", encExpr(body)), jf("do", JBool(isDo))]);
			case ESwitch(subj, cases, defB, ex):
				var cs:Array<JsonVal> = [];
				var i = 0;
				while (i < cases.length) {
					var c = cases[i];
					cs.push(JObj([jf("v", encExprList(c.values)), jf("b", encExpr(c.body)), jf("span", encSpan(c.span))]));
					i = i + 1;
				}
				JObj([
					jf("k", JStr("switch")),
					jf("s", encExpr(subj)),
					jf("c", JArr(cs)),
					jf("d", defB == null ? JNull : encExpr(defB)),
					jf("ex", JBool(ex))
				]);
			case ETry(body, catches):
				var cs:Array<JsonVal> = [];
				var i = 0;
				while (i < catches.length) {
					var c = catches[i];
					cs.push(JObj([jf("v", encVar(c.local)), jf("b", encExpr(c.body)), jf("span", encSpan(c.span))]));
					i = i + 1;
				}
				JObj([jf("k", JStr("try")), jf("b", encExpr(body)), jf("c", JArr(cs))]);
			case EReturn(v): JObj([jf("k", JStr("return")), jf("v", v == null ? JNull : encExpr(v))]);
			case EBreak: JObj([jf("k", JStr("break"))]);
			case EContinue: JObj([jf("k", JStr("continue"))]);
			case EThrow(v): JObj([jf("k", JStr("throw")), jf("v", encExpr(v))]);
			case ECast(inner, targetTy, ck):
				JObj([jf("k", JStr("cast")), jf("e", encExpr(inner)), jf("t", encType(targetTy)), jf("ck", JStr(IrTypeUtil.castKindToString(ck)))]);
			case EArrayDecl(elems): JObj([jf("k", JStr("array_decl")), jf("e", encExprList(elems))]);
			case EObjectDecl(typeId, fields):
				var fs:Array<JsonVal> = [];
				var i = 0;
				while (i < fields.length) {
					var f = fields[i];
					fs.push(JObj([jf("n", JStr(f.name)), jf("e", encExpr(f.expr)), jf("span", encSpan(f.span))]));
					i = i + 1;
				}
				JObj([jf("k", JStr("object_decl")), jf("id", JInt(typeId)), jf("f", JArr(fs))]);
			case EMeta(m, inner): JObj([jf("k", JStr("meta")), jf("m", encMeta(m)), jf("e", encExpr(inner))]);
			case EEnumIndex(inner): JObj([jf("k", JStr("enum_index")), jf("e", encExpr(inner))]);
			case EEnumParameter(inner, en, ct, pi):
				JObj([jf("k", JStr("enum_param")), jf("e", encExpr(inner)), jf("en", JStr(en)), jf("ct", JStr(ct)), jf("pi", JInt(pi))]);
		};
	}

	static function encConst(c:IrConst):JsonVal {
		return switch (c) {
			case ICInt(v): JObj([jf("k", JStr("int")), jf("v", JInt(v))]);
			case ICFloat(v): JObj([jf("k", JStr("float")), jf("v", JStr(v))]);
			case ICString(v): JObj([jf("k", JStr("string")), jf("v", JStr(v))]);
			case ICBool(v): JObj([jf("k", JStr("bool")), jf("v", JBool(v))]);
			case ICNull: JObj([jf("k", JStr("null"))]);
			case ICThis: JObj([jf("k", JStr("this"))]);
			case ICSuper: JObj([jf("k", JStr("super"))]);
		};
	}

	static function encBinOp(op:IrBinOp):JsonVal {
		return switch (op) {
			case BOAssignOp(inner): JObj([jf("k", JStr("assign_op")), jf("op", encBinOp(inner))]);
			case _: JObj([jf("k", JStr(binOpToString(op)))]);
		};
	}

	static function encDataTable(dt:IrDataTable):JsonVal {
		var kindStr = switch (dt.kind) {
			case DKInts: "ints";
			case DKStrings: "strings";
			case DKFloats: "floats";
			case DKBytes: "bytes";
		};
		return JObj([
			jf("name", JStr(dt.name)),
			jf("kind", JStr(kindStr)),
			jf("intValues", intArray(dt.intValues)),
			jf("stringValues", strArray(dt.stringValues)),
			jf("floatValues", strArray(dt.floatValues)),
			jf("byteValues", intArray(dt.byteValues)),
			jf("declOrder", JInt(dt.declOrder))
		]);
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

	// ---- Decoders ----

	static function findModuleByName(modules:Array<IrModule>, name:String):Null<IrModule> {
		var i = 0;
		while (i < modules.length) {
			if (modules[i].name == name) {
				return modules[i];
			}
			i = i + 1;
		}
		return null;
	}

	static function asObj(v:JsonVal):BirResult<Array<JsonField>, String> {
		return switch (v) {
			case JObj(fields): Ok(fields);
			case _: Err("expected object");
		};
	}

	static function asArr(v:JsonVal):BirResult<Array<JsonVal>, String> {
		return switch (v) {
			case JArr(items): Ok(items);
			case _: Err("expected array");
		};
	}

	static function findField(fields:Array<JsonField>, key:String):Null<JsonVal> {
		var i = 0;
		while (i < fields.length) {
			if (fields[i].key == key) {
				return fields[i].val;
			}
			i = i + 1;
		}
		return null;
	}

	static function reqVal(fields:Array<JsonField>, key:String):BirResult<JsonVal, String> {
		var v = findField(fields, key);
		return v == null ? Err("missing field: " + key) : Ok(v);
	}

	static function reqStr(fields:Array<JsonField>, key:String):BirResult<String, String> {
		return switch (reqVal(fields, key)) {
			case Err(m): Err(m);
			case Ok(v):
				switch (v) {
					case JStr(s): Ok(s);
					case _: Err("expected string for field: " + key);
				}
		};
	}

	static function getOptStr(fields:Array<JsonField>, key:String):BirResult<Null<String>, String> {
		return switch (reqVal(fields, key)) {
			case Err(m): Err(m);
			case Ok(v):
				switch (v) {
					case JNull: Ok(null);
					case JStr(s): Ok(s);
					case _: Err("expected string or null for field: " + key);
				}
		};
	}

	static function reqInt(fields:Array<JsonField>, key:String):BirResult<Int, String> {
		return switch (reqVal(fields, key)) {
			case Err(m): Err(m);
			case Ok(v):
				switch (v) {
					case JInt(n): Ok(n);
					case _: Err("expected int for field: " + key);
				}
		};
	}

	static function reqBool(fields:Array<JsonField>, key:String):BirResult<Bool, String> {
		return switch (reqVal(fields, key)) {
			case Err(m): Err(m);
			case Ok(v):
				switch (v) {
					case JBool(b): Ok(b);
					case _: Err("expected bool for field: " + key);
				}
		};
	}

	static function reqStrArray(fields:Array<JsonField>, key:String):BirResult<Array<String>, String> {
		return switch (reqVal(fields, key)) {
			case Err(m): Err(m);
			case Ok(v):
				switch (asArr(v)) {
					case Err(m): Err(m);
					case Ok(items):
						var out:Array<String> = [];
						var i = 0;
						while (i < items.length) {
							switch (items[i]) {
								case JStr(s): out.push(s);
								case _: return Err("expected string element in " + key);
							}
							i = i + 1;
						}
						Ok(out);
				}
		};
	}

	static function reqIntArray(fields:Array<JsonField>, key:String):BirResult<Array<Int>, String> {
		return switch (reqVal(fields, key)) {
			case Err(m): Err(m);
			case Ok(v):
				switch (asArr(v)) {
					case Err(m): Err(m);
					case Ok(items):
						var out:Array<Int> = [];
						var i = 0;
						while (i < items.length) {
							switch (items[i]) {
								case JInt(n): out.push(n);
								case _: return Err("expected int element in " + key);
							}
							i = i + 1;
						}
						Ok(out);
				}
		};
	}

	static function decSpan(v:JsonVal):BirResult<IrSpan, String> {
		var o = switch (asObj(v)) {
			case Err(m): return Err(m);
			case Ok(f): f;
		};
		var fileIdx = switch (reqInt(o, "fileIdx")) { case Err(m): return Err(m); case Ok(x): x; };
		var start = switch (reqInt(o, "start")) { case Err(m): return Err(m); case Ok(x): x; };
		var end = switch (reqInt(o, "end")) { case Err(m): return Err(m); case Ok(x): x; };
		var line = switch (reqInt(o, "line")) { case Err(m): return Err(m); case Ok(x): x; };
		var col = switch (reqInt(o, "col")) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({fileIdx: fileIdx, start: start, end: end, line: line, col: col});
	}

	static function decMetaList(v:JsonVal):BirResult<Array<IrMetaEntry>, String> {
		var arr = switch (asArr(v)) { case Err(m): return Err(m); case Ok(a): a; };
		var out:Array<IrMetaEntry> = [];
		var i = 0;
		while (i < arr.length) {
			var o = switch (asObj(arr[i])) { case Err(m): return Err(m); case Ok(f): f; };
			var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
			var params = switch (reqStrArray(o, "params")) { case Err(m): return Err(m); case Ok(x): x; };
			out.push({name: name, params: params});
			i = i + 1;
		}
		return Ok(out);
	}

	static function decTypeParam(v:JsonVal):BirResult<IrTypeParamInfo, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(f): f; };
		var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var ownerId = switch (reqInt(o, "ownerId")) { case Err(m): return Err(m); case Ok(x): x; };
		var cv = switch (reqVal(o, "constraints")) { case Err(m): return Err(m); case Ok(x): x; };
		var cs = switch (decTypeList(cv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({name: name, ownerId: ownerId, constraints: cs});
	}

	static function decTypeParamList(v:JsonVal):BirResult<Array<IrTypeParamInfo>, String> {
		var arr = switch (asArr(v)) { case Err(m): return Err(m); case Ok(a): a; };
		var out:Array<IrTypeParamInfo> = [];
		var i = 0;
		while (i < arr.length) {
			switch (decTypeParam(arr[i])) {
				case Err(m): return Err(m);
				case Ok(tp): out.push(tp);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decTypeList(v:JsonVal):BirResult<Array<IrType>, String> {
		var arr = switch (asArr(v)) { case Err(m): return Err(m); case Ok(a): a; };
		var out:Array<IrType> = [];
		var i = 0;
		while (i < arr.length) {
			switch (decType(arr[i])) {
				case Err(m): return Err(m);
				case Ok(t): out.push(t);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decType(v:JsonVal):BirResult<IrType, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(f): f; };
		var k = switch (reqStr(o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "void": Ok(TVoid);
			case "bool": Ok(TBool);
			case "int":
				switch (reqInt(o, "w")) { case Err(m): Err(m); case Ok(w): Ok(TInt(w)); }
			case "float":
				switch (reqStr(o, "r")) {
					case Err(m): Err(m);
					case Ok(rs):
						var r = IrTypeUtil.floatRoleFromString(rs);
						r == null ? Err("invalid float role: " + rs) : Ok(TFloat(r));
				}
			case "string": Ok(TString);
			case "null":
				switch (reqVal(o, "t")) {
					case Err(m): Err(m);
					case Ok(tv):
						switch (decType(tv)) { case Err(m): Err(m); case Ok(t): Ok(TNull(t)); }
				}
			case "class":
				var n = switch (reqStr(o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decTypeList(pv)) { case Err(m): Err(m); case Ok(ps): Ok(TClass(n, ps)); }
			case "interface":
				var n = switch (reqStr(o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decTypeList(pv)) { case Err(m): Err(m); case Ok(ps): Ok(TInterface(n, ps)); }
			case "enum":
				var n = switch (reqStr(o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decTypeList(pv)) { case Err(m): Err(m); case Ok(ps): Ok(TEnum(n, ps)); }
			case "abstract":
				var n = switch (reqStr(o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				var uv = switch (reqVal(o, "u")) { case Err(m): return Err(m); case Ok(x): x; };
				var ps = switch (decTypeList(pv)) { case Err(m): return Err(m); case Ok(x): x; };
				var u = switch (decType(uv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(TAbstract(n, ps, u));
			case "typedef":
				var id = switch (reqInt(o, "id")) { case Err(m): return Err(m); case Ok(x): x; };
				var n = switch (reqStr(o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var pv = switch (reqVal(o, "p")) { case Err(m): return Err(m); case Ok(x): x; };
				var tv = switch (reqVal(o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var ps = switch (decTypeList(pv)) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decType(tv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(TTypedef(id, n, ps, t));
			case "anon":
				var id = switch (reqInt(o, "id")) { case Err(m): return Err(m); case Ok(x): x; };
				var fv = switch (reqVal(o, "f")) { case Err(m): return Err(m); case Ok(x): x; };
				var arr = switch (asArr(fv)) { case Err(m): return Err(m); case Ok(x): x; };
				var fs:Array<IrAnonField> = [];
				var i = 0;
				while (i < arr.length) {
					var fo = switch (asObj(arr[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var fn = switch (reqStr(fo, "n")) { case Err(m): return Err(m); case Ok(x): x; };
					var ftv = switch (reqVal(fo, "t")) { case Err(m): return Err(m); case Ok(x): x; };
					var ft = switch (decType(ftv)) { case Err(m): return Err(m); case Ok(x): x; };
					var opt = switch (reqBool(fo, "opt")) { case Err(m): return Err(m); case Ok(x): x; };
					var fin = switch (reqBool(fo, "fin")) { case Err(m): return Err(m); case Ok(x): x; };
					fs.push({name: fn, ty: ft, isOptional: opt, isFinal: fin});
					i = i + 1;
				}
				Ok(TAnon(id, fs));
			case "fn":
				var av = switch (reqVal(o, "a")) { case Err(m): return Err(m); case Ok(x): x; };
				var arr = switch (asArr(av)) { case Err(m): return Err(m); case Ok(x): x; };
				var args:Array<IrFnArg> = [];
				var i = 0;
				while (i < arr.length) {
					var ao = switch (asObj(arr[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var an = switch (reqStr(ao, "n")) { case Err(m): return Err(m); case Ok(x): x; };
					var atv = switch (reqVal(ao, "t")) { case Err(m): return Err(m); case Ok(x): x; };
					var at = switch (decType(atv)) { case Err(m): return Err(m); case Ok(x): x; };
					var opt = switch (reqBool(ao, "opt")) { case Err(m): return Err(m); case Ok(x): x; };
					args.push({name: an, ty: at, isOptional: opt});
					i = i + 1;
				}
				var rv = switch (reqVal(o, "r")) { case Err(m): return Err(m); case Ok(x): x; };
				var ret = switch (decType(rv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(TFn(args, ret));
			case "param":
				var iv = switch (reqVal(o, "i")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decTypeParam(iv)) { case Err(m): Err(m); case Ok(tp): Ok(TParam(tp)); }
			case "typeref":
				var tv = switch (reqVal(o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decType(tv)) { case Err(m): Err(m); case Ok(t): Ok(TTypeRef(t)); }
			case "error": Ok(TError);
			case _: Err("unknown type tag: " + k);
		};
	}

	static function decClassKind(v:JsonVal):BirResult<IrClassKind, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "normal": Ok(CKNormal);
			case "abstract_impl":
				switch (reqStr(o, "n")) { case Err(m): Err(m); case Ok(n): Ok(CKAbstractImpl(n)); }
			case "extension": Ok(CKExtension);
			case "top_level": Ok(CKTopLevel);
			case _: Err("unknown classKind: " + k);
		};
	}

	static function decDecl(v:JsonVal):BirResult<IrTypeDecl, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "class":
				switch (decClassDecl(o)) { case Err(m): Err(m); case Ok(d): Ok(IDClass(d)); }
			case "interface":
				switch (decClassDecl(o)) { case Err(m): Err(m); case Ok(d): Ok(IDInterface(d)); }
			case "enum":
				switch (decEnumDecl(o)) { case Err(m): Err(m); case Ok(d): Ok(IDEnum(d)); }
			case "abstract":
				switch (decAbstractDecl(o)) { case Err(m): Err(m); case Ok(d): Ok(IDAbstract(d)); }
			case "typedef":
				switch (decTypedefDecl(o)) { case Err(m): Err(m); case Ok(d): Ok(IDTypedef(d)); }
			case _: Err("unknown decl kind: " + k);
		};
	}

	static function decClassDecl(o:Array<JsonField>):BirResult<IrClassDecl, String> {
		var typeId = switch (reqInt(o, "typeId")) { case Err(m): return Err(m); case Ok(x): x; };
		var fullName = switch (reqStr(o, "fullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var pack = switch (reqStrArray(o, "pack")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var metaFlags = switch (reqInt(o, "metaFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var rrStr = switch (reqStr(o, "reprRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var reprRole = IrTypeUtil.reprRoleFromString(rrStr);
		if (reprRole == null) return Err("unknown reprRole: " + rrStr);
		var capFlags = switch (reqInt(o, "capFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var ckv = switch (reqVal(o, "classKind")) { case Err(m): return Err(m); case Ok(x): x; };
		var classKind = switch (decClassKind(ckv)) { case Err(m): return Err(m); case Ok(x): x; };
		var tpv = switch (reqVal(o, "typeParams")) { case Err(m): return Err(m); case Ok(x): x; };
		var typeParams = switch (decTypeParamList(tpv)) { case Err(m): return Err(m); case Ok(x): x; };
		var scv = switch (reqVal(o, "superClass")) { case Err(m): return Err(m); case Ok(x): x; };
		var superClass:Null<IrType> = switch (scv) {
			case JNull: null;
			case _: switch (decType(scv)) { case Err(m): return Err(m); case Ok(x): x; }
		};
		var iv = switch (reqVal(o, "interfaces")) { case Err(m): return Err(m); case Ok(x): x; };
		var interfaces = switch (decTypeList(iv)) { case Err(m): return Err(m); case Ok(x): x; };
		var ctorv = switch (reqVal(o, "ctor")) { case Err(m): return Err(m); case Ok(x): x; };
		var ctor:Null<IrField> = switch (ctorv) {
			case JNull: null;
			case _: switch (decField(ctorv)) { case Err(m): return Err(m); case Ok(x): x; }
		};
		var fv = switch (reqVal(o, "fields")) { case Err(m): return Err(m); case Ok(x): x; };
		var fields = switch (decFieldList(fv)) { case Err(m): return Err(m); case Ok(x): x; };
		var sv = switch (reqVal(o, "statics")) { case Err(m): return Err(m); case Ok(x): x; };
		var statics = switch (decFieldList(sv)) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({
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
		});
	}

	static function decEnumDecl(o:Array<JsonField>):BirResult<IrEnumDecl, String> {
		var typeId = switch (reqInt(o, "typeId")) { case Err(m): return Err(m); case Ok(x): x; };
		var fullName = switch (reqStr(o, "fullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var pack = switch (reqStrArray(o, "pack")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var metaFlags = switch (reqInt(o, "metaFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var rrStr = switch (reqStr(o, "reprRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var reprRole = IrTypeUtil.reprRoleFromString(rrStr);
		if (reprRole == null) return Err("unknown reprRole: " + rrStr);
		var capFlags = switch (reqInt(o, "capFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var tpv = switch (reqVal(o, "typeParams")) { case Err(m): return Err(m); case Ok(x): x; };
		var typeParams = switch (decTypeParamList(tpv)) { case Err(m): return Err(m); case Ok(x): x; };
		var cv = switch (reqVal(o, "ctors")) { case Err(m): return Err(m); case Ok(x): x; };
		var carr = switch (asArr(cv)) { case Err(m): return Err(m); case Ok(x): x; };
		var ctors:Array<IrEnumCtor> = [];
		var i = 0;
		while (i < carr.length) {
			var co = switch (asObj(carr[i])) { case Err(m): return Err(m); case Ok(x): x; };
			var cn = switch (reqStr(co, "name")) { case Err(m): return Err(m); case Ok(x): x; };
			var ci = switch (reqInt(co, "index")) { case Err(m): return Err(m); case Ok(x): x; };
			var cav = switch (reqVal(co, "args")) { case Err(m): return Err(m); case Ok(x): x; };
			var cargs = switch (decVarList(cav)) { case Err(m): return Err(m); case Ok(x): x; };
			var ctv = switch (reqVal(co, "ty")) { case Err(m): return Err(m); case Ok(x): x; };
			var cty = switch (decType(ctv)) { case Err(m): return Err(m); case Ok(x): x; };
			var cdo = switch (reqInt(co, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
			var cspv = switch (reqVal(co, "span")) { case Err(m): return Err(m); case Ok(x): x; };
			var cspan = switch (decSpan(cspv)) { case Err(m): return Err(m); case Ok(x): x; };
			ctors.push({name: cn, index: ci, args: cargs, ty: cty, declOrder: cdo, span: cspan});
			i = i + 1;
		}
		var declOrder = switch (reqInt(o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({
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
		});
	}

	static function decAbstractDecl(o:Array<JsonField>):BirResult<IrAbstractDecl, String> {
		var typeId = switch (reqInt(o, "typeId")) { case Err(m): return Err(m); case Ok(x): x; };
		var fullName = switch (reqStr(o, "fullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var implFullName = switch (reqStr(o, "implFullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var pack = switch (reqStrArray(o, "pack")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var metaFlags = switch (reqInt(o, "metaFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var rrStr = switch (reqStr(o, "reprRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var reprRole = IrTypeUtil.reprRoleFromString(rrStr);
		if (reprRole == null) return Err("unknown reprRole: " + rrStr);
		var capFlags = switch (reqInt(o, "capFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var tpv = switch (reqVal(o, "typeParams")) { case Err(m): return Err(m); case Ok(x): x; };
		var typeParams = switch (decTypeParamList(tpv)) { case Err(m): return Err(m); case Ok(x): x; };
		var uv = switch (reqVal(o, "underlying")) { case Err(m): return Err(m); case Ok(x): x; };
		var underlying = switch (decType(uv)) { case Err(m): return Err(m); case Ok(x): x; };
		var frv = switch (reqVal(o, "fromTypes")) { case Err(m): return Err(m); case Ok(x): x; };
		var fromTypes = switch (decTypeList(frv)) { case Err(m): return Err(m); case Ok(x): x; };
		var tov = switch (reqVal(o, "toTypes")) { case Err(m): return Err(m); case Ok(x): x; };
		var toTypes = switch (decTypeList(tov)) { case Err(m): return Err(m); case Ok(x): x; };
		var fv = switch (reqVal(o, "fields")) { case Err(m): return Err(m); case Ok(x): x; };
		var fields = switch (decFieldList(fv)) { case Err(m): return Err(m); case Ok(x): x; };
		var sv = switch (reqVal(o, "statics")) { case Err(m): return Err(m); case Ok(x): x; };
		var statics = switch (decFieldList(sv)) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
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

	static function decTypedefDecl(o:Array<JsonField>):BirResult<IrTypedefDecl, String> {
		var typeId = switch (reqInt(o, "typeId")) { case Err(m): return Err(m); case Ok(x): x; };
		var fullName = switch (reqStr(o, "fullName")) { case Err(m): return Err(m); case Ok(x): x; };
		var pack = switch (reqStrArray(o, "pack")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var metaFlags = switch (reqInt(o, "metaFlags")) { case Err(m): return Err(m); case Ok(x): x; };
		var tpv = switch (reqVal(o, "typeParams")) { case Err(m): return Err(m); case Ok(x): x; };
		var typeParams = switch (decTypeParamList(tpv)) { case Err(m): return Err(m); case Ok(x): x; };
		var tv = switch (reqVal(o, "target")) { case Err(m): return Err(m); case Ok(x): x; };
		var target = switch (decType(tv)) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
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

	static function decFieldList(v:JsonVal):BirResult<Array<IrField>, String> {
		var arr = switch (asArr(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var out:Array<IrField> = [];
		var i = 0;
		while (i < arr.length) {
			switch (decField(arr[i])) {
				case Err(m): return Err(m);
				case Ok(f): out.push(f);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decField(v:JsonVal):BirResult<IrField, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var mv = switch (reqVal(o, "meta")) { case Err(m): return Err(m); case Ok(x): x; };
		var meta = switch (decMetaList(mv)) { case Err(m): return Err(m); case Ok(x): x; };
		var isPublic = switch (reqBool(o, "isPublic")) { case Err(m): return Err(m); case Ok(x): x; };
		var isStatic = switch (reqBool(o, "isStatic")) { case Err(m): return Err(m); case Ok(x): x; };
		var isFinal = switch (reqBool(o, "isFinal")) { case Err(m): return Err(m); case Ok(x): x; };
		var isInline = switch (reqBool(o, "isInline")) { case Err(m): return Err(m); case Ok(x): x; };
		var isOverride = switch (reqBool(o, "isOverride")) { case Err(m): return Err(m); case Ok(x): x; };
		var isExtern = switch (reqBool(o, "isExtern")) { case Err(m): return Err(m); case Ok(x): x; };
		var tv = switch (reqVal(o, "ty")) { case Err(m): return Err(m); case Ok(x): x; };
		var ty = switch (decType(tv)) { case Err(m): return Err(m); case Ok(x): x; };
		var kv = switch (reqVal(o, "kind")) { case Err(m): return Err(m); case Ok(x): x; };
		var ko = switch (asObj(kv)) { case Err(m): return Err(m); case Ok(x): x; };
		var kk = switch (reqStr(ko, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		var kind:IrFieldKind = switch (kk) {
			case "var":
				var vf = switch (reqBool(ko, "isFinal")) { case Err(m): return Err(m); case Ok(x): x; };
				var vc = switch (reqBool(ko, "isConst")) { case Err(m): return Err(m); case Ok(x): x; };
				IFKVar(vf, vc);
			case "method":
				var fnv = switch (reqVal(ko, "func")) { case Err(m): return Err(m); case Ok(x): x; };
				var fn = switch (decFunc(fnv)) { case Err(m): return Err(m); case Ok(x): x; };
				IFKMethod(fn);
			case _: return Err("unknown field kind: " + kk);
		};
		var iv = switch (reqVal(o, "init")) { case Err(m): return Err(m); case Ok(x): x; };
		var init:Null<IrExpr> = switch (iv) {
			case JNull: null;
			case _: switch (decExpr(iv)) { case Err(m): return Err(m); case Ok(x): x; }
		};
		var declOrder = switch (reqInt(o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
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

	static function decVar(v:JsonVal):BirResult<IrVar, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var id = switch (reqInt(o, "id")) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var tv = switch (reqVal(o, "ty")) { case Err(m): return Err(m); case Ok(x): x; };
		var ty = switch (decType(tv)) { case Err(m): return Err(m); case Ok(x): x; };
		var isMutable = switch (reqBool(o, "isMutable")) { case Err(m): return Err(m); case Ok(x): x; };
		var isInout = switch (reqBool(o, "isInout")) { case Err(m): return Err(m); case Ok(x): x; };
		var isCaptured = switch (reqBool(o, "isCaptured")) { case Err(m): return Err(m); case Ok(x): x; };
		var frStr = switch (reqStr(o, "floatRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var floatRole = IrTypeUtil.floatRoleFromString(frStr);
		if (floatRole == null) return Err("unknown floatRole: " + frStr);
		var umStr = switch (reqStr(o, "useMode")) { case Err(m): return Err(m); case Ok(x): x; };
		var useMode = IrTypeUtil.useModeFromString(umStr);
		if (useMode == null) return Err("unknown useMode: " + umStr);
		var spv = switch (reqVal(o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({
			id: id,
			name: name,
			ty: ty,
			isMutable: isMutable,
			isInout: isInout,
			isCaptured: isCaptured,
			floatRole: floatRole,
			useMode: useMode,
			span: span
		});
	}

	static function decVarList(v:JsonVal):BirResult<Array<IrVar>, String> {
		var arr = switch (asArr(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var out:Array<IrVar> = [];
		var i = 0;
		while (i < arr.length) {
			switch (decVar(arr[i])) {
				case Err(m): return Err(m);
				case Ok(vr): out.push(vr);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decFunc(v:JsonVal):BirResult<IrFunc, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var av = switch (reqVal(o, "args")) { case Err(m): return Err(m); case Ok(x): x; };
		var args = switch (decVarList(av)) { case Err(m): return Err(m); case Ok(x): x; };
		var rv = switch (reqVal(o, "retTy")) { case Err(m): return Err(m); case Ok(x): x; };
		var retTy = switch (decType(rv)) { case Err(m): return Err(m); case Ok(x): x; };
		var bv = switch (reqVal(o, "body")) { case Err(m): return Err(m); case Ok(x): x; };
		var body:Null<IrExpr> = switch (bv) {
			case JNull: null;
			case _: switch (decExpr(bv)) { case Err(m): return Err(m); case Ok(x): x; }
		};
		var spv = switch (reqVal(o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({args: args, retTy: retTy, body: body, span: span});
	}

	static function decExprList(v:JsonVal):BirResult<Array<IrExpr>, String> {
		var arr = switch (asArr(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var out:Array<IrExpr> = [];
		var i = 0;
		while (i < arr.length) {
			switch (decExpr(arr[i])) {
				case Err(m): return Err(m);
				case Ok(e): out.push(e);
			}
			i = i + 1;
		}
		return Ok(out);
	}

	static function decExpr(v:JsonVal):BirResult<IrExpr, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var kv = switch (reqVal(o, "kind")) { case Err(m): return Err(m); case Ok(x): x; };
		var kind = switch (decExprKind(kv)) { case Err(m): return Err(m); case Ok(x): x; };
		var tv = switch (reqVal(o, "ty")) { case Err(m): return Err(m); case Ok(x): x; };
		var ty = switch (decType(tv)) { case Err(m): return Err(m); case Ok(x): x; };
		var spv = switch (reqVal(o, "span")) { case Err(m): return Err(m); case Ok(x): x; };
		var span = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
		var frStr = switch (reqStr(o, "floatRole")) { case Err(m): return Err(m); case Ok(x): x; };
		var floatRole = IrTypeUtil.floatRoleFromString(frStr);
		if (floatRole == null) return Err("unknown floatRole: " + frStr);
		var umStr = switch (reqStr(o, "useMode")) { case Err(m): return Err(m); case Ok(x): x; };
		var useMode = IrTypeUtil.useModeFromString(umStr);
		if (useMode == null) return Err("unknown useMode: " + umStr);
		return Ok({kind: kind, ty: ty, span: span, floatRole: floatRole, useMode: useMode});
	}

	static function decExprKind(v:JsonVal):BirResult<IrExprKind, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "const":
				var cv = switch (reqVal(o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decConst(cv)) { case Err(m): Err(m); case Ok(c): Ok(EConst(c)); }
			case "local":
				var vv = switch (reqVal(o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decVar(vv)) { case Err(m): Err(m); case Ok(vr): Ok(ELocal(vr)); }
			case "array":
				var tv = switch (reqVal(o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var iv = switch (reqVal(o, "i")) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decExpr(tv)) { case Err(m): return Err(m); case Ok(x): x; };
				var i = switch (decExpr(iv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EArray(t, i));
			case "binop":
				var opv = switch (reqVal(o, "op")) { case Err(m): return Err(m); case Ok(x): x; };
				var op = switch (decBinOp(opv)) { case Err(m): return Err(m); case Ok(x): x; };
				var lv = switch (reqVal(o, "l")) { case Err(m): return Err(m); case Ok(x): x; };
				var rv = switch (reqVal(o, "r")) { case Err(m): return Err(m); case Ok(x): x; };
				var l = switch (decExpr(lv)) { case Err(m): return Err(m); case Ok(x): x; };
				var r = switch (decExpr(rv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EBinOp(op, l, r));
			case "unop":
				var ops = switch (reqStr(o, "op")) { case Err(m): return Err(m); case Ok(x): x; };
				var op = unOpFromString(ops);
				if (op == null) return Err("unknown unop: " + ops);
				var post = switch (reqBool(o, "post")) { case Err(m): return Err(m); case Ok(x): x; };
				var ov = switch (reqVal(o, "o")) { case Err(m): return Err(m); case Ok(x): x; };
				var operand = switch (decExpr(ov)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EUnOp(op, post, operand));
			case "field":
				var tv = switch (reqVal(o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decExpr(tv)) { case Err(m): return Err(m); case Ok(x): x; };
				var n = switch (reqStr(o, "n")) { case Err(m): return Err(m); case Ok(x): x; };
				var s = switch (reqBool(o, "s")) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EField(t, n, s));
			case "type_expr":
				switch (reqStr(o, "n")) { case Err(m): Err(m); case Ok(n): Ok(ETypeExpr(n)); }
			case "call":
				var cv = switch (reqVal(o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var av = switch (reqVal(o, "a")) { case Err(m): return Err(m); case Ok(x): x; };
				var c = switch (decExpr(cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var a = switch (decExprList(av)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ECall(c, a));
			case "new":
				var c = switch (reqStr(o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var tpv = switch (reqVal(o, "tp")) { case Err(m): return Err(m); case Ok(x): x; };
				var av = switch (reqVal(o, "a")) { case Err(m): return Err(m); case Ok(x): x; };
				var tp = switch (decTypeList(tpv)) { case Err(m): return Err(m); case Ok(x): x; };
				var a = switch (decExprList(av)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ENew(c, tp, a));
			case "fn":
				var fv = switch (reqVal(o, "f")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decFunc(fv)) { case Err(m): Err(m); case Ok(f): Ok(EFunction(f)); }
			case "var":
				var vv = switch (reqVal(o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				var vr = switch (decVar(vv)) { case Err(m): return Err(m); case Ok(x): x; };
				var iv = switch (reqVal(o, "i")) { case Err(m): return Err(m); case Ok(x): x; };
				var init:Null<IrExpr> = switch (iv) {
					case JNull: null;
					case _: switch (decExpr(iv)) { case Err(m): return Err(m); case Ok(x): x; }
				};
				Ok(EVar(vr, init));
			case "block":
				var sv = switch (reqVal(o, "s")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decExprList(sv)) { case Err(m): Err(m); case Ok(s): Ok(EBlock(s)); }
			case "if":
				var cv = switch (reqVal(o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var tv = switch (reqVal(o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var ev = switch (reqVal(o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var c = switch (decExpr(cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decExpr(tv)) { case Err(m): return Err(m); case Ok(x): x; };
				var e:Null<IrExpr> = switch (ev) {
					case JNull: null;
					case _: switch (decExpr(ev)) { case Err(m): return Err(m); case Ok(x): x; }
				};
				Ok(EIf(c, t, e));
			case "range_for":
				var vv = switch (reqVal(o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				var sv = switch (reqVal(o, "s")) { case Err(m): return Err(m); case Ok(x): x; };
				var ev = switch (reqVal(o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var bv = switch (reqVal(o, "b")) { case Err(m): return Err(m); case Ok(x): x; };
				var vr = switch (decVar(vv)) { case Err(m): return Err(m); case Ok(x): x; };
				var s = switch (decExpr(sv)) { case Err(m): return Err(m); case Ok(x): x; };
				var e = switch (decExpr(ev)) { case Err(m): return Err(m); case Ok(x): x; };
				var b = switch (decExpr(bv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ERangeFor(vr, s, e, b));
			case "while":
				var cv = switch (reqVal(o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var bv = switch (reqVal(o, "b")) { case Err(m): return Err(m); case Ok(x): x; };
				var isDo = switch (reqBool(o, "do")) { case Err(m): return Err(m); case Ok(x): x; };
				var c = switch (decExpr(cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var b = switch (decExpr(bv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EWhile(c, b, isDo));
			case "switch":
				var sv = switch (reqVal(o, "s")) { case Err(m): return Err(m); case Ok(x): x; };
				var subj = switch (decExpr(sv)) { case Err(m): return Err(m); case Ok(x): x; };
				var cv = switch (reqVal(o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var carr = switch (asArr(cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var cases:Array<IrSwitchCase> = [];
				var i = 0;
				while (i < carr.length) {
					var co = switch (asObj(carr[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var valsV = switch (reqVal(co, "v")) { case Err(m): return Err(m); case Ok(x): x; };
					var vals = switch (decExprList(valsV)) { case Err(m): return Err(m); case Ok(x): x; };
					var bodyV = switch (reqVal(co, "b")) { case Err(m): return Err(m); case Ok(x): x; };
					var body = switch (decExpr(bodyV)) { case Err(m): return Err(m); case Ok(x): x; };
					var spV = switch (reqVal(co, "span")) { case Err(m): return Err(m); case Ok(x): x; };
					var sp = switch (decSpan(spV)) { case Err(m): return Err(m); case Ok(x): x; };
					cases.push({values: vals, body: body, span: sp});
					i = i + 1;
				}
				var dv = switch (reqVal(o, "d")) { case Err(m): return Err(m); case Ok(x): x; };
				var defB:Null<IrExpr> = switch (dv) {
					case JNull: null;
					case _: switch (decExpr(dv)) { case Err(m): return Err(m); case Ok(x): x; }
				};
				var ex = switch (reqBool(o, "ex")) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ESwitch(subj, cases, defB, ex));
			case "try":
				var bv = switch (reqVal(o, "b")) { case Err(m): return Err(m); case Ok(x): x; };
				var body = switch (decExpr(bv)) { case Err(m): return Err(m); case Ok(x): x; };
				var cv = switch (reqVal(o, "c")) { case Err(m): return Err(m); case Ok(x): x; };
				var carr = switch (asArr(cv)) { case Err(m): return Err(m); case Ok(x): x; };
				var catches:Array<IrCatch> = [];
				var i = 0;
				while (i < carr.length) {
					var co = switch (asObj(carr[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var vv = switch (reqVal(co, "v")) { case Err(m): return Err(m); case Ok(x): x; };
					var vr = switch (decVar(vv)) { case Err(m): return Err(m); case Ok(x): x; };
					var cbv = switch (reqVal(co, "b")) { case Err(m): return Err(m); case Ok(x): x; };
					var cb = switch (decExpr(cbv)) { case Err(m): return Err(m); case Ok(x): x; };
					var spv = switch (reqVal(co, "span")) { case Err(m): return Err(m); case Ok(x): x; };
					var sp = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
					catches.push({local: vr, body: cb, span: sp});
					i = i + 1;
				}
				Ok(ETry(body, catches));
			case "return":
				var vv = switch (reqVal(o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				var val:Null<IrExpr> = switch (vv) {
					case JNull: null;
					case _: switch (decExpr(vv)) { case Err(m): return Err(m); case Ok(x): x; }
				};
				Ok(EReturn(val));
			case "break": Ok(EBreak);
			case "continue": Ok(EContinue);
			case "throw":
				var vv = switch (reqVal(o, "v")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decExpr(vv)) { case Err(m): Err(m); case Ok(e): Ok(EThrow(e)); }
			case "cast":
				var ev = switch (reqVal(o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var tv = switch (reqVal(o, "t")) { case Err(m): return Err(m); case Ok(x): x; };
				var cks = switch (reqStr(o, "ck")) { case Err(m): return Err(m); case Ok(x): x; };
				var ck = IrTypeUtil.castKindFromString(cks);
				if (ck == null) return Err("unknown castKind: " + cks);
				var e = switch (decExpr(ev)) { case Err(m): return Err(m); case Ok(x): x; };
				var t = switch (decType(tv)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(ECast(e, t, ck));
			case "array_decl":
				var ev = switch (reqVal(o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decExprList(ev)) { case Err(m): Err(m); case Ok(es): Ok(EArrayDecl(es)); }
			case "object_decl":
				var id = switch (reqInt(o, "id")) { case Err(m): return Err(m); case Ok(x): x; };
				var fv = switch (reqVal(o, "f")) { case Err(m): return Err(m); case Ok(x): x; };
				var farr = switch (asArr(fv)) { case Err(m): return Err(m); case Ok(x): x; };
				var fields:Array<IrObjectField> = [];
				var i = 0;
				while (i < farr.length) {
					var fo = switch (asObj(farr[i])) { case Err(m): return Err(m); case Ok(x): x; };
					var fn = switch (reqStr(fo, "n")) { case Err(m): return Err(m); case Ok(x): x; };
					var fev = switch (reqVal(fo, "e")) { case Err(m): return Err(m); case Ok(x): x; };
					var fe = switch (decExpr(fev)) { case Err(m): return Err(m); case Ok(x): x; };
					var spv = switch (reqVal(fo, "span")) { case Err(m): return Err(m); case Ok(x): x; };
					var sp = switch (decSpan(spv)) { case Err(m): return Err(m); case Ok(x): x; };
					fields.push({name: fn, expr: fe, span: sp});
					i = i + 1;
				}
				Ok(EObjectDecl(id, fields));
			case "meta":
				var mv = switch (reqVal(o, "m")) { case Err(m): return Err(m); case Ok(x): x; };
				var ms = switch (decMetaList(JArr([mv]))) { case Err(m): return Err(m); case Ok(x): x; };
				var ev = switch (reqVal(o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var e = switch (decExpr(ev)) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EMeta(ms[0], e));
			case "enum_index":
				var ev = switch (reqVal(o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				switch (decExpr(ev)) { case Err(m): Err(m); case Ok(e): Ok(EEnumIndex(e)); }
			case "enum_param":
				var ev = switch (reqVal(o, "e")) { case Err(m): return Err(m); case Ok(x): x; };
				var e = switch (decExpr(ev)) { case Err(m): return Err(m); case Ok(x): x; };
				var en = switch (reqStr(o, "en")) { case Err(m): return Err(m); case Ok(x): x; };
				var ct = switch (reqStr(o, "ct")) { case Err(m): return Err(m); case Ok(x): x; };
				var pi = switch (reqInt(o, "pi")) { case Err(m): return Err(m); case Ok(x): x; };
				Ok(EEnumParameter(e, en, ct, pi));
			case _: Err("unknown expr kind: " + k);
		};
	}

	static function decConst(v:JsonVal):BirResult<IrConst, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		return switch (k) {
			case "int": switch (reqInt(o, "v")) { case Err(m): Err(m); case Ok(n): Ok(ICInt(n)); }
			case "float": switch (reqStr(o, "v")) { case Err(m): Err(m); case Ok(s): Ok(ICFloat(s)); }
			case "string": switch (reqStr(o, "v")) { case Err(m): Err(m); case Ok(s): Ok(ICString(s)); }
			case "bool": switch (reqBool(o, "v")) { case Err(m): Err(m); case Ok(b): Ok(ICBool(b)); }
			case "null": Ok(ICNull);
			case "this": Ok(ICThis);
			case "super": Ok(ICSuper);
			case _: Err("unknown const kind: " + k);
		};
	}

	static function decBinOp(v:JsonVal):BirResult<IrBinOp, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var k = switch (reqStr(o, "k")) { case Err(m): return Err(m); case Ok(x): x; };
		if (k == "assign_op") {
			var innerV = switch (reqVal(o, "op")) { case Err(m): return Err(m); case Ok(x): x; };
			return switch (decBinOp(innerV)) { case Err(m): Err(m); case Ok(op): Ok(BOAssignOp(op)); };
		}
		var op = binOpFromString(k);
		return op == null ? Err("unknown binop: " + k) : Ok(op);
	}

	static function decDataTable(v:JsonVal):BirResult<IrDataTable, String> {
		var o = switch (asObj(v)) { case Err(m): return Err(m); case Ok(x): x; };
		var name = switch (reqStr(o, "name")) { case Err(m): return Err(m); case Ok(x): x; };
		var ks = switch (reqStr(o, "kind")) { case Err(m): return Err(m); case Ok(x): x; };
		var kind:IrDataKind = switch (ks) {
			case "ints": DKInts;
			case "strings": DKStrings;
			case "floats": DKFloats;
			case "bytes": DKBytes;
			case _: return Err("unknown data kind: " + ks);
		};
		var intValues = switch (reqIntArray(o, "intValues")) { case Err(m): return Err(m); case Ok(x): x; };
		var stringValues = switch (reqStrArray(o, "stringValues")) { case Err(m): return Err(m); case Ok(x): x; };
		var floatValues = switch (reqStrArray(o, "floatValues")) { case Err(m): return Err(m); case Ok(x): x; };
		var byteValues = switch (reqIntArray(o, "byteValues")) { case Err(m): return Err(m); case Ok(x): x; };
		var declOrder = switch (reqInt(o, "declOrder")) { case Err(m): return Err(m); case Ok(x): x; };
		return Ok({
			name: name,
			kind: kind,
			intValues: intValues,
			stringValues: stringValues,
			floatValues: floatValues,
			byteValues: byteValues,
			declOrder: declOrder
		});
	}

	// ---- Deterministic JSON stringifier ----

	static function stringify(v:JsonVal):String {
		var parts:Array<String> = [];
		writeJson(v, parts);
		return parts.join("");
	}

	static function writeJson(v:JsonVal, out:Array<String>):Void {
		switch (v) {
			case JNull:
				out.push("null");
			case JBool(b):
				out.push(b ? "true" : "false");
			case JInt(n):
				out.push(Std.string(n));
			case JStr(s):
				writeEscapedString(s, out);
			case JArr(items):
				out.push("[");
				var i = 0;
				while (i < items.length) {
					if (i > 0) out.push(",");
					writeJson(items[i], out);
					i = i + 1;
				}
				out.push("]");
			case JObj(fields):
				out.push("{");
				var i = 0;
				while (i < fields.length) {
					if (i > 0) out.push(",");
					writeEscapedString(fields[i].key, out);
					out.push(":");
					writeJson(fields[i].val, out);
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

	static function parseJson(input:String):BirResult<JsonVal, String> {
		var pos = [0];
		skipWs(input, pos);
		var res = parseValue(input, pos);
		switch (res) {
			case Err(m): return Err(m);
			case Ok(v):
				skipWs(input, pos);
				if (pos[0] != input.length) {
					return Err("trailing characters at offset " + Std.string(pos[0]));
				}
				return Ok(v);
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

	static function parseValue(s:String, pos:Array<Int>):BirResult<JsonVal, String> {
		skipWs(s, pos);
		if (pos[0] >= s.length) {
			return Err("unexpected end of JSON");
		}
		var c = s.charCodeAt(pos[0]);
		if (c == 123) return parseObject(s, pos);
		if (c == 91) return parseArray(s, pos);
		if (c == 34) return parseStringVal(s, pos);
		if (c == 116) return parseLiteral(s, pos, "true", JBool(true));
		if (c == 102) return parseLiteral(s, pos, "false", JBool(false));
		if (c == 110) return parseLiteral(s, pos, "null", JNull);
		if (c == 45 || (c != null && c >= 48 && c <= 57)) return parseIntVal(s, pos);
		return Err("unexpected character at offset " + Std.string(pos[0]));
	}

	static function parseLiteral(s:String, pos:Array<Int>, lit:String, val:JsonVal):BirResult<JsonVal, String> {
		if (s.substr(pos[0], lit.length) == lit) {
			pos[0] = pos[0] + lit.length;
			return Ok(val);
		}
		return Err("expected " + lit + " at offset " + Std.string(pos[0]));
	}

	static function parseObject(s:String, pos:Array<Int>):BirResult<JsonVal, String> {
		pos[0] = pos[0] + 1;
		skipWs(s, pos);
		var fields:Array<JsonField> = [];
		if (pos[0] < s.length && s.charCodeAt(pos[0]) == 125) {
			pos[0] = pos[0] + 1;
			return Ok(JObj(fields));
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
			var val = switch (parseValue(s, pos)) {
				case Err(m): return Err(m);
				case Ok(v): v;
			};
			fields.push({key: key, val: val});
			skipWs(s, pos);
			if (pos[0] >= s.length) {
				return Err("unterminated object");
			}
			var sep = s.charCodeAt(pos[0]);
			if (sep == 125) {
				pos[0] = pos[0] + 1;
				return Ok(JObj(fields));
			}
			if (sep != 44) {
				return Err("expected ',' or '}' at offset " + Std.string(pos[0]));
			}
			pos[0] = pos[0] + 1;
		}
	}

	static function parseArray(s:String, pos:Array<Int>):BirResult<JsonVal, String> {
		pos[0] = pos[0] + 1;
		skipWs(s, pos);
		var items:Array<JsonVal> = [];
		if (pos[0] < s.length && s.charCodeAt(pos[0]) == 93) {
			pos[0] = pos[0] + 1;
			return Ok(JArr(items));
		}
		while (true) {
			var val = switch (parseValue(s, pos)) {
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
				return Ok(JArr(items));
			}
			if (sep != 44) {
				return Err("expected ',' or ']' at offset " + Std.string(pos[0]));
			}
			pos[0] = pos[0] + 1;
		}
	}

	static function parseStringVal(s:String, pos:Array<Int>):BirResult<JsonVal, String> {
		return switch (parseRawString(s, pos)) {
			case Err(m): Err(m);
			case Ok(str): Ok(JStr(str));
		};
	}

	static function parseRawString(s:String, pos:Array<Int>):BirResult<String, String> {
		pos[0] = pos[0] + 1;
		var out:Array<String> = [];
		while (pos[0] < s.length) {
			var c = s.charCodeAt(pos[0]);
			pos[0] = pos[0] + 1;
			if (c == 34) {
				return Ok(out.join(""));
			}
			if (c == 92) {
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
					out.push(String.fromCharCode(cp));
				} else {
					return Err("invalid escape sequence at offset " + Std.string(pos[0]));
				}
			} else {
				out.push(s.charAt(pos[0] - 1));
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

	static function parseIntVal(s:String, pos:Array<Int>):BirResult<JsonVal, String> {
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
			return Ok(JInt(u));
		}
		return Ok(JInt(n));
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

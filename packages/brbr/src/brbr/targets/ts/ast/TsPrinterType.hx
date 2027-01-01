package brbr.targets.ts.ast;

import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsTyExt;

/**
 * Prints TypeScript types and type parameter lists from the two-layer Target AST.
 */
class TsPrinterType {
	public static function printType(ty:TType<TsTyExt>):String {
		return switch (ty) {
			case TTyScalar(scalar):
				printScalar(scalar);
			case TTyFloat(_, _):
				"number";
			case TTyNamed(_, localName, typeArgs):
				if (typeArgs.length == 0) {
					localName;
				} else {
					localName + "<" + joinTypes(typeArgs) + ">";
				}
			case TTyParam(name):
				name;
			case TTyNullable(inner):
				var innerText = printType(inner);
				if (needsNullableParens(inner)) {
					"(" + innerText + ") | null";
				} else {
					innerText + " | null";
				}
			case TTyArray(elem, isReadOnly):
				var elemText = printArrayElem(elem);
				if (isReadOnly) {
					"readonly " + elemText + "[]";
				} else {
					elemText + "[]";
				}
			case TTyTuple(elems):
				"[" + joinTypes(elems) + "]";
			case TTyFn(params, ret):
				var names = uniqueParamNames([for (p in params) p.name]);
				var parts:Array<String> = [];
				var i = 0;
				while (i < params.length) {
					var p = params[i];
					var paramName = names[i] != "" ? names[i] : "a" + Std.string(i);
					var opt = p.isOptional ? "?" : "";
					parts.push(paramName + opt + ": " + printType(p.ty));
					i = i + 1;
				}
				"(" + parts.join(", ") + ") => " + printType(ret);
			case TTyResult(ok, err):
				"BoringResult<" + printType(ok) + ", " + printType(err) + ">";
			case TTyExt(ext):
				printExt(ext);
		};
	}

	/**
	 * Deduplicates repeated wildcard `_` parameter names so emitted TypeScript
	 * signatures and lambdas do not trigger TS2300 ("Duplicate identifier '_'").
	 */
	public static function uniqueParamNames(rawNames:Array<Null<String>>):Array<String> {
		var out:Array<String> = [];
		var used:Array<String> = [];
		var i = 0;
		while (i < rawNames.length) {
			var name = rawNames[i] != null ? rawNames[i] : "";
			if (name == "_") {
				if (used.indexOf("_") < 0) {
					used.push("_");
					out.push("_");
				} else {
					var suffix = 1;
					var candidate = "_" + Std.string(suffix);
					while (used.indexOf(candidate) >= 0) {
						suffix = suffix + 1;
						candidate = "_" + Std.string(suffix);
					}
					used.push(candidate);
					out.push(candidate);
				}
			} else {
				used.push(name);
				out.push(name);
			}
			i = i + 1;
		}
		return out;
	}

	public static function printTypeParams(params:Array<TTypeParam<TsTyExt>>):String {
		if (params.length == 0) {
			return "";
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			if (p.bounds.length == 0) {
				parts.push(p.name);
			} else if (p.bounds.length == 1) {
				parts.push(p.name + " extends " + printType(p.bounds[0]));
			} else {
				parts.push(p.name + " extends " + joinIntersection(p.bounds));
			}
			i = i + 1;
		}
		return "<" + parts.join(", ") + ">";
	}

	static function printScalar(scalar:TScalarType):String {
		return switch (scalar) {
			case TSVoid: "void";
			case TSBool: "boolean";
			case TSInt8: "number";
			case TSInt16: "number";
			case TSInt32: "number";
			case TSInt64: "bigint";
			case TSUInt8: "number";
			case TSUInt16: "number";
			case TSUInt32: "number";
			case TSUInt64: "bigint";
			case TSString: "string";
			case TSChar: "number";
			case TSBytes: "Uint8Array";
			case TSNever: "never";
			case TSUnit: "void";
		};
	}

	static function printExt(ext:TsTyExt):String {
		return switch (ext) {
			case TTUnion(members):
				if (members.length == 0) {
					"never";
				} else {
					joinUnion(members);
				}
			case TTIntersection(members):
				if (members.length == 0) {
					"unknown";
				} else {
					joinIntersection(members);
				}
			case TTLiteralStr(value):
				"\"" + escapeString(value) + "\"";
			case TTReadonly(inner):
				"Readonly<" + printType(inner) + ">";
			case TTRecordType(fields):
				if (fields.length == 0) {
					"{}";
				} else {
					var parts:Array<String> = [];
					var i = 0;
					while (i < fields.length) {
						var f = fields[i];
						var ro = f.isReadOnly ? "readonly " : "";
						var opt = f.isOptional ? "?" : "";
						parts.push(ro + f.name + opt + ": " + printType(f.ty));
						i = i + 1;
					}
					"{ " + parts.join("; ") + " }";
				}
			case TTUnknown:
				"unknown";
			case TTVoid:
				"void";
		};
	}

	static function joinTypes(types:Array<TType<TsTyExt>>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < types.length) {
			parts.push(printType(types[i]));
			i = i + 1;
		}
		return parts.join(", ");
	}

	static function joinUnion(members:Array<TType<TsTyExt>>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < members.length) {
			var m = members[i];
			var text = printType(m);
			if (needsUnionMemberParens(m)) {
				parts.push("(" + text + ")");
			} else {
				parts.push(text);
			}
			i = i + 1;
		}
		return parts.join(" | ");
	}

	static function joinIntersection(members:Array<TType<TsTyExt>>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < members.length) {
			var m = members[i];
			var text = printType(m);
			if (needsIntersectionMemberParens(m)) {
				parts.push("(" + text + ")");
			} else {
				parts.push(text);
			}
			i = i + 1;
		}
		return parts.join(" & ");
	}

	static function printArrayElem(elem:TType<TsTyExt>):String {
		var text = printType(elem);
		return switch (elem) {
			case TTyNullable(_), TTyFn(_, _):
				"(" + text + ")";
			case TTyArray(_, true):
				"(" + text + ")";
			case TTyExt(TTUnion(_)), TTyExt(TTIntersection(_)):
				"(" + text + ")";
			case _:
				text;
		};
	}

	static function needsNullableParens(inner:TType<TsTyExt>):Bool {
		return switch (inner) {
			case TTyFn(_, _): true;
			case _: false;
		};
	}

	static function needsUnionMemberParens(member:TType<TsTyExt>):Bool {
		return switch (member) {
			case TTyFn(_, _): true;
			case _: false;
		};
	}

	static function needsIntersectionMemberParens(member:TType<TsTyExt>):Bool {
		return switch (member) {
			case TTyNullable(_), TTyFn(_): true;
			case TTyExt(TTUnion(_)): true;
			case _: false;
		};
	}

	static function escapeString(value:String):String {
		var out = "";
		var i = 0;
		while (i < value.length) {
			var code = value.charCodeAt(i);
			if (code == 92) {
				out = out + "\\\\";
			} else if (code == 34) {
				out = out + "\\\"";
			} else if (code == 10) {
				out = out + "\\n";
			} else if (code == 13) {
				out = out + "\\r";
			} else if (code == 9) {
				out = out + "\\t";
			} else if (code != null && (code < 0x20 || code == 0x2028 || code == 0x2029)) {
				var hex = StringTools.hex(code, 4).toLowerCase();
				out = out + "\\u" + hex;
			} else {
				out = out + value.charAt(i);
			}
			i = i + 1;
		}
		return out;
	}
}

package brbr.targets.swift.ast;

import brbr.tast.CoreAst;
import brbr.targets.swift.ast.SwiftExt;

class SwiftPrinterType {
	public static function printType(ty:TType<SwiftTyExt>):String {
		return switch (ty) {
			case TTyScalar(scalar):
				printScalar(scalar);
			case TTyFloat(bits, _):
				bits == 32 ? "Float" : "Double";
			case TTyNamed(_, localName, typeArgs):
				if (localName == "Union") {
					return "Union";
				}
				if (typeArgs.length == 0) {
					localName;
				} else {
					localName + "<" + joinTypes(typeArgs, ", ") + ">";
				}
			case TTyParam(name):
				name;
			case TTyNullable(inner):
				printSuffixType(inner, "?");
			case TTyArray(elem, _):
				"[" + printType(elem) + "]";
			case TTyTuple(elems):
				if (elems.length == 0) {
					"Void";
				} else {
					"(" + joinTypes(elems, ", ") + ")";
				}
			case TTyFn(params, ret):
				"(" + joinFnParams(params) + ") -> " + printType(ret);
			case TTyResult(ok, err):
				"Result<" + printType(ok) + ", " + printType(err) + ">";
			case TTyExt(ext):
				printTyExt(ext);
		};
	}

	public static function printTypeParams(params:Array<TTypeParam<SwiftTyExt>>):String {
		if (params.length == 0) {
			return "";
		}
		var out = new StringBuf();
		out.add("<");
		var i = 0;
		while (i < params.length) {
			if (i > 0) {
				out.add(", ");
			}
			var p = params[i];
			out.add(p.name);
			if (p.bounds.length > 0) {
				var boundParts:Array<String> = [];
				var bi = 0;
				while (bi < p.bounds.length) {
					var bStr = switch (p.bounds[bi]) {
						case TTyExt(STExistential(protocolName)): protocolName;
						case _: printType(p.bounds[bi]);
					};
					if (bStr == "Double" || bStr == "Float" || bStr == "Int" || bStr == "Int8" || bStr == "Int16" || bStr == "Int32" || bStr == "Int64" || bStr == "UInt" || bStr == "UInt8" || bStr == "UInt16" || bStr == "UInt32" || bStr == "UInt64") {
						bStr = "Comparable";
					}
					if (boundParts.indexOf(bStr) < 0) {
						boundParts.push(bStr);
					}
					bi = bi + 1;
				}
				out.add(": ");
				out.add(boundParts.join(" & "));
			}
			i = i + 1;
		}
		out.add(">");
		return out.toString();
	}

	public static function printAccessLevel(level:SwiftAccessLevel):String {
		return switch (level) {
			case SALOpen: "open";
			case SALPublic: "public";
			case SALInternal: "internal";
			case SALFilePrivate: "fileprivate";
			case SALPrivate: "private";
		};
	}

	public static function printWhereClauses(clauses:Array<SwiftWhereClause>):String {
		if (clauses.length == 0) {
			return "";
		}
		var out = new StringBuf();
		out.add("where ");
		var i = 0;
		while (i < clauses.length) {
			if (i > 0) {
				out.add(", ");
			}
			switch (clauses[i]) {
				case SWCConforms(typeName, protocol):
					out.add(typeName);
					out.add(": ");
					out.add(printType(protocol));
				case SWCEqual(lhs, rhs):
					out.add(printType(lhs));
					out.add(" == ");
					out.add(printType(rhs));
			}
			i = i + 1;
		}
		return out.toString();
	}

	static function printScalar(scalar:TScalarType):String {
		return switch (scalar) {
			case TSVoid, TSUnit: "Void";
			case TSBool: "Bool";
			case TSInt8: "Int8";
			case TSInt16: "Int16";
			case TSInt32: "Int32";
			case TSInt64: "Int64";
			case TSUInt8: "UInt8";
			case TSUInt16: "UInt16";
			case TSUInt32: "UInt32";
			case TSUInt64: "UInt64";
			case TSString: "String";
			case TSChar: "UnicodeScalar";
			case TSBytes: "[UInt8]";
			case TSNever: "Never";
		};
	}

	static function printTyExt(ext:SwiftTyExt):String {
		return switch (ext) {
			case STImplicitUnwrap(inner):
				printSuffixType(inner, "!");
			case STInOut(inner):
				"inout " + printType(inner);
			case STEscaping(fnTy):
				"@escaping " + printType(fnTy);
			case STExistential(protocolName):
				"any " + protocolName;
			case STArraySlice(elem):
				"ArraySlice<" + printType(elem) + ">";
		};
	}

	static function printSuffixType(inner:TType<SwiftTyExt>, suffix:String):String {
		return switch (inner) {
			case TTyFn(_, _) | TTyExt(STExistential(_)) | TTyExt(STEscaping(_)):
				"(" + printType(inner) + ")" + suffix;
			case _:
				printType(inner) + suffix;
		};
	}

	static function joinTypes(types:Array<TType<SwiftTyExt>>, sep:String):String {
		var out = new StringBuf();
		var i = 0;
		while (i < types.length) {
			if (i > 0) {
				out.add(sep);
			}
			out.add(printType(types[i]));
			i = i + 1;
		}
		return out.toString();
	}

	public static function printFnParamType(ty:TType<SwiftTyExt>):String {
		return switch (ty) {
			case TTyScalar(TSVoid | TSUnit): "Any";
			case _: printType(ty);
		};
	}

	static function joinFnParams(params:Array<TFnParamType<SwiftTyExt>>):String {
		var out = new StringBuf();
		var i = 0;
		while (i < params.length) {
			if (i > 0) {
				out.add(", ");
			}
			var p = params[i];
			var pTy = printFnParamType(p.ty);
			if (p.isOptional) {
				pTy = switch (p.ty) {
					case TTyNullable(_): pTy;
					case TTyFn(_, _): "(" + pTy + ")?";
					case _: pTy + "?";
				};
			}
			out.add(pTy);
			i = i + 1;
		}
		return out.toString();
	}
}

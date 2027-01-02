package brbr.targets.dart.ast;

import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;

class DartPrinterType {
	public static function printType(ty:TType<DartTyExt>):String {
		return switch (ty) {
			case TTyScalar(scalar):
				printScalar(scalar);
			case TTyFloat(_, _):
				"double";
			case TTyNamed(_, localName, typeArgs):
				if (localName == "Union") {
					return "Union";
				}
				var resolvedName = (localName == "Enum" && typeArgs.length == 0) ? "BeepEnum" : localName;
				if (typeArgs.length == 0) {
					resolvedName;
				} else {
					var renderedArgs = new Array<String>();
					for (arg in typeArgs) {
						renderedArgs.push(printType(arg));
					}
					resolvedName + "<" + joinStrings(renderedArgs, ", ") + ">";
				}
			case TTyParam(name):
				name;
			case TTyNullable(inner):
				wrapNullable(printType(inner));
			case TTyArray(elem, _):
				"List<" + printType(elem) + ">";
			case TTyTuple(elems):
				printRecordType(elems, []);
			case TTyFn(params, ret):
				printFnType(params, ret);
			case TTyResult(ok, err):
				"BoringResult<" + printType(ok) + ", " + printType(err) + ">";
			case TTyExt(ext):
				printExtType(ext);
		};
	}

	public static function printTypeParams(params:Array<TTypeParam<DartTyExt>>):String {
		if (params.length == 0) {
			return "";
		}
		var parts = new Array<String>();
		for (param in params) {
			if (param.bounds.length == 0) {
				parts.push(param.name);
			} else {
				parts.push(param.name + " extends " + printType(param.bounds[0]));
			}
		}
		return "<" + joinStrings(parts, ", ") + ">";
	}

	static function printScalar(scalar:TScalarType):String {
		return switch (scalar) {
			case TSVoid | TSUnit:
				"void";
			case TSBool:
				"bool";
			case TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSChar:
				"int";
			case TSString:
				"String";
			case TSBytes:
				"Uint8List";
			case TSNever:
				"Never";
		};
	}

	static function printExtType(ext:DartTyExt):String {
		return switch (ext) {
			case DTFutureOr(inner):
				"FutureOr<" + printType(inner) + ">";
			case DTRecord(positional, named):
				printRecordType(positional, named);
			case DTFunction(params, named, ret):
				printDartFunctionType(params, named, ret);
		};
	}

	static function printRecordType(
		positional:Array<TType<DartTyExt>>,
		named:Array<{name:String, ty:TType<DartTyExt>}>
	):String {
		if (positional.length == 0 && named.length == 0) {
			return "()";
		}
		if (positional.length == 1 && named.length == 0) {
			return "(" + printType(positional[0]) + ",)";
		}
		var parts = new Array<String>();
		for (elem in positional) {
			parts.push(printType(elem));
		}
		if (named.length > 0) {
			var namedParts = new Array<String>();
			for (field in named) {
				namedParts.push(printType(field.ty) + " " + escapeTypeIdent(field.name));
			}
			parts.push("{" + joinStrings(namedParts, ", ") + "}");
		}
		return "(" + joinStrings(parts, ", ") + ")";
	}

	static function printFnType(params:Array<TFnParamType<DartTyExt>>, ret:TType<DartTyExt>):String {
		var requiredParts = new Array<String>();
		var optionalParts = new Array<String>();
		for (param in params) {
			var rendered = printType(param.ty);
			if (param.name != null && param.name != "") {
				rendered = rendered + " " + escapeTypeIdent(param.name);
			}
			if (param.isOptional) {
				optionalParts.push(rendered);
			} else {
				requiredParts.push(rendered);
			}
		}
		var allParts = new Array<String>();
		for (part in requiredParts) {
			allParts.push(part);
		}
		if (optionalParts.length > 0) {
			allParts.push("[" + joinStrings(optionalParts, ", ") + "]");
		}
		return printType(ret) + " Function(" + joinStrings(allParts, ", ") + ")";
	}

	static function printDartFunctionType(
		params:Array<TType<DartTyExt>>,
		named:Array<{name:String, ty:TType<DartTyExt>, required:Bool}>,
		ret:TType<DartTyExt>
	):String {
		var parts = new Array<String>();
		for (param in params) {
			parts.push(printType(param));
		}
		if (named.length > 0) {
			var namedParts = new Array<String>();
			for (field in named) {
				var prefix = field.required ? "required " : "";
				namedParts.push(prefix + printType(field.ty) + " " + escapeTypeIdent(field.name));
			}
			parts.push("{" + joinStrings(namedParts, ", ") + "}");
		}
		return printType(ret) + " Function(" + joinStrings(parts, ", ") + ")";
	}

	static function escapeTypeIdent(name:String):String {
		if (name == null || name == "") {
			return "_";
		}
		return switch (name) {
			case "abstract" | "as" | "assert" | "async" | "await" | "base" | "bool" | "const" | "covariant" | "deferred"
				| "extension" | "external" | "factory" | "final" | "finally" | "hide" | "is" | "late" | "library"
				| "mixin" | "on" | "operator" | "part" | "required" | "rethrow" | "sealed" | "set" | "show"
				| "sync" | "this" | "typedef" | "when" | "with" | "yield":
				name + "_";
			case _:
				name;
		};
	}

	static function wrapNullable(rendered:String):String {
		if (rendered == "void" || (rendered.length > 0 && rendered.charAt(rendered.length - 1) == "?")) {
			return rendered;
		}
		return rendered + "?";
	}

	static function joinStrings(parts:Array<String>, sep:String):String {
		if (parts.length == 0) {
			return "";
		}
		var buf = new StringBuf();
		for (i in 0...parts.length) {
			if (i > 0) {
				buf.add(sep);
			}
			buf.add(parts[i]);
		}
		return buf.toString();
	}
}

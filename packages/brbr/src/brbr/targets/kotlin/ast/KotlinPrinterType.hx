package brbr.targets.kotlin.ast;

import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinNameEscape;
import brbr.targets.kotlin.ast.KotlinExt;

class KotlinPrinterType {
	public static function printType(ty:TType<KotlinTyExt>):String {
		return switch (ty) {
			case TTyScalar(scalar):
				printScalar(scalar);
			case TTyFloat(bits, _):
				if (bits == 32) "Float" else "Double";
			case TTyNamed(_, localName, typeArgs):
				if ((localName == "Iso" || localName == "std.Iso" || localName == "beep.Iso") && typeArgs.length == 1) {
					return printType(typeArgs[0]);
				}
				if (localName == "Union") {
					return "Union";
				}
				var resolvedName = (localName == "Enum" && typeArgs.length == 0) ? "BeepEnum" : localName;
				if (typeArgs.length == 0) {
					resolvedName;
				} else {
					var args:Array<String> = [];
					for (a in typeArgs) {
						args.push(printType(a));
					}
					resolvedName + "<" + args.join(", ") + ">";
				}
			case TTyParam(name):
				name;
			case TTyNullable(inner):
				switch (inner) {
					case TTyNullable(_):
						printType(inner);
					case TTyFn(_, _):
						"(" + printType(inner) + ")?";
					case _:
						printType(inner) + "?";
				}
			case TTyArray(elem, isReadOnly):
				var elemStr = printType(elem);
				if (isReadOnly) "List<" + elemStr + ">" else "MutableList<" + elemStr + ">";
			case TTyTuple(elems):
				switch (elems.length) {
					case 0:
						"Unit";
					case 1:
						printType(elems[0]);
					case 2:
						"Pair<" + printType(elems[0]) + ", " + printType(elems[1]) + ">";
					case 3:
						"Triple<" + printType(elems[0]) + ", " + printType(elems[1]) + ", " + printType(elems[2]) + ">";
					case _:
						"List<Any?>";
				}
			case TTyFn(params, ret):
				var paramParts:Array<String> = [];
				var usedParamNames:Array<String> = [];
				for (p in params) {
					var pTy = printFnParamType(p.ty);
					if (p.isOptional) {
						pTy = switch (p.ty) {
							case TTyNullable(_): pTy;
							case TTyFn(_, _): "(" + pTy + ")?";
							case _: pTy + "?";
						};
					}
					if (p.name != null && p.name.length > 0) {
						var escName = KotlinNameEscape.escape(p.name);
						if (usedParamNames.indexOf(escName) >= 0) {
							var suffix = 2;
							while (usedParamNames.indexOf(escName + suffix) >= 0) {
								suffix = suffix + 1;
							}
							escName = escName + suffix;
						}
						usedParamNames.push(escName);
						paramParts.push(escName + ": " + pTy);
					} else {
						paramParts.push(pTy);
					}
				}
				"(" + paramParts.join(", ") + ") -> " + printType(ret);
			case TTyResult(ok, err):
				"BoringResult<" + printType(ok) + ", " + printType(err) + ">";
			case TTyExt(ext):
				printExtType(ext);
		};
	}

	public static function printFnParamType(ty:TType<KotlinTyExt>):String {
		return switch (ty) {
			case TTyScalar(TSVoid | TSUnit): "Any?";
			case _: printType(ty);
		};
	}

	public static function printTypeParams(params:Array<TTypeParam<KotlinTyExt>>):String {
		if (params.length == 0) {
			return "";
		}
		var parts:Array<String> = [];
		for (p in params) {
			if (p.bounds.length == 0) {
				parts.push(p.name);
			} else {
				parts.push(p.name + " : " + printType(p.bounds[0]));
			}
		}
		return "<" + parts.join(", ") + ">";
	}

	static function printScalar(scalar:TScalarType):String {
		return switch (scalar) {
			case TSVoid, TSUnit:
				"Unit";
			case TSBool:
				"Boolean";
			case TSInt8:
				"Byte";
			case TSInt16:
				"Short";
			case TSInt32:
				"Int";
			case TSInt64:
				"Long";
			case TSUInt8:
				"UByte";
			case TSUInt16:
				"UShort";
			case TSUInt32:
				"UInt";
			case TSUInt64:
				"ULong";
			case TSString:
				"String";
			case TSChar:
				"Char";
			case TSBytes:
				"ByteArray";
			case TSNever:
				"Nothing";
		};
	}

	static function printExtType(ext:KotlinTyExt):String {
		return switch (ext) {
			case KTNonNull(inner):
				switch (inner) {
					case TTyNullable(deep):
						printType(deep);
					case TTyParam(name):
						name + " & Any";
					case _:
						printType(inner);
				}
			case KTStarProjection:
				"*";
			case KTVariance(isOut, inner):
				(if (isOut) "out " else "in ") + printType(inner);
		};
	}
}

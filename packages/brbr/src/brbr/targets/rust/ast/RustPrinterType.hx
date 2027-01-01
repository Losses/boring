package brbr.targets.rust.ast;

import brbr.tast.CoreAst;
import brbr.targets.rust.ast.RustExt;

class RustPrinterType {
	public static function printType(ty:TType<RustTyExt>):String {
		return switch (ty) {
			case TTyScalar(scalar):
				printScalar(scalar);
			case TTyFloat(bits, _role):
				switch (bits) {
					case 32: "f32";
					case 64: "f64";
					case _: '/* unsupported float bit width: $bits */ f64';
				}
			case TTyNamed(_fullName, localName, typeArgs):
				var qName = switch (localName) {
					case "SortedMapTable": "crate::runtime::sorted_table::SortedMapTable";
					case "SortedMapTableBuilder": "crate::runtime::sorted_table::SortedMapTableBuilder";
					case "SortedSetTable": "crate::runtime::sorted_table::SortedSetTable";
					case "SortedSetTableBuilder": "crate::runtime::sorted_table::SortedSetTableBuilder";
					case "UString": "crate::runtime::u_string::UString";
					case "UStringFault": "crate::std::u_string_fault::UStringFault";
					case "FsError": "crate::std::fs_error::FsError";
					case "UInt8": "u8";
					case "UInt16": "u16";
					case "UInt32": "u32";
					case "UInt64": "u64";
					case "Int8": "i8";
					case "Int16": "i16";
					case "Int32": "i32";
					case "Int64": "i64";
					case _: localName;
				};
				if (qName == "Union") {
					return "Union";
				}
				if (typeArgs.length == 0) {
					qName;
				} else {
					var args:Array<String> = [];
					for (arg in typeArgs) {
						args.push(printType(arg));
					}
					qName + "<" + args.join(", ") + ">";
				}
			case TTyParam(name):
				name;
			case TTyNullable(inner):
				"Option<" + printType(inner) + ">";
			case TTyArray(elem, isReadOnly):
				if (isReadOnly) {
					"std::sync::Arc<[" + printType(elem) + "]>";
				} else {
					"Vec<" + printType(elem) + ">";
				}
			case TTyTuple(elems):
				if (elems.length == 0) {
					"()";
				} else if (elems.length == 1) {
					"(" + printType(elems[0]) + ",)";
				} else {
					var parts:Array<String> = [];
					for (elem in elems) {
						parts.push(printType(elem));
					}
					"(" + parts.join(", ") + ")";
				}
			case TTyFn(params, ret):
				var paramParts:Array<String> = [];
				for (param in params) {
					paramParts.push(printType(param.ty));
				}
				"fn(" + paramParts.join(", ") + ") -> " + printType(ret);
			case TTyResult(ok, err):
				"Result<" + printType(ok) + ", " + printType(err) + ">";
			case TTyExt(ext):
				printTypeExt(ext);
		};
	}

	public static function printTypeParams(params:Array<TTypeParam<RustTyExt>>):String {
		if (params.length == 0) {
			return "";
		}
		var parts:Array<String> = [];
		for (param in params) {
			if (param.bounds.length == 0) {
				parts.push(param.name);
			} else {
				var boundParts:Array<String> = [];
				for (bound in param.bounds) {
					var unwrapped = switch (bound) {
						case TTyExt(RTRcRefCell(inner)): inner;
						case TTyExt(RTArcMutex(inner)): inner;
						case TTyExt(RTBox(inner)): inner;
						case _: bound;
					};
					var bStr = printType(unwrapped);
					if (StringTools.startsWith(bStr, "dyn ")) {
						bStr = bStr.substr(4);
					}
					if (bStr == "Cell" || bStr == "Union") {
						bStr = "Clone + std::fmt::Debug";
					} else if (bStr == "f64" || bStr == "f32" || bStr == "i32" || bStr == "i64" || bStr == "u32" || bStr == "u64" || bStr == "isize" || bStr == "usize" || bStr == "i8" || bStr == "i16" || bStr == "u8" || bStr == "u16") {
						bStr = "PartialOrd";
					}
					boundParts.push(bStr);
				}
				parts.push(param.name + ": " + boundParts.join(" + "));
			}
		}
		return "<" + parts.join(", ") + ">";
	}

	public static function printAttr(attr:RustAttr):String {
		return switch (attr) {
			case RAAllow(lints):
				"#[allow(" + lints.join(", ") + ")]";
			case RADerive(traits):
				"#[derive(" + traits.join(", ") + ")]";
			case RACfg(predicate):
				"#[cfg(" + predicate + ")]";
			case RARawPath(path, args):
				var joined = path.join("::");
				if (args.length == 0) {
					"#[" + joined + "]";
				} else {
					"#[" + joined + "(" + args.join(", ") + ")]";
				}
		};
	}

	static function printScalar(scalar:TScalarType):String {
		return switch (scalar) {
			case TSVoid | TSUnit: "()";
			case TSBool: "bool";
			case TSInt8: "i8";
			case TSInt16: "i16";
			case TSInt32: "i32";
			case TSInt64: "i64";
			case TSUInt8: "u8";
			case TSUInt16: "u16";
			case TSUInt32: "u32";
			case TSUInt64: "u64";
			case TSString: "String";
			case TSChar: "char";
			case TSBytes: "Vec<u8>";
			case TSNever: "!";
		};
	}

	static function formatLifetime(lifetime:String):String {
		return if (StringTools.startsWith(lifetime, "'")) {
			lifetime;
		} else {
			"'" + lifetime;
		};
	}

	static function printTypeExt(ext:RustTyExt):String {
		return switch (ext) {
			case RTRef(isMut, lifetime, inner):
				var buf = new StringBuf();
				buf.add("&");
				if (lifetime != null && lifetime != "") {
					buf.add(formatLifetime(lifetime));
					buf.add(" ");
				}
				if (isMut) {
					buf.add("mut ");
				}
				if (!isMut && (switch (inner) {
					case TTyScalar(TSString): true;
					case _: false;
				})) {
					buf.add("str");
				} else {
					buf.add(printType(inner));
				}
				buf.toString();
			case RTBox(inner):
				"std::boxed::Box<" + printType(inner) + ">";
			case RTRcRefCell(inner):
				"std::rc::Rc<std::cell::RefCell<" + printType(inner) + ">>";
			case RTArcMutex(inner):
				"std::sync::Arc<std::sync::Mutex<" + printType(inner) + ">>";
			case RTSlice(isMut, elem):
				if (isMut) {
					"&mut [" + printType(elem) + "]";
				} else {
					"&[" + printType(elem) + "]";
				}
			case RTNamedWithLifetime(name, lifetime, args):
				var parts:Array<String> = [formatLifetime(lifetime)];
				for (arg in args) {
					parts.push(printType(arg));
				}
				name + "<" + parts.join(", ") + ">";
		};
	}
}

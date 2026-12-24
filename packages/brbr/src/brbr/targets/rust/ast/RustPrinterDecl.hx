package brbr.targets.rust.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.RustImports;
import brbr.targets.rust.ast.RustExt;

class RustPrinterDecl {
	public static function printFile(file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):String {
		var w = new SourceWriter("    ");
		for (comment in file.headerComments) {
			w.writeln("// " + comment);
		}
		if (file.headerComments.length > 0 && (file.imports.length > 0 || file.decls.length > 0)) {
			w.newline();
		}
		for (imp in file.imports) {
			w.requireImport(imp);
		}
		var sorted = w.sortedImports();
		for (imp in sorted) {
			printImport(w, imp);
		}
		if (sorted.length > 0 && file.decls.length > 0) {
			w.newline();
		}
		var i = 0;
		while (i < file.decls.length) {
			if (i > 0) {
				w.newline();
			}
			printDecl(w, file.decls[i]);
			i++;
		}
		return w.finish();
	}

	public static function printDecl(w:SourceWriter, decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(sdecl):
				printStructDecl(w, sdecl);
			case DInterface(idecl):
				printTraitDecl(w, idecl);
			case DEnum(edecl):
				printEnumDecl(w, edecl);
			case DFunc(fn):
				printFunc(w, fn, false);
			case DConst(field):
				printConstOrStaticField(w, field);
			case DTypeAlias(name, visibility, typeParams, target, _span):
				w.writeln(
					printVisibility(visibility)
					+ "type "
					+ name
					+ RustPrinterType.printTypeParams(typeParams)
					+ " = "
					+ RustPrinterType.printType(target)
					+ ";"
				);
			case DTestSuite(name, helpers, staticHelpers, cases, _span):
				printTestSuite(w, name, helpers, staticHelpers, cases);
			case DExt(ext):
				printDeclExt(w, ext);
		}
	}

	public static function printVisibility(vis:TVisibility):String {
		return switch (vis) {
			case TVPublic: "pub ";
			case TVPrivate: "";
			case TVInternal: "pub(crate) ";
			case TVPackage: "pub(super) ";
		};
	}

	public static function printFunc(w:SourceWriter, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>, isTraitMethod:Bool):Void {
		var visStr = isTraitMethod ? "" : printVisibility(fn.visibility);
		var asyncStr = fn.isAsync ? "async " : "";
		var tpStr = RustPrinterType.printTypeParams(fn.typeParams);
		var paramParts:Array<String> = [];
		for (p in fn.params) {
			var isSelfReceiver = !fn.isStatic && p.name == "self" && switch (p.ty) {
				case TTyExt(RTRef(_, _, TTyNamed(_, "Self", _))): true;
				case _: false;
			};
			if (isSelfReceiver) {
				switch (p.ty) {
					case TTyExt(RTRef(isMut, _, _)):
						paramParts.push((isMut || p.isMutable) ? "&mut self" : "&self");
					case _:
				}
			} else {
				switch (p.ty) {
					case TTyExt(RTRef(false, lt, inner)) if (p.isMutable):
						paramParts.push(p.name + ": " + RustPrinterType.printType(TTyExt(RTRef(true, lt, inner))));
					case _:
						var mutPrefix = p.isMutable ? "mut " : "";
						paramParts.push(mutPrefix + p.name + ": " + RustPrinterType.printType(p.ty));
				}
			}
		}
		var retStr = isUnitType(fn.retType) ? "" : " -> " + RustPrinterType.printType(fn.retType);
		var sig = visStr + asyncStr + "fn " + fn.name + tpStr + "(" + paramParts.join(", ") + ")" + retStr;
		var body = fn.body;
		if (body == null) {
			w.writeln(sig + ";");
		} else {
			w.write(sig + " ");
			RustPrinterStmt.printBlock(w, body);
			w.newline();
		}
	}

	static function printImport(w:SourceWriter, imp:TImport):Void {
		switch (imp.kind) {
			case TIKModule:
				w.writeln("use " + imp.canonicalPath + ";");
			case TIKNamed(names):
				var parts:Array<String> = [];
				for (item in names) {
					if (item.alias != null && item.alias != "") {
						parts.push(item.name + " as " + item.alias);
					} else {
						parts.push(item.name);
					}
				}
				if (parts.length == 1) {
					w.writeln("use " + imp.canonicalPath + "::" + parts[0] + ";");
				} else if (parts.length > 1) {
					w.writeln("use " + imp.canonicalPath + "::{" + parts.join(", ") + "};");
				}
			case TIKWildcard(_alias):
				w.writeln("use " + imp.canonicalPath + "::*;");
			case TIKTypeOnly(names):
				var parts:Array<String> = [];
				for (item in names) {
					if (item.alias != null && item.alias != "") {
						parts.push(item.name + " as " + item.alias);
					} else {
						parts.push(item.name);
					}
				}
				if (parts.length == 1) {
					w.writeln("use " + imp.canonicalPath + "::" + parts[0] + ";");
				} else if (parts.length > 1) {
					w.writeln("use " + imp.canonicalPath + "::{" + parts.join(", ") + "};");
				}
			case TIKPrefixed(alias):
				w.writeln("use " + imp.canonicalPath + " as " + alias + ";");
			case TIKRuntimeHelper(helperKey):
				w.requireHelper(helperKey);
			case TIKHostEdge(_edgeKey):
				w.writeln("use " + imp.canonicalPath + ";");
			case TIKPart(_relPath) | TIKPartOf(_relPath):
		}
	}

	static function printStructDecl(w:SourceWriter, sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var visStr = printVisibility(sdecl.visibility);
		var tpStr = RustPrinterType.printTypeParams(sdecl.typeParams);
		if (sdecl.fields.length == 0) {
			w.writeln(visStr + "struct " + sdecl.name + tpStr + " {}");
		} else {
			w.writeln(visStr + "struct " + sdecl.name + tpStr + " {");
			w.indent();
			for (f in sdecl.fields) {
				w.writeln(printVisibility(f.visibility) + RustImports.escapeFieldName(f.name) + ": " + RustPrinterType.printType(f.ty) + ",");
			}
			w.dedent();
			w.writeln("}");
		}
		var methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>> = [];
		if (sdecl.ctor != null) {
			methods.push(sdecl.ctor);
		}
		for (m in sdecl.staticMethods) {
			methods.push(m);
		}
		for (m in sdecl.methods) {
			methods.push(m);
		}
		if (methods.length > 0 || sdecl.statics.length > 0) {
			w.newline();
			printImplBlock(w, sdecl.name, sdecl.typeParams, methods, sdecl.statics);
		}
	}

	static function printTraitDecl(w:SourceWriter, idecl:TInterfaceDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var visStr = printVisibility(idecl.visibility);
		var tpStr = RustPrinterType.printTypeParams(idecl.typeParams);
		var superParts:Array<String> = [];
		for (si in idecl.superInterfaces) {
			superParts.push(RustPrinterType.printType(si));
		}
		var superStr = superParts.length == 0 ? "" : ": " + superParts.join(" + ");
		if (idecl.methods.length == 0) {
			w.writeln(visStr + "trait " + idecl.name + tpStr + superStr + " {}");
			return;
		}
		w.writeln(visStr + "trait " + idecl.name + tpStr + superStr + " {");
		w.indent();
		var i = 0;
		while (i < idecl.methods.length) {
			if (i > 0) {
				w.newline();
			}
			printFunc(w, idecl.methods[i], true);
			i++;
		}
		w.dedent();
		w.writeln("}");
	}

	static function printEnumDecl(w:SourceWriter, edecl:TEnumDecl<RustTyExt>):Void {
		var visStr = printVisibility(edecl.visibility);
		var tpStr = RustPrinterType.printTypeParams(edecl.typeParams);
		if (edecl.variants.length == 0) {
			w.writeln(visStr + "enum " + edecl.name + tpStr + " {}");
			return;
		}
		w.writeln(visStr + "enum " + edecl.name + tpStr + " {");
		w.indent();
		for (v in edecl.variants) {
			if (v.fields.length == 0) {
				w.writeln(v.name + ",");
			} else {
				var parts:Array<String> = [];
				for (f in v.fields) {
					parts.push(RustImports.escapeFieldName(f.name) + ": " + RustPrinterType.printType(f.ty));
				}
				w.writeln(v.name + " { " + parts.join(", ") + " },");
			}
		}
		w.dedent();
		w.writeln("}");
	}

	static function printConstOrStaticField(w:SourceWriter, field:TField<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var visStr = printVisibility(field.visibility);
		var kw = switch (field.mutability) {
			case TMConst | TMFinal | TMLet: "const ";
			case TMVar: "static mut ";
		};
		var initStr = field.init == null ? "" : " = " + RustPrinterExpr.printRootExpr(field.init);
		w.writeln(visStr + kw + field.name + ": " + RustPrinterType.printType(field.ty) + initStr + ";");
	}

	static function printImplBlock(
		w:SourceWriter,
		typeName:String,
		typeParams:Array<TTypeParam<RustTyExt>>,
		methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		consts:Array<TField<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		var tpDecl = RustPrinterType.printTypeParams(typeParams);
		var tpArgs = formatTypeParamNames(typeParams);
		if (methods.length == 0 && consts.length == 0) {
			w.writeln("impl" + tpDecl + " " + typeName + tpArgs + " {}");
			return;
		}
		w.writeln("impl" + tpDecl + " " + typeName + tpArgs + " {");
		w.indent();
		for (c in consts) {
			printConstOrStaticField(w, c);
		}
		var i = 0;
		while (i < methods.length) {
			if (i > 0 || consts.length > 0) {
				w.newline();
			}
			printFunc(w, methods[i], false);
			i++;
		}
		w.dedent();
		w.writeln("}");
	}

	static function printTraitImpl(
		w:SourceWriter,
		traitName:String,
		typeName:String,
		typeParams:Array<TTypeParam<RustTyExt>>,
		methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		var tpDecl = RustPrinterType.printTypeParams(typeParams);
		var tpArgs = formatTypeParamNames(typeParams);
		if (methods.length == 0) {
			w.writeln("impl" + tpDecl + " " + traitName + " for " + typeName + tpArgs + " {}");
			return;
		}
		w.writeln("impl" + tpDecl + " " + traitName + " for " + typeName + tpArgs + " {");
		w.indent();
		var i = 0;
		while (i < methods.length) {
			if (i > 0) {
				w.newline();
			}
			printFunc(w, methods[i], true);
			i++;
		}
		w.dedent();
		w.writeln("}");
	}

	static function printTestSuite(
		w:SourceWriter,
		_name:String,
		helpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		staticHelpers:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>,
		cases:Array<TTestCase<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		w.writeln("#[cfg(test)]");
		w.writeln("mod tests {");
		w.indent();
		w.writeln("use super::*;");
		for (sh in staticHelpers) {
			w.newline();
			printFunc(w, sh, false);
		}
		for (h in helpers) {
			w.newline();
			printFunc(w, h, false);
		}
		for (tc in cases) {
			w.newline();
			w.writeln("#[test]");
			if (tc.returnsResult) {
				w.writeln("fn " + tc.name + "() {");
				w.indent();
				w.writeln("let res = (|| {");
				w.indent();
				RustPrinterStmt.printStmts(w, tc.body);
				w.dedent();
				w.writeln("})();");
				w.writeln("match res {");
				w.indent();
				w.writeln("Ok(_) => {},");
				w.writeln("Err(e) => panic!(\"{:?}\", e),");
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
			} else {
				w.write("fn " + tc.name + "() ");
				RustPrinterStmt.printBlock(w, tc.body);
				w.newline();
			}
		}
		w.dedent();
		w.writeln("}");
	}

	static function printDeclExt(w:SourceWriter, ext:RustDeclExt):Void {
		switch (ext) {
			case RDAttr(attr, inner):
				w.writeln(RustPrinterType.printAttr(attr));
				printDecl(w, inner);
			case RDImplBlock(typeName, typeParams, methods, consts):
				printImplBlock(w, typeName, typeParams, methods, consts);
			case RDTraitImpl(traitName, typeName, typeParams, methods):
				printTraitImpl(w, traitName, typeName, typeParams, methods);
			case RDConstDecl(name, ty, value, visibility):
				w.writeln(
					printVisibility(visibility)
					+ "const "
					+ name
					+ ": "
					+ RustPrinterType.printType(ty)
					+ " = "
					+ RustPrinterExpr.printRootExpr(value)
					+ ";"
				);
			case RDStaticLazyLock(name, ty, init, mode, harnessTestThreads):
				if (harnessTestThreads != null) {
					w.writeln("// rust-test-threads: " + harnessTestThreads);
				}
				var tyStr = RustPrinterType.printType(ty);
				var initStr = RustPrinterExpr.printRootExpr(init);
				switch (mode) {
					case RSMImmutableLazy:
						w.writeln("static " + name + ": std::sync::LazyLock<" + tyStr + "> = std::sync::LazyLock::new(|| " + initStr + ");");
					case RSMThreadAffine:
						w.writeln("thread_local! {");
						w.indent();
						w.writeln("static " + name + ": std::cell::RefCell<" + tyStr + "> = std::cell::RefCell::new(" + initStr + ");");
						w.dedent();
						w.writeln("}");
					case RSMThreadSafeShared:
						w.writeln(
							"pub static "
							+ name
							+ ": std::sync::LazyLock<std::sync::Mutex<"
							+ tyStr
							+ ">> = std::sync::LazyLock::new(|| std::sync::Mutex::new("
							+ initStr
							+ "));"
						);
				}
			case RDModDecl(name, isPublic):
				var prefix = isPublic ? "pub " : "";
				w.writeln(prefix + "mod " + name + ";");
		}
	}

	static function formatTypeParamNames(typeParams:Array<TTypeParam<RustTyExt>>):String {
		if (typeParams.length == 0) {
			return "";
		}
		var names:Array<String> = [];
		for (tp in typeParams) {
			names.push(tp.name);
		}
		return "<" + names.join(", ") + ">";
	}

	static function isUnitType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(TSVoid | TSUnit): true;
			case _: false;
		};
	}
}

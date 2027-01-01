package brbr.targets.ts.ast;

import bir.BirMeta;
import brbr.passes.DefaultArgPass;
import brbr.passes.DefaultArgPass.DefaultArgValue;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.ts.ast.TsExt.TsDeclExt;
import brbr.targets.ts.ast.TsExt.TsExprExt;
import brbr.targets.ts.ast.TsExt.TsStmtExt;
import brbr.targets.ts.ast.TsExt.TsTyExt;

/**
 * Prints TypeScript declarations and complete TFile modules from the
 * two-layer Target AST using SourceWriter.
 */
class TsPrinterDecl {
	static var metaDefaults:Array<{owner:String, field:String, defaults:Array<Null<DefaultArgValue>>}> = [];

	public static function clearMetaDefaults():Void {
		metaDefaults = [];
	}

	public static function registerMetaDefaults(
		owner:String,
		field:String,
		defaults:Array<Null<DefaultArgValue>>
	):Void {
		var i = 0;
		while (i < metaDefaults.length) {
			if (metaDefaults[i].owner == owner && metaDefaults[i].field == field) {
				metaDefaults[i].defaults = defaults;
				return;
			}
			i = i + 1;
		}
		metaDefaults.push({owner: owner, field: field, defaults: defaults});
	}

	static function lookupDefaults(owner:String, field:String):Null<Array<Null<DefaultArgValue>>> {
		var i = 0;
		while (i < metaDefaults.length) {
			if (metaDefaults[i].owner == owner && metaDefaults[i].field == field) {
				return metaDefaults[i].defaults;
			}
			i = i + 1;
		}
		if (DefaultArgPass.lastPass != null) {
			return DefaultArgPass.lastPass.findDefaults(owner, field);
		}
		return null;
	}

	public static function printFile(file:TFile<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>):String {
		var bodyWriter = new SourceWriter();
		var i = 0;
		while (i < file.decls.length) {
			if (i > 0) {
				bodyWriter.newline();
			}
			printDecl(file.decls[i], bodyWriter);
			i = i + 1;
		}

		var out = new SourceWriter();
		var h = 0;
		while (h < file.headerComments.length) {
			out.writeln("// " + file.headerComments[h]);
			h = h + 1;
		}
		if (file.headerComments.length > 0 && (file.imports.length > 0 || file.decls.length > 0)) {
			out.newline();
		}

		var impIdx = 0;
		while (impIdx < file.imports.length) {
			out.requireImport(file.imports[impIdx]);
			impIdx = impIdx + 1;
		}
		var bodyImports = bodyWriter.sortedImports();
		var bi = 0;
		while (bi < bodyImports.length) {
			out.requireImport(bodyImports[bi]);
			bi = bi + 1;
		}

		var sortedImports = out.sortedImports();
		var si = 0;
		while (si < sortedImports.length) {
			printImport(sortedImports[si], out);
			si = si + 1;
		}
		if (sortedImports.length > 0 && file.decls.length > 0) {
			out.newline();
		}

		out.write(bodyWriter.finish());
		return out.finish();
	}

	public static function printDecl(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		writer:SourceWriter
	):Void {
		printDeclWithPrefix(decl, "", writer);
	}

	static function printDeclWithPrefix(
		decl:TDecl<TsDeclExt, TsStmtExt, TsExprExt, TsTyExt>,
		exportPrefix:String,
		writer:SourceWriter
	):Void {
		switch (decl) {
			case DClass(c):
				var exp = resolveExportPrefix(c.visibility, exportPrefix);
				printClass(c, exp, writer);
			case DInterface(iface):
				var exp = resolveExportPrefix(iface.visibility, exportPrefix);
				printInterface(iface, exp, writer);
			case DEnum(en):
				var exp = resolveExportPrefix(en.visibility, exportPrefix);
				printEnum(en, exp, writer);
			case DFunc(fn):
				var exp = resolveExportPrefix(fn.visibility, exportPrefix);
				printFunc(fn, exp, false, writer);
			case DConst(field):
				var exp = resolveExportPrefix(field.visibility, exportPrefix);
				printTopConst(field, exp, writer);
			case DTypeAlias(name, visibility, typeParams, target, _):
				var exp = resolveExportPrefix(visibility, exportPrefix);
				writer.writeln(
					exp + "type " + name + TsPrinterType.printTypeParams(typeParams)
					+ " = " + TsPrinterType.printType(target) + ";"
				);
			case DTestSuite(name, helpers, staticHelpers, cases, _):
				printTestSuite(name, helpers, staticHelpers, cases, writer);
			case DExt(ext):
				printExt(ext, exportPrefix, writer);
		}
	}

	static function printClass(
		decl:TStructDecl<TsStmtExt, TsExprExt, TsTyExt>,
		exportPrefix:String,
		writer:SourceWriter
	):Void {
		var header = exportPrefix + "class " + decl.name + TsPrinterType.printTypeParams(decl.typeParams);
		if (decl.superType != null) {
			header = header + " extends " + TsPrinterType.printType(decl.superType);
		}
		if (decl.interfaces.length > 0) {
			var implParts:Array<String> = [];
			var i = 0;
			while (i < decl.interfaces.length) {
				implParts.push(TsPrinterType.printType(decl.interfaces[i]));
				i = i + 1;
			}
			header = header + " implements " + implParts.join(", ");
		}
		writer.writeln(header + " {");
		writer.indent();

		var si = 0;
		while (si < decl.statics.length) {
			printClassField(decl.statics[si], true, writer);
			si = si + 1;
		}
		var getterNames:Array<String> = [];
		var gmi = 0;
		while (gmi < decl.methods.length) {
			var mn = decl.methods[gmi].name;
			if (StringTools.startsWith(mn, "get_")) {
				getterNames.push(mn.substr(4));
			}
			gmi = gmi + 1;
		}
		var fi = 0;
		while (fi < decl.fields.length) {
			var cf = decl.fields[fi];
			if (!cf.isStatic && cf.init == null && getterNames.indexOf(cf.name) >= 0) {
				var vis = cf.visibility == TVPublic ? "public " : (cf.visibility == TVPrivate ? "private " : "");
				writer.writeln(vis + "get " + cf.name + "(): " + TsPrinterType.printType(cf.ty) + " { return this.get_" + cf.name + "(); }");
			} else {
				printClassField(cf, false, writer);
			}
			fi = fi + 1;
		}
		if (decl.ctor != null) {
			printCtor(decl.ctor, decl.fullName, writer);
		} else {
			var uninitFields:Array<TField<TsStmtExt, TsExprExt, TsTyExt>> = [];
			var ufi = 0;
			while (ufi < decl.fields.length) {
				var uf = decl.fields[ufi];
				if (!uf.isStatic && uf.init == null && getterNames.indexOf(uf.name) < 0) {
					uninitFields.push(uf);
				}
				ufi = ufi + 1;
			}
			if (uninitFields.length > 0) {
				var ctorParams:Array<String> = [];
				var cpi = 0;
				while (cpi < uninitFields.length) {
					var cf = uninitFields[cpi];
					ctorParams.push(cf.name + ": " + TsPrinterType.printType(cf.ty));
					cpi = cpi + 1;
				}
				writer.writeln("constructor(" + ctorParams.join(", ") + ") {");
				writer.indent();
				var cai = 0;
				while (cai < uninitFields.length) {
					var af = uninitFields[cai];
					writer.writeln("this." + af.name + " = " + af.name + ";");
					cai = cai + 1;
				}
				writer.dedent();
				writer.writeln("}");
			}
		}
		var smi = 0;
		while (smi < decl.staticMethods.length) {
			printFunc(decl.staticMethods[smi], "", true, writer, decl.fullName);
			smi = smi + 1;
		}
		var mi = 0;
		while (mi < decl.methods.length) {
			printFunc(decl.methods[mi], "", true, writer, decl.fullName);
			mi = mi + 1;
		}

		writer.dedent();
		writer.writeln("}");
	}

	static function printClassField(
		field:TField<TsStmtExt, TsExprExt, TsTyExt>,
		isStatic:Bool,
		writer:SourceWriter
	):Void {
		var visKw = field.visibility == TVPublic ? "public " : "";
		var staticKw = (isStatic || field.isStatic) ? "static " : "";
		var roKw = (field.mutability == TMConst || field.mutability == TMFinal) ? "readonly " : "";
		var initText = if (field.init != null) {
			var isBigIntTy = switch (field.ty) { case TTyScalar(TSInt64 | TSUInt64): true; case _: false; };
			var coercedInit = if (isBigIntTy) switch (field.init.kind) {
				case ELit(TLInt(v, bits, signed)) if (bits != 64):
					CoreAst.mkExpr(ELit(TLInt(v, 64, signed)), field.init.ty, field.init.span);
				case _: field.init;
			} else field.init;
			" = " + TsPrinterExpr.printExpr(coercedInit, writer);
		} else "";
		writer.writeln(visKw + staticKw + roKw + field.name + ": " + TsPrinterType.printType(field.ty) + initText + ";");
	}

	static function printCtor(
		ctor:TFunc<TsStmtExt, TsExprExt, TsTyExt>,
		classFullName:String,
		writer:SourceWriter
	):Void {
		var defaults:Null<Array<Null<DefaultArgValue>>> = lookupDefaults(classFullName, "new");
		writer.writeln("constructor(" + printParams(ctor.params, defaults) + ") {");
		writer.indent();
		if (ctor.body != null) {
			TsPrinterStmt.printStmts(ctor.body, writer);
		}
		writer.dedent();
		writer.writeln("}");
	}

	static function printInterface(
		decl:TInterfaceDecl<TsStmtExt, TsExprExt, TsTyExt>,
		exportPrefix:String,
		writer:SourceWriter
	):Void {
		var header = exportPrefix + "interface " + decl.name + TsPrinterType.printTypeParams(decl.typeParams);
		if (decl.superInterfaces.length > 0) {
			var parts:Array<String> = [];
			var i = 0;
			while (i < decl.superInterfaces.length) {
				parts.push(TsPrinterType.printType(decl.superInterfaces[i]));
				i = i + 1;
			}
			header = header + " extends " + parts.join(", ");
		}
		writer.writeln(header + " {");
		writer.indent();
		var fi = 0;
		while (fi < decl.fields.length) {
			var f = decl.fields[fi];
			var ro = f.isReadOnly ? "readonly " : "";
			writer.writeln(ro + f.name + ": " + TsPrinterType.printType(f.ty) + ";");
			fi = fi + 1;
		}
		var mi = 0;
		while (mi < decl.methods.length) {
			var m = decl.methods[mi];
			writer.writeln(
				m.name + TsPrinterType.printTypeParams(m.typeParams)
				+ "(" + printParams(m.params, null, false) + "): " + TsPrinterType.printType(m.retType) + ";"
			);
			mi = mi + 1;
		}
		writer.dedent();
		writer.writeln("}");
	}

	static function printEnum(
		decl:TEnumDecl<TsTyExt>,
		exportPrefix:String,
		writer:SourceWriter
	):Void {
		var tp = TsPrinterType.printTypeParams(decl.typeParams);
		if (decl.variants.length == 0) {
			writer.writeln(exportPrefix + "type " + decl.name + tp + " = never;");
			return;
		}
		var parts:Array<String> = [];
		var i = 0;
		while (i < decl.variants.length) {
			var v = decl.variants[i];
			var fParts:Array<String> = ["tag: " + TsPrinterExpr.quoteString(v.name)];
			var fi = 0;
			while (fi < v.fields.length) {
				var f = v.fields[fi];
				fParts.push(f.name + ": " + TsPrinterType.printType(f.ty));
				fi = fi + 1;
			}
			parts.push("{ " + fParts.join("; ") + " }");
			i = i + 1;
		}
		writer.writeln(exportPrefix + "type " + decl.name + tp + " = " + parts.join(" | ") + ";");
	}

	static function printFunc(
		fn:TFunc<TsStmtExt, TsExprExt, TsTyExt>,
		exportPrefix:String,
		isMethod:Bool,
		writer:SourceWriter,
		?ownerFullName:String
	):Void {
		var visKw = (isMethod && fn.visibility == TVPublic) ? "public " : "";
		var staticKw = (isMethod && fn.isStatic) ? "static " : "";
		var overrideKw = (isMethod && fn.isOverride) ? "override " : "";
		var asyncKw = fn.isAsync ? "async " : "";
		var fnKw = isMethod ? "" : "function ";
		var defaults:Null<Array<Null<DefaultArgValue>>> = ownerFullName != null ? lookupDefaults(ownerFullName, fn.name) : null;
		var sig = exportPrefix + visKw + staticKw + overrideKw + asyncKw + fnKw + fn.name
			+ TsPrinterType.printTypeParams(fn.typeParams)
			+ "(" + printParams(fn.params, defaults, fn.body != null) + "): " + TsPrinterType.printType(fn.retType);
		if (fn.body == null) {
			writer.writeln(sig + ";");
			return;
		}
		writer.writeln(sig + " {");
		writer.indent();
		var bodyToPrint = fixBareOptionPerceusRet(fn.body, fn.retType);
		TsPrinterStmt.printStmts(bodyToPrint, writer);
		if (!isVoidType(fn.retType) && endsWithSwitchWithoutDefault(bodyToPrint)) {
			writer.writeln('throw new Error("unreachable");');
		}
		writer.dedent();
		writer.writeln("}");
	}

	static function fixBareOptionPerceusRet(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		retTy:TType<TsTyExt>
	):Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>> {
		var isFullOption = switch (retTy) {
			case TTyNamed(_, "Option", args) if (args.length > 0): true;
			case _: false;
		};
		if (!isFullOption) return stmts;
		return [for (st in stmts) switch (st) {
			case SLocal(n, TTyNamed(_, "Option", []), mut, init, sp) if (BirMeta.isPerceusRetTemp(n)):
				SLocal(n, retTy, mut, init, sp);
			case SBlock(inner, sp):
				SBlock(fixBareOptionPerceusRet(inner, retTy), sp);
			case SIf(c, tb, eb, sp):
				SIf(c, fixBareOptionPerceusRet(tb, retTy), eb != null ? fixBareOptionPerceusRet(eb, retTy) : null, sp);
			case _: st;
		}];
	}

	static function isVoidType(ty:TType<TsTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(TSVoid) | TTyScalar(TSUnit): true;
			case TTyExt(TTVoid): true;
			case _: false;
		};
	}

	static function endsWithSwitchWithoutDefault(stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>):Bool {
		if (stmts.length == 0) {
			return false;
		}
		return switch (stmts[stmts.length - 1]) {
			case SSwitch(_, _, defaultArm, _): defaultArm == null;
			case SExt(TSTaggedUnionSwitch(_, _, _, defaultBody)): defaultBody == null;
			case SBlock(inner, _): endsWithSwitchWithoutDefault(inner);
			case _: false;
		};
	}

	static function printTopConst(
		field:TField<TsStmtExt, TsExprExt, TsTyExt>,
		exportPrefix:String,
		writer:SourceWriter
	):Void {
		var kw = field.mutability == TMVar ? "let" : "const";
		var initText = if (field.init != null) {
			var isBigIntTy = switch (field.ty) { case TTyScalar(TSInt64 | TSUInt64): true; case _: false; };
			var coercedInit = if (isBigIntTy) switch (field.init.kind) {
				case ELit(TLInt(v, bits, signed)) if (bits != 64):
					CoreAst.mkExpr(ELit(TLInt(v, 64, signed)), field.init.ty, field.init.span);
				case _: field.init;
			} else field.init;
			" = " + TsPrinterExpr.printExpr(coercedInit, writer);
		} else "";
		writer.writeln(exportPrefix + kw + " " + field.name + ": " + TsPrinterType.printType(field.ty) + initText + ";");
	}

	static function printTestSuite(
		name:String,
		helpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>>,
		staticHelpers:Array<TFunc<TsStmtExt, TsExprExt, TsTyExt>>,
		cases:Array<TTestCase<TsStmtExt, TsExprExt, TsTyExt>>,
		writer:SourceWriter
	):Void {
		writer.writeln("// test suite: " + name);
		var shi = 0;
		while (shi < staticHelpers.length) {
			var shPrefix = staticHelpers[shi].visibility == TVPublic ? "export " : "";
			printFunc(staticHelpers[shi], shPrefix, false, writer);
			shi = shi + 1;
		}
		var hi = 0;
		while (hi < helpers.length) {
			printFunc(helpers[hi], "", false, writer);
			hi = hi + 1;
		}
		var ci = 0;
		while (ci < cases.length) {
			var tc = cases[ci];
			var retTy = tc.returnsResult ? inferTestResultType(tc.body) : "void";
			writer.writeln("export function test_" + sanitizeIdent(tc.name) + "(): " + retTy + " {");
			writer.indent();
			TsPrinterStmt.printStmts(tc.body, writer);
			writer.dedent();
			writer.writeln("}");
			ci = ci + 1;
		}
	}

	static function inferTestResultType(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>
	):String {
		var okTy:Null<String> = null;
		var errTy:Null<String> = null;
		var found:Array<String> = [null, null];
		scanTestResultReturns(stmts, found);
		okTy = found[0] != null ? found[0] : "void";
		errTy = found[1] != null ? found[1] : "string";
		return "BoringResult<" + okTy + ", " + errTy + ">";
	}

	static function scanTestResultReturns(
		stmts:Array<TStmt<TsStmtExt, TsExprExt, TsTyExt>>,
		found:Array<String>,
		?outerErrLocalTypes:Null<Array<{name:String, ty:String}>>
	):Void {
		var errLocalTypes:Array<{name:String, ty:String}> = outerErrLocalTypes != null ? outerErrLocalTypes.copy() : [];
		for (s in stmts) {
			switch (s) {
				case SLocal(n, ty, _, _, _) if (ty != null):
					errLocalTypes.push({name: n, ty: TsPrinterType.printType(ty)});
				case SReturn(re, _) if (re != null):
					switch (re.kind) {
						case EExt(TEInlineObjectLit(fields)):
							var okVal:Null<Bool> = null;
							var valExpr:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = null;
							var errExpr:Null<TExpr<TsStmtExt, TsExprExt, TsTyExt>> = null;
							for (f in fields) {
								if (f.name == "ok") {
									switch (f.value.kind) {
										case ELit(TLBool(b)): okVal = b;
										case _:
									}
								} else if (f.name == "value") {
									valExpr = f.value;
								} else if (f.name == "error") {
									errExpr = f.value;
								}
							}
							if (okVal == true && valExpr != null && found[0] == null) {
								switch (valExpr.kind) {
									case ELit(TLBool(_)): found[0] = "boolean";
									case _:
										var vt = TsPrinterType.printType(valExpr.ty);
										if (vt != "unknown" && vt != "undefined") {
											found[0] = vt;
										}
								}
							} else if (okVal == false && errExpr != null && found[1] == null) {
								var et:Null<String> = null;
								switch (errExpr.kind) {
									case EIdent(en):
										var li = errLocalTypes.length - 1;
										while (li >= 0) {
											if (errLocalTypes[li].name == en) {
												et = errLocalTypes[li].ty;
												break;
											}
											li = li - 1;
										}
									case _:
								}
								if (et == null) {
									var pt = TsPrinterType.printType(errExpr.ty);
									if (pt != "unknown" && pt != "undefined") et = pt;
								}
								if (et != null) found[1] = et;
							}
						case _:
					}
				case SIf(_, tb, eb, _):
					scanTestResultReturns(tb, found, errLocalTypes);
					if (eb != null) scanTestResultReturns(eb, found, errLocalTypes);
				case SBlock(inner, _):
					scanTestResultReturns(inner, found, errLocalTypes);
				case SWhile(_, body, _):
					scanTestResultReturns(body, found, errLocalTypes);
				case SForRange(_, _, _, _, body, _):
					scanTestResultReturns(body, found, errLocalTypes);
				case SSwitch(_, arms, def, _):
					for (a in arms) scanTestResultReturns(a.body, found, errLocalTypes);
					if (def != null) scanTestResultReturns(def, found, errLocalTypes);
				case _:
			}
		}
	}

	static function printExt(
		ext:TsDeclExt,
		exportPrefix:String,
		writer:SourceWriter
	):Void {
		switch (ext) {
			case TDExportModifier(isDefault, inner):
				var prefix = isDefault ? "export default " : "export ";
				printDeclWithPrefix(inner, prefix, writer);
			case TDTypeAliasExport(name, typeParams, target):
				writer.writeln(
					"export type " + name + TsPrinterType.printTypeParams(typeParams)
					+ " = " + TsPrinterType.printType(target) + ";"
				);
			case TDRuntimeHelperDecl(helperKey, sourceBody):
				writer.writeln("// runtime helper: " + helperKey);
				writer.writeIndentedLines(sourceBody);
			case TDTaggedUnionDecl(name, typeParams, variants):
				var tp = TsPrinterType.printTypeParams(typeParams);
				if (variants.length == 0) {
					writer.writeln(exportPrefix + "type " + name + tp + " = never;");
				} else {
					var parts:Array<String> = [];
					var i = 0;
					while (i < variants.length) {
						var v = variants[i];
						var fParts:Array<String> = ["tag: " + TsPrinterExpr.quoteString(v.tag)];
						var fi = 0;
						while (fi < v.fields.length) {
							var f = v.fields[fi];
							fParts.push(f.name + ": " + TsPrinterType.printType(f.ty));
							fi = fi + 1;
						}
						parts.push("{ " + fParts.join("; ") + " }");
						i = i + 1;
					}
					var p = exportPrefix != "" ? exportPrefix : "export ";
					writer.writeln(p + "type " + name + tp + " = " + parts.join(" | ") + ";");
				}
			case TDGenericEnumCompanion(name, typeParams, variants):
				var p = exportPrefix != "" ? exportPrefix : "export ";
				var tp = TsPrinterType.printTypeParams(typeParams);
				var tpNames:Array<String> = [];
				var tni = 0;
				while (tni < typeParams.length) {
					tpNames.push(typeParams[tni].name);
					tni = tni + 1;
				}
				var neverArgs:Array<String> = [];
				var nai = 0;
				while (nai < typeParams.length) {
					neverArgs.push("never");
					nai = nai + 1;
				}
				var retTy = name + "<" + tpNames.join(", ") + ">";
				var neverRetTy = name + "<" + neverArgs.join(", ") + ">";
				var entries:Array<String> = [];
				var i = 0;
				while (i < variants.length) {
					var v = variants[i];
					var tagLit = TsPrinterExpr.quoteString(v.tag);
					if (v.fields.length == 0) {
						entries.push(v.tag + ": { tag: " + tagLit + " } as " + neverRetTy);
					} else {
						var params:Array<String> = [];
						var objParts:Array<String> = ["tag: " + tagLit];
						var fi = 0;
						while (fi < v.fields.length) {
							var f = v.fields[fi];
							params.push(f.name + ": " + TsPrinterType.printType(f.ty));
							objParts.push(f.name);
							fi = fi + 1;
						}
						entries.push(v.tag + ": " + tp + "(" + params.join(", ") + "): " + retTy + " => ({ " + objParts.join(", ") + " })");
					}
					i = i + 1;
				}
				writer.writeln(p + "const " + name + " = { " + entries.join(", ") + " };");
			case TDExternBinding(moduleName, exportName, nativeName):
				if (exportName != null && nativeName != null && exportName != nativeName) {
					writer.writeln(
						"import { " + exportName + " as " + nativeName + " } from "
						+ TsPrinterExpr.quoteString(moduleName) + ";"
					);
				} else if (exportName != null) {
					writer.writeln(
						"import { " + exportName + " } from "
						+ TsPrinterExpr.quoteString(moduleName) + ";"
					);
				} else if (nativeName != null) {
					writer.writeln(
						"import * as " + nativeName + " from "
						+ TsPrinterExpr.quoteString(moduleName) + ";"
					);
				} else {
					writer.writeln("import " + TsPrinterExpr.quoteString(moduleName) + ";");
				}
		}
	}

	static function printImport(imp:TImport, writer:SourceWriter):Void {
		var pathLit = TsPrinterExpr.quoteString(imp.canonicalPath);
		switch (imp.kind) {
			case TIKModule:
				writer.writeln("import " + pathLit + ";");
			case TIKNamed(names):
				writer.writeln("import { " + formatImportItems(names) + " } from " + pathLit + ";");
			case TIKTypeOnly(names):
				writer.writeln("import type { " + formatImportItems(names) + " } from " + pathLit + ";");
			case TIKWildcard(alias):
				writer.writeln("import * as " + alias + " from " + pathLit + ";");
			case TIKPrefixed(alias):
				writer.writeln("import * as " + alias + " from " + pathLit + ";");
			case TIKRuntimeHelper(helperKey):
				writer.writeln("// runtime helper import: " + helperKey);
			case TIKHostEdge(edgeKey):
				writer.writeln("// host edge: " + edgeKey);
			case TIKPart(relPath):
				writer.writeln("import " + TsPrinterExpr.quoteString(relPath) + ";");
			case TIKPartOf(relPath):
				writer.writeln("// part of: " + relPath);
		}
	}

	static function formatImportItems(items:Array<TImportItem>):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < items.length) {
			var item = items[i];
			if (item.alias != null && item.alias != item.name) {
				parts.push(item.name + " as " + item.alias);
			} else {
				parts.push(item.name);
			}
			i = i + 1;
		}
		return parts.join(", ");
	}

	static function formatDefaultArg(val:DefaultArgValue, isBigInt:Bool = false):String {
		return switch (val) {
			case DAVInt(v): isBigInt ? (Std.string(v) + "n") : Std.string(v);
			case DAVFloat(s): s;
			case DAVString(s): TsPrinterExpr.quoteString(s);
			case DAVBool(b): b ? "true" : "false";
			case DAVNull: "null";
			case DAVEnum(_, ctorName, _): '{ tag: "' + ctorName + '" as const }';
		};
	}

	static function printParams(
		params:Array<TParam<TsTyExt>>,
		?defaults:Null<Array<Null<DefaultArgValue>>>,
		allowDefaults:Bool = true
	):String {
		var trailingNullableFrom = params.length;
		if (allowDefaults) {
			var oi = params.length - 1;
			while (oi >= 0) {
				var hasDef = (defaults != null && oi < defaults.length && defaults[oi] != null);
				var isNullable = switch (params[oi].ty) {
					case TTyNullable(_): true;
					case _: false;
				};
				if (hasDef || params[oi].isOptional || isNullable) {
					if (isNullable && !hasDef) {
						trailingNullableFrom = oi;
					}
					oi = oi - 1;
				} else {
					break;
				}
			}
		}
		var names = TsPrinterType.uniqueParamNames([for (p in params) p.name]);
		var parts:Array<String> = [];
		var i = 0;
		while (i < params.length) {
			var p = params[i];
			var pname = names[i];
			var defVal = (defaults != null && i < defaults.length) ? defaults[i] : null;
			if (defVal != null) {
				var isBigInt = switch (p.ty) {
					case TTyScalar(TSInt64 | TSUInt64): true;
					case TTyNullable(TTyScalar(TSInt64 | TSUInt64)): true;
					case _: false;
				};
				parts.push(pname + ": " + TsPrinterType.printType(p.ty) + " = " + formatDefaultArg(defVal, isBigInt));
			} else if (allowDefaults && i >= trailingNullableFrom) {
				switch (p.ty) {
					case TTyNullable(_):
						parts.push(pname + ": " + TsPrinterType.printType(p.ty) + " = null");
					case _:
						var opt = p.isOptional ? "?" : "";
						parts.push(pname + opt + ": " + TsPrinterType.printType(p.ty));
				}
			} else if (p.isOptional) {
				parts.push(pname + "?: " + TsPrinterType.printType(p.ty));
			} else {
				parts.push(pname + ": " + TsPrinterType.printType(p.ty));
			}
			i = i + 1;
		}
		return parts.join(", ");
	}

	static function resolveExportPrefix(visibility:TVisibility, explicitPrefix:String):String {
		if (explicitPrefix != "") {
			return explicitPrefix;
		}
		return visibility == TVPublic ? "export " : "";
	}

	static function sanitizeIdent(name:String):String {
		var out = "";
		var i = 0;
		while (i < name.length) {
			var c = name.charCodeAt(i);
			var isAlphaNum = (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;
			out = out + (isAlphaNum ? name.charAt(i) : "_");
			i = i + 1;
		}
		return out;
	}
}

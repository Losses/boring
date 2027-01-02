package brbr.targets.kotlin.ast;

import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.kotlin.KotlinNameEscape;
import brbr.targets.kotlin.KotlinTestMeta;
import brbr.targets.kotlin.ast.KotlinExt;
import brbr.targets.kotlin.ast.KotlinPrinterExpr;
import brbr.targets.kotlin.ast.KotlinPrinterStmt;
import brbr.targets.kotlin.ast.KotlinPrinterType;

class KotlinPrinterDecl {
	static var activeTestAnnotation:String = "@Test";

	public static function printFile(file:TFile<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>):String {
		var w = new SourceWriter("    ");
		for (c in file.headerComments) {
			w.writeln("// " + c);
		}
		if (file.headerComments.length > 0) {
			w.newline();
		}
		for (imp in file.imports) {
			w.requireImport(imp);
		}
		var hasTestSuite = false;
		var hasValueClass = false;
		for (d in file.decls) {
			switch (d) {
				case DTestSuite(_, _, _, cases, _):
					if (cases.length > 0) {
						hasTestSuite = true;
					}
				case DExt(KDValueClass(_, _, _, _, _)):
					hasValueClass = true;
				case _:
			}
		}
		if (hasValueClass) {
			w.requireImport({
				kind: TIKNamed([{name: "JvmInline", alias: null}]),
				canonicalPath: "kotlin.jvm",
				sortKey: "kotlin.jvm",
				isTestOnly: false
			});
		}
		var hasConflictingTestImport = false;
		for (imp in file.imports) {
			if (imp.canonicalPath != KotlinTestMeta.annotationPackage && imp.canonicalPath != "kotlin.test") {
				switch (imp.kind) {
					case TIKModule:
						if (StringTools.endsWith(imp.canonicalPath, ".Test") || imp.canonicalPath == "Test") {
							hasConflictingTestImport = true;
						}
					case TIKNamed(names):
						for (n in names) {
							if (n.name == "Test" && (n.alias == null || n.alias == "Test")) {
								hasConflictingTestImport = true;
							}
						}
					case _:
				}
			}
		}
		activeTestAnnotation = hasConflictingTestImport ? KotlinTestMeta.annotationUsage : "@Test";
		if (hasTestSuite && !hasConflictingTestImport) {
			w.requireImport({
				kind: TIKNamed([{name: "Test", alias: null}]),
				canonicalPath: KotlinTestMeta.annotationPackage,
				sortKey: KotlinTestMeta.annotationPackage,
				isTestOnly: true
			});
		}
		var packageHeader = extractPackageHeader(file.decls);
		if (packageHeader != null) {
			w.writeln("package " + packageHeader);
			w.newline();
		}
		var sortedImps = w.sortedImports();
		for (imp in sortedImps) {
			printImport(w, imp);
		}
		if (sortedImps.length > 0) {
			w.newline();
		}
		var first = true;
		for (d in file.decls) {
			switch (d) {
				case DExt(KDPackageHeader(_)):
				case _:
					if (!first) {
						w.newline();
					}
					printDecl(w, d);
					first = false;
			}
		}
		return w.finish();
	}

	public static function printTypeParamsHeader(params:Array<TTypeParam<KotlinTyExt>>):String {
		if (params.length == 0) {
			return "";
		}
		var parts:Array<String> = [];
		for (p in params) {
			if (p.bounds.length == 1) {
				parts.push(p.name + " : " + KotlinPrinterType.printType(p.bounds[0]));
			} else {
				parts.push(p.name);
			}
		}
		return "<" + parts.join(", ") + ">";
	}

	public static function printWhereClause(params:Array<TTypeParam<KotlinTyExt>>):String {
		var clauses:Array<String> = [];
		for (p in params) {
			if (p.bounds.length > 1) {
				for (b in p.bounds) {
					clauses.push(p.name + " : " + KotlinPrinterType.printType(b));
				}
			}
		}
		if (clauses.length == 0) {
			return "";
		}
		return "where " + clauses.join(", ");
	}

	public static function printDecl(w:SourceWriter, decl:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Void {
		switch (decl) {
			case DClass(s):
				printStructDecl(w, s, s.isDataClass);
			case DInterface(i):
				printInterfaceDecl(w, i);
			case DEnum(e):
				printEnumDecl(w, e);
			case DFunc(fn):
				printFunc(w, fn, false);
			case DConst(field):
				printField(w, field, true);
			case DTypeAlias(name, vis, typeParams, target, _):
				var vStr = printVisibility(vis);
				var tpStr = printTypeParamsUse(typeParams);
				var prefix = vStr.length > 0 ? vStr + " " : "";
				var targetStr = switch (target) {
					case TTyParam(_):
						"Any?";
					case _:
						KotlinPrinterType.printType(target);
				};
				w.writeln(prefix + "typealias " + name + tpStr + " = " + targetStr);
			case DTestSuite(name, helpers, staticHelpers, cases, _):
				printTestSuite(w, name, helpers, staticHelpers, cases);
			case DExt(ext):
				printExtDecl(w, ext);
		}
	}

	static function extractPackageHeader(decls:Array<TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Null<String> {
		for (d in decls) {
			switch (d) {
				case DExt(KDPackageHeader(packName)):
					return packName;
				case _:
			}
		}
		return null;
	}

	static function printImport(w:SourceWriter, imp:TImport):Void {
		switch (imp.kind) {
			case TIKModule:
				w.writeln("import " + imp.canonicalPath);
			case TIKNamed(names):
				for (item in names) {
					if (item.alias != null && item.alias.length > 0) {
						w.writeln("import " + imp.canonicalPath + "." + item.name + " as " + item.alias);
					} else {
						w.writeln("import " + imp.canonicalPath + "." + item.name);
					}
				}
			case TIKWildcard(_):
				w.writeln("import " + imp.canonicalPath + ".*");
			case TIKTypeOnly(names):
				for (item in names) {
					if (item.alias != null && item.alias.length > 0) {
						w.writeln("import " + imp.canonicalPath + "." + item.name + " as " + item.alias);
					} else {
						w.writeln("import " + imp.canonicalPath + "." + item.name);
					}
				}
			case TIKPrefixed(alias):
				w.writeln("import " + imp.canonicalPath + " as " + alias);
			case TIKRuntimeHelper(_) | TIKHostEdge(_) | TIKPart(_) | TIKPartOf(_):
		}
	}

	static function printVisibility(vis:TVisibility):String {
		return switch (vis) {
			case TVPublic: "";
			case TVPrivate: "private";
			case TVInternal: "internal";
			case TVPackage: "internal";
		};
	}

	static function printStructDecl(w:SourceWriter, s:TStructDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, isDataClass:Bool, ?overrideOrdinal:Null<Int>):Void {
		var vis = s.visibility == TVPrivate ? "internal" : printVisibility(s.visibility);
		var mods:Array<String> = [];
		if (vis.length > 0) {
			mods.push(vis);
		}
		if (!s.isFinal && !isDataClass) {
			mods.push("open");
		}
		if (isDataClass) {
			mods.push("data");
		}
		mods.push("class");
		var header = mods.join(" ") + " " + s.name + printTypeParamsHeader(s.typeParams);
		var bodyFields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		var hasDataClassCtorFromFields = isDataClass && s.fields.length > 0;
		if (hasDataClassCtorFromFields) {
			var ctorParts:Array<String> = [];
			var usedNames:Array<String> = [];
			if (s.ctor != null && s.ctor.params.length > 0) {
				for (p in s.ctor.params) {
					var matchedField:Null<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = null;
					for (f in s.fields) {
						if (f.name == p.name && !isComputedGetterField(f)) {
							matchedField = f;
							break;
						}
					}
					if (matchedField != null) {
						usedNames.push(matchedField.name);
						var kw = matchedField.mutability == TMVar ? "var" : "val";
						var fTyStr = KotlinPrinterType.printType(matchedField.ty);
						var fInit = if (matchedField.init != null) {
							" = " + printFieldInit(fTyStr, matchedField.init);
						} else if (p.defaultExpr != null) {
							var dStr = formatDefaultExpr(p.defaultExpr, fTyStr);
							if (dStr != null) {
								" = " + dStr;
							} else if (isNullableTopLevelType(fTyStr)) {
								" = null";
							} else if (p.isOptional) {
								defaultInitForNonNull(fTyStr);
							} else {
								"";
							}
						} else if (isNullableTopLevelType(fTyStr)) {
							" = null";
						} else if (p.isOptional) {
							defaultInitForNonNull(fTyStr);
						} else {
							"";
						};
						ctorParts.push(kw + " " + matchedField.name + ": " + fTyStr + fInit);
					}
				}
			}
			for (f in s.fields) {
				if (usedNames.indexOf(f.name) >= 0) {
					continue;
				}
				if (isComputedGetterField(f) || (s.ctor != null && isFieldAssignedInStmts(s.ctor.body, f.name))) {
					bodyFields.push(f);
				} else {
					var kw = f.mutability == TMVar ? "var" : "val";
					var fTyStr = KotlinPrinterType.printType(f.ty);
					var fInit = if (f.init != null) {
						" = " + printFieldInit(fTyStr, f.init);
					} else if (isNullableTopLevelType(fTyStr)) {
						" = null";
					} else {
						"";
					};
					ctorParts.push(kw + " " + f.name + ": " + fTyStr + fInit);
				}
			}
			header += "(" + ctorParts.join(", ") + ")";
		} else if (s.ctor != null) {
			var ctorVis = (s.ctor.visibility == TVPublic || s.visibility != TVPublic) ? "" : " " + printVisibility(s.ctor.visibility) + " constructor";
			header += ctorVis + "(" + formatParams(s.ctor.params) + ")";
			bodyFields = s.fields;
		} else {
			var ctorParts:Array<String> = [];
			for (f in s.fields) {
				if (!f.isStatic && f.init == null) {
					var kw = f.mutability == TMVar ? "var" : "val";
					ctorParts.push(kw + " " + f.name + ": " + KotlinPrinterType.printType(f.ty));
				} else {
					bodyFields.push(f);
				}
			}
			if (ctorParts.length > 0) {
				header += "(" + ctorParts.join(", ") + ")";
			}
		}
		var supers:Array<String> = [];
		var superArgs:Null<Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>> = null;
		var filteredCtorBody:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>> = null;
		if (s.superType != null && s.ctor != null && s.ctor.body != null) {
			var kept:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
			for (st in s.ctor.body) {
				if (superArgs == null) {
					var matched:Null<Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>> = switch (st) {
						case SExpr(e, _):
							switch (e.kind) {
								case ECall(TCTFreeFunc("super", _), args): args;
								case ECall(TCTClosure(callee), args):
									switch (callee.kind) {
										case EIdent("super"): args;
										case _: null;
									}
								case _: null;
							}
						case _: null;
					};
					if (matched != null) {
						superArgs = matched;
						continue;
					}
				}
				kept.push(st);
			}
			filteredCtorBody = kept;
		}
		if (s.superType != null) {
			var superStr = KotlinPrinterType.printType(s.superType);
			if (superArgs != null) {
				var saParts:Array<String> = [];
				for (sa in superArgs) {
					saParts.push(KotlinPrinterExpr.printExprRoot(sa));
				}
				superStr += "(" + saParts.join(", ") + ")";
			}
			supers.push(superStr);
		}
		for (iface in s.interfaces) {
			supers.push(KotlinPrinterType.printType(iface));
		}
		if (supers.length > 0) {
			header += " : " + supers.join(", ");
		}
		var whereStr = printWhereClause(s.typeParams);
		if (whereStr.length > 0) {
			header += " " + whereStr;
		}
		var effectiveCtorBody = filteredCtorBody != null ? filteredCtorBody : (s.ctor != null ? s.ctor.body : null);
		var hasCtorBody = effectiveCtorBody != null && effectiveCtorBody.length > 0;
		var hasBody = overrideOrdinal != null || bodyFields.length > 0 || hasCtorBody || s.methods.length > 0 || s.statics.length > 0 || s.staticMethods.length > 0;
		if (!hasBody) {
			w.writeln(header);
			return;
		}
		w.writeln(header + " {");
		if (overrideOrdinal != null) {
			w.withIndent(function() {
				w.writeln("override val ordinal: Int get() = " + Std.string(overrideOrdinal));
			});
		}
		var renameCauseField = false;
		if (s.superType != null) {
			var stName = KotlinPrinterType.printType(s.superType);
			if (stName == "RuntimeException" || stName == "Exception" || stName == "Throwable") {
				for (bf in bodyFields) {
					if (bf.name == "cause" && !bf.isStatic) {
						var bTy = KotlinPrinterType.printType(bf.ty);
						if (bTy != "Throwable" && bTy != "Throwable?") {
							renameCauseField = true;
						}
					}
				}
			}
		}
		w.withIndent(function() {
			for (f in bodyFields) {
				if (renameCauseField && f.name == "cause" && !f.isStatic) {
					f = {
						name: "cause_",
						ty: f.ty,
						visibility: f.visibility,
						mutability: f.mutability,
						isStatic: f.isStatic,
						init: f.init,
						span: f.span
					};
				}
				var fTyStr = KotlinPrinterType.printType(f.ty);
				var isPrimOrNull = fTyStr == "Int" || fTyStr == "Long" || fTyStr == "Short" || fTyStr == "Byte" || fTyStr == "Double" || fTyStr == "Float" || fTyStr == "Boolean" || fTyStr == "Char" || fTyStr == "Unit" || (fTyStr.length > 0 && fTyStr.charCodeAt(fTyStr.length - 1) == 63);
				if (f.init == null && !f.isStatic && f.mutability == TMVar && !isPrimOrNull && extractGetterFacadeName(f) == null && !isFieldAssignedInStmts(effectiveCtorBody, f.name)) {
					var vis = printVisibility(f.visibility);
					var prefix = vis.length > 0 ? vis + " " : "";
					w.writeln(prefix + "lateinit var " + f.name + ": " + fTyStr);
				} else {
					printField(w, f, false);
				}
			}
			if (hasCtorBody && effectiveCtorBody != null) {
				var initStmts = effectiveCtorBody;
				if (renameCauseField) {
					var rewritten:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
					for (ist in effectiveCtorBody) {
						switch (ist) {
							case SAssign(lhs, op, rhs, sp):
								switch (lhs.kind) {
									case EField(recv, "cause"):
										rewritten.push(SAssign(CoreAst.mkExpr(EField(recv, "cause_"), lhs.ty, lhs.span), op, rhs, sp));
									case _:
										rewritten.push(ist);
								}
							case _:
								rewritten.push(ist);
						}
					}
					initStmts = rewritten;
				}
				w.writeln("init {");
				w.withIndent(function() {
					KotlinPrinterStmt.printStmts(w, initStmts);
				});
				w.writeln("}");
			}
			for (m in s.methods) {
				if (methodClashesWithField(m, bodyFields)) {
					w.writeln("@JvmName(\"boring_" + m.name + "\")");
				}
				printFunc(w, m, false);
			}
			if (!isDataClass && s.superType == null && s.ctor != null && s.ctor.params.length > 0 && s.ctor.params.length == bodyFields.length && s.typeParams.length == 0) {
				var hasCopyMethod = false;
				for (m in s.methods) {
					if (m.name == "copy") {
						hasCopyMethod = true;
						break;
					}
				}
				var allImmutableMatched = !hasCopyMethod;
				if (allImmutableMatched) {
					for (p in s.ctor.params) {
						var found:Null<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = null;
						for (bf in bodyFields) {
							if (bf.name == p.name && !bf.isStatic && !isComputedGetterField(bf) && bf.mutability != TMVar) {
								found = bf;
								break;
							}
						}
						if (found == null) {
							allImmutableMatched = false;
							break;
						}
					}
				}
				if (allImmutableMatched) {
					var copyParams:Array<String> = [];
					var copyArgs:Array<String> = [];
					for (p in s.ctor.params) {
						var pTy = KotlinPrinterType.printType(p.ty);
						copyParams.push(p.name + ": " + pTy + " = this." + p.name);
						copyArgs.push(p.name);
					}
					var copyVis:TVisibility = s.ctor.visibility;
					for (p in s.ctor.params) {
						for (bf in bodyFields) {
							if (bf.name == p.name && bf.visibility != TVPublic && copyVis == TVPublic) {
								copyVis = bf.visibility;
							}
						}
					}
					var copyPrefix = (copyVis == TVPublic || s.visibility != TVPublic) ? "" : printVisibility(copyVis) + " ";
					w.writeln(copyPrefix + "fun copy(" + copyParams.join(", ") + "): " + s.name + " = " + s.name + "(" + copyArgs.join(", ") + ")");
				}
			}
			if (s.statics.length > 0 || s.staticMethods.length > 0) {
				printCompanionObject(w, s.statics, s.staticMethods);
			}
		});
		w.writeln("}");
	}

	static function printInterfaceDecl(w:SourceWriter, i:TInterfaceDecl<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Void {
		var vis = i.visibility == TVPrivate ? "internal" : printVisibility(i.visibility);
		var prefix = vis.length > 0 ? vis + " " : "";
		var header = prefix + "interface " + i.name + printTypeParamsHeader(i.typeParams);
		if (i.superInterfaces.length > 0) {
			var supers:Array<String> = [];
			for (si in i.superInterfaces) {
				supers.push(KotlinPrinterType.printType(si));
			}
			header += " : " + supers.join(", ");
		}
		var whereStr = printWhereClause(i.typeParams);
		if (whereStr.length > 0) {
			header += " " + whereStr;
		}
		if (i.fields.length == 0 && i.methods.length == 0) {
			w.writeln(header);
			return;
		}
		w.writeln(header + " {");
		w.withIndent(function() {
			for (f in i.fields) {
				var kw = f.isReadOnly ? "val" : "var";
				w.writeln(kw + " " + f.name + ": " + KotlinPrinterType.printType(f.ty));
			}
			for (m in i.methods) {
				printFunc(w, m, false, true);
			}
		});
		w.writeln("}");
	}

	static function printEnumDecl(w:SourceWriter, e:TEnumDecl<KotlinTyExt>):Void {
		var vis = e.visibility == TVPrivate ? "internal" : printVisibility(e.visibility);
		var prefix = vis.length > 0 ? vis + " " : "";
		if (e.isSealed) {
			var hasZeroArg = false;
			for (v in e.variants) {
				if (v.fields.length == 0) {
					hasZeroArg = true;
					break;
				}
			}
			var useCovariantOut = e.typeParams.length > 0 && (
				(e.name == "Option" && e.typeParams.length == 1 && e.typeParams[0].bounds.length == 0)
				|| hasZeroArg
			);
			var outFlags:Array<Bool> = [];
			var anyOut = false;
			if (useCovariantOut) {
				for (p in e.typeParams) {
					var isCov = isTypeParamCovariantInEnum(p.name, e.variants);
					outFlags.push(isCov);
					if (isCov) {
						anyOut = true;
					}
				}
			}
			var tpHeader = if (anyOut) {
				var parts:Array<String> = [];
				var pi = 0;
				while (pi < e.typeParams.length) {
					var p = e.typeParams[pi];
					var outPrefix = outFlags[pi] ? "out " : "";
					if (p.bounds.length == 1) {
						parts.push(outPrefix + p.name + " : " + KotlinPrinterType.printType(p.bounds[0]));
					} else {
						parts.push(outPrefix + p.name);
					}
					pi = pi + 1;
				}
				"<" + parts.join(", ") + ">";
			} else {
				printTypeParamsHeader(e.typeParams);
			};
			var header = prefix + "sealed class " + e.name + tpHeader;
			var whereStr = printWhereClause(e.typeParams);
			if (whereStr.length > 0) {
				header += " " + whereStr;
			}
			w.writeln(header + " {");
			w.withIndent(function() {
				var variantTpHeader = printTypeParamsHeader(e.typeParams);
				var variantWhere = printWhereClause(e.typeParams);
				var variantTpUse = printTypeParamsUse(e.typeParams);
				for (v in e.variants) {
					if (v.fields.length == 0) {
						w.writeln("data object " + v.name + " : " + e.name + (e.typeParams.length > 0 ? "<" + repeatNothing(e.typeParams.length) + ">" : "") + "()");
					} else {
						var fParts:Array<String> = [];
						for (f in v.fields) {
							fParts.push("val " + f.name + ": " + KotlinPrinterType.printType(f.ty));
						}
						var vLine = "data class " + v.name + variantTpHeader + "(" + fParts.join(", ") + ") : " + e.name + variantTpUse + "()";
						if (variantWhere.length > 0) {
							vLine += " " + variantWhere;
						}
						w.writeln(vLine);
					}
				}
			});
			w.writeln("}");
		} else {
			w.writeln(prefix + "enum class " + e.name + " {");
			w.withIndent(function() {
				var i = 0;
				while (i < e.variants.length) {
					var v = e.variants[i];
					var suffix = i + 1 < e.variants.length ? "," : "";
					w.writeln(v.name + suffix);
					i++;
				}
			});
			w.writeln("}");
		}
	}

	static function repeatNothing(count:Int):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < count) {
			parts.push("Nothing");
			i++;
		}
		return parts.join(", ");
	}

	static function isTypeParamCovariantInEnum(paramName:String, variants:Array<TEnumVariant<KotlinTyExt>>):Bool {
		for (v in variants) {
			for (f in v.fields) {
				if (!isTypeParamValidInPosition(paramName, f.ty, 1)) {
					return false;
				}
			}
		}
		return true;
	}

	static function isTypeParamValidInPosition(paramName:String, ty:TType<KotlinTyExt>, pos:Int):Bool {
		if (ty == null) {
			return true;
		}
		return switch (ty) {
			case TTyParam(name):
				name != paramName || pos == 1;
			case TTyScalar(_), TTyFloat(_, _):
				true;
			case TTyNullable(inner):
				isTypeParamValidInPosition(paramName, inner, pos);
			case TTyArray(elem, isReadOnly):
				isTypeParamValidInPosition(paramName, elem, isReadOnly ? pos : 0);
			case TTyTuple(elems):
				var ok = true;
				for (el in elems) {
					if (!isTypeParamValidInPosition(paramName, el, pos)) {
						ok = false;
						break;
					}
				}
				ok;
			case TTyResult(okTy, errTy):
				isTypeParamValidInPosition(paramName, okTy, pos) && isTypeParamValidInPosition(paramName, errTy, pos);
			case TTyFn(params, ret):
				var ok = true;
				for (p in params) {
					if (!isTypeParamValidInPosition(paramName, p.ty, -pos)) {
						ok = false;
						break;
					}
				}
				ok && isTypeParamValidInPosition(paramName, ret, pos);
			case TTyNamed(_, localName, typeArgs):
				if (typeArgs.length == 0) {
					true;
				} else if (localName == "Map" && typeArgs.length == 2) {
					isTypeParamValidInPosition(paramName, typeArgs[0], 0)
						&& isTypeParamValidInPosition(paramName, typeArgs[1], pos);
				} else {
					var argPos = switch (localName) {
						case "List", "Set", "Collection", "Iterable", "Sequence", "Iterator",
							"Pair", "Triple", "Option", "Result", "BoringResult", "Map.Entry":
							pos;
						case _:
							0;
					};
					var ok = true;
					for (a in typeArgs) {
						if (!isTypeParamValidInPosition(paramName, a, argPos)) {
							ok = false;
							break;
						}
					}
					ok;
				}
			case TTyExt(_):
				!typeTextMentionsIdent(KotlinPrinterType.printType(ty), paramName);
		};
	}

	static function typeTextMentionsIdent(text:String, ident:String):Bool {
		var isWord = function(ch:Int):Bool {
			return (ch >= 48 && ch <= 57) || (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || ch == 95;
		};
		var idx = text.indexOf(ident);
		while (idx >= 0) {
			var leftOk = idx == 0 || !isWord(text.charCodeAt(idx - 1));
			var end = idx + ident.length;
			var rightOk = end >= text.length || !isWord(text.charCodeAt(end));
			if (leftOk && rightOk) {
				return true;
			}
			idx = text.indexOf(ident, idx + 1);
		}
		return false;
	}

	static function repeatStar(count:Int):String {
		var parts:Array<String> = [];
		var i = 0;
		while (i < count) {
			parts.push("*");
			i++;
		}
		return parts.join(", ");
	}

	static function printTypeParamsUse(params:Array<TTypeParam<KotlinTyExt>>):String {
		if (params.length == 0) {
			return "";
		}
		var names:Array<String> = [];
		for (p in params) {
			names.push(p.name);
		}
		return "<" + names.join(", ") + ">";
	}

	static function isComputedGetterField(field:TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return extractGetterFacadeName(field) != null;
	}

	static function extractGetterFacadeName(field:TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Null<{name:String, isOverride:Bool}> {
		if (field.init == null) {
			return null;
		}
		return switch (field.init.kind) {
			case EExt(KELabeledCall(null, "__kotlin_getter__", args)) if (args.length == 1):
				switch (args[0].value.kind) {
					case EIdent(getterName): {name: getterName, isOverride: false};
					case _: null;
				}
			case EExt(KELabeledCall(null, "__kotlin_override_getter__", args)) if (args.length == 1):
				switch (args[0].value.kind) {
					case EIdent(getterName): {name: getterName, isOverride: true};
					case _: null;
				}
			case _: null;
		};
	}

	static function isKotlinConstType(ty:TType<KotlinTyExt>):Bool {
		var s = KotlinPrinterType.printType(ty);
		return s == "Int" || s == "Long" || s == "Short" || s == "Byte"
			|| s == "UInt" || s == "ULong" || s == "UShort" || s == "UByte"
			|| s == "Double" || s == "Float" || s == "Boolean" || s == "Char" || s == "String";
	}

	static function isKotlinConstInit(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):Bool {
		return switch (e.kind) {
			case ELit(TLNull): false;
			case ELit(_): true;
			case EUnary(TUNeg | TUPlus, inner):
				switch (inner.kind) {
					case ELit(TLInt(_, _, _) | TLFloat(_, _)): true;
					case _: false;
				}
			case _: false;
		};
	}

	static function printFieldInit(tyStr:String, init:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):String {
		if (tyStr == "Double" || tyStr == "Double?") {
			switch (init.kind) {
				case ELit(TLInt(raw, _, _)): return raw + ".0";
				case EUnary(TUNeg, inner):
					switch (inner.kind) {
						case ELit(TLInt(raw, _, _)): return "-" + raw + ".0";
						case _:
					}
				case _:
			}
		} else if (tyStr == "Float" || tyStr == "Float?") {
			switch (init.kind) {
				case ELit(TLInt(raw, _, _)): return raw + ".0f";
				case EUnary(TUNeg, inner):
					switch (inner.kind) {
						case ELit(TLInt(raw, _, _)): return "-" + raw + ".0f";
						case _:
					}
				case _:
			}
		} else if (tyStr == "UByte" || tyStr == "UByte?" || tyStr == "UShort" || tyStr == "UShort?" || tyStr == "UInt" || tyStr == "UInt?") {
			switch (init.kind) {
				case ELit(TLInt(raw, _, _)): return raw + "u";
				case EUnary(TUNeg, inner):
					switch (inner.kind) {
						case ELit(TLInt(raw, _, _)): return "(-" + raw + ").toUInt()";
						case ECall(TCTMethod({kind: ELit(TLInt(raw, _, _))}, "toUInt"), []): return "(-" + raw + ").toUInt()";
						case _:
					}
				case ECall(TCTMethod({kind: EUnary(TUNeg, {kind: ELit(TLInt(raw, _, _))})}, "toUInt"), []):
					return "(-" + raw + ").toUInt()";
				case _:
			}
		}
		if (StringTools.startsWith(tyStr, "List<")) {
			switch (init.kind) {
				case EArrayLit(_):
					var roTy = switch (init.ty) {
						case TTyArray(et, _): TTyArray(et, true);
						case other: other;
					};
					return KotlinPrinterExpr.printExprRoot({ kind: init.kind, ty: roTy, span: init.span });
				case _:
			}
		}
		return KotlinPrinterExpr.printExprRoot(init);
	}

	static inline var LARGE_ARRAY_CHUNK_SIZE:Int = 512;
	static inline var LARGE_ARRAY_CHUNK_MAX_CHARS:Int = 16000;
	static inline var LARGE_STRING_CHUNK_THRESHOLD:Int = 16000;
	static inline var LARGE_STRING_CHUNK_SIZE:Int = 8000;

	static function sanitizeHelperSuffix(name:String):String {
		var buf = new StringBuf();
		var i = 0;
		var len = name.length;
		while (i < len) {
			var c = name.charCodeAt(i);
			if ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95) {
				buf.addChar(c);
			}
			i++;
		}
		var out = buf.toString();
		return out.length > 0 ? out : "field";
	}

	static function formatChunkArrayElem(
		el:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		elemTy:String
	):String {
		var raw = KotlinPrinterExpr.printExprRoot(el);
		if (elemTy == "Double" || elemTy == "Float") {
			var suffix = elemTy == "Double" ? ".0" : ".0f";
			return switch (el.kind) {
				case ELit(TLInt(intRaw, _, _)): intRaw + suffix;
				case EUnary(TUNeg, inner):
					switch (inner.kind) {
						case ELit(TLInt(intRaw, _, _)): "-" + intRaw + suffix;
						case _: raw;
					}
				case _: raw;
			};
		}
		return raw;
	}

	static function isTargetRawIntArrayRef(
		expr:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		owner:String,
		fieldName:String
	):Bool {
		return switch (expr.kind) {
			case EIdent(n): n == fieldName;
			case EQualifiedIdent(o, n): o == owner && n == fieldName;
			case EField(recv, n) if (n == fieldName):
				switch (recv.kind) {
					case EIdent(o): o == owner;
					case _: false;
				}
			case _: false;
		};
	}

	static function exprOnlyReadsRawIntArray(
		e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		owner:String,
		fieldName:String
	):Bool {
		if (isTargetRawIntArrayRef(e, owner, fieldName)) {
			return false;
		}
		return switch (e.kind) {
			case EIndex(recv, index) if (isTargetRawIntArrayRef(recv, owner, fieldName)):
				exprOnlyReadsRawIntArray(index, owner, fieldName);
			case EField(recv, fname) if ((fname == "size" || fname == "length") && isTargetRawIntArrayRef(recv, owner, fieldName)):
				true;
			case ELit(_) | EIdent(_):
				true;
			case EBinary(_, left, right):
				exprOnlyReadsRawIntArray(left, owner, fieldName) && exprOnlyReadsRawIntArray(right, owner, fieldName);
			case EUnary(_, operand):
				exprOnlyReadsRawIntArray(operand, owner, fieldName);
			case EField(recv, _):
				exprOnlyReadsRawIntArray(recv, owner, fieldName);
			case EIndex(recv, index):
				exprOnlyReadsRawIntArray(recv, owner, fieldName) && exprOnlyReadsRawIntArray(index, owner, fieldName);
			case ECast(inner, _, _):
				exprOnlyReadsRawIntArray(inner, owner, fieldName);
			case ECond(cond, thenExpr, elseExpr):
				exprOnlyReadsRawIntArray(cond, owner, fieldName) && exprOnlyReadsRawIntArray(thenExpr, owner, fieldName) && exprOnlyReadsRawIntArray(elseExpr, owner, fieldName);
			case ECall(target, args):
				var ok = switch (target) {
					case TCTMethod(recv, _): exprOnlyReadsRawIntArray(recv, owner, fieldName);
					case TCTClosure(callee): exprOnlyReadsRawIntArray(callee, owner, fieldName);
					case _: true;
				};
				if (ok) {
					for (a in args) {
						if (!exprOnlyReadsRawIntArray(a, owner, fieldName)) {
							ok = false;
							break;
						}
					}
				}
				ok;
			case EArrayLit(elems) | ETupleLit(elems):
				var ok = true;
				for (el in elems) {
					if (!exprOnlyReadsRawIntArray(el, owner, fieldName)) {
						ok = false;
						break;
					}
				}
				ok;
			case EBlockExpr(stmts, tail):
				stmtsOnlyReadRawIntArray(stmts, owner, fieldName) && (tail == null || exprOnlyReadsRawIntArray(tail, owner, fieldName));
			case ERecordLit(_, fields):
				var ok = true;
				for (rf in fields) {
					if (!exprOnlyReadsRawIntArray(rf.value, owner, fieldName)) {
						ok = false;
						break;
					}
				}
				ok;
			case EExt(ext):
				switch (ext) {
					case KEArrayGet(recv, index) if (isTargetRawIntArrayRef(recv, owner, fieldName)):
						exprOnlyReadsRawIntArray(index, owner, fieldName);
					case KEArrayGet(recv, index):
						exprOnlyReadsRawIntArray(recv, owner, fieldName) && exprOnlyReadsRawIntArray(index, owner, fieldName);
					case KENotNull(inner):
						exprOnlyReadsRawIntArray(inner, owner, fieldName);
					case KEElvis(left, right):
						exprOnlyReadsRawIntArray(left, owner, fieldName) && exprOnlyReadsRawIntArray(right, owner, fieldName);
					case _:
						false;
				};
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(be): exprOnlyReadsRawIntArray(be, owner, fieldName);
					case TLBBlock(bs): stmtsOnlyReadRawIntArray(bs, owner, fieldName);
				};
			case _:
				false;
		};
	}

	static function stmtsOnlyReadRawIntArray(
		stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		owner:String,
		fieldName:String
	):Bool {
		for (st in stmts) {
			var ok = switch (st) {
				case SLocal(name, _, _, init, _):
					name != fieldName && (init == null || exprOnlyReadsRawIntArray(init, owner, fieldName));
				case SExpr(e, _):
					exprOnlyReadsRawIntArray(e, owner, fieldName);
				case SReturn(e, _):
					e == null || exprOnlyReadsRawIntArray(e, owner, fieldName);
				case SThrow(e, _):
					exprOnlyReadsRawIntArray(e, owner, fieldName);
				case SAssign(target, _, value, _):
					var targetOk = switch (target.kind) {
						case EIndex(recv, idx) if (isTargetRawIntArrayRef(recv, owner, fieldName)):
							false;
						case _:
							exprOnlyReadsRawIntArray(target, owner, fieldName);
					};
					targetOk && exprOnlyReadsRawIntArray(value, owner, fieldName);
				case SIf(cond, thenBody, elseBody, _):
					exprOnlyReadsRawIntArray(cond, owner, fieldName)
					&& stmtsOnlyReadRawIntArray(thenBody, owner, fieldName)
					&& (elseBody == null || stmtsOnlyReadRawIntArray(elseBody, owner, fieldName));
				case SWhile(cond, body, _):
					exprOnlyReadsRawIntArray(cond, owner, fieldName) && stmtsOnlyReadRawIntArray(body, owner, fieldName);
				case SForRange(iterName, start, end, _, body, _):
					iterName != fieldName
					&& exprOnlyReadsRawIntArray(start, owner, fieldName)
					&& exprOnlyReadsRawIntArray(end, owner, fieldName)
					&& stmtsOnlyReadRawIntArray(body, owner, fieldName);
				case SForIter(iterName, iter, body, _):
					iterName != fieldName
					&& exprOnlyReadsRawIntArray(iter, owner, fieldName)
					&& stmtsOnlyReadRawIntArray(body, owner, fieldName);
				case SBlock(body, _):
					stmtsOnlyReadRawIntArray(body, owner, fieldName);
				case SSwitch(subj, arms, defaultArm, _):
					var okSw = exprOnlyReadsRawIntArray(subj, owner, fieldName);
					if (okSw) {
						for (arm in arms) {
							if ((arm.guard != null && !exprOnlyReadsRawIntArray(arm.guard, owner, fieldName)) || !stmtsOnlyReadRawIntArray(arm.body, owner, fieldName)) {
								okSw = false;
								break;
							}
						}
					}
					okSw && (defaultArm == null || stmtsOnlyReadRawIntArray(defaultArm, owner, fieldName));
				case SBreak(_) | SContinue(_):
					true;
				case _:
					false;
			};
			if (!ok) {
				return false;
			}
		}
		return true;
	}

	static function isRawIntArrayFieldSafe(
		owner:String,
		field:TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		otherFields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):Bool {
		if (field.mutability == TMVar || field.init == null) {
			return false;
		}
		var elems = switch (field.init.kind) {
			case EArrayLit(es): es;
			case _: null;
		};
		if (elems == null || elems.length == 0) {
			return false;
		}
		var elemTy:Null<String> = switch (field.init.ty) {
			case TTyArray(et, _): KotlinPrinterType.printType(et);
			case _:
				switch (field.ty) {
					case TTyArray(et, _): KotlinPrinterType.printType(et);
					case _: null;
				};
		};
		if (elemTy != "Int") {
			return false;
		}
		for (of in otherFields) {
			if (of.name != field.name && of.init != null && !exprOnlyReadsRawIntArray(of.init, owner, field.name)) {
				return false;
			}
		}
		for (m in methods) {
			for (p in m.params) {
				if (p.name == field.name) {
					return false;
				}
			}
			if (m.body != null && !stmtsOnlyReadRawIntArray(m.body, owner, field.name)) {
				return false;
			}
		}
		return true;
	}

	static function tryPrintChunkedArrayField(
		w:SourceWriter,
		mods:Array<String>,
		field:TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		tyStr:String,
		?rawIntArrayFields:Map<String, Bool>
	):Bool {
		if (field.init == null) {
			return false;
		}
		var elems = switch (field.init.kind) {
			case EArrayLit(es): es;
			case _: null;
		};
		if (elems == null || elems.length == 0) {
			return false;
		}
		var elemInfo:Null<{elemTy:String, isReadOnly:Bool}> = switch (field.init.ty) {
			case TTyArray(et, ro): {elemTy: KotlinPrinterType.printType(et), isReadOnly: ro};
			case _:
				switch (field.ty) {
					case TTyArray(et, ro): {elemTy: KotlinPrinterType.printType(et), isReadOnly: ro};
					case _: null;
				};
		};
		if (elemInfo == null) {
			return false;
		}
		var safeName = sanitizeHelperSuffix(field.name);
		var initFn = "__init_" + safeName;
		var elemTy = elemInfo.elemTy;
		var retTy = (elemInfo.isReadOnly ? "List<" : "MutableList<") + elemTy + ">";

		var chunks:Array<Array<String>> = [];
		var current:Array<String> = [];
		var currentChars = 0;
		for (el in elems) {
			var printed = formatChunkArrayElem(el, elemTy);
			if (current.length > 0 && (current.length >= LARGE_ARRAY_CHUNK_SIZE || currentChars + printed.length + 2 > LARGE_ARRAY_CHUNK_MAX_CHARS)) {
				chunks.push(current);
				current = [];
				currentChars = 0;
			}
			current.push(printed);
			currentChars += printed.length + 2;
		}
		if (current.length > 0) {
			chunks.push(current);
		}

		var useRawIntArray = elemTy == "Int" && field.mutability != TMVar && rawIntArrayFields != null && rawIntArrayFields.exists(field.name);
		if (elems.length <= LARGE_ARRAY_CHUNK_SIZE) {
			if (!useRawIntArray) {
				return false;
			}
			var rawField = "__raw_" + field.name;
			var formatted = [for (el in elems) formatChunkArrayElem(el, elemTy)];
			w.writeln("private val " + rawField + ": IntArray = intArrayOf(" + formatted.join(", ") + ")");
			var lazyExpr = elemInfo.isReadOnly ? rawField + ".asList()" : rawField + ".toMutableList()";
			w.writeln(mods.join(" ") + " " + field.name + ": " + tyStr + " by lazy { " + lazyExpr + " }");
			return true;
		}
		if (useRawIntArray) {
			var rawField = "__raw_" + field.name;
			var rawInitFn = "__init_raw_" + safeName;
			w.writeln("private val " + rawField + ": IntArray = " + rawInitFn + "()");
			var lazyExpr = elemInfo.isReadOnly ? rawField + ".asList()" : rawField + ".toMutableList()";
			w.writeln(mods.join(" ") + " " + field.name + ": " + tyStr + " by lazy { " + lazyExpr + " }");
			w.writeln("private fun " + rawInitFn + "(): IntArray {");
			w.withIndent(function() {
				w.writeln("val _out = IntArray(" + Std.string(elems.length) + ")");
				var ci = 0;
				while (ci < chunks.length) {
					w.writeln("__fill_raw_" + safeName + "_" + Std.string(ci) + "(_out)");
					ci++;
				}
				w.writeln("return _out");
			});
			w.writeln("}");
			var offset = 0;
			var ci = 0;
			while (ci < chunks.length) {
				var chunk = chunks[ci];
				w.writeln("private fun __fill_raw_" + safeName + "_" + Std.string(ci) + "(_out: IntArray) {");
				w.withIndent(function() {
					w.writeln("val _chunk = intArrayOf(" + chunk.join(", ") + ")");
					w.writeln("_chunk.copyInto(_out, " + Std.string(offset) + ")");
				});
				w.writeln("}");
				offset += chunk.length;
				ci++;
			}
			return true;
		}
		w.writeln(mods.join(" ") + " " + field.name + ": " + tyStr + " = " + initFn + "()");
		w.writeln("private fun " + initFn + "(): " + retTy + " {");
		w.withIndent(function() {
			w.writeln("val _out = ArrayList<" + elemTy + ">(" + Std.string(elems.length) + ")");
			var ci = 0;
			while (ci < chunks.length) {
				w.writeln("__fill_" + safeName + "_" + Std.string(ci) + "(_out)");
				ci++;
			}
			if (elemInfo.isReadOnly) {
				w.writeln("return _out.toList()");
			} else {
				w.writeln("return _out");
			}
		});
		w.writeln("}");
		var ci = 0;
		while (ci < chunks.length) {
			var chunk = chunks[ci];
			w.writeln("private fun __fill_" + safeName + "_" + Std.string(ci) + "(_out: MutableList<" + elemTy + ">) {");
			w.withIndent(function() {
				w.writeln("_out.addAll(listOf(" + chunk.join(", ") + "))");
			});
			w.writeln("}");
			ci++;
		}
		return true;
	}

	static function tryPrintChunkedStringField(
		w:SourceWriter,
		vis:String,
		field:TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		tyStr:String
	):Bool {
		if (field.init == null) {
			return false;
		}
		var strVal = switch (field.init.kind) {
			case ELit(TLString(s)): s;
			case _: null;
		};
		if (strVal == null || strVal.length <= LARGE_STRING_CHUNK_THRESHOLD) {
			return false;
		}
		var mods:Array<String> = [];
		if (vis.length > 0) {
			mods.push(vis);
		}
		mods.push(field.mutability == TMVar ? "var" : "val");
		var safeName = sanitizeHelperSuffix(field.name);
		var initFn = "__init_" + safeName;
		var len = strVal.length;
		w.writeln(mods.join(" ") + " " + field.name + ": " + tyStr + " = " + initFn + "()");
		w.writeln("private fun " + initFn + "(): String {");
		w.withIndent(function() {
			w.writeln("val _sb = StringBuilder(" + Std.string(len) + ")");
			var pos = 0;
			while (pos < len) {
				var end = pos + LARGE_STRING_CHUNK_SIZE;
				if (end > len) {
					end = len;
				} else if (end > pos + 1) {
					var lastCode = strVal.charCodeAt(end - 1);
					if (lastCode >= 0xD800 && lastCode <= 0xDBFF) {
						end--;
					}
				}
				var slice = strVal.substr(pos, end - pos);
				w.writeln("_sb.append(\"" + KotlinPrinterExpr.escapeString(slice) + "\")");
				pos = end;
			}
			w.writeln("return _sb.toString()");
		});
		w.writeln("}");
		return true;
	}

	static function isFieldAssignedInStmts(stmts:Null<Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>>, fieldName:String):Bool {
		if (stmts == null) return false;
		for (st in stmts) {
			switch (st) {
				case SAssign(lhs, _, _, _):
					switch (lhs.kind) {
						case EField({kind: EIdent("this")}, n) if (n == fieldName): return true;
						case EIdent(n) if (n == fieldName): return true;
						case _:
					}
				case SBlock(inner, _):
					if (isFieldAssignedInStmts(inner, fieldName)) return true;
				case SIf(_, t, e, _):
					if (isFieldAssignedInStmts(t, fieldName) && isFieldAssignedInStmts(e, fieldName)) return true;
				case SSwitch(_, arms, defArm, _):
					if (defArm != null && isFieldAssignedInStmts(defArm, fieldName)) {
						var allAssigned = true;
						for (a in arms) {
							if (!isFieldAssignedInStmts(a.body, fieldName)) {
								allAssigned = false;
								break;
							}
						}
						if (allAssigned) return true;
					}
				case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
					if ((isFieldAssignedInStmts(tryBody, fieldName) && isFieldAssignedInStmts(catchBody, fieldName))
						|| (finallyBody != null && isFieldAssignedInStmts(finallyBody, fieldName))) {
						return true;
					}
				case _:
			}
		}
		return false;
	}

	static function printField(w:SourceWriter, field:TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, allowConst:Bool, ?rawIntArrayFields:Map<String, Bool>):Void {
		var vis = printVisibility(field.visibility);
		var mods:Array<String> = [];
		if (vis.length > 0) {
			mods.push(vis);
		}
		var getterInfo = extractGetterFacadeName(field);
		if (getterInfo != null) {
			if (getterInfo.isOverride) {
				mods.push("override");
			}
			mods.push("val");
			w.writeln(mods.join(" ") + " " + field.name + ": " + KotlinPrinterType.printType(field.ty) + " get() = " + getterInfo.name + "()");
			return;
		}
		var kw = switch (field.mutability) {
			case TMVar: "var";
			case TMConst: (allowConst && isKotlinConstType(field.ty) && (field.init == null || isKotlinConstInit(field.init))) ? "const val" : "val";
			case TMLet | TMFinal: "val";
		};
		mods.push(kw);
		var tyStr = KotlinPrinterType.printType(field.ty);
		if (tryPrintChunkedArrayField(w, mods, field, tyStr, rawIntArrayFields)) {
			return;
		}
		if (tryPrintChunkedStringField(w, vis, field, tyStr)) {
			return;
		}
		var initPart = field.init != null ? " = " + printFieldInit(tyStr, field.init) : "";
		w.writeln(mods.join(" ") + " " + field.name + ": " + tyStr + initPart);
	}

	static function printFunc(w:SourceWriter, fn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>, forcePrivate:Bool, inInterface:Bool = false):Void {
		var vis = (inInterface) ? "" : (forcePrivate ? "private" : printVisibility(fn.visibility));
		var mods:Array<String> = [];
		if (vis.length > 0) {
			mods.push(vis);
		}
		if (fn.isOverride) {
			mods.push("override");
		}
		if (fn.isAsync) {
			mods.push("suspend");
		}
		mods.push("fun");
		var tpStr = printTypeParamsHeader(fn.typeParams);
		var header = mods.join(" ");
		if (tpStr.length > 0) {
			header += " " + tpStr;
		}
		header += " " + fn.name + "(" + formatParams(fn.params, !fn.isOverride) + "): " + KotlinPrinterType.printType(fn.retType);
		var whereStr = printWhereClause(fn.typeParams);
		if (whereStr.length > 0) {
			header += " " + whereStr;
		}
		var body = fn.body;
		if (body == null) {
			w.writeln(header);
			return;
		}
		if (fn.isOverride && fn.name == "compareTo" && body.length == 1) {
			switch (body[0]) {
				case SReturn(retExpr, _) if (retExpr != null):
					w.writeln(header + " = " + KotlinPrinterExpr.printExprRoot(retExpr));
					return;
				case _:
			}
		}
		var retTyStr = KotlinPrinterType.printType(fn.retType);
		w.writeln(header + " {");
		var prevRetTy = KotlinPrinterStmt.activeReturnType;
		KotlinPrinterStmt.activeReturnType = retTyStr;
		w.withIndent(function() {
			KotlinPrinterStmt.printStmts(w, body);
		});
		KotlinPrinterStmt.activeReturnType = prevRetTy;
		w.writeln("}");
	}

	static function isNullableTopLevelType(tyStr:String):Bool {
		if (tyStr.length == 0 || tyStr.charCodeAt(tyStr.length - 1) != 63) {
			return false;
		}
		var depth = 0;
		var i = 0;
		while (i < tyStr.length - 1) {
			var ch = tyStr.charCodeAt(i);
			if (ch == 40 || ch == 60) {
				depth = depth + 1;
			} else if (ch == 41 || ch == 62) {
				depth = depth - 1;
			} else if (depth == 0 && ch == 45 && i + 1 < tyStr.length && tyStr.charCodeAt(i + 1) == 62) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	static function defaultInitForNonNull(tyStr:String):String {
		return switch (tyStr) {
			case "Int": " = 0";
			case "Long": " = 0L";
			case "Double": " = 0.0";
			case "Float": " = 0.0f";
			case "Boolean": " = false";
			case "Char": " = '\\u0000'";
			case "String": " = \"\"";
			case _: "";
		};
	}

	static function formatDefaultExpr(expr:Null<IrExpr>, tyStr:String):Null<String> {
		if (expr == null) {
			return null;
		}
		var isNullable = tyStr.length > 0 && tyStr.charCodeAt(tyStr.length - 1) == 63;
		var baseTy = isNullable ? tyStr.substr(0, tyStr.length - 1) : tyStr;
		return switch (expr.kind) {
			case EConst(ICNull): "null";
			case EConst(ICBool(v)): v ? "true" : "false";
			case EConst(ICInt(v)):
				if (baseTy == "Double") {
					Std.string(v) + ".0";
				} else if (baseTy == "Float") {
					Std.string(v) + ".0f";
				} else if (baseTy == "Long") {
					Std.string(v) + "L";
				} else {
					Std.string(v);
				}
			case EConst(ICFloat(raw)):
				var s = raw;
				if (s.indexOf(".") < 0 && s.indexOf("e") < 0 && s.indexOf("E") < 0) {
					s += ".0";
				}
				baseTy == "Float" ? s + "f" : s;
			case EConst(ICString(s)):
				"\"" + KotlinPrinterExpr.escapeString(s) + "\"";
			case EField(target, fieldName, _):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var lastDot = fullName.lastIndexOf(".");
						var simpleName = lastDot >= 0 ? fullName.substr(lastDot + 1) : fullName;
						KotlinNameEscape.escape(simpleName) + "." + KotlinNameEscape.escape(fieldName);
					case _:
						null;
				}
			case EUnOp(UONeg, false, operand):
				var inner = formatDefaultExpr(operand, tyStr);
				inner != null ? "-" + inner : null;
			case _:
				null;
		};
	}

	static function formatParams(params:Array<TParam<KotlinTyExt>>, allowDefaults:Bool = true):String {
		var parts:Array<String> = [];
		for (p in params) {
			var tyStr = KotlinPrinterType.printType(p.ty);
			if (allowDefaults && p.defaultExpr != null) {
				var dStr = formatDefaultExpr(p.defaultExpr, tyStr);
				if (dStr != null) {
					var isNullable = tyStr.length > 0 && tyStr.charCodeAt(tyStr.length - 1) == 63;
					if (dStr == "null" && !isNullable) {
						parts.push(p.name + ": " + tyStr + "? = null");
					} else {
						parts.push(p.name + ": " + tyStr + " = " + dStr);
					}
					continue;
				}
			}
			if (p.isOptional && allowDefaults) {
				if (tyStr.length > 0 && tyStr.charCodeAt(tyStr.length - 1) == 63) {
					parts.push(p.name + ": " + tyStr + " = null");
				} else if (tyStr == "Int") {
					parts.push(p.name + ": Int = 0");
				} else if (tyStr == "Long") {
					parts.push(p.name + ": Long = 0L");
				} else if (tyStr == "Double") {
					parts.push(p.name + ": Double = 0.0");
				} else if (tyStr == "Float") {
					parts.push(p.name + ": Float = 0.0f");
				} else if (tyStr == "Boolean") {
					parts.push(p.name + ": Boolean = false");
				} else if (tyStr == "Char") {
					parts.push(p.name + ": Char = '\\u0000'");
				} else if (tyStr == "String") {
					parts.push(p.name + ": String = \"\"");
				} else {
					parts.push(p.name + ": " + tyStr + "? = null");
				}
			} else {
				parts.push(p.name + ": " + tyStr);
			}
		}
		return parts.join(", ");
	}

	static function methodClashesWithField(
		fn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>,
		fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):Bool {
		if (fn.isOverride) return false;
		var name = fn.name;
		var isGetter = StringTools.startsWith(name, "get") && name.length > 3 && fn.params.length == 0;
		var isSetter = StringTools.startsWith(name, "set") && name.length > 3 && fn.params.length == 1;
		if (!isGetter && !isSetter) return false;
		var rest = name.substr(3);
		var c0 = rest.charCodeAt(0);
		if (c0 == null || c0 < 65 || c0 > 90) return false;
		var propName = rest.charAt(0).toLowerCase() + rest.substr(1);
		for (f in fields) {
			if (f.name == propName && f.mutability != TMConst) {
				if (isGetter || f.mutability == TMVar) {
					return true;
				}
			}
		}
		return false;
	}

	static function printCompanionObject(
		w:SourceWriter,
		fields:Array<TField<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		methods:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):Void {
		w.writeln("companion object {");
		w.withIndent(function() {
			for (f in fields) {
				printField(w, f, f.mutability == TMConst);
			}
			for (m in methods) {
				if (methodClashesWithField(m, fields)) {
					w.writeln("@JvmName(\"boring_" + m.name + "\")");
				}
				printFunc(w, m, false);
			}
		});
		w.writeln("}");
	}

	static function printTestSuite(
		w:SourceWriter,
		name:String,
		helpers:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		staticHelpers:Array<TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>,
		cases:Array<TTestCase<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>
	):Void {
		w.writeln("class " + name + " {");
		w.withIndent(function() {
			if (staticHelpers.length > 0) {
				printCompanionObject(w, [], staticHelpers);
			}
			for (h in helpers) {
				printFunc(w, h, true);
			}
			for (c in cases) {
				w.writeln(activeTestAnnotation);
				w.writeln("fun " + c.name + "() {");
				w.withIndent(function() {
					if (c.returnsResult) {
						w.writeln("fun __testBody(): Any? = run {");
						var prevRetTy = KotlinPrinterStmt.activeReturnType;
						KotlinPrinterStmt.activeReturnType = "Any?";
						w.withIndent(function() {
							KotlinPrinterStmt.printStmts(w, c.body);
						});
						KotlinPrinterStmt.activeReturnType = prevRetTy;
						w.writeln("}");
						w.writeln("val __res = __testBody()");
						w.writeln("if (__res is BoringResult.Err<*>) {");
						w.withIndent(function() {
							w.writeln("throw RuntimeException(__res.error.toString())");
						});
						w.writeln("}");
					} else {
						KotlinPrinterStmt.printStmts(w, c.body);
					}
				});
				w.writeln("}");
			}
		});
		w.writeln("}");
	}

	static function printExtDecl(w:SourceWriter, ext:KotlinDeclExt):Void {
		switch (ext) {
			case KDDataClass(decl):
				printStructDecl(w, decl, true);
			case KDValueClass(name, typeParams, fieldName, underlying, companionMethods):
				w.writeln("@JvmInline");
				if (companionMethods.length == 0) {
					w.writeln("value class " + name + printTypeParamsHeader(typeParams) + "(val " + fieldName + ": " + KotlinPrinterType.printType(underlying) + ")");
				} else {
					w.writeln("value class " + name + printTypeParamsHeader(typeParams) + "(val " + fieldName + ": " + KotlinPrinterType.printType(underlying) + ") {");
					w.withIndent(function() {
						w.writeln("companion object {");
						w.withIndent(function() {
							for (m in companionMethods) {
								printFunc(w, m, false);
							}
						});
						w.writeln("}");
					});
					w.writeln("}");
				}
			case KDSealedInterface(name, typeParams, members):
				var tpHeader = (name == "Option" && typeParams.length == 1 && typeParams[0].bounds.length == 0)
					? "<out " + typeParams[0].name + ">"
					: printTypeParamsHeader(typeParams);
				var header = "sealed interface " + name + tpHeader;
				var whereStr = printWhereClause(typeParams);
				if (whereStr.length > 0) {
					header += " " + whereStr;
				}
				w.writeln(header + " {");
				w.withIndent(function() {
					var variantEntries:Array<{vName:String, typeParamCount:Int, index:Int, isObject:Bool}> = [];
					var vi = 0;
					for (m in members) {
						switch (m) {
							case DClass(s):
								var isObj = !s.isDataClass && s.fields.length == 0 && s.methods.length == 0 && s.ctor == null && s.statics.length == 0 && s.staticMethods.length == 0;
								variantEntries.push({vName: s.name, typeParamCount: s.typeParams.length, index: vi, isObject: isObj});
								vi = vi + 1;
							case _:
						}
					}
					var usePerVariantOrdinal = variantEntries.length >= 16;
					var variantOrdinalMap:Map<String, Int> = new Map();
					if (usePerVariantOrdinal) {
						for (ve in variantEntries) {
							variantOrdinalMap.set(ve.vName, ve.index);
						}
					}
					if (variantEntries.length > 0) {
						w.writeln("val ordinal: Int");
						if (!usePerVariantOrdinal) {
							w.withIndent(function() {
								w.writeln("get() = when (this) {");
								w.withIndent(function() {
									for (ve in variantEntries) {
										if (ve.isObject) {
											w.writeln(ve.vName + " -> " + Std.string(ve.index));
										} else {
											var tpStar = ve.typeParamCount > 0 ? "<" + repeatStar(ve.typeParamCount) + ">" : "";
											w.writeln("is " + ve.vName + tpStar + " -> " + Std.string(ve.index));
										}
									}
								});
								w.writeln("}");
							});
						}
					}
					for (m in members) {
						switch (m) {
							case DClass(s) if (!s.isDataClass && s.fields.length == 0 && s.methods.length == 0 && s.ctor == null && s.statics.length == 0 && s.staticMethods.length == 0):
								var supers:Array<String> = [];
								for (iface in s.interfaces) {
									var printed = switch (iface) {
										case TTyNamed(_, localName, typeArgs) if (typeParams.length > 0 && typeArgs.length > 0):
											var erasedArgs:Array<String> = [];
											for (ta in typeArgs) {
												switch (ta) {
													case TTyParam(pname):
														var isEnclosed = false;
														for (tp in typeParams) {
															if (tp.name == pname) {
																isEnclosed = true;
																break;
															}
														}
														erasedArgs.push(isEnclosed ? "Nothing" : KotlinPrinterType.printType(ta));
													case _:
														erasedArgs.push(KotlinPrinterType.printType(ta));
												}
											}
											localName + "<" + erasedArgs.join(", ") + ">";
										case _:
											KotlinPrinterType.printType(iface);
									};
									supers.push(printed);
								}
								var superStr = supers.length > 0 ? " : " + supers.join(", ") : "";
								if (usePerVariantOrdinal && variantOrdinalMap.exists(s.name)) {
									w.writeln("data object " + s.name + superStr + " { override val ordinal: Int get() = " + Std.string(variantOrdinalMap.get(s.name)) + " }");
								} else {
									w.writeln("data object " + s.name + superStr);
								}
							case DClass(s) if (usePerVariantOrdinal && variantOrdinalMap.exists(s.name)):
								printStructDecl(w, s, s.isDataClass, variantOrdinalMap.get(s.name));
							case _:
								printDecl(w, m);
						}
					}
				});
				w.writeln("}");
			case KDSealedClass(name, typeParams, members):
				var tpHeader = (name == "Option" && typeParams.length == 1 && typeParams[0].bounds.length == 0)
					? "<out " + typeParams[0].name + ">"
					: printTypeParamsHeader(typeParams);
				var header = "sealed class " + name + tpHeader;
				var whereStr = printWhereClause(typeParams);
				if (whereStr.length > 0) {
					header += " " + whereStr;
				}
				w.writeln(header + " {");
				w.withIndent(function() {
					for (m in members) {
						printDecl(w, m);
					}
				});
				w.writeln("}");
			case KDCompanionObject(fields, methods):
				printCompanionObject(w, fields, methods);
			case KDObjectDecl(name, fields, methods):
				var isImplObj = StringTools.endsWith(name, "_Impl_");
				var rawIntArrayFields:Map<String, Bool> = new Map();
				var hasRawIntArray = false;
				if (!isImplObj) {
					for (f in fields) {
						if (isRawIntArrayFieldSafe(name, f, fields, methods)) {
							rawIntArrayFields.set(f.name, true);
							hasRawIntArray = true;
						}
					}
				}
				w.writeln("object " + name + " {");
				w.withIndent(function() {
					for (f in fields) {
						if (isImplObj && f.init == null) {
							continue;
						}
						printField(w, f, f.mutability == TMConst, hasRawIntArray ? rawIntArrayFields : null);
					}
					var prevOwner = KotlinPrinterExpr.activeRawIntArrayOwner;
					var prevFields = KotlinPrinterExpr.activeRawIntArrayFields;
					if (hasRawIntArray) {
						KotlinPrinterExpr.activeRawIntArrayOwner = name;
						KotlinPrinterExpr.activeRawIntArrayFields = rawIntArrayFields;
					}
					for (m in methods) {
						if (!isImplObj && methodClashesWithField(m, fields)) {
							w.writeln("@JvmName(\"boring_" + m.name + "\")");
						}
						if (isImplObj) {
							printFunc(w, escapeImplThisInFunc(m), false);
						} else {
							printFunc(w, m, false);
						}
					}
					KotlinPrinterExpr.activeRawIntArrayOwner = prevOwner;
					KotlinPrinterExpr.activeRawIntArrayFields = prevFields;
				});
				w.writeln("}");
			case KDAnnotation(name, args, inner):
				var argStr = args.length > 0 ? "(" + args.join(", ") + ")" : "";
				w.writeln("@" + name + argStr);
				printDecl(w, inner);
			case KDPackageHeader(packName):
				w.writeln("package " + packName);
			case KDInternalAccessGrant(targetSymbol, inner):
				w.writeln("// internal access grant: " + targetSymbol);
				printDecl(w, widenToInternal(inner));
		}
	}

	static function escapeImplThisInFunc(fn:TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):TFunc<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var body = fn.body != null ? escapeImplThisInStmts(fn.body) : null;
		return {
			name: fn.name,
			visibility: fn.visibility,
			isStatic: fn.isStatic,
			isAsync: fn.isAsync,
			isOverride: fn.isOverride,
			typeParams: fn.typeParams,
			params: fn.params,
			retType: fn.retType,
			body: body,
			span: fn.span
		};
	}

	static function escapeImplThisInStmts(stmts:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>>):Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> {
		var out:Array<TStmt<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
		for (s in stmts) {
			out.push(switch (s) {
				case SLocal(n, ty, m, init, sp):
					SLocal(n, ty, m, init != null ? escapeImplThisInExpr(init) : null, sp);
				case SAssign(t, op, v, sp):
					SAssign(escapeImplThisInExpr(t), op, escapeImplThisInExpr(v), sp);
				case SReturn(v, sp):
					SReturn(v != null ? escapeImplThisInExpr(v) : null, sp);
				case SThrow(v, sp):
					SThrow(escapeImplThisInExpr(v), sp);
				case SExpr(e, sp):
					SExpr(escapeImplThisInExpr(e), sp);
				case SIf(c, th, el, sp):
					SIf(escapeImplThisInExpr(c), escapeImplThisInStmts(th), el != null ? escapeImplThisInStmts(el) : null, sp);
				case SWhile(c, b, sp):
					SWhile(escapeImplThisInExpr(c), escapeImplThisInStmts(b), sp);
				case SDoWhile(b, c, sp):
					SDoWhile(escapeImplThisInStmts(b), escapeImplThisInExpr(c), sp);
				case SForIter(n, it, b, sp):
					SForIter(n, escapeImplThisInExpr(it), escapeImplThisInStmts(b), sp);
				case SForRange(n, st2, en, inc, b, sp):
					SForRange(n, escapeImplThisInExpr(st2), escapeImplThisInExpr(en), inc, escapeImplThisInStmts(b), sp);
				case SSwitch(subj, arms, defArm, sp):
					var nArms = [for (a in arms) {
						pattern: a.pattern,
						guard: a.guard != null ? escapeImplThisInExpr(a.guard) : null,
						body: escapeImplThisInStmts(a.body)
					}];
					SSwitch(escapeImplThisInExpr(subj), nArms, defArm != null ? escapeImplThisInStmts(defArm) : null, sp);
				case STryCatch(tb, cv, ct, cb, fb, sp):
					STryCatch(escapeImplThisInStmts(tb), cv, ct, escapeImplThisInStmts(cb), fb != null ? escapeImplThisInStmts(fb) : null, sp);
				case SBlock(b, sp):
					SBlock(escapeImplThisInStmts(b), sp);
				case SExt(KSSmartCastGuard(ln, ty, body)):
					SExt(KSSmartCastGuard(ln, ty, escapeImplThisInStmts(body)));
				case SExt(KSDeclStorage(n, ty, init, ni, ead, nie)):
					SExt(KSDeclStorage(n, ty, init != null ? escapeImplThisInExpr(init) : null, ni, ead, nie));
				case _: s;
			});
		}
		return out;
	}

	static function escapeImplThisInExpr(e:TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>):TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		var nk = switch (e.kind) {
			case EIdent("this"): EIdent("`this`");
			case EField(r, f): EField(escapeImplThisInExpr(r), f);
			case EIndex(r, idx): EIndex(escapeImplThisInExpr(r), escapeImplThisInExpr(idx));
			case ECast(inner, ty, ck): ECast(escapeImplThisInExpr(inner), ty, ck);
			case EArrayLit(elems): EArrayLit([for (el in elems) escapeImplThisInExpr(el)]);
			case ETupleLit(elems): ETupleLit([for (el in elems) escapeImplThisInExpr(el)]);
			case ERecordLit(tn, fields): ERecordLit(tn, [for (f in fields) {name: f.name, value: escapeImplThisInExpr(f.value)}]);
			case ELambda(params, retTy, body):
				var nb = switch (body) {
					case TLBExpr(be): TLBExpr(escapeImplThisInExpr(be));
					case TLBBlock(bs): TLBBlock(escapeImplThisInStmts(bs));
				};
				ELambda(params, retTy, nb);
			case ECall(t, args):
				var nt = switch (t) {
					case TCTMethod(r, m): TCTMethod(escapeImplThisInExpr(r), m);
					case TCTClosure(c): TCTClosure(escapeImplThisInExpr(c));
					case _: t;
				};
				var na:Array<TExpr<KotlinStmtExt, KotlinExprExt, KotlinTyExt>> = [];
				for (a in args) na.push(escapeImplThisInExpr(a));
				ECall(nt, na);
			case EBinary(op, l, r): EBinary(op, escapeImplThisInExpr(l), escapeImplThisInExpr(r));
			case EUnary(op, opd): EUnary(op, escapeImplThisInExpr(opd));
			case ECond(c, t, f): ECond(escapeImplThisInExpr(c), escapeImplThisInExpr(t), escapeImplThisInExpr(f));
			case EBlockExpr(stmts, tail): EBlockExpr(escapeImplThisInStmts(stmts), tail != null ? escapeImplThisInExpr(tail) : null);
			case EExt(KESafeCall(r, m)): EExt(KESafeCall(escapeImplThisInExpr(r), m));
			case EExt(KEElvis(l, r)): EExt(KEElvis(escapeImplThisInExpr(l), escapeImplThisInExpr(r)));
			case EExt(KENotNull(inner)): EExt(KENotNull(escapeImplThisInExpr(inner)));
			case EExt(KEIsCheck(inner, ty, neg)): EExt(KEIsCheck(escapeImplThisInExpr(inner), ty, neg));
			case EExt(KEWhenExpr(subj, branches, elseExpr)):
				var nSubj = subj != null ? escapeImplThisInExpr(subj) : null;
				var nBranches = [for (br in branches) {
					var nc = switch (br.cond) {
						case KWCExpr(ex): KWCExpr(escapeImplThisInExpr(ex));
						case KWCIs(ty, neg): KWCIs(ty, neg);
						case KWCIn(rc, neg): KWCIn(escapeImplThisInExpr(rc), neg);
					};
					{cond: nc, value: escapeImplThisInExpr(br.value)};
				}];
				EExt(KEWhenExpr(nSubj, nBranches, elseExpr != null ? escapeImplThisInExpr(elseExpr) : null));
			case EExt(KELabeledCall(r, n, args)):
				EExt(KELabeledCall(
					r != null ? escapeImplThisInExpr(r) : null,
					n,
					[for (a in args) {label: a.label, value: escapeImplThisInExpr(a.value)}]
				));
			case EExt(KEArrayGet(r, idx)):
				EExt(KEArrayGet(escapeImplThisInExpr(r), escapeImplThisInExpr(idx)));
			case _: e.kind;
		};
		return {kind: nk, ty: e.ty, span: e.span};
	}

	static function widenToInternal(decl:TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt>):TDecl<KotlinDeclExt, KotlinStmtExt, KotlinExprExt, KotlinTyExt> {
		return switch (decl) {
			case DClass(s):
				DClass({
					fullName: s.fullName,
					name: s.name,
					visibility: TVInternal,
					isValueType: s.isValueType,
					isDataClass: s.isDataClass,
					isFinal: s.isFinal,
					typeParams: s.typeParams,
					superType: s.superType,
					interfaces: s.interfaces,
					ctor: s.ctor,
					fields: s.fields,
					methods: s.methods,
					statics: s.statics,
					staticMethods: s.staticMethods,
					span: s.span
				});
			case DInterface(i):
				DInterface({
					fullName: i.fullName,
					name: i.name,
					visibility: TVInternal,
					typeParams: i.typeParams,
					superInterfaces: i.superInterfaces,
					fields: i.fields,
					methods: i.methods,
					span: i.span
				});
			case DEnum(e):
				DEnum({
					fullName: e.fullName,
					name: e.name,
					visibility: TVInternal,
					typeParams: e.typeParams,
					variants: e.variants,
					isSealed: e.isSealed,
					isIndirect: e.isIndirect,
					span: e.span
				});
			case DFunc(fn):
				DFunc({
					name: fn.name,
					visibility: TVInternal,
					typeParams: fn.typeParams,
					params: fn.params,
					retType: fn.retType,
					body: fn.body,
					isStatic: fn.isStatic,
					isAsync: fn.isAsync,
					isOverride: fn.isOverride,
					span: fn.span
				});
			case DConst(f):
				DConst({
					name: f.name,
					ty: f.ty,
					visibility: TVInternal,
					mutability: f.mutability,
					isStatic: f.isStatic,
					init: f.init,
					span: f.span
				});
			case DTypeAlias(name, _, typeParams, target, span):
				DTypeAlias(name, TVInternal, typeParams, target, span);
			case DTestSuite(_, _, _, _, _) | DExt(_):
				decl;
		};
	}
}

package brbr.targets.dart.ast;

import bir.IrAst;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.dart.ast.DartExt;

class DartPrinterDecl {
	public static function printFile(
		file:TFile<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):String {
		var w = new SourceWriter();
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
		for (i in 0...file.decls.length) {
			if (i > 0) {
				w.newline();
			}
			printDecl(w, file.decls[i]);
		}
		return w.finish();
	}

	public static function printImport(w:SourceWriter, imp:TImport):Void {
		switch (imp.kind) {
			case TIKPartOf(relPath):
				w.writeln("part of '" + relPath + "';");
			case TIKPart(relPath):
				w.writeln("part '" + relPath + "';");
			case TIKPrefixed(alias):
				w.writeln("import '" + imp.canonicalPath + "' as " + alias + ";");
			case TIKWildcard(alias):
				w.writeln("import '" + imp.canonicalPath + "' as " + alias + ";");
			case TIKNamed(names):
				var showParts = formatImportNames(names);
				if (showParts.length > 0) {
					w.writeln("import '" + imp.canonicalPath + "' show " + showParts + ";");
				} else {
					w.writeln("import '" + imp.canonicalPath + "';");
				}
			case TIKTypeOnly(names):
				var showParts = formatImportNames(names);
				if (showParts.length > 0) {
					w.writeln("import '" + imp.canonicalPath + "' show " + showParts + ";");
				} else {
					w.writeln("import '" + imp.canonicalPath + "';");
				}
			case TIKModule:
				w.writeln("import '" + imp.canonicalPath + "';");
			case TIKRuntimeHelper(_) | TIKHostEdge(_):
				if (imp.canonicalPath.length > 0) {
					w.writeln("import '" + imp.canonicalPath + "';");
				}
		}
	}

	public static function printDecl(
		w:SourceWriter,
		decl:TDecl<DartDeclExt, DartStmtExt, DartExprExt, DartTyExt>
	):Void {
		switch (decl) {
			case DClass(structDecl):
				printStructDecl(w, structDecl, false);
			case DInterface(iface):
				printInterfaceDecl(w, iface);
			case DEnum(en):
				printEnumDecl(w, en);
			case DFunc(fn):
				printFunc(w, fn, false);
			case DConst(field):
				printField(w, field, true);
			case DTypeAlias(name, _, typeParams, target, _):
				w.writeln("typedef " + name + DartPrinterType.printTypeParams(typeParams) + " = " + DartPrinterType.printType(target) + ";");
			case DTestSuite(name, helpers, staticHelpers, cases, _):
				printTestSuite(w, name, helpers, staticHelpers, cases);
			case DExt(ext):
				printExtDecl(w, ext);
		}
	}

	static function printStructDecl(
		w:SourceWriter,
		decl:TStructDecl<DartStmtExt, DartExprExt, DartTyExt>,
		isSealedVariant:Bool
	):Void {
		var prefix = decl.isFinal && !isSealedVariant ? "final " : "";
		var header = prefix + "class " + decl.name + DartPrinterType.printTypeParams(decl.typeParams);
		if (decl.superType != null) {
			header = header + " extends " + DartPrinterType.printType(decl.superType);
		}
		var hasEq = false;
		var hasHash = false;
		for (m in decl.methods) {
			if (m.name == "==" || m.name == "operator ==") hasEq = true;
			if (m.name == "hashCode") hasHash = true;
		}
		var dataClassEqFields = new Array<String>();
		if (decl.isDataClass && !isSealedVariant) {
			for (f in decl.fields) {
				if (!f.isStatic) {
					dataClassEqFields.push(escapeFieldName(f.name));
				}
			}
		}
		var emitDataClassValueOps = decl.isDataClass && !isSealedVariant && dataClassEqFields.length > 0 && !hasEq && !hasHash;
		var ifaceParts = new Array<String>();
		for (iface in decl.interfaces) {
			ifaceParts.push(DartPrinterType.printType(iface));
		}
		if (emitDataClassValueOps) {
			ifaceParts.push("runtime.BoringComparable");
		}
		if (ifaceParts.length > 0) {
			header = header + " implements " + joinStrings(ifaceParts, ", ");
		}
		w.writeln(header + " {");
		w.indent();
		var getterFields = new Array<String>();
		var setterFields = new Array<String>();
		for (f in decl.fields) {
			if (!f.isStatic && f.init == null) {
				var getName = "get_" + f.name;
				var setName = "set_" + f.name;
				for (m in decl.methods) {
					if (m.name == getName && m.params.length == 0 && getterFields.indexOf(f.name) < 0) {
						getterFields.push(f.name);
					}
					if (m.name == setName && m.params.length == 1 && setterFields.indexOf(f.name) < 0) {
						setterFields.push(f.name);
					}
				}
			}
		}
		var lateFields = new Array<String>();
		if (decl.ctor != null) {
			var ctorUninit = new Array<String>();
			for (f in decl.fields) {
				if (!f.isStatic && f.init == null && getterFields.indexOf(f.name) < 0) {
					var isNullTy = switch (f.ty) {
						case TTyNullable(_): true;
						case _: false;
					};
					if (!isNullTy) {
						ctorUninit.push(f.name);
					}
				}
			}
			var boundFormals = collectInitFormals(decl.ctor, ctorUninit);
			for (uname in ctorUninit) {
				if (boundFormals.indexOf(uname) < 0) {
					lateFields.push(uname);
				}
			}
		}
		for (s in decl.statics) {
			var sIsLate = s.init == null && switch (s.ty) {
				case TTyNullable(_): false;
				case _: true;
			};
			printField(w, s, false, sIsLate);
		}
		for (f in decl.fields) {
			if (getterFields.indexOf(f.name) >= 0) {
				var tyStr = DartPrinterType.printType(f.ty);
				w.writeln(tyStr + " get " + f.name + " => get_" + f.name + "();");
				if (setterFields.indexOf(f.name) >= 0) {
					w.writeln("set " + f.name + "(" + tyStr + " value) => set_" + f.name + "(value);");
				}
			} else {
				printField(w, f, false, lateFields.indexOf(f.name) >= 0);
			}
		}
		if (decl.ctor != null) {
			printConstructor(w, decl.name, decl.ctor, decl.fields);
		} else {
			var uninitParams = new Array<String>();
			for (f in decl.fields) {
				if (!f.isStatic && f.init == null && getterFields.indexOf(f.name) < 0) {
					if (decl.isDataClass) {
						var isOpt = switch (f.ty) {
							case TTyNullable(_): true;
							case _: false;
						};
						uninitParams.push((isOpt ? "" : "required ") + "this." + escapeFieldName(f.name));
					} else {
						uninitParams.push("this." + escapeFieldName(f.name));
					}
				}
			}
			if (uninitParams.length > 0) {
				if (decl.isDataClass) {
					w.writeln(decl.name + "({" + joinStrings(uninitParams, ", ") + "});");
				} else {
					w.writeln(decl.name + "(" + joinStrings(uninitParams, ", ") + ");");
				}
			}
		}
		for (m in decl.methods) {
			printFunc(w, m, true);
		}
		for (sm in decl.staticMethods) {
			printFunc(w, sm, true);
		}
		var tpNames = "";
		if (decl.typeParams.length > 0) {
			var tpnParts = new Array<String>();
			for (tpItem in decl.typeParams) {
				tpnParts.push(tpItem.name);
			}
			tpNames = "<" + joinStrings(tpnParts, ", ") + ">";
		}
		if (isSealedVariant) {
			var hasToString = false;
			for (m in decl.methods) {
				if (m.name == "toString") {
					hasToString = true;
					break;
				}
			}
			if (!hasToString) {
				w.writeln("@override");
				if (decl.fields.length == 0) {
					w.writeln("String toString() => \"" + decl.name + "\";");
				} else {
					var tsParts = new Array<String>();
					for (f in decl.fields) {
						tsParts.push(f.name + "=${this." + f.name + "}");
					}
					w.writeln("String toString() => \"" + decl.name + "(" + joinStrings(tsParts, ", ") + ")\";");
				}
			}
		}
		if (isSealedVariant && decl.fields.length == 0) {
			w.writeln("@override");
			w.writeln("bool operator ==(Object other) => other is " + decl.name + tpNames + ";");
			w.writeln("@override");
			w.writeln("int get hashCode => runtimeType.hashCode;");
		} else if (isSealedVariant && decl.fields.length > 0 && !hasEq && !hasHash) {
			var eqChecks = new Array<String>();
			var hashParts = new Array<String>();
			hashParts.push("runtimeType");
			for (f in decl.fields) {
				if (!f.isStatic) {
					eqChecks.push("other." + f.name + " == " + f.name);
					hashParts.push(f.name);
				}
			}
			if (eqChecks.length > 0) {
				w.writeln("@override");
				w.writeln("bool operator ==(Object other) => identical(this, other) || (other is " + decl.name + tpNames + " && " + joinStrings(eqChecks, " && ") + ");");
				w.writeln("@override");
				if (hashParts.length <= 20) {
					w.writeln("int get hashCode => Object.hash(" + joinStrings(hashParts, ", ") + ");");
				} else {
					w.writeln("int get hashCode => Object.hashAll([" + joinStrings(hashParts, ", ") + "]);");
				}
			}
		} else if (emitDataClassValueOps) {
			var clsRef = decl.name + tpNames;
			w.writeln("@override");
			w.writeln("bool operator ==(Object other) {");
			w.indent();
			w.writeln("if (identical(this, other)) return true;");
			var checks = new Array<String>();
			for (fn in dataClassEqFields) {
				checks.push("runtime.boringValueEquals(this." + fn + ", other." + fn + ")");
			}
			w.writeln("return other is " + clsRef + " && " + joinStrings(checks, " && ") + ";");
			w.dedent();
			w.writeln("}");
			w.writeln("@override");
			var hashParts = new Array<String>();
			for (fn in dataClassEqFields) {
				hashParts.push("runtime.boringValueHash(this." + fn + ")");
			}
			if (hashParts.length == 1) {
				w.writeln("int get hashCode => " + hashParts[0] + ";");
			} else if (hashParts.length <= 20) {
				w.writeln("int get hashCode => Object.hash(" + joinStrings(hashParts, ", ") + ");");
			} else {
				w.writeln("int get hashCode => Object.hashAll([" + joinStrings(hashParts, ", ") + "]);");
			}
			w.writeln("@override");
			w.writeln("int boringCompareTo(Object? other) {");
			w.indent();
			w.writeln("if (identical(this, other)) return 0;");
			w.writeln("if (other is! " + clsRef + ") return runtimeType.toString().compareTo(other.runtimeType.toString());");
			for (i in 0...dataClassEqFields.length) {
				var fn = dataClassEqFields[i];
				var declKw = i == 0 ? "var " : "";
				w.writeln(declKw + "__cmp = runtime.boringValueCompare(this." + fn + ", other." + fn + ");");
				w.writeln("if (__cmp != 0) return __cmp;");
			}
			w.writeln("return 0;");
			w.dedent();
			w.writeln("}");
			var getterArms = new Array<String>();
			for (fn in dataClassEqFields) {
				getterArms.push("'" + fn + "' => " + fn);
			}
			w.writeln("@override");
			w.writeln("Object? boringGetField(String name) => switch (name) { " + joinStrings(getterArms, ", ") + ", _ => null };");
		}
		w.dedent();
		w.writeln("}");
	}

	static function printInterfaceDecl(
		w:SourceWriter,
		iface:TInterfaceDecl<DartStmtExt, DartExprExt, DartTyExt>
	):Void {
		var header = "abstract interface class " + iface.name + DartPrinterType.printTypeParams(iface.typeParams);
		if (iface.superInterfaces.length > 0) {
			var superParts = new Array<String>();
			for (sup in iface.superInterfaces) {
				superParts.push(DartPrinterType.printType(sup));
			}
			header = header + " implements " + joinStrings(superParts, ", ");
		}
		w.writeln(header + " {");
		w.indent();
		for (field in iface.fields) {
			w.writeln(DartPrinterType.printType(field.ty) + " get " + field.name + ";");
			var hasGetterMethod = false;
			var hasSetterMethod = false;
			var getName = "get_" + field.name;
			var setName = "set_" + field.name;
			for (m in iface.methods) {
				if (m.name == getName && m.params.length == 0) hasGetterMethod = true;
				if (m.name == setName && m.params.length == 1) hasSetterMethod = true;
			}
			if (!field.isReadOnly && !(hasGetterMethod && !hasSetterMethod)) {
				w.writeln("set " + field.name + "(" + DartPrinterType.printType(field.ty) + " value);");
			}
		}
		for (m in iface.methods) {
			printFunc(w, m, true);
		}
		w.dedent();
		w.writeln("}");
	}

	static function printEnumDecl(w:SourceWriter, en:TEnumDecl<DartTyExt>):Void {
		if (en.isSealed) {
			var tp = DartPrinterType.printTypeParams(en.typeParams);
			var maxArgs = 0;
			for (variant in en.variants) {
				if (variant.fields.length > maxArgs) {
					maxArgs = variant.fields.length;
				}
			}
			w.writeln("sealed class " + en.name + tp + " {");
			w.indent();
			w.writeln("const " + en.name + "();");
			if (en.name != "Result" && en.name != "Option" && en.name != "ReadError" && en.variants.length > 0) {
				var hasIndexField = false;
				for (variant in en.variants) {
					for (vf in variant.fields) {
						if (vf.name == "index") {
							hasIndexField = true;
						}
					}
				}
				var idxArms = new Array<String>();
				var vi = 0;
				for (variant in en.variants) {
					idxArms.push(variant.name + tp + "() => " + Std.string(vi));
					vi = vi + 1;
				}
				var idxGetterName = hasIndexField ? "boringIndex" : "index";
				w.writeln("int get " + idxGetterName + " => switch (this) { " + joinStrings(idxArms, ", ") + " };");
				var ai = 0;
				while (ai < maxArgs) {
					var argArms = new Array<String>();
					var commonTy:Null<String> = null;
					var uniform = true;
					var hasMissing = false;
					for (variant in en.variants) {
						if (ai < variant.fields.length) {
							var fname = variant.fields[ai].name;
							var fty = DartPrinterType.printType(variant.fields[ai].ty);
							if (commonTy == null) {
								commonTy = fty;
							} else if (commonTy != fty) {
								uniform = false;
							}
							argArms.push(variant.name + tp + "(" + fname + ": final _v) => _v");
						} else {
							hasMissing = true;
							argArms.push(variant.name + tp + "() => null");
						}
					}
					var getterTy = (uniform && commonTy != null && commonTy != "dynamic")
						? ((hasMissing && !StringTools.endsWith(commonTy, "?")) ? (commonTy + "?") : commonTy)
						: "Object?";
					w.writeln(getterTy + " get arg" + Std.string(ai) + " => switch (this) { " + joinStrings(argArms, ", ") + " };");
					ai = ai + 1;
				}
			}
			w.dedent();
			w.writeln("}");
			for (variant in en.variants) {
				var dartFieldName = function(rawName:String):String {
					if (en.name == "Result" && variant.name == "Ok" && rawName == "_0") return "value";
					if (en.name == "Result" && variant.name == "Err" && rawName == "_0") return "error";
					if (en.name == "Option" && variant.name == "Some" && rawName == "_0") return "arg0";
					return rawName;
				};
				w.newline();
				w.writeln("final class " + variant.name + tp + " extends " + en.name + tp + " {");
				w.indent();
				for (field in variant.fields) {
					w.writeln("final " + DartPrinterType.printType(field.ty) + " " + dartFieldName(field.name) + ";");
				}
				var ctorParams = new Array<String>();
				for (field in variant.fields) {
					ctorParams.push("this." + dartFieldName(field.name));
				}
				w.writeln("const " + variant.name + "(" + joinStrings(ctorParams, ", ") + ");");
				if (variant.fields.length == 0) {
					w.writeln("@override");
					w.writeln("bool operator ==(Object other) => other is " + variant.name + tp + ";");
					w.writeln("@override");
					w.writeln("int get hashCode => runtimeType.hashCode;");
				} else {
					var eqChecks = new Array<String>();
					var hashParts = new Array<String>();
					hashParts.push("runtimeType");
					for (field in variant.fields) {
						var fn = dartFieldName(field.name);
						eqChecks.push("other." + fn + " == " + fn);
						hashParts.push(fn);
					}
					w.writeln("@override");
					w.writeln("bool operator ==(Object other) => identical(this, other) || (other is " + variant.name + tp + " && " + joinStrings(eqChecks, " && ") + ");");
					w.writeln("@override");
					if (hashParts.length <= 20) {
						w.writeln("int get hashCode => Object.hash(" + joinStrings(hashParts, ", ") + ");");
					} else {
						w.writeln("int get hashCode => Object.hashAll([" + joinStrings(hashParts, ", ") + "]);");
					}
				}
				w.dedent();
				w.writeln("}");
			}
			return;
		}
		if (en.variants.length == 0) {
			w.writeln("abstract class " + en.name + DartPrinterType.printTypeParams(en.typeParams) + " {}");
			return;
		}
		w.writeln("enum " + en.name + DartPrinterType.printTypeParams(en.typeParams) + " {");
		w.indent();
		for (i in 0...en.variants.length) {
			var variant = en.variants[i];
			var suffix = i + 1 < en.variants.length ? "," : ";";
			if (variant.fields.length == 0) {
				w.writeln(variant.name + suffix);
			} else {
				var fieldNames = new Array<String>();
				for (field in variant.fields) {
					fieldNames.push(field.name);
				}
				w.writeln(variant.name + "(" + joinStrings(fieldNames, ", ") + ")" + suffix);
			}
		}
		w.writeln("@override");
		w.writeln("String toString() => name;");
		w.dedent();
		w.writeln("}");
	}

	static function collectInitFormals(
		ctor:TFunc<DartStmtExt, DartExprExt, DartTyExt>,
		uninitFields:Array<String>
	):Array<String> {
		var initFormals = new Array<String>();
		if (ctor.body != null) {
			for (stmt in ctor.body) {
				var matchedField:Null<String> = switch (stmt) {
					case SAssign(lhs, null, rhs, _):
						switch [lhs.kind, rhs.kind] {
							case [EField(recv, fname), EIdent(rname)] if (fname == rname):
								switch (recv.kind) {
									case EIdent("this"):
										var isUninit = uninitFields.indexOf(fname) >= 0;
										var isParam = false;
										for (p in ctor.params) {
											if (p.name == fname) {
												isParam = true;
											}
										}
										(isUninit && isParam && initFormals.indexOf(fname) < 0) ? fname : null;
									case _: null;
								}
							case _: null;
						}
					case _: null;
				};
				if (matchedField != null) {
					initFormals.push(matchedField);
				}
			}
		}
		return initFormals;
	}

	static function printField(
		w:SourceWriter,
		field:TField<DartStmtExt, DartExprExt, DartTyExt>,
		isTopLevel:Bool,
		isLate:Bool = false
	):Void {
		var mods = new Array<String>();
		if (field.isStatic && !isTopLevel) {
			mods.push("static");
		}
		if (isLate && field.init == null) {
			mods.push("late");
		}
		switch (field.mutability) {
			case TMConst:
				var isConstSafe = field.init != null && DartPrinterType.printType(field.ty) != "fixnum.Int64" && switch (field.init.kind) {
					case ELit(_): true;
					case _: false;
				};
				if ((isTopLevel || field.isStatic) && isConstSafe) {
					mods.push("const");
				} else {
					mods.push("final");
				}
			case TMLet | TMFinal:
				mods.push("final");
			case TMVar:
		}
		mods.push(DartPrinterType.printType(field.ty));
		var fName = escapeFieldName(field.name);
		mods.push(fName);
		var decl = joinStrings(mods, " ");
		if (field.init != null) {
			var initText = DartPrinterExpr.printExpr(field.init);
			if (DartPrinterType.printType(field.ty) == "fixnum.Int64" && switch (field.init.kind) {
				case ELit(TLInt(_, _)): true;
				case _: false;
			}) {
				initText = "fixnum.Int64(" + initText + ")";
			}
			w.writeln(decl + " = " + initText + ";");
		} else {
			w.writeln(decl + ";");
		}
	}

	static function printConstructor(
		w:SourceWriter,
		className:String,
		ctor:TFunc<DartStmtExt, DartExprExt, DartTyExt>,
		fields:Array<TField<DartStmtExt, DartExprExt, DartTyExt>>
	):Void {
		var uninitFields = new Array<String>();
		for (f in fields) {
			if (!f.isStatic && f.init == null) {
				uninitFields.push(f.name);
			}
		}
		var initFormals = new Array<String>();
		var remainingBody = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		if (ctor.body != null) {
			for (stmt in ctor.body) {
				var matchedField:Null<String> = switch (stmt) {
					case SAssign(lhs, null, rhs, _):
						switch [lhs.kind, rhs.kind] {
							case [EField(recv, fname), EIdent(rname)] if (fname == rname):
								switch (recv.kind) {
									case EIdent("this"):
										var isUninit = uninitFields.indexOf(fname) >= 0;
										var isParam = false;
										for (p in ctor.params) {
											if (p.name == fname) {
												isParam = true;
											}
										}
										(isUninit && isParam && initFormals.indexOf(fname) < 0) ? fname : null;
									case _: null;
								}
							case _: null;
						}
					case _: null;
				};
				if (matchedField != null) {
					initFormals.push(matchedField);
				} else {
					remainingBody.push(stmt);
				}
			}
		}
		var requiredParts = new Array<String>();
		var optionalParts = new Array<String>();
		for (param in ctor.params) {
			var isInitFormal = initFormals.indexOf(param.name) >= 0;
			var rendered = isInitFormal
				? "this." + escapeFieldName(param.name)
				: DartPrinterType.printType(param.ty) + " " + param.name;
			if (param.isOptional) {
				var checkTy = param.ty;
				if (isInitFormal) {
					for (f in fields) {
						if (f.name == param.name) {
							checkTy = f.ty;
							break;
						}
					}
				}
				var def = param.defaultExpr != null
					? printDefaultExpr(param.defaultExpr, checkTy)
					: null;
				if (def == null) {
					def = optionalDefaultForType(checkTy);
				}
				if (def != null && !(def == "null" && !isNullableType(checkTy))) {
					optionalParts.push(rendered + " = " + def);
				} else if (isInitFormal && !isNullableType(checkTy) && isNullableType(param.ty) && optionalParts.length == 0) {
					requiredParts.push(rendered);
				} else {
					optionalParts.push(rendered);
				}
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
		var superInit:Null<String> = null;
		var finalBody = new Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>();
		for (stmt in remainingBody) {
			var matchedSuper:Null<String> = switch (stmt) {
				case SExpr(callExpr, _):
					switch (callExpr.kind) {
						case ECall(TCTFreeFunc("super", _), sArgs):
							var renderedArgs = new Array<String>();
							for (sa in sArgs) {
								renderedArgs.push(DartPrinterExpr.printExpr(sa));
							}
							"super(" + joinStrings(renderedArgs, ", ") + ")";
						case ECall(TCTClosure(callee), sArgs):
							switch (callee.kind) {
								case EIdent("super"):
									var renderedArgs = new Array<String>();
									for (sa in sArgs) {
										renderedArgs.push(DartPrinterExpr.printExpr(sa));
									}
									"super(" + joinStrings(renderedArgs, ", ") + ")";
								case _: null;
							}
						case _: null;
					}
				case _: null;
			};
			if (superInit == null && matchedSuper != null) {
				superInit = matchedSuper;
			} else {
				finalBody.push(stmt);
			}
		}
		var sig = className + "(" + joinStrings(allParts, ", ") + ")" + (superInit != null ? " : " + superInit : "");
		if (finalBody.length == 0) {
			w.writeln(sig + ";");
		} else {
			w.writeln(sig + " {");
			w.indent();
			DartPrinterStmt.printStmts(w, finalBody);
			w.dedent();
			w.writeln("}");
		}
	}

	static function printFunc(
		w:SourceWriter,
		fn:TFunc<DartStmtExt, DartExprExt, DartTyExt>,
		isMember:Bool
	):Void {
		if (fn.isOverride) {
			w.writeln("@override");
		}
		var sigParts = new Array<String>();
		if (fn.isStatic && isMember) {
			sigParts.push("static");
		}
		sigParts.push(DartPrinterType.printType(fn.retType));
		var fnName = (fn.isStatic && isMember && fn.name == "toString")
			? "toString_"
			: (fn.name == "bool" ? "bool_" : (fn.name == "set" ? "set_" : fn.name));
		sigParts.push(fnName + DartPrinterType.printTypeParams(fn.typeParams) + "(" + formatParams(fn.params) + ")");
		if (fn.isAsync) {
			sigParts.push("async");
		}
		var sig = joinStrings(sigParts, " ");
		var body = fn.body;
		if (body == null) {
			w.writeln(sig + ";");
		} else {
			w.writeln(sig + " {");
			w.indent();
			DartPrinterStmt.printStmts(w, body);
			w.dedent();
			w.writeln("}");
		}
	}

	static function printTestSuite(
		w:SourceWriter,
		name:String,
		helpers:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>,
		staticHelpers:Array<TFunc<DartStmtExt, DartExprExt, DartTyExt>>,
		cases:Array<TTestCase<DartStmtExt, DartExprExt, DartTyExt>>
	):Void {
		w.writeln("class " + name + " {");
		w.indent();
		for (sh in staticHelpers) {
			printFunc(w, sh, true);
		}
		for (h in helpers) {
			printFunc(w, h, true);
		}
		for (tc in cases) {
			var retStr = tc.returnsResult ? inferTestResultType(tc.body) : "void";
			w.writeln("static " + retStr + " " + tc.name + "() {");
			w.indent();
			DartPrinterStmt.printStmts(w, tc.body);
			w.dedent();
			w.writeln("}");
		}
		w.dedent();
		w.writeln("}");
	}

	static function inferTestResultType(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):String {
		var found = scanTestResultType(stmts);
		return found != null ? found : "BoringResult<void, String>";
	}

	static function scanTestResultType(
		stmts:Array<TStmt<DartStmtExt, DartExprExt, DartTyExt>>
	):Null<String> {
		for (s in stmts) {
			switch (s) {
				case SReturn(re, _) if (re != null && re.ty != null):
					switch (re.ty) {
						case TTyResult(okTy, errTy):
							return "BoringResult<"
								+ DartPrinterType.printType(okTy)
								+ ", "
								+ DartPrinterType.printType(errTy)
								+ ">";
						case TTyNamed(_, "BoringResult", params) if (params.length == 2):
							return "BoringResult<"
								+ DartPrinterType.printType(params[0])
								+ ", "
								+ DartPrinterType.printType(params[1])
								+ ">";
						case _:
					}
				case SIf(_, tb, eb, _):
					var t = scanTestResultType(tb);
					if (t != null) return t;
					if (eb != null) {
						var e = scanTestResultType(eb);
						if (e != null) return e;
					}
				case SBlock(inner, _):
					var b = scanTestResultType(inner);
					if (b != null) return b;
				case SWhile(_, body, _):
					var wb = scanTestResultType(body);
					if (wb != null) return wb;
				case SForRange(_, _, _, _, body, _):
					var fb = scanTestResultType(body);
					if (fb != null) return fb;
				case SSwitch(_, arms, def, _):
					for (a in arms) {
						var ab = scanTestResultType(a.body);
						if (ab != null) return ab;
					}
					if (def != null) {
						var db = scanTestResultType(def);
						if (db != null) return db;
					}
				case _:
			}
		}
		return null;
	}

	static function printExtDecl(w:SourceWriter, ext:DartDeclExt):Void {
		switch (ext) {
			case DDSealedClass(name, typeParams, variants):
				var tp = DartPrinterType.printTypeParams(typeParams);
				var maxArgs = 0;
				for (variant in variants) {
					if (variant.fields.length > maxArgs) {
						maxArgs = variant.fields.length;
					}
				}
				w.writeln("sealed class " + name + tp + " {");
				w.indent();
				w.writeln("const " + name + "();");
				if (name != "Result" && name != "Option" && name != "ReadError" && variants.length > 0) {
					var hasIndexField = false;
					for (variant in variants) {
						for (vf in variant.fields) {
							if (vf.name == "index") {
								hasIndexField = true;
							}
						}
					}
					var idxArms = new Array<String>();
					var vi = 0;
					for (variant in variants) {
						idxArms.push(variant.name + tp + "() => " + Std.string(vi));
						vi = vi + 1;
					}
					var idxGetterName = hasIndexField ? "boringIndex" : "index";
					w.writeln("int get " + idxGetterName + " => switch (this) { " + joinStrings(idxArms, ", ") + " };");
					var ai = 0;
					while (ai < maxArgs) {
						var argArms = new Array<String>();
						var commonTy:Null<String> = null;
						var uniform = true;
						var hasMissing = false;
						for (variant in variants) {
							if (ai < variant.fields.length) {
								var fname = variant.fields[ai].name;
								var fty = DartPrinterType.printType(variant.fields[ai].ty);
								if (commonTy == null) {
									commonTy = fty;
								} else if (commonTy != fty) {
									uniform = false;
								}
								argArms.push(variant.name + tp + "(" + fname + ": final _v) => _v");
							} else {
								hasMissing = true;
								argArms.push(variant.name + tp + "() => null");
							}
						}
						var getterTy = (uniform && commonTy != null && commonTy != "dynamic")
							? ((hasMissing && !StringTools.endsWith(commonTy, "?")) ? (commonTy + "?") : commonTy)
							: "Object?";
						w.writeln(getterTy + " get arg" + Std.string(ai) + " => switch (this) { " + joinStrings(argArms, ", ") + " };");
						ai = ai + 1;
					}
					var fieldNames = new Array<String>();
					var skipFields = hasIndexField
						? ["hashCode", "runtimeType", "toString", "noSuchMethod"]
						: ["index", "hashCode", "runtimeType", "toString", "noSuchMethod"];
					for (v in variants) {
						for (f in v.fields) {
							if (skipFields.indexOf(f.name) < 0 && fieldNames.indexOf(f.name) < 0 && f.name.charAt(0) != "_" && !isArgSlotName(f.name)) {
								fieldNames.push(f.name);
							}
						}
					}
					for (fn in fieldNames) {
						var matching = new Array<String>();
						var uniform = true;
						var commonTy:Null<String> = null;
						for (v in variants) {
							for (f in v.fields) {
								if (f.name == fn) {
									matching.push(v.name);
									var fty = DartPrinterType.printType(f.ty);
									if (commonTy == null) {
										commonTy = fty;
									} else if (commonTy != fty) {
										uniform = false;
									}
									break;
								}
							}
						}
						var hasMissing = matching.length < variants.length;
						var getterTy = (uniform && commonTy != null && commonTy != "dynamic")
							? ((hasMissing && !StringTools.endsWith(commonTy, "?")) ? (commonTy + "?") : commonTy)
							: "Object?";
						w.writeln(getterTy + " get " + fn + " => switch (this) {");
						w.indent();
						for (vn in matching) {
							w.writeln(vn + tp + "(" + fn + ": final __v) => __v,");
						}
						if (hasMissing) {
							w.writeln("_ => null,");
						}
						w.dedent();
						w.writeln("};");
					}
				}
				w.dedent();
				w.writeln("}");
				for (variant in variants) {
					w.newline();
					printStructDecl(w, variant, true);
				}
			case DDExtensionDecl(name, onType, methods):
				var namePart = name != null && name != "" ? name + " " : "";
				w.writeln("extension " + namePart + "on " + DartPrinterType.printType(onType) + " {");
				w.indent();
				for (m in methods) {
					printFunc(w, m, true);
				}
				w.dedent();
				w.writeln("}");
			case DDMixinDecl(name, methods):
				w.writeln("mixin " + name + " {");
				w.indent();
				for (m in methods) {
					printFunc(w, m, true);
				}
				w.dedent();
				w.writeln("}");
			case DDExtensionType(name, typeParams, fieldName, underlying, methods):
				var tpStr = DartPrinterType.printTypeParams(typeParams);
				w.writeln("extension type " + name + tpStr + "(" + DartPrinterType.printType(underlying) + " " + fieldName + ") {");
				w.indent();
				for (m in methods) {
					printFunc(w, m, true);
				}
				w.dedent();
				w.writeln("}");
		}
	}

	static function isNullableType(ty:TType<DartTyExt>):Bool {
		return switch (ty) {
			case TTyNullable(_): true;
			case _: false;
		};
	}

	static function printDefaultExpr(e:IrExpr, ty:TType<DartTyExt>):Null<String> {
		return switch (e.kind) {
			case EConst(c):
				switch (c) {
					case ICInt(value):
						switch (ty) {
							case TTyFloat(_, _): Std.string(value) + ".0";
							case _: Std.string(value);
						}
					case ICFloat(raw):
						raw;
					case ICBool(value):
						value ? "true" : "false";
					case ICString(value):
						DartPrinterExpr.printLit(TLString(value));
					case ICNull:
						"null";
					case _:
						null;
				}
			case EUnOp(UONeg, false, operand):
				switch (operand.kind) {
					case EConst(ICInt(_) | ICFloat(_)):
						var inner = printDefaultExpr(operand, ty);
						inner != null ? "-" + inner : null;
					case _:
						null;
				}
			case EField(target, memberName, true):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var dot = fullName.lastIndexOf(".");
						var shortName = dot >= 0 ? fullName.substr(dot + 1) : fullName;
						shortName + "." + memberName;
					case _:
						null;
				}
			case _:
				null;
		};
	}

	static function optionalDefaultForType(ty:TType<DartTyExt>):Null<String> {
		return switch (ty) {
			case TTyFloat(_, _): "0.0";
			case TTyScalar(TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64): "0";
			case TTyScalar(TSBool): "false";
			case TTyScalar(TSString): '""';
			case _: null;
		};
	}

	static function formatParams(params:Array<TParam<DartTyExt>>):String {
		var requiredParts = new Array<String>();
		var optionalParts = new Array<String>();
		for (param in params) {
			var rendered = DartPrinterType.printType(param.ty) + " " + param.name;
			if (param.isOptional) {
				var def = param.defaultExpr != null
					? printDefaultExpr(param.defaultExpr, param.ty)
					: null;
				if (def == null) {
					def = optionalDefaultForType(param.ty);
				}
				if (def == "null" && !isNullableType(param.ty)) {
					def = null;
				}
				optionalParts.push(def != null ? rendered + " = " + def : rendered);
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
		return joinStrings(allParts, ", ");
	}

	static function formatImportNames(items:Array<TImportItem>):String {
		var parts = new Array<String>();
		for (item in items) {
			parts.push(item.name);
		}
		return joinStrings(parts, ", ");
	}

	static function isArgSlotName(name:String):Bool {
		if (name == null || name.length <= 3 || name.substr(0, 3) != "arg") {
			return false;
		}
		for (i in 3...name.length) {
			var c = name.charCodeAt(i);
			if (c < 48 || c > 57) {
				return false;
			}
		}
		return true;
	}

	static function escapeFieldName(name:String):String {
		return name == "base" ? "base_" : name;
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

package brbr.targets.swift.ast;

import bir.BirMeta;
import bir.IrAst;
import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.swift.SwiftNameEscape;
import brbr.targets.swift.ast.SwiftExt;
import brbr.targets.swift.ast.SwiftPrinterExpr;

class SwiftPrinterDecl {
	public static var fnTypeAliases:Map<String, Bool> = new Map();
	public static var equatableTypes:Map<String, Bool> = new Map();

	public static function computeEquatableTypes(
		files:Array<TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>>
	):Void {
		equatableTypes = new Map();
		var seedNames = [
			"Decimal128",
			"ArithErr",
			"VmError",
			"CodePoint",
			"Utf16Offset",
			"FsError",
			"BoringUStringFault",
			"WireValue",
			"AnyHashable",
			"Bool",
			"String",
			"Character",
			"Int",
			"Int8",
			"Int16",
			"Int32",
			"Int64",
			"UInt",
			"UInt8",
			"UInt16",
			"UInt32",
			"UInt64",
			"Float",
			"Double"
		];
		for (sn in seedNames) {
			equatableTypes.set(sn, true);
		}
		var candidateStructs:Array<TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
		var candidateEnums:Array<{shortName:String, decl:TEnumDecl<SwiftTyExt>}> = [];
		var typeAliases:Map<String, TType<SwiftTyExt>> = new Map();
		for (f in files) {
			if (f.moduleName == "__extern__") continue;
			for (d in f.decls) {
				collectEquatableDecl(d, candidateStructs, candidateEnums, typeAliases);
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (st in candidateStructs) {
				if (!equatableTypes.exists(st.name)) continue;
				var ok = true;
				for (fl in st.fields) {
					if (fl.isStatic) continue;
					if (!isTypeEquatable(fl.ty, equatableTypes, typeAliases, 0)) {
						ok = false;
						break;
					}
				}
				if (!ok) {
					equatableTypes.remove(st.name);
					changed = true;
				}
			}
			for (ce in candidateEnums) {
				if (!equatableTypes.exists(ce.shortName)) continue;
				var ok = true;
				for (v in ce.decl.variants) {
					for (vf in v.fields) {
						if (!isTypeEquatable(vf.ty, equatableTypes, typeAliases, 0)) {
							ok = false;
							break;
						}
					}
					if (!ok) break;
				}
				if (!ok) {
					equatableTypes.remove(ce.shortName);
					changed = true;
				}
			}
		}
	}

	static function isTypeEquatable(
		ty:TType<SwiftTyExt>,
		eq:Map<String, Bool>,
		aliases:Map<String, TType<SwiftTyExt>>,
		depth:Int
	):Bool {
		if (depth > 8) return false;
		return switch (ty) {
			case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSString | TSChar | TSBytes):
				true;
			case TTyScalar(_):
				false;
			case TTyFloat(_, _):
				true;
			case TTyNullable(inner):
				isTypeEquatable(inner, eq, aliases, depth + 1);
			case TTyArray(elem, _):
				isTypeEquatable(elem, eq, aliases, depth + 1);
			case TTyTuple(elems):
				var allOk = true;
				for (e in elems) {
					if (!isTypeEquatable(e, eq, aliases, depth + 1)) {
						allOk = false;
						break;
					}
				}
				allOk;
			case TTyNamed(fullName, localName, typeArgs):
				var shortName = localName;
				var dot = shortName.lastIndexOf(".");
				if (dot >= 0) shortName = shortName.substr(dot + 1);
				if (typeArgs.length == 0) {
					if (aliases.exists(shortName)) {
						isTypeEquatable(aliases.get(shortName), eq, aliases, depth + 1);
					} else if (aliases.exists(fullName)) {
						isTypeEquatable(aliases.get(fullName), eq, aliases, depth + 1);
					} else {
						eq.exists(shortName) || eq.exists(fullName);
					}
				} else if (shortName == "Array" || shortName == "BoringArray" || shortName == "ReadOnlyArray" || shortName == "SortedMapTable" || shortName == "SortedSetTable" || shortName == "Dictionary" || shortName == "Set" || shortName == "Optional") {
					var allOk = true;
					for (ta in typeArgs) {
						if (!isTypeEquatable(ta, eq, aliases, depth + 1)) {
							allOk = false;
							break;
						}
					}
					allOk;
				} else {
					false;
				}
			case TTyFn(_, _) | TTyParam(_) | TTyResult(_, _) | TTyExt(_):
				false;
		};
	}

	static function isEquatableDecl(name:String):Bool {
		return equatableTypes.exists(name);
	}

	static function collectEquatableDecl(
		d:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		candidateStructs:Array<TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		candidateEnums:Array<{shortName:String, decl:TEnumDecl<SwiftTyExt>}>,
		typeAliases:Map<String, TType<SwiftTyExt>>
	):Void {
		switch (d) {
			case DTypeAlias(name, _, typeParams, target, _):
				if (typeParams.length == 0) {
					typeAliases.set(name, target);
				}
			case DClass(st):
				if (!st.isValueType && st.superType == null && st.typeParams.length == 0 && st.name != "BoringException" && st.name != "Test") {
					equatableTypes.set(st.name, true);
				} else if (st.isValueType && st.superType == null && st.typeParams.length == 0) {
					if (!equatableTypes.exists(st.name)) {
						equatableTypes.set(st.name, true);
						candidateStructs.push(st);
					}
				}
			case DEnum(en) | DExt(SDIndirectEnum(en)):
				var shortName = en.name;
				var dot = shortName.lastIndexOf(".");
				if (dot >= 0) shortName = shortName.substr(dot + 1);
				if (en.typeParams.length == 0 && en.variants.length > 0) {
					var allEmpty = true;
					for (v in en.variants) {
						if (v.fields.length > 0) {
							allEmpty = false;
							break;
						}
					}
					if (allEmpty) {
						equatableTypes.set(shortName, true);
					} else if (!equatableTypes.exists(shortName)) {
						equatableTypes.set(shortName, true);
						candidateEnums.push({shortName: shortName, decl: en});
					}
				}
			case DExt(SDAccessControl(_, inner)):
				collectEquatableDecl(inner, candidateStructs, candidateEnums, typeAliases);
			case _:
		}
	}

	public static function printFile(
		file:TFile<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):String {
		for (d in file.decls) {
			switch (d) {
				case DTypeAlias(name, _, _, target, _):
					switch (target) {
						case TTyFn(_, _): fnTypeAliases.set(name, true);
						case _:
					}
				case _:
			}
		}
		var w = new SourceWriter("  ");
		var i = 0;
		while (i < file.headerComments.length) {
			w.write("// ");
			w.writeln(file.headerComments[i]);
			i = i + 1;
		}
		if (file.headerComments.length > 0) {
			w.newline();
		}
		var j = 0;
		while (j < file.imports.length) {
			w.requireImport(file.imports[j]);
			j = j + 1;
		}
		var sorted = w.sortedImports();
		var emittedImport = false;
		var k = 0;
		while (k < sorted.length) {
			var line = printImport(sorted[k]);
			if (line != null) {
				w.writeln(line);
				emittedImport = true;
			}
			k = k + 1;
		}
		if (emittedImport) {
			w.newline();
		}
		var d = 0;
		while (d < file.decls.length) {
			if (d > 0) {
				w.newline();
			}
			printDecl(w, file.decls[d]);
			d = d + 1;
		}
		return w.finish();
	}

	public static function printImport(imp:TImport):Null<String> {
		return switch (imp.kind) {
			case TIKModule | TIKPrefixed(_) | TIKWildcard(_) | TIKRuntimeHelper(_) | TIKHostEdge(_):
				"import " + imp.canonicalPath;
			case TIKNamed(names):
				if (names.length == 0) {
					"import " + imp.canonicalPath;
				} else {
					var lines:Array<String> = [];
					for (nm in names) {
						lines.push("import " + imp.canonicalPath + "." + nm.name);
					}
					lines.join("\n");
				}
			case TIKTypeOnly(_):
				"import " + imp.canonicalPath;
			case TIKPart(_) | TIKPartOf(_):
				null;
		};
	}

	public static function printDecl(
		w:SourceWriter,
		decl:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		printDeclWithAccess(w, decl, null);
	}

	static function printDeclWithAccess(
		w:SourceWriter,
		decl:TDecl<SwiftDeclExt, SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		overrideAccess:Null<SwiftAccessLevel>
	):Void {
		switch (decl) {
			case DClass(structDecl):
				printStruct(w, structDecl, overrideAccess);
			case DInterface(ifaceDecl):
				printInterface(w, ifaceDecl, overrideAccess);
			case DEnum(enumDecl):
				printEnum(w, enumDecl, overrideAccess, false);
			case DFunc(fn):
				printFunc(w, fn, overrideAccess, false, false, null);
			case DConst(field):
				printField(w, field, overrideAccess);
			case DTypeAlias(name, visibility, typeParams, target, _):
				var access = resolveAccess(visibility, overrideAccess);
				if (access.length > 0) {
					w.write(access);
					w.write(" ");
				}
				w.write("typealias ");
				w.write(name);
				w.write(SwiftPrinterType.printTypeParams(typeParams));
				w.write(" = ");
				w.writeln(SwiftPrinterType.printType(target));
			case DTestSuite(name, helpers, staticHelpers, cases, _):
				printTestSuite(w, name, helpers, staticHelpers, cases, overrideAccess);
			case DExt(ext):
				printDeclExt(w, ext, overrideAccess);
		}
	}

	public static function printStruct(
		w:SourceWriter,
		decl:TStructDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		?overrideAccess:Null<SwiftAccessLevel>
	):Void {
		var access = resolveAccess(decl.visibility, overrideAccess);
		if (access.length > 0) {
			w.write(access);
			w.write(" ");
		}
		if (!decl.isValueType && decl.isFinal) {
			w.write("final ");
		}
		w.write(decl.isValueType ? "struct " : "class ");
		w.write(decl.name);
		w.write(SwiftPrinterType.printTypeParams(decl.typeParams));
		var inherit:Array<String> = [];
		if (decl.superType != null) {
			var superName = printInheritanceType(decl.superType);
			inherit.push(superName);
			if (superName == "BoringException") {
				inherit.push("@unchecked Sendable");
			}
		}
		var addRefEquatable = !decl.isValueType
			&& decl.superType == null
			&& decl.typeParams.length == 0
			&& decl.name != "BoringException"
			&& decl.name != "Test";
		if (addRefEquatable) {
			inherit.push("Equatable");
		}
		if (decl.isValueType && decl.superType == null && decl.typeParams.length == 0 && isEquatableDecl(decl.name)) {
			inherit.push("Equatable");
		}
		var hasDescription = false;
		var dmi = 0;
		while (dmi < decl.fields.length) {
			if (!decl.fields[dmi].isStatic && decl.fields[dmi].name == "description") {
				hasDescription = true;
			}
			dmi = dmi + 1;
		}
		var hasToString = false;
		var tsmi = 0;
		while (tsmi < decl.methods.length) {
			var m = decl.methods[tsmi];
			if (!m.isStatic && m.name == "toString" && m.params.length == 0) {
				var returnsString = switch (m.retType) {
					case TTyScalar(TSString): true;
					case _: false;
				};
				var canThrow = m.body != null && stmtsCanThrow(m.body);
				if (returnsString && !canThrow) {
					hasToString = true;
					break;
				}
			}
			tsmi = tsmi + 1;
		}
		var addCustomString = decl.superType == null && hasToString && !hasDescription;
		if (addCustomString) {
			inherit.push("CustomStringConvertible");
		}
		var sortedCompareFields:Array<String> = [];
		var addSortedComparable = decl.isDataClass
			&& decl.superType == null
			&& decl.typeParams.length == 0
			&& !decl.isValueType;
		if (addSortedComparable) {
			var sfi = 0;
			while (sfi < decl.fields.length) {
				var sf = decl.fields[sfi];
				if (!sf.isStatic) {
					var sfHasGetter = false;
					var sgmi = 0;
					var sgName = "get_" + sf.name;
					while (sgmi < decl.methods.length) {
						if (decl.methods[sgmi].name == sgName) {
							sfHasGetter = true;
							break;
						}
						sgmi = sgmi + 1;
					}
					if (!sfHasGetter) {
						sortedCompareFields.push(SwiftNameEscape.escape(sf.name));
					}
				}
				sfi = sfi + 1;
			}
			inherit.push("BoringSortedComparable");
			if (addRefEquatable) {
				inherit.push("Hashable");
			}
		}
		var i = 0;
		while (i < decl.interfaces.length) {
			var ifaceName = printInheritanceType(decl.interfaces[i]);
			var lt = ifaceName.indexOf("<");
			if (lt >= 0) ifaceName = ifaceName.substr(0, lt);
			inherit.push(ifaceName);
			i = i + 1;
		}
		if (inherit.length > 0) {
			w.write(": ");
			w.write(inherit.join(", "));
		}
		w.writeln(" {");
		w.withIndent(function() {
			if (addRefEquatable) {
				var eqAccess = decl.visibility == TVPublic ? "public " : "";
				if (addSortedComparable) {
					w.writeln(eqAccess + "static func == (lhs: " + decl.name + ", rhs: " + decl.name + ") -> Bool { return lhs === rhs || lhs.boringCompareTo(rhs) == 0 }");
					w.writeln(eqAccess + "func hash(into hasher: inout Hasher) {");
					w.withIndent(function() {
						for (hf in sortedCompareFields) {
							w.writeln("if let d = (self." + hf + " as Any) as? Double { hasher.combine(d == 0.0 ? 0.0 : d) } else if let f = (self." + hf + " as Any) as? Float { hasher.combine(f == 0.0 ? 0.0 : f) } else { hasher.combine(String(describing: self." + hf + ")) }");
						}
					});
					w.writeln("}");
				} else {
					w.writeln(eqAccess + "static func == (lhs: " + decl.name + ", rhs: " + decl.name + ") -> Bool { return lhs === rhs }");
				}
			}
			if (addCustomString) {
				var descAccess = decl.visibility == TVPublic ? "public " : "";
				w.writeln(descAccess + "var description: String { return self.toString() }");
			}
			if (addSortedComparable) {
				var cmpAccess = decl.visibility == TVPublic ? "public " : "";
				w.writeln(cmpAccess + "func boringCompareTo(_ other: Any) -> Int32 {");
				w.withIndent(function() {
					w.writeln("guard let rhs = other as? " + decl.name + " else { let a = String(reflecting: type(of: self)); let b = String(reflecting: type(of: other)); return a < b ? -1 : (a > b ? 1 : 0) }");
					var cfi = 0;
					while (cfi < sortedCompareFields.length) {
						var fname = sortedCompareFields[cfi];
						var cname = "__c" + Std.string(cfi);
						w.writeln("let " + cname + ": Int32 = boringSortedCompare(self." + fname + ", rhs." + fname + ")");
						w.writeln("if " + cname + " != 0 { return " + cname + " }");
						cfi = cfi + 1;
					}
					w.writeln("return 0");
				});
				w.writeln("}");
			}
			var si = 0;
			while (si < decl.statics.length) {
				printField(w, decl.statics[si], null);
				si = si + 1;
			}
			var fi = 0;
			while (fi < decl.fields.length) {
				var f = decl.fields[fi];
				var getterName = "get_" + f.name;
				var setterName = "set_" + f.name;
				var hasGetter = false;
				var hasSetter = false;
				var gmi = 0;
				while (gmi < decl.methods.length) {
					var mn = decl.methods[gmi].name;
					if (mn == getterName) hasGetter = true;
					if (mn == setterName) hasSetter = true;
					gmi = gmi + 1;
				}
				if (f.init == null && !f.isStatic && hasGetter && !hasSetter) {
					w.write(resolveAccess(f.visibility, null));
					w.write(" var ");
					w.write(SwiftNameEscape.escape(f.name));
					w.write(": ");
					w.write(SwiftPrinterType.printType(f.ty));
					w.write(" { return self.");
					w.write(SwiftNameEscape.escape(getterName));
					w.writeln("() }");
				} else if (f.init == null && !f.isStatic && hasGetter && hasSetter) {
					w.write(resolveAccess(f.visibility, null));
					w.write(" var ");
					w.write(SwiftNameEscape.escape(f.name));
					w.write(": ");
					w.write(SwiftPrinterType.printType(f.ty));
					w.write(" { get { return self.");
					w.write(SwiftNameEscape.escape(getterName));
					w.write("() } set { self.");
					w.write(SwiftNameEscape.escape(setterName));
					w.writeln("(newValue) } }");
				} else {
					var fTyStr = SwiftPrinterType.printType(f.ty);
					var isPrimOrNull = fTyStr == "Int32" || fTyStr == "Int64" || fTyStr == "Int16" || fTyStr == "Int8"
						|| fTyStr == "UInt32" || fTyStr == "UInt64" || fTyStr == "UInt16" || fTyStr == "UInt8"
						|| fTyStr == "Int" || fTyStr == "UInt" || fTyStr == "Double" || fTyStr == "Float"
						|| fTyStr == "Bool" || fTyStr == "Void"
						|| (fTyStr.length > 0 && fTyStr.charCodeAt(fTyStr.length - 1) == 63);
					var isLateInit = f.init == null && !f.isStatic && f.mutability == TMVar && !isPrimOrNull && !hasGetter
						&& decl.ctor != null && decl.ctor.body != null && !isFieldAssignedInStmts(decl.ctor.body, f.name);
					if (isLateInit) {
						w.write(resolveAccess(f.visibility, null));
						w.write(" var ");
						w.write(SwiftNameEscape.escape(f.name));
						w.write(": ");
						w.write(fTyStr);
						w.writeln("!");
					} else {
						printField(w, f, null);
					}
				}
				fi = fi + 1;
			}
			if (decl.ctor != null) {
				printInit(w, decl.ctor);
			} else if (!decl.isValueType || access == "public") {
				var uninitFields:Array<TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> = [];
				var ufi = 0;
				while (ufi < decl.fields.length) {
					var uf = decl.fields[ufi];
					if (!uf.isStatic && uf.init == null) {
						var uGetterName = "get_" + uf.name;
						var uHasGetter = false;
						var ugmi = 0;
						while (ugmi < decl.methods.length) {
							if (decl.methods[ugmi].name == uGetterName) {
								uHasGetter = true;
								break;
							}
							ugmi = ugmi + 1;
						}
						if (!uHasGetter) {
							uninitFields.push(uf);
						}
					}
					ufi = ufi + 1;
				}
				if (uninitFields.length > 0) {
					var ctorParams:Array<String> = [];
					var cpi = 0;
					while (cpi < uninitFields.length) {
						var cf = uninitFields[cpi];
						var cfName = SwiftNameEscape.escape(cf.name);
						var escPrefix = switch (cf.ty) {
							case TTyFn(_, _): "@escaping ";
							case TTyNamed(_, ln, _) if (fnTypeAliases.exists(ln)): "@escaping ";
							case _: "";
						};
						ctorParams.push(cfName + ": " + escPrefix + SwiftPrinterType.printType(cf.ty));
						cpi = cpi + 1;
					}
					var initAccess = resolveAccess(decl.visibility, overrideAccess);
					if (initAccess.length > 0) {
						w.write(initAccess);
						w.write(" ");
					}
					w.writeln("init(" + ctorParams.join(", ") + ") {");
					w.withIndent(function() {
						var cai = 0;
						while (cai < uninitFields.length) {
							var af = uninitFields[cai];
							var afName = SwiftNameEscape.escape(af.name);
							w.writeln("self." + afName + " = " + afName);
							cai = cai + 1;
						}
					});
					w.writeln("}");
					var hasStaticNew = false;
					for (smChk in decl.staticMethods) {
						if (smChk.name == "new") {
							hasStaticNew = true;
							break;
						}
					}
					if (hasStaticNew) {
						var unlabParams:Array<String> = [];
						for (cp in ctorParams) {
							unlabParams.push("_ " + cp);
						}
						if (initAccess.length > 0) {
							w.write(initAccess);
							w.write(" ");
						}
						w.writeln("init(" + unlabParams.join(", ") + ") {");
						w.withIndent(function() {
							var cai2 = 0;
							while (cai2 < uninitFields.length) {
								var af2 = uninitFields[cai2];
								var afName2 = SwiftNameEscape.escape(af2.name);
								w.writeln("self." + afName2 + " = " + afName2);
								cai2 = cai2 + 1;
							}
						});
						w.writeln("}");
					}
				}
			}
			var sm = 0;
			while (sm < decl.staticMethods.length) {
				printFunc(w, decl.staticMethods[sm], null, false, false, null);
				sm = sm + 1;
			}
			var mi = 0;
			while (mi < decl.methods.length) {
				if (decl.methods[mi].name == "init") {
					printInit(w, decl.methods[mi]);
				} else {
					printFunc(w, decl.methods[mi], null, false, false, null);
				}
				mi = mi + 1;
			}
		});
		w.writeln("}");
	}

	public static function printInterface(
		w:SourceWriter,
		decl:TInterfaceDecl<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		?overrideAccess:Null<SwiftAccessLevel>
	):Void {
		var access = resolveAccess(decl.visibility, overrideAccess);
		if (access.length > 0) {
			w.write(access);
			w.write(" ");
		}
		w.write("protocol ");
		w.write(decl.name);
		if (decl.superInterfaces.length > 0) {
			w.write(": ");
			var i = 0;
			while (i < decl.superInterfaces.length) {
				if (i > 0) {
					w.write(", ");
				}
				w.write(SwiftPrinterType.printType(decl.superInterfaces[i]));
				i = i + 1;
			}
		}
		w.writeln(" {");
		w.withIndent(function() {
			var protoTpNames = new Map<String, Bool>();
			if (decl.typeParams != null) {
				var tpi = 0;
				while (tpi < decl.typeParams.length) {
					protoTpNames.set(decl.typeParams[tpi].name, true);
					w.writeln("associatedtype " + decl.typeParams[tpi].name);
					tpi = tpi + 1;
				}
			}
			var fi = 0;
			while (fi < decl.fields.length) {
				var f = decl.fields[fi];
				w.write("var ");
				w.write(f.name);
				w.write(": ");
				w.write(SwiftPrinterType.printType(f.ty));
				w.writeln(f.isReadOnly ? " { get }" : " { get set }");
				fi = fi + 1;
			}
			var mi = 0;
			while (mi < decl.methods.length) {
				printProtocolMethod(w, decl.methods[mi], protoTpNames);
				mi = mi + 1;
			}
		});
		w.writeln("}");
	}

	public static function printEnum(
		w:SourceWriter,
		decl:TEnumDecl<SwiftTyExt>,
		?overrideAccess:Null<SwiftAccessLevel>,
		?forceIndirect:Bool
	):Void {
		var access = resolveAccess(decl.visibility, overrideAccess);
		if (access.length > 0) {
			w.write(access);
			w.write(" ");
		}
		if (decl.isIndirect || forceIndirect == true) {
			w.write("indirect ");
		}
		w.write("enum ");
		var enumShortName = decl.name;
		var enumDot = enumShortName.lastIndexOf(".");
		if (enumDot >= 0) enumShortName = enumShortName.substr(enumDot + 1);
		w.write(enumShortName);
		w.write(SwiftPrinterType.printTypeParams(decl.typeParams));
		var isParameterless = decl.typeParams.length == 0
			&& !(decl.isIndirect || forceIndirect == true)
			&& decl.variants.length > 0;
		if (isParameterless) {
			var vi = 0;
			while (vi < decl.variants.length) {
				if (decl.variants[vi].fields.length > 0) {
					isParameterless = false;
					break;
				}
				vi = vi + 1;
			}
		}
		var emitDesc = !brbr.targets.swift.lower.SwiftLowerType.activeBeepFloatRoleMode && decl.name != "WireValue";
		if (decl.name == "WireValue") {
			w.write(": Equatable");
		} else if (isParameterless) {
			w.write(emitDesc ? ": String, CaseIterable, BoringSortedComparable, CustomStringConvertible" : ": String, CaseIterable, BoringSortedComparable");
		} else {
			var enumInherit:Array<String> = [];
			if (isEquatableDecl(enumShortName)) {
				enumInherit.push("Equatable");
			}
			if (emitDesc) {
				enumInherit.push("CustomStringConvertible");
			}
			if (enumInherit.length > 0) {
				w.write(": " + enumInherit.join(", "));
			}
		}
		w.writeln(" {");
		w.withIndent(function() {
			var i = 0;
			while (i < decl.variants.length) {
				var v = decl.variants[i];
				w.write("case ");
				w.write(SwiftNameEscape.escape(v.name));
				if (v.fields.length > 0) {
					w.write("(");
					var j = 0;
					while (j < v.fields.length) {
						if (j > 0) {
							w.write(", ");
						}
						var f = v.fields[j];
						w.write(SwiftPrinterType.printType(f.ty));
						j = j + 1;
					}
					w.write(")");
				}
				w.newline();
				i = i + 1;
			}
			if (isParameterless) {
				var cmpAccess = decl.visibility == TVPublic ? "public " : "";
				w.writeln(cmpAccess + "func boringCompareTo(_ other: Any) -> Int32 {");
				w.withIndent(function() {
					w.writeln("guard let rhs = other as? " + enumShortName + " else { return 0 }");
					w.writeln("let a = Self.allCases.firstIndex(of: self) ?? 0");
					w.writeln("let b = Self.allCases.firstIndex(of: rhs) ?? 0");
					w.writeln("return a < b ? -1 : (a > b ? 1 : 0)");
				});
				w.writeln("}");
			}
			if (emitDesc) {
				var dAccess = decl.visibility == TVPublic ? "public " : "";
				w.writeln(dAccess + "var description: String {");
				w.withIndent(function() {
					w.writeln("switch self {");
					var evi = 0;
					while (evi < decl.variants.length) {
						var ev = decl.variants[evi];
						var evName = SwiftNameEscape.escape(ev.name);
						if (ev.fields.length == 0) {
							w.writeln("case ." + evName + ": return \"" + ev.name + "\"");
						} else {
							var binds:Array<String> = [];
							var parts:Array<String> = [];
							var efj = 0;
							while (efj < ev.fields.length) {
								var ef = ev.fields[efj];
								var bn = "_p" + efj;
								binds.push("let " + bn);
								if (ef.name != null && ef.name.length > 0) {
									parts.push("\"" + ef.name + "=\" + boringToString(" + bn + ")");
								} else {
									parts.push("boringToString(" + bn + ")");
								}
								efj = efj + 1;
							}
							w.writeln("case ." + evName + "(" + binds.join(", ") + "): return \"" + ev.name + "(\" + " + parts.join(" + \", \" + ") + " + \")\"");
						}
						evi = evi + 1;
					}
					w.writeln("}");
				});
				w.writeln("}");
			}
		});
		w.writeln("}");
	}

	public static function printFunc(
		w:SourceWriter,
		fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		?overrideAccess:Null<SwiftAccessLevel>,
		?isThrowing:Bool,
		?isRethrows:Bool,
		?errorDomains:Null<Array<String>>
	):Void {
		var access = resolveAccess(fn.visibility, overrideAccess);
		if (access.length > 0) {
			w.write(access);
			w.write(" ");
		}
		if (fn.isOverride) {
			w.write("override ");
		}
		if (fn.isStatic) {
			w.write("static ");
		}
		w.write("func ");
		w.write(SwiftNameEscape.escape(fn.name));
		w.write(SwiftPrinterType.printTypeParams(fn.typeParams));
		w.write("(");
		var nonEscaping:Null<Array<String>> = null;
		if (fn.isStatic && !fn.isOverride && fn.body != null) {
			for (p in fn.params) {
				if (p.isInout) continue;
				var isFnTy = switch (p.ty) {
					case TTyFn(_, _): true;
					case TTyNamed(_, ln, _): fnTypeAliases.exists(ln);
					case _: false;
				};
				if (isFnTy && isParamOnlyDirectCalled(fn.body, p.name)) {
					if (nonEscaping == null) nonEscaping = [];
					nonEscaping.push(p.name);
				}
			}
		}
		w.write(formatParams(fn.params, true, nonEscaping));
		w.write(")");
		if (fn.isAsync) {
			w.write(" async");
		}
		var effectiveThrowing = isThrowing == true || (fn.body != null && stmtsCanThrow(fn.body));
		if (isRethrows == true) {
			w.write(" rethrows");
		} else if (effectiveThrowing) {
			if (errorDomains != null && errorDomains.length == 1) {
				w.write(" throws(");
				w.write(errorDomains[0]);
				w.write(")");
			} else {
				w.write(" throws");
			}
		}
		if (!isVoidRet(fn.retType)) {
			w.write(" -> ");
			w.write(SwiftPrinterType.printType(fn.retType));
		}
		if (fn.body == null) {
			w.newline();
		} else {
			w.writeln(" {");
			var bodyStmts = fixBareOptionPerceusRet(fn.body, fn.retType);
			var unsignedMap = new Map<String, TType<SwiftTyExt>>();
			bodyStmts = fixUnsignedReaderLocals(bodyStmts, unsignedMap);
			w.withIndent(function() {
				SwiftPrinterStmt.printStmts(w, bodyStmts, !isVoidRet(fn.retType));
			});
			w.writeln("}");
		}
	}

	static function detectUnsignedReaderResultTy(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Null<TType<SwiftTyExt>> {
		return switch (expr.kind) {
			case ECall(TCTMethod(recv, "mapErr"), _):
				detectUnsignedReaderResultTy(recv);
			case ECall(TCTMethod(_, m), args) if (args.length == 0):
				if (m == "u8") CoreAst.uint8Type()
				else if (m == "u16le") TTyScalar(TSUInt16)
				else if (m == "u32le") CoreAst.uint32Type()
				else null;
			case ECall(TCTMethod(_, "u32leAt"), args) if (args.length == 1):
				CoreAst.uint32Type();
			case _: null;
		};
	}

	static function isSignedMatchForUnsigned(ty:TType<SwiftTyExt>, target:TType<SwiftTyExt>):Bool {
		return switch ([ty, target]) {
			case [TTyScalar(TSInt8), TTyScalar(TSUInt8)]: true;
			case [TTyScalar(TSInt16), TTyScalar(TSUInt16)]: true;
			case [TTyScalar(TSInt32), TTyScalar(TSUInt32)]: true;
			case _: false;
		};
	}

	static function unwrapResultOkTempName(expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Null<String> {
		return switch (expr.kind) {
			case ECall(TCTFreeFunc("boringEnumParam_Result_Ok_0", _), [{kind: EIdent(nm)}]): nm;
			case _: null;
		};
	}

	static function fixUnsignedReaderLocals(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		unsignedMap:Map<String, TType<SwiftTyExt>>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
		return [for (st in stmts) switch (st) {
			case SLocal(n, ty, mut, init, sp):
				if (init != null) {
					var readerTy = detectUnsignedReaderResultTy(init);
					if (readerTy != null) {
						var nextTy = switch (ty) {
							case TTyNamed(tp, "BeepResult", args) if (args.length == 2 && isSignedMatchForUnsigned(args[0], readerTy)):
								unsignedMap.set(n, readerTy);
								TTyNamed(tp, "BeepResult", [readerTy, args[1]]);
							case TTyResult(okTy, errTy) if (isSignedMatchForUnsigned(okTy, readerTy)):
								unsignedMap.set(n, readerTy);
								TTyResult(readerTy, errTy);
							case _: ty;
						};
						SLocal(n, nextTy, mut, init, sp);
					} else {
						var srcTry = unwrapResultOkTempName(init);
						if (srcTry != null && unsignedMap.exists(srcTry)) {
							var uTy = unsignedMap.get(srcTry);
							var nextTy = isSignedMatchForUnsigned(ty, uTy) ? uTy : ty;
							SLocal(n, nextTy, mut, init, sp);
						} else {
							st;
						}
					}
				} else {
					st;
				}
			case SBlock(inner, sp):
				SBlock(fixUnsignedReaderLocals(inner, unsignedMap), sp);
			case SIf(c, tb, eb, sp):
				SIf(c, fixUnsignedReaderLocals(tb, unsignedMap), eb != null ? fixUnsignedReaderLocals(eb, unsignedMap) : null, sp);
			case SWhile(c, body, sp):
				SWhile(c, fixUnsignedReaderLocals(body, unsignedMap), sp);
			case SForIter(n, it, body, sp):
				SForIter(n, it, fixUnsignedReaderLocals(body, unsignedMap), sp);
			case SForRange(n, a, b, inc, body, sp):
				SForRange(n, a, b, inc, fixUnsignedReaderLocals(body, unsignedMap), sp);
			case SSwitch(subj, arms, defArm, sp):
				var nextArms = [for (arm in arms) {
					pattern: arm.pattern,
					guard: arm.guard,
					body: fixUnsignedReaderLocals(arm.body, unsignedMap)
				}];
				SSwitch(subj, nextArms, defArm != null ? fixUnsignedReaderLocals(defArm, unsignedMap) : null, sp);
			case _: st;
		}];
	}

	static function fixBareOptionPerceusRet(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		retTy:TType<SwiftTyExt>
	):Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>> {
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
			case SWhile(c, body, sp):
				SWhile(c, fixBareOptionPerceusRet(body, retTy), sp);
			case SForIter(n, it, body, sp):
				SForIter(n, it, fixBareOptionPerceusRet(body, retTy), sp);
			case SForRange(n, a, b, inc, body, sp):
				SForRange(n, a, b, inc, fixBareOptionPerceusRet(body, retTy), sp);
			case SSwitch(subj, arms, defArm, sp):
				var nextArms = [for (arm in arms) {
					pattern: arm.pattern,
					guard: arm.guard,
					body: fixBareOptionPerceusRet(arm.body, retTy)
				}];
				SSwitch(subj, nextArms, defArm != null ? fixBareOptionPerceusRet(defArm, retTy) : null, sp);
			case _: st;
		}];
	}

	static function printDeclExt(
		w:SourceWriter,
		ext:SwiftDeclExt,
		overrideAccess:Null<SwiftAccessLevel>
	):Void {
		switch (ext) {
			case SDAccessControl(level, inner):
				printDeclWithAccess(w, inner, level);
			case SDIndirectEnum(decl):
				printEnum(w, decl, overrideAccess, true);
			case SDExtensionDecl(targetType, protocols, whereClauses, methods):
				w.write("extension ");
				w.write(targetType);
				if (protocols.length > 0) {
					w.write(": ");
					w.write(protocols.join(", "));
				}
				if (whereClauses.length > 0) {
					w.write(" ");
					w.write(SwiftPrinterType.printWhereClauses(whereClauses));
				}
				w.writeln(" {");
				w.withIndent(function() {
					var i = 0;
					while (i < methods.length) {
						printFunc(w, methods[i], overrideAccess, false, false, null);
						i = i + 1;
					}
				});
				w.writeln("}");
			case SDProtocolConformance(typeName, protocolName, methods):
				w.write("extension ");
				w.write(typeName);
				w.write(": ");
				w.write(protocolName);
				w.writeln(" {");
				w.withIndent(function() {
					var i = 0;
					while (i < methods.length) {
						printFunc(w, methods[i], overrideAccess, false, false, null);
						i = i + 1;
					}
				});
				w.writeln("}");
			case SDThrowingFunc(fn, isRethrows, errorDomains):
				printFunc(w, fn, overrideAccess, true, isRethrows, errorDomains);
			case SDHostEdgeHelper(edgeKey, needsSystemPackage, needsFoundationEssentials):
				if (needsSystemPackage) {
					w.writeln("import SystemPackage");
				}
				if (needsFoundationEssentials) {
					w.writeln("import FoundationEssentials");
				}
				w.write("// host-edge: ");
				w.writeln(edgeKey);
		}
	}

	static function isFieldAssignedInStmts(
		stmts:Null<Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>>,
		fieldName:String
	):Bool {
		if (stmts == null) return false;
		for (st in stmts) {
			switch (st) {
				case SAssign(lhs, _, _, _):
					switch (lhs.kind) {
						case EField({kind: EIdent("self")}, n) if (n == fieldName): return true;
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

	static function printField(
		w:SourceWriter,
		field:TField<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		overrideAccess:Null<SwiftAccessLevel>
	):Void {
		var access = resolveAccess(field.visibility, overrideAccess);
		if (access.length > 0) {
			w.write(access);
			w.write(" ");
		}
		if (field.isStatic) {
			w.write("static ");
		}
		var isValueCollection = switch (field.ty) {
			case TTyArray(_, _): true;
			case TTyNullable(TTyArray(_, _)): true;
			case TTyScalar(TSString): !field.isStatic;
			case TTyNamed(name, _, _) if (name == "StringBuf" || name == "std.StringBuf" || name == "BoringStringBuf" || name == "haxe.io.Bytes" || name == "Bytes"): true;
			case _: false;
		};
		var kw = switch (field.mutability) {
			case TMConst: "let";
			case TMLet | TMFinal: isValueCollection ? "var" : "let";
			case TMVar: "var";
		};
		w.write(kw);
		w.write(" ");
		w.write(SwiftNameEscape.escape(field.name));
		w.write(": ");
		w.write(SwiftPrinterType.printType(field.ty));
		if (field.init != null) {
			w.write(" = ");
			w.write(SwiftPrinterExpr.printRootExpr(field.init));
		}
		w.newline();
	}

	static function printInit(
		w:SourceWriter,
		ctor:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>
	):Void {
		var access = resolveAccess(ctor.visibility, null);
		if (access.length > 0) {
			w.write(access);
			w.write(" ");
		}
		w.write("init(");
		w.write(formatParams(ctor.params, true));
		w.write(")");
		if (ctor.body == null) {
			w.newline();
		} else {
			w.writeln(" {");
			w.withIndent(function() {
				SwiftPrinterStmt.printStmts(w, ctor.body);
			});
			w.writeln("}");
		}
	}

	static function printProtocolMethod(
		w:SourceWriter,
		fn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		?excludeTypeParams:Map<String, Bool>
	):Void {
		if (fn.isStatic) {
			w.write("static ");
		}
		w.write("func ");
		w.write(SwiftNameEscape.escape(fn.name));
		var methodTps = fn.typeParams;
		if (excludeTypeParams != null && methodTps != null && methodTps.length > 0) {
			methodTps = methodTps.filter(function(tp) return !excludeTypeParams.exists(tp.name));
		}
		w.write(SwiftPrinterType.printTypeParams(methodTps));
		w.write("(");
		w.write(formatParams(fn.params));
		w.write(")");
		if (fn.isAsync) {
			w.write(" async");
		}
		if (!isVoidRet(fn.retType)) {
			w.write(" -> ");
			w.write(SwiftPrinterType.printType(fn.retType));
		}
		w.newline();
	}

	static function printTestSuite(
		w:SourceWriter,
		name:String,
		helpers:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		staticHelpers:Array<TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		cases:Array<TTestCase<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		overrideAccess:Null<SwiftAccessLevel>
	):Void {
		var access = overrideAccess == null ? "internal" : SwiftPrinterType.printAccessLevel(overrideAccess);
		w.write(access);
		w.write(" enum ");
		w.write(name);
		w.writeln(" {");
		w.withIndent(function() {
			var si = 0;
			while (si < staticHelpers.length) {
				var sh = staticHelpers[si];
				var staticFn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
					name: sh.name,
					visibility: sh.visibility,
					typeParams: sh.typeParams,
					params: sh.params,
					retType: sh.retType,
					body: sh.body,
					isStatic: true,
					isAsync: sh.isAsync,
					isOverride: sh.isOverride,
					span: sh.span
				};
				printFunc(w, staticFn, null, false, false, null);
				si = si + 1;
			}
			var hi = 0;
			while (hi < helpers.length) {
				var h = helpers[hi];
				var helperFn:TFunc<SwiftStmtExt, SwiftExprExt, SwiftTyExt> = {
					name: h.name,
					visibility: h.visibility,
					typeParams: h.typeParams,
					params: h.params,
					retType: h.retType,
					body: h.body,
					isStatic: true,
					isAsync: h.isAsync,
					isOverride: h.isOverride,
					span: h.span
				};
				printFunc(w, helperFn, null, false, false, null);
				hi = hi + 1;
			}
			var ci = 0;
			while (ci < cases.length) {
				var tc = cases[ci];
				if (overrideAccess == SALPublic) {
					w.write("public ");
				}
				w.write("static func ");
				w.write(tc.name);
				w.write("()");
				if (tc.returnsResult) {
					w.write(" throws");
				}
				w.writeln(" {");
				w.withIndent(function() {
					SwiftPrinterStmt.printStmts(w, tc.body);
				});
				w.writeln("}");
				ci = ci + 1;
			}
		});
		w.writeln("}");
	}

	static function formatParams(params:Array<TParam<SwiftTyExt>>, allowDefaultNil:Bool = false, nonEscaping:Null<Array<String>> = null):String {
		var buf = new StringBuf();
		var seenDefault = false;
		var i = 0;
		while (i < params.length) {
			if (i > 0) {
				buf.add(", ");
			}
			var p = params[i];
			if (p.label != null) {
				buf.add(p.label);
				buf.add(" ");
			} else {
				buf.add("_ ");
			}
			buf.add(SwiftNameEscape.escape(p.name));
			buf.add(": ");
			if (p.isInout) {
				buf.add("inout ");
			} else if (nonEscaping == null || nonEscaping.indexOf(p.name) < 0) {
				switch (p.ty) {
					case TTyFn(_, _): buf.add("@escaping ");
					case TTyNamed(_, ln, _) if (fnTypeAliases.exists(ln)): buf.add("@escaping ");
					case _:
				}
			}
			var printedTy = SwiftPrinterType.printType(p.ty);
			buf.add(printedTy);
			if (allowDefaultNil && !p.isInout) {
				var emittedDefault = false;
				if (p.defaultExpr != null) {
					var defStr = printDefaultExpr(p.defaultExpr, p.ty);
					if (defStr != null) {
						buf.add(" = ");
						buf.add(defStr);
						seenDefault = true;
						emittedDefault = true;
					}
				}
				if (!emittedDefault) {
					switch (p.ty) {
						case TTyNullable(_) if (p.isOptional || seenDefault):
							buf.add(" = nil");
							seenDefault = true;
						case _ if (p.isOptional || seenDefault):
							switch (printedTy) {
								case "Int32" | "Int" | "Int64" | "UInt8" | "UInt16" | "UInt32" | "UInt64":
									buf.add(" = 0");
									seenDefault = true;
								case "Double" | "Float":
									buf.add(" = 0.0");
									seenDefault = true;
								case "Bool":
									buf.add(" = false");
									seenDefault = true;
								case "String":
									buf.add(" = \"\"");
									seenDefault = true;
								case _:
							}
						case _:
					}
				}
			}
			i = i + 1;
		}
		return buf.toString();
	}

	static function printDefaultExpr(expr:IrExpr, paramTy:TType<SwiftTyExt>):Null<String> {
		var innerTy = switch (paramTy) {
			case TTyNullable(t): t;
			case _: paramTy;
		};
		return switch (expr.kind) {
			case EConst(ICInt(v)):
				switch (SwiftPrinterType.printType(innerTy)) {
					case "Double" | "Float": Std.string(v) + ".0";
					case _: Std.string(v);
				}
			case EConst(ICFloat(s)):
				s;
			case EConst(ICBool(b)):
				b ? "true" : "false";
			case EConst(ICString(s)):
				"\"" + SwiftPrinterExpr.escapeString(s) + "\"";
			case EConst(ICNull):
				"nil";
			case EUnOp(UONeg, false, operand):
				switch (operand.kind) {
					case EConst(ICInt(_) | ICFloat(_)):
						var inner = printDefaultExpr(operand, paramTy);
						inner != null ? "-" + inner : null;
					case _:
						null;
				}
			case EField(target, member, true):
				switch (target.kind) {
					case ETypeExpr(fullName):
						var dot = fullName.lastIndexOf(".");
						var shortName = dot >= 0 ? fullName.substr(dot + 1) : fullName;
						shortName + "." + SwiftNameEscape.escape(member);
					case _:
						null;
				}
			case _:
				null;
		};
	}

	static function resolveAccess(
		visibility:TVisibility,
		overrideAccess:Null<SwiftAccessLevel>
	):String {
		if (overrideAccess != null) {
			return SwiftPrinterType.printAccessLevel(overrideAccess);
		}
		return switch (visibility) {
			case TVPublic: "public";
			case TVInternal: "internal";
			case TVPrivate: "private";
			case TVPackage: "internal";
		};
	}

	static function isVoidRet(ty:TType<SwiftTyExt>):Bool {
		return switch (ty) {
			case TTyScalar(TSVoid | TSUnit): true;
			case _: false;
		};
	}

	static function printInheritanceType(ty:TType<SwiftTyExt>):String {
		return switch (ty) {
			case TTyExt(STExistential(protocolName)): protocolName;
			case _: SwiftPrinterType.printType(ty);
		};
	}

	static function stmtsCanThrow(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>):Bool {
		var i = 0;
		while (i < stmts.length) {
			if (stmtCanThrow(stmts[i])) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function stmtCanThrow(stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (stmt) {
			case SThrow(_, _): true;
			case SLocal(_, _, _, init, _): init != null && exprCanThrow(init);
			case SAssign(target, _, value, _): exprCanThrow(target) || exprCanThrow(value);
			case SExpr(expr, _): exprCanThrow(expr);
			case SIf(cond, thenBranch, elseBranch, _):
				exprCanThrow(cond) || stmtsCanThrow(thenBranch) || (elseBranch != null && stmtsCanThrow(elseBranch));
			case SWhile(cond, body, _): exprCanThrow(cond) || stmtsCanThrow(body);
			case SDoWhile(body, cond, _): stmtsCanThrow(body) || exprCanThrow(cond);
			case SForIter(_, iter, body, _): exprCanThrow(iter) || stmtsCanThrow(body);
			case SForRange(_, start, end, _, body, _): exprCanThrow(start) || exprCanThrow(end) || stmtsCanThrow(body);
			case SSwitch(subject, arms, defaultArm, _):
				if (exprCanThrow(subject)) return true;
				var i = 0;
				while (i < arms.length) {
					if (stmtsCanThrow(arms[i].body)) return true;
					i = i + 1;
				}
				defaultArm != null && stmtsCanThrow(defaultArm);
			case STryCatch(_, _, catchType, catchBody, finallyBody, _):
				catchType != null || stmtsCanThrow(catchBody) || (finallyBody != null && stmtsCanThrow(finallyBody));
			case SReturn(value, _): value != null && exprCanThrow(value);
			case SBlock(inner, _): stmtsCanThrow(inner);
			case SBreak(_) | SContinue(_) | SComment(_): false;
			case SExt(ext):
				switch (ext) {
					case SSGuardLet(bindings, elseBody):
						var i = 0;
						while (i < bindings.length) {
							if (exprCanThrow(bindings[i].value)) return true;
							i = i + 1;
						}
						stmtsCanThrow(elseBody);
					case SSIfLet(bindings, thenBody, elseBody):
						var i = 0;
						while (i < bindings.length) {
							if (exprCanThrow(bindings[i].value)) return true;
							i = i + 1;
						}
						stmtsCanThrow(thenBody) || (elseBody != null && stmtsCanThrow(elseBody));
					case SSDoCatchTyped(_, clauses):
						var i = 0;
						while (i < clauses.length) {
							var throws = switch (clauses[i]) {
								case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b): stmtsCanThrow(b);
							};
							if (throws) return true;
							i = i + 1;
						}
						false;
					case SSDefer(body): stmtsCanThrow(body);
				};
		};
	}

	static function exprCanThrow(e:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>):Bool {
		return switch (e.kind) {
			case EExt(SETryExpr(STKTrying, _)): true;
			case EExt(SESwiftClosure(_, _, _, _)) | ELambda(_, _, _): false;
			case EField(recv, _): exprCanThrow(recv);
			case EIndex(recv, idx): exprCanThrow(recv) || exprCanThrow(idx);
			case ECall(target, args):
				var tThrows = switch (target) {
					case TCTMethod(recv, _): exprCanThrow(recv);
					case TCTClosure(callee): exprCanThrow(callee);
					case _: false;
				};
				if (tThrows) return true;
				var i = 0;
				while (i < args.length) {
					if (exprCanThrow(args[i])) return true;
					i = i + 1;
				}
				false;
			case EUnary(_, operand): exprCanThrow(operand);
			case EBinary(_, left, right): exprCanThrow(left) || exprCanThrow(right);
			case EArrayLit(elems) | ETupleLit(elems):
				var i = 0;
				while (i < elems.length) {
					if (exprCanThrow(elems[i])) return true;
					i = i + 1;
				}
				false;
			case ERecordLit(_, fields):
				var i = 0;
				while (i < fields.length) {
					if (exprCanThrow(fields[i].value)) return true;
					i = i + 1;
				}
				false;
			case ECond(c, t, f): exprCanThrow(c) || exprCanThrow(t) || exprCanThrow(f);
			case ECast(inner, _, _): exprCanThrow(inner);
			case EBlockExpr(stmts, tail): stmtsCanThrow(stmts) || (tail != null && exprCanThrow(tail));
			case EExt(ext):
				switch (ext) {
					case SELabeledCall(callee, args):
						var tThrows = switch (callee) {
							case TCTMethod(recv, _): exprCanThrow(recv);
							case TCTClosure(c): exprCanThrow(c);
							case _: false;
						};
						if (tThrows) return true;
						var i = 0;
						while (i < args.length) {
							if (exprCanThrow(args[i].value)) return true;
							i = i + 1;
						}
						false;
					case SEInOut(inner) | SEForceUnwrap(inner) | SEOptionalChain(inner, _) | SEIsCheck(inner, _):
						exprCanThrow(inner);
					case SENilCoalesce(l, r): exprCanThrow(l) || exprCanThrow(r);
					case SEStringInterp(_, exprs):
						var i = 0;
						while (i < exprs.length) {
							if (exprCanThrow(exprs[i])) return true;
							i = i + 1;
						}
						false;
					case _: false;
				};
			case _: false;
		};
	}

	static function isParamOnlyDirectCalled(stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>, name:String):Bool {
		var esc = SwiftNameEscape.escape(name);
		return stmtsOnlyDirectCall(stmts, name, esc, false);
	}

	static function stmtsOnlyDirectCall(
		stmts:Array<TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>>,
		name:String,
		esc:String,
		inClosure:Bool
	):Bool {
		for (st in stmts) {
			if (!stmtOnlyDirectCall(st, name, esc, inClosure)) return false;
		}
		return true;
	}

	static function stmtOnlyDirectCall(
		stmt:TStmt<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String,
		esc:String,
		inClosure:Bool
	):Bool {
		return switch (stmt) {
			case SLocal(_, _, _, init, _): init == null || exprOnlyDirectCall(init, name, esc, inClosure);
			case SAssign(target, _, value, _): exprOnlyDirectCall(target, name, esc, inClosure) && exprOnlyDirectCall(value, name, esc, inClosure);
			case SExpr(expr, _): exprOnlyDirectCall(expr, name, esc, inClosure);
			case SIf(cond, thenB, elseB, _):
				exprOnlyDirectCall(cond, name, esc, inClosure)
				&& stmtsOnlyDirectCall(thenB, name, esc, inClosure)
				&& (elseB == null || stmtsOnlyDirectCall(elseB, name, esc, inClosure));
			case SWhile(cond, body, _): exprOnlyDirectCall(cond, name, esc, inClosure) && stmtsOnlyDirectCall(body, name, esc, inClosure);
			case SDoWhile(body, cond, _): stmtsOnlyDirectCall(body, name, esc, inClosure) && exprOnlyDirectCall(cond, name, esc, inClosure);
			case SForIter(_, iter, body, _): exprOnlyDirectCall(iter, name, esc, inClosure) && stmtsOnlyDirectCall(body, name, esc, inClosure);
			case SForRange(_, start, end, _, body, _):
				exprOnlyDirectCall(start, name, esc, inClosure)
				&& exprOnlyDirectCall(end, name, esc, inClosure)
				&& stmtsOnlyDirectCall(body, name, esc, inClosure);
			case SSwitch(subject, arms, defaultArm, _):
				if (!exprOnlyDirectCall(subject, name, esc, inClosure)) return false;
				for (a in arms) {
					if (a.guard != null && !exprOnlyDirectCall(a.guard, name, esc, inClosure)) return false;
					if (!stmtsOnlyDirectCall(a.body, name, esc, inClosure)) return false;
				}
				defaultArm == null || stmtsOnlyDirectCall(defaultArm, name, esc, inClosure);
			case STryCatch(tryBody, _, _, catchBody, finallyBody, _):
				stmtsOnlyDirectCall(tryBody, name, esc, inClosure)
				&& stmtsOnlyDirectCall(catchBody, name, esc, inClosure)
				&& (finallyBody == null || stmtsOnlyDirectCall(finallyBody, name, esc, inClosure));
			case SReturn(value, _): value == null || exprOnlyDirectCall(value, name, esc, inClosure);
			case SThrow(value, _): exprOnlyDirectCall(value, name, esc, inClosure);
			case SBlock(inner, _): stmtsOnlyDirectCall(inner, name, esc, inClosure);
			case SBreak(_) | SContinue(_) | SComment(_): true;
			case SExt(ext):
				switch (ext) {
					case SSGuardLet(bindings, elseBody):
						for (b in bindings) if (!exprOnlyDirectCall(b.value, name, esc, inClosure)) return false;
						stmtsOnlyDirectCall(elseBody, name, esc, inClosure);
					case SSIfLet(bindings, thenBody, elseBody):
						for (b in bindings) if (!exprOnlyDirectCall(b.value, name, esc, inClosure)) return false;
						stmtsOnlyDirectCall(thenBody, name, esc, inClosure)
						&& (elseBody == null || stmtsOnlyDirectCall(elseBody, name, esc, inClosure));
					case SSDoCatchTyped(doBody, clauses):
						if (!stmtsOnlyDirectCall(doBody, name, esc, inClosure)) return false;
						for (c in clauses) {
							var cb = switch (c) {
								case SCCWildcard(b) | SCCBind(_, b) | SCCType(_, _, b) | SCCEnum(_, _, _, b): b;
							};
							if (!stmtsOnlyDirectCall(cb, name, esc, inClosure)) return false;
						}
						true;
					case SSDefer(body): stmtsOnlyDirectCall(body, name, esc, true);
				};
		};
	}

	static function callTargetOnlyDirectCall(
		target:TCallTarget<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String,
		esc:String,
		inClosure:Bool
	):Bool {
		return switch (target) {
			case TCTClosure(callee):
				switch (callee.kind) {
					case EIdent(nm) if (nm == name || nm == esc): !inClosure;
					case _: exprOnlyDirectCall(callee, name, esc, inClosure);
				};
			case TCTMethod(recv, _): exprOnlyDirectCall(recv, name, esc, inClosure);
			case TCTFreeFunc(_, _) | TCTStaticMethod(_, _) | TCTNew(_, _): true;
		};
	}

	static function exprOnlyDirectCall(
		expr:TExpr<SwiftStmtExt, SwiftExprExt, SwiftTyExt>,
		name:String,
		esc:String,
		inClosure:Bool
	):Bool {
		return switch (expr.kind) {
			case EIdent(nm): nm != name && nm != esc;
			case ELit(_) | EQualifiedIdent(_, _): true;
			case EField(recv, _): exprOnlyDirectCall(recv, name, esc, inClosure);
			case EIndex(recv, idx): exprOnlyDirectCall(recv, name, esc, inClosure) && exprOnlyDirectCall(idx, name, esc, inClosure);
			case ECall(target, args):
				if (!callTargetOnlyDirectCall(target, name, esc, inClosure)) return false;
				for (a in args) if (!exprOnlyDirectCall(a, name, esc, inClosure)) return false;
				true;
			case EUnary(_, inner) | ECast(inner, _, _):
				exprOnlyDirectCall(inner, name, esc, inClosure);
			case EBinary(_, l, r): exprOnlyDirectCall(l, name, esc, inClosure) && exprOnlyDirectCall(r, name, esc, inClosure);
			case ECond(c, t, f):
				exprOnlyDirectCall(c, name, esc, inClosure)
				&& exprOnlyDirectCall(t, name, esc, inClosure)
				&& exprOnlyDirectCall(f, name, esc, inClosure);
			case EArrayLit(elems) | ETupleLit(elems):
				for (el in elems) if (!exprOnlyDirectCall(el, name, esc, inClosure)) return false;
				true;
			case ERecordLit(_, fields):
				for (fl in fields) if (!exprOnlyDirectCall(fl.value, name, esc, inClosure)) return false;
				true;
			case ELambda(_, _, body):
				switch (body) {
					case TLBExpr(e): exprOnlyDirectCall(e, name, esc, true);
					case TLBBlock(ss): stmtsOnlyDirectCall(ss, name, esc, true);
				};
			case EBlockExpr(stmts, tail):
				stmtsOnlyDirectCall(stmts, name, esc, inClosure)
				&& (tail == null || exprOnlyDirectCall(tail, name, esc, inClosure));
			case EExt(ext):
				switch (ext) {
					case SELabeledCall(callee, args):
						if (!callTargetOnlyDirectCall(callee, name, esc, inClosure)) return false;
						for (a in args) if (!exprOnlyDirectCall(a.value, name, esc, inClosure)) return false;
						true;
					case SETryExpr(_, inner) | SEInOut(inner) | SEForceUnwrap(inner) | SEOptionalChain(inner, _) | SEIsCheck(inner, _):
						exprOnlyDirectCall(inner, name, esc, inClosure);
					case SENilCoalesce(l, r): exprOnlyDirectCall(l, name, esc, inClosure) && exprOnlyDirectCall(r, name, esc, inClosure);
					case SESwiftClosure(_, _, _, body): stmtsOnlyDirectCall(body, name, esc, true);
					case SEStringInterp(_, exprs):
						for (el in exprs) if (!exprOnlyDirectCall(el, name, esc, inClosure)) return false;
						true;
				};
		};
	}
}

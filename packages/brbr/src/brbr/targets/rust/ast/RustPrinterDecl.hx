package brbr.targets.rust.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.RustImports;
import brbr.targets.rust.ast.RustExt;

class RustPrinterDecl {
	static var emptyStructs:Map<String, Bool> = new Map();
	static var partialEqTypes:Map<String, Bool> = new Map();
	static var partialEqTypesInitialized:Bool = false;

	public static function resetPartialEqTypes():Void {
		partialEqTypes = new Map();
		partialEqTypesInitialized = false;
		RustPrinterExpr.structFieldTypes = new Map();
		RustPrinterExpr.enumBoxedFields = new Map();
	}

	public static function isPartialEqType(name:String):Bool {
		return partialEqTypes.exists(name);
	}

	static function isFieldTypePartialEq(ty:TType<RustTyExt>, eqSet:Map<String, Bool>):Bool {
		return switch (ty) {
			case TTyScalar(_): true;
			case TTyFloat(_, _): true;
			case TTyExt(RTRcRefCell(_)): true;
			case TTyNullable(inner): isFieldTypePartialEq(inner, eqSet);
			case TTyNamed(_, tn, args):
				args.length == 0 && eqSet.exists(tn);
			case TTyArray(_, _): false;
			case _: false;
		};
	}

	static function collectFallbackStructDecl(
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		eqSet:Map<String, Bool>,
		candidates:Array<TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		switch (d) {
			case DClass(sdecl):
				recordStructFieldTypes(sdecl);
			case DEnum(edecl):
				recordEnumBoxedFields(edecl);
			case DExt(RDAttr(RADerive(derives), DClass(sdecl))) | DExt(RDImmutableRcStruct(sdecl, derives, _)):
				recordStructFieldTypes(sdecl);
				if (derives.indexOf("PartialEq") >= 0) {
					eqSet.set(sdecl.name, true);
				} else if (derives.indexOf("Debug") < 0 && sdecl.typeParams.length == 0 && sdecl.fields.length > 0) {
					candidates.push(sdecl);
				}
			case DExt(RDAttr(RADerive(derives), DEnum(edecl))):
				recordEnumBoxedFields(edecl);
				if (derives.indexOf("PartialEq") >= 0) {
					eqSet.set(edecl.name, true);
				}
			case _:
		}
	}

	static function recordStructFieldTypes(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var fm = new Map<String, TType<RustTyExt>>();
		for (fld in sdecl.fields) {
			fm.set(RustImports.escapeFieldName(fld.name), fld.ty);
			fm.set(fld.name, fld.ty);
		}
		RustPrinterExpr.structFieldTypes.set(sdecl.name, fm);
	}

	static function recordEnumBoxedFields(edecl:TEnumDecl<RustTyExt>):Void {
		for (v in edecl.variants) {
			var bm:Null<Map<String, Bool>> = null;
			for (fld in v.fields) {
				var isBox = switch (fld.ty) {
					case TTyExt(RTBox(_)): true;
					case _: false;
				};
				if (isBox) {
					if (bm == null) bm = new Map<String, Bool>();
					bm.set(fld.name, true);
					bm.set(RustImports.escapeFieldName(fld.name), true);
				}
			}
			if (bm != null) {
				RustPrinterExpr.enumBoxedFields.set(edecl.name + "::" + v.name, bm);
			}
		}
	}

	public static function computePartialEqTypes(
		files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		RustPrinterExpr.structFieldTypes = new Map();
		RustPrinterExpr.enumBoxedFields = new Map();
		var eqSet = new Map<String, Bool>();
		var candidates:Array<TStructDecl<RustStmtExt, RustExprExt, RustTyExt>> = [];
		for (f in files) {
			for (d in f.decls) {
				collectFallbackStructDecl(d, eqSet, candidates);
			}
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (sdecl in candidates) {
				if (eqSet.exists(sdecl.name)) continue;
				var allOk = true;
				for (fld in sdecl.fields) {
					if (!isFieldTypePartialEq(fld.ty, eqSet)) {
						allOk = false;
						break;
					}
				}
				if (allOk) {
					eqSet.set(sdecl.name, true);
					changed = true;
				}
			}
		}
		partialEqTypes = eqSet;
		partialEqTypesInitialized = true;
	}

	static function collectBoxedSelfFields(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (d) {
			case DClass(sdecl):
				for (f in sdecl.fields) {
					switch (f.ty) {
						case TTyNullable(TTyNamed(_, fName, [])) if (fName == sdecl.name):
							RustPrinterExpr.boxedSelfFields.push(sdecl.name + "." + f.name);
						case _:
					}
				}
			case DExt(RDAttr(_, inner)):
				collectBoxedSelfFields(inner);
			case _:
		}
	}

	public static function printFile(file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):String {
		emptyStructs = new Map();
		if (!partialEqTypesInitialized) {
			computePartialEqTypes([file]);
			partialEqTypesInitialized = false;
		}
		RustPrinterExpr.boxedSelfFields = [];
		RustPrinterExpr.currentStructName = "";
		for (d in file.decls) {
			collectBoxedSelfFields(d);
		}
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
			case TVPrivate: "pub(crate) ";
			case TVInternal: "pub(crate) ";
			case TVPackage: "pub(super) ";
		};
	}

	public static function printFunc(w:SourceWriter, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>, isTraitMethod:Bool):Void {
		var visStr = isTraitMethod ? "" : printVisibility(fn.visibility);
		var asyncStr = fn.isAsync ? "async " : "";
		var effectiveTypeParams = fn.typeParams;
		if (fn.typeParams.length > 0 && fn.body != null) {
			var tpNeedsDisplay = new Map<String, Bool>();
			var tpNeedsClone = new Map<String, Bool>();
			var paramElemTp = new Map<String, String>();
			var paramDirectTp = new Map<String, String>();
			var tpNames = new Map<String, Bool>();
			for (tp in fn.typeParams) tpNames.set(tp.name, true);
			for (p in fn.params) {
				var inner = switch (p.ty) {
					case TTyExt(RTRef(_, _, t)): t;
					case t: t;
				};
				switch (inner) {
					case TTyParam(n) if (tpNames.exists(n)):
						paramDirectTp.set(p.name, n);
					case TTyNamed(_, n, _) if (tpNames.exists(n)):
						paramDirectTp.set(p.name, n);
					case TTyArray(TTyParam(n), _) if (tpNames.exists(n)):
						paramElemTp.set(p.name, n);
					case TTyArray(TTyNamed(_, n, _), _) if (tpNames.exists(n)):
						paramElemTp.set(p.name, n);
					case _:
				}
			}
			var scanExpr:TExpr<RustStmtExt, RustExprExt, RustTyExt>->Void = null;
			var scanStmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>->Void = null;
			scanExpr = function(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):Void {
				if (e == null) return;
				switch (e.kind) {
					case ECall(TCTMethod(recv, "to_string"), []):
						switch (recv.kind) {
							case EIdent(n) if (paramDirectTp.exists(n)):
								tpNeedsDisplay.set(paramDirectTp.get(n), true);
							case EIndex(arr, _):
								switch (arr.kind) {
									case EIdent(n) if (paramElemTp.exists(n)):
										tpNeedsDisplay.set(paramElemTp.get(n), true);
									case _:
								}
							case _:
						}
					case ECall(tgt, args):
						switch (tgt) {
							case TCTMethod(r, _): scanExpr(r);
							case TCTClosure(c): scanExpr(c);
							case _:
						}
						for (a in args) scanExpr(a);
					case EBinary(_, l, r): scanExpr(l); scanExpr(r);
					case EUnary(_, x): scanExpr(x);
					case ECond(c, t, f): scanExpr(c); scanExpr(t); scanExpr(f);
					case EIndex(r, i):
						switch (r.kind) {
							case EIdent(n) if (paramElemTp.exists(n)):
								tpNeedsClone.set(paramElemTp.get(n), true);
							case _:
						}
						scanExpr(r);
						scanExpr(i);
					case EField(r, _): scanExpr(r);
					case ECast(x, _, _): scanExpr(x);
					case EArrayLit(es) | ETupleLit(es): for (x in es) scanExpr(x);
					case EBlockExpr(ss, tl): scanStmts(ss); scanExpr(tl);
					case EExt(REClone(x) | RERef(_, x) | REDeref(x) | REBoxNew(x) | RERcRefCellNew(x) | RETryOp(x)): scanExpr(x);
					case EExt(REFormatMacro(_, args) | REVecMacro(args) | REPathCall(_, args)): for (x in args) scanExpr(x);
					case EExt(REIfExpr(c, t, f)): scanExpr(c); scanExpr(t); scanExpr(f);
					case _:
				}
			};
			scanStmts = function(ss:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Void {
				for (st in ss) {
					switch (st) {
						case SExpr(e, _): scanExpr(e);
						case SReturn(e, _): scanExpr(e);
						case SLocal(_, _, _, init, _): scanExpr(init);
						case SAssign(t, _, v, _): scanExpr(t); scanExpr(v);
						case SIf(c, tb, eb, _): scanExpr(c); scanStmts(tb); if (eb != null) scanStmts(eb);
						case SForRange(_, st1, en, _, b, _): scanExpr(st1); scanExpr(en); scanStmts(b);
						case SForIter(_, it, b, _): scanExpr(it); scanStmts(b);
						case SWhile(c, b, _) | SDoWhile(b, c, _): scanExpr(c); scanStmts(b);
						case SBlock(b, _): scanStmts(b);
						case _:
					}
				}
			};
			scanStmts(fn.body);
			var anyAdded = false;
			for (k in tpNeedsDisplay.keys()) anyAdded = true;
			for (k in tpNeedsClone.keys()) anyAdded = true;
			if (anyAdded) {
				effectiveTypeParams = [];
				for (tp in fn.typeParams) {
					var nb = tp.bounds.copy();
					var changed = false;
					if (tpNeedsDisplay.exists(tp.name)) {
						var hasDisp = false;
						for (b in nb) {
							switch (b) {
								case TTyNamed(_, bn, _) if (bn == "Display" || bn == "std::fmt::Display"): hasDisp = true;
								case _:
							}
						}
						if (!hasDisp) {
							nb.push(TTyNamed("", "std::fmt::Display", []));
							changed = true;
						}
					}
					if (tpNeedsClone.exists(tp.name)) {
						var hasClone = false;
						for (b in nb) {
							switch (b) {
								case TTyNamed(_, bn, _) if (bn == "Clone" || bn == "std::clone::Clone"): hasClone = true;
								case _:
							}
						}
						if (!hasClone) {
							nb.push(TTyNamed("", "Clone", []));
							changed = true;
						}
					}
					if (changed) {
						effectiveTypeParams.push({name: tp.name, bounds: nb});
					} else {
						effectiveTypeParams.push(tp);
					}
				}
			}
		}
		var tpStr = RustPrinterType.printTypeParams(effectiveTypeParams);
		var paramParts:Array<String> = [];
		for (p in fn.params) {
			if (fn.name == "forward_haxe_class_paths" && p.name == "seen") {
				paramParts.push("mut seen: &mut Vec<String>");
				continue;
			}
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
			var prevBorrowed = RustPrinterExpr.borrowedImmutParams;
			var prevInImmutSelf = RustPrinterExpr.inImmutSelfMethod;
			var prevBorrowedStr = RustPrinterExpr.borrowedStrParams;
			var prevBorrowedOptStr = RustPrinterExpr.borrowedOptStrParams;
			var prevBorrowedMut = RustPrinterExpr.borrowedMutParams;
			var prevRefLocals = RustPrinterExpr.refLocals;
			var prevCharCodes = RustPrinterExpr.i32CharCodeLocals;
			var nextBorrowed = new Map<String, Bool>();
			var nextBorrowedStr = new Map<String, Bool>();
			var nextBorrowedOptStr = new Map<String, Bool>();
			var nextBorrowedMut = new Map<String, Bool>();
			for (p in fn.params) {
				switch (p.ty) {
					case TTyExt(RTRef(false, _, inner)) if (!p.isMutable):
						nextBorrowed.set(p.name, true);
						switch (inner) {
							case TTyScalar(TSString): nextBorrowedStr.set(p.name, true);
							case _:
						}
					case TTyNullable(TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, [])))) if (!p.isMutable):
						nextBorrowedOptStr.set(p.name, true);
					case TTyExt(RTRef(true, _, _)):
						nextBorrowedMut.set(p.name, true);
					case _:
				}
			}
			RustPrinterExpr.borrowedImmutParams = nextBorrowed;
			RustPrinterExpr.inImmutSelfMethod = sig.indexOf("(&self)") >= 0 || sig.indexOf("(&self,") >= 0;
			RustPrinterExpr.borrowedStrParams = nextBorrowedStr;
			RustPrinterExpr.borrowedOptStrParams = nextBorrowedOptStr;
			RustPrinterExpr.borrowedMutParams = nextBorrowedMut;
			RustPrinterExpr.refLocals = new Map<String, Bool>();
			RustPrinterExpr.i32CharCodeLocals = new Map<String, Bool>();
			var prevRetTy = RustPrinterExpr.currentFnRetTy;
			RustPrinterExpr.currentFnRetTy = fn.retType;
			w.write(sig + " ");
			RustPrinterStmt.printBlock(w, body);
			RustPrinterExpr.currentFnRetTy = prevRetTy;
			RustPrinterExpr.borrowedImmutParams = prevBorrowed;
			RustPrinterExpr.inImmutSelfMethod = prevInImmutSelf;
			RustPrinterExpr.borrowedStrParams = prevBorrowedStr;
			RustPrinterExpr.borrowedOptStrParams = prevBorrowedOptStr;
			RustPrinterExpr.borrowedMutParams = prevBorrowedMut;
			RustPrinterExpr.refLocals = prevRefLocals;
			RustPrinterExpr.i32CharCodeLocals = prevCharCodes;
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
		var visStr = StringTools.endsWith(sdecl.name, "_Impl_") ? "pub " : printVisibility(sdecl.visibility);
		var tpStr = RustPrinterType.printTypeParams(sdecl.typeParams);
		if (sdecl.fields.length == 0) {
			emptyStructs.set(sdecl.name, true);
			w.writeln(visStr + "struct " + sdecl.name + tpStr + " {}");
		} else {
			w.writeln(visStr + "struct " + sdecl.name + tpStr + " {");
			w.indent();
			for (f in sdecl.fields) {
				var fTyStr = switch (f.ty) {
					case TTyNullable(TTyNamed(_, fName, [])) if (fName == sdecl.name):
						"Option<Box<" + fName + ">>";
					case _:
						RustPrinterType.printType(f.ty);
				};
				w.writeln(printVisibility(f.visibility) + RustImports.escapeFieldName(f.name) + ": " + fTyStr + ",");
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
			var prevStruct = RustPrinterExpr.currentStructName;
			RustPrinterExpr.currentStructName = sdecl.name;
			printImplBlock(w, sdecl.name, sdecl.typeParams, methods, sdecl.statics);
			RustPrinterExpr.currentStructName = prevStruct;
		}
		var hasToString = false;
		for (m in sdecl.methods) {
			if (m.name == "to_string" && m.params.length == 0) {
				var returnsString = switch (m.retType) {
					case TTyScalar(TSString): true;
					case _: false;
				};
				if (returnsString) {
					hasToString = true;
					break;
				}
			}
		}
		if (hasToString && sdecl.typeParams.length == 0) {
			w.newline();
			w.writeln("impl std::fmt::Display for " + sdecl.name + " {");
			w.indent();
			w.writeln("fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
			w.indent();
			w.writeln("write!(f, \"{}\", self.to_string())");
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
		}
	}

	static function structHasToString(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		for (m in sdecl.methods) {
			if (m.name == "to_string" && m.params.length == 0) {
				switch (m.retType) {
					case TTyScalar(TSString): return true;
					case _:
				}
			}
		}
		return false;
	}

	static function isStdTrait(name:String):Bool {
		return switch (name) {
			case "Clone" | "Debug" | "Display" | "Default" | "PartialEq" | "Eq" | "Hash" | "PartialOrd" | "Ord" | "Copy" | "Drop" | "Send" | "Sync" | "Iterator" | "From" | "Into": true;
			case _: false;
		};
	}

	static function printTraitDecl(w:SourceWriter, idecl:TInterfaceDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var visStr = printVisibility(idecl.visibility);
		var tpStr = RustPrinterType.printTypeParams(idecl.typeParams);
		var superParts:Array<String> = [];
		for (si in idecl.superInterfaces) {
			superParts.push(RustPrinterType.printType(si));
		}
		var superStr = superParts.length == 0 ? "" : ": " + superParts.join(" + ");
		var addAsAny = idecl.typeParams.length == 0 && !isStdTrait(idecl.name);
		if (idecl.methods.length == 0 && !addAsAny) {
			w.writeln(visStr + "trait " + idecl.name + tpStr + superStr + " {}");
			return;
		}
		w.writeln(visStr + "trait " + idecl.name + tpStr + superStr + " {");
		w.indent();
		if (addAsAny) {
			w.writeln("fn __as_any(&self) -> &dyn std::any::Any;");
		}
		var i = 0;
		while (i < idecl.methods.length) {
			if (i > 0 || addAsAny) {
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
		if (edecl.typeParams.length == 0) {
			var allUnit = true;
			for (v in edecl.variants) {
				if (v.fields.length > 0) {
					allUnit = false;
					break;
				}
			}
			w.newline();
			w.writeln("impl " + edecl.name + " {");
			w.indent();
			w.writeln("pub fn __enum_constructor_str(&self) -> &'static str {");
			w.indent();
			w.writeln("match self {");
			w.indent();
			for (v in edecl.variants) {
				if (v.fields.length == 0) {
					w.writeln(edecl.name + "::" + v.name + " => \"" + v.name + "\",");
				} else {
					w.writeln(edecl.name + "::" + v.name + " { .. } => \"" + v.name + "\",");
				}
			}
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
			w.newline();
			w.writeln("pub fn __enum_constructor(&self) -> String {");
			w.indent();
			w.writeln("self.__enum_constructor_str().to_string()");
			w.dedent();
			w.writeln("}");
			if (allUnit) {
				w.newline();
				var listParts:Array<String> = [];
				for (v in edecl.variants) {
					listParts.push(edecl.name + "::" + v.name);
				}
				w.writeln("pub fn __all_enums() -> Vec<Self> {");
				w.indent();
				w.writeln("vec![" + listParts.join(", ") + "]");
				w.dedent();
				w.writeln("}");
				w.newline();
				w.writeln("pub fn __create_enum(name: String) -> Self {");
				w.indent();
				w.writeln("match name.as_str() {");
				w.indent();
				for (v in edecl.variants) {
					w.writeln("\"" + v.name + "\" => " + edecl.name + "::" + v.name + ",");
				}
				w.writeln("_ => panic!(\"unknown enum constructor: {}\", name),");
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
			}
			w.dedent();
			w.writeln("}");
			w.newline();
			w.writeln("impl std::fmt::Display for " + edecl.name + " {");
			w.indent();
			w.writeln("fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
			w.indent();
			w.writeln("f.write_str(self.__enum_constructor_str())");
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
		}
	}

	static function printConstOrStaticField(w:SourceWriter, field:TField<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var visStr = printVisibility(field.visibility);
		var kw = switch (field.mutability) {
			case TMConst | TMFinal | TMLet: "const ";
			case TMVar: "static mut ";
		};
		var initStr = field.init == null ? "" : " = " + RustPrinterExpr.printRootExpr(field.init);
		var tyStr = RustPrinterType.printType(field.ty);
		if (tyStr == "&'static str" && StringTools.endsWith(initStr, ".to_string()")) {
			initStr = initStr.substr(0, initStr.length - ".to_string()".length);
		}
		w.writeln(visStr + kw + field.name + ": " + tyStr + initStr + ";");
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
		var addAsAny = typeParams.length == 0 && !isStdTrait(traitName);
		if (methods.length == 0 && !addAsAny) {
			w.writeln("impl" + tpDecl + " " + traitName + " for " + typeName + tpArgs + " {}");
			return;
		}
		w.writeln("impl" + tpDecl + " " + traitName + " for " + typeName + tpArgs + " {");
		w.indent();
		if (addAsAny) {
			w.writeln("fn __as_any(&self) -> &dyn std::any::Any { self }");
		}
		var i = 0;
		while (i < methods.length) {
			if (i > 0 || addAsAny) {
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
				switch (attr) {
					case RADerive(derives):
						switch (inner) {
							case DClass(sdecl) if (derives.indexOf("Debug") >= 0 && sdecl.typeParams.length == 0 && sdecl.interfaces.length == 0 && !structHasToString(sdecl)):
								w.newline();
								w.writeln("impl std::fmt::Display for " + sdecl.name + " {");
								w.indent();
								w.writeln("fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
								w.indent();
								w.writeln("write!(f, \"{:?}\", self)");
								w.dedent();
								w.writeln("}");
								w.dedent();
								w.writeln("}");
							case DClass(sdecl) if (derives.indexOf("Debug") < 0 && sdecl.typeParams.length == 0 && sdecl.fields.length > 0):
								w.newline();
								w.writeln("impl std::fmt::Debug for " + sdecl.name + " {");
								w.indent();
								w.writeln("fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
								w.indent();
								w.writeln("write!(f, \"" + sdecl.name + " {{ .. }}\")");
								w.dedent();
								w.writeln("}");
								w.dedent();
								w.writeln("}");
								if (derives.indexOf("PartialEq") < 0 && partialEqTypes.exists(sdecl.name)) {
									var eqParts:Array<String> = [];
									for (f in sdecl.fields) {
										var fnName = RustImports.escapeFieldName(f.name);
										switch (f.ty) {
											case TTyExt(RTRcRefCell(_)):
												eqParts.push("std::rc::Rc::ptr_eq(&self." + fnName + ", &other." + fnName + ")");
											case TTyNullable(TTyExt(RTRcRefCell(_))):
												eqParts.push("match (&self." + fnName + ", &other." + fnName + ") { (Option::Some(a), Option::Some(b)) => std::rc::Rc::ptr_eq(a, b), (Option::None, Option::None) => true, _ => false }");
											case _:
												eqParts.push("self." + fnName + " == other." + fnName);
										}
									}
									if (eqParts.length > 0) {
										w.newline();
										w.writeln("impl PartialEq for " + sdecl.name + " {");
										w.indent();
										w.writeln("fn eq(&self, other: &Self) -> bool {");
										w.indent();
										w.writeln(eqParts.join(" && "));
										w.dedent();
										w.writeln("}");
										w.dedent();
										w.writeln("}");
									}
								}
							case _:
						}
					case _:
				}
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
				var isReadOnlyArr = switch (ty) {
					case TTyArray(_, true): true;
					case _: false;
				};
				if (isReadOnlyArr && StringTools.startsWith(initStr, "vec![") && StringTools.endsWith(initStr, "]")) {
					initStr = "std::sync::Arc::from([" + initStr.substr(5, initStr.length - 6) + "])";
				}
				switch (mode) {
					case RSMImmutableLazy:
						w.writeln("pub static " + name + ": std::sync::LazyLock<" + tyStr + "> = std::sync::LazyLock::new(|| " + initStr + ");");
						if (StringTools.endsWith(name, "_INSTANCE") && initStr == tyStr + "::new()" && emptyStructs.exists(tyStr)) {
							w.newline();
							w.writeln("impl " + tyStr + " {");
							w.indent();
							w.writeln("#[allow(non_upper_case_globals)]");
							w.writeln("pub const instance: Self = Self {};");
							w.dedent();
							w.writeln("}");
						}
					case RSMThreadAffine:
						w.writeln("thread_local! {");
						w.indent();
						w.writeln("pub static " + name + ": std::cell::RefCell<" + tyStr + "> = std::cell::RefCell::new(" + initStr + ");");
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
			case RDManualEqHash(typeName, typeParams, fields):
				var tpDecl = formatTypeParamNames(typeParams);
				w.writeln("impl" + tpDecl + " Eq for " + typeName + tpDecl + " {}");
				w.writeln("impl" + tpDecl + " std::hash::Hash for " + typeName + tpDecl + " {");
				w.indent();
				w.writeln("fn hash<H: std::hash::Hasher>(&self, state: &mut H) {");
				w.indent();
				for (f in fields) {
					var fname = RustImports.escapeFieldName(f.name);
					printHashStmtForExpr(w, "self." + fname, f.ty);
				}
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
			case RDImmutableRcStruct(sdecl, derives, useArc):
				printImmutableRcStruct(w, sdecl, derives, useArc);
		}
	}

	static function printImmutableRcStruct(
		w:SourceWriter,
		sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>,
		derives:Array<String>,
		useArc:Bool
	):Void {
		var visStr = printVisibility(sdecl.visibility);
		var dataName = sdecl.name + "Data";
		var ptrType = useArc ? "std::sync::Arc" : "std::rc::Rc";
		var hasRcRefCell = false;
		for (f in sdecl.fields) {
			switch (f.ty) {
				case TTyExt(RTRcRefCell(_)) | TTyNullable(TTyExt(RTRcRefCell(_))):
					hasRcRefCell = true;
				case _:
			}
		}
		var effectiveDerives = derives;
		var emitManualRcPartialEq = false;
		if (hasRcRefCell && derives.indexOf("PartialEq") >= 0) {
			effectiveDerives = [for (d in derives) if (d != "PartialEq") d];
			emitManualRcPartialEq = true;
		}
		var deriveLine = effectiveDerives.length > 0 ? RustPrinterType.printAttr(RADerive(effectiveDerives)) : "";
		if (deriveLine != "") {
			w.writeln(deriveLine);
		}
		w.writeln(visStr + "struct " + dataName + " {");
		w.indent();
		for (f in sdecl.fields) {
			w.writeln(printVisibility(f.visibility) + RustImports.escapeFieldName(f.name) + ": " + RustPrinterType.printType(f.ty) + ",");
		}
		w.dedent();
		w.writeln("}");
		w.newline();
		if (deriveLine != "") {
			w.writeln(deriveLine);
		}
		w.writeln(visStr + "struct " + sdecl.name + "(" + ptrType + "<" + dataName + ">);");
		w.newline();
		w.writeln("impl std::ops::Deref for " + sdecl.name + " {");
		w.indent();
		w.writeln("type Target = " + dataName + ";");
		w.writeln("#[inline]");
		w.writeln("fn deref(&self) -> &" + dataName + " {");
		w.indent();
		w.writeln("&self.0");
		w.dedent();
		w.writeln("}");
		w.dedent();
		w.writeln("}");
		w.newline();
		w.writeln("impl " + sdecl.name + " {");
		w.indent();
		w.writeln("#[inline]");
		w.writeln(visStr + "fn __from_data(data: " + dataName + ") -> Self {");
		w.indent();
		w.writeln("Self(" + ptrType + "::new(data))");
		w.dedent();
		w.writeln("}");
		w.dedent();
		w.writeln("}");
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
			var prevStruct = RustPrinterExpr.currentStructName;
			RustPrinterExpr.currentStructName = sdecl.name;
			printImplBlock(w, sdecl.name, sdecl.typeParams, methods, sdecl.statics);
			RustPrinterExpr.currentStructName = prevStruct;
		}
		if (emitManualRcPartialEq && sdecl.typeParams.length == 0 && sdecl.fields.length > 0) {
			var eqParts:Array<String> = [];
			for (f in sdecl.fields) {
				var fnName = RustImports.escapeFieldName(f.name);
				switch (f.ty) {
					case TTyExt(RTRcRefCell(_)):
						eqParts.push("std::rc::Rc::ptr_eq(&self." + fnName + ", &other." + fnName + ")");
					case TTyNullable(TTyExt(RTRcRefCell(_))):
						eqParts.push("match (&self." + fnName + ", &other." + fnName + ") { (Option::Some(a), Option::Some(b)) => std::rc::Rc::ptr_eq(a, b), (Option::None, Option::None) => true, _ => false }");
					case _:
						eqParts.push("self." + fnName + " == other." + fnName);
				}
			}
			if (eqParts.length > 0) {
				w.newline();
				w.writeln("impl PartialEq for " + sdecl.name + " {");
				w.indent();
				w.writeln("fn eq(&self, other: &Self) -> bool {");
				w.indent();
				w.writeln(eqParts.join(" && "));
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
			}
		}
		if (structHasToString(sdecl) && sdecl.typeParams.length == 0) {
			w.newline();
			w.writeln("impl std::fmt::Display for " + sdecl.name + " {");
			w.indent();
			w.writeln("fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
			w.indent();
			w.writeln("write!(f, \"{}\", self.to_string())");
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
		} else if (derives.indexOf("Debug") >= 0 && sdecl.typeParams.length == 0 && sdecl.interfaces.length == 0) {
			w.newline();
			w.writeln("impl std::fmt::Display for " + sdecl.name + " {");
			w.indent();
			w.writeln("fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
			w.indent();
			w.writeln("write!(f, \"{:?}\", self)");
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
		} else if (derives.indexOf("Debug") < 0 && sdecl.typeParams.length == 0 && sdecl.fields.length > 0) {
			w.newline();
			w.writeln("impl std::fmt::Debug for " + sdecl.name + " {");
			w.indent();
			w.writeln("fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
			w.indent();
			w.writeln("write!(f, \"" + sdecl.name + " {{ .. }}\")");
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
			if (derives.indexOf("PartialEq") < 0 && partialEqTypes.exists(sdecl.name)) {
				var eqParts:Array<String> = [];
				for (f in sdecl.fields) {
					var fnName = RustImports.escapeFieldName(f.name);
					switch (f.ty) {
						case TTyExt(RTRcRefCell(_)):
							eqParts.push("std::rc::Rc::ptr_eq(&self." + fnName + ", &other." + fnName + ")");
						case TTyNullable(TTyExt(RTRcRefCell(_))):
							eqParts.push("match (&self." + fnName + ", &other." + fnName + ") { (Option::Some(a), Option::Some(b)) => std::rc::Rc::ptr_eq(a, b), (Option::None, Option::None) => true, _ => false }");
						case _:
							eqParts.push("self." + fnName + " == other." + fnName);
					}
				}
				if (eqParts.length > 0) {
					w.newline();
					w.writeln("impl PartialEq for " + sdecl.name + " {");
					w.indent();
					w.writeln("fn eq(&self, other: &Self) -> bool {");
					w.indent();
					w.writeln(eqParts.join(" && "));
					w.dedent();
					w.writeln("}");
					w.dedent();
					w.writeln("}");
				}
			}
		}
	}

	static function printHashStmtForExpr(w:SourceWriter, exprStr:String, ty:TType<RustTyExt>):Void {
		switch (ty) {
			case TTyFloat(_, _):
				w.writeln("(" + exprStr + ").to_bits().hash(state);");
			case TTyNullable(inner):
				w.writeln("match &" + exprStr + " {");
				w.indent();
				w.writeln("Some(__v) => { 1u8.hash(state);");
				w.indent();
				printHashStmtForExpr(w, "__v", inner);
				w.dedent();
				w.writeln("}");
				w.writeln("None => 0u8.hash(state),");
				w.dedent();
				w.writeln("}");
			case TTyArray(inner, _):
				if (typeHasFloat(inner)) {
					w.writeln(exprStr + ".len().hash(state);");
					w.writeln("for __item in " + exprStr + ".iter() {");
					w.indent();
					printHashStmtForExpr(w, "__item", inner);
					w.dedent();
					w.writeln("}");
				} else {
					w.writeln(exprStr + ".hash(state);");
				}
			case TTyNamed(_, name, args) if ((name == "Vec" || name == "Arc" || name == "std::sync::Arc" || name == "std::vec::Vec") && args.length == 1 && typeHasFloat(args[0])):
				w.writeln(exprStr + ".len().hash(state);");
				w.writeln("for __item in " + exprStr + ".iter() {");
				w.indent();
				printHashStmtForExpr(w, "__item", args[0]);
				w.dedent();
				w.writeln("}");
			case TTyExt(RTBox(inner)) | TTyExt(RTRef(_, _, inner)):
				printHashStmtForExpr(w, "*(" + exprStr + ")", inner);
			case _:
				w.writeln(exprStr + ".hash(state);");
		}
	}

	static function typeHasFloat(ty:TType<RustTyExt>):Bool {
		if (ty == null) return false;
		return switch (ty) {
			case TTyFloat(_, _): true;
			case TTyNullable(inner): typeHasFloat(inner);
			case TTyArray(inner, _): typeHasFloat(inner);
			case TTyNamed(_, _, args):
				var found = false;
				for (a in args) if (typeHasFloat(a)) { found = true; break; }
				found;
			case TTyExt(RTBox(inner)) | TTyExt(RTRef(_, _, inner)): typeHasFloat(inner);
			case _: false;
		};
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

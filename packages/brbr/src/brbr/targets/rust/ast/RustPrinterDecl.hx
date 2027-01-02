package brbr.targets.rust.ast;

import brbr.printer.SourceWriter;
import brbr.tast.CoreAst;
import brbr.targets.rust.RustImports;
import brbr.targets.rust.ast.RustExt;
import brbr.targets.rust.ast.RustPrintContext;

class RustPrinterDecl {

	public static function resetPartialEqTypes(ctx:RustPrintContext):Void {
		ctx.partialEqTypes = new Map();
		ctx.partialEqTypesInitialized = false;
		ctx.displayTypes = new Map();
		ctx.defaultTypes = new Map();
		ctx.structFieldTypes = new Map();
		ctx.enumVariantCounts = new Map();
		ctx.enumBoxedFields = new Map();
		ctx.enumFieldTypes = new Map();
		ctx.enumBoxedFieldNullable = new Map();
		ctx.boxedSelfFields = [];
		ctx.boxedFieldNullable = new Map();
	}

	public static function isPartialEqType(ctx:RustPrintContext, name:String):Bool {
		return ctx.partialEqTypes.exists(name);
	}

	static function isFieldTypeDisplayable(ty:TType<RustTyExt>, displaySet:Map<String, Bool>):Bool {
		return switch (ty) {
			case TTyScalar(TSBool | TSInt8 | TSInt16 | TSInt32 | TSInt64 | TSUInt8 | TSUInt16 | TSUInt32 | TSUInt64 | TSString | TSChar):
				true;
			case TTyFloat(_, _):
				true;
			case TTyNamed(_, tn, args):
				args.length == 0 && (tn == "ArithErr" || tn == "JsonError" || displaySet.exists(tn));
			case _:
				false;
		};
	}

	static function isFieldTypePartialEq(ty:TType<RustTyExt>, eqSet:Map<String, Bool>, ?aliases:Map<String, TType<RustTyExt>>):Bool {
		return switch (ty) {
			case TTyScalar(_): true;
			case TTyFloat(_, _): true;
			case TTyExt(RTRcRefCell(inner)): isFieldTypePartialEq(inner, eqSet, aliases);
			case TTyExt(RTBox(inner)): isFieldTypePartialEq(inner, eqSet, aliases);
			case TTyNullable(inner): isFieldTypePartialEq(inner, eqSet, aliases);
			case TTyTuple(elems):
				for (el in elems) {
					if (!isFieldTypePartialEq(el, eqSet, aliases)) return false;
				}
				true;
			case TTyNamed(_, tn, args):
				if ((tn == "HashMap" || tn == "std::collections::HashMap" || tn == "BoringOrderedMap" || tn == "crate::boring_rt::BoringOrderedMap") && args.length == 2) {
					return isFieldTypePartialEq(args[0], eqSet, aliases) && isFieldTypePartialEq(args[1], eqSet, aliases);
				}
				if (args.length != 0) return false;
				if (eqSet.exists(tn)) return true;
				if (aliases != null && aliases.exists(tn)) {
					return isFieldTypePartialEq(aliases.get(tn), eqSet, aliases);
				}
				false;
			case TTyArray(elem, _): isFieldTypePartialEq(elem, eqSet, aliases);
			case _: false;
		};
	}

	static function collectFallbackStructDecl(ctx:RustPrintContext, 
		d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>,
		eqSet:Map<String, Bool>,
		candidates:Array<TStructDecl<RustStmtExt, RustExprExt, RustTyExt>>,
		displaySet:Map<String, Bool>
	):Void {
		switch (d) {
			case DClass(sdecl):
				recordStructFieldTypes(ctx, sdecl);
				if (sdecl.typeParams.length == 0 && structHasToString(sdecl)) {
					displaySet.set(sdecl.name, true);
				}
			case DEnum(edecl):
				recordEnumBoxedFields(ctx, edecl);
				if (edecl.typeParams.length == 0 && edecl.variants.length > 0) {
					displaySet.set(edecl.name, true);
					if (isAllUnitEnum(edecl)) ctx.defaultTypes.set(edecl.name, true);
				}
			case DExt(RDAttr(RADerive(derives), DClass(sdecl))) | DExt(RDImmutableRcStruct(sdecl, derives, _)):
				recordStructFieldTypes(ctx, sdecl);
				if (sdecl.typeParams.length == 0 && ((derives.indexOf("Debug") >= 0 && (sdecl.interfaces.length == 0 || (ctx.emitBeepEnumImpl && !structHasDisplayInterface(sdecl)))) || structHasToString(sdecl))) {
					displaySet.set(sdecl.name, true);
				}
				if (sdecl.typeParams.length == 0 && derives.indexOf("Default") >= 0) {
					ctx.defaultTypes.set(sdecl.name, true);
				}
				if (sdecl.typeParams.length == 0 && derives.indexOf("Copy") >= 0) {
					var copyKey = (sdecl.fullName != null && sdecl.fullName != "") ? sdecl.fullName : sdecl.name;
					ctx.copyTypes.set(copyKey, true);
				}
				if (derives.indexOf("PartialEq") >= 0) {
					eqSet.set(sdecl.name, true);
				} else if (derives.indexOf("Debug") < 0 && sdecl.typeParams.length == 0 && sdecl.fields.length > 0) {
					candidates.push(sdecl);
				}
			case DExt(RDAttr(RADerive(derives), DEnum(edecl))):
				recordEnumBoxedFields(ctx, edecl);
				if (edecl.typeParams.length == 0 && edecl.variants.length > 0) {
					displaySet.set(edecl.name, true);
					if (isAllUnitEnum(edecl)) ctx.defaultTypes.set(edecl.name, true);
				}
				if (edecl.typeParams.length == 0 && derives.indexOf("Copy") >= 0) {
					var copyKey = (edecl.fullName != null && edecl.fullName != "") ? edecl.fullName : edecl.name;
					ctx.copyTypes.set(copyKey, true);
				}
				if (derives.indexOf("PartialEq") >= 0) {
					eqSet.set(edecl.name, true);
				}
			case _:
		}
	}

	static function isAllUnitEnum(edecl:TEnumDecl<RustTyExt>):Bool {
		if (edecl.variants.length == 0) return false;
		for (v in edecl.variants) {
			if (v.fields.length > 0) return false;
		}
		return true;
	}

	static function recordStructFieldTypes(ctx:RustPrintContext, sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var fm = new Map<String, TType<RustTyExt>>();
		for (fld in sdecl.fields) {
			fm.set(RustImports.escapeFieldName(fld.name), fld.ty);
			fm.set(fld.name, fld.ty);
		}
		ctx.structFieldTypes.set(sdecl.name, fm);
	}

	static function recordEnumBoxedFields(ctx:RustPrintContext, edecl:TEnumDecl<RustTyExt>):Void {
		ctx.enumVariantCounts.set(edecl.name, edecl.variants.length);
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
				ctx.enumBoxedFields.set(edecl.name + "::" + v.name, bm);
			}
		}
	}

	static function collectDirectTypeRefs(ty:TType<RustTyExt>, out:Array<String>):Void {
		if (ty == null) return;
		switch (ty) {
			case TTyNullable(inner):
				collectDirectTypeRefs(inner, out);
			case TTyResult(okTy, errTy):
				collectDirectTypeRefs(okTy, out);
				collectDirectTypeRefs(errTy, out);
			case TTyTuple(elems):
				for (el in elems) collectDirectTypeRefs(el, out);
			case TTyNamed(_, name, args):
				switch (name) {
					case "Vec" | "std::vec::Vec" | "Box" | "std::boxed::Box"
						| "Rc" | "std::rc::Rc" | "Arc" | "std::sync::Arc"
						| "HashMap" | "std::collections::HashMap"
						| "BoringOrderedMap" | "crate::boring_rt::BoringOrderedMap"
						| "BTreeMap" | "std::collections::BTreeMap"
						| "HashSet" | "std::collections::HashSet"
						| "BTreeSet" | "std::collections::BTreeSet"
						| "String" | "str" | "i8" | "i16" | "i32" | "i64" | "i128" | "isize"
						| "u8" | "u16" | "u32" | "u64" | "u128" | "usize"
						| "f32" | "f64" | "bool" | "char" | "()" | "TiqianFloat":
					case _:
						if (out.indexOf(name) < 0) out.push(name);
						for (a in args) collectDirectTypeRefs(a, out);
				}
			case TTyArray(_, _):
			case TTyExt(_):
			case _:
		}
	}

	static function isAlreadyBoxedType(ty:TType<RustTyExt>):Bool {
		return switch (ty) {
			case TTyExt(RTBox(_)): true;
			case TTyNullable(TTyExt(RTBox(_))): true;
			case TTyNamed(_, "Box" | "std::boxed::Box", _): true;
			case TTyNullable(TTyNamed(_, "Box" | "std::boxed::Box", _)): true;
			case _: false;
		};
	}

	static function addEdge(graph:Map<String, Map<String, Int>>, from:String, to:String):Void {
		var edges = graph.get(from);
		if (edges == null) {
			edges = new Map<String, Int>();
			graph.set(from, edges);
		}
		var count = edges.exists(to) ? edges.get(to) : 0;
		edges.set(to, count + 1);
	}

	static function canReachType(
		start:String,
		target:String,
		graph:Map<String, Map<String, Int>>,
		visited:Map<String, Bool>
	):Bool {
		if (start == target) return true;
		if (visited.exists(start)) return false;
		visited.set(start, true);
		var neighbors = graph.get(start);
		if (neighbors != null) {
			for (n in neighbors.keys()) {
				if (neighbors.get(n) > 0 && canReachType(n, target, graph, visited)) return true;
			}
		}
		return false;
	}

	static function removeEdge(graph:Map<String, Map<String, Int>>, from:String, to:String):Void {
		var edges = graph.get(from);
		if (edges == null) return;
		var count = edges.exists(to) ? edges.get(to) : 0;
		if (count <= 1) {
			edges.remove(to);
		} else {
			edges.set(to, count - 1);
		}
	}

	static function computeRecursiveBoxedFields(ctx:RustPrintContext, 
		files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		var structs:Array<TStructDecl<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var enums:Array<TEnumDecl<RustTyExt>> = [];
		var collectDecls:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>->Void = null;
		collectDecls = function(d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
			switch (d) {
				case DClass(sdecl): structs.push(sdecl);
				case DEnum(edecl): enums.push(edecl);
				case DExt(RDAttr(_, inner)): collectDecls(inner);
				case _:
			}
		};
		for (f in files) {
			for (d in f.decls) collectDecls(d);
		}
		// Build initial value-layout type reference graph with edge multiplicities
		var graph = new Map<String, Map<String, Int>>();
		for (s in structs) {
			for (fld in s.fields) {
				if (!isAlreadyBoxedType(fld.ty)) {
					var fRefs:Array<String> = [];
					collectDirectTypeRefs(fld.ty, fRefs);
					for (r in fRefs) addEdge(graph, s.name, r);
				}
			}
		}
		for (e in enums) {
			for (v in e.variants) {
				for (fld in v.fields) {
					if (!isAlreadyBoxedType(fld.ty)) {
						var fRefs:Array<String> = [];
						collectDirectTypeRefs(fld.ty, fRefs);
						for (r in fRefs) addEdge(graph, e.name, r);
					}
				}
			}
		}
		// Detect cycles on struct fields (direct, indirect, mutual, struct<->enum)
		for (s in structs) {
			for (fld in s.fields) {
				if (isAlreadyBoxedType(fld.ty)) continue;
				var fRefs:Array<String> = [];
				collectDirectTypeRefs(fld.ty, fRefs);
				var needsBox = false;
				for (r in fRefs) {
					if (canReachType(r, s.name, graph, new Map<String, Bool>())) {
						needsBox = true;
						break;
					}
				}
				if (needsBox) {
					var key = s.name + "." + fld.name;
					if (ctx.boxedSelfFields.indexOf(key) < 0) {
						ctx.boxedSelfFields.push(key);
					}
					var isOpt = switch (fld.ty) {
						case TTyNullable(_): true;
						case _: false;
					};
					ctx.boxedFieldNullable.set(key, isOpt);
					for (r in fRefs) removeEdge(graph, s.name, r);
				}
			}
		}
		// Detect cycles on enum variant fields (direct, indirect, mutual, enum<->struct)
		for (e in enums) {
			for (v in e.variants) {
				var fKey = e.name + "::" + v.name;
				var ftm = ctx.enumFieldTypes.exists(fKey)
					? ctx.enumFieldTypes.get(fKey)
					: new Map<String, TType<RustTyExt>>();
				for (fld in v.fields) {
					ftm.set(fld.name, fld.ty);
					ftm.set(RustImports.escapeFieldName(fld.name), fld.ty);
				}
				ctx.enumFieldTypes.set(fKey, ftm);
				for (fld in v.fields) {
					if (isAlreadyBoxedType(fld.ty)) continue;
					var fRefs:Array<String> = [];
					collectDirectTypeRefs(fld.ty, fRefs);
					var needsBox = false;
					for (r in fRefs) {
						if (canReachType(r, e.name, graph, new Map<String, Bool>())) {
							needsBox = true;
							break;
						}
					}
					if (needsBox) {
						var boxKey = e.name + "::" + v.name;
						var bm = ctx.enumBoxedFields.exists(boxKey)
							? ctx.enumBoxedFields.get(boxKey)
							: new Map<String, Bool>();
						bm.set(fld.name, true);
						bm.set(RustImports.escapeFieldName(fld.name), true);
						ctx.enumBoxedFields.set(boxKey, bm);
						var nm = ctx.enumBoxedFieldNullable.exists(boxKey)
							? ctx.enumBoxedFieldNullable.get(boxKey)
							: new Map<String, Bool>();
						var isOpt = switch (fld.ty) {
							case TTyNullable(_): true;
							case _: false;
						};
						nm.set(fld.name, isOpt);
						nm.set(RustImports.escapeFieldName(fld.name), isOpt);
						ctx.enumBoxedFieldNullable.set(boxKey, nm);
						for (r in fRefs) removeEdge(graph, e.name, r);
					}
				}
			}
		}
	}

	public static function computePartialEqTypes(ctx:RustPrintContext, 
		files:Array<TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		ctx.structFieldTypes = new Map();
		ctx.defaultTypes = new Map();
		ctx.enumVariantCounts = new Map();
		ctx.enumBoxedFields = new Map();
		ctx.enumFieldTypes = new Map();
		ctx.enumBoxedFieldNullable = new Map();
		ctx.boxedSelfFields = [];
		ctx.boxedFieldNullable = new Map();
		var eqSet = new Map<String, Bool>();
		var displaySet = new Map<String, Bool>();
		var candidates:Array<TStructDecl<RustStmtExt, RustExprExt, RustTyExt>> = [];
		var enumCandidates:Array<TEnumDecl<RustTyExt>> = [];
		var aliases = new Map<String, TType<RustTyExt>>();
		for (f in files) {
			for (d in f.decls) {
				collectFallbackStructDecl(ctx, d, eqSet, candidates, displaySet);
				switch (d) {
					case DTypeAlias(an, _, tps, target, _) if (tps.length == 0):
						aliases.set(an, target);
					case DExt(RDAttr(RADerive(derives), DEnum(edecl))) if (derives.indexOf("PartialEq") < 0 && edecl.typeParams.length == 0 && edecl.variants.length > 0):
						enumCandidates.push(edecl);
					case _:
				}
			}
		}
		computeRecursiveBoxedFields(ctx, files);
		// Greatest fixed point so mutually recursive AST structs/enums (e.g. Expr <-> Stmt)
		// all receive PartialEq when every leaf field supports it.
		for (sdecl in candidates) {
			eqSet.set(sdecl.name, true);
		}
		for (edecl in enumCandidates) {
			var hasRc = false;
			for (v in edecl.variants) {
				for (fld in v.fields) {
					switch (fld.ty) {
						case TTyExt(RTRcRefCell(_)) | TTyNullable(TTyExt(RTRcRefCell(_))): hasRc = true;
						case _:
					}
				}
			}
			if (!hasRc) eqSet.set(edecl.name, true);
		}
		var changed = true;
		while (changed) {
			changed = false;
			for (sdecl in candidates) {
				if (!eqSet.exists(sdecl.name)) continue;
				var allOk = true;
				for (fld in sdecl.fields) {
					if (!isFieldTypePartialEq(fld.ty, eqSet, aliases)) {
						allOk = false;
						break;
					}
				}
				if (!allOk) {
					eqSet.remove(sdecl.name);
					changed = true;
				}
			}
			for (edecl in enumCandidates) {
				if (!eqSet.exists(edecl.name)) continue;
				var allOk = true;
				for (v in edecl.variants) {
					for (fld in v.fields) {
						if (!isFieldTypePartialEq(fld.ty, eqSet, aliases)) {
							allOk = false;
							break;
						}
					}
					if (!allOk) break;
				}
				if (!allOk) {
					eqSet.remove(edecl.name);
					changed = true;
				}
			}
		}
		ctx.partialEqTypes = eqSet;
		ctx.displayTypes = displaySet;
		ctx.partialEqTypesInitialized = true;
	}

	static function collectBoxedSelfFields(ctx:RustPrintContext, d:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (d) {
			case DClass(sdecl):
				for (f in sdecl.fields) {
					switch (f.ty) {
						case TTyNullable(TTyNamed(_, fName, _)) if (fName == sdecl.name):
							ctx.boxedSelfFields.push(sdecl.name + "." + f.name);
						case TTyNamed(_, fName, _) if (fName == sdecl.name):
							ctx.boxedSelfFields.push(sdecl.name + "." + f.name);
						case _:
					}
				}
			case DExt(RDAttr(_, inner)):
				collectBoxedSelfFields(ctx, inner);
			case _:
		}
	}

	static function tryCompressStringTableInit(ctx:RustPrintContext, tyStr:String, initStr:String):Null<String> {
		if (!ctx.compressStaticTables) return null;
		if (tyStr != "Vec<String>") return null;
		if (!StringTools.startsWith(initStr, "vec![") || !StringTools.endsWith(initStr, "]")) return null;
		var inner = initStr.substr(5, initStr.length - 6);
		var rawParts = inner.split(", ");
		if (rawParts.length < 32) return null;
		var parts:Array<String> = [];
		for (rp in rawParts) {
			var item = StringTools.trim(rp);
			if (StringTools.endsWith(item, ".to_string()")) {
				item = item.substr(0, item.length - 12);
			} else if (StringTools.startsWith(item, "UString::from(") && StringTools.endsWith(item, ")")) {
				item = item.substr(14, item.length - 15);
			}
			if (item.length < 2 || item.charAt(0) != "\"" || item.charAt(item.length - 1) != "\"") return null;
			var unquoted = item.substr(1, item.length - 2);
			if (unquoted.indexOf("|") >= 0 || unquoted.indexOf("\"") >= 0 || unquoted.indexOf("\\") >= 0) return null;
			parts.push(unquoted);
		}
		return "\"" + parts.join("|") + "\"";
	}

	public static function printFile(ctx:RustPrintContext, file:TFile<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):String {
		ctx.currentModuleName = file.moduleName;
		ctx.emptyStructs = new Map();
		if (!ctx.partialEqTypesInitialized) {
			computePartialEqTypes(ctx, [file]);
			ctx.partialEqTypesInitialized = false;
		}
		ctx.currentStructName = "";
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
		for (d in file.decls) {
			switch (d) {
				case DExt(RDStaticLazyLock(_, TTyExt(RTRcRefCell(_)), _, RSMThreadAffine, _))
				   | DExt(RDStaticLazyLock(_, TTyNullable(TTyExt(RTRcRefCell(_))), _, RSMThreadAffine, _)):
					w.requireImport({kind: TIKModule, canonicalPath: "std::rc::Rc", sortKey: "std::rc::Rc", isTestOnly: false});
					w.requireImport({kind: TIKModule, canonicalPath: "std::cell::RefCell", sortKey: "std::cell::RefCell", isTestOnly: false});
				case _:
			}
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
			printDecl(ctx, w, file.decls[i]);
			i++;
		}
		return w.finish();
	}

	public static function printDecl(ctx:RustPrintContext, w:SourceWriter, decl:TDecl<RustDeclExt, RustStmtExt, RustExprExt, RustTyExt>):Void {
		switch (decl) {
			case DClass(sdecl):
				printStructDecl(ctx, w, sdecl);
			case DInterface(idecl):
				printTraitDecl(ctx, w, idecl);
			case DEnum(edecl):
				printEnumDecl(ctx, w, edecl);
			case DFunc(fn):
				printFunc(ctx, w, fn, false);
			case DConst(field):
				printConstOrStaticField(ctx, w, field);
			case DTypeAlias(name, visibility, typeParams, target, _span):
				var targetStr = RustPrinterType.printType(target);
				if (targetStr == "Union" && typeParams.length == 0) {
					ctx.unionTypeAliases.set(name, true);
				}
				var effTypeParams = typeParams;
				if (typeParams.length > 0 && targetStr.indexOf("EnumRecord<") == 0) {
					var kept:Array<TTypeParam<RustTyExt>> = [];
					for (tp in typeParams) {
						if (targetStr.indexOf("<" + tp.name + ">") >= 0 || targetStr.indexOf("<" + tp.name + ",") >= 0 || targetStr.indexOf(", " + tp.name + ">") >= 0 || targetStr.indexOf(", " + tp.name + ",") >= 0) {
							kept.push(tp);
						}
					}
					effTypeParams = kept;
				}
				w.writeln(
					printVisibility(visibility)
					+ "type "
					+ name
					+ RustPrinterType.printTypeParams(effTypeParams)
					+ " = "
					+ targetStr
					+ ";"
				);
			case DTestSuite(name, helpers, staticHelpers, cases, _span):
				printTestSuite(ctx, w, name, helpers, staticHelpers, cases);
			case DExt(ext):
				printDeclExt(ctx, w, ext);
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

	public static function printFunc(ctx:RustPrintContext, w:SourceWriter, fn:TFunc<RustStmtExt, RustExprExt, RustTyExt>, isTraitMethod:Bool):Void {
		var visStr = isTraitMethod ? "" : printVisibility(fn.visibility);
		var asyncStr = fn.isAsync ? "async " : "";
		var effectiveTypeParams = fn.typeParams;
		if (fn.typeParams.length > 0 && fn.body != null) {
			var tpNeedsDisplay = new Map<String, Bool>();
			var tpNeedsDebug = new Map<String, Bool>();
			var tpNeedsClone = new Map<String, Bool>();
			var tpNeedsPartialOrd = new Map<String, Bool>();
			var tpNeedsRowRecord = new Map<String, Bool>();
			var paramElemTp = new Map<String, String>();
			var paramDirectTp = new Map<String, String>();
			var tpNames = new Map<String, Bool>();
			for (tp in fn.typeParams) tpNames.set(tp.name, true);
			var tpNameOfType = function(ty:Null<TType<RustTyExt>>):Null<String> {
				if (ty == null) return null;
				var inner = switch (ty) {
					case TTyExt(RTRef(_, _, t)): t;
					case t: t;
				};
				return switch (inner) {
					case TTyParam(n) if (tpNames.exists(n)): n;
					case TTyNamed(_, n, _) if (tpNames.exists(n)): n;
					case _: null;
				};
			};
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
					case TTyExt(RTSlice(_, TTyParam(n))) if (tpNames.exists(n)):
						paramElemTp.set(p.name, n);
					case TTyExt(RTSlice(_, TTyNamed(_, n, _))) if (tpNames.exists(n)):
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
						var recvTp = tpNameOfType(recv.ty);
						if (recvTp != null) {
							tpNeedsDisplay.set(recvTp, true);
						}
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
								scanExpr(recv);
						}
					case ECall(tgt, args):
						switch (tgt) {
							case TCTMethod(r, _): scanExpr(r);
							case TCTClosure(c): scanExpr(c);
							case TCTStaticMethod("EnumRecord", "get") if (args.length >= 2):
								var recTp = tpNameOfType(args[0].ty);
								if (recTp != null) {
									tpNeedsDebug.set(recTp, true);
									tpNeedsRowRecord.set(recTp, true);
								}
								var keyTp = tpNameOfType(args[1].ty);
								if (keyTp != null) {
									tpNeedsDebug.set(keyTp, true);
									tpNeedsDisplay.set(keyTp, true);
								}
							case TCTStaticMethod("EnumRecord", "get_row") if (args.length >= 2):
								var recTp = tpNameOfType(args[0].ty);
								if (recTp != null) {
									tpNeedsRowRecord.set(recTp, true);
								}
								var keyTp = tpNameOfType(args[1].ty);
								if (keyTp != null) {
									tpNeedsDisplay.set(keyTp, true);
								}
							case TCTStaticMethod("EnumRecord", "fmt_cell") if (args.length >= 1):
								var cellTp = tpNameOfType(args[0].ty);
								if (cellTp != null) {
									tpNeedsDisplay.set(cellTp, true);
								}
							case TCTStaticMethod("EnumRecord", "compare_cell") if (args.length >= 2):
								var aTp = tpNameOfType(args[0].ty);
								if (aTp != null) {
									tpNeedsPartialOrd.set(aTp, true);
								}
								var bTp = tpNameOfType(args[1].ty);
								if (bTp != null) {
									tpNeedsPartialOrd.set(bTp, true);
								}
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
					case ERecordLit(_, fields):
						for (f in fields) scanExpr(f.value);
					case ELambda(_, _, body):
						switch (body) {
							case TLBExpr(be): scanExpr(be);
							case TLBBlock(bs): scanStmts(bs);
						}
					case EExt(REMatchArm(subj, arms)):
						scanExpr(subj);
						for (arm in arms) {
							if (arm.guard != null) scanExpr(arm.guard);
							scanExpr(arm.value);
						}
					case EExt(REStructEnumMatch(subj, arms)):
						scanExpr(subj);
						for (arm in arms) {
							scanExpr(arm.value);
						}
					case EBlockExpr(ss, tl): scanStmts(ss); scanExpr(tl);
					case EExt(REClone(x)):
						var cloneTp = tpNameOfType(x.ty);
						if (cloneTp != null) {
							tpNeedsClone.set(cloneTp, true);
						}
						scanExpr(x);
					case EExt(RERef(_, x) | REDeref(x) | REBoxNew(x) | RERcRefCellNew(x) | RETryOp(x)): scanExpr(x);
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
						case SSwitch(subj, cases, def, _):
							scanExpr(subj);
							for (cs in cases) {
								if (cs.guard != null) scanExpr(cs.guard);
								scanStmts(cs.body);
							}
							if (def != null) scanStmts(def);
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
			for (k in tpNeedsDebug.keys()) anyAdded = true;
			for (k in tpNeedsClone.keys()) anyAdded = true;
			for (k in tpNeedsPartialOrd.keys()) anyAdded = true;
			for (k in tpNeedsRowRecord.keys()) anyAdded = true;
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
					if (tpNeedsDebug.exists(tp.name)) {
						var hasDbg = false;
						for (b in nb) {
							switch (b) {
								case TTyNamed(_, bn, _) if (bn == "Debug" || bn == "std::fmt::Debug"): hasDbg = true;
								case _:
							}
						}
						if (!hasDbg) {
							nb.push(TTyNamed("", "std::fmt::Debug", []));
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
					if (tpNeedsPartialOrd.exists(tp.name)) {
						var hasOrd = false;
						for (b in nb) {
							switch (b) {
								case TTyNamed(_, bn, _) if (bn == "PartialOrd" || bn == "std::cmp::PartialOrd"): hasOrd = true;
								case _:
							}
						}
						if (!hasOrd) {
							nb.push(TTyNamed("", "std::cmp::PartialOrd", []));
							changed = true;
						}
					}
					if (tpNeedsRowRecord.exists(tp.name)) {
						var hasRow = false;
						for (b in nb) {
							switch (b) {
								case TTyNamed(_, bn, _) if (bn == "RowRecord" || bn == "crate::beep_builtins::RowRecord"): hasRow = true;
								case _:
							}
						}
						if (!hasRow) {
							nb.push(TTyNamed("", "crate::beep_builtins::RowRecord", []));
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
					case TTyExt(RTSlice(false, inner)) if (p.isMutable):
						paramParts.push("mut " + p.name + ": " + RustPrinterType.printType(TTyExt(RTSlice(true, inner))));
					case TTyExt(RTSlice(true, inner)):
						paramParts.push("mut " + p.name + ": " + RustPrinterType.printType(TTyExt(RTSlice(true, inner))));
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
			var prevBorrowed = ctx.borrowedImmutParams;
			var prevInImmutSelf = ctx.inImmutSelfMethod;
			var prevBorrowedStr = ctx.borrowedStrParams;
			var prevBorrowedOptStr = ctx.borrowedOptStrParams;
			var prevBorrowedMut = ctx.borrowedMutParams;
			var prevRefLocals = ctx.refLocals;
			var prevCharCodes = ctx.i32CharCodeLocals;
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
					case TTyExt(RTRef(false, _, _)) if (p.isMutable):
						nextBorrowedMut.set(p.name, true);
					case TTyNullable(TTyExt(RTRef(false, _, TTyScalar(TSString) | TTyNamed("str", _, [])))) if (!p.isMutable):
						nextBorrowedOptStr.set(p.name, true);
					case TTyExt(RTRef(true, _, _)):
						nextBorrowedMut.set(p.name, true);
						if (p.name == "this" || p.name == "self") {
							nextBorrowedMut.set("self", true);
						}
					case _ if (p.isInout):
						nextBorrowedMut.set(p.name, true);
					case _:
				}
			}
			ctx.borrowedImmutParams = nextBorrowed;
			ctx.inImmutSelfMethod = sig.indexOf("(&self)") >= 0 || sig.indexOf("(&self,") >= 0;
			if (sig.indexOf("(&mut self)") >= 0 || sig.indexOf("(&mut self,") >= 0) {
				nextBorrowedMut.set("self", true);
			}
			ctx.borrowedStrParams = nextBorrowedStr;
			ctx.borrowedOptStrParams = nextBorrowedOptStr;
			ctx.borrowedMutParams = nextBorrowedMut;
			ctx.refLocals = new Map<String, Bool>();
			ctx.i32CharCodeLocals = new Map<String, Bool>();
			var prevRetTy = ctx.currentFnRetTy;
			ctx.currentFnRetTy = fn.retType;
			if (!isTraitMethod && !fn.isAsync && fn.name != "main" && shouldEmitInline(fn.name, body)) {
				w.writeln("#[inline]");
			}
			w.write(sig + " ");
			var effectiveBody = sig.indexOf(" -> ") >= 0 ? promoteTailExprToReturn(body) : body;
			RustPrinterStmt.printBlock(ctx, w, effectiveBody);
			ctx.currentFnRetTy = prevRetTy;
			ctx.borrowedImmutParams = prevBorrowed;
			ctx.inImmutSelfMethod = prevInImmutSelf;
			ctx.borrowedStrParams = prevBorrowedStr;
			ctx.borrowedOptStrParams = prevBorrowedOptStr;
			ctx.borrowedMutParams = prevBorrowedMut;
			ctx.refLocals = prevRefLocals;
			ctx.i32CharCodeLocals = prevCharCodes;
			w.newline();
		}
	}

	static function shouldEmitInline(fnName:String, body:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Bool {
		if (body == null || body.length == 0 || body.length > 8) return false;
		var count = countStmtsBounded(body, 15);
		if (count > 14) return false;
		return !stmtsDirectlyCallFn(body, fnName);
	}

	static function countStmtsBounded(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, limit:Int):Int {
		var total = 0;
		for (s in stmts) {
			total += 1;
			if (total >= limit) return total;
			switch (s) {
				case SIf(_, t, el, _):
					total += countStmtsBounded(t, limit - total);
					if (total < limit && el != null) total += countStmtsBounded(el, limit - total);
				case SWhile(_, b, _) | SDoWhile(b, _, _) | SForRange(_, _, _, _, b, _) | SForIter(_, _, b, _) | SBlock(b, _):
					total += countStmtsBounded(b, limit - total);
				case SSwitch(_, arms, def, _):
					for (a in arms) {
						if (total >= limit) return total;
						total += countStmtsBounded(a.body, limit - total);
					}
					if (total < limit && def != null) total += countStmtsBounded(def, limit - total);
				case SExt(RSLoop(b)):
					total += countStmtsBounded(b, limit - total);
				case _:
			}
			if (total >= limit) return total;
		}
		return total;
	}

	static function stmtsDirectlyCallFn(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>, fnName:String):Bool {
		for (s in stmts) {
			switch (s) {
				case SLocal(_, _, _, init, _):
					if (init != null && exprDirectlyCallsFn(init, fnName)) return true;
				case SAssign(t, _, v, _) | SExt(RSMutAssign(t, v)):
					if (exprDirectlyCallsFn(t, fnName) || exprDirectlyCallsFn(v, fnName)) return true;
				case SExpr(e, _) | SExt(RSExprTail(e)):
					if (exprDirectlyCallsFn(e, fnName)) return true;
				case SReturn(e, _):
					if (e != null && exprDirectlyCallsFn(e, fnName)) return true;
				case SIf(c, t, el, _):
					if (exprDirectlyCallsFn(c, fnName) || stmtsDirectlyCallFn(t, fnName) || (el != null && stmtsDirectlyCallFn(el, fnName))) return true;
				case SWhile(c, b, _) | SDoWhile(b, c, _):
					if (exprDirectlyCallsFn(c, fnName) || stmtsDirectlyCallFn(b, fnName)) return true;
				case SForRange(_, a, b, _, body, _):
					if (exprDirectlyCallsFn(a, fnName) || exprDirectlyCallsFn(b, fnName) || stmtsDirectlyCallFn(body, fnName)) return true;
				case SForIter(_, it, body, _):
					if (exprDirectlyCallsFn(it, fnName) || stmtsDirectlyCallFn(body, fnName)) return true;
				case SBlock(b, _) | SExt(RSLoop(b)):
					if (stmtsDirectlyCallFn(b, fnName)) return true;
				case SSwitch(subj, arms, def, _):
					if (exprDirectlyCallsFn(subj, fnName)) return true;
					for (a in arms) {
						if ((a.guard != null && exprDirectlyCallsFn(a.guard, fnName)) || stmtsDirectlyCallFn(a.body, fnName)) return true;
					}
					if (def != null && stmtsDirectlyCallFn(def, fnName)) return true;
				case _:
			}
		}
		return false;
	}

	static function exprDirectlyCallsFn(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>, fnName:String):Bool {
		if (e == null) return false;
		return switch (e.kind) {
			case ECall(TCTFreeFunc(n, _), args):
				if (n == fnName) return true;
				for (a in args) if (exprDirectlyCallsFn(a, fnName)) return true;
				false;
			case ECall(TCTStaticMethod(_, n), args):
				if (n == fnName) return true;
				for (a in args) if (exprDirectlyCallsFn(a, fnName)) return true;
				false;
			case ECall(TCTMethod(recv, n), args):
				if (n == fnName) return true;
				if (exprDirectlyCallsFn(recv, fnName)) return true;
				for (a in args) if (exprDirectlyCallsFn(a, fnName)) return true;
				false;
			case EExt(REPathCall(segs, args)):
				if (segs.length > 0 && segs[segs.length - 1] == fnName) return true;
				for (a in args) if (exprDirectlyCallsFn(a, fnName)) return true;
				false;
			case EExt(RERef(_, i) | REDeref(i) | REClone(i) | RETryOp(i) | REBoxNew(i) | RERcRefCellNew(i) | REBorrowCall(i, _)):
				exprDirectlyCallsFn(i, fnName);
			case EBinary(_, l, r): exprDirectlyCallsFn(l, fnName) || exprDirectlyCallsFn(r, fnName);
			case EUnary(_, i): exprDirectlyCallsFn(i, fnName);
			case ECond(c, t, el) | EExt(REIfExpr(c, t, el)):
				exprDirectlyCallsFn(c, fnName) || exprDirectlyCallsFn(t, fnName) || exprDirectlyCallsFn(el, fnName);
			case EBlockExpr(ss, tail):
				stmtsDirectlyCallFn(ss, fnName) || (tail != null && exprDirectlyCallsFn(tail, fnName));
			case EExt(REMatchArm(subj, arms)):
				if (exprDirectlyCallsFn(subj, fnName)) return true;
				for (a in arms) {
					if ((a.guard != null && exprDirectlyCallsFn(a.guard, fnName)) || exprDirectlyCallsFn(a.value, fnName)) return true;
				}
				false;
			case _: false;
		};
	}

	static function promoteTailExprToReturn(stmts:Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>>):Array<TStmt<RustStmtExt, RustExprExt, RustTyExt>> {
		if (stmts.length == 0) return stmts;
		var out = stmts.copy();
		var lastIdx = out.length - 1;
		out[lastIdx] = switch (out[lastIdx]) {
			case SBlock(inner, sp):
				SBlock(promoteTailExprToReturn(inner), sp);
			case SSwitch(subj, arms, def, sp):
				var newArms = [];
				for (a in arms) {
					newArms.push({pattern: a.pattern, guard: a.guard, body: promoteTailExprToReturn(a.body)});
				}
				var newDef = def == null ? null : promoteTailExprToReturn(def);
				SSwitch(subj, newArms, newDef, sp);
			case SExpr({kind: EExt(REStructEnumMatch(subj, arms)), ty: eTy, span: eSp}, sp):
				var newArms = [];
				for (a in arms) {
					newArms.push({
						enumName: a.enumName,
						variantName: a.variantName,
						fields: a.fields,
						isWildcard: a.isWildcard,
						value: promoteTailExprInExpr(a.value)
					});
				}
				SExpr(CoreAst.mkExpr(EExt(REStructEnumMatch(subj, newArms)), eTy, eSp), sp);
			case SExpr({kind: EExt(REMatchArm(subj, arms)), ty: eTy, span: eSp}, sp):
				var newArms = [];
				for (a in arms) {
					newArms.push({
						pat: a.pat,
						guard: a.guard,
						value: promoteTailExprInExpr(a.value)
					});
				}
				SExpr(CoreAst.mkExpr(EExt(REMatchArm(subj, newArms)), eTy, eSp), sp);
			case SExpr({kind: EExt(REBlockUnit(inner)), ty: eTy, span: eSp}, sp):
				SExpr(CoreAst.mkExpr(EExt(REBlockUnit(promoteTailExprToReturn(inner))), eTy, eSp), sp);
			case SExpr(e, sp):
				var isUnit = e.ty != null && switch (e.ty) {
					case TTyScalar(TSUnit | TSVoid): true;
					case _: false;
				};
				if (isUnit) out[lastIdx] else SReturn(e, sp);
			case other: other;
		};
		return out;
	}

	static function promoteTailExprInExpr(e:TExpr<RustStmtExt, RustExprExt, RustTyExt>):TExpr<RustStmtExt, RustExprExt, RustTyExt> {
		return switch (e.kind) {
			case EExt(REBlockUnit(inner)):
				CoreAst.mkExpr(EExt(REBlockUnit(promoteTailExprToReturn(inner))), e.ty, e.span);
			case EBlockExpr(inner, null):
				CoreAst.mkExpr(EBlockExpr(promoteTailExprToReturn(inner), null), e.ty, e.span);
			case EBlockExpr(inner, tail):
				var isUnit = tail.ty != null && switch (tail.ty) {
					case TTyScalar(TSUnit | TSVoid): true;
					case _: false;
				};
				if (isUnit) e else CoreAst.mkExpr(EBlockExpr(inner.concat([SReturn(tail, tail.span)]), null), e.ty, e.span);
			case EExt(REStructEnumMatch(subj, arms)):
				var newArms = [];
				for (a in arms) {
					newArms.push({
						enumName: a.enumName,
						variantName: a.variantName,
						fields: a.fields,
						isWildcard: a.isWildcard,
						value: promoteTailExprInExpr(a.value)
					});
				}
				CoreAst.mkExpr(EExt(REStructEnumMatch(subj, newArms)), e.ty, e.span);
			case EExt(REMatchArm(subj, arms)):
				var newArms = [];
				for (a in arms) {
					newArms.push({
						pat: a.pat,
						guard: a.guard,
						value: promoteTailExprInExpr(a.value)
					});
				}
				CoreAst.mkExpr(EExt(REMatchArm(subj, newArms)), e.ty, e.span);
			case _:
				e;
		};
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

	static function printStructDecl(ctx:RustPrintContext, w:SourceWriter, sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var visStr = StringTools.endsWith(sdecl.name, "_Impl_") ? "pub " : printVisibility(sdecl.visibility);
		var tpStr = RustPrinterType.printTypeParams(sdecl.typeParams);
		var hasBorrowLock = false;
		if (sdecl.fields.length == 0) {
			ctx.emptyStructs.set(sdecl.name, true);
			w.writeln(visStr + "struct " + sdecl.name + tpStr + " {}");
		} else {
			var allFieldTypes:Array<String> = [];
			var fieldOrder:Array<String> = [];
			w.writeln(visStr + "struct " + sdecl.name + tpStr + " {");
			w.indent();
			for (f in sdecl.fields) {
				if (f.name == "borrow_lock") {
					hasBorrowLock = true;
				}
				fieldOrder.push(RustImports.escapeFieldName(f.name));
				var bKey = sdecl.name + "." + f.name;
				var isCycleBoxed = ctx.boxedSelfFields.indexOf(bKey) >= 0;
				var fTyStr = if (isCycleBoxed && !isAlreadyBoxedType(f.ty)) {
					switch (f.ty) {
						case TTyNullable(inner):
							"Option<Box<" + RustPrinterType.printType(inner) + ">>";
						case _:
							"Box<" + RustPrinterType.printType(f.ty) + ">";
					}
				} else {
					switch (f.ty) {
						case TTyNullable(inner = TTyNamed(_, fName, _)) if (fName == sdecl.name):
							"Option<Box<" + RustPrinterType.printType(inner) + ">>";
						case TTyNamed(_, fName, _) if (fName == sdecl.name):
							"Box<" + RustPrinterType.printType(f.ty) + ">";
						case _:
							RustPrinterType.printType(f.ty);
					}
				};
				allFieldTypes.push(fTyStr);
				w.writeln(printVisibility(f.visibility) + RustImports.escapeFieldName(f.name) + ": " + fTyStr + ",");
			}
			var phantoms:Array<String> = [];
			for (tp in sdecl.typeParams) {
				var used = false;
				for (ft in allFieldTypes) {
					if (ft == tp.name || ft.indexOf("<" + tp.name + ">") >= 0 || ft.indexOf("<" + tp.name + ",") >= 0 || ft.indexOf(", " + tp.name + ">") >= 0 || ft.indexOf(", " + tp.name + ",") >= 0) {
						used = true;
						break;
					}
				}
				if (!used) {
					var pName = "_phantom_" + tp.name.toLowerCase();
					phantoms.push(pName);
					w.writeln("#[allow(dead_code)]");
					w.writeln(visStr + pName + ": std::marker::PhantomData<" + tp.name + ">,");
				}
			}
			if (phantoms.length > 0) {
				ctx.structPhantomFields.set(sdecl.name, phantoms);
			}
			if (sdecl.ctor == null) {
				ctx.structFieldOrder.set(sdecl.name, fieldOrder);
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
		if (methods.length > 0 || sdecl.statics.length > 0 || hasBorrowLock) {
			w.newline();
			var prevStruct = ctx.currentStructName;
			ctx.currentStructName = sdecl.name;
			printImplBlock(ctx, w, sdecl.name, sdecl.typeParams, methods, sdecl.statics);
			if (hasBorrowLock) {
				var tpDecl = RustPrinterType.printTypeParams(sdecl.typeParams);
				var tpArgs = formatTypeParamNames(sdecl.typeParams);
				w.newline();
				w.writeln("impl" + tpDecl + " " + sdecl.name + tpArgs + " {");
				w.indent();
				w.writeln("pub fn try_read_lock(&self) -> Result<crate::boring_rt::BorrowReadGuard<'_>, &'static str> {");
				w.indent();
				w.writeln("self.borrow_lock.try_read()");
				w.dedent();
				w.writeln("}");
				w.writeln("pub fn try_write_lock(&self) -> Result<crate::boring_rt::BorrowWriteGuard<'_>, &'static str> {");
				w.indent();
				w.writeln("self.borrow_lock.try_write()");
				w.dedent();
				w.writeln("}");
				for (f in sdecl.fields) {
					if (f.name == "borrow_lock") continue;
					var escF = RustImports.escapeFieldName(f.name);
					var bKey = sdecl.name + "." + f.name;
					var isSelfRec = switch (f.ty) {
						case TTyNullable(TTyNamed(_, fName, _)) if (fName == sdecl.name): true;
						case TTyNamed(_, fName, _) if (fName == sdecl.name): true;
						case _: false;
					};
					var isBoxedField = (ctx.boxedSelfFields.indexOf(bKey) >= 0 || isSelfRec) && !isAlreadyBoxedType(f.ty);
					var isNullableBox = isBoxedField && switch (f.ty) {
						case TTyNullable(_): true;
						case _: false;
					};
					var fTyStr = RustPrinterType.printType(f.ty);
					var rawName = f.name;
					w.writeln("pub fn try_get_" + rawName + "(&self) -> Result<" + fTyStr + ", &'static str> {");
					w.indent();
					w.writeln("let _guard = self.borrow_lock.try_read()?;");
					if (isNullableBox) {
						w.writeln("Ok(self." + escF + ".as_deref().cloned())");
					} else if (isBoxedField) {
						w.writeln("Ok((*self." + escF + ").clone())");
					} else {
						w.writeln("Ok(self." + escF + ".clone())");
					}
					w.dedent();
					w.writeln("}");
					w.writeln("pub fn try_set_" + rawName + "(&mut self, value: " + fTyStr + ") -> Result<(), &'static str> {");
					w.indent();
					w.writeln("let _guard = self.borrow_lock.try_write()?;");
					if (isNullableBox) {
						w.writeln("self." + escF + " = match value { Some(__v) => Some(Box::new(__v)), None => None };");
					} else if (isBoxedField) {
						w.writeln("self." + escF + " = Box::new(value);");
					} else {
						w.writeln("self." + escF + " = value;");
					}
					w.writeln("Ok(())");
					w.dedent();
					w.writeln("}");
				}
				w.dedent();
				w.writeln("}");
			}
			ctx.currentStructName = prevStruct;
		}
		var hasToString = structHasToString(sdecl);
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
		printRowRecordImpl(ctx, w, sdecl);
	}

	static function printRowRecordImpl(ctx:RustPrintContext, w:SourceWriter, sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
		if (!ctx.emitBeepEnumImpl || sdecl.typeParams.length > 0 || sdecl.fields.length == 0 || StringTools.endsWith(sdecl.name, "_Impl_")) {
			return;
		}
		var arms:Array<String> = [];
		for (f in sdecl.fields) {
			var escName = RustImports.escapeFieldName(f.name);
			var keyLit = "\"" + f.name.toLowerCase() + "\"";
			switch (f.ty) {
				case TTyNullable(inner):
					if (isFieldTypeDisplayable(inner, ctx.displayTypes)) {
						arms.push(keyLit + " => match &self." + escName + " { Option::Some(__v) => format!(\"{}\", __v), Option::None => String::new() },");
					}
				case _:
					if (isFieldTypeDisplayable(f.ty, ctx.displayTypes)) {
						arms.push(keyLit + " => format!(\"{}\", self." + escName + "),");
					}
			}
		}
		w.newline();
		w.writeln("impl crate::beep_builtins::RowRecord for " + sdecl.name + " {");
		w.indent();
		w.writeln("fn get_row_field(&self, key: &str) -> String {");
		w.indent();
		if (arms.length == 0) {
			w.writeln("let _ = key;");
			w.writeln("String::new()");
		} else {
			w.writeln("match key.to_lowercase().as_str() {");
			w.indent();
			for (arm in arms) {
				w.writeln(arm);
			}
			w.writeln("_ => String::new(),");
			w.dedent();
			w.writeln("}");
		}
		w.dedent();
		w.writeln("}");
		w.dedent();
		w.writeln("}");
	}

	static function structHasDisplayInterface(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		for (iface in sdecl.interfaces) {
			switch (iface) {
				case TTyNamed(_, bn, _) if (bn == "Display" || bn == "std::fmt::Display" || bn == "fmt::Display"):
					return true;
				case _:
			}
		}
		return false;
	}

	static function structHasToString(sdecl:TStructDecl<RustStmtExt, RustExprExt, RustTyExt>):Bool {
		for (m in sdecl.methods) {
			if ((m.name == "to_string" || m.name == "toString") && (m.params.length == 0 || (m.params.length == 1 && m.params[0].name == "self"))) {
				var selfIsMut = m.params.length == 1 && (m.params[0].isMutable || switch (m.params[0].ty) {
					case TTyExt(RTRef(true, _, _)): true;
					case _: false;
				});
				if (!selfIsMut) {
					switch (m.retType) {
						case TTyScalar(TSString): return true;
						case _:
					}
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

	static function printTraitDecl(ctx:RustPrintContext, w:SourceWriter, idecl:TInterfaceDecl<RustStmtExt, RustExprExt, RustTyExt>):Void {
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
			w.writeln("fn __as_any(&self) -> &dyn std::any::Any where Self: 'static;");
		}
		var i = 0;
		while (i < idecl.methods.length) {
			if (i > 0 || addAsAny) {
				w.newline();
			}
			printFunc(ctx, w, idecl.methods[i], true);
			i++;
		}
		w.dedent();
		w.writeln("}");
	}

	static function printEnumDecl(ctx:RustPrintContext, w:SourceWriter, edecl:TEnumDecl<RustTyExt>):Void {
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
				var boxKey = edecl.name + "::" + v.name;
				var bm = ctx.enumBoxedFields.exists(boxKey) ? ctx.enumBoxedFields.get(boxKey) : null;
				var parts:Array<String> = [];
				for (f in v.fields) {
					var escName = RustImports.escapeFieldName(f.name);
					var isBoxed = bm != null && (bm.exists(f.name) || bm.exists(escName));
					var fTyStr = if (isBoxed && !isAlreadyBoxedType(f.ty)) {
						switch (f.ty) {
							case TTyNullable(inner):
								"Option<Box<" + RustPrinterType.printType(inner) + ">>";
							case _:
								"Box<" + RustPrinterType.printType(f.ty) + ">";
						}
					} else {
						RustPrinterType.printType(f.ty);
					};
					parts.push(escName + ": " + fTyStr);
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
			}
			w.newline();
			w.writeln("pub fn __create_enum(name: String) -> Option<Self> {");
			w.indent();
			w.writeln("match name.as_str() {");
			w.indent();
			for (v in edecl.variants) {
				if (v.fields.length == 0) {
					w.writeln("\"" + v.name + "\" => Some(" + edecl.name + "::" + v.name + "),");
				} else {
					w.writeln("\"" + v.name + "\" => None,");
				}
			}
			w.writeln("_ => None,");
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
			if (allUnit) {
				w.newline();
				w.writeln("impl Default for " + edecl.name + " {");
				w.indent();
				w.writeln("fn default() -> Self {");
				w.indent();
				w.writeln(edecl.name + "::" + edecl.variants[0].name);
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
			}
			w.newline();
			w.writeln("impl std::fmt::Display for " + edecl.name + " {");
			w.indent();
			w.writeln("fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {");
			w.indent();
			if (allUnit) {
				w.writeln("f.write_str(self.__enum_constructor_str())");
			} else {
				w.writeln("match self {");
				w.indent();
				for (v in edecl.variants) {
					if (v.fields.length == 0) {
						w.writeln(edecl.name + "::" + v.name + " => f.write_str(\"" + v.name + "\"),");
					} else {
						var bindParts:Array<String> = [];
						var fmtParts:Array<String> = [];
						var argParts:Array<String> = [];
						for (f in v.fields) {
							var escName = RustImports.escapeFieldName(f.name);
							bindParts.push(escName);
							fmtParts.push(f.name + "={}");
							var isBoxed = switch (f.ty) {
								case TTyExt(RTBox(_)): true;
								case _: false;
							};
							var fTyUn = switch (f.ty) {
								case TTyExt(RTBox(inner)): inner;
								case _: f.ty;
							};
							var isArr2 = switch (fTyUn) {
								case TTyArray(TTyArray(_, _), _): true;
								case _: false;
							};
							var isArr = !isArr2 && (switch (fTyUn) {
								case TTyArray(_, _) | TTyScalar(TSBytes): true;
								case _: false;
							});
							var isOptArr = switch (fTyUn) {
								case TTyNullable(TTyArray(_, _)): true;
								case _: false;
							};
							var isOpt = !isOptArr && (switch (fTyUn) {
								case TTyNullable(_): true;
								case _: false;
							});
							var isFloat64 = switch (fTyUn) {
								case TTyFloat(64, _): true;
								case _: false;
							};
							var isFloat32 = switch (fTyUn) {
								case TTyFloat(32, _): true;
								case _: false;
							};
							var isOptElemArr = !isArr2 && (switch (fTyUn) {
								case TTyArray(TTyNullable(_), _): true;
								case _: false;
							});
							if (isArr2) {
								argParts.push("crate::boring_rt::fmt_slice2(" + escName + ")");
							} else if (isOptElemArr) {
								argParts.push("crate::boring_rt::fmt_opt_elem_slice(" + escName + ")");
							} else if (isArr) {
								argParts.push("crate::boring_rt::fmt_slice(" + escName + ")");
							} else if (isOptArr) {
								argParts.push("crate::boring_rt::fmt_opt_slice(" + escName + ")");
							} else if (isOpt) {
								argParts.push("crate::boring_rt::fmt_opt(" + (isBoxed ? "&**" : "") + escName + ")");
							} else if (isFloat64) {
								argParts.push("crate::boring_rt::fmt_float(*" + escName + ")");
							} else if (isFloat32) {
								argParts.push("crate::boring_rt::fmt_float_f32(*" + escName + ")");
							} else {
								argParts.push(escName);
							}
						}
						w.writeln(edecl.name + "::" + v.name + " { " + bindParts.join(", ") + " } => write!(f, \"" + v.name + "(" + fmtParts.join(", ") + ")\", " + argParts.join(", ") + "),");
					}
				}
				w.dedent();
				w.writeln("}");
			}
			w.dedent();
			w.writeln("}");
			w.dedent();
			w.writeln("}");
			if (allUnit && ctx.emitBeepEnumImpl) {
				w.newline();
				w.writeln("impl crate::beep_builtins::Enum for " + edecl.name + " {");
				w.indent();
				w.writeln("fn cases() -> Vec<Self> {");
				w.indent();
				w.writeln("Self::__all_enums()");
				w.dedent();
				w.writeln("}");
				w.writeln("fn from_name(s: &str) -> Option<Self> {");
				w.indent();
				w.writeln("match s.to_lowercase().as_str() {");
				w.indent();
				for (v in edecl.variants) {
					w.writeln("\"" + v.name.toLowerCase() + "\" => Some(" + edecl.name + "::" + v.name + "),");
				}
				w.writeln("_ => None,");
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
				w.dedent();
				w.writeln("}");
			}
		}
	}

	static function printConstOrStaticField(ctx:RustPrintContext, w:SourceWriter, field:TField<RustStmtExt, RustExprExt, RustTyExt>):Void {
		var visStr = printVisibility(field.visibility);
		var kw = switch (field.mutability) {
			case TMConst | TMFinal | TMLet: "const ";
			case TMVar: "static mut ";
		};
		var initStr = field.init == null ? "" : " = " + RustPrinterExpr.printRootExpr(ctx, field.init);
		var tyStr = RustPrinterType.printType(field.ty);
		if (tyStr == "&'static str" && StringTools.endsWith(initStr, ".to_string()")) {
			initStr = initStr.substr(0, initStr.length - ".to_string()".length);
		}
		w.writeln(visStr + kw + field.name + ": " + tyStr + initStr + ";");
	}

	static function printImplBlock(ctx:RustPrintContext, 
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
			printConstOrStaticField(ctx, w, c);
		}
		var i = 0;
		while (i < methods.length) {
			if (i > 0 || consts.length > 0) {
				w.newline();
			}
			printFunc(ctx, w, methods[i], false);
			i++;
		}
		w.dedent();
		w.writeln("}");
	}

	static function printTraitImpl(ctx:RustPrintContext, 
		w:SourceWriter,
		traitName:String,
		typeName:String,
		typeParams:Array<TTypeParam<RustTyExt>>,
		methods:Array<TFunc<RustStmtExt, RustExprExt, RustTyExt>>
	):Void {
		var tpDecl = RustPrinterType.printTypeParams(typeParams);
		var tpArgs = formatTypeParamNames(typeParams);
		var addAsAny = traitName.indexOf("<") < 0 && !isStdTrait(traitName);
		if (methods.length == 0 && !addAsAny) {
			w.writeln("impl" + tpDecl + " " + traitName + " for " + typeName + tpArgs + " {}");
			return;
		}
		w.writeln("impl" + tpDecl + " " + traitName + " for " + typeName + tpArgs + " {");
		w.indent();
		if (addAsAny) {
			w.writeln("fn __as_any(&self) -> &dyn std::any::Any where Self: 'static { self }");
		}
		var i = 0;
		while (i < methods.length) {
			if (i > 0 || addAsAny) {
				w.newline();
			}
			printFunc(ctx, w, methods[i], true);
			i++;
		}
		w.dedent();
		w.writeln("}");
	}

	static function escapeSuiteTestString(value:String):String {
		var out = StringTools.replace(value, "\\", "\\\\");
		out = StringTools.replace(out, '"', '\\"');
		out = StringTools.replace(out, "\n", "\\n");
		out = StringTools.replace(out, "\r", "\\r");
		out = StringTools.replace(out, "\t", "\\t");
		return out;
	}

	static function printTestSuite(
		ctx:RustPrintContext,
		w:SourceWriter,
		name:String,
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
			printFunc(ctx, w, sh, false);
		}
		for (h in helpers) {
			w.newline();
			printFunc(ctx, w, h, false);
		}
		for (tc in cases) {
			w.newline();
			w.writeln("#[test]");
			var rec = ctx.testSuiteRecords != null ? ctx.testSuiteRecords.get(name + "::" + tc.name) : null;
			if (rec != null && rec.excluded) {
				var idEsc = escapeSuiteTestString(rec.id);
				var nameEsc = escapeSuiteTestString(rec.name);
				w.writeln("fn " + tc.name + "() {");
				w.indent();
				w.writeln('crate::runtime::test::record_not_applicable("' + idEsc + '", "' + nameEsc + '");');
				w.dedent();
				w.writeln("}");
			} else if (rec != null) {
				var idEsc = escapeSuiteTestString(rec.id);
				var nameEsc = escapeSuiteTestString(rec.name);
				w.writeln("fn " + tc.name + "() {");
				w.indent();
				w.writeln('crate::runtime::test::run("' + idEsc + '", "' + nameEsc + '", || {');
				w.indent();
				if (tc.returnsResult) {
					w.writeln("let res = (|| {");
					w.indent();
					RustPrinterStmt.printStmts(ctx, w, tc.body);
					w.dedent();
					w.writeln("})();");
					w.writeln("match res {");
					w.indent();
					w.writeln("Ok(_) => {},");
					w.writeln("Err(e) => panic!(\"{:?}\", e),");
					w.dedent();
					w.writeln("}");
				} else {
					RustPrinterStmt.printStmts(ctx, w, tc.body);
				}
				w.dedent();
				w.writeln("});");
				w.dedent();
				w.writeln("}");
			} else if (tc.returnsResult) {
				w.writeln("fn " + tc.name + "() {");
				w.indent();
				w.writeln("let res = (|| {");
				w.indent();
				RustPrinterStmt.printStmts(ctx, w, tc.body);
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
				RustPrinterStmt.printBlock(ctx, w, tc.body);
				w.newline();
			}
		}
		w.dedent();
		w.writeln("}");
	}

	static function printDeclExt(ctx:RustPrintContext, w:SourceWriter, ext:RustDeclExt):Void {
		switch (ext) {
			case RDAttr(attr, inner):
				var printedAttr = switch (attr) {
					case RADerive(derives) if (derives.indexOf("PartialEq") < 0):
						switch (inner) {
							case DEnum(edecl) if (ctx.partialEqTypes.exists(edecl.name) && edecl.typeParams.length == 0):
								var next = derives.copy();
								next.push("PartialEq");
								RustPrinterType.printAttr(RADerive(next));
							case _:
								RustPrinterType.printAttr(attr);
						}
					case _:
						RustPrinterType.printAttr(attr);
				};
				w.writeln(printedAttr);
				printDecl(ctx, w, inner);
				switch (attr) {
					case RADerive(derives):
						switch (inner) {
							case DClass(sdecl) if (derives.indexOf("Debug") >= 0 && sdecl.typeParams.length == 0 && (sdecl.interfaces.length == 0 || (ctx.emitBeepEnumImpl && !structHasDisplayInterface(sdecl))) && !structHasToString(sdecl)):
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
								if (!structHasToString(sdecl) && (sdecl.interfaces.length == 0 || (ctx.emitBeepEnumImpl && !structHasDisplayInterface(sdecl)))) {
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
								}
								var rcEqParts:Array<String> = [];
								for (f in sdecl.fields) {
									var fnName = RustImports.escapeFieldName(f.name);
									switch (f.ty) {
										case TTyExt(RTRcRefCell(_)):
											rcEqParts.push("std::rc::Rc::ptr_eq(&self." + fnName + ", &other." + fnName + ")");
										case _:
									}
								}
								var eqParts:Array<String> = [];
								if (derives.indexOf("PartialEq") < 0 && (ctx.partialEqTypes.exists(sdecl.name) || rcEqParts.length > 0)) {
									if (!ctx.partialEqTypes.exists(sdecl.name) && rcEqParts.length > 0) {
										eqParts = rcEqParts;
									} else {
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
								if (derives.indexOf("PartialEq") < 0 && eqParts.length == 0 && !sdecl.isDataClass && !sdecl.isValueType) {
									w.newline();
									w.writeln("impl PartialEq for " + sdecl.name + " {");
									w.indent();
									w.writeln("fn eq(&self, other: &Self) -> bool {");
									w.indent();
									w.writeln("std::ptr::eq(self, other)");
									w.dedent();
									w.writeln("}");
									w.dedent();
									w.writeln("}");
								}
							case _:
						}
						switch (inner) {
							case DClass(sdecl) if (derives.indexOf("Debug") >= 0 && derives.indexOf("PartialEq") < 0 && sdecl.typeParams.length == 0 && sdecl.fields.length > 0 && !sdecl.isDataClass && !sdecl.isValueType && !ctx.partialEqTypes.exists(sdecl.name)):
								w.newline();
								w.writeln("impl PartialEq for " + sdecl.name + " {");
								w.indent();
								w.writeln("fn eq(&self, other: &Self) -> bool {");
								w.indent();
								w.writeln("std::ptr::eq(self, other)");
								w.dedent();
								w.writeln("}");
								w.dedent();
								w.writeln("}");
							case _:
						}
					case _:
				}
			case RDImplBlock(typeName, typeParams, methods, consts):
				printImplBlock(ctx, w, typeName, typeParams, methods, consts);
			case RDTraitImpl(traitName, typeName, typeParams, methods):
				printTraitImpl(ctx, w, traitName, typeName, typeParams, methods);
			case RDConstDecl(name, ty, value, visibility):
				w.writeln(
					printVisibility(visibility)
					+ "const "
					+ name
					+ ": "
					+ RustPrinterType.printType(ty)
					+ " = "
					+ RustPrinterExpr.printRootExpr(ctx, value)
					+ ";"
				);
			case RDStaticLazyLock(name, ty, init, mode, harnessTestThreads):
				if (name.toUpperCase() == name && name.toLowerCase() != name) {
					ctx.lazyLockStaticMap.set(name.toLowerCase(), name);
				}
				if (harnessTestThreads != null) {
					w.writeln("// rust-test-threads: " + harnessTestThreads);
				}
				var tyStr = RustPrinterType.printType(ty);
				var initStr = RustPrinterExpr.printRootExpr(ctx, init);
				var isReadOnlyArr = switch (ty) {
					case TTyArray(_, true): true;
					case _: false;
				};
				if (isReadOnlyArr && StringTools.startsWith(initStr, "vec![") && StringTools.endsWith(initStr, "]")) {
					initStr = "std::sync::Arc::from([" + initStr.substr(5, initStr.length - 6) + "])";
				}
				switch (mode) {
					case RSMImmutableLazy:
						var compressed = tryCompressStringTableInit(ctx, tyStr, initStr);
						if (compressed != null) {
							w.writeln("pub static " + name + ": std::sync::LazyLock<" + tyStr + "> = std::sync::LazyLock::new(|| {");
							w.indent();
							w.writeln("const __DATA: &str = " + compressed + ";");
							w.writeln("__DATA.split('|').map(|s| s.to_string()).collect()");
							w.dedent();
							w.writeln("});");
						} else {
							w.writeln("pub static " + name + ": std::sync::LazyLock<" + tyStr + "> = std::sync::LazyLock::new(|| " + initStr + ");");
						}
					case RSMThreadAffine:
						w.writeln("thread_local! {");
						w.indent();
						switch (ty) {
							case TTyExt(RTRcRefCell(inner)):
								var innerStr = RustPrinterType.printType(inner);
								var rcInit = switch (init.kind) {
									case EExt(RERcRefCellNew(raw)):
										"Rc::new(RefCell::new(" + RustPrinterExpr.printRootExpr(ctx, raw) + "))";
									case _:
										initStr;
								};
								w.writeln("pub static " + name + ": Rc<RefCell<" + innerStr + ">> = " + rcInit + ";");
							case TTyNullable(TTyExt(RTRcRefCell(inner))):
								var innerStr = RustPrinterType.printType(inner);
								w.writeln("pub static " + name + ": RefCell<Option<Rc<RefCell<" + innerStr + ">>>> = RefCell::new(" + initStr + ");");
							case _:
								w.writeln("pub static " + name + ": std::cell::RefCell<" + tyStr + "> = std::cell::RefCell::new(" + initStr + ");");
						}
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
				printImmutableRcStruct(ctx, w, sdecl, derives, useArc);
		}
	}

	static function printImmutableRcStruct(ctx:RustPrintContext, 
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
			effectiveDerives = [for (d in derives) if (d != "PartialEq" && d != "Eq" && d != "PartialOrd" && d != "Ord") d];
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
		if ((derives.indexOf("PartialEq") < 0 || emitManualRcPartialEq) && sdecl.typeParams.length == 0) {
			w.newline();
			w.writeln("impl PartialEq for " + sdecl.name + " {");
			w.indent();
			w.writeln("fn eq(&self, other: &Self) -> bool {");
			w.indent();
			w.writeln(ptrType + "::ptr_eq(&self.0, &other.0)");
			w.dedent();
			w.writeln("}");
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
			var prevStruct = ctx.currentStructName;
			ctx.currentStructName = sdecl.name;
			printImplBlock(ctx, w, sdecl.name, sdecl.typeParams, methods, sdecl.statics);
			ctx.currentStructName = prevStruct;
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
		} else if (derives.indexOf("Debug") >= 0 && sdecl.typeParams.length == 0 && (sdecl.interfaces.length == 0 || (ctx.emitBeepEnumImpl && !structHasDisplayInterface(sdecl)))) {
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
		}
		if (derives.indexOf("Debug") < 0 && sdecl.typeParams.length == 0 && sdecl.fields.length > 0) {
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
			if (!structHasToString(sdecl) && (sdecl.interfaces.length == 0 || (ctx.emitBeepEnumImpl && !structHasDisplayInterface(sdecl)))) {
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
			}
		}
		printRowRecordImpl(ctx, w, sdecl);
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

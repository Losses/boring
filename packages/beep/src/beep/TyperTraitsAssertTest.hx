package beep;

import std.Console;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;
import beep.TyperTraits;
import std.Test;

/**
 * Pure Boring assertion suite for TyperTraits (WU-12):
 *  - Orphan rule positive: local trait on foreign type, foreign trait on local type
 *  - Orphan rule negative: foreign trait on foreign type, generic impl<T> ForeignTrait for T, standard impl on anonymous record
 *  - Impl coherence / overlap: overlapping concrete, overlapping generic with alpha-renaming, non-overlapping concrete allowed
 *  - dyn object safety: vtable slot ordering + mut/writes/flow metadata tracked
 *  - dyn object safety negative: missing self receiver, generic method, Self return, Self param outside receiver
 *  - @structuralDerive: canonical traits (Eq, Hash, Display, Debug) on nested anonymous records, field vis respect, non-Eq degradation, rejects non-canonical trait / foreign trait / nominal record
 */
class TyperTraitsAssertTest {
	static var passed:Int = 0;
	static var failures:Int = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (!cond) {
			failures++;
			Console.log("ASSERT FAIL: " + label);
		} else {
			passed++;
		}
	}

	static function sp(file:String):Span {
		return {
			file: file,
			start: 0,
			end: 0,
			line: 1,
			col: 1
		};
	}

	static function attr(name:String, file:String):Attr {
		return {
			name: name,
			isColonMeta: false,
			args: [],
			span: sp(file)
		};
	}

	static function tyNamed(path:Array<String>, args:Array<TypeExpr>, file:String):TypeExpr {
		return TyNamed(path, args, sp(file));
	}

	static function tp(name:String, file:String):GenericParam {
		return {
			name: name,
			bounds: [],
			defaultType: null,
			span: sp(file)
		};
	}

	static function selfParam(isMut:Bool, file:String):Param {
		return {
			name: "self",
			ty: null,
			isInout: false,
			isMut: isMut,
			isSelf: true,
			defaultExpr: null,
			span: sp(file)
		};
	}

	static function param(name:String, ty:Null<TypeExpr>, file:String):Param {
		return {
			name: name,
			ty: ty,
			isInout: false,
			isMut: false,
			isSelf: false,
			defaultExpr: null,
			span: sp(file)
		};
	}

	static function mkMethod(
		name:String,
		params:Array<Param>,
		retType:Null<TypeExpr>,
		typeParams:Array<GenericParam>,
		effect:Null<EffectKind>,
		isFlow:Bool,
		file:String
	):FnDecl {
		return {
			vis: VPublic,
			attrs: [],
			effect: effect,
			isFlow: isFlow,
			isExtern: false,
			name: name,
			typeParams: typeParams,
			params: params,
			retType: retType,
			fromParam: null,
			whereBounds: [],
			body: null,
			span: sp(file)
		};
	}

	static function mkIface(name:String, methods:Array<FnDecl>, file:String):TopDecl {
		return DInterface({
			vis: VPublic,
			attrs: [],
			isExtern: false,
			name: name,
			typeParams: [],
			superBounds: [],
			assocTypes: [],
			methods: methods,
			span: sp(file)
		});
	}

	static function mkRecord(name:String, fields:Array<FieldDecl>, file:String):TopDecl {
		return DRecord({
			vis: VPublic,
			attrs: [],
			name: name,
			typeParams: [],
			fields: fields,
			methods: [],
			span: sp(file)
		});
	}

	static function mkGenRecord(name:String, tps:Array<GenericParam>, fields:Array<FieldDecl>, file:String):TopDecl {
		return DRecord({
			vis: VPublic,
			attrs: [],
			name: name,
			typeParams: tps,
			fields: fields,
			methods: [],
			span: sp(file)
		});
	}

	static function fieldDecl(name:String, ty:TypeExpr, vis:Visibility, order:Int, file:String):FieldDecl {
		return {
			vis: vis,
			attrs: [],
			name: name,
			ty: ty,
			defaultExpr: null,
			declOrder: order,
			span: sp(file)
		};
	}

	static function mkImpl(
		attrs:Array<Attr>,
		tps:Array<GenericParam>,
		iface:TypeExpr,
		target:TypeExpr,
		file:String
	):TopDecl {
		return DImpl({
			attrs: attrs,
			typeParams: tps,
			iface: iface,
			target: target,
			whereBounds: [],
			assocBindings: [],
			methods: [],
			span: sp(file)
		});
	}

	static function mkMod(modName:String, imports:Array<String>, decls:Array<TopDecl>):ModuleInput {
		var parts = modName.split(".");
		var imps:Array<ImportDecl> = [];
		var i = 0;
		while (i < imports.length) {
			imps.push({
				vis: VPrivate,
				path: imports[i].split("."),
				symbols: null,
				alias: null,
				span: sp(modName + ".beep")
			});
			i = i + 1;
		}
		return {
			packageName: parts.length > 0 ? parts[0] : "",
			moduleName: modName,
			file: modName + ".beep",
			ast: {
				name: parts,
				imports: imps,
				decls: decls,
				span: sp(modName + ".beep")
			}
		};
	}

	static function checkMods(mods:Array<ModuleInput>):Result<TypedProgram, Array<BeepTypeError>> {
		var symRes = TyperSymbols.build(mods);
		return switch (symRes) {
			case Ok(sym):
				Typer.typeCheck(sym);
			case Err(errs):
				var mapped:Array<BeepTypeError> = [];
				var i = 0;
				while (i < errs.length) {
					mapped.push({
						kind: TEUnknownIdentifier,
						message: errs[i].message,
						span: errs[i].span
					});
					i = i + 1;
				}
				Err(mapped);
		};
	}

	static function hasError(res:Result<TypedProgram, Array<BeepTypeError>>, kind:BeepTypeErrorKind):Bool {
		return countError(res, kind) > 0;
	}

	static function countError(res:Result<TypedProgram, Array<BeepTypeError>>, kind:BeepTypeErrorKind):Int {
		return switch (res) {
			case Ok(_): 0;
			case Err(errs):
				var count = 0;
				var i = 0;
				while (i < errs.length) {
					if (errs[i].kind == kind) count = count + 1;
					i = i + 1;
				}
				count;
		};
	}

	static function isOk(res:Result<TypedProgram, Array<BeepTypeError>>):Bool {
		return switch (res) {
			case Ok(_): true;
			case Err(_): false;
		};
	}

	static function testOrphanRules():Void {
		// Positive: local trait on foreign type.
		var r1 = checkMods([
			mkMod("pkgA.types", [], [mkRecord("Foreign", [], "pkgA.types.beep")]),
			mkMod("pkgB.traits", ["pkgA.types"], [
				mkIface("LocalTrait", [], "pkgB.traits.beep"),
				mkImpl([], [], tyNamed(["LocalTrait"], [], "pkgB.traits.beep"), tyNamed(["pkgA", "types", "Foreign"], [], "pkgB.traits.beep"), "pkgB.traits.beep")
			])
		]);
		assertTrue(isOk(r1), "orphan pos: local trait on foreign type");

		// Positive: foreign trait on local type.
		var r2 = checkMods([
			mkMod("pkgA.traits", [], [mkIface("ForeignTrait", [], "pkgA.traits.beep")]),
			mkMod("pkgB.types", ["pkgA.traits"], [
				mkRecord("LocalRec", [], "pkgB.types.beep"),
				mkImpl([], [], tyNamed(["pkgA", "traits", "ForeignTrait"], [], "pkgB.types.beep"), tyNamed(["LocalRec"], [], "pkgB.types.beep"), "pkgB.types.beep")
			])
		]);
		assertTrue(isOk(r2), "orphan pos: foreign trait on local type");

		// Negative: foreign trait on foreign type.
		var r3 = checkMods([
			mkMod("pkgA.traits", [], [mkIface("ForeignTrait", [], "pkgA.traits.beep")]),
			mkMod("pkgB.types", [], [mkRecord("ForeignRec", [], "pkgB.types.beep")]),
			mkMod("pkgC.orphan", ["pkgA.traits", "pkgB.types"], [
				mkImpl([], [], tyNamed(["pkgA", "traits", "ForeignTrait"], [], "pkgC.orphan.beep"), tyNamed(["pkgB", "types", "ForeignRec"], [], "pkgC.orphan.beep"), "pkgC.orphan.beep")
			])
		]);
		assertTrue(hasError(r3, TEOrphanImpl), "orphan neg: foreign trait on foreign type rejected");

		// Negative: generic impl<T> ForeignTrait for T must NOT bypass orphan rule.
		var r4 = checkMods([
			mkMod("pkgA.traits", [], [mkIface("ForeignTrait", [], "pkgA.traits.beep")]),
			mkMod("pkgB.orphan", ["pkgA.traits"], [
				mkImpl([], [tp("T", "pkgB.orphan.beep")], tyNamed(["pkgA", "traits", "ForeignTrait"], [], "pkgB.orphan.beep"), tyNamed(["T"], [], "pkgB.orphan.beep"), "pkgB.orphan.beep")
			])
		]);
		assertTrue(hasError(r4, TEOrphanImpl), "orphan neg: generic impl<T> ForeignTrait for T rejected");

		// Negative: standard impl on anonymous structural record rejected.
		var r5 = checkMods([
			mkMod("pkgA.main", [], [
				mkIface("Eq", [], "pkgA.main.beep"),
				mkImpl([], [], tyNamed(["Eq"], [], "pkgA.main.beep"), TyRecord([fieldDecl("x", tyNamed(["Int"], [], "pkgA.main.beep"), VPublic, 0, "pkgA.main.beep")], sp("pkgA.main.beep")), "pkgA.main.beep")
			])
		]);
		assertTrue(hasError(r5, TEOrphanImpl), "orphan neg: standard impl on anonymous record rejected");

		// Package helper sanity.
		assertTrue(TyperTraits.samePackage("pkgA.one", "pkgA.two"), "samePackage matches sibling modules");
		assertTrue(!TyperTraits.samePackage("pkgA.one", "pkgB.one"), "samePackage rejects different packages");
		assertTrue(!TyperTraits.samePackage("single", "pkgA.one"), "samePackage rejects mixed depth");
	}

	static function testImplOverlap():Void {
		// Positive: non-overlapping concrete impls.
		var rOk = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("Show", [], "pkgA.app.beep"),
				mkGenRecord("Box", [tp("T", "pkgA.app.beep")], [], "pkgA.app.beep"),
				mkImpl([], [], tyNamed(["Show"], [], "pkgA.app.beep"), tyNamed(["Box"], [tyNamed(["Int"], [], "pkgA.app.beep")], "pkgA.app.beep"), "pkgA.app.beep"),
				mkImpl([], [], tyNamed(["Show"], [], "pkgA.app.beep"), tyNamed(["Box"], [tyNamed(["String"], [], "pkgA.app.beep")], "pkgA.app.beep"), "pkgA.app.beep")
			])
		]);
		assertTrue(isOk(rOk), "overlap pos: non-overlapping concrete impls allowed");

		// Negative: duplicate concrete impl.
		var rDup = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("Show", [], "pkgA.app.beep"),
				mkRecord("Item", [], "pkgA.app.beep"),
				mkImpl([], [], tyNamed(["Show"], [], "pkgA.app.beep"), tyNamed(["Item"], [], "pkgA.app.beep"), "pkgA.app.beep"),
				mkImpl([], [], tyNamed(["Show"], [], "pkgA.app.beep"), tyNamed(["Item"], [], "pkgA.app.beep"), "pkgA.app.beep")
			])
		]);
		assertTrue(hasError(rDup, TEOverlappingImpl), "overlap neg: duplicate concrete impl rejected");

		// Negative: alpha-renamed generic impl overlap.
		var rGen = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("Show", [], "pkgA.app.beep"),
				mkGenRecord("Box", [tp("T", "pkgA.app.beep")], [], "pkgA.app.beep"),
				mkImpl([], [tp("T", "pkgA.app.beep")], tyNamed(["Show"], [], "pkgA.app.beep"), tyNamed(["Box"], [tyNamed(["T"], [], "pkgA.app.beep")], "pkgA.app.beep"), "pkgA.app.beep"),
				mkImpl([], [tp("U", "pkgA.app.beep")], tyNamed(["Show"], [], "pkgA.app.beep"), tyNamed(["Box"], [tyNamed(["U"], [], "pkgA.app.beep")], "pkgA.app.beep"), "pkgA.app.beep")
			])
		]);
		assertTrue(hasError(rGen, TEOverlappingImpl), "overlap neg: alpha-renamed generic impl rejected");

		// Negative: concrete impl overlapping generic impl.
		var rMix = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("Show", [], "pkgA.app.beep"),
				mkGenRecord("Box", [tp("T", "pkgA.app.beep")], [], "pkgA.app.beep"),
				mkImpl([], [tp("T", "pkgA.app.beep")], tyNamed(["Show"], [], "pkgA.app.beep"), tyNamed(["Box"], [tyNamed(["T"], [], "pkgA.app.beep")], "pkgA.app.beep"), "pkgA.app.beep"),
				mkImpl([], [], tyNamed(["Show"], [], "pkgA.app.beep"), tyNamed(["Box"], [tyNamed(["Int"], [], "pkgA.app.beep")], "pkgA.app.beep"), "pkgA.app.beep")
			])
		]);
		assertTrue(hasError(rMix, TEOverlappingImpl), "overlap neg: concrete impl overlapping generic impl rejected");
	}

	static function testDynObjectSafety():Void {
		// Positive: object-safe interface with explicit vtable slots & mut/writes/flow metadata.
		var rOk = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("Store", [
					mkMethod("get", [selfParam(false, "pkgA.app.beep")], tyNamed(["Int"], [], "pkgA.app.beep"), [], EReads, false, "pkgA.app.beep"),
					mkMethod("put", [selfParam(true, "pkgA.app.beep"), param("v", tyNamed(["Int"], [], "pkgA.app.beep"), "pkgA.app.beep")], tyNamed(["Unit"], [], "pkgA.app.beep"), [], EWrites, true, "pkgA.app.beep")
				], "pkgA.app.beep"),
				DFn({
					vis: VPublic,
					attrs: [],
					effect: null,
					isFlow: false,
					isExtern: false,
					name: "useStore",
					typeParams: [],
					params: [param("s", TyDyn(tyNamed(["Store"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: tyNamed(["Unit"], [], "pkgA.app.beep"),
					fromParam: null,
					whereBounds: [],
					body: null,
					span: sp("pkgA.app.beep")
				})
			])
		]);
		assertTrue(isOk(rOk), "dyn pos: object-safe interface accepted");
		switch (rOk) {
			case Ok(prog):
				var vt = prog.vtables.get("pkgA.app.Store");
				assertTrue(vt != null, "dyn pos: vtable layout recorded");
				if (vt != null) {
					assertTrue(vt.slots.length == 2, "dyn pos: 2 vtable slots");
					assertTrue(vt.slots[0].slotIndex == 0 && vt.slots[0].name == "get" && !vt.slots[0].isMutSelf && !vt.slots[0].hasWritesEffect && !vt.slots[0].hasFlowEffect, "dyn pos: slot 0 metadata");
					assertTrue(vt.slots[1].slotIndex == 1 && vt.slots[1].name == "put" && vt.slots[1].isMutSelf && vt.slots[1].hasWritesEffect && vt.slots[1].hasFlowEffect, "dyn pos: slot 1 mut/writes/flow metadata");
				}
			case Err(_):
		}

		// Negative: method missing self receiver.
		var rNoSelf = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("BadNoSelf", [
					mkMethod("create", [], tyNamed(["Int"], [], "pkgA.app.beep"), [], EPure, false, "pkgA.app.beep")
				], "pkgA.app.beep"),
				DFn({
					vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
					name: "f", typeParams: [],
					params: [param("x", TyDyn(tyNamed(["BadNoSelf"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: tyNamed(["Unit"], [], "pkgA.app.beep"),
					fromParam: null, whereBounds: [], body: null, span: sp("pkgA.app.beep")
				})
			])
		]);
		assertTrue(hasError(rNoSelf, TENotObjectSafe), "dyn neg: missing self receiver rejected");

		// Negative: generic method not object-safe.
		var rGenMethod = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("BadGen", [
					mkMethod("map", [selfParam(false, "pkgA.app.beep")], tyNamed(["Int"], [], "pkgA.app.beep"), [tp("T", "pkgA.app.beep")], EPure, false, "pkgA.app.beep")
				], "pkgA.app.beep"),
				DFn({
					vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
					name: "f", typeParams: [],
					params: [param("x", TyDyn(tyNamed(["BadGen"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: tyNamed(["Unit"], [], "pkgA.app.beep"),
					fromParam: null, whereBounds: [], body: null, span: sp("pkgA.app.beep")
				})
			])
		]);
		assertTrue(hasError(rGenMethod, TENotObjectSafe), "dyn neg: generic method rejected");

		// Negative: Self return not object-safe.
		var rSelfRet = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("BadSelfRet", [
					mkMethod("clone", [selfParam(false, "pkgA.app.beep")], TySelf(sp("pkgA.app.beep")), [], EPure, false, "pkgA.app.beep")
				], "pkgA.app.beep"),
				DFn({
					vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
					name: "f", typeParams: [],
					params: [param("x", TyDyn(tyNamed(["BadSelfRet"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: tyNamed(["Unit"], [], "pkgA.app.beep"),
					fromParam: null, whereBounds: [], body: null, span: sp("pkgA.app.beep")
				})
			])
		]);
		assertTrue(hasError(rSelfRet, TENotObjectSafe), "dyn neg: Self return rejected");

		// Negative: Self param outside receiver not object-safe.
		var rSelfParam = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("BadSelfParam", [
					mkMethod("eq", [selfParam(false, "pkgA.app.beep"), param("other", tyNamed(["Self"], [], "pkgA.app.beep"), "pkgA.app.beep")], tyNamed(["Bool"], [], "pkgA.app.beep"), [], EPure, false, "pkgA.app.beep")
				], "pkgA.app.beep"),
				DFn({
					vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
					name: "f", typeParams: [],
					params: [param("x", TyDyn(tyNamed(["BadSelfParam"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: tyNamed(["Unit"], [], "pkgA.app.beep"),
					fromParam: null, whereBounds: [], body: null, span: sp("pkgA.app.beep")
				})
			])
		]);
		assertTrue(hasError(rSelfParam, TENotObjectSafe), "dyn neg: Self param outside receiver rejected");

		// Regression P2-1: non-object-safe dyn BadIface referenced multiple times across signatures emits TENotObjectSafe exactly once.
		var rDupDyn = checkMods([
			mkMod("pkgA.app", [], [
				mkIface("BadMulti", [
					mkMethod("create", [], tyNamed(["Int"], [], "pkgA.app.beep"), [], EPure, false, "pkgA.app.beep")
				], "pkgA.app.beep"),
				DFn({
					vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
					name: "f1", typeParams: [],
					params: [param("x", TyDyn(tyNamed(["BadMulti"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: TyDyn(tyNamed(["BadMulti"], [], "pkgA.app.beep"), sp("pkgA.app.beep")),
					fromParam: null, whereBounds: [], body: null, span: sp("pkgA.app.beep")
				}),
				DFn({
					vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
					name: "f2", typeParams: [],
					params: [param("y", TyDyn(tyNamed(["BadMulti"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: tyNamed(["Unit"], [], "pkgA.app.beep"),
					fromParam: null, whereBounds: [], body: null, span: sp("pkgA.app.beep")
				})
			])
		]);
		assertTrue(countError(rDupDyn, TENotObjectSafe) == 1, "dyn reg P2-1: duplicate BadMulti refs emit TENotObjectSafe once");

		// Regression P2-2: dyn MyRecord (non-interface named type) must emit TEInvalidTraitBound (and dedupe repeated refs).
		var rDynRec = checkMods([
			mkMod("pkgA.app", [], [
				mkRecord("MyRecord", [fieldDecl("x", tyNamed(["Int"], [], "pkgA.app.beep"), VPublic, 0, "pkgA.app.beep")], "pkgA.app.beep"),
				DFn({
					vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
					name: "g1", typeParams: [],
					params: [param("r", TyDyn(tyNamed(["MyRecord"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: tyNamed(["Unit"], [], "pkgA.app.beep"),
					fromParam: null, whereBounds: [], body: null, span: sp("pkgA.app.beep")
				}),
				DFn({
					vis: VPublic, attrs: [], effect: null, isFlow: false, isExtern: false,
					name: "g2", typeParams: [],
					params: [param("r2", TyDyn(tyNamed(["MyRecord"], [], "pkgA.app.beep"), sp("pkgA.app.beep")), "pkgA.app.beep")],
					retType: tyNamed(["Unit"], [], "pkgA.app.beep"),
					fromParam: null, whereBounds: [], body: null, span: sp("pkgA.app.beep")
				})
			])
		]);
		assertTrue(countError(rDynRec, TEInvalidTraitBound) == 1, "dyn reg P2-2: dyn MyRecord emits TEInvalidTraitBound once");
	}

	static function testStructuralDerive():Void {
		// Positive: @structuralDerive on canonical Eq for generic anonymous record param.
		var rOk = checkMods([
			mkMod("pkgA.traits", [], [
				mkIface("Eq", [], "pkgA.traits.beep"),
				mkImpl([attr("structuralDerive", "pkgA.traits.beep")], [tp("R", "pkgA.traits.beep")], tyNamed(["Eq"], [], "pkgA.traits.beep"), tyNamed(["R"], [], "pkgA.traits.beep"), "pkgA.traits.beep")
			])
		]);
		assertTrue(isOk(rOk), "structuralDerive pos: canonical Eq allowed in defining package");

		// Negative: non-canonical trait rejected.
		var rBadTrait = checkMods([
			mkMod("pkgA.traits", [], [
				mkIface("Custom", [], "pkgA.traits.beep"),
				mkImpl([attr("structuralDerive", "pkgA.traits.beep")], [tp("R", "pkgA.traits.beep")], tyNamed(["Custom"], [], "pkgA.traits.beep"), tyNamed(["R"], [], "pkgA.traits.beep"), "pkgA.traits.beep")
			])
		]);
		assertTrue(hasError(rBadTrait, TEInvalidStructuralDerive), "structuralDerive neg: non-canonical trait rejected");

		// Negative: @structuralDerive on nominal record rejected (never overrides nominal impl).
		var rNom = checkMods([
			mkMod("pkgA.traits", [], [
				mkIface("Eq", [], "pkgA.traits.beep"),
				mkRecord("Named", [], "pkgA.traits.beep"),
				mkImpl([attr("structuralDerive", "pkgA.traits.beep")], [], tyNamed(["Eq"], [], "pkgA.traits.beep"), tyNamed(["Named"], [], "pkgA.traits.beep"), "pkgA.traits.beep")
			])
		]);
		assertTrue(hasError(rNom, TEInvalidStructuralDerive), "structuralDerive neg: nominal record rejected");

		// Negative: @structuralDerive outside trait's defining package rejected.
		var rForeign = checkMods([
			mkMod("pkgA.traits", [], [mkIface("Eq", [], "pkgA.traits.beep")]),
			mkMod("pkgB.app", ["pkgA.traits"], [
				mkImpl([attr("structuralDerive", "pkgB.app.beep")], [tp("R", "pkgB.app.beep")], tyNamed(["pkgA", "traits", "Eq"], [], "pkgB.app.beep"), tyNamed(["R"], [], "pkgB.app.beep"), "pkgB.app.beep")
			])
		]);
		assertTrue(hasError(rForeign, TEOrphanImpl), "structuralDerive neg: foreign trait rejected");

		// Direct helper tests: nested records, field vis respect, non-Eq natural degradation.
		var subst = new HashMap<Int, BeepType>();
		var types = new HashMap<String, TypeDeclScheme>();
		var emptyLookup = function(m:String, n:String):Null<TypeDeclScheme> {
			return types.get(m + "." + n);
		};
		var nestedEq:Array<BeepRecordField> = [
			{ name: "id", ty: BTInt, declOrder: 0 },
			{ name: "inner", ty: BTRecord([{ name: "label", ty: BTString, declOrder: 0 }]), declOrder: 1 }
		];
		assertTrue(TyperTraits.recordSatisfiesStructuralTrait(nestedEq, null, "pkgA.app", "pkgA.app", "Eq", subst, emptyLookup, 0), "structuralDerive pos: nested anonymous Eq");
		assertTrue(TyperTraits.recordSatisfiesStructuralTrait(nestedEq, null, "pkgA.app", "pkgA.app", "Display", subst, emptyLookup, 0), "structuralDerive pos: nested anonymous Display");
		assertTrue(TyperTraits.recordSatisfiesStructuralTrait(nestedEq, null, "pkgA.app", "pkgA.app", "Hash", subst, emptyLookup, 0), "structuralDerive pos: nested anonymous Hash");
		assertTrue(TyperTraits.recordSatisfiesStructuralTrait(nestedEq, null, "pkgA.app", "pkgA.app", "Debug", subst, emptyLookup, 0), "structuralDerive pos: nested anonymous Debug");

		var nonEq:Array<BeepRecordField> = [
			{ name: "id", ty: BTInt, declOrder: 0 },
			{ name: "cb", ty: BTFn([], BTUnit, false), declOrder: 1 }
		];
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(nonEq, null, "pkgA.app", "pkgA.app", "Eq", subst, emptyLookup, 0), "structuralDerive deg: fn field degrades Eq");
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(nonEq, null, "pkgA.app", "pkgA.app", "Hash", subst, emptyLookup, 0), "structuralDerive deg: fn field degrades Hash");

		var privFields:Array<BeepRecordField> = [
			{ name: "pubField", ty: BTInt, declOrder: 0 },
			{ name: "secret", ty: BTString, declOrder: 1 }
		];
		var privVis:Array<Visibility> = [VPublic, VPrivate];
		assertTrue(TyperTraits.recordSatisfiesStructuralTrait(privFields, privVis, "pkgA.app", "pkgA.app", "Eq", subst, emptyLookup, 0), "structuralDerive vis: private field visible in same module");
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(privFields, privVis, "pkgA.app", "pkgB.other", "Eq", subst, emptyLookup, 0), "structuralDerive vis: hidden private field degrades Eq cross-module");
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(privFields, privVis, "pkgA.app", "pkgB.other", "Display", subst, emptyLookup, 0), "structuralDerive vis: hidden private field degrades Display cross-module");

		// Generic substitution, opaque nominal rejection, recursive enum cycle handling.
		var genTypes = new HashMap<String, TypeDeclScheme>();
		var genLookup = function(m:String, n:String):Null<TypeDeclScheme> {
			return genTypes.get(m + "." + n);
		};
		var s = sp("pkgA.app.beep");
		genTypes.set("pkgA.app.Box", {
			moduleName: "pkgA.app",
			name: "Box",
			typeParams: [{ id: 10, name: "T", bounds: [], defaultType: null, span: s }],
			isRecord: true,
			isEnum: false,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [{ name: "val", ty: BTTypeParam(10, "T"), declOrder: 0 }],
			fieldVis: [VPublic],
			variants: [],
			ifaceMethods: [],
			span: s
		});
		genTypes.set("pkgA.app.Handle", {
			moduleName: "pkgA.app",
			name: "Handle",
			typeParams: [{ id: 11, name: "T", bounds: [], defaultType: null, span: s }],
			isRecord: false,
			isEnum: false,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [],
			fieldVis: [],
			variants: [],
			ifaceMethods: [],
			span: s
		});
		var boxIntField:Array<BeepRecordField> = [{ name: "b", ty: BTNamed("pkgA.app", "Box", [BTInt]), declOrder: 0 }];
		var boxFnField:Array<BeepRecordField> = [{ name: "b", ty: BTNamed("pkgA.app", "Box", [BTFn([], BTUnit, false)]), declOrder: 0 }];
		var opaqueHandleField:Array<BeepRecordField> = [{ name: "h", ty: BTNamed("pkgA.app", "Handle", [BTInt]), declOrder: 0 }];
		assertTrue(TyperTraits.recordSatisfiesStructuralTrait(boxIntField, null, "pkgA.app", "pkgA.app", "Eq", subst, genLookup, 0), "structuralDerive pos: Box<Int> derives Eq");
		assertTrue(TyperTraits.recordSatisfiesStructuralTrait(boxIntField, null, "pkgA.app", "pkgA.app", "Display", subst, genLookup, 0), "structuralDerive pos: Box<Int> derives Display");
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(boxFnField, null, "pkgA.app", "pkgA.app", "Eq", subst, genLookup, 0), "structuralDerive neg: Box<fn()->Unit> rejects Eq");
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(opaqueHandleField, null, "pkgA.app", "pkgA.app", "Eq", subst, genLookup, 0), "structuralDerive neg: opaque Handle<Int> rejects Eq");

		// Private closure field cross-module rejected for Codec and Display.
		var privCbFields:Array<BeepRecordField> = [
			{ name: "pubId", ty: BTInt, declOrder: 0 },
			{ name: "cb", ty: BTFn([], BTUnit, false), declOrder: 1 }
		];
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(privCbFields, privVis, "pkgA.app", "pkgB.other", "Codec", subst, emptyLookup, 0), "structuralDerive neg: private closure rejects Codec cross-module");
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(privCbFields, privVis, "pkgA.app", "pkgB.other", "Display", subst, emptyLookup, 0), "structuralDerive neg: private closure rejects Display cross-module");
		assertTrue(!TyperTraits.recordSatisfiesStructuralTrait(privCbFields, privVis, "pkgA.app", "pkgB.other", "Debug", subst, emptyLookup, 0), "structuralDerive neg: private closure rejects Debug cross-module");

		// Overlapping union impls rejected by checkImplOverlap / typesUnifyAlpha.
		var uErrors:Array<BeepTypeError> = [];
		var existingUnion:ImplEntry = {
			moduleName: "pkgA.app",
			ifaceModule: "pkgA.app",
			ifaceName: "Eq",
			ifaceArgs: [],
			target: BTUnion([BTString, BTInt]),
			typeParams: [],
			isStructuralDerive: false,
			span: s
		};
		var candUnion:ImplEntry = {
			moduleName: "pkgA.app",
			ifaceModule: "pkgA.app",
			ifaceName: "Eq",
			ifaceArgs: [],
			target: BTUnion([BTTypeParam(99, "T"), BTInt]),
			typeParams: [{ id: 99, name: "T", bounds: [], defaultType: null, span: s }],
			isStructuralDerive: false,
			span: s
		};
		assertTrue(!TyperTraits.checkImplOverlap(candUnion, [existingUnion], subst, uErrors), "implOverlap neg: (T | Int) overlaps (String | Int)");
		assertTrue(uErrors.length == 1 && uErrors[0].kind == TEOverlappingImpl, "implOverlap neg: emits TEOverlappingImpl");
		var uErrors2:Array<BeepTypeError> = [];
		var candUnionReordered:ImplEntry = {
			moduleName: "pkgA.app",
			ifaceModule: "pkgA.app",
			ifaceName: "Eq",
			ifaceArgs: [],
			target: BTUnion([BTInt, BTString]),
			typeParams: [],
			isStructuralDerive: false,
			span: s
		};
		assertTrue(!TyperTraits.checkImplOverlap(candUnionReordered, [existingUnion], subst, uErrors2), "implOverlap neg: (Int | String) overlaps (String | Int)");
		var uErrors3:Array<BeepTypeError> = [];
		var candUnionDisjoint:ImplEntry = {
			moduleName: "pkgA.app",
			ifaceModule: "pkgA.app",
			ifaceName: "Eq",
			ifaceArgs: [],
			target: BTUnion([BTBool, BTFloat]),
			typeParams: [],
			isStructuralDerive: false,
			span: s
		};
		assertTrue(TyperTraits.checkImplOverlap(candUnionDisjoint, [existingUnion], subst, uErrors3), "implOverlap pos: (Bool | Float) does not overlap (String | Int)");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testOrphanRules();
		testImplOverlap();
		testDynObjectSafety();
		testStructuralDerive();
		Console.log("TyperTraitsAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperTraitsAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperTraitsAssertTest failures");
		Test.ok(passed > 0, "TyperTraitsAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

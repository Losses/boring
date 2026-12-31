package beep;

import std.Console;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast.Span;
import beep.Typer.BeepEnumVariant;
import beep.Typer.BeepRecordField;
import beep.Typer.BeepType;
import beep.Typer.BeepVariantPayload;
import beep.Typer.FnScheme;
import beep.Typer.GenericParamInfo;
import beep.Typer.ParamScheme;
import beep.Typer.TypeDeclScheme;
import beep.Typer.TypedFn;
import beep.Typer.TypedModule;
import beep.Typer.TypedProgram;
import beep.TyperMono;
import beep.TyperNumerics;
import beep.TyperTraits.VTableLayout;
import std.Test;

/**
 * Standalone assertion suite for Beep monomorphization:
 * covers generic function instantiation, nested generic records, canonical signature
 * deduplication (`fn$SynSig` / `type$SynSig`), self-recursive generic types,
 * infinite polymorphic recursion / depth-limit negative assertions, arity/unresolved
 * errors, and `collectFromTypedProgram`.
 */
class TyperMonoAssertTest {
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

	static function mkParam(id:Int, name:String, file:String):GenericParamInfo {
		return {
			id: id,
			name: name,
			bounds: [],
			defaultType: null,
			span: sp(file)
		};
	}

	static function mkFnScheme(
		modName:String,
		name:String,
		typeParams:Array<GenericParamInfo>,
		params:Array<ParamScheme>,
		retType:BeepType,
		file:String
	):FnScheme {
		return {
			moduleName: modName,
			name: name,
			typeParams: typeParams,
			params: params,
			retType: retType,
			isFlow: false,
			isHostBoundary: false,
			span: sp(file)
		};
	}

	static function mkRecordScheme(
		modName:String,
		name:String,
		typeParams:Array<GenericParamInfo>,
		fields:Array<BeepRecordField>,
		file:String
	):TypeDeclScheme {
		return {
			moduleName: modName,
			name: name,
			typeParams: typeParams,
			isRecord: true,
			isEnum: false,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: fields,
			fieldVis: [],
			variants: [],
			ifaceMethods: [],
			span: sp(file)
		};
	}

	static function mkEnumScheme(
		modName:String,
		name:String,
		typeParams:Array<GenericParamInfo>,
		variants:Array<BeepEnumVariant>,
		file:String
	):TypeDeclScheme {
		return {
			moduleName: modName,
			name: name,
			typeParams: typeParams,
			isRecord: false,
			isEnum: true,
			isInterface: false,
			isAlias: false,
			isHostClass: false,
			hasCustomImpl: false,
			aliasTarget: null,
			fields: [],
			fieldVis: [],
			variants: variants,
			ifaceMethods: [],
			span: sp(file)
		};
	}

	static function mkEmptyProgram(modName:String):{prog:TypedProgram, mod:TypedModule} {
		var mod:TypedModule = {
			moduleName: modName,
			fns: new HashMap<String, TypedFn>(),
			fnOrder: [],
			fnSchemes: new HashMap<String, FnScheme>(),
			typeSchemes: new HashMap<String, TypeDeclScheme>(),
			typeOrder: [],
			constTypes: new HashMap<String, BeepType>()
		};
		var modules = new HashMap<String, TypedModule>();
		modules.set(modName, mod);
		var prog:TypedProgram = {
			modules: modules,
			moduleOrder: [modName],
			impls: [],
			vtables: new HashMap<String, VTableLayout>(),
			vtableOrder: [],
			originByCanonical: new HashMap<String, beep.Typer.RecordOrigin>(),
			originCanonicalOrder: [],
			arithSemantics: [],
			numericPolicy: TyperNumerics.defaultPolicy(),
			floatRoles: [],
			mathCalls: [],
			canonicalFloatKeys: [],
			hostInt64Abis: [],
			ownershipReport: null
		};
		return {prog: prog, mod: mod};
	}

	static function hasMonoErr(errs:Array<MonoError>, kind:MonoErrorKind):Bool {
		var i = 0;
		while (i < errs.length) {
			if (errs[i].kind == kind) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function testGenericFunctionsAndDedup():Void {
		var f = "mono_fn.beep";
		var built = mkEmptyProgram("app");
		var tpT = mkParam(1, "T", f);
		var tpU = mkParam(2, "U", f);

		built.mod.fnSchemes.set("id", mkFnScheme(
			"app",
			"id",
			[tpT],
			[{name: "x", ty: BTTypeParam(1, "T"), isInout: false, isMut: false, span: sp(f)}],
			BTTypeParam(1, "T"),
			f
		));
		built.mod.fnSchemes.set("makePair", mkFnScheme(
			"app",
			"makePair",
			[tpT, tpU],
			[
				{name: "a", ty: BTTypeParam(1, "T"), isInout: false, isMut: false, span: sp(f)},
				{name: "b", ty: BTTypeParam(2, "U"), isInout: false, isMut: false, span: sp(f)}
			],
			BTTuple([BTTypeParam(1, "T"), BTTypeParam(2, "U")]),
			f
		));

		var seeds:Array<MonoRequest> = [
			{kind: MRFunction, moduleName: "app", name: "id", typeArgs: [BTInt], span: sp(f)},
			{kind: MRFunction, moduleName: "app", name: "id", typeArgs: [BTInt], span: sp(f)},
			{kind: MRFunction, moduleName: "app", name: "id", typeArgs: [BTString], span: sp(f)},
			{kind: MRFunction, moduleName: "app", name: "makePair", typeArgs: [BTInt, BTString], span: sp(f)},
			{kind: MRFunction, moduleName: "app", name: "makePair", typeArgs: [BTInt, BTString], span: sp(f)}
		];

		switch (TyperMono.monomorphize(built.prog, seeds)) {
			case Ok(mp):
				assertTrue(mp.fnOrder.length == 3, "dedup produces 3 unique fn instances");
				assertTrue(mp.dedupCount == 2, "dedupCount equals 2 duplicate fn requests");
				var idIntKey = TyperMono.mangleFnName("app", "id", [BTInt]);
				var idStrKey = TyperMono.mangleFnName("app", "id", [BTString]);
				var pairKey = TyperMono.mangleFnName("app", "makePair", [BTInt, BTString]);
				assertTrue(mp.fns.exists(idIntKey), "id$Int instance exists");
				assertTrue(mp.fns.exists(idStrKey), "id$String instance exists");
				assertTrue(mp.fns.exists(pairKey), "makePair$Int_String instance exists");
				assertTrue(idIntKey == "app.id$Int", "canonical fn$SynSig matches app.id$Int");
				assertTrue(pairKey == "app.makePair$Int_String", "canonical fn$SynSig matches app.makePair$Int_String");
				var idIntInst = mp.fns.get(idIntKey);
				assertTrue(idIntInst != null && idIntInst.retType == BTInt, "id$Int return type substituted to Int");
			case Err(errs):
				assertTrue(false, "expected Ok for generic fn + dedup, got " + errs[0].message);
		}
	}

	static function testNestedGenericRecords():Void {
		var f = "mono_rec.beep";
		var built = mkEmptyProgram("app");
		var tpT = mkParam(1, "T", f);
		var tpU = mkParam(2, "U", f);

		built.mod.typeSchemes.set("Box", mkRecordScheme("app", "Box", [tpT], [
			{name: "value", ty: BTTypeParam(1, "T"), declOrder: 0}
		], f));
		built.mod.typeOrder.push("Box");

		built.mod.typeSchemes.set("Pair", mkRecordScheme("app", "Pair", [tpT, tpU], [
			{name: "first", ty: BTTypeParam(1, "T"), declOrder: 0},
			{name: "second", ty: BTTypeParam(2, "U"), declOrder: 1}
		], f));
		built.mod.typeOrder.push("Pair");

		built.mod.typeSchemes.set("Outer", mkRecordScheme("app", "Outer", [tpT], [
			{name: "boxed", ty: BTNamed("app", "Box", [BTTypeParam(1, "T")]), declOrder: 0},
			{name: "paired", ty: BTNamed("app", "Pair", [BTNamed("app", "Box", [BTTypeParam(1, "T")]), BTInt]), declOrder: 1}
		], f));
		built.mod.typeOrder.push("Outer");

		var seeds:Array<MonoRequest> = [
			{kind: MRType, moduleName: "app", name: "Outer", typeArgs: [BTString], span: sp(f)},
			{kind: MRType, moduleName: "app", name: "Box", typeArgs: [BTString], span: sp(f)}
		];

		switch (TyperMono.monomorphize(built.prog, seeds)) {
			case Ok(mp):
				var outerKey = TyperMono.mangleTypeName("app", "Outer", [BTString]);
				var boxKey = TyperMono.mangleTypeName("app", "Box", [BTString]);
				var pairKey = TyperMono.mangleTypeName("app", "Pair", [BTNamed("app", "Box", [BTString]), BTInt]);
				assertTrue(mp.types.exists(outerKey), "Outer$String instantiated");
				assertTrue(mp.types.exists(boxKey), "nested Box$String instantiated");
				assertTrue(mp.types.exists(pairKey), "nested Pair$Box<String>_Int instantiated");
				assertTrue(mp.typeOrder.length == 3, "exact 3 unique nested record instances");
				// Box$String is enqueued 4 times: explicit seed, Outer.boxed, Pair type arg, and Pair.first.
				assertTrue(mp.dedupCount == 3, "Box$String deduplicated 3 times across explicit seed and nested refs");
			case Err(errs):
				assertTrue(false, "expected Ok for nested records, got " + errs[0].message);
		}
	}

	static function testRecursiveGenericTypeAndCycleGuard():Void {
		var f = "mono_cyc.beep";
		var built = mkEmptyProgram("app");
		var tpT = mkParam(1, "T", f);

		built.mod.typeSchemes.set("Option", mkEnumScheme("app", "Option", [tpT], [
			{name: "None", payload: BVPUnit, declOrder: 0, span: sp(f)},
			{name: "Some", payload: BVPTuple([BTTypeParam(1, "T")]), declOrder: 1, span: sp(f)}
		], f));
		built.mod.typeOrder.push("Option");

		// Self-recursive generic linked list node: Node<T> { head: T, tail: Option<Node<T>> }
		built.mod.typeSchemes.set("Node", mkRecordScheme("app", "Node", [tpT], [
			{name: "head", ty: BTTypeParam(1, "T"), declOrder: 0},
			{name: "tail", ty: BTNamed("app", "Option", [BTNamed("app", "Node", [BTTypeParam(1, "T")])]), declOrder: 1}
		], f));
		built.mod.typeOrder.push("Node");

		var seeds:Array<MonoRequest> = [
			{kind: MRType, moduleName: "app", name: "Node", typeArgs: [BTInt], span: sp(f)}
		];

		switch (TyperMono.monomorphize(built.prog, seeds)) {
			case Ok(mp):
				var nodeKey = TyperMono.mangleTypeName("app", "Node", [BTInt]);
				var optKey = TyperMono.mangleTypeName("app", "Option", [BTNamed("app", "Node", [BTInt])]);
				assertTrue(mp.types.exists(nodeKey), "recursive Node$Int instantiated");
				assertTrue(mp.types.exists(optKey), "recursive Option$Node<Int> instantiated");
				assertTrue(mp.typeOrder.length == 2, "recursive Node<Int> terminates with 2 unique types");
				assertTrue(mp.dedupCount >= 1, "cycle guard deduplicates back-edge to Node$Int");
			case Err(errs):
				assertTrue(false, "expected Ok for self-recursive Node<Int>, got " + errs[0].message);
		}
	}

	static function testInfinitePolymorphicRecursionGuard():Void {
		var f = "mono_inf.beep";
		var built = mkEmptyProgram("app");
		var tpT = mkParam(1, "T", f);

		built.mod.typeSchemes.set("Wrap", mkRecordScheme("app", "Wrap", [tpT], [
			{name: "val", ty: BTTypeParam(1, "T"), declOrder: 0}
		], f));
		built.mod.typeOrder.push("Wrap");

		// Infinite polymorphic recursion: Grow<T> { next: Grow<Wrap<T>> }
		built.mod.typeSchemes.set("Grow", mkRecordScheme("app", "Grow", [tpT], [
			{name: "next", ty: BTNamed("app", "Grow", [BTNamed("app", "Wrap", [BTTypeParam(1, "T")])]), declOrder: 0}
		], f));
		built.mod.typeOrder.push("Grow");

		var seeds:Array<MonoRequest> = [
			{kind: MRType, moduleName: "app", name: "Grow", typeArgs: [BTInt], span: sp(f)}
		];

		switch (TyperMono.monomorphize(built.prog, seeds, 6, 64)) {
			case Ok(_):
				assertTrue(false, "expected Err for infinite polymorphic recursion");
			case Err(errs):
				assertTrue(
					hasMonoErr(errs, MEInfiniteRecursion) || hasMonoErr(errs, MEDepthExceeded),
					"infinite polymorphic recursion rejected with explicit guard error"
				);
		}
	}

	static function testArityAndUnresolvedErrors():Void {
		var f = "mono_err.beep";
		var built = mkEmptyProgram("app");
		var tpT = mkParam(1, "T", f);
		built.mod.fnSchemes.set("id", mkFnScheme(
			"app",
			"id",
			[tpT],
			[{name: "x", ty: BTTypeParam(1, "T"), isInout: false, isMut: false, span: sp(f)}],
			BTTypeParam(1, "T"),
			f
		));

		var badArity:Array<MonoRequest> = [
			{kind: MRFunction, moduleName: "app", name: "id", typeArgs: [BTInt, BTString], span: sp(f)}
		];
		switch (TyperMono.monomorphize(built.prog, badArity)) {
			case Ok(_): assertTrue(false, "expected arity mismatch Err");
			case Err(errs): assertTrue(hasMonoErr(errs, MEArityMismatch), "arity mismatch reports MEArityMismatch");
		}

		var missing:Array<MonoRequest> = [
			{kind: MRType, moduleName: "app", name: "DoesNotExist", typeArgs: [BTInt], span: sp(f)}
		];
		switch (TyperMono.monomorphize(built.prog, missing)) {
			case Ok(_): assertTrue(false, "expected unresolved generic Err");
			case Err(errs): assertTrue(hasMonoErr(errs, MEUnresolvedGeneric), "missing generic reports MEUnresolvedGeneric");
		}
	}

	static function testCollectFromTypedProgram():Void {
		var f = "mono_collect.beep";
		var built = mkEmptyProgram("app");
		var tpT = mkParam(1, "T", f);
		built.mod.typeSchemes.set("Cell", mkRecordScheme("app", "Cell", [tpT], [
			{name: "v", ty: BTTypeParam(1, "T"), declOrder: 0}
		], f));
		built.mod.typeOrder.push("Cell");

		var useCellScheme = mkFnScheme(
			"app",
			"useCell",
			[],
			[{name: "c", ty: BTNamed("app", "Cell", [BTBool]), isInout: false, isMut: false, span: sp(f)}],
			BTNamed("app", "Cell", [BTBool]),
			f
		);
		built.mod.fnSchemes.set("useCell", useCellScheme);
		built.mod.fns.set("useCell", {
			moduleName: "app",
			name: "useCell",
			scheme: useCellScheme,
			vars: [],
			nextVarId: 0,
			inferredRet: BTNamed("app", "Cell", [BTBool]),
			span: sp(f)
		});
		built.mod.fnOrder.push("useCell");

		var seeds = TyperMono.collectFromTypedProgram(built.prog);
		assertTrue(seeds.length >= 2, "collectFromTypedProgram discovers Cell<Bool> requests");
		switch (TyperMono.monomorphize(built.prog, seeds)) {
			case Ok(mp):
				var cellKey = TyperMono.mangleTypeName("app", "Cell", [BTBool]);
				assertTrue(mp.types.exists(cellKey), "collected Cell$Bool instantiated");
				assertTrue(mp.typeOrder.length == 1, "collected Cell$Bool deduplicated to 1 instance");
			case Err(errs):
				assertTrue(false, "expected Ok for collected program, got " + errs[0].message);
		}
	}

	static function testCollisionFreeManglingAndNegativeLitInt():Void {
		var sigDot = TyperMono.canonicalTypeSig(BTLitStr("a.b"));
		var sigUnder = TyperMono.canonicalTypeSig(BTLitStr("a_b"));
		assertTrue(sigDot != sigUnder, "BTLitStr('a.b') and BTLitStr('a_b') produce distinct mangled names");
		assertTrue(sigDot.indexOf("-") < 0 && sigUnder.indexOf("-") < 0, "string literal mangled names contain no bare '-'");

		var namedA = TyperMono.canonicalTypeSig(BTNamed("a", "b_c", []));
		var namedB = TyperMono.canonicalTypeSig(BTNamed("a.b", "c", []));
		var namedC = TyperMono.canonicalTypeSig(BTNamed("a_b", "c", []));
		assertTrue(namedA != namedB && namedB != namedC && namedA != namedC, "BTNamed module/type separators and escaping do not collide");

		var negSig = TyperMono.canonicalTypeSig(BTLitInt(-5));
		var posSig = TyperMono.canonicalTypeSig(BTLitInt(5));
		assertTrue(negSig == "LitInt_m5", "negative BTLitInt(-5) encodes sign as 'm'");
		assertTrue(negSig.indexOf("-") < 0, "negative BTLitInt mangled name contains no bare '-'");
		assertTrue(negSig != posSig, "negative and positive BTLitInt signatures are distinct");
	}

	static function testCollectFnBodyAndEnumVariants():Void {
		var f = "mono_collect_variants.beep";
		var built = mkEmptyProgram("app");
		var tpT = mkParam(1, "T", f);

		built.mod.typeSchemes.set("Box", mkRecordScheme("app", "Box", [tpT], [
			{name: "v", ty: BTTypeParam(1, "T"), declOrder: 0}
		], f));
		built.mod.typeOrder.push("Box");

		built.mod.typeSchemes.set("Event", mkEnumScheme("app", "Event", [], [
			{name: "TuplePayload", payload: BVPTuple([BTNamed("app", "Box", [BTInt])]), declOrder: 0, span: sp(f)},
			{name: "NamedPayload", payload: BVPNamed([{name: "msg", ty: BTNamed("app", "Box", [BTString]), declOrder: 0}]), declOrder: 1, span: sp(f)}
		], f));
		built.mod.typeOrder.push("Event");

		var idScheme = mkFnScheme(
			"app",
			"id",
			[tpT],
			[{name: "x", ty: BTTypeParam(1, "T"), isInout: false, isMut: false, span: sp(f)}],
			BTTypeParam(1, "T"),
			f
		);
		built.mod.fnSchemes.set("id", idScheme);

		var callerScheme = mkFnScheme("app", "caller", [], [], BTInt, f);
		built.mod.fnSchemes.set("caller", callerScheme);
		built.mod.fns.set("caller", {
			moduleName: "app",
			name: "caller",
			scheme: callerScheme,
			vars: [],
			nextVarId: 0,
			inferredRet: BTInt,
			span: sp(f)
		});
		built.mod.fnOrder.push("caller");

		var symRes = TyperSymbols.build([{
			file: f,
			packageName: "app",
			moduleName: "app",
			ast: {
				name: ["app"],
				imports: [],
				decls: [
					DFn({
						vis: VPublic,
						attrs: [],
						effect: null,
						isFlow: false,
						isExtern: false,
						name: "id",
						typeParams: [{name: "T", bounds: [], defaultType: null, span: sp(f)}],
						params: [],
						retType: null,
						fromParam: null,
						whereBounds: [],
						body: null,
						span: sp(f)
					}),
					DFn({
						vis: VPublic,
						attrs: [],
						effect: null,
						isFlow: false,
						isExtern: false,
						name: "caller",
						typeParams: [],
						params: [],
						retType: TyNamed(["Int"], [], sp(f)),
						fromParam: null,
						whereBounds: [],
						body: FExpr(ECall(
							EIdent("id", sp(f)),
							[TyNamed(["Int"], [], sp(f))],
							[{name: null, isInout: false, value: EInt("42", SNone, sp(f)), span: sp(f)}],
							sp(f)
						)),
						span: sp(f)
					})
				],
				span: sp(f)
			}
		}]);
		switch (symRes) {
			case Ok(syms):
				var seeds = TyperMono.collectFromTypedProgram(built.prog, syms);
				var hasIdFn = false;
				var hasBoxInt = false;
				var hasBoxStr = false;
				var i = 0;
				while (i < seeds.length) {
					var s = seeds[i];
					if (s.kind == MRFunction && s.name == "id" && s.typeArgs.length == 1 && s.typeArgs[0] == BTInt) {
						hasIdFn = true;
					}
					if (s.kind == MRType && s.name == "Box" && s.typeArgs.length == 1) {
						if (s.typeArgs[0] == BTInt) hasBoxInt = true;
						if (s.typeArgs[0] == BTString) hasBoxStr = true;
					}
					i = i + 1;
				}
				assertTrue(hasIdFn, "collectFromTypedProgram collects MRFunction from fn body call");
				assertTrue(hasBoxInt, "collectFromTypedProgram scans enum BVPTuple payload Box<Int>");
				assertTrue(hasBoxStr, "collectFromTypedProgram scans enum BVPNamed payload Box<String>");
			case Err(errs):
				assertTrue(false, "symbol build failed for mono_collect_variants: " + errs[0].message);
		}
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testGenericFunctionsAndDedup();
		testNestedGenericRecords();
		testRecursiveGenericTypeAndCycleGuard();
		testInfinitePolymorphicRecursionGuard();
		testArityAndUnresolvedErrors();
		testCollectFromTypedProgram();
		testCollisionFreeManglingAndNegativeLitInt();
		testCollectFnBodyAndEnumVariants();
		Console.log("TyperMonoAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperMonoAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperMonoAssertTest failures");
		Test.ok(passed > 0, "TyperMonoAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

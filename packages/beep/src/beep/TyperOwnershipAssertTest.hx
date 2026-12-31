package beep;

import std.Console;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;
import beep.TyperOwnership;
import beep.TyperTraits.VTableLayout;
import std.Test;

/**
 * Pure Boring assertion suite for TyperOwnership (WU-16):
 * Covers L3-in-L2 ban, static closure-cycle ban, escaping closures in mutable
 * containers / island state, `containsCowContainer`, `nonEscapingMut` with
 * transitive alias tracking, `@host class` `Send + Sync` classification, and
 * `Typer.checkProgram` wiring.
 */
class TyperOwnershipAssertTest {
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

	static function hasErrorKind(errors:Array<BeepTypeError>, kind:BeepTypeErrorKind):Bool {
		var i = 0;
		while (i < errors.length) {
			if (errors[i].kind == kind) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function mkAttr(name:String, file:String):Attr {
		return {
			name: name,
			isColonMeta: false,
			args: [],
			span: sp(file)
		};
	}

	static function mkParam(name:String, ty:Null<TypeExpr>, isInout:Bool, isMut:Bool, isSelf:Bool, file:String):Param {
		return {
			name: name,
			ty: ty,
			isInout: isInout,
			isMut: isMut,
			isSelf: isSelf,
			defaultExpr: null,
			span: sp(file)
		};
	}

	static function mkField(name:String, ty:TypeExpr, order:Int, attrs:Array<Attr>, file:String):FieldDecl {
		return {
			vis: VPublic,
			attrs: attrs,
			name: name,
			ty: ty,
			defaultExpr: null,
			declOrder: order,
			span: sp(file)
		};
	}

	static function tyNamed(name:String, args:Array<TypeExpr>, file:String):TypeExpr {
		return TyNamed([name], args, sp(file));
	}

	static function mkFn(
		name:String,
		params:Array<Param>,
		retType:Null<TypeExpr>,
		body:Null<FnBody>,
		effect:Null<EffectKind>,
		file:String
	):FnDecl {
		return {
			vis: VPublic,
			attrs: [],
			effect: effect,
			isFlow: false,
			isExtern: false,
			name: name,
			typeParams: [],
			params: params,
			retType: retType,
			fromParam: null,
			whereBounds: [],
			body: body,
			span: sp(file)
		};
	}

	static function mkHostClass(
		name:String,
		attrs:Array<Attr>,
		fields:Array<FieldDecl>,
		methods:Array<FnDecl>,
		file:String
	):TopDecl {
		return DHostClass({
			vis: VPublic,
			attrs: attrs,
			name: name,
			typeParams: [],
			derives: null,
			whereBounds: null,
			fields: fields,
			methods: methods,
			span: sp(file)
		});
	}

	static function mkRecord(name:String, fields:Array<FieldDecl>, methods:Array<FnDecl>, file:String):TopDecl {
		return DRecord({
			vis: VPublic,
			attrs: [],
			name: name,
			typeParams: [],
			derives: null,
			whereBounds: null,
			fields: fields,
			methods: methods,
			span: sp(file)
		});
	}

	static function mkArg(value:Expr, file:String):NamedOrPosArg {
		return {
			name: null,
			isInout: false,
			value: value,
			span: sp(file)
		};
	}

	static function mkEmptyProgram():TypedProgram {
		return {
			modules: new HashMap<String, TypedModule>(),
			moduleOrder: [],
			impls: [],
			vtables: new HashMap<String, VTableLayout>(),
			vtableOrder: [],
			originByCanonical: new HashMap<String, RecordOrigin>(),
			originCanonicalOrder: [],
			arithSemantics: [],
			numericPolicy: TyperNumerics.defaultPolicy(),
			floatRoles: [],
			mathCalls: [],
			canonicalFloatKeys: [],
			hostInt64Abis: [],
			ownershipReport: null
		};
	}

	static function buildSymbols(modName:String, decls:Array<TopDecl>):SymbolTable {
		var mod:ModuleDecl = {
			name: [modName],
			imports: [],
			decls: decls,
			span: sp(modName + ".beep")
		};
		var res = TyperSymbols.build([{
			file: modName + ".beep",
			packageName: modName,
			moduleName: modName,
			ast: mod
		}]);
		return switch (res) {
			case Ok(st): st;
			case Err(errs):
				Console.log("SYMBOL BUILD FAILED: " + (errs.length > 0 ? errs[0].message : "unknown"));
				{
					modules: new HashMap<String, ModuleTable>(),
					moduleOrder: [],
					files: new HashMap<String, String>(),
					packages: new HashMap<String, Array<String>>(),
					packageOrder: [],
					consts: new HashMap<String, ConstNode>(),
					constOrder: []
				};
		};
	}

	static function runCheck(modName:String, decls:Array<TopDecl>):{ report:OwnershipReport, errors:Array<BeepTypeError> } {
		var symbols = buildSymbols(modName, decls);
		var prog = mkEmptyProgram();
		var errors:Array<BeepTypeError> = [];
		var report = TyperOwnership.checkProgram(symbols, prog, errors);
		return { report: report, errors: errors };
	}

	static function testHostClassSendSync():Void {
		var f = "host.beep";
		var pureHost = mkHostClass(
			"ReadOnlyDb",
			[mkAttr("pureHost", f)],
			[mkField("url", tyNamed("String", [], f), 0, [], f)],
			[mkFn("query", [mkParam("self", null, false, false, true, f)], tyNamed("String", [], f), null, EReads, f)],
			f
		);
		var mutHost = mkHostClass(
			"MutCanvas",
			[],
			[mkField("width", tyNamed("Int", [], f), 0, [], f)],
			[mkFn("draw", [mkParam("self", null, true, true, true, f)], null, null, EWrites, f)],
			f
		);
		var mutFieldHost = mkHostClass(
			"MutFieldHost",
			[],
			[mkField("buf", tyNamed("MutArray", [tyNamed("Int", [], f)], f), 0, [], f)],
			[],
			f
		);
		var wrapperHost = mkHostClass(
			"WrapperHost",
			[],
			[mkField("inner", tyNamed("MutCanvas", [], f), 0, [], f)],
			[],
			f
		);
		var pureOverrideHost = mkHostClass(
			"BadPureHost",
			[mkAttr("pureHost", f)],
			[],
			[mkFn("mutate", [mkParam("self", null, false, true, true, f)], null, null, EWrites, f)],
			f
		);
		var res = runCheck("host", [pureHost, mutHost, mutFieldHost, wrapperHost, pureOverrideHost]);
		assertTrue(res.errors.length == 0, "host classifications alone emit 0 errors");
		assertTrue(TyperOwnership.isHostClassSendSync(res.report, "host", "ReadOnlyDb"), "pure read-only @host class is Send+Sync");
		assertTrue(!TyperOwnership.isHostClassSendSync(res.report, "host", "MutCanvas"), "mut self @host class is !Send+!Sync");
		assertTrue(!TyperOwnership.isHostClassSendSync(res.report, "host", "MutFieldHost"), "MutArray field @host class is !Send+!Sync");
		assertTrue(!TyperOwnership.isHostClassSendSync(res.report, "host", "WrapperHost"), "wrapper around mut @host class propagates !Send+!Sync");
		assertTrue(!TyperOwnership.isHostClassSendSync(res.report, "host", "BadPureHost"), "mut method overrides @pureHost attribute");
	}

	static function testCowAndNonEscapingMut():Void {
		var f = "cow.beep";
		var plainRec = mkRecord("Point", [
			mkField("x", tyNamed("Int", [], f), 0, [], f),
			mkField("y", tyNamed("Int", [], f), 1, [], f)
		], [], f);
		var cowRec = mkRecord("Batch", [
			mkField("items", tyNamed("Array", [tyNamed("Int", [], f)], f), 0, [], f)
		], [], f);
		var nestedCowRec = mkRecord("Outer", [
			mkField("batch", tyNamed("Batch", [], f), 0, [], f)
		], [], f);

		// Positive: non-escaping local MutArray -> push() -> converted to immutable Array
		var nonEscFn = DFn(mkFn("buildFrozen", [], tyNamed("Array", [tyNamed("Int", [], f)], f), FBlock([
			SVar("buf", tyNamed("MutArray", [tyNamed("Int", [], f)], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SExpr(ECall(EField(EIdent("buf", sp(f)), "push", sp(f)), [], [mkArg(EInt("1", SNone, sp(f)), f)], sp(f)), sp(f)),
			SReturn(ECall(EField(EIdent("buf", sp(f)), "freeze", sp(f)), [], [], sp(f)), sp(f))
		]), null, f));

		// Escaping via transitive alias return: let a = buf; let b = a; return b;
		var escFn = DFn(mkFn("escapeViaAlias", [], tyNamed("MutArray", [tyNamed("Int", [], f)], f), FBlock([
			SVar("buf", tyNamed("MutArray", [tyNamed("Int", [], f)], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SLet(PIdent("a", sp(f)), null, EIdent("buf", sp(f)), null, sp(f)),
			SLet(PIdent("b", sp(f)), null, EIdent("a", sp(f)), null, sp(f)),
			SReturn(EIdent("b", sp(f)), sp(f))
		]), null, f));

		// Positive: recursive top-level fn references static fnIdx (no closure cycle)
		var recFn = DFn(mkFn("fact", [mkParam("n", tyNamed("Int", [], f), false, false, false, f)], tyNamed("Int", [], f), FBlock([
			SReturn(ECall(EIdent("fact", sp(f)), [], [mkArg(EInt("1", SNone, sp(f)), f)], sp(f)), sp(f))
		]), null, f));

		var res = runCheck("cow", [plainRec, cowRec, nestedCowRec, nonEscFn, escFn, recFn]);
		assertTrue(res.errors.length == 0, "positive CoW/nonEscapingMut/static-rec has 0 errors");

		var pInfo = TyperOwnership.findRecordInfo(res.report, "cow", "Point");
		assertTrue(pInfo != null && !pInfo.containsCowContainer && pInfo.isSendSync, "Point has containsCowContainer=false, isSendSync=true");
		var cInfo = TyperOwnership.findRecordInfo(res.report, "cow", "Batch");
		assertTrue(cInfo != null && cInfo.containsCowContainer && cInfo.isSendSync, "Batch has containsCowContainer=true");
		var oInfo = TyperOwnership.findRecordInfo(res.report, "cow", "Outer");
		assertTrue(oInfo != null && oInfo.containsCowContainer, "Outer inherits containsCowContainer=true transitively");

		var localNonEsc = TyperOwnership.findLocalInfo(res.report, "cow.buildFrozen", "buf");
		assertTrue(localNonEsc != null && localNonEsc.isMutContainer, "buildFrozen.buf isMutContainer=true");
		assertTrue(localNonEsc != null && localNonEsc.containsCowContainer, "buildFrozen.buf containsCowContainer=true");
		assertTrue(localNonEsc != null && !localNonEsc.escapes && localNonEsc.nonEscapingMut, "buildFrozen.buf nonEscapingMut=true");

		var localEsc = TyperOwnership.findLocalInfo(res.report, "cow.escapeViaAlias", "buf");
		assertTrue(localEsc != null && localEsc.escapes && !localEsc.nonEscapingMut, "escapeViaAlias.buf escapes transitively through aliases");
	}

	static function testL3InL2Ban():Void {
		var f = "l3.beep";
		var mutHost = mkHostClass(
			"Socket",
			[],
			[],
			[mkFn("send", [mkParam("self", null, true, true, true, f)], null, null, EWrites, f)],
			f
		);
		var badRec = mkRecord("ConnHolder", [
			mkField("sock", tyNamed("Socket", [], f), 0, [], f)
		], [], f);
		var badArrayRec = mkRecord("ConnList", [
			mkField("socks", tyNamed("Array", [tyNamed("Socket", [], f)], f), 0, [], f)
		], [], f);
		var badEnum = DEnum({
			vis: VPublic,
			attrs: [],
			isOpen: false,
			name: "MaybeSock",
			typeParams: [],
			variants: [
				{ attrs: [], name: "SomeSock", payload: PVTuple([tyNamed("Socket", [], f)]), declOrder: 0, span: sp(f) },
				{ attrs: [], name: "NamedSock", payload: PVNamed([mkField("s", tyNamed("Socket", [], f), 0, [], f)]), declOrder: 1, span: sp(f) }
			],
			methods: [],
			span: sp(f)
		});
		var badClosureCapture = DFn(mkFn("captureL3", [
			mkParam("s", tyNamed("Socket", [], f), false, false, false, f)
		], null, FBlock([
			SLet(PIdent("cb", sp(f)), null, EClosure([], null, false, FExpr(EIdent("s", sp(f))), sp(f)), null, sp(f))
		]), null, f));
		var badArrayLit = DFn(mkFn("arrayLitL3", [
			mkParam("s", tyNamed("Socket", [], f), false, false, false, f)
		], null, FBlock([
			SLet(PIdent("xs", sp(f)), null, EArray([EIdent("s", sp(f))], sp(f)), null, sp(f))
		]), null, f));
		var badIslandState = DIsland({
			vis: VPublic,
			attrs: [],
			name: "Worker",
			typeParams: [],
			members: [
				IMState([mkField("sock", tyNamed("Socket", [], f), 0, [], f)], sp(f))
			],
			span: sp(f)
		});

		var res = runCheck("l3", [mutHost, badRec, badArrayRec, badEnum, badClosureCapture, badArrayLit, badIslandState]);
		assertTrue(hasErrorKind(res.errors, TEL3InL2), "L3-in-L2 violations emit TEL3InL2");
		var l3Count = 0;
		var i = 0;
		while (i < res.errors.length) {
			if (res.errors[i].kind == TEL3InL2) l3Count = l3Count + 1;
			i = i + 1;
		}
		assertTrue(l3Count >= 7, "all 7 L3-in-L2 sites rejected (got " + l3Count + ")");

		var chInfo = TyperOwnership.findRecordInfo(res.report, "l3", "ConnHolder");
		assertTrue(chInfo != null && chInfo.containsL3Handle && !chInfo.isSendSync, "ConnHolder marked containsL3Handle=true, isSendSync=false");
	}

	static function testClosureCycleAndMutContainer():Void {
		var f = "cyc.beep";
		// Direct self-capture closure
		var selfCyc = DFn(mkFn("selfCycle", [], null, FBlock([
			SLet(
				PIdent("f", sp(f)),
				null,
				EClosure([], null, false, FExpr(ECall(EIdent("f", sp(f)), [], [], sp(f))), sp(f)),
				null,
				sp(f)
			)
		]), null, f));

		// Self-capture via assignment
		var assignCyc = DFn(mkFn("assignCycle", [], null, FBlock([
			SVar("g", null, EClosure([], null, false, FExpr(EInt("1", SNone, sp(f))), sp(f)), sp(f)),
			SAssign(
				EIdent("g", sp(f)),
				AEq,
				EClosure([], null, false, FExpr(ECall(EIdent("g", sp(f)), [], [], sp(f))), sp(f)),
				sp(f)
			)
		]), null, f));

		// Shadowed parameter inside closure is NOT a self-cycle
		var shadowOk = DFn(mkFn("shadowSafe", [], null, FBlock([
			SLet(
				PIdent("h", sp(f)),
				null,
				EClosure([mkParam("h", tyNamed("Int", [], f), false, false, false, f)], null, false, FExpr(EIdent("h", sp(f))), sp(f)),
				null,
				sp(f)
			)
		]), null, f));

		// Escaping closure pushed into MutArray
		var pushMutArr = DFn(mkFn("pushClosure", [], null, FBlock([
			SVar("arr", tyNamed("MutArray", [], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SLet(PIdent("cb", sp(f)), null, EClosure([], null, false, FExpr(EInt("1", SNone, sp(f))), sp(f)), null, sp(f)),
			SExpr(ECall(EField(EIdent("arr", sp(f)), "push", sp(f)), [], [mkArg(EIdent("cb", sp(f)), f)], sp(f)), sp(f))
		]), null, f));

		// Escaping closure alias inserted into MutMap
		var insertMutMap = DFn(mkFn("insertClosureAlias", [], null, FBlock([
			SVar("m", tyNamed("MutMap", [], f), ECall(EField(EIdent("MutMap", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SLet(PIdent("cb", sp(f)), null, EClosure([], null, false, FExpr(EInt("2", SNone, sp(f))), sp(f)), null, sp(f)),
			SLet(PIdent("alias", sp(f)), null, EIdent("cb", sp(f)), null, sp(f)),
			SExpr(ECall(EField(EIdent("m", sp(f)), "insert", sp(f)), [], [mkArg(EString("k", false, sp(f)), f), mkArg(EIdent("alias", sp(f)), f)], sp(f)), sp(f))
		]), null, f));

		// Escaping closure pushed into island state collection
		var islStateCb = DIsland({
			vis: VPublic,
			attrs: [],
			name: "Bus",
			typeParams: [],
			members: [
				IMHandler([], "sub", mkParam("cb", null, false, false, false, f), [
					SExpr(ECall(EField(EField(EIdent("state", sp(f)), "cbs", sp(f)), "push", sp(f)), [], [
						mkArg(EClosure([], null, false, FExpr(EInt("3", SNone, sp(f))), sp(f)), f)
					], sp(f)), sp(f))
				], sp(f))
			],
			span: sp(f)
		});

		var r1 = runCheck("cyc1", [selfCyc]);
		assertTrue(hasErrorKind(r1.errors, TEClosureCycle), "direct self-capturing closure rejected with TEClosureCycle");

		var r2 = runCheck("cyc2", [assignCyc]);
		assertTrue(hasErrorKind(r2.errors, TEClosureCycle), "assignment self-capturing closure rejected with TEClosureCycle");

		var r3 = runCheck("cyc3", [shadowOk]);
		assertTrue(!hasErrorKind(r3.errors, TEClosureCycle), "shadowed param inside closure is not a cycle");

		var r4 = runCheck("cyc4", [pushMutArr]);
		assertTrue(hasErrorKind(r4.errors, TEClosureInMutContainer), "pushing closure into MutArray rejected");

		var r5 = runCheck("cyc5", [insertMutMap]);
		assertTrue(hasErrorKind(r5.errors, TEClosureInMutContainer), "inserting closure alias into MutMap rejected");

		var r6 = runCheck("cyc6", [islStateCb]);
		assertTrue(hasErrorKind(r6.errors, TEClosureInMutContainer), "pushing closure into island state collection rejected");
	}

	static function testIslandSendableGate():Void {
		var f = "isl.beep";
		var pureHost = mkHostClass(
			"Config",
			[mkAttr("pureHost", f)],
			[mkField("port", tyNamed("Int", [], f), 0, [], f)],
			[mkFn("getPort", [mkParam("self", null, false, false, true, f)], tyNamed("Int", [], f), null, EPure, f)],
			f
		);
		var mutHost = mkHostClass(
			"Handle",
			[],
			[],
			[mkFn("write", [mkParam("self", null, false, true, true, f)], null, null, EWrites, f)],
			f
		);

		// Positive: pure read-only @host class sent across island
		var goodIsland = DIsland({
			vis: VPublic,
			attrs: [],
			name: "GoodWorker",
			typeParams: [],
			members: [
				IMInPort("cfg", tyNamed("Config", [], f), sp(f)),
				IMOutPort("outCfg", tyNamed("Config", [], f), sp(f)),
				IMHandler([], "cfg", mkParam("c", tyNamed("Config", [], f), false, false, false, f), [], sp(f))
			],
			span: sp(f)
		});
		var okRes = runCheck("isl_ok", [pureHost, goodIsland]);
		assertTrue(okRes.errors.length == 0, "pure @host class allowed on island ports and handlers");

		// Negative: mutable @host class sent across island ports / handlers / emit / spawn
		var badIsland = DIsland({
			vis: VPublic,
			attrs: [],
			name: "BadWorker",
			typeParams: [],
			members: [
				IMInPort("hIn", tyNamed("Handle", [], f), sp(f)),
				IMOutPort("hOut", tyNamed("Handle", [], f), sp(f)),
				IMHandler([], "hIn", mkParam("h", tyNamed("Handle", [], f), false, false, false, f), [
					SEmit(EIdent("hOut", sp(f)), EIdent("h", sp(f)), sp(f))
				], sp(f))
			],
			span: sp(f)
		});
		var spawnFn = DFn(mkFn("spawnWithHandle", [
			mkParam("h", tyNamed("Handle", [], f), false, false, false, f)
		], null, FBlock([
			SExpr(ESpawn(EIdent("h", sp(f)), sp(f)), sp(f))
		]), null, f));

		var badRes = runCheck("isl_bad", [mutHost, badIsland, spawnFn]);
		assertTrue(hasErrorKind(badRes.errors, TENonSendableAcrossIsland), "mutable @host class rejected across island boundary");
		var nsCount = 0;
		var i = 0;
		while (i < badRes.errors.length) {
			if (badRes.errors[i].kind == TENonSendableAcrossIsland) nsCount = nsCount + 1;
			i = i + 1;
		}
		assertTrue(nsCount >= 5, "all 5 non-Sendable island sites rejected (got " + nsCount + ")");
	}

	static function testTyperCheckProgramWiring():Void {
		var f = "wire.beep";
		var mutHost = mkHostClass(
			"Canvas",
			[],
			[],
			[mkFn("paint", [mkParam("self", null, true, true, true, f)], null, null, EWrites, f)],
			f
		);
		var okRec = mkRecord("Simple", [mkField("n", tyNamed("Int", [], f), 0, [], f)], [], f);
		var okSymbols = buildSymbols("wire_ok", [mutHost, okRec]);
		var okProgRes = Typer.typeCheck(okSymbols);
		switch (okProgRes) {
			case Ok(prog):
				assertTrue(prog.ownershipReport != null, "Typer.typeCheck attaches ownershipReport");
				if (prog.ownershipReport != null) {
					var ri = TyperOwnership.findRecordInfo(prog.ownershipReport, "wire_ok", "Simple");
					assertTrue(ri != null && !ri.containsCowContainer && ri.isSendSync, "ownershipReport contains Simple record summary");
				}
			case Err(errs):
				assertTrue(false, "clean program should pass Typer.typeCheck (got " + (errs.length > 0 ? Typer.formatError(errs[0]) : "err") + ")");
		}

		var badRec = mkRecord("BadBox", [mkField("c", tyNamed("Canvas", [], f), 0, [], f)], [], f);
		var badSymbols = buildSymbols("wire_bad", [mutHost, badRec]);
		var badProgRes = Typer.typeCheck(badSymbols);
		switch (badProgRes) {
			case Ok(_):
				assertTrue(false, "L3-in-L2 record should fail Typer.typeCheck");
			case Err(errs):
				assertTrue(hasErrorKind(errs, TEL3InL2), "Typer.typeCheck surfaces TEL3InL2");
		}
	}

	static function buildMultiSymbols(mods:Array<ModuleInput>):SymbolTable {
		var res = TyperSymbols.build(mods);
		return switch (res) {
			case Ok(st): st;
			case Err(errs):
				Console.log("MULTI SYMBOL BUILD FAILED: " + (errs.length > 0 ? errs[0].message : "unknown"));
				{
					modules: new HashMap<String, ModuleTable>(),
					moduleOrder: [],
					files: new HashMap<String, String>(),
					packages: new HashMap<String, Array<String>>(),
					packageOrder: [],
					consts: new HashMap<String, ConstNode>(),
					constOrder: []
				};
		};
	}

	static function testCrossModuleDeclModName():Void {
		// P1-1: Module B defines MutHost, Wrapper { h: MutHost }, CowWrap { xs: Array<Int> }.
		// Module A imports only B.Wrapper and B.CowWrap (NOT B.MutHost).
		var fb = "b.beep";
		var fa = "a.beep";
		var mutHost = mkHostClass(
			"MutHost",
			[],
			[],
			[mkFn("mutate", [mkParam("self", null, true, true, true, fb)], null, null, EWrites, fb)],
			fb
		);
		var wrapper = mkRecord("Wrapper", [
			mkField("h", tyNamed("MutHost", [], fb), 0, [], fb)
		], [], fb);
		var cowWrap = mkRecord("CowWrap", [
			mkField("xs", tyNamed("Array", [tyNamed("Int", [], fb)], fb), 0, [], fb)
		], [], fb);

		var modB:ModuleInput = {
			file: fb,
			packageName: "B",
			moduleName: "B",
			ast: {
				name: ["B"],
				imports: [],
				decls: [mutHost, wrapper, cowWrap],
				span: sp(fb)
			}
		};

		var aRec = mkRecord("HolderA", [
			mkField("w", tyNamed("Wrapper", [], fa), 0, [], fa)
		], [], fa);
		var aCowRec = mkRecord("CowHolderA", [
			mkField("c", tyNamed("CowWrap", [], fa), 0, [], fa)
		], [], fa);
		var aIsland = DIsland({
			vis: VPublic,
			attrs: [],
			name: "IslA",
			typeParams: [],
			members: [
				IMInPort("w", tyNamed("Wrapper", [], fa), sp(fa))
			],
			span: sp(fa)
		});
		var modA:ModuleInput = {
			file: fa,
			packageName: "A",
			moduleName: "A",
			ast: {
				name: ["A"],
				imports: [
					{
						vis: VPublic,
						path: ["B"],
						symbols: [
							{ name: "Wrapper", alias: null, span: sp(fa) },
							{ name: "CowWrap", alias: null, span: sp(fa) }
						],
						alias: null,
						span: sp(fa)
					}
				],
				decls: [aRec, aCowRec, aIsland],
				span: sp(fa)
			}
		};

		var symbols = buildMultiSymbols([modB, modA]);
		var prog = mkEmptyProgram();
		var errors:Array<BeepTypeError> = [];
		var report = TyperOwnership.checkProgram(symbols, prog, errors);

		assertTrue(hasErrorKind(errors, TEL3InL2), "P1-1 cross-module Wrapper triggers TEL3InL2 in A");
		assertTrue(hasErrorKind(errors, TENonSendableAcrossIsland), "P1-1 cross-module Wrapper triggers TENonSendableAcrossIsland in A");
		var cowInfoA = TyperOwnership.findRecordInfo(report, "A", "CowHolderA");
		assertTrue(cowInfoA != null && cowInfoA.containsCowContainer, "P1-1 cross-module CowWrap propagates containsCowContainer=true in A");
	}

	static function testMutualClosureCycleViaAssign():Void {
		// P1-2: var a = fn() { 1 }; var b = fn() { a() }; a = fn() { b() };
		var f = "mutcyc.beep";
		var fnDecl = DFn(mkFn("mutualAssignCycle", [], null, FBlock([
			SVar("a", null, EClosure([], null, false, FExpr(EInt("1", SNone, sp(f))), sp(f)), sp(f)),
			SVar("b", null, EClosure([], null, false, FExpr(ECall(EIdent("a", sp(f)), [], [], sp(f))), sp(f)), sp(f)),
			SAssign(
				EIdent("a", sp(f)),
				AEq,
				EClosure([], null, false, FExpr(ECall(EIdent("b", sp(f)), [], [], sp(f))), sp(f)),
				sp(f)
			)
		]), null, f));
		var res = runCheck("mutcyc", [fnDecl]);
		assertTrue(hasErrorKind(res.errors, TEClosureCycle), "P1-2 mutual closure cycle via SAssign emits TEClosureCycle");
	}

	static function testTypeAliasL3InL2():Void {
		// P1-3: type SockList = Array<Socket>; fn foo(xs: SockList)
		var f = "aliasl3.beep";
		var mutHost = mkHostClass(
			"Socket",
			[],
			[],
			[mkFn("send", [mkParam("self", null, true, true, true, f)], null, null, EWrites, f)],
			f
		);
		var aliasDecl = DTypeAlias({
			vis: VPublic,
			attrs: [],
			name: "SockList",
			typeParams: [],
			target: tyNamed("Array", [tyNamed("Socket", [], f)], f),
			span: sp(f)
		});
		var fooFn = DFn(mkFn("foo", [
			mkParam("xs", tyNamed("SockList", [], f), false, false, false, f)
		], null, FBlock([]), null, f));
		var res = runCheck("aliasl3", [mutHost, aliasDecl, fooFn]);
		assertTrue(hasErrorKind(res.errors, TEL3InL2), "P1-3 type alias SockList = Array<Socket> emits TEL3InL2 on param");
	}

	static function testWrappedL3AndClosureExprs():Void {
		// P2-1: wrapped L3 handles in spawn(Some(h)), emit(out, (h, 1)), arr.push((h, 1)), let xs = [Some(s)]
		var f = "wrap.beep";
		var mutHost = mkHostClass(
			"Handle",
			[],
			[],
			[mkFn("write", [mkParam("self", null, true, true, true, f)], null, null, EWrites, f)],
			f
		);
		var spawnSome = DFn(mkFn("spawnSome", [
			mkParam("h", tyNamed("Handle", [], f), false, false, false, f)
		], null, FBlock([
			SExpr(ESpawn(ECall(EIdent("Some", sp(f)), [], [mkArg(EIdent("h", sp(f)), f)], sp(f)), sp(f)), sp(f))
		]), null, f));
		var emitTuple = DIsland({
			vis: VPublic,
			attrs: [],
			name: "EmitWrap",
			typeParams: [],
			members: [
				IMHandler([], "go", mkParam("h", tyNamed("Handle", [], f), false, false, false, f), [
					SEmit(EIdent("out", sp(f)), ETuple([EIdent("h", sp(f)), EInt("1", SNone, sp(f))], sp(f)), sp(f))
				], sp(f))
			],
			span: sp(f)
		});
		var pushTupleL3 = DFn(mkFn("pushTupleL3", [
			mkParam("h", tyNamed("Handle", [], f), false, false, false, f)
		], null, FBlock([
			SVar("arr", tyNamed("MutArray", [], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SExpr(ECall(EField(EIdent("arr", sp(f)), "push", sp(f)), [], [
				mkArg(ETuple([EIdent("h", sp(f)), EInt("1", SNone, sp(f))], sp(f)), f)
			], sp(f)), sp(f))
		]), null, f));
		var arrSomeL3 = DFn(mkFn("arrSomeL3", [
			mkParam("s", tyNamed("Handle", [], f), false, false, false, f)
		], null, FBlock([
			SLet(PIdent("xs", sp(f)), null, EArray([
				ECall(EIdent("Some", sp(f)), [], [mkArg(EIdent("s", sp(f)), f)], sp(f))
			], sp(f)), null, sp(f))
		]), null, f));

		var r1 = runCheck("wrap_spawn", [mutHost, spawnSome]);
		assertTrue(hasErrorKind(r1.errors, TENonSendableAcrossIsland), "P2-1 spawn(Some(h)) emits TENonSendableAcrossIsland");
		var r2 = runCheck("wrap_emit", [mutHost, emitTuple]);
		assertTrue(hasErrorKind(r2.errors, TENonSendableAcrossIsland), "P2-1 emit(out, (h, 1)) emits TENonSendableAcrossIsland");
		var r3 = runCheck("wrap_push_l3", [mutHost, pushTupleL3]);
		assertTrue(hasErrorKind(r3.errors, TEL3InL2), "P2-1 arr.push((h, 1)) emits TEL3InL2");
		var r4 = runCheck("wrap_arr_some", [mutHost, arrSomeL3]);
		assertTrue(hasErrorKind(r4.errors, TEL3InL2), "P2-1 let xs = [Some(s)] emits TEL3InL2");

		// P2-2: wrapped closures in arr.push(Some(cb)), arr.push((1, cb)), state.cbs.push(Entry { f: cb })
		var pushSomeCb = DFn(mkFn("pushSomeCb", [], null, FBlock([
			SVar("arr", tyNamed("MutArray", [], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SLet(PIdent("cb", sp(f)), null, EClosure([], null, false, FExpr(EInt("1", SNone, sp(f))), sp(f)), null, sp(f)),
			SExpr(ECall(EField(EIdent("arr", sp(f)), "push", sp(f)), [], [
				mkArg(ECall(EIdent("Some", sp(f)), [], [mkArg(EIdent("cb", sp(f)), f)], sp(f)), f)
			], sp(f)), sp(f))
		]), null, f));
		var pushTupleCb = DFn(mkFn("pushTupleCb", [], null, FBlock([
			SVar("arr", tyNamed("MutArray", [], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SLet(PIdent("cb", sp(f)), null, EClosure([], null, false, FExpr(EInt("1", SNone, sp(f))), sp(f)), null, sp(f)),
			SExpr(ECall(EField(EIdent("arr", sp(f)), "push", sp(f)), [], [
				mkArg(ETuple([EInt("1", SNone, sp(f)), EIdent("cb", sp(f))], sp(f)), f)
			], sp(f)), sp(f))
		]), null, f));
		var stateRecCb = DIsland({
			vis: VPublic,
			attrs: [],
			name: "BusWrap",
			typeParams: [],
			members: [
				IMHandler([], "sub", null, [
					SLet(PIdent("cb", sp(f)), null, EClosure([], null, false, FExpr(EInt("3", SNone, sp(f))), sp(f)), null, sp(f)),
					SExpr(ECall(EField(EField(EIdent("state", sp(f)), "cbs", sp(f)), "push", sp(f)), [], [
						mkArg(ERecordInit(["Entry"], [{ name: "f", value: EIdent("cb", sp(f)), span: sp(f) }], sp(f)), f)
					], sp(f)), sp(f))
				], sp(f))
			],
			span: sp(f)
		});

		var r5 = runCheck("wrap_cb_some", [pushSomeCb]);
		assertTrue(hasErrorKind(r5.errors, TEClosureInMutContainer), "P2-2 arr.push(Some(cb)) emits TEClosureInMutContainer");
		var r6 = runCheck("wrap_cb_tuple", [pushTupleCb]);
		assertTrue(hasErrorKind(r6.errors, TEClosureInMutContainer), "P2-2 arr.push((1, cb)) emits TEClosureInMutContainer");
		var r7 = runCheck("wrap_cb_rec", [stateRecCb]);
		assertTrue(hasErrorKind(r7.errors, TEClosureInMutContainer), "P2-2 state.cbs.push(Entry { f: cb }) emits TEClosureInMutContainer");
	}

	static function testSAssignEscapeAndBreakAndUses():Void {
		var f = "assign_esc.beep";
		// P2-3a: var a = MutArray.new(); a = buf; return a; => buf.nonEscapingMut == false
		var assignEscFn = DFn(mkFn("assignEsc", [], tyNamed("MutArray", [tyNamed("Int", [], f)], f), FBlock([
			SVar("buf", tyNamed("MutArray", [tyNamed("Int", [], f)], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SVar("a", tyNamed("MutArray", [tyNamed("Int", [], f)], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SAssign(EIdent("a", sp(f)), AEq, EIdent("buf", sp(f)), sp(f)),
			SReturn(EIdent("a", sp(f)), sp(f))
		]), null, f));
		var r1 = runCheck("assign_esc1", [assignEscFn]);
		var bufEsc = TyperOwnership.findLocalInfo(r1.report, "assign_esc1.assignEsc", "buf");
		assertTrue(bufEsc != null && bufEsc.escapes && !bufEsc.nonEscapingMut, "P2-3a SAssign propagates escape edge so buf.nonEscapingMut==false");

		// P2-3b: var alias = cb1; alias = cb2; arr.push(alias) => TEClosureInMutContainer
		var aliasReassignCb = DFn(mkFn("aliasReassign", [], null, FBlock([
			SVar("arr", tyNamed("MutArray", [], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SLet(PIdent("cb1", sp(f)), null, EClosure([], null, false, FExpr(EInt("1", SNone, sp(f))), sp(f)), null, sp(f)),
			SLet(PIdent("cb2", sp(f)), null, EClosure([], null, false, FExpr(EInt("2", SNone, sp(f))), sp(f)), null, sp(f)),
			SVar("alias", null, EIdent("cb1", sp(f)), sp(f)),
			SAssign(EIdent("alias", sp(f)), AEq, EIdent("cb2", sp(f)), sp(f)),
			SExpr(ECall(EField(EIdent("arr", sp(f)), "push", sp(f)), [], [mkArg(EIdent("alias", sp(f)), f)], sp(f)), sp(f))
		]), null, f));
		var r2 = runCheck("assign_esc2", [aliasReassignCb]);
		assertTrue(hasErrorKind(r2.errors, TEClosureInMutContainer), "P2-3b closure alias reassignment emits TEClosureInMutContainer");

		// P2-4: SBreak carrying buf marks buf escaped
		var breakEscFn = DFn(mkFn("breakEsc", [], tyNamed("MutArray", [tyNamed("Int", [], f)], f), FBlock([
			SVar("buf", tyNamed("MutArray", [tyNamed("Int", [], f)], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f)),
			SLoop([SBreak(EIdent("buf", sp(f)), sp(f))], sp(f))
		]), null, f));
		var r3 = runCheck("break_esc", [breakEscFn]);
		var bufBreak = TyperOwnership.findLocalInfo(r3.report, "break_esc.breakEsc", "buf");
		assertTrue(bufBreak != null && bufBreak.escapes && !bufBreak.nonEscapingMut, "P2-4 SBreak(buf) marks buf escaped (nonEscapingMut==false)");

		// P2-5: IMUses non-Sendable MutHost rejected, PureHost allowed
		var mutHost = mkHostClass(
			"MutHost",
			[],
			[],
			[mkFn("write", [mkParam("self", null, true, true, true, f)], null, null, EWrites, f)],
			f
		);
		var pureHost = mkHostClass(
			"PureHost",
			[mkAttr("pureHost", f)],
			[mkField("id", tyNamed("Int", [], f), 0, [], f)],
			[mkFn("getId", [mkParam("self", null, false, false, true, f)], tyNamed("Int", [], f), null, EPure, f)],
			f
		);
		var badUsesIsl = DIsland({
			vis: VPublic,
			attrs: [],
			name: "BadUses",
			typeParams: [],
			members: [IMUses("h", tyNamed("MutHost", [], f), sp(f))],
			span: sp(f)
		});
		var okUsesIsl = DIsland({
			vis: VPublic,
			attrs: [],
			name: "OkUses",
			typeParams: [],
			members: [IMUses("p", tyNamed("PureHost", [], f), sp(f))],
			span: sp(f)
		});
		var rBadUses = runCheck("uses_bad", [mutHost, badUsesIsl]);
		assertTrue(hasErrorKind(rBadUses.errors, TENonSendableAcrossIsland), "P2-5 island uses MutHost emits TENonSendableAcrossIsland");
		var rOkUses = runCheck("uses_ok", [pureHost, okUsesIsl]);
		assertTrue(rOkUses.errors.length == 0, "P2-5 island uses PureHost is allowed");
	}

	static function testDestructureReceiverAndNestedLocals():Void {
		var f = "ownership_destructure_nested.beep";
		var mutHost = mkHostClass(
			"MutHost",
			[],
			[],
			[mkFn("write", [mkParam("self", null, true, true, true, f)], null, null, EWrites, f)],
			f
		);

		// 1. EMap key containing L3 handle => TEL3InL2
		var mapKeyL3 = DFn(mkFn("mapKeyL3", [mkParam("h", tyNamed("MutHost", [], f), false, false, false, f)], null, FBlock([
			SLet(PIdent("m", sp(f)), null, EMap([{ key: EIdent("h", sp(f)), value: EInt("1", SNone, sp(f)) }], sp(f)), null, sp(f))
		]), null, f));
		var rMapKey = runCheck("own_mapkey", [mutHost, mapKeyL3]);
		assertTrue(hasErrorKind(rMapKey.errors, TEL3InL2), "ownership EMap key holding L3 handle emits TEL3InL2");

		// 2. ETuple element containing L3 handle => TEL3InL2
		var tupleL3 = DFn(mkFn("tupleL3", [mkParam("h", tyNamed("MutHost", [], f), false, false, false, f)], null, FBlock([
			SLet(PIdent("t", sp(f)), null, ETuple([EIdent("h", sp(f)), EInt("1", SNone, sp(f))], sp(f)), null, sp(f))
		]), null, f));
		var rTuple = runCheck("own_tuple", [mutHost, tupleL3]);
		assertTrue(hasErrorKind(rTuple.errors, TEL3InL2), "ownership ETuple element holding L3 handle emits TEL3InL2");

		// 3. Destructuring let (h2, _) = (h, 1); spawn(h2) => TENonSendableAcrossIsland
		var destructSpawnBad = DFn(mkFn("destructSpawnBad", [mkParam("h", tyNamed("MutHost", [], f), false, false, false, f)], null, FBlock([
			SLet(
				PTuple([PIdent("h2", sp(f)), PWildcard(sp(f))], sp(f)),
				null,
				ETuple([EIdent("h", sp(f)), EInt("1", SNone, sp(f))], sp(f)),
				null,
				sp(f)
			),
			SExpr(ESpawn(EIdent("h2", sp(f)), sp(f)), sp(f))
		]), null, f));
		var rDestructBad = runCheck("own_destruct_bad", [mutHost, destructSpawnBad]);
		assertTrue(hasErrorKind(rDestructBad.errors, TENonSendableAcrossIsland), "ownership let (h2, _) = (h, 1); spawn(h2) emits TENonSendableAcrossIsland");

		// Positive: destructuring non-L3 second element does not trigger TENonSendableAcrossIsland
		var destructSpawnOk = DFn(mkFn("destructSpawnOk", [mkParam("h", tyNamed("MutHost", [], f), false, false, false, f)], null, FBlock([
			SLet(
				PTuple([PWildcard(sp(f)), PIdent("n", sp(f))], sp(f)),
				null,
				ETuple([EIdent("h", sp(f)), EInt("1", SNone, sp(f))], sp(f)),
				null,
				sp(f)
			),
			SExpr(ESpawn(EIdent("n", sp(f)), sp(f)), sp(f))
		]), null, f));
		var rDestructOk = runCheck("own_destruct_ok", [mutHost, destructSpawnOk]);
		assertTrue(!hasErrorKind(rDestructOk.errors, TENonSendableAcrossIsland), "ownership let (_, n) = (h, 1); spawn(n) does not emit TENonSendableAcrossIsland");

		// 4. rec.mutArr.push(l3Handle) and rec.mutArr.push(cb)
		var holderRec = DRecord({
			vis: VPublic,
			attrs: [],
			name: "Holder",
			typeParams: [],
			derives: null,
			whereBounds: null,
			fields: [mkField("mutArr", tyNamed("MutArray", [tyNamed("Int", [], f)], f), 0, [], f)],
			methods: [],
			span: sp(f)
		});
		var pushFieldL3 = DFn(mkFn("pushFieldL3", [
			mkParam("rec", tyNamed("Holder", [], f), false, false, false, f),
			mkParam("h", tyNamed("MutHost", [], f), false, false, false, f)
		], null, FBlock([
			SExpr(ECall(EField(EField(EIdent("rec", sp(f)), "mutArr", sp(f)), "push", sp(f)), [], [
				mkArg(EIdent("h", sp(f)), f)
			], sp(f)), sp(f))
		]), null, f));
		var rFieldL3 = runCheck("own_field_l3", [mutHost, holderRec, pushFieldL3]);
		assertTrue(hasErrorKind(rFieldL3.errors, TEL3InL2), "ownership rec.mutArr.push(h) emits TEL3InL2");

		var pushFieldCb = DFn(mkFn("pushFieldCb", [
			mkParam("rec", tyNamed("Holder", [], f), false, false, false, f)
		], null, FBlock([
			SLet(PIdent("cb", sp(f)), null, EClosure([], null, false, FExpr(EInt("1", SNone, sp(f))), sp(f)), null, sp(f)),
			SExpr(ECall(EField(EField(EIdent("rec", sp(f)), "mutArr", sp(f)), "push", sp(f)), [], [
				mkArg(EIdent("cb", sp(f)), f)
			], sp(f)), sp(f))
		]), null, f));
		var rFieldCb = runCheck("own_field_cb", [holderRec, pushFieldCb]);
		assertTrue(hasErrorKind(rFieldCb.errors, TEClosureInMutContainer), "ownership rec.mutArr.push(cb) emits TEClosureInMutContainer");

		// 5. Nested scope local metadata recorded in report.locals
		var nestedLocalFn = DFn(mkFn("nestedLocalFn", [], null, FBlock([
			SExpr(EIf(
				EBool(true, sp(f)),
				[SVar("innerBuf", tyNamed("MutArray", [tyNamed("Int", [], f)], f), ECall(EField(EIdent("MutArray", sp(f)), "new", sp(f)), [], [], sp(f)), sp(f))],
				null,
				sp(f)
			), sp(f))
		]), null, f));
		var rNested = runCheck("own_nested", [nestedLocalFn]);
		var innerInfo = TyperOwnership.findLocalInfo(rNested.report, "own_nested.nestedLocalFn", "innerBuf");
		assertTrue(innerInfo != null && innerInfo.isMutContainer && innerInfo.nonEscapingMut, "ownership nested innerBuf recorded in report.locals with isMutContainer & nonEscapingMut");
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testHostClassSendSync();
		testCowAndNonEscapingMut();
		testL3InL2Ban();
		testClosureCycleAndMutContainer();
		testIslandSendableGate();
		testTyperCheckProgramWiring();
		testCrossModuleDeclModName();
		testMutualClosureCycleViaAssign();
		testTypeAliasL3InL2();
		testWrappedL3AndClosureExprs();
		testSAssignEscapeAndBreakAndUses();
		testDestructureReceiverAndNestedLocals();

		Console.log("TyperOwnershipAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperOwnershipAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperOwnershipAssertTest failures");
		Test.ok(passed > 0, "TyperOwnershipAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

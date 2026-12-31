package beep;

import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.Ast.RecordDecl;
import beep.Ast.TopDecl;
import beep.Lexer;
import beep.Parser;
import beep.TypeVm;
import std.Test;
import beep.BeepTestPaths;

/**
 * Pure Boring assertion suite for isolated vm0 TypeVm evaluator
 * (positive + negative + visibility isolation + DAG memoization + hash distinction).
 */
class TypeVmAssertTest {
	static var failures:Int = 0;
	static var passed:Int = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (!cond) {
			failures++;
			Console.log("ASSERT FAIL: " + label);
		} else {
			passed++;
		}
	}

	static function parseSource(name:String, src:String):Null<ModuleDecl> {
		var lexRes = Lexer.tokenize(name, src);
		var toks:Null<Array<beep.Lexer.Token>> = null;
		var _sl:Int = switch (lexRes) {
			case Ok(t):
				toks = t;
				0;
			case Err(le):
				failures++;
				Console.log("FAIL [LEX " + name + "]: " + le.message);
				0;
		};
		if (toks == null) return null;
		var parseRes = Parser.parse(toks, name);
		var mod:Null<ModuleDecl> = null;
		var _sp:Int = switch (parseRes) {
			case Ok(m):
				mod = m;
				0;
			case Err(pe):
				failures++;
				Console.log("FAIL [PARSE " + name + "]: " + pe.message);
				0;
		};
		return mod;
	}

	static function isHexN(s:String, n:Int):Bool {
		if (s.length != n) return false;
		var i = 0;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c == null) return false;
			var ok = (c >= 48 && c <= 57) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70);
			if (!ok) return false;
			i = i + 1;
		}
		return true;
	}

	static function collectRecords(mod:ModuleDecl, modName:String):Array<{mod:String, decl:RecordDecl}> {
		var recs:Array<{mod:String, decl:RecordDecl}> = [];
		var i = 0;
		while (i < mod.decls.length) {
			var _sd:Int = switch (mod.decls[i]) {
				case DRecord(r):
					recs.push({mod: modName, decl: r});
					0;
				case DFn(_) | DEnum(_) | DInterface(_) | DImpl(_) | DTypeAlias(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
					0;
			};
			i = i + 1;
		}
		return recs;
	}

	static function expectAliasEq(
		res:TypeVmEvalModuleResult,
		name:String,
		expected:TypeVal,
		label:String
	):Void {
		if (!res.aliases.exists(name)) {
			assertTrue(false, label + " (missing alias " + name + ")");
			return;
		}
		var actual = res.aliases.get(name);
		if (actual == null) {
			assertTrue(false, label + " (null alias " + name + ")");
			return;
		}
		var ok = TypeVm.valsEqual(actual, expected);
		assertTrue(ok, label + " (expected " + TypeVm.valToString(expected) + ", got " + TypeVm.valToString(actual) + ")");
	}

	static function testTrywrite48():Void {
		var path = BeepTestPaths.resolveRepoPath("packages/beep/trywrites/48-type-level-router-and-orm.beep");
		var src = "";
		switch (Fs.readText(path)) {
			case Ok(text): src = text;
			case Err(_):
				assertTrue(false, "read trywrite 48 failed");
				return;
		}
		if (src.length == 0) {
			assertTrue(false, "read trywrite 48 returned empty");
			return;
		}

		var mod = parseSource(path, src);
		if (mod == null) return;

		var evalRes = TypeVm.evalModule(mod, null);
		var out:Null<TypeVmEvalModuleResult> = null;
		var _se:Int = switch (evalRes) {
			case Ok(r):
				out = r;
				0;
			case Err(e):
				assertTrue(false, "evalModule(48) failed: " + TypeVm.errorCodeName(e.code) + ": " + e.message);
				0;
		};
		if (out == null) return;

		var strPrim = TVPrim("String");
		var i64Prim = TVPrim("Int64");

		var httpMethod = TVUnion([TVLitStr("GET"), TVLitStr("POST"), TVLitStr("PUT"), TVLitStr("PATCH"), TVLitStr("DELETE")]);
		var safeMethod = TVUnion([TVLitStr("GET"), TVLitStr("POST"), TVLitStr("PUT"), TVLitStr("PATCH")]);
		var readOnlyMethod = TVUnion([TVLitStr("GET"), TVLitStr("PATCH")]);

		expectAliasEq(out, "HttpMethod", httpMethod, "trywrite48 HttpMethod");
		expectAliasEq(out, "SafeMethod", safeMethod, "trywrite48 SafeMethod");
		expectAliasEq(out, "ReadOnlyMethod", readOnlyMethod, "trywrite48 ReadOnlyMethod");

		var ctx = TypeVm.newContext(mod, null);
		var exclRes = TypeVm.evalAlias(ctx, "Exclude", [httpMethod, TVLitStr("DELETE")]);
		var _sx:Int = switch (exclRes) {
			case Ok(v):
				assertTrue(TypeVm.valsEqual(v, safeMethod), "Exclude<HttpMethod, DELETE> == SafeMethod (got " + TypeVm.valToString(v) + ")");
				0;
			case Err(e):
				assertTrue(false, "Exclude<HttpMethod, DELETE> failed: " + TypeVm.errorCodeName(e.code) + ": " + e.message);
				0;
		};

		var userOrderParams = TVRecord([
			{name: "userId", ty: strPrim, isPrivate: false, declOrder: 0, originModule: "trywrite48"},
			{name: "orderId", ty: strPrim, isPrivate: false, declOrder: 1, originModule: "trywrite48"}
		]);
		expectAliasEq(out, "UserOrderParams", userOrderParams, "trywrite48 UserOrderParams");

		var camelOrderDto = TVRecord([
			{name: "orderId", ty: strPrim, isPrivate: false, declOrder: 0, originModule: "trywrite48"},
			{name: "customerEmail", ty: strPrim, isPrivate: false, declOrder: 1, originModule: "trywrite48"},
			{name: "totalCents", ty: i64Prim, isPrivate: false, declOrder: 2, originModule: "trywrite48"},
			{name: "createdAtMs", ty: i64Prim, isPrivate: false, declOrder: 3, originModule: "trywrite48"},
			{name: "internalAuditNote", ty: strPrim, isPrivate: false, declOrder: 4, originModule: "trywrite48"}
		]);
		expectAliasEq(out, "CamelOrderDto", camelOrderDto, "trywrite48 CamelOrderDto");

		var publicOrderDto = TVRecord([
			{name: "orderId", ty: strPrim, isPrivate: false, declOrder: 0, originModule: "trywrite48"},
			{name: "customerEmail", ty: strPrim, isPrivate: false, declOrder: 1, originModule: "trywrite48"},
			{name: "totalCents", ty: i64Prim, isPrivate: false, declOrder: 2, originModule: "trywrite48"},
			{name: "createdAtMs", ty: i64Prim, isPrivate: false, declOrder: 3, originModule: "trywrite48"}
		]);
		expectAliasEq(out, "PublicOrderDto", publicOrderDto, "trywrite48 PublicOrderDto");

		var publicOrderKey = TVUnion([
			TVLitStr("orderId"),
			TVLitStr("customerEmail"),
			TVLitStr("totalCents"),
			TVLitStr("createdAtMs")
		]);
		expectAliasEq(out, "PublicOrderKey", publicOrderKey, "trywrite48 PublicOrderKey");

		var orderSearchFields = TVRecord([
			{name: "orderId", ty: strPrim, isPrivate: false, declOrder: 0, originModule: "trywrite48"},
			{name: "customerEmail", ty: strPrim, isPrivate: false, declOrder: 1, originModule: "trywrite48"}
		]);
		expectAliasEq(out, "OrderSearchFields", orderSearchFields, "trywrite48 OrderSearchFields");

		var pbRec = TypeVm.prebakeType(userOrderParams, "trywrite48", ctx);
		var _sp1:Int = switch (pbRec) {
			case PBSynthesized(nm):
				var okPfx = nm.length == 26 && nm.substr(0, 10) == "SynRecord_";
				var okHex = okPfx && isHexN(nm.substr(10), 16);
				assertTrue(okHex, "PreBake UserOrderParams -> SynRecord_<16-hex> (got " + nm + ")");
				0;
			case PBNative:
				assertTrue(false, "PreBake UserOrderParams should be PBSynthesized, got PBNative");
				0;
			case PBRejected(code, msg):
				assertTrue(false, "PreBake UserOrderParams rejected: " + TypeVm.errorCodeName(code) + ": " + msg);
				0;
		};

		var pbEnum = TypeVm.prebakeType(safeMethod, "trywrite48", ctx);
		var _sp2:Int = switch (pbEnum) {
			case PBSynthesized(nm):
				var okPfx = nm.length == 24 && nm.substr(0, 8) == "SynEnum_";
				var okHex = okPfx && isHexN(nm.substr(8), 16);
				assertTrue(okHex, "PreBake SafeMethod -> SynEnum_<16-hex> (got " + nm + ")");
				0;
			case PBNative:
				assertTrue(false, "PreBake SafeMethod should be PBSynthesized, got PBNative");
				0;
			case PBRejected(code, msg):
				assertTrue(false, "PreBake SafeMethod rejected: " + TypeVm.errorCodeName(code) + ": " + msg);
				0;
		};
	}

	static function testSameModulePrivateAndDagMemoAndHashes():Void {
		// 1. Same-module private field access via fields(R) and recordOf() and projection
		var modASrc = "module modA\npub record Secret { secret: String, pubField: Int }\npub type PublicView = Secret - { secret }\npub type RoundTrip = recordOf(fields(Secret))\n";
		var modA = parseSource("same_mod_priv.beep", modASrc);
		if (modA != null) {
			var evalRes = TypeVm.evalModule(modA, null);
			var _se:Int = switch (evalRes) {
				case Ok(r):
					assertTrue(r.aliases.exists("PublicView"), "same-module PublicView succeeds");
					assertTrue(r.aliases.exists("RoundTrip"), "same-module recordOf(fields(Secret)) succeeds");
					0;
				case Err(e):
					assertTrue(false, "same-module private access should succeed, got " + TypeVm.errorCodeName(e.code) + ": " + e.message);
					0;
			};

			// 2. Memo key includes visibilityContext + defining module
			var ctx = TypeVm.newContext(modA, null);
			TypeVm.setActiveModule(ctx, "modA");
			var keyA = TypeVm.buildMemoKey(ctx, "PublicView", []);
			TypeVm.setActiveModule(ctx, "modB");
			var keyB = TypeVm.buildMemoKey(ctx, "PublicView", []);
			assertTrue(keyA != keyB, "cross-module memoKey differs by visibilityContext (" + keyA + " vs " + keyB + ")");

			// 3. DAG diamond memoization in prebakeType
			var leaf = TVRecord([{name: "v", ty: TVPrim("Int"), isPrivate: false, declOrder: 0, originModule: "modA"}]);
			var lvl1 = TVRecord([
				{name: "l", ty: leaf, isPrivate: false, declOrder: 0, originModule: "modA"},
				{name: "r", ty: leaf, isPrivate: false, declOrder: 1, originModule: "modA"}
			]);
			var lvl2 = TVRecord([
				{name: "l", ty: lvl1, isPrivate: false, declOrder: 0, originModule: "modA"},
				{name: "r", ty: lvl1, isPrivate: false, declOrder: 1, originModule: "modA"}
			]);
			var lvl3 = TVRecord([
				{name: "l", ty: lvl2, isPrivate: false, declOrder: 0, originModule: "modA"},
				{name: "r", ty: lvl2, isPrivate: false, declOrder: 1, originModule: "modA"}
			]);
			var dagCtx = TypeVm.newContext(modA, null);
			var t1 = TypeVm.prebakeType(lvl3, "modA", dagCtx);
			var t2 = TypeVm.prebakeType(lvl3, "modA", dagCtx);
			var name1 = "";
			var name2 = "";
			var _st1:Int = switch (t1) {
				case PBSynthesized(n): name1 = n; 0;
				case PBNative | PBRejected(_, _): 0;
			};
			var _st2:Int = switch (t2) {
				case PBSynthesized(n): name2 = n; 0;
				case PBNative | PBRejected(_, _): 0;
			};
			assertTrue(name1 != "" && name1 == name2, "prebakeType DAG diamond deterministic SynRecord");
			assertTrue(dagCtx.preBakeHits >= 4, "prebakeType DAG diamond hits memo cache (hits=" + dagCtx.preBakeHits + ")");
		}

		// 4. signatureHash (32-hex / 16B) distinct from SynRecord_<16-hex> (8B) and binds config + semantics + typeFns
		var cfg1 = TypeVm.defaultConfig();
		var cfg2:TypeVmConfig = {maxRecursionDepth: 32, maxFuel: 100000, maxCacheEntries: 4096, maxKeyLength: 1024};
		var sem = TypeVm.compilerSemanticsHash();
		var sig1 = TypeVm.signatureHashHex(sem, cfg1, "tf_v1");
		var sig2 = TypeVm.signatureHashHex(sem, cfg2, "tf_v1");
		var sig3 = TypeVm.signatureHashHex(sem, cfg1, "tf_v2");
		assertTrue(isHexN(sem, 32), "compilerSemanticsHash is 32-hex (16B)");
		assertTrue(isHexN(sig1, 32), "signatureHashHex is 32-hex (16B)");
		assertTrue(sig1 != sig2, "signatureHashHex changes when TypeVmConfig changes");
		assertTrue(sig1 != sig3, "signatureHashHex changes when typeFns digest changes");
	}

	static function testNegatives():Void {
		// 1. Infinite recursive type alias -> depth/fuel error
		var loopSrc = "pub type Loop<T> = Loop<T>\npub type Boom = Loop<Int>\n";
		var loopMod = parseSource("neg_loop.beep", loopSrc);
		if (loopMod != null) {
			var res = TypeVm.evalModule(loopMod, {maxRecursionDepth: 16, maxFuel: 500, maxCacheEntries: 64, maxKeyLength: 512});
			var _sr:Int = switch (res) {
				case Ok(_):
					assertTrue(false, "Loop<Int> should fail, got Ok");
					0;
				case Err(e):
					var ok = e.code == PREBAKE_DIRECT_CYCLE || e.code == TYPE_VM_DEPTH_EXCEEDED || e.code == TYPE_VM_FUEL_EXCEEDED;
					assertTrue(ok, "Loop<Int> returns cycle/depth/fuel error (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};

			// 1b. Strict maxFuel exceeded
			var fuelRes = TypeVm.evalModule(loopMod, {maxRecursionDepth: 1000, maxFuel: 5, maxCacheEntries: 64, maxKeyLength: 512});
			var _sf:Int = switch (fuelRes) {
				case Ok(_):
					assertTrue(false, "strict fuel limit should fail, got Ok");
					0;
				case Err(e):
					assertTrue(e.code == TYPE_VM_FUEL_EXCEEDED, "strict fuel returns TYPE_VM_FUEL_EXCEEDED (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};

			// 1c. Strict maxRecursionDepth exceeded
			var depthRes = TypeVm.evalModule(loopMod, {maxRecursionDepth: 3, maxFuel: 100000, maxCacheEntries: 64, maxKeyLength: 512});
			var _sd:Int = switch (depthRes) {
				case Ok(_):
					assertTrue(false, "strict depth limit should fail, got Ok");
					0;
				case Err(e):
					assertTrue(e.code == TYPE_VM_DEPTH_EXCEEDED, "strict depth returns TYPE_VM_DEPTH_EXCEEDED (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}

		// 2. Cache entry limit & key length limit
		var cacheSrc = "module cacheMod\npub type A = String\npub type B = Int\npub type C = Bool\n";
		var cacheMod = parseSource("neg_cache.beep", cacheSrc);
		if (cacheMod != null) {
			var cacheRes = TypeVm.evalModule(cacheMod, {maxRecursionDepth: 64, maxFuel: 100000, maxCacheEntries: 1, maxKeyLength: 512});
			var _sc:Int = switch (cacheRes) {
				case Ok(_):
					assertTrue(false, "maxCacheEntries=1 should fail on 2nd alias");
					0;
				case Err(e):
					assertTrue(e.code == TYPE_VM_CACHE_EXCEEDED, "maxCacheEntries=1 returns TYPE_VM_CACHE_EXCEEDED (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};

			var keyRes = TypeVm.evalModule(cacheMod, {maxRecursionDepth: 64, maxFuel: 100000, maxCacheEntries: 64, maxKeyLength: 8});
			var _sk:Int = switch (keyRes) {
				case Ok(_):
					assertTrue(false, "maxKeyLength=8 should fail");
					0;
				case Err(e):
					assertTrue(e.code == TYPE_VM_KEY_TOO_LONG, "maxKeyLength=8 returns TYPE_VM_KEY_TOO_LONG (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}

		// 3. Direct record cycle (non-generic)
		var cycSrc = "pub record A { b: B }\npub record B { a: A }\n";
		var cycMod = parseSource("neg_cycle.beep", cycSrc);
		if (cycMod != null) {
			var cycRes = TypeVm.checkRecordCycles(collectRecords(cycMod, "neg_cycle"));
			var _sc:Int = switch (cycRes) {
				case Ok(_):
					assertTrue(false, "direct record cycle A<->B should fail");
					0;
				case Err(e):
					assertTrue(e.code == PREBAKE_DIRECT_CYCLE, "direct record cycle returns PREBAKE_DIRECT_CYCLE (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}

		// 3b. Generic/parameterized record direct self-cycle
		var gCycSrc = "pub record BadNode<T> { next: BadNode<T> }\n";
		var gCycMod = parseSource("neg_gen_cycle.beep", gCycSrc);
		if (gCycMod != null) {
			var gcRes = TypeVm.checkRecordCycles(collectRecords(gCycMod, "neg_gen_cycle"));
			var _sgc:Int = switch (gcRes) {
				case Ok(_):
					assertTrue(false, "generic record cycle BadNode<T> should fail");
					0;
				case Err(e):
					assertTrue(e.code == PREBAKE_DIRECT_CYCLE, "generic record cycle returns PREBAKE_DIRECT_CYCLE (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}

		// 3c. Generic/parameterized record mutual cycle
		var gmCycSrc = "pub record GA<T> { b: GB<T> }\npub record GB<T> { a: GA<T> }\n";
		var gmCycMod = parseSource("neg_gen_mutual_cycle.beep", gmCycSrc);
		if (gmCycMod != null) {
			var gmcRes = TypeVm.checkRecordCycles(collectRecords(gmCycMod, "neg_gen_mutual_cycle"));
			var _sgmc:Int = switch (gmcRes) {
				case Ok(_):
					assertTrue(false, "generic mutual record cycle GA<T><->GB<T> should fail");
					0;
				case Err(e):
					assertTrue(e.code == PREBAKE_DIRECT_CYCLE, "generic mutual record cycle returns PREBAKE_DIRECT_CYCLE (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}

		// 3d. Indirect container generic recursion (allowed per spec)
		var indArrMod = parseSource("pos_ind_array.beep", "pub record Node<T> { value: T, children: Array<Node<T>> }\n");
		if (indArrMod != null) {
			var rArr = TypeVm.checkRecordCycles(collectRecords(indArrMod, "pos_ind_array"));
			var _sia:Int = switch (rArr) {
				case Ok(_): assertTrue(true, "indirect Array<Node<T>> cycle check passes"); 0;
				case Err(e): assertTrue(false, "indirect Array<Node<T>> should pass, got " + TypeVm.errorCodeName(e.code) + ": " + e.message); 0;
			};
		}
		var indOptMod = parseSource("pos_ind_option.beep", "pub record List<T> { head: T, next: Option<List<T>> }\n");
		if (indOptMod != null) {
			var rOpt = TypeVm.checkRecordCycles(collectRecords(indOptMod, "pos_ind_option"));
			var _sio:Int = switch (rOpt) {
				case Ok(_): assertTrue(true, "indirect Option<List<T>> cycle check passes"); 0;
				case Err(e): assertTrue(false, "indirect Option<List<T>> should pass, got " + TypeVm.errorCodeName(e.code) + ": " + e.message); 0;
			};
		}
		var indMapMod = parseSource("pos_ind_map.beep", "pub record Graph<T> { edges: Map<String, Graph<T>> }\n");
		if (indMapMod != null) {
			var rMap = TypeVm.checkRecordCycles(collectRecords(indMapMod, "pos_ind_map"));
			var _sim:Int = switch (rMap) {
				case Ok(_): assertTrue(true, "indirect Map<String, Graph<T>> cycle check passes"); 0;
				case Err(e): assertTrue(false, "indirect Map<String, Graph<T>> should pass, got " + TypeVm.errorCodeName(e.code) + ": " + e.message); 0;
			};
		}

		// 3e. Cross-module same-named records must not collide
		var cm1 = parseSource("cm1.beep", "pub record Shared { x: Int }\npub record RefOther { y: Other }\n");
		var cm2 = parseSource("cm2.beep", "pub record Shared { y: String }\npub record Other { z: RefOther }\n");
		if (cm1 != null && cm2 != null) {
			var combined = collectRecords(cm1, "cm1").concat(collectRecords(cm2, "cm2"));
			var rCm = TypeVm.checkRecordCycles(combined);
			var _scm:Int = switch (rCm) {
				case Ok(_): assertTrue(true, "cross-module same-named records do not collide"); 0;
				case Err(e): assertTrue(false, "cross-module same-named records should pass, got " + TypeVm.errorCodeName(e.code) + ": " + e.message); 0;
			};
		}

		// 3f. Generic alias wrapping a direct cycle must fail
		var wrapMod = parseSource("neg_wrap_cycle.beep", "pub type Wrap<T> = T\npub record BadWrap { w: Wrap<BadWrap> }\n");
		if (wrapMod != null) {
			var rWrap = TypeVm.checkRecordCycles(collectRecords(wrapMod, "neg_wrap_cycle"));
			var _sw:Int = switch (rWrap) {
				case Ok(_): assertTrue(false, "generic alias wrapping cycle BadWrap should fail"); 0;
				case Err(e): assertTrue(e.code == PREBAKE_DIRECT_CYCLE, "generic alias wrapping cycle returns PREBAKE_DIRECT_CYCLE (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};
		}

		// 3g. TyMinus stripping the cyclic field must not false-positive
		var minusMod = parseSource("pos_minus_cycle.beep", "pub record SafeMinus { safe: { next: SafeMinus, ok: Int } - { next } }\n");
		if (minusMod != null) {
			var rMinus = TypeVm.checkRecordCycles(collectRecords(minusMod, "pos_minus_cycle"));
			var _sm:Int = switch (rMinus) {
				case Ok(_): assertTrue(true, "TyMinus stripping cyclic field passes without false positive"); 0;
				case Err(e): assertTrue(false, "TyMinus stripping cyclic field should pass, got " + TypeVm.errorCodeName(e.code) + ": " + e.message); 0;
			};
		}

		// 3h. TyCall returning direct cycle must fail with PREBAKE_DIRECT_CYCLE
		var callMod = parseSource("neg_call_cycle.beep", "pub record CallCyc { selfRef: filterFields(CallCyc, Int) }\n");
		if (callMod != null) {
			var callCtx = TypeVm.newContext(callMod, null);
			var rCall = TypeVm.checkRecordCycles(collectRecords(callMod, "neg_call_cycle"), callCtx);
			var _scl:Int = switch (rCall) {
				case Ok(_): assertTrue(false, "TyCall returning direct cycle should fail"); 0;
				case Err(e): assertTrue(e.code == PREBAKE_DIRECT_CYCLE, "TyCall returning direct cycle returns PREBAKE_DIRECT_CYCLE (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};
		}

		// 4. Cross-module private field violations (projection, alias, fields(), merge, combinators)
		var modASrc = "module modA\npub record Secret { secret: String, pub pubField: Int }\npub type SecretAlias = Secret\n";
		var modBSrc = "module modB\npub type LeakDirect = Secret - { pubField }\npub type LeakAlias = SecretAlias - { pubField }\npub type SafeStripDirect = Secret - { secret }\npub type SafeStripAlias = SecretAlias - { secret }\npub type LeakFields = fields(SecretAlias)\npub type LeakMerge = SecretAlias + { extra: Int }\npub type LeakKeys = keys(SecretAlias)\npub type LeakFilter = filterFields(SecretAlias, String)\npub type LeakRename = renameKeys(SecretAlias, PascalCase)\npub type LeakMapTypes = mapFieldTypes(SecretAlias, String -> Int)\npub type LeakRecordOf = recordOf(SecretAlias)\n";
		var modA = parseSource("modA.beep", modASrc);
		var modB = parseSource("modB.beep", modBSrc);
		if (modA != null && modB != null) {
			var ctx = TypeVm.newContext(modA, null);
			TypeVm.registerModule(ctx, modB, "modB");
			TypeVm.setActiveModule(ctx, "modB");

			var leak1 = TypeVm.evalAlias(ctx, "LeakDirect", []);
			var _sl1:Int = switch (leak1) {
				case Ok(v): assertTrue(false, "cross-module Secret - { pubField } should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakDirect returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};

			var leak2 = TypeVm.evalAlias(ctx, "LeakAlias", []);
			var _sl2:Int = switch (leak2) {
				case Ok(v): assertTrue(false, "cross-module SecretAlias - { pubField } should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakAlias returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};

			var expectedPubOnly = TVRecord([{name: "pubField", ty: TVPrim("Int"), isPrivate: false, declOrder: 0, originModule: "modA"}]);
			var safe1 = TypeVm.evalAlias(ctx, "SafeStripDirect", []);
			var _ss1:Int = switch (safe1) {
				case Ok(v): assertTrue(TypeVm.valsEqual(v, expectedPubOnly), "SafeStripDirect Secret - { secret } yields public fields only (got " + TypeVm.valToString(v) + ")"); 0;
				case Err(e): assertTrue(false, "SafeStripDirect should pass, got " + TypeVm.errorCodeName(e.code) + ": " + e.message); 0;
			};

			var safe2 = TypeVm.evalAlias(ctx, "SafeStripAlias", []);
			var _ss2:Int = switch (safe2) {
				case Ok(v): assertTrue(TypeVm.valsEqual(v, expectedPubOnly), "SafeStripAlias SecretAlias - { secret } yields public fields only (got " + TypeVm.valToString(v) + ")"); 0;
				case Err(e): assertTrue(false, "SafeStripAlias should pass, got " + TypeVm.errorCodeName(e.code) + ": " + e.message); 0;
			};

			var leak3 = TypeVm.evalAlias(ctx, "LeakFields", []);
			var _sl3:Int = switch (leak3) {
				case Ok(v): assertTrue(false, "cross-module fields(SecretAlias) should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakFields returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};

			var leak4 = TypeVm.evalAlias(ctx, "LeakMerge", []);
			var _sl4:Int = switch (leak4) {
				case Ok(v): assertTrue(false, "cross-module merge(SecretAlias) should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakMerge returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};

			var leak5 = TypeVm.evalAlias(ctx, "LeakKeys", []);
			var _sl5:Int = switch (leak5) {
				case Ok(v): assertTrue(false, "cross-module keys(SecretAlias) should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakKeys returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};

			var leak6 = TypeVm.evalAlias(ctx, "LeakFilter", []);
			var _sl6:Int = switch (leak6) {
				case Ok(v): assertTrue(false, "cross-module filterFields(SecretAlias, String) should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakFilter returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};

			var leak7 = TypeVm.evalAlias(ctx, "LeakRename", []);
			var _sl7:Int = switch (leak7) {
				case Ok(v): assertTrue(false, "cross-module renameKeys(SecretAlias, PascalCase) should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakRename returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};

			var leak8 = TypeVm.evalAlias(ctx, "LeakMapTypes", []);
			var _sl8:Int = switch (leak8) {
				case Ok(v): assertTrue(false, "cross-module mapFieldTypes(SecretAlias, String -> Int) should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakMapTypes returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};

			var leak9 = TypeVm.evalAlias(ctx, "LeakRecordOf", []);
			var _sl9:Int = switch (leak9) {
				case Ok(v): assertTrue(false, "cross-module recordOf(SecretAlias) should fail, got " + TypeVm.valToString(v)); 0;
				case Err(e): assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "LeakRecordOf returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};
		}

		// 4b. prebakeType fuel & depth limits (P2-1)
		var pbMod = parseSource("neg_pb_limits.beep", "module pbMod\n");
		if (pbMod != null) {
			var deepVal:TypeVal = TVPrim("Int");
			var di = 0;
			while (di < 6) {
				deepVal = TVRecord([{name: "n", ty: deepVal, isPrivate: false, declOrder: 0, originModule: "pbMod"}]);
				di = di + 1;
			}
			var pbFuelCtx = TypeVm.newContext(pbMod, {maxRecursionDepth: 64, maxFuel: 2, maxCacheEntries: 64, maxKeyLength: 512});
			var pbFuelRes = TypeVm.prebakeType(deepVal, "pbMod", pbFuelCtx);
			var _spbf:Int = switch (pbFuelRes) {
				case PBRejected(code, _): assertTrue(code == TYPE_VM_FUEL_EXCEEDED, "prebakeType fuel limit returns TYPE_VM_FUEL_EXCEEDED (got " + TypeVm.errorCodeName(code) + ")"); 0;
				case PBNative | PBSynthesized(_): assertTrue(false, "prebakeType fuel limit should fail"); 0;
			};
			var pbDepthCtx = TypeVm.newContext(pbMod, {maxRecursionDepth: 3, maxFuel: 100000, maxCacheEntries: 64, maxKeyLength: 512});
			var pbDepthRes = TypeVm.prebakeType(deepVal, "pbMod", pbDepthCtx);
			var _spbd:Int = switch (pbDepthRes) {
				case PBRejected(code, _): assertTrue(code == TYPE_VM_DEPTH_EXCEEDED, "prebakeType depth limit returns TYPE_VM_DEPTH_EXCEEDED (got " + TypeVm.errorCodeName(code) + ")"); 0;
				case PBNative | PBSynthesized(_): assertTrue(false, "prebakeType depth limit should fail"); 0;
			};
		}

		// 4c. Deep nested TyPlus expression without evalAlias hits TYPE_VM_DEPTH_EXCEEDED (P2-2)
		var deepExprSrc = "module deepExprMod\npub type DeepPlus = { a0: Int } + { a1: Int } + { a2: Int } + { a3: Int } + { a4: Int } + { a5: Int } + { a6: Int }\n";
		var deepExprMod = parseSource("neg_deep_expr.beep", deepExprSrc);
		if (deepExprMod != null) {
			var deRes = TypeVm.evalModule(deepExprMod, {maxRecursionDepth: 4, maxFuel: 100000, maxCacheEntries: 64, maxKeyLength: 512});
			var _sde:Int = switch (deRes) {
				case Ok(_): assertTrue(false, "deep nested TyPlus should fail with depth exceeded"); 0;
				case Err(e): assertTrue(e.code == TYPE_VM_DEPTH_EXCEEDED, "deep nested TyPlus returns TYPE_VM_DEPTH_EXCEEDED (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};
		}

		// 5. fields(R) non-escape at runtime boundary
		var ft = TVFieldTable([{name: "x", ty: TVPrim("Int"), isPrivate: false, declOrder: 0, originModule: "modA"}]);
		var escRes = TypeVm.validateNonEscaping(ft);
		var _se:Int = switch (escRes) {
			case Ok(_): assertTrue(false, "fields(R) validateNonEscaping should reject escape"); 0;
			case Err(e): assertTrue(e.code == TYPE_VM_FIELD_TABLE_ESCAPE, "validateNonEscaping returns TYPE_VM_FIELD_TABLE_ESCAPE"); 0;
		};
		var pbFt = TypeVm.prebakeType(ft, "modA", null);
		var _spft:Int = switch (pbFt) {
			case PBRejected(code, _): assertTrue(code == TYPE_VM_FIELD_TABLE_ESCAPE, "prebakeType rejects escaping TVFieldTable"); 0;
			case PBNative | PBSynthesized(_): assertTrue(false, "prebakeType should reject TVFieldTable"); 0;
		};

		// 6. Forbidden host/IO/concurrency capability
		var hostSrc = "pub type BadHost = pureHost(\"read\")\n";
		var hostMod = parseSource("neg_host.beep", hostSrc);
		if (hostMod != null) {
			var hRes = TypeVm.evalModule(hostMod, null);
			var _sh:Int = switch (hRes) {
				case Ok(_): assertTrue(false, "pureHost should fail in TypeVm"); 0;
				case Err(e): assertTrue(e.code == TYPE_VM_FORBIDDEN_CAP, "pureHost returns TYPE_VM_FORBIDDEN_CAP (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};
		}

		// 7. compileError("bad route")
		var ceSrc = 'pub type Bad = compileError("bad route")\n';
		var ceMod = parseSource("neg_ce.beep", ceSrc);
		if (ceMod != null) {
			var ceRes = TypeVm.evalModule(ceMod, null);
			var _sce:Int = switch (ceRes) {
				case Ok(_): assertTrue(false, "compileError should fail, got Ok"); 0;
				case Err(e): assertTrue(e.code == COMPILE_ERROR, "compileError returns COMPILE_ERROR (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};
		}

		// 8. Duplicate incompatible key & arity mismatch
		var dupSrc = "pub type Dup = { a: String } + { a: Int }\n";
		var dupMod = parseSource("neg_dup.beep", dupSrc);
		if (dupMod != null) {
			var dRes = TypeVm.evalModule(dupMod, null);
			var _sdup:Int = switch (dRes) {
				case Ok(_): assertTrue(false, "incompatible merge should fail"); 0;
				case Err(e): assertTrue(e.code == TYPE_VM_DUPLICATE_KEY, "incompatible merge returns TYPE_VM_DUPLICATE_KEY (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};
		}
		var aritySrc = "pub type Arity = keys({ a: Int }, Int)\n";
		var arityMod = parseSource("neg_arity.beep", aritySrc);
		if (arityMod != null) {
			var aRes = TypeVm.evalModule(arityMod, null);
			var _sa:Int = switch (aRes) {
				case Ok(_): assertTrue(false, "keys arity mismatch should fail"); 0;
				case Err(e): assertTrue(e.code == TYPE_VM_ARITY_MISMATCH, "keys arity mismatch returns TYPE_VM_ARITY_MISMATCH (got " + TypeVm.errorCodeName(e.code) + ")"); 0;
			};
		}
	}

	static function testMemoHitsAndRegisterModuleInvalidation():Void {
		var modV1 = parseSource("memo_mod_v1.beep", "module memoMod\npub type MyAlias = String\n");
		var modV2 = parseSource("memo_mod_v2.beep", "module memoMod\npub type MyAlias = Int\n");
		if (modV1 == null || modV2 == null) return;

		var ctx = TypeVm.newContext(modV1, null);
		assertTrue(ctx.memoHits == 0, "memoHits starts at 0 before alias evaluation");

		var firstRes = TypeVm.evalAlias(ctx, "MyAlias", []);
		var _s1:Int = switch (firstRes) {
			case Ok(v):
				assertTrue(TypeVm.valsEqual(v, TVPrim("String")), "first evalAlias(MyAlias) returns String (got " + TypeVm.valToString(v) + ")");
				0;
			case Err(e):
				assertTrue(false, "first evalAlias(MyAlias) failed: " + TypeVm.errorCodeName(e.code) + ": " + e.message);
				0;
		};
		assertTrue(ctx.memoHits == 0, "first evalAlias(MyAlias) misses memo cache (hits=" + ctx.memoHits + ")");

		var secondRes = TypeVm.evalAlias(ctx, "MyAlias", []);
		var _s2:Int = switch (secondRes) {
			case Ok(v):
				assertTrue(TypeVm.valsEqual(v, TVPrim("String")), "second evalAlias(MyAlias) returns cached String (got " + TypeVm.valToString(v) + ")");
				0;
			case Err(e):
				assertTrue(false, "second evalAlias(MyAlias) failed: " + TypeVm.errorCodeName(e.code) + ": " + e.message);
				0;
		};
		assertTrue(ctx.memoHits > 0, "second evalAlias(MyAlias) hits memo cache (memoHits=" + ctx.memoHits + ")");

		TypeVm.registerModule(ctx, modV2, "memoMod");
		assertTrue(ctx.memoCount == 0, "registerModule invalidates old memo cache (memoCount=" + ctx.memoCount + ")");

		var updatedRes = TypeVm.evalAlias(ctx, "MyAlias", []);
		var _s3:Int = switch (updatedRes) {
			case Ok(v):
				assertTrue(TypeVm.valsEqual(v, TVPrim("Int")), "evalAlias(MyAlias) after registerModule returns updated Int (got " + TypeVm.valToString(v) + ")");
				0;
			case Err(e):
				assertTrue(false, "evalAlias(MyAlias) after registerModule failed: " + TypeVm.errorCodeName(e.code) + ": " + e.message);
				0;
		};
	}

	static function testRm15cAnd15d():Void {
		var sp:beep.Ast.Span = { file: "rm15.beep", line: 1, col: 1, start: 0, end: 1 };
		var mod:ModuleDecl = {
			name: ["app"],
			imports: [],
			decls: [
				DTypeAlias({
					vis: VPublic,
					attrs: [],
					name: "WrapOpt",
					typeParams: [{ name: "T", bounds: [], defaultType: null, span: sp }],
					target: beep.Ast.TypeExpr.TyNamed(["Option"], [beep.Ast.TypeExpr.TyNamed(["T"], [], sp)], sp),
					span: sp
				}),
				DRecord({
					vis: VPublic,
					attrs: [],
					name: "Pair",
					typeParams: [],
					fields: [
						{ vis: VPublic, attrs: [], name: "a", ty: beep.Ast.TypeExpr.TyNamed(["Int"], [], sp), defaultExpr: null, declOrder: 0, span: sp },
						{ vis: VPublic, attrs: [], name: "b", ty: beep.Ast.TypeExpr.TyNamed(["String"], [], sp), defaultExpr: null, declOrder: 1, span: sp }
					],
					methods: [],
					span: sp
				})
			],
			span: sp
		};
		var ctx = TypeVm.newContext(mod, TypeVm.defaultConfig());
		// 1. TyFn preserves parameter and return types
		var fnExpr = beep.Ast.TypeExpr.TyFn(
			[beep.Ast.TypeExpr.TyNamed(["Int"], [], sp), beep.Ast.TypeExpr.TyNamed(["String"], [], sp)],
			beep.Ast.TypeExpr.TyNamed(["Bool"], [], sp),
			false,
			sp
		);
		switch (TypeVm.evalExpr(ctx, fnExpr, new std.HashMap<String, TypeVal>())) {
			case Ok(v):
				var s = TypeVm.valToString(v);
				assertTrue(s == "(Int, String) -> Bool", "RM-15c: TyFn preserves signature (got " + s + ")");
			case Err(e):
				assertTrue(false, "RM-15c: TyFn failed: " + e.message);
		}
		// 2. evalNamed preserves cross-module generic arguments
		var genExpr = beep.Ast.TypeExpr.TyNamed(["pkg", "Box"], [beep.Ast.TypeExpr.TyNamed(["Int"], [], sp)], sp);
		switch (TypeVm.evalExpr(ctx, genExpr, new std.HashMap<String, TypeVal>())) {
			case Ok(v):
				var s = TypeVm.valToString(v);
				assertTrue(s == "pkg.Box<Int>", "RM-15c: evalNamed preserves module + generic args (got " + s + ")");
			case Err(e):
				assertTrue(false, "RM-15c: evalNamed failed: " + e.message);
		}
		// 3. mapFieldTypes applies real TypeVm alias function
		var mapExpr = beep.Ast.TypeExpr.TyCall(
			"mapFieldTypes",
			[beep.Ast.TypeExpr.TyNamed(["Pair"], [], sp), beep.Ast.TypeExpr.TyNamed(["WrapOpt"], [], sp)],
			sp
		);
		switch (TypeVm.evalExpr(ctx, mapExpr, new std.HashMap<String, TypeVal>())) {
			case Ok(v):
				var s = TypeVm.valToString(v);
				assertTrue(s.indexOf("Option<Int>") >= 0 && s.indexOf("Option<String>") >= 0, "RM-15c: mapFieldTypes applies alias fn (got " + s + ")");
			case Err(e):
				assertTrue(false, "RM-15c: mapFieldTypes failed: " + e.message);
		}
		// 4. RM-15d: originModule == "" private field must NOT bypass visibility check
		var emptyOriginRec = TypeVal.TVRecord([
			{ name: "secret", ty: TypeVal.TVPrim("String"), isPrivate: true, declOrder: 0, originModule: "" }
		]);
		switch (TypeVm.prebakeType(emptyOriginRec, "app", ctx)) {
			case PBRejected(code, _):
				assertTrue(code == PRIVATE_FIELD_VIOLATION, "RM-15d: empty originModule private field rejected with PRIVATE_FIELD_VIOLATION");
			case _:
				assertTrue(false, "RM-15d: empty originModule private field must be rejected");
		}
	}

	static function testV234Soundness():Void {
		var sp:beep.Ast.Span = { file: "v234.beep", start: 0, end: 0, line: 1, col: 1 };
		var mod:beep.Ast.ModuleDecl = {
			name: ["app"],
			imports: [],
			decls: [
				DTypeAlias({
					vis: VPublic,
					attrs: [],
					name: "LoopA",
					typeParams: [],
					target: beep.Ast.TypeExpr.TyNamed(["LoopB"], [], sp),
					span: sp
				}),
				DTypeAlias({
					vis: VPublic,
					attrs: [],
					name: "LoopB",
					typeParams: [],
					target: beep.Ast.TypeExpr.TyNamed(["LoopA"], [], sp),
					span: sp
				}),
				DRecord({
					vis: VPublic,
					attrs: [],
					name: "Clash",
					typeParams: [],
					fields: [
						{ vis: VPublic, attrs: [], name: "foo_bar", ty: beep.Ast.TypeExpr.TyNamed(["Int"], [], sp), defaultExpr: null, declOrder: 0, span: sp },
						{ vis: VPublic, attrs: [], name: "fooBar", ty: beep.Ast.TypeExpr.TyNamed(["String"], [], sp), defaultExpr: null, declOrder: 1, span: sp }
					],
					methods: [],
					span: sp
				})
			],
			span: sp
		};
		var ctx = TypeVm.newContext(mod, TypeVm.defaultConfig());
		var emptyEnv = new std.HashMap<String, TypeVal>();

		// 1. R3-04: Nested meta-table escape inside TVTuple, TVFn, TVDyn must be rejected
		var ft = TypeVal.TVFieldTable([{ name: "x", ty: TypeVal.TVPrim("Int"), isPrivate: false, declOrder: 0, originModule: "app" }]);
		var kl = TypeVal.TVKeyList(["x"]);
		switch (TypeVm.validateNonEscaping(TypeVal.TVTuple([TypeVal.TVPrim("Int"), ft]))) {
			case Err(e): assertTrue(e.code == TYPE_VM_FIELD_TABLE_ESCAPE, "V2-34: TVTuple containing TVFieldTable rejected");
			case Ok(_): assertTrue(false, "V2-34: TVTuple containing TVFieldTable must fail");
		}
		switch (TypeVm.validateNonEscaping(TypeVal.TVFn([kl], TypeVal.TVPrim("Unit"), false))) {
			case Err(e): assertTrue(e.code == TYPE_VM_FIELD_TABLE_ESCAPE, "V2-34: TVFn param containing TVKeyList rejected");
			case Ok(_): assertTrue(false, "V2-34: TVFn param containing TVKeyList must fail");
		}
		switch (TypeVm.validateNonEscaping(TypeVal.TVDyn(ft))) {
			case Err(e): assertTrue(e.code == TYPE_VM_FIELD_TABLE_ESCAPE, "V2-34: TVDyn containing TVFieldTable rejected");
			case Ok(_): assertTrue(false, "V2-34: TVDyn containing TVFieldTable must fail");
		}
		switch (TypeVm.prebakeType(TypeVal.TVTuple([TypeVal.TVPrim("Int"), ft]), "app", ctx)) {
			case PBRejected(code, _): assertTrue(code == TYPE_VM_FIELD_TABLE_ESCAPE, "V2-34: preBake TVTuple escape rejected");
			case PBNative | PBSynthesized(_): assertTrue(false, "V2-34: preBake TVTuple escape must be rejected");
		}

		// 2. R3-05: Float literal 1.5 and invalid literal must be rejected (no silent truncation)
		switch (TypeVm.evalExpr(ctx, beep.Ast.TypeExpr.TyLiteral("1.5", sp), emptyEnv)) {
			case Err(e): assertTrue(e.code == TYPE_VM_INVALID_OP, "V2-34: float literal 1.5 rejected");
			case Ok(v): assertTrue(false, "V2-34: float literal 1.5 must fail, got " + TypeVm.valToString(v));
		}
		switch (TypeVm.evalExpr(ctx, beep.Ast.TypeExpr.TyLiteral("abc", sp), emptyEnv)) {
			case Err(e): assertTrue(e.code == TYPE_VM_INVALID_OP, "V2-34: bare invalid literal rejected");
			case Ok(v): assertTrue(false, "V2-34: bare invalid literal must fail, got " + TypeVm.valToString(v));
		}
		switch (TypeVm.evalExpr(ctx, beep.Ast.TypeExpr.TyLiteral("-42", sp), emptyEnv)) {
			case Ok(TVLitInt(n)): assertTrue(n == -42, "V2-34: signed int literal -42 accepted");
			case Ok(_) | Err(_): assertTrue(false, "V2-34: signed int literal -42 expected TVLitInt(-42)");
		}

		// 3. R3-06: Length-prefixed encoding distinguishes "a,b" vs ["a", "b"] and delimiter collisions
		var klSingle = TypeVal.TVKeyList(["a,b"]);
		var klTwo = TypeVal.TVKeyList(["a", "b"]);
		assertTrue(TypeVm.valToKey(klSingle) != TypeVm.valToKey(klTwo), "V2-34: key list a,b vs a + b distinct");
		var r1 = TypeVm.canonicalRecordKey([{ name: "a", typeKey: "b,c:d" }]);
		var r2 = TypeVm.canonicalRecordKey([{ name: "a", typeKey: "b" }, { name: "c", typeKey: "d" }]);
		assertTrue(r1 != r2, "V2-34: canonicalRecordKey length prefix prevents delimiter collision");

		// 4. R3-18: preBakeMemo isolates structurally identical records with private fields from different modules
		var privApp = TypeVal.TVRecord([{ name: "secret", ty: TypeVal.TVPrim("Int"), isPrivate: true, declOrder: 0, originModule: "app" }]);
		var privOther = TypeVal.TVRecord([{ name: "secret", ty: TypeVal.TVPrim("Int"), isPrivate: true, declOrder: 0, originModule: "other" }]);
		switch (TypeVm.prebakeType(privApp, "app", ctx)) {
			case PBSynthesized(_): assertTrue(true, "V2-34: same-module private record allowed");
			case PBNative | PBRejected(_, _): assertTrue(false, "V2-34: same-module private record should synthesize");
		}
		switch (TypeVm.prebakeType(privOther, "app", ctx)) {
			case PBRejected(code, _): assertTrue(code == PRIVATE_FIELD_VIOLATION, "V2-34: cross-module private record rejected despite same shape");
			case PBNative | PBSynthesized(_): assertTrue(false, "V2-34: cross-module private record must not hit same-module cache");
		}

		// 5. R3-13: renameKeys rejects invalid style and duplicate converted field names
		var badStyleExpr = beep.Ast.TypeExpr.TyCall("renameKeys", [beep.Ast.TypeExpr.TyNamed(["Clash"], [], sp), beep.Ast.TypeExpr.TyLiteral('"SankeCase"', sp)], sp);
		switch (TypeVm.evalExpr(ctx, badStyleExpr, emptyEnv)) {
			case Err(e): assertTrue(e.code == TYPE_VM_INVALID_OP, "V2-34: renameKeys invalid style rejected");
			case Ok(_): assertTrue(false, "V2-34: renameKeys invalid style must fail");
		}
		var dupKeyExpr = beep.Ast.TypeExpr.TyCall("renameKeys", [beep.Ast.TypeExpr.TyNamed(["Clash"], [], sp), beep.Ast.TypeExpr.TyNamed(["CamelCase"], [], sp)], sp);
		switch (TypeVm.evalExpr(ctx, dupKeyExpr, emptyEnv)) {
			case Err(e): assertTrue(e.code == TYPE_VM_DUPLICATE_KEY, "V2-34: renameKeys duplicate field rejected");
			case Ok(_): assertTrue(false, "V2-34: renameKeys duplicate field must fail");
		}

		// 6. R3-14 & R3-20: recordFromKeys rejects non-string union member; unionOf rejects non-array; unknown .cases rejected
		var badRfk = beep.Ast.TypeExpr.TyCall(
			"recordFromKeys",
			[beep.Ast.TypeExpr.TyUnion(beep.Ast.TypeExpr.TyLiteral('"a"', sp), beep.Ast.TypeExpr.TyNamed(["Int"], [], sp), sp), beep.Ast.TypeExpr.TyNamed(["String"], [], sp)],
			sp
		);
		switch (TypeVm.evalExpr(ctx, badRfk, emptyEnv)) {
			case Err(e): assertTrue(e.code == TYPE_VM_INVALID_OP, "V2-34: recordFromKeys non-string union member rejected");
			case Ok(_): assertTrue(false, "V2-34: recordFromKeys non-string union member must fail");
		}
		var badUnionOf = beep.Ast.TypeExpr.TyCall("unionOf", [beep.Ast.TypeExpr.TyNamed(["Int"], [], sp)], sp);
		switch (TypeVm.evalExpr(ctx, badUnionOf, emptyEnv)) {
			case Err(e): assertTrue(e.code == TYPE_VM_INVALID_OP, "V2-34: unionOf non-array rejected");
			case Ok(_): assertTrue(false, "V2-34: unionOf non-array must fail");
		}
		switch (TypeVm.evalExpr(ctx, beep.Ast.TypeExpr.TyNamed(["NoSuchEnum", "cases"], [], sp), emptyEnv)) {
			case Err(e): assertTrue(e.code == TYPE_VM_UNKNOWN_SYMBOL, "V2-34: unknown Enum.cases rejected");
			case Ok(_): assertTrue(false, "V2-34: unknown Enum.cases must fail");
		}

		// 7. R3-21: evalAlias reports PREBAKE_DIRECT_CYCLE for cyclic aliases
		switch (TypeVm.evalAlias(ctx, "LoopA", [])) {
			case Err(e): assertTrue(e.code == PREBAKE_DIRECT_CYCLE, "V2-34: cyclic alias reports PREBAKE_DIRECT_CYCLE");
			case Ok(_): assertTrue(false, "V2-34: cyclic alias must fail");
		}
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testTrywrite48();
		testSameModulePrivateAndDagMemoAndHashes();
		testMemoHitsAndRegisterModuleInvalidation();
		testRm15cAnd15d();
		testV234Soundness();
		testNegatives();
		Console.log("TypeVmAssertTest: passed=" + passed + " failures=" + failures);
	}

	@:test("TypeVmAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TypeVmAssertTest failures");
		Test.ok(passed > 0, "TypeVmAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

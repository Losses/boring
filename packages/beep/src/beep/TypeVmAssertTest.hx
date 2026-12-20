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
import beep.Vm;

/**
 * Pure Boring assertion suite for TypeVm (positive + negative + VM bootstrap + pre-bake gate).
 */
class TypeVmAssertTest {
	static var failures:Int = 0;
	static var passed:Int = 0;

	static function assertTrue(cond:Bool, label:String):Void {
		if (!cond) {
			failures = failures + 1;
			Console.log("ASSERT FAIL: " + label);
		} else {
			passed = passed + 1;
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
				failures = failures + 1;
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
				failures = failures + 1;
				Console.log("FAIL [PARSE " + name + "]: " + pe.message);
				0;
		};
		return mod;
	}

	static function isHex16(s:String):Bool {
		if (s.length != 16) return false;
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
		var path = "packages/beep/trywrites/48-type-level-router-and-orm.beep";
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

		// Test Exclude<HttpMethod, "DELETE"> == SafeMethod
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

		// UserOrderParams == { userId: String, orderId: String }
		var userOrderParams = TVRecord([
			{name: "userId", ty: strPrim, isPrivate: false, declOrder: 0},
			{name: "orderId", ty: strPrim, isPrivate: false, declOrder: 1}
		]);
		expectAliasEq(out, "UserOrderParams", userOrderParams, "trywrite48 UserOrderParams");

		// CamelOrderDto
		var camelOrderDto = TVRecord([
			{name: "orderId", ty: strPrim, isPrivate: false, declOrder: 0},
			{name: "customerEmail", ty: strPrim, isPrivate: false, declOrder: 1},
			{name: "totalCents", ty: i64Prim, isPrivate: false, declOrder: 2},
			{name: "createdAtMs", ty: i64Prim, isPrivate: false, declOrder: 3},
			{name: "internalAuditNote", ty: strPrim, isPrivate: false, declOrder: 4}
		]);
		expectAliasEq(out, "CamelOrderDto", camelOrderDto, "trywrite48 CamelOrderDto");

		// PublicOrderDto
		var publicOrderDto = TVRecord([
			{name: "orderId", ty: strPrim, isPrivate: false, declOrder: 0},
			{name: "customerEmail", ty: strPrim, isPrivate: false, declOrder: 1},
			{name: "totalCents", ty: i64Prim, isPrivate: false, declOrder: 2},
			{name: "createdAtMs", ty: i64Prim, isPrivate: false, declOrder: 3}
		]);
		expectAliasEq(out, "PublicOrderDto", publicOrderDto, "trywrite48 PublicOrderDto");

		// PublicOrderKey
		var publicOrderKey = TVUnion([
			TVLitStr("orderId"),
			TVLitStr("customerEmail"),
			TVLitStr("totalCents"),
			TVLitStr("createdAtMs")
		]);
		expectAliasEq(out, "PublicOrderKey", publicOrderKey, "trywrite48 PublicOrderKey");

		// OrderSearchFields
		var orderSearchFields = TVRecord([
			{name: "orderId", ty: strPrim, isPrivate: false, declOrder: 0},
			{name: "customerEmail", ty: strPrim, isPrivate: false, declOrder: 1}
		]);
		expectAliasEq(out, "OrderSearchFields", orderSearchFields, "trywrite48 OrderSearchFields");

		// Pre-Bake Gate checks
		var pbRec = TypeVm.preBake(userOrderParams, "trywrite48", ctx);
		var _sp1:Int = switch (pbRec) {
			case PBSynthesized(nm):
				var okPfx = nm.length == 26 && nm.substr(0, 10) == "SynRecord_";
				var okHex = okPfx && isHex16(nm.substr(10));
				assertTrue(okHex, "PreBake UserOrderParams -> SynRecord_<16-hex> (got " + nm + ")");
				0;
			case PBNative:
				assertTrue(false, "PreBake UserOrderParams should be PBSynthesized, got PBNative");
				0;
			case PBRejected(code, msg):
				assertTrue(false, "PreBake UserOrderParams rejected: " + TypeVm.errorCodeName(code) + ": " + msg);
				0;
		};

		var pbEnum = TypeVm.preBake(safeMethod, "trywrite48", ctx);
		var _sp2:Int = switch (pbEnum) {
			case PBSynthesized(nm):
				var okPfx = nm.length == 24 && nm.substr(0, 8) == "SynEnum_";
				var okHex = okPfx && isHex16(nm.substr(8));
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

	static function testVmBootstrap():Void {
		var src = "pub fn doubleVal(n: Int) -> Int { return n * 2 }\n";
		var mod = parseSource("bootstrap_test.beep", src);
		if (mod == null) return;
		var res = TypeVm.evalComptimeFnToLiteral(mod, "doubleVal", [VI32(21)], null);
		var _sr:Int = switch (res) {
			case Ok(tv):
				assertTrue(TypeVm.valsEqual(tv, TVLitInt(42)), "evalComptimeFnToLiteral doubleVal(21) == TVLitInt(42) (got " + TypeVm.valToString(tv) + ")");
				0;
			case Err(e):
				assertTrue(false, "evalComptimeFnToLiteral failed: " + TypeVm.errorCodeName(e.code) + ": " + e.message);
				0;
		};
	}

	static function testNegatives():Void {
		// 1. Infinite recursive type alias
		var loopSrc = "pub type Loop<T> = Loop<T>\npub type Boom = Loop<Int>\n";
		var loopMod = parseSource("neg_loop.beep", loopSrc);
		if (loopMod != null) {
			var res = TypeVm.evalModule(loopMod, {maxRecursionDepth: 16, maxFuel: 500});
			var _sr:Int = switch (res) {
				case Ok(v):
					assertTrue(false, "Loop<Int> should fail, got Ok");
					0;
				case Err(e):
					var ok = e.code == TYPE_VM_DEPTH_EXCEEDED || e.code == TYPE_VM_FUEL_EXCEEDED;
					assertTrue(ok, "Loop<Int> returns depth/fuel error (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}

		// 2. Direct record cycle
		var cycSrc = "pub record A { b: B }\npub record B { a: A }\n";
		var cycMod = parseSource("neg_cycle.beep", cycSrc);
		if (cycMod != null) {
			var recs:Array<RecordDecl> = [];
			var i = 0;
			while (i < cycMod.decls.length) {
				var _sd:Int = switch (cycMod.decls[i]) {
					case DRecord(r):
						recs.push(r);
						0;
					case DFn(_) | DEnum(_) | DInterface(_) | DImpl(_) | DTypeAlias(_) | DConst(_) | DIsland(_) | DGraph(_) | DExtern(_) | DHostClass(_) | DHost(_) | DFrom(_) | DBudget(_) | DDomain(_) | DSlot(_) | DAdapter(_) | DPlugin(_) | DLoad(_) | DProject(_) | DLet(_):
						0;
				};
				i = i + 1;
			}
			var cycRes = TypeVm.checkRecordCycles(recs);
			var _sc:Int = switch (cycRes) {
				case Ok(_):
					assertTrue(false, "direct record cycle A<->B should fail");
					0;
				case Err(e):
					assertTrue(e.code == PREBAKE_DIRECT_CYCLE, "direct record cycle returns PREBAKE_DIRECT_CYCLE (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}

		// 3. Cross-module private field projection leak
		var modASrc = "module modA\npub record Secret { secret: String, pubField: Int }\n";
		var modBSrc = "module modB\npub type Leak = Secret - { secret }\n";
		var modA = parseSource("modA.beep", modASrc);
		var modB = parseSource("modB.beep", modBSrc);
		if (modA != null && modB != null) {
			var ctx = TypeVm.newContext(modA, null);
			TypeVm.registerModule(ctx, modB, "modB");
			ctx.currentModule = "modB";
			var leakRes = TypeVm.evalAlias(ctx, "Leak", []);
			var _sl:Int = switch (leakRes) {
				case Ok(v):
					assertTrue(false, "cross-module private projection should fail, got " + TypeVm.valToString(v));
					0;
				case Err(e):
					assertTrue(e.code == PRIVATE_FIELD_VIOLATION, "cross-module private projection returns PRIVATE_FIELD_VIOLATION (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}

		// 4. compileError("bad route")
		var ceSrc = 'pub type Bad = compileError("bad route")\n';
		var ceMod = parseSource("neg_ce.beep", ceSrc);
		if (ceMod != null) {
			var ceRes = TypeVm.evalModule(ceMod, null);
			var _sce:Int = switch (ceRes) {
				case Ok(_):
					assertTrue(false, "compileError should fail, got Ok");
					0;
				case Err(e):
					assertTrue(e.code == COMPILE_ERROR, "compileError returns COMPILE_ERROR (got " + TypeVm.errorCodeName(e.code) + ")");
					0;
			};
		}
	}

	public static function main():Void {
		testTrywrite48();
		testVmBootstrap();
		testNegatives();
		Console.log("TypeVmAssertTest: passed=" + passed + " failures=" + failures);
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

package beep;

import std.Console;
import std.Process;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import std.Test;

/**
 * Pure Boring assertion suite for TyperSymbols (WU-09):
 *  - 1 file = 1 module enforcement
 *  - Intra-package mutual imports (A <-> B)
 *  - Cross-package import DAG gate + explicit cyclePath
 *  - Const initialization DAG gate + explicit cyclePath
 *  - Duplicate symbols, private/package visibility & null const checks
 */
class TyperSymbolsAssertTest {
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

	static function mkMod(name:Array<String>, imports:Array<ImportDecl>, decls:Array<TopDecl>, file:String):ModuleDecl {
		return {
			name: name,
			imports: imports,
			decls: decls,
			span: sp(file)
		};
	}

	static function mkInput(file:String, pkg:String, modName:String, imports:Array<ImportDecl>, decls:Array<TopDecl>):ModuleInput {
		return {
			file: file,
			packageName: pkg,
			moduleName: modName,
			ast: mkMod(modName.split("."), imports, decls, file)
		};
	}

	static function mkImportAll(path:Array<String>, alias:Null<String>, file:String):ImportDecl {
		return {
			vis: VPrivate,
			path: path,
			symbols: null,
			alias: alias,
			span: sp(file)
		};
	}

	static function mkImportSyms(path:Array<String>, syms:Array<String>, file:String):ImportDecl {
		var list:Array<ImportSymbol> = [];
		var i = 0;
		while (i < syms.length) {
			list.push({
				name: syms[i],
				alias: null,
				span: sp(file)
			});
			i = i + 1;
		}
		return {
			vis: VPrivate,
			path: path,
			symbols: list,
			alias: null,
			span: sp(file)
		};
	}

	static function mkFn(name:String, vis:Visibility, file:String):TopDecl {
		return DFn({
			vis: vis,
			attrs: [],
			effect: null,
			isFlow: false,
			isExtern: false,
			name: name,
			typeParams: [],
			params: [],
			retType: null,
			fromParam: null,
			whereBounds: [],
			body: null,
			span: sp(file)
		});
	}

	static function mkConst(name:String, vis:Visibility, value:Expr, file:String):TopDecl {
		return DConst({
			vis: vis,
			attrs: [],
			name: name,
			ty: null,
			value: value,
			span: sp(file)
		});
	}

	static function mkRecord(name:String, vis:Visibility, fields:Array<FieldDecl>, file:String):TopDecl {
		return DRecord({
			vis: vis,
			attrs: [],
			name: name,
			typeParams: [],
			fields: fields,
			methods: [],
			span: sp(file)
		});
	}

	static function mkField(name:String, vis:Visibility, order:Int, file:String):FieldDecl {
		return {
			vis: vis,
			attrs: [],
			name: name,
			ty: TyNamed(["Int"], [], sp(file)),
			defaultExpr: null,
			declOrder: order,
			span: sp(file)
		};
	}

	static function indexOfStr(arr:Array<String>, target:String):Int {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == target) return i;
			i = i + 1;
		}
		return -1;
	}

	static function hasErrorKind(errs:Array<SymbolError>, kind:SymbolErrorKind):Bool {
		var expected = TyperSymbols.errorKindName(kind);
		var i = 0;
		while (i < errs.length) {
			if (TyperSymbols.errorKindName(errs[i].kind) == expected) return true;
			i = i + 1;
		}
		return false;
	}

	static function hasCyclePathError(errs:Array<SymbolError>, kind:SymbolErrorKind):Bool {
		var expected = TyperSymbols.errorKindName(kind);
		var i = 0;
		while (i < errs.length) {
			if (TyperSymbols.errorKindName(errs[i].kind) == expected && errs[i].cyclePath.length >= 2) {
				return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function hasExactCyclePath(errs:Array<SymbolError>, kind:SymbolErrorKind, expectedPath:Array<String>):Bool {
		var expected = TyperSymbols.errorKindName(kind);
		var i = 0;
		while (i < errs.length) {
			var e = errs[i];
			if (TyperSymbols.errorKindName(e.kind) == expected && e.cyclePath.length == expectedPath.length) {
				var ok = true;
				var j = 0;
				while (j < expectedPath.length) {
					if (e.cyclePath[j] != expectedPath[j]) {
						ok = false;
						break;
					}
					j = j + 1;
				}
				if (ok) return true;
			}
			i = i + 1;
		}
		return false;
	}

	static function mkParam(name:String, file:String):Param {
		return {
			name: name,
			ty: TyNamed(["Int"], [], sp(file)),
			isInout: false,
			isMut: false,
			isSelf: false,
			defaultExpr: null,
			span: sp(file)
		};
	}

	static function expectOk(inputs:Array<ModuleInput>, label:String):Null<SymbolTable> {
		var res = TyperSymbols.build(inputs);
		var out:Null<SymbolTable> = null;
		var _s:Int = switch (res) {
			case Ok(t):
				out = t;
				passed++;
				0;
			case Err(errs):
				failures++;
				var msg = errs.length > 0 ? TyperSymbols.formatError(errs[0]) : "unknown";
				Console.log("ASSERT FAIL: " + label + " (unexpected err: " + msg + ")");
				0;
		};
		return out;
	}

	static function expectErr(inputs:Array<ModuleInput>, kind:SymbolErrorKind, requireCyclePath:Bool, label:String):Void {
		var res = TyperSymbols.build(inputs);
		var _s:Int = switch (res) {
			case Ok(_):
				failures++;
				Console.log("ASSERT FAIL: " + label + " (expected error " + TyperSymbols.errorKindName(kind) + ", got Ok)");
				0;
			case Err(errs):
				var matched = requireCyclePath ? hasCyclePathError(errs, kind) : hasErrorKind(errs, kind);
				assertTrue(matched, label + " (got " + (errs.length > 0 ? TyperSymbols.formatError(errs[0]) : "none") + ")");
				0;
		};
	}

	static function testPositiveCases():Void {
		// 1. Intra-package mutual imports A <-> B
		var a = mkInput("a.beep", "pkg", "pkg.a", [mkImportSyms(["pkg", "b"], ["helperB"], "a.beep")], [
			mkFn("entryA", VPublic, "a.beep"),
			mkFn("helperA", VPackage, "a.beep")
		]);
		var b = mkInput("b.beep", "pkg", "pkg.b", [mkImportSyms(["pkg", "a"], ["helperA"], "b.beep")], [
			mkFn("helperB", VPackage, "b.beep"),
			mkFn("secretB", VPrivate, "b.beep")
		]);
		var t1 = expectOk([a, b], "pos: intra-package mutual imports A <-> B");
		if (t1 != null) {
			assertTrue(t1.packageOrder.length == 1 && t1.packageOrder[0] == "pkg", "pos: single package order");
			// 2. Visibility checks on mutual table
			switch (TyperSymbols.checkSymbolAccess(t1, "pkg.a", "pkg.b", "helperB", sp("a.beep"))) {
				case Ok(_): passed++;
				case Err(e): assertTrue(false, "pos: VPackage access inside same package failed: " + e.message);
			}
			switch (TyperSymbols.checkSymbolAccess(t1, "pkg.b", "pkg.b", "secretB", sp("b.beep"))) {
				case Ok(_): passed++;
				case Err(e): assertTrue(false, "pos: VPrivate access inside own module failed: " + e.message);
			}
		}

		// 3. Valid cross-package DAG: app -> mid -> core
		var core = mkInput("core.beep", "core", "core.base", [], [
			mkRecord("User", VPublic, [
				mkField("id", VPublic, 0, "core.beep"),
				mkField("password", VPrivate, 1, "core.beep"),
				mkField("internalTag", VPackage, 2, "core.beep")
			], "core.beep"),
			mkConst("BASE", VPublic, EInt("10", SNone, sp("core.beep")), "core.beep")
		]);
		var mid = mkInput("mid.beep", "mid", "mid.service", [mkImportSyms(["core", "base"], ["User", "BASE"], "mid.beep")], [
			mkConst("OFFSET", VPublic, EBinary(OpAdd, EIdent("BASE", sp("mid.beep")), EInt("5", SNone, sp("mid.beep")), sp("mid.beep")), "mid.beep")
		]);
		var app = mkInput("app.beep", "app", "app.main", [mkImportSyms(["mid", "service"], ["OFFSET"], "app.beep")], [
			mkConst("TOTAL", VPrivate, EBinary(OpMul, EIdent("OFFSET", sp("app.beep")), EInt("2", SNone, sp("app.beep")), sp("app.beep")), "app.beep")
		]);
		var t2 = expectOk([app, mid, core], "pos: valid cross-package DAG app -> mid -> core");
		if (t2 != null) {
			var idxCore = indexOfStr(t2.packageOrder, "core");
			var idxMid = indexOfStr(t2.packageOrder, "mid");
			var idxApp = indexOfStr(t2.packageOrder, "app");
			assertTrue(idxCore >= 0 && idxMid > idxCore && idxApp > idxMid, "pos: packageOrder topo core < mid < app");

			var icBase = indexOfStr(t2.constOrder, "core.base::BASE");
			var icOff = indexOfStr(t2.constOrder, "mid.service::OFFSET");
			var icTot = indexOfStr(t2.constOrder, "app.main::TOTAL");
			assertTrue(icBase >= 0 && icOff > icBase && icTot > icOff, "pos: constOrder topo BASE < OFFSET < TOTAL");

			// Positive field access: public field from outside package
			switch (TyperSymbols.checkFieldAccess(t2, "app.main", "core.base", "User", "id", sp("app.beep"))) {
				case Ok(_): passed++;
				case Err(e): assertTrue(false, "pos: public field access failed: " + e.message);
			}
			// Negative field access: private field from outside module
			switch (TyperSymbols.checkFieldAccess(t2, "app.main", "core.base", "User", "password", sp("app.beep"))) {
				case Ok(_): assertTrue(false, "neg: private field access from outside module must fail");
				case Err(e): assertTrue(TyperSymbols.errorKindName(e.kind) == "SEPrivateAccess", "neg: private field error kind");
			}
			// Negative field access: package field from outside package
			switch (TyperSymbols.checkFieldAccess(t2, "app.main", "core.base", "User", "internalTag", sp("app.beep"))) {
				case Ok(_): assertTrue(false, "neg: package field access from outside package must fail");
				case Err(e): assertTrue(TyperSymbols.errorKindName(e.kind) == "SEPrivateAccess", "neg: package field error kind");
			}
		}

		// 4. Lexical shadowing inside const initializers (must NOT report SEConstCycle)
		var shFile = "sh.beep";
		var shMod = mkInput(shFile, "pkg", "pkg.sh", [], [
			// const A = { let A = 1; A + 1 }
			mkConst("A", VPublic, EBlock([
				SLet(PIdent("A", sp(shFile)), null, EInt("1", SNone, sp(shFile)), null, sp(shFile))
			], EBinary(OpAdd, EIdent("A", sp(shFile)), EInt("1", SNone, sp(shFile)), sp(shFile)), sp(shFile)), shFile),
			// const X = fn(X: Int) => X + 1
			mkConst("X", VPublic, EClosure([mkParam("X", shFile)], null, false, FExpr(
				EBinary(OpAdd, EIdent("X", sp(shFile)), EInt("1", SNone, sp(shFile)), sp(shFile))
			), sp(shFile)), shFile),
			// const M = match 1 { M => M + 1 }
			mkConst("M", VPublic, EMatch(EInt("1", SNone, sp(shFile)), [
				{
					pattern: PIdent("M", sp(shFile)),
					guard: null,
					body: EBinary(OpAdd, EIdent("M", sp(shFile)), EInt("1", SNone, sp(shFile)), sp(shFile)),
					span: sp(shFile)
				}
			], sp(shFile)), shFile)
		]);
		expectOk([shMod], "pos: const local shadowing via let/closure/match");

		// 5. Diamond shared DAG (both package DAG and const DAG must NOT report cycle)
		var dBase = mkInput("db.beep", "dBase", "dBase.m", [], [
			mkConst("ROOT", VPublic, EInt("1", SNone, sp("db.beep")), "db.beep")
		]);
		var dLeft = mkInput("dl.beep", "dLeft", "dLeft.m", [mkImportSyms(["dBase", "m"], ["ROOT"], "dl.beep")], [
			mkConst("LEFT", VPublic, EBinary(OpAdd, EIdent("ROOT", sp("dl.beep")), EInt("2", SNone, sp("dl.beep")), sp("dl.beep")), "dl.beep")
		]);
		var dRight = mkInput("dr2.beep", "dRight", "dRight.m", [mkImportSyms(["dBase", "m"], ["ROOT"], "dr2.beep")], [
			mkConst("RIGHT", VPublic, EBinary(OpAdd, EIdent("ROOT", sp("dr2.beep")), EInt("3", SNone, sp("dr2.beep")), sp("dr2.beep")), "dr2.beep")
		]);
		var dTop = mkInput("dt.beep", "dTop", "dTop.m", [
			mkImportSyms(["dLeft", "m"], ["LEFT"], "dt.beep"),
			mkImportSyms(["dRight", "m"], ["RIGHT"], "dt.beep")
		], [
			mkConst("TOP", VPublic, EBinary(OpAdd, EIdent("LEFT", sp("dt.beep")), EIdent("RIGHT", sp("dt.beep")), sp("dt.beep")), "dt.beep")
		]);
		var tDiamond = expectOk([dTop, dLeft, dRight, dBase], "pos: diamond shared package & const DAG");
		if (tDiamond != null) {
			var pBase = indexOfStr(tDiamond.packageOrder, "dBase");
			var pLeft = indexOfStr(tDiamond.packageOrder, "dLeft");
			var pRight = indexOfStr(tDiamond.packageOrder, "dRight");
			var pTop = indexOfStr(tDiamond.packageOrder, "dTop");
			assertTrue(pBase >= 0 && pLeft > pBase && pRight > pBase && pTop > pLeft && pTop > pRight, "pos: diamond packageOrder topo");

			var cRoot = indexOfStr(tDiamond.constOrder, "dBase.m::ROOT");
			var cLeft = indexOfStr(tDiamond.constOrder, "dLeft.m::LEFT");
			var cRight = indexOfStr(tDiamond.constOrder, "dRight.m::RIGHT");
			var cTop = indexOfStr(tDiamond.constOrder, "dTop.m::TOP");
			assertTrue(cRoot >= 0 && cLeft > cRoot && cRight > cRoot && cTop > cLeft && cTop > cRight, "pos: diamond constOrder topo");
		}

		// 6. alias.CONST cross-module reference + shadowed alias not treated as module alias
		var srcAlias = mkInput("src_a.beep", "pa", "pa.cfg", [], [
			mkConst("PORT", VPublic, EInt("8080", SNone, sp("src_a.beep")), "src_a.beep"),
			mkConst("SECRET", VPrivate, EInt("99", SNone, sp("src_a.beep")), "src_a.beep")
		]);
		var useAlias = mkInput("use_a.beep", "pb", "pb.main", [mkImportAll(["pa", "cfg"], "cfg", "use_a.beep")], [
			mkConst("ADDR", VPublic, EField(EIdent("cfg", sp("use_a.beep")), "PORT", sp("use_a.beep")), "use_a.beep"),
			// local variable named 'cfg' shadows module alias 'cfg' -> cfg.SECRET must NOT trigger SEPrivateAccess
			mkConst("SHADOWED_ALIAS", VPublic, EBlock([
				SLet(PIdent("cfg", sp("use_a.beep")), null, EInt("0", SNone, sp("use_a.beep")), null, sp("use_a.beep"))
			], EField(EIdent("cfg", sp("use_a.beep")), "SECRET", sp("use_a.beep")), sp("use_a.beep")), "use_a.beep")
		]);
		var tAlias = expectOk([useAlias, srcAlias], "pos: alias.CONST public ref & shadowed alias");
		if (tAlias != null) {
			var iPort = indexOfStr(tAlias.constOrder, "pa.cfg::PORT");
			var iAddr = indexOfStr(tAlias.constOrder, "pb.main::ADDR");
			assertTrue(iPort >= 0 && iAddr > iPort, "pos: alias.CONST topo PORT < ADDR");
		}

		// 7. Single-segment modules with empty packageName must NOT share empty package for VPackage
		var singleA = mkInput("foo.beep", "", "foo", [], [
			mkFn("pkgOnly", VPackage, "foo.beep")
		]);
		var singleB = mkInput("bar.beep", "", "bar", [], [
			mkFn("caller", VPublic, "bar.beep")
		]);
		var tSingle = expectOk([singleA, singleB], "pos: single-segment modules empty packageName build");
		if (tSingle != null) {
			switch (TyperSymbols.checkSymbolAccess(tSingle, "bar", "foo", "pkgOnly", sp("bar.beep"))) {
				case Ok(_): assertTrue(false, "neg: single-segment modules must not share empty package for VPackage");
				case Err(e): assertTrue(TyperSymbols.errorKindName(e.kind) == "SEPrivateAccess", "neg: single-segment VPackage denied");
			}
		}
	}

	static function testNegativeCases():Void {
		// 1. Cross-package cycle: pkg1 -> pkg2 -> pkg1
		var p1 = mkInput("p1.beep", "pkg1", "pkg1.m", [mkImportAll(["pkg2", "m"], "p2", "p1.beep")], [mkFn("f1", VPublic, "p1.beep")]);
		var p2 = mkInput("p2.beep", "pkg2", "pkg2.m", [mkImportAll(["pkg1", "m"], "p1", "p2.beep")], [mkFn("f2", VPublic, "p2.beep")]);
		expectErr([p1, p2], SECrossPackageCycle, true, "neg: cross-package cycle pkg1 -> pkg2 -> pkg1");

		// 1b. 3-package cycle exact cyclePath assertion: pA -> pB -> pC -> pA
		var cA = mkInput("ca.beep", "pA", "pA.m", [mkImportAll(["pB", "m"], "b", "ca.beep")], []);
		var cB = mkInput("cb.beep", "pB", "pB.m", [mkImportAll(["pC", "m"], "c", "cb.beep")], []);
		var cC = mkInput("cc3.beep", "pC", "pC.m", [mkImportAll(["pA", "m"], "a", "cc3.beep")], []);
		switch (TyperSymbols.build([cA, cB, cC])) {
			case Ok(_):
				assertTrue(false, "neg: 3-package cycle must fail");
			case Err(errs):
				assertTrue(hasExactCyclePath(errs, SECrossPackageCycle, ["pA", "pB", "pC", "pA"]), "neg: 3-package exact cyclePath [pA, pB, pC, pA]");
		}

		// 2. Const cycle within module: A = B + 1; B = A + 1
		var cc = mkInput("cc.beep", "pkg", "pkg.cc", [], [
			mkConst("A", VPublic, EBinary(OpAdd, EIdent("B", sp("cc.beep")), EInt("1", SNone, sp("cc.beep")), sp("cc.beep")), "cc.beep"),
			mkConst("B", VPublic, EBinary(OpAdd, EIdent("A", sp("cc.beep")), EInt("1", SNone, sp("cc.beep")), sp("cc.beep")), "cc.beep")
		]);
		expectErr([cc], SEConstCycle, true, "neg: const cycle A -> B -> A");

		// 2b. Self-cycle const A = A
		var selfC = mkInput("sc.beep", "pkg", "pkg.sc", [], [
			mkConst("A", VPublic, EIdent("A", sp("sc.beep")), "sc.beep")
		]);
		switch (TyperSymbols.build([selfC])) {
			case Ok(_):
				assertTrue(false, "neg: self-cycle const A = A must fail");
			case Err(errs):
				assertTrue(hasExactCyclePath(errs, SEConstCycle, ["pkg.sc::A", "pkg.sc::A"]), "neg: self-cycle exact cyclePath");
		}

		// 2c. let A = A; A (RHS references outer const A before binding takes effect)
		var letRhs = mkInput("lr.beep", "pkg", "pkg.lr", [], [
			mkConst("A", VPublic, EBlock([
				SLet(PIdent("A", sp("lr.beep")), null, EIdent("A", sp("lr.beep")), null, sp("lr.beep"))
			], EIdent("A", sp("lr.beep")), sp("lr.beep")), "lr.beep")
		]);
		expectErr([letRhs], SEConstCycle, true, "neg: let A = A; A still reports SEConstCycle");

		// 2d. alias.CONST illegal private/package access
		var privConstSrc = mkInput("pcs.beep", "pa", "pa.cfg", [], [
			mkConst("PRIV", VPrivate, EInt("1", SNone, sp("pcs.beep")), "pcs.beep"),
			mkConst("PKG", VPackage, EInt("2", SNone, sp("pcs.beep")), "pcs.beep")
		]);
		var privConstUse = mkInput("pcu.beep", "pb", "pb.use", [mkImportAll(["pa", "cfg"], "cfg", "pcu.beep")], [
			mkConst("BAD1", VPublic, EField(EIdent("cfg", sp("pcu.beep")), "PRIV", sp("pcu.beep")), "pcu.beep"),
			mkConst("BAD2", VPublic, EField(EIdent("cfg", sp("pcu.beep")), "PKG", sp("pcu.beep")), "pcu.beep")
		]);
		expectErr([privConstSrc, privConstUse], SEPrivateAccess, false, "neg: alias.CONST private/package access rejected");

		// 2e. Import alias conflict: import pkg1.foo + import pkg2.foo
		var f1m = mkInput("f1.beep", "pkg1", "pkg1.foo", [], [mkFn("a", VPublic, "f1.beep")]);
		var f2m = mkInput("f2.beep", "pkg2", "pkg2.foo", [], [mkFn("b", VPublic, "f2.beep")]);
		var aliasDup = mkInput("ad.beep", "app", "app.ad", [
			mkImportAll(["pkg1", "foo"], null, "ad.beep"),
			mkImportAll(["pkg2", "foo"], null, "ad.beep")
		], []);
		expectErr([f1m, f2m, aliasDup], SEDuplicateSymbol, false, "neg: import alias collision pkg1.foo vs pkg2.foo");

		// 2f. Selective import duplicate name conflict
		var s1m = mkInput("s1.beep", "pkg1", "pkg1.s1", [], [mkFn("same", VPublic, "s1.beep")]);
		var s2m = mkInput("s2.beep", "pkg2", "pkg2.s2", [], [mkFn("same", VPublic, "s2.beep")]);
		var selDup = mkInput("sd.beep", "app", "app.sd", [
			mkImportSyms(["pkg1", "s1"], ["same"], "sd.beep"),
			mkImportSyms(["pkg2", "s2"], ["same"], "sd.beep")
		], []);
		expectErr([s1m, s2m, selDup], SEDuplicateSymbol, false, "neg: selective import duplicate name conflict");

		// 2g. Selective import conflicts with local top-level declaration
		var selLocalDup = mkInput("sld.beep", "app", "app.sld", [
			mkImportSyms(["pkg1", "s1"], ["same"], "sld.beep")
		], [mkFn("same", VPublic, "sld.beep")]);
		expectErr([s1m, selLocalDup], SEDuplicateSymbol, false, "neg: selective import conflicts with local top-level decl");

		// 3. Cross-module const cycle: m1.X -> m2.Y -> m1.X
		var m1 = mkInput("m1.beep", "pkg", "pkg.m1", [mkImportSyms(["pkg", "m2"], ["Y"], "m1.beep")], [
			mkConst("X", VPublic, EIdent("Y", sp("m1.beep")), "m1.beep")
		]);
		var m2 = mkInput("m2.beep", "pkg", "pkg.m2", [mkImportSyms(["pkg", "m1"], ["X"], "m2.beep")], [
			mkConst("Y", VPublic, EIdent("X", sp("m2.beep")), "m2.beep")
		]);
		expectErr([m1, m2], SEConstCycle, true, "neg: cross-module const cycle m1.X -> m2.Y -> m1.X");

		// 4. Null reference in const initializer
		var cn = mkInput("cn.beep", "pkg", "pkg.cn", [], [
			mkConst("BAD", VPublic, EIdent("null", sp("cn.beep")), "cn.beep")
		]);
		expectErr([cn], SEUninitializedConst, false, "neg: null reference in const initializer");

		// 5. Private symbol import across modules
		var privTarget = mkInput("t.beep", "pkg", "pkg.t", [], [mkFn("hidden", VPrivate, "t.beep")]);
		var privCaller = mkInput("c.beep", "pkg", "pkg.c", [mkImportSyms(["pkg", "t"], ["hidden"], "c.beep")], []);
		expectErr([privTarget, privCaller], SEPrivateAccess, false, "neg: private cross-module symbol import");

		// 6. Package symbol import across packages
		var pkgTarget = mkInput("pt.beep", "pA", "pA.t", [], [mkFn("internalFn", VPackage, "pt.beep")]);
		var pkgCaller = mkInput("pc.beep", "pB", "pB.c", [mkImportSyms(["pA", "t"], ["internalFn"], "pc.beep")], []);
		expectErr([pkgTarget, pkgCaller], SEPrivateAccess, false, "neg: package symbol import across packages");

		// 7. Duplicate file path (1 file = 1 module)
		var df1 = mkInput("dup.beep", "pkg", "pkg.one", [], []);
		var df2 = mkInput("dup.beep", "pkg", "pkg.two", [], []);
		expectErr([df1, df2], SEDuplicateModule, false, "neg: duplicate file path (1 file = 1 module)");

		// 8. Duplicate module name across different files
		var dm1 = mkInput("d1.beep", "pkg", "pkg.same", [], []);
		var dm2 = mkInput("d2.beep", "pkg", "pkg.same", [], []);
		expectErr([dm1, dm2], SEDuplicateModule, false, "neg: duplicate module name across files");

		// 9. Duplicate exported symbol in same module
		var ds = mkInput("ds.beep", "pkg", "pkg.ds", [], [
			mkFn("dupFn", VPublic, "ds.beep"),
			mkFn("dupFn", VPublic, "ds.beep")
		]);
		expectErr([ds], SEDuplicateSymbol, false, "neg: duplicate symbol in module");

		// 10. Duplicate field on record
		var dr = mkInput("dr.beep", "pkg", "pkg.dr", [], [
			mkRecord("BadRec", VPublic, [
				mkField("x", VPublic, 0, "dr.beep"),
				mkField("x", VPublic, 1, "dr.beep")
			], "dr.beep")
		]);
		expectErr([dr], SEDuplicateSymbol, false, "neg: duplicate field on record");

		// 11. Header mismatch
		var hm:ModuleInput = {
			file: "hm.beep",
			packageName: "pkg",
			moduleName: "pkg.expected",
			ast: mkMod(["pkg", "actual"], [], [], "hm.beep")
		};
		expectErr([hm], SEInvalidModuleName, false, "neg: module header mismatch");

		// 12. Missing module / missing symbol imports
		var mm = mkInput("mm.beep", "pkg", "pkg.mm", [mkImportAll(["pkg", "missing"], "m", "mm.beep")], []);
		expectErr([mm], SEMissingModule, false, "neg: missing imported module");
		var ms = mkInput("ms.beep", "pkg", "pkg.ms", [mkImportSyms(["pkg", "t"], ["noSuchSym"], "ms.beep")], []);
		expectErr([privTarget, ms], SEMissingSymbol, false, "neg: missing imported symbol");

		// 13. Indirect const cycle via SKFn: const A = f(); fn f() -> Int { A }
		var indFile = "ind_cycle.beep";
		var indCycle = mkInput(indFile, "pkg", "pkg.ind", [], [
			mkConst("A", VPublic, ECall(EIdent("f", sp(indFile)), [], [], sp(indFile)), indFile),
			DFn({
				vis: VPublic,
				attrs: [],
				effect: null,
				isFlow: false,
				isExtern: false,
				name: "f",
				typeParams: [],
				params: [],
				retType: TyNamed(["Int"], [], sp(indFile)),
				fromParam: null,
				whereBounds: [],
				body: FExpr(EIdent("A", sp(indFile))),
				span: sp(indFile)
			})
		]);
		expectErr([indCycle], SEConstCycle, true, "neg: indirect const cycle const A = f(); fn f() -> Int { A }");

		// 14. std.json.decodeAs<T> requires Codec trait bound
		var jsonFile = "json_bound.beep";
		var jsonCaller = mkInput(jsonFile, "app", "app.j", [mkImportSyms(["std", "json"], ["decodeAs"], jsonFile)], []);
		var tJson = expectOk([jsonCaller], "pos: std.json import synthesizes decodeAs");
		if (tJson != null) {
			var jsonMod = tJson.modules.get("std.json");
			var decSym = jsonMod != null ? jsonMod.symbols.get("decodeAs") : null;
			var hasCodecBound = false;
			if (decSym != null) {
				var fnDecl:Null<beep.Ast.FnDecl> = switch (decSym.decl) {
					case DFn(fd): fd;
					case DExtern(ex):
						switch (ex.inner) {
							case DFn(fd): fd;
							default: null;
						}
					default: null;
				};
				if (fnDecl != null && fnDecl.typeParams.length == 1 && fnDecl.typeParams[0].bounds.length == 1) {
					switch (fnDecl.typeParams[0].bounds[0]) {
						case TyNamed(path, _, _) if (path.length == 1 && path[0] == "Codec"):
							hasCodecBound = true;
						default:
					}
				}
			}
			assertTrue(hasCodecBound, "std.json.decodeAs<T> has explicit Codec trait bound");
		}

		// 15. Visibility preservation on DDomain / DSlot / DAdapter / DPlugin
		var capFile = "cap_vis.beep";
		var capMod = mkInput(capFile, "pkg", "pkg.cap", [], [
			DDomain({name: "PrivDom", members: [], span: sp(capFile)}),
			DExtern({vis: VPublic, attrs: [], inner: DDomain({name: "PubDom", members: [], span: sp(capFile)}), span: sp(capFile)}),
			DSlot({name: "PrivSlot", ty: TyNamed(["Int"], [], sp(capFile)), span: sp(capFile)}),
			DExtern({vis: VPackage, attrs: [], inner: DSlot({name: "PkgSlot", ty: TyNamed(["Int"], [], sp(capFile)), span: sp(capFile)}), span: sp(capFile)}),
			DAdapter({name: "PrivAdp", contractArgs: [], routes: [], members: [], span: sp(capFile)}),
			DExtern({vis: VPublic, attrs: [], inner: DAdapter({name: "PubAdp", contractArgs: [], routes: [], members: [], span: sp(capFile)}), span: sp(capFile)}),
			DPlugin({name: "PrivPlg", ty: TyNamed(["Int"], [], sp(capFile)), members: [], span: sp(capFile)}),
			DExtern({vis: VPackage, attrs: [], inner: DPlugin({name: "PkgPlg", ty: TyNamed(["Int"], [], sp(capFile)), members: [], span: sp(capFile)}), span: sp(capFile)})
		]);
		var otherMod = mkInput("other_cap.beep", "other", "other.use", [], []);
		var tCap = expectOk([capMod, otherMod], "pos: capability decl visibility table build");
		if (tCap != null) {
			var cm = tCap.modules.get("pkg.cap");
			if (cm != null) {
				var pd = cm.symbols.get("PrivDom");
				var ud = cm.symbols.get("PubDom");
				var ps = cm.symbols.get("PrivSlot");
				var ks = cm.symbols.get("PkgSlot");
				var pa = cm.symbols.get("PrivAdp");
				var ua = cm.symbols.get("PubAdp");
				var pp = cm.symbols.get("PrivPlg");
				var kp = cm.symbols.get("PkgPlg");
				assertTrue(pd != null && pd.vis == VPrivate, "standalone DDomain defaults to VPrivate");
				assertTrue(ud != null && ud.vis == VPublic, "DExtern(VPublic) DDomain preserves VPublic");
				assertTrue(ps != null && ps.vis == VPrivate, "standalone DSlot defaults to VPrivate");
				assertTrue(ks != null && ks.vis == VPackage, "DExtern(VPackage) DSlot preserves VPackage");
				assertTrue(pa != null && pa.vis == VPrivate, "standalone DAdapter defaults to VPrivate");
				assertTrue(ua != null && ua.vis == VPublic, "DExtern(VPublic) DAdapter preserves VPublic");
				assertTrue(pp != null && pp.vis == VPrivate, "standalone DPlugin defaults to VPrivate");
				assertTrue(kp != null && kp.vis == VPackage, "DExtern(VPackage) DPlugin preserves VPackage");
			}
		}
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testPositiveCases();
		testNegativeCases();
		Console.log("TyperSymbolsAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperSymbolsAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperSymbolsAssertTest failures");
		Test.ok(passed > 0, "TyperSymbolsAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

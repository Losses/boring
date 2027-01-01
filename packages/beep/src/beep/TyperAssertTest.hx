package beep;

import std.Console;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast;
import beep.TyperSymbols;
import beep.Typer;
import beep.TyperTraits.VTableLayout;
import beep.TyperNumerics;
import beep.TypeVm;
import beep.TypeVmBridge.ComptimeEvalCache;
import std.Test;

/**
 * Pure Boring assertion suite for Typer (WU-10):
 *  - Bidirectional type inference (lambdas, calls, arrays, tuples)
 *  - Generics with duplicate-name & arity checks
 *  - Trait bounds & recursive generic impl satisfaction
 *  - Explicit turbofish ::<> instantiation & arity rejection
 *  - Monotonic function-local IrVar.id assignment
 *  - Structural type equality
 */
@:access(beep.Typer)
class TyperAssertTest {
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

	static function tyNamed(name:String, args:Array<TypeExpr>, file:String):TypeExpr {
		return TyNamed([name], args, sp(file));
	}

	static function tyPath(path:Array<String>, args:Array<TypeExpr>, file:String):TypeExpr {
		return TyNamed(path, args, sp(file));
	}

	static function gp(name:String, bounds:Array<TypeExpr>, defTy:Null<TypeExpr>, file:String):GenericParam {
		return {
			name: name,
			bounds: bounds,
			defaultType: defTy,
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

	static function arg(val:Expr, file:String):NamedOrPosArg {
		return {
			name: null,
			isInout: false,
			value: val,
			span: sp(file)
		};
	}

	static function mkFn(
		name:String,
		vis:Visibility,
		tps:Array<GenericParam>,
		params:Array<Param>,
		ret:Null<TypeExpr>,
		body:Null<FnBody>,
		file:String
	):TopDecl {
		return mkFnWhere(name, vis, tps, [], params, ret, body, file);
	}

	static function mkFnWhere(
		name:String,
		vis:Visibility,
		tps:Array<GenericParam>,
		whereBounds:Array<WhereBound>,
		params:Array<Param>,
		ret:Null<TypeExpr>,
		body:Null<FnBody>,
		file:String
	):TopDecl {
		return DFn({
			vis: vis,
			attrs: [],
			effect: null,
			isFlow: false,
			isExtern: false,
			name: name,
			typeParams: tps,
			params: params,
			retType: ret,
			fromParam: null,
			whereBounds: whereBounds,
			body: body,
			span: sp(file)
		});
	}

	static function wb(name:String, bounds:Array<TypeExpr>, file:String):WhereBound {
		return {
			target: tyNamed(name, [], file),
			bounds: bounds,
			span: sp(file)
		};
	}

	static function mkIface(name:String, vis:Visibility, tps:Array<GenericParam>, file:String):TopDecl {
		return DInterface({
			vis: vis,
			attrs: [],
			isExtern: false,
			name: name,
			typeParams: tps,
			superBounds: [],
			assocTypes: [],
			methods: [],
			span: sp(file)
		});
	}

	static function mkImpl(tps:Array<GenericParam>, iface:TypeExpr, target:TypeExpr, file:String):TopDecl {
		return mkImplWhere(tps, [], iface, target, file);
	}

	static function mkImplWhere(
		tps:Array<GenericParam>,
		whereBounds:Array<WhereBound>,
		iface:TypeExpr,
		target:TypeExpr,
		file:String
	):TopDecl {
		return DImpl({
			attrs: [],
			typeParams: tps,
			iface: iface,
			target: target,
			whereBounds: whereBounds,
			assocBindings: [],
			methods: [],
			span: sp(file)
		});
	}

	static function mkRecord(name:String, vis:Visibility, tps:Array<GenericParam>, fields:Array<FieldDecl>, file:String):TopDecl {
		return DRecord({
			vis: vis,
			attrs: [],
			name: name,
			typeParams: tps,
			fields: fields,
			methods: [],
			span: sp(file)
		});
	}

	static function mkEnum(name:String, vis:Visibility, tps:Array<GenericParam>, file:String):TopDecl {
		return DEnum({
			vis: vis,
			attrs: [],
			isOpen: false,
			name: name,
			typeParams: tps,
			variants: [],
			methods: [],
			span: sp(file)
		});
	}

	static function mkField(name:String, ty:TypeExpr, order:Int, file:String):FieldDecl {
		return {
			vis: VPublic,
			attrs: [],
			name: name,
			ty: ty,
			defaultExpr: null,
			declOrder: order,
			span: sp(file)
		};
	}

	static function mkInput(file:String, pkg:String, modName:String, imports:Array<ImportDecl>, decls:Array<TopDecl>):ModuleInput {
		return {
			file: file,
			packageName: pkg,
			moduleName: modName,
			ast: {
				name: modName.split("."),
				imports: imports,
				decls: decls,
				span: sp(file)
			}
		};
	}

	static function mkMod(name:Array<String>, imports:Array<ImportDecl>, decls:Array<TopDecl>):ModuleInput {
		var modName = name.join(".");
		var pkg = name.length > 0 ? name[0] : "";
		return mkInput(modName + ".beep", pkg, modName, imports, decls);
	}

	static function mkImportSyms(path:Array<String>, syms:Array<String>, file:String):ImportDecl {
		var list:Array<ImportSymbol> = [];
		var i = 0;
		while (i < syms.length) {
			list.push({ name: syms[i], alias: null, span: sp(file) });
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

	static function mkImportAlias(path:Array<String>, alias:String, file:String):ImportDecl {
		return {
			vis: VPrivate,
			path: path,
			symbols: null,
			alias: alias,
			span: sp(file)
		};
	}

	static function expectErrNot(
		inputs:Array<ModuleInput>,
		want:BeepTypeErrorKind,
		forbid:BeepTypeErrorKind,
		label:String
	):Void {
		var symRes = TyperSymbols.build(inputs);
		switch (symRes) {
			case Err(se):
				failures++;
				Console.log("ASSERT FAIL: " + label + " (unexpected symbol error: " + (se.length > 0 ? TyperSymbols.formatError(se[0]) : "unknown") + ")");
			case Ok(syms):
				switch (Typer.typeCheck(syms)) {
					case Ok(_):
						failures++;
						Console.log("ASSERT FAIL: " + label + " (expected " + Typer.errorKindName(want) + ", got Ok)");
					case Err(errs):
						if (hasErr(errs, want) && !hasErr(errs, forbid) && errs.length == 1) {
							passed++;
						} else {
							failures++;
							var summary = errs.length > 0 ? Typer.formatError(errs[0]) : "none";
							Console.log("ASSERT FAIL: " + label + " (expected sole " + Typer.errorKindName(want) + ", not " + Typer.errorKindName(forbid) + ", count=" + errs.length + ", first=" + summary + ")");
						}
				}
		}
	}

	static function hasErr(errs:Array<BeepTypeError>, kind:BeepTypeErrorKind):Bool {
		var want = Typer.errorKindName(kind);
		var i = 0;
		while (i < errs.length) {
			if (Typer.errorKindName(errs[i].kind) == want) return true;
			i = i + 1;
		}
		return false;
	}

	static function expectOk(inputs:Array<ModuleInput>, label:String):Null<TypedProgram> {
		var symRes = TyperSymbols.build(inputs);
		switch (symRes) {
			case Err(se):
				failures++;
				Console.log("ASSERT FAIL: " + label + " (symbol error: " + (se.length > 0 ? TyperSymbols.formatError(se[0]) : "unknown") + ")");
				return null;
			case Ok(syms):
				switch (Typer.typeCheck(syms)) {
					case Ok(prog):
						passed++;
						return prog;
					case Err(errs):
						failures++;
						Console.log("ASSERT FAIL: " + label + " (type error: " + (errs.length > 0 ? Typer.formatError(errs[0]) : "unknown") + ")");
						return null;
				}
		}
	}

	static function expectErr(inputs:Array<ModuleInput>, kind:BeepTypeErrorKind, label:String):Void {
		var symRes = TyperSymbols.build(inputs);
		switch (symRes) {
			case Err(se):
				failures++;
				Console.log("ASSERT FAIL: " + label + " (unexpected symbol error: " + (se.length > 0 ? TyperSymbols.formatError(se[0]) : "unknown") + ")");
			case Ok(syms):
				switch (Typer.typeCheck(syms)) {
					case Ok(_):
						failures++;
						Console.log("ASSERT FAIL: " + label + " (expected " + Typer.errorKindName(kind) + ", got Ok)");
					case Err(errs):
						assertTrue(hasErr(errs, kind), label + " (got " + (errs.length > 0 ? Typer.formatError(errs[0]) : "none") + ")");
				}
		}
	}

	static function testPositiveCases():Void {
		var f = "pos.beep";
		var emptySubst = new HashMap<Int, BeepType>();

		// 1. Structural equality checks
		assertTrue(Typer.typesEqual(BTInt, BTInt, emptySubst), "pos: structural BTInt == BTInt");
		assertTrue(!Typer.typesEqual(BTInt, BTString, emptySubst), "pos: structural BTInt != BTString");
		assertTrue(
			Typer.typesEqual(
				BTNamed("", "Result", [BTInt, BTString]),
				BTNamed("", "Result", [BTInt, BTString]),
				emptySubst
			),
			"pos: structural Result<Int, String> equal"
		);
		assertTrue(
			!Typer.typesEqual(
				BTNamed("", "Result", [BTInt, BTString]),
				BTNamed("", "Result", [BTInt, BTBool]),
				emptySubst
			),
			"pos: structural Result<Int, String> != Result<Int, Bool>"
		);

		// 2. Bidirectional lambda inference, nested generics, turbofish, trait bounds, and monotonic var IDs
		var showIface = mkIface("Show", VPublic, [], f);
		var implShowInt = mkImpl([], tyNamed("Show", [], f), tyNamed("Int", [], f), f);
		var implShowStr = mkImpl([], tyNamed("Show", [], f), tyNamed("String", [], f), f);
		var boxRec = mkRecord("Box", VPublic, [gp("T", [], null, f)], [
			mkField("value", tyNamed("T", [], f), 0, f)
		], f);
		var implShowBox = mkImpl(
			[gp("T", [tyNamed("Show", [], f)], null, f)],
			tyNamed("Show", [], f),
			tyNamed("Box", [tyNamed("T", [], f)], f),
			f
		);
		var defRec = mkRecord("OptPair", VPublic, [
			gp("A", [], null, f),
			gp("B", [], tyNamed("Int", [], f), f)
		], [
			mkField("first", tyNamed("A", [], f), 0, f),
			mkField("second", tyNamed("B", [], f), 1, f)
		], f);

		// fn apply(x: Int, f: fn(Int) -> Int) -> Int
		var applyFn = mkFn("apply", VPublic, [], [
			param("x", tyNamed("Int", [], f), f),
			param("f", TyFn([tyNamed("Int", [], f)], tyNamed("Int", [], f), false, sp(f)), f)
		], tyNamed("Int", [], f), FExpr(
			ECall(EIdent("f", sp(f)), [], [arg(EIdent("x", sp(f)), f)], sp(f))
		), f);

		// fn pair<A, B>(a: A, b: B) -> (A, B)
		var pairFn = mkFn("pair", VPublic, [
			gp("A", [], null, f),
			gp("B", [], null, f)
		], [
			param("a", tyNamed("A", [], f), f),
			param("b", tyNamed("B", [], f), f)
		], TyTuple([tyNamed("A", [], f), tyNamed("B", [], f)], sp(f)), FExpr(
			ETuple([EIdent("a", sp(f)), EIdent("b", sp(f))], sp(f))
		), f);

		// fn render<T: Show>(x: T) -> String
		var renderFn = mkFn("render", VPublic, [
			gp("T", [tyNamed("Show", [], f)], null, f)
		], [
			param("x", tyNamed("T", [], f), f)
		], tyNamed("String", [], f), FExpr(
			EString("ok", false, sp(f))
		), f);

		// fn renderGeneric<U: Show>(u: U) -> String = render(u)
		var renderGenFn = mkFn("renderGeneric", VPublic, [
			gp("U", [tyNamed("Show", [], f)], null, f)
		], [
			param("u", tyNamed("U", [], f), f)
		], tyNamed("String", [], f), FExpr(
			ECall(EIdent("render", sp(f)), [], [arg(EIdent("u", sp(f)), f)], sp(f))
		), f);

		// fn useLambda() -> Int = apply(10, |x| x + 1)
		var useLambdaFn = mkFn("useLambda", VPublic, [], [], tyNamed("Int", [], f), FExpr(
			ECall(EIdent("apply", sp(f)), [], [
				arg(EInt("10", SNone, sp(f)), f),
				arg(EClosure([param("x", null, f)], null, false, FExpr(
					EBinary(OpAdd, EIdent("x", sp(f)), EInt("1", SNone, sp(f)), sp(f))
				), sp(f)), f)
			], sp(f))
		), f);

		// fn useTurbofish() -> (Int, String) = pair::<Int, String>(1, "hi")
		var useTurboFn = mkFn("useTurbofish", VPublic, [], [], TyTuple([tyNamed("Int", [], f), tyNamed("String", [], f)], sp(f)), FExpr(
			ECall(EIdent("pair", sp(f)), [tyNamed("Int", [], f), tyNamed("String", [], f)], [
				arg(EInt("1", SNone, sp(f)), f),
				arg(EString("hi", false, sp(f)), f)
			], sp(f))
		), f);

		// fn useNested() -> ((Int, String), (Bool, Float))
		var useNestedFn = mkFn("useNested", VPublic, [], [], TyTuple([
			TyTuple([tyNamed("Int", [], f), tyNamed("String", [], f)], sp(f)),
			TyTuple([tyNamed("Bool", [], f), tyNamed("Float", [], f)], sp(f))
		], sp(f)), FExpr(
			ECall(EIdent("pair", sp(f)), [], [
				arg(ECall(EIdent("pair", sp(f)), [], [
					arg(EInt("1", SNone, sp(f)), f),
					arg(EString("a", false, sp(f)), f)
				], sp(f)), f),
				arg(ECall(EIdent("pair", sp(f)), [], [
					arg(EBool(true, sp(f)), f),
					arg(EFloat("2.5", SNone, sp(f)), f)
				], sp(f)), f)
			], sp(f))
		), f);

		// fn useBounds(b: Box<Int>, d: OptPair<String>) -> String
		var useBoundsFn = mkFn("useBounds", VPublic, [], [
			param("b", tyNamed("Box", [tyNamed("Int", [], f)], f), f),
			param("d", tyNamed("OptPair", [tyNamed("String", [], f)], f), f)
		], tyNamed("String", [], f), FBlock([
			SLet(PIdent("s1", sp(f)), tyNamed("String", [], f), ECall(EIdent("render", sp(f)), [], [arg(EInt("7", SNone, sp(f)), f)], sp(f)), null, sp(f)),
			SLet(PIdent("s2", sp(f)), tyNamed("String", [], f), ECall(EIdent("render", sp(f)), [], [arg(EIdent("b", sp(f)), f)], sp(f)), null, sp(f)),
			SLet(PIdent("xs", sp(f)), tyNamed("Array", [tyNamed("Float32", [], f)], f), EArray([
				EFloat("1.0", SF32, sp(f)),
				EFloat("2.0", SF32, sp(f))
			], sp(f)), null, sp(f)),
			SExpr(EIdent("s2", sp(f)), sp(f))
		]), f);

		var mod = mkInput(f, "app", "app.main", [], [
			showIface, implShowInt, implShowStr, boxRec, implShowBox, defRec,
			applyFn, pairFn, renderFn, renderGenFn, useLambdaFn, useTurboFn, useNestedFn, useBoundsFn
		]);

		var prog = expectOk([mod], "pos: full bidirectional + generics + turbofish + bounds suite");
		if (prog != null) {
			var tm = prog.modules.get("app.main");
			assertTrue(tm != null, "pos: typed module app.main exists");
			if (tm != null) {
				// Verify monotonic function-local IrVar.id assignment on useBounds
				var tf = tm.fns.get("useBounds");
				assertTrue(tf != null, "pos: typed fn useBounds exists");
				if (tf != null) {
					assertTrue(tf.vars.length == 5, "pos: useBounds has 5 local vars (b, d, s1, s2, xs)");
					var idx = 0;
					var mono = true;
					while (idx < tf.vars.length) {
						if (tf.vars[idx].id != idx) mono = false;
						idx = idx + 1;
					}
					assertTrue(mono, "pos: IrVar.id monotonic 0..4 in useBounds");
				}
				// Verify lambda parameter x inferred as BTInt
				var ul = tm.fns.get("useLambda");
				assertTrue(ul != null && ul.vars.length == 1 && Typer.typesEqual(ul.vars[0].ty, BTInt, emptySubst),
					"pos: bidirectional lambda param x inferred as BTInt");
			}
		}

		// 3. Cross-module generic call via selective import
		var libFile = "lib.beep";
		var callerFile = "caller.beep";
		var libMod = mkInput(libFile, "lib", "lib.util", [], [
			mkFn("id", VPublic, [gp("T", [], null, libFile)], [
				param("v", tyNamed("T", [], libFile), libFile)
			], tyNamed("T", [], libFile), FExpr(EIdent("v", sp(libFile))), libFile)
		]);
		var callerMod = mkInput(callerFile, "caller", "caller.app", [
			mkImportSyms(["lib", "util"], ["id"], callerFile)
		], [
			mkFn("run", VPublic, [], [], tyNamed("String", [], callerFile), FExpr(
				ECall(EIdent("id", sp(callerFile)), [tyNamed("String", [], callerFile)], [
					arg(EString("hello", false, sp(callerFile)), callerFile)
				], sp(callerFile))
			), callerFile)
		]);
		expectOk([libMod, callerMod], "pos: cross-module generic turbofish call");

		// 4. WU-10 QC fixes: whereBounds on fn & impl, defaultType turbofish, BTRecord field order, BTNever branch join
		var qcFile = "qc_pos.beep";
		var showIface2 = mkIface("Show", VPublic, [], qcFile);
		var implShowInt2 = mkImpl([], tyNamed("Show", [], qcFile), tyNamed("Int", [], qcFile), qcFile);
		var boxRec2 = mkRecord("Box", VPublic, [gp("T", [], null, qcFile)], [
			mkField("value", tyNamed("T", [], qcFile), 0, qcFile)
		], qcFile);
		var implShowBoxWhere = mkImplWhere(
			[gp("T", [], null, qcFile)],
			[wb("T", [tyNamed("Show", [], qcFile)], qcFile)],
			tyNamed("Show", [], qcFile),
			tyNamed("Box", [tyNamed("T", [], qcFile)], qcFile),
			qcFile
		);
		var renderWhereFn = mkFnWhere(
			"renderWhere",
			VPublic,
			[gp("T", [], null, qcFile)],
			[wb("T", [tyNamed("Show", [], qcFile)], qcFile)],
			[param("x", tyNamed("T", [], qcFile), qcFile)],
			tyNamed("String", [], qcFile),
			FExpr(EString("ok", false, sp(qcFile))),
			qcFile
		);
		var defPairFn = mkFn("defPair", VPublic, [
			gp("A", [], null, qcFile),
			gp("B", [], tyNamed("String", [], qcFile), qcFile)
		], [
			param("a", tyNamed("A", [], qcFile), qcFile),
			param("b", tyNamed("B", [], qcFile), qcFile)
		], TyTuple([tyNamed("A", [], qcFile), tyNamed("B", [], qcFile)], sp(qcFile)), FExpr(
			ETuple([EIdent("a", sp(qcFile)), EIdent("b", sp(qcFile))], sp(qcFile))
		), qcFile);
		var useQcPos = mkFn("useQcPos", VPublic, [], [
			param("b", tyNamed("Box", [tyNamed("Int", [], qcFile)], qcFile), qcFile)
		], tyNamed("String", [], qcFile), FBlock([
			SLet(PIdent("s1", sp(qcFile)), tyNamed("String", [], qcFile),
				ECall(EIdent("renderWhere", sp(qcFile)), [], [arg(EInt("1", SNone, sp(qcFile)), qcFile)], sp(qcFile)), null, sp(qcFile)),
			SLet(PIdent("s2", sp(qcFile)), tyNamed("String", [], qcFile),
				ECall(EIdent("renderWhere", sp(qcFile)), [], [arg(EIdent("b", sp(qcFile)), qcFile)], sp(qcFile)), null, sp(qcFile)),
			// Turbofish omitting trailing generic parameter with defaultType = String
			SLet(PIdent("p", sp(qcFile)), TyTuple([tyNamed("Int", [], qcFile), tyNamed("String", [], qcFile)], sp(qcFile)),
				ECall(EIdent("defPair", sp(qcFile)), [tyNamed("Int", [], qcFile)], [
					arg(EInt("42", SNone, sp(qcFile)), qcFile),
					arg(EString("hi", false, sp(qcFile)), qcFile)
				], sp(qcFile)), null, sp(qcFile)),
			// EIf with returning then-branch and String else-branch yields String
			SLet(PIdent("s3", sp(qcFile)), tyNamed("String", [], qcFile),
				EIf(EBool(true, sp(qcFile)), [SReturn(EString("early", false, sp(qcFile)), sp(qcFile))],
					EString("late", false, sp(qcFile)), sp(qcFile)), null, sp(qcFile)),
			// EMatch where all arms return yields BTNever (compatible with Int)
			SLet(PIdent("n", sp(qcFile)), tyNamed("Int", [], qcFile),
				EMatch(EInt("1", SNone, sp(qcFile)), [
					{ pattern: PWildcard(sp(qcFile)), guard: null, body: EReturn(EString("done", false, sp(qcFile)), sp(qcFile)), span: sp(qcFile) }
				], sp(qcFile)), null, sp(qcFile)),
			SExpr(EIdent("s3", sp(qcFile)), sp(qcFile))
		]), qcFile);
		expectOk([mkInput(qcFile, "qc", "qc.pos", [], [
			showIface2, implShowInt2, boxRec2, implShowBoxWhere, renderWhereFn, defPairFn, useQcPos
		])], "pos: whereBounds (fn+impl), turbofish defaultType, BTNever EIf/EMatch");

		// 5. BTRecord field-order-independent structural equality
		var recA = BTRecord([
			{ name: "b", ty: BTInt, declOrder: 0 },
			{ name: "a", ty: BTString, declOrder: 1 }
		]);
		var recB = BTRecord([
			{ name: "a", ty: BTString, declOrder: 0 },
			{ name: "b", ty: BTInt, declOrder: 1 }
		]);
		assertTrue(Typer.typesEqual(recA, recB, emptySubst), "pos: BTRecord structural equality ignores field order");

		var recAssignFn = mkFn("recOrder", VPublic, [], [], tyNamed("Unit", [], qcFile), FBlock([
			SLet(PIdent("r1", sp(qcFile)), null, ERecordInit(null, [
				{ name: "b", value: EInt("1", SNone, sp(qcFile)), span: sp(qcFile) },
				{ name: "a", value: EString("x", false, sp(qcFile)), span: sp(qcFile) }
			], sp(qcFile)), null, sp(qcFile)),
			SLet(PIdent("r2", sp(qcFile)), null, ERecordInit(null, [
				{ name: "a", value: EString("y", false, sp(qcFile)), span: sp(qcFile) },
				{ name: "b", value: EInt("2", SNone, sp(qcFile)), span: sp(qcFile) }
			], sp(qcFile)), null, sp(qcFile)),
			SLet(PIdent("same", sp(qcFile)), null, EIf(EBool(true, sp(qcFile)), [SExpr(EIdent("r1", sp(qcFile)), sp(qcFile))], EIdent("r2", sp(qcFile)), sp(qcFile)), null, sp(qcFile))
		]), qcFile);
		expectOk([mkInput(qcFile, "qc", "qc.rec", [], [recAssignFn])], "pos: BTRecord EIf branch join ignores field order");

		// 6. P2-5: resolve path compression
		var chainSubst = new HashMap<Int, BeepType>();
		chainSubst.set(0, BTVar(1));
		chainSubst.set(1, BTVar(2));
		chainSubst.set(2, BTInt);
		var resolvedRoot = Typer.resolve(BTVar(0), chainSubst);
		var compressed = chainSubst.get(0);
		assertTrue(
			Typer.typesEqual(resolvedRoot, BTInt, chainSubst)
				&& compressed != null
				&& switch (compressed) { case BTInt: true; default: false; },
			"pos: resolve compresses BTVar chain directly to root"
		);

		// 7. P2-6: generic DTypeAlias expansion
		var aliasPairDecl = DTypeAlias({
			vis: VPublic,
			attrs: [],
			name: "Pair",
			typeParams: [gp("T", [], null, qcFile)],
			target: TyTuple([tyNamed("T", [], qcFile), tyNamed("T", [], qcFile)], sp(qcFile)),
			span: sp(qcFile)
		});
		var aliasIntPairDecl = DTypeAlias({
			vis: VPublic,
			attrs: [],
			name: "IntPair",
			typeParams: [],
			target: tyNamed("Pair", [tyNamed("Int", [], qcFile)], qcFile),
			span: sp(qcFile)
		});
		var useAliasFn = mkFn("useAlias", VPublic, [], [
			param("p", tyNamed("IntPair", [], qcFile), qcFile)
		], TyTuple([tyNamed("Int", [], qcFile), tyNamed("Int", [], qcFile)], sp(qcFile)), FExpr(
			EIdent("p", sp(qcFile))
		), qcFile);
		expectOk([mkInput(qcFile, "qc", "qc.alias", [], [aliasPairDecl, aliasIntPairDecl, useAliasFn])],
			"pos: generic chained DTypeAlias expands to (Int, Int)");
	}

	static function testNegativeCases():Void {
		var f = "neg.beep";

		// 1. Ambiguous unconstrained type variable
		var mkUnbound = mkFn("mkUnbound", VPublic, [gp("T", [], null, f)], [], tyNamed("Int", [], f), FExpr(EInt("0", SNone, sp(f))), f);
		var callUnbound = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FExpr(
			ECall(EIdent("mkUnbound", sp(f)), [], [], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [mkUnbound, callUnbound])], TEUnresolvedTypeVar,
			"neg: ambiguous unconstrained type variable");

		// 2. Wrong turbofish arity (too few)
		var pairFn = mkFn("pair", VPublic, [gp("A", [], null, f), gp("B", [], null, f)], [
			param("a", tyNamed("A", [], f), f),
			param("b", tyNamed("B", [], f), f)
		], TyTuple([tyNamed("A", [], f), tyNamed("B", [], f)], sp(f)), FExpr(
			ETuple([EIdent("a", sp(f)), EIdent("b", sp(f))], sp(f))
		), f);
		var badTurbo1 = mkFn("bad", VPublic, [], [], TyTuple([tyNamed("Int", [], f), tyNamed("String", [], f)], sp(f)), FExpr(
			ECall(EIdent("pair", sp(f)), [tyNamed("Int", [], f)], [
				arg(EInt("1", SNone, sp(f)), f),
				arg(EString("hi", false, sp(f)), f)
			], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [pairFn, badTurbo1])], TETurbofishArityMismatch,
			"neg: turbofish too few type args");

		// 3. Wrong turbofish arity (too many)
		var badTurbo2 = mkFn("bad", VPublic, [], [], TyTuple([tyNamed("Int", [], f), tyNamed("String", [], f)], sp(f)), FExpr(
			ECall(EIdent("pair", sp(f)), [tyNamed("Int", [], f), tyNamed("String", [], f), tyNamed("Bool", [], f)], [
				arg(EInt("1", SNone, sp(f)), f),
				arg(EString("hi", false, sp(f)), f)
			], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [pairFn, badTurbo2])], TETurbofishArityMismatch,
			"neg: turbofish too many type args");

		// 4. Unsatisfied generic trait bound
		var showIface = mkIface("Show", VPublic, [], f);
		var implShowInt = mkImpl([], tyNamed("Show", [], f), tyNamed("Int", [], f), f);
		var renderFn = mkFn("render", VPublic, [gp("T", [tyNamed("Show", [], f)], null, f)], [
			param("x", tyNamed("T", [], f), f)
		], tyNamed("String", [], f), FExpr(EString("ok", false, sp(f))), f);
		var badBound = mkFn("bad", VPublic, [], [], tyNamed("String", [], f), FExpr(
			ECall(EIdent("render", sp(f)), [], [arg(EBool(true, sp(f)), f)], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [showIface, implShowInt, renderFn, badBound])], TEUnsatisfiedBound,
			"neg: unsatisfied generic trait bound on Bool");

		// 5. Unsatisfied recursive generic impl bound: Box<Bool> when only impl Show for Int exists
		var boxRec = mkRecord("Box", VPublic, [gp("T", [], null, f)], [
			mkField("value", tyNamed("T", [], f), 0, f)
		], f);
		var implShowBox = mkImpl(
			[gp("T", [tyNamed("Show", [], f)], null, f)],
			tyNamed("Show", [], f),
			tyNamed("Box", [tyNamed("T", [], f)], f),
			f
		);
		var badRecBound = mkFn("bad", VPublic, [], [
			param("b", tyNamed("Box", [tyNamed("Bool", [], f)], f), f)
		], tyNamed("String", [], f), FExpr(
			ECall(EIdent("render", sp(f)), [], [arg(EIdent("b", sp(f)), f)], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [showIface, implShowInt, boxRec, implShowBox, renderFn, badRecBound])], TEUnsatisfiedBound,
			"neg: unsatisfied recursive generic bound on Box<Bool>");

		// 6. Duplicate generic parameter name on fn
		var dupFn = mkFn("dup", VPublic, [gp("T", [], null, f), gp("T", [], null, f)], [], tyNamed("Unit", [], f), FExpr(EUnit(sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [dupFn])], TEDuplicateTypeParam,
			"neg: duplicate generic param name on fn");

		// 7. Duplicate generic parameter name on record
		var dupRec = mkRecord("Dup", VPublic, [gp("A", [], null, f), gp("A", [], null, f)], [], f);
		expectErr([mkInput(f, "p", "p.m", [], [dupRec])], TEDuplicateTypeParam,
			"neg: duplicate generic param name on record");

		// 8. Duplicate generic parameter name on enum
		var dupEnum = mkEnum("DupE", VPublic, [gp("K", [], null, f), gp("K", [], null, f)], f);
		expectErr([mkInput(f, "p", "p.m", [], [dupEnum])], TEDuplicateTypeParam,
			"neg: duplicate generic param name on enum");

		// 9. Mismatched generic arity on builtin & user type
		var badArity1 = mkFn("bad", VPublic, [], [
			param("xs", tyNamed("Array", [tyNamed("Int", [], f), tyNamed("String", [], f)], f), f)
		], tyNamed("Unit", [], f), FExpr(EUnit(sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [badArity1])], TEGenericArityMismatch,
			"neg: Array<Int, String> arity mismatch");

		var badArity2 = mkFn("bad", VPublic, [], [
			param("b", tyNamed("Box", [], f), f)
		], tyNamed("Unit", [], f), FExpr(EUnit(sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [boxRec, badArity2])], TEGenericArityMismatch,
			"neg: Box missing type argument");

		// 10. Primitive with generic args
		var badPrim = mkFn("bad", VPublic, [], [
			param("x", tyNamed("Int", [tyNamed("String", [], f)], f), f)
		], tyNamed("Unit", [], f), FExpr(EUnit(sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [badPrim])], TEGenericArityMismatch,
			"neg: Int<String> primitive type arg rejected");

		// 11. Bidirectional lambda return type mismatch
		var applyFn = mkFn("apply", VPublic, [], [
			param("x", tyNamed("Int", [], f), f),
			param("f", TyFn([tyNamed("Int", [], f)], tyNamed("Int", [], f), false, sp(f)), f)
		], tyNamed("Int", [], f), FExpr(
			ECall(EIdent("f", sp(f)), [], [arg(EIdent("x", sp(f)), f)], sp(f))
		), f);
		var badLamRet = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FExpr(
			ECall(EIdent("apply", sp(f)), [], [
				arg(EInt("10", SNone, sp(f)), f),
				arg(EClosure([param("x", null, f)], null, false, FExpr(
					EBinary(OpEq, EIdent("x", sp(f)), EInt("1", SNone, sp(f)), sp(f))
				), sp(f)), f)
			], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [applyFn, badLamRet])], TETypeMismatch,
			"neg: bidirectional lambda return mismatch");

		// 12. Lambda parameter arity mismatch
		var badLamArity = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FExpr(
			ECall(EIdent("apply", sp(f)), [], [
				arg(EInt("10", SNone, sp(f)), f),
				arg(EClosure([param("x", null, f), param("y", null, f)], null, false, FExpr(
					EIdent("x", sp(f))
				), sp(f)), f)
			], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [applyFn, badLamArity])], TEArgArityMismatch,
			"neg: closure param arity mismatch");

		// 13. Call argument arity mismatch
		var badCallArity = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FExpr(
			ECall(EIdent("apply", sp(f)), [], [arg(EInt("10", SNone, sp(f)), f)], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [applyFn, badCallArity])], TEArgArityMismatch,
			"neg: call arg arity mismatch");

		// 14. Return type mismatch
		var badRet = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FExpr(EString("nope", false, sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [badRet])], TETypeMismatch,
			"neg: return type mismatch");

		// 15. Unknown identifier
		var badIdent = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FExpr(EIdent("doesNotExist", sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [badIdent])], TEUnknownIdentifier,
			"neg: unknown identifier");

		// 16. Calling non-callable value
		var badCall = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FBlock([
			SLet(PIdent("x", sp(f)), tyNamed("Int", [], f), EInt("1", SNone, sp(f)), null, sp(f)),
			SExpr(ECall(EIdent("x", sp(f)), [], [], sp(f)), sp(f))
		]), f);
		expectErr([mkInput(f, "p", "p.m", [], [badCall])], TENotCallable,
			"neg: calling non-callable Int value");

		// 17. Turbofish on non-generic function
		var plainFn = mkFn("plain", VPublic, [], [], tyNamed("Int", [], f), FExpr(EInt("1", SNone, sp(f))), f);
		var badPlainTurbo = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FExpr(
			ECall(EIdent("plain", sp(f)), [tyNamed("Int", [], f)], [], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [plainFn, badPlainTurbo])], TETurbofishArityMismatch,
			"neg: turbofish on non-generic function");

		// 18. fn whereBounds unsatisfied (Bool does not implement Show)
		var renderWhere = mkFnWhere(
			"renderWhere",
			VPublic,
			[gp("T", [], null, f)],
			[wb("T", [tyNamed("Show", [], f)], f)],
			[param("x", tyNamed("T", [], f), f)],
			tyNamed("String", [], f),
			FExpr(EString("ok", false, sp(f))),
			f
		);
		var badFnWhere = mkFn("bad", VPublic, [], [], tyNamed("String", [], f), FExpr(
			ECall(EIdent("renderWhere", sp(f)), [], [arg(EBool(true, sp(f)), f)], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [showIface, implShowInt, renderWhere, badFnWhere])], TEUnsatisfiedBound,
			"neg: fn whereBounds unsatisfied on Bool");

		// 19. impl whereBounds unsatisfied (Box<Bool> when impl<T> Show for Box<T> where T: Show)
		var implShowBoxWhere = mkImplWhere(
			[gp("T", [], null, f)],
			[wb("T", [tyNamed("Show", [], f)], f)],
			tyNamed("Show", [], f),
			tyNamed("Box", [tyNamed("T", [], f)], f),
			f
		);
		var badImplWhere = mkFn("bad", VPublic, [], [
			param("b", tyNamed("Box", [tyNamed("Bool", [], f)], f), f)
		], tyNamed("String", [], f), FExpr(
			ECall(EIdent("renderWhere", sp(f)), [], [arg(EIdent("b", sp(f)), f)], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [showIface, implShowInt, boxRec, implShowBoxWhere, renderWhere, badImplWhere])], TEUnsatisfiedBound,
			"neg: impl whereBounds unsatisfied on Box<Bool>");

		// 20. Unknown type parameter in where clause
		var badWhereTp = mkFnWhere(
			"badWhereTp",
			VPublic,
			[gp("T", [], null, f)],
			[wb("U", [tyNamed("Show", [], f)], f)],
			[param("x", tyNamed("T", [], f), f)],
			tyNamed("String", [], f),
			FExpr(EString("ok", false, sp(f))),
			f
		);
		expectErr([mkInput(f, "p", "p.m", [], [showIface, badWhereTp])], TEUnknownType,
			"neg: unknown generic param in where clause");

		// 21. Cross-module call to private fn / package fn via module alias reports TEPrivateAccess only
		var secretFile = "secret.beep";
		var useSecretFile = "use_secret.beep";
		var secretMod = mkInput(secretFile, "pkg_a", "pkg_a.secret", [], [
			mkFn("privFn", VPrivate, [], [], tyNamed("Int", [], secretFile), FExpr(EInt("1", SNone, sp(secretFile))), secretFile),
			mkFn("pkgFn", VPackage, [], [], tyNamed("Int", [], secretFile), FExpr(EInt("2", SNone, sp(secretFile))), secretFile)
		]);
		var callPrivMod = mkInput(useSecretFile, "pkg_b", "pkg_b.app", [
			mkImportAlias(["pkg_a", "secret"], "s", useSecretFile)
		], [
			mkFn("run", VPublic, [], [], tyNamed("Int", [], useSecretFile), FExpr(
				ECall(EField(EIdent("s", sp(useSecretFile)), "privFn", sp(useSecretFile)), [], [], sp(useSecretFile))
			), useSecretFile)
		]);
		expectErrNot([secretMod, callPrivMod], TEPrivateAccess, TEUnknownIdentifier,
			"neg: cross-module alias call to private fn reports sole TEPrivateAccess");
		var callPkgMod = mkInput(useSecretFile, "pkg_b", "pkg_b.app", [
			mkImportAlias(["pkg_a", "secret"], "s", useSecretFile)
		], [
			mkFn("run", VPublic, [], [], tyNamed("Int", [], useSecretFile), FExpr(
				ECall(EField(EIdent("s", sp(useSecretFile)), "pkgFn", sp(useSecretFile)), [], [], sp(useSecretFile))
			), useSecretFile)
		]);
		expectErrNot([secretMod, callPkgMod], TEPrivateAccess, TEUnknownIdentifier,
			"neg: cross-module alias call to package fn reports sole TEPrivateAccess");

		// 22. EIf with returning then-branch and String else-branch assigned to Int fails
		var badIfNever = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FBlock([
			SLet(PIdent("v", sp(f)), tyNamed("Int", [], f),
				EIf(EBool(true, sp(f)), [SReturn(EInt("0", SNone, sp(f)), sp(f))],
					EString("nope", false, sp(f)), sp(f)), null, sp(f)),
			SExpr(EIdent("v", sp(f)), sp(f))
		]), f);
		expectErr([mkInput(f, "p", "p.m", [], [badIfNever])], TETypeMismatch,
			"neg: EIf then=return else=String assigned to Int");

		// 23. EMatch with leading return arm still checks subsequent Int vs String arms
		var badMatchNever = mkFn("bad", VPublic, [], [], tyNamed("Int", [], f), FExpr(
			EMatch(EInt("1", SNone, sp(f)), [
				{ pattern: PLit(EInt("0", SNone, sp(f)), sp(f)), guard: null, body: EReturn(EInt("0", SNone, sp(f)), sp(f)), span: sp(f) },
				{ pattern: PLit(EInt("1", SNone, sp(f)), sp(f)), guard: null, body: EInt("2", SNone, sp(f)), span: sp(f) },
				{ pattern: PWildcard(sp(f)), guard: null, body: EString("mismatch", false, sp(f)), span: sp(f) }
			], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [badMatchNever])], TETypeMismatch,
			"neg: EMatch leading return arm still checks Int vs String");

		// 24. TEInfiniteType (occurs check: fn(x) { x(x) })
		var selfApply = mkFn("bad", VPublic, [], [], tyNamed("Unit", [], f), FBlock([
			SLet(PIdent("f", sp(f)), null, EClosure([param("x", null, f)], null, false, FExpr(
				ECall(EIdent("x", sp(f)), [], [arg(EIdent("x", sp(f)), f)], sp(f))
			), sp(f)), null, sp(f))
		]), f);
		expectErr([mkInput(f, "p", "p.m", [], [selfApply])], TEInfiniteType,
			"neg: occurs check reports TEInfiniteType on x(x)");

		// 25. Turbofish omitting non-default generic param still fails
		var mixedDefFn = mkFn("mixed", VPublic, [
			gp("A", [], null, f),
			gp("B", [], null, f),
			gp("C", [], tyNamed("String", [], f), f)
		], [
			param("a", tyNamed("A", [], f), f),
			param("b", tyNamed("B", [], f), f),
			param("c", tyNamed("C", [], f), f)
		], tyNamed("String", [], f), FExpr(EString("ok", false, sp(f))), f);
		var badMixedTurbo = mkFn("bad", VPublic, [], [], tyNamed("String", [], f), FExpr(
			ECall(EIdent("mixed", sp(f)), [tyNamed("Int", [], f)], [
				arg(EInt("1", SNone, sp(f)), f),
				arg(EBool(true, sp(f)), f),
				arg(EString("s", false, sp(f)), f)
			], sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [mixedDefFn, badMixedTurbo])], TETurbofishArityMismatch,
			"neg: turbofish omitting non-default generic param fails");

		// 26. Unannotated fn parameter with unresolved BTVar caught at fn exit
		var unannParamFn = mkFn("bad", VPublic, [], [param("x", null, f)], tyNamed("Unit", [], f), FExpr(EUnit(sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [unannParamFn])], TEUnresolvedTypeVar,
			"neg: unannotated fn param unresolved type var caught");

		// 27. Cyclic DTypeAlias rejected (self-cycle & mutual cycle)
		var selfCycleAlias = DTypeAlias({
			vis: VPublic,
			attrs: [],
			name: "Loop",
			typeParams: [],
			target: tyNamed("Loop", [], f),
			span: sp(f)
		});
		var useSelfCycle = mkFn("bad", VPublic, [], [
			param("x", tyNamed("Loop", [], f), f)
		], tyNamed("Unit", [], f), FExpr(EUnit(sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [selfCycleAlias, useSelfCycle])], TEInfiniteType,
			"neg: self-cyclic DTypeAlias rejected with TEInfiniteType");

		var mutA = DTypeAlias({
			vis: VPublic,
			attrs: [],
			name: "MutA",
			typeParams: [],
			target: tyNamed("MutB", [], f),
			span: sp(f)
		});
		var mutB = DTypeAlias({
			vis: VPublic,
			attrs: [],
			name: "MutB",
			typeParams: [],
			target: tyNamed("MutA", [], f),
			span: sp(f)
		});
		var useMutCycle = mkFn("bad", VPublic, [], [
			param("x", tyNamed("MutA", [], f), f)
		], tyNamed("Unit", [], f), FExpr(EUnit(sp(f))), f);
		expectErr([mkInput(f, "p", "p.m", [], [mutA, mutB, useMutCycle])], TEInfiniteType,
			"neg: mutually cyclic DTypeAlias rejected with TEInfiniteType");

		// 28. BTRecord with matching field names but mismatched field type reports exactly 1 TETypeMismatch
		var badRecFn = mkFn("bad", VPublic, [], [
			param("b", TyRecord([mkField("x", tyNamed("String", [], f), 0, f)], sp(f)), f)
		], TyRecord([mkField("x", tyNamed("Int", [], f), 0, f)], sp(f)), FExpr(
			EIdent("b", sp(f))
		), f);
		expectErrNot([mkInput(f, "p", "p.m", [], [badRecFn])], TETypeMismatch, TEUnknownType,
			"neg: BTRecord field type mismatch reports sole TETypeMismatch");

		// 29. Missing function via module alias reports TEUnknownIdentifier (not TEPrivateAccess)
		var callMissingMod = mkInput(useSecretFile, "pkg_b", "pkg_b.app", [
			mkImportAlias(["pkg_a", "secret"], "s", useSecretFile)
		], [
			mkFn("run", VPublic, [], [], tyNamed("Int", [], useSecretFile), FExpr(
				ECall(EField(EIdent("s", sp(useSecretFile)), "nonExistent", sp(useSecretFile)), [], [], sp(useSecretFile))
			), useSecretFile)
		]);
		expectErrNot([secretMod, callMissingMod], TEUnknownIdentifier, TEPrivateAccess,
			"neg: cross-module alias call to missing fn reports sole TEUnknownIdentifier");

		// 30. Missing type via module alias reports TEUnknownType (not TEPrivateAccess)
		var missingTypeMod = mkInput(useSecretFile, "pkg_b", "pkg_b.app", [
			mkImportAlias(["pkg_a", "secret"], "s", useSecretFile)
		], [
			mkFn("run", VPublic, [], [], TyNamed(["s", "NoSuchType"], [], sp(useSecretFile)), FExpr(
				EUnit(sp(useSecretFile))
			), useSecretFile)
		]);
		expectErrNot([secretMod, missingTypeMod], TEUnknownType, TEPrivateAccess,
			"neg: cross-module alias ref to missing type reports sole TEUnknownType");

		// 31. Unreferenced cyclic DTypeAlias (self-cycle & mutual cycle) rejected with TEInfiniteType
		expectErr([mkInput(f, "p", "p.m", [], [selfCycleAlias])], TEInfiniteType,
			"neg: unreferenced self-cyclic DTypeAlias rejected with TEInfiniteType");
		expectErr([mkInput(f, "p", "p.m", [], [mutA, mutB])], TEInfiniteType,
			"neg: unreferenced mutually cyclic DTypeAlias rejected with TEInfiniteType");

		// 32. bare generic (0 type args) must fail arity check and must NOT unify with applied generic
		var bareArrFn = mkFn("bad_arr", VPublic, [], [
			param("a", tyNamed("Array", [], f), f)
		], tyNamed("Array", [tyNamed("Int", [], f)], f), FExpr(
			EIdent("a", sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [bareArrFn])], TEGenericArityMismatch,
			"neg bare generic: bare Array reports TEGenericArityMismatch");

		var bareResFn = mkFn("bad_res", VPublic, [], [
			param("r", tyNamed("Result", [], f), f)
		], tyNamed("Result", [tyNamed("Int", [], f), tyNamed("String", [], f)], f), FExpr(
			EIdent("r", sp(f))
		), f);
		expectErr([mkInput(f, "p", "p.m", [], [bareResFn])], TEGenericArityMismatch,
			"neg bare generic: bare Result reports TEGenericArityMismatch");

		switch (TyperSymbols.build([mkInput(f, "p", "p.m", [], [])])) {
			case Ok(syms):
				var dummyMod = syms.modules.get(syms.moduleOrder[0]);
				if (dummyMod != null) {
					var program:TypedProgram = {
						modules: new HashMap<String, TypedModule>(),
						moduleOrder: syms.moduleOrder.copy(),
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
					var uCtx:TypeCtx = {
						symbols: syms,
						program: program,
						currentModule: dummyMod,
						subst: new HashMap<Int, BeepType>(),
						nextVarId: 0,
						nextTypeParamId: 1,
						pendingVars: [],
						pendingBounds: [],
						pendingArithChecks: [],
						pendingDynChecks: [],
						pendingPropagationChecks: [],
						typeParamBounds: new HashMap<Int, Array<TraitBound>>(),
						allFieldBounds: new HashMap<Int, Array<TraitBound>>(),
						inferredVarBounds: new HashMap<Int, Array<TraitBound>>(),
						activeTypeParams: new HashMap<String, GenericParamInfo>(),
						activeTypeParamNames: [],
						scopes: [],
						fnVars: [],
						fnNextLocalId: 0,
						currentRetType: BTUnit,
						deferAliasExpansion: false,
						varOrigins: new HashMap<Int, RecordOrigin>(),
						lastExprOrigin: null,
						comptimeCache: new ComptimeEvalCache(TypeVm.defaultConfig()),
						vmCtx: null,
						vmRegisteredModules: new HashMap<String, ModuleDecl>(),
						errors: []
					};
					var bareArr = BTNamed("std", "Array", []);
					var arrInt = BTNamed("std", "Array", [BTInt]);
					var bareRes = BTNamed("std", "Result", []);
					var resIntStr = BTNamed("std", "Result", [BTInt, BTString]);
					assertTrue(!Typer.unify(uCtx, bareArr, arrInt, sp(f)),
						"neg bare generic: Typer.unify(Array, Array<Int>) returns false");
					assertTrue(!Typer.unify(uCtx, arrInt, bareArr, sp(f)),
						"neg bare generic: Typer.unify(Array<Int>, Array) returns false");
					assertTrue(!Typer.unify(uCtx, bareRes, resIntStr, sp(f)),
						"neg bare generic: Typer.unify(Result, Result<Int, String>) returns false");
					assertTrue(!Typer.unify(uCtx, resIntStr, bareRes, sp(f)),
						"neg bare generic: Typer.unify(Result<Int, String>, Result) returns false");
				} else {
					assertTrue(false, "neg bare generic: dummy module missing for direct Typer.unify test");
				}
			case Err(_):
				assertTrue(false, "neg bare generic: TyperSymbols.build failed for direct Typer.unify test");
		}
	}

	static function testAliasExpansion():Void {
		var f = "alias_expansion.beep";
		var s = sp(f);
		var mA = mkMod(["modA"], [], [
			DTypeAlias({ attrs: [], vis: VPublic, name: "AliasInt", typeParams: [], target: TyNamed(["Int"], [], s), span: s }),
			DTypeAlias({ attrs: [], vis: VPublic, name: "AliasChain", typeParams: [], target: TyNamed(["AliasInt"], [], s), span: s }),
			DTypeAlias({ attrs: [], vis: VPublic, name: "AliasFn", typeParams: [], target: TyFn([TyNamed(["Int"], [], s)], TyNamed(["String"], [], s), false, s), span: s }),
			DTypeAlias({ attrs: [], vis: VPublic, name: "Wrap", typeParams: [{ name: "T", bounds: [], defaultType: null, span: s }], target: TyNamed(["Array"], [TyNamed(["T"], [], s)], s), span: s }),
			DTypeAlias({ attrs: [], vis: VPublic, name: "SharedName", typeParams: [], target: TyNamed(["modB", "SharedName"], [], s), span: s }),
			DTypeAlias({ attrs: [], vis: VPublic, name: "CycA", typeParams: [], target: TyNamed(["CycB"], [], s), span: s }),
			DTypeAlias({ attrs: [], vis: VPublic, name: "CycB", typeParams: [], target: TyNamed(["CycA"], [], s), span: s })
		]);
		var mB = mkMod(["modB"], [], [
			DTypeAlias({ attrs: [], vis: VPublic, name: "SharedName", typeParams: [], target: TyNamed(["Bool"], [], s), span: s })
		]);
		switch (TyperSymbols.build([mA, mB])) {
			case Ok(syms):
				var dmA = syms.modules.get("modA");
				var dmB = syms.modules.get("modB");
				if (dmA != null && dmB != null) {
					var tmA:TypedModule = {
						moduleName: "modA",
						fns: new HashMap<String, TypedFn>(),
						fnOrder: [],
						fnSchemes: new HashMap<String, FnScheme>(),
						typeSchemes: new HashMap<String, TypeDeclScheme>(),
						typeOrder: [],
						constTypes: new HashMap<String, BeepType>()
					};
					var tmB:TypedModule = {
						moduleName: "modB",
						fns: new HashMap<String, TypedFn>(),
						fnOrder: [],
						fnSchemes: new HashMap<String, FnScheme>(),
						typeSchemes: new HashMap<String, TypeDeclScheme>(),
						typeOrder: [],
						constTypes: new HashMap<String, BeepType>()
					};
					var mkAlias = function(modName:String, name:String, tps:Array<GenericParamInfo>, target:BeepType):TypeDeclScheme {
						return {
							moduleName: modName,
							name: name,
							typeParams: tps,
							isRecord: false,
							isEnum: false,
							isInterface: false,
							isAlias: true,
							isHostClass: false,
							hasCustomImpl: false,
							aliasTarget: target,
							fields: [],
							fieldVis: [],
							variants: [],
							ifaceMethods: [],
							span: s
						};
					};
					tmA.typeSchemes.set("AliasInt", mkAlias("modA", "AliasInt", [], BTInt));
					tmA.typeSchemes.set("AliasChain", mkAlias("modA", "AliasChain", [], BTNamed("modA", "AliasInt", [])));
					tmA.typeSchemes.set("AliasFn", mkAlias("modA", "AliasFn", [], BTFn([BTInt], BTString, false)));
					tmA.typeSchemes.set("Wrap", mkAlias("modA", "Wrap", [{ id: 901, name: "T", bounds: [], defaultType: null, span: s }], BTNamed("std", "Array", [BTTypeParam(901, "T")])));
					tmA.typeSchemes.set("SharedName", mkAlias("modA", "SharedName", [], BTNamed("modB", "SharedName", [])));
					tmA.typeSchemes.set("CycA", mkAlias("modA", "CycA", [], BTNamed("modA", "CycB", [])));
					tmA.typeSchemes.set("CycB", mkAlias("modA", "CycB", [], BTNamed("modA", "CycA", [])));
					tmB.typeSchemes.set("SharedName", mkAlias("modB", "SharedName", [], BTBool));
					var modsMap = new HashMap<String, TypedModule>();
					modsMap.set("modA", tmA);
					modsMap.set("modB", tmB);
					var prog12:TypedProgram = {
						modules: modsMap,
						moduleOrder: ["modA", "modB"],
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
					var uCtx:TypeCtx = {
						symbols: syms,
						program: prog12,
						currentModule: dmA,
						subst: new HashMap<Int, BeepType>(),
						nextVarId: 1,
						nextTypeParamId: 1,
						pendingVars: [],
						pendingBounds: [],
						pendingArithChecks: [],
						pendingDynChecks: [],
						pendingPropagationChecks: [],
						typeParamBounds: new HashMap<Int, Array<TraitBound>>(),
						allFieldBounds: new HashMap<Int, Array<TraitBound>>(),
						inferredVarBounds: new HashMap<Int, Array<TraitBound>>(),
						activeTypeParams: new HashMap<String, GenericParamInfo>(),
						activeTypeParamNames: [],
						scopes: [],
						fnVars: [],
						fnNextLocalId: 0,
						currentRetType: BTUnit,
						deferAliasExpansion: true,
						varOrigins: new HashMap<Int, RecordOrigin>(),
						lastExprOrigin: null,
						comptimeCache: new ComptimeEvalCache(TypeVm.defaultConfig()),
						vmCtx: null,
						vmRegisteredModules: new HashMap<String, ModuleDecl>(),
						errors: []
					};

					assertTrue(Typer.unify(uCtx, BTNamed("modA", "AliasChain", []), BTInt, s), "alias: alias->alias unifies with Int");
					assertTrue(Typer.unify(uCtx, BTNamed("modA", "AliasFn", []), BTFn([BTInt], BTString, false), s), "alias: alias->fn unifies with (Int)->String");
					assertTrue(Typer.unify(uCtx, BTNamed("modA", "Wrap", [BTString]), BTNamed("std", "Array", [BTString]), s), "alias: generic alias substitutes type args");
					assertTrue(Typer.unify(uCtx, BTNamed("modA", "SharedName", []), BTBool, s), "alias: cross-module same-name alias does not false-cycle");
					var errBefore = uCtx.errors.length;
					assertTrue(!Typer.unify(uCtx, BTNamed("modA", "CycA", []), BTInt, s), "alias: cyclic alias returns false");
					assertTrue(uCtx.errors.length > errBefore, "alias: cyclic alias emits TEInfiniteType error");
				} else {
					assertTrue(false, "alias: modules missing");
				}
			case Err(_):
				assertTrue(false, "alias: TyperSymbols.build failed");
		}
	}

	static function testUnionAndLiteralTypes():Void {
		var s:Span = { file: "union_literals.beep", start: 0, end: 0, line: 1, col: 1 };
		var subst = new HashMap<Int, BeepType>();
		var litA = BTLitStr("ok");
		var litB = BTLitStr("err");
		var lit42 = BTLitInt(42);
		var litTrue = BTLitBool(true);
		var uIntStr = BTUnion([BTInt, BTString]);
		var uStrInt = BTUnion([BTString, BTInt]);
		var uLits = BTUnion([litA, litB]);

		// Positive: string formatting preserves union and literal types
		assertTrue(Typer.typeToString(uIntStr, subst) == "Int | String", "union_lit: union typeToString preserves members");
		assertTrue(Typer.typeToString(litA, subst) == '"ok"', "union_lit: BTLitStr typeToString preserves literal");
		assertTrue(Typer.typeToString(lit42, subst) == "42", "union_lit: BTLitInt typeToString preserves literal");
		assertTrue(Typer.typeToString(litTrue, subst) == "true", "union_lit: BTLitBool typeToString preserves literal");

		// Positive: order-insensitive union equality
		assertTrue(Typer.typesEqual(uIntStr, uStrInt, subst), "union_lit: BTUnion equality is order-insensitive");
		assertTrue(!Typer.typesEqual(litA, litB, subst), "union_lit: distinct BTLitStr values are not equal");
		assertTrue(!Typer.typesEqual(uIntStr, BTNamed("union_lit", "Union", []), subst), "union_lit: BTUnion is not bare named Union");

		// Positive/negative unify
		var m = mkMod(["union_lit"], [], []);
		switch (TyperSymbols.build([m])) {
			case Ok(syms):
				var dm = syms.modules.get("union_lit");
				if (dm != null) {
					var prog15:TypedProgram = {
						modules: new HashMap<String, TypedModule>(),
						moduleOrder: ["union_lit"],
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
					var ctx:TypeCtx = {
						symbols: syms,
						program: prog15,
						currentModule: dm,
						subst: new HashMap<Int, BeepType>(),
						nextVarId: 1,
						nextTypeParamId: 1,
						pendingVars: [],
						pendingBounds: [],
						pendingArithChecks: [],
						pendingDynChecks: [],
						pendingPropagationChecks: [],
						typeParamBounds: new HashMap<Int, Array<TraitBound>>(),
						allFieldBounds: new HashMap<Int, Array<TraitBound>>(),
						inferredVarBounds: new HashMap<Int, Array<TraitBound>>(),
						activeTypeParams: new HashMap<String, GenericParamInfo>(),
						activeTypeParamNames: [],
						scopes: [],
						fnVars: [],
						fnNextLocalId: 0,
						currentRetType: BTUnit,
						deferAliasExpansion: true,
						varOrigins: new HashMap<Int, RecordOrigin>(),
						lastExprOrigin: null,
						comptimeCache: new ComptimeEvalCache(TypeVm.defaultConfig()),
						vmCtx: null,
						vmRegisteredModules: new HashMap<String, ModuleDecl>(),
						errors: []
					};
					assertTrue(Typer.unify(ctx, litA, BTString, s), "union_lit: BTLitStr widens to BTString");
					assertTrue(Typer.unify(ctx, lit42, BTInt, s), "union_lit: BTLitInt widens to BTInt");
					assertTrue(Typer.unify(ctx, litTrue, BTBool, s), "union_lit: BTLitBool widens to BTBool");
					assertTrue(Typer.unify(ctx, BTInt, uIntStr, s), "union_lit: member Int unifies into Int | String");
					assertTrue(Typer.unify(ctx, litA, uLits, s), "union_lit: literal member unifies into literal union");
					var errBefore = ctx.errors.length;
					assertTrue(!Typer.unify(ctx, BTBool, uIntStr, s), "union_lit: Bool does not unify into Int | String");
					assertTrue(ctx.errors.length > errBefore, "union_lit: invalid union member emits error");
				} else {
					assertTrue(false, "union_lit: module missing");
				}
			case Err(_):
				assertTrue(false, "union_lit: TyperSymbols.build failed");
		}
	}

	static function testTyperSoundnessRegressions():Void {
		var s:Span = { file: "typer_soundness.beep", start: 0, end: 0, line: 1, col: 1 };
		var mkType = function(modName:String, name:String, isIface:Bool, isSyn:Bool):TypeDeclScheme {
			return {
				moduleName: modName,
				name: name,
				typeParams: [],
				isRecord: !isIface,
				isEnum: false,
				isInterface: isIface,
				isAlias: false,
				isHostClass: false,
				hasCustomImpl: false,
				isSyntheticEnum: isSyn,
				aliasTarget: null,
				fields: [],
				fieldVis: [],
				variants: [],
				ifaceMethods: [],
				span: s
			};
		};

		// EAs cast checks (positive & negative)
		var f = "typer_soundness.beep";
		var s0 = sp(f);
		expectErr([mkMod(["typer_soundness"], [], [
			mkFn("badStrCast", VPublic, [], [], tyNamed("Int", [], f), FExpr(EAs(EString("hello", false, s0), tyNamed("Int", [], f), s0)), f)
		])], TETypeMismatch, "cast neg: string as Int rejected");

		expectErr([mkMod(["typer_soundness"], [], [
			mkFn("badBoolCast", VPublic, [], [], tyNamed("Bool", [], f), FExpr(EAs(EInt("123", SNone, s0), tyNamed("Bool", [], f), s0)), f)
		])], TETypeMismatch, "cast neg: int as Bool rejected");

		expectErr([mkMod(["typer_soundness"], [], [
			mkFn("badNarrow", VPublic, [], [], tyNamed("Int8", [], f), FExpr(EAs(EInt("300", SNone, s0), tyNamed("Int8", [], f), s0)), f)
		])], TETypeMismatch, "cast neg: out-of-range literal 300 as Int8 rejected");

		expectOk([mkMod(["typer_soundness"], [], [
			mkFn("okNarrow", VPublic, [], [], tyNamed("Int8", [], f), FExpr(EAs(EInt("42", SNone, s0), tyNamed("Int8", [], f), s0)), f)
		])], "cast pos: in-range literal 42 as Int8 accepted");

		expectOk([mkMod(["typer_soundness"], [], [
			mkFn("widenI", VPublic, [], [param("x", tyNamed("Int8", [], f), f)], tyNamed("Int64", [], f), FExpr(EAs(EIdent("x", s0), tyNamed("Int64", [], f), s0)), f),
			mkFn("widenF", VPublic, [], [param("x", tyNamed("Int", [], f), f)], tyNamed("Float", [], f), FExpr(EAs(EIdent("x", s0), tyNamed("Float", [], f), s0)), f)
		])], "cast pos: lossless numeric widening accepted");

		expectErr([mkMod(["typer_soundness"], [], [
			mkIface("Show", VPublic, [], f),
			mkRecord("Plain", VPublic, [], [mkField("v", tyNamed("Int", [], f), 0, f)], f),
			mkFn("badDyn", VPublic, [], [param("p", tyNamed("Plain", [], f), f)], TyDyn(tyNamed("Show", [], f), s0), FExpr(EAs(EIdent("p", s0), TyDyn(tyNamed("Show", [], f), s0), s0)), f)
		])], TETypeMismatch, "cast neg: Plain as dyn Show without impl rejected");

		expectOk([mkMod(["typer_soundness"], [], [
			mkIface("Show", VPublic, [], f),
			mkRecord("Named", VPublic, [], [mkField("v", tyNamed("Int", [], f), 0, f)], f),
			mkImpl([], tyNamed("Show", [], f), tyNamed("Named", [], f), f),
			mkFn("okDyn", VPublic, [], [param("n", tyNamed("Named", [], f), f)], TyDyn(tyNamed("Show", [], f), s0), FExpr(EAs(EIdent("n", s0), TyDyn(tyNamed("Show", [], f), s0), s0)), f)
		])], "cast pos: Named as dyn Show with impl accepted");

		// BTNever unidirectional bottom type
		expectOk([mkMod(["typer_soundness"], [], [
			mkFn("diverge", VPublic, [], [], tyNamed("Never", [], f), FExpr(ECall(EIdent("panic", s0), [], [arg(EString("stop", false, s0), f)], s0)), f),
			mkFn("main", VPublic, [], [], tyNamed("Int", [], f), FExpr(ECall(EIdent("diverge", s0), [], [], s0)), f)
		])], "never pos: Never flows into expected Int");

		expectErr([mkMod(["typer_soundness"], [], [
			mkFn("lie", VPublic, [], [], tyNamed("Never", [], f), FExpr(EInt("42", SNone, s0)), f)
		])], TETypeMismatch, "never neg: Int cannot return from -> Never");

		// custom method named 'abs' is not shadowed by hardcoded numeric check
		expectOk([mkMod(["typer_soundness"], [], [
			mkRecord("MyNum", VPublic, [], [mkField("v", tyNamed("Int", [], f), 0, f)], f),
			mkFn("MyNum_abs", VPublic, [], [param("x", tyNamed("MyNum", [], f), f)], tyNamed("MyNum", [], f), FExpr(EIdent("x", s0)), f),
			mkFn("useAbs", VPublic, [], [param("n", tyNamed("MyNum", [], f), f)], tyNamed("MyNum", [], f), FExpr(ECall(EIdent("MyNum_abs", s0), [], [arg(EIdent("n", s0), f)], s0)), f)
		])], "abs pos: custom MyNum_abs helper typechecks");

		// trait bounds, SynEnum_, generic arity via direct Typer context
		var mA = mkMod(["modA"], [], []);
		var mB = mkMod(["modB"], [], []);
		switch (TyperSymbols.build([mA, mB])) {
			case Ok(syms):
				var dmA = syms.modules.get("modA");
				if (dmA != null) {
					var tmA:TypedModule = {
						moduleName: "modA",
						fns: new HashMap<String, TypedFn>(),
						fnOrder: [],
						fnSchemes: new HashMap<String, FnScheme>(),
						typeSchemes: new HashMap<String, TypeDeclScheme>(),
						typeOrder: [],
						constTypes: new HashMap<String, BeepType>()
					};
					var tmB:TypedModule = {
						moduleName: "modB",
						fns: new HashMap<String, TypedFn>(),
						fnOrder: [],
						fnSchemes: new HashMap<String, FnScheme>(),
						typeSchemes: new HashMap<String, TypeDeclScheme>(),
						typeOrder: [],
						constTypes: new HashMap<String, BeepType>()
					};
					tmA.typeSchemes.set("Widget", mkType("modA", "Widget", true, false));
					tmB.typeSchemes.set("Widget", mkType("modB", "Widget", false, false));
					tmA.typeSchemes.set("SynEnum_0123456789abcdef", mkType("modA", "SynEnum_0123456789abcdef", false, false));
					tmA.typeSchemes.set("SynEnum_fedcba9876543210", mkType("modA", "SynEnum_fedcba9876543210", false, true));
					var mods = new HashMap<String, TypedModule>();
					mods.set("modA", tmA);
					mods.set("modB", tmB);
					var prog:TypedProgram = {
						modules: mods,
						moduleOrder: ["modA", "modB"],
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
					var ctx:TypeCtx = {
						symbols: syms,
						program: prog,
						currentModule: dmA,
						subst: new HashMap<Int, BeepType>(),
						nextVarId: 1,
						nextTypeParamId: 1,
						pendingVars: [],
						pendingBounds: [],
						pendingArithChecks: [],
						pendingDynChecks: [],
						pendingPropagationChecks: [],
						typeParamBounds: new HashMap<Int, Array<TraitBound>>(),
						allFieldBounds: new HashMap<Int, Array<TraitBound>>(),
						inferredVarBounds: new HashMap<Int, Array<TraitBound>>(),
						activeTypeParams: new HashMap<String, GenericParamInfo>(),
						activeTypeParamNames: [],
						scopes: [],
						fnVars: [],
						fnNextLocalId: 0,
						currentRetType: BTUnit,
						deferAliasExpansion: true,
						varOrigins: new HashMap<Int, RecordOrigin>(),
						lastExprOrigin: null,
						comptimeCache: new ComptimeEvalCache(TypeVm.defaultConfig()),
						vmCtx: null,
						vmRegisteredModules: new HashMap<String, ModuleDecl>(),
						errors: []
					};

					// no bare-name trait bound match
					var widgetBound:TraitBound = { moduleName: "modA", ifaceName: "Widget", args: [], span: s };
					assertTrue(Typer.satisfiesBound(ctx, BTNamed("modA", "Widget", []), widgetBound, 0), "bound pos: matching module interface satisfies bound");
					assertTrue(!Typer.satisfiesBound(ctx, BTNamed("modB", "Widget", []), widgetBound, 0), "bound neg: same-name record in other module fails bound");

					// unbound impl type param with bound must not pass silently
					var unboundTp:GenericParamInfo = { id: 700, name: "U", bounds: [widgetBound], defaultType: null, span: s };
					prog.impls.push({
						moduleName: "modA",
						ifaceModule: "modA",
						ifaceName: "Widget",
						ifaceArgs: [],
						target: BTNamed("modA", "Carrier", []),
						typeParams: [unboundTp],
						isStructuralDerive: false,
						span: s
					});
					assertTrue(!Typer.satisfiesBound(ctx, BTNamed("modA", "Carrier", []), widgetBound, 0), "bound neg: impl with unbound bounded type param rejected");

					// SynEnum_ prefix sniffing removed
					var e0 = ctx.errors.length;
					assertTrue(!Typer.unify(ctx, BTNamed("modA", "SynEnum_0123456789abcdef", []), BTString, s), "synenum neg: normal 24-char SynEnum_ type does not unify with String");
					assertTrue(ctx.errors.length > e0, "synenum neg: normal SynEnum_ mismatch emits error");
					var e1 = ctx.errors.length;
					assertTrue(!Typer.unify(ctx, BTString, BTNamed("modA", "SynEnum_0123456789abcdef", []), s), "synenum neg: String does not unify with normal SynEnum_ type");
					assertTrue(ctx.errors.length > e1, "synenum neg: reverse normal SynEnum_ mismatch emits error");
					assertTrue(Typer.unify(ctx, BTNamed("modA", "SynEnum_fedcba9876543210", []), BTString, s), "synenum pos: isSyntheticEnum=true unifies with String");
					assertTrue(Typer.unify(ctx, BTString, BTNamed("modA", "SynEnum_fedcba9876543210", []), s), "synenum pos: String unifies with isSyntheticEnum=true");

					// generic arity mismatch emits diagnostic
					var eArity = ctx.errors.length;
					assertTrue(!Typer.unify(ctx, BTNamed("std", "Result", [BTInt]), BTNamed("std", "Result", [BTInt, BTString]), s), "arity neg: mismatched generic arity returns false");
					assertTrue(ctx.errors.length > eArity, "arity neg: mismatched generic arity emits error");
				} else {
					assertTrue(false, "typer_soundness: modA missing");
				}
			case Err(_):
				assertTrue(false, "typer_soundness: TyperSymbols.build failed");
		}
	}

	static function runSuite():Void {
		passed = 0;
		failures = 0;
		testPositiveCases();
		testNegativeCases();
		testAliasExpansion();
		testUnionAndLiteralTypes();
		testTyperSoundnessRegressions();
		Console.log("TyperAssertTest: " + passed + " passed, " + failures + " failed");
	}

	@:test("TyperAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failures, "TyperAssertTest failures");
		Test.ok(passed > 0, "TyperAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failures > 0) {
			Process.exit(1);
		}
	}
}

package beep;

import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast;
import beep.Lexer;
import beep.Parser;
import beep.Typer;
import beep.TyperLowerSync;
import beep.TyperNumerics;
import beep.TyperSymbols;
import bir.BirMeta;
import bir.BirVerify;
import bir.IrAst.IrBinOp;
import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrEnumDecl;
import bir.IrAst.IrExpr;
import bir.IrAst.IrExprKind;
import bir.IrAst.IrField;
import bir.IrAst.IrFunc;
import bir.IrAst.IrTypeDecl;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrProgram;
import bir.IrTypes.BirResult;
import bir.IrTypes.CapFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.IrType;
import bir.IrTypes.OwnershipKind;
import bir.IrTypes.RecordOriginTag;
import bir.IrTypes.ReprRole;
import bir.IrTypes.ResultEscapeKind;
import bir.IrTypes.UseMode;
import std.Test;
import beep.BeepTestPaths;

/**
 * Self-hosting positive and negative assertion tests for WU-18 (TyperLowerSync):
 *  - Consumes Typer.typeCheck(...) output (SymbolTable + TypedProgram)
 *  - Sync records, enums, interfaces, type aliases, consts, fns, inout, FloatRole
 *  - Result/? value-based error escape (REValueResult)
 *  - Lexical defer -> DeferStack LIFO unwind keeping captured locals live across return
 *  - IrDataTable (GraphemeData) verification
 *  - Ownership metadata propagation (containsCowContainer, nonEscapingMut, @host Send+Sync)
 *  - Explicit structured rejections for all async constructs
 *  - Negative BirVerify rejections (invalid DeferStack, missing declOrder)
 */
class TyperLowerSyncAssertTest {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function assertTrue(name:String, cond:Bool, detail:String):Void {
		if (cond) {
			passed++;
		} else {
			failed++;
			Console.log("FAIL: " + name + " (" + detail + ")");
		}
	}

	static function parseMod(src:String, file:String):Null<ModuleDecl> {
		var lex = Lexer.tokenize(file, src);
		switch (lex) {
			case Err(err):
				failed++;
				Console.log("FAIL: lex " + file + ": " + err.message);
				return null;
			case Ok(tokens):
				var pr = Parser.parse(tokens, file);
				switch (pr) {
					case Err(err):
						failed++;
						Console.log("FAIL: parse " + file + ": " + err.message);
						return null;
					case Ok(mod):
						return mod;
				}
		}
	}

	static function checkAndLower(
		src:String,
		modName:String,
		?options:LowerSyncOptions
	):Null<BirResult<IrProgram, Array<LowerSyncError>>> {
		var mod = parseMod(src, modName + ".beep");
		if (mod == null) return null;
		var inputs:Array<ModuleInput> = [{
			file: modName + ".beep",
			packageName: modName,
			moduleName: modName,
			ast: mod
		}];
		var symRes = TyperSymbols.build(inputs);
		switch (symRes) {
			case Err(errs):
				failed++;
				Console.log("FAIL: symbols " + modName + ": " + (errs.length > 0 ? errs[0].message : "unknown"));
				return null;
			case Ok(syms):
				var tyRes = Typer.typeCheck(syms);
				switch (tyRes) {
					case Err(errs):
						failed++;
						Console.log("FAIL: typer " + modName + ": " + (errs.length > 0 ? Typer.formatError(errs[0]) : "unknown"));
						return null;
					case Ok(typed):
						return TyperLowerSync.lowerProgram(syms, typed, options);
				}
		}
	}

	static function lowerParsedAsync(
		src:String,
		modName:String
	):Null<BirResult<IrProgram, Array<LowerSyncError>>> {
		var mod = parseMod(src, modName + ".beep");
		if (mod == null) return null;
		var inputs:Array<ModuleInput> = [{
			file: modName + ".beep",
			packageName: modName,
			moduleName: modName,
			ast: mod
		}];
		var symRes = TyperSymbols.build(inputs);
		switch (symRes) {
			case Err(errs):
				failed++;
				Console.log("FAIL: async symbols " + modName + ": " + (errs.length > 0 ? errs[0].message : "unknown"));
				return null;
			case Ok(syms):
				var tyRes = Typer.typeCheck(syms);
				switch (tyRes) {
					case Ok(typed):
						return TyperLowerSync.lowerProgram(syms, typed);
					case Err(_):
						// Async fixtures that fail sync typer still must be rejected if passed through lowerer
						var emptyMod:TypedModule = {
							moduleName: modName,
							fns: new std.HashMap<String, TypedFn>(),
							fnOrder: [],
							fnSchemes: new std.HashMap<String, FnScheme>(),
							typeSchemes: new std.HashMap<String, TypeDeclScheme>(),
							typeOrder: [],
							constTypes: new std.HashMap<String, BeepType>()
						};
						var mods = new std.HashMap<String, TypedModule>();
						mods.set(modName, emptyMod);
						var synthProg:TypedProgram = {
							modules: mods,
							moduleOrder: [modName],
							impls: [],
							vtables: new std.HashMap<String, TyperTraits.VTableLayout>(),
							vtableOrder: [],
							originByCanonical: new std.HashMap<String, RecordOrigin>(),
							originCanonicalOrder: [],
							arithSemantics: [],
							numericPolicy: TyperNumerics.defaultPolicy(),
							floatRoles: [],
							mathCalls: [],
							canonicalFloatKeys: [],
							hostInt64Abis: [],
							ownershipReport: null
						};
						return TyperLowerSync.lowerProgram(syms, synthProg);
				}
		}
	}

	static function hasErrorCode(res:Null<BirResult<IrProgram, Array<LowerSyncError>>>, code:LowerSyncErrorCode):Bool {
		if (res == null) return false;
		return switch (res) {
			case Ok(_): false;
			case Err(errs):
				var i = 0;
				while (i < errs.length) {
					if (errs[i].code == code) return true;
					i = i + 1;
				}
				false;
		};
	}

	static function findTopFn(prog:IrProgram, fnName:String):Null<IrFunc> {
		var mi = 0;
		while (mi < prog.modules.length) {
			var decls = prog.modules[mi].decls;
			var di = 0;
			while (di < decls.length) {
				switch (decls[di]) {
					case IDClass(cls) if (cls.reprRole == RRTopLevel):
						var si = 0;
						while (si < cls.statics.length) {
							var f = cls.statics[si];
							if (f.name == fnName) {
								switch (f.kind) {
									case IFKMethod(fn): return fn;
									default:
								}
							}
							si = si + 1;
						}
					default:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return null;
	}

	static function findClassDecl(prog:IrProgram, name:String):Null<IrClassDecl> {
		var mi = 0;
		while (mi < prog.modules.length) {
			var decls = prog.modules[mi].decls;
			var di = 0;
			while (di < decls.length) {
				switch (decls[di]) {
					case IDClass(cls) if (cls.name == name): return cls;
					default:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return null;
	}

	static function findEnumDecl(prog:IrProgram, name:String):Null<IrEnumDecl> {
		var mi = 0;
		while (mi < prog.modules.length) {
			var decls = prog.modules[mi].decls;
			var di = 0;
			while (di < decls.length) {
				switch (decls[di]) {
					case IDEnum(en) if (en.name == name): return en;
					default:
				}
				di = di + 1;
			}
			mi = mi + 1;
		}
		return null;
	}

	static function exprContainsMeta(expr:IrExpr, metaName:String):Bool {
		return switch (expr.kind) {
			case EMeta(m, inner):
				m.name == metaName || exprContainsMeta(inner, metaName);
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprContainsMeta(stmts[i], metaName)) return true;
					i = i + 1;
				}
				false;
			case EVar(_, init):
				init != null && exprContainsMeta(init, metaName);
			case EReturn(val):
				val != null && exprContainsMeta(val, metaName);
			case EIf(c, t, e):
				exprContainsMeta(c, metaName) || exprContainsMeta(t, metaName) || (e != null && exprContainsMeta(e, metaName));
			case ESwitch(subj, cases, def, _):
				if (exprContainsMeta(subj, metaName)) return true;
				var ci = 0;
				while (ci < cases.length) {
					if (exprContainsMeta(cases[ci].body, metaName)) return true;
					ci = ci + 1;
				}
				def != null && exprContainsMeta(def, metaName);
			default:
				false;
		};
	}

	static function testBasicSyncProgram():Void {
		var src = [
			"pub record Point {",
			"  pub x: Int",
			"  pub y: Int",
			"}",
			"pub enum Color {",
			"  Red",
			"  Rgb(Int, Int, Int)",
			"}",
			"pub type Coord = Point",
			"pub const ORIGIN: Int = 0",
			"pub fn add(a: Int, b: Int) -> Int {",
			"  return a + b",
			"}",
			"pub fn bump(inout x: Int) -> Unit {",
			"  x = x + 1",
			"}"
		].join("\n");
		var res = checkAndLower(src, "basic");
		assertTrue("basic_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "basic sync module lowers cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("basic_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				assertTrue("prog_format_v1", prog.formatVersion == 1, "formatVersion == 1");
				assertTrue("prog_result_escape", prog.resultEscape == REValueResult, "resultEscape == REValueResult");
				assertTrue("prog_ownership", prog.ownership == OKOwned, "ownership == OKOwned");
				var pt = findClassDecl(prog, "Point");
				assertTrue("record_point_present", pt != null, "Point record lowered");
				if (pt != null) {
					assertTrue("record_origin_named", pt.originTag == RONamed, "Point originTag == RONamed");
					assertTrue("record_decl_order", pt.fields.length == 2 && pt.fields[0].declOrder == 0 && pt.fields[1].declOrder == 1, "Point field declOrder preserved");
				}
				var col = findEnumDecl(prog, "Color");
				assertTrue("enum_color_present", col != null, "Color enum lowered");
				if (col != null) {
					assertTrue("enum_ctors_count", col.ctors.length == 2, "Color has 2 ctors");
					assertTrue("enum_ctor_order", col.ctors[0].declOrder == 0 && col.ctors[1].declOrder == 1, "Color ctor declOrder preserved");
				}
				var bumpFn = findTopFn(prog, "bump");
				assertTrue("bump_fn_present", bumpFn != null, "bump fn lowered");
				if (bumpFn != null) {
					assertTrue("bump_inout_flag", bumpFn.args.length == 1 && bumpFn.args[0].isInout, "bump arg isInout");
					assertTrue("bump_inout_ownership", bumpFn.args[0].ownership == OKInout, "bump arg ownership == OKInout");
					assertTrue("bump_inout_usemode", bumpFn.args[0].useMode == UMMutBorrow, "bump arg useMode == UMMutBorrow");
				}
		}
	}

	static function testDeferStackAndReturnLiveness():Void {
		var src = [
			"pub fn withDefer(a: Int) -> Int {",
			"  var count: Int = a",
			"  defer count = count + 1",
			"  defer count = count + 2",
			"  return count",
			"}"
		].join("\n");
		var res = checkAndLower(src, "defer_mod");
		assertTrue("defer_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "defer module lowers cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("defer_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var fn = findTopFn(prog, "withDefer");
				assertTrue("defer_fn_present", fn != null, "withDefer lowered");
				if (fn != null) {
					assertTrue("defer_stack_present", fn.deferStack != null, "deferStack populated");
					if (fn.deferStack != null) {
						assertTrue("defer_entries_count", fn.deferStack.entries.length == 2, "2 defer entries recorded");
						assertTrue("defer_captures_var", fn.deferStack.entries[0].capturedVarIds.length > 0, "defer entry records capturedVarIds");
					}
					var hasTempReturn = false;
					if (fn.body != null) {
						switch (fn.body.kind) {
							case EBlock(stmts):
								var last = stmts[stmts.length - 1];
								switch (last.kind) {
									case EBlock(inner):
										// Expect [EVar(__ret_N, count), defer2, defer1, EReturn(__ret_N)]
										if (inner.length == 4) {
											hasTempReturn = true;
										}
									default:
								}
							default:
						}
					}
					assertTrue("defer_lifo_return_seq", hasTempReturn, "return lowered as temp + LIFO defers + EReturn");
				}
		}
	}

	static function testFloatRolesAndDataTable():Void {
		var src = [
			"pub fn mix(x: Float32, acc: Float) -> Float {",
			"  return acc",
			"}"
		].join("\n");
		var dt:IrDataTable = {
			name: "GraphemeData",
			kind: DKInts,
			intValues: [1, 2, 3, 4],
			stringValues: [],
			floatValues: [],
			byteValues: [],
			declOrder: 0,
			tableId: 1,
			chunkSize: 2,
			isExported: true
		};
		var res = checkAndLower(src, "num_mod", { dataTables: [dt] });
		assertTrue("num_dt_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "numeric + DataTable lowers cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("num_dt_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				assertTrue("dt_attached", prog.modules[0].dataTables.length == 1 && prog.modules[0].dataTables[0].name == "GraphemeData", "GraphemeData attached");
				var fn = findTopFn(prog, "mix");
				assertTrue("mix_fn_present", fn != null, "mix fn present");
				if (fn != null) {
					assertTrue("f32_role_value", fn.args[0].floatRole == FRValue, "Float32 tagged FRValue");
					assertTrue("f64_role_accum", fn.args[1].floatRole == FRAccumulator, "Float tagged FRAccumulator");
				}
		}
	}

	static function testResultPropagation():Void {
		var src = [
			"pub enum Result<T, E> {",
			"  Ok(T)",
			"  Err(E)",
			"}",
			"pub fn propagate(r: Result<Int, String>) -> Result<Int, String> {",
			"  let v = r?",
			"  return r",
			"}"
		].join("\n");
		var res = checkAndLower(src, "prop_mod");
		assertTrue("prop_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "Result/? module lowers cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("prop_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var fn = findTopFn(prog, "propagate");
				assertTrue("prop_fn_present", fn != null, "propagate fn present");
				if (fn != null) {
					assertTrue("prop_escape_value", fn.resultEscape == REValueResult, "propagate resultEscape == REValueResult");
					assertTrue("prop_meta_emitted", fn.body != null && exprContainsMeta(fn.body, BirMeta.PROPAGATE), "BirMeta.PROPAGATE meta emitted");
				}
		}
	}

	static function testOwnershipAndHostCaps():Void {
		var src = [
			"pub record Bucket {",
			"  pub items: Array<Int>",
			"}",
			"@host class PureHandle {",
			"  pub id: Int",
			"}"
		].join("\n");
		var res = checkAndLower(src, "own_mod");
		assertTrue("own_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "ownership module lowers cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("own_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var bucket = findClassDecl(prog, "Bucket");
				assertTrue("bucket_cow_flag", bucket != null && bucket.containsCowContainer == true, "Bucket containsCowContainer == true");
				var host = findClassDecl(prog, "PureHandle");
				assertTrue("host_extern_cap", host != null && (host.capFlags & CapFlags.CAP_EXTERN) != 0, "PureHandle has CAP_EXTERN");
		}
	}

	static function lowerAsyncExprAst(expr:Expr, modName:String):Null<BirResult<IrProgram, Array<LowerSyncError>>> {
		var sp:Span = { file: modName + ".beep", start: 0, end: 1, line: 1, col: 1 };
		var fnDecl:FnDecl = {
			vis: VPublic,
			attrs: [],
			effect: null,
			isFlow: false,
			isExtern: false,
			name: "f",
			typeParams: [],
			params: [],
			retType: TyUnit(sp),
			fromParam: null,
			whereBounds: [],
			body: FBlock([SExpr(expr, sp)]),
			span: sp
		};
		var mod:ModuleDecl = {
			name: [modName],
			imports: [],
			decls: [DFn(fnDecl)],
			span: sp
		};
		var inputs:Array<ModuleInput> = [{
			file: modName + ".beep",
			packageName: modName,
			moduleName: modName,
			ast: mod
		}];
		var symRes = TyperSymbols.build(inputs);
		switch (symRes) {
			case Err(errs):
				failed++;
				Console.log("FAIL: async ast symbols " + modName + ": " + (errs.length > 0 ? errs[0].message : "unknown"));
				return null;
			case Ok(syms):
				var emptyMod:TypedModule = {
					moduleName: modName,
					fns: new std.HashMap<String, TypedFn>(),
					fnOrder: [],
					fnSchemes: new std.HashMap<String, FnScheme>(),
					typeSchemes: new std.HashMap<String, TypeDeclScheme>(),
					typeOrder: [],
					constTypes: new std.HashMap<String, BeepType>()
				};
				var mods = new std.HashMap<String, TypedModule>();
				mods.set(modName, emptyMod);
				var synthProg:TypedProgram = {
					modules: mods,
					moduleOrder: [modName],
					impls: [],
					vtables: new std.HashMap<String, TyperTraits.VTableLayout>(),
					vtableOrder: [],
					originByCanonical: new std.HashMap<String, RecordOrigin>(),
					originCanonicalOrder: [],
					arithSemantics: [],
					numericPolicy: TyperNumerics.defaultPolicy(),
					floatRoles: [],
					mathCalls: [],
					canonicalFloatKeys: [],
					hostInt64Abis: [],
					ownershipReport: null
				};
				return TyperLowerSync.lowerProgram(syms, synthProg);
		}
	}

	static function testAsyncRejections():Void {
		var sp:Span = { file: "async.beep", start: 0, end: 1, line: 1, col: 1 };
		assertTrue("reject_island", hasErrorCode(lowerParsedAsync("island Worker { state { x: Int } }", "a_isl"), LSAsyncIsland), "island rejected");
		assertTrue("reject_flow_fn", hasErrorCode(lowerParsedAsync("flow fn run() -> Int { return 1 }", "a_flw"), LSAsyncFlow), "flow fn rejected");
		assertTrue("reject_graph", hasErrorCode(lowerParsedAsync("graph App { }", "a_grp"), LSAsyncGraph), "graph rejected");
		assertTrue("reject_await", hasErrorCode(lowerParsedAsync("fn f() -> Int { return await 1 }", "a_awt"), LSAsyncAwait), "await rejected");
		assertTrue("reject_race", hasErrorCode(lowerParsedAsync("fn f() -> Int { return race { _ => 1 } }", "a_rac"), LSAsyncRace), "race rejected");
		assertTrue("reject_spawn", hasErrorCode(lowerAsyncExprAst(ESpawn(EIdent("w", sp), sp), "a_spw"), LSAsyncSpawn), "spawn rejected");
		assertTrue("reject_join", hasErrorCode(lowerAsyncExprAst(EJoin(EIdent("h", sp), sp), "a_jin"), LSAsyncJoin), "join rejected");
		assertTrue("reject_cancel", hasErrorCode(lowerAsyncExprAst(ECancelFlow("fx", sp), "a_can"), LSAsyncCancel), "cancel rejected");
		assertTrue("reject_checkpoint", hasErrorCode(lowerParsedAsync("fn f() -> Unit { checkpoint \"s1\" }", "a_chk"), LSAsyncCheckpoint), "checkpoint rejected");
		assertTrue("reject_emit", hasErrorCode(lowerParsedAsync("fn f() -> Unit { emit p <- 1 }", "a_emt"), LSAsyncEmit), "emit rejected");
		assertTrue("reject_on_handler", hasErrorCode(lowerParsedAsync("@on fn handle() -> Unit { }", "a_on"), LSAsyncOnHandler), "@on handler rejected");
	}

	static function testNegativeBirVerify():Void {
		var badDeferProg:IrProgram = {
			formatVersion: 1,
			modules: [{
				name: "bad",
				fileIdx: 0,
				filePath: "bad.beep",
				imports: [],
				dataTables: [],
				span: { fileIdx: 0, start: 0, end: 1, line: 1, col: 1 },
				decls: [IDClass({
					typeId: 1,
					fullName: "bad.Bad",
					pack: [],
					name: "Bad",
					meta: [],
					metaFlags: 0,
					reprRole: RRTopLevel,
					capFlags: 0,
					classKind: CKTopLevel,
					typeParams: [],
					superClass: null,
					interfaces: [],
					ctor: null,
					fields: [],
					statics: [{
						name: "f",
						meta: [],
						isPublic: true,
						isStatic: true,
						isFinal: false,
						isInline: false,
						isOverride: false,
						isExtern: false,
						ty: TFn([], TVoid),
						init: null,
						declOrder: 0,
						span: { fileIdx: 0, start: 0, end: 1, line: 1, col: 1 },
						kind: IFKMethod({
							args: [],
							retTy: TVoid,
							body: null,
							span: { fileIdx: 0, start: 0, end: 1, line: 1, col: 1 },
							resultEscape: REValueResult,
							deferStack: {
								entries: [{
									id: -1,
									scopeDepth: 0,
									capturedVarIds: [],
									span: { fileIdx: 0, start: 0, end: 1, line: 1, col: 1 }
								}]
							}
						})
					}],
					declOrder: 0,
					span: { fileIdx: 0, start: 0, end: 1, line: 1, col: 1 }
				})]
			}],
			mainModule: null,
			mainType: null,
			ownership: OKOwned,
			resultEscape: REValueResult
		};
		var badRes = BirVerify.verifyProgram(badDeferProg);
		assertTrue("verify_rejects_bad_defer", switch (badRes) { case Err(_): true; default: false; }, "BirVerify rejects negative defer id");

		var badDeclOrderProg:IrProgram = {
			formatVersion: 1,
			modules: [{
				name: "bad2",
				fileIdx: 0,
				filePath: "bad2.beep",
				imports: [],
				dataTables: [],
				span: { fileIdx: 0, start: 0, end: 1, line: 1, col: 1 },
				decls: [IDClass({
					typeId: 2,
					fullName: "bad2.Bad2",
					pack: [],
					name: "Bad2",
					meta: [],
					metaFlags: 0,
					reprRole: RRDataClass,
					capFlags: 0,
					classKind: CKNormal,
					typeParams: [],
					superClass: null,
					interfaces: [],
					ctor: null,
					fields: [],
					statics: [],
					declOrder: -1,
					span: { fileIdx: 0, start: 0, end: 1, line: 1, col: 1 }
				})]
			}],
			mainModule: null,
			mainType: null,
			ownership: OKOwned,
			resultEscape: REValueResult
		};
		var badOrderRes = BirVerify.verifyProgram(badDeclOrderProg);
		assertTrue("verify_rejects_neg_declorder", switch (badOrderRes) { case Err(_): true; default: false; }, "BirVerify rejects negative declOrder");
	}

	static function exprHasPredicate(expr:IrExpr, pred:IrExpr->Bool):Bool {
		if (pred(expr)) return true;
		return switch (expr.kind) {
			case EBlock(stmts):
				var i = 0;
				while (i < stmts.length) {
					if (exprHasPredicate(stmts[i], pred)) return true;
					i = i + 1;
				}
				false;
			case EVar(_, init): init != null && exprHasPredicate(init, pred);
			case EBinOp(_, l, r): exprHasPredicate(l, pred) || exprHasPredicate(r, pred);
			case EUnOp(_, _, op): exprHasPredicate(op, pred);
			case EField(t, _, _): exprHasPredicate(t, pred);
			case EArray(t, idx): exprHasPredicate(t, pred) || exprHasPredicate(idx, pred);
			case ECall(c, args):
				if (exprHasPredicate(c, pred)) return true;
				var i = 0;
				while (i < args.length) {
					if (exprHasPredicate(args[i], pred)) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, e): exprHasPredicate(c, pred) || exprHasPredicate(t, pred) || (e != null && exprHasPredicate(e, pred));
			case EWhile(c, b, _): exprHasPredicate(c, pred) || exprHasPredicate(b, pred);
			case ERangeFor(_, s, e, b): exprHasPredicate(s, pred) || exprHasPredicate(e, pred) || exprHasPredicate(b, pred);
			case ESwitch(subj, cases, def, _):
				if (exprHasPredicate(subj, pred)) return true;
				var i = 0;
				while (i < cases.length) {
					if (exprHasPredicate(cases[i].body, pred)) return true;
					i = i + 1;
				}
				def != null && exprHasPredicate(def, pred);
			case EReturn(v): v != null && exprHasPredicate(v, pred);
			case EMeta(_, inner): exprHasPredicate(inner, pred);
			case EEnumIndex(inner): exprHasPredicate(inner, pred);
			case EEnumParameter(inner, _, _, _): exprHasPredicate(inner, pred);
			case EArrayDecl(els):
				var i = 0;
				while (i < els.length) {
					if (exprHasPredicate(els[i], pred)) return true;
					i = i + 1;
				}
				false;
			case ECast(inner, _, _): exprHasPredicate(inner, pred);
			default: false;
		};
	}

	static function testDeferBreakContinueAndTry():Void {
		var src = [
			"pub enum Result<T, E> {",
			"  Ok(T)",
			"  Err(E)",
			"}",
			"pub fn loopDefer(n: Int) -> Int {",
			"  var acc: Int = 0",
			"  for i in 0..n {",
			"    defer acc = acc + 1",
			"    if i == 2 { break }",
			"    if i == 1 { continue }",
			"    acc = acc + i",
			"  }",
			"  return acc",
			"}",
			"pub fn tryDefer(r: Result<Int, String>) -> Result<Int, String> {",
			"  var flag: Int = 0",
			"  defer flag = 1",
			"  let x = r?",
			"  return r",
			"}"
		].join("\n");
		var res = checkAndLower(src, "defer_ctrl");
		assertTrue("defer_ctrl_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "defer break/continue/ETry lowers cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("defer_ctrl_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var lf = findTopFn(prog, "loopDefer");
				assertTrue("loop_defer_present", lf != null && lf.body != null, "loopDefer body present");
				if (lf != null && lf.body != null) {
					var hasBreakWithDefer = exprHasPredicate(lf.body, function(e:IrExpr):Bool {
						return switch (e.kind) {
							case EBlock(ss) if (ss.length >= 2):
								switch (ss[ss.length - 1].kind) { case EBreak: true; default: false; };
							default: false;
						};
					});
					var hasContWithDefer = exprHasPredicate(lf.body, function(e:IrExpr):Bool {
						return switch (e.kind) {
							case EBlock(ss) if (ss.length >= 2):
								switch (ss[ss.length - 1].kind) { case EContinue: true; default: false; };
							default: false;
						};
					});
					assertTrue("defer_on_break", hasBreakWithDefer, "break emits LIFO defers before EBreak");
					assertTrue("defer_on_continue", hasContWithDefer, "continue emits LIFO defers before EContinue");
				}
				var tf = findTopFn(prog, "tryDefer");
				assertTrue("try_defer_present", tf != null && tf.body != null, "tryDefer body present");
				if (tf != null && tf.body != null) {
					var hasTagCheck = exprHasPredicate(tf.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EEnumIndex(_): true; default: false; };
					});
					var hasParamExtract = exprHasPredicate(tf.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EEnumParameter(_, _, _, _): true; default: false; };
					});
					assertTrue("try_has_enum_index", hasTagCheck, "ETry emits EEnumIndex tag check");
					assertTrue("try_has_enum_param", hasParamExtract, "ETry emits EEnumParameter unwrap");
				}
		}
	}

	static function testSyncBinaryOps():Void {
		var src = [
			"pub fn inc(x: Int) -> Int { return x + 1 }",
			"pub fn ops(a: Int, b: Int) -> Int {",
			"  let p = a |> inc",
			"  let cmp = a <=> b",
			"  return cmp",
			"}",
			"pub fn coal(a: Int, b: Int) -> Int {",
			"  return a ?? b",
			"}"
		].join("\n");
		var res = checkAndLower(src, "binops_mod");
		assertTrue("binops_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "sync binary ops lower cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("binops_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var fn = findTopFn(prog, "ops");
				assertTrue("ops_fn_present", fn != null && fn.body != null, "ops fn present");
				if (fn != null && fn.body != null) {
					var hasArrow = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EBinOp(BOArrow, _, _): true; default: false; };
					});
					var hasPipeCall = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case ECall(_, args): args.length == 1; default: false; };
					});
					assertTrue("no_boarrow_emitted", !hasArrow, "OpPipe/OpSpaceship never emit BOArrow");
					assertTrue("pipe_lowers_to_call", hasPipeCall, "OpPipe lowers to ECall");
				}
				var cf = findTopFn(prog, "coal");
				if (cf != null && cf.body != null) {
					var hasArrowC = exprHasPredicate(cf.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EBinOp(BOArrow, _, _): true; default: false; };
					});
					assertTrue("no_boarrow_coalesce", !hasArrowC, "OpNullCoalesce never emits BOArrow");
				}
		}
	}

	static function testMatchBindingsGuardsAndJoinType():Void {
		var src = [
			"pub enum Msg {",
			"  Val(Int)",
			"  Empty",
			"}",
			"pub fn handle(m: Msg) -> Int {",
			"  return match m {",
			"    Msg.Val(x) if x > 0 => x",
			"    Msg.Val(x) => 0",
			"    Msg.Empty => -1",
			"  }",
			"}"
		].join("\n");
		var res = checkAndLower(src, "match_mod");
		assertTrue("match_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "EMatch lowers cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("match_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var fn = findTopFn(prog, "handle");
				assertTrue("match_fn_present", fn != null && fn.body != null, "handle fn present");
				if (fn != null && fn.body != null) {
					var hasParam = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EEnumParameter(_, _, "Val", 0): true; default: false; };
					});
					var hasGuardIf = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EIf(_, _, null): true; default: false; };
					});
					var hasFakeArm = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EConst(ICString(s)): s.substr(0, 5) == "_arm_"; default: false; };
					});
					var hasMatchInt = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) {
							case ESwitch(_, _, _, _), EIf(_, _, _), EBlock(_):
								switch (e.ty) { case TInt(32): true; default: false; };
							default: false;
						};
					});
					assertTrue("match_enum_param", hasParam, "EMatch emits EEnumParameter for Val payload");
					assertTrue("match_guard_if", hasGuardIf, "EMatch emits EIf for arm guard");
					assertTrue("match_no_fake_arm", !hasFakeArm, "EMatch has no _arm_ fallback string");
					assertTrue("match_joined_type", hasMatchInt, "EMatch joins arm IrType to TInt(32)");
				}
		}
	}

	static function testImplDeclLowering():Void {
		var src = [
			"pub interface Show {",
			"  fn show(self) -> String",
			"}",
			"pub record Item {",
			"  pub id: Int",
			"}",
			"impl Show for Item {",
			"  fn show(self) -> String {",
			"    return \"item\"",
			"  }",
			"}"
		].join("\n");
		var res = checkAndLower(src, "impl_mod");
		assertTrue("impl_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "DImpl module lowers cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("impl_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var foundImpl = false;
				var mi = 0;
				while (mi < prog.modules.length) {
					var di = 0;
					while (di < prog.modules[mi].decls.length) {
						switch (prog.modules[mi].decls[di]) {
							case IDClass(cls):
								switch (cls.classKind) {
									case CKExtension:
										var hasImplIface = false;
										var mi = 0;
										while (mi < cls.meta.length) {
											if (cls.meta[mi].name == BirMeta.IMPL_IFACE) {
												hasImplIface = true;
											}
											mi = mi + 1;
										}
										foundImpl = cls.fields.length == 1 && hasImplIface;
									default:
								}
							default:
						}
						di = di + 1;
					}
					mi = mi + 1;
				}
				assertTrue("impl_emitted_ckextension", foundImpl, "DImpl emitted as CKExtension with method and interface");
		}
	}

	static function testLetElseAndFor():Void {
		var src = [
			"pub enum Option<T> {",
			"  Some(T)",
			"  None",
			"}",
			"pub fn letElseFn(o: Option<Int>) -> Int {",
			"  let Option.Some(v) = o else { return 0 }",
			"  return v",
			"}",
			"pub fn sumInclusive(n: Int) -> Int {",
			"  var s: Int = 0",
			"  for i in 0..=n {",
			"    s = s + i",
			"  }",
			"  return s",
			"}"
		].join("\n");
		var res = checkAndLower(src, "letfor_mod");
		assertTrue("letfor_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "let-else and for..= lower cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("letfor_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var lf = findTopFn(prog, "letElseFn");
				if (lf != null && lf.body != null) {
					var hasCondElse = exprHasPredicate(lf.body, function(e:IrExpr):Bool {
						return switch (e.kind) {
							case EIf(_, t, null): exprContainsMeta(t, BirMeta.LET_ELSE);
							default: false;
						};
					});
					assertTrue("let_else_conditional", hasCondElse, "SLet let-else guarded by EIf");
				}
				var sf = findTopFn(prog, "sumInclusive");
				if (sf != null && sf.body != null) {
					var hasIncBound = exprHasPredicate(sf.body, function(e:IrExpr):Bool {
						return switch (e.kind) {
							case ERangeFor(_, _, endExpr, _):
								switch (endExpr.kind) { case EBinOp(BOAdd, _, _): true; default: false; };
							default: false;
						};
					});
					assertTrue("for_range_eq_inclusive", hasIncBound, "SFor ..= emits end + 1 upper bound");
				}
		}
	}

	static function testCharMapAndIntLiterals():Void {
		var src = [
			"pub fn literals() -> Int {",
			"  let c: Char = 'A'",
			"  let big: Int64 = 1_000_000i64",
			"  let hx: Int = 0xFF_00",
			"  let bn: Int = 0b1010_0101",
			"  return hx + bn",
			"}"
		].join("\n");
		var res = checkAndLower(src, "lit_mod");
		assertTrue("lit_ok", res != null && switch (res) { case Ok(_): true; default: false; }, "literals lower cleanly");
		if (res == null) return;
		switch (res) {
			case Err(errs):
				assertTrue("lit_no_errs", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
			case Ok(prog):
				var fn = findTopFn(prog, "literals");
				if (fn != null && fn.body != null) {
					var hasCharCode = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EConst(ICInt(65)): true; default: false; };
					});
					var hasMillion = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EConst(ICInt(1000000)): true; default: false; };
					});
					var hasHex = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EConst(ICInt(65280)): true; default: false; };
					});
					var hasBin = exprHasPredicate(fn.body, function(e:IrExpr):Bool {
						return switch (e.kind) { case EConst(ICInt(165)): true; default: false; };
					});
					assertTrue("char_icint_65", hasCharCode, "EChar 'A' emits ICInt(65)");
					assertTrue("int_underscore_i64", hasMillion, "1_000_000i64 emits ICInt(1000000)");
					assertTrue("int_hex_underscore", hasHex, "0xFF_00 emits ICInt(65280)");
					assertTrue("int_bin_underscore", hasBin, "0b1010_0101 emits ICInt(165)");
				}
		}
		// Computed EMap key preservation via AST helper
		var sp:Span = { file: "map.beep", start: 0, end: 1, line: 1, col: 1 };
		var mapExpr:Expr = EMap([{ key: EInt("42", SNone, sp), value: EString("answer", false, sp) }], sp);
		var mapRes = lowerAsyncExprAst(mapExpr, "map_mod");
		assertTrue("map_ok", mapRes != null && switch (mapRes) { case Ok(_): true; default: false; }, "computed EMap lowers cleanly");
		if (mapRes != null) {
			switch (mapRes) {
				case Ok(prog):
					var mf = findTopFn(prog, "f");
					if (mf != null && mf.body != null) {
						var hasMapKey = exprHasPredicate(mf.body, function(e:IrExpr):Bool {
							return switch (e.kind) { case EConst(ICInt(42)): true; default: false; };
						});
						assertTrue("map_preserves_int_key", hasMapKey, "EMap preserves integer key 42");
					}
				case Err(_):
			}
		}
	}

	static function testRealSyncTrywrites():Void {
		var files = [
			"30-dual-target-core.beep",
			"31-cow-gc-hotloop.beep",
			"32-result-escape-lowering.beep",
			"38-decimal-and-float-policy.beep"
		];
		var i = 0;
		while (i < files.length) {
			var fname = files[i];
			var path = BeepTestPaths.resolveRepoPath("packages/beep/trywrites/" + fname);
			var src = switch (Fs.readText(path)) {
				case Ok(text): text;
				case Err(_):
					assertTrue("trywrite_read_" + fname, false, "failed to read " + path);
					"";
			};
			if (src.length == 0) {
				i = i + 1;
				continue;
			}
			var modName = "tw_" + Std.string(i);
			var mod = parseMod(src, path);
			if (mod != null) {
				var inputs:Array<ModuleInput> = [{
					file: path,
					packageName: modName,
					moduleName: modName,
					ast: mod
				}];
				if (fname == "38-decimal-and-float-policy.beep") {
					var decMod = parseMod("pub record Decimal { pub raw: Int }\npub fn d(v: Int) -> Decimal { return Decimal { raw: v } }", "std/decimal.beep");
					var timeMod = parseMod("pub record Duration { pub raw: Int }\npub fn ms(v: Int) -> Duration { return Duration { raw: v } }", "std/time.beep");
					var typedModAst = parseMod("pub record Float32Array { pub length: Int }\npub record Int32Array { pub length: Int }", "std/typed.beep");
					if (decMod != null) inputs.push({ file: "std/decimal.beep", packageName: "std", moduleName: "std.decimal", ast: decMod });
					if (timeMod != null) inputs.push({ file: "std/time.beep", packageName: "std", moduleName: "std.time", ast: timeMod });
					if (typedModAst != null) inputs.push({ file: "std/typed.beep", packageName: "std", moduleName: "std.typed", ast: typedModAst });
				}
				switch (TyperSymbols.build(inputs)) {
					case Err(errs):
						assertTrue("trywrite_sym_" + fname, false, errs.length > 0 ? errs[0].message : "sym err");
					case Ok(syms):
						switch (Typer.typeCheck(syms)) {
							case Err(errs):
								assertTrue("trywrite_typecheck_" + fname, false, errs.length > 0 ? Typer.formatError(errs[0]) : "typer err");
							case Ok(typed):
								switch (TyperLowerSync.lowerProgram(syms, typed)) {
									case Err(errs):
										assertTrue("trywrite_lower_" + fname, false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "lower err");
									case Ok(prog):
										switch (BirVerify.verifyProgram(prog)) {
											case Err(msg):
												assertTrue("trywrite_verify_" + fname, false, msg);
											case Ok(_):
												assertTrue("trywrite_e2e_" + fname, true, "parsed+typed+lowered+verified");
										}
								}
						}
				}
			}
			i = i + 1;
		}
	}

	static function verifyOk(prog:IrProgram):Bool {
		return switch (BirVerify.verifyProgram(prog)) {
			case Ok(_): true;
			case Err(_): false;
		};
	}

	static function testQcRound2Regressions():Void {
		// 1. EMatch guard sees bound pattern variable AND falls through to second arm on same variant tag
		var matchGuardSrc = "enum Val { Num(Int) }\nfn f(v: Val) -> Int {\n  return match v {\n    Val.Num(x) if x > 10 => x,\n    Val.Num(y) => y,\n  }\n}";
		var res1 = checkAndLower(matchGuardSrc, "qc2_match_guard");
		if (res1 != null) {
			switch (res1) {
				case Err(errs):
					assertTrue("qc2_match_guard_ok", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
				case Ok(prog):
					assertTrue("qc2_match_guard_verify", verifyOk(prog), "BirVerify passes for guarded duplicate-tag enum match");
					var fn = findTopFn(prog, "f");
					var hasIfChain = fn != null && fn.body != null && exprContainsIf(fn.body);
					assertTrue("qc2_match_guard_uses_if_chain", hasIfChain, "guarded duplicate-tag match lowers to if/else chain");
					var bindingBeforeGuard = fn != null && fn.body != null && exprHasVarBeforeIf(fn.body);
					assertTrue("qc2_match_guard_binds_before_guard", bindingBeforeGuard, "pattern binding emitted before guard EIf");
			}
		}

		// 2. EMatch nested literal/variant cond is emitted (not discarded)
		var nestedSrc = "enum Opt { Some(Int), None }\nfn g(o: Opt) -> Int {\n  return match o {\n    Opt.Some(1) => 100,\n    _ => 0,\n  }\n}";
		var res2 = checkAndLower(nestedSrc, "qc2_nested_match");
		if (res2 != null) {
			switch (res2) {
				case Err(errs):
					assertTrue("qc2_nested_match_ok", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
				case Ok(prog):
					assertTrue("qc2_nested_match_verify", verifyOk(prog), "BirVerify passes for nested literal variant match");
					var fn = findTopFn(prog, "g");
					assertTrue("qc2_nested_match_has_eq_cond", fn != null && fn.body != null && exprHasIntConst(fn.body, 1), "nested literal condition 1 preserved");
			}
		}

		// 3. EMatch PTuple/PRecord branches conditionally
		var recSrc = "fn h(p: (Int, Int)) -> Int {\n  return match p {\n    (1, y) => y,\n    (x, y) => x + y,\n  }\n}";
		var res3 = checkAndLower(recSrc, "qc2_rec_match");
		if (res3 != null) {
			switch (res3) {
				case Err(errs):
					assertTrue("qc2_rec_match_ok", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
				case Ok(prog):
					assertTrue("qc2_rec_match_verify", verifyOk(prog), "BirVerify passes for PTuple match");
					var fn = findTopFn(prog, "h");
					assertTrue("qc2_rec_match_branches", fn != null && fn.body != null && exprContainsIf(fn.body), "PTuple match emits conditional branch");
			}
		}

		// 4. BirMeta.PANIC_ARITH metadata emitted on +, -, *, /, %
		var arithSrc = "fn a(x: Int, y: Int) -> Int { return x + y - x * y / (y + 1) % 3 }";
		var res4 = checkAndLower(arithSrc, "qc2_panic_arith");
		if (res4 != null) {
			switch (res4) {
				case Err(errs):
					assertTrue("qc2_panic_arith_ok", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
				case Ok(prog):
					assertTrue("qc2_panic_arith_verify", verifyOk(prog), "BirVerify passes for panic_arith metadata");
					var fn = findTopFn(prog, "a");
					assertTrue("qc2_panic_arith_meta", fn != null && fn.body != null && countMeta(fn.body, BirMeta.PANIC_ARITH) >= 5, "BirMeta.PANIC_ARITH emitted on +, -, *, /, %");
			}
		}

		// 5. 64-bit integer literal preserves full literal in BirMeta.INT64_LIT with TInt(64)
		var i64Src = "fn big() -> Int64 { return 9007199254740993i64 }";
		var res5 = checkAndLower(i64Src, "qc2_int64_lit");
		if (res5 != null) {
			switch (res5) {
				case Err(errs):
					assertTrue("qc2_int64_lit_ok", false, errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err");
				case Ok(prog):
					assertTrue("qc2_int64_lit_verify", verifyOk(prog), "BirVerify passes for BirMeta.INT64_LIT");
					var fn = findTopFn(prog, "big");
					var metaVal = fn != null && fn.body != null ? findMetaParam(fn.body, BirMeta.INT64_LIT) : null;
					assertTrue("qc2_int64_lit_exact", metaVal == "9007199254740993", "BirMeta.INT64_LIT preserves exact 64-bit literal");
			}
		}
	}

	static function exprContainsIf(e:IrExpr):Bool {
		return switch (e.kind) {
			case EIf(_, _, _): true;
			case EBlock(es):
				var i = 0;
				while (i < es.length) {
					if (exprContainsIf(es[i])) return true;
					i = i + 1;
				}
				false;
			case EReturn(v): v != null && exprContainsIf(v);
			case EVar(_, init): init != null && exprContainsIf(init);
			case EMeta(_, inner): exprContainsIf(inner);
			default: false;
		};
	}

	static function exprHasVarBeforeIf(e:IrExpr):Bool {
		return switch (e.kind) {
			case EBlock(es):
				var sawVar = false;
				var i = 0;
				while (i < es.length) {
					switch (es[i].kind) {
						case EVar(_, _): sawVar = true;
						case EIf(_, t, f):
							if (sawVar) return true;
							if (exprHasVarBeforeIf(t)) return true;
							if (f != null && exprHasVarBeforeIf(f)) return true;
						default:
							if (exprHasVarBeforeIf(es[i])) return true;
					}
					i = i + 1;
				}
				false;
			case EIf(_, t, f):
				exprHasVarBeforeIf(t) || (f != null && exprHasVarBeforeIf(f));
			case EReturn(v): v != null && exprHasVarBeforeIf(v);
			case EMeta(_, inner): exprHasVarBeforeIf(inner);
			default: false;
		};
	}

	static function exprHasIntConst(e:IrExpr, target:Int):Bool {
		return switch (e.kind) {
			case EConst(ICInt(v)): v == target;
			case EBinOp(_, l, r): exprHasIntConst(l, target) || exprHasIntConst(r, target);
			case EBlock(es):
				var i = 0;
				while (i < es.length) {
					if (exprHasIntConst(es[i], target)) return true;
					i = i + 1;
				}
				false;
			case EIf(c, t, f): exprHasIntConst(c, target) || exprHasIntConst(t, target) || (f != null && exprHasIntConst(f, target));
			case EReturn(v): v != null && exprHasIntConst(v, target);
			case EVar(_, init): init != null && exprHasIntConst(init, target);
			case EMeta(_, inner): exprHasIntConst(inner, target);
			default: false;
		};
	}

	static function countMeta(e:IrExpr, name:String):Int {
		var c = 0;
		switch (e.kind) {
			case EMeta(m, inner):
				if (m.name == name) c = c + 1;
				c = c + countMeta(inner, name);
			case EBinOp(_, l, r):
				c = c + countMeta(l, name) + countMeta(r, name);
			case EBlock(es):
				var i = 0;
				while (i < es.length) {
					c = c + countMeta(es[i], name);
					i = i + 1;
				}
			case EIf(cond, t, f):
				c = c + countMeta(cond, name) + countMeta(t, name);
				if (f != null) c = c + countMeta(f, name);
			case EReturn(v):
				if (v != null) c = c + countMeta(v, name);
			case EVar(_, init):
				if (init != null) c = c + countMeta(init, name);
			case ECall(callee, args):
				c = c + countMeta(callee, name);
				var i = 0;
				while (i < args.length) {
					c = c + countMeta(args[i], name);
					i = i + 1;
				}
			default:
		}
		return c;
	}

	static function findMetaParam(e:IrExpr, name:String):Null<String> {
		return switch (e.kind) {
			case EMeta(m, inner):
				if (m.name == name && m.params.length > 0) m.params[0] else findMetaParam(inner, name);
			case EBlock(es):
				var i = 0;
				while (i < es.length) {
					var r = findMetaParam(es[i], name);
					if (r != null) return r;
					i = i + 1;
				}
				null;
			case EReturn(v): v != null ? findMetaParam(v, name) : null;
			case EVar(_, init): init != null ? findMetaParam(init, name) : null;
			default: null;
		};
	}

	static function testRm16aTypeExprLowering():Void {
		// Positive: TyPlus on anonymous records, TyCall keys(...), TyMatch
		var posSrc = [
			"record User { id: Int, name: String }",
			"pub type ExtAnon = { a: Int } + { b: String }",
			"pub type UserKeys = keys(User)",
			"pub type MatchRes = match Int { Int => Bool, _ => String }",
			"pub fn ok(k: keys(User)) -> Int { return 1 }"
		].join("\n");
		var posRes = checkAndLower(posSrc, "type_expr_pos");
		assertTrue("type_expr pos lowers", posRes != null, "checkAndLower returned null");
		if (posRes != null) {
			switch (posRes) {
				case Err(errs):
					assertTrue("type_expr pos succeeds", false, TyperLowerSync.formatError(errs[0]));
				case Ok(prog):
					var foundAnon = false;
					var foundKeys = false;
					var foundMatch = false;
					var mi = 0;
					while (mi < prog.modules.length) {
						var m = prog.modules[mi];
						var di = 0;
						while (di < m.decls.length) {
							switch (m.decls[di]) {
								case IDTypedef(td):
									if (td.name == "ExtAnon") {
										switch (td.target) {
											case TAnon(_, fs): foundAnon = fs.length == 2;
											default:
										}
									} else if (td.name == "UserKeys") {
										switch (td.target) {
											case TString, TClass("Array", [TString]), TClass("Union", _): foundKeys = true;
											default:
										}
									} else if (td.name == "MatchRes") {
										switch (td.target) {
											case TBool: foundMatch = true;
											default:
										}
									}
								default:
							}
							di = di + 1;
						}
						mi = mi + 1;
					}
					var okFn = findTopFn(prog, "ok");
					var okParamIsKeys = okFn != null && okFn.args.length == 1 && (switch (okFn.args[0].ty) {
						case TString, TClass("Array", [TString]), TClass("Union", _): true;
						default: false;
					});
					assertTrue("type_expr TyPlus anon merges both fields", foundAnon, "ExtAnon not 2-field TAnon");
					assertTrue("type_expr TyCall keys() lowers via TypeVm", foundKeys && okParamIsKeys, "UserKeys/ok(k: keys(User)) did not lower");
					assertTrue("type_expr TyMatch evaluates via TypeVm", foundMatch, "MatchRes not Bool");
			}
		}

		// Negative: TyPlus with missing SynRecord must emit LSLoweringError
		var negPlusSrc = [
			"record A { x: Int }",
			"pub fn f(p: A + { y: String }) -> Int { return 0 }"
		].join("\n");
		var negPlusRes = checkAndLower(negPlusSrc, "type_expr_neg_plus");
		if (negPlusRes != null) {
			switch (negPlusRes) {
				case Ok(_):
					assertTrue("type_expr TyPlus missing SynRecord errors", false, "expected LSLoweringError");
				case Err(errs):
					assertTrue("type_expr TyPlus missing SynRecord errors", errs.length > 0 && errs[0].code == LSLoweringError, "unexpected error: " + TyperLowerSync.formatError(errs[0]));
			}
		}

		// Negative: TyMinus with missing SynRecord must emit LSLoweringError
		var negMinusSrc = [
			"record Full { a: Int, b: String, c: Bool }",
			"pub fn g(p: Full - { c }) -> Int { return 0 }"
		].join("\n");
		var negMinusRes = checkAndLower(negMinusSrc, "type_expr_neg_minus");
		if (negMinusRes != null) {
			switch (negMinusRes) {
				case Ok(_):
					assertTrue("type_expr TyMinus missing SynRecord errors", false, "expected LSLoweringError");
				case Err(errs):
					assertTrue("type_expr TyMinus missing SynRecord errors", errs.length > 0 && errs[0].code == LSLoweringError, "unexpected error: " + TyperLowerSync.formatError(errs[0]));
			}
		}
	}

	static function testLowerSyncSoundnessRegressions():Void {
		// TyUnion preserves both branches as TClass("Union", [Int, String])
		var unionSrc = [
			"pub fn take_union(x: Int | String) -> Int { return 0 }"
		].join("\n");
		var unionRes = checkAndLower(unionSrc, "ls_union");
		if (unionRes != null) {
			switch (unionRes) {
				case Ok(prog):
					var f = findTopFn(prog, "take_union");
					var okUnion = false;
					if (f != null && f.args.length == 1) {
						switch (f.args[0].ty) {
							case TClass("Union", [TInt(32), TString]): okUnion = true;
							case _:
						}
					}
					assertTrue("tyunion_preserves_right_branch", okUnion, "expected Union<Int32, String>");
				case Err(errs):
					assertTrue("tyunion_preserves_right_branch", false, TyperLowerSync.formatError(errs[0]));
			}
		}

		// UInt / UInt8 / UInt16 / UInt32 / UInt64 preserve signedness as TAbstract
		var uintSrc = [
			"pub fn u_types(a: UInt, b: UInt8, c: UInt16, d: UInt32, e: UInt64, s: Int) -> UInt { return a }"
		].join("\n");
		var uintRes = checkAndLower(uintSrc, "ls_uint");
		if (uintRes != null) {
			switch (uintRes) {
				case Ok(prog):
					var f = findTopFn(prog, "u_types");
					var okU = false;
					if (f != null && f.args.length == 6) {
						var a0 = switch (f.args[0].ty) { case TAbstract("UInt32", [], TInt(32)): true; case _: false; };
						var a1 = switch (f.args[1].ty) { case TAbstract("UInt8", [], TInt(8)): true; case _: false; };
						var a2 = switch (f.args[2].ty) { case TAbstract("UInt16", [], TInt(16)): true; case _: false; };
						var a3 = switch (f.args[3].ty) { case TAbstract("UInt32", [], TInt(32)): true; case _: false; };
						var a4 = switch (f.args[4].ty) { case TAbstract("UInt64", [], TInt(64)): true; case _: false; };
						var a5 = switch (f.args[5].ty) { case TInt(32): true; case _: false; };
						var rt = switch (f.retTy) { case TAbstract("UInt32", [], TInt(32)): true; case _: false; };
						okU = a0 && a1 && a2 && a3 && a4 && a5 && rt;
					}
					assertTrue("uint_signedness_preserved", okU, "expected TAbstract UInt* and TInt(32) for Int");
				case Err(errs):
					assertTrue("uint_signedness_preserved", false, TyperLowerSync.formatError(errs[0]));
			}
		}

		// Unresolved generic TyPlus / TyMinus must be rejected (Typer TEInvalidAnnotation or LowerSync LSLoweringError)
		var genPlusSrc = [
			"record Extra { b: Int }",
			"pub fn bad_plus<T>(x: T + Extra) -> Int { return 0 }"
		].join("\n");
		var gpMod = parseMod(genPlusSrc, "ls_gen_plus.beep");
		if (gpMod != null) {
			var gpSym = TyperSymbols.build([{ file: "ls_gen_plus.beep", packageName: "ls_gen_plus", moduleName: "ls_gen_plus", ast: gpMod }]);
			switch (gpSym) {
				case Err(e):
					assertTrue("generic_typlus_rejected", false, "unexpected symbols err: " + (e.length > 0 ? e[0].message : ""));
				case Ok(syms):
					switch (Typer.typeCheck(syms)) {
						case Err(errs):
							assertTrue("generic_typlus_rejected", errs.length > 0 && errs[0].kind == TEInvalidAnnotation, "unexpected typer err: " + Typer.formatError(errs[0]));
						case Ok(typed):
							switch (TyperLowerSync.lowerProgram(syms, typed, null)) {
								case Ok(_): assertTrue("generic_typlus_rejected", false, "expected error for generic TyPlus");
								case Err(errs): assertTrue("generic_typlus_rejected", errs.length > 0 && errs[0].code == LSLoweringError, "unexpected error: " + TyperLowerSync.formatError(errs[0]));
							}
					}
			}
		}

		var genMinusSrc = [
			"pub fn bad_minus<T>(x: T - { a }) -> Int { return 0 }"
		].join("\n");
		var gmMod = parseMod(genMinusSrc, "ls_gen_minus.beep");
		if (gmMod != null) {
			var gmSym = TyperSymbols.build([{ file: "ls_gen_minus.beep", packageName: "ls_gen_minus", moduleName: "ls_gen_minus", ast: gmMod }]);
			switch (gmSym) {
				case Err(e):
					assertTrue("generic_tyminus_rejected", false, "unexpected symbols err: " + (e.length > 0 ? e[0].message : ""));
				case Ok(syms):
					switch (Typer.typeCheck(syms)) {
						case Err(errs):
							assertTrue("generic_tyminus_rejected", errs.length > 0 && errs[0].kind == TEInvalidAnnotation, "unexpected typer err: " + Typer.formatError(errs[0]));
						case Ok(typed):
							switch (TyperLowerSync.lowerProgram(syms, typed, null)) {
								case Ok(_): assertTrue("generic_tyminus_rejected", false, "expected error for generic TyMinus");
								case Err(errs): assertTrue("generic_tyminus_rejected", errs.length > 0 && errs[0].code == LSLoweringError, "unexpected error: " + TyperLowerSync.formatError(errs[0]));
							}
					}
			}
		}

		// Perceus recurses into match/switch arms for non-copy locals
		var matchDropSrc = [
			"record Box { label: String }",
			"pub fn drop_in_match(flag: Int, b: Box) -> Int {",
			"  match flag {",
			"    0 => {",
			"      let localBox = Box { label: b.label }",
			"      return 1",
			"    }",
			"    _ => { return 2 }",
			"  }",
			"}"
		].join("\n");
		var matchDropRes = checkAndLower(matchDropSrc, "ls_match_drop");
		if (matchDropRes != null) {
			switch (matchDropRes) {
				case Ok(prog):
					var f = findTopFn(prog, "drop_in_match");
					assertTrue("match_perceus_lowers_ok", f != null && f.body != null, "expected lowered drop_in_match");
					if (f != null && f.body != null) {
						assertTrue("match_perceus_has_drop_local", exprContainsMeta(f.body, BirMeta.DROP_LOCAL), "expected drop_local inside match arm");
					}
				case Err(errs):
					assertTrue("match_perceus_lowers_ok", false, TyperLowerSync.formatError(errs[0]));
			}
		}

		// Closure with defer runs defer on normal exit
		var closDeferSrc = [
			"pub fn run_cleanup() -> Int { return 0 }",
			"pub fn make_clos() -> Int {",
			"  let f = fn(x: Int) -> Int {",
			"    defer run_cleanup()",
			"    let y = x + 1",
			"    y",
			"  }",
			"  return f(41)",
			"}"
		].join("\n");
		var closDeferRes = checkAndLower(closDeferSrc, "ls_clos_defer");
		if (closDeferRes != null) {
			switch (closDeferRes) {
				case Ok(prog):
					var f = findTopFn(prog, "make_clos");
					assertTrue("closure_defer_lowers_ok", f != null && f.body != null, "expected lowered make_clos");
				case Err(errs):
					assertTrue("closure_defer_lowers_ok", false, TyperLowerSync.formatError(errs[0]));
			}
		}

		// Nominal return type preserved inside Option<T> and Result<T, E>
		var nomRetSrc = [
			"record User { name: String }",
			"pub fn find_user(u: User) -> Option<User> {",
			"  return Some(u)",
			"}"
		].join("\n");
		var nomRetRes = checkAndLower(nomRetSrc, "ls_nom_ret");
		if (nomRetRes != null) {
			switch (nomRetRes) {
				case Ok(prog):
					var f = findTopFn(prog, "find_user");
					var okNom = false;
					if (f != null) {
						switch (f.retTy) {
							case TEnum("Option", [TClass(cn, [])]) if (cn == "User" || StringTools.endsWith(cn, ".User")):
								okNom = true;
							case _:
						}
					}
					assertTrue("nominal_ret_option_user", okNom, "expected Option<User> nominal return type");
				case Err(errs):
					assertTrue("nominal_ret_option_user", false, TyperLowerSync.formatError(errs[0]));
			}
		}
	}

	static function testOkOrMapErrAndUnknownField():Void {
		// Option.okOr preserves the concrete error type (String)
		var okOrSrc = [
			"pub fn opt_to_res(x: Option<Int>) -> Result<Int, String> {",
			"  return x.okOr(\"missing\")",
			"}"
		].join("\n");
		switch (checkAndLower(okOrSrc, "ls_ok_or_err")) {
			case Ok(prog):
				var f = findTopFn(prog, "opt_to_res");
				assertTrue("okor_fn_exists", f != null && f.body != null, "expected lowered opt_to_res");
				if (f != null && f.body != null) {
					var okOrTyOk = false;
					var calleeTyOk = false;
					function scanOkOr(e:IrExpr):Void {
						if (e == null) return;
						switch (e.kind) {
							case ECall(c, _) if (switch (c.kind) { case EField(_, "okOr", false): true; default: false; }):
								switch (e.ty) {
									case TEnum("Result" | "std.Result", [TInt(32), TString]): okOrTyOk = true;
									default:
								}
								switch (c.ty) {
									case TFn([p], TEnum("Result" | "std.Result", [TInt(32), TString])) if (p.ty == TString): calleeTyOk = true;
									default:
								}
							case EBlock(ss): for (s in ss) scanOkOr(s);
							case EReturn(v) if (v != null): scanOkOr(v);
							default:
						}
					}
					scanOkOr(f.body);
					assertTrue("okor_preserves_err_type", okOrTyOk, "expected Result<Int, String> return type on okOr call");
					assertTrue("okor_callee_preserves_err_type", calleeTyOk, "expected okOr callee arg and return err type to be String");
				}
			case Err(errs):
				assertTrue("okor_lowers_ok", false, TyperLowerSync.formatError(errs[0]));
		}

		// Result.mapErr preserves input and output error types (String -> Int)
		var mapErrSrc = [
			"pub fn remap_err(r: Result<Int, String>) -> Result<Int, Int> {",
			"  return r.mapErr(fn(e: String) -> Int { return 42 })",
			"}"
		].join("\n");
		switch (checkAndLower(mapErrSrc, "ls_map_err")) {
			case Ok(prog):
				var f = findTopFn(prog, "remap_err");
				assertTrue("maperr_fn_exists", f != null && f.body != null, "expected lowered remap_err");
				if (f != null && f.body != null) {
					var mapErrTyOk = false;
					var mapErrCalleeOk = false;
					function scanMapErr(e:IrExpr):Void {
						if (e == null) return;
						switch (e.kind) {
							case ECall(c, _) if (switch (c.kind) { case EField(_, "mapErr", false): true; default: false; }):
								switch (e.ty) {
									case TEnum("Result" | "std.Result", [TInt(32), TInt(32)]): mapErrTyOk = true;
									default:
								}
								switch (c.ty) {
									case TFn([p], TEnum("Result" | "std.Result", [TInt(32), TInt(32)])):
										switch (p.ty) {
											case TFn([ep], TInt(32)) if (ep.ty == TString): mapErrCalleeOk = true;
											default:
										}
									default:
								}
							case EBlock(ss): for (s in ss) scanMapErr(s);
							case EReturn(v) if (v != null): scanMapErr(v);
							default:
						}
					}
					scanMapErr(f.body);
					assertTrue("maperr_preserves_err_type", mapErrTyOk, "expected Result<Int, Int> return type on mapErr call");
					assertTrue("maperr_callee_preserves_err_types", mapErrCalleeOk, "expected mapErr callee fn(String)->Int");
				}
			case Err(errs):
				assertTrue("maperr_lowers_ok", false, TyperLowerSync.formatError(errs[0]));
		}

		// Unknown field access on closed record emits diagnostic (Typer or LowerSync)
		var badFieldSrc = [
			"record Point { x: Int, y: Int }",
			"pub fn bad_access(p: Point) -> Int {",
			"  return p.missingField",
			"}"
		].join("\n");
		var bfMod = parseMod(badFieldSrc, "ls_bad_field.beep");
		if (bfMod != null) {
			switch (TyperSymbols.build([{ file: "ls_bad_field.beep", packageName: "ls_bad_field", moduleName: "ls_bad_field", ast: bfMod }])) {
				case Err(e):
					assertTrue("unknown_field_rejected", false, "unexpected symbols err: " + (e.length > 0 ? e[0].message : ""));
				case Ok(syms):
					switch (Typer.typeCheck(syms)) {
						case Err(errs):
							assertTrue("unknown_field_rejected", errs.length > 0, "expected error for unknown field");
						case Ok(typed):
							switch (TyperLowerSync.lowerProgram(syms, typed, null)) {
								case Ok(_): assertTrue("unknown_field_rejected", false, "expected LSLoweringError for unknown field");
								case Err(errs): assertTrue("unknown_field_rejected", errs.length > 0 && errs[0].code == LSLoweringError, "unexpected err: " + TyperLowerSync.formatError(errs[0]));
							}
					}
			}
		}
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testBasicSyncProgram();
		testDeferStackAndReturnLiveness();
		testFloatRolesAndDataTable();
		testResultPropagation();
		testOwnershipAndHostCaps();
		testAsyncRejections();
		testNegativeBirVerify();
		testDeferBreakContinueAndTry();
		testSyncBinaryOps();
		testMatchBindingsGuardsAndJoinType();
		testImplDeclLowering();
		testLetElseAndFor();
		testCharMapAndIntLiterals();
		testQcRound2Regressions();
		testRm16aTypeExprLowering();
		testLowerSyncSoundnessRegressions();
		testOkOrMapErrAndUnknownField();
		testRealSyncTrywrites();
		Console.log("TyperLowerSyncAssertTest: " + Std.string(passed) + " passed, " + Std.string(failed) + " failed");
	}

	@:test("TyperLowerSyncAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "TyperLowerSyncAssertTest failures");
		Test.ok(passed > 0, "TyperLowerSyncAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

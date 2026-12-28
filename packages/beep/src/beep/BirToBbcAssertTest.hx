package beep;

import bir.IrAst.IrClassDecl;
import bir.IrAst.IrClassKind;
import bir.IrAst.IrConst;
import bir.IrAst.IrExpr;
import bir.IrAst.IrField;
import bir.IrAst.IrFieldKind;
import bir.IrAst.IrFunc;
import bir.IrAst.IrSpan;
import bir.IrAst.IrVar;
import bir.IrModule.IrDataKind;
import bir.IrModule.IrDataTable;
import bir.IrModule.IrModule;
import bir.IrModule.IrProgram;
import bir.IrTypes.CapFlags;
import bir.IrTypes.DeclMetaFlags;
import bir.IrTypes.FloatRole;
import bir.IrTypes.ReprRole;
import bir.IrTypes.UseMode;
import std.Console;
import std.Fs;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BirToBbc;
import beep.Lexer;
import beep.Parser;
import beep.Typer;
import beep.TyperLowerSync;
import beep.TyperSymbols;
import beep.VmExec;
import beep.VmExecCtrl;
import beep.VmExecCtrl.VmSavedSlot;
import beep.VmLower;
import beep.VmMemory;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import haxe.io.Bytes;

/**
 * Positive and negative end-to-end tests for BirToBbc (bir.IrProgram -> .bbc).
 */
class BirToBbcAssertTest {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function assertTrue(name:String, cond:Bool, detail:String):Void {
		if (cond) {
			passed = passed + 1;
		} else {
			failed = failed + 1;
			Console.log("FAIL: " + name + " (" + detail + ")");
		}
	}

	static function zeroSpan():IrSpan {
		return {fileIdx: 0, start: 0, end: 0, line: 1, col: 1};
	}

	static function parseHelper(src:String, file:String):Null<ModuleDecl> {
		var lexRes = Lexer.tokenize(file, src);
		switch (lexRes) {
			case Ok(tokens):
				var parseRes = Parser.parse(tokens, file);
				switch (parseRes) {
					case Ok(m): return m;
					case Err(_): return null;
				}
			case Err(_):
				return null;
		}
	}

	static function compileSourceToBir(src:String, modName:String, ?dataTables:Array<IrDataTable>):Null<IrProgram> {
		var lexRes = Lexer.tokenize(modName + ".beep", src);
		var tokens:Null<Array<beep.Lexer.Token>> = null;
		switch (lexRes) {
			case Ok(t): tokens = t;
			case Err(e):
				failed = failed + 1;
				Console.log("FAIL: lex " + modName + ": " + e.message);
				return null;
		}
		if (tokens == null) return null;

		var parseRes = Parser.parse(tokens, modName + ".beep");
		var mod:Null<ModuleDecl> = null;
		switch (parseRes) {
			case Ok(m): mod = m;
			case Err(e):
				failed = failed + 1;
				Console.log("FAIL: parse " + modName + ": " + e.message);
				return null;
		}
		if (mod == null) return null;

		var inputs:Array<ModuleInput> = [{
			file: modName + ".beep",
			packageName: modName,
			moduleName: modName,
			ast: mod
		}];
		if (modName == "tw38") {
			var decSrc = "pub record Decimal { pub raw: Int }\npub fn d(v: Int) -> Decimal { return Decimal { raw: v } }";
			var timeSrc = "pub record Duration { pub raw: Int }\npub fn ms(v: Int) -> Duration { return Duration { raw: v } }";
			var typedSrc = "pub record Float32Array { pub length: Int }\npub record Int32Array { pub length: Int }";
			var decMod = parseHelper(decSrc, "std/decimal.beep");
			var timeMod = parseHelper(timeSrc, "std/time.beep");
			var typedMod = parseHelper(typedSrc, "std/typed.beep");
			if (decMod != null) inputs.push({file: "std/decimal.beep", packageName: "std", moduleName: "std.decimal", ast: decMod});
			if (timeMod != null) inputs.push({file: "std/time.beep", packageName: "std", moduleName: "std.time", ast: timeMod});
			if (typedMod != null) inputs.push({file: "std/typed.beep", packageName: "std", moduleName: "std.typed", ast: typedMod});
		}
		var symRes = TyperSymbols.build(inputs);
		var syms:Null<SymbolTable> = null;
		switch (symRes) {
			case Ok(s): syms = s;
			case Err(errs):
				failed = failed + 1;
				Console.log("FAIL: symbols " + modName + ": " + (errs.length > 0 ? errs[0].message : "err"));
				return null;
		}
		if (syms == null) return null;

		var tyRes = Typer.typeCheck(syms);
		var typed:Null<TypedProgram> = null;
		switch (tyRes) {
			case Ok(tp): typed = tp;
			case Err(errs):
				failed = failed + 1;
				Console.log("FAIL: typer " + modName + ": " + (errs.length > 0 ? Typer.formatError(errs[0]) : "err"));
				return null;
		}
		if (typed == null) return null;

		var lowRes = if (dataTables != null) {
			TyperLowerSync.lowerProgram(syms, typed, {dataTables: dataTables});
		} else {
			TyperLowerSync.lowerProgram(syms, typed);
		};
		switch (lowRes) {
			case Ok(prog): return prog;
			case Err(errs):
				failed = failed + 1;
				Console.log("FAIL: lower " + modName + ": " + (errs.length > 0 ? TyperLowerSync.formatError(errs[0]) : "err"));
				return null;
		}
	}

	static function roundTripVerify(name:String, src:String, modName:String, ?dataTables:Array<IrDataTable>):Void {
		var prog = compileSourceToBir(src, modName, dataTables);
		if (prog == null) return;

		var withRes = BirToBbc.emit(prog, {includeSmap: true});
		var withEmit:Null<BbcEmitResult> = null;
		switch (withRes) {
			case Ok(r): withEmit = r;
			case Err(e):
				assertTrue(name + " emit(smap)", false, e.code + ": " + e.message);
				return;
		}
		if (withEmit == null) return;

		var stripRes = BirToBbc.emit(prog, {includeSmap: false});
		var stripEmit:Null<BbcEmitResult> = null;
		switch (stripRes) {
			case Ok(r): stripEmit = r;
			case Err(e):
				assertTrue(name + " emit(strip)", false, e.code + ": " + e.message);
				return;
		}
		if (stripEmit == null) return;

		assertTrue(name + " sigHash stable across SMAP strip", withEmit.signatureHash == stripEmit.signatureHash, withEmit.signatureHash + " vs " + stripEmit.signatureHash);
		assertTrue(name + " bodyHash stable across SMAP strip", withEmit.bodyHash == stripEmit.bodyHash, withEmit.bodyHash + " vs " + stripEmit.bodyHash);
		assertTrue(name + " contentHash stable across SMAP strip", withEmit.contentHash == stripEmit.contentHash, withEmit.contentHash + " vs " + stripEmit.contentHash);
		assertTrue(name + " sigHash 32 hex chars", withEmit.signatureHash.length == 32, "len=" + withEmit.signatureHash.length);
		assertTrue(name + " contentHash 32 hex chars", withEmit.contentHash.length == 32, "len=" + withEmit.contentHash.length);

		var decWith = BbcReader.decode(withEmit.bytes);
		switch (decWith) {
			case Ok(dm):
				assertTrue(name + " decode(smap) hasSmap", dm.hasSmap, "expected hasSmap=true");
				assertTrue(name + " decode(smap) smapEntryCount>0", dm.smapEntryCount > 0, "smap=" + dm.smapEntryCount);
				assertTrue(name + " decode(smap) hash match", dm.signatureHash == withEmit.signatureHash && dm.bodyHash == withEmit.bodyHash && dm.contentHash == withEmit.contentHash, "hash mismatch");
				assertTrue(name + " decode(smap) decls>0", dm.metaDecls.length > 0, "decls=" + dm.metaDecls.length);
				if (dataTables != null && dataTables.length > 0) {
					assertTrue(name + " decode(smap) dataTableCount match", dm.dataTableCount == dataTables.length, "got=" + dm.dataTableCount);
					var hasData = false;
					var si = 0;
					while (si < dm.sections.length) {
						if (dm.sections[si].sectionId == BbcWriter.SEC_DATA) hasData = true;
						si = si + 1;
					}
					assertTrue(name + " decode(smap) has DATA section", hasData, "missing SEC_DATA");
				}
			case Err(e):
				assertTrue(name + " decode(smap)", false, e.code + ": " + e.message + " @" + e.offset);
		}

		var decStrip = BbcReader.decode(stripEmit.bytes);
		switch (decStrip) {
			case Ok(dm):
				assertTrue(name + " decode(strip) !hasSmap", !dm.hasSmap, "expected hasSmap=false");
				assertTrue(name + " decode(strip) hash match", dm.signatureHash == stripEmit.signatureHash && dm.contentHash == stripEmit.contentHash, "hash mismatch");
			case Err(e):
				assertTrue(name + " decode(strip)", false, e.code + ": " + e.message + " @" + e.offset);
		}
	}

	static function execVmSlot(name:String, bbc:Bytes, fnName:String, args:Array<VmSavedSlot>):Null<VmSavedSlot> {
		var dm = switch (BbcReader.decode(bbc)) {
			case Ok(m): m;
			case Err(e):
				assertTrue(name, false, "decode: " + e.code + ": " + e.message);
				return null;
		};
		var fnIdx = -1;
		var i = 0;
		while (i < dm.functions.length) {
			if (dm.functions[i].name == fnName) {
				fnIdx = i;
				break;
			}
			i = i + 1;
		}
		if (fnIdx < 0) {
			assertTrue(name, false, "function not found: " + fnName);
			return null;
		}
		var flatMod = switch (VmLower.lowerModule(dm, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(fm): fm;
			case Err(e):
				assertTrue(name, false, "lower: " + e.message);
				return null;
		};
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(e):
				assertTrue(name, false, "cfg: " + e.message);
				return null;
		};
		var meter = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig())) {
			case Ok(m): m;
			case Err(e):
				assertTrue(name, false, "meter: " + e.message);
				return null;
		};
		var mem = new VmPagedMemory(cfg);
		var heap = new VmSlabHeap(mem);
		var locals = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		var ai = 0;
		while (ai < args.length) {
			var a = args[ai];
			if (a.tag == VmMemory.TAG_I32) {
				locals.pushI32(a.lo);
			} else if (a.tag == VmMemory.TAG_F64) {
				locals.pushF64(a.f64);
			}
			ai = ai + 1;
		}
		return switch (VmExec.execModuleEx(flatMod, fnIdx, cfg, meter, heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES)) {
			case Ok(res):
				VmExecCtrl.popSaved(res.slots);
			case Err(e):
				assertTrue(name, false, VmExec.errorCodeName(e.code) + ": " + e.message);
				null;
		};
	}

	static function mkI32(v:Int):VmSavedSlot {
		return { tag: VmMemory.TAG_I32, lo: v, hi: 0, f64: 0.0 };
	}

	static function mkF64(v:Float):VmSavedSlot {
		return { tag: VmMemory.TAG_F64, lo: 0, hi: 0, f64: v };
	}

	static function assertVmI32(name:String, bbc:Bytes, fnName:String, args:Array<VmSavedSlot>, expected:Int):Void {
		var top = execVmSlot(name, bbc, fnName, args);
		if (top == null) return;
		if (top.tag == VmMemory.TAG_I32) {
			assertTrue(name, top.lo == expected, "expected " + expected + ", got " + top.lo);
		} else {
			assertTrue(name, false, "expected I32(" + expected + "), got tag=" + top.tag);
		}
	}

	static function assertVmF64(name:String, bbc:Bytes, fnName:String, args:Array<VmSavedSlot>, expected:Float):Void {
		var top = execVmSlot(name, bbc, fnName, args);
		if (top == null) return;
		if (top.tag == VmMemory.TAG_F64) {
			var diff = top.f64 - expected;
			if (diff < 0) diff = -diff;
			assertTrue(name, diff < 0.0001, "expected " + expected + ", got " + top.f64);
		} else {
			assertTrue(name, false, "expected F64(" + expected + "), got tag=" + top.tag);
		}
	}

	static function testVmExecution():Void {
		var prog = compileSourceToBir("
record Counter {
  val: Int
}

pub fn add3(a: Int, b: Int, c: Int) -> Int {
  return a + b + c
}

pub fn call_add3(x: Int) -> Int {
  return add3(x, 10, 20)
}

pub fn rec_field_ops(start: Int) -> Int {
  let c = Counter { val: start }
  var v = c.val + 5
  v += 7
  return v
}

pub fn arr_index_ops() -> Int {
  var a = [10, 20, 30]
  a[1] = 25
  a[2] += 5
  return a[0] + a[1] + a[2]
}

pub fn while_break_continue(n: Int) -> Int {
  var total = 0
  var i = 0
  while i < n {
    i = i + 1
    if i == 3 {
      continue
    }
    if i == 7 {
      break
    }
    total = total + i
  }
  return total
}

pub fn for_sum(n: Int) -> Int {
  var total = 0
  for i in 0..n {
    if i == 2 {
      continue
    }
    total = total + i
  }
  return total
}

pub fn switch_val(x: Int) -> Int {
  return match x {
    1 => 100
    2 => 200
    _ => 999
  }
}
", "vm_exec");
		if (prog == null) return;
		var emitRes = BirToBbc.emit(prog, {includeSmap: true});
		var emitted:Null<BbcEmitResult> = null;
		switch (emitRes) {
			case Ok(r): emitted = r;
			case Err(e):
				assertTrue("vm_exec emit", false, e.code + ": " + e.message);
				return;
		}
		if (emitted == null) return;
		var bbc = emitted.bytes;

		var dmNN:Null<beep.BbcReader.BbcDecodedModule> = null;
		switch (BbcReader.decode(bbc)) {
			case Ok(dm):
				dmNN = dm;
				assertTrue("vm_exec decode ok", dm.functions.length >= 6, "fns=" + dm.functions.length);
			case Err(e):
				assertTrue("vm_exec decode", false, e.code + ": " + e.message);
				return;
		}
		if (dmNN == null) return;
		var dmExec:beep.BbcReader.BbcDecodedModule = dmNN;
		var resolveFnName = function(suffix:String):String {
			var i = 0;
			while (i < dmExec.functions.length) {
				var fn = dmExec.functions[i].name;
				if (fn.length >= suffix.length && fn.substring(fn.length - suffix.length, fn.length) == suffix) {
					return fn;
				}
				i = i + 1;
			}
			return suffix;
		};

		assertVmI32("vm multi-arg call", bbc, resolveFnName(".call_add3"), [mkI32(5)], 35);
		assertVmI32("vm record field_set + field_get + +=", bbc, resolveFnName(".rec_field_ops"), [mkI32(3)], 15);
		assertVmI32("vm array index_set + index_get + +=", bbc, resolveFnName(".arr_index_ops"), [], 70);
		assertVmI32("vm while break+continue", bbc, resolveFnName(".while_break_continue"), [mkI32(10)], 18);
		assertVmI32("vm for continue", bbc, resolveFnName(".for_sum"), [mkI32(5)], 8);
		assertVmI32("vm switch case 1", bbc, resolveFnName(".switch_val"), [mkI32(1)], 100);
		assertVmI32("vm switch case 2", bbc, resolveFnName(".switch_val"), [mkI32(2)], 200);
		assertVmI32("vm switch default", bbc, resolveFnName(".switch_val"), [mkI32(9)], 999);

		// Numeric casts via BIR ECast (Int -> Float64, Float64 -> Int)
		var intArg:IrVar = {id: 1, name: "x", ty: bir.IrTypes.IrType.TInt(32), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: zeroSpan()};
		var localX:IrExpr = {kind: ELocal(intArg), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		var castF64:IrExpr = {kind: ECast(localX, bir.IrTypes.IrType.TFloat(FRAccumulator), CKNumericConvert), ty: bir.IrTypes.IrType.TFloat(FRAccumulator), span: zeroSpan(), floatRole: FRAccumulator, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(castF64, [intArg]))) {
			case Ok(r):
				assertVmF64("vm cast I32->F64", r.bytes, "test.Mod.run", [mkI32(7)], 7.0);
			case Err(e):
				assertTrue("vm cast I32->F64 emit", false, e.code + ": " + e.message);
		}
		var fltArg:IrVar = {id: 2, name: "y", ty: bir.IrTypes.IrType.TFloat(FRAccumulator), isMutable: false, isInout: false, isCaptured: false, floatRole: FRAccumulator, useMode: UMRead, span: zeroSpan()};
		var localY:IrExpr = {kind: ELocal(fltArg), ty: bir.IrTypes.IrType.TFloat(FRAccumulator), span: zeroSpan(), floatRole: FRAccumulator, useMode: UMRead};
		var castI32:IrExpr = {kind: ECast(localY, bir.IrTypes.IrType.TInt(32), CKDowncast), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(castI32, [fltArg]))) {
			case Ok(r):
				assertVmI32("vm cast F64->I32", r.bytes, "test.Mod.run", [mkF64(9.7)], 9);
			case Err(e):
				assertTrue("vm cast F64->I32 emit", false, e.code + ": " + e.message);
		}
	}

	static function testClassFieldStaticOrder():Void {
		var sp = zeroSpan();
		var i32 = bir.IrTypes.IrType.TInt(32);
		var mkConst = function(v:Int):IrExpr {
			return {kind: EConst(ICInt(v)), ty: i32, span: sp, floatRole: FRNone, useMode: UMRead};
		};
		var mkFn = function(body:IrExpr):IrFunc {
			return {args: [], retTy: i32, body: body, span: sp};
		};
		var mkMethod = function(name:String, isStatic:Bool, fn:IrFunc, order:Int):IrField {
			return {
				name: name,
				meta: [],
				isPublic: true,
				isStatic: isStatic,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: bir.IrTypes.IrType.TFn([], i32),
				kind: IFKMethod(fn),
				init: null,
				declOrder: order,
				span: sp
			};
		};
		var clsTy = bir.IrTypes.IrType.TClass("test.OrderBox", []);
		var recvTypeExpr:IrExpr = {kind: ETypeExpr("test.OrderBox"), ty: clsTy, span: sp, floatRole: FRNone, useMode: UMRead};
		var callInst:IrExpr = {
			kind: ECall({kind: EField(recvTypeExpr, "instVal", false), ty: bir.IrTypes.IrType.TFn([], i32), span: sp, floatRole: FRNone, useMode: UMRead}, []),
			ty: i32,
			span: sp,
			floatRole: FRNone,
			useMode: UMRead
		};
		var callStatic:IrExpr = {
			kind: ECall({kind: EField(recvTypeExpr, "staticVal", true), ty: bir.IrTypes.IrType.TFn([], i32), span: sp, floatRole: FRNone, useMode: UMRead}, []),
			ty: i32,
			span: sp,
			floatRole: FRNone,
			useMode: UMRead
		};
		var cls:IrClassDecl = {
			typeId: 1,
			fullName: "test.OrderBox",
			pack: ["test"],
			name: "OrderBox",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRDataClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [mkMethod("instVal", false, mkFn(mkConst(111)), 0)],
			statics: [
				mkMethod("staticVal", true, mkFn(mkConst(222)), 1),
				mkMethod("callInst", true, mkFn(callInst), 2),
				mkMethod("callStatic", true, mkFn(callStatic), 3)
			],
			declOrder: 0,
			span: sp
		};
		var mod:IrModule = {
			name: "test",
			fileIdx: 0,
			filePath: "test.beep",
			imports: [],
			decls: [bir.IrAst.IrTypeDecl.IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [mod],
			mainModule: "test",
			mainType: "test.OrderBox"
		};

		switch (BirToBbc.emit(prog, {skipVerify: true})) {
			case Ok(r):
				assertVmI32("orderbox callInst targets instVal(111)", r.bytes, "test.OrderBox.callInst", [], 111);
				assertVmI32("orderbox callStatic targets staticVal(222)", r.bytes, "test.OrderBox.callStatic", [], 222);
			case Err(e):
				assertTrue("orderbox emit", false, e.code + ": " + e.message);
		}
	}

	static function testTrywriteFile(relPath:String, modName:String):Void {
		var src = "";
		switch (Fs.readText(relPath)) {
			case Ok(text): src = text;
			case Err(_):
				assertTrue("trywrite " + modName + " read", false, "cannot read " + relPath);
				return;
		}
		roundTripVerify("trywrite " + modName, src, modName);
	}

	static function expectTrywriteError(relPath:String, modName:String, expectedCode:String):Void {
		var src = "";
		switch (Fs.readText(relPath)) {
			case Ok(text): src = text;
			case Err(_):
				assertTrue("trywrite " + modName + " read", false, "cannot read " + relPath);
				return;
		}
		var prog = compileSourceToBir(src, modName);
		if (prog == null) return;
		switch (BirToBbc.emit(prog, {includeSmap: true})) {
			case Ok(_):
				assertTrue("trywrite " + modName + " rejects " + expectedCode, false, "expected Err(" + expectedCode + ")");
			case Err(e):
				assertTrue("trywrite " + modName + " rejects " + expectedCode, e.code == expectedCode, "got " + e.code + ": " + e.message);
		}
	}

	static function makeMinimalProg(expr:IrExpr, ?args:Array<IrVar>, ?capFlags:Int, ?hasFlow:Bool):IrProgram {
		var fn:IrFunc = {
			args: args != null ? args : [],
			retTy: bir.IrTypes.IrType.TInt(32),
			body: expr,
			span: zeroSpan()
		};
		if (hasFlow == true) {
			fn.flowFrame = {
				stateCount: 1,
				liveVarIdsByState: [[]],
				suspendSpanLines: [1]
			};
		}
		var field:IrField = {
			name: "run",
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: bir.IrTypes.IrType.TFn([], bir.IrTypes.IrType.TInt(32)),
			kind: IFKMethod(fn),
			init: null,
			declOrder: 0,
			span: zeroSpan()
		};
		var cls:IrClassDecl = {
			typeId: 1,
			fullName: "test.Mod",
			pack: ["test"],
			name: "Mod",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRTopLevel,
			capFlags: capFlags != null ? capFlags : CapFlags.NONE,
			classKind: CKTopLevel,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [field],
			declOrder: 0,
			span: zeroSpan()
		};
		var mod:IrModule = {
			name: "test",
			fileIdx: 0,
			filePath: "test.beep",
			imports: [],
			decls: [bir.IrAst.IrTypeDecl.IDClass(cls)],
			dataTables: [],
			span: zeroSpan()
		};
		return {
			formatVersion: 1,
			modules: [mod],
			mainModule: "test",
			mainType: "test.Mod"
		};
	}

	static function testPositiveCases():Void {
		// 1. Constants, operators, control flow, records, calls, arrays
		var src1 = "
record Point {
  x: Int
  y: Int
}

pub fn add(a: Int, b: Int) -> Int {
  return a + b
}

pub fn compute(n: Int) -> Int {
  var total = 0
  var i = 0
  while i < n {
    if i % 2 == 0 {
      total = add(total, i)
    } else {
      total = total + 1
    }
    i = i + 1
  }
  return total
}

pub fn make_point(x: Int, y: Int) -> Point {
  return Point { x: x, y: y }
}

pub fn get_flag(b: Bool) -> Bool {
  return b && !false || true
}

pub fn greeting() -> String {
  return \"hello bbc\"
}
";
		roundTripVerify("core_sync", src1, "core_sync");

		// 2. Float32/Float64 + DATA section
		var src2 = "
pub fn mix(x: Float32, y: Float) -> Float {
  return y + 1.5
}
";
		var dt:IrDataTable = {
			name: "GraphemeSample",
			kind: DKBytes,
			intValues: [],
			stringValues: [],
			floatValues: [],
			byteValues: [1, 2, 3, 4, 5, 6, 7, 8],
			declOrder: 0,
			tableId: 1,
			chunkSize: 4,
			isExported: true
		};
		roundTripVerify("float_and_data", src2, "float_and_data", [dt]);

		// 3. Real sync trywrites (tw30/tw31/tw32/tw38 round-trip through BirToBbc -> BbcReader.decode)
		testTrywriteFile("packages/beep/trywrites/30-dual-target-core.beep", "tw30");
		testTrywriteFile("packages/beep/trywrites/31-cow-gc-hotloop.beep", "tw31");
		testTrywriteFile("packages/beep/trywrites/32-result-escape-lowering.beep", "tw32");
		testTrywriteFile("packages/beep/trywrites/38-decimal-and-float-policy.beep", "tw38");

		// 4. Regression test (P0-new-2): class with both instance method and static method
		testClassFieldStaticOrder();
	}

	static function testNegativeCases():Void {
		// 1. Empty program rejected
		var emptyProg:IrProgram = {
			formatVersion: 1,
			modules: [],
			mainModule: null,
			mainType: null
		};
		switch (BirToBbc.emit(emptyProg)) {
			case Ok(_): assertTrue("neg empty program", false, "expected Err");
			case Err(e): assertTrue("neg empty program", e.code == "EMPTY_PROGRAM", "got " + e.code);
		}

		// 2. SMAP header flag mismatch rejected
		var intExpr:IrExpr = {
			kind: EConst(ICInt(42)),
			ty: bir.IrTypes.IrType.TInt(32),
			span: zeroSpan(),
			floatRole: FRNone,
			useMode: UMRead
		};
		var okProg = makeMinimalProg(intExpr);
		switch (BirToBbc.emit(okProg, {includeSmap: false, headerFlagsOverride: BbcWriter.FLAG_HAS_DEBUG_SMAP})) {
			case Ok(_): assertTrue("neg smap flag mismatch", false, "expected Err");
			case Err(e): assertTrue("neg smap flag mismatch", e.code == "SMAP_FLAG_MISMATCH", "got " + e.code);
		}

		// 3. BirVerify failure rejected (duplicate IrVar.id violating RB03)
		var dupArgs:Array<IrVar> = [
			{id: 10, name: "a", ty: bir.IrTypes.IrType.TInt(32), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: zeroSpan()},
			{id: 10, name: "b", ty: bir.IrTypes.IrType.TInt(32), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: zeroSpan()}
		];
		var badProg = makeMinimalProg(intExpr, dupArgs);
		switch (BirToBbc.emit(badProg)) {
			case Ok(_): assertTrue("neg bir verify fail", false, "expected Err");
			case Err(e): assertTrue("neg bir verify fail", e.code == "BIR_VERIFY_FAILED", "got " + e.code);
		}

		// 4. Unsupported ETry node rejected
		var tryExpr:IrExpr = {
			kind: ETry(intExpr, []),
			ty: bir.IrTypes.IrType.TInt(32),
			span: zeroSpan(),
			floatRole: FRNone,
			useMode: UMRead
		};
		switch (BirToBbc.emit(makeMinimalProg(tryExpr), {skipVerify: true})) {
			case Ok(_): assertTrue("neg ETry rejected", false, "expected Err");
			case Err(e): assertTrue("neg ETry rejected", e.code == "UNSUPPORTED_EXCEPTION_NODE", "got " + e.code);
		}

		// 5. Unsupported EThrow node rejected
		var throwExpr:IrExpr = {
			kind: EThrow(intExpr),
			ty: bir.IrTypes.IrType.TInt(32),
			span: zeroSpan(),
			floatRole: FRNone,
			useMode: UMRead
		};
		switch (BirToBbc.emit(makeMinimalProg(throwExpr), {skipVerify: true})) {
			case Ok(_): assertTrue("neg EThrow rejected", false, "expected Err");
			case Err(e): assertTrue("neg EThrow rejected", e.code == "UNSUPPORTED_RAISE_NODE", "got " + e.code);
		}

		// 6. Async FlowFrame rejected in sync BirToBbc
		switch (BirToBbc.emit(makeMinimalProg(intExpr, null, null, true), {skipVerify: true})) {
			case Ok(_): assertTrue("neg async flowFrame rejected", false, "expected Err");
			case Err(e): assertTrue("neg async flowFrame rejected", e.code == "UNSUPPORTED_ASYNC_FLOW", "got " + e.code);
		}

		// 7. Untrusted plugin carrying CAP_PURE_HOST rejected by BbcReader.decode
		var pureHostProg = makeMinimalProg(intExpr, null, CapFlags.CAP_PURE_HOST);
		switch (BirToBbc.emit(pureHostProg, {untrustedPlugin: true})) {
			case Ok(res):
				switch (BbcReader.decode(res.bytes)) {
					case Ok(_): assertTrue("neg untrusted CAP_PURE_HOST rejected", false, "expected decode Err");
					case Err(e): assertTrue("neg untrusted CAP_PURE_HOST rejected", e.code == "UNTRUSTED_PURE_HOST", "got " + e.code);
				}
			case Err(e):
				assertTrue("neg untrusted emit", false, e.code + ": " + e.message);
		}

		// 8. BREAK_OUTSIDE_LOOP rejected
		var brkExpr:IrExpr = {kind: EBreak, ty: bir.IrTypes.IrType.TVoid, span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(brkExpr), {skipVerify: true})) {
			case Ok(_): assertTrue("neg break outside loop", false, "expected Err");
			case Err(e): assertTrue("neg break outside loop", e.code == "BREAK_OUTSIDE_LOOP", "got " + e.code);
		}

		// 9. UNSUPPORTED_HAXE_ENUM_NODE rejected
		var enumIdxExpr:IrExpr = {kind: EEnumIndex(intExpr), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(enumIdxExpr), {skipVerify: true})) {
			case Ok(_): assertTrue("neg EEnumIndex rejected", false, "expected Err");
			case Err(e): assertTrue("neg EEnumIndex rejected", e.code == "UNSUPPORTED_HAXE_ENUM_NODE", "got " + e.code);
		}

		// 9b. UNSUPPORTED_CAST_TARGET rejected (non-numeric target for CKNumericConvert)
		var badCastExpr:IrExpr = {kind: ECast(intExpr, bir.IrTypes.IrType.TString, CKNumericConvert), ty: bir.IrTypes.IrType.TString, span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(badCastExpr), {skipVerify: true})) {
			case Ok(_): assertTrue("neg bad cast target rejected", false, "expected Err");
			case Err(e): assertTrue("neg bad cast target rejected", e.code == "UNSUPPORTED_CAST_TARGET", "got " + e.code);
		}

		// 10. UNSUPPORTED_ASSIGN_TARGET rejected
		var badAssign:IrExpr = {kind: EBinOp(BOAssign, intExpr, intExpr), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(badAssign), {skipVerify: true})) {
			case Ok(_): assertTrue("neg bad assign target", false, "expected Err");
			case Err(e): assertTrue("neg bad assign target", e.code == "UNSUPPORTED_ASSIGN_TARGET", "got " + e.code);
		}

		// 11. Corrupted SEC_DATA rejected by BbcReader.decode
		var dtBad:IrDataTable = {
			name: "BadTable",
			kind: DKBytes,
			intValues: [],
			stringValues: [],
			floatValues: [],
			byteValues: [1, 2, 3, 4],
			declOrder: 0,
			tableId: 1,
			chunkSize: 4,
			isExported: true
		};
		var dtProg = makeMinimalProg(intExpr);
		dtProg.modules[0].dataTables.push(dtBad);
		switch (BirToBbc.emit(dtProg)) {
			case Ok(res):
				var mutated = res.bytes.sub(0, res.bytes.length);
				switch (BbcReader.decode(res.bytes)) {
					case Ok(dm):
						var dataOff = -1;
						var si = 0;
						while (si < dm.sections.length) {
							if (dm.sections[si].sectionId == BbcWriter.SEC_DATA) dataOff = dm.sections[si].offset;
							si = si + 1;
						}
						if (dataOff >= 0) {
							// Corrupt tableCount to 0xFF
							mutated.set(dataOff, 0xFF);
							switch (BbcReader.decode(mutated)) {
								case Ok(_): assertTrue("neg corrupted SEC_DATA rejected", false, "expected Err");
								case Err(e): assertTrue("neg corrupted SEC_DATA rejected", e.code == "DATA_TRUNCATED" || e.code == "DATA_OOB", "got " + e.code);
							}
						} else {
							assertTrue("neg corrupted SEC_DATA offset", false, "missing SEC_DATA");
						}
					case Err(e):
						assertTrue("neg corrupted SEC_DATA baseline", false, e.code);
				}
			case Err(e):
				assertTrue("neg corrupted SEC_DATA emit", false, e.code);
		}
	}

	static function hasString(arr:Array<String>, needle:String):Bool {
		var i = 0;
		while (i < arr.length) {
			if (arr[i] == needle) return true;
			i = i + 1;
		}
		return false;
	}

	static function isLowerHex32(s:String):Bool {
		if (s.length != 32) return false;
		var i = 0;
		while (i < 32) {
			var ch = s.charCodeAt(i);
			var isDigit = ch >= 48 && ch <= 57;
			var isLowerHex = ch >= 97 && ch <= 102;
			if (!isDigit && !isLowerHex) return false;
			i = i + 1;
		}
		return true;
	}

	static function writeU32At(b:Bytes, off:Int, v:Int):Void {
		b.set(off, v & 0xFF);
		b.set(off + 1, (v >>> 8) & 0xFF);
		b.set(off + 2, (v >>> 16) & 0xFF);
		b.set(off + 3, (v >>> 24) & 0xFF);
	}

	static function readU32At(b:Bytes, off:Int):Int {
		return b.get(off) | (b.get(off + 1) << 8) | (b.get(off + 2) << 16) | (b.get(off + 3) << 24);
	}

	static function testWu22IsolationAndDigests():Void {
		// 1. Body string literal isolation: changing body string changes bodyHash & contentHash while keeping signatureHash unchanged
		var sA:IrExpr = {kind: EConst(ICString("hello_wu22_alpha")), ty: bir.IrTypes.IrType.TString, span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		var sB:IrExpr = {kind: EConst(ICString("hello_wu22_beta")), ty: bir.IrTypes.IrType.TString, span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		var pA = BirToBbc.emit(makeMinimalProg(sA));
		var pB = BirToBbc.emit(makeMinimalProg(sB));
		switch (pA) {
			case Err(e): assertTrue("wu22 str A emit", false, e.code);
			case Ok(rA):
				switch (pB) {
					case Err(e): assertTrue("wu22 str B emit", false, e.code);
					case Ok(rB):
						assertTrue("wu22 sigHash is 32 lower hex", isLowerHex32(rA.signatureHash), rA.signatureHash);
						assertTrue("wu22 bodyHash is 32 lower hex", isLowerHex32(rA.bodyHash), rA.bodyHash);
						assertTrue("wu22 contentHash is 32 lower hex", isLowerHex32(rA.contentHash), rA.contentHash);
						assertTrue("wu22 body string edit keeps signatureHash identical", rA.signatureHash == rB.signatureHash, rA.signatureHash + " vs " + rB.signatureHash);
						assertTrue("wu22 body string edit changes bodyHash", rA.bodyHash != rB.bodyHash, "expected diff");
						assertTrue("wu22 body string edit changes contentHash", rA.contentHash != rB.contentHash, "expected diff");
						switch (BbcReader.decode(rA.bytes)) {
							case Err(e): assertTrue("wu22 str A decode", false, e.code);
							case Ok(dmA):
								assertTrue("wu22 POOL excludes body string literal", !hasString(dmA.poolStrings, "hello_wu22_alpha"), "found in POOL");
								assertTrue("wu22 BODY.ConstPool has body string literal", dmA.bodyConsts.length == 1 && dmA.bodyConsts[0].kind == BbcWriter.CONST_STRING, "missing in BODY.ConstPool");
								assertTrue("wu22 executeTypeFns is always false", dmA.executeTypeFns == false, "expected false");
						}
				}
		}

		// 2. Decimal128 literal isolation: body decimal stays in BODY.ConstPool, never POOL
		var dLitA:IrExpr = {kind: EConst(ICString("123.45")), ty: bir.IrTypes.IrType.TString, span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		var dLitB:IrExpr = {kind: EConst(ICString("678.90")), ty: bir.IrTypes.IrType.TString, span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		var decA:IrExpr = {kind: EMeta({name: bir.BirMeta.DECIMAL128, params: []}, dLitA), ty: bir.IrTypes.IrType.TFloat(FRAccumulator), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		var decB:IrExpr = {kind: EMeta({name: bir.BirMeta.DECIMAL128, params: []}, dLitB), ty: bir.IrTypes.IrType.TFloat(FRAccumulator), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(decA))) {
			case Err(e): assertTrue("wu22 dec A emit", false, e.code);
			case Ok(rDA):
				switch (BirToBbc.emit(makeMinimalProg(decB))) {
					case Err(e): assertTrue("wu22 dec B emit", false, e.code);
					case Ok(rDB):
						assertTrue("wu22 decimal edit keeps signatureHash identical", rDA.signatureHash == rDB.signatureHash, rDA.signatureHash + " vs " + rDB.signatureHash);
						assertTrue("wu22 decimal edit changes bodyHash", rDA.bodyHash != rDB.bodyHash, "expected diff");
						switch (BbcReader.decode(rDA.bytes)) {
							case Err(e): assertTrue("wu22 dec A decode", false, e.code);
							case Ok(dmDA):
								assertTrue("wu22 POOL excludes decimal literal", !hasString(dmDA.poolStrings, "123.45"), "found in POOL");
								assertTrue("wu22 BODY.ConstPool has CONST_DECIMAL128", dmDA.bodyConsts.length == 1 && dmDA.bodyConsts[0].kind == BbcWriter.CONST_DECIMAL128, "wrong kind");
						}
				}
		}

		// 3. SMAP toggle leaves signatureHash, bodyHash, and contentHash 100% identical
		var smapBase:IrExpr = {kind: EConst(ICInt(42)), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(smapBase), {includeSmap: true})) {
			case Err(e): assertTrue("wu22 smap true emit", false, e.code);
			case Ok(rOn):
				switch (BirToBbc.emit(makeMinimalProg(smapBase), {includeSmap: false})) {
					case Err(e): assertTrue("wu22 smap false emit", false, e.code);
					case Ok(rOff):
						assertTrue("wu22 smap toggle sigHash invariant", rOn.signatureHash == rOff.signatureHash, "sig mismatch");
						assertTrue("wu22 smap toggle bodyHash invariant", rOn.bodyHash == rOff.bodyHash, "body mismatch");
						assertTrue("wu22 smap toggle contentHash invariant", rOn.contentHash == rOff.contentHash, "content mismatch");
				}
		}

		// 4. META.typeFns encoding, signatureHash folding, and untrusted stripping
		var tf1:Array<BirToBbcTypeFnSpec> = [{name: "PickFields", paramCount: 2, irCanonical: "filterFields(R,K)", isExported: true}];
		var tf2:Array<BirToBbcTypeFnSpec> = [{name: "PickFields", paramCount: 2, irCanonical: "exclude(R,K)", isExported: true}];
		switch (BirToBbc.emit(makeMinimalProg(smapBase), {typeFns: tf1})) {
			case Err(e): assertTrue("wu22 tf1 emit", false, e.code);
			case Ok(rTf1):
				switch (BirToBbc.emit(makeMinimalProg(smapBase), {typeFns: tf2})) {
					case Err(e): assertTrue("wu22 tf2 emit", false, e.code);
					case Ok(rTf2):
						assertTrue("wu22 typeFns change updates signatureHash", rTf1.signatureHash != rTf2.signatureHash, "expected diff");
						assertTrue("wu22 typeFns change updates contentHash", rTf1.contentHash != rTf2.contentHash, "expected diff");
						assertTrue("wu22 typeFns change keeps bodyHash", rTf1.bodyHash == rTf2.bodyHash, "expected same");
						switch (BbcReader.decode(rTf1.bytes)) {
							case Err(e): assertTrue("wu22 tf1 decode", false, e.code);
							case Ok(dmTf):
								assertTrue("wu22 decoded typeFns len 1", dmTf.typeFns.length == 1, "len=" + dmTf.typeFns.length);
								assertTrue("wu22 decoded typeFns name", dmTf.typeFns[0].name == "PickFields", dmTf.typeFns[0].name);
								assertTrue("wu22 decoded typeFns isExported", dmTf.typeFns[0].isExported, "expected true");
								assertTrue("wu22 decoded typeFns paramCount", dmTf.typeFns[0].paramCount == 2, "got " + dmTf.typeFns[0].paramCount);
								assertTrue("wu22 decoded typeFns irDigest 32 hex", isLowerHex32(dmTf.typeFns[0].irDigest), dmTf.typeFns[0].irDigest);
								assertTrue("wu22 decoded executeTypeFns false", dmTf.executeTypeFns == false, "expected false");
								// Verify digest helper positive + negative cases
								switch (BbcReader.verifyDigests(dmTf, rTf1.signatureHash, rTf1.bodyHash, rTf1.contentHash)) {
									case Ok(_): assertTrue("wu22 verifyDigests ok", true, "");
									case Err(e): assertTrue("wu22 verifyDigests ok", false, e.code);
								}
								switch (BbcReader.verifyDigests(dmTf, "00000000000000000000000000000000", rTf1.bodyHash, rTf1.contentHash)) {
									case Ok(_): assertTrue("wu22 verifyDigests neg sig", false, "expected Err");
									case Err(e): assertTrue("wu22 verifyDigests neg sig", e.code == "SIGNATURE_HASH_MISMATCH", e.code);
								}
								switch (BbcReader.verifyDigests(dmTf, rTf1.signatureHash, "00000000000000000000000000000000", rTf1.contentHash)) {
									case Ok(_): assertTrue("wu22 verifyDigests neg body", false, "expected Err");
									case Err(e): assertTrue("wu22 verifyDigests neg body", e.code == "BODY_HASH_MISMATCH", e.code);
								}
								switch (BbcReader.verifyDigests(dmTf, rTf1.signatureHash, rTf1.bodyHash, "00000000000000000000000000000000")) {
									case Ok(_): assertTrue("wu22 verifyDigests neg content", false, "expected Err");
									case Err(e): assertTrue("wu22 verifyDigests neg content", e.code == "CONTENT_HASH_MISMATCH", e.code);
								}
						}
						// Untrusted plugin strips META.typeFns
						switch (BirToBbc.emit(makeMinimalProg(smapBase), {typeFns: tf1, untrustedPlugin: true})) {
							case Err(e): assertTrue("wu22 untrusted emit", false, e.code);
							case Ok(rUnt):
								switch (BbcReader.decode(rUnt.bytes)) {
									case Err(e): assertTrue("wu22 untrusted decode", false, e.code);
									case Ok(dmUnt):
										assertTrue("wu22 untrusted strips typeFns", dmUnt.typeFns.length == 0, "len=" + dmUnt.typeFns.length);
										assertTrue("wu22 untrusted executeTypeFns false", dmUnt.executeTypeFns == false, "expected false");
								}
						}
				}
		}

		// 5. compilerSemanticsVersion and TypeVmConfig budgets fold into signatureHash
		switch (BirToBbc.emit(makeMinimalProg(smapBase))) {
			case Err(e): assertTrue("wu22 cfg base emit", false, e.code);
			case Ok(rBase):
				var variants:Array<BirToBbcOptions> = [
					{compilerSemanticsVersion: "beep-typevm-v2"},
					{typeVmMaxRecursionDepth: 128},
					{typeVmMaxFuel: 50000},
					{typeVmMaxCacheEntries: 1024},
					{typeVmMaxKeyLength: 2048}
				];
				var vi = 0;
				while (vi < variants.length) {
					switch (BirToBbc.emit(makeMinimalProg(smapBase), variants[vi])) {
						case Err(e): assertTrue("wu22 cfg var " + vi, false, e.code);
						case Ok(rVar):
							assertTrue("wu22 cfg var " + vi + " updates signatureHash", rVar.signatureHash != rBase.signatureHash, "expected diff");
							assertTrue("wu22 cfg var " + vi + " keeps bodyHash", rVar.bodyHash == rBase.bodyHash, "expected same");
					}
					vi = vi + 1;
				}
				switch (BirToBbc.verifyLinkSignature(rBase.signatureHash, rBase.signatureHash)) {
					case Ok(_): assertTrue("wu22 verifyLinkSignature ok", true, "");
					case Err(e): assertTrue("wu22 verifyLinkSignature ok", false, e.code);
				}
				switch (BirToBbc.verifyLinkSignature(rBase.signatureHash, "deadbeefdeadbeefdeadbeefdeadbeef")) {
					case Ok(_): assertTrue("wu22 verifyLinkSignature mismatch", false, "expected Err");
					case Err(e): assertTrue("wu22 verifyLinkSignature mismatch", e.code == "SIGNATURE_HASH_MISMATCH", e.code);
				}
		}

		// 6. Exported DATA table digest folds into signatureHash
		var dt1:IrDataTable = {name: "ExpTbl", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2, 3], declOrder: 0, tableId: 1, chunkSize: 3, isExported: true};
		var dt2:IrDataTable = {name: "ExpTbl", kind: DKBytes, intValues: [], stringValues: [], floatValues: [], byteValues: [1, 2, 4], declOrder: 0, tableId: 1, chunkSize: 3, isExported: true};
		var dp1 = makeMinimalProg(smapBase);
		dp1.modules[0].dataTables.push(dt1);
		var dp2 = makeMinimalProg(smapBase);
		dp2.modules[0].dataTables.push(dt2);
		switch (BirToBbc.emit(dp1)) {
			case Err(e): assertTrue("wu22 dt1 emit", false, e.code);
			case Ok(rD1):
				switch (BirToBbc.emit(dp2)) {
					case Err(e): assertTrue("wu22 dt2 emit", false, e.code);
					case Ok(rD2):
						assertTrue("wu22 exported DATA edit updates signatureHash", rD1.signatureHash != rD2.signatureHash, "expected diff");
						assertTrue("wu22 exported DATA edit keeps bodyHash", rD1.bodyHash == rD2.bodyHash, "expected same");
						switch (BbcReader.decode(rD1.bytes)) {
							case Err(e): assertTrue("wu22 dt1 decode", false, e.code);
							case Ok(dmD1):
								assertTrue("wu22 exportedDataDigests len 1", dmD1.exportedDataDigests.length == 1, "len=" + dmD1.exportedDataDigests.length);
						}
				}
		}

		// 7. Negative: corrupted META.typeFns count / namePoolIdx / isExported flag
		switch (BirToBbc.emit(makeMinimalProg(smapBase), {typeFns: tf1})) {
			case Err(e): assertTrue("wu22 neg meta emit", false, e.code);
			case Ok(rNeg):
				switch (BbcReader.decode(rNeg.bytes)) {
					case Err(e): assertTrue("wu22 neg meta base decode", false, e.code);
					case Ok(dmNeg):
						var metaOff = dmNeg.sections[0].offset;
						var metaLen = dmNeg.sections[0].length;
						// Trailer layout from end of META: exportedDataCount(4) + typeFnEntry(23) + typeFnCount(4)
						var tfEntryOff = metaOff + metaLen - 4 - 23;
						var tfCountOff = tfEntryOff - 4;
						// 7a. Bad typeFnCount
						var mBadCount = rNeg.bytes.sub(0, rNeg.bytes.length);
						mBadCount.set(tfCountOff, 99);
						switch (BbcReader.decode(mBadCount)) {
							case Ok(_): assertTrue("wu22 neg bad typeFnCount", false, "expected Err");
							case Err(e): assertTrue("wu22 neg bad typeFnCount", e.code == "META_TYPEFN_TRUNCATED", e.code);
						}
						// 7b. Bad namePoolIdx
						var mBadIdx = rNeg.bytes.sub(0, rNeg.bytes.length);
						mBadIdx.set(tfEntryOff, 0xFF);
						mBadIdx.set(tfEntryOff + 1, 0x0F);
						switch (BbcReader.decode(mBadIdx)) {
							case Ok(_): assertTrue("wu22 neg bad typeFn namePoolIdx", false, "expected Err");
							case Err(e): assertTrue("wu22 neg bad typeFn namePoolIdx", e.code == "META_TYPEFN_INDEX_OOB", e.code);
						}
						// 7c. Bad isExported flag (> 1)
						var mBadFlag = rNeg.bytes.sub(0, rNeg.bytes.length);
						mBadFlag.set(tfEntryOff + 20, 2);
						switch (BbcReader.decode(mBadFlag)) {
							case Ok(_): assertTrue("wu22 neg bad typeFn isExported", false, "expected Err");
							case Err(e): assertTrue("wu22 neg bad typeFn isExported", e.code == "META_TYPEFN_BAD_FLAG", e.code);
						}
				}
		}

		// 8. Negative: invalid BODY.ConstPool index & kind mismatch
		var badStrCode = new haxe.io.BytesBuffer();
		badStrCode.addByte(BbcWriter.OP_CONST_STRING);
		BbcWriter.writeU32LE(badStrCode, 99);
		badStrCode.addByte(BbcWriter.OP_RETURN_EXPR);
		var oobErr = BbcReader.validateCodeStreamWithPools(badStrCode.getBytes(), 0, [], [{kind: BbcWriter.CONST_STRING, data: haxe.io.Bytes.ofString("x")}]);
		assertTrue("wu22 neg BODY_CONST_INDEX_OOB", oobErr != null && oobErr.code == "BODY_CONST_INDEX_OOB", oobErr == null ? "null" : oobErr.code);

		var kindCode = new haxe.io.BytesBuffer();
		kindCode.addByte(BbcWriter.OP_CONST_STRING);
		BbcWriter.writeU32LE(kindCode, 0);
		kindCode.addByte(BbcWriter.OP_RETURN_EXPR);
		var kindErr = BbcReader.validateCodeStreamWithPools(kindCode.getBytes(), 0, [], [{kind: BbcWriter.CONST_DECIMAL128, data: haxe.io.Bytes.ofString("1.0")}]);
		assertTrue("wu22 neg BODY_CONST_KIND_MISMATCH", kindErr != null && kindErr.code == "BODY_CONST_KIND_MISMATCH", kindErr == null ? "null" : kindErr.code);

		// 8b. Negative: OP_CONST_BYTES referencing a CONST_STRING entry -> BODY_CONST_KIND_MISMATCH
		var bytesKindCode = new haxe.io.BytesBuffer();
		bytesKindCode.addByte(BbcWriter.OP_CONST_BYTES);
		BbcWriter.writeU32LE(bytesKindCode, 0);
		bytesKindCode.addByte(BbcWriter.OP_RETURN_EXPR);
		var bytesKindErr = BbcReader.validateCodeStreamWithPools(bytesKindCode.getBytes(), 0, [], [{kind: BbcWriter.CONST_STRING, data: haxe.io.Bytes.ofString("not_bytes")}]);
		assertTrue("wu22 neg OP_CONST_BYTES BODY_CONST_KIND_MISMATCH", bytesKindErr != null && bytesKindErr.code == "BODY_CONST_KIND_MISMATCH", bytesKindErr == null ? "null" : bytesKindErr.code);

		// 9. Negative via BbcReader.decode: OP_FIELD_GET POOL_INDEX_OOB, OP_FIELD_SET BODY_CONST_INDEX_OOB / BODY_CONST_KIND_MISMATCH, OP_RECORD_NEW POOL_INDEX_OOB
		var decFieldSrc = "
record Wu22Box {
  val: Int
}
pub fn mutate(start: Int) -> Int {
  var b = Wu22Box { val: start }
  b.val = b.val + 1
  return b.val
}
";
		var decFieldProg = compileSourceToBir(decFieldSrc, "wu22_field_bounds");
		if (decFieldProg != null) {
			var decFieldEmit = BirToBbc.emit(decFieldProg);
			switch (decFieldEmit) {
				case Err(e): assertTrue("wu22 field bounds emit", false, e.code);
				case Ok(rFb):
					switch (BbcReader.decode(rFb.bytes)) {
						case Err(e): assertTrue("wu22 field bounds base decode", false, e.code);
						case Ok(dmFb):
							var bodyOff = -1;
							var si = 0;
							while (si < dmFb.sections.length) {
								if (dmFb.sections[si].sectionId == BbcWriter.SEC_BODY) bodyOff = dmFb.sections[si].offset;
								si = si + 1;
							}
							var bCur = bodyOff + 4;
							var ci = 0;
							while (ci < dmFb.bodyConsts.length) {
								bCur = bCur + 5 + dmFb.bodyConsts[ci].data.length;
								ci = ci + 1;
							}
							// Skip fnCount(4) + fn header(16)
							var codeOff = bCur + 4 + 16;
							var codeLen = dmFb.functions[0].code.length;
							var fGetOff = -1;
							var fSetOff = -1;
							var rNewOff = -1;
							var pc = 0;
							while (pc < codeLen) {
								var op = rFb.bytes.get(codeOff + pc);
								if (op == BbcWriter.OP_FIELD_GET && fGetOff < 0) fGetOff = codeOff + pc;
								if (op == BbcWriter.OP_FIELD_SET && fSetOff < 0) fSetOff = codeOff + pc;
								if (op == BbcWriter.OP_RECORD_NEW && rNewOff < 0) rNewOff = codeOff + pc;
								pc = pc + 1;
								if (op == BbcWriter.OP_CONST_UNIT || op == BbcWriter.OP_INDEX_GET || op == BbcWriter.OP_INDEX_SET || op == BbcWriter.OP_RETURN_EXPR || op == BbcWriter.OP_PANIC) {
								} else if (op == BbcWriter.OP_CONST_BOOL || op == BbcWriter.OP_UNOP || op == BbcWriter.OP_BINOP || op == BbcWriter.OP_CAST_NUMERIC || op == BbcWriter.OP_FAULT_BOUNDARY) {
									pc = pc + 1;
								} else if (op == BbcWriter.OP_CONST_I64 || op == BbcWriter.OP_CONST_F64 || op == BbcWriter.OP_FIELD_GET || op == BbcWriter.OP_FIELD_SET || op == BbcWriter.OP_INTERFACE_CALL) {
									pc = pc + 8;
								} else if (op == BbcWriter.OP_ARRAY_NEW || op == BbcWriter.OP_IF_EXPR || op == BbcWriter.OP_LAMBDA) {
									pc = pc + 5;
								} else if (op == BbcWriter.OP_CALL) {
									pc = pc + 9;
								} else if (op == BbcWriter.OP_RECORD_NEW || op == BbcWriter.OP_TUPLE_NEW) {
									var fc = readU32At(rFb.bytes, codeOff + pc);
									pc = pc + 4 + fc * 4;
								} else if (op == BbcWriter.OP_CONST_DECIMAL128) {
									var dtag = rFb.bytes.get(codeOff + pc);
									pc = pc + 1 + (dtag == BbcWriter.DEC128_TAG_BID128 ? 16 : 4);
								} else {
									pc = pc + 4;
								}
							}
							assertTrue("wu22 found OP_FIELD_GET/SET/RECORD_NEW offsets", fGetOff >= 0 && fSetOff >= 0 && rNewOff >= 0, "fGet=" + fGetOff + " fSet=" + fSetOff + " rNew=" + rNewOff);
							if (fGetOff >= 0) {
								var mGet = rFb.bytes.sub(0, rFb.bytes.length);
								writeU32At(mGet, fGetOff + 1, 999);
								switch (BbcReader.decode(mGet)) {
									case Ok(_): assertTrue("wu22 decode OP_FIELD_GET POOL_INDEX_OOB", false, "expected Err");
									case Err(e): assertTrue("wu22 decode OP_FIELD_GET POOL_INDEX_OOB", e.code == "POOL_INDEX_OOB", e.code);
								}
							}
							if (fSetOff >= 0) {
								var mSetOob = rFb.bytes.sub(0, rFb.bytes.length);
								writeU32At(mSetOob, fSetOff + 5, 999);
								switch (BbcReader.decode(mSetOob)) {
									case Ok(_): assertTrue("wu22 decode OP_FIELD_SET BODY_CONST_INDEX_OOB", false, "expected Err");
									case Err(e): assertTrue("wu22 decode OP_FIELD_SET BODY_CONST_INDEX_OOB", e.code == "BODY_CONST_INDEX_OOB", e.code);
								}
								var cIdxRef = readU32At(rFb.bytes, fSetOff + 5);
								var cOff = bodyOff + 4;
								var cj = 0;
								while (cj < cIdxRef) {
									cOff = cOff + 5 + dmFb.bodyConsts[cj].data.length;
									cj = cj + 1;
								}
								var mSetKind = rFb.bytes.sub(0, rFb.bytes.length);
								mSetKind.set(cOff, BbcWriter.CONST_BYTES);
								switch (BbcReader.decode(mSetKind)) {
									case Ok(_): assertTrue("wu22 decode OP_FIELD_SET BODY_CONST_KIND_MISMATCH", false, "expected Err");
									case Err(e): assertTrue("wu22 decode OP_FIELD_SET BODY_CONST_KIND_MISMATCH", e.code == "BODY_CONST_KIND_MISMATCH", e.code);
								}
							}
							if (rNewOff >= 0) {
								var mRec = rFb.bytes.sub(0, rFb.bytes.length);
								writeU32At(mRec, rNewOff + 5, 999);
								switch (BbcReader.decode(mRec)) {
									case Ok(_): assertTrue("wu22 decode OP_RECORD_NEW POOL_INDEX_OOB", false, "expected Err");
									case Err(e): assertTrue("wu22 decode OP_RECORD_NEW POOL_INDEX_OOB", e.code == "POOL_INDEX_OOB", e.code);
								}
							}
					}
			}
		}
	}

	static function testRm22ThisAndReceiverCalls():Void {
		var sp = zeroSpan();
		var i32 = bir.IrTypes.IrType.TInt(32);
		var clsTy = bir.IrTypes.IrType.TClass("test.Rm22Counter", []);
		var mkThis = function():IrExpr {
			return {kind: EConst(ICThis), ty: clsTy, span: sp, floatRole: FRNone, useMode: UMRead};
		};
		var mkInt = function(v:Int):IrExpr {
			return {kind: EConst(ICInt(v)), ty: i32, span: sp, floatRole: FRNone, useMode: UMRead};
		};
		var mkGetX = function(recv:IrExpr):IrExpr {
			return {kind: EField(recv, "x", false), ty: i32, span: sp, floatRole: FRNone, useMode: UMRead};
		};
		var mkAdd = function(a:IrExpr, b:IrExpr):IrExpr {
			return {kind: EBinOp(BOAdd, a, b), ty: i32, span: sp, floatRole: FRNone, useMode: UMRead};
		};
		var mkMethod = function(name:String, isStatic:Bool, fn:IrFunc, retTy:bir.IrTypes.IrType, argTys:Array<bir.IrTypes.IrType>, order:Int):IrField {
			return {
				name: name,
				meta: [],
				isPublic: true,
				isStatic: isStatic,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: bir.IrTypes.IrType.TFn(argTys, retTy),
				kind: IFKMethod(fn),
				init: null,
				declOrder: order,
				span: sp
			};
		};
		var fieldX:IrField = {
			name: "x",
			meta: [],
			isPublic: true,
			isStatic: false,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: i32,
			kind: IFKVar(false, false),
			init: null,
			declOrder: 0,
			span: sp
		};
		var deltaVar:IrVar = {id: 201, name: "delta", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp};
		var objVar:IrVar = {id: 202, name: "obj", ty: clsTy, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp};

		var mGetX:IrFunc = {args: [], retTy: i32, body: mkGetX(mkThis()), span: sp};
		var mFoo:IrFunc = {args: [], retTy: clsTy, body: mkThis(), span: sp};
		var mBar:IrFunc = {args: [], retTy: i32, body: mkAdd(mkGetX(mkThis()), mkInt(7)), span: sp};
		var mChain:IrFunc = {
			args: [],
			retTy: i32,
			body: {
				kind: ECall(
					{
						kind: EField(
							{
								kind: ECall({kind: EField(mkThis(), "foo", false), ty: bir.IrTypes.IrType.TFn([], clsTy), span: sp, floatRole: FRNone, useMode: UMRead}, []),
								ty: clsTy,
								span: sp,
								floatRole: FRNone,
								useMode: UMRead
							},
							"bar",
							false
						),
						ty: bir.IrTypes.IrType.TFn([], i32),
						span: sp,
						floatRole: FRNone,
						useMode: UMRead
					},
					[]
				),
				ty: i32,
				span: sp,
				floatRole: FRNone,
				useMode: UMRead
			},
			span: sp
		};
		var mAdd:IrFunc = {
			args: [deltaVar],
			retTy: i32,
			body: mkAdd(mkGetX(mkThis()), {kind: ELocal(deltaVar), ty: i32, span: sp, floatRole: FRNone, useMode: UMRead}),
			span: sp
		};
		var sCallAdd:IrFunc = {
			args: [objVar],
			retTy: i32,
			body: {
				kind: ECall(
					{kind: EField({kind: ELocal(objVar), ty: clsTy, span: sp, floatRole: FRNone, useMode: UMRead}, "add", false), ty: bir.IrTypes.IrType.TFn([i32], i32), span: sp, floatRole: FRNone, useMode: UMRead},
					[mkInt(10)]
				),
				ty: i32,
				span: sp,
				floatRole: FRNone,
				useMode: UMRead
			},
			span: sp
		};
		var cls:IrClassDecl = {
			typeId: 2,
			fullName: "test.Rm22Counter",
			pack: ["test"],
			name: "Rm22Counter",
			meta: [],
			metaFlags: DeclMetaFlags.NONE,
			reprRole: RRDataClass,
			capFlags: CapFlags.NONE,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [
				fieldX,
				mkMethod("getX", false, mGetX, i32, [], 1),
				mkMethod("foo", false, mFoo, clsTy, [], 2),
				mkMethod("bar", false, mBar, i32, [], 3),
				mkMethod("chain", false, mChain, i32, [], 4),
				mkMethod("add", false, mAdd, i32, [i32], 5)
			],
			statics: [
				mkMethod("callAdd", true, sCallAdd, i32, [clsTy], 6)
			],
			declOrder: 0,
			span: sp
		};
		var mod:IrModule = {
			name: "test",
			fileIdx: 0,
			filePath: "rm22.beep",
			imports: [],
			decls: [bir.IrAst.IrTypeDecl.IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [mod],
			mainModule: "test",
			mainType: "test.Rm22Counter"
		};

		switch (BirToBbc.emit(prog, {skipVerify: true})) {
			case Err(e):
				assertTrue("rm22 emit", false, e.code + ": " + e.message);
			case Ok(r):
				switch (BbcReader.decode(r.bytes)) {
					case Err(e):
						assertTrue("rm22 decode", false, e.code + ": " + e.message);
					case Ok(dm):
						assertTrue("rm22 decoded functions >= 6", dm.functions.length >= 6, "len=" + dm.functions.length);
						var foundChain = false;
						var foundCallAdd = false;
						var fi = 0;
						while (fi < dm.functions.length) {
							var f = dm.functions[fi];
							if (f.name == "test.Rm22Counter.chain") {
								foundChain = true;
								assertTrue("rm22 chain code non-empty", f.code.length > 0, "empty code");
							}
							if (f.name == "test.Rm22Counter.callAdd") {
								foundCallAdd = true;
								assertTrue("rm22 callAdd code non-empty", f.code.length > 0, "empty code");
							}
							fi = fi + 1;
						}
						assertTrue("rm22 chain function emitted", foundChain, "missing test.Rm22Counter.chain");
						assertTrue("rm22 callAdd function emitted", foundCallAdd, "missing test.Rm22Counter.callAdd");
				}
		}
	}

	public static function main():Void {
		testPositiveCases();
		testVmExecution();
		testRm22ThisAndReceiverCalls();
		testNegativeCases();
		testWu22IsolationAndDigests();
		Console.log("BirToBbcAssertTest: " + passed + " passed, " + failed + " failed");
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

package beep;

import bir.BirCodec;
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
import beep.VmArena;
import beep.VmExec;
import beep.VmExecRecordArray;
import beep.VmExecCallFrame;
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmLower;
import beep.VmMemory;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import haxe.io.Bytes;
import std.Test;
import beep.BeepTestPaths;

/**
 * Positive and negative end-to-end tests for BirToBbc (bir.IrProgram -> .bbc).
 */
class BirToBbcAssertTest {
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
				failed++;
				Console.log("FAIL: lex " + modName + ": " + e.message);
				return null;
		}
		if (tokens == null) return null;

		var parseRes = Parser.parse(tokens, modName + ".beep");
		var mod:Null<ModuleDecl> = null;
		switch (parseRes) {
			case Ok(m): mod = m;
			case Err(e):
				failed++;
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
				failed++;
				Console.log("FAIL: symbols " + modName + ": " + (errs.length > 0 ? errs[0].message : "err"));
				return null;
		}
		if (syms == null) return null;

		var tyRes = Typer.typeCheck(syms);
		var typed:Null<TypedProgram> = null;
		switch (tyRes) {
			case Ok(tp): typed = tp;
			case Err(errs):
				failed++;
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
				failed++;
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
			if (a.tag == VmMemory.TAG_BOOL) {
				locals.pushBool(a.lo != 0);
			} else if (a.tag == VmMemory.TAG_I32) {
				locals.pushI32(a.lo);
			} else if (a.tag == VmMemory.TAG_F64) {
				locals.pushF64(a.f64);
			}
			ai = ai + 1;
		}
		return switch (VmExec.execModuleEx(flatMod, fnIdx, cfg, meter, heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES)) {
			case Ok(res):
				VmExecCallFrame.popSaved(res.slots);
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
		var resolvedPath = BeepTestPaths.resolveRepoPath(relPath);
		switch (Fs.readText(resolvedPath)) {
			case Ok(text): src = text;
			case Err(_):
				assertTrue("trywrite " + modName + " read", false, "cannot read " + relPath);
				return;
		}
		roundTripVerify("trywrite " + modName, src, modName);
	}

	static function expectTrywriteError(relPath:String, modName:String, expectedCode:String):Void {
		var src = "";
		var resolvedPath = BeepTestPaths.resolveRepoPath(relPath);
		switch (Fs.readText(resolvedPath)) {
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
		// 4. ETry lowers via OP_FAULT_BOUNDARY
		switch (BirToBbc.emit(makeMinimalProg(tryExpr), {skipVerify: true})) {
			case Ok(_): assertTrue("try-throw ETry emitted", true, "");
			case Err(e): assertTrue("try-throw ETry emitted", false, "got " + e.code + ": " + e.message);
		}

		// 5. EThrow lowers via OP_FAULT_BOUNDARY(FAULT_THROW)
		var throwExpr:IrExpr = {
			kind: EThrow(intExpr),
			ty: bir.IrTypes.IrType.TInt(32),
			span: zeroSpan(),
			floatRole: FRNone,
			useMode: UMRead
		};
		switch (BirToBbc.emit(makeMinimalProg(throwExpr), {skipVerify: true})) {
			case Ok(_): assertTrue("try-throw EThrow emitted", true, "");
			case Err(e): assertTrue("try-throw EThrow emitted", false, "got " + e.code + ": " + e.message);
		}

		// 6. Valid FlowFrame emits cleanly; invalid FlowFrame rejected
		switch (BirToBbc.emit(makeMinimalProg(intExpr, null, null, true), {skipVerify: true})) {
			case Ok(_): assertTrue("flow-frame minimal flowFrame emitted", true, "");
			case Err(e): assertTrue("flow-frame minimal flowFrame emitted", false, "got " + e.code + ": " + e.message);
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

		// 9. EEnumIndex lowers to OP_MATCH_VARIANT
		var enumIdxExpr:IrExpr = {kind: EEnumIndex(intExpr), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(enumIdxExpr), {skipVerify: true})) {
			case Ok(res):
				switch (BbcReader.decode(res.bytes)) {
					case Ok(dm):
						var hasMatchVariant = false;
						if (dm.functions.length > 0) {
							var codeBytes = dm.functions[0].code;
							var ci = 0;
							while (ci < codeBytes.length) {
								if (codeBytes.get(ci) == BbcWriter.OP_MATCH_VARIANT) {
									hasMatchVariant = true;
								}
								ci = ci + 1;
							}
						}
						assertTrue("pos EEnumIndex emits OP_MATCH_VARIANT", hasMatchVariant, "missing OP_MATCH_VARIANT");
					case Err(e):
						assertTrue("pos EEnumIndex decode", false, e.code + ": " + e.message);
				}
			case Err(e): assertTrue("pos EEnumIndex emits OP_MATCH_VARIANT", false, "unexpected Err " + e.code);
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
								var bidOk = false;
								switch (BbcWriter.encodeBid128("123.45")) {
									case Ok(expectedBid):
										if (dmDA.functions.length > 0 && expectedBid.length == 16) {
											var bc = dmDA.functions[0].code;
											var bi = 0;
											while (bi + 18 <= bc.length) {
												if (bc.get(bi) == BbcWriter.OP_CONST_DECIMAL128 && bc.get(bi + 1) == BbcWriter.DEC128_TAG_BID128) {
													var allMatch = true;
													var bj = 0;
													while (bj < 16) {
														if (bc.get(bi + 2 + bj) != expectedBid.get(bj)) {
															allMatch = false;
															break;
														}
														bj = bj + 1;
													}
													if (allMatch) {
														bidOk = true;
														break;
													}
												}
												bi = bi + 1;
											}
										}
									case Err(_):
								}
								assertTrue("wu22 BODY uses inline DEC128_TAG_BID128", dmDA.bodyConsts.length == 0 && bidOk, "expected inline BID128");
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

	static function testThisAndReceiverCalls():Void {
		var sp = zeroSpan();
		var i32 = bir.IrTypes.IrType.TInt(32);
		var clsTy = bir.IrTypes.IrType.TClass("test.ReceiverCounter", []);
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
				ty: bir.IrTypes.IrType.TFn([for (ai in 0...argTys.length) { name: "a" + Std.string(ai), ty: argTys[ai], isOptional: false }], retTy),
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
					{kind: EField({kind: ELocal(objVar), ty: clsTy, span: sp, floatRole: FRNone, useMode: UMRead}, "add", false), ty: bir.IrTypes.IrType.TFn([{ name: "a0", ty: i32, isOptional: false }], i32), span: sp, floatRole: FRNone, useMode: UMRead},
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
			fullName: "test.ReceiverCounter",
			pack: ["test"],
			name: "ReceiverCounter",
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
			filePath: "receiver_calls.beep",
			imports: [],
			decls: [bir.IrAst.IrTypeDecl.IDClass(cls)],
			dataTables: [],
			span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [mod],
			mainModule: "test",
			mainType: "test.ReceiverCounter"
		};

		switch (BirToBbc.emit(prog, {skipVerify: true})) {
			case Err(e):
				assertTrue("receiver emit", false, e.code + ": " + e.message);
			case Ok(r):
				switch (BbcReader.decode(r.bytes)) {
					case Err(e):
						assertTrue("receiver decode", false, e.code + ": " + e.message);
					case Ok(dm):
						assertTrue("receiver decoded functions >= 6", dm.functions.length >= 6, "len=" + dm.functions.length);
						var foundChain = false;
						var foundCallAdd = false;
						var fi = 0;
						while (fi < dm.functions.length) {
							var f = dm.functions[fi];
							if (f.name == "test.ReceiverCounter.chain") {
								foundChain = true;
								assertTrue("receiver chain code non-empty", f.code.length > 0, "empty code");
							}
							if (f.name == "test.ReceiverCounter.callAdd") {
								foundCallAdd = true;
								assertTrue("receiver callAdd code non-empty", f.code.length > 0, "empty code");
							}
							fi = fi + 1;
						}
						assertTrue("receiver chain function emitted", foundChain, "missing test.ReceiverCounter.chain");
						assertTrue("receiver callAdd function emitted", foundCallAdd, "missing test.ReceiverCounter.callAdd");
				}
		}
	}

	static function mkRmTestField(name:String, body:IrExpr, retTy:bir.IrTypes.IrType, order:Int):IrField {
		var fn:IrFunc = {args: [], retTy: retTy, body: body, span: zeroSpan()};
		return {
			name: name,
			meta: [],
			isPublic: true,
			isStatic: true,
			isFinal: false,
			isInline: false,
			isOverride: false,
			isExtern: false,
			ty: bir.IrTypes.IrType.TFn([], retTy),
			kind: IFKMethod(fn),
			init: null,
			declOrder: order,
			span: zeroSpan()
		};
	}

	static function testIncDecAssignSpread():Void {
		var sp = zeroSpan();
		var i32:bir.IrTypes.IrType = bir.IrTypes.IrType.TInt(32);
		var f64:bir.IrTypes.IrType = bir.IrTypes.IrType.TFloat(FloatRole.FRNone);
		var arrTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("Array", [i32]);
		var objTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("test.Box", []);
		var mk = function(kind:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: kind, ty: ty, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead};
		};

		// Postfix x++ returns old value (10), then prefix ++x returns 12
		var vX:IrVar = {id: 100, name: "x", ty: i32, isMutable: true, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMReadWrite, span: sp};
		var vA:IrVar = {id: 101, name: "a", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var vB:IrVar = {id: 102, name: "b", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var incDecBody = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EVar(vX, mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(10)), i32)), bir.IrTypes.IrType.TVoid),
			mk(bir.IrAst.IrExprKind.EVar(vA, mk(bir.IrAst.IrExprKind.EUnOp(bir.IrAst.IrUnOp.UOIncrement, true, mk(bir.IrAst.IrExprKind.ELocal(vX), i32)), i32)), bir.IrTypes.IrType.TVoid),
			mk(bir.IrAst.IrExprKind.EVar(vB, mk(bir.IrAst.IrExprKind.EUnOp(bir.IrAst.IrUnOp.UOIncrement, false, mk(bir.IrAst.IrExprKind.ELocal(vX), i32)), i32)), bir.IrTypes.IrType.TVoid),
			mk(bir.IrAst.IrExprKind.EReturn(mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAdd, mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOMul, mk(bir.IrAst.IrExprKind.ELocal(vA), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(100)), i32)), i32), mk(bir.IrAst.IrExprKind.ELocal(vB), i32)), i32)), bir.IrTypes.IrType.TVoid)
		]), i32);

		// Float: f = 1.0; f += 1.5; f++; -> returns 2.5 (old value of postfix f++)
		var vF:IrVar = {id: 103, name: "f", ty: f64, isMutable: true, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMReadWrite, span: sp};
		var fIncBody = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EVar(vF, mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat("1.0")), f64)), bir.IrTypes.IrType.TVoid),
			mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAssignOp(bir.IrAst.IrBinOp.BOAdd), mk(bir.IrAst.IrExprKind.ELocal(vF), f64), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat("1.5")), f64)), f64),
			mk(bir.IrAst.IrExprKind.EReturn(mk(bir.IrAst.IrExprKind.EUnOp(bir.IrAst.IrUnOp.UOIncrement, true, mk(bir.IrAst.IrExprKind.ELocal(vF), f64)), f64)), bir.IrTypes.IrType.TVoid)
		]), f64);

		// Static spread: [1, ...[2, 3], 4][2] -> 3
		var spreadStaticBody = mk(bir.IrAst.IrExprKind.EReturn(
			mk(bir.IrAst.IrExprKind.EArray(
				mk(bir.IrAst.IrExprKind.EArrayDecl([
					mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32),
					mk(bir.IrAst.IrExprKind.EUnOp(bir.IrAst.IrUnOp.UOSpread, false, mk(bir.IrAst.IrExprKind.EArrayDecl([
						mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(2)), i32),
						mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(3)), i32)
					]), arrTy)), arrTy),
					mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(4)), i32)
				]), arrTy),
				mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(2)), i32)
			), i32)
		), bir.IrTypes.IrType.TVoid);

		// obj.arr[0] = 99 (verifies OP_INDEX_SET followed by OP_FIELD_SET writeback)
		var vObj:IrVar = {id: 104, name: "obj", ty: objTy, isMutable: true, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMReadWrite, span: sp};
		var objArrAssignBody = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EBinOp(
				bir.IrAst.IrBinOp.BOAssign,
				mk(bir.IrAst.IrExprKind.EArray(
					mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ELocal(vObj), objTy), "arr", false), arrTy),
					mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(0)), i32)
				), i32),
				mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(99)), i32)
			), i32)
		]), i32);

		var cls:IrClassDecl = {
			typeId: 20, fullName: "test.IncDecSpread", pack: ["test"], name: "IncDecSpread",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				mkRmTestField("incDec", incDecBody, i32, 0),
				mkRmTestField("fInc", fIncBody, f64, 1),
				mkRmTestField("spreadStatic", spreadStaticBody, i32, 2),
				mkRmTestField("objArrAssign", objArrAssignBody, i32, 3)
			],
			declOrder: 0, span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [{name: "test", fileIdx: 0, filePath: "inc_dec_spread.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(cls)], dataTables: [], span: sp}],
			mainModule: "test",
			mainType: "test.IncDecSpread"
		};
		switch (BirToBbc.emit(prog, {skipVerify: true})) {
			case Err(e):
				assertTrue("incdec emit", false, e.code + ": " + e.message);
			case Ok(r):
				assertVmI32("incdec x++ then ++x == 1012", r.bytes, "test.IncDecSpread.incDec", [], 1012);
				assertVmF64("incdec f+=1.5; f++ == 2.5", r.bytes, "test.IncDecSpread.fInc", [], 2.5);
				assertVmI32("incdec static spread [1,...[2,3],4][2] == 3", r.bytes, "test.IncDecSpread.spreadStatic", [], 3);
				switch (BbcReader.decode(r.bytes)) {
					case Ok(dm):
						var foundIndexSet = false;
						var foundFieldSetAfter = false;
						var fi = 0;
						while (fi < dm.functions.length) {
							if (dm.functions[fi].name == "test.IncDecSpread.objArrAssign") {
								var code = dm.functions[fi].code;
								var bi = 0;
								while (bi < code.length) {
									var op = code.get(bi);
									if (op == BbcWriter.OP_INDEX_SET) foundIndexSet = true;
									if (foundIndexSet && op == BbcWriter.OP_FIELD_SET) foundFieldSetAfter = true;
									bi = bi + 1;
								}
							}
							fi = fi + 1;
						}
						assertTrue("incdec obj.arr[0]=99 emits OP_INDEX_SET then OP_FIELD_SET", foundIndexSet && foundFieldSetAfter, "indexSet=" + foundIndexSet + " fieldSetAfter=" + foundFieldSetAfter);
					case Err(e):
						assertTrue("incdec decode objArrAssign", false, e.message);
				}
		}

		// Negative: standalone UOSpread must emit UNSUPPORTED_UNOP
		var badSpreadCls:IrClassDecl = {
			typeId: 21, fullName: "test.BadSpread", pack: ["test"], name: "BadSpread",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [mkRmTestField("bad", mk(bir.IrAst.IrExprKind.EUnOp(bir.IrAst.IrUnOp.UOSpread, false, mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32)), i32), i32, 0)],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "bad_spread.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(badSpreadCls)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.BadSpread"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("incdec standalone spread rejected", e.code == "UNSUPPORTED_UNOP", "code=" + e.code);
			case Ok(_):
				assertTrue("incdec standalone spread rejected", false, "expected error");
		}

		// Negative: illegal assignment target must emit UNSUPPORTED_ASSIGN_TARGET
		var badAssignCls:IrClassDecl = {
			typeId: 22, fullName: "test.BadAssign", pack: ["test"], name: "BadAssign",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [mkRmTestField("bad", mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAssign, mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(2)), i32)), i32), i32, 0)],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "bad_assign.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(badAssignCls)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.BadAssign"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("incdec illegal assign target rejected", e.code == "UNSUPPORTED_ASSIGN_TARGET", "code=" + e.code);
			case Ok(_):
				assertTrue("incdec illegal assign target rejected", false, "expected error");
		}
	}

	static function testEnumAndNewCtor():Void {
		var sp = zeroSpan();
		var i32:bir.IrTypes.IrType = bir.IrTypes.IrType.TInt(32);
		var enumTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TEnum("test.BoxEnum", []);
		var mk = function(kind:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: kind, ty: ty, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead};
		};
		var argV:IrVar = {id: 299, name: "v", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var enDecl:bir.IrAst.IrEnumDecl = {
			typeId: 30, fullName: "test.BoxEnum", pack: ["test"], name: "BoxEnum",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RREnum, capFlags: CapFlags.NONE, typeParams: [],
			ctors: [
				{name: "Empty", index: 0, args: [], ty: enumTy, declOrder: 0, span: sp},
				{name: "Val", index: 1, args: [argV], ty: bir.IrTypes.IrType.TFn([{name: "v", ty: i32, isOptional: false}], enumTy), declOrder: 1, span: sp}
			],
			declOrder: 0, span: sp
		};
		var valCtorCall = mk(bir.IrAst.IrExprKind.ECall(
			mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ETypeExpr("test.BoxEnum"), enumTy), "Val", true), enumTy),
			[mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(42)), i32)]
		), enumTy);
		var vE:IrVar = {id: 200, name: "e", ty: enumTy, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var enumReadBody = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EVar(vE, valCtorCall), bir.IrTypes.IrType.TVoid),
			mk(bir.IrAst.IrExprKind.EReturn(mk(bir.IrAst.IrExprKind.EBinOp(
				bir.IrAst.IrBinOp.BOAdd,
				mk(bir.IrAst.IrExprKind.EEnumIndex(mk(bir.IrAst.IrExprKind.ELocal(vE), enumTy)), i32),
				mk(bir.IrAst.IrExprKind.EEnumParameter(mk(bir.IrAst.IrExprKind.ELocal(vE), enumTy), "test.BoxEnum", "Val", 0), i32)
			), i32)), bir.IrTypes.IrType.TVoid)
		]), i32);

		// Class with explicit ctor
		var ctorArg:IrVar = {id: 201, name: "x", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var ctorFn:IrFunc = {
			args: [ctorArg], retTy: bir.IrTypes.IrType.TVoid,
			body: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICNull), bir.IrTypes.IrType.TVoid),
			span: sp
		};
		var baseCls:IrClassDecl = {
			typeId: 31, fullName: "test.BaseItem", pack: ["test"], name: "BaseItem",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRPlainClass,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKNormal,
			typeParams: [], superClass: null, interfaces: [],
			ctor: {name: "new", meta: [], isPublic: true, isStatic: false, isFinal: false, isInline: false, isOverride: false, isExtern: false, ty: bir.IrTypes.IrType.TFn([{name: "x", ty: i32, isOptional: false}], bir.IrTypes.IrType.TVoid), kind: IrFieldKind.IFKMethod(ctorFn), init: null, declOrder: 0, span: sp},
			fields: [{name: "v", meta: [], isPublic: true, isStatic: false, isFinal: false, isInline: false, isOverride: false, isExtern: false, ty: i32, kind: IrFieldKind.IFKVar(false, false), init: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(7)), i32), declOrder: 1, span: sp}],
			statics: [], declOrder: 1, span: sp
		};
		var subCls:IrClassDecl = {
			typeId: 32, fullName: "test.SubItem", pack: ["test"], name: "SubItem",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRPlainClass,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKNormal,
			typeParams: [], superClass: bir.IrTypes.IrType.TClass("test.BaseItem", []), interfaces: [],
			ctor: null,
			fields: [],
			statics: [], declOrder: 2, span: sp
		};
		var driverCls:IrClassDecl = {
			typeId: 33, fullName: "test.EnumCtor", pack: ["test"], name: "EnumCtor",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				mkRmTestField("enumRead", enumReadBody, i32, 0),
				mkRmTestField("makeSub", mk(bir.IrAst.IrExprKind.EReturn(mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ENew("test.SubItem", [], [mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(9)), i32)]), bir.IrTypes.IrType.TClass("test.SubItem", [])), "v", false), i32)), bir.IrTypes.IrType.TVoid), i32, 1)
			],
			declOrder: 3, span: sp
		};
		var prog:IrProgram = {
			formatVersion: 1,
			modules: [{name: "test", fileIdx: 0, filePath: "enum_ctor.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDEnum(enDecl), bir.IrAst.IrTypeDecl.IDClass(baseCls), bir.IrAst.IrTypeDecl.IDClass(subCls), bir.IrAst.IrTypeDecl.IDClass(driverCls)], dataTables: [], span: sp}],
			mainModule: "test", mainType: "test.EnumCtor"
		};
		switch (BirToBbc.emit(prog, {skipVerify: true})) {
			case Err(e):
				assertTrue("enum-ctor emit", false, e.code + ": " + e.message);
			case Ok(r):
				assertVmI32("enum-ctor enum tag(1)+payload(42)==43", r.bytes, "test.EnumCtor.enumRead", [], 43);
				assertVmI32("enum-ctor inherited ctor + default field v==7", r.bytes, "test.EnumCtor.makeSub", [], 7);
		}

		// Negative: class with NO constructor must fail with UNRESOLVED_CONSTRUCTOR (no fake OP_RECORD_NEW)
		var noCtorCls:IrClassDecl = {
			typeId: 34, fullName: "test.NoCtor", pack: ["test"], name: "NoCtor",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRPlainClass,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKNormal,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [{name: "x", meta: [], isPublic: true, isStatic: false, isFinal: false, isInline: false, isOverride: false, isExtern: false, ty: i32, kind: IrFieldKind.IFKVar(false, false), init: null, declOrder: 0, span: sp}],
			statics: [], declOrder: 0, span: sp
		};
		var badNewDriver:IrClassDecl = {
			typeId: 35, fullName: "test.MissingCtor", pack: ["test"], name: "MissingCtor",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [mkRmTestField("bad", mk(bir.IrAst.IrExprKind.ENew("test.NoCtor", [], [mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32)]), bir.IrTypes.IrType.TClass("test.NoCtor", [])), bir.IrTypes.IrType.TClass("test.NoCtor", []), 0)],
			declOrder: 1, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "missing_ctor.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(noCtorCls), bir.IrAst.IrTypeDecl.IDClass(badNewDriver)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.MissingCtor"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("enum-ctor missing ctor rejected", e.code == "UNRESOLVED_CONSTRUCTOR", "code=" + e.code);
			case Ok(_):
				assertTrue("enum-ctor missing ctor rejected", false, "expected error");
		}
	}

	static function testFloatAndDecimal128():Void {
		var sp = zeroSpan();
		var f64:bir.IrTypes.IrType = bir.IrTypes.IrType.TFloat(FloatRole.FRNone);
		var decTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("std.Decimal128", []);
		var mk = function(kind:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: kind, ty: ty, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead};
		};

		// Invalid float literal must error (never silently emit 0.0)
		var badFloatCls:IrClassDecl = {
			typeId: 40, fullName: "test.BadFloat", pack: ["test"], name: "BadFloat",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [mkRmTestField("bad", mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat("not_a_float")), f64), f64, 0)],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "bad_float.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(badFloatCls)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.BadFloat"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("float-dec invalid float rejected", e.code == "INVALID_FLOAT_LITERAL", "code=" + e.code);
			case Ok(_):
				assertTrue("float-dec invalid float rejected", false, "expected error");
		}

		// Valid Decimal128 roundtrip
		var rawDec = "123.456789012345678901234567890";
		var decCls:IrClassDecl = {
			typeId: 41, fullName: "test.DecimalLit", pack: ["test"], name: "DecimalLit",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [mkRmTestField("dec", mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat(rawDec)), decTy), decTy, 0)],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "decimal_lit.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(decCls)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.DecimalLit"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("float-dec Decimal128 emit", false, e.code + ": " + e.message);
			case Ok(r):
				switch (BbcReader.decode(r.bytes)) {
					case Err(e):
						assertTrue("float-dec Decimal128 decode", false, e.message);
					case Ok(dm):
						var expBid = switch (BbcWriter.encodeBid128(rawDec)) {
							case Ok(b): b;
							case Err(msg):
								assertTrue("float-dec Decimal128 encodeBid128", false, msg);
								null;
						};
						var foundBid128 = false;
						if (expBid != null) {
							var fi = 0;
							while (fi < dm.functions.length) {
								var fcode = dm.functions[fi].code;
								var bi = 0;
								while (bi + 18 <= fcode.length) {
									if (fcode.get(bi) == BbcWriter.OP_CONST_DECIMAL128 && fcode.get(bi + 1) == BbcWriter.DEC128_TAG_BID128) {
										var match = true;
										var ki = 0;
										while (ki < 16) {
											if (fcode.get(bi + 2 + ki) != expBid.get(ki)) {
												match = false;
												break;
											}
											ki = ki + 1;
										}
										if (match) {
											foundBid128 = true;
										}
									}
									bi = bi + 1;
								}
								fi = fi + 1;
							}
						}
						assertTrue("float-dec Decimal128 BID128 roundtrip", foundBid128, "missing BID128 bytes for " + rawDec);
				}
		}

		// Int64 cast is now supported and emits CAST_TO_I64_CHECKED
		var i64CastCls:IrClassDecl = {
			typeId: 42, fullName: "test.I64Cast", pack: ["test"], name: "I64Cast",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [mkRmTestField("ok", mk(bir.IrAst.IrExprKind.ECast(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), bir.IrTypes.IrType.TInt(32)), bir.IrTypes.IrType.TInt(64), bir.IrTypes.CastKind.CKNumericConvert), bir.IrTypes.IrType.TInt(64)), bir.IrTypes.IrType.TInt(64), 0)],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "i64_cast.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(i64CastCls)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.I64Cast"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("float-dec Int64 cast emitted", false, e.code + ": " + e.message);
			case Ok(_):
				assertTrue("float-dec Int64 cast emitted", true, "");
		}
	}

	static function testArrayNewAndTypedArray():Void {
		var sp = zeroSpan();
		var i32:bir.IrTypes.IrType = bir.IrTypes.IrType.TInt(32);
		var f32:bir.IrTypes.IrType = bir.IrTypes.IrType.TFloat(FloatRole.FRValue);
		var arrTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("Array", [i32]);
		var i32ArrTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("std.typed.Int32Array", []);
		var f32ArrTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("std.typed.Float32Array", []);
		var mk = function(kind:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: kind, ty: ty, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead};
		};
		var capBody = mk(bir.IrAst.IrExprKind.ECall(
			mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ETypeExpr("MutArray"), arrTy), "new", true), arrTy),
			[mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(16)), i32)]
		), arrTy);
		var initBody = mk(bir.IrAst.IrExprKind.EReturn(
			mk(bir.IrAst.IrExprKind.EArray(
				mk(bir.IrAst.IrExprKind.ECall(
					mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ETypeExpr("Array"), arrTy), "new", true), arrTy),
					[mk(bir.IrAst.IrExprKind.EArrayDecl([
						mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(10)), i32),
						mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(20)), i32)
					]), arrTy)]
				), arrTy),
				mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32)
			), i32)
		), bir.IrTypes.IrType.TVoid);
		var i32OfBody = mk(bir.IrAst.IrExprKind.ECall(
			mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ETypeExpr("Int32Array"), i32ArrTy), "of", true), i32ArrTy),
			[mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(2)), i32)]
		), i32ArrTy);
		var f32OfBody = mk(bir.IrAst.IrExprKind.ECall(
			mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ETypeExpr("Float32Array"), f32ArrTy), "of", true), f32ArrTy),
			[mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat("1.5")), f32)]
		), f32ArrTy);
		var cls:IrClassDecl = {
			typeId: 50, fullName: "test.ArrInit", pack: ["test"], name: "ArrInit",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				mkRmTestField("cap", capBody, arrTy, 0),
				mkRmTestField("initArr", initBody, i32, 1),
				mkRmTestField("i32Of", i32OfBody, i32ArrTy, 2),
				mkRmTestField("f32Of", f32OfBody, f32ArrTy, 3)
			],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "arr_init.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(cls)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.ArrInit"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("arr-init emit", false, e.code + ": " + e.message);
			case Ok(r):
				assertVmI32("arr-init Array.new([10,20])[1] == 20", r.bytes, "test.ArrInit.initArr", [], 20);
				switch (BbcReader.decode(r.bytes)) {
					case Err(e):
						assertTrue("arr-init decode", false, e.message);
					case Ok(dm):
						var hasMutCapHost = false;
						var hasI32TypedOf = false;
						var hasF32TypedOf = false;
						var pi = 0;
						while (pi < dm.poolStrings.length) {
							var ps = dm.poolStrings[pi];
							if (ps == "MutArray.new") hasMutCapHost = true;
							if (ps == "std.typed.Int32Array.of") hasI32TypedOf = true;
							if (ps == "std.typed.Float32Array.of") hasF32TypedOf = true;
							pi = pi + 1;
						}
						assertTrue("arr-init MutArray.new(16) preserves host call", hasMutCapHost, "missing MutArray.new");
						assertTrue("arr-init Int32Array.of uses typed host call", hasI32TypedOf, "missing std.typed.Int32Array.of");
						assertTrue("arr-init Float32Array.of uses typed host call", hasF32TypedOf, "missing std.typed.Float32Array.of");
				}
		}
	}

	static function execVmWithHeap(name:String, bbc:Bytes, fnName:String, args:Array<VmSavedSlot>):{slot:Null<VmSavedSlot>, errCode:Null<VmExec.VmExecErrorCode>, errMsg:String, liveObjects:Int} {
		var dm = switch (BbcReader.decode(bbc)) {
			case Ok(d): d;
			case Err(e):
				assertTrue(name, false, "decode: " + e.message);
				return {slot: null, errCode: null, errMsg: e.message, liveObjects: -1};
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
			return {slot: null, errCode: null, errMsg: "function not found", liveObjects: -1};
		}
		var flatMod = switch (VmLower.lowerModule(dm, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(fm): fm;
			case Err(e):
				assertTrue(name, false, "lower: " + e.message);
				return {slot: null, errCode: null, errMsg: e.message, liveObjects: -1};
		};
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(e):
				assertTrue(name, false, "cfg: " + e.message);
				return {slot: null, errCode: null, errMsg: e.message, liveObjects: -1};
		};
		var meter = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig())) {
			case Ok(m): m;
			case Err(e):
				assertTrue(name, false, "meter: " + e.message);
				return {slot: null, errCode: null, errMsg: e.message, liveObjects: -1};
		};
		var mem = new VmPagedMemory(cfg);
		var heap = new VmSlabHeap(mem);
		var locals = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		var ai = 0;
		while (ai < args.length) {
			var a = args[ai];
			if (a.tag == VmMemory.TAG_BOOL) {
				locals.pushBool(a.lo != 0);
			} else if (a.tag == VmMemory.TAG_I32) {
				locals.pushI32(a.lo);
			} else if (a.tag == VmMemory.TAG_F64) {
				locals.pushF64(a.f64);
			}
			ai = ai + 1;
		}
		return switch (VmExec.execModuleEx(flatMod, fnIdx, cfg, meter, heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES)) {
			case Ok(res):
				var popped = VmExecCallFrame.popSaved(res.slots);
				if (popped != null) {
					VmExecCallFrame.releaseSlotRaw(popped.tag, popped.lo, new VmExec.VmSliceTable(), heap);
				}
				{slot: popped, errCode: null, errMsg: "", liveObjects: heap.liveObjects};
			case Err(e):
				{slot: null, errCode: e.code, errMsg: e.message, liveObjects: heap.liveObjects};
		};
	}

	static function testNumericCasts():Void {
		var sp = zeroSpan();
		var i32 = bir.IrTypes.IrType.TInt(32);
		var i64 = bir.IrTypes.IrType.TInt(64);
		var u64 = bir.IrTypes.IrType.TAbstract("UInt64", [], i64);
		var f64 = bir.IrTypes.IrType.TFloat(FloatRole.FRValue);
		var mk = function(k:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: k, ty: ty, span: sp, floatRole: FRNone, useMode: UMRead};
		};
		var i32ToI64Neg = mk(bir.IrAst.IrExprKind.ECast(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(-42)), i32), i64, bir.IrTypes.CastKind.CKNumericConvert), i64);
		var i64ToU64Pos = mk(bir.IrAst.IrExprKind.ECast(
			mk(bir.IrAst.IrExprKind.ECast(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(12345)), i32), i64, bir.IrTypes.CastKind.CKNumericConvert), i64),
			u64, bir.IrTypes.CastKind.CKNumericConvert
		), u64);
		var i64ToU64Neg = mk(bir.IrAst.IrExprKind.ECast(
			mk(bir.IrAst.IrExprKind.ECast(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(-1)), i32), i64, bir.IrTypes.CastKind.CKNumericConvert), i64),
			u64, bir.IrTypes.CastKind.CKNumericConvert
		), u64);
		var f64ToI64Pos = mk(bir.IrAst.IrExprKind.ECast(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat("4294967297.75")), f64), i64, bir.IrTypes.CastKind.CKNumericConvert), i64);
		var f64ToI64Neg = mk(bir.IrAst.IrExprKind.ECast(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat("-9223372036854775808.0")), f64), i64, bir.IrTypes.CastKind.CKNumericConvert), i64);
		var f64ToI64Ovf = mk(bir.IrAst.IrExprKind.ECast(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat("9223372036854775808.0")), f64), i64, bir.IrTypes.CastKind.CKNumericConvert), i64);
		var cls:IrClassDecl = {
			typeId: 51, fullName: "test.NumCast", pack: ["test"], name: "NumCast",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				mkRmTestField("i32ToI64Neg", i32ToI64Neg, i64, 0),
				mkRmTestField("i64ToU64Pos", i64ToU64Pos, u64, 1),
				mkRmTestField("i64ToU64Neg", i64ToU64Neg, u64, 2),
				mkRmTestField("f64ToI64Pos", f64ToI64Pos, i64, 3),
				mkRmTestField("f64ToI64Neg", f64ToI64Neg, i64, 4),
				mkRmTestField("f64ToI64Ovf", f64ToI64Ovf, i64, 5)
			],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "num_cast.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(cls)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.NumCast"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("num-cast emit", false, e.code + ": " + e.message);
			case Ok(r):
				var s1 = execVmWithHeap("num-cast i32(-42) -> i64", r.bytes, "test.NumCast.i32ToI64Neg", []);
				assertTrue("num-cast i32(-42) -> i64", s1.errCode == null && s1.slot != null && s1.slot.tag == VmMemory.TAG_I64 && s1.slot.lo == -42 && s1.slot.hi == -1, "unexpected result");
				var s2 = execVmWithHeap("num-cast i64(12345) -> u64", r.bytes, "test.NumCast.i64ToU64Pos", []);
				assertTrue("num-cast i64(12345) -> u64", s2.errCode == null && s2.slot != null && s2.slot.tag == VmMemory.TAG_U64 && s2.slot.lo == 12345 && s2.slot.hi == 0, "unexpected result");
				var s3 = execVmWithHeap("num-cast i64(-1) -> u64 checked trap", r.bytes, "test.NumCast.i64ToU64Neg", []);
				assertTrue("num-cast i64(-1) -> u64 checked trap", s3.errCode == VmExec.VmExecErrorCode.VM_EXEC_PANIC, "expected VM_EXEC_PANIC");
				var s4 = execVmWithHeap("num-cast f64(2^32+1.75) -> i64", r.bytes, "test.NumCast.f64ToI64Pos", []);
				assertTrue("num-cast f64(2^32+1.75) -> i64", s4.errCode == null && s4.slot != null && s4.slot.tag == VmMemory.TAG_I64 && s4.slot.lo == 1 && s4.slot.hi == 1, "unexpected result");
				var s5 = execVmWithHeap("num-cast f64(-2^63) -> i64", r.bytes, "test.NumCast.f64ToI64Neg", []);
				assertTrue("num-cast f64(-2^63) -> i64", s5.errCode == null && s5.slot != null && s5.slot.tag == VmMemory.TAG_I64 && s5.slot.lo == 0 && s5.slot.hi == -2147483648, "unexpected result");
				var s6 = execVmWithHeap("num-cast f64(2^63) -> i64 checked trap", r.bytes, "test.NumCast.f64ToI64Ovf", []);
				assertTrue("num-cast f64(2^63) -> i64 checked trap", s6.errCode == VmExec.VmExecErrorCode.VM_EXEC_PANIC, "expected VM_EXEC_PANIC");
		}
	}

	static function testTryThrow():Void {
		var sp = zeroSpan();
		var i32 = bir.IrTypes.IrType.TInt(32);
		var strTy = bir.IrTypes.IrType.TString;
		var mk = function(k:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: k, ty: ty, span: sp, floatRole: FRNone, useMode: UMRead};
		};
		// 1. Normal path: try { 77 } catch (e) { 99 } => 77
		var e1:IrVar = {id: 901, name: "e", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var normalTry = mk(bir.IrAst.IrExprKind.ETry(
			mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(77)), i32),
			[{local: e1, body: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(99)), i32), span: sp}]
		), i32);

		// 2. Caught throw: try { throw 42 } catch (e) { e + 1 } => 43
		var e2:IrVar = {id: 902, name: "e", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var caughtTry = mk(bir.IrAst.IrExprKind.ETry(
			mk(bir.IrAst.IrExprKind.EThrow(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(42)), i32)), i32),
			[{local: e2, body: mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAdd, mk(bir.IrAst.IrExprKind.ELocal(e2), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32)), i32), span: sp}]
		), i32);

		// 3a. Nested try: inner catches, outer unaffected => 10 + 20 = 30
		var e3o:IrVar = {id: 903, name: "eo", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var e3i:IrVar = {id: 904, name: "ei", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var nestedInnerCatch = mk(bir.IrAst.IrExprKind.ETry(
			mk(bir.IrAst.IrExprKind.EBinOp(
				bir.IrAst.IrBinOp.BOAdd,
				mk(bir.IrAst.IrExprKind.ETry(
					mk(bir.IrAst.IrExprKind.EThrow(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(10)), i32)), i32),
					[{local: e3i, body: mk(bir.IrAst.IrExprKind.ELocal(e3i), i32), span: sp}]
				), i32),
				mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(20)), i32)
			), i32),
			[{local: e3o, body: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(-999)), i32), span: sp}]
		), i32);

		// 3b. Nested try re-throw: inner catches and re-throws e+5, outer catches => 15
		var e4o:IrVar = {id: 905, name: "eo", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var e4i:IrVar = {id: 906, name: "ei", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var nestedRethrow = mk(bir.IrAst.IrExprKind.ETry(
			mk(bir.IrAst.IrExprKind.ETry(
				mk(bir.IrAst.IrExprKind.EThrow(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(10)), i32)), i32),
				[{local: e4i, body: mk(bir.IrAst.IrExprKind.EThrow(mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAdd, mk(bir.IrAst.IrExprKind.ELocal(e4i), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(5)), i32)), i32)), i32), span: sp}]
			), i32),
			[{local: e4o, body: mk(bir.IrAst.IrExprKind.ELocal(e4o), i32), span: sp}]
		), i32);

		// 4. Uncaught throw with heap String payload => VM_EXEC_PANIC, liveObjects == 0
		var uncaughtThrow = mk(bir.IrAst.IrExprKind.EThrow(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICString("boom-uncaught")), strTy)), i32);

		var cls:IrClassDecl = {
			typeId: 52, fullName: "test.TryThrow", pack: ["test"], name: "TryThrow",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				mkRmTestField("normalTry", normalTry, i32, 0),
				mkRmTestField("caughtTry", caughtTry, i32, 1),
				mkRmTestField("nestedInnerCatch", nestedInnerCatch, i32, 2),
				mkRmTestField("nestedRethrow", nestedRethrow, i32, 3),
				mkRmTestField("uncaughtThrow", uncaughtThrow, i32, 4)
			],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "test", fileIdx: 0, filePath: "try_throw.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(cls)], dataTables: [], span: sp}], mainModule: "test", mainType: "test.TryThrow"}, {skipVerify: true})) {
			case Err(e):
				assertTrue("try-throw emit", false, e.code + ": " + e.message);
			case Ok(r):
				var r1 = execVmWithHeap("try-throw normalTry", r.bytes, "test.TryThrow.normalTry", []);
				assertTrue("try-throw normalTry == 77 & liveObjects == 0", r1.errCode == null && r1.slot != null && r1.slot.tag == VmMemory.TAG_I32 && r1.slot.lo == 77 && r1.liveObjects == 0, "live=" + r1.liveObjects);
				var r2 = execVmWithHeap("try-throw caughtTry", r.bytes, "test.TryThrow.caughtTry", []);
				assertTrue("try-throw caughtTry == 43 & liveObjects == 0", r2.errCode == null && r2.slot != null && r2.slot.tag == VmMemory.TAG_I32 && r2.slot.lo == 43 && r2.liveObjects == 0, "live=" + r2.liveObjects);
				var r3 = execVmWithHeap("try-throw nestedInnerCatch", r.bytes, "test.TryThrow.nestedInnerCatch", []);
				assertTrue("try-throw nestedInnerCatch == 30 & liveObjects == 0", r3.errCode == null && r3.slot != null && r3.slot.tag == VmMemory.TAG_I32 && r3.slot.lo == 30 && r3.liveObjects == 0, "live=" + r3.liveObjects);
				var r4 = execVmWithHeap("try-throw nestedRethrow", r.bytes, "test.TryThrow.nestedRethrow", []);
				assertTrue("try-throw nestedRethrow == 15 & liveObjects == 0", r4.errCode == null && r4.slot != null && r4.slot.tag == VmMemory.TAG_I32 && r4.slot.lo == 15 && r4.liveObjects == 0, "live=" + r4.liveObjects);
				var r5 = execVmWithHeap("try-throw uncaughtThrow", r.bytes, "test.TryThrow.uncaughtThrow", []);
				assertTrue("try-throw uncaughtThrow traps & liveObjects == 0", r5.errCode == VmExec.VmExecErrorCode.VM_EXEC_PANIC && r5.errMsg == "boom-uncaught" && r5.liveObjects == 0, "err=" + r5.errMsg + " live=" + r5.liveObjects);
		}
	}

	static function countOpcodeInBbc(bbcBytes:Bytes, targetOp:Int):Int {
		switch (BbcReader.decode(bbcBytes)) {
			case Err(_): return -1;
			case Ok(dm):
				var total = 0;
				var fi = 0;
				while (fi < dm.functions.length) {
					var fn = dm.functions[fi];
					var pos = 0;
					var len = fn.code.length;
					while (pos < len) {
						var op = fn.code.get(pos) & 0xFF;
						if (op == targetOp) total = total + 1;
						pos = pos + 1;
						if (op == BbcWriter.OP_CONST_BOOL
							|| op == BbcWriter.OP_BINOP
							|| op == BbcWriter.OP_CAST_NUMERIC
							|| op == BbcWriter.OP_FAULT_BOUNDARY) {
							pos = pos + 1;
						} else if (op == BbcWriter.OP_DROP_LOCAL
							|| op == BbcWriter.OP_MOVE_LOCAL
							|| op == BbcWriter.OP_LOCAL_GET
							|| op == BbcWriter.OP_LOCAL_LET
							|| op == BbcWriter.OP_LOCAL_SET
							|| op == BbcWriter.OP_CONST_I32
							|| op == BbcWriter.OP_CONST_F32
							|| op == BbcWriter.OP_CONST_STRING
							|| op == BbcWriter.OP_CONST_BYTES
							|| op == BbcWriter.OP_BLOCK
							|| op == BbcWriter.OP_WHILE_LOOP
							|| op == BbcWriter.OP_SWITCH_SCALAR
							|| op == BbcWriter.OP_OPTION_NONE
							|| op == BbcWriter.OP_OPTION_SOME
							|| op == BbcWriter.OP_RESULT_OK
							|| op == BbcWriter.OP_RESULT_ERR
							|| op == BbcWriter.OP_MATCH_VARIANT
							|| op == BbcWriter.OP_BREAK
							|| op == BbcWriter.OP_CONTINUE
							|| op == BbcWriter.OP_ENUM_NEW
							|| op == BbcWriter.OP_TUPLE_GET
							|| op == BbcWriter.OP_MAP_NEW
							|| op == BbcWriter.OP_DYN_BOX
							|| op == BbcWriter.OP_SLICE_VIEW) {
							pos = pos + 4;
						} else if (op == BbcWriter.OP_CONST_I64
							|| op == BbcWriter.OP_CONST_F64
							|| op == BbcWriter.OP_FIELD_GET
							|| op == BbcWriter.OP_FIELD_SET
							|| op == BbcWriter.OP_INTERFACE_CALL) {
							pos = pos + 8;
						} else if (op == BbcWriter.OP_ARRAY_NEW
							|| op == BbcWriter.OP_LAMBDA
							|| op == BbcWriter.OP_IF_EXPR
							|| op == BbcWriter.OP_CONST_DECIMAL128) {
							pos = pos + 5;
						} else if (op == BbcWriter.OP_CALL) {
							pos = pos + 9;
						} else if (op == BbcWriter.OP_RECORD_NEW || op == BbcWriter.OP_TUPLE_NEW) {
							var fCount = (fn.code.get(pos) & 0xFF)
								| ((fn.code.get(pos + 1) & 0xFF) << 8)
								| ((fn.code.get(pos + 2) & 0xFF) << 16)
								| ((fn.code.get(pos + 3) & 0xFF) << 24);
							pos = pos + 4 + fCount * 4;
						}
					}
					fi = fi + 1;
				}
				return total;
		}
	}

	static function testPerceusDropAndMove():Void {
		var sp = zeroSpan();
		var src = [
			"module perceus_test",
			"fn branchDrop(flag: Bool) -> Int {",
			"  let msg = \"hello-perceus\"",
			"  let arr = [10, 20, 30]",
			"  if flag {",
			"    let n = arr.length",
			"    n + msg.length",
			"  } else {",
			"    let m = arr.length",
			"    m",
			"  }",
			"}",
			"fn loopKeepAlive() -> Int {",
			"  let arr = [1, 2, 3, 4]",
			"  let s = \"loop\"",
			"  var sum = 0",
			"  var i = 0",
			"  while i < 4 {",
			"    sum = sum + arr[i]",
			"    i = i + 1",
			"  }",
			"  sum + s.length",
			"}",
			"fn moveTail() -> String {",
			"  let s = \"moved-val\"",
			"  return s",
			"}"
		].join("\n");
		var prog = compileSourceToBir(src, "perceus_test");
		assertTrue("perceus compile perceus_test", prog != null, "compileSourceToBir returned null");
		if (prog == null) return;

		var verifyRes = bir.BirVerify.verifyProgram(prog);
		switch (verifyRes) {
			case Err(e):
				assertTrue("perceus BirVerify.verify", false, e);
				return;
			case Ok(_):
				assertTrue("perceus BirVerify.verify", true, "ok");
		}

		switch (BirToBbc.emit(prog, {skipVerify: false})) {
			case Err(e):
				assertTrue("perceus BirToBbc.emit", false, e.code + ": " + e.message);
			case Ok(r):
				var dropCount = countOpcodeInBbc(r.bytes, BbcWriter.OP_DROP_LOCAL);
				var moveCount = countOpcodeInBbc(r.bytes, BbcWriter.OP_MOVE_LOCAL);
				assertTrue("perceus emits non-zero OP_DROP_LOCAL", dropCount > 0, "drops=" + dropCount);
				assertTrue("perceus emits non-zero OP_MOVE_LOCAL", moveCount > 0, "moves=" + moveCount);

				var rT = execVmWithHeap("perceus branchDrop(true)", r.bytes, "perceus_test.Perceus_test.branchDrop", [{tag: VmMemory.TAG_BOOL, lo: 1, hi: 0, f64: 0.0}]);
				assertTrue("perceus branchDrop(true) == 16 & live==0", rT.errCode == null && rT.slot != null && rT.slot.tag == VmMemory.TAG_I32 && rT.slot.lo == 16 && rT.liveObjects == 0, "live=" + rT.liveObjects + " err=" + rT.errMsg);

				var rF = execVmWithHeap("perceus branchDrop(false)", r.bytes, "perceus_test.Perceus_test.branchDrop", [{tag: VmMemory.TAG_BOOL, lo: 0, hi: 0, f64: 0.0}]);
				assertTrue("perceus branchDrop(false) == 3 & live==0", rF.errCode == null && rF.slot != null && rF.slot.tag == VmMemory.TAG_I32 && rF.slot.lo == 3 && rF.liveObjects == 0, "live=" + rF.liveObjects + " err=" + rF.errMsg);

				var rL = execVmWithHeap("perceus loopKeepAlive()", r.bytes, "perceus_test.Perceus_test.loopKeepAlive", []);
				assertTrue("perceus loopKeepAlive() == 14 & live==0", rL.errCode == null && rL.slot != null && rL.slot.tag == VmMemory.TAG_I32 && rL.slot.lo == 14 && rL.liveObjects == 0, "live=" + rL.liveObjects + " err=" + rL.errMsg);
		}
		var _spUnused = sp;
	}

	static function testStaticQualifiedAndInheritance():Void {
		var sp = zeroSpan();
		var i32:bir.IrTypes.IrType = bir.IrTypes.IrType.TInt(32);
		function mk(kind:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: kind, ty: ty, span: sp, floatRole: FRNone, useMode: UMRead};
		}

		// 1. Cross-module static call: caller calls Helper.add(10, 20) where Helper is declared as other.Helper
		var pA:IrVar = {id: 1, name: "a", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var pB:IrVar = {id: 2, name: "b", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var helperCls:IrClassDecl = {
			typeId: 60, fullName: "other.Helper", pack: ["other"], name: "Helper",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [{
				name: "add", meta: [], isPublic: true, isStatic: true, isFinal: false, isInline: false, isOverride: false, isExtern: false,
				ty: bir.IrTypes.IrType.TFn([{name: "a", ty: i32, isOptional: false}, {name: "b", ty: i32, isOptional: false}], i32),
				kind: IrFieldKind.IFKMethod({
					args: [pA, pB], retTy: i32,
					body: mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAdd, mk(bir.IrAst.IrExprKind.ELocal(pA), i32), mk(bir.IrAst.IrExprKind.ELocal(pB), i32)), i32),
					span: sp, resultEscape: bir.IrTypes.ResultEscapeKind.REValueResult
				}),
				init: null, declOrder: 0, span: sp
			}],
			declOrder: 0, span: sp
		};

		// 2. Inheritance chain: Child extends Base; Base.baseVal(this) => 41; caller calls Child.baseVal(c)
		var thisVar:IrVar = {id: 3, name: "this", ty: bir.IrTypes.IrType.TClass("app.Base", []), isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var baseCls:IrClassDecl = {
			typeId: 61, fullName: "app.Base", pack: ["app"], name: "Base",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRPlainClass,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKNormal,
			typeParams: [], superClass: null, interfaces: [],
			ctor: {
				name: "new", meta: [], isPublic: true, isStatic: false, isFinal: false, isInline: false, isOverride: false, isExtern: false,
				ty: bir.IrTypes.IrType.TFn([], bir.IrTypes.IrType.TVoid),
				kind: IrFieldKind.IFKMethod({
					args: [thisVar], retTy: bir.IrTypes.IrType.TVoid,
					body: mk(bir.IrAst.IrExprKind.EBlock([]), bir.IrTypes.IrType.TVoid),
					span: sp, resultEscape: bir.IrTypes.ResultEscapeKind.REValueResult
				}),
				init: null, declOrder: 0, span: sp
			},
			fields: [{
				name: "baseVal", meta: [], isPublic: true, isStatic: false, isFinal: false, isInline: false, isOverride: false, isExtern: false,
				ty: bir.IrTypes.IrType.TFn([], i32),
				kind: IrFieldKind.IFKMethod({
					args: [thisVar], retTy: i32,
					body: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(41)), i32),
					span: sp, resultEscape: bir.IrTypes.ResultEscapeKind.REValueResult
				}),
				init: null, declOrder: 1, span: sp
			}],
			statics: [],
			declOrder: 1, span: sp
		};
		var childThisVar:IrVar = {id: 5, name: "this", ty: bir.IrTypes.IrType.TClass("app.Child", []), isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var childCls:IrClassDecl = {
			typeId: 62, fullName: "app.Child", pack: ["app"], name: "Child",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRPlainClass,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKNormal,
			typeParams: [], superClass: bir.IrTypes.IrType.TClass("app.Base", []), interfaces: [],
			ctor: {
				name: "new", meta: [], isPublic: true, isStatic: false, isFinal: false, isInline: false, isOverride: false, isExtern: false,
				ty: bir.IrTypes.IrType.TFn([], bir.IrTypes.IrType.TVoid),
				kind: IrFieldKind.IFKMethod({
					args: [childThisVar], retTy: bir.IrTypes.IrType.TVoid,
					body: mk(bir.IrAst.IrExprKind.EBlock([]), bir.IrTypes.IrType.TVoid),
					span: sp, resultEscape: bir.IrTypes.ResultEscapeKind.REValueResult
				}),
				init: null, declOrder: 0, span: sp
			},
			fields: [], statics: [],
			declOrder: 2, span: sp
		};
		var cVar:IrVar = {id: 4, name: "c", ty: bir.IrTypes.IrType.TClass("app.Child", []), isMutable: false, isInout: false, isCaptured: false, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead, span: sp};
		var callStatic = mk(bir.IrAst.IrExprKind.ECall(
			mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ETypeExpr("Helper"), bir.IrTypes.IrType.TTypeRef(bir.IrTypes.IrType.TClass("Helper", []))), "add", true), bir.IrTypes.IrType.TFn([{name: "a", ty: i32, isOptional: false}, {name: "b", ty: i32, isOptional: false}], i32)),
			[mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(10)), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(20)), i32)]
		), i32);
		var callInherited = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EVar(cVar, mk(bir.IrAst.IrExprKind.ENew("app.Child", [], []), bir.IrTypes.IrType.TClass("app.Child", []))), bir.IrTypes.IrType.TVoid),
			mk(bir.IrAst.IrExprKind.ECall(
				mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ELocal(cVar), bir.IrTypes.IrType.TClass("app.Child", [])), "baseVal", false), bir.IrTypes.IrType.TFn([], i32)),
				[]
			), i32)
		]), i32);
		var callerCls:IrClassDecl = {
			typeId: 63, fullName: "app.Caller", pack: ["app"], name: "Caller",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				mkRmTestField("callStatic", callStatic, i32, 0),
				mkRmTestField("callInherited", callInherited, i32, 1)
			],
			declOrder: 3, span: sp
		};

		var prog:IrProgram = {
			formatVersion: 1,
			modules: [
				{name: "other", fileIdx: 0, filePath: "other.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(helperCls)], dataTables: [], span: sp},
				{name: "app", fileIdx: 1, filePath: "app.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(baseCls), bir.IrAst.IrTypeDecl.IDClass(childCls), bir.IrAst.IrTypeDecl.IDClass(callerCls)], dataTables: [], span: sp}
			],
			mainModule: "app", mainType: "app.Caller"
		};
		switch (BirToBbc.emit(prog, {skipVerify: true})) {
			case Err(e):
				assertTrue("static-inherit cross-module/inherit emit", false, e.code + ": " + e.message);
			case Ok(r):
				var rs = execVmWithHeap("static-inherit callStatic", r.bytes, "app.Caller.callStatic", []);
				assertTrue("static-inherit cross-module Helper.add(10,20) == 30", rs.errCode == null && rs.slot != null && rs.slot.tag == VmMemory.TAG_I32 && rs.slot.lo == 30, "err=" + rs.errMsg);
				var ri = execVmWithHeap("static-inherit callInherited", r.bytes, "app.Caller.callInherited", []);
				assertTrue("static-inherit inherited Child.baseVal() == 41", ri.errCode == null && ri.slot != null && ri.slot.tag == VmMemory.TAG_I32 && ri.slot.lo == 41, "err=" + ri.errMsg);
		}

		// 3. Unknown ETypeExpr must fail with UNRESOLVED_CALLEE (not OP_CONST_STRING)
		var badTypeExprCls:IrClassDecl = {
			typeId: 64, fullName: "app.BadTy", pack: ["app"], name: "BadTy",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [mkRmTestField("bad", mk(bir.IrAst.IrExprKind.ETypeExpr("NoSuch.Type"), bir.IrTypes.IrType.TString), bir.IrTypes.IrType.TString, 0)],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "app", fileIdx: 0, filePath: "bad.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(badTypeExprCls)], dataTables: [], span: sp}], mainModule: "app", mainType: "app.BadTy"}, {skipVerify: true})) {
			case Ok(_):
				assertTrue("static-inherit unknown ETypeExpr rejected", false, "expected UNRESOLVED_CALLEE");
			case Err(e):
				assertTrue("static-inherit unknown ETypeExpr rejected", e.code == "UNRESOLVED_CALLEE", e.code + ": " + e.message);
		}

		// 4. Unknown static field Foo.BAR must fail with UNRESOLVED_CALLEE (not OP_CONST_STRING)
		var badStaticCls:IrClassDecl = {
			typeId: 65, fullName: "app.BadStatic", pack: ["app"], name: "BadStatic",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [mkRmTestField("bad", mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ETypeExpr("Foo"), bir.IrTypes.IrType.TTypeRef(bir.IrTypes.IrType.TClass("Foo", []))), "BAR", true), bir.IrTypes.IrType.TString), bir.IrTypes.IrType.TString, 0)],
			declOrder: 0, span: sp
		};
		switch (BirToBbc.emit({formatVersion: 1, modules: [{name: "app", fileIdx: 0, filePath: "bad_static.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(badStaticCls)], dataTables: [], span: sp}], mainModule: "app", mainType: "app.BadStatic"}, {skipVerify: true})) {
			case Ok(_):
				assertTrue("static-inherit unknown Foo.BAR rejected", false, "expected UNRESOLVED_CALLEE");
			case Err(e):
				assertTrue("static-inherit unknown Foo.BAR rejected", e.code == "UNRESOLVED_CALLEE", e.code + ": " + e.message);
		}
	}

	static function testFlowFrame():Void {
		var sp = zeroSpan();
		var i32:bir.IrTypes.IrType = bir.IrTypes.IrType.TInt(32);
		var strTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TString;
		function mk(kind:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: kind, ty: ty, span: sp, floatRole: FRNone, useMode: UMRead};
		}
		function mkVar(id:Int, name:String, ty:bir.IrTypes.IrType):IrVar {
			return {
				id: id, name: name, ty: ty, isMutable: false, isInout: false,
				isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp
			};
		}
		function mkFlowProg(fnName:String, fn:IrFunc):IrProgram {
			var field:IrField = {
				name: fnName, meta: [], isPublic: true, isStatic: true, isFinal: false,
				isInline: false, isOverride: false, isExtern: false,
				ty: bir.IrTypes.IrType.TFn([], fn.retTy),
				kind: IFKMethod(fn), init: null, declOrder: 0, span: sp
			};
			var cls:IrClassDecl = {
				typeId: 70, fullName: "flowtest.Mod", pack: ["flowtest"], name: "Mod",
				meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
				capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
				typeParams: [], superClass: null, interfaces: [], ctor: null,
				fields: [], statics: [field], declOrder: 0, span: sp
			};
			return {
				formatVersion: 1,
				modules: [{
					name: "flowtest", fileIdx: 0, filePath: "flowtest.beep",
					imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(cls)],
					dataTables: [], span: sp
				}],
				mainModule: "flowtest", mainType: "flowtest.Mod"
			};
		}

		// 1. Single suspend point with scalar + heap String across suspend and premature drop suppression
		var vCount = mkVar(10, "count", i32);
		var vMsg = mkVar(11, "msg", strTy);
		var vRes = mkVar(12, "res", i32);
		var arrTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("Array", [i32]);
		var vArr = mkVar(13, "arr", arrTy);
		var fnSingle:IrFunc = {
			args: [],
			retTy: i32,
			body: mk(EBlock([
				mk(EVar(vCount, mk(EConst(ICInt(10)), i32)), i32),
				mk(EVar(vMsg, mk(EConst(ICString("hello-flow")), strTy)), strTy),
				mk(EVar(vArr, mk(EArrayDecl([
					mk(EConst(ICInt(3)), i32),
					mk(EConst(ICInt(7)), i32)
				]), arrTy)), arrTy),
				mk(EVar(vRes, mk(EMeta({name: "suspend", params: ["0"]}, mk(EConst(ICInt(5)), i32)), i32)), i32),
				// Premature drop_local after handoff must be suppressed by FlowFrame liveness tracking
				mk(EMeta({name: bir.BirMeta.DROP_LOCAL, params: []}, mk(ELocal(vMsg), strTy)), bir.IrTypes.IrType.TVoid),
				mk(EReturn(mk(EBinOp(
					BOAdd,
					mk(EBinOp(
						BOAdd,
						mk(EBinOp(BOAdd, mk(ELocal(vCount), i32), mk(ELocal(vRes), i32)), i32),
						mk(EField(mk(ELocal(vMsg), strTy), "length", false), i32)
					), i32),
					mk(EArray(mk(ELocal(vArr), arrTy), mk(EConst(ICInt(1)), i32)), i32)
				), i32)), i32)
			]), i32),
			span: sp,
			flowFrame: {
				stateCount: 1,
				liveVarIdsByState: [[10, 11, 13]],
				suspendSpanLines: [4]
			}
		};
		switch (BirToBbc.emit(mkFlowProg("singleSuspend", fnSingle), {skipVerify: true})) {
			case Err(e):
				assertTrue("flow-frame singleSuspend emit", false, e.code + ": " + e.message);
			case Ok(r):
				var res = execVmWithHeap("flow-frame singleSuspend", r.bytes, "flowtest.Mod.singleSuspend", []);
				// 10 (count) + 5 (res) + 10 ("hello-flow".length) + 7 (arr[1]) = 32
				assertTrue(
					"flow-frame singleSuspend == 32 & live==0",
					res.errCode == null && res.slot != null && res.slot.tag == VmMemory.TAG_I32 && res.slot.lo == 32 && res.liveObjects == 0,
					"got=" + (res.slot != null ? Std.string(res.slot.lo) : "null") + " live=" + res.liveObjects + " err=" + res.errMsg
				);
		}

		// 2. Multi-suspend flow (await + checkpoint) preserving heap objects & scalars + move_local retention
		var vA = mkVar(20, "a", i32);
		var vS1 = mkVar(21, "s1", strTy);
		var vS2 = mkVar(22, "s2", strTy);
		var vT1 = mkVar(23, "t1", i32);
		var vT2 = mkVar(24, "t2", i32);
		var fnMulti:IrFunc = {
			args: [],
			retTy: i32,
			body: mk(EBlock([
				mk(EVar(vA, mk(EConst(ICInt(4)), i32)), i32),
				mk(EVar(vS1, mk(EConst(ICString("abc")), strTy)), strTy),
				mk(EVar(vT1, mk(EMeta({name: "await", params: ["0"]}, mk(EConst(ICInt(6)), i32)), i32)), i32),
				mk(EVar(vS2, mk(EConst(ICString("defgh")), strTy)), strTy),
				mk(EVar(vT2, mk(EMeta({name: "checkpoint", params: ["1"]}, mk(EConst(ICInt(9)), i32)), i32)), i32),
				// move_local on FlowFrame-live vS1 must retain without clearing the slot
				mk(EReturn(mk(EBinOp(
					BOAdd,
					mk(EBinOp(
						BOAdd,
						mk(EBinOp(BOAdd, mk(ELocal(vA), i32), mk(ELocal(vT1), i32)), i32),
						mk(ELocal(vT2), i32)
					), i32),
					mk(EBinOp(
						BOAdd,
						mk(EField(mk(EMeta({name: bir.BirMeta.MOVE_LOCAL, params: []}, mk(ELocal(vS1), strTy)), strTy), "length", false), i32),
						mk(EField(mk(ELocal(vS2), strTy), "length", false), i32)
					), i32)
				), i32)), i32)
			]), i32),
			span: sp,
			flowFrame: {
				stateCount: 2,
				liveVarIdsByState: [[20, 21], [20, 21, 22, 23]],
				suspendSpanLines: [3, 5]
			}
		};
		switch (BirToBbc.emit(mkFlowProg("multiSuspend", fnMulti), {skipVerify: true})) {
			case Err(e):
				assertTrue("flow-frame multiSuspend emit", false, e.code + ": " + e.message);
			case Ok(r):
				var res = execVmWithHeap("flow-frame multiSuspend", r.bytes, "flowtest.Mod.multiSuspend", []);
				// 4 + 6 + 9 + 3 ("abc") + 5 ("defgh") = 27
				assertTrue(
					"flow-frame multiSuspend == 27 & live==0",
					res.errCode == null && res.slot != null && res.slot.tag == VmMemory.TAG_I32 && res.slot.lo == 27 && res.liveObjects == 0,
					"got=" + (res.slot != null ? Std.string(res.slot.lo) : "null") + " live=" + res.liveObjects + " err=" + res.errMsg
				);
		}

		// 3. Invalid FlowFrame descriptor rejected with INVALID_FLOW_FRAME
		var fnBadDesc:IrFunc = {
			args: [], retTy: i32, body: mk(EConst(ICInt(1)), i32), span: sp,
			flowFrame: {stateCount: 2, liveVarIdsByState: [[]], suspendSpanLines: [1, 2]}
		};
		switch (BirToBbc.emit(mkFlowProg("badDesc", fnBadDesc), {skipVerify: true})) {
			case Ok(_): assertTrue("flow-frame invalid FlowFrame rejected", false, "expected INVALID_FLOW_FRAME");
			case Err(e): assertTrue("flow-frame invalid FlowFrame rejected", e.code == "INVALID_FLOW_FRAME", "got " + e.code);
		}

		// 4. Out-of-range suspend state index rejected with INVALID_FLOW_FRAME
		var fnBadState:IrFunc = {
			args: [], retTy: i32,
			body: mk(EMeta({name: "suspend", params: ["3"]}, mk(EConst(ICInt(1)), i32)), i32),
			span: sp,
			flowFrame: {stateCount: 1, liveVarIdsByState: [[]], suspendSpanLines: [1]}
		};
		switch (BirToBbc.emit(mkFlowProg("badState", fnBadState), {skipVerify: true})) {
			case Ok(_): assertTrue("flow-frame out-of-range suspend rejected", false, "expected INVALID_FLOW_FRAME");
			case Err(e): assertTrue("flow-frame out-of-range suspend rejected", e.code == "INVALID_FLOW_FRAME", "got " + e.code);
		}
	}

	static function cryptoBytesToHex(bytes:Array<Int>):String {
		var hex = "0123456789abcdef";
		var out = "";
		var i = 0;
		while (i < bytes.length) {
			var b = bytes[i] & 0xFF;
			out = out + hex.charAt((b >>> 4) & 0xF) + hex.charAt(b & 0xF);
			i = i + 1;
		}
		return out;
	}

	static function cryptoReadSlabArray(heap:VmSlabHeap, arrRef:Int):Result<Array<Int>, String> {
		var count = switch (heap.getMeta16(arrRef)) {
			case Ok(v): v;
			case Err(e): return Err("getMeta16: " + e.message);
		};
		var entriesBase = count * 4 + VmExecRecordArray.META_BYTES;
		var out:Array<Int> = [];
		var i = 0;
		while (i < count) {
			var eBase = entriesBase + i * VmExecRecordArray.ARR_ENTRY_BYTES;
			var lo = switch (heap.readPayloadI32LE(arrRef, eBase + 4)) {
				case Ok(v): v;
				case Err(e): return Err("readPayloadI32LE: " + e.message);
			};
			out.push(lo);
			i = i + 1;
		}
		return Ok(out);
	}

	static function cryptoAllocByteArray(heap:VmSlabHeap, meter:VmSandboxMeter, pageSize:Int, data:Array<Int>):Result<VmSavedSlot, String> {
		var tmp = new VmL1Slots(data.length + 2, pageSize);
		var i = 0;
		while (i < data.length) {
			tmp.pushI32(data[i] & 0xFF);
			i = i + 1;
		}
		switch (VmExecRecordArray.execArrayNew(BbcWriter.COLL_MUT_ARRAY, data.length, tmp, meter, heap, new VmExec.VmSliceTable())) {
			case Err(e): return Err(e.kind + ": " + e.message);
			case Ok(_):
		}
		var slot = VmExecCallFrame.popSaved(tmp);
		if (slot == null) return Err("missing allocated byte array slot");
		return Ok(slot);
	}

	static function cryptoMakePushHost(pageSize:Int):(Array<VmSavedSlot>, Null<VmSlabHeap>, VmSandboxMeter)->Result<VmSavedSlot, VmExec.VmExecError> {
		return function(args:Array<VmSavedSlot>, heap:Null<VmSlabHeap>, meter:VmSandboxMeter):Result<VmSavedSlot, VmExec.VmExecError> {
			if (heap == null) {
				return Err({ code: VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: "MutArray.push requires heap", fnIdx: 0, pc: 0, opcode: 0 });
			}
			var heapNN:VmSlabHeap = heap;
			if (args.length < 2) {
				return Err({ code: VmExec.VmExecErrorCode.VM_EXEC_STACK_UNDERFLOW, message: "MutArray.push requires 2 args", fnIdx: 0, pc: 0, opcode: 0 });
			}
			var arrSlot = args[0];
			var valSlot = args[1];
			var cur = switch (cryptoReadSlabArray(heapNN, arrSlot.lo)) {
				case Ok(v): v;
				case Err(msg): return Err({ code: VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: msg, fnIdx: 0, pc: 0, opcode: 0 });
			};
			var tmp = new VmL1Slots(cur.length + 4, pageSize);
			var i = 0;
			while (i < cur.length) {
				tmp.pushI32(cur[i]);
				i = i + 1;
			}
			tmp.pushRaw(valSlot.tag, valSlot.lo, valSlot.hi, valSlot.f64);
			switch (VmExecRecordArray.execArrayNew(BbcWriter.COLL_MUT_ARRAY, cur.length + 1, tmp, meter, heapNN, new VmExec.VmSliceTable())) {
				case Err(ae): return Err({ code: VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
				case Ok(_):
			}
			var nextSlot = VmExecCallFrame.popSaved(tmp);
			if (nextSlot == null) {
				return Err({ code: VmExec.VmExecErrorCode.VM_EXEC_STACK_UNDERFLOW, message: "MutArray.push missing result", fnIdx: 0, pc: 0, opcode: 0 });
			}
			return Ok(nextSlot);
		};
	}

	static function resolveCryptoBirPath():String {
		var args = Process.args();
		var i = 0;
		while (i < args.length) {
			if (args[i] == "--crypto-bir" && i + 1 < args.length) {
				return args[i + 1];
			}
			i = i + 1;
		}
		var repoCrypto = BeepTestPaths.resolveRepoPath("out/beep/crypto.bir.jsonl");
		if (Fs.exists(repoCrypto)) {
			return repoCrypto;
		}
		return "/tmp/w6e_run/crypto.bir.jsonl";
	}

	static function testCryptoVectors():Void {
		var birPath = resolveCryptoBirPath();
		var jsonl = switch (Fs.readText(birPath)) {
			case Ok(s): s;
			case Err(e):
				assertTrue("crypto read crypto.bir.jsonl", false, Std.string(e));
				return;
		};
		var fullProg = switch (BirCodec.decodeProgram(jsonl)) {
			case Ok(p): p;
			case Err(e):
				assertTrue("crypto decode crypto.bir.jsonl", false, e);
				return;
		};
		var keepMods:Array<IrModule> = [];
		var mi = 0;
		while (mi < fullProg.modules.length) {
			var m = fullProg.modules[mi];
			if (m.name == "haxe.crypto.Sha256" || m.name == "haxe.crypto.Crc" || m.name == "haxe.crypto.CrcModel") {
				keepMods.push(m);
			}
			mi = mi + 1;
		}
		var prog:IrProgram = {
			formatVersion: fullProg.formatVersion,
			modules: keepMods,
			mainModule: "haxe.crypto.Sha256",
			mainType: "Sha256"
		};
		var bbcRes = switch (BirToBbc.emit(prog, { skipVerify: true, extraHostFns: ["__beep_class_new"] })) {
			case Ok(b): b;
			case Err(e):
				assertTrue("crypto BirToBbc.emit(Sha256+Crc)", false, e.code + ": " + e.message);
				return;
		};
		assertTrue("crypto BirToBbc.emit(Sha256+Crc) ok", bbcRes.bytes.length > 0, "empty bbc");
		var dm = switch (BbcReader.decode(bbcRes.bytes)) {
			case Ok(d): d;
			case Err(e):
				assertTrue("crypto BbcReader.decode", false, e.message);
				return;
		};
		var flatMod = switch (VmLower.lowerModule(dm, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(fm): fm;
			case Err(e):
				assertTrue("crypto VmLower.lowerModule", false, e.message);
				return;
		};
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(e):
				assertTrue("crypto VmMemory.validateConfig", false, e.message);
				return;
		};
		var pushFn = cryptoMakePushHost(cfg.config.pageSize);
		var shaIdx = -1;
		var crcIdx = -1;
		var pushIds:Array<Int> = [];
		var classNewIds:Array<Int> = [];
		var fi = 0;
		while (fi < dm.functions.length) {
			var fn = dm.functions[fi];
			if (fn.name == "Sha256.make" || fn.name == "haxe.crypto.Sha256.make") shaIdx = fi;
			if (fn.name == "Crc.crc32" || fn.name == "haxe.crypto.Crc.crc32") crcIdx = fi;
			fi = fi + 1;
		}
		var fmi = 0;
		while (fmi < flatMod.functions.length) {
			var ffn = flatMod.functions[fmi];
			if (ffn.poolStrings != null) {
				var pi = 0;
				while (pi < ffn.poolStrings.length) {
					if (ffn.poolStrings[pi] == "MutArray.push" || ffn.poolStrings[pi] == "Array.push") {
						pushIds.push(pi);
					} else if (ffn.poolStrings[pi] == "__beep_class_new") {
						classNewIds.push(pi);
					}
					pi = pi + 1;
				}
			}
			fmi = fmi + 1;
		}
		var makeClassNewHost = function(arenaTbl:VmArena.VmArenaTable, aId:Int, clsTbl:VmExecRecordArray.VmClassFieldTable):(Array<VmSavedSlot>, Null<VmSlabHeap>, VmSandboxMeter)->Result<VmSavedSlot, VmExec.VmExecError> {
			return function(args:Array<VmSavedSlot>, heap:Null<VmSlabHeap>, meter:VmSandboxMeter):Result<VmSavedSlot, VmExec.VmExecError> {
				var fields:Array<VmExecRecordArray.VmClassField> = [];
				var ai = 0;
				while (ai + 1 < args.length) {
					var fNameId = args[ai].lo;
					var fv = args[ai + 1];
					if (heap != null && fv.tag == VmMemory.TAG_HEAP_REF) {
						switch (heap.incRef(fv.lo)) {
							case Ok(_):
							case Err(_):
						}
					}
					fields.push({ fieldPoolIdx: fNameId, tag: fv.tag, lo: fv.lo, hi: fv.hi, f64: fv.f64 });
					ai = ai + 2;
				}
				var instIdx = clsTbl.createInstance(fields);
				return switch (arenaTbl.allocSlot(aId, VmMemory.TAG_I32, instIdx, 0)) {
					case Err(ae): Err({ code: VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
					case Ok(h): Ok({ tag: VmMemory.TAG_ARENA_HANDLE, lo: h.index, hi: h.gen, f64: 0.0 });
				};
			};
		};
		assertTrue("crypto found Sha256.make", shaIdx >= 0, "fnCount=" + dm.functions.length);
		assertTrue("crypto found Crc.crc32", crcIdx >= 0, "fnCount=" + dm.functions.length);

		// 1. SHA-256("abc") == ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
		if (shaIdx >= 0) {
			var meter = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(2000000))) {
				case Ok(m): m;
				case Err(e):
					assertTrue("crypto sha meter", false, e.message);
					return;
			};
			var mem = new VmPagedMemory(cfg);
			var heap = new VmSlabHeap(mem);
			var clsTbl = new VmExecRecordArray.VmClassFieldTable();
			var arenaTbl = new VmArena.VmArenaTable(VmArena.defaultConfig(), heap);
			var aId = switch (arenaTbl.createArena(1024)) {
				case Ok(id): id;
				case Err(e):
					assertTrue("crypto sha arena", false, e.message);
					return;
			};
			var hostTable = new VmHostTable();
			var classNewFn = makeClassNewHost(arenaTbl, aId, clsTbl);
			var pii = 0;
			while (pii < pushIds.length) { hostTable.register(pushIds[pii], pushFn); pii = pii + 1; }
			var cii = 0;
			while (cii < classNewIds.length) { hostTable.register(classNewIds[cii], classNewFn); cii = cii + 1; }
			var locals = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			var abcBytes = cryptoAllocByteArray(heap, meter, cfg.config.pageSize, [97, 98, 99]);
			switch (abcBytes) {
				case Err(msg):
					assertTrue("crypto alloc abc bytes", false, msg);
				case Ok(slot):
					locals.pushRaw(slot.tag, slot.lo, slot.hi, slot.f64);
					switch (VmExec.execModuleEx(flatMod, shaIdx, cfg, meter, heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES, arenaTbl, aId, clsTbl, null, hostTable)) {
						case Err(e):
							assertTrue("crypto Sha256.make exec", false, e.code + ": " + e.message);
						case Ok(res):
							var popped = VmExecCallFrame.popSaved(res.slots);
							if (popped == null) {
								assertTrue("crypto Sha256.make result non-null", false, "null slot");
							} else {
								switch (cryptoReadSlabArray(heap, popped.lo)) {
									case Err(msg):
										assertTrue("crypto read sha256 output", false, msg);
									case Ok(outBytes):
										var gotHex = cryptoBytesToHex(outBytes);
										var expHex = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
										Console.log("crypto vectors SHA-256('abc') = " + gotHex);
										assertTrue("crypto SHA-256('abc') == FIPS 180-4", gotHex == expHex, "got " + gotHex);
								}
							}
					}
			}
		}

		// 2. CRC-32("123456789") == 0xcbf43926
		if (crcIdx >= 0) {
			var meter2 = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(2000000))) {
				case Ok(m): m;
				case Err(e):
					assertTrue("crypto crc meter", false, e.message);
					return;
			};
			var mem2 = new VmPagedMemory(cfg);
			var heap2 = new VmSlabHeap(mem2);
			var clsTbl2 = new VmExecRecordArray.VmClassFieldTable();
			var arenaTbl2 = new VmArena.VmArenaTable(VmArena.defaultConfig(), heap2);
			var aId2 = switch (arenaTbl2.createArena(1024)) {
				case Ok(id): id;
				case Err(e):
					assertTrue("crypto crc arena", false, e.message);
					return;
			};
			var hostTable2 = new VmHostTable();
			var classNewFn2 = makeClassNewHost(arenaTbl2, aId2, clsTbl2);
			var pii2 = 0;
			while (pii2 < pushIds.length) { hostTable2.register(pushIds[pii2], pushFn); pii2 = pii2 + 1; }
			var cii2 = 0;
			while (cii2 < classNewIds.length) { hostTable2.register(classNewIds[cii2], classNewFn2); cii2 = cii2 + 1; }
			var locals2 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			var digitsBytes = cryptoAllocByteArray(heap2, meter2, cfg.config.pageSize, [49, 50, 51, 52, 53, 54, 55, 56, 57]);
			switch (digitsBytes) {
				case Err(msg):
					assertTrue("crypto alloc 123456789 bytes", false, msg);
				case Ok(slot):
					locals2.pushRaw(slot.tag, slot.lo, slot.hi, slot.f64);
					locals2.pushI32(0);
					switch (VmExec.execModuleEx(flatMod, crcIdx, cfg, meter2, heap2, locals2, null, null, null, VmMemory.MAX_FRAME_BYTES, arenaTbl2, aId2, clsTbl2, null, hostTable2)) {
						case Err(e):
							assertTrue("crypto Crc.crc32 exec", false, e.code + ": " + e.message);
						case Ok(res):
							var popped = VmExecCallFrame.popSaved(res.slots);
							if (popped == null) {
								assertTrue("crypto Crc.crc32 result non-null", false, "null slot");
							} else {
								var got = popped.lo;
								var exp = 0xcbf43926;
								Console.log("crypto vectors CRC-32('123456789') = 0x" + StringTools.hex(got, 8).toLowerCase());
								assertTrue("crypto CRC-32('123456789') == 0xcbf43926", got == exp, "got " + got);
							}
					}
			}
		}
	}

	static function hasOp(ops:Array<Int>, targetOp:Int):Bool {
		var i = 0;
		while (i < ops.length) {
			if (ops[i] == targetOp) return true;
			i = i + 1;
		}
		return false;
	}

	static function testCanonicalOpcodes():Void {
		var sp = zeroSpan();
		var i32:bir.IrTypes.IrType = bir.IrTypes.IrType.TInt(32);
		var i64:bir.IrTypes.IrType = bir.IrTypes.IrType.TInt(64);
		var bl:bir.IrTypes.IrType = bir.IrTypes.IrType.TBool;
		var strTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("String", []);
		var bytesTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("haxe.io.Bytes", []);
		var mapTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("std.Map", []);
		var decTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TClass("std.Decimal128", []);
		var vd:bir.IrTypes.IrType = bir.IrTypes.IrType.TVoid;
		var mk = function(kind:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: kind, ty: ty, span: sp, floatRole: FloatRole.FRNone, useMode: UseMode.UMRead};
		};
		var mkVar = function(id:Int, name:String, ty:bir.IrTypes.IrType, isMutable:Bool):IrVar {
			return {
				id: id, name: name, ty: ty, span: sp,
				floatRole: FloatRole.FRNone, useMode: UseMode.UMRead,
				isCaptured: false, isMutable: isMutable, isInout: false
			};
		};
		var mkMethod = function(name:String, args:Array<IrVar>, retTy:bir.IrTypes.IrType, body:IrExpr, order:Int):IrField {
			var fn:IrFunc = {args: args, retTy: retTy, body: body, span: sp};
			var argTys:Array<bir.IrTypes.IrFnArg> = [];
			var ai = 0;
			while (ai < args.length) {
				argTys.push({name: args[ai].name, ty: args[ai].ty, isOptional: false});
				ai = ai + 1;
			}
			return {
				name: name, meta: [], isPublic: true, isStatic: true, isFinal: false,
				isInline: false, isOverride: false, isExtern: false,
				ty: bir.IrTypes.IrType.TFn(argTys, retTy),
				kind: IFKMethod(fn), init: null, declOrder: order, span: sp
			};
		};

		// 1) while + continue + break: sum odd numbers in 0..9 skipping 3 and breaking at 7 -> 1 + 5 = 6
		var vI = mkVar(701, "i", i32, true);
		var vSum = mkVar(702, "sum", i32, true);
		var whileBody = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAssign, mk(bir.IrAst.IrExprKind.ELocal(vI), i32),
				mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAdd, mk(bir.IrAst.IrExprKind.ELocal(vI), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32)), i32)), i32),
			mk(bir.IrAst.IrExprKind.EIf(
				mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOEq, mk(bir.IrAst.IrExprKind.ELocal(vI), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(3)), i32)), bl),
				mk(bir.IrAst.IrExprKind.EContinue, vd),
				null
			), vd),
			mk(bir.IrAst.IrExprKind.EIf(
				mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOGt, mk(bir.IrAst.IrExprKind.ELocal(vI), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(6)), i32)), bl),
				mk(bir.IrAst.IrExprKind.EBreak, vd),
				null
			), vd),
			mk(bir.IrAst.IrExprKind.EIf(
				mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOEq,
					mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOMod, mk(bir.IrAst.IrExprKind.ELocal(vI), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(2)), i32)), i32),
					mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32)), bl),
				mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAssign, mk(bir.IrAst.IrExprKind.ELocal(vSum), i32),
					mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOAdd, mk(bir.IrAst.IrExprKind.ELocal(vSum), i32), mk(bir.IrAst.IrExprKind.ELocal(vI), i32)), i32)), i32),
				null
			), vd)
		]), vd);
		var whileFnBody = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EVar(vI, mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(0)), i32)), vd),
			mk(bir.IrAst.IrExprKind.EVar(vSum, mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(0)), i32)), vd),
			mk(bir.IrAst.IrExprKind.EWhile(
				mk(bir.IrAst.IrExprKind.EBinOp(bir.IrAst.IrBinOp.BOLt, mk(bir.IrAst.IrExprKind.ELocal(vI), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(10)), i32)), bl),
				whileBody,
				false
			), vd),
			mk(bir.IrAst.IrExprKind.EReturn(mk(bir.IrAst.IrExprKind.ELocal(vSum), i32)), vd)
		]), vd);

		// 2) switch scalar: switch (x) { case 1: 10; case 2: 20; default: 99; }
		var pSw = mkVar(703, "x", i32, false);
		var switchFnBody = mk(bir.IrAst.IrExprKind.EReturn(mk(bir.IrAst.IrExprKind.ESwitch(
			mk(bir.IrAst.IrExprKind.ELocal(pSw), i32),
			[
				{values: [mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(1)), i32)], body: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(10)), i32), span: sp},
				{values: [mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(2)), i32)], body: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(20)), i32), span: sp}
			],
			mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(99)), i32),
			false
		), i32)), vd);

		// 3) tuple new: { _0: 11, _1: 31 }._0 + _1 -> 42
		var tupTy:bir.IrTypes.IrType = bir.IrTypes.IrType.TAnon(81, []);
		var vTup = mkVar(704, "t", tupTy, false);
		var tupleFnBody = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EVar(vTup, mk(bir.IrAst.IrExprKind.EObjectDecl(81, [
				{name: "_0", expr: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(11)), i32), span: sp},
				{name: "_1", expr: mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(31)), i32), span: sp}
			]), tupTy)), vd),
			mk(bir.IrAst.IrExprKind.EReturn(mk(bir.IrAst.IrExprKind.EBinOp(
				bir.IrAst.IrBinOp.BOAdd,
				mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ELocal(vTup), tupTy), "_0", false), i32),
				mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ELocal(vTup), tupTy), "_1", false), i32)
			), i32)), vd)
		]), vd);

		// 4) bytes const + slice view: Bytes.ofString("hello world").sub(6, 5)
		var bytesOfStr = mk(bir.IrAst.IrExprKind.ECall(
			mk(bir.IrAst.IrExprKind.EField(mk(bir.IrAst.IrExprKind.ETypeExpr("haxe.io.Bytes"), bytesTy), "ofString", false), bytesTy),
			[mk(bir.IrAst.IrExprKind.EConst(IrConst.ICString("hello world")), strTy)]
		), bytesTy);
		var bytesSliceFnBody = mk(bir.IrAst.IrExprKind.EReturn(
			mk(bir.IrAst.IrExprKind.ECall(
				mk(bir.IrAst.IrExprKind.EField(bytesOfStr, "sub", false), bytesTy),
				[mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(6)), i32), mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(5)), i32)]
			), bytesTy)
		), vd);

		// 5) map new + i64 const + dec128 bid128
		var mapCls:IrClassDecl = {
			typeId: 79, fullName: "std.Map", pack: ["std"], name: "Map",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKNormal,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [], statics: [], declOrder: 0, span: sp
		};
		var mapFnBody = mk(bir.IrAst.IrExprKind.EReturn(
			mk(bir.IrAst.IrExprKind.ENew("std.Map", [], []), mapTy)
		), vd);
		var vI64 = mkVar(705, "n", i64, true);
		var i64FnBody = mk(bir.IrAst.IrExprKind.EBlock([
			mk(bir.IrAst.IrExprKind.EVar(vI64, mk(bir.IrAst.IrExprKind.ECast(mk(bir.IrAst.IrExprKind.EConst(IrConst.ICInt(41)), i32), i64, bir.IrTypes.CastKind.CKNumericConvert), i64)), vd),
			mk(bir.IrAst.IrExprKind.EReturn(mk(bir.IrAst.IrExprKind.EUnOp(bir.IrAst.IrUnOp.UOIncrement, false, mk(bir.IrAst.IrExprKind.ELocal(vI64), i64)), i64)), vd)
		]), vd);
		var decFnBody = mk(bir.IrAst.IrExprKind.EReturn(
			mk(bir.IrAst.IrExprKind.EConst(IrConst.ICFloat("42.50")), decTy)
		), vd);

		var cls:IrClassDecl = {
			typeId: 80, fullName: "test.CanonicalOps", pack: ["test"], name: "CanonicalOps",
			meta: [], metaFlags: 0, reprRole: bir.IrTypes.ReprRole.RRTopLevel,
			capFlags: CapFlags.NONE, classKind: IrClassKind.CKTopLevel,
			typeParams: [], superClass: null, interfaces: [], ctor: null,
			fields: [],
			statics: [
				mkMethod("loopSum", [], i32, whileFnBody, 0),
				mkMethod("swScalar", [pSw], i32, switchFnBody, 1),
				mkMethod("tupSum", [], i32, tupleFnBody, 2),
				mkMethod("sliceBytes", [], bytesTy, bytesSliceFnBody, 3),
				mkMethod("mkMap", [], mapTy, mapFnBody, 4),
				mkMethod("incI64", [], i64, i64FnBody, 5),
				mkMethod("decLit", [], decTy, decFnBody, 6)
			],
			declOrder: 1, span: sp
		};
		var emitted = switch (BirToBbc.emit({
			formatVersion: 1,
			modules: [{name: "test", fileIdx: 0, filePath: "canonical_ops.beep", imports: [], decls: [bir.IrAst.IrTypeDecl.IDClass(mapCls), bir.IrAst.IrTypeDecl.IDClass(cls)], dataTables: [], span: sp}],
			mainModule: "test",
			mainType: "test.CanonicalOps"
		}, {skipVerify: true})) {
			case Ok(r): r;
			case Err(e):
				assertTrue("canonical-op emit", false, e.code + ": " + e.message);
				return;
		};
		var decoded = switch (BbcReader.decode(emitted.bytes)) {
			case Ok(m): m;
			case Err(e):
				assertTrue("canonical-op decode", false, e.code + ": " + e.message);
				return;
		};
		var lowered = switch (VmLower.lowerModule(decoded, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(m): m;
			case Err(e):
				assertTrue("canonical-op lower", false, e.code + ": " + e.message);
				return;
		};
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(e):
				assertTrue("canonical-op validateConfig", false, e.message);
				return;
		};

		var findFn = function(suffix:String):Null<VmLower.FlatFunction> {
			var i = 0;
			while (i < lowered.functions.length) {
				var f = lowered.functions[i];
				if (StringTools.endsWith(f.name, "." + suffix)) return f;
				i = i + 1;
			}
			return null;
		};

		var fWhile = findFn("loopSum");
		assertTrue("canonical-op loopSum emits OP_WHILE_LOOP", fWhile != null && hasOp(fWhile.ops, BbcWriter.OP_WHILE_LOOP), "missing OP_WHILE_LOOP");
		assertTrue("canonical-op loopSum emits OP_BREAK", fWhile != null && hasOp(fWhile.ops, BbcWriter.OP_BREAK), "missing OP_BREAK");
		assertTrue("canonical-op loopSum emits OP_CONTINUE", fWhile != null && hasOp(fWhile.ops, BbcWriter.OP_CONTINUE), "missing OP_CONTINUE");
		var fSw = findFn("swScalar");
		assertTrue("canonical-op swScalar emits OP_SWITCH_SCALAR", fSw != null && hasOp(fSw.ops, BbcWriter.OP_SWITCH_SCALAR), "missing OP_SWITCH_SCALAR");
		var fTup = findFn("tupSum");
		assertTrue("canonical-op tupSum emits OP_TUPLE_NEW", fTup != null && hasOp(fTup.ops, BbcWriter.OP_TUPLE_NEW), "missing OP_TUPLE_NEW");
		var fBytes = findFn("sliceBytes");
		assertTrue("canonical-op sliceBytes emits OP_CONST_BYTES", fBytes != null && hasOp(fBytes.ops, BbcWriter.OP_CONST_BYTES), "missing OP_CONST_BYTES");
		assertTrue("canonical-op sliceBytes emits OP_SLICE_VIEW", fBytes != null && hasOp(fBytes.ops, BbcWriter.OP_SLICE_VIEW), "missing OP_SLICE_VIEW");
		var fMap = findFn("mkMap");
		assertTrue("canonical-op mkMap emits OP_MAP_NEW", fMap != null && hasOp(fMap.ops, BbcWriter.OP_MAP_NEW), "missing OP_MAP_NEW");
		var fI64 = findFn("incI64");
		assertTrue("canonical-op incI64 emits OP_CONST_I64", fI64 != null && hasOp(fI64.ops, BbcWriter.OP_CONST_I64), "missing OP_CONST_I64");
		var fDec = findFn("decLit");
		assertTrue("canonical-op decLit emits OP_CONST_DECIMAL128", fDec != null && hasOp(fDec.ops, BbcWriter.OP_CONST_DECIMAL128), "missing OP_CONST_DECIMAL128");
		assertTrue("canonical-op decLit uses BID128 decPool", fDec != null && fDec.decPool.length > 0, "empty decPool");

		var runI32 = function(label:String, f:Null<VmLower.FlatFunction>, args:Array<Int>, expected:Int):Void {
			if (f == null) {
				assertTrue(label, false, "function not found");
				return;
			}
			var meter = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(100000))) {
				case Ok(m): m;
				case Err(e):
					assertTrue(label + " meter", false, e.message);
					return;
			};
			var mem = new VmPagedMemory(cfg);
			var heap = new VmSlabHeap(mem);
			var locals = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			var ai = 0;
			while (ai < args.length) {
				locals.pushI32(args[ai]);
				ai = ai + 1;
			}
			switch (VmExec.execModuleEx(lowered, f.fnIdx, cfg, meter, heap, locals, null, null, null, VmMemory.MAX_FRAME_BYTES, null, 0, null)) {
				case Ok(res):
					var v = VmExecCallFrame.popSaved(res.slots);
					assertTrue(label, v != null && v.tag == VmMemory.TAG_I32 && v.lo == expected, v == null ? "null" : "tag=" + v.tag + " lo=" + v.lo);
				case Err(e):
					assertTrue(label, false, e.code + ": " + e.message);
			}
		};

		runI32("canonical-op loopSum == 6", fWhile, [], 6);
		runI32("canonical-op swScalar(2) == 20", fSw, [2], 20);
		runI32("canonical-op swScalar(5) == 99", fSw, [5], 99);
		runI32("canonical-op tupSum == 42", fTup, [], 42);

		if (fBytes != null) {
			var meterB = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(100000))) {
				case Ok(m): m;
				case Err(e):
					assertTrue("canonical-op sliceBytes meter", false, e.message);
					return;
			};
			var memB = new VmPagedMemory(cfg);
			var heapB = new VmSlabHeap(memB);
			var slicesB = new VmExec.VmSliceTable();
			switch (VmExec.execModuleEx(lowered, fBytes.fnIdx, cfg, meterB, heapB, null, null, null, slicesB, VmMemory.MAX_FRAME_BYTES, null, 0, null)) {
				case Ok(res):
					var sv = VmExecCallFrame.popSaved(res.slots);
					assertTrue("canonical-op sliceBytes returns slice ref", sv != null && sv.tag == VmMemory.TAG_SLICE_VIEW, sv == null ? "null" : "tag=" + sv.tag);
					if (sv != null) {
						switch (VmExec.readSliceBytes(sv.lo, slicesB, heapB, null, null)) {
							case Ok(sb):
								assertTrue("canonical-op sliceBytes == 'world'", sb.getString(0, sb.length) == "world", "got " + sb.getString(0, sb.length));
							case Err(e):
								assertTrue("canonical-op readSliceBytes", false, e.code + ": " + e.message);
						}
					}
				case Err(e):
					assertTrue("canonical-op sliceBytes exec", false, e.code + ": " + e.message);
			}
		}
		if (fMap != null) {
			var meterM = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(100000))) {
				case Ok(m): m;
				case Err(e):
					assertTrue("canonical-op mkMap meter", false, e.message);
					return;
			};
			var memM = new VmPagedMemory(cfg);
			var heapM = new VmSlabHeap(memM);
			switch (VmExec.execModule(lowered, fMap.fnIdx, cfg, meterM, heapM)) {
				case Ok(_): assertTrue("canonical-op mkMap exec ok", true, "");
				case Err(e): assertTrue("canonical-op mkMap exec", false, e.code + ": " + e.message);
			}
		}
		if (fI64 != null) {
			var meter64 = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(100000))) {
				case Ok(m): m;
				case Err(e):
					assertTrue("canonical-op incI64 meter", false, e.message);
					return;
			};
			var mem64 = new VmPagedMemory(cfg);
			var heap64 = new VmSlabHeap(mem64);
			switch (VmExec.execModule(lowered, fI64.fnIdx, cfg, meter64, heap64)) {
				case Ok(res):
					var v = VmExecCallFrame.popSaved(res.slots);
					assertTrue("canonical-op incI64 == 42", v != null && v.tag == VmMemory.TAG_I64 && v.lo == 42 && v.hi == 0, v == null ? "null" : "tag=" + v.tag + " lo=" + v.lo);
				case Err(e):
					assertTrue("canonical-op incI64 exec", false, e.code + ": " + e.message);
			}
		}
		if (fDec != null) {
			var meterD = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(100000))) {
				case Ok(m): m;
				case Err(e):
					assertTrue("canonical-op decLit meter", false, e.message);
					return;
			};
			var memD = new VmPagedMemory(cfg);
			var heapD = new VmSlabHeap(memD);
			switch (VmExec.execModule(lowered, fDec.fnIdx, cfg, meterD, heapD)) {
				case Ok(res):
					var v = VmExecCallFrame.popSaved(res.slots);
					assertTrue("canonical-op decLit exec heap ref", v != null && v.tag == VmMemory.TAG_HEAP_REF, v == null ? "null" : "tag=" + v.tag);
				case Err(e):
					assertTrue("canonical-op decLit exec", false, e.code + ": " + e.message);
			}
		}
	}

	static function testBytecodeLoweringRegressions():Void {
		// Canonical quiet NaN bit patterns for f32 and f64
		var f32Buf = {bytes: ([] : Array<Int>)};
		BirToBbc.cbF32LE(f32Buf, Math.NaN);
		assertTrue(
			"lowering cbF32LE canonical quiet NaN",
			f32Buf.bytes.length == 4
				&& f32Buf.bytes[0] == 0x00
				&& f32Buf.bytes[1] == 0x00
				&& f32Buf.bytes[2] == 0xC0
				&& f32Buf.bytes[3] == 0x7F,
			"got " + Std.string(f32Buf.bytes)
		);

		var f64Buf = {bytes: ([] : Array<Int>)};
		BirToBbc.cbF64LE(f64Buf, Math.NaN);
		assertTrue(
			"lowering cbF64LE canonical quiet NaN",
			f64Buf.bytes.length == 8
				&& f64Buf.bytes[0] == 0x00
				&& f64Buf.bytes[1] == 0x00
				&& f64Buf.bytes[2] == 0x00
				&& f64Buf.bytes[3] == 0x00
				&& f64Buf.bytes[4] == 0x00
				&& f64Buf.bytes[5] == 0x00
				&& f64Buf.bytes[6] == 0xF8
				&& f64Buf.bytes[7] == 0x7F,
			"got " + Std.string(f64Buf.bytes)
		);

		var f32OneBuf = {bytes: ([] : Array<Int>)};
		BirToBbc.cbF32LE(f32OneBuf, 1.0);
		assertTrue(
			"lowering cbF32LE 1.0 untouched",
			f32OneBuf.bytes.length == 4 && f32OneBuf.bytes[2] == 0x80 && f32OneBuf.bytes[3] == 0x3F,
			"got " + Std.string(f32OneBuf.bytes)
		);

		// internBodyBytes FNV-1a bucketed deduplication + exact equality check
		var emitter = new BirToBbc(true, false, "test", 64, 1000, 128, 256, [], []);
		var b1 = Bytes.ofString("hello-bytes");
		var b2 = Bytes.ofString("hello-bytes");
		var b3 = Bytes.ofString("hello-bytex");
		var b4 = Bytes.ofString("hello-bytes-extra");
		var i1 = emitter.internBodyBytes(b1);
		var i2 = emitter.internBodyBytes(b2);
		var i3 = emitter.internBodyBytes(b3);
		var i4 = emitter.internBodyBytes(b4);
		assertTrue("lowering internBodyBytes dedups equal bytes", i1 == i2, "i1=" + i1 + " i2=" + i2);
		assertTrue("lowering internBodyBytes separates same-len diff bytes", i3 != i1, "i3=" + i3 + " i1=" + i1);
		assertTrue("lowering internBodyBytes separates diff-len bytes", i4 != i1 && i4 != i3, "i4=" + i4);
		assertTrue("lowering internBodyBytes count == 3", emitter.bodyConsts.length == 3, "len=" + emitter.bodyConsts.length);
		assertTrue("lowering hashBytesFnv1a empty", BirToBbc.hashBytesFnv1a(Bytes.ofString("")) == -2128831035, "bad empty hash");
		assertTrue("lowering hashBytesFnv1a 'a'", BirToBbc.hashBytesFnv1a(Bytes.ofString("a")) == -468965076, "bad 'a' hash");

		// recordSmap skips null/invalid spans and does not fabricate 1:1
		emitter.recordSmap(BbcWriter.SMAP_STMT, 0, null);
		emitter.recordSmap(BbcWriter.SMAP_STMT, 1, {fileIdx: 0, start: 0, end: 0, line: 0, col: 1});
		emitter.recordSmap(BbcWriter.SMAP_STMT, 2, {fileIdx: 0, start: 0, end: 0, line: 1, col: 0});
		emitter.recordSmap(BbcWriter.SMAP_STMT, 3, {fileIdx: 0, start: 0, end: 0, line: -1, col: 5});
		assertTrue("lowering recordSmap skips invalid spans", emitter.smapEntries.length == 0, "len=" + emitter.smapEntries.length);

		// Empty SMAP section omitted even when includeSmap is true
		switch (emitter.assembleContainer(emitter.internPool("empty_smap"), "")) {
			case Ok(res):
				assertTrue("lowering empty smap hasSmap=false", !res.hasSmap, "expected hasSmap=false");
				switch (BbcReader.decode(res.bytes)) {
					case Ok(dm):
						assertTrue("lowering empty smap decoded hasSmap=false", !dm.hasSmap, "expected decoded hasSmap=false");
					case Err(e):
						assertTrue("lowering empty smap decode", false, e.code + ": " + e.message);
				}
			case Err(e):
				assertTrue("lowering empty smap assemble", false, e.code + ": " + e.message);
		}

		emitter.recordSmap(BbcWriter.SMAP_STMT, 4, {fileIdx: 0, start: 0, end: 0, line: 7, col: 3});
		assertTrue(
			"lowering recordSmap keeps valid span",
			emitter.smapEntries.length == 1 && emitter.smapEntries[0].line == 7 && emitter.smapEntries[0].col == 3,
			"len=" + emitter.smapEntries.length
		);

		// writeMetaTrailer Err aborts emit with META_TRAILER_FAILED
		var baseExpr:IrExpr = {kind: EConst(ICInt(1)), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		var badTypeFns = [{name: "overflow_tf", paramCount: 0x10000, irCanonical: "() -> Void", isExported: true}];
		switch (BirToBbc.emit(makeMinimalProg(baseExpr), {typeFns: badTypeFns})) {
			case Ok(_):
				assertTrue("lowering meta trailer error propagated", false, "expected Err");
			case Err(e):
				assertTrue("lowering meta trailer error code", e.code == "META_TRAILER_FAILED", "got " + e.code + ": " + e.message);
		}
	}

	static function testBirToBbcSoundnessRegressions():Void {
		var sp = zeroSpan();
		var i32 = bir.IrTypes.IrType.TInt(32);
		var strTy = bir.IrTypes.IrType.TString;
		var voidTy = bir.IrTypes.IrType.TVoid;
		var mk = function(k:bir.IrAst.IrExprKind, ty:bir.IrTypes.IrType):IrExpr {
			return {kind: k, ty: ty, span: sp, floatRole: FRNone, useMode: UMRead};
		};
		var mkVar = function(id:Int, name:String, ty:bir.IrTypes.IrType):IrVar {
			return {id: id, name: name, ty: ty, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp};
		};

		// 1. Multi-catch emits BINOP_IS dispatch for catches[0..n-1] + fallback FAULT_THROW
		var cInt = mkVar(7001, "ei", i32);
		var cStr = mkVar(7002, "es", strTy);
		var multiCatchTry = mk(ETry(
			mk(EThrow(mk(EConst(ICString("boom")), strTy)), i32),
			[
				{local: cInt, body: mk(EConst(ICInt(10)), i32), span: sp},
				{local: cStr, body: mk(EConst(ICInt(20)), i32), span: sp}
			]
		), i32);
		switch (BirToBbc.emit(makeMinimalProg(multiCatchTry))) {
			case Ok(r):
				var hasBinopIs = false;
				switch (BbcReader.decode(r.bytes)) {
					case Ok(dm):
						var bi = 0;
						while (bi < dm.functions.length) {
							var code = dm.functions[bi].code;
							var ci = 0;
							while (ci + 1 < code.length) {
								if (code.get(ci) == BbcWriter.OP_BINOP && code.get(ci + 1) == BbcWriter.BINOP_IS) {
									hasBinopIs = true;
								}
								ci = ci + 1;
							}
							bi = bi + 1;
						}
						assertTrue("soundness multi-catch emits BINOP_IS dispatch", hasBinopIs, "missing BINOP_IS");
						assertTrue("soundness multi-catch balanced FAULT_THROW", countOpcodeInBbc(r.bytes, BbcWriter.OP_FAULT_BOUNDARY) >= 4, "expected enter+throw+exit+rethrow");
					case Err(e):
						assertTrue("soundness multi-catch decode", false, e.code + ": " + e.message);
				}
			case Err(e):
				assertTrue("soundness multi-catch emit", false, e.code + ": " + e.message);
		}

		// 2. Non-local return inside try uses balanced FAULT_EXIT trampoline
		var cRet = mkVar(7003, "er", i32);
		var retInTry = mk(ETry(
			mk(EReturn(mk(EConst(ICInt(7)), i32)), voidTy),
			[{local: cRet, body: mk(EConst(ICInt(8)), i32), span: sp}]
		), i32);
		switch (BirToBbc.emit(makeMinimalProg(retInTry))) {
			case Ok(r):
				switch (BbcReader.decode(r.bytes)) {
					case Ok(dm):
						assertTrue("soundness return in try decodes cleanly", dm.functions.length > 0, "no fn bodies");
						var vmRes = execVmWithHeap("soundness return in try exec", r.bytes, "test.Mod.run", []);
						assertTrue("soundness return in try returns 7", vmRes != null && vmRes.slot != null && vmRes.slot.tag == VmMemory.TAG_I32 && vmRes.slot.lo == 7, "unexpected result");
					case Err(e):
						assertTrue("soundness return in try decode", false, e.code + ": " + e.message);
				}
			case Err(e):
				assertTrue("soundness return in try emit", false, e.code + ": " + e.message);
		}

		// 3. Void try body skips tryResultSlot store
		var cVoid = mkVar(7004, "ev", i32);
		var vLocal = mkVar(7005, "x", i32);
		var voidTry = mk(ETry(
			mk(EVar(vLocal, mk(EConst(ICInt(1)), i32)), voidTy),
			[{local: cVoid, body: mk(EConst(ICInt(0)), i32), span: sp}]
		), i32);
		switch (BirToBbc.emit(makeMinimalProg(voidTry))) {
			case Ok(r):
				switch (BbcReader.decode(r.bytes)) {
					case Ok(_): assertTrue("soundness void try decodes cleanly", true, "");
					case Err(e): assertTrue("soundness void try decode", false, e.code + ": " + e.message);
				}
			case Err(e):
				assertTrue("soundness void try emit", false, e.code + ": " + e.message);
		}

		// 4. break inside closure nested in loop must fail with BREAK_OUTSIDE_LOOP
		var loopIter = mkVar(7010, "i", i32);
		var closureFn:bir.IrAst.IrFunc = {
			args: [],
			retTy: voidTy,
			body: mk(EBreak, voidTy),
			span: sp
		};
		var loopWithClosureBreak = mk(ERangeFor(
			loopIter,
			mk(EConst(ICInt(0)), i32),
			mk(EConst(ICInt(3)), i32),
			mk(EFunction(closureFn), bir.IrTypes.IrType.TFn([], voidTy))
		), voidTy);
		switch (BirToBbc.emit(makeMinimalProg(loopWithClosureBreak))) {
			case Ok(_):
				assertTrue("soundness break in closure rejected", false, "expected BREAK_OUTSIDE_LOOP");
			case Err(e):
				assertTrue("soundness break in closure code", e.code == "BREAK_OUTSIDE_LOOP", "got " + e.code + ": " + e.message);
		}

		// 5. lastExprPushedValue accurately tracks real stack effects for custom calls and non-pushing statements
		var emitter = new BirToBbc(true, false, BbcWriter.DEFAULT_COMPILER_SEMANTICS_VERSION, 64, 10000, 1024, 512, [], []);
		var objVar = mkVar(7020, "o", i32);
		var varStmt = mk(EVar(mkVar(7021, "z", i32), mk(EConst(ICInt(1)), i32)), voidTy);
		emitter.lowerExpr(varStmt, {bytes: []}, function(id:Int):Int { return id; }, 0);
		assertTrue("soundness lastExprPushedValue var decl == false", !emitter.lastExprPushedValue, "expected false");
		var customCall = mk(ECall(
			mk(EField(mk(ELocal(objVar), i32), "customOp", false), bir.IrTypes.IrType.TFn([], i32)),
			[]
		), i32);
		var customFnEmitter = new BirToBbc(true, false, BbcWriter.DEFAULT_COMPILER_SEMANTICS_VERSION, 64, 10000, 1024, 512, [], []);
		customFnEmitter.fnIndexByName.set("test.CustomBox.customOp", 0);
		customFnEmitter.fnIndexKeys.push("test.CustomBox.customOp");
		var boxVar = mkVar(7022, "b", bir.IrTypes.IrType.TClass("test.CustomBox", []));
		var customBoxCall = mk(ECall(
			mk(EField(mk(ELocal(boxVar), boxVar.ty), "customOp", false), bir.IrTypes.IrType.TFn([], i32)),
			[]
		), i32);
		customFnEmitter.lowerExpr(customBoxCall, {bytes: []}, function(id:Int):Int { return id; }, 0);
		assertTrue("soundness lastExprPushedValue custom non-whitelist call == true", customFnEmitter.lastExprPushedValue, "expected true");
		var customBlock = mk(EBlock([customBoxCall, mk(EConst(ICInt(42)), i32)]), i32);
		var blockBuf = {bytes: []};
		customFnEmitter.lowerExpr(customBlock, blockBuf, function(id:Int):Int { return id; }, 0);
		var hasLocalLetDrop = false;
		var bi = 0;
		while (bi < blockBuf.bytes.length) {
			if (blockBuf.bytes[bi] == BbcWriter.OP_LOCAL_LET) {
				hasLocalLetDrop = true;
				break;
			}
			bi = bi + 1;
		}
		assertTrue("soundness EBlock discards custom non-whitelist call result", hasLocalLetDrop, "expected OP_LOCAL_LET discard");
		assertTrue("soundness customCall local ref non-null", customCall != null, "unreachable");

		// 6. for (i in 0...bound) { bound = bound + 1; count = count + 1; } evaluates bound once before loop header
		var boundVar = mkVar(7030, "bound", i32);
		var countVar = mkVar(7032, "count", i32);
		var forIter = mkVar(7031, "i", i32);
		var rangeForBound = mk(EBlock([
			mk(EVar(boundVar, mk(EConst(ICInt(2)), i32)), voidTy),
			mk(EVar(countVar, mk(EConst(ICInt(0)), i32)), voidTy),
			mk(ERangeFor(forIter, mk(EConst(ICInt(0)), i32), mk(ELocal(boundVar), i32), mk(EBlock([
				mk(EBinOp(BOAssign, mk(ELocal(boundVar), i32), mk(EBinOp(BOAdd, mk(ELocal(boundVar), i32), mk(EConst(ICInt(1)), i32)), i32)), voidTy),
				mk(EBinOp(BOAssign, mk(ELocal(countVar), i32), mk(EBinOp(BOAdd, mk(ELocal(countVar), i32), mk(EConst(ICInt(1)), i32)), i32)), voidTy)
			]), voidTy)), voidTy),
			mk(ELocal(countVar), i32)
		]), i32);
		switch (BirToBbc.emit(makeMinimalProg(rangeForBound))) {
			case Ok(r):
				var vmFor = execVmWithHeap("soundness range for bound eval once", r.bytes, "test.Mod.run", []);
				assertTrue("soundness range for bound evaluated once (count==2)", vmFor != null && vmFor.slot != null && vmFor.slot.tag == VmMemory.TAG_I32 && vmFor.slot.lo == 2, "expected 2, got " + (vmFor != null && vmFor.slot != null ? Std.string(vmFor.slot.lo) : vmFor.errMsg));
			case Err(e):
				assertTrue("soundness range for emit", false, e.code + ": " + e.message);
		}

		// 7. canMoveOnReturn excludes borrowed/inout/defer-captured vars
		var vOwned = mkVar(7040, "owned", i32);
		var vBorrowed:IrVar = {id: 7041, name: "brw", ty: i32, isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, ownership: bir.IrTypes.OwnershipKind.OKBorrowed, span: sp};
		var vInout:IrVar = {id: 7042, name: "io", ty: i32, isMutable: true, isInout: true, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: sp};
		var vDefer = mkVar(7043, "defv", i32);
		emitter.currentDeferCapturedVarIds.set(7043, true);
		assertTrue("soundness canMoveOnReturn owned local", emitter.canMoveOnReturn(vOwned), "expected true");
		assertTrue("soundness canMoveOnReturn borrowed excluded", !emitter.canMoveOnReturn(vBorrowed), "expected false");
		assertTrue("soundness canMoveOnReturn inout excluded", !emitter.canMoveOnReturn(vInout), "expected false");
		assertTrue("soundness canMoveOnReturn defer-captured excluded", !emitter.canMoveOnReturn(vDefer), "expected false");

		// 8. resolveSwitchEnumTag preserves canonical Option/Result ABI tags and resolves declared custom enums
		emitter.enumCtorTagByName.set("test.CustomOrder.First", 0);
		emitter.enumCtorTagByName.set("test.CustomOrder.Second", 1);
		assertTrue(
			"enum-tag custom enum First == 0",
			emitter.resolveSwitchEnumTag(bir.IrTypes.IrType.TEnum("test.CustomOrder", []), mk(EConst(ICString("First")), strTy)) == 0,
			"expected 0"
		);
		assertTrue(
			"enum-tag custom enum Second == 1",
			emitter.resolveSwitchEnumTag(bir.IrTypes.IrType.TEnum("test.CustomOrder", []), mk(EConst(ICString("Second")), strTy)) == 1,
			"expected 1"
		);
		assertTrue(
			"enum-tag canonical Option.None == 0",
			emitter.resolveSwitchEnumTag(bir.IrTypes.IrType.TEnum("Option", []), mk(EConst(ICString("None")), strTy)) == 0,
			"expected 0"
		);
		assertTrue(
			"enum-tag canonical Option.Some == 1",
			emitter.resolveSwitchEnumTag(bir.IrTypes.IrType.TEnum("Option", []), mk(EConst(ICString("Some")), strTy)) == 1,
			"expected 1"
		);
		assertTrue(
			"enum-tag undeclared Result.Ok fallback == 0",
			emitter.resolveSwitchEnumTag(bir.IrTypes.IrType.TEnum("Result", []), mk(EConst(ICString("Ok")), strTy)) == 0,
			"expected 0"
		);
		assertTrue(
			"enum-tag undeclared Result.Err fallback == 1",
			emitter.resolveSwitchEnumTag(bir.IrTypes.IrType.TEnum("Result", []), mk(EConst(ICString("Err")), strTy)) == 1,
			"expected 1"
		);
		emitter.enumCtorTagByName.set("test.Option.Some", 0);
		emitter.enumCtorTagByName.set("test.Option.None", 1);
		assertTrue(
			"enum-tag user reversed test.Option.Some == 0",
			emitter.resolveSwitchEnumTag(bir.IrTypes.IrType.TEnum("test.Option", []), mk(EConst(ICString("Some")), strTy)) == 0,
			"expected 0"
		);
		assertTrue(
			"enum-tag user reversed test.Option.None == 1",
			emitter.resolveSwitchEnumTag(bir.IrTypes.IrType.TEnum("test.Option", []), mk(EConst(ICString("None")), strTy)) == 1,
			"expected 1"
		);

		// 9. eTagNN overflow checks at both EField (unit) and ECall (payload) sites
		var bigEnumTy = bir.IrTypes.IrType.TEnum("test.BigEnum", []);
		var tagUnitEmitter = new BirToBbc(true, false, BbcWriter.DEFAULT_COMPILER_SEMANTICS_VERSION, 64, 10000, 1024, 512, [], []);
		tagUnitEmitter.enumCtorTagByName.set("test.BigEnum.UnitTooBig", 0x10000);
		var bigUnitExpr = mk(EField(mk(ETypeExpr("test.BigEnum"), bigEnumTy), "UnitTooBig", false), bigEnumTy);
		tagUnitEmitter.lowerExpr(bigUnitExpr, {bytes: []}, function(id:Int):Int { return id; }, 0);
		assertTrue(
			"enum-tag unit enum tag overflow code",
			tagUnitEmitter.emitErr != null && tagUnitEmitter.emitErr.code == "ENUM_TAG_OVERFLOW",
			"got " + (tagUnitEmitter.emitErr != null ? tagUnitEmitter.emitErr.code + ": " + tagUnitEmitter.emitErr.message : "Ok")
		);
		var tagArgEmitter = new BirToBbc(true, false, BbcWriter.DEFAULT_COMPILER_SEMANTICS_VERSION, 64, 10000, 1024, 512, [], []);
		tagArgEmitter.enumCtorTagByName.set("test.BigEnum.ArgTooBig", 0x10001);
		var bigArgExpr = mk(ECall(
			mk(EField(mk(ETypeExpr("test.BigEnum"), bigEnumTy), "ArgTooBig", false), bir.IrTypes.IrType.TFn([{name: "v", ty: i32, isOptional: false}], bigEnumTy)),
			[mk(EConst(ICInt(1)), i32)]
		), bigEnumTy);
		tagArgEmitter.lowerExpr(bigArgExpr, {bytes: []}, function(id:Int):Int { return id; }, 0);
		assertTrue(
			"enum-tag payload enum tag overflow code",
			tagArgEmitter.emitErr != null && tagArgEmitter.emitErr.code == "ENUM_TAG_OVERFLOW",
			"got " + (tagArgEmitter.emitErr != null ? tagArgEmitter.emitErr.code + ": " + tagArgEmitter.emitErr.message : "Ok")
		);
	}

	static function runSuite():Void {
		passed = 0;
		failed = 0;
		testPositiveCases();
		testVmExecution();
		testThisAndReceiverCalls();
		testIncDecAssignSpread();
		testEnumAndNewCtor();
		testFloatAndDecimal128();
		testNumericCasts();
		testArrayNewAndTypedArray();
		testStaticQualifiedAndInheritance();
		testTryThrow();
		testFlowFrame();
		testCanonicalOpcodes();
		testPerceusDropAndMove();
		testCryptoVectors();
		testNegativeCases();
		testWu22IsolationAndDigests();
		testBytecodeLoweringRegressions();
		testBirToBbcSoundnessRegressions();
		Console.log("BirToBbcAssertTest: " + passed + " passed, " + failed + " failed");
	}

	@:test("BirToBbcAssertTest")
	public static function testSuite():Void {
		runSuite();
		Test.equals(0, failed, "BirToBbcAssertTest failures");
		Test.ok(passed > 0, "BirToBbcAssertTest ran checks");
	}

	public static function main():Void {
		runSuite();
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

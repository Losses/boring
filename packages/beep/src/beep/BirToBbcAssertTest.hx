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
import beep.Vm;
import beep.Vm.VmValue;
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

	static function assertVmI32(name:String, bbc:Bytes, fnName:String, args:Array<VmValue>, expected:Int):Void {
		switch (Vm.runFunction(bbc, fnName, args)) {
			case Ok(val):
				switch (val) {
					case VI32(got):
						assertTrue(name, got == expected, "expected " + expected + ", got " + got);
					case _:
						assertTrue(name, false, "expected VI32(" + expected + "), got " + Vm.valueToString(val));
				}
			case Err(e):
				assertTrue(name, false, e.code + ": " + e.message + " @" + e.pc);
		}
	}

	static function assertVmF64(name:String, bbc:Bytes, fnName:String, args:Array<VmValue>, expected:Float):Void {
		switch (Vm.runFunction(bbc, fnName, args)) {
			case Ok(val):
				switch (val) {
					case VF64(got):
						var diff = got - expected;
						if (diff < 0) diff = -diff;
						assertTrue(name, diff < 0.0001, "expected " + expected + ", got " + got);
					case _:
						assertTrue(name, false, "expected VF64(" + expected + "), got " + Vm.valueToString(val));
				}
			case Err(e):
				assertTrue(name, false, e.code + ": " + e.message + " @" + e.pc);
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
  var c = Counter { val: start }
  c.val = c.val + 5
  c.val += 7
  return c.val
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

		assertVmI32("vm multi-arg call", bbc, resolveFnName(".call_add3"), [VI32(5)], 35);
		assertVmI32("vm record field_set + field_get + +=", bbc, resolveFnName(".rec_field_ops"), [VI32(3)], 15);
		assertVmI32("vm array index_set + index_get + +=", bbc, resolveFnName(".arr_index_ops"), [], 70);
		assertVmI32("vm while break+continue", bbc, resolveFnName(".while_break_continue"), [VI32(10)], 18);
		assertVmI32("vm for continue", bbc, resolveFnName(".for_sum"), [VI32(5)], 8);
		assertVmI32("vm switch case 1", bbc, resolveFnName(".switch_val"), [VI32(1)], 100);
		assertVmI32("vm switch case 2", bbc, resolveFnName(".switch_val"), [VI32(2)], 200);
		assertVmI32("vm switch default", bbc, resolveFnName(".switch_val"), [VI32(9)], 999);

		// Numeric casts via BIR ECast (Int -> Float64, Float64 -> Int)
		var intArg:IrVar = {id: 1, name: "x", ty: bir.IrTypes.IrType.TInt(32), isMutable: false, isInout: false, isCaptured: false, floatRole: FRNone, useMode: UMRead, span: zeroSpan()};
		var localX:IrExpr = {kind: ELocal(intArg), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		var castF64:IrExpr = {kind: ECast(localX, bir.IrTypes.IrType.TFloat(FRAccumulator), CKNumericConvert), ty: bir.IrTypes.IrType.TFloat(FRAccumulator), span: zeroSpan(), floatRole: FRAccumulator, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(castF64, [intArg]))) {
			case Ok(r):
				assertVmF64("vm cast I32->F64", r.bytes, "test.Mod.run", [VI32(7)], 7.0);
			case Err(e):
				assertTrue("vm cast I32->F64 emit", false, e.code + ": " + e.message);
		}
		var fltArg:IrVar = {id: 2, name: "y", ty: bir.IrTypes.IrType.TFloat(FRAccumulator), isMutable: false, isInout: false, isCaptured: false, floatRole: FRAccumulator, useMode: UMRead, span: zeroSpan()};
		var localY:IrExpr = {kind: ELocal(fltArg), ty: bir.IrTypes.IrType.TFloat(FRAccumulator), span: zeroSpan(), floatRole: FRAccumulator, useMode: UMRead};
		var castI32:IrExpr = {kind: ECast(localY, bir.IrTypes.IrType.TInt(32), CKDowncast), ty: bir.IrTypes.IrType.TInt(32), span: zeroSpan(), floatRole: FRNone, useMode: UMRead};
		switch (BirToBbc.emit(makeMinimalProg(castI32, [fltArg]))) {
			case Ok(r):
				assertVmI32("vm cast F64->I32", r.bytes, "test.Mod.run", [VF64(9.7)], 9);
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

	public static function main():Void {
		testPositiveCases();
		testVmExecution();
		testNegativeCases();
		Console.log("BirToBbcAssertTest: " + passed + " passed, " + failed + " failed");
		if (failed > 0) {
			Process.exit(1);
		}
	}
}

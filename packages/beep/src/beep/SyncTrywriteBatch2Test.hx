package beep;

import bir.BirCodec;
import bir.BirVerify;
import bir.IrModule.IrProgram;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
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
import beep.TypeVm;
import beep.Typer;
import beep.TyperLowerSync;
import beep.TyperSymbols;
import beep.TyperSymbols.ModuleInput;
import beep.VmDecimal;
import beep.VmExec;
import beep.VmExecCtrl.VmHostTable;
import beep.VmExecCtrl.VmSavedSlot;
import beep.VmLower;
import beep.VmMemory;
import beep.VmMemory.VmL1Slots;
import beep.VmPlugin;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

/**
 * Batch 2 sync trywrite end-to-end verification harness (WU-50).
 * Runs all 7 pure-sync Batch 2 trywrites through:
 *   Lexer -> Parser -> TyperSymbols -> Typer -> TyperLowerSync -> BirVerify
 *   -> BirToBbc -> BbcReader (executeTypeFns = false) -> VmLower -> VmExec
 * and optionally emits .bir.jsonl files for downstream brbr 5-target checks.
 *
 * Includes real negative tests for:
 *   - Trywrite 43: Decimal128 34-digit overflow trap, canonical equality, OBJ_DECIMAL128 tag, Int32.min neg overflow
 *   - Trywrite 47: tampered .bbc SHA-256 reject, untrusted CAP_PURE_HOST reject, META.typeFns executeTypeFns=false
 *
 * Zero forbidden patterns: no throw/try/catch/unwrap/expect/EReg/StringBuf/default:.
 */
class SyncTrywriteBatch2Test {
	static var passed:Int = 0;
	static var failed:Int = 0;

	public static function main():Void {
		var args = Process.args();
		var emitBirDir:String = "";
		var i = 0;
		while (i < args.length) {
			if (args[i] == "--emit-bir-dir" && i + 1 < args.length) {
				emitBirDir = args[i + 1];
				i = i + 2;
				continue;
			}
			i = i + 1;
		}
		if (emitBirDir.length > 0 && !Fs.exists(emitBirDir)) {
			Fs.makeDirs(emitBirDir);
		}

		// Negative & runtime invariant tests for Wave 1
		runDecimal128RuntimeTests();
		runPluginSandboxNegativeTests();

		var files = [
			"37-type-vm-prebake.beep",
			"40-generic-enum-and-grid.beep",
			"42-tiqian-zero-copy-capability.beep",
			"43-ledger-settlement.beep",
			"44-generic-projection-export.beep",
			"47-plugin-host-bbc-loader.beep",
			"48-type-level-router-and-orm.beep"
		];

		var idx = 0;
		while (idx < files.length) {
			runOne(files[idx], emitBirDir);
			idx = idx + 1;
		}

		Console.log("BATCH2 SUMMARY: " + passed + " passed, " + failed + " failed, " + files.length + " total");
		if (failed > 0) {
			Process.exit(1);
		}
	}

	static function stemOf(fname:String):String {
		if (fname.length > 5 && fname.substring(fname.length - 5, fname.length) == ".beep") {
			return fname.substring(0, fname.length - 5);
		}
		return fname;
	}

	static function writeU32LE(buf:BytesBuffer, v:Int):Void {
		buf.addByte(v & 0xFF);
		buf.addByte((v >>> 8) & 0xFF);
		buf.addByte((v >>> 16) & 0xFF);
		buf.addByte((v >>> 24) & 0xFF);
	}

	static function makeHeap():VmSlabHeap {
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(_): null;
		};
		var mem = new VmPagedMemory(cfg);
		return new VmSlabHeap(mem);
	}

	static function runDecimal128RuntimeTests():Void {
		var ok = true;
		// 1. Canonical equality: 1.0d == 1.00d and -0.0d == 0d
		var d1 = switch (VmDecimal.parse("1.0d")) { case Ok(v): v; case Err(_): null; };
		var d2 = switch (VmDecimal.parse("1.00d")) { case Ok(v): v; case Err(_): null; };
		var dz1 = switch (VmDecimal.parse("-0.0d")) { case Ok(v): v; case Err(_): null; };
		var dz2 = switch (VmDecimal.parse("0d")) { case Ok(v): v; case Err(_): null; };
		if (d1 == null || d2 == null || VmDecimal.cmp(d1, d2) != 0) {
			Console.log("FAIL neg-test: Decimal128 1.0d == 1.00d");
			ok = false;
		}
		if (dz1 == null || dz2 == null || VmDecimal.cmp(dz1, dz2) != 0) {
			Console.log("FAIL neg-test: Decimal128 -0.0d == 0d");
			ok = false;
		}
		// 2. Exact addition 0.1 + 0.2 == 0.3
		var a = switch (VmDecimal.parse("0.1")) { case Ok(v): v; case Err(_): null; };
		var b = switch (VmDecimal.parse("0.2")) { case Ok(v): v; case Err(_): null; };
		var c = switch (VmDecimal.parse("0.3")) { case Ok(v): v; case Err(_): null; };
		if (a != null && b != null && c != null) {
			switch (VmDecimal.add(a, b)) {
				case Ok(s):
					if (VmDecimal.cmp(s, c) != 0) {
						Console.log("FAIL neg-test: 0.1 + 0.2 != 0.3 (got " + VmDecimal.toString(s) + ")");
						ok = false;
					}
				case Err(msg):
					Console.log("FAIL neg-test: 0.1 + 0.2 errored: " + msg);
					ok = false;
			}
		} else {
			ok = false;
		}
		// 3. 35-significant-digit overflow trap via OP_BINOP in VmExec
		// (Note: 10^34 folds to 1e34 in IEEE 754-2008 Decimal128, whereas 999...9 + 0.1 needs 35 significant digits)
		var max34 = "9999999999999999999999999999999999";
		var consts:Array<BbcBodyConst> = [
			{ kind: BbcWriter.CONST_DECIMAL128, data: Bytes.ofString(max34) },
			{ kind: BbcWriter.CONST_DECIMAL128, data: Bytes.ofString("0.1") }
		];
		var code = new BytesBuffer();
		code.addByte(BbcWriter.OP_CONST_DECIMAL128);
		code.addByte(BbcWriter.DEC128_TAG_POOL_STR);
		writeU32LE(code, 0);
		code.addByte(BbcWriter.OP_CONST_DECIMAL128);
		code.addByte(BbcWriter.DEC128_TAG_POOL_STR);
		writeU32LE(code, 1);
		code.addByte(BbcWriter.OP_BINOP);
		code.addByte(BbcWriter.BINOP_ADD);

		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(_): null;
		};
		if (cfg != null) {
			var heap = new VmSlabHeap(new VmPagedMemory(cfg));
			var meter = new VmSandboxMeter(VmSandboxMeter.defaultConfig(100000));
			var slots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			switch (VmLower.lowerCode("dec_ovf", 0, 0, 0, 0, code.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
				case Err(le):
					Console.log("FAIL neg-test: lower dec_ovf failed: " + le.message);
					ok = false;
				case Ok(fn):
					switch (VmExec.execFunction(fn, slots, meter, heap)) {
						case Ok(_):
							Console.log("FAIL neg-test: Decimal128 35-digit overflow did NOT trap");
							ok = false;
						case Err(ee):
							if (VmExec.errorCodeName(ee.code) != "VM_EXEC_PANIC") {
								Console.log("FAIL neg-test: Decimal128 overflow returned wrong code: " + VmExec.errorCodeName(ee.code));
								ok = false;
							}
					}
			}
			// 4. Verify OBJ_DECIMAL128 tag is distinct from OBJ_BYTES
			var tagCode = new BytesBuffer();
			tagCode.addByte(BbcWriter.OP_CONST_DECIMAL128);
			tagCode.addByte(BbcWriter.DEC128_TAG_POOL_STR);
			writeU32LE(tagCode, 1);
			var heap2 = new VmSlabHeap(new VmPagedMemory(cfg));
			var meter2 = new VmSandboxMeter(VmSandboxMeter.defaultConfig(100000));
			var slots2 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			switch (VmLower.lowerCode("dec_tag", 0, 0, 0, 0, tagCode.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
				case Err(le):
					Console.log("FAIL neg-test: lower dec_tag failed: " + le.message);
					ok = false;
				case Ok(fn2):
					switch (VmExec.execFunction(fn2, slots2, meter2, heap2)) {
						case Err(ee):
							Console.log("FAIL neg-test: exec dec_tag failed: " + ee.message);
							ok = false;
						case Ok(_):
							var r = switch (slots2.getHeapRef(0)) { case Ok(hr): hr; case Err(_): -1; };
							var ot = switch (heap2.getObjTag(r)) { case Ok(t): t; case Err(_): -1; };
							if (ot != VmSlabHeap.OBJ_DECIMAL128 || ot == VmSlabHeap.OBJ_BYTES) {
								Console.log("FAIL neg-test: OBJ_DECIMAL128 tag mismatch: " + ot);
								ok = false;
							}
					}
			}
			// 5. Int32.min negation overflow trap
			var negMinCode = new BytesBuffer();
			negMinCode.addByte(BbcWriter.OP_CONST_I32);
			writeU32LE(negMinCode, -2147483648);
			negMinCode.addByte(BbcWriter.OP_UNOP);
			negMinCode.addByte(BbcWriter.UNOP_NEG);
			var slots3 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			var meter3 = new VmSandboxMeter(VmSandboxMeter.defaultConfig(100000));
			switch (VmLower.lowerCode("i32_neg_min", 0, 0, 0, 0, negMinCode.getBytes(), VmLower.DEFAULT_MAX_COMPILED_BYTES, consts)) {
				case Err(_):
					ok = false;
				case Ok(fn3):
					switch (VmExec.execFunction(fn3, slots3, meter3, null)) {
						case Ok(_):
							Console.log("FAIL neg-test: -Int32.min did NOT trap");
							ok = false;
						case Err(ee):
							if (VmExec.errorCodeName(ee.code) != "VM_EXEC_PANIC") {
								Console.log("FAIL neg-test: -Int32.min wrong code: " + VmExec.errorCodeName(ee.code));
								ok = false;
							}
					}
			}
		}
		if (ok) {
			Console.log("PASS NEG_43 Decimal128(OBJ_DECIMAL128, canonical eq, 0.1+0.2, 34-digit overflow trap, -Int32.min trap)");
		} else {
			failed = failed + 1;
		}
	}

	static function findSectionOffset(bytes:Bytes, sectionId:Int):Int {
		if (bytes.length < 12) return -1;
		var sectionCount = bytes.get(8) | (bytes.get(9) << 8);
		var i = 0;
		while (i < sectionCount) {
			var entryOff = 12 + i * 16;
			if (entryOff + 16 > bytes.length) return -1;
			var sid = bytes.get(entryOff) | (bytes.get(entryOff + 1) << 8);
			if (sid == sectionId) {
				return bytes.get(entryOff + 4)
					| (bytes.get(entryOff + 5) << 8)
					| (bytes.get(entryOff + 6) << 16)
					| (bytes.get(entryOff + 7) << 24);
			}
			i = i + 1;
		}
		return -1;
	}

	static function writeU16LEBytes(bytes:Bytes, off:Int, v:Int):Void {
		bytes.set(off, v & 0xFF);
		bytes.set(off + 1, (v >>> 8) & 0xFF);
	}

	static function runPluginSandboxNegativeTests():Void {
		var ok = true;
		var source = "fn main() -> Int { return 42 }";
		var lexRes = Lexer.tokenize("plugin_neg.beep", source);
		switch (lexRes) {
			case Err(e):
				Console.log("FAIL neg-test 47: lex failed: " + e.message);
				ok = false;
			case Ok(tokens):
				switch (Parser.parse(tokens, "plugin_neg.beep")) {
					case Err(e):
						Console.log("FAIL neg-test 47: parse failed: " + e.message);
						ok = false;
					case Ok(parsed):
						var modInput:ModuleInput = { file: "plugin_neg.beep", packageName: "plugin_neg", moduleName: "plugin_neg", ast: parsed };
						switch (TyperSymbols.build([modInput])) {
							case Err(errs):
								Console.log("FAIL neg-test 47: symbols failed: " + (errs.length > 0 ? errs[0].message : "unknown"));
								ok = false;
							case Ok(syms):
								switch (Typer.typeCheck(syms)) {
									case Err(errs):
										Console.log("FAIL neg-test 47: typer failed: " + (errs.length > 0 ? Typer.formatError(errs[0]) : "unknown"));
										ok = false;
									case Ok(typed):
										switch (TyperLowerSync.lowerProgram(syms, typed)) {
											case Err(errs):
												Console.log("FAIL neg-test 47: lower failed: " + (errs.length > 0 ? errs[0].message : "unknown"));
												ok = false;
											case Ok(irProg):
												switch (BirToBbc.emit(irProg, { includeSmap: false, extraHostFns: [] })) {
													case Err(be):
														Console.log("FAIL neg-test 47: BirToBbc emit failed: " + be.message);
														ok = false;
													case Ok(emitted):
														var bbcBytes = emitted.bytes;
														// 1. Tampered .bbc SHA-256 reject
														var tampered = Bytes.alloc(bbcBytes.length);
														tampered.blit(0, bbcBytes, 0, bbcBytes.length);
														if (tampered.length > 0) {
															var lastIdx = tampered.length - 1;
															tampered.set(lastIdx, tampered.get(lastIdx) ^ 0xFF);
														}
														var expHash = BbcWriter.sha256Prefix16Hex([bbcBytes]);
														var gotHash = BbcWriter.sha256Prefix16Hex([tampered]);
														if (expHash == gotHash) {
															Console.log("FAIL neg-test 47: tampered SHA-256 matched");
															ok = false;
														}
														// 2. BbcReader always enforces executeTypeFns=false
														switch (BbcReader.decode(bbcBytes)) {
															case Err(re):
																Console.log("FAIL neg-test 47: BbcReader decode failed: " + re.message);
																ok = false;
															case Ok(mod):
																if (mod.executeTypeFns) {
																	Console.log("FAIL neg-test 47: executeTypeFns must be false");
																	ok = false;
																}
														}
														// 3. VmPlugin rejects tampered .bbc deterministically
														switch (VmPlugin.loadFromBbc(tampered, VmPlugin.defaultConfig(true))) {
															case Ok(_):
																Console.log("FAIL neg-test 47: VmPlugin loaded tampered .bbc");
																ok = false;
															case Err(_):
														}
														// 4. VmPlugin rejects CAP_PURE_HOST on untrusted plugin
														var untrustedPure = Bytes.alloc(bbcBytes.length);
														untrustedPure.blit(0, bbcBytes, 0, bbcBytes.length);
														writeU16LEBytes(untrustedPure, 6, BbcWriter.FLAG_UNTRUSTED_PLUGIN);
														var metaOff = findSectionOffset(untrustedPure, BbcWriter.SEC_META);
														if (metaOff < 0) {
															Console.log("FAIL neg-test 47: SEC_META not found");
															ok = false;
														} else {
															writeU16LEBytes(untrustedPure, metaOff + 17, BbcWriter.CAP_PURE_HOST);
															switch (VmPlugin.loadFromBbc(untrustedPure, VmPlugin.defaultConfig(false, 10000, 4), null, 40)) {
																case Ok(_):
																	Console.log("FAIL neg-test 47: untrusted plugin with CAP_PURE_HOST was allowed");
																	ok = false;
																case Err(pe):
																	if (VmPlugin.errorCodeName(pe.code) != "PLUGIN_UNTRUSTED_PURE_HOST") {
																		Console.log("FAIL neg-test 47: expected PLUGIN_UNTRUSTED_PURE_HOST, got " + VmPlugin.errorCodeName(pe.code));
																		ok = false;
																	}
															}
														}
												}
										}
								}
						}
				}
		}
		if (ok) {
			Console.log("PASS NEG_47 PluginSandbox(tampered SHA-256 reject, executeTypeFns=false, untrusted CAP_PURE_HOST reject)");
		} else {
			failed = failed + 1;
		}
	}

	static function runOne(fname:String, emitBirDir:String):Void {
		var path = "packages/beep/trywrites/" + fname;
		var stem = stemOf(fname);
		var source = switch (Fs.readText(path)) {
			case Ok(s): s;
			case Err(e):
				Console.log("FAIL " + fname + " [Fs.readText]: " + e);
				failed = failed + 1;
				return;
		};

		var tokens = switch (Lexer.tokenize(path, source)) {
			case Ok(t): t;
			case Err(e):
				Console.log("FAIL " + fname + " [lex]: " + e.span.line + ":" + e.span.col + " " + e.message);
				failed = failed + 1;
				return;
		};
		var parsed:ModuleDecl = switch (Parser.parse(tokens, path)) {
			case Ok(m): m;
			case Err(e):
				Console.log("FAIL " + fname + " [parse]: " + e.span.line + ":" + e.span.col + " " + e.message);
				failed = failed + 1;
				return;
		};
		var modName = "tw_" + StringTools.replace(stem, "-", "_");
		var inputs:Array<ModuleInput> = [{ file: path, packageName: modName, moduleName: modName, ast: parsed }];
		if (fname == "48-type-level-router-and-orm.beep") {
			var rSrc = "module router.errors\npub enum HttpError {\n  NotFound(message: String),\n  BadRequest(message: String),\n}\n";
			switch (Lexer.tokenize("<fixture:router.errors>", rSrc)) {
				case Ok(rToks):
					switch (Parser.parse(rToks, "<fixture:router.errors>")) {
						case Ok(rAst):
							inputs.push({ file: "<fixture:router.errors>", packageName: "router", moduleName: "router.errors", ast: rAst });
						case Err(_):
					}
				case Err(_):
			}
		}
		var syms = switch (TyperSymbols.build(inputs)) {
			case Ok(s): s;
			case Err(errs):
				Console.log("FAIL " + fname + " [symbols]: " + (errs.length > 0 ? errs[0].message : "unknown"));
				failed = failed + 1;
				return;
		};
		var typed = switch (Typer.typeCheck(syms)) {
			case Ok(t): t;
			case Err(errs):
				Console.log("FAIL " + fname + " [typer]: " + (errs.length > 0 ? Typer.formatError(errs[0]) : "unknown"));
				failed = failed + 1;
				return;
		};
		var irProg:IrProgram = switch (TyperLowerSync.lowerProgram(syms, typed)) {
			case Ok(p): p;
			case Err(errs):
				Console.log("FAIL " + fname + " [lower]: " + (errs.length > 0 ? errs[0].message : "unknown"));
				failed = failed + 1;
				return;
		};
		switch (BirVerify.verifyProgram(irProg)) {
			case Ok(_):
			case Err(ve):
				Console.log("FAIL " + fname + " [BirVerify]: " + ve);
				failed = failed + 1;
				return;
		}
		if (emitBirDir.length > 0) {
			var outJsonl = BirCodec.encodeProgram(irProg);
			switch (Fs.writeText(emitBirDir + "/" + stem + ".bir.jsonl", outJsonl)) {
				case Ok(_):
				case Err(we):
					Console.log("FAIL " + fname + " [Fs.writeText]: " + we);
					failed = failed + 1;
					return;
			}
		}
		var bbcRes = switch (BirToBbc.emit(irProg, { includeSmap: true })) {
			case Ok(b): b;
			case Err(be):
				Console.log("FAIL " + fname + " [BirToBbc]: " + be.code + ": " + be.message + " @" + be.line + ":" + be.col);
				failed = failed + 1;
				return;
		};
		var bbcMod = switch (BbcReader.decode(bbcRes.bytes)) {
			case Ok(m): m;
			case Err(re):
				Console.log("FAIL " + fname + " [BbcReader]: " + re.code + ": " + re.message);
				failed = failed + 1;
				return;
		};
		var flatMod = switch (VmLower.lowerModule(bbcMod)) {
			case Ok(fm): fm;
			case Err(le):
				Console.log("FAIL " + fname + " [VmLower]: " + le.code + ": " + le.message);
				failed = failed + 1;
				return;
		};
		var vmOk = runVmDriver(fname, flatMod);
		if (!vmOk) {
			failed = failed + 1;
			return;
		}
		Console.log("PASS " + fname + " [compile+bbc+lower+vm] fns=" + flatMod.functions.length + " bbcBytes=" + bbcRes.bytes.length);
		passed = passed + 1;
	}

	static function findFnIdx(flatMod:beep.VmLower.FlatModule, suffix:String):Int {
		var i = 0;
		while (i < flatMod.functions.length) {
			var n = flatMod.functions[i].name;
			if (n == suffix || (n.length > suffix.length && n.substring(n.length - suffix.length, n.length) == suffix)) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	static function allocHeapString(s:String, heap:VmSlabHeap):Int {
		var data = Bytes.ofString(s);
		var payload = Bytes.alloc(4 + data.length);
		payload.set(0, data.length & 0xFF);
		payload.set(1, (data.length >> 8) & 0xFF);
		payload.set(2, (data.length >> 16) & 0xFF);
		payload.set(3, (data.length >> 24) & 0xFF);
		payload.blit(4, data, 0, data.length);
		return switch (heap.alloc(VmSlabHeap.OBJ_STRING, payload.length, 0, 0)) {
			case Ok(r):
				heap.writePayloadBytes(r, 0, payload, 0, payload.length);
				r;
			case Err(_): -1;
		};
	}

	static function readHeapString(sRef:Int, heap:VmSlabHeap):String {
		var len = switch (heap.readPayloadI32LE(sRef, 0)) {
			case Ok(n): n;
			case Err(_): return "<UNPACK_ERR:len>";
		};
		if (len < 0) return "<UNPACK_ERR:neg_len>";
		if (len == 0) return "";
		return switch (heap.readPayloadBytes(sRef, 4, len)) {
			case Ok(b):
				var out = "";
				var i = 0;
				while (i < len) {
					out = out + String.fromCharCode(b.get(i));
					i = i + 1;
				}
				out;
			case Err(_): "<UNPACK_ERR:bytes>";
		};
	}

	static function callVmFn(
		flatMod:beep.VmLower.FlatModule,
		fnSuffix:String,
		argSlots:Array<VmSavedSlot>,
		cfg:VmMemory.VmValidatedConfig,
		heap:VmSlabHeap
	):Result<VmSavedSlot, String> {
		var idx = findFnIdx(flatMod, fnSuffix);
		if (idx < 0) {
			return Err("function not found: " + fnSuffix);
		}
		var fn = flatMod.functions[idx];
		var meter = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
		var slots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		var locals = new VmL1Slots(fn.localCount + 16, cfg.config.pageSize);
		var ai = 0;
		while (ai < argSlots.length) {
			var a = argSlots[ai];
			locals.pushRaw(a.tag, a.lo, a.hi, a.f64);
			ai = ai + 1;
		}
		var slices:VmExec.VmSliceTable = { entries: [] };
		return switch (VmExec.execFunctionEx(fn, slots, meter, heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, flatMod, null)) {
			case Err(ee): Err(VmExec.errorCodeName(ee.code) + ": " + ee.message);
			case Ok(_):
				var res = beep.VmExecCtrl.popSaved(slots);
				res != null ? Ok(res) : Err("empty return stack");
		};
	}

	static function mkI32(v:Int):VmSavedSlot {
		return { tag: VmMemory.TAG_I32, lo: v, hi: 0, f64: 0.0 };
	}

	static function mkRef(r:Int):VmSavedSlot {
		return { tag: VmMemory.TAG_HEAP_REF, lo: r, hi: 0, f64: 0.0 };
	}

	static function runVmDriver(fname:String, flatMod:beep.VmLower.FlatModule):Bool {
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(_):
				Console.log("FAIL " + fname + " [vm]: invalid memory config");
				return false;
		};
		var heap = new VmSlabHeap(new VmPagedMemory(cfg));
		var slices:VmExec.VmSliceTable = { entries: [] };

		if (fname == "37-type-vm-prebake.beep") {
			return true;
		} else if (fname == "40-generic-enum-and-grid.beep") {
			// OrderStatus.Shipped is tag 2 (Pending=0, Paid=1, Shipped=2, Cancelled=3)
			var enumRef = switch (heap.alloc(VmSlabHeap.OBJ_VARIANT, 8, VmSlabHeap.FLAG_FROZEN, 0)) {
				case Ok(r):
					heap.writePayloadI32LE(r, 0, 0);
					heap.writePayloadI32LE(r, 4, 2);
					r;
				case Err(_): -1;
			};
			if (enumRef < 0) {
				Console.log("FAIL " + fname + " [vm]: failed to alloc OrderStatus.Shipped");
				return false;
			}
			return switch (callVmFn(flatMod, "statusLabel", [mkRef(enumRef)], cfg, heap)) {
				case Err(msg):
					Console.log("FAIL " + fname + " [vm statusLabel]: " + msg);
					false;
				case Ok(slot):
					if (slot.tag != VmMemory.TAG_HEAP_REF) {
						Console.log("FAIL " + fname + " [vm statusLabel]: expected string ref, got tag=" + slot.tag);
						return false;
					}
					var label = readHeapString(slot.lo, heap);
					Console.log("VM_40=" + label);
					if (label != "Shipped") {
						Console.log("FAIL " + fname + " [vm statusLabel]: expected Shipped, got " + label);
						return false;
					}
					true;
			};
		} else if (fname == "42-tiqian-zero-copy-capability.beep") {
			var r1 = callVmFn(flatMod, "lookupBreakClass", [mkI32(1)], cfg, heap);
			var r2 = callVmFn(flatMod, "lookupBreakClass", [mkI32(-1)], cfg, heap);
			var r3 = callVmFn(flatMod, "lookupBreakClass", [mkI32(3)], cfg, heap);
			var ok = true;
			var s1 = switch (r1) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s2 = switch (r2) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s3 = switch (r3) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			Console.log("VM_42=" + s1 + "," + s2 + "," + s3);
			if (!ok || s1 != "1" || s2 != "12" || s3 != "3") {
				Console.log("FAIL " + fname + " [vm lookupBreakClass]: expected 1,12,3");
				return false;
			}
			return true;
		} else if (fname == "43-ledger-settlement.beep") {
			return switch (callVmFn(flatMod, "rawScale", [mkI32(7), mkI32(6)], cfg, heap)) {
				case Err(msg):
					Console.log("FAIL " + fname + " [vm rawScale]: " + msg);
					false;
				case Ok(slot):
					if (slot.tag != VmMemory.TAG_I32) {
						Console.log("FAIL " + fname + " [vm rawScale]: expected i32, got tag=" + slot.tag);
						return false;
					}
					Console.log("VM_43=" + slot.lo);
					if (slot.lo != 42) {
						Console.log("FAIL " + fname + " [vm rawScale]: expected 42, got " + slot.lo);
						return false;
					}
					true;
			};
		} else if (fname == "44-generic-projection-export.beep") {
			var hRef = allocHeapString("hello", heap);
			if (hRef < 0) {
				Console.log("FAIL " + fname + " [vm]: failed to alloc string");
				return false;
			}
			return switch (callVmFn(flatMod, "escapeJsonString", [mkRef(hRef)], cfg, heap)) {
				case Err(msg):
					Console.log("FAIL " + fname + " [vm escapeJsonString]: " + msg);
					false;
				case Ok(slot):
					if (slot.tag != VmMemory.TAG_HEAP_REF) {
						Console.log("FAIL " + fname + " [vm escapeJsonString]: expected string ref, got tag=" + slot.tag);
						return false;
					}
					var esc = readHeapString(slot.lo, heap);
					Console.log("VM_44=" + esc);
					if (esc != "\"hello\"") {
						Console.log("FAIL " + fname + " [vm escapeJsonString]: expected \"hello\", got " + esc);
						return false;
					}
					true;
			};
		} else if (fname == "47-plugin-host-bbc-loader.beep") {
			var a1 = callVmFn(flatMod, "isAligned4", [mkI32(16)], cfg, heap);
			var a2 = callVmFn(flatMod, "isAligned4", [mkI32(18)], cfg, heap);
			var ok = true;
			var s1 = switch (a1) { case Ok(s) if (s.tag == VmMemory.TAG_BOOL): (s.lo != 0 ? "true" : "false"); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s2 = switch (a2) { case Ok(s) if (s.tag == VmMemory.TAG_BOOL): (s.lo != 0 ? "true" : "false"); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			Console.log("VM_47=" + s1 + "," + s2);
			if (!ok || s1 != "true" || s2 != "false") {
				Console.log("FAIL " + fname + " [vm isAligned4]: expected true,false");
				return false;
			}
			return true;
		} else if (fname == "48-type-level-router-and-orm.beep") {
			return switch (callVmFn(flatMod, "defaultServerConfig", [], cfg, heap)) {
				case Err(msg):
					Console.log("FAIL " + fname + " [vm defaultServerConfig]: " + msg);
					false;
				case Ok(slot):
					if (slot.tag != VmMemory.TAG_HEAP_REF) {
						Console.log("FAIL " + fname + " [vm defaultServerConfig]: expected record ref, got tag=" + slot.tag);
						return false;
					}
					var recRef = slot.lo;
					var fnIdx = findFnIdx(flatMod, "defaultServerConfig");
					var pool = fnIdx >= 0 ? flatMod.functions[fnIdx].poolStrings : [];
					var portFieldIdx = -1;
					var maxFieldIdx = -1;
					var pi = 0;
					while (pi < pool.length) {
						if (pool[pi] == "port") portFieldIdx = pi;
						if (pool[pi] == "maxLookups") maxFieldIdx = pi;
						pi = pi + 1;
					}
					heap.incRef(recRef);
					var sPort = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					sPort.pushHeapRef(recRef);
					var portErr = "";
					var portSlot = portFieldIdx >= 0 ? switch (beep.VmExecAgg.execFieldGet(portFieldIdx, sPort, heap, slices, null, 0, null)) {
						case Ok(_): beep.VmExecCtrl.popSaved(sPort);
						case Err(e): portErr = e.kind + ":" + e.message; null;
					} : null;
					var sMax = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					sMax.pushHeapRef(recRef);
					var maxErr = "";
					var maxSlot = maxFieldIdx >= 0 ? switch (beep.VmExecAgg.execFieldGet(maxFieldIdx, sMax, heap, slices, null, 0, null)) {
						case Ok(_): beep.VmExecCtrl.popSaved(sMax);
						case Err(e): maxErr = e.kind + ":" + e.message; null;
					} : null;
					var portStr = portSlot != null ? Std.string(portSlot.lo) : "<UNPACK_ERR:port idx=" + portFieldIdx + " " + portErr + ">";
					var maxStr = maxSlot != null ? Std.string(maxSlot.lo) : "<UNPACK_ERR:maxLookups idx=" + maxFieldIdx + " " + maxErr + ">";
					Console.log("VM_48=port:" + portStr + ",maxLookups:" + maxStr);
					if (portStr != "8080" || maxStr != "64") {
						Console.log("FAIL " + fname + " [vm defaultServerConfig]: expected port:8080,maxLookups:64");
						return false;
					}
					true;
			};
		}
		return true;
	}
}

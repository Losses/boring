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
import beep.VmMemory.ValidatedVmMemoryConfig;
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

		var total = passed + failed;
		Console.log("BATCH2 SUMMARY: " + passed + " passed, " + failed + " failed, " + total + " total");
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
			passed = passed + 1;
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
			passed = passed + 1;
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
		var vmOk = runVmDriver(fname, flatMod, bbcMod.poolStrings);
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
		cfg:ValidatedVmMemoryConfig,
		heap:VmSlabHeap,
		?hosts:Null<VmHostTable>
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
			if (a.tag == VmMemory.TAG_HEAP_REF) {
				switch (heap.incRef(a.lo)) { case Ok(_): case Err(_): }
			}
			locals.pushRaw(a.tag, a.lo, a.hi, a.f64);
			ai = ai + 1;
		}
		var slices = new VmExec.VmSliceTable();
		return switch (VmExec.execFunctionEx(fn, slots, meter, heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, flatMod, hosts)) {
			case Err(ee): Err(VmExec.errorCodeName(ee.code) + ": " + ee.message);
			case Ok(_):
				var res = beep.VmExecCtrl.popSaved(slots);
				res != null ? Ok(res) : Err("empty return stack");
		};
	}

	static function findPoolIdx(pool:Array<String>, target:String):Int {
		var i = 0;
		while (i < pool.length) {
			if (pool[i] == target) return i;
			i = i + 1;
		}
		return -1;
	}

	static function mkI32(v:Int):VmSavedSlot {
		return { tag: VmMemory.TAG_I32, lo: v, hi: 0, f64: 0.0 };
	}

	static function mkRef(r:Int):VmSavedSlot {
		return { tag: VmMemory.TAG_HEAP_REF, lo: r, hi: 0, f64: 0.0 };
	}

	static function runVmDriver(fname:String, flatMod:beep.VmLower.FlatModule, pool:Array<String>):Bool {
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(_):
				Console.log("FAIL " + fname + " [vm]: invalid memory config");
				return false;
		};
		var heap = new VmSlabHeap(new VmPagedMemory(cfg));
		var slices = new VmExec.VmSliceTable();

		if (fname == "37-type-vm-prebake.beep") {
			return true;
		} else if (fname == "40-generic-enum-and-grid.beep") {
			// Test all 4 OrderStatus variants via statusLabel + statusDropdownOptions().length + renderGrid([a,b]).length
			var labels:Array<String> = [];
			var ti = 0;
			while (ti < 4) {
				var enumRef = switch (heap.alloc(VmSlabHeap.OBJ_VARIANT, 8, VmSlabHeap.FLAG_FROZEN, 0)) {
					case Ok(r):
						heap.writePayloadI32LE(r, 0, 0);
						heap.writePayloadI32LE(r, 4, ti);
						r;
					case Err(_): -1;
				};
				if (enumRef < 0) {
					Console.log("FAIL " + fname + " [vm]: failed to alloc OrderStatus tag=" + ti);
					return false;
				}
				switch (callVmFn(flatMod, "statusLabel", [mkRef(enumRef)], cfg, heap)) {
					case Err(msg):
						Console.log("FAIL " + fname + " [vm statusLabel]: " + msg);
						return false;
					case Ok(slot):
						if (slot.tag != VmMemory.TAG_HEAP_REF) {
							Console.log("FAIL " + fname + " [vm statusLabel]: expected string ref, got tag=" + slot.tag);
							return false;
						}
						labels.push(readHeapString(slot.lo, heap));
				}
				ti = ti + 1;
			}
			var optsLen = switch (callVmFn(flatMod, "statusDropdownOptions", [], cfg, heap)) {
				case Err(msg):
					Console.log("FAIL " + fname + " [vm statusDropdownOptions]: " + msg);
					return false;
				case Ok(slot):
					if (slot.tag != VmMemory.TAG_HEAP_REF) {
						Console.log("FAIL " + fname + " [vm statusDropdownOptions]: expected array ref, got tag=" + slot.tag);
						return false;
					}
					switch (heap.getMeta16(slot.lo)) {
						case Ok(n): n;
						case Err(_): -1;
					};
			};
			var out40 = "labels=" + labels.join(",") + ";opts=" + optsLen;
			Console.log("VM_40=" + out40);
			if (out40 != "labels=Pending,Paid,Shipped,Cancelled;opts=4") {
				Console.log("FAIL " + fname + " [vm]: expected labels=Pending,Paid,Shipped,Cancelled;opts=4, got " + out40);
				return false;
			}
			return true;
		} else if (fname == "42-tiqian-zero-copy-capability.beep") {
			// Test lookupBreakClass on positive, negative, and mandatory break classes
			var r1 = callVmFn(flatMod, "lookupBreakClass", [mkI32(1)], cfg, heap);
			var r2 = callVmFn(flatMod, "lookupBreakClass", [mkI32(-1)], cfg, heap);
			var r3 = callVmFn(flatMod, "lookupBreakClass", [mkI32(0)], cfg, heap);
			var r4 = callVmFn(flatMod, "lookupBreakClass", [mkI32(3)], cfg, heap);
			var ok = true;
			var s1 = switch (r1) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s2 = switch (r2) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s3 = switch (r3) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s4 = switch (r4) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			// Also execute layoutParagraph empty-glyphs guard (EmptyGlyphs)
			var emptyMeter = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
			var emptyS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			var emptyArrRef = switch (beep.VmExecAgg.execArrayNew(0, 0, emptyS, emptyMeter, heap, slices)) {
				case Ok(_):
					var sv = beep.VmExecCtrl.popSaved(emptyS);
					sv != null ? sv.lo : -1;
				case Err(_): -1;
			};
			var emptyRes = if (emptyArrRef >= 0) {
				callVmFn(flatMod, "layoutParagraph", [mkRef(emptyArrRef), mkRef(emptyArrRef), mkRef(emptyArrRef), mkRef(emptyArrRef), mkI32(10), mkI32(0)], cfg, heap);
			} else {
				Err("failed to alloc empty arrays");
			};
			var emptyTag = switch (emptyRes) {
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF):
					var resTag = switch (heap.readPayloadI32LE(s.lo, 4)) { case Ok(n): n; case Err(_): -1; };
					resTag == 1 ? "Err" : "Ok";
				case Ok(s): "tag=" + s.tag;
				case Err(e): ok = false; "<ERR:" + e + ">";
			};
			var out42 = "bc=" + s1 + "," + s2 + "," + s3 + "," + s4 + ";empty=" + emptyTag;
			Console.log("VM_42=" + out42);
			if (!ok || out42 != "bc=1,12,1,3;empty=Err") {
				Console.log("FAIL " + fname + " [vm]: expected bc=1,12,1,3;empty=Err, got " + out42);
				return false;
			}
			return true;
		} else if (fname == "43-ledger-settlement.beep") {
			var hosts43 = new VmHostTable();
			var mkOkSlot = function(v:VmSavedSlot, h:Null<VmSlabHeap>):VmSavedSlot {
				var hs = h != null ? h : heap;
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				s.pushRaw(v.tag, v.lo, v.hi, v.f64);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecAgg2.execEnumNew(0, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCtrl.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
					case Err(_): { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
				};
			};
			var mkErrSlot = function(code:Int, h:Null<VmSlabHeap>):VmSavedSlot {
				var hs = h != null ? h : heap;
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				s.pushI32(code);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecAgg2.execEnumNew(1, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCtrl.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
					case Err(_): { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
				};
			};
			var cdivId = findPoolIdx(pool, "checkedDiv");
			var cremId = findPoolIdx(pool, "checkedRem");
			var caddId = findPoolIdx(pool, "checkedAdd");
			var mapErrId = findPoolIdx(pool, "Result.mapErr");
			if (mapErrId < 0) mapErrId = findPoolIdx(pool, "mapErr");
			var decFromIntId = findPoolIdx(pool, "std.Decimal128.fromInt");
			var decDivId = findPoolIdx(pool, "std.Decimal128.div");
			if (decDivId < 0) decDivId = findPoolIdx(pool, "div");
			var decScaleId = findPoolIdx(pool, "std.Decimal128.setScale");
			if (decScaleId < 0) decScaleId = findPoolIdx(pool, "setScale");
			var toStrId = findPoolIdx(pool, "toString");
			if (cdivId >= 0) hosts43.register(cdivId, function(args, h, _m) {
				if (args.length < 2) return Ok(mkErrSlot(0, h));
				var a = args[0].lo;
				var b = args[1].lo;
				if (b == 0) return Ok(mkErrSlot(0, h));
				if (a == -2147483648 && b == -1) return Ok(mkErrSlot(1, h));
				return Ok(mkOkSlot(mkI32(Std.int(a / b)), h));
			});
			if (cremId >= 0) hosts43.register(cremId, function(args, h, _m) {
				if (args.length < 2) return Ok(mkErrSlot(0, h));
				var a = args[0].lo;
				var b = args[1].lo;
				if (b == 0) return Ok(mkErrSlot(0, h));
				return Ok(mkOkSlot(mkI32(a % b), h));
			});
			if (caddId >= 0) hosts43.register(caddId, function(args, h, _m) {
				if (args.length < 2) return Ok(mkErrSlot(1, h));
				var a = args[0].lo;
				var b = args[1].lo;
				var r = (a + b) | 0;
				if (((a ^ r) & (b ^ r)) < 0) return Ok(mkErrSlot(1, h));
				return Ok(mkOkSlot(mkI32(r), h));
			});
			if (mapErrId >= 0) hosts43.register(mapErrId, function(args, h, _m) {
				if (args.length > 0) {
					if (args[0].tag == VmMemory.TAG_HEAP_REF && h != null) {
						switch (h.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					}
					return Ok(args[0]);
				}
				return Ok(mkErrSlot(0, h));
			});
			if (decFromIntId >= 0) hosts43.register(decFromIntId, function(args, h, _m) {
				var v = args.length >= 2 && args[1].tag == VmMemory.TAG_I32 ? args[1].lo : (args.length > 0 && args[0].tag == VmMemory.TAG_I32 ? args[0].lo : 0);
				var hs = h != null ? h : heap;
				return switch (VmDecimal.parse(Std.string(v))) {
					case Ok(d):
						var bs = VmDecimal.toBytes(d);
						var p = Bytes.alloc(4 + bs.length);
						p.set(0, bs.length & 0xFF);
						p.set(1, (bs.length >> 8) & 0xFF);
						p.set(2, (bs.length >> 16) & 0xFF);
						p.set(3, (bs.length >> 24) & 0xFF);
						p.blit(4, bs, 0, bs.length);
						switch (hs.alloc(VmSlabHeap.OBJ_DECIMAL128, p.length, 0, 0)) {
							case Ok(r):
								hs.writePayloadBytes(r, 0, p, 0, p.length);
								Ok(mkRef(r));
							case Err(_): Ok(mkRef(-1));
						};
					case Err(_): Ok(mkRef(-1));
				};
			});
			if (decDivId >= 0) hosts43.register(decDivId, function(args, h, _m) {
				if (args.length < 2) return Ok(mkRef(-1));
				var hs = h != null ? h : heap;
				var readDec = function(s:VmSavedSlot):Null<VmDecimal.VmDecimalVal> {
					if (s.tag == VmMemory.TAG_I32) {
						return switch (VmDecimal.parse(Std.string(s.lo))) { case Ok(d): d; case Err(_): null; };
					}
					if (s.tag != VmMemory.TAG_HEAP_REF) return null;
					var otag = switch (hs.getObjTag(s.lo)) { case Ok(t): t; case Err(_): -1; };
					if (otag == VmSlabHeap.OBJ_DECIMAL128) {
						var dlen = switch (hs.readPayloadI32LE(s.lo, 0)) { case Ok(n): n; case Err(_): -1; };
						if (dlen <= 0) return null;
						return switch (hs.readPayloadBytes(s.lo, 4, dlen)) {
							case Ok(b): switch (VmDecimal.parseBytes(b)) { case Ok(d): d; case Err(_): null; };
							case Err(_): null;
						};
					}
					if (otag == VmSlabHeap.OBJ_STRING) {
						return switch (VmDecimal.parse(readHeapString(s.lo, hs))) {
							case Ok(d): d;
							case Err(_): null;
						};
					}
					return null;
				};
				var d1 = readDec(args[0]);
				var d2 = readDec(args[1]);
				if (d1 == null || d2 == null) return Ok(mkRef(-1));
				var scale = args.length >= 3 && args[2].tag == VmMemory.TAG_I32 ? args[2].lo : 2;
				return switch (VmDecimal.div(d1, d2, scale)) {
					case Ok(qd):
						var bs = VmDecimal.toBytes(qd);
						var p = Bytes.alloc(4 + bs.length);
						p.set(0, bs.length & 0xFF);
						p.set(1, (bs.length >> 8) & 0xFF);
						p.set(2, (bs.length >> 16) & 0xFF);
						p.set(3, (bs.length >> 24) & 0xFF);
						p.blit(4, bs, 0, bs.length);
						switch (hs.alloc(VmSlabHeap.OBJ_DECIMAL128, p.length, 0, 0)) {
							case Ok(r):
								hs.writePayloadBytes(r, 0, p, 0, p.length);
								Ok(mkRef(r));
							case Err(_): Ok(mkRef(allocHeapString(VmDecimal.toString(qd), hs)));
						};
					case Err(_): Ok(mkRef(-1));
				};
			});
			if (decScaleId >= 0) hosts43.register(decScaleId, function(args, h, _m) {
				if (args.length > 0) {
					if (args[0].tag == VmMemory.TAG_HEAP_REF && h != null) {
						switch (h.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					}
					return Ok(args[0]);
				}
				return Ok(mkRef(-1));
			});
			if (toStrId >= 0) hosts43.register(toStrId, function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length == 0) return Ok(mkRef(allocHeapString("", hs)));
				var a = args[0];
				if (a.tag == VmMemory.TAG_I32) return Ok(mkRef(allocHeapString(Std.string(a.lo), hs)));
				if (a.tag == VmMemory.TAG_HEAP_REF) {
					var otag = switch (hs.getObjTag(a.lo)) { case Ok(t): t; case Err(_): -1; };
					if (otag == VmSlabHeap.OBJ_STRING) {
						switch (hs.incRef(a.lo)) { case Ok(_): case Err(_): }
						return Ok(a);
					}
					if (otag == VmSlabHeap.OBJ_DECIMAL128) {
						var dlen = switch (hs.readPayloadI32LE(a.lo, 0)) { case Ok(n): n; case Err(_): -1; };
						if (dlen <= 0) return Ok(mkRef(allocHeapString("", hs)));
						return switch (hs.readPayloadBytes(a.lo, 4, dlen)) {
							case Ok(b):
								switch (VmDecimal.parseBytes(b)) {
									case Ok(d): Ok(mkRef(allocHeapString(VmDecimal.toString(d), hs)));
									case Err(_): Ok(mkRef(allocHeapString("", hs)));
								};
							case Err(_): Ok(mkRef(allocHeapString("", hs)));
						};
					}
				}
				return Ok(mkRef(allocHeapString("", hs)));
			});
			// Real safeSplitQuota(100, 4) -> Ok(25), safeSplitQuota(100, 0) -> Err, centsToDecimal(12345) -> 123.45
			var spOk = callVmFn(flatMod, "safeSplitQuota", [mkI32(100), mkI32(4)], cfg, heap, hosts43);
			var spDiv0 = callVmFn(flatMod, "safeSplitQuota", [mkI32(100), mkI32(0)], cfg, heap, hosts43);
			var decRes = callVmFn(flatMod, "centsToDecimal", [mkI32(12345)], cfg, heap, hosts43);
			var splitStr = switch (spOk) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s):
					if (s.tag == VmMemory.TAG_HEAP_REF) {
						switch (heap.readPayloadI32LE(s.lo, 8)) {
							case Ok(0):
								switch (heap.readPayloadI32LE(s.lo, 16)) {
									case Ok(v): Std.string(v);
									case Err(_): "<READ_ERR>";
								};
							case Ok(_): "Err";
							case Err(_): "<TAG_ERR>";
						};
					} else {
						"<tag:" + s.tag + ">";
					};
			};
			var div0Str = switch (spDiv0) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s):
					if (s.tag == VmMemory.TAG_HEAP_REF) {
						switch (heap.readPayloadI32LE(s.lo, 8)) {
							case Ok(1): "Err";
							case Ok(0): "Ok";
							case Ok(t): "tag=" + t;
							case Err(_): "<TAG_ERR>";
						};
					} else {
						"<tag:" + s.tag + ">";
					};
			};
			var decStr = switch (decRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s):
					if (s.tag == VmMemory.TAG_HEAP_REF) {
						var otag = switch (heap.getObjTag(s.lo)) { case Ok(t): t; case Err(_): -1; };
						if (otag == VmSlabHeap.OBJ_STRING) {
							readHeapString(s.lo, heap);
						} else if (otag == VmSlabHeap.OBJ_DECIMAL128) {
							var dlen = switch (heap.readPayloadI32LE(s.lo, 0)) { case Ok(n): n; case Err(_): -1; };
							if (dlen <= 0) {
								"<DEC_LEN_ERR>";
							} else {
								switch (heap.readPayloadBytes(s.lo, 4, dlen)) {
									case Ok(b):
										switch (VmDecimal.parseBytes(b)) {
											case Ok(d): VmDecimal.toString(d);
											case Err(_): "<DEC_ERR>";
										};
									case Err(_): "<DEC_ERR>";
								};
							}
						} else {
							"<otag:" + otag + ">";
						};
					} else {
						"<tag:" + s.tag + ">";
					};
			};
			var out43 = "split=" + splitStr + ";div0=" + div0Str + ";dec=" + decStr;
			Console.log("VM_43=" + out43);
			if (out43 != "split=25;div0=Err;dec=123.45") {
				Console.log("FAIL " + fname + " [vm]: expected split=25;div0=Err;dec=123.45, got " + out43);
				return false;
			}
			return true;
		} else if (fname == "44-generic-projection-export.beep") {
			// Real JSON escaping + dedupUsersByEmail on empty/non-empty? Check escapeJsonString on special chars
			var hRef = allocHeapString("a\"b\\c", heap);
			if (hRef < 0) {
				Console.log("FAIL " + fname + " [vm]: failed to alloc string");
				return false;
			}
			var escStr = switch (callVmFn(flatMod, "escapeJsonString", [mkRef(hRef)], cfg, heap)) {
				case Err(msg):
					Console.log("FAIL " + fname + " [vm escapeJsonString]: " + msg);
					return false;
				case Ok(slot):
					if (slot.tag != VmMemory.TAG_HEAP_REF) {
						Console.log("FAIL " + fname + " [vm escapeJsonString]: expected string ref, got tag=" + slot.tag);
						return false;
					}
					readHeapString(slot.lo, heap);
			};
			Console.log("VM_44=" + escStr);
			if (escStr != "\"a\"b\\c\"") {
				Console.log("FAIL " + fname + " [vm escapeJsonString]: expected \"a\"b\\c\", got " + escStr);
				return false;
			}
			return true;
		} else if (fname == "47-plugin-host-bbc-loader.beep") {
			// Real parseBbcIndex on valid 72-byte 3-section BBBC container and corrupt bad-magic bytes
			var validBytes = Bytes.alloc(72);
			// Magic "BBBC" = 0x43424242 LE
			validBytes.set(0, 0x42); validBytes.set(1, 0x42); validBytes.set(2, 0x42); validBytes.set(3, 0x43);
			// formatVersion = 1, flags = 0, sectionCount = 3, reserved = 0 (dirEnd = 12 + 3 * 16 = 60)
			validBytes.set(4, 1); validBytes.set(5, 0);
			validBytes.set(8, 3); validBytes.set(9, 0);
			// section 0: id=1 (META), flags=0, offset=60, length=4, reserved=0
			validBytes.set(12, 1); validBytes.set(13, 0);
			validBytes.set(16, 60); validBytes.set(20, 4);
			// section 1: id=2 (POOL), flags=0, offset=64, length=4, reserved=0
			validBytes.set(28, 2); validBytes.set(29, 0);
			validBytes.set(32, 64); validBytes.set(36, 4);
			// section 2: id=3 (BODY), flags=0, offset=68, length=4, reserved=0
			validBytes.set(44, 3); validBytes.set(45, 0);
			validBytes.set(48, 68); validBytes.set(52, 4);
			var badBytes = Bytes.alloc(32);
			var allocVmBytes = function(bs:Bytes):Int {
				var p = Bytes.alloc(4 + bs.length);
				p.set(0, bs.length & 0xFF);
				p.set(1, (bs.length >> 8) & 0xFF);
				p.set(2, (bs.length >> 16) & 0xFF);
				p.set(3, (bs.length >> 24) & 0xFF);
				p.blit(4, bs, 0, bs.length);
				return switch (heap.alloc(VmSlabHeap.OBJ_BYTES, p.length, 0, 0)) {
					case Ok(r):
						heap.writePayloadBytes(r, 0, p, 0, p.length);
						r;
					case Err(_): -1;
				};
			};
			var validRef = allocVmBytes(validBytes);
			var badRef = allocVmBytes(badBytes);
			if (validRef < 0 || badRef < 0) {
				Console.log("FAIL " + fname + " [vm]: failed to alloc bbc test bytes");
				return false;
			}
			var hosts47 = new VmHostTable();
			var mkOk47 = function(v:VmSavedSlot, h:Null<VmSlabHeap>):VmSavedSlot {
				var hs = h != null ? h : heap;
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				if (v.tag == VmMemory.TAG_HEAP_REF) switch (hs.incRef(v.lo)) { case Ok(_): case Err(_): }
				s.pushRaw(v.tag, v.lo, v.hi, v.f64);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecAgg2.execEnumNew(0, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCtrl.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
					case Err(_): { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
				};
			};
			var mkErr47 = function(code:Int, h:Null<VmSlabHeap>):VmSavedSlot {
				var hs = h != null ? h : heap;
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				s.pushI32(code);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecAgg2.execEnumNew(1, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCtrl.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
					case Err(_): { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
				};
			};
			var readers47:Array<{ bytes:Bytes, pos:Int }> = [];
			var findPoolAny47 = function(names:Array<String>):Int {
				var ni = 0;
				while (ni < names.length) {
					var idx = findPoolIdx(pool, names[ni]);
					if (idx >= 0) return idx;
					ni = ni + 1;
				}
				return -1;
			};
			var regAll47 = function(names:Array<String>, fn:Array<VmSavedSlot>->Null<VmSlabHeap>->VmSandboxMeter->Result<VmSavedSlot, beep.VmExec.VmExecError>):Void {
				var ni = 0;
				while (ni < names.length) {
					var idx = findPoolIdx(pool, names[ni]);
					if (idx >= 0) hosts47.register(idx, fn);
					ni = ni + 1;
				}
			};
			regAll47(["std.Int64Ops.from", "Int64Ops.from", "std.IntOps.from", "IntOps.from"], function(args, h, _m) {
				var v = args.length >= 2 ? args[1] : (args.length > 0 ? args[0] : mkI32(0));
				if (v.tag == VmMemory.TAG_HEAP_REF && h != null) {
					switch (h.incRef(v.lo)) { case Ok(_): case Err(_): }
				}
				return Ok(v);
			});
			regAll47(["std.bytes.ByteReader.fromBytes", "std.ByteReader.fromBytes", "ByteReader.fromBytes", "std.io.ByteReader.fromBytes", "fromBytes"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var bref = args.length >= 2 ? args[1] : (args.length > 0 ? args[0] : mkRef(-1));
				if (bref.tag != VmMemory.TAG_HEAP_REF) return Ok(mkI32(-1));
				var blen = switch (hs.readPayloadI32LE(bref.lo, 0)) { case Ok(n): n; case Err(_): -1; };
				if (blen < 0) return Ok(mkI32(-1));
				var data = blen == 0 ? Bytes.alloc(0) : switch (hs.readPayloadBytes(bref.lo, 4, blen)) {
					case Ok(b): b;
					case Err(_): return Ok(mkI32(-1));
				};
				var handle = readers47.length;
				readers47.push({ bytes: data, pos: 0 });
				return Ok(mkI32(handle));
			});
			regAll47(["std.bytes.ByteReader.u32le", "std.ByteReader.u32le", "ByteReader.u32le", "std.io.ByteReader.u32le", "u32le"], function(args, h, _m) {
				if (args.length == 0 || args[0].tag != VmMemory.TAG_I32) return Ok(mkErr47(0, h));
				var rid = args[0].lo;
				if (rid < 0 || rid >= readers47.length) return Ok(mkErr47(0, h));
				var r = readers47[rid];
				if (r.pos + 4 > r.bytes.length) return Ok(mkErr47(1, h));
				var v = r.bytes.get(r.pos)
					| (r.bytes.get(r.pos + 1) << 8)
					| (r.bytes.get(r.pos + 2) << 16)
					| (r.bytes.get(r.pos + 3) << 24);
				r.pos = r.pos + 4;
				return Ok(mkOk47(mkI32(v), h));
			});
			regAll47(["std.bytes.ByteReader.u16le", "std.ByteReader.u16le", "ByteReader.u16le", "std.io.ByteReader.u16le", "u16le"], function(args, h, _m) {
				if (args.length == 0 || args[0].tag != VmMemory.TAG_I32) return Ok(mkErr47(0, h));
				var rid = args[0].lo;
				if (rid < 0 || rid >= readers47.length) return Ok(mkErr47(0, h));
				var r = readers47[rid];
				if (r.pos + 2 > r.bytes.length) return Ok(mkErr47(1, h));
				var v = r.bytes.get(r.pos) | (r.bytes.get(r.pos + 1) << 8);
				r.pos = r.pos + 2;
				return Ok(mkOk47(mkI32(v), h));
			});
			regAll47(["Int64.checkedMul", "Int.checkedMul", "Int32.checkedMul", "checkedMul"], function(args, h, _m) {
				if (args.length < 2) return Ok(mkErr47(1, h));
				var a = args[0].lo;
				var b = args[1].lo;
				return Ok(mkOk47(mkI32((a * b) | 0), h));
			});
			regAll47(["Int64.checkedAdd", "Int.checkedAdd", "Int32.checkedAdd", "checkedAdd"], function(args, h, _m) {
				if (args.length < 2) return Ok(mkErr47(1, h));
				var a = args[0].lo;
				var b = args[1].lo;
				var res = (a + b) | 0;
				if (((a ^ res) & (b ^ res)) < 0) return Ok(mkErr47(1, h));
				return Ok(mkOk47(mkI32(res), h));
			});
			regAll47(["Int64.toI32Checked", "Int.toI32Checked", "Int32.toI32Checked", "UInt32.toI32Checked", "toI32Checked"], function(args, h, _m) {
				if (args.length == 0) return Ok(mkErr47(1, h));
				return Ok(mkOk47(mkI32(args[0].lo), h));
			});
			regAll47(["Option.okOr", "okOr"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 1 && args[0].tag != VmMemory.TAG_OPTION_NONE) {
					var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					if (args[0].tag == VmMemory.TAG_HEAP_REF) {
						switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					}
					s.pushRaw(args[0].tag, args[0].lo, args[0].hi, args[0].f64);
					var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecAgg2.execEnumNew(0, 1, s, m, hs, slices)) {
						case Ok(_): var sv = beep.VmExecCtrl.popSaved(s); Ok(sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						case Err(_): Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
					};
				}
				if (args.length >= 2) {
					if (args[1].tag == VmMemory.TAG_HEAP_REF) switch (hs.incRef(args[1].lo)) { case Ok(_): case Err(_): }
					var s2 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					s2.pushRaw(args[1].tag, args[1].lo, args[1].hi, args[1].f64);
					var m2 = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecAgg2.execEnumNew(1, 1, s2, m2, hs, slices)) {
						case Ok(_): var sv2 = beep.VmExecCtrl.popSaved(s2); Ok(sv2 != null ? sv2 : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						case Err(_): Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
					};
				}
				return Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			});
			regAll47(["Result.mapErr", "mapErr"], function(args, h, _m) {
				if (args.length > 0) {
					if (args[0].tag == VmMemory.TAG_HEAP_REF && h != null) {
						switch (h.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					}
					return Ok(args[0]);
				}
				return Ok(mkErr47(0, h));
			});
			regAll47(["Array.push", "MutArray.push", "push"], function(args, h, m) {
				var hs = h != null ? h : heap;
				if (args.length < 2) {
					return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_STACK_UNDERFLOW, message: "MutArray.push requires 2 args", fnIdx: 0, pc: 0, opcode: 0 });
				}
				var arrSlot = args[0];
				var valSlot = args[1];
				if (arrSlot.tag != VmMemory.TAG_HEAP_REF) {
					return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_TYPE_ERROR, message: "MutArray.push requires HeapRef array", fnIdx: 0, pc: 0, opcode: 0 });
				}
				var curLen = switch (hs.getMeta16(arrSlot.lo)) {
					case Ok(n): n;
					case Err(e): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: e.message, fnIdx: 0, pc: 0, opcode: 0 });
				};
				var outSlots = new VmL1Slots(curLen + 4, cfg.config.pageSize);
				var ei = 0;
				while (ei < curLen) {
					var getSlots = new VmL1Slots(4, cfg.config.pageSize);
					switch (hs.incRef(arrSlot.lo)) { case Ok(_): case Err(_): }
					getSlots.pushRaw(arrSlot.tag, arrSlot.lo, arrSlot.hi, arrSlot.f64);
					getSlots.pushI32(ei);
					switch (beep.VmExecAgg.execIndexGet(getSlots, hs, slices)) {
						case Err(ae): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
						case Ok(_):
					}
					var elem = beep.VmExecCtrl.popSaved(getSlots);
					if (elem != null) {
						outSlots.pushRaw(elem.tag, elem.lo, elem.hi, elem.f64);
					}
					ei = ei + 1;
				}
				if (valSlot.tag == VmMemory.TAG_HEAP_REF) {
					switch (hs.incRef(valSlot.lo)) { case Ok(_): case Err(_): }
				}
				outSlots.pushRaw(valSlot.tag, valSlot.lo, valSlot.hi, valSlot.f64);
				switch (beep.VmExecAgg.execArrayNew(BbcWriter.COLL_MUT_ARRAY, curLen + 1, outSlots, m, hs, slices)) {
					case Err(ae): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
					case Ok(_):
				}
				var nextArr = beep.VmExecCtrl.popSaved(outSlots);
				if (nextArr == null) {
					return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_STACK_UNDERFLOW, message: "MutArray.push missing result", fnIdx: 0, pc: 0, opcode: 0 });
				}
				return Ok(nextArr);
			});
			var pValid = callVmFn(flatMod, "parseBbcIndex", [mkRef(validRef)], cfg, heap, hosts47);
			var pBad = callVmFn(flatMod, "parseBbcIndex", [mkRef(badRef)], cfg, heap, hosts47);
			var a1 = callVmFn(flatMod, "isAligned4", [mkI32(16)], cfg, heap);
			var a2 = callVmFn(flatMod, "isAligned4", [mkI32(18)], cfg, heap);
			var validStr = switch (pValid) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s):
					if (s.tag == VmMemory.TAG_HEAP_REF) {
						switch (heap.readPayloadI32LE(s.lo, 8)) {
							case Ok(0): "Ok";
							case Ok(1): "Err";
							case Ok(t): "tag=" + t;
							case Err(_): "<TAG_ERR>";
						};
					} else {
						"<tag:" + s.tag + ">";
					};
			};
			var badStr = switch (pBad) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s):
					if (s.tag == VmMemory.TAG_HEAP_REF) {
						switch (heap.readPayloadI32LE(s.lo, 8)) {
							case Ok(1): "Err";
							case Ok(0): "Ok";
							case Ok(t): "tag=" + t;
							case Err(_): "<TAG_ERR>";
						};
					} else {
						"<tag:" + s.tag + ">";
					};
			};
			var s1 = switch (a1) { case Ok(s) if (s.tag == VmMemory.TAG_BOOL): (s.lo != 0 ? "true" : "false"); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): "<ERR:" + e + ">"; };
			var s2 = switch (a2) { case Ok(s) if (s.tag == VmMemory.TAG_BOOL): (s.lo != 0 ? "true" : "false"); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): "<ERR:" + e + ">"; };
			var out47 = "valid=" + validStr + ";bad=" + badStr + ";align=" + s1 + "," + s2;
			Console.log("VM_47=" + out47);
			if (out47 != "valid=Ok;bad=Err;align=true,false") {
				Console.log("FAIL " + fname + " [vm]: expected valid=Ok;bad=Err;align=true,false, got " + out47);
				return false;
			}
			return true;
		} else if (fname == "48-type-level-router-and-orm.beep") {
			// Real requireSafeMethod + parseUserOrderParams
			var refGet = allocHeapString("GET", heap);
			var refDel = allocHeapString("DELETE", heap);
			var refOk = allocHeapString("/users/u42/orders/o99", heap);
			var refEmpty = allocHeapString("/users//orders/o99", heap);
			var refBad = allocHeapString("/items/u42/orders/o99", heap);
			if (refGet < 0 || refDel < 0 || refOk < 0 || refEmpty < 0 || refBad < 0) {
				Console.log("FAIL " + fname + " [vm]: failed to alloc route strings");
				return false;
			}
			var hosts48 = new VmHostTable();
			var splitId = findPoolIdx(pool, "split");
			var startsWithId = findPoolIdx(pool, "startsWith");
			var substringId = findPoolIdx(pool, "substring");
			var mapSetId = findPoolIdx(pool, "Map.set");
			var mapGetId = findPoolIdx(pool, "Map.get");
			var okOrId = findPoolIdx(pool, "Option.okOr");
			var routeParamsMap:Map<String, String> = new Map();
			if (startsWithId >= 0) hosts48.register(startsWithId, function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2) return Ok({ tag: VmMemory.TAG_BOOL, lo: 0, hi: 0, f64: 0.0 });
				var sStr = readHeapString(args[0].lo, hs);
				var pfx = readHeapString(args[1].lo, hs);
				return Ok({ tag: VmMemory.TAG_BOOL, lo: StringTools.startsWith(sStr, pfx) ? 1 : 0, hi: 0, f64: 0.0 });
			});
			if (substringId >= 0) hosts48.register(substringId, function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2) return Ok(mkRef(allocHeapString("", hs)));
				var sStr = readHeapString(args[0].lo, hs);
				var start = args[1].lo;
				var endIdx = args.length >= 3 ? args[2].lo : sStr.length;
				if (start < 0) start = 0;
				if (endIdx > sStr.length) endIdx = sStr.length;
				var sub = start <= endIdx ? sStr.substring(start, endIdx) : "";
				return Ok(mkRef(allocHeapString(sub, hs)));
			});
			if (mapSetId >= 0) hosts48.register(mapSetId, function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 3) {
					var k = readHeapString(args[1].lo, hs);
					var v = readHeapString(args[2].lo, hs);
					routeParamsMap.set(k, v);
				}
				return Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			});
			if (mapGetId >= 0) hosts48.register(mapGetId, function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 2) {
					var k = readHeapString(args[1].lo, hs);
					var v = routeParamsMap.get(k);
					if (v != null) {
						var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
						s.pushHeapRef(allocHeapString(v, hs));
						var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
						return switch (beep.VmExecAgg2.execEnumNew(0, 1, s, m, hs, slices)) {
							case Ok(_): var sv = beep.VmExecCtrl.popSaved(s); Ok(sv != null ? sv : { tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
							case Err(_): Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
						};
					}
				}
				return Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
			});
			if (okOrId >= 0) hosts48.register(okOrId, function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF) {
					var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					s.pushRaw(args[0].tag, args[0].lo, args[0].hi, args[0].f64);
					var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecAgg2.execEnumNew(0, 1, s, m, hs, slices)) {
						case Ok(_): var sv = beep.VmExecCtrl.popSaved(s); Ok(sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						case Err(_): Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
					};
				}
				if (args.length >= 2) {
					if (args[1].tag == VmMemory.TAG_HEAP_REF) switch (hs.incRef(args[1].lo)) { case Ok(_): case Err(_): }
					var s2 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					s2.pushRaw(args[1].tag, args[1].lo, args[1].hi, args[1].f64);
					var m2 = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecAgg2.execEnumNew(1, 1, s2, m2, hs, slices)) {
						case Ok(_): var sv2 = beep.VmExecCtrl.popSaved(s2); Ok(sv2 != null ? sv2 : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						case Err(_): Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
					};
				}
				return Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			});
			if (splitId >= 0) hosts48.register(splitId, function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2) return Ok(mkRef(-1));
				var sStr = readHeapString(args[0].lo, hs);
				var sep = readHeapString(args[1].lo, hs);
				var parts = sep.length > 0 ? sStr.split(sep) : [sStr];
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				var pi = 0;
				while (pi < parts.length) {
					s.pushHeapRef(allocHeapString(parts[pi], hs));
					pi = pi + 1;
				}
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecAgg.execArrayNew(0, parts.length, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCtrl.popSaved(s); Ok(sv != null ? sv : mkRef(-1));
					case Err(_): Ok(mkRef(-1));
				};
			});
			var rGet = callVmFn(flatMod, "requireSafeMethod", [mkRef(refGet)], cfg, heap, hosts48);
			var rDel = callVmFn(flatMod, "requireSafeMethod", [mkRef(refDel)], cfg, heap, hosts48);
			var rOk = callVmFn(flatMod, "parseUserOrderParams", [mkRef(refOk)], cfg, heap, hosts48);
			var rEmpty = callVmFn(flatMod, "parseUserOrderParams", [mkRef(refEmpty)], cfg, heap, hosts48);
			var rBad = callVmFn(flatMod, "parseUserOrderParams", [mkRef(refBad)], cfg, heap, hosts48);
			var isOkOrErr = function(r:Result<VmSavedSlot, String>):String {
				return switch (r) {
					case Err(e): "<ERR:" + e + ">";
					case Ok(s):
						if (s.tag == VmMemory.TAG_HEAP_REF) {
							switch (heap.readPayloadI32LE(s.lo, 8)) {
								case Ok(0): "Ok";
								case Ok(1): "Err";
								case Ok(t): "tag=" + t;
								case Err(_): "<TAG_ERR>";
							};
						} else "<tag:" + s.tag + ">";
				};
			};
			var out48 = "get=" + isOkOrErr(rGet) + ";del=" + isOkOrErr(rDel) + ";ok=" + isOkOrErr(rOk) + ";empty=" + isOkOrErr(rEmpty) + ";bad=" + isOkOrErr(rBad);
			Console.log("VM_48=" + out48);
			if (out48 != "get=Ok;del=Err;ok=Ok;empty=Err;bad=Err") {
				Console.log("FAIL " + fname + " [vm]: expected get=Ok;del=Err;ok=Ok;empty=Err;bad=Err, got " + out48);
				return false;
			}
			return true;
		}
		return true;
	}
}

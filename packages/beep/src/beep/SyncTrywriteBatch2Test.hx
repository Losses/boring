package beep;

import bir.BirCodec;
import bir.BirVerify;
import bir.IrModule.IrProgram;
import haxe.crypto.Sha256;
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
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmLower;
import beep.VmMemory;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmPlugin;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;
import beep.BeepTestPaths;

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

	static function runSuite(emitBirDir:String):Void {
		passed = 0;
		failed = 0;
		if (emitBirDir.length > 0 && !Fs.exists(emitBirDir)) {
			Fs.makeDirs(emitBirDir);
		}

		// Negative & runtime invariant tests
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
	}

	@:test("SyncTrywriteBatch2Test")
	public static function testSuite():Void {
		runSuite("");
		Test.equals(0, failed, "SyncTrywriteBatch2Test failures");
		Test.ok(passed > 0, "SyncTrywriteBatch2Test ran checks");
	}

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
		runSuite(emitBirDir);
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
			passed++;
			Console.log("PASS NEG_43 Decimal128(OBJ_DECIMAL128, canonical eq, 0.1+0.2, 34-digit overflow trap, -Int32.min trap)");
		} else {
			failed++;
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
			passed++;
			Console.log("PASS NEG_47 PluginSandbox(tampered SHA-256 reject, executeTypeFns=false, untrusted CAP_PURE_HOST reject)");
		} else {
			failed++;
		}
	}

	static function runOne(fname:String, emitBirDir:String):Void {
		var path = BeepTestPaths.resolveRepoPath("packages/beep/trywrites/" + fname);
		var stem = stemOf(fname);
		var source = switch (Fs.readText(path)) {
			case Ok(s): s;
			case Err(e):
				Console.log("FAIL " + fname + " [Fs.readText]: " + e);
				failed++;
				return;
		};

		var tokens = switch (Lexer.tokenize(path, source)) {
			case Ok(t): t;
			case Err(e):
				Console.log("FAIL " + fname + " [lex]: " + e.span.line + ":" + e.span.col + " " + e.message);
				failed++;
				return;
		};
		var parsed:ModuleDecl = switch (Parser.parse(tokens, path)) {
			case Ok(m): m;
			case Err(e):
				Console.log("FAIL " + fname + " [parse]: " + e.span.line + ":" + e.span.col + " " + e.message);
				failed++;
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
				failed++;
				return;
		};
		var typed = switch (Typer.typeCheck(syms)) {
			case Ok(t): t;
			case Err(errs):
				Console.log("FAIL " + fname + " [typer]: " + (errs.length > 0 ? Typer.formatError(errs[0]) : "unknown"));
				failed++;
				return;
		};
		var irProg:IrProgram = switch (TyperLowerSync.lowerProgram(syms, typed)) {
			case Ok(p): p;
			case Err(errs):
				Console.log("FAIL " + fname + " [lower]: " + (errs.length > 0 ? errs[0].message : "unknown"));
				failed++;
				return;
		};
		switch (BirVerify.verifyProgram(irProg)) {
			case Ok(_):
			case Err(ve):
				Console.log("FAIL " + fname + " [BirVerify]: " + ve);
				failed++;
				return;
		}
		if (emitBirDir.length > 0) {
			var outJsonl = BirCodec.encodeProgram(irProg);
			switch (Fs.writeText(emitBirDir + "/" + stem + ".bir.jsonl", outJsonl)) {
				case Ok(_):
				case Err(we):
					Console.log("FAIL " + fname + " [Fs.writeText]: " + we);
					failed++;
					return;
			}
		}
		var bbcRes = switch (BirToBbc.emit(irProg, { includeSmap: true })) {
			case Ok(b): b;
			case Err(be):
				Console.log("FAIL " + fname + " [BirToBbc]: " + be.code + ": " + be.message + " @" + be.line + ":" + be.col);
				failed++;
				return;
		};
		var bbcMod = switch (BbcReader.decode(bbcRes.bytes)) {
			case Ok(m): m;
			case Err(re):
				Console.log("FAIL " + fname + " [BbcReader]: " + re.code + ": " + re.message);
				failed++;
				return;
		};
		var flatMod = switch (VmLower.lowerModule(bbcMod)) {
			case Ok(fm): fm;
			case Err(le):
				Console.log("FAIL " + fname + " [VmLower]: " + le.code + ": " + le.message);
				failed++;
				return;
		};
		var vmOk = runVmDriver(fname, flatMod, bbcMod.poolStrings);
		if (!vmOk) {
			failed++;
			return;
		}
		Console.log("PASS " + fname + " [compile+bbc+lower+vm] fns=" + flatMod.functions.length + " bbcBytes=" + bbcRes.bytes.length);
		passed++;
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
				var res = beep.VmExecCallFrame.popSaved(slots);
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

	static function mkI64(v:Int):VmSavedSlot {
		return { tag: VmMemory.TAG_I64, lo: v, hi: v < 0 ? -1 : 0, f64: 0.0 };
	}

	static function allocVmDecimalVal(d:VmDecimal.VmDecimalVal, heap:VmSlabHeap):Int {
		var bs = VmDecimal.toBytes(d);
		var p = Bytes.alloc(4 + bs.length);
		p.set(0, bs.length & 0xFF);
		p.set(1, (bs.length >> 8) & 0xFF);
		p.set(2, (bs.length >> 16) & 0xFF);
		p.set(3, (bs.length >> 24) & 0xFF);
		p.blit(4, bs, 0, bs.length);
		return switch (heap.alloc(VmSlabHeap.OBJ_DECIMAL128, p.length, 0, 0)) {
			case Ok(r):
				heap.writePayloadBytes(r, 0, p, 0, p.length);
				r;
			case Err(_): -1;
		};
	}

	static function allocVmDecimal(raw:String, heap:VmSlabHeap):Int {
		return switch (VmDecimal.parse(raw)) {
			case Ok(d): allocVmDecimalVal(d, heap);
			case Err(_): -1;
		};
	}

	static function readVmDecimal(slot:VmSavedSlot, heap:VmSlabHeap):Null<VmDecimal.VmDecimalVal> {
		if (slot.tag == VmMemory.TAG_I32 || slot.tag == VmMemory.TAG_I64) {
			return switch (VmDecimal.parse(Std.string(slot.lo))) { case Ok(d): d; case Err(_): null; };
		}
		if (slot.tag != VmMemory.TAG_HEAP_REF) return null;
		var otag = switch (heap.getObjTag(slot.lo)) { case Ok(t): t; case Err(_): -1; };
		if (otag == VmSlabHeap.OBJ_DECIMAL128) {
			var dlen = switch (heap.readPayloadI32LE(slot.lo, 0)) { case Ok(n): n; case Err(_): -1; };
			if (dlen <= 0) return null;
			return switch (heap.readPayloadBytes(slot.lo, 4, dlen)) {
				case Ok(b): switch (VmDecimal.parseBytes(b)) { case Ok(d): d; case Err(_): null; };
				case Err(_): null;
			};
		}
		if (otag == VmSlabHeap.OBJ_STRING) {
			return switch (VmDecimal.parse(readHeapString(slot.lo, heap))) { case Ok(d): d; case Err(_): null; };
		}
		return null;
	}

	static function readVmDecimalStr(slot:VmSavedSlot, heap:VmSlabHeap):String {
		if (slot.tag == VmMemory.TAG_HEAP_REF) {
			var otag = switch (heap.getObjTag(slot.lo)) { case Ok(t): t; case Err(_): -1; };
			if (otag == VmSlabHeap.OBJ_STRING) return readHeapString(slot.lo, heap);
			if (otag == VmSlabHeap.OBJ_DECIMAL128) {
				var d = readVmDecimal(slot, heap);
				return d != null ? VmDecimal.toString(d) : "<DEC_ERR>";
			}
			return "<otag:" + otag + ">";
		}
		return "<tag:" + slot.tag + ">";
	}

	static function readEnumTagSafe(slot:VmSavedSlot, heap:VmSlabHeap):Int {
		if (slot.tag != VmMemory.TAG_HEAP_REF) return -1;
		return switch (beep.VmExecEnumTupleMap.readEnumTag(slot.lo, heap)) {
			case Ok(t): t;
			case Err(_): -1;
		};
	}

	static function readEnumPayload0(slot:VmSavedSlot, heap:VmSlabHeap):Result<VmSavedSlot, String> {
		if (slot.tag != VmMemory.TAG_HEAP_REF) return Err("not a heap ref: tag=" + slot.tag);
		return switch (beep.VmExecEnumTupleMap.readEnumPayload(slot.lo, 0, heap)) {
			case Ok(v): Ok(v);
			case Err(e): Err(e.message);
		};
	}

	static function allocVmRecord(
		fieldNames:Array<String>,
		vals:Array<VmSavedSlot>,
		pool:Array<String>,
		cfg:ValidatedVmMemoryConfig,
		heap:VmSlabHeap,
		slices:VmExec.VmSliceTable
	):Int {
		var layout:Array<Int> = [];
		var keptVals:Array<VmSavedSlot> = [];
		var i = 0;
		while (i < fieldNames.length) {
			var idx = findPoolIdx(pool, fieldNames[i]);
			if (idx >= 0) {
				layout.push(idx);
				keptVals.push(vals[i]);
			}
			i = i + 1;
		}
		var s = new VmL1Slots(keptVals.length + 4, cfg.config.pageSize);
		var vi = 0;
		while (vi < keptVals.length) {
			var v = keptVals[vi];
			if (v.tag == VmMemory.TAG_HEAP_REF) {
				switch (heap.incRef(v.lo)) { case Ok(_): case Err(_): }
			}
			s.pushRaw(v.tag, v.lo, v.hi, v.f64);
			vi = vi + 1;
		}
		var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
		return switch (beep.VmExecRecordArray.execRecordNew(keptVals.length, layout, s, m, heap, slices)) {
			case Ok(_):
				var sv = beep.VmExecCallFrame.popSaved(s);
				sv != null ? sv.lo : -1;
			case Err(_): -1;
		};
	}

	static function readVmRecordField(
		recRef:Int,
		fieldName:String,
		pool:Array<String>,
		cfg:ValidatedVmMemoryConfig,
		heap:VmSlabHeap,
		slices:VmExec.VmSliceTable
	):Result<VmSavedSlot, String> {
		var fIdx = findPoolIdx(pool, fieldName);
		if (fIdx < 0) return Err("field not in pool: " + fieldName);
		var s = new VmL1Slots(4, cfg.config.pageSize);
		switch (heap.incRef(recRef)) { case Ok(_): case Err(_): }
		s.pushHeapRef(recRef);
		return switch (beep.VmExecRecordArray.execFieldGet(fIdx, s, heap, slices, null, 0, null)) {
			case Ok(_):
				var sv = beep.VmExecCallFrame.popSaved(s);
				sv != null ? Ok(sv) : Err("empty field_get result");
			case Err(e): Err(e.message);
		};
	}

	static function allocVmArray(
		vals:Array<VmSavedSlot>,
		cfg:ValidatedVmMemoryConfig,
		heap:VmSlabHeap,
		slices:VmExec.VmSliceTable,
		collKind:Int = 0
	):Int {
		var s = new VmL1Slots(vals.length + 4, cfg.config.pageSize);
		var vi = 0;
		while (vi < vals.length) {
			var v = vals[vi];
			if (v.tag == VmMemory.TAG_HEAP_REF) {
				switch (heap.incRef(v.lo)) { case Ok(_): case Err(_): }
			}
			s.pushRaw(v.tag, v.lo, v.hi, v.f64);
			vi = vi + 1;
		}
		var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
		return switch (beep.VmExecRecordArray.execArrayNew(collKind, vals.length, s, m, heap, slices)) {
			case Ok(_):
				var sv = beep.VmExecCallFrame.popSaved(s);
				sv != null ? sv.lo : -1;
			case Err(_): -1;
		};
	}

	static function readVmArrayElem(
		arrRef:Int,
		idx:Int,
		cfg:ValidatedVmMemoryConfig,
		heap:VmSlabHeap,
		slices:VmExec.VmSliceTable
	):Result<VmSavedSlot, String> {
		var s = new VmL1Slots(4, cfg.config.pageSize);
		switch (heap.incRef(arrRef)) { case Ok(_): case Err(_): }
		s.pushHeapRef(arrRef);
		s.pushI32(idx);
		return switch (beep.VmExecRecordArray.execIndexGet(s, heap, slices)) {
			case Ok(_):
				var sv = beep.VmExecCallFrame.popSaved(s);
				sv != null ? Ok(sv) : Err("empty index_get result");
			case Err(e): Err(e.message);
		};
	}

	static function regHostAll(
		hosts:VmHostTable,
		pool:Array<String>,
		names:Array<String>,
		fn:Array<VmSavedSlot>->Null<VmSlabHeap>->VmSandboxMeter->Result<VmSavedSlot, beep.VmExec.VmExecError>
	):Void {
		var i = 0;
		while (i < names.length) {
			var idx = findPoolIdx(pool, names[i]);
			if (idx >= 0) hosts.register(idx, fn);
			i = i + 1;
		}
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
			var hosts42 = new VmHostTable();
			var registerTypedArrayOf = function(name:String):Void {
				var tid = findPoolIdx(pool, name);
				if (tid >= 0) {
					hosts42.register(tid, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, mtr:VmSandboxMeter):Result<VmSavedSlot, VmExec.VmExecError> {
						var hs = h != null ? h : heap;
						var elemCount = args.length > 0 ? args.length - 1 : 0;
						var tmpSlots = new VmL1Slots(elemCount + 2, cfg.config.pageSize);
						var ei = 1;
						while (ei < args.length) {
							var ev = args[ei];
							tmpSlots.pushRaw(ev.tag, ev.lo, ev.hi, ev.f64);
							ei = ei + 1;
						}
						var tmpSlices = new VmSliceTable();
						return switch (beep.VmExecRecordArray.execArrayNew(BbcWriter.COLL_ARRAY, elemCount, tmpSlots, mtr, hs, tmpSlices)) {
							case Err(ae):
								Err({ code: VM_EXEC_PANIC, message: ae.kind + ": " + ae.message, fnIdx: 0, pc: 0, opcode: 0 });
							case Ok(_):
								var arrSlot = beep.VmExecCallFrame.popSaved(tmpSlots);
								arrSlot != null ? Ok(arrSlot) : Err({ code: VM_EXEC_STACK_UNDERFLOW, message: name + " missing array result", fnIdx: 0, pc: 0, opcode: 0 });
						};
					});
				}
			};
			registerTypedArrayOf("std.typed.Int32Array.of");
			registerTypedArrayOf("std.typed.Float32Array.of");
			// Test lookupBreakClass on positive, negative, and mandatory break classes
			var r1 = callVmFn(flatMod, "lookupBreakClass", [mkI32(1)], cfg, heap, hosts42);
			var r2 = callVmFn(flatMod, "lookupBreakClass", [mkI32(-1)], cfg, heap, hosts42);
			var r3 = callVmFn(flatMod, "lookupBreakClass", [mkI32(0)], cfg, heap, hosts42);
			var r4 = callVmFn(flatMod, "lookupBreakClass", [mkI32(3)], cfg, heap, hosts42);
			var ok = true;
			var s1 = switch (r1) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s2 = switch (r2) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s3 = switch (r3) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			var s4 = switch (r4) { case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo); case Ok(s): "<tag:" + s.tag + ">"; case Err(e): ok = false; "<ERR:" + e + ">"; };
			// Also execute layoutParagraph empty-glyphs guard (EmptyGlyphs)
			var emptyMeter = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
			var emptyS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			var emptyArrRef = switch (beep.VmExecRecordArray.execArrayNew(0, 0, emptyS, emptyMeter, heap, slices)) {
				case Ok(_):
					var sv = beep.VmExecCallFrame.popSaved(emptyS);
					sv != null ? sv.lo : -1;
				case Err(_): -1;
			};
			var emptyRes = if (emptyArrRef >= 0) {
				callVmFn(flatMod, "layoutParagraph", [mkRef(emptyArrRef), mkRef(emptyArrRef), mkRef(emptyArrRef), mkRef(emptyArrRef), mkI32(10), mkI32(0)], cfg, heap, hosts42);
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
			var xferBytes = Bytes.alloc(4);
			xferBytes.set(0, 1); xferBytes.set(1, 2); xferBytes.set(2, 3); xferBytes.set(3, 4);
			var xferPayload = Bytes.alloc(8);
			xferPayload.set(0, 4); xferPayload.set(1, 0); xferPayload.set(2, 0); xferPayload.set(3, 0);
			xferPayload.blit(4, xferBytes, 0, 4);
			var xferRef = switch (heap.alloc(VmSlabHeap.OBJ_BYTES, xferPayload.length, 0, 0)) {
				case Ok(r):
					heap.writePayloadBytes(r, 0, xferPayload, 0, xferPayload.length);
					r;
				case Err(_): -1;
			};
			var xferLen = if (xferRef >= 0) {
				switch (callVmFn(flatMod, "buildTransferBuffer", [mkRef(xferRef), mkI32(10)], cfg, heap, hosts42)) {
					case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF):
						switch (heap.readPayloadI32LE(s.lo, 0)) { case Ok(n): n; case Err(_): -1; };
					case Ok(s): ok = false; -(s.tag + 100);
					case Err(e): Console.log("FAIL " + fname + " [vm buildTransferBuffer]: " + e); ok = false; -1;
				}
			} else {
				ok = false; -1;
			};
			var out42 = "bc=" + s1 + "," + s2 + "," + s3 + "," + s4 + ";empty=" + emptyTag + ";xfer=" + xferLen;
			Console.log("VM_42=" + out42);
			if (!ok || out42 != "bc=1,12,1,3;empty=Err;xfer=4") {
				Console.log("FAIL " + fname + " [vm]: expected bc=1,12,1,3;empty=Err;xfer=4, got " + out42);
				return false;
			}
			return true;
		} else if (fname == "43-ledger-settlement.beep") {
			var hosts43 = new VmHostTable();
			var mkOkSlot = function(v:VmSavedSlot, h:Null<VmSlabHeap>):VmSavedSlot {
				var hs = h != null ? h : heap;
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				if (v.tag == VmMemory.TAG_HEAP_REF) {
					switch (hs.incRef(v.lo)) { case Ok(_): case Err(_): }
				}
				s.pushRaw(v.tag, v.lo, v.hi, v.f64);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecEnumTupleMap.execEnumNew(0, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
					case Err(_): { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
				};
			};
			var mkErrSlot = function(code:Int, h:Null<VmSlabHeap>):VmSavedSlot {
				var hs = h != null ? h : heap;
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				s.pushI32(code);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecEnumTupleMap.execEnumNew(1, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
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
			regHostAll(hosts43, pool, ["checkedAdd", "Decimal.checkedAdd", "std.Decimal128.checkedAdd"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2) return Ok(mkErrSlot(1, h));
				if (args[0].tag == VmMemory.TAG_HEAP_REF || args[1].tag == VmMemory.TAG_HEAP_REF) {
					var d1 = readVmDecimal(args[0], hs);
					var d2 = readVmDecimal(args[1], hs);
					if (d1 == null || d2 == null) return Ok(mkErrSlot(1, hs));
					return switch (VmDecimal.add(d1, d2)) {
						case Ok(sum): Ok(mkOkSlot(mkRef(allocVmDecimalVal(sum, hs)), hs));
						case Err(_): Ok(mkErrSlot(1, hs));
					};
				}
				var a = args[0].lo;
				var b = args[1].lo;
				var r = (a + b) | 0;
				if (((a ^ r) & (b ^ r)) < 0) return Ok(mkErrSlot(1, h));
				return Ok(mkOkSlot(mkI32(r), h));
			});
			regHostAll(hosts43, pool, ["std.Decimal128.fromString", "Decimal.fromString", "fromString"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var raw = args.length >= 2 && args[1].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[1].lo, hs) : (args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[0].lo, hs) : "0");
				return Ok(mkRef(allocVmDecimal(raw, hs)));
			});
			regHostAll(hosts43, pool, ["Array.map", "map"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2 || args[0].tag != VmMemory.TAG_HEAP_REF) return Ok(mkRef(allocVmArray([], cfg, hs, slices)));
				var arrRef = args[0].lo;
				var n = switch (hs.getMeta16(arrRef)) { case Ok(len): len; case Err(_): 0; };
				var out:Array<VmSavedSlot> = [];
				var ei = 0;
				while (ei < n) {
					switch (readVmArrayElem(arrRef, ei, cfg, hs, slices)) {
						case Ok(el):
							switch (callVmFn(flatMod, "validateSingle", [el], cfg, hs, hosts43)) {
								case Ok(res): out.push(res);
								case Err(_): out.push(mkErrSlot(0, hs));
							}
						case Err(_):
					}
					ei = ei + 1;
				}
				return Ok(mkRef(allocVmArray(out, cfg, hs, slices)));
			});
			regHostAll(hosts43, pool, ["checkedMul", "Decimal.checkedMul", "std.Decimal128.checkedMul"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2) return Ok(mkErrSlot(1, hs));
				if (args[0].tag == VmMemory.TAG_HEAP_REF || args[1].tag == VmMemory.TAG_HEAP_REF) {
					var d1 = readVmDecimal(args[0], hs);
					var d2 = readVmDecimal(args[1], hs);
					if (d1 == null || d2 == null) return Ok(mkErrSlot(1, hs));
					return switch (VmDecimal.mul(d1, d2)) {
						case Ok(prod): Ok(mkOkSlot(mkRef(allocVmDecimalVal(prod, hs)), hs));
						case Err(_): Ok(mkErrSlot(1, hs));
					};
				}
				var a = args[0].lo;
				var b = args[1].lo;
				return Ok(mkOkSlot(mkI32((a * b) | 0), hs));
			});
			regHostAll(hosts43, pool, ["checkedSub", "Int.checkedSub", "Int32.checkedSub"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2) return Ok(mkErrSlot(1, hs));
				return Ok(mkOkSlot(mkI32((args[0].lo - args[1].lo) | 0), hs));
			});
			regHostAll(hosts43, pool, ["checkedNeg", "Int.checkedNeg", "Int32.checkedNeg"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 1) return Ok(mkErrSlot(1, hs));
				if (args[0].lo == -2147483648) return Ok(mkErrSlot(0, hs));
				return Ok(mkOkSlot(mkI32((-args[0].lo) | 0), hs));
			});
			regHostAll(hosts43, pool, ["divExact", "Decimal.divExact", "std.Decimal128.divExact"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2) return Ok(mkErrSlot(0, hs));
				var d1 = readVmDecimal(args[0], hs);
				var d2 = readVmDecimal(args[1], hs);
				if (d1 == null || d2 == null) return Ok(mkErrSlot(0, hs));
				return switch (VmDecimal.divExact(d1, d2)) {
					case Ok(q): Ok(mkOkSlot(mkRef(allocVmDecimalVal(q, hs)), hs));
					case Err(_): Ok(mkErrSlot(0, hs));
				};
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
				var hs = h != null ? h : heap;
				if (args.length > 0) {
					var d = readVmDecimal(args[0], hs);
					var scale = args.length >= 2 && args[1].tag == VmMemory.TAG_I32 ? args[1].lo : 2;
					if (d != null) {
						return Ok(mkRef(allocVmDecimalVal(VmDecimal.setScale(d, scale), hs)));
					}
					if (args[0].tag == VmMemory.TAG_HEAP_REF) {
						switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					}
					return Ok(args[0]);
				}
				return Ok(mkRef(-1));
			});
			var buckets43:Map<String, VmDecimal.VmDecimalVal> = new Map();
			regHostAll(hosts43, pool, ["Set.new", "Map.new"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkRef(allocVmArray([], cfg, hs, slices)));
			});
			regHostAll(hosts43, pool, ["Set.contains", "contains"], function(_args, _h, _m) {
				return Ok({ tag: VmMemory.TAG_BOOL, lo: 0, hi: 0, f64: 0.0 });
			});
			regHostAll(hosts43, pool, ["Set.insert", "Map.insert", "insert"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 3 && args[0].tag == VmMemory.TAG_HEAP_REF) {
					var kd = readVmDecimal(args[1], hs);
					var vd = readVmDecimal(args[2], hs);
					if (kd != null && vd != null) {
						buckets43.set(VmDecimal.canonicalKeyString(kd), vd);
					}
					switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					return Ok(args[0]);
				}
				if (args.length >= 2 && args[0].tag == VmMemory.TAG_HEAP_REF) {
					var curLen = switch (hs.getMeta16(args[0].lo)) { case Ok(n): n; case Err(_): 0; };
					var elems:Array<VmSavedSlot> = [];
					var ei = 0;
					while (ei < curLen) {
						switch (readVmArrayElem(args[0].lo, ei, cfg, hs, slices)) {
							case Ok(ev): elems.push(ev);
							case Err(_):
						}
						ei = ei + 1;
					}
					elems.push(args[1]);
					return Ok(mkRef(allocVmArray(elems, cfg, hs, slices)));
				}
				return Ok(mkRef(allocVmArray([], cfg, hs, slices)));
			});
			regHostAll(hosts43, pool, ["Map.get"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 2) {
					var kd = readVmDecimal(args[1], hs);
					if (kd != null) {
						var v = buckets43.get(VmDecimal.canonicalKeyString(kd));
						if (v != null) {
							var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
							s.pushHeapRef(allocVmDecimalVal(v, hs));
							var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
							return switch (beep.VmExecEnumTupleMap.execEnumNew(0, 1, s, m, hs, slices)) {
								case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); Ok(sv != null ? sv : { tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
								case Err(_): Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
							};
						}
					}
				}
				return Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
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
			var rawRes = callVmFn(flatMod, "rawScale", [mkI32(6), mkI32(7)], cfg, heap, hosts43);
			var rawStr = switch (rawRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (s.tag == VmMemory.TAG_I32): Std.string(s.lo);
				case Ok(s): "<tag:" + s.tag + ">";
			};
			// LedgerEntry parity inputs matching verify-beep-trywrites-batch2.sh
			var leFields = ["accountId", "currency", "amount", "auditNote", "traceId"];
			var mkEntry = function(acc:String, cur:String, amt:String, note:String, tid:String):Int {
				var aRef = allocHeapString(acc, heap);
				var cRef = allocHeapString(cur, heap);
				var dRef = allocVmDecimal(amt, heap);
				var nRef = allocHeapString(note, heap);
				var tRef = allocHeapString(tid, heap);
				return allocVmRecord(leFields, [mkRef(aRef), mkRef(cRef), mkRef(dRef), mkRef(nRef), mkRef(tRef)], pool, cfg, heap, slices);
			};
			var e1Ref = mkEntry("a1", "CAD", "10.00", "n1", "t1");
			var e2Ref = mkEntry("a1", "CAD", "10.00", "n2", "t2");
			var e3Ref = mkEntry("a2", "CAD", "20.00", "n3", "t3");
			var taxRef = allocVmDecimal("0.13", heap);
			var slRes = callVmFn(flatMod, "settleLineExact", [mkRef(e1Ref), mkRef(taxRef), mkI32(2)], cfg, heap, hosts43);
			var slBadRes = callVmFn(flatMod, "settleLineExact", [mkRef(e1Ref), mkRef(taxRef), mkI32(0)], cfg, heap, hosts43);
			var entriesRef = allocVmArray([mkRef(e1Ref), mkRef(e2Ref), mkRef(e3Ref)], cfg, heap, slices);
			var aggRes = callVmFn(flatMod, "aggregateBuckets", [mkRef(entriesRef)], cfg, heap, hosts43);
			var v1Res = callVmFn(flatMod, "validateSingle", [mkRef(e1Ref)], cfg, heap, hosts43);
			var vAllRes = callVmFn(flatMod, "validateBatchCollectAll", [mkRef(entriesRef)], cfg, heap, hosts43);
			var slStr = switch (slRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s):
					if (readEnumTagSafe(s, heap) == 0) {
						switch (readEnumPayload0(s, heap)) {
							case Ok(lineSlot):
								switch (readVmRecordField(lineSlot.lo, "net", pool, cfg, heap, slices)) {
									case Ok(netSlot): readVmDecimalStr(netSlot, heap);
									case Err(e): "<FLD:" + e + ">";
								};
							case Err(e): "<PAY:" + e + ">";
						};
					} else "Err";
			};
			var slBadStr = switch (slBadRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s): readEnumTagSafe(s, heap) == 0 ? "Ok" : "Err";
			};
			var aggStr = switch (aggRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s):
					if (readEnumTagSafe(s, heap) == 0) {
						switch (readEnumPayload0(s, heap)) {
							case Ok(sumSlot):
								var cnt = switch (readVmRecordField(sumSlot.lo, "settledCount", pool, cfg, heap, slices)) {
									case Ok(cs): Std.string(cs.lo);
									case Err(e): "<CNT:" + e + ">";
								};
								var tot = switch (readVmRecordField(sumSlot.lo, "totalNet", pool, cfg, heap, slices)) {
									case Ok(ts): readVmDecimalStr(ts, heap);
									case Err(e): "<TOT:" + e + ">";
								};
								cnt + "," + tot;
							case Err(e): "<PAY:" + e + ">";
						};
					} else "Err";
			};
			var v1Str = switch (v1Res) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s):
					if (readEnumTagSafe(s, heap) == 0) {
						switch (readEnumPayload0(s, heap)) {
							case Ok(lineSlot):
								switch (readVmRecordField(lineSlot.lo, "net", pool, cfg, heap, slices)) {
									case Ok(netSlot): readVmDecimalStr(netSlot, heap);
									case Err(e): "<FLD:" + e + ">";
								};
							case Err(e): "<PAY:" + e + ">";
						};
					} else "Err";
			};
			var vAllStr = switch (vAllRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF):
					var n = switch (heap.getMeta16(s.lo)) { case Ok(len): len; case Err(_): -1; };
					var parts:Array<String> = [];
					var vi = 0;
					while (vi < n) {
						switch (readVmArrayElem(s.lo, vi, cfg, heap, slices)) {
							case Ok(el): parts.push(readEnumTagSafe(el, heap) == 0 ? "Ok" : "Err");
							case Err(e): parts.push("<EL:" + e + ">");
						}
						vi = vi + 1;
					}
					parts.join(",");
				case Ok(s): "<tag:" + s.tag + ">";
			};
			var out43 = "split=" + splitStr + ";div0=" + div0Str + ";dec=" + decStr + ";raw=" + rawStr + ";sl=" + slStr + ";slBad=" + slBadStr + ";agg=" + aggStr + ";v1=" + v1Str + ";vAll=" + vAllStr;
			var reqFields = ["qty", "unitPriceCents", "discountCents", "refundFlag", "splitParts", "pageTotalItems", "pageSize"];
			var reqRef = allocVmRecord(reqFields, [mkI32(3), mkI32(500), mkI32(200), mkI32(1), mkI32(2), mkI32(23), mkI32(10)], pool, cfg, heap, slices);
			var winRes = callVmFn(flatMod, "computeOrderWindow", [mkRef(reqRef)], cfg, heap, hosts43);
			var winStr = switch (winRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (readEnumTagSafe(s, heap) == 0):
					switch (readEnumPayload0(s, heap)) {
						case Ok(ws):
							var pc43 = switch (readVmRecordField(ws.lo, "pageCount", pool, cfg, heap, slices)) { case Ok(x): Std.string(x.lo); case Err(e): "<PC:" + e + ">"; };
							var rem43 = switch (readVmRecordField(ws.lo, "remainder", pool, cfg, heap, slices)) { case Ok(x): Std.string(x.lo); case Err(e): "<RM:" + e + ">"; };
							var nc43 = switch (readVmRecordField(ws.lo, "netCents", pool, cfg, heap, slices)) { case Ok(x): Std.string(x.lo); case Err(e): "<NC:" + e + ">"; };
							var pp43 = switch (readVmRecordField(ws.lo, "perPartCents", pool, cfg, heap, slices)) { case Ok(x): Std.string(x.lo); case Err(e): "<PP:" + e + ">"; };
							var sa43 = switch (readVmRecordField(ws.lo, "signedAdj", pool, cfg, heap, slices)) { case Ok(x): Std.string(x.lo); case Err(e): "<SA:" + e + ">"; };
							pc43 + "," + rem43 + "," + nc43 + "," + pp43 + "," + sa43;
						case Err(e): "<PAY:" + e + ">";
					};
				case Ok(_): "Err";
			};
			var hotRes = callVmFn(flatMod, "settleOrderHot", [mkRef(reqRef), mkRef(allocHeapString("a1", heap))], cfg, heap, hosts43);
			var hotStr = switch (hotRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (readEnumTagSafe(s, heap) == 0):
					switch (readEnumPayload0(s, heap)) {
						case Ok(ls): switch (readVmRecordField(ls.lo, "net", pool, cfg, heap, slices)) { case Ok(ns): readVmDecimalStr(ns, heap); case Err(e): "<FLD:" + e + ">"; };
						case Err(e): "<PAY:" + e + ">";
					};
				case Ok(_): "Err";
			};
			var batRes = callVmFn(flatMod, "settleBatch", [mkRef(entriesRef), mkRef(reqRef)], cfg, heap, hosts43);
			var batStr = switch (batRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (readEnumTagSafe(s, heap) == 0):
					switch (readEnumPayload0(s, heap)) {
						case Ok(bs):
							var cnt = switch (readVmRecordField(bs.lo, "settledCount", pool, cfg, heap, slices)) { case Ok(cs): Std.string(cs.lo); case Err(e): "<CNT:" + e + ">"; };
							var tot = switch (readVmRecordField(bs.lo, "totalNet", pool, cfg, heap, slices)) { case Ok(ts): readVmDecimalStr(ts, heap); case Err(e): "<TOT:" + e + ">"; };
							cnt + "," + tot;
						case Err(e): "<PAY:" + e + ">";
					};
				case Ok(_): "Err";
			};
			var repRes = callVmFn(flatMod, "runSettlementReport", [mkRef(entriesRef), mkRef(reqRef)], cfg, heap, hosts43);
			var repStr = switch (repRes) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF): readHeapString(s.lo, heap);
				case Ok(s): "<tag:" + s.tag + ">";
			};
			out43 = out43 + ";win=" + winStr + ";hot=" + hotStr + ";bat=" + batStr + ";rep=" + repStr;
			var exp43 = "split=25;div0=Err;dec=123.45;raw=42;sl=5.65;slBad=Err;agg=3,45.20;v1=11.30;vAll=Ok,Ok,Ok;win=2,3,1300,650,-1;hot=14.69;bat=3,45.20;rep=settled=3 deduped=0 total=45.20";
			Console.log("VM_43=" + out43);
			if (out43 != exp43) {
				Console.log("FAIL " + fname + " [vm]: expected " + exp43 + ", got " + out43);
				return false;
			}
			return true;
		} else if (fname == "44-generic-projection-export.beep") {
			var hosts44 = new VmHostTable();
			var sent44:Array<String> = [];
			var mkOk44 = function(v:VmSavedSlot, h:Null<VmSlabHeap>):VmSavedSlot {
				var hs = h != null ? h : heap;
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				if (v.tag == VmMemory.TAG_HEAP_REF) {
					switch (hs.incRef(v.lo)) { case Ok(_): case Err(_): }
				}
				s.pushRaw(v.tag, v.lo, v.hi, v.f64);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecEnumTupleMap.execEnumNew(0, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
					case Err(_): { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
				};
			};
			regHostAll(hosts44, pool, ["JsonSink.postJson", "postJson"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var ep = args.length >= 2 && args[1].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[1].lo, hs) : "";
				var body = args.length >= 3 && args[2].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[2].lo, hs) : "";
				sent44.push(ep + "=" + body.length);
				return Ok(mkOk44(mkI32(body.length), hs));
			});
			regHostAll(hosts44, pool, ["Codec.encodeJson", "encodeJson"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkOk44(mkRef(allocHeapString("{}", hs)), hs));
			});
			regHostAll(hosts44, pool, ["MutArray.new", "MutMap.new"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkRef(allocVmArray([], cfg, hs, slices, BbcWriter.COLL_MUT_ARRAY)));
			});
			regHostAll(hosts44, pool, ["MutArray.push", "Array.push", "push"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2 || args[0].tag != VmMemory.TAG_HEAP_REF) {
					return Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
				}
				var curLen = switch (hs.getMeta16(args[0].lo)) { case Ok(n): n; case Err(_): 0; };
				var elems:Array<VmSavedSlot> = [];
				var ei = 0;
				while (ei < curLen) {
					switch (readVmArrayElem(args[0].lo, ei, cfg, hs, slices)) {
						case Ok(ev): elems.push(ev);
						case Err(_):
					}
					ei = ei + 1;
				}
				elems.push(args[1]);
				return Ok(mkRef(allocVmArray(elems, cfg, hs, slices, BbcWriter.COLL_MUT_ARRAY)));
			});
			regHostAll(hosts44, pool, ["MutArray.freeze", "freeze"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length > 0 && args[0].tag == VmMemory.TAG_HEAP_REF) {
					switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					return Ok(args[0]);
				}
				return Ok(mkRef(allocVmArray([], cfg, hs, slices)));
			});
			regHostAll(hosts44, pool, ["MutMap.get", "Map.get"], function(_args, _h, _m) {
				return Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
			});
			regHostAll(hosts44, pool, ["MutMap.set", "Map.set"], function(_args, _h, _m) {
				return Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
			});
			regHostAll(hosts44, pool, ["Array.join", "join"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var sep = args.length >= 2 && args[1].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[1].lo, hs) : ",";
				var parts:Array<String> = [];
				if (args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF) {
					var curLen = switch (hs.getMeta16(args[0].lo)) { case Ok(n): n; case Err(_): 0; };
					var ei = 0;
					while (ei < curLen) {
						switch (readVmArrayElem(args[0].lo, ei, cfg, hs, slices)) {
							case Ok(ev) if (ev.tag == VmMemory.TAG_HEAP_REF): parts.push(readHeapString(ev.lo, hs));
							case _:
						}
						ei = ei + 1;
					}
				}
				return Ok(mkRef(allocHeapString(parts.join(sep), hs)));
			});
			regHostAll(hosts44, pool, ["trim"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var s = args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF ? StringTools.trim(readHeapString(args[0].lo, hs)) : "";
				return Ok(mkRef(allocHeapString(s, hs)));
			});
			regHostAll(hosts44, pool, ["toLowerCase"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var s = args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[0].lo, hs).toLowerCase() : "";
				return Ok(mkRef(allocHeapString(s, hs)));
			});
			var hRef = allocHeapString("a\"b\\c", heap);
			if (hRef < 0) {
				Console.log("FAIL " + fname + " [vm]: failed to alloc string");
				return false;
			}
			var escStr = switch (callVmFn(flatMod, "escapeJsonString", [mkRef(hRef)], cfg, heap, hosts44)) {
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
			var sinkRef = allocVmRecord([], [], pool, cfg, heap, slices);
			var userFields = ["id", "email", "password", "role", "lastSeenMs"];
			var mkUser = function(id:Int, email:String, pw:String, role:String, ms:Int):Int {
				return allocVmRecord(userFields, [mkI32(id), mkRef(allocHeapString(email, heap)), mkRef(allocHeapString(pw, heap)), mkRef(allocHeapString(role, heap)), mkI64(ms)], pool, cfg, heap, slices);
			};
			var u1Ref = mkUser(1, "Alice@Example.com", "pw1", "admin", 10);
			var u2Ref = mkUser(2, " alice@example.com ", "pw2", "user", 20);
			var u3Ref = mkUser(3, "bob@example.com", "pw3", "user", 30);
			var usersArrRef = allocVmArray([mkRef(u1Ref), mkRef(u2Ref), mkRef(u3Ref)], cfg, heap, slices);
			var dedupRes = callVmFn(flatMod, "dedupUsersByEmail", [mkRef(usersArrRef)], cfg, heap, hosts44);
			var dedupRef = switch (dedupRes) {
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF): s.lo;
				case Ok(s): Console.log("VM_44 dedup tag=" + s.tag); -1;
				case Err(e): Console.log("VM_44 dedup err=" + e); -1;
			};
			var dedupLen = dedupRef >= 0 ? switch (heap.getMeta16(dedupRef)) { case Ok(n): n; case Err(_): -1; } : -1;
			var curCadRef = switch (heap.alloc(VmSlabHeap.OBJ_VARIANT, 8, VmSlabHeap.FLAG_FROZEN, 0)) {
				case Ok(r):
					heap.writePayloadI32LE(r, 0, 0);
					heap.writePayloadI32LE(r, 4, 1);
					r;
				case Err(_): -1;
			};
			var moneyRef = allocVmRecord(["amount", "currency"], [mkRef(allocVmDecimal("10.00", heap)), mkRef(curCadRef)], pool, cfg, heap, slices);
			var mwRef = allocVmRecord(["inner"], [mkRef(moneyRef)], pool, cfg, heap, slices);
			var feeRef = allocVmRecord(["amount", "currency", "basisPoints"], [mkRef(allocVmDecimal("1.50", heap)), mkRef(curCadRef), mkI32(150)], pool, cfg, heap, slices);
			var inst1Ref = allocVmRecord(["unixMs"], [mkI64(100)], pool, cfg, heap, slices);
			var inst2Ref = allocVmRecord(["unixMs"], [mkI64(145)], pool, cfg, heap, slices);
			var orderRef = allocVmRecord(["orderId", "subtotal", "fee", "createdAt", "settledAt", "internalAuditNote", "reviewerNote"], [
				mkRef(allocHeapString("o1", heap)),
				mkRef(mwRef),
				mkRef(feeRef),
				mkRef(inst1Ref),
				mkRef(inst2Ref),
				mkRef(allocHeapString("audit", heap)),
				mkRef(allocHeapString("review", heap))
			], pool, cfg, heap, slices);
			var poRes = callVmFn(flatMod, "projectPublicOrder", [mkRef(orderRef)], cfg, heap, hosts44);
			var soRes = callVmFn(flatMod, "summarizeOrder", [mkRef(orderRef)], cfg, heap, hosts44);
			var poRef = switch (poRes) {
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF): s.lo;
				case Ok(s): Console.log("VM_44 po tag=" + s.tag); -1;
				case Err(e): Console.log("VM_44 po err=" + e); -1;
			};
			var soRef = switch (soRes) {
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF): s.lo;
				case Ok(s): Console.log("VM_44 so tag=" + s.tag); -1;
				case Err(e): Console.log("VM_44 so err=" + e); -1;
			};
			var poId = poRef >= 0 ? switch (readVmRecordField(poRef, "orderId", pool, cfg, heap, slices)) {
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF): readHeapString(s.lo, heap);
				case Ok(s): "<tag:" + s.tag + ">";
				case Err(e): "<ERR:" + e + ">";
			} : "<NO_PO>";
			var soStr = if (soRef >= 0) {
				var stMs = switch (readVmRecordField(soRef, "settlementTime", pool, cfg, heap, slices)) {
					case Ok(st):
						switch (readVmRecordField(st.lo, "ms", pool, cfg, heap, slices)) {
							case Ok(ms): Std.string(ms.lo);
							case Err(e): "<MS:" + e + ">";
						};
					case Err(e): "<ST:" + e + ">";
				};
				var totAmt = switch (readVmRecordField(soRef, "total", pool, cfg, heap, slices)) {
					case Ok(tw):
						switch (readVmRecordField(tw.lo, "inner", pool, cfg, heap, slices)) {
							case Ok(m):
								switch (readVmRecordField(m.lo, "amount", pool, cfg, heap, slices)) {
									case Ok(a): readVmDecimalStr(a, heap);
									case Err(e): "<AMT:" + e + ">";
								};
							case Err(e): "<IN:" + e + ">";
						};
					case Err(e): "<TOT:" + e + ">";
				};
				stMs + "," + totAmt;
			} else "<NO_SO>";
			var mkExportEnum = function(variantIdx:Int, arrRef:Int):Int {
				var s = new VmL1Slots(4, cfg.config.pageSize);
				switch (heap.incRef(arrRef)) { case Ok(_): case Err(_): }
				s.pushHeapRef(arrRef);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecEnumTupleMap.execEnumNew(variantIdx, 1, s, m, heap, slices)) {
					case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); sv != null ? sv.lo : -1;
					case Err(_): -1;
				};
			};
			var dedup0Slot = dedupRef >= 0 ? switch (readVmArrayElem(dedupRef, 0, cfg, heap, slices)) { case Ok(el): el; case Err(_): mkRef(-1); } : mkRef(-1);
			var rSend = callVmFn(flatMod, "sendJson", [mkRef(sinkRef), mkRef(allocHeapString("/u", heap)), dedup0Slot], cfg, heap, hosts44);
			var rExpU = callVmFn(flatMod, "exportPublicUser", [mkRef(sinkRef), mkRef(u1Ref)], cfg, heap, hosts44);
			var iU = callVmFn(flatMod, "indexRows__PublicUser", [mkRef(dedupRef)], cfg, heap, hosts44);
			var gU = callVmFn(flatMod, "exportGridJson__PublicUser", [mkRef(sinkRef), mkRef(allocHeapString("/gu", heap)), mkRef(dedupRef)], cfg, heap, hosts44);
			var poArrRef = allocVmArray([mkRef(poRef)], cfg, heap, slices);
			var soArrRef = allocVmArray([mkRef(soRef)], cfg, heap, slices);
			var iO = callVmFn(flatMod, "indexRows__PublicOrder", [mkRef(poArrRef)], cfg, heap, hosts44);
			var gO = callVmFn(flatMod, "exportGridJson__PublicOrder", [mkRef(sinkRef), mkRef(allocHeapString("/go", heap)), mkRef(poArrRef)], cfg, heap, hosts44);
			var iS = callVmFn(flatMod, "indexRows__OrderSummary", [mkRef(soArrRef)], cfg, heap, hosts44);
			var gS = callVmFn(flatMod, "exportGridJson__OrderSummary", [mkRef(sinkRef), mkRef(allocHeapString("/gs", heap)), mkRef(soArrRef)], cfg, heap, hosts44);
			var tU = callVmFn(flatMod, "exportTableForHost", [mkRef(sinkRef), mkRef(allocHeapString("/tu", heap)), mkRef(mkExportEnum(0, dedupRef))], cfg, heap, hosts44);
			var tO = callVmFn(flatMod, "exportTableForHost", [mkRef(sinkRef), mkRef(allocHeapString("/to", heap)), mkRef(mkExportEnum(1, poArrRef))], cfg, heap, hosts44);
			var tS = callVmFn(flatMod, "exportTableForHost", [mkRef(sinkRef), mkRef(allocHeapString("/ts", heap)), mkRef(mkExportEnum(2, soArrRef))], cfg, heap, hosts44);
			var arrLenOf = function(r:Result<VmSavedSlot, String>):Int {
				return switch (r) {
					case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF): switch (heap.getMeta16(s.lo)) { case Ok(n): n; case Err(_): -1; };
					case _: -1;
				};
			};
			var isOk44 = function(r:Result<VmSavedSlot, String>):Bool {
				return switch (r) {
					case Ok(s): readEnumTagSafe(s, heap) == 0;
					case Err(_): false;
				};
			};
			var okTag = (isOk44(rSend) && isOk44(rExpU) && isOk44(gU) && isOk44(gO) && isOk44(gS) && isOk44(tU) && isOk44(tO) && isOk44(tS)) ? "Ok" : "Err";
			var mkOkStr44 = function(r:Result<VmSavedSlot, String>):String {
				return switch (r) {
					case Ok(s) if (readEnumTagSafe(s, heap) == 0):
						switch (readEnumPayload0(s, heap)) {
							case Ok(ps) if (ps.tag == VmMemory.TAG_HEAP_REF): readHeapString(ps.lo, heap);
							case Ok(ps): "<P_TAG:" + ps.tag + ">";
							case Err(pe): "<P_ERR:" + pe + ">";
						};
					case Ok(s): "<ENUM_TAG:" + readEnumTagSafe(s, heap) + ">";
					case Err(e): "<VM_ERR:" + e + ">";
				};
			};
			var curUsdSlot = {
				var cs = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				var cm = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				switch (beep.VmExecEnumTupleMap.execEnumNew(0, 0, cs, cm, heap, slices)) {
					case Ok(_): var sv = beep.VmExecCallFrame.popSaved(cs); sv != null ? sv : mkI32(0);
					case Err(_): mkI32(0);
				};
			};
			var durRef = allocVmRecord(["ms"], [mkI64(45)], pool, cfg, heap, slices);
			var instRef = allocVmRecord(["unixMs"], [mkI64(100)], pool, cfg, heap, slices);
			var monRef = allocVmRecord(["amount", "currency"], [mkRef(allocVmDecimal("10.00", heap)), curUsdSlot], pool, cfg, heap, slices);
			var mwRef = allocVmRecord(["inner"], [mkRef(monRef)], pool, cfg, heap, slices);
			var feeRef = allocVmRecord(["amount", "currency", "basisPoints"], [mkRef(allocVmDecimal("1.50", heap)), curUsdSlot, mkI32(150)], pool, cfg, heap, slices);
			var normRef = allocVmRecord(["raw"], [mkRef(allocHeapString(" Alice@Example.com ", heap))], pool, cfg, heap, slices);
			var iInt = mkOkStr44(callVmFn(flatMod, "Impl_Int_Codec_0.encodeJson", [mkI32(42)], cfg, heap, hosts44));
			var iI64 = mkOkStr44(callVmFn(flatMod, "Impl_Int64_Codec_1.encodeJson", [mkI64(7)], cfg, heap, hosts44));
			var iStr = mkOkStr44(callVmFn(flatMod, "Impl_String_Codec_2.encodeJson", [mkRef(allocHeapString("hi", heap))], cfg, heap, hosts44));
			var boolSlot44:VmSavedSlot = { tag: VmMemory.TAG_BOOL, lo: 1, hi: 0, f64: 0.0 };
			var iBool = mkOkStr44(callVmFn(flatMod, "Impl_Bool_Codec_3.encodeJson", [boolSlot44], cfg, heap, hosts44));
			var iDec = mkOkStr44(callVmFn(flatMod, "Impl_Decimal_Codec_4.encodeJson", [mkRef(allocVmDecimal("1.25", heap))], cfg, heap, hosts44));
			var iCur = mkOkStr44(callVmFn(flatMod, "Impl_Currency_Codec_5.encodeJson", [curUsdSlot], cfg, heap, hosts44));
			var iDur = mkOkStr44(callVmFn(flatMod, "Impl_Duration_Codec_8.encodeJson", [mkRef(durRef)], cfg, heap, hosts44));
			var iInst = mkOkStr44(callVmFn(flatMod, "Impl_Instant_Codec_9.encodeJson", [mkRef(instRef)], cfg, heap, hosts44));
			var iMw = mkOkStr44(callVmFn(flatMod, "Impl_MoneyWire_Codec_10.encodeJson", [mkRef(mwRef)], cfg, heap, hosts44));
			var iFee = mkOkStr44(callVmFn(flatMod, "Impl_Fee_Codec_11.encodeJson", [mkRef(feeRef)], cfg, heap, hosts44));
			var iMon = mkOkStr44(callVmFn(flatMod, "Impl_Money_Codec_12.encodeJson", [mkRef(monRef)], cfg, heap, hosts44));
			var iCk = switch (callVmFn(flatMod, "Impl_NormalizedEmail_CanonicalKey_13.canonicalKey", [mkRef(normRef)], cfg, heap, hosts44)) {
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF): readHeapString(s.lo, heap);
				case Ok(s): "<TAG:" + s.tag + ">";
				case Err(e): "<VM_ERR:" + e + ">";
			};
			var implOk44 = (iInt == "42" && iI64 == "\"7\"" && iStr == "\"hi\"" && iBool == "true" && iDec == "\"1.25\"" && iCur == "\"USD\"" && iDur == "45" && iInst == "\"100\"" && iMw == "\"10.00 USD\"" && iFee == "{\"amount\":\"1.50\",\"bps\":150}" && iMon == "{\"amount\":\"10.00\"}" && iCk == "alice@example.com") ? "Ok" : "Err";
			var out44 = "esc=" + escStr + ";dedup=" + dedupLen + ";po=" + poId + ";so=" + soStr + ";idx=" + arrLenOf(iU) + "," + arrLenOf(iO) + "," + arrLenOf(iS) + ";ok=" + okTag + ";sent=" + sent44.length + ";impl=" + implOk44;
			var exp44 = "esc=\"a\"b\\c\";dedup=3;po=o1;so=45,11.50;idx=3,1,1;ok=Ok;sent=8;impl=Ok";
			Console.log("VM_44=" + out44);
			if (out44 != exp44) {
				Console.log("FAIL " + fname + " [vm]: expected " + exp44 + ", got " + out44);
				Console.log("  impl detail: int=" + iInt + " i64=" + iI64 + " str=" + iStr + " bool=" + iBool + " dec=" + iDec + " cur=" + iCur + " dur=" + iDur + " inst=" + iInst + " mw=" + iMw + " fee=" + iFee + " mon=" + iMon + " ck=" + iCk);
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
				return switch (beep.VmExecEnumTupleMap.execEnumNew(0, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
					case Err(_): { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
				};
			};
			var mkErr47 = function(code:Int, h:Null<VmSlabHeap>):VmSavedSlot {
				var hs = h != null ? h : heap;
				var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				s.pushI32(code);
				var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				return switch (beep.VmExecEnumTupleMap.execEnumNew(1, 1, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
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
			regAll47(["parseJsonStrict", "EnumRecord.parseJsonStrict", "std.EnumRecord.parseJsonStrict", "std.json.parseJsonStrict"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var raw = args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[0].lo, hs) : "";
				if (raw.length == 0 || raw.indexOf("{bad") >= 0) {
					return Ok(mkErr47(0, hs));
				}
				return Ok(mkOk47(mkRef(allocHeapString(raw, hs)), hs));
			});
			regAll47(["decodeAs", "EnumRecord.decodeAs", "std.EnumRecord.decodeAs", "std.json.decodeAs"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkErr47(0, hs));
			});
			regAll47(["message", "JsonError.message"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkRef(allocHeapString("invalid json", hs)));
			});
			regAll47(["mapErr"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length > 0) {
					if (args[0].tag == VmMemory.TAG_HEAP_REF) switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					return Ok(args[0]);
				}
				return Ok(mkErr47(0, hs));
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
				if (args.length == 0 || args[0].lo < 0) return Ok(mkErr47(1, h));
				return Ok(mkOk47(mkI32(args[0].lo), h));
			});
			regAll47(["Option.okOr", "okOr"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 1 && args[0].tag != VmMemory.TAG_OPTION_NONE) {
					var payload = args[0];
					if (payload.tag == VmMemory.TAG_HEAP_REF) {
						var ot = switch (hs.getObjTag(payload.lo)) { case Ok(t): t; case Err(_): -1; };
						if (ot == VmSlabHeap.OBJ_VARIANT && readEnumTagSafe(payload, hs) == 1) {
							switch (readEnumPayload0(payload, hs)) {
								case Ok(inner): payload = inner;
								case Err(_):
							}
						}
					}
					var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					if (payload.tag == VmMemory.TAG_HEAP_REF) {
						switch (hs.incRef(payload.lo)) { case Ok(_): case Err(_): }
					}
					s.pushRaw(payload.tag, payload.lo, payload.hi, payload.f64);
					var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecEnumTupleMap.execEnumNew(0, 1, s, m, hs, slices)) {
						case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); Ok(sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						case Err(_): Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
					};
				}
				if (args.length >= 2) {
					if (args[1].tag == VmMemory.TAG_HEAP_REF) switch (hs.incRef(args[1].lo)) { case Ok(_): case Err(_): }
					var s2 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					s2.pushRaw(args[1].tag, args[1].lo, args[1].hi, args[1].f64);
					var m2 = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecEnumTupleMap.execEnumNew(1, 1, s2, m2, hs, slices)) {
						case Ok(_): var sv2 = beep.VmExecCallFrame.popSaved(s2); Ok(sv2 != null ? sv2 : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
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
			var readVmBytes47 = function(slot:VmSavedSlot, h:VmSlabHeap):Bytes {
				if (slot.tag != VmMemory.TAG_HEAP_REF) return Bytes.alloc(0);
				var blen = switch (h.readPayloadI32LE(slot.lo, 0)) { case Ok(n): n; case Err(_): 0; };
				if (blen <= 0) return Bytes.alloc(0);
				return switch (h.readPayloadBytes(slot.lo, 4, blen)) {
					case Ok(b): b;
					case Err(_): Bytes.alloc(0);
				};
			};
			var allocVmBytesH47 = function(bs:Bytes, h:VmSlabHeap):Int {
				var p = Bytes.alloc(4 + bs.length);
				p.set(0, bs.length & 0xFF);
				p.set(1, (bs.length >> 8) & 0xFF);
				p.set(2, (bs.length >> 16) & 0xFF);
				p.set(3, (bs.length >> 24) & 0xFF);
				if (bs.length > 0) p.blit(4, bs, 0, bs.length);
				return switch (h.alloc(VmSlabHeap.OBJ_BYTES, p.length, 0, 0)) {
					case Ok(r):
						h.writePayloadBytes(r, 0, p, 0, p.length);
						r;
					case Err(_): -1;
				};
			};
			var sha16Parts47 = function(parts:Array<Bytes>):Bytes {
				var buf = new BytesBuffer();
				var pi = 0;
				while (pi < parts.length) {
					buf.add(parts[pi]);
					pi = pi + 1;
				}
				var full = Sha256.make(buf.getBytes());
				var out = Bytes.alloc(16);
				out.blit(0, full, 0, 16);
				return out;
			};
			regAll47(["sliceView", "Bytes.sliceView", "std.Bytes.sliceView"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 3) return Ok(mkRef(allocVmBytesH47(Bytes.alloc(0), hs)));
				var src = readVmBytes47(args[0], hs);
				var start = args[1].lo;
				var len = args[2].lo;
				if (start < 0 || len <= 0 || start >= src.length) return Ok(mkRef(allocVmBytesH47(Bytes.alloc(0), hs)));
				var actual = start + len > src.length ? src.length - start : len;
				var sliced = Bytes.alloc(actual);
				sliced.blit(0, src, start, actual);
				return Ok(mkRef(allocVmBytesH47(sliced, hs)));
			});
			regAll47(["sha256First16", "std.crypto.sha256First16", "BeepCrypto.sha256First16", "std.crypto.BeepCrypto.sha256First16"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var base = args.length >= 2 && args[0].tag == VmMemory.TAG_UNIT ? 1 : 0;
				var a = args.length > base ? readVmBytes47(args[base], hs) : Bytes.alloc(0);
				return Ok(mkRef(allocVmBytesH47(sha16Parts47([a]), hs)));
			});
			regAll47(["sha256First16Pair", "std.crypto.sha256First16Pair", "BeepCrypto.sha256First16Pair", "std.crypto.BeepCrypto.sha256First16Pair"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var base = args.length >= 3 && args[0].tag == VmMemory.TAG_UNIT ? 1 : 0;
				var a = args.length > base ? readVmBytes47(args[base], hs) : Bytes.alloc(0);
				var b = args.length > base + 1 ? readVmBytes47(args[base + 1], hs) : Bytes.alloc(0);
				return Ok(mkRef(allocVmBytesH47(sha16Parts47([a, b]), hs)));
			});
			regAll47(["sha256First16Triple", "std.crypto.sha256First16Triple", "BeepCrypto.sha256First16Triple", "std.crypto.BeepCrypto.sha256First16Triple"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var base = args.length >= 4 && args[0].tag == VmMemory.TAG_UNIT ? 1 : 0;
				var a = args.length > base ? readVmBytes47(args[base], hs) : Bytes.alloc(0);
				var b = args.length > base + 1 ? readVmBytes47(args[base + 1], hs) : Bytes.alloc(0);
				var c = args.length > base + 2 ? readVmBytes47(args[base + 2], hs) : Bytes.alloc(0);
				return Ok(mkRef(allocVmBytesH47(sha16Parts47([a, b, c]), hs)));
			});
			regAll47(["toLowerAscii", "String.toLowerAscii"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var s = args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[0].lo, hs) : "";
				return Ok(mkRef(allocHeapString(s.toLowerCase(), hs)));
			});
			regAll47(["monotonic", "Clock.monotonic"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkRef(allocVmRecord(["ns"], [mkI64(1000)], pool, cfg, hs, slices)));
			});
			regAll47(["toString", "Path.toString"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkRef(allocHeapString("/missing.bbc", hs)));
			});
			regAll47(["read", "Fs.read"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkErr47(0, hs));
			});
			regAll47(["MutMap.new", "Map.new"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				var ms = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				var mm = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
				switch (beep.VmExecEnumTupleMap.execMapNew(0, beep.VmExecEnumTupleMap.defaultSipKey(), ms, mm, hs, slices)) {
					case Err(ae):
						return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
					case Ok(_):
				}
				var sv = beep.VmExecCallFrame.popSaved(ms);
				if (sv == null) {
					return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_STACK_UNDERFLOW, message: "MutMap.new missing result", fnIdx: 0, pc: 0, opcode: 0 });
				}
				return Ok(sv);
			});
			regAll47(["MutMap.get", "Map.get"], function(_args, _h, _m) {
				return Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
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
					switch (beep.VmExecRecordArray.execIndexGet(getSlots, hs, slices)) {
						case Err(ae): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
						case Ok(_):
					}
					var elem = beep.VmExecCallFrame.popSaved(getSlots);
					if (elem != null) {
						outSlots.pushRaw(elem.tag, elem.lo, elem.hi, elem.f64);
					}
					ei = ei + 1;
				}
				if (valSlot.tag == VmMemory.TAG_HEAP_REF) {
					switch (hs.incRef(valSlot.lo)) { case Ok(_): case Err(_): }
				}
				outSlots.pushRaw(valSlot.tag, valSlot.lo, valSlot.hi, valSlot.f64);
				switch (beep.VmExecRecordArray.execArrayNew(BbcWriter.COLL_MUT_ARRAY, curLen + 1, outSlots, m, hs, slices)) {
					case Err(ae): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
					case Ok(_):
				}
				var nextArr = beep.VmExecCallFrame.popSaved(outSlots);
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
			var u32FieldRef = allocHeapString("f", heap);
			var uOk = callVmFn(flatMod, "u32ToIndex", [mkRef(u32FieldRef), mkI32(42)], cfg, heap, hosts47);
			var uErr = callVmFn(flatMod, "u32ToIndex", [mkRef(u32FieldRef), mkI32(-1)], cfg, heap, hosts47);
			var uOkStr = switch (uOk) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF):
					switch (heap.readPayloadI32LE(s.lo, 8)) {
						case Ok(0): switch (heap.readPayloadI32LE(s.lo, 16)) { case Ok(v): Std.string(v); case Err(_): "<READ_ERR>"; };
						case Ok(_): "Err";
						case Err(_): "<TAG_ERR>";
					};
				case Ok(s): "<tag:" + s.tag + ">";
			};
			var uErrStr = switch (uErr) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF):
					switch (heap.readPayloadI32LE(s.lo, 8)) {
						case Ok(1): "Err";
						case Ok(0): "Ok";
						case Ok(t): "tag=" + t;
						case Err(_): "<TAG_ERR>";
					};
				case Ok(s): "<tag:" + s.tag + ">";
			};
			var decBad = callVmFn(flatMod, "decodePluginEvent", [mkRef(allocHeapString("{bad", heap))], cfg, heap, hosts47);
			var decBadStr = switch (decBad) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF):
					switch (heap.readPayloadI32LE(s.lo, 8)) {
						case Ok(1): "Err";
						case Ok(0): "Ok";
						case Ok(t): "tag=" + t;
						case Err(_): "<TAG_ERR>";
					};
				case Ok(s): "<tag:" + s.tag + ">";
			};
			var hex4 = function(bs:Bytes):String {
				var hexChars = "0123456789abcdef";
				var out = "";
				var hi = 0;
				while (hi < 4 && hi < bs.length) {
					var b = bs.get(hi);
					out = out + hexChars.charAt((b >> 4) & 0xF) + hexChars.charAt(b & 0xF);
					hi = hi + 1;
				}
				return out;
			};
			var extractHash4 = function(label:String, r:Result<VmSavedSlot, String>):String {
				return switch (r) {
					case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF && readEnumTagSafe(s, heap) == 0):
						switch (readEnumPayload0(s, heap)) {
							case Ok(bsSlot):
								var bs = readVmBytes47(bsSlot, heap);
								bs.length == 16 ? hex4(bs) : "len=" + bs.length;
							case Err(e):
								Console.log("VM_47 " + label + " payErr=" + e);
								"Err";
						};
					case Ok(s):
						Console.log("VM_47 " + label + " tag=" + s.tag + " enumTag=" + readEnumTagSafe(s, heap));
						"Err";
					case Err(e):
						Console.log("VM_47 " + label + " err=" + e);
						"Err";
				};
			};
			var idxOkSlot = switch (pValid) {
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF && readEnumTagSafe(s, heap) == 0):
					readEnumPayload0(s, heap);
				case _: Err("no idx");
			};
			var shSig = "Err";
			var shCnt = "Err";
			var shBody = "Err";
			switch (idxOkSlot) {
				case Ok(idxSlot):
					shSig = extractHash4("sig", callVmFn(flatMod, "computeSignatureHash", [mkRef(validRef), idxSlot], cfg, heap, hosts47));
					shCnt = extractHash4("cnt", callVmFn(flatMod, "computeContentHash", [mkRef(validRef), idxSlot], cfg, heap, hosts47));
					switch (readVmRecordField(idxSlot.lo, "body", pool, cfg, heap, slices)) {
						case Ok(bodySlot):
							shBody = extractHash4("body", callVmFn(flatMod, "computeBodyHash", [mkRef(validRef), bodySlot], cfg, heap, hosts47));
						case Err(be):
							Console.log("VM_47 body field err=" + be);
					}
				case Err(ie):
					Console.log("VM_47 idxOkSlot err=" + ie);
			}
			var pnkRef = allocVmRecord(["raw"], [mkRef(allocHeapString("DemoPlugin", heap))], pool, cfg, heap, slices);
			var ck47 = switch (callVmFn(flatMod, "Impl_PluginNameKey_CanonicalKey_0.canonicalKey", [mkRef(pnkRef)], cfg, heap, hosts47)) {
				case Ok(s) if (s.tag == VmMemory.TAG_HEAP_REF): readHeapString(s.lo, heap);
				case Ok(s):
					Console.log("VM_47 ck47 tag=" + s.tag);
					"Err";
				case Err(e):
					Console.log("VM_47 ck47 err=" + e);
					"Err";
			};
			var vmObj47 = allocVmRecord([], [], pool, cfg, heap, slices);
			var fuelObj47 = allocVmRecord(["limit"], [mkI64(100000)], pool, cfg, heap, slices);
			var fsObj47 = allocVmRecord([], [], pool, cfg, heap, slices);
			var clockObj47 = allocVmRecord([], [], pool, cfg, heap, slices);
			var pathObj47 = allocVmRecord(["raw"], [mkRef(allocHeapString("/missing.bbc", heap))], pool, cfg, heap, slices);
			var hostRes47 = callVmFn(flatMod, "PluginHost.new", [mkRef(vmObj47), mkRef(fuelObj47)], cfg, heap, hosts47);
			var findTag47 = "Err";
			var dispTag47 = "Err";
			var loadTag47 = "Err";
			var rapTag47 = "Err";
			switch (hostRes47) {
				case Ok(hostSlot):
					findTag47 = switch (callVmFn(flatMod, "PluginHost.findMeta", [hostSlot, mkRef(allocHeapString("demo", heap))], cfg, heap, hosts47)) {
						case Ok(s) if (s.tag == VmMemory.TAG_OPTION_NONE): "None";
						case Ok(s): "Some(" + s.tag + ")";
						case Err(_): "Err";
					};
					dispTag47 = switch (callVmFn(flatMod, "PluginHost.dispatchJson", [hostSlot, mkRef(clockObj47), mkRef(allocHeapString("demo", heap)), mkRef(allocHeapString("{\"tag\":\"Ping\",\"seq\":1}", heap))], cfg, heap, hosts47)) {
						case Ok(s) if (readEnumTagSafe(s, heap) == 1): "Err";
						case Ok(_): "Ok";
						case Err(_): "Trap";
					};
					loadTag47 = switch (callVmFn(flatMod, "PluginHost.loadOrReload", [hostSlot, mkRef(fsObj47), mkRef(clockObj47), mkRef(pathObj47)], cfg, heap, hosts47)) {
						case Ok(s) if (readEnumTagSafe(s, heap) == 1): "Err";
						case Ok(_): "Ok";
						case Err(_): "Trap";
					};
					rapTag47 = switch (callVmFn(flatMod, "reloadAndPing", [hostSlot, mkRef(fsObj47), mkRef(clockObj47), mkRef(pathObj47), mkRef(allocHeapString("DEMO", heap))], cfg, heap, hosts47)) {
						case Ok(s) if (readEnumTagSafe(s, heap) == 1): "Err";
						case Ok(_): "Ok";
						case Err(_): "Trap";
					};
				case Err(e):
					Console.log("VM_47 PluginHost.new err=" + e);
			}
			var expSig = hex4(sha16Parts47([Bytes.alloc(4), Bytes.alloc(4)]));
			var expCnt = hex4(sha16Parts47([Bytes.alloc(4), Bytes.alloc(4), Bytes.alloc(4)]));
			var expBody = hex4(sha16Parts47([Bytes.alloc(4)]));
			var exp47 = "valid=Ok;bad=Err;align=true,false;u32=42,Err;dec=Err;sh=" + expSig + "," + expCnt + "," + expBody + ";ck=demoplugin;host=None,Err,Err,Err";
			var out47 = "valid=" + validStr + ";bad=" + badStr + ";align=" + s1 + "," + s2 + ";u32=" + uOkStr + "," + uErrStr + ";dec=" + decBadStr + ";sh=" + shSig + "," + shCnt + "," + shBody + ";ck=" + ck47 + ";host=" + findTag47 + "," + dispTag47 + "," + loadTag47 + "," + rapTag47;
			Console.log("VM_47=" + out47);
			if (out47 != exp47) {
				Console.log("FAIL " + fname + " [vm]: expected " + exp47 + ", got " + out47);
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
						return switch (beep.VmExecEnumTupleMap.execEnumNew(1, 1, s, m, hs, slices)) {
							case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); Ok(sv != null ? sv : { tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
							case Err(_): Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
						};
					}
				}
				return Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
			});
			if (okOrId >= 0) hosts48.register(okOrId, function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF) {
					var payload = args[0];
					var ot = switch (hs.getObjTag(args[0].lo)) { case Ok(t): t; case Err(_): -1; };
					if (ot == VmSlabHeap.OBJ_VARIANT && readEnumTagSafe(args[0], hs) == 1) {
						switch (readEnumPayload0(args[0], hs)) {
							case Ok(inner): payload = inner;
							case Err(_):
						}
					}
					var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					if (payload.tag == VmMemory.TAG_HEAP_REF) switch (hs.incRef(payload.lo)) { case Ok(_): case Err(_): }
					s.pushRaw(payload.tag, payload.lo, payload.hi, payload.f64);
					var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecEnumTupleMap.execEnumNew(0, 1, s, m, hs, slices)) {
						case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); Ok(sv != null ? sv : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
						case Err(_): Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
					};
				}
				if (args.length >= 2) {
					if (args[1].tag == VmMemory.TAG_HEAP_REF) switch (hs.incRef(args[1].lo)) { case Ok(_): case Err(_): }
					var s2 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					s2.pushRaw(args[1].tag, args[1].lo, args[1].hi, args[1].f64);
					var m2 = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecEnumTupleMap.execEnumNew(1, 1, s2, m2, hs, slices)) {
						case Ok(_): var sv2 = beep.VmExecCallFrame.popSaved(s2); Ok(sv2 != null ? sv2 : { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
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
				return switch (beep.VmExecRecordArray.execArrayNew(0, parts.length, s, m, hs, slices)) {
					case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); Ok(sv != null ? sv : mkRef(-1));
					case Err(_): Ok(mkRef(-1));
				};
			});
			var refTpl = allocHeapString("/a/:x", heap);
			var refHit = allocHeapString("/a/1", heap);
			var refShort = allocHeapString("/a", heap);
			var rGet = callVmFn(flatMod, "requireSafeMethod", [mkRef(refGet)], cfg, heap, hosts48);
			var rDel = callVmFn(flatMod, "requireSafeMethod", [mkRef(refDel)], cfg, heap, hosts48);
			var rOk = callVmFn(flatMod, "parseUserOrderParams", [mkRef(refOk)], cfg, heap, hosts48);
			var rEmpty = callVmFn(flatMod, "parseUserOrderParams", [mkRef(refEmpty)], cfg, heap, hosts48);
			var rBad = callVmFn(flatMod, "parseUserOrderParams", [mkRef(refBad)], cfg, heap, hosts48);
			var rScanOk = callVmFn(flatMod, "scanRouteParams", [mkRef(refTpl), mkRef(refHit)], cfg, heap, hosts48);
			var rScanBad = callVmFn(flatMod, "scanRouteParams", [mkRef(refTpl), mkRef(refShort)], cfg, heap, hosts48);
			var rCfg = callVmFn(flatMod, "defaultServerConfig", [], cfg, heap, hosts48);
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
			var cfgTag = switch (rCfg) {
				case Err(e): "<ERR:" + e + ">";
				case Ok(s): s.tag == VmMemory.TAG_HEAP_REF ? "Ok" : "<tag:" + s.tag + ">";
			};
			// Additional VM_48 parity calls matching verify-beep-trywrites-batch2.sh
			var rowFields = ["order_id", "customer_email", "total_cents", "created_at_ms", "internal_audit_note"];
			var rowRef = allocVmRecord(rowFields, [
				mkRef(allocHeapString("o99", heap)),
				mkRef(allocHeapString("alice@example.com", heap)),
				mkI64(4200),
				mkI64(1000),
				mkRef(allocHeapString("audit", heap))
			], pool, cfg, heap, slices);
			var badRowRef = allocVmRecord(rowFields, [
				mkRef(allocHeapString("o99", heap)),
				mkRef(allocHeapString("", heap)),
				mkI64(4200),
				mkI64(1000),
				mkRef(allocHeapString("audit", heap))
			], pool, cfg, heap, slices);
			regHostAll(hosts48, pool, ["RouteIndexCache.lookupOrder", "lookupOrder"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var id = args.length >= 2 && args[1].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[1].lo, hs) : (args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[0].lo, hs) : "");
				if (id == "o99") {
					var s = new VmL1Slots(4, cfg.config.pageSize);
					switch (hs.incRef(rowRef)) { case Ok(_): case Err(_): }
					s.pushHeapRef(rowRef);
					var m = new VmSandboxMeter(VmSandboxMeter.defaultConfig(200000));
					return switch (beep.VmExecEnumTupleMap.execEnumNew(1, 1, s, m, hs, slices)) {
						case Ok(_): var sv = beep.VmExecCallFrame.popSaved(s); Ok(sv != null ? sv : { tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
						case Err(_): Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
					};
				}
				return Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
			});
			regHostAll(hosts48, pool, ["MutArray.new"], function(_args, h, _m) {
				var hs = h != null ? h : heap;
				return Ok(mkRef(allocVmArray([], cfg, hs, slices, BbcWriter.COLL_MUT_ARRAY)));
			});
			regHostAll(hosts48, pool, ["MutArray.push", "Array.push", "push"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length < 2 || args[0].tag != VmMemory.TAG_HEAP_REF) {
					return Ok({ tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 });
				}
				var curLen = switch (hs.getMeta16(args[0].lo)) { case Ok(n): n; case Err(_): 0; };
				var elems:Array<VmSavedSlot> = [];
				var ei = 0;
				while (ei < curLen) {
					switch (readVmArrayElem(args[0].lo, ei, cfg, hs, slices)) {
						case Ok(ev): elems.push(ev);
						case Err(_):
					}
					ei = ei + 1;
				}
				elems.push(args[1]);
				return Ok(mkRef(allocVmArray(elems, cfg, hs, slices, BbcWriter.COLL_MUT_ARRAY)));
			});
			regHostAll(hosts48, pool, ["MutArray.freeze", "freeze"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length > 0 && args[0].tag == VmMemory.TAG_HEAP_REF) {
					switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					return Ok(args[0]);
				}
				return Ok(mkRef(allocVmArray([], cfg, hs, slices)));
			});
			regHostAll(hosts48, pool, ["isEmpty"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				var s = args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF ? readHeapString(args[0].lo, hs) : "";
				return Ok({ tag: VmMemory.TAG_BOOL, lo: s.length == 0 ? 1 : 0, hi: 0, f64: 0.0 });
			});
			regHostAll(hosts48, pool, ["SearchableText.toSearchText", "toSearchText"], function(args, h, _m) {
				var hs = h != null ? h : heap;
				if (args.length >= 1 && args[0].tag == VmMemory.TAG_HEAP_REF) {
					switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
					return Ok(args[0]);
				}
				return Ok(mkRef(allocHeapString("", hs)));
			});
			var rMapOk = callVmFn(flatMod, "mapOrderRowToCamel", [mkRef(rowRef)], cfg, heap, hosts48);
			var rMapErr = callVmFn(flatMod, "mapOrderRowToCamel", [mkRef(badRowRef)], cfg, heap, hosts48);
			var mapStr = isOkOrErr(rMapOk) + "," + isOkOrErr(rMapErr);
			var dtoStr = switch (rMapOk) {
				case Ok(s) if (readEnumTagSafe(s, heap) == 0):
					switch (readEnumPayload0(s, heap)) {
						case Ok(camelSlot):
							switch (callVmFn(flatMod, "toPublicOrderDto", [camelSlot], cfg, heap, hosts48)) {
								case Ok(pubSlot):
									var pubId = switch (readVmRecordField(pubSlot.lo, "orderId", pool, cfg, heap, slices)) {
										case Ok(ps) if (ps.tag == VmMemory.TAG_HEAP_REF): readHeapString(ps.lo, heap);
										case _: "<ID_ERR>";
									};
									switch (callVmFn(flatMod, "extractOrderSearchFields", [pubSlot], cfg, heap, hosts48)) {
										case Ok(sfSlot):
											var sfEmail = switch (readVmRecordField(sfSlot.lo, "customerEmail", pool, cfg, heap, slices)) {
												case Ok(es) if (es.tag == VmMemory.TAG_HEAP_REF): readHeapString(es.lo, heap);
												case _: "<EM_ERR>";
											};
											switch (callVmFn(flatMod, "indexOrderSearchFields", [sfSlot], cfg, heap, hosts48)) {
												case Ok(ixRes) if (readEnumTagSafe(ixRes, heap) == 0):
													switch (readEnumPayload0(ixRes, heap)) {
														case Ok(arrSlot):
															var ixLen = switch (heap.getMeta16(arrSlot.lo)) { case Ok(n): n; case Err(_): -1; };
															pubId + "," + sfEmail + "," + ixLen;
														case Err(e): "<PAY:" + e + ">";
													};
												case Ok(_): "Err";
												case Err(e): "<IX:" + e + ">";
											};
										case Err(e): "<SF:" + e + ">";
									};
								case Err(e): "<PUB:" + e + ">";
							};
						case Err(e): "<PAY:" + e + ">";
					};
				case _: "Err";
			};
			var cacheRef = allocVmRecord([], [], pool, cfg, heap, slices);
			var lkOkIds = allocVmArray([mkRef(allocHeapString("o99", heap)), mkRef(allocHeapString("missing", heap))], cfg, heap, slices);
			var lkErrIds = allocVmArray([mkRef(allocHeapString("o99", heap)), mkRef(allocHeapString("o2", heap))], cfg, heap, slices);
			var rLkOk = callVmFn(flatMod, "lookupOrdersBounded", [mkRef(cacheRef), mkRef(lkOkIds), mkI32(4)], cfg, heap, hosts48);
			var rLkErr = callVmFn(flatMod, "lookupOrdersBounded", [mkRef(cacheRef), mkRef(lkErrIds), mkI32(1)], cfg, heap, hosts48);
			var lkOkStr = switch (rLkOk) {
				case Ok(s) if (readEnumTagSafe(s, heap) == 0):
					switch (readEnumPayload0(s, heap)) {
						case Ok(arrSlot): switch (heap.getMeta16(arrSlot.lo)) { case Ok(n): Std.string(n); case Err(_): "<LEN_ERR>"; };
						case Err(e): "<PAY:" + e + ">";
					};
				case Ok(_): "Err";
				case Err(e): "<ERR:" + e + ">";
			};
			var lkStr = lkOkStr + "," + isOkOrErr(rLkErr);
			var cfgSlot = switch (rCfg) { case Ok(s): s; case Err(_): mkRef(-1); };
			var rHOk = callVmFn(flatMod, "handleGetOrder", [mkRef(cacheRef), cfgSlot, mkRef(refGet), mkRef(refOk)], cfg, heap, hosts48);
			var rHErr = callVmFn(flatMod, "handleGetOrder", [mkRef(cacheRef), cfgSlot, mkRef(refGet), mkRef(allocHeapString("/users/u42/orders/o404", heap))], cfg, heap, hosts48);
			var hOkStr = switch (rHOk) {
				case Ok(s) if (readEnumTagSafe(s, heap) == 0):
					switch (readEnumPayload0(s, heap)) {
						case Ok(respSlot):
							var st = switch (readVmRecordField(respSlot.lo, "status", pool, cfg, heap, slices)) { case Ok(x): Std.string(x.lo); case Err(e): "<ST:" + e + ">"; };
							var pt = switch (readVmRecordField(respSlot.lo, "port", pool, cfg, heap, slices)) { case Ok(x): Std.string(x.lo); case Err(e): "<PT:" + e + ">"; };
							var tl = switch (readVmRecordField(respSlot.lo, "searchTerms", pool, cfg, heap, slices)) {
								case Ok(x) if (x.tag == VmMemory.TAG_HEAP_REF): switch (heap.getMeta16(x.lo)) { case Ok(n): Std.string(n); case Err(_): "<TL_ERR>"; };
								case _: "<TL_ERR>";
							};
							st + ":" + pt + ":" + tl;
						case Err(e): "<PAY:" + e + ">";
					};
				case Ok(_): "Err";
				case Err(e): "<ERR:" + e + ">";
			};
			var hStr = hOkStr + "," + isOkOrErr(rHErr);
			var out48 = "get=" + isOkOrErr(rGet) + ";del=" + isOkOrErr(rDel) + ";ok=" + isOkOrErr(rOk) + ";empty=" + isOkOrErr(rEmpty) + ";bad=" + isOkOrErr(rBad) + ";scanOk=" + isOkOrErr(rScanOk) + ";scanBad=" + isOkOrErr(rScanBad) + ";cfg=" + cfgTag + ";map=" + mapStr + ";dto=" + dtoStr + ";lk=" + lkStr + ";h=" + hStr;
			var exp48 = "get=Ok;del=Err;ok=Ok;empty=Err;bad=Err;scanOk=Ok;scanBad=Err;cfg=Ok;map=Ok,Err;dto=o99,alice@example.com,2;lk=1,Err;h=200:8080:2,Err";
			Console.log("VM_48=" + out48);
			if (out48 != exp48) {
				Console.log("FAIL " + fname + " [vm]: expected " + exp48 + ", got " + out48);
				return false;
			}
			return true;
		}
		return true;
	}
}

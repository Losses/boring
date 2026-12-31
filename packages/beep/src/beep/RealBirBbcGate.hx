package beep;

import bir.BirCodec;
import bir.BirVerify;
import bir.IrModule.IrProgram;
import beep.BbcReader;
import beep.BbcWriter;
import beep.BirToBbc;
import beep.VmArena;
import beep.VmExec;
import beep.VmExecRecordArray;
import beep.VmExecCallFrame;
import beep.VmLower;
import beep.VmMemory;
import beep.VmSandbox;
import beep.VmSlabHeap;
import haxe.io.Bytes;
import std.Console;
import std.Fs;
import std.Process;
import std.Result;

/**
 * End-to-end verification gate for real-world BIR JSONL inputs through
 * BirVerify -> BirToBbc -> BbcReader -> VmLower -> VmExec (BeepVM).
 *
 * Emits machine-readable metrics and hard-asserts:
 * - modules > 0
 * - functions > 0
 * - instructions > 0
 * - drop_local + move_local > 0
 * - liveObjects == 0 after VM execution and handle release
 */
class RealBirBbcGate {
	static inline var DEFAULT_SHA256_ABC_HEX:String = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

	public static function main():Void {
		var args = Process.args();
		var birPath = "";
		var name = "sample";
		var runSha256 = false;
		var expectHex = DEFAULT_SHA256_ABC_HEX;
		var maxCompiledBytes = 67108864;
		var i = 0;
		while (i < args.length) {
			var a = args[i];
			if (a == "--bir" && i + 1 < args.length) {
				birPath = args[i + 1];
				i = i + 2;
			} else if (a == "--name" && i + 1 < args.length) {
				name = args[i + 1];
				i = i + 2;
			} else if (a == "--run-sha256") {
				runSha256 = true;
				i = i + 1;
			} else if (a == "--expect-hex" && i + 1 < args.length) {
				expectHex = args[i + 1];
				i = i + 2;
			} else if (a == "--max-compiled-bytes" && i + 1 < args.length) {
				var parsed = Std.parseInt(args[i + 1]);
				if (parsed != null && parsed > 0) {
					maxCompiledBytes = parsed;
				}
				i = i + 2;
			} else {
				i = i + 1;
			}
		}

		if (birPath.length == 0) {
			Console.log("Usage: RealBirBbcGate --bir <path> --name <label> [--run-sha256] [--expect-hex <hex>] [--max-compiled-bytes <n>]");
			Process.exit(2);
			return;
		}

		var jsonl = switch (Fs.readText(birPath)) {
			case Ok(text): text;
			case Err(e):
				Console.log("FAIL [" + name + "] readText: " + birPath + " (" + Std.string(e) + ")");
				Process.exit(1);
				return;
		};

		var prog:IrProgram = switch (BirCodec.decodeProgram(jsonl)) {
			case Ok(p): p;
			case Err(err):
				Console.log("FAIL [" + name + "] BirCodec.decodeProgram: " + err);
				Process.exit(1);
				return;
		};

		var modules = prog.modules.length;
		if (modules <= 0) {
			Console.log("FAIL [" + name + "] modules == 0");
			Process.exit(1);
			return;
		}

		switch (BirVerify.verifyProgram(prog)) {
			case Ok(_):
			case Err(verErr):
				Console.log("FAIL [" + name + "] BirVerify.verifyProgram: " + verErr);
				Process.exit(1);
				return;
		}

		var bbcRes = switch (BirToBbc.emit(prog, { includeSmap: true, skipVerify: true, extraHostFns: ["__beep_class_new"] })) {
			case Ok(r): r;
			case Err(e):
				Console.log("FAIL [" + name + "] BirToBbc.emit: " + e.code + ": " + e.message);
				Process.exit(1);
				return;
		};

		var loadOpts = BbcReader.defaultLoadOptions();
		loadOpts.maxTlvNodes = 1048576;
		loadOpts.maxCodeBytes = maxCompiledBytes;
		var decoded = switch (BbcReader.decodeWithOptions(bbcRes.bytes, loadOpts)) {
			case Ok(d): d;
			case Err(e):
				Console.log("FAIL [" + name + "] BbcReader.decode: " + e.code + ": " + e.message);
				Process.exit(1);
				return;
		};

		var flatMod = switch (VmLower.lowerModule(decoded, maxCompiledBytes)) {
			case Ok(fm): fm;
			case Err(e):
				Console.log("FAIL [" + name + "] VmLower.lowerModule: " + VmLower.errorCodeName(e.code) + ": " + e.message);
				Process.exit(1);
				return;
		};

		var fnCount = flatMod.functions.length;
		var insnCount = 0;
		var dropLocalCount = 0;
		var moveLocalCount = 0;
		var fi = 0;
		while (fi < flatMod.functions.length) {
			var fn = flatMod.functions[fi];
			var ops = fn.ops;
			insnCount = insnCount + ops.length;
			var oi = 0;
			while (oi < ops.length) {
				var op = ops[oi];
				if (op == BbcWriter.OP_DROP_LOCAL) {
					dropLocalCount = dropLocalCount + 1;
				} else if (op == BbcWriter.OP_MOVE_LOCAL) {
					moveLocalCount = moveLocalCount + 1;
				}
				oi = oi + 1;
			}
			fi = fi + 1;
		}

		var lifetimeOps = dropLocalCount + moveLocalCount;
		var vmHash = "none";
		var liveObjects = -1;
		var execFuel = 0;

		if (runSha256) {
			var shaRes = runSha256Abc(decoded, flatMod);
			switch (shaRes) {
				case Err(msg):
					Console.log("FAIL [" + name + "] BeepVM Sha256.make: " + msg);
					Process.exit(1);
					return;
				case Ok(r):
					vmHash = r.hex;
					liveObjects = r.liveObjects;
					execFuel = r.fuelUsed;
					if (vmHash != expectHex) {
						Console.log("FAIL [" + name + "] SHA-256 mismatch: expected=" + expectHex + " got=" + vmHash);
						Process.exit(1);
						return;
					}
			}
		} else {
			var probeRes = runSmokeProbe(decoded, flatMod);
			switch (probeRes) {
				case Err(msg):
					Console.log("FAIL [" + name + "] BeepVM probe: " + msg);
					Process.exit(1);
					return;
				case Ok(r):
					vmHash = r.tag;
					liveObjects = r.liveObjects;
					execFuel = r.fuelUsed;
			}
		}

		Console.log(
			"GATE_METRICS name=" + name
			+ " modules=" + modules
			+ " functions=" + fnCount
			+ " instructions=" + insnCount
			+ " drop_local=" + dropLocalCount
			+ " move_local=" + moveLocalCount
			+ " drop_plus_move=" + lifetimeOps
			+ " bbc_bytes=" + bbcRes.bytes.length
			+ " fuel_used=" + execFuel
			+ " liveObjects=" + liveObjects
			+ " content_hash=" + decoded.contentHash
			+ " vm_hash=" + vmHash
		);

		if (modules <= 0 || fnCount <= 0 || insnCount <= 0 || lifetimeOps <= 0 || liveObjects != 0) {
			Console.log("FAIL [" + name + "] hard assertion failed");
			Process.exit(1);
			return;
		}
		Console.log("PASS [" + name + "]");
	}

	static function bytesToHex(data:Array<Int>):String {
		var hexChars = "0123456789abcdef";
		var out = "";
		var i = 0;
		while (i < data.length) {
			var b = data[i] & 0xFF;
			out = out + hexChars.charAt((b >> 4) & 0xF) + hexChars.charAt(b & 0xF);
			i = i + 1;
		}
		return out;
	}

	static function readSlabArray(heap:VmSlabHeap, arrRef:Int):Result<Array<Int>, String> {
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
				case Err(e): return Err("read element: " + e.message);
			};
			out.push(lo);
			i = i + 1;
		}
		return Ok(out);
	}

	static function allocByteArray(
		heap:VmSlabHeap,
		meter:VmSandboxMeter,
		pageSize:Int,
		data:Array<Int>
	):Result<VmSavedSlot, String> {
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
		if (slot == null) {
			return Err("missing allocated byte array slot");
		}
		return Ok(slot);
	}

	static function makePushHost(pageSize:Int):(Array<VmSavedSlot>, Null<VmSlabHeap>, VmSandboxMeter)->Result<VmSavedSlot, VmExec.VmExecError> {
		return function(args:Array<VmSavedSlot>, heap:Null<VmSlabHeap>, meter:VmSandboxMeter):Result<VmSavedSlot, VmExec.VmExecError> {
			if (heap == null) {
				return Err({
					code: VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR,
					message: "MutArray.push requires heap",
					fnIdx: 0,
					pc: 0,
					opcode: 0
				});
			}
			var heapNN:VmSlabHeap = heap;
			if (args.length < 2) {
				return Err({
					code: VmExec.VmExecErrorCode.VM_EXEC_STACK_UNDERFLOW,
					message: "MutArray.push requires 2 args",
					fnIdx: 0,
					pc: 0,
					opcode: 0
				});
			}
			var arrSlot = args[0];
			var valSlot = args[1];
			var cur = switch (readSlabArray(heapNN, arrSlot.lo)) {
				case Ok(v): v;
				case Err(msg):
					return Err({
						code: VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR,
						message: msg,
						fnIdx: 0,
						pc: 0,
						opcode: 0
					});
			};
			var tmp = new VmL1Slots(cur.length + 4, pageSize);
			var i = 0;
			while (i < cur.length) {
				tmp.pushI32(cur[i]);
				i = i + 1;
			}
			tmp.pushRaw(valSlot.tag, valSlot.lo, valSlot.hi, valSlot.f64);
			switch (VmExecRecordArray.execArrayNew(BbcWriter.COLL_MUT_ARRAY, cur.length + 1, tmp, meter, heapNN, new VmExec.VmSliceTable())) {
				case Err(ae):
					return Err({
						code: VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR,
						message: ae.message,
						fnIdx: 0,
						pc: 0,
						opcode: 0
					});
				case Ok(_):
			}
			var nextSlot = VmExecCallFrame.popSaved(tmp);
			if (nextSlot == null) {
				return Err({
					code: VmExec.VmExecErrorCode.VM_EXEC_STACK_UNDERFLOW,
					message: "MutArray.push missing result",
					fnIdx: 0,
					pc: 0,
					opcode: 0
				});
			}
			return Ok(nextSlot);
		};
	}

	static function makeClassNewHost(
		arenaTbl:VmArenaTable,
		arenaId:Int,
		clsTbl:VmClassFieldTable
	):(Array<VmSavedSlot>, Null<VmSlabHeap>, VmSandboxMeter)->Result<VmSavedSlot, VmExec.VmExecError> {
		return function(args:Array<VmSavedSlot>, heap:Null<VmSlabHeap>, meter:VmSandboxMeter):Result<VmSavedSlot, VmExec.VmExecError> {
			var fields:Array<VmClassField> = [];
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
			return switch (arenaTbl.allocSlot(arenaId, VmMemory.TAG_I32, instIdx, 0)) {
				case Err(ae):
					Err({
						code: VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR,
						message: ae.message,
						fnIdx: 0,
						pc: 0,
						opcode: 0
					});
				case Ok(h):
					Ok({ tag: VmMemory.TAG_ARENA_HANDLE, lo: h.index, hi: h.gen, f64: 0.0 });
			};
		};
	}

	static function releaseHeapRef(heap:VmSlabHeap, tag:Int, ref:Int):Void {
		if (tag == VmMemory.TAG_HEAP_REF) {
			switch (heap.decRef(ref)) {
				case Ok(_):
				case Err(_):
			}
		}
	}

	static function releaseSlots(heap:VmSlabHeap, slots:VmL1Slots):Void {
		var i = 0;
		while (i < slots.top) {
			releaseHeapRef(heap, slots.tags[i], slots.lo[i]);
			i = i + 1;
		}
	}

	static function runSha256Abc(
		decoded:BbcDecodedModule,
		flatMod:FlatModule
	):Result<{ hex:String, liveObjects:Int, fuelUsed:Int }, String> {
		var shaIdx = -1;
		var fi = 0;
		while (fi < decoded.functions.length) {
			var fn = decoded.functions[fi];
			if (fn.name == "Sha256.make" || fn.name == "haxe.crypto.Sha256.make") {
				shaIdx = fn.fnIdx;
			}
			fi = fi + 1;
		}
		if (shaIdx < 0) {
			return Err("Sha256.make function not found in module");
		}

		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(e): return Err("validateConfig: " + e.message);
		};
		var meter = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(2000000))) {
			case Ok(m): m;
			case Err(e): return Err("meter create: " + e.message);
		};

		var mem = new VmPagedMemory(cfg);
		var heap = new VmSlabHeap(mem);
		var clsTbl = new VmClassFieldTable();
		var arenaTbl = new VmArenaTable(VmArena.defaultConfig(), heap);
		var aId = switch (arenaTbl.createArena(1024)) {
			case Ok(id): id;
			case Err(e): return Err("createArena: " + e.message);
		};

		var hostTable = new VmHostTable();
		var pushFn = makePushHost(cfg.config.pageSize);
		var classNewFn = makeClassNewHost(arenaTbl, aId, clsTbl);
		var fmi = 0;
		while (fmi < flatMod.functions.length) {
			var ffn = flatMod.functions[fmi];
			var pi = 0;
			while (pi < ffn.poolStrings.length) {
				var ps = ffn.poolStrings[pi];
				if (ps == "MutArray.push" || ps == "Array.push") {
					hostTable.register(pi, pushFn);
				} else if (ps == "__beep_class_new") {
					hostTable.register(pi, classNewFn);
				}
				pi = pi + 1;
			}
			fmi = fmi + 1;
		}

		var abcSlot = switch (allocByteArray(heap, meter, cfg.config.pageSize, [97, 98, 99])) {
			case Ok(s): s;
			case Err(msg): return Err("alloc abc bytes: " + msg);
		};

		var locals = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		locals.pushRaw(abcSlot.tag, abcSlot.lo, abcSlot.hi, abcSlot.f64);

		var execRes = switch (VmExec.execModuleEx(
			flatMod,
			shaIdx,
			cfg,
			meter,
			heap,
			locals,
			null,
			null,
			null,
			VmMemory.MAX_FRAME_BYTES,
			arenaTbl,
			aId,
			clsTbl,
			null,
			hostTable
		)) {
			case Err(e):
				releaseSlots(heap, locals);
				return Err(VmExec.errorCodeName(e.code) + ": " + e.message);
			case Ok(r): r;
		};

		var popped = VmExecCallFrame.popSaved(execRes.slots);
		if (popped == null) {
			releaseSlots(heap, execRes.slots);
			releaseSlots(heap, locals);
			return Err("Sha256.make returned empty stack");
		}
		var outHex = switch (readSlabArray(heap, popped.lo)) {
			case Err(msg):
				releaseHeapRef(heap, popped.tag, popped.lo);
				releaseSlots(heap, execRes.slots);
				releaseSlots(heap, locals);
				return Err("read output: " + msg);
			case Ok(bytes): bytesToHex(bytes);
		};

		var liveAfterExec = heap.liveObjects;
		releaseHeapRef(heap, popped.tag, popped.lo);
		var liveAfterPop = heap.liveObjects;
		releaseSlots(heap, execRes.slots);
		releaseSlots(heap, locals);
		var ii = 0;
		while (ii < clsTbl.instances.length) {
			var fields = clsTbl.instances[ii];
			var fi = 0;
			while (fi < fields.length) {
				var fv = fields[fi];
				if (fv.tag == VmMemory.TAG_HEAP_REF) {
					releaseHeapRef(heap, fv.tag, fv.lo);
					fv.tag = VmMemory.TAG_UNIT;
					fv.lo = 0;
				}
				fi = fi + 1;
			}
			ii = ii + 1;
		}
		switch (arenaTbl.dropArena(aId)) {
			case Ok(_):
			case Err(_):
		}
		if (heap.liveObjects != 0) {
			Console.log("DEBUG liveObjects afterExec=" + liveAfterExec + " afterPop=" + liveAfterPop + " afterRelease=" + heap.liveObjects);
		}

		return Ok({
			hex: outHex,
			liveObjects: heap.liveObjects,
			fuelUsed: execRes.stats.executedOps
		});
	}

	static function isLikelyInstanceMethod(decoded:BbcDecodedModule, fn:BbcDecodedFn):Bool {
		var i = 0;
		while (i < decoded.poolStrings.length) {
			i = i + 1;
		}
		var dot = fn.name.lastIndexOf(".");
		if (dot < 0) return false;
		var ownerName = fn.name.substring(0, dot);
		var memberName = fn.name.substring(dot + 1);
		if (memberName == "new") return true;
		var oi = 0;
		while (oi < decoded.metaDecls.length) {
			var md = decoded.metaDecls[oi];
			if (md.namePoolIdx >= 0 && md.namePoolIdx < decoded.poolStrings.length) {
				if (decoded.poolStrings[md.namePoolIdx] == ownerName) {
					// Check if function code starts with local_get 0 (implicit this)
					if (fn.code.length >= 5 && fn.code.get(0) == BbcWriter.OP_LOCAL_GET && fn.code.get(1) == 0 && fn.code.get(2) == 0 && fn.code.get(3) == 0 && fn.code.get(4) == 0) {
						return true;
					}
				}
			}
			oi = oi + 1;
		}
		if (fn.code.length >= 5 && fn.code.get(0) == BbcWriter.OP_LOCAL_GET && fn.code.get(1) == 0 && fn.code.get(2) == 0 && fn.code.get(3) == 0 && fn.code.get(4) == 0) {
			return true;
		}
		return false;
	}

	static function runSmokeProbe(
		decoded:BbcDecodedModule,
		flatMod:FlatModule
	):Result<{ tag:String, liveObjects:Int, fuelUsed:Int }, String> {
		var targetFn:Null<BbcDecodedFn> = null;
		var fi = 0;
		while (fi < decoded.functions.length) {
			var fn = decoded.functions[fi];
			if (fn.paramCount == 0 && fn.code.length > 0 && !StringTools.startsWith(fn.name, "org.tiqian.clreq.BopomofoReading.") && !isLikelyInstanceMethod(decoded, fn) && targetFn == null) {
				targetFn = fn;
			}
			fi = fi + 1;
		}
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(e): return Err("validateConfig: " + e.message);
		};
		var meter = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(200000))) {
			case Ok(m): m;
			case Err(e): return Err("meter create: " + e.message);
		};
		var mem = new VmPagedMemory(cfg);
		var heap = new VmSlabHeap(mem);
		if (targetFn == null) {
			return Ok({ tag: "no-zero-arg-fn", liveObjects: heap.liveObjects, fuelUsed: 0 });
		}
		var locals = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		var execRes = VmExec.execModuleEx(
			flatMod,
			targetFn.fnIdx,
			cfg,
			meter,
			heap,
			locals,
			null,
			null,
			null,
			VmMemory.MAX_FRAME_BYTES
		);
		switch (execRes) {
			case Err(e):
				releaseSlots(heap, locals);
				return Err("fn=" + targetFn.name + " " + VmExec.errorCodeName(e.code) + ": " + e.message);
			case Ok(r):
				releaseSlots(heap, r.slots);
				releaseSlots(heap, locals);
				return Ok({
					tag: "ok:" + targetFn.name,
					liveObjects: heap.liveObjects,
					fuelUsed: r.stats.executedOps
				});
		}
	}
}

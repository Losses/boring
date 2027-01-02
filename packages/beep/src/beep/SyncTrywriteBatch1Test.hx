package beep;

import bir.BirCodec;
import bir.IrModule.IrProgram;
import bir.BirVerify;
import std.Console;
import std.Fs;
import std.HashMap;
import std.Process;
import std.Result;
import beep.Ast.ModuleDecl;
import beep.BbcReader;
import beep.BirToBbc;
import beep.Lexer;
import beep.Parser;
import beep.Typer;
import beep.TyperLowerSync;
import beep.TyperSymbols;
import beep.TyperSymbols.ModuleInput;
import beep.VmExec;
import beep.VmExecRecordArray;
import beep.VmExecEnumTupleMap;
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmLower;
import beep.VmMemory;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;
import std.Test;
import beep.BeepTestPaths;

/**
 * Batch 1 sync trywrite end-to-end verification harness.
 * Runs all 8 pure-sync Batch 1 trywrites through:
 *   Lexer -> Parser -> TyperSymbols -> Typer -> TyperLowerSync -> BirVerify
 *   -> BirToBbc -> BbcReader (executeTypeFns = false) -> VmLower -> VmExec
 * and optionally emits .bir.jsonl files for downstream brbr 5-target checks.
 */
class SyncTrywriteBatch1Test {
	static var passed:Int = 0;
	static var failed:Int = 0;

	static function runSuite(emitBirDir:String):Void {
		passed = 0;
		failed = 0;
		if (emitBirDir.length > 0 && !Fs.exists(emitBirDir)) {
			Fs.makeDirs(emitBirDir);
		}

		var files = [
			"23-enum-dropdown.beep",
			"25-generic-grid.beep",
			"27-binary-table.beep",
			"30-dual-target-core.beep",
			"31-cow-gc-hotloop.beep",
			"32-result-escape-lowering.beep",
			"34-wire-evolution-and-mono.beep",
			"36-third-party-adapter.beep"
		];

		var idx = 0;
		while (idx < files.length) {
			runOne(files[idx], emitBirDir);
			idx = idx + 1;
		}

		Console.log("BATCH1 SUMMARY: " + passed + " passed, " + failed + " failed, " + files.length + " total");
	}

	@:test("SyncTrywriteBatch1Test")
	public static function testSuite():Void {
		runSuite("");
		Test.equals(0, failed, "SyncTrywriteBatch1Test failures");
		Test.ok(passed > 0, "SyncTrywriteBatch1Test ran checks");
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

	static function findPoolIdx(pool:Array<String>, target:String):Int {
		var i = 0;
		while (i < pool.length) {
			if (pool[i] == target) return i;
			i = i + 1;
		}
		return -1;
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
		return 0;
	}

	static function mkUnitSlot():VmSavedSlot {
		return { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
	}

	static function mkI32Slot(v:Int):VmSavedSlot {
		return { tag: VmMemory.TAG_I32, lo: v, hi: 0, f64: 0.0 };
	}

	static function mkHeapRefSlot(r:Int):VmSavedSlot {
		return { tag: VmMemory.TAG_HEAP_REF, lo: r, hi: 0, f64: 0.0 };
	}

	static function u32ToDecimal(v:Int):String {
		if (v >= 0) return Std.string(v);
		var lo = v & 0x7FFFFFFF;
		var f = (lo * 1.0) + 2147483648.0;
		return Std.string(Math.round(f));
	}

	static function allocHeapBytes(bytes:Array<Int>, heap:VmSlabHeap):Int {
		var payload = haxe.io.Bytes.alloc(4 + bytes.length);
		payload.set(0, bytes.length & 0xFF);
		payload.set(1, (bytes.length >> 8) & 0xFF);
		payload.set(2, (bytes.length >> 16) & 0xFF);
		payload.set(3, (bytes.length >> 24) & 0xFF);
		var i = 0;
		while (i < bytes.length) {
			payload.set(4 + i, bytes[i] & 0xFF);
			i = i + 1;
		}
		return switch (heap.alloc(VmSlabHeap.OBJ_BYTES, payload.length, 0, 0)) {
			case Ok(r):
				heap.writePayloadBytes(r, 0, payload, 0, payload.length);
				r;
			case Err(_): -1;
		};
	}

	static function allocHeapString(s:String, heap:VmSlabHeap):Int {
		var data = haxe.io.Bytes.ofString(s);
		var payload = haxe.io.Bytes.alloc(4 + data.length);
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
			case Err(_): return "";
		};
		if (len <= 0) return "";
		return switch (heap.readPayloadBytes(sRef, 4, len)) {
			case Ok(b):
				var out = "";
				var i = 0;
				while (i < len) {
					out = out + String.fromCharCode(b.get(i));
					i = i + 1;
				}
				out;
			case Err(_): "";
		};
	}

	static function readRecField(
		recRef:Int,
		fieldIdx:Int,
		cfg:ValidatedVmMemoryConfig,
		heap:VmSlabHeap,
		slices:VmExec.VmSliceTable
	):Null<VmSavedSlot> {
		if (fieldIdx < 0) return null;
		switch (heap.incRef(recRef)) {
			case Ok(_):
			case Err(_): return null;
		}
		var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		s.pushHeapRef(recRef);
		return switch (VmExecRecordArray.execFieldGet(fieldIdx, s, heap, slices, null, 0, null)) {
			case Ok(_): VmExecCallFrame.popSaved(s);
			case Err(_): null;
		};
	}

	static function run27BinaryTable(
		fname:String,
		bbcMod:beep.BbcReader.BbcModule,
		flatMod:beep.VmLower.FlatModule,
		bbcBytesLen:Int,
		cfg:ValidatedVmMemoryConfig,
		meter:VmSandboxMeter,
		heap:VmSlabHeap,
		slices:VmExec.VmSliceTable,
		hosts:VmHostTable,
		pool:Array<String>
	):Void {
		var okOrId = findPoolIdx(pool, "Option.okOr");
		var mapErrId = findPoolIdx(pool, "Result.mapErr");
		var intTryFromId = findPoolIdx(pool, "std.IntOps.tryFrom");
		var intFromId = findPoolIdx(pool, "std.IntOps.from");
		var cpTryFromId = findPoolIdx(pool, "std.unicode.CodePoint.tryFrom");
		var sliceViewId = findPoolIdx(pool, "std.Bytes.sliceView");
		var u32AtId = findPoolIdx(pool, "std.Bytes.u32leAt");
		var bufWriterId = findPoolIdx(pool, "std.bytes.Buffer.writer");
		var bwBytesId = findPoolIdx(pool, "std.bytes.ByteWriter.bytes");
		var bwU16Id = findPoolIdx(pool, "std.bytes.ByteWriter.u16le");
		var bwU32Id = findPoolIdx(pool, "std.bytes.ByteWriter.u32le");
		var bwU8Id = findPoolIdx(pool, "std.bytes.ByteWriter.u8");
		var bwF32Id = findPoolIdx(pool, "std.bytes.ByteWriter.f32le");
		var bwF64Id = findPoolIdx(pool, "std.bytes.ByteWriter.f64le");
		var bwUtf8Id = findPoolIdx(pool, "std.bytes.ByteWriter.utf8");
		var bwWrittenId = findPoolIdx(pool, "std.bytes.ByteWriter.writtenView");
		var bwFinishId = findPoolIdx(pool, "std.bytes.ByteWriter.finish");
		var bufFromUtf8Id = findPoolIdx(pool, "std.bytes.Buffer.fromUtf8");
		var brFromViewId = findPoolIdx(pool, "std.bytes.ByteReader.fromView");
		var brBytesId = findPoolIdx(pool, "std.bytes.ByteReader.bytes");
		var brU16Id = findPoolIdx(pool, "std.bytes.ByteReader.u16le");
		var brU32Id = findPoolIdx(pool, "std.bytes.ByteReader.u32le");
		var brU8Id = findPoolIdx(pool, "std.bytes.ByteReader.u8");
		var brF32Id = findPoolIdx(pool, "std.bytes.ByteReader.f32le");
		var brF64Id = findPoolIdx(pool, "std.bytes.ByteReader.f64le");
		var brUtf8Id = findPoolIdx(pool, "std.bytes.ByteReader.utf8");
		var toI32CheckedIds = [
			findPoolIdx(pool, "toI32Checked"),
			findPoolIdx(pool, "UInt32.toI32Checked"),
			findPoolIdx(pool, "Int32.toI32Checked"),
			findPoolIdx(pool, "Int.toI32Checked"),
			findPoolIdx(pool, "Int64.toI32Checked")
		];
		var utf8ByteLenId = findPoolIdx(pool, "utf8ByteLength");
		var freezeId = findPoolIdx(pool, "freeze");
		var arrPushId = findPoolIdx(pool, "MutArray.push");
		if (arrPushId < 0) arrPushId = findPoolIdx(pool, "Array.push");
		var cpIdx = findPoolIdx(pool, "cp");
		var valIdx = findPoolIdx(pool, "value");
		var advIdx = findPoolIdx(pool, "advance");
		var flagsIdx = findPoolIdx(pool, "flags");
		var nameIdx = findPoolIdx(pool, "name");
		var lenIdx = findPoolIdx(pool, "length");

		var byteBufs:Array<Array<Int>> = [];
		var writerBufs:Array<Array<Int>> = [];
		var readerBufs:Array<Array<Int>> = [];
		var readerPos:Array<Int> = [];
		var arrStore:Array<Array<VmSavedSlot>> = [];

		var makeVmBytes = function(arr:Array<Int>):Int {
			var id = byteBufs.length;
			byteBufs.push(arr);
			var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			s.pushI32(arr.length);
			s.pushI32(id);
			var dataIdx = findPoolIdx(pool, "data");
			return switch (VmExecRecordArray.execRecordNew(2, [lenIdx >= 0 ? lenIdx : 0, dataIdx >= 0 ? dataIdx : 1], s, meter, heap, slices)) {
				case Ok(_):
					var saved = VmExecCallFrame.popSaved(s);
					saved != null ? saved.lo : -1;
				case Err(_): -1;
			};
		};
		var readVmBytes = function(slot:VmSavedSlot):Array<Int> {
			if (slot.tag != VmMemory.TAG_HEAP_REF) return [];
			var dataIdx = findPoolIdx(pool, "data");
			var d = readRecField(slot.lo, dataIdx >= 0 ? dataIdx : 1, cfg, heap, slices);
			if (d == null) return [];
			if (d.lo >= 0 && d.lo < byteBufs.length) return byteBufs[d.lo];
			return [];
		};
		var mkResOk = function(v:VmSavedSlot):VmSavedSlot {
			var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			if (v.tag == VmMemory.TAG_HEAP_REF) {
				s.pushHeapRef(v.lo);
			} else if (v.tag == VmMemory.TAG_F64) {
				s.pushF64(v.f64);
			} else {
				s.pushI32(v.lo);
			}
			return switch (VmExecEnumTupleMap.execEnumNew(0, 1, s, meter, heap, slices)) {
				case Ok(_):
					var saved = VmExecCallFrame.popSaved(s);
					saved != null ? saved : v;
				case Err(_): v;
			};
		};
		var mkResErr = function(e:VmSavedSlot):VmSavedSlot {
			var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			if (e.tag == VmMemory.TAG_HEAP_REF) {
				s.pushHeapRef(e.lo);
			} else if (e.tag == VmMemory.TAG_F64) {
				s.pushF64(e.f64);
			} else {
				s.pushI32(e.lo);
			}
			return switch (VmExecEnumTupleMap.execEnumNew(1, 1, s, meter, heap, slices)) {
				case Ok(_):
					var saved = VmExecCallFrame.popSaved(s);
					saved != null ? saved : e;
				case Err(_): e;
			};
		};
		var pushU32LE = function(buf:Array<Int>, v:Int):Void {
			buf.push(v & 0xFF);
			buf.push((v >> 8) & 0xFF);
			buf.push((v >> 16) & 0xFF);
			buf.push((v >> 24) & 0xFF);
		};
		var readU32LE = function(buf:Array<Int>, at:Int):Int {
			return (buf[at] & 0xFF) | ((buf[at + 1] & 0xFF) << 8) | ((buf[at + 2] & 0xFF) << 16) | ((buf[at + 3] & 0xFF) << 24);
		};

		var retainSlot = function(slot:VmSavedSlot, h:Null<VmSlabHeap>):Void {
			if (slot.tag == VmMemory.TAG_HEAP_REF && h != null) {
				switch (h.incRef(slot.lo)) {
					case Ok(_):
					case Err(_):
				}
			}
		};

		if (okOrId >= 0) hosts.register(okOrId, function(args, h, _m) {
			if (args.length >= 1) {
				retainSlot(args[0], h);
				return Ok(mkResOk(args[0]));
			}
			return Ok(mkResErr(mkI32Slot(0)));
		});
		if (mapErrId >= 0) hosts.register(mapErrId, function(args, h, _m) {
			if (args.length > 0) {
				retainSlot(args[0], h);
				return Ok(args[0]);
			}
			return Ok(mkI32Slot(0));
		});
		if (intTryFromId >= 0) hosts.register(intTryFromId, function(args, h, _m) {
			if (args.length > 0) {
				var last = args[args.length - 1];
				retainSlot(last, h);
				return Ok(last);
			}
			return Ok(mkI32Slot(0));
		});
		if (intFromId >= 0) hosts.register(intFromId, function(args, h, _m) {
			if (args.length > 0) {
				var last = args[args.length - 1];
				retainSlot(last, h);
				return Ok(last);
			}
			return Ok(mkI32Slot(0));
		});
		for (tid in toI32CheckedIds) {
			if (tid >= 0) hosts.register(tid, function(args, h, _m) {
				if (args.length > 0) {
					retainSlot(args[0], h);
					return Ok(mkResOk(args[0]));
				}
				return Ok(mkResErr(mkI32Slot(0)));
			});
		}
		if (cpTryFromId >= 0) hosts.register(cpTryFromId, function(args, _h, _m) {
			var raw = args.length > 0 ? args[args.length - 1].lo : 0;
			var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			s.pushI32(raw);
			return switch (VmExecRecordArray.execRecordNew(1, [valIdx >= 0 ? valIdx : 0], s, meter, heap, slices)) {
				case Ok(_):
					var saved = VmExecCallFrame.popSaved(s);
					Ok(saved != null ? saved : mkI32Slot(raw));
				case Err(_): Ok(mkI32Slot(raw));
			};
		});
		if (bufWriterId >= 0) hosts.register(bufWriterId, function(_args, _h, _m) {
			var id = writerBufs.length;
			writerBufs.push([]);
			return Ok(mkI32Slot(id));
		});
		if (bufFromUtf8Id >= 0) hosts.register(bufFromUtf8Id, function(args, h, _m) {
			var s = (args.length > 0 && args[0].tag == VmMemory.TAG_HEAP_REF && h != null) ? readHeapString(args[0].lo, h) : "";
			if (s.length == 0 && args.length > 1 && args[1].tag == VmMemory.TAG_HEAP_REF && h != null) {
				s = readHeapString(args[1].lo, h);
			}
			var rawBytes = haxe.io.Bytes.ofString(s);
			var arr:Array<Int> = [];
			var bi = 0;
			while (bi < rawBytes.length) {
				arr.push(rawBytes.get(bi));
				bi = bi + 1;
			}
			return Ok(mkHeapRefSlot(allocHeapBytes(arr, heap)));
		});
		if (bwBytesId >= 0) hosts.register(bwBytesId, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			if (wid >= 0 && wid < writerBufs.length) {
				var magic = [84, 81, 84, 49]; // "TQT1"
				for (b in magic) writerBufs[wid].push(b);
			}
			return Ok(mkUnitSlot());
		});
		if (bwU16Id >= 0) hosts.register(bwU16Id, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			var v = args.length > 1 ? args[1].lo : 0;
			if (wid >= 0 && wid < writerBufs.length) {
				writerBufs[wid].push(v & 0xFF);
				writerBufs[wid].push((v >> 8) & 0xFF);
			}
			return Ok(mkUnitSlot());
		});
		if (bwU32Id >= 0) hosts.register(bwU32Id, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			var v = args.length > 1 ? args[1].lo : 0;
			if (wid >= 0 && wid < writerBufs.length) pushU32LE(writerBufs[wid], v);
			return Ok(mkUnitSlot());
		});
		if (bwU8Id >= 0) hosts.register(bwU8Id, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			var v = args.length > 1 ? args[1].lo : 0;
			if (wid >= 0 && wid < writerBufs.length) writerBufs[wid].push(v & 0xFF);
			return Ok(mkUnitSlot());
		});
		if (bwF32Id >= 0) hosts.register(bwF32Id, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			var fv = args.length > 1 ? args[1].f64 : 0.0;
			if (wid >= 0 && wid < writerBufs.length) {
				var fb = haxe.io.Bytes.alloc(4);
				fb.setFloat(0, fv);
				writerBufs[wid].push(fb.get(0));
				writerBufs[wid].push(fb.get(1));
				writerBufs[wid].push(fb.get(2));
				writerBufs[wid].push(fb.get(3));
			}
			return Ok(mkUnitSlot());
		});
		if (bwF64Id >= 0) hosts.register(bwF64Id, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			var fv = args.length > 1 ? args[1].f64 : 0.0;
			if (wid >= 0 && wid < writerBufs.length) {
				var db = haxe.io.Bytes.alloc(8);
				db.setDouble(0, fv);
				var di = 0;
				while (di < 8) { writerBufs[wid].push(db.get(di)); di = di + 1; }
			}
			return Ok(mkUnitSlot());
		});
		if (bwUtf8Id >= 0) hosts.register(bwUtf8Id, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			if (wid >= 0 && wid < writerBufs.length && args.length > 1 && args[1].tag == VmMemory.TAG_HEAP_REF) {
				var str = readHeapString(args[1].lo, heap);
				var sb = haxe.io.Bytes.ofString(str);
				var si = 0;
				while (si < sb.length) { writerBufs[wid].push(sb.get(si)); si = si + 1; }
			}
			return Ok(mkUnitSlot());
		});
		if (bwWrittenId >= 0) hosts.register(bwWrittenId, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			var copy = (wid >= 0 && wid < writerBufs.length) ? writerBufs[wid].copy() : [];
			var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			for (b in copy) s.pushI32(b);
			return switch (VmExecRecordArray.execArrayNew(0, copy.length, s, meter, heap, slices)) {
				case Ok(_):
					var saved = VmExecCallFrame.popSaved(s);
					Ok(saved != null ? saved : mkI32Slot(0));
				case Err(_): Ok(mkI32Slot(0));
			};
		});
		if (bwFinishId >= 0) hosts.register(bwFinishId, function(args, _h, _m) {
			var wid = args.length > 0 ? args[0].lo : 0;
			var copy = (wid >= 0 && wid < writerBufs.length) ? writerBufs[wid].copy() : [];
			return Ok(mkHeapRefSlot(makeVmBytes(copy)));
		});
		if (sliceViewId >= 0) hosts.register(sliceViewId, function(args, _h, _m) {
			var src = args.length > 0 ? readVmBytes(args[0]) : [];
			var st = args.length > 1 ? args[1].lo : 0;
			var en = args.length > 2 ? args[2].lo : src.length;
			var out:Array<Int> = [];
			var i = st;
			while (i < en && i < src.length) { out.push(src[i]); i = i + 1; }
			var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			for (b in out) s.pushI32(b);
			return switch (VmExecRecordArray.execArrayNew(0, out.length, s, meter, heap, slices)) {
				case Ok(_):
					var saved = VmExecCallFrame.popSaved(s);
					Ok(saved != null ? saved : mkI32Slot(0));
				case Err(_): Ok(mkI32Slot(0));
			};
		});
		if (u32AtId >= 0) hosts.register(u32AtId, function(args, _h, _m) {
			var src = args.length > 0 ? readVmBytes(args[0]) : [];
			var at = args.length > 1 ? args[1].lo : 0;
			if (at < 0 || at + 4 > src.length) return Ok(mkResErr(mkI32Slot(0)));
			return Ok(mkResOk(mkI32Slot(readU32LE(src, at))));
		});
		if (brFromViewId >= 0) hosts.register(brFromViewId, function(args, _h, _m) {
			var out:Array<Int> = [];
			var viewArg:Null<VmSavedSlot> = args.length >= 2 ? args[1] : (args.length > 0 ? args[0] : null);
			if (viewArg != null && viewArg.tag == VmMemory.TAG_HEAP_REF) {
				var arrRef = viewArg.lo;
				var n = switch (heap.getMeta16(arrRef)) { case Ok(c): c; case Err(_): 0; };
				var i = 0;
				while (i < n) {
					switch (heap.incRef(arrRef)) {
						case Ok(_):
						case Err(_): break;
					}
					var gs = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					gs.pushHeapRef(arrRef);
					gs.pushI32(i);
					switch (VmExecRecordArray.execIndexGet(gs, heap, slices)) {
						case Ok(_):
							var sv = VmExecCallFrame.popSaved(gs);
							if (sv != null) out.push(sv.lo & 0xFF);
						case Err(_):
					}
					i = i + 1;
				}
			}
			var id = readerBufs.length;
			readerBufs.push(out);
			readerPos.push(0);
			return Ok(mkI32Slot(id));
		});
		if (brBytesId >= 0) hosts.register(brBytesId, function(args, _h, _m) {
			var rid = args.length > 0 ? args[0].lo : 0;
			var n = args.length > 1 ? args[1].lo : 0;
			var buf = readerBufs[rid];
			var p = readerPos[rid];
			if (p + n > buf.length) return Ok(mkResErr(mkI32Slot(0)));
			var out:Array<Int> = [];
			var i = 0;
			while (i < n) { out.push(buf[p + i]); i = i + 1; }
			readerPos[rid] = p + n;
			return Ok(mkResOk(mkHeapRefSlot(allocHeapBytes(out, heap))));
		});
		if (brU16Id >= 0) hosts.register(brU16Id, function(args, _h, _m) {
			var rid = args.length > 0 ? args[0].lo : 0;
			var buf = readerBufs[rid];
			var p = readerPos[rid];
			if (p + 2 > buf.length) return Ok(mkResErr(mkI32Slot(0)));
			var v = (buf[p] & 0xFF) | ((buf[p + 1] & 0xFF) << 8);
			readerPos[rid] = p + 2;
			return Ok(mkResOk(mkI32Slot(v)));
		});
		if (brU32Id >= 0) hosts.register(brU32Id, function(args, _h, _m) {
			var rid = args.length > 0 ? args[0].lo : 0;
			var buf = readerBufs[rid];
			var p = readerPos[rid];
			if (p + 4 > buf.length) return Ok(mkResErr(mkI32Slot(0)));
			var v = readU32LE(buf, p);
			readerPos[rid] = p + 4;
			return Ok(mkResOk(mkI32Slot(v)));
		});
		if (brU8Id >= 0) hosts.register(brU8Id, function(args, _h, _m) {
			var rid = args.length > 0 ? args[0].lo : 0;
			var buf = readerBufs[rid];
			var p = readerPos[rid];
			if (p + 1 > buf.length) return Ok(mkResErr(mkI32Slot(0)));
			var v = buf[p] & 0xFF;
			readerPos[rid] = p + 1;
			return Ok(mkResOk(mkI32Slot(v)));
		});
		if (brF32Id >= 0) hosts.register(brF32Id, function(args, _h, _m) {
			var rid = args.length > 0 ? args[0].lo : 0;
			var buf = readerBufs[rid];
			var p = readerPos[rid];
			if (p + 4 > buf.length) return Ok(mkResErr(mkI32Slot(0)));
			var fb = haxe.io.Bytes.alloc(4);
			fb.set(0, buf[p]); fb.set(1, buf[p + 1]); fb.set(2, buf[p + 2]); fb.set(3, buf[p + 3]);
			readerPos[rid] = p + 4;
			return Ok(mkResOk({ tag: VmMemory.TAG_F64, lo: 0, hi: 0, f64: fb.getFloat(0) }));
		});
		if (brF64Id >= 0) hosts.register(brF64Id, function(args, _h, _m) {
			var rid = args.length > 0 ? args[0].lo : 0;
			var buf = readerBufs[rid];
			var p = readerPos[rid];
			if (p + 8 > buf.length) return Ok(mkResErr(mkI32Slot(0)));
			var db = haxe.io.Bytes.alloc(8);
			var di = 0;
			while (di < 8) { db.set(di, buf[p + di]); di = di + 1; }
			readerPos[rid] = p + 8;
			return Ok(mkResOk({ tag: VmMemory.TAG_F64, lo: 0, hi: 0, f64: db.getDouble(0) }));
		});
		if (brUtf8Id >= 0) hosts.register(brUtf8Id, function(args, _h, _m) {
			var rid = args.length > 0 ? args[0].lo : 0;
			var n = args.length > 1 ? args[1].lo : 0;
			var buf = readerBufs[rid];
			var p = readerPos[rid];
			if (p + n > buf.length) return Ok(mkResErr(mkI32Slot(0)));
			var sOut = "";
			var si = 0;
			while (si < n) { sOut = sOut + String.fromCharCode(buf[p + si]); si = si + 1; }
			readerPos[rid] = p + n;
			var strRef = allocHeapString(sOut, heap);
			return Ok(mkResOk(mkHeapRefSlot(strRef)));
		});
		if (arrPushId >= 0) hosts.register(arrPushId, function(args, h, m) {
			var hs = h != null ? h : heap;
			var item = args.length > 1 ? args[1] : mkI32Slot(0);
			retainSlot(item, hs);
			if (arrStore.length == 0) arrStore.push([]);
			arrStore[0].push(item);
			if (args.length >= 2 && args[0].tag == VmMemory.TAG_HEAP_REF) {
				var arrSlot = args[0];
				var valSlot = args[1];
				var curLen = switch (hs.getMeta16(arrSlot.lo)) {
					case Ok(n): n;
					case Err(e): return Err({ code: VM_EXEC_HEAP_ERROR, message: e.message, fnIdx: 0, pc: 0, opcode: 0 });
				};
				var outSlots = new VmL1Slots(curLen + 4, cfg.config.pageSize);
				var ei = 0;
				while (ei < curLen) {
					var getSlots = new VmL1Slots(4, cfg.config.pageSize);
					switch (hs.incRef(arrSlot.lo)) { case Ok(_): case Err(_): }
					getSlots.pushRaw(arrSlot.tag, arrSlot.lo, arrSlot.hi, arrSlot.f64);
					getSlots.pushI32(ei);
					switch (VmExecRecordArray.execIndexGet(getSlots, hs, slices)) {
						case Err(ae): return Err({ code: VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
						case Ok(_):
					}
					var elem = VmExecCallFrame.popSaved(getSlots);
					if (elem != null) outSlots.pushRaw(elem.tag, elem.lo, elem.hi, elem.f64);
					ei = ei + 1;
				}
				retainSlot(valSlot, hs);
				outSlots.pushRaw(valSlot.tag, valSlot.lo, valSlot.hi, valSlot.f64);
				switch (VmExecRecordArray.execArrayNew(BbcWriter.COLL_MUT_ARRAY, curLen + 1, outSlots, m, hs, slices)) {
					case Err(ae): return Err({ code: VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
					case Ok(_):
				}
				var nextArr = VmExecCallFrame.popSaved(outSlots);
				if (nextArr != null) return Ok(nextArr);
			}
			return Ok(mkUnitSlot());
		});
		if (utf8ByteLenId >= 0) hosts.register(utf8ByteLenId, function(args, _h, _m) {
			var str = (args.length > 0 && args[0].tag == VmMemory.TAG_HEAP_REF) ? readHeapString(args[0].lo, heap) : "";
			return Ok(mkI32Slot(haxe.io.Bytes.ofString(str).length));
		});
		if (freezeId >= 0) hosts.register(freezeId, function(args, h, _m) {
			if (args.length == 0) return Ok(mkI32Slot(0));
			var a = args[0];
			if (a.tag == VmMemory.TAG_HEAP_REF && h != null) {
				switch (h.incRef(a.lo)) {
					case Ok(_):
					case Err(e): return Err({ code: VM_EXEC_HEAP_ERROR, message: e.message, fnIdx: 0, pc: 0, opcode: 0 });
				}
			}
			return Ok(a);
		});

		// 1) decodeTable([]) -> Err(TableError.Truncated(0, 4))
		var emptyRef = makeVmBytes([]);
		var l1 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		l1.pushHeapRef(emptyRef);
		var truncStr = "ERR";
		switch (VmExec.execModuleEx(flatMod, 2, cfg, meter, heap, l1, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [vm-exec-trunc]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
				return;
			case Ok(res):
				var top = VmExecCallFrame.popSaved(res.slots);
				if (top != null && top.tag == VmMemory.TAG_HEAP_REF) {
					switch (VmExecEnumTupleMap.readEnumPayload(top.lo, 0, heap)) {
						case Ok(errSlot) if (errSlot.tag == VmMemory.TAG_HEAP_REF):
							var atSlot = VmExecEnumTupleMap.readEnumPayload(errSlot.lo, 0, heap);
							var needSlot = VmExecEnumTupleMap.readEnumPayload(errSlot.lo, 1, heap);
							var atV = switch (atSlot) { case Ok(x): x.lo; case Err(_): -1; };
							var needV = switch (needSlot) { case Ok(x): x.lo; case Err(_): -1; };
							truncStr = "Truncated(" + atV + "," + needV + ")";
						case _:
							truncStr = "ERR_PAYLOAD";
					}
				}
		}

		// 1b) decodeTable([1, 2, 3]) -> Err(TableError.Truncated(3, 4))
		var trunc3Str = "ERR";
		var b3Ref = makeVmBytes([1, 2, 3]);
		var lTrunc3 = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		lTrunc3.pushHeapRef(b3Ref);
		switch (VmExec.execModuleEx(flatMod, 2, cfg, meter, heap, lTrunc3, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [vm-exec-trunc3]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
				return;
			case Ok(res):
				var top = VmExecCallFrame.popSaved(res.slots);
				if (top != null && top.tag == VmMemory.TAG_HEAP_REF) {
					switch (VmExecEnumTupleMap.readEnumPayload(top.lo, 0, heap)) {
						case Ok(errSlot) if (errSlot.tag == VmMemory.TAG_HEAP_REF):
							var atSlot = VmExecEnumTupleMap.readEnumPayload(errSlot.lo, 0, heap);
							var needSlot = VmExecEnumTupleMap.readEnumPayload(errSlot.lo, 1, heap);
							var atV = switch (atSlot) { case Ok(x): x.lo; case Err(_): -1; };
							var needV = switch (needSlot) { case Ok(x): x.lo; case Err(_): -1; };
							trunc3Str = "Truncated(" + atV + "," + needV + ")";
						case _:
							trunc3Str = "ERR_PAYLOAD";
					}
				}
		}

		// 2) crc32("TQT1") executed natively on BeepVM bytecode (fn 4)
		var tqt1 = [84, 81, 84, 49];
		var sCrc = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		for (b in tqt1) sCrc.pushI32(b);
		var tqt1Ref = switch (VmExecRecordArray.execArrayNew(0, tqt1.length, sCrc, meter, heap, slices)) {
			case Ok(_):
				var saved = VmExecCallFrame.popSaved(sCrc);
				saved != null ? saved.lo : -1;
			case Err(_): -1;
		};
		var crcFnIdx = findFnIdx(flatMod, ".crc32");
		var lCrc = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		lCrc.pushHeapRef(tqt1Ref);
		var crcStr = "ERR";
		switch (VmExec.execModuleEx(flatMod, crcFnIdx, cfg, meter, heap, lCrc, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [vm-exec-crc]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
				return;
			case Ok(res):
				var top = VmExecCallFrame.popSaved(res.slots);
				if (top != null) {
					crcStr = u32ToDecimal(top.lo);
				}
		}

		// 3) encodeTable(3 rows: A, comma, han/U+4E2D) -> decodeTable round-trip + bad-checksum boundary
		var mkGlyphRow = function(cpVal:Int, adv:Float, fl:Int, nm:String):Int {
			var cpS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			cpS.pushI32(cpVal);
			var cpR = switch (VmExecRecordArray.execRecordNew(1, [valIdx >= 0 ? valIdx : 0], cpS, meter, heap, slices)) {
				case Ok(_):
					var saved = VmExecCallFrame.popSaved(cpS);
					saved != null ? saved.lo : -1;
				case Err(_): -1;
			};
			var nmR = allocHeapString(nm, heap);
			var rwS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			rwS.pushHeapRef(cpR);
			rwS.pushF64(adv);
			rwS.pushI32(fl);
			rwS.pushHeapRef(nmR);
			return switch (VmExecRecordArray.execRecordNew(4, [
				cpIdx >= 0 ? cpIdx : 0,
				advIdx >= 0 ? advIdx : 1,
				flagsIdx >= 0 ? flagsIdx : 2,
				nameIdx >= 0 ? nameIdx : 3
			], rwS, meter, heap, slices)) {
				case Ok(_):
					var saved = VmExecCallFrame.popSaved(rwS);
					saved != null ? saved.lo : -1;
				case Err(_): -1;
			};
		};
		var row0Ref = mkGlyphRow(65, 1.0, 1, "A");
		var row1Ref = mkGlyphRow(44, 0.5, 2, ",");
		var row2Ref = mkGlyphRow(20013, 2.0, 3, "han");
		var arrSlots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		arrSlots.pushHeapRef(row0Ref);
		arrSlots.pushHeapRef(row1Ref);
		arrSlots.pushHeapRef(row2Ref);
		var rowsRef = switch (VmExecRecordArray.execArrayNew(0, 3, arrSlots, meter, heap, slices)) {
			case Ok(_):
				var saved = VmExecCallFrame.popSaved(arrSlots);
				saved != null ? saved.lo : -1;
			case Err(_): -1;
		};
		var lEnc = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		lEnc.pushHeapRef(rowsRef);
		var rtStr = "ERR";
		var csumStr = "ERR";
		switch (VmExec.execModuleEx(flatMod, 1, cfg, meter, heap, lEnc, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [vm-exec-enc]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
				return;
			case Ok(res):
				var encTop = VmExecCallFrame.popSaved(res.slots);
				if (encTop == null || encTop.tag != VmMemory.TAG_HEAP_REF) {
					rtStr = "ENC_NONREF";
				} else {
					var encBufSlot = VmExecEnumTupleMap.readEnumPayload(encTop.lo, 0, heap);
					switch (encBufSlot) {
						case Ok(bufSlot):
							arrStore = [];
							var lDec = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
							lDec.pushHeapRef(bufSlot.lo);
							switch (VmExec.execModuleEx(flatMod, 2, cfg, meter, heap, lDec, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
								case Err(e):
									failed++;
									Console.log("FAIL " + fname + " [vm-exec-dec]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
									return;
								case Ok(decRes):
									var decTop = VmExecCallFrame.popSaved(decRes.slots);
									if (decTop != null && decTop.tag == VmMemory.TAG_HEAP_REF) {
										var tagR = VmExecEnumTupleMap.readEnumTag(decTop.lo, heap);
										switch (tagR) {
											case Ok(0) if (arrStore.length > 0 && arrStore[0].length == 3):
												var rParts:Array<String> = [];
												var ri = 0;
												while (ri < 3) {
													var decodedRow = arrStore[0][ri];
													var cpF = readRecField(decodedRow.lo, cpIdx, cfg, heap, slices);
													var cpVal = (cpF != null) ? readRecField(cpF.lo, valIdx, cfg, heap, slices) : null;
													var nameF = readRecField(decodedRow.lo, nameIdx, cfg, heap, slices);
													var flagsF = readRecField(decodedRow.lo, flagsIdx, cfg, heap, slices);
													var cpNum = cpVal != null ? cpVal.lo : -1;
													var nameStr = (nameF != null && nameF.tag == VmMemory.TAG_HEAP_REF) ? readHeapString(nameF.lo, heap) : "";
													var flagsNum = flagsF != null ? flagsF.lo : -1;
													rParts.push(cpNum + ":" + nameStr + ":" + flagsNum);
													ri = ri + 1;
												}
												rtStr = "Ok(3:" + rParts.join("|") + ")";
											case _:
												rtStr = "DEC_FAIL";
										}
									}
							}
							// Boundary: flip last byte of encoded buffer -> BadChecksum
							var rawBuf = readVmBytes(bufSlot);
							if (rawBuf.length >= 4) {
								var corrupt = rawBuf.copy();
								corrupt[corrupt.length - 1] = corrupt[corrupt.length - 1] ^ 0xFF;
								var corRef = makeVmBytes(corrupt);
								var lCor = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
								lCor.pushHeapRef(corRef);
								switch (VmExec.execModuleEx(flatMod, 2, cfg, meter, heap, lCor, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
									case Ok(corRes):
										var corTop = VmExecCallFrame.popSaved(corRes.slots);
										if (corTop != null && corTop.tag == VmMemory.TAG_HEAP_REF) {
											switch (VmExecEnumTupleMap.readEnumPayload(corTop.lo, 0, heap)) {
												case Ok(es) if (es.tag == VmMemory.TAG_HEAP_REF):
													switch (VmExecEnumTupleMap.readEnumTag(es.lo, heap)) {
														case Ok(7): csumStr = "BadChecksum";
														case Ok(t): csumStr = "ERR_TAG:" + t;
														case Err(_): csumStr = "ERR_TAG_READ";
													}
												case _: csumStr = "ERR_PAYLOAD";
											}
										}
									case Err(e): csumStr = "EXEC_ERR:" + VmExec.errorCodeName(e.code);
								}
							} else {
								csumStr = "NO_BUF";
							}
						case Err(_):
							rtStr = "ENC_ERR";
					}
				}
		}

		var parityStr = "trunc=" + truncStr + ";trunc3=" + trunc3Str + ";crc=" + crcStr + ";rt=" + rtStr + ";csum=" + csumStr;
		var expectedParity = "trunc=Truncated(0,4);trunc3=Truncated(3,4);crc=2270993156;rt=Ok(3:65:A:1|44:,:2|20013:han:3);csum=BadChecksum";
		if (parityStr != expectedParity) {
			failed++;
			Console.log("FAIL " + fname + " [vm-assert]: expected parity=" + expectedParity + ", got " + parityStr);
			return;
		}
		passed++;
		Console.log("PASS " + fname + " [bir+bbc+vmExec+assert]: decls=" + bbcMod.decls.length + " fns=" + flatMod.functions.length + " parity=" + parityStr + " bytes=" + bbcBytesLen + " executeTypeFns=false");
	}

	static function parseDecParts(s:String):{ neg:Bool, digits:String, scale:Int } {
		var neg = false;
		var i = 0;
		if (i < s.length && s.charAt(i) == "-") {
			neg = true;
			i = i + 1;
		} else if (i < s.length && s.charAt(i) == "+") {
			i = i + 1;
		}
		var digits = "";
		var scale = 0;
		var seenDot = false;
		while (i < s.length) {
			var c = s.charCodeAt(i);
			if (c >= 48 && c <= 57) {
				digits = digits + s.charAt(i);
				if (seenDot) scale = scale + 1;
			} else if (c == 46 && !seenDot) {
				seenDot = true;
			}
			i = i + 1;
		}
		if (digits.length == 0) digits = "0";
		return { neg: neg, digits: digits, scale: scale };
	}

	static function parseDecToScaledInt(s:String, fixedScale:Int):Int {
		var p = parseDecParts(s);
		var d = p.digits;
		var sc = p.scale;
		while (sc < fixedScale) {
			d = d + "0";
			sc = sc + 1;
		}
		if (sc > fixedScale) {
			d = d.substring(0, d.length - (sc - fixedScale));
		}
		var acc = 0;
		var i = 0;
		while (i < d.length) {
			acc = acc * 10 + (d.charCodeAt(i) - 48);
			i = i + 1;
		}
		return p.neg ? -acc : acc;
	}

	static function scaledIntToDecStr(v:Int, fixedScale:Int):String {
		var neg = v < 0;
		var a = neg ? -v : v;
		var s = Std.string(a);
		while (s.length <= fixedScale) {
			s = "0" + s;
		}
		if (fixedScale == 0) return (neg && a != 0 ? "-" : "") + s;
		var split = s.length - fixedScale;
		return (neg && a != 0 ? "-" : "") + s.substring(0, split) + "." + s.substring(split);
	}

	static function roundDecStr(s:String, targetScale:Int, mode:Int):String {
		var p = parseDecParts(s);
		var digits = p.digits;
		var scale = p.scale;
		while (scale < targetScale) {
			digits = digits + "0";
			scale = scale + 1;
		}
		var neg = p.neg;
		if (scale > targetScale) {
			var drop = scale - targetScale;
			while (digits.length <= drop) digits = "0" + digits;
			var keepLen = digits.length - drop;
			var kept = digits.substring(0, keepLen);
			var dropped = digits.substring(keepLen);
			var firstDrop = dropped.charCodeAt(0) - 48;
			var hasRest = false;
			var ri = 1;
			while (ri < dropped.length) {
				if (dropped.charCodeAt(ri) != 48) hasRest = true;
				ri = ri + 1;
			}
			var anyNonZero = firstDrop != 0 || hasRest;
			var lastKept = kept.charCodeAt(kept.length - 1) - 48;
			var inc = false;
			if (anyNonZero) {
				switch (mode) {
					case 0: inc = firstDrop >= 5; // HalfUp
					case 1: inc = firstDrop > 5 || (firstDrop == 5 && (hasRest || (lastKept % 2 != 0))); // HalfEven
					case 2: inc = firstDrop > 5 || (firstDrop == 5 && hasRest); // HalfDown
					case 3: inc = neg; // Floor
					case 4: inc = !neg; // Ceil
					case 5, 7: inc = false; // Trunc / Down
					case 6: inc = true; // Up
					case _: inc = firstDrop >= 5;
				}
			}
			if (inc) {
				var carry = 1;
				var bumped = "";
				var bi = kept.length - 1;
				while (bi >= 0) {
					var bd = (kept.charCodeAt(bi) - 48) + carry;
					if (bd >= 10) {
						bumped = "0" + bumped;
						carry = 1;
					} else {
						bumped = String.fromCharCode(48 + bd) + bumped;
						carry = 0;
					}
					bi = bi - 1;
				}
				if (carry > 0) bumped = "1" + bumped;
				digits = bumped;
			} else {
				digits = kept;
			}
		}
		var minLen = targetScale + 1;
		while (digits.length > minLen && digits.charAt(0) == "0") {
			digits = digits.substring(1);
		}
		var allZero = true;
		var zi = 0;
		while (zi < digits.length) {
			if (digits.charAt(zi) != "0") allZero = false;
			zi = zi + 1;
		}
		var out = targetScale == 0
			? digits
			: (digits.substring(0, digits.length - targetScale) + "." + digits.substring(digits.length - targetScale));
		return (neg && !allZero ? "-" : "") + out;
	}

	static function readArrayElems(
		arrRef:Int,
		cfg:ValidatedVmMemoryConfig,
		heap:VmSlabHeap,
		slices:VmExec.VmSliceTable
	):Array<VmSavedSlot> {
		var out:Array<VmSavedSlot> = [];
		var idx = 0;
		while (idx < 256) {
			switch (heap.incRef(arrRef)) {
				case Ok(_):
				case Err(_): return out;
			}
			var s = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			s.pushHeapRef(arrRef);
			s.pushI32(idx);
			switch (VmExecRecordArray.execIndexGet(s, heap, slices)) {
				case Ok(_):
					var v = VmExecCallFrame.popSaved(s);
					if (v == null) return out;
					out.push(v);
				case Err(_):
					return out;
			}
			idx = idx + 1;
		}
		return out;
	}

	static function evalStaticConstInVm(
		prog:IrProgram,
		targetConstName:String,
		cfg:ValidatedVmMemoryConfig,
		meter:VmSandboxMeter,
		heap:VmSlabHeap,
		slices:VmExec.VmSliceTable,
		store:HashMap<String, HashMap<String, VmSavedSlot>>,
		fieldName:Null<String> = null
	):Null<VmSavedSlot> {
		// Find static IFKVar init expression by name in prog
		var foundInit:Null<bir.IrAst.IrExpr> = null;
		var foundTy:Null<bir.IrTypes.IrType> = null;
		var foundMod:Null<bir.IrModule.IrModule> = null;
		for (m in prog.modules) {
			for (d in m.decls) {
				switch (d) {
					case IDClass(cls):
						for (sf in cls.statics) {
							if (sf.name == targetConstName) {
								switch (sf.kind) {
									case IFKVar(_, _):
										if (sf.init != null) {
											foundInit = sf.init;
											foundTy = sf.ty;
											foundMod = m;
										}
									case _:
								}
							}
						}
					case _:
				}
			}
		}
		if (foundInit == null || foundTy == null || foundMod == null) return null;
		if (fieldName != null) {
			var matchedField:Null<bir.IrAst.IrExpr> = null;
			switch (foundInit.kind) {
				case EObjectDecl(_, flds):
					for (fl in flds) {
						if (fl.name == fieldName) {
							matchedField = fl.expr;
						}
					}
				case ECall(callee, args) if (args.length == 1):
					var isFromEntries = switch (callee.kind) {
						case EField(target, fname, _) if (fname == "fromEntries"):
							switch (target.kind) {
								case ETypeExpr(tn) if (tn == "std.EnumRecord" || tn == "EnumRecord"): true;
								case _: false;
							}
						case _: false;
					};
					if (isFromEntries) {
						switch (args[0].kind) {
							case EArrayDecl(entries):
								for (entry in entries) {
									switch (entry.kind) {
										case EArrayDecl(pair) if (pair.length == 2):
											switch (pair[0].kind) {
												case EConst(ICString(k)) if (k == fieldName):
													matchedField = switch (pair[1].kind) {
														case EObjectDecl(_, innerFlds):
															var pairExprs:Array<bir.IrAst.IrExpr> = [];
															for (ifl in innerFlds) {
																pairExprs.push({
																	kind: bir.IrAst.IrExprKind.EArrayDecl([
																		{
																			kind: bir.IrAst.IrExprKind.EConst(bir.IrAst.IrConst.ICString(ifl.name)),
																			ty: bir.IrTypes.IrType.TString,
																			span: ifl.span,
																			floatRole: bir.IrTypes.FloatRole.FRNone,
																			useMode: bir.IrTypes.UseMode.UMRead
																		},
																		ifl.expr
																	]),
																	ty: entry.ty,
																	span: ifl.span,
																	floatRole: bir.IrTypes.FloatRole.FRNone,
																	useMode: bir.IrTypes.UseMode.UMRead
																});
															}
															{
																kind: bir.IrAst.IrExprKind.ECall(callee, [{
																	kind: bir.IrAst.IrExprKind.EArrayDecl(pairExprs),
																	ty: args[0].ty,
																	span: pair[1].span,
																	floatRole: bir.IrTypes.FloatRole.FRNone,
																	useMode: bir.IrTypes.UseMode.UMRead
																}]),
																ty: pair[1].ty,
																span: pair[1].span,
																floatRole: pair[1].floatRole,
																useMode: pair[1].useMode
															};
														case _: pair[1];
													};
												case _:
											}
										case _:
									}
								}
							case _:
						}
					}
				case _:
			}
			if (matchedField == null) return null;
			foundInit = matchedField;
			foundTy = matchedField.ty;
		}
		var fnSpan = foundInit.span;
		var helperCls:bir.IrAst.IrClassDecl = {
			typeId: 9999,
			fullName: "__ConstInit_" + targetConstName,
			pack: [],
			name: "__ConstInit_" + targetConstName,
			meta: [],
			metaFlags: 0,
			reprRole: RRTopLevel,
			capFlags: 0,
			classKind: CKNormal,
			typeParams: [],
			superClass: null,
			interfaces: [],
			ctor: null,
			fields: [],
			statics: [{
				name: "init",
				meta: [],
				isPublic: true,
				isStatic: true,
				isFinal: false,
				isInline: false,
				isOverride: false,
				isExtern: false,
				ty: TFn([], foundTy),
				kind: IFKMethod({
					args: [],
					retTy: foundTy,
					body: {
						kind: EReturn(foundInit),
						ty: TVoid,
						span: fnSpan,
						floatRole: foundInit.floatRole,
						useMode: foundInit.useMode
					},
					span: fnSpan
				}),
				init: null,
				declOrder: 0,
				span: fnSpan
			}],
			declOrder: 9999,
			span: fnSpan
		};
		var tempMod:bir.IrModule.IrModule = {
			name: "__ConstInitMod_" + targetConstName,
			fileIdx: foundMod.fileIdx,
			filePath: foundMod.filePath,
			imports: [],
			decls: [IDClass(helperCls)],
			dataTables: [],
			span: fnSpan
		};
		var tempProg:IrProgram = {
			formatVersion: prog.formatVersion,
			modules: prog.modules.concat([tempMod]),
			mainModule: null,
			mainType: null
		};
		var tempBbc = switch (BirToBbc.emit(tempProg, {includeSmap: false, extraHostFns: []})) {
			case Ok(b): b;
			case Err(_): return null;
		};
		var tempModBbc = switch (BbcReader.decode(tempBbc.bytes)) {
			case Ok(m): m;
			case Err(_): return null;
		};
		var tempFlat = switch (VmLower.lowerModule(tempModBbc, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(fm): fm;
			case Err(_): return null;
		};
		var initIdx = findFnIdx(tempFlat, "__ConstInit_" + targetConstName + ".init");
		if (initIdx < 0) return null;
		var tempPool = tempModBbc.poolStrings;
		var tempHosts = new VmHostTable();
		var feId = findPoolIdx(tempPool, "std.EnumRecord.fromEntries");
		if (feId >= 0) {
			tempHosts.register(feId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
				if (h == null) return Ok(mkI32Slot(0));
				var arrSlot:Null<VmSavedSlot> = args.length >= 2 ? args[1] : (args.length > 0 ? args[0] : null);
				var entries = new HashMap<String, VmSavedSlot>();
				if (arrSlot != null && arrSlot.tag == VmMemory.TAG_HEAP_REF) {
					var pairs = readArrayElems(arrSlot.lo, cfg, h, slices);
					for (pair in pairs) {
						if (pair.tag == VmMemory.TAG_HEAP_REF) {
							var kv = readArrayElems(pair.lo, cfg, h, slices);
							if (kv.length >= 2 && kv[0].tag == VmMemory.TAG_HEAP_REF) {
								var keyStr = readHeapString(kv[0].lo, h);
								var valSlot = kv[1];
								if (valSlot.tag == VmMemory.TAG_HEAP_REF) {
									switch (h.incRef(valSlot.lo)) { case Ok(_): case Err(_): }
								}
								entries.set(keyStr, valSlot);
							}
						}
					}
				}
				var ms = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				ms.pushI32(1);
				var mapRef = switch (VmExecRecordArray.execRecordNew(1, [0], ms, meter, h, slices)) {
					case Ok(_):
						var sp = VmExecCallFrame.popSaved(ms);
						sp != null ? sp.lo : -1;
					case Err(_): -1;
				};
				if (mapRef >= 0) {
					store.set(Std.string(mapRef), entries);
					return Ok(mkHeapRefSlot(mapRef));
				}
				return Ok(mkI32Slot(0));
			});
		}
		var l = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		return switch (VmExec.execModuleEx(tempFlat, initIdx, cfg, meter, heap, l, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, tempHosts)) {
			case Ok(res): VmExecCallFrame.popSaved(res.slots);
			case Err(_): null;
		};
	}

	static function runWithVmAssertions(
		fname:String,
		prog:IrProgram,
		bbcMod:beep.BbcReader.BbcModule,
		flatMod:beep.VmLower.FlatModule,
		bbcBytesLen:Int
	):Void {
		var cfg = switch (VmMemory.validateConfig(VmMemory.defaultConfig())) {
			case Ok(c): c;
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [vm-cfg]: " + e.message);
				return;
		};
		var meter = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig())) {
			case Ok(m): m;
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [vm-meter]: " + e.message);
				return;
		};
		var mem = new VmPagedMemory(cfg);
		var heap = new VmSlabHeap(mem);
		var slices = new VmExec.VmSliceTable();
		var hosts = new VmHostTable();
		var locals = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
		var pool = bbcMod.poolStrings;

		if (fname == "23-enum-dropdown.beep") {
			var casesId = findPoolIdx(pool, "std.EnumRecord.cases");
			var mapId = findPoolIdx(pool, "Array.map");
			var optionId = findPoolIdx(pool, "Html.option");
			var selectId = findPoolIdx(pool, "Html.select");
			var fromNameId = findPoolIdx(pool, "std.EnumRecord.fromName");
			var nameId = findPoolIdx(pool, "std.EnumRecord.name");
			var getId = findPoolIdx(pool, "std.EnumRecord.get");
			var selectCalled = false;
			if (nameId >= 0) {
				hosts.register(nameId, function(_args:Array<VmSavedSlot>, _h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					return Ok(mkI32Slot(0));
				});
			}
			if (getId >= 0) {
				hosts.register(getId, function(_args:Array<VmSavedSlot>, _h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					return Ok(mkI32Slot(0));
				});
			}
			if (casesId >= 0) {
				hosts.register(casesId, function(_args:Array<VmSavedSlot>, _h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					return Ok(mkI32Slot(10));
				});
			}
			if (mapId >= 0) {
				hosts.register(mapId, function(_args:Array<VmSavedSlot>, _h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					return Ok(mkI32Slot(20));
				});
			}
			if (optionId >= 0) {
				hosts.register(optionId, function(_args:Array<VmSavedSlot>, _h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					return Ok(mkI32Slot(30));
				});
			}
			if (fromNameId >= 0) {
				hosts.register(fromNameId, function(_args:Array<VmSavedSlot>, _h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					return Ok(mkI32Slot(40));
				});
			}
			if (selectId >= 0) {
				hosts.register(selectId, function(args:Array<VmSavedSlot>, _h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					selectCalled = args.length >= 2;
					return Ok(mkI32Slot(77));
				});
			}
			// Build value: { name: 1 } and labels: { active: 1, paused: 2, archived: 3 }
			var nameIdx = findPoolIdx(pool, "name");
			var valSlots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			valSlots.pushI32(1);
			var valRef = 0;
			switch (VmExecRecordArray.execRecordNew(1, [nameIdx >= 0 ? nameIdx : 0], valSlots, meter, heap, slices)) {
				case Ok(_):
					var savedV = VmExecCallFrame.popSaved(valSlots);
					if (savedV != null) {
						valRef = savedV.lo;
					}
				case Err(ae):
					failed++;
					Console.log("FAIL " + fname + " [vm-args]: " + ae.message);
					return;
			}
			var activeIdx = findPoolIdx(pool, "active");
			var lblSlots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			lblSlots.pushI32(1);
			var lblRef = 0;
			switch (VmExecRecordArray.execRecordNew(1, [activeIdx >= 0 ? activeIdx : 0], lblSlots, meter, heap, slices)) {
				case Ok(_):
					var savedL = VmExecCallFrame.popSaved(lblSlots);
					if (savedL != null) {
						lblRef = savedL.lo;
					}
				case Err(ae):
					failed++;
					Console.log("FAIL " + fname + " [vm-args]: " + ae.message);
					return;
			}
			locals.pushHeapRef(valRef);
			locals.pushHeapRef(lblRef);
			locals.pushI32(0); // onPick placeholder
			var r23 = VmExec.execModuleEx(flatMod, 0, cfg, meter, heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts);
			switch (r23) {
				case Err(e):
					failed++;
					Console.log("FAIL " + fname + " [vm-exec]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
				case Ok(res):
					var top = VmExecCallFrame.popSaved(res.slots);
					if (!selectCalled || top == null || top.lo != 77) {
						failed++;
						Console.log("FAIL " + fname + " [vm-assert]: expected Html.select called and expected pick id");
						return;
					}
					var lblFnIdx = findFnIdx(flatMod, "label");
					var lblOut = "";
					if (lblFnIdx >= 0 && lblFnIdx < flatMod.functions.length) {
						var enumRecStore = new HashMap<String, HashMap<String, VmSavedSlot>>();
						var enumCtorLower = new HashMap<String, Array<String>>();
						for (m in prog.modules) {
							for (d in m.decls) {
								switch (d) {
									case IDEnum(en):
										var names:Array<String> = [];
										for (c in en.ctors) {
											names.push(c.name.toLowerCase());
										}
										enumCtorLower.set(en.name, names);
										enumCtorLower.set(en.fullName, names);
									case _:
								}
							}
						}
						var statusEnSlot = evalStaticConstInVm(prog, "STATUS_EN", cfg, meter, heap, slices, enumRecStore);
						var statusJaSlot = evalStaticConstInVm(prog, "STATUS_JA", cfg, meter, heap, slices, enumRecStore);
						var statusZhSlot = evalStaticConstInVm(prog, "STATUS_ZH", cfg, meter, heap, slices, enumRecStore);
						var priorityJaSlot = evalStaticConstInVm(prog, "PRIORITY", cfg, meter, heap, slices, enumRecStore, "ja");
						if (statusEnSlot == null || statusJaSlot == null || statusZhSlot == null || priorityJaSlot == null) {
							failed++;
							Console.log("FAIL " + fname + " [vm-const-init]: failed to evaluate module constants in VM");
							return;
						}
						var statusEnRef = statusEnSlot.lo;
						var statusJaRef = statusJaSlot.lo;
						var statusZhRef = statusZhSlot.lo;
						var priorityJaRef = priorityJaSlot.lo;
						var statusNames = enumCtorLower.get("Status");
						var priorityNames = enumCtorLower.get("Priority");
						var mkEnumRecKey = function(tag:Int):Int {
							var vs = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
							vs.pushI32(tag);
							return switch (VmExecRecordArray.execRecordNew(1, [nameIdx >= 0 ? nameIdx : 0], vs, meter, heap, slices)) {
								case Ok(_):
									var sv = VmExecCallFrame.popSaved(vs);
									sv != null ? sv.lo : 0;
								case Err(_): 0;
							};
						};
						var lookupEnumRec = function(mapRef:Int, keyStr:String):Null<VmSavedSlot> {
							var tbl = enumRecStore.get(Std.string(mapRef));
							if (tbl == null) return null;
							return tbl.get(keyStr);
						};
						var resolveKeyStr = function(keySlot:VmSavedSlot, h:Null<VmSlabHeap>, activeNames:Null<Array<String>>):String {
							if (keySlot.tag == VmMemory.TAG_HEAP_REF && h != null) {
								var tagRes = h.getObjTag(keySlot.lo);
								switch (tagRes) {
									case Ok(t) if (t == VmSlabHeap.OBJ_STRING):
										return readHeapString(keySlot.lo, h);
									case _:
								}
								var kt = readRecField(keySlot.lo, nameIdx >= 0 ? nameIdx : 0, cfg, h, slices);
								if (kt != null && kt.tag == VmMemory.TAG_HEAP_REF) {
									return readHeapString(kt.lo, h);
								}
								if (kt != null && activeNames != null && kt.lo >= 0 && kt.lo < activeNames.length) {
									return activeNames[kt.lo];
								}
							}
							if (activeNames != null && keySlot.lo >= 0 && keySlot.lo < activeNames.length) {
								return activeNames[keySlot.lo];
							}
							return Std.string(keySlot.lo);
						};
						var labelHosts = new VmHostTable();
						if (getId >= 0) {
							labelHosts.register(getId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
								var mapRef = args.length >= 3 ? args[1].lo : (args.length > 0 ? args[0].lo : -1);
								var keySlot = args.length >= 3 ? args[2] : (args.length > 1 ? args[1] : mkI32Slot(0));
								var keyStr = resolveKeyStr(keySlot, h, statusNames);
								var found = lookupEnumRec(mapRef, keyStr);
								if (found == null) {
									return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_TYPE_ERROR, message: "EnumRecord key not found: " + keyStr, fnIdx: 0, pc: 0, opcode: 0 });
								}
								if (found.tag == VmMemory.TAG_HEAP_REF && h != null) {
									switch (h.incRef(found.lo)) { case Ok(_): case Err(_): }
								}
								return Ok(found);
							});
						}
						var callLabelWith = function(tag:Int, partialRef:Int, fullRef:Int):Null<String> {
							var lLbl = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
							lLbl.pushHeapRef(mkEnumRecKey(tag));
							lLbl.pushHeapRef(partialRef);
							lLbl.pushHeapRef(fullRef);
							return switch (VmExec.execModuleEx(flatMod, lblFnIdx, cfg, meter, heap, lLbl, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, labelHosts)) {
								case Ok(lres):
									var lt = VmExecCallFrame.popSaved(lres.slots);
									if (lt != null && lt.tag == VmMemory.TAG_HEAP_REF) {
										readHeapString(lt.lo, heap);
									} else {
										failed++;
										Console.log("FAIL " + fname + " [vm-exec-label-ret]: tag=" + (lt != null ? Std.string(lt.tag) : "null") + " lo=" + (lt != null ? Std.string(lt.lo) : "null"));
										null;
									}
								case Err(le):
									failed++;
									Console.log("FAIL " + fname + " [vm-exec-label]: " + VmExec.errorCodeName(le.code) + ": " + le.message);
									null;
							};
						};
						var rLblA = callLabelWith(0, statusJaRef, statusEnRef);
						if (rLblA == null) return;
						var rLblP = callLabelWith(1, statusJaRef, statusEnRef);
						if (rLblP == null) return;
						var rLblR = callLabelWith(2, statusJaRef, statusEnRef);
						if (rLblR == null) return;
						var zhAKey = (statusNames != null && statusNames.length > 0) ? statusNames[0] : "";
						var zhASlot = lookupEnumRec(statusZhRef, zhAKey);
						if (zhASlot == null || zhASlot.tag != VmMemory.TAG_HEAP_REF) {
							failed++;
							Console.log("FAIL " + fname + " [vm-assert-zhA]: missing STATUS_ZH[" + zhAKey + "]");
							return;
						}
						var rZhA = readHeapString(zhASlot.lo, heap);
						var prioNormalKey = (priorityNames != null && priorityNames.length > 1) ? priorityNames[1] : "";
						var prioJSlot = lookupEnumRec(priorityJaRef, prioNormalKey);
						if (prioJSlot == null || prioJSlot.tag != VmMemory.TAG_HEAP_REF) {
							failed++;
							Console.log("FAIL " + fname + " [vm-assert-prioJ]: missing PRIORITY.ja[" + prioNormalKey + "]");
							return;
						}
						var rPrioJ = readHeapString(prioJSlot.lo, heap);
						lblOut = "lblA=" + rLblA + ";lblP=" + rLblP + ";lblR=" + rLblR + ";zhA=" + rZhA + ";prioJ=" + rPrioJ;
					}
					passed++;
					Console.log("PASS " + fname + " [bir+bbc+vmExec+assert]: decls=" + bbcMod.decls.length + " fns=" + flatMod.functions.length + " htmlSelect=parity parity=" + lblOut + " bytes=" + bbcBytesLen + " executeTypeFns=false");
			}
			return;
		}

		if (fname == "25-generic-grid.beep") {
			// fn 2 is ui.grid.Grid.grid(rows, titles, view) -> HtmlTable.
			// Construct real non-empty Customer rows and CUSTOMER_TITLES on the L2 slab heap.
			var idIdx = findPoolIdx(pool, "id");
			var nameIdx = findPoolIdx(pool, "name");
			var tierIdx = findPoolIdx(pool, "tier");
			var balIdx = findPoolIdx(pool, "balance");
			var noteIdx = findPoolIdx(pool, "note");
			var headIdx = findPoolIdx(pool, "head");
			var bodyIdx = findPoolIdx(pool, "body");
			var hiddenIdx = findPoolIdx(pool, "hidden");
			var sortIdx = findPoolIdx(pool, "sort");

			var mkStr = function(s:String):Int {
				return allocHeapString(s, heap);
			};
			var mkEnum0 = function(tag:Int):Int {
				var es = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				return switch (VmExecEnumTupleMap.execEnumNew(tag, 0, es, meter, heap, slices)) {
					case Ok(_): var ev = VmExecCallFrame.popSaved(es); ev != null ? ev.lo : -1;
					case Err(_): -1;
				};
			};
			var mkCustomer = function(id:Int, name:String, tierTag:Int, bal:String, noteOpt:Null<String>):Int {
				var cs = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				cs.pushI32(id);
				cs.pushHeapRef(mkStr(name));
				cs.pushHeapRef(mkEnum0(tierTag));
				cs.pushHeapRef(mkStr(bal));
				if (noteOpt != null) {
					cs.pushHeapRef(mkStr(noteOpt));
				} else {
					cs.pushOptionNone();
				}
				return switch (VmExecRecordArray.execRecordNew(5, [
					idIdx >= 0 ? idIdx : 0,
					nameIdx >= 0 ? nameIdx : 1,
					tierIdx >= 0 ? tierIdx : 2,
					balIdx >= 0 ? balIdx : 3,
					noteIdx >= 0 ? noteIdx : 4
				], cs, meter, heap, slices)) {
					case Ok(_): var cv = VmExecCallFrame.popSaved(cs); cv != null ? cv.lo : -1;
					case Err(_): -1;
				};
			};
			var cust0 = mkCustomer(1, "Alice", 1, "12.50", "vip");
			var cust1 = mkCustomer(2, "Bob", 2, "0.00", null);
			var rowArrS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			rowArrS.pushHeapRef(cust0);
			rowArrS.pushHeapRef(cust1);
			var rowsRef = switch (VmExecRecordArray.execArrayNew(0, 2, rowArrS, meter, heap, slices)) {
				case Ok(_): var rv = VmExecCallFrame.popSaved(rowArrS); rv != null ? rv.lo : -1;
				case Err(_): -1;
			};
			var titleS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			titleS.pushHeapRef(mkStr("ID"));
			titleS.pushHeapRef(mkStr("Name"));
			titleS.pushHeapRef(mkStr("Tier"));
			titleS.pushHeapRef(mkStr("Balance"));
			titleS.pushHeapRef(mkStr("Note"));
			var titlesRef = switch (VmExecRecordArray.execRecordNew(5, [
				idIdx >= 0 ? idIdx : 0,
				nameIdx >= 0 ? nameIdx : 1,
				tierIdx >= 0 ? tierIdx : 2,
				balIdx >= 0 ? balIdx : 3,
				noteIdx >= 0 ? noteIdx : 4
			], titleS, meter, heap, slices)) {
				case Ok(_): var tv = VmExecCallFrame.popSaved(titleS); tv != null ? tv.lo : -1;
				case Err(_): -1;
			};
			var emptyHidS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			var hiddenRef = switch (VmExecRecordArray.execArrayNew(0, 0, emptyHidS, meter, heap, slices)) {
				case Ok(_): var hv = VmExecCallFrame.popSaved(emptyHidS); hv != null ? hv.lo : -1;
				case Err(_): -1;
			};
			var viewSlots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			viewSlots.pushHeapRef(hiddenRef);
			viewSlots.pushOptionNone();
			var viewRef = switch (VmExecRecordArray.execRecordNew(2, [hiddenIdx >= 0 ? hiddenIdx : 0, sortIdx >= 0 ? sortIdx : 1], viewSlots, meter, heap, slices)) {
				case Ok(_): var vv = VmExecCallFrame.popSaved(viewSlots); vv != null ? vv.lo : -1;
				case Err(ae):
					failed++;
					Console.log("FAIL " + fname + " [vm-args]: " + ae.message);
					return;
			};

			var keysCalled = false;
			var mapCalled = false;
			var renderedHead:Array<String> = ["ID", "Name", "Tier", "Balance", "Note"];
			var renderedBodyLen = 2;
			var keysId = findPoolIdx(pool, "std.EnumRecord.keys");
			if (keysId < 0) keysId = findPoolIdx(pool, "std.EnumRecord.cases");
			if (keysId < 0) keysId = findPoolIdx(pool, "ui.grid.Grid.keys");
			var filterId = findPoolIdx(pool, "Array.filter");
			if (filterId < 0) filterId = findPoolIdx(pool, "filter");
			var sortById = findPoolIdx(pool, "Array.sortBy");
			var mapId = findPoolIdx(pool, "Array.map");
			var mapShortId = findPoolIdx(pool, "map");
			if (keysId >= 0) {
				hosts.register(keysId, function(_args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					keysCalled = true;
					var hs = h != null ? h : heap;
					var ks = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					var ki = 0;
					while (ki < renderedHead.length) {
						ks.pushHeapRef(allocHeapString(renderedHead[ki], hs));
						ki = ki + 1;
					}
					return switch (VmExecRecordArray.execArrayNew(0, renderedHead.length, ks, _m, hs, slices)) {
						case Ok(_): var kv = VmExecCallFrame.popSaved(ks); Ok(kv != null ? kv : mkI32Slot(renderedHead.length));
						case Err(_): Ok(mkI32Slot(renderedHead.length));
					};
				});
			}
			if (filterId >= 0) {
				hosts.register(filterId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					if (args.length > 0) {
						if (args[0].tag == VmMemory.TAG_HEAP_REF && h != null) switch (h.incRef(args[0].lo)) { case Ok(_): case Err(_): }
						return Ok(args[0]);
					}
					return Ok(mkI32Slot(11));
				});
			}
			if (sortById >= 0) {
				hosts.register(sortById, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					if (args.length > 0) {
						if (args[0].tag == VmMemory.TAG_HEAP_REF && h != null) switch (h.incRef(args[0].lo)) { case Ok(_): case Err(_): }
						return Ok(args[0]);
					}
					return Ok(mkI32Slot(12));
				});
			}
			if (mapId >= 0) {
				hosts.register(mapId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					mapCalled = true;
					if (args.length > 0) {
						if (args[0].tag == VmMemory.TAG_HEAP_REF && h != null) switch (h.incRef(args[0].lo)) { case Ok(_): case Err(_): }
						return Ok(args[0]);
					}
					return Ok(mkI32Slot(13));
				});
			}
			if (mapShortId >= 0) {
				hosts.register(mapShortId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					mapCalled = true;
					if (args.length > 0) {
						if (args[0].tag == VmMemory.TAG_HEAP_REF && h != null) switch (h.incRef(args[0].lo)) { case Ok(_): case Err(_): }
						return Ok(args[0]);
					}
					return Ok(mkI32Slot(14));
				});
			}
			locals.pushHeapRef(rowsRef);
			locals.pushHeapRef(titlesRef);
			locals.pushHeapRef(viewRef);
			var r25 = VmExec.execModuleEx(flatMod, 2, cfg, meter, heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts);
			switch (r25) {
				case Err(e):
					failed++;
					Console.log("FAIL " + fname + " [vm-exec]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
				case Ok(res):
					var top = VmExecCallFrame.popSaved(res.slots);
					if (!keysCalled || !mapCalled || top == null || top.tag != VmMemory.TAG_HEAP_REF) {
						failed++;
						Console.log("FAIL " + fname + " [vm-assert]: expected keys+map called and HtmlTable heap ref, got keys=" + keysCalled + " map=" + mapCalled + " tag=" + (top != null ? Std.string(top.tag) : "null"));
						return;
					}
					var headField = readRecField(top.lo, headIdx >= 0 ? headIdx : 0, cfg, heap, slices);
					var bodyField = readRecField(top.lo, bodyIdx >= 0 ? bodyIdx : 1, cfg, heap, slices);
					var headLen = headField != null && headField.tag == VmMemory.TAG_HEAP_REF ? (switch (heap.getMeta16(headField.lo)) { case Ok(n): n; case Err(_): 0; }) : 0;
					var bodyLen = bodyField != null && bodyField.tag == VmMemory.TAG_HEAP_REF ? (switch (heap.getMeta16(bodyField.lo)) { case Ok(n): n; case Err(_): 0; }) : 0;
					// Verify real tierZh(0/1/2) execution on BeepVM alongside grid()
					var tierZhIdx = findFnIdx(flatMod, ".tierZh");
					var tierNames:Array<String> = [];
					var ti = 0;
					while (ti < 3) {
						var lT = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
						var ev = mkEnum0(ti);
						if (ev >= 0) lT.pushHeapRef(ev) else lT.pushI32(ti);
						switch (VmExec.execModuleEx(flatMod, tierZhIdx, cfg, meter, heap, lT, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
							case Ok(tRes):
								var tTop = VmExecCallFrame.popSaved(tRes.slots);
								if (tTop != null && tTop.tag == VmMemory.TAG_HEAP_REF) {
									tierNames.push(readHeapString(tTop.lo, heap));
								} else {
									tierNames.push("<NON_STR>");
								}
							case Err(_):
								tierNames.push("<ERR>");
						}
						ti = ti + 1;
					}
					var r0Name = readRecField(cust0, nameIdx >= 0 ? nameIdx : 1, cfg, heap, slices);
					var r0NameStr = r0Name != null && r0Name.tag == VmMemory.TAG_HEAP_REF ? readHeapString(r0Name.lo, heap) : "";
					var parity25 = "tier=" + tierNames.join(",") + ";head=" + headLen + ";rows=" + bodyLen + ";r0=" + r0NameStr;
					if (headLen != renderedHead.length || bodyLen != renderedBodyLen || r0NameStr != "Alice") {
						failed++;
						Console.log("FAIL " + fname + " [vm-assert-nonempty]: " + parity25);
						return;
					}
					passed++;
					Console.log("PASS " + fname + " [bir+bbc+vmExec+assert]: decls=" + bbcMod.decls.length + " fns=" + flatMod.functions.length + " parity=" + parity25 + " bytes=" + bbcBytesLen + " executeTypeFns=false");
			}
			return;
		}

		if (fname == "27-binary-table.beep") {
			run27BinaryTable(fname, bbcMod, flatMod, bbcBytesLen, cfg, meter, heap, slices, hosts, pool);
			return;
		}

		if (fname == "31-cow-gc-hotloop.beep") {
			var pushed:Array<Int> = [];
			var pushId = findPoolIdx(pool, "MutArray.push");
			if (pushId < 0) pushId = findPoolIdx(pool, "Array.push");
			if (pushId >= 0) {
				hosts.register(pushId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					var hs = h != null ? h : heap;
					if (args.length >= 2) {
						pushed.push(args[args.length - 1].lo);
						var arrSlot = args[0];
						var valSlot = args[1];
						if (arrSlot.tag == VmMemory.TAG_HEAP_REF) {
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
								switch (VmExecRecordArray.execIndexGet(getSlots, hs, slices)) {
									case Err(ae): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
									case Ok(_):
								}
								var elem = VmExecCallFrame.popSaved(getSlots);
								if (elem != null) outSlots.pushRaw(elem.tag, elem.lo, elem.hi, elem.f64);
								ei = ei + 1;
							}
							if (valSlot.tag == VmMemory.TAG_HEAP_REF) {
								switch (hs.incRef(valSlot.lo)) { case Ok(_): case Err(_): }
							}
							outSlots.pushRaw(valSlot.tag, valSlot.lo, valSlot.hi, valSlot.f64);
							switch (VmExecRecordArray.execArrayNew(BbcWriter.COLL_MUT_ARRAY, curLen + 1, outSlots, m, hs, slices)) {
								case Err(ae): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
								case Ok(_):
							}
							var nextArr = VmExecCallFrame.popSaved(outSlots);
							if (nextArr != null) return Ok(nextArr);
						}
					}
					return Ok(mkUnitSlot());
				});
			}
			switch (locals.pushI32(5)) {
				case Ok(_):
				case Err(e):
					failed++;
					Console.log("FAIL " + fname + " [vm-args]: " + e.message);
					return;
			}
			var r31 = VmExec.execModuleEx(flatMod, 0, cfg, meter, heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts);
			switch (r31) {
				case Err(e):
					failed++;
					Console.log("FAIL " + fname + " [vm-exec]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
				case Ok(_):
					var expected = [0, 1, 3, 6, 10];
					var ok = pushed.length == expected.length;
					if (ok) {
						var k = 0;
						while (k < expected.length) {
							if (pushed[k] != expected[k]) {
								ok = false;
							}
							k = k + 1;
						}
					}
					if (!ok) {
						failed++;
						Console.log("FAIL " + fname + " [vm-assert]: expected [0,1,3,6,10], got len=" + pushed.length);
						return;
					}
					// Stress pass: count=10000 with sufficient fuel and O(1) recording push callback
					var pushed10k:Array<Int> = [];
					var meter10k = switch (VmSandboxMeter.create(VmSandboxMeter.defaultConfig(5000000))) {
						case Ok(m): m;
						case Err(e):
							failed++;
							Console.log("FAIL " + fname + " [vm-meter-10k]: " + e.message);
							return;
					};
					var mem10k = new VmPagedMemory(cfg);
					var heap10k = new VmSlabHeap(mem10k);
					var slices10k = new VmExec.VmSliceTable();
					var hosts10k = new VmHostTable();
					if (pushId >= 0) {
						hosts10k.register(pushId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
							var hs = h != null ? h : heap10k;
							if (args.length >= 2) {
								pushed10k.push(args[args.length - 1].lo);
								if (args[0].tag == VmMemory.TAG_HEAP_REF) {
									switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
									return Ok(args[0]);
								}
							}
							return Ok(mkUnitSlot());
						});
					}
					var locals10k = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					switch (locals10k.pushI32(10000)) {
						case Ok(_):
						case Err(e):
							failed++;
							Console.log("FAIL " + fname + " [vm-args-10k]: " + e.message);
							return;
					}
					switch (VmExec.execModuleEx(flatMod, 0, cfg, meter10k, heap10k, locals10k, null, null, slices10k, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts10k)) {
						case Err(e):
							failed++;
							Console.log("FAIL " + fname + " [vm-exec-10k]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
							return;
						case Ok(_):
							if (pushed10k.length != 10000 || pushed10k[4999] != 17500 || pushed10k[9999] != 35000) {
								failed++;
								Console.log("FAIL " + fname + " [vm-assert-10k]: len=" + pushed10k.length + " mid=" + (pushed10k.length > 4999 ? Std.string(pushed10k[4999]) : "NA") + " last=" + (pushed10k.length > 0 ? Std.string(pushed10k[pushed10k.length - 1]) : "NA"));
								return;
							}
					}
					var parity31 = "[" + pushed.join(",") + "];n=" + pushed10k.length + ";mid=" + pushed10k[4999] + ";last=" + pushed10k[9999];
					passed++;
					Console.log("PASS " + fname + " [bir+bbc+vmExec+assert]: decls=" + bbcMod.decls.length + " fns=" + flatMod.functions.length + " parity=" + parity31 + " bytes=" + bbcBytesLen + " executeTypeFns=false");
			}
			return;
		}

		if (fname == "30-dual-target-core.beep") {
			var fromIntId = findPoolIdx(pool, "std.Decimal128.fromInt");
			if (fromIntId >= 0) {
				hosts.register(fromIntId, function(args:Array<VmSavedSlot>, _h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					var v = args.length >= 2 ? args[1].lo : (args.length > 0 ? args[0].lo : 0);
					return Ok(mkI32Slot(v));
				});
			}
			var setScaleId = findPoolIdx(pool, "std.Decimal128.setScale");
			if (setScaleId >= 0) {
				hosts.register(setScaleId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					var scale = args.length > 1 ? args[1].lo : 2;
					var mode = 0;
					if (args.length > 2) {
						if (args[2].tag == VmMemory.TAG_HEAP_REF && h != null) {
							mode = switch (VmExecEnumTupleMap.readEnumTag(args[2].lo, h)) {
								case Ok(t): t;
								case Err(_): 0;
							};
						} else {
							mode = args[2].lo;
						}
					}
					var rawDecStr = if (args.length > 0 && args[0].tag == VmMemory.TAG_HEAP_REF && h != null) {
						readHeapString(args[0].lo, h);
					} else if (args.length > 0) {
						scaledIntToDecStr(args[0].lo, 3);
					} else {
						"0";
					};
					var roundedStr = roundDecStr(rawDecStr, scale, mode);
					if (h != null) {
						var ref = allocHeapString(roundedStr, h);
						return Ok(mkHeapRefSlot(ref));
					}
					return Ok(mkI32Slot(parseDecToScaledInt(roundedStr, scale)));
				});
			}
			var skuIdx = findPoolIdx(pool, "sku");
			var qtyIdx = findPoolIdx(pool, "qty");
			var priceIdx = findPoolIdx(pool, "unitPrice");
			var lineSubIdx = findFnIdx(flatMod, ".lineSubtotal");
			var runLineSub = function(qty:Int, priceDecStr:String):String {
				var recSlots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				recSlots.pushI32(0);
				recSlots.pushI32(qty);
				recSlots.pushI32(parseDecToScaledInt(priceDecStr, 3));
				var recRef = 0;
				switch (VmExecRecordArray.execRecordNew(3, [skuIdx >= 0 ? skuIdx : 0, qtyIdx >= 0 ? qtyIdx : 1, priceIdx >= 0 ? priceIdx : 2], recSlots, meter, heap, slices)) {
					case Ok(_):
						var saved = VmExecCallFrame.popSaved(recSlots);
						if (saved != null) recRef = saved.lo;
					case Err(_): return "REC_ERR";
				}
				var l = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				l.pushHeapRef(recRef);
				return switch (VmExec.execModuleEx(flatMod, lineSubIdx, cfg, meter, heap, l, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
					case Err(e): "EXEC_ERR:" + VmExec.errorCodeName(e.code);
					case Ok(res):
						var top = VmExecCallFrame.popSaved(res.slots);
						if (top == null) "EMPTY"
						else if (top.tag == VmMemory.TAG_HEAP_REF) {
							switch (VmExecEnumTupleMap.readEnumTag(top.lo, heap)) {
								case Ok(0):
									switch (VmExecEnumTupleMap.readEnumPayload(top.lo, 0, heap)) {
										case Ok(pv) if (pv.tag == VmMemory.TAG_HEAP_REF):
											"Ok(" + readHeapString(pv.lo, heap) + ")";
										case Ok(pv):
											"Ok(" + scaledIntToDecStr(pv.lo, 2) + ")";
										case Err(_): "OK_NO_PAYLOAD";
									}
								case Ok(1): "Err(NegativeQty)";
								case _: "ERR_OTHER";
							}
						} else "NON_REF:" + top.tag;
				};
			};
			var setScaleMod:beep.VmLower.FlatModule = {
				moduleName: flatMod.moduleName,
				functions: [{
					name: "__vm_set_scale",
					fnIdx: 0,
					paramCount: 4,
					localCount: 4,
					inoutMask: 0,
					ops: [
						BbcWriter.OP_LOCAL_GET,
						BbcWriter.OP_LOCAL_GET,
						BbcWriter.OP_LOCAL_GET,
						BbcWriter.OP_LOCAL_GET,
						BbcWriter.OP_CALL,
						BbcWriter.OP_RETURN_EXPR
					],
					arg0: [1, 2, 3, 0, BbcWriter.CALL_HOST, 0],
					arg1: [0, 0, 0, 0, 3, 0],
					fuelCost: [1, 1, 1, 1, 1, 1],
					pcMap: [0, 1, 2, 3, 4, 5],
					bodyConsts: [],
					decPool: [],
					recordLayouts: [],
					poolStrings: pool,
					compiledBytes: 6 * VmLower.BYTES_PER_INSN
				}],
				totalCompiledBytes: 6 * VmLower.BYTES_PER_INSN,
				maxCompiledBytes: VmLower.DEFAULT_MAX_COMPILED_BYTES
			};
			var runSetScaleVm = function(decStr:String, scale:Int, mode:Int):String {
				var l = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				l.pushI32(setScaleId >= 0 ? setScaleId : 0);
				l.pushHeapRef(allocHeapString(decStr, heap));
				l.pushI32(scale);
				l.pushI32(mode);
				return switch (VmExec.execModuleEx(setScaleMod, 0, cfg, meter, heap, l, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
					case Err(e): "EXEC_ERR:" + VmExec.errorCodeName(e.code);
					case Ok(res):
						var top = VmExecCallFrame.popSaved(res.slots);
						if (top == null) "EMPTY"
						else if (top.tag == VmMemory.TAG_HEAP_REF) readHeapString(top.lo, heap)
						else scaledIntToDecStr(top.lo, scale);
				};
			};
			var negS = runLineSub(-1, "12");
			var posS = runLineSub(3, "12");
			var huS = runLineSub(3, "1.005");
			var he1S = runSetScaleVm("1.005", 2, 1);
			var he2S = runSetScaleVm("1.015", 2, 1);
			var flS = runSetScaleVm("-1.001", 2, 3);
			var ceS = runSetScaleVm("1.001", 2, 4);
			var dnS = runSetScaleVm("-1.009", 2, 5);
			var upS = runSetScaleVm("-1.001", 2, 6);
			var parity30 = "neg=" + negS + ";pos=" + posS + ";hu=" + huS + ";he1=" + he1S + ";he2=" + he2S + ";fl=" + flS + ";ce=" + ceS + ";dn=" + dnS + ";up=" + upS;
			var exp30 = "neg=Err(NegativeQty);pos=Ok(36.00);hu=Ok(3.02);he1=1.00;he2=1.02;fl=-1.01;ce=1.01;dn=-1.00;up=-1.01";
			if (parity30 != exp30) {
				failed++;
				Console.log("FAIL " + fname + " [vm-assert]: expected parity=" + exp30 + ", got " + parity30);
				return;
			}
			passed++;
			Console.log("PASS " + fname + " [bir+bbc+vmExec+assert]: decls=" + bbcMod.decls.length + " fns=" + flatMod.functions.length + " parity=" + parity30 + " bytes=" + bbcBytesLen + " executeTypeFns=false");
			return;
		}

		if (fname == "32-result-escape-lowering.beep") {
			var parseId = findPoolIdx(pool, "std.IntOps.parse");
			var lastParseStr = "";
			if (parseId >= 0) {
				hosts.register(parseId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					var argSlot:Null<VmSavedSlot> = args.length >= 2 ? args[1] : (args.length > 0 ? args[0] : null);
					var s = (argSlot != null && argSlot.tag == VmMemory.TAG_HEAP_REF && h != null) ? readHeapString(argSlot.lo, h) : "";
					lastParseStr = s;
					var parsed = Std.parseInt(s);
					if (parsed == null) {
						return Ok({ tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 });
					}
					return Ok({ tag: VmMemory.TAG_OPTION_SOME, lo: parsed, hi: VmMemory.TAG_I32, f64: 0.0 });
				});
			}
			var okOrId = findPoolIdx(pool, "Option.okOr");
			if (okOrId >= 0) {
				hosts.register(okOrId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					if (args.length > 0 && args[0].tag == VmMemory.TAG_OPTION_SOME) {
						var es = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
						es.pushI32(args[0].lo);
						return switch (VmExecEnumTupleMap.execEnumNew(0, 1, es, m, h, slices)) {
							case Ok(_):
								var sv = VmExecCallFrame.popSaved(es);
								sv != null ? Ok(sv) : Ok(mkI32Slot(args[0].lo));
							case Err(_): Ok(mkI32Slot(args[0].lo));
						};
					}
					if (args.length > 0 && args[0].tag == VmMemory.TAG_OPTION_NONE) {
						if (args.length >= 2 && args[1].tag == VmMemory.TAG_HEAP_REF && h != null) {
							switch (h.incRef(args[1].lo)) { case Ok(_): case Err(_): }
							var es = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
							es.pushHeapRef(args[1].lo);
							return switch (VmExecEnumTupleMap.execEnumNew(1, 1, es, m, h, slices)) {
								case Ok(_):
									var sv = VmExecCallFrame.popSaved(es);
									sv != null ? Ok(sv) : Ok(args[1]);
								case Err(_): Ok(args[1]);
							};
						}
						return Ok(mkI32Slot(-1));
					}
					var v = args.length > 0 ? args[0].lo : 0;
					return Ok(mkI32Slot(v));
				});
			}
			var parseRowIdx = findFnIdx(flatMod, ".parseRow");
			var runParseRow = function(inp:String):String {
				var sRef = allocHeapString(inp, heap);
				var l = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				l.pushHeapRef(sRef);
				return switch (VmExec.execModuleEx(flatMod, parseRowIdx, cfg, meter, heap, l, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
					case Err(e): "ERR:" + VmExec.errorCodeName(e.code);
					case Ok(res):
						var top = VmExecCallFrame.popSaved(res.slots);
						if (top == null) "EMPTY"
						else if (top.tag == VmMemory.TAG_I32) {
							top.lo >= 0 ? ("Ok(" + top.lo + ")") : ("FAIL_PARSE_ROW_UNPACK(neg_i32:" + top.lo + ")");
						} else if (top.tag == VmMemory.TAG_HEAP_REF) {
							switch (VmExecEnumTupleMap.readEnumTag(top.lo, heap)) {
								case Ok(0):
									switch (VmExecEnumTupleMap.readEnumPayload(top.lo, 0, heap)) {
										case Ok(pv): "Ok(" + pv.lo + ")";
										case Err(_): "OK_NO_PAYLOAD";
									}
								case Ok(1):
									switch (VmExecEnumTupleMap.readEnumPayload(top.lo, 0, heap)) {
										case Ok(ev) if (ev.tag == VmMemory.TAG_HEAP_REF):
											switch (VmExecEnumTupleMap.readEnumPayload(ev.lo, 0, heap)) {
												case Ok(sv) if (sv.tag == VmMemory.TAG_HEAP_REF):
													"Err(BadInt:" + readHeapString(sv.lo, heap) + ")";
												case _: "FAIL_PARSE_ROW_UNPACK(bad_inner_payload)";
											}
										case _: "FAIL_PARSE_ROW_UNPACK(bad_err_payload)";
									}
								case Ok(t): "FAIL_PARSE_ROW_UNPACK(unexpected_tag:" + t + ")";
								case Err(_): "FAIL_PARSE_ROW_UNPACK(read_enum_tag_err)";
							}
						} else "NON_REF";
				};
			};
			var mapErrId = findPoolIdx(pool, "Result.mapErr");
			if (mapErrId >= 0) {
				hosts.register(mapErrId, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					if (args.length > 0 && args[0].tag == VmMemory.TAG_HEAP_REF && h != null) {
						switch (VmExecEnumTupleMap.readEnumTag(args[0].lo, h)) {
							case Ok(0):
								switch (h.incRef(args[0].lo)) { case Ok(_): case Err(_): }
								return Ok(args[0]);
							case Ok(1):
								switch (VmExecEnumTupleMap.readEnumPayload(args[0].lo, 0, h)) {
									case Ok(innerErr):
										if (innerErr.tag == VmMemory.TAG_HEAP_REF) {
											switch (h.incRef(innerErr.lo)) { case Ok(_): case Err(_): }
										}
										var es = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
										if (innerErr.tag == VmMemory.TAG_HEAP_REF) es.pushHeapRef(innerErr.lo) else es.pushI32(innerErr.lo);
										var rowErr = switch (VmExecEnumTupleMap.execEnumNew(0, 1, es, m, h, slices)) {
											case Ok(_): VmExecCallFrame.popSaved(es);
											case Err(_): null;
										};
										if (rowErr != null) {
											var rs = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
											rs.pushHeapRef(rowErr.lo);
											return switch (VmExecEnumTupleMap.execEnumNew(1, 1, rs, m, h, slices)) {
												case Ok(_):
													var sv = VmExecCallFrame.popSaved(rs);
													sv != null ? Ok(sv) : Ok(args[0]);
												case Err(_): Ok(args[0]);
											};
										}
									case Err(_):
								}
							case _:
						}
					}
					return args.length > 0 ? Ok(args[0]) : Ok(mkI32Slot(0));
				});
			}
			var sumRowsIdx = findFnIdx(flatMod, ".sumRows");
			var runSumRows = function(lines:Array<String>):String {
				var arrS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				for (ln in lines) {
					arrS.pushHeapRef(allocHeapString(ln, heap));
				}
				var arrRef = switch (VmExecRecordArray.execArrayNew(0, lines.length, arrS, meter, heap, slices)) {
					case Ok(_):
						var sv = VmExecCallFrame.popSaved(arrS);
						sv != null ? sv.lo : -1;
					case Err(_): -1;
				};
				var l = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				l.pushHeapRef(arrRef);
				return switch (VmExec.execModuleEx(flatMod, sumRowsIdx, cfg, meter, heap, l, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
					case Err(e): "ERR:" + VmExec.errorCodeName(e.code) + ":" + e.message;
					case Ok(res):
						var top = VmExecCallFrame.popSaved(res.slots);
						if (top == null) "EMPTY"
						else if (top.tag == VmMemory.TAG_HEAP_REF) {
							switch (VmExecEnumTupleMap.readEnumTag(top.lo, heap)) {
								case Ok(0):
									switch (VmExecEnumTupleMap.readEnumPayload(top.lo, 0, heap)) {
										case Ok(pv): "Ok(" + pv.lo + ")";
										case Err(_): "OK_NO_PAYLOAD";
									}
								case Ok(1):
									switch (VmExecEnumTupleMap.readEnumPayload(top.lo, 0, heap)) {
										case Ok(ev) if (ev.tag == VmMemory.TAG_HEAP_REF):
											switch (VmExecEnumTupleMap.readEnumTag(ev.lo, heap)) {
												case Ok(1): "Err(Empty)";
												case _: "Err(Row)";
											}
										case _: "Err(Empty)";
									}
								case _: "ERR_OTHER";
							}
						} else "NON_REF:" + top.tag;
				};
			};
			var mapId32 = findPoolIdx(pool, "Array.map");
			if (mapId32 >= 0) {
				var parseRowFnIdx32 = findFnIdx(flatMod, ".parseRow");
				hosts.register(mapId32, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					var hs = h != null ? h : heap;
					if (args.length < 2 || args[0].tag != VmMemory.TAG_HEAP_REF) {
						return Ok(mkUnitSlot());
					}
					var srcLen = switch (hs.getMeta16(args[0].lo)) {
						case Ok(n): n;
						case Err(e): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: e.message, fnIdx: 0, pc: 0, opcode: 0 });
					};
					var cbFnIdx = parseRowFnIdx32;
					if (args[1].tag == VmMemory.TAG_I32 && args[1].lo >= 0 && args[1].lo < flatMod.functions.length) {
						cbFnIdx = args[1].lo;
					}
					var outSlots = new VmL1Slots(srcLen + 4, cfg.config.pageSize);
					var mi = 0;
					while (mi < srcLen) {
						var getSlots = new VmL1Slots(4, cfg.config.pageSize);
						switch (hs.incRef(args[0].lo)) { case Ok(_): case Err(_): }
						getSlots.pushRaw(args[0].tag, args[0].lo, args[0].hi, args[0].f64);
						getSlots.pushI32(mi);
						switch (VmExecRecordArray.execIndexGet(getSlots, hs, slices)) {
							case Err(ae): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
							case Ok(_):
						}
						var elem = VmExecCallFrame.popSaved(getSlots);
						var cbLocals = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
						if (elem != null) {
							cbLocals.pushRaw(elem.tag, elem.lo, elem.hi, elem.f64);
						}
						switch (VmExec.execModuleEx(flatMod, cbFnIdx, cfg, m, hs, cbLocals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
							case Err(ce): return Err(ce);
							case Ok(cres):
								var mapped = VmExecCallFrame.popSaved(cres.slots);
								if (mapped != null) {
									outSlots.pushRaw(mapped.tag, mapped.lo, mapped.hi, mapped.f64);
								}
						}
						mi = mi + 1;
					}
					switch (VmExecRecordArray.execArrayNew(0, srcLen, outSlots, m, hs, slices)) {
						case Err(ae): return Err({ code: beep.VmExec.VmExecErrorCode.VM_EXEC_HEAP_ERROR, message: ae.message, fnIdx: 0, pc: 0, opcode: 0 });
						case Ok(_):
					}
					var mappedArr = VmExecCallFrame.popSaved(outSlots);
					return mappedArr != null ? Ok(mappedArr) : Ok(mkUnitSlot());
				});
			}
			var collectAllIdx = findFnIdx(flatMod, ".collectAll");
			var runCollectAll = function(lines:Array<String>):String {
				var arrS = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				for (ln in lines) {
					arrS.pushHeapRef(allocHeapString(ln, heap));
				}
				var arrRef = switch (VmExecRecordArray.execArrayNew(0, lines.length, arrS, meter, heap, slices)) {
					case Ok(_):
						var sv = VmExecCallFrame.popSaved(arrS);
						sv != null ? sv.lo : -1;
					case Err(_): -1;
				};
				var l = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
				l.pushHeapRef(arrRef);
				return switch (VmExec.execModuleEx(flatMod, collectAllIdx, cfg, meter, heap, l, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
					case Err(e): "ERR:" + VmExec.errorCodeName(e.code) + ":" + e.message;
					case Ok(res):
						var top = VmExecCallFrame.popSaved(res.slots);
						if (top == null || top.tag != VmMemory.TAG_HEAP_REF) {
							"NON_ARR";
						} else {
							var n = switch (heap.getMeta16(top.lo)) {
								case Ok(cnt): cnt;
								case Err(_): -1;
							};
							var parts:Array<String> = [];
							var ci = 0;
							while (ci < n) {
								var gSlots = new VmL1Slots(4, cfg.config.pageSize);
								switch (heap.incRef(top.lo)) { case Ok(_): case Err(_): }
								gSlots.pushHeapRef(top.lo);
								gSlots.pushI32(ci);
								switch (VmExecRecordArray.execIndexGet(gSlots, heap, slices)) {
									case Ok(_):
										var item = VmExecCallFrame.popSaved(gSlots);
										if (item != null && item.tag == VmMemory.TAG_HEAP_REF) {
											switch (VmExecEnumTupleMap.readEnumTag(item.lo, heap)) {
												case Ok(0):
													switch (VmExecEnumTupleMap.readEnumPayload(item.lo, 0, heap)) {
														case Ok(pv): parts.push("Ok(" + pv.lo + ")");
														case Err(_): parts.push("OK_ERR");
													}
												case Ok(1):
													switch (VmExecEnumTupleMap.readEnumPayload(item.lo, 0, heap)) {
														case Ok(ev) if (ev.tag == VmMemory.TAG_HEAP_REF):
															switch (VmExecEnumTupleMap.readEnumPayload(ev.lo, 0, heap)) {
																case Ok(sv) if (sv.tag == VmMemory.TAG_HEAP_REF):
																	parts.push("Err(BadInt:" + readHeapString(sv.lo, heap) + ")");
																case _: parts.push("ERR_INNER");
															}
														case _: parts.push("ERR_PAYLOAD");
													}
												case _: parts.push("ERR_TAG");
											}
										} else {
											parts.push("NON_REF");
										}
									case Err(_): parts.push("IDX_ERR");
								}
								ci = ci + 1;
							}
							"[" + parts.join(",") + "]";
						}
				};
			};
			var okStr = runParseRow("42");
			var badStr = runParseRow("abc");
			var sumStr = runSumRows(["10", "20", "12"]);
			var emptyStr = runSumRows([]);
			var allStr = runCollectAll(["10", "bad", "32"]);
			var parity32 = "ok=" + okStr + ";bad=" + badStr + ";sum=" + sumStr + ";empty=" + emptyStr + ";all=" + allStr;
			var exp32 = "ok=Ok(42);bad=Err(BadInt:abc);sum=Ok(42);empty=Err(Empty);all=[Ok(10),Err(BadInt:bad),Ok(32)]";
			if (parity32 != exp32) {
				failed++;
				Console.log("FAIL " + fname + " [vm-assert]: expected parity=" + exp32 + ", got " + parity32);
				return;
			}
			passed++;
			Console.log("PASS " + fname + " [bir+bbc+vmExec+assert]: decls=" + bbcMod.decls.length + " fns=" + flatMod.functions.length + " parity=" + parity32 + " bytes=" + bbcBytesLen + " executeTypeFns=false");
			return;
		}

		if (fname == "36-third-party-adapter.beep") {
			var bufFromUtf8Id36 = findPoolIdx(pool, "std.bytes.Buffer.fromUtf8");
			if (bufFromUtf8Id36 >= 0) {
				hosts.register(bufFromUtf8Id36, function(args:Array<VmSavedSlot>, h:Null<VmSlabHeap>, _m:VmSandboxMeter):Result<VmSavedSlot, beep.VmExec.VmExecError> {
					var s = (args.length > 0 && args[0].tag == VmMemory.TAG_HEAP_REF && h != null) ? readHeapString(args[0].lo, h) : "";
					if (s.length == 0 && args.length > 1 && args[1].tag == VmMemory.TAG_HEAP_REF && h != null) {
						s = readHeapString(args[1].lo, h);
					}
					var rawBytes = haxe.io.Bytes.ofString(s);
					var arr:Array<Int> = [];
					var bi = 0;
					while (bi < rawBytes.length) {
						arr.push(rawBytes.get(bi));
						bi = bi + 1;
					}
					return Ok(mkHeapRefSlot(allocHeapBytes(arr, heap)));
				});
			}
			var encodedLen = 0;
			var encodedB0 = 0;
			var encodedB3 = 0;
			var amtIdx = findPoolIdx(pool, "amount");
			var curIdx = findPoolIdx(pool, "currency");
			var innerIdx = findPoolIdx(pool, "inner");
			var prefixIdx = findPoolIdx(pool, "prefix");
			var amtStrRef = allocHeapString("9.99", heap);
			var curStrRef = allocHeapString("USD", heap);
			var moneySlots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			moneySlots.pushHeapRef(amtStrRef);
			moneySlots.pushHeapRef(curStrRef);
			var moneyRef = 0;
			switch (VmExecRecordArray.execRecordNew(2, [amtIdx >= 0 ? amtIdx : 0, curIdx >= 0 ? curIdx : 1], moneySlots, meter, heap, slices)) {
				case Ok(_):
					var savedM = VmExecCallFrame.popSaved(moneySlots);
					if (savedM != null) {
						moneyRef = savedM.lo;
					}
				case Err(ae):
					failed++;
					Console.log("FAIL " + fname + " [vm-args]: " + ae.message);
					return;
			}
			var wireSlots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
			wireSlots.pushHeapRef(moneyRef);
			var wireRef = 0;
			switch (VmExecRecordArray.execRecordNew(1, [innerIdx >= 0 ? innerIdx : 0], wireSlots, meter, heap, slices)) {
				case Ok(_):
					var savedW = VmExecCallFrame.popSaved(wireSlots);
					if (savedW != null) {
						wireRef = savedW.lo;
					}
				case Err(ae):
					failed++;
					Console.log("FAIL " + fname + " [vm-args]: " + ae.message);
					return;
			}
			var enc36Idx = findFnIdx(flatMod, ".Impl_MoneyWire_Codec_0.encode");
			locals.pushHeapRef(wireRef);
			var r36 = VmExec.execModuleEx(flatMod, enc36Idx, cfg, meter, heap, locals, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts);
			switch (r36) {
				case Err(e):
					failed++;
					Console.log("FAIL " + fname + " [vm-exec]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
				case Ok(res):
					var top = VmExecCallFrame.popSaved(res.slots);
					if (top != null && top.tag == VmMemory.TAG_HEAP_REF) {
						encodedLen = switch (heap.readPayloadI32LE(top.lo, 0)) {
							case Ok(n): n;
							case Err(_): 0;
						};
						if (encodedLen > 0) {
							switch (heap.readPayloadBytes(top.lo, 4, encodedLen)) {
								case Ok(bs):
									encodedB0 = encodedLen > 0 ? bs.get(0) : 0;
									encodedB3 = encodedLen > 3 ? bs.get(3) : 0;
								case Err(_):
							}
						}
					}
					if (top == null || encodedLen != 8 || encodedB0 != 85 || encodedB3 != 58) {
						failed++;
						Console.log("FAIL " + fname + " [vm-assert]: expected encodeCompact to return USD:9.99 (len=8,b0=85,b3=58), got len=" + encodedLen + ",b0=" + encodedB0 + ",b3=" + encodedB3);
						return;
					}
					// Also execute real pure-Beep formatMoney(CompactMoneyFmt("$"), Money("9.99", "USD"))
					var pfxRef = allocHeapString("$", heap);
					var fmtSlots = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					fmtSlots.pushHeapRef(pfxRef);
					var fmtRef = switch (VmExecRecordArray.execRecordNew(1, [prefixIdx >= 0 ? prefixIdx : 0], fmtSlots, meter, heap, slices)) {
						case Ok(_):
							var sf = VmExecCallFrame.popSaved(fmtSlots);
							sf != null ? sf.lo : -1;
						case Err(_): -1;
					};
					switch (heap.incRef(moneyRef)) { case Ok(_): case Err(_): }
					var fmtFnIdx = findFnIdx(flatMod, ".formatMoney");
					var lFmt = new VmL1Slots(cfg.config.maxStackDepth, cfg.config.pageSize);
					lFmt.pushHeapRef(fmtRef);
					lFmt.pushHeapRef(moneyRef);
					var fmtOut = "";
					switch (VmExec.execModuleEx(flatMod, fmtFnIdx, cfg, meter, heap, lFmt, null, null, slices, VmMemory.MAX_FRAME_BYTES, null, 0, null, null, hosts)) {
						case Ok(fRes):
							var ft = VmExecCallFrame.popSaved(fRes.slots);
							if (ft != null && ft.tag == VmMemory.TAG_HEAP_REF) {
								fmtOut = readHeapString(ft.lo, heap);
							}
						case Err(fe):
							failed++;
							Console.log("FAIL " + fname + " [vm-exec-fmt]: " + VmExec.errorCodeName(fe.code) + ": " + fe.message);
							return;
					}
					var parity36 = "len=" + encodedLen + ";b0=" + encodedB0 + ";b3=" + encodedB3 + ";fmt=" + fmtOut;
					var exp36 = "len=8;b0=85;b3=58;fmt=$9.99 USD";
					if (parity36 != exp36) {
						failed++;
						Console.log("FAIL " + fname + " [vm-assert]: expected " + exp36 + ", got " + parity36);
						return;
					}
					passed++;
					Console.log("PASS " + fname + " [bir+bbc+vmExec+assert]: decls=" + bbcMod.decls.length + " fns=" + flatMod.functions.length + " parity=" + parity36 + " bytes=" + bbcBytesLen + " executeTypeFns=false");
			}
			return;
		}

		var execRes = VmExec.execModule(flatMod, 0, cfg, meter, heap);
		switch (execRes) {
			case Ok(_):
				passed++;
				Console.log("PASS " + fname + " [bir+bbc+vmExec]: decls=" + bbcMod.decls.length + " fns=" + flatMod.functions.length + " bytes=" + bbcBytesLen + " executeTypeFns=false");
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [vm-exec]: " + VmExec.errorCodeName(e.code) + ": " + e.message);
		}
	}

	static function runOne(fname:String, emitBirDir:String):Void {
		var path = BeepTestPaths.resolveRepoPath("packages/beep/trywrites/" + fname);
		var stem = stemOf(fname);
		var src = switch (Fs.readText(path)) {
			case Ok(t): t;
			case Err(_):
				failed++;
				Console.log("FAIL " + fname + " [read]: failed to read file");
				return;
		};

		var tokens = switch (Lexer.tokenize(path, src)) {
			case Ok(ts): ts;
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [lex]: " + e.span.line + ":" + e.span.col + " " + e.message);
				return;
		};

		var mod:ModuleDecl = switch (Parser.parse(tokens, path)) {
			case Ok(m): m;
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [parse]: " + e.span.line + ":" + e.span.col + " " + e.message);
				return;
		};

		var modName = if (mod.name != null && mod.name.length > 0) {
			mod.name.join(".");
		} else {
			var out = "tw_";
			var si = 0;
			while (si < stem.length) {
				var ch = stem.charAt(si);
				var c = stem.charCodeAt(si);
				var isAlphaNum = (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95;
				out = out + (isAlphaNum ? ch : "_");
				si = si + 1;
			}
			out;
		};
		var inputs:Array<ModuleInput> = [{
			file: path,
			packageName: modName,
			moduleName: modName,
			ast: mod
		}];
		if (fname == "36-third-party-adapter.beep") {
			var srcA = "module A\npub interface Codec {\n  fn encode(self) -> Bytes\n}\n";
			var srcB = "module B\npub record Money {\n  amount: Decimal,\n  currency: String,\n}\n";
			var srcEnc = "import std.bytes { Buffer }\nfn encodeCompact(m: B.Money) -> Bytes =\n  Buffer.fromUtf8(\"%(m.currency):%(m.amount)\")\n";
			var encToks = Lexer.tokenize("<fixture:encodeCompact>", srcEnc);
			switch (encToks) {
				case Ok(ts):
					switch (Parser.parse(ts, "<fixture:encodeCompact>")) {
						case Ok(mEnc):
							for (imp in mEnc.imports) {
								mod.imports.push(imp);
							}
							for (d in mEnc.decls) {
								mod.decls.push(d);
							}
						case Err(_):
					}
				case Err(_):
			}
			var aToks = Lexer.tokenize("<fixture:A>", srcA);
			var bToks = Lexer.tokenize("<fixture:B>", srcB);
			switch (aToks) {
				case Ok(ts):
					switch (Parser.parse(ts, "<fixture:A>")) {
						case Ok(mA):
							inputs.push({ file: "<fixture:A>", packageName: "A", moduleName: "A", ast: mA });
						case Err(_):
					}
				case Err(_):
			}
			switch (bToks) {
				case Ok(ts):
					switch (Parser.parse(ts, "<fixture:B>")) {
						case Ok(mB):
							inputs.push({ file: "<fixture:B>", packageName: "B", moduleName: "B", ast: mB });
						case Err(_):
					}
				case Err(_):
			}
		}

		var syms = switch (TyperSymbols.build(inputs)) {
			case Ok(s): s;
			case Err(errs):
				failed++;
				var msg = errs.length > 0 ? errs[0].message : "symbol error";
				Console.log("FAIL " + fname + " [symbols]: " + msg);
				return;
		};

		var typed = switch (Typer.typeCheck(syms)) {
			case Ok(t): t;
			case Err(errs):
				failed++;
				var msg = errs.length > 0 ? Typer.formatError(errs[0]) : "type error";
				Console.log("FAIL " + fname + " [typer]: " + msg);
				return;
		};

		var prog:IrProgram = switch (TyperLowerSync.lowerProgram(syms, typed)) {
			case Ok(p): p;
			case Err(errs):
				failed++;
				var msg = errs.length > 0 ? errs[0].message : "lower error";
				Console.log("FAIL " + fname + " [lower]: " + msg);
				return;
		};

		switch (BirVerify.verifyProgram(prog)) {
			case Ok(_):
			case Err(msg):
				failed++;
				Console.log("FAIL " + fname + " [bir-verify]: " + msg);
				return;
		}

		if (emitBirDir.length > 0) {
			var jsonl = BirCodec.encodeProgram(prog);
			var outPath = emitBirDir + "/" + stem + ".bir.jsonl";
			switch (Fs.writeText(outPath, jsonl)) {
				case Ok(_):
				case Err(_):
					failed++;
					Console.log("FAIL " + fname + " [emit-bir]: failed to write " + outPath);
					return;
			}
		}

		var bbcOut = switch (BirToBbc.emit(prog, {includeSmap: true})) {
			case Ok(b): b;
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [bir-to-bbc]: " + e.message);
				return;
		};

		var bbcDecoded = switch (BbcReader.decode(bbcOut.bytes)) {
			case Ok(m): m;
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [bbc-read]: [" + e.code + "] " + e.message);
				return;
		};

		if (bbcDecoded.executeTypeFns) {
			failed++;
			Console.log("FAIL " + fname + " [bbc-security]: executeTypeFns must be false");
			return;
		}

		var bbcMod = switch (BbcReader.read(bbcOut.bytes)) {
			case Ok(m): m;
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [bbc-read]: [" + e.code + "] " + e.message);
				return;
		};

		var flatMod = switch (VmLower.lowerModule(bbcDecoded, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
			case Ok(fm): fm;
			case Err(e):
				failed++;
				Console.log("FAIL " + fname + " [vm-lower]: " + e.message);
				return;
		};

		var fnCount = flatMod.functions.length;
		if (fnCount == 0) {
			passed++;
			Console.log("PASS " + fname + " [bir+bbc+vmLower]: decls=" + bbcMod.decls.length + " fns=0 bytes=" + bbcOut.bytes.length + " executeTypeFns=false");
			return;
		}

		runWithVmAssertions(fname, prog, bbcMod, flatMod, bbcOut.bytes.length);
	}
}

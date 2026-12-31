package beep;

import haxe.io.Bytes;
import haxe.io.FPHelper;
import std.HashMap;
import std.Result;
import beep.BbcReader.BbcDecodedModule;
import beep.BbcReader.BbcLoadOptions;
import beep.VmArena.VmArenaConfig;
import beep.VmArena.VmArenaTable;
import beep.VmDefer.DeferStack;
import beep.VmExec.VmExecError;
import beep.VmExec.VmExecStats;
import beep.VmExec.VmSliceTable;
import beep.VmExecRecordArray;
import beep.VmExecRecordArray.VmClassFieldTable;
import beep.VmExecEnumTupleMap;
import beep.VmExecCallFrame.VmHostTable;
import beep.VmExecCallFrame.VmSavedSlot;
import beep.VmExecDyn.VmDynVtableTable;
import beep.VmExecErr;
import beep.VmLower.FlatModule;
import beep.VmMemory.ValidatedVmMemoryConfig;
import beep.VmMemory.VmL1Slots;
import beep.VmMemory.VmMemoryConfig;
import beep.VmMemory.VmPagedMemory;
import beep.VmSandbox.ExternalBufTable;
import beep.VmSandbox.SipHashKey;
import beep.VmSandbox.VmSandboxConfig;
import beep.VmSandbox.VmSandboxMeter;
import beep.VmSlabHeap;

enum VmPluginErrorCode {
	PLUGIN_BAD_BBC;
	PLUGIN_UNTRUSTED_PURE_HOST;
	PLUGIN_LOWER_FAILED;
	PLUGIN_CONFIG_INVALID;
	PLUGIN_FN_NOT_FOUND;
	PLUGIN_ARG_MISMATCH;
	PLUGIN_HOST_UNAUTHORIZED;
	PLUGIN_INSTANCE_TERMINATED;
	PLUGIN_EXEC_TRAP;
}

typedef VmPluginError = {
	code:VmPluginErrorCode,
	message:String,
	detailCode:String,
	fnIdx:Int,
	pc:Int,
	opcode:Int
}

typedef VmPluginConfig = {
	untrusted:Bool,
	memConfig:VmMemoryConfig,
	sandboxConfig:VmSandboxConfig,
	arenaConfig:VmArenaConfig,
	sipKey:SipHashKey,
	maxFrameBytes:Int,
	maxCallDepth:Int,
	allowHostIds:Array<Int>
}

typedef VmPluginCallResult = {
	slots:VmL1Slots,
	stats:VmExecStats,
	liveObjectsAfter:Int,
	arenaLiveSlotsAfter:Int,
	remainingFuel:Int
}

/**
 * Isolated plugin VM instance owning private paged linear memory, L2 Slab heap,
 * L3 generational arena, slice table, external buffer table, fuel meter,
 * SipHash-2-4 seed, defer stack, and capability-filtered host call table.
 *
 * Pure Result-based error handling with exhaustive enum matching and no TypeVm imports.
 */
class VmPluginInstance {
	public var id(default, null):Int;
	public var untrusted(default, null):Bool;
	public var executeTypeFns(default, null):Bool;
	public var headerFlags(default, null):Int;
	public var strippedTypeFnCount(default, null):Int;
	public var bbcModule(default, null):BbcDecodedModule;
	public var flatModule(default, null):FlatModule;
	public var memConfig(default, null):ValidatedVmMemoryConfig;
	public var memory(default, null):VmPagedMemory;
	public var heap(default, null):VmSlabHeap;
	public var arena(default, null):VmArenaTable;
	public var arenaId(default, null):Int;
	public var meter(default, null):VmSandboxMeter;
	public var extTable(default, null):ExternalBufTable;
	public var slices(default, null):VmSliceTable;
	public var classTable(default, null):VmClassFieldTable;
	public var vtable(default, null):VmDynVtableTable;
	public var deferStack(default, null):DeferStack;
	public var hostTable(default, null):VmHostTable;
	public var sipKey(default, null):SipHashKey;
	public var maxFrameBytes(default, null):Int;
	public var maxCallDepth(default, null):Int;
	public var dataTables(default, null):Array<Bytes>;
	public var terminated(default, null):Bool;
	public var terminationReason(default, null):Null<VmPluginError>;

	var allowHostMap:HashMap<Int, Bool>;

	public function new(
		id:Int,
		untrusted:Bool,
		headerFlags:Int,
		strippedTypeFnCount:Int,
		bbcModule:BbcDecodedModule,
		flatModule:FlatModule,
		memConfig:ValidatedVmMemoryConfig,
		memory:VmPagedMemory,
		heap:VmSlabHeap,
		arena:VmArenaTable,
		arenaId:Int,
		meter:VmSandboxMeter,
		extTable:ExternalBufTable,
		slices:VmSliceTable,
		classTable:VmClassFieldTable,
		vtable:VmDynVtableTable,
		deferStack:DeferStack,
		hostTable:VmHostTable,
		allowHostMap:HashMap<Int, Bool>,
		sipKey:SipHashKey,
		maxFrameBytes:Int,
		maxCallDepth:Int,
		dataTables:Array<Bytes>
	) {
		this.id = id;
		this.untrusted = untrusted;
		this.executeTypeFns = false;
		this.headerFlags = headerFlags;
		this.strippedTypeFnCount = strippedTypeFnCount;
		this.bbcModule = bbcModule;
		this.flatModule = flatModule;
		this.memConfig = memConfig;
		this.memory = memory;
		this.heap = heap;
		this.arena = arena;
		this.arenaId = arenaId;
		this.meter = meter;
		this.extTable = extTable;
		this.slices = slices;
		this.classTable = classTable;
		this.vtable = vtable;
		this.deferStack = deferStack;
		this.hostTable = hostTable;
		this.allowHostMap = allowHostMap;
		this.sipKey = sipKey;
		this.maxFrameBytes = maxFrameBytes;
		this.maxCallDepth = maxCallDepth;
		this.dataTables = dataTables;
		this.terminated = false;
		this.terminationReason = null;
	}

	public function isHostAllowed(hostFnId:Int):Bool {
		var v = this.allowHostMap.get(hostFnId);
		return v == true && this.hostTable.has(hostFnId);
	}

	public function liveObjects():Int {
		return this.heap.getStats().liveObjects;
	}

	public function arenaLiveSlots():Int {
		return this.arena.liveCount(this.arenaId);
	}

	public function remainingFuel():Int {
		return this.meter.remainingFuel();
	}

	public function releaseSlots(slots:VmL1Slots):Void {
		VmExecCallFrame.sweepOperandStack(slots, 0, this.slices, this.heap);
	}

	public function slotAt(slots:VmL1Slots, idx:Int):VmSavedSlot {
		if (idx < 0 || idx >= slots.top) {
			return { tag: VmMemory.TAG_UNIT, lo: 0, hi: 0, f64: 0.0 };
		}
		return {
			tag: slots.tags[idx],
			lo: slots.lo[idx],
			hi: slots.hi[idx],
			f64: slots.f64[idx]
		};
	}

	public function findPoolStringIdx(name:String):Int {
		var pool = this.bbcModule.poolStrings;
		var i = 0;
		while (i < pool.length) {
			if (pool[i] == name) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	function ownedRefOf(slot:VmSavedSlot):Int {
		if (slot.tag == VmMemory.TAG_HEAP_REF) {
			return slot.lo;
		}
		if (slot.tag == VmMemory.TAG_SLICE_VIEW) {
			var view = this.slices.get(slot.lo);
			if (view != null && view.kind == VmLower.SLICE_KIND_HEAP_BYTES) {
				return view.backingId;
			}
		}
		return VmSlabHeap.NULL_HEAP_REF;
	}

	function releaseOwnedSlot(slot:VmSavedSlot):Void {
		var r = this.ownedRefOf(slot);
		if (r != VmSlabHeap.NULL_HEAP_REF) {
			switch (this.heap.decRef(r)) {
				case Ok(_):
				case Err(_):
			}
		}
	}

	function releaseOwnedSlots(slots:Array<VmSavedSlot>):Void {
		var i = 0;
		while (i < slots.length) {
			this.releaseOwnedSlot(slots[i]);
			i = i + 1;
		}
	}

	function writeSavedAt(objRef:Int, offset:Int, val:VmSavedSlot):Result<Bool, VmPluginError> {
		var fBits = FPHelper.doubleToI64(val.f64);
		switch (this.heap.writePayloadI32LE(objRef, offset, val.tag)) {
			case Err(e):
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(objRef, offset + 4, val.lo)) {
			case Err(e):
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(objRef, offset + 8, val.hi)) {
			case Err(e):
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(objRef, offset + 12, fBits.low)) {
			case Err(e):
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(objRef, offset + 16, fBits.high)) {
			case Err(e):
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		return Ok(true);
	}

	function readSavedAt(objRef:Int, offset:Int):Result<VmSavedSlot, VmPluginError> {
		var tag = switch (this.heap.readPayloadI32LE(objRef, offset)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(v): v;
		};
		var lo = switch (this.heap.readPayloadI32LE(objRef, offset + 4)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(v): v;
		};
		var hi = switch (this.heap.readPayloadI32LE(objRef, offset + 8)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(v): v;
		};
		var fLo = switch (this.heap.readPayloadI32LE(objRef, offset + 12)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(v): v;
		};
		var fHi = switch (this.heap.readPayloadI32LE(objRef, offset + 16)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(v): v;
		};
		return Ok({
			tag: tag,
			lo: lo,
			hi: hi,
			f64: FPHelper.i64ToDouble(fLo, fHi)
		});
	}

	public function allocStringSlot(s:String):Result<VmSavedSlot, VmPluginError> {
		var raw = Bytes.ofString(s);
		var payloadBytes = 4 + raw.length;
		var chargedBytes = this.heap.allocBytesForPayload(payloadBytes);
		switch (this.meter.chargeAlloc(chargedBytes, 1, 1)) {
			case Err(se):
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var objRef = switch (this.heap.alloc(VmSlabHeap.OBJ_STRING, payloadBytes, 0, 0)) {
			case Err(e):
				this.meter.releaseAlloc(chargedBytes);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(r): r;
		};
		var actualBytes = this.heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (this.meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = this.heap.onFreeBytes;
					this.heap.onFreeBytes = null;
					this.heap.free(objRef);
					this.heap.onFreeBytes = prevCb;
					this.meter.releaseAlloc(chargedBytes);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}
		switch (this.heap.writePayloadI32LE(objRef, 0, raw.length)) {
			case Err(e):
				this.heap.free(objRef);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		if (raw.length > 0) {
			switch (this.heap.writePayloadBytes(objRef, 4, raw, 0, raw.length)) {
				case Err(e):
					this.heap.free(objRef);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
				case Ok(_):
			}
		}
		return Ok({ tag: VmMemory.TAG_HEAP_REF, lo: objRef, hi: 0, f64: 0.0 });
	}

	public function readStringSlot(slot:VmSavedSlot):Result<String, VmPluginError> {
		if (slot.tag != VmMemory.TAG_HEAP_REF) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "expected heap ref for string", "VM_TYPE_ERROR", -1, 0, 0));
		}
		var objTag = switch (this.heap.getObjTag(slot.lo)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_STRING && objTag != VmSlabHeap.OBJ_BYTES) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "expected OBJ_STRING, got tag " + objTag, "VM_TYPE_ERROR", -1, 0, 0));
		}
		var byteLen = switch (this.heap.readPayloadI32LE(slot.lo, 0)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(n): n;
		};
		if (byteLen < 0) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "negative string byte length: " + byteLen, "VM_HEAP_ERROR", -1, 0, 0));
		}
		if (byteLen == 0) {
			return Ok("");
		}
		var raw = switch (this.heap.readPayloadBytes(slot.lo, 4, byteLen)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(b): b;
		};
		return Ok(raw.getString(0, byteLen));
	}

	public function allocRecordSlot(fieldNames:Array<String>, fieldVals:Array<VmSavedSlot>):Result<VmSavedSlot, VmPluginError> {
		if (fieldNames.length != fieldVals.length) {
			this.releaseOwnedSlots(fieldVals);
			return Err(VmPlugin.makeError(PLUGIN_ARG_MISMATCH, "record fieldNames/fieldVals length mismatch", "ARG_MISMATCH", -1, 0, 0));
		}
		var count = fieldNames.length;
		var metaBase = count * 4;
		var entriesBase = metaBase + VmExecRecordArray.META_BYTES;
		var payloadBytes = entriesBase + count * VmExecRecordArray.REC_ENTRY_BYTES;
		var chargedBytes = this.heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlots(this.heap, fieldVals);
		switch (this.meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				this.releaseOwnedSlots(fieldVals);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var flags = VmSlabHeap.FLAG_HAS_CHILD_REFS | VmSlabHeap.FLAG_FROZEN;
		var recRef = switch (this.heap.alloc(VmSlabHeap.OBJ_RECORD, payloadBytes, flags, count)) {
			case Err(e):
				this.meter.releaseAlloc(chargedBytes);
				this.releaseOwnedSlots(fieldVals);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(r): r;
		};
		this.heap.setGraphMetrics(recRef, metrics.depth, metrics.nodes);
		var actualBytes = this.heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (this.meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = this.heap.onFreeBytes;
					this.heap.onFreeBytes = null;
					this.heap.free(recRef);
					this.heap.onFreeBytes = prevCb;
					this.meter.releaseAlloc(chargedBytes);
					this.releaseOwnedSlots(fieldVals);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}
		switch (this.heap.writePayloadI32LE(recRef, metaBase, count)) {
			case Err(e):
				this.heap.free(recRef);
				this.releaseOwnedSlots(fieldVals);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(recRef, metaBase + 4, VmExecRecordArray.AGG_KIND_RECORD)) {
			case Err(e):
				this.heap.free(recRef);
				this.releaseOwnedSlots(fieldVals);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var i = 0;
		while (i < count) {
			var childRef = this.ownedRefOf(fieldVals[i]);
			switch (this.heap.writePayloadI32LE(recRef, i * 4, childRef)) {
				case Err(e):
					this.heap.free(recRef);
					this.releaseOwnedSlots(fieldVals);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
				case Ok(_):
			}
			var eBase = entriesBase + i * VmExecRecordArray.REC_ENTRY_BYTES;
			var poolIdx = this.findPoolStringIdx(fieldNames[i]);
			switch (this.heap.writePayloadI32LE(recRef, eBase, poolIdx)) {
				case Err(e):
					this.heap.free(recRef);
					this.releaseOwnedSlots(fieldVals);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
				case Ok(_):
			}
			switch (this.writeSavedAt(recRef, eBase + 4, fieldVals[i])) {
				case Err(e):
					this.heap.free(recRef);
					this.releaseOwnedSlots(fieldVals);
					return Err(e);
				case Ok(_):
			}
			i = i + 1;
		}
		return Ok({ tag: VmMemory.TAG_HEAP_REF, lo: recRef, hi: 0, f64: 0.0 });
	}

	public function readRecordField(slot:VmSavedSlot, fieldName:String):Result<VmSavedSlot, VmPluginError> {
		if (slot.tag != VmMemory.TAG_HEAP_REF) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "expected heap ref for record", "VM_TYPE_ERROR", -1, 0, 0));
		}
		var objTag = switch (this.heap.getObjTag(slot.lo)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_RECORD) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "expected OBJ_RECORD, got tag " + objTag, "VM_TYPE_ERROR", -1, 0, 0));
		}
		var count = switch (this.heap.getMeta16(slot.lo)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(m): m;
		};
		var entriesBase = count * 4 + VmExecRecordArray.META_BYTES;
		var pool = this.bbcModule.poolStrings;
		var i = 0;
		while (i < count) {
			var eBase = entriesBase + i * VmExecRecordArray.REC_ENTRY_BYTES;
			var fIdx = switch (this.heap.readPayloadI32LE(slot.lo, eBase)) {
				case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
				case Ok(v): v;
			};
			if (fIdx >= 0 && fIdx < pool.length && pool[fIdx] == fieldName) {
				return this.readSavedAt(slot.lo, eBase + 4);
			}
			i = i + 1;
		}
		return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "record field not found: " + fieldName, "VM_FIELD_NOT_FOUND", -1, 0, 0));
	}

	public function allocEnumSlot(variantIdx:Int, payload:Array<VmSavedSlot>):Result<VmSavedSlot, VmPluginError> {
		var argCount = payload.length;
		var metaBase = argCount * 4;
		var entriesBase = metaBase + VmExecEnumTupleMap.ENUM_META_BYTES;
		var payloadBytes = entriesBase + argCount * VmExecEnumTupleMap.ENUM_ENTRY_BYTES;
		var chargedBytes = this.heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlots(this.heap, payload);
		switch (this.meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				this.releaseOwnedSlots(payload);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var flags = (argCount > 0 ? VmSlabHeap.FLAG_HAS_CHILD_REFS : 0) | VmSlabHeap.FLAG_FROZEN;
		var objRef = switch (this.heap.alloc(VmSlabHeap.OBJ_VARIANT, payloadBytes, flags, argCount)) {
			case Err(e):
				this.meter.releaseAlloc(chargedBytes);
				this.releaseOwnedSlots(payload);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(r): r;
		};
		this.heap.setGraphMetrics(objRef, metrics.depth, metrics.nodes);
		var actualBytes = this.heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (this.meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = this.heap.onFreeBytes;
					this.heap.onFreeBytes = null;
					this.heap.free(objRef);
					this.heap.onFreeBytes = prevCb;
					this.meter.releaseAlloc(chargedBytes);
					this.releaseOwnedSlots(payload);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}
		switch (this.heap.writePayloadI32LE(objRef, metaBase, argCount)) {
			case Err(e):
				this.heap.free(objRef);
				this.releaseOwnedSlots(payload);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(objRef, metaBase + 4, variantIdx)) {
			case Err(e):
				this.heap.free(objRef);
				this.releaseOwnedSlots(payload);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var i = 0;
		while (i < argCount) {
			var childRef = this.ownedRefOf(payload[i]);
			switch (this.heap.writePayloadI32LE(objRef, i * 4, childRef)) {
				case Err(e):
					this.heap.free(objRef);
					this.releaseOwnedSlots(payload);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
				case Ok(_):
			}
			switch (this.writeSavedAt(objRef, entriesBase + i * VmExecEnumTupleMap.ENUM_ENTRY_BYTES, payload[i])) {
				case Err(e):
					this.heap.free(objRef);
					this.releaseOwnedSlots(payload);
					return Err(e);
				case Ok(_):
			}
			i = i + 1;
		}
		return Ok({ tag: VmMemory.TAG_HEAP_REF, lo: objRef, hi: 0, f64: 0.0 });
	}

	public function readEnumTag(slot:VmSavedSlot):Result<Int, VmPluginError> {
		if (slot.tag != VmMemory.TAG_HEAP_REF) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "expected heap ref for enum", "VM_TYPE_ERROR", -1, 0, 0));
		}
		return switch (VmExecEnumTupleMap.readEnumTag(slot.lo, this.heap)) {
			case Err(e): Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_TYPE_ERROR", -1, 0, 0));
			case Ok(t): Ok(t);
		};
	}

	public function readEnumPayload(slot:VmSavedSlot, idx:Int):Result<VmSavedSlot, VmPluginError> {
		if (slot.tag != VmMemory.TAG_HEAP_REF) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "expected heap ref for enum", "VM_TYPE_ERROR", -1, 0, 0));
		}
		return switch (VmExecEnumTupleMap.readEnumPayload(slot.lo, idx, this.heap)) {
			case Err(e): Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_TYPE_ERROR", -1, 0, 0));
			case Ok(v): Ok(v);
		};
	}

	public function allocOptionNoneSlot():VmSavedSlot {
		return { tag: VmMemory.TAG_OPTION_NONE, lo: 0, hi: 0, f64: 0.0 };
	}

	public function allocOptionSomeSlot(inner:VmSavedSlot):Result<VmSavedSlot, VmPluginError> {
		if (
			inner.tag == VmMemory.TAG_UNIT
			|| inner.tag == VmMemory.TAG_BOOL
			|| inner.tag == VmMemory.TAG_I32
			|| inner.tag == VmMemory.TAG_F32
		) {
			return Ok({ tag: VmMemory.TAG_OPTION_SOME, lo: inner.lo, hi: inner.tag, f64: inner.f64 });
		}
		return this.allocEnumSlot(VmExecErr.VARIANT_OPTION_SOME, [inner]);
	}

	public function isOptionNoneSlot(slot:VmSavedSlot):Bool {
		if (slot.tag == VmMemory.TAG_OPTION_NONE) {
			return true;
		}
		if (slot.tag == VmMemory.TAG_HEAP_REF) {
			return switch (VmExecEnumTupleMap.readEnumTag(slot.lo, this.heap)) {
				case Ok(t): t == VmExecErr.VARIANT_OPTION_NONE;
				case Err(_): false;
			};
		}
		return false;
	}

	public function readOptionSomeSlot(slot:VmSavedSlot):Result<VmSavedSlot, VmPluginError> {
		if (slot.tag == VmMemory.TAG_OPTION_SOME) {
			return Ok({ tag: slot.hi, lo: slot.lo, hi: 0, f64: slot.f64 });
		}
		return this.readEnumPayload(slot, 0);
	}

	public function allocResultSlot(isErr:Bool, inner:VmSavedSlot):Result<VmSavedSlot, VmPluginError> {
		var metaBase = 4;
		var entriesBase = metaBase + VmExecEnumTupleMap.ENUM_META_BYTES;
		var payloadBytes = entriesBase + VmExecEnumTupleMap.ENUM_ENTRY_BYTES + 4;
		var chargedBytes = this.heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlot(this.heap, inner);
		switch (this.meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				this.releaseOwnedSlot(inner);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var flags = VmSlabHeap.FLAG_HAS_CHILD_REFS | VmSlabHeap.FLAG_FROZEN;
		var objRef = switch (this.heap.alloc(VmSlabHeap.OBJ_VARIANT, payloadBytes, flags, 1)) {
			case Err(e):
				this.meter.releaseAlloc(chargedBytes);
				this.releaseOwnedSlot(inner);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(r): r;
		};
		this.heap.setGraphMetrics(objRef, metrics.depth, metrics.nodes);
		var actualBytes = this.heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (this.meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = this.heap.onFreeBytes;
					this.heap.onFreeBytes = null;
					this.heap.free(objRef);
					this.heap.onFreeBytes = prevCb;
					this.meter.releaseAlloc(chargedBytes);
					this.releaseOwnedSlot(inner);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}
		switch (this.heap.writePayloadI32LE(objRef, 0, this.ownedRefOf(inner))) {
			case Err(e):
				this.heap.free(objRef);
				this.releaseOwnedSlot(inner);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(objRef, metaBase, 1)) {
			case Err(e):
				this.heap.free(objRef);
				this.releaseOwnedSlot(inner);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var vTag = isErr ? VmExecErr.VARIANT_RESULT_ERR : VmExecErr.VARIANT_RESULT_OK;
		switch (this.heap.writePayloadI32LE(objRef, metaBase + 4, vTag)) {
			case Err(e):
				this.heap.free(objRef);
				this.releaseOwnedSlot(inner);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.writeSavedAt(objRef, entriesBase, inner)) {
			case Err(e):
				this.heap.free(objRef);
				this.releaseOwnedSlot(inner);
				return Err(e);
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(objRef, entriesBase + VmExecEnumTupleMap.ENUM_ENTRY_BYTES, 0)) {
			case Err(e):
				this.heap.free(objRef);
				this.releaseOwnedSlot(inner);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		return Ok({ tag: VmMemory.TAG_HEAP_REF, lo: objRef, hi: 0, f64: 0.0 });
	}

	public function isResultErrSlot(slot:VmSavedSlot):Result<Bool, VmPluginError> {
		return switch (this.readEnumTag(slot)) {
			case Err(e): Err(e);
			case Ok(t): Ok(t == VmExecErr.VARIANT_RESULT_ERR);
		};
	}

	public function readResultPayload(slot:VmSavedSlot):Result<VmSavedSlot, VmPluginError> {
		return this.readEnumPayload(slot, 0);
	}

	public function allocArraySlot(elems:Array<VmSavedSlot>, collKind:Int = 0):Result<VmSavedSlot, VmPluginError> {
		var count = elems.length;
		var metaBase = count * 4;
		var entriesBase = metaBase + VmExecRecordArray.META_BYTES;
		var payloadBytes = entriesBase + count * VmExecRecordArray.ARR_ENTRY_BYTES;
		var chargedBytes = this.heap.allocBytesForPayload(payloadBytes);
		var metrics = VmExecCallFrame.measureSlots(this.heap, elems);
		switch (this.meter.chargeAlloc(chargedBytes, metrics.depth, metrics.nodes)) {
			case Err(se):
				this.releaseOwnedSlots(elems);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var flags = VmSlabHeap.FLAG_HAS_CHILD_REFS | VmSlabHeap.FLAG_CONTAINS_COW;
		var arrRef = switch (this.heap.alloc(VmSlabHeap.OBJ_ARRAY, payloadBytes, flags, count)) {
			case Err(e):
				this.meter.releaseAlloc(chargedBytes);
				this.releaseOwnedSlots(elems);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(r): r;
		};
		this.heap.setGraphMetrics(arrRef, metrics.depth, metrics.nodes);
		var actualBytes = this.heap.lastAllocBytes;
		if (actualBytes > chargedBytes) {
			switch (this.meter.chargeAlloc(actualBytes - chargedBytes, 0, 0)) {
				case Err(se):
					var prevCb = this.heap.onFreeBytes;
					this.heap.onFreeBytes = null;
					this.heap.free(arrRef);
					this.heap.onFreeBytes = prevCb;
					this.meter.releaseAlloc(chargedBytes);
					this.releaseOwnedSlots(elems);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, se.message, "VM_ALLOC_ERROR", -1, 0, 0));
				case Ok(_):
					chargedBytes = actualBytes;
			}
		}
		switch (this.heap.writePayloadI32LE(arrRef, metaBase, count)) {
			case Err(e):
				this.heap.free(arrRef);
				this.releaseOwnedSlots(elems);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		switch (this.heap.writePayloadI32LE(arrRef, metaBase + 4, collKind)) {
			case Err(e):
				this.heap.free(arrRef);
				this.releaseOwnedSlots(elems);
				return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(_):
		}
		var i = 0;
		while (i < count) {
			var childRef = this.ownedRefOf(elems[i]);
			switch (this.heap.writePayloadI32LE(arrRef, i * 4, childRef)) {
				case Err(e):
					this.heap.free(arrRef);
					this.releaseOwnedSlots(elems);
					return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
				case Ok(_):
			}
			switch (this.writeSavedAt(arrRef, entriesBase + i * VmExecRecordArray.ARR_ENTRY_BYTES, elems[i])) {
				case Err(e):
					this.heap.free(arrRef);
					this.releaseOwnedSlots(elems);
					return Err(e);
				case Ok(_):
			}
			i = i + 1;
		}
		return Ok({ tag: VmMemory.TAG_HEAP_REF, lo: arrRef, hi: 0, f64: 0.0 });
	}

	public function readArrayLen(slot:VmSavedSlot):Result<Int, VmPluginError> {
		if (slot.tag != VmMemory.TAG_HEAP_REF) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "expected heap ref for array", "VM_TYPE_ERROR", -1, 0, 0));
		}
		var objTag = switch (this.heap.getObjTag(slot.lo)) {
			case Err(e): return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(t): t;
		};
		if (objTag != VmSlabHeap.OBJ_ARRAY) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "expected OBJ_ARRAY, got tag " + objTag, "VM_TYPE_ERROR", -1, 0, 0));
		}
		return switch (this.heap.getMeta16(slot.lo)) {
			case Err(e): Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, e.message, "VM_HEAP_ERROR", -1, 0, 0));
			case Ok(n): Ok(n);
		};
	}

	public function readArrayElem(slot:VmSavedSlot, idx:Int):Result<VmSavedSlot, VmPluginError> {
		var len = switch (this.readArrayLen(slot)) {
			case Err(e): return Err(e);
			case Ok(n): n;
		};
		if (idx < 0 || idx >= len) {
			return Err(VmPlugin.makeError(PLUGIN_EXEC_TRAP, "array index out of bounds: " + idx, "VM_INDEX_OOB", -1, 0, 0));
		}
		var entriesBase = len * 4 + VmExecRecordArray.META_BYTES;
		return this.readSavedAt(slot.lo, entriesBase + idx * VmExecRecordArray.ARR_ENTRY_BYTES);
	}

	public function shutdown():Int {
		this.deferStack.clearAll();
		var reclaimed = 0;
		switch (this.arena.dropArena(this.arenaId)) {
			case Ok(n): reclaimed = n;
			case Err(e):
				reclaimed = 0;
				this.terminationReason = VmPlugin.makeError(
					PLUGIN_EXEC_TRAP,
					"shutdown dropArena failed: " + e.message,
					"VM_ARENA_ERROR",
					-1,
					0,
					0
				);
		}
		this.dataTables = [];
		this.terminated = true;
		return reclaimed;
	}

	public function invokeByName(
		fnName:String,
		?argSlots:Array<VmSavedSlot>
	):Result<VmPluginCallResult, VmPluginError> {
		var i = 0;
		while (i < this.flatModule.functions.length) {
			var f = this.flatModule.functions[i];
			if (f.name == fnName) {
				return this.invoke(f.fnIdx, argSlots);
			}
			i = i + 1;
		}
		if (argSlots != null) {
			this.releaseOwnedSlots(argSlots);
		}
		return Err(VmPlugin.makeError(
			PLUGIN_FN_NOT_FOUND,
			"PLUGIN_FN_NOT_FOUND: " + fnName,
			"VM_EXEC_FN_NOT_FOUND",
			-1,
			0,
			0
		));
	}

	public function invoke(
		fnIdx:Int,
		?argSlots:Array<VmSavedSlot>
	):Result<VmPluginCallResult, VmPluginError> {
		var providedArgs = argSlots != null ? argSlots : [];
		if (this.terminated) {
			this.releaseOwnedSlots(providedArgs);
			return Err(VmPlugin.makeError(
				PLUGIN_INSTANCE_TERMINATED,
				"plugin instance " + this.id + " is terminated",
				"TERMINATED",
				fnIdx,
				0,
				0
			));
		}
		var target = VmExecCallFrame.findFunction(this.flatModule, fnIdx);
		if (target == null) {
			this.releaseOwnedSlots(providedArgs);
			return Err(VmPlugin.makeError(
				PLUGIN_FN_NOT_FOUND,
				"plugin entry function not found: " + fnIdx,
				"VM_EXEC_FN_NOT_FOUND",
				fnIdx,
				0,
				0
			));
		}

		if (providedArgs.length != target.paramCount) {
			this.releaseOwnedSlots(providedArgs);
			return Err(VmPlugin.makeError(
				PLUGIN_ARG_MISMATCH,
				"argument count " + providedArgs.length + " does not match paramCount " + target.paramCount,
				"ARG_MISMATCH",
				fnIdx,
				0,
				0
			));
		}

		var maxLocalSlots = Std.int(this.maxFrameBytes / VmMemory.LOCAL_SLOT_BYTES);
		if (target.localCount < 0 || target.localCount > maxLocalSlots) {
			this.releaseOwnedSlots(providedArgs);
			return Err(VmPlugin.makeError(
				PLUGIN_EXEC_TRAP,
				"frame localCount exceeds maxFrameBytes",
				"VM_EXEC_FRAME_TOO_LARGE",
				fnIdx,
				0,
				0
			));
		}

		var locals:Null<VmL1Slots> = null;
		if (providedArgs.length > 0) {
			var frameLocals = new VmL1Slots(target.localCount, this.memConfig.config.pageSize);
			var li = 0;
			while (li < target.localCount) {
				if (li < providedArgs.length) {
					switch (VmExecCallFrame.pushSaved(frameLocals, providedArgs[li])) {
						case Err(me):
							VmExecCallFrame.releaseFrameLocals(frameLocals, li, this.slices, this.heap);
							var ri = li;
							while (ri < providedArgs.length) {
								this.releaseOwnedSlot(providedArgs[ri]);
								ri = ri + 1;
							}
							return Err(VmPlugin.makeError(
								PLUGIN_EXEC_TRAP,
								me.message,
								VmMemory.errorCodeName(me.code),
								fnIdx,
								0,
								0
							));
						case Ok(_):
					}
				} else {
					switch (frameLocals.pushUnit()) {
						case Err(me):
							VmExecCallFrame.releaseFrameLocals(frameLocals, li, this.slices, this.heap);
							var ri = li;
							while (ri < providedArgs.length) {
								this.releaseOwnedSlot(providedArgs[ri]);
								ri = ri + 1;
							}
							return Err(VmPlugin.makeError(
								PLUGIN_EXEC_TRAP,
								me.message,
								VmMemory.errorCodeName(me.code),
								fnIdx,
								0,
								0
							));
						case Ok(_):
					}
				}
				li = li + 1;
			}
			locals = frameLocals;
		}

		var slots = new VmL1Slots(this.memConfig.config.maxStackDepth, this.memConfig.config.pageSize);
		var execRes = VmExec.execFunctionEx(
			target,
			slots,
			this.meter,
			this.heap,
			locals,
			this.extTable,
			this.dataTables,
			this.slices,
			this.maxFrameBytes,
			this.arena,
			this.arenaId,
			this.classTable,
			this.sipKey,
			this.flatModule,
			this.hostTable,
			this.maxCallDepth,
			this.vtable,
			this.deferStack
		);

		if (locals != null) {
			VmExecCallFrame.releaseFrameLocals(locals, target.localCount, this.slices, this.heap);
		}

		return switch (execRes) {
			case Err(execErr):
				var errCode = if (execErr.code == VM_EXEC_HOST_UNMAPPED) {
					PLUGIN_HOST_UNAUTHORIZED;
				} else {
					PLUGIN_EXEC_TRAP;
				};
				var pErr = VmPlugin.makeError(
					errCode,
					execErr.message,
					VmExec.errorCodeName(execErr.code),
					execErr.fnIdx,
					execErr.pc,
					execErr.opcode
				);
				// Always sweep the operand stack on trap so L2 refs left on the
				// entry frame stack during fuel exhaustion or stack overflow are released.
				// sweepOperandStack clears slots to UNIT and lowers top, making it idempotent.
				VmExecCallFrame.sweepOperandStack(slots, 0, this.slices, this.heap);
				this.deferStack.clearAll();
				var _ = this.arena.dropArena(this.arenaId);
				this.terminated = true;
				this.terminationReason = pErr;
				Err(pErr);
			case Ok(stats):
				Ok({
					slots: slots,
					stats: stats,
					liveObjectsAfter: this.liveObjects(),
					arenaLiveSlotsAfter: this.arenaLiveSlots(),
					remainingFuel: stats.remainingFuel
				});
		};
	}
}

/**
 * Sandboxed loader for `.bbc` plugins enforcing:
 *   - untrusted isolation when header `flags & 0x0002 != 0` OR `cfg.untrusted == true`
 *   - runtime `executeTypeFns = false` and `META.typeFns` strip
 *   - rejection of `CAP_PURE_HOST (0x0002)` on untrusted plugins
 *   - strict physical isolation per plugin instance (linear memory, L2 Slab, L3 Arena,
 *     fuel meter, slice table, external buffer table, SipHash seed, defer stack)
 *   - explicit host capability allowlist filtering
 */
class VmPlugin {
	static var nextSipSeedSeq:Int = 1;

	static function rotl32(x:Int, r:Int):Int {
		return (x << r) | (x >>> (32 - r));
	}

	static function mixWord(x:Int, salt:Int):Int {
		var v = x ^ salt;
		v = (v + rotl32(v, 7)) | 0;
		v = v ^ (v >>> 13);
		v = (v + rotl32(v, 11)) | 0;
		v = v ^ (v >>> 17);
		return v;
	}

	static function readSipSeedSeq():Int {
		return nextSipSeedSeq;
	}

	/**
	 * Generates an explicit deterministic 128-bit SipHash-2-4 key for replay or tests.
	 */
	public static function deterministicSipKey(seed:Int):SipHashKey {
		var s0 = seed ^ 0x243F6A88;
		var k0Lo = mixWord(s0, 0x13198A2E);
		var k0Hi = mixWord(k0Lo ^ seed, 0x03707344);
		var k1Lo = mixWord(k0Hi ^ seed, 0x299F31D0);
		var k1Hi = mixWord(k1Lo ^ seed, 0x082EFA98);
		return {
			k0Lo: k0Lo,
			k0Hi: k0Hi,
			k1Lo: k1Lo,
			k1Hi: k1Hi
		};
	}

	/**
	 * Generates a distinct, non-sequential 128-bit SipHash-2-4 seed per plugin instance
	 * by mixing a monotonic instance sequence counter through golden-ratio word mixing.
	 * On sys targets it prefers /dev/urandom when available.
	 * Callers that need deterministic replay can override `cfg.sipKey` explicitly.
	 */
	public static function nextDefaultSipKey():SipHashKey {
		// Split read from write to satisfy Rust P-1a static compound-op check.
		var seq = readSipSeedSeq();
		nextSipSeedSeq = seq + 1;
		#if sys
		if (sys.FileSystem.exists("/dev/urandom")) {
			var inp = sys.io.File.read("/dev/urandom", true);
			var keyBytes = inp.read(16);
			inp.close();
			if (keyBytes.length == 16) {
				switch (beep.VmSandbox.SipHash24.keyFromBytes(keyBytes)) {
					case Ok(k): return k;
					case Err(_):
				}
			}
		}
		#end
		var s0 = mixWord(seq ^ 0x243F6A88, 0x9E3779B1);
		var s1 = mixWord((seq + 1) ^ 0x85A308D3, 0x85EBCA6B);
		var k0Lo = mixWord(s0 ^ seq, 0x13198A2E);
		var k0Hi = mixWord(s1 ^ k0Lo, 0x03707344);
		var k1Lo = mixWord(s0 ^ seq ^ k0Hi, 0x299F31D0);
		var k1Hi = mixWord(s1 ^ k1Lo, 0x082EFA98);
		return {
			k0Lo: k0Lo,
			k0Hi: k0Hi,
			k1Lo: k1Lo,
			k1Hi: k1Hi
		};
	}

	public static function errorCodeName(code:VmPluginErrorCode):String {
		return switch (code) {
			case PLUGIN_BAD_BBC: "PLUGIN_BAD_BBC";
			case PLUGIN_UNTRUSTED_PURE_HOST: "PLUGIN_UNTRUSTED_PURE_HOST";
			case PLUGIN_LOWER_FAILED: "PLUGIN_LOWER_FAILED";
			case PLUGIN_CONFIG_INVALID: "PLUGIN_CONFIG_INVALID";
			case PLUGIN_FN_NOT_FOUND: "PLUGIN_FN_NOT_FOUND";
			case PLUGIN_ARG_MISMATCH: "PLUGIN_ARG_MISMATCH";
			case PLUGIN_HOST_UNAUTHORIZED: "PLUGIN_HOST_UNAUTHORIZED";
			case PLUGIN_INSTANCE_TERMINATED: "PLUGIN_INSTANCE_TERMINATED";
			case PLUGIN_EXEC_TRAP: "PLUGIN_EXEC_TRAP";
		};
	}

	public static function makeError(
		code:VmPluginErrorCode,
		message:String,
		detailCode:String,
		fnIdx:Int,
		pc:Int,
		opcode:Int
	):VmPluginError {
		return {
			code: code,
			message: message,
			detailCode: detailCode,
			fnIdx: fnIdx,
			pc: pc,
			opcode: opcode
		};
	}

	public static function defaultConfig(
		untrusted:Bool = true,
		initialFuel:Int = 100000,
		maxPages:Int = 16
	):VmPluginConfig {
		var memCfg = VmMemory.defaultConfig();
		memCfg.maxPages = maxPages;
		if (memCfg.maxIslandPages > maxPages && maxPages > 0) {
			memCfg.maxIslandPages = maxPages;
		}
		var sCfg = VmSandboxMeter.defaultConfig(initialFuel);
		var aCfg = VmArena.defaultConfig();
		return {
			untrusted: untrusted,
			memConfig: memCfg,
			sandboxConfig: sCfg,
			arenaConfig: aCfg,
			// Unique per-instance seed by default; override cfg.sipKey for deterministic replay.
			sipKey: nextDefaultSipKey(),
			maxFrameBytes: VmMemory.MAX_FRAME_BYTES,
			maxCallDepth: VmExecCallFrame.DEFAULT_MAX_CALL_DEPTH,
			allowHostIds: []
		};
	}

	public static function withAllowHostIds(cfg:VmPluginConfig, ids:Array<Int>):VmPluginConfig {
		return {
			untrusted: cfg.untrusted,
			memConfig: cfg.memConfig,
			sandboxConfig: cfg.sandboxConfig,
			arenaConfig: cfg.arenaConfig,
			sipKey: cfg.sipKey,
			maxFrameBytes: cfg.maxFrameBytes,
			maxCallDepth: cfg.maxCallDepth,
			allowHostIds: ids.copy()
		};
	}

	public static function loadFromBbc(
		bbcBytes:Bytes,
		cfg:VmPluginConfig,
		?hostRegistry:VmHostTable,
		instanceId:Int = 1,
		?dataTables:Array<Bytes>
	):Result<VmPluginInstance, VmPluginError> {
		var opts:BbcLoadOptions = BbcReader.defaultLoadOptions();
		opts.untrusted = cfg.untrusted;

		var decoded:BbcDecodedModule;
		switch (BbcReader.decodeWithOptions(bbcBytes, opts)) {
			case Err(bErr):
				var errCode = if (bErr.code == "UNTRUSTED_PURE_HOST") {
					PLUGIN_UNTRUSTED_PURE_HOST;
				} else {
					PLUGIN_BAD_BBC;
				};
				return Err(makeError(errCode, bErr.message, bErr.code, 0, bErr.offset, 0));
			case Ok(m):
				decoded = m;
		}

		var isUntrusted = ((decoded.flags & BbcWriter.FLAG_UNTRUSTED_PLUGIN) != 0) || cfg.untrusted;
		if (isUntrusted) {
			var di = 0;
			while (di < decoded.metaDecls.length) {
				var decl = decoded.metaDecls[di];
				if ((decl.capFlags & BbcWriter.CAP_PURE_HOST) != 0) {
					return Err(makeError(
						PLUGIN_UNTRUSTED_PURE_HOST,
						"untrusted plugin declaration carries CAP_PURE_HOST: declOrder=" + decl.declOrder,
						"UNTRUSTED_PURE_HOST",
						0,
						0,
						0
					));
				}
				di = di + 1;
			}
		}

		// Runtime loader never executes META.typeFns on any plugin.
		var strippedCount = decoded.strippedTypeFnCount + decoded.typeFns.length;
		if (isUntrusted) {
			decoded.typeFns = [];
		}
		decoded.executeTypeFns = false;

		if (cfg.maxFrameBytes <= 0 || cfg.maxCallDepth <= 0) {
			return Err(makeError(
				PLUGIN_CONFIG_INVALID,
				"maxFrameBytes and maxCallDepth must be > 0",
				"INVALID_LIMIT",
				0,
				0,
				0
			));
		}

		var validMemCfg:ValidatedVmMemoryConfig;
		switch (VmMemory.validateConfig(cfg.memConfig)) {
			case Err(me):
				return Err(makeError(PLUGIN_CONFIG_INVALID, me.message, VmMemory.errorCodeName(me.code), 0, 0, 0));
			case Ok(vc):
				validMemCfg = vc;
		}

		var flatMod:FlatModule;
		switch (VmLower.lowerModule(decoded, validMemCfg.config.maxCompiledBytes)) {
			case Err(lErr):
				return Err(makeError(
					PLUGIN_LOWER_FAILED,
					lErr.message,
					VmLower.errorCodeName(lErr.code),
					lErr.fnIdx,
					lErr.byteOffset,
					lErr.opcode
				));
			case Ok(fm):
				flatMod = fm;
		}

		var meter:VmSandboxMeter;
		switch (VmSandboxMeter.create(cfg.sandboxConfig)) {
			case Err(se):
				return Err(makeError(PLUGIN_CONFIG_INVALID, se.message, ExternalBufTable.errorCodeName(se.code), 0, 0, 0));
			case Ok(m):
				meter = m;
		}

		var memory = new VmPagedMemory(validMemCfg);
		var heap = new VmSlabHeap(memory);
		heap.onFreeBytes = function(bytes:Int):Void {
			switch (meter.releaseAlloc(bytes)) {
				case Ok(_):
				case Err(_):
			}
		};

		var arena:VmArenaTable;
		switch (VmArenaTable.create(cfg.arenaConfig, heap)) {
			case Err(ae):
				return Err(makeError(PLUGIN_CONFIG_INVALID, ae.message, VmArena.errorCodeName(ae.code), 0, 0, 0));
			case Ok(at):
				arena = at;
		}

		var arenaId:Int;
		switch (arena.createArena()) {
			case Err(ae2):
				return Err(makeError(PLUGIN_CONFIG_INVALID, ae2.message, VmArena.errorCodeName(ae2.code), 0, 0, 0));
			case Ok(aid):
				arenaId = aid;
		}

		var extTable:ExternalBufTable;
		switch (ExternalBufTable.create(cfg.sandboxConfig.maxExternalBytes)) {
			case Err(ee):
				return Err(makeError(PLUGIN_CONFIG_INVALID, ee.message, ExternalBufTable.errorCodeName(ee.code), 0, 0, 0));
			case Ok(et):
				extTable = et;
		}

		var filteredHosts = new VmHostTable();
		var allowMap = new HashMap<Int, Bool>();
		var hi = 0;
		while (hi < cfg.allowHostIds.length) {
			var hid = cfg.allowHostIds[hi];
			allowMap.set(hid, true);
			if (hostRegistry != null) {
				var handler = hostRegistry.get(hid);
				if (handler != null) {
					filteredHosts.register(hid, handler);
				}
			}
			hi = hi + 1;
		}

		var inst = new VmPluginInstance(
			instanceId,
			isUntrusted,
			decoded.flags,
			strippedCount,
			decoded,
			flatMod,
			validMemCfg,
			memory,
			heap,
			arena,
			arenaId,
			meter,
			extTable,
			new VmSliceTable(),
			new VmClassFieldTable(),
			new VmDynVtableTable(),
			new DeferStack(),
			filteredHosts,
			allowMap,
			cfg.sipKey,
			cfg.maxFrameBytes,
			cfg.maxCallDepth,
			dataTables != null ? dataTables.copy() : []
		);
		return Ok(inst);
	}
}

package beep;

import std.Result;
import beep.VmMemory;
import beep.VmSlabHeap;

enum ArenaErrorCode {
	ARENA_INVALID_CONFIG;
	ARENA_INVALID_ID;
	ARENA_INVALID_HANDLE;
	ARENA_STALE_HANDLE;
	ARENA_DOUBLE_FREE;
	ARENA_OOB_INDEX;
	ARENA_GEN_EXHAUSTED;
	ARENA_LIMIT_MAX_ARENAS;
	ARENA_LIMIT_MAX_SLOTS;
	ARENA_LIMIT_MEMORY;
	ARENA_IN_L2_FORBIDDEN;
	ARENA_L2_REF_ERROR;
}

typedef ArenaError = {
	code:ArenaErrorCode,
	message:String,
	arenaId:Int,
	index:Int,
	gen:Int
}

typedef VmArenaHandle = {
	arenaId:Int,
	arenaGen:Int,
	index:Int,
	gen:Int
}

typedef VmArenaSlotValue = {
	tag:Int,
	lo:Int,
	hi:Int
}

typedef VmArenaConfig = {
	maxArenas:Int,
	maxSlotsPerArena:Int,
	slotBytes:Int,
	maxMemoryBytes:Float
}

typedef VmArenaSlot = {
	occupied:Bool,
	retired:Bool,
	gen:Int,
	tag:Int,
	lo:Int,
	hi:Int
}

typedef VmArenaEntry = {
	arenaId:Int,
	arenaGen:Int,
	live:Bool,
	retired:Bool,
	maxSlots:Int,
	liveCount:Int,
	slots:Array<VmArenaSlot>,
	freeSlotIds:Array<Int>
}

/**
 * Track E WU-26: Pure Boring L3 Generational (index, gen) Arena
 * with hard No-L3-in-L2 enforcement and L2-in-L3 ownership RC tracking.
 *
 * Design follows packages/beep/docs/vm-memory.md §2.3:
 * - Slot generations start at 1 (gen == 0 is always invalid/null).
 * - Reaching MAX_GEN (0x7FFFFFFF) permanently tombstones/retires the slot
 *   (or arena ID) so ABA handle reuse can never occur.
 * - Dropping an arena invalidates all handles in O(N) slot reclamation,
 *   increments arenaGen to invalidate handles even if arenaId is reused,
 *   and calls VmSlabHeap.decRef on every L2 HeapRef stored in L3 slots.
 * - Hard No-L3-in-L2 guard rejects any attempt to store TAG_ARENA_HANDLE
 *   inside an L2 slab object payload with ARENA_IN_L2_FORBIDDEN.
 *
 * Zero TypeVm/BbcWriter/BbcReader imports.
 * Zero throw/try/catch/unwrap/expect, zero default:, zero StringBuf, zero EReg.
 */
class VmArena {
	public static inline var MAX_GEN:Int = 0x7FFFFFFF;
	public static inline var DEFAULT_MAX_ARENAS:Int = 256;
	public static inline var DEFAULT_MAX_SLOTS_PER_ARENA:Int = 4096;
	public static inline var DEFAULT_SLOT_BYTES:Int = 16;
	public static inline var DEFAULT_MAX_MEMORY_BYTES:Float = 67108864.0;

	public static function errorCodeName(code:ArenaErrorCode):String {
		return switch (code) {
			case ARENA_INVALID_CONFIG: "ARENA_INVALID_CONFIG";
			case ARENA_INVALID_ID: "ARENA_INVALID_ID";
			case ARENA_INVALID_HANDLE: "ARENA_INVALID_HANDLE";
			case ARENA_STALE_HANDLE: "ARENA_STALE_HANDLE";
			case ARENA_DOUBLE_FREE: "ARENA_DOUBLE_FREE";
			case ARENA_OOB_INDEX: "ARENA_OOB_INDEX";
			case ARENA_GEN_EXHAUSTED: "ARENA_GEN_EXHAUSTED";
			case ARENA_LIMIT_MAX_ARENAS: "ARENA_LIMIT_MAX_ARENAS";
			case ARENA_LIMIT_MAX_SLOTS: "ARENA_LIMIT_MAX_SLOTS";
			case ARENA_LIMIT_MEMORY: "ARENA_LIMIT_MEMORY";
			case ARENA_IN_L2_FORBIDDEN: "ARENA_IN_L2_FORBIDDEN";
			case ARENA_L2_REF_ERROR: "ARENA_L2_REF_ERROR";
		};
	}

	public static function makeError(
		code:ArenaErrorCode,
		message:String,
		arenaId:Int,
		index:Int,
		gen:Int
	):ArenaError {
		return {
			code: code,
			message: message,
			arenaId: arenaId,
			index: index,
			gen: gen
		};
	}

	public static function defaultConfig():VmArenaConfig {
		return {
			maxArenas: DEFAULT_MAX_ARENAS,
			maxSlotsPerArena: DEFAULT_MAX_SLOTS_PER_ARENA,
			slotBytes: DEFAULT_SLOT_BYTES,
			maxMemoryBytes: DEFAULT_MAX_MEMORY_BYTES
		};
	}

	public static function validateConfig(cfg:VmArenaConfig):Result<VmArenaConfig, ArenaError> {
		if (cfg.maxArenas < 1) {
			return Err(makeError(ARENA_INVALID_CONFIG, "maxArenas must be >= 1", -1, -1, 0));
		}
		if (cfg.maxSlotsPerArena < 1) {
			return Err(makeError(ARENA_INVALID_CONFIG, "maxSlotsPerArena must be >= 1", -1, -1, 0));
		}
		if (cfg.slotBytes < 1) {
			return Err(makeError(ARENA_INVALID_CONFIG, "slotBytes must be >= 1", -1, -1, 0));
		}
		if (!Math.isFinite(cfg.maxMemoryBytes) || !(cfg.maxMemoryBytes >= cfg.slotBytes * 1.0)) {
			return Err(makeError(ARENA_INVALID_CONFIG, "maxMemoryBytes must be finite and >= slotBytes", -1, -1, 0));
		}
		return Ok(cfg);
	}

	public static function nullHandle():VmArenaHandle {
		return {
			arenaId: -1,
			arenaGen: 0,
			index: 0,
			gen: 0
		};
	}

	public static function handleToPair(h:VmArenaHandle):I64Pair {
		return {
			lo: h.index,
			hi: h.gen
		};
	}

	/**
	 * Hard No-L3-in-L2 enforcement guard.
	 * Rejects storing an L3 Arena handle tag inside any L2 Slab object.
	 */
	public static function assertNotArenaHandleForL2(tag:Int):Result<Bool, ArenaError> {
		if (tag == VmMemory.TAG_ARENA_HANDLE) {
			return Err(makeError(
				ARENA_IN_L2_FORBIDDEN,
				"storing L3 arena handle inside L2 slab object is forbidden",
				-1,
				-1,
				0
			));
		}
		return Ok(true);
	}

	/**
	 * Writes a tagged value payload (tag + lo + hi = 12 bytes) into an L2 Slab
	 * object after enforcing the hard No-L3-in-L2 invariant.
	 */
	public static function writeL2SlotChecked(
		slab:VmSlabHeap,
		targetRef:Int,
		payloadOffset:Int,
		tag:Int,
		lo:Int,
		hi:Int
	):Result<Bool, ArenaError> {
		switch (assertNotArenaHandleForL2(tag)) {
			case Ok(_):
			case Err(e): return Err(e);
		};
		if (payloadOffset < 0 || payloadOffset > 2147483639) {
			return Err(makeError(
				ARENA_L2_REF_ERROR,
				"L2 write offset out of range",
				-1,
				targetRef,
				0
			));
		}
		switch (slab.readPayloadI32LE(targetRef, payloadOffset)) {
			case Ok(_):
			case Err(se):
				return Err(makeError(
					ARENA_L2_REF_ERROR,
					"L2 write bounds check failed: " + VmSlabHeap.errorCodeName(se.code),
					-1,
					targetRef,
					0
				));
		};
		switch (slab.readPayloadI32LE(targetRef, payloadOffset + 8)) {
			case Ok(_):
			case Err(se):
				return Err(makeError(
					ARENA_L2_REF_ERROR,
					"L2 write bounds check failed: " + VmSlabHeap.errorCodeName(se.code),
					-1,
					targetRef,
					0
				));
		};
		switch (slab.writePayloadI32LE(targetRef, payloadOffset, tag)) {
			case Ok(_):
			case Err(se):
				return Err(makeError(
					ARENA_L2_REF_ERROR,
					"L2 write tag failed: " + VmSlabHeap.errorCodeName(se.code),
					-1,
					targetRef,
					0
				));
		};
		switch (slab.writePayloadI32LE(targetRef, payloadOffset + 4, lo)) {
			case Ok(_):
			case Err(se):
				return Err(makeError(
					ARENA_L2_REF_ERROR,
					"L2 write lo failed: " + VmSlabHeap.errorCodeName(se.code),
					-1,
					targetRef,
					0
				));
		};
		switch (slab.writePayloadI32LE(targetRef, payloadOffset + 8, hi)) {
			case Ok(_):
			case Err(se):
				return Err(makeError(
					ARENA_L2_REF_ERROR,
					"L2 write hi failed: " + VmSlabHeap.errorCodeName(se.code),
					-1,
					targetRef,
					0
				));
		};
		return Ok(true);
	}
}

class VmArenaTable {
	public var config:VmArenaConfig;
	public var slab:Null<VmSlabHeap>;
	public var arenas:Array<VmArenaEntry>;
	public var freeArenaIds:Array<Int>;
	public var liveArenas:Int;
	public var retiredArenas:Int;
	public var currentMemoryBytes:Float;

	public function new(config:VmArenaConfig, ?slab:VmSlabHeap) {
		this.config = config;
		this.slab = slab;
		this.arenas = [];
		this.freeArenaIds = [];
		this.liveArenas = 0;
		this.retiredArenas = 0;
		this.currentMemoryBytes = 0.0;
		if (slab != null) {
			var selfTable = this;
			var prevExtra = slab.extraLiveBytes;
			slab.extraLiveBytes = function():Float {
				return (prevExtra != null ? prevExtra() : 0.0) + selfTable.currentMemoryBytes;
			};
		}
	}

	public static function create(config:VmArenaConfig, ?slab:VmSlabHeap):Result<VmArenaTable, ArenaError> {
		return switch (VmArena.validateConfig(config)) {
			case Ok(valid): Ok(new VmArenaTable(valid, slab));
			case Err(e): Err(e);
		};
	}

	public function liveArenaCount():Int {
		return this.liveArenas;
	}

	public function totalLiveSlots():Int {
		var total = 0;
		var i = 0;
		while (i < this.arenas.length) {
			var entry = this.arenas[i];
			if (entry.live) {
				total = total + entry.liveCount;
			}
			i = i + 1;
		}
		return total;
	}

	public function liveCount(arenaId:Int):Int {
		if (arenaId < 0 || arenaId >= this.arenas.length) {
			return 0;
		}
		var entry = this.arenas[arenaId];
		if (!entry.live) {
			return 0;
		}
		return entry.liveCount;
	}

	public function getArenaGen(arenaId:Int):Int {
		if (arenaId < 0 || arenaId >= this.arenas.length) {
			return 0;
		}
		var entry = this.arenas[arenaId];
		if (!entry.live) {
			return 0;
		}
		return entry.arenaGen;
	}

	public function createArena(maxSlotsOverride:Int = -1):Result<Int, ArenaError> {
		if (this.liveArenas >= this.config.maxArenas) {
			return Err(VmArena.makeError(
				ARENA_LIMIT_MAX_ARENAS,
				"maxArenas quota exceeded",
				-1,
				this.liveArenas,
				0
			));
		}
		var slotCap = maxSlotsOverride > 0 ? maxSlotsOverride : this.config.maxSlotsPerArena;
		if (slotCap > this.config.maxSlotsPerArena) {
			return Err(VmArena.makeError(
				ARENA_LIMIT_MAX_SLOTS,
				"requested arena slot capacity exceeds maxSlotsPerArena",
				-1,
				slotCap,
				0
			));
		}

		if (this.freeArenaIds.length > 0) {
			var reusedId = this.freeArenaIds.pop();
			if (reusedId == null) {
				return Err(VmArena.makeError(ARENA_INVALID_ID, "internal freeArenaIds pop failed", -1, -1, 0));
			}
			var entry = this.arenas[reusedId];
			entry.live = true;
			entry.maxSlots = slotCap;
			entry.liveCount = 0;
			entry.slots = [];
			entry.freeSlotIds = [];
			this.liveArenas = this.liveArenas + 1;
			return Ok(reusedId);
		}

		if (this.arenas.length >= this.config.maxArenas) {
			return Err(VmArena.makeError(
				ARENA_LIMIT_MAX_ARENAS,
				"arena table exhausted due to retired arenas",
				-1,
				this.arenas.length,
				0
			));
		}

		var newId = this.arenas.length;
		this.arenas.push({
			arenaId: newId,
			arenaGen: 1,
			live: true,
			retired: false,
			maxSlots: slotCap,
			liveCount: 0,
			slots: [],
			freeSlotIds: []
		});
		this.liveArenas = this.liveArenas + 1;
		return Ok(newId);
	}

	function incL2IfNeeded(tag:Int, lo:Int, arenaId:Int, index:Int, gen:Int):Result<Bool, ArenaError> {
		if (tag != VmMemory.TAG_HEAP_REF || lo == VmSlabHeap.NULL_HEAP_REF || this.slab == null) {
			return Ok(true);
		}
		var s = this.slab;
		return switch (s.incRef(lo)) {
			case Ok(_): Ok(true);
			case Err(se):
				Err(VmArena.makeError(
					ARENA_L2_REF_ERROR,
					"L2 incRef failed: " + VmSlabHeap.errorCodeName(se.code),
					arenaId,
					index,
					gen
				));
		};
	}

	function decL2IfNeeded(tag:Int, lo:Int, arenaId:Int, index:Int, gen:Int):Result<Bool, ArenaError> {
		if (tag != VmMemory.TAG_HEAP_REF || lo == VmSlabHeap.NULL_HEAP_REF || this.slab == null) {
			return Ok(true);
		}
		var s = this.slab;
		return switch (s.decRef(lo)) {
			case Ok(_): Ok(true);
			case Err(se):
				Err(VmArena.makeError(
					ARENA_L2_REF_ERROR,
					"L2 decRef failed: " + VmSlabHeap.errorCodeName(se.code),
					arenaId,
					index,
					gen
				));
		};
	}

	public function allocSlot(arenaId:Int, tag:Int, lo:Int, hi:Int):Result<VmArenaHandle, ArenaError> {
		if (arenaId < 0 || arenaId >= this.arenas.length) {
			return Err(VmArena.makeError(ARENA_INVALID_ID, "arenaId out of bounds", arenaId, -1, 0));
		}
		var entry = this.arenas[arenaId];
		if (!entry.live || entry.retired) {
			return Err(VmArena.makeError(ARENA_STALE_HANDLE, "arena is not live", arenaId, -1, entry.arenaGen));
		}

		// Reuse a free non-retired slot first
		if (entry.freeSlotIds.length > 0) {
			var slotIdx = entry.freeSlotIds[entry.freeSlotIds.length - 1];
			var slot = entry.slots[slotIdx];
			if (slot.retired) {
				entry.freeSlotIds.pop();
				this.arenas[arenaId] = entry;
				return Err(VmArena.makeError(ARENA_GEN_EXHAUSTED, "retired slot found on free list", arenaId, slotIdx, slot.gen));
			}
			switch (this.incL2IfNeeded(tag, lo, arenaId, slotIdx, slot.gen)) {
				case Ok(_):
				case Err(e): return Err(e);
			};
			entry.freeSlotIds.pop();
			slot.occupied = true;
			slot.tag = tag;
			slot.lo = lo;
			slot.hi = hi;
			entry.slots[slotIdx] = slot;
			entry.liveCount = entry.liveCount + 1;
			this.arenas[arenaId] = entry;
			return Ok({
				arenaId: arenaId,
				arenaGen: entry.arenaGen,
				index: slotIdx,
				gen: slot.gen
			});
		}

		// Allocate a fresh slot
		if (entry.slots.length >= entry.maxSlots) {
			return Err(VmArena.makeError(
				ARENA_LIMIT_MAX_SLOTS,
				"maxSlotsPerArena quota exceeded",
				arenaId,
				entry.slots.length,
				entry.arenaGen
			));
		}
		var addedBytes:Float = this.config.slotBytes * 1.0;
		if (this.currentMemoryBytes + addedBytes > this.config.maxMemoryBytes) {
			return Err(VmArena.makeError(
				ARENA_LIMIT_MEMORY,
				"arena memory limit exceeded",
				arenaId,
				entry.slots.length,
				entry.arenaGen
			));
		}
		if (this.slab != null) {
			var s = this.slab;
			if (s.mem.currentBytes() + this.currentMemoryBytes + addedBytes > s.cfg.effectiveMaxBytes) {
				return Err(VmArena.makeError(
					ARENA_LIMIT_MEMORY,
					"VM total memory limit exceeded by L3 arena allocation",
					arenaId,
					entry.slots.length,
					entry.arenaGen
				));
			}
		}

		var newIndex = entry.slots.length;
		switch (this.incL2IfNeeded(tag, lo, arenaId, newIndex, 1)) {
			case Ok(_):
			case Err(e): return Err(e);
		};

		entry.slots.push({
			occupied: true,
			retired: false,
			gen: 1,
			tag: tag,
			lo: lo,
			hi: hi
		});
		this.currentMemoryBytes = this.currentMemoryBytes + addedBytes;
		entry.liveCount = entry.liveCount + 1;
		this.arenas[arenaId] = entry;
		return Ok({
			arenaId: arenaId,
			arenaGen: entry.arenaGen,
			index: newIndex,
			gen: 1
		});
	}

	function resolveLiveSlot(handle:VmArenaHandle, isFreeOp:Bool):Result<VmArenaSlot, ArenaError> {
		if (handle.gen <= 0 || handle.arenaGen <= 0 || handle.index < 0) {
			return Err(VmArena.makeError(
				ARENA_INVALID_HANDLE,
				"null or negative arena handle",
				handle.arenaId,
				handle.index,
				handle.gen
			));
		}
		if (handle.arenaId < 0 || handle.arenaId >= this.arenas.length) {
			return Err(VmArena.makeError(
				ARENA_INVALID_ID,
				"arenaId out of bounds",
				handle.arenaId,
				handle.index,
				handle.gen
			));
		}
		var entry = this.arenas[handle.arenaId];
		if (!entry.live || entry.arenaGen != handle.arenaGen) {
			return Err(VmArena.makeError(
				ARENA_STALE_HANDLE,
				"arena has been dropped or arenaId reused with newer arenaGen",
				handle.arenaId,
				handle.index,
				handle.gen
			));
		}
		if (handle.index >= entry.slots.length) {
			return Err(VmArena.makeError(
				ARENA_OOB_INDEX,
				"arena slot index out of bounds",
				handle.arenaId,
				handle.index,
				handle.gen
			));
		}
		var slot = entry.slots[handle.index];
		if (slot.gen != handle.gen) {
			return Err(VmArena.makeError(
				ARENA_STALE_HANDLE,
				"arena slot generation mismatch",
				handle.arenaId,
				handle.index,
				handle.gen
			));
		}
		if (!slot.occupied) {
			return Err(VmArena.makeError(
				isFreeOp ? ARENA_DOUBLE_FREE : ARENA_STALE_HANDLE,
				isFreeOp ? "arena slot double free" : "arena slot is not occupied",
				handle.arenaId,
				handle.index,
				handle.gen
			));
		}
		return Ok(slot);
	}

	public function isLiveHandle(handle:VmArenaHandle):Bool {
		return switch (this.resolveLiveSlot(handle, false)) {
			case Ok(_): true;
			case Err(_): false;
		};
	}

	public function getSlot(handle:VmArenaHandle):Result<VmArenaSlotValue, ArenaError> {
		return switch (this.resolveLiveSlot(handle, false)) {
			case Ok(slot):
				Ok({
					tag: slot.tag,
					lo: slot.lo,
					hi: slot.hi
				});
			case Err(e): Err(e);
		};
	}

	public function setSlot(handle:VmArenaHandle, tag:Int, lo:Int, hi:Int):Result<Bool, ArenaError> {
		var slot = switch (this.resolveLiveSlot(handle, false)) {
			case Ok(s): s;
			case Err(e): return Err(e);
		};
		// incRef new L2 ref FIRST so self-assignment or failed incRef stays safe
		switch (this.incL2IfNeeded(tag, lo, handle.arenaId, handle.index, handle.gen)) {
			case Ok(_):
			case Err(e): return Err(e);
		};
		var oldTag = slot.tag;
		var oldLo = slot.lo;
		slot.tag = tag;
		slot.lo = lo;
		slot.hi = hi;
		var entry = this.arenas[handle.arenaId];
		entry.slots[handle.index] = slot;
		this.arenas[handle.arenaId] = entry;
		switch (this.decL2IfNeeded(oldTag, oldLo, handle.arenaId, handle.index, handle.gen)) {
			case Ok(_):
			case Err(e): return Err(e);
		};
		return Ok(true);
	}

	public function freeSlot(handle:VmArenaHandle):Result<Bool, ArenaError> {
		var slot = switch (this.resolveLiveSlot(handle, true)) {
			case Ok(s): s;
			case Err(e): return Err(e);
		};
		var entry = this.arenas[handle.arenaId];
		var oldTag = slot.tag;
		var oldLo = slot.lo;
		slot.occupied = false;
		slot.tag = 0;
		slot.lo = 0;
		slot.hi = 0;
		entry.liveCount = entry.liveCount - 1;

		if (slot.gen >= VmArena.MAX_GEN) {
			slot.retired = true;
		} else {
			slot.gen = slot.gen + 1;
			entry.freeSlotIds.push(handle.index);
		}
		entry.slots[handle.index] = slot;
		this.arenas[handle.arenaId] = entry;
		switch (this.decL2IfNeeded(oldTag, oldLo, handle.arenaId, handle.index, handle.gen)) {
			case Ok(_):
			case Err(e): return Err(e);
		};
		return Ok(true);
	}

	public function dropArena(arenaId:Int):Result<Int, ArenaError> {
		if (arenaId < 0 || arenaId >= this.arenas.length) {
			return Err(VmArena.makeError(ARENA_INVALID_ID, "arenaId out of bounds", arenaId, -1, 0));
		}
		var entry = this.arenas[arenaId];
		if (!entry.live) {
			return Err(VmArena.makeError(ARENA_STALE_HANDLE, "arena already dropped", arenaId, -1, entry.arenaGen));
		}

		var freed = 0;
		var firstErr:Null<ArenaError> = null;
		var i = 0;
		while (i < entry.slots.length) {
			var slot = entry.slots[i];
			if (slot.occupied) {
				var oldTag = slot.tag;
				var oldLo = slot.lo;
				var oldGen = slot.gen;
				slot.occupied = false;
				slot.tag = 0;
				slot.lo = 0;
				slot.hi = 0;
				freed = freed + 1;
				switch (this.decL2IfNeeded(oldTag, oldLo, arenaId, i, oldGen)) {
					case Ok(_):
					case Err(e):
						if (firstErr == null) {
							firstErr = e;
						}
				};
			}
			i = i + 1;
		}

		var releasedBytes:Float = (entry.slots.length * 1.0) * (this.config.slotBytes * 1.0);
		this.currentMemoryBytes = this.currentMemoryBytes - releasedBytes;
		if (this.currentMemoryBytes < 0.0) {
			this.currentMemoryBytes = 0.0;
		}

		entry.slots = [];
		entry.freeSlotIds = [];
		entry.liveCount = 0;
		entry.live = false;
		this.liveArenas = this.liveArenas - 1;

		if (entry.arenaGen >= VmArena.MAX_GEN) {
			entry.retired = true;
			this.retiredArenas = this.retiredArenas + 1;
		} else {
			entry.arenaGen = entry.arenaGen + 1;
			this.freeArenaIds.push(arenaId);
		}
		this.arenas[arenaId] = entry;
		if (firstErr != null) {
			return Err(firstErr);
		}
		return Ok(freed);
	}

	/**
	 * Test helper to simulate slot generation reaching MAX_GEN without
	 * allocating/freeing 2^31-1 times.
	 */
	@:allow(beep.VmArenaTest)
	function setSlotGenForTest(handle:VmArenaHandle, newGen:Int):Result<Bool, ArenaError> {
		if (newGen <= 0) {
			return Err(VmArena.makeError(ARENA_INVALID_HANDLE, "newGen must be >= 1", handle.arenaId, handle.index, newGen));
		}
		var slot = switch (this.resolveLiveSlot(handle, false)) {
			case Ok(s): s;
			case Err(e): return Err(e);
		};
		slot.gen = newGen;
		var entry = this.arenas[handle.arenaId];
		entry.slots[handle.index] = slot;
		this.arenas[handle.arenaId] = entry;
		return Ok(true);
	}

	/**
	 * Test helper to simulate arenaGen reaching MAX_GEN without
	 * creating/dropping 2^31-1 arenas.
	 */
	@:allow(beep.VmArenaTest)
	function setArenaGenForTest(arenaId:Int, newGen:Int):Result<Bool, ArenaError> {
		if (newGen <= 0) {
			return Err(VmArena.makeError(ARENA_INVALID_HANDLE, "newGen must be >= 1", arenaId, -1, newGen));
		}
		if (arenaId < 0 || arenaId >= this.arenas.length) {
			return Err(VmArena.makeError(ARENA_INVALID_ID, "arenaId out of bounds", arenaId, -1, 0));
		}
		var entry = this.arenas[arenaId];
		if (!entry.live) {
			return Err(VmArena.makeError(ARENA_STALE_HANDLE, "arena is not live", arenaId, -1, entry.arenaGen));
		}
		entry.arenaGen = newGen;
		return Ok(true);
	}
}

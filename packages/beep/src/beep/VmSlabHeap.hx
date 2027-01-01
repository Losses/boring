package beep;

import haxe.io.Bytes;
import std.Result;
import beep.VmMemory;

enum SlabErrorCode {
	SLAB_INVALID_REF;
	SLAB_DOUBLE_FREE;
	SLAB_UNALIGNED_OFFSET;
	SLAB_FREED_PAGE;
	SLAB_INVALID_SIZE;
	SLAB_OOM;
	SLAB_OOB_ACCESS;
	SLAB_EXTENDED64_UNSUPPORTED;
	SLAB_INTERNAL_STATE;
}

enum SlabPageKind {
	PK_FREE;
	PK_SLAB;
	PK_LARGE_HEAD;
	PK_LARGE_CONT;
}

typedef SlabError = {
	code:SlabErrorCode,
	message:String,
	heapRef:Int,
	requestedBytes:Float,
	currentBytes:Float,
	limitBytes:Float
}

typedef SlabPageMeta = {
	pageIdx:Int,
	kind:SlabPageKind,
	sizeClassIdx:Int,
	slotSize:Int,
	slotCapacity:Int,
	usedCount:Int,
	bumpCursor:Int,
	freeHead:Int,
	localFreeHead:Int,
	bitmap:Array<Int>,
	idleTicks:Int,
	listPos:Int,
	largeByteLen:Float,
	largeSpanPages:Int,
	largeHeadPage:Int,
	largeBaseOffset:Int,
	largeSpanPageIds:Array<Int>
}

typedef SlabHandleEntry = {
	rawAddr:Int,
	gen:Int,
	live:Bool
}

typedef SlabStats = {
	liveObjects:Int,
	liveSlabPages:Int,
	liveLargePages:Int,
	emptySlabPages:Int,
	totalManagedPages:Int,
	utilization:Float,
	shrinkReleasedPages:Int
}

/**
 * Track E WU-25: Pure Boring L2 Slab Heap Allocator built on VmPagedMemory.
 *
 * Design follows packages/beep/docs/vm-memory.md §2.2 / §2.2.1 / §4:
 * - 8-byte aligned object header inside linear memory:
 *     bytes 0..3: refCount (u32 LE; 0 = freed, 0xFFFFFFFF = saturating immortal)
 *     byte  4:    objTag (u8)
 *     byte  5:    flags (u8)
 *     bytes 6..7: meta (u16 LE; child-ref count when FLAG_HAS_CHILD_REFS is set)
 * - mimalloc-inspired page-sharded single-size-class intrusive free / local_free
 *   dual lists with O(1) swap-and-collect when free empties.
 * - 32-bit occupancy bitmap using unsigned right shift (>>> 5) for double-free
 *   and bounds safety across arbitrary slot indices including bit 31.
 * - Direct pageIdx = heapRef >>> pageShift O(1) page metadata lookup.
 * - Geometric 8-byte-aligned size classes up to pageSize / 2 (max 8192 B),
 *   routing larger requests to LargePage whole/multi-page spans with overflow
 *   fast-reject before ceil(bytes / pageSize) arithmetic.
 * - Hysteresis shrink (tickShrink) honoring shrinkLowWatermark, shrinkIdleTicks,
 *   and minRetainedPages floor.
 * - Iterative worklist decRef (zero host recursion) tracing composite child
 *   HeapRefs stored sequentially at payload offset 0 .. childCount * 4 - 1.
 *
 * Zero TypeVm/BbcWriter/BbcReader imports.
 * Zero throw/try/catch/unwrap/expect, zero default:, zero StringBuf, zero EReg.
 */
class VmSlabHeap {
	public static inline var NULL_HEAP_REF:Int = 0;
	public static inline var HEADER_SIZE:Int = 8;
	public static inline var HANDLE_IDX_BITS:Int = 20;
	public static inline var HANDLE_IDX_MASK:Int = 0xFFFFF;
	public static inline var MAX_HANDLE_GEN:Int = 0x7FF;

	// Object tags (u8 at header byte 4)
	public static inline var OBJ_STRING:Int = 1;
	public static inline var OBJ_BYTES:Int = 2;
	public static inline var OBJ_ARRAY:Int = 3;
	public static inline var OBJ_RECORD:Int = 4;
	public static inline var OBJ_CLOSURE:Int = 5;
	public static inline var OBJ_MAP:Int = 6;
	public static inline var OBJ_VARIANT:Int = 7;
	public static inline var OBJ_LARGE:Int = 8;
	public static inline var OBJ_DYN:Int = 9;
	public static inline var OBJ_DECIMAL128:Int = 10;

	// Header flags (u8 at header byte 5)
	public static inline var FLAG_HAS_CHILD_REFS:Int = 1;
	public static inline var FLAG_IMMORTAL:Int = 2;
	public static inline var FLAG_LARGE:Int = 4;
	public static inline var FLAG_CONTAINS_COW:Int = 8;
	public static inline var FLAG_SHARED:Int = 16;
	public static inline var FLAG_FROZEN:Int = 32;

	// In Haxe signed 32-bit Int: 0xFFFFFFFF == -1, 0xFFFFFFFE == -2.
	public static inline var RC_IMMORTAL:Int = -1;
	public static inline var RC_MAX_MUTABLE:Int = -2;

	public static inline var MAX_SLAB_CUTOFF_CAP:Int = 8192;
	public static inline var MAX_CHILD_REFS_U16:Int = 65535;

	public static function errorCodeName(code:SlabErrorCode):String {
		return switch (code) {
			case SLAB_INVALID_REF: "SLAB_INVALID_REF";
			case SLAB_DOUBLE_FREE: "SLAB_DOUBLE_FREE";
			case SLAB_UNALIGNED_OFFSET: "SLAB_UNALIGNED_OFFSET";
			case SLAB_FREED_PAGE: "SLAB_FREED_PAGE";
			case SLAB_INVALID_SIZE: "SLAB_INVALID_SIZE";
			case SLAB_OOM: "SLAB_OOM";
			case SLAB_OOB_ACCESS: "SLAB_OOB_ACCESS";
			case SLAB_EXTENDED64_UNSUPPORTED: "SLAB_EXTENDED64_UNSUPPORTED";
			case SLAB_INTERNAL_STATE: "SLAB_INTERNAL_STATE";
		};
	}

	public static function makeError(
		code:SlabErrorCode,
		message:String,
		heapRef:Int,
		requestedBytes:Float,
		currentBytes:Float,
		limitBytes:Float
	):SlabError {
		return {
			code: code,
			message: message,
			heapRef: heapRef,
			requestedBytes: requestedBytes,
			currentBytes: currentBytes,
			limitBytes: limitBytes
		};
	}

	public static function buildSizeClasses(pageSize:Int):Array<Int> {
		var base:Array<Int> = [
			16, 24, 32, 48, 64, 96, 128, 192, 256, 384,
			512, 768, 1024, 1536, 2048, 3072, 4096, 6144, 8192
		];
		var halfPage = pageSize >>> 1;
		var cutoff = halfPage < MAX_SLAB_CUTOFF_CAP ? halfPage : MAX_SLAB_CUTOFF_CAP;
		var out:Array<Int> = [];
		var i = 0;
		while (i < base.length) {
			var s = base[i];
			if (s <= cutoff) {
				out.push(s);
			}
			i = i + 1;
		}
		return out;
	}

	public var mem:VmPagedMemory;
	public var cfg:ValidatedVmMemoryConfig;
	public var sizeClasses:Array<Int>;
	public var maxSlabSlotSize:Int;
	public var pageMeta:Array<SlabPageMeta>;
	public var partialPages:Array<Array<Int>>;
	public var worklist:Array<Int>;
	var decFreeList:Array<Int>;
	var decRollbackRefs:Array<Int>;
	var decRollbackRcs:Array<Int>;
	var decRefActive:Bool;
	var objDepth:Map<Int, Int>;
	var objNodes:Map<Int, Int>;
	var handleTable:Array<SlabHandleEntry>;
	var freeHandleIds:Array<Int>;

	public var retiredHandles:Int;
	public var liveObjects:Int;
	public var liveSlabPages:Int;
	public var emptySlabPages:Int;
	public var liveLargePages:Int;
	public var shrinkReleasedPages:Int;
	public var consecutiveShrinkTicks:Int;
	public var totalRotations:Int;
	public var onFreeBytes:Null<Int->Void>;
	public var extraLiveBytes:Null<Void->Float>;
	public var lastAllocBytes:Int;

	public function new(mem:VmPagedMemory) {
		this.mem = mem;
		this.cfg = mem.cfg;
		this.sizeClasses = buildSizeClasses(this.cfg.config.pageSize);
		this.maxSlabSlotSize = this.sizeClasses.length > 0 ? this.sizeClasses[this.sizeClasses.length - 1] : 0;
		this.pageMeta = [];
		this.partialPages = [];
		var i = 0;
		while (i < this.sizeClasses.length) {
			this.partialPages.push([]);
			i = i + 1;
		}
		this.worklist = [];
		this.decFreeList = [];
		this.decRollbackRefs = [];
		this.decRollbackRcs = [];
		this.decRefActive = false;
		this.objDepth = new Map<Int, Int>();
		this.objNodes = new Map<Int, Int>();
		// Reserve handle index 0 so NULL_HEAP_REF (0) is never issued.
		this.handleTable = [{ rawAddr: -1, gen: 0, live: false }];
		this.freeHandleIds = [];
		this.retiredHandles = 0;
		this.liveObjects = 0;
		this.liveSlabPages = 0;
		this.emptySlabPages = 0;
		this.liveLargePages = 0;
		this.shrinkReleasedPages = 0;
		this.consecutiveShrinkTicks = 0;
		this.totalRotations = 0;
		this.onFreeBytes = null;
		this.extraLiveBytes = null;
		this.lastAllocBytes = 0;
	}

	function totalQuotaBytes():Float {
		var cb = this.extraLiveBytes;
		if (cb != null) {
			return this.mem.currentBytes() + cb();
		}
		return this.mem.currentBytes();
	}

	function nextPageIsZero():Bool {
		if (this.mem.freePages.length > 0) {
			return this.mem.freePages[this.mem.freePages.length - 1] == 0;
		}
		return this.mem.allocatedPageCount == 0;
	}

	/**
	 * Exact byte footprint charged by the heap for a payload of payloadBytes:
	 * slab allocations charge slotSize; large allocations charge spanPages * pageSize
	 * including the page-0 HEADER_SIZE reservation when the head page is page 0.
	 */
	public function allocBytesForPayload(payloadBytes:Int):Int {
		if (payloadBytes < 0) {
			return 0;
		}
		var totalBytesF:Float = (HEADER_SIZE * 1.0) + (payloadBytes * 1.0);
		var pageSize = this.cfg.config.pageSize;
		var largeReserve:Float = this.nextPageIsZero() ? (HEADER_SIZE * 1.0) : 0.0;
		if (payloadBytes > this.maxSlabSlotSize - HEADER_SIZE) {
			var spanPages = Std.int(Math.ceil((totalBytesF + largeReserve) / (pageSize * 1.0)));
			return spanPages * pageSize;
		}
		var totalBytes = HEADER_SIZE + payloadBytes;
		var classIdx = this.selectSizeClass(totalBytes);
		if (classIdx < 0) {
			var spanPages = Std.int(Math.ceil((totalBytesF + largeReserve) / (pageSize * 1.0)));
			return spanPages * pageSize;
		}
		return this.sizeClasses[classIdx];
	}

	function allocHandle(rawAddr:Int):Result<Int, SlabError> {
		var hIdx = -1;
		if (this.freeHandleIds.length > 0) {
			var popped = this.freeHandleIds.pop();
			if (popped != null) {
				hIdx = popped;
			}
		}
		if (hIdx == -1) {
			if (this.handleTable.length > HANDLE_IDX_MASK) {
				return Err(makeError(
					SLAB_OOM,
					"L2 handle table exhausted",
					NULL_HEAP_REF,
					0.0,
					this.mem.currentBytes(),
					this.cfg.effectiveMaxBytes
				));
			}
			hIdx = this.handleTable.length;
			this.handleTable.push({ rawAddr: rawAddr, gen: 1, live: true });
			return Ok((1 << HANDLE_IDX_BITS) | hIdx);
		}
		var entry = this.handleTable[hIdx];
		entry.rawAddr = rawAddr;
		entry.live = true;
		this.handleTable[hIdx] = entry;
		return Ok((entry.gen << HANDLE_IDX_BITS) | hIdx);
	}

	function freeHandle(heapRef:Int):Void {
		var hIdx = heapRef & HANDLE_IDX_MASK;
		var gen = heapRef >>> HANDLE_IDX_BITS;
		if (hIdx <= 0 || hIdx >= this.handleTable.length) {
			return;
		}
		var entry = this.handleTable[hIdx];
		if (!entry.live || entry.gen != gen) {
			return;
		}
		entry.live = false;
		entry.rawAddr = -1;
		if (entry.gen >= MAX_HANDLE_GEN) {
			// Tombstone permanently to prevent generation wraparound ABA.
			this.handleTable[hIdx] = entry;
			this.retiredHandles = this.retiredHandles + 1;
			return;
		}
		entry.gen = entry.gen + 1;
		this.handleTable[hIdx] = entry;
		this.freeHandleIds.push(hIdx);
	}

	function resolveHandleToRaw(heapRef:Int, allowZeroRc:Bool):Result<Int, SlabError> {
		if (heapRef <= NULL_HEAP_REF) {
			return Err(makeError(
				SLAB_INVALID_REF,
				"null or negative HeapRef",
				heapRef,
				0.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		var hIdx = heapRef & HANDLE_IDX_MASK;
		var gen = heapRef >>> HANDLE_IDX_BITS;
		if (hIdx <= 0 || hIdx >= this.handleTable.length || gen <= 0) {
			return Err(makeError(
				SLAB_INVALID_REF,
				"HeapRef handle index or generation invalid",
				heapRef,
				0.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		var entry = this.handleTable[hIdx];
		if (!entry.live || entry.gen != gen) {
			return Err(makeError(
				SLAB_DOUBLE_FREE,
				"stale or freed HeapRef handle (generation mismatch)",
				heapRef,
				0.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		return Ok(entry.rawAddr);
	}

	public function getRawAddr(heapRef:Int):Result<Int, SlabError> {
		return this.resolveHandleToRaw(heapRef, false);
	}

	public function getHandleGen(heapRef:Int):Result<Int, SlabError> {
		return switch (this.resolveHandleToRaw(heapRef, false)) {
			case Ok(_): Ok(heapRef >>> HANDLE_IDX_BITS);
			case Err(e): Err(e);
		};
	}

	public function getHandleIndex(heapRef:Int):Int {
		return heapRef & HANDLE_IDX_MASK;
	}

	@:allow(beep.VmSlabHeapTest)
	function setHandleGenForTest(heapRef:Int, newGen:Int):Result<Int, SlabError> {
		var hIdx = heapRef & HANDLE_IDX_MASK;
		if (hIdx <= 0 || hIdx >= this.handleTable.length) {
			return Err(makeError(SLAB_INVALID_REF, "handle index out of range", heapRef, 0.0, this.mem.currentBytes(), this.cfg.effectiveMaxBytes));
		}
		if (newGen < 1 || newGen > MAX_HANDLE_GEN) {
			return Err(makeError(SLAB_INVALID_REF, "generation out of range", heapRef, 0.0, this.mem.currentBytes(), this.cfg.effectiveMaxBytes));
		}
		var entry = this.handleTable[hIdx];
		entry.gen = newGen;
		this.handleTable[hIdx] = entry;
		return Ok((newGen << HANDLE_IDX_BITS) | hIdx);
	}

	function ensurePageMetaCapacity(pageIdx:Int):Void {
		while (this.pageMeta.length <= pageIdx) {
			var idx = this.pageMeta.length;
			this.pageMeta.push({
				pageIdx: idx,
				kind: PK_FREE,
				sizeClassIdx: -1,
				slotSize: 0,
				slotCapacity: 0,
				usedCount: 0,
				bumpCursor: 0,
				freeHead: -1,
				localFreeHead: -1,
				bitmap: [],
				idleTicks: 0,
				listPos: -1,
				largeByteLen: 0.0,
				largeSpanPages: 0,
				largeHeadPage: -1,
				largeBaseOffset: 0,
				largeSpanPageIds: []
			});
		}
	}

	public function selectSizeClass(totalBytes:Int):Int {
		var i = 0;
		while (i < this.sizeClasses.length) {
			if (totalBytes <= this.sizeClasses[i]) {
				return i;
			}
			i = i + 1;
		}
		return -1;
	}

	public function totalManagedPages():Int {
		return this.liveSlabPages + this.liveLargePages;
	}

	public function countEmptySlabPages():Int {
		return this.emptySlabPages;
	}

	public function getStats():SlabStats {
		var empty = this.emptySlabPages;
		var managed = this.liveSlabPages + this.liveLargePages;
		var usedPages = (this.liveSlabPages - empty) + this.liveLargePages;
		var util = managed > 0 ? (usedPages * 1.0) / (managed * 1.0) : 0.0;
		return {
			liveObjects: this.liveObjects,
			liveSlabPages: this.liveSlabPages,
			liveLargePages: this.liveLargePages,
			emptySlabPages: empty,
			totalManagedPages: managed,
			utilization: util,
			shrinkReleasedPages: this.shrinkReleasedPages
		};
	}

	function mapMemErr(e:VmMemoryLimitError, heapRef:Int, requestedBytes:Float):SlabError {
		var code = switch (e.code) {
			case VM_MEM_OUT_OF_MEMORY: SLAB_OOM;
			case VM_MEM_INVALID_PAGE: SLAB_FREED_PAGE;
			case VM_MEM_OOB_ACCESS: SLAB_OOB_ACCESS;
			case VM_MEM_REF_OUT_OF_RANGE: SLAB_INVALID_REF;
			case VM_MEM_INVALID_CONFIG: SLAB_INTERNAL_STATE;
			case VM_MEM_STACK_OVERFLOW: SLAB_INTERNAL_STATE;
			case VM_MEM_STACK_UNDERFLOW: SLAB_INTERNAL_STATE;
			case VM_MEM_INVALID_SLOT: SLAB_INTERNAL_STATE;
			case VM_MEM_TYPE_MISMATCH: SLAB_INTERNAL_STATE;
		};
		return makeError(code, e.message, heapRef, requestedBytes, e.currentBytes, e.limitBytes);
	}

	function initSlabPage(pageIdx:Int, classIdx:Int):SlabPageMeta {
		this.ensurePageMetaCapacity(pageIdx);
		var pageSize = this.cfg.config.pageSize;
		var slotSize = this.sizeClasses[classIdx];
		var slotCapacity = Std.int(pageSize / slotSize);
		var wordCount = (slotCapacity + 31) >>> 5;
		var bm:Array<Int> = [];
		var w = 0;
		while (w < wordCount) {
			bm.push(0);
			w = w + 1;
		}
		// Reserve slot 0 on page 0 so NULL_HEAP_REF (0) is never returned by alloc().
		var startCursor = (pageIdx == 0 && slotCapacity > 1) ? 1 : 0;
		var meta = this.pageMeta[pageIdx];
		meta.pageIdx = pageIdx;
		meta.kind = PK_SLAB;
		meta.sizeClassIdx = classIdx;
		meta.slotSize = slotSize;
		meta.slotCapacity = slotCapacity;
		meta.usedCount = 0;
		meta.bumpCursor = startCursor;
		meta.freeHead = -1;
		meta.localFreeHead = -1;
		meta.bitmap = bm;
		meta.idleTicks = 0;
		meta.listPos = -1;
		meta.largeByteLen = 0.0;
		meta.largeSpanPages = 0;
		meta.largeHeadPage = -1;
		meta.largeBaseOffset = 0;
		meta.largeSpanPageIds = [];
		this.pageMeta[pageIdx] = meta;
		this.addPartialPage(classIdx, pageIdx);
		this.liveSlabPages = this.liveSlabPages + 1;
		this.emptySlabPages = this.emptySlabPages + 1;
		return this.pageMeta[pageIdx];
	}

	function tryPopSlotFromPage(pageIdx:Int):Int {
		var meta = this.pageMeta[pageIdx];
		if (meta.freeHead != -1) {
			var slotIdx = meta.freeHead;
			var slotOffset = slotIdx * meta.slotSize;
			var nextRes = this.mem.readI32LE(pageIdx, slotOffset + HEADER_SIZE);
			var nextSlot = switch (nextRes) {
				case Ok(v): v;
				case Err(_): -1;
			};
			meta.freeHead = nextSlot;
			this.pageMeta[pageIdx] = meta;
			return slotIdx;
		}
		if (meta.localFreeHead != -1) {
			// mimalloc-inspired O(1) free / local_free rotation
			meta.freeHead = meta.localFreeHead;
			meta.localFreeHead = -1;
			this.totalRotations = this.totalRotations + 1;
			var slotIdx = meta.freeHead;
			var slotOffset = slotIdx * meta.slotSize;
			var nextRes = this.mem.readI32LE(pageIdx, slotOffset + HEADER_SIZE);
			var nextSlot = switch (nextRes) {
				case Ok(v): v;
				case Err(_): -1;
			};
			meta.freeHead = nextSlot;
			this.pageMeta[pageIdx] = meta;
			return slotIdx;
		}
		if (meta.bumpCursor < meta.slotCapacity) {
			var slotIdx = meta.bumpCursor;
			meta.bumpCursor = meta.bumpCursor + 1;
			this.pageMeta[pageIdx] = meta;
			return slotIdx;
		}
		return -1;
	}

	function writeHeaderBytes(buf:Bytes, base:Int, refCount:Int, objTag:Int, flags:Int, meta16:Int):Void {
		buf.set(base, refCount & 0xFF);
		buf.set(base + 1, (refCount >>> 8) & 0xFF);
		buf.set(base + 2, (refCount >>> 16) & 0xFF);
		buf.set(base + 3, (refCount >>> 24) & 0xFF);
		buf.set(base + 4, objTag & 0xFF);
		buf.set(base + 5, flags & 0xFF);
		buf.set(base + 6, meta16 & 0xFF);
		buf.set(base + 7, (meta16 >>> 8) & 0xFF);
	}

	function readI32FromBytes(buf:Bytes, base:Int):Int {
		return buf.get(base) | (buf.get(base + 1) << 8) | (buf.get(base + 2) << 16) | (buf.get(base + 3) << 24);
	}

	function writeI32ToBytes(buf:Bytes, base:Int, val:Int):Void {
		buf.set(base, val & 0xFF);
		buf.set(base + 1, (val >>> 8) & 0xFF);
		buf.set(base + 2, (val >>> 16) & 0xFF);
		buf.set(base + 3, (val >>> 24) & 0xFF);
	}

	function readSpanByte(meta:SlabPageMeta, localPos:Int):Int {
		var pageSize = this.cfg.config.pageSize;
		var spanIdx = Std.int(localPos / pageSize);
		var pageOff = localPos - spanIdx * pageSize;
		var pid = meta.largeSpanPageIds[spanIdx];
		var pbuf = this.mem.pages[pid];
		return pbuf != null ? pbuf.get(pageOff) : 0;
	}

	function writeSpanByte(meta:SlabPageMeta, localPos:Int, val:Int):Void {
		var pageSize = this.cfg.config.pageSize;
		var spanIdx = Std.int(localPos / pageSize);
		var pageOff = localPos - spanIdx * pageSize;
		var pid = meta.largeSpanPageIds[spanIdx];
		var pbuf = this.mem.pages[pid];
		if (pbuf != null) {
			pbuf.set(pageOff, val & 0xFF);
			this.mem.pages[pid] = pbuf;
		}
	}

	function readSpanI32LE(meta:SlabPageMeta, localPos:Int):Int {
		var b0 = this.readSpanByte(meta, localPos);
		var b1 = this.readSpanByte(meta, localPos + 1);
		var b2 = this.readSpanByte(meta, localPos + 2);
		var b3 = this.readSpanByte(meta, localPos + 3);
		return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
	}

	function writeSpanI32LE(meta:SlabPageMeta, localPos:Int, val:Int):Void {
		this.writeSpanByte(meta, localPos, val & 0xFF);
		this.writeSpanByte(meta, localPos + 1, (val >>> 8) & 0xFF);
		this.writeSpanByte(meta, localPos + 2, (val >>> 16) & 0xFF);
		this.writeSpanByte(meta, localPos + 3, (val >>> 24) & 0xFF);
	}

	function writeSpanHeader(meta:SlabPageMeta, localPos:Int, refCount:Int, objTag:Int, flags:Int, meta16:Int):Void {
		this.writeSpanI32LE(meta, localPos, refCount);
		this.writeSpanByte(meta, localPos + 4, objTag & 0xFF);
		this.writeSpanByte(meta, localPos + 5, flags & 0xFF);
		this.writeSpanByte(meta, localPos + 6, meta16 & 0xFF);
		this.writeSpanByte(meta, localPos + 7, (meta16 >>> 8) & 0xFF);
	}

	function writeSpanBytes(meta:SlabPageMeta, localPos:Int, src:Bytes, srcOffset:Int, len:Int):Void {
		var pageSize = this.cfg.config.pageSize;
		var remaining = len;
		var curPos = localPos;
		var curSrc = srcOffset;
		while (remaining > 0) {
			var spanIdx = Std.int(curPos / pageSize);
			var pageOff = curPos - spanIdx * pageSize;
			var avail = pageSize - pageOff;
			var chunk = remaining < avail ? remaining : avail;
			var pid = meta.largeSpanPageIds[spanIdx];
			var pbuf = this.mem.pages[pid];
			if (pbuf != null) {
				pbuf.blit(pageOff, src, curSrc, chunk);
				this.mem.pages[pid] = pbuf;
			}
			curPos = curPos + chunk;
			curSrc = curSrc + chunk;
			remaining = remaining - chunk;
		}
	}

	function readSpanBytes(meta:SlabPageMeta, localPos:Int, len:Int, dst:Bytes, dstOffset:Int):Void {
		var pageSize = this.cfg.config.pageSize;
		var remaining = len;
		var curPos = localPos;
		var curDst = dstOffset;
		while (remaining > 0) {
			var spanIdx = Std.int(curPos / pageSize);
			var pageOff = curPos - spanIdx * pageSize;
			var avail = pageSize - pageOff;
			var chunk = remaining < avail ? remaining : avail;
			var pid = meta.largeSpanPageIds[spanIdx];
			var pbuf = this.mem.pages[pid];
			if (pbuf != null) {
				dst.blit(curDst, pbuf, pageOff, chunk);
			}
			curPos = curPos + chunk;
			curDst = curDst + chunk;
			remaining = remaining - chunk;
		}
	}

	function zeroSpanBytes(meta:SlabPageMeta, localPos:Int, len:Int):Void {
		var pageSize = this.cfg.config.pageSize;
		var remaining = len;
		var curPos = localPos;
		while (remaining > 0) {
			var spanIdx = Std.int(curPos / pageSize);
			var pageOff = curPos - spanIdx * pageSize;
			var avail = pageSize - pageOff;
			var chunk = remaining < avail ? remaining : avail;
			var pid = meta.largeSpanPageIds[spanIdx];
			var pbuf = this.mem.pages[pid];
			if (pbuf != null) {
				var z = pageOff;
				var zEnd = pageOff + chunk;
				while (z < zEnd) {
					pbuf.set(z, 0);
					z = z + 1;
				}
				this.mem.pages[pid] = pbuf;
			}
			curPos = curPos + chunk;
			remaining = remaining - chunk;
		}
	}

	function readObjByte(meta:SlabPageMeta, baseOffset:Int, buf:Null<Bytes>, relOff:Int):Int {
		if (buf != null) {
			var pbuf = this.mem.pages[meta.pageIdx];
			return pbuf != null ? pbuf.get(baseOffset + relOff) : 0;
		}
		return this.readSpanByte(meta, baseOffset + relOff);
	}

	function writeObjByte(meta:SlabPageMeta, baseOffset:Int, buf:Null<Bytes>, relOff:Int, val:Int):Void {
		if (buf != null) {
			var pbuf = this.mem.pages[meta.pageIdx];
			if (pbuf != null) {
				pbuf.set(baseOffset + relOff, val & 0xFF);
				this.mem.pages[meta.pageIdx] = pbuf;
			}
		} else {
			this.writeSpanByte(meta, baseOffset + relOff, val);
		}
	}

	function readObjI32LE(meta:SlabPageMeta, baseOffset:Int, buf:Null<Bytes>, relOff:Int):Int {
		if (buf != null) {
			var pbuf = this.mem.pages[meta.pageIdx];
			return pbuf != null ? this.readI32FromBytes(pbuf, baseOffset + relOff) : 0;
		}
		return this.readSpanI32LE(meta, baseOffset + relOff);
	}

	function writeObjI32LE(meta:SlabPageMeta, baseOffset:Int, buf:Null<Bytes>, relOff:Int, val:Int):Void {
		if (buf != null) {
			var pbuf = this.mem.pages[meta.pageIdx];
			if (pbuf != null) {
				this.writeI32ToBytes(pbuf, baseOffset + relOff, val);
				this.mem.pages[meta.pageIdx] = pbuf;
			}
		} else {
			this.writeSpanI32LE(meta, baseOffset + relOff, val);
		}
	}

	function readObjU16(meta:SlabPageMeta, baseOffset:Int, buf:Null<Bytes>, relOff:Int):Int {
		var lo = this.readObjByte(meta, baseOffset, buf, relOff);
		var hi = this.readObjByte(meta, baseOffset, buf, relOff + 1);
		return lo | (hi << 8);
	}

	function isSlotOccupied(meta:SlabPageMeta, slotIdx:Int):Bool {
		var wordIdx = slotIdx >>> 5;
		if (wordIdx < 0 || wordIdx >= meta.bitmap.length) {
			return false;
		}
		var bit = 1 << (slotIdx & 31);
		return (meta.bitmap[wordIdx] & bit) != 0;
	}

	function setSlotOccupied(pageIdx:Int, slotIdx:Int, occupied:Bool):Void {
		var wordIdx = slotIdx >>> 5;
		var bit = 1 << (slotIdx & 31);
		var m = this.pageMeta[pageIdx];
		if (occupied) {
			m.bitmap[wordIdx] = m.bitmap[wordIdx] | bit;
		} else {
			m.bitmap[wordIdx] = m.bitmap[wordIdx] & (~bit);
		}
		this.pageMeta[pageIdx] = m;
	}

	/**
	 * Allocates an L2 object with an 8-byte header and initial refCount = 1.
	 * Small objects (8 + payloadBytes <= maxSlabSlotSize) use page-sharded Slab pages.
	 * Larger objects route to the LargePage fast path with overflow fast-reject.
	 */
	public function alloc(objTag:Int, payloadBytes:Int, flags:Int = 0, meta16:Int = 0):Result<Int, SlabError> {
		if (this.cfg.isExtended64) {
			return Err(makeError(
				SLAB_EXTENDED64_UNSUPPORTED,
				"compact 32-bit VmSlabHeap does not support extended 64-bit mode",
				NULL_HEAP_REF,
				payloadBytes * 1.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		if (payloadBytes < 0) {
			return Err(makeError(
				SLAB_INVALID_SIZE,
				"payloadBytes must be >= 0",
				NULL_HEAP_REF,
				payloadBytes * 1.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		if ((flags & FLAG_HAS_CHILD_REFS) != 0 && (meta16 * 1.0) * 4.0 > payloadBytes * 1.0) {
			return Err(makeError(
				SLAB_OOB_ACCESS,
				"child ref count exceeds payloadBytes",
				NULL_HEAP_REF,
				(meta16 * 1.0) * 4.0,
				payloadBytes * 1.0,
				this.cfg.effectiveMaxBytes
			));
		}
		var totalBytesF:Float = (HEADER_SIZE * 1.0) + (payloadBytes * 1.0);
		// Overflow fast-reject BEFORE any rounding/page calculation
		if (totalBytesF > this.cfg.effectiveMaxBytes) {
			return Err(makeError(
				SLAB_OOM,
				"requested allocation exceeds effectiveMaxBytes",
				NULL_HEAP_REF,
				totalBytesF,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		if (payloadBytes > this.maxSlabSlotSize - HEADER_SIZE) {
			return this.allocLarge(objTag, payloadBytes, flags, meta16);
		}
		var totalBytes = HEADER_SIZE + payloadBytes;
		var classIdx = this.selectSizeClass(totalBytes);
		if (classIdx < 0) {
			return this.allocLarge(objTag, payloadBytes, flags, meta16);
		}

		var pages = this.partialPages[classIdx];
		var chosenPageIdx = -1;
		var chosenSlot = -1;
		while (pages.length > 0) {
			var pIdx = pages[pages.length - 1];
			var slot = this.tryPopSlotFromPage(pIdx);
			if (slot != -1) {
				chosenPageIdx = pIdx;
				chosenSlot = slot;
				break;
			}
			this.removePartialPage(classIdx, pIdx);
			pages = this.partialPages[classIdx];
		}
		if (chosenPageIdx == -1) {
			var pageBytesF:Float = this.cfg.config.pageSize * 1.0;
			var quotaBytes = this.totalQuotaBytes();
			if (quotaBytes + pageBytesF > this.cfg.effectiveMaxBytes) {
				return Err(makeError(
					SLAB_OOM,
					"slab page allocation exceeds unified effectiveMaxBytes quota",
					NULL_HEAP_REF,
					pageBytesF,
					quotaBytes,
					this.cfg.effectiveMaxBytes
				));
			}
			var newPageRes = this.mem.allocPage();
			var newPageIdx = switch (newPageRes) {
				case Ok(id): id;
				case Err(e):
					return Err(this.mapMemErr(e, NULL_HEAP_REF, totalBytesF));
			};
			this.initSlabPage(newPageIdx, classIdx);
			chosenPageIdx = newPageIdx;
			chosenSlot = this.tryPopSlotFromPage(chosenPageIdx);
			if (chosenSlot == -1) {
				return Err(makeError(
					SLAB_INTERNAL_STATE,
					"newly allocated slab page has no available slot",
					NULL_HEAP_REF,
					totalBytesF,
					this.mem.currentBytes(),
					this.cfg.effectiveMaxBytes
				));
			}
		}

		var chosenMeta = this.pageMeta[chosenPageIdx];
		var slotOffset = chosenSlot * chosenMeta.slotSize;
		var pageBytes = this.mem.pages[chosenPageIdx];
		if (pageBytes == null) {
			return Err(makeError(
				SLAB_FREED_PAGE,
				"slab backing page buffer missing",
				NULL_HEAP_REF,
				totalBytesF,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		// Zero the payload region so freshly recycled slots never leak old data
		var z = slotOffset + HEADER_SIZE;
		var zEnd = slotOffset + chosenMeta.slotSize;
		while (z < zEnd) {
			pageBytes.set(z, 0);
			z = z + 1;
		}
		this.writeHeaderBytes(pageBytes, slotOffset, 1, objTag, flags & (~FLAG_LARGE), meta16);
		var rawAddr = switch (VmMemory.encodeHeapRef32(this.cfg, chosenPageIdx, slotOffset)) {
			case Ok(r): r;
			case Err(e): return Err(this.mapMemErr(e, NULL_HEAP_REF, totalBytesF));
		};
		var handleRef = switch (this.allocHandle(rawAddr)) {
			case Ok(h): h;
			case Err(e):
				this.writeI32ToBytes(pageBytes, slotOffset, 0);
				this.writeI32ToBytes(pageBytes, slotOffset + HEADER_SIZE, chosenMeta.localFreeHead);
				this.mem.pages[chosenPageIdx] = pageBytes;
				chosenMeta.localFreeHead = chosenSlot;
				this.pageMeta[chosenPageIdx] = chosenMeta;
				return Err(e);
		};
		this.mem.pages[chosenPageIdx] = pageBytes;
		this.setSlotOccupied(chosenPageIdx, chosenSlot, true);
		chosenMeta = this.pageMeta[chosenPageIdx];
		var wasEmpty = chosenMeta.usedCount == 0;
		chosenMeta.usedCount = chosenMeta.usedCount + 1;
		chosenMeta.idleTicks = 0;
		this.pageMeta[chosenPageIdx] = chosenMeta;
		if (wasEmpty) {
			this.emptySlabPages = this.emptySlabPages - 1;
		}
		if (!this.hasFreeSlot(chosenMeta)) {
			this.removePartialPage(classIdx, chosenPageIdx);
		}
		this.liveObjects = this.liveObjects + 1;

		this.lastAllocBytes = chosenMeta.slotSize;
		return Ok(handleRef);
	}

	function rollbackSpanPages(spanIds:Array<Int>):Void {
		var rb = 0;
		while (rb < spanIds.length) {
			this.mem.freePage(spanIds[rb]);
			rb = rb + 1;
		}
	}

	function allocLarge(objTag:Int, payloadBytes:Int, flags:Int, meta16:Int):Result<Int, SlabError> {
		if ((flags & FLAG_HAS_CHILD_REFS) != 0 && (meta16 * 1.0) * 4.0 > payloadBytes * 1.0) {
			return Err(makeError(
				SLAB_OOB_ACCESS,
				"child ref count exceeds payloadBytes",
				NULL_HEAP_REF,
				(meta16 * 1.0) * 4.0,
				payloadBytes * 1.0,
				this.cfg.effectiveMaxBytes
			));
		}
		var pageSize = this.cfg.config.pageSize;
		var totalBytesF:Float = (HEADER_SIZE * 1.0) + (payloadBytes * 1.0);
		if (totalBytesF > 2147483647.0 || totalBytesF > this.cfg.effectiveMaxBytes) {
			return Err(makeError(
				SLAB_OOM,
				"large allocation exceeds 32-bit byte limit or effectiveMaxBytes",
				NULL_HEAP_REF,
				totalBytesF,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		var spanPages = Std.int(Math.ceil(totalBytesF / (pageSize * 1.0)));
		if (spanPages < 1) {
			spanPages = 1;
		}
		var remainingPages = this.cfg.effectiveMaxPages - this.mem.livePageCount;
		if (spanPages > remainingPages) {
			return Err(makeError(
				SLAB_OOM,
				"large allocation exceeds maxPages quota",
				NULL_HEAP_REF,
				totalBytesF,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		var quotaBytesBefore = this.totalQuotaBytes();
		var spanBytesF:Float = (spanPages * 1.0) * (pageSize * 1.0);
		if (quotaBytesBefore + spanBytesF > this.cfg.effectiveMaxBytes) {
			return Err(makeError(
				SLAB_OOM,
				"large allocation exceeds unified effectiveMaxBytes quota",
				NULL_HEAP_REF,
				spanBytesF,
				quotaBytesBefore,
				this.cfg.effectiveMaxBytes
			));
		}

		var spanIds:Array<Int> = [];
		var p = 0;
		while (p < spanPages) {
			var res = this.mem.allocPage();
			switch (res) {
				case Ok(id):
					spanIds.push(id);
				case Err(e):
					this.rollbackSpanPages(spanIds);
					return Err(this.mapMemErr(e, NULL_HEAP_REF, totalBytesF));
			};
			p = p + 1;
		}

		var headPage = spanIds[0];
		// Reserve 8 bytes on page 0 so encodeHeapRef32(cfg, 0, 8) == 8 != NULL_HEAP_REF (0).
		var largeBaseOffset = headPage == 0 ? HEADER_SIZE : 0;
		var totalSpanBytesF:Float = (largeBaseOffset * 1.0) + totalBytesF;
		if (totalSpanBytesF > 2147483647.0 || totalSpanBytesF > this.cfg.effectiveMaxBytes) {
			this.rollbackSpanPages(spanIds);
			return Err(makeError(
				SLAB_OOM,
				"large allocation with page-0 reservation exceeds limit",
				NULL_HEAP_REF,
				totalSpanBytesF,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		var neededSpanPages = Std.int(Math.ceil(totalSpanBytesF / (pageSize * 1.0)));
		var neededSpanBytesF:Float = (neededSpanPages * 1.0) * (pageSize * 1.0);
		if (quotaBytesBefore + neededSpanBytesF > this.cfg.effectiveMaxBytes) {
			this.rollbackSpanPages(spanIds);
			return Err(makeError(
				SLAB_OOM,
				"large allocation with page-0 reservation exceeds unified effectiveMaxBytes quota",
				NULL_HEAP_REF,
				neededSpanBytesF,
				quotaBytesBefore,
				this.cfg.effectiveMaxBytes
			));
		}
		while (spanIds.length < neededSpanPages) {
			if (this.mem.livePageCount >= this.cfg.effectiveMaxPages) {
				this.rollbackSpanPages(spanIds);
				return Err(makeError(
					SLAB_OOM,
					"large allocation extra reservation page exceeds maxPages quota",
					NULL_HEAP_REF,
					totalSpanBytesF,
					this.mem.currentBytes(),
					this.cfg.effectiveMaxBytes
				));
			}
			var extraRes = this.mem.allocPage();
			switch (extraRes) {
				case Ok(id):
					spanIds.push(id);
				case Err(e):
					this.rollbackSpanPages(spanIds);
					return Err(this.mapMemErr(e, NULL_HEAP_REF, totalSpanBytesF));
			};
		}

		var rawAddr = switch (VmMemory.encodeHeapRef32(this.cfg, headPage, largeBaseOffset)) {
			case Ok(r): r;
			case Err(e):
				this.rollbackSpanPages(spanIds);
				return Err(this.mapMemErr(e, NULL_HEAP_REF, totalBytesF));
		};
		var heapRef = switch (this.allocHandle(rawAddr)) {
			case Ok(h): h;
			case Err(e):
				this.rollbackSpanPages(spanIds);
				return Err(e);
		};

		var totalBytes = HEADER_SIZE + payloadBytes;
		var finalSpanPages = spanIds.length;

		this.ensurePageMetaCapacity(headPage);
		var headMeta = this.pageMeta[headPage];
		headMeta.pageIdx = headPage;
		headMeta.kind = PK_LARGE_HEAD;
		headMeta.sizeClassIdx = -1;
		headMeta.slotSize = totalBytes;
		headMeta.slotCapacity = 1;
		headMeta.usedCount = 1;
		headMeta.bumpCursor = 1;
		headMeta.freeHead = -1;
		headMeta.localFreeHead = -1;
		headMeta.bitmap = [1];
		headMeta.idleTicks = 0;
		headMeta.largeByteLen = totalBytesF;
		headMeta.largeSpanPages = finalSpanPages;
		headMeta.largeHeadPage = headPage;
		headMeta.largeBaseOffset = largeBaseOffset;
		headMeta.largeSpanPageIds = spanIds;
		this.pageMeta[headPage] = headMeta;

		var c = 1;
		while (c < spanIds.length) {
			var cid = spanIds[c];
			this.ensurePageMetaCapacity(cid);
			var cm = this.pageMeta[cid];
			cm.pageIdx = cid;
			cm.kind = PK_LARGE_CONT;
			cm.sizeClassIdx = -1;
			cm.slotSize = 0;
			cm.slotCapacity = 0;
			cm.usedCount = 1;
			cm.largeHeadPage = headPage;
			cm.largeBaseOffset = 0;
			cm.largeSpanPages = 0;
			cm.largeSpanPageIds = [];
			this.pageMeta[cid] = cm;
			c = c + 1;
		}

		this.zeroSpanBytes(headMeta, largeBaseOffset + HEADER_SIZE, payloadBytes);
		this.writeSpanHeader(headMeta, largeBaseOffset, 1, objTag, flags | FLAG_LARGE, meta16);

		this.liveLargePages = this.liveLargePages + finalSpanPages;
		this.liveObjects = this.liveObjects + 1;
		this.lastAllocBytes = finalSpanPages * pageSize;

		return Ok(heapRef);
	}

	/**
	 * Allocates a composite object storing `childRefs` sequentially at payload
	 * bytes 0 .. childRefs.length * 4 - 1, with FLAG_HAS_CHILD_REFS set and
	 * child count recorded in header meta (u16).
	 */
	public function allocComposite(objTag:Int, childRefs:Array<Int>, extraFlags:Int = 0):Result<Int, SlabError> {
		if (childRefs.length > MAX_CHILD_REFS_U16) {
			return Err(makeError(
				SLAB_INVALID_SIZE,
				"composite child ref count exceeds u16 header meta capacity",
				NULL_HEAP_REF,
				childRefs.length * 4.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		var payloadBytes = childRefs.length * 4;
		var flags = extraFlags | FLAG_HAS_CHILD_REFS;
		var refRes = this.alloc(objTag, payloadBytes, flags, childRefs.length);
		var heapRef = switch (refRes) {
			case Ok(r): r;
			case Err(e):
				return Err(e);
		};
		var i = 0;
		while (i < childRefs.length) {
			var wr = this.writePayloadI32LE(heapRef, i * 4, childRefs[i]);
			switch (wr) {
				case Ok(_):
				case Err(e):
					this.free(heapRef);
					return Err(e);
			};
			i = i + 1;
		}
		return Ok(heapRef);
	}

	function resolveLiveObject(heapRef:Int):Result<{ meta:SlabPageMeta, slotIdx:Int, baseOffset:Int, buf:Null<Bytes>, payloadLen:Int }, SlabError> {
		var rawAddr = switch (this.resolveHandleToRaw(heapRef, false)) {
			case Ok(r): r;
			case Err(e): return Err(e);
		};
		var pageIdx = VmMemory.decodeHeapRef32Page(this.cfg, rawAddr);
		var offset = VmMemory.decodeHeapRef32Offset(this.cfg, rawAddr);
		if (pageIdx < 0 || pageIdx >= this.pageMeta.length) {
			return Err(makeError(
				SLAB_FREED_PAGE,
				"HeapRef points to unallocated or invalid page",
				heapRef,
				0.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		var meta = this.pageMeta[pageIdx];
		return switch (meta.kind) {
			case PK_FREE:
				Err(makeError(
					SLAB_FREED_PAGE,
					"HeapRef points to freed page",
					heapRef,
					0.0,
					this.mem.currentBytes(),
					this.cfg.effectiveMaxBytes
				));
			case PK_LARGE_CONT:
				Err(makeError(
					SLAB_INVALID_REF,
					"HeapRef points to LargePage continuation page",
					heapRef,
					0.0,
					this.mem.currentBytes(),
					this.cfg.effectiveMaxBytes
				));
			case PK_LARGE_HEAD:
				if (offset != meta.largeBaseOffset) {
					return Err(makeError(
						SLAB_UNALIGNED_OFFSET,
						"LargePage HeapRef offset must equal largeBaseOffset",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				if (meta.usedCount == 0 || meta.largeSpanPageIds.length == 0) {
					return Err(makeError(
						SLAB_DOUBLE_FREE,
						"LargePage object is already freed",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				if (!this.mem.pageLive[pageIdx] || this.mem.pages[pageIdx] == null) {
					return Err(makeError(
						SLAB_FREED_PAGE,
						"LargePage backing head page is not live",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				var lrc = this.readSpanI32LE(meta, meta.largeBaseOffset);
				if (lrc == 0) {
					return Err(makeError(
						SLAB_DOUBLE_FREE,
						"LargePage object refCount is 0",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				Ok({
					meta: meta,
					slotIdx: 0,
					baseOffset: meta.largeBaseOffset,
					buf: null,
					payloadLen: Std.int(meta.largeByteLen) - HEADER_SIZE
				});
			case PK_SLAB:
				if (meta.slotSize <= 0 || (offset % meta.slotSize) != 0) {
					return Err(makeError(
						SLAB_UNALIGNED_OFFSET,
						"Slab HeapRef offset is not aligned to slotSize",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				var slotIdx = Std.int(offset / meta.slotSize);
				if (slotIdx < 0 || slotIdx >= meta.slotCapacity) {
					return Err(makeError(
						SLAB_INVALID_REF,
						"Slab slot index out of bounds",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				if (!this.isSlotOccupied(meta, slotIdx)) {
					return Err(makeError(
						SLAB_DOUBLE_FREE,
						"Slab slot is already free (double-free or stale ref)",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				if (!this.mem.pageLive[pageIdx]) {
					return Err(makeError(
						SLAB_FREED_PAGE,
						"Slab backing page is not live",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				var pbuf = this.mem.pages[pageIdx];
				if (pbuf == null) {
					return Err(makeError(
						SLAB_FREED_PAGE,
						"Slab backing page buffer missing",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				var src = this.readI32FromBytes(pbuf, offset);
				if (src == 0) {
					return Err(makeError(
						SLAB_DOUBLE_FREE,
						"Slab object refCount is 0",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				Ok({
					meta: meta,
					slotIdx: slotIdx,
					baseOffset: offset,
					buf: pbuf,
					payloadLen: meta.slotSize - HEADER_SIZE
				});
		};
	}

	public function getRefCount(heapRef:Int):Result<Int, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj): Ok(this.readObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0));
			case Err(e): Err(e);
		};
	}

	@:allow(beep.VmSlabHeapTest)
	function setRefCountForTest(heapRef:Int, rc:Int):Result<Bool, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0, rc);
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function getObjTag(heapRef:Int):Result<Int, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj): Ok(this.readObjByte(obj.meta, obj.baseOffset, obj.buf, 4));
			case Err(e): Err(e);
		};
	}

	public function getFlags(heapRef:Int):Result<Int, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj): Ok(this.readObjByte(obj.meta, obj.baseOffset, obj.buf, 5));
			case Err(e): Err(e);
		};
	}

	public function getMeta16(heapRef:Int):Result<Int, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				Ok(this.readObjU16(obj.meta, obj.baseOffset, obj.buf, 6));
			case Err(e): Err(e);
		};
	}

	@:allow(beep.VmSlabHeapTest)
	function setMeta16ForTest(heapRef:Int, meta16:Int):Result<Bool, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				this.writeObjByte(obj.meta, obj.baseOffset, obj.buf, 6, meta16 & 0xFF);
				this.writeObjByte(obj.meta, obj.baseOffset, obj.buf, 7, (meta16 >>> 8) & 0xFF);
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function isUnique(heapRef:Int):Result<Bool, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj): Ok(this.readObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0) == 1);
			case Err(e): Err(e);
		};
	}

	public function markShared(heapRef:Int):Result<Bool, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				var cur = this.readObjByte(obj.meta, obj.baseOffset, obj.buf, 5);
				this.writeObjByte(obj.meta, obj.baseOffset, obj.buf, 5, cur | FLAG_SHARED);
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function markImmortal(heapRef:Int):Result<Bool, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0, RC_IMMORTAL);
				var cur = this.readObjByte(obj.meta, obj.baseOffset, obj.buf, 5);
				this.writeObjByte(obj.meta, obj.baseOffset, obj.buf, 5, cur | FLAG_IMMORTAL);
				Ok(true);
			case Err(e): Err(e);
		};
	}

	/**
	 * Increments refCount with saturating semantics at 0xFFFFFFFF (RC_IMMORTAL = -1).
	 * incRef(0xFFFFFFFE) -> 0xFFFFFFFF; incRef(0xFFFFFFFF) -> no-op.
	 */
	public function incRef(heapRef:Int):Result<Int, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				var rc = this.readObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0);
				if (rc == RC_IMMORTAL) {
					return Ok(RC_IMMORTAL);
				}
				if (rc == RC_MAX_MUTABLE) {
					this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0, RC_IMMORTAL);
					var cur = this.readObjByte(obj.meta, obj.baseOffset, obj.buf, 5);
					this.writeObjByte(obj.meta, obj.baseOffset, obj.buf, 5, cur | FLAG_IMMORTAL);
					return Ok(RC_IMMORTAL);
				}
				var nextRc = rc + 1;
				this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0, nextRc);
				Ok(nextRc);
			case Err(e): Err(e);
		};
	}

	public function getNestingDepth(heapRef:Int):Int {
		var d = this.objDepth.get(heapRef);
		return d != null ? d : 1;
	}

	public function getNodeCount(heapRef:Int):Int {
		var n = this.objNodes.get(heapRef);
		return n != null ? n : 1;
	}

	public function setGraphMetrics(heapRef:Int, depth:Int, nodes:Int):Void {
		if (depth > 1) {
			this.objDepth.set(heapRef, depth);
		}
		if (nodes > 1) {
			this.objNodes.set(heapRef, nodes);
		}
	}

	function freeResolvedImmediate(heapRef:Int, meta:SlabPageMeta, slotIdx:Int, baseOffset:Int, buf:Null<Bytes>):Void {
		this.objDepth.remove(heapRef);
		this.objNodes.remove(heapRef);
		this.freeHandle(heapRef);
		switch (meta.kind) {
			case PK_SLAB:
				if (buf != null) {
					this.setSlotOccupied(meta.pageIdx, slotIdx, false);
					var pm = this.pageMeta[meta.pageIdx];
					var pbuf = this.mem.pages[meta.pageIdx];
					if (pbuf != null) {
						this.writeI32ToBytes(pbuf, baseOffset, 0);
						// Push onto localFreeHead using intrusive 4-byte next pointer in payload bytes 0..3
						this.writeI32ToBytes(pbuf, baseOffset + HEADER_SIZE, pm.localFreeHead);
						this.mem.pages[meta.pageIdx] = pbuf;
					}
					pm.localFreeHead = slotIdx;
					pm.usedCount = pm.usedCount - 1;
					var freedSlabBytes = meta.slotSize;
					this.liveObjects = this.liveObjects - 1;
					if (pm.usedCount == 0) {
						pm.idleTicks = 0;
						this.emptySlabPages = this.emptySlabPages + 1;
					}
					var wasUnlinked = pm.listPos == -1;
					var relinkClassIdx = pm.sizeClassIdx;
					this.pageMeta[meta.pageIdx] = pm;
					if (wasUnlinked) {
						this.addPartialPage(relinkClassIdx, meta.pageIdx);
					}
					if (this.onFreeBytes != null && freedSlabBytes > 0) {
						this.onFreeBytes(freedSlabBytes);
					}
				}
			case PK_LARGE_HEAD:
				this.writeSpanI32LE(meta, baseOffset, 0);
				var ids = meta.largeSpanPageIds;
				var spanCount = meta.largeSpanPages;
				var i = 0;
				while (i < ids.length) {
					var pid = ids[i];
					var pm = this.pageMeta[pid];
					pm.kind = PK_FREE;
					pm.usedCount = 0;
					pm.largeByteLen = 0.0;
					pm.largeSpanPages = 0;
					pm.largeHeadPage = -1;
					pm.largeBaseOffset = 0;
					pm.largeSpanPageIds = [];
					this.pageMeta[pid] = pm;
					this.mem.freePage(pid);
					i = i + 1;
				}
				this.liveLargePages = this.liveLargePages - spanCount;
				this.liveObjects = this.liveObjects - 1;
				var freedLargeBytes = spanCount * this.cfg.config.pageSize;
				if (this.onFreeBytes != null && freedLargeBytes > 0) {
					this.onFreeBytes(freedLargeBytes);
				}
			case PK_FREE:
			case PK_LARGE_CONT:
		};
	}

	/**
	 * Direct explicit free for tests and internal cleanup.
	 * Validates ref, alignment, live page, and bitmap occupancy (rejects double-free).
	 */
	public function free(heapRef:Int):Result<Bool, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				this.freeResolvedImmediate(heapRef, obj.meta, obj.slotIdx, obj.baseOffset, obj.buf);
				Ok(true);
			case Err(e): Err(e);
		};
	}

	function rollbackDecRefCounts(rRefs:Array<Int>, rRcs:Array<Int>, rollbackLen:Int):Void {
		var i = rollbackLen - 1;
		while (i >= 0) {
			var rRef = rRefs[i];
			var origRc = rRcs[i];
			switch (this.resolveObjectAllowZeroRc(rRef)) {
				case Ok(obj):
					this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0, origRc);
				case Err(_):
			}
			i = i - 1;
		}
	}

	function resolveObjectAllowZeroRc(heapRef:Int):Result<{ meta:SlabPageMeta, slotIdx:Int, baseOffset:Int, buf:Null<Bytes>, payloadLen:Int }, SlabError> {
		var rawAddr = switch (this.resolveHandleToRaw(heapRef, true)) {
			case Ok(r): r;
			case Err(e): return Err(e);
		};
		var pageIdx = VmMemory.decodeHeapRef32Page(this.cfg, rawAddr);
		var offset = VmMemory.decodeHeapRef32Offset(this.cfg, rawAddr);
		if (pageIdx < 0 || pageIdx >= this.pageMeta.length) {
			return Err(makeError(SLAB_INVALID_REF, "HeapRef page index out of range", heapRef, 0.0, this.mem.currentBytes(), this.cfg.effectiveMaxBytes));
		}
		var meta = this.pageMeta[pageIdx];
		return switch (meta.kind) {
			case PK_FREE, PK_LARGE_CONT:
				Err(makeError(SLAB_FREED_PAGE, "HeapRef targets non-head page", heapRef, 0.0, this.mem.currentBytes(), this.cfg.effectiveMaxBytes));
			case PK_LARGE_HEAD:
				if (offset != meta.largeBaseOffset) {
					return Err(makeError(SLAB_UNALIGNED_OFFSET, "large HeapRef offset mismatch", heapRef, 0.0, this.mem.currentBytes(), this.cfg.effectiveMaxBytes));
				}
				Ok({
					meta: meta,
					slotIdx: 0,
					baseOffset: offset,
					buf: null,
					payloadLen: Std.int(meta.largeByteLen) - HEADER_SIZE
				});
			case PK_SLAB:
				if (meta.slotSize <= 0 || (offset % meta.slotSize) != 0) {
					return Err(makeError(SLAB_UNALIGNED_OFFSET, "HeapRef offset unaligned", heapRef, 0.0, this.mem.currentBytes(), this.cfg.effectiveMaxBytes));
				}
				var slotIdx = Std.int(offset / meta.slotSize);
				if (slotIdx < 0 || slotIdx >= meta.slotCapacity || !this.mem.pageLive[pageIdx]) {
					return Err(makeError(SLAB_INVALID_REF, "HeapRef slot out of range", heapRef, 0.0, this.mem.currentBytes(), this.cfg.effectiveMaxBytes));
				}
				var pbuf = this.mem.pages[pageIdx];
				if (pbuf == null) {
					return Err(makeError(SLAB_FREED_PAGE, "Slab backing page buffer missing", heapRef, 0.0, this.mem.currentBytes(), this.cfg.effectiveMaxBytes));
				}
				Ok({
					meta: meta,
					slotIdx: slotIdx,
					baseOffset: offset,
					buf: pbuf,
					payloadLen: meta.slotSize - HEADER_SIZE
				});
		};
	}

	/**
	 * Iterative worklist decRef with rollback on validation failure (no host recursion,
	 * no partial free, zero per-call temporary array allocation on the non-reentrant path).
	 * First validates every reachable live node and decrements refCounts tentatively while
	 * recording rollback entries; on any error, all refCounts are restored in reverse order
	 * and no objects are freed. Then frees all nodes whose refCount reached 0.
	 * Nested reentrant calls (for example from onFreeBytes) use fresh local scratch arrays
	 * so they cannot corrupt the active outer worklist or free list.
	 */
	public function decRef(rootRef:Int):Result<Int, SlabError> {
		if (rootRef == NULL_HEAP_REF) {
			return Err(makeError(
				SLAB_INVALID_REF,
				"cannot decRef null HeapRef (0)",
				rootRef,
				0.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		var firstObj = switch (this.resolveLiveObject(rootRef)) {
			case Ok(o): o;
			case Err(e):
				return Err(e);
		};
		var firstRc = this.readObjI32LE(firstObj.meta, firstObj.baseOffset, firstObj.buf, 0);
		if (firstRc == RC_IMMORTAL) {
			return Ok(0);
		}
		if (firstRc != 1) {
			var nextRc = firstRc - 1;
			this.writeObjI32LE(firstObj.meta, firstObj.baseOffset, firstObj.buf, 0, nextRc);
			return Ok(0);
		}

		var useLocal = this.decRefActive;
		if (!useLocal) {
			this.decRefActive = true;
		}
		try {
			var wl = useLocal ? [] : this.worklist;
			var wlTop = 0;
			var freeList = useLocal ? [] : this.decFreeList;
			var freeTop = 0;
			var rRefs = useLocal ? [] : this.decRollbackRefs;
			var rRcs = useLocal ? [] : this.decRollbackRcs;
			var rbTop = 0;

			if (wlTop < wl.length) {
				wl[wlTop] = rootRef;
			} else {
				wl.push(rootRef);
			}
			wlTop = wlTop + 1;

			// Validate every reachable node and tentatively decrement refCounts without freeing.
			var isRoot = true;
			while (wlTop > 0) {
				wlTop = wlTop - 1;
				var curRef = wl[wlTop];
				var obj = if (isRoot) {
					isRoot = false;
					firstObj;
				} else {
					switch (this.resolveLiveObject(curRef)) {
						case Ok(o): o;
						case Err(e):
							this.rollbackDecRefCounts(rRefs, rRcs, rbTop);
							if (!useLocal) {
								this.decRefActive = false;
							}
							return Err(e);
					}
				};
				var rc = this.readObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0);
				if (rc == RC_IMMORTAL) {
					continue;
				}
				if (rc == 0) {
					this.rollbackDecRefCounts(rRefs, rRcs, rbTop);
					if (!useLocal) {
						this.decRefActive = false;
					}
					return Err(makeError(
						SLAB_DOUBLE_FREE,
						"Slab object refCount is 0 during decRef",
						curRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				if (rbTop < rRefs.length) {
					rRefs[rbTop] = curRef;
					rRcs[rbTop] = rc;
				} else {
					rRefs.push(curRef);
					rRcs.push(rc);
				}
				rbTop = rbTop + 1;

				if (rc != 1) {
					this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0, rc - 1);
					continue;
				}
				this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, 0, 0);

				var flags = this.readObjByte(obj.meta, obj.baseOffset, obj.buf, 5);
				if ((flags & FLAG_HAS_CHILD_REFS) != 0) {
					var childCount = this.readObjU16(obj.meta, obj.baseOffset, obj.buf, 6);
					if ((childCount * 1.0) * 4.0 > obj.payloadLen * 1.0) {
						this.rollbackDecRefCounts(rRefs, rRcs, rbTop);
						if (!useLocal) {
							this.decRefActive = false;
						}
						return Err(makeError(
							SLAB_OOB_ACCESS,
							"composite childCount exceeds object payloadLen",
							curRef,
							(childCount * 1.0) * 4.0,
							obj.payloadLen * 1.0,
							this.cfg.effectiveMaxBytes
						));
					}
					var c = 0;
					while (c < childCount) {
						var relOff = HEADER_SIZE + (c * 4);
						var childRef = this.readObjI32LE(obj.meta, obj.baseOffset, obj.buf, relOff);
						if (childRef != NULL_HEAP_REF) {
							if (wlTop < wl.length) {
								wl[wlTop] = childRef;
							} else {
								wl.push(childRef);
							}
							wlTop = wlTop + 1;
						}
						c = c + 1;
					}
				}
				if (freeTop < freeList.length) {
					freeList[freeTop] = curRef;
				} else {
					freeList.push(curRef);
				}
				freeTop = freeTop + 1;
			}

			// All reachable nodes are validated; now free nodes whose refCount reached 0.
			var freedCount = 0;
			var f = 0;
			while (f < freeTop) {
				var fRef = freeList[f];
				switch (this.resolveObjectAllowZeroRc(fRef)) {
					case Ok(fObj):
						this.freeResolvedImmediate(fRef, fObj.meta, fObj.slotIdx, fObj.baseOffset, fObj.buf);
						freedCount = freedCount + 1;
					case Err(e):
						if (!useLocal) {
							this.decRefActive = false;
						}
						return Err(e);
				}
				f = f + 1;
			}
			if (!useLocal) {
				this.decRefActive = false;
			}
			return Ok(freedCount);
		} catch (e:haxe.Exception) {
			if (!useLocal) {
				this.decRefActive = false;
			}
			throw e;
		}
	}

	/**
	 * Controlled tagged child-slot write enforcing the No-L3-in-L2 invariant:
	 * L3 Arena handles (`TAG_ARENA_HANDLE`) are strictly forbidden in L2 Slab slots.
	 */
	public function writeChildSlot(heapRef:Int, slotIdx:Int, tag:Int, lo:Int, hi:Int):Result<Bool, SlabError> {
		if (tag < VmMemory.TAG_UNIT || tag > VmMemory.TAG_OPTION_SOME) {
			return Err(makeError(
				SLAB_INVALID_REF,
				"invalid value tag for child slot write",
				heapRef,
				0.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		if (tag == VmMemory.TAG_ARENA_HANDLE) {
			return Err(makeError(
				SLAB_INVALID_REF,
				"L3 Arena handle cannot be stored in L2 Slab slot (No-L3-in-L2)",
				heapRef,
				0.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		if (tag != VmMemory.TAG_HEAP_REF && tag != VmMemory.TAG_UNIT) {
			return Err(makeError(
				SLAB_INVALID_REF,
				"child slot write only permits TAG_HEAP_REF or TAG_UNIT",
				heapRef,
				0.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				var flags = this.readObjByte(obj.meta, obj.baseOffset, obj.buf, 5);
				if ((flags & FLAG_HAS_CHILD_REFS) == 0) {
					return Err(makeError(
						SLAB_INVALID_REF,
						"writeChildSlot requires FLAG_HAS_CHILD_REFS on target object",
						heapRef,
						0.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				var childCount = this.readObjU16(obj.meta, obj.baseOffset, obj.buf, 6);
				if ((childCount * 1.0) * 4.0 > obj.payloadLen * 1.0) {
					return Err(makeError(
						SLAB_OOB_ACCESS,
						"composite childCount exceeds object payloadLen",
						heapRef,
						(childCount * 1.0) * 4.0,
						obj.payloadLen * 1.0,
						this.cfg.effectiveMaxBytes
					));
				}
				if (slotIdx < 0 || slotIdx >= childCount || obj.payloadLen < 4 || slotIdx > ((obj.payloadLen - 4) >> 2)) {
					return Err(makeError(
						SLAB_OOB_ACCESS,
						"child slot write out of bounds",
						heapRef,
						4.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				var newRef = tag == VmMemory.TAG_HEAP_REF ? lo : NULL_HEAP_REF;
				if (tag == VmMemory.TAG_HEAP_REF && newRef != NULL_HEAP_REF) {
					switch (this.incRef(newRef)) {
						case Err(e): return Err(e);
						case Ok(_):
					}
				}
				var slotOffset = HEADER_SIZE + (slotIdx * 4);
				var prevRef = this.readObjI32LE(obj.meta, obj.baseOffset, obj.buf, slotOffset);
				this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, slotOffset, newRef);
				if (prevRef != NULL_HEAP_REF) {
					switch (this.decRef(prevRef)) {
						case Err(e): return Err(e);
						case Ok(_):
					}
				}
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function readPayloadI32LE(heapRef:Int, payloadOffset:Int):Result<Int, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				if (payloadOffset < 0 || payloadOffset > obj.payloadLen || 4 > obj.payloadLen - payloadOffset) {
					return Err(makeError(
						SLAB_OOB_ACCESS,
						"payload i32 read out of bounds",
						heapRef,
						4.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				Ok(this.readObjI32LE(obj.meta, obj.baseOffset, obj.buf, HEADER_SIZE + payloadOffset));
			case Err(e): Err(e);
		};
	}

	public function writePayloadI32LE(heapRef:Int, payloadOffset:Int, val:Int):Result<Bool, SlabError> {
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				if (payloadOffset < 0 || payloadOffset > obj.payloadLen || 4 > obj.payloadLen - payloadOffset) {
					return Err(makeError(
						SLAB_OOB_ACCESS,
						"payload i32 write out of bounds",
						heapRef,
						4.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				this.writeObjI32LE(obj.meta, obj.baseOffset, obj.buf, HEADER_SIZE + payloadOffset, val);
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function writePayloadBytes(heapRef:Int, payloadOffset:Int, src:Bytes, srcOffset:Int, len:Int):Result<Bool, SlabError> {
		if (srcOffset < 0 || len < 0 || srcOffset > src.length || len > src.length - srcOffset) {
			return Err(makeError(
				SLAB_OOB_ACCESS,
				"source slice out of bounds",
				heapRef,
				len * 1.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				if (payloadOffset < 0 || payloadOffset > obj.payloadLen || len > obj.payloadLen - payloadOffset) {
					return Err(makeError(
						SLAB_OOB_ACCESS,
						"payload byte write out of bounds",
						heapRef,
						len * 1.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				if (len > 0) {
					var b = obj.buf;
					if (b != null) {
						var pbuf = this.mem.pages[obj.meta.pageIdx];
						if (pbuf != null) {
							pbuf.blit(obj.baseOffset + HEADER_SIZE + payloadOffset, src, srcOffset, len);
							this.mem.pages[obj.meta.pageIdx] = pbuf;
						}
					} else {
						this.writeSpanBytes(obj.meta, obj.baseOffset + HEADER_SIZE + payloadOffset, src, srcOffset, len);
					}
				}
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function readPayloadBytes(heapRef:Int, payloadOffset:Int, len:Int):Result<Bytes, SlabError> {
		if (len < 0) {
			return Err(makeError(
				SLAB_OOB_ACCESS,
				"negative read length",
				heapRef,
				len * 1.0,
				this.mem.currentBytes(),
				this.cfg.effectiveMaxBytes
			));
		}
		return switch (this.resolveLiveObject(heapRef)) {
			case Ok(obj):
				if (payloadOffset < 0 || payloadOffset > obj.payloadLen || len > obj.payloadLen - payloadOffset) {
					return Err(makeError(
						SLAB_OOB_ACCESS,
						"payload byte read out of bounds",
						heapRef,
						len * 1.0,
						this.mem.currentBytes(),
						this.cfg.effectiveMaxBytes
					));
				}
				var out = Bytes.alloc(len);
				if (len > 0) {
					var b = obj.buf;
					if (b != null) {
						out.blit(0, b, obj.baseOffset + HEADER_SIZE + payloadOffset, len);
					} else {
						this.readSpanBytes(obj.meta, obj.baseOffset + HEADER_SIZE + payloadOffset, len, out, 0);
					}
				}
				Ok(out);
			case Err(e): Err(e);
		};
	}

	function hasFreeSlot(meta:SlabPageMeta):Bool {
		return meta.freeHead != -1 || meta.localFreeHead != -1 || meta.bumpCursor < meta.slotCapacity;
	}

	function addPartialPage(classIdx:Int, pageIdx:Int):Void {
		if (classIdx < 0 || classIdx >= this.partialPages.length) {
			return;
		}
		var pm = this.pageMeta[pageIdx];
		if (pm.listPos != -1) {
			return;
		}
		var list = this.partialPages[classIdx];
		pm.listPos = list.length;
		this.pageMeta[pageIdx] = pm;
		list.push(pageIdx);
		this.partialPages[classIdx] = list;
	}

	function removePartialPage(classIdx:Int, pageIdx:Int):Void {
		if (classIdx < 0 || classIdx >= this.partialPages.length) {
			return;
		}
		var pm = this.pageMeta[pageIdx];
		var pos = pm.listPos;
		if (pos < 0) {
			return;
		}
		var list = this.partialPages[classIdx];
		var lastIdx = list.length - 1;
		if (pos != lastIdx) {
			var lastPageIdx = list[lastIdx];
			list[pos] = lastPageIdx;
			var lastMeta = this.pageMeta[lastPageIdx];
			lastMeta.listPos = pos;
			this.pageMeta[lastPageIdx] = lastMeta;
		}
		list.pop();
		this.partialPages[classIdx] = list;
		pm.listPos = -1;
		this.pageMeta[pageIdx] = pm;
	}

	/**
	 * Hysteresis shrink tick aligned with vm-memory.md §4.2.
	 * Triggers ONLY when:
	 * 1. emptySlabPages / totalManagedPages >= shrinkHighWatermark
	 *    for shrinkIdleTicks consecutive ticks (otherwise resets counters to 0).
	 * 2. Releases eligible empty Slab pages (LIFO) while
	 *    totalManagedPages > minRetainedPages AND
	 *    (remainingEmptySlabPages / remainingManagedPages) > shrinkLowWatermark.
	 * Returns number of pages released in this tick.
	 */
	public function tickShrink():Int {
		var high = this.cfg.config.shrinkHighWatermark;
		var low = this.cfg.config.shrinkLowWatermark;
		var idleLimit = this.cfg.config.shrinkIdleTicks;
		var minRetained = this.cfg.config.minRetainedPages;

		var managed = this.liveSlabPages + this.liveLargePages;
		if (managed == 0) {
			this.consecutiveShrinkTicks = 0;
			return 0;
		}
		var emptyCount = this.emptySlabPages;
		var emptyRatio = (emptyCount * 1.0) / (managed * 1.0);

		if (emptyRatio < high) {
			this.consecutiveShrinkTicks = 0;
			var r = 0;
			while (r < this.pageMeta.length) {
				var pm = this.pageMeta[r];
				if (pm.idleTicks != 0) {
					pm.idleTicks = 0;
					this.pageMeta[r] = pm;
				}
				r = r + 1;
			}
			return 0;
		}

		this.consecutiveShrinkTicks = this.consecutiveShrinkTicks + 1;
		var canRelease = this.consecutiveShrinkTicks >= idleLimit;
		var released = 0;
		var i = this.pageMeta.length - 1;
		while (i >= 0) {
			var m = this.pageMeta[i];
			switch (m.kind) {
				case PK_SLAB:
					if (m.usedCount == 0) {
						m.idleTicks = m.idleTicks + 1;
						if (canRelease && m.idleTicks >= idleLimit && managed > minRetained && ((emptyCount * 1.0) / (managed * 1.0)) > low) {
							this.removePartialPage(m.sizeClassIdx, m.pageIdx);
							m.kind = PK_FREE;
							m.sizeClassIdx = -1;
							m.slotSize = 0;
							m.slotCapacity = 0;
							m.bumpCursor = 0;
							m.freeHead = -1;
							m.localFreeHead = -1;
							m.bitmap = [];
							m.idleTicks = 0;
							m.listPos = -1;
							this.pageMeta[i] = m;
							this.mem.freePage(m.pageIdx);
							this.liveSlabPages = this.liveSlabPages - 1;
							this.emptySlabPages = this.emptySlabPages - 1;
							managed = managed - 1;
							emptyCount = emptyCount - 1;
							this.shrinkReleasedPages = this.shrinkReleasedPages + 1;
							released = released + 1;
						} else {
							this.pageMeta[i] = m;
						}
					} else if (m.idleTicks != 0) {
						m.idleTicks = 0;
						this.pageMeta[i] = m;
					}
				case PK_FREE:
				case PK_LARGE_HEAD:
				case PK_LARGE_CONT:
			};
			i = i - 1;
		}
		if (managed == 0 || ((emptyCount * 1.0) / (managed * 1.0)) < high) {
			this.consecutiveShrinkTicks = 0;
		}
		return released;
	}
}

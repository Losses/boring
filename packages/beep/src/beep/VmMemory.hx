package beep;

import haxe.io.Bytes;
import haxe.io.FPHelper;
import std.Result;

enum VmMemoryErrorCode {
	VM_MEM_INVALID_CONFIG;
	VM_MEM_OUT_OF_MEMORY;
	VM_MEM_INVALID_PAGE;
	VM_MEM_OOB_ACCESS;
	VM_MEM_REF_OUT_OF_RANGE;
	VM_MEM_STACK_OVERFLOW;
	VM_MEM_STACK_UNDERFLOW;
	VM_MEM_INVALID_SLOT;
	VM_MEM_TYPE_MISMATCH;
}

enum VmMemoryRegion {
	REGION_CONFIG;
	REGION_L1_STACK;
	REGION_L2_HEAP;
	REGION_L3_ARENA;
}

typedef VmMemoryLimitError = {
	code:VmMemoryErrorCode,
	message:String,
	requestedBytes:Float,
	currentBytes:Float,
	limitBytes:Float,
	pageSize:Int,
	region:VmMemoryRegion
}

typedef VmMemoryConfig = {
	pageSize:Int,
	initialPages:Int,
	maxPages:Int,
	maxIslandPages:Int,
	maxMemoryBytesLo:Int,
	maxMemoryBytesHi:Int,
	maxCallDepth:Int,
	maxCompiledBytes:Int,
	maxStackDepth:Int,
	shrinkHighWatermark:Float,
	shrinkLowWatermark:Float,
	shrinkIdleTicks:Int,
	minRetainedPages:Int
}

typedef ValidatedVmMemoryConfig = {
	config:VmMemoryConfig,
	pageShift:Int,
	pageMask:Int,
	effectiveMaxPages:Int,
	effectiveMaxBytes:Float,
	isExtended64:Bool,
	maxCompactPageId:Int
}

typedef HeapRef64 = {
	pageId:Int,
	offset:Int
}

typedef I64Pair = {
	lo:Int,
	hi:Int
}

/**
 * Pure Boring paged linear memory configuration, dual-width HeapRef encoding,
 * 64 KiB (configurable 16 KiB .. 1 MiB) paged linear memory carrier, and
 * unboxed L1 parallel-array frame/operand slots for BeepVM.
 * Zero std.StringBuf, zero Int/String switch, zero default:, zero loop closures,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class VmMemory {
	public static inline var MIN_PAGE_SIZE:Int = 16384;
	public static inline var DEFAULT_PAGE_SIZE:Int = 65536;
	public static inline var MAX_PAGE_SIZE:Int = 1048576;

	public static inline var DEFAULT_INITIAL_PAGES:Int = 4;
	public static inline var DEFAULT_MAX_PAGES:Int = 1024;
	public static inline var DEFAULT_MAX_ISLAND_PAGES:Int = 256;
	public static inline var DEFAULT_MAX_MEMORY_BYTES_LO:Int = 67108864;
	public static inline var DEFAULT_MAX_MEMORY_BYTES_HI:Int = 0;
	public static inline var DEFAULT_MAX_CALL_DEPTH:Int = 1024;
	public static inline var DEFAULT_MAX_COMPILED_BYTES:Int = 16777216;
	public static inline var DEFAULT_MAX_STACK_DEPTH:Int = 4096;

	public static inline var DEFAULT_SHRINK_HIGH_WATERMARK:Float = 0.70;
	public static inline var DEFAULT_SHRINK_LOW_WATERMARK:Float = 0.25;
	public static inline var DEFAULT_SHRINK_IDLE_TICKS:Int = 8;
	public static inline var DEFAULT_MIN_RETAINED_PAGES:Int = 2;

	public static inline var MAX_FRAME_BYTES:Int = 262144;
	public static inline var LOCAL_SLOT_BYTES:Int = 24;
	public static inline var DEFAULT_MAX_QUEUE_BYTES:Int = 4194304;

	public static inline var TWO_POW_32:Float = 4294967296.0;

	public static inline var TAG_UNIT:Int = 0;
	public static inline var TAG_BOOL:Int = 1;
	public static inline var TAG_I32:Int = 2;
	public static inline var TAG_I64:Int = 3;
	public static inline var TAG_U64:Int = 4;
	public static inline var TAG_F32:Int = 5;
	public static inline var TAG_F64:Int = 6;
	public static inline var TAG_HEAP_REF:Int = 7;
	public static inline var TAG_ARENA_HANDLE:Int = 8;
	public static inline var TAG_SLICE_VIEW:Int = 9;
	public static inline var TAG_EXTERNAL_BUF:Int = 10;
	public static inline var TAG_OPTION_NONE:Int = 11;
	public static inline var TAG_OPTION_SOME:Int = 12;

	/**
	 * Checks whether a value tag fits inline in a TAG_OPTION_SOME slot.
	 * Only tags whose hi word is unused are safe because TAG_OPTION_SOME
	 * stores payloadTag in hi.
	 */
	public static inline function isInlineOptionPayloadTag(tag:Int):Bool {
		return tag == TAG_UNIT
			|| tag == TAG_BOOL
			|| tag == TAG_I32
			|| tag == TAG_F32;
	}

	public static function errorCodeName(code:VmMemoryErrorCode):String {
		return switch (code) {
			case VM_MEM_INVALID_CONFIG: "VM_MEM_INVALID_CONFIG";
			case VM_MEM_OUT_OF_MEMORY: "VM_MEM_OUT_OF_MEMORY";
			case VM_MEM_INVALID_PAGE: "VM_MEM_INVALID_PAGE";
			case VM_MEM_OOB_ACCESS: "VM_MEM_OOB_ACCESS";
			case VM_MEM_REF_OUT_OF_RANGE: "VM_MEM_REF_OUT_OF_RANGE";
			case VM_MEM_STACK_OVERFLOW: "VM_MEM_STACK_OVERFLOW";
			case VM_MEM_STACK_UNDERFLOW: "VM_MEM_STACK_UNDERFLOW";
			case VM_MEM_INVALID_SLOT: "VM_MEM_INVALID_SLOT";
			case VM_MEM_TYPE_MISMATCH: "VM_MEM_TYPE_MISMATCH";
		};
	}

	public static function makeError(
		code:VmMemoryErrorCode,
		message:String,
		requestedBytes:Float,
		currentBytes:Float,
		limitBytes:Float,
		pageSize:Int,
		region:VmMemoryRegion
	):VmMemoryLimitError {
		return {
			code: code,
			message: message,
			requestedBytes: requestedBytes,
			currentBytes: currentBytes,
			limitBytes: limitBytes,
			pageSize: pageSize,
			region: region
		};
	}

	public static function defaultConfig():VmMemoryConfig {
		return {
			pageSize: DEFAULT_PAGE_SIZE,
			initialPages: DEFAULT_INITIAL_PAGES,
			maxPages: DEFAULT_MAX_PAGES,
			maxIslandPages: DEFAULT_MAX_ISLAND_PAGES,
			maxMemoryBytesLo: DEFAULT_MAX_MEMORY_BYTES_LO,
			maxMemoryBytesHi: DEFAULT_MAX_MEMORY_BYTES_HI,
			maxCallDepth: DEFAULT_MAX_CALL_DEPTH,
			maxCompiledBytes: DEFAULT_MAX_COMPILED_BYTES,
			maxStackDepth: DEFAULT_MAX_STACK_DEPTH,
			shrinkHighWatermark: DEFAULT_SHRINK_HIGH_WATERMARK,
			shrinkLowWatermark: DEFAULT_SHRINK_LOW_WATERMARK,
			shrinkIdleTicks: DEFAULT_SHRINK_IDLE_TICKS,
			minRetainedPages: DEFAULT_MIN_RETAINED_PAGES
		};
	}

	public static function u32ToFloat(v:Int):Float {
		var hiHalf:Float = ((v >>> 16) & 0xFFFF) * 65536.0;
		var loHalf:Float = v & 0xFFFF;
		return hiHalf + loHalf;
	}

	public static function pairToFloat(lo:Int, hi:Int):Float {
		return u32ToFloat(hi) * TWO_POW_32 + u32ToFloat(lo);
	}

	static function isPowerOfTwo(n:Int):Bool {
		if (n <= 0) return false;
		return (n & (n - 1)) == 0;
	}

	static function computeLog2(n:Int):Int {
		var shift = 0;
		var cur = n;
		while (cur > 1) {
			cur = cur >>> 1;
			shift = shift + 1;
		}
		return shift;
	}

	public static function validateConfig(cfg:VmMemoryConfig):Result<ValidatedVmMemoryConfig, VmMemoryLimitError> {
		if (cfg.pageSize < MIN_PAGE_SIZE || cfg.pageSize > MAX_PAGE_SIZE || !isPowerOfTwo(cfg.pageSize)) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"pageSize must be a power of 2 in [16384, 1048576]",
				cfg.pageSize * 1.0,
				0.0,
				MAX_PAGE_SIZE * 1.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.initialPages < 1) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"initialPages must be >= 1",
				0.0,
				0.0,
				0.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.maxPages < cfg.initialPages) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"maxPages must be >= initialPages",
				0.0,
				0.0,
				0.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.maxIslandPages < 1 || cfg.maxIslandPages > cfg.maxPages) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"maxIslandPages must be in [1, maxPages]",
				0.0,
				0.0,
				0.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.maxMemoryBytesHi < 0) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"maxMemoryBytesHi must be >= 0",
				0.0,
				0.0,
				0.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		var maxBytesF:Float = pairToFloat(cfg.maxMemoryBytesLo, cfg.maxMemoryBytesHi);
		var minBytesF:Float = (cfg.pageSize * 1.0) * (cfg.initialPages * 1.0);
		if (maxBytesF < minBytesF) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"maxMemoryBytes must be >= pageSize * initialPages",
				minBytesF,
				0.0,
				maxBytesF,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.maxCallDepth < 16) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"maxCallDepth must be >= 16",
				0.0,
				0.0,
				0.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.maxCompiledBytes < 65536) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"maxCompiledBytes must be >= 65536",
				cfg.maxCompiledBytes * 1.0,
				0.0,
				65536.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.maxStackDepth < 16) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"maxStackDepth must be >= 16",
				0.0,
				0.0,
				0.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (
			!(cfg.shrinkLowWatermark >= 0.0 &&
				cfg.shrinkHighWatermark <= 1.0 &&
				cfg.shrinkLowWatermark < cfg.shrinkHighWatermark)
		) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"shrink watermarks must satisfy 0.0 <= low < high <= 1.0",
				0.0,
				0.0,
				1.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.shrinkIdleTicks < 1) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"shrinkIdleTicks must be >= 1",
				0.0,
				0.0,
				0.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}
		if (cfg.minRetainedPages < 0 || cfg.minRetainedPages > cfg.initialPages) {
			return Err(makeError(
				VM_MEM_INVALID_CONFIG,
				"minRetainedPages must be in [0, initialPages]",
				0.0,
				0.0,
				0.0,
				cfg.pageSize,
				REGION_CONFIG
			));
		}

		var pageShift = computeLog2(cfg.pageSize);
		var pageMask = cfg.pageSize - 1;
		var isExtended64 = maxBytesF > TWO_POW_32;
		var pageIdBits = 32 - pageShift;
		var maxCompactPageId = (1 << pageIdBits) - 1;

		var pagesCeilingF:Float = (cfg.maxPages * 1.0) * (cfg.pageSize * 1.0);
		var effectiveMaxBytes:Float = maxBytesF < pagesCeilingF ? maxBytesF : pagesCeilingF;
		var effectiveMaxPages:Int = Std.int(Math.floor(effectiveMaxBytes / (cfg.pageSize * 1.0)));
		if (effectiveMaxPages > cfg.maxPages) {
			effectiveMaxPages = cfg.maxPages;
		}

		return Ok({
			config: cfg,
			pageShift: pageShift,
			pageMask: pageMask,
			effectiveMaxPages: effectiveMaxPages,
			effectiveMaxBytes: effectiveMaxBytes,
			isExtended64: isExtended64,
			maxCompactPageId: maxCompactPageId
		});
	}

	public static function encodeHeapRef32(
		cfg:ValidatedVmMemoryConfig,
		pageId:Int,
		offset:Int
	):Result<Int, VmMemoryLimitError> {
		if (cfg.isExtended64) {
			return Err(makeError(
				VM_MEM_REF_OUT_OF_RANGE,
				"compact 32-bit HeapRef cannot be used in extended 64-bit mode",
				0.0,
				0.0,
				TWO_POW_32,
				cfg.config.pageSize,
				REGION_L2_HEAP
			));
		}
		if (pageId < 0 || pageId > cfg.maxCompactPageId) {
			return Err(makeError(
				VM_MEM_REF_OUT_OF_RANGE,
				"pageId out of range for compact 32-bit HeapRef",
				pageId * 1.0,
				0.0,
				cfg.maxCompactPageId * 1.0,
				cfg.config.pageSize,
				REGION_L2_HEAP
			));
		}
		if (offset < 0 || offset >= cfg.config.pageSize) {
			return Err(makeError(
				VM_MEM_REF_OUT_OF_RANGE,
				"offset out of range for pageSize",
				offset * 1.0,
				0.0,
				cfg.config.pageSize * 1.0,
				cfg.config.pageSize,
				REGION_L2_HEAP
			));
		}
		return Ok((pageId << cfg.pageShift) | offset);
	}

	public static function decodeHeapRef32Page(cfg:ValidatedVmMemoryConfig, addr:Int):Int {
		return addr >>> cfg.pageShift;
	}

	public static function decodeHeapRef32Offset(cfg:ValidatedVmMemoryConfig, addr:Int):Int {
		return addr & cfg.pageMask;
	}

	public static function encodeHeapRef64(
		cfg:ValidatedVmMemoryConfig,
		pageId:Int,
		offset:Int
	):Result<HeapRef64, VmMemoryLimitError> {
		if (pageId < 0) {
			return Err(makeError(
				VM_MEM_REF_OUT_OF_RANGE,
				"extended HeapRef64 pageId must be >= 0",
				pageId * 1.0,
				0.0,
				cfg.effectiveMaxPages * 1.0,
				cfg.config.pageSize,
				REGION_L2_HEAP
			));
		}
		if (offset < 0 || offset >= cfg.config.pageSize) {
			return Err(makeError(
				VM_MEM_REF_OUT_OF_RANGE,
				"extended HeapRef64 offset out of range for pageSize",
				offset * 1.0,
				0.0,
				cfg.config.pageSize * 1.0,
				cfg.config.pageSize,
				REGION_L2_HEAP
			));
		}
		return Ok({
			pageId: pageId,
			offset: offset
		});
	}
}

/**
 * Configurable paged linear memory backed by Boring Bytes pages (default 64 KiB).
 * Supports page allocation, free-page reuse, hard quota enforcement, and
 * bounds-checked little-endian scalar/byte access within a single page.
 */
class VmPagedMemory {
	public var cfg:ValidatedVmMemoryConfig;
	public var pages:Array<Null<Bytes>>;
	public var pageLive:Array<Bool>;
	public var freePages:Array<Int>;
	public var allocatedPageCount:Int;
	public var livePageCount:Int;

	public function new(cfg:ValidatedVmMemoryConfig) {
		this.cfg = cfg;
		this.pages = [];
		this.pageLive = [];
		this.freePages = [];
		this.allocatedPageCount = 0;
		this.livePageCount = 0;
	}

	public function currentBytes():Float {
		return (this.livePageCount * 1.0) * (this.cfg.config.pageSize * 1.0);
	}

	public function allocPage():Result<Int, VmMemoryLimitError> {
		var pageSize = this.cfg.config.pageSize;
		if (this.freePages.length > 0) {
			var recycled = this.freePages.pop();
			if (recycled == null) {
				return Err(VmMemory.makeError(
					VM_MEM_INVALID_PAGE,
					"free page stack unexpectedly empty",
					pageSize * 1.0,
					this.currentBytes(),
					this.cfg.effectiveMaxBytes,
					pageSize,
					REGION_L2_HEAP
				));
			}
			var existing = this.pages[recycled];
			if (existing == null) {
				this.pages[recycled] = Bytes.alloc(pageSize);
			}
			this.pageLive[recycled] = true;
			this.livePageCount = this.livePageCount + 1;
			return Ok(recycled);
		}
		if (this.allocatedPageCount >= this.cfg.effectiveMaxPages) {
			return Err(VmMemory.makeError(
				VM_MEM_OUT_OF_MEMORY,
				"page allocation exceeds vmMemoryLimit",
				pageSize * 1.0,
				this.currentBytes(),
				this.cfg.effectiveMaxBytes,
				pageSize,
				REGION_L2_HEAP
			));
		}
		var id = this.allocatedPageCount;
		this.pages.push(Bytes.alloc(pageSize));
		this.pageLive.push(true);
		this.allocatedPageCount = this.allocatedPageCount + 1;
		this.livePageCount = this.livePageCount + 1;
		return Ok(id);
	}

	public function freePage(pageId:Int):Result<Bool, VmMemoryLimitError> {
		var pageSize = this.cfg.config.pageSize;
		if (pageId < 0 || pageId >= this.allocatedPageCount || !this.pageLive[pageId]) {
			return Err(VmMemory.makeError(
				VM_MEM_INVALID_PAGE,
				"cannot free invalid or already-freed page",
				0.0,
				this.currentBytes(),
				this.cfg.effectiveMaxBytes,
				pageSize,
				REGION_L2_HEAP
			));
		}
		this.pages[pageId] = null;
		this.pageLive[pageId] = false;
		this.livePageCount = this.livePageCount - 1;
		this.freePages.push(pageId);
		return Ok(true);
	}

	function resolveLivePage(pageId:Int, offset:Int, width:Int):Result<Bytes, VmMemoryLimitError> {
		var pageSize = this.cfg.config.pageSize;
		if (pageId < 0 || pageId >= this.allocatedPageCount || !this.pageLive[pageId]) {
			return Err(VmMemory.makeError(
				VM_MEM_INVALID_PAGE,
				"access to invalid or freed page",
				width * 1.0,
				this.currentBytes(),
				this.cfg.effectiveMaxBytes,
				pageSize,
				REGION_L2_HEAP
			));
		}
		var b = this.pages[pageId];
		if (b == null) {
			return Err(VmMemory.makeError(
				VM_MEM_INVALID_PAGE,
				"backing page storage is missing",
				width * 1.0,
				this.currentBytes(),
				this.cfg.effectiveMaxBytes,
				pageSize,
				REGION_L2_HEAP
			));
		}
		if (offset < 0 || width < 0 || offset > pageSize || width > pageSize - offset) {
			return Err(VmMemory.makeError(
				VM_MEM_OOB_ACCESS,
				"page access crosses page boundary or is out of bounds",
				width * 1.0,
				this.currentBytes(),
				this.cfg.effectiveMaxBytes,
				pageSize,
				REGION_L2_HEAP
			));
		}
		return Ok(b);
	}

	public function readU8(pageId:Int, offset:Int):Result<Int, VmMemoryLimitError> {
		return switch (this.resolveLivePage(pageId, offset, 1)) {
			case Ok(b): Ok(b.get(offset));
			case Err(e): Err(e);
		};
	}

	public function writeU8(pageId:Int, offset:Int, val:Int):Result<Bool, VmMemoryLimitError> {
		return switch (this.resolveLivePage(pageId, offset, 1)) {
			case Ok(b):
				b.set(offset, val & 0xFF);
				this.pages[pageId] = b;
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function readI32LE(pageId:Int, offset:Int):Result<Int, VmMemoryLimitError> {
		return switch (this.resolveLivePage(pageId, offset, 4)) {
			case Ok(b):
				var v = b.get(offset) | (b.get(offset + 1) << 8) | (b.get(offset + 2) << 16) | (b.get(offset + 3) << 24);
				Ok(v);
			case Err(e): Err(e);
		};
	}

	public function writeI32LE(pageId:Int, offset:Int, val:Int):Result<Bool, VmMemoryLimitError> {
		return switch (this.resolveLivePage(pageId, offset, 4)) {
			case Ok(b):
				b.set(offset, val & 0xFF);
				b.set(offset + 1, (val >>> 8) & 0xFF);
				b.set(offset + 2, (val >>> 16) & 0xFF);
				b.set(offset + 3, (val >>> 24) & 0xFF);
				this.pages[pageId] = b;
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function readU32LE(pageId:Int, offset:Int):Result<Float, VmMemoryLimitError> {
		return switch (this.readI32LE(pageId, offset)) {
			case Ok(raw): Ok(VmMemory.u32ToFloat(raw));
			case Err(e): Err(e);
		};
	}

	public function readI64LE(pageId:Int, offset:Int):Result<I64Pair, VmMemoryLimitError> {
		return switch (this.resolveLivePage(pageId, offset, 8)) {
			case Ok(b):
				var lo = b.get(offset) | (b.get(offset + 1) << 8) | (b.get(offset + 2) << 16) | (b.get(offset + 3) << 24);
				var hi = b.get(offset + 4) | (b.get(offset + 5) << 8) | (b.get(offset + 6) << 16) | (b.get(offset + 7) << 24);
				Ok({ lo: lo, hi: hi });
			case Err(e): Err(e);
		};
	}

	public function writeI64LE(pageId:Int, offset:Int, lo:Int, hi:Int):Result<Bool, VmMemoryLimitError> {
		return switch (this.resolveLivePage(pageId, offset, 8)) {
			case Ok(b):
				b.set(offset, lo & 0xFF);
				b.set(offset + 1, (lo >>> 8) & 0xFF);
				b.set(offset + 2, (lo >>> 16) & 0xFF);
				b.set(offset + 3, (lo >>> 24) & 0xFF);
				b.set(offset + 4, hi & 0xFF);
				b.set(offset + 5, (hi >>> 8) & 0xFF);
				b.set(offset + 6, (hi >>> 16) & 0xFF);
				b.set(offset + 7, (hi >>> 24) & 0xFF);
				this.pages[pageId] = b;
				Ok(true);
			case Err(e): Err(e);
		};
	}

	public function readF32LE(pageId:Int, offset:Int):Result<Float, VmMemoryLimitError> {
		return switch (this.readI32LE(pageId, offset)) {
			case Ok(bits): Ok(FPHelper.i32ToFloat(bits));
			case Err(e): Err(e);
		};
	}

	public function writeF32LE(pageId:Int, offset:Int, val:Float):Result<Bool, VmMemoryLimitError> {
		var bits = FPHelper.floatToI32(val);
		return this.writeI32LE(pageId, offset, bits);
	}

	public function readF64LE(pageId:Int, offset:Int):Result<Float, VmMemoryLimitError> {
		return switch (this.readI64LE(pageId, offset)) {
			case Ok(pair): Ok(FPHelper.i64ToDouble(pair.lo, pair.hi));
			case Err(e): Err(e);
		};
	}

	public function writeF64LE(pageId:Int, offset:Int, val:Float):Result<Bool, VmMemoryLimitError> {
		var pair = FPHelper.doubleToI64(val);
		return this.writeI64LE(pageId, offset, pair.low, pair.high);
	}

	public function readBytes(pageId:Int, offset:Int, len:Int):Result<Bytes, VmMemoryLimitError> {
		return switch (this.resolveLivePage(pageId, offset, len)) {
			case Ok(b):
				var out = Bytes.alloc(len);
				if (len > 0) {
					out.blit(0, b, offset, len);
				}
				Ok(out);
			case Err(e): Err(e);
		};
	}

	public function writeBytes(
		pageId:Int,
		offset:Int,
		src:Bytes,
		srcOffset:Int,
		len:Int
	):Result<Bool, VmMemoryLimitError> {
		if (srcOffset < 0 || len < 0 || srcOffset > src.length || len > src.length - srcOffset) {
			return Err(VmMemory.makeError(
				VM_MEM_OOB_ACCESS,
				"source byte slice out of bounds",
				len * 1.0,
				this.currentBytes(),
				this.cfg.effectiveMaxBytes,
				this.cfg.config.pageSize,
				REGION_L2_HEAP
			));
		}
		return switch (this.resolveLivePage(pageId, offset, len)) {
			case Ok(b):
				if (len > 0) {
					b.blit(offset, src, srcOffset, len);
					this.pages[pageId] = b;
				}
				Ok(true);
			case Err(e): Err(e);
		};
	}
}

/**
 * Unboxed L1 parallel-array frame/operand slot storage.
 * Zero heap-boxed VmValue enum objects on the hot path.
 */
class VmL1Slots {
	public var tags:Array<Int>;
	public var lo:Array<Int>;
	public var hi:Array<Int>;
	public var f64:Array<Float>;
	public var top:Int;
	public var maxDepth:Int;
	public var pageSize:Int;

	public function new(maxDepth:Int, pageSize:Int) {
		this.tags = [];
		this.lo = [];
		this.hi = [];
		this.f64 = [];
		this.top = 0;
		this.maxDepth = maxDepth;
		this.pageSize = pageSize;
	}

	public inline function pushRawFast(tag:Int, loVal:Int, hiVal:Int, f64Val:Float):Bool {
		if (this.top >= this.maxDepth) {
			return false;
		}
		var idx = this.top;
		if (idx < this.tags.length) {
			this.tags[idx] = tag;
			this.lo[idx] = loVal;
			this.hi[idx] = hiVal;
			this.f64[idx] = f64Val;
		} else {
			this.tags.push(tag);
			this.lo.push(loVal);
			this.hi.push(hiVal);
			this.f64.push(f64Val);
		}
		this.top = idx + 1;
		return true;
	}

	public function pushUnitFast():Bool {
		return this.pushRawFast(VmMemory.TAG_UNIT, 0, 0, 0.0);
	}

	public function pushBoolFast(v:Bool):Bool {
		return this.pushRawFast(VmMemory.TAG_BOOL, v ? 1 : 0, 0, 0.0);
	}

	public function pushI32Fast(v:Int):Bool {
		return this.pushRawFast(VmMemory.TAG_I32, v, 0, 0.0);
	}

	public function pushI64Fast(loVal:Int, hiVal:Int):Bool {
		return this.pushRawFast(VmMemory.TAG_I64, loVal, hiVal, 0.0);
	}

	public function pushU64Fast(loVal:Int, hiVal:Int):Bool {
		return this.pushRawFast(VmMemory.TAG_U64, loVal, hiVal, 0.0);
	}

	public function pushF32Fast(v:Float):Bool {
		var bits = FPHelper.floatToI32(v);
		return this.pushRawFast(VmMemory.TAG_F32, bits, 0, 0.0);
	}

	public function pushF64Fast(v:Float):Bool {
		return this.pushRawFast(VmMemory.TAG_F64, 0, 0, v);
	}

	public function pushHeapRefFast(ref32:Int):Bool {
		return this.pushRawFast(VmMemory.TAG_HEAP_REF, ref32, 0, 0.0);
	}

	public function pushArenaHandleFast(index:Int, gen:Int):Bool {
		return this.pushRawFast(VmMemory.TAG_ARENA_HANDLE, index, gen, 0.0);
	}

	public function pushSliceViewFast(sliceIdx:Int, sliceKind:Int):Bool {
		return this.pushRawFast(VmMemory.TAG_SLICE_VIEW, sliceIdx, sliceKind, 0.0);
	}

	public function pushExternalBufFast(index:Int, gen:Int):Bool {
		return this.pushRawFast(VmMemory.TAG_EXTERNAL_BUF, index, gen, 0.0);
	}

	public function pushOptionNoneFast():Bool {
		return this.pushRawFast(VmMemory.TAG_OPTION_NONE, 0, 0, 0.0);
	}

	public function pushOptionSomeFast(payloadTag:Int, payloadLo:Int, payloadF64:Float):Bool {
		// TAG_OPTION_SOME stores payloadTag in hi, so non-inline tags that carry
		// payload data in hi (I64, U64, handles, nested options) would be truncated.
		if (!VmMemory.isInlineOptionPayloadTag(payloadTag)) {
			return false;
		}
		return this.pushRawFast(VmMemory.TAG_OPTION_SOME, payloadLo, payloadTag, payloadF64);
	}

	public function pushRaw(tag:Int, loVal:Int, hiVal:Int, f64Val:Float):Result<Bool, VmMemoryLimitError> {
		if (this.top >= this.maxDepth) {
			return Err(VmMemory.makeError(
				VM_MEM_STACK_OVERFLOW,
				"L1 operand stack exceeded maxStackDepth",
				(this.top + 1) * 1.0,
				this.top * 1.0,
				this.maxDepth * 1.0,
				this.pageSize,
				REGION_L1_STACK
			));
		}
		var idx = this.top;
		if (idx < this.tags.length) {
			this.tags[idx] = tag;
			this.lo[idx] = loVal;
			this.hi[idx] = hiVal;
			this.f64[idx] = f64Val;
		} else {
			this.tags.push(tag);
			this.lo.push(loVal);
			this.hi.push(hiVal);
			this.f64.push(f64Val);
		}
		this.top = idx + 1;
		return Ok(true);
	}

	public function pushUnit():Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_UNIT, 0, 0, 0.0);
	}

	public function pushBool(v:Bool):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_BOOL, v ? 1 : 0, 0, 0.0);
	}

	public function pushI32(v:Int):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_I32, v, 0, 0.0);
	}

	public function pushI64(loVal:Int, hiVal:Int):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_I64, loVal, hiVal, 0.0);
	}

	public function pushU64(loVal:Int, hiVal:Int):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_U64, loVal, hiVal, 0.0);
	}

	public function pushF32(v:Float):Result<Bool, VmMemoryLimitError> {
		var bits = FPHelper.floatToI32(v);
		return this.pushRaw(VmMemory.TAG_F32, bits, 0, 0.0);
	}

	public function pushF64(v:Float):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_F64, 0, 0, v);
	}

	public function pushHeapRef(ref32:Int):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_HEAP_REF, ref32, 0, 0.0);
	}

	public function pushArenaHandle(index:Int, gen:Int):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_ARENA_HANDLE, index, gen, 0.0);
	}

	public function pushSliceView(sliceIdx:Int, sliceKind:Int):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_SLICE_VIEW, sliceIdx, sliceKind, 0.0);
	}

	public function pushExternalBuf(index:Int, gen:Int):Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_EXTERNAL_BUF, index, gen, 0.0);
	}

	public function pushOptionNone():Result<Bool, VmMemoryLimitError> {
		return this.pushRaw(VmMemory.TAG_OPTION_NONE, 0, 0, 0.0);
	}

	public function pushOptionSome(payloadTag:Int, payloadLo:Int, payloadF64:Float):Result<Bool, VmMemoryLimitError> {
		if (!VmMemory.isInlineOptionPayloadTag(payloadTag)) {
			return Err(VmMemory.makeError(
				VM_MEM_TYPE_MISMATCH,
				"non-inline payload tag cannot be stored in TAG_OPTION_SOME slot",
				payloadTag * 1.0,
				0.0,
				0.0,
				this.pageSize,
				REGION_L1_STACK
			));
		}
		return this.pushRaw(VmMemory.TAG_OPTION_SOME, payloadLo, payloadTag, payloadF64);
	}

	public function pop():Result<Int, VmMemoryLimitError> {
		if (this.top <= 0) {
			return Err(VmMemory.makeError(
				VM_MEM_STACK_UNDERFLOW,
				"cannot pop from empty L1 operand stack",
				0.0,
				0.0,
				this.maxDepth * 1.0,
				this.pageSize,
				REGION_L1_STACK
			));
		}
		var idx = this.top - 1;
		var tag = this.tags[idx];
		this.tags[idx] = VmMemory.TAG_UNIT;
		this.lo[idx] = 0;
		this.hi[idx] = 0;
		this.f64[idx] = 0.0;
		this.top = idx;
		return Ok(tag);
	}

	function checkSlot(idx:Int):Result<Bool, VmMemoryLimitError> {
		if (idx < 0 || idx >= this.top) {
			return Err(VmMemory.makeError(
				VM_MEM_INVALID_SLOT,
				"L1 slot index out of bounds",
				idx * 1.0,
				this.top * 1.0,
				this.maxDepth * 1.0,
				this.pageSize,
				REGION_L1_STACK
			));
		}
		return Ok(true);
	}

	public function getTag(idx:Int):Result<Int, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Ok(_): Ok(this.tags[idx]);
			case Err(e): Err(e);
		};
	}

	public function getBool(idx:Int):Result<Bool, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_BOOL) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_BOOL", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok(this.lo[idx] != 0);
				}
		};
	}

	public function getI32(idx:Int):Result<Int, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_I32) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_I32", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok(this.lo[idx]);
				}
		};
	}

	public function getI64(idx:Int):Result<I64Pair, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_I64) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_I64", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok({ lo: this.lo[idx], hi: this.hi[idx] });
				}
		};
	}

	public function getU64(idx:Int):Result<I64Pair, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_U64) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_U64", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok({ lo: this.lo[idx], hi: this.hi[idx] });
				}
		};
	}

	public function getF32(idx:Int):Result<Float, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_F32) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_F32", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok(FPHelper.i32ToFloat(this.lo[idx]));
				}
		};
	}

	public function getF64(idx:Int):Result<Float, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_F64) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_F64", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok(this.f64[idx]);
				}
		};
	}

	public function getHeapRef(idx:Int):Result<Int, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_HEAP_REF) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_HEAP_REF", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok(this.lo[idx]);
				}
		};
	}

	public function getArenaHandle(idx:Int):Result<I64Pair, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_ARENA_HANDLE) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_ARENA_HANDLE", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok({ lo: this.lo[idx], hi: this.hi[idx] });
				}
		};
	}

	public function getSliceView(idx:Int):Result<I64Pair, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_SLICE_VIEW) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_SLICE_VIEW", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok({ lo: this.lo[idx], hi: this.hi[idx] });
				}
		};
	}

	public function getExternalBuf(idx:Int):Result<I64Pair, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				if (this.tags[idx] != VmMemory.TAG_EXTERNAL_BUF) {
					Err(VmMemory.makeError(VM_MEM_TYPE_MISMATCH, "expected TAG_EXTERNAL_BUF", 0.0, 0.0, 0.0, this.pageSize, REGION_L1_STACK));
				} else {
					Ok({ lo: this.lo[idx], hi: this.hi[idx] });
				}
		};
	}

	public function setRaw(idx:Int, tag:Int, loVal:Int, hiVal:Int, f64Val:Float):Result<Bool, VmMemoryLimitError> {
		return switch (this.checkSlot(idx)) {
			case Err(e): Err(e);
			case Ok(_):
				this.tags[idx] = tag;
				this.lo[idx] = loVal;
				this.hi[idx] = hiVal;
				this.f64[idx] = f64Val;
				Ok(true);
		};
	}

	public function copySlot(dstIdx:Int, srcIdx:Int):Result<Bool, VmMemoryLimitError> {
		var s = this.checkSlot(srcIdx);
		var _se:Int = switch (s) {
			case Ok(_): 0;
			case Err(_): return s;
		};
		var d = this.checkSlot(dstIdx);
		var _de:Int = switch (d) {
			case Ok(_): 0;
			case Err(_): return d;
		};
		this.tags[dstIdx] = this.tags[srcIdx];
		this.lo[dstIdx] = this.lo[srcIdx];
		this.hi[dstIdx] = this.hi[srcIdx];
		this.f64[dstIdx] = this.f64[srcIdx];
		return Ok(true);
	}

	public function dropSlot(idx:Int):Result<Bool, VmMemoryLimitError> {
		return this.setRaw(idx, VmMemory.TAG_UNIT, 0, 0, 0.0);
	}
}

package beep;

import haxe.io.Bytes;
import std.Result;

/**
 * Pure 64-bit unsigned value stored as a pair of 32-bit Int words.
 * All arithmetic uses 16-bit split carries and unsigned right shift (>>>)
 * so results are bit-exact across JS/TS, Rust, Kotlin, Swift, and Dart.
 */
typedef U64Pair = {
	lo:Int,
	hi:Int
}

/**
 * 128-bit secret key for SipHash-2-4.
 */
typedef SipHashKey = {
	k0Lo:Int,
	k0Hi:Int,
	k1Lo:Int,
	k1Hi:Int
}

enum SandboxErrorCode {
	VM_INVALID_CONFIG;
	VM_FUEL_EXHAUSTED;
	VM_NATIVE_EPOCH_CANCELLED;
	VM_ALLOC_LIMIT_EXCEEDED;
	VM_ALLOC_DEPTH_EXCEEDED;
	VM_ALLOC_NODE_LIMIT_EXCEEDED;
	VM_EXT_BUF_INVALID_HANDLE;
	VM_EXT_BUF_STALE_HANDLE;
	VM_EXT_BUF_READ_ONLY;
	VM_EXT_BUF_OOB;
	VM_EXT_BUF_QUOTA_EXCEEDED;
}

typedef SandboxError = {
	code:SandboxErrorCode,
	message:String,
	value:Int,
	limit:Int
}

typedef VmSandboxConfig = {
	initialFuel:Int,
	hostCallFuelCost:Int,
	defaultLinearUnitScale:Int,
	maxAllocBytes:Int,
	maxNestingDepth:Int,
	maxNodeCount:Int,
	maxExternalBytes:Int
}

typedef ExternalBufHandle = {
	index:Int,
	gen:Int,
	byteLength:Int,
	readOnly:Bool
}

typedef ExternalBufSlice = {
	handle:ExternalBufHandle,
	offset:Int,
	length:Int,
	readOnly:Bool
}

typedef ExternalBufSlot = {
	bytes:Null<Bytes>,
	gen:Int,
	alive:Bool,
	readOnly:Bool,
	byteLength:Int
}

typedef SipMapEntry = {
	occupied:Bool,
	hashLo:Int,
	hashHi:Int,
	key:Bytes,
	value:Int
}

/**
 * SipHash-2-4 keyed pseudorandom function per Aumasson and Bernstein.
 * Uses pure 32-bit (lo, hi) pairs with 16-bit split carries and unsigned >>> shifts.
 */
class SipHash24 {
	public static inline function u64(lo:Int, hi:Int):U64Pair {
		return { lo: lo, hi: hi };
	}

	public static function u64Add(a:U64Pair, b:U64Pair):U64Pair {
		var l0 = (a.lo & 0xFFFF) + (b.lo & 0xFFFF);
		var l1 = (a.lo >>> 16) + (b.lo >>> 16) + (l0 >>> 16);
		var lo = (l0 & 0xFFFF) | ((l1 & 0xFFFF) << 16);
		var carry = l1 >>> 16;
		var h0 = (a.hi & 0xFFFF) + (b.hi & 0xFFFF) + carry;
		var h1 = (a.hi >>> 16) + (b.hi >>> 16) + (h0 >>> 16);
		var hi = (h0 & 0xFFFF) | ((h1 & 0xFFFF) << 16);
		return { lo: lo, hi: hi };
	}

	public static inline function u64Xor(a:U64Pair, b:U64Pair):U64Pair {
		return { lo: a.lo ^ b.lo, hi: a.hi ^ b.hi };
	}

	public static function u64Rotl(x:U64Pair, bits:Int):U64Pair {
		var b = bits & 63;
		if (b == 0) {
			return { lo: x.lo, hi: x.hi };
		}
		if (b == 32) {
			return { lo: x.hi, hi: x.lo };
		}
		if (b < 32) {
			var inv = 32 - b;
			return {
				lo: (x.lo << b) | (x.hi >>> inv),
				hi: (x.hi << b) | (x.lo >>> inv)
			};
		}
		var s = b - 32;
		var invS = 32 - s;
		return {
			lo: (x.hi << s) | (x.lo >>> invS),
			hi: (x.lo << s) | (x.hi >>> invS)
		};
	}

	static function readU32LE(bytes:Bytes, offset:Int):Int {
		var b0 = bytes.get(offset) & 0xFF;
		var b1 = bytes.get(offset + 1) & 0xFF;
		var b2 = bytes.get(offset + 2) & 0xFF;
		var b3 = bytes.get(offset + 3) & 0xFF;
		return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
	}

	static function sipRound(state:Array<U64Pair>):Void {
		var s0 = state[0];
		var s1 = state[1];
		var s2 = state[2];
		var s3 = state[3];
		var v0l = s0.lo;
		var v0h = s0.hi;
		var v1l = s1.lo;
		var v1h = s1.hi;
		var v2l = s2.lo;
		var v2h = s2.hi;
		var v3l = s3.lo;
		var v3h = s3.hi;

		// v0 += v1
		var l0 = (v0l & 0xFFFF) + (v1l & 0xFFFF);
		var l1 = (v0l >>> 16) + (v1l >>> 16) + (l0 >>> 16);
		v0l = (l0 & 0xFFFF) | ((l1 & 0xFFFF) << 16);
		var h0 = (v0h & 0xFFFF) + (v1h & 0xFFFF) + (l1 >>> 16);
		var h1 = (v0h >>> 16) + (v1h >>> 16) + (h0 >>> 16);
		v0h = (h0 & 0xFFFF) | ((h1 & 0xFFFF) << 16);
		// v1 = rotl(v1, 13) ^ v0
		var tl = (v1l << 13) | (v1h >>> 19);
		var th = (v1h << 13) | (v1l >>> 19);
		v1l = tl ^ v0l;
		v1h = th ^ v0h;
		// v0 = rotl(v0, 32)
		var swap = v0l;
		v0l = v0h;
		v0h = swap;

		// v2 += v3
		l0 = (v2l & 0xFFFF) + (v3l & 0xFFFF);
		l1 = (v2l >>> 16) + (v3l >>> 16) + (l0 >>> 16);
		v2l = (l0 & 0xFFFF) | ((l1 & 0xFFFF) << 16);
		h0 = (v2h & 0xFFFF) + (v3h & 0xFFFF) + (l1 >>> 16);
		h1 = (v2h >>> 16) + (v3h >>> 16) + (h0 >>> 16);
		v2h = (h0 & 0xFFFF) | ((h1 & 0xFFFF) << 16);
		// v3 = rotl(v3, 16) ^ v2
		tl = (v3l << 16) | (v3h >>> 16);
		th = (v3h << 16) | (v3l >>> 16);
		v3l = tl ^ v2l;
		v3h = th ^ v2h;

		// v0 += v3
		l0 = (v0l & 0xFFFF) + (v3l & 0xFFFF);
		l1 = (v0l >>> 16) + (v3l >>> 16) + (l0 >>> 16);
		v0l = (l0 & 0xFFFF) | ((l1 & 0xFFFF) << 16);
		h0 = (v0h & 0xFFFF) + (v3h & 0xFFFF) + (l1 >>> 16);
		h1 = (v0h >>> 16) + (v3h >>> 16) + (h0 >>> 16);
		v0h = (h0 & 0xFFFF) | ((h1 & 0xFFFF) << 16);
		// v3 = rotl(v3, 21) ^ v0
		tl = (v3l << 21) | (v3h >>> 11);
		th = (v3h << 21) | (v3l >>> 11);
		v3l = tl ^ v0l;
		v3h = th ^ v0h;

		// v2 += v1
		l0 = (v2l & 0xFFFF) + (v1l & 0xFFFF);
		l1 = (v2l >>> 16) + (v1l >>> 16) + (l0 >>> 16);
		v2l = (l0 & 0xFFFF) | ((l1 & 0xFFFF) << 16);
		h0 = (v2h & 0xFFFF) + (v1h & 0xFFFF) + (l1 >>> 16);
		h1 = (v2h >>> 16) + (v1h >>> 16) + (h0 >>> 16);
		v2h = (h0 & 0xFFFF) | ((h1 & 0xFFFF) << 16);
		// v1 = rotl(v1, 17) ^ v2
		tl = (v1l << 17) | (v1h >>> 15);
		th = (v1h << 17) | (v1l >>> 15);
		v1l = tl ^ v2l;
		v1h = th ^ v2h;
		// v2 = rotl(v2, 32)
		swap = v2l;
		v2l = v2h;
		v2h = swap;

		s0.lo = v0l;
		s0.hi = v0h;
		s1.lo = v1l;
		s1.hi = v1h;
		s2.lo = v2l;
		s2.hi = v2h;
		s3.lo = v3l;
		s3.hi = v3h;
	}

	public static function keyFromBytes(bytes:Bytes):Result<SipHashKey, SandboxError> {
		if (bytes.length != 16) {
			return Err({
				code: VM_INVALID_CONFIG,
				message: "SipHash-2-4 key must be 16 bytes",
				value: bytes.length,
				limit: 16
			});
		}
		return Ok({
			k0Lo: readU32LE(bytes, 0),
			k0Hi: readU32LE(bytes, 4),
			k1Lo: readU32LE(bytes, 8),
			k1Hi: readU32LE(bytes, 12)
		});
	}

	public static function hashBytes(key:SipHashKey, data:Bytes):U64Pair {
		return hashBytesRangeUnchecked(key, data, 0, data.length);
	}

	/**
	 * Hash a validated slice [offset, offset + length) of data using SipHash-2-4.
	 * Rejects negative bounds, offset past end, or overflow-safe length overflow with VM_EXT_BUF_OOB.
	 */
	public static function hashBytesRange(key:SipHashKey, data:Bytes, offset:Int, length:Int):Result<U64Pair, SandboxError> {
		if (offset < 0 || length < 0 || offset > data.length || length > data.length - offset) {
			return Err({
				code: VM_EXT_BUF_OOB,
				message: "SipHash-2-4 input range out of bounds",
				value: length,
				limit: data.length
			});
		}
		return Ok(hashBytesRangeUnchecked(key, data, offset, length));
	}

	static function hashBytesRangeUnchecked(key:SipHashKey, data:Bytes, offset:Int, length:Int):U64Pair {
		var k0 = u64(key.k0Lo, key.k0Hi);
		var k1 = u64(key.k1Lo, key.k1Hi);

		var state:Array<U64Pair> = [
			u64Xor(k0, u64(0x70736575, 0x736f6d65)),
			u64Xor(k1, u64(0x6e646f6d, 0x646f7261)),
			u64Xor(k0, u64(0x6e657261, 0x6c796765)),
			u64Xor(k1, u64(0x79746573, 0x74656462))
		];

		var fullBlocks = length >>> 3;
		var i = 0;
		while (i < fullBlocks) {
			var pos = offset + (i << 3);
			var m = u64(readU32LE(data, pos), readU32LE(data, pos + 4));
			state[3] = u64Xor(state[3], m);
			sipRound(state);
			sipRound(state);
			state[0] = u64Xor(state[0], m);
			i = i + 1;
		}

		var tailPos = offset + (fullBlocks << 3);
		var rem = length & 7;
		var bLo = 0;
		var bHi = (length & 0xFF) << 24;

		var r = rem;
		while (r > 0) {
			var idx = r - 1;
			var byteVal = data.get(tailPos + idx) & 0xFF;
			if (idx >= 4) {
				bHi = bHi | (byteVal << ((idx - 4) << 3));
			} else {
				bLo = bLo | (byteVal << (idx << 3));
			}
			r = r - 1;
		}

		var lastBlock = u64(bLo, bHi);
		state[3] = u64Xor(state[3], lastBlock);
		sipRound(state);
		sipRound(state);
		state[0] = u64Xor(state[0], lastBlock);

		state[2] = u64Xor(state[2], u64(0xFF, 0));
		sipRound(state);
		sipRound(state);
		sipRound(state);
		sipRound(state);

		return u64Xor(u64Xor(state[0], state[1]), u64Xor(state[2], state[3]));
	}

	public static function hashString(key:SipHashKey, s:String):U64Pair {
		return hashBytes(key, Bytes.ofString(s));
	}

	public static function hashI32(key:SipHashKey, x:Int):U64Pair {
		var buf = Bytes.alloc(4);
		buf.set(0, x & 0xFF);
		buf.set(1, (x >>> 8) & 0xFF);
		buf.set(2, (x >>> 16) & 0xFF);
		buf.set(3, (x >>> 24) & 0xFF);
		return hashBytes(key, buf);
	}

	public static function toHexLE(v:U64Pair):String {
		var hexChars = "0123456789abcdef";
		var out = "";
		var i = 0;
		while (i < 4) {
			var b = (v.lo >>> (i << 3)) & 0xFF;
			out = out + hexChars.charAt((b >>> 4) & 0xF) + hexChars.charAt(b & 0xF);
			i = i + 1;
		}
		var j = 0;
		while (j < 4) {
			var b2 = (v.hi >>> (j << 3)) & 0xFF;
			out = out + hexChars.charAt((b2 >>> 4) & 0xF) + hexChars.charAt(b2 & 0xF);
			j = j + 1;
		}
		return out;
	}
}

/**
 * Seeded open-addressing hash map backed by SipHash-2-4 to resist offline HashDoS.
 * Uses backward-shift deletion so lookups remain O(1) without tombstone buildup.
 */
class VmSipHashMap {
	public static inline var MIN_CAPACITY:Int = 8;
	public static inline var MAX_CAPACITY:Int = 0x40000000;

	var key:SipHashKey;
	var entries:Array<SipMapEntry>;
	var count:Int;
	var mask:Int;

	public function new(key:SipHashKey, initialCapacity:Int = 16) {
		this.key = key;
		var target = if (initialCapacity < MIN_CAPACITY) MIN_CAPACITY else if (initialCapacity > MAX_CAPACITY) MAX_CAPACITY else initialCapacity;
		var cap = MIN_CAPACITY;
		while (cap < target && cap < MAX_CAPACITY) {
			cap = cap << 1;
		}
		this.entries = [];
		var i = 0;
		while (i < cap) {
			this.entries.push(emptyEntry());
			i = i + 1;
		}
		this.count = 0;
		this.mask = cap - 1;
	}

	static function emptyEntry():SipMapEntry {
		return {
			occupied: false,
			hashLo: 0,
			hashHi: 0,
			key: Bytes.alloc(0),
			value: 0
		};
	}

	static inline function needsGrow(count:Int, capacity:Int):Bool {
		return (count + 1) >= (capacity >>> 2) * 3;
	}

	static function bytesEqual(a:Bytes, b:Bytes):Bool {
		if (a.length != b.length) {
			return false;
		}
		var i = 0;
		while (i < a.length) {
			if ((a.get(i) & 0xFF) != (b.get(i) & 0xFF)) {
				return false;
			}
			i = i + 1;
		}
		return true;
	}

	public function size():Int {
		return this.count;
	}

	public function capacity():Int {
		return this.entries.length;
	}

	public function seed():SipHashKey {
		return this.key;
	}

	function grow():Bool {
		var oldEntries = this.entries;
		if (oldEntries.length >= MAX_CAPACITY) {
			return false;
		}
		var newCap = oldEntries.length << 1;
		var newEntries:Array<SipMapEntry> = [];
		var i = 0;
		while (i < newCap) {
			newEntries.push(emptyEntry());
			i = i + 1;
		}
		this.entries = newEntries;
		this.mask = newCap - 1;
		this.count = 0;
		var j = 0;
		while (j < oldEntries.length) {
			var e = oldEntries[j];
			if (e.occupied) {
				insertPrehashed(e.hashLo, e.hashHi, e.key, e.value);
			}
			j = j + 1;
		}
		return true;
	}

	function insertPrehashed(hLo:Int, hHi:Int, k:Bytes, v:Int):Bool {
		var idx = hLo & this.mask;
		var scanned = 0;
		while (scanned < this.entries.length) {
			var cur = this.entries[idx];
			if (!cur.occupied) {
				this.entries[idx] = {
					occupied: true,
					hashLo: hLo,
					hashHi: hHi,
					key: k,
					value: v
				};
				this.count = this.count + 1;
				return true;
			}
			if (cur.hashLo == hLo && cur.hashHi == hHi && bytesEqual(cur.key, k)) {
				cur.value = v;
				this.entries[idx] = cur;
				return true;
			}
			idx = (idx + 1) & this.mask;
			scanned = scanned + 1;
		}
		return false;
	}

	public function putBytes(k:Bytes, v:Int):Result<Bool, SandboxError> {
		if (needsGrow(this.count, this.entries.length)) {
			if (!grow() && this.count >= this.entries.length) {
				var hExisting = SipHash24.hashBytes(this.key, k);
				var updated = insertPrehashed(hExisting.lo, hExisting.hi, k, v);
				if (!updated) {
					return Err({
						code: VM_ALLOC_LIMIT_EXCEEDED,
						message: "VmSipHashMap reached MAX_CAPACITY",
						value: this.count,
						limit: MAX_CAPACITY
					});
				}
				return Ok(true);
			}
		}
		var h = SipHash24.hashBytes(this.key, k);
		if (!insertPrehashed(h.lo, h.hi, k, v)) {
			return Err({
				code: VM_ALLOC_LIMIT_EXCEEDED,
				message: "VmSipHashMap table full at capacity",
				value: this.count,
				limit: this.entries.length
			});
		}
		return Ok(true);
	}

	public function getBytes(k:Bytes):Null<Int> {
		var h = SipHash24.hashBytes(this.key, k);
		var idx = h.lo & this.mask;
		var scanned = 0;
		while (scanned < this.entries.length) {
			var cur = this.entries[idx];
			if (!cur.occupied) {
				return null;
			}
			if (cur.hashLo == h.lo && cur.hashHi == h.hi && bytesEqual(cur.key, k)) {
				return cur.value;
			}
			idx = (idx + 1) & this.mask;
			scanned = scanned + 1;
		}
		return null;
	}

	public function hasBytes(k:Bytes):Bool {
		return getBytes(k) != null;
	}

	public function removeBytes(k:Bytes):Bool {
		var h = SipHash24.hashBytes(this.key, k);
		var idx = h.lo & this.mask;
		var scanned = 0;
		while (scanned < this.entries.length) {
			var cur = this.entries[idx];
			if (!cur.occupied) {
				return false;
			}
			if (cur.hashLo == h.lo && cur.hashHi == h.hi && bytesEqual(cur.key, k)) {
				this.entries[idx] = emptyEntry();
				this.count = this.count - 1;
				var hole = idx;
				var next = (hole + 1) & this.mask;
				while (this.entries[next].occupied) {
					var e = this.entries[next];
					var ideal = e.hashLo & this.mask;
					var distNext = (next - ideal) & this.mask;
					var distHole = (hole - ideal) & this.mask;
					if (distHole < distNext) {
						this.entries[hole] = e;
						this.entries[next] = emptyEntry();
						hole = next;
					}
					next = (next + 1) & this.mask;
				}
				return true;
			}
			idx = (idx + 1) & this.mask;
			scanned = scanned + 1;
		}
		return false;
	}

	public function putString(k:String, v:Int):Result<Bool, SandboxError> {
		return putBytes(Bytes.ofString(k), v);
	}

	public function getString(k:String):Null<Int> {
		return getBytes(Bytes.ofString(k));
	}

	public function hasString(k:String):Bool {
		return hasBytes(Bytes.ofString(k));
	}

	public function removeString(k:String):Bool {
		return removeBytes(Bytes.ofString(k));
	}
}

/**
 * Deterministic sandbox meter enforcing CPU fuel, native cancellation epochs,
 * allocation byte caps, nesting depth cap (64), and node count cap (10,000).
 */
class VmSandboxMeter {
	public static inline var MAX_ALLOC_NESTING_DEPTH:Int = 64;
	public static inline var MAX_ALLOC_NODE_COUNT:Int = 10000;
	public static inline var DEFAULT_UNIT_SCALE:Int = 16;
	public static inline var DEFAULT_HOST_CALL_COST:Int = 4;
	public static inline var DEFAULT_MAX_EXT_BUF_BYTES:Int = 16777216;

	var fuel:Int;
	var initialFuel:Int;
	var hostCallCost:Int;
	var defaultLinearUnitScale:Int;
	var maxAllocBytes:Int;
	var currentAllocBytes:Int;
	var maxNestingDepth:Int;
	var maxNodeCount:Int;
	var nativeEpoch:Int;
	var observedEpoch:Int;
	var epochSaturated:Bool;

	public function new(cfg:VmSandboxConfig) {
		this.initialFuel = cfg.initialFuel;
		this.fuel = cfg.initialFuel;
		this.hostCallCost = cfg.hostCallFuelCost;
		this.defaultLinearUnitScale = cfg.defaultLinearUnitScale;
		this.maxAllocBytes = cfg.maxAllocBytes;
		this.currentAllocBytes = 0;
		this.maxNestingDepth = cfg.maxNestingDepth;
		this.maxNodeCount = cfg.maxNodeCount;
		this.nativeEpoch = 0;
		this.observedEpoch = 0;
		this.epochSaturated = false;
	}

	public static function defaultConfig(fuel:Int = 100000):VmSandboxConfig {
		return {
			initialFuel: fuel,
			hostCallFuelCost: DEFAULT_HOST_CALL_COST,
			defaultLinearUnitScale: DEFAULT_UNIT_SCALE,
			maxAllocBytes: 67108864,
			maxNestingDepth: MAX_ALLOC_NESTING_DEPTH,
			maxNodeCount: MAX_ALLOC_NODE_COUNT,
			maxExternalBytes: DEFAULT_MAX_EXT_BUF_BYTES
		};
	}

	public static function create(cfg:VmSandboxConfig):Result<VmSandboxMeter, SandboxError> {
		if (cfg.initialFuel < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "initialFuel must be >= 0", cfg.initialFuel, 0));
		}
		if (cfg.hostCallFuelCost < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "hostCallFuelCost must be >= 0", cfg.hostCallFuelCost, 0));
		}
		if (cfg.defaultLinearUnitScale <= 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "defaultLinearUnitScale must be > 0", cfg.defaultLinearUnitScale, 1));
		}
		if (cfg.maxAllocBytes <= 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "maxAllocBytes must be > 0", cfg.maxAllocBytes, 1));
		}
		if (cfg.maxNestingDepth <= 0 || cfg.maxNestingDepth > MAX_ALLOC_NESTING_DEPTH) {
			return Err(makeErr(VM_INVALID_CONFIG, "maxNestingDepth must be in [1, 64]", cfg.maxNestingDepth, MAX_ALLOC_NESTING_DEPTH));
		}
		if (cfg.maxNodeCount <= 0 || cfg.maxNodeCount > MAX_ALLOC_NODE_COUNT) {
			return Err(makeErr(VM_INVALID_CONFIG, "maxNodeCount must be in [1, 10000]", cfg.maxNodeCount, MAX_ALLOC_NODE_COUNT));
		}
		if (cfg.maxExternalBytes < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "maxExternalBytes must be >= 0", cfg.maxExternalBytes, 0));
		}
		return Ok(new VmSandboxMeter(cfg));
	}

	static function makeErr(code:SandboxErrorCode, message:String, value:Int, limit:Int):SandboxError {
		return {
			code: code,
			message: message,
			value: value,
			limit: limit
		};
	}

	public function remainingFuel():Int {
		return this.fuel;
	}

	public function consumedFuel():Int {
		return this.initialFuel - this.fuel;
	}

	public function allocBytes():Int {
		return this.currentAllocBytes;
	}

	public function currentEpoch():Int {
		return this.nativeEpoch;
	}

	public inline function chargeFuelFast(units:Int):Bool {
		if (units < 0 || units > this.fuel) {
			return false;
		}
		this.fuel = this.fuel - units;
		return true;
	}

	public inline function checkEpochFast():Bool {
		return !this.epochSaturated && this.nativeEpoch == this.observedEpoch;
	}

	public function chargeFuel(units:Int):Result<Int, SandboxError> {
		if (units < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "fuel charge must be >= 0", units, 0));
		}
		if (units > this.fuel) {
			return Err(makeErr(VM_FUEL_EXHAUSTED, "vmFuel exhausted", units, this.fuel));
		}
		this.fuel = this.fuel - units;
		return Ok(this.fuel);
	}

	public function chargeBranch():Result<Int, SandboxError> {
		return chargeFuel(1);
	}

	public function chargeCall():Result<Int, SandboxError> {
		return chargeFuel(1);
	}

	public function chargeHostCall():Result<Int, SandboxError> {
		return switch (checkEpoch()) {
			case Err(e):
				Err(e);
			case Ok(_):
				chargeFuel(this.hostCallCost);
		};
	}

	public function chargeLinearBuiltin(workUnits:Int, unitScale:Int = 0):Result<Int, SandboxError> {
		if (workUnits < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "workUnits must be >= 0", workUnits, 0));
		}
		var scale = if (unitScale > 0) unitScale else this.defaultLinearUnitScale;
		if (unitScale < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "unitScale must be >= 0", unitScale, 1));
		}
		if (workUnits == 0) {
			return Ok(this.fuel);
		}
		var cost = 1 + Std.int((workUnits - 1) / scale);
		return chargeFuel(cost);
	}

	public function advanceEpoch():Int {
		if (this.nativeEpoch >= 0x7FFFFFFF) {
			this.epochSaturated = true;
			return this.nativeEpoch;
		}
		this.nativeEpoch = this.nativeEpoch + 1;
		return this.nativeEpoch;
	}

	public function syncEpoch():Void {
		if (!this.epochSaturated) {
			this.observedEpoch = this.nativeEpoch;
		}
	}

	public function checkEpoch():Result<Int, SandboxError> {
		if (this.epochSaturated || this.nativeEpoch != this.observedEpoch) {
			return Err(makeErr(VM_NATIVE_EPOCH_CANCELLED, "host callback cancelled by nativeEpoch", this.nativeEpoch, this.observedEpoch));
		}
		return Ok(this.nativeEpoch);
	}

	public function chargeAlloc(bytes:Int, nestingDepth:Int, nodeCount:Int):Result<Int, SandboxError> {
		if (bytes < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "alloc bytes must be >= 0", bytes, 0));
		}
		if (nestingDepth < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "nestingDepth must be >= 0", nestingDepth, 0));
		}
		if (nodeCount < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "nodeCount must be >= 0", nodeCount, 0));
		}
		if (nestingDepth > this.maxNestingDepth) {
			return Err(makeErr(VM_ALLOC_DEPTH_EXCEEDED, "allocation nesting depth exceeded", nestingDepth, this.maxNestingDepth));
		}
		if (nodeCount > this.maxNodeCount) {
			return Err(makeErr(VM_ALLOC_NODE_LIMIT_EXCEEDED, "allocation node count exceeded", nodeCount, this.maxNodeCount));
		}
		if (this.maxAllocBytes > 0 && bytes > this.maxAllocBytes - this.currentAllocBytes) {
			return Err(makeErr(VM_ALLOC_LIMIT_EXCEEDED, "allocation byte quota exceeded", bytes, this.maxAllocBytes - this.currentAllocBytes));
		}
		this.currentAllocBytes = this.currentAllocBytes + bytes;
		return Ok(this.currentAllocBytes);
	}

	public function releaseAlloc(bytes:Int):Result<Int, SandboxError> {
		if (bytes < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "release bytes must be >= 0", bytes, 0));
		}
		if (bytes == 0) {
			return Ok(this.currentAllocBytes);
		}
		if (bytes > this.currentAllocBytes) {
			return Err(makeErr(VM_INVALID_CONFIG, "release bytes exceeds currentAllocBytes", bytes, this.currentAllocBytes));
		}
		this.currentAllocBytes = this.currentAllocBytes - bytes;
		return Ok(this.currentAllocBytes);
	}
}

/**
 * Zero-copy host buffer handle table excluded from the VM private L2 maxPages quota,
 * governed by its own optional maxExternalBytes cap and generational handle validation.
 */
class ExternalBufTable {
	public static inline var MAX_GEN:Int = 0x7FFFFFFF;

	var slots:Array<ExternalBufSlot>;
	var freeList:Array<Int>;
	var maxExternalBytes:Int;
	var currentExternalBytes:Int;
	var liveSlots:Int;

	public function new(maxExternalBytes:Int = 0) {
		this.slots = [];
		this.freeList = [];
		this.maxExternalBytes = maxExternalBytes;
		this.currentExternalBytes = 0;
		this.liveSlots = 0;
	}

	/**
	 * Create a validated ExternalBufTable.
	 * Rejects negative maxExternalBytes with VM_INVALID_CONFIG; 0 means no separate external byte cap.
	 */
	public static function create(maxExternalBytes:Int = 0):Result<ExternalBufTable, SandboxError> {
		if (maxExternalBytes < 0) {
			return Err(makeErr(VM_INVALID_CONFIG, "maxExternalBytes must be >= 0", maxExternalBytes, 0));
		}
		return Ok(new ExternalBufTable(maxExternalBytes));
	}

	public function totalExternalBytes():Int {
		return this.currentExternalBytes;
	}

	public function liveCount():Int {
		return this.liveSlots;
	}

	@:allow(beep.VmSandboxTest)
	function setSlotGenForTest(index:Int, gen:Int):Result<Bool, SandboxError> {
		if (index < 0 || index >= this.slots.length) {
			return Err(makeErr(VM_EXT_BUF_INVALID_HANDLE, "external buffer index out of bounds", index, this.slots.length));
		}
		if (gen < 1) {
			return Err(makeErr(VM_INVALID_CONFIG, "slot gen must be >= 1", gen, 1));
		}
		var slot = this.slots[index];
		this.slots[index] = {
			bytes: slot.bytes,
			gen: gen,
			alive: slot.alive,
			readOnly: slot.readOnly,
			byteLength: slot.byteLength
		};
		return Ok(true);
	}

	static function makeErr(code:SandboxErrorCode, message:String, value:Int, limit:Int):SandboxError {
		return {
			code: code,
			message: message,
			value: value,
			limit: limit
		};
	}

	function validateSlot(handle:ExternalBufHandle):Result<ExternalBufSlot, SandboxError> {
		if (handle.index < 0 || handle.index >= this.slots.length) {
			return Err(makeErr(VM_EXT_BUF_INVALID_HANDLE, "external buffer index out of bounds", handle.index, this.slots.length));
		}
		var slot = this.slots[handle.index];
		if (!slot.alive || slot.gen != handle.gen) {
			return Err(makeErr(VM_EXT_BUF_STALE_HANDLE, "external buffer handle is stale", handle.gen, slot.gen));
		}
		if (slot.bytes == null) {
			return Err(makeErr(VM_EXT_BUF_STALE_HANDLE, "external buffer backing released", handle.index, 0));
		}
		return Ok(slot);
	}

	public function register(bytes:Bytes, readOnly:Bool):Result<ExternalBufHandle, SandboxError> {
		var byteLen = bytes.length;
		if (this.maxExternalBytes > 0 && byteLen > this.maxExternalBytes - this.currentExternalBytes) {
			return Err(makeErr(VM_EXT_BUF_QUOTA_EXCEEDED, "external buffer byte quota exceeded", byteLen, this.maxExternalBytes - this.currentExternalBytes));
		}
		var idx = -1;
		var gen = 1;
		while (this.freeList.length > 0 && idx < 0) {
			var popped = this.freeList.pop();
			var candIdx = if (popped != null) popped else -1;
			if (candIdx >= 0 && candIdx < this.slots.length) {
				var prev = this.slots[candIdx];
				if (prev.gen < MAX_GEN) {
					idx = candIdx;
					gen = prev.gen + 1;
					this.slots[idx] = {
						bytes: bytes,
						gen: gen,
						alive: true,
						readOnly: readOnly,
						byteLength: byteLen
					};
				}
			}
		}
		if (idx < 0) {
			idx = this.slots.length;
			this.slots.push({
				bytes: bytes,
				gen: 1,
				alive: true,
				readOnly: readOnly,
				byteLength: byteLen
			});
			gen = 1;
		}
		this.currentExternalBytes = this.currentExternalBytes + byteLen;
		this.liveSlots = this.liveSlots + 1;
		return Ok({
			index: idx,
			gen: gen,
			byteLength: byteLen,
			readOnly: readOnly
		});
	}

	public function unregister(handle:ExternalBufHandle):Result<Bool, SandboxError> {
		return switch (validateSlot(handle)) {
			case Err(e):
				Err(e);
			case Ok(slot):
				if (slot.gen >= MAX_GEN) {
					this.slots[handle.index] = {
						bytes: null,
						gen: MAX_GEN,
						alive: false,
						readOnly: true,
						byteLength: 0
					};
				} else {
					this.slots[handle.index] = {
						bytes: null,
						gen: slot.gen + 1,
						alive: false,
						readOnly: true,
						byteLength: 0
					};
					this.freeList.push(handle.index);
				}
				this.currentExternalBytes = this.currentExternalBytes - slot.byteLength;
				this.liveSlots = this.liveSlots - 1;
				Ok(true);
		};
	}

	public function readSlice(handle:ExternalBufHandle, offset:Int, length:Int):Result<ExternalBufSlice, SandboxError> {
		return switch (validateSlot(handle)) {
			case Err(e):
				Err(e);
			case Ok(slot):
				if (offset < 0 || length < 0 || offset > slot.byteLength || length > slot.byteLength - offset) {
					return Err(makeErr(VM_EXT_BUF_OOB, "external buffer slice out of bounds", length, slot.byteLength));
				}
				Ok({
					handle: handle,
					offset: offset,
					length: length,
					readOnly: slot.readOnly
				});
		};
	}

	public function readByte(handle:ExternalBufHandle, offset:Int):Result<Int, SandboxError> {
		return switch (validateSlot(handle)) {
			case Err(e):
				Err(e);
			case Ok(slot):
				if (offset < 0 || offset >= slot.byteLength) {
					return Err(makeErr(VM_EXT_BUF_OOB, "external buffer read out of bounds", offset, slot.byteLength));
				}
				var buf = slot.bytes;
				if (buf == null) {
					return Err(makeErr(VM_EXT_BUF_STALE_HANDLE, "external buffer backing released", handle.index, 0));
				}
				Ok(buf.get(offset) & 0xFF);
		};
	}

	public function writeByte(handle:ExternalBufHandle, offset:Int, value:Int):Result<Bool, SandboxError> {
		return switch (validateSlot(handle)) {
			case Err(e):
				Err(e);
			case Ok(slot):
				if (slot.readOnly || handle.readOnly) {
					return Err(makeErr(VM_EXT_BUF_READ_ONLY, "cannot write to read-only external buffer", handle.index, 0));
				}
				if (offset < 0 || offset >= slot.byteLength) {
					return Err(makeErr(VM_EXT_BUF_OOB, "external buffer write out of bounds", offset, slot.byteLength));
				}
				var buf = slot.bytes;
				if (buf == null) {
					return Err(makeErr(VM_EXT_BUF_STALE_HANDLE, "external buffer backing released", handle.index, 0));
				}
				buf.set(offset, value & 0xFF);
				Ok(true);
		};
	}

	public static function errorCodeName(code:SandboxErrorCode):String {
		return switch (code) {
			case VM_INVALID_CONFIG: "VM_INVALID_CONFIG";
			case VM_FUEL_EXHAUSTED: "VM_FUEL_EXHAUSTED";
			case VM_NATIVE_EPOCH_CANCELLED: "VM_NATIVE_EPOCH_CANCELLED";
			case VM_ALLOC_LIMIT_EXCEEDED: "VM_ALLOC_LIMIT_EXCEEDED";
			case VM_ALLOC_DEPTH_EXCEEDED: "VM_ALLOC_DEPTH_EXCEEDED";
			case VM_ALLOC_NODE_LIMIT_EXCEEDED: "VM_ALLOC_NODE_LIMIT_EXCEEDED";
			case VM_EXT_BUF_INVALID_HANDLE: "VM_EXT_BUF_INVALID_HANDLE";
			case VM_EXT_BUF_STALE_HANDLE: "VM_EXT_BUF_STALE_HANDLE";
			case VM_EXT_BUF_READ_ONLY: "VM_EXT_BUF_READ_ONLY";
			case VM_EXT_BUF_OOB: "VM_EXT_BUF_OOB";
			case VM_EXT_BUF_QUOTA_EXCEEDED: "VM_EXT_BUF_QUOTA_EXCEEDED";
		};
	}
}

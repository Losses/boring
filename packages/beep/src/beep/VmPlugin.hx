package beep;

import haxe.io.Bytes;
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
import beep.VmExecAgg.VmClassFieldTable;
import beep.VmExecCtrl.VmHostTable;
import beep.VmExecCtrl.VmSavedSlot;
import beep.VmExecDyn.VmDynVtableTable;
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
		VmExecCtrl.sweepOperandStack(slots, 0, this.slices, this.heap);
	}

	public function shutdown():Int {
		this.deferStack.clearAll();
		var reclaimed = 0;
		switch (this.arena.dropArena(this.arenaId)) {
			case Ok(n): reclaimed = n;
			case Err(_): reclaimed = 0;
		}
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
		if (this.terminated) {
			return Err(VmPlugin.makeError(
				PLUGIN_INSTANCE_TERMINATED,
				"plugin instance " + this.id + " is terminated",
				"TERMINATED",
				fnIdx,
				0,
				0
			));
		}
		var target = VmExecCtrl.findFunction(this.flatModule, fnIdx);
		if (target == null) {
			return Err(VmPlugin.makeError(
				PLUGIN_FN_NOT_FOUND,
				"plugin entry function not found: " + fnIdx,
				"VM_EXEC_FN_NOT_FOUND",
				fnIdx,
				0,
				0
			));
		}

		var providedArgs = argSlots != null ? argSlots : [];
		if (providedArgs.length != target.paramCount) {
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
					switch (VmExecCtrl.pushSaved(frameLocals, providedArgs[li])) {
						case Err(me):
							VmExecCtrl.releaseFrameLocals(frameLocals, li, this.slices, this.heap);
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
							VmExecCtrl.releaseFrameLocals(frameLocals, li, this.slices, this.heap);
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
			VmExecCtrl.releaseFrameLocals(locals, target.localCount, this.slices, this.heap);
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
				VmExecCtrl.sweepOperandStack(slots, 0, this.slices, this.heap);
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

	/**
	 * Generates a distinct 128-bit SipHash-2-4 seed per plugin instance.
	 * Callers that need deterministic replay can override `cfg.sipKey` explicitly.
	 */
	public static function nextDefaultSipKey():SipHashKey {
		var seq = nextSipSeedSeq;
		nextSipSeedSeq = nextSipSeedSeq + 1;
		var s0 = seq ^ 0x243F6A88;
		var k0Lo = mixWord(s0, 0x13198A2E);
		var k0Hi = mixWord(k0Lo ^ seq, 0x03707344);
		var k1Lo = mixWord(k0Hi ^ seq, 0x299F31D0);
		var k1Hi = mixWord(k1Lo ^ seq, 0x082EFA98);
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
			maxCallDepth: VmExecCtrl.DEFAULT_MAX_CALL_DEPTH,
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

		var flatMod:FlatModule;
		switch (VmLower.lowerModule(decoded, VmLower.DEFAULT_MAX_COMPILED_BYTES)) {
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

		var meter:VmSandboxMeter;
		switch (VmSandboxMeter.create(cfg.sandboxConfig)) {
			case Err(se):
				return Err(makeError(PLUGIN_CONFIG_INVALID, se.message, ExternalBufTable.errorCodeName(se.code), 0, 0, 0));
			case Ok(m):
				meter = m;
		}

		var memory = new VmPagedMemory(validMemCfg);
		var heap = new VmSlabHeap(memory);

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
			dataTables != null ? dataTables : []
		);
		return Ok(inst);
	}
}

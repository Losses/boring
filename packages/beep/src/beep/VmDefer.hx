package beep;

import std.Result;
import beep.VmArena.VmArenaTable;
import beep.VmExec.VmExecError;
import beep.VmExec.VmExecErrorCode;
import beep.VmExec.VmSliceTable;
import beep.VmExecCallFrame;
import beep.VmExecCallFrame.VmCallFrame;
import beep.VmExecCallFrame.VmInoutBinding;
import beep.VmLower.FlatFunction;
import beep.VmMemory.VmL1Slots;
import beep.VmSlabHeap;

enum VmDeferErrorCode {
	DEFER_INVALID_SCOPE_DEPTH;
	DEFER_INVALID_CALL_DEPTH;
	DEFER_INVALID_SLOT;
	DEFER_STACK_OVERFLOW;
}

typedef VmDeferError = {
	code:VmDeferErrorCode,
	message:String
}

typedef VmDeferEntry = {
	id:Int,
	callDepth:Int,
	scopeDepth:Int,
	capturedSlots:Array<Int>,
	handlerFnIdx:Int,
	handlerPc:Int,
	executed:Bool
}

typedef VmTrapUnwindReport = {
	unwoundFrames:Int,
	clearedDefers:Int,
	arenaDropped:Bool,
	arenaSlotsReclaimed:Int
}

/**
 * Lexical LIFO DeferStack and sync trap unwinder for BeepVM.
 *
 * Keeps defer-captured local slots pinned live across return-expr evaluation
 * so Perceus drop_local and move_local never release or clear a slot while an
 * active defer entry still references it.
 *
 * On fatal VM trap (panic or fuel exhaustion), unwinds every active call frame
 * in reverse order, releases live L2 references via iterative worklist decRef,
 * clears pending defer records without promising arbitrary user defer execution,
 * and reclaims the offending VM instance's L3 arena in O(1) bulk.
 *
 * Zero std.StringBuf, zero Int/String switch, zero default:,
 * zero throw/try/catch/unwrap/expect, zero EReg, zero TypeVm imports.
 */
class DeferStack {
	public static inline var DEFAULT_MAX_ENTRIES:Int = 4096;

	var entries:Array<VmDeferEntry>;
	var nextId:Int;
	var maxEntries:Int;

	public function new(maxEntries:Int = 4096) {
		this.entries = [];
		this.nextId = 1;
		this.maxEntries = maxEntries > 0 ? maxEntries : DEFAULT_MAX_ENTRIES;
	}

	public function depth():Int {
		return entries.length;
	}

	public function isEmpty():Bool {
		return entries.length == 0;
	}

	public function getMaxEntries():Int {
		return maxEntries;
	}

	public function push(
		callDepth:Int,
		scopeDepth:Int,
		capturedSlots:Array<Int>,
		handlerFnIdx:Int = -1,
		handlerPc:Int = -1
	):Result<Int, VmDeferError> {
		if (callDepth < 0) {
			return Err({
				code: DEFER_INVALID_CALL_DEPTH,
				message: "defer callDepth must be >= 0, got " + callDepth
			});
		}
		if (scopeDepth < 0) {
			return Err({
				code: DEFER_INVALID_SCOPE_DEPTH,
				message: "defer scopeDepth must be >= 0, got " + scopeDepth
			});
		}
		if (entries.length >= maxEntries) {
			return Err({
				code: DEFER_STACK_OVERFLOW,
				message: "defer stack capacity exceeded: " + maxEntries
			});
		}
		var copied:Array<Int> = [];
		var i = 0;
		while (i < capturedSlots.length) {
			var s = capturedSlots[i];
			if (s < 0) {
				return Err({
					code: DEFER_INVALID_SLOT,
					message: "defer captured slot must be >= 0, got " + s
				});
			}
			copied.push(s);
			i = i + 1;
		}
		var id = nextId;
		nextId = nextId + 1;
		entries.push({
			id: id,
			callDepth: callDepth,
			scopeDepth: scopeDepth,
			capturedSlots: copied,
			handlerFnIdx: handlerFnIdx,
			handlerPc: handlerPc,
			executed: false
		});
		return Ok(id);
	}

	/**
	 * Returns true if `slot` in frame `callDepth` is captured by any active
	 * (unexecuted) defer entry. Used to keep Perceus-managed L2 refs live
	 * across return-expression evaluation until after defer runs.
	 */
	public function isSlotCaptured(callDepth:Int, slot:Int):Bool {
		var i = entries.length - 1;
		while (i >= 0) {
			var e = entries[i];
			if (!e.executed && e.callDepth == callDepth) {
				var j = 0;
				while (j < e.capturedSlots.length) {
					if (e.capturedSlots[j] == slot) {
						return true;
					}
					j = j + 1;
				}
			}
			i = i - 1;
		}
		return false;
	}

	public function isSlotCapturedInScope(callDepth:Int, minScopeDepth:Int, slot:Int):Bool {
		var i = entries.length - 1;
		while (i >= 0) {
			var e = entries[i];
			if (!e.executed && e.callDepth == callDepth && e.scopeDepth >= minScopeDepth) {
				var j = 0;
				while (j < e.capturedSlots.length) {
					if (e.capturedSlots[j] == slot) {
						return true;
					}
					j = j + 1;
				}
			}
			i = i - 1;
		}
		return false;
	}

	public function countForFrame(callDepth:Int):Int {
		var count = 0;
		var i = 0;
		while (i < entries.length) {
			var e = entries[i];
			if (!e.executed && e.callDepth == callDepth) {
				count = count + 1;
			}
			i = i + 1;
		}
		return count;
	}

	public function countForScope(callDepth:Int, scopeDepth:Int):Int {
		var count = 0;
		var i = 0;
		while (i < entries.length) {
			var e = entries[i];
			if (!e.executed && e.callDepth == callDepth && e.scopeDepth == scopeDepth) {
				count = count + 1;
			}
			i = i + 1;
		}
		return count;
	}

	/**
	 * Pops and returns all active defer entries for `(callDepth, scopeDepth)`
	 * in strict LIFO order.
	 */
	public function popScopeEntries(callDepth:Int, scopeDepth:Int):Array<VmDeferEntry> {
		var out:Array<VmDeferEntry> = [];
		var keptRev:Array<VmDeferEntry> = [];
		var i = entries.length - 1;
		while (i >= 0) {
			var e = entries[i];
			if (!e.executed && e.callDepth == callDepth && e.scopeDepth == scopeDepth) {
				e.executed = true;
				out.push(e);
			} else {
				keptRev.push(e);
			}
			i = i - 1;
		}
		var restored:Array<VmDeferEntry> = [];
		var j = keptRev.length - 1;
		while (j >= 0) {
			restored.push(keptRev[j]);
			j = j - 1;
		}
		entries = restored;
		return out;
	}

	/**
	 * Pops and returns all active defer entries for `callDepth` with
	 * `scopeDepth >= minScopeDepth` in strict LIFO order. Used for break,
	 * continue, return, and `?` early exits.
	 */
	public function popDownToScope(callDepth:Int, minScopeDepth:Int):Array<VmDeferEntry> {
		var out:Array<VmDeferEntry> = [];
		var keptRev:Array<VmDeferEntry> = [];
		var i = entries.length - 1;
		while (i >= 0) {
			var e = entries[i];
			if (!e.executed && e.callDepth == callDepth && e.scopeDepth >= minScopeDepth) {
				e.executed = true;
				out.push(e);
			} else {
				keptRev.push(e);
			}
			i = i - 1;
		}
		var restored:Array<VmDeferEntry> = [];
		var j = keptRev.length - 1;
		while (j >= 0) {
			restored.push(keptRev[j]);
			j = j - 1;
		}
		entries = restored;
		return out;
	}

	/**
	 * Pops and returns all active defer entries for `callDepth` in strict LIFO order.
	 */
	public function popFrameEntries(callDepth:Int):Array<VmDeferEntry> {
		return popDownToScope(callDepth, 0);
	}

	/**
	 * Clears all remaining entries (used on unrecoverable trap unwind).
	 * Returns the number of entries cleared.
	 */
	public function clearAll():Int {
		var n = entries.length;
		entries = [];
		return n;
	}
}

class VmDefer {
	public static function errorCodeName(code:VmDeferErrorCode):String {
		return switch (code) {
			case DEFER_INVALID_SCOPE_DEPTH: "DEFER_INVALID_SCOPE_DEPTH";
			case DEFER_INVALID_CALL_DEPTH: "DEFER_INVALID_CALL_DEPTH";
			case DEFER_INVALID_SLOT: "DEFER_INVALID_SLOT";
			case DEFER_STACK_OVERFLOW: "DEFER_STACK_OVERFLOW";
		};
	}

	public static function isFatalTrapCode(code:VmExecErrorCode):Bool {
		return code == VM_EXEC_PANIC || code == VM_EXEC_FUEL_EXHAUSTED;
	}

	public static function shouldSuppressDrop(
		deferStack:Null<DeferStack>,
		callDepth:Int,
		slot:Int
	):Bool {
		if (deferStack == null) {
			return false;
		}
		return deferStack.isSlotCaptured(callDepth, slot);
	}

	/**
	 * After a popped defer entry finishes executing, releases any of its
	 * captured slots that are no longer pinned by any remaining active defer.
	 * Returns the count of slots released.
	 */
	public static function releaseUnpinnedAfterDefer(
		entry:VmDeferEntry,
		frameLocals:VmL1Slots,
		localCount:Int,
		deferStack:DeferStack,
		slices:VmSliceTable,
		heap:Null<VmSlabHeap>
	):Int {
		var released = 0;
		var limit = localCount < frameLocals.top ? localCount : frameLocals.top;
		var i = 0;
		while (i < entry.capturedSlots.length) {
			var slot = entry.capturedSlots[i];
			if (slot >= 0 && slot < limit && !deferStack.isSlotCaptured(entry.callDepth, slot)) {
				var tag = frameLocals.tags[slot];
				var lo = frameLocals.lo[slot];
				if (tag != VmMemory.TAG_UNIT) {
					VmExecCallFrame.clearSlot(frameLocals, slot);
					VmExecCallFrame.releaseSlotRaw(tag, lo, slices, heap);
					released = released + 1;
				}
			}
			i = i + 1;
		}
		return released;
	}

	/**
	 * Synchronous trap unwinder.
	 *
	 * Walks the active frame and all caller frames in reverse order, writes back
	 * forwarded inout bindings, releases all live L2 references via iterative
	 * worklist decRef (inside VmSlabHeap.decRef), sweeps the operand stack down
	 * to `entryStackBase`, clears pending defer entries (without guaranteeing
	 * arbitrary user defer execution on panic or fuel exhaustion), and on an
	 * unrecovered fatal trap (when `dropArenaOnTrap` is true and no outer or
	 * host handle retains the arena) drops the VM instance's L3 arena by
	 * reclaiming its slot table entries linearly.
	 */
	public static function unwindTrap(
		err:VmExecError,
		curFn:FlatFunction,
		frameLocals:VmL1Slots,
		curBindings:Array<VmInoutBinding>,
		callStack:Array<VmCallFrame>,
		frameSlices:VmSliceTable,
		heap:Null<VmSlabHeap>,
		slots:VmL1Slots,
		entryStackBase:Int,
		ownsEntryLocals:Bool,
		deferStack:Null<DeferStack> = null,
		arena:Null<VmArenaTable> = null,
		arenaId:Int = 0,
		dropArenaOnTrap:Bool = true
	):VmTrapUnwindReport {
		var inCallee = callStack.length > 0;
		var unwoundFrames = callStack.length + 1;
		VmExecCallFrame.unwindAll(curFn, frameLocals, curBindings, callStack, frameSlices, heap, ownsEntryLocals);
		if (inCallee || (err.code != VM_EXEC_FUEL_EXHAUSTED && err.code != VM_EXEC_STACK_OVERFLOW)) {
			VmExecCallFrame.sweepOperandStack(slots, entryStackBase, frameSlices, heap);
		}
		var clearedDefers = 0;
		if (deferStack != null) {
			clearedDefers = deferStack.clearAll();
		}
		var arenaDropped = false;
		var arenaSlotsReclaimed = 0;
		if (dropArenaOnTrap && arena != null && arenaId >= 0 && isFatalTrapCode(err.code)) {
			switch (arena.dropArena(arenaId)) {
				case Ok(reclaimed):
					arenaDropped = true;
					arenaSlotsReclaimed = reclaimed;
				case Err(_):
					arenaDropped = false;
			}
		}
		return {
			unwoundFrames: unwoundFrames,
			clearedDefers: clearedDefers,
			arenaDropped: arenaDropped,
			arenaSlotsReclaimed: arenaSlotsReclaimed
		};
	}
}

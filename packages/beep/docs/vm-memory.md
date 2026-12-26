# BeepVM Memory Management and Sandbox Specification

> **Status**: Normative specification (paired with [`bbc-binary.md`](bbc-binary.md) and [`index.md`](index.md)).
> **Scope**: BeepVM is written in **Boring** and compiles to five targets: TypeScript, Kotlin, Rust, Swift, and Dart. It manages a paged linear memory layout directly, without relying on a host garbage collector, without a tracing or mark-sweep collector, and with zero `unsafe`. **Untrusted `.bbc` plugins must execute inside the BeepVM sandbox (all `panic` paths converge to a VM Trap); five-target native compilation targets trusted application code.**

---

## 1. Core Design Goals

1. **Host-Independent Deterministic Memory Behavior**: The same `.bbc` bytecode exhibits consistent allocation, deallocation, page growth, page reclamation, and quota trigger timing across all five target platforms, independent of host garbage collector scheduling frequency or pause behavior.
2. **Zero Tracing GC and Zero `unsafe`**: BeepVM relies on three static language invariants to eliminate mark-sweep or tracing collectors and raw pointer operations: **acyclic value semantics (L2 strictly forbids holding raw L3 handles, and L2 closure cycles are statically banned)**, **immediate release on lexical scope exit**, and **single-island confinement of mutable `class` instances**.
3. **Hard Memory Quotas and Sandbox Isolation**: The host can assign strict limits per VM instance or per island for page size, maximum page count, byte ceiling, call stack depth, and compiled bytecode size. Exceeding any limit returns a deterministic `VmMemoryLimitError` or `VmSandboxLimitError` and never crashes the host process. On `BeepPanic`, BeepVM discards uncommitted transactions and outbox entries and terminates only the offending VM instance.
4. **Elastic Growth and Shrink**: Memory grows dynamically by page under load and returns whole free pages to the host allocator during idle periods using hysteresis watermarks (`0.0 <= low < high <= 1.0`), avoiding permanent peak retention and allocator thrashing.

---

## 2. Three-Tier Paged Linear Memory Model

BeepVM partitions runtime values into three tiers matched to distinct lifetime and mutability semantics. All VM heap memory is backed by configurable fixed-size pages (default **64 KiB**, `65_536` bytes) implemented with Boring typed byte arrays.

| Tier | Region | Applicable Objects | Storage Location | Allocation & Reclamation | Default Quota | Tracing GC Required |
| --- | --- | --- | --- | --- | --- | --- |
| **L1** | **Frame Stack (Inline Values)** | Scalars (`Int`/`Int64`/`Float32`/`Float64`/`Bool`/`Unit`), payloadless `enum`, inline small `Option`/`Result`, `FlowFrame` spill slots, `DeferStack` handles | VM registers / operand stack (Tagged Value) | Zero heap allocation; naturally overwritten on frame push/pop and freed deterministically on frame exit | `maxFrameBytes = 256 KiB` per active flow | No |
| **L2** | **Paged Linear Heap (Bytecode & Quotas)** | Immutable value objects (`record`, payload `enum`, `Array<T>`, `Map<K, V>`, `Set<T>`, `String`, `Bytes`), pre-`freeze()` `MutArray<T>` / `MutMap<K, V>`, and closure environments | VM-managed paged linear memory (fixed-slot Size-Class Slab pages / whole-span `LargePage`) | Perceus-style exact RC (`refCount: u32`, saturating at `0xFFFFFFFF`) + deterministic scope-exit `drop_local` (`0x25`) with immediate free-slot return; GC host targets (TS/Kotlin/Dart) rely on host GC and ignore `drop_local` | Configurable `initialPages`..`maxPages` (default max `64 MiB`), shrink watermarks enforced (`low < high`) | No (language rules enforce a strictly acyclic L2 graph, ban L2 closure cycles, and forbid L3 handles inside L2) |
| **L3** | **Per-Island Arena / Slab** | Island-local mutable `class` instances (visible only inside one island; cross-island transfer forbidden), working allocations, and bounded `EdgeQueue` payload buffers | Independent contiguous Generational Arena / Slab pages per island | VM stack and island state hold only 64-bit generational handles `(index: u32, gen: u32)`; reclaimed in O(1) bulk on island `despawn` or reset | `maxIslandPages` per island (default `256`); `DEFAULT_MAX_QUEUE_BYTES = 4 MiB` per edge | No (naturally immune to intra-island reference cycles and borrow conflicts) |

### 2.1 L1: Tagged Value (Zero Heap Allocation)

- Registers and operand stack slots are encoded as compact Tagged Values:
  - Small scalars, booleans, `Unit`, and payloadless `enum` variants are stored inline with zero heap allocation.
  - Small `Option<T>` and `Result<T, E>` values (whose payloads fit inline within the slot width) are discriminated by tag bits without boxing.
  - `FlowFrame` spill slots and `DeferStack` handles stay bound to the active frame budget (`maxFrameBytes = 256 KiB` per active flow) and are released deterministically when the frame exits.
  - References to L2 carry a `HeapRef` (encoded from `pageId` and in-page `offset`); references to L3 carry a 64-bit generational handle `(index: u32, gen: u32)`.

### 2.2 L2: Fixed-Slot Size-Class Slab, Whole-Span `LargePage`, and Static Nested Mutability Elimination

- **Strict Ban on L3 Handles Inside L2**: L2 objects may reference only other L2 objects or inline L1 values. **Storing an L3 Arena handle inside any L2 object is strictly forbidden** (mutable `class` instances may live only in island state, local variables, or fields of another L3 instance). This keeps the L2 reference graph a strict DAG for its entire lifetime.
- **Pre-`freeze()` Mutable Builders on L2**: Local mutable builder containers (`MutArray<T>` and `MutMap<K, V>`) are allocated on L2 before `freeze()`, governed by the same L2 page quotas, exact RC rules, and static acyclicity checks. Escaping closures cannot be stored inside L2 mutable containers (`MutArray`, `MutMap`, or island `state` collections).
- **8-Byte Aligned Object Header**: Every object in the L2 paged heap carries a fixed 8-byte aligned header prefix (for `LargePage` objects, the page table entry additionally records `byteLen: u64`):
  - `typeTag: u16`: canonical type or container kind identifier.
  - `sizeClass: u8`: assigned fixed size class (`LARGE` sentinel for whole-span large objects).
  - `flags: u8`: `shared` copy-on-write bit (`SHARED`), frozen state bit, and external-view / read-only markers.
  - `refCount: u32`: Perceus-style exact reference count, maintained on the BeepVM private paged linear heap only.
- **Saturating `refCount` Semantics**: `refCount` saturates at `0xFFFFFFFF`. Once an object reaches `0xFFFFFFFF`, it becomes a sticky immortal object for which both `incRef` and `decRef` are no-ops, preventing wraparound and use-after-free under extreme fan-out sharing.
- **Deterministic Release and VM Trap / `BeepPanic` Reclamation**: The compiler emits scope-exit `DROP` / frame-cleanup instructions (`0x25 drop_local`) in `.bbc` bytecode. On the BeepVM private paged linear heap, `drop_local` executes an exact RC decrement (unless saturated at `0xFFFFFFFF`); when `refCount` reaches `0`, the slot is reclaimed immediately and the page's `liveObjects` counter is decremented. When a **VM Trap** occurs (such as `BeepPanic` or `VM_FUEL_EXHAUSTED`), BeepVM:
  1. Walks each active stack frame's Scope Liveness Map in reverse order to release all live L2 references held by that call stack.
  2. Discards all uncommitted transactions and outbox entries for the trapped execution.
  3. Terminates only the offending VM instance (for untrusted plugin VM instances, directly reclaiming all L2/L3 pages in O(1)) without affecting sibling VM instances or the host process.
  GC host targets (TS/Kotlin/Dart) rely on the host GC to reclaim managed objects and ignore `drop_local`.
- **CoW In-Place Updates and Static Nested Mutability Check**: At compile time, the compiler runs a **static nested mutability check** (`containsCowContainer` flag). Purely immutable records skip child-field traversal, eliminating O(N) recursive scans during `CowArray.markShared()`. Before cross-island sending or snapshotting, BeepVM performs only an O(1) flag write setting `shared = 1`.

#### 2.2.1 `mimalloc` (MIT)-Inspired L2 Slab Allocator Mechanics

BeepVM adopts the core single-threaded data-layout ideas from `mimalloc` (MIT) inside its pure-Boring 64 KiB paged linear heap while preserving every invariant above (8-byte object header, saturating `refCount = 0xFFFFFFFF`, 32-bit `>>>` Slab bitmap for double-free and bounds safety, iterative worklist `decRef`, L3 `(index, gen)` Arena, and strict no L3-in-L2):

- **Page-Sharded Size-Class Intrusive Free-Lists**: Each 64 KiB Slab page serves a single fixed size class. When a slot is freed, BeepVM writes a 4-byte intrusive next-slot index directly into the free payload (zero host-side list-node allocation) for O(1) pop and push, paired with the 32-bit `>>>` occupancy bitmap (`allocBitmap`) for O(1) double-free and alignment validation.
- **Dual `free` / `local_free` Lists with Deferred Collection**: Allocations pop from the hot `free` list head. Deallocations push onto `local_free` without mutating `free`. When `free` empties, BeepVM swaps `free` with `local_free` in O(1) and checks `liveObjects == 0` (`used == 0`) to evaluate hysteresis page retirement. This mirrors `mimalloc` deferred freeing and avoids hot-loop page-queue thrashing during Perceus iterative worklist `decRef` bursts.
- **Direct `pageIdx = heapRef >>> 16` O(1) Page Metadata Lookup**: Fixed 64 KiB page alignment lets BeepVM decode the page table index directly from the compact 32-bit `HeapRef` via `pageIdx = heapRef >>> pageShift` (`heapRef >>> 16` at the default 64 KiB `pageSize`) and index directly into page headers (`sizeClass`, `liveObjects`/`used`, `freeHead`, `localFreeHead`, page-queue links) with zero hash lookup.
- **Geometric Size-Class Progression and `LargePage` Fast Path**: Small objects round up along a `mimalloc`-style low-internal-fragmentation geometric size-class progression (each class stepping up by a bounded fraction so internal waste stays small without exploding the class table). Requests exceeding the slab cutoff (`> pageSize / 2`, or a tighter `<= 16 KiB` slab ceiling when configured) bypass slab pages and route directly to the contiguous whole/multi-page `LargePage` fast path.
- **Explicit Scope Boundary vs. C `mimalloc`**: Because BeepVM executes single-threaded islands in pure Boring across five targets, it intentionally **omits** OS virtual-memory calls (`mmap`/`VirtualAlloc`), thread-local storage (TLS), and cross-thread atomic `xthread_free` CAS queues. Separately, compiled `brbr-rust` host binaries may optionally configure the Rust `mimalloc` crate as `#[global_allocator]` independently of BeepVM's internal linear heap.

### 2.3 L3: Per-Island Generational Arena / Slab

- All mutable `class` instances belonging to an island are allocated inside that island's private Arena page set. They are never mixed with L2 pages and never shared across islands.
- **64-Bit Generational Handle**:
  - `index: u32`: slot index into the island's Slab slot table (which maps to the underlying `(pageIdx, offset, generation)` tuple).
  - `gen: u32`: slot generation counter, incremented monotonically each time a slot is recycled or an arena is reclaimed. Every handle dereference calls `checkArenaHandle(index, gen)`, verifying `index < slots.length` and `slot.gen == handle.gen`. Forged, out-of-bounds, or stale handles immediately trap with `VM_STALE_ARENA_HANDLE`, preventing dangling access and Rust `RefCell` borrow conflicts.
- **Cycle Isolation and O(1) Bulk Reclamation**: Even when mutable `class` instances form arbitrary reference cycles inside a single island, those cycles cannot leak into the L2 graph. On island `despawn`, fatal VM Trap (`BeepPanic`), or reset, all Arena pages owned by that island are reclaimed in O(1) bulk.
- **Bounded `EdgeQueue` Payload Buffers**: Cross-island `EdgeQueue` payload buffers are accounted against explicit queue quotas (`DEFAULT_MAX_QUEUE_BYTES = 4 MiB` per edge) so queued messages cannot bypass memory limits.

---

## 3. Configurable `pageSize` and Sandbox Quota Parameters

### 3.1 `VmMemoryConfig`

The host supplies `VmMemoryConfig` when instantiating a BeepVM instance:

| Field | Type | Constraint | Default | Description |
| --- | --- | --- | --- | --- |
| `pageSize` | `Int` | Power of 2, range `16 KiB`..`1 MiB` | `65536` (`64 KiB`) | Byte capacity of a single page; determines in-page offset bit width |
| `initialPages` | `Int` | `>= 1` and `<= maxPages` | `4` | Initial pages pre-allocated at startup |
| `maxPages` | `Int` | `>= initialPages` | `1024` | Maximum total pages permitted (sum of L2 pages and all island L3 pages) |
| `maxIslandPages` | `Int` | `>= 1` and `<= maxPages` | `256` | Maximum L3 Arena page quota per island, preventing single-island page exhaustion DoS |
| `maxMemoryBytes` | `Int64` | `>= pageSize * initialPages` | `67108864` (`64 MiB`) | Hard memory byte cap; effective ceiling is `min(maxMemoryBytes, maxPages * pageSize)` |
| `maxCallDepth` | `Int` | `>= 16` | `1024` | Maximum VM call stack frame depth; overflow traps with `VM_STACK_OVERFLOW` |
| `maxCompiledBytes` | `Int64` | `>= 65536` | `16777216` (`16 MiB`) | Total byte limit for `.bbc -> Flat VM Bytecode` lowering output, preventing bytecode-expansion DoS |
| `shrinkHighWatermark` | `Float` | `0.0 <= low < high <= 1.0` | `0.70` | Free-page ratio threshold above which hysteresis shrink begins |
| `shrinkLowWatermark` | `Float` | `0.0 <= low < high <= 1.0` | `0.25` | Shrink target: return excess free pages to the host until the free-page ratio approaches this value |
| `shrinkIdleTicks` | `Int` | `>= 1` | `8` | Consecutive ticks meeting the idle condition before returning pages, avoiding transient thrashing |
| `minRetainedPages` | `Int` | `>= 0` and `<= initialPages` | `2` | Minimum resident free buffer pages retained on shrink to avoid repeated cold-start host allocations |

Companion default bounds enforced alongside `VmMemoryConfig`:
- `maxFrameBytes = 256 KiB` per active flow frame.
- `DEFAULT_MAX_QUEUE_BYTES = 4 MiB` per cross-island `EdgeQueue` edge.

### 3.2 Dynamic Page Address Encoding (Dual-Width `HeapRef` Specification)

In-page address encoding is derived automatically from `pageSize`, computing the bit shift and mask once during initialization:

- `pageShift = log2(pageSize)` (for example, `pageSize = 65536` yields `pageShift = 16`; `pageSize = 16384` yields `pageShift = 14`; `pageSize = 1048576` yields `pageShift = 20`).
- `pageMask = pageSize - 1` (for example, `0xFFFF` for `64 KiB` pages).
- **Compact 32-Bit Mode (`maxMemoryBytes <= 4 GiB`)**: Requires `pageId < 2^(32 - pageShift)` and `offset < pageSize`. Any L2 object reference `HeapRef` (`addr: u32`) encodes and decodes as:
  - `addr = (pageId << pageShift) | offset`
  - `pageId = addr >>> pageShift`
  - `offset = addr & pageMask`
- **Extended 64-Bit Mode (`maxMemoryBytes > 4 GiB`)**: `HeapRef` widens to a 64-bit composite value with `pageId: u32` in the upper 32 bits and `offset: u32` in the lower 32 bits.
- If `pageSize` is not a power of 2, falls outside `[16 KiB, 1 MiB]`, or compact 32-bit mode encounters an out-of-range `pageId` or `offset`, VM initialization or allocation rejects immediately with a deterministic error.

---

## 4. Dynamic Page Growth and Shrink

### 4.1 Dynamic Growth (Grow)

L2 strictly separates two non-overlapping allocation strategies:

1. **Small-Object Fixed-Slot Slab Allocation (Size-Class Slab)**: When total object size (including header) is `<= pageSize / 2`, the request rounds up to a fixed size class (`slotSize`) and pops a slot in O(1) from the **fixed-slot free list + occupancy bitmap (Slot Bitmap)** of a non-full page in the matching `PageClass`. Production BeepVM does not split variable-length intervals or coalesce neighbors (the TypeScript semantic prototype `VmPagedHeap` uses an equivalent contiguous free-interval table `freeInPage` strictly to verify page-quota, watermark, and arena invariants). If no slot is available, a page is pulled from the Free Page Pool and initialized with `slotSize` and a cleared bitmap; if the Free Page Pool is empty, a new page is requested from the host and attached to the Page Table.
2. **Large-Object Whole-Span Allocation (`LargePage` Span Addressing)**: When total object size is `> pageSize / 2`, an overflow fast-reject runs first: **check `bytes > maxMemoryBytes` directly before computing `Math.ceil(bytes / pageSize) * pageSize`** so oversized requests cannot overflow rounding arithmetic or trigger wasted work. Once accepted, BeepVM allocates a contiguous dedicated span (`LargePage`) without displacing small-object Slab pages. Its equivalent page count `spanPages = ceil(objectBytes / pageSize)` counts against `maxPages` and `maxMemoryBytes` (and against `maxIslandPages` when belonging to an island Arena). The `HeapRef` for any multi-page span always encodes the **first page `pageId` with `offset = 0`**. The first page table entry stores `spanPages: u32` and the valid byte length **`byteLen: u64`** (compatible with extended 64-bit mode), and all subsequent contiguous page table entries are marked `CONTINUATION`. All byte accesses inside the object bounds-check against the contiguous `LargePage` buffer and `byteLen`, **never indexing sub-offsets through `HeapRef.offset`**.
3. **Hard Quota Failure Semantics**: When a requested allocation would exceed `maxPages`, `maxIslandPages`, or `maxMemoryBytes`:
   - The VM never crashes the host process and never falls back to unbounded allocation.
   - It immediately returns a deterministic `VmMemoryLimitError { requestedBytes, currentBytes, limitBytes, pageSize, region }` (`VM_MEMORY_LIMIT`) before touching backing arrays.
   - Inside an island context, `VmMemoryLimitError` translates into a recoverable `$fault`, rolling back the current uncommitted slice or transaction, or allowing the supervisor to `despawn` and restart the island.

### 4.2 Dynamic Shrink (Shrink) and Hysteresis Watermarks

1. **Fixed-Slot Release and Double-Free Validation**: Each Slab page maintains `liveObjects: u32`, `slotSize: u32`, and an occupancy bitmap `allocBitmap`. Allocation sets the slot bit to `1` and increments `liveObjects`. Release (`freeSlotInPage(pageId, offset)`) checks `offset % slotSize == 0` and `allocBitmap[slotIdx] == 1`; if the bit is `0` or `offset` is misaligned, it immediately raises a deterministic double-free or invalid-offset error. Otherwise, it clears the bit, pushes the slot onto the in-page O(1) free list, and decrements `liveObjects`. `LargePage` spans support whole-span release only.
2. **Suspended Frame and Message Queue Quotas**: Suspended `FlowFrame` state machines and cross-island `EdgeQueue` message queues enforce explicit byte and frame-count quotas so suspended frames and queued messages cannot bypass VM memory ceilings.
3. **Returning Empty Pages to the Pool**: When a Slab page reaches `liveObjects == 0`, it is unlinked from its active Size-Class list, its bitmap and metadata are cleared, and it is pushed onto the Free Page Pool. Released `LargePage` spans are returned directly to the host allocator and are never retained in the Free Page Pool.
4. **Hysteresis Shrink Trigger**: Pages are returned to the host only when all three conditions hold simultaneously:
   - Total held pages satisfy `totalPages > minRetainedPages`.
   - The free-page ratio satisfies `freePages / totalPages >= shrinkHighWatermark` (with `0.0 <= shrinkLowWatermark < shrinkHighWatermark <= 1.0`).
   - That condition has held continuously for `shrinkIdleTicks` consecutive ticks (preventing page-table oscillation during bursty allocation/deallocation).
5. **Shrink Target**: Backing buffer references for excess pages at the tail of the Free Page Pool are cleared in LIFO order to return them to the host allocator until `freePages / totalPages <= shrinkLowWatermark` or `totalPages == minRetainedPages`.
6. **Island Bulk Reclamation**: On island `despawn` or reset, all private L3 Arena pages owned by that island are detached and returned to the Free Page Pool (triggering hysteresis evaluation) in O(1) page-table operations.

---

## 5. Pure Boring Five-Target Backing Page Carriers and `.bbc` Integration

### 5.1 Unified Backing Page Carriers (Zero `unsafe`)

Each backing page is modeled in Boring as a unified byte/typed-buffer carrier that compiles to bounds-checked native arrays or buffers on every target:

| Target Platform | Backing Page Carrier Mapping | Notes |
| --- | --- | --- |
| TypeScript | `Uint8Array` / `Int32Array` / `DataView` | Direct linear byte-buffer access, avoiding JS object-graph GC pressure |
| Kotlin | `ByteArray` / `IntArray` (JVM `ByteBuffer` view) | Unboxed compact arrays; clearing the page reference releases backing memory |
| Rust | `Vec<u8>` / `Vec<i32>` | Safe slice indexing only; zero `unsafe`, zero raw pointers |
| Swift | `final class Page { var bytes: [UInt8] }` | Reference wrapper around a contiguous array, preventing accidental CoW whole-page copies on value-type passing and using zero unsafe pointers |
| Dart | `Uint8List` / `Int32List` | Contiguous typed lists with zero boxing overhead |

### 5.2 Host-Interop Large Buffers (Zero-Copy Handle Table)

- Large binary buffers provided by the host or shared zero-copy across `@host` boundaries (such as audio frames, glyph tables, or raw `.bbc` file bytes) are not copied into the L2 paged heap. They are registered in the VM-side **External Handle Table**.
- The VM stack and objects hold only a lightweight `ExternalBufHandle` (index plus read-only/length metadata), paired with static non-escaping parameter constraints on `ReadOnlySlice<T>` / `BytesView` so host views cannot escape into island fields or survive across suspension points.
- The backing storage lifetime of an external handle is owned by the host and excluded from the VM's private `maxPages` quota (the host may configure a separate external byte quota).

### 5.3 `.bbc` Bytecode Coordination Requirements

To support deterministic L2 RC/CoW and L3 generational handle safety, `.bbc` output emitted from unified `bir.IrProgram` (`packages/bir/`) via `BirToBbc` and loaded by `BbcReader` (the `BODY` segment, see [`bbc-binary.md`](bbc-binary.md)) cooperates through the following runtime instructions and scope metadata:

1. **Deterministic Scope `DROP`**: Every local scope and branch exit (including early `return`, error propagation `?`, and `flow` cancellation cleanup paths) emits an exact `DROP <local_slot>` (`0x25 drop_local`) instruction. Slots whose ownership was already moved out on the tail path omit `DROP`.
2. **`flow fn` Suspension Ownership Handoff and `Frame Liveness Map`**:
   - At `await` / `checkpoint` suspension points, `drop_local` is emitted only for locals that are dead **before** the suspension point.
   - Locals remaining live **across** the suspension point are moved into the heap-allocated `FlowFrame` state machine structure. Their stack slots are marked as handed off, and **the suspend path must never emit `drop_local` for handed-off slots** (preventing premature free or double free).
   - When a `FlowFrame` enters a terminal state (`Done`, `Err`, or `Cancel`), it first runs the lexical-block `defer` stack in LIFO order, then deterministically releases all remaining live fields according to the state-indexed **`Frame Liveness Map`**.
3. **Stack Frame Unwinding and VM Trap Cleanup**: When a normal call frame unwinds due to a recoverable error, `Cancel`, or a VM Trap (`BeepPanic`), BeepVM releases live L2 references in reverse order using the frame's Scope Liveness Map, discards uncommitted transactions and outbox entries, and terminates only the offending VM instance (for untrusted plugins, reclaiming all pages in bulk) with zero leaks and zero double frees.
4. **Generational Handle Validation**: L3 `class` field load and store instructions validate slot validity via `(index, gen)`. After island `despawn`, any access through a stale handle is deterministically intercepted with `VM_STALE_ARENA_HANDLE`.
5. **CoW Hint Bits**: The compiler annotates exclusive local builders (`MutArray` / `MutMap`) and read-only views (`nonEscapingView`) in the `ownership` summary so the VM skips redundant refcount operations and buffer copies when `refCount == 1` or inside a local build phase.

### 5.4 Sandbox Hardening: Acyclic Closures, HashDoS Seed, Metering, and Host Isolation

Every untrusted `.bbc` plugin executes under a `VmSandboxMeter` enforcing the following rules:

- **Static Closure-Cycle Ban and Acyclic Recursive Closures**: Direct and mutually recursive closure captures are rejected at compile time. Self- and mutually-recursive closures reference static `fnIdx` entries in the immutable code segment; they do not capture their own heap environment pointer. Escaping closures cannot be stored inside L2 mutable containers (`MutArray`, `MutMap`, or island `state` collections), preserving the acyclic L2 Perceus RC invariant with zero cycle collector required.
- **CPU Fuel (`vmFuel`) and Linear Builtin Metering**: Every backward branch, function call, and host call decrements `vmFuel`. Every linear-work builtin (`str.concat`, `decode`, `encode`, `Array.sort`, `Bytes.copy`, and similar operations) charges `ceil(workUnits / unitScale)` against `vmFuel` before executing work. Reaching `0` suspends or traps with `VM_FUEL_EXHAUSTED`.
- **Native Epoch (`nativeEpoch`)**: Host-side cancellation checks a monotonic epoch counter so long-running host callbacks abort promptly.
- **Exact Memory Metering (`chargeAlloc(bytes)`)**: Every L1, L2, and L3 allocation and every `EdgeQueue` enqueue charges exact payload bytes, accounting for `Bytes`/`Buf` backing lengths, a bounded nesting depth of `64`, and a bounded node count of `10_000`.
- **HashDoS Protection**: `Map` and `Set` inside BeepVM use SipHash-2-4 keyed with a per-VM-instance CSPRNG 128-bit random seed (or a deterministic seed during replay tests) so untrusted `.bbc` plugins cannot trigger offline O(N^2) hash-collision DoS.
- **Host Isolation**: Untrusted `.bbc` modules receive only capabilities explicitly wired into their host sandbox instantiation. `CAP_PURE_HOST` declarations are rejected at load time, and any `panic` (`BeepPanic`) discards uncommitted transactions and outbox entries and terminates only the offending VM instance.

# Beep 1.0 Implementation Plan (Exhaustive Atomic Work-Unit Edition)

> **Status**: Normative implementation plan (single unified language; zero multi-stage roadmap splits, zero versioned deferrals).
> **Companion Specs**: [`index.md`](index.md), [`language-spec.md`](language-spec.md), [`bbc-binary.md`](bbc-binary.md), [`vm-memory.md`](vm-memory.md), [`lowering-boundary.md`](lowering-boundary.md).
> **Implementation Language**: **Boring** (`std.Result<T, E>`, `haxe.crypto.Sha256`, `std.Fs`, `haxe.io.Bytes` / `BytesInput`, `std.HashMap`, strict `Intercept.hx` compliance; zero `throw`, `try`, or `catch` for recoverable errors; `.unwrap()` and `.expect("...")` permanently banned).

---

## 1. Unified Architecture & Data Flow

```text
  .beep source files
        |
        v
  [1] Beep Lexer & Parser (packages/beep/src/beep/{Lexer,Ast,Parser}.hx)
      - Produces Beep AST (exact spans, declOrder, turbofish ::<>, 5-rule semicolon-free EBNF)
        |
        v
  [2] Beep Standalone Typer (in Boring)
      - Type inference & coherence (orphan rule, dyn object safety, @structuralDerive)
      - Pure closed TypeVmEvaluator (zero beep.Vm / beep.BbcWriter imports; fuel/depth/cache
        bounded, DAG-memoized preBake, 7 combinators; evalComptimeFnToLiteral bridge
        isolated in WU-38 after VmExec exists)
      - Static ownership / Perceus RC analysis, inout 5-rule exclusivity, cycle-free
        L2/L3 & record/closure checks, containsCowContainer, DeferStack / FlowFrame liveness
        (reusing pure bir.analysis.* algorithms extracted from packages/brbr/src/brbr/targets/rust/)
      - Emits unified bir.IrProgram (packages/bir/, extended with Beep VM
        lifecycle/memory/flow metadata)
        |
        +---------------------------------------------------------+
        v                                                         v
  [3A] Native 5-Target Codegen (packages/brbr/)            [3B] BeepVM Runtime (in Boring)
  - packages/brbr/src/brbr/targets/                        - BirToBbc emits single-version
    {ts,kotlin,rust,swift,dart}/ consumes                    .bbc (BBBC, formatVersion = 1)
    bir.IrProgram directly                                   from bir.IrProgram
  - Strips/ignores VM-only lifecycle annotations           - BbcReader validates & loads .bbc
    where GC/native ownership applies                        (ignores META.typeFns, rejects
  - DATA (0x0005) chunked loaders (avoid JVM <clinit>)       untrusted CAP_PURE_HOST)
                                                           - Lowers .bbc -> Flat VM Bytecode on
                                                             unboxed L1 parallel-array slots +
                                                             L2/L3 64 KiB paged linear memory,
                                                             SipHash-2-4, vmFuel / nativeEpoch
```

### 1.1 Four Hard Architectural Boundaries

1. **Unified `bir.IrProgram` (`packages/bir/`) Typed IR Boundary**: `packages/typer/` (Boring Typer for Haxe source) and the Beep Standalone Typer (for Beep source) both emit `bir.IrProgram` (`packages/bir/src/bir/{IrModule,IrTypes,IrAst,IrQueries,BirCodec,BirVerify}.hx`). Shared liveness/borrow/ownership-summary algorithms live in pure `bir.analysis.*` with zero reverse imports into `packages/brbr/`. Native backends (`packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/`) consume `bir.IrProgram` directly and strip/ignore VM-only lifecycle annotations (`drop_local` / `move_local`) where host GC or native ownership applies.
2. **Two-Tier Equivalence & BeepVM Sandbox Boundary**: Pure-value computation, ADTs, numeric semantics (`v1 mixed`, `CORE-MATH <= 0.5 ULP`, no FMA), `std.decimal`, `Result<T, E>`, and `@codec` maintain strict equivalence across all 6 targets (BeepVM + TS/Kotlin/Rust/Swift/Dart). Deterministic `vmFuel`, L3 island Generational Arena bulk reclamation, and untrusted `.bbc` plugin isolation (every `panic` -> VM Trap; `META.typeFns` ignored / `executeTypeFns = false`; `CAP_PURE_HOST` rejected) are BeepVM-exclusive capabilities.
3. **Single-Version `.bbc` Container & Constant-Pool Isolation**: `formatVersion = 1`, 12-byte Header (`"BBBC"`), 16-byte Section Directory entries (`0x0001 META`, `0x0002 POOL`, `0x0003 BODY`, `0x0004 SMAP`, `0x0005 DATA`, `0x0100+ EXT_*`), **46 native opcodes (`0x01`–`0x2E`)**. `POOL (0x0002)` stores only interface-grade strings, canonical types, and public span references (participating in `signatureHash`, 16 bytes / 32 lowercase hex chars). Body string literals, decimal strings, and body bytes live exclusively in `BODY.ConstPool` (participating only in `bodyHash` and `contentHash`). Note: `TypeVm` structural record hashes use `SynRecord_<16-hex>` (8 bytes / 16 hex), strictly distinct from `.bbc` `signatureHash` (16 bytes / 32 hex).
4. **Single-File Modules & Intra-Package Cycles**: `1 file = 1 module`. Mutual `import` is permitted only within the same package. Cross-package dependencies and the `const` compile-time initialization graph are strict DAGs.

### 1.2 Verified Ground-Truth Baseline Gaps (Must Be Closed by WUs Below)

| Area | Current Repo State (Verified) | Spec Requirement | Closing WUs |
| --- | --- | --- | --- |
| `BbcWriter.hx` opcodes (`BbcWriter.hx:165-221`) | Defines **58 opcodes** (`0x01`–`0x3A`) including `OP_NOP = 0x01`, `OP_FMA = 0x25`, `0x2E = OP_FLOW_AWAIT`, `0x2F = OP_FLOW_CHECKPOINT`, `0x30 = OP_PORT_EMIT`, `0x31 = OP_PANIC`, `0x32 = OP_HOST_CALL`, `0x33 = OP_BRANCH_TRUE`, `0x34 = OP_BRANCH_FALSE`, `0x35..0x39 = OP_FLOW_{BEGIN,END,SPAWN,CANCEL,JOIN}`, `0x3A = OP_CONST_FN` directly from `Ast.ModuleDecl` | Single canonical **46 opcodes (`0x01`–`0x2E`)** from `bir.IrProgram` with `0x25 = drop_local` and zero FMA contraction | `WU-20`, `WU-21` |
| `BbcReader.hx` validation | Imports `std.HashMap` (`BbcReader.hx:252` `new HashMap<Int, Bool>()`); verify all targets handle `HashMap` key types cleanly + `readU32LE` bit-31 safety + strict `fatal: true` UTF-8 / `DATA` / `EXT_*` / bounds hardening | Full decoder hardening (`maxSections = 64`, `maxTlvDepth = 128`, zero padding, strict `fatal: true` UTF-8, null-prototype maps, `BODY.ConstPool` bounds, untrusted plugin gate) | `WU-01`, `WU-23` |
| `TypeVm.hx` isolation & bugs | Potential `TypeVm` ↔ `Vm.hx`/`BbcWriter.hx` cycle; `TypeVm.hx:647` already computes `var memoKey = name + "(" + argKeys.join(",") + ")@" + ctx.currentModule;`, but `evalAlias` (`TypeVm.hx:633`, `var aliasMod` at line `666`, lines `663-669`) computes `aliasMod` without switching/enforcing defining-module visibility context and `memoKey` should include explicit `visibilityContext` when caller vs defining-module visibility differs; `fields()` external-record-via-alias `PRIVATE_FIELD_VIOLATION` bypass (`recordOriginModule` at `TypeVm.hx:497`, `isExternalRecordAccess` at `TypeVm.hx:541`, `fields()` `PRIVATE_FIELD_VIOLATION` at `TypeVm.hx:1084, 1090-1091`); `checkRecordCycles` (`TypeVm.hx:1436`) and `addDirectRefIfNullary` (`TypeVm.hx:1455`) parameterized/generic ref gaps | Split into pure closed `TypeVmEvaluator` (zero `Vm`/`BbcWriter` imports) + isolated `evalComptimeFnToLiteral` sandbox bridge after `VmExec` | `WU-17`, `WU-38` |
| `Vm.hx` runtime (870 lines) | Uses host-heap `VmValue` enums (`VRecord`, `VArray`, `VArenaHandle`) and `Array<VmValue>` locals in place of unboxed L1 slots & 64 KiB paged linear memory | Unboxed L1 parallel-array slots + flat integer switch dispatch + L2/L3 paged linear memory (`65536`B default page, 8B header, saturating `refCount: u32 = 0xFFFFFFFF`, `>>>` bitmap shifts, iterative `decRef`, Size-Class Slab + `LargePage`, hysteresis shrink, `(index: u32, gen: u32)` L3 Arena, SipHash-2-4, `vmFuel`) | `WU-24`–`WU-43` |
| Beep Standalone Typer | Missing (`BbcWriter.hx` currently lowers untyped `Ast.ModuleDecl` directly) | Full standalone Typer reusing pure `bir.analysis.*` modules and emitting `bir.IrProgram` (sync lowering decoupled from async lowering) | `WU-05`–`WU-19` |
| `brbr` 5-target lowering | `packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/` consumes Haxe-origin `bir.IrProgram` only | Consumes Beep-origin `bir.IrProgram`, strips VM-only lifecycle ops, implements `DATA (0x0005)` chunked loaders, and passes compile + **actual execution** on all 5 native targets | `WU-44`–`WU-48` |
| Trywrite execution | 48 `.beep` files exist under `packages/beep/trywrites/` | Full **48/48** executed on BeepVM + 5 native targets (15 sync decoupled from 33 async; `<= 8` trywrites per WU; `Main.hx` exits non-zero on parse-only fallback) | `WU-49`–`WU-55` |

---

## 2. Anti-Sandbagging Execution Protocol (MANDATORY FOR ALL WORK UNITS)

### 2.1 Why Large Tasks Trigger Model Sandbagging

When an implementation task spans multiple subsystems or thousands of lines at once, LLM agents reliably degrade into five failure modes: (1) skipping intermediate pipeline stages (lowering raw `Ast` straight to bytecode without a `Typer`), (2) emitting `OP_NOP`, no-op handlers, or stubbed return values hidden behind passing smoke tests, (3) verifying only `driver.js gen` or parse-only round-trips while claiming execution succeeded, (4) working around upstream compiler/backend bugs inside application code (`packages/beep/src/`), and (5) silently shrinking test denominators or deferring hard edge cases under soft labels.

Every Work Unit (`WU-01` through `WU-56`) eliminates these failure modes mechanically through six non-negotiable rules:

### 2.2 Strict Scope Cap
- Each WU modifies **1–3 focused source files** OR implements **4–8 closely related opcodes / rules** (every opcode WU implements `<= 8` opcodes; every trywrite batch runs `6–8` trywrites).
- A WU must be completable, testable, and auditable in a single focused session without exceeding context limits.
- Never bundle multiple subsystem tracks into one WU commit or skip an upstream prerequisite WU.

### 2.3 Zero-Stub / Zero-NOP / Zero-Workaround Policy
- **Forbidden tokens inside production code**: `OP_NOP`, unpatched dummy jumps (`target = 0`), `// stub`, `// TODO`, `// FIXME`, `throw`, `try`, `catch` (for recoverable errors), `.unwrap()`, `.expect(`.
- **Fix-the-Compiler-First**: If a Beep source file exposes a bug in `packages/typer/`, `packages/bir/`, or `packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/`, fix the root cause in that compiler/backend package directly. Never distort `packages/beep/src/` (e.g., wrapping natural fields in `Array<T>`, renaming `gen`/`ty`/`init`, or adding dummy locals) to dodge a backend bug.
- **Zero-`unsafe` & Zero-Tracing-GC**: BeepVM uses Boring typed byte arrays only (`Uint8Array`, `ByteArray`, `Vec<u8>`, `final class Page { var bytes: [UInt8] }`, `Uint8List`).

### 2.4 Mandatory Dual-Test Rule
- Every WU must include **both**:
  1. **Positive tests**: exercising the real happy path and boundary values (min/max integers, empty arrays, `0` and `pageSize / 2` allocations, full combinator chains, real `.bbc` round-trips).
  2. **Negative / rejection tests**: asserting the exact deterministic error code/variant on invalid input (invalid UTF-8, truncated/overlapping `.bbc` sections, non-zero padding, overflow panic, stale Arena handle, `inout` aliasing, L3-in-L2 cycle, `OP_FIELD_SET` / `0x0E` on immutable record, untrusted `CAP_PURE_HOST`, `META.typeFns` non-execution).

### 2.5 Mandatory Mechanical Exit Gate
- Every WU ends with concrete shell commands run inside `nix develop --command ...`:
  - Anti-stub `grep` check returning `0` matches on the WU's touched files.
  - Unit/assertion test suite printing exact `PASS/TOTAL` counts (no omitted cases).
  - Native downstream compiler AND **actual binary/runtime execution** check where applicable: `tsc --strict` + Node run, `kotlinc` + JVM run, `cargo check --offline` + binary run, `swiftc` + binary run, `dart analyze` + Dart VM run.
  - `Main.hx` harness MUST exit non-zero if any trywrite falls back to parse-only mode.
  - Honest two-bucket status reporting: separate **(A) Real unfinished defects / failing checks** from **(B) Verified external tool/platform boundaries**. Never count parse/serialize round-trips as VM execution.

### 2.6 Single Unified Beep Invariant & Execution Discipline
- All 56 WUs form a single **dependency DAG** toward one complete, self-consistent Beep language. Zero roadmap splitting, zero deferrals of concurrency (`island`/`flow`) or `TypeVm` to later milestones.
- Sync execution WUs (`WU-01`–`WU-18`, `WU-20`–`WU-40`, `WU-44`–`WU-50`) have **zero dependencies** on async-only WUs (`WU-19`, `WU-41`–`WU-43`, `WU-51`–`WU-55`) (dependency hygiene only; this is not a version or stage split).
- Execute authorized WUs autonomously in sequence/parallel batches without stopping mid-way to ask permission for in-scope continuation.

### 2.7 Mandatory Independent Post-WU QC Gate
- After **EVERY** implementation WU / subagent completes, a **separate, independent read-only QC subagent** MUST audit:
  1. **`git diff` & implementation quality**: scope cap respected, zero dead code, zero stubs/NOPs/TODOs, zero `.unwrap()`/`.expect()`/recoverable `throw`/`try`/`catch`.
  2. **Architectural boundaries**: zero circular imports (specifically `TypeVm.hx` ↔ `Vm.hx`/`BbcWriter.hx`), `vm0` isolation (`executeTypeFns = false`, zero `CAP_PURE_HOST` on `TypeVm` bridge), pure `bir.analysis.*` with zero reverse imports into `packages/brbr/`.
  3. **Performance characteristics**: unboxed L1 parallel-array slots (no heap-boxed `Array<VmValue>`), flat integer opcode switch dispatch (no per-instruction closure allocation), no `O(N^2)` traps, iterative worklist `decRef` (no host-stack recursion), unsigned `>>>` shifts on 32-bit `Int` bitmaps, compact 32-bit `HeapRef` hot path.
  4. **Actual test execution**: positive + negative assertions ran and passed with exact `PASS/TOTAL` denominators, plus native downstream compilers & runtime executions where applicable.
- **Blocking Rule**: Any **P0 or P1** QC finding **blocks commit** and MUST be fixed and re-verified by the independent QC subagent before marking the WU complete.

---

## 3. Complete Dependency-Ordered Work Unit Catalog (`WU-01` – `WU-56`)

Every Work Unit below is organized by **Subsystem Track** (strict topological dependency DAG) and specifies all 6 mandatory fields: **(1) ID, Title & Dependencies**, **(2) Target Files & Exact Symbols**, **(3) Exact Implementation Spec**, **(4) Forbidden Shortcuts**, **(5) Required Positive & Negative Tests**, and **(6) Mechanical Exit Gate**.

---

### Track A: Build Hygiene & `bir.IrProgram` Foundation (`WU-01` – `WU-04`)

#### `WU-01`: `BbcReader.hx` Baseline `std.HashMap`, `readU32LE` Bit-31 & Bounds Audit
- **Depends on**: None (root WU)
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/BbcReader.hx` (`seenIds` at line 252, `readU16LE`, `readU32LE`, section directory loop)
  - `packages/beep/src/beep/BbcAssertTest.hx`
- **Exact Implementation Spec**:
  - Audit and verify `seenIds = new HashMap<Int, Bool>()` (`std.HashMap`, `BbcReader.hx:252`) compiles cleanly and behaves identically across TS/Kotlin/Rust/Swift/Dart (confirming no accidental `haxe.ds.IntMap` / native host map drift or missing `exists`/`set` semantics).
  - Verify checked arithmetic on `dirEnd = 12 + 16 * sectionCount`, `secOffset + secLength <= bytes.length` (written overflow-safely as `secOffset > bytes.length || secLength > bytes.length - secOffset`), 4-byte alignment `(secOffset & 3) == 0`, strict ascending `offset` order, zero inter-section padding, and zero trailing bytes.
  - Ensure `readU32LE` does not silently sign-extend bit 31 on 32-bit `Int` targets for **ALL** `u32` fields: `secOffset`, `secLength`, `inoutMask`, `declOrder`, and `fnIdx` (negative check plus safe `Int64`/unsigned comparison where required).
- **Forbidden Shortcuts**: Do NOT replace `std.HashMap` with a linear scan to dodge target bugs; fix `std.HashMap` or backend lowering if any target fails. Do NOT suppress `BbcError` codes.
- **Required Positive & Negative Tests**:
  - Positive: Valid 3-section (`META`/`POOL`/`BODY`), 4-section (with `SMAP`), and 5-section (with `DATA`) headers decode cleanly.
  - Negative (**14 cases**): (1) File `< 12B`, (2) bad magic, (3) `formatVersion != 1`, (4) `flags & ~0x0003 != 0`, (5) `sectionCount < 3`, (6) `reserved != 0`, (7) duplicate `sectionId`, (8) overlapping sections, (9) non-zero inter-section padding byte, (10) trailing byte past aligned end, and `0xFFFFFFFF` bit-31 overflow attempts on (11) `secLength`, (12) `inoutMask`, (13) `declOrder`, and (14) `fnIdx`.
- **Mechanical Exit Gate**: `nix develop --command` run of `BbcAssertTest` (all positive + 14 negative cases PASS); **all 5 native downstream compilers** exit `0` on generated output (`tsc --strict`, `kotlinc`, `cargo check --offline`, `swiftc -typecheck`, `dart analyze`); `grep -nE "(^|[^A-Za-z0-9_])(throw|try|catch)\b|\.unwrap\(|\.expect\(" packages/beep/src/beep/*.hx | grep -vE ":[0-9]+:[[:space:]]*(//|\*|/\*)"` returns `0` matches.

#### `WU-02`: `bir.IrProgram` Beep Extension Metadata
- **Depends on**: None
- **Target Files & Exact Symbols**:
  - `packages/bir/src/bir/IrModule.hx` (`IrProgram`)
  - `packages/bir/src/bir/IrTypes.hx` (`ReprRole`, `FloatRole`, `UseMode`, `CapFlags`)
  - `packages/bir/src/bir/IrAst.hx` (`IrVar`)
- **Exact Implementation Spec**:
  - Extend `bir.IrProgram` with explicit, typed, target-neutral Beep metadata fields without breaking existing Haxe-origin `packages/typer/` consumers:
    - `ownership`: `owned` | `borrowed` | `shared` | `nonEscapingView` | `inout`
    - `floatRole`: reuse the **exact existing `FloatRole` enum** in `packages/bir/src/bir/IrTypes.hx:23`: `FRNone`, `FRValue`, `FRAccumulator`, `FRBits`, `FRWire`, `FRNumericHelper`, `FRIntToFloat`
    - Use **`IrVar`** (never `TVar`) for all local/parameter variable nodes and IDs
    - Acknowledge **`CapFlags.CAP_ASYNC = 0x0020`** already exists in `packages/bir/src/bir/IrTypes.hx:76` (line `83`) alongside `CAP_EXTERN = 0x0001`, `CAP_PURE_HOST = 0x0002`, `CAP_WRITES = 0x0004`, `CAP_SENDABLE = 0x0008`, `CAP_SEALED = 0x0010` (do NOT duplicate or renumber it)
    - `resultEscape`: `valueResult` (zero exception-channel escape)
    - `nonEscapingMut`: boolean proof tag for local `MutArray`/`MutMap` and non-escaping `ReadOnlySlice<T>`
    - `declOrder: Int` on named `record` fields and `enum` variants (explicitly preserved; never sorted alphabetically)
    - `containsCowContainer: Bool` on value types (for O(1) `markShared()` fast path)
    - `originTag` metadata distinguishing named `record` projections from anonymous structural records (`@host` anonymous-record prohibition cannot be bypassed via `Target { ..src }`)
    - Optional `FlowFrame` / `DeferStack` lowering descriptors on lowered `flow fn` functions
- **Forbidden Shortcuts**: Do NOT use regexes on type names to detect anonymous records. Do NOT encode Beep metadata as untyped JSON strings inside `IrAst`. Do NOT break existing `BirTests.hx`. Do NOT rename `FloatRole` variants or invent `TVar`.
- **Required Positive & Negative Tests**:
  - Positive: Round-trip `BirCodec.hx` encode/decode preserving every Beep metadata field, exact `FloatRole` variants (`FRNone`..`FRIntToFloat`), `IrVar.id`, `CapFlags.CAP_ASYNC`, `declOrder`, `containsCowContainer`, and `originTag`.
  - Negative: Invalid/conflicting `ownership` + `isInout` combination and missing `declOrder` on named records fail `BirVerify`.
- **Mechanical Exit Gate**: `packages/bir/` `BirTests.hx` passes `100%`; `grep -nE "TODO|stub|FIXME" packages/bir/src/bir/IrModule.hx packages/bir/src/bir/IrTypes.hx packages/bir/src/bir/IrAst.hx` returns `0` matches.

#### `WU-03`: Extend Existing `IrDataTable` & `DATA (0x0005)` Chunking Metadata
- **Depends on**: `WU-02`
- **Target Files & Exact Symbols**:
  - `packages/bir/src/bir/IrModule.hx` (`IrDataTable` at lines 24–33)
  - `packages/bir/src/bir/BirCodec.hx`
  - `packages/bir/src/bir/BirVerify.hx`
- **Exact Implementation Spec**:
  - **Extend** the existing `IrDataTable` typedef in `packages/bir/src/bir/IrModule.hx:24-33` (`{ name, kind: IrDataKind, intValues, stringValues, floatValues, byteValues, declOrder }`) with **optional/defaulted** fields and keep existing fields intact (do not destructively replace it) (keeping `packages/typer/` and `BirCodec.hx` intact):
    - `?tableId:Int`
    - `?chunkSize:Int`
    - `?isExported:Bool`
    - `?sha256Prefix16:Bytes` (first 16 bytes of SHA-256)
  - Support chunked iteration over large read-only static tables (Unicode 18.0.0 `GraphemeData` paged lookup tables, 4,266+ element arrays, hyphenation tables) so Kotlin/JVM backends never emit `<clinit>` methods exceeding the 64 KiB JVM bytecode limit and BeepVM serves zero-copy `ReadOnlySlice<T>` / `BytesView` over `DATA (0x0005)`.
  - Ensure `isExported == true` tables have their 16-byte SHA-256 digest included in module interface digests (`signatureHash`).
- **Forbidden Shortcuts**: Do NOT remove or rename existing `IrDataTable` fields (`name`, `kind`, `intValues`, `stringValues`, `floatValues`, `byteValues`, `declOrder`). Do NOT inline `GraphemeData` arrays into generated source code or `<clinit>`. Do NOT drop `sha256Prefix16` validation.
- **Required Positive & Negative Tests**:
  - Positive: Existing `packages/typer/` `IrDataTable` instances continue decoding cleanly; a 128 KiB synthetic `IrDataTable` with `chunkSize = 16384` yields 8 exact chunks whose concatenation matches input byte-for-byte and digest matches `haxe.crypto.Sha256`.
  - Negative: `chunkSize <= 0`, truncated `sha256Prefix16`, or duplicate `tableId` rejected by `BirVerify`.
- **Mechanical Exit Gate**: `BirTests.hx` passes `100%` including backward-compat + chunking + digest tests; `0` matches for `TODO|stub|FIXME`.

#### `WU-04`: `BirVerify.hx` Rules for Beep Lifecycle, Acyclicity & `RB01`–`RB04`
- **Depends on**: `WU-02`, `WU-03`
- **Target Files & Exact Symbols**:
  - `packages/bir/src/bir/BirVerify.hx`
  - `packages/bir/src/bir/IrQueries.hx`
  - `packages/bir/src/bir/BirTests.hx`
- **Exact Implementation Spec**:
  - Implement deterministic verifier rules matching `bbc-binary.md` §8.1:
    - **RB01**: Only single-field newtypes carry `@:valueType` (`RRValueType` / `_Impl_`); multi-field named `record` types are plain structs/final classes with explicit `declOrder`.
    - **RB02**: ADT `match_variant` enforces `binds.length == case.args.length`, every arm belongs to the matched enum, and exhaustive coverage (or explicit default).
    - **RB03**: Every parameter and local variable carries a unique monotonic integer `IrVar.id` within its function (zero duplicate IDs, zero name-based resolution).
    - **RB04**: Every emitted node attaches a `SourceMapOriginSpan` compatible with `EmitOriginMap v3`.
  - Verify `drop_local` / `move_local` invariants: no double-drop, no use-after-move, no `drop_local` on slots live inside an active `DeferStack` entry across `return expr` evaluation, and no `drop_local` on slots handed off to `FlowFrame` at suspend points.
- **Forbidden Shortcuts**: Do NOT turn verification failures into warnings or skip checking unreachable branches.
- **Required Positive & Negative Tests**:
  - Positive: Valid `bir.IrProgram` with single-field newtype, multi-field record, exhaustive `match_variant`, unique `IrVar.id`, `DeferStack` live capture, and `FlowFrame` handoff passes `BirVerify`.
  - Negative: Multi-field `@:valueType` (RB01 fail), mismatched arity in `match_variant` (RB02 fail), duplicate `IrVar.id` (RB03 fail), missing `SourceMapOriginSpan` (RB04 fail), double-drop, use-after-move, and premature `drop_local` of a `defer`-captured var before `defer` runs each produce exact error codes.
- **Mechanical Exit Gate**: `BirTests.hx` passes `100%` (positive + 7 negative cases); `0` stub/TODO hits.

---

### Track B: Pure `bir.analysis.*` Extraction & Rust Backend Adapters (`WU-05` – `WU-08`)

#### `WU-05`: Extract Pure `bir.analysis.LivenessMove` from `RustLivenessMove.hx`
- **Depends on**: `WU-02`
- **Target Files & Exact Symbols**:
  - `packages/bir/src/bir/analysis/LivenessMove.hx` (new pure analysis module)
  - `packages/brbr/src/brbr/targets/rust/RustLivenessMove.hx` (adapter hosting `renderExpr`/`ExprNorm`/`IrView`)
- **Exact Implementation Spec**:
  - Separate pure `bir.analysis.*` algorithms (accepting **only** `bir.IrAst` / `bir.IrTypes` / `bir.IrSymtab` + small predicate callbacks) from `brbr.targets.rust.*` adapters hosting `renderExpr`, `ExprNorm`, and `IrView`.
  - Compute exact last-use points per `IrVar.id` for both: (a) Rust move/borrow emission, and (b) BeepVM Perceus RC `move_local` (`0x2E`) vs `drop_local` (`0x25`) emission, preserving liveness for both `DeferStack`-captured variables (across `return expr` until after `defer` runs) and `FlowFrame` suspend-point handoffs.
- **Forbidden Shortcuts**: Do NOT copy-paste `RustLivenessMove.hx` into `packages/beep/src/` and let it diverge. Do NOT import any `brbr.*` package inside `packages/bir/`.
- **Required Positive & Negative Tests**:
  - Positive: Linear chain, branching `if`/`match`, and loop-carried variable liveness match existing `RustBackendTests.hx` results identically.
  - Negative: Variable read after its computed move point is flagged as a use-after-move error; variable captured by active `DeferStack` or live across `await`/`checkpoint` is excluded from premature `drop_local`.
- **Mechanical Exit Gate**: `RustBackendTests.hx` passes `100%`; shared `bir.analysis.LivenessMove` unit tests pass; `grep -rnE "import brbr\.|brbr\." packages/bir/src/` returns `0` matches (zero reverse imports); `0` stub/TODO hits.

#### `WU-06`: Extract Pure `bir.analysis.PlaceBorrow` from `RustPlaceBorrow.hx`
- **Depends on**: `WU-05`
- **Target Files & Exact Symbols**:
  - `packages/bir/src/bir/analysis/PlaceBorrow.hx` (new pure analysis module)
  - `packages/brbr/src/brbr/targets/rust/RustPlaceBorrow.hx` (adapter hosting `renderExpr`/`ExprNorm`/`IrView`)
- **Exact Implementation Spec**:
  - Factor pure place-path extraction and prefix/overlap conflict detection (`a` vs `a.b`, `arr[i]` vs `arr[j]`, `x` vs `x`) into `bir.analysis.PlaceBorrow`, accepting only `bir.IrAst`/`IrTypes`/`IrSymtab` + small predicate callbacks.
  - Provide the exact overlap predicate consumed by Beep's `inout` exclusivity checker (`WU-15`) and Rust's `&mut` borrow checker.
- **Forbidden Shortcuts**: Do NOT downgrade field-path overlap detection to root-variable-only comparison if disjoint fields (`a.x`, `a.y`) are allowed where spec permits. Do NOT import `brbr.*` into `packages/bir/`.
- **Required Positive & Negative Tests**:
  - Positive: Disjoint locals (`x`, `y`) and disjoint sibling fields (`a.x`, `a.y`) report non-overlapping.
  - Negative: Identical paths (`x`, `x`), parent/child paths (`a`, `a.b`), and dual array index borrows (`arr[i]`, `arr[j]`) report overlapping conflicts.
- **Mechanical Exit Gate**: `RustBackendTests.hx` passes `100%`; shared `bir.analysis.PlaceBorrow` tests pass; `grep -rnE "import brbr\.|brbr\." packages/bir/src/` returns `0` matches; `0` stub/TODO hits.

#### `WU-07`: Extract Pure `bir.analysis.OwnershipSummary` from `RustOwnershipSummary.hx`
- **Depends on**: `WU-05`, `WU-06`
- **Target Files & Exact Symbols**:
  - `packages/bir/src/bir/analysis/OwnershipSummary.hx` (new pure analysis module: `MethodMutationFacts`, `ForwardedArgEdge`, `StructForwardEdge`)
  - `packages/brbr/src/brbr/targets/rust/RustOwnershipSummary.hx` (adapter hosting `renderExpr`/`ExprNorm`/`IrView`)
- **Exact Implementation Spec**:
  - Extract pure summary propagation (`MethodMutationFacts`, `ForwardedArgEdge`, `StructForwardEdge`, `ResolvedFieldTargetMeta`) into `bir.analysis.OwnershipSummary`, reusable by Beep Standalone Typer with zero `brbr.*` dependency.
  - Support computing `containsCowContainer`, `nonEscapingMut`, and `ownership` flags per function parameter and return value, with fixed-point iteration capped cleanly for intra-package mutual imports.
- **Forbidden Shortcuts**: Do NOT skip transitive forwarding edges across helper functions; do NOT disable fixed-point termination guards; do NOT import `brbr.*` into `packages/bir/`.
- **Required Positive & Negative Tests**:
  - Positive: Transitive read-only vs mutating helper chains produce exact `MethodMutationFacts`; purely immutable record graphs return `containsCowContainer = false`.
  - Negative: Mutual cycle with escaping mutable reference converges cleanly and flags escape; nested `MutArray` inside a record returns `containsCowContainer = true`.
- **Mechanical Exit Gate**: `RustBackendTests.hx` passes `100%`; shared `bir.analysis.OwnershipSummary` tests pass; `grep -rnE "import brbr\.|brbr\." packages/bir/src/` returns `0` matches; `0` stub/TODO hits.

#### `WU-08`: Align Rust Backend Passes & Adapters with `bir.analysis.*`
- **Depends on**: `WU-05`, `WU-06`, `WU-07`
- **Target Files & Exact Symbols**:
  - `packages/brbr/src/brbr/targets/rust/passes/RustMutInferPass.hx` (`RustMutInferPass`)
  - `packages/brbr/src/brbr/targets/rust/passes/RustCloneElidePass.hx` (`RustCloneElidePass`)
  - `packages/brbr/src/brbr/targets/rust/passes/RustAutoClonePass.hx` (`RustAutoClonePass`)
  - `packages/brbr/src/brbr/targets/rust/RustStaticRealization.hx` (`RustStaticRealization`)
- **Exact Implementation Spec**:
  - Rewire `RustMutInferPass`, `RustCloneElidePass`, `RustAutoClonePass`, and `RustStaticRealization` to consume `bir.analysis.{LivenessMove,PlaceBorrow,OwnershipSummary}` through the `brbr.targets.rust.*` adapters with zero behavior change.
  - Confirm `RustStaticRealization` preserves `@host` pure read-only (`Send + Sync`) vs mutable (`Rc<RefCell<T>>`, `!Send + !Sync`) distinction.
- **Forbidden Shortcuts**: Do NOT leave duplicate dead copies of the old helpers inside `brbr/targets/rust/`.
- **Required Positive & Negative Tests**:
  - Positive: Full `RustBackendTests.hx` suite passes; generated Rust compiles cleanly with `cargo check --offline`.
  - Negative: Verify `RustCloneElidePass` never elides a clone when a value is still live after the call.
- **Mechanical Exit Gate**: `RustBackendTests.hx` passes `100%`; `cargo check --offline` exits `0` on generated Rust test fixtures; `grep -rnE "import brbr\.|brbr\." packages/bir/src/` returns `0` matches.

---

### Track C: Beep Standalone Typer & Closed Pure `TypeVmEvaluator` (`WU-09` – `WU-19`)

#### `WU-09`: Frontend Symbol Table, Intra-Package Cycles & Cross-Package DAG Gate
- **Depends on**: `WU-02`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TyperSymbols.hx` (new)
  - `packages/beep/src/beep/Ast.hx` (`ModuleDecl`, `TopDecl`, `Visibility`)
- **Exact Implementation Spec**:
  - Enforce `1 file = 1 module`. Build deterministic module/package symbol tables from `Ast.ModuleDecl`.
  - Allow mutual `import` **within the same package** (resolve types/signatures via two-pass declaration registration before body typing).
  - Enforce strict DAG checking (topological sort with explicit cycle-path error reporting) on: (1) **cross-package** import graph, and (2) **`const` compile-time initialization graph**.
  - Reject duplicate exported symbols, private cross-module access, and `null`/uninitialized `const` references.
- **Forbidden Shortcuts**: Do NOT silently break cycles by picking an arbitrary order; do NOT allow cross-package cycles.
- **Required Positive & Negative Tests**:
  - Positive: Intra-package mutually importing modules `A <-> B` resolve cleanly; valid cross-package DAG compiles.
  - Negative: Cross-package cycle `Pkg1 -> Pkg2 -> Pkg1` rejected; `const A = B + 1; const B = A + 1` cycle rejected; accessing `private` field from outside module rejected.
- **Mechanical Exit Gate**: Unit tests pass `100%`; `grep -nE "(^|[^A-Za-z0-9_])(throw|try|catch)\b|\.unwrap\(|\.expect\(|TODO|stub" packages/beep/src/beep/TyperSymbols.hx packages/beep/src/beep/Ast.hx | grep -vE ":[0-9]+:[[:space:]]*(//|\*|/\*)"` returns `0` matches.

#### `WU-10`: Core Bidirectional Type Inference, Generics & Turbofish (`::<>`)
- **Depends on**: `WU-09`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/Typer.hx` (new)
  - `packages/beep/src/beep/Ast.hx`
- **Exact Implementation Spec**:
  - Implement bidirectional type inference (checking/synthesis modes), generic type parameters with trait bounds, explicit turbofish `::<>` instantiation, and monotonic function-local `IrVar.id` assignment.
  - Reject unresolved inference variables, duplicate generic parameter names, and mismatched generic arities with deterministic diagnostics.
- **Forbidden Shortcuts**: Do NOT defer generics to monomorphization-time crashes; do NOT use string-based type equality.
- **Required Positive & Negative Tests**:
  - Positive: Bidirectional lambda parameter inference, nested generic instantiation, and explicit `foo::<Int, String>()` turbofish resolve cleanly.
  - Negative: Ambiguous unconstrained type variable, wrong turbofish arity, and unsatisfied generic bound rejected.
- **Mechanical Exit Gate**: Unit tests pass `100%`; `0` stub/exception/unwrap hits.

#### `WU-11`: Nominal/Anonymous Records, Enums, `declOrder`, `origin` Tags & Canonicalization
- **Depends on**: `WU-10`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TyperRecords.hx` (new)
  - `packages/beep/src/beep/Typer.hx`
- **Exact Implementation Spec**:
  - Named `record` types strictly preserve declaration order (`declOrder: u32`). Anonymous structural records canonicalize alphabetically by field name across all operations (`+`, `-`, `keys`) with `Rec_<sorted_fields>_<16-hex-hash>` naming.
  - Attach `origin` metadata tags on projections `Target { ..src }` so projecting a named record never bypasses custom `impl` rules or the `@host` anonymous-record prohibition.
  - Type-check `enum` declarations with explicit variant `declOrder` and exhaustive `match_variant` checking.
  - Degrade derived capabilities naturally: a `record` containing a non-`Eq` handle remains valid to pack and pass around; it does not receive `==`.
- **Forbidden Shortcuts**: Do NOT use regexes on type names to distinguish nominal vs anonymous records. Do NOT reject records with non-`Eq` fields wholesale.
- **Required Positive & Negative Tests**:
  - Positive: Named record field order matches source; anonymous `{ b: 1, a: 2 }` equals `{ a: 2, b: 1 }` in canonical type; `user - "password"` / `user - ["a", "b"]` projection works.
  - Negative: Passing anonymous record across `@host` boundary rejected; projecting via `{ ..src }` to bypass `@host` prohibition rejected; non-exhaustive `enum` match rejected.
- **Mechanical Exit Gate**: Unit tests pass `100%`; `0` stub/exception/unwrap hits.

#### `WU-12`: `impl` Coherence, Orphan Rule, `dyn` Object Safety & `@structuralDerive`
- **Depends on**: `WU-10`, `WU-11`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TyperTraits.hx` (new)
  - `packages/beep/src/beep/Typer.hx`
- **Exact Implementation Spec**:
  - Enforce `impl` coherence and the orphan rule (either trait or target type must be declared in the current module/package).
  - Enforce `dyn` object-safety checking (no generic methods, no `Self` return/by-value outside receivers, explicit vtable slot ordering).
  - Implement `@structuralDerive` for canonical structural traits (`Eq`, `Hash`, `Display`, `Debug`) respecting field `vis` and natural degradation on non-`Eq` fields.
- **Forbidden Shortcuts**: Do NOT skip orphan-rule checking for generic `impl<T>` blocks. Do NOT allow non-object-safe traits behind `dyn`.
- **Required Positive & Negative Tests**:
  - Positive: Local trait on foreign type, foreign trait on local type, object-safe `dyn` vtable dispatch, and `@structuralDerive` on nested records all pass.
  - Negative: Orphan `impl` rejected; overlapping `impl` rejected; non-object-safe `dyn` trait rejected.
- **Mechanical Exit Gate**: Unit tests pass `100%`; `0` stub/exception/unwrap hits.

#### `WU-13`: Error Model (`Result<T, E>`, `Option<T>`, `?`, `panic`) & `.checked*` Arithmetic
- **Depends on**: `WU-10`, `WU-11`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/Typer.hx`
  - `packages/beep/src/beep/TyperEffects.hx` (new)
- **Exact Implementation Spec**:
  - Enforce 100% unified value-based `Result<T, E>` (zero exception channels). `?` works on `Result<T, E>` and `Option<T>` (inside functions returning `Option`). `main` and `@test fn` may return `Result` directly (error type must implement `Display`).
  - Permanently ban `.unwrap()` and `.expect("...")` at type-check time with clear diagnostics pointing to `?`, `match`, or `let-else`.
  - Permanently remove `checked { ... }` syntax keyword (emit hard parse/type error).
  - Default `+ - * / %`, `-Int32.min`, `Int32.min.abs()`, and division by zero on fixed-width integers (`Int8..64`, `UInt8..64`, `Int == Int32`) and `Decimal` type as panicking (`panic` never enters `$fault`).
  - Type-check explicit symmetric methods `.checkedAdd/Sub/Mul/Div/Rem/Neg/Abs` (returning `Result<T, ArithErr>`), `.wrapping*`, and `.saturating*`.
- **Forbidden Shortcuts**: Do NOT route `panic` into `$fault`. Do NOT reintroduce `.unwrap()` / `.expect()` or `checked { ... }` even as aliases.
- **Required Positive & Negative Tests**:
  - Positive: `?` chaining on `Result` and `Option`; `main() -> Result<Unit, MyErr>` with `Display`; `.checkedAdd`/`.wrappingAdd`/`.saturatingAdd` type cleanly.
  - Negative: `.unwrap()` rejected; `.expect("msg")` rejected; `checked { x + y }` rejected; `?` inside `fn` returning `Int` rejected; `main` returning `Result` with non-`Display` error rejected.
- **Mechanical Exit Gate**: Unit tests pass `100%`; `grep -nE "(^|[^A-Za-z0-9_])(throw|try|catch)\b|\.unwrap\(|\.expect\(" packages/beep/src/beep/Typer*.hx | grep -vE ":[0-9]+:[[:space:]]*(//|\*|/\*)"` returns `0` matches.

#### `WU-14`: Numeric Policy (`v1 mixed` `Float32`/`Float`, `CORE-MATH`, No-FMA, Suffixes & Dart `fixnum.Int64`)
- **Depends on**: `WU-10`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/Typer.hx`
  - `packages/beep/src/beep/TyperNumerics.hx` (new)
- **Exact Implementation Spec**:
  - Enforce `boring/docs/specs/float-precision-policy.md` (`v1 mixed`): `Value = Float32` (`f32`), `Accumulator = Float` (`f64`). Narrow explicitly once via `.toF32()` only when writing back to `Float32` storage. Tag exact `bir.FloatRole` variants (`FRNone`, `FRValue`, `FRAccumulator`, `FRBits`, `FRWire`, `FRNumericHelper`, `FRIntToFloat`) on `bir.IrProgram` nodes.
  - Prohibit FMA contraction across all 5 native targets and BeepVM (no `OP_FMA`).
  - Default `std.math.*` transcendental functions to `CORE-MATH` (`<= 0.5 ULP`), exposing explicit `Math.fast.*` (`fdlibm <= 2 ULP`) and `Math.native.*` (platform libm `<= 1 ULP`).
  - Reject conflicting numeric suffixes (e.g., `10f32` assigned to `Int64`) and lossy implicit `UInt32 -> Int` sign truncation.
  - Emit canonical `Float` hash/eq marker (`-0.0 -> 0`, canonical quiet-NaN per Boring `P-23`) for `Map`/`Set` keys.
  - Pin Dart `Int64`/`UInt64` `@host` ABI to `fixnum.Int64`.
- **Forbidden Shortcuts**: Do NOT allow implicit `Float -> Float32` narrowing. Do NOT emit FMA instructions or allow platform libm as default `std.math`.
- **Required Positive & Negative Tests**:
  - Positive: `f32` read -> `f64` accumulate -> single `.toF32()` writeback passes with exact `FRValue`/`FRAccumulator` tags; `Math.fast.sin` / `Math.native.sin` / `std.math.sin` resolve to distinct tiers.
  - Negative: Conflicting numeric suffix rejected; implicit `UInt32 -> Int` rejected; implicit `Float -> Float32` writeback rejected.
- **Mechanical Exit Gate**: Unit tests pass `100%`; `0` matches for `OP_FMA|TODO|stub` in `TyperNumerics.hx`.

#### `WU-15`: `inout` 5-Rule Exclusivity Checker
- **Depends on**: `WU-06`, `WU-11`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TyperInout.hx` (new)
  - Consumes shared `bir.analysis.PlaceBorrow` (`WU-06`)
- **Exact Implementation Spec**:
  - Statically enforce all **5 `inout` exclusivity rules**:
    1. Forbid passing overlapping paths in the same call (`f(inout x, inout x)`, `f(inout a.b, inout a)`).
    2. Forbid capturing `inout` into an escaping closure.
    3. Forbid keeping `inout` alive across `await` or `checkpoint`.
    4. Forbid taking dual `inout` index borrows into the same array simultaneously (`f(inout arr[i], inout arr[j])`).
    5. Forbid passing immutable `record` bindings or `@host` non-mut bindings as `inout`.
- **Forbidden Shortcuts**: Do NOT skip transitive alias checks through local bindings.
- **Required Positive & Negative Tests**:
  - Positive: Disjoint `inout` params (`f(inout a.x, inout a.y)`, `f(inout x, inout y)`) pass cleanly.
  - Negative: Each of the 5 `inout` violations produces its exact deterministic error code.
- **Mechanical Exit Gate**: Unit tests pass `100%` (all 5 `inout` rejections); `0` stub/TODO hits.

#### `WU-16`: L3-in-L2 Ban, Static Closure-Cycle Ban, `containsCowContainer`, `nonEscapingMut` & `@host class` `Send + Sync`
- **Depends on**: `WU-07`, `WU-11`, `WU-15`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TyperOwnership.hx` (new)
  - Consumes shared `bir.analysis.OwnershipSummary` (`WU-07`)
- **Exact Implementation Spec**:
  - Enforce **L3-in-L2 Ban**: reject storing any mutable `class` (L3 Arena handle) inside any L2 value type (`record`, payload `enum`, `Array`, `Map`, `Set`, `MutArray`, `MutMap`, closure environment).
  - Enforce **Static Closure-Cycle Ban**: reject direct or mutually recursive closure captures (recursive closures reference static `fnIdx`, never their own heap env); forbid storing escaping closures inside L2 mutable containers (`MutArray`, `MutMap`, or island `state` collections).
  - Compute and attach `containsCowContainer: Bool` and `nonEscapingMut: Bool` on every record/local.
  - Split `@host class`: pure read-only (`&self` only, all fields `Sendable` / `@pureHost`) -> `Send + Sync`; mutable (`mut self` or mutable fields) -> `!Send + !Sync`.
- **Forbidden Shortcuts**: Do NOT skip transitive escape analysis through local alias bindings. Do NOT force `mut` contagion onto `@host class` reference handles.
- **Required Positive & Negative Tests**:
  - Positive: Non-escaping local `MutArray` -> `freeze()`; recursive fn referencing static `fnIdx`; pure read-only `@host class` sent across islands.
  - Negative: L3-in-L2 field rejected; closure capturing itself rejected; escaping closure pushed into `MutArray` rejected; mutable `@host class` sent across islands rejected.
- **Mechanical Exit Gate**: Unit tests pass `100%` (all 4 memory/cycle rejections); `0` stub/TODO hits.

#### `WU-17`: Pure Closed `TypeVmEvaluator` (Zero `beep.Vm` / `beep.BbcWriter` Imports)
- **Depends on**: `WU-09`, `WU-11`, `WU-12`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TypeVm.hx` (`TypeVmConfig`, `TypeVal`, `TypeVmErrorCode`, `TypeVmError`)
  - `packages/beep/src/beep/TypeVmAssertTest.hx`
- **Exact Implementation Spec**:
  - Strictly enforce **zero imports of `beep.Vm` or `beep.BbcWriter`** (breaking the `TypeVm` ↔ `Vm`/`BbcWriter` cycle permanently; the runtime `evalComptimeFnToLiteral` sandbox bridge lives separately in `WU-38` after `VmExec` exists).
  - Audit and complete all 7 closed linear `O(N)` always-terminating pure combinators (no closure `.map()` on `fields`/`members`):
    1. `filterFields(R, V)`
    2. `renameKeys(R, CaseStyle)` (`CamelCase` / `SnakeCase` / `PascalCase`; `kebab_case` belongs solely to `@codec(rename: kebab_case)`)
    3. `mapFieldTypes(R, From -> To)`
    4. `exclude(U, V)`
    5. `extract(U, V)`
    6. `extractPrefixed(StrLit, Sep, Prefix)`
    7. `recordFromKeys(Keys, ValType)`
  - Apply all verified `TypeVm.hx` QC fixes:
    1. `TypeVm.hx:647` already computes `var memoKey = name + "(" + argKeys.join(",") + ")@" + ctx.currentModule;`; the actual remaining gap is that `evalAlias` (`TypeVm.hx:633`, `var aliasMod` at line `666`, lines `663-669`) computes `aliasMod` without switching/enforcing defining-module visibility context, and `memoKey` should include explicit `visibilityContext` when caller vs defining-module visibility differs.
    2. Add `maxCacheEntries` and `maxKeyLength` caps to `TypeVmConfig` (alongside `maxRecursionDepth` and `maxFuel`).
    3. Fix `fields()` external-record-via-alias `PRIVATE_FIELD_VIOLATION` bypass (`recordOriginModule` at `TypeVm.hx:497`, `isExternalRecordAccess` at `TypeVm.hx:541`, `fields()` `PRIVATE_FIELD_VIOLATION` at `TypeVm.hx:1084, 1090-1091`).
    4. Add DAG memoization in `preBake` (preventing exponential diamond blowup) and preserve direct cycle rejection (`PREBAKE_DIRECT_CYCLE`).
    5. Fix `checkRecordCycles` (`TypeVm.hx:1436`) and `addDirectRefIfNullary` (`TypeVm.hx:1455`) for parameterized/generic record refs.
    6. Enforce `fields(R)` non-escape at runtime (no escaping meta-record values past type-eval boundary).
    7. Explicitly preserve the distinction between **`SynRecord_<16-hex>` (8 bytes / 16 hex)** and **`.bbc` `signatureHash` (16 bytes / 32 hex)**.
  - Include `TypeVmConfig` parameter digest in `.bbc` `META` / `signatureHash`.
- **Forbidden Shortcuts**: Do NOT import `beep.Vm`, `beep.VmExec`, or `beep.BbcWriter` in `TypeVm.hx`. Do NOT allow arbitrary Turing-complete recursion or `.map()` closures inside `TypeVm`. Do NOT drop `isPrivate` visibility flags during combinators.
- **Required Positive & Negative Tests**:
  - Positive: All 7 combinators preserve `vis` and canonical order; `preBake` memoizes DAG diamond without exponential blowup; cross-module same-shape records produce distinct `memoKey`s.
  - Negative: `TYPE_VM_DEPTH_EXCEEDED`, `TYPE_VM_FUEL_EXCEEDED`, `TYPE_VM_CACHE_EXCEEDED`, `TYPE_VM_KEY_TOO_LONG`, `PREBAKE_DIRECT_CYCLE`, parameterized record cycle, external-record-via-alias `PRIVATE_FIELD_VIOLATION`, `TYPE_VM_DUPLICATE_KEY`, `TYPE_VM_ARITY_MISMATCH`.
- **Mechanical Exit Gate**: `TypeVmAssertTest.hx` passes `100%`; `grep -nE "import beep\.(Vm|VmExec|BbcWriter)" packages/beep/src/beep/TypeVm.hx` returns `0` matches; `0` stub/TODO/throw/unwrap hits.

#### `WU-18`: **Sync** Lowering to `bir.IrProgram` (`fn`, `record`, `enum`, `Result/?`, `defer`, `IrDataTable`)
- **Depends on**: `WU-04`, `WU-05`, `WU-12`, `WU-13`, `WU-14`, `WU-15`, `WU-16`, `WU-17`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TyperLowerSync.hx` (new)
  - `packages/beep/src/beep/TyperEffects.hx`
- **Exact Implementation Spec**:
  - Lower all **sync** typed constructs (`fn`, `record`, `enum`, `Result/?`, `panic`, `dyn`/`interface`, `defer`, `IrDataTable` for `GraphemeData` and large static tables) into unified `bir.IrProgram` nodes without depending on async `island`/`flow`.
  - Lower lexical-block `defer` into `DeferStack` unwind tables executing LIFO on block exit, `return` (explicitly keeping variables captured by any active `DeferStack` entry **live** across `return expr` evaluation: no `move_local`/`drop_local` until after `defer` runs), and `?`.
  - Emit exact `bir.FloatRole` tags, `IrVar.id`s, `containsCowContainer`, `nonEscapingMut`, `declOrder`, and `originTag`.
  - Run `BirVerify.hx` on the emitted `bir.IrProgram` before returning `Result<IrProgram, TypeError>`.
- **Forbidden Shortcuts**: Do NOT emit `drop_local`/`move_local` on a `defer`-captured variable before `defer` completes. Do NOT bypass `BirVerify`.
- **Required Positive & Negative Tests**:
  - Positive: Sync `fn` with records, enums, `Result/?`, nested `defer` capturing a local read in `return expr`, and `IrDataTable` passes `BirVerify`.
  - Negative: Invalid `DeferStack` ordering or missing `declOrder` fails `BirVerify`.
- **Mechanical Exit Gate**: Unit tests + `BirVerify` pass `100%`; `0` stub/TODO/throw/unwrap hits.

#### `WU-19`: **Async** Lowering to `bir.IrProgram` (`island`, `@on`, `flow fn`, `activeFlow`, Wait-For Graph)
- **Depends on**: `WU-18`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TyperLowerAsync.hx` (new)
  - `packages/beep/src/beep/TyperEffects.hx`
- **Exact Implementation Spec**:
  - Lower typed `island`, `@on`, `flow fn`, `checkpoint`, `await`, `race`, and `graph` constructs into unified `bir.IrProgram` nodes (zero unlowered `island`/`flow` AST nodes survive past this stage).
  - Run static **Wait-For Graph cycle detection** on cross-island write-port call chains to reject indirect `A -> B -> A` write-port deadlocks (only explicit `readonly` `@on` ports are re-entrant).
  - Compute per-suspend-point **`Frame Liveness Map`** bitsets for every `FlowFrame`: emit `drop_local` (`0x25`) only for locals dead before `await`/`checkpoint`, NEVER for locals handed off into `FlowFrame`.
  - Reject writing rollback-tracked island `state` inside `defer`; mark statically infallible `@on` handlers to omit Undo Log; tag async entrypoints with existing `CapFlags.CAP_ASYNC (0x0020)`.
  - Run `BirVerify.hx` on the emitted `bir.IrProgram`.
- **Forbidden Shortcuts**: Do NOT emit `drop_local` on handed-off `FlowFrame` locals. Do NOT omit Wait-For Graph cycle checking. Do NOT block sync `WU-18` / `WU-21` / `WU-44`–`WU-52` on this WU.
- **Required Positive & Negative Tests**:
  - Positive: Valid `flow fn` with `await` + `checkpoint` + `defer` emits exact `Frame Liveness Map` and `DeferStack`; infallible `@on` marks Undo-Log omission; `BirVerify` passes.
  - Negative: Cross-island `A -> B -> A` write-port cycle rejected; writing rollback-tracked `state` inside `defer` rejected; `readonly` port attempting state mutation rejected.
- **Mechanical Exit Gate**: Unit tests + `BirVerify` pass `100%`; `0` stub/TODO/throw/unwrap hits.

---

### Track D: Single-Version `.bbc` Pipeline (`BirToBbc` & `BbcReader`, `WU-20` – `WU-23`)

#### `WU-20`: Realign `BbcWriter.hx` from 58 Opcodes (`0x01`–`0x3A`) to Exact 46 Canonical Opcodes (`0x01`–`0x2E`)
- **Depends on**: `WU-01`, `WU-17`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/BbcWriter.hx` (replace lines 163–221 opcode table and all emitters)
  - `packages/beep/src/beep/BbcReader.hx` (update opcode dispatch table to match)
  - `packages/beep/src/beep/Vm.hx` (update switchover constants in lockstep so `TypeVmAssertTest`/`VmAssertTest` stay green mid-DAG)
- **Exact Implementation Spec**:
  - Remove the divergent 58-opcode table (`BbcWriter.hx:165-221`: `OP_NOP = 0x01`, `OP_FMA = 0x25`, `0x2E = OP_FLOW_AWAIT`, `0x2F = OP_FLOW_CHECKPOINT`, `0x30 = OP_PORT_EMIT`, `0x31 = OP_PANIC`, `0x32 = OP_HOST_CALL`, `0x33 = OP_BRANCH_TRUE`, `0x34 = OP_BRANCH_FALSE`, `0x35..0x39 = OP_FLOW_{BEGIN,END,SPAWN,CANCEL,JOIN}`, `0x3A = OP_CONST_FN`).
  - **Mid-DAG Green Switchover**: Update `BbcWriter.hx`, `BbcReader.hx`, and legacy `Vm.hx` opcode constants atomically in the same WU commit so `TypeVmAssertTest` and `VmAssertTest` remain green immediately without breaking mid-DAG (until `VmExec.hx` replaces `Vm.hx` in `WU-29`–`WU-37`).
  - Replace with the **exact 46 canonical 1-byte opcodes** from `bbc-binary.md` §7:
    - Literals: `0x01 const_unit`, `0x02 const_bool`, `0x03 const_i32`, `0x04 const_i64`, `0x05 const_f32`, `0x06 const_f64`, `0x07 const_decimal128` (`0x01` = 16B BID128 LE, `0x02` = `BODY.ConstPool` idx), `0x08 const_string` (`BODY.ConstPool` idx only), `0x09 const_bytes` (raw or `DATA` ref).
    - Bindings: `0x0A local_get`, `0x0B local_let`, `0x0C local_set`.
    - Aggregates: `0x0D field_get`, `0x0E field_set`, `0x0F record_new`, `0x10 array_new` (`collKind`: `0=Array, 1=MutArray, 2=Set`), `0x11 index_get`, `0x12 index_set`.
    - Operators & Call: `0x13 unop`, `0x14 binop`, `0x15 call` (`callKind`: `0=direct, 1=indirect, 2=host, 3=tail`).
    - Control: `0x16 block`, `0x17 if_expr`, `0x18 while_loop`, `0x19 switch_scalar`, `0x1A return_expr`.
    - Beep Native: `0x1B option_none`, `0x1C option_some`, `0x1D result_ok`, `0x1E result_err` (with `SourceMapOriginSpan`), `0x1F match_variant`, `0x20 fault_boundary`, `0x21 lambda`, `0x22 cast_numeric`.
    - Control/Memory: `0x23 break`, `0x24 continue`, `0x25 drop_local`, `0x26 enum_new`, `0x27 tuple_new`, `0x28 tuple_get`, `0x29 map_new`, `0x2A dyn_box`, `0x2B interface_call`, `0x2C panic`, `0x2D slice_view`, `0x2E move_local`.
  - Keep `formatVersion = 1`, 12-byte Header (`"BBBC"`), 16-byte Section Directory, Little-Endian byte order, 4-byte alignment, and 0-to-3 zero padding bytes.
  - Forbidden constructs never emitted as opcodes/constants: `null`, `try`, `throw`, `enumIndex`, `enumParameter`, `OP_NOP`, `OP_FMA`.
- **Forbidden Shortcuts**: Do NOT keep legacy aliases `0x2F`–`0x3A`. Do NOT emit `0x01` as a no-op. Do NOT leave `Vm.hx` pointing at stale opcode numbers.
- **Required Positive & Negative Tests**:
  - Positive: Every opcode `0x01`–`0x2E` (46/46) round-trips byte-identically through `BbcWriter` -> `BbcReader`; `TypeVmAssertTest` and `VmAssertTest` stay green.
  - Negative: Any opcode `0x00` or `>= 0x2F` rejected by `BbcReader` with `INVALID_OPCODE`; `const_bool` value `> 1` rejected; `const_decimal128` tag not in `{1, 2}` rejected.
- **Mechanical Exit Gate**: `BbcAssertTest` tests all 46/46 opcodes; `TypeVmAssertTest` + `VmAssertTest` pass `100%`; `grep -inE "OP_NOP|OP_FMA" packages/beep/src/beep/*.hx` returns `0` matches AND `grep -inE "static inline var OP_.*= *(0x2f|0x3[0-9a-f]|4[789]|5[0-8])" packages/beep/src/beep/{BbcWriter,BbcReader,Vm}.hx` returns `0` matches (so `Lexer.hx` ASCII hex constants and `BbcAssertTest.hx` negative rejection tests are never false positives).

#### `WU-21`: Implement `BirToBbc.hx` (`bir.IrProgram` -> `.bbc`)
- **Depends on**: `WU-18`, `WU-20`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/BirToBbc.hx` (new)
  - `packages/beep/src/beep/Main.hx` (route compilation through `Typer -> bir.IrProgram -> BirToBbc` and remove raw `Ast -> BbcWriter`; exit non-zero if any trywrite falls back to parse-only mode)
- **Exact Implementation Spec**:
  - Serialize verified `bir.IrProgram` into single-version `.bbc` (supports sync-only programs directly and optional async `FlowFrame` descriptors when supplied by `WU-19`):
    - `META (0x0001)`: module/package names, `compilerSemanticsHash`, `TypeVmConfig` digest, `ImportEntry` pinned upstream `signatureHash` digests, exports with `declOrder: u32` and `capFlags` (`CAP_EXTERN=0x0001`, `CAP_PURE_HOST=0x0002`, `CAP_WRITES=0x0004`, `CAP_SENDABLE=0x0008`, `CAP_SEALED=0x0010`, `CAP_ASYNC=0x0020`), exported `const` & `DATA` digests, `typeFns` IR table, 4 Beep summaries (`ownership`, `floatRole`, `resultEscape`, `nonEscapingMut`), `sendable` proofs, `emits(...)`.
    - `POOL (0x0002)`: interface-grade UTF-8 interning pool, canonical type descriptors, field/fn signatures, public `SourceMapOriginSpan` refs (NO file paths, NO body literals).
    - `BODY (0x0003)`: `BODY.ConstPool`, function offset index table `(fnId, bodyOffset, bodyLength)`, per-function `IrVar.id` scope table with `isInout` flag, `DeferStack` (and optional `FlowFrame` / `Frame Liveness Map`) descriptors, and 46-opcode typed expression stream.
    - `SMAP (0x0004)` (optional, matched to header flag `FLAG_HAS_DEBUG_SMAP = 0x0001`): source paths, line/col tables, `EmitOriginMap v3`.
    - `DATA (0x0005)` (optional): chunked `IrDataTable` payloads (Unicode 18.0.0 `GraphemeData`, large static arrays).
- **Forbidden Shortcuts**: Do NOT serialize raw untyped `Ast.ModuleDecl` in `Main.hx`. Do NOT put absolute source file paths inside `META` or `POOL`. Do NOT let `Main.hx` return exit `0` when falling back to parse-only mode.
- **Required Positive & Negative Tests**:
  - Positive: Compile representative typed module with records, enums, `defer`, `DATA` table, and `SMAP` into `.bbc` and verify round-trip fields.
  - Negative: `BirToBbc` refuses to emit `.bbc` when `BirVerify` fails; rejects `SMAP` section mismatch with `FLAG_HAS_DEBUG_SMAP`; `Main.hx` exits non-zero on forced parse-only fallback.
- **Mechanical Exit Gate**: Round-trip test passes `100%`; `Main.hx` invokes `BirToBbc` with zero direct `Ast -> BbcWriter` path; `0` stub/TODO hits.

#### `WU-22`: Enforce `POOL (0x0002)` vs `BODY.ConstPool` Isolation & `SHA-256` Digests
- **Depends on**: `WU-21`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/BirToBbc.hx`
  - `packages/beep/src/beep/BbcReader.hx`
  - `packages/beep/src/beep/BbcAssertTest.hx`
- **Exact Implementation Spec**:
  - Verify all function-body string literals (`0x08 const_string`), canonical decimal strings (`0x07 const_decimal128` tag `0x02`), and body `Bytes` constants index **`BODY.ConstPool`**, never `POOL (0x0002)`.
  - Compute 128-bit truncated `SHA-256` (first 16 bytes / 32 lowercase hex chars) via `haxe.crypto.Sha256` (explicitly distinct from `TypeVm`'s 8-byte / 16-hex `SynRecord_<16-hex>`):
    - `signatureHash = sha256(META || POOL)[0..16]` (excludes `SMAP`, `BODY`, `BODY.ConstPool`, alignment padding, and `EXT_*`).
    - `bodyHash = sha256(BODY)[0..16]`
    - `contentHash = sha256(META || POOL || BODY)[0..16]`
  - Pin upstream `signatureHash` in `ImportEntry` and `LinkManifestModule`; fail closed on any link-time mismatch.
- **Forbidden Shortcuts**: Do NOT include `SMAP` paths or `BODY.ConstPool` bytes inside `signatureHash`. Do NOT use a custom non-SHA-256 hash.
- **Required Positive & Negative Tests**:
  - Positive: Edit a comment, move the file path, and change an internal body string literal -> verify `signatureHash` is **100% unchanged** while `bodyHash` and `contentHash` update on body literal edit.
  - Negative: Change an exported `record` field `declOrder`, `capFlags`, `vis`, or exported `DATA` table -> verify `signatureHash` changes and stale `ImportEntry` fails link check.
- **Mechanical Exit Gate**: Hash-stability & link-mismatch tests pass `100%`; `0` stub/TODO hits.

#### `WU-23`: `BbcReader.hx` Complete Hardening, Strict UTF-8 `fatal: true`, `EXT_*` Safe-Skip & Untrusted Plugin Gate
- **Depends on**: `WU-20`, `WU-22`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/BbcReader.hx`
  - `packages/beep/src/beep/BbcAssertTest.hx`
- **Exact Implementation Spec**:
  - Enforce decoder hardening limits from `bbc-binary.md` §3 & §8.2:
    - `maxSections` (default `64`), `maxTlvNodes`, `maxTlvDepth` (default `128`).
    - **Strict `fatal: true` UTF-8 validation** (replacing lenient `bytes.getString` calls where needed): reject invalid lead/continuation bytes (`0xFF`), overlong encodings (`0xC0 0xAF`), lone surrogates (`0xED 0xA0 0x80`), and truncated sequences: zero `U+FFFD` replacement.
    - Null-prototype / key-sanitized map containers blocking `__proto__`, `constructor`, `prototype`, `__defineGetter__`.
    - Unknown `EXT_*` (`sectionId >= 0x0100`): if `sectionFlags & 0x0001 != 0` (`optional`), skip strictly via `offset + length` without parsing payload bytes; if `sectionFlags & 0x0001 == 0` (required), fail closed.
    - Full pre-load bounds validation: `typeIdx`, `stringIdx`, `fieldIdx`, `fnIdx`, `dataIdx`, `localSlot` (including `0x25 drop_local`), `branchTarget`, `POOL` indices, `BODY.ConstPool` indices.
    - **Untrusted Plugin Gate** (when header `flags & 0x0002 != 0` OR host `untrusted: true`): ignore, strip, and NEVER execute `META.typeFns` (`executeTypeFns = false`); reject any declaration carrying `CAP_PURE_HOST (0x0002)` at load time.
- **Forbidden Shortcuts**: Do NOT fall back to lenient UTF-8 replacement (`U+FFFD`) or raw `bytes.getString` on untrusted `.bbc` strings. Do NOT parse unknown optional `EXT_*` payloads. Do NOT allow `CAP_PURE_HOST` on untrusted plugins.
- **Required Positive & Negative Tests**:
  - Positive: Unknown optional `EXT_*` (`0x0100`, `optional=1`) containing arbitrary garbage bytes loads cleanly; untrusted plugin without `CAP_PURE_HOST` loads with `META.typeFns` stripped.
  - Negative: Unknown required `EXT_*` (`optional=0`) rejected; malformed UTF-8 sequences **`0xFF`**, **`0xC0 0xAF`**, and **`0xED 0xA0 0x80`** rejected; `__proto__` identifier rejected; `maxSections = 65` rejected; out-of-bounds `drop_local` slot rejected; untrusted plugin with `CAP_PURE_HOST` rejected.
- **Mechanical Exit Gate**: `BbcAssertTest` passes `100%` (all positive + adversarial fuzz/hardening cases); `0` stub/throw/try/catch/unwrap hits.

---

### Track E: BeepVM Memory, Numerics & Unboxed Flat Bytecode Engine (`WU-24` – `WU-30`)

#### `WU-24`: `VmMemoryConfig` Validation & Compact 32-Bit `HeapRef` Hot Path
- **Depends on**: `WU-01`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmMemory.hx` (new: `VmMemoryConfig`, `VmMemoryLimitError`, `HeapRef`)
  - `packages/beep/src/beep/VmMemoryTest.hx` (new)
- **Exact Implementation Spec**:
  - Implement `VmMemoryConfig` with exact defaults from `vm-memory.md` §3.1:
    - `pageSize = 65536` (64 KiB; power of 2 in `[16 KiB, 1 MiB]`)
    - `initialPages = 4`, `maxPages = 1024`, `maxIslandPages = 256`
    - `maxMemoryBytes = 67108864` (64 MiB; effective ceiling `min(maxMemoryBytes, maxPages * pageSize)`)
    - `maxCallDepth = 1024` (`>= 16`), `maxCompiledBytes = 16777216` (16 MiB, `>= 65536`)
    - `shrinkHighWatermark = 0.70`, `shrinkLowWatermark = 0.25` (`0.0 <= low < high <= 1.0`)
    - `shrinkIdleTicks = 8` (`>= 1`), `minRetainedPages = 2` (`0 <= min <= initialPages`)
    - Companion constants: `MAX_FRAME_BYTES = 262144` (256 KiB), `DEFAULT_MAX_QUEUE_BYTES = 4194304` (4 MiB).
  - Derive `pageShift = log2(pageSize)` and `pageMask = pageSize - 1` once at init.
  - **Hot path uses compact 32-bit `HeapRef`** (`maxMemoryBytes <= 4 GiB`): `addr = (pageId << pageShift) | offset`, `pageId = addr >>> pageShift` (unsigned shift!), `offset = addr & pageMask`.
  - Isolate extended 64-bit `HeapRef` (`(pageId: u32, offset: u32)`) strictly to configs with `maxMemoryBytes > 4 GiB` so the default hot path avoids 64-bit struct/pair overhead.
- **Forbidden Shortcuts**: Do NOT hardcode `16` / `0xFFFF`; derive `pageShift` / `pageMask` from `pageSize`. Do NOT use signed `>>` for `pageId` decoding. Do NOT force 64-bit `HeapRef` onto the default `<= 4 GiB` hot path.
- **Required Positive & Negative Tests**:
  - Positive: Round-trip encode/decode across `pageSize = 16384` (shift 14), `65536` (shift 16), `1048576` (shift 20), high-bit 32-bit `addr` decoded with `>>>`, and isolated extended 64-bit mode.
  - Negative: Non-power-of-2 `pageSize` (e.g. `49152`), out-of-range `pageSize` (`8192` or `2097152`), `shrinkLowWatermark >= shrinkHighWatermark`, `initialPages > maxPages`, and out-of-range compact `pageId`/`offset` all rejected deterministically.
- **Mechanical Exit Gate**: `VmMemoryTest` passes `100%`; `0` stub/unsafe/throw/unwrap hits.

#### `WU-25`: Unboxed L1 Parallel-Array Slot Layout, L2 Slab (`>>>` Bitmap), 8B Header & Iterative `decRef`
- **Depends on**: `WU-24`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmHeap.hx` (new: `VmL1FrameSlots`, `VmPage`, `VmPagedHeap`, `L2Header`)
  - `packages/beep/src/beep/VmMemoryTest.hx`
- **Exact Implementation Spec**:
  - Implement **unboxed L1 parallel-array slot layout** (replacing heap-boxed `Array<VmValue>` enums):
    - `tag: Uint8Array` (or `IntArray` where typed bytes unavailable)
    - `payloadLo: Int32Array`
    - `payloadHi: Int32Array` (and `Float64Array` side array for `f64` values)
    - Stores inline scalars, `Bool`, `Unit`, payloadless `enum`, small inline `Option`/`Result`, compact 32-bit `HeapRef` for L2, and `(index: u32, gen: u32)` for L3 with zero per-slot heap allocation.
  - Implement L2 backing page carrier using pure Boring byte arrays (`Bytes` / typed arrays; zero `unsafe`, zero tracing GC).
  - Implement **8-byte aligned L2 object header**: `typeTag: u16`, `sizeClass: u8`, `flags: u8` (`SHARED`, `FROZEN`, `EXT_VIEW`), `refCount: u32`.
  - Implement **saturating `refCount` semantics**: once `refCount == 0xFFFFFFFF`, both `incRef` and `decRef` are no-ops (immortal sticky object, never wraps to `0`).
  - Implement **iterative worklist `decRef`** (explicit heap-backed stack/worklist, **never** host-stack recursion) for nested L2 records/arrays so arbitrarily deep acyclic graphs cannot overflow the host call stack.
  - Implement Fixed-Slot Size-Class Slab allocator (`totalSize <= pageSize / 2`) with O(1) free list + occupancy bitmap (`allocBitmap`) using **unsigned right-shift (`>>>`)** for all 32-bit signed `Int` bitmap word indexing/shifting + `liveObjects: u32`.
  - Follow the `mimalloc` (MIT)-inspired L2 slab design documented in [`vm-memory.md`](vm-memory.md) §2.2.1: page-sharded single-size-class intrusive 4-byte `free` / `local_free` dual lists with O(1) swap-and-collect on empty `free`, direct `pageIdx = heapRef >>> 16` O(1) page-header lookup (generalized via `>>> pageShift`), and geometric size-class progression with `LargePage` fast path.
  - Validate `freeSlotInPage(pageId, offset)`: verify `offset % slotSize == 0` and `allocBitmap[slotIdx] == 1`; reject misaligned or double-free immediately.
- **Forbidden Shortcuts**: Do NOT use heap-boxed `Array<VmValue>` enums for L1 slots or L2 storage. Do NOT use recursive `decRef`. Do NOT use signed `>>` on 32-bit `Int` bitmaps. Do NOT let `refCount` wrap past `0xFFFFFFFF`.
- **Required Positive & Negative Tests**:
  - Positive: Allocate/free across multiple size classes including slot index 31 (sign bit); verify bitmap + `liveObjects` return to `0`; verify `incRef`/`decRef` at `0xFFFFFFFF` stays `0xFFFFFFFF`; verify iterative `decRef` frees a 20,000-node nested record chain without host stack overflow; verify `markShared()` sets `SHARED` bit in O(1).
  - Negative: Double-free raises deterministic error; misaligned `offset` rejected; exceeding `maxPages`/`maxMemoryBytes` returns `VmMemoryLimitError` without mutating backing arrays.
- **Mechanical Exit Gate**: `VmMemoryTest` passes `100%`; `0` stub/unsafe/throw/unwrap hits.

#### `WU-26`: L2 Whole-Span `LargePage`, Overflow Fast-Reject & Hysteresis Shrink Watermarks
- **Depends on**: `WU-25`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmHeap.hx`
  - `packages/beep/src/beep/VmMemoryTest.hx`
- **Exact Implementation Spec**:
  - When `totalSize > pageSize / 2`, run **overflow fast-reject FIRST**: check `bytes > maxMemoryBytes` **before** computing `ceil(bytes / pageSize) * pageSize`.
  - Allocate contiguous `LargePage` span (`spanPages = ceil(bytes / pageSize)`), storing `spanPages: u32` and `byteLen: u64` on the first page table entry and marking subsequent entries `CONTINUATION`. `HeapRef` always encodes first `pageId` with `offset = 0`; bounds-check accesses against `byteLen`, never `HeapRef.offset`.
  - Released `LargePage` spans return directly to the host allocator (never retained in Free Page Pool).
  - Implement **Hysteresis Shrink**: trigger ONLY when ALL three hold simultaneously: (1) `totalPages > minRetainedPages`, (2) `freePages / totalPages >= shrinkHighWatermark`, (3) held continuously for `shrinkIdleTicks` consecutive ticks. Release excess pages LIFO until `freePages / totalPages <= shrinkLowWatermark` or `totalPages == minRetainedPages`.
- **Forbidden Shortcuts**: Do NOT compute `ceil(bytes / pageSize) * pageSize` before checking `bytes > maxMemoryBytes`. Do NOT retain released `LargePage` spans in the Slab Free Page Pool.
- **Required Positive & Negative Tests**:
  - Positive: Allocate and free a 200 KiB `LargePage` (4 x 64 KiB pages); verify `CONTINUATION` entries and `byteLen`; verify shrink stays dormant for `shrinkIdleTicks - 1` ticks and shrinks accurately on tick `shrinkIdleTicks` down to `shrinkLowWatermark` (respecting `minRetainedPages`).
  - Negative: Oversized request (`Int64.max` / `maxMemoryBytes + 1`) fast-rejects with `VM_MEMORY_LIMIT` and zero overflow; out-of-bounds read past `byteLen` trapped.
- **Mechanical Exit Gate**: `VmMemoryTest` passes `100%`; `0` stub/unsafe/throw/unwrap hits.

#### `WU-27`: L3 Per-Island Generational Arena `(index: u32, gen: u32)` & O(1) Bulk Reclamation (Sync)
- **Depends on**: `WU-24`, `WU-25`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmArena.hx` (new: `VmIslandArena`)
  - `packages/beep/src/beep/VmMemoryTest.hx`
- **Exact Implementation Spec**:
  - Sync mutable `class` handle isolation: allocate mutable `class` instances in a private L3 Arena page set (capped by `maxIslandPages`, default `256`, and contributing to global `maxPages`).
  - Represent handles as `(index: u32, gen: u32)`. Every dereference calls `checkArenaHandle(index, gen)`, verifying `index < slots.length`, `slot.alive`, and `slot.gen == handle.gen`. Mismatch traps with `VM_STALE_ARENA_HANDLE`.
  - On `despawn`, fatal VM Trap, or reset: increment slot generations and return all Arena pages to the Free Page Pool in O(1) page-table operations (immune to intra-island reference cycles).
  - Note: Async `EdgeQueue` 4 MiB quota lives separately in `WU-41` so sync Arena work never blocks on async queues.
- **Forbidden Shortcuts**: Do NOT mix L3 instances into L2 Slab pages. Do NOT reuse a slot index without incrementing `gen`.
- **Required Positive & Negative Tests**:
  - Positive: Cyclic A <-> B mutable `class` objects allocated inside one arena reclaim completely in O(1) on reset/`despawn`.
  - Negative: Accessing a handle after reset or slot recycle traps with `VM_STALE_ARENA_HANDLE`; forged out-of-bounds `index` traps; exceeding `maxIslandPages` fails cleanly without affecting sibling arenas.
- **Mechanical Exit Gate**: `VmMemoryTest` passes `100%`; `0` stub/unsafe/throw/unwrap hits.

#### `WU-28`: SipHash-2-4 Hash Tables, `VmSandboxMeter` & `ExternalBufHandle`
- **Depends on**: `WU-25`, `WU-27`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmSandbox.hx` (new: `SipHash24`, `VmSandboxMeter`, `ExternalBufHandle`)
  - `packages/beep/src/beep/VmMemoryTest.hx`
- **Exact Implementation Spec**:
  - Implement **SipHash-2-4** keyed with a per-VM-instance 128-bit random seed (or deterministic seed in replay tests) for VM `Map`/`Set` hashing to prevent offline O(N^2) HashDoS.
  - Implement `VmSandboxMeter`:
    - `vmFuel`: decremented on every backward branch, function call, host call; linear builtins (`str.concat`, `decode`, `encode`, `Array.sort`, `Bytes.copy`) charge `ceil(workUnits / unitScale)` **before** executing work. Exhaustion traps with `VM_FUEL_EXHAUSTED`.
    - `nativeEpoch`: monotonic cancellation counter checked at host callbacks.
    - `chargeAlloc(bytes)`: meters every L1/L2/L3 allocation including `Bytes`/`Buf` lengths, nesting depth cap **`64`**, and node count cap **`10_000`**.
  - Implement `ExternalBufHandle` table for zero-copy host buffers (`ReadOnlySlice<T>` / `BytesView`), excluded from VM private `maxPages` quota with optional separate external byte cap.
- **Forbidden Shortcuts**: Do NOT use unseeded FNV/DJB2 hashing for VM `Map`/`Set`. Do NOT charge linear builtins a flat `1` fuel unit.
- **Required Positive & Negative Tests**:
  - Positive: Known SipHash-2-4 RFC test vectors match bit-for-bit; different seeds produce distinct hashes; `ExternalBufHandle` serves read-only slices with zero L2 copy.
  - Negative: Infinite loop traps with `VM_FUEL_EXHAUSTED`; large `str.concat` charges proportional fuel before allocating; depth `65` and node count `10_001` rejected by `chargeAlloc`; write attempt on read-only `ExternalBufHandle` rejected.
- **Mechanical Exit Gate**: `VmMemoryTest` (including SipHash-2-4 vectors + sandbox tests) passes `100%`; `0` stub/unsafe/throw/unwrap hits.

#### `WU-29`: `.bbc -> Flat VM Bytecode` Lowering & Literal Opcodes Part 1 (`0x01`–`0x06`, 6 opcodes)
- **Depends on**: `WU-23`, `WU-25`, `WU-28`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmLower.hx` (new: deterministic `.bbc -> Flat VM Bytecode` lowering pass enforcing `maxCompiledBytes = 16 MiB`)
  - `packages/beep/src/beep/VmExec.hx` (new flat integer `switch (op)` dispatch loop with zero per-instruction closure allocation)
- **Exact Implementation Spec**:
  - Implement deterministic lowering from validated `.bbc` (`BODY` expr streams) into linear register/slot bytecode with resolved jump offsets and `vmFuel` checks; reject output exceeding `maxCompiledBytes`.
  - Dispatch via **flat integer `switch (op)`** over pre-decoded integer instruction arrays: zero per-instruction closure allocation, writing directly into unboxed L1 parallel arrays (`tag`/`payloadLo`/`payloadHi`/`Float64Array`).
  - Implement **6 opcodes**: `0x01 const_unit`, `0x02 const_bool`, `0x03 const_i32`, `0x04 const_i64`, `0x05 const_f32`, `0x06 const_f64`.
- **Forbidden Shortcuts**: Do NOT interpret raw AST trees; lower them to flat bytecode. Do NOT allocate closures per instruction. Do NOT emit or execute `OP_NOP` or `OP_FMA`.
- **Required Positive & Negative Tests**:
  - Positive: All 6 opcodes execute into unboxed L1 slots with exact `i32`/`i64`/`f32`/`f64` bit patterns.
  - Negative: Bytecode expansion past `maxCompiledBytes` rejected; invalid `const_bool > 1` trapped.
- **Mechanical Exit Gate**: `VmAssertTest` literal-1 suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-30`: Literal & Numeric Opcodes Part 2 (`0x07`–`0x09`, `0x13`–`0x14`, `0x22`, 6 opcodes)
- **Depends on**: `WU-29`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmExec.hx`
  - `packages/beep/src/beep/VmAssertTest.hx`
- **Exact Implementation Spec**:
  - Implement **6 opcodes**:
    - `0x07 const_decimal128` (`0x01` = 16B BID128 LE, `0x02` = `BODY.ConstPool` idx), `0x08 const_string` (from `BODY.ConstPool`), `0x09 const_bytes` (raw or `DATA (0x0005)` ref).
    - `0x13 unop`, `0x14 binop` (exact panic on integer/Decimal overflow, `-Int32.min`, `Int32.min.abs()`, div/rem by zero; explicit checked/wrapping/saturating flags; NO FMA contraction; canonical `Float` eq/hash `-0.0 -> 0`).
    - `0x22 cast_numeric` (`from`, `toF32`, `toF64`, `toI32Checked`, `toI32Wrapping`).
- **Forbidden Shortcuts**: Do NOT emit or execute `OP_FMA`. Do NOT allow silent wrapping on default integer ops.
- **Required Positive & Negative Tests**:
  - Positive: All 6 opcodes execute with exact `Decimal128` / `BODY.ConstPool` / `DATA` / `v1 mixed` single `.toF32()` narrowing semantics.
  - Negative: `Int32.max + 1` traps (`VM_PANIC`), `1 / 0` traps (`VM_DIV_BY_ZERO`), `-Int32.min` traps.
- **Mechanical Exit Gate**: `VmAssertTest` literal-2/numeric suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

---

### Track F: BeepVM Execution (All Opcode WUs `<= 8` Opcodes), Sync/Async Runtime Split & `TypeVm` Bridge (`WU-31` – `WU-43`)

#### `WU-31`: Binding, Memory/Scope & View Opcodes (`0x0A`–`0x0C`, `0x25`, `0x2D`, `0x2E`, 6 opcodes)
- **Depends on**: `WU-30`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmExec.hx`
  - `packages/beep/src/beep/VmAssertTest.hx`
- **Exact Implementation Spec**:
  - Implement **6 opcodes** directly on unboxed L1 frame slots and L2 paged heap:
    - `0x0A local_get`, `0x0B local_let`, `0x0C local_set` (indexed strictly by pre-resolved `IrVar.id`, enforcing `maxFrameBytes = 256 KiB` per active frame).
    - `0x25 drop_local`: Perceus-style **iterative worklist `decRef`** on L2 (no-op if saturated at `0xFFFFFFFF`; never host-stack recursive); frees Slab slot immediately when `refCount == 0`.
    - `0x2E move_local`: transfers ownership and clears source slot to suppress subsequent `drop_local`.
    - `0x2D slice_view`: creates non-escaping `ReadOnlySlice<T>` / `BytesView` (supporting zero-copy slices over `DATA (0x0005)` and `ExternalBufHandle`).
- **Forbidden Shortcuts**: Do NOT treat `drop_local` or `move_local` as no-ops on BeepVM's private L2 heap. Do NOT use recursive `decRef`.
- **Required Positive & Negative Tests**:
  - Positive: Local allocate -> `move_local` -> `drop_local` returns `liveObjects` to `0` with zero leaks; `slice_view` reads `DATA (0x0005)` with zero L2 heap allocation.
  - Negative: Out-of-bounds `localSlot`, `slice_view` exceeding backing length, and frame exceeding `maxFrameBytes` trap deterministically.
- **Mechanical Exit Gate**: `VmAssertTest` binding/scope suite passes `100%` (verifying `liveObjects == 0` after exit); `0` stub/NOP/throw/unwrap hits.

#### `WU-32`: Aggregate Opcodes Part 1: Fields & Arrays (`0x0D`–`0x12`, 6 opcodes)
- **Depends on**: `WU-25`, `WU-28`, `WU-31`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmExec.hx`
  - `packages/beep/src/beep/VmHeap.hx`
- **Exact Implementation Spec**:
  - Implement **6 opcodes** on L2 paged heap (and L3 Arena when receiver is a mutable `class` handle):
    - `0x0D field_get`, `0x0E field_set` (**valid ONLY on mutable `class` or `inout` local slot; MUST trap/reject on immutable `record`**), `0x0F record_new` (matching `declOrder` for named records).
    - `0x10 array_new` (`collKind`: `0 = Array`, `1 = MutArray`, `2 = Set`), `0x11 index_get`, `0x12 index_set` (CoW check on `refCount == 1` vs `shared == 1`).
- **Forbidden Shortcuts**: Do NOT allow `0x0E field_set` to mutate an immutable `record` even if `refCount == 1`. Do NOT bypass CoW copy when `shared == 1`.
- **Required Positive & Negative Tests**:
  - Positive: Named record field order preserved; CoW `index_set` mutates in-place when unique and clones when `shared == 1`.
  - Negative: `0x0E field_set` on immutable `record` rejected/trapped; `index_get`/`index_set` out of bounds traps (`VM_INDEX_OOB`); stale L3 handle on `field_get`/`field_set` traps (`VM_STALE_ARENA_HANDLE`).
- **Mechanical Exit Gate**: `VmAssertTest` aggregate-1 suite passes `100%` (`liveObjects == 0`); `0` stub/NOP/throw/unwrap hits.

#### `WU-33`: Aggregate Opcodes Part 2: Enums, Tuples & Maps (`0x26`–`0x29`, 4 opcodes)
- **Depends on**: `WU-32`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmExec.hx`
  - `packages/beep/src/beep/VmAssertTest.hx`
- **Exact Implementation Spec**:
  - Implement **4 opcodes**: `0x26 enum_new`, `0x27 tuple_new`, `0x28 tuple_get`, `0x29 map_new` (SipHash-2-4 seeded).
- **Forbidden Shortcuts**: Do NOT use unseeded hashing for `0x29 map_new`.
- **Required Positive & Negative Tests**:
  - Positive: `enum_new` payloads, `tuple_new`/`tuple_get`, and `map_new` with canonical `-0.0` / `NaN` keys execute and free cleanly (`liveObjects == 0`).
  - Negative: Out-of-bounds `tuple_get` and invalid enum tag trap deterministically.
- **Mechanical Exit Gate**: `VmAssertTest` aggregate-2 suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-34`: Control Flow & Call Opcodes Part 1 (`0x15`–`0x1A`, 6 opcodes)
- **Depends on**: `WU-31`, `WU-32`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmLower.hx`
  - `packages/beep/src/beep/VmExec.hx`
- **Exact Implementation Spec**:
  - Implement **6 opcodes**:
    - `0x15 call` (`callKind`: `0 = direct`, `1 = indirect`, `2 = host`, `3 = tail`; tail calls reuse frame within `maxCallDepth`), supporting `inout` slot pass-by-reference.
    - `0x16 block`, `0x17 if_expr`, `0x18 while_loop` (decrements `vmFuel` on backward branch), `0x19 switch_scalar`, `0x1A return_expr`.
  - Enforce `maxCallDepth` (default `1024`) trapping with `VM_STACK_OVERFLOW`.
- **Forbidden Shortcuts**: Do NOT leave unpatched dummy jumps. Do NOT skip `vmFuel` decrement on backward branches or tail calls.
- **Required Positive & Negative Tests**:
  - Positive: Deep tail recursion executes beyond `maxCallDepth`; `inout` mutation visible to caller; `switch_scalar` jumps accurately.
  - Negative: Non-tail infinite recursion traps (`VM_STACK_OVERFLOW`); infinite `while_loop` traps (`VM_FUEL_EXHAUSTED`); unmapped host call rejected.
- **Mechanical Exit Gate**: `VmAssertTest` control-1 suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-35`: Closure & Loop-Exit Opcodes Part 2 (`0x21`, `0x23`–`0x24`, 3 opcodes)
- **Depends on**: `WU-34`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmExec.hx`
  - `packages/beep/src/beep/VmAssertTest.hx`
- **Exact Implementation Spec**:
  - Implement **3 opcodes**:
    - `0x21 lambda` (acyclic L2 closure env; recursive closures reference static `fnIdx` without self-capture).
    - `0x23 break` (with `loopDepth` and optional value), `0x24 continue` (with `loopDepth`).
- **Forbidden Shortcuts**: Do NOT allow closure env self-capture cycles.
- **Required Positive & Negative Tests**:
  - Positive: Nested `break`/`continue` with `loopDepth`; higher-order closures capture L2 values and free them cleanly (`liveObjects == 0`).
  - Negative: Invalid `loopDepth` rejected at load/verify time.
- **Mechanical Exit Gate**: `VmAssertTest` control-2 suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-36`: Beep Native `Option`/`Result`, `match_variant` & `fault_boundary` (`0x1B`–`0x20`, 6 opcodes)
- **Depends on**: `WU-33`, `WU-35`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmExec.hx`
  - `packages/beep/src/beep/VmAssertTest.hx`
- **Exact Implementation Spec**:
  - Implement **6 opcodes**:
    - `0x1B option_none`, `0x1C option_some` (inline on unboxed L1 slots when payload fits).
    - `0x1D result_ok`, `0x1E result_err` (carries static `SourceMapOriginSpan` index).
    - `0x1F match_variant` (verifies variant tag and exact bind arity, binds local slots, releases unused bindings via iterative `drop_local`).
    - `0x20 fault_boundary` (executes `bodyExpr`, routes explicit recoverable `$fault` / budget escape to `handlerExpr`; **never** catches `panic`).
- **Forbidden Shortcuts**: Do NOT let `0x20 fault_boundary` catch `0x2C panic`. Do NOT leave `0x1F match_variant` stubbed.
- **Required Positive & Negative Tests**:
  - Positive: Exhaustive `match_variant` over multi-variant ADTs; `fault_boundary` catches recoverable `Result` / budget fault.
  - Negative: Mismatched variant arity in `match_variant` traps cleanly.
- **Mechanical Exit Gate**: `VmAssertTest` ADT/fault suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-37`: Dynamic Dispatch & `panic` Opcodes (`0x2A`–`0x2C`, 3 opcodes, completing **46/46**)
- **Depends on**: `WU-36`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmExec.hx`
  - `packages/beep/src/beep/VmAssertTest.hx`
- **Exact Implementation Spec**:
  - Implement the final **3 opcodes** (completing all **46/46** canonical opcodes `0x01`–`0x2E`):
    - `0x2A dyn_box`, `0x2B interface_call` (vtable dispatch by `ifaceTypeIdx` + `methodIdx`).
    - `0x2C panic` (immediately triggers VM Trap, unwinds frames, discards uncommitted transactions/outbox, **never** routes to `fault_boundary`).
- **Forbidden Shortcuts**: Do NOT leave `0x2B interface_call` stubbed. Do NOT let `0x20 fault_boundary` intercept `0x2C panic`.
- **Required Positive & Negative Tests**:
  - Positive: `dyn_box` + `interface_call` polymorphic dispatch across multiple concrete types.
  - Negative: `panic` inside `fault_boundary` still traps the VM instance (never invokes `handlerExpr`); missing/mismatched `dyn` method traps cleanly.
- **Mechanical Exit Gate**: Full **46/46** opcode coverage table verified in `VmAssertTest` (every single hex `0x01`–`0x2E` executed with `PASS`); `0` stub/NOP/throw/unwrap hits.

#### `WU-38`: `evalComptimeFnToLiteral` Pure Sandbox Bridge (After `VmExec`)
- **Depends on**: `WU-17`, `WU-37`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/TypeVmBridge.hx` (new; keeps `TypeVm.hx` completely free of `VmExec`/`BbcWriter` imports)
  - `packages/beep/src/beep/TypeVmAssertTest.hx`
- **Exact Implementation Spec**:
  - Implement the `evalComptimeFnToLiteral` bridge by instantiating an **isolated pure-only `VmExec`** configured strictly with `TypeVmConfig`:
    - `maxRecursionDepth = 64`
    - `maxFuel = 100000`
    - **Zero `CAP_PURE_HOST`**, zero IO, zero async/island capabilities
  - Strictly separate this compile-time sandbox `VmExec` from runtime `Vm` instances (which enforce **`executeTypeFns = false`** when loading `.bbc`).
- **Forbidden Shortcuts**: Do NOT import `TypeVmBridge` back into `TypeVm.hx`. Do NOT share mutable state or host capabilities between `evalComptimeFnToLiteral` and runtime `Vm`.
- **Required Positive & Negative Tests**:
  - Positive: Pure comptime helper function evaluates to a literal under `TypeVmConfig` caps (`maxRecursionDepth=64`, `maxFuel=100000`).
  - Negative: Comptime function exceeding depth 64 or fuel 100,000 traps cleanly; comptime function attempting IO or `CAP_PURE_HOST` rejected; runtime `Vm` loading `.bbc` refuses to execute `META.typeFns`.
- **Mechanical Exit Gate**: `TypeVmAssertTest` bridge suite passes `100%`; `grep -nE "import beep\.(Vm|VmExec|BbcWriter|TypeVmBridge)" packages/beep/src/beep/TypeVm.hx` returns `0` matches; `0` stub/TODO/throw/unwrap hits.

#### `WU-39`: **Sync** Lexical LIFO `defer` + Trap Unwind & Perceus RC Ordering
- **Depends on**: `WU-31`, `WU-35`, `WU-37`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmDefer.hx` (new: `DeferStack`, sync trap unwinder)
  - `packages/beep/src/beep/VmExec.hx`
- **Exact Implementation Spec**:
  - On lexical block exit and `?`: execute `DeferStack` in strict **LIFO** order.
  - **Perceus RC + `defer` Ordering**: Variables captured by an active `DeferStack` entry **remain live across `return expr` evaluation** and MUST NOT receive `move_local` or `drop_local` until **after** `defer` finishes executing.
  - On VM Trap (`BeepPanic` or `VM_FUEL_EXHAUSTED`): walk every active call frame's Scope Liveness Map in reverse order, release live L2 refs via iterative worklist `decRef`, and terminate only the offending VM instance (O(1) page reclamation for untrusted plugins).
- **Forbidden Shortcuts**: Do NOT emit/run `drop_local` on a `defer`-captured var during `return expr` evaluation. Do NOT guarantee arbitrary user `defer` execution on `panic` (trap unwind safely reclaims memory).
- **Required Positive & Negative Tests**:
  - Positive: Nested `defer` runs strictly LIFO on block exit, `return` (reading captured var after `return expr` computes), and `?`; `liveObjects == 0` afterward.
  - Negative: Trapped `BeepPanic` leaves zero leaked L2/L3 pages and does not affect a sibling VM instance.
- **Mechanical Exit Gate**: `VmAssertTest` sync defer/trap suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-40`: **Sync** Plugin Sandbox Isolation (`flags & 0x0002`, `CAP_PURE_HOST` Reject, `META.typeFns` Strip)
- **Depends on**: `WU-23`, `WU-28`, `WU-39`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmPlugin.hx` (new: plugin loader sandbox)
  - `packages/beep/src/beep/VmExec.hx`
- **Exact Implementation Spec**:
  - Enforce untrusted plugin sandbox isolation end-to-end when header `flags & 0x0002 != 0` OR host `untrusted: true`:
    - Ignore, strip, and NEVER execute `META.typeFns` (`executeTypeFns = false`).
    - Reject any declaration carrying `CAP_PURE_HOST (0x0002)`.
    - Restrict host capabilities strictly to explicitly wired entries; trap on `panic` without crashing host VM.
  - Decouples sync plugin trywrite **`47-plugin-host-bbc-loader.beep`** from async `island`/`flow`.
- **Forbidden Shortcuts**: Do NOT allow `CAP_PURE_HOST` on untrusted plugins. Do NOT execute `META.typeFns` on runtime `.bbc` load.
- **Required Positive & Negative Tests**:
  - Positive: Valid untrusted plugin loads with `META.typeFns` stripped and runs pure functions inside `vmFuel` / memory quota.
  - Negative: Untrusted plugin with `CAP_PURE_HOST` rejected; untrusted plugin `panic` kills only the plugin VM instance.
- **Mechanical Exit Gate**: `VmAssertTest` plugin sandbox suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-41`: **Async** `EdgeQueue` 4 MiB Quota
- **Depends on**: `WU-27`, `WU-28`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmEdgeQueue.hx` (new: `EdgeQueue`)
  - `packages/beep/src/beep/VmMemoryTest.hx`
- **Exact Implementation Spec**:
  - Enforce `EdgeQueue` byte quota (`DEFAULT_MAX_QUEUE_BYTES = 4 MiB` per edge) charging exact payload bytes through `VmSandboxMeter.chargeAlloc`.
- **Forbidden Shortcuts**: Do NOT allow unbounded queues or omit payload byte accounting.
- **Required Positive & Negative Tests**:
  - Positive: `EdgeQueue` accepts payloads up to 4 MiB and releases byte quota on dequeue.
  - Negative: Enqueue exceeding 4 MiB returns `Full` / quota error without corrupting queue state.
- **Mechanical Exit Gate**: `VmMemoryTest` `EdgeQueue` suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-42`: **Async** `FlowFrame` Suspend/Resume & `Frame Liveness Map`
- **Depends on**: `WU-19`, `WU-39`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmFlow.hx` (new: `FlowFrame` suspend/resume)
  - `packages/beep/src/beep/VmExec.hx`
- **Exact Implementation Spec**:
  - On `await` / `checkpoint` suspend: keep live locals inside `FlowFrame` (enforcing `maxFrameBytes = 256 KiB`), **never** emit/run `drop_local` on handed-off slots, and do NOT run `defer`.
  - On terminal `FlowFrame` exit (`Done`, `Err`, `Cancel`): run `DeferStack` in strict **LIFO** order, then release all remaining live L2 fields indexed by the state's **`Frame Liveness Map`** using iterative worklist `decRef`.
- **Forbidden Shortcuts**: Do NOT run `defer` on `Suspend`/`Yield`. Do NOT double-free handed-off `FlowFrame` locals.
- **Required Positive & Negative Tests**:
  - Positive: Multi-step `flow fn` with `await` + `checkpoint` + nested `defer` runs `defer` strictly LIFO on `Done`, `Err`, and `Cancel`; `liveObjects == 0` afterward.
  - Negative: Frame exceeding `maxFrameBytes = 256 KiB` traps cleanly.
- **Mechanical Exit Gate**: `VmAssertTest` async flow suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

#### `WU-43`: **Async** Island Mailbox, `TransactionOutbox`, `activeFlow` & `BoundedEdge.trySend`
- **Depends on**: `WU-40`, `WU-41`, `WU-42`
- **Target Files & Exact Symbols**:
  - `packages/beep/src/beep/VmIsland.hx` (new: `TransactionOutbox`, `BoundedEdge`, `SendResult`)
  - `packages/beep/src/beep/VmExec.hx`
- **Exact Implementation Spec**:
  - Stage port messages emitted inside `@on` handlers in a `TransactionOutbox`; dispatch together on commit, discard as a batch on rollback (`$fault` or `panic`). Omit Undo Log for statically infallible handlers.
  - Route inbound write ports arriving while an island is suspended at `await` into a bounded `activeFlow` staging mailbox; allow only explicit `readonly` `@on` ports to re-enter.
  - Implement `BoundedEdge.trySend` returning explicit enum `Sent | EvictedOldest | DroppedNewest | Full` with exact drop counters and `DEFAULT_MAX_QUEUE_BYTES = 4 MiB`.
- **Forbidden Shortcuts**: Do NOT dispatch `@on` port messages before transaction commit. Do NOT ignore lossy queue drops silently.
- **Required Positive & Negative Tests**:
  - Positive: Committed `@on` dispatches outbox batch; `BoundedEdge.trySend` reports exact `Sent` / `EvictedOldest` / `DroppedNewest` / `Full` counts; `readonly` port re-enters during `await`.
  - Negative: Rolled-back `@on` discards all staged outbox messages.
- **Mechanical Exit Gate**: `VmAssertTest` island suite passes `100%`; `0` stub/NOP/throw/unwrap hits.

---

### Track G: `brbr` 5-Target Native Lowering & Actual Execution Gates (`WU-44` – `WU-48`)

All five target backends must follow [`lowering-boundary.md`](lowering-boundary.md) (Layer 1 frontend lowering vs Layer 2 shared BIR passes vs Layer 3 thin target emitters, Rule of Two, and mandatory revert rule).

#### `WU-44`: `brbr/targets/ts/` Lowering + `tsc --strict` & Node Execution Gate
- **Depends on**: `WU-04`, `WU-18`
- **Target Files & Exact Symbols**:
  - `packages/brbr/src/brbr/targets/ts/`
- **Exact Implementation Spec**:
  - Consume unified Beep-origin `bir.IrProgram` directly; strip/ignore VM-only `drop_local` / `move_local`.
  - Enforce `v1 mixed` narrowing via `Math.fround` strictly at `Float32` storage/writeback and `@host` boundaries; prohibit FMA contraction.
  - Lower `ReadOnlyInt32View` / `ReadOnlySlice<T>` as type-checked read-only views (explicitly documenting absence of JS memory-page read-only hardware enforcement).
  - Lower `Result<T, E>` as value-based discriminated union (zero `throw`/`try`/`catch` for recoverable errors); `panic` throws unrecoverable exception.
  - Lower `inout` to non-escaping local single-element mutable slot.
- **Forbidden Shortcuts**: Do NOT treat `driver.js gen ts` exit `0` as passing; MUST run `tsc --strict` AND execute generated JS under Node.
- **Required Positive & Negative Tests**:
  - Positive: Value-based `Result`, `Float32` `Math.fround`, `inout`, `match_variant`, and `GraphemeData` compile and execute cleanly under Node.
  - Negative: Verify `tsc --strict` catches mutating `ReadOnlyInt32View`; `0` `throw` on recoverable `Result` paths.
- **Mechanical Exit Gate**: `tsc --strict --noEmit` exits `0` AND **Node execution** of generated output passes `100%`.

#### `WU-45`: `brbr/targets/kotlin/` Lowering + `DATA (0x0005)` `<clinit>` Chunked Loaders + `kotlinc` & JVM Execution Gate
- **Depends on**: `WU-04`, `WU-18`
- **Target Files & Exact Symbols**:
  - `packages/brbr/src/brbr/targets/kotlin/`
- **Exact Implementation Spec**:
  - Consume unified Beep-origin `bir.IrProgram` directly; strip/ignore VM-only `drop_local` / `move_local`.
  - Emit chunked static initializers or lazy `const_bytes` (`0x09`) loaders for `IrDataTable` / `DATA (0x0005)` tables (Unicode 18.0.0 `GraphemeData`, 4,266+ element arrays, hyphenation tables) so generated JVM `<clinit>` methods stay strictly under the **64 KiB** bytecode limit.
  - Lower `ReadOnlySlice` / `BytesView` using `ByteBuffer.asReadOnlyBuffer()` (runtime read-only protection).
  - Lower `inout` to local non-escaping single-element mutable box; `Result<T, E>` as value-based `sealed class`; `Float32` / no-FMA compliant.
- **Forbidden Shortcuts**: Do NOT emit oversized inline arrays inside `<clinit>`. Do NOT claim Kotlin passes from codegen exit `0` alone.
- **Required Positive & Negative Tests**:
  - Positive: Large 128 KiB `IrDataTable` loads cleanly on JVM without `Code too large` `<clinit>` error; `ByteBuffer.asReadOnlyBuffer()` reads zero-copy.
  - Negative: Attempting to write into `ReadOnlySlice` / `BytesView` fails with `ReadOnlyBufferException`.
- **Mechanical Exit Gate**: `kotlinc` exits `0` AND **JVM execution** of generated bytecode passes `100%`.

#### `WU-46`: `brbr/targets/rust/` Lowering + `cargo check --offline` & Binary Execution Gate
- **Depends on**: `WU-08`, `WU-18`
- **Target Files & Exact Symbols**:
  - `packages/brbr/src/brbr/targets/rust/`
- **Exact Implementation Spec**:
  - Consume unified Beep-origin `bir.IrProgram` directly, preserving `declOrder`, `Float32`/no-FMA, and `Result<T, E>` value semantics (zero `.unwrap()` / `.expect(` in emitted code).
  - Map `inout x: T` -> `&mut T`.
  - Map read-only `Bytes` `@host` parameter -> `&[u8]`, return -> `Vec<u8>`.
  - Map cross-island `Sendable` values / CoW -> `Arc<T>` / `Arc::make_mut`; pure read-only `@host class` -> `Send + Sync`; mutable `@host class` / intra-island `class` -> `Rc<RefCell<T>>` (`!Send + !Sync`) with `readDepth` + `writing` lock.
  - Embed zero hidden `OnceLock` landmark table inside Rust `String` (use `Utf16Index` / `Utf16Cursor` on demand).
  - Fix Rust recursive-type `Box<T>` and keyword escaping (`r#gen`) directly in `packages/brbr/src/brbr/targets/rust/`.
- **Forbidden Shortcuts**: Do NOT stop at `cargo check` alone; MUST compile and **execute the generated Rust binary**. Do NOT emit `unsafe`, `.unwrap()`, or `.expect(`.
- **Required Positive & Negative Tests**:
  - Positive: Pure read-only `@host class` compiles across `Send + Sync` bounds; CoW `Arc::make_mut` works; `Utf16Cursor` handles surrogate pairs; generated binary executes cleanly.
  - Negative: `grep` generated Rust for `unsafe|\.unwrap\(|\.expect\(` returns `0` matches.
- **Mechanical Exit Gate**: `cargo check --offline` exits `0`, generated **Rust binary executes** and exits `0`, and `RustBackendTests.hx` passes `100%`.

#### `WU-47`: `brbr/targets/swift/` Lowering + `swiftc` Compile & Binary Execution Gate
- **Depends on**: `WU-04`, `WU-18`
- **Target Files & Exact Symbols**:
  - `packages/brbr/src/brbr/targets/swift/`
- **Exact Implementation Spec**:
  - Consume unified Beep-origin `bir.IrProgram` directly; strip/ignore VM-only `drop_local` / `move_local`.
  - Emit `BeepResult<T, E>` with `.toSwiftResult()` and `.get() throws(E)` interop helpers.
  - Map `inout x: T` -> Swift `inout`.
  - Map BeepVM backing page carrier to `final class Page { var bytes: [UInt8] }` (prevents accidental CoW whole-page copies; zero unsafe pointers).
  - Preserve `Float32` / no-FMA semantics and explicit `declOrder`.
- **Forbidden Shortcuts**: Do NOT stop at `swiftc -typecheck`; MUST compile and **execute the generated Swift binary**. Do NOT use `UnsafeRawPointer`.
- **Required Positive & Negative Tests**:
  - Positive: `BeepResult<T, E>` round-trips through `.toSwiftResult()`; `inout` mutates in place; `Page` mutates without copying backing storage; generated binary executes cleanly.
  - Negative: `grep` generated Swift for `Unsafe|try!|as!` returns `0` matches.
- **Mechanical Exit Gate**: `swiftc` compiles cleanly AND generated **Swift binary executes** and exits `0`.

#### `WU-48`: `brbr/targets/dart/` Lowering + `dart analyze` & Binary Execution Gate
- **Depends on**: `WU-04`, `WU-18`
- **Target Files & Exact Symbols**:
  - `packages/brbr/src/brbr/targets/dart/`
- **Exact Implementation Spec**:
  - Consume unified Beep-origin `bir.IrProgram` directly; strip/ignore VM-only `drop_local` / `move_local`.
  - Unify `Int64`/`UInt64` `@host` ABI across Dart VM and Dart Web on **`fixnum.Int64`**.
  - Reuse a single Isolate-local `Float32List(1)` instance for `v1 mixed` `Float32` narrowing (zero per-op list allocation).
  - Lower `ReadOnlySlice` / `BytesView` to `UnmodifiableInt32ListView` / `UnmodifiableUint8ListView`.
  - Fix any `TAnonymous` typedef resolution bugs directly in `packages/brbr/src/brbr/targets/dart/`.
- **Forbidden Shortcuts**: Do NOT stop at `dart analyze`; MUST **execute the generated Dart program**. Do NOT allocate a new `Float32List(1)` per narrowing operation.
- **Required Positive & Negative Tests**:
  - Positive: `fixnum.Int64` boundary preserves full 64-bit values; `Float32List(1)` narrowing matches TS/Rust bit-for-bit; `UnmodifiableUint8ListView` reads zero-copy; Dart execution passes.
  - Negative: Writing to `UnmodifiableUint8ListView` throws `UnsupportedError`.
- **Mechanical Exit Gate**: `dart analyze` exits `0` with `0` errors AND generated **Dart binary/VM execution** passes `100%`.

---

### Track H: Compact 48/48 Trywrite Execution Batches (15 Sync + 33 Async, `<= 8` per WU) (`WU-49` – `WU-56`)

#### `WU-49`: Sync Trywrite Batch 1 (`23`, `25`, `27`, `30`, `31`, `32`, `34`, `36`, 8 files)
- **Depends on**: `WU-40`, `WU-44`, `WU-45`, `WU-46`, `WU-47`, `WU-48`
- **Target Files & Exact Symbols**:
  - `packages/beep/trywrites/{23-enum-dropdown,25-generic-grid,27-binary-table,30-dual-target-core,31-cow-gc-hotloop,32-result-escape-lowering,34-wire-evolution-and-mono,36-third-party-adapter}.beep`
  - `packages/beep/src/beep/Main.hx` (exits non-zero if any trywrite falls back to parse-only mode)
- **Exact Implementation Spec**:
  - Execute all 8 pure **sync** trywrites through `Lexer -> Parser -> Beep Standalone Typer -> bir.IrProgram -> [BirToBbc -> .bbc -> BbcReader -> BeepVM] AND [brbr -> TS/Kotlin/Rust/Swift/Dart]`.
  - Zero dependency on async WUs (`WU-19`, `WU-41`–`WU-43`).
- **Forbidden Shortcuts**: Do NOT count parse/serialize round-trips as execution. `Main.hx` MUST exit non-zero on parse-only fallback.
- **Required Positive & Negative Tests**:
  - Positive: 8/8 execute cleanly on BeepVM and all 5 native targets with matching outputs.
  - Negative: `32-result-escape-lowering.beep` verifies value-based `Result<T, E>` never escapes via exceptions.
- **Mechanical Exit Gate**: Exact denominator `8/8` executed and verified on BeepVM + 5 native target executions exiting `0`.

#### `WU-50`: Sync Trywrite Batch 2 (`37`, `40`, `42`, `43`, `44`, `47`, `48`, 7 files)
- **Depends on**: `WU-38`, `WU-40`, `WU-44`, `WU-45`, `WU-46`, `WU-47`, `WU-48`
- **Target Files & Exact Symbols**:
  - `packages/beep/trywrites/{37-type-vm-prebake,40-generic-enum-and-grid,42-tiqian-zero-copy-capability,43-ledger-settlement,44-generic-projection-export,47-plugin-host-bbc-loader,48-type-level-router-and-orm}.beep`
- **Exact Implementation Spec**:
  - Execute all 7 pure **sync** trywrites across BeepVM and all 5 native targets (**cumulative sync `15/15`**, zero async dependency):
    - `37-type-vm-prebake.beep`: pure `TypeVmEvaluator` + `TypeVmBridge` (`WU-38`).
    - `42-tiqian-zero-copy-capability.beep`: `v1 mixed` single `.toF32()`, `ReadOnlySlice<Int>` zero-copy, chunked `DATA (0x0005)`.
    - `43-ledger-settlement.beep`: `Decimal128`, `.checkedAdd`, value-based `Result<T, E>`.
    - `47-plugin-host-bbc-loader.beep`: `.bbc` SHA-256 verification, `META.typeFns` strip, untrusted `CAP_PURE_HOST` reject (`WU-40`).
    - `48-type-level-router-and-orm.beep`: closed 7 `TypeVm` combinators, `vis` preservation.
- **Forbidden Shortcuts**: Do NOT fake `GraphemeData` with a tiny stub table. Do NOT skip `47` untrusted rejection tests.
- **Required Positive & Negative Tests**:
  - Positive: 7/7 execute cleanly on BeepVM + 5 native targets (**cumulative sync `15/15`**).
  - Negative: `47` rejects tampered `.bbc` / untrusted `CAP_PURE_HOST`; `43` traps on Decimal overflow.
- **Mechanical Exit Gate**: Exact denominator `7/7` executed on BeepVM + 5 native target executions exiting `0`.

#### `WU-51`: Async Trywrite Batch 1 (`01`, `02`, `03`, `04`, `05`, `06`, `07`, 7 files)
- **Depends on**: `WU-19`, `WU-41`, `WU-42`, `WU-43`, `WU-44`, `WU-45`, `WU-46`, `WU-47`, `WU-48`
- **Target Files & Exact Symbols**:
  - `packages/beep/trywrites/{01-crud-form,02-login-session,03-search-as-you-type,04-paginated-list,05-cart-checkout,06-file-upload,07-chat-feed}.beep`
- **Exact Implementation Spec**:
  - Execute all 7 **async** (`island`/`@on`/`flow`/`await`/`checkpoint`/`race`/`spawn`/`join`/`cancel`/`graph`/`budget`) trywrites across BeepVM and all 5 native targets.
- **Forbidden Shortcuts**: Zero silent file drops, zero stubbed `graph`/`flow` runtime hooks.
- **Required Positive & Negative Tests**:
  - Positive: 7/7 execute cleanly on BeepVM + 5 native targets.
  - Negative: Error-path assertions (`06-file-upload.beep`) verify value-based `Result<T, E>` without exception escape; `03-search-as-you-type.beep` cancels cleanly.
- **Mechanical Exit Gate**: Exact denominator `7/7` executed on BeepVM + 5 native target executions exiting `0`.

#### `WU-52`: Async Trywrite Batch 2 (`08`, `09`, `10`, `11`, `12`, `13`, `14`, 7 files)
- **Depends on**: `WU-19`, `WU-41`, `WU-42`, `WU-43`, `WU-44`, `WU-45`, `WU-46`, `WU-47`, `WU-48`
- **Target Files & Exact Symbols**:
  - `packages/beep/trywrites/{08-offline-sync,09-etl-json-schema,10-reporting-pivot,11-undo-redo-editor,12-long-cpu-job,13-plugin-dynamic-wiring,14-cross-thread-buffer}.beep`
- **Exact Implementation Spec**:
  - Execute all 7 **async** trywrites across BeepVM and all 5 native targets.
- **Forbidden Shortcuts**: Zero silent file drops, zero stubbed `graph`/`flow`/`slot` runtime hooks.
- **Required Positive & Negative Tests**:
  - Positive: 7/7 execute cleanly on BeepVM + 5 native targets.
  - Negative: `08-offline-sync.beep` discards uncommitted outbox on rollback; `09-etl-json-schema.beep` verifies value-based `Result<T, E>`.
- **Mechanical Exit Gate**: Exact denominator `7/7` executed on BeepVM + 5 native target executions exiting `0`.

#### `WU-53`: Async Trywrite Batch 3 (`15`, `16`, `17`, `18`, `19`, `20`, `21`, 7 files)
- **Depends on**: `WU-19`, `WU-41`, `WU-42`, `WU-43`, `WU-44`, `WU-45`, `WU-46`, `WU-47`, `WU-48`
- **Target Files & Exact Symbols**:
  - `packages/beep/trywrites/{15-errors-retries,16-tree-data,17-dashboard-diamond,18-rate-limit,19-two-way-binding,20-toasts,21-saga-workflow}.beep`
- **Exact Implementation Spec**:
  - Execute all 7 **async** trywrites across BeepVM and all 5 native targets.
- **Forbidden Shortcuts**: Zero silent file drops, zero parse-only fallbacks.
- **Required Positive & Negative Tests**:
  - Positive: 7/7 execute cleanly on BeepVM + 5 native targets.
  - Negative: `15-errors-retries.beep` verifies recoverable `Result` / `fault_boundary` without `panic` absorption; `18-rate-limit.beep` reports exact `BoundedEdge.trySend` drop counters; `21` rolls back outbox entries cleanly on `$fault`.
- **Mechanical Exit Gate**: Exact denominator `7/7` executed on BeepVM + 5 native target executions exiting `0`.

#### `WU-54`: Async Trywrite Batch 4 (`22`, `24`, `26`, `28`, `29`, `33`, 6 files)
- **Depends on**: `WU-19`, `WU-41`, `WU-42`, `WU-43`, `WU-44`, `WU-45`, `WU-46`, `WU-47`, `WU-48`
- **Target Files & Exact Symbols**:
  - `packages/beep/trywrites/{22-backend-handler,24-middleware-wrapper,26-paragraph-layout,28-printer,29-cli-tool,33-cross-enclave-flow-align}.beep`
- **Exact Implementation Spec**:
  - Execute all 6 **async** trywrites across BeepVM and all 5 native targets.
- **Forbidden Shortcuts**: Zero silent file drops, zero parse-only fallbacks.
- **Required Positive & Negative Tests**:
  - Positive: 6/6 execute cleanly on BeepVM + 5 native targets.
  - Negative: `33-cross-enclave-flow-align.beep` verifies cross-island `FlowFrame` handoff with `liveObjects == 0`.
- **Mechanical Exit Gate**: Exact denominator `6/6` executed on BeepVM + 5 native target executions exiting `0`.

#### `WU-55`: Async Trywrite Batch 5 (`35`, `38`, `39`, `41`, `45`, `46`, 6 files, incl. `tiqian` CJK `46`)
- **Depends on**: `WU-19`, `WU-41`, `WU-42`, `WU-43`, `WU-44`, `WU-45`, `WU-46`, `WU-47`, `WU-48`
- **Target Files & Exact Symbols**:
  - `packages/beep/trywrites/{35-fanin-backpressure,38-decimal-and-float-policy,39-middleware-without-varargs,41-checkpoint-defer-explicit-emits,45-cancellable-pipeline-feedback,46-tiqian-cjk-layout-engine}.beep`
- **Exact Implementation Spec**:
  - Execute all 6 **async** trywrites across BeepVM and all 5 native targets (**cumulative async `33/33`, total `48/48`**):
    - `38-decimal-and-float-policy.beep`: `Decimal128`, `v1 mixed`, `CORE-MATH <= 0.5 ULP`, no-FMA, `budget`.
    - `46-tiqian-cjk-layout-engine.beep`: `v1 mixed` single `.toF32()`, chunked Unicode 18.0.0 `DATA (0x0005)` `GraphemeData` (no JVM `<clinit>` overflow), `island`/`flow`/`cancel`/`checkpoint`/`spawn`.
- **Forbidden Shortcuts**: Do NOT fake `GraphemeData` with a tiny stub table. Zero silent file drops, zero parse-only fallbacks.
- **Required Positive & Negative Tests**:
  - Positive: 6/6 execute cleanly on BeepVM + 5 native targets (**cumulative `48/48`**).
  - Negative: `38` traps on integer/Decimal overflow; `45` cancels cleanly with `liveObjects == 0`.
- **Mechanical Exit Gate**: Exact denominator `6/6` executed on BeepVM + 5 native target executions exiting `0` (**cumulative `48/48`**).

#### `WU-56`: Final Adversarial Spec-vs-Code Audit & 6-Target Equivalence Sign-Off
- **Depends on**: `WU-49`, `WU-50`, `WU-51`, `WU-52`, `WU-53`, `WU-54`, `WU-55`
- **Target Files & Exact Symbols**:
  - Whole `packages/beep/src/`, `packages/bir/src/`, `packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/`, and `packages/beep/docs/`
- **Exact Implementation Spec**:
  - Run automated anti-stub, anti-exception, anti-`.unwrap`/`.expect`, and zero-reverse-import (`packages/bir/` -> `packages/brbr/`) sweeps across all touched code.
  - Audit every code module line-by-line against `index.md`, `language-spec.md`, `bbc-binary.md`, `vm-memory.md`, and this plan.
  - Verify cross-repo doc alignment with `boring/docs/specs/float-precision-policy.md`.
  - Produce a final **two-bucket report**: (A) zero open real defects, (B) explicit verified external platform boundaries (e.g., JS/TS lacking memory-page runtime read-only protection).
- **Forbidden Shortcuts**: Do NOT ship with any open stub, unverified native compiler/binary execution, or silent denominator reduction.
- **Required Positive & Negative Tests**:
  - Positive: **48/48** trywrites PASS on BeepVM + 5 native target executions; **46/46** opcodes PASS; 100% `BirTests`, `RustBackendTests`, `BbcAssertTest`, `TypeVmAssertTest`, `VmMemoryTest`, `VmAssertTest`.
  - Negative: Zero hits from anti-stub sweep (`OP_NOP`, `OP_FMA`, `// stub`, `// TODO`, and `grep -nE "(^|[^A-Za-z0-9_])(throw|try|catch)\b|\.unwrap\(|\.expect\(" packages/beep/src/beep/*.hx | grep -vE ":[0-9]+:[[:space:]]*(//|\*|/\*)"`) and zero reverse imports in `packages/bir/src/`.
- **Mechanical Exit Gate**: All 5 native compilers + executions exit `0` + BeepVM `48/48` PASS + `0` anti-stub hits.

---

## 4. Complete 48/48 Trywrite Execution Matrix

Every file under `packages/beep/trywrites/` is assigned below with **zero omitted files**, classified programmatically after stripping `//`, `/* ... */`, and string literals against the async construct set (`island`, `@on`, `flow`, `await`, `checkpoint`, `emit`, `race`, `spawn`, `join`, `cancel`, `graph`, `slot`, `budget`). Pure-sync trywrites (**`15/48`**) run in `WU-49`–`WU-50` with **zero dependency on async WUs**; async trywrites (**`33/48`**) run in `WU-51`–`WU-55` depending explicitly on `WU-19` and `WU-41`–`WU-43`. Each entry must pass both **BeepVM execution** (full `Typer -> bir.IrProgram -> BirToBbc -> .bbc -> BbcReader -> BeepVM`) and **5-target native compilation + actual execution** (`tsc --strict` + Node, `kotlinc` + JVM, `cargo check --offline` + binary, `swiftc` + binary, `dart analyze` + Dart VM).

| # | Trywrite File (`packages/beep/trywrites/`) | Mode | Async Constructs / Key Exercised Subsystems | Required WUs | Verification WU |
| --- | --- | --- | --- | --- | --- |
| 01 | `01-crud-form.beep` | Async | `island`, `@on`, `flow`, `await`, `graph`, `budget` | `WU-11`, `WU-13`, `WU-19`, `WU-41`–`WU-43` | `WU-51` |
| 02 | `02-login-session.beep` | Async | `island`, `@on`, `flow`, `await`, `race`, `join`, `cancel`, `graph`, `budget` | `WU-13`, `WU-19`, `WU-41`–`WU-43` | `WU-51` |
| 03 | `03-search-as-you-type.beep` | Async | `island`, `@on`, `flow`, `await`, `cancel`, `graph`, `budget` | `WU-19`, `WU-41`–`WU-43` | `WU-51` |
| 04 | `04-paginated-list.beep` | Async | `island`, `@on`, `flow`, `await`, `race`, `graph`, `budget` | `WU-19`, `WU-25`, `WU-41`–`WU-43` | `WU-51` |
| 05 | `05-cart-checkout.beep` | Async | `island`, `@on`, `flow`, `await`, `race`, `cancel`, `graph` | `WU-14`, `WU-19`, `WU-30`, `WU-41`–`WU-43` | `WU-51` |
| 06 | `06-file-upload.beep` | Async | `island`, `@on`, `flow`, `await`, `checkpoint`, `spawn`, `join`, `cancel`, `graph` | `WU-19`, `WU-28`, `WU-41`–`WU-43` | `WU-51` |
| 07 | `07-chat-feed.beep` | Async | `island`, `@on`, `flow`, `await`, `graph` | `WU-19`, `WU-41`–`WU-43` | `WU-51` |
| 08 | `08-offline-sync.beep` | Async | `island`, `@on`, `flow`, `await`, `race`, `graph` | `WU-19`, `WU-41`–`WU-43` | `WU-52` |
| 09 | `09-etl-json-schema.beep` | Async | `island`, `@on`, `flow`, `checkpoint`, `graph` | `WU-11`, `WU-19`, `WU-23`, `WU-41`–`WU-43` | `WU-52` |
| 10 | `10-reporting-pivot.beep` | Async | `island`, `@on`, `flow`, `checkpoint`, `join`, `cancel`, `graph`, `budget` | `WU-19`, `WU-28`, `WU-33`, `WU-41`–`WU-43` | `WU-52` |
| 11 | `11-undo-redo-editor.beep` | Async | `island`, `@on`, `cancel`, `graph`, `budget` | `WU-07`, `WU-16`, `WU-19`, `WU-41`–`WU-43` | `WU-52` |
| 12 | `12-long-cpu-job.beep` | Async | `island`, `@on`, `flow`, `await`, `checkpoint`, `cancel`, `graph`, `budget` | `WU-19`, `WU-28`, `WU-41`–`WU-43` | `WU-52` |
| 13 | `13-plugin-dynamic-wiring.beep` | Async | `island`, `@on`, `flow`, `await`, `race`, `spawn`, `graph`, `slot` | `WU-12`, `WU-19`, `WU-37`, `WU-41`–`WU-43` | `WU-52` |
| 14 | `14-cross-thread-buffer.beep` | Async | `island`, `@on`, `graph` | `WU-16`, `WU-19`, `WU-28`, `WU-41`–`WU-43` | `WU-52` |
| 15 | `15-errors-retries.beep` | Async | `island`, `@on`, `flow`, `await`, `race`, `spawn`, `graph`, `budget` | `WU-13`, `WU-19`, `WU-36`, `WU-41`–`WU-43` | `WU-53` |
| 16 | `16-tree-data.beep` | Async | `island`, `@on`, `flow`, `await`, `spawn`, `graph` | `WU-04`, `WU-19`, `WU-36`, `WU-41`–`WU-43` | `WU-53` |
| 17 | `17-dashboard-diamond.beep` | Async | `island`, `@on`, `graph` | `WU-19`, `WU-41`–`WU-43` | `WU-53` |
| 18 | `18-rate-limit.beep` | Async | `island`, `@on`, `flow`, `await`, `spawn`, `graph` | `WU-19`, `WU-41`–`WU-43` | `WU-53` |
| 19 | `19-two-way-binding.beep` | Async | `island`, `@on`, `graph` | `WU-19`, `WU-41`–`WU-43` | `WU-53` |
| 20 | `20-toasts.beep` | Async | `island`, `@on`, `cancel`, `graph`, `budget` | `WU-19`, `WU-41`–`WU-43` | `WU-53` |
| 21 | `21-saga-workflow.beep` | Async | `island`, `@on`, `flow`, `await`, `race`, `spawn`, `graph` | `WU-19`, `WU-41`–`WU-43` | `WU-53` |
| 22 | `22-backend-handler.beep` | Async | `island`, `@on`, `flow`, `await`, `race`, `spawn`, `graph` | `WU-13`, `WU-19`, `WU-34`, `WU-41`–`WU-43` | `WU-54` |
| 23 | `23-enum-dropdown.beep` | Sync | `@open enum`, `match_variant` exhaustiveness | `WU-04`, `WU-11`, `WU-36` | `WU-49` |
| 24 | `24-middleware-wrapper.beep` | Async | `flow`, `await` | `WU-16`, `WU-19`, `WU-35`, `WU-41`–`WU-43` | `WU-54` |
| 25 | `25-generic-grid.beep` | Sync | Generics, turbofish `::<>`, `declOrder` | `WU-10`, `WU-32`, `WU-34` | `WU-49` |
| 26 | `26-paragraph-layout.beep` | Async | `island`, `@on` | `WU-14`, `WU-19`, `WU-30`, `WU-41`–`WU-43` | `WU-54` |
| 27 | `27-binary-table.beep` | Sync | `Bytes`, `const_bytes`, `slice_view` | `WU-03`, `WU-30`, `WU-31` | `WU-49` |
| 28 | `28-printer.beep` | Async | `join` | `WU-19`, `WU-22`, `WU-30`, `WU-41`–`WU-43` | `WU-54` |
| 29 | `29-cli-tool.beep` | Async | `join` | `WU-13`, `WU-19`, `WU-34`, `WU-41`–`WU-43` | `WU-54` |
| 30 | `30-dual-target-core.beep` | Sync | 6-target pure-value equivalence | `WU-40`, `WU-44`–`WU-48` | `WU-49` |
| 31 | `31-cow-gc-hotloop.beep` | Sync | `inout` 5-rule, `containsCowContainer`, CoW | `WU-06`, `WU-07`, `WU-15`, `WU-16`, `WU-32` | `WU-49` |
| 32 | `32-result-escape-lowering.beep` | Sync | `resultEscape = valueResult`, zero throw | `WU-02`, `WU-13`, `WU-36` | `WU-49` |
| 33 | `33-cross-enclave-flow-align.beep` | Async | `island`, `@on`, `flow`, `await` | `WU-19`, `WU-41`–`WU-43` | `WU-54` |
| 34 | `34-wire-evolution-and-mono.beep` | Sync | `@codec`, `EXT_*` safe-skip, monomorphization | `WU-11`, `WU-23`, `WU-44`–`WU-48` | `WU-49` |
| 35 | `35-fanin-backpressure.beep` | Async | `island`, `@on`, `flow`, `graph` | `WU-19`, `WU-41`–`WU-43` | `WU-55` |
| 36 | `36-third-party-adapter.beep` | Sync | `@host`, `origin` tags, orphan rule | `WU-12`, `WU-16`, `WU-46` | `WU-49` |
| 37 | `37-type-vm-prebake.beep` | Sync | Pure `TypeVmEvaluator`, `preBake`, `TypeVmBridge` | `WU-17`, `WU-22`, `WU-38` | `WU-50` |
| 38 | `38-decimal-and-float-policy.beep` | Async | `budget` | `WU-13`, `WU-14`, `WU-19`, `WU-30`, `WU-41`–`WU-43` | `WU-55` |
| 39 | `39-middleware-without-varargs.beep` | Async | `flow`, `await` | `WU-11`, `WU-19`, `WU-35`, `WU-41`–`WU-43` | `WU-55` |
| 40 | `40-generic-enum-and-grid.beep` | Sync | Generic ADTs, `enum_new`, `match_variant` | `WU-04`, `WU-33`, `WU-36` | `WU-50` |
| 41 | `41-checkpoint-defer-explicit-emits.beep` | Async | `island`, `@on`, `flow`, `checkpoint`, `spawn`, `cancel`, `graph`, `budget` | `WU-19`, `WU-41`–`WU-43` | `WU-55` |
| 42 | `42-tiqian-zero-copy-capability.beep` | Sync | `ReadOnlySlice<Int>`, `v1 mixed` `.toF32()`, `DATA (0x0005)` | `WU-03`, `WU-14`, `WU-31`, `WU-45` | `WU-50` |
| 43 | `43-ledger-settlement.beep` | Sync | `Decimal128`, `.checkedAdd`, value-based `Result` | `WU-13`, `WU-14`, `WU-30` | `WU-50` |
| 44 | `44-generic-projection-export.beep` | Sync | `Target { ..src }`, `user - "password"`, `vis` | `WU-11`, `WU-17`, `WU-21` | `WU-50` |
| 45 | `45-cancellable-pipeline-feedback.beep` | Async | `island`, `@on`, `flow`, `await`, `checkpoint`, `cancel`, `graph`, `budget` | `WU-19`, `WU-41`–`WU-43` | `WU-55` |
| 46 | `46-tiqian-cjk-layout-engine.beep` | Async | `island`, `@on`, `flow`, `checkpoint`, `spawn`, `cancel` | `WU-03`, `WU-14`, `WU-19`, `WU-41`–`WU-43`, `WU-45`, `WU-48` | `WU-55` |
| 47 | `47-plugin-host-bbc-loader.beep` | Sync | `.bbc` load/SHA-256, `META.typeFns` strip, untrusted `CAP_PURE_HOST` reject | `WU-22`, `WU-23`, `WU-40` | `WU-50` |
| 48 | `48-type-level-router-and-orm.beep` | Sync | Closed 7 `TypeVm` combinators, `vis` preservation | `WU-17`, `WU-21`, `WU-22`, `WU-38` | `WU-50` |

---

## 5. Key Architectural Decisions, Risk Matrix & Final Ship-Readiness Gate

### 5.1 Risk & Invariance Matrix

| Invariant / Risk Area | Enforcement Mechanism | Primary Consumer / Boundary | Verification WUs |
| --- | --- | --- | --- |
| Unified `bir.IrProgram` & pure `bir.analysis.*` boundary | `packages/typer/` and Beep Standalone Typer both emit `bir.IrProgram` (`packages/bir/`); zero reverse imports into `packages/brbr/`; exact `FloatRole` (`FRNone`..`FRIntToFloat`) & `IrVar`; existing `IrDataTable` extended optionally; `CapFlags.CAP_ASYNC = 0x0020` reused | `packages/bir/`, `packages/brbr/`, `BirToBbc`/`BbcReader` | `WU-02`–`WU-08`, `WU-21` |
| `TypeVm` ↔ `Vm`/`BbcWriter` cycle freedom & isolation | Pure closed `TypeVmEvaluator` (zero `Vm`/`BbcWriter` imports; `memoKey` includes `currentModule`/`visibilityContext`; `maxCacheEntries`/`maxKeyLength`; `fields()` alias fix; `checkRecordCycles` generic fix); isolated `evalComptimeFnToLiteral` sandbox bridge after `VmExec`; runtime `Vm` enforces `executeTypeFns = false` | `TypeVm.hx`, `TypeVmBridge.hx`, `VmExec.hx` | `WU-17`, `WU-38`, `WU-40` |
| Opcode divergence (`BbcWriter.hx` 58 vs spec 46) | Delete legacy `0x01` `OP_NOP`, `0x25` `OP_FMA`, `0x2E`–`0x3A`; lock exact canonical `0x01`–`0x2E` with `0x25 = drop_local`; keep `TypeVmAssertTest`/`VmAssertTest` green in lockstep | `BbcWriter.hx`, `BbcReader.hx`, `Vm.hx`, `VmLower.hx`, `VmExec.hx` | `WU-20`, `WU-29`–`WU-37` |
| Unboxed VM performance & stack safety | Parallel unboxed L1 arrays (`tag`/`payloadLo`/`payloadHi`/`Float64Array`), flat integer switch dispatch, unsigned `>>>` 32-bit bitmap shifts, compact 32-bit `HeapRef` hot path, iterative worklist `decRef` | `VmMemory.hx`, `VmHeap.hx`, `VmExec.hx` | `WU-24`, `WU-25`, `WU-29`, `WU-31` |
| Perceus RC + `defer` ordering | Variables captured by active `DeferStack` remain live across `return expr` evaluation (no `move_local`/`drop_local` until after `defer` runs) | `BirVerify.hx`, `bir.analysis.LivenessMove`, `TyperLowerSync.hx`, `VmDefer.hx` | `WU-04`, `WU-05`, `WU-18`, `WU-39` |
| Value-based error propagation & `.unwrap`/`.expect` ban | `std.Result<T, E>` everywhere; `throw`/`try`/`catch` banned in Beep frontend/runtime; `.unwrap`/`.expect`/`checked { ... }` permanently banned | Frontend & 6 runtime targets | `WU-13`, `WU-36`, `WU-44`–`WU-48` |
| Incremental cache invalidation & hash distinction | `POOL (0x0002)` holds interface-grade entries only; body literals live in `BODY.ConstPool`; `SMAP (0x0004)` isolates paths; `.bbc` `signatureHash` (16B / 32 hex) distinct from `SynRecord_<16-hex>` (8B / 16 hex) | `BirToBbc.hx`, `BbcReader.hx`, `haxe.crypto.Sha256` | `WU-17`, `WU-22` |
| JVM 64 KiB `<clinit>` overflow on Unicode tables | Extended `IrDataTable` / `DATA (0x0005)` chunked loaders + `const_bytes` (`0x09`) | Kotlin/JVM backend & `std.text.Grapheme` | `WU-03`, `WU-45`, `WU-50` (`42`), `WU-55` (`46`) |
| `Float32` cross-target rounding divergence | `v1 mixed` (`f32` value, `f64` accumulator, single `.toF32()` writeback), `CORE-MATH <= 0.5 ULP`, no FMA contraction, TS `Math.fround`, Dart `Float32List(1)` | All 5 native targets & BeepVM | `WU-14`, `WU-30`, `WU-44`–`WU-48`, `WU-50`, `WU-55` |
| L2/L3 memory safety & untrusted plugin escape | 64 KiB paged linear memory, 8B header, saturating `refCount = 0xFFFFFFFF`, L3-in-L2 ban, `(index, gen)` Arena, SipHash-2-4, `vmFuel`, `META.typeFns` strip, `CAP_PURE_HOST` reject, `panic` -> Trap | BeepVM (in Boring) | `WU-23`, `WU-24`–`WU-28`, `WU-40`, `WU-50` (`47`) |
| Deadlock or aliasing corruption in concurrency/borrows | Static Wait-For Graph cycle check on `activeFlow` write ports, 5 `inout` exclusivity rules, Transaction Outbox, `readDepth`+`writing` lock | Standalone Typer & runtime islands | `WU-06`, `WU-07`, `WU-15`, `WU-16`, `WU-19`, `WU-43` |
| Post-WU quality regression | Mandatory separate independent read-only QC subagent after every WU (`§2.7`); any P0/P1 blocks commit | Every WU `WU-01`–`WU-56` | `§2.7` |

### 5.2 Final Ship-Readiness Gate (All Must Be True Simultaneously)

1. All 5 canonical docs (`index.md`, `language-spec.md`, `bbc-binary.md`, `vm-memory.md`, `implementation-plan.md`) agree with **0 contradictions** on: 12B Header, 46 opcodes (`0x01`–`0x2E`), `POOL` vs `BODY.ConstPool` isolation, unified `bir.IrProgram` (`packages/bir/`), dual consumers (`packages/brbr/` and `BirToBbc -> .bbc -> BbcReader -> BeepVM`), and explicit `Result<T, E>` + `.checked*` arithmetic.
2. **46/46** canonical opcodes (`0x01`–`0x2E`) are implemented and executed in `VmExec.hx` and pass `VmAssertTest` with `0` `OP_NOP`/`OP_FMA`/stub handlers.
3. **48/48** `packages/beep/trywrites/*.beep` files (15 sync + 33 async) execute cleanly on BeepVM and all 5 native targets (compile + **actual execution**: `tsc --strict` + Node, `kotlinc` + JVM, `cargo check --offline` + binary, `swiftc` + binary, `dart analyze` + Dart VM); `Main.hx` exits non-zero on any parse-only fallback.
4. `tiqian` trywrites (`42`, `46`) validate `v1 mixed` single `.toF32()` writeback, `ReadOnlySlice<Int>` zero-copy interop, and chunked Unicode 18.0.0 `DATA (0x0005)` `GraphemeData` tables with no JVM `<clinit>` overflow.
5. Plugin trywrite (`47`) validates `.bbc` header/directory/`SHA-256` verification, `META.typeFns` non-execution (`executeTypeFns = false`), and untrusted `CAP_PURE_HOST` rejection.
6. Zero matches across `packages/beep/src/` for `OP_NOP`, `OP_FMA`, `// stub`, `// TODO`, `.unwrap(`, `.expect(`, and recoverable `throw`/`try`/`catch` (verified via `grep -nE "(^|[^A-Za-z0-9_])(throw|try|catch)\b|\.unwrap\(|\.expect\(" packages/beep/src/beep/*.hx | grep -vE ":[0-9]+:[[:space:]]*(//|\*|/\*)"`); zero reverse imports from `packages/bir/src/` into `packages/brbr/`.

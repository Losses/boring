# `beep-bbc` Sectioned Binary Format Specification (`formatVersion = 1`)

> **Status**: Normative specification (single-version `beep-bbc`, `formatVersion = 1`).
> **Canonical extension**: `.bbc` (one file per module; `.bmeta` and `.bbody` are **logical sections** inside the `.bbc` container and are not separate file extensions).
> **Forward compatibility**: Extensions are added as length-prefixed optional `EXT_*` sections (`sectionFlags & 0x0001 != 0`).
> **Debug view**: `.bbc.json` is a non-normative `--emit-debug-ir` inspection view.

---

## 1. Architecture Boundaries

This format is the canonical serialized bytecode container emitted from the unified **`bir.IrProgram`** (`packages/bir/`) IR shared by **`packages/typer/`** (Boring Typer) and the **Beep Standalone Typer** (`typerHost: "independent-beep-typer"`). The unified `bir.IrProgram` pipeline serves **two downstream consumers**:

1. **Consumer A: Native Five-Target Codegen (`packages/brbr/`)**
   - `packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/` consumes `bir.IrProgram` directly (stripping/ignoring BeepVM-only lifecycle annotations such as `drop_local` / `move_local` where GC or native ownership applies).
   - Unicode `GraphemeData` tables are represented as `IrDataTable` entries (and stored in `.bbc` `DATA (0x0005)` for BeepVM/chunked loading); they are never emitted inline inside `<clinit>` or generated source arrays.
2. **Consumer B: Beep Bytecode VM (`.bbc`, `BBBC` v1)**
   - `BirToBbc` emits single-version `.bbc` (`META + POOL + BODY`, plus optional `SMAP`/`DATA`) from `bir.IrProgram` (`irTransport: "sectioned-binary-bbc"`).
   - Implemented in **Boring** (`implementationLang: "boring"`, `memoryModel: "self-managed-paged-linear-memory"`, see `vm-memory.md`).
   - `BbcReader` validates and loads `.bbc` through Boring `BytesInput`; BeepVM runs a deterministic `.bbc -> Flat VM Bytecode` lowering pass and executes plugins inside the BeepVM sandbox on L1/L2/L3 paged linear memory under `vmFuel` and memory quotas.
   - Untrusted plugins (`flags & 0x0002` or host `untrusted: true`) follow strict load-time verification rules defined in Section 8.2.

---

## 2. Endianness, Alignment, and File Header

- **Byte order**: Strictly **Little-Endian** throughout, matching Haxe `haxe.io.BytesInput` default (`bigEndian = false`).
- **Section alignment**: Every section payload `offset` is **4-byte aligned**, padded with `0x00` bytes between sections when needed (0 to 3 zero bytes).
- **Container Header (12 bytes, aligned to 4 bytes)**:

| Offset | Size | Field | Type | Value / Rule |
| --- | --- | --- | --- | --- |
| `0` | `4` | `magic` | `[u8; 4]` | ASCII `"BBBC"` (`0x42 0x42 0x42 0x43`) |
| `4` | `2` | `formatVersion` | `u16` LE | Must be `1` |
| `6` | `2` | `flags` | `u16` LE | Bit 0 (`0x0001`): `hasDebugSmap`; Bit 1 (`0x0002`): `untrustedPlugin`; Bits 2..15: must be `0` |
| `8` | `2` | `sectionCount` | `u16` LE | Number of entries in Section Directory (`>= 3`) |
| `10` | `2` | `reserved` | `u16` LE | Must be `0` (aligns Section Directory at offset `12`) |

> Readers MUST reject any file shorter than 12 bytes, any `magic != "BBBC"`, any `formatVersion != 1`, any unknown flag bit in `flags & ~0x0003 != 0`, any `sectionCount < 3`, or any `reserved != 0`.

---

## 3. Section Directory (`16 * sectionCount` bytes)

Immediately follows the Header at byte offset `12`. Each entry is **16 bytes**:

| Offset | Size | Field | Type | Value / Rule |
| --- | --- | --- | --- | --- |
| `0` | `2` | `sectionId` | `u16` LE | `0x0001 = META`, `0x0002 = POOL`, `0x0003 = BODY`, `0x0004 = SMAP` (optional), `0x0005 = DATA` (optional), `0x0100+ = EXT_*` |
| `2` | `2` | `sectionFlags` | `u16` LE | Bit 0 (`0x0001`): `optional` (`1` = safe to skip if unknown); Bits 1..15: must be `0` |
| `4` | `4` | `offset` | `u32` LE | Byte offset from start of file; 4-byte aligned and `>= 12 + 16 * sectionCount` |
| `8` | `4` | `length` | `u32` LE | Exact payload length in bytes (excluding 0 to 3 bytes of zero inter-section alignment padding) |
| `12` | `4` | `reserved` | `u32` LE | Must be `0` |

### Bounds, Ordering, and Safe-Skip Rules (`EXT_*`)

- Readers validate with checked arithmetic that `offset + length <= fileLength`, that every `offset` is 4-byte aligned and `>= 12 + 16 * sectionCount`, and that no two sections overlap.
- Directory entries MUST have **unique `sectionId` values** and **strictly ascending `offset` order**.
- Required sections (`META`, `POOL`, `BODY`) must appear **exactly once** each; `META` and `POOL` are mandatory for type checking, and `BODY` is mandatory for code generation and VM loading.
- If `SMAP (0x0004)` is present, header flag `hasDebugSmap (0x0001)` MUST be consistent with section presence.
- **Unknown `EXT_*` (`sectionId >= 0x0100`)**:
  - If `sectionFlags & 0x0001 != 0` (`optional`), readers **must skip** the section safely purely by advancing past directory `offset + length` without failing or parsing any payload bytes (the `EXT_*` UTF-8 name header applies only when a reader recognizes and consumes that `EXT_*` section).
  - If `sectionFlags & 0x0001 == 0` (required), readers **must fail closed** with an unsupported-required-section error.
- This single-version container mechanism keeps `formatVersion = 1` forward-compatible for debug symbols, doc comments, and fine-grained source maps.
- **Decoder hardening invariants**:
  - Enforce hard caps on `maxSections` (default `64`), `maxTlvNodes`, and `maxTlvDepth` (default `128`) to prevent DoS amplification.
  - Verify **zero trailing bytes** past the last section's 4-byte aligned end.
  - Verify **zeroed (`0x00`) inter-section alignment padding bytes** and **zero trailing padding bytes** beyond the aligned end.
  - Verify **no unmapped inter-section gaps** between consecutive aligned sections.
  - Reject any non-zero bit in `sectionFlags & ~0x0001` or `reserved`.
  - Decode maps and records into null-prototype containers (`Object.create(null)`) blocking `__proto__`, `constructor`, `prototype`, and `__defineGetter__`.
  - Decode all UTF-8 strings with **strict `fatal: true`** semantics so malformed byte sequences are rejected (no `U+FFFD` replacement).
  - Validate all cross-section and `BODY` operand bounds (`typeIdx`, `stringIdx`, `fieldIdx`, `fnIdx`, `dataIdx`, `localSlot` including `drop_local` `0x25`, `exprIdx`, `branchTarget`, calls, variants, jumps, `POOL` indices, and `BODY.ConstPool` indices) before lowering or execution.

---

## 4. Integrity Hashes (`SHA-256`, truncated to first 16 bytes / 32 hex chars)

Every module carries three deterministic integrity digests computed uniformly with **128-bit `SHA-256`** (truncated to the **first 16 bytes**, rendered as 32 lowercase hex characters in debug views):

| Digest | Input Bytes | Purpose |
| --- | --- | --- |
| `signatureHash` | `sha256(META \|\| POOL)[0..16]` | Drives incremental downstream invalidation; covers `META` exported `const` digests, exported `DATA` digests, `compilerSemanticsHash`, and `TypeVmConfig`; **excludes `SMAP` (`0x0004`) and `BODY` (including `BODY.ConstPool`)** so comment, whitespace, path, line-number, or function-body string-literal edits never invalidate downstream caches |
| `bodyHash` | `sha256(BODY)[0..16]` | Detects implementation-only edits (including `BODY.ConstPool`) without forcing downstream re-typechecking |
| `contentHash` | `sha256(META \|\| POOL \|\| BODY)[0..16]` | Flat concatenation giving full canonical module identity in `LinkManifest` and build caches |

> Alignment padding bytes, optional `SMAP (0x0004)`, and optional `EXT_*` sections are **excluded** from `signatureHash`, `bodyHash`, and `contentHash`.
> **Canonical ordering and cache key**: `signatureHash` MUST preserve explicit declaration order (`declOrder: u32`) for named `record` fields and `enum` variants (lexicographical sorting applies **only** to anonymous structural records), and MUST include `openEnum`, canonicalized wire/ABI `meta` attributes (`@codec`, `@host`, `@structuralDerive`, `@pureHost`), `capFlags`, `vis`, exported `const` value digests, exported `DATA (0x0005)` table digests, and field default/bound signatures. `ImportEntry` and `LinkManifestModule` MUST pin each upstream module's `signatureHash` and fail closed on any link-time mismatch. The active `compilerSemanticsHash` and `TypeVmConfig` (`maxRecursionDepth`, `maxFuel`, `maxCacheEntries`, `maxKeyLength`) are part of the build cache key.

---

## 5. Logical Section Contents

### 5.1 `META` (`0x0001`): Module Interface, Capabilities, and Extension Summaries

Downstream type checking reads **`META + POOL` only** and skips `BODY` with **zero parsing** (seeking straight via the Section Directory).

Contains:
- Canonical module name (`POOL` index), package name (`POOL` index), and module `flags`.
- `compilerSemanticsHash` (16B SHA-256) and `TypeVmConfig` parameter digest (16B SHA-256) so upgrading compiler semantics or type VM limits never causes stale cache hits.
- Imports table (`ImportEntry`): referenced canonical module names and pinned upstream `signatureHash` digests; link-time mismatch fails closed.
- Exports table (functions, records, classes, enums, interfaces, constants) carrying explicit member declaration order indices (**`declOrder: u32`**) and typed capability flags per declaration (**`capFlags: u16`**):
  - `CAP_EXTERN = 0x0001`
  - `CAP_PURE_HOST = 0x0002` (rejected at load time for untrusted plugins)
  - `CAP_WRITES = 0x0004`
  - `CAP_SENDABLE = 0x0008`
  - `CAP_SEALED = 0x0010`
  - `CAP_ASYNC = 0x0020`
- Exported `const` value digests and exported `DATA (0x0005)` table digests (included in `signatureHash`).
- **`typeFns` table**: Exported compile-time `TypeVmEvaluator` IR and its transitive pure helper functions (included in `signatureHash`) so cross-package compile-time type functions execute during compilation without loading `BODY`. **Security rule**: The BeepVM runtime loader **ignores, strips, and NEVER executes `META.typeFns`** on untrusted `.bbc` plugins (`executeTypeFns = false`).
- Named type and interface declarations (including `@:valueType` single-field newtype flags, `@open enum` markers, `CanonicalKey`, `@structuralDerive`, and `where disjoint` / `where allFields` rule summaries).
- **Four Beep Extension Summaries** carried as first-class fields:
  1. `ownership` (`owned` / `borrowed` / `shared` / `nonEscapingView` / `inout`)
  2. `floatRole` (`Value` / `Accumulator` / `Bits` / `Wire` / `NumericHelper` / `IntToFloat`)
  3. `resultEscape` (`valueResult`: unified value-based `Result<T, E>` with zero exception-channel escape)
  4. `nonEscapingMut` (local `MutArray`/`MutMap` and non-escaping `ReadOnlySlice<T>` proofs)
- Boundary descriptors: `sendable` proofs and explicit module-boundary `emits(...)` / `emits(any)` signatures.
- Digest slots: `signatureHash` (16B), `bodyHash` (16B), `contentHash` (16B).

### 5.2 `POOL` (`0x0002`): Shared Interface Pool

Contains **strictly module-interface** deduplicated tables. Source file paths belong **exclusively in `SMAP (0x0004)`** (never in `POOL` or `META`), and function-body-private local variable names, body string literals, decimal literals, and body-only debug strings belong **exclusively in `BODY.ConstPool`** or optional `SMAP`/`EXT_*` sections:

- Interface UTF-8 string interning pool (symbol names, field names, attribute names; indexed by ULEB128).
- Canonical type descriptor pool (anonymous records sorted lexicographically by field name with `Rec_<sorted_fields>_<16-hex-hash>` naming; named records preserve explicit `declOrder: u32`).
- Field signature and function signature descriptors.
- Public `SourceMapOriginSpan` index references compatible with `tiqian`'s `trace-emit-origin.mjs` / `EmitOriginMap v3` (with absolute file paths isolated inside `SMAP (0x0004)` so moving a workspace directory never invalidates `signatureHash`).

### 5.3 `BODY` (`0x0003`): Lowered Function Bodies and `BODY.ConstPool`

All `island`, `@on`, `flow fn`, `defer`, and `graph` constructs are **already lowered** by the Beep frontend before entering `.bbc`. `BODY` contains:

1. **`BODY.ConstPool` (Body-Private Constant Pool)**: Deduplicated UTF-8 string literals, canonical decimal strings, and `Bytes` blobs used inside function bodies (indexed by ULEB128 `bodyConstIdx`). Because `BODY.ConstPool` lives inside `BODY`, editing a log message or UI string literal inside a function updates `bodyHash` only and never invalidates `signatureHash`.
2. **Function Offset Index Table**: `fnCount: u32 LE`, followed by entries `(fnId: u32 LE, bodyOffset: u32 LE, bodyLength: u32 LE)` relative to the start of the `BODY` payload.
3. **Per-function Local Scope and Lowering Header**:
   - Pre-resolved local and parameter table carrying unique monotonic **`IrVar.id` (ULEB128)**, `typeIdx` (`POOL` index), `ownership`/`floatRole` flags, mutability bit, and **`isInout` parameter slot flag** (`bit 1`, guaranteeing Rust `&mut T` / Swift `inout` / GC single-element mutable box lowering).
   - Optional **`FlowFrame` and `DeferStack` descriptor**: For lowered `flow fn` state machines, carries state count, per-state `Frame Liveness Map` bitsets (which `FlowFrame` fields are live at each suspend point for deterministic `Done`/`Err`/`Cancel` cleanup), and lexical block `DeferStack` unwind table.
   - Variable resolution never relies on name matching downstream.
4. **Typed Expression Instruction Stream**: Prefix-encoded `Expr` nodes using the 46 native opcodes below (`0x01` to `0x2E`), with `SourceSpan` indices (referencing optional `SMAP` `0x0004`) and `typeIdx` attached to each node.

### 5.4 `SMAP` (`0x0004`, Optional): Source Map and Path Isolation

- Stores source file paths, line/column `SourceMapTable` mappings, and `EmitOriginMap v3` provenance records strictly outside `POOL` and `META`.
- Strippable for release builds without altering `signatureHash`, `bodyHash`, or `contentHash`.
- Moving or renaming a workspace directory leaves `signatureHash` stable because absolute paths are isolated in `SMAP`.

### 5.5 `DATA` (`0x0005`, Optional): Static Constant Data Tables

- Stores large read-only static binary tables split into fixed-size chunks (such as Unicode 18.0.0 `GraphemeData` grapheme/line-break paged lookup tables, 4,266+ element static arrays, hyphenation tables, and user static byte tables).
- Enables chunked on-demand loading on Kotlin/JVM backends so generated `<clinit>` methods stay strictly under the 64 KiB JVM bytecode limit.
- Enables zero-copy read-only slices in BeepVM.
- Digest references for exported `DATA` tables are pinned in `META` and covered by `signatureHash`.

---

## 6. Constant Encodings

| Constant Type | Encoding | Notes |
| --- | --- | --- |
| `Unit` | 0 bytes (implied by opcode) | No payload |
| `Bool` | `1B` (`0x00 = false`, `0x01 = true`) | Reject any value `> 1` |
| `i32` (`Int`) | `4B` Little-Endian two's-complement | Default Beep `Int` |
| `i64` | `8B` Little-Endian two's-complement | Explicit `Int64` |
| `f32` (`Float32`) | `4B` IEEE 754 binary32 LE | Exact bit pattern |
| `f64` (`Float`) | `8B` IEEE 754 binary64 LE | Exact bit pattern |
| `Decimal128` | `1B` tag + payload | `tag = 0x01`: **16B IEEE 754 BID128 LE**; `tag = 0x02`: ULEB128 `BODY.ConstPool` index to canonical decimal string |
| `String` literal (in `BODY`) | `ULEB128` index into `BODY.ConstPool` | Strict UTF-8 enforced; excluded from `signatureHash` |
| Interface Identifier (in `META`) | `ULEB128` index into `POOL` | Valid UTF-8 enforced when building `POOL` |
| `Bytes` literal | `ULEB128` byte length + raw bytes (or `BODY.ConstPool` / `DATA` ref) | Direct slice in payload or chunked `DATA (0x0005)` table |

> Haxe-specific constructs (`null`, `try`, `throw`, `enumIndex`, `enumParameter`) are **forbidden** as `.bbc` opcodes or constants.
> **Kotlin/JVM 64 KiB `<clinit>` guard**: Large static data tables (e.g. `tiqian` hyphenation tables and Unicode 18.0.0 `GraphemeData` tables) MUST be stored in `DATA (0x0005)` or emitted via chunked static initializers decoded lazily from `const_bytes` (`0x09`) so Kotlin/JVM targets never overflow the 64 KiB `<clinit>` method bytecode limit.

---

## 7. Complete Native `Expr` Opcode Table (`0x01` to `0x2E`, 46 Opcodes)

Every opcode is encoded as **1 byte** (`u8`). Counts, IDs, and pool indices use **ULEB128**.

| Opcode | Name | Category | Payload / Semantics |
| --- | --- | --- | --- |
| `0x01` | `const_unit` | Literal | Unit value `()` |
| `0x02` | `const_bool` | Literal | `1B` bool (`0` / `1`) |
| `0x03` | `const_i32` | Literal | `4B` LE signed 32-bit int |
| `0x04` | `const_i64` | Literal | `8B` LE signed 64-bit int |
| `0x05` | `const_f32` | Literal | `4B` LE IEEE 754 binary32 |
| `0x06` | `const_f64` | Literal | `8B` LE IEEE 754 binary64 |
| `0x07` | `const_decimal128` | Literal | `1B` tag (`0x01` = 16B BID128 LE, `0x02` = canonical `BODY.ConstPool` string idx) |
| `0x08` | `const_string` | Literal | ULEB128 **`BODY.ConstPool`** string idx (never `POOL`) |
| `0x09` | `const_bytes` | Literal | `4B` LE `BODY.ConstPool` bytes idx (`DATA (0x0005)` reserved for chunked static data) |
| `0x0A` | `local_get` | Binding | ULEB128 pre-resolved `IrVar.id` |
| `0x0B` | `local_let` | Binding | ULEB128 `IrVar.id`, `typeIdx`, initializer expr |
| `0x0C` | `local_set` | Binding | ULEB128 `IrVar.id`, value expr |
| `0x0D` | `field_get` | Aggregate | receiver expr, ULEB128 field idx |
| `0x0E` | `field_set` | Aggregate | receiver expr, ULEB128 field idx, value expr (**valid ONLY on mutable `class` / `inout` local slot; rejected on immutable `record`**) |
| `0x0F` | `record_new` | Aggregate | `typeIdx`, field count + ordered value exprs (matching `declOrder` for named records) |
| `0x10` | `array_new` | Aggregate | `collKind` (`u8`: `0 = Array`, `1 = MutArray`, `2 = Set`), elem `typeIdx`, count + ordered element exprs |
| `0x11` | `index_get` | Aggregate | receiver expr, index expr |
| `0x12` | `index_set` | Aggregate | receiver expr, index expr, value expr |
| `0x13` | `unop` | Operator | `u8` op kind (incl. checked/wrapping flags), operand expr |
| `0x14` | `binop` | Operator | `u8` op kind (incl. checked/wrapping flags), lhs expr, rhs expr |
| `0x15` | `call` | Call | `callKind` (`u8`: `0 = direct`, `1 = indirect`, `2 = host`, `3 = tail`), callee expr, arg count + left-to-right arg exprs (with `inout` slot pass-by-ref markers) |
| `0x16` | `block` | Control | stmt count + ordered exprs (value is last expr) |
| `0x17` | `if_expr` | Control | cond expr, then expr, else expr |
| `0x18` | `while_loop` | Control | cond expr, body expr |
| `0x19` | `switch_scalar` | Control | scrutinee expr, case count + scalar literal arms, optional default (scalars/values only) |
| `0x1A` | `return_expr` | Control | value expr |
| `0x1B` | `option_none` | Beep Native | `typeIdx` (`Option<T>`) |
| `0x1C` | `option_some` | Beep Native | `typeIdx`, payload expr |
| `0x1D` | `result_ok` | Beep Native | `typeIdx` (`Result<T, E>`), payload expr |
| `0x1E` | `result_err` | Beep Native | `typeIdx` (`Result<T, E>`), payload expr + static origin `SourceMapOriginSpan` idx |
| `0x1F` | `match_variant` | Beep Native (RB02) | `u32 arg LE` (`0` = tag-only mode pushing variant tag as `i32`; non-zero = `(expectedTag << 8 \| expectedArity) + 1`, checking tag/arity and pushing extracted payloads); structured AST view encodes `subjectExpr`, `enumTypeIdx`, `caseCount`, `cases[]`, optional `defaultExpr` |
| `0x20` | `fault_boundary` | Beep Native | `u8 boundaryFlags` (`0 = FAULT_ENTER`, `1 = FAULT_EXIT`; catches recoverable faults only, unwinds to `callDepth`/`stackBase`, pushes `i32` fault code, and jumps to `exitPc + 1`; never catches `panic`); structured AST view encodes `boundaryFlags`, `bodyExpr`, `handlerExpr` |
| `0x21` | `lambda` | Beep Native | `lKind` (`u8`: `0 = LAMBDA_FN_REF`, `1 = LAMBDA_CLOSURE`), `operand` (`i32` LE): `LAMBDA_FN_REF` carries static `fnIdx` (`>= 0`, pushes `TAG_I32(fnIdx)` without allocation); `LAMBDA_CLOSURE` carries `captureCount` (`0..65535`), pops `fnIdx` (`TAG_I32`) then `captureCount` captures from stack `[cap_0, ..., cap_{captureCount-1}, fnIdx]`, allocates `OBJ_CLOSURE` on L2 slab heap, and pushes `TAG_HEAP_REF` |
| `0x22` | `cast_numeric` | Beep Native | `castKind` (`u8`: `from`/`toF32`/`toF64`/`toI32Checked`/`toI32Wrapping`), `targetTypeIdx`, `operandExpr` |
| `0x23` | `break` | Control Flow | `loopDepth` (`uleb128`), optional `valueExpr` |
| `0x24` | `continue` | Control Flow | `loopDepth` (`uleb128`) |
| `0x25` | `drop_local` | Memory / Scope | `localSlot` (`uleb128`): Perceus-style exact RC decrement and immediate free-slot return on BeepVM's private paged linear heap (ignored by GC host targets); suppressed on slots moved into `FlowFrame` at `await`/`checkpoint` suspend points (terminal cleanup via `defer` LIFO + `Frame Liveness Map`, see `vm-memory.md` §5.3) |
| `0x26` | `enum_new` | Aggregate | `enumTypeIdx`, `variantIdx` (`uleb128`), `argCount` (`uleb128`) + ordered payload exprs |
| `0x27` | `tuple_new` | Aggregate | `tupleTypeIdx`, `elemCount` (`uleb128`) + ordered element exprs |
| `0x28` | `tuple_get` | Aggregate | receiver expr, `elemIdx` (`uleb128`) |
| `0x29` | `map_new` | Aggregate | `mapTypeIdx`, `entryCount` (`uleb128`) + ordered `(keyExpr, valExpr)` pairs |
| `0x2A` | `dyn_box` | Interface | `u32 ifaceTypeIdx` (flat stack `[value, concreteTypeIdx:i32]`; boxes value into L2 `OBJ_DYN` with `FLAG_HAS_CHILD_REFS` when inner owns a `HeapRef`, enforcing No-L3-in-L2) |
| `0x2B` | `interface_call` | Interface | `u32 ifaceTypeIdx`, `u32 methodIdx` (flat stack `[args..., dynReceiver]`; vtable dispatch resolves `fnIdx` and `argCount`, validates interface match, releases `dyn` wrapper cleanly) |
| `0x2C` | `panic` | Control Flow | `reasonExpr` (`String`): BeepVM Trap; Rust/Swift abort; TS/Kotlin/Dart unrecoverable exception (never routed to `$fault`) |
| `0x2D` | `slice_view` | Memory / View | `baseExpr`, `startExpr`, `lenExpr`: non-escaping `ReadOnlySlice<T>` / `BytesView` (supports zero-copy slices over `DATA (0x0005)`) |
| `0x2E` | `move_local` | Memory / Scope | `localSlot` (`uleb128`): explicit ownership move (suppresses subsequent `drop_local`) |

> Note: Optional `SMAP` (`0x0004`) stores line/column `SourceMapTable` mappings and source paths outside `POOL` so `signatureHash` stays stable across comment, whitespace, and workspace relocation edits. Recognized extension sections `EXT_*` (`0x0100+`) carry a UTF-8 name header (`u16 len` + `nameBytes`) to prevent ID collisions across tools; unknown optional sections (`sectionFlags & 0x0001 != 0`) are skipped purely by directory `offset + length` without parsing this header.

> **Clarification on `match_variant` and `fault_boundary`**: When serialized inside `BODY` function streams or debug views, `match_variant` enforces exhaustive variant checking directly (V15) and `fault_boundary` marks explicit `Result` / `budget` escape boundaries (V19). For Consumer A, `packages/brbr/` lowers structured `bir.IrProgram` nodes directly (RB02).

---

## 8. Dual-Consumer Bridge Protocol (`RB01` to `RB04`)

### 8.1 Consumer A: Unified `bir.IrProgram` (`packages/bir/`) -> Native Five-Target Codegen (`packages/brbr/`)

Both `packages/typer/` (Boring Typer) and the Beep Standalone Typer emit unified **`bir.IrProgram`** (`packages/bir/src/bir/IrModule.hx`, `IrTypes.hx`, `IrAst.hx`). `packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/` consumes `bir.IrProgram` directly (stripping/ignoring VM-only lifecycle annotations such as `drop_local` / `move_local` where GC or native ownership applies). Unicode `GraphemeData` tables are represented as `IrDataTable` entries (and serialized in `DATA (0x0005)` for BeepVM / chunked loaders). The lowering boundary obeys four hard rules (validated by `validateBackendBridge`):

| Rule | Requirement |
| --- | --- |
| **RB01** | **Single-field `@:valueType` newtypes only**: Single-field newtypes preserve `RRValueType` / `_Impl_` mapping so `packages/brbr/` backends recognize them without changes. Multi-field named `record` types map to plain `final class` / struct (never tagged `@:valueType`), avoiding conflicts with `impl` and static factories. Named declarations preserve explicit `declOrder: u32` metadata. |
| **RB02** | **ADT `match_variant` lowering and arity check**: `match_variant` deterministically lowers to the target enum tag/payload extraction shapes expected by `packages/brbr/`. Verification enforces `binds.length === case.args.length` and ensures every arm's `case` belongs to the matched enum. |
| **RB03** | **Unique local identity (`IrVar.id`)**: Every parameter and local variable inside a function carries a unique pre-resolved integer `IrVar.id` from `bir.IrProgram` / the `BODY` scope header. |
| **RB04** | **Source provenance (`Position` / `EmitOriginMap v3`)**: Every emitted node attaches a `SourceMapOriginSpan` referencing the original `.beep` file and byte offset via `SMAP (0x0004)`, compatible with `tiqian`'s `trace-emit-origin.mjs`. |

### 8.2 Consumer B: `BirToBbc` -> `BbcReader` -> Boring-Written Beep Bytecode VM

`BirToBbc` emits single-version `.bbc` (`BBBC` v1) from `bir.IrProgram`. On module load, `BbcReader` validates `.bbc` and BeepVM executes an explicit deterministic **`.bbc -> Flat VM Bytecode`** lowering pass (resolving structured AST nodes into linear register/slot instructions, jump tables, `FlowFrame` state IDs, `DeferStack` unwind tables, and per-instruction `vmFuel` metering). Consumer A (`packages/brbr/`) strips/ignores VM-only lifecycle annotations (`drop_local` / `move_local`) when targeting GC or native ownership backends.

- Reads the exact same `.bbc` container via Boring's `BytesInput`.
- Validates Header (`magic`, `formatVersion = 1`, `flags`, `sectionCount >= 3`, `reserved = 0`), Section Directory bounds/alignment/ordering/padding, hashes, `BODY.ConstPool` bounds, `DATA (0x0005)` chunk bounds, and `META` rules before lowering `BODY` into VM bytecode.
- Executes deterministically under `vmFuel` using `self-managed-paged-linear-memory` (see `vm-memory.md`).

**Untrusted Plugin Loader Rules**:
When `flags & 0x0002` (`untrustedPlugin`) or host option `untrusted: true` is set:
1. `META.typeFns` are ignored, stripped, and never executed (`executeTypeFns = false`).
2. Any declaration carrying `CAP_PURE_HOST` (`0x0002`) is rejected at load time.
3. All `BODY` opcodes, `DATA` references, and cross-section indices are statically verified before bytecode lowering.

---

## 9. `DATA (0x0005)` Chunked Static Tables and Compiler Semantics Hash

- **`DATA (0x0005)` (optional static data section)**: Holds large read-only static tables (for example, `tiqian` Unicode 18.0.0 `GraphemeData` paged lookup tables and 4,266+ element static arrays), split into fixed-size chunks so Kotlin/JVM backends never emit oversized `<clinit>` methods exceeding the 64 KiB JVM bytecode limit. Exported `DATA` table digests are stored in `META` and included in `signatureHash`.
- **Compiler semantics version hash and `TypeVmConfig` slot**: `META`'s 128-bit SHA-256 `signatureHash` incorporates both the frontend `compilerSemanticsHash` and the `TypeVmConfig` parameter digest, while isolating all source file absolute paths inside optional `SMAP (0x0004)`. Moving a workspace directory never invalidates incremental caches, and upgrading compiler semantics never produces false cache hits.
- **Unified digest algorithm**: All `META`, `POOL`, and `BODY` digests use 128-bit `SHA-256` (truncated to the first 16 bytes / 32 lowercase hex characters). `contentHash` is computed as the flat concatenation `sha256(META || POOL || BODY)[0..16]`.

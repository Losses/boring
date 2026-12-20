# Beep 1.0 Implementation Plan and Binary IR Architecture

All Beep compiler frontend modules (`Lexer`, `AST`, `Parser`, `.bir` Writer/Verifier) and BeepVM are implemented in **Boring** using value-semantic `std.Result<T, E>`, `haxe.crypto.Sha256`, `std.Fs`, `Intercept.hx` compliance, and Boring's cross-target consistency kit across TypeScript, Kotlin, Rust, Swift, and Dart. Recoverable errors never use `throw`, `try`, or `catch`.

---

## 1. Compiler Pipeline Architecture

```text
  .beep source files
        |
        v
  [1] Beep Lexer & Parser (in Boring)  -->  Beep AST (exact spans, declOrder, turbofish, EBNF)
        |
        v
  [2] Beep Standalone Typer (in Boring)
      - Type inference & coherence (orphan rule, dyn object safety, @structuralDerive)
      - Compile-time TypeVmEvaluator (fuel/depth bounded, DAG-memoized prebakeType)
      - Capability, inout exclusivity, & cross-Enclave diamond checking
      - Emits Sectioned Binary .bir (formatVersion = 1)
        |
        +---------------------------------------------------------+
        v                                                         v
  [3A] Native 5-Target Bridge                              [3B] BeepVM (in Boring)
  - Independent BirReader -> read-only boring.ir.*           - Loads .bir (strips META.typeFns,
    Shadow Shim (getLocalModule, onAfterTyping,                rejects untrusted CAP_PURE_HOST)
    onAfterGenerate, declOrder, DATA 0x0005)                 - Lowers 1-byte opcodes -> flat VM
  - Feeds batch-rewritten Reflaxe backends:                  - 64 KiB paged linear memory, SipHash,
    TS, Kotlin (f32/f64), Rust, Swift (f32/f64), Dart          vmFuel / nativeEpoch sandbox
  - DATA (0x0005) chunked loaders (avoid JVM <clinit>)
```

---

## 2. Core Architectural Boundaries

The repository enforces the following 4 hard boundaries uniformly:

1. **Shared Read-Only `boring.ir.*` Typed IR Boundary (Decoupled from OCaml Haxe)**:
   - The `Boring Standalone Typer` (for Haxe source) and the `Beep Standalone Typer` (for Beep source, completing frontend lowering) jointly emit compatible, canonical **read-only `boring.ir.*` Typed IR**, transported as single-version Sectioned Binary `.bir` (`formatVersion = 1`).
   - An independent-process `BirReader` reads `.bir` and instantiates the **read-only `boring.ir.*` facade**, covering `TypedExpr`, `ClassType`, `EnumType`, constructible `Ref<T> = { get, toString }`, and the read-only query interface `Context` (`follow`, `error`, `currentPos`, `getType`, and `getLocalModule`).
   - **Live Haxe macro state-machine methods are removed** (`makeExpr`, `onAfterTyping`, `unify`, `typeof`), preventing a rewrite of half a Haxe Typer inside `BirReader`. The batch-rewritten Reflaxe five backends (`ts`, `kotlin`, `rust`, `swift`, `dart`, migrated from `import haxe.macro.*` to `import boring.ir.*`) consume this read-only IR view directly with **zero `.bir -> .hx` round-trip**.

2. **Two-Tier Tier-1 Equivalence and BeepVM Sandbox Boundary**:
   - **Core Pure-Value Computation and Codec Layer (Strict Equivalence Across 6 Targets)**: BeepVM and the five native compilation targets (TS / Kotlin / Rust / Swift / Dart) maintain strict semantic equivalence across value types, ADTs, numeric semantics, `std.decimal`, `Result<T, E>`, `@codec` serialization, and Core conformance tests.
   - **BeepVM-Exclusive Runtime and Sandbox Layer**: BeepVM is a dedicated bytecode VM written in **Boring** (compiled alongside `boring` to five targets, using self-managed paged linear memory and per-island Generational Arena; see [`vm-memory.md`](vm-memory.md)). Deterministic `vmFuel` instruction counting, L3 island Arena bulk reclamation, and untrusted `.bir` plugin isolation (every `panic` converges to a VM Trap; `META.typeFns` is ignored and never executed) are **BeepVM-exclusive capabilities**. Five-target native compilation targets trusted application code (using cooperative `nativeEpoch` / `CancelToken` and platform-native memory and error semantics).

3. **Single-Version BIR Finalization and Constant Pool Isolation Boundary**:
   - Do not split `beep-core` and `beep-runtime` into a breaking BIR 2.0 migration path.
   - `beep-bir` uses the single-version Sectioned Binary `.bir` format (`formatVersion = 1`, **12-byte Header**, **46 native opcodes `0x01`-`0x2E`**, removing deprecated `checked_block`, with `0x25` assigned to `drop_local`), extended in a backwards-compatible manner through length-prefixed optional `EXT_*` sections.
   - **Strict Separation Between Interface Pool and Function-Body Constant Pool**: `POOL (0x0002)` stores only interface-grade strings, canonical types, and public spans (participating in `signatureHash`). Function-body string literals, decimal literals, and byte constants are stored uniformly in `BODY.ConstPool` (participating only in `bodyHash` and `contentHash`), so editing internal body text never invalidates workspace-wide incremental caches.

4. **Single-File Modules and Intra-Package Cycle Boundary**:
   - Preserve `1 file = 1 module`. Mutual `import` is permitted **within the same package**, while **cross-package dependencies** and the **`const` compile-time initialization graph** remain strict DAGs.

---

## 3. Core Frontend Modules (`packages/beep/src/` in Boring)

All frontend modules are written in Boring with strict `Intercept.hx` compliance, `std.Fs` for file I/O, `haxe.crypto.Sha256` for content digests, and `std.Result<T, E>` (`ResultTools.try_` / `ResultTools.tryMap`) for recoverable error propagation (zero `throw`/`try`/`catch`):

1. **Lexer (`beep/Lexer.hx`)**: Tokenizes Beep 1.0 source including numeric unit/type suffixes (`100d`, `50ms`, `1tick`, `42i64`, `1.5f32`), string interpolation (`%(expr)`), raw strings, line-continuation tracking, and exact byte/line/column spans.
2. **AST (`beep/Ast.hx`)**: Typed Boring enums and structures covering modules, imports, records (with defaults and `private` visibility), enums (`@open`), interfaces (`extern`, `@pureHost`), `impl`, `type` aliases/functions, `fn`/`flow fn`, `island`/`graph`/`state`/`@on`, `match`/`race`/`let-else`/`defer`/`checkpoint`/`inout`, and expressions.
3. **Parser (`beep/Parser.hx`)**: Recursive-descent and Pratt expression parser returning `Result<ModuleDecl, ParseError>`, enforcing the closed 5-rule semicolon-free line-break grammar, operator precedence (`?` > `|>`), turbofish `::<>`, single closure syntax, and `->` vs `=>` separation.
4. **Binary `.bir` Writer & Verifier (`beep/BirWriter.hx`, `beep/BirReader.hx`)**:
   - Emits canonical 12-byte Header, 16-byte-per-entry Section Directory (`META`, `POOL`, `BODY`, `SMAP`, `DATA`), 1-byte native opcodes (`0x01`-`0x2E`), typed capability flags, and SHA-256 (16B / 32 hex chars) `signatureHash`/`bodyHash`/`contentHash` computed via `haxe.crypto.Sha256`.
   - Round-trip reader verifies alignment, bounds, zero padding, and section isolation, returning `Result<BirModule, BirError>`.
5. **CLI & Trywrite Harness (`beep/Main.hx`)**: Reads files via `std.Fs`, parses, checks, and compiles all 48 `trywrites/*.beep` programs into verified ASTs and binary `.bir` outputs.

---

## 4. Unified Language Semantics Convergence

### 4.1 Error Model and Arithmetic Overflow (Value-Based `Result<T, E>` + Explicit `.checked*`)

- **100% Unified Value-Based `Result<T, E>`**: All five targets and BeepVM use explicit `Result<T, E>` values across every error path (Swift exposes `BeepResult<T, E>` with `.toSwiftResult()` and `.get() throws(E)` interop helpers). `.unwrap()` and `.expect("...")` are permanently disallowed. `?` supports both `Result<T, E>` and `Option<T>` (inside functions returning `Option`). `main` and `@test fn` may return `Result` directly with `?` (error type must implement `Display`).
- **`panic` Never Enters `$fault`**: `panic` denotes only an unrecoverable invariant violation (VM Trap in BeepVM; process abort in native Rust/Swift; unrecoverable exception in TS/Kotlin/Dart). It does not trigger transaction rollback into `$fault` and makes no guarantee to run `defer`.
- **Permanent Removal of `checked { ... }` Syntax Keyword**: Fixed-width integers (`Int8..64`, `UInt8..64`, where `Int` aliases `Int32` and shares all bitwise operations) and `Decimal` treat default `+ - * / %` plus `-Int32.min` and `Int32.min.abs()` overflow and division by zero as unrecoverable **`panic`**. Recoverable arithmetic uses explicit symmetric methods `.checkedAdd(b)`, `.checkedSub(b)`, `.checkedMul(b)`, `.checkedDiv(b)`, `.checkedRem(b)`, `.checkedNeg()`, and `.checkedAbs()` (returning `Result<T, ArithErr>`, composable with `?`), alongside `.wrapping*` and `.saturating*`.

### 4.2 `Float32` Mixed Precision, `std.math`, and Native Integer ABI

- Strictly aligns with `boring/docs/specs/float-precision-policy.md` (`v1 mixed`): `Value = Float32` (`f32`), `Accumulator = Float` (`f64`), narrowing once explicitly via `.toF32()` only when writing back to `Float32` storage (TS `Math.fround` is permitted at `v1 mixed` narrowing boundaries and `@host` entry points; Dart reuses a single Isolate-local `Float32List(1)` instance). Five targets prohibit FMA contraction.
- **Single Default Tier for `std.math`**: Core `std.math.*` transcendental functions default uniformly to **`CORE-MATH`** (correctly rounded `<= 0.5 ULP`), with explicit `Math.fast.*` (portable `fdlibm <= 2 ULP`) and `Math.native.*` (platform libm `<= 1 ULP`).
- **Dart `Int64`/`UInt64` `@host` ABI**: Across Dart VM and Dart Web, `@host` export boundaries unify on **`fixnum.Int64`** (unboxed automatically to native `int` by the compiler inside non-escaping hot loops on 64-bit Dart VM), eliminating signature divergence between VM and Web.
- Conflicting numeric suffixes are compile errors. `Float` in `Map`/`Set` follows Boring `P-23` canonical bit patterns (`-0.0 -> 0`, canonical quiet-NaN). Rust `String` embeds no hidden `OnceLock` landmark table and uses `Utf16Index` / `Utf16Cursor` on demand. `std.text` `Grapheme` embeds fixed Unicode 18.0.0 tables loaded from `DATA (0x0005)`.

### 4.3 Records, `inout` Exclusive Borrows, Interface Conformance, and Closed Pure `TypeVmEvaluator`

- **Named vs Anonymous Records**: Anonymous records are canonicalized alphabetically by field name across all operations including `+`, `-`, and `keys` (64-bit / 16-hex-char hash). Named `record` types strictly preserve declaration order (`declOrder`). Projecting a named record via `Target { ..src }` does not bypass custom `impl` rules or the `@host` anonymous-record prohibition (checked via `origin` metadata tags; name regexes are not used).
- **`inout` Mutable Borrow Parameters and Exclusivity Rules**: Value-semantic `record` hot loops support `inout x: T` (Rust `&mut T`, Swift `inout`, TS/Kotlin/Dart local non-escaping single-element mutable slot), statically enforcing 4 exclusivity rules:
  1. Forbid passing overlapping paths in the same call (such as `f(inout x, inout x)` or `f(inout a.b, inout a)`).
  2. Forbid capturing `inout` into an escaping closure.
  3. Forbid keeping `inout` alive across `await` or `checkpoint`.
  4. Forbid taking dual `inout` index borrows into the same array simultaneously.
- **Clear Rust `P-17` and `@host class` Split**:
  - Cross-island immutable `Sendable` values and CoW collections: `Arc<T>` / `Arc::make_mut`.
  - **Pure read-only `@host class`** (all methods take `&self` and all fields satisfy `Sendable` / `@pureHost`): automatically satisfies `Send + Sync` (safe to share across threads).
  - **Mutable `@host class`** (containing `mut self` methods or mutable fields) and intra-island mutable `class` handles: always `!Send + !Sync` (Rust `Rc<RefCell<T>>`, single-island/single-thread isolation using a `readDepth` + `writing` reader-writer counter lock).
- **Closed Pure `TypeVmEvaluator`**: Permits only pure `TypeExpr` (`+`, `-`, `keys`, `fields`, `recordOf`, `members`, `unionOf`, `match T`, where `fields`/`members` are compile-time internal primitives with no closure `.map()`) and 7 general closed linear `O(N)` always-terminating pure combinators: **`filterFields(R, V)`**, **`renameKeys(R, CaseStyle)`** (`CamelCase` / `SnakeCase` / `PascalCase`; `kebab_case` belongs to `@codec(rename: kebab_case)`), **`mapFieldTypes(R, From -> To)`**, **`exclude(U, V)`** / **`extract(U, V)`**, **`extractPrefixed(StrLit, Sep, Prefix)`**, and **`recordFromKeys(Keys, ValType)`**. Every combinator strictly preserves field `vis` visibility metadata.

### 4.4 Runtime CoW, Concurrency, `defer`, Backpressure, and Host ABI

- **Transaction Outbox and Static Nested Mutability**: Port messages emitted by `@on` handlers are staged in a transaction Outbox, dispatched together on commit, and discarded as a batch on rollback. Statically infallible handlers omit the Undo Log. The compiler sets a static `containsCowContainer` flag to give purely immutable records an `O(1)` `markShared()` fast path.
- **`activeFlow` Cross-Island Write-Port Deadlock Prevention**: Compile-time static Wait-For Graph cycle detection checks cross-island write-port call chains to block indirect `A -> B -> A` write-port deadlocks. While suspended at `await`, inbound write ports enter a bounded `activeFlow` staging mailbox; only explicit `readonly` `@on` ports are re-entrant.
- **Lossy Backpressure Returns Explicit Results**: `BoundedEdge.trySend` returns an explicit enum result (`Sent | EvictedOldest | DroppedNewest | Full`), enabling exact drop counters without imposing `onOverflow`/`silent` boilerplate on lossy edges.
- **Lexical-Block `defer`**: Ordinary `fn` and `flow fn` share lexical-block `defer`, executing in LIFO order on block exit, `return` (after `return expr` finishes evaluating and before control returns), `?`, and `Cancel`. `Suspend`/`Yield` does not trigger `defer`, `panic` does not guarantee execution, and compile-time checks forbid writing rollback-tracked island `state` inside `defer`.
- **`@host` ABI Parameters, Returns, and Read-Only View Boundaries**: Rust read-only `Bytes` parameters map to `&[u8]` and return values map to `Vec<u8>`. Kotlin `ReadOnlySlice`/`BytesView` provides runtime read-only views via `ByteBuffer.asReadOnlyBuffer()`. Dart uses `UnmodifiableInt32ListView`/`UnmodifiableUint8ListView`. TypeScript uses type-checked `ReadOnlyInt32View` (explicitly stating that JS/TS lacks memory-page runtime read-only protection). `@pureHost` defaults to Fail-Closed whitelist checking.
- **Canonical Syntax Unification**: `->` is dedicated to function return types, `from`, `mapFieldTypes`, and `graph` edges. `=>` is dedicated to `match` arms and closures. Semicolon-free line-break rules cover `return\nexpr`, same-line `{` trailing closures, and line-leading `where` continuations. All 48 `.beep` trywrite files pass automated grammar gates.

---

## 5. Single-Version Sectioned Binary `beep-bir` Specification (`docs/bir-binary.md`)

1. **Container Layout (Little-Endian, 4-Byte Alignment)**:
   - **12-Byte Header**: `Magic "BBIR"` (4B) + `formatVersion = 1` (u16 LE) + `flags` (u16 LE) + `sectionCount` (u16 LE) + `reserved = 0` (u16 LE).
   - **16-Byte Section Directory Entries**: `sectionId: u16` (`0x0001 = META`, `0x0002 = POOL`, `0x0003 = BODY`, `0x0004 = SMAP`, `0x0005 = DATA`, `0x0100+ = EXT_*`), `sectionFlags: u16` (`bit0 = optional`), `offset: u32`, `length: u32`, `reserved: u32 = 0`.
   - **Pool Isolation and Hashing**: `POOL (0x0002)` contains only interface-grade data; function-body constants reside in `BODY.ConstPool`. `SHA-256` (first 16B / 32 hex chars): `signatureHash = sha256(META || POOL)` (excluding `SMAP` and `BODY.ConstPool`), `bodyHash = sha256(BODY)`, `contentHash = sha256(META || POOL || BODY)`.
   - **46 Native Opcodes (`0x01`-`0x2E`)**: `0x08 const_string` and `0x07 const_decimal128` (string branch) index `BODY.ConstPool`. `0x0E field_set` forbids writing immutable `record` values. `0x15 call` carries `callKind`. `BODY` local tables carry `inout` slot flags and `FlowFrame` / `Frame Liveness Map` / `DeferStack` lowering metadata. Large static data tables on Kotlin/JVM use chunked static initialization or on-demand `const_bytes` (`0x09`) decoding to avoid the 64 KiB `<clinit>` limit.

2. **Dual-Consumer Bridge Protocol**:
   - **Consumer A (Read-Only `boring.ir.*` Facade)**: The `Boring Standalone Typer` and `Beep Standalone Typer` share one read-only `boring.ir.*` Typed IR. An independent-process `BirReader` loads `.bir` (satisfying RB01-RB04) and feeds the batch-rewritten Reflaxe five backends.
   - **Consumer B (BeepVM in Boring)**: Reads the same `.bir` via Boring `BytesInput` (ignoring `META.typeFns`), lowers `.bir -> Flat VM Bytecode`, and executes inside the sandbox under `vmFuel` and paged memory quotas.

---

## 6. Source-Verified Completion, Shadow Shim, and Cross-Repo Sync Checklist

- **Read-Only `boring.ir.*` Shadow Shim Completion**: Verified against `boring/packages/compiler/reflaxe/` source, the read-only facade includes:
  - `Context.{follow, followWithAbstracts, error, warning, fatalError, currentPos, getPosInfos, getType, getModule, getLocalModule, defined, definedValue, getDefines}`
  - `MetaAccess.{has, extract, get}`
  - Live macro `Context.onAfterTyping` is removed; the batch runner provides static pipeline stage hooks **`onAfterTyping`** and **`onAfterGenerate`**.
  - Completely removed: `makeExpr`, `typeof`, `typeExpr`, `getBuildFields`, and all 5 `Context.unify` calls (4 in `SwiftExpr.hx`, 1 in `PolicyQueries.hx`, rewritten to read-only equivalence queries over canonical `TypeTerm`).
  - Frontend-emitted Unicode **`GraphemeData`** tables are stored in and consumed from **`DATA (0x0005)`** sections.
  - Explicit **`declOrder`** indices are emitted in `.bir` `META` and consumed directly by Reflaxe backends to preserve declaration ordering.
- **Cross-Repo Doc Sync**: Coordinate with `tq-workspace/boring` to keep `boring/packages/beep/docs/index.md` (read-only `boring.ir.*` facade reference) and `boring/docs/specs/float-precision-policy.md` (TS `Math.fround` `Float32` boundary narrowing and five-target no-FMA-contraction rules) aligned.
- **Directory Layout**: Keep canonical specifications under `docs/`, all 48 `.beep` sample programs ordered `01`-`48` under `trywrites/`, and the Boring frontend under `src/beep/`.

---

## 7. Risk and Invariance Matrix

| Invariant / Risk Area | Enforcement Mechanism | Primary Consumer / Boundary | Verification Gate |
| --- | --- | --- | --- |
| Zero live Haxe macro leakage in `BirReader` | Remove `makeExpr`, `typeof`, `typeExpr`, `getBuildFields`, `Context.unify` (5 sites); expose static `onAfterTyping` / `onAfterGenerate` hooks and `getLocalModule` | `boring.ir.*` Shadow Shim & Reflaxe 5 backends | Source audit + RB01-RB04 `BirReader` checks |
| Unified value-based error propagation | Explicit `std.Result<T, E>` values across all 5 targets and BeepVM; `throw`/`try`/`catch` disallowed in frontend; `.unwrap`/`.expect` banned | Frontend (`packages/beep/src/`) & 6 runtime targets | Cross-target conformance + frontend lint |
| Incremental cache invalidation on body text edits | Split `POOL (0x0002)` (interface-grade) from `BODY.ConstPool` (literals); `signatureHash = sha256(META \|\| POOL)` | `BirWriter.hx`, `BirReader.hx`, `haxe.crypto.Sha256` | Hash stability test across body-only edits |
| JVM 64 KiB `<clinit>` overflow on Unicode / static tables | Store `GraphemeData` and large static tables in `DATA (0x0005)` with chunked loaders / `const_bytes` (`0x09`) | Kotlin/JVM backend & `std.text.Grapheme` | `tiqian` CJK layout trywrites (`42`, `46`) |
| Float32 cross-target rounding divergence | `v1 mixed` (`f32` value, `f64` accumulator, single `.toF32()` writeback), `CORE-MATH <= 0.5 ULP`, no FMA contraction, TS `Math.fround`, Dart `Float32List(1)` | All 5 native targets & BeepVM | `tiqian` trywrites (`42`, `46`) & `float-precision-policy.md` |
| Untrusted plugin escape in BeepVM | Strip/ignore `META.typeFns`, reject untrusted `CAP_PURE_HOST`, enforce `vmFuel` + 64 KiB paged Arena, convert all `panic` to VM Trap | BeepVM (in Boring) | Host plugin trywrite (`47`) |
| Deadlock or aliasing corruption in concurrency/borrows | Static Wait-For Graph cycle check on `activeFlow` write ports, 4 `inout` exclusivity rules, Transaction Outbox, `readDepth`+`writing` lock | Standalone Typer & runtime islands | Semantic prototype self-check (0 failures) |
| Record field order / `@host` bypass | Canonical alphabetical order for anonymous records, explicit `declOrder` in `META` for named records, `origin` metadata check on projections | `BirWriter.hx`, Shadow Shim, `@host` ABI | All 48 `.beep` trywrite checks |

---

## 8. Acceptance Criteria

1. All canonical documents (`index.md`, `language-spec.md`, `bir-binary.md`, `vm-memory.md`, `implementation-plan.md`) are consistent with zero contradictions across: **12B Header**, **46 opcodes (`0x01`-`0x2E`)**, **`POOL` vs `BODY.ConstPool` separation**, **read-only `boring.ir.*` shared IR**, **two-tier Tier-1 boundary**, and **explicit `Result<T, E>` + `.checked*` error handling**.
2. All 48 `trywrites/*.beep` files pass the automated grammar consistency gate with zero syntax errors and produce valid, round-trip-verified `.bir` binaries; the semantic prototype full self-check passes with 0 failures.
3. `tiqian` CJK layout trywrites (`42`, `46`) validate `v1 mixed` (`f64` accumulation/comparison, single `.toF32()` writeback), `ReadOnlySlice<Int>` zero-copy interop, and paged Unicode 18.0.0 `DATA (0x0005)` `GraphemeData` tables.
4. Host plugin trywrite (`47`) validates `.bir` header/directory/`haxe.crypto.Sha256` verification and untrusted plugin rejection.
5. All Boring frontend files in `packages/beep/src/` obey `Intercept.hx`, use `std.Result<T, E>` + `std.Fs` + `haxe.crypto.Sha256` with zero `throw`/`try`/`catch`, and pass Boring's cross-target consistency kit across TS/Kotlin/Rust/Swift/Dart.

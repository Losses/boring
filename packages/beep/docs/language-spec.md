# Beep 1.0 Language Specification

Beep is a statically typed, value-semantic-first general-purpose language organized into two unified layers:

- **Core Layer**: Value types, algebraic data types (ADTs), `Result<T, E>` with `?`, compile-time type computation (`TypeVmEvaluator`), bounded and open generics, `extern interface`, `std.sys`, `std.decimal`, `std.crypto`, and deterministic numerics. Pure computation libraries and CLI applications use the Core layer directly with zero concurrency runtime overhead.
- **Islands & Flows Layer**: A structured concurrency layer built on top of the Core layer (islands, typed ports, deterministic tick propagation, and compiler-transformed `flow fn` state machines), reusing the exact same value semantics, type system, and error-handling rules.

The Core layer is Beep's primary identity (directly serving `tiqian` and five-target cross-compiled libraries), while Islands & Flows serves as the optional structured concurrency and sandboxing layer. The runtime target boundary divides into two tiers:

1. **Core Pure Value Computation & Codec Layer (6-target strict equivalence)**: BeepVM and the five native `boring` transpilation targets (TypeScript, Kotlin, Rust, Swift, Dart) are strictly equivalent across value types, ADTs, numeric semantics, `std.decimal`, `Result<T, E>`, `@codec` serialization, and the Core conformance test suite.
2. **Unified `bir.IrProgram` (`packages/bir/`) & BeepVM-Specific Runtime Layer**: `packages/typer/` (Boring Typer) and the standalone `Beep Typer` (Beep frontend and lowering) emit unified **`bir.IrProgram` (`packages/bir/`)** (extended with Beep VM lifecycle, memory, and flow metadata). **Consumer A (`packages/brbr/`)** compiles `bir.IrProgram` directly to TypeScript, Kotlin, Rust, Swift, and Dart (stripping/ignoring VM-only lifecycle annotations where GC or native ownership applies). **Consumer B (BeepVM Runtime)** uses `BirToBbc` to emit single-version Sectioned Binary `.bbc` (`BBBC` v1, see [`bbc-binary.md`](bbc-binary.md)), validated and loaded by `BbcReader` and lowered to flat VM bytecode executing on L1/L2/L3 paged linear memory with deterministic `vmFuel` instruction counting and sandboxed isolation for untrusted `.bbc` plugins.

---

## 1. Values and Types

### 1.1 Records, Enums, Classes, and Recursion

- **Deeply immutable values by default**: `record`, named `enum`, and collections (`Array`, `Map`, `Set`) have value semantics and structural equality (`==`). Mutable local bindings use `var`, immutable bindings use `let`, and mutable global state is prohibited in modules.
- **Anonymous structural records vs. named `record`**: Anonymous structural records are canonicalized alphabetically by field name. Across modules on named-type backends, anonymous records lower to collision-free synthesized names `SynRecord_<16-hex-sha256>` (derived from the canonical sorted field signature and types; see Section 1.6 for the 3-tier Pre-Bake rule). Named `record` declarations belong to a single defining module and preserve both canonical sorted lookup (`fields`) and original declaration order (`declOrder`).
- **Composition over inheritance**: Beep has no class inheritance. Code reuse is expressed through composition and interfaces (`interface` with optional default methods). Mutable identity objects use `class` (confined to a single thread or island, or exposed across `@host class` boundaries).
- **Recursive types**: Type recursion must pass through a named `enum` or `class` (or `@host class`). Direct self-reference passing only through `record` values is rejected by the occurs check.
- **Extensible wire enums (`@open enum`)**: Enums that evolve across protocol or service boundaries may be annotated `@open enum`. The compiler automatically requires an explicit `Unknown(tag: String, raw: RawJson)` variant in exhaustive `match` expressions, where `std.json.RawJson` holds validated UTF-8 JSON bytes verified by the strict scanner (see Section 2.2). Discriminant tag collisions with payload field names are compile-time errors.

```beep
record Point { x: Float, y: Float }

enum Expr {
  Lit(value: Int)
  Add(lhs: Expr, rhs: Expr)
}

@open enum PaymentEvent {
  Captured(amount: Decimal)
  Refunded(reason: String)
}
```

### 1.2 Absence (`Option<T>`) and Inference Boundaries

- Missing values are represented exclusively by `Option<T>` (`Some(v)` / `None`). There is no `null`, `undefined`, or `any` type in Beep.
- `Option<Option<T>>` is legal and strictly distinguishes `None` from `Some(None)`. `Map.get(k)` returns `Option<V>`; when `V` itself is `Option<T>`, `None` denotes an absent key and `Some(None)` denotes a present key whose value is `None`.
- **Bidirectional inference boundary for collections and closures**: Empty array literals `[]`, empty map constructors (`Map.new()`), and unannotated closure parameters are inferred bidirectionally only when an expected type context is present. Without an expected type context, the compiler reports an insufficient type annotation error.

### 1.3 Literal Types and Untagged Unions

- String, integer, and boolean literal types and untagged unions (such as `"draft" | "paid"`) exist strictly during compile-time type computation and bounded generic constraints.
- Before entering runtime code generation, literal unions are lowered to synthesized named enums (`SynEnum_<16-hex-sha256>`). TypeScript targets may additionally emit a matching `const` lookup object.

### 1.4 Numerics: `Int`, Fixed-Width Integers, `Float`, and `Decimal`

- **Default integer `Int` is `Int32` (`i32`)**: Its range is `[-2^31, 2^31 - 1]` (`-2_147_483_648` to `2_147_483_647`), aliased directly to `Int32` (`Int32Array` elements read and write `Int` with zero boxing). Wide ranges (`Instant.unixMs`, `Duration.ns`, and file offsets exceeding `2 GiB`) explicitly use `Int64` (`i64`). Fixed-width integer types cover `Int8`..`Int64` and `UInt8`..`UInt64`.
- **Default arithmetic overflow and division by zero trap (`panic`); recoverable arithmetic uses explicit `.checked*` methods**:
  - Default `+`, `-`, `*`, `/`, `%` (including `-Int32.min`, `Int32.min.abs()`, `Int32.min / -1`, and `Int32.min % -1`) trap with an unrecoverable `panic` identically in Debug and Release builds (`panic` never enters `$fault`). Compilers may elide provably safe overflow checks through range analysis. Compile-time `const` overflow is a compile-time error.
  - Recoverable arithmetic on all fixed-width integers (`Int8..64`, `UInt8..64`, including `Int`) and `Decimal` uses explicit symmetric methods returning `Result<T, ArithErr>`: **`.checkedAdd(b)`**, **`.checkedSub(b)`**, **`.checkedMul(b)`**, **`.checkedDiv(b)`**, **`.checkedRem(b)`**, **`.checkedNeg()`**, and **`.checkedAbs()`**. These compose directly with `?` without block-scoping extraction hazards.
  - Explicit wrap-around and saturating arithmetic are provided via `.wrappingAdd`, `.wrappingSub`, `.wrappingMul`, `.wrappingDiv`, `.wrappingRem`, `.wrappingNeg`, `.saturatingAdd`, `.saturatingSub`, and `.saturatingMul`.
- **Bitwise operations**: `&`, `|`, `^`, `~`, `<<`, `>>`, `>>>`, `rotl`, and `rotr` are defined exclusively on fixed-width integer types (`Int` is `Int32`). Shift amounts must lie in `0..N-1`.
- **Explicit numeric conversions and bidirectional literal inference**:
  - `T.from(x)` allows only lossless widening conversions (`Int.from(UInt32)` is rejected; callers use explicit `.toI32Checked()` or `.toI32Wrapping()`). Lossy conversions use `T.tryFrom(x) -> Option<T>` or `.wrapping*`.
  - **Unsuffixed literal bidirectional inference and suffix conflicts**: Unsuffixed integer literals (`0`, `42`) placed in an expected fixed-width integer context (`let n: Int64 = 0`, `let u: UInt32 = 42`) are inferred bidirectionally with compile-time range checking (out-of-range literals are compile-time errors). Without context, integer literals default to `Int` (`Int32`). Unsuffixed floating-point literals (`0.0`, `1.5`) similarly infer to `Float` (`f64`) or `Float32` (`f32`) from context, defaulting to `Float`. Numeric unit and type suffixes attach directly to literals (`100d`, `50ms`, `5s`, `1tick`, `10ticks`, `42i64`, `42u64`, `1.5f32`). Trailing underscores (`100_`) and dot-unit literals (`100.ms`) are syntax errors. Conflicting custom numeric suffix registrations are compile-time errors.
  - Floating-point narrowing and widening use explicit **`.toF32()`** and **`.toF64()`**. Mixing `Float` and `Float32` directly in arithmetic or comparisons is a compile-time error with a diagnostic suggesting explicit conversion.
  - In `Map` and `Set` keys, `Float` follows the canonical bit representation (`-0.0 -> 0.0`, and all NaN payloads normalize to canonical quiet-NaN).
- **Floating-point determinism policy (`v1 mixed`)**:
  - Storage values use `Value = Float32` (IEEE 754 binary32) and intermediate accumulators and boundary comparisons use `Accumulator = Float` (`f64`, IEEE 754 binary64, widening `Float32` bounds once via `.toF64()`). Narrowing via `.toF32()` occurs once when writing back to a `Float32` storage slot. On TypeScript targets, `Math.fround(...)` executes at `v1 mixed` narrowing boundaries and at `@host` entries converting TS `number` or Dart `double`. On Dart targets, a single isolate-local reusable `Float32List(1)` performs narrowing with zero per-operation allocation.
  - Native build drivers disable implicit fused multiply-add contraction (`-ffp-contract=off`). Explicit FMA uses `fma(a, b, c)` and raw bit reinterpretation uses `bitcast`.
  - **`std.math` default precision tier**: `std.math.*` transcendental functions default to **`CORE-MATH`** (correctly rounded `<= 0.5 ULP`), with portable `fdlibm` (`<= 2 ULP`) as the documented fallback floor. Explicit namespaces expose `Math.fast.*` (`fdlibm <= 2 ULP`) and `Math.native.*` (platform libm `<= 1 ULP`).
- **`std.decimal` (IEEE 754-2019 `Decimal128`)**:
  - `Decimal` (`Decimal128`) lives in `std.decimal` and shares a single pure-Beep BID128 implementation across all six targets (34 decimal significant digits, exponent range `[-6176, 6111]`, zero-reference dead-code elimination). Arbitrary-precision needs use `std.decimal.BigDecimal`.
  - Strict lexical parsing rejects leading or trailing whitespace and preserves quantum (`Decimal128.parse("0.00")` has `scale = 2`).
  - Arithmetic follows IEEE 754-2019 `preferredExponent` rules (preserving zero quantum across `add`, `sub`, `mul`, and `neg`) and applies sticky-bit rounding when operand scale gaps exceed 34 digits to prevent software big-integer exhaustion.
  - `Decimal` integrates with literals and JSON codecs through the general numeric suffix mechanism (`100d`) and `RawNumberCodec`, keeping core grammar decoupled from `std.decimal`.
  - `Decimal` implements `CanonicalKey`: mathematical value equality treats `1.0 == 1.00` and `0 == -0` as identical keys in `Map` and `Set`. Inserting an equal key into a `Map` preserves the existing key instance.

```beep
fn totalCents(price: Int, qty: Int) -> Result<Int, ArithErr> {
  price.checkedMul(qty)
}

let width: Float32 = 0.0
var acc: Float = width.toF64() + 12.5
let snapped: Float32 = acc.toF32()
```

### 1.5 Memory Semantics, CoW Collections, Typed Arrays, and Zero-Copy Views

- **Core 2+1 array model and CoW collections**:
  - Core collection types consist of **`Array<T>`** (immutable copy-on-write sequence by default), **`MutArray<T>`** (local hot-loop builder that converts to `Array<T>` via zero-copy `.freeze()`), and **`ReadOnlySlice<T>`** (zero-copy borrowed view across `@host` boundaries). Dictionary types are **`Map<K, V>`** and **`MutMap<K, V>`**.
  - Rust and Swift use native unique reference counting (`Arc<T>` / `Arc::make_mut` on Rust).
  - **BeepVM** uses a self-managed paged linear memory model (pure Boring implementation, zero `unsafe`, zero tracing GC, configurable `pageSize`, dynamic page scaling, deterministic scope-exit reclamation, and per-island generational arenas; see [`vm-memory.md`](vm-memory.md)).
  - GC targets (TypeScript, Kotlin, Dart) use a unidirectional `shared` flag. For every nominal `record` or `enum` transitively containing a CoW container (`containsCowContainer`), the compiler emits a typed `markShared()` method invoked before cross-island handoff or cloning, preventing silent aliasing while avoiding recursive runtime scans on non-container values.
  - `MutArray.freeze()` and `MutMap.freeze()` consume the builder binding and retain unique ownership (`shared = false`) so the first write after calling `.freeze()` remains zero-copy until the value is explicitly cloned or sent across an island boundary.
- **Standard-library typed arrays (`std.typed`)**: Unboxed numerical arrays (**`Int32Array`**, **`Float32Array`**, **`Float64Array`**) live in `std.typed` for on-demand import with O(1) zero-boxing indexed access.
- **Large buffers and isolated handoff**:
  - `Buffer` is a move-only mutable byte buffer. Sending a `Buffer` or calling `.freeze()` converts it to a read-only shared `Bytes` value and invalidates the original binding. `Bytes.slice(...)` shares memory with zero copy.
  - `Buffer.writer(cap)` and `bytes.reader(at)` provide endian-explicit binary I/O (`u8`, `u16le`, `i32be`, `u64le`, `f32le`, `f64be`, `utf8(n)`, `bytesN(n)`). Read methods return `Result<T, ReadError>`.
  - `Iso<T>` is created via a closed constructor block `Iso.new { ... }`. The block may capture only `Sendable` values and may not borrow outer mutable references, enabling whole-graph mutable object transfer across islands.
  - The island transaction layer does not maintain partial rollback logs for `Buffer` or `Iso`. If a fault occurs after mutating a non-rollbackable buffer, the entire island instance despawns and is recreated by its supervisor. Atomic multi-stage buffer updates use explicit double-buffer swapping.
- **Zero-copy read-only views across `@host`**:
  - `ReadOnlySlice<T>` and `BytesView` obey static **non-escaping parameter** rules: they may not be stored in fields, captured by escaping or async closures, or held alive across `flow fn` `await` / `checkpoint` suspension points. Both views expose `.toOwned()` to take an explicit owned snapshot when persistence is required.
  - A function with a single borrowed view input supports implicit lifetime binding and may return a sub-slice derived from that parameter. Returning a view from a function with multiple borrowed inputs requires an explicit source annotation (`-> ReadOnlySlice<T> from a`) naming a valid borrowed input parameter.
  - `ReadOnlyBytesBlob` provides an immutable external mmap handle that may safely cross `flow fn` `checkpoint` suspension points.
  - Swift `@host` exports emit `#if compiler(>=6.2)` `Span<Int32>` / `RawSpan` with automatic fallback to scoped `UnsafeBufferPointer<Int32>` / `UnsafeRawBufferPointer` on older compilers.
  - `Array<T>` and `std.typed` arrays (`Int32Array`, `Float32Array`, `Float64Array`) provide `.asSlice() -> ReadOnlySlice<T>`. `std.bytes` explicitly distinguishes `sliceView(start, len) -> BytesView` from `sliceCopy(start, len) -> Bytes`.

### 1.6 Generics, Compile-Time Type Computation, and Interface Coherence

- **Closed pure `TypeVmEvaluator` (no `comptime` keyword)**: Type aliases and type functions are declared with `type` and evaluated inside the pure, deterministic, closed **`TypeVmEvaluator`**. Supported operations are `+`, `-`, `keys`, `fields`, `recordOf`, `members`, `unionOf`, `match T`, and **7 closed linear O(N) total combinators**:
  1. **`filterFields(R, V)`**
  2. **`renameKeys(R, CaseStyle)`** (`CamelCase` / `SnakeCase` / `PascalCase`; `KebabCase` is reserved for `@codec(rename: kebab_case)` wire annotations and does not appear in identifiers)
  3. **`mapFieldTypes(R, From -> To)`**
  4. **`exclude(U, V)`**
  5. **`extract(U, V)`**
  6. **`extractPrefixed(StrLit, Sep, Prefix)`**
  7. **`recordFromKeys(Keys, ValType)`**
  All combinators preserve per-field `vis` visibility metadata. Imperative `MutArray` or runtime `for` loops are prohibited inside `export type` definitions. Invalid argument combinations fail via `compileError("...")`.
  - **`TypeVmConfig`**: Externally configurable `TypeVmConfig { maxRecursionDepth, maxFuel }` (defaults: `maxRecursionDepth = 64`, `maxFuel = 100_000` deterministic IR steps; evaluation metadata `META.typeFns` runs solely at compile time). Both the `TypeVmEvaluator` cache key and `recordKeys` include `visibilityContext` so cross-module `private` fields remain strictly isolated.
  - **Compile-time internal primitives**: Available inside `TypeVmEvaluator` alongside the 7 combinators (no closure `.map()`/`.filter()` IR nodes): `fields(R)`, `recordOf(...)`, `members(U)`, `unionOf(...)`, `literal(v)`, and `literalValue(T)`.
  - **Heterogeneous `fields(R)`**: `fields(R)` evaluates to a compile-time heterogeneous field table preserving each field's exact type, `vis`, and `declOrder`. It supports compile-time `for f in fields(R) { ... }` and compile-time `fields(R).map(...)` expansion and cannot escape as a runtime value. Iterating `fields(R)` outside a sealed record's defining module is rejected when `private` fields are present.
- **Decoupled type-time and value-time record operations (static record spread construction)**:
  - **In types**: Anonymous structural records canonicalize alphabetically on `A + B` (duplicate incompatible keys or cross-module `private` merges raise `compileError`), `A - { f }` (or `A - "field"` / `A - ["a", "b"]`), and `keys(A)`. Projecting a named `record` (such as `User - { password }`) yields a canonicalized anonymous structural record that retains its `origin` provenance marker and cannot bypass custom `impl` rules or `@host` anonymous-record prohibitions. Projecting a sealed record outside its defining module is allowed only when all `private` fields are stripped; retaining inaccessible `private` fields is a compile-time error. `declOrder` on `R1 + R2` concatenates `R1` followed by `R2`.
  - **In values**: `+` and `-` perform only arithmetic. Record projection and extension use **static record spread construction**: `Target { ..src }` and `Target { ..a, ..b, k: v }` apply left-to-right override, require all mandatory fields of `Target` to be satisfied with exact type matches (no implicit conversions), and statically discard extra fields at compile time.
- **Unified constraint syntax (`extends` + `where`)**:
  - Short bounds appear on type parameters (`Row extends Record`, `E extends Enum`, `T extends Add<T>`). Complex or union constraints appear in `where` clauses: `where allFields<R>(Trait)`, `where disjoint(R, { ... })`, and `where T extends String | Int | Option<String | Int>`.
  - `allFields` obeys the record-operation propagation axioms: `allFields<R>(I) ∧ allFields<S>(I) ⇒ allFields<R + S>(I)` and `allFields<R>(I) ⇒ allFields<R - F>(I)`.
- **Bounded generics and compile-time `match T`**: Closed union bounds allow `match T { ... }` inside generic bodies with exhaustiveness checked at the declaration site. Monomorphization propagates transitively when `match T` is present; generics independent of compile-time type branches compile once with zero runtime reflection metadata.
- **Monomorphization and combinatorial limits**:
  - Hard recursion-expansion depth limits are separated from the per-module instantiation warning threshold (default `MAX_MONO_INSTANCES = 128`, configurable per project).
  - Cartesian product budget for closed bounds is capped at `MAX_BOUND_COMBOS = 256`.
- **3-Tier Pre-Bake lowering gate**: Every type produced by `TypeVmEvaluator` passes a 3-tier classification before entering the five native backends:
  - **Tier 1 (`native`)**: Nominal records, enums, primitives, and standard containers lower directly.
  - **Tier 2 (`synthesized`)**: Structural operator results and literal unions synthesize nominal `SynEnum_<16-hex-sha256>` / `SynRecord_<16-hex-sha256>` types. The canonical hash input covers the sorted structural signature (`fields` names, canonical types, and visibility context for records; sorted literal/member tokens for enums) so identical shapes converge on a single nominal type across modules.
  - **Tier 3 (`rejected`)**: Unmonomorphized generic parameters crossing `@host`, unbounded associated-type projections, open rows, and direct value-type cycles are rejected.
  - **Indirect cycle rule**: `prebakeType` uses DAG memoization with a unified fuel limit and inspects the full cycle path. Indirect recursion passing through a nominal `enum` or `@host class` (such as `record Node -> enum Option<Node> -> record Node`) is accepted; on value-type targets (Rust `Box<T>`, Swift `indirect enum`), recursive enum payloads are boxed automatically. Direct `record -> record` cycles are rejected.
- **Orphan rule and `@structuralDerive`**:
  - Standard `impl I for T` requires either interface `I` or nominal type `T` (named `record`, `enum`, `class`, or `newtype`) to be defined in the current package. External orphan `impl` declarations for anonymous structural records are prohibited.
  - **`@structuralDerive` applies strictly to anonymous structural records**: The package defining interface `I` may declare `@structuralDerive impl<R extends Record> Codec for R where allFields<R>(Codec)` to cover qualifying anonymous structural records automatically. `@structuralDerive` never overrides or specializes a nominal `impl I for NamedRecord`; named `record` types must explicitly declare `derive(Codec)` or `impl Codec for T`.
- **Custom equality escape hatches**: Fields may be annotated `@ignoreEq` to exclude metadata from equality and hashing, or a type may implement `CanonicalKey` (generating `==` and `hash` together to preserve `a == b ⇒ hash(a) == hash(b)`). A `record` containing a non-comparable handle field automatically omits `Eq` and `Hash` while remaining constructible and passable.
- **Explicit sync vs. async**: Synchronous `fn` and asynchronous `flow fn` remain distinct. Middleware such as retry wrappers uses trailing closures without variadic parameter packs.
- **Compile-time constants and target branches**:
  - `const NAME: T = expr` evaluates at compile time and may call ordinary functions containing only pure compile-time operations and manifest-listed `embed(...)` inputs.
  - `build.target` is a compile-time enum `Target { Ts, Kotlin, Rust, Swift, Dart }`. Every branch is type-checked. Target-specific extern functions carry `@target(Rust) extern fn ...` and may be called only inside narrowed target branches.
  - `@host(expand T as "update%(T)")` expands bounded-union generics into concrete named functions at export boundaries. Named enums carrying array payloads are permitted across export boundaries.
  - **No anonymous records at `@host` exports**: Public `@host` export boundaries (module-scope free functions, methods, and `@host class` APIs) forbid anonymous structural records. Enforcement checks the structured `origin` flag (not naming regexes); parameters and return types must bind to a named `record` or `type` alias.

### 1.7 `Sendable`

- Types composed solely of scalars, immutable `record` values, named `enum` values, CoW collections, `Bytes`, `Buffer`, `Iso<T>`, and read-only extern interfaces explicitly marked `sendable` automatically satisfy `Sendable`.
- Cross-thread and cross-island messages require `Sendable` payloads. Mutable `class` types and system interfaces containing `writes` methods do not satisfy `Sendable`.

### 1.8 Strings

- Strings are immutable valid UTF-8 / logical UTF-16 sequences with four strongly typed view offsets: `Utf16Offset`, `Utf8Offset`, `CodePointOffset`, and `Grapheme` iteration. Mixing offsets from different views is a compile-time error.
- On Rust targets, `String` carries no hidden internal `OnceLock` landmark table. Random UTF-16 offset mapping constructs an explicit on-demand zero-copy `Utf16Index` or `Utf16Cursor` view.
- External integer indices validate boundaries and surrogate pairs via `s.utf16.offset(i) -> Option<Utf16Offset>`. Conversions between views use `s.utf16.toCodePoint(o)` and `s.utf8.toUtf16(o)`. Reusing an offset from one string on another triggers a bounds error in debug/checked mode and prevents silent out-of-bounds access.
- `std.text` `Grapheme` segmentation (UAX #29) and line-break classification use compiled static **Unicode 18.0.0** paged tables stored in the `.bbc` `DATA (0x0005)` section (aligned with `tiqian`).
- String comparison (`<` and `==`) uses Unicode code-point order consistently across all six targets.
- Text parsing uses the deterministic code-point `std.text.Scanner` and declarative combinators. Regular expression literal syntax is excluded from the core language.

### 1.9 Interfaces as Values and Rust `P-17` Three-Tier Mapping

- Interfaces without associated types or `Self`-consuming methods are object-safe and pass directly as dynamic interface values (`dyn I`). Formal object-safety rules require: (a) every method takes a `self` receiver, (b) no method is generic, (c) `Self` does not appear in return or non-receiver parameter positions, (d) any associated types are pinned at the trait-object site (`dyn Iterator<Item = Int>`), and (e) `mut` / `writes` methods are callable only through mutable or writable handles.
- On Rust targets, `boring` `P-17` maps interfaces and handles into three tiers:
  1. Cross-island immutable `Sendable` values and CoW collections: `Arc<T>` / `Arc::make_mut` (without `RefCell`).
  2. Read-only interfaces (`&self` only) and **pure read-only `@host class`**: single-thread `Rc<dyn I>`, cross-thread `@pureHost` / `Sendable` **`Arc<dyn I + Send + Sync>`**. A pure read-only `@host class` whose methods are all `&self` and whose fields are all `Sendable` / `@pureHost` automatically satisfies `Send + Sync` for safe cross-thread sharing.
  3. **Mutable `@host class`** (containing `mut self` methods or mutable fields) and in-island mutable `class` handles: **`Rc<RefCell<T>>`** / `Rc<RefCell<dyn I>>`, permanently `!Send + !Sync` on Rust (strictly confined to one island or thread; cross-thread transfer uses `Iso` messages).
- **Read/write reentrancy lock on mutable `@host class`**: Non-Rust targets maintain a read/write counter lock (`readDepth` + `writing`) at mutable `@host class` method entry. `&self` reentrancy is permitted; `mutSelf` reentrancy conflicts trigger a deterministic panic:

| Target Platform | `mutSelf` Reentrancy Conflict Panic / Exception Type |
| --- | --- |
| TypeScript | `Error` / `RangeError` |
| Kotlin | `IllegalStateException` |
| Rust | `BorrowMutError` (via `RefCell::borrow_mut`) |
| Swift | `preconditionFailure` |
| Dart | `StateError` |

### 1.10 Host Interoperability (`extern interface` and `@host class`)

- Host capabilities are declared with `extern interface`. Each method declares its effect (`pure fn`, `reads fn`, or `writes fn`). BeepVM charges FFI calls at the default FFI fuel rate.
- **Capability-by-value isolation of write effects**: Interfaces containing `writes fn` methods cannot be stored in island fields or sent in island messages, statically preventing islands from triggering direct external side effects. Ordinary business functions and `fn main` omit the `writes fn` modifier. Generic `impl` capability checking runs unconditionally regardless of field count, and `writerIn` tracks generic type-parameter instantiations so writer capabilities cannot pass through generic containers unchecked.
- **`@pureHost`**: Permits an external interface with internal read-only caching (such as glyph metrics or layout caches) to enter an island, provided the interface and all of its methods explicitly declare `pure fn` or `reads fn` (zero `writes`, zero `mutSelf`, zero returned writer capabilities). Purity is bounded by an **immutable instance handle** (configuration changes require a new handle). **`@pureHost` and `memoized` are restricted to audited host core/SDK interfaces; untrusted `.bbc` plugins declaring `@pureHost` or `memoized` are rejected during verification via typed `.bbc` capability flags.**
- **Resource cleanup**: Local resources implement the standard **`Closeable`** interface (splitting fallible `writes fn flush() -> Result<Unit, IoError>` from infallible `writes fn close() -> Unit`) or use the scoped **`withFile`** helper (see Section 1.11).
- **`@host class`**: Stateful reference handle exported to host languages so host callers invoke methods without Rust-style `mut` infection. Non-Rust targets enforce the `readDepth` + `writing` reentrancy lock at method entry.

### 1.11 System Interfaces (`std.sys`)

- System capabilities are injected explicitly as parameter values with no global filesystem or process handles:
  - **`Path`**: Opaque standard-library value type (supports Windows drive letters, UNC paths, and non-UTF-8 paths without exposing raw string concatenation).
  - **`ReadFs` and `Fs` (`Fs extends ReadFs`)**: Read-only operations live on `ReadFs` (`readText`, `read`, `list` sorted by code-point order, `exists(path: Path) -> Bool`) so islands may hold `ReadFs`. `Fs` adds `writes fn` operations (`writeText`, `write`, `mkdirs`, `remove`). File offsets exceeding `2 GiB` explicitly use `Int64` / `UInt64` (never platform-dependent `usize`). The standard library supplies the scoped helper **`std.sys.withFile<T, E>(fs: Fs, path: Path, mode: OpenMode, f: fn(FileHandle) -> Result<T, E>) -> Result<T, WithFileError<E>>`** over non-generic `extern interface Fs`, where `enum WithFileError<E> { Io(FsError), Inner(E) }`. On GC hosts (TypeScript, Kotlin, Dart), `withFile` lowers handle release into an unconditional `finally` block so OS file descriptors are released even on `panic`; Rust and Swift use RAII / `defer`. The wrapper preserves the primary `Inner(E)` error without silently discarding close-phase `FsError` values. The filesystem error enum is `FsError { NotFound, IsADir, NotADir, Denied, Io }`.
  - `Process`: `writes fn run(cmd: Command) -> Result<Output, ProcessError>` (where `Command.cwd: Option<Path>` is an opaque `Path`).
  - `Console`: `out`, `err`, `readLine` (`writes`).
  - `Clock`: `now`, `monotonic` (`reads`); `Entropy`: `reads fn seed() -> UInt64`.
  - `args: Array<String>` and `env: Map<String, String>` are immutable startup snapshots.
- `type Sys = { args, env, fs, proc, console, clock, entropy }`. CLI entrypoints have signature `fn main(sys: Sys) -> Result<Int, E>` (`Ok(0..255)` sets exit code, `Err(e)` writes to stderr and exits `1`, `panic` exits `101`).
- Standard target implementations (`NodeFs`, `JvmFs`, `StdFs`, `FoundationFs`, `DartIoFs`) ship with the cross-platform conformance suite `std.sys.testing` (including non-BMP code-point sorting tests).

### 1.12 Error Handling: `Result<T, E>`, `?`, and `panic`

- Beep source code contains no `throw`, `try`, or `catch`.
- **Separation of recoverable failures and unrecoverable termination**:
  - Recoverable errors use nominal `Result<T, E>` with `?` propagation (`?` also propagates `Option<T>` inside functions returning `Option<U>`). **`.unwrap()` and `.expect("...")` are permanently forbidden**, along with bare string exceptions. Callers branch with `match`, bind with `let PATTERN = expr else { diverging }`, or propagate with `?`. `fn main` and `@test fn` may use `?` directly to return `Result` (requiring `E: Display`).
  - Error conversion has exactly two canonical forms: declaring **`from Inner -> Variant`** on an enum (fixed type-directed widening) and calling **`.mapErr(...)`** locally.
  - `panic(msg)` denotes an unrecoverable invariant violation and **never enters `$fault`**. Fault radii differ explicitly by execution tier: untrusted `.bbc` plugins inside BeepVM convert `panic` into a **VM Trap**; trusted Rust and Swift native builds **abort** (compatible with `panic = "abort"`); trusted TypeScript, Kotlin, and Dart builds throw an **unrecoverable exception** (without promising `defer` execution).
- **Unified pure-value `Result<T, E>` across all six targets**:
  - All internal calls and `@host` public export boundaries lower strictly to pure value `Result<T, E>` with zero exception unwinding. On Swift, the compiler generates a `BeepResult<T, E>` extension providing `toSwiftResult() -> Swift.Result<T, E>` and `get() throws(E) -> T` for host ergonomics.
  - Static `.beep` causal traces and the `BORING_CAPTURE_STACK` debug flag remain available.

### 1.13 Pattern Matching

- Nested destructuring supports enums, records (omitted fields require `..`), tuples, text/integer/boolean literals, inclusive integer ranges (`0x4E00..=0x9FFF`), or-patterns (`"+" | "-"`), alias bindings (`pattern as x`), guards (`if cond`), and `is` patterns inside guards.
- Exhaustiveness is checked at compile time; unreachable arms are compile-time errors.
- Both closed enums and `@open enum` allow wildcard `_` (an optional lint flags non-exhaustive wildcards on closed enums; `@open enum` requires handling `Unknown(tag, raw)` or `_`). `Float` and `Decimal` disallow literal patterns and are compared in guards after binding.

### 1.14 Operators

- Overloadable operators dispatch through standard interfaces: `Add` (`+`), `Sub` (`-`), `Mul` (`*`), `Div` (`/`), `Ord` (`< <= > >= <=>`), and `Eq` (`== !=`). Arithmetic interfaces define associated type `type Output`.
- Backends perform standard devirtualization and inlining for concrete value types. First-class operator references (`(+)` / `Int.add`) are supported. `&&`, `||`, and `!` are non-overloadable. `a += b` desugars to `a = a + b` with `a` evaluated once.
- Precedence (lowest to highest): `|>` (pipe) -> `..` / `..=` (range) -> `||` -> `&&` -> `|` -> `^` -> `&` -> `== != < <= > >= is` -> `<=>` -> `<< >> >>>` -> `+ -` -> `* / %` -> `as` -> unary `- ! ~` -> postfix `?`, `.field`, `[idx]`, `(args)`, `::<T>`.
- **Pipe + `?` precedence**: `?` binds tighter than `|>`. Bare `expr |> f?` is a syntax error; write `(expr |> f)?` to propagate the result of a pipeline.

```beep
record Ic { count: Float }
impl Add<Ic> for Ic { type Output = Ic; fn add(self, rhs: Ic) -> Ic = Ic { count: self.count + rhs.count } }
impl Ord for Ic { fn cmp(self, rhs: Ic) -> Ordering = self.count <=> rhs.count }
```

### 1.15 Parameters, String Literals, Closures, and Lexical Disambiguation

- Compile-time constant default parameters and named arguments are supported (positional arguments precede named arguments).
- `"..."` denotes a single-line string literal. Backtick literals `` `...` `` preserve multiline text verbatim (`\r\n` normalizes to `\n`; `.trimIndent()` strips common indentation). Raw literals `` raw`...` `` preserve backslashes.
- String interpolation uses `%(expr)` (`$` and `{` are ordinary characters) for any type implementing **`Display`**.
- **Canonical closure syntax**: All closures use `fn(x) => expr`, `fn(x: Int) => expr`, `fn(x: Int) -> Int { ... }`, or `fn(x) { ... }`. Pipe-delimited `|x|` closures are prohibited across the entire grammar.
- **Scoped `inout` mutable borrowing (Law of Exclusivity)**:
  - `inout x: T` supports in-place value updates in synchronous local pure-value scopes (lowering to `&mut T` in Rust, `inout` in Swift, and non-escaping single-element mutable slots in TypeScript/Kotlin/Dart so mutations remain visible on `?` early returns across all targets).
  - The compiler enforces strict exclusivity: (1) overlapping paths in a single call (`f(inout x, inout x)` or `f(inout a.b, inout a)`) are rejected; (2) capturing an `inout` parameter in an escaping closure is rejected; (3) holding an `inout` borrow across `await`, `checkpoint`, or `defer`, or declaring `inout` parameters on `flow fn`, is rejected; (4) aliased array subscripts (`swap(inout a[i], inout a[j])` or `f(inout a[i], a[j])`) are rejected (use `a.swap(i, j)` instead); (5) binding `inout` directly to an island `state.*` field is a compile-time error. To apply an `inout` helper to island state, copy the CoW handle into a local `var`, mutate locally, and assign back (`var s = state.stats; step(inout s); state.stats = s`).
- **Strict `->` vs. `=>` roles**: `->` is used exclusively for function return types, function types (`fn(Int) -> Bool`), error widening `from A -> B`, `mapFieldTypes(R, A -> B)`, and `graph` edge wiring. `=>` is used exclusively for `match` arms, `race` arms, and single-expression closures.
- **Five closed semicolon-free line-break rules**: (1) A line ending with a binary operator (including `-`), `,`, `(`, `[`, or `{` continues onto the next line; (2) the next line continues only when starting with `.`, `|>`, or a declaration `where` clause; (3) `return`, `break`, and `continue` followed immediately by a newline terminate with `Unit` (next line is parsed independently); (4) a trailing closure `{` must stay on the same line as the call, and a standalone `{` on a new line after a call (`f(x)\n{ ... }`) is a syntax error; (5) otherwise, a leading `(`, `[`, `-`, or `{` begins a new statement.
- **Turbofish disambiguation**: Explicit generic type arguments in expression position use **`f::<T1, T2>(...)`** (`parse::<Order>(raw)`, `MutArray::<Int>.new()`, `MutMap::<String, Int>.new()`), eliminating ambiguity with `<` and `>`. When an expected type context is present (`let cfg: Config = decode(text)?`), turbofish may be omitted and inferred bidirectionally.
- **Fixed declaration suffix order**: `[pub] [pure|reads|writes] [flow] fn name<T>(params) -> Ret [emits(...)] [from <param>] [where Bounds]`.

### 1.16 Modules, Visibility, Imports, and Semver Evolution

- **Three-tier visibility model**:
  - `pub`: Cross-package public API.
  - `package`: Visible across modules within the same package.
  - Default module-private (`private` may be written explicitly on module items and `record` fields for clarity).
- **Sealed construction for records with `private` fields**: A `record` containing at least one `private` field cannot be constructed outside its defining module via record literals or spread construction (`T { ..src }`). External callers construct values through exported smart constructors returning `Result<T, E>`.
- **No visibility escalation on re-export; canonical identity preserved**: `import pkg.mod { Symbol }` (with optional `Sym as Alias`) and `pub import pkg.mod { Symbol }` (with optional `Foo as Bar`) **never promote `private` or `package` symbols to `pub`** (compile-time error). Aliased re-exports preserve canonical nominal identity (`pkg:mod:Foo`), so diamond re-exports do not split types. `fields(R)` inside `TypeVmEvaluator` never exposes cross-module `private` fields.
- **Single-file modules and dependency graph rules**: One file equals one module (`1 file = 1 module`). Intra-package mutual imports are permitted (supporting mutually recursive types and functions within a package). Cross-package dependencies and compile-time `const` initialization graphs form strict DAGs, keeping `.bbc` incremental compilation and constant evaluation deterministic.
- Target visibility mapping: Rust `pub(self)`/`pub(crate)`/`pub`, Kotlin `private`/`internal`/`public`, TypeScript ES modules, Swift access modifiers, Dart library scope + `_` prefix.
- Standard-library modules: `std.core`, `std.collections`, `std.bytes`, `std.text`, `std.math`, `std.time`, `std.decimal`, `std.crypto`, `std.json`, `std.codec`, `std.typed`, `std.sys`, `std.sys.testing`, and `std.testing` (first-class `test "name" { ... }` / `@test` and deterministic tick harness).
- **`std.crypto` incremental hashing signatures** (used by `.bbc` header/directory validation and content addressing):
  - `sha256First16(view: BytesView) -> String` (returns the 16-hex-character SHA-256 prefix of a single byte view).
  - `sha256First16Pair(a: BytesView, b: BytesView) -> String` (returns the 16-hex-character SHA-256 prefix of the concatenated views `a || b`, used for `signatureHash = sha256(META || POOL)`).

#### Semver Evolution Compatibility Matrix

| Change | Compatibility | Rule & Rationale |
| --- | --- | --- |
| Add a required field (no default) to a `record` | **Breaking** | Invalidates caller literals and binary layout |
| Add a defaulted field to a `record` | Source-compatible / **ABI-breaking** | Callers compile unchanged; positional/ABI layout changes break compatibility unless locked by `signatureHash` |
| Reorder `record` fields | **ABI-breaking** | Named `record` `signatureHash` preserves `declOrder`; reordering breaks binary compatibility |
| Add a variant to a closed `enum` | **Breaking** | Breaks downstream exhaustive `match` expressions |
| Add a variant to an `@open enum` | **Non-breaking** | Callers handle `Unknown(tag, raw)` or wildcard `_` |
| Add a defaulted method to an `interface` | Potential diamond conflict | Compiler reports ambiguity if a downstream impl defines the same name |
| Tighten `where` bounds on an exported generic function | **Breaking** | Shrinks accepted type arguments |
| Relax `where` bounds on an exported generic function | **Non-breaking** | Expands accepted type arguments |
| Change default `@codec` wire representation | **Breaking** | Wire format / ABI incompatible |
| Add a `private` field to a `record` | **Breaking** | Triggers sealed construction; disables external literals, spread construction, and auto-derived `Decode` |
| Narrow visibility of an exported symbol or field | **Breaking** | `pub -> package/private` breaks downstream access |
| Widen an island port's `emits(...)` set | **Breaking** | May introduce unhandled outputs or zero-delay cycles in downstream graphs |
| Change `@host` export signature or ABI mapping | **Breaking** | Breaks host-side FFI source and binary compatibility |
| `@structuralDerive` scope change | Anonymous records only | `@structuralDerive` covers only anonymous structural records; named `record` types require explicit `derive(...)` or `impl` |

---

## 2. Data Serialization and Decoding

### 2.1 Strict Type-Directed Decoding

- `decode::<T>(text)` generates paired codecs from static type `T`. All six targets share a single **single-pass, zero-reviver, explicit-stack iterative JSON scanner** with a 512-depth nesting cap, duplicate-key rejection, lone UTF-16 surrogate rejection, non-finite float rejection (`NaN`/`Infinity`), prototype-pollution key rejection (`__proto__`, `constructor`, `prototype`, `__defineGetter__`, `__defineSetter__`, `__lookupGetter__`, `__lookupSetter__`), and raw number text preservation. JavaScript targets use `Object.hasOwn` and null-prototype maps.
- Decode failures return `Result<T, DecodeError>` carrying the exact field path and source snippet. Line-oriented lenient parsing uses `Lenient<T>`, preserving raw text on failed items for lossless round-tripping.

### 2.2 Unified `@codec(...)` Annotation and Unknown-Field Policy

Codec rules are configured via **`@codec(...)`** with precedence: call-site option > type/field `@codec(...)` > project default > `reject`.

- **Unknown-field policies**:
  - `@codec(unknown: reject)` (default): Strict entrypoints (config, auth) reject unknown fields immediately.
  - `@codec(unknown: ignore)`: Extensible DTOs silently skip unknown fields.
  - `@codec(unknown: collect)`: Unknown fields collect into `extra: Map<String, Json>` (customizable via `@codec(extra: "fieldName")`) and round-trip on re-encoding.
- **Duplicate-key stripping on re-encode**: When `@codec(unknown: collect)` or `@open enum` `Unknown(tag, raw)` re-encodes to JSON, any keys colliding with known named fields are stripped automatically to guarantee valid JSON output.
- **Sealed-record decode guard**: Records containing at least one `private` field do not auto-derive public `Decode`. Callers expose an explicit validated smart constructor or custom decoder.
- **Nested optional encoding**: `Option<Option<T>>` strictly distinguishes absent key (`None`), explicit `null` (`Some(None)`), and present value `x` (`Some(Some(x))`). In positional arrays or tuples, `null` encodes `None`, `{"$some": null}` encodes `Some(None)`, and `{"$some": x}` encodes `Some(Some(x))`. Because untagged JSON provides only two absence sentinels, **nesting depth `>= 3` (`Option<Option<Option<T>>>`) requires explicit tagged wire encoding and is rejected in untagged JSON**. `parseJsonStrict` rejects lone UTF-16 surrogates.
- **Canonical enum JSON wire format**: Default tagged encoding is **`{ "$tag": "Variant", "value": ... }`** (unit variants encode as **`{ "$tag": "Variant" }`**), supporting multi-field tuple variants, internal/adjacent/bare-string tags, `omitIfNone`, and `@codec(extra)`. `decode::<T>` uses the strict single-pass scanner by default; trusted internal channels may opt into `@codec(strict: false)` / `decodeFast` for host-native parsing.
- **Field renaming and custom hooks**: Supports `@codec(rename: snake_case)` (including `kebab_case` for wire names), per-field `@codec(name: "wire_name")` (collisions are compile-time errors), and `custom(T, { encode, decode })`.

```beep
project { codec: { unknown: reject } }

@codec(unknown: ignore, rename: snake_case)
record Profile { displayName: String }

@codec(unknown: collect)
record Unprocessable {
  errors: Array<{ field: String, message: String }>
  extra: Map<String, Json>
}
```

### 2.3 Scalar Wire Formats (`Int`, `Int64`/`UInt64`, `Bytes`, `RawJson`, `Decimal`, `Map`)

- **`Int` (`Int32`)**: JSON integer number token strictly inside `[-2^31, 2^31 - 1]` (rejects decimal points and exponents such as `3.0` or `1e2`).
- **`Int64` and `UInt64`**: Canonical base-10 JSON strings (no whitespace, no leading `+`, no leading zeros except `"0"`).
- **`Bytes` vs. `std.json.RawJson`**: `Bytes` encodes as unpadded base64url (RFC 4648 Section 5, canonical zero trailing bits). `std.json.RawJson` stores validated UTF-8 JSON bytes verified by the strict scanner (512-depth, duplicate keys, lone surrogates, prototype-pollution keys) and backs `@open enum` `Unknown(tag: String, raw: RawJson)` for lossless unknown-subtree round-tripping.
- **`Decimal` (`Decimal128`)**: Encodes and decodes as JSON strings by default (`"0.10"`), rejecting bare JSON numbers. Explicit opt-in uses `decimalNumbers: exact` or per-field `@codec(strings: reject, numbers: exact, maxScale: 2)` (`maxScale` checks value scale ignoring trailing zeros while preserving quantum). `as: number` emits raw JSON numbers. Encoding hooks returning `Float` are rejected by the compiler.
- **`Map<K, V>` JSON keys**: Object keys support `String`, integer types, and canonical `Decimal128` (normalized exponent, no trailing fractional zeros, `"-0"` normalized to `"0"`). Duplicate JSON keys decoding to equal `Decimal128` values (such as `"1.0"` and `"1.00"`) are rejected.
- External JSON Schema, OpenAPI, and Protobuf specifications map to Beep types through standalone code generators outside the core language.

---

## 3. Concurrency Model (Islands & Flows)

### 3.1 Islands, Function Forms, and Transactions

- Beep defines exactly two executable function forms: **`fn`** (synchronous run-to-completion) and **`flow fn`** (suspendable at `await` and `checkpoint`, lowered by the compiler to an explicit state machine with zero VM coroutine stack).
- An `island` encapsulates isolated mutable `state` and handles messages via ordinary `fn` handlers annotated `@on(port)` (supporting multi-port `@on(a, b)`, `@on(startup)`, `@on(shutdown)`, `@on(timer)`, and `@on($cancel)`).
- Every message handler executes inside a single transaction:
  - `Err` exiting a handler or root flow via `?` or `return Err` is a recoverable `fault` (state rolls back and the fault routes to `$fault`).
  - **`BeepPanic` semantics in islands**: When a `BeepPanic` occurs inside an island slice, `defer` is skipped, all uncommitted state mutations and outbox messages are discarded, and the island is immediately despawned. `panic` never enters `$fault`.
  - **Transactional Outbox**: Messages emitted during an `@on` handler (`out <- v`) stage in a transactional outbox and dispatch only when the handler returns `Ok`. On `Err` rollback or `BeepPanic`, the entire outbox batch is discarded so downstream islands never observe uncommitted events.
  - Rollback uses a two-tier undo log: fine-grained element writes record O(1) `delta` entries; bulk structural writes use `shareEpoch` (incremented on commit so the next tick resumes zero-copy in-place writes); only genuine cross-variable aliasing sets permanent `shared = true`. For statically infallible `@on` handlers, the compiler eliminates undo-log overhead completely.

### 3.2 Keyed Islands

- Keyed islands manage per-key instances dynamically with automatic or explicit lifecycles, `max` concurrency caps, `rate` admission throttling, `poison` message isolation (with `poisonContext`), and `tombstone` records persisted in restart images.
- **Tombstone retention**: Timed tombstones live in a bounded LRU cache (default capacity `4096`). `"forever"` Saga completion tombstones are stored separately and are never evicted by LRU.
- On restart via `resumeFrom()`, process-local fields marked `local` automatically re-initialize to their defaults.

### 3.3 Ports, Graph Wiring, and Backpressure

- Connections between islands are declared inside `graph { ... }`, and every edge declares an explicit `EdgeQueue` backpressure policy:
  - `latest`: Retains only the newest undelivered value.
  - `bounded(n)`: Bounded queue; `await send` suspends only the sending flow when full and supports `AbortSignal` cancellation, `timeoutMs`, and immediate waiter/wait-graph cleanup.
  - `dropOldest(n)` / `dropNewest(n)`: Evicts the oldest or newest message when full.
  - `trySend` returns the 4-state enum `SendOutcome` (`Sent | EvictedOldest | DroppedNewest | Full`) so callers track drops without boilerplate callbacks.
- System control ports (`$cancel`, `$shutdown`, `$fault`) travel over a dedicated non-blocking control channel.
- Deadlock wait-graphs (`BackpressureDeadlockError`) are scoped per Enclave and track multi-consumer sets. Cross-Enclave edges use `bounded(n)` timeouts or `trySend`.
- Built-in graph operators: `map`, `filter`, `scan`, `distinct`, `merge`, `zip`, `zipJoin` (single tick domain synchronous alignment only), `debounce`, `throttle`, `keyed`, `spawn`, `each`, and `unkey`.

### 3.4 Ticks, Threads, and Enclave Domains

- Delay-free edges within a single tick domain propagate in topological order within the same tick, glitch-free and deterministically replayable.
- Cross-thread or cross-Enclave edges (`thread ui { Dashboard }`, `Render in pool workers(4)`) introduce an explicit tick boundary.
- **Cross-Enclave diamond convergence check**: A single sender reaching the same synchronous join point (`zipJoin`) across different Enclave paths is rejected statically at compile time. Cross-Enclave fan-in must enter a `flow` `all { ... }` block or carry explicit `@ordering(arrival)`.
- `host island` forms the external I/O and timer boundary and terminates causal chains. Five-target event push, subscribe, and unsubscribe rules appear in Section 5.1.

### 3.5 Flows (`flow fn`), Calls, and Structured Concurrency

- `await` and `checkpoint` are permitted only in the direct control flow of a `flow fn` (never inside ordinary closure callbacks).
- **Concurrency modes and lifecycle hooks**: Island-triggered flows declare `replace` (new request cancels active flow), `exclusive` (rejects or queues when active), or `parallel` (per-request concurrency, default for `calls`). Hooks include `onFlowFail`, `endsWith`, and `seeAwaited`.
- **Request/reply**: `calls` declares point-to-point requests with `rate` token-bucket limits and automatic `errorAs` / `cancelAs` replies. Duplicate call `id` values route to `$dead`.
- **Structured concurrency**: Supports `spawn` child flows, `join h -> Result<T, JoinError<E>>`, `race`, `all`, and `allSettled`. Sibling failures terminate the owning task family. Multi-arm `all` with heterogeneous error types aligns arms explicitly with `.mapErr(...)`.
- Process-local sensitive fields marked `local` are excluded from restart images and redacted as `<local>` in `$fault`, `$poison`, and `$dead`. Restarts use typed `rt.imageAll()` snapshots, tombstones, and explicit ADT state machines.

### 3.6 `budget`, Slice-Committing `checkpoint`, Control-Plane Cancellation, and Lexical `defer`

- **Dual-target budget model**:
  - `vmFuel`: Deterministic instruction counter on BeepVM for exact cross-run replay.
  - `nativeEpoch`: Cooperative `BudgetEpoch` / `CancelToken` on the five native targets (pure libraries accept lightweight tokens without converting to `flow fn`). On single-threaded JS/Web main threads, `nativeEpoch` uses explicit `CancelToken` plus periodic `performance.now()` sampling.
  - Declarations support `budget Name { vmFuel: n, nativeEpoch: m }`, `island X with Name`, and per-handler `@on(p, budget: n)` overrides.
- **Slice-committing `checkpoint` and cross-island write-port deadlock detection**:
  - `checkpoint(label)` is both a yield point and a slice-commit boundary. Progress messages emitted during the slice (`out <- progress`) commit atomically via CoW state snapshot replacement (undo logs are elided on statically infallible slices). `activeFlow = true` remains set across suspension.
  - `stepRunning` (synchronous execution lock) is separated from `activeFlow` (live flow frame). During `await` or `checkpoint` suspension (`stepRunning == false`), only `readonly` (`reads`) `@on` ports may re-enter; mutating `@on` messages buffer into a bounded mailbox (`maxMailboxSize`, default `1024`).
  - Static cycle detection runs on the cross-island write-port wait-for graph to reject direct and indirect write deadlocks (`A -> B -> A`).
  - Long computations requiring all-or-nothing atomicity stage intermediates in local variables and write `state` and output ports once at completion.
- **Control-plane cancellation (`@on($cancel)`)**:
  - Only system `$cancel` and explicitly declared read-only control signals bypass the normal mailbox when `stepRunning == false`. Ordinary user ports (including ports named `"pause"`) obey normal write serialization.
  - `$cancel` triggers at the next `checkpoint` or `nativeEpoch.check()`, rolls back any uncommitted slice, runs active frame `defer` hooks in LIFO order, propagates handler errors visibly, and drains remaining mailbox items if the island stays alive.
- **Lexical `defer` cleanup stack**:
  - Both `fn` and `flow fn` support lexical-block-scoped `defer stmt`, executed in LIFO order on normal block exit, `break`/`continue` leaving the block, `return`, `?` early return, or `Cancel`. `Suspend` and `Yield` never run `defer`. `panic` does not guarantee `defer` execution.
  - **Return evaluation order**: `return expr` evaluates and binds `expr` first, executes active lexical `defer` statements in LIFO order, and then returns the bound value.
  - `flow fn` state machines preserve loop iteration state and live locals across `checkpoint` yields inside `for` loops.
  - `defer` bodies may not contain `?`, `return`, `await`, `checkpoint`, or writes to rollbackable island `state`. Use `defer` to release local `Closeable` resources or send cleanup signals; place cancel-only logic inside `@on($cancel)`.

### 3.7 Island-Boundary `emits(...)` and Plugin Adapters

- **`emits(...)` scope**: `emits(...)` is restricted strictly to `island` port declarations and `graph` edges (excluded from ordinary `interface` and `fn(...)` types). `emits(any)` is conservatively treated as a reachable edge during zero-delay cycle detection. Core module `export fn` and `pub fn` declarations carry no `emits` annotations.
- **Plugin adapters**: `adapter` defines port ABI and error policy (`errorAs`, `$fault`, `abort`), verified once at load time. Plugins may reply only with adapter-allocated opaque call IDs; violations emit `ContractViolation` to the adapter's `$fault` port.

---

## 4. Cycles and Bounds

Every static cycle edge inside `graph { ... }` must declare an explicit **`limit(...)`** bound to prevent unbounded livelock. Loops inside `flow fn` do not require `limit(forever)`:

| Syntax | Location | Semantics |
| --- | --- | --- |
| `limit(n)` | Static cycle edge in `graph { ... }` | At most `n` consecutive iterations; excess drops and emits `Livelock` to the target island's `$fault` port |
| `limit(decreasing: <measure>)` | Static cycle edge in `graph { ... }` | Sender's non-negative integer measure decreases strictly each lap, guarded by an O(1) runtime counter (elided where statically proven); emits `LapReport` every 10x magnitude step |

- Bare unbounded static cycle edges inside `graph { ... }` are compile-time errors. Iteration counters roll back alongside transactions.

---

## 5. Target Platforms and Compilation Architecture

### 5.1 Five-Target Core Mapping Overview

| Topic | Five-Target Lowering (TypeScript / Kotlin / Rust / Swift / Dart) |
| --- | --- |
| Default `Int` | Native `i32` (overflow/div-by-zero traps via `panic`; recoverable ops use `.checkedAdd`/`.checkedSub`/`.checkedMul`/`.checkedDiv`/`.checkedRem`/`.checkedNeg`/`.checkedAbs` returning `Result<T, ArithErr>`); wide ranges use explicit `i64` |
| `Float32` | `v1 mixed`: `Value = Float32`, `Accumulator = Float` (`f64`), widening bounds once via `.toF64()` and narrowing once at storage writes (TS `Math.fround(...)`, Dart isolate-local reusable `Float32List(1)`) |
| `Decimal` | `std.decimal` pure-Beep IEEE 754-2019 BID128 (zero-reference dead-code eliminated) |
| Immutable values & CoW | Core 2+1 containers (`Array`/`MutArray`/`ReadOnlySlice`); compiler-generated `markShared()` via `containsCowContainer`; Rust `Arc<T>` / `Arc::make_mut`; Swift native CoW; TS/Kotlin/Dart unidirectional `shared` bit + `.freeze()`; `std.typed` unboxed arrays |
| Interface values & mutable handles | TS/Kotlin/Dart interface names, Swift `any I`; Rust `P-17`: in-island mutable `Rc<RefCell<T>>`, cross-island immutable `Sendable` `Arc<T>`, cross-thread `@pureHost` `Arc<dyn I + Send + Sync>` |
| Recursive `enum` | Rust compiler inserts `Box<T>` automatically on recursive payload fields per strongly connected component (SCC); Swift uses `indirect enum`; other targets use reference types |
| Error handling | Pure-value `Result<T, E>` across all six targets; Swift adds convenience `BeepResult<T, E>` extension (`toSwiftResult()` and `get() throws(E)`); `.unwrap()` and `.expect(...)` permanently forbidden |
| Strings | TS/Kotlin/Dart native UTF-16; Swift `utf16` view + `utf8` equality; Rust UTF-8 (no hidden `OnceLock` table) with explicit on-demand `Utf16Index`/`Utf16Cursor` |
| Byte I/O | TS `DataView`, Kotlin `ByteBuffer` (`ByteOrder.LITTLE_ENDIAN`), Rust `from_le_bytes`, Swift `loadUnaligned`, Dart `ByteData` |
| Islands & flows | Graphs fuse into monomorphic functions at compile time; `flow fn` lowers to coroutine-free state machines at `await`/`checkpoint` |

#### Five-Target `@host` ABI Type Mapping

| Beep Type | TypeScript | Kotlin | Rust | Swift | Dart |
| --- | --- | --- | --- | --- | --- |
| `Int` (`Int32`) | `number` | `Int` | `i32` | `Int32` | `int` |
| `Int64` | `bigint` | `Long` | `i64` | `Int64` | `fixnum.Int64` (unified across Dart VM & Web; unboxed to `int` in non-escaping VM loops) |
| `UInt64` | `bigint` | `ULong` | `u64` | `UInt64` | `BigInt` |
| `Float32` | `number` | `Float` | `f32` | `Float` | `double` |
| `Float64` (`Float`) | `number` | `Double` | `f64` | `Double` | `double` |
| `Decimal` (`Decimal128`) | `Decimal128` (opaque value) | `Decimal128` (opaque value) | `Decimal128` (value struct) | `Decimal128` (value struct) | `Decimal128` (opaque value) |
| `Bytes` (in / out) | `ReadOnlyUint8View` / `Uint8Array` | `ReadOnlyByteBuffer` (`ByteBuffer.asReadOnlyBuffer().order(ByteOrder.LITTLE_ENDIAN).slice()`) / `ByteArray` | `&[u8]` (borrowed in) / `Vec<u8>` (owned out) | `Data` | `UnmodifiableUint8ListView` / `Uint8List` |
| `ReadOnlySlice<Int32>` | `ReadOnlyInt32View` (type-checked read-only) | `ReadOnlyIntBuffer` (`ByteBuffer.asReadOnlyBuffer().order(ByteOrder.LITTLE_ENDIAN).slice()`) | `&[i32]` | `#if compiler(>=6.2)` `Span<Int32>` (fallback: scoped `UnsafeBufferPointer<Int32>`) | `UnmodifiableInt32ListView` |
| `BytesView` | `ReadOnlyUint8View` (type-checked read-only) | `ReadOnlyByteBuffer` (`ByteBuffer.asReadOnlyBuffer().order(ByteOrder.LITTLE_ENDIAN).slice()`) | `&[u8]` | `#if compiler(>=6.2)` `RawSpan` (fallback: scoped `UnsafeRawBufferPointer`) | `UnmodifiableUint8ListView` |
| `Option<Option<T>>` | `BeepOption<BeepOption<T>>` (tagged) | `BeepOption<BeepOption<T>>` (tagged) | `Option<Option<T>>` | `T??` (native nested) | `BeepOption<BeepOption<T>>` (tagged) |
| `Result<T, E>` | `BeepResult<T, E>` (`{ ok: true, value: T } \| { ok: false, error: E }`) | `BeepResult<T, E>` | `Result<T, E>` | `BeepResult<T, E>` (with `toSwiftResult()` / `get() throws(E)`) | `BeepResult<T, E>` |
| Payload `enum` / ADT / `@open enum` | Discriminated union `{ $tag: "...", ... }` | `sealed interface` / `sealed class` | `enum` | `enum` | `sealed class` |
| Exported `flow fn` (async + cancel) | `(..., signal?: AbortSignal) => Promise<T>` | `suspend fun` (structured `CoroutineContext`) | `Future<Output = T>` + `CancelToken` | `async` (structured `Task`) | `Future<T>` + `CancelToken?` |

- **Nested `Option` disambiguation**: TypeScript, Kotlin, and Dart emit tagged `BeepOption<T>` for `Option<Option<...>>` so `None` and `Some(None)` never merge into nullable `undefined` or `null`.
- **Swift parameter labels**: `@host` preserves Swift parameter labels by default; omit selectively with `@host(swiftLabel: "_")`.
- **Dart `Int64` unified signature**: `@host` exports use `fixnum.Int64` uniformly across Dart VM and Web, avoiding target-split signatures while unboxing non-escaping 64-bit loops on Dart VM.
- **TypeScript `bigint` serialization**: Serialize `Int64`/`UInt64` (`bigint`) through Beep `@codec` (do not use native `JSON.stringify`).
- **Host keyword escaping**: Identifiers colliding with target keywords (`class`, `in`, `fun`, `match`, `type`, `var`, `default`, `async`) escape deterministically (TS trailing `_` or quoted property, Kotlin backticks `` `in` ``, Rust `r#match`, Swift backticks `` `default` ``, Dart `$class` / `class_`).

#### Five-Target `host island` External Event Binding & Unsubscription

| Direction | TypeScript | Kotlin | Rust | Swift | Dart |
| --- | --- | --- | --- | --- | --- |
| **Host -> Beep** (`in` port non-blocking push to `EdgeQueue`) | `emit(payload: P): BeepResult<void, QueueErr>` | `fun emit(payload: P): BeepResult<Unit, QueueErr>` | `fn emit(&self, payload: P) -> Result<(), QueueErr>` | `func emit(_ payload: P) -> BeepResult<Void, QueueErr>` | `BeepResult<void, QueueErr> emit(P payload)` |
| **Beep -> Host** (`out` port subscribe & unsubscribe) | `subscribe(cb: (p: P) => void, signal?: AbortSignal): () => void` | `fun subscribe(onEvent: (P) -> Unit): AutoCloseable` (or `Flow<P>`) | `fn subscribe(&self, cb: impl Fn(P) + Send + 'static) -> SubscriptionHandle` (RAII `Drop` sends cancel over non-blocking channel; releases internal lock before post-lock outbox dispatch) | `func events() -> AsyncStream<P>` (`.bufferingNewest(n)` / `.bufferingOldest(n)`, `Task` cancel unsubscribes) | `StreamSubscription<P> listen(void Function(P) onEvent)` (`StreamController(sync: false)` prevents reentrancy; `cancel()` unsubscribes) |

- Pushing to `in` ports is always non-blocking and exception-free across `@host`, returning `SendOutcome` (`Sent | EvictedOldest | DroppedNewest | Full`) or `Err(QueueErr)` when `bounded(n)` is full.
- Unsubscription and release on `out` ports are idempotent and immediately drop callback references to prevent listener leaks.

### 5.2 Single-Version Sectioned Binary `.bbc` and `bir.IrProgram` Interface Boundary

- The standalone frontend Typer emits unified **`bir.IrProgram` (`packages/bir/`)** (extended with Beep VM lifecycle, memory, and flow metadata). `BirToBbc` serializes `bir.IrProgram` into one **Sectioned Binary `.bbc`** file per module (`formatVersion = 1`, Little-Endian; full wire specification in [`bbc-binary.md`](bbc-binary.md)) plus a `LinkManifest`. `.bbc.json` is retained only for `--emit-debug-ir` inspection.
- **Section layout**: 12-byte header (`Magic "BBBC"`, `formatVersion = 1`, `flags = 0` with unknown bits rejected) + 16-byte/entry Section Directory (`META = 0x0001`, `POOL = 0x0002`, `BODY = 0x0003`, `SMAP = 0x0004`, `DATA = 0x0005`, `EXT_* = 0x0100+` with UTF-8 name headers; duplicate `sectionId` and `u32` offset overflows are rejected).
- **Incremental cache and constant-pool isolation**: `POOL (0x0002)` stores only interface strings, canonical types, and public spans. Function-body strings and byte constants reside in `BODY.ConstPool`. Downstream type checking reads only `META + POOL` and skips `BODY` and `SMAP` with zero parsing. `signatureHash = sha256First16Pair(metaView, poolView)` excludes `SMAP` and `BODY.ConstPool`, so editing comments, blank lines, or body literals preserves cache hits.
- **46 native opcodes (`0x01`-`0x2E`)**: Covers Beep IR operations with zero Haxe-specific `null`/`try`/`throw`/`enumIndex`/`enumParameter` nodes. `0x08 const_string` indexes `BODY.ConstPool`, `0x0E field_set` forbids mutating immutable `record` values, `0x15 call` carries `callKind`, and `BODY` local tables include `inout` slots plus `FlowFrame`/`DeferStack` metadata. BeepVM ignores and never executes `META.typeFns` on untrusted plugins.
- **Large static tables and JVM `<clinit>` guard**: On Kotlin/JVM targets, large static constant tables use chunked initializer functions or runtime decoding from `const_bytes` to stay within the JVM 64 KB `<clinit>` bytecode limit.
- **Unified `bir.IrProgram` (`packages/bir/`) boundary**: `packages/typer/` (Boring Typer) and the standalone `Beep Typer` emit unified `bir.IrProgram`. **Consumer A (`packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/`)** consumes `bir.IrProgram` directly (stripping/ignoring VM-only lifecycle annotations where GC or native ownership applies). **Consumer B (BeepVM Runtime)** uses `BirToBbc` to emit `.bbc`, validated and loaded by `BbcReader` for execution on L1/L2/L3 paged linear memory.

### 5.3 Dual Execution Targets and Security Boundaries

| Dimension | BeepVM (Bytecode VM in Boring) | Five-Target Native Transpilation (`boring`) |
| --- | --- | --- |
| Strict equivalence | Core pure value computation & codec layer (value types, ADTs, numerics, `std.decimal`, `Result`, `@codec` across 6 targets) | Identical |
| Primary role | Dynamic scripts, **untrusted `.bbc` plugin sandboxes**, deterministic replay, `vmFuel`, per-island L3 arenas | **Trusted application code**, layout engines, high-performance native runtimes, and the compiler itself |
| Memory & CoW | Self-managed paged linear memory (size-class slab + `LargePage` + per-island L3 arena, zero `unsafe`, zero tracing GC; see [`vm-memory.md`](vm-memory.md)) | Five-target native memory models with compile-time `containsCowContainer` / `markShared()` CoW fast paths |
| Exceptions & fault radius | Untrusted `.bbc` plugins run exclusively in BeepVM; every `panic` turns into a VM Trap and reclaims L2/L3 pages | Trusted app code: Rust/Swift abort; TS/Kotlin/Dart throw unrecoverable exception |
| Budget model | Deterministic `vmFuel` instruction counting | Cooperative `nativeEpoch` / `CancelToken` |

---

## 6. Verification Scenarios and Targeted Self-Tests

The verification suite covers **application and library writeups (`01-29`)**, **architecture conformance scenarios (`30-42`)**, **engineering writeups (`43-48`)**, and **targeted self-tests (`90-100`)**. The automated runner (`node run-v6-node.mjs`) executes `30-42` and `90-99` (24 reports, 627 checks, 0 failures):

| Range | Covered Topics |
| --- | --- |
| `01-29` | Domain modeling, state machines, text/binary processing, and library interface writeups (`trywrites/`) |
| `30-34` | Dual Tier-1 target parity, GC CoW hot loops & `MutArray.freeze()`, unified value `Result<T, E>` lowering, cross-Enclave diamond rejection & `flow all`, `@open enum` + `Int(i32)`/`Decimal128` decoding & monomorphization caps |
| `35-38` | Multi-producer fan-in per-channel backpressure, orphan rule & `newtype` adapters, `TypeVmEvaluator` + `RecordType +/-` + 3-tier Pre-Bake, `std.decimal` decoupling + numeric suffixes + `v1 mixed` floating-point |
| `39-42` | Trailing-closure middleware layers, generic enum dropdown + open-generic grid + `@structuralDerive` + `CanonicalKey`, slice-committing `checkpoint` + `@on($cancel)` + `defer` + island-boundary `emits`, `tiqian` zero-copy `ReadOnlySlice` + `@pureHost` + `Iso.new` |
| `43-48` | Production-scale writeups (`tiqian` CJK paragraph layout, system calls, plugin `.bbc` loader `47-plugin-host-bbc-loader.beep`, type-computed router/ORM `48-type-level-router-and-orm.beep`) |
| `90-100` | Dual-target standards, CoW semantics, backend bridge (RB01-RB04), error lowering, cross-Enclave diamond, `@open enum` & monomorphization, `TypeVmEvaluator`, two-tier undo log + slice `checkpoint` + `EdgeQueue` deadlock, interface coherence & capability isolation, single-version Sectioned Binary `.bbc` (TLV + `SMAP` + 46 opcodes), grammar conformance G01-G14 |

---

## 7. Settled Design Choices and Open Engineering Items

Settled Beep 1.0 semantics:
- **`Path` representation**: Opaque value type `Path` (never bare `String`).
- **Heterogeneous error types in `all`**: Arms align explicitly via `.mapErr(...)`.
- **No core `Nat` type**: Non-negative invariants are expressed through domain validation or newtype wrappers.
- **Handler name omission**: `@on(text) fn(q)` may omit duplicating the port name as the handler function name.

Open engineering items:
1. **Heterogeneous multi-port binding syntax**: Finalize syntax and lowering for `@on(add(sku), setQty(l))`.
2. **Standalone Typer and unified `bir.IrProgram` integration**: Complete connection from the Beep Standalone Typer into `bir.IrProgram` (`packages/bir/`) for `packages/brbr/` (`ts`, `kotlin`, `rust`, `swift`, `dart`) and `BirToBbc -> .bbc -> BbcReader -> BeepVM`, complete the TS / Kotlin / Swift / Dart columns of `target-semantic-policy.md`, and ship the pure-Beep BID128 `std.decimal` implementation.

---

## 8. Prototype Usage and Layout

```bash
node run-v6-node.mjs             # Zero-dependency Node + esbuild runner for 24 scenarios & self-tests (627 checks)
bun run-all.ts --current         # Bun runner for current scenarios and rule self-tests
```

| File / Directory | Purpose |
| --- | --- |
| `docs/language-spec.md` | Beep 1.0 Language Specification (this document) |
| `docs/bbc-binary.md` | Sectioned Binary `.bbc` (`formatVersion = 1`) wire format specification |
| `docs/vm-memory.md` | BeepVM self-managed paged linear memory specification (per-island generational arena, zero `unsafe`, deterministic release) |
| `docs/index.md` / `docs/implementation-plan.md` | Specification index and engineering implementation roadmap |
| `core/types.ts`, `core/details.ts` | Compile-time type operations, generic constraints, operator traits, orphan rule, `@structuralDerive`, `CanonicalKey`, and JSON codecs |
| `core/numstr.ts`, `core/noexcept.ts` | `i32`/`i64`/fixed-width integers, `Decimal128`, `v1 mixed` floating-point, 4-view strings, binary readers/writers, and pure-value `Result<T, E>` |
| `core/hostif.ts`, `core/sysif.ts` | `extern interface`, `@pureHost`, `ReadOnlySlice`/`Iso.new`, and `std.sys` (including `Fs.withFile`) |
| `core/runtime.ts`, `core/emits.ts` | Island runtime, two-tier undo log, slice-committing `checkpoint`, `@on($cancel)`, `EdgeQueue` backpressure and deadlock detection, cross-Enclave diamonds, and island-boundary `emits` |
| `core/astfmt.ts` | Single-version Sectioned Binary `.bbc` (46 opcodes, TLV + ULEB128, `SMAP` isolation, directory validation) and `LinkManifest` |
| `beep-prototype/scenarios/`, `beep-prototype/selftests/` | Architecture scenarios `30-42` and targeted self-tests `90-100`; full set of 48 `.beep` writeups `01-48` resides in `trywrites/` |

---

## 9. Conformance Audit Consolidations

This section consolidates normative constraints verified across the full grammar, type checker, runtime, and five-target ABI audits:

- **Specification and grammar gate**: All 48 active `.beep` writeups are numbered consecutively `01`-`48` under `trywrites/`, paired with 13 executable `.ts` scenario runners under `beep-prototype/scenarios/`. Grammar conformance gate `selftests/100-beep-grammar-conformance.ts` covers G01-G14, enforcing single/multi-line `match` arrows (`=>`), `fn(...) => expr` / `fn(...) { ... }` closures, and prohibition of Rust `|x|` closures.
- **Field ordering and type metadata**: Internal record representation separates `fields` (alphabetical canonical order for structural equality, hashing, and monomorphization) from `declOrder` (source declaration order for diagnostics, `keys(R)`, and named ABI layout). `fields(R)` remains a compile-time heterogeneous `(name, ty, vis)` table inside `TypeVmEvaluator` and cannot escape as a runtime value. The `@host` anonymous-record ban checks structured `origin` metadata and does not use naming regexes. `prebakeType` uses memoized DAG traversal with a unified fuel limit, accepting indirect cycles through nominal `enum` or `@host class` while rejecting direct `record -> record` cycles.
- **CoW ownership, `inout`, multi-slice returns, and mmap handles**: `MutArray.freeze()` and `MutMap.freeze()` consume the mutable binding and keep `shared = false` until explicitly cloned or sent across an island boundary. `inout` exclusivity rejects both write-write and read-write subscript overlaps (`f(inout a[i], inout a[j])`, `f(inout a[i], a[j])`, `f(inout a[i], a)`), direct `state.*` bindings, `flow fn` parameters, and borrows crossing `await`, `checkpoint`, or `defer`. Multi-input view returns require explicit `-> ReadOnlySlice<T> from a` annotations. `ReadOnlyBytesBlob` provides an immutable mmap handle safe to hold across `checkpoint` suspensions. Both `ReadOnlySlice<T>` and `BytesView` expose `.toOwned()`.
- **Numeric and floating-point determinism**: TypeScript narrows `Float32` storage boundaries with `Math.fround(...)`. `std.math.*` defaults to deterministic pure-software `CORE-MATH` (`<= 0.5 ULP`), with `Math.fast.*` (`fdlibm <= 2 ULP`) as the documented fallback floor and implicit FMA contraction disabled (`-ffp-contract=off`). `Decimal128` implements IEEE 754-2019 `preferredExponent` (preserving zero quantum on `add`, `sub`, `mul`, `neg`), sticky-bit rounding when scale gaps exceed 34 digits, and strict lexical parsing rejecting leading/trailing whitespace. File offsets `> 2 GiB` in `std.sys` use explicit `Int64` / `UInt64`.
- **Errors, `let-else`, and `Closeable` split**: With `.unwrap()` and `.expect(...)` permanently forbidden, refutable binding uses `let PATTERN = expr else { diverging }`. `Closeable` splits fallible `writes fn flush() -> Result<Unit, IoError>` from infallible `writes fn close() -> Unit`. `std.sys.withFile` lowers handle release into an unconditional `finally` block on GC hosts (TypeScript, Kotlin, Dart) so file descriptors release even on `panic`, preserving `Inner(E)` inside `WithFileError<E>`. `panic` never enters `$fault` and does not promise `defer` execution; plugin fault isolation runs inside the BeepVM sandbox.
- **Concurrency, `$cancel`, and tombstones**: `trySend` returns the 4-state `SendOutcome` (`Sent | EvictedOldest | DroppedNewest | Full`). When `stepRunning == false`, only system `$cancel` and explicitly declared read-only control signals bypass the normal mailbox; ordinary user ports (including ports named `"pause"`) obey normal write serialization. `BoundedEdge.send()` supports `AbortSignal` cancellation and `timeoutMs` with immediate waiter and wait-graph cleanup. A `BeepPanic` inside an island slice skips `defer`, discards uncommitted state and outbox messages, and immediately despawns the island. Timed tombstones use a bounded LRU cache (`4096`); `"forever"` Saga completion tombstones are stored separately and are never evicted by LRU.
- **Five-target `@host` and `@codec`**: Swift `@host` preserves parameter labels by default (opt-in `@host(swiftLabel: "_")`), emits `#if compiler(>=6.2)` `Span<Int32>` / `RawSpan` with fallback to `UnsafeBufferPointer<Int32>` / `UnsafeRawBufferPointer`, and provides `BeepResult<T, E>` helpers `toSwiftResult()` and `get() throws(E)`. Kotlin view parameters use `ReadOnlyIntBuffer` / `ReadOnlyByteBuffer` with mandatory `ByteOrder.LITTLE_ENDIAN` and `.slice()`. `@codec` encodes `Int64`/`UInt64` as canonical base-10 JSON strings, `Bytes` as unpadded base64url (RFC 4648 Section 5), and `@open enum` unknown subtrees as validated `std.json.RawJson`, enforces the sealed-record auto-decode guard, supports JSON internal/adjacent/bare-string tags and `omitIfNone`, and distinguishes JSON wire compatibility from native source/ABI breaking changes.
- **Syntax closures**: `f(x)\n{ ... }` is a compile-time syntax error. `expr |> f?` is a syntax error (`(expr |> f)?` is required). Closures use `fn(...) => expr` or `fn(...) { ... }` exclusively.

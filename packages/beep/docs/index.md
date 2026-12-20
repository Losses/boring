# Beep 1.0 Specifications

Beep 1.0 is a unified language for deterministic cross-platform libraries and sandboxed host-embedded plugins.

## System Overview

- **Value-Semantic Core + Optional Islands & Flows**: Pure libraries are built from immutable records, tagged enums, composition via `interface` and `impl I for T`, and explicit `Result<T, E>` values. Stateful concurrent modules and sandboxed plugins use isolated `island` actors, `flow fn` coroutines, and bounded typed channels.
- **Dual Tier-1 Consumers of `.bir` (`formatVersion = 1`)**:
  - **Native Five-Target Pipeline**: The Beep frontend emits binary `.bir`, which `BirReader` exposes through the read-only `boring.ir.*` Shadow Shim to the Reflaxe backends (TypeScript, Kotlin, Rust, Swift, Dart).
  - **BeepVM Sandbox**: A zero-`unsafe` bytecode virtual machine written in Boring loads the same `.bir` binary, lowers it to flat VM bytecode, and executes it under deterministic `vmFuel`, `nativeEpoch`, and paged linear-memory quotas.
- **Core Guarantees**:
  - Explicit error handling with `Result<T, E>` values, `?`, `match`, and `let-else`.
  - Uniform `Int = Int32` (`i32`) across all six targets, with `Int64` and `UInt64` in `std.sys` for `> 2 GiB` offsets.
  - Bit-deterministic `v1 mixed` floating-point arithmetic (`f64` accumulation and comparison, single narrowing on `Float32` slot write) and `CORE-MATH` (`<= 0.5 ULP`) default transcendentals.
  - Capability-by-value FFI (`@host`, `@pureHost`, `ReadOnlySlice<T>`) with zero-copy host interop.

## Document Map

| Document | Scope |
| --- | --- |
| [`language-spec.md`](./language-spec.md) | Grammar, type system, `TypeVmEvaluator`, numerics, text, error model, CoW & `inout`, Islands/Flows, `@host` ABI, `std.sys`, and `@codec` |
| [`bir-binary.md`](./bir-binary.md) | `.bir` binary container (`META`, `POOL`, `BODY`, `SMAP`, `DATA`, `EXT_*`), 1-byte opcodes, SHA-256 hashing, and `boring.ir.*` Shadow Shim |
| [`vm-memory.md`](./vm-memory.md) | BeepVM 64 KiB paged memory (L1 Frame Stack, L2 Paged Heap, L3 Island Arena), saturating `refCount`, acyclic heap rules, and HashDoS protection |
| [`implementation-plan.md`](./implementation-plan.md) | Boring-implemented compiler frontend modules, `boring` Reflaxe integration, and sample verification |

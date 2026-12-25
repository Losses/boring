# Beep 1.0 Specifications

Beep 1.0 is a unified language for deterministic cross-platform libraries and sandboxed host-embedded plugins.

## System Overview

- **Value-Semantic Core + Optional Islands & Flows**: Pure libraries are built from immutable records, tagged enums, composition via `interface` and `impl I for T`, and explicit `Result<T, E>` values. Stateful concurrent modules and sandboxed plugins use isolated `island` actors, `flow fn` coroutines, and bounded typed channels.
- **Unified `bir.IrProgram` (`packages/bir/`) with Two Downstream Consumers**:
  - **Native Five-Target Codegen (`packages/brbr/`)**: The Beep standalone Typer emits unified `bir.IrProgram` (extended with Beep VM lifecycle/memory/flow metadata). `packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/` consumes `bir.IrProgram` directly, stripping/ignoring VM-only lifecycle annotations where GC or native ownership applies.
  - **BeepVM Runtime (`.bbc`, `BBBC` v1)**: `BirToBbc` emits single-version `.bbc` (`formatVersion = 1`) from `bir.IrProgram`. A zero-`unsafe` bytecode virtual machine written in Boring uses `BbcReader` to validate and load `.bbc`, lowers it to flat VM bytecode, and executes it under deterministic `vmFuel`, `nativeEpoch`, and L1/L2/L3 paged linear-memory quotas.
- **Core Guarantees**:
  - Explicit error handling with `Result<T, E>` values, `?`, `match`, and `let-else`.
  - Uniform `Int = Int32` (`i32`) across all six targets, with `Int64` and `UInt64` in `std.sys` for `> 2 GiB` offsets.
  - Bit-deterministic `v1 mixed` floating-point arithmetic (`f64` accumulation and comparison, single narrowing on `Float32` slot write) and `CORE-MATH` (`<= 0.5 ULP`) default transcendentals.
  - Capability-by-value FFI (`@host`, `@pureHost`, `ReadOnlySlice<T>`) with zero-copy host interop.

## Document Map

| Document | Scope |
| --- | --- |
| [`language-spec.md`](./language-spec.md) | Grammar, type system, `TypeVmEvaluator`, numerics, text, error model, CoW & `inout`, Islands/Flows, `@host` ABI, `std.sys`, and `@codec` |
| [`bbc-binary.md`](./bbc-binary.md) | `.bbc` binary container (`META`, `POOL`, `BODY`, `SMAP`, `DATA`, `EXT_*`), 1-byte opcodes, SHA-256 hashing, and `bir.IrProgram` / `BirToBbc` boundary |
| [`vm-memory.md`](./vm-memory.md) | BeepVM 64 KiB paged memory (L1 Frame Stack, L2 Paged Heap, L3 Island Arena), saturating `refCount`, acyclic heap rules, and HashDoS protection |
| [`implementation-plan.md`](./implementation-plan.md) | Boring-implemented compiler frontend modules, unified `bir.IrProgram` (`packages/bir/`), `packages/brbr/` integration, and sample verification |

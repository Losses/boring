# Beep 1.0

Beep 1.0 is a statically typed, value-semantic language with optional Islands & Flows concurrency and plugin sandboxing. Its standalone frontend compiles `.beep` source files into a Sectioned Binary IR (`.bbc`, `formatVersion = 1`) consumed by two Tier-1 targets:

1. **Five native targets** (TypeScript, Kotlin, Rust, Swift, Dart) via the read-only `boring.ir.*` Shadow Shim feeding the OCaml Haxe Reflaxe backends.
2. **BeepVM**, a zero-`unsafe` paged linear-memory bytecode virtual machine written in Boring.

## Repository Layout

| Path | Contents |
| --- | --- |
| `docs/index.md` | Specification index and architecture overview |
| `docs/language-spec.md` | Language grammar, type system, numerics, text, error model, memory, concurrency, `@host` ABI, and `@codec` |
| `docs/bbc-binary.md` | Sectioned Binary `.bbc` (`formatVersion = 1`) container, opcodes, hashing, and `boring.ir.*` Shadow Shim |
| `docs/vm-memory.md` | BeepVM paged linear-memory layout, reference counting, and sandbox metering |
| `docs/implementation-plan.md` | Compiler frontend modules (in Boring) and cross-target integration plan |
| `trywrites/` | 48 canonical `.beep` sample programs (`01`-`48`) |

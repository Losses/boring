# Beep specifications

> **Status Notice (Beep 1.0)**
>
> Several documents in this directory are early Wren-derived drafts and are **deprecated, superseded, or reference-only**. Beep does **NOT** aim for Wren compatibility; Wren is only a reference for the C VM engine foundation. Default `Int` is `i32` (not `i64`), composition + `interface` + `impl I for T` (with orphan rules) replaces single inheritance, `.unwrap()` is removed, and there is no separate "v2" split (1.0 only). `boring` remains standard Haxe with Reflaxe backends, with only Boring's Typer re-implemented with a thin Reflaxe-compatible extension layer for Beep extensions.

## Document status

| Document | Status | Notes |
| --- | --- | --- |
| [01-language.md](01-language.md) | Partially superseded | Early Wren-derived grammar draft; see banner for confirmed Beep 1.0 rules, `Result` lowering & debug stack-capture spec (`BORING_CAPTURE_STACK`), `std.decimal`, and `type` calculations. |
| [02-types-and-inference.md](02-types-and-inference.md) | Needs review | Contains Wren class/subtyping assumptions; verify against composition + `interface` + `impl` and `Int = i32`. |
| [03-objects-and-control.md](03-objects-and-control.md) | **Deprecated / Superseded** | Single-inheritance class model replaced by composition + `interface` + `impl I for T` (with orphan rules). |
| [04-errors-and-library.md](04-errors-and-library.md) | Valid reference (check `Int` width) | `Result`/`Option` error model and no `.unwrap()` align with Beep 1.0. |
| [05-vm-bytecode.md](05-vm-bytecode.md) | Valid reference | VM state, synchronous `ExecutionContext`, and bytecode verifier design remain useful reference. |
| [06-memory.md](06-memory.md) | Valid reference | Non-moving mark-sweep GC and root inventory remain useful reference. |
| [07-modules-embedding.md](07-modules-embedding.md) | Valid reference | Compile transaction state machine and embedding API remain useful reference. |
| [08-wren-reference.md](08-wren-reference.md) | **Reference Only** | Not a compatibility target; architectural reference for the C VM engine foundation only. |
| [09-lexer-expression-grammar.md](09-lexer-expression-grammar.md) | **Deprecated / Superseded** | Old Wren-derived lexer/grammar (`class ... is Base`, `construct`, `super`, name+arity dispatch). |
| [10-opcode-reference.md](10-opcode-reference.md) | Valid reference | Bytecode format and opcode encoding reference (verify class/inheritance opcodes against 1.0). |
| [11-abi-data-layouts.md](11-abi-data-layouts.md) | Valid reference | C ABI fixed-width data layouts, slots, outcomes, and callback ownership rules. |
| [12-compiler-architecture-and-references.md](12-compiler-architecture-and-references.md) | Valid reference (check architecture) | Compiler phase/table concepts apply; note `boring` remains standard Haxe + Reflaxe with a re-implemented Typer. |
| [implementation-plan.md](implementation-plan.md) | Needs review | References superseded docs (`01`, `03`, `09`) and Wren anchors. |

Beep is a statically typed language with an embeddable source compiler and virtual machine. Its syntax and runtime structure follow Wren where those choices fit the confirmed Beep rules.

## Normative documents

- [Language overview and grammar](01-language.md)
- [Type system and inference](02-types-and-inference.md)
- [Classes, methods, closures, and patterns](03-objects-and-control.md)
- [Errors and standard library behavior](04-errors-and-library.md)
- [Virtual machine and bytecode](05-vm-bytecode.md)
- [Memory management](06-memory.md)
- [Modules and embedding API](07-modules-embedding.md)
- [Wren source and behavior map](08-wren-reference.md)
- [Lexer and complete expression grammar](09-lexer-expression-grammar.md)
- [Opcode and bytecode reference](10-opcode-reference.md)
- [Embedding ABI data layouts](11-abi-data-layouts.md)
- [Compiler architecture and implementation references](12-compiler-architecture-and-references.md)
- [Implementation plan](implementation-plan.md)

The topic documents are normative as a set. A topic document owns the behavior named by its title. The Wren reference map records adopted and changed behavior with pinned source links. Product choices confirmed by the owner are stated as rules in the relevant topic documents.

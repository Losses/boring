# Beep

> **Documentation Status:** Several drafts under `docs/` are early Wren-derived specs that are **deprecated, superseded, or reference-only**. Beep does **NOT** aim for Wren compatibility (Wren is only a reference for the C VM engine foundation). See [docs/index.md](docs/index.md) for the current document status table before implementing from any spec.

Beep is a statically typed language with an embeddable source compiler and virtual machine. Its syntax and execution structure are based on Wren where those choices fit static typing and explicit error handling.

## Specifications

See [docs/index.md](docs/index.md) for the normative topic specifications and implementation plan. In particular, [compiler architecture and implementation references](docs/12-compiler-architecture-and-references.md) defines AST ownership, compiler phases, symbol/type tables, type-checker workflow, CFG analysis, lowering invariants, and how to use other compiler implementations as references.

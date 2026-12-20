# `boring-typer` — Standalone Boring Frontend & Type Checker

`packages/typer` is the independent, pure-Boring frontend and type checker for the Boring language (`.hx` / Boring subset). It compiles cleanly across all six Boring targets (`ts`, `kotlin`, `rust`, `swift`, `dart`, `haxe`) with zero dependency on the OCaml Haxe compiler runtime.

## Pipeline

```
Source (.hx)
  -> Lexer + Preprocessor (#if)
  -> Parser
  -> ModuleLoader
  -> Symbol / Signature Pass
  -> Bidirectional Typer + Unifier (Union-Find) + Exhaustiveness Checker
  -> Boring V01-V20 Validator
  -> Dual Emitters:
       (a) CanonDump   -> deterministic JSONL canonical typed AST (1:1 Haxe Oracle parity)
       (b) BirEmitter  -> sectioned binary .bir container (BBIR v1, aligned with packages/beep/docs/bir-binary.md)
```

See [`docs/architecture.md`](docs/architecture.md) for the complete specification.

## Package Layout

```
packages/typer/
├── boring.json               # Multi-target build config (ts, kotlin, rust, swift, dart, haxe)
├── README.md
├── docs/
│   └── architecture.md       # Unified architecture specification
└── src/typer/
    ├── Source.hx             # Span, LineIndex (O(log N)), DiagSeverity, DiagCode, Diagnostic
    ├── Token.hx              # Complete TokenKind enum and Token record
    ├── Ast.hx                # Untyped Haxe/Boring AST enums and records
    ├── Types.hx              # Semantic Ty, MonoVar (Union-Find), ReprRole, FloatRole, CapFlags
    ├── TypedAst.hx           # Typed IR (TypedProgram..TypedExpr, TEnumIndex/TEnumParameter, KAbstractImpl)
    └── Main.hx               # CLI entry point
```

## Strict Boring Coding Rules

All source files under `src/typer/` adhere strictly to pure-Boring rules:
- No `Dynamic`
- No `haxe.ds.Map` (uses `std.HashMap` / `std.SortedMap` / `std.StringBuf` / `std.Result`)
- No class inheritance except `haxe.Exception`
- No loop-body closures
- No `default` on enum `switch` (exhaustive pattern matching)
- No `.unwrap()` / `.expect()`

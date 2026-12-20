# `boring-typer` Architecture

`boring-typer` is a standalone, pure-Boring compiler frontend and type checker for Boring source modules (`.hx` subset). It runs identically across all six Boring compilation targets (`ts`, `kotlin`, `rust`, `swift`, `dart`, `haxe`) without embedding the OCaml Haxe compiler.

## 1. End-to-End Pipeline

```
  .hx source files
         │
         ▼
  ┌──────────────────────────┐
  │ Lexer + Preprocessor     │  #if / #elseif / #else / #end conditional compilation
  │                          │  Produces Token[] with LineIndex-backed Spans
  └────────────┬─────────────┘
               ▼
  ┌──────────────────────────┐
  │ Parser                   │  Recursive-descent + Pratt operator precedence
  │                          │  Produces untyped FileAst (imports, using, decls, exprs)
  └────────────┬─────────────┘
               ▼
  ┌──────────────────────────┐
  │ ModuleLoader             │  Resolves sourceRoots, package paths, imports, using,
  │                          │  and deterministic topological module ordering
  └────────────┬─────────────┘
               ▼
  ┌──────────────────────────┐
  │ Symbol / Signature Pass  │  Registers classes, interfaces, enums, abstracts,
  │                          │  typedefs, type params, and field/method signatures
  └────────────┬─────────────┘
               ▼
  ┌──────────────────────────┐
  │ Bidirectional Typer      │  Check/infer mode typing, Union-Find Unifier O(α(N)),
  │ + Exhaustiveness Checker │  overloads/abstract casts, switch exhaustiveness,
  │                          │  and monotonic TVar.id assignment
  └────────────┬─────────────┘
               ▼
  ┌──────────────────────────┐
  │ Boring V01-V20 Validator │  Enforces strict Boring language rules, ownership,
  │                          │  float roles, exception boundaries, and purity
  └──────┬──────────┬────────┘
         │          │
         ▼          ▼
  ┌───────────┐  ┌──────────────┐
  │ CanonDump │  │  BirEmitter  │
  │  (JSONL)  │  │ (.bir BBIR)  │
  └───────────┘  └──────────────┘
```

## 2. Pipeline Stages

### 2.1 Lexer & Preprocessor (`Source.hx`, `Token.hx`)
- **Source indexing**: `LineIndex` records line-start byte offsets and resolves any byte offset to 1-based `(line, col)` in `O(log N)` via binary search.
- **Diagnostics**: Structured `Diagnostic` records carry `DiagSeverity`, `DiagCode`, message, `Span`, and optional secondary labels.
- **Conditional compilation**: Evaluates `#if`, `#elseif`, `#else`, and `#end` directives against active define flags before the parser consumes the token stream, supporting boolean logic (`!`, `&&`, `||`, parentheses), string/int comparisons, and defined-flag tests.
- **Tokens**: Covers all Haxe/Boring keywords, identifiers, integer/hex/float/string/interpolated-string literals, operators (`...`, `>>>`, `>>>=`, `->`, `=>`, `??`, compound assignments), metadata prefixes (`@`, `@:`), punctuation, and `TEof`.

### 2.2 Parser (`Ast.hx`)
- Produces a self-contained `FileAst` preserving exact source `Span`s and declaration order (`declOrder`).
- Represents all Boring/Haxe constructs:
  - Package declarations, `import` (with alias and wildcard), and `using`
  - Metadata entries (`@name`, `@:name`, `@:name(args...)`) including `@:dataClass`, `@:valueType`, `@:extension`, `@:topLevel`, `@:sharedHandle`, `@:sealed`, and `@:build`
  - Type declarations: `class`, `interface`, `enum` (with unit and parameterized constructors), `abstract` (with `from`/`to` conversions and underlying type), and `typedef` (alias and anonymous structural types)
  - Full expression grammar: string interpolation, object literals, array/map literals, `new`, `cast`, `try`/`catch`, `throw`, `switch` (literal, constructor, variable, wildcard, OR-patterns, capture patterns, and `if` guards), closures, `for (x in iter)`, `while`/`do-while`, `if`/`else`, ternary, blocks, and typed local declarations (`var` / `final`).

### 2.3 ModuleLoader
- Resolves module paths across configured `sourceRoots` (e.g., `src`, `../../samples`).
- Tracks loaded modules by canonical dotted name (`pkg.Module`), detects circular type dependencies cleanly, and produces a deterministic module load order (sorted by canonical path where unconstrained).

### 2.4 Symbol & Signature Pass
- Populates module scopes and type tables before typing function bodies so mutually recursive classes, enums, abstracts, and static helpers resolve in a single pass.
- Computes canonical `TypeParamInfo`, `FnArg`, and `AnonField` signatures, preserving explicit `declOrder` for named types and sorting anonymous structural fields lexicographically.
- Maps metadata attributes into semantic `ReprRole` and `CapFlags` (`CAP_EXTERN`, `CAP_PURE_HOST`, `CAP_WRITES`, `CAP_SENDABLE`, `CAP_SEALED`).

### 2.5 Bidirectional Typer, Unifier & Exhaustiveness Checker (`Types.hx`, `TypedAst.hx`)
- **Bidirectional inference**: Separates `infer(expr)` and `check(expr, expectedTy)` so lambdas, enum constructors, array literals, `null` / `Option`, and empty containers propagate expected types cleanly without excessive type annotations.
- **Union-Find Unifier**: `MonoVar` stores a mutable `parent` / `binding` link with path compression for amortized `O(α(N))` unification, plus occurs checks to reject infinite recursive types.
- **Monotonic variable identity**: Every parameter and local variable receives a unique monotonic `TypedVar.id: Int` (RB03).
- **Enum & Abstract fidelity**:
  - Lowers enum constructor matching cleanly to `TEnumIndex` and `TEnumParameter` nodes (RB02) for parity with Haxe's typer and Reflaxe backends.
  - Preserves `KAbstractImpl` / `_Impl_` markers on abstract declarations (RB01) so single-field `@:valueType` newtypes map identically across backends.
- **Float roles**: Tags numeric expressions with `FloatRole` (`Value`, `Accumulator`, `Bits`, `Wire`, `NumericHelper`, `IntToFloat`).
- **Exhaustiveness checking**: Verifies `switch` expressions over enums, booleans, and sealed hierarchies cover all constructors/values without requiring wildcard `default` on closed enums.

### 2.6 Boring V01–V20 Validator
Runs directly on the typed IR before emission and reports `Diagnostic`s with structured `DiagCode`s:
- Enforces strict Boring subset invariants (no `Dynamic`, no unguarded `haxe.ds.Map`, no disallowed class inheritance, no loop-body closures, exhaustive enum switches, no unsafe `.unwrap()`/`.expect()` patterns).
- Verifies ownership/view non-escape rules, `@:valueType` single-field constraints, `FloatRole` consistency, and fault-boundary discipline.

## 3. Dual Emitters

### 3.1 `CanonDump` (Deterministic JSONL Oracle Parity)
Emits a canonical, deterministic JSONL stream of the typed program designed for 1:1 diffing against Haxe Typer's `Context.onAfterTyping` Oracle across all `boring` tests and `tiqian`:
- Deterministic key ordering and canonical type formatting matching Haxe type names (e.g., `Int`, `Float`, `Bool`, `String`, `Void`, `Null<T>`, `Array<T>`, `pkg.Type<A, B>`, `A -> B`).
- Normalized local `TVar.id` assignment, explicit `TEnumIndex` / `TEnumParameter` nodes, and `KAbstractImpl` markers.
- Source spans normalized to module-relative coordinates so output diffs are unaffected by checkout paths.

### 3.2 `BirEmitter` (Sectioned Binary `.bir` Container)
Emits one `.bir` file per module aligned with [`packages/beep/docs/bir-binary.md`](../../beep/docs/bir-binary.md):
- **Header (12 bytes, Little-Endian)**: magic `"BBIR"`, `formatVersion = 1`, `flags` (`hasDebugSmap`, `untrustedPlugin`), `sectionCount`, `reserved = 0`.
- **Section Directory (16 bytes/entry)**: strictly ascending, 4-byte aligned offsets with zero padding bytes:
  - `META (0x0001)`: module interface, imports with pinned `signatureHash`, exports with `declOrder` and `capFlags`, `compilerSemanticsHash`, `ReprRole`/`FloatRole` summaries, and digest slots.
  - `POOL (0x0002)`: deduplicated module-interface strings, canonical type descriptors, field/function signatures (no body-only literals or absolute file paths).
  - `BODY (0x0003)`: `BODY.ConstPool`, function offset index table, per-function local scope headers (`TVar.id`, `typeIdx`, `floatRole`, mutability/`isInout`), and typed opcode stream (`0x01`–`0x2E`).
  - `SMAP (0x0004, optional)`: isolated source file paths and line/column provenance spans.
  - `DATA (0x0005, optional)`: chunked read-only static tables.
- **Integrity digests**: 128-bit truncated `SHA-256` (first 16 bytes):
  - `signatureHash = sha256(META || POOL)[0..16]`
  - `bodyHash = sha256(BODY)[0..16]`
  - `contentHash = sha256(META || POOL || BODY)[0..16]`

## 4. Core Data Model Files

| File | Responsibility |
| --- | --- |
| `src/typer/Source.hx` | `Span`, `LineIndex` (`O(log N)` binary search), `DiagSeverity`, `DiagCode`, `Diagnostic` |
| `src/typer/Token.hx` | Complete `TokenKind` enum and `Token` record |
| `src/typer/Ast.hx` | Complete untyped Haxe/Boring AST enums and records |
| `src/typer/Types.hx` | `Ty`, `MonoVar` (Union-Find), `TypeParamInfo`, `AnonField`, `FnArg`, `ReprRole`, `FloatRole`, `CapFlags`, canonical formatting |
| `src/typer/TypedAst.hx` | `TypedProgram`, `TypedModule`, `TypedTypeDecl`, `TypedField`, `TypedFunc`, `TypedVar`, `TypedExpr`, `TEnumIndex`/`TEnumParameter`, `KAbstractImpl` |
| `src/typer/Main.hx` | Minimal CLI entry point wired into `boring.json` |

## 5. Multi-Target Build Configuration

`boring.json` defines six bundles (`ts`, `kotlin`, `rust`, `swift`, `dart`, `haxe`) with `outRoot: "../../out/typer"` and `sourceRoots: ["src", "../../samples"]`. The `typer` source set targets `typer.Main` (and will include `typer.TyperTests` when the test runner is added); `typer-rust` adds the standard Rust runtime types required by the Rust backend.

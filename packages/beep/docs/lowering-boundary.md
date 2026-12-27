# Beep Lowering Architecture Boundary

> **Status**: Normative boundary specification for Beep lowering across frontend, shared BIR passes, and native target backends.
> **Companion Specs**: [`index.md`](index.md), [`implementation-plan.md`](implementation-plan.md), [`language-spec.md`](language-spec.md).

This document defines the three lowering layers between Beep source and the five native target backends (`ts`, `kotlin`, `rust`, `swift`, `dart`). Every language transformation must live in the highest layer that owns its semantics.

---

## 1. Three Lowering Layers

### Layer 1: Beep Frontend Lowering (`packages/beep/src/beep/TyperLowerSync.hx`)

Shared Beep source semantics that are independent of any target runtime belong in `TyperLowerSync.hx` before emitting `bir.IrProgram`:

- **Unit representation**: Lower Unit `()` uniformly to `TVoid` (never emit `TAnon(_, [])` for Unit values or return types).
- **EnumRecord construction**: Lower `Record.fromKeys` to `EnumRecord.fromKeys`.
- **EnumRecord indexing**: Lower `EnumRecord` subscript access `m[e]` to `EnumRecord.get(m, e)`.
- **Expected-type record literals**: Construct `EnumRecord` or `Map` from anonymous object literals when the expected type requires it.
- **Enum reflection builtins**: Lower `E.cases` and `e.name` to canonical builtin calls. Do not rely on target-side property lookup.
- **Generic Enum key bounds**: Attach upper-bound constraints for generic `Enum` keys during frontend typing and lowering.
- **Type-expression matching**: Lower `keys<R>` and `ETypeExpr` type-parameter `match` forms in the frontend.
- **Record spread**: Expand record spread (`..:`) into explicit field construction.
- **Single-expression lambda returns**: Materialize implicit returns for single-expression lambdas (such as `.filter(k => !...)`).

### Layer 2: Shared Cross-Target BIR Passes (`packages/brbr/src/brbr/passes/*`)

Transformations shared across all five native targets that operate on `bir.IrProgram` belong in `packages/brbr/src/brbr/passes/`:

- **Top-level variable qualification**: Normalize `CKTopLevel` static qualifiers once in a shared pass. Do not strip them inside individual backends.
- **Pipeline and collection expansion**: Expand `Array.sortBy` and pipeline helpers, including return-type inference, in `PipelineExpandPass`.
- **Result propagation**: Lower `?` propagation on `Result` values in `ResultPropagatePass`.

### Layer 3: Target Backend Thin Emitters (`packages/brbr/src/brbr/targets/{ts,kotlin,rust,swift,dart}/`)

A target backend may only handle differences caused by that target language or runtime:

1. **Target standard library and global name conflicts**: TS DOM `Option`, `kotlin.Enum`, `dart:core.Enum`, and Rust `r#` keyword escaping.
2. **Target native ABI, type representation, and host runtime bindings**: TS `Option<T>` represented as `T | null | undefined`, TS `Bytes` `DataView` floating-point reads and writes (`getFloat`, `setFloat`, `getDouble`, `setDouble`), native `Result<T, E>` algebraic-type syntax, and `Decimal128` or `Html` host bindings.

Target backends must not add shared desugaring, type-inference fallbacks, or Beep builtin rewrites.

---

## 2. Rule of Two

If the same lowering rewrite or workaround is needed in two or more target backends, it is a shared compiler pass or frontend lowering responsibility. Do not copy it across targets. Move it upstream to Layer 1 (`packages/beep/src/beep/TyperLowerSync.hx`) or Layer 2 (`packages/brbr/src/brbr/passes/`).

---

## 3. Mandatory Revert Rule

Do not keep misplaced shared lowering logic inside a target backend after identifying it. Revert the misplaced target-side change and implement the shared semantics upstream in Layer 1 or Layer 2. Leaving a target-side workaround in place hides upstream bugs and causes silent divergence across the other four targets.

---

## 4. Independent QC P1 Blocking Gate

During post-change review (`implementation-plan.md` Section 2.7), an independent read-only reviewer must verify layer placement for every diff in `packages/brbr/src/brbr/targets/`. Any shared language desugaring, `CKTopLevel` stripping, builtin rewrite, or guessed type-constraint patch found inside a target backend is a **P1 architecture blocker** and must be reverted before completion.

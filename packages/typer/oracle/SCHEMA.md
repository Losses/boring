# Haxe Typer Oracle Schema (`schemaVersion: 1`)

Ground-truth typed-AST snapshots extracted directly from OCaml Haxe 4.3.7 via `Context.onAfterTyping` (`packages/typer/oracle/HaxeTyperOracle.hx`).

## File Format

- UTF-8 **JSONL** (one JSON object per line, `\n`-terminated).
- Deterministic ordering: sorted lexicographically by `(module, path, sortKey)`.
- Deduplicated by `(kind, module, path)`.
- All class fields (`fields`, `statics`) sorted by `name`; enum `constructs` sorted by `index`; metadata lists sorted lexicographically; `exprSummary` type sets (`returnTypes`, `throwTypes`, `callTypes`, `binopTypes`, `switchSubjectTypes`) and `kindCounts` keys sorted lexicographically.

## Compiler Defines

| Define | Required | Meaning |
| --- | --- | --- |
| `-D oracle_out=<path>` | no (default `out/typer-oracle/snapshot.jsonl`) | Destination JSONL file path. |
| `-D oracle_packages=<csv>` | no (default: all non-extern, non-builtin) | Comma-separated module prefixes (exact match `module == p` or child `module.startsWith(p + ".")`). Use `*` for all non-extern modules. |

## Record Shapes

All records share:

- `schemaVersion`: `1`
- `module`: `string` (Haxe module path, e.g. `"boring.VectorCodec"`)
- `name`: `string` (unqualified type name)
- `path`: `string` (qualified type path: `pack.join(".") + "." + name`, or `name` when `pack` is empty)
- `kind`: `"class" | "interface" | "enum" | "typedef" | "abstract"`
- `isPrivate`: `boolean`
- `typeParams`: `Array<{ name: string, constraints: string[] }>`
- `meta`:
  - `flags`: sorted subset of tracked compiler/boring metadata tags
  - `all`: sorted unique list of all `@:` metadata names on the type
  - `dataClass`, `valueType`, `extension`, `topLevel`, `sharedHandle`, `sealed`: booleans for quick filtering

### `class` / `interface`

Additional fields:
- `isExtern`, `isFinal`, `isAbstract`, `isAbstractImpl`: `boolean`
- `abstractOf`: `string | null` (for `KAbstractImpl`, the owning abstract's full path)
- `superClass`: `{ path: string, params: string[] } | null`
- `interfaces`: `Array<{ path: string, params: string[] }>`
- `constructor`: `ClassFieldRecord | null`
- `fields`: `ClassFieldRecord[]` (instance fields, sorted by `name`)
- `statics`: `ClassFieldRecord[]` (static fields, sorted by `name`)

### `ClassFieldRecord`

- `name`: `string`
- `kind`: `"var" | "method"`
- `isPublic`, `isStatic`, `isFinal`, `isExtern`, `isConstructor`: `boolean`
- `type`: canonical type string
- `meta`: sorted unique metadata names on the field
- For `kind == "var"`:
  - `hasInit`: `boolean`
  - `initType?`: canonical type string of initializer expression (when `hasInit`)
- For `kind == "method"`:
  - `args`: `Array<{ name: string, opt: boolean, type: string }>`
  - `ret`: canonical return type string
  - `locals`: `Array<{ name: string, type: string }>` (unique `TVar`s ordered by first-seen AST traversal; excludes top-level method parameters which live in `args`)
  - `exprSummary`:
    - `hasExpr`: `boolean`
    - `nodeCount`: total `TypedExpr` nodes
    - `returnCount`, `returnTypes`: `TReturn` count & sorted unique canonical types (`"Void"` when no value)
    - `throwCount`, `throwTypes`: `TThrow` count & sorted unique canonical types
    - `callCount`, `callTypes`: `TCall` count & sorted unique call result types
    - `binopTypes`: sorted unique `TBinop` result types
    - `switchCount`, `switchSubjectTypes`: `TSwitch` count & sorted unique subject types
    - `tryCount`: `TTry` count
    - `hasDynamicExpr`: `boolean`
    - `hasCastExpr`: `boolean`
    - `kindCounts`: sorted map of `TypedExprDef` counts (`TArray`, `TBinop`, `TCall`, `TCast`, `TField`, `TFor`, `TFunction`, `TIf`, `TNew`, `TReturn`, `TSwitch`, `TThrow`, `TTry`, `TUnop`, `TVar`, `TWhile`)

### `enum`

- `isExtern`: `boolean`
- `constructs`: `Array<{ name: string, index: number, args: Array<{ name: string, opt: boolean, type: string }> }>` (sorted by `index`)

### `typedef`

- `type`: canonical underlying type string (without expanding `TType` itself)

### `abstract`

- `isExtern`: `boolean`
- `underlying`: canonical underlying type string
- `from`: `string[]` (canonical types from `AbstractType.from`)
- `to`: `string[]` (canonical types from `AbstractType.to`)
- `fromFieldCount`: number of `from` entries backed by an explicit conversion field
- `toFieldCount`: number of `to` entries backed by an explicit conversion field
- `implPath`: `string | null` (full path to the `_Impl_` class when present)

## Canonical Type Stringifier (`formatType`)

Both `HaxeTyperOracle.hx` and `packages/typer` must implement identical rules:

1. **Monomorphs & Lazy**: Follow bound `TMono(r)` and `TLazy(f)` recursively. An unbound `TMono` renders as `"Unknown"`.
2. **`Null<T>`**: Preserved explicitly whether represented as `TAbstract(Null, [T])` (Haxe 4.3 default) or `TType(StdTypes.Null, [T])`. Nested `Null<Null<T>>` simplifies to `Null<T>`.
3. **Nominal Typedefs (`TType`)**: **Do NOT follow/expand** `TType` to its underlying definition. Render as `pack.Name` or `pack.Name<P1, P2>`.
4. **Type Parameters (`KTypeParameter`)**: Render as the bare parameter name (e.g. `T`, `K`, `V`).
5. **Classes / Interfaces / Enums / Abstracts**: Render as `fullPath` (omitting leading dot for empty `pack`, e.g. `Int`, `Float`, `Bool`, `Void`, `String`, `Array<T>`), plus `<P1, P2>` if type arguments are present.
6. **Function Types (`TFun`)**: Omit parameter names: `(T1, ?T2) -> R`. Optional arguments are prefixed with `?`.
7. **Dynamic**: `TDynamic(null)` -> `"Dynamic"`; `TDynamic(T)` -> `"Dynamic<T>"`.
8. **Anonymous Structures (`TAnonymous`)**:
   - Empty: `"{}"`.
   - Non-empty: fields sorted alphabetically by `name`, rendered as `"{ final a: Int, b: String }"`.
   - Cycle guard: revisiting an active `AnonType` renders `"{...}"`.
   - Depth guard: recursion depth `> 16` renders `"..."`.

## Reproduction Commands

The commands below record the historical pre-brbr OCaml Haxe snapshot invocations (`packages/compiler/` has since been replaced by `packages/brbr/`).

```bash
# Boring snapshot (samples/std, samples/boring, samples/tests, haxe.crypto)
cd /home/losses/Development/tq-workspace/boring
/nix/store/98pb92k7pi6g5cifmg872jn18kghaxw5-haxe-4.3.7/bin/haxe \
  -cp /nix/store/ch901mw058pjvr3nyxgwxps31vc46wmm-source/src \
  -cp packages/compiler/reflaxe/ts/std-shadow \
  -cp packages/compiler \
  -cp samples \
  -cp packages/registry/src \
  -cp packages/driver/src \
  -cp packages/typer/oracle \
  --macro "Intercept.run(['samples', 'packages/registry/src'])" \
  --macro "haxe.macro.Compiler.addGlobalMetadata('boring', '@:build(std.RecordMember.build())')" \
  --macro "include('std', true, null, ['samples'])" \
  --macro "include('boring', true, null, ['samples'])" \
  --macro "include('tests', true, ['tests.EscapingTraitIdentityTests', 'tests.f32.*', 'tests.E0308FiTests'], ['samples'])" \
  --macro "include('haxe.crypto', true, null, ['samples'])" \
  --macro "HaxeTyperOracle.install()" \
  -D oracle_out=out/typer-oracle/boring-snapshot.jsonl \
  -D oracle_packages=std,boring,tests,runtime,registry,haxe.crypto \
  --no-output

# Tiqian snapshot (engine-haxe/src and platforms/web/shared/src)
cd /home/losses/Development/tq-workspace/tiqian
/nix/store/98pb92k7pi6g5cifmg872jn18kghaxw5-haxe-4.3.7/bin/haxe \
  -cp /nix/store/ch901mw058pjvr3nyxgwxps31vc46wmm-source/src \
  -cp /home/losses/Development/tq-workspace/boring/packages/compiler/reflaxe/ts/std-shadow \
  -cp /home/losses/Development/tq-workspace/boring/packages/compiler \
  -cp /home/losses/Development/tq-workspace/boring/samples \
  -cp engine-haxe/src \
  -cp engine-haxe/macros \
  -cp platforms/web/shared/src \
  -cp /home/losses/Development/tq-workspace/boring/packages/typer/oracle \
  --macro "Intercept.run(['engine-haxe/src', 'platforms/web/shared/src'])" \
  --macro "haxe.macro.Compiler.addGlobalMetadata('org.tiqian', '@:build(std.RecordMember.build())')" \
  --macro "include('org.tiqian', true, null, ['engine-haxe/src', 'platforms/web/shared/src'])" \
  --macro "HaxeTyperOracle.install()" \
  -D oracle_out=/home/losses/Development/tq-workspace/boring/out/typer-oracle/tiqian-snapshot.jsonl \
  -D oracle_packages=org.tiqian \
  -D tiqian_ts \
  --no-output
```

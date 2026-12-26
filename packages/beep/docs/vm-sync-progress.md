# Beep VM Sync Progress

This file tracks completed and pending work units from `packages/beep/docs/implementation-plan.md`.

## Work Unit Status

| ID | Title | Status | Verification Summary |
| --- | --- | --- | --- |
| `WU-01` | `BbcReader.hx` baseline `std.HashMap`, `readU32LE` bit-31 and bounds audit | DONE (QC PASS) | `BbcAssertTest`: `trywrites=48/48`, `wu01Pos=3/3`, `wu01Neg=14/14`, `failures=0`; `TyperTests`: `326/326`; `BrbrTests`: `64/64`; 5 native compilers exit `0` (`tsc --strict`, `kotlinc`, `swiftc -typecheck -swift-version 5`, `dart analyze`, `cargo check --offline`); independent QC verdict `PASS` (`0` P0, `0` P1) |
| `WU-02` | `bir.IrProgram` Beep extension metadata | DONE (QC PASS) | `BirTests`: `102/102`; `BrbrTests`: `64/64`; `verify-selfhost.sh`: PASS; `doc-style`: `hits: 0`; independent QC verdict `PASS` (`0` P0, `0` P1) |
| `WU-03` | Extend existing `IrDataTable` & `DATA (0x0005)` chunking metadata | DONE (QC PASS) | `BirTests`: `168/168`; `BrbrTests`: `64/64`; `verify-selfhost.sh`: `VERIFY SELFHOST OK`; `doc-style`: `hits: 0`; independent QC verdict `PASS` (`0` P0, `0` P1) |
| `WU-04` | `BirVerify.hx` rules for Beep lifecycle, acyclicity & `RB01`–`RB04` | DONE (QC PASS) | `BirTests`: `187/187`; `BrbrTests`: `64/64`; `verify-selfhost.sh`: `VERIFY SELFHOST OK` (`TyperTests`: `326/326`, `LexerTest`: `63/63`, `trywrites`: `48/48`); `doc-style`: `hits: 0`; Track A `WU-01`–`WU-04` `4/4` closed; independent QC verdict `PASS` (`0` P0, `0` P1) |
| `WU-05` | Extract pure `bir.analysis.LivenessMove` from `RustLivenessMove.hx` | DONE (QC PASS) | `BirTests`: `221/221`; `BrbrTests`: `64/64`; `verify-selfhost.sh`: `VERIFY SELFHOST OK`; `typer tsc --strict`: `0 errors`; `BbcAssertTest`: `48/48` + `wu01Pos=3/3` + `wu01Neg=14/14`; `VmAssertTest`: `15/15`; `TypeVmAssertTest`: `16/16`; `Main`: `48/48`; `doc-style`: `hits: 0.`; independent QC verdict `PASS` |
| `WU-06` | Extract pure `bir.analysis.PlaceBorrow` and exclusivity checks | DONE (QC PASS) | `BirTests`: `264/264`; `BrbrTests`: `64/64`; reverse import `import brbr\|import beep` in `packages/bir/src/`: `0` matches; `doc-style`: `hits: 0.`; 2 rounds independent QC closed (`VERDICT: PASS`, `P0: 0, P1: 0`, including `PlaceRoot { PRLocal; PRThis }` fix) |
| `WU-07` | Extract pure `bir.analysis.OwnershipSummary` | DONE (QC PASS) | `BirTests`: `289/289`; `BrbrTests`: `64/64`; `BrbrTsTests`: `274/274`; `verify-selfhost.sh`: `VERIFY SELFHOST OK` (`0` errors across `35` files, `TyperTests`: `326/326`, `beep`: `48/48`); `doc-style`: `hits: 0.`; reverse import `import brbr\|import beep` in `packages/bir/src/`: `0` matches; synced `brbr-ts` root-cause fix (`__boring_array_remove` helper + `TERuntimeHelperCall` import + multi-`_` param deduplication) and `BirVerify.hx` `RB02` enum unwrap/wildcard fixes (`692b401a2`, `9c7cca110`); 2 rounds independent QC (`VERDICT: PASS`, `P0: 0, P1: 0`) |
| `WU-08` | Align Rust backend passes & adapters with `bir.analysis.*` | DONE (QC PASS) | `BirTests`: `302/302`; `BrbrTests`: `82/82`; `doc-style`: `hits: 0.`; `BrbrCli` compile `0` errors; reverse import `0` matches; Track B `4/4` closed; 2 rounds independent QC (`VERDICT: PASS`, `P0: 0, P1: 0`) |
| `WU-09` | Frontend Symbol Table, Intra-Package Cycles & Cross-Package DAG Gate | DONE (QC PASS) | `TyperSymbolsAssertTest`: `38 passed, 0 failed`; `verify-selfhost.sh`: PASS (`beep: 48/48`, `typer tsc --strict: 0 errors`); `doc-style`: `hits: 0.`; zero `Vm`/`BbcWriter` reverse imports; 2 rounds independent QC (`VERDICT: PASS`, `P0: 0, P1: 0, P2: 0`) |
| `WU-10` | Core Bidirectional Type Inference, Generics & Turbofish (`::<>`) | DONE (QC PASS) | `TyperAssertTest`: `51 passed, 0 failed`; `verify-selfhost.sh`: `EXIT_CODE=0` (`beep: 48/48`, `typer tsc --strict: 0 errors across 35 files`); `doc-style`: `hits: 0.`; zero `Vm`/`BbcWriter`/`VmExec` reverse imports; 3 rounds independent QC (`P0=0, P1=0, P2=0`) |
| `WU-11` | Record Structural Typing, Row Operations & Visibility | DONE (QC PASS) | `TyperRecordsAssertTest`: `39 passed, 0 failed`; `verify-selfhost.sh`: `VERIFY SELFHOST OK` (`typer tsc --strict: 0 errors across 35 files`, `TyperTests: 326/326`, `beep tsc --strict: 0 errors across 22 files`, `beep: 48/48`); `doc-style`: `hits: 0.`; 3 rounds independent QC (`P0=0, P1=0, P2=0`) |
| `WU-12` | `impl` Coherence, Orphan Rule, `dyn` Object Safety & `@structuralDerive` | DONE (QC PASS) | `TyperTraitsAssertTest`: `36/36`; `verify-selfhost.sh`: `EXIT=0`; 2 rounds independent QC (`P0=0, P1=0, P2=0`) |
| `WU-13` | Error Model (`Result<T, E>`, `Option<T>`, `?`, `panic`) & `.checked*` Arithmetic | DONE (QC PASS) | `TyperEffectsAssertTest`: `88/88`; `verify-selfhost.sh`: `EXIT=0`; 2 rounds independent QC (`P0=0, P1=0, P2=0`) |
| `WU-14` | Numeric Policy (`v1 mixed` `Float32`/`Float`, `CORE-MATH`, No-FMA, Suffixes & Dart `fixnum.Int64`) | DONE (QC PASS) | `TyperNumericsAssertTest`: `46/46`; `verify-selfhost.sh`: `EXIT=0`; 3 rounds independent QC (`P0=0, P1=0, P2=0`) |
| `WU-15` | `inout` 5-Rule Exclusivity Checker | DONE (QC PASS) | `TyperInoutAssertTest: 77 passed, 0 failed`; `beep tsc --strict: 0 errors across 30 files`; 3 rounds independent QC (`P0=0, P1=0, P2=0`); `doc-style: hits: 0.` |
| `WU-16` | L3-in-L2 Ban, Static Closure-Cycle Ban, `containsCowContainer`, `nonEscapingMut` & `@host class` `Send + Sync` | DONE (QC PASS) | `TyperOwnershipAssertTest: 46 passed, 0 failed`; full `verify-selfhost.sh: EXIT=0`; 2 rounds independent QC (`P0=0, P1=0, P2=0`); `doc-style: hits: 0.` |
| `WU-17` | `vm0` Compile-Time Type Computation VM (`TypeVmEvaluator`) Isolation & Tests | DONE (QC PASS) | `TypeVmAssertTest: passed=51 failures=0`; full `verify-selfhost.sh: EXIT=0`; 2 rounds independent QC (`P0=0, P1=0, P2=0`); zero `Vm`/`BbcWriter`/`VmExec`/`BbcReader` imports; `doc-style: hits: 0.` |
| `WU-18` | Sync Lowering to Unified `bir.IrProgram` & Tests | IN PROGRESS | Active implementation in progress |

## Notes

- Historical `WU-01`–`WU-08` P2 cleanup closed with 2 rounds independent QC (`VERDICT: PASS`, `P0=0, P1=0, P2=0`): `BirTests: 322/322`, `BrbrTests: 81/81`, `BrbrTsTests: 285/285`, `TsBackendTests: 28/28`, `TsPrinterTests: 63/63`.
- `WU-01` keeps `std.HashMap<Int, Bool>` for `seenIds` in `packages/beep/src/beep/BbcReader.hx` and verifies overflow-safe bounds checks and bit-31 handling on `u32` fields (`secOffset`, `secLength`, `inoutMask`, `declOrder`, `fnIdx`).
- `WU-04` follow-up hardened `BirVerify.exprAlwaysTerminates` in `packages/bir/src/bir/BirVerify.hx` (covered by `BirTests`).
- `brbr-ts` lowering fix (`TsLowerControlAndDecl.hx`, `TsLowerExpr.hx`) flattens nested var-switch blocks and remaps enum or-pattern params.
- Pre-existing staged edits in `kotlin` and `rust` backend files are preserved without modification during commits.

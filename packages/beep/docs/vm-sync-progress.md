# Beep VM Sync Progress

This file tracks completed and pending work units from `packages/beep/docs/implementation-plan.md`.

## Work Unit Status

| ID | Title | Status | Verification Summary |
| --- | --- | --- | --- |
| `WU-01` | `BbcReader.hx` baseline `std.HashMap`, `readU32LE` bit-31 and bounds audit | DONE (QC PASS) | `BbcAssertTest`: `trywrites=48/48`, `wu01Pos=3/3`, `wu01Neg=14/14`, `failures=0`; `TyperTests`: `326/326`; `BrbrTests`: `64/64`; 5 native compilers exit `0` (`tsc --strict`, `kotlinc`, `swiftc -typecheck -swift-version 5`, `dart analyze`, `cargo check --offline`); independent QC verdict `PASS` (`0` P0, `0` P1) |
| `WU-02` | `bir.IrProgram` Beep extension metadata | DONE (QC PASS) | `BirTests`: `102/102`; `BrbrTests`: `64/64`; `verify-selfhost.sh`: PASS; `doc-style`: `hits: 0`; independent QC verdict `PASS` (`0` P0, `0` P1) |
| `WU-03` | Extend existing `IrDataTable` & `DATA (0x0005)` chunking metadata | DONE (QC PASS) | `BirTests`: `168/168`; `BrbrTests`: `64/64`; `verify-selfhost.sh`: `VERIFY SELFHOST OK`; `doc-style`: `hits: 0`; independent QC verdict `PASS` (`0` P0, `0` P1) |
| `WU-04` | `BirVerify.hx` rules for Beep lifecycle, acyclicity & `RB01`–`RB04` | DONE (QC PASS) | `BirTests`: `187/187`; `BrbrTests`: `64/64`; `verify-selfhost.sh`: `VERIFY SELFHOST OK` (`TyperTests`: `326/326`, `LexerTest`: `63/63`, `trywrites`: `48/48`); `doc-style`: `hits: 0`; Track A `WU-01`–`WU-04` `4/4` closed; independent QC verdict `PASS` (`0` P0, `0` P1) |
| `WU-05` | Extract pure `bir.analysis.LivenessMove` from `RustLivenessMove.hx` | IN PROGRESS | Pending implementation and independent QC |

## Notes

- `WU-01` keeps `std.HashMap<Int, Bool>` for `seenIds` in `packages/beep/src/beep/BbcReader.hx` and verifies overflow-safe bounds checks and bit-31 handling on `u32` fields (`secOffset`, `secLength`, `inoutMask`, `declOrder`, `fnIdx`).
- Pre-existing staged edits in `kotlin` and `rust` backend files are preserved without modification during `WU-01` commit.

#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
mkdir -p out/beep

TYPER_CLI="${TYPER_CLI:-out/typer/run_cli.ts}"
if [ ! -f "$TYPER_CLI" ] && [ -f packages/typer/run_cli.ts ] && [ -f out/typer/typer-cli.js ]; then
  mkdir -p out/typer
  cp packages/typer/run_cli.ts out/typer/run_cli.ts
  TYPER_CLI="out/typer/run_cli.ts"
fi

bun "$TYPER_CLI" \
  --cp samples \
  --cp packages/beep/src \
  --types "beep.Ast,beep.BbcReader,beep.BbcWriter,beep.VmArena,beep.VmDecimal,beep.VmDefer,beep.VmExec,beep.VmExecRecordArray,beep.VmExecEnumTupleMap,beep.VmExecCallFrame,beep.VmExecClosureLoop,beep.VmExecDyn,beep.VmExecErr,beep.VmLower,beep.VmMemory,beep.VmPlugin,beep.VmSandbox,beep.VmSlabHeap,haxe.crypto.Sha256,std.Console,std.HashMap,std.Result" \
  --emit-bir-jsonl out/beep/beep_vm.bir.jsonl

if [ ! -f out/beep/beep_vm.bir.jsonl ]; then
  echo "ERROR: out/beep/beep_vm.bir.jsonl not created" >&2
  exit 1
fi

echo "BIR_GENERATED=out/beep/beep_vm.bir.jsonl"

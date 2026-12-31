#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
mkdir -p out/beep

bun out/typer/run_cli.ts \
  --cp samples \
  --cp packages/beep/src \
  --types "beep.Ast,beep.BbcReader,beep.BbcWriter,beep.VmArena,beep.VmDecimal,beep.VmDefer,beep.VmExec,beep.VmExecRecordArray,beep.VmExecEnumTupleMap,beep.VmExecCallFrame,beep.VmExecClosureLoop,beep.VmExecDyn,beep.VmExecErr,beep.VmLower,beep.VmMemory,beep.VmPlugin,beep.VmSandbox,beep.VmSlabHeap,haxe.crypto.Sha256,std.Console,std.HashMap,std.Result" \
  --emit-bir-jsonl out/beep/beep_vm.bir.jsonl

if [ ! -f out/beep/beep_vm.bir.jsonl ]; then
  echo "ERROR: out/beep/beep_vm.bir.jsonl not created" >&2
  exit 1
fi

echo "BIR_GENERATED=out/beep/beep_vm.bir.jsonl"

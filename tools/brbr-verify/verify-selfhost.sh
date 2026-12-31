#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

if [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  exec nix develop --command bash "$0" "$@"
fi

TMPDIR="$(mktemp -d /tmp/brbr-verify-selfhost-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

TSC="$REPO_ROOT/node_modules/.bin/tsc"
if [ ! -x "$TSC" ]; then
  TSC="tsc"
fi

echo "=== [1/11] Building Stage-0 typer + BrbrCli ==="
mkdir -p "$TMPDIR/typer" "$TMPDIR/brbr"
haxe -cp packages/typer/src -cp packages/bir/src -cp samples -main typer.Main -js "$TMPDIR/typer/typer-cli.js"
cp packages/typer/run_cli.ts "$TMPDIR/typer/run_cli.ts"
haxe -cp packages/bir/src -cp packages/brbr/src -main brbr.BrbrCli -js "$TMPDIR/brbr/brbr.js"
echo "Stage-0 typer built: $TMPDIR/typer/typer-cli.js"
echo "Stage-0 BrbrCli built: $TMPDIR/brbr/brbr.js"

echo "=== [2/11] Haxe 4.3.7 mandatory --no-output typecheck (beep.Main, beep.BirToBbc, all *Test.hx) ==="
HAXE_NOOUT_FAIL=0
HAXE_NOOUT_PASS=0
mapfile -t BEEP_TEST_MODS < <(find packages/beep/src/beep -maxdepth 1 -name '*Test.hx' | sort | sed 's|packages/beep/src/||; s|/|.|g; s|\.hx$||')
for mod in beep.Main beep.BirToBbc "${BEEP_TEST_MODS[@]}"; do
  if [ "$mod" = "beep.BirToBbc" ]; then
    haxe_cmd=(haxe -cp packages/beep/src -cp packages/bir/src -cp samples "$mod" --no-output)
  else
    haxe_cmd=(haxe -cp packages/beep/src -cp packages/bir/src -cp samples -main "$mod" --no-output)
  fi
  if "${haxe_cmd[@]}"; then
    echo "PASS haxe --no-output $mod"
    HAXE_NOOUT_PASS=$((HAXE_NOOUT_PASS + 1))
  else
    echo "FAIL haxe --no-output $mod" >&2
    HAXE_NOOUT_FAIL=$((HAXE_NOOUT_FAIL + 1))
  fi
done
echo "Haxe --no-output summary: pass=$HAXE_NOOUT_PASS fail=$HAXE_NOOUT_FAIL"
if [ "$HAXE_NOOUT_FAIL" -ne 0 ]; then
  exit 1
fi

echo "=== [3/11] Verifying typer (bir + typer -> TS -> tsc --strict -> TyperTests) ==="
bun "$TMPDIR/typer/run_cli.ts" \
  --cp packages/bir/src \
  --cp packages/typer/src \
  --packages bir,typer \
  -D boring_selfhost \
  --emit-bir-jsonl "$TMPDIR/typer.bir.jsonl" \
  --stats

node "$TMPDIR/brbr/brbr.js" \
  --bir "$TMPDIR/typer.bir.jsonl" \
  --target ts \
  --out-dir "$TMPDIR/typer-ts" \
  -D runtime-import=./runtime \
  -D runtime-emit=.

mapfile -t TYPER_TS_FILES < <(find "$TMPDIR/typer-ts" -name '*.ts' | sort)
"$TSC" \
  --noEmit \
  --strict \
  --target ES2022 \
  --module NodeNext \
  --moduleResolution NodeNext \
  --allowImportingTsExtensions \
  "${TYPER_TS_FILES[@]}"
echo "typer tsc --strict: OK (0 errors across ${#TYPER_TS_FILES[@]} files)"

cat > "$TMPDIR/run_typer_tests.ts" << 'EOF'
import { TyperTests } from "./typer-ts/typer/TyperTests.ts";
TyperTests.main();
EOF
TYPER_OUT="$(bun "$TMPDIR/run_typer_tests.ts")"
echo "$TYPER_OUT"
echo "$TYPER_OUT" | grep -q "[1-9][0-9]* passed, 0 failed"

echo "=== [4/11] Verifying beep (beep -> TS -> tsc --strict -> AssertTests + trywrites) ==="
bun "$TMPDIR/typer/run_cli.ts" \
  --cp packages/bir/src \
  --cp packages/beep/src \
  --include-dir samples \
  --packages bir,beep \
  --emit-bir-jsonl "$TMPDIR/beep.bir.jsonl" \
  --stats

node "$TMPDIR/brbr/brbr.js" \
  --bir "$TMPDIR/beep.bir.jsonl" \
  --target ts \
  --out-dir "$TMPDIR/beep-ts" \
  -D runtime-import=./runtime \
  -D runtime-emit=.

mapfile -t BEEP_TS_FILES < <(find "$TMPDIR/beep-ts" -name '*.ts' | sort)
"$TSC" \
  --noEmit \
  --strict \
  --target ES2022 \
  --module NodeNext \
  --moduleResolution NodeNext \
  --allowImportingTsExtensions \
  "${BEEP_TS_FILES[@]}"
echo "beep tsc --strict: OK (0 errors across ${#BEEP_TS_FILES[@]} files)"

run_beep_test() {
  local name="$1"
  local entry="$2"
  local mod_path="$3"
  shift 3
  local runner="$TMPDIR/run_beep_${name}.ts"
  cat > "$runner" << EOF
import { ${entry} } from "${mod_path}";
${entry}.main();
EOF
  echo "--- beep ${name} ---"
  bun "$runner" "$@"
}

run_beep_test "LexerTest" "LexerTest" "./beep-ts/beep/LexerTest.ts" "packages/beep/trywrites"
run_beep_test "ParserTest" "ParserTest" "./beep-ts/beep/ParserTest.ts" "packages/beep/trywrites"
run_beep_test "ParserAssertTest" "ParserAssertTest" "./beep-ts/beep/ParserAssertTest.ts"
run_beep_test "BbcAssertTest" "BbcAssertTest" "./beep-ts/beep/BbcAssertTest.ts"
run_beep_test "VmMemoryTest" "VmMemoryTest" "./beep-ts/beep/VmMemoryTest.ts"
run_beep_test "VmSlabHeapTest" "VmSlabHeapTest" "./beep-ts/beep/VmSlabHeapTest.ts"
run_beep_test "VmArenaTest" "VmArenaTest" "./beep-ts/beep/VmArenaTest.ts"
run_beep_test "VmSandboxTest" "VmSandboxTest" "./beep-ts/beep/VmSandboxTest.ts"
run_beep_test "VmExecTest" "VmExecTest" "./beep-ts/beep/VmExecTest.ts"
run_beep_test "VmExecAggTest" "VmExecAggTest" "./beep-ts/beep/VmExecAggTest.ts"
run_beep_test "VmExecAgg2Test" "VmExecAgg2Test" "./beep-ts/beep/VmExecAgg2Test.ts"
run_beep_test "VmExecCtrlTest" "VmExecCtrlTest" "./beep-ts/beep/VmExecCtrlTest.ts"
run_beep_test "VmExecCtrl2Test" "VmExecCtrl2Test" "./beep-ts/beep/VmExecCtrl2Test.ts"
run_beep_test "VmExecErrTest" "VmExecErrTest" "./beep-ts/beep/VmExecErrTest.ts"
run_beep_test "VmExecDynTest" "VmExecDynTest" "./beep-ts/beep/VmExecDynTest.ts"
run_beep_test "VmExecDeferTest" "VmExecDeferTest" "./beep-ts/beep/VmExecDeferTest.ts"
run_beep_test "VmPluginSandboxTest" "VmPluginSandboxTest" "./beep-ts/beep/VmPluginSandboxTest.ts"
run_beep_test "TypeVmAssertTest" "TypeVmAssertTest" "./beep-ts/beep/TypeVmAssertTest.ts"
run_beep_test "TypeVmBridgeTest" "TypeVmBridgeTest" "./beep-ts/beep/TypeVmBridgeTest.ts"
run_beep_test "TyperSymbolsAssertTest" "TyperSymbolsAssertTest" "./beep-ts/beep/TyperSymbolsAssertTest.ts"
run_beep_test "TyperAssertTest" "TyperAssertTest" "./beep-ts/beep/TyperAssertTest.ts"
run_beep_test "TyperRecordsAssertTest" "TyperRecordsAssertTest" "./beep-ts/beep/TyperRecordsAssertTest.ts"
run_beep_test "TyperTraitsAssertTest" "TyperTraitsAssertTest" "./beep-ts/beep/TyperTraitsAssertTest.ts"
run_beep_test "TyperEffectsAssertTest" "TyperEffectsAssertTest" "./beep-ts/beep/TyperEffectsAssertTest.ts"
run_beep_test "TyperNumericsAssertTest" "TyperNumericsAssertTest" "./beep-ts/beep/TyperNumericsAssertTest.ts"
run_beep_test "TyperInoutAssertTest" "TyperInoutAssertTest" "./beep-ts/beep/TyperInoutAssertTest.ts"
run_beep_test "TyperOwnershipAssertTest" "TyperOwnershipAssertTest" "./beep-ts/beep/TyperOwnershipAssertTest.ts"
run_beep_test "TyperLowerSyncAssertTest" "TyperLowerSyncAssertTest" "./beep-ts/beep/TyperLowerSyncAssertTest.ts"
bun "$TMPDIR/typer/run_cli.ts" \
  --cp samples \
  --packages haxe.crypto \
  --emit-bir-jsonl "$TMPDIR/crypto.bir.jsonl" \
  --stats
run_beep_test "BirToBbcAssertTest" "BirToBbcAssertTest" "./beep-ts/beep/BirToBbcAssertTest.ts" --crypto-bir "$TMPDIR/crypto.bir.jsonl"
run_beep_test "SyncTrywriteBatch1Test" "SyncTrywriteBatch1Test" "./beep-ts/beep/SyncTrywriteBatch1Test.ts"
run_beep_test "MainParseOnly" "Main" "./beep-ts/beep/Main.ts" "--parse-only" "packages/beep/trywrites"
echo "--- beep Main negative (missing dir) ---"
if bun "$TMPDIR/run_beep_MainParseOnly.ts" "$TMPDIR/does-not-exist" >/dev/null 2>&1; then
  echo "FAIL Main negative test: expected non-zero exit"
  exit 1
fi
echo "PASS Main negative test: exited non-zero on missing dir"

echo "=== [5/11] Verifying Beep -> TS lowering gate ==="
bash "$REPO_ROOT/tools/brbr-verify/verify-beep-ts.sh"

echo "=== [6/11] Verifying Beep -> Kotlin/JVM lowering gate ==="
bash "$REPO_ROOT/tools/brbr-verify/verify-beep-kotlin.sh"

echo "=== [7/11] Verifying Beep -> Rust lowering gate ==="
bash "$REPO_ROOT/tools/brbr-verify/verify-beep-rust.sh"

echo "=== [8/11] Verifying Beep -> Swift lowering gate ==="
bash "$REPO_ROOT/tools/brbr-verify/verify-beep-swift.sh"

echo "=== [9/11] Verifying Beep -> Dart lowering gate ==="
bash "$REPO_ROOT/tools/brbr-verify/verify-beep-dart.sh"

echo "=== [10/11] Running 5-target official driver.js gen/test (packages/beep/boring.json) ==="
if [ ! -f "$REPO_ROOT/out/driver/driver.js" ]; then
  mkdir -p "$REPO_ROOT/out/driver"
  haxe packages/driver/driver.hxml
fi
START_TS=$(date +%s)
TARGETS=(ts kotlin rust swift dart)
for target in "${TARGETS[@]}"; do
  echo "--- driver.js gen + test: $target ---"
  bun "$REPO_ROOT/out/driver/driver.js" gen "$target" --project "$REPO_ROOT/packages/beep/boring.json"
  bun "$REPO_ROOT/out/driver/driver.js" test "$target" --project "$REPO_ROOT/packages/beep/boring.json"
done

echo "=== [11/11] Mechanical fresh-mtime assertion on out/beep/test-results/*.jsonl ==="
python3 - "$REPO_ROOT/out/beep/test-results" "$START_TS" "${TARGETS[@]}" << 'PY'
import json
import os
import sys

results_dir = sys.argv[1]
start_ts = int(sys.argv[2])
targets = sys.argv[3:]
failed_any = False

for target in targets:
    path = os.path.join(results_dir, f"{target}.jsonl")
    if not os.path.isfile(path):
        print(f"FAIL {target}: missing {path}", file=sys.stderr)
        failed_any = True
        continue
    mtime = int(os.path.getmtime(path))
    passed = failed = skipped = total = 0
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            total += 1
            rec = json.loads(line)
            verdict = rec.get("verdict")
            if verdict == "pass":
                passed += 1
            elif verdict in ("skip", "skipped"):
                skipped += 1
            else:
                failed += 1
    ok = (mtime >= start_ts) and (passed > 0) and (failed == 0) and (skipped == 0)
    status = "PASS" if ok else "FAIL"
    print(f"{status} {target}: total={total} passed={passed} failed={failed} skipped={skipped} mtime={mtime} delta=+{mtime - start_ts}s")
    if not ok:
        failed_any = True

if failed_any:
    sys.exit(1)
PY

echo "=== VERIFY SELFHOST OK ==="

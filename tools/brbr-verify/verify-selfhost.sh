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

mapfile -t BORING_BEEP_TESTS < <(python3 - "$REPO_ROOT/packages/beep/boring.json" << 'PY'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
ss = cfg["sourceSets"]
seen = []
def collect(name):
    s = ss[name]
    if "extends" in s:
        collect(s["extends"])
    for t in s.get("types", []):
        if t not in seen:
            seen.append(t)
collect("beep-tests")
for t in sorted(x for x in seen if x.endswith("Test")):
    print(t)
PY
)
if [ "${#BORING_BEEP_TESTS[@]}" -eq 0 ]; then
  echo "FAIL: no *Test classes found in packages/beep/boring.json" >&2
  exit 1
fi
echo "Running ${#BORING_BEEP_TESTS[@]} beep test classes from packages/beep/boring.json"
CRYPTO_BIR_EMITTED=0
for fqcn in "${BORING_BEEP_TESTS[@]}"; do
  name="${fqcn##*.}"
  mod_path="./beep-ts/${fqcn//.//}.ts"
  case "$fqcn" in
    beep.LexerTest|beep.ParserTest)
      run_beep_test "$name" "$name" "$mod_path" "packages/beep/trywrites"
      ;;
    beep.BirToBbcAssertTest)
      if [ "$CRYPTO_BIR_EMITTED" -eq 0 ]; then
        bun "$TMPDIR/typer/run_cli.ts" \
          --cp samples \
          --packages haxe.crypto \
          --emit-bir-jsonl "$TMPDIR/crypto.bir.jsonl" \
          --stats
        CRYPTO_BIR_EMITTED=1
      fi
      run_beep_test "$name" "$name" "$mod_path" --crypto-bir "$TMPDIR/crypto.bir.jsonl"
      ;;
    *)
      run_beep_test "$name" "$name" "$mod_path"
      ;;
  esac
done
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
mkdir -p "$REPO_ROOT/out/beep"
if [ -s "$TMPDIR/crypto.bir.jsonl" ]; then
  cp "$TMPDIR/crypto.bir.jsonl" "$REPO_ROOT/out/beep/crypto.bir.jsonl"
else
  bun "$TMPDIR/typer/run_cli.ts" \
    --cp samples \
    --packages haxe.crypto \
    --emit-bir-jsonl "$REPO_ROOT/out/beep/crypto.bir.jsonl" \
    --stats
fi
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

echo "=== [11/11] Mechanical fresh-mtime & 5-target ID-set assertion on out/beep/test-results/*.jsonl ==="
python3 - "$REPO_ROOT/out/beep/test-results" "$START_TS" "$REPO_ROOT/packages/beep/boring.json" "${TARGETS[@]}" << 'PY'
import json
import os
import sys

results_dir = sys.argv[1]
start_ts = int(sys.argv[2])
boring_json = sys.argv[3]
targets = sys.argv[4:]
failed_any = False

with open(boring_json, encoding="utf-8") as fh:
    cfg = json.load(fh)
ss = cfg["sourceSets"]
seen = []
def collect(name):
    s = ss[name]
    if "extends" in s:
        collect(s["extends"])
    for t in s.get("types", []):
        if t not in seen:
            seen.append(t)
collect("beep-tests")
expected_classes = sorted(t for t in seen if t.endswith("Test"))
if not expected_classes:
    print(f"FAIL: no *Test classes found in {boring_json}", file=sys.stderr)
    sys.exit(1)

id_sets = {}
for target in targets:
    path = os.path.join(results_dir, f"{target}.jsonl")
    if not os.path.isfile(path):
        print(f"FAIL {target}: missing {path}", file=sys.stderr)
        failed_any = True
        continue
    mtime = int(os.path.getmtime(path))
    passed = failed = skipped = total = 0
    ids = []
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            total += 1
            rec = json.loads(line)
            tid = rec.get("id")
            if isinstance(tid, str) and tid:
                ids.append(tid)
            verdict = rec.get("verdict")
            if verdict == "pass":
                passed += 1
            elif verdict in ("skip", "skipped"):
                skipped += 1
            else:
                failed += 1
    unique_ids = sorted(set(ids))
    no_dups = (len(ids) == len(unique_ids)) and (len(ids) == total)
    classes = sorted({tid.rsplit(".", 1)[0] for tid in unique_ids})
    classes_ok = (classes == expected_classes)
    id_sets[target] = unique_ids
    ok = (mtime >= start_ts) and (passed > 0) and (failed == 0) and (skipped == 0) and no_dups and classes_ok
    status = "PASS" if ok else "FAIL"
    print(
        f"{status} {target}: total={total} passed={passed} failed={failed} skipped={skipped} "
        f"classes={len(classes)}/{len(expected_classes)} no_dups={no_dups} mtime={mtime} delta=+{mtime - start_ts}s"
    )
    if not classes_ok:
        missing = sorted(set(expected_classes) - set(classes))
        extra = sorted(set(classes) - set(expected_classes))
        if missing:
            print(f"  missing classes ({len(missing)}): {', '.join(missing)}", file=sys.stderr)
        if extra:
            print(f"  extra classes ({len(extra)}): {', '.join(extra)}", file=sys.stderr)
    if not ok:
        failed_any = True

if len(id_sets) == len(targets):
    ref_target = targets[0]
    ref_ids = id_sets[ref_target]
    for target in targets[1:]:
        if id_sets[target] != ref_ids:
            only_ref = sorted(set(ref_ids) - set(id_sets[target]))
            only_t = sorted(set(id_sets[target]) - set(ref_ids))
            print(
                f"FAIL parity id-set {target} != {ref_target}: only_{ref_target}={only_ref} only_{target}={only_t}",
                file=sys.stderr,
            )
            failed_any = True
    if not failed_any:
        print(f"PASS parity id-set: all {len(targets)} targets identical ({len(ref_ids)} test IDs == {len(expected_classes)} boring.json *Test classes)")

if failed_any:
    sys.exit(1)
PY

echo "=== VERIFY SELFHOST OK ==="

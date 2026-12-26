#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

if [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  exec nix develop --offline --command bash "$0" "$@"
fi

TMPDIR="$(mktemp -d /tmp/verify-beep-bir-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

TSC="$REPO_ROOT/node_modules/.bin/tsc"
if [ ! -x "$TSC" ]; then
  TSC="tsc"
fi

echo "=== [1/4] BeepBirTests (--interp) ==="
INTERP_OUT="$(
  haxe \
    -cp packages/bir/src \
    -cp packages/brbr/src \
    -cp packages/beep/src \
    -cp packages/beep/bir-src \
    -cp samples \
    -cp samples/haxe \
    -main beep.BeepBirTests \
    --interp
)"
echo "$INTERP_OUT"
echo "$INTERP_OUT" | grep -q "71 passed, 0 failed"

echo "=== [2/4] BeepBirTests (-js + node) ==="
haxe \
  -cp packages/bir/src \
  -cp packages/brbr/src \
  -cp packages/beep/src \
  -cp packages/beep/bir-src \
  -cp samples \
  -cp samples/haxe \
  -main beep.BeepBirTests \
  -js "$TMPDIR/beep-bir-tests.js" \
  -D analyzer-optimize
JS_OUT="$(node "$TMPDIR/beep-bir-tests.js")"
echo "$JS_OUT"
echo "$JS_OUT" | grep -q "71 passed, 0 failed"

echo "=== [3/4] typer --stats (packages/beep/bir-src) ==="
TYPER_OUT="$(
  bun out/typer/run_cli.ts \
    --cp packages/bir/src \
    --cp packages/brbr/src \
    --cp packages/beep/src \
    --cp packages/beep/bir-src \
    --cp samples \
    --cp samples/haxe \
    --packages beep,bir \
    --stats 2>&1
)"
echo "$TYPER_OUT"
echo "$TYPER_OUT" | grep -q "errors=0 warnings=0"

echo "=== [4/4] End-to-end Beep -> BIR -> 5 targets (ts, dart, kotlin, swift, rust) ==="
EXPECTED_RESULT="90"

haxe \
  -cp packages/bir/src \
  -cp packages/brbr/src \
  -cp packages/beep/src \
  -cp packages/beep/bir-src \
  -cp samples \
  -cp samples/haxe \
  -main beep.BeepBirDemo \
  -js "$TMPDIR/beep-bir-demo.js" \
  -D analyzer-optimize

haxe \
  -cp packages/bir/src \
  -cp packages/brbr/src \
  -main brbr.BrbrCli \
  -js "$TMPDIR/brbr.js"

DEMO_OUT="$(node "$TMPDIR/beep-bir-demo.js" --out "$TMPDIR/demo.bir.jsonl")"
echo "$DEMO_OUT"
echo "$DEMO_OUT" | grep -q "BirVerify ok"
if [ ! -s "$TMPDIR/demo.bir.jsonl" ]; then
  echo "error: demo.bir.jsonl is missing or empty" >&2
  exit 1
fi

for target in ts dart kotlin swift rust; do
  target_out="$TMPDIR/out-$target"
  extra=()
  if [ "$target" = "kotlin" ]; then
    extra=(-D runtime-import=boring.runtime)
  elif [ "$target" = "ts" ] || [ "$target" = "dart" ]; then
    extra=(-D runtime-import=./runtime -D runtime-emit=.)
  fi
  target_log="$(
    node "$TMPDIR/brbr.js" \
      --bir "$TMPDIR/demo.bir.jsonl" \
      --target "$target" \
      --out-dir "$target_out" \
      --source-root src \
      "${extra[@]}"
  )"
  echo "$target_log"
  echo "$target_log" | grep -q "warnings=0"
  file_count="$(find "$target_out" -type f -size +0c | wc -l | tr -d ' ')"
  if [ "$file_count" -eq 0 ]; then
    echo "error: target $target produced no non-empty output files" >&2
    exit 1
  fi
  total_bytes="$(find "$target_out" -type f -printf '%s\n' | awk '{s+=$1} END {print s+0}')"
  echo "  target=$target non_empty_files=$file_count total_bytes=$total_bytes"
done

mapfile -t DEMO_TS_FILES < <(find "$TMPDIR/out-ts" -name '*.ts' | sort)
"$TSC" \
  --noEmit \
  --strict \
  --target ES2022 \
  --module NodeNext \
  --moduleResolution NodeNext \
  --allowImportingTsExtensions \
  "${DEMO_TS_FILES[@]}"
echo "ts tsc --strict: OK (0 errors across ${#DEMO_TS_FILES[@]} files)"

cat > "$TMPDIR/run_demo.ts" << EOF
import { BeepDemo } from "$TMPDIR/out-ts/BeepDemo.ts";
console.log(BeepDemo.runProgram());
EOF
TS_RESULT="$(bun "$TMPDIR/run_demo.ts")"
echo "ts bun output: $TS_RESULT"
if [ "$TS_RESULT" != "$EXPECTED_RESULT" ]; then
  echo "error: ts result mismatch (expected $EXPECTED_RESULT, got $TS_RESULT)" >&2
  exit 1
fi

if command -v dart >/dev/null 2>&1; then
  cat > "$TMPDIR/run_demo.dart" << EOF
import "$TMPDIR/out-dart/lib/beep_demo.dart";
void main() {
  print(runProgram());
}
EOF
  DART_RESULT="$(dart run "$TMPDIR/run_demo.dart")"
  echo "dart run output: $DART_RESULT"
  if [ "$DART_RESULT" != "$EXPECTED_RESULT" ]; then
    echo "error: dart result mismatch (expected $EXPECTED_RESULT, got $DART_RESULT)" >&2
    exit 1
  fi
else
  echo "dart: skipped (not installed in environment)"
fi

echo "=== BEEP BIR VERIFICATION GATE PASSED ==="

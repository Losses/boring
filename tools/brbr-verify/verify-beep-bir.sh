#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

if [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  exec nix develop --offline --command bash "$0" "$@"
fi

TMPDIR="$(mktemp -d /tmp/verify-beep-bir-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "=== [1/3] BeepBirTests (--interp) ==="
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

echo "=== [2/3] BeepBirTests (-js + node) ==="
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

echo "=== [3/3] typer --stats (packages/beep/bir-src) ==="
TYPER_OUT="$(
  bun out/typer/run_cli.ts \
    --cp packages/bir/src \
    --cp packages/brbr/src \
    --cp packages/beep/src \
    --cp packages/beep/bir-src \
    --cp samples \
    --cp samples/haxe \
    --packages beep \
    --stats 2>&1
)"
echo "$TYPER_OUT"
echo "$TYPER_OUT" | grep -q "errors=0 warnings=0"

echo "=== BEEP BIR VERIFICATION GATE PASSED ==="

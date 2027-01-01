#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

if [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  if [ -z "$(command -v haxe || true)" ] || [ -z "$(command -v bun || true)" ]; then
    exec nix develop --offline --command bash "$0" "$@"
  fi
fi

TMPDIR="$(mktemp -d /tmp/verify-real-bir-bbc-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

TIQIAN_ROOT="${TIQIAN_ROOT:-$REPO_ROOT/../tiqian}"
TIQIAN_SRC="$TIQIAN_ROOT/engine-haxe/src"

echo "=== [1/5] Resolve typer + brbr toolchains ==="
if [ -f "$REPO_ROOT/out/typer/run_cli.ts" ]; then
  TYPER_CLI="$REPO_ROOT/out/typer/run_cli.ts"
else
  mkdir -p "$TMPDIR/typer"
  haxe -cp packages/typer/src -cp packages/bir/src -cp samples -main typer.Main -js "$TMPDIR/typer/typer-cli.js"
  cp packages/typer/run_cli.ts "$TMPDIR/typer/run_cli.ts"
  TYPER_CLI="$TMPDIR/typer/run_cli.ts"
fi

if [ -f "$REPO_ROOT/out/brbr/brbr.js" ]; then
  BRBR_CLI="$REPO_ROOT/out/brbr/brbr.js"
else
  mkdir -p "$TMPDIR/brbr"
  haxe -cp packages/bir/src -cp packages/brbr/src -main brbr.BrbrCli -js "$TMPDIR/brbr/brbr.js"
  BRBR_CLI="$TMPDIR/brbr/brbr.js"
fi

echo "=== [2/5] Build beep.RealBirBbcGate via typer -> brbr (ts) ==="
mkdir -p "$TMPDIR/gate-ts"
bun "$TYPER_CLI" \
  --cp packages/bir/src \
  --cp packages/beep/src \
  --include-dir samples \
  --packages bir,beep \
  --types "beep.RealBirBbcGate" \
  -D boring_selfhost \
  --emit-bir-jsonl "$TMPDIR/gate.bir.jsonl" \
  --stats | tail -n 5

bun "$BRBR_CLI" \
  --bir "$TMPDIR/gate.bir.jsonl" \
  --target ts \
  --out-dir "$TMPDIR/gate-ts" \
  -D runtime-import=./runtime \
  -D runtime-emit=. | tail -n 5

cat > "$TMPDIR/run_gate.ts" << 'EOF'
import { RealBirBbcGate } from "./gate-ts/beep/RealBirBbcGate.ts";
RealBirBbcGate.main();
EOF

NATIVE_SHA256_ABC="$(node -e "console.log(require('node:crypto').createHash('sha256').update('abc').digest('hex'))")"
echo "NATIVE_SHA256_ABC=$NATIVE_SHA256_ABC"

assert_gate_metrics() {
  local name="$1"
  local output="$2"
  local require_sha="$3"
  local line
  line="$(printf '%s\n' "$output" | grep "^GATE_METRICS name=${name} " | head -n 1 || true)"
  if [ -z "$line" ]; then
    echo "ERROR: missing GATE_METRICS line for $name" >&2
    printf '%s\n' "$output" >&2
    exit 1
  fi
  echo "$line"
  python3 - "$name" "$line" "$require_sha" "$NATIVE_SHA256_ABC" << 'PY'
import sys
name, line, require_sha, expected_sha = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4]
kv = {}
for tok in line.split()[1:]:
    if "=" in tok:
        k, v = tok.split("=", 1)
        kv[k] = v

modules = int(kv.get("modules", "0"))
functions = int(kv.get("functions", "0"))
instructions = int(kv.get("instructions", "0"))
drop_local = int(kv.get("drop_local", "0"))
move_local = int(kv.get("move_local", "0"))
live_objects = int(kv.get("liveObjects", "-1"))
vm_hash = kv.get("vm_hash", "")

errs = []
if modules <= 0:
    errs.append(f"modules={modules} <= 0")
if functions <= 0:
    errs.append(f"functions={functions} <= 0")
if instructions <= 0:
    errs.append(f"instructions={instructions} <= 0")
if (drop_local + move_local) <= 0:
    errs.append(f"drop_local+move_local={drop_local + move_local} <= 0")
if live_objects != 0:
    errs.append(f"liveObjects={live_objects} != 0")
if require_sha and vm_hash != expected_sha:
    errs.append(f"vm_hash={vm_hash} != native={expected_sha}")

if errs:
    print(f"ASSERT_FAIL [{name}]: " + "; ".join(errs), file=sys.stderr)
    sys.exit(1)
print(f"ASSERT_OK [{name}]: modules={modules} functions={functions} instructions={instructions} drop_local={drop_local} move_local={move_local} liveObjects={live_objects}")
PY
}

echo "=== [3/5] Sample 1: boring_core (haxe.crypto.Sha256, bir.BirVerify) ==="
bun "$TYPER_CLI" \
  --cp samples \
  --cp packages/bir/src \
  --types "haxe.crypto.Sha256,bir.BirVerify" \
  --emit-bir-jsonl "$TMPDIR/boring_core.bir.jsonl"
BORING_OUT="$(bun "$TMPDIR/run_gate.ts" --bir "$TMPDIR/boring_core.bir.jsonl" --name boring_core --run-sha256 --expect-hex "$NATIVE_SHA256_ABC")"
assert_gate_metrics "boring_core" "$BORING_OUT" "1"

echo "=== [4/5] Sample 2: beep_vm (full BeepVM BIR) ==="
BEEP_BIR="$REPO_ROOT/out/beep/beep_vm.bir.jsonl"
NEED_BEEP_REBUILD=0
if [ ! -s "$BEEP_BIR" ] || [ "$TYPER_CLI" -nt "$BEEP_BIR" ]; then
  NEED_BEEP_REBUILD=1
elif [ -n "$(find "$REPO_ROOT/packages/beep/src" -name '*.hx' -newer "$BEEP_BIR" -print -quit 2>/dev/null || true)" ]; then
  NEED_BEEP_REBUILD=1
fi
if [ "$NEED_BEEP_REBUILD" -eq 1 ]; then
  TYPER_CLI="$TYPER_CLI" bash "$REPO_ROOT/tools/brbr-verify/build-beep-vm-bir.sh"
fi
BEEP_OUT="$(bun "$TMPDIR/run_gate.ts" --bir "$BEEP_BIR" --name beep_vm --run-sha256 --expect-hex "$NATIVE_SHA256_ABC")"
assert_gate_metrics "beep_vm" "$BEEP_OUT" "1"

echo "=== [5/5] Sample 3: tiqian_core (org.tiqian.clreq.BopomofoParser) ==="
if [ ! -d "$TIQIAN_SRC" ]; then
  echo "ERROR: tiqian source directory not found: $TIQIAN_SRC (set TIQIAN_ROOT)" >&2
  exit 1
fi
bun "$TYPER_CLI" \
  --cp "$TIQIAN_SRC" \
  --cp samples \
  --types "org.tiqian.clreq.BopomofoParser" \
  --emit-bir-jsonl "$TMPDIR/tiqian_core.bir.jsonl"
TIQIAN_OUT="$(bun "$TMPDIR/run_gate.ts" --bir "$TMPDIR/tiqian_core.bir.jsonl" --name tiqian_core)"
assert_gate_metrics "tiqian_core" "$TIQIAN_OUT" "0"

echo "REAL_BIR_BBC_GATE: PASS (3/3) native_sha256_abc=$NATIVE_SHA256_ABC"

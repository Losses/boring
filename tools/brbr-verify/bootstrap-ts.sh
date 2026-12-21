#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

WORK_DIR="$(mktemp -d /tmp/w2-bootstrap-XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "=== [1/4] Lowering packages/bir/src + packages/brbr/src via typer ==="
bun out/typer/run_cli.ts \
  --cp packages/bir/src \
  --cp packages/brbr/src \
  -D boring_selfhost \
  --emit-bir-jsonl "$WORK_DIR/compiler.bir.jsonl" \
  --stats

echo "=== [2/4] Building Stage-0 BrbrCli & emitting Stage-1 TypeScript ==="
haxe -cp packages/bir/src -cp packages/brbr/src -main brbr.BrbrCli -js "$WORK_DIR/stage0.js"
node "$WORK_DIR/stage0.js" \
  --bir "$WORK_DIR/compiler.bir.jsonl" \
  --target ts \
  --out-dir "$WORK_DIR/stage1" \
  -D runtime-import=./runtime \
  -D runtime-emit=.

STAGE1_COUNT="$(find "$WORK_DIR/stage1" -name '*.ts' | wc -l)"
echo "Stage-1 emitted .ts files: $STAGE1_COUNT"

echo "=== [3/4] Running tsc --noEmit --strict on Stage-1 ==="
mapfile -t TS_FILES < <(find "$WORK_DIR/stage1" -name '*.ts' | sort)
./node_modules/.bin/tsc \
  --noEmit \
  --strict \
  --target ES2022 \
  --module NodeNext \
  --moduleResolution NodeNext \
  --allowImportingTsExtensions \
  "${TS_FILES[@]}"
echo "tsc --strict: OK (0 errors across ${#TS_FILES[@]} files)"

echo "=== [4/4] Running Stage-1 -> Stage-2 & verifying idempotency (diff -ru == 0) ==="
cat > "$WORK_DIR/run_stage1.ts" << 'EOF'
import { BrbrCli } from "./stage1/brbr/BrbrCli.ts";
BrbrCli.main();
EOF
bun "$WORK_DIR/run_stage1.ts" \
  --bir "$WORK_DIR/compiler.bir.jsonl" \
  --target ts \
  --out-dir "$WORK_DIR/stage2" \
  -D runtime-import=./runtime \
  -D runtime-emit=.

diff -ru "$WORK_DIR/stage1" "$WORK_DIR/stage2"
echo "=== BOOTSTRAP IDEMPOTENCY OK (Stage-1 == Stage-2, 0 bytes diff, ${STAGE1_COUNT} files) ==="

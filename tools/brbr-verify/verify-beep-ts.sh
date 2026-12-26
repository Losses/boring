#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

OVERLAY_TS=0
for arg in "$@"; do
  if [ "$arg" = "--overlay-ts" ]; then
    OVERLAY_TS=1
  fi
done

if [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  exec nix develop --offline --command bash "$0" "$@"
fi

TMPDIR="$(mktemp -d /tmp/verify-beep-ts-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

TSC="$REPO_ROOT/node_modules/.bin/tsc"
if [ ! -x "$TSC" ]; then
  TSC="tsc"
fi

BRBR_CP="$REPO_ROOT/packages/brbr/src"
if [ "$OVERLAY_TS" -eq 1 ]; then
  mkdir -p "$TMPDIR/overlay"
  git -C "$REPO_ROOT" archive HEAD packages/brbr/src | tar -x -C "$TMPDIR/overlay"
  rm -rf "$TMPDIR/overlay/packages/brbr/src/brbr/targets/ts"
  cp -r "$REPO_ROOT/packages/brbr/src/brbr/targets/ts" "$TMPDIR/overlay/packages/brbr/src/brbr/targets/ts"
  BRBR_CP="$TMPDIR/overlay/packages/brbr/src"
  echo "Using clean HEAD brbr overlay with working-tree targets/ts"
fi

echo "=== [1/4] TsBeepLowerTests (compile + emit TS) ==="
haxe \
  -cp "$REPO_ROOT/packages/bir/src" \
  -cp "$BRBR_CP" \
  -main brbr.targets.ts.TsBeepLowerTests \
  -js "$TMPDIR/ts_beep_lower_tests.js" \
  -D analyzer-optimize
TEST_OUT="$(node "$TMPDIR/ts_beep_lower_tests.js" --emit-dir "$TMPDIR/emit")"
echo "$TEST_OUT"
echo "$TEST_OUT" | grep -q "[1-9][0-9]* passed, 0 failed"

echo "=== [2/4] tsc --strict (positive + ReadOnlyInt32View TS2542 negative) ==="
mapfile -t TS_FILES < <(find "$TMPDIR/emit" -name '*.ts' | sort)
"$TSC" \
  --noEmit \
  --strict \
  --target ES2022 \
  --module NodeNext \
  --moduleResolution NodeNext \
  --allowImportingTsExtensions \
  "${TS_FILES[@]}"
echo "positive tsc --strict: OK (0 errors across ${#TS_FILES[@]} files)"

cat > "$TMPDIR/emit/neg_readonly.ts" << 'EOF'
export function mutateReadOnly(view: readonly number[]): void {
  view[0] = 99;
}
EOF
set +e
NEG_OUT="$("$TSC" --noEmit --strict --target ES2022 --module NodeNext --moduleResolution NodeNext "$TMPDIR/emit/neg_readonly.ts" 2>&1)"
NEG_EXIT=$?
set -e
if [ "$NEG_EXIT" -eq 0 ] || ! echo "$NEG_OUT" | grep -q "TS2542"; then
  echo "error: expected TS2542 for ReadOnlyInt32View mutation, got exit=$NEG_EXIT" >&2
  echo "$NEG_OUT" >&2
  exit 1
fi
echo "negative TS2542 check: OK"
rm -f "$TMPDIR/emit/neg_readonly.ts"

echo "=== [3/4] Node.js runtime execution & static scan ==="
cat > "$TMPDIR/run_core.mts" << 'EOF'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { Core, Shape } from "./emit/beep/Core.ts";

const src = readFileSync("./emit/beep/Core.ts", "utf8");
assert.equal(src.includes("drop_local"), false, "drop_local must be stripped");
assert.equal(src.includes("move_local"), false, "move_local must be stripped");
assert.equal(src.includes("fma("), false, "zero fma contraction calls");
const throwMatches = src.match(/throw /g) ?? [];
assert.equal(throwMatches.length, 1, "only explicit panic emits throw");

assert.deepEqual(Core.safeDiv(10, 2), { ok: true, value: 5 });
assert.deepEqual(Core.safeDiv(10, 0), { ok: false, error: "div_by_zero" });
assert.equal(Core.f32Add(0.1, 0.2), Math.fround(0.1 + 0.2));

const expectedAcc0 = Math.fround(1.1 + 2.2);
const expectedAcc1 = Math.fround(expectedAcc0 * 1.5);
const expectedBefore = expectedAcc1;
const expectedAcc2 = Math.fround(expectedAcc1 + 1);
const expectedAcc3 = Math.fround(expectedAcc2 - 1);
const expectedMixed = Math.fround(expectedBefore + expectedAcc3);
assert.equal(Core.f32MixedNarrow(1.1, 2.2), expectedMixed);

assert.equal(Core.sumView([3, 4]), 7);
assert.equal(Core.firstSlice(["alpha", "beta"]), "alpha");
assert.equal(Core.useInout(10, 5), 15);
assert.equal(Core.shapeMetric(Shape.Circle(4)), 12);
assert.equal(Core.shapeMetric(Shape.Square(5)), 25);
assert.equal(Core.graphemeTableAt(3), 16);
assert.equal(Core.inoutShadowTest([5]), 116);
assert.equal(Core.inoutSideEffectOnce(), 125);
assert.equal(Core.stripVmECalls(42), 42);
assert.equal(Core.multiPostfixInc(), 10);
assert.equal(Core.useInheritedInout(), 10);

let panicked = "";
try {
  Core.triggerPanic("beep_boom");
} catch (e) {
  panicked = String(e);
}
assert.equal(panicked, "beep_boom");
console.log("node runtime assertions: 16/16 passed");
EOF
(cd "$TMPDIR" && node "$TMPDIR/run_core.mts")

echo "=== [4/4] Real .beep -> TyperLowerSync -> brbr ts -> tsc --strict -> Node.js ==="
haxe \
  -cp "$REPO_ROOT/packages/bir/src" \
  -cp "$BRBR_CP" \
  -main brbr.BrbrCli \
  -js "$TMPDIR/brbr.js"

bun out/typer/run_cli.ts \
  --cp "$REPO_ROOT/packages/bir/src" \
  --cp "$REPO_ROOT/packages/beep/src" \
  --include-dir "$REPO_ROOT/samples" \
  --packages bir,beep \
  --emit-bir-jsonl "$TMPDIR/beep.bir.jsonl" \
  --stats

node "$TMPDIR/brbr.js" \
  --bir "$TMPDIR/beep.bir.jsonl" \
  --target ts \
  --out-dir "$TMPDIR/beep-ts" \
  -D runtime-import=./runtime \
  -D runtime-emit=.

mkdir -p "$TMPDIR/e2e/out"
cat > "$TMPDIR/emit_e2e_bir.ts" << 'EOF'
import { writeFileSync } from "node:fs";
import { Lexer } from "./beep-ts/beep/Lexer.ts";
import { Parser } from "./beep-ts/beep/Parser.ts";
import { TyperSymbols } from "./beep-ts/beep/TyperSymbols.ts";
import { Typer } from "./beep-ts/beep/Typer.ts";
import { TyperLowerSync } from "./beep-ts/beep/TyperLowerSync.ts";
import { BirCodec } from "./beep-ts/bir/BirCodec.ts";

function expectOk<T>(res: unknown, stage: string): T {
  const r = res as Record<string, unknown>;
  if (r["ok"] === true) return r["value"] as T;
  if (r["tag"] === "Ok") return (r["value"] ?? r["_0"]) as T;
  throw new Error(`${stage} failed: ${JSON.stringify(res)}`);
}

const src = [
  "pub fn addF32(a: Float32, b: Float32) -> Float32 {",
  "  a + b",
  "}",
  "pub fn addInt(a: Int, b: Int) -> Int {",
  "  a + b",
  "}",
].join("\n");

const tokens = expectOk<unknown[]>(Lexer.tokenize("BeepE2E.beep", src), "Lexer.tokenize");
const mod = expectOk<unknown>(Parser.parse(tokens as never, "BeepE2E.beep"), "Parser.parse");
const syms = expectOk<unknown>(
  TyperSymbols.build([
    {
      file: "BeepE2E.beep",
      packageName: "BeepE2E",
      moduleName: "BeepE2E",
      ast: mod as never,
    },
  ]),
  "TyperSymbols.build",
);
const typed = expectOk<unknown>(Typer.typeCheck(syms as never), "Typer.typeCheck");
const irProg = expectOk<unknown>(TyperLowerSync.lowerProgram(syms as never, typed as never), "TyperLowerSync.lowerProgram");
const birJsonl = BirCodec.encodeProgram(irProg as never);
writeFileSync(process.argv[2], birJsonl, "utf8");
console.log(`BeepE2E BIR emitted: ${birJsonl.length} bytes`);
EOF

bun "$TMPDIR/emit_e2e_bir.ts" "$TMPDIR/e2e/e2e.bir.jsonl"

node "$TMPDIR/brbr.js" \
  --bir "$TMPDIR/e2e/e2e.bir.jsonl" \
  --target ts \
  --out-dir "$TMPDIR/e2e/out" \
  -D runtime-import=./runtime \
  -D runtime-emit=.

mapfile -t E2E_TS_FILES < <(find "$TMPDIR/e2e/out" -name '*.ts' | sort)
"$TSC" \
  --noEmit \
  --strict \
  --target ES2022 \
  --module NodeNext \
  --moduleResolution NodeNext \
  --allowImportingTsExtensions \
  "${E2E_TS_FILES[@]}"
echo "e2e tsc --strict: OK (0 errors across ${#E2E_TS_FILES[@]} files)"

cat > "$TMPDIR/e2e/run_e2e.mts" << 'EOF'
import assert from "node:assert/strict";
import * as e2e from "./out/BeepE2E.ts";
const ns: Record<string, unknown> = e2e;
const mod = (ns["BeepE2E"] ?? ns) as Record<string, (...args: number[]) => number>;
const addF32 = mod["addF32"];
const addInt = mod["addInt"];
assert.ok(typeof addF32 === "function", "addF32 exported");
assert.ok(typeof addInt === "function", "addInt exported");
assert.equal(addF32(0.1, 0.2), Math.fround(0.1 + 0.2));
assert.equal(addInt(19, 23), 42);
console.log("e2e node assertions: 2/2 passed");
EOF
(cd "$TMPDIR/e2e" && node "$TMPDIR/e2e/run_e2e.mts")

echo "=== VERIFY BEEP TS GATE PASSED ==="

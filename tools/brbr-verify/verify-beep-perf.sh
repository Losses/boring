#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

BASELINE_JSON="$REPO_ROOT/tools/brbr-verify/beep-perf-baseline.json"
if [ ! -f "$BASELINE_JSON" ]; then
  echo "error: missing baseline file $BASELINE_JSON" >&2
  exit 1
fi

if [ ! -f "$REPO_ROOT/out/typer/typer-cli.js" ]; then
  echo "error: missing $REPO_ROOT/out/typer/typer-cli.js" >&2
  exit 1
fi

if [ ! -f "$REPO_ROOT/out/brbr/brbr.js" ]; then
  echo "error: missing $REPO_ROOT/out/brbr/brbr.js" >&2
  exit 1
fi

mkdir -p /tmp/w6d_run
TMPDIR="$(mktemp -d /tmp/w6d_run/verify-beep-perf-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "=== [1/3] Compile bir,beep via typer-cli.js -> BIR JSONL ==="
bun "$REPO_ROOT/out/typer/run_cli.ts" \
  --cp "$REPO_ROOT/packages/bir/src" \
  --cp "$REPO_ROOT/packages/beep/src" \
  --include-dir "$REPO_ROOT/samples" \
  --packages bir,beep \
  --emit-bir-jsonl "$TMPDIR/beep.bir.jsonl" \
  --stats

echo "=== [2/3] Emit TS target via bun out/brbr/brbr.js ==="
bun "$REPO_ROOT/out/brbr/brbr.js" \
  --bir "$TMPDIR/beep.bir.jsonl" \
  --target ts \
  --out-dir "$TMPDIR/ts_out" \
  -D runtime-import=./runtime \
  -D runtime-emit=.

echo "=== [3/3] Run VmPerfBench and enforce baseline gates ==="
cat > "$TMPDIR/run_perf.ts" << 'EOF'
import { readFileSync } from "node:fs";
import { VmPerfBench } from "./ts_out/beep/VmPerfBench.ts";

const baselinePath = process.argv[2];
if (!baselinePath) {
  console.error("FAIL: missing baseline JSON path argument");
  process.exit(1);
}

const baseline = JSON.parse(readFileSync(baselinePath, "utf8"));
const params = baseline.params;
const hardLimits = baseline.hardLimits;
const target = baseline.targets["js-bun"];
const tolFactor = 1.0 + (baseline.tolerancePct ?? 15) / 100.0;

let failures = 0;

function requireOk<T>(res: any, label: string): T {
  if (res && res.ok === true) return res.value as T;
  if (res && res.tag === "Ok") return (res.value ?? res._0) as T;
  console.error(`FAIL: ${label} returned error: ${JSON.stringify(res)}`);
  process.exit(1);
}

function median(values: number[]): number {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.floor(sorted.length / 2)];
}

function check(cond: boolean, label: string, detail: string): void {
  if (cond) {
    console.log(`PASS: ${label} (${detail})`);
  } else {
    failures = failures + 1;
    console.error(`FAIL: ${label} (${detail})`);
  }
}

// 0. Built-in self-check
VmPerfBench.main();

// 1. allocLoop page-scaling throughput ratio
for (let w = 0; w < 3; w++) {
  requireOk(VmPerfBench.runAllocLoop(params.allocSmallCount, params.allocPayloadBytes), "allocLoop warmup small");
  requireOk(VmPerfBench.runAllocLoop(params.allocLargeCount, params.allocPayloadBytes), "allocLoop warmup large");
}

const smallTimes: number[] = [];
const largeTimes: number[] = [];
let smallPages = 0;
let largePages = 0;
let endLive = 0;
for (let r = 0; r < 7; r++) {
  const t0 = performance.now();
  const sm = requireOk<any>(VmPerfBench.runAllocLoop(params.allocSmallCount, params.allocPayloadBytes), "allocLoop small");
  smallTimes.push(performance.now() - t0);
  smallPages = sm.peakTotalManagedPages;

  const t1 = performance.now();
  const lg = requireOk<any>(VmPerfBench.runAllocLoop(params.allocLargeCount, params.allocPayloadBytes), "allocLoop large");
  largeTimes.push(performance.now() - t1);
  largePages = lg.peakTotalManagedPages;
  endLive = endLive + sm.endLiveObjects + lg.endLiveObjects;
}
const smallMed = median(smallTimes);
const largeMed = median(largeTimes);
const smallTput = params.allocSmallCount / smallMed;
const largeTput = params.allocLargeCount / largeMed;
const allocRatio = largeTput / smallTput;
check(endLive === 0, "allocLoop.zeroLeaks", `endLiveObjects=${endLive}`);
check(
  allocRatio >= hardLimits.allocLoopMinThroughputRatio,
  "allocLoop.throughputRatio",
  `ratio=${allocRatio.toFixed(3)} min=${hardLimits.allocLoopMinThroughputRatio} small=${smallMed.toFixed(3)}ms/${smallPages}p large=${largeMed.toFixed(3)}ms/${largePages}p`
);

// 2. i64Mul zero temp heap allocations
const i64Mod = requireOk<any>(VmPerfBench.prepareI64MulModule(params.i64MulIterations), "prepareI64Mul");
requireOk(VmPerfBench.runI64MulPrepared(i64Mod, params.i64MulIterations), "i64Mul warmup");
const i64Times: number[] = [];
let i64Last: any = null;
for (let r = 0; r < 5; r++) {
  const t0 = performance.now();
  i64Last = requireOk<any>(VmPerfBench.runI64MulPrepared(i64Mod, params.i64MulIterations), "runI64Mul");
  i64Times.push(performance.now() - t0);
}
const i64Med = median(i64Times);
const i64MaxMs = Math.max(target.i64Mul.maxMs, target.i64Mul.medianMs * tolFactor);
check(
  i64Last.tempHeapAllocs === hardLimits.i64MulMaxTempHeapAllocs,
  "i64Mul.tempHeapAllocs",
  `actual=${i64Last.tempHeapAllocs} expected=${hardLimits.i64MulMaxTempHeapAllocs}`
);
check(
  i64Last.pageDelta === hardLimits.i64MulMaxPageDelta,
  "i64Mul.pageDelta",
  `actual=${i64Last.pageDelta} expected=${hardLimits.i64MulMaxPageDelta}`
);
check(
  i64Med <= i64MaxMs,
  "i64Mul.medianMs",
  `median=${i64Med.toFixed(2)}ms max=${i64MaxMs.toFixed(2)}ms ops=${i64Last.executedOps}`
);

// 3. while tight loop vs native JS
const whileMod = requireOk<any>(VmPerfBench.prepareWhileModule(params.whileIterations), "prepareWhile");
requireOk(VmPerfBench.runWhilePrepared(whileMod, params.whileIterations), "while warmup");
const whileTimes: number[] = [];
let whileLast: any = null;
for (let r = 0; r < 5; r++) {
  const t0 = performance.now();
  whileLast = requireOk<any>(VmPerfBench.runWhilePrepared(whileMod, params.whileIterations), "runWhile");
  whileTimes.push(performance.now() - t0);
}
const whileMed = median(whileTimes);
const nativeWhile = (n: number): number => {
  let i = 1;
  let sum = 0;
  while (i <= n) {
    sum = (sum + i) | 0;
    i = (i + 1) | 0;
  }
  return sum;
};
const tWN0 = performance.now();
let nativeWhileVal = 0;
for (let k = 0; k < 200; k++) {
  nativeWhileVal = nativeWhile(params.whileIterations);
}
const whileNativeMs = (performance.now() - tWN0) / 200.0;
const whileRatio = whileMed / Math.max(whileNativeMs, 0.0001);
const whileMaxMs = Math.max(target.whileLoop.maxMs, target.whileLoop.medianMs * tolFactor);
const whileMaxRatio = Math.max(target.whileLoop.maxRatioVsJs, target.whileLoop.ratioVsJsBaseline * tolFactor);
check(
  whileLast.resultValue === params.whileExpectedSum && nativeWhileVal === params.whileExpectedSum,
  "whileLoop.correctness",
  `vm=${whileLast.resultValue} native=${nativeWhileVal} expected=${params.whileExpectedSum}`
);
check(
  whileMed <= whileMaxMs,
  "whileLoop.medianMs",
  `median=${whileMed.toFixed(2)}ms max=${whileMaxMs.toFixed(2)}ms ops=${whileLast.executedOps}`
);
check(
  whileRatio <= whileMaxRatio,
  "whileLoop.ratioVsJs",
  `ratio=${whileRatio.toFixed(1)}x max=${whileMaxRatio.toFixed(1)}x vm=${whileMed.toFixed(2)}ms js=${whileNativeMs.toFixed(4)}ms`
);

// 4. fib(N) recursive call vs native JS
const fibMod = requireOk<any>(VmPerfBench.prepareFibModule(), "prepareFib");
requireOk(VmPerfBench.runFibPrepared(fibMod, params.fibN), "fib warmup");
const fibTimes: number[] = [];
let fibLast: any = null;
for (let r = 0; r < 5; r++) {
  const t0 = performance.now();
  fibLast = requireOk<any>(VmPerfBench.runFibPrepared(fibMod, params.fibN), "runFib");
  fibTimes.push(performance.now() - t0);
}
const fibMed = median(fibTimes);
const nativeFib = (n: number): number => (n <= 1 ? n : (nativeFib(n - 1) + nativeFib(n - 2)) | 0);
const tFN0 = performance.now();
let nativeFibVal = 0;
for (let k = 0; k < 50; k++) {
  nativeFibVal = nativeFib(params.fibN);
}
const fibNativeMs = (performance.now() - tFN0) / 50.0;
const fibRatio = fibMed / Math.max(fibNativeMs, 0.0001);
const fibMaxMs = Math.max(target.fib.maxMs, target.fib.medianMs * tolFactor);
const fibMaxRatio = Math.max(target.fib.maxRatioVsJs, target.fib.ratioVsJsBaseline * tolFactor);
check(
  fibLast.resultValue === params.fibExpectedValue && nativeFibVal === params.fibExpectedValue,
  "fib.correctness",
  `n=${params.fibN} vm=${fibLast.resultValue} native=${nativeFibVal} expected=${params.fibExpectedValue}`
);
check(
  fibMed <= fibMaxMs,
  "fib.medianMs",
  `n=${params.fibN} median=${fibMed.toFixed(2)}ms max=${fibMaxMs.toFixed(2)}ms ops=${fibLast.executedOps}`
);
check(
  fibRatio <= fibMaxRatio,
  "fib.ratioVsJs",
  `n=${params.fibN} ratio=${fibRatio.toFixed(1)}x max=${fibMaxRatio.toFixed(1)}x vm=${fibMed.toFixed(2)}ms js=${fibNativeMs.toFixed(4)}ms`
);

const summary = {
  target: "js-bun",
  allocLoopThroughputRatio: Number(allocRatio.toFixed(4)),
  allocLoopSmallMs: Number(smallMed.toFixed(4)),
  allocLoopLargeMs: Number(largeMed.toFixed(4)),
  i64MulTempHeapAllocs: i64Last.tempHeapAllocs,
  i64MulPageDelta: i64Last.pageDelta,
  i64MulMedianMs: Number(i64Med.toFixed(3)),
  whileIters: params.whileIterations,
  whileMedianMs: Number(whileMed.toFixed(3)),
  whileNativeJsMs: Number(whileNativeMs.toFixed(4)),
  whileRatioVsJs: Number(whileRatio.toFixed(1)),
  fibN: params.fibN,
  fibMedianMs: Number(fibMed.toFixed(3)),
  fibNativeJsMs: Number(fibNativeMs.toFixed(4)),
  fibRatioVsJs: Number(fibRatio.toFixed(1)),
  failures
};
console.log("METRICS_JSON=" + JSON.stringify(summary));

if (failures > 0) {
  console.error(`=== VERIFY BEEP PERF FAILED (${failures} gate violation(s)) ===`);
  process.exit(1);
}
console.log("=== VERIFY BEEP PERF PASSED ===");
EOF

bun "$TMPDIR/run_perf.ts" "$BASELINE_JSON"

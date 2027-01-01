#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
CORPUS_DIR="$SCRIPT_DIR/corpus"
WORK_ROOT="/tmp/brbr-parity-perf"
TARGETS_CSV="rust,ts,dart,kotlin,swift"
LABEL="baseline"

while [ $# -gt 0 ]; do
  case "$1" in
    --targets)
      TARGETS_CSV="${2:-}"
      shift 2
      ;;
    --label)
      LABEL="${2:-}"
      shift 2
      ;;
    --help|-h)
      echo "usage: $0 [--targets rust,ts,dart,kotlin,swift] [--label <name>]"
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

cd "$REPO_ROOT"
need_nix=0
for tool in haxe rustc cargo bun node dart kotlinc java python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    need_nix=1
    break
  fi
done
if [ "$need_nix" -eq 1 ] && [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  exec nix develop --offline --command bash "$0" --targets "$TARGETS_CSV" --label "$LABEL"
fi

mkdir -p "$WORK_ROOT/bir" "$WORK_ROOT/results"

TSC="$REPO_ROOT/node_modules/.bin/tsc"
if [ ! -x "$TSC" ]; then
  TSC="tsc"
fi

now_ms() {
  python3 -c 'import time; print(f"{time.monotonic()*1000:.2f}")'
}

echo "=== [1/3] Lowering corpus via typer ==="
t0="$(now_ms)"
bun out/typer/run_cli.ts \
  --cp "$CORPUS_DIR" \
  --emit-bir-jsonl "$WORK_ROOT/bir/corpus.bir.jsonl" \
  --stats
t1="$(now_ms)"
echo "typer elapsed: $(python3 -c "print(f'{$t1 - $t0:.1f} ms')")"

echo "=== [2/3] Building Stage-0 brbr.js ==="
t0="$(now_ms)"
haxe -cp packages/bir/src -cp packages/brbr/src -main brbr.BrbrCli -js "$WORK_ROOT/brbr.js"
t1="$(now_ms)"
echo "brbr.js build elapsed: $(python3 -c "print(f'{$t1 - $t0:.1f} ms')")"

IFS=',' read -r -a TARGETS <<< "$TARGETS_CSV"
echo "=== [3/3] Running targets: ${TARGETS[*]} (label=$LABEL) ==="

for target in "${TARGETS[@]}"; do
  target="$(echo "$target" | tr -d '[:space:]')"
  [ -z "$target" ] && continue
  OUT_DIR="$WORK_ROOT/$target"
  RES_DIR="$WORK_ROOT/results/$target"
  rm -rf "$OUT_DIR" "$RES_DIR"
  mkdir -p "$OUT_DIR" "$RES_DIR"

  echo "--- [$target] brbr emit ---"
  extra=()
  if [ "$target" = "kotlin" ]; then
    extra=(-D runtime-import=boring.runtime -D runtime-emit=boring/runtime)
  elif [ "$target" = "ts" ] || [ "$target" = "dart" ]; then
    extra=(-D runtime-import=./runtime -D runtime-emit=.)
  elif [ "$target" = "rust" ]; then
    extra=(-D rust-package-name=parity_perf)
  fi

  e0="$(now_ms)"
  if node "$WORK_ROOT/brbr.js" \
      --bir "$WORK_ROOT/bir/corpus.bir.jsonl" \
      --target "$target" \
      --out-dir "$OUT_DIR" \
      "${extra[@]}" >"$RES_DIR/emit.log" 2>&1; then
    e1="$(now_ms)"
    emit_ms="$(python3 -c "print(f'{$e1 - $e0:.1f}')")"
    echo "$emit_ms" > "$RES_DIR/emit_ms.txt"
    echo "ok" > "$RES_DIR/emit_status.txt"
    echo "  emit OK (${emit_ms} ms)"
  else
    e1="$(now_ms)"
    emit_ms="$(python3 -c "print(f'{$e1 - $e0:.1f}')")"
    echo "$emit_ms" > "$RES_DIR/emit_ms.txt"
    echo "FAIL" > "$RES_DIR/emit_status.txt"
    echo "  emit FAILED (${emit_ms} ms):"
    cat "$RES_DIR/emit.log"
    continue
  fi

  c0="$(now_ms)"
  compile_ok=0
  run_ok=0
  case "$target" in
    rust)
      mkdir -p "$OUT_DIR/src/bin"
      cat > "$OUT_DIR/src/bin/driver.rs" << 'EOF'
use std::time::Instant;
use parity_perf::parity_suite::ParitySuite;
use parity_perf::perf_bench::PerfBench;

fn bench<F: Fn() -> i32>(name: &str, f: F) {
    let _ = f(); // warmup
    let mut sum = 0i32;
    for r in 0..3 {
        let t0 = Instant::now();
        let v = f();
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        sum = v;
        println!("PERF_RUN:{}={:.3} (run={})", name, ms, r);
    }
    println!("CHECKSUM:{}={}", name, sum);
}

fn main() {
    println!("{}", ParitySuite::run_all());
    bench("int_loop", PerfBench::bench_int_loop);
    bench("array_loop", PerfBench::bench_array_loop);
    bench("string_work", PerfBench::bench_string_work);
    bench("adt_tree", PerfBench::bench_adt_tree);
}
EOF
      if cargo build --release --bin driver --manifest-path "$OUT_DIR/Cargo.toml" \
          --target-dir "$WORK_ROOT/rust-target" >"$RES_DIR/compile.log" 2>&1; then
        compile_ok=1
        if "$WORK_ROOT/rust-target/release/driver" >"$RES_DIR/stdout.txt" 2>"$RES_DIR/run.log"; then
          run_ok=1
        fi
      fi
      ;;

    ts)
      cat > "$OUT_DIR/driver.ts" << 'EOF'
import { ParitySuite } from "./ParitySuite.ts";
import { PerfBench } from "./PerfBench.ts";

function bench(name: string, f: () => number): void {
  f(); // warmup
  let last = 0;
  for (let r = 0; r < 3; r++) {
    const t0 = performance.now();
    last = f();
    const ms = performance.now() - t0;
    console.log(`PERF_RUN:${name}=${ms.toFixed(3)} (run=${r})`);
  }
  console.log(`CHECKSUM:${name}=${last}`);
}

console.log(ParitySuite.runAll());
bench("int_loop", PerfBench.benchIntLoop);
bench("array_loop", PerfBench.benchArrayLoop);
bench("string_work", PerfBench.benchStringWork);
bench("adt_tree", PerfBench.benchAdtTree);
EOF
      mapfile -t TS_FILES < <(find "$OUT_DIR" -name '*.ts' | sort)
      if "$TSC" --noEmit --strict --target ES2022 --module NodeNext --moduleResolution NodeNext \
          --allowImportingTsExtensions "${TS_FILES[@]}" >"$RES_DIR/compile.log" 2>&1; then
        compile_ok=1
        if bun "$OUT_DIR/driver.ts" >"$RES_DIR/stdout.txt" 2>"$RES_DIR/run.log"; then
          run_ok=1
        fi
      fi
      ;;

    dart)
      cat > "$OUT_DIR/lib/driver.dart" << 'EOF'
import 'parity_suite.dart' as ps;
import 'perf_bench.dart' as pb;

void bench(String name, int Function() f) {
  f(); // warmup
  var last = 0;
  for (var r = 0; r < 3; r++) {
    final sw = Stopwatch()..start();
    last = f();
    sw.stop();
    final ms = sw.elapsedMicroseconds / 1000.0;
    print('PERF_RUN:$name=${ms.toStringAsFixed(3)} (run=$r)');
  }
  print('CHECKSUM:$name=$last');
}

void main() {
  print(ps.ParitySuite.runAll());
  bench('int_loop', pb.PerfBench.benchIntLoop);
  bench('array_loop', pb.PerfBench.benchArrayLoop);
  bench('string_work', pb.PerfBench.benchStringWork);
  bench('adt_tree', pb.PerfBench.benchAdtTree);
}
EOF
      if dart analyze "$OUT_DIR/lib" >"$RES_DIR/compile.log" 2>&1 \
         && dart compile exe "$OUT_DIR/lib/driver.dart" -o "$OUT_DIR/driver.exe" >>"$RES_DIR/compile.log" 2>&1; then
        compile_ok=1
        if "$OUT_DIR/driver.exe" >"$RES_DIR/stdout.txt" 2>"$RES_DIR/run.log"; then
          run_ok=1
        fi
      fi
      ;;

    kotlin)
      cat > "$OUT_DIR/Driver.kt" << 'EOF'
fun bench(name: String, f: () -> Int) {
    f() // warmup
    var last = 0
    for (r in 0 until 3) {
        val t0 = System.nanoTime()
        last = f()
        val ms = (System.nanoTime() - t0) / 1_000_000.0
        println("PERF_RUN:$name=${"%.3f".format(ms)} (run=$r)")
    }
    println("CHECKSUM:$name=$last")
}

fun main() {
    println(ParitySuite.runAll())
    bench("int_loop") { PerfBench.benchIntLoop() }
    bench("array_loop") { PerfBench.benchArrayLoop() }
    bench("string_work") { PerfBench.benchStringWork() }
    bench("adt_tree") { PerfBench.benchAdtTree() }
}
EOF
      mapfile -t KT_FILES < <(find "$OUT_DIR" -name '*.kt' | sort)
      if kotlinc -include-runtime "${KT_FILES[@]}" -d "$OUT_DIR/driver.jar" >"$RES_DIR/compile.log" 2>&1; then
        compile_ok=1
        if java -cp "$OUT_DIR/driver.jar" DriverKt >"$RES_DIR/stdout.txt" 2>"$RES_DIR/run.log"; then
          run_ok=1
        fi
      fi
      ;;

    swift)
      cat > "$OUT_DIR/main.swift" << 'EOF'
import Foundation

func bench(_ name: String, _ f: () -> Int32) {
    _ = f() // warmup
    var last: Int32 = 0
    for r in 0..<3 {
        let t0 = DispatchTime.now().uptimeNanoseconds
        last = f()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        print(String(format: "PERF_RUN:%@=%.3f (run=%d)", name, ms, r))
    }
    print("CHECKSUM:\(name)=\(last)")
}

do {
    let out = try ParitySuite.runAll()
    print(out)
} catch {
    print("PASS_ERROR=\(error)")
    exit(1)
}
bench("int_loop") { PerfBench.benchIntLoop() }
bench("array_loop") { PerfBench.benchArrayLoop() }
bench("string_work") { PerfBench.benchStringWork() }
bench("adt_tree") { PerfBench.benchAdtTree() }
EOF
      REMOTE_DIR="/tmp/brbr-parity-perf-swift-$$"
      if ssh -o ConnectTimeout=10 mac "rm -rf '$REMOTE_DIR' && mkdir -p '$REMOTE_DIR'" >"$RES_DIR/compile.log" 2>&1 \
         && tar -C "$OUT_DIR" -cf - . | ssh mac "tar -C '$REMOTE_DIR' -xf -" >>"$RES_DIR/compile.log" 2>&1 \
         && ssh mac "cd '$REMOTE_DIR' && find . -name '*.swift' | sort | xargs swiftc -O -o '$REMOTE_DIR/driver'" >>"$RES_DIR/compile.log" 2>&1; then
        compile_ok=1
        if ssh mac "'$REMOTE_DIR/driver'" >"$RES_DIR/stdout.txt" 2>"$RES_DIR/run.log"; then
          run_ok=1
        fi
      fi
      ssh mac "rm -rf '$REMOTE_DIR'" >/dev/null 2>&1 || true
      ;;

    *)
      echo "error: unknown target '$target'" >&2
      exit 1
      ;;
  esac
  c1="$(now_ms)"
  compile_ms="$(python3 -c "print(f'{$c1 - $c0:.1f}')")"
  echo "$compile_ms" > "$RES_DIR/compile_ms.txt"
  if [ "$compile_ok" -eq 1 ]; then
    echo "ok" > "$RES_DIR/compile_status.txt"
    echo "  compile OK (${compile_ms} ms)"
  else
    echo "FAIL" > "$RES_DIR/compile_status.txt"
    echo "  compile FAILED (${compile_ms} ms)"
    head -n 25 "$RES_DIR/compile.log"
  fi
  if [ "$run_ok" -eq 1 ]; then
    echo "ok" > "$RES_DIR/run_status.txt"
    echo "  run OK"
  else
    echo "FAIL" > "$RES_DIR/run_status.txt"
    if [ "$compile_ok" -eq 1 ]; then
      echo "  run FAILED:"
      head -n 25 "$RES_DIR/run.log"
    fi
  fi
done

# Generate Haxe --interp reference PASS lines
haxe -cp "$CORPUS_DIR" -main ParitySuite --interp 2>&1 \
  | sed 's/^[^:]*:[0-9]*: //' \
  | grep '^PASS:' > "$WORK_ROOT/results/expected_pass.txt" || true
haxe -cp "$CORPUS_DIR" -main PerfBench --interp 2>&1 \
  | sed 's/^[^:]*:[0-9]*: //' \
  | grep '^CHECKSUM:' > "$WORK_ROOT/results/expected_checksums.txt" || true

# Aggregate JSON + Markdown report
python3 - "$WORK_ROOT" "$LABEL" "$TARGETS_CSV" << 'PYEOF'
import json
import os
import re
import statistics
import sys

work_root, label, targets_csv = sys.argv[1], sys.argv[2], sys.argv[3]
targets = [t.strip() for t in targets_csv.split(",") if t.strip()]
res_root = os.path.join(work_root, "results")

def read_text(path):
    if not os.path.exists(path):
        return ""
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return f.read()

expected_pass = read_text(os.path.join(res_root, "expected_pass.txt")).strip()
expected_ck = read_text(os.path.join(res_root, "expected_checksums.txt")).strip()

benches = ["int_loop", "array_loop", "string_work", "adt_tree"]
rows = []
for t in targets:
    d = os.path.join(res_root, t)
    emit_status = read_text(os.path.join(d, "emit_status.txt")).strip() or "SKIP"
    emit_ms = read_text(os.path.join(d, "emit_ms.txt")).strip() or "-"
    comp_status = read_text(os.path.join(d, "compile_status.txt")).strip() or "SKIP"
    comp_ms = read_text(os.path.join(d, "compile_ms.txt")).strip() or "-"
    run_status = read_text(os.path.join(d, "run_status.txt")).strip() or "SKIP"
    stdout = read_text(os.path.join(d, "stdout.txt"))

    pass_lines = "\n".join(line for line in stdout.splitlines() if line.startswith("PASS:"))
    ck_lines = "\n".join(line for line in stdout.splitlines() if line.startswith("CHECKSUM:"))

    parity_ok = (run_status == "ok" and pass_lines == expected_pass)
    ck_ok = (run_status == "ok" and ck_lines == expected_ck)

    medians = {}
    for b in benches:
        vals = [float(m.group(1)) for m in re.finditer(rf"^PERF_RUN:{b}=([0-9.]+)", stdout, re.M)]
        medians[b] = round(statistics.median(vals), 3) if vals else None

    rows.append({
        "target": t,
        "emit_status": emit_status,
        "emit_ms": emit_ms,
        "compile_status": comp_status,
        "compile_ms": comp_ms,
        "run_status": run_status,
        "parity_ok": parity_ok,
        "checksums_ok": ck_ok,
        "medians_ms": medians,
        "compile_err_head": read_text(os.path.join(d, "compile.log")).splitlines()[:5] if comp_status == "FAIL" else [],
        "emit_err_head": read_text(os.path.join(d, "emit.log")).splitlines()[:5] if emit_status == "FAIL" else [],
        "run_err_head": read_text(os.path.join(d, "run.log")).splitlines()[:5] if run_status == "FAIL" else [],
    })

report_json = os.path.join(work_root, f"report-{label}.json")
with open(report_json, "w", encoding="utf-8") as f:
    json.dump({"label": label, "targets": rows, "expected_pass": expected_pass, "expected_checksums": expected_ck}, f, indent=2)

lines = [
    f"# brbr 5-Platform Parity & Performance Report (`{label}`)",
    "",
    "| Target | Emit | Emit (ms) | Compile | Compile (ms) | Run | PASS Parity | Checksums | int_loop (ms) | array_loop (ms) | string_work (ms) | adt_tree (ms) |",
    "| :--- | :--- | ---: | :--- | ---: | :--- | :--- | :--- | ---: | ---: | ---: | ---: |",
]
for r in rows:
    m = r["medians_ms"]
    fmt = lambda v: f"{v:.3f}" if v is not None else "-"
    lines.append(
        f"| {r['target']} | {r['emit_status']} | {r['emit_ms']} | {r['compile_status']} | {r['compile_ms']} | {r['run_status']} | "
        f"{'PASS' if r['parity_ok'] else 'FAIL'} | {'PASS' if r['checksums_ok'] else 'FAIL'} | "
        f"{fmt(m['int_loop'])} | {fmt(m['array_loop'])} | {fmt(m['string_work'])} | {fmt(m['adt_tree'])} |"
    )

lines.append("")
report_md = os.path.join(work_root, f"report-{label}.md")
with open(report_md, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")

print("\n" + "\n".join(lines))
print(f"\nSaved: {report_md}")
print(f"Saved: {report_json}")
PYEOF

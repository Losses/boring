#!/usr/bin/env bash
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

TMPDIR="${BATCH2_TMPDIR:-$(mktemp -d /tmp/verify-beep-b2-XXXXXX)}"
KEEP_TMP="${KEEP_TMP:-0}"
if [ "$KEEP_TMP" != "1" ]; then
  trap 'rm -rf "$TMPDIR"' EXIT
fi

mkdir -p "$TMPDIR/bir" "$TMPDIR/gen" "$TMPDIR/parity"

FIXNUM_DIR="${FIXNUM_DIR:-}"
if [ -z "$FIXNUM_DIR" ]; then
  FIXNUM_DIR="$(find "${HOME:-/home/losses}/.pub-cache/hosted/pub.dev" -maxdepth 1 -type d -name 'fixnum-*' 2>/dev/null | sort -V | tail -n 1 || true)"
fi

write_dart_package_config() {
  local pkg_dir="$1"
  local pkg_name="$2"
  if [ -n "$FIXNUM_DIR" ] && [ -f "$FIXNUM_DIR/lib/fixnum.dart" ]; then
    mkdir -p "$pkg_dir/.dart_tool"
    cat > "$pkg_dir/.dart_tool/package_config.json" << EOF
{
  "configVersion": 2,
  "packages": [
    {
      "name": "fixnum",
      "rootUri": "file://$FIXNUM_DIR",
      "packageUri": "lib/",
      "languageVersion": "3.1"
    },
    {
      "name": "$pkg_name",
      "rootUri": "../",
      "packageUri": "lib/",
      "languageVersion": "3.3"
    }
  ],
  "generated": "2026-01-01T00:00:00.000000Z",
  "generator": "verify-beep-trywrites-batch2",
  "generatorVersion": "1.0.0"
}
EOF
  fi
}

TSC="$REPO_ROOT/node_modules/.bin/tsc"
if [ ! -x "$TSC" ]; then
  TSC="tsc"
fi

echo "=== [1/4] Building fresh Stage-0 typer + brbr and beep TS bundle ==="
mkdir -p "$TMPDIR/typer" "$TMPDIR/brbr"
haxe -cp packages/typer/src -cp packages/bir/src -cp samples -main typer.Main -js "$TMPDIR/typer/typer-cli.js"
cp packages/typer/run_cli.ts "$TMPDIR/typer/run_cli.ts"
haxe -cp packages/bir/src -cp packages/brbr/src -main brbr.BrbrCli -js "$TMPDIR/brbr/brbr.js"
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

echo "=== [2/4] Running SyncTrywriteBatch2Test (BeepVM 7/7 + emit BIR) ==="
cat > "$TMPDIR/run_sync.ts" << EOF
import { SyncTrywriteBatch2Test } from "$TMPDIR/beep-ts/beep/SyncTrywriteBatch2Test.ts";
SyncTrywriteBatch2Test.main();
EOF
bun "$TMPDIR/run_sync.ts" --emit-bir-dir "$TMPDIR/bir" > "$TMPDIR/sync.log" 2>&1
SYNC_EXIT=$?
cat "$TMPDIR/sync.log"
echo "SYNC_EXIT=$SYNC_EXIT"

echo "=== [3/4] 7/7 x 5 native backends (ts, kotlin, rust, swift, dart) ==="
PASS_COUNT=0
FAIL_COUNT=0

for bir in "$TMPDIR/bir"/*.bir.jsonl; do
  [ -f "$bir" ] || continue
  stem="$(basename "$bir" .bir.jsonl)"
  pkg="tw_$(echo "$stem" | tr '-' '_')"

  # TS
  ts_out="$TMPDIR/gen/ts/$stem"
  mkdir -p "$ts_out"
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target ts --out-dir "$ts_out" -D runtime-import=./runtime -D runtime-emit=. >"$TMPDIR/ts_gen_${stem}.log" 2>&1; then
    ts_files="$(find "$ts_out" -name '*.ts' | sort)"
    if "$TSC" --noEmit --strict --target ES2022 --module NodeNext --moduleResolution NodeNext --allowImportingTsExtensions $ts_files >"$TMPDIR/tsc_${stem}.log" 2>&1; then
      echo "PASS ts     $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL ts     $stem [tsc]: $(grep -m1 'error TS' "$TMPDIR/tsc_${stem}.log" || head -n1 "$TMPDIR/tsc_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL ts     $stem [codegen]: $(grep -m1 -E 'RangeError|Error:|at ' "$TMPDIR/ts_gen_${stem}.log" || head -n1 "$TMPDIR/ts_gen_${stem}.log")"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi

  # Kotlin
  kt_out="$TMPDIR/gen/kotlin/$stem"
  mkdir -p "$kt_out"
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target kotlin --out-dir "$kt_out" -D runtime-import=boring.runtime -D runtime-emit=. >"$TMPDIR/kt_gen_${stem}.log" 2>&1; then
    kt_files="$(find "$kt_out" -name '*.kt' | sort)"
    if kotlinc -Xallow-kotlin-package $kt_files -d "$TMPDIR/kt_${stem}.jar" >"$TMPDIR/kt_${stem}.log" 2>&1; then
      echo "PASS kotlin $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL kotlin $stem [kotlinc]: $(grep -m1 'error:' "$TMPDIR/kt_${stem}.log" || head -n1 "$TMPDIR/kt_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL kotlin $stem [codegen]: $(grep -m1 -E 'RangeError|Error:|at ' "$TMPDIR/kt_gen_${stem}.log" || head -n1 "$TMPDIR/kt_gen_${stem}.log")"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi

  # Rust
  rs_out="$TMPDIR/gen/rust/$stem"
  mkdir -p "$rs_out"
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target rust --out-dir "$rs_out" -D "package-name=$pkg" >"$TMPDIR/rs_gen_${stem}.log" 2>&1; then
    if cargo check --offline --manifest-path "$rs_out/Cargo.toml" >"$TMPDIR/rs_${stem}.log" 2>&1; then
      echo "PASS rust   $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL rust   $stem [cargo]: $(grep -m1 '^error' "$TMPDIR/rs_${stem}.log" || head -n1 "$TMPDIR/rs_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL rust   $stem [codegen]: $(grep -m1 -E 'RangeError|Error:|at ' "$TMPDIR/rs_gen_${stem}.log" || head -n1 "$TMPDIR/rs_gen_${stem}.log")"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi

  # Swift
  sw_out="$TMPDIR/gen/swift/$stem"
  mkdir -p "$sw_out"
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target swift --out-dir "$sw_out" >"$TMPDIR/sw_gen_${stem}.log" 2>&1; then
    sw_files="$(find "$sw_out" -name '*.swift' | sort)"
    if swiftc -typecheck -swift-version 5 $sw_files >"$TMPDIR/sw_${stem}.log" 2>&1; then
      echo "PASS swift  $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL swift  $stem [swiftc]: $(grep -m1 'error:' "$TMPDIR/sw_${stem}.log" || head -n1 "$TMPDIR/sw_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL swift  $stem [codegen]: $(grep -m1 -E 'RangeError|Error:|at ' "$TMPDIR/sw_gen_${stem}.log" || head -n1 "$TMPDIR/sw_gen_${stem}.log")"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi

  # Dart
  dt_out="$TMPDIR/gen/dart/$stem"
  mkdir -p "$dt_out"
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target dart --out-dir "$dt_out" -D runtime-import=./runtime -D runtime-emit=. >"$TMPDIR/dt_gen_${stem}.log" 2>&1; then
    write_dart_package_config "$dt_out" "$pkg"
    if dart analyze "$dt_out" >"$TMPDIR/dt_${stem}.log" 2>&1; then
      echo "PASS dart   $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL dart   $stem [dart-analyze]: $(grep -m1 'error -' "$TMPDIR/dt_${stem}.log" || tail -n1 "$TMPDIR/dt_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL dart   $stem [codegen]: $(grep -m1 -E 'RangeError|Error:|at ' "$TMPDIR/dt_gen_${stem}.log" || head -n1 "$TMPDIR/dt_gen_${stem}.log")"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
done

echo "=== [4/4] 6-end runtime parity (BeepVM == TS == Kotlin == Rust == Swift == Dart) ==="
PARITY_PASS=0
PARITY_FAIL=0

check_parity_6() {
  local stem="$1"
  local vm_out="$2"
  local ts_out_val="$3"
  local kt_out_val="$4"
  local rs_out_val="$5"
  local sw_out_val="$6"
  local dt_out_val="$7"

  if [ -n "$vm_out" ] \
    && [ "$ts_out_val" = "$vm_out" ] \
    && [ "$kt_out_val" = "$vm_out" ] \
    && [ "$rs_out_val" = "$vm_out" ] \
    && [ "$sw_out_val" = "$vm_out" ] \
    && [ "$dt_out_val" = "$vm_out" ]; then
    echo "PASS parity $stem: VM==TS==KT==RS==SW==DT [$vm_out]"
    PARITY_PASS=$((PARITY_PASS + 1))
  else
    echo "FAIL parity $stem:"
    echo "  VM : $vm_out"
    echo "  TS : $ts_out_val"
    echo "  KT : $kt_out_val"
    echo "  RS : $rs_out_val"
    echo "  SW : $sw_out_val"
    echo "  DT : $dt_out_val"
    PARITY_FAIL=$((PARITY_FAIL + 1))
  fi
}

parse_vm_line() {
  local key="$1"
  grep -m1 "^${key}=" "$TMPDIR/sync.log" | sed "s/^${key}=//"
}

# --- 40-generic-enum-and-grid ---
if [ -f "$TMPDIR/gen/ts/40-generic-enum-and-grid/tw_40_generic_enum_and_grid.ts" ]; then
  VM_40="$(parse_vm_line VM_40)"
  cat > "$TMPDIR/gen/ts/40-generic-enum-and-grid/_parity_40.ts" << 'EOF'
import { OrderStatus, statusLabel, statusDropdownOptions, renderGrid } from "./tw_40_generic_enum_and_grid.ts";
const labels = [OrderStatus.Pending, OrderStatus.Paid, OrderStatus.Shipped, OrderStatus.Cancelled].map(statusLabel).join(",");
const opts = statusDropdownOptions().length;
const grid = renderGrid([OrderStatus.Pending, OrderStatus.Shipped]);
if (grid.length !== 2) throw new Error("renderGrid length mismatch");
console.log(`labels=${labels};opts=${opts}`);
EOF
  TS_40="$(bun "$TMPDIR/gen/ts/40-generic-enum-and-grid/_parity_40.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/40-generic-enum-and-grid/ParityDriver40.kt" << 'EOF'
fun main() {
    val labels = listOf(OrderStatus.Pending, OrderStatus.Paid, OrderStatus.Shipped, OrderStatus.Cancelled).joinToString(",") { statusLabel(it) }
    val opts = statusDropdownOptions().size
    val grid = renderGrid(mutableListOf(OrderStatus.Pending, OrderStatus.Shipped))
    check(grid.size == 2) { "renderGrid length mismatch" }
    println("labels=$labels;opts=$opts")
}
EOF
  KT_40="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/40-generic-enum-and-grid" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_40.jar" >"$TMPDIR/parity/kt_40.log" 2>&1; then
    KT_40="$(java -jar "$TMPDIR/parity/kt_40.jar" 2>&1 | tail -n1)"
  else
    KT_40="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_40.log" || head -n1 "$TMPDIR/parity/kt_40.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_40_crate"
  cp -R "$TMPDIR/gen/rust/40-generic-enum-and-grid/." "$TMPDIR/parity/rs_40_crate/"
  cat >> "$TMPDIR/parity/rs_40_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_40_mod {
    use crate::tw_40_generic_enum_and_grid::{render_grid, status_dropdown_options, status_label, OrderStatus};
    #[test]
    fn run_parity_40() {
        let labels = [OrderStatus::Pending, OrderStatus::Paid, OrderStatus::Shipped, OrderStatus::Cancelled]
            .iter()
            .map(status_label)
            .collect::<Vec<_>>()
            .join(",");
        let opts = status_dropdown_options().len();
        let grid = render_grid(&vec![OrderStatus::Pending, OrderStatus::Shipped]);
        assert_eq!(grid.len(), 2);
        println!("PARITY_OUT:labels={};opts={}", labels, opts);
    }
}
EOF
  RS_40="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_40_crate/Cargo.toml" --lib parity_40_mod::run_parity_40 -- --nocapture >"$TMPDIR/parity/rs_40.log" 2>&1; then
    RS_40="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_40.log" | sed 's/^PARITY_OUT://')"
  else
    RS_40="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_40.log" || head -n1 "$TMPDIR/parity/rs_40.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_40_src"
  cat > "$TMPDIR/parity/sw_40_src/main.swift" << 'EOF'
let labels = [OrderStatus.Pending, OrderStatus.Paid, OrderStatus.Shipped, OrderStatus.Cancelled].map { statusLabel($0) }.joined(separator: ",")
let opts = statusDropdownOptions().count
let grid = renderGrid([OrderStatus.Pending, OrderStatus.Shipped])
precondition(grid.count == 2)
print("labels=\(labels);opts=\(opts)")
EOF
  SW_40="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/40-generic-enum-and-grid" -name '*.swift' | sort) "$TMPDIR/parity/sw_40_src/main.swift" -o "$TMPDIR/parity/sw_40" >"$TMPDIR/parity/sw_40.log" 2>&1; then
    SW_40="$("$TMPDIR/parity/sw_40" 2>&1 | tail -n1)"
  else
    SW_40="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_40.log" || head -n1 "$TMPDIR/parity/sw_40.log")"
  fi

  cat > "$TMPDIR/gen/dart/40-generic-enum-and-grid/parity_40.dart" << 'EOF'
import 'lib/tw_40_generic_enum_and_grid.dart';
void main() {
  final labels = [OrderStatus.Pending, OrderStatus.Paid, OrderStatus.Shipped, OrderStatus.Cancelled].map(statusLabel).join(',');
  final opts = statusDropdownOptions().length;
  final grid = renderGrid([OrderStatus.Pending, OrderStatus.Shipped]);
  if (grid.length != 2) { throw StateError('renderGrid length mismatch'); }
  print('labels=$labels;opts=$opts');
}
EOF
  DT_40="$(dart run "$TMPDIR/gen/dart/40-generic-enum-and-grid/parity_40.dart" 2>&1 | tail -n1)"

  check_parity_6 "40-generic-enum-and-grid" "$VM_40" "$TS_40" "$KT_40" "$RS_40" "$SW_40" "$DT_40"
else
  echo "FAIL parity 40-generic-enum-and-grid [missing TS output]"
  PARITY_FAIL=$((PARITY_FAIL + 1))
fi

# --- 42-tiqian-zero-copy-capability ---
if [ -f "$TMPDIR/gen/ts/42-tiqian-zero-copy-capability/tw_42_tiqian_zero_copy_capability.ts" ]; then
  VM_42="$(parse_vm_line VM_42)"
  cat > "$TMPDIR/gen/ts/42-tiqian-zero-copy-capability/_parity_42.ts" << 'EOF'
import { lookupBreakClass, layoutParagraph } from "./tw_42_tiqian_zero_copy_capability.ts";
const m = { advanceOf: (_g: number) => 5.0 };
const er = layoutParagraph([], [], [], new Float32Array([]), 10, m);
const ok = layoutParagraph([10, 11, 12], [2, 0, 2], [0, 1, 2, 3], new Float32Array([6.0, 5.0, 4.0]), 10, m);
if (!ok.ok || ok.value.runs.length !== 3 || ok.value.glyphCount !== 3) throw new Error("layoutParagraph mismatch");
console.log(`bc=${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(0)},${lookupBreakClass(3)};empty=${er.ok ? "Ok" : "Err"}`);
EOF
  TS_42="$(bun "$TMPDIR/gen/ts/42-tiqian-zero-copy-capability/_parity_42.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/42-tiqian-zero-copy-capability/ParityDriver42.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.BoringResult
fun main() {
    val m = object : FontMetrics { override fun advanceOf(glyphId: Int): Float = 5.0f }
    val er = layoutParagraph(emptyList(), emptyList(), emptyList(), FloatArray(0), 10.0f, m)
    val ok = layoutParagraph(listOf(10, 11, 12), listOf(2, 0, 2), listOf(0, 1, 2, 3), floatArrayOf(6.0f, 5.0f, 4.0f), 10.0f, m)
    check(ok is BoringResult.Ok && ok.value.runs.size == 3 && ok.value.glyphCount == 3) { "layoutParagraph mismatch" }
    val emptyTag = if (er is BoringResult.Err) "Err" else "Ok"
    println("bc=${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(0)},${lookupBreakClass(3)};empty=$emptyTag")
}
EOF
  KT_42="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/42-tiqian-zero-copy-capability" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_42.jar" >"$TMPDIR/parity/kt_42.log" 2>&1; then
    KT_42="$(java -jar "$TMPDIR/parity/kt_42.jar" 2>&1 | tail -n1)"
  else
    KT_42="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_42.log" || head -n1 "$TMPDIR/parity/kt_42.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_42_crate"
  cp -R "$TMPDIR/gen/rust/42-tiqian-zero-copy-capability/." "$TMPDIR/parity/rs_42_crate/"
  cat >> "$TMPDIR/parity/rs_42_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_42_mod {
    use crate::tw_42_tiqian_zero_copy_capability::{layout_paragraph, lookup_break_class, FontMetrics};
    struct M;
    impl FontMetrics for M {
        fn __as_any(&self) -> &dyn std::any::Any where Self: 'static { self }
        fn advance_of(&self, _glyph_id: i32) -> f32 { 5.0 }
    }
    #[test]
    fn run_parity_42() {
        let m = std::rc::Rc::new(std::cell::RefCell::new(M));
        let er = layout_paragraph(&vec![], &vec![], &vec![], &vec![], 10.0, m.clone());
        let ok = layout_paragraph(&vec![10, 11, 12], &vec![2, 0, 2], &vec![0, 1, 2, 3], &vec![6.0, 5.0, 4.0], 10.0, m);
        let ok_val = match ok { Ok(v) => v, Err(_) => panic!("expected Ok") };
        assert_eq!(ok_val.runs.len(), 3);
        assert_eq!(ok_val.glyph_count, 3);
        let empty_tag = if er.is_err() { "Err" } else { "Ok" };
        println!("PARITY_OUT:bc={},{},{},{};empty={}", lookup_break_class(1), lookup_break_class(-1), lookup_break_class(0), lookup_break_class(3), empty_tag);
    }
}
EOF
  RS_42="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_42_crate/Cargo.toml" --lib parity_42_mod::run_parity_42 -- --nocapture >"$TMPDIR/parity/rs_42.log" 2>&1; then
    RS_42="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_42.log" | sed 's/^PARITY_OUT://')"
  else
    RS_42="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_42.log" || head -n1 "$TMPDIR/parity/rs_42.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_42_src"
  cat > "$TMPDIR/parity/sw_42_src/main.swift" << 'EOF'
struct ParityMetrics: FontMetrics { func advanceOf(_ glyphId: Int32) -> Float { return 5.0 } }
let m = ParityMetrics()
let er = layoutParagraph([], [], [], [], 10, m)
let ok = layoutParagraph([10, 11, 12], [2, 0, 2], [0, 1, 2, 3], [6.0, 5.0, 4.0], 10, m)
switch ok {
case .ok(let v): precondition(v.runs.count == 3 && v.glyphCount == 3)
case .err(_): preconditionFailure("expected ok")
}
let emptyTag: String
switch er { case .err(_): emptyTag = "Err"; case .ok(_): emptyTag = "Ok" }
print("bc=\(lookupBreakClass(1)),\(lookupBreakClass(-1)),\(lookupBreakClass(0)),\(lookupBreakClass(3));empty=\(emptyTag)")
EOF
  SW_42="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/42-tiqian-zero-copy-capability" -name '*.swift' | sort) "$TMPDIR/parity/sw_42_src/main.swift" -o "$TMPDIR/parity/sw_42" >"$TMPDIR/parity/sw_42.log" 2>&1; then
    SW_42="$("$TMPDIR/parity/sw_42" 2>&1 | tail -n1)"
  else
    SW_42="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_42.log" || head -n1 "$TMPDIR/parity/sw_42.log")"
  fi

  cat > "$TMPDIR/gen/dart/42-tiqian-zero-copy-capability/parity_42.dart" << 'EOF'
import 'dart:typed_data';
import 'lib/runtime.dart' as runtime;
import 'lib/tw_42_tiqian_zero_copy_capability.dart';
import 'lib/__beep_builtins__.dart';
class _M implements FontMetrics { @override double advanceOf(int glyphId) => 5.0; }
void main() {
  final m = _M();
  final er = layoutParagraph(Int32List(0), Int32List(0), Int32List(0), Float32List(0), 10, m);
  final ok = layoutParagraph(Int32List.fromList([10, 11, 12]), Int32List.fromList([2, 0, 2]), Int32List.fromList([0, 1, 2, 3]), Float32List.fromList([6.0, 5.0, 4.0]), 10, m);
  if (ok is! runtime.BoringOk<ParagraphResult, LayoutErr> || ok.value.runs.length != 3 || ok.value.glyphCount != 3) {
    throw StateError('layoutParagraph mismatch');
  }
  final emptyTag = er is runtime.BoringErr ? 'Err' : 'Ok';
  print('bc=${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(0)},${lookupBreakClass(3)};empty=$emptyTag');
}
EOF
  DT_42="$(dart run "$TMPDIR/gen/dart/42-tiqian-zero-copy-capability/parity_42.dart" 2>&1 | tail -n1)"

  check_parity_6 "42-tiqian-zero-copy-capability" "$VM_42" "$TS_42" "$KT_42" "$RS_42" "$SW_42" "$DT_42"
else
  echo "FAIL parity 42-tiqian-zero-copy-capability [missing TS output]"
  PARITY_FAIL=$((PARITY_FAIL + 1))
fi

# --- 43-ledger-settlement ---
if [ -f "$TMPDIR/gen/ts/43-ledger-settlement/tw_43_ledger_settlement.ts" ]; then
  VM_43="$(parse_vm_line VM_43)"
  cat > "$TMPDIR/gen/ts/43-ledger-settlement/_parity_43.ts" << 'EOF'
import { safeSplitQuota, centsToDecimal } from "./tw_43_ledger_settlement.ts";
const sp = safeSplitQuota(100, 4);
const d0 = safeSplitQuota(100, 0);
const dec = centsToDecimal(12345).toString();
console.log(`split=${sp.ok ? sp.value : "Err"};div0=${d0.ok ? "Ok" : "Err"};dec=${dec}`);
EOF
  TS_43="$(bun "$TMPDIR/gen/ts/43-ledger-settlement/_parity_43.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/43-ledger-settlement/ParityDriver43.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.BoringResult
fun main() {
    val sp = safeSplitQuota(100, 4)
    val d0 = safeSplitQuota(100, 0)
    val dec = centsToDecimal(12345).toString()
    val spS = if (sp is BoringResult.Ok) sp.value.toString() else "Err"
    val d0S = if (d0 is BoringResult.Err) "Err" else "Ok"
    println("split=$spS;div0=$d0S;dec=$dec")
}
EOF
  KT_43="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/43-ledger-settlement" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_43.jar" >"$TMPDIR/parity/kt_43.log" 2>&1; then
    KT_43="$(java -jar "$TMPDIR/parity/kt_43.jar" 2>&1 | tail -n1)"
  else
    KT_43="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_43.log" || head -n1 "$TMPDIR/parity/kt_43.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_43_crate"
  cp -R "$TMPDIR/gen/rust/43-ledger-settlement/." "$TMPDIR/parity/rs_43_crate/"
  cat >> "$TMPDIR/parity/rs_43_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_43_mod {
    use crate::tw_43_ledger_settlement::{cents_to_decimal, safe_split_quota};
    #[test]
    fn run_parity_43() {
        let sp = safe_split_quota(100, 4);
        let d0 = safe_split_quota(100, 0);
        let dec = cents_to_decimal(12345).to_string();
        let sp_s = match sp { Ok(v) => v.to_string(), Err(_) => "Err".to_string() };
        let d0_s = if d0.is_err() { "Err" } else { "Ok" };
        println!("PARITY_OUT:split={};div0={};dec={}", sp_s, d0_s, dec);
    }
}
EOF
  RS_43="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_43_crate/Cargo.toml" --lib parity_43_mod::run_parity_43 -- --nocapture >"$TMPDIR/parity/rs_43.log" 2>&1; then
    RS_43="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_43.log" | sed 's/^PARITY_OUT://')"
  else
    RS_43="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_43.log" || head -n1 "$TMPDIR/parity/rs_43.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_43_src"
  cat > "$TMPDIR/parity/sw_43_src/main.swift" << 'EOF'
let sp = safeSplitQuota(100, 4)
let d0 = safeSplitQuota(100, 0)
let dec = centsToDecimal(12345).description
let spS: String; switch sp { case .ok(let v): spS = "\(v)"; case .err(_): spS = "Err" }
let d0S: String; switch d0 { case .err(_): d0S = "Err"; case .ok(_): d0S = "Ok" }
print("split=\(spS);div0=\(d0S);dec=\(dec)")
EOF
  SW_43="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/43-ledger-settlement" -name '*.swift' | sort) "$TMPDIR/parity/sw_43_src/main.swift" -o "$TMPDIR/parity/sw_43" >"$TMPDIR/parity/sw_43.log" 2>&1; then
    SW_43="$("$TMPDIR/parity/sw_43" 2>&1 | tail -n1)"
  else
    SW_43="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_43.log" || head -n1 "$TMPDIR/parity/sw_43.log")"
  fi

  cat > "$TMPDIR/gen/dart/43-ledger-settlement/parity_43.dart" << 'EOF'
import 'lib/runtime.dart' as runtime;
import 'lib/tw_43_ledger_settlement.dart';
import 'lib/__beep_builtins__.dart';
void main() {
  final sp = safeSplitQuota(100, 4);
  final d0 = safeSplitQuota(100, 0);
  final dec = centsToDecimal(12345).toString();
  final spS = sp is runtime.BoringOk<int, SettlementErr> ? sp.value.toString() : 'Err';
  final d0S = d0 is runtime.BoringErr ? 'Err' : 'Ok';
  print('split=$spS;div0=$d0S;dec=$dec');
}
EOF
  DT_43="$(dart run "$TMPDIR/gen/dart/43-ledger-settlement/parity_43.dart" 2>&1 | tail -n1)"

  check_parity_6 "43-ledger-settlement" "$VM_43" "$TS_43" "$KT_43" "$RS_43" "$SW_43" "$DT_43"
else
  echo "FAIL parity 43-ledger-settlement [missing TS output]"
  PARITY_FAIL=$((PARITY_FAIL + 1))
fi

# --- 44-generic-projection-export ---
if [ -f "$TMPDIR/gen/ts/44-generic-projection-export/tw_44_generic_projection_export.ts" ]; then
  VM_44="$(parse_vm_line VM_44)"
  cat > "$TMPDIR/gen/ts/44-generic-projection-export/_parity_44.ts" << 'EOF'
import { escapeJsonString } from "./tw_44_generic_projection_export.ts";
console.log(escapeJsonString("a\"b\\c"));
EOF
  TS_44="$(bun "$TMPDIR/gen/ts/44-generic-projection-export/_parity_44.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/44-generic-projection-export/ParityDriver44.kt" << 'EOF'
fun main() {
    println(escapeJsonString("a\"b\\c"))
}
EOF
  KT_44="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/44-generic-projection-export" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_44.jar" >"$TMPDIR/parity/kt_44.log" 2>&1; then
    KT_44="$(java -jar "$TMPDIR/parity/kt_44.jar" 2>&1 | tail -n1)"
  else
    KT_44="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_44.log" || head -n1 "$TMPDIR/parity/kt_44.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_44_crate"
  cp -R "$TMPDIR/gen/rust/44-generic-projection-export/." "$TMPDIR/parity/rs_44_crate/"
  cat >> "$TMPDIR/parity/rs_44_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_44_mod {
    use crate::tw_44_generic_projection_export::escape_json_string;
    #[test]
    fn run_parity_44() {
        println!("PARITY_OUT:{}", escape_json_string("a\"b\\c"));
    }
}
EOF
  RS_44="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_44_crate/Cargo.toml" --lib parity_44_mod::run_parity_44 -- --nocapture >"$TMPDIR/parity/rs_44.log" 2>&1; then
    RS_44="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_44.log" | sed 's/^PARITY_OUT://')"
  else
    RS_44="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_44.log" || head -n1 "$TMPDIR/parity/rs_44.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_44_src"
  cat > "$TMPDIR/parity/sw_44_src/main.swift" << 'EOF'
print(escapeJsonString("a\"b\\c"))
EOF
  SW_44="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/44-generic-projection-export" -name '*.swift' | sort) "$TMPDIR/parity/sw_44_src/main.swift" -o "$TMPDIR/parity/sw_44" >"$TMPDIR/parity/sw_44.log" 2>&1; then
    SW_44="$("$TMPDIR/parity/sw_44" 2>&1 | tail -n1)"
  else
    SW_44="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_44.log" || head -n1 "$TMPDIR/parity/sw_44.log")"
  fi

  cat > "$TMPDIR/gen/dart/44-generic-projection-export/parity_44.dart" << 'EOF'
import 'lib/tw_44_generic_projection_export.dart';
void main() {
  print(escapeJsonString('a"b\\c'));
}
EOF
  DT_44="$(dart run "$TMPDIR/gen/dart/44-generic-projection-export/parity_44.dart" 2>&1 | tail -n1)"

  check_parity_6 "44-generic-projection-export" "$VM_44" "$TS_44" "$KT_44" "$RS_44" "$SW_44" "$DT_44"
else
  echo "FAIL parity 44-generic-projection-export [missing TS output]"
  PARITY_FAIL=$((PARITY_FAIL + 1))
fi

# --- 47-plugin-host-bbc-loader ---
if [ -f "$TMPDIR/gen/ts/47-plugin-host-bbc-loader/tw_47_plugin_host_bbc_loader.ts" ]; then
  VM_47="$(parse_vm_line VM_47)"
  cat > "$TMPDIR/gen/ts/47-plugin-host-bbc-loader/_parity_47.ts" << 'EOF'
import "./beep_builtins.ts";
import { isAligned4, parseBbcIndex } from "./tw_47_plugin_host_bbc_loader.ts";
const valid = new Uint8Array(72);
valid[0] = 0x42; valid[1] = 0x42; valid[2] = 0x42; valid[3] = 0x43;
valid[4] = 1; valid[8] = 3;
valid[12] = 1; valid[16] = 60; valid[20] = 4;
valid[28] = 2; valid[32] = 64; valid[36] = 4;
valid[44] = 3; valid[48] = 68; valid[52] = 4;
const bad = new Uint8Array(32);
const pv = parseBbcIndex(valid);
const pb = parseBbcIndex(bad);
console.log(`valid=${pv.ok ? "Ok" : "Err"};bad=${pb.ok ? "Ok" : "Err"};align=${isAligned4(16)},${isAligned4(18)}`);
EOF
  TS_47="$(bun "$TMPDIR/gen/ts/47-plugin-host-bbc-loader/_parity_47.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/47-plugin-host-bbc-loader/ParityDriver47.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.BoringResult
fun main() {
    val valid = ByteArray(72)
    valid[0] = 0x42; valid[1] = 0x42; valid[2] = 0x42; valid[3] = 0x43
    valid[4] = 1; valid[8] = 3
    valid[12] = 1; valid[16] = 60; valid[20] = 4
    valid[28] = 2; valid[32] = 64; valid[36] = 4
    valid[44] = 3; valid[48] = 68; valid[52] = 4
    val bad = ByteArray(32)
    val pv = parseBbcIndex(valid)
    val pb = parseBbcIndex(bad)
    val pvS = if (pv is BoringResult.Ok) "Ok" else "Err"
    val pbS = if (pb is BoringResult.Ok) "Ok" else "Err"
    println("valid=$pvS;bad=$pbS;align=${isAligned4(16)},${isAligned4(18)}")
}
EOF
  KT_47="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/47-plugin-host-bbc-loader" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_47.jar" >"$TMPDIR/parity/kt_47.log" 2>&1; then
    KT_47="$(java -jar "$TMPDIR/parity/kt_47.jar" 2>&1 | tail -n1)"
  else
    KT_47="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_47.log" || head -n1 "$TMPDIR/parity/kt_47.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_47_crate"
  cp -R "$TMPDIR/gen/rust/47-plugin-host-bbc-loader/." "$TMPDIR/parity/rs_47_crate/"
  cat >> "$TMPDIR/parity/rs_47_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_47_mod {
    use crate::tw_47_plugin_host_bbc_loader::{is_aligned4, parse_bbc_index};
    #[test]
    fn run_parity_47() {
        let mut valid = vec![0u8; 72];
        valid[0] = 0x42; valid[1] = 0x42; valid[2] = 0x42; valid[3] = 0x43;
        valid[4] = 1; valid[8] = 3;
        valid[12] = 1; valid[16] = 60; valid[20] = 4;
        valid[28] = 2; valid[32] = 64; valid[36] = 4;
        valid[44] = 3; valid[48] = 68; valid[52] = 4;
        let bad = vec![0u8; 32];
        let pv = if parse_bbc_index(&valid).is_ok() { "Ok" } else { "Err" };
        let pb = if parse_bbc_index(&bad).is_ok() { "Ok" } else { "Err" };
        println!("PARITY_OUT:valid={};bad={};align={},{}", pv, pb, is_aligned4(16), is_aligned4(18));
    }
}
EOF
  RS_47="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_47_crate/Cargo.toml" --lib parity_47_mod::run_parity_47 -- --nocapture >"$TMPDIR/parity/rs_47.log" 2>&1; then
    RS_47="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_47.log" | sed 's/^PARITY_OUT://')"
  else
    RS_47="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_47.log" || head -n1 "$TMPDIR/parity/rs_47.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_47_src"
  cat > "$TMPDIR/parity/sw_47_src/main.swift" << 'EOF'
var valid = [UInt8](repeating: 0, count: 72)
valid[0] = 0x42; valid[1] = 0x42; valid[2] = 0x42; valid[3] = 0x43
valid[4] = 1; valid[8] = 3
valid[12] = 1; valid[16] = 60; valid[20] = 4
valid[28] = 2; valid[32] = 64; valid[36] = 4
valid[44] = 3; valid[48] = 68; valid[52] = 4
let bad = [UInt8](repeating: 0, count: 32)
let pv = parseBbcIndex(valid)
let pb = parseBbcIndex(bad)
let pvS: String; switch pv { case .ok(_): pvS = "Ok"; case .err(_): pvS = "Err" }
let pbS: String; switch pb { case .ok(_): pbS = "Ok"; case .err(_): pbS = "Err" }
print("valid=\(pvS);bad=\(pbS);align=\(isAligned4(16)),\(isAligned4(18))")
EOF
  SW_47="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/47-plugin-host-bbc-loader" -name '*.swift' | sort) "$TMPDIR/parity/sw_47_src/main.swift" -o "$TMPDIR/parity/sw_47" >"$TMPDIR/parity/sw_47.log" 2>&1; then
    SW_47="$("$TMPDIR/parity/sw_47" 2>&1 | tail -n1)"
  else
    SW_47="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_47.log" || head -n1 "$TMPDIR/parity/sw_47.log")"
  fi

  cat > "$TMPDIR/gen/dart/47-plugin-host-bbc-loader/parity_47.dart" << 'EOF'
import 'dart:typed_data';
import 'lib/runtime.dart' as runtime;
import 'lib/tw_47_plugin_host_bbc_loader.dart';
import 'lib/__beep_builtins__.dart';
void main() {
  final valid = Uint8List(72);
  valid[0] = 0x42; valid[1] = 0x42; valid[2] = 0x42; valid[3] = 0x43;
  valid[4] = 1; valid[8] = 3;
  valid[12] = 1; valid[16] = 60; valid[20] = 4;
  valid[28] = 2; valid[32] = 64; valid[36] = 4;
  valid[44] = 3; valid[48] = 68; valid[52] = 4;
  final bad = Uint8List(32);
  final pv = parseBbcIndex(valid);
  final pb = parseBbcIndex(bad);
  final pvS = pv is runtime.BoringOk ? 'Ok' : 'Err';
  final pbS = pb is runtime.BoringOk ? 'Ok' : 'Err';
  print('valid=$pvS;bad=$pbS;align=${isAligned4(16)},${isAligned4(18)}');
}
EOF
  DT_47="$(dart run "$TMPDIR/gen/dart/47-plugin-host-bbc-loader/parity_47.dart" 2>&1 | tail -n1)"

  check_parity_6 "47-plugin-host-bbc-loader" "$VM_47" "$TS_47" "$KT_47" "$RS_47" "$SW_47" "$DT_47"
else
  echo "FAIL parity 47-plugin-host-bbc-loader [missing TS output]"
  PARITY_FAIL=$((PARITY_FAIL + 1))
fi

# --- 48 (router and orm) ---
if [ -f "$TMPDIR/gen/ts/48-type-level-router-and-orm/tw_48_type_level_router_and_orm.ts" ]; then
  VM_48="$(parse_vm_line VM_48)"
  cat > "$TMPDIR/gen/ts/48-type-level-router-and-orm/_parity_48.ts" << 'EOF'
import { requireSafeMethod, parseUserOrderParams } from "./tw_48_type_level_router_and_orm.ts";
const g = requireSafeMethod("GET");
const d = requireSafeMethod("DELETE");
const ok = parseUserOrderParams("/users/u42/orders/o99");
const em = parseUserOrderParams("/users//orders/o99");
const bd = parseUserOrderParams("/items/u42/orders/o99");
console.log(`get=${g.ok ? "Ok" : "Err"};del=${d.ok ? "Ok" : "Err"};ok=${ok.ok ? "Ok" : "Err"};empty=${em.ok ? "Ok" : "Err"};bad=${bd.ok ? "Ok" : "Err"}`);
EOF
  TS_48="$(bun "$TMPDIR/gen/ts/48-type-level-router-and-orm/_parity_48.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/48-type-level-router-and-orm/ParityDriver48.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.BoringResult
fun main() {
    val g = if (requireSafeMethod("GET") is BoringResult.Ok) "Ok" else "Err"
    val d = if (requireSafeMethod("DELETE") is BoringResult.Ok) "Ok" else "Err"
    val ok = if (parseUserOrderParams("/users/u42/orders/o99") is BoringResult.Ok) "Ok" else "Err"
    val em = if (parseUserOrderParams("/users//orders/o99") is BoringResult.Ok) "Ok" else "Err"
    val bd = if (parseUserOrderParams("/items/u42/orders/o99") is BoringResult.Ok) "Ok" else "Err"
    println("get=$g;del=$d;ok=$ok;empty=$em;bad=$bd")
}
EOF
  KT_48="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/48-type-level-router-and-orm" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_48.jar" >"$TMPDIR/parity/kt_48.log" 2>&1; then
    KT_48="$(java -jar "$TMPDIR/parity/kt_48.jar" 2>&1 | tail -n1)"
  else
    KT_48="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_48.log" || head -n1 "$TMPDIR/parity/kt_48.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_48_crate"
  cp -R "$TMPDIR/gen/rust/48-type-level-router-and-orm/." "$TMPDIR/parity/rs_48_crate/"
  cat >> "$TMPDIR/parity/rs_48_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_48_mod {
    use crate::tw_48_type_level_router_and_orm::{parse_user_order_params, require_safe_method};
    #[test]
    fn run_parity_48() {
        let g = if require_safe_method("GET".to_string()).is_ok() { "Ok" } else { "Err" };
        let d = if require_safe_method("DELETE".to_string()).is_ok() { "Ok" } else { "Err" };
        let ok = if parse_user_order_params("/users/u42/orders/o99").is_ok() { "Ok" } else { "Err" };
        let em = if parse_user_order_params("/users//orders/o99").is_ok() { "Ok" } else { "Err" };
        let bd = if parse_user_order_params("/items/u42/orders/o99").is_ok() { "Ok" } else { "Err" };
        println!("PARITY_OUT:get={};del={};ok={};empty={};bad={}", g, d, ok, em, bd);
    }
}
EOF
  RS_48="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_48_crate/Cargo.toml" --lib parity_48_mod::run_parity_48 -- --nocapture >"$TMPDIR/parity/rs_48.log" 2>&1; then
    RS_48="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_48.log" | sed 's/^PARITY_OUT://')"
  else
    RS_48="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_48.log" || head -n1 "$TMPDIR/parity/rs_48.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_48_src"
  cat > "$TMPDIR/parity/sw_48_src/main.swift" << 'EOF'
func tag<T, E>(_ r: BeepResult<T, E>) -> String {
    switch r { case .ok(_): return "Ok"; case .err(_): return "Err" }
}
print("get=\(tag(requireSafeMethod("GET")));del=\(tag(requireSafeMethod("DELETE")));ok=\(tag(parseUserOrderParams("/users/u42/orders/o99")));empty=\(tag(parseUserOrderParams("/users//orders/o99")));bad=\(tag(parseUserOrderParams("/items/u42/orders/o99")))")
EOF
  SW_48="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/48-type-level-router-and-orm" -name '*.swift' | sort) "$TMPDIR/parity/sw_48_src/main.swift" -o "$TMPDIR/parity/sw_48" >"$TMPDIR/parity/sw_48.log" 2>&1; then
    SW_48="$("$TMPDIR/parity/sw_48" 2>&1 | tail -n1)"
  else
    SW_48="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_48.log" || head -n1 "$TMPDIR/parity/sw_48.log")"
  fi

  cat > "$TMPDIR/gen/dart/48-type-level-router-and-orm/parity_48.dart" << 'EOF'
import 'lib/runtime.dart' as runtime;
import 'lib/tw_48_type_level_router_and_orm.dart';
import 'lib/__beep_builtins__.dart';
void main() {
  String t(Object r) => r is runtime.BoringOk ? 'Ok' : 'Err';
  print('get=${t(requireSafeMethod('GET'))};del=${t(requireSafeMethod('DELETE'))};ok=${t(parseUserOrderParams('/users/u42/orders/o99'))};empty=${t(parseUserOrderParams('/users//orders/o99'))};bad=${t(parseUserOrderParams('/items/u42/orders/o99'))}');
}
EOF
  DT_48="$(dart run "$TMPDIR/gen/dart/48-type-level-router-and-orm/parity_48.dart" 2>&1 | tail -n1)"

  check_parity_6 "48-type-level-router-and-orm" "$VM_48" "$TS_48" "$KT_48" "$RS_48" "$SW_48" "$DT_48"
else
  echo "FAIL parity 48-type-level-router-and-orm [missing TS output]"
  PARITY_FAIL=$((PARITY_FAIL + 1))
fi

echo "SKIP parity 37-type-vm-prebake (fns=0, compile/decode only)"
echo "PARITY SUMMARY: pass=$PARITY_PASS fail=$PARITY_FAIL"
echo "MATRIX SUMMARY: pass=$PASS_COUNT fail=$FAIL_COUNT total=$((PASS_COUNT + FAIL_COUNT)) sync_exit=$SYNC_EXIT parity_pass=$PARITY_PASS parity_fail=$PARITY_FAIL"
if [ "$SYNC_EXIT" -ne 0 ] || [ "$FAIL_COUNT" -ne 0 ] || [ "$PARITY_FAIL" -ne 0 ]; then
  exit 1
fi

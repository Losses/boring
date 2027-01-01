#!/usr/bin/env bash
set -euo pipefail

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
  if [ -z "${HOME:-}" ]; then
    echo "ERROR: HOME is not set and FIXNUM_DIR is empty" >&2
    exit 1
  fi
  PUB_DEV_DIR="${HOME}/.pub-cache/hosted/pub.dev"
  if [ -d "$PUB_DEV_DIR" ]; then
    FIXNUM_DIR="$(find "$PUB_DEV_DIR" -maxdepth 1 -type d -name 'fixnum-*' | sort -V | tail -n 1)"
  fi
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
SYNC_EXIT=0
bun "$TMPDIR/run_sync.ts" --emit-bir-dir "$TMPDIR/bir" > "$TMPDIR/sync.log" 2>&1 || SYNC_EXIT=$?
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
    sw_files="$(find "$sw_out" -name '*.swift' ! -name 'Package.swift' | sort)"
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
PASSED_PARITY_STEMS=""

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
    PASSED_PARITY_STEMS="${PASSED_PARITY_STEMS} ${stem}"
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
  local line=""
  if line="$(grep -m1 "^${key}=" "$TMPDIR/sync.log")"; then
    printf '%s\n' "${line#${key}=}"
  else
    printf '\n'
  fi
}

# --- 40-generic-enum-and-grid ---
if [ -f "$TMPDIR/gen/ts/40-generic-enum-and-grid/tw_40_generic_enum_and_grid.ts" ]; then
  VM_40="$(parse_vm_line VM_40)"
  cat > "$TMPDIR/gen/ts/40-generic-enum-and-grid/_parity_40.ts" << 'EOF'
import { OrderStatus, statusLabel, statusDropdownOptions } from "./tw_40_generic_enum_and_grid.ts";
const labels = [OrderStatus.Pending, OrderStatus.Paid, OrderStatus.Shipped, OrderStatus.Cancelled].map(statusLabel).join(",");
const opts = statusDropdownOptions().length;
console.log(`labels=${labels};opts=${opts}`);
EOF
  TS_40="$(bun "$TMPDIR/gen/ts/40-generic-enum-and-grid/_parity_40.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/40-generic-enum-and-grid/ParityDriver40.kt" << 'EOF'
fun main() {
    val labels = listOf(OrderStatus.Pending, OrderStatus.Paid, OrderStatus.Shipped, OrderStatus.Cancelled).joinToString(",") { statusLabel(it) }
    val opts = statusDropdownOptions().size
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
    use crate::tw_40_generic_enum_and_grid::{status_dropdown_options, status_label, OrderStatus};
    #[test]
    fn run_parity_40() {
        let labels = [OrderStatus::Pending, OrderStatus::Paid, OrderStatus::Shipped, OrderStatus::Cancelled]
            .iter()
            .map(status_label)
            .collect::<Vec<_>>()
            .join(",");
        let opts = status_dropdown_options().len();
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
print("labels=\(labels);opts=\(opts)")
EOF
  SW_40="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/40-generic-enum-and-grid" -name '*.swift' ! -name 'Package.swift' | sort) "$TMPDIR/parity/sw_40_src/main.swift" -o "$TMPDIR/parity/sw_40" >"$TMPDIR/parity/sw_40.log" 2>&1; then
    SW_40="$("$TMPDIR/parity/sw_40" 2>&1 | tail -n1)"
  else
    SW_40="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_40.log" || head -n1 "$TMPDIR/parity/sw_40.log")"
  fi

  cat > "$TMPDIR/gen/dart/40-generic-enum-and-grid/parity_40.dart" << 'EOF'
import 'lib/tw_40_generic_enum_and_grid.dart';
void main() {
  final labels = [OrderStatus.Pending, OrderStatus.Paid, OrderStatus.Shipped, OrderStatus.Cancelled].map(statusLabel).join(',');
  final opts = statusDropdownOptions().length;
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
import { lookupBreakClass, layoutParagraph, buildTransferBuffer } from "./tw_42_tiqian_zero_copy_capability.ts";
const m = { advanceOf: (_g: number) => 5.0 };
const er = layoutParagraph([], [], [], new Float32Array([]), 10, m);
const ok = layoutParagraph([10, 11, 12], [2, 0, 2], [0, 1, 2, 3], new Float32Array([6.0, 5.0, 4.0]), 10, m);
if (!ok.ok || ok.value.runs.length !== 3 || ok.value.glyphCount !== 3) throw new Error("layoutParagraph mismatch");
const xfer = buildTransferBuffer(new Uint8Array([1, 2, 3, 4]), 10);
console.log(`bc=${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(0)},${lookupBreakClass(3)};empty=${er.ok ? "Ok" : "Err"};xfer=${xfer.length}`);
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
    val xfer = buildTransferBuffer(Buffer(byteArrayOf(1, 2, 3, 4)), 10)
    val emptyTag = if (er is BoringResult.Err) "Err" else "Ok"
    println("bc=${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(0)},${lookupBreakClass(3)};empty=$emptyTag;xfer=${xfer.length}")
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
    use crate::beep_builtins::Buffer;
    use crate::tw_42_tiqian_zero_copy_capability::{build_transfer_buffer, layout_paragraph, lookup_break_class, FontMetrics};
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
        let xfer = build_transfer_buffer(Buffer { data: vec![1, 2, 3, 4] }, 10);
        let empty_tag = if er.is_err() { "Err" } else { "Ok" };
        println!("PARITY_OUT:bc={},{},{},{};empty={};xfer={}", lookup_break_class(1), lookup_break_class(-1), lookup_break_class(0), lookup_break_class(3), empty_tag, xfer.data.len());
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
let xfer = buildTransferBuffer(Buffer([1, 2, 3, 4]), 10)
let emptyTag: String
switch er { case .err(_): emptyTag = "Err"; case .ok(_): emptyTag = "Ok" }
print("bc=\(lookupBreakClass(1)),\(lookupBreakClass(-1)),\(lookupBreakClass(0)),\(lookupBreakClass(3));empty=\(emptyTag);xfer=\(xfer.length)")
EOF
  SW_42="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/42-tiqian-zero-copy-capability" -name '*.swift' ! -name 'Package.swift' | sort) "$TMPDIR/parity/sw_42_src/main.swift" -o "$TMPDIR/parity/sw_42" >"$TMPDIR/parity/sw_42.log" 2>&1; then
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
  final xfer = buildTransferBuffer(Buffer([1, 2, 3, 4]), 10);
  final emptyTag = er is runtime.BoringErr ? 'Err' : 'Ok';
  print('bc=${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(0)},${lookupBreakClass(3)};empty=$emptyTag;xfer=${xfer.length}');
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
import { Decimal128 } from "./__beep_builtins__.ts";
import { safeSplitQuota, centsToDecimal, rawScale, LedgerEntry, OrderRequest, DEFAULT_TAX_RATE, settleLineExact, aggregateBuckets, validateSingle, validateBatchCollectAll, computeOrderWindow, settleOrderHot, settleBatch, runSettlementReport } from "./tw_43_ledger_settlement.ts";
const sp = safeSplitQuota(100, 4);
const d0 = safeSplitQuota(100, 0);
const dec = centsToDecimal(12345).toString();
const raw = rawScale(6, 7);
const e1 = new LedgerEntry("a1", "CAD", Decimal128.fromString("10.00"), "n1", "t1");
const e2 = new LedgerEntry("a1", "CAD", Decimal128.fromString("10.00"), "n2", "t2");
const e3 = new LedgerEntry("a2", "CAD", Decimal128.fromString("20.00"), "n3", "t3");
const sl = settleLineExact(e1, DEFAULT_TAX_RATE, 2);
const slBad = settleLineExact(e1, DEFAULT_TAX_RATE, 0);
const ag = aggregateBuckets([e1, e2, e3]);
const v1 = validateSingle(e1);
const vAll = validateBatchCollectAll([e1, e2, e3]);
const req = new OrderRequest(3, 500, 200, 1, 2, 23, 10);
const win = computeOrderWindow(req);
const hot = settleOrderHot(req, "a1");
const bat = settleBatch([e1, e2, e3], req);
const rep = runSettlementReport([e1, e2, e3], req);
const slS = sl.ok ? `${sl.value.net}` : "Err";
const slBadS = slBad.ok ? "Ok" : "Err";
const agS = ag.ok ? `${ag.value.settledCount},${ag.value.totalNet}` : "Err";
const v1S = v1.ok ? `${v1.value.net}` : "Err";
const vAllS = vAll.map(r => r.ok ? "Ok" : "Err").join(",");
const winS = win.ok ? `${win.value.pageCount},${win.value.remainder},${win.value.netCents},${win.value.perPartCents},${win.value.signedAdj}` : "Err";
const hotS = hot.ok ? `${hot.value.net}` : "Err";
const batS = bat.ok ? `${bat.value.settledCount},${bat.value.totalNet}` : "Err";
console.log(`split=${sp.ok ? sp.value : "Err"};div0=${d0.ok ? "Ok" : "Err"};dec=${dec};raw=${raw};sl=${slS};slBad=${slBadS};agg=${agS};v1=${v1S};vAll=${vAllS};win=${winS};hot=${hotS};bat=${batS};rep=${rep}`);
EOF
  TS_43="$(bun "$TMPDIR/gen/ts/43-ledger-settlement/_parity_43.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/43-ledger-settlement/ParityDriver43.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.BoringResult
fun main() {
    val sp = safeSplitQuota(100, 4)
    val d0 = safeSplitQuota(100, 0)
    val dec = centsToDecimal(12345).toString()
    val raw = rawScale(6, 7)
    val e1 = LedgerEntry("a1", "CAD", Decimal128.fromString("10.00"), "n1", "t1")
    val e2 = LedgerEntry("a1", "CAD", Decimal128.fromString("10.00"), "n2", "t2")
    val e3 = LedgerEntry("a2", "CAD", Decimal128.fromString("20.00"), "n3", "t3")
    val sl = settleLineExact(e1, DEFAULT_TAX_RATE, 2)
    val slBad = settleLineExact(e1, DEFAULT_TAX_RATE, 0)
    val ag = aggregateBuckets(mutableListOf(e1, e2, e3))
    val v1 = validateSingle(e1)
    val vAll = validateBatchCollectAll(mutableListOf(e1, e2, e3))
    val req = OrderRequest(3, 500, 200, 1, 2, 23, 10)
    val win = computeOrderWindow(req)
    val hot = settleOrderHot(req, "a1")
    val bat = settleBatch(mutableListOf(e1, e2, e3), req)
    val rep = runSettlementReport(mutableListOf(e1, e2, e3), req)
    val spS = if (sp is BoringResult.Ok) sp.value.toString() else "Err"
    val d0S = if (d0 is BoringResult.Err) "Err" else "Ok"
    val slS = if (sl is BoringResult.Ok) sl.value.net.toString() else "Err"
    val slBadS = if (slBad is BoringResult.Err) "Err" else "Ok"
    val agS = if (ag is BoringResult.Ok) "${ag.value.settledCount},${ag.value.totalNet}" else "Err"
    val v1S = if (v1 is BoringResult.Ok) v1.value.net.toString() else "Err"
    val vAllS = vAll.joinToString(",") { if (it is BoringResult.Ok) "Ok" else "Err" }
    val winS = if (win is BoringResult.Ok) "${win.value.pageCount},${win.value.remainder},${win.value.netCents},${win.value.perPartCents},${win.value.signedAdj}" else "Err"
    val hotS = if (hot is BoringResult.Ok) hot.value.net.toString() else "Err"
    val batS = if (bat is BoringResult.Ok) "${bat.value.settledCount},${bat.value.totalNet}" else "Err"
    println("split=$spS;div0=$d0S;dec=$dec;raw=$raw;sl=$slS;slBad=$slBadS;agg=$agS;v1=$v1S;vAll=$vAllS;win=$winS;hot=$hotS;bat=$batS;rep=$rep")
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
    use crate::beep_builtins::Decimal128;
    use crate::tw_43_ledger_settlement::{aggregate_buckets, cents_to_decimal, compute_order_window, raw_scale, run_settlement_report, safe_split_quota, settle_batch, settle_line_exact, settle_order_hot, validate_batch_collect_all, validate_single, LedgerEntry, OrderRequest, DEFAULT_TAX_RATE};
    #[test]
    fn run_parity_43() {
        let sp = safe_split_quota(100, 4);
        let d0 = safe_split_quota(100, 0);
        let dec = cents_to_decimal(12345).to_string();
        let raw = raw_scale(6, 7);
        let e1 = LedgerEntry { account_id: "a1".to_string(), currency: "CAD".to_string(), amount: Decimal128::from_string("10.00"), audit_note: "n1".to_string(), trace_id: "t1".to_string() };
        let e2 = LedgerEntry { account_id: "a1".to_string(), currency: "CAD".to_string(), amount: Decimal128::from_string("10.00"), audit_note: "n2".to_string(), trace_id: "t2".to_string() };
        let e3 = LedgerEntry { account_id: "a2".to_string(), currency: "CAD".to_string(), amount: Decimal128::from_string("20.00"), audit_note: "n3".to_string(), trace_id: "t3".to_string() };
        let tax = DEFAULT_TAX_RATE.with(|v| v.borrow().clone());
        let sl = settle_line_exact(e1.clone(), &tax, 2);
        let sl_bad = settle_line_exact(e1.clone(), &tax, 0);
        let entries = vec![e1.clone(), e2.clone(), e3.clone()];
        let ag = aggregate_buckets(&entries);
        let v1 = validate_single(e1.clone());
        let v_all = validate_batch_collect_all(entries.clone());
        let req = OrderRequest { qty: 3, unit_price_cents: 500, discount_cents: 200, refund_flag: 1, split_parts: 2, page_total_items: 23, page_size: 10 };
        let win = compute_order_window(&req);
        let hot = settle_order_hot(&req, "a1".to_string());
        let bat = settle_batch(&entries, &req);
        let rep = run_settlement_report(&entries, &req);
        let sp_s = match sp { Ok(v) => v.to_string(), Err(_) => "Err".to_string() };
        let d0_s = if d0.is_err() { "Err" } else { "Ok" };
        let sl_s = match sl { Ok(v) => v.net.to_string(), Err(_) => "Err".to_string() };
        let sl_bad_s = if sl_bad.is_err() { "Err" } else { "Ok" };
        let ag_s = match ag { Ok(v) => format!("{},{}", v.settled_count, v.total_net), Err(_) => "Err".to_string() };
        let v1_s = match v1 { Ok(v) => v.net.to_string(), Err(_) => "Err".to_string() };
        let v_all_s = v_all.iter().map(|r| if r.is_ok() { "Ok" } else { "Err" }).collect::<Vec<_>>().join(",");
        let win_s = match win { Ok(v) => format!("{},{},{},{},{}", v.page_count, v.remainder, v.net_cents, v.per_part_cents, v.signed_adj), Err(_) => "Err".to_string() };
        let hot_s = match hot { Ok(v) => v.net.to_string(), Err(_) => "Err".to_string() };
        let bat_s = match bat { Ok(v) => format!("{},{}", v.settled_count, v.total_net), Err(_) => "Err".to_string() };
        println!("PARITY_OUT:split={};div0={};dec={};raw={};sl={};slBad={};agg={};v1={};vAll={};win={};hot={};bat={};rep={}", sp_s, d0_s, dec, raw, sl_s, sl_bad_s, ag_s, v1_s, v_all_s, win_s, hot_s, bat_s, rep);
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
let raw = rawScale(6, 7)
let e1 = LedgerEntry(accountId: "a1", currency: "CAD", amount: Decimal128.fromString("10.00"), auditNote: "n1", traceId: "t1")
let e2 = LedgerEntry(accountId: "a1", currency: "CAD", amount: Decimal128.fromString("10.00"), auditNote: "n2", traceId: "t2")
let e3 = LedgerEntry(accountId: "a2", currency: "CAD", amount: Decimal128.fromString("20.00"), auditNote: "n3", traceId: "t3")
let sl = settleLineExact(e1, DEFAULT_TAX_RATE, 2)
let slBad = settleLineExact(e1, DEFAULT_TAX_RATE, 0)
let ag = aggregateBuckets([e1, e2, e3])
let v1 = validateSingle(e1)
let vAll = validateBatchCollectAll([e1, e2, e3])
let req = OrderRequest(qty: 3, unitPriceCents: 500, discountCents: 200, refundFlag: 1, splitParts: 2, pageTotalItems: 23, pageSize: 10)
let win = computeOrderWindow(req)
let hot = settleOrderHot(req, "a1")
let bat = settleBatch([e1, e2, e3], req)
let rep = runSettlementReport([e1, e2, e3], req)
let spS: String; switch sp { case .ok(let v): spS = "\(v)"; case .err(_): spS = "Err" }
let d0S: String; switch d0 { case .err(_): d0S = "Err"; case .ok(_): d0S = "Ok" }
let slS: String; switch sl { case .ok(let v): slS = "\(v.net)"; case .err(_): slS = "Err" }
let slBadS: String; switch slBad { case .err(_): slBadS = "Err"; case .ok(_): slBadS = "Ok" }
let agS: String; switch ag { case .ok(let v): agS = "\(v.settledCount),\(v.totalNet)"; case .err(_): agS = "Err" }
let v1S: String; switch v1 { case .ok(let v): v1S = "\(v.net)"; case .err(_): v1S = "Err" }
let vAllS = vAll.map { r -> String in switch r { case .ok(_): return "Ok"; case .err(_): return "Err" } }.joined(separator: ",")
let winS: String; switch win { case .ok(let v): winS = "\(v.pageCount),\(v.remainder),\(v.netCents),\(v.perPartCents),\(v.signedAdj)"; case .err(_): winS = "Err" }
let hotS: String; switch hot { case .ok(let v): hotS = "\(v.net)"; case .err(_): hotS = "Err" }
let batS: String; switch bat { case .ok(let v): batS = "\(v.settledCount),\(v.totalNet)"; case .err(_): batS = "Err" }
print("split=\(spS);div0=\(d0S);dec=\(dec);raw=\(raw);sl=\(slS);slBad=\(slBadS);agg=\(agS);v1=\(v1S);vAll=\(vAllS);win=\(winS);hot=\(hotS);bat=\(batS);rep=\(rep)")
EOF
  SW_43="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/43-ledger-settlement" -name '*.swift' ! -name 'Package.swift' | sort) "$TMPDIR/parity/sw_43_src/main.swift" -o "$TMPDIR/parity/sw_43" >"$TMPDIR/parity/sw_43.log" 2>&1; then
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
  final raw = rawScale(6, 7);
  final e1 = LedgerEntry(accountId: 'a1', currency: 'CAD', amount: Decimal128.fromString('10.00'), auditNote: 'n1', traceId: 't1');
  final e2 = LedgerEntry(accountId: 'a1', currency: 'CAD', amount: Decimal128.fromString('10.00'), auditNote: 'n2', traceId: 't2');
  final e3 = LedgerEntry(accountId: 'a2', currency: 'CAD', amount: Decimal128.fromString('20.00'), auditNote: 'n3', traceId: 't3');
  final sl = settleLineExact(e1, DEFAULT_TAX_RATE, 2);
  final slBad = settleLineExact(e1, DEFAULT_TAX_RATE, 0);
  final ag = aggregateBuckets([e1, e2, e3]);
  final v1 = validateSingle(e1);
  final vAll = validateBatchCollectAll([e1, e2, e3]);
  final req = OrderRequest(qty: 3, unitPriceCents: 500, discountCents: 200, refundFlag: 1, splitParts: 2, pageTotalItems: 23, pageSize: 10);
  final win = computeOrderWindow(req);
  final hot = settleOrderHot(req, 'a1');
  final bat = settleBatch([e1, e2, e3], req);
  final rep = runSettlementReport([e1, e2, e3], req);
  final spS = sp is runtime.BoringOk<int, SettlementErr> ? sp.value.toString() : 'Err';
  final d0S = d0 is runtime.BoringErr ? 'Err' : 'Ok';
  final slS = sl is runtime.BoringOk<SettlementLine, SettlementErr> ? sl.value.net.toString() : 'Err';
  final slBadS = slBad is runtime.BoringErr ? 'Err' : 'Ok';
  final agS = ag is runtime.BoringOk<BatchSummary, SettlementErr> ? '${ag.value.settledCount},${ag.value.totalNet}' : 'Err';
  final v1S = v1 is runtime.BoringOk<SettlementLine, SettlementErr> ? v1.value.net.toString() : 'Err';
  final vAllS = vAll.map((r) => r is runtime.BoringOk ? 'Ok' : 'Err').join(',');
  final winS = win is runtime.BoringOk<PageWindow, SettlementErr> ? '${win.value.pageCount},${win.value.remainder},${win.value.netCents},${win.value.perPartCents},${win.value.signedAdj}' : 'Err';
  final hotS = hot is runtime.BoringOk<SettlementLine, SettlementErr> ? hot.value.net.toString() : 'Err';
  final batS = bat is runtime.BoringOk<BatchSummary, SettlementErr> ? '${bat.value.settledCount},${bat.value.totalNet}' : 'Err';
  print('split=$spS;div0=$d0S;dec=$dec;raw=$raw;sl=$slS;slBad=$slBadS;agg=$agS;v1=$v1S;vAll=$vAllS;win=$winS;hot=$hotS;bat=$batS;rep=$rep');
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
import { Decimal128 } from "./__beep_builtins__.ts";
import {
  Currency, Money, Fee, Duration, Instant, MoneyWire, User, Order, NormalizedEmail, ExportRows,
  Impl_Int_Codec_0, Impl_Int64_Codec_1, Impl_String_Codec_2, Impl_Bool_Codec_3,
  Impl_Decimal_Codec_4, Impl_Currency_Codec_5, Impl_Duration_Codec_8, Impl_Instant_Codec_9,
  Impl_MoneyWire_Codec_10, Impl_Fee_Codec_11, Impl_Money_Codec_12, Impl_NormalizedEmail_CanonicalKey_13,
  escapeJsonString, sendJson, exportPublicUser, projectPublicOrder,
  summarizeOrder, dedupUsersByEmail,
  indexRows__PublicUser, exportGridJson__PublicUser,
  indexRows__PublicOrder, exportGridJson__PublicOrder,
  indexRows__OrderSummary, exportGridJson__OrderSummary,
  exportTableForHost
} from "./tw_44_generic_projection_export.ts";
const sent: string[] = [];
const sink = { postJson: (ep: string, body: string) => { sent.push(`${ep}=${body.length}`); return { ok: true as const, value: body.length }; } };
const u1 = new User(1, "Alice@Example.com", "pw1", "admin", 10n);
const u2 = new User(2, " alice@example.com ", "pw2", "user", 20n);
const u3 = new User(3, "bob@example.com", "pw3", "user", 30n);
const dedup = dedupUsersByEmail([u1, u2, u3]);
const o = new Order("o1", new MoneyWire(new Money(Decimal128.fromString("10.00"), Currency.CAD)), new Fee(Decimal128.fromString("1.50"), Currency.CAD, 150), new Instant(100n), new Instant(145n), "audit", "review");
const po = projectPublicOrder(o);
const so = summarizeOrder(o);
const rSend = sendJson(sink, "/u", dedup[0]);
const rExpU = exportPublicUser(sink, u1);
const iU = indexRows__PublicUser(dedup);
const gU = exportGridJson__PublicUser(sink, "/gu", dedup);
const iO = indexRows__PublicOrder([po]);
const gO = exportGridJson__PublicOrder(sink, "/go", [po]);
const iS = indexRows__OrderSummary([so]);
const gS = exportGridJson__OrderSummary(sink, "/gs", [so]);
const tU = exportTableForHost(sink, "/tu", ExportRows.Users(dedup));
const tO = exportTableForHost(sink, "/to", ExportRows.Orders([po]));
const tS = exportTableForHost(sink, "/ts", ExportRows.Summaries([so]));
const okTag = [rSend, rExpU, gU, gO, gS, tU, tO, tS].every(r => r.ok) ? "Ok" : "Err";
const okStr = (r: { ok: boolean; value?: string }) => r.ok ? (r.value ?? "Err") : "Err";
const monUsd = new Money(Decimal128.fromString("10.00"), Currency.USD);
const feeUsd = new Fee(Decimal128.fromString("1.50"), Currency.USD, 150);
const implOk = (
  okStr(Impl_Int_Codec_0.encodeJson(42)) === "42" &&
  okStr(Impl_Int64_Codec_1.encodeJson(7n)) === '"7"' &&
  okStr(Impl_String_Codec_2.encodeJson("hi")) === '"hi"' &&
  okStr(Impl_Bool_Codec_3.encodeJson(true)) === "true" &&
  okStr(new Impl_Decimal_Codec_4().encodeJson(Decimal128.fromString("1.25"))) === '"1.25"' &&
  okStr(new Impl_Currency_Codec_5().encodeJson(Currency.USD)) === '"USD"' &&
  okStr(new Impl_Duration_Codec_8().encodeJson(new Duration(45n))) === "45" &&
  okStr(new Impl_Instant_Codec_9().encodeJson(new Instant(100n))) === '"100"' &&
  okStr(new Impl_MoneyWire_Codec_10().encodeJson(new MoneyWire(monUsd))) === '"10.00 USD"' &&
  okStr(new Impl_Fee_Codec_11().encodeJson(feeUsd)) === '{"amount":"1.50","bps":150}' &&
  okStr(new Impl_Money_Codec_12().encodeJson(monUsd)) === '{"amount":"10.00"}' &&
  new Impl_NormalizedEmail_CanonicalKey_13().canonicalKey(new NormalizedEmail(" Alice@Example.com ")) === "alice@example.com"
) ? "Ok" : "Err";
console.log(`esc=${escapeJsonString("a\"b\\c")};dedup=${dedup.length};po=${po.orderId};so=${so.settlementTime.ms},${so.total.inner.amount};idx=${iU.length},${iO.length},${iS.length};ok=${okTag};sent=${sent.length};impl=${implOk}`);
EOF
  TS_44="$(bun "$TMPDIR/gen/ts/44-generic-projection-export/_parity_44.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/44-generic-projection-export/ParityDriver44.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.BoringResult
fun main() {
    val sent = mutableListOf<String>()
    val sink = object : JsonSink {
        override fun postJson(endpoint: String, body: String): BoringResult<Int, CodecErr> {
            sent.add("$endpoint=${body.length}")
            return BoringResult.Ok(body.length)
        }
    }
    val u1 = User(1, "Alice@Example.com", "pw1", "admin", 10L)
    val u2 = User(2, " alice@example.com ", "pw2", "user", 20L)
    val u3 = User(3, "bob@example.com", "pw3", "user", 30L)
    val dedup = dedupUsersByEmail(mutableListOf(u1, u2, u3))
    val o = Order("o1", MoneyWire(Money(Decimal128.fromString("10.00"), Currency.CAD)), Fee(Decimal128.fromString("1.50"), Currency.CAD, 150), Instant(100L), Instant(145L), "audit", "review")
    val po = projectPublicOrder(o)
    val so = summarizeOrder(o)
    val rSend = sendJson(sink, "/u", dedup[0])
    val rExpU = exportPublicUser(sink, u1)
    val iU = indexRows__PublicUser(dedup)
    val gU = exportGridJson__PublicUser(sink, "/gu", dedup)
    val iO = indexRows__PublicOrder(mutableListOf(po))
    val gO = exportGridJson__PublicOrder(sink, "/go", mutableListOf(po))
    val iS = indexRows__OrderSummary(mutableListOf(so))
    val gS = exportGridJson__OrderSummary(sink, "/gs", mutableListOf(so))
    val tU = exportTableForHost(sink, "/tu", ExportRows.Users(dedup))
    val tO = exportTableForHost(sink, "/to", ExportRows.Orders(mutableListOf(po)))
    val tS = exportTableForHost(sink, "/ts", ExportRows.Summaries(mutableListOf(so)))
    val okTag = if (listOf(rSend, rExpU, gU, gO, gS, tU, tO, tS).all { it is BoringResult.Ok }) "Ok" else "Err"
    fun okStr(r: BoringResult<String, CodecErr>): String = if (r is BoringResult.Ok) r.value else "Err"
    val monUsd = Money(Decimal128.fromString("10.00"), Currency.USD)
    val feeUsd = Fee(Decimal128.fromString("1.50"), Currency.USD, 150)
    val implOk = if (
        okStr(Impl_Int_Codec_0.encodeJson(42)) == "42" &&
        okStr(Impl_Int64_Codec_1.encodeJson(7L)) == "\"7\"" &&
        okStr(Impl_String_Codec_2.encodeJson("hi")) == "\"hi\"" &&
        okStr(Impl_Bool_Codec_3.encodeJson(true)) == "true" &&
        okStr(Impl_Decimal_Codec_4().encodeJson(Decimal128.fromString("1.25"))) == "\"1.25\"" &&
        okStr(Impl_Currency_Codec_5().encodeJson(Currency.USD)) == "\"USD\"" &&
        okStr(Impl_Duration_Codec_8().encodeJson(Duration(45L))) == "45" &&
        okStr(Impl_Instant_Codec_9().encodeJson(Instant(100L))) == "\"100\"" &&
        okStr(Impl_MoneyWire_Codec_10().encodeJson(MoneyWire(monUsd))) == "\"10.00 USD\"" &&
        okStr(Impl_Fee_Codec_11().encodeJson(feeUsd)) == "{\"amount\":\"1.50\",\"bps\":150}" &&
        okStr(Impl_Money_Codec_12().encodeJson(monUsd)) == "{\"amount\":\"10.00\"}" &&
        Impl_NormalizedEmail_CanonicalKey_13().canonicalKey(NormalizedEmail(" Alice@Example.com ")) == "alice@example.com"
    ) "Ok" else "Err"
    println("esc=${escapeJsonString("a\"b\\c")};dedup=${dedup.size};po=${po.orderId};so=${so.settlementTime.ms},${so.total.inner.amount};idx=${iU.size},${iO.size},${iS.size};ok=$okTag;sent=${sent.size};impl=$implOk")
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
    use crate::beep_builtins::Decimal128;
    use crate::tw_44_generic_projection_export::{
        CodecErr, Currency, Duration, ExportRows, Fee, Instant, JsonSink, Money, MoneyWire, NormalizedEmail, Order, User,
        Impl_Int_Codec_0, Impl_Int64_Codec_1, Impl_String_Codec_2, Impl_Bool_Codec_3,
        Impl_Decimal_Codec_4, Impl_Currency_Codec_5, Impl_Duration_Codec_8, Impl_Instant_Codec_9,
        Impl_MoneyWire_Codec_10, Impl_Fee_Codec_11, Impl_Money_Codec_12, Impl_NormalizedEmail_CanonicalKey_13,
        dedup_users_by_email, escape_json_string, export_grid_json_order_summary,
        export_grid_json_public_order, export_grid_json_public_user, export_public_user,
        export_table_for_host, index_rows_order_summary, index_rows_public_order,
        index_rows_public_user, project_public_order, send_json, summarize_order,
    };
    struct S(Vec<String>);
    impl JsonSink for S {
        fn __as_any(&self) -> &dyn std::any::Any where Self: 'static { self }
        fn post_json(&self, ep: String, body: String) -> Result<i32, CodecErr> {
            let _ = (ep, &body);
            Ok(body.len() as i32)
        }
    }
    #[test]
    fn run_parity_44() {
        let sink = std::rc::Rc::new(std::cell::RefCell::new(S(vec![])));
        let u1 = User { id: 1, email: "Alice@Example.com".to_string(), password: "pw1".to_string(), role: "admin".to_string(), last_seen_ms: 10 };
        let u2 = User { id: 2, email: " alice@example.com ".to_string(), password: "pw2".to_string(), role: "user".to_string(), last_seen_ms: 20 };
        let u3 = User { id: 3, email: "bob@example.com".to_string(), password: "pw3".to_string(), role: "user".to_string(), last_seen_ms: 30 };
        let dedup = dedup_users_by_email(&vec![u1.clone(), u2, u3]);
        let o = Order { order_id: "o1".to_string(), subtotal: MoneyWire { inner: Money { amount: Decimal128::from_string("10.00"), currency: Currency::CAD } }, fee: Fee { amount: Decimal128::from_string("1.50"), currency: Currency::CAD, basis_points: 150 }, created_at: Instant { unix_ms: 100 }, settled_at: Instant { unix_ms: 145 }, internal_audit_note: "audit".to_string(), reviewer_note: "review".to_string() };
        let po = project_public_order(&o);
        let so = summarize_order(&o);
        let r_send = send_json(sink.clone(), "/u".to_string(), dedup[0].clone());
        let r_exp_u = export_public_user(sink.clone(), &u1);
        let i_u = index_rows_public_user(&dedup);
        let g_u = export_grid_json_public_user(sink.clone(), "/gu".to_string(), &dedup);
        let i_o = index_rows_public_order(&vec![po.clone()]);
        let g_o = export_grid_json_public_order(sink.clone(), "/go".to_string(), &vec![po.clone()]);
        let i_s = index_rows_order_summary(&vec![so.clone()]);
        let g_s = export_grid_json_order_summary(sink.clone(), "/gs".to_string(), &vec![so.clone()]);
        let t_u = export_table_for_host(sink.clone(), "/tu".to_string(), &ExportRows::Users { _0: dedup.clone() });
        let t_o = export_table_for_host(sink.clone(), "/to".to_string(), &ExportRows::Orders { _0: vec![po.clone()] });
        let t_s = export_table_for_host(sink.clone(), "/ts".to_string(), &ExportRows::Summaries { _0: vec![so.clone()] });
        let ok_tag = if r_send.is_ok() && r_exp_u.is_ok() && g_u.is_ok() && g_o.is_ok() && g_s.is_ok() && t_u.is_ok() && t_o.is_ok() && t_s.is_ok() { "Ok" } else { "Err" };
        let ok_s = |r: Result<String, CodecErr>| match r { Ok(v) => v, Err(_) => "Err".to_string() };
        let mon_usd = Money { amount: Decimal128::from_string("10.00"), currency: Currency::USD };
        let fee_usd = Fee { amount: Decimal128::from_string("1.50"), currency: Currency::USD, basis_points: 150 };
        let impl_ok = if
            ok_s(Impl_Int_Codec_0::encode_json(42)) == "42" &&
            ok_s(Impl_Int64_Codec_1::encode_json(7)) == "\"7\"" &&
            ok_s(Impl_String_Codec_2::encode_json("hi")) == "\"hi\"" &&
            ok_s(Impl_Bool_Codec_3::encode_json(true)) == "true" &&
            ok_s((Impl_Decimal_Codec_4 {}).encode_json(Decimal128::from_string("1.25"))) == "\"1.25\"" &&
            ok_s((Impl_Currency_Codec_5 {}).encode_json(Currency::USD)) == "\"USD\"" &&
            ok_s((Impl_Duration_Codec_8 {}).encode_json(Duration { ms: 45 })) == "45" &&
            ok_s((Impl_Instant_Codec_9 {}).encode_json(Instant { unix_ms: 100 })) == "\"100\"" &&
            ok_s((Impl_MoneyWire_Codec_10 {}).encode_json(MoneyWire { inner: mon_usd.clone() })) == "\"10.00 USD\"" &&
            ok_s((Impl_Fee_Codec_11 {}).encode_json(fee_usd)) == "{\"amount\":\"1.50\",\"bps\":150}" &&
            ok_s((Impl_Money_Codec_12 {}).encode_json(mon_usd)) == "{\"amount\":\"10.00\"}" &&
            (Impl_NormalizedEmail_CanonicalKey_13 {}).canonical_key(&NormalizedEmail { raw: " Alice@Example.com ".to_string() }) == "alice@example.com"
        { "Ok" } else { "Err" };
        println!("PARITY_OUT:esc={};dedup={};po={};so={},{};idx={},{},{};ok={};sent=8;impl={}", escape_json_string("a\"b\\c"), dedup.len(), po.order_id, so.settlement_time.ms, so.total.inner.amount, i_u.len(), i_o.len(), i_s.len(), ok_tag, impl_ok);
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
final class ParitySink: JsonSink {
    var sent: [String] = []
    func postJson(_ endpoint: String, _ body: String) -> BeepResult<Int32, CodecErr> {
        sent.append("\(endpoint)=\(body.count)")
        return .ok(Int32(body.count))
    }
}
func isOk<T, E>(_ r: BeepResult<T, E>) -> Bool { switch r { case .ok(_): return true; case .err(_): return false } }
let sink = ParitySink()
let u1 = User(id: 1, email: "Alice@Example.com", password: "pw1", role: "admin", lastSeenMs: 10)
let u2 = User(id: 2, email: " alice@example.com ", password: "pw2", role: "user", lastSeenMs: 20)
let u3 = User(id: 3, email: "bob@example.com", password: "pw3", role: "user", lastSeenMs: 30)
let dedup = dedupUsersByEmail([u1, u2, u3])
let o = Order(orderId: "o1", subtotal: MoneyWire(inner: Money(amount: Decimal128.fromString("10.00"), currency: .CAD)), fee: Fee(amount: Decimal128.fromString("1.50"), currency: .CAD, basisPoints: 150), createdAt: Instant(unixMs: 100), settledAt: Instant(unixMs: 145), internalAuditNote: "audit", reviewerNote: "review")
let po = projectPublicOrder(o)
let so = summarizeOrder(o)
let rSend = sendJson(sink, "/u", dedup[0])
let rExpU = exportPublicUser(sink, u1)
let iU = indexRows__PublicUser(dedup)
let gU = exportGridJson__PublicUser(sink, "/gu", dedup)
let iO = indexRows__PublicOrder([po])
let gO = exportGridJson__PublicOrder(sink, "/go", [po])
let iS = indexRows__OrderSummary([so])
let gS = exportGridJson__OrderSummary(sink, "/gs", [so])
let tU = exportTableForHost(sink, "/tu", .Users(dedup))
let tO = exportTableForHost(sink, "/to", .Orders([po]))
let tS = exportTableForHost(sink, "/ts", .Summaries([so]))
let okTag = (isOk(rSend) && isOk(rExpU) && isOk(gU) && isOk(gO) && isOk(gS) && isOk(tU) && isOk(tO) && isOk(tS)) ? "Ok" : "Err"
func okStr(_ r: BeepResult<String, CodecErr>) -> String { switch r { case .ok(let v): return v; case .err(_): return "Err" } }
let monUsd = Money(amount: Decimal128.fromString("10.00"), currency: .USD)
let feeUsd = Fee(amount: Decimal128.fromString("1.50"), currency: .USD, basisPoints: 150)
let implOk = (
    okStr(Impl_Int_Codec_0.encodeJson(42)) == "42" &&
    okStr(Impl_Int64_Codec_1.encodeJson(7)) == "\"7\"" &&
    okStr(Impl_String_Codec_2.encodeJson("hi")) == "\"hi\"" &&
    okStr(Impl_Bool_Codec_3.encodeJson(true)) == "true" &&
    okStr(Impl_Decimal_Codec_4().encodeJson(Decimal128.fromString("1.25"))) == "\"1.25\"" &&
    okStr(Impl_Currency_Codec_5().encodeJson(.USD)) == "\"USD\"" &&
    okStr(Impl_Duration_Codec_8().encodeJson(Duration(ms: 45))) == "45" &&
    okStr(Impl_Instant_Codec_9().encodeJson(Instant(unixMs: 100))) == "\"100\"" &&
    okStr(Impl_MoneyWire_Codec_10().encodeJson(MoneyWire(inner: monUsd))) == "\"10.00 USD\"" &&
    okStr(Impl_Fee_Codec_11().encodeJson(feeUsd)) == "{\"amount\":\"1.50\",\"bps\":150}" &&
    okStr(Impl_Money_Codec_12().encodeJson(monUsd)) == "{\"amount\":\"10.00\"}" &&
    Impl_NormalizedEmail_CanonicalKey_13().canonicalKey(NormalizedEmail(raw: " Alice@Example.com ")) == "alice@example.com"
) ? "Ok" : "Err"
print("esc=\(escapeJsonString("a\"b\\c"));dedup=\(dedup.count);po=\(po.orderId);so=\(so.settlementTime.ms),\(so.total.inner.amount);idx=\(iU.count),\(iO.count),\(iS.count);ok=\(okTag);sent=\(sink.sent.count);impl=\(implOk)")
EOF
  SW_44="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/44-generic-projection-export" -name '*.swift' ! -name 'Package.swift' | sort) "$TMPDIR/parity/sw_44_src/main.swift" -o "$TMPDIR/parity/sw_44" >"$TMPDIR/parity/sw_44.log" 2>&1; then
    SW_44="$("$TMPDIR/parity/sw_44" 2>&1 | tail -n1)"
  else
    SW_44="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_44.log" || head -n1 "$TMPDIR/parity/sw_44.log")"
  fi

  cat > "$TMPDIR/gen/dart/44-generic-projection-export/parity_44.dart" << 'EOF'
import 'package:fixnum/fixnum.dart' show Int64;
import 'lib/runtime.dart' as runtime;
import 'lib/tw_44_generic_projection_export.dart';
import 'lib/__beep_builtins__.dart' hide Instant, Duration;
class _S implements JsonSink {
  final sent = <String>[];
  @override
  runtime.BoringResult<int, CodecErr> postJson(String endpoint, String body) {
    sent.add('$endpoint=${body.length}');
    return runtime.BoringOk(body.length);
  }
}
void main() {
  final sink = _S();
  final u1 = User(id: 1, email: 'Alice@Example.com', password: 'pw1', role: 'admin', lastSeenMs: Int64(10));
  final u2 = User(id: 2, email: ' alice@example.com ', password: 'pw2', role: 'user', lastSeenMs: Int64(20));
  final u3 = User(id: 3, email: 'bob@example.com', password: 'pw3', role: 'user', lastSeenMs: Int64(30));
  final dedup = dedupUsersByEmail([u1, u2, u3]);
  final o = Order(orderId: 'o1', subtotal: MoneyWire(inner: Money(amount: Decimal128.fromString('10.00'), currency: Currency.CAD)), fee: Fee(amount: Decimal128.fromString('1.50'), currency: Currency.CAD, basisPoints: 150), createdAt: Instant(unixMs: Int64(100)), settledAt: Instant(unixMs: Int64(145)), internalAuditNote: 'audit', reviewerNote: 'review');
  final po = projectPublicOrder(o);
  final so = summarizeOrder(o);
  final rSend = sendJson(sink, '/u', dedup[0]);
  final rExpU = exportPublicUser(sink, u1);
  final iU = indexRows__PublicUser(dedup);
  final gU = exportGridJson__PublicUser(sink, '/gu', dedup);
  final iO = indexRows__PublicOrder([po]);
  final gO = exportGridJson__PublicOrder(sink, '/go', [po]);
  final iS = indexRows__OrderSummary([so]);
  final gS = exportGridJson__OrderSummary(sink, '/gs', [so]);
  final tU = exportTableForHost(sink, '/tu', Users(dedup));
  final tO = exportTableForHost(sink, '/to', Orders([po]));
  final tS = exportTableForHost(sink, '/ts', Summaries([so]));
  final okTag = [rSend, rExpU, gU, gO, gS, tU, tO, tS].every((r) => r is runtime.BoringOk) ? 'Ok' : 'Err';
  String okStr(runtime.BoringResult<String, CodecErr> r) => r is runtime.BoringOk<String, CodecErr> ? r.value : 'Err';
  final monUsd = Money(amount: Decimal128.fromString('10.00'), currency: Currency.USD);
  final feeUsd = Fee(amount: Decimal128.fromString('1.50'), currency: Currency.USD, basisPoints: 150);
  final implOk = (
    okStr(Impl_Int_Codec_0.encodeJson(42)) == '42' &&
    okStr(Impl_Int64_Codec_1.encodeJson(Int64(7))) == '"7"' &&
    okStr(Impl_String_Codec_2.encodeJson('hi')) == '"hi"' &&
    okStr(Impl_Bool_Codec_3.encodeJson(true)) == 'true' &&
    okStr(Impl_Decimal_Codec_4().encodeJson(Decimal128.fromString('1.25'))) == '"1.25"' &&
    okStr(Impl_Currency_Codec_5().encodeJson(Currency.USD)) == '"USD"' &&
    okStr(Impl_Duration_Codec_8().encodeJson(Duration(ms: Int64(45)))) == '45' &&
    okStr(Impl_Instant_Codec_9().encodeJson(Instant(unixMs: Int64(100)))) == '"100"' &&
    okStr(Impl_MoneyWire_Codec_10().encodeJson(MoneyWire(inner: monUsd))) == '"10.00 USD"' &&
    okStr(Impl_Fee_Codec_11().encodeJson(feeUsd)) == '{"amount":"1.50","bps":150}' &&
    okStr(Impl_Money_Codec_12().encodeJson(monUsd)) == '{"amount":"10.00"}' &&
    Impl_NormalizedEmail_CanonicalKey_13().canonicalKey(NormalizedEmail(raw: ' Alice@Example.com ')) == 'alice@example.com'
  ) ? 'Ok' : 'Err';
  print('esc=${escapeJsonString('a"b\\c')};dedup=${dedup.length};po=${po.orderId};so=${so.settlementTime.ms},${so.total.inner.amount};idx=${iU.length},${iO.length},${iS.length};ok=$okTag;sent=${sink.sent.length};impl=$implOk');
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
import { BeepVm, VmFuel } from "./beep_builtins.ts";
import {
  Impl_PluginNameKey_CanonicalKey_0, PluginHost, PluginNameKey,
  computeBodyHash, computeContentHash, computeSignatureHash,
  decodePluginEvent, isAligned4, parseBbcIndex, reloadAndPing, u32ToIndex
} from "./tw_47_plugin_host_bbc_loader.ts";
const hex4 = (b: Uint8Array) => Array.from(b.slice(0, 4)).map(x => x.toString(16).padStart(2, "0")).join("");
const valid = new Uint8Array(72);
valid[0] = 0x42; valid[1] = 0x42; valid[2] = 0x42; valid[3] = 0x43;
valid[4] = 1; valid[8] = 3;
valid[12] = 1; valid[16] = 60; valid[20] = 4;
valid[28] = 2; valid[32] = 64; valid[36] = 4;
valid[44] = 3; valid[48] = 68; valid[52] = 4;
const bad = new Uint8Array(32);
const pv = parseBbcIndex(valid);
const pb = parseBbcIndex(bad);
const uOk = u32ToIndex("f", 42);
const uErr = u32ToIndex("f", 0xFFFFFFFF);
const decBad = decodePluginEvent("{bad");
let shSig = "Err", shCnt = "Err", shBody = "Err";
if (pv.ok) {
  const rs = computeSignatureHash(valid, pv.value);
  const rc = computeContentHash(valid, pv.value);
  const rb = computeBodyHash(valid, pv.value.body);
  shSig = rs.ok && rs.value.length === 16 ? hex4(rs.value) : "Err";
  shCnt = rc.ok && rc.value.length === 16 ? hex4(rc.value) : "Err";
  shBody = rb.ok && rb.value.length === 16 ? hex4(rb.value) : "Err";
}
const ck = new Impl_PluginNameKey_CanonicalKey_0().canonicalKey(new PluginNameKey("DemoPlugin"));
const host = new PluginHost(new BeepVm(), new Map(), new Map(), new VmFuel(100000n), 0);
const fsObj = { read: (_p: any) => ({ ok: false as const, error: { message: "missing" } }) } as any;
const clockObj = { monotonic: () => ({ ns: 1000n }), now: () => ({ ns: 1000n }) } as any;
const pathObj = { toString: () => "/missing.bbc" } as any;
const findTag = host.findMeta("demo") == null ? "None" : "Some";
const dispTag = host.dispatchJson(clockObj, "demo", "{\"tag\":\"Ping\",\"seq\":1}").ok ? "Ok" : "Err";
const loadTag = host.loadOrReload(fsObj, clockObj, pathObj).ok ? "Ok" : "Err";
const rapTag = reloadAndPing(host, fsObj, clockObj, pathObj, "DEMO").ok ? "Ok" : "Err";
console.log(`valid=${pv.ok ? "Ok" : "Err"};bad=${pb.ok ? "Ok" : "Err"};align=${isAligned4(16)},${isAligned4(18)};u32=${uOk.ok ? uOk.value : "Err"},${uErr.ok ? "Ok" : "Err"};dec=${decBad.ok ? "Ok" : "Err"};sh=${shSig},${shCnt},${shBody};ck=${ck};host=${findTag},${dispTag},${loadTag},${rapTag}`);
EOF
  TS_47="$(bun "$TMPDIR/gen/ts/47-plugin-host-bbc-loader/_parity_47.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/47-plugin-host-bbc-loader/ParityDriver47.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.BoringResult
import boring.runtime.Fs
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
    val uOk = u32ToIndex("f", 42u)
    val uErr = u32ToIndex("f", 0xFFFFFFFFu)
    val uOkS = if (uOk is BoringResult.Ok) uOk.value.toString() else "Err"
    val uErrS = if (uErr is BoringResult.Ok) "Ok" else "Err"
    val decBad = decodePluginEvent("{bad")
    val decBadS = if (decBad is BoringResult.Ok) "Ok" else "Err"
    fun hex4(bs: ByteArray): String = bs.take(4).joinToString("") { "%02x".format(it.toInt() and 0xFF) }
    var shSig = "Err"; var shCnt = "Err"; var shBody = "Err"
    if (pv is BoringResult.Ok) {
        val rs = computeSignatureHash(valid, pv.value)
        val rc = computeContentHash(valid, pv.value)
        val rb = computeBodyHash(valid, pv.value.body)
        shSig = if (rs is BoringResult.Ok && rs.value.size == 16) hex4(rs.value) else "Err"
        shCnt = if (rc is BoringResult.Ok && rc.value.size == 16) hex4(rc.value) else "Err"
        shBody = if (rb is BoringResult.Ok && rb.value.size == 16) hex4(rb.value) else "Err"
    }
    val ck = Impl_PluginNameKey_CanonicalKey_0().canonicalKey(PluginNameKey("DemoPlugin"))
    val host = PluginHost(BeepVm(), mutableMapOf(), mutableMapOf(), VmFuel(100000L), 0)
    val clockObj = Clock()
    val pathObj = Path("/missing.bbc")
    val findTag = if (host.findMeta("demo") is Option.None) "None" else "Some"
    val dispTag = if (host.dispatchJson(clockObj, "demo", "{\"tag\":\"Ping\",\"seq\":1}") is BoringResult.Ok) "Ok" else "Err"
    val loadTag = if (host.loadOrReload(Fs, clockObj, pathObj) is BoringResult.Ok) "Ok" else "Err"
    val rapTag = if (reloadAndPing(host, Fs, clockObj, pathObj, "DEMO") is BoringResult.Ok) "Ok" else "Err"
    println("valid=$pvS;bad=$pbS;align=${isAligned4(16u)},${isAligned4(18u)};u32=$uOkS,$uErrS;dec=$decBadS;sh=$shSig,$shCnt,$shBody;ck=$ck;host=$findTag,$dispTag,$loadTag,$rapTag")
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
    use crate::beep_builtins::{BeepVm, Clock, Fs, Path, VmFuel};
    use crate::tw_47_plugin_host_bbc_loader::{
        Impl_PluginNameKey_CanonicalKey_0, PluginHost, PluginNameKey,
        compute_body_hash, compute_content_hash, compute_signature_hash,
        decode_plugin_event, is_aligned4, parse_bbc_index, reload_and_ping, u32_to_index,
    };
    fn hex4(b: &[u8]) -> String {
        b.iter().take(4).map(|x| format!("{:02x}", x)).collect::<String>()
    }
    #[test]
    fn run_parity_47() {
        let mut valid = vec![0u8; 72];
        valid[0] = 0x42; valid[1] = 0x42; valid[2] = 0x42; valid[3] = 0x43;
        valid[4] = 1; valid[8] = 3;
        valid[12] = 1; valid[16] = 60; valid[20] = 4;
        valid[28] = 2; valid[32] = 64; valid[36] = 4;
        valid[44] = 3; valid[48] = 68; valid[52] = 4;
        let bad = vec![0u8; 32];
        let pv_r = parse_bbc_index(&valid);
        let pv = if pv_r.is_ok() { "Ok" } else { "Err" };
        let pb = if parse_bbc_index(&bad).is_ok() { "Ok" } else { "Err" };
        let u_ok = match u32_to_index("f".to_string(), 42) { Ok(v) => v.to_string(), Err(_) => "Err".to_string() };
        let u_err = if u32_to_index("f".to_string(), 0xFFFFFFFFu32).is_ok() { "Ok" } else { "Err" };
        let dec_bad = if decode_plugin_event("{bad").is_ok() { "Ok" } else { "Err" };
        let (sh_sig, sh_cnt, sh_body) = match &pv_r {
            Ok(idx) => {
                let rs = match compute_signature_hash(&valid, idx) { Ok(b) if b.len() == 16 => hex4(&b), _ => "Err".to_string() };
                let rc = match compute_content_hash(&valid, idx) { Ok(b) if b.len() == 16 => hex4(&b), _ => "Err".to_string() };
                let rb = match compute_body_hash(&valid, &idx.body) { Ok(b) if b.len() == 16 => hex4(&b), _ => "Err".to_string() };
                (rs, rc, rb)
            }
            Err(_) => ("Err".to_string(), "Err".to_string(), "Err".to_string()),
        };
        let ck = (Impl_PluginNameKey_CanonicalKey_0 {}).canonical_key(&PluginNameKey { raw: "DemoPlugin".to_string() });
        let mut host = PluginHost::new(BeepVm, VmFuel { limit: 100000 });
        let clock_obj = Clock;
        let path_obj = Path("/missing.bbc".to_string());
        let find_tag = if host.find_meta("demo").is_none() { "None" } else { "Some" };
        let disp_tag = if host.dispatch_json(&clock_obj, "demo", "{\"tag\":\"Ping\",\"seq\":1}").is_ok() { "Ok" } else { "Err" };
        let load_tag = if host.load_or_reload(&Fs, &clock_obj, path_obj.clone()).is_ok() { "Ok" } else { "Err" };
        let rap_tag = if reload_and_ping(&mut host, &Fs, &clock_obj, path_obj, "DEMO").is_ok() { "Ok" } else { "Err" };
        println!("PARITY_OUT:valid={};bad={};align={},{};u32={},{};dec={};sh={},{},{};ck={};host={},{},{},{}", pv, pb, is_aligned4(&16), is_aligned4(&18), u_ok, u_err, dec_bad, sh_sig, sh_cnt, sh_body, ck, find_tag, disp_tag, load_tag, rap_tag);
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
let uOk = u32ToIndex("f", 42)
let uErr = u32ToIndex("f", 0xFFFFFFFF)
let uOkS: String; switch uOk { case .ok(let v): uOkS = "\(v)"; case .err(_): uOkS = "Err" }
let uErrS: String; switch uErr { case .ok(_): uErrS = "Ok"; case .err(_): uErrS = "Err" }
let decBad = decodePluginEvent("{bad")
let decBadS: String; switch decBad { case .ok(_): decBadS = "Ok"; case .err(_): decBadS = "Err" }
func hex4(_ bs: [UInt8]) -> String { return bs.prefix(4).map { String(format: "%02x", $0) }.joined() }
var shSig = "Err"; var shCnt = "Err"; var shBody = "Err"
if case .ok(let idx) = pv {
    if case .ok(let b) = computeSignatureHash(valid, idx), b.count == 16 { shSig = hex4(b) }
    if case .ok(let b) = computeContentHash(valid, idx), b.count == 16 { shCnt = hex4(b) }
    if case .ok(let b) = computeBodyHash(valid, idx.body), b.count == 16 { shBody = hex4(b) }
}
let ck = Impl_PluginNameKey_CanonicalKey_0().canonicalKey(PluginNameKey(raw: "DemoPlugin"))
let host = PluginHost(vm: BeepVm(), cacheByPath: [:], registryByName: [:], defaultFuel: VmFuel(100000), unknownEventCount: 0)
let fsObj = Fs()
let clockObj = Clock()
let pathObj = Path("/missing.bbc")
let findTag: String; switch host.findMeta("demo") { case .None: findTag = "None"; case .Some(_): findTag = "Some" }
let dispTag: String; switch host.dispatchJson(clockObj, "demo", "{\"tag\":\"Ping\",\"seq\":1}") { case .ok(_): dispTag = "Ok"; case .err(_): dispTag = "Err" }
let loadTag: String; switch host.loadOrReload(fsObj, clockObj, pathObj) { case .ok(_): loadTag = "Ok"; case .err(_): loadTag = "Err" }
let rapTag: String; switch reloadAndPing(host, fsObj, clockObj, pathObj, "DEMO") { case .ok(_): rapTag = "Ok"; case .err(_): rapTag = "Err" }
print("valid=\(pvS);bad=\(pbS);align=\(isAligned4(16)),\(isAligned4(18));u32=\(uOkS),\(uErrS);dec=\(decBadS);sh=\(shSig),\(shCnt),\(shBody);ck=\(ck);host=\(findTag),\(dispTag),\(loadTag),\(rapTag)")
EOF
  SW_47="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/47-plugin-host-bbc-loader" -name '*.swift' ! -name 'Package.swift' | sort) "$TMPDIR/parity/sw_47_src/main.swift" -o "$TMPDIR/parity/sw_47" >"$TMPDIR/parity/sw_47.log" 2>&1; then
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
  final uOk = u32ToIndex('f', 42);
  final uErr = u32ToIndex('f', 0xFFFFFFFF);
  final uOkS = uOk is runtime.BoringOk<int, PluginFault> ? uOk.value.toString() : 'Err';
  final uErrS = uErr is runtime.BoringOk ? 'Ok' : 'Err';
  final decBad = decodePluginEvent('{bad');
  final decBadS = decBad is runtime.BoringOk ? 'Ok' : 'Err';
  String hex4(List<int> bs) => bs.take(4).map((x) => (x & 0xFF).toRadixString(16).padLeft(2, '0')).join();
  var shSig = 'Err', shCnt = 'Err', shBody = 'Err';
  if (pv is runtime.BoringOk<BbcHeaderIndex, PluginFault>) {
    final rs = computeSignatureHash(valid, pv.value);
    final rc = computeContentHash(valid, pv.value);
    final rb = computeBodyHash(valid, pv.value.body);
    if (rs is runtime.BoringOk<List<int>, PluginFault> && rs.value.length == 16) shSig = hex4(rs.value);
    if (rc is runtime.BoringOk<List<int>, PluginFault> && rc.value.length == 16) shCnt = hex4(rc.value);
    if (rb is runtime.BoringOk<List<int>, PluginFault> && rb.value.length == 16) shBody = hex4(rb.value);
  }
  final ck = Impl_PluginNameKey_CanonicalKey_0().canonicalKey(PluginNameKey(raw: 'DemoPlugin'));
  final host = PluginHost(const BeepVm(), {}, {}, const VmFuel(100000), 0);
  final fsObj = runtime.Fs();
  const clockObj = Clock();
  const pathObj = Path('/missing.bbc');
  final findTag = host.findMeta('demo') is None ? 'None' : 'Some';
  final dispTag = host.dispatchJson(clockObj, 'demo', '{"tag":"Ping","seq":1}') is runtime.BoringOk ? 'Ok' : 'Err';
  final loadTag = host.loadOrReload(fsObj, clockObj, pathObj) is runtime.BoringOk ? 'Ok' : 'Err';
  final rapTag = reloadAndPing(host, fsObj, clockObj, pathObj, 'DEMO') is runtime.BoringOk ? 'Ok' : 'Err';
  print('valid=$pvS;bad=$pbS;align=${isAligned4(16)},${isAligned4(18)};u32=$uOkS,$uErrS;dec=$decBadS;sh=$shSig,$shCnt,$shBody;ck=$ck;host=$findTag,$dispTag,$loadTag,$rapTag');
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
import {
  SnakeOrderRow, requireSafeMethod, parseUserOrderParams, scanRouteParams,
  defaultServerConfig, mapOrderRowToCamel, toPublicOrderDto,
  extractOrderSearchFields, indexOrderSearchFields, lookupOrdersBounded, handleGetOrder
} from "./tw_48_type_level_router_and_orm.ts";
const g = requireSafeMethod("GET");
const d = requireSafeMethod("DELETE");
const ok = parseUserOrderParams("/users/u42/orders/o99");
const em = parseUserOrderParams("/users//orders/o99");
const bd = parseUserOrderParams("/items/u42/orders/o99");
const scanOk = scanRouteParams("/a/:x", "/a/1");
const scanBad = scanRouteParams("/a/:x", "/a");
const cfg = defaultServerConfig();
const cfgTag = cfg.port === 8080 && cfg.maxLookups === 64 ? "Ok" : "Bad";
const row = new SnakeOrderRow("o99", "alice@example.com", 4200n, 1000n, "audit");
const badRow = new SnakeOrderRow("o99", "", 4200n, 1000n, "audit");
const mOk = mapOrderRowToCamel(row);
const mErr = mapOrderRowToCamel(badRow);
const pub = mOk.ok ? toPublicOrderDto(mOk.value) : null;
const sf = pub !== null ? extractOrderSearchFields(pub) : null;
const ix = sf !== null ? indexOrderSearchFields(sf) : null;
const cache = { lookupOrder: (id: string) => id === "o99" ? row : null };
const lkOk = lookupOrdersBounded(cache, ["o99", "missing"], 4);
const lkErr = lookupOrdersBounded(cache, ["o99", "o2"], 1);
const hOk = handleGetOrder(cache, cfg, "GET", "/users/u42/orders/o99");
const hErr = handleGetOrder(cache, cfg, "GET", "/users/u42/orders/o404");
const mapS = `${mOk.ok ? "Ok" : "Err"},${mErr.ok ? "Ok" : "Err"}`;
const dtoS = pub !== null && sf !== null && ix !== null && ix.ok ? `${pub.orderId},${sf.customerEmail},${ix.value.length}` : "Err";
const lkS = `${lkOk.ok ? lkOk.value.length : "Err"},${lkErr.ok ? "Ok" : "Err"}`;
const hS = `${hOk.ok ? `${hOk.value.status}:${hOk.value.port}:${hOk.value.searchTerms.length}` : "Err"},${hErr.ok ? "Ok" : "Err"}`;
console.log(`get=${g.ok ? "Ok" : "Err"};del=${d.ok ? "Ok" : "Err"};ok=${ok.ok ? "Ok" : "Err"};empty=${em.ok ? "Ok" : "Err"};bad=${bd.ok ? "Ok" : "Err"};scanOk=${scanOk.ok ? "Ok" : "Err"};scanBad=${scanBad.ok ? "Ok" : "Err"};cfg=${cfgTag};map=${mapS};dto=${dtoS};lk=${lkS};h=${hS}`);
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
    val scanOk = if (scanRouteParams("/a/:x", "/a/1") is BoringResult.Ok) "Ok" else "Err"
    val scanBad = if (scanRouteParams("/a/:x", "/a") is BoringResult.Ok) "Ok" else "Err"
    val cfg = defaultServerConfig()
    val cfgTag = if (cfg.port.toInt() == 8080 && cfg.maxLookups == 64) "Ok" else "Bad"
    val row = SnakeOrderRow("o99", "alice@example.com", 4200L, 1000L, "audit")
    val badRow = SnakeOrderRow("o99", "", 4200L, 1000L, "audit")
    val mOk = mapOrderRowToCamel(row)
    val mErr = mapOrderRowToCamel(badRow)
    val mapS = "${if (mOk is BoringResult.Ok) "Ok" else "Err"},${if (mErr is BoringResult.Ok) "Ok" else "Err"}"
    val dtoS = if (mOk is BoringResult.Ok) {
        val pub = toPublicOrderDto(mOk.value)
        val sf = extractOrderSearchFields(pub)
        val ix = indexOrderSearchFields(sf)
        if (ix is BoringResult.Ok) "${pub.orderId},${sf.customerEmail},${ix.value.size}" else "Err"
    } else "Err"
    val cache = object : RouteIndexCache {
        override fun lookupOrder(orderId: String): Option<SnakeOrderRow> =
            if (orderId == "o99") Option.Some(row) else Option.None
    }
    val lkOk = lookupOrdersBounded(cache, mutableListOf("o99", "missing"), 4)
    val lkErr = lookupOrdersBounded(cache, mutableListOf("o99", "o2"), 1)
    val lkS = "${if (lkOk is BoringResult.Ok) lkOk.value.size.toString() else "Err"},${if (lkErr is BoringResult.Ok) "Ok" else "Err"}"
    val hOk = handleGetOrder(cache, cfg, "GET", "/users/u42/orders/o99")
    val hErr = handleGetOrder(cache, cfg, "GET", "/users/u42/orders/o404")
    val hS = "${if (hOk is BoringResult.Ok) "${hOk.value.status}:${hOk.value.port}:${hOk.value.searchTerms.size}" else "Err"},${if (hErr is BoringResult.Ok) "Ok" else "Err"}"
    println("get=$g;del=$d;ok=$ok;empty=$em;bad=$bd;scanOk=$scanOk;scanBad=$scanBad;cfg=$cfgTag;map=$mapS;dto=$dtoS;lk=$lkS;h=$hS")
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
    use crate::tw_48_type_level_router_and_orm::{
        RouteIndexCache, SnakeOrderRow, default_server_config, extract_order_search_fields,
        handle_get_order, index_order_search_fields, lookup_orders_bounded,
        map_order_row_to_camel, parse_user_order_params, require_safe_method,
        scan_route_params, to_public_order_dto,
    };
    struct C(SnakeOrderRow);
    impl RouteIndexCache for C {
        fn __as_any(&self) -> &dyn std::any::Any where Self: 'static { self }
        fn lookup_order(&self, order_id: String) -> Option<SnakeOrderRow> {
            if order_id == "o99" { Some(self.0.clone()) } else { None }
        }
    }
    #[test]
    fn run_parity_48() {
        let g = if require_safe_method("GET".to_string()).is_ok() { "Ok" } else { "Err" };
        let d = if require_safe_method("DELETE".to_string()).is_ok() { "Ok" } else { "Err" };
        let ok = if parse_user_order_params("/users/u42/orders/o99").is_ok() { "Ok" } else { "Err" };
        let em = if parse_user_order_params("/users//orders/o99").is_ok() { "Ok" } else { "Err" };
        let bd = if parse_user_order_params("/items/u42/orders/o99").is_ok() { "Ok" } else { "Err" };
        let scan_ok = if scan_route_params("/a/:x", "/a/1").is_ok() { "Ok" } else { "Err" };
        let scan_bad = if scan_route_params("/a/:x", "/a").is_ok() { "Ok" } else { "Err" };
        let cfg = default_server_config();
        let cfg_tag = if cfg.port == 8080 && cfg.max_lookups == 64 { "Ok" } else { "Bad" };
        let row = SnakeOrderRow { order_id: "o99".to_string(), customer_email: "alice@example.com".to_string(), total_cents: 4200, created_at_ms: 1000, internal_audit_note: "audit".to_string() };
        let bad_row = SnakeOrderRow { order_id: "o99".to_string(), customer_email: "".to_string(), total_cents: 4200, created_at_ms: 1000, internal_audit_note: "audit".to_string() };
        let m_ok = map_order_row_to_camel(&row);
        let m_err = map_order_row_to_camel(&bad_row);
        let map_s = format!("{},{}", if m_ok.is_ok() { "Ok" } else { "Err" }, if m_err.is_ok() { "Ok" } else { "Err" });
        let dto_s = match m_ok {
            Ok(ref camel) => {
                let pub_dto = to_public_order_dto(camel);
                let sf = extract_order_search_fields(&pub_dto);
                match index_order_search_fields(&sf) {
                    Ok(ix) => format!("{},{},{}", pub_dto.order_id, sf.customer_email, ix.len()),
                    Err(_) => "Err".to_string(),
                }
            }
            Err(_) => "Err".to_string(),
        };
        let cache = std::rc::Rc::new(std::cell::RefCell::new(C(row)));
        let lk_ok = lookup_orders_bounded(cache.clone(), &vec!["o99".to_string(), "missing".to_string()], 4);
        let lk_err = lookup_orders_bounded(cache.clone(), &vec!["o99".to_string(), "o2".to_string()], 1);
        let lk_s = format!("{},{}", match lk_ok { Ok(v) => v.len().to_string(), Err(_) => "Err".to_string() }, if lk_err.is_ok() { "Ok" } else { "Err" });
        let h_ok = handle_get_order(cache.clone(), &cfg, "GET".to_string(), "/users/u42/orders/o99");
        let h_err = handle_get_order(cache, &cfg, "GET".to_string(), "/users/u42/orders/o404");
        let h_s = format!("{},{}", match h_ok { Ok(r) => format!("{}:{}:{}", r.status, r.port, r.search_terms.len()), Err(_) => "Err".to_string() }, if h_err.is_ok() { "Ok" } else { "Err" });
        println!("PARITY_OUT:get={};del={};ok={};empty={};bad={};scanOk={};scanBad={};cfg={};map={};dto={};lk={};h={}", g, d, ok, em, bd, scan_ok, scan_bad, cfg_tag, map_s, dto_s, lk_s, h_s);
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
final class ParityCache48: RouteIndexCache {
    let row: SnakeOrderRow
    init(_ row: SnakeOrderRow) { self.row = row }
    func lookupOrder(_ orderId: String) -> Option<SnakeOrderRow> {
        return orderId == "o99" ? .Some(row) : .None
    }
}
let cfg = defaultServerConfig()
let cfgTag = (cfg.port == 8080 && cfg.maxLookups == 64) ? "Ok" : "Bad"
let row = SnakeOrderRow(order_id: "o99", customer_email: "alice@example.com", total_cents: 4200, created_at_ms: 1000, internal_audit_note: "audit")
let badRow = SnakeOrderRow(order_id: "o99", customer_email: "", total_cents: 4200, created_at_ms: 1000, internal_audit_note: "audit")
let mOk = mapOrderRowToCamel(row)
let mErr = mapOrderRowToCamel(badRow)
let mapS = "\(tag(mOk)),\(tag(mErr))"
let dtoS: String = {
    switch mOk {
    case .ok(let camel):
        let pub = toPublicOrderDto(camel)
        let sf = extractOrderSearchFields(pub)
        switch indexOrderSearchFields(sf) {
        case .ok(let ix): return "\(pub.orderId),\(sf.customerEmail),\(ix.count)"
        case .err(_): return "Err"
        }
    case .err(_): return "Err"
    }
}()
let cache = ParityCache48(row)
let lkOk = lookupOrdersBounded(cache, ["o99", "missing"], 4)
let lkErr = lookupOrdersBounded(cache, ["o99", "o2"], 1)
let lkOkS: String; switch lkOk { case .ok(let v): lkOkS = "\(v.count)"; case .err(_): lkOkS = "Err" }
let lkS = "\(lkOkS),\(tag(lkErr))"
let hOk = handleGetOrder(cache, cfg, "GET", "/users/u42/orders/o99")
let hErr = handleGetOrder(cache, cfg, "GET", "/users/u42/orders/o404")
let hOkS: String; switch hOk { case .ok(let r): hOkS = "\(r.status):\(r.port):\(r.searchTerms.count)"; case .err(_): hOkS = "Err" }
let hS = "\(hOkS),\(tag(hErr))"
print("get=\(tag(requireSafeMethod("GET")));del=\(tag(requireSafeMethod("DELETE")));ok=\(tag(parseUserOrderParams("/users/u42/orders/o99")));empty=\(tag(parseUserOrderParams("/users//orders/o99")));bad=\(tag(parseUserOrderParams("/items/u42/orders/o99")));scanOk=\(tag(scanRouteParams("/a/:x", "/a/1")));scanBad=\(tag(scanRouteParams("/a/:x", "/a")));cfg=\(cfgTag);map=\(mapS);dto=\(dtoS);lk=\(lkS);h=\(hS)")
EOF
  SW_48="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/48-type-level-router-and-orm" -name '*.swift' ! -name 'Package.swift' | sort) "$TMPDIR/parity/sw_48_src/main.swift" -o "$TMPDIR/parity/sw_48" >"$TMPDIR/parity/sw_48.log" 2>&1; then
    SW_48="$("$TMPDIR/parity/sw_48" 2>&1 | tail -n1)"
  else
    SW_48="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_48.log" || head -n1 "$TMPDIR/parity/sw_48.log")"
  fi

  cat > "$TMPDIR/gen/dart/48-type-level-router-and-orm/parity_48.dart" << 'EOF'
import 'package:fixnum/fixnum.dart' show Int64;
import 'lib/runtime.dart' as runtime;
import 'lib/tw_48_type_level_router_and_orm.dart';
import 'lib/__beep_builtins__.dart';
class _C implements RouteIndexCache {
  final SnakeOrderRow row;
  _C(this.row);
  @override
  Option<SnakeOrderRow> lookupOrder(String orderId) => orderId == 'o99' ? Some(row) : None();
}
void main() {
  String t(Object r) => r is runtime.BoringOk ? 'Ok' : 'Err';
  final cfg = defaultServerConfig();
  final cfgTag = (cfg.port == 8080 && cfg.maxLookups == 64) ? 'Ok' : 'Bad';
  final row = SnakeOrderRow(order_id: 'o99', customer_email: 'alice@example.com', total_cents: Int64(4200), created_at_ms: Int64(1000), internal_audit_note: 'audit');
  final badRow = SnakeOrderRow(order_id: 'o99', customer_email: '', total_cents: Int64(4200), created_at_ms: Int64(1000), internal_audit_note: 'audit');
  final mOk = mapOrderRowToCamel(row);
  final mErr = mapOrderRowToCamel(badRow);
  final mapS = '${t(mOk)},${t(mErr)}';
  var dtoS = 'Err';
  if (mOk is runtime.BoringOk<CamelOrderDto, RouteErr>) {
    final pub = toPublicOrderDto(mOk.value);
    final sf = extractOrderSearchFields(pub);
    final ix = indexOrderSearchFields(sf);
    if (ix is runtime.BoringOk<List<String>, RouteErr>) {
      dtoS = '${pub.orderId},${sf.customerEmail},${ix.value.length}';
    }
  }
  final cache = _C(row);
  final lkOk = lookupOrdersBounded(cache, ['o99', 'missing'], 4);
  final lkErr = lookupOrdersBounded(cache, ['o99', 'o2'], 1);
  final lkOkS = lkOk is runtime.BoringOk<List<SnakeOrderRow>, RouteErr> ? lkOk.value.length.toString() : 'Err';
  final lkS = '$lkOkS,${t(lkErr)}';
  final hOk = handleGetOrder(cache, cfg, 'GET', '/users/u42/orders/o99');
  final hErr = handleGetOrder(cache, cfg, 'GET', '/users/u42/orders/o404');
  final hOkS = hOk is runtime.BoringOk<HttpResponse, RouteErr> ? '${hOk.value.status}:${hOk.value.port}:${hOk.value.searchTerms.length}' : 'Err';
  final hS = '$hOkS,${t(hErr)}';
  print('get=${t(requireSafeMethod('GET'))};del=${t(requireSafeMethod('DELETE'))};ok=${t(parseUserOrderParams('/users/u42/orders/o99'))};empty=${t(parseUserOrderParams('/users//orders/o99'))};bad=${t(parseUserOrderParams('/items/u42/orders/o99'))};scanOk=${t(scanRouteParams('/a/:x', '/a/1'))};scanBad=${t(scanRouteParams('/a/:x', '/a'))};cfg=$cfgTag;map=$mapS;dto=$dtoS;lk=$lkS;h=$hS');
}
EOF
  DT_48="$(dart run "$TMPDIR/gen/dart/48-type-level-router-and-orm/parity_48.dart" 2>&1 | tail -n1)"

  check_parity_6 "48-type-level-router-and-orm" "$VM_48" "$TS_48" "$KT_48" "$RS_48" "$SW_48" "$DT_48"
else
  echo "FAIL parity 48-type-level-router-and-orm [missing TS output]"
  PARITY_FAIL=$((PARITY_FAIL + 1))
fi

echo "TYPECHECK_ONLY 37-type-vm-prebake (fns=0, excluded from runtime parity denominator)"
COV_RC=0
COV_OUTPUT="$(python3 - "$REPO_ROOT" "$REPO_ROOT/tools/brbr-verify/verify-beep-trywrites-batch2.sh" "$PASSED_PARITY_STEMS" << 'PY'
import pathlib, re, sys

repo_root = pathlib.Path(sys.argv[1])
script_text = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
passed_stems = set(sys.argv[3].split())

samples = [
    "40-generic-enum-and-grid",
    "42-tiqian-zero-copy-capability",
    "43-ledger-settlement",
    "44-generic-projection-export",
    "47-plugin-host-bbc-loader",
    "48-type-level-router-and-orm",
]

marker = "=== [4/4] 6-end runtime parity"
parity_section = script_text.split(marker, 1)[1] if marker in script_text else script_text
parity_section = parity_section.split('echo "TYPECHECK_ONLY', 1)[0]
parity_code = "\n".join(
    ln for ln in parity_section.splitlines() if not ln.lstrip().startswith("#")
)

def extract_top_level_fns(path: pathlib.Path):
    text = path.read_text(encoding="utf-8")
    fns = {}
    iface_sigs = 0
    in_iface = False
    depth = 0
    cur_fn = None
    cur_body = []
    for raw in text.splitlines():
        line = raw.split("//", 1)[0]
        stripped = line.strip()
        if not stripped:
            continue
        if depth == 0 and re.match(r"^(pub\s+)?interface\b", stripped):
            in_iface = True
        m = re.match(r"^(?:pub\s+)?fn\s+([a-zA-Z_][a-zA-Z0-9_]*)", stripped)
        if m and depth == 0 and not in_iface:
            cur_fn = m.group(1)
            cur_body = [stripped]
        elif m and in_iface and depth == 1:
            iface_sigs += 1
        elif cur_fn is not None:
            cur_body.append(stripped)
        depth += line.count("{") - line.count("}")
        if depth <= 0:
            depth = 0
            in_iface = False
            if cur_fn is not None:
                fns[cur_fn] = "\n".join(cur_body)
                cur_fn = None
                cur_body = []
    return fns, iface_sigs

def reachable_fns(fns, direct):
    seen = set(direct)
    stack = list(direct)
    while stack:
        fn = stack.pop()
        body = fns.get(fn, "")
        after_sig = body.split("\n", 1)[1] if "\n" in body else ""
        for other in fns:
            if other not in seen and re.search(rf"\b{re.escape(other)}\b", after_sig):
                seen.add(other)
                stack.append(other)
    return seen

cov_fail = 0
b2_called = 0
b2_direct = 0
b2_declared = 0
for stem in samples:
    src = repo_root / "packages" / "beep" / "trywrites" / f"{stem}.beep"
    fns, iface_sigs = extract_top_level_fns(src)
    n_decl = len(fns)
    b2_declared += n_decl
    if stem in passed_stems:
        direct = {fn for fn in fns if re.search(rf"\b{re.escape(fn)}(?:__[A-Za-z0-9_]+)?\s*\(", parity_code)}
        reach = reachable_fns(fns, direct)
        n_dir = len(direct)
        n_reach = len(reach)
        uncalled = sorted(set(fns) - reach)
    else:
        n_dir = 0
        n_reach = 0
        uncalled = sorted(fns)
    b2_direct += n_dir
    b2_called += n_reach
    fpct = (n_reach * 100 // n_decl) if n_decl > 0 else 0
    extras = []
    if iface_sigs > 0:
        extras.append(f"interface_sigs={iface_sigs}")
    if uncalled:
        extras.append(f"uncalled={','.join(uncalled)}")
    extra_s = (" " + " ".join(extras)) if extras else ""
    status = "pass" if stem in passed_stems else "not_passed"
    print(f"PARITY_COVERAGE_FILE batch2 {stem} status={status} direct={n_dir} called={n_reach} declared={n_decl} pct={fpct}%{extra_s}")
    if n_decl >= 5 and fpct < 75:
        fid = stem.split("-", 1)[0]
        print(f"FAIL coverage batch2 file {fid} ({stem}) pct={fpct}% < 75%")
        cov_fail = 1

b2_pct = (b2_called * 100 // b2_declared) if b2_declared > 0 else 0
print(f"PARITY_COVERAGE batch2 direct={b2_direct} called={b2_called} declared={b2_declared} pct={b2_pct}% typecheck_only=37-type-vm-prebake")
if b2_pct < 85:
    print(f"FAIL coverage batch2 total pct={b2_pct}% < 85%")
    cov_fail = 1
print(f"COV_FAIL={cov_fail}")
PY
)" || COV_RC=$?
printf '%s\n' "$COV_OUTPUT" | grep -v '^COV_FAIL='
COV_FAIL="$(printf '%s\n' "$COV_OUTPUT" | sed -n 's/^COV_FAIL=//p' | tail -n1)"
COV_FAIL="${COV_FAIL:-1}"
if [ "$COV_RC" -ne 0 ]; then
  echo "FAIL coverage batch2 analyzer exited with rc=$COV_RC"
  COV_FAIL=1
fi
echo "PARITY SUMMARY: pass=$PARITY_PASS fail=$PARITY_FAIL"
echo "MATRIX SUMMARY: pass=$PASS_COUNT fail=$FAIL_COUNT total=$((PASS_COUNT + FAIL_COUNT)) sync_exit=$SYNC_EXIT parity_pass=$PARITY_PASS parity_fail=$PARITY_FAIL"
if [ "$SYNC_EXIT" -ne 0 ] || [ "$FAIL_COUNT" -ne 0 ] || [ "$PARITY_FAIL" -ne 0 ] || [ "$COV_FAIL" -ne 0 ]; then
  exit 1
fi

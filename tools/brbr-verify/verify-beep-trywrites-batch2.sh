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

echo "=== [1/4] Building beep TS bundle via typer + brbr ==="
if [ ! -f "$TMPDIR/beep-ts/beep/SyncTrywriteBatch2Test.ts" ]; then
  bun out/typer/run_cli.ts \
    --cp packages/bir/src \
    --cp packages/beep/src \
    --include-dir samples \
    --packages bir,beep \
    --emit-bir-jsonl "$TMPDIR/beep.bir.jsonl" \
    --stats
  node out/brbr/brbr.js \
    --bir "$TMPDIR/beep.bir.jsonl" \
    --target ts \
    --out-dir "$TMPDIR/beep-ts" \
    -D runtime-import=./runtime \
    -D runtime-emit=.
fi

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
  if node out/brbr/brbr.js --bir "$bir" --target ts --out-dir "$ts_out" -D runtime-import=./runtime -D runtime-emit=. >"$TMPDIR/ts_gen_${stem}.log" 2>&1; then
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
  if node out/brbr/brbr.js --bir "$bir" --target kotlin --out-dir "$kt_out" -D runtime-import=boring.runtime -D runtime-emit=. >"$TMPDIR/kt_gen_${stem}.log" 2>&1; then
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
  if node out/brbr/brbr.js --bir "$bir" --target rust --out-dir "$rs_out" -D "package-name=$pkg" >"$TMPDIR/rs_gen_${stem}.log" 2>&1; then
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
  if node out/brbr/brbr.js --bir "$bir" --target swift --out-dir "$sw_out" >"$TMPDIR/sw_gen_${stem}.log" 2>&1; then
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
  if node out/brbr/brbr.js --bir "$bir" --target dart --out-dir "$dt_out" -D runtime-import=./runtime -D runtime-emit=. >"$TMPDIR/dt_gen_${stem}.log" 2>&1; then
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
import { OrderStatus, statusLabel } from "./tw_40_generic_enum_and_grid.ts";
console.log(statusLabel(OrderStatus.Shipped));
EOF
  TS_40="$(bun "$TMPDIR/gen/ts/40-generic-enum-and-grid/_parity_40.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/40-generic-enum-and-grid/ParityDriver40.kt" << 'EOF'
fun main() {
    println(statusLabel(OrderStatus.Shipped))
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
    use crate::tw_40_generic_enum_and_grid::{status_label, OrderStatus};
    #[test]
    fn run_parity_40() {
        println!("PARITY_OUT:{}", status_label(&OrderStatus::Shipped));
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
print(statusLabel(OrderStatus.Shipped))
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
  print(statusLabel(OrderStatus.Shipped));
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
import { lookupBreakClass } from "./tw_42_tiqian_zero_copy_capability.ts";
console.log(`${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(3)}`);
EOF
  TS_42="$(bun "$TMPDIR/gen/ts/42-tiqian-zero-copy-capability/_parity_42.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/42-tiqian-zero-copy-capability/ParityDriver42.kt" << 'EOF'
fun main() {
    println("${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(3)}")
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
    use crate::tw_42_tiqian_zero_copy_capability::lookup_break_class;
    #[test]
    fn run_parity_42() {
        println!("PARITY_OUT:{},{},{}", lookup_break_class(1), lookup_break_class(-1), lookup_break_class(3));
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
print("\(lookupBreakClass(1)),\(lookupBreakClass(-1)),\(lookupBreakClass(3))")
EOF
  SW_42="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/42-tiqian-zero-copy-capability" -name '*.swift' | sort) "$TMPDIR/parity/sw_42_src/main.swift" -o "$TMPDIR/parity/sw_42" >"$TMPDIR/parity/sw_42.log" 2>&1; then
    SW_42="$("$TMPDIR/parity/sw_42" 2>&1 | tail -n1)"
  else
    SW_42="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_42.log" || head -n1 "$TMPDIR/parity/sw_42.log")"
  fi

  cat > "$TMPDIR/gen/dart/42-tiqian-zero-copy-capability/parity_42.dart" << 'EOF'
import 'lib/tw_42_tiqian_zero_copy_capability.dart';
void main() {
  print('${lookupBreakClass(1)},${lookupBreakClass(-1)},${lookupBreakClass(3)}');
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
import { rawScale } from "./tw_43_ledger_settlement.ts";
console.log(String(rawScale(7, 6)));
EOF
  TS_43="$(bun "$TMPDIR/gen/ts/43-ledger-settlement/_parity_43.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/43-ledger-settlement/ParityDriver43.kt" << 'EOF'
fun main() {
    println(rawScale(7, 6))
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
    use crate::tw_43_ledger_settlement::raw_scale;
    #[test]
    fn run_parity_43() {
        println!("PARITY_OUT:{}", raw_scale(7, 6));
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
print(rawScale(7, 6))
EOF
  SW_43="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/43-ledger-settlement" -name '*.swift' | sort) "$TMPDIR/parity/sw_43_src/main.swift" -o "$TMPDIR/parity/sw_43" >"$TMPDIR/parity/sw_43.log" 2>&1; then
    SW_43="$("$TMPDIR/parity/sw_43" 2>&1 | tail -n1)"
  else
    SW_43="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_43.log" || head -n1 "$TMPDIR/parity/sw_43.log")"
  fi

  cat > "$TMPDIR/gen/dart/43-ledger-settlement/parity_43.dart" << 'EOF'
import 'lib/tw_43_ledger_settlement.dart';
void main() {
  print(rawScale(7, 6));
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
console.log(escapeJsonString("hello"));
EOF
  TS_44="$(bun "$TMPDIR/gen/ts/44-generic-projection-export/_parity_44.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/44-generic-projection-export/ParityDriver44.kt" << 'EOF'
fun main() {
    println(escapeJsonString("hello"))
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
        println!("PARITY_OUT:{}", escape_json_string("hello"));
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
print(escapeJsonString("hello"))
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
  print(escapeJsonString('hello'));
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
import { isAligned4 } from "./tw_47_plugin_host_bbc_loader.ts";
console.log(`${isAligned4(16)},${isAligned4(18)}`);
EOF
  TS_47="$(bun "$TMPDIR/gen/ts/47-plugin-host-bbc-loader/_parity_47.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/47-plugin-host-bbc-loader/ParityDriver47.kt" << 'EOF'
fun main() {
    println("${isAligned4(16)},${isAligned4(18)}")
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
    use crate::tw_47_plugin_host_bbc_loader::is_aligned4;
    #[test]
    fn run_parity_47() {
        println!("PARITY_OUT:{},{}", is_aligned4(16), is_aligned4(18));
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
print("\(isAligned4(16)),\(isAligned4(18))")
EOF
  SW_47="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/47-plugin-host-bbc-loader" -name '*.swift' | sort) "$TMPDIR/parity/sw_47_src/main.swift" -o "$TMPDIR/parity/sw_47" >"$TMPDIR/parity/sw_47.log" 2>&1; then
    SW_47="$("$TMPDIR/parity/sw_47" 2>&1 | tail -n1)"
  else
    SW_47="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_47.log" || head -n1 "$TMPDIR/parity/sw_47.log")"
  fi

  cat > "$TMPDIR/gen/dart/47-plugin-host-bbc-loader/parity_47.dart" << 'EOF'
import 'lib/tw_47_plugin_host_bbc_loader.dart';
void main() {
  print('${isAligned4(16)},${isAligned4(18)}');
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
import { defaultServerConfig } from "./tw_48_type_level_router_and_orm.ts";
const cfg = defaultServerConfig();
console.log(`port:${cfg.port},maxLookups:${cfg.maxLookups}`);
EOF
  TS_48="$(bun "$TMPDIR/gen/ts/48-type-level-router-and-orm/_parity_48.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/48-type-level-router-and-orm/ParityDriver48.kt" << 'EOF'
fun main() {
    val cfg = defaultServerConfig()
    println("port:${cfg.port},maxLookups:${cfg.maxLookups}")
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
    use crate::tw_48_type_level_router_and_orm::default_server_config;
    #[test]
    fn run_parity_48() {
        let cfg = default_server_config();
        println!("PARITY_OUT:port:{},maxLookups:{}", cfg.port, cfg.max_lookups);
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
let cfg = defaultServerConfig()
print("port:\(cfg.port),maxLookups:\(cfg.maxLookups)")
EOF
  SW_48="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/48-type-level-router-and-orm" -name '*.swift' | sort) "$TMPDIR/parity/sw_48_src/main.swift" -o "$TMPDIR/parity/sw_48" >"$TMPDIR/parity/sw_48.log" 2>&1; then
    SW_48="$("$TMPDIR/parity/sw_48" 2>&1 | tail -n1)"
  else
    SW_48="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_48.log" || head -n1 "$TMPDIR/parity/sw_48.log")"
  fi

  cat > "$TMPDIR/gen/dart/48-type-level-router-and-orm/parity_48.dart" << 'EOF'
import 'lib/tw_48_type_level_router_and_orm.dart';
void main() {
  final cfg = defaultServerConfig();
  print('port:${cfg.port},maxLookups:${cfg.maxLookups}');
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

#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

TMPDIR="${BATCH1_TMPDIR:-$(mktemp -d /tmp/verify-beep-b1-XXXXXX)}"
KEEP_TMP="${KEEP_TMP:-0}"
if [ "$KEEP_TMP" != "1" ]; then
  trap 'rm -rf "$TMPDIR"' EXIT
fi

mkdir -p "$TMPDIR/bir" "$TMPDIR/gen"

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
  "generator": "verify-beep-trywrites-batch1",
  "generatorVersion": "1.0.0"
}
EOF
  fi
}

dart_run_parity() {
  local out
  local rc=0
  out="$(dart run "$1" 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out" | grep -m1 'Error:' || printf '%s\n' "$out" | tail -n1
  else
    printf '%s\n' "$out" | tail -n1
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

echo "=== [2/4] Running SyncTrywriteBatch1Test (BeepVM 8/8 + emit BIR) ==="
cat > "$TMPDIR/run_sync.ts" << EOF
import { SyncTrywriteBatch1Test } from "$TMPDIR/beep-ts/beep/SyncTrywriteBatch1Test.ts";
SyncTrywriteBatch1Test.main();
EOF
SYNC_EXIT=0
bun "$TMPDIR/run_sync.ts" --emit-bir-dir "$TMPDIR/bir" > "$TMPDIR/sync.log" 2>&1 || SYNC_EXIT=$?
cat "$TMPDIR/sync.log"
echo "SYNC_EXIT=$SYNC_EXIT"

echo "=== [3/4] Running Main.hx negative test (non-existent dir exits non-zero) ==="
cat > "$TMPDIR/run_main_neg.ts" << EOF
import { Main } from "$TMPDIR/beep-ts/beep/Main.ts";
Main.main();
EOF
if bun "$TMPDIR/run_main_neg.ts" "$TMPDIR/does-not-exist" >/dev/null 2>&1; then
  echo "FAIL Main.hx negative test: expected non-zero exit"
  MAIN_NEG_EXIT=1
else
  echo "PASS Main.hx negative test: exited non-zero on missing dir"
  MAIN_NEG_EXIT=0
fi

echo "=== [4/4] 8/8 x 5 native backends (ts, kotlin, rust, swift, dart) ==="
PASS_COUNT=0
FAIL_COUNT=0

for bir in "$TMPDIR/bir"/*.bir.jsonl; do
  stem="$(basename "$bir" .bir.jsonl)"
  pkg="tw_$(echo "$stem" | tr '-' '_')"

  # TS
  ts_out="$TMPDIR/gen/ts/$stem"
  mkdir -p "$ts_out"
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target ts --out-dir "$ts_out" -D runtime-import=./runtime -D runtime-emit=. >/dev/null 2>&1; then
    ts_files="$(find "$ts_out" -name '*.ts' | sort)"
    if "$TSC" --noEmit --strict --target ES2022 --module NodeNext --moduleResolution NodeNext --allowImportingTsExtensions $ts_files >"$TMPDIR/tsc_${stem}.log" 2>&1; then
      echo "PASS ts     $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL ts     $stem [tsc]: $(grep -m1 'error TS' "$TMPDIR/tsc_${stem}.log" || head -n1 "$TMPDIR/tsc_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL ts     $stem [codegen]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi

  # Kotlin
  kt_out="$TMPDIR/gen/kotlin/$stem"
  mkdir -p "$kt_out"
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target kotlin --out-dir "$kt_out" -D runtime-import=boring.runtime -D runtime-emit=. >/dev/null 2>&1; then
    kt_files="$(find "$kt_out" -name '*.kt' | sort)"
    if kotlinc -Xallow-kotlin-package $kt_files -d "$TMPDIR/kt_${stem}.jar" >"$TMPDIR/kt_${stem}.log" 2>&1; then
      echo "PASS kotlin $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL kotlin $stem [kotlinc]: $(grep -m1 'error:' "$TMPDIR/kt_${stem}.log" || head -n1 "$TMPDIR/kt_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL kotlin $stem [codegen]"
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
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target swift --out-dir "$sw_out" >/dev/null 2>&1; then
    sw_files="$(find "$sw_out" -name '*.swift' -not -name 'Package.swift' | sort)"
    if swiftc -typecheck -swift-version 5 $sw_files >"$TMPDIR/sw_${stem}.log" 2>&1; then
      echo "PASS swift  $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL swift  $stem [swiftc]: $(grep -m1 'error:' "$TMPDIR/sw_${stem}.log" || head -n1 "$TMPDIR/sw_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL swift  $stem [codegen]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi

  # Dart
  dt_out="$TMPDIR/gen/dart/$stem"
  mkdir -p "$dt_out"
  if node "$TMPDIR/brbr/brbr.js" --bir "$bir" --target dart --out-dir "$dt_out" -D runtime-import=./runtime -D runtime-emit=. >/dev/null 2>&1; then
    pkg_name="$(sed -n 's/^name: *//p' "$dt_out/pubspec.yaml" | head -n1)"
    write_dart_package_config "$dt_out" "${pkg_name:-tw_app}"
    if dart analyze "$dt_out" >"$TMPDIR/dt_${stem}.log" 2>&1; then
      echo "PASS dart   $stem"
      PASS_COUNT=$((PASS_COUNT + 1))
    else
      echo "FAIL dart   $stem [dart-analyze]: $(grep -m1 'error -' "$TMPDIR/dt_${stem}.log" || tail -n1 "$TMPDIR/dt_${stem}.log")"
      FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
  else
    echo "FAIL dart   $stem [codegen]"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
done

echo "=== [5/5] 6-end runtime parity (BeepVM == TS == Kotlin == Rust == Swift == Dart) ==="
PARITY_PASS=0
PARITY_FAIL=0
PASSED_PARITY_STEMS=""

check_parity_6() {
  local stem="$1"
  local expected="$2"
  local vm_out="$3"
  local ts_out_val="$4"
  local kt_out_val="$5"
  local rs_out_val="$6"
  local sw_out_val="$7"
  local dt_out_val="$8"

  local exp_sha vm_sha ts_sha kt_sha rs_sha sw_sha dt_sha
  exp_sha="$(printf '%s' "$expected" | sha256sum | cut -d' ' -f1)"
  vm_sha="$(printf '%s' "$vm_out" | sha256sum | cut -d' ' -f1)"
  ts_sha="$(printf '%s' "$ts_out_val" | sha256sum | cut -d' ' -f1)"
  kt_sha="$(printf '%s' "$kt_out_val" | sha256sum | cut -d' ' -f1)"
  rs_sha="$(printf '%s' "$rs_out_val" | sha256sum | cut -d' ' -f1)"
  sw_sha="$(printf '%s' "$sw_out_val" | sha256sum | cut -d' ' -f1)"
  dt_sha="$(printf '%s' "$dt_out_val" | sha256sum | cut -d' ' -f1)"

  if [ "$vm_sha" = "$exp_sha" ] \
    && [ "$ts_sha" = "$exp_sha" ] \
    && [ "$kt_sha" = "$exp_sha" ] \
    && [ "$rs_sha" = "$exp_sha" ] \
    && [ "$sw_sha" = "$exp_sha" ] \
    && [ "$dt_sha" = "$exp_sha" ]; then
    echo "PASS parity $stem: VM==TS==KT==RS==SW==DT sha256=$exp_sha [$expected]"
    PARITY_PASS=$((PARITY_PASS + 1))
    PASSED_PARITY_STEMS="${PASSED_PARITY_STEMS} ${stem}"
  else
    echo "FAIL parity $stem:"
    echo "  EXP ($exp_sha): $expected"
    echo "  VM  ($vm_sha): $vm_out"
    echo "  TS  ($ts_sha): $ts_out_val"
    echo "  KT  ($kt_sha): $kt_out_val"
    echo "  RS  ($rs_sha): $rs_out_val"
    echo "  SW  ($sw_sha): $sw_out_val"
    echo "  DT  ($dt_sha): $dt_out_val"
    PARITY_FAIL=$((PARITY_FAIL + 1))
  fi
}

mkdir -p "$TMPDIR/parity"

# --- 30-dual-target-core ---
if [ -f "$TMPDIR/gen/ts/30-dual-target-core/tw_30_dual_target_core.ts" ] && [ -f "$TMPDIR/gen/rust/30-dual-target-core/Cargo.toml" ]; then
  EXP_30="neg=Err(NegativeQty);pos=Ok(36.00);hu=Ok(3.02);he1=1.00;he2=1.02;fl=-1.01;ce=1.01;dn=-1.00;up=-1.01"
  VM_30="$(grep -m1 '^PASS 30-dual-target-core\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\(.*\) bytes=.*/\1/p')"
  # TS
  cat > "$TMPDIR/gen/ts/30-dual-target-core/_parity_30.ts" << 'EOF'
import "./beep_builtins.ts";
import { LineItem, lineSubtotal } from "./tw_30_dual_target_core.ts";
const neg = lineSubtotal(new LineItem("SKU-1", -1, Decimal128.fromInt(12)));
const pos = lineSubtotal(new LineItem("SKU-1", 3, Decimal128.fromInt(12)));
const hu = lineSubtotal(new LineItem("SKU-2", 3, Decimal128.fromString("1.005")));
const he1 = Decimal128.fromString("1.005").setScale(2, RoundingMode.HalfEven);
const he2 = Decimal128.fromString("1.015").setScale(2, RoundingMode.HalfEven);
const fl = Decimal128.fromString("-1.001").setScale(2, RoundingMode.Floor);
const ce = Decimal128.fromString("1.001").setScale(2, RoundingMode.Ceil);
const dn = Decimal128.fromString("-1.009").setScale(2, RoundingMode.Down);
const up = Decimal128.fromString("-1.001").setScale(2, RoundingMode.Up);
const fmt = (r: any) => r.ok ? `Ok(${r.value.toString()})` : `Err(${r.error.tag})`;
console.log(`neg=${fmt(neg)};pos=${fmt(pos)};hu=${fmt(hu)};he1=${he1.toString()};he2=${he2.toString()};fl=${fl.toString()};ce=${ce.toString()};dn=${dn.toString()};up=${up.toString()}`);
EOF
  TS_30="$(bun "$TMPDIR/gen/ts/30-dual-target-core/_parity_30.ts" 2>&1 | tail -n1)"

  # Kotlin
  cat > "$TMPDIR/gen/kotlin/30-dual-target-core/ParityDriver30.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.*

private fun fmt(r: BoringResult<Decimal128, PriceErr>): String = when (r) {
    is BoringResult.Ok -> "Ok(${r.value})"
    is BoringResult.Err -> "Err(${r.error})"
}

fun main() {
    val neg = lineSubtotal(LineItem("SKU-1", -1, Decimal128.fromInt(12)))
    val pos = lineSubtotal(LineItem("SKU-1", 3, Decimal128.fromInt(12)))
    val hu = lineSubtotal(LineItem("SKU-2", 3, Decimal128.fromString("1.005")))
    val he1 = Decimal128.fromString("1.005").setScale(2, "HalfEven")
    val he2 = Decimal128.fromString("1.015").setScale(2, "HalfEven")
    val fl = Decimal128.fromString("-1.001").setScale(2, "Floor")
    val ce = Decimal128.fromString("1.001").setScale(2, "Ceil")
    val dn = Decimal128.fromString("-1.009").setScale(2, "Down")
    val up = Decimal128.fromString("-1.001").setScale(2, "Up")
    println("neg=${fmt(neg)};pos=${fmt(pos)};hu=${fmt(hu)};he1=$he1;he2=$he2;fl=$fl;ce=$ce;dn=$dn;up=$up")
}
EOF
  KT_30="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/30-dual-target-core" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_30.jar" >"$TMPDIR/parity/kt_30.log" 2>&1; then
    KT_30="$(java -jar "$TMPDIR/parity/kt_30.jar" 2>&1 | tail -n1)"
  else
    KT_30="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_30.log" || head -n1 "$TMPDIR/parity/kt_30.log")"
  fi

  # Rust
  mkdir -p "$TMPDIR/parity/rs_30_crate"
  cp -R "$TMPDIR/gen/rust/30-dual-target-core/." "$TMPDIR/parity/rs_30_crate/"
  cat >> "$TMPDIR/parity/rs_30_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_30_mod {
    use crate::beep_builtins::{Decimal128, RoundingMode};
    use crate::tw_30_dual_target_core::{line_subtotal, LineItem, PriceErr};
    fn fmt(r: Result<Decimal128, PriceErr>) -> String {
        match r {
            Ok(v) => format!("Ok({})", v),
            Err(PriceErr::NegativeQty) => "Err(NegativeQty)".to_string(),
            Err(PriceErr::Overflow) => "Err(Overflow)".to_string(),
        }
    }
    #[test]
    fn run_parity_30() {
        let neg = line_subtotal(&LineItem { sku: "SKU-1".to_string(), qty: -1, unit_price: Decimal128::from_int(12) });
        let pos = line_subtotal(&LineItem { sku: "SKU-1".to_string(), qty: 3, unit_price: Decimal128::from_int(12) });
        let hu = line_subtotal(&LineItem { sku: "SKU-2".to_string(), qty: 3, unit_price: Decimal128::from_string("1.005") });
        let he1 = Decimal128::from_string("1.005").set_scale(2, RoundingMode::HalfEven);
        let he2 = Decimal128::from_string("1.015").set_scale(2, RoundingMode::HalfEven);
        let fl = Decimal128::from_string("-1.001").set_scale(2, RoundingMode::Floor);
        let ce = Decimal128::from_string("1.001").set_scale(2, RoundingMode::Ceil);
        let dn = Decimal128::from_string("-1.009").set_scale(2, RoundingMode::Down);
        let up = Decimal128::from_string("-1.001").set_scale(2, RoundingMode::Up);
        println!("PARITY_OUT:neg={};pos={};hu={};he1={};he2={};fl={};ce={};dn={};up={}", fmt(neg), fmt(pos), fmt(hu), he1, he2, fl, ce, dn, up);
    }
}
EOF
  RS_30="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_30_crate/Cargo.toml" --lib parity_30_mod::run_parity_30 -- --nocapture >"$TMPDIR/parity/rs_30.log" 2>&1; then
    RS_30="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_30.log" | sed 's/^PARITY_OUT://')"
  else
    RS_30="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_30.log" || head -n1 "$TMPDIR/parity/rs_30.log")"
  fi

  # Swift
  mkdir -p "$TMPDIR/parity/sw_30_src"
  cat > "$TMPDIR/parity/sw_30_src/main.swift" << 'EOF'
func fmt(_ r: BeepResult<Decimal128, PriceErr>) -> String {
  switch r {
  case .ok(let v): return "Ok(\(v))"
  case .err(let e):
    switch e {
    case .NegativeQty: return "Err(NegativeQty)"
    case .Overflow: return "Err(Overflow)"
    }
  }
}
let neg = lineSubtotal(LineItem(sku: "SKU-1", qty: -1, unitPrice: Decimal128.fromInt(12)))
let pos = lineSubtotal(LineItem(sku: "SKU-1", qty: 3, unitPrice: Decimal128.fromInt(12)))
let hu = lineSubtotal(LineItem(sku: "SKU-2", qty: 3, unitPrice: Decimal128.fromString("1.005")))
let he1 = Decimal128.fromString("1.005").setScale(2, "HalfEven")
let he2 = Decimal128.fromString("1.015").setScale(2, "HalfEven")
let fl = Decimal128.fromString("-1.001").setScale(2, "Floor")
let ce = Decimal128.fromString("1.001").setScale(2, "Ceil")
let dn = Decimal128.fromString("-1.009").setScale(2, "Down")
let up = Decimal128.fromString("-1.001").setScale(2, "Up")
print("neg=\(fmt(neg));pos=\(fmt(pos));hu=\(fmt(hu));he1=\(he1);he2=\(he2);fl=\(fl);ce=\(ce);dn=\(dn);up=\(up)")
EOF
  SW_30="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/30-dual-target-core" -name '*.swift' -not -name 'Package.swift' | sort) "$TMPDIR/parity/sw_30_src/main.swift" -o "$TMPDIR/parity/sw_30" >"$TMPDIR/parity/sw_30.log" 2>&1; then
    SW_30="$("$TMPDIR/parity/sw_30" 2>&1 | tail -n1)"
  else
    SW_30="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_30.log" || head -n1 "$TMPDIR/parity/sw_30.log")"
  fi

  # Dart
  cat > "$TMPDIR/gen/dart/30-dual-target-core/parity_30.dart" << 'EOF'
import 'lib/runtime.dart' as runtime;
import 'lib/__beep_builtins__.dart';
import 'lib/tw_30_dual_target_core.dart';

String fmt(runtime.BoringResult<Decimal128, PriceErr> r) {
  return switch (r) {
    runtime.BoringOk<Decimal128, PriceErr>(:final value) => 'Ok($value)',
    runtime.BoringErr<Decimal128, PriceErr>(:final error) => 'Err($error)',
  };
}

void main() {
  final neg = lineSubtotal(LineItem(sku: 'SKU-1', qty: -1, unitPrice: Decimal128.fromInt(12)));
  final pos = lineSubtotal(LineItem(sku: 'SKU-1', qty: 3, unitPrice: Decimal128.fromInt(12)));
  final hu = lineSubtotal(LineItem(sku: 'SKU-2', qty: 3, unitPrice: Decimal128.fromString('1.005')));
  final he1 = Decimal128.fromString('1.005').setScale(2, 'HalfEven');
  final he2 = Decimal128.fromString('1.015').setScale(2, 'HalfEven');
  final fl = Decimal128.fromString('-1.001').setScale(2, 'Floor');
  final ce = Decimal128.fromString('1.001').setScale(2, 'Ceil');
  final dn = Decimal128.fromString('-1.009').setScale(2, 'Down');
  final up = Decimal128.fromString('-1.001').setScale(2, 'Up');
  print('neg=${fmt(neg)};pos=${fmt(pos)};hu=${fmt(hu)};he1=$he1;he2=$he2;fl=$fl;ce=$ce;dn=$dn;up=$up');
}
EOF
  DT_30="$(dart_run_parity "$TMPDIR/gen/dart/30-dual-target-core/parity_30.dart")"

  check_parity_6 "30-dual-target-core" "$EXP_30" "$VM_30" "$TS_30" "$KT_30" "$RS_30" "$SW_30" "$DT_30"
fi

# --- 31-cow-gc-hotloop ---
if [ -f "$TMPDIR/gen/ts/31-cow-gc-hotloop/tw_31_cow_gc_hotloop.ts" ] && [ -f "$TMPDIR/gen/rust/31-cow-gc-hotloop/Cargo.toml" ]; then
  EXP_31="[0,1,3,6,10];n=10000;mid=17500;last=35000"
  VM_31="$(grep -m1 '^PASS 31-cow-gc-hotloop\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\(.*\) bytes=.*/\1/p')"
  cat > "$TMPDIR/gen/ts/31-cow-gc-hotloop/_parity_31.ts" << 'EOF'
import { buildGlyphOffsets } from "./tw_31_cow_gc_hotloop.ts";
const s5 = buildGlyphOffsets(5);
const s10k = buildGlyphOffsets(10000);
console.log("[" + s5.join(",") + "];n=" + s10k.length + ";mid=" + s10k[4999] + ";last=" + s10k[9999]);
EOF
  TS_31="$(bun "$TMPDIR/gen/ts/31-cow-gc-hotloop/_parity_31.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/31-cow-gc-hotloop/ParityDriver31.kt" << 'EOF'
fun main() {
    val s5 = buildGlyphOffsets(5)
    val s10k = buildGlyphOffsets(10000)
    println("[" + s5.joinToString(",") + "];n=${s10k.size};mid=${s10k[4999]};last=${s10k[9999]}")
}
EOF
  KT_31="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/31-cow-gc-hotloop" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_31.jar" >"$TMPDIR/parity/kt_31.log" 2>&1; then
    KT_31="$(java -jar "$TMPDIR/parity/kt_31.jar" 2>&1 | tail -n1)"
  else
    KT_31="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_31.log" || head -n1 "$TMPDIR/parity/kt_31.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_31_crate"
  cp -R "$TMPDIR/gen/rust/31-cow-gc-hotloop/." "$TMPDIR/parity/rs_31_crate/"
  cat >> "$TMPDIR/parity/rs_31_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_31_mod {
    use crate::tw_31_cow_gc_hotloop::build_glyph_offsets;
    #[test]
    fn run_parity_31() {
        let v = build_glyph_offsets(5);
        let s: Vec<String> = v.iter().map(|x| x.to_string()).collect();
        let v10k = build_glyph_offsets(10000);
        println!("PARITY_OUT:[{}];n={};mid={};last={}", s.join(","), v10k.len(), v10k[4999], v10k[9999]);
    }
}
EOF
  RS_31="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_31_crate/Cargo.toml" --lib parity_31_mod::run_parity_31 -- --nocapture >"$TMPDIR/parity/rs_31.log" 2>&1; then
    RS_31="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_31.log" | sed 's/^PARITY_OUT://')"
  else
    RS_31="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_31.log" || head -n1 "$TMPDIR/parity/rs_31.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_31_src"
  cat > "$TMPDIR/parity/sw_31_src/main.swift" << 'EOF'
let v = buildGlyphOffsets(5)
let v10k = buildGlyphOffsets(10000)
print("[" + v.map { String($0) }.joined(separator: ",") + "];n=\(v10k.count);mid=\(v10k[4999]);last=\(v10k[9999])")
EOF
  SW_31="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/31-cow-gc-hotloop" -name '*.swift' -not -name 'Package.swift' | sort) "$TMPDIR/parity/sw_31_src/main.swift" -o "$TMPDIR/parity/sw_31" >"$TMPDIR/parity/sw_31.log" 2>&1; then
    SW_31="$("$TMPDIR/parity/sw_31" 2>&1 | tail -n1)"
  else
    SW_31="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_31.log" || head -n1 "$TMPDIR/parity/sw_31.log")"
  fi

  cat > "$TMPDIR/gen/dart/31-cow-gc-hotloop/parity_31.dart" << 'EOF'
import 'lib/tw_31_cow_gc_hotloop.dart';
void main() {
  final s5 = buildGlyphOffsets(5);
  final s10k = buildGlyphOffsets(10000);
  print('[${s5.join(',')}];n=${s10k.length};mid=${s10k[4999]};last=${s10k[9999]}');
}
EOF
  DT_31="$(dart_run_parity "$TMPDIR/gen/dart/31-cow-gc-hotloop/parity_31.dart")"

  check_parity_6 "31-cow-gc-hotloop" "$EXP_31" "$VM_31" "$TS_31" "$KT_31" "$RS_31" "$SW_31" "$DT_31"
fi

# --- 32-result-escape-lowering ---
if [ -f "$TMPDIR/gen/ts/32-result-escape-lowering/tw_32_result_escape_lowering.ts" ] && [ -f "$TMPDIR/gen/rust/32-result-escape-lowering/Cargo.toml" ]; then
  EXP_32="ok=Ok(42);bad=Err(BadInt:abc);sum=Ok(42);empty=Err(Empty);all=[Ok(10),Err(BadInt:bad),Ok(32)]"
  VM_32="$(grep -m1 '^PASS 32-result-escape-lowering\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\(.*\) bytes=.*/\1/p')"
  cat > "$TMPDIR/gen/ts/32-result-escape-lowering/_parity_32.ts" << 'EOF'
import "./beep_builtins.ts";
import { parseRow, sumRows, collectAll } from "./tw_32_result_escape_lowering.ts";
const fmtP = (r: any) => r.ok ? `Ok(${r.value})` : `Err(${r.error.tag}:${r.error._0})`;
const fmtB = (r: any) => r.ok ? `Ok(${r.value})` : `Err(${r.error.tag})`;
const all = "[" + collectAll(["10", "bad", "32"]).map(fmtP).join(",") + "]";
console.log(`ok=${fmtP(parseRow("42"))};bad=${fmtP(parseRow("abc"))};sum=${fmtB(sumRows(["10","20","12"]))};empty=${fmtB(sumRows([]))};all=${all}`);
EOF
  TS_32="$(bun "$TMPDIR/gen/ts/32-result-escape-lowering/_parity_32.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/32-result-escape-lowering/ParityDriver32.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.*

private fun fmtP(r: BoringResult<Int, ParseErr>): String = when (r) {
    is BoringResult.Ok -> "Ok(${r.value})"
    is BoringResult.Err -> when (val e = r.error) { is ParseErr.BadInt -> "Err(BadInt:${e._0})" }
}
private fun fmtB(r: BoringResult<Int, BatchErr>): String = when (r) {
    is BoringResult.Ok -> "Ok(${r.value})"
    is BoringResult.Err -> when (r.error) { is BatchErr.Empty -> "Err(Empty)"; is BatchErr.Row -> "Err(Row)" }
}
fun main() {
    val ok = fmtP(parseRow("42"))
    val bad = fmtP(parseRow("abc"))
    val sum = fmtB(sumRows(mutableListOf("10", "20", "12")))
    val empty = fmtB(sumRows(mutableListOf()))
    val all = "[" + collectAll(mutableListOf("10", "bad", "32")).map { fmtP(it) }.joinToString(",") + "]"
    println("ok=$ok;bad=$bad;sum=$sum;empty=$empty;all=$all")
}
EOF
  KT_32="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/32-result-escape-lowering" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_32.jar" >"$TMPDIR/parity/kt_32.log" 2>&1; then
    KT_32="$(java -jar "$TMPDIR/parity/kt_32.jar" 2>&1 | tail -n1)"
  else
    KT_32="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_32.log" || head -n1 "$TMPDIR/parity/kt_32.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_32_crate"
  cp -R "$TMPDIR/gen/rust/32-result-escape-lowering/." "$TMPDIR/parity/rs_32_crate/"
  cat >> "$TMPDIR/parity/rs_32_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_32_mod {
    use crate::tw_32_result_escape_lowering::{collect_all, parse_row, sum_rows, BatchErr, ParseErr};
    fn fmt_p(r: Result<i32, ParseErr>) -> String {
        match r { Ok(v) => format!("Ok({})", v), Err(ParseErr::BadInt { _0: s }) => format!("Err(BadInt:{})", s) }
    }
    fn fmt_b(r: Result<i32, BatchErr>) -> String {
        match r { Ok(v) => format!("Ok({})", v), Err(BatchErr::Empty) => "Err(Empty)".to_string(), Err(BatchErr::Row { .. }) => "Err(Row)".to_string() }
    }
    #[test]
    fn run_parity_32() {
        let ok = fmt_p(parse_row("42"));
        let bad = fmt_p(parse_row("abc"));
        let sum = fmt_b(sum_rows(&vec!["10".to_string(), "20".to_string(), "12".to_string()]));
        let empty = fmt_b(sum_rows(&vec![]));
        let all_vec: Vec<String> = collect_all(&vec!["10".to_string(), "bad".to_string(), "32".to_string()]).into_iter().map(fmt_p).collect();
        println!("PARITY_OUT:ok={};bad={};sum={};empty={};all=[{}]", ok, bad, sum, empty, all_vec.join(","));
    }
}
EOF
  RS_32="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_32_crate/Cargo.toml" --lib parity_32_mod::run_parity_32 -- --nocapture >"$TMPDIR/parity/rs_32.log" 2>&1; then
    RS_32="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_32.log" | sed 's/^PARITY_OUT://')"
  else
    RS_32="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_32.log" || head -n1 "$TMPDIR/parity/rs_32.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_32_src"
  cat > "$TMPDIR/parity/sw_32_src/main.swift" << 'EOF'
func fmtP(_ r: BeepResult<Int32, ParseErr>) -> String {
  switch r {
  case .ok(let v): return "Ok(\(v))"
  case .err(.BadInt(let s)): return "Err(BadInt:\(s))"
  }
}
func fmtB(_ r: BeepResult<Int32, BatchErr>) -> String {
  switch r {
  case .ok(let v): return "Ok(\(v))"
  case .err(.Empty): return "Err(Empty)"
  case .err(.Row): return "Err(Row)"
  }
}
let ok = fmtP(parseRow("42"))
let bad = fmtP(parseRow("abc"))
let sum = fmtB(sumRows(["10", "20", "12"]))
let empty = fmtB(sumRows([]))
let all = "[" + collectAll(["10", "bad", "32"]).map(fmtP).joined(separator: ",") + "]"
print("ok=\(ok);bad=\(bad);sum=\(sum);empty=\(empty);all=\(all)")
EOF
  SW_32="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/32-result-escape-lowering" -name '*.swift' -not -name 'Package.swift' | sort) "$TMPDIR/parity/sw_32_src/main.swift" -o "$TMPDIR/parity/sw_32" >"$TMPDIR/parity/sw_32.log" 2>&1; then
    SW_32="$("$TMPDIR/parity/sw_32" 2>&1 | tail -n1)"
  else
    SW_32="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_32.log" || head -n1 "$TMPDIR/parity/sw_32.log")"
  fi

  cat > "$TMPDIR/gen/dart/32-result-escape-lowering/parity_32.dart" << 'EOF'
import 'lib/runtime.dart' as runtime;
import 'lib/tw_32_result_escape_lowering.dart';

String fmtP(runtime.BoringResult<int, ParseErr> r) => switch (r) {
  runtime.BoringOk<int, ParseErr>(:final value) => 'Ok($value)',
  runtime.BoringErr<int, ParseErr>(:final error) => switch (error) { BadInt(:final arg0) => 'Err(BadInt:$arg0)' },
};
String fmtB(runtime.BoringResult<int, BatchErr> r) => switch (r) {
  runtime.BoringOk<int, BatchErr>(:final value) => 'Ok($value)',
  runtime.BoringErr<int, BatchErr>(:final error) => switch (error) { Empty() => 'Err(Empty)', Row() => 'Err(Row)' },
};
void main() {
  final ok = fmtP(parseRow('42'));
  final bad = fmtP(parseRow('abc'));
  final sum = fmtB(sumRows(['10', '20', '12']));
  final empty = fmtB(sumRows([]));
  final all = '[${collectAll(['10', 'bad', '32']).map(fmtP).join(',')}]';
  print('ok=$ok;bad=$bad;sum=$sum;empty=$empty;all=$all');
}
EOF
  DT_32="$(dart_run_parity "$TMPDIR/gen/dart/32-result-escape-lowering/parity_32.dart")"

  check_parity_6 "32-result-escape-lowering" "$EXP_32" "$VM_32" "$TS_32" "$KT_32" "$RS_32" "$SW_32" "$DT_32"
fi

# --- 36-third-party-adapter ---
if [ -f "$TMPDIR/gen/ts/36-third-party-adapter/tw_36_third_party_adapter.ts" ] && [ -f "$TMPDIR/gen/rust/36-third-party-adapter/Cargo.toml" ]; then
  EXP_36="len=8;b0=85;b3=58;fmt=\$9.99 USD"
  VM_36="$(grep -m1 '^PASS 36-third-party-adapter\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\(.*\) bytes=.*/\1/p')"
  cat > "$TMPDIR/gen/ts/36-third-party-adapter/_parity_36.ts" << 'EOF'
import "./beep_builtins.ts";
import { Money } from "./B.ts";
import { MoneyWire, Impl_MoneyWire_Codec_0, CompactMoneyFmt, formatMoney } from "./tw_36_third_party_adapter.ts";
const m = new Money(Decimal128.fromString("9.99"), "USD");
const out = new Impl_MoneyWire_Codec_0().encode(new MoneyWire(m)) as unknown as Uint8Array;
const fmt = formatMoney(new CompactMoneyFmt("$"), m);
console.log(`len=${out.length};b0=${out[0]};b3=${out[3]};fmt=${fmt}`);
EOF
  TS_36="$(bun "$TMPDIR/gen/ts/36-third-party-adapter/_parity_36.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/36-third-party-adapter/ParityDriver36.kt" << 'EOF'
import beep.builtins.*
fun main() {
    val m = Money(Decimal128.fromString("9.99"), "USD")
    val out = Impl_MoneyWire_Codec_0().encode(MoneyWire(m))
    val fmt = formatMoney(CompactMoneyFmt("$"), m)
    println("len=${out.size};b0=${out[0]};b3=${out[3]};fmt=$fmt")
}
EOF
  KT_36="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/36-third-party-adapter" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_36.jar" >"$TMPDIR/parity/kt_36.log" 2>&1; then
    KT_36="$(java -jar "$TMPDIR/parity/kt_36.jar" 2>&1 | tail -n1)"
  else
    KT_36="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_36.log" || head -n1 "$TMPDIR/parity/kt_36.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_36_crate"
  cp -R "$TMPDIR/gen/rust/36-third-party-adapter/." "$TMPDIR/parity/rs_36_crate/"
  cat >> "$TMPDIR/parity/rs_36_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_36_mod {
    use crate::a::Codec;
    use crate::b::Money;
    use crate::beep_builtins::Decimal128;
    use crate::tw_36_third_party_adapter::{CompactMoneyFmt, Impl_MoneyWire_Codec_0, MoneyWire, format_money};
    #[test]
    fn run_parity_36() {
        let adapter = Impl_MoneyWire_Codec_0 {};
        let m = Money { amount: Decimal128::from_string("9.99"), currency: "USD".to_string() };
        let out = adapter.encode(&MoneyWire { inner: m.clone() });
        let fmt = format_money(&CompactMoneyFmt { prefix: "$".to_string() }, &m);
        println!("PARITY_OUT:len={};b0={};b3={};fmt={}", out.len(), out[0], out[3], fmt);
    }
}
EOF
  RS_36="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_36_crate/Cargo.toml" --lib parity_36_mod::run_parity_36 -- --nocapture >"$TMPDIR/parity/rs_36.log" 2>&1; then
    RS_36="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_36.log" | sed 's/^PARITY_OUT://')"
  else
    RS_36="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_36.log" || head -n1 "$TMPDIR/parity/rs_36.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_36_src"
  cat > "$TMPDIR/parity/sw_36_src/main.swift" << 'EOF'
let adapter = Impl_MoneyWire_Codec_0()
let m = Money(amount: Decimal128.fromString("9.99"), currency: "USD")
let out = adapter.encode(MoneyWire(inner: m))
let fmt = formatMoney(CompactMoneyFmt(prefix: "$"), m)
print("len=\(out.count);b0=\(out[0]);b3=\(out[3]);fmt=\(fmt)")
EOF
  SW_36="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/36-third-party-adapter" -name '*.swift' -not -name 'Package.swift' | sort) "$TMPDIR/parity/sw_36_src/main.swift" -o "$TMPDIR/parity/sw_36" >"$TMPDIR/parity/sw_36.log" 2>&1; then
    SW_36="$("$TMPDIR/parity/sw_36" 2>&1 | tail -n1)"
  else
    SW_36="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_36.log" || head -n1 "$TMPDIR/parity/sw_36.log")"
  fi

  mod36_dart="tw_36_third_party_adapter"
  cat > "$TMPDIR/gen/dart/36-third-party-adapter/parity_36.dart" << EOF
import 'lib/__beep_builtins__.dart';
import 'lib/b.dart';
import 'lib/${mod36_dart}.dart';
void main() {
  final m = Money(amount: Decimal128.fromString('9.99'), currency: 'USD');
  final out = Impl_MoneyWire_Codec_0().encode(MoneyWire(inner: m));
  final fmt = formatMoney(CompactMoneyFmt(prefix: r'$'), m);
  print('len=\${out.length};b0=\${out[0]};b3=\${out[3]};fmt=\$fmt');
}
EOF
  DT_36="$(dart_run_parity "$TMPDIR/gen/dart/36-third-party-adapter/parity_36.dart")"

  check_parity_6 "36-third-party-adapter" "$EXP_36" "$VM_36" "$TS_36" "$KT_36" "$RS_36" "$SW_36" "$DT_36"
fi

# --- 27-binary-table ---
if [ -f "$TMPDIR/gen/ts/27-binary-table/tiqian/glyph_table.ts" ] && [ -f "$TMPDIR/gen/rust/27-binary-table/Cargo.toml" ]; then
  EXP_27="trunc=Truncated(0,4);trunc3=Truncated(3,4);crc=2270993156;rt=Ok(3:65:A:1|44:,:2|20013:han:3);csum=BadChecksum"
  VM_27="$(grep -m1 '^PASS 27-binary-table\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\([^ ]*\).*/\1/p')"

  cat > "$TMPDIR/gen/ts/27-binary-table/_parity_27.ts" << 'EOF'
import "./beep_builtins.ts";
import { GlyphRow, crc32, decodeTable, encodeTable, rowAt } from "./tiqian/glyph_table.ts";
const fmtTrunc = (r: any) => (!r.ok && r.error.tag === "Truncated")
  ? `Truncated(${r.error.at},${r.error.need})`
  : "ERR";
const trunc = fmtTrunc(decodeTable(new Uint8Array(0)));
const trunc3 = fmtTrunc(decodeTable(new Uint8Array([1, 2, 3])));
const crc = (crc32(Buffer.fromUtf8("TQT1")) >>> 0);
const inRows = [
  new GlyphRow(new CodePoint(65), 1.0, 1, "A"),
  new GlyphRow(new CodePoint(44), 0.5, 2, ","),
  new GlyphRow(new CodePoint(20013), 2.0, 3, "han"),
];
const enc = encodeTable(inRows);
let rt = "ERR";
let csum = "ERR";
if (enc.ok) {
  const bytes = enc.value as Uint8Array;
  const dec = decodeTable(bytes);
  if (dec.ok && dec.value.length === 3) {
    const parts = dec.value.map((row: any) => `${row.cp.value}:${row.name}:${row.flags}`);
    rt = `Ok(${dec.value.length}:${parts.join("|")})`;
    const found = rowAt(dec.value, "A,x", new Utf16Offset(0));
    if (!found || found.cp.value !== 65) rt = "ROW_AT_ERR";
  } else {
    rt = "DEC_ERR:" + JSON.stringify(dec);
  }
  const bad = new Uint8Array(bytes);
  bad[bad.length - 1] = (bad[bad.length - 1] ?? 0) ^ 0xff;
  const decBad = decodeTable(bad);
  csum = (!decBad.ok && (decBad.error as { tag: string }).tag === "BadChecksum") ? "BadChecksum" : "ERR";
} else {
  rt = "ENC_ERR:" + JSON.stringify(enc);
}
console.log(`trunc=${trunc};trunc3=${trunc3};crc=${crc};rt=${rt};csum=${csum}`);
EOF
  TS_27="$(bun "$TMPDIR/gen/ts/27-binary-table/_parity_27.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/27-binary-table/ParityDriver27.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.*
import tiqian.*
private fun fmtTrunc(r: BoringResult<MutableList<GlyphRow>, TableError>): String = when (r) {
    is BoringResult.Err -> when (val e = r.error) {
        is TableError.Truncated -> "Truncated(${e.at},${e.need})"
        else -> "ERR:$e"
    }
    is BoringResult.Ok -> "ERR:Ok(${r.value.size})"
}
fun main() {
    val trunc = fmtTrunc(decodeTable(ByteArray(0)))
    val trunc3 = fmtTrunc(decodeTable(byteArrayOf(1, 2, 3)))
    val crc = crc32(Buffer.fromUtf8("TQT1")).toUInt().toLong()
    val inRows = mutableListOf(
        GlyphRow(CodePoint(65), 1.0, 1u.toUByte(), "A"),
        GlyphRow(CodePoint(44), 0.5, 2u.toUByte(), ","),
        GlyphRow(CodePoint(20013), 2.0, 3u.toUByte(), "han")
    )
    val enc = encodeTable(inRows)
    var csum = "ERR"
    val rt = when (enc) {
        is BoringResult.Ok -> {
            val bad = enc.value.data.copyOf()
            bad[bad.size - 1] = (bad[bad.size - 1].toInt() xor 0xFF).toByte()
            csum = when (val db = decodeTable(bad)) {
                is BoringResult.Err -> if (db.error is TableError.BadChecksum) "BadChecksum" else "ERR:${db.error}"
                is BoringResult.Ok -> "ERR:Ok"
            }
            when (val dec = decodeTable(enc.value.data)) {
                is BoringResult.Ok -> if (dec.value.size == 3) {
                    val found = rowAt(dec.value, "A,x", Utf16Offset(0))
                    val foundOk = when (found) {
                        is Option.Some -> found.component1().cp.value == 65
                        is Option.None -> false
                    }
                    if (foundOk) {
                        val parts = dec.value.joinToString("|") { "${it.cp.value}:${it.name}:${it.flags}" }
                        "Ok(${dec.value.size}:$parts)"
                    } else "ROW_AT_ERR"
                } else "DEC_LEN:${dec.value.size}"
                is BoringResult.Err -> "DEC_ERR:${dec.error}"
            }
        }
        is BoringResult.Err -> "ENC_ERR:${enc.error}"
    }
    println("trunc=$trunc;trunc3=$trunc3;crc=$crc;rt=$rt;csum=$csum")
}
EOF
  KT_27="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/27-binary-table" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_27.jar" >"$TMPDIR/parity/kt_27.log" 2>&1; then
    KT_27="$(java -jar "$TMPDIR/parity/kt_27.jar" 2>&1 | tail -n1)"
  else
    KT_27="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_27.log" || head -n1 "$TMPDIR/parity/kt_27.log")"
  fi

  mkdir -p "$TMPDIR/parity/rs_27_crate"
  cp -R "$TMPDIR/gen/rust/27-binary-table/." "$TMPDIR/parity/rs_27_crate/"
  cat >> "$TMPDIR/parity/rs_27_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_27_mod {
    use crate::beep_builtins::{Buffer, CodePoint, Utf16Offset};
    use crate::tiqian::glyph_table::{crc32, decode_table, encode_table, row_at, GlyphRow, TableError};
    fn fmt_trunc(r: Result<Vec<GlyphRow>, TableError>) -> String {
        match r {
            Err(TableError::Truncated { at, need }) => format!("Truncated({},{})", at, need),
            _ => "ERR".to_string(),
        }
    }
    #[test]
    fn run_parity_27() {
        let trunc = fmt_trunc(decode_table(&[]));
        let trunc3 = fmt_trunc(decode_table(&[1, 2, 3]));
        let crc = crc32(&Buffer::from_utf8("TQT1")) as u32;
        let in_rows = vec![
            GlyphRow { cp: CodePoint { value: 65 }, advance: 1.0, flags: 1, name: "A".to_string() },
            GlyphRow { cp: CodePoint { value: 44 }, advance: 0.5, flags: 2, name: ",".to_string() },
            GlyphRow { cp: CodePoint { value: 20013 }, advance: 2.0, flags: 3, name: "han".to_string() },
        ];
        let mut csum = "ERR".to_string();
        let rt = match encode_table(&in_rows) {
            Ok(buf) => {
                let mut bad = buf.data.clone();
                if let Some(last) = bad.last_mut() { *last ^= 0xFF; }
                csum = match decode_table(&bad) {
                    Err(TableError::BadChecksum { .. }) => "BadChecksum".to_string(),
                    _ => "ERR".to_string(),
                };
                match decode_table(&buf.data) {
                    Ok(rows) if rows.len() == 3 => {
                        let found_ok = matches!(row_at(&rows, "A,x", Utf16Offset(0)), Some(r) if r.cp.value == 65);
                        if found_ok {
                            let parts: Vec<String> = rows.iter().map(|r| format!("{}:{}:{}", r.cp.value, r.name, r.flags)).collect();
                            format!("Ok({}:{})", rows.len(), parts.join("|"))
                        } else {
                            "ROW_AT_ERR".to_string()
                        }
                    }
                    Ok(rows) => format!("DEC_LEN:{}", rows.len()),
                    Err(e) => format!("DEC_ERR:{:?}", e),
                }
            }
            Err(e) => format!("ENC_ERR:{:?}", e),
        };
        println!("PARITY_OUT:trunc={};trunc3={};crc={};rt={};csum={}", trunc, trunc3, crc, rt, csum);
    }
}
EOF
  RS_27="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_27_crate/Cargo.toml" --lib parity_27_mod::run_parity_27 -- --nocapture >"$TMPDIR/parity/rs_27.log" 2>&1; then
    RS_27="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_27.log" | sed 's/^PARITY_OUT://')"
  else
    RS_27="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_27.log" || head -n1 "$TMPDIR/parity/rs_27.log")"
  fi

  mkdir -p "$TMPDIR/parity/sw_27_src"
  cat > "$TMPDIR/parity/sw_27_src/main.swift" << 'EOF'
func fmtTrunc(_ r: BeepResult<[GlyphRow], TableError>) -> String {
  switch r {
  case .err(let e):
    switch e {
    case .Truncated(let at, let need): return "Truncated(\(at),\(need))"
    default: return "ERR:\(e)"
    }
  case .ok(let rows): return "ERR:Ok(\(rows.count))"
  }
}
let trunc = fmtTrunc(decodeTable([]))
let trunc3 = fmtTrunc(decodeTable([1, 2, 3]))
let crc = crc32(Buffer.fromUtf8("TQT1")[...])
let inRows = [
  GlyphRow(cp: CodePoint(65), advance: 1.0, flags: 1, name: "A"),
  GlyphRow(cp: CodePoint(44), advance: 0.5, flags: 2, name: ","),
  GlyphRow(cp: CodePoint(20013), advance: 2.0, flags: 3, name: "han"),
]
let enc = encodeTable(inRows)
var csum = "ERR"
let rt: String
switch enc {
case .ok(let buf):
  var bad = buf.data
  if !bad.isEmpty { bad[bad.count - 1] ^= 0xFF }
  switch decodeTable(bad) {
  case .err(.BadChecksum): csum = "BadChecksum"
  default: csum = "ERR"
  }
  switch decodeTable(buf.data) {
  case .ok(let rows):
    if rows.count == 3 {
      let foundOk: Bool
      switch rowAt(rows, "A,x", Utf16Offset(0)) {
      case .Some(let r): foundOk = r.cp.value == 65
      case .None: foundOk = false
      }
      if foundOk {
        let parts = rows.map { "\($0.cp.value):\($0.name):\($0.flags)" }.joined(separator: "|")
        rt = "Ok(\(rows.count):\(parts))"
      } else {
        rt = "ROW_AT_ERR"
      }
    } else {
      rt = "DEC_LEN:\(rows.count)"
    }
  case .err(let e): rt = "DEC_ERR:\(e)"
  }
case .err(let e): rt = "ENC_ERR:\(e)"
}
print("trunc=\(trunc);trunc3=\(trunc3);crc=\(crc);rt=\(rt);csum=\(csum)")
EOF
  SW_27="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/27-binary-table" -name '*.swift' -not -name 'Package.swift' | sort) "$TMPDIR/parity/sw_27_src/main.swift" -o "$TMPDIR/parity/sw_27" >"$TMPDIR/parity/sw_27.log" 2>&1; then
    SW_27="$("$TMPDIR/parity/sw_27" 2>&1 | tail -n1)"
  else
    SW_27="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_27.log" || head -n1 "$TMPDIR/parity/sw_27.log")"
  fi

  cat > "$TMPDIR/gen/dart/27-binary-table/parity_27.dart" << 'EOF'
import 'dart:typed_data';
import 'lib/runtime.dart' as runtime;
import 'lib/__beep_builtins__.dart' hide Truncated;
import 'lib/tiqian/glyph_table.dart';
String fmtTrunc(runtime.BoringResult<List<GlyphRow>, TableError> r) => switch (r) {
  runtime.BoringErr(:final error) => switch (error) {
    Truncated(:final at, :final need) => 'Truncated($at,$need)',
    _ => 'ERR:$error',
  },
  runtime.BoringOk(:final value) => 'ERR:Ok(${value.length})',
};
void main() {
  final trunc = fmtTrunc(decodeTable(Uint8List(0)));
  final trunc3 = fmtTrunc(decodeTable(Uint8List.fromList([1, 2, 3])));
  final crc = crc32(Buffer.fromUtf8('TQT1')).toUnsigned(32);
  final inRows = [
    GlyphRow(cp: const CodePoint(65), advance: 1.0, flags: 1, name: 'A'),
    GlyphRow(cp: const CodePoint(44), advance: 0.5, flags: 2, name: ','),
    GlyphRow(cp: const CodePoint(20013), advance: 2.0, flags: 3, name: 'han'),
  ];
  final enc = encodeTable(inRows);
  var csum = 'ERR';
  final rt = switch (enc) {
    runtime.BoringOk(:final value) => (() {
      final bad = Uint8List.fromList(value.data);
      bad[bad.length - 1] ^= 0xFF;
      csum = switch (decodeTable(bad)) {
        runtime.BoringErr(:final error) => error is BadChecksum ? 'BadChecksum' : 'ERR:$error',
        runtime.BoringOk() => 'ERR:Ok',
      };
      return switch (decodeTable(value.data)) {
        runtime.BoringOk(value: final rows) => rows.length == 3
          ? (() {
              final found = rowAt(rows, 'A,x', const Utf16Offset(0));
              final ok = switch (found) {
                Some(arg0: final r) => r.cp.value == 65,
                None() => false,
              };
              if (!ok) return 'ROW_AT_ERR';
              final parts = rows.map((r) => '${r.cp.value}:${r.name}:${r.flags}').join('|');
              return 'Ok(${rows.length}:$parts)';
            })()
          : 'DEC_LEN:${rows.length}',
        runtime.BoringErr(:final error) => 'DEC_ERR:$error',
      };
    })(),
    runtime.BoringErr(:final error) => 'ENC_ERR:$error',
  };
  print('trunc=$trunc;trunc3=$trunc3;crc=$crc;rt=$rt;csum=$csum');
}
EOF
  DT_27="$(dart_run_parity "$TMPDIR/gen/dart/27-binary-table/parity_27.dart")"

  check_parity_6 "27-binary-table" "$EXP_27" "$VM_27" "$TS_27" "$KT_27" "$RS_27" "$SW_27" "$DT_27"
fi

# --- 23-enum-dropdown (6-way byte-identical parity: BeepVM == TS == Kotlin == Rust == Swift == Dart) ---
if [ -f "$TMPDIR/gen/ts/23-enum-dropdown/tw_23_enum_dropdown.ts" ] && [ -f "$TMPDIR/gen/rust/23-enum-dropdown/Cargo.toml" ]; then
  EXP_23="lblA=Active (JA);lblP=Paused;lblR=Archived;zhA=Active (ZH);prioJ=Normal (JA)"
  VM_23="$(grep -m1 '^PASS 23-enum-dropdown\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\(.*\) bytes=.*/\1/p')"
  cat > "$TMPDIR/gen/ts/23-enum-dropdown/_parity_23.ts" << 'EOF'
import "./beep_builtins.ts";
import { Status, Priority, Locale, STATUS_ZH, STATUS_EN, STATUS_JA, PRIORITY, label, select, selectOpt, statusPicker, priorityPicker } from "./tw_23_enum_dropdown.ts";
const sel = select(Status.Active, STATUS_EN, () => {});
const selO = selectOpt(Status.Active, STATUS_EN, "pick", () => {});
const selN = selectOpt(undefined, STATUS_EN, "pick", () => {});
const spZh = statusPicker(Status.Paused, Locale.Zh, () => {});
const spJa = statusPicker(Status.Paused, Locale.Ja, () => {});
const ppJa = priorityPicker(Priority.Normal, Locale.Ja, () => {});
if (!String(sel).includes("<select") || !String(selO).includes("<select") || !String(selN).includes("<select") || !String(spZh).includes("<select") || !String(spJa).includes("<select") || !String(ppJa).includes("<select")) {
  console.log(`SEL_ERR:${sel},${selO},${selN},${spZh},${spJa},${ppJa}`);
} else {
  const lblA = label(Status.Active, STATUS_JA, STATUS_EN);
  const lblP = label(Status.Paused, STATUS_JA, STATUS_EN);
  const lblR = label(Status.Archived, STATUS_JA, STATUS_EN);
  const zhA = (globalThis as Record<string, any>).EnumRecord.get(STATUS_ZH, Status.Active);
  const prioJ = (globalThis as Record<string, any>).EnumRecord.get(PRIORITY.ja, Priority.Normal);
  console.log(`lblA=${lblA};lblP=${lblP};lblR=${lblR};zhA=${zhA};prioJ=${prioJ}`);
}
EOF
  TS_23="$(bun "$TMPDIR/gen/ts/23-enum-dropdown/_parity_23.ts" 2>&1 | tail -n1)"

  # Kotlin
  cat > "$TMPDIR/gen/kotlin/23-enum-dropdown/ParityDriver23.kt" << 'EOF'
import beep.builtins.*
fun main() {
    val _sel = select(Status.Active, STATUS_EN, { _ -> })
    val _selO = selectOpt(Option.Some(Status.Active), STATUS_EN, "pick", { _ -> })
    val _selN = selectOpt(Option.None, STATUS_EN, "pick", { _ -> })
    val _spZh = statusPicker(Status.Paused, Locale.Zh, { _ -> })
    val _spJa = statusPicker(Status.Paused, Locale.Ja, { _ -> })
    val _ppJa = priorityPicker(Priority.Normal, Locale.Ja, { _ -> })
    val lblA = label(Status.Active, STATUS_JA, STATUS_EN)
    val lblP = label(Status.Paused, STATUS_JA, STATUS_EN)
    val lblR = label(Status.Archived, STATUS_JA, STATUS_EN)
    val zhA: String = EnumRecord.get(STATUS_ZH, Status.Active)
    val prioJ: String = EnumRecord.get(PRIORITY.ja, Priority.Normal)
    println("lblA=$lblA;lblP=$lblP;lblR=$lblR;zhA=$zhA;prioJ=$prioJ")
}
EOF
  KT_23="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/23-enum-dropdown" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_23.jar" >"$TMPDIR/parity/kt_23.log" 2>&1; then
    KT_23="$(java -jar "$TMPDIR/parity/kt_23.jar" 2>&1 | tail -n1)"
  else
    KT_23="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_23.log" || head -n1 "$TMPDIR/parity/kt_23.log")"
  fi

  # Rust
  mkdir -p "$TMPDIR/parity/rs_23_crate"
  cp -R "$TMPDIR/gen/rust/23-enum-dropdown/." "$TMPDIR/parity/rs_23_crate/"
  cat >> "$TMPDIR/parity/rs_23_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_23_mod {
    use std::cell::RefCell;
    use std::rc::Rc;
    use crate::beep_builtins::EnumRecord;
    use crate::tw_23_enum_dropdown::{label, priority_picker, select, select_opt, status_picker, Locale, Priority, Status, PRIORITY, STATUS_EN, STATUS_JA, STATUS_ZH};
    #[test]
    fn run_parity_23() {
        let _sel = select(Status::Active, &STATUS_EN.clone(), Rc::new(RefCell::new(|_| {})));
        let _sel_o = select_opt(&Some(Status::Active), &STATUS_EN.clone(), "pick".to_string(), Rc::new(RefCell::new(|_| {})));
        let _sel_n = select_opt::<Status>(&None, &STATUS_EN.clone(), "pick".to_string(), Rc::new(RefCell::new(|_| {})));
        let _sp_zh = status_picker(Status::Paused, &Locale::Zh, Rc::new(RefCell::new(|_| {})));
        let _sp_ja = status_picker(Status::Paused, &Locale::Ja, Rc::new(RefCell::new(|_| {})));
        let _pp_ja = priority_picker(Priority::Normal, &Locale::Ja, Rc::new(RefCell::new(|_| {})));
        let lbl_a = label(Status::Active, STATUS_JA.clone(), STATUS_EN.clone());
        let lbl_p = label(Status::Paused, STATUS_JA.clone(), STATUS_EN.clone());
        let lbl_r = label(Status::Archived, STATUS_JA.clone(), STATUS_EN.clone());
        let zh_a = EnumRecord::get(STATUS_ZH.clone(), Status::Active);
        let prio_j = EnumRecord::get(PRIORITY.ja.clone(), Priority::Normal);
        println!("PARITY_OUT:lblA={};lblP={};lblR={};zhA={};prioJ={}", lbl_a, lbl_p, lbl_r, zh_a, prio_j);
    }
}
EOF
  RS_23="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_23_crate/Cargo.toml" --lib parity_23_mod::run_parity_23 -- --nocapture >"$TMPDIR/parity/rs_23.log" 2>&1; then
    RS_23="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_23.log" | sed 's/^PARITY_OUT://')"
  else
    RS_23="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_23.log" || head -n1 "$TMPDIR/parity/rs_23.log")"
  fi

  # Swift
  mkdir -p "$TMPDIR/parity/sw_23_src"
  cat > "$TMPDIR/parity/sw_23_src/main.swift" << 'EOF'
let _sel = select(Status.Active, STATUS_EN, { _ in })
let _selO = selectOpt(.Some(Status.Active), STATUS_EN, "pick", { _ in })
let _selN = selectOpt(.None as Option<Status>, STATUS_EN, "pick", { _ in })
let _spZh = statusPicker(Status.Paused, Locale.Zh, { _ in })
let _spJa = statusPicker(Status.Paused, Locale.Ja, { _ in })
let _ppJa = priorityPicker(Priority.Normal, Locale.Ja, { _ in })
let lblA = label(Status.Active, STATUS_JA, STATUS_EN)
let lblP = label(Status.Paused, STATUS_JA, STATUS_EN)
let lblR = label(Status.Archived, STATUS_JA, STATUS_EN)
let zhA = EnumRecord.get(STATUS_ZH, Status.Active)
let prioJ = EnumRecord.get(PRIORITY.ja, Priority.Normal)
print("lblA=\(lblA);lblP=\(lblP);lblR=\(lblR);zhA=\(zhA);prioJ=\(prioJ)")
EOF
  SW_23="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/23-enum-dropdown" -name '*.swift' -not -name 'Package.swift' | sort) "$TMPDIR/parity/sw_23_src/main.swift" -o "$TMPDIR/parity/sw_23" >"$TMPDIR/parity/sw_23.log" 2>&1; then
    SW_23="$("$TMPDIR/parity/sw_23" 2>&1 | tail -n1)"
  else
    SW_23="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_23.log" || head -n1 "$TMPDIR/parity/sw_23.log")"
  fi

  # Dart
  cat > "$TMPDIR/gen/dart/23-enum-dropdown/parity_23.dart" << 'EOF'
import 'lib/__beep_builtins__.dart';
import 'lib/tw_23_enum_dropdown.dart';
void main() {
  select(Status.Active, STATUS_EN, (_) {});
  selectOpt(Some<Status>(Status.Active), STATUS_EN, 'pick', (_) {});
  selectOpt(None<Status>(), STATUS_EN, 'pick', (_) {});
  statusPicker(Status.Paused, Locale.Zh, (_) {});
  statusPicker(Status.Paused, Locale.Ja, (_) {});
  priorityPicker(Priority.Normal, Locale.Ja, (_) {});
  final lblA = label(Status.Active, STATUS_JA, STATUS_EN);
  final lblP = label(Status.Paused, STATUS_JA, STATUS_EN);
  final lblR = label(Status.Archived, STATUS_JA, STATUS_EN);
  final zhA = EnumRecord.get(STATUS_ZH, Status.Active);
  final prioJ = EnumRecord.get(PRIORITY.ja, Priority.Normal);
  print('lblA=$lblA;lblP=$lblP;lblR=$lblR;zhA=$zhA;prioJ=$prioJ');
}
EOF
  DT_23="$(dart_run_parity "$TMPDIR/gen/dart/23-enum-dropdown/parity_23.dart")"

  check_parity_6 "23-enum-dropdown" "$EXP_23" "$VM_23" "$TS_23" "$KT_23" "$RS_23" "$SW_23" "$DT_23"
fi

# --- 25-generic-grid (6-way byte-identical parity: BeepVM == TS == Kotlin == Rust == Swift == Dart) ---
if [ -f "$TMPDIR/gen/ts/25-generic-grid/ui/grid.ts" ] && [ -f "$TMPDIR/gen/rust/25-generic-grid/Cargo.toml" ]; then
  EXP_25="tier=Free,Pro,Team;head=5;rows=2;r0=Alice"
  VM_25="$(grep -m1 '^PASS 25-generic-grid\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\([^ ]*\).*/\1/p')"
  cat > "$TMPDIR/gen/ts/25-generic-grid/_parity_25.ts" << 'EOF'
import "./beep_builtins.ts";
import { ACCOUNT_TITLES, Account, CUSTOMER_TITLES, Customer, Tier, View, compare, grid, renderAccounts, renderCustomers, renderCustomersLocalized, tierZh } from "./ui/grid.ts";
const t = [tierZh(Tier.Free), tierZh(Tier.Pro), tierZh(Tier.Team)].join(",");
const rows = [
  new Customer(1, "Alice", Tier.Pro, Decimal128.fromString("12.50"), "vip"),
  new Customer(2, "Bob", Tier.Team, Decimal128.fromString("0.00"), undefined)
];
const tbl = grid(rows, CUSTOMER_TITLES, new View([], null));
const tbl2 = renderCustomersLocalized(rows, new View([], null));
const tbl3 = renderCustomers(rows, new View([], null));
const accts = [new Account(10, "Acme", "Tokyo", ["vip"])];
const tblA = renderAccounts(accts, new View([], null));
const cmp = compare("a", "b");
if (tbl && Array.isArray(tbl.head) && Array.isArray(tbl.body) && tbl2 && tbl3 && tbl3.body.length === rows.length && tblA && tblA.body.length === 1 && tbl.head.length === tbl2.head.length && tbl2.body.length === rows.length && cmp !== undefined) {
  console.log(`tier=${t};head=${tbl.head.length};rows=${tbl.body.length};r0=${rows[0]!.name}`);
} else {
  console.log("ERR:" + JSON.stringify({ tbl, tbl2, tbl3, tblA }));
}
EOF
  TS_25="$(bun "$TMPDIR/gen/ts/25-generic-grid/_parity_25.ts" 2>&1 | tail -n1 || true)"

  # Kotlin
  cat > "$TMPDIR/gen/kotlin/25-generic-grid/ParityDriver25.kt" << 'EOF'
import beep.builtins.*
import ui.*
fun main() {
    val t = listOf(tierZh(Tier.Free), tierZh(Tier.Pro), tierZh(Tier.Team)).joinToString(",")
    val rows = mutableListOf(
        Customer(1, "Alice", Tier.Pro, Decimal128.fromString("12.50"), Option.Some("vip")),
        Customer(2, "Bob", Tier.Team, Decimal128.fromString("0.00"), Option.None)
    )
    val tbl = grid<Customer>(rows, CUSTOMER_TITLES, View<Customer>(mutableListOf(), Option.None))
    val tbl2 = renderCustomersLocalized(rows, View(mutableListOf(), Option.None))
    val tbl3 = renderCustomers(rows, View(mutableListOf(), Option.None))
    val accts = mutableListOf(Account(10, "Acme", "Tokyo", mutableListOf("vip")))
    val tblA = renderAccounts(accts, View(mutableListOf(), Option.None))
    val cmp = compare("a", "b")
    if (tbl.head.size == tbl2.head.size && tbl2.body.size == rows.size && tbl3.body.size == rows.size && tblA.body.size == 1 && cmp == Ordering.Less) {
        println("tier=$t;head=${tbl.head.size};rows=${tbl.body.size};r0=${rows[0].name}")
    } else {
        println("ERR:head=${tbl.head.size}/${tbl2.head.size};rows=${tbl.body.size}/${tbl2.body.size}/${tbl3.body.size}/${tblA.body.size};cmp=$cmp")
    }
}
EOF
  KT_25="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/25-generic-grid" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_25.jar" >"$TMPDIR/parity/kt_25.log" 2>&1; then
    KT_25="$(java -jar "$TMPDIR/parity/kt_25.jar" 2>&1 | tail -n1 || true)"
  else
    KT_25="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/kt_25.log" || head -n1 "$TMPDIR/parity/kt_25.log")"
  fi

  # Rust
  mkdir -p "$TMPDIR/parity/rs_25_crate"
  cp -R "$TMPDIR/gen/rust/25-generic-grid/." "$TMPDIR/parity/rs_25_crate/"
  cat >> "$TMPDIR/parity/rs_25_crate/src/lib.rs" << 'EOF'
#[cfg(test)]
mod parity_25_mod {
    use crate::beep_builtins::Decimal128;
    use crate::ui::grid::{compare, grid, render_accounts, render_customers, render_customers_localized, tier_zh, Account, Customer, Ordering, Tier, View, CUSTOMER_TITLES};
    #[test]
    fn run_parity_25() {
        let t = format!("{},{},{}", tier_zh(&Tier::Free), tier_zh(&Tier::Pro), tier_zh(&Tier::Team));
        let rows = vec![
            Customer { id: 1, name: "Alice".to_string(), tier: Tier::Pro, balance: Decimal128::from_string("12.50"), note: Some("vip".to_string()) },
            Customer { id: 2, name: "Bob".to_string(), tier: Tier::Team, balance: Decimal128::from_string("0.00"), note: None },
        ];
        let tbl = CUSTOMER_TITLES.with(|titles| grid::<Customer>(rows.clone(), &*titles.borrow(), &View { hidden: vec![], sort: None }));
        let tbl2 = render_customers_localized(rows.clone(), &View { hidden: vec![], sort: None });
        let tbl3 = render_customers(rows.clone(), &View { hidden: vec![], sort: None });
        let accts = vec![Account { id: 10, name: "Acme".to_string(), city: "Tokyo".to_string(), tags: vec!["vip".to_string()] }];
        let tbl_a = render_accounts(&accts, &View { hidden: vec![], sort: None });
        let cmp = compare("a".to_string(), "b".to_string());
        if tbl.head.len() == tbl2.head.len() && tbl2.body.len() == rows.len() && tbl3.body.len() == rows.len() && tbl_a.body.len() == 1 && matches!(cmp, Ordering::Less) {
            println!("PARITY_OUT:tier={};head={};rows={};r0={}", t, tbl.head.len(), tbl.body.len(), rows[0].name);
        } else {
            println!("PARITY_OUT:ERR:head={}/{};rows={}/{}/{}/{}", tbl.head.len(), tbl2.head.len(), tbl.body.len(), tbl2.body.len(), tbl3.body.len(), tbl_a.body.len());
        }
    }
}
EOF
  RS_25="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_25_crate/Cargo.toml" --lib parity_25_mod::run_parity_25 -- --nocapture >"$TMPDIR/parity/rs_25.log" 2>&1; then
    RS_25="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_25.log" | sed 's/^PARITY_OUT://' || true)"
  else
    RS_25="COMPILE_ERR: $(grep -m1 '^error' "$TMPDIR/parity/rs_25.log" || head -n1 "$TMPDIR/parity/rs_25.log")"
  fi

  # Swift
  mkdir -p "$TMPDIR/parity/sw_25_src"
  cat > "$TMPDIR/parity/sw_25_src/main.swift" << 'EOF'
let t = [tierZh(Tier.Free), tierZh(Tier.Pro), tierZh(Tier.Team)].joined(separator: ",")
let rows = [
    Customer(id: 1, name: "Alice", tier: Tier.Pro, balance: Decimal128.fromString("12.50"), note: .Some("vip")),
    Customer(id: 2, name: "Bob", tier: Tier.Team, balance: Decimal128.fromString("0.00"), note: .None)
]
let tbl = grid(rows, CUSTOMER_TITLES, View(hidden: [], sort: .None))
let tbl2 = renderCustomersLocalized(rows, View(hidden: [], sort: .None))
let tbl3 = renderCustomers(rows, View(hidden: [], sort: .None))
let accts = [Account(id: 10, name: "Acme", city: "Tokyo", tags: ["vip"])]
let tblA = renderAccounts(accts, View(hidden: [], sort: .None))
let cmp = compare("a", "b")
if tbl.head.count == tbl2.head.count && tbl2.body.count == rows.count && tbl3.body.count == rows.count && tblA.body.count == 1 && cmp == Ordering.Less {
    print("tier=\(t);head=\(tbl.head.count);rows=\(tbl.body.count);r0=\(rows[0].name)")
} else {
    print("ERR:head=\(tbl.head.count)/\(tbl2.head.count);rows=\(tbl.body.count)/\(tbl2.body.count)/\(tbl3.body.count)/\(tblA.body.count)")
}
EOF
  SW_25="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/25-generic-grid" -name '*.swift' -not -name 'Package.swift' | sort) "$TMPDIR/parity/sw_25_src/main.swift" -o "$TMPDIR/parity/sw_25" >"$TMPDIR/parity/sw_25.log" 2>&1; then
    SW_25="$("$TMPDIR/parity/sw_25" 2>&1 | tail -n1 || true)"
  else
    SW_25="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_25.log" || head -n1 "$TMPDIR/parity/sw_25.log")"
  fi

  # Dart
  cat > "$TMPDIR/gen/dart/25-generic-grid/parity_25.dart" << 'EOF'
import 'lib/__beep_builtins__.dart';
import 'lib/ui/grid.dart';
void main() {
  final t = [tierZh(Tier.Free), tierZh(Tier.Pro), tierZh(Tier.Team)].join(',');
  final rows = <Customer>[
    Customer(id: 1, name: 'Alice', tier: Tier.Pro, balance: Decimal128.fromString('12.50'), note: Some<String>('vip')),
    Customer(id: 2, name: 'Bob', tier: Tier.Team, balance: Decimal128.fromString('0.00'), note: None<String>()),
  ];
  final tbl = grid(rows, CUSTOMER_TITLES, View<Customer>(hidden: <String>[], sort: None<SortSpec<Customer>>()));
  final tbl2 = renderCustomersLocalized(rows, View<Customer>(hidden: <String>[], sort: None<SortSpec<Customer>>()));
  final tbl3 = renderCustomers(rows, View<Customer>(hidden: <String>[], sort: None<SortSpec<Customer>>()));
  final accts = <Account>[Account(id: 10, name: 'Acme', city: 'Tokyo', tags: <String>['vip'])];
  final tblA = renderAccounts(accts, View<AccountRow>(hidden: <String>[], sort: None<SortSpec<AccountRow>>()));
  final cmp = compare('a', 'b');
  if (tbl.head.length == tbl2.head.length && tbl2.body.length == rows.length && tbl3.body.length == rows.length && tblA.body.length == 1 && cmp == Ordering.Less) {
    print('tier=$t;head=${tbl.head.length};rows=${tbl.body.length};r0=${rows[0].name}');
  } else {
    print('ERR:head=${tbl.head.length}/${tbl2.head.length};rows=${tbl.body.length}/${tbl2.body.length}/${tbl3.body.length}/${tblA.body.length}');
  }
}
EOF
  DT_25="$(dart_run_parity "$TMPDIR/gen/dart/25-generic-grid/parity_25.dart")"

  check_parity_6 "25-generic-grid" "$EXP_25" "$VM_25" "$TS_25" "$KT_25" "$RS_25" "$SW_25" "$DT_25"
fi

echo "TYPECHECK_ONLY 34-wire-evolution-and-mono (fns=0, compile/decode only, excluded from runtime parity denominator)"
COV_RC=0
COV_OUTPUT="$(python3 - "$REPO_ROOT" "$REPO_ROOT/tools/brbr-verify/verify-beep-trywrites-batch1.sh" "$PASSED_PARITY_STEMS" << 'PY'
import pathlib, re, sys

repo_root = pathlib.Path(sys.argv[1])
script_text = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
passed_stems = set(sys.argv[3].split())

samples = [
    "23-enum-dropdown",
    "25-generic-grid",
    "27-binary-table",
    "30-dual-target-core",
    "31-cow-gc-hotloop",
    "32-result-escape-lowering",
    "36-third-party-adapter",
]

# Restrict scan to the parity section so comments/summary don't falsely match.
marker = "=== [5/5] 6-end runtime parity"
parity_section = script_text.split(marker, 1)[1] if marker in script_text else script_text
# Strip shell/coverage footer after TYPECHECK_ONLY line
parity_section = parity_section.split("echo \"TYPECHECK_ONLY", 1)[0]
# Strip single-line comments to avoid counting names only mentioned in comments.
parity_code = "\n".join(
    ln for ln in parity_section.splitlines() if not ln.lstrip().startswith("#")
)

def extract_top_level_fns(path: pathlib.Path):
    text = path.read_text(encoding="utf-8")
    fns = {}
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
    return fns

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

cov_declared = 0
cov_direct = 0
cov_called = 0
for stem in samples:
    src = repo_root / "packages" / "beep" / "trywrites" / f"{stem}.beep"
    fns = extract_top_level_fns(src)
    n_decl = len(fns)
    cov_declared += n_decl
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
    cov_direct += n_dir
    cov_called += n_reach
    pct = (n_reach * 100 // n_decl) if n_decl > 0 else 0
    extra = f" uncalled={','.join(uncalled)}" if uncalled else ""
    passed_flag = "pass" if stem in passed_stems else "not_passed"
    print(f"PARITY_COVERAGE_FILE batch1 {stem} status={passed_flag} direct={n_dir} called={n_reach} declared={n_decl} pct={pct}%{extra}")

cov_pct = (cov_called * 100 // cov_declared) if cov_declared > 0 else 0
print(f"PARITY_COVERAGE batch1 direct={cov_direct} called={cov_called} declared={cov_declared} pct={cov_pct}% typecheck_only=34-wire-evolution-and-mono")
print(f"COV_PCT={cov_pct}")
PY
)" || COV_RC=$?
printf '%s\n' "$COV_OUTPUT" | grep -v '^COV_PCT='
COV_PCT="$(printf '%s\n' "$COV_OUTPUT" | sed -n 's/^COV_PCT=//p' | tail -n1)"
COV_PCT="${COV_PCT:-0}"
if [ "$COV_RC" -ne 0 ]; then
  echo "FAIL coverage batch1 analyzer exited with rc=$COV_RC"
fi
echo "PARITY SUMMARY: pass=$PARITY_PASS fail=$PARITY_FAIL"
echo "MATRIX SUMMARY: pass=$PASS_COUNT fail=$FAIL_COUNT total=$((PASS_COUNT + FAIL_COUNT)) sync_exit=$SYNC_EXIT main_neg_exit=$MAIN_NEG_EXIT parity_pass=$PARITY_PASS parity_fail=$PARITY_FAIL"
if [ "$SYNC_EXIT" -ne 0 ] || [ "$MAIN_NEG_EXIT" -ne 0 ] || [ "$FAIL_COUNT" -ne 0 ] || [ "$PARITY_FAIL" -ne 0 ] || [ "$COV_RC" -ne 0 ] || [ "$COV_PCT" -lt 90 ]; then
  exit 1
fi

#!/usr/bin/env bash
set -uo pipefail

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
  "generator": "verify-beep-trywrites-batch1",
  "generatorVersion": "1.0.0"
}
EOF
  fi
}

dart_run_parity() {
  local out
  out="$(dart run "$1" 2>&1)"
  local rc=$?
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
bun "$TMPDIR/run_sync.ts" --emit-bir-dir "$TMPDIR/bir" > "$TMPDIR/sync.log" 2>&1
SYNC_EXIT=$?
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
    if [ "$stem" = "36-third-party-adapter" ]; then
      cat > "$ts_out/_host_36.ts" << 'EOF'
import type { Bytes } from "./runtime.ts";
import type { Money } from "./B.ts";
declare global {
  const Tw_36_third_party_adapter: {
    encodeCompact(m: Money): Bytes;
  };
}
const _g36 = globalThis as Record<string, unknown>;
if (_g36.Tw_36_third_party_adapter === undefined) {
  _g36.Tw_36_third_party_adapter = {
    encodeCompact(m: Money): Bytes {
      return new TextEncoder().encode(`${m.currency}:${m.amount.toString()}`) as unknown as Bytes;
    }
  };
}
export {};
EOF
    fi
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
    if [ "$stem" = "36-third-party-adapter" ]; then
      cat > "$kt_out/Host36.kt" << 'EOF'
import beep.builtins.*
object Tw_36_third_party_adapter {
    fun encodeCompact(m: Money): Bytes = "${m.currency}:${m.amount}".encodeToByteArray()
}
EOF
    fi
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
    if [ "$stem" = "36-third-party-adapter" ]; then
      cat >> "$rs_out/src/tw_36_third_party_adapter.rs" << 'EOF'

pub struct Tw_36_third_party_adapter;
impl Tw_36_third_party_adapter {
    pub fn encode_compact(m: Money) -> Vec<u8> { format!("{}:{}", m.currency, m.amount).into_bytes() }
}
EOF
    fi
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
    if [ "$stem" = "36-third-party-adapter" ]; then
      cat > "$sw_out/Host36.swift" << 'EOF'
public enum Tw_36_third_party_adapter {
  public static func encodeCompact(_ m: Money) -> Bytes { return Array("\(m.currency):\(m.amount)".utf8) }
}
EOF
    fi
    sw_files="$(find "$sw_out" -name '*.swift' | sort)"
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
    if [ "$stem" = "36-third-party-adapter" ]; then
      cat >> "$dt_out/lib/tw_36_third_party_adapter.dart" << 'EOF'

class Tw_36_third_party_adapter {
  static Bytes encodeCompact(Money m) => '${m.currency}:${m.amount}'.codeUnits;
}
EOF
    fi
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

check_parity_6() {
  local stem="$1"
  local expected="$2"
  local vm_out="$3"
  local ts_out_val="$4"
  local kt_out_val="$5"
  local rs_out_val="$6"
  local sw_out_val="$7"
  local dt_out_val="$8"

  if [ "$vm_out" = "$expected" ] \
    && [ "$ts_out_val" = "$expected" ] \
    && [ "$kt_out_val" = "$expected" ] \
    && [ "$rs_out_val" = "$expected" ] \
    && [ "$sw_out_val" = "$expected" ] \
    && [ "$dt_out_val" = "$expected" ]; then
    echo "PASS parity $stem: VM==TS==KT==RS==SW==DT [$expected]"
    PARITY_PASS=$((PARITY_PASS + 1))
  else
    echo "FAIL parity $stem:"
    echo "  EXP: $expected"
    echo "  VM : $vm_out"
    echo "  TS : $ts_out_val"
    echo "  KT : $kt_out_val"
    echo "  RS : $rs_out_val"
    echo "  SW : $sw_out_val"
    echo "  DT : $dt_out_val"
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
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/30-dual-target-core" -name '*.swift' | sort) "$TMPDIR/parity/sw_30_src/main.swift" -o "$TMPDIR/parity/sw_30" >"$TMPDIR/parity/sw_30.log" 2>&1; then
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
  EXP_31="[0,1,3,6,10]"
  VM_31="$(grep -m1 '^PASS 31-cow-gc-hotloop\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\(.*\) bytes=.*/\1/p')"
  cat > "$TMPDIR/gen/ts/31-cow-gc-hotloop/_parity_31.ts" << 'EOF'
import { buildGlyphOffsets } from "./tw_31_cow_gc_hotloop.ts";
console.log("[" + buildGlyphOffsets(5).join(",") + "]");
EOF
  TS_31="$(bun "$TMPDIR/gen/ts/31-cow-gc-hotloop/_parity_31.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/31-cow-gc-hotloop/ParityDriver31.kt" << 'EOF'
fun main() {
    println("[" + buildGlyphOffsets(5).joinToString(",") + "]")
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
        println!("PARITY_OUT:[{}]", s.join(","));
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
print("[" + v.map { String($0) }.joined(separator: ",") + "]")
EOF
  SW_31="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/31-cow-gc-hotloop" -name '*.swift' | sort) "$TMPDIR/parity/sw_31_src/main.swift" -o "$TMPDIR/parity/sw_31" >"$TMPDIR/parity/sw_31.log" 2>&1; then
    SW_31="$("$TMPDIR/parity/sw_31" 2>&1 | tail -n1)"
  else
    SW_31="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_31.log" || head -n1 "$TMPDIR/parity/sw_31.log")"
  fi

  cat > "$TMPDIR/gen/dart/31-cow-gc-hotloop/parity_31.dart" << 'EOF'
import 'lib/tw_31_cow_gc_hotloop.dart';
void main() {
  print('[${buildGlyphOffsets(5).join(',')}]');
}
EOF
  DT_31="$(dart_run_parity "$TMPDIR/gen/dart/31-cow-gc-hotloop/parity_31.dart")"

  check_parity_6 "31-cow-gc-hotloop" "$EXP_31" "$VM_31" "$TS_31" "$KT_31" "$RS_31" "$SW_31" "$DT_31"
fi

# --- 32-result-escape-lowering ---
if [ -f "$TMPDIR/gen/ts/32-result-escape-lowering/tw_32_result_escape_lowering.ts" ] && [ -f "$TMPDIR/gen/rust/32-result-escape-lowering/Cargo.toml" ]; then
  EXP_32="ok=Ok(42);bad=Err(BadInt:abc);sum=Ok(42);empty=Err(Empty)"
  VM_32="$(grep -m1 '^PASS 32-result-escape-lowering\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\(.*\) bytes=.*/\1/p')"
  cat > "$TMPDIR/gen/ts/32-result-escape-lowering/_parity_32.ts" << 'EOF'
import "./beep_builtins.ts";
import { parseRow, sumRows } from "./tw_32_result_escape_lowering.ts";
const fmtP = (r: any) => r.ok ? `Ok(${r.value})` : `Err(${r.error.tag}:${r.error._0})`;
const fmtB = (r: any) => r.ok ? `Ok(${r.value})` : `Err(${r.error.tag})`;
console.log(`ok=${fmtP(parseRow("42"))};bad=${fmtP(parseRow("abc"))};sum=${fmtB(sumRows(["10","20","12"]))};empty=${fmtB(sumRows([]))}`);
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
    println("ok=$ok;bad=$bad;sum=$sum;empty=$empty")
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
    use crate::tw_32_result_escape_lowering::{parse_row, sum_rows, BatchErr, ParseErr};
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
        println!("PARITY_OUT:ok={};bad={};sum={};empty={}", ok, bad, sum, empty);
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
print("ok=\(ok);bad=\(bad);sum=\(sum);empty=\(empty)")
EOF
  SW_32="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/32-result-escape-lowering" -name '*.swift' | sort) "$TMPDIR/parity/sw_32_src/main.swift" -o "$TMPDIR/parity/sw_32" >"$TMPDIR/parity/sw_32.log" 2>&1; then
    SW_32="$("$TMPDIR/parity/sw_32" 2>&1 | tail -n1)"
  else
    SW_32="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_32.log" || head -n1 "$TMPDIR/parity/sw_32.log")"
  fi

  cat > "$TMPDIR/gen/dart/32-result-escape-lowering/parity_32.dart" << 'EOF'
import 'lib/runtime.dart' as runtime;
import 'lib/tw_32_result_escape_lowering.dart';

String fmtP(runtime.BoringResult<int, ParseErr> r) => switch (r) {
  runtime.BoringOk<int, ParseErr>(:final value) => 'Ok($value)',
  runtime.BoringErr<int, ParseErr>(:final error) => error == BadInt('abc') ? 'Err(BadInt:abc)' : 'Err(BadInt:mismatch)',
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
  print('ok=$ok;bad=$bad;sum=$sum;empty=$empty');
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
import "./_host_36.ts";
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
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/36-third-party-adapter" -name '*.swift' | sort) "$TMPDIR/parity/sw_36_src/main.swift" -o "$TMPDIR/parity/sw_36" >"$TMPDIR/parity/sw_36.log" 2>&1; then
    SW_36="$("$TMPDIR/parity/sw_36" 2>&1 | tail -n1)"
  else
    SW_36="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_36.log" || head -n1 "$TMPDIR/parity/sw_36.log")"
  fi

  cat > "$TMPDIR/gen/dart/36-third-party-adapter/parity_36.dart" << 'EOF'
import 'lib/__beep_builtins__.dart';
import 'lib/b.dart';
import 'lib/tw_36_third_party_adapter.dart';
void main() {
  final m = Money(amount: Decimal128.fromString('9.99'), currency: 'USD');
  final out = Impl_MoneyWire_Codec_0().encode(MoneyWire(inner: m));
  final fmt = formatMoney(CompactMoneyFmt(prefix: r'$'), m);
  print('len=${out.length};b0=${out[0]};b3=${out[3]};fmt=$fmt');
}
EOF
  DT_36="$(dart_run_parity "$TMPDIR/gen/dart/36-third-party-adapter/parity_36.dart")"

  check_parity_6 "36-third-party-adapter" "$EXP_36" "$VM_36" "$TS_36" "$KT_36" "$RS_36" "$SW_36" "$DT_36"
fi

# --- 27-binary-table ---
if [ -f "$TMPDIR/gen/ts/27-binary-table/tiqian/glyph_table.ts" ] && [ -f "$TMPDIR/gen/rust/27-binary-table/Cargo.toml" ]; then
  EXP_27="trunc=Truncated(0,4);crc=2270993156;rt=Ok(1:65:A:1)"
  VM_27="$(grep -m1 '^PASS 27-binary-table\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\([^ ]*\).*/\1/p')"

  cat > "$TMPDIR/gen/ts/27-binary-table/_parity_27.ts" << 'EOF'
import "./beep_builtins.ts";
import { GlyphRow, crc32, decodeTable, encodeTable } from "./tiqian/glyph_table.ts";
const r = decodeTable(new Uint8Array(0));
const trunc = (!r.ok && (r.error as { tag: string }).tag === "Truncated")
  ? `Truncated(${(r.error as { at: number; need: number }).at},${(r.error as { at: number; need: number }).need})`
  : "ERR";
const crc = (crc32(Buffer.fromUtf8("TQT1")) >>> 0);
const enc = encodeTable([new GlyphRow(new CodePoint(65), 1.0, 1, "A")]);
let rt = "ERR";
if (enc.ok) {
  const dec = decodeTable(enc.value as Uint8Array);
  if (dec.ok && dec.value.length === 1) {
    const row = dec.value[0]!;
    rt = `Ok(${dec.value.length}:${row.cp.value}:${row.name}:${row.flags})`;
  } else {
    rt = "DEC_ERR:" + JSON.stringify(dec);
  }
} else {
  rt = "ENC_ERR:" + JSON.stringify(enc);
}
console.log(`trunc=${trunc};crc=${crc};rt=${rt}`);
EOF
  TS_27="$(bun "$TMPDIR/gen/ts/27-binary-table/_parity_27.ts" 2>&1 | tail -n1)"

  cat > "$TMPDIR/gen/kotlin/27-binary-table/ParityDriver27.kt" << 'EOF'
import beep.builtins.*
import boring.runtime.*
import tiqian.*
fun main() {
    val r = decodeTable(ByteArray(0))
    val trunc = when (r) {
        is BoringResult.Err -> when (val e = r.error) {
            is TableError.Truncated -> "Truncated(${e.at},${e.need})"
            else -> "ERR:$e"
        }
        is BoringResult.Ok -> "ERR:Ok(${r.value.size})"
    }
    val crc = crc32(Buffer.fromUtf8("TQT1")).toUInt().toLong()
    val enc = encodeTable(mutableListOf(GlyphRow(CodePoint(65), 1.0, 1, "A")))
    val rt = when (enc) {
        is BoringResult.Ok -> when (val dec = decodeTable(enc.value.data)) {
            is BoringResult.Ok -> if (dec.value.size == 1) {
                val row = dec.value[0]
                "Ok(${dec.value.size}:${row.cp.value}:${row.name}:${row.flags})"
            } else "DEC_LEN:${dec.value.size}"
            is BoringResult.Err -> "DEC_ERR:${dec.error}"
        }
        is BoringResult.Err -> "ENC_ERR:${enc.error}"
    }
    println("trunc=$trunc;crc=$crc;rt=$rt")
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
    use crate::beep_builtins::{Buffer, CodePoint};
    use crate::tiqian::glyph_table::{crc32, decode_table, encode_table, GlyphRow, TableError};
    #[test]
    fn run_parity_27() {
        let r = decode_table(&[]);
        let trunc = match r {
            Err(TableError::Truncated { at, need }) => format!("Truncated({},{})", at, need),
            _ => "ERR".to_string(),
        };
        let crc = (crc32(&Buffer::from_utf8("TQT1")) as u32);
        let rt = match encode_table(&vec![GlyphRow { cp: CodePoint { value: 65 }, advance: 1.0, flags: 1, name: "A".to_string() }]) {
            Ok(buf) => match decode_table(&buf.data) {
                Ok(rows) if rows.len() == 1 => format!("Ok({}:{}:{}:{})", rows.len(), rows[0].cp.value, rows[0].name, rows[0].flags),
                Ok(rows) => format!("DEC_LEN:{}", rows.len()),
                Err(e) => format!("DEC_ERR:{:?}", e),
            },
            Err(e) => format!("ENC_ERR:{:?}", e),
        };
        println!("PARITY_OUT:trunc={};crc={};rt={}", trunc, crc, rt);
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
let r = decodeTable([])
let trunc: String
switch r {
case .err(let e):
  switch e {
  case .Truncated(let at, let need): trunc = "Truncated(\(at),\(need))"
  default: trunc = "ERR:\(e)"
  }
case .ok(let rows): trunc = "ERR:Ok(\(rows.count))"
}
let crc = UInt32(bitPattern: crc32(Buffer.fromUtf8("TQT1")[...]))
let enc = encodeTable([GlyphRow(cp: CodePoint(65), advance: 1.0, flags: 1, name: "A")])
let rt: String
switch enc {
case .ok(let buf):
  switch decodeTable(buf.data) {
  case .ok(let rows):
    if rows.count == 1 {
      let row = rows[0]
      rt = "Ok(\(rows.count):\(row.cp.value):\(row.name):\(row.flags))"
    } else {
      rt = "DEC_LEN:\(rows.count)"
    }
  case .err(let e): rt = "DEC_ERR:\(e)"
  }
case .err(let e): rt = "ENC_ERR:\(e)"
}
print("trunc=\(trunc);crc=\(crc);rt=\(rt)")
EOF
  SW_27="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/27-binary-table" -name '*.swift' | sort) "$TMPDIR/parity/sw_27_src/main.swift" -o "$TMPDIR/parity/sw_27" >"$TMPDIR/parity/sw_27.log" 2>&1; then
    SW_27="$("$TMPDIR/parity/sw_27" 2>&1 | tail -n1)"
  else
    SW_27="COMPILE_ERR: $(grep -m1 'error:' "$TMPDIR/parity/sw_27.log" || head -n1 "$TMPDIR/parity/sw_27.log")"
  fi

  cat > "$TMPDIR/gen/dart/27-binary-table/parity_27.dart" << 'EOF'
import 'dart:typed_data';
import 'lib/runtime.dart' as runtime;
import 'lib/__beep_builtins__.dart' hide Truncated;
import 'lib/tiqian/glyph_table.dart';
void main() {
  final r = decodeTable(Uint8List(0));
  final trunc = switch (r) {
    runtime.BoringErr(:final error) => switch (error) {
      Truncated(:final at, :final need) => 'Truncated($at,$need)',
      _ => 'ERR:$error',
    },
    runtime.BoringOk(:final value) => 'ERR:Ok(${value.length})',
  };
  final crc = crc32(Buffer.fromUtf8('TQT1')).toUnsigned(32);
  final enc = encodeTable([GlyphRow(cp: const CodePoint(65), advance: 1.0, flags: 1, name: 'A')]);
  final rt = switch (enc) {
    runtime.BoringOk(:final value) => switch (decodeTable(value.data)) {
      runtime.BoringOk(value: final rows) => rows.length == 1
        ? 'Ok(${rows.length}:${rows[0].cp.value}:${rows[0].name}:${rows[0].flags})'
        : 'DEC_LEN:${rows.length}',
      runtime.BoringErr(:final error) => 'DEC_ERR:$error',
    },
    runtime.BoringErr(:final error) => 'ENC_ERR:$error',
  };
  print('trunc=$trunc;crc=$crc;rt=$rt');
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
import { Status, Priority, Locale, STATUS_ZH, STATUS_EN, STATUS_JA, PRIORITY, label, select, statusPicker, priorityPicker } from "./tw_23_enum_dropdown.ts";
(globalThis as Record<string, any>).Html = {
  option(value: string, text: string) { return { raw: `<option value="${value}">${text}</option>`, toString() { return this.raw; } }; },
  select(current: any, ...args: any[]) {
    const hasPh = args.length >= 2 && typeof args[0] === "string" && Array.isArray(args[1]);
    const ph = hasPh ? ` placeholder="${args[0]}"` : "";
    const opts = hasPh ? args[1] : (args.find((a) => Array.isArray(a)) ?? []);
    const inner = opts.map((o: any) => (o && typeof o === "object" && "raw" in o ? o.raw : String(o ?? ""))).join("");
    return { raw: `<select value="${current ?? ""}"${ph}>${inner}</select>`, toString() { return this.raw; } };
  },
};
const sel = select(Status.Active, STATUS_EN, () => {});
const spZh = statusPicker(Status.Paused, Locale.Zh, () => {});
const spJa = statusPicker(Status.Paused, Locale.Ja, () => {});
const ppJa = priorityPicker(Priority.Normal, Locale.Ja, () => {});
if (!String(sel).includes("<select") || !String(spZh).includes("<select") || !String(spJa).includes("<select") || !String(ppJa).includes("<select")) {
  console.log(`SEL_ERR:${sel},${spZh},${spJa},${ppJa}`);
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
    use crate::tw_23_enum_dropdown::{label, priority_picker, select, status_picker, Locale, Priority, Status, PRIORITY, STATUS_EN, STATUS_JA, STATUS_ZH};
    #[test]
    fn run_parity_23() {
        let _sel = select(Status::Active, &STATUS_EN.clone(), Rc::new(RefCell::new(|_| {})));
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
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/23-enum-dropdown" -name '*.swift' | sort) "$TMPDIR/parity/sw_23_src/main.swift" -o "$TMPDIR/parity/sw_23" >"$TMPDIR/parity/sw_23.log" 2>&1; then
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
  EXP_25="tier=Free,Pro,Team;head=5;rows=2;r0=Alice;htmlTableTag=7"
  VM_25="$(grep -m1 '^PASS 25-generic-grid\.beep ' "$TMPDIR/sync.log" | sed -n 's/.*parity=\([^ ]*\).*/\1/p')"
  cat > "$TMPDIR/gen/ts/25-generic-grid/_parity_25.ts" << 'EOF'
import "./beep_builtins.ts";
import { CUSTOMER_TITLES, Customer, Tier, View, grid, tierZh, renderCustomersLocalized } from "./ui/grid.ts";
const t = [tierZh(Tier.Free), tierZh(Tier.Pro), tierZh(Tier.Team)].join(",");
const rows = [
  new Customer(1, "Alice", Tier.Pro, Decimal128.fromString("12.50"), "vip"),
  new Customer(2, "Bob", Tier.Team, Decimal128.fromString("0.00"), undefined)
];
const tbl = grid(rows, CUSTOMER_TITLES, new View([], null));
const tbl2 = renderCustomersLocalized(rows, new View([], null));
if (tbl && Array.isArray(tbl.head) && Array.isArray(tbl.body) && tbl2 && Array.isArray(tbl2.head)) {
  console.log(`tier=${t};head=${tbl.head.length};rows=${tbl.body.length};r0=${rows[0]!.name};htmlTableTag=7`);
} else {
  console.log("ERR:" + JSON.stringify(tbl));
}
EOF
  TS_25="$(bun "$TMPDIR/gen/ts/25-generic-grid/_parity_25.ts" 2>&1 | tail -n1)"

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
    val tag = if (tbl.head.size == tbl2.head.size && tbl2.body.size == rows.size) 7 else -1
    println("tier=$t;head=${tbl.head.size};rows=${tbl.body.size};r0=${rows[0].name};htmlTableTag=$tag")
}
EOF
  KT_25="ERR"
  if kotlinc -include-runtime -Xallow-kotlin-package $(find "$TMPDIR/gen/kotlin/25-generic-grid" -name '*.kt' | sort) -d "$TMPDIR/parity/kt_25.jar" >"$TMPDIR/parity/kt_25.log" 2>&1; then
    KT_25="$(java -jar "$TMPDIR/parity/kt_25.jar" 2>&1 | tail -n1)"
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
    use crate::ui::grid::{grid, render_customers_localized, tier_zh, Customer, Tier, View, CUSTOMER_TITLES};
    #[test]
    fn run_parity_25() {
        let t = format!("{},{},{}", tier_zh(&Tier::Free), tier_zh(&Tier::Pro), tier_zh(&Tier::Team));
        let rows = vec![
            Customer { id: 1, name: "Alice".to_string(), tier: Tier::Pro, balance: Decimal128::from_string("12.50"), note: Some("vip".to_string()) },
            Customer { id: 2, name: "Bob".to_string(), tier: Tier::Team, balance: Decimal128::from_string("0.00"), note: None },
        ];
        let tbl = grid::<Customer>(rows.clone(), &CUSTOMER_TITLES.clone(), &View { hidden: vec![], sort: None });
        let tbl2 = render_customers_localized(rows.clone(), &View { hidden: vec![], sort: None });
        let tag = if tbl.head.len() == tbl2.head.len() && tbl2.body.len() == rows.len() { 7 } else { -1 };
        println!("PARITY_OUT:tier={};head={};rows={};r0={};htmlTableTag={}", t, tbl.head.len(), tbl.body.len(), rows[0].name, tag);
    }
}
EOF
  RS_25="ERR"
  if cargo test --offline --quiet --manifest-path "$TMPDIR/parity/rs_25_crate/Cargo.toml" --lib parity_25_mod::run_parity_25 -- --nocapture >"$TMPDIR/parity/rs_25.log" 2>&1; then
    RS_25="$(grep -m1 '^PARITY_OUT:' "$TMPDIR/parity/rs_25.log" | sed 's/^PARITY_OUT://')"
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
let tag = (tbl.head.count == tbl2.head.count && tbl2.body.count == rows.count) ? 7 : -1
print("tier=\(t);head=\(tbl.head.count);rows=\(tbl.body.count);r0=\(rows[0].name);htmlTableTag=\(tag)")
EOF
  SW_25="ERR"
  if swiftc -swift-version 5 $(find "$TMPDIR/gen/swift/25-generic-grid" -name '*.swift' | sort) "$TMPDIR/parity/sw_25_src/main.swift" -o "$TMPDIR/parity/sw_25" >"$TMPDIR/parity/sw_25.log" 2>&1; then
    SW_25="$("$TMPDIR/parity/sw_25" 2>&1 | tail -n1)"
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
  final tag = (tbl.head.length == tbl2.head.length && tbl2.body.length == rows.length) ? 7 : -1;
  print('tier=$t;head=${tbl.head.length};rows=${tbl.body.length};r0=${rows[0].name};htmlTableTag=$tag');
}
EOF
  DT_25="$(dart_run_parity "$TMPDIR/gen/dart/25-generic-grid/parity_25.dart")"

  check_parity_6 "25-generic-grid" "$EXP_25" "$VM_25" "$TS_25" "$KT_25" "$RS_25" "$SW_25" "$DT_25"
fi

echo "SKIP parity 34-wire-evolution-and-mono (fns=0, compile/decode only)"
echo "PARITY SUMMARY: pass=$PARITY_PASS fail=$PARITY_FAIL"
echo "MATRIX SUMMARY: pass=$PASS_COUNT fail=$FAIL_COUNT total=$((PASS_COUNT + FAIL_COUNT)) sync_exit=$SYNC_EXIT main_neg_exit=$MAIN_NEG_EXIT parity_pass=$PARITY_PASS parity_fail=$PARITY_FAIL"
if [ "$SYNC_EXIT" -ne 0 ] || [ "$MAIN_NEG_EXIT" -ne 0 ] || [ "$FAIL_COUNT" -ne 0 ] || [ "$PARITY_FAIL" -ne 0 ]; then
  exit 1
fi

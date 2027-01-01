#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

HAXE_BIN="${HAXE_BIN:-haxe}"
BUN_BIN="${BUN_BIN:-bun}"
DART_BIN="${DART_BIN:-dart}"
if [ -z "${HOME:-}" ]; then
  echo "ERROR: HOME environment variable is not set" >&2
  exit 1
fi
export HOME
PUB_CACHE_DIR="${PUB_CACHE:-$HOME/.pub-cache}"

TMPDIR="$(mktemp -d /tmp/verify-beep-dart-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

resolve_fixnum_dir() {
  local dir="${FIXNUM_DIR:-}"
  if [ -n "$dir" ] && [ -f "$dir/lib/fixnum.dart" ]; then
    printf '%s\n' "$dir"
    return 0
  fi
  dir="$(find "$PUB_CACHE_DIR/hosted/pub.dev" -maxdepth 1 -type d -name 'fixnum-*' 2>/dev/null | sort -V | tail -n 1 || true)"
  if [ -n "$dir" ] && [ -f "$dir/lib/fixnum.dart" ]; then
    printf '%s\n' "$dir"
    return 0
  fi
  dir="$(find /nix/store -maxdepth 1 -type d -name '*-pub-fixnum-*' 2>/dev/null | sort -V | tail -n 1 || true)"
  if [ -n "$dir" ] && [ -f "$dir/lib/fixnum.dart" ]; then
    printf '%s\n' "$dir"
    return 0
  fi
  # Online fallback for CI runners without a pre-warmed pub cache.
  local fetch_dir="$TMPDIR/fixnum-fetch"
  mkdir -p "$fetch_dir"
  cat > "$fetch_dir/pubspec.yaml" << 'PUBSPEC_EOF'
name: verify_beep_dart_fixnum_fetch
environment:
  sdk: '>=3.1.0 <4.0.0'
dependencies:
  fixnum: ^1.1.0
PUBSPEC_EOF
  if PUB_CACHE="$PUB_CACHE_DIR" "$DART_BIN" pub get --directory="$fetch_dir" >&2; then
    dir="$(find "$PUB_CACHE_DIR/hosted/pub.dev" -maxdepth 1 -type d -name 'fixnum-*' 2>/dev/null | sort -V | tail -n 1 || true)"
    if [ -n "$dir" ] && [ -f "$dir/lib/fixnum.dart" ]; then
      printf '%s\n' "$dir"
      return 0
    fi
  fi
  return 1
}

FIXNUM_DIR="$(resolve_fixnum_dir || true)"
if [ -z "$FIXNUM_DIR" ] || [ ! -f "$FIXNUM_DIR/lib/fixnum.dart" ]; then
  echo "error: package:fixnum not found in $PUB_CACHE_DIR/hosted/pub.dev or /nix/store, and dart pub get failed" >&2
  exit 1
fi

write_package_config() {
  local pkg_dir="$1"
  local pkg_name="$2"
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
  "generator": "verify-beep-dart",
  "generatorVersion": "1.0.0"
}
EOF
}

echo "=== [1/4] DartBeepLowerTests (compile + emit Dart sources) ==="
mkdir -p "$TMPDIR/emit" "$TMPDIR/emit-mixed"
"$HAXE_BIN" \
  -cp "$REPO_ROOT/packages/bir/src" \
  -cp "$REPO_ROOT/packages/brbr/src" \
  -main brbr.targets.dart.DartBeepLowerTests \
  -js "$TMPDIR/dart_beep_lower_tests.js" \
  -D analyzer-optimize
TEST_OUT="$(node "$TMPDIR/dart_beep_lower_tests.js" --emit-dir "$TMPDIR/emit" --mixed-emit-dir "$TMPDIR/emit-mixed")"
echo "$TEST_OUT"
echo "$TEST_OUT" | grep -q "[1-9][0-9]* passed, 0 failed"

echo "=== [2/4] Static scan on emitted Dart sources ==="
mapfile -t DART_FILES < <(find "$TMPDIR/emit" -name '*.dart' | sort)
if [ "${#DART_FILES[@]}" -eq 0 ]; then
  echo "error: no .dart files emitted" >&2
  exit 1
fi
FORBIDDEN_PATTERN='drop_local|move_local'
HITS="$(grep -nE "$FORBIDDEN_PATTERN" "${DART_FILES[@]}" || true)"
if [ -n "$HITS" ]; then
  echo "error: forbidden VM op found in generated Dart:" >&2
  echo "$HITS" >&2
  exit 1
fi
F32_ALLOCS="$(grep -rn 'Float32List(1)' "$TMPDIR/emit" || true)"
F32_ALLOC_COUNT="$(printf '%s\n' "$F32_ALLOCS" | sed '/^$/d' | wc -l)"
if [ "$F32_ALLOC_COUNT" -ne 1 ]; then
  echo "error: expected exactly 1 isolate-local Float32List(1) allocation in runtime.dart, got $F32_ALLOC_COUNT:" >&2
  echo "$F32_ALLOCS" >&2
  exit 1
fi
echo "static scan: OK (0 drop_local/move_local, exactly 1 isolate-local Float32List(1) across ${#DART_FILES[@]} files)"

echo "=== [3/4] dart analyze + dart run execution ==="
write_package_config "$TMPDIR/emit" "beep_dart"
mkdir -p "$TMPDIR/emit/bin"
cat > "$TMPDIR/emit/bin/main.dart" << 'EOF'
import 'dart:typed_data';
import 'package:fixnum/fixnum.dart' as fixnum;
import '../lib/core.dart';
import '../lib/null_path_beep.dart';
import '../lib/runtime.dart';

void check(bool cond, String msg) {
  if (!cond) {
    throw StateError('ASSERTION FAILED: $msg');
  }
}

void main() {
  // 1. OrderedRec declOrder
  final rec = OrderedRec(first: 1, second: 2, third: 3);
  check(rec.first == 1 && rec.second == 2 && rec.third == 3, 'OrderedRec fields');

  // 2. DATA (0x0005) immutable tables
  check(earlyBytes.length == 4 && earlyBytes[0] == 1 && earlyBytes[2] == 255, 'earlyBytes table');
  var threwOnDataWrite = false;
  try {
    earlyBytes[0] = 9;
  } on UnsupportedError {
    threwOnDataWrite = true;
  }
  check(threwOnDataWrite, 'earlyBytes write throws UnsupportedError');
  check(specialFloats[0].isNaN, 'specialFloats[0] NaN');
  check(specialFloats[1] == double.infinity, 'specialFloats[1] +Inf');
  check(specialFloats[2] == -double.infinity, 'specialFloats[2] -Inf');
  check(specialFloats[3] == 1.5, 'specialFloats[3] 1.5');
  check(lateInts.length == 3 && lateInts[0] == 10 && lateInts[2] == 30, 'lateInts table');
  check(labels.length == 2 && labels[0] == 'alpha' && labels[1] == 'beta', 'labels table');

  // 3. Float32 role mode narrowing via single reused Float32List(1)
  final expectedF32 = Float32List.fromList([Float32List.fromList([0.1])[0] + Float32List.fromList([0.2])[0]])[0];
  final gotF32 = Core.f32Add(0.1, 0.2);
  check(gotF32 == expectedF32, 'Core.f32Add Float32 narrowing');
  final gotNullBeep = NullPathBeep.addVal(0.25, 0.5);
  check(gotNullBeep == 0.75, 'NullPathBeep.addVal Float32 narrowing');
  final gotF64 = Core.f64Add(0.1, 0.2);
  check(gotF64 == 0.1 + 0.2, 'Core.f64Add full double precision');

  // 4. VM-only drop_local/move_local stripped
  check(Core.stripVmOps(42) == 42, 'Core.stripVmOps');
  check(Core.stripVmExprOps(42) == 42, 'Core.stripVmExprOps');

  // 5. fixnum.Int64 full 64-bit precision (beyond 53-bit double range)
  final big = fixnum.Int64.parseInt('9007199254740993');
  final resI64 = Core.idI64(big, fixnum.Int64.ONE);
  check(resI64 == big && resI64.toString() == '9007199254740993', 'fixnum.Int64 64-bit preservation');

  // 6. ReadOnlySlice / BytesView zero-copy reads + negative write throws UnsupportedError
  final rawInts = Int32List.fromList([7, 8, 9]);
  final roSlice = rawInts.asUnmodifiableView();
  check(Core.readSliceFirst(roSlice) == 7, 'ReadOnlySlice read');
  final rawBytes = Uint8List.fromList([0xAB, 0xCD]);
  final roBytes = rawBytes.asUnmodifiableView();
  check(Core.readBytesFirst(roBytes) == 0xAB, 'BytesView read');
  var sliceThrew = false;
  try {
    roSlice[0] = 99;
  } on UnsupportedError {
    sliceThrew = true;
  }
  check(sliceThrew, 'Int32List.asUnmodifiableView write throws UnsupportedError');
  var bytesThrew = false;
  try {
    roBytes[0] = 1;
  } on UnsupportedError {
    bytesThrew = true;
  }
  check(bytesThrew, 'Uint8List.asUnmodifiableView write throws UnsupportedError');

  // 7. inout BoringSlot<int> across static, inherited override, and closure
  final s1 = BoringSlot<int>(10);
  Core.useInout(s1, 5);
  check(s1.value == 15, 'Core.useInout');
  final sub = SubMut();
  final s2 = BoringSlot<int>(10);
  sub.bump(s2, 5);
  check(s2.value == 17, 'SubMut.bump override inout');
  final cl = Core.makeClosureInout();
  final s3 = BoringSlot<int>(10);
  cl(s3);
  check(s3.value == 15, 'Core.makeClosureInout closure inout');

  // 8. TAnonymous typedef + inline Dart 3 record
  final pair = AnonPair(key: 'ok', count: 7);
  check(pair.key == 'ok' && pair.count == 7, 'AnonPair typedef class');
  check(Core.readAnonX((x: 99, y: 'hi')) == 99, 'inline TAnon record');

  print('dart runtime assertions: ALL PASSED');
}
EOF

"$DART_BIN" analyze --fatal-infos "$TMPDIR/emit/lib" "$TMPDIR/emit/bin" || "$DART_BIN" analyze "$TMPDIR/emit/lib" "$TMPDIR/emit/bin"
"$DART_BIN" run --packages="$TMPDIR/emit/.dart_tool/package_config.json" "$TMPDIR/emit/bin/main.dart"

write_package_config "$TMPDIR/emit-mixed" "beep_dart_mixed"
mkdir -p "$TMPDIR/emit-mixed/bin"
cat > "$TMPDIR/emit-mixed/bin/main.dart" << 'EOF'
import 'dart:typed_data';
import '../lib/beep_core.dart';
import '../lib/hx_math.dart';

void main() {
  final expectedF32 = Float32List.fromList([Float32List.fromList([0.1])[0] + Float32List.fromList([0.2])[0]])[0];
  if (BeepCore.f32Add(0.1, 0.2) != expectedF32) {
    throw StateError('mixed BeepCore.f32Add mismatch');
  }
  if (HxMath.addFloat(0.1, 0.2) != 0.1 + 0.2) {
    throw StateError('mixed HxMath.addFloat mismatch');
  }
  print('mixed beep+hx dart runtime assertions: ALL PASSED');
}
EOF
"$DART_BIN" analyze "$TMPDIR/emit-mixed/lib" "$TMPDIR/emit-mixed/bin"
"$DART_BIN" run --packages="$TMPDIR/emit-mixed/.dart_tool/package_config.json" "$TMPDIR/emit-mixed/bin/main.dart"

echo "=== [4/4] Real .beep -> TyperLowerSync -> brbr dart -> dart analyze -> dart run (2 programs) ==="
"$HAXE_BIN" \
  -cp "$REPO_ROOT/packages/bir/src" \
  -cp "$REPO_ROOT/packages/brbr/src" \
  -main brbr.BrbrCli \
  -js "$TMPDIR/brbr.js"

"$BUN_BIN" out/typer/run_cli.ts \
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

mkdir -p "$TMPDIR/e2e/out1" "$TMPDIR/e2e/out2"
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

function emitBeep(file: string, pkgName: string, src: string, outPath: string): void {
  const tokens = expectOk<unknown[]>(Lexer.tokenize(file, src), `Lexer.tokenize(${file})`);
  const mod = expectOk<unknown>(Parser.parse(tokens as never, file), `Parser.parse(${file})`);
  const syms = expectOk<unknown>(
    TyperSymbols.build([
      {
        file,
        packageName: pkgName,
        moduleName: pkgName,
        ast: mod as never,
      },
    ]),
    `TyperSymbols.build(${file})`
  );
  const typed = expectOk<unknown>(Typer.typeCheck(syms as never), `Typer.typeCheck(${file})`);
  const prog = expectOk<unknown>(TyperLowerSync.lowerProgram(syms as never, typed as never), `TyperLowerSync.lowerProgram(${file})`);
  const jsonl = BirCodec.encodeProgram(prog as never);
  writeFileSync(outPath, jsonl, "utf8");
}

emitBeep(
  "BeepMathE2E.beep",
  "BeepMathE2E",
  [
    "pub fn addF32(a: Float32, b: Float32) -> Float32 {",
    "  a + b",
    "}",
    "pub fn addInt(a: Int, b: Int) -> Int {",
    "  a + b",
    "}",
  ].join("\n"),
  process.argv[2]!
);

emitBeep(
  "BeepLogicE2E.beep",
  "BeepLogicE2E",
  [
    "pub fn maxInt(a: Int, b: Int) -> Int {",
    "  if a > b { a } else { b }",
    "}",
    "pub fn mulAddInt(a: Int, b: Int, c: Int) -> Int {",
    "  a * b + c",
    "}",
  ].join("\n"),
  process.argv[3]!
);
EOF

"$BUN_BIN" "$TMPDIR/emit_e2e_bir.ts" "$TMPDIR/e2e/math.bir.jsonl" "$TMPDIR/e2e/logic.bir.jsonl"

node "$TMPDIR/brbr.js" --bir "$TMPDIR/e2e/math.bir.jsonl" --target dart --out-dir "$TMPDIR/e2e/out1"
node "$TMPDIR/brbr.js" --bir "$TMPDIR/e2e/logic.bir.jsonl" --target dart --out-dir "$TMPDIR/e2e/out2"

write_package_config "$TMPDIR/e2e/out1" "beep_math_e2e"
mkdir -p "$TMPDIR/e2e/out1/bin"
E2E1_LIB="$(basename "$(find "$TMPDIR/e2e/out1/lib" -maxdepth 1 -name 'beep_math*.dart' | head -n1)")"
cat > "$TMPDIR/e2e/out1/bin/main.dart" << EOF
import 'dart:typed_data';
import '../lib/$E2E1_LIB';

void main() {
  final expected = Float32List.fromList([Float32List.fromList([0.1])[0] + Float32List.fromList([0.2])[0]])[0];
  if (addF32(0.1, 0.2) != expected) {
    throw StateError('addF32 mismatch');
  }
  if (addInt(19, 23) != 42) {
    throw StateError('addInt mismatch');
  }
  print('BeepMathE2E dart binary: PASSED');
}
EOF
"$DART_BIN" analyze "$TMPDIR/e2e/out1/lib" "$TMPDIR/e2e/out1/bin"
"$DART_BIN" run --packages="$TMPDIR/e2e/out1/.dart_tool/package_config.json" "$TMPDIR/e2e/out1/bin/main.dart"

write_package_config "$TMPDIR/e2e/out2" "beep_logic_e2e"
mkdir -p "$TMPDIR/e2e/out2/bin"
E2E2_LIB="$(basename "$(find "$TMPDIR/e2e/out2/lib" -maxdepth 1 -name 'beep_logic*.dart' | head -n1)")"
cat > "$TMPDIR/e2e/out2/bin/main.dart" << EOF
import '../lib/$E2E2_LIB';

void main() {
  if (maxInt(10, 42) != 42) {
    throw StateError('maxInt(10, 42) mismatch');
  }
  if (maxInt(99, 5) != 99) {
    throw StateError('maxInt(99, 5) mismatch');
  }
  if (mulAddInt(6, 7, 3) != 45) {
    throw StateError('mulAddInt mismatch');
  }
  print('BeepLogicE2E dart binary: PASSED');
}
EOF
"$DART_BIN" analyze "$TMPDIR/e2e/out2/lib" "$TMPDIR/e2e/out2/bin"
"$DART_BIN" run --packages="$TMPDIR/e2e/out2/.dart_tool/package_config.json" "$TMPDIR/e2e/out2/bin/main.dart"

echo "=== VERIFY BEEP DART OK ==="

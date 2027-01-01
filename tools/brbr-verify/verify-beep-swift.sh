#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

HAXE_BIN="${HAXE_BIN:-haxe}"
BUN_BIN="${BUN_BIN:-bun}"
SWIFT_BIN_DIR="${SWIFT_BIN_DIR:-}"
if [ -n "$SWIFT_BIN_DIR" ] && [ -d "$SWIFT_BIN_DIR" ]; then
  export PATH="$SWIFT_BIN_DIR:$PATH"
fi
if [ -z "${HOME:-}" ]; then
  echo "ERROR: HOME environment variable is not set" >&2
  exit 1
fi
export HOME

run_swift_bin() {
  local bin="$1"
  if [ -n "${BORING_SWIFT_DYNAMIC_LINKER:-}" ] && [ -x "${BORING_SWIFT_DYNAMIC_LINKER}" ]; then
    local glibc_lib
    glibc_lib="$(dirname "${BORING_SWIFT_DYNAMIC_LINKER}")"
    "${BORING_SWIFT_DYNAMIC_LINKER}" --library-path "${glibc_lib}${BORING_SWIFT_LIBDISPATCH:+:${BORING_SWIFT_LIBDISPATCH}}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" "$bin"
  elif [ -n "${BORING_SWIFT_LIBDISPATCH:-}" ]; then
    LD_LIBRARY_PATH="${BORING_SWIFT_LIBDISPATCH}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" "$bin"
  else
    "$bin"
  fi
}

TMPDIR="$(mktemp -d /tmp/verify-beep-swift-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "=== [1/4] SwiftBeepLowerTests (compile + emit Swift sources) ==="
mkdir -p "$TMPDIR/emit" "$TMPDIR/emit-mixed"
"$HAXE_BIN" \
  -cp "$REPO_ROOT/packages/bir/src" \
  -cp "$REPO_ROOT/packages/brbr/src" \
  -main brbr.targets.swift.SwiftBeepLowerTests \
  -js "$TMPDIR/swift_beep_lower_tests.js" \
  -D analyzer-optimize
TEST_OUT="$(node "$TMPDIR/swift_beep_lower_tests.js" --emit-dir "$TMPDIR/emit" --mixed-emit-dir "$TMPDIR/emit-mixed")"
echo "$TEST_OUT"
echo "$TEST_OUT" | grep -q "[1-9][0-9]* passed, 0 failed"

echo "=== [2/4] Static scan on emitted Swift sources ==="
mapfile -t SWIFT_FILES < <(find "$TMPDIR/emit" -name '*.swift' ! -name 'Package.swift' | sort)
if [ "${#SWIFT_FILES[@]}" -eq 0 ]; then
  echo "error: no .swift files emitted" >&2
  exit 1
fi
FORBIDDEN_PATTERN='Unsafe|try!|as!|drop_local|move_local|addingProduct'
HITS="$(grep -nE "$FORBIDDEN_PATTERN" "${SWIFT_FILES[@]}" || true)"
if [ -n "$HITS" ]; then
  echo "error: forbidden pattern found in generated Swift:" >&2
  echo "$HITS" >&2
  exit 1
fi
echo "static scan: OK (0 Unsafe/try!/as!/drop_local/move_local/addingProduct across ${#SWIFT_FILES[@]} files)"

echo "=== [3/4] swiftc compile + generated Swift binary execution ==="
cat > "$TMPDIR/emit/main.swift" << 'EOF'
enum DivErr: Error, Equatable {
  case divByZero
}

func check(_ cond: Bool, _ msg: String) {
  if !cond {
    fatalError("ASSERTION FAILED: \(msg)")
  }
}

// 1. OrderedRec declOrder
let rec = OrderedRec(first: 1, second: 2, third: 3)
check(rec.first == 1 && rec.second == 2 && rec.third == 3, "OrderedRec fields")

// 2. DATA (0x0005) immutable let tables
check(earlyBytes == [1, 2, 255, 0], "earlyBytes table")
check(specialFloats[0].isNaN, "specialFloats[0] NaN")
check(specialFloats[1] == Double.infinity, "specialFloats[1] +Inf")
check(specialFloats[2] == -Double.infinity, "specialFloats[2] -Inf")
check(specialFloats[3] == 1.5, "specialFloats[3] 1.5")
check(lateInts == [10, 20, 30], "lateInts table")
check(labels == ["alpha", "beta"], "labels table")

// 3. Float32 role mode in .beep & filePath==null Beep module vs Double in non-.beep .hx module
let f32Sum: Float = Core.f32Add(0.1, 0.2)
check(f32Sum == Float(0.1) + Float(0.2), "Core.f32Add Float32 precision")
let nbSum: Float = NullPathBeep.addVal(0.25, 0.5)
check(nbSum == Float(0.75), "NullPathBeep.addVal Float32 precision")
let f64Sum: Double = Core.f64Add(0.1, 0.2)
check(f64Sum == Double(0.1) + Double(0.2), "Core.f64Add Double precision")

// 4. VM-only drop_local/move_local stripped (statement + expression EMeta)
check(Core.stripVmOps(42) == 42, "Core.stripVmOps")
check(Core.stripVmExprOps(42) == 42, "Core.stripVmExprOps")

// 5. BeepResult<T, E> + .toSwiftResult() + .get() throws(E)
let okRes: BeepResult<Int32, String> = Core.safeDiv(10, 2)
let errRes: BeepResult<Int32, String> = Core.safeDiv(10, 0)
check(okRes.isOk() && !okRes.isErr(), "okRes isOk")
check(!errRes.isOk() && errRes.isErr(), "errRes isErr")
switch okRes.toSwiftResult() {
case .success(let v): check(v == 5, "okRes.toSwiftResult value")
case .failure: check(false, "okRes.toSwiftResult unexpected failure")
}
switch errRes.toSwiftResult() {
case .success: check(false, "errRes.toSwiftResult unexpected success")
case .failure(let e): check(e == "div_by_zero", "errRes.toSwiftResult error")
}
let typedOk: BeepResult<Int32, DivErr> = .ok(77)
let typedErr: BeepResult<Int32, DivErr> = .err(.divByZero)
do {
  let v = try typedOk.get()
  check(v == 77, "typed throws get() ok")
} catch let e {
  check(false, "unexpected typed error: \(e)")
}
var caughtTyped = false
do {
  _ = try typedErr.get()
} catch let e {
  caughtTyped = (e == .divByZero)
}
check(caughtTyped, "typed throws get() err")

// 6. inout &x across direct static, inherited subclass override, and local closure calls
var directAcc: Int32 = 10
Core.useInout(&directAcc, 5)
check(directAcc == 15, "Core.useInout direct")
check(Core.callDirectInout(8) == 18, "Core.callDirectInout")
let sub = SubMut()
check(Core.callInheritedInout(sub, 10) == 17, "Core.callInheritedInout")
check(Core.callLocalInout(10) == 15, "Core.callLocalInout")

// 7. Page 64 KiB [UInt8] reference-identity mutation (zero copy, zero Unsafe)
let page = Page()
check(Core.touchPage(page) == 65536, "Page default size 64 KiB")
let alias = page
check(alias.writeU8(0, 0xAB), "Page writeU8")
check(page.readU8(0) == 0xAB, "Page shared backing storage without CoW copy")
check(alias.writeU32LE(4, 0xDEADBEEF), "Page writeU32LE")
check(page.readU32LE(4) == 0xDEADBEEF, "Page readU32LE")
check(page.readU8(65536) == nil, "Page readU8 bounds check")
check(!page.writeU32LE(65534, 1), "Page writeU32LE bounds check")
check(alias.writeBytes(10, [11, 22, 33]), "Page writeBytes")
check(page.readBytes(10, 3) == [11, 22, 33], "Page readBytes")

print("swift runtime assertions: ALL PASSED")
EOF

swiftc "${SWIFT_FILES[@]}" "$TMPDIR/emit/main.swift" -o "$TMPDIR/beep_swift_runner"
run_swift_bin "$TMPDIR/beep_swift_runner"

mapfile -t MIXED_SWIFT_FILES < <(find "$TMPDIR/emit-mixed" -name '*.swift' ! -name 'Package.swift' | sort)
cat > "$TMPDIR/emit-mixed/main.swift" << 'EOF'
let f32Sum: Float = Core.f32Add(0.1, 0.2)
if f32Sum != Float(0.1) + Float(0.2) { fatalError("mixed Core.f32Add mismatch") }
let hxSum: Double = HxMath.addFloat(0.1, 0.2)
if hxSum != Double(0.1) + Double(0.2) { fatalError("mixed HxMath.addFloat mismatch") }
let r: BeepResult<Int32, String> = Core.safeDiv(12, 3)
if !r.isOk() { fatalError("mixed BeepResult mismatch") }
let p = Page()
if Core.touchPage(p) != 65536 { fatalError("mixed Page mismatch") }
print("mixed beep+hx swift runtime assertions: ALL PASSED")
EOF
swiftc "${MIXED_SWIFT_FILES[@]}" "$TMPDIR/emit-mixed/main.swift" -o "$TMPDIR/beep_swift_mixed_runner"
run_swift_bin "$TMPDIR/beep_swift_mixed_runner"

echo "=== [4/4] Real .beep -> TyperLowerSync -> brbr swift -> swiftc -> binary (2 programs) ==="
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

node "$TMPDIR/brbr.js" --bir "$TMPDIR/e2e/math.bir.jsonl" --target swift --out-dir "$TMPDIR/e2e/out1"
node "$TMPDIR/brbr.js" --bir "$TMPDIR/e2e/logic.bir.jsonl" --target swift --out-dir "$TMPDIR/e2e/out2"

cat > "$TMPDIR/e2e/out1/main.swift" << 'EOF'
let f: Float = addF32(0.1, 0.2)
if f != Float(0.1) + Float(0.2) { fatalError("addF32 mismatch") }
if addInt(19, 23) != 42 { fatalError("addInt mismatch") }
print("BeepMathE2E swift binary: PASSED")
EOF
mapfile -t E2E1_FILES < <(find "$TMPDIR/e2e/out1" -name '*.swift' ! -name 'Package.swift' | sort)
swiftc "${E2E1_FILES[@]}" -o "$TMPDIR/e2e/math_bin"
run_swift_bin "$TMPDIR/e2e/math_bin"

cat > "$TMPDIR/e2e/out2/main.swift" << 'EOF'
if maxInt(10, 42) != 42 { fatalError("maxInt(10, 42) mismatch") }
if maxInt(99, 5) != 99 { fatalError("maxInt(99, 5) mismatch") }
if mulAddInt(6, 7, 3) != 45 { fatalError("mulAddInt mismatch") }
print("BeepLogicE2E swift binary: PASSED")
EOF
mapfile -t E2E2_FILES < <(find "$TMPDIR/e2e/out2" -name '*.swift' ! -name 'Package.swift' | sort)
swiftc "${E2E2_FILES[@]}" -o "$TMPDIR/e2e/logic_bin"
run_swift_bin "$TMPDIR/e2e/logic_bin"

echo "=== VERIFY BEEP SWIFT OK ==="

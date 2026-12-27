#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

if [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  exec nix develop --offline --command bash "$0" "$@"
fi

TMPDIR="$(mktemp -d /tmp/verify-beep-kotlin-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "=== [1/4] KotlinBeepLowerTests (compile + emit Kotlin) ==="
mkdir -p "$TMPDIR/emit"
haxe \
  -cp "$REPO_ROOT/packages/bir/src" \
  -cp "$REPO_ROOT/packages/brbr/src" \
  -main brbr.targets.kotlin.KotlinBeepLowerTests \
  -js "$TMPDIR/kotlin_beep_lower_tests.js" \
  -D analyzer-optimize
TEST_OUT="$(node "$TMPDIR/kotlin_beep_lower_tests.js" --emit-dir "$TMPDIR/emit")"
echo "$TEST_OUT"
echo "$TEST_OUT" | grep -q "[1-9][0-9]* passed, 0 failed"

echo "=== [2/4] Static scan on emitted beep/Core.kt ==="
CORE_KT="$TMPDIR/emit/beep/Core.kt"
test -f "$CORE_KT"
if grep -q "drop_local\|move_local\|fma(" "$CORE_KT"; then
  echo "error: forbidden VM-only or FMA symbol found in $CORE_KT" >&2
  exit 1
fi
THROW_COUNT="$(grep -c "throw " "$CORE_KT" || true)"
if [ "$THROW_COUNT" -ne 1 ]; then
  echo "error: expected exactly 1 throw (panic) in $CORE_KT, got $THROW_COUNT" >&2
  exit 1
fi
echo "static scan: OK (0 drop_local/move_local/fma, 1 throw for panic)"

echo "=== [3/4] kotlinc + JVM execution (128 KiB DATA chunking + ReadOnlyBufferException) ==="
cat > "$TMPDIR/emit/beep/Main.kt" << 'EOF'
package beep

import boring.rt.BoringResult
import java.nio.ReadOnlyBufferException

private fun check(cond: Boolean, msg: String) {
    if (!cond) throw AssertionError("FAIL: $msg")
}

fun main() {
    // 1. Large 128 KiB DKBytes IrDataTable chunked loader verification
    check(LargeBytesData.length == 131072, "LargeBytesData.length")
    val roBytes = LargeBytesData.readOnlyView()
    val roBytes2 = LargeBytesData.readOnlyView()
    check(roBytes.remaining() == 131072, "roBytes.remaining()")
    roBytes.position(10)
    check(roBytes2.position() == 0, "roBytes2 position independent of roBytes")
    val indices = intArrayOf(0, 1, 4095, 4096, 65536, 131071)
    for (i in indices) {
        val expected = (((i * 37) + 13) and 0xFF).toByte()
        check(roBytes.get(i) == expected, "roBytes.get($i)")
    }
    var bytesRoCaught = false
    try {
        roBytes.put(0, 99.toByte())
    } catch (_: ReadOnlyBufferException) {
        bytesRoCaught = true
    }
    check(bytesRoCaught, "BytesView write MUST throw ReadOnlyBufferException")

    // 2. Large DKInts (> 512 elems) chunked array + KMP-portable List<Int> readOnlyInt32View + asList() verification
    check(LargeIntsData.data.size == 600, "LargeIntsData.data.size")
    val roInts = LargeIntsData.readOnlyInt32View()
    check(roInts.size == 600, "roInts.size")
    for (i in intArrayOf(0, 511, 512, 599)) {
        val expected = i * 3 + 7
        check(LargeIntsData.data[i] == expected, "LargeIntsData.data[$i]")
        check(roInts[i] == expected, "roInts[$i]")
    }
    var intsRoCaught = false
    try {
        @Suppress("UNCHECKED_CAST")
        (roInts as MutableList<Int>)[0] = 99
    } catch (e: RuntimeException) {
        if (e is UnsupportedOperationException || e is ClassCastException) {
            intsRoCaught = true
        } else {
            throw e
        }
    }
    check(intsRoCaught, "ReadOnlyInt32View write MUST throw UnsupportedOperationException or ClassCastException")
    var listRoCaught = false
    try {
        @Suppress("UNCHECKED_CAST")
        (LargeIntsData.data as MutableList<Int>)[0] = 99
    } catch (e: RuntimeException) {
        if (e is UnsupportedOperationException || e is ClassCastException) {
            listRoCaught = true
        } else {
            throw e
        }
    }
    check(listRoCaught, "LargeIntsData.data MUST reject mutation via cast")

    // 2b. DKFloats special IEEE values (NaN, Infinity, -Infinity)
    check(SpecialFloatsData.data.size == 4, "SpecialFloatsData.data.size")
    check(SpecialFloatsData.data[0].isNaN(), "SpecialFloatsData.data[0].isNaN()")
    check(SpecialFloatsData.data[1] == Double.POSITIVE_INFINITY, "SpecialFloatsData.data[1] == +Inf")
    check(SpecialFloatsData.data[2] == Double.NEGATIVE_INFINITY, "SpecialFloatsData.data[2] == -Inf")
    check(SpecialFloatsData.data[3] == 1.5, "SpecialFloatsData.data[3] == 1.5")

    // 3. BoringResult sealed class (zero throw on recoverable errors)
    val ok = Core.safeDiv(10, 2)
    check(ok is BoringResult.Ok && ok.value == 5, "safeDiv(10, 2)")
    val err = Core.safeDiv(10, 0)
    check(err is BoringResult.Err && err.error == "div_by_zero", "safeDiv(10, 0)")

    // 4. Float32 narrowing & Double preservation
    check(Core.f32Add(0.1f, 0.2f) == (0.1f + 0.2f), "f32Add")
    check(Core.f32FromDouble(1.123456789012345) == 1.123456789012345.toFloat(), "f32FromDouble")
    check(Core.f64Add(0.1, 0.2) == (0.1 + 0.2), "f64Add")

    // 5. inout boxing, pass-through forwarding, inheritance, and single-eval side effects
    check(Core.useInout(10, 5) == 15, "useInout(10, 5)")
    check(Core.callInheritedInout(10, 7) == 17, "callInheritedInout(10, 7)")
    check(Core.inoutSideEffectOnce() == 115, "inoutSideEffectOnce()")
    check(Core.stripVmECalls(42) == 42, "stripVmECalls(42)")
    check(Core.viewSignatures(roInts, roBytes, listOf("alpha")) == 7, "viewSignatures")

    // 6. panic throws RuntimeException
    var panicked = ""
    try {
        Core.triggerPanic("beep_boom")
    } catch (e: RuntimeException) {
        panicked = e.message ?: ""
    }
    check(panicked == "beep_boom", "triggerPanic message")

    println("jvm runtime assertions: ALL PASSED")
}
EOF

mapfile -t KT_FILES < <(find "$TMPDIR/emit" -name '*.kt' | sort)
kotlinc "${KT_FILES[@]}" -include-runtime -d "$TMPDIR/beep_core.jar"
echo "kotlinc: OK (${#KT_FILES[@]} files -> $TMPDIR/beep_core.jar)"
java -jar "$TMPDIR/beep_core.jar"

echo "=== [4/4] Real .beep -> TyperLowerSync -> brbr kotlin -> kotlinc -> JVM ==="
haxe \
  -cp "$REPO_ROOT/packages/bir/src" \
  -cp "$REPO_ROOT/packages/brbr/src" \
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
  --target kotlin \
  --out-dir "$TMPDIR/e2e/out"

cat > "$TMPDIR/e2e/out/E2eMain.kt" << 'EOF'
fun main() {
    val f = addF32(0.1f, 0.2f)
    if (f != (0.1f + 0.2f)) throw AssertionError("FAIL: addF32=$f")
    val n = addInt(19, 23)
    if (n != 42) throw AssertionError("FAIL: addInt=$n")
    println("e2e jvm assertions: 2/2 passed")
}
EOF

mapfile -t E2E_KT_FILES < <(find "$TMPDIR/e2e/out" -name '*.kt' | sort)
kotlinc "${E2E_KT_FILES[@]}" -include-runtime -d "$TMPDIR/e2e/e2e.jar"
echo "e2e kotlinc: OK (${#E2E_KT_FILES[@]} files -> $TMPDIR/e2e/e2e.jar)"
java -jar "$TMPDIR/e2e/e2e.jar"

echo "=== VERIFY BEEP KOTLIN GATE PASSED ==="

#!/usr/bin/env bash
# The macOS execution half of block A (task t-mwlhbhvg-n22u): out parameters
# (T* and T**), temporary C buffers, and the generated pointer spellings.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

OUT=${1:-out/swift-pointer-check/run}
rm -rf "$OUT"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

echo "--- bun: $(bun --version 2>&1 | head -1)"
echo "--- swiftc: $(swiftc --version 2>&1 | head -1)"
echo "--- generating the pointer fixtures (brbr)"
bun -e '
import { compileWithBrbr } from "./tests/support/brbr-compile";
const [repoRoot, outDir] = process.argv.slice(1);
const res = compileWithBrbr({
  sourceRoots: [`${repoRoot}/samples`, `${repoRoot}/tests/swift-pointer-check`],
  packages: ["ptr"],
  excludes: ["OutNegative"],
  target: "swift",
  outDir: `${outDir}/gen`,
  defines: [
    `swift-output=${outDir}/gen`,
    `swift-test-output=${outDir}/tests`,
    "runtime-import=@boring/runtime",
    "runtime-emit=.",
    "package-shell=none",
  ],
});
if (res.stdout) process.stdout.write(res.stdout);
if (res.stderr) process.stderr.write(res.stderr);
if (!res.ok) process.exit(res.exitCode || 1);
' "$ROOT" "$OUT"

sources=()
while IFS= read -r file; do
  sources+=("$file")
done < <(find "$OUT/gen" -name '*.swift' | sort)
sources+=("tests/swift-pointer-check/A1Main.swift")
echo "--- swiftc sources (${#sources[@]} files)"
mkdir -p "$OUT/bin"
if ! swiftc -swift-version 5 -o "$OUT/bin/pointer-check" "${sources[@]}" >"$OUT/compile.log" 2>&1; then
  echo "--- swiftc failed; compiler output follows" >&2
  cat "$OUT/compile.log" >&2
  exit 1
fi
cat "$OUT/compile.log"

if ! "$OUT/bin/pointer-check" >"$OUT/run.log" 2>&1; then
  echo "--- pointer test failed; runner output follows" >&2
  cat "$OUT/run.log" >&2
  exit 1
fi
cat "$OUT/run.log"

grep -Eq '^a1 ascent=[0-9]' "$OUT/run.log"
grep -q 'stable=true' "$OUT/run.log"
grep -Eq '^a1 tstar2 count=1 runGlyphs=[1-9]' "$OUT/run.log"
grep -Eq '^a2 glyphs=[1-9]' "$OUT/run.log"
grep -q 'ordered=true' "$OUT/run.log"
grep -q '^a3 ok=true same=9' "$OUT/run.log"
grep -q '^a4 mapped=true nonEmpty=5' "$OUT/run.log"
grep -Eq '^a5 changed=[1-9]' "$OUT/run.log"

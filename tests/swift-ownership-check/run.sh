#!/usr/bin/env bash
# The macOS execution half of blocks B and C: ARC-visible CF values, borrowed
# pointers, the class-reference cache, and CF container construction.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

OUT=${1:-out/swift-ownership-check/run}
rm -rf "$OUT"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

echo "--- bun: $(bun --version 2>&1 | head -1)"
echo "--- swiftc: $(swiftc --version 2>&1 | head -1)"

compile_and_run() {
  local gen=$1
  local tests=$2
  local main=$3
  local binary=$4
  local log=$5
  bun -e '
import { compileWithBrbr } from "./tests/support/brbr-compile";
const [repoRoot, genDir, testsDir] = process.argv.slice(1);
const res = compileWithBrbr({
  sourceRoots: [`${repoRoot}/samples`, `${repoRoot}/tests/swift-pointer-check`, `${repoRoot}/tests/swift-ownership-check`],
  packages: ["own", "ptr"],
  excludes: ["BadBridgeCode", "BadBridgeName", "ReleaseNegative", "TakeRetainedNegative", "OutNegative"],
  target: "swift",
  outDir: genDir,
  defines: [
    `swift-output=${genDir}`,
    `swift-test-output=${testsDir}`,
    "runtime-import=@boring/runtime",
    "runtime-emit=.",
    "package-shell=none",
  ],
});
if (res.stdout) process.stdout.write(res.stdout);
if (res.stderr) process.stderr.write(res.stderr);
if (!res.ok) process.exit(res.exitCode || 1);
' "$ROOT" "$gen" "$tests"
  local sources=()
  while IFS= read -r file; do
    sources+=("$file")
  done < <(find "$gen" -name '*.swift' | sort)
  sources+=("$main")
  mkdir -p "$OUT/bin"
  if ! swiftc -swift-version 5 -o "$OUT/bin/$binary" "${sources[@]}" >"$OUT/$binary-compile.log" 2>&1; then
    echo "--- swiftc failed for $binary; compiler output follows" >&2
    cat "$OUT/$binary-compile.log" >&2
    exit 1
  fi
  cat "$OUT/$binary-compile.log"
  if ! "$OUT/bin/$binary" >"$log" 2>&1; then
    echo "--- $binary failed; runner output follows" >&2
    cat "$log" >&2
    exit 1
  fi
  cat "$log"
}

compile_and_run "$OUT/gen" "$OUT/tests" \
  tests/swift-ownership-check/OwnershipMain.swift ownership-check "$OUT/run.log"
grep -q '^b1 mapped=true data=4 number=42 numberOk=true array=1 arrayText=true dictText=true font=yes line=yes' "$OUT/run.log"
grep -Eq '^b2 runGlyphs=[1-9] changed=[1-9]' "$OUT/run.log"
grep -q '^b3 cached=true after=null' "$OUT/run.log"

compile_and_run "$OUT/c-gen" "$OUT/c-tests" \
  tests/swift-ownership-check/CContainerMain.swift container-check "$OUT/c-run.log"
grep -q '^c1 family=true' "$OUT/c-run.log"
grep -q '^c2 font=true' "$OUT/c-run.log"
grep -q '^c3 font=true' "$OUT/c-run.log"
grep -q '^c4 count=2 order=true' "$OUT/c-run.log"

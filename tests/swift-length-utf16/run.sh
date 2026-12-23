#!/usr/bin/env bash
# Reproduction driver for the coalescing String.length unit fixture.
# Run from the repository root under `nix develop --offline`:
#   tests/swift-length-utf16/run.sh /tmp/len-utf16
set -euo pipefail
REPO_ROOT="$(git rev-parse --show-toplevel)"
OUT="${1:-/tmp/len-utf16}"
SWIFTC="${SWIFT_SHIM_BIN:+${SWIFT_SHIM_BIN}/}swiftc"

echo "== Haxe oracle =="
haxe tests/swift-length-utf16/oracle.hxml

echo "== Swift codegen (brbr) =="
rm -rf "$OUT" && mkdir -p "$OUT"
bun -e '
import { compileWithBrbr } from "./tests/support/brbr-compile";
const [repoRoot, outDir] = process.argv.slice(1);
const res = compileWithBrbr({
  sourceRoots: [`${repoRoot}/samples`, `${repoRoot}/tests/swift-length-utf16`],
  packages: ["lenfix"],
  target: "swift",
  outDir: `${outDir}/gen`,
  defines: [
    `swift-output=${outDir}/gen`,
    "swift-test-runner=native",
    "runtime-import=@boring/runtime",
    "runtime-emit=.",
  ],
});
if (res.stdout) process.stdout.write(res.stdout);
if (res.stderr) process.stderr.write(res.stderr);
if (!res.ok) process.exit(res.exitCode || 1);
' "$REPO_ROOT" "$OUT"

echo "== Swift run =="
mkdir -p "$OUT/bin"
"$SWIFTC" "$OUT/gen/lenfix/CharCount.swift" tests/swift-length-utf16/LengthRuntimeTests.swift -o "$OUT/bin/lenfix"
"$OUT/bin/lenfix"
# Expected: coalesced=4 (UTF-16 code units of "a😀b"), present=9.

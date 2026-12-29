#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

echo "=== [1/16] Static forbidden-construct scan (packages/bir/src, packages/brbr/src) ==="
python3 - << 'EOF'
import os
import re
import sys

scan_roots = ["packages/bir/src", "packages/brbr/src"]

# Tokens forbidden strictly everywhere (comments and code alike)
global_forbidden = [
    ("TODO", re.compile(r"\bTODO\b")),
    ("FIXME", re.compile(r"\bFIXME\b")),
    ("unimplemented", re.compile(r"\bunimplemented\b", re.IGNORECASE)),
    ("stub", re.compile(r"\bstub\b", re.IGNORECASE)),
]

# Language/API tokens forbidden in executable code (string literals and comments stripped
# so pattern tables like AssignTargetPlan.lvalueConversionSuffixes are not false positives)
code_forbidden = [
    ("haxe.macro", re.compile(r"\bhaxe\.macro\b")),
    ("reflaxe", re.compile(r"\breflaxe\b")),
    ("Dynamic", re.compile(r"\bDynamic\b")),
    ("Reflect.", re.compile(r"\bReflect\.")),
    ("Type.", re.compile(r"\bType\.")),
    ("haxe.ds.Map", re.compile(r"\bhaxe\.ds\.Map\b")),
    (".unwrap(", re.compile(r"\.unwrap\(")),
    (".expect(", re.compile(r"\.expect\(")),
]

def strip_comments_and_strings(src: str) -> str:
    out = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if c == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                i += 1
            continue
        if c == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                if src[i] == "\n":
                    out.append("\n")
                i += 1
            i += 2
            continue
        if c in ('"', "'"):
            quote = c
            out.append(" ")
            i += 1
            while i < n:
                ch = src[i]
                if ch == "\\":
                    i += 2
                    continue
                if ch == quote:
                    i += 1
                    break
                if ch == "\n":
                    out.append("\n")
                i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)

hits = []
file_count = 0
for root in scan_roots:
    for dirpath, _, filenames in os.walk(root):
        for name in sorted(filenames):
            if not name.endswith(".hx"):
                continue
            file_count += 1
            path = os.path.join(dirpath, name)
            with open(path, "r", encoding="utf-8") as f:
                raw = f.read()
            cleaned = strip_comments_and_strings(raw)
            for label, pat in global_forbidden:
                for m in pat.finditer(raw):
                    line = raw.count("\n", 0, m.start()) + 1
                    hits.append(f"{path}:{line}: forbidden [{label}]")
            for label, pat in code_forbidden:
                for m in pat.finditer(cleaned):
                    line = cleaned.count("\n", 0, m.start()) + 1
                    hits.append(f"{path}:{line}: forbidden [{label}]")

if hits:
    for h in hits:
        print("ERROR:", h, file=sys.stderr)
    print(f"Scan FAILED: {len(hits)} forbidden construct hit(s) across {file_count} files.", file=sys.stderr)
    sys.exit(1)

print(f"Scan OK: 0 forbidden construct hits across {file_count} .hx files.")
EOF

echo "=== [2/16] BirTests (--interp and -js + node) ==="
mkdir -p "$REPO_ROOT/out/bir/haxe/gen"
(cd "$REPO_ROOT/packages/bir" && haxe -cp src -main bir.BirTests -D analyzer-optimize --interp)
(cd "$REPO_ROOT/packages/bir" && haxe -cp src -main bir.BirTests -js ../../out/bir/haxe/gen/bir-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/bir/haxe/gen/bir-tests.js"

echo "=== [3/16] BrbrTests (--interp and -js + node) ==="
mkdir -p "$REPO_ROOT/out/brbr/haxe/gen"
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.BrbrTests -D analyzer-optimize --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.BrbrTests -js ../../out/brbr/haxe/gen/brbr-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/brbr-tests.js"

echo "=== [4/16] BrbrPassesTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.BrbrPassesTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.BrbrPassesTests -js ../../out/brbr/haxe/gen/brbr-passes-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/brbr-passes-tests.js"

echo "=== [5/16] BrbrTsTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.BrbrTsTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.BrbrTsTests -js ../../out/brbr/haxe/gen/brbr-ts-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/brbr-ts-tests.js"

echo "=== [6/16] DartBackendTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.dart.DartBackendTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.dart.DartBackendTests -js ../../out/brbr/haxe/gen/dart-backend-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/dart-backend-tests.js"

echo "=== [7/16] KotlinBackendTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.kotlin.KotlinBackendTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.kotlin.KotlinBackendTests -js ../../out/brbr/haxe/gen/kotlin-backend-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/kotlin-backend-tests.js"

echo "=== [8/16] SwiftBackendTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.swift.SwiftBackendTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.swift.SwiftBackendTests -js ../../out/brbr/haxe/gen/swift-backend-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/swift-backend-tests.js"

echo "=== [9/16] RustBackendTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.rust.RustBackendTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.rust.RustBackendTests -js ../../out/brbr/haxe/gen/rust-backend-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/rust-backend-tests.js"

echo "=== [10/16] BrbrTastTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.BrbrTastTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.BrbrTastTests -js ../../out/brbr/haxe/gen/brbr-tast-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/brbr-tast-tests.js"

echo "=== [11/16] RustPrinterTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.rust.ast.RustPrinterTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.rust.ast.RustPrinterTests -js ../../out/brbr/haxe/gen/rust-printer-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/rust-printer-tests.js"

echo "=== [12/16] TsPrinterTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.ts.ast.TsPrinterTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.ts.ast.TsPrinterTests -js ../../out/brbr/haxe/gen/ts-printer-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/ts-printer-tests.js"

echo "=== [13/16] DartPrinterTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.dart.ast.DartPrinterTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.dart.ast.DartPrinterTests -js ../../out/brbr/haxe/gen/dart-printer-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/dart-printer-tests.js"

echo "=== [14/16] KotlinPrinterTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.kotlin.ast.KotlinPrinterTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.kotlin.ast.KotlinPrinterTests -js ../../out/brbr/haxe/gen/kotlin-printer-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/kotlin-printer-tests.js"

echo "=== [15/16] SwiftPrinterTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.swift.ast.SwiftPrinterTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.targets.swift.ast.SwiftPrinterTests -js ../../out/brbr/haxe/gen/swift-printer-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/swift-printer-tests.js"

echo "=== [16/16] brbr.tests.KotlinBackendTests (--interp and -js + node) ==="
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.tests.KotlinBackendTests --interp)
(cd "$REPO_ROOT/packages/brbr" && haxe -cp src -cp ../bir/src -main brbr.tests.KotlinBackendTests -js ../../out/brbr/haxe/gen/brbr-tests-kotlin-backend-tests.js -D analyzer-optimize)
node "$REPO_ROOT/out/brbr/haxe/gen/brbr-tests-kotlin-backend-tests.js"

echo "=== ALL BRBR VERIFICATION GATES PASSED ==="

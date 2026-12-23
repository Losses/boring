#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

CHECK_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --check-only)
      CHECK_ONLY=1
      ;;
    --help|-h)
      echo "usage: $0 [--check-only]"
      echo "env: WORK_DIR, CARGO_TARGET_DIR, TMPDIR, KEEP_WORK_DIR=1"
      exit 0
      ;;
    *)
      echo "error: unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

need_nix=0
for tool in bun haxe node cargo rustc; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    need_nix=1
    break
  fi
done
if [ "$need_nix" -eq 1 ] && [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  exec nix develop --offline --command bash "$0" "$@"
fi

CREATED_WORK_DIR=0
if [ -z "${WORK_DIR:-}" ]; then
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/w4h-bootstrap-rust-XXXXXX")"
  CREATED_WORK_DIR=1
else
  mkdir -p "$WORK_DIR"
fi

CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$WORK_DIR/target}"
export CARGO_TARGET_DIR

CRATE_NAME="brbr_selfhost"
STAGE1_DIR="$WORK_DIR/stage1"
STAGE2_DIR="$WORK_DIR/stage2"

cleanup() {
  if [ "${KEEP_WORK_DIR:-0}" = "1" ]; then
    echo "KEEP_WORK_DIR=1: preserving $WORK_DIR"
  elif [ "$CREATED_WORK_DIR" -eq 1 ]; then
    rm -rf "$WORK_DIR"
  fi
}
trap cleanup EXIT

TOTAL_STEPS=4
if [ "$CHECK_ONLY" -eq 1 ]; then
  TOTAL_STEPS=3
fi

echo "=== [1/$TOTAL_STEPS] Lowering packages/bir/src + packages/brbr/src via typer ==="
bun out/typer/run_cli.ts \
  --cp packages/bir/src \
  --cp packages/brbr/src \
  -D boring_selfhost \
  --emit-bir-jsonl "$WORK_DIR/compiler.bir.jsonl" \
  --stats

echo "=== [2/$TOTAL_STEPS] Building Stage-0 BrbrCli & emitting Stage-1 Rust ==="
haxe -cp packages/bir/src -cp packages/brbr/src -main brbr.BrbrCli -js "$WORK_DIR/stage0.js"
rm -rf "$STAGE1_DIR"
node "$WORK_DIR/stage0.js" \
  --bir "$WORK_DIR/compiler.bir.jsonl" \
  --target rust \
  --out-dir "$STAGE1_DIR" \
  -D "rust-package-name=$CRATE_NAME"

STAGE1_COUNT="$(find "$STAGE1_DIR/src" -name '*.rs' | wc -l | tr -d ' ')"
echo "Stage-1 emitted .rs files: $STAGE1_COUNT"

echo "=== Auditing Stage-1 Rust sources for banned panic helpers (executable code) ==="
node - "$STAGE1_DIR/src" << 'EOF'
const fs = require("fs");
const path = require("path");

const root = process.argv[2];
const banned = /\.(unwrap|expect)\(/g;

function walk(dir, out) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) walk(full, out);
    else if (entry.name.endsWith(".rs")) out.push(full);
  }
}

function stripStringsAndComments(src) {
  let out = "";
  let i = 0;
  const n = src.length;
  while (i < n) {
    const ch = src[i];
    const next = src[i + 1];
    if (ch === "/" && next === "/") {
      while (i < n && src[i] !== "\n") i++;
      continue;
    }
    if (ch === "/" && next === "*") {
      i += 2;
      while (i < n && !(src[i] === "*" && src[i + 1] === "/")) {
        if (src[i] === "\n") out += "\n";
        i++;
      }
      i += 2;
      continue;
    }
    if (ch === '"') {
      i++;
      while (i < n) {
        if (src[i] === "\\") { i += 2; continue; }
        if (src[i] === "\n") out += "\n";
        if (src[i] === '"') { i++; break; }
        i++;
      }
      out += '""';
      continue;
    }
    out += ch;
    i++;
  }
  return out;
}

const files = [];
walk(root, files);
files.sort();
let execHits = 0;
let rawHits = 0;
for (const file of files) {
  const src = fs.readFileSync(file, "utf8");
  const rawMatches = src.match(banned);
  if (rawMatches) rawHits += rawMatches.length;
  const stripped = stripStringsAndComments(src);
  const lines = stripped.split("\n");
  for (let idx = 0; idx < lines.length; idx++) {
    if (banned.test(lines[idx])) {
      banned.lastIndex = 0;
      console.error(`${path.relative(root, file)}:${idx + 1}: ${lines[idx].trim()}`);
      execHits++;
    }
    banned.lastIndex = 0;
  }
}
if (execHits > 0) {
  console.error(`error: ${execHits} executable banned panic helper call(s) found`);
  process.exit(1);
}
console.log(`Panic-helper audit: OK (0 executable matches, ${rawHits} string-literal/comment mentions across ${files.length} .rs files)`);
EOF

echo "=== [3/$TOTAL_STEPS] Running cargo check --lib on Stage-1 ==="
cargo check --lib --manifest-path "$STAGE1_DIR/Cargo.toml"
echo "cargo check --lib: OK (0 errors across $STAGE1_COUNT .rs files)"

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "=== RUST BOOTSTRAP CHECK-ONLY OK ($STAGE1_COUNT .rs files) ==="
  exit 0
fi

echo "=== [4/$TOTAL_STEPS] Building Stage-1 binary, emitting Stage-2 Rust & verifying idempotency ==="
mkdir -p "$STAGE1_DIR/src/bin"
cat > "$STAGE1_DIR/src/bin/stage1_rust.rs" << 'EOF'
use brbr_selfhost::brbr::brbr_cli::BrbrCli;
use brbr_selfhost::runtime::u_string::UString;

fn main() {
    let args: Vec<UString> = std::env::args()
        .skip(1)
        .map(|s| UString::from(s.as_str()))
        .collect();
    let code = BrbrCli::run(&args);
    if code != 0 {
        eprintln!("stage1_rust exited with code {}", code);
        std::process::exit(code);
    }
}
EOF

cargo build --release --bin stage1_rust --manifest-path "$STAGE1_DIR/Cargo.toml"

rm -rf "$STAGE2_DIR"
"$CARGO_TARGET_DIR/release/stage1_rust" \
  --bir "$WORK_DIR/compiler.bir.jsonl" \
  --target rust \
  --out-dir "$STAGE2_DIR" \
  -D "rust-package-name=$CRATE_NAME"

diff -ru --exclude=bin "$STAGE1_DIR/src" "$STAGE2_DIR/src"
diff -u "$STAGE1_DIR/Cargo.toml" "$STAGE2_DIR/Cargo.toml"
echo "=== BOOTSTRAP RUST IDEMPOTENCY OK (Stage-1 == Stage-2, 0 bytes diff, $STAGE1_COUNT .rs files) ==="

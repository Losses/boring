#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

HAXE_BIN="${HAXE_BIN:-haxe}"
BUN_BIN="${BUN_BIN:-bun}"
RUST_BIN_DIR="${RUST_BIN_DIR:-}"
if [ -n "$RUST_BIN_DIR" ] && [ -d "$RUST_BIN_DIR" ]; then
  export PATH="$RUST_BIN_DIR:$PATH"
fi
if [ -z "${HOME:-}" ]; then
  echo "ERROR: HOME environment variable is not set" >&2
  exit 1
fi
export HOME

TMPDIR="$(mktemp -d /tmp/verify-beep-rust-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

echo "=== [1/4] RustBeepLowerTests (compile + emit Rust crate) ==="
mkdir -p "$TMPDIR/emit"
"$HAXE_BIN" \
  -cp "$REPO_ROOT/packages/bir/src" \
  -cp "$REPO_ROOT/packages/brbr/src" \
  -main brbr.targets.rust.RustBeepLowerTests \
  -js "$TMPDIR/rust_beep_lower_tests.js" \
  -D analyzer-optimize
TEST_OUT="$(node "$TMPDIR/rust_beep_lower_tests.js" --emit-dir "$TMPDIR/emit")"
echo "$TEST_OUT"
echo "$TEST_OUT" | grep -q "[1-9][0-9]* passed, 0 failed"

echo "=== [2/4] Static scan on emitted Rust crate ==="
mapfile -t RS_FILES < <(find "$TMPDIR/emit/src" -name '*.rs' | sort)
if [ "${#RS_FILES[@]}" -eq 0 ]; then
  echo "error: no .rs files emitted" >&2
  exit 1
fi
FORBIDDEN_PATTERN='drop_local|move_local|mul_add|unsafe|\.unwrap\(|\.expect\('
HITS="$(grep -nE "$FORBIDDEN_PATTERN" "${RS_FILES[@]}" || true)"
if [ -n "$HITS" ]; then
  echo "error: forbidden pattern found in generated Rust:" >&2
  echo "$HITS" >&2
  exit 1
fi
# beep_builtins.rs is the static runtime library; it intentionally uses OnceLock
# for Clock::monotonic baseline and EnumRecord::decoder_registry (no unsafe).
# Generated business modules and lib.rs (Utf16Cursor, etc.) must have zero OnceLock.
mapfile -t NON_BUILTINS_RS < <(printf '%s\n' "${RS_FILES[@]}" | grep -v '/beep_builtins\.rs$' || true)
if [ "${#NON_BUILTINS_RS[@]}" -gt 0 ]; then
  ONCELOCK_HITS="$(grep -nE 'OnceLock' "${NON_BUILTINS_RS[@]}" || true)"
  if [ -n "$ONCELOCK_HITS" ]; then
    echo "error: OnceLock found in generated Rust module:" >&2
    echo "$ONCELOCK_HITS" >&2
    exit 1
  fi
fi
echo "static scan: OK (0 drop_local/move_local/mul_add/unsafe/.unwrap()/.expect() across ${#RS_FILES[@]} files; 0 OnceLock outside beep_builtins.rs across ${#NON_BUILTINS_RS[@]} files)"

echo "=== [3/4] cargo check --offline + generated Rust binary execution ==="
cat >> "$TMPDIR/emit/Cargo.toml" << 'EOF'

[[bin]]
name = "beep_rust_runner"
path = "src/main.rs"
EOF

cat > "$TMPDIR/emit/src/main.rs" << 'EOF'
use beep_rust_gate::beep::core::{Core, ExprTree, MutHostCounter, Node, NodeA, NodeB, OrderedRec, RoHostConfig, SubMut, EARLY_BYTES, LABELS, LATE_INTS, SPECIAL_FLOATS};
use beep_rust_gate::beep::null_path_beep::NullPathBeep;
use beep_rust_gate::boring_rt::{BorrowLock, CowValue, Utf16Cursor};
use beep_rust_gate::other::hx_math::HxMath;
use std::sync::Arc;

fn assert_send_sync<T: Send + Sync>() {}

fn main() {
    // 1. Send + Sync bound check for pure read-only value/data types, read-only @host class, and Sendable Arc<T>
    assert_send_sync::<OrderedRec>();
    assert_send_sync::<RoHostConfig>();
    assert_send_sync::<Arc<i32>>();
    assert_send_sync::<CowValue<Vec<i32>>>();

    // 2. OrderedRec declOrder + keyword r#gen
    let rec = OrderedRec { r#gen: 1, second: 2, third: 3 };
    assert_eq!(rec.r#gen, 1);
    assert_eq!(rec.second, 2);
    assert_eq!(rec.third, 3);
    assert_eq!(Core::r#gen(99), 99);

    // 3. Recursive generic struct Option<Box<Node<T>>>
    let tail = Node { value: 20, next: None };
    let head = Node { value: 10, next: Some(Box::new(tail)) };
    assert_eq!(head.value, 10);
    if let Some(nxt) = head.next {
        assert_eq!(nxt.value, 20);
    } else {
        panic!("expected Some(Box<Node>)");
    }

    // 3b. Mutually recursive structs NodeA <-> NodeB (dual partner fields p1, p2)
    let nb1 = NodeB { tag: 2, back: None };
    let nb2 = NodeB { tag: 3, back: None };
    let na = NodeA { id: 1, p1: Some(Box::new(nb1)), p2: Some(Box::new(nb2)) };
    assert_eq!(na.id, 1);
    match (na.p1, na.p2) {
        (Some(p1), Some(p2)) => {
            assert_eq!(p1.tag, 2);
            assert_eq!(p2.tag, 3);
        }
        _ => panic!("expected Some(Box<NodeB>) for both p1 and p2"),
    }

    // 3c. Recursive enum ExprTree via generated Core::mk_expr_add
    let tree = Core::mk_expr_add(ExprTree::Lit { val: 13 }, ExprTree::Lit { val: 29 });
    match tree {
        ExprTree::Add { left, right } => {
            let lv = match *left { ExprTree::Lit { val } => val, _ => panic!("expected Lit") };
            let rv = match *right { ExprTree::Lit { val } => val, _ => panic!("expected Lit") };
            assert_eq!(lv + rv, 42);
        }
        _ => panic!("expected Add"),
    }

    // 3d. Generated mutable @host class MutHostCounter BorrowLock runtime guards
    let mut counter = MutHostCounter { count: 10, borrow_lock: BorrowLock::new() };
    assert_eq!(counter.try_get_count(), Ok(10));
    assert_eq!(counter.try_set_count(25), Ok(()));
    assert_eq!(counter.try_get_count(), Ok(25));
    {
        let _r = counter.try_read_lock();
        assert!(matches!(_r, Ok(_)));
        let _r2 = counter.try_read_lock();
        assert!(matches!(_r2, Ok(_)));
        assert_eq!(counter.borrow_lock.read_depth(), 2);
        assert!(matches!(counter.borrow_lock.try_write(), Err("borrow_conflict_active")));
    }
    assert_eq!(counter.borrow_lock.read_depth(), 0);
    {
        let _w = counter.try_write_lock();
        assert!(matches!(_w, Ok(_)));
        assert!(matches!(counter.borrow_lock.try_read(), Err("borrow_conflict_write_active")));
    }

    // 3e. Generated Sendable CoW write (std::sync::Arc::make_mut)
    let orig_arc = Arc::new(OrderedRec { r#gen: 1, second: 10, third: 3 });
    let cloned_arc = orig_arc.clone();
    assert_eq!(Arc::strong_count(&orig_arc), 2);
    let updated_arc = Core::cow_update_rec(cloned_arc, 99);
    assert_eq!(orig_arc.second, 10);
    assert_eq!(updated_arc.second, 99);
    assert_eq!(Arc::strong_count(&orig_arc), 1);
    assert_eq!(Arc::strong_count(&updated_arc), 1);

    // 4. Float32 role mode in .beep & filePath==null Beep module vs f64 accumulator & non-.beep module
    let f32_sum: f32 = Core::f32_add(0.1_f32, 0.2_f32);
    assert_eq!(f32_sum, 0.1_f32 + 0.2_f32);
    let nb_sum: f32 = NullPathBeep::add_val(0.25_f32, 0.5_f32);
    assert_eq!(nb_sum, 0.75_f32);
    let f64_sum: f64 = Core::f64_add(0.1_f64, 0.2_f64);
    assert_eq!(f64_sum, 0.1_f64 + 0.2_f64);
    let hx_sum: f64 = HxMath::add_float(0.1_f64, 0.2_f64);
    assert_eq!(hx_sum, 0.1_f64 + 0.2_f64);

    // 5. Result<T, E>
    assert_eq!(Core::safe_div(10, 2), Ok(5));
    assert_eq!(Core::safe_div(10, 0), Err("div_by_zero".to_string()));

    // 6. Bytes &[u8] -> Vec<u8>
    let input = [1u8, 2u8, 3u8, 4u8];
    let echoed = Core::echo_bytes(&input);
    assert_eq!(echoed.as_slice(), &input);

    // 7. VM-only drop_local/move_local stripped
    assert_eq!(Core::strip_vm_ops(42), 42);

    // 8. Sendable -> Arc<T>
    let s = Core::take_sendable(Arc::new(77));
    assert_eq!(*s, 77);

    // 9. inout &mut T: direct, inherited, and ELocal/TFn closure call sites
    let mut acc = 10;
    Core::use_inout(&mut acc, 5);
    assert_eq!(acc, 15);
    let sub = SubMut {};
    assert_eq!(Core::call_inherited_inout(&sub, 10), 17);
    assert_eq!(Core::call_local_inout(&mut |a: &mut i32, d: i32| { *a += d * 2; }, 10), 20);

    // 10. DATA tables immutable slices
    assert_eq!(EARLY_BYTES, &[1u8, 2u8, 255u8, 0u8]);
    assert!(SPECIAL_FLOATS[0].is_nan());
    assert_eq!(SPECIAL_FLOATS[1], f64::INFINITY);
    assert_eq!(SPECIAL_FLOATS[2], f64::NEG_INFINITY);
    assert_eq!(SPECIAL_FLOATS[3], 1.5);
    assert_eq!(LATE_INTS, &[10, 20, 30]);
    assert_eq!(LABELS, &["alpha", "beta"]);

    // 11. Utf16Cursor surrogate pairs (zero OnceLock)
    let astral = "a\u{1D11E}b";
    assert_eq!(Utf16Cursor::utf16_len(astral), 4);
    assert_eq!(Utf16Cursor::code_unit_at(astral, 0), Some(0x0061));
    assert_eq!(Utf16Cursor::code_unit_at(astral, 1), Some(0xD834));
    assert_eq!(Utf16Cursor::code_unit_at(astral, 2), Some(0xDD1E));
    assert_eq!(Utf16Cursor::code_unit_at(astral, 3), Some(0x0062));
    assert_eq!(Utf16Cursor::code_unit_at(astral, 4), None);

    // 12. CowValue Arc::make_mut copy-on-write
    let cow_a = CowValue::new(vec![1, 2, 3]);
    let mut cow_b = cow_a.clone();
    assert_eq!(cow_a.strong_count(), 2);
    cow_b.make_mut().push(4);
    assert_eq!(cow_a.strong_count(), 1);
    assert_eq!(cow_a.get(), &vec![1, 2, 3]);
    assert_eq!(cow_b.get(), &vec![1, 2, 3, 4]);

    // 13. BorrowLock read_depth + writing conflict detection
    let lock = BorrowLock::new();
    {
        let _r1 = lock.try_read();
        assert!(matches!(_r1, Ok(_)));
        let _r2 = lock.try_read();
        assert!(matches!(_r2, Ok(_)));
        assert_eq!(lock.read_depth(), 2);
        assert!(matches!(lock.try_write(), Err("borrow_conflict_active")));
    }
    assert_eq!(lock.read_depth(), 0);
    {
        let _w = lock.try_write();
        assert!(matches!(_w, Ok(_)));
        assert!(lock.is_writing());
        assert!(matches!(lock.try_read(), Err("borrow_conflict_write_active")));
    }
    assert!(!lock.is_writing());

    println!("rust runtime assertions: ALL PASSED");
}
EOF

(cd "$TMPDIR/emit" && cargo check --offline && cargo run --offline)

echo "=== [4/4] Real .beep -> TyperLowerSync -> brbr rust -> cargo run --offline (2 programs) ==="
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

node "$TMPDIR/brbr.js" --bir "$TMPDIR/e2e/math.bir.jsonl" --target rust --out-dir "$TMPDIR/e2e/out1" -D crate-name=beep_math_e2e
node "$TMPDIR/brbr.js" --bir "$TMPDIR/e2e/logic.bir.jsonl" --target rust --out-dir "$TMPDIR/e2e/out2" -D crate-name=beep_logic_e2e

cat >> "$TMPDIR/e2e/out1/Cargo.toml" << 'EOF'

[[bin]]
name = "beep_math_e2e_bin"
path = "src/main.rs"
EOF
cat > "$TMPDIR/e2e/out1/src/main.rs" << 'EOF'
use beep_math_e2e::beep_math_e2_e::{add_f32, add_int};

fn main() {
    assert_eq!(add_f32(0.1_f32, 0.2_f32), 0.1_f32 + 0.2_f32);
    assert_eq!(add_int(19, 23), 42);
    println!("BeepMathE2E rust binary: PASSED");
}
EOF
(cd "$TMPDIR/e2e/out1" && cargo run --offline)

cat >> "$TMPDIR/e2e/out2/Cargo.toml" << 'EOF'

[[bin]]
name = "beep_logic_e2e_bin"
path = "src/main.rs"
EOF
cat > "$TMPDIR/e2e/out2/src/main.rs" << 'EOF'
use beep_logic_e2e::beep_logic_e2_e::{max_int, mul_add_int};

fn main() {
    assert_eq!(max_int(10, 42), 42);
    assert_eq!(max_int(99, 5), 99);
    assert_eq!(mul_add_int(6, 7, 3), 45);
    println!("BeepLogicE2E rust binary: PASSED");
}
EOF
(cd "$TMPDIR/e2e/out2" && cargo run --offline)

echo "=== VERIFY BEEP RUST OK ==="

import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Chunk 20 regression tests:
 * 1. SharedSlice<T> is backed by Option<Arc<Vec<T>>> (8 bytes, zero-copy from_vec via Arc::new).
 * 2. Non-escaping read-only Array<T> params lower to &[T], so ReadOnlyArray<T>
 *    callers pass a slice borrow with zero .to_vec() copy.
 * 3. Escaping ReadOnlyArray<T> params (stored in a struct or returned) lower to
 *    SharedSlice<T>, keeping O(1) Arc::clone with no slice-to-Vec copy.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk20-shared-slice-borrow", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass class Holder20 {
  public final values:std.ReadOnlyArray<Int>;
  public final tag:Int;

  public function new(values:std.ReadOnlyArray<Int>, tag:Int) {
    this.values = values;
    this.tag = tag;
  }
}

class Chunk20Probe {
  public static function sumReadOnlyArr(values:Array<Int>):Int {
    var total = 0;
    for (v in values) {
      total += v;
    }
    return total;
  }

  public static function sumViaForward(values:Array<Int>):Int {
    return sumReadOnlyArr(values);
  }

  public static function forwardRoToArr(values:std.ReadOnlyArray<Int>):Int {
    var total = 0;
    for (v in values) {
      total += v;
    }
    return total;
  }

  public static function wrapEscaping(values:std.ReadOnlyArray<Int>, tag:Int):Holder20 {
    return new Holder20(values, tag);
  }

  public static function returnEscaping(values:std.ReadOnlyArray<Int>):std.ReadOnlyArray<Int> {
    return values;
  }

  public static function sumFromHolder(holder:Holder20):Int {
    return forwardRoToArr(holder.values);
  }

  public static function sumOptArr(values:Null<Array<Int>>):Int {
    if (values == null) {
      return 0;
    }
    var total = 0;
    for (i in 0...values.length) {
      total += values[i];
    }
    return total;
  }

  public static function forwardArrToOpt(values:Array<Int>):Int {
    return sumOptArr(values);
  }

  public static function concatReadOnlyStrings(a:Array<String>, b:Array<String>):Array<String> {
    return a.concat(b);
  }
}
`;

const testRs = `use chunk20_probe::probe::chunk20_probe::{Chunk20Probe, Holder20};

#[test]
fn chunk20_shared_slice_and_borrow() {
    let vec_data = vec![5i32, 10, 15];
    assert_eq!(Chunk20Probe::sum_read_only_arr(&vec_data), 30);
    assert_eq!(Chunk20Probe::sum_via_forward(&vec_data), 30);
    assert_eq!(Chunk20Probe::forward_arr_to_opt(&vec_data), 30);

    let opt_vec: Option<Vec<i32>> = Some(vec_data.clone());
    assert_eq!(Chunk20Probe::sum_opt_arr(opt_vec.as_ref()), 30);
    assert_eq!(Chunk20Probe::sum_opt_arr(None), 0);

    assert_eq!(Chunk20Probe::forward_ro_to_arr(&vec_data), 30);

    let holder: Holder20 = Chunk20Probe::wrap_escaping(&vec_data, 42);
    assert_eq!(&*holder.values, vec_data.as_slice());
    assert_eq!(holder.tag, 42);
    assert_eq!(Chunk20Probe::sum_from_holder(&holder), 30);

    let ret = Chunk20Probe::return_escaping(&vec_data);
    assert_eq!(&*ret, vec_data.as_slice());

    let a = vec!["alpha".to_string(), "beta".to_string()];
    let b = vec!["gamma".to_string()];
    let merged = Chunk20Probe::concat_read_only_strings(a, b);
    assert_eq!(merged, vec!["alpha".to_string(), "beta".to_string(), "gamma".to_string()]);
}
`;

function compileProbe(dir: string, mainClass: string, haxeSource: string, pkgName: string): string {
  const srcDir = path.join(dir, "src", "probe");
  const outDir = path.join(dir, "gen");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, mainClass + ".hx"), haxeSource);

  const gen = compileWithBrbr({
    sourceRoots: [path.join(dir, "src"), path.join(root, "samples")],
    packages: ["probe"],
    target: "rust",
    outDir,
    defines: [
      "runtime-import=crate::runtime",
      "runtime-emit=runtime",
      "rust-package-name=" + pkgName,
      "package-license=MIT",
    ],
  });
  expect(gen.exitCode, gen.stderr).toBe(0);
  return outDir;
}

test("chunk20: zero-copy SharedSlice<T> and unified &[T] borrow", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk20Probe", probeHaxe, "chunk20-probe");

  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk20_probe.rs"), "utf8");
  expect(rs).toContain("pub values: std::sync::Arc<[i32]>,");
  expect(rs).toContain("pub fn sum_read_only_arr(values: &Vec<i32>)");
  expect(rs).toContain("pub fn sum_via_forward(values: &Vec<i32>)");
  expect(rs).toContain("pub fn forward_ro_to_arr(values: &[i32])");
  expect(rs).toContain("pub fn wrap_escaping(values: &[i32], tag: i32) -> Holder20");
  expect(rs).toContain("pub fn return_escaping(values: &[i32]) -> std::sync::Arc<[i32]>");
  expect(rs).toContain("pub fn sum_opt_arr(values: Option<&Vec<i32>>) -> i32");
  expect(rs).toContain("pub fn forward_arr_to_opt(values: &Vec<i32>) -> i32");
  expect(rs).toContain("pub fn concat_read_only_strings(a: Vec<String>, b: Vec<String>) -> Vec<String>");
  expect(rs).not.toContain("values.to_vec()");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk20.rs"), testRs);
  fs.appendFileSync(path.join(outDir, "Cargo.toml"), '\n[[test]]\nname = "chunk20"\npath = "tests/chunk20.rs"\n');

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk20"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
}, 60_000);

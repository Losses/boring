import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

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
use chunk20_probe::runtime::shared_slice::SharedSlice;
use chunk20_probe::runtime::u_string::UString;

#[test]
fn chunk20_shared_slice_and_borrow() {
    assert_eq!(std::mem::size_of::<SharedSlice<i32>>(), 8);

    let vec_data = vec![5u32, 10, 15];
    assert_eq!(Chunk20Probe::chunk20_probe_sum_read_only_arr(&vec_data), 30);
    assert_eq!(Chunk20Probe::chunk20_probe_sum_via_forward(&vec_data), 30);
    assert_eq!(Chunk20Probe::chunk20_probe_forward_arr_to_opt(&vec_data), 30);

    let opt_vec: Option<Vec<u32>> = Some(vec_data.clone());
    assert_eq!(Chunk20Probe::chunk20_probe_sum_opt_arr(opt_vec.as_deref()), 30);
    assert_eq!(Chunk20Probe::chunk20_probe_sum_opt_arr(None), 0);

    let shared = SharedSlice::from_vec(vec_data);
    assert_eq!(Chunk20Probe::chunk20_probe_forward_ro_to_arr(shared.as_slice()), 30);
    let opt_shared: Option<SharedSlice<u32>> = Some(shared.clone());
    assert_eq!(Chunk20Probe::chunk20_probe_sum_opt_arr(opt_shared.as_deref()), 30);
    assert_eq!(Chunk20Probe::chunk20_probe_sum_opt_arr(None), 0);

    let holder: Holder20 = Chunk20Probe::chunk20_probe_wrap_escaping(shared.clone(), 42);
    assert!(holder.values.ptr_eq(&shared));
    assert_eq!(holder.tag, 42);
    assert_eq!(Chunk20Probe::chunk20_probe_sum_from_holder(&holder), 30);

    let ret = Chunk20Probe::chunk20_probe_return_escaping(shared.clone());
    assert!(ret.ptr_eq(&shared));

    let a = vec![UString::from("alpha"), UString::from("beta")];
    let b = vec![UString::from("gamma")];
    let merged = Chunk20Probe::chunk20_probe_concat_read_only_strings(&a, &b);
    assert_eq!(merged, vec![UString::from("alpha"), UString::from("beta"), UString::from("gamma")]);
}
`;

function compileProbe(dir: string, mainClass: string, haxeSource: string, pkgName: string): string {
  const srcDir = path.join(dir, "src", "probe");
  const outDir = path.join(dir, "gen");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, mainClass + ".hx"), haxeSource);

  const hxml = [
    "-cp", path.join(dir, "src"),
    "-cp", path.join(root, "samples"),
    "-lib", "reflaxe",
    "-lib", "boring",
    "-cp", path.join(root, "packages/compiler/reflaxe/rust/std-shadow"),
    "-cp", path.join(root, "packages/compiler/reflaxe/rust"),
    "--macro", "haxe.macro.Compiler.addGlobalMetadata('probe', '@:build(std.RecordMember.build())')",
    "--macro", `Intercept.run(["${path.join(dir, "src")}"])`,
    "--macro", "rustcompiler.Compiler.use()",
    "-D", "runtime-import=crate::runtime",
    "-D", "runtime-emit=runtime",
    "-D", "package-name=" + pkgName,
    "-D", "package-license=MIT",
    "-D", "rust-output=" + outDir,
    "probe." + mainClass,
  ];
  const gen = Bun.spawnSync(["haxe", ...hxml], { cwd: root, stdout: "pipe", stderr: "pipe" });
  expect(gen.exitCode, gen.stderr.toString()).toBe(0);
  return outDir;
}

test("chunk20: zero-copy SharedSlice<T> and unified &[T] borrow", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk20Probe", probeHaxe, "chunk20-probe");

  const sliceRs = fs.readFileSync(path.join(outDir, "runtime", "shared_slice.rs"), "utf8");
  expect(sliceRs).toContain("pub struct SharedSlice<T>(Option<Arc<Vec<T>>>);");
  expect(sliceRs).toContain("assert!(std::mem::size_of::<SharedSlice<i32>>() == 8);");
  expect(sliceRs).toContain("Self(Some(Arc::new(v)))");
  expect(sliceRs).not.toContain("Arc::from(");

  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk20_probe.rs"), "utf8");
  expect(rs).toContain("pub fn chunk20_probe_sum_read_only_arr(values: &[u32])");
  expect(rs).toContain("pub fn chunk20_probe_sum_via_forward(values: &[u32])");
  expect(rs).toContain("pub fn chunk20_probe_forward_ro_to_arr(values: &[u32])");
  expect(rs).toContain("pub fn chunk20_probe_wrap_escaping(values: SharedSlice<u32>, tag: u32) -> Holder20");
  expect(rs).toContain("pub fn chunk20_probe_return_escaping(values: SharedSlice<u32>) -> SharedSlice<u32>");
  expect(rs).toContain("pub fn chunk20_probe_sum_opt_arr(values: Option<&[u32]>) -> u32");
  expect(rs).toContain("pub fn chunk20_probe_forward_arr_to_opt(values: &[u32]) -> u32");
  expect(rs).toContain("pub fn chunk20_probe_concat_read_only_strings(a: &[UString], b: &Vec<UString>) -> Vec<UString>");
  expect(rs).toContain("a.to_vec()");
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

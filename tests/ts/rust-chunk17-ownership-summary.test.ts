import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 17 regression tests for RustOwnershipSummary:
 * 1. A torn-off static method taking a non-Copy struct keeps its owned
 *    parameter signature so first-class function values match cleanly.
 * 2. A non-torn-off read-only struct method still lowers to `&Struct` with
 *    zero `.clone()` at call sites.
 * 3. Mutated array params (`&mut Vec<T>`) and read-only `Null<Array<T>>`
 *    params (`Option<&Vec<T>>`) both lower cleanly through the summary.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk17-summary", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass class Struct17 {
  public final count:Int;
  public final items:Array<Int>;
  public function new(count:Int, items:Array<Int>) {
    this.count = count;
    this.items = items;
  }
}

class Counter17 {
  public var count:Int;
  public function new(count:Int) {
    this.count = count;
  }

  public function mutRecB(flag:Bool):Void {
    if (flag) {
      mutRecA(false);
    }
  }

  public function mutRecA(flag:Bool):Void {
    mutRecB(flag);
    this.count += 1;
  }
}

class Chunk17Probe {
  public static function readTornOff(s:Struct17):Int {
    return s.count + s.items.length;
  }

  public static function readBorrowed(s:Struct17):Int {
    return s.count + s.items.length;
  }

  public static function callTornOff(n:Int):Int {
    final s = new Struct17(n, [1, 2, 3]);
    final fn = Chunk17Probe.readTornOff;
    return fn(s);
  }

  public static function callBorrowed(n:Int):Int {
    final s = new Struct17(n, [4, 5]);
    return readBorrowed(s);
  }

  public static function sumOptVec(xs:Null<Array<Int>>):Int {
    if (xs == null) {
      return 0;
    }
    var total = 0;
    for (v in xs) {
      total += v;
    }
    return total;
  }

  public static function appendItem(xs:Array<Int>, v:Int):Void {
    xs.push(v);
  }

  public static function arrMutRecB(arr:Array<Int>, flag:Bool):Void {
    if (flag) {
      arrMutRecA(arr, false);
    }
  }

  public static function arrMutRecA(arr:Array<Int>, flag:Bool):Void {
    arrMutRecB(arr, flag);
    arr.push(1);
  }

  public static function testMutations():Int {
    final xs = [1, 2];
    appendItem(xs, 3);
    arrMutRecB(xs, true);
    final c = new Counter17(0);
    c.mutRecB(true);
    return sumOptVec(xs) + sumOptVec(null) + c.count;
  }
}
`;

const rustTest = `
use chunk17_probe::probe::chunk17_probe::Chunk17Probe;

#[test]
fn chunk17_ownership_summary() {
    assert_eq!(Chunk17Probe::chunk17_probe_call_torn_off(10), 13);
    assert_eq!(Chunk17Probe::chunk17_probe_call_borrowed(10), 12);
    assert_eq!(Chunk17Probe::chunk17_probe_test_mutations(), 8);
}
`;

function compileProbe(dir: string, mainClass: string, source: string, pkgName: string): string {
  const pkgDir = path.join(dir, "src", "probe");
  fs.mkdirSync(pkgDir, { recursive: true });
  fs.writeFileSync(path.join(pkgDir, mainClass + ".hx"), source);
  const outDir = path.join(dir, "gen");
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

function fnSlice(rs: string, name: string): string {
  const start = rs.indexOf("pub fn " + name + "(");
  expect(start, "missing function " + name).toBeGreaterThanOrEqual(0);
  const next = rs.indexOf("\n    pub fn ", start + 1);
  return next < 0 ? rs.slice(start) : rs.slice(start, next);
}

test("RustOwnershipSummary handles torn-off structs, &Struct, Option<&Vec>, and mutated params", () => {
  const dir = makeScratch("probe");
  try {
    const outDir = compileProbe(dir, "Chunk17Probe", probeHaxe, "chunk17-probe");
    const rsPath = path.join(outDir, "probe", "chunk17_probe.rs");
    const rs = fs.readFileSync(rsPath, "utf8");

    const tornFn = fnSlice(rs, "chunk17_probe_read_torn_off");
    expect(tornFn).toContain("s: Struct17");
    expect(tornFn).not.toContain("s: &Struct17");

    const borrowedFn = fnSlice(rs, "chunk17_probe_read_borrowed");
    expect(borrowedFn).toContain("s: &Struct17");

    const callBorrowedFn = fnSlice(rs, "chunk17_probe_call_borrowed");
    expect(callBorrowedFn).not.toContain(".clone()");

    const optVecFn = fnSlice(rs, "chunk17_probe_sum_opt_vec");
    expect(optVecFn).toContain("Option<&Vec<");

    const appendFn = fnSlice(rs, "chunk17_probe_append_item");
    expect(appendFn).toContain("&mut Vec<");

    const testsDir = path.join(outDir, "tests");
    fs.mkdirSync(testsDir, { recursive: true });
    fs.writeFileSync(path.join(testsDir, "chunk17_test.rs"), rustTest);
    fs.appendFileSync(
      path.join(outDir, "Cargo.toml"),
      `\n[[test]]\nname = "chunk17_test"\npath = "tests/chunk17_test.rs"\n`
    );

    const cargo = Bun.spawnSync(
      ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk17_test"],
      { cwd: root, stdout: "pipe", stderr: "pipe" }
    );
    expect(cargo.exitCode, cargo.stderr.toString() + "\n" + cargo.stdout.toString()).toBe(0);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}, 60_000);

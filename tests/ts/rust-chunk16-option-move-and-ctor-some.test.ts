import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";

/**
 * Chunk 16 regression tests:
 * 1. Dead owned Option<Vec<Int>> local matched/unwrapped by value moves out
 *    of the Option with zero `(*x).clone()` while a still-live local clones.
 * 2. Dead owned Vec<Int> local passed inside `Some(...)` to a
 *    `Null<Array<Int>>` constructor parameter moves with zero `.clone()`
 *    while a still-live local clones.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk16-opt", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

@:dataClass class Box16 {
  public final items:Null<Array<Int>>;
  public function new(items:Null<Array<Int>>) {
    this.items = items;
  }
}

class Chunk16Probe {
  public static function returnDeadOption(flag:Bool):Array<Int> {
    final cached:Null<Array<Int>> = flag ? [1, 2, 3] : null;
    if (cached != null) {
      return cached;
    }
    return [9];
  }

  public static function returnLiveOption(flag:Bool):Array<Int> {
    final cached:Null<Array<Int>> = flag ? [4, 5] : null;
    var copy:Array<Int> = [];
    if (cached != null) {
      copy = cached;
    }
    if (cached != null) {
      return copy;
    }
    return [8];
  }

  public static function exprMatchDeadOption(flag:Bool):Array<Int> {
    final cached:Null<Array<Int>> = flag ? [10, 20] : null;
    return cached != null ? cached : [30];
  }

  public static function ctorDeadSomeVec(x:Int):Box16 {
    final items:Array<Int> = [x, x + 1];
    return new Box16(items);
  }

  public static function ctorLiveSomeVec(x:Int):Int {
    final items:Array<Int> = [x, x + 1];
    final box = new Box16(items);
    return items.length + (box.items != null ? box.items.length : 0);
  }
}
`;

const rustTest = `
use chunk16_probe::probe::chunk16_probe::Chunk16Probe;

#[test]
fn chunk16_option_move_and_ctor_some() {
    assert_eq!(Chunk16Probe::chunk16_probe_return_dead_option(true), vec![1, 2, 3]);
    assert_eq!(Chunk16Probe::chunk16_probe_return_dead_option(false), vec![9]);
    assert_eq!(Chunk16Probe::chunk16_probe_return_live_option(true), vec![4, 5]);
    assert_eq!(Chunk16Probe::chunk16_probe_return_live_option(false), vec![8]);
    assert_eq!(Chunk16Probe::chunk16_probe_expr_match_dead_option(true), vec![10, 20]);
    assert_eq!(Chunk16Probe::chunk16_probe_expr_match_dead_option(false), vec![30]);
    let b = Chunk16Probe::chunk16_probe_ctor_dead_some_vec(7);
    assert_eq!(b.items, Some(vec![7, 8]));
    assert_eq!(Chunk16Probe::chunk16_probe_ctor_live_some_vec(3), 4);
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

test("chunk16: dead owned Option and ctor Some(Vec) move without cloning", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk16Probe", probeHaxe, "chunk16-probe");
  const rs = fs.readFileSync(path.join(outDir, "probe", "chunk16_probe.rs"), "utf8");

  const deadRet = fnSlice(rs, "chunk16_probe_return_dead_option");
  expect(deadRet).toContain("match cached {");
  expect(deadRet).not.toContain(".clone()");

  const liveRet = fnSlice(rs, "chunk16_probe_return_live_option");
  expect(liveRet).toContain("match &(cached) {");
  expect(liveRet).toContain(".clone()");

  const deadExpr = fnSlice(rs, "chunk16_probe_expr_match_dead_option");
  expect(deadExpr).toContain("match cached {");
  expect(deadExpr).not.toContain(".clone()");

  const deadCtor = fnSlice(rs, "chunk16_probe_ctor_dead_some_vec");
  expect(deadCtor).toContain("Some(items)");
  expect(deadCtor).not.toContain(".clone()");

  const liveCtor = fnSlice(rs, "chunk16_probe_ctor_live_some_vec");
  expect(liveCtor).toContain("Some((items).clone())");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk16.rs"), rustTest);
  fs.appendFileSync(
    path.join(outDir, "Cargo.toml"),
    `\n[[test]]\nname = "chunk16"\npath = "tests/chunk16.rs"\n`
  );

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk16"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
  fs.rmSync(dir, { recursive: true, force: true });
}, 60_000);

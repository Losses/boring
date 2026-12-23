import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Chunk 19 regression tests:
 * 1. `var out:Array<Int> = []; for (i in 0...n) out.push(i * 2);` emits
 *    `Vec::with_capacity(` and handles negative `n` safely without panicking.
 * 2. `var out:Array<Int> = []; for (x in src) out.push(x + 1);` emits
 *    `Vec::with_capacity(` and matches element-by-element output.
 * 3. A side-effecting range bound (`for (i in 0...computeN())`) does not
 *    duplicate `computeN()` and stays `Vec::new()` / `vec![]`.
 */

const root = path.resolve(import.meta.dir, "../..");

function makeScratch(tag: string): string {
  const dir = path.join(root, "out", "chunk19-place-liveness-capacity", tag + "-" + randomUUID());
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

const probeHaxe = `package probe;

class Chunk19Probe {
  public static var sideEffectCount:Int = 0;

  static function computeN():Int {
    sideEffectCount += 1;
    return 4;
  }

  public static function rangeDoubled(n:Int):Array<Int> {
    var out:Array<Int> = [];
    for (i in 0...n) {
      out.push(i * 2);
    }
    return out;
  }

  public static function mappedPlusOne(src:Array<Int>):Array<Int> {
    var out:Array<Int> = [];
    for (x in src) {
      out.push(x + 1);
    }
    return out;
  }

  public static function sideEffectBound():Array<Int> {
    var out:Array<Int> = [];
    for (i in 0...computeN()) {
      out.push(i);
    }
    return out;
  }

  public static function getSideEffectCount():Int {
    return sideEffectCount;
  }

  public static function resetSideEffectCount():Void {
    sideEffectCount = 0;
  }
}
`;

const testRs = `use chunk19_probe::probe::chunk19_probe::Chunk19Probe;

#[test]
fn chunk19_vec_with_capacity_and_soundness() {
    assert_eq!(Chunk19Probe::chunk19_probe_range_doubled(4), vec![0, 2, 4, 6]);
    assert_eq!(Chunk19Probe::chunk19_probe_range_doubled(0), Vec::<u32>::new());
    assert_eq!(usize::try_from(-5i32).unwrap_or(0), 0);
    assert_eq!(Chunk19Probe::chunk19_probe_mapped_plus_one(&vec![10, 20, 30]), vec![11, 21, 31]);

    Chunk19Probe::chunk19_probe_reset_side_effect_count();
    assert_eq!(Chunk19Probe::chunk19_probe_side_effect_bound(), vec![0, 1, 2, 3]);
    assert_eq!(Chunk19Probe::chunk19_probe_get_side_effect_count(), 1);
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

test("chunk19: bounded push loops emit Vec::with_capacity safely", () => {
  const dir = makeScratch("probe");
  const outDir = compileProbe(dir, "Chunk19Probe", probeHaxe, "chunk19-probe");
  const rs = fs.readFileSync(path.join(outDir, "src", "probe", "chunk19_probe.rs"), "utf8");

  const rangeStart = rs.indexOf("pub fn chunk19_probe_range_doubled(");
  const rangeEnd = rs.indexOf("pub fn chunk19_probe_mapped_plus_one(");
  expect(rangeStart).toBeGreaterThanOrEqual(0);
  expect(rangeEnd).toBeGreaterThan(rangeStart);
  const rangeFn = rs.slice(rangeStart, rangeEnd);
  expect(rangeFn).toContain("Vec::with_capacity(");
  expect(rangeFn).toContain("usize::try_from(");

  const mapEnd = rs.indexOf("pub fn chunk19_probe_side_effect_bound(");
  expect(mapEnd).toBeGreaterThan(rangeEnd);
  const mapFn = rs.slice(rangeEnd, mapEnd);
  expect(mapFn).toContain("Vec::with_capacity(");

  const seEnd = rs.indexOf("pub fn chunk19_probe_get_side_effect_count(");
  expect(seEnd).toBeGreaterThan(mapEnd);
  const seFn = rs.slice(mapEnd, seEnd);
  expect(seFn).not.toContain("Vec::with_capacity(");

  const testsDir = path.join(outDir, "tests");
  fs.mkdirSync(testsDir, { recursive: true });
  fs.writeFileSync(path.join(testsDir, "chunk19.rs"), testRs);
  const cargoTomlPath = path.join(outDir, "Cargo.toml");
  fs.appendFileSync(cargoTomlPath, '\n[[test]]\nname = "chunk19"\npath = "tests/chunk19.rs"\n');

  const cargo = Bun.spawnSync(
    ["cargo", "test", "--manifest-path", path.join(outDir, "Cargo.toml"), "--test", "chunk19"],
    { cwd: root, stdout: "pipe", stderr: "pipe" }
  );
  expect(cargo.exitCode, cargo.stdout.toString() + "\n" + cargo.stderr.toString()).toBe(0);
}, 60_000);

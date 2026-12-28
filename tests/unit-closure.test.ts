import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr, type BrbrTarget } from "./support/brbr-compile";

/**
 * Emit-UnitClosure requirement: a main data class with no @:test that only test
 * code references is reclassified to the tests unit, so a release build stops
 * shipping it while the test tree still carries it. The classification lives in
 * the shared CompilationUnits layer, so the same golden fixture must route the
 * same way on all five targets (criterion 3 of t-mvlgr030-v2c8).
 */

const root = path.resolve(import.meta.dir, "..");
const fixtureRoot = path.join(root, "tests/fixtures/unit-closure");
const samplesRoot = path.join(root, "samples");
const scratch =
  Bun.env.BORING_UNIT_CLOSURE_OUT ??
  path.join(root, "out", "unit-closure", "test-" + randomUUID());

function generate(target: BrbrTarget, outDir: string, defines: string[]) {
  const result = compileWithBrbr({
    sourceRoots: [fixtureRoot, samplesRoot],
    packages: ["probe"],
    target,
    outDir,
    defines,
  });
  return {
    code: result.exitCode,
    stdout: result.stdout,
    stderr: result.stderr,
  };
}

function exists(p: string): boolean {
  return fs.existsSync(p);
}

function read(p: string): string {
  return fs.readFileSync(p, "utf8");
}

function subdirs(base: string): string[] {
  if (!fs.existsSync(base)) return [];
  return fs.readdirSync(base);
}

test("unit-closure: test-only main data class leaves release on all five targets", async () => {
  fs.mkdirSync(scratch, { recursive: true });

  // --- Rust: library support vs cargo integration test ---------------------
  const rust = path.join(scratch, "rust");
  fs.mkdirSync(rust, { recursive: true });
  const rustDefs = [
    "runtime-import=crate::runtime",
    "runtime-emit=runtime",
    "rust-package-name=generated",
    "rust-test-output=" + rust + "/gen-tests",
    "compilation_units_dump=" + rust + "/units.tsv",
  ];
  const rustRun = generate("rust", rust + "/gen", rustDefs);
  expect(rustRun.code, "rust generation failed: " + rustRun.stderr).toBe(0);
  const rustUnits = read(rust + "/units.tsv");
  expect(rustUnits).toContain("probe.GoldenData\ttests");
  expect(rustUnits).toContain("probe.MainEntry\tmain");
  // Each test class moves to its own semantic crate
  // (tests/<source directory>/<test class>/), with its support closure in
  // a sibling support crate. The library crate stays free of test code.
  expect(exists(rust + "/gen/probe/golden_data.rs")).toBe(false);
  expect(exists(rust + "/gen/tests/probe/golden_data_test_support/probe/golden_data.rs")).toBe(true);
  expect(read(rust + "/gen/src/probe/main_entry.rs").startsWith("#![cfg(test)]")).toBe(false);
  expect(exists(rust + "/gen/probe/golden_data_test.rs")).toBe(false);
  expect(exists(rust + "/gen/tests/probe/golden_data_test/probe/golden_data_test.rs")).toBe(true);
  expect(read(rust + "/gen/tests/probe/golden_data_test/probe/golden_data_test.rs").startsWith("#![cfg(test)]")).toBe(false);
  expect(read(rust + "/gen/tests/probe/golden_data_test/probe/golden_data_test.rs").includes("use generated_tests_probe_golden_data_test_support::probe::golden_data::GoldenData;")).toBe(true);
  expect(read(rust + "/gen/tests/probe/golden_data_test/probe/golden_data_test.rs").includes("use generated::runtime::test as testlib;")).toBe(true);
  expect(read(rust + "/gen/Cargo.toml").includes('"tests/probe/golden_data_test_support/",')).toBe(true);
  expect(read(rust + "/gen/Cargo.toml").includes('"tests/probe/golden_data_test/",')).toBe(true);
  expect(read(rust + "/gen/Cargo.toml").includes('default-members = [\n    ".",\n    "tests/probe/golden_data_test/",\n]')).toBe(true);

  // --- TypeScript: separate test tree --------------------------------------
  const ts = path.join(scratch, "ts");
  fs.mkdirSync(ts, { recursive: true });
  const tsDefs = [
    "runtime-import=./runtime",
    "runtime-emit=.",
    "package-shell=none",
    "ts-test-output=" + ts + "/gen-tests",
    "ts-test-runner=bun",
  ];
  const tsRun = generate("ts", ts + "/gen", tsDefs);
  expect(tsRun.code, "ts generation failed: " + tsRun.stderr).toBe(0);
  expect(exists(ts + "/gen/probe/GoldenData.ts")).toBe(false);
  expect(exists(ts + "/gen/probe/MainEntry.ts")).toBe(true);
  expect(exists(ts + "/gen-tests/probe/GoldenData.ts")).toBe(true);
  expect(exists(ts + "/gen-tests/probe/GoldenDataTest.ts")).toBe(true);

  // --- Kotlin: separate test tree + shared dump ----------------------------
  const kt = path.join(scratch, "kt");
  fs.mkdirSync(kt, { recursive: true });
  const ktDefs = [
    "runtime-import=boring.runtime",
    "runtime-emit=runtime",
    "kotlin-test-output=" + kt + "/gen-tests",
    "compilation_units_dump=" + kt + "/units.tsv",
  ];
  const ktRun = generate("kotlin", kt + "/gen", ktDefs);
  expect(ktRun.code, "kotlin generation failed: " + ktRun.stderr).toBe(0);
  const ktUnits = read(kt + "/units.tsv");
  expect(ktUnits).toContain("probe.GoldenData\ttests");
  expect(ktUnits).toContain("probe.MainEntry\tmain");
  expect(exists(kt + "/gen/probe/GoldenData.kt")).toBe(false);
  expect(exists(kt + "/gen/probe/MainEntry.kt")).toBe(true);
  expect(exists(kt + "/gen-tests/probe/GoldenData.kt")).toBe(true);

  // --- Swift: separate test tree + shared dump -----------------------------
  const sw = path.join(scratch, "sw");
  fs.mkdirSync(sw, { recursive: true });
  const swDefs = [
    "runtime-import=@boring/runtime",
    "runtime-emit=.",
    "package-shell=none",
    "swift-test-output=" + sw + "/gen-tests",
    "swift-test-runner=native",
    "swift-test-import=Codec",
    "compilation_units_dump=" + sw + "/units.tsv",
  ];
  const swRun = generate("swift", sw + "/gen", swDefs);
  expect(swRun.code, "swift generation failed: " + swRun.stderr).toBe(0);
  const swUnits = read(sw + "/units.tsv");
  expect(swUnits).toContain("probe.GoldenData\ttests");
  expect(swUnits).toContain("probe.MainEntry\tmain");
  expect(exists(sw + "/gen/probe/GoldenData.swift")).toBe(false);
  expect(exists(sw + "/gen/probe/MainEntry.swift")).toBe(true);
  expect(exists(sw + "/gen-tests/probe/GoldenData.swift")).toBe(true);

  // --- Dart: separate test tree --------------------------------------------
  const dart = path.join(scratch, "dart");
  fs.mkdirSync(dart, { recursive: true });
  const dartDefs = [
    "runtime-import=@boring/runtime",
    "runtime-emit=.",
    "dart-test-output=" + dart + "/gen-tests",
    "dart-test-runner=native",
  ];
  const dartRun = generate("dart", dart + "/gen", dartDefs);
  expect(dartRun.code, "dart generation failed: " + dartRun.stderr).toBe(0);
  expect(exists(dart + "/gen/lib/probe/golden_data.dart")).toBe(false);
  expect(exists(dart + "/gen/lib/probe/main_entry.dart")).toBe(true);
  expect(exists(dart + "/gen-tests/probe/golden_data.dart")).toBe(true);
}, 600_000);

import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { randomUUID } from "node:crypto";
import { compileWithBrbr, type BrbrTarget } from "./support/brbr-compile";

/**
 * Emit-Assets requirement (t-mvlogmat-pam8): a @:asset data module's large
 * string literal is externalized to a data file plus a native resource read,
 * so the target language carries no inline copy. The same fixture must
 * externalize on all four non-Rust targets (TS, Kotlin, Swift, Dart).
 */

const root = path.resolve(import.meta.dir, "..");
const fixtureRoot = path.join(root, "tests/fixtures/emit-assets");
const samplesRoot = path.join(root, "samples");
const scratch =
  Bun.env.BORING_EMIT_ASSETS_OUT ??
  path.join(root, "out", "emit-assets", "test-" + randomUUID());

function generate(target: BrbrTarget, outDir: string, defines: string[]) {
  const result = compileWithBrbr({
    sourceRoots: [fixtureRoot, samplesRoot],
    packages: ["probe"],
    target,
    outDir,
    defines,
  });
  return { code: result.exitCode, stdout: result.stdout, stderr: result.stderr };
}

function read(p: string): string { return fs.readFileSync(p, "utf8"); }
function exists(p: string): boolean { return fs.existsSync(p); }

const FRAGMENT = "line-000-abcdefghijklmnopqrstuvwxyz";

test("emit-assets: @:asset module externalizes its payload on all four targets", async () => {
  fs.mkdirSync(scratch, { recursive: true });

  // --- TypeScript: fsAsset readFileSync helper + emitted .txt --------------
  const ts = path.join(scratch, "ts");
  const tsRun = generate("ts", ts + "/gen", [
    "runtime-import=./runtime",
    "runtime-emit=.",
    "package-shell=none",
    "ts-test-output=" + ts + "/gen-tests",
    "ts-test-runner=bun",
  ]);
  expect(tsRun.code, "ts generation failed: " + tsRun.stderr).toBe(0);
  expect(exists(ts + "/gen/probe/AssetData__asset_0.txt")).toBe(true);
  const tsMod = read(ts + "/gen/probe/AssetData.ts");
  expect(tsMod).toContain("fsAsset");
  expect(tsMod).toContain("AssetData__asset_0.txt");
  expect(tsMod).not.toContain(FRAGMENT);

  // --- Kotlin: getResourceAsStream + emitted .txt --------------------------
  const kt = path.join(scratch, "kt");
  const ktRun = generate("kotlin", kt + "/gen", [
    "runtime-import=boring.runtime",
    "runtime-emit=runtime",
    "kotlin-test-output=" + kt + "/gen-tests",
  ]);
  expect(ktRun.code, "kotlin generation failed: " + ktRun.stderr).toBe(0);
  expect(exists(kt + "/gen/resources/AssetData__asset_0.txt")).toBe(true);
  const ktMod = read(kt + "/gen/probe/AssetData.kt");
  expect(ktMod).toContain("getResourceAsStream");
  expect(ktMod).toContain("AssetData__asset_0.txt");
  expect(ktMod).not.toContain(FRAGMENT);
  expect(read(kt + "/gen/build.gradle.kts")).toContain('resources.srcDir("resources")');

  // --- Swift: Bundle.main read + emitted .txt ------------------------------
  const sw = path.join(scratch, "sw");
  const swRun = generate("swift", sw + "/gen", [
    "runtime-import=@boring/runtime",
    "runtime-emit=.",
    "swift-test-output=" + sw + "/gen-tests",
    "swift-test-runner=native",
    "swift-test-import=Codec",
  ]);
  expect(swRun.code, "swift generation failed: " + swRun.stderr).toBe(0);
  expect(exists(sw + "/gen/Resources/AssetData__asset_0.txt")).toBe(true);
  const swMod = read(sw + "/gen/probe/AssetData.swift");
  expect(swMod).toContain("Bundle.main");
  expect(swMod).toContain("AssetData__asset_0");
  expect(swMod).not.toContain(FRAGMENT);
  expect(read(sw + "/gen/Package.swift")).toContain('.process("Resources")');

  // --- Dart: File.readAsStringSync + emitted .txt --------------------------
  const dart = path.join(scratch, "dart");
  const dartRun = generate("dart", dart + "/gen", [
    "runtime-import=@boring/runtime",
    "runtime-emit=.",
    "dart-test-output=" + dart + "/gen-tests",
    "dart-test-runner=native",
  ]);
  expect(dartRun.code, "dart generation failed: " + dartRun.stderr).toBe(0);
  expect(exists(dart + "/gen/assets/AssetData__asset_0.txt")).toBe(true);
  const dartMod = read(dart + "/gen/lib/probe/asset_data.dart");
  expect(dartMod).toContain("readAsStringSync");
  expect(dartMod).toContain("assets/AssetData__asset_0.txt");
  expect(dartMod).not.toContain(FRAGMENT);
  expect(exists(dart + "/gen/assets-manifest.json")).toBe(true);
  expect(read(dart + "/gen/assets-manifest.json")).toContain('assets/AssetData__asset_0.txt');

  // --- The emitted asset file itself is raw (contains the payload) ---------
  expect(read(ts + "/gen/probe/AssetData__asset_0.txt")).toContain(FRAGMENT);
  expect(read(kt + "/gen/resources/AssetData__asset_0.txt")).toContain(FRAGMENT);
  expect(read(sw + "/gen/Resources/AssetData__asset_0.txt")).toContain(FRAGMENT);
  expect(read(dart + "/gen/assets/AssetData__asset_0.txt")).toContain(FRAGMENT);
}, 600_000);

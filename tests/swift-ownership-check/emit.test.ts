import { expect, test } from "bun:test";
import { compileWithBrbr } from "../support/brbr-compile";

// The generation half of block B. The positive case pins the ownership shapes
// and scans the generated tree for the unavailable release family; the two
// negative cases prove the generation-time rules actually fire.

const root = `${import.meta.dir}/../..`;
const out = Bun.env.BORING_SWIFT_OWNERSHIP_OUT ?? `${root}/out/swift-ownership-check/test-${crypto.randomUUID()}`;

function compileOwn(outDir: string, testOutDir: string, excludes?: string[]) {
  const allExcludes = excludes ? [...excludes, "OutNegative"] : ["OutNegative"];
  return compileWithBrbr({
    sourceRoots: [`${root}/samples`, `${root}/tests/swift-pointer-check`, `${root}/tests/swift-ownership-check`],
    packages: ["own", "ptr"],
    excludes: allExcludes,
    target: "swift",
    outDir,
    defines: [
      `swift-output=${outDir}`,
      `swift-test-output=${testOutDir}`,
      "runtime-import=@boring/runtime",
      "runtime-emit=.",
      "package-shell=none",
    ],
  });
}

const ownNegatives = ["BadBridgeCode", "BadBridgeName", "ReleaseNegative", "TakeRetainedNegative"];

test("B1 generates ARC-visible CF values and never the release family", async () => {
  const existing = Bun.spawnSync(["test", "-e", out], { cwd: root });
  expect(existing.exitCode, `focused output directory already exists: ${out}`).toBe(1);
  Bun.spawnSync(["mkdir", "-p", out]);

  const generate = compileOwn(`${out}/gen`, `${out}/tests`, ownNegatives);
  expect(generate.exitCode, generate.stderr || generate.stdout).toBe(0);

  const sources = (await Array.fromAsync(new Bun.Glob("**/*.swift").scan({ cwd: `${out}/gen` }))).sort();
  expect(sources.length).toBeGreaterThan(0);
  const all = (await Promise.all(sources.map((path) => Bun.file(`${out}/gen/${path}`).text()))).join("\n");
  for (const banned of ["CFRelease", "CFRetain", "CGContextRelease", "CGColorSpaceRelease", "CGPathRelease"])
    expect(all, `generated tree must not call ${banned}`).not.toContain(banned);

  const fixture = await Bun.file(`${out}/gen/own/OwnershipFixture.swift`).text();
  expect(fixture).toContain("var fonts: Dictionary<Int32, CTFont> = [:]");
  expect(fixture).toContain("var lines: Dictionary<Int32, CTLine> = [:]");
  expect(fixture).toContain("Unmanaged.passUnretained(");
  expect(fixture).toContain("Unmanaged<CTRun>.fromOpaque(");
  expect(fixture).toContain("Unmanaged<CFString>.fromOpaque(");
  expect(fixture).toContain("var cache: Dictionary<Int32, CTLine> = [:]");
});

test("B1 rejects a declared CFRelease at generation time", () => {
  const result = compileOwn(`${out}/release-negative`, `${out}/release-negative-tests`, ownNegatives.filter((n) => n !== "ReleaseNegative"));
  const text = result.stderr + result.stdout;
  expect(result.exitCode, "the release negative must fail generation").not.toBe(0);
  expect(text).toContain("CFRelease is ARC-managed in Swift");
});

test("B2 refuses takeRetainedValue by default", () => {
  const result = compileOwn(`${out}/retained-negative`, `${out}/retained-negative-tests`, ownNegatives.filter((n) => n !== "TakeRetainedNegative"));
  const text = result.stderr + result.stdout;
  expect(result.exitCode, "the retained negative must fail generation").not.toBe(0);
  expect(text).toContain("takeRetainedValue is refused by default");
});
test("C builds CF containers from the constant bridge", async () => {
  const generate = compileOwn(`${out}/c-gen`, `${out}/c-tests`, ownNegatives);
  expect(generate.exitCode, generate.stderr || generate.stdout).toBe(0);

  const sources = (await Array.fromAsync(new Bun.Glob("**/*.swift").scan({ cwd: `${out}/c-gen` }))).sort();
  const all = (await Promise.all(sources.map((path) => Bun.file(`${out}/c-gen/${path}`).text()))).join("\n");
  for (const banned of ["CFRelease", "CFRetain", "CGContextRelease", "CGColorSpaceRelease", "CGPathRelease"])
    expect(all, `generated tree must not call ${banned}`).not.toContain(banned);
  expect(all).toContain("withUnsafePointer(to: kCFTypeDictionaryKeyCallBacks)");
  expect(all).toContain("withUnsafePointer(to: kCFTypeDictionaryValueCallBacks)");
  expect(all).toContain("withUnsafePointer(to: kCFTypeArrayCallBacks)");
  expect(all).toContain("CFDictionaryCreate(");
  expect(all).toContain("CFArrayCreate(");
  expect(all).toContain("CFNumberCreate(");
});

test("a bridge value template with arbitrary code is rejected", () => {
  const result = compileOwn(`${out}/bridge-code`, `${out}/bridge-code-tests`, ownNegatives.filter((n) => n !== "BadBridgeCode"));
  const text = result.stderr + result.stdout;
  expect(result.exitCode, "the arbitrary-code bridge must fail generation").not.toBe(0);
  expect(text).toContain("value template must reference $0 or be a declared Swift constant");
});

test("a misspelled Swift constant is rejected at generation time", () => {
  const result = compileOwn(`${out}/bridge-name`, `${out}/bridge-name-tests`, ownNegatives.filter((n) => n !== "BadBridgeName"));
  const text = result.stderr + result.stdout;
  expect(result.exitCode, "the misspelled constant must fail generation").not.toBe(0);
  expect(text).toContain("no declaration for Swift constant kCFTypeArrayCallBackz");
});

import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";
import { installTargetTreeReport, withTargetTree } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

describe("enum sorted key generated trees", () => {
  const read = (relative: string) => fs.readFileSync(path.resolve(__dirname, "../../reference", relative), "utf8");

  test("pins parameterless enum comparator definitions", () => {
    expect(read("ts/gen-tests/boring/EnumSortedKeysOps.test.ts")).toContain(`export function compareEnumTier(a: EnumTier, b: EnumTier): number {
  if (a === b) return 0;
  if (a.kind === "Low") return 0 - (b.kind === "Low" ? 0 : 0);
  if (a.kind === "Mid") return 1 - (b.kind === "Mid" ? 1 : 0);
  if (a.kind === "High") return 2 - (b.kind === "High" ? 2 : 0);
  return 0;
}`);
    expect(read("kotlin/gen-tests/boring/EnumSortedKeysOps.kt")).toContain("fun compareEnumTier(a: EnumTier, b: EnumTier): Int = a.ordinal - b.ordinal");
    withTargetTree("swift", "enum-sorted-keys: pins parameterless enum comparator definitions", () => {
      expect(read("swift/gen-tests/boring/EnumSortedKeysOps.swift")).toContain(`public func compareEnumTier(_ a: EnumTier, _ b: EnumTier) -> Int32 {
    if a == b { return 0; }
    func rank(_ v: EnumTier) -> Int32 {
        switch v {
        case .low: return 0
        case .mid: return 1
        case .high: return 2
        }
    }
    return rank(a) - rank(b)
}`);
    });
    expect(read("dart/gen-tests/boring/enum_sorted_keys_ops.dart")).toContain("int compareEnumTier(EnumTier a, EnumTier b) => a.index.compareTo(b.index);");
    expect(read("rust/gen/tests/tests/enum_sorted_keys_tests_support/boring/enum_sorted_keys_ops.rs")).toContain(`pub fn compare_enum_tier(a: &EnumTier, b: &EnumTier) -> i32 {
    if a == b { return 0; }
    fn rank(v: &EnumTier) -> i32 {
        match v {
            EnumTier::Low => 0,
            EnumTier::Mid => 1,
            EnumTier::High => 2,
        }
    }
    rank(a) - rank(b)
}`);
  });

  test("pins qualified Dart comparator references", () => {
    expect(read("dart/gen-tests/tests/printed_collection_tests.dart")).toContain("printed_collection.comparePrintedNullableCollection");
    expect(read("dart/gen-tests/tests/enum_sorted_keys_tests.dart")).toContain("enum_sorted_keys_ops.describe()");
  });
});

/**
 * The pipeline only lowers classes whose source root is registered with
 * Intercept.run, so a bare `-cp tmp` class never reaches the sorted-key
 * classification. The isolated probe hxml follows the precedent in
 * tests/ts/constructed-state.test.ts. The sample avoids trace(): the
 * trace macro pulls the real standard library onto the std-shadow Bytes
 * shadow and aborts the compile before generation.
 */
test("payload enums are rejected as sorted keys", async () => {
  const root = path.resolve(__dirname, "../..");
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "enumkeys-negative-"));
  const sourceRoot = path.join(dir, "src");
  try {
    fs.mkdirSync(path.join(sourceRoot, "boring"), { recursive: true });
    fs.writeFileSync(path.join(sourceRoot, "boring", "NegativePayloadKeys.hx"), [
      "package boring;",
      "import std.SortedSet;",
      "enum PayloadTier { Heavy(weight:Int); }",
      "class NegativePayloadKeys {",
      "    public static function describe():Int {",
      "        final b:SortedSetBuilder<PayloadTier> = SortedSet.builder();",
      "        b.put(Heavy(1));",
      "        return b.build().size();",
      "    }",
      "}",
    ].join("\n"));
    const result = compileWithBrbr({
      sourceRoots: [sourceRoot],
      target: "ts",
      outDir: path.join(dir, "out"),
      defines: ["runtime-import=@boring/runtime", `runtime-emit=${path.join(dir, "out")}`, "package-shell=none"],
    });
    expect(result.exitCode).not.toBe(0);
    expect(result.stdout + result.stderr).toContain("enums with payloads are not keys");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
  // One full haxe macro-compiler run measured at 24.3 s (baseline machine,
  // quiet window); 60_000 keeps ≥2× margin. The explicit timeout raises only
  // the harness patience for that subprocess, never the asserted behavior.
}, 60_000);

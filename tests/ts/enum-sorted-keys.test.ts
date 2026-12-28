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
    expect(read("ts/gen-tests/boring/EnumSortedKeysOps.ts")).toContain(`export function compareEnumTier(a: EnumTier, b: EnumTier): number {
  const tag = (v: EnumTier): number => {
    switch (v.tag) {
      case "Low": return 0;
      case "Mid": return 1;
      case "High": return 2;
    }
  };
  return tag(a) - tag(b);
}`);
    expect(read("kotlin/gen-tests/boring/EnumSortedKeysOps.kt")).toContain("enum class EnumTier {");
    expect(read("kotlin/gen-tests/boring/EnumSortedKeysOps.kt")).toContain("SortedSet.builder<EnumTier>()");
    withTargetTree("swift", "enum-sorted-keys: pins parameterless enum comparator definitions", () => {
      expect(read("swift/gen-tests/boring/EnumSortedKeysOps.swift")).toContain("public func boringCompareTo(_ other: Any) -> Int32 {");
      expect(read("swift/gen-tests/boring/EnumSortedKeysOps.swift")).toContain("let a = Self.allCases.firstIndex(of: self) ?? 0");
      expect(read("swift/gen-tests/boring/EnumSortedKeysOps.swift")).toContain("let b = Self.allCases.firstIndex(of: rhs) ?? 0");
    });
    expect(read("dart/gen-tests/boring/enum_sorted_keys_ops.dart")).toContain("enum EnumTier {");
    expect(read("dart/gen-tests/boring/enum_sorted_keys_ops.dart")).toContain("SortedSet.builder<EnumTier>()");
    expect(read("rust/gen/src/boring/enum_sorted_keys_ops.rs")).toContain("#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]\npub enum EnumTier {");
  });

  test("pins qualified Dart comparator references", () => {
    expect(read("dart/gen-tests/tests/printed_collection_tests.dart")).toContain("SortedMap.builder<PrintedNullableCollection, String>()");
    expect(read("dart/gen-tests/tests/enum_sorted_keys_tests.dart")).toContain("EnumSortedKeysOps.describe()");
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

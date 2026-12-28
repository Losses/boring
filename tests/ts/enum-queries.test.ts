import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { availableTargets, installTargetTreeReport, targetTreeDir, targetTreeUnavailable } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const read = (file: string): string => fs.readFileSync(path.resolve(__dirname, file), "utf8");
const walk = (dir: string): string[] => fs.readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
  const full = path.join(dir, entry.name);
  return entry.isDirectory() ? walk(full) : [full];
});

describe("enum value queries generated trees", () => {
  test("TypeScript emits frozen values, collection and lookup with a literal loop bound", () => {
    const decl = read("../../reference/ts/gen/boring/FloatWidth.ts");
    const ops = read("../../reference/ts/gen-tests/boring/EnumQueriesOps.ts");
    expect(decl).toContain("export type FloatWidth = { tag: \"F64\" } | { tag: \"F32\" } | { tag: \"F16\" };");
    expect(decl).toContain("export const FloatWidth:");
    expect(ops).toContain("[FloatWidth.F64, FloatWidth.F32, FloatWidth.F16]");
    expect(ops).toContain("boringCreateEnum(FloatWidth");
    expect(ops).toContain("const count: number = widths.length;");
    expect(ops).toContain("for (let index = 0; index < count; index++)");
  });

  test("Kotlin uses enum class, entries and element iteration", () => {
    const decl = read("../../reference/kotlin/gen/boring/FloatWidth.kt");
    const ops = read("../../reference/kotlin/gen-tests/boring/EnumQueriesOps.kt");
    expect(decl).toContain("enum class FloatWidth");
    expect(ops).toContain("FloatWidth.entries");
    expect(ops).toContain("for (index in 0 until widths.size)");
  });

  test.skipIf(targetTreeUnavailable("swift"))("Swift uses raw value cases, CaseIterable and element iteration", () => {
    const decl = read("../../reference/swift/gen/boring/FloatWidth.swift");
    const ops = read("../../reference/swift/gen-tests/boring/EnumQueriesOps.swift");
    expect(decl).toContain("enum FloatWidth: String, CaseIterable,");
    expect(decl).toContain("case F64");
    expect(ops).toContain("FloatWidth.allCases");
    expect(ops).toContain("for index: Int32 in boringRange(0, Int32(widths.count))");
  });

  test("Dart uses enhanced enum labels, lookup and element iteration", () => {
    const decl = read("../../reference/dart/gen/lib/boring/float_width.dart");
    const ops = read("../../reference/dart/gen-tests/boring/enum_queries_ops.dart");
    expect(decl).toContain("enum FloatWidth {");
    expect(decl).toContain("String toString() => name;");
    expect(ops).toContain("runtime.boringEnumByName(FloatWidth.values");
    expect(ops).toContain("for (var index = 0; index < count; index++)");
  });

  test("Rust emits ALL, name, from_name and a literal range", () => {
    const decl = read("../../reference/rust/gen/src/boring/float_width.rs");
    const ops = read("../../reference/rust/gen/src/boring/enum_queries_ops.rs");
    expect(decl).toContain("pub fn __all_enums() -> Vec<Self>");
    expect(decl).toContain("pub fn __enum_constructor_str(&self) -> &'static str");
    expect(decl).toContain("pub fn all_variants() -> &'static [Self]");
    expect(ops).toContain("for index in 0..count");
  });

  test("no generated target retains a Type static call", () => {
    const roots = availableTargets(
      ["ts", "kotlin", "swift", "dart", "rust"],
      "enum-queries: no generated target retains a Type static call",
    ).map((target) => targetTreeDir(target));
    for (const file of roots.flatMap(walk)) {
      if (!/\.(ts|kt|swift|dart|rs)$/.test(file)) continue;
      expect(fs.readFileSync(file, "utf8")).not.toMatch(/\bType\.(allEnums|enumConstructor|createEnum)\s*\(/);
    }
  });
});

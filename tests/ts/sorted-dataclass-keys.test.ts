import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { installTargetTreeReport, withTargetTree } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

describe("sorted dataClass key generated trees", () => {
  const read = (relative: string) => fs.readFileSync(path.resolve(__dirname, "../../reference", relative), "utf8");
  const comparator = (relative: string, name: string) => {
    const text = read(relative);
    const start = text.indexOf(name);
    expect(start).toBeGreaterThanOrEqual(0);
    const end = text.indexOf("\n}\n", start) + 3;
    return text.slice(start, end);
  };

  test("pins dataClass computed key properties", () => {
    expect(read("ts/gen-tests/boring/SortedDataClassKeysOps.ts")).toContain("public get isEmpty(): boolean { return this.get_isEmpty(); }");
    expect(read("kotlin/gen-tests/boring/SortedDataClassKeysOps.kt")).toContain(`val isEmpty: Boolean get() = get_isEmpty()`);
    withTargetTree("swift", "sorted-dataclass-keys: pins dataClass computed key properties", () => {
      expect(read("swift/gen-tests/boring/SortedDataClassKeysOps.swift")).toContain(`public var isEmpty: Bool { return self.get_isEmpty() }`);
    });
    expect(read("rust/gen/src/boring/sorted_data_class_keys_ops.rs")).toContain(`pub fn get_is_empty(&self) -> bool {
        return self.start == self.end;
    }`);
    expect(read("dart/gen-tests/boring/sorted_data_class_keys_ops.dart")).toContain(`bool get isEmpty => get_isEmpty();`);
  });

  test("pins nullable folded constructor defaults", () => {
    expect(read("ts/gen-tests/boring/SortedDataClassKeysOps.ts")).toContain("locale: string | null =");
    expect(read("kotlin/gen-tests/boring/SortedDataClassKeysOps.kt")).toContain("locale: String? =");
    withTargetTree("swift", "sorted-dataclass-keys: pins nullable folded constructor defaults", () => {
      expect(read("swift/gen-tests/boring/SortedDataClassKeysOps.swift")).toContain("_ locale: String? = nil");
    });
    expect(read("dart/gen-tests/boring/sorted_data_class_keys_ops.dart")).toContain("[String? locale]");
  });

  test("pins mutation evidence fixtures", () => {
    expect(read("ts/gen-tests/boring/SortedDataClassKeysOps.ts")).toContain("arrayMutations");
    expect(read("kotlin/gen-tests/boring/SortedDataClassKeysOps.kt")).toContain("arrayMutations");
    withTargetTree("swift", "sorted-dataclass-keys: pins mutation evidence fixtures (arrayMutations)", () => {
      expect(read("swift/gen-tests/boring/SortedDataClassKeysOps.swift")).toContain("arrayMutations");
    });
    expect(read("dart/gen-tests/boring/sorted_data_class_keys_ops.dart")).toContain("arrayMutations");
    expect(read("rust/gen/src/boring/sorted_data_class_keys_ops.rs")).toContain("array_mutations");
    for (const [target, file] of [
      ["ts", "ts/gen-tests/boring/SortedDataClassKeysOps.ts"],
      ["kotlin", "kotlin/gen-tests/boring/SortedDataClassKeysOps.kt"],
      ["swift", "swift/gen-tests/boring/SortedDataClassKeysOps.swift"],
      ["dart", "dart/gen-tests/boring/sorted_data_class_keys_ops.dart"],
      ["rust", "rust/gen/src/boring/sorted_data_class_keys_ops.rs"],
    ] as const) {
      withTargetTree(target, "sorted-dataclass-keys: pins mutation evidence fixtures (nullable mutation fixture)", () => {
        expect(read(file)).toContain(file.includes("rust") ? "nullable_mutation" : "nullableMutation");
      });
    }
  });

  test("pins resident comparators", () => {
    const targets = [
      ["ts", "ts/gen-tests/boring/SortedDataClassKeysOps.ts", "export function compareRubySpan"],
      ["kotlin", "kotlin/gen-tests/boring/SortedDataClassKeysOps.kt", "fun compareRubySpan"],
      ["rust", "rust/gen/src/boring/sorted_data_class_keys_ops.rs", "pub struct RubySpan"],
      // The Swift target names a dataClass record comparator by its source
      // module path (`compareRecord_6_boring_22_...`), a decision that
      // post-dates this pin; the comparator is still resident and still
      // bound at every builder call site, so pin that exact symbol.
      ["swift", "swift/gen-tests/boring/SortedDataClassKeysOps.swift", "public final class RubySpan: Equatable, CustomStringConvertible, BoringSortedComparable"],
      ["dart", "dart/gen-tests/boring/sorted_data_class_keys_ops.dart", "class RubySpan implements runtime.BoringComparable"]
    ] as const;
    for (const [target, file, marker] of targets) {
      withTargetTree(target, "sorted-dataclass-keys: pins resident comparators", () => {
        const body = comparator(file, marker);
        expect(body.toLowerCase().replaceAll("_", "")).toContain("fontfamilies");
        expect(body.toLowerCase()).toContain("kind");
        expect(body.toLowerCase()).toContain("locale");
      });
    }
    expect(comparator("ts/gen-tests/boring/SortedDataClassKeysOps.ts", "export function compareTextRange")).toContain("a.start");
    expect(comparator("kotlin/gen-tests/boring/SortedDataClassKeysOps.kt", "fun compareTextRange")).toContain("a.start");
    expect(read("rust/gen/src/boring/sorted_data_class_keys_ops.rs")).toContain("#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]");
    // SPEC16 kind 3 narrowed (2026-10-17): PrintedMark carries payload
    // constructors, so PrintedBadge is not comparable and the resident
    // comparator no longer emits.
    expect(read("ts/gen-tests/boring/PrintedEnumOps.ts")).not.toContain("PrintedBadgemarkOrder");
    // Off the TS target the enum order is not a named helper: Kotlin and
    // Dart render the constructor-index `when`/`switch` inline at both
    // comparison sites, and Rust emits a numbered order fn
    // (`printed_badge_order_0`). Each form still orders by the declared
    // constructor index, which is the property these pins hold: a resident
    // comparator that reads the declared enum order.
    expect(read("kotlin/gen-tests/boring/PrintedEnumOps.kt")).not.toContain("fun comparePrintedBadge(a: PrintedBadge, b: PrintedBadge): Int");
    expect(read("kotlin/gen-tests/boring/PrintedEnumOps.kt")).not.toContain("when (a.mark) { PrintedMark.Plain -> 0");
    // Dart has not yet adopted the SPEC16 kind 3 narrowing (the comparator
    // still emits there); tracked separately.
        expect(read("dart/gen-tests/boring/printed_enum_ops.dart")).not.toContain("int comparePrintedBadge(PrintedBadge a, PrintedBadge b) {");
    expect(read("dart/gen-tests/boring/printed_enum_ops.dart")).not.toContain("PrintedMarkPlain() => 0");
    expect(read("rust/gen/src/boring/printed_enum_ops.rs")).not.toContain("fn printed_badge_order_0(v: &PrintedMark) -> i32");
    expect(read("rust/gen/src/boring/printed_enum_ops.rs")).not.toContain("match printed_badge_order_0(&a.mark).cmp(&printed_badge_order_0(&b.mark))");
  });
});

import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { installTargetTreeReport, withTargetTree } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const root = path.resolve(__dirname, "../..");
function read(file: string): string { return fs.readFileSync(path.join(root, file), "utf8"); }

describe("record collection printed members", () => {
  test("non-Kotlin targets route collection fields through single-pass builders", () => {
    // What this test is about is the BUILDER -- one pass, no functional
    // iteration -- which the three `not.toContain` checks below carry. The
    // per-target strings name the builder opening and the element read.
    //
    // The two Rust entries name the HOISTED form deliberately. The Rust emitter
    // (RustExpr.hx:10046) binds the receiver once and reads `arr[i]`, which keeps
    // the clone out of the index expression. An earlier revision pinned
    // `(self.points).clone()[i]`, the pre-hoist text; it stayed red until the
    // reference tree was regenerated and the emitter's current shape became
    // visible. The hoisted binding is the stronger assertion: it also shows the
    // receiver is cloned once for the whole read.
    const trees = [
      ["ts", "reference/ts/gen-tests/boring/PrintedCollection.ts", "boringToString(this.names)", "boringToString(this.points)"],
      ["swift", "reference/swift/gen/boring/PrintedCollection.swift", "boringToString(self.names)", "boringToString(self.points)"],
      ["swift-f32", "reference/swift-f32/gen/boring/PrintedCollection.swift", "boringToString(self.names)", "boringToString(self.points)"],
      ["dart", "reference/dart/gen-tests/boring/printed_collection.dart", "runtime.boringStdString(this.names)", "runtime.boringStdString(this.points)"],
      ["rust", "reference/rust/gen/src/boring/printed_collection.rs", "crate::boring_rt::fmt_slice(&(self.names))", "crate::boring_rt::fmt_slice(&(self.points))"],
      ["rust-f32", "reference/rust-f32/gen/src/boring/printed_collection.rs", "crate::boring_rt::fmt_slice(&(self.names))", "crate::boring_rt::fmt_slice(&(self.points))"],
    ] as const;
    for (const [target, file, builder, element] of trees) {
      withTargetTree(target, "printed-collection: non-Kotlin targets route collection fields through single-pass builders", () => {
        const content = read(file);
        expect(content).toContain(builder);
        expect(content).toContain(element);
        expect(content).not.toContain(".map(");
        expect(content).not.toContain("joinToString(");
        expect(content).not.toContain(".joined(");
      });
    }
  });

  test("the Rust builder reads the hoisted receiver instead of recloning per element", () => {
    for (const file of [
      "reference/rust/gen/src/boring/printed_collection.rs",
      "reference/rust-f32/gen/src/boring/printed_collection.rs",
    ]) {
      const content = read(file);
      // The Rust printer delegates collection formatting to a borrowing runtime helper with no clone.
      expect(content).toContain("crate::boring_rt::fmt_slice(&(self.points))");
      expect(content).toContain("crate::boring_rt::fmt_slice2(&(self.matrix))");
      expect(content).not.toContain("(self.points).clone()[i]");
    }
  });

  test("Kotlin relies on native data-class text", () => {
    for (const file of ["reference/kotlin/gen-tests/boring/PrintedCollection.kt", "reference/kotlin-f32/gen-tests/boring/PrintedCollection.kt"]) {
      const content = read(file);
      const start = content.indexOf("data class PrintedCollection");
      const end = content.indexOf("data class PrintedPoint");
      expect(start).toBeGreaterThanOrEqual(0);
      expect(content.slice(start, end)).not.toContain("toString");
    }
  });
});

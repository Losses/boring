import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";

const root = path.resolve(__dirname, "../..");

describe("V20 BannedTryCatch replaces TryOps", () => {
  test("legacy TryOps fixture is absent and V20 diagnostic stays active", () => {
    const legacyPaths = [
      "samples/boring/TryOps.hx",
      "reference/ts/gen-tests/boring/TryOps.test.ts",
      "reference/kotlin/gen-tests/boring/TryOps.kt",
      "reference/rust/gen/tests/tests/try_tests_support/boring/try_ops.rs",
      "reference/swift/gen-tests/boring/TryOps.swift",
      "reference/dart/gen-tests/boring/try_ops.dart",
    ];
    for (const rel of legacyPaths) {
      expect(fs.existsSync(path.join(root, rel)), `${rel} should be absent after V20`).toBe(false);
    }

    const intercept = fs.readFileSync(path.join(root, "packages/compiler/Intercept.hx"), "utf8");
    expect(intercept).toContain('violation("V20", "BannedTryCatch"');
  });
});

import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";
import { installTargetTreeReport, withTargetTree } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

/**
 * Regression fixture for value-type representation reads (task
 * t-mwj0u89s-xc1m).
 *
 * Haxe lowers an inline accessor that returns `this` to `cast wrapper`. The
 * unbox applies in the positions that demand the representation (argument,
 * return, initializer, assignment) and never inside an operator body, where
 * the operand stays the wrapper. Both directions are pinned here.
 */
const root = path.resolve(__dirname, "../..");
const outRoot = "out/dart-value-type-representation";
const tree = path.join(root, outRoot, "gen/dart");
const valueType = path.join(tree, "lib/pub/face_ref.dart");
const consumer = path.join(tree, "lib/pub/face_ref_consumer.dart");

describe("Dart value-type representation reads", () => {
  test("an inlined accessor read in an argument position names the field", () => {
    fs.rmSync(path.join(root, outRoot), { recursive: true, force: true });
    const result = compileWithBrbr({
      sourceRoots: [
        path.join(root, "tests/fixtures/dart-value-type-representation"),
        path.join(root, "samples"),
      ],
      packages: ["pub"],
      target: "dart",
      outDir: tree,
      defines: [
        `dart-output=${outRoot}/gen/dart`,
        `dart-test-output=${outRoot}/gen/dart-tests`,
        "dart-test-runner=native",
        "runtime-import=@boring/runtime",
        "runtime-emit=.",
      ],
    });
    expect(result.exitCode, result.stderr || result.stdout).toBe(0);

    expect(fs.readFileSync(valueType, "utf8")).toContain("extension type FaceRef(String value) {");
    expect(fs.readFileSync(consumer, "utf8")).toMatch(/(?:FaceRefConsumer\.)?_?label\(ref\.value\)/u);
  }, 120000);

  test("an operator body keeps the wrapper", () => {
    withTargetTree("dart", "tests/dart/value-type-representation.test.ts", () => {
      const ops = fs.readFileSync(path.join(root, "reference/dart/gen/lib/boring/value_type_ops.dart"), "utf8");
      const opsConsumer = fs.readFileSync(
        path.join(root, "reference/dart/gen-tests/boring/value_type_consumer.dart"),
        "utf8",
      );
      // The inlined operator body reads both operands as the representation...
      expect(ops).toContain("static Ic plus(Ic a, Ic b) {");
      expect(ops).toContain("final double count = a.value + b.value;");
      // ...and the call site keeps the wrapper, so the declared operator applies.
      expect(opsConsumer).toContain("final Ic total = Ic((() {");
      expect(opsConsumer).toContain("final double count = a.value + b.value;");
    });
  });
});

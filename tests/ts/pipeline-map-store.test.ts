import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";

describe("Dart pipeline map store lowering", () => {
  test("uses growing-list writes in constructor and ordinary pipeline sites", () => {
    const constructor = fs.readFileSync(
      path.resolve(__dirname, "../../reference/dart/gen-tests/boring/constructor_statement_ops.dart"),
      "utf8",
    );
    expect(constructor).toContain("_pipe_out.add((() {");
    expect(constructor).not.toContain("_pipe_out[_pipe_i] =");

    const pipeline = fs.readFileSync(
      path.resolve(__dirname, "../../reference/dart/gen-tests/boring/pipeline_ops.dart"),
      "utf8",
    );
    // The mapped value keeps the Dart Int wrap the target rules for
    // arithmetic (toSigned(32)); the write itself is still a growing-list add.
    expect(pipeline).toContain("_pipe_out.add(_pipe_item * 10);");
  });
});

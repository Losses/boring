import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { installTargetTreeReport, targetTreeUnavailable } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const read = (file: string) => {
  expect(fs.existsSync(file)).toBe(true);
  return fs.readFileSync(file, "utf8");
};

describe("array element iteration generated tree", () => {
  test("TypeScript uses a single-read indexed bound for all array subjects", () => {
    const content = read(path.resolve(__dirname, "../../reference/ts/gen/boring/ArrayIterationOps.ts"));
    expect(content).toContain("const _g1: number[] = values;");
    expect(content).toContain("while (_g < _g1.length)");
    expect(content).toContain("for (let _for_i_item = 0, _for_n_item = _for_src_item.length; _for_i_item < _for_n_item; _for_i_item += 1)");
    expect(content).toContain("const _g1: number[] = holder.values;");
  });

  test("Kotlin emits element for loops", () => {
    const content = read(path.resolve(__dirname, "../../reference/kotlin/gen/boring/ArrayIterationOps.kt"));
    expect(content).toContain("for (item in values) {\n            total += item");
    expect(content).toContain("val _g1: MutableList<Int> = holder.values\n            while (_g < _g1.size) {");
  });

  test("Rust emits element for loops", () => {
    const content = read(path.resolve(__dirname, "../../reference/rust/gen/src/boring/array_iteration_ops.rs"));
    expect(content).toContain("for item in values.iter().cloned()");
    expect(content).toContain("let _g1: &Vec<i32> = &holder.values;");
    expect(content).toContain("while _g < _g1.len() as i32");
  });

  test.skipIf(targetTreeUnavailable("swift"))("Swift emits element for loops", () => {
    const content = read(path.resolve(__dirname, "../../reference/swift/gen/boring/ArrayIterationOps.swift"));
    expect(content).toContain("for item in values {");
    expect(content).toContain("total &+= item");
    expect(content).toContain("let _g1: [Int32] = holder.values");
    expect(content).toContain("while _g < Int32(_g1.count)");
  });

  test("Dart emits element for loops", () => {
    const content = read(path.resolve(__dirname, "../../reference/dart/gen/lib/boring/array_iteration_ops.dart"));
    expect(content).toContain("for (final item in values)");
    expect(content).toContain("final List<int> _g1 = holder.values;");
    expect(content).toContain("while (_g < _g1.length)");
  });
});

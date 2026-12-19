import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";

/**
 * Regression fixture for non-null Dart TVar initialized from a nullable local
 * (e.g. from inlined `std.ReadOnlyArray.get(next)` where `next` is a mutable
 * `var next:Null<Int>`).
 *
 * Dart must unwrap `next!` on the non-null local declaration so the
 * local keeps the non-null `int` type.
 */
const root = path.resolve(__dirname, "../..");
const outRoot = "out/dart-readonly-nullable-index";
const tree = path.join(root, outRoot, "gen/dart");
const ops = path.join(tree, "lib/roindex/read_only_nullable_index.dart");

describe("Dart ReadOnlyArray nullable index local initialization", () => {
  test("unwraps nullable initializer for non-null Int local and passes dart analyze", async () => {
    fs.rmSync(path.join(root, outRoot), { recursive: true, force: true });
    const proc = Bun.spawn(
      [
        "haxe",
        "tests/haxe/dart-readonly-nullable-index/gen/dart.hxml",
        "-D",
        `dart-output=${outRoot}/gen/dart`,
        "-D",
        `dart-test-output=${outRoot}/gen/dart-tests`,
      ],
      { cwd: root, stdout: "pipe", stderr: "pipe" },
    );
    const [exitCode, stderr] = await Promise.all([proc.exited, new Response(proc.stderr).text()]);
    expect(exitCode, stderr).toBe(0);

    const text = fs.readFileSync(ops, "utf8");
    expect(text).toContain("final index = next!;");
    expect(text).not.toContain("final int? index");

    const hasDart = Bun.which("dart") !== null;
    if (hasDart) {
      const analyze = Bun.spawnSync(["dart", "analyze", ops], {
        cwd: tree,
        stdout: "pipe",
        stderr: "pipe",
      });
      const out = `${analyze.stdout.toString()}\n${analyze.stderr.toString()}`;
      const errors = out.split("\n").filter((line) => line.trimStart().startsWith("error - "));
      expect(errors, out).toEqual([]);
    }
  }, 60_000);
});

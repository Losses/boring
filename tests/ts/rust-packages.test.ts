import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";

test("Rust emits one module layer per Haxe package segment", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "rust-nested-package-"));
  const sourceRoot = path.join(dir, "src");
  const output = path.join(dir, "out");
  fs.mkdirSync(path.join(sourceRoot, "outer/inner"), { recursive: true });
  fs.writeFileSync(path.join(sourceRoot, "outer/inner/Probe.hx"), [
    "package outer.inner;",
    "class Probe { public static function value():Int return 7; }",
    "",
  ].join("\n"));
  try {
    const res = compileWithBrbr({
      sourceRoots: [sourceRoot],
      packages: ["outer.inner"],
      target: "rust",
      outDir: output,
      defines: ["package-shell=none"],
    });
    expect({ code: res.exitCode, stderr: res.stderr }).toEqual({ code: 0, stderr: "" });
    expect(fs.readFileSync(path.join(output, "src/lib.rs"), "utf8")).toContain("pub mod outer;");
    expect(fs.readFileSync(path.join(output, "src/outer/mod.rs"), "utf8")).toContain("pub mod inner;");
    expect(fs.readFileSync(path.join(output, "src/outer/inner/mod.rs"), "utf8")).toContain("pub mod probe;");
    expect(fs.existsSync(path.join(output, "src/outer/inner/probe.rs"))).toBe(true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}, 60_000);

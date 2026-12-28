import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";

test("Rust borrows input Bytes fields and owns allocated Bytes fields", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "rust-bytes-ownership-"));
  const sourceRoot = path.join(dir, "src");
  const output = path.join(dir, "out");
  fs.mkdirSync(path.join(sourceRoot, "fixture"), { recursive: true });
  fs.writeFileSync(path.join(sourceRoot, "fixture/Borrowed.hx"), [
    "package fixture;", "import haxe.io.Bytes;",
    "class Borrowed { final bytes:Bytes; public function new(bytes:Bytes) this.bytes = bytes; }", "",
  ].join("\n"));
  fs.writeFileSync(path.join(sourceRoot, "fixture/Owned.hx"), [
    "package fixture;", "import haxe.io.Bytes;",
    "class Owned { var bytes:Bytes; public function new() bytes = Bytes.alloc(64); }", "",
  ].join("\n"));
  fs.writeFileSync(path.join(sourceRoot, "fixture/Probe.hx"), [
    "package fixture;", "class Probe { public static function make():Owned return new Owned(); }", "",
  ].join("\n"));
  try {
    const res = compileWithBrbr({
      sourceRoots: [sourceRoot],
      packages: ["fixture"],
      target: "rust",
      outDir: output,
      defines: ["package-shell=none"],
    });
    expect({ code: res.exitCode, stderr: res.stderr }).toEqual({ code: 0, stderr: "" });
    const borrowedRs = fs.readFileSync(path.join(output, "src/fixture/borrowed.rs"), "utf8");
    expect(borrowedRs).toContain("pub(crate) bytes: Vec<u8>");
    expect(borrowedRs).toContain("pub fn new(bytes: &[u8]) -> Self");
    expect(borrowedRs).toContain("bytes: bytes.to_vec()");
    const ownedRs = fs.readFileSync(path.join(output, "src/fixture/owned.rs"), "utf8");
    expect(ownedRs).toContain("pub(crate) bytes: std::rc::Rc<std::cell::RefCell<Vec<u8>>>");
    expect(ownedRs).toContain("crate::boring_rt::bytes_alloc(64)");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}, 60_000);

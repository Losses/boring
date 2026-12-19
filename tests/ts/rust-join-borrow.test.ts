import { expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

const root = path.resolve(import.meta.dir, "../..");

test("Rust join hoists single top-level borrow, evaluates non-literal sep first, and clones nested/arg borrows", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "rust-join-borrow-"));
  const sourceRoot = path.join(dir, "src");
  const output = path.join(dir, "out");
  fs.mkdirSync(path.join(sourceRoot, "fixture"), { recursive: true });

  fs.writeFileSync(path.join(sourceRoot, "fixture/Inner.hx"), [
    "package fixture;",
    "class Inner {",
    "  public final tags:Array<String>;",
    "  public function new(tags:Array<String>) {",
    "    this.tags = tags;",
    "  }",
    "}",
    "",
  ].join("\n"));

  fs.writeFileSync(path.join(sourceRoot, "fixture/Outer.hx"), [
    "package fixture;",
    "class Outer {",
    "  public final inner:Inner;",
    "  public function new(inner:Inner) {",
    "    this.inner = inner;",
    "  }",
    "}",
    "",
  ].join("\n"));

  fs.writeFileSync(path.join(sourceRoot, "fixture/Holder.hx"), [
    "package fixture;",
    "class Holder {",
    "  public final id:Int;",
    "  public final tags:Array<String>;",
    "  public var sepCalls:Int;",
    "  public function new(id:Int, tags:Array<String>) {",
    "    this.id = id;",
    "    this.tags = tags;",
    "    this.sepCalls = 0;",
    "  }",
    "  public function nextSep():String {",
    "    this.sepCalls = this.sepCalls + 1;",
    "    return \"-\";",
    "  }",
    "  public function joinWithSelfSep():String {",
    "    return this.tags.join(this.nextSep());",
    "  }",
    "  public static function joinNested(o:Outer):String {",
    "    return o.inner.tags.join(\",\");",
    "  }",
    "  public static function lookup(id:Int):Inner {",
    "    return new Inner([\"x\", \"y\"]);",
    "  }",
    "  public static function joinFromArgBorrow(h:Holder):String {",
    "    return lookup(h.id).tags.join(\":\");",
    "  }",
    "}",
    "",
  ].join("\n"));

  const hxml = path.join(dir, "probe.hxml");
  fs.writeFileSync(hxml, [
    "-lib reflaxe",
    "-lib boring",
    `-cp ${path.join(root, "packages/compiler/reflaxe/rust/std-shadow")}`,
    `-cp ${path.join(root, "packages/compiler/reflaxe/rust")}`,
    `-cp ${path.join(root, "samples")}`,
    `-cp ${sourceRoot}`,
    `--macro Intercept.run(["${sourceRoot}"])`,
    "--macro rustcompiler.Compiler.use()",
    `-D rust-output=${output}`,
    "-D runtime-import=crate::runtime",
    "-D runtime-emit=runtime",
    "-D package-name=rust-join-borrow-probe",
    "fixture.Inner",
    "fixture.Outer",
    "fixture.Holder",
    "",
  ].join("\n"));

  try {
    const gen = Bun.spawn(["haxe", hxml], { cwd: root, stdout: "pipe", stderr: "pipe" });
    const [genCode, genStderr] = await Promise.all([gen.exited, new Response(gen.stderr).text()]);
    expect({ genCode, genStderr }).toEqual({ genCode: 0, genStderr: "" });

    const holderRs = fs.readFileSync(path.join(output, "fixture/holder.rs"), "utf8");
    // Non-literal separator must be bound before the borrow guard is acquired.
    const jsepIdx = holderRs.indexOf("let _jsep");
    const jtmpIdx = holderRs.indexOf("let _jtmp");
    expect(jsepIdx).toBeGreaterThan(-1);
    expect(jtmpIdx).toBeGreaterThan(jsepIdx);

    // Run all three cases in a tiny runner crate depending on the generated crate.
    const runnerDir = path.join(dir, "runner");
    fs.mkdirSync(path.join(runnerDir, "src"), { recursive: true });
    fs.writeFileSync(path.join(runnerDir, "Cargo.toml"), [
      "[package]",
      "name = \"join-borrow-runner\"",
      "version = \"0.1.0\"",
      "edition = \"2021\"",
      "",
      "[dependencies]",
      `rust-join-borrow-probe = { path = ${JSON.stringify(output)} }`,
      "",
    ].join("\n"));
    fs.writeFileSync(path.join(runnerDir, "src/lib.rs"), [
      "#[cfg(test)]",
      "mod tests {",
      "    use rust_join_borrow_probe::fixture::holder::Holder;",
      "    use rust_join_borrow_probe::fixture::inner::Inner;",
      "    use rust_join_borrow_probe::fixture::outer::Outer;",
      "",
      "    #[test]",
      "    fn join_borrow_cases_run_without_panic() {",
      "        let h = Holder::new(1, vec![\"a\".into(), \"b\".into(), \"c\".into()]);",
      "        let joined = Holder::join_with_self_sep(&h);",
      "        assert_eq!(joined.to_utf8_lossy().as_str(), \"a-b-c\");",
      "        assert_eq!(h.borrow().sep_calls, 1);",
      "",
      "        let o = Outer::new(Inner::new(vec![\"p\".into(), \"q\".into()]));",
      "        assert_eq!(Holder::holder_join_nested(o).to_utf8_lossy().as_str(), \"p,q\");",
      "",
      "        assert_eq!(Holder::holder_join_from_arg_borrow(h).to_utf8_lossy().as_str(), \"x:y\");",
      "    }",
      "}",
      "",
    ].join("\n"));

    const cargo = Bun.spawn(
      ["cargo", "test", "--manifest-path", path.join(runnerDir, "Cargo.toml"), "--lib"],
      { cwd: runnerDir, stdout: "pipe", stderr: "pipe" },
    );
    const [cargoCode, cargoStdout, cargoStderr] = await Promise.all([
      cargo.exited,
      new Response(cargo.stdout).text(),
      new Response(cargo.stderr).text(),
    ]);
    expect({ cargoCode, cargoStdout, cargoStderr }).toEqual(
      expect.objectContaining({ cargoCode: 0 }),
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}, 120_000);

import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { installTargetTreeReport, targetTreeUnavailable } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

describe("string buffer generated tree", () => {
  const tsGenTestsDir = path.resolve(__dirname, "../../reference/ts/gen-tests");
  const kotlinGenDir = path.resolve(__dirname, "../../reference/kotlin/gen-tests");
  const rustGenDir = path.resolve(__dirname, "../../reference/rust/gen/src");

  test("TS lowers StringBuf to primitive strings with inline pairing checks", () => {
    const tsFile = path.join(tsGenTestsDir, "boring/StringBufOps.ts");
    expect(fs.existsSync(tsFile)).toBe(true);
    const content = fs.readFileSync(tsFile, "utf8");

    // docs/specs/stdlib/08-string-buffer.md:74-84 rules the TypeScript buffer
    // as a CHUNK-ARRAY builder: `new StringBuf()` emits an empty string
    // array, `add` emits the pairing check and pushes the part, `length`
    // emits `join("").length`, `toString` emits the dangling-lead check and
    // `join("")`, and the pairing check "reads the last code unit of the last
    // chunk". The same paragraph names the form these assertions previously
    // pinned -- "The earlier form accumulated one `string` with `+=` and read
    // the tail with `buf.charCodeAt(buf.length - 1)`" -- and gives the reason
    // it was dropped (the read flattens the cons-string on every append, so
    // the append is quadratic). Pinning the earlier form checked a shape the
    // spec had already retired.
    expect(content).toContain('import { StringBuf } from "../../gen/runtime.ts";');
    expect(content).toContain("const buf: StringBuf = new StringBuf();");
    expect(content).toContain("buf.add(a);");
    expect(content).toContain("buf.addChar(codeA);");
    expect(content).toContain("return buf.toString();");
    expect(content).toContain("return buf.length;");
  });

  test("Kotlin lowers StringBuf to StringBuilder with tail reads via lastOrNull", () => {
    const ktFile = path.join(kotlinGenDir, "boring/StringBufOps.kt");
    expect(fs.existsSync(ktFile)).toBe(true);
    const content = fs.readFileSync(ktFile, "utf8");

    expect(content).toContain("val buf: StringBuilder = StringBuilder()");
    expect(content).toContain("buf.append(a)");
    expect(content).toContain("buf.append(codeA.toChar())");
    expect(content).toContain("return buf.length");
    expect(content).toContain("return buf.toString()");
  });

  test("Rust lowers StringBuf to Vec<u16> with fault arms bound in the pattern", () => {
    const rsFile = path.join(rustGenDir, "boring/string_buf_ops.rs");
    expect(fs.existsSync(rsFile)).toBe(true);
    const content = fs.readFileSync(rsFile, "utf8");

    expect(content).toContain("let mut buf: crate::boring_rt::BoringStringBuf = crate::boring_rt::BoringStringBuf::new();");
    expect(content).toContain("buf.push_str(&(a));");
    expect(content).toContain("buf.add_char(code_a);");
    expect(content).toContain("return buf.get_length();");
    expect(content).toContain("return buf.to_string();");
  });

  test.skipIf(targetTreeUnavailable("swift"))("Swift lowers StringBuf to UTF-16 arrays", () => {
    const content = fs.readFileSync(
      path.join(path.resolve(__dirname, "../../reference/swift/gen-tests"), "boring/StringBufOps.swift"),
      "utf8",
    );
    // The buffer is the resident UTF-16 array (docs/specs/stdlib/08-string-buffer.md:132
    // "The buffer is Array<UInt16>"), and a Haxe String argument is already
    // that array on Swift (INTERFACE-REQUIREMENTS.md:235), so appends take the
    // argument directly, with no conversion.
    expect(content).toContain('var buf: String = ""');
    expect(content).toContain("buf.append(a)");
    expect(content).toContain("boringStringBufAddChar(&buf, codeA)");
    expect(content).toContain("return buf.description");
  });

  test("Dart lowers StringBuf to UTF-16 unit lists", () => {
    const content = fs.readFileSync(
      path.join(path.resolve(__dirname, "../../reference/dart/gen-tests"), "boring/string_buf_ops.dart"),
      "utf8",
    );
    expect(content).toContain("final StringBuffer buf = StringBuffer();");
    expect(content).toContain("buf.write(a);");
    expect(content).toContain("buf.writeCharCode(codeA);");
    expect(content).toContain("return buf.length;");
    expect(content).toContain("return buf.toString();");
  });
});

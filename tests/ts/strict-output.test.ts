import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";

type CompileResult = { code: number; output: string; dir: string };

async function compileFixture(source: string): Promise<CompileResult> {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ts-strict-output-"));
  const sourceRoot = path.join(dir, "src");
  fs.mkdirSync(path.join(sourceRoot, "fixtures"), { recursive: true });
  fs.writeFileSync(path.join(sourceRoot, "fixtures/Probe.hx"), source);
  const result = compileWithBrbr({
    sourceRoots: [sourceRoot],
    target: "ts",
    outDir: path.join(dir, "out"),
  });
  return { code: result.exitCode, output: result.stdout + result.stderr, dir };
}

describe("strict TypeScript emitter output", () => {
  test("omitted indexOf positions drop synthesized null for strings and arrays", async () => {
    const result = await compileFixture([
      "package fixtures;",
      "class Probe {",
      "  public static function run(text:String, values:Array<Int>):Int return text.indexOf(\"x\") + values.indexOf(2);",
      "}", "",
    ].join("\n"));
    try {
      expect(result.code).toBe(0);
      const output = fs.readFileSync(path.join(result.dir, "out/fixtures/Probe.ts"), "utf8");
      expect(output).toContain('.indexOf("x")');
      expect(output).toContain("values.indexOf(2)");
      expect(output).not.toContain("indexOf(\"x\", null)");
      expect(output).not.toContain("indexOf(2, null)");
    } finally {
      fs.rmSync(result.dir, { recursive: true, force: true });
    }
    // One full haxe macro-compiler run measured at 24.5 s (baseline machine,
    // quiet window); 60_000 keeps ≥2× margin. The explicit timeout raises
    // only the harness patience for that subprocess, never the asserted
    // behavior.
  }, 60_000);

  test("single-argument substr drops its synthesized null length", async () => {
    const result = await compileFixture([
      "package fixtures;",
      "class Probe { public static function run(text:String):String return text.substr(1); }", "",
    ].join("\n"));
    try {
      expect(result.code).toBe(0);
      const output = fs.readFileSync(path.join(result.dir, "out/fixtures/Probe.ts"), "utf8");
      expect(output).toContain("text.substr(1)");
      expect(output).not.toContain("text.substr(1, null)");
    } finally {
      fs.rmSync(result.dir, { recursive: true, force: true });
    }
    // One full haxe macro-compiler run measured at 24.9 s (baseline machine,
    // quiet window); 60_000 keeps ≥2× margin. The explicit timeout raises
    // only the harness patience for that subprocess, never the asserted
    // behavior.
  }, 60_000);

  test("switch-expression cases render preceding statements before their value", async () => {
    const result = await compileFixture([
      "package fixtures;",
      "enum Choice { First; Other; }",
      "class Probe {",
      "  public static function run(value:Choice):Int return switch (value) {",
      "    case First: { var next = 1; next; }",
      "    case Other: 2;",
      "  };",
      "}", "",
    ].join("\n"));
    try {
      expect(result.code).toBe(0);
      const output = fs.readFileSync(path.join(result.dir, "out/fixtures/Probe.ts"), "utf8");
      expect(output).toContain('case "First":');
      expect(output).toMatch(/(?:const|let) next(?::\s*\w+)? = 1;[\s\S]*return next;/);
    } finally {
      fs.rmSync(result.dir, { recursive: true, force: true });
    }
    // One full haxe macro-compiler run measured at 25.0 s (baseline machine,
    // quiet window); 60_000 keeps ≥2× margin. The explicit timeout raises
    // only the harness patience for that subprocess, never the asserted
    // behavior.
  }, 60_000);

  test("empty-array and null local initializers retain declared TypeScript types", async () => {
    const result = await compileFixture([
      "package fixtures;",
      "class Probe {",
      "  public static function run(seed:Int):Int {",
      "    var values:Array<Int> = [];",
      "    var name:Null<String> = null;",
      "    values.push(seed);",
      "    return values.length + (name == null ? 0 : name.length);",
      "  }",
      "}", "",
    ].join("\n"));
    try {
      expect(result.code).toBe(0);
      const output = fs.readFileSync(path.join(result.dir, "out/fixtures/Probe.ts"), "utf8");
      expect(output).toMatch(/(?:const|let) values: number\[\] = \[\];/);
      expect(output).toMatch(/(?:const|let) name: string \| null = null;/);
    } finally {
      fs.rmSync(result.dir, { recursive: true, force: true });
    }
    // One full haxe macro-compiler run measured at 24.9 s (baseline machine,
    // quiet window); 60_000 keeps ≥2× margin. The explicit timeout raises
    // only the harness patience for that subprocess, never the asserted
    // behavior.
  }, 60_000);
});

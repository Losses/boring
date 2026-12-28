import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";
import { installTargetTreeReport, withTargetTree, type TargetId } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const root = path.resolve(__dirname, "../..");

const walk = (dir: string): string[] => fs.readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
  const full = path.join(dir, entry.name);
  return entry.isDirectory() ? walk(full) : [full];
});

describe("StringTools conversions lowering", () => {
  // The runtime StringTools resident (routed statics per feature spec 49)
  // legally references its own statics, and the ts/swift/dart/rust targets
  // legally spell consumer calls as `StringTools.<name>(` behind an import.
  // The scans below keep the original teeth: Kotlin consumers must qualify
  // through the resident module, and every tree that references the
  // resident must also emit it.
  test("kotlin trees qualify StringTools statics through the runtime resident", () => {
    for (const tree of ["reference/kotlin/gen", "reference/kotlin-f32/gen"]) {
      for (const file of walk(path.join(root, tree))) {
        if (file.includes(`runtime${path.sep}`)) continue;
        const bare = fs.readFileSync(file, "utf8").match(/(?<!runtime\.)\bStringTools\.[A-Za-z_]\w*\s*\(/gu);
        expect(bare, `${path.relative(root, file)}: bare StringTools reference outside the runtime resident`).toBeNull();
      }
    }
  });

  test("every tree referencing StringTools statics emits its runtime resident", () => {
    const residents: ReadonlyArray<{ target: TargetId; tree: string; resident: string }> = [
      { target: "ts", tree: "reference/ts/gen", resident: "runtime.ts" },
      { target: "kotlin", tree: "reference/kotlin/gen", resident: path.join("runtime", "StringTools.kt") },
      { target: "kotlin-f32", tree: "reference/kotlin-f32/gen", resident: path.join("runtime", "StringTools.kt") },
      { target: "rust", tree: "reference/rust/gen", resident: path.join("runtime", "string_tools.rs") },
      { target: "rust-f32", tree: "reference/rust-f32/gen", resident: path.join("runtime", "string_tools.rs") },
      { target: "swift", tree: "reference/swift/gen", resident: "TastHelpers.swift" },
      { target: "swift-f32", tree: "reference/swift-f32/gen", resident: "TastHelpers.swift" },
      { target: "dart", tree: "reference/dart/gen", resident: path.join("lib", "runtime.dart") },
    ];
    for (const { target, tree, resident } of residents) {
      withTargetTree(target, "stringtools-conv: every tree referencing StringTools statics emits its runtime resident", () => {
        const residentPath = path.join(root, tree, resident);
        let referenced = false;
        for (const file of walk(path.join(root, tree))) {
          if (file === residentPath) continue;
          if (/\bStringTools(?:::|\.)[A-Za-z_]\w*\s*\(/u.test(fs.readFileSync(file, "utf8"))) {
            referenced = true;
            break;
          }
        }
        if (referenced) {
          expect(fs.existsSync(residentPath), `${path.relative(root, residentPath)} missing`).toBe(true);
          expect(fs.readFileSync(residentPath, "utf8")).toContain("lpad");
        }
      });
    }
  }, 120_000);

  test("each target uses its ruled native conversion spelling", () => {
    const rows = [
      ["ts", "reference/ts/gen-tests/boring/StringConvOps.ts", [".toString(16)", ".toUpperCase()", ".padStart(", ".toLowerCase()"]],
      ["kotlin", "reference/kotlin/gen-tests/boring/StringConvOps.kt", [".toString(16)", ".uppercase()", ".padStart(", ".lowercase()"]],
      ["swift", "reference/swift/gen-tests/boring/StringConvOps.swift", ["String(UInt32(bitPattern: 10), radix: 16, uppercase: true)", ".uppercased()", "s.count <", ".lowercased()"]],
      ["dart", "reference/dart/gen-tests/boring/string_conv_ops.dart", ["StringTools.hex(", ".toLowerCase()", ".toUpperCase()"]],
      ["rust", "reference/rust/gen/src/boring/string_conv_ops.rs", ["crate::boring_rt::string_tools_hex(", ".to_lowercase()", ".to_uppercase()"]],
    ] as const;
    for (const [target, file, fragments] of rows) {
      withTargetTree(target, "stringtools-conv: each target uses its ruled native conversion spelling", () => {
        const content = fs.readFileSync(path.join(root, file), "utf8");
        for (const fragment of fragments) expect(content).toContain(fragment);
        if (target === "dart") {
          const dartRt = fs.readFileSync(path.join(root, "reference/dart/gen/lib/runtime.dart"), "utf8");
          expect(dartRt).toContain(".toRadixString(16)");
          expect(dartRt).toContain(".toUpperCase()");
          expect(dartRt).toContain(".padLeft(");
        }
        if (target === "rust") {
          const libRs = fs.readFileSync(path.join(root, "reference/rust/gen/src/lib.rs"), "utf8");
          expect(libRs).toContain("fn string_tools_hex");
          expect(libRs).toContain("{:0width$X}");
        }
      });
    }
  });

  test("negative hex arguments report the named domain error", async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "boring-string-conv-probe-"));
    try {
      const sourceRoot = path.join(dir, "samples");
      const probeDest = path.join(sourceRoot, "tests/StringConvProbes.hx");
      fs.mkdirSync(path.dirname(probeDest), { recursive: true });
      fs.copyFileSync(path.join(root, "samples/tests/StringConvProbes.hx"), probeDest);
      const result = compileWithBrbr({
        sourceRoots: [sourceRoot],
        packages: ["tests"],
        target: "ts",
        outDir: path.join(dir, "ts"),
        defines: ["runtime-import=./runtime", "runtime-emit=."],
      });
      expect(result.exitCode).not.toBe(0);
      expect(result.stdout + result.stderr).toContain("StringTools.hex accepts non-negative arguments only");
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);
});

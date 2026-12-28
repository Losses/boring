import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Regression for the module-qualified library type names of the Swift test
 * tree (SwiftType.classTypeName and SwiftType.libraryTypeName).
 *
 * With `-D swift-test-import=<module>`, the library tree compiles as that
 * module and every test-tree file imports it. A test-tree file that imports
 * Foundation on macOS also sees the CoreServices C struct `TextRange`, so a
 * bare `TextRange` in type position fails with "'TextRange' is ambiguous for
 * type lookup in this context". A test-tree file writes library class, enum
 * and anonymous-structure typedef types as `<module>.<name>`; type
 * parameters, test-tree types and the whole library tree keep bare names.
 *
 * Negative validation: with packages/compiler/reflaxe/swift/swiftcompiler/SwiftType.hx
 * taken from bb39d055 (before the qualification; now packages/brbr/src/brbr/targets/swift/SwiftType.hx), the test tree writes bare
 * `TextRange`, `Side` and `Bounds`, this test fails at the `Qual.TextRange` assertion,
 * and on macOS `swiftc -typecheck` of that tree reports "'TextRange' is
 * ambiguous for type lookup in this context".
 */
const root = `${import.meta.dir}/../..`;
const out = Bun.env.BORING_SWIFT_TEST_QUALIFICATION_OUT ?? `${root}/out/swift-test-type-qualification/test-${crypto.randomUUID()}`;
const generated = `${out}/gen`;
const generatedTests = `${out}/gen-tests`;
const moduleDir = `${out}/module`;

function swiftFiles(dir: string): string[] {
  return readdirSync(dir, { recursive: true, encoding: "utf8" })
    .filter((name) => name.endsWith(".swift"))
    .map((name) => join(dir, name))
    .sort();
}

async function run(command: string[], label: string): Promise<void> {
  const result = Bun.spawnSync(command, { cwd: root, stdout: "pipe", stderr: "pipe" });
  const stdout = result.stdout.toString();
  const stderr = result.stderr.toString();
  await Bun.write(`${out}/${label}.stdout.log`, stdout);
  await Bun.write(`${out}/${label}.stderr.log`, stderr);
  await Bun.write(`${out}/${label}.status`, `${result.exitCode ?? 1}\n`);
  expect(result.exitCode, `${label}: ${stderr || stdout}`).toBe(0);
}

test("a Swift test-tree file module-qualifies the library types it names", async () => {
  await Bun.$`mkdir -p ${moduleDir}`;

  const generate = compileWithBrbr({
    sourceRoots: [`${root}/samples`, `${root}/tests/swift-test-type-qualification`],
    packages: ["qual"],
    target: "swift",
    outDir: generated,
    defines: [
      `swift-output=${generated}`,
      `swift-test-output=${generatedTests}`,
      `compilation_units_dump=${out}/units.tsv`,
      "swift-test-runner=native",
      "swift-test-import=Qual",
      "runtime-import=@boring/runtime",
      "runtime-emit=.",
      "package-shell=none",
    ],
  });
  await Bun.write(`${out}/generate.stdout.log`, generate.stdout);
  await Bun.write(`${out}/generate.stderr.log`, generate.stderr);
  await Bun.write(`${out}/generate.status`, `${generate.exitCode}\n`);
  expect(generate.exitCode, `generate: ${generate.stderr || generate.stdout}`).toBe(0);

  // The fixture's own reach: the named types must sit in the units the test
  // relies on, or the assertions below would pass for the wrong reason.
  const units = readFileSync(`${out}/units.tsv`, "utf8");
  expect(units, "TextRange in the library tree").toContain("qual.TextRange\tmain");
  expect(units, "Side in the library tree").toContain("qual.Side\tmain");
  expect(units, "Bounds in the library tree").toContain("qual.Bounds\tmain");
  expect(units, "TextRangeProbe in the test tree").toContain("qual.TextRangeProbe\ttests");
  const testFile = readFileSync(`${generatedTests}/qual/TextRangeTest.swift`, "utf8");
  expect(testFile, "the test file imports the library module").toContain("import Qual\n");
  expect(testFile, "the test file imports Foundation").toContain("import Foundation\n");

  expect(testFile, "library class in a local type annotation").toContain("let range: Qual.TextRange");
  expect(testFile).not.toContain("let range: TextRange");
  expect(testFile, "library class in a generic return annotation").toContain("let picked: Qual.TextRange");
  expect(testFile).not.toContain("let picked: TextRange");

  const probe = readFileSync(`${generatedTests}/qual/TextRangeProbe.swift`, "utf8");
  expect(probe, "library class in a field type").toContain("public let range: Qual.TextRange");
  expect(probe, "test-tree class keeps its bare name").toContain("-> TextRangeProbe {");
  expect(probe).not.toContain("Qual.TextRangeProbe");
  expect(probe, "type parameter keeps its bare name").toContain("func first<T>(_ items: [T]) -> T {");

  const entry = readFileSync(`${generatedTests}/qual/QualEntry.swift`, "utf8");
  expect(entry, "library enum in a return type").toContain("-> Qual.Side {");
  expect(entry, "library typedef in a return type").toContain("-> Qual.Bounds {");

  for (const file of swiftFiles(generated)) {
    expect(readFileSync(file, "utf8"), `library tree file ${file}`).not.toContain("Qual.");
  }

  await run(
    [
      "swiftc", "-emit-module", "-module-name", "Qual",
      "-emit-module-path", `${moduleDir}/Qual.swiftmodule`,
      ...swiftFiles(generated),
    ],
    "library-module",
  );
  await run(
    ["swiftc", "-typecheck", "-I", moduleDir, ...swiftFiles(generatedTests)],
    "typecheck",
  );
}, 300_000);

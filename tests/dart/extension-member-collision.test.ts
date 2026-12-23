import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";

/**
 * Regression fixture for colliding extension member names (task
 * t-mwj2nzqa-mgcv).
 *
 * A Dart extension cannot overload a member, so two marked extension
 * functions over the same receiver that render one member name cannot share
 * the library's extension declaration. The first declaration (source order)
 * keeps the extension spelling; the later one stays in its declaring class,
 * whose call sites use the class-qualified static form. This case pins the
 * coexistence and needs no Dart toolchain.
 */
const root = path.resolve(__dirname, "../..");
const outRoot = "out/dart-extension-member-collision";
const tree = path.join(root, outRoot, "gen/dart");
const library = path.join(tree, "lib/pub/extension_overloads.dart");
const consumer = path.join(tree, "lib/pub/extension_overloads_consumer.dart");
const reversedLibrary = path.join(tree, "lib/pub/reversed_overloads.dart");
const reversedConsumer = path.join(tree, "lib/pub/reversed_overloads_consumer.dart");

describe("Dart extension member collision", () => {
  test("the later declaration keeps its class and the call site qualifies it", () => {
    fs.rmSync(path.join(root, outRoot), { recursive: true, force: true });
    const result = compileWithBrbr({
      sourceRoots: [
        path.join(root, "tests/fixtures/dart-extension-member-collision"),
        path.join(root, "samples"),
      ],
      packages: ["pub"],
      target: "dart",
      outDir: tree,
      defines: [
        `dart-output=${outRoot}/gen/dart`,
        `dart-test-output=${outRoot}/gen/dart-tests`,
        "dart-test-runner=native",
        "runtime-import=@boring/runtime",
        "runtime-emit=.",
      ],
    });
    expect(result.exitCode, result.stderr || result.stdout).toBe(0);

    const libraryText = fs.readFileSync(library, "utf8");
    const consumerText = fs.readFileSync(consumer, "utf8");
    // One member merged into the extension, the second kept as a class static.
    expect(libraryText).toContain("String mark() {");
    expect(libraryText).toContain("final class ExtensionOverloadsExtra {");
    expect(libraryText).toContain("static String mark(");
    // The call sites follow the two shapes.
    expect(consumerText).toContain("mode.mark()");
    expect(consumerText).toMatch(/ExtensionOverloadsExtra\.mark\(mode, ["']!["']\)/u);

    // Falsifiable direction: the same two declarations in the opposite
    // source order move the fallback to the declaration that comes second,
    // so the rule follows declaration order and nothing about the class
    // names (a name-based rule would pick Extra in both directions).
    const reversedLibraryText = fs.readFileSync(reversedLibrary, "utf8");
    const reversedConsumerText = fs.readFileSync(reversedConsumer, "utf8");
    expect(reversedLibraryText).toContain("String mark(String suffix) {");
    expect(reversedLibraryText).toContain("final class ReversedOverloads {");
    expect(reversedLibraryText).toContain("static String mark(");
    expect(reversedConsumerText).toMatch(/mode\.mark\(["']!["']\)/u);
    expect(reversedConsumerText).toContain("ReversedOverloads.mark(mode)");
    expect(reversedLibraryText).not.toContain("final class ReversedOverloadsExtra {");
  }, 120000);
});

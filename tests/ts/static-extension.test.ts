import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { installTargetTreeReport, targetTreeUnavailable } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const root = path.resolve(__dirname, "../..");

function read(relativePath: string): string {
  return fs.readFileSync(path.join(root, relativePath), "utf8");
}

describe("top-level and extension function lowering", () => {
  test("TypeScript emits static file functions and keeps the receiver first", () => {
    const fileLevel = read("reference/ts/gen/boring/FileLevelOps.ts");
    const fileConsumer = read("reference/ts/gen-tests/boring/FileLevelConsumer.ts");
    const extensions = read("reference/ts/gen/boring/ExtensionOps.ts");
    const extensionConsumer = read("reference/ts/gen-tests/boring/ExtensionConsumer.ts");

    expect(fileLevel).toContain("public static publicValue(value: number): number");
    expect(fileLevel).toContain("static privateValue(value: number): number");
    expect(fileLevel).toContain("return FileLevelOps.privateValue(value);");
    expect(fileConsumer).toContain('import { FileLevelOps } from "../../gen/boring/FileLevelOps.ts";');
    expect(fileConsumer).toContain("return FileLevelOps.publicValue(7);");

    expect(extensions).toContain("public static modeLabel(mode: ExtensionMode, suffix: string): string");
    expect(extensions).toContain("public static stringLabel(value: string, prefix: string): string");
    expect(extensions).toContain("static privateModeLabel(mode: ExtensionMode): string");
    expect(extensionConsumer).toContain('return ExtensionOps.modeLabel(ExtensionMode.Hot, "!");');
    expect(extensionConsumer).toContain('return ExtensionOps.stringLabel("core", "@");');
    expect(extensionConsumer).toContain("return ExtensionOps.modeWithPrivate(ExtensionMode.Cold);");
  });

  test("Kotlin emits static file functions and receiver-first extensions", () => {
    const fileLevel = read("reference/kotlin/gen/boring/FileLevelOps.kt");
    const fileConsumer = read("reference/kotlin/gen-tests/boring/FileLevelConsumer.kt");
    const extensions = read("reference/kotlin/gen/boring/ExtensionOps.kt");
    const extensionConsumer = read("reference/kotlin/gen-tests/boring/ExtensionConsumer.kt");

    expect(fileLevel).toContain("fun publicValue(value: Int): Int");
    expect(fileLevel).toContain("internal fun privateValue(value: Int): Int");
    expect(fileConsumer).toContain("return FileLevelOps.publicValue(7)");

    expect(extensions).toContain("fun modeLabel(mode: ExtensionMode, suffix: String): String");
    expect(extensions).toContain("fun stringLabel(value: String, prefix: String): String");
    expect(extensions).toContain("internal fun privateModeLabel(mode: ExtensionMode): String");
    expect(extensionConsumer).toContain('return ExtensionOps.modeLabel(ExtensionMode.Hot, "!")');
    expect(extensionConsumer).toContain('return ExtensionOps.stringLabel("core", "@")');
    expect(extensionConsumer).toContain("return ExtensionOps.modeWithPrivate(ExtensionMode.Cold)");
  });

  test.skipIf(targetTreeUnavailable("swift"))("Swift emits static file functions and receiver-first extensions", () => {
    const fileLevel = read("reference/swift/gen/boring/FileLevelOps.swift");
    const fileConsumer = read("reference/swift/gen-tests/boring/FileLevelConsumer.swift");
    const extensions = read("reference/swift/gen/boring/ExtensionOps.swift");
    const extensionConsumer = read("reference/swift/gen-tests/boring/ExtensionConsumer.swift");

    expect(fileLevel).toContain("public static func publicValue(_ value: Int32) -> Int32");
    expect(fileLevel).toContain("internal static func privateValue(_ value: Int32) -> Int32");
    expect(fileConsumer).toContain("return FileLevelOps.publicValue(7)");

    expect(extensions).toContain("public static func modeLabel(_ mode: ExtensionMode, _ suffix: String) -> String");
    expect(extensions).toContain("public static func stringLabel(_ value: String, _ prefix: String) -> String");
    expect(extensionConsumer).toContain('return ExtensionOps.modeLabel(ExtensionMode.Hot, "!")');
    expect(extensionConsumer).toContain('return ExtensionOps.stringLabel("core", "@")');
    expect(extensionConsumer).toContain("return ExtensionOps.modeWithPrivate(ExtensionMode.Cold)");
  });

  test("Dart emits named grouped extensions and static file functions", () => {
    const fileLevel = read("reference/dart/gen/lib/boring/file_level_ops.dart");
    const fileConsumer = read("reference/dart/gen-tests/boring/file_level_consumer.dart");
    const extensions = read("reference/dart/gen/lib/boring/extension_ops.dart");
    const extensionConsumer = read("reference/dart/gen-tests/boring/extension_consumer.dart");

    expect(fileLevel).toContain("static int publicValue(int value)");
    expect(fileConsumer).toContain("FileLevelOps.publicValue(7)");

    expect(extensions).toContain("extension ExtensionOpsExtensionModeExtension on ExtensionMode {");
    expect(extensions).toContain("String modeLabel(String suffix)");
    expect(extensions).toContain("static String stringLabel(String value, String prefix)");
    expect(extensionConsumer).toContain("import '../../gen/lib/boring/extension_ops.dart';");
    expect(extensionConsumer).toContain('return ExtensionMode.Hot.modeLabel("!");');
    expect(extensionConsumer).toContain('return ExtensionOps.stringLabel("core", "@");');
    expect(extensionConsumer).toContain("return ExtensionMode.Cold.modeWithPrivate();");
  });

  test("Rust emits free file functions and receiver-first extension methods", () => {
    const fileLevel = read("reference/rust/gen/src/boring/file_level_ops.rs");
    const fileConsumer = read("reference/rust/gen/src/boring/file_level_consumer.rs");
    const extensions = read("reference/rust/gen/src/boring/extension_ops.rs");
    const extensionConsumer = read("reference/rust/gen/src/boring/extension_consumer.rs");

    expect(fileLevel).toContain("pub fn public_value(value: i32) -> i32");
    expect(fileLevel).toContain("pub(crate) fn private_value(value: i32) -> i32");
    expect(fileLevel).not.toContain("struct FileLevelOps");
    expect(fileConsumer).toContain("return public_value(7);");
    expect(fileConsumer).not.toContain("FileLevelOps::");

    expect(extensions).toContain("pub fn mode_label(mode: ExtensionMode, suffix: &str) -> String");
    expect(extensions).toContain("pub fn string_label(value: &str, prefix: &str) -> String");
    expect(extensions).toContain("pub(crate) fn private_mode_label(mode: ExtensionMode) -> String");
    expect(extensionConsumer).toContain('return ExtensionOps::mode_label(ExtensionMode::Hot, "!");');
    expect(extensionConsumer).toContain('return ExtensionOps::string_label("core", "@");');
    expect(extensionConsumer).toContain("return ExtensionOps::mode_with_private(ExtensionMode::Cold);");
  });
});

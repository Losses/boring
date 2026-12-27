import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { compileWithBrbr } from "../support/brbr-compile";
import { installTargetTreeReport, targetTreeUnavailable } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

const repoRoot = path.resolve(__dirname, "../..");
const read = (file: string): string => fs.readFileSync(path.join(repoRoot, file), "utf8");

describe("static fields generated trees", () => {
	test("TypeScript emits mutable, container, and constant static declarations", () => {
		const content = read("reference/ts/gen/boring/StaticStateOps.ts");
		expect(content).toContain("public static current: string | null = null;");
		expect(content).toContain("static readonly sections: string[] = [];");
		expect(content).toContain("public static readonly limit: number = 4096;");
		expect(content).toContain("StaticStateOps.current = value;");
		expect(content).toContain("StaticStateOps.sections.push(section);");
	});

	test("Kotlin emits nullable var, mutableList val, and constant val", () => {
		const content = read("reference/kotlin/gen-tests/boring/StaticStateOps.kt");
		expect(content).toContain("var current: String? = null");
		expect(content).toContain("internal val sections: MutableList<String> = mutableListOf()");
		expect(content).toContain("const val limit: Int = 4096");
		expect(content).toContain("StaticStateOps.current = value");
	});

	test.skipIf(targetTreeUnavailable("swift"))("Swift keeps array statics mutable for value-semantic append", () => {
		const content = read("reference/swift/gen/boring/StaticStateOps.swift");
		// A Haxe String is Array<UInt16> on Swift
		// (docs/architecture/INTERFACE-REQUIREMENTS.md:235 "String <->
		// Array<UInt16>"), and the array static holds that element type.
		expect(content).toContain("static var current: [UInt16]? = nil");
		expect(content).toContain("private static var sections: BoringArray<[UInt16]> = BoringArray<[UInt16]>([])");
		expect(content).toContain("static let limit: Int32 = 4096");
		expect(content).toContain("StaticStateOps.current = value");
	});

	test("Dart flattens static state and applies the private underscore", () => {
		const content = read("reference/dart/gen/lib/boring/static_state_ops.dart");
		expect(content).toContain("static String? current = null;");
		expect(content).toContain("static final List<String> sections = <String>[];");
		expect(content).toContain("static const int limit = 4096;");
		expect(content).toContain("StaticStateOps.current = value;");
		expect(content).toContain("StaticStateOps.sections.add(section);");
	});

	test("Rust uses Mutex guards and the direct constant lane", () => {
		const content = read("reference/rust/gen/src/boring/static_state_ops.rs");
		expect(content).toContain("pub static STATICSTATEOPS_CURRENT: std::sync::LazyLock<std::sync::Mutex<Option<String>>> = std::sync::LazyLock::new(|| std::sync::Mutex::new(None));");
		expect(content).toContain("pub static STATICSTATEOPS_SECTIONS: std::sync::LazyLock<std::sync::Mutex<Vec<String>>> = std::sync::LazyLock::new(|| std::sync::Mutex::new(vec![]));");
		expect(content).toContain("pub const STATICSTATEOPS_LIMIT: i32 = 4096;");
		expect(content).toContain("STATICSTATEOPS_CURRENT.lock().unwrap_or_else(|e| e.into_inner())");
		expect(content).toContain("*(STATICSTATEOPS_CURRENT.lock().unwrap_or_else(|e| e.into_inner())) = __v;");
		expect(content).toContain("STATICSTATEOPS_SECTIONS.lock().unwrap_or_else(|e| e.into_inner()).push(section.clone());");
		expect(content).not.toContain("unwrap()");
		expect(content).not.toContain("expect(");
		// The sanctioned &UStr constant path builds its literal through pointer
		// casts (`as *const [u16] as *const ...UStr`); strip exactly that pattern
		// so the no-cast guard still covers every other emitted construct.
		expect(content.replace(/as \*const \[u16\] as \*const [A-Za-z_:]+| as (?:i32|usize)/g, "")).not.toContain(" as ");
	});
});

test("static initializer mutation is rejected with the sanctioned error", async () => {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "boring-static-state-probe-"));
	try {
		const sourceRoot = path.join(dir, "samples");
		const probeDest = path.join(sourceRoot, "tests/StaticStateInvalidProbe.hx");
		fs.mkdirSync(path.dirname(probeDest), { recursive: true });
		fs.copyFileSync(path.join(repoRoot, "samples/tests/StaticStateInvalidProbe.hx"), probeDest);
		const result = compileWithBrbr({
			sourceRoots: [sourceRoot],
			packages: ["tests"],
			target: "ts",
			outDir: path.join(dir, "ts"),
		});
		expect(result.exitCode).not.toBe(0);
		expect(result.stdout + result.stderr).toContain("static field initializers accept null, literal, and empty array forms only");
	} finally {
		fs.rmSync(dir, { recursive: true, force: true });
	}
}, 60_000);

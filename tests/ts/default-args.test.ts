import { describe, expect, test } from "bun:test";
import * as fs from "node:fs";
import * as path from "node:path";
import { installTargetTreeReport, targetTreeUnavailable } from "../support/target-trees";

installTargetTreeReport(import.meta.path);

describe("default argument expansion generated tree", () => {
  const tsGenTestsDir = path.resolve(__dirname, "../../reference/ts/gen-tests");
  const kotlinGenDir = path.resolve(__dirname, "../../reference/kotlin/gen-tests");
  const swiftGenDir = path.resolve(__dirname, "../../reference/swift/gen-tests");
  const dartGenDir = path.resolve(__dirname, "../../reference/dart/gen-tests");
  const rustGenDir = path.resolve(__dirname, "../../reference/rust/gen/src");

  test("TS generated tree emits full-arity calls and clean method signatures", () => {
    const tsFile = path.join(tsGenTestsDir, "boring/DefaultArgsOps.ts");
    expect(fs.existsSync(tsFile)).toBe(true);
    const content = fs.readFileSync(tsFile, "utf8");

    // Constant defaults are completed at the call site, so their parameters carry
    // no default syntax. A coalescing default keeps a null initializer and the
    // normalization stays in the body (spec 51 rules 4 and 5).
    expect(content).toContain('public static greet(name: string, prefix: string = "Hello"): string');
    expect(content).toContain("public static configure(base: number, offset: number = 10, scale: number = 2.5, flag: boolean = true): number");
    expect(content).toContain("public formatLabel(label: string | null = null, sep: string = \"-\"): string");
    expect(content).toContain("public static describeTag(tag: string, detail: string | null = null): string");
    expect(content).toContain("public static openMode(id: number, mode: Mode = { tag: \"Read\" as const }): string");
    expect(content).toContain("public static adjust(value: number, step: number = -5.0): number");
    expect(content).toContain("public static greetWithPrefix(name: string, prefix: string | null = null): string");
    expect(content).toContain("const normalized: string = prefix ?? name;");
    expect(content).toContain("public static sizeLabel(items: string[] | null = null): string");
    expect(content).toContain("public static fieldAccessSample(items: string[], count: number | null = null): number");
    expect(content).toContain("const normalized: number = count ?? items.length;");
    expect(content).toContain("public static localeSample(lang: string, fallback: string | null = null): string");
    expect(content).toContain("const normalized: string = fallback ?? (lang === \"en\" ? \"English\" : \"Other\");");
    expect(content).toContain("public static methodCallSample(text: string, normalized: string | null = null): string");
    expect(content).toContain("const value: string = normalized ?? text.toUpperCase();");
    expect(content).toContain("public static staticCallSample(value: number, clamped: number | null = null): number");
    expect(content).toContain("const result: number = clamped ?? DefaultArgsOps.clampBase(value);");
    expect(content).toContain("const normalized: SortedSetTable<number> = fallback ?? SortedSetTableBuilder.empty<number>(compareSortedInts);");
    expect(content).toContain("public static staticFieldSample(value: number, bound: number | null = null): number");
    expect(content).toContain("const normalized: number = bound ?? StaticStateOps.limit;");
    expect(content).toContain("const v: string = p ?? this.normalizationField;");
    expect(content).toContain("const w: string = q ?? loc;");
    expect(content).toContain("const w: number = q ?? this.fallbackCount;");
    expect(content).toContain("const v: number = p ?? this.fallbackCount;");


    // A coalescing default reading an earlier coalescing parameter resolves
    // through that parameter's own default in the body; omitting call sites
    // stay omitted.
    expect(content).toContain("public static chainedCoalescing(fallback: number | null = null, value: number | null = null): number");
    expect(content).toContain("const resolvedValue: number = value ?? resolvedFallback;");
    expect(content).toContain("export class ChainedPaint");
    expect(content).toContain("constructor(radius: number | null = null, followRadius: number | null = null)");
    expect(content).toContain("this.followRadius = (followRadius ?? this.radius)!;");
    expect(content).toContain("return DefaultArgsOps.chainedCoalescing();");

    // A zero-argument self-construction on a field-carrying class is a
    // constructed static initializer (spec 35), never the spec 32
    // singleton: the printed form stays the labeled record text.
    expect(content).toContain("public static readonly Default: CoalescingPreset = new CoalescingPreset();");
    expect(content).toContain("constructor(base: number | null = null, ceiling: number | null = null)");
    expect(content).toContain("this.ceiling = ceiling ?? 0.5;");
    expect(content).toContain("\"CoalescingPreset(base=\" + this.base + \", \" + \"ceiling=\" + this.ceiling + \")\"");

    // A coalescing default keeps its container expression in the body, so the
    // empty container stays expression-valued and fresh per call.
    expect(content).toContain("constructor(familyNames: string[] | null = null)");
    expect(content).toContain("public static infinityDefault(value: number | null = null): number");
    expect(content).toContain("const normalized: number = value ?? Infinity;");
    expect(content).toContain("public static mapDefault(value: Map<string, number> | null = null): Map<string, number>");
    expect(content).toContain("const normalized: Map<string, number> = value ?? new Map<string, number>();");
    expect(content).toContain("return DefaultArgsOps.infinityDefault();");
    expect(content).toContain("return DefaultArgsOps.mapDefault();");
    expect(content).not.toContain("infinityDefault(null)");
    expect(content).not.toContain("mapDefault(null)");

    // Call sites are fully expanded to full arity with compiler-inserted default constants
    expect(content).toContain('return DefaultArgsOps.greet("Ada", "Hello");');
    expect(content).toContain("return DefaultArgsOps.configure(100, 20, 1.5, true);");
    expect(content).toContain("return DefaultArgsOps.configure(100, 20, 2.5, true);");
    expect(content).toContain("return DefaultArgsOps.configure(100, 10, 2.5, true);");
    expect(content).toContain('return ops.formatLabel("item", "-");');
    expect(content).toContain("return ops.formatLabel();");
    expect(content).toContain('return DefaultArgsOps.describeTag("alpha", null);');
    // F8 (Claude review): 10-03 TsExpr cast wrap is intentional.
    expect(content).toContain("return DefaultArgsOps.openMode(1, Mode.Read);");
    expect(content).toContain("return DefaultArgsOps.adjust(20.0, -5.0);");
    expect(content).toContain("return localAdd(x, 100);");
    expect(content).toContain("return localAdd(x, 200);");
    expect(content).toContain('return greeter.say("Sam", "User");');
  });

  test("Kotlin generated tree emits native defaults and full-arity calls", () => {
    const ktFile = path.join(kotlinGenDir, "boring/DefaultArgsOps.kt");
    expect(fs.existsSync(ktFile)).toBe(true);
    const content = fs.readFileSync(ktFile, "utf8");

    // Optional parameters carry native Kotlin default initializers.
    expect(content).toContain('fun greet(name: String, prefix: String = "Hello"): String');
    expect(content).toContain("fun configure(base: Int, offset: Int = 10, scale: Double = 2.5, flag: Boolean = true): Double");
    expect(content).toContain("fun formatLabel(label: String? = null, sep: String = \"-\"): String");
    expect(content).toContain("fun describeTag(tag: String, detail: String? = null): String");
    expect(content).toContain("fun openMode(id: Int, mode: Mode = Mode.Read): String");
    expect(content).toContain("fun adjust(value: Double, step: Double = -5.0): Double");

    // Parameter-reading coalescing defaults stay native on Kotlin.
    expect(content).toContain("fun greetWithPrefix(name: String, prefix: String? = null): String");
    expect(content).toContain("fun fieldAccessSample(items: MutableList<String>, count: Int? = null): Int");
    expect(content).toContain("fun localeSample(lang: String, fallback: String? = null): String");
    expect(content).toContain("fun methodCallSample(text: String, normalized: String? = null): String");
    expect(content).toContain("fun staticCallSample(value: Int, clamped: Int? = null): Int");
    expect(content).toContain("val normalized: SortedSetTable<Int> = fallback ?: SortedSet.builder<Int>().build()");
    expect(content).toContain("fun staticFieldSample(value: Int, bound: Int? = null): Int");
    expect(content).toContain("fun binarySample(value: Int, offset: Int? = null): Int");
    expect(content).toContain("val v: String = p ?: this.normalizationField");
    expect(content).toContain("val w: String = q ?: loc");
    expect(content).toContain("val w: Int = q ?: this.fallbackCount");
    expect(content).toContain("val v: Int = p ?: this.fallbackCount");


    // A coalescing default reading an earlier coalescing parameter keeps
    // native defaults on the function and the primary constructor field.
    expect(content).toContain("fun chainedCoalescing(fallback: Double? = null, value: Double? = null): Double");
    expect(content).toContain("class ChainedPaint(radius: Double? = null, followRadius: Double? = null)");

    // The field-carrying zero-argument self-construction static lowers as
    // a companion construction initializer; the data class keeps the
    // native labeled printed form and emits no explicit member.
    expect(content).toContain("data class CoalescingPreset(val base: Double = 0.125, val ceiling: Double = 0.5)");
    expect(content).toContain("val Default: CoalescingPreset = CoalescingPreset()");

    // Kotlin receives native defaults for the sanctioned coalescing class.
    expect(content).toContain("class DefaultArgsOps(familyNames: MutableList<String>? = null)");
    expect(content).toContain("fun infinityDefault(value: Double? = null): Double");
    expect(content).toContain("fun mapDefault(value: MutableMap<String, Int>? = null): MutableMap<String, Int>");
    expect(content).toContain("return DefaultArgsOps.infinityDefault()");
    expect(content).toContain("return DefaultArgsOps.mapDefault()");

    // Call sites are fully expanded to full arity
    expect(content).toContain('return DefaultArgsOps.greet("Ada", "Hello")');
    expect(content).toContain("return DefaultArgsOps.configure(100, 20, 1.5, true)");
    expect(content).toContain("return DefaultArgsOps.configure(100, 20, 2.5, true)");
    expect(content).toContain("return DefaultArgsOps.configure(100, 10, 2.5, true)");
    expect(content).toContain('return ops.formatLabel("item", "-")');
    expect(content).toContain("return ops.formatLabel()");
    expect(content).toContain('return DefaultArgsOps.describeTag("alpha", null)');
    expect(content).toContain("return DefaultArgsOps.openMode(1, Mode.Read)");
    expect(content).toContain("return DefaultArgsOps.adjust(20.0, -5.0)");
    expect(content).toContain("return localAdd(x, 100)");
    expect(content).toContain("return localAdd(x, 200)");
    expect(content).toContain('return greeter.say("Sam", "User")');
  });

  test("Rust generated tree emits full-arity calls and clean method signatures", () => {
    const rsFile = path.join(rustGenDir, "boring/default_args_ops.rs");
    expect(fs.existsSync(rsFile)).toBe(true);
    const content = fs.readFileSync(rsFile, "utf8");

    expect(content).toContain("pub fn greet(name: &str, prefix: &str) -> String");
    expect(content).toContain("pub fn configure(base: i32, offset: i32, scale: f64, flag: bool) -> f64");
    expect(content).toContain("pub fn format_label(&self, label: &Option<String>, sep: &str) -> String");
    expect(content).toContain("pub fn describe_tag(tag: &str, detail: &Option<String>) -> String");
    expect(content).toContain("pub fn open_mode(id: i32, mode: Mode) -> String");
    expect(content).toContain("pub fn adjust(value: f64, step: f64) -> f64");

    expect(content).toContain("pub fn greet_with_prefix(name: String, prefix: Option<String>) -> String");
    expect(content).toContain("let normalized: String = match prefix { Option::Some(prefix) => prefix, _ => name };");
    expect(content).toContain("pub fn field_access_sample(items: &Vec<String>, count: Option<i32>) -> i32");
    expect(content).toContain("let normalized: i32 = match count { Option::Some(count) => count, _ => items.len() as i32 };");
    expect(content).toContain("let normalized: String = match fallback { Option::Some(fallback) => fallback, _ => if lang == \"en\" { \"English\".to_string() } else { \"Other\".to_string() } };");
    expect(content).toContain("let value: String = match normalized { Option::Some(normalized) => normalized, _ => text.to_uppercase() };");
    expect(content).toContain("let result: i32 = match clamped { Option::Some(clamped) => clamped, _ => DefaultArgsOps::clamp_base(value) };");
    expect(content).toContain("SortedSetTable::default()");
    expect(content).toContain("pub fn static_field_sample(value: i32, bound: Option<i32>) -> i32");
    expect(content).toContain("STATIC_STATE_OPS_LIMIT");
    expect(content).toContain("pub fn instance_field_normalization(&self, p: Option<String>) -> String");
    expect(content).toContain("pub fn earlier_local_normalization(&self, seed: String, q: Option<String>) -> String");
    expect(content).toContain("self.fallback_count");

    expect(content).toContain("pub fn new(family_names: Option<Vec<String>>) -> Self");
    expect(content).toContain("pub fn infinity_default(value: Option<f64>) -> f64");
    expect(content).toContain("f64::INFINITY");
    expect(content).toContain("pub fn map_default(value: Option<crate::boring_rt::BoringOrderedMap<String, i32>>) -> crate::boring_rt::BoringOrderedMap<String, i32>");
    expect(content).toContain("return DefaultArgsOps::infinity_default(None);");
    expect(content).toContain("return DefaultArgsOps::map_default(None);");

    expect(content).toContain('return DefaultArgsOps::greet("Ada", "Hello");');
    expect(content).toContain("return DefaultArgsOps::configure(100, 20, 1.5f64, true);");
    expect(content).toContain("return DefaultArgsOps::configure(100, 20, 2.5f64, true);");
    expect(content).toContain("return DefaultArgsOps::configure(100, 10, 2.5f64, true);");
    expect(content).toContain('return ops.format_label(&Some("item".to_string()), "-");');
    expect(content).toContain('return ops.format_label(&None, "-");');
    expect(content).toContain('return DefaultArgsOps::describe_tag("alpha", &Some("extra".to_string()));');
    expect(content).toContain("return DefaultArgsOps::open_mode(1, Mode::Read);");
    expect(content).toContain("return DefaultArgsOps::adjust(20.0f64, -5.0f64);");
    expect(content).toContain('return greeter.borrow().say("Sam", "User");');

    expect(content).toContain("pub fn chained_coalescing(fallback: Option<f64>, value: Option<f64>) -> f64");
    expect(content).toContain("pub static COALESCING_PRESET_DEFAULT: std::sync::LazyLock<CoalescingPreset> = std::sync::LazyLock::new(|| CoalescingPreset::new(None, None));");
    expect(content).not.toContain('return "CoalescingPreset".to_string();');
  });

  test.skipIf(targetTreeUnavailable("swift"))("Swift generated tree lowers parameter-reading coalescing defaults in the body", () => {
    const swiftFile = path.join(swiftGenDir, "boring/DefaultArgsOps.swift");
    expect(fs.existsSync(swiftFile)).toBe(true);
    const content = fs.readFileSync(swiftFile, "utf8");

    expect(content).toContain("public init(_ familyNames: [String]? = nil)");
    expect(content).toContain("public static func adjust(_ value: Double, _ step: Double = -5.0) -> Double");
    expect(content).toContain("public static func infinityDefault(_ value: Double? = nil) -> Double");
    expect(content).toContain("public static func mapDefault(_ value: Dictionary<String, Int32>? = nil) -> Dictionary<String, Int32>");
    expect(content).toContain("return DefaultArgsOps.infinityDefault()");
    expect(content).toContain("return DefaultArgsOps.mapDefault()");
    expect(content).toContain("public static func greetWithPrefix(_ name: String, _ prefix: String? = nil) -> String");
    expect(content).toContain("let normalized: String = prefix ?? name");
    expect(content).toContain("public static func fieldAccessSample(_ items: [String], _ count: Int32? = nil) -> Int32");
    expect(content).toContain("let normalized: Int32 = count ?? Int32(items.count)");
    expect(content).toContain("public static func localeSample(_ lang: String, _ fallback: String? = nil) -> String");
    expect(content).toContain('let normalized: String = fallback ?? (lang == "en" ? "English" : "Other")');
    expect(content).toContain("let value: String = normalized ?? text.uppercased()");
    expect(content).toContain("let result: Int32 = clamped ?? DefaultArgsOps.clampBase(value)");
    expect(content).toContain("fallback ?? SortedSet.builder().build()");
    expect(content).toContain("public static func staticFieldSample(_ value: Int32, _ bound: Int32? = nil) -> Int32");
    expect(content).toContain("let result: Int32 = offset ?? boringAdd(value, 1)");
    expect(content).toContain("public func instanceFieldNormalization(_ p: String? = nil) -> String");
    expect(content).toContain("public func earlierLocalNormalization(_ seed: String, _ q: String? = nil) -> String");
    expect(content).toContain("let v: String = p ?? self.normalizationField");
    expect(content).toContain("let w: String = q ?? loc");

    expect(content).toContain("public static func chainedCoalescing(_ fallback: Double? = nil, _ value: Double? = nil) -> Double");
    expect(content).toContain("let resolvedValue: Double = value ?? resolvedFallback");
    expect(content).toContain("public init(_ radius: Double? = nil, _ followRadius: Double? = nil)");
    expect(content).toContain("self.followRadius = followRadius ?? self.radius");

    expect(content).toContain("public static let Default: CoalescingPreset = CoalescingPreset()");
    expect(content).toContain('return "CoalescingPreset(" + "base="');
    expect(content).not.toContain('return "CoalescingPreset"');
  });

  test("Dart generated tree normalizes coalescing defaults in the body", () => {
    const dartFile = path.join(dartGenDir, "boring/default_args_ops.dart");
    expect(fs.existsSync(dartFile)).toBe(true);
    const content = fs.readFileSync(dartFile, "utf8");

    expect(content).toContain("DefaultArgsOps([List<String>? familyNames])");
    expect(content).toContain("this.familyNames = familyNames == null ? <String>[] : familyNames;");
    expect(content).toContain("static double infinityDefault([double? value])");
    expect(content).toContain("final double normalized = value == null ? double.infinity : value;");
    expect(content).toContain("static Map<String, int> mapDefault([Map<String, int>? value])");
    expect(content).toContain("final normalized = value == null ? Map<String, int>() : value;");
    expect(content).toContain("return DefaultArgsOps.infinityDefault()");
    expect(content).toContain("return DefaultArgsOps.mapDefault()");
    expect(content).toContain("static String greetWithPrefix(String name, [String? prefix])");
    expect(content).toContain("final String normalized = prefix == null ? name : prefix;");
    expect(content).toContain("static int fieldAccessSample(List<String> items, [int? count])");
    expect(content).toContain("final int normalized = count == null ? items.length : count;");
    expect(content).toContain("static String localeSample(String lang, [String? fallback])");
    expect(content).toContain("final String normalized = fallback == null ? lang == \"en\" ? \"English\" : \"Other\" : fallback;");
    expect(content).toContain("final String value = normalized == null ? text.toUpperCase() : normalized;");
    expect(content).toContain("final int result = clamped == null ? DefaultArgsOps.clampBase(value) : clamped;");
    expect(content).toContain("SortedSet.builder<int>().build()");
    expect(content).toContain("static int staticFieldSample(int value, [int? bound])");
    expect(content).toContain("StaticStateOps.limit");
    expect(content).toContain("final int result = offset == null ? value + 1 : offset;");
    expect(content).toContain("final String v = p == null ? this.normalizationField : p;");
    expect(content).toContain("final String w = q == null ? loc : q;");
    expect(content).toContain("final int v = p == null ? this.fallbackCount : p;");
    expect(content).toContain("final int w = q == null ? this.fallbackCount : q;");

    expect(content).toContain("final double? resolvedValue = value == null ? fallback : value;");
    expect(content).toContain("this.followRadius = followRadius == null ? radius : followRadius;");

    // The field-carrying preset constructs with omitted nullable
    // parameters and prints the labeled record text, never the bare name.
    expect(content).toContain("static final CoalescingPreset Default = CoalescingPreset();");
    expect(content).toContain("CoalescingPreset([double? base_, double? ceiling])");
    expect(content).not.toContain('return "CoalescingPreset"');
  });
});

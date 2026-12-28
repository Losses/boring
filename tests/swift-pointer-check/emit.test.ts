import { expect, test } from "bun:test";
import { compileWithBrbr } from "../support/brbr-compile";

// The generation half of block A. The macOS run.sh proves the emitted text
// compiles and runs; this test pins the shapes on every platform and drives
// the A6 negative case (an out parameter must be an addressable local).

const root = `${import.meta.dir}/../..`;
const out = Bun.env.BORING_SWIFT_POINTER_OUT ?? `${root}/out/swift-pointer-check/test-${crypto.randomUUID()}`;

function compilePtr(outDir: string, testOutDir: string, excludes?: string[]) {
  return compileWithBrbr({
    sourceRoots: [`${root}/samples`, `${root}/tests/swift-pointer-check`],
    packages: ["ptr"],
    excludes,
    target: "swift",
    outDir,
    defines: [
      `swift-output=${outDir}`,
      `swift-test-output=${testOutDir}`,
      "runtime-import=@boring/runtime",
      "runtime-emit=.",
      "package-shell=none",
    ],
  });
}

test("A1/A2 emit C pointer, out-parameter and buffer shapes", async () => {
  const existing = Bun.spawnSync(["test", "-e", out], { cwd: root });
  expect(existing.exitCode, `focused output directory already exists: ${out}`).toBe(1);
  Bun.spawnSync(["mkdir", "-p", out]);

  const generate = compilePtr(`${out}/gen`, `${out}/tests`, ["OutNegative"]);
  expect(generate.exitCode, generate.stderr || generate.stdout).toBe(0);

  const source = await Bun.file(`${out}/gen/ptr/OutFixture.swift`).text();
  // T* out parameter: the wrapper field is the addressable storage.
  expect(source).toContain("let ascent: Out<CGFloat> = Out<CGFloat>(0.0)");
  expect(source).toContain("CTLineGetTypographicBounds(line, &ascent.value, &descent.value, &leading.value)");
  expect(source).toContain("CTLineGetTypographicBounds(line, nil, nil, nil)");
  // T** out parameter: the same wrapper, with an optional raw pointer field.
  expect(source).toContain("let values: Out<UnsafeRawPointer?> = Out<UnsafeRawPointer?>(nil)");
  expect(source).toContain("CFArrayGetValues(runs, CFRangeMake(Int(0), Int(1)), &values.value)");
  expect(source).toContain("Unmanaged<CTRun>.fromOpaque(values.value!).takeUnretainedValue()");
  // Temporary C buffers: pointer allocation, direct pointer argument, subscript read.
  expect(source).toContain("UnsafeMutablePointer<CGGlyph>.allocate(capacity: Int(glyphCount))");
  expect(source).toContain("UnsafeMutablePointer<CGPoint>.allocate(capacity: Int(glyphCount))");
  expect(source).toContain("CTRunGetGlyphs(run, CFRangeMake(Int(0), Int(0)), glyphs)");
  expect(source).toContain("glyphs[Int(0)]");
  expect(source).toContain("glyphs.deinitialize(count: Int(glyphCount)); glyphs.deallocate()");
  // A3: a C string out buffer, compared as UTF-8 bytes.
  expect(source).toContain("CFStringGetCString(String(decoding: Array(\"Helvetica\".utf16), as: UTF16.self) as CFString, cbuf");
  expect(source).toContain("Int32(cbuf[Int(i)])");
  // A4: a CGRect array written by the C API, then read through fields.
  expect(source).toContain("UnsafeMutablePointer<CGRect>.allocate(capacity: Int(n))");
  expect(source).toContain("CTFontGetBoundingRectsForGlyphs(font, CTFontOrientation.horizontal, hglyphs, rects, Int(n))");
  expect(source).toContain("let w: Double = rect.size.width * 1.0");
  // A5: a labeled Swift initializer plus the drawing call.
  expect(source).toContain("CGContext(data: pixels, width: Int(width), height: Int(height), bitsPerComponent: Int(8), bytesPerRow: Int(boringMul(width, 4)), space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))");
  expect(source).toContain("CTFontDrawGlyphs(font, hglyphs, drawPositions, Int(n), ctx)");
  expect(source).toContain("pixels[Int(i)]");
});

test("A6 rejects an out parameter that is not an addressable local", () => {
  const result = compilePtr(`${out}/negative`, `${out}/negative-tests`);
  const text = result.stderr + result.stdout;
  expect(result.exitCode, "the negative fixture must fail generation").not.toBe(0);
  expect(text).toContain("an out parameter needs a plain local or field");
});

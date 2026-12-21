// Cross-language vector verification for the generated Swift tree: the
// committed roundtrip binaries must decode to the same records the other
// targets verify, and re-encoding must reproduce the committed bytes
// exactly (binary spec 05). This toolchain carries no Foundation module,
// so file reading goes through SystemPackage's FileDescriptor, which
// compiles on Linux, macOS, and the Windows MSVC toolchain alike.

import SystemPackage
import Codec

var failures: Int = 0

func check(_ condition: Bool, _ name: String) {
    if condition {
        print("pass: \(name)")
    } else {
        print("FAIL: \(name)")
        failures += 1
    }
}

func readBytes(_ path: String) -> [UInt8] {
    guard let handle = try? FileDescriptor.open(FilePath(path), .readOnly) else {
        return []
    }
    defer {
        try? handle.close()
    }
    var buffer = [UInt8]()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while let got = try? chunk.withUnsafeMutableBytes({ try handle.read(into: $0) }), got > 0 {
        buffer.append(contentsOf: chunk[0..<got])
    }
    return buffer
}

func expectedRecords() -> ReadOnlyArray<GlyphMetrics> {
    return ReadOnlyArray(BoringArray<GlyphMetrics>([
        GlyphMetrics(codePoint: 65, advanceEm: 0.5, bounds: BoundsEm(xMin: 0.03125, yMin: -0.21875, xMax: 0.46875, yMax: 0.03125)),
        GlyphMetrics(codePoint: 19969, advanceEm: 1.0, bounds: BoundsEm(xMin: 0.03125, yMin: -0.875, xMax: 0.96875, yMax: 0.03125)),
        GlyphMetrics(codePoint: 65292, advanceEm: 0.5, bounds: BoundsEm(xMin: 0.03125, yMin: -0.21875, xMax: 0.46875, yMax: 0.03125)),
        GlyphMetrics(codePoint: 65311, advanceEm: 0.75, bounds: BoundsEm(xMin: 0.0625, yMin: -0.15625, xMax: 0.6875, yMax: 0.0625)),
    ]))
}

let records = expectedRecords()
let widths: [(FloatWidth, String)] = [
    (FloatWidth.f64, "tests/vectors/roundtrip.bin"),
    (FloatWidth.f32, "tests/vectors/roundtrip-f32.bin"),
    (FloatWidth.f16, "tests/vectors/roundtrip-f16.bin"),
]

for (width, path) in widths {
    let committed = readBytes(path)
    check(committed.count > 0, "\(path) loads")

    var decoded: ReadOnlyArray<GlyphMetrics>? = nil
    var decodeFailure: String? = nil
    do {
        decoded = try VectorCodec.decode(committed)
    } catch {
        decodeFailure = "\(error)"
    }
    check(decodeFailure == nil && decoded == records, "\(path) decodes to the shared records")

    if decoded != nil {
        let reencoded = VectorCodec.encode(records, width)
        check(reencoded == committed, "re-encoding \(path) reproduces the committed bytes")
    }
}

// A magic outside the table refuses the block; the reader never guesses a
// layout (binary spec 05).
var badMagic = readBytes("tests/vectors/roundtrip.bin")
badMagic[3] = UInt8(ascii: "4")
var badMagicRejected = false
do {
    _ = try VectorCodec.decode(badMagic)
} catch {
    badMagicRejected = true
}
check(badMagicRejected, "an unknown magic rejects the block")

// std.Result<T, E> zero-allocation lowering verification (Task B6)
func rbStr(_ units: [UInt16]) -> String {
    return String(decoding: units, as: UTF16.self)
}
let rbVal: Int32 = try! ResultBasics.validatePositive(5)
check(rbVal == 5, "ResultBasics.validatePositive(5) returns raw Int32 5")
check(rbStr(ResultBasics.describeLeafResult(BoringResult.ok(5))) == "ok:5", "ResultBasics.describeLeafResult(ok:5)")
check(rbStr(ResultBasics.describeLeafResult(BoringResult.err(LeafError.negativeInput(value: -3)))) == "neg:-3", "ResultBasics.describeLeafResult(neg:-3)")
check(rbStr(ResultBasics.describeLeafResult(BoringResult.err(LeafError.tooLarge(value: 200)))) == "big:200", "ResultBasics.describeLeafResult(big:200)")

// Same-domain propagation (propagate)
check((try! ResultBasics.doublePositive(7)) == 14, "ResultBasics.doublePositive(7) == 14")
check((try! ResultBasics.chainSameDomain(7)) == 15, "ResultBasics.chainSameDomain(7) == 15")
check((try! ResultBasics.sumNested(3, 4)) == 11, "ResultBasics.sumNested(3, 4) == 11")

// Cross-domain propagation (propagateWith): static fn, closure, enum ctor
check((try! ResultBasics.outerPipeline(5)) == 110, "ResultBasics.outerPipeline(5) == 110")
check((try! ResultBasics.outerPipelineClosure(5)) == 110, "ResultBasics.outerPipelineClosure(5) == 110")
check((try! ResultBasics.outerPipelineCtor(5)) == 110, "ResultBasics.outerPipelineCtor(5) == 110")

// Error origin, trail, and stack toggle
setBoringCaptureStack(false)
check(!getBoringCaptureStack(), "boringCaptureStack starts false")
do {
    _ = try ResultBasics.outerPipeline(-2)
    check(false, "ResultBasics.outerPipeline(-2) should throw")
} catch let ex as BoringThrownErr {
    check(ex.origin.hasPrefix("ResultBasics.hx:"), "BoringThrownErr.origin recorded (\(ex.origin))")
    check(ex.trail.count >= 1, "BoringThrownErr.trail recorded (\(ex.trail))")
    check(ex.stack == nil, "BoringThrownErr.stack is nil when capture disabled")
    if case let OuterError.leaf(LeafError.negativeInput(value)) = ex.payload {
        check(value == -2, "BoringThrownErr.payload carries wrapped OuterError.leaf(negativeInput(-2))")
    } else {
        check(false, "BoringThrownErr.payload unexpected: \(ex.payload)")
    }
} catch {
    check(false, "ResultBasics.outerPipeline(-2) threw non-BoringThrownErr: \(error)")
}

setBoringCaptureStack(true)
check(getBoringCaptureStack(), "boringCaptureStack toggles true")
do {
    _ = try ResultBasics.validatePositive(-9)
    check(false, "ResultBasics.validatePositive(-9) should throw")
} catch let ex as BoringThrownErr {
    check(ex.origin.hasPrefix("ResultBasics.hx:"), "stack-enabled throw keeps origin")
} catch {
    check(false, "ResultBasics.validatePositive(-9) threw unexpected: \(error)")
}
setBoringCaptureStack(false)
check(!getBoringCaptureStack(), "boringCaptureStack reset to false")

// Zero error
check(rbStr(ResultBasics.describeOuterResult(boringCapture { return try ResultBasics.outerPipeline(0) })) == "zero", "ResultBasics.outerPipeline(0) -> zero")

// Single-evaluation propagate side effect
let evalOk = ResultBasics.countEvalTry_(4)
check(evalOk.count == 1 && rbStr(ResultBasics.describeLeafResult(evalOk.result)) == "ok:5", "ResultBasics.countEvalTry_(4) evaluates once")
let evalErr = ResultBasics.countEvalTry_(-1)
check(evalErr.count == 1 && rbStr(ResultBasics.describeLeafResult(evalErr.result)) == "neg:-1", "ResultBasics.countEvalTry_(-1) evaluates once")

// Escaping / stored Result
let batch = ResultBasics.collectBatch(BoringArray<Int32>([3, -4, 150]))
check(batch.count == 3, "ResultBasics.collectBatch count == 3")
check(rbStr(ResultBasics.describeLeafResult(batch[0])) == "ok:3", "ResultBasics.collectBatch[0] == ok:3")
check(rbStr(ResultBasics.describeLeafResult(batch[1])) == "neg:-4", "ResultBasics.collectBatch[1] == neg:-4")
check(rbStr(ResultBasics.describeLeafResult(batch[2])) == "big:150", "ResultBasics.collectBatch[2] == big:150")

check(ResultBasics.localStoredResult(12) == 12, "ResultBasics.localStoredResult(12) == 12")
check(ResultBasics.localStoredResult(-5) == -1, "ResultBasics.localStoredResult(-5) == -1")
check(ResultBasics.localStoredResult(200) == -2, "ResultBasics.localStoredResult(200) == -2")

if failures > 0 {
    print("\(failures) check(s) failed")
    fatalError("\(failures) vector check(s) failed")
}
print("all vector checks passed")

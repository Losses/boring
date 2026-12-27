// Cross-language vector verification for the generated Swift f32 tree (feature spec 23): the
// committed roundtrip binaries must decode to the same records the other
// targets verify, and re-encoding must reproduce the committed bytes
// exactly (binary spec 05). This toolchain carries no Foundation module,
// so file reading goes through SystemPackage's FileDescriptor, which
// compiles on Linux, macOS, and the Windows MSVC toolchain alike.

import SystemPackage
import CodecF32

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

func expectedRecords() -> [GlyphMetrics] {
    return [
        GlyphMetrics(codePoint: 65, advanceEm: 0.5, bounds: BoundsEm(xMin: 0.03125, yMin: -0.21875, xMax: 0.46875, yMax: 0.03125)),
        GlyphMetrics(codePoint: 19969, advanceEm: 1.0, bounds: BoundsEm(xMin: 0.03125, yMin: -0.875, xMax: 0.96875, yMax: 0.03125)),
        GlyphMetrics(codePoint: 65292, advanceEm: 0.5, bounds: BoundsEm(xMin: 0.03125, yMin: -0.21875, xMax: 0.46875, yMax: 0.03125)),
        GlyphMetrics(codePoint: 65311, advanceEm: 0.75, bounds: BoundsEm(xMin: 0.0625, yMin: -0.15625, xMax: 0.6875, yMax: 0.0625)),
    ]
}

let records = expectedRecords()
let widths: [(FloatWidth, String)] = [
    (FloatWidth.F64, "tests/vectors/roundtrip.bin"),
    (FloatWidth.F32, "tests/vectors/roundtrip-f32.bin"),
    (FloatWidth.F16, "tests/vectors/roundtrip-f16.bin"),
]

for (width, path) in widths {
    let committed = readBytes(path)
    check(committed.count > 0, "\(path) loads")

    let decodedResult = VectorCodec.decode(committed)
    var decodedOk = false
    switch decodedResult {
    case .success(let decoded):
        decodedOk = (decoded == records)
        check(decodedOk, "\(path) decodes to the shared records")
        let reencoded = VectorCodec.encode(records, width)
        check(reencoded == committed, "re-encoding \(path) reproduces the committed bytes")
    case .failure(let err):
        check(false, "\(path) decode failed: \(err)")
    }
}

// A magic outside the table refuses the block; the reader never guesses a
// layout (binary spec 05).
var badMagic = readBytes("tests/vectors/roundtrip.bin")
badMagic[3] = UInt8(ascii: "4")
var badMagicRejected = false
if case .failure = VectorCodec.decode(badMagic) {
    badMagicRejected = true
}
check(badMagicRejected, "an unknown magic rejects the block")

// std.Result<T, E> lowering verification
if case .success(let v) = ResultBasics.validatePositive(5) {
    check(v == 5, "ResultBasics.validatePositive(5) returns .success(5)")
} else {
    check(false, "ResultBasics.validatePositive(5) returns .success(5)")
}
check(ResultBasics.describeLeafResult(.success(5)) == "ok:5", "ResultBasics.describeLeafResult(ok:5)")
check(ResultBasics.describeLeafResult(.failure(LeafError.NegativeInput(-3))) == "neg:-3", "ResultBasics.describeLeafResult(neg:-3)")
check(ResultBasics.describeLeafResult(.failure(LeafError.TooLarge(200))) == "big:200", "ResultBasics.describeLeafResult(big:200)")

// Same-domain propagation (propagate)
if case .success(let v) = ResultBasics.doublePositive(7) {
    check(v == 14, "ResultBasics.doublePositive(7) == .success(14)")
} else {
    check(false, "ResultBasics.doublePositive(7) == .success(14)")
}
if case .success(let v) = ResultBasics.chainSameDomain(7) {
    check(v == 15, "ResultBasics.chainSameDomain(7) == .success(15)")
} else {
    check(false, "ResultBasics.chainSameDomain(7) == .success(15)")
}
if case .success(let v) = ResultBasics.sumNested(3, 4) {
    check(v == 11, "ResultBasics.sumNested(3, 4) == .success(11)")
} else {
    check(false, "ResultBasics.sumNested(3, 4) == .success(11)")
}

// Cross-domain propagation (propagateWith): static fn, closure, enum ctor
if case .success(let v) = ResultBasics.outerPipeline(5) {
    check(v == 110, "ResultBasics.outerPipeline(5) == .success(110)")
} else {
    check(false, "ResultBasics.outerPipeline(5) == .success(110)")
}
if case .success(let v) = ResultBasics.outerPipelineClosure(5) {
    check(v == 110, "ResultBasics.outerPipelineClosure(5) == .success(110)")
} else {
    check(false, "ResultBasics.outerPipelineClosure(5) == .success(110)")
}
if case .success(let v) = ResultBasics.outerPipelineCtor(5) {
    check(v == 110, "ResultBasics.outerPipelineCtor(5) == .success(110)")
} else {
    check(false, "ResultBasics.outerPipelineCtor(5) == .success(110)")
}

// Error propagation checks
if case .failure(let err) = ResultBasics.outerPipeline(-2) {
    if case let OuterError.Leaf(LeafError.NegativeInput(value)) = err {
        check(value == -2, "ResultBasics.outerPipeline(-2) carries wrapped OuterError.Leaf(NegativeInput(-2))")
    } else {
        check(false, "ResultBasics.outerPipeline(-2) unexpected error: \(err)")
    }
} else {
    check(false, "ResultBasics.outerPipeline(-2) should fail")
}

if case .failure(let err) = ResultBasics.validatePositive(-9) {
    if case let LeafError.NegativeInput(value) = err {
        check(value == -9, "ResultBasics.validatePositive(-9) returns NegativeInput(-9)")
    } else {
        check(false, "ResultBasics.validatePositive(-9) unexpected error: \(err)")
    }
} else {
    check(false, "ResultBasics.validatePositive(-9) should fail")
}

// Zero error
check(ResultBasics.describeOuterResult(ResultBasics.outerPipeline(0)) == "zero", "ResultBasics.outerPipeline(0) -> zero")

// Single-evaluation propagate side effect
let evalOk = ResultBasics.countEvalTry_(4)
check(evalOk.count == 1 && ResultBasics.describeLeafResult(evalOk.result) == "ok:5", "ResultBasics.countEvalTry_(4) evaluates once")
let evalErr = ResultBasics.countEvalTry_(-1)
check(evalErr.count == 1 && ResultBasics.describeLeafResult(evalErr.result) == "neg:-1", "ResultBasics.countEvalTry_(-1) evaluates once")

// Escaping / stored Result
let batch = ResultBasics.collectBatch([3, -4, 150])
check(batch.count == 3, "ResultBasics.collectBatch count == 3")
check(ResultBasics.describeLeafResult(batch[0]) == "ok:3", "ResultBasics.collectBatch[0] == ok:3")
check(ResultBasics.describeLeafResult(batch[1]) == "neg:-4", "ResultBasics.collectBatch[1] == neg:-4")
check(ResultBasics.describeLeafResult(batch[2]) == "big:150", "ResultBasics.collectBatch[2] == big:150")

check(ResultBasics.localStoredResult(12) == 12, "ResultBasics.localStoredResult(12) == 12")
check(ResultBasics.localStoredResult(-5) == -1, "ResultBasics.localStoredResult(-5) == -1")
check(ResultBasics.localStoredResult(200) == -2, "ResultBasics.localStoredResult(200) == -2")

if failures > 0 {
    print("\(failures) check(s) failed")
    fatalError("\(failures) vector check(s) failed")
}
print("all vector checks passed")

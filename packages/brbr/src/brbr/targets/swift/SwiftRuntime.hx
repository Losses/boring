package brbr.targets.swift;

/**
 * Source of the runtime module emitted next to the generated Swift files.
 * It hosts what the translatable subset cannot express inline:
 * the Int64 bit representation (stdlib/05), the Haxe array container
 * declarations in ARRAY_SOURCE, the growable byte sink behind
 * haxe.io.BytesBuffer (stdlib/02), the exception base class of features/06,
 * and the unit-order string comparison required by docs/specs/features/07.
 *
 * Pure Boring migration of `legacy Swift compiler/SwiftRuntime.hx`.
 */
class SwiftRuntime {
	public static final SOURCE = '#if canImport(Foundation)
import Foundation
#endif

/// Addressable storage wrapper for C out-parameters (`swift.Out<T>`).
public final class Out<T> {
    public var value: T
    public init(_ value: T) {
        self.value = value
    }
}

/// The two 32-bit halves of a binary64 value (stdlib/05).
public struct Int64Halves {
    public let high: Int32
    public let low: Int32
}

public func doubleToI64(_ value: Double) -> Int64Halves {
    let bits = value.bitPattern
    return Int64Halves(
        high: Int32(bitPattern: UInt32(truncatingIfNeeded: bits >> 32)),
        low: Int32(bitPattern: UInt32(truncatingIfNeeded: bits)))
}

public func i64ToDouble(_ low: Int32, _ high: Int32) -> Double {
    let highWord = UInt64(UInt32(bitPattern: high))
    let lowWord = UInt64(UInt32(bitPattern: low))
    return Double(bitPattern: (highWord << 32) | lowWord)
}

public func i64ToF32(_ low: Int32, _ high: Int32) -> Float {
    return Float(i64ToDouble(low, high))
}

public func f32ToI64(_ value: Float) -> Int64Halves {
    return doubleToI64(Double(value))
}

public func floatToI32(_ value: Double) -> Int32 {
    return Int32(bitPattern: Float(value).bitPattern)
}

public func i32ToFloat(_ bits: Int32) -> Double {
    return Double(Float(bitPattern: UInt32(bitPattern: bits)))
}

public func floatToI32F32(_ value: Float) -> Int32 {
    return Int32(bitPattern: value.bitPattern)
}

public func i32ToFloatF32(_ bits: Int32) -> Float {
    return Float(bitPattern: UInt32(bitPattern: bits))
}

/// The growable byte sink behind haxe.io.BytesBuffer (stdlib/02).
public final class BytesBuffer {
    private var bytes: [UInt8] = []

    public init() {
    }

    public func addByte(_ byte: Int32) -> Void {
        bytes.append(UInt8(bitPattern: Int8(truncatingIfNeeded: byte)))
    }

    public func add(_ bytes: [UInt8]) -> Void {
        self.bytes.append(contentsOf: bytes)
    }

    public func getBytes() -> [UInt8] {
        return bytes
    }
}

/// Pure-Swift SHA-256 (FIPS 180-4) behind haxe.crypto.Sha256.make.
public func boringSha256(_ input: [UInt8]) -> [UInt8] {
    let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]
    var h0: UInt32 = 0x6a09e667
    var h1: UInt32 = 0xbb67ae85
    var h2: UInt32 = 0x3c6ef372
    var h3: UInt32 = 0xa54ff53a
    var h4: UInt32 = 0x510e527f
    var h5: UInt32 = 0x9b05688c
    var h6: UInt32 = 0x1f83d9ab
    var h7: UInt32 = 0x5be0cd19
    var msg = input
    let bitLen = UInt64(msg.count) * 8
    msg.append(0x80)
    while (msg.count % 64) != 56 {
        msg.append(0)
    }
    for shift in stride(from: 56, through: 0, by: -8) {
        msg.append(UInt8((bitLen >> UInt64(shift)) & 0xff))
    }
    func ror(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
    var w = [UInt32](repeating: 0, count: 64)
    var chunk = 0
    while chunk < msg.count {
        for i in 0..<16 {
            let j = chunk + i * 4
            w[i] = (UInt32(msg[j]) << 24) | (UInt32(msg[j + 1]) << 16) | (UInt32(msg[j + 2]) << 8) | UInt32(msg[j + 3])
        }
        for i in 16..<64 {
            let s0 = ror(w[i - 15], 7) ^ ror(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = ror(w[i - 2], 17) ^ ror(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7
        for i in 0..<64 {
            let s1 = ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)
            let ch = (e & f) ^ ((~e) & g)
            let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
            let s0 = ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = s0 &+ maj
            h = g; g = f; f = e; e = d &+ temp1; d = c; c = b; b = a; a = temp1 &+ temp2
        }
        h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d
        h4 = h4 &+ e; h5 = h5 &+ f; h6 = h6 &+ g; h7 = h7 &+ h
        chunk += 64
    }
    var out = [UInt8]()
    out.reserveCapacity(32)
    for hv in [h0, h1, h2, h3, h4, h5, h6, h7] {
        out.append(UInt8((hv >> 24) & 0xff))
        out.append(UInt8((hv >> 16) & 0xff))
        out.append(UInt8((hv >> 8) & 0xff))
        out.append(UInt8(hv & 0xff))
    }
    return out
}

/// Base class of the exception classes features/06 lowers.
open class BoringException: Error, @unchecked Sendable {
    public let message: String
    public let cause: BoringException?

    public init(message: String, cause: BoringException? = nil) {
        self.message = message
        self.cause = cause
    }

    public init(_ message: String, cause: BoringException? = nil) {
        self.message = message
        self.cause = cause
    }

    public init(_ message: [UInt16], cause: BoringException? = nil) {
        self.message = String(decoding: message, as: UTF16.self)
        self.cause = cause
    }

    public func get_message() -> String {
        return self.message
    }
}

private final class _BoringStackConfig: @unchecked Sendable {
    private let lock = NSLock()
    private var capture: Bool = false
    static let shared = _BoringStackConfig()
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return capture
    }
    func set(_ enabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        capture = enabled
    }
}

public var boringCaptureStack: Bool {
    get { return _BoringStackConfig.shared.get() }
    set { _BoringStackConfig.shared.set(newValue) }
}

public func setBoringCaptureStack(_ enabled: Bool) {
    _BoringStackConfig.shared.set(enabled)
}

public func getBoringCaptureStack() -> Bool {
    return _BoringStackConfig.shared.get()
}

public final class BoringThrownErr: Error, @unchecked Sendable {
    public let payload: Any
    public let origin: String
    public var trail: [String]
    public let stack: [String]?

    public init(payload: Any, origin: String, trail: [String] = []) {
        self.payload = payload
        self.origin = origin
        self.trail = trail
        #if canImport(Foundation)
        self.stack = boringCaptureStack ? Thread.callStackSymbols : nil
        #else
        self.stack = nil
        #endif
    }

    public func pushTrace(_ site: String) -> BoringThrownErr {
        trail.append(site)
        return self
    }
}

public struct BoringPropagateErr: Error {
    public let payload: Any
    public init(_ payload: Any) {
        self.payload = payload
    }
}

public enum BoringResult<T, E> {
    case ok(T)
    case err(E)
}

public func boringCapture<T, E>(_ body: () throws -> T) -> BoringResult<T, E> {
    do {
        return .ok(try body())
    } catch let ex as BoringThrownErr {
        if let typed = ex.payload as? E {
            return .err(typed)
        }
        fatalError("unexpected error payload type: \\(type(of: ex.payload))")
    } catch {
        fatalError("unexpected non-BoringThrownErr: \\(error)")
    }
}

public func boringCaptureThrowing<T, E>(_ body: () throws -> T) throws -> BoringResult<T, E> {
    do {
        return .ok(try body())
    } catch let ex as BoringThrownErr {
        if let typed = ex.payload as? E {
            return .err(typed)
        }
        throw ex
    }
}

public func unitOrderCompare<A: Collection, B: Collection>(_ a: A, _ b: B) -> Int32
        where A.Element == UInt16, B.Element == UInt16 {
    var ia = a.startIndex
    var ib = b.startIndex
    while ia != a.endIndex && ib != b.endIndex {
        let left = a[ia]
        let right = b[ib]
        if left != right {
            return left < right ? -1 : 1
        }
        a.formIndex(after: &ia)
        b.formIndex(after: &ib)
    }
    if ia == a.endIndex && ib == b.endIndex {
        return 0
    }
    return ia == a.endIndex ? -1 : 1
}

public func compareUnitOrder(_ a: String, _ b: String) -> Int32 {
    return unitOrderCompare(a.utf16, b.utf16)
}

public func compareUnitOrder(_ a: [UInt16], _ b: [UInt16]) -> Int32 {
    return unitOrderCompare(a, b)
}

public func formatFloatRuntime(_ v: Double) -> [UInt16] {
    if v.isNaN { return Array("NaN".utf16) }
    if v == Double.infinity { return Array("Infinity".utf16) }
    if v == -Double.infinity { return Array("-Infinity".utf16) }
    if v == 0.0 { return Array("0".utf16) }
    var chars = Array(String(v))
    let negative = chars.first == "-"
    if negative { chars.removeFirst() }
    let marker = chars.firstIndex(where: { $0 == "e" || $0 == "E" })
    var exponent = 0
    if let marker {
        exponent = Int(String(chars[(marker + 1)...])) ?? 0
        chars.removeSubrange(marker...)
    }
    let dot = chars.firstIndex(of: ".") ?? chars.count
    var digits = chars.filter { $0 != "." }
    var position = dot + exponent
    while digits.count > 1 && digits.first == "0" { digits.removeFirst(); position -= 1 }
    if position >= -5 && position <= 21 {
        var plain: String
        if position <= 0 { plain = "0." + String(repeating: "0", count: -position) + String(digits) }
        else if position >= digits.count { plain = String(digits) + String(repeating: "0", count: position - digits.count) }
        else { plain = String(digits[..<position]) + "." + String(digits[position...]) }
        while plain.contains(".") && plain.last == "0" { plain.removeLast() }
        if plain.last == "." { plain.removeLast() }
        return Array(((negative ? "-" : "") + plain).utf16)
    }
    while digits.count > 1 && digits.last == "0" { digits.removeLast() }
    let sci = position - 1
    let mantissa = digits.count == 1 ? String(digits) : String(digits[0]) + "." + String(digits.dropFirst())
    return Array(((negative ? "-" : "") + mantissa + "e" + (sci >= 0 ? "+" : "") + String(sci)).utf16)
}

public func formatFloatRuntime(_ v: Float) -> [UInt16] {
    return formatFloatRuntime(Double(v))
}

public func parseIntRuntime(_ s: String) -> Int32? {
    let all = Array(s.unicodeScalars)
    func isSpace(_ v: UInt32) -> Bool { return v == 32 || (v >= 9 && v <= 13) }
    var left = 0
    var right = all.count
    while left < right && isSpace(all[left].value) { left += 1 }
    while right > left && isSpace(all[right - 1].value) { right -= 1 }
    let scalars = Array(all[left..<right])
    var start = 0
    var negative = false
    if start < scalars.count && (scalars[start].value == 45 || scalars[start].value == 43) {
        negative = scalars[start].value == 45
        start += 1
    }
    let hex = start + 1 < scalars.count && scalars[start].value == 48
        && (scalars[start + 1].value == 120 || scalars[start + 1].value == 88)
    if hex { start += 2 }
    if start == scalars.count { return nil }
    for i in start..<scalars.count {
        let v = scalars[i].value
        let valid = (v >= 48 && v <= 57) || (hex && ((v >= 65 && v <= 70) || (v >= 97 && v <= 102)))
        if !valid { return nil }
    }
    let digits = String(String.UnicodeScalarView(scalars[start..<scalars.count]))
    guard let n = Int64(digits, radix: hex ? 16 : 10) else { return nil }
    let value = negative ? -n : n
    return value >= -2147483648 && value <= 2147483647 ? Int32(value) : nil
}

public func unitAt(_ s: String, _ index: Int32) -> Int32 {
    let u = s.utf16
    if index < 0 || index >= Int32(u.count) { return 0 }
    return Int32(u[u.index(u.startIndex, offsetBy: Int(index))])
}

public func unitAtOptional(_ s: String, _ index: Int32) -> Int32? {
    let u = s.utf16
    if index < 0 || index >= Int32(u.count) { return nil }
    return Int32(u[u.index(u.startIndex, offsetBy: Int(index))])
}

public func substringUnits(_ s: String, _ start: Int32, _ end: Int32) -> String {
    let u = s.utf16
    var from = start < 0 ? 0 : start
    var to = end < 0 ? 0 : end
    if from > to { let tmp = from; from = to; to = tmp }
    if from >= Int32(u.count) { return "" }
    if to > Int32(u.count) { to = Int32(u.count) }
    let f = u.index(u.startIndex, offsetBy: Int(from))
    let t = u.index(u.startIndex, offsetBy: Int(to))
    return String(decoding: u[f..<t], as: UTF16.self)
}

public func substrUnits(_ s: String, _ pos: Int32, _ len: Int32?) -> String {
    let u = s.utf16
    let count = Int32(u.count)
    var from = pos < 0 ? count + pos : pos
    if from < 0 { from = 0 }
    if from > count { from = count }
    if let l = len {
        if l < 0 { return "" }
        let to = l > count - from ? count : from + l
        let f = u.index(u.startIndex, offsetBy: Int(from))
        let t = u.index(u.startIndex, offsetBy: Int(to))
        return String(decoding: u[f..<t], as: UTF16.self)
    }
    let f = u.index(u.startIndex, offsetBy: Int(from))
    return String(decoding: u[f...], as: UTF16.self)
}

public func substrUnitsArray(_ s: [UInt16], _ pos: Int32, _ len: Int32?) -> [UInt16] {
    let count = Int32(s.count)
    var from = pos < 0 ? count + pos : pos
    if from < 0 { from = 0 }
    if from > count { from = count }
    if let l = len {
        if l < 0 { return [] }
        let to = l > count - from ? count : from + l
        return Array(s[Int(from)..<Int(to)])
    }
    return Array(s[Int(from)...])
}

public func unitCodePoint(_ s: [UInt16], _ index: Int32) -> Int32 {
    guard index >= 0 && index < Int32(s.count) else { return -1 }
    let high = s[Int(index)]
    if high >= 0xD800 && high <= 0xDBFF && Int(index) + 1 < s.count {
        let low = s[Int(index) + 1]
        if low >= 0xDC00 && low <= 0xDFFF {
            return Int32(0x10000 + (Int32(high - 0xD800) << 10)) + Int32(low - 0xDC00)
        }
    }
    return Int32(high)
}

public func unitAtOptionalArr(_ s: [UInt16], _ index: Int32) -> Int32? {
    if index < 0 || index >= Int32(s.count) { return nil }
    return Int32(s[Int(index)])
}

public func charAtUnitArr(_ s: [UInt16], _ index: Int32) -> [UInt16] {
    if index < 0 || index >= Int32(s.count) { return [] }
    return [s[Int(index)]]
}

public func splitUnitsArr(_ s: [UInt16], _ sep: [UInt16]) -> [[UInt16]] {
    if sep.isEmpty { return s.map { [$0] } }
    var out: [[UInt16]] = []
    var start = 0
    var i = 0
    let n = sep.count
    while i + n <= s.count {
        var j = 0
        while j < n && s[i + j] == sep[j] { j += 1 }
        if j == n {
            out.append(Array(s[start..<i]))
            i += n
            start = i
        } else {
            i += 1
        }
    }
    out.append(Array(s[start..<s.count]))
    return out
}

public func replaceUnitsArr(_ s: [UInt16], _ sub: [UInt16], _ by: [UInt16]) -> [UInt16] {
    if sub.isEmpty {
        var out: [UInt16] = []
        for (i, u) in s.enumerated() {
            if i > 0 { out.append(contentsOf: by) }
            out.append(u)
        }
        return out
    }
    var out: [UInt16] = []
    var start = 0
    var i = 0
    let n = sub.count
    while i + n <= s.count {
        var j = 0
        while j < n && s[i + j] == sub[j] { j += 1 }
        if j == n {
            out.append(contentsOf: Array(s[start..<i]))
            out.append(contentsOf: by)
            i += n
            start = i
        } else {
            i += 1
        }
    }
    out.append(contentsOf: Array(s[start..<s.count]))
    return out
}

/// Regular expression wrapper for Haxe EReg.
public final class EReg {
    private let pattern: String
    private let opt: String
    private var lastMatch: String = ""
    #if canImport(Foundation)
    private let regex: NSRegularExpression?
    #endif

    public init(_ r: [UInt16], _ opt: [UInt16]) {
        let pat = String(decoding: r, as: UTF16.self)
        let o = String(decoding: opt, as: UTF16.self)
        self.pattern = pat
        self.opt = o
        #if canImport(Foundation)
        var flags: NSRegularExpression.Options = []
        if o.contains("i") { flags.insert(.caseInsensitive) }
        if o.contains("m") { flags.insert(.anchorsMatchLines) }
        if o.contains("s") { flags.insert(.dotMatchesLineSeparators) }
        self.regex = try? NSRegularExpression(pattern: pat, options: flags)
        #endif
    }

    public func match(_ s: [UInt16]) -> Bool {
        #if canImport(Foundation)
        guard let regex = self.regex else { return false }
        let str = String(decoding: s, as: UTF16.self)
        let nsRange = NSRange(location: 0, length: (str as NSString).length)
        guard let m = regex.firstMatch(in: str, options: [], range: nsRange) else { return false }
        self.lastMatch = (str as NSString).substring(with: m.range)
        return true
        #else
        return false
        #endif
    }

    public func replace(_ s: [UInt16], _ by: [UInt16]) -> [UInt16] {
        #if canImport(Foundation)
        guard let regex = self.regex else { return s }
        let str = String(decoding: s, as: UTF16.self)
        let repl = String(decoding: by, as: UTF16.self)
        let global = self.opt.contains("g")
        if global {
            let nsRange = NSRange(location: 0, length: (str as NSString).length)
            return Array(regex.stringByReplacingMatches(in: str, options: [], range: nsRange, withTemplate: repl).utf16)
        }
        let nsRange = NSRange(location: 0, length: (str as NSString).length)
        guard let m = regex.firstMatch(in: str, options: [], range: nsRange) else { return s }
        let mutable = NSMutableString(string: str)
        let replaced = regex.replacementString(for: m, in: str, offset: 0, template: repl)
        mutable.replaceCharacters(in: m.range, with: replaced)
        return Array((mutable as String).utf16)
        #else
        return s
        #endif
    }
}
';

	public static final USTRING_PRELUDE = '/// Code-point-addressed access behind std.UStringRT (stdlib/10).
public enum BoringUStringFault: Error, Equatable {
    case invalidCodePoint(Int32)
}

public enum UString {
    public static func count(_ s: String) -> Int32 {
        return Int32(s.unicodeScalars.count)
    }

    public static func count(_ units: [UInt16]) -> Int32 {
        var total: Int32 = 0
        var i = 0
        while i < units.count {
            total += 1
            let isPair = units[i] >= 0xD800 && units[i] <= 0xDBFF
                && i + 1 < units.count
                && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF
            i += isPair ? 2 : 1
        }
        return total
    }

    public static func at(_ s: String, _ index: Int32) -> Int32? {
        if index < 0 {
            return nil
        }
        var remaining = index
        for scalar in s.unicodeScalars {
            if remaining == 0 {
                return Int32(scalar.value)
            }
            remaining -= 1
        }
        return nil
    }

    public static func at(_ units: [UInt16], _ index: Int32) -> Int32? {
        if index < 0 {
            return nil
        }
        var remaining = index
        var i = 0
        while i < units.count {
            let unit = units[i]
            if unit >= 0xD800 && unit <= 0xDBFF && i + 1 < units.count && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF {
                if remaining == 0 {
                    let low = units[i + 1]
                    return Int32(0x10000 + (Int32(unit - 0xD800) << 10)) + Int32(low - 0xDC00)
                }
                remaining -= 1
                i += 2
            } else {
                if remaining == 0 {
                    return Int32(unit)
                }
                remaining -= 1
                i += 1
            }
        }
        return nil
    }

    public static func slice(_ units: [UInt16], _ from: Int32, _ to: Int32) -> [UInt16] {
        let lo = from > 0 ? from : 0
        let hi = to < count(units) ? to : count(units)
        if lo >= hi {
            return []
        }
        var out: [UInt16] = []
        var position: Int32 = 0
        var i = 0
        while i < units.count {
            let isPair = units[i] >= 0xD800 && units[i] <= 0xDBFF
                && i + 1 < units.count
                && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF
            let width = isPair ? 2 : 1
            if position >= hi {
                break
            }
            if position >= lo {
                out.append(units[i])
                if width == 2 {
                    out.append(units[i + 1])
                }
            }
            position += 1
            i += width
        }
        return out
    }

    public static func slice(_ s: String, _ from: Int32, _ to: Int32) -> String {
        let scalars = s.unicodeScalars
        let total = Int32(scalars.count)
        let lo = from > 0 ? from : 0
        let hi = to < total ? to : total
        if lo >= hi {
            return ""
        }
        let start = scalars.index(scalars.startIndex, offsetBy: Int(lo))
        let end = scalars.index(start, offsetBy: Int(hi - lo))
        return String(scalars[start..<end])
    }

    public static func fromCodePoint(_ code: Int32) -> Result<String, BoringUStringFault> {
        if code < 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF) {
            return .failure(.invalidCodePoint(code))
        }
        if let scalar = Unicode.Scalar(UInt32(code)) {
            return .success(String(scalar))
        }
        return .failure(.invalidCodePoint(code))
    }

    public static func fromCodePoint(_ code: Int32) -> String {
        return fromCodePointUnchecked(code)
    }

    public static func fromCodePointUnchecked(_ code: Int32) -> String {
        if let scalar = Unicode.Scalar(UInt32(code)) {
            return String(scalar)
        }
        return ""
    }

    public static func fromCodePoints(_ codes: [Int32]) -> String {
        var result = ""
        for code in codes {
            if let scalar = Unicode.Scalar(UInt32(code)) {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    public static func toCodePoints(_ text: String) -> [Int32] {
        return text.unicodeScalars.map { Int32(bitPattern: $0.value) }
    }
}
';

	public static final TEST_SOURCE = '

#if canImport(Glibc)
import Glibc
#endif
#if canImport(Darwin)
import Darwin
#endif
#if canImport(CRT)
import CRT
#endif

func boringTestEnvText(_ key: String) -> String? {
    #if canImport(Glibc) || canImport(Darwin)
    return key.withCString { k in
        guard let value = getenv(k) else { return nil }
        return String(cString: value)
    }
    #elseif canImport(CRT)
    return key.withCString { k in
        var buffer: UnsafeMutablePointer<CChar>? = nil
        var count: Int = 0
        if _dupenv_s(&buffer, &count, k) == 0, let buffer {
            defer { free(buffer) }
            return String(cString: buffer)
        }
        return nil
    }
    #else
    return nil
    #endif
}

func boringTestTimeoutBudgetMs() -> Int {
    if let raw = boringTestEnvText("BORING_TEST_TIMEOUT_MS"), let parsed = Int(raw), parsed > 0 {
        return parsed
    }
    return 5000
}

func boringTestElapsedMs(since start: ContinuousClock.Instant) -> Int {
    let elapsed = start.duration(to: ContinuousClock().now)
    return Int(elapsed.components.seconds) * 1000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
}

func boringTestResultsPath() -> String {
    if let fromEnv = boringTestEnvText("BORING_TEST_RESULTS"), !fromEnv.isEmpty {
        return fromEnv
    }
    return "out/test-results/swift.jsonl"
}

func boringTestMakeDir(_ dirPath: String) {
    #if canImport(Glibc) || canImport(Darwin)
    _ = mkdir(dirPath, 0o777)
    #elseif canImport(CRT)
    _ = _mkdir(dirPath)
    #endif
}

func boringTestEnsureParentDirs(of path: String) {
    var components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard components.count > 1 else {
        return
    }
    components.removeLast()
    var partial = path.hasPrefix("/") ? "" : "."
    for component in components {
        if partial == "" {
            partial = "/" + component
        } else if partial == "." {
            partial = component
        } else {
            partial = partial + "/" + component
        }
        boringTestMakeDir(partial)
    }
}

func boringTestAppendResult(_ line: [UInt16]) {
    let path = boringTestResultsPath()
    boringTestEnsureParentDirs(of: path)
    guard let fp = fopen(path, "a") else {
        return
    }
    defer { _ = fclose(fp) }
    let bytes = Array(decodeUnits(line).utf8)
    bytes.withUnsafeBufferPointer { buffer in
        if let base = buffer.baseAddress {
            _ = fwrite(base, 1, buffer.count, fp)
        }
    }
}

public struct TestFailure: Error {
    public let message: [UInt16]

    public init(message: [UInt16]) {
        self.message = message
    }
}

func decodeUnits(_ units: [UInt16]) -> String {
    return String(decoding: units, as: UTF16.self)
}

private var boringCurrentTestId: [UInt16] = []

extension Test {
    public static func currentTestIdState() -> [UInt16] {
        return boringCurrentTestId
    }

    public static func expectErr<T, E>(_ res: BoringResult<T, E>) throws -> E? {
        return try expectErr(res, [])
    }

    public static func expectErr<T, E>(_ res: BoringResult<T, E>, _ message: [UInt16]) throws -> E? {
        switch res {
        case .err(let e):
            return e
        case .ok:
            if message.isEmpty {
                try TestCore.fail(Array("expected Err, got Ok".utf16))
            } else {
                try TestCore.fail(message)
            }
            return nil
        }
    }

    public static func recordNotApplicable(_ id: String, _ name: String) {
        boringTestAppendResult(TestCore.notApplicableLine(Array(id.utf16), Array(name.utf16)))
    }

    public static func run(_ id: String, _ name: String, _ body: () throws -> Void) -> Bool {
        let idUnits = Array(id.utf16)
        let nameUnits = Array(name.utf16)
        boringCurrentTestId = idUnits
        let budgetMs = boringTestTimeoutBudgetMs()
        let startedAt = ContinuousClock().now
        do {
            try body()
            if boringTestElapsedMs(since: startedAt) >= budgetMs {
                let text = "this test timed out after " + String(budgetMs) + "ms"
                throw TestFailure(message: Array(text.utf16))
            }
            boringTestAppendResult(TestCore.resultLine(idUnits, nameUnits, false, []))
            boringCurrentTestId = []
            return false
        } catch let error as TestFailure {
            boringTestAppendResult(TestCore.resultLine(idUnits, nameUnits, true, error.message))
            boringCurrentTestId = []
            return true
        } catch let error as BoringException {
            boringTestAppendResult(TestCore.resultLine(idUnits, nameUnits, true, Array(error.message.utf16)))
            boringCurrentTestId = []
            return true
        } catch {
            let fallback = String(describing: error)
            boringTestAppendResult(TestCore.resultLine(idUnits, nameUnits, true, Array(fallback.utf16)))
            boringCurrentTestId = []
            return true
        }
    }
}


/// Reference-semantics array: Haxe Array is a reference type, but Swift
/// [T] is a value type. Every Haxe Array lowers to this class so a value
/// stored in a field and a caller local share one underlying buffer.
public final class BoringArray<Element>: Sequence, Collection {
    public var items: [Element]
    public init() { self.items = [] }
    public init(_ items: [Element]) { self.items = items }

    public typealias Index = Int
    public var startIndex: Int { return items.startIndex }
    public var endIndex: Int { return items.endIndex }
    public func index(after i: Int) -> Int { return items.index(after: i) }

    public subscript(index: Int) -> Element {
        get { return items[index] }
        set {
            if index == items.count {
                items.append(newValue)
            } else {
                items[index] = newValue
            }
        }
    }

    public var count: Int { return items.count }
    public var length: Int32 { return Int32(items.count) }
    public var isEmpty: Bool { return items.isEmpty }
    public var first: Element? { return items.first }
    public var last: Element? { return items.last }

    public func push(_ element: Element) { items.append(element) }
    public func append(_ element: Element) { items.append(element) }
    public func pop() -> Element? { return items.popLast() }
    public func shift() -> Element? { return items.isEmpty ? nil : items.removeFirst() }
    public func unshift(_ element: Element) { items.insert(element, at: 0) }
    public func insert(_ element: Element, at index: Int) {
        let sz = items.count
        let p = index < 0 ? Swift.max(sz + index, 0) : Swift.min(index, sz)
        items.insert(element, at: p)
    }
    public func remove(at index: Int) -> Element { return items.remove(at: index) }
    public func splice(_ start: Int, _ len: Int) -> BoringArray<Element> {
        let sz = items.count
        let p0 = start
        let p = p0 < 0 ? Swift.max(sz + p0, 0) : (p0 > sz ? sz : p0)
        let c = (len < 0 || p0 > sz) ? 0 : Swift.min(len, sz - p)
        let removed = Array(items[p..<(p + c)])
        if c > 0 { items.removeSubrange(p..<(p + c)) }
        return BoringArray(removed)
    }
    public func splice(_ start: Int32, _ len: Int32) -> BoringArray<Element> {
        return splice(Int(start), Int(len))
    }
    public func removeLast() -> Element { return items.removeLast() }
    public func removeFirst() -> Element { return items.removeFirst() }
    public func reverse() { items.reverse() }
    public func resize(_ len: Int) {
        if len <= 0 {
            items.removeAll()
        } else if len < items.count {
            items.removeSubrange(len..<items.count)
        } else if len > items.count {
            if let nilType = Element.self as? ExpressibleByNilLiteral.Type,
               let nilVal = nilType.init(nilLiteral: ()) as? Element {
                items.append(contentsOf: Array<Element>(repeating: nilVal, count: len - items.count))
            }
        }
    }
    public func resize(_ len: Int32) {
        resize(Int(len))
    }
    public func reserveCapacity(_ n: Int) { items.reserveCapacity(n) }
    public func sort(by areInIncreasingOrder: (Element, Element) -> Bool) { items.sort(by: areInIncreasingOrder) }
    public func sort(_ cmp: (Element, Element) -> Int32) { items.sort(by: { cmp($0, $1) < 0 }) }

    public func copy() -> BoringArray<Element> { return BoringArray(items) }
    public func concat(_ other: BoringArray<Element>) -> BoringArray<Element> { return BoringArray(items + other.items) }
    public func slice(_ range: Range<Int>) -> BoringArray<Element> { return BoringArray(Array(items[range])) }
    public func slice(_ pos: Int32, _ end: Int32? = nil) -> BoringArray<Element> {
        let n = items.count
        var lo = Int(pos)
        if lo < 0 { lo = Swift.max(0, n + lo) }
        lo = Swift.min(lo, n)
        var hi = end == nil ? n : Int(end!)
        if hi < 0 { hi = Swift.max(0, n + hi) }
        hi = Swift.min(hi, n)
        if lo >= hi { return BoringArray<Element>([]) }
        return BoringArray<Element>(Array(items[lo..<hi]))
    }
    public func map<U>(_ transform: (Element) -> U) -> BoringArray<U> { return BoringArray<U>(items.map(transform)) }
    public func filter(_ isIncluded: (Element) -> Bool) -> BoringArray<Element> { return BoringArray<Element>(items.filter(isIncluded)) }
    public func join(separator: String = "") -> String { return items.map { String(describing: $0) }.joined(separator: separator) }
    public func sorted(by areInIncreasingOrder: (Element, Element) -> Bool) -> BoringArray<Element> {
        return BoringArray(items.sorted(by: areInIncreasingOrder))
    }
    public func reversed() -> BoringArray<Element> { return BoringArray(Array(items.reversed())) }
    public func compactMap<U>(_ transform: (Element) -> U?) -> BoringArray<U> { return BoringArray<U>(items.compactMap(transform)) }
}

extension BoringArray where Element: ExpressibleByNilLiteral {
    public func resize(_ len: Int) {
        if len <= 0 {
            items.removeAll()
        } else if len < items.count {
            items.removeSubrange(len..<items.count)
        } else if len > items.count {
            items.append(contentsOf: Array<Element>(repeating: nil, count: len - items.count))
        }
    }
    public func resize(_ len: Int32) {
        resize(Int(len))
    }
}

extension BoringArray where Element == Double {
    public func join(separator: String = "") -> String { return items.map { String(decoding: formatFloatRuntime($0), as: UTF16.self) }.joined(separator: separator) }
}

extension BoringArray where Element == Float {
    public func join(separator: String = "") -> String { return items.map { String(decoding: formatFloatRuntime($0), as: UTF16.self) }.joined(separator: separator) }
}

@inline(__always) public func boringArrayJoin(_ arr: [Double], _ sep: String) -> String {
    return arr.map { String(decoding: formatFloatRuntime($0), as: UTF16.self) }.joined(separator: sep)
}

@inline(__always) public func boringArrayJoin(_ arr: [Float], _ sep: String) -> String {
    return arr.map { String(decoding: formatFloatRuntime($0), as: UTF16.self) }.joined(separator: sep)
}

extension BoringArray where Element: Comparable {
    public func sorted() -> BoringArray<Element> { return BoringArray<Element>(items.sorted()) }
}

extension BoringArray where Element: Equatable {
    public func indexOf(_ element: Element) -> Int32 {
        if let i = items.firstIndex(of: element) { return Int32(items.distance(from: items.startIndex, to: i)) }
        return -1
    }
    public func lastIndexOf(_ element: Element, _ from: Int32? = nil) -> Int32 {
        if items.isEmpty { return -1 }
        let end = from.map { let raw = Int($0); return raw < 0 ? items.count + raw : raw } ?? (items.count - 1)
        if end < 0 { return -1 }
        if let i = items[...Swift.min(end, items.count - 1)].lastIndex(of: element) {
            return Int32(items.distance(from: items.startIndex, to: i))
        }
        return -1
    }
    public func contains(_ element: Element) -> Bool { return items.contains(element) }
    @discardableResult
    public func remove(_ element: Element) -> Bool {
        if let i = items.firstIndex(of: element) {
            items.remove(at: i)
            return true
        }
        return false
    }
}

extension BoringArray: Equatable where Element: Equatable {
    public static func == (lhs: BoringArray<Element>, rhs: BoringArray<Element>) -> Bool { return lhs.items == rhs.items }
}

/// Read-only reference view over the same slots held by a BoringArray.
public final class ReadOnlyArray<Element>: RandomAccessCollection {
    public typealias Index = Int
    private let backing: BoringArray<Element>

    public init(_ backing: BoringArray<Element>) { self.backing = backing }
    public convenience init() { self.init(BoringArray<Element>()) }

    public var startIndex: Int { return backing.startIndex }
    public var endIndex: Int { return backing.endIndex }
    public func index(after i: Int) -> Int { return backing.index(after: i) }
    public func index(before i: Int) -> Int { return backing.items.index(before: i) }
    public func index(_ i: Int, offsetBy distance: Int) -> Int { return backing.items.index(i, offsetBy: distance) }
    public func distance(from start: Int, to end: Int) -> Int { return backing.items.distance(from: start, to: end) }
    public subscript(index: Int) -> Element { return backing[index] }

    public func toMutableArray() -> BoringArray<Element> { return BoringArray(Array(self)) }
}

extension ReadOnlyArray: Equatable where Element: Equatable {
    public static func == (lhs: ReadOnlyArray<Element>, rhs: ReadOnlyArray<Element>) -> Bool {
        return lhs.elementsEqual(rhs)
    }
}

extension Array {
    public func toMutableArray() -> BoringArray<Element> { return BoringArray(self) }
}

public protocol BoringSortedComparable {
    func boringCompareTo(_ other: Any) -> Int32
}

public func boringSortedCompare<K>(_ a: K, _ b: K) -> Int32 {
    if let x = a as? Int32, let y = b as? Int32 {
        return x < y ? -1 : (x > y ? 1 : 0)
    }
    if let x = a as? Int64, let y = b as? Int64 {
        return x < y ? -1 : (x > y ? 1 : 0)
    }
    if let x = a as? [UInt16], let y = b as? [UInt16] {
        return boringSortedCompareStrings(x, y)
    }
    if let x = a as? String, let y = b as? String {
        return compareStrings(x, y)
    }
    if let x = a as? Double, let y = b as? Double {
        if x.isNaN && y.isNaN { return 0 }
        if x.isNaN { return 1 }
        if y.isNaN { return -1 }
        return x < y ? -1 : (x > y ? 1 : 0)
    }
    if let x = a as? Float, let y = b as? Float {
        if x.isNaN && y.isNaN { return 0 }
        if x.isNaN { return 1 }
        if y.isNaN { return -1 }
        return x < y ? -1 : (x > y ? 1 : 0)
    }
    if let x = a as? Bool, let y = b as? Bool {
        return x == y ? 0 : (x ? 1 : -1)
    }
    if let x = a as? BoringSortedComparable {
        return x.boringCompareTo(b)
    }
    return boringSortedCompareAny(a, b)
}

public func boringHashSortedValue(_ value: Any, into hasher: inout Hasher) {
    if let x = value as? Int32 {
        hasher.combine(UInt8(1)); hasher.combine(x); return
    }
    if let x = value as? Int64 {
        hasher.combine(UInt8(2)); hasher.combine(x); return
    }
    if let x = value as? [UInt16] {
        hasher.combine(UInt8(3)); hasher.combine(x); return
    }
    if let x = value as? String {
        hasher.combine(UInt8(4)); hasher.combine(Array(x.utf16)); return
    }
    if let x = value as? Double {
        hasher.combine(UInt8(5))
        if x.isNaN { hasher.combine(UInt8(1)) } else { hasher.combine(UInt8(0)); hasher.combine(x == 0.0 ? 0.0 : x) }
        return
    }
    if let x = value as? Float {
        hasher.combine(UInt8(6))
        if x.isNaN { hasher.combine(UInt8(1)) } else { hasher.combine(UInt8(0)); hasher.combine(x == 0.0 ? Float(0.0) : x) }
        return
    }
    if let x = value as? Bool {
        hasher.combine(UInt8(7)); hasher.combine(x); return
    }
    let m = Mirror(reflecting: value)
    if m.displayStyle == .optional {
        if let child = m.children.first {
            hasher.combine(UInt8(8)); boringHashSortedValue(child.value, into: &hasher)
        } else {
            hasher.combine(UInt8(0))
        }
        return
    }
    if m.displayStyle == .collection || m.displayStyle == .tuple {
        hasher.combine(m.displayStyle == .collection ? UInt8(9) : UInt8(10))
        let elems = Array(m.children)
        hasher.combine(elems.count)
        for el in elems {
            boringHashSortedValue(el.value, into: &hasher)
        }
        return
    }
    if value is BoringSortedComparable {
        hasher.combine(UInt8(11))
        let fields = Array(m.children)
        hasher.combine(fields.count)
        for fld in fields {
            boringHashSortedValue(fld.value, into: &hasher)
        }
        return
    }
    hasher.combine(UInt8(12))
    hasher.combine(String(describing: type(of: value)))
}

private func boringSortedCompareAny(_ a: Any, _ b: Any) -> Int32 {
    let ma = Mirror(reflecting: a)
    let mb = Mirror(reflecting: b)
    if ma.displayStyle == .optional && mb.displayStyle == .optional {
        let ca = ma.children.first
        let cb = mb.children.first
        switch (ca, cb) {
        case (nil, nil): return 0
        case (nil, _): return -1
        case (_, nil): return 1
        case (let x?, let y?): return boringSortedCompareAnyVal(x.value, y.value)
        }
    }
    if ma.displayStyle == .collection && mb.displayStyle == .collection {
        let ea = Array(ma.children)
        let eb = Array(mb.children)
        let limit = Swift.min(ea.count, eb.count)
        var i = 0
        while i < limit {
            let c = boringSortedCompareAnyVal(ea[i].value, eb[i].value)
            if c != 0 { return c }
            i += 1
        }
        return ea.count < eb.count ? -1 : (ea.count > eb.count ? 1 : 0)
    }
    if (ma.displayStyle == .struct || ma.displayStyle == .class) && ma.displayStyle == mb.displayStyle {
        let ca = Array(ma.children)
        let cb = Array(mb.children)
        let limit = Swift.min(ca.count, cb.count)
        var i = 0
        while i < limit {
            let c = boringSortedCompareAnyVal(ca[i].value, cb[i].value)
            if c != 0 { return c }
            i += 1
        }
        return ca.count < cb.count ? -1 : (ca.count > cb.count ? 1 : 0)
    }
    let ta = String(describing: type(of: a))
    let tb = String(describing: type(of: b))
    return ta < tb ? -1 : (ta > tb ? 1 : 0)
}

private func boringSortedCompareAnyVal(_ a: Any, _ b: Any) -> Int32 {
    if let x = a as? Int32, let y = b as? Int32 { return x < y ? -1 : (x > y ? 1 : 0) }
    if let x = a as? Int64, let y = b as? Int64 { return x < y ? -1 : (x > y ? 1 : 0) }
    if let x = a as? [UInt16], let y = b as? [UInt16] { return boringSortedCompareStrings(x, y) }
    if let x = a as? String, let y = b as? String { return compareStrings(x, y) }
    if let x = a as? Double, let y = b as? Double {
        if x.isNaN && y.isNaN { return 0 }
        if x.isNaN { return 1 }
        if y.isNaN { return -1 }
        return x < y ? -1 : (x > y ? 1 : 0)
    }
    if let x = a as? Float, let y = b as? Float {
        if x.isNaN && y.isNaN { return 0 }
        if x.isNaN { return 1 }
        if y.isNaN { return -1 }
        return x < y ? -1 : (x > y ? 1 : 0)
    }
    if let x = a as? Bool, let y = b as? Bool { return x == y ? 0 : (x ? 1 : -1) }
    if let x = a as? BoringSortedComparable { return x.boringCompareTo(b) }
    return boringSortedCompareAny(a, b)
}

public func boringSortedCompare(_ a: [UInt16], _ b: [UInt16]) -> Int32 {
    return boringSortedCompareStrings(a, b)
}

public func boringSortedCompare<T>(_ a: [T], _ b: [T]) -> Int32 {
    let limit = Swift.min(a.count, b.count)
    var i = 0
    while i < limit {
        let c = boringSortedCompare(a[i], b[i])
        if c != 0 { return c }
        i += 1
    }
    return a.count < b.count ? -1 : (a.count > b.count ? 1 : 0)
}

public func boringSortedCompare<T>(_ a: T?, _ b: T?) -> Int32 {
    switch (a, b) {
    case (nil, nil): return 0
    case (nil, _): return -1
    case (_, nil): return 1
    case (let x?, let y?): return boringSortedCompare(x, y)
    }
}

public func compareStrings(_ a: String, _ b: String) -> Int32 {
    return boringSortedCompareStrings(Array(a.utf16), Array(b.utf16))
}

public func mapBuilder<K, V>(_ compare: ((K, K) -> Int32)? = nil) -> SortedMapTableBuilder<K, V> {
    return SortedMapTableBuilder<K, V>(compare)
}

public func boringSortedCompareStrings(_ x: [UInt16], _ y: [UInt16]) -> Int32 {
    let limit = Swift.min(x.count, y.count)
    var i = 0
    while i < limit {
        if x[i] < y[i] { return -1 }
        if x[i] > y[i] { return 1 }
        i += 1
    }
    return x.count < y.count ? -1 : (x.count > y.count ? 1 : 0)
}

extension Int64 {
    public var low: Int32 { return Int32(truncatingIfNeeded: self) }
    public static func ofInt(_ v: Int32) -> Int64 { return Int64(v) }
    public static func add(_ a: Int64, _ b: Int64) -> Int64 { return a &+ b }
    public static func sub(_ a: Int64, _ b: Int64) -> Int64 { return a &- b }
    public static func shl(_ a: Int64, _ b: Int32) -> Int64 { return a &<< Int64(b) }
    public static func ushr(_ a: Int64, _ b: Int32) -> Int64 { return Int64(bitPattern: UInt64(bitPattern: a) &>> UInt64(b & 63)) }
    public static func gte(_ a: Int64, _ b: Int64) -> Bool { return a >= b }
}

private func compareComparable<T: Comparable>(_ x: T, _ y: T) -> Int32 {
    return x < y ? -1 : (x > y ? 1 : 0)
}

private func resolveSortedCompare<K>(_ custom: ((K, K) -> Int32)?) -> (K, K) -> Int32 {
    if let custom = custom { return custom }
    if K.self == Int32.self {
        return {
            if let x = $0 as? Int32, let y = $1 as? Int32 {
                return compareComparable(x, y)
            }
            return boringSortedCompare($0, $1)
        }
    }
    if K.self == Int64.self {
        return {
            if let x = $0 as? Int64, let y = $1 as? Int64 {
                return compareComparable(x, y)
            }
            return boringSortedCompare($0, $1)
        }
    }
    if K.self == [UInt16].self {
        return {
            if let x = $0 as? [UInt16], let y = $1 as? [UInt16] {
                return boringSortedCompareStrings(x, y)
            }
            return boringSortedCompare($0, $1)
        }
    }
    if K.self == String.self {
        return {
            if let x = $0 as? String, let y = $1 as? String {
                return compareStrings(x, y)
            }
            return boringSortedCompare($0, $1)
        }
    }
    if K.self == Double.self {
        return {
            if let x = $0 as? Double, let y = $1 as? Double {
                if x.isNaN && y.isNaN { return 0 }
                if x.isNaN { return 1 }
                if y.isNaN { return -1 }
                return compareComparable(x, y)
            }
            return boringSortedCompare($0, $1)
        }
    }
    if K.self == Bool.self {
        return {
            if let x = $0 as? Bool, let y = $1 as? Bool {
                return x == y ? 0 : (x ? 1 : -1)
            }
            return boringSortedCompare($0, $1)
        }
    }
    return boringSortedCompare
}

public final class SortedMapTable<K, V> {
    public private(set) var keys: [K]
    public private(set) var values: [V]
    private let compare: ((K, K) -> Int32)?
    private let cmp: (K, K) -> Int32

    public init(_ keys: [K] = [], _ values: [V] = [], _ compare: ((K, K) -> Int32)? = nil) {
        self.keys = keys
        self.values = values
        self.compare = compare
        self.cmp = resolveSortedCompare(compare)
    }

    private func binarySearch(_ key: K) -> (index: Int, found: Bool) {
        var lo = 0
        var hi = keys.count
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            let c = cmp(keys[mid], key)
            if c == 0 { return (mid, true) }
            if c < 0 {
                lo = mid &+ 1
            } else {
                hi = mid
            }
        }
        return (lo, false)
    }

    private func indexOfKey(_ key: K) -> Int? {
        let res = binarySearch(key)
        return res.found ? res.index : nil
    }

    public func set(_ key: K, _ value: V) {
        let res = binarySearch(key)
        if res.found {
            values[res.index] = value
            return
        }
        keys.insert(key, at: res.index)
        values.insert(value, at: res.index)
    }

    @inline(__always)
    public func size() -> Int32 { return Int32(keys.count) }
    @inline(__always)
    public func has(_ key: K) -> Bool { return binarySearch(key).found }
    @inline(__always)
    public func get(_ key: K) -> V? {
        let res = binarySearch(key)
        return res.found ? values[res.index] : nil
    }
    @inline(__always)
    public func keyAt(_ index: Int32) -> K { return keys[Int(index)] }
    @inline(__always)
    public func valueAt(_ index: Int32) -> V { return values[Int(index)] }
}

extension SortedMapTable: Equatable where K: Equatable, V: Equatable {
    public static func == (lhs: SortedMapTable<K, V>, rhs: SortedMapTable<K, V>) -> Bool {
        return lhs.keys == rhs.keys && lhs.values == rhs.values
    }
}

extension SortedMapTable: Hashable where K: Hashable, V: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(keys)
        hasher.combine(values)
    }
}

public final class SortedMapTableBuilder<K, V> {
    private var keys: [K] = []
    private var values: [V] = []
    private let compare: ((K, K) -> Int32)?
    private let cmp: (K, K) -> Int32

    public init(_ compare: ((K, K) -> Int32)? = nil) {
        self.compare = compare
        self.cmp = resolveSortedCompare(compare)
    }

    private func binarySearch(_ key: K) -> (index: Int, found: Bool) {
        var lo = 0
        var hi = keys.count
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            let c = cmp(keys[mid], key)
            if c == 0 { return (mid, true) }
            if c < 0 {
                lo = mid &+ 1
            } else {
                hi = mid
            }
        }
        return (lo, false)
    }

    private func indexOfKey(_ key: K) -> Int? {
        let res = binarySearch(key)
        return res.found ? res.index : nil
    }

    public func put(_ key: K, _ value: V) {
        if let last = keys.last {
            let lastCmp = cmp(last, key)
            if lastCmp < 0 {
                keys.append(key)
                values.append(value)
                return
            }
            if lastCmp == 0 {
                values[values.count &- 1] = value
                return
            }
        } else {
            keys.append(key)
            values.append(value)
            return
        }
        let res = binarySearch(key)
        if res.found {
            values[res.index] = value
            return
        }
        keys.insert(key, at: res.index)
        values.insert(value, at: res.index)
    }

    public func set(_ key: K, _ value: V) {
        put(key, value)
    }

    public func get(_ key: K) -> V? {
        let res = binarySearch(key)
        return res.found ? values[res.index] : nil
    }

    public func build() -> SortedMapTable<K, V> {
        return SortedMapTable(keys, values, compare)
    }
}

public enum SortedMap {
    public static func builder<K, V>(_ compare: ((K, K) -> Int32)? = nil) -> SortedMapTableBuilder<K, V> {
        return SortedMapTableBuilder<K, V>(compare)
    }
}

public final class SortedSetTable<K> {
    public let keys: [K]
    private let compare: ((K, K) -> Int32)?
    private let cmp: (K, K) -> Int32

    public init(_ keys: [K] = [], _ compare: ((K, K) -> Int32)? = nil) {
        self.keys = keys
        self.compare = compare
        self.cmp = resolveSortedCompare(compare)
    }

    public func size() -> Int32 { return Int32(keys.count) }
    public func has(_ key: K) -> Bool {
        var lo = 0
        var hi = keys.count
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            let c = cmp(keys[mid], key)
            if c == 0 { return true }
            if c < 0 { lo = mid &+ 1 } else { hi = mid }
        }
        return false
    }
    public func at(_ index: Int32) -> K { return keys[Int(index)] }
}

extension SortedSetTable: Equatable where K: Equatable {
    public static func == (lhs: SortedSetTable<K>, rhs: SortedSetTable<K>) -> Bool {
        return lhs.keys == rhs.keys
    }
}

extension SortedSetTable: Hashable where K: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(keys)
    }
}

extension SortedMapTable: CustomStringConvertible {
    public var description: String {
        var parts: [String] = []
        parts.reserveCapacity(keys.count)
        for i in 0..<keys.count {
            parts.append(String(describing: keys[i]) + "=" + String(describing: values[i]))
        }
        return "{" + parts.joined(separator: ", ") + "}"
    }
}

extension SortedSetTable: CustomStringConvertible {
    public var description: String {
        return "[" + keys.map { String(describing: $0) }.joined(separator: ", ") + "]"
    }
}

extension BoringArray: CustomStringConvertible {
    public var description: String {
        return "[" + items.map { String(describing: $0) }.joined(separator: ", ") + "]"
    }
}

@inline(__always)
public func boringMathMin(_ a: Double, _ b: Double) -> Double {
    if a.isNaN || b.isNaN { return .nan }
    if a == 0 && b == 0 { return a.sign == .minus ? a : b }
    return a < b ? a : b
}

@inline(__always)
public func boringMathMax(_ a: Double, _ b: Double) -> Double {
    if a.isNaN || b.isNaN { return .nan }
    if a == 0 && b == 0 { return a.sign == .plus ? a : b }
    return a > b ? a : b
}

@inline(__always)
public func boringMathMin(_ a: Float, _ b: Float) -> Float {
    if a.isNaN || b.isNaN { return .nan }
    if a == 0 && b == 0 { return a.sign == .minus ? a : b }
    return a < b ? a : b
}

@inline(__always)
public func boringMathMax(_ a: Float, _ b: Float) -> Float {
    if a.isNaN || b.isNaN { return .nan }
    if a == 0 && b == 0 { return a.sign == .plus ? a : b }
    return a > b ? a : b
}

public func withoutDirectory(_ path: String) -> String {
    let slash = path.lastIndex(of: "/")
    let backslash = path.lastIndex(of: "\\\\")
    if let s = slash, let b = backslash {
        let idx = max(s, b)
        return String(path[path.index(after: idx)...])
    } else if let s = slash {
        return String(path[path.index(after: s)...])
    } else if let b = backslash {
        return String(path[path.index(after: b)...])
    }
    return path
}

@inline(__always) public func boringAdd(_ a: Int32, _ b: Int32) -> Int32 { return a &+ b }
@_disfavoredOverload @inline(__always) public func boringAdd(_ a: Double, _ b: Double) -> Double { return a + b }
@inline(__always) public func boringSub(_ a: Int32, _ b: Int32) -> Int32 { return a &- b }
@_disfavoredOverload @inline(__always) public func boringSub(_ a: Double, _ b: Double) -> Double { return a - b }
@inline(__always) public func boringMul(_ a: Int32, _ b: Int32) -> Int32 { return a &* b }
@_disfavoredOverload @inline(__always) public func boringMul(_ a: Double, _ b: Double) -> Double { return a * b }
@inline(__always) public func boringUShr(_ a: Int32, _ b: Int32) -> Int32 { return Int32(bitPattern: UInt32(bitPattern: a) >> UInt32(b & 31)) }
@_disfavoredOverload @inline(__always) public func boringUShr(_ a: Int64, _ b: Int32) -> Int64 { return Int64(bitPattern: UInt64(bitPattern: a) >> UInt64(b & 63)) }
@inline(__always) public func boringStringBufAddSub(_ buf: inout BoringStringBuf, _ s: String, _ pos: Int32, _ len: Int32? = nil) { buf.append(substrUnits(s, pos, len)) }

private func boringTrimAsciiWhitespace(_ text: String) -> Substring {
  let units = text.utf8
  var start = units.startIndex
  while start < units.endIndex {
    let b = units[start]
    if b == 9 || b == 10 || b == 11 || b == 12 || b == 13 || b == 32 {
      start = units.index(after: start)
    } else {
      break
    }
  }
  var end = units.endIndex
  while end > start {
    let prev = units.index(before: end)
    let b = units[prev]
    if b == 9 || b == 10 || b == 11 || b == 12 || b == 13 || b == 32 {
      end = prev
    } else {
      break
    }
  }
  return text[start..<end]
}
public func boringToString(_ value: Double) -> String { return boringFormatFloat(value) }
public func boringToString(_ value: Float) -> String { return boringFormatFloat(Double(value)) }
public func boringToString(_ value: Double?) -> String { guard let v = value else { return "null" }; return boringFormatFloat(v) }
public func boringToString(_ value: Float?) -> String { guard let v = value else { return "null" }; return boringFormatFloat(Double(v)) }
public func boringToString(_ value: String) -> String { return value }
public func boringToString(_ value: String?) -> String { return value ?? "null" }
public func boringToString(_ value: Bool) -> String { return value ? "true" : "false" }
public func boringToString<T>(_ value: [T]) -> String {
  var out = "["
  var i = 0
  let n = value.count
  while i < n {
    if i > 0 { out.append(", ") }
    out.append(boringToString(value[i]))
    i += 1
  }
  out.append("]")
  return out
}
public func boringToString<K, V>(_ value: [K: V]) -> String { return "{}" }
public func boringToString<K, V>(_ value: [K: V]?) -> String { return value == nil ? "null" : "{}" }
public func boringToString<T>(_ value: T?) -> String {
  guard let v = value else { return "null" }
  return boringToString(v)
}
public func boringToString<T>(_ value: T) -> String {
  if let d = value as? Double { return boringFormatFloat(d) }
  if let f = value as? Float { return boringFormatFloat(Double(f)) }
  if let b = value as? Bool { return b ? "true" : "false" }
  if let s = value as? String { return s }
  if let arr = value as? [Any] {
    var out = "["
    var i = 0
    let n = arr.count
    while i < n {
      if i > 0 { out.append(", ") }
      out.append(boringToString(arr[i]))
      i += 1
    }
    out.append("]")
    return out
  }
  let mirror = Mirror(reflecting: value)
  if mirror.displayStyle == .optional {
    if let child = mirror.children.first {
      return boringToString(child.value)
    }
    return "null"
  }
  if mirror.displayStyle == .dictionary {
    return "{}"
  }
  if mirror.displayStyle == .collection {
    var out = "["
    var first = true
    for child in mirror.children {
      if !first { out.append(", ") }
      first = false
      out.append(boringToString(child.value))
    }
    out.append("]")
    return out
  }
  return String(describing: value)
}
public func boringParseInt(_ text: String) -> Int32? {
  let trimmed = boringTrimAsciiWhitespace(text)
  if trimmed.isEmpty { return nil }
  let bytes = Array(trimmed.utf8)
  var i = 0
  var negative = false
  if bytes[0] == 43 { // plus
    i = 1
  } else if bytes[0] == 45 { // minus
    negative = true
    i = 1
  }
  if i >= bytes.count { return nil }
  var radix: Int64 = 10
  if i + 1 < bytes.count && bytes[i] == 48 && (bytes[i + 1] == 120 || bytes[i + 1] == 88) {
    radix = 16
    i += 2
  }
  if i >= bytes.count { return nil }
  let limit: Int64 = negative ? 2147483648 : 2147483647
  var acc: Int64 = 0
  while i < bytes.count {
    let b = bytes[i]
    let d: Int64
    if b >= 48 && b <= 57 {
      d = Int64(b - 48)
    } else if radix == 16 && b >= 97 && b <= 102 {
      d = Int64(b - 87)
    } else if radix == 16 && b >= 65 && b <= 70 {
      d = Int64(b - 55)
    } else {
      return nil
    }
    if acc > (limit - d) / radix { return nil }
    acc = acc * radix + d
    i += 1
  }
  return negative ? Int32(truncatingIfNeeded: -acc) : Int32(acc)
}
public func boringParseFloat(_ text: String) -> Double {
  let trimmed = boringTrimAsciiWhitespace(text)
  if trimmed.isEmpty { return .nan }
  let bytes = Array(trimmed.utf8)
  var i = 0
  if bytes[i] == 43 || bytes[i] == 45 { i += 1 }
  if i >= bytes.count { return .nan }
  var intDigits = 0
  while i < bytes.count && bytes[i] >= 48 && bytes[i] <= 57 {
    intDigits += 1
    i += 1
  }
  var fracDigits = 0
  if i < bytes.count && bytes[i] == 46 { // dot
    i += 1
    while i < bytes.count && bytes[i] >= 48 && bytes[i] <= 57 {
      fracDigits += 1
      i += 1
    }
  }
  if intDigits == 0 && fracDigits == 0 { return .nan }
  if i < bytes.count && (bytes[i] == 101 || bytes[i] == 69) { // exponent
    i += 1
    if i < bytes.count && (bytes[i] == 43 || bytes[i] == 45) { i += 1 }
    var expDigits = 0
    while i < bytes.count && bytes[i] >= 48 && bytes[i] <= 57 {
      expDigits += 1
      i += 1
    }
    if expDigits == 0 { return .nan }
  }
  if i != bytes.count { return .nan }
  guard let parsed = Double(trimmed), parsed.isFinite else { return .nan }
  return parsed
}
public func boringFormatFloat(_ value: Double) -> String {
    if value.isNaN { return "NaN" }
    if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
    if value == 0.0 { return "0" }
    let neg = value < 0
    let a = neg ? -value : value
    let sign = neg ? "-" : ""
    let raw = String(a)
    if a >= 1e21 {
        if let eIdx = raw.firstIndex(of: "e") {
            var mant = String(raw[..<eIdx])
            if mant.hasSuffix(".0") { mant.removeLast(2) }
            let exp = String(raw[raw.index(after: eIdx)...])
            return sign + mant + "e" + exp
        }
        return sign + raw
    }
    if a < 1e-6 {
        if let eIdx = raw.firstIndex(of: "e") {
            var mant = String(raw[..<eIdx])
            if mant.hasSuffix(".0") { mant.removeLast(2) }
            var expStr = String(raw[raw.index(after: eIdx)...])
            if expStr.hasPrefix("-0") && expStr.count > 2 {
                expStr = "-" + String(expStr.dropFirst(2))
            }
            return sign + mant + "e" + expStr
        }
        return sign + raw
    }
    if let eIdx = raw.firstIndex(of: "e") {
        let mant = String(raw[..<eIdx])
        let exp = Int(String(raw[raw.index(after: eIdx)...])) ?? 0
        var digits = ""
        var fracLen = 0
        if let dotIdx = mant.firstIndex(of: ".") {
            digits = String(mant[..<dotIdx]) + String(mant[mant.index(after: dotIdx)...])
            fracLen = mant.distance(from: mant.index(after: dotIdx), to: mant.endIndex)
        } else {
            digits = mant
        }
        while digits.hasSuffix("0") && fracLen > 0 { digits.removeLast(); fracLen -= 1 }
        let shift = exp - fracLen
        if shift >= 0 {
            return sign + digits + String(repeating: "0", count: shift)
        } else {
            let split = digits.count + shift
            if split <= 0 {
                return sign + "0." + String(repeating: "0", count: -split) + digits
            } else {
                let idx = digits.index(digits.startIndex, offsetBy: split)
                return sign + String(digits[..<idx]) + "." + String(digits[idx...])
            }
        }
    }
    if raw.hasSuffix(".0") { return sign + String(raw.dropLast(2)) }
    return sign + raw
}

public func boringJoinUtf16(_ parts: BoringArray<[UInt16]>, _ sep: [UInt16]) -> [UInt16] {
    let n = parts.items.count
    if n == 0 { return [] }
    if n == 1 { return parts.items[0] }
    var total = sep.count * (n - 1)
    for p in parts.items { total += p.count }
    var out: [UInt16] = []
    out.reserveCapacity(total)
    out.append(contentsOf: parts.items[0])
    if sep.isEmpty {
        for i in 1..<n {
            out.append(contentsOf: parts.items[i])
        }
    } else {
        for i in 1..<n {
            out.append(contentsOf: sep)
            out.append(contentsOf: parts.items[i])
        }
    }
    return out
}

public final class SortedSetTableBuilder<K> {
    private var keys: [K] = []
    private let compare: ((K, K) -> Int32)?
    private let cmp: (K, K) -> Int32

    public init(_ compare: ((K, K) -> Int32)? = nil) {
        self.compare = compare
        self.cmp = resolveSortedCompare(compare)
    }

    public func put(_ key: K) {
        if let last = keys.last {
            let lastCmp = cmp(last, key)
            if lastCmp < 0 {
                keys.append(key)
                return
            }
            if lastCmp == 0 { return }
        } else {
            keys.append(key)
            return
        }
        var lo = 0
        var hi = keys.count
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            let c = cmp(keys[mid], key)
            if c == 0 { return }
            if c < 0 {
                lo = mid &+ 1
            } else {
                hi = mid
            }
        }
        keys.insert(key, at: lo)
    }

    public func has(_ key: K) -> Bool {
        var lo = 0
        var hi = keys.count
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            let c = cmp(keys[mid], key)
            if c == 0 { return true }
            if c < 0 { lo = mid &+ 1 } else { hi = mid }
        }
        return false
    }

    public func build() -> SortedSetTable<K> {
        return SortedSetTable(keys, compare)
    }
}

public enum SortedSet {
    public static func builder<K>(_ compare: ((K, K) -> Int32)? = nil) -> SortedSetTableBuilder<K> {
        return SortedSetTableBuilder<K>(compare)
    }
}

public enum SortedTable {
    @inline(__always)
    public static func compareInts(_ a: Int32, _ b: Int32) -> Int32 {
        return a < b ? -1 : (a > b ? 1 : 0)
    }

    @inline(__always)
    public static func compareStrings(_ a: String, _ b: String) -> Int32 {
        return compareUnitOrder(a, b)
    }

    public static func mapBuilder<K, V>(_ compare: ((K, K) -> Int32)? = nil) -> SortedMapTableBuilder<K, V> {
        return SortedMapTableBuilder<K, V>(compare)
    }

    public static func setBuilder<K>(_ compare: ((K, K) -> Int32)? = nil) -> SortedSetTableBuilder<K> {
        return SortedSetTableBuilder<K>(compare)
    }
}
';

	static final ARRAY_MARKER = "/// Reference-semantics array:";
	public static final ARRAY_CLASS = "BoringArray";
	public static function arraySource(useF32:Bool = false):String {
		var src = TEST_SOURCE.substr(TEST_SOURCE.indexOf(ARRAY_MARKER));
		if (useF32) {
			src = StringTools.replace(
				src,
				"public func boringParseFloat(_ text: String) -> Double {",
				"public func boringParseFloat(_ text: String) -> Float {"
			);
			src = StringTools.replace(
				src,
				"guard let parsed = Double(trimmed), parsed.isFinite else { return .nan }", 
				"guard let parsed = Float(trimmed), parsed.isFinite else { return .nan }"
			);
		}
		return src;
	}
	public static function testHostSource():String {
		return TEST_SOURCE.substr(0, TEST_SOURCE.indexOf(ARRAY_MARKER));
	}
}

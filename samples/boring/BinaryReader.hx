package boring;

import haxe.io.Bytes;
import std.Result;
import std.Result.ResultTools;

/**
 * Cursor-based big-endian reader over an immutable byte buffer. Assembled u32
 * values keep their two's-complement bits: f64 bit parts feed FPHelper as raw
 * bits, and code points (at most 0x10FFFF) are always positive under this
 * representation.
 */
class BinaryReader {
    final bytes:Bytes;
    var offset:Int;

    public function new(bytes:Bytes) {
        this.bytes = bytes;
        offset = 0;
    }

    function ensureRemaining(length:Int):Result<Bool, VectorError> {
        if (bytes.length - offset < length) {
            return Err(UnexpectedEof);
        }
        return Ok(true);
    }

    public function readU16():Result<Int, VectorError> {
        final _ok = ResultTools.propagate(ensureRemaining(2));
        final value = (bytes.get(offset) << 8) | bytes.get(offset + 1);
        offset += 2;
        return Ok(value);
    }

    public function readU32():Result<Int, VectorError> {
        final _ok = ResultTools.propagate(ensureRemaining(4));
        final value = (bytes.get(offset) << 24) | (bytes.get(offset + 1) << 16) | (bytes.get(offset + 2) << 8) | bytes.get(offset + 3);
        offset += 4;
        return Ok(value);
    }

    public function readF64():Result<Float, VectorError> {
        final high = ResultTools.propagate(readU32());
        final low = ResultTools.propagate(readU32());
        return Ok(haxe.io.FPHelper.i64ToDouble(low, high));
    }

    public function readF32():Result<Float, VectorError> {
        final bits = ResultTools.propagate(readU32());
        return Ok(Fp32.fromBits(bits));
    }

    public function readF16():Result<Float, VectorError> {
        final bits = ResultTools.propagate(readU16());
        return Ok(Fp32.fromBits(Fp16.f16ToF32Bits(bits)));
    }

    public function readAscii(length:Int):Result<String, VectorError> {
        final _ok = ResultTools.propagate(ensureRemaining(length));
        final text = bytes.getString(offset, length);
        offset += length;
        return Ok(text);
    }

    public function remaining():Int {
        return bytes.length - offset;
    }

    public function consumed():Int {
        return offset;
    }
}

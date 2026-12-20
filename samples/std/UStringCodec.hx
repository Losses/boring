package std;

import std.Result;
import std.UStringFault;

/**
 * Non-inline validation helper for std.UString so std.UString itself stays
 * inline-only and never emits a class that collides with runtime.UString.
 */
class UStringCodec {
    public static function fromCodePoint(code:Int):Result<String, UStringFault> {
        if (code < 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF)) {
            return Err(InvalidCodePoint(code));
        }
        return Ok(UStringRT.fromCodePoint(code));
    }

    public static function fromCodePoints(codes:Array<Int>):Result<String, UStringFault> {
        for (i in 0...codes.length) {
            final code:Int = codes[i];
            if (code < 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF)) {
                return Err(InvalidCodePoint(code));
            }
        }
        return Ok(UStringRT.fromCodePoints(codes));
    }
}

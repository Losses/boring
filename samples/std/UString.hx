package std;

import std.Result;
import std.UStringFault;

/**
 * Code-point-addressed string access (docs/specs/stdlib/10-unicode-string-access.md).
 * The public functions are inline wrappers: the construction-domain checks
 * expand at each call site and return Result<String, UStringFault>
 * (Ok with the constructed string or Err(InvalidCodePoint(code))), and the
 * unchecked primitives route into the runtime package through UStringRT.
 */
class UString {
    public static inline function count(s:String):Int {
        return UStringRT.count(s);
    }

    public static inline function at(s:String, index:Int):Null<Int> {
        return UStringRT.at(s, index);
    }

    public static inline function slice(s:String, from:Int, to:Int):String {
        return UStringRT.slice(s, from, to);
    }

    public static inline function toCodePoints(s:String):Array<Int> {
        return UStringRT.toCodePoints(s);
    }

    public static inline function fromCodePoint(code:Int):Result<String, UStringFault> {
        return UStringCodec.fromCodePoint(code);
    }

    public static inline function fromCodePoints(codes:Array<Int>):Result<String, UStringFault> {
        return UStringCodec.fromCodePoints(codes);
    }
}

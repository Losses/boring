package boring;

import std.Result;

/**
 * The two value-wrapper shapes from the planned abstract-types
 * extension: an arithmetic Float wrapper and a validating String
 * wrapper. The members are deliberately consumed by ValueTypeConsumer
 * from another module.
 */
@:valueType
@:mainOnly
abstract Ic(Float) from Float {
    public inline function new(count:Float)
        this = count;

    inline function count():Float
        return this;

    public function toPx(emPx:Float):Float
        return this * emPx;

    @:op(A + B)
    static inline function plus(a:Ic, b:Ic):Ic
        return new Ic(a.count() + b.count());

    @:op(-A)
    static inline function negate(a:Ic):Ic
        return new Ic(-a.count());

    public static var ZERO:Ic = new Ic(0.0);
}

@:valueType
abstract FontFaceId(String) from String {
    public inline function new(value:String)
        this = value;

    public static function create(value:String):Result<FontFaceId, ValueError> {
        if (StringTools.trim(value) == "") {
            return Err(BlankValue);
        }
        return Ok(new FontFaceId(value));
    }

    public function toString():String
        return this;
}

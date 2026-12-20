package boring;

#if (swift_output || dart_output)
import std.Result;

/**
    A value wrapper with static members. The samples had static value-type
    fields and operator statics, so a plain static factory and a static
    member whose body returns Result were migrated from exceptions.
**/
enum ValueTypeStaticMemberError {
    Blank;
    Empty;
}

@:valueType
abstract ValueTypeStaticFace(String) from String {
    public inline function new(value:String)
        this = value;

    public static function plain(value:String):ValueTypeStaticFace
        return new ValueTypeStaticFace(value);

    public static function of(value:String):Result<ValueTypeStaticFace, ValueTypeStaticMemberError> {
        if (StringTools.trim(value) == "")
            return Err(Blank);
        return Ok(new ValueTypeStaticFace(value));
    }

    public static function units(value:String):Int
        return value.length;

    public function requireText():Result<String, ValueTypeStaticMemberError> {
        if (this.length == 0)
            return Err(Empty);
        return Ok(this);
    }

    public function toString():String
        return this;
}

class ValueTypeStaticMemberOps {
    public static function describe(raw:String):String {
        final res = ValueTypeStaticFace.of(raw);
        return switch (res) {
            case Ok(face):
                final textRes = face.requireText();
                switch (textRes) {
                    case Ok(text): text;
                    case Err(_): "";
                }
            case Err(_): "";
        };
    }

    public static function plainUnits(raw:String):Int
        return ValueTypeStaticFace.units(ValueTypeStaticFace.plain(raw).toString());

    public static function rejectsBlank(raw:String):Bool {
        final res = ValueTypeStaticFace.of(raw);
        return switch (res) {
            case Ok(_): false;
            case Err(_): true;
        };
    }
}
#else
class ValueTypeStaticMemberOps {}
#end

// expect: V20 BannedTryCatch
import std.Console;

class Case {
    static function main():Void {
        try {
            final value = 1;
            Console.log(Std.string(value));
        } catch (error:Dynamic) {
            Console.log("caught");
        }
    }
}

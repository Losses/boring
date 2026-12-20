// expect: V20 BannedTryCatch
import std.Console;
import boring.VectorException;

class Case {
    static function main():Void {
        try {
            Console.log("ok");
        } catch (error:VectorException) {
            Console.log("caught");
        }
    }
}

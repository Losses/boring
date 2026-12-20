package tests;

import boring.NullableBufFieldOps;
import std.Test;

class NullableBufFieldTests {
    @:test("a buffer field mutation opens the nullable owner with as_mut")
    public static function appendGuarded():Void {
        Test.equals("hi", NullableBufFieldOps.appendGuarded(true, "hi"));
        Test.equals("", NullableBufFieldOps.appendGuarded(false, "hi"));
    }
}

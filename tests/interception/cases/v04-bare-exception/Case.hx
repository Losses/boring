// expect: V04 BannedThrow
class Case {
    static function main():Void {
        throw new haxe.Exception("codec failed");
    }
}

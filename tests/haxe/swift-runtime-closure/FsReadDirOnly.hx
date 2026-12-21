import std.Fs;

class FsReadDirOnly {
    public static function observedValue():Int {
        return switch (Fs.readDir("/tmp/tq-swift-readdir-fixture")) {
            case Ok(names): names.length;
            case Err(_): -1;
        };
    }

    static function main():Void {}
}

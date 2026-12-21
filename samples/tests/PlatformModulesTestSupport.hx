package tests;

import std.Fs;
import std.FsError;
import std.Result;
import std.Result.ResultTools;

/**
 * Shared paths of the platform-module tests
 * (docs/specs/stdlib/17-platform-modules.md): test classes carry only
 * @:test methods, so the working directory and helpers live here.
 */
class PlatformModulesTestSupport {
    public static final DIR = "out/platform-modules";

    public static function textPath(name:String):String {
        return DIR + "/" + name + ".txt";
    }

    public static function ensureDir():Result<Bool, FsError> {
        return Fs.makeDirs(DIR);
    }

    /** True when a name occurs in the directory listing. */
    public static function hasEntry(dir:String, name:String):Result<Bool, FsError> {
        final names = ResultTools.propagate(Fs.readDir(dir));
        return Ok(containsName(names, name));
    }

    static function containsName(names:Array<String>, name:String):Bool {
        for (i in 0...names.length) {
            if (names[i] == name) {
                return true;
            }
        }
        return false;
    }

    /** `deleted`, or the FsError kind that deleteTree returned for the path. */
    public static function deleteTreeOutcome(path:String):String {
        final res = Fs.deleteTree(path);
        return switch (res) {
            case Ok(_): "deleted";
            case Err(e): kindName(e);
        };
    }

    /** The variant name of an FsError. */
    public static function kindName(error:FsError):String {
        return switch (error) {
            case NotFound(_, _, _): "NotFound";
            case PermissionDenied(_, _, _): "PermissionDenied";
            case NotDirectory(_, _, _): "NotDirectory";
            case AlreadyExists(_, _, _): "AlreadyExists";
            case InvalidInput(_, _, _): "InvalidInput";
            case IsDirectory(_, _, _): "IsDirectory";
            case Unavailable(_, _): "Unavailable";
            case Other(_, _, _): "Other";
        };
    }

    /** True when the listing is free of the dot entries. */
    public static function noDotEntries(dir:String):Result<Bool, FsError> {
        final names = ResultTools.propagate(Fs.readDir(dir));
        return Ok(hasNoDotEntries(names));
    }

    static function hasNoDotEntries(names:Array<String>):Bool {
        for (i in 0...names.length) {
            if (names[i] == "." || names[i] == "..") {
                return false;
            }
        }
        return true;
    }
}

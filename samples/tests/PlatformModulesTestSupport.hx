package tests;

import std.Fs;
import std.FsError;
import std.FsException;

/**
 * Shared paths of the platform-module tests
 * (docs/specs/stdlib/17-platform-modules.md): test classes carry only
 * @:test methods, so the working directory and helpers live here. The
 * std.Fs face has no delete, so the tests are idempotent: every run
 * writes the same fixed paths and asserts on their contents, never on
 * the total contents of a directory that earlier runs may have filled.
 */
class PlatformModulesTestSupport {
    public static final DIR = "out/platform-modules";

    public static function textPath(name:String):String {
        return DIR + "/" + name + ".txt";
    }

    public static function ensureDir():Void {
        Fs.makeDirs(DIR);
    }

    /** True when a name occurs in the directory listing. */
    public static function hasEntry(dir:String, name:String):Bool {
        final names = Fs.readDir(dir);
        for (i in 0...names.length) {
            if (names[i] == name) {
                return true;
            }
        }
        return false;
    }

    /** `deleted`, or the FsError kind that deleteTree raised for the path. */
    public static function deleteTreeOutcome(path:String):String {
        var outcome = "deleted";
        try {
            Fs.deleteTree(path);
        } catch (e:FsException) {
            outcome = kindName(e.error);
        }
        return outcome;
    }

    /** The variant name of an FsError. */
    static function kindName(error:FsError):String {
        return switch (error) {
            case NotFound(_, _, _): "NotFound";
            case PermissionDenied(_, _, _): "PermissionDenied";
            case NotDirectory(_, _, _): "NotDirectory";
            case AlreadyExists(_, _, _): "AlreadyExists";
            case InvalidInput(_, _, _): "InvalidInput";
            case IsDirectory(_, _, _): "IsDirectory";
            case Unavailable(_, _): "Unavailable";
            case Other(_, _, _): "Other";
        }
    }

    /** True when the listing is free of the dot entries. */
    public static function noDotEntries(dir:String):Bool {
        final names = Fs.readDir(dir);
        for (i in 0...names.length) {
            if (names[i] == "." || names[i] == "..") {
                return false;
            }
        }
        return true;
    }
}

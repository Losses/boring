package std;

import std.FsError;
import std.Result;

/**
 * Filesystem host edges (docs/specs/stdlib/17-platform-modules.md).
 * A platform module: each target's expression compiler lowers every
 * static call inline at the call site, and no runtime module implements
 * the class. A module that never calls std.Fs never mentions a host
 * filesystem API. Fallible operations return Result<T, FsError>
 * with FsError (FsError.hx) carrying the operation, path, and normalized
 * kind; void-effect operations return Result<Bool, FsError> with
 * Ok(true) on success. On a host with no filesystem (a browser) the
 * lowered call returns Err(Unavailable(..)); compilation always succeeds
 * and host support is decided at the call.
 */
extern class Fs {
    /** Whether a path exists. */
    public static function exists(path:String):Bool;

    /** Read a whole file as text. */
    public static function readText(path:String):Result<String, FsError>;

    /** Write text to a file, replacing any existing content. */
    public static function writeText(path:String, data:String):Result<Bool, FsError>;

    /** Append text to a file, creating it if absent. */
    public static function appendText(path:String, data:String):Result<Bool, FsError>;

    /** Create a directory and missing parents. */
    public static function makeDirs(path:String):Result<Bool, FsError>;

    /** Entry names of a directory, without the directory part. The list
        never contains "." or ".."; its order is unspecified and each host
        returns its native order. */
    public static function readDir(path:String):Result<Array<String>, FsError>;

    /** Whether a path names a directory; a missing path yields false. */
    public static function isDirectory(path:String):Bool;

    /** Delete a regular file. */
    public static function deleteFile(path:String):Result<Bool, FsError>;

    /** Delete a directory and every entry under it. Symbolic links are
        removed and never followed; a path that is not a directory returns
        Err(NotDirectory(..)). */
    public static function deleteTree(path:String):Result<Bool, FsError>;

    /** Rename a path, replacing an existing regular file destination. */
    public static function rename(from:String, to:String):Result<Bool, FsError>;
}

package registry;

import std.Fs;
import std.Path;
import std.Process;
import std.Result;
import registry.Core.InputRecord;

class Main {
    static function readDirOrThrow(path:String):Array<String> {
        final res = Fs.readDir(path);
        var out:Array<String> = [];
        var failed = false;
        switch (res) {
            case Ok(names):
                out = names;
            case Err(_):
                failed = true;
        }
        if (failed) {
            throw new CoreException(Config("readDir failed: " + path));
        }
        return out;
    }

    static function readTextOrThrow(path:String):String {
        final res = Fs.readText(path);
        var out = "";
        var failed = false;
        switch (res) {
            case Ok(text):
                out = text;
            case Err(_):
                failed = true;
        }
        if (failed) {
            throw new CoreException(Config("readText failed: " + path));
        }
        return out;
    }

    static function makeDirsOrThrow(path:String):Void {
        final res = Fs.makeDirs(path);
        var failed = false;
        switch (res) {
            case Ok(_):
                failed = false;
            case Err(_):
                failed = true;
        }
        if (failed) {
            throw new CoreException(Config("makeDirs failed: " + path));
        }
    }

    static function writeTextOrThrow(path:String, content:String):Void {
        final res = Fs.writeText(path, content);
        var failed = false;
        switch (res) {
            case Ok(_):
                failed = false;
            case Err(_):
                failed = true;
        }
        if (failed) {
            throw new CoreException(Config("writeText failed: " + path));
        }
    }

    static function readTree(root:String, rel:String, out:Array<InputRecord>):Void {
        var full = rel == "" ? root : Path.join(root, rel);
        if (Fs.isDirectory(full)) {
            var names = readDirOrThrow(full);
            for (j in 0...names.length) {
                var name = names[j];
                readTree(root, rel == "" ? name : rel + "/" + name, out);
            }
        } else
            out.push({path: rel, content: readTextOrThrow(full), inputRecord: 1});
    }

    /** The repository generator entry: reads the tree and writes the
        site. Failures raise the haxe.Exception mapping; the caller (the
        CLI host or a test) reports them. */
    public static function main():Void {
        var config = Core.parseArgs(Process.args());
        if (Fs.exists(config.output) && readDirOrThrow(config.output).length > 0)
            throw new CoreException(Config("output directory is not empty"));
        var records:Array<InputRecord> = [];
        if (!Fs.exists(config.tree))
            throw new CoreException(Config(config.tree + ": missing tree"));
        readTree(config.tree, "", records);
        var files = Core.generate(records, config);
        for (j in 0...files.length) {
            var file = files[j];
            var p = Path.join(config.output, file.path);
            makeDirsOrThrow(Path.dirname(p));
            writeTextOrThrow(p, file.content);
        }
    }
}

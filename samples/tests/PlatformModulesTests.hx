package tests;

import boring.PlatformOps;
import boring.ProcessOps;
import std.Env;
import std.Fs;
import std.Path;
import std.Test;
import tests.PlatformModulesTestSupport;

/**
 * Cross-target semantics of the platform modules and std.Path
 * (docs/specs/stdlib/17-platform-modules.md). The file operations run in
 * out/platform-modules/, which every target's test command can write from
 * the repository root. `std.Env.set` mutates a per-process environment
 * view: on hosts with a mutable process environment (node, Rust, Swift)
 * the native entry changes, and on hosts whose environment is read-only
 * (the JVM and the Dart VM) the compiler emits a process-local overlay
 * seeded from the host environment, so the set/remove round trip is
 * observable everywhere and the five targets agree.
 */
class PlatformModulesTests {
    @:test("std.Process runs a child with cwd and environment and std.Fs deletes its output", except = ["haxe"])
    public static function childProcessAndDelete():Void {
        switch (ProcessOps.hostProbe()) {
            case Ok(ok): Test.equals(true, ok);
            case Err(e): Test.fail("hostProbe failed: " + PlatformModulesTestSupport.kindName(e));
        }
    }

    @:test("std.Fs write append and read round-trip")
    public static function fsRoundTrip():Void {
        switch (PlatformModulesTestSupport.ensureDir()) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("ensureDir failed: " + PlatformModulesTestSupport.kindName(e));
        }
        final path = PlatformModulesTestSupport.textPath("roundtrip");
        switch (PlatformOps.writeAppendRead(path, "first", "second")) {
            case Ok(text): Test.equals("firstsecond", text);
            case Err(e): Test.fail("writeAppendRead failed: " + PlatformModulesTestSupport.kindName(e));
        }
        Test.equals(true, Fs.exists(path));
        Test.equals(true, Fs.isDirectory(PlatformModulesTestSupport.DIR));
    }

    @:test("std.Fs rename replaces an existing file")
    public static function fsRenameReplace():Void {
        switch (PlatformModulesTestSupport.ensureDir()) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("ensureDir failed: " + PlatformModulesTestSupport.kindName(e));
        }
        final source = PlatformModulesTestSupport.textPath("rename-source");
        final destination = PlatformModulesTestSupport.textPath("rename-destination");
        switch (Fs.writeText(source, "new content")) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("writeText source failed: " + PlatformModulesTestSupport.kindName(e));
        }
        switch (Fs.writeText(destination, "old content")) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("writeText destination failed: " + PlatformModulesTestSupport.kindName(e));
        }
        switch (Fs.rename(source, destination)) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("rename failed: " + PlatformModulesTestSupport.kindName(e));
        }
        Test.equals(false, Fs.exists(source));
        switch (Fs.readText(destination)) {
            case Ok(text): Test.equals("new content", text);
            case Err(e): Test.fail("readText failed: " + PlatformModulesTestSupport.kindName(e));
        }
    }

    @:test("std.Fs deleteTree removes a directory and every entry under it")
    public static function fsDeleteTree():Void {
        switch (PlatformModulesTestSupport.ensureDir()) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("ensureDir failed: " + PlatformModulesTestSupport.kindName(e));
        }
        final root = PlatformModulesTestSupport.DIR + "/delete-tree";
        switch (Fs.makeDirs(root + "/a/b")) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("makeDirs failed: " + PlatformModulesTestSupport.kindName(e));
        }
        switch (Fs.writeText(root + "/top.txt", "top")) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("writeText top failed: " + PlatformModulesTestSupport.kindName(e));
        }
        switch (Fs.writeText(root + "/a/b/leaf.txt", "leaf")) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("writeText leaf failed: " + PlatformModulesTestSupport.kindName(e));
        }
        Test.equals("deleted", PlatformModulesTestSupport.deleteTreeOutcome(root));
        Test.equals(false, Fs.exists(root));
    }

    @:test("std.Fs deleteTree refuses a regular file", except = ["haxe"])
    public static function fsDeleteTreeFile():Void {
        switch (PlatformModulesTestSupport.ensureDir()) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("ensureDir failed: " + PlatformModulesTestSupport.kindName(e));
        }
        final file = PlatformModulesTestSupport.textPath("delete-tree-file");
        switch (Fs.writeText(file, "kept")) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("writeText failed: " + PlatformModulesTestSupport.kindName(e));
        }
        Test.equals("NotDirectory", PlatformModulesTestSupport.deleteTreeOutcome(file));
        switch (Fs.readText(file)) {
            case Ok(text): Test.equals("kept", text);
            case Err(e): Test.fail("readText failed: " + PlatformModulesTestSupport.kindName(e));
        }
    }

    @:test("std.Fs deleteTree reports a missing path as NotFound", except = ["haxe"])
    public static function fsDeleteTreeMissing():Void {
        final missing = PlatformModulesTestSupport.DIR + "/delete-tree-missing";
        Test.equals(false, Fs.exists(missing));
        Test.equals("NotFound", PlatformModulesTestSupport.deleteTreeOutcome(missing));
    }

    @:test("std.Fs makeDirs creates a nested directory")
    public static function fsMakeDirs():Void {
        switch (PlatformModulesTestSupport.ensureDir()) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("ensureDir failed: " + PlatformModulesTestSupport.kindName(e));
        }
        final nested = PlatformModulesTestSupport.DIR + "/a/b/c";
        switch (PlatformOps.makeDirsCheck(nested)) {
            case Ok(ok): Test.equals(true, ok);
            case Err(e): Test.fail("makeDirsCheck failed: " + PlatformModulesTestSupport.kindName(e));
        }
        Test.equals(true, Fs.isDirectory(PlatformModulesTestSupport.DIR + "/a/b"));
    }

    @:test("std.Fs isDirectory reports a missing path as false")
    public static function fsIsDirectoryMissing():Void {
        // The guard pins that the path is missing, so the assertion
        // below measures the missing-path ruling and not a stray directory.
        final missing = PlatformModulesTestSupport.DIR + "/definitely-missing-directory";
        Test.equals(false, Fs.exists(missing));
        Test.equals(false, Fs.isDirectory(missing));
    }

    @:test("std.Fs readDir omits the dot entries")
    public static function fsReadDir():Void {
        switch (PlatformModulesTestSupport.ensureDir()) {
            case Ok(_): Test.ok(true);
            case Err(e): Test.fail("ensureDir failed: " + PlatformModulesTestSupport.kindName(e));
        }
        switch (PlatformModulesTestSupport.noDotEntries(PlatformModulesTestSupport.DIR)) {
            case Ok(ok): Test.equals(true, ok);
            case Err(e): Test.fail("noDotEntries failed: " + PlatformModulesTestSupport.kindName(e));
        }
        Test.equals(true, Fs.exists(PlatformModulesTestSupport.DIR));
    }

    @:test("std.Env set and remove are observable through get")
    public static function envRoundTrip():Void {
        final key = "BORING_PLATFORM_TEST_KEY";
        Test.equals("value|<absent>", PlatformOps.envRoundTrip(key, "value"));
    }

    @:test("std.Env get reports an absent entry as null")
    public static function envAbsent():Void {
        Test.equals("<absent>", PlatformOps.envGet("BORING_PLATFORM_TEST_ABSENT"));
    }

    @:test("std.Path normalizes mixed separators and dot segments")
    public static function pathNormalize():Void {
        Test.equals("a/b/c", PlatformOps.normalize("a\\b/c"));
        Test.equals("a/c", PlatformOps.normalize("a/./b/../c"));
        Test.equals("../b", PlatformOps.normalize("a/../../b"));
        Test.equals("/b", PlatformOps.normalize("/a/../b"));
        Test.equals("C:/b", PlatformOps.normalize("C:\\a\\..\\b"));
        Test.equals("C:/", PlatformOps.normalize("C:\\a\\..\\"));
        Test.equals("a/b", PlatformOps.join("a", "b"));
        Test.equals("/abs", PlatformOps.join("a", "/abs"));
        Test.equals("C:/win", PlatformOps.join("a", "C:/win"));
    }

    @:test("std.Path dirname follows the kind table")
    public static function pathDirname():Void {
        Test.equals(".", PlatformOps.dirname("."));
        Test.equals(".", PlatformOps.dirname(""));
        Test.equals("/", PlatformOps.dirname("/"));
        Test.equals("C:/", PlatformOps.dirname("C:/a"));
        Test.equals("a/b", PlatformOps.dirname("a/b/c"));
        Test.equals(".", PlatformOps.dirname("a"));
        // The spec's own kind-table examples: UNC keeps its root and
        // never strips it, a drive-absolute root keeps its separator,
        // and a root-relative path stops at its root.
        Test.equals("//s/share", PlatformOps.dirname("//s/share/a"));
        Test.equals("//s/share", PlatformOps.dirname("\\\\s\\share\\a"));
        Test.equals("/", PlatformOps.dirname("/a"));
        Test.equals("//s/share", PlatformOps.dirname("//s/share"));
    }

    @:test("std.Path normalize follows the kind table")
    public static function pathNormalizeKinds():Void {
        // Device paths return verbatim: after \\?\ Win32 accepts no
        // separator translation and no dot resolution.
        Test.equals("\\\\?\\C:\\x", PlatformOps.normalize("\\\\?\\C:\\x"));
        Test.equals("\\\\?\\C:\\a\\..\\x", PlatformOps.normalize("\\\\?\\C:\\a\\..\\x"));
        // A UNC root survives; dot segments resolve above it and drop
        // at the root.
        Test.equals("//s/share/b", PlatformOps.normalize("//s/share/a/../b"));
        Test.equals("//s/share", PlatformOps.normalize("//s/share/a/../.."));
        // Drive-relative text stays untouched beyond separator
        // translation (per-drive cwd is host state a string layer
        // does not have).
        Test.equals("C:a/../b", PlatformOps.normalize("C:a\\..\\b"));
        // POSIX double slash keeps its leading pair.
        Test.equals("//a/b", PlatformOps.normalize("//a/b"));
    }

    @:test("std.Path join keeps absolute and device seconds")
    public static function pathJoinKinds():Void {
        Test.equals("\\\\?\\C:\\x", PlatformOps.join("a", "\\\\?\\C:\\x"));
        Test.equals("//s/share", PlatformOps.join("a", "//s/share"));
        Test.equals("C:/win", PlatformOps.join("a", "C:/win"));
        Test.equals("/abs", PlatformOps.join("a", "/abs"));
        Test.equals("a/b", PlatformOps.join("a", "b"));
    }

    @:test("std.Path expandHome reads HOME through std.Env")
    public static function pathExpandHome():Void {
        final original = Env.get("HOME");
        Env.set("HOME", "/home/probe");
        Test.equals("/home/probe", Path.expandHome("~"));
        Test.equals("/home/probe/x", Path.expandHome("~/x"));
        Test.equals("/home/probe", Path.expandHome("~\\"));
        Test.equals("/abs", Path.expandHome("/abs"));
        if (original != null) {
            Env.set("HOME", original);
        } else {
            Env.remove("HOME");
        }
    }
}

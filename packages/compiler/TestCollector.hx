#if macro
import haxe.macro.Context;
import haxe.macro.Expr;
import haxe.macro.Type;
import sys.FileSystem;
import sys.io.File;

/**
 * Macro collector for in-source @:test declarations across the reference tree
 * (docs/specs/features/19-testing.md).
 *
 * Scans all modules under the guarded test directories, verifies compile-time
 * requirements for test functions (public static, no arguments, returns Void),
 * and generates the runner main under out/haxe/TestMain.hx.
 */
class TestCollector {
    /**
        Escapes a runner name for embedding inside a double-quoted string
        literal in generated source.
    **/
    static function escapeName(s:String):String {
        final buf = new StringBuf();
        for (i in 0...s.length) {
            final c = s.charAt(i);
            if (c == '"')
                buf.add('\\"');
            else if (c == "\\")
                buf.add("\\\\");
            else if (c == "\n")
                buf.add("\\n");
            else if (c == "\r")
                buf.add("\\r");
            else if (c == "\t")
                buf.add("\\t");
            else
                buf.add(c);
        }
        return buf.toString();
    }

    public static function generate(outDir:String = "out/haxe", extraTestDirs:Array<String> = null, mainName:String = "TestMain"):Void {
        if (extraTestDirs == null)
            extraTestDirs = [];

        // Collection is deferred to after typing. During the --macro phase,
        // Context.getModule forces lazy completion of modules and corrupts the
        // typer cache for modules that read an interface (get, never) property
        // (Haxe 4.3.7, "Could not resolve accessor"); the same failure mode the
        // follow-based validation path avoids a few lines below. After the main
        // typing pass, every module is already complete and getModule returns
        // it without forcing a re-entry into the typer. The generated files are
        // still written to disk before haxe exits, so the two-invocation
        // order (the haxe bundle's generation then test-main.hxml) is preserved.
        final testDirs = ["samples/tests"].concat(extraTestDirs);
        Context.onAfterTyping(function(_modules:Array<ModuleType>) {
            final tests:Array<{
                id:String,
                name:String,
                moduleName:String,
                className:String,
                fieldName:String,
                excluded:Bool
            }> = [];

            for (testDir in testDirs) {
                if (FileSystem.exists(testDir) && FileSystem.isDirectory(testDir)) {
                    final files = FileSystem.readDirectory(testDir);
                    files.sort(Reflect.compare);
                    for (file in files) {
                        if (!StringTools.endsWith(file, ".hx")) {
                            continue;
                        }
                        final baseName = file.substr(0, file.length - 3);
                        final pkg = testDir.substr("samples/".length).split("/").join(".");
                        final moduleName = pkg + "." + baseName;
                        final types = try {
                            Context.getModule(moduleName);
                        } catch (e:Dynamic) {
                            continue;
                        }

                        for (t in types) {
                            switch (t) {
                                case TInst(c, _):
                                    final cls = c.get();
                                    final statics = cls.statics.get().copy();
                                    statics.sort((a, b) -> Reflect.compare(Context.getPosInfos(a.pos).min, Context.getPosInfos(b.pos).min));

                                    for (field in statics) {
                                        if (!field.meta.has(":test")) {
                                            continue;
                                        }
                                        final id = cls.module + "." + field.name;

                                        // Validate public static Void -> Void.
                                        // Match the declared signature directly: Context.follow during
                                        // the --macro phase forces lazy completion of modules with
                                        // @:build or static self-referencing initializers and corrupts
                                        // the typer cache (Haxe 4.3.7), so follow is not used here.
                                        if (!field.isPublic) {
                                            Context.error("Test function " + id + " must be public", field.pos);
                                        }

                                        final ftype = field.type;
                                        switch (ftype) {
                                            case TFun(args, ret):
                                                var isVoid = switch (ret) {
                                                    case TAbstract(a, _): a.get().name == "Void";
                                                    case TEnum(e, params): e.get().module == "std.Result" && e.get().name == "Result" && params.length == 2;
                                                    case _: false;
                                                };
                                                if (args.length != 0 || !isVoid) {
                                                    Context.error("Test function " + id + " must take no arguments and return Void or std.Result<T, E>", field.pos);
                                                }
                                            case TLazy(l):
                                                // Do not force lazy resolution here. Calling l() re-enters
                                                // the typer for the module and, for modules that read a
                                                // (get, never) property through an interface receiver, hits
                                                // Haxe 4.3.7 "Could not resolve accessor" and aborts the
                                                // whole generation. The function signature has already been
                                                // validated by the compiler when the module was typed.
                                            case _:
                                                Context.error("Test function " + id + " must be a function", field.pos);
                                        }

                                        var desc:Null<String> = null;
                                        for (entry in field.meta.extract(":test")) {
                                            if (entry.params != null && entry.params.length > 0) {
                                                switch (entry.params[0].expr) {
                                                    case EConst(CString(sv)): desc = sv;
                                                    case _:
                                                }
                                            }
                                        }

                                        TestApplicability.validate(field);

                                        final runnerName = desc != null ? id + ": " + desc : id;
                                        tests.push({
                                            id: id,
                                            name: runnerName,
                                            moduleName: cls.module,
                                            className: cls.name,
                                            fieldName: field.name,
                                            excluded: TestApplicability.isExcluded(field, "haxe")
                                        });
                                    }
                                case _:
                            }
                        }
                    }
                }
            }
            if (!FileSystem.exists(outDir)) {
                FileSystem.createDirectory(outDir);
            }

            final testCallLines:Array<String> = [];
            for (t in tests) {
                if (t.excluded) {
                    // The test declares this target in its except argument:
                    // the runner does not execute the body and writes the
                    // not-applicable record instead, so the id stays in the
                    // cross-target set (feature spec 19).
                    testCallLines.push('        recordResult("' + t.id + '", "' + escapeName(t.name) + '", "not_applicable", null);');
                    continue;
                }
                // The call target is the module path: a module name resolves
                // only its main class, so a test on a secondary class of the
                // module needs the module-qualified form module.ClassName.
                final callTarget = t.moduleName == t.className ? t.moduleName : t.moduleName + "." + t.className;
                testCallLines.push('        try {');
                testCallLines.push('            std.Test.run("' + t.id + '", "' + escapeName(t.name) + '", function() { ' + callTarget + '.' + t.fieldName
                    + '(); });');
                testCallLines.push('        } catch (e:haxe.Exception) {');
                testCallLines.push('            failures++;');
                testCallLines.push('            std.Console.log(e.message);');
                testCallLines.push('        } catch (e:Dynamic) {');
                testCallLines.push('            failures++;');
                testCallLines.push('            std.Console.log(Std.string(e));');
                testCallLines.push('        }');
            }

            final runnerSource = 'package;

import runtime.Graphemes;
import runtime.SortedTable;
import runtime.TestCore;
import runtime.UString;
import std.Env;
import std.Fs;
import std.FsError;
import std.Path;
import std.Result;
import std.UStringException;
import std.UStringFault;

class $mainName {
    static var failures:Int = 0;

    static function recordResult(id:String, name:String, verdict:String, message:Null<String>):Void {
        var envPath = Env.get("BORING_TEST_RESULTS");
        var filePath = envPath != null && envPath.length > 0 ? envPath : "out/test-results/haxe.jsonl";
        var jsonLine = verdict == "not_applicable"
            ? TestCore.notApplicableLine(id, name)
            : TestCore.resultLine(id, name, verdict == "fail", message != null ? message : "");
        var dir = Path.dirname(filePath);
        if (dir != null && dir != "" && dir != ".") {
            try {
                Fs.makeDirs(dir);
            } catch (_:Dynamic) {}
        }
        Fs.appendText(filePath, jsonLine);
    }

    static function formatValue(v:Dynamic):String {
        if (v == null) return "null";
        if (Std.isOfType(v, Bool)) return TestCore.formatBool(v);
        if (Std.isOfType(v, Int)) return TestCore.formatInt(v);
        if (Std.isOfType(v, Float)) return TestCore.formatFloat(v);
        if (Std.isOfType(v, String)) {
            return \'"\' + TestCore.escapeJson(v) + \'"\';
        }
        if (Std.isOfType(v, haxe.io.Bytes)) {
            return TestCore.formatBytes(cast v);
        }
        if (Std.isOfType(v, Array)) {
            var arr:Array<Dynamic> = cast v;
            var parts = [for (elem in arr) formatValue(elem)];
            return "[" + parts.join(", ") + "]";
        }
        if (Type.getEnum(v) != null) {
            var enumName = Type.enumConstructor(v);
            var params = Type.enumParameters(v);
            if (params == null || params.length == 0) {
                return enumName;
            } else {
                var parts = [for (p in params) formatValue(p)];
                return enumName + "(" + parts.join(", ") + ")";
            }
        }
        var fields = Reflect.fields(v);
        if (fields != null) {
            var parts = [for (f in fields) f + ": " + formatValue(Reflect.field(v, f))];
            return "{" + parts.join(", ") + "}";
        }
        return Std.string(v);
    }

    static function deepEquals(a:Dynamic, b:Dynamic):Bool {
        if (a == null && b == null) return true;
        if (a == null || b == null) return false;
        if (Std.isOfType(a, Bool) && Std.isOfType(b, Bool)) return a == b;
        if (Std.isOfType(a, Int) && Std.isOfType(b, Int)) return a == b;
        if (Std.isOfType(a, Float) && Std.isOfType(b, Float)) {
            if (Math.isNaN(a) || Math.isNaN(b)) return false;
            return a == b;
        }
        if (Std.isOfType(a, String) && Std.isOfType(b, String)) return a == b;
        if (Std.isOfType(a, haxe.io.Bytes) && Std.isOfType(b, haxe.io.Bytes)) {
            var ba:haxe.io.Bytes = cast a;
            var bb:haxe.io.Bytes = cast b;
            if (ba.length != bb.length) return false;
            for (i in 0...ba.length) {
                if (ba.get(i) != bb.get(i)) return false;
            }
            return true;
        }
        if (Std.isOfType(a, Array) && Std.isOfType(b, Array)) {
            var aa:Array<Dynamic> = cast a;
            var ab:Array<Dynamic> = cast b;
            if (aa.length != ab.length) return false;
            for (i in 0...aa.length) {
                if (!deepEquals(aa[i], ab[i])) return false;
            }
            return true;
        }
        if (Type.getEnum(a) != null && Type.getEnum(b) != null) {
            if (Type.getEnum(a) != Type.getEnum(b)) return false;
            if (Type.enumConstructor(a) != Type.enumConstructor(b)) return false;
            var pa = Type.enumParameters(a);
            var pb = Type.enumParameters(b);
            if (pa.length != pb.length) return false;
            for (i in 0...pa.length) {
                if (!deepEquals(pa[i], pb[i])) return false;
            }
            return true;
        }
        var fa = Reflect.fields(a);
        var fb = Reflect.fields(b);
        if (fa != null && fb != null) {
            if (fa.length != fb.length) return false;
            for (f in fa) {
                if (!Reflect.hasField(b, f)) return false;
                if (!deepEquals(Reflect.field(a, f), Reflect.field(b, f))) return false;
            }
            return true;
        }
        return a == b;
    }

    static function bootstrap():Void {
        var testObj = {
            run: function(id:String, name:String, body:()->Void):Void {
                TestPlatform.currentId = id;
                try {
                    body();
                    TestPlatform.currentId = null;
                    recordResult(id, name, "pass", null);
                } catch (e:haxe.Exception) {
                    TestPlatform.currentId = null;
                    recordResult(id, name, "fail", e.message);
                    throw e;
                } catch (e:Dynamic) {
                    TestPlatform.currentId = null;
                    var msg = Std.string(e);
                    recordResult(id, name, "fail", msg);
                    throw new haxe.Exception(msg);
                }
            },
            ok: function(condition:Bool, message:Null<String> = null):Void {
                TestCore.ok(condition, message != null ? message : "");
            },
            equals: function(expected:Dynamic, actual:Dynamic, message:Null<String> = null):Void {
                if (!deepEquals(expected, actual)) {
                    TestCore.reportFailure(message != null ? message : "", formatValue(expected), formatValue(actual));
                }
            },
            equalsFloat: function(expected:Float, actual:Float, tolerance:Float, message:Null<String> = null):Void {
                TestCore.equalsFloatTolerance(expected, actual, tolerance, message != null ? message : "");
            },
            expectErr: function(res:Dynamic, message:Null<String> = null):Dynamic {
                return switch (cast(res, std.Result<Dynamic, Dynamic>)) {
                    case Err(e): e;
                    case Ok(_):
                        TestCore.fail(message != null && message != "" ? message : "expected Err, got Ok");
                        null;
                };
            },
            fail: function(message:String):Void {
                TestCore.fail(message);
            }
        };
        js.Syntax.code("globalThis.__test_shim = {0}", testObj);
        js.Syntax.code("globalThis.FunctionalOracle = {0}", FunctionalOracle);
        js.Syntax.code("globalThis.std = globalThis.std || {}; globalThis.std.StringBuf = {0};", StringBufOracle);
        js.Syntax.code("globalThis.std.UStringRT = {0};", UString);
        js.Syntax.code("globalThis.std.UStringPlatform = {0};", UStringPlatform);
        js.Syntax.code("globalThis.std.Graphemes = {0};", Graphemes);
        js.Syntax.code("globalThis.std.TestPlatform = {0};", TestPlatform);
        // stdlib/19: the mutable hash map is a target-native extern with no
        // runtime resident, so the stage-one JS host binds the structural-key
        // oracle beside the other std faces (the plain Haxe JS backend emits
        // new std.HashMap() as an unbound native reference).
        js.Syntax.code("globalThis.std = globalThis.std || {}; globalThis.std.HashMap = {0};", HashMapOracle);
        js.Syntax.code("globalThis.__runtime_sorted_table = {0};", SortedTable);
        js.Syntax.code("globalThis.std = globalThis.std || {};", null);
        // stdlib/17 platform modules on the stage-one JS host: node backs
        // the std.Env and std.Fs faces the transpiled targets lower
        // inline. A missing key reads as null (the direct Null<String>
        // match); the fs operations raise the haxe.Exception mapping with
        // the path and the host error text.
        var envOracle = {
            get: function(k:String):Null<String> {
                var v:Dynamic = js.Syntax.code(\'process.env[{0}]\', k);
                return v == null ? null : Std.string(v);
            },
            set: function(k:String, v:String):Void {
                js.Syntax.code(\'process.env[{0}] = {1}\', k, v);
            },
            remove: function(k:String):Void {
                js.Syntax.code(\'delete process.env[{0}]\', k);
            }
        };
        js.Syntax.code(\'globalThis.std.Env = {0};\', envOracle);
        var nodeFs:Dynamic = js.Syntax.code(\'require("node:fs")\');
        var fsErr = function(op:String, p:String, e:Dynamic):Dynamic {
            var detail = Std.string(e);
            var code:Dynamic = js.Syntax.code(\'{0} && {0}.code\', e);
            var err:FsError = if (code == "ENOENT") NotFound(op, p, detail)
                else if (code == "ENOTDIR") NotDirectory(op, p, detail)
                else if (code == "EACCES" || code == "EPERM") PermissionDenied(op, p, detail)
                else if (code == "EEXIST") AlreadyExists(op, p, detail)
                else if (code == "EINVAL" || code == "ENAMETOOLONG") InvalidInput(op, p, detail)
                else if (code == "EISDIR") IsDirectory(op, p, detail)
                else Other(op, p, detail);
            return Err(err);
        };
        var fsOracle = {
            exists: function(p:String):Bool {
                return cast nodeFs.existsSync(p);
            },
            readText: function(p:String):Result<String, FsError> {
                try {
                    return Ok(cast nodeFs.readFileSync(p, "utf8"));
                } catch (e:Dynamic) {
                    return fsErr("readText", p, e);
                }
            },
            writeText: function(p:String, data:String):Result<Bool, FsError> {
                try {
                    nodeFs.writeFileSync(p, data, "utf8");
                    return Ok(true);
                } catch (e:Dynamic) {
                    return fsErr("writeText", p, e);
                }
            },
            appendText: function(p:String, data:String):Result<Bool, FsError> {
                try {
                    nodeFs.appendFileSync(p, data, "utf8");
                    return Ok(true);
                } catch (e:Dynamic) {
                    return fsErr("appendText", p, e);
                }
            },
            makeDirs: function(p:String):Result<Bool, FsError> {
                try {
                    nodeFs.mkdirSync(p, {recursive: true});
                    return Ok(true);
                } catch (e:Dynamic) {
                    return fsErr("makeDirs", p, e);
                }
            },
            readDir: function(p:String):Result<Array<String>, FsError> {
                try {
                    return Ok(cast nodeFs.readdirSync(p));
                } catch (e:Dynamic) {
                    return fsErr("readDir", p, e);
                }
            },
            isDirectory: function(p:String):Bool {
                try {
                    var st:Dynamic = nodeFs.statSync(p);
                    return cast st.isDirectory();
                } catch (e:Dynamic) {
                    return false;
                }
            },
            rename: function(from:String, to:String):Result<Bool, FsError> {
                try {
                    nodeFs.renameSync(from, to);
                    return Ok(true);
                } catch (e:Dynamic) {
                    return fsErr("rename", from, e);
                }
            },
            deleteFile: function(p:String):Result<Bool, FsError> {
                try {
                    nodeFs.unlinkSync(p);
                    return Ok(true);
                } catch (e:Dynamic) {
                    return fsErr("deleteFile", p, e);
                }
            },
            deleteTree: function(p:String):Result<Bool, FsError> {
                var st:Dynamic = null;
                try {
                    st = nodeFs.lstatSync(p);
                } catch (e:Dynamic) {
                    return fsErr("deleteTree", p, e);
                }
                if (!st.isDirectory()) {
                    return Err(NotDirectory("deleteTree", p, "ENOTDIR"));
                }
                try {
                    nodeFs.rmSync(p, {recursive: true});
                    return Ok(true);
                } catch (e:Dynamic) {
                    return fsErr("deleteTree", p, e);
                }
            }
        };
        js.Syntax.code(\'globalThis.std.Fs = {0};\', fsOracle);
        js.Syntax.code(\'globalThis.std.Process = globalThis.std.Process || {}; globalThis.std.Process.args = {0};\',
            function():Array<String> return js.Syntax.code(\'process.argv.slice(2)\'));
        js.Syntax.code("
            function jsCompare(a, b) {
                if (a === b) return 0;
                // Spec 16 rule 6: a null sorts before every non-null value.
                if (a === null) return -1;
                if (b === null) return 1;
                let ta = typeof a;
                let tb = typeof b;
                if (ta === \\\"number\\\" && tb === \\\"number\\\") {
                    return a - b;
                }
                if (ta === \\\"string\\\" && tb === \\\"string\\\") {
                    return a < b ? -1 : (a > b ? 1 : 0);
                }
                if (ta === \\\"boolean\\\" && tb === \\\"boolean\\\") {
                    return a === b ? 0 : (a ? 1 : -1);
                }
                // Spec 16 rule 5: element-wise, then the shorter prefix first.
                if (Array.isArray(a) && Array.isArray(b)) {
                    let shared = a.length < b.length ? a.length : b.length;
                    for (let i = 0; i < shared; i++) {
                        let cmp = jsCompare(a[i], b[i]);
                        if (cmp !== 0) return cmp;
                    }
                    return a.length - b.length;
                }
                if (ta === \\\"object\\\" && tb === \\\"object\\\" && a !== null && b !== null) {
                    // Spec 16 orders enum values by constructor
                    // declaration order, which the haxe JS runtime
                    // stores as _hx_index. The member walk below
                    // would order them by _hx_name instead, an
                    // accident of key insertion order.
                    if (typeof a.__enum__ === \\\"string\\\" && typeof b.__enum__ === \\\"string\\\" && a.__enum__ === b.__enum__ && a._hx_index !== b._hx_index) {
                        return a._hx_index - b._hx_index;
                    }
                    let keysA = Object.keys(a);
                    for (let i = 0; i < keysA.length; i++) {
                        let k = keysA[i];
                        let cmp = jsCompare(a[k], b[k]);
                        if (cmp !== 0) return cmp;
                    }
                    return 0;
                }
                return 0;
            }
            class JsFunctional {
                static forEach(arr, fn) {
                    for (let i = 0; i < arr.length; i++) {
                        fn(arr[i]);
                    }
                }
                static associate(arr, fn) {
                    let builder = globalThis.std.SortedMap.builder();
                    for (let i = 0; i < arr.length; i++) {
                        let entry = fn(arr[i]);
                        builder.put(entry.key, entry.value);
                    }
                    return builder.build();
                }
                static sortedBy(arr, keyFn) {
                    let copy = arr.slice();
                    let indexed = [];
                    for (let i = 0; i < copy.length; i++) {
                        indexed.push({item: copy[i], key: keyFn(copy[i]), idx: i});
                    }
                    indexed.sort((a, b) => {
                        let cmp = jsCompare(a.key, b.key);
                        return cmp !== 0 ? cmp : a.idx - b.idx;
                    });
                    let result = [];
                    for (let i = 0; i < indexed.length; i++) {
                        result.push(indexed[i].item);
                    }
                    return result;
                }
                static mapNotNull(arr, fn) {
                    let result = [];
                    for (let i = 0; i < arr.length; i++) {
                        let v = fn(arr[i]);
                        if (v !== null && v !== undefined) {
                            result.push(v);
                        }
                    }
                    return result;
                }
                static groupBy(arr, fn) {
                    let builder = globalThis.std.SortedMap.builder();
                    for (let i = 0; i < arr.length; i++) {
                        let entry = fn(arr[i]);
                        let bucket = builder.get(entry.key);
                        if (bucket === null) {
                            bucket = [];
                            builder.put(entry.key, bucket);
                        }
                        bucket.push(entry.value);
                    }
                    return builder.build();
                }
            }
            globalThis.__functional_shim = JsFunctional;
            const oracle = globalThis.FunctionalOracle;
            if (oracle) {
                JsFunctional.any = oracle.any;
                JsFunctional.all = oracle.all;
                JsFunctional.firstOrNull = oracle.firstOrNull;
                JsFunctional.sumOfInt = oracle.sumOfInt;
                JsFunctional.sumOfFloat = oracle.sumOfFloat;
                JsFunctional.flatMap = oracle.flatMap;
            }
            globalThis.std = globalThis.std || {};
            globalThis.std.Functional = JsFunctional;
            globalThis.std.SortedMap = { builder: () => globalThis.__runtime_sorted_table.mapBuilder(jsCompare) };
            globalThis.std.SortedSet = { builder: () => globalThis.__runtime_sorted_table.setBuilder(jsCompare) };
        ");
    }

    public static function main():Void {
        bootstrap();
'
                + testCallLines.join("\n")
                + '
        if (failures > 0) {
            std.Process.exit(1);
        }
    }
}

@:expose("FunctionalOracle")
class FunctionalOracle {
    public static function any<T>(arr:Array<T>, fn:(item:T) -> Bool):Bool {
        return Lambda.exists(arr, fn);
    }

    public static function all<T>(arr:Array<T>, fn:(item:T) -> Bool):Bool {
        return Lambda.foreach(arr, fn);
    }

    public static function firstOrNull<T>(arr:Array<T>, fn:(item:T) -> Bool):Null<T> {
        return Lambda.find(arr, fn);
    }

    public static function sumOfInt<T>(arr:Array<T>, fn:(item:T) -> Int):Int {
        return Lambda.fold(arr, function(item:T, acc:Int):Int return acc + fn(item), 0);
    }

    public static function sumOfFloat<T>(arr:Array<T>, fn:(item:T) -> Float):Float {
        return Lambda.fold(arr, function(item:T, acc:Float):Float return acc + fn(item), 0.0);
    }

    public static function flatMap<T, R>(arr:Array<T>, fn:(item:T) -> Iterable<Dynamic>):Dynamic {
        return Lambda.flatMap(arr, fn);
    }
}

@:expose("StringBufOracle")
class StringBufOracle {
    var buf:StringBuf;

    public function new() {
        this.buf = new StringBuf();
    }

    public function add(part:String):Void {
        // stdlib/08 boundary check: a nonempty part that strands a held
        // lead faults; one trailing toString snapshot per checked call.
        final content = this.buf.toString();
        final tail = content.length > 0 ? content.charCodeAt(content.length - 1) : -1;
        if (tail >= 55296 && tail <= 56319 && part.length > 0) {
            final head = part.charCodeAt(0);
            if (!(head >= 56320 && head <= 57343)) {
                throw new UStringException(UnpairedSurrogate(tail));
            }
        }
        this.buf.add(part);
    }

    public function addChar(codeUnit:Int):Void {
        // stdlib/08 pairing check: a trail needs a held lead, any other
        // unit needs the absence of one.
        final content = this.buf.toString();
        final tail = content.length > 0 ? content.charCodeAt(content.length - 1) : -1;
        final heldLead = tail >= 55296 && tail <= 56319;
        if (codeUnit >= 56320 && codeUnit <= 57343) {
            if (!heldLead) {
                throw new UStringException(UnpairedSurrogate(codeUnit));
            }
        } else if (heldLead) {
            throw new UStringException(UnpairedSurrogate(tail));
        }
        this.buf.addChar(codeUnit);
    }

    public function get_length():Int {
        return this.buf.length;
    }

    public function toString():String {
        // stdlib/08 dangling-lead check: the trailing lead has no trail.
        final content = this.buf.toString();
        final tail = content.length > 0 ? content.charCodeAt(content.length - 1) : -1;
        if (tail >= 55296 && tail <= 56319) {
            throw new UStringException(UnpairedSurrogate(tail));
        }
        return content;
    }
}

@:expose("HashMapOracle")
class HashMapOracle<K, V> {
    // stdlib/19 oracle face for the JS host: entries live in parallel
    // arrays and keys compare structurally, matching the std.HashMap
    // dictKey contract (dataClass and struct keys compare by content,
    // not by reference).
    var keys:Array<Dynamic>;
    var values:Array<Dynamic>;

    public function new() {
        this.keys = [];
        this.values = [];
    }

    function slot(key:K):Int {
        for (i in 0...keys.length) {
            if (keyEquals(keys[i], key)) return i;
        }
        return -1;
    }

    public function get(key:K):Null<V> {
        final i = slot(key);
        return i < 0 ? null : values[i];
    }

    public function exists(key:K):Bool {
        return slot(key) >= 0;
    }

    public function set(key:K, value:V):Void {
        final i = slot(key);
        if (i >= 0) {
            values[i] = value;
        } else {
            keys.push(key);
            values.push(value);
        }
    }

    public function remove(key:K):Bool {
        final i = slot(key);
        if (i < 0) return false;
        keys.splice(i, 1);
        values.splice(i, 1);
        return true;
    }

    public function clear():Void {
        keys.resize(0);
        values.resize(0);
    }

    public function toString():String {
        // stdlib/19: Std.string emits the deterministic "{}" placeholder.
        return "{}";
    }

    static function keyEquals(a:Dynamic, b:Dynamic):Bool {
        if (a == b) return true;
        if (a == null || b == null) return false;
        if (Std.isOfType(a, Array) && Std.isOfType(b, Array)) {
            final aa:Array<Dynamic> = a;
            final bb:Array<Dynamic> = b;
            if (aa.length != bb.length) return false;
            for (i in 0...aa.length) {
                if (!keyEquals(aa[i], bb[i])) return false;
            }
            return true;
        }
        // JS string primitives expose index properties to Reflect.fields
        // (a one-char key would recurse on itself), so primitives that
        // missed the == fast path compare as unequal here.
        if (Std.isOfType(a, String) || Std.isOfType(b, String)) return false;
        final ta = Type.typeof(a);
        // ValueType enum instances are fresh objects per Type.typeof call,
        // so identity comparison would always fail here.
        if (!Type.enumEq(ta, Type.typeof(b))) return false;
        return switch (ta) {
            case TObject | TClass(_) | TEnum(_):
                // haxe enum values compare by constructor identity first.
                if ((a.__enum__ != null || b.__enum__ != null)
                    && (a.__enum__ != b.__enum__ || a._hx_index != b._hx_index)) {
                    return false;
                }
                final fa = Reflect.fields(a);
                if (fa.length != Reflect.fields(b).length) return false;
                for (f in fa) {
                    if (!keyEquals(Reflect.field(a, f), Reflect.field(b, f))) return false;
                }
                return true;
            case _:
                false;
        }
    }
}

';
            File.saveContent(outDir + "/" + mainName + ".hx", runnerSource);
            // The cursor platform is a tracked source file shared with the typed
            // harness in tests/haxe; stage one compiles the copy next to TestMain
            // and binds it under globalThis.std.UStringPlatform.
            File.saveContent(outDir + "/UStringPlatform.hx", sys.io.File.getContent(Context.resolvePath("tests/haxe/UStringPlatform.hx")));
            // The test host edges of runtime.TestCore: stage one binds this
            // copy as globalThis.std.TestPlatform beside TestMain.
            File.saveContent(outDir + "/TestPlatform.hx", sys.io.File.getContent(Context.resolvePath("tests/haxe/TestPlatform.hx")));
        });
    }
}
#end

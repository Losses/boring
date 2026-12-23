package driver;

#if js
import js.Syntax;
#end

typedef HostResult = {
    code:Int,
    output:String
};

/** Host operations used by the delivered command. */
class Host {
    public static function exists(path:String):Bool {
        #if js
        return Syntax.code("require('fs').existsSync({0})", path);
        #else
        return std.Fs.exists(path);
        #end
    }

    public static function readText(path:String):String {
        #if js
        return Syntax.code("require('fs').readFileSync({0}, 'utf8')", path);
        #else
        var text = "";
        var failure:Null<std.FsError> = null;
        switch (std.Fs.readText(path)) {
            case Ok(value): text = value;
            case Err(error): failure = error;
        }
        if (failure != null) throw new std.FsException(failure);
        return text;
        #end
    }

    public static function writeText(path:String, contents:String):Void {
        #if js
        Syntax.code("require('fs').writeFileSync({0}, {1})", path, contents);
        #else
        var failure:Null<std.FsError> = null;
        switch (std.Fs.writeText(path, contents)) {
            case Ok(_):
            case Err(error): failure = error;
        }
        if (failure != null) throw new std.FsException(failure);
        #end
    }

    public static function rename(from:String, to:String):Void {
        #if js
        Syntax.code("require('fs').renameSync({0}, {1})", from, to);
        #else
        var failure:Null<std.FsError> = null;
        switch (std.Fs.rename(from, to)) {
            case Ok(_):
            case Err(error): failure = error;
        }
        if (failure != null) throw new std.FsException(failure);
        #end
    }

    public static function makeDirs(path:String):Void {
        #if js
        Syntax.code("require('fs').mkdirSync({0}, {recursive: true})", path);
        #else
        var failure:Null<std.FsError> = null;
        switch (std.Fs.makeDirs(path)) {
            case Ok(_):
            case Err(error): failure = error;
        }
        if (failure != null) throw new std.FsException(failure);
        #end
    }

    /** Removes the file or symbolic link at the path. A failure raises
        std.FsException; outside the JavaScript driver a missing path
        raises it with NotFound. */
    public static function deleteFile(path:String):Void {
        #if js
        nodeRemove("deleteFile", path, false);
        #else
        var failure:Null<std.FsError> = null;
        switch (std.Fs.deleteFile(path)) {
            case Ok(_):
            case Err(error): failure = error;
        }
        if (failure != null) throw new std.FsException(failure);
        #end
    }

    /** Removes one directory and every entry under it. A failure raises
        std.FsException. Outside the JavaScript driver, a symbolic link or
        file at the path raises it with NotDirectory and a missing path
        with NotFound. */
    public static function deleteTree(path:String):Void {
        #if js
        nodeRemove("deleteTree", path, true);
        #else
        var failure:Null<std.FsError> = null;
        switch (std.Fs.deleteTree(path)) {
            case Ok(_):
            case Err(error): failure = error;
        }
        if (failure != null) throw new std.FsException(failure);
        #end
    }

    #if js
    /** Node rmSync with force; a Node failure raises std.FsException. */
    static function nodeRemove(operation:String, path:String, recursive:Bool):Void {
        try {
            Syntax.code("require('fs').rmSync({0}, {recursive: {1}, force: true})", path, recursive);
        } catch (e:js.lib.Error) {
            final code:Null<String> = Syntax.code("{0}.code", e);
            final detail:String = Syntax.code("String({0})", e);
            throw new std.FsException(switch (code) {
                case "ENOENT": std.FsError.NotFound(operation, path, detail);
                case "EACCES" | "EPERM": std.FsError.PermissionDenied(operation, path, detail);
                case "ENOTDIR": std.FsError.NotDirectory(operation, path, detail);
                case "EISDIR": std.FsError.IsDirectory(operation, path, detail);
                case _: std.FsError.Other(operation, path, detail);
            });
        }
    }
    #end

    /** True when a std.Fs failure is NotFound. */
    public static function isNotFound(error:std.FsError):Bool {
        return switch (error) {
            case NotFound(_, _, _): true;
            case PermissionDenied(_, _, _): false;
            case NotDirectory(_, _, _): false;
            case AlreadyExists(_, _, _): false;
            case InvalidInput(_, _, _): false;
            case IsDirectory(_, _, _): false;
            case Unavailable(_, _): false;
            case Other(_, _, _): false;
        };
    }

    /** True when a std.Fs failure is NotDirectory. */
    public static function isNotDirectory(error:std.FsError):Bool {
        return switch (error) {
            case NotDirectory(_, _, _): true;
            case NotFound(_, _, _): false;
            case PermissionDenied(_, _, _): false;
            case AlreadyExists(_, _, _): false;
            case InvalidInput(_, _, _): false;
            case IsDirectory(_, _, _): false;
            case Unavailable(_, _): false;
            case Other(_, _, _): false;
        };
    }

    /** Copies one directory tree into a new directory. */
    public static function copyTree(from:String, to:String):Void {
        #if js
        Syntax.code("require('fs').cpSync({0}, {1}, {recursive: true})", from, to);
        #else
        throw new DriverException(Unsupported("copyTree requires the JavaScript driver"));
        #end
    }

    public static function readDir(path:String):Array<String> {
        #if js
        return Syntax.code("require('fs').readdirSync({0})", path);
        #else
        var entries:Array<String> = [];
        var failure:Null<std.FsError> = null;
        switch (std.Fs.readDir(path)) {
            case Ok(value): entries = value;
            case Err(error): failure = error;
        }
        if (failure != null) throw new std.FsException(failure);
        return entries;
        #end
    }

    public static function isDirectory(path:String):Bool {
        #if js
        return Syntax.code("require('fs').statSync({0}).isDirectory()", path);
        #else
        return std.Fs.isDirectory(path);
        #end
    }

    public static function join(a:String, b:String):String {
        #if js
        return Syntax.code("require('path').join({0}, {1})", a, b);
        #else
        return std.Path.join(a, b);
        #end
    }

    public static function resolve(base:String, relative:String):String {
        #if js
        return Syntax.code("require('path').resolve({0}, {1})", base, relative);
        #else
        return std.Path.normalize(std.Path.join(base, relative));
        #end
    }

    public static function dirname(location:String):String {
        #if js
        return Syntax.code("require('path').dirname({0})", location);
        #else
        return std.Path.dirname(location);
        #end
    }

    public static function cwd():String {
        #if js
        return Syntax.code("process.cwd()");
        #else
        return std.Process.cwd();
        #end
    }

    public static function args():Array<String> {
        #if js
        return Syntax.code("process.argv.slice(2)");
        #else
        return std.Process.args();
        #end
    }

    public static function platform():String {
        #if js
        return Syntax.code("process.platform");
        #else
        return std.Process.platform();
        #end
    }

    public static function env(name:String):Null<String> {
        #if js
        return Syntax.code("process.env[{0}] || null", name);
        #else
        return std.Env.get(name);
        #end
    }

    public static function outputLine(message:String):Void {
        #if js
        Syntax.code("process.stdout.write({0} + '\\n')", message);
        #else
        std.Console.log(message);
        #end
    }

    public static function printError(message:String):Void {
        #if js
        Syntax.code("process.stderr.write({0} + '\\n')", message);
        #else
        std.Console.error(message);
        #end
    }

    public static function exit(code:Int):Void {
        #if js
        Syntax.code("process.exit({0})", code);
        #else
        std.Process.exit(code);
        #end
    }

    public static function run(command:String, args:Array<String>, cwd:String, extra:Array<EnvVar>):HostResult {
        #if js
        final env:Dynamic = Syntax.code("({...process.env})");
        for (entry in extra) Reflect.setField(env, entry.key, entry.value);
        final proc:Dynamic = Syntax.code(
            "require('child_process').spawnSync({0}, {1}, {cwd: {2}, env: {3}, encoding: 'utf8', maxBuffer: 1024 * 1024 * 64})",
            command, args, cwd, env);
        if (proc.error != null) return {code: -1, output: Std.string(proc.error)};
        final code = proc.status == null ? -1 : (proc.status:Int);
        return {code: code, output: (proc.stdout == null ? "" : proc.stdout) + (proc.stderr == null ? "" : proc.stderr)};
        #else
        final values:Array<std.Process.ProcessEnv> = [];
        for (entry in extra) values.push({name: entry.key, value: entry.value});
        final result = std.Process.run(command, args, cwd, values);
        return {code: result.code, output: result.stdout + result.stderr};
        #end
    }
}

package swiftcompiler;

#if (macro || reflaxe_runtime)
/**
    Host-edge helper sources of the stdlib/17 platform modules
    (docs/specs/stdlib/17-platform-modules.md). Swift lowers a static
    call on std.Env or std.Fs to a call on one of these file-scope
    functions, emitted `private` into the calling file so each generated
    file that references a platform module carries its own copy without
    colliding across files of the one Swift module. The C interop of
    every helper sits inside `#if canImport(...)` arms per the spec's
    host conditioning: the six FileManager helpers accept Foundation on
    Apple SDKs (which do not expose FoundationEssentials as a top-level
    module), and the env helpers use the Windows `CRT` module (the Swift
    overlay of ucrt that swiftlang toolchains ship since 5.3; there is
    no MSVCRT module in 6.x SDKs). Foundation's `fileExists` takes its
    directory probe as `ObjCBool` where FoundationEssentials takes
    `Bool`, so Fs.isDirectory carries a separate arm body per module.
    The SwiftPM package ships the
    swift-system dependency, and only files that reference std.Fs import
    SystemPackage (the calling file's own `import` block).
**/
class SwiftHostEdges {
    /** Host-edge keys in emission order. */
    public static final KEYS = [
        "Env.get",
        "Env.set",
        "Env.remove",
        "Fs.exists",
        "Fs.isDirectory",
        "Fs.error",
        "Fs.readText",
        "Fs.writeText",
        "Fs.appendText",
        "Fs.makeDirs",
        "Fs.readDir",
        "Fs.deleteFile",
        "Fs.deleteTree",
        "Fs.rename",
        "Process.run",
        "Process.exit",
        "Process.platform"
    ];

    /** The Swift file-scope helper behind each key. */
    public static function helperName(key:String):String {
        return switch (key) {
            case "Env.get": "boringEnvGet";
            case "Env.set": "boringEnvSet";
            case "Env.remove": "boringEnvRemove";
            case "Fs.exists": "boringFsExists";
            case "Fs.isDirectory": "boringFsIsDirectory";
            case "Fs.error": "boringFsError";
            case "Fs.readText": "boringFsReadText";
            case "Fs.writeText": "boringFsWriteText";
            case "Fs.appendText": "boringFsAppendText";
            case "Fs.makeDirs": "boringFsMakeDirs";
            case "Fs.readDir": "boringFsReadDir";
            case "Fs.deleteFile": "boringFsDeleteFile";
            case "Fs.deleteTree": "boringFsDeleteTree";
            case "Fs.rename": "boringFsRename";
            case "Process.run": "boringProcessRun";
            case "Process.exit": "boringProcessExit";
            case "Process.platform": "boringProcessPlatform";
            default: "boringUnknownEdge";
        };
    }

    /** Whether the helper throws on failure (features/06 mapping). */
    public static function throws(key:String):Bool {
        return switch (key) {
            case "Fs.readText" | "Fs.writeText" | "Fs.appendText" | "Fs.makeDirs" | "Fs.readDir" | "Fs.deleteFile" | "Fs.deleteTree" | "Fs.rename": true;
            case _: false;
        };
    }

    /** Whether the helper needs the swift-system package import. */
    public static function needsSystemPackage(key:String):Bool {
        return key == "Fs.appendText";
    }

    public static function needsFoundationEssentials(key:String):Bool {
        return switch (key) {
            case "Fs.exists" | "Fs.isDirectory" | "Fs.error" | "Fs.rename" | "Fs.readText" | "Fs.writeText" | "Fs.makeDirs" | "Fs.readDir" | "Fs.deleteFile" | "Fs.deleteTree": true;
            case _: false;
        }
    }

    /** The source text of one host-edge helper. */
    public static function source(key:String):Null<String> {
        return switch (key) {
            case "Env.get": ENV_GET;
            case "Env.set": ENV_SET;
            case "Env.remove": ENV_REMOVE;
            case "Fs.exists": FS_EXISTS;
            case "Fs.isDirectory": FS_IS_DIRECTORY;
            case "Fs.error": FS_ERROR;
            case "Fs.readText": FS_READ_TEXT;
            case "Fs.writeText": FS_WRITE_TEXT;
            case "Fs.appendText": FS_APPEND_TEXT;
            case "Fs.makeDirs": FS_MAKE_DIRS;
            case "Fs.readDir": FS_READ_DIR;
            case "Fs.deleteFile": FS_DELETE_FILE;
            case "Fs.deleteTree": FS_DELETE_TREE;
            case "Fs.rename": FS_RENAME;
            case "Process.run": PROCESS_RUN;
            case "Process.exit": PROCESS_EXIT;
            case "Process.platform": PROCESS_PLATFORM;
            default: null;
        };
    }

    static final PROCESS_EXIT = '
private func boringProcessExit(_ code: Int32) -> Never {
    #if canImport(Darwin)
    Darwin.exit(code)
    #elseif canImport(Glibc)
    Glibc.exit(code)
    #elseif canImport(CRT)
    CRT.exit(code)
    #else
    fatalError("std.Process.exit is not available on this host")
    #endif
}
';

    static final PROCESS_PLATFORM = '
private func boringProcessPlatform() -> [UInt16] {
    #if os(macOS)
    return Array("darwin".utf16)
    #elseif os(Windows)
    return Array("windows".utf16)
    #else
    return Array("linux".utf16)
    #endif
}
';

    static final ENV_GET = '
private func boringEnvGet(_ key: [UInt16]) -> [UInt16]? {
    #if canImport(Glibc) || canImport(Darwin)
    return String(decoding: key, as: UTF16.self).withCString { k in
        guard let value = getenv(k) else { return nil }
        return Array(String(cString: value).utf16)
    }
    #elseif canImport(CRT)
    return String(decoding: key, as: UTF16.self).withCString { k in
        var buffer: UnsafeMutablePointer<CChar>? = nil
        var count: Int = 0
        if _dupenv_s(&buffer, &count, k) == 0, let buffer {
            defer { free(buffer) }
            return Array(String(cString: buffer).utf16)
        }
        return nil
    }
    #else
    return nil
    #endif
}
';

    static final ENV_SET = '
private func boringEnvSet(_ key: [UInt16], _ value: [UInt16]) {
    #if canImport(Glibc) || canImport(Darwin)
    _ = String(decoding: key, as: UTF16.self).withCString { k in
        String(decoding: value, as: UTF16.self).withCString { v in setenv(k, v, 1) }
    }
    #elseif canImport(CRT)
    // Set goes through the CRT pair on purpose (spec stdlib/17): get
    // reads the CRT, so the write must land there too. _putenv_s
    // returns errno_t; a failing set has no observable effect here.
    _ = String(decoding: key, as: UTF16.self).withCString { k in
        String(decoding: value, as: UTF16.self).withCString { v in _putenv_s(k, v) }
    }
    #else
    #endif
}
';

    static final ENV_REMOVE = '
private func boringEnvRemove(_ key: [UInt16]) {
    #if canImport(Glibc) || canImport(Darwin)
    _ = String(decoding: key, as: UTF16.self).withCString { k in unsetenv(k) }
    #elseif canImport(CRT)
    // The documented remove form of _putenv is the "name=" entry
    // (Microsoft Learn, _putenv/_wputenv): a name with an empty value
    // removes the variable rather than setting it.
    let pair = String(decoding: key, as: UTF16.self) + "="
    _ = pair.withCString { k in _putenv(k) }
    #else
    #endif
}
';

    static final FS_EXISTS = '
private func boringFsExists(_ path: [UInt16]) -> Bool {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    return FileManager.default.fileExists(atPath: String(decoding: path, as: UTF16.self))
    #else
    return false
    #endif
}
';

    static final FS_IS_DIRECTORY = '
private func boringFsIsDirectory(_ path: [UInt16]) -> Bool {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    #if canImport(FoundationEssentials)
    var isDirectory = false
    return FileManager.default.fileExists(atPath: String(decoding: path, as: UTF16.self), isDirectory: &isDirectory) && isDirectory
    #else
    var isDirectory = ObjCBool(false)
    return FileManager.default.fileExists(atPath: String(decoding: path, as: UTF16.self), isDirectory: &isDirectory) && isDirectory.boolValue
    #endif
    #else
    return false
    #endif
}
';

    // The emitted NSCocoaErrorDomain switch maps only constants Foundation
    // actually defines (Unknown/NoPermission/InvalidFileName/FileExists/
    // InapplicableStringEncoding/UnsupportedScheme/OutOfSpace/VolumeReadOnly).
    // The is-directory NSFileWrite error constant does not exist in that
    // family - macOS reports a directory target as EISDIR in the POSIX
    // domain, which the NSPOSIXErrorDomain block below maps. Note that
    // Foundation-wrapped calls carry EISDIR in NSUnderlyingErrorKey, which
    // this helper does not unwrap, so those call sites still classify as
    // FsError.other. (MacFSIsDirectoryCurrency)
    static final FS_ERROR = '
private func boringFsError(_ operation: [UInt16], _ path: [UInt16], _ error: Error) -> FsException {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    let outer = error as NSError
    let detail = Array(outer.localizedDescription.utf16)
    var ns = outer
    #if canImport(Darwin)
    // Foundation wraps the POSIX cause of its file helpers: the outer error is
    // NSCocoaErrorDomain and the errno sits in NSUnderlyingErrorKey. Descend
    // only into a POSIX underlying error, so an unrelated userInfo entry cannot
    // reclassify a Cocoa error, and classify by that errno once for every
    // helper. (UnderlyingPosixCause)
    var depth = 0
    while ns.domain == NSCocoaErrorDomain, depth < 4,
          let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
          underlying.domain == NSPOSIXErrorDomain {
        ns = underlying
        depth += 1
    }
    #endif
    #if canImport(Darwin)
    if ns.domain == NSCocoaErrorDomain {
        switch ns.code {
        case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
            return FsException(FsError.notFound(operation: operation, path: path, nativeDetail: detail))
        case NSFileReadNoPermissionError, NSFileWriteNoPermissionError:
            return FsException(FsError.permissionDenied(operation: operation, path: path, nativeDetail: detail))
        case NSFileWriteFileExistsError:
            return FsException(FsError.alreadyExists(operation: operation, path: path, nativeDetail: detail))
        default:
            break
        }
    }
    #endif
    if ns.domain == NSPOSIXErrorDomain {
        switch Int32(ns.code) {
        case ENOENT:
            return FsException(FsError.notFound(operation: operation, path: path, nativeDetail: detail))
        case ENOTDIR:
            return FsException(FsError.notDirectory(operation: operation, path: path, nativeDetail: detail))
        case EACCES, EPERM:
            return FsException(FsError.permissionDenied(operation: operation, path: path, nativeDetail: detail))
        case EEXIST:
            return FsException(FsError.alreadyExists(operation: operation, path: path, nativeDetail: detail))
        case EINVAL, ENAMETOOLONG:
            return FsException(FsError.invalidInput(operation: operation, path: path, nativeDetail: detail))
        case EISDIR:
            return FsException(FsError.isDirectory(operation: operation, path: path, nativeDetail: detail))
        default:
            break
        }
    }
    return FsException(FsError.other(operation: operation, path: path, nativeDetail: detail))
    #else
    return FsException(FsError.other(operation: operation, path: path, nativeDetail: Array(String(describing: error).utf16)))
    #endif
}
';

    static final FS_READ_TEXT = '
private func boringFsReadText(_ path: [UInt16]) throws -> [UInt16] {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: String(decoding: path, as: UTF16.self)))
        return Array(String(decoding: data, as: UTF8.self).utf16)
    } catch {
        throw boringFsError(Array("readText".utf16), path, error)
    }
    #else
    throw FsException(FsError.unavailable(operation: Array("readText".utf16), path: path))
    #endif
}
';

    static final FS_WRITE_TEXT = '
private func boringFsWriteText(_ path: [UInt16], _ data: [UInt16]) throws {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    do {
        let bytes = Data(String(decoding: data, as: UTF16.self).utf8)
        try bytes.write(to: URL(fileURLWithPath: String(decoding: path, as: UTF16.self)))
    } catch {
        throw boringFsError(Array("writeText".utf16), path, error)
    }
    #else
    throw FsException(FsError.unavailable(operation: Array("writeText".utf16), path: path))
    #endif
}
';

    static final FS_APPEND_TEXT = '
private func boringFsAppendText(_ path: [UInt16], _ data: [UInt16]) throws {
    #if canImport(SystemPackage)
    do {
        let handle = try FileDescriptor.open(FilePath(String(decoding: path, as: UTF16.self)), .writeOnly,
            options: [.append, .create], permissions: FilePermissions(rawValue: 0o644))
        let _ = try handle.closeAfter {
            try Array(String(decoding: data, as: UTF16.self).utf8).withUnsafeBytes { try handle.writeAll($0) }
        }
    } catch {
        throw boringFsError(Array("appendText".utf16), path, error)
    }
    #else
    throw FsException(FsError.unavailable(operation: Array("appendText".utf16), path: path))
    #endif
}
';

    static final FS_MAKE_DIRS = '
private func boringFsMakeDirs(_ path: [UInt16]) throws {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    do {
        try FileManager.default.createDirectory(atPath: String(decoding: path, as: UTF16.self), withIntermediateDirectories: true)
    } catch {
        throw boringFsError(Array("makeDirs".utf16), path, error)
    }
    #else
    throw FsException(FsError.unavailable(operation: Array("makeDirs".utf16), path: path))
    #endif
}
';

    static final FS_READ_DIR = '
private func boringFsReadDir(_ path: [UInt16]) throws -> [[UInt16]] {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    do {
        return try FileManager.default.contentsOfDirectory(atPath: String(decoding: path, as: UTF16.self)).map { Array($0.utf16) }
    } catch {
        throw boringFsError(Array("readDir".utf16), path, error)
    }
    #else
    throw FsException(FsError.unavailable(operation: Array("readDir".utf16), path: path))
    #endif
}
';

    static final FS_DELETE_FILE = '
private func boringFsDeleteFile(_ path: [UInt16]) throws {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    let text = String(decoding: path, as: UTF16.self)
    // stdlib/17: deleteFile removes a regular file. FileManager.removeItem
    // removes a directory tree recursively, so the target type decides before
    // the call: a directory entry raises isDirectory and the tree survives.
    // lstat keeps a symlink-to-directory a file entry, so the link itself is
    // removed as unlink does on the other targets. (DeleteFileDirectoryGuard)
    #if canImport(Glibc)
    var info = Glibc.stat()
    let isDirectory = text.withCString { Glibc.lstat($0, &info) == 0 && (info.st_mode & mode_t(Glibc.S_IFMT)) == mode_t(Glibc.S_IFDIR) }
    #elseif canImport(Darwin)
    var info = Darwin.stat()
    let isDirectory = text.withCString { Darwin.lstat($0, &info) == 0 && (info.st_mode & mode_t(Darwin.S_IFMT)) == mode_t(Darwin.S_IFDIR) }
    #elseif canImport(FoundationEssentials)
    var directory = false
    let isDirectory = FileManager.default.fileExists(atPath: text, isDirectory: &directory) && directory
    #else
    var directory = ObjCBool(false)
    let isDirectory = FileManager.default.fileExists(atPath: text, isDirectory: &directory) && directory.boolValue
    #endif
    if isDirectory {
        throw FsException(FsError.isDirectory(operation: Array("deleteFile".utf16), path: path, nativeDetail: Array("EISDIR".utf16)))
    }
    do {
        try FileManager.default.removeItem(atPath: text)
    } catch {
        throw boringFsError(Array("deleteFile".utf16), path, error)
    }
    #else
    throw FsException(FsError.unavailable(operation: Array("deleteFile".utf16), path: path))
    #endif
}
';

    static final FS_DELETE_TREE = '
private func boringFsDeleteTree(_ path: [UInt16]) throws {
    #if canImport(FoundationEssentials) || canImport(Darwin)
    let text = String(decoding: path, as: UTF16.self)
    // stdlib/17: deleteTree removes a directory tree without following symbolic
    // links; a path that is not a directory raises notDirectory.
    #if canImport(Glibc)
    var info = Glibc.stat()
    if text.withCString({ Glibc.lstat($0, &info) }) != 0 {
        throw boringFsError(Array("deleteTree".utf16), path, NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil))
    }
    let isDirectory = (info.st_mode & mode_t(Glibc.S_IFMT)) == mode_t(Glibc.S_IFDIR)
    #elseif canImport(Darwin)
    var info = Darwin.stat()
    if text.withCString({ Darwin.lstat($0, &info) }) != 0 {
        throw boringFsError(Array("deleteTree".utf16), path, NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil))
    }
    let isDirectory = (info.st_mode & mode_t(Darwin.S_IFMT)) == mode_t(Darwin.S_IFDIR)
    #elseif canImport(FoundationEssentials)
    var directory = false
    if !FileManager.default.fileExists(atPath: text, isDirectory: &directory) {
        throw FsException(FsError.notFound(operation: Array("deleteTree".utf16), path: path, nativeDetail: Array("ENOENT".utf16)))
    }
    let isDirectory = directory
    #else
    var directory = ObjCBool(false)
    if !FileManager.default.fileExists(atPath: text, isDirectory: &directory) {
        throw FsException(FsError.notFound(operation: Array("deleteTree".utf16), path: path, nativeDetail: Array("ENOENT".utf16)))
    }
    let isDirectory = directory.boolValue
    #endif
    if !isDirectory {
        throw FsException(FsError.notDirectory(operation: Array("deleteTree".utf16), path: path, nativeDetail: Array("ENOTDIR".utf16)))
    }
    do {
        try FileManager.default.removeItem(atPath: text)
    } catch {
        throw boringFsError(Array("deleteTree".utf16), path, error)
    }
    #else
    throw FsException(FsError.unavailable(operation: Array("deleteTree".utf16), path: path))
    #endif
}
';

    static final FS_RENAME = '
private func boringFsRename(_ from: [UInt16], _ to: [UInt16]) throws {
    #if canImport(Glibc)
    let result = String(decoding: from, as: UTF16.self).withCString { source in String(decoding: to, as: UTF16.self).withCString { target in Glibc.rename(source, target) } }
    if result != 0 { throw boringFsError(Array("rename".utf16), from, NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)) }
    #elseif canImport(Darwin)
    let result = String(decoding: from, as: UTF16.self).withCString { source in String(decoding: to, as: UTF16.self).withCString { target in Darwin.rename(source, target) } }
    if result != 0 { throw boringFsError(Array("rename".utf16), from, NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)) }
    #elseif canImport(WinSDK)
    let source = from + [UInt16(0)]
    let target = to + [UInt16(0)]
    let result = source.withUnsafeBufferPointer { s in
        target.withUnsafeBufferPointer { t in
            MoveFileExW(s.baseAddress, t.baseAddress, DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
        }
    }
    // Win32 MoveFileExW returns BOOL, and the Swift WinSDK overlay imports
    // BOOL as Bool (nonzero is true): success is `result`, failure is
    // `!result`. Comparing to 0 is the C spelling and does not typecheck
    // on Windows (windows CI: binary operator == (Bool, Int)).
    if !result { throw FsException(FsError.other(operation: Array("rename".utf16), path: from, nativeDetail: to + Array(": rename failed".utf16))) }
    #else
    throw FsException(FsError.unavailable(operation: Array("rename".utf16), path: from))
    #endif
}
';

    static final PROCESS_RUN = '
private func boringProcessRun(_ command: [UInt16], _ args: BoringArray<[UInt16]>, _ cwd: [UInt16], _ env: BoringArray<ProcessEnv>) throws -> ProcessResult {
    #if canImport(Foundation)
    let fm = FileManager.default
    let task = Foundation.Process()
    var variables = ProcessInfo.processInfo.environment
    for entry in env { variables[String(decoding: entry.name, as: UTF16.self)] = String(decoding: entry.value, as: UTF16.self) }
    task.environment = variables
    task.currentDirectoryURL = URL(fileURLWithPath: String(decoding: cwd, as: UTF16.self), isDirectory: true)
    var executable = String(decoding: command, as: UTF16.self)
    if !executable.contains("/") && !executable.contains("\\\\") {
        let separator: Character = variables["PATH"]?.contains(";") == true ? ";" : ":"
        // Windows resolves a bare command name through PATHEXT (`cmd` is
        // `cmd.exe`); POSIX requires the exact name, so its candidate list
        // stays a single entry. (WindowsPathExt)
        var names = [String(decoding: command, as: UTF16.self)]
        #if os(Windows)
        let pathExt = variables["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD"
        for ext in pathExt.split(separator: ";") where !ext.isEmpty {
            names.append(String(decoding: command, as: UTF16.self) + ext.lowercased())
            names.append(String(decoding: command, as: UTF16.self) + ext.uppercased())
        }
        #endif
        search: for directory in (variables["PATH"] ?? "").split(separator: separator) {
            for name in names {
                let candidate = URL(fileURLWithPath: String(directory), isDirectory: true).appendingPathComponent(name).path
                if fm.isExecutableFile(atPath: candidate) { executable = candidate; break search }
            }
        }
    }
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = args.items.map { String(decoding: $0, as: UTF16.self) }
    let stdoutURL = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let stderrURL = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    guard fm.createFile(atPath: stdoutURL.path, contents: nil), fm.createFile(atPath: stderrURL.path, contents: nil) else {
        throw BoringException(message: String(decoding: command, as: UTF16.self) + ": output file creation failed")
    }
    defer { try? fm.removeItem(at: stdoutURL); try? fm.removeItem(at: stderrURL) }
    do {
        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer { stdoutHandle.closeFile(); stderrHandle.closeFile() }
        task.standardOutput = stdoutHandle
        task.standardError = stderrHandle
        try task.run()
        task.waitUntilExit()
        return ProcessResult(code: task.terminationStatus,
            stdout: Array(String(decoding: try Data(contentsOf: stdoutURL), as: UTF8.self).utf16),
            stderr: Array(String(decoding: try Data(contentsOf: stderrURL), as: UTF8.self).utf16))
    } catch {
        throw BoringException(message: String(decoding: command, as: UTF16.self) + ": " + String(describing: error))
    }
    #else
    throw BoringException(message: "std.Process is not available on this host")
    #endif
}
';
}
#end

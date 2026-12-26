package brbr.targets.kotlin;

import brbr.pipeline.CompileContext;
import brbr.policy.FloatPrecision;

/**
 * Bodies of the Kotlin standard-library shims, emitted on demand into the
 * configured runtime package. Each source is a type declaration without a
 * package line: the emitter prefixes the configured package directive.
 *
 * - `haxe.io.BytesBuffer`: growable byte buffer sink
 * - `haxe.io.FPHelper`: IEEE-754 bit conversions and binary32 edges
 * - `std.Console`: logging
 * - `std.Process`: process exit and execution
 * - `std.Env`: process-local environment overlay
 * - `std.Result`: `_BoringErr`, `BoringResult`, `boringCapture`
 * - test extern: test assertions and runner
 */
class KotlinRuntime {
	/**
	 * Haxe `Math.round` uses half-up semantics (`floor(x + 0.5)`), NOT
	 * Kotlin's `kotlin.math.round` (round-half-to-even). Returns the
	 * Kotlin expression matching Haxe semantics for `value`.
	 */
	public static function mathRoundExpr(value:String, isF32:Bool):String {
		return isF32
			? "kotlin.math.floor(" + value + " + 0.5f).toInt()"
			: "kotlin.math.floor(" + value + " + 0.5).toInt()";
	}

	public static final BYTES_BUFFER_SOURCE = "class BytesBuffer {
    private val buffer = mutableListOf<Byte>()

    fun addByte(byte: Int) {
        buffer.add((byte and 0xFF).toByte())
    }

    fun add(bytes: ByteArray) {
        for (byte in bytes) {
            buffer.add(byte)
        }
    }

    fun getBytes(): ByteArray {
        val bytes = ByteArray(buffer.size)
        for (i in 0 until buffer.size) {
            bytes[i] = buffer[i]
        }
        return bytes
    }
}
";

	public static final USTRING_SOURCE = "object UString {
    private fun codeAt(s: String, cursor: Int): Int {
        val c = s[cursor].code
        if (c >= 0xD800 && c <= 0xDBFF && cursor + 1 < s.length) {
            val n = s[cursor + 1].code
            if (n >= 0xDC00 && n <= 0xDFFF) return 0x10000 + ((c - 0xD800) shl 10) + (n - 0xDC00)
        }
        return c
    }
    private fun advance(s: String, cursor: Int): Int {
        val c = s[cursor].code
        if (c < 0xD800 || c > 0xDBFF) return cursor + 1
        if (cursor + 1 < s.length) {
            val n = s[cursor + 1].code
            if (n >= 0xDC00 && n <= 0xDFFF) return cursor + 2
        }
        return cursor + 1
    }
    fun count(s: String): Int {
        val len = s.length
        var total = 0
        var cursor = 0
        while (cursor < len) {
            total += 1
            val c = s[cursor].code
            if (c >= 0xD800 && c <= 0xDBFF && cursor + 1 < len) {
                val n = s[cursor + 1].code
                if (n >= 0xDC00 && n <= 0xDFFF) { cursor += 2; continue }
            }
            cursor += 1
        }
        return total
    }
    fun at(s: String, index: Int): Int? {
        if (index < 0) return null
        val len = s.length
        if (index >= len) return null
        var remaining = index
        var cursor = 0
        while (cursor < len) {
            val c = s[cursor].code
            val isPair = c >= 0xD800 && c <= 0xDBFF && cursor + 1 < len && s[cursor + 1].code >= 0xDC00 && s[cursor + 1].code <= 0xDFFF
            if (remaining == 0) {
                return if (isPair) 0x10000 + ((c - 0xD800) shl 10) + (s[cursor + 1].code - 0xDC00) else c
            }
            remaining -= 1
            cursor += if (isPair) 2 else 1
        }
        return null
    }
    fun slice(s: String, start: Int, end: Int? = null): String {
        val len = s.length
        val from = if (start < 0) 0 else start
        val rawEnd = end ?: len
        if (rawEnd <= from) return \"\"
        var ordinal = 0
        var startCursor = -1
        var cursor = 0
        while (cursor < len && ordinal < rawEnd) {
            if (ordinal == from) startCursor = cursor
            val c = s[cursor].code
            if (c >= 0xD800 && c <= 0xDBFF && cursor + 1 < len) {
                val n = s[cursor + 1].code
                if (n >= 0xDC00 && n <= 0xDFFF) { cursor += 2; ordinal += 1; continue }
            }
            cursor += 1
            ordinal += 1
        }
        if (startCursor < 0) return \"\"
        return s.substring(startCursor, cursor)
    }
    private fun encodeCodePoint(codePoint: Int): String {
        if (codePoint < 0x10000) return codePoint.toChar().toString()
        val v = codePoint - 0x10000
        return (0xD800 + (v shr 10)).toChar().toString() + (0xDC00 + (v and 0x3FF)).toChar().toString()
    }
    fun fromCharCode(codePoint: Int): String {
        if (codePoint in 0x10000..0x10FFFF) return encodeCodePoint(codePoint)
        return codePoint.toChar().toString()
    }
    fun fromCodePoint(codePoint: Int): BoringResult<String, UStringFault> {
        if (codePoint < 0 || codePoint > 0x10FFFF || codePoint in 0xD800..0xDFFF) {
            return BoringResult.Err(UStringFault.InvalidCodePoint(codePoint))
        }
        return BoringResult.Ok(encodeCodePoint(codePoint))
    }
    fun fromCodePoints(codePoints: Array<Int>): String = codePoints.joinToString(\"\") { encodeCodePoint(it) }
    fun fromCodePoints(codePoints: List<Int>): String = codePoints.joinToString(\"\") { encodeCodePoint(it) }
    fun toCodePoints(s: String): MutableList<Int> {
        val len = s.length
        val out = ArrayList<Int>(len)
        var cursor = 0
        while (cursor < len) {
            val c = s[cursor].code
            if (c >= 0xD800 && c <= 0xDBFF && cursor + 1 < len) {
                val n = s[cursor + 1].code
                if (n >= 0xDC00 && n <= 0xDFFF) {
                    out.add(0x10000 + ((c - 0xD800) shl 10) + (n - 0xDC00))
                    cursor += 2
                    continue
                }
            }
            out.add(c)
            cursor += 1
        }
        return out
    }
    fun compareTo(a: String, b: String): Int = a.compareTo(b)
}

sealed class UStringFault {
    data class InvalidCodePoint(val code: Int) : UStringFault()
    data class UnpairedSurrogate(val unit: Int) : UStringFault()
}
";

	public static final LIST_FILL_SOURCE = "object ListFill {
    @Suppress(\"UNCHECKED_CAST\")
    fun <T> nCopies(size: Int, value: T?): List<T> = List(size) { value as T }
}
";

	public static function fpHelperSource(ctx:CompileContext):String {
		var f32 = FloatPrecision.isF32(ctx);
		var real = f32 ? "Float" : "Double";
		var i32ToFloatBody = f32 ? "Float.fromBits(value)" : "Float.fromBits(value).toDouble()";
		return StringTools.replace(StringTools.replace("class Int64Halves(val high: Int, val low: Int)

object FPHelper {
    fun doubleToI64(value: Double): Int64Halves {
        val bits = value.toRawBits()
        val high = (bits ushr 32).toInt()
        val low = bits.toInt()
        return Int64Halves(high, low)
    }

    fun i64ToDouble(low: Int, high: Int): Double {
        val h = high.toLong() and 0xFFFFFFFFL
        val l = low.toLong() and 0xFFFFFFFFL
        val bits = (h shl 32) or l
        return Double.fromBits(bits)
    }

    fun i64ToF32(low: Int, high: Int): Float {
        return i64ToDouble(low, high).toFloat()
    }

    fun floatToI32(value: __REAL__): Int = value.toFloat().toRawBits()
    fun i32ToFloat(value: Int): __REAL__ = __I32TOFLOAT__

    fun f32ToI64(value: Float): Int64Halves {
        return doubleToI64(value.toDouble())
    }

    fun formatFloat(value: Double): String = formatFloatText(value.toString())

    fun formatFloat(value: Float): String = formatFloatText(value.toString())

    private fun formatFloatText(raw: String): String {
        var text = raw.replace('E', 'e')
        if (text == \"0.0\" || text == \"-0.0\") return \"0\"
        var negative = text.startsWith(\"-\")
        if (negative) text = text.substring(1)
        val parts = text.split('e')
        var digits = parts[0].replace(\".\", \"\")
        var position = parts[0].indexOf('.').let { if (it < 0) parts[0].length else it }
        if (parts.size == 2) position += parts[1].toIntOrNull() ?: 0
        while (digits.length > 1 && digits.startsWith(\"0\")) { digits = digits.substring(1); position-- }
        if (position >= -5 && position <= 21) {
            var plain = when {
                position <= 0 -> \"0.\" + \"0\".repeat(-position) + digits
                position >= digits.length -> digits + \"0\".repeat(position - digits.length)
                else -> digits.substring(0, position) + \".\" + digits.substring(position)
            }
            while (plain.contains('.') && plain.endsWith('0')) plain = plain.dropLast(1)
            if (plain.endsWith('.')) plain = plain.dropLast(1)
            return (if (negative) \"-\" else \"\") + plain
        }
        while (digits.length > 1 && digits.endsWith(\"0\")) digits = digits.dropLast(1)
        val exponent = position - 1
        val mantissa = if (digits.length == 1) digits else digits.substring(0, 1) + \".\" + digits.substring(1)
        return (if (negative) \"-\" else \"\") + mantissa + \"e\" + (if (exponent >= 0) \"+\" else \"\") + exponent
    }
}

", "__REAL__", real), "__I32TOFLOAT__", i32ToFloatBody);
	}

	public static final CONSOLE_SOURCE = "object Console {
    fun log(message: String) {
        println(message)
    }
    fun println(message: String) {
        kotlin.io.println(message)
    }
    fun error(message: String) {
        System.err.println(message)
    }
}
";

	public static final FS_SOURCE = "import java.io.File

object Fs {
    fun exists(path: String): Boolean = File(path).exists()
    fun isDirectory(path: String): Boolean = File(path).isDirectory
    fun readDir(path: String): BoringResult<MutableList<String>, String> {
        return try {
            val file = File(path)
            val names = file.list() ?: return BoringResult.Err(\"Cannot read directory: \" + path)
            BoringResult.Ok(names.sorted().toMutableList())
        } catch (e: Exception) {
            BoringResult.Err(e.message ?: \"IO error\")
        }
    }
    fun readText(path: String): BoringResult<String, String> {
        return try {
            BoringResult.Ok(File(path).readText(Charsets.UTF_8))
        } catch (e: Exception) {
            BoringResult.Err(e.message ?: \"IO error\")
        }
    }
    fun writeText(path: String, content: String): BoringResult<Unit, String> {
        return try {
            val file = File(path)
            file.parentFile?.mkdirs()
            file.writeText(content, Charsets.UTF_8)
            BoringResult.Ok(Unit)
        } catch (e: Exception) {
            BoringResult.Err(e.message ?: \"IO error\")
        }
    }
    fun createDirectory(path: String) {
        File(path).mkdirs()
    }
    fun makeDirs(path: String): BoringResult<Unit, String> {
        return try {
            val file = File(path)
            if (!file.exists()) {
                file.mkdirs()
            }
            BoringResult.Ok(Unit)
        } catch (e: Exception) {
            BoringResult.Err(e.message ?: \"IO error\")
        }
    }
}
";

	public static function fsSource(hasFsError:Bool):String {
		if (!hasFsError) {
			return FS_SOURCE;
		}
		return "import java.io.File
import std.FsError

object Fs {
    private fun fsErr(op: String, path: String, e: Exception): FsError {
        return FsError.Other(op, path, e.message ?: \"IO error\")
    }
    fun exists(path: String): Boolean = File(path).exists()
    fun isDirectory(path: String): Boolean = File(path).isDirectory
    fun readDir(path: String): BoringResult<MutableList<String>, FsError> {
        return try {
            val file = File(path)
            val names = file.list() ?: return BoringResult.Err(FsError.Other(\"readDir\", path, \"Cannot read directory\"))
            BoringResult.Ok(names.sorted().toMutableList())
        } catch (e: Exception) {
            BoringResult.Err(fsErr(\"readDir\", path, e))
        }
    }
    fun readText(path: String): BoringResult<String, FsError> {
        return try {
            BoringResult.Ok(File(path).readText(Charsets.UTF_8))
        } catch (e: Exception) {
            BoringResult.Err(fsErr(\"readText\", path, e))
        }
    }
    fun writeText(path: String, content: String): BoringResult<Boolean, FsError> {
        return try {
            val file = File(path)
            file.parentFile?.mkdirs()
            file.writeText(content, Charsets.UTF_8)
            BoringResult.Ok(true)
        } catch (e: Exception) {
            BoringResult.Err(fsErr(\"writeText\", path, e))
        }
    }
    fun createDirectory(path: String) {
        File(path).mkdirs()
    }
    fun makeDirs(path: String): BoringResult<Boolean, FsError> {
        return try {
            val file = File(path)
            if (!file.exists()) {
                file.mkdirs()
            }
            BoringResult.Ok(true)
        } catch (e: Exception) {
            BoringResult.Err(fsErr(\"makeDirs\", path, e))
        }
    }
}
";
	}

	public static final SHA256_SOURCE = "object Sha256 {
    fun make(bytes: ByteArray): ByteArray {
        return java.security.MessageDigest.getInstance(\"SHA-256\").digest(bytes)
    }
    fun encode(s: String): String {
        val digest = make(s.encodeToByteArray())
        return digest.joinToString(\"\") { \"%02x\".format(it) }
    }
}
";

	public static final EREG_SOURCE = "class EReg(pattern: String, options: String) {
    private val global: Boolean = options.contains('g')
    private val regex: Regex = run {
        val opts = mutableSetOf<RegexOption>()
        if (options.contains('i')) opts.add(RegexOption.IGNORE_CASE)
        if (options.contains('m')) opts.add(RegexOption.MULTILINE)
        if (options.contains('s')) opts.add(RegexOption.DOT_MATCHES_ALL)
        Regex(pattern, opts)
    }
    private var lastInput: String = \"\"
    private var lastMatch: MatchResult? = null

    fun match(s: String): Boolean {
        lastInput = s
        lastMatch = regex.find(s)
        return lastMatch != null
    }

    fun matched(n: Int): String {
        val m = lastMatch ?: throw RuntimeException(\"Invalid match index\")
        return m.groupValues.getOrNull(n) ?: \"\"
    }

    fun matchedLeft(): String {
        val m = lastMatch ?: throw RuntimeException(\"No match\")
        return lastInput.substring(0, m.range.first)
    }

    fun matchedRight(): String {
        val m = lastMatch ?: throw RuntimeException(\"No match\")
        return lastInput.substring(m.range.last + 1)
    }

    fun matchedPos(): Int {
        val m = lastMatch ?: throw RuntimeException(\"No match\")
        return m.range.first
    }

    fun matchSub(s: String, pos: Int, len: Int = -1): Boolean {
        lastInput = s
        val end = if (len < 0) s.length else (pos + len).coerceAtMost(s.length)
        val sub = s.substring(pos, end)
        lastMatch = regex.find(sub)
        return lastMatch != null
    }

    fun replace(s: String, by: String): String {
        return if (global) regex.replace(s, by) else regex.replaceFirst(s, by)
    }

    fun split(s: String): MutableList<String> {
        return if (global) regex.split(s).toMutableList() else regex.split(s, limit = 2).toMutableList()
    }
}
";

	public static final PROCESS_SOURCE = "import kotlin.system.exitProcess

data class ProcessEnv(val name: String, val value: String)
data class ProcessResult(val code: Int, val stdout: String, val stderr: String)

object Process {
    private var programArgs: MutableList<String> = mutableListOf()

    fun storeArgs(args: Array<String>) {
        programArgs = args.toMutableList()
    }

    fun args(): MutableList<String> = programArgs

    fun exit(code: Int) {
        exitProcess(code)
    }

    fun cwd(): String = System.getProperty(\"user.dir\")

    fun platform(): String {
        val name = System.getProperty(\"os.name\").lowercase()
        return if (name.contains(\"mac\")) \"darwin\" else if (name.contains(\"win\")) \"windows\" else \"linux\"
    }

    fun run(command: String, args: MutableList<String>, cwd: String, env: MutableList<ProcessEnv>): ProcessResult {
        val builder = ProcessBuilder(listOf(command) + args)
        builder.directory(java.io.File(cwd))
        for (entry in env) builder.environment()[entry.name] = entry.value
        val child = builder.start()
        var stdout = \"\"
        var stderr = \"\"
        val outThread = Thread { stdout = child.inputStream.bufferedReader().readText() }
        val errThread = Thread { stderr = child.errorStream.bufferedReader().readText() }
        outThread.start()
        errThread.start()
        val code = child.waitFor()
        outThread.join()
        errThread.join()
        return ProcessResult(code = code, stdout = stdout, stderr = stderr)
    }
}
";

	public static final ENV_SOURCE = "object Env {
    private val setValues = HashMap<String, String>()
    private val removedKeys = HashSet<String>()

    fun get(key: String): String? {
        if (removedKeys.contains(key)) {
            return null
        }
        val value = setValues[key]
        if (value != null) {
            return value
        }
        return System.getenv(key)
    }

    fun set(key: String, value: String) {
        removedKeys.remove(key)
        setValues[key] = value
    }

    fun remove(key: String) {
        setValues.remove(key)
        removedKeys.add(key)
    }
}
";

	public static function testSource(ctx:CompileContext, includeResult:Bool = false):String {
		var real = FloatPrecision.isF32(ctx) ? "Float" : "Double";
		var runtimeImport = ctx.definedValue("runtime-import");
		if (runtimeImport == null || runtimeImport == "") {
			ctx.error("runtime-import define is required to emit Kotlin test runtime source");
			runtimeImport = "";
		}
		var resultImport = includeResult
			? 'import ${runtimeImport}.BoringResult\n'
			: "";
		var expectErrMethod = includeResult
			? '    fun <T, E> expectErr(res: BoringResult<T, E>, message: String? = null): E? {\n'
				+ '        return when (res) {\n'
				+ '            is BoringResult.Err -> res.error\n'
				+ '            is BoringResult.Ok -> {\n'
				+ '                TestCore.fail(if (!message.isNullOrEmpty()) message else "expected Err, got Ok")\n'
				+ '                null\n'
				+ '            }\n'
				+ '        }\n'
				+ '    }\n\n'
			: "";
		return 'import java.io.File
import java.io.FileWriter
import ${runtimeImport}.FPHelper
${resultImport}
object Test {
    private var currentTestId: String? = null

    fun currentTestIdState(): String = currentTestId ?: ""

    private fun timeoutBudgetMs(): Long {
        val raw = System.getenv("BORING_TEST_TIMEOUT_MS")
        val parsed = raw?.toLongOrNull()
        return if (parsed != null && parsed > 0) parsed else 5000L
    }

    fun recordNotApplicable(id: String, name: String) {
        recordResult(id, name, "not_applicable", null)
    }

    fun run(id: String, name: String, body: () -> Unit) {
        currentTestId = id
        val budgetMs = timeoutBudgetMs()
        val startedAt = System.nanoTime()
        try {
            body()
            val elapsedMs = (System.nanoTime() - startedAt) / 1000000L
            if (elapsedMs >= budgetMs) {
                throw AssertionError("this test timed out after " + budgetMs + "ms")
            }
            currentTestId = null
            recordResult(id, name, "pass", null)
        } catch (e: Throwable) {
            currentTestId = null
            val msg = e.message ?: e.toString()
            recordResult(id, name, "fail", msg)
            throw e
        }
    }

    fun ok(condition: Boolean, message: String? = null) {
        TestCore.ok(condition, message ?: "")
    }

    fun fail(message: String) {
        TestCore.fail(message)
    }

    fun equalsFloat(expected: ${real}, actual: ${real}, tolerance: ${real}, message: String? = null) {
        TestCore.equalsFloatTolerance(expected, actual, tolerance, message ?: "")
    }

    fun equalsFloat(expected: Int, actual: ${real}, tolerance: ${real}, message: String? = null) {
        TestCore.equalsFloatTolerance(expected.to${real}(), actual, tolerance, message ?: "")
    }

    fun equalsFloat(expected: ${real}, actual: Int, tolerance: ${real}, message: String? = null) {
        TestCore.equalsFloatTolerance(expected, actual.to${real}(), tolerance, message ?: "")
    }

${expectErrMethod}    fun equals(expected: Boolean?, actual: Boolean?, message: String? = null) {
        if (expected == null || actual == null) {
            if (expected != actual) {
                TestCore.reportFailure(message ?: "", formatValue(expected), formatValue(actual))
            }
        } else {
            TestCore.equalsBool(expected, actual, message ?: "")
        }
    }

    fun equals(expected: Int?, actual: Int?, message: String? = null) {
        if (expected == null || actual == null) {
            if (expected != actual) {
                TestCore.reportFailure(message ?: "", formatValue(expected), formatValue(actual))
            }
        } else {
            TestCore.equalsInt(expected, actual, message ?: "")
        }
    }

    fun equals(expected: ${real}?, actual: ${real}?, message: String? = null) {
        if (expected == null || actual == null) {
            if (expected != actual) {
                TestCore.reportFailure(message ?: "", formatValue(expected), formatValue(actual))
            }
        } else {
            TestCore.equalsFloat(expected, actual, message ?: "")
        }
    }

    fun equals(expected: String?, actual: String?, message: String? = null) {
        if (expected == null || actual == null) {
            if (expected != actual) {
                TestCore.reportFailure(message ?: "", formatValue(expected), formatValue(actual))
            }
        } else {
            TestCore.equalsString(expected, actual, message ?: "")
        }
    }

    fun equals(expected: ${real}, actual: Int, message: String? = null) {
        equals(expected, actual.to${real}(), message)
    }

    fun equals(expected: Int, actual: ${real}, message: String? = null) {
        equals(expected.to${real}(), actual, message)
    }

    fun <T> equals(expected: List<T>?, actual: List<T>?, message: String? = null) {
        if (expected != actual) {
            TestCore.reportFailure(message ?: "", expected?.toString() ?: "null", actual?.toString() ?: "null")
        }
    }

    fun equals(expected: Any?, actual: Any?, message: String? = null) {
        if (expected != actual) {
            TestCore.reportFailure(message ?: "", expected?.toString() ?: "null", actual?.toString() ?: "null")
        }
    }

    fun reportFailure(message: String?, expectedStr: String, actualStr: String) {
        TestCore.reportFailure(message ?: "", expectedStr, actualStr)
    }

    fun formatValue(v: Boolean?): String = if (v == null) "null" else TestCore.formatBool(v)
    fun formatValue(v: Int?): String = if (v == null) "null" else TestCore.formatInt(v)
    fun formatValue(v: ${real}?): String = if (v == null) "null" else TestCore.formatFloat(v)
    fun formatValue(v: String?): String = if (v == null) "null" else "\\"\" + TestCore.escapeJson(v) + "\\"\"
    fun formatValue(v: ByteArray): String = TestCore.formatBytes(v)

    fun formatFloat(v: ${real}): String = FPHelper.formatFloat(v)

    fun formatBytes(b: ByteArray): String = TestCore.formatBytes(b)

    fun escapeJson(s: String): String = TestCore.escapeJson(s)

    private fun recordResult(id: String, name: String, verdict: String, message: String?) {
        val jsonLine = if (verdict == "not_applicable") {
            TestCore.notApplicableLine(id, name)
        } else {
            TestCore.resultLine(id, name, verdict == "fail", message ?: "")
        }
        val envPath = System.getenv("BORING_TEST_RESULTS")
        val filePath = if (envPath != null && envPath.isNotEmpty()) envPath else "out/test-results/kotlin.jsonl"
        val file = File(filePath)
        val parent = file.parentFile
        if (parent != null && !parent.exists()) {
            parent.mkdirs()
        }
        FileWriter(file, true).use<FileWriter, Unit> { writer ->
            writer.write(jsonLine)
        }
    }
}
';
	}

	public static function testCoreSource(ctx:CompileContext):String {
		var real = FloatPrecision.isF32(ctx) ? "Float" : "Double";
		var zero = FloatPrecision.isF32(ctx) ? "0.0f" : "0.0";
		var runtimeImport = ctx.definedValue("runtime-import");
		var fpImport = (runtimeImport != null && runtimeImport != "")
			? 'import ${runtimeImport}.FPHelper\n\n'
			: "";
		return fpImport + 'object TestCore {
    fun ok(condition: Boolean, message: String) {
        if (!condition) {
            throw AssertionError(formatCanonicalMessage(Test.currentTestIdState(), message, "", "", false))
        }
    }

    fun fail(message: String) {
        throw AssertionError(formatCanonicalMessage(Test.currentTestIdState(), message, "", "", false))
    }

    fun equalsBool(expected: Boolean, actual: Boolean, message: String) {
        if (expected != actual) {
            throw AssertionError(formatCanonicalMessage(Test.currentTestIdState(), message, formatBool(expected), formatBool(actual), true))
        }
    }

    fun equalsInt(expected: Int, actual: Int, message: String) {
        if (expected != actual) {
            throw AssertionError(formatCanonicalMessage(Test.currentTestIdState(), message, formatInt(expected), formatInt(actual), true))
        }
    }

    fun equalsFloat(expected: ${real}, actual: ${real}, message: String) {
        if (expected != actual) {
            throw AssertionError(formatCanonicalMessage(Test.currentTestIdState(), message, formatFloat(expected), formatFloat(actual), true))
        }
    }

    fun equalsFloatTolerance(expected: ${real}, actual: ${real}, tolerance: ${real}, message: String) {
        if (expected != actual) {
            val diff = kotlin.math.abs(expected - actual)
            if (diff.isNaN() || diff > tolerance) {
                throw AssertionError(formatCanonicalMessage(Test.currentTestIdState(), message, formatFloat(expected), formatFloat(actual), true))
            }
        }
    }

    fun equalsString(expected: String, actual: String, message: String) {
        if (expected != actual) {
            throw AssertionError(formatCanonicalMessage(Test.currentTestIdState(), message, formatString(expected), formatString(actual), true))
        }
    }

    fun reportFailure(message: String, expectedStr: String, actualStr: String) {
        throw AssertionError(formatCanonicalMessage(Test.currentTestIdState(), message, expectedStr, actualStr, true))
    }

    fun formatBool(v: Boolean): String = if (v) "true" else "false"

    fun formatInt(v: Int): String = v.toString()

    fun formatFloat(v: ${real}): String {
        if (v.isNaN()) return "NaN"
        if (v == ${real}.POSITIVE_INFINITY) return "Infinity"
        if (v == ${real}.NEGATIVE_INFINITY) return "-Infinity"
        if (v == ${zero}) return "0"
        return FPHelper.formatFloat(v)
    }

    fun formatString(v: String): String = "\\"" + escapeJson(v) + "\\""

    fun formatBytes(b: ByteArray): String {
        val out = StringBuilder(b.size * 2)
        for (byte in b) {
            val value = byte.toInt() and 0xFF
            out.append(hexDigit((value ushr 4) and 15))
            out.append(hexDigit(value and 15))
        }
        return out.toString()
    }

    fun escapeJson(s: String): String {
        val out = StringBuilder(s.length)
        var i = 0
        while (i < s.length) {
            val ch = s[i]
            val code = ch.code
            when {
                code == 34 -> out.append("\\\\\\"")
                code == 92 -> out.append("\\\\\\\\")
                code == 10 -> out.append("\\\\n")
                code == 13 -> out.append("\\\\r")
                code == 9 -> out.append("\\\\t")
                code < 32 -> {
                    out.append("\\\\u")
                    out.append(hexDigit((code ushr 12) and 15))
                    out.append(hexDigit((code ushr 8) and 15))
                    out.append(hexDigit((code ushr 4) and 15))
                    out.append(hexDigit(code and 15))
                }
                else -> out.append(ch)
            }
            i += 1
        }
        return out.toString()
    }

    fun formatCanonicalMessage(id: String, message: String, expectedStr: String, actualStr: String, isEquals: Boolean): String {
        val out = StringBuilder("test failed: ").append(id)
        if (message.isNotEmpty()) {
            out.append("\\n  message: ").append(message)
        }
        if (isEquals) {
            out.append("\\n  expected: ").append(expectedStr)
            out.append("\\n  actual:   ").append(actualStr)
        }
        return out.toString()
    }

    fun resultLine(id: String, name: String, failed: Boolean, message: String): String {
        if (failed) {
            return "{\\"id\\":\\"" + escapeJson(id) + "\\",\\"name\\":\\"" + escapeJson(name) + "\\",\\"verdict\\":\\"fail\\",\\"message\\":\\"" + escapeJson(message) + "\\"}\\n"
        }
        return "{\\"id\\":\\"" + escapeJson(id) + "\\",\\"name\\":\\"" + escapeJson(name) + "\\",\\"verdict\\":\\"pass\\"}\\n"
    }

    fun notApplicableLine(id: String, name: String): String {
        return "{\\"id\\":\\"" + escapeJson(id) + "\\",\\"name\\":\\"" + escapeJson(name) + "\\",\\"verdict\\":\\"not_applicable\\"}\\n"
    }

    private fun hexDigit(nibble: Int): Char = if (nibble < 10) (48 + nibble).toChar() else (87 + nibble).toChar()
}
';
	}

	public static final RESULT_SOURCE = "private var boringCaptureStack: Boolean = false

fun setBoringCaptureStack(enabled: Boolean) {
    boringCaptureStack = enabled
}

fun getBoringCaptureStack(): Boolean = boringCaptureStack

class _BoringErr(
    val payload: Any?,
    val origin: String,
    val trail: MutableList<String> = mutableListOf(),
) : RuntimeException() {
    fun pushTrace(site: String): _BoringErr {
        trail.add(site)
        return this
    }
}

sealed class BoringResult<out T, out E> {
    abstract val ordinal: Int
    data class Ok<out T>(val value: T) : BoringResult<T, Nothing>() {
        override val ordinal: Int get() = 0
    }
    data class Err<out E>(val error: E) : BoringResult<Nothing, E>() {
        override val ordinal: Int get() = 1
    }
}

inline fun <T, E> boringCapture(block: () -> T): BoringResult<T, E> {
    return try {
        BoringResult.Ok(block())
    } catch (ex: _BoringErr) {
        @Suppress(\"UNCHECKED_CAST\")
        BoringResult.Err(ex.payload as E)
    }
}
";

	public static final SORTED_TABLE_SOURCE:String = "
@Suppress(\"UNCHECKED_CAST\")
private fun <K> defaultSortedCompare(a: K, b: K): Int {
    if (a == null && b == null) return 0
    if (a == null) return -1
    if (b == null) return 1
    if (a is Int && b is Int) return if (a < b) -1 else if (a > b) 1 else 0
    if (a is String && b is String) return a.compareTo(b)
    if (a is Comparable<*> && b is Comparable<*>) {
        return try {
            (a as Comparable<Any?>).compareTo(b)
        } catch (_: ClassCastException) {
            a.toString().compareTo(b.toString())
        }
    }
    return a.toString().compareTo(b.toString())
}

private val DEFAULT_SORTED_COMPARE: (Any?, Any?) -> Int = ::defaultSortedCompare
private val INT_SORTED_COMPARE: (Int, Int) -> Int = ::compareInts
private val STR_SORTED_COMPARE: (String, String) -> Int = ::compareStrings

fun compareInts(a: Int, b: Int): Int = a.compareTo(b)

fun compareStrings(a: String, b: String): Int = a.compareTo(b)

@Suppress(\"UNCHECKED_CAST\")
private fun isStandardIntCompare(cmp: Function2<*, *, Int>): Boolean =
    cmp === DEFAULT_SORTED_COMPARE || cmp === INT_SORTED_COMPARE || cmp == DEFAULT_SORTED_COMPARE || cmp == INT_SORTED_COMPARE

@Suppress(\"UNCHECKED_CAST\")
private fun isStandardStringCompare(cmp: Function2<*, *, Int>): Boolean =
    cmp === DEFAULT_SORTED_COMPARE || cmp === STR_SORTED_COMPARE || cmp == DEFAULT_SORTED_COMPARE || cmp == STR_SORTED_COMPARE

private val EMPTY_SORTED_MAP_TABLE: SortedMapTable<Any?, Any?> =
    SortedMapTable(emptyList(), emptyList(), DEFAULT_SORTED_COMPARE)

private val EMPTY_SORTED_SET_TABLE: SortedSetTable<Any?> =
    SortedSetTable(emptyList(), DEFAULT_SORTED_COMPARE)

private val EMPTY_MUTABLE_KEYS: MutableList<Any?> = ArrayList(0)
private val EMPTY_MUTABLE_VALUES: MutableList<Any?> = ArrayList(0)

private fun cmpKeys(a: Any?, b: Any?, cmp: (Any?, Any?) -> Int): Int {
    if (a is Int && b is Int && isStandardIntCompare(cmp)) {
        return if (a < b) -1 else if (a > b) 1 else 0
    }
    if (a is String && b is String && isStandardStringCompare(cmp)) {
        return a.compareTo(b)
    }
    return cmp(a, b)
}

@Suppress(\"UNCHECKED_CAST\")
class SortedMapTable<K, V>(
    private val keysList: List<K>,
    private val valuesList: List<V>,
    private val compare: (K, K) -> Int = ::defaultSortedCompare
) {
    private var intKeys: IntArray? = null
    private var strKeys: Array<String>? = null
    private var singleIntKey: Int = 0
    private var fastKind: Byte = 0 // 0=generic, 1=int[], 2=str[], 3=single int, 4=single str

    init {
        val sz = keysList.size
        if (sz > 0) {
            val first = keysList[0]
            if (first is Int && isStandardIntCompare(compare)) {
                if (sz == 1) {
                    singleIntKey = first
                    fastKind = 3
                } else {
                    val arr = IntArray(sz)
                    var ok = true
                    for (i in keysList.indices) {
                        val item = keysList[i]
                        if (item is Int) arr[i] = item else { ok = false; break }
                    }
                    if (ok) {
                        intKeys = arr
                        fastKind = 1
                    }
                }
            } else if (first is String && isStandardStringCompare(compare)) {
                if (sz == 1) {
                    fastKind = 4
                } else {
                    val arr = Array<String>(sz) { \"\" }
                    var ok = true
                    for (i in keysList.indices) {
                        val item = keysList[i]
                        if (item is String) arr[i] = item else { ok = false; break }
                    }
                    if (ok) {
                        strKeys = arr
                        fastKind = 2
                    }
                }
            }
        }
    }

    fun size(): Int = keysList.size
    val size: Int get() = keysList.size

    fun keyAt(index: Int): K = keysList[index]
    fun valueAt(index: Int): V = valuesList[index]

    fun indexOf(key: K): Int {
        val sz = keysList.size
        if (sz == 0) return -1
        if (fastKind == 3.toByte() && key is Int) return if (singleIntKey == key) 0 else -1
        if (fastKind == 4.toByte() && key is String) return if (keysList[0] == key) 0 else -1
        if (fastKind == 1.toByte() && key is Int) {
            val arr = intKeys!!
            var lo = 0
            var hi = sz - 1
            while (lo <= hi) {
                val mid = (lo + hi) ushr 1
                val cur = arr[mid]
                if (cur < key) lo = mid + 1
                else if (cur > key) hi = mid - 1
                else return mid
            }
            return -1
        }
        if (fastKind == 2.toByte() && key is String) {
            val arr = strKeys!!
            var lo = 0
            var hi = sz - 1
            while (lo <= hi) {
                val mid = (lo + hi) ushr 1
                val cmp = arr[mid].compareTo(key)
                if (cmp < 0) lo = mid + 1
                else if (cmp > 0) hi = mid - 1
                else return mid
            }
            return -1
        }
        var lo = 0
        var hi = sz - 1
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val cmp = compare(keysList[mid], key)
            if (cmp < 0) lo = mid + 1
            else if (cmp > 0) hi = mid - 1
            else return mid
        }
        return -1
    }

    fun has(key: K): Boolean = indexOf(key) >= 0

    fun get(key: K): V? {
        val idx = indexOf(key)
        return if (idx >= 0) valuesList[idx] else null
    }

    fun set(key: K, value: V) {
        val mk = keysList as? MutableList<K> ?: return
        val mv = valuesList as? MutableList<V> ?: return
        var lo = 0
        var hi = mk.size - 1
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val cmp = compare(mk[mid], key)
            if (cmp < 0) lo = mid + 1
            else if (cmp > 0) hi = mid - 1
            else {
                mv[mid] = value
                return
            }
        }
        mk.add(lo, key)
        mv.add(lo, value)
        intKeys = null
        strKeys = null
        fastKind = 0
    }

    fun contentEquals(other: SortedMapTable<K, V>): Boolean {
        if (keysList.size != other.keysList.size) return false
        for (i in keysList.indices) {
            if (keysList[i] != other.keysList[i] || valuesList[i] != other.valuesList[i]) return false
        }
        return true
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is SortedMapTable<*, *>) return false
        if (keysList.size != other.keysList.size) return false
        for (i in keysList.indices) {
            if (keysList[i] != other.keysList[i] || valuesList[i] != other.valuesList[i]) return false
        }
        return true
    }

    override fun hashCode(): Int = 31 * keysList.hashCode() + valuesList.hashCode()

    override fun toString(): String = keysList.indices.joinToString(\", \", \"{\", \"}\") { \"${keysList[it]}=${valuesList[it]}\" }
}

@Suppress(\"UNCHECKED_CAST\")
class SortedMapTableBuilder<K, V>(
    private val compare: (K, K) -> Int = ::defaultSortedCompare
) {
    private var keysList: MutableList<K> = EMPTY_MUTABLE_KEYS as MutableList<K>
    private var valuesList: MutableList<V> = EMPTY_MUTABLE_VALUES as MutableList<V>
    private var shared: Boolean = false
    private val stdIntCmp: Boolean = isStandardIntCompare(compare)
    private val stdStrCmp: Boolean = if (stdIntCmp) false else isStandardStringCompare(compare)

    private fun cmpKey(a: K, b: K): Int {
        if (stdIntCmp && a is Int && b is Int) {
            return if (a < b) -1 else if (a > b) 1 else 0
        }
        if (stdStrCmp && a is String && b is String) {
            return a.compareTo(b)
        }
        return compare(a, b)
    }

    fun put(key: K, value: V) {
        if (keysList === EMPTY_MUTABLE_KEYS) {
            keysList = ArrayList(4)
            valuesList = ArrayList(4)
            keysList.add(key)
            valuesList.add(value)
            return
        }
        if (shared) {
            keysList = keysList.toMutableList()
            valuesList = valuesList.toMutableList()
            shared = false
        }
        val sz = keysList.size
        if (sz == 0) {
            keysList.add(key)
            valuesList.add(value)
            return
        }
        val lastCmp = cmpKey(keysList[sz - 1], key)
        if (lastCmp < 0) {
            keysList.add(key)
            valuesList.add(value)
            return
        }
        if (lastCmp == 0) {
            valuesList[sz - 1] = value
            return
        }
        var lo = 0
        var hi = sz - 2
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val cmp = cmpKey(keysList[mid], key)
            if (cmp < 0) lo = mid + 1
            else if (cmp > 0) hi = mid - 1
            else {
                valuesList[mid] = value
                return
            }
        }
        keysList.add(lo, key)
        valuesList.add(lo, value)
    }

    fun has(key: K): Boolean {
        val sz = keysList.size
        if (sz == 0) return false
        var lo = 0
        var hi = sz - 1
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val cmp = cmpKey(keysList[mid], key)
            if (cmp < 0) lo = mid + 1
            else if (cmp > 0) hi = mid - 1
            else return true
        }
        return false
    }

    fun get(key: K): V? {
        val sz = keysList.size
        if (sz == 0) return null
        var lo = 0
        var hi = sz - 1
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val cmp = cmpKey(keysList[mid], key)
            if (cmp < 0) lo = mid + 1
            else if (cmp > 0) hi = mid - 1
            else return valuesList[mid]
        }
        return null
    }

    fun size(): Int = keysList.size
    val size: Int get() = keysList.size

    fun build(): SortedMapTable<K, V> {
        if (keysList.isEmpty() && (compare === DEFAULT_SORTED_COMPARE || compare === INT_SORTED_COMPARE || compare === STR_SORTED_COMPARE)) {
            return EMPTY_SORTED_MAP_TABLE as SortedMapTable<K, V>
        }
        shared = true
        return SortedMapTable(keysList, valuesList, compare)
    }
}

@Suppress(\"UNCHECKED_CAST\")
object SortedMap {
    fun <K, V> builder(compare: ((K, K) -> Int)? = null): SortedMapTableBuilder<K, V> =
        if (compare != null) SortedMapTableBuilder(compare) else SortedMapTableBuilder(DEFAULT_SORTED_COMPARE as (K, K) -> Int)
}

@Suppress(\"UNCHECKED_CAST\")
class SortedSetTable<K>(
    private val items: List<K>,
    private val compare: (K, K) -> Int = ::defaultSortedCompare
) {
    private var intKeys: IntArray? = null
    private var strKeys: Array<String>? = null
    private var singleIntKey: Int = 0
    private var fastKind: Byte = 0 // 0=generic, 1=int[], 2=str[], 3=single int, 4=single str

    init {
        val sz = items.size
        if (sz > 0) {
            val first = items[0]
            if (first is Int && isStandardIntCompare(compare)) {
                if (sz == 1) {
                    singleIntKey = first
                    fastKind = 3
                } else {
                    val arr = IntArray(sz)
                    var ok = true
                    for (i in items.indices) {
                        val item = items[i]
                        if (item is Int) arr[i] = item else { ok = false; break }
                    }
                    if (ok) {
                        intKeys = arr
                        fastKind = 1
                    }
                }
            } else if (first is String && isStandardStringCompare(compare)) {
                if (sz == 1) {
                    fastKind = 4
                } else {
                    val arr = Array<String>(sz) { \"\" }
                    var ok = true
                    for (i in items.indices) {
                        val item = items[i]
                        if (item is String) arr[i] = item else { ok = false; break }
                    }
                    if (ok) {
                        strKeys = arr
                        fastKind = 2
                    }
                }
            }
        }
    }

    fun size(): Int = items.size
    val size: Int get() = items.size

    fun at(index: Int): K = items[index]

    fun has(key: K): Boolean {
        val sz = items.size
        if (sz == 0) return false
        if (fastKind == 3.toByte() && key is Int) return singleIntKey == key
        if (fastKind == 4.toByte() && key is String) return items[0] == key
        if (fastKind == 1.toByte() && key is Int) {
            val arr = intKeys!!
            if (sz == 1) return arr[0] == key
            var lo = 0
            var hi = sz - 1
            while (lo <= hi) {
                val mid = (lo + hi) ushr 1
                val cur = arr[mid]
                if (cur < key) lo = mid + 1
                else if (cur > key) hi = mid - 1
                else return true
            }
            return false
        }
        if (fastKind == 2.toByte() && key is String) {
            val arr = strKeys!!
            var lo = 0
            var hi = sz - 1
            while (lo <= hi) {
                val mid = (lo + hi) ushr 1
                val cmp = arr[mid].compareTo(key)
                if (cmp < 0) lo = mid + 1
                else if (cmp > 0) hi = mid - 1
                else return true
            }
            return false
        }
        var lo = 0
        var hi = sz - 1
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val cmp = compare(items[mid], key)
            if (cmp < 0) lo = mid + 1
            else if (cmp > 0) hi = mid - 1
            else return true
        }
        return false
    }

    fun contentEquals(other: SortedSetTable<K>): Boolean {
        if (items.size != other.items.size) return false
        for (i in items.indices) {
            if (items[i] != other.items[i]) return false
        }
        return true
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is SortedSetTable<*>) return false
        if (items.size != other.items.size) return false
        for (i in items.indices) {
            if (items[i] != other.items[i]) return false
        }
        return true
    }

    override fun hashCode(): Int = items.hashCode()

    override fun toString(): String = items.joinToString(\", \", \"[\", \"]\")
}

@Suppress(\"UNCHECKED_CAST\")
class SortedSetTableBuilder<K>(
    private val compare: (K, K) -> Int = ::defaultSortedCompare
) {
    private var items: MutableList<K> = EMPTY_MUTABLE_KEYS as MutableList<K>
    private var shared: Boolean = false
    private val stdIntCmp: Boolean = isStandardIntCompare(compare)
    private val stdStrCmp: Boolean = if (stdIntCmp) false else isStandardStringCompare(compare)

    private fun cmpKey(a: K, b: K): Int {
        if (stdIntCmp && a is Int && b is Int) {
            return if (a < b) -1 else if (a > b) 1 else 0
        }
        if (stdStrCmp && a is String && b is String) {
            return a.compareTo(b)
        }
        return compare(a, b)
    }

    fun put(key: K) {
        if (items === EMPTY_MUTABLE_KEYS) {
            items = ArrayList(4)
            items.add(key)
            return
        }
        if (shared) {
            items = items.toMutableList()
            shared = false
        }
        val sz = items.size
        if (sz == 0) {
            items.add(key)
            return
        }
        val lastCmp = cmpKey(items[sz - 1], key)
        if (lastCmp < 0) {
            items.add(key)
            return
        }
        if (lastCmp == 0) return
        var lo = 0
        var hi = sz - 2
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val cmp = cmpKey(items[mid], key)
            if (cmp < 0) lo = mid + 1
            else if (cmp > 0) hi = mid - 1
            else return
        }
        items.add(lo, key)
    }

    fun has(key: K): Boolean {
        val sz = items.size
        if (sz == 0) return false
        var lo = 0
        var hi = sz - 1
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val cmp = cmpKey(items[mid], key)
            if (cmp < 0) lo = mid + 1
            else if (cmp > 0) hi = mid - 1
            else return true
        }
        return false
    }

    fun size(): Int = items.size
    val size: Int get() = items.size

    fun build(): SortedSetTable<K> {
        if (items.isEmpty() && (compare === DEFAULT_SORTED_COMPARE || compare === INT_SORTED_COMPARE || compare === STR_SORTED_COMPARE)) {
            return EMPTY_SORTED_SET_TABLE as SortedSetTable<K>
        }
        shared = true
        return SortedSetTable(items, compare)
    }
}

@Suppress(\"UNCHECKED_CAST\")
object SortedSet {
    fun <K> builder(compare: ((K, K) -> Int)? = null): SortedSetTableBuilder<K> =
        if (compare != null) SortedSetTableBuilder(compare) else SortedSetTableBuilder(DEFAULT_SORTED_COMPARE as (K, K) -> Int)
}

@Suppress(\"UNCHECKED_CAST\")
object SortedTable {
    fun compareInts(a: Int, b: Int): Int = a.compareTo(b)
    fun compareStrings(a: String, b: String): Int = a.compareTo(b)
    fun <K, V> mapBuilder(compare: (K, K) -> Int = ::defaultSortedCompare): SortedMapTableBuilder<K, V> = SortedMapTableBuilder(compare)
    fun <K> setBuilder(compare: (K, K) -> Int = ::defaultSortedCompare): SortedSetTableBuilder<K> = SortedSetTableBuilder(compare)
}

@Suppress(\"UNCHECKED_CAST\")
fun <K, V> mapBuilder(compare: (K, K) -> Int = ::defaultSortedCompare): SortedMapTableBuilder<K, V> = SortedMapTableBuilder(compare)
@Suppress(\"UNCHECKED_CAST\")
fun <K> setBuilder(compare: (K, K) -> Int = ::defaultSortedCompare): SortedSetTableBuilder<K> = SortedSetTableBuilder(compare)
";
}

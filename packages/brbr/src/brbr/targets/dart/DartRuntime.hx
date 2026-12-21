package brbr.targets.dart;

/**
 * Source of the runtime library emitted next to the generated files
 * (docs/specs/stdlib/06-std-modules.md). It only hosts what the translatable
 * subset cannot express inline: the Int64 bit representation
 * (stdlib/05), the exception base class of features/06, and the
 * unit-order comparator tear-off the sorted builders bind
 * (stdlib/07). Dart uses the list itself for haxe.io.BytesBuffer
 * (stdlib/02), and native String provides the UTF-16 view. Resident
 * modules compile through the normal pipeline and append after this prelude.
 */
class DartRuntime {
	public static final SOURCE = "

/// Carry the bit patterns as the signed halves the codec boundaries
/// read, recombined through a typed view at the float edge.
class Int64Halves {
  final int high;
  final int low;

  Int64Halves(this.high, this.low);
}

/// The bit pattern of a double as its two 32-bit halves (stdlib/05).
Int64Halves doubleToI64(double value) {
  final bytes = ByteData(8);
  bytes.setFloat64(0, value, Endian.little);
  return Int64Halves(bytes.getInt32(4, Endian.little), bytes.getInt32(0, Endian.little));
}

/// The double of two 32-bit halves (stdlib/05).
double i64ToDouble(int low, int high) {
  final bytes = ByteData(8);
  bytes.setInt32(0, low, Endian.little);
  bytes.setInt32(4, high, Endian.little);
  return bytes.getFloat64(0, Endian.little);
}

/// The bit pattern of a float as a signed 32-bit integer (stdlib/05).
int floatToI32(double value) {
  final bytes = ByteData(4);
  bytes.setFloat32(0, value, Endian.little);
  return bytes.getInt32(0, Endian.little);
}

/// The float from a signed 32-bit raw bit pattern (stdlib/05).
double i32ToFloat(int bits) {
  final bytes = ByteData(4);
  bytes.setInt32(0, bits, Endian.little);
  return bytes.getFloat32(0, Endian.little);
}

/// Canonical Haxe float hash bits (P-13 / Astra ruling): both signed zeroes
/// hash to zero bits, every NaN to the quiet-NaN token, and any other value
/// keeps its IEEE bits (Infinity included). Dart's double exposes no direct
/// bit view, so the raw bits come from a big-endian ByteData round trip.
int haxeFloatHashBits(double value) {
  if (value == 0.0) return 0;
  if (value.isNaN) return 0x7ff8000000000000;
  final bytes = ByteData(8);
  bytes.setFloat64(0, value, Endian.big);
  return bytes.getUint64(0, Endian.big);
}

/// Base class of the exception classes features/06 lowers; the caught
/// side reads the display message through it.
class BoringException implements Exception {
  final String message;

  /// The chained previous exception (features/06 previous chaining).
  final BoringException? previous;

  BoringException(this.message, {this.previous});
}

/// Runtime toggle controlling whether BoringThrownErr captures StackTrace.current.
bool boringCaptureStack = false;

void setBoringCaptureStack(bool enabled) {
  boringCaptureStack = enabled;
}

bool getBoringCaptureStack() {
  return boringCaptureStack;
}

/// Lightweight carrier thrown by zero-allocation std.Result Err paths.
class BoringThrownErr implements Exception {
  final Object? payload;
  final String origin;
  final List<String> trail;
  final StackTrace? stack;

  BoringThrownErr(this.payload, this.origin, [List<String>? trail])
      : trail = trail ?? <String>[],
        stack = boringCaptureStack ? StackTrace.current : null;

  BoringThrownErr pushTrace(String site) {
    trail.add(site);
    return this;
  }
}

/// Materialized representation used only when std.Result escapes return position.
sealed class BoringResult<T, E> {
  const BoringResult();
}

final class BoringOk<T, E> extends BoringResult<T, E> {
  final T value;
  const BoringOk(this.value);
}

final class BoringErr<T, E> extends BoringResult<T, E> {
  final E error;
  const BoringErr(this.error);
}

/// Materializes a zero-allocation Result-returning call into BoringResult.
/// Catches only BoringThrownErr so unrelated Dart Errors propagate untouched.
BoringResult<T, E> boringCapture<T, E>(T Function() fn) {
  try {
    return BoringOk<T, E>(fn());
  } on BoringThrownErr catch (ex) {
    return BoringErr<T, E>(ex.payload as E);
  }
}

/// UTF-16 code-unit ordering of two strings, the order stdlib/07 rules
/// for sorted keys. Native order on this lane already compares by code
/// units, so the helper only provides the tear-off shape the sorted
/// builders bind.
int compareUnitOrder(String a, String b) {
  return a.compareTo(b);
}

/// Canonical float spelling shared by generated business modules.
String formatFloat(double v) {
  if (v.isNaN) return 'NaN';
  if (v == double.infinity) return 'Infinity';
  if (v == double.negativeInfinity) return '-Infinity';
  if (v == 0.0) return '0';
  final a = v.abs();
  if (a >= 0.000001 && a < 1000000000000000000000.0) {
    var s = v.toStringAsFixed(6);
    while (s.contains('.') && s.endsWith('0')) s = s.substring(0, s.length - 1);
    if (s.endsWith('.')) s = s.substring(0, s.length - 1);
    return s;
  }
  var s = v.toString().replaceFirst('E', 'e');
  s = s.replaceFirst('.0e', 'e');
  return s;
}

/// The resident cursor walk (stdlib/03) reads code points through this;
/// the same helper lives privately in every library that inlines the walk.
int _codePointAt(String s, int i) {
  final lead = s.codeUnitAt(i);
  if (lead >= 55296 && lead <= 56319 && i + 1 < s.length) {
    final tail = s.codeUnitAt(i + 1);
    if (tail >= 56320 && tail <= 57343) {
      return 65536 + ((lead - 55296) << 10) + (tail - 56320);
    }
  }
  return lead;
}

/// Minimal Haxe EReg wrapper backed by dart:core RegExp.
class EReg {
  final RegExp _re;
  final bool _global;
  String _input = '';
  RegExpMatch? _lastMatch;

  EReg(String pattern, String options)
      : _global = options.contains('g'),
        _re = RegExp(
          pattern,
          caseSensitive: !options.contains('i'),
          multiLine: options.contains('m'),
          dotAll: options.contains('s'),
          unicode: options.contains('u'),
        );

  bool match(String s) {
    _input = s;
    _lastMatch = _re.firstMatch(s);
    return _lastMatch != null;
  }

  String matched(int n) {
    final m = _lastMatch;
    if (m == null) {
      throw BoringException('Invalid match index');
    }
    return m.group(n) ?? '';
  }

  String matchedLeft() {
    final m = _lastMatch;
    if (m == null) {
      throw BoringException('No string matched');
    }
    return _input.substring(0, m.start);
  }

  String matchedRight() {
    final m = _lastMatch;
    if (m == null) {
      throw BoringException('No string matched');
    }
    return _input.substring(m.end);
  }

  String replace(String s, String by) {
    return _global ? s.replaceAll(_re, by) : s.replaceFirst(_re, by);
  }

  List<String> split(String s) {
    return _global ? s.split(_re) : <String>[s];
  }
}

";

	/**
	 * Source of the synthesized platform host emitted beside the tree
	 * when std.Env or std.Process.args lowers (stdlib/17). The Dart VM
	 * exposes the process environment read-only, so set and remove
	 * cannot reach the host; every std.Env call routes through this
	 * overlay, which records the writes and falls back to the host for
	 * the keys it has never seen. std.Process.args reads the arguments
	 * the generated test entry stored on startup.
	 */
	public static final PLATFORM_HOST_SOURCE = "// Generated by the Boring Dart target. Do not edit.

import 'dart:io';

final Map<String, String> _envSetValues = <String, String>{};
final Set<String> _envRemovedKeys = <String>{};
List<String> _programArgs = <String>[];

/// The value of an environment entry, or null when absent. Writes route
/// through the overlay; keys the overlay has never seen read the host.
String? envGet(String key) {
  if (_envRemovedKeys.contains(key)) {
    return null;
  }
  final value = _envSetValues[key];
  if (value != null) {
    return value;
  }
  return Platform.environment[key];
}

void envSet(String key, String value) {
  _envRemovedKeys.remove(key);
  _envSetValues[key] = value;
}

void envRemove(String key) {
  _envSetValues.remove(key);
  _envRemovedKeys.add(key);
}

void storeArgs(List<String> args) {
  _programArgs = args;
}

/// The program arguments after the program name (stdlib/17).
List<String> processArgs() {
  return _programArgs;
}

bool fsExists(String path) {
  return FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;
}

String fsReadText(String path) {
  return File(path).readAsStringSync();
}

void fsWriteText(String path, String content) {
  File(path).writeAsStringSync(content);
}

void fsCreateDirectory(String path) {
  Directory(path).createSync(recursive: true);
}

void consolePrintln(String line) {
  stdout.writeln(line);
}

void processExit(int code) {
  exit(code);
}
";

	/**
	 * Source of the test host entry. It holds the raise type of this
	 * language, the runner state behind a library-private variable with
	 * one accessor, and the results-file edge: every record appends to
	 * the file named by BORING_TEST_RESULTS, or
	 * out/test-results/dart.jsonl when the variable is unset.
	 */
	public static final TEST_SOURCE = "
/// The code point at a unit index, the private twin of the runtime
/// library's helper; TestCore inlines the same resident cursor walk.
int _codePointAt(String s, int i) {
  final lead = s.codeUnitAt(i);
  if (lead >= 55296 && lead <= 56319 && i + 1 < s.length) {
    final tail = s.codeUnitAt(i + 1);
    if (tail >= 56320 && tail <= 57343) {
      return 65536 + ((lead - 55296) << 10) + (tail - 56320);
    }
  }
  return lead;
}

/// The assertion failure of features/19: the canonical message, raised
/// as a plain exception object the host catches.
class TestFailure implements Exception {
  final String message;

  TestFailure(this.message);
}

String _currentTestId = '';

/// The running test's id, for failure messages raised below the frame
/// that knows it.
String currentTestId() {
  return _currentTestId;
}

/// The wall-clock budget of one test in milliseconds, read from the
/// environment on every run and never at generation time, so one
/// generated tree serves every budget.
int timeoutBudgetMs() {
  final raw = Platform.environment['BORING_TEST_TIMEOUT_MS'];
  final parsed = raw == null ? null : int.tryParse(raw);
  return parsed != null && parsed > 0 ? parsed : 5000;
}

/// The results sink of the test entry (features/19): the file named by
/// BORING_TEST_RESULTS, or out/test-results/dart.jsonl when the
/// variable is unset or empty.
String _resultsPath() {
  final fromEnv = Platform.environment['BORING_TEST_RESULTS'];
  return fromEnv != null && fromEnv.isNotEmpty
      ? fromEnv
      : 'out/test-results/dart.jsonl';
}

/// One record per call: the line appends to the results file and
/// flushes, so a nonzero exit still leaves every written record on
/// disk.
void _writeResultLine(String line) {
  final file = File(_resultsPath());
  if (!file.parent.existsSync()) {
    file.parent.createSync(recursive: true);
  }
  file.writeAsStringSync(line, mode: FileMode.append, flush: true);
}

/// A test this target excludes (features/19): the entry does not run
/// the body and writes the not-applicable record instead.
void recordNotApplicable(String id, String name) {
  _writeResultLine(TestCore.notApplicableLine(id, name));
}

bool run(String id, String name, void Function() body) {
  _currentTestId = id;
  var failed = false;
  final budgetMs = timeoutBudgetMs();
  final startedAt = Stopwatch()..start();
  try {
    body();
    if (startedAt.elapsedMilliseconds >= budgetMs) {
      throw TestFailure(
          'this test timed out after ' + budgetMs.toString() + 'ms');
    }
    _writeResultLine(TestCore.resultLine(id, name, false, ''));
  } on TestFailure catch (e) {
    failed = true;
    _writeResultLine(TestCore.resultLine(id, name, true, e.message));
  } on runtime.BoringException catch (e) {
    failed = true;
    _writeResultLine(TestCore.resultLine(id, name, true, e.message));
  } catch (e) {
    failed = true;
    _writeResultLine(TestCore.resultLine(id, name, true, e.toString()));
  }
  _currentTestId = '';
  return failed;
}
";
}

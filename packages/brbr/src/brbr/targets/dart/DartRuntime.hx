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

  String get_message() => message;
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
  int get index => this is BoringOk<T, E> ? 0 : 1;
  T get arg0 => (this as BoringOk<T, E>).value;
  E get err0 => (this as BoringErr<T, E>).error;
  T get value => (this as BoringOk<T, E>).value;
  E get error => (this as BoringErr<T, E>).error;
}

final class BoringOk<T, E> extends BoringResult<T, E> {
  final T value;
  const BoringOk(this.value);
}

final class BoringErr<T, E> extends BoringResult<T, E> {
  final E error;
  const BoringErr(this.error);
}

extension BoringUint8ListBlitExt on Uint8List {
  void blit(int pos, Uint8List src, int srcPos, int len) {
    setRange(pos, pos + len, src, srcPos);
  }
  void setFloat(int pos, double value) {
    ByteData.sublistView(this).setFloat32(pos, value, Endian.little);
  }
  void setDouble(int pos, double value) {
    ByteData.sublistView(this).setFloat64(pos, value, Endian.little);
  }
  double getFloat(int pos) =>
      ByteData.sublistView(this).getFloat32(pos, Endian.little);
  double getDouble(int pos) =>
      ByteData.sublistView(this).getFloat64(pos, Endian.little);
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

/// Mutable slot wrapper for lowered `inout` parameters across top-level
/// functions, methods, inheritance overrides, and closures.
class BoringSlot<T> {
  T value;
  BoringSlot(this.value);
}

/// Single isolate-local buffer reused for v1 mixed Float32 narrowing.
final Float32List _f32Buf = Float32List(1);

/// Narrows an IEEE-754 binary64 value to binary32 precision without allocation.
double narrowF32(double value) {
  _f32Buf[0] = value;
  return _f32Buf[0];
}

/// UTF-16 code-unit ordering of two strings, the order stdlib/07 rules
/// for sorted keys. Native order on this lane already compares by code
/// units, so the helper only provides the tear-off shape the sorted
/// builders bind.
int compareUnitOrder(String a, String b) {
  return a.compareTo(b);
}

/// Assigns to a non-nullable growable List index, appending when the index
/// equals the current length and updating in-bounds elements directly.
void listSetGrowNonNull<T>(List<T> list, int index, T value) {
  if (index == list.length) {
    list.add(value);
  } else {
    list[index] = value;
  }
}

T? listSetGrow<T>(List<T?> list, int index, T? value) {
  if (index == list.length) {
    list.add(value);
  } else if (index > list.length) {
    list.length = index + 1;
    list[index] = value;
  } else {
    list[index] = value;
  }
  return value;
}

/// Clamping slice matching Haxe Array.slice semantics (supports negative indices).
List<T> listSlice<T>(List<T> list, int pos, [int? end]) {
  final len = list.length;
  var s = pos < 0 ? len + pos : pos;
  if (s < 0) s = 0;
  if (s > len) s = len;
  var e = end == null ? len : (end < 0 ? len + end : end);
  if (e < s) e = s;
  if (e > len) e = len;
  return list.sublist(s, e);
}

/// Removes and returns the first element, or null if empty (Haxe Array.shift).
T? listShift<T>(List<T> list) {
  if (list.isEmpty) return null;
  return list.removeAt(0);
}

/// In-place reverse matching Haxe Array.reverse semantics.
void listReverse<T>(List<T> list) {
  var i = 0;
  var j = list.length - 1;
  while (i < j) {
    final tmp = list[i];
    list[i] = list[j];
    list[j] = tmp;
    i++;
    j--;
  }
}

/// Clamping substring matching Haxe String.substring semantics.
String stringSubstring(String s, int startIndex, [int? endIndex]) {
  final len = s.length;
  var a = startIndex < 0 ? 0 : (startIndex > len ? len : startIndex);
  var b = endIndex == null ? len : (endIndex < 0 ? 0 : (endIndex > len ? len : endIndex));
  if (a > b) {
    final tmp = a;
    a = b;
    b = tmp;
  }
  return s.substring(a, b);
}

/// Bounds-checked charCodeAt matching Haxe String.charCodeAt semantics.
int? boringCharCodeAt(String s, int index) {
  if (index < 0 || index >= s.length) return null;
  return s.codeUnitAt(index);
}

/// UTF-8 decoding with replacement characters for malformed sequences.
String boringUtf8Decode(Uint8List bytes) => utf8.decode(bytes, allowMalformed: true);

/// Clamping substr matching Haxe String.substr semantics.
String stringSubstr(String s, int pos, [int? length]) {
  final len = s.length;
  var p = pos < 0 ? len + pos : pos;
  if (p < 0) p = 0;
  if (p >= len) return '';
  if (length == null) return s.substring(p);
  if (length <= 0) return '';
  final end = p + length > len ? len : p + length;
  return s.substring(p, end);
}

/// Canonical float spelling shared by generated business modules.
String formatFloat(double? v) {
  if (v == null) return 'null';
  if (v.isNaN) return 'NaN';
  if (v == double.infinity) return 'Infinity';
  if (v == double.negativeInfinity) return '-Infinity';
  if (v == 0.0) return '0';
  var s = v.toString();
  if (s.endsWith('.0')) {
    s = s.substring(0, s.length - 2);
  }
  s = s.replaceFirst('E', 'e');
  s = s.replaceFirst('.0e', 'e');
  return s;
}

/// Strict 32-bit signed Std.parseInt matching Boring contract.
int? boringParseInt(String s) {
  var i = 0;
  while (i < s.length) {
    final c = s.codeUnitAt(i);
    if (c == 9 || c == 10 || c == 11 || c == 12 || c == 13 || c == 32) {
      i++;
    } else {
      break;
    }
  }
  var end = s.length;
  while (end > i) {
    final c = s.codeUnitAt(end - 1);
    if (c == 9 || c == 10 || c == 11 || c == 12 || c == 13 || c == 32) {
      end--;
    } else {
      break;
    }
  }
  if (i >= end) return null;
  final trimmed = s.substring(i, end);
  final parsed = int.tryParse(trimmed);
  if (parsed == null) return null;
  if (parsed < -2147483648 || parsed > 2147483647) return null;
  return parsed;
}

/// Strict Std.parseFloat matching Boring contract (rejects Inf/NaN/hex/junk).
double boringParseFloat(String s) {
  var i = 0;
  while (i < s.length) {
    final c = s.codeUnitAt(i);
    if (c == 9 || c == 10 || c == 11 || c == 12 || c == 13 || c == 32) {
      i++;
    } else {
      break;
    }
  }
  var end = s.length;
  while (end > i) {
    final c = s.codeUnitAt(end - 1);
    if (c == 9 || c == 10 || c == 11 || c == 12 || c == 13 || c == 32) {
      end--;
    } else {
      break;
    }
  }
  if (i >= end) return double.nan;
  final trimmed = s.substring(i, end);
  final re = RegExp(r'^[+-]?(?:[0-9]+(?:\\.[0-9]*)?|\\.[0-9]+)(?:[eE][+-]?[0-9]+)?$');
  if (!re.hasMatch(trimmed)) return double.nan;
  final parsed = double.tryParse(trimmed);
  if (parsed == null || !parsed.isFinite) return double.nan;
  return parsed;
}

/// Canonical Std.string spelling matching Haxe semantics for floats.
String boringStdString(Object? value) {
  if (value is double) return formatFloat(value);
  if (value == null) return 'null';
  if (value is Map) return '{}';
  return value.toString();
}

/// Pure-Dart Unicode code-point helpers behind std.UStringRT.
int uStringCount(String s) {
  final len = s.length;
  for (var i = 0; i < len; i++) {
    if ((s.codeUnitAt(i) & 0xF800) == 0xD800) return s.runes.length;
  }
  return len;
}

int? uStringAt(String s, int index) {
  if (index < 0) return null;
  final len = s.length;
  if (index < len) {
    var hasSurrogate = false;
    for (var i = 0; i <= index; i++) {
      if ((s.codeUnitAt(i) & 0xF800) == 0xD800) {
        hasSurrogate = true;
        break;
      }
    }
    if (!hasSurrogate) return s.codeUnitAt(index);
  }
  var i = 0;
  for (final rune in s.runes) {
    if (i == index) return rune;
    i++;
  }
  return null;
}

String uStringSlice(String s, int from, int? to) {
  final len = s.length;
  final start = from < 0 ? 0 : from;
  final limit = to == null ? len : (to < len ? to : len);
  var hasSurrogate = false;
  for (var i = 0; i < limit; i++) {
    if ((s.codeUnitAt(i) & 0xF800) == 0xD800) {
      hasSurrogate = true;
      break;
    }
  }
  if (!hasSurrogate) {
    final sStart = start > len ? len : start;
    final sEnd = to == null ? len : (to < sStart ? sStart : (to > len ? len : to));
    return s.substring(sStart, sEnd);
  }
  final runes = s.runes.toList(growable: false);
  final rStart = from < 0 ? 0 : (from > runes.length ? runes.length : from);
  final rEnd = to == null ? runes.length : (to < rStart ? rStart : (to > runes.length ? runes.length : to));
  return String.fromCharCodes(runes.sublist(rStart, rEnd));
}

List<int> uStringToCodePoints(String s) => s.runes.toList(growable: true);

class BoringUStringFault {
  const BoringUStringFault();
}

BoringResult<String, BoringUStringFault> uStringFromCodePoint(int code) {
  if (code < 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF)) {
    return BoringErr<String, BoringUStringFault>(const BoringUStringFault());
  }
  return BoringOk<String, BoringUStringFault>(String.fromCharCode(code));
}

String uStringFromCodePointUnchecked(int code) => String.fromCharCode(code);

String uStringFromCodePoints(List<int> codes) => String.fromCharCodes(codes);

/// Pure-Dart SHA-256 (FIPS 180-4) behind haxe.crypto.Sha256.make.
Uint8List boringSha256(Uint8List input) {
  const k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  int rotr(int x, int n) => ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);
  final bitLen = input.length * 8;
  final padLen = ((input.length + 9 + 63) ~/ 64) * 64;
  final msg = Uint8List(padLen);
  msg.setRange(0, input.length, input);
  msg[input.length] = 0x80;
  final view = ByteData.view(msg.buffer);
  view.setUint32(padLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.big);
  view.setUint32(padLen - 4, bitLen & 0xffffffff, Endian.big);
  var h0 = 0x6a09e667;
  var h1 = 0xbb67ae85;
  var h2 = 0x3c6ef372;
  var h3 = 0xa54ff53a;
  var h4 = 0x510e527f;
  var h5 = 0x9b05688c;
  var h6 = 0x1f83d9ab;
  var h7 = 0x5be0cd19;
  final w = Uint32List(64);
  for (var offset = 0; offset < padLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = view.getUint32(offset + i * 4, Endian.big);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    var f = h5;
    var g = h6;
    var h = h7;
    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }
  final out = Uint8List(32);
  final outView = ByteData.view(out.buffer);
  outView.setUint32(0, h0, Endian.big);
  outView.setUint32(4, h1, Endian.big);
  outView.setUint32(8, h2, Endian.big);
  outView.setUint32(12, h3, Endian.big);
  outView.setUint32(16, h4, Endian.big);
  outView.setUint32(20, h5, Endian.big);
  outView.setUint32(24, h6, Endian.big);
  outView.setUint32(28, h7, Endian.big);
  return out;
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
    if (_global) return s.split(_re);
    final m = _re.firstMatch(s);
    if (m == null) return <String>[s];
    return <String>[s.substring(0, m.start), s.substring(m.end)];
  }
}

typedef SortedTableCompare<K> = int Function(K left, K right);

class SortedTable {
  static int compareInts(int a, int b) => a.compareTo(b);

  static int compareStrings(String a, String b) => a.compareTo(b);

  static SortedMapTableBuilder<K, V> mapBuilder<K, V>(SortedTableCompare<K> compare) {
    return SortedMapTableBuilder<K, V>(<K>[], <V>[], compare);
  }

  static SortedSetTableBuilder<K> setBuilder<K>(SortedTableCompare<K> compare) {
    return SortedSetTableBuilder<K>(<K>[], compare);
  }
}

bool _sortedTableSeqEquals(List<Object?> a, List<Object?> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class SortedMapTable<K, V> {
  final List<K> _keys;
  final List<V> _values;
  final SortedTableCompare<K> _compare;

  SortedMapTable(this._keys, this._values, this._compare);

  V? get(K key) {
    final index = _locate(key);
    return index < 0 ? null : _values[index];
  }

  V? get_(K key) => get(key);

  bool has(K key) => _locate(key) >= 0;

  int size() => _keys.length;

  K keyAt(int index) => _keys[index];

  V valueAt(int index) => _values[index];

  bool contentEquals(SortedMapTable<K, V> other) {
    if (size() != other.size()) return false;
    for (var i = 0; i < _keys.length; i++) {
      if (_keys[i] != other._keys[i] || _values[i] != other._values[i]) {
        return false;
      }
    }
    return true;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is SortedMapTable<K, V> &&
        _sortedTableSeqEquals(_keys, other._keys) &&
        _sortedTableSeqEquals(_values, other._values);
  }

  @override
  int get hashCode => Object.hash(Object.hashAll(_keys), Object.hashAll(_values));

  @override
  String toString() {
    final b = StringBuffer('{');
    for (var i = 0; i < _keys.length; i++) {
      if (i > 0) b.write(', ');
      b.write('${_keys[i]}=${_values[i]}');
    }
    b.write('}');
    return b.toString();
  }

  List<K> keys() => List<K>.from(_keys);

  List<V> values() => List<V>.from(_values);

  void set_(K key, V value) {
    final idx = _lowerBound(key);
    if (idx < _keys.length && _compare(_keys[idx], key) == 0) {
      _values[idx] = value;
    } else {
      _keys.insert(idx, key);
      _values.insert(idx, value);
    }
  }

  int _lowerBound(K key) {
    final len = _keys.length;
    if (len == 0) return 0;
    if (identical(_compare, SortedTable.compareInts) && key is int) {
      var lo = 0;
      var hi = len;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        final cur = _keys[mid] as int;
        if (cur < key) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      return lo;
    }
    var lo = 0;
    var hi = len;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final ord = _compare(_keys[mid], key);
      if (ord < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  int _locate(K key) {
    final len = _keys.length;
    if (len == 0) return -1;
    if (identical(_compare, SortedTable.compareInts) && key is int) {
      if (len == 1) return (_keys[0] as int) == key ? 0 : -1;
      var lo = 0;
      var hi = len;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        final cur = _keys[mid] as int;
        if (cur == key) return mid;
        if (cur < key) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      return -1;
    }
    if (identical(_compare, SortedTable.compareStrings) && key is String) {
      if (len == 1) return (_keys[0] as String) == key ? 0 : -1;
      var lo = 0;
      var hi = len;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        final ord = (_keys[mid] as String).compareTo(key);
        if (ord == 0) return mid;
        if (ord < 0) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      return -1;
    }
    var lo = 0;
    var hi = len;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final ord = _compare(_keys[mid], key);
      if (ord == 0) return mid;
      if (ord < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return -1;
  }
}

class SortedMapTableBuilder<K, V> {
  final List<K> _keys;
  final List<V> _values;
  final SortedTableCompare<K> _compare;

  SortedMapTableBuilder(this._keys, this._values, this._compare);

  void put(K key, V value) {
    _keys.add(key);
    _values.add(value);
  }

  void set(K key, V value) => put(key, value);

  void set_(K key, V value) => put(key, value);

  V? get(K key) => get_(key);

  V? get_(K key) {
    for (var i = _keys.length - 1; i >= 0; i--) {
      if (_compare(_keys[i], key) == 0) return _values[i];
    }
    return null;
  }

  int size() => _keys.length;

  SortedMapTable<K, V> build() {
    final len = _keys.length;
    if (len == 0) {
      return SortedMapTable<K, V>(<K>[], <V>[], _compare);
    }
    if (len == 1) {
      return SortedMapTable<K, V>(<K>[_keys[0]], <V>[_values[0]], _compare);
    }
    var strictlySorted = true;
    for (var i = 1; i < len; i++) {
      if (_compare(_keys[i - 1], _keys[i]) >= 0) {
        strictlySorted = false;
        break;
      }
    }
    if (strictlySorted) {
      return SortedMapTable<K, V>(List<K>.of(_keys), List<V>.of(_values), _compare);
    }
    final order = List<int>.generate(len, (i) => i);
    order.sort((a, b) {
      final cmp = _compare(_keys[a], _keys[b]);
      return cmp != 0 ? cmp : a.compareTo(b);
    });
    final outKeys = <K>[];
    final outValues = <V>[];
    for (final idx in order) {
      final k = _keys[idx];
      final v = _values[idx];
      if (outKeys.isNotEmpty && _compare(outKeys.last, k) == 0) {
        outValues[outValues.length - 1] = v;
      } else {
        outKeys.add(k);
        outValues.add(v);
      }
    }
    return SortedMapTable<K, V>(outKeys, outValues, _compare);
  }
}

class SortedSetTable<K> {
  final List<K> _keys;
  final SortedTableCompare<K> _compare;

  SortedSetTable(this._keys, this._compare);

  bool has(K key) => _locate(key) >= 0;

  bool contains(K key) => has(key);

  int size() => _keys.length;

  K at(int index) => _keys[index];

  List<K> toArray() => List<K>.from(_keys);

  bool contentEquals(SortedSetTable<K> other) {
    if (size() != other.size()) return false;
    for (var i = 0; i < _keys.length; i++) {
      if (_keys[i] != other._keys[i]) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is SortedSetTable<K> &&
        _sortedTableSeqEquals(_keys, other._keys);
  }

  @override
  int get hashCode => Object.hashAll(_keys);

  @override
  String toString() {
    final b = StringBuffer('[');
    for (var i = 0; i < _keys.length; i++) {
      if (i > 0) b.write(', ');
      b.write('${_keys[i]}');
    }
    b.write(']');
    return b.toString();
  }

  int _locate(K key) {
    final len = _keys.length;
    if (len == 0) return -1;
    if (identical(_compare, SortedTable.compareInts) && key is int) {
      if (len == 1) return (_keys[0] as int) == key ? 0 : -1;
      var lo = 0;
      var hi = len;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        final cur = _keys[mid] as int;
        if (cur == key) return mid;
        if (cur < key) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      return -1;
    }
    if (identical(_compare, SortedTable.compareStrings) && key is String) {
      if (len == 1) return (_keys[0] as String) == key ? 0 : -1;
      var lo = 0;
      var hi = len;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        final ord = (_keys[mid] as String).compareTo(key);
        if (ord == 0) return mid;
        if (ord < 0) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      return -1;
    }
    var lo = 0;
    var hi = len;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final ord = _compare(_keys[mid], key);
      if (ord == 0) return mid;
      if (ord < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return -1;
  }
}

class SortedSetTableBuilder<K> {
  final List<K> _keys;
  final SortedTableCompare<K> _compare;

  SortedSetTableBuilder(this._keys, this._compare);

  void add(K key) {
    _keys.add(key);
  }

  void put(K key) => add(key);

  int size() => _keys.length;

  SortedSetTable<K> build() {
    final len = _keys.length;
    if (len == 0) {
      return SortedSetTable<K>(const [], _compare);
    }
    if (len == 1) {
      return SortedSetTable<K>(<K>[_keys[0]], _compare);
    }
    var strictlySorted = true;
    for (var i = 1; i < len; i++) {
      if (_compare(_keys[i - 1], _keys[i]) >= 0) {
        strictlySorted = false;
        break;
      }
    }
    if (strictlySorted) {
      return SortedSetTable<K>(List<K>.of(_keys), _compare);
    }
    final order = List<int>.generate(len, (i) => i);
    order.sort((a, b) {
      final cmp = _compare(_keys[a], _keys[b]);
      return cmp != 0 ? cmp : a.compareTo(b);
    });
    final outKeys = <K>[];
    for (final idx in order) {
      final k = _keys[idx];
      if (outKeys.isEmpty || _compare(outKeys.last, k) != 0) {
        outKeys.add(k);
      }
    }
    return SortedSetTable<K>(outKeys, _compare);
  }
}

class Test {
  static void ok(bool condition, [String? message = '']) {
    if (!condition) {
      throw BoringException((message != null && message.isNotEmpty) ? message : 'assertion failed');
    }
  }

  static bool _deepEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (int i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key) || !_deepEquals(entry.value, b[entry.key])) return false;
      }
      return true;
    }
    if (a is Set && b is Set) {
      if (a.length != b.length) return false;
      for (final elem in a) {
        if (!b.contains(elem)) return false;
      }
      return true;
    }
    return a == b;
  }

  static void equals(Object? expected, Object? actual, [String? message = '']) {
    if (!_deepEquals(expected, actual)) {
      final prefix = (message != null && message.isNotEmpty) ? '$message: ' : '';
      throw BoringException('${prefix}expected $expected, got $actual');
    }
  }

  static void equalsFloat(double expected, double actual, [double tolerance = 1e-9, String? message = '']) {
    if (expected != actual) {
      final diff = (expected - actual).abs();
      if (diff.isNaN || diff > tolerance) {
        final prefix = (message != null && message.isNotEmpty) ? '$message: ' : '';
        throw BoringException('${prefix}expected $expected, got $actual');
      }
    }
  }

  static E expectErr<T, E>(BoringResult<T, E> result, [String? message = '']) {
    switch (result) {
      case BoringErr<T, E>(:final error):
        return error;
      case BoringOk<T, E>():
        throw BoringException((message != null && message.isNotEmpty) ? message : 'expected Err, got Ok');
    }
  }
}

abstract interface class BoringComparable {
  int boringCompareTo(Object? other);
  Object? boringGetField(String name);
}

int boringValueCompare(Object? a, Object? b) {
  if (identical(a, b)) return 0;
  if (a == null) return -1;
  if (b == null) return 1;
  if (a is bool && b is bool) {
    return a == b ? 0 : (a ? 1 : -1);
  }
  if (a is num && b is num) {
    return a.compareTo(b);
  }
  if (a is String && b is String) {
    return a.compareTo(b);
  }
  if (a is Enum && b is Enum && a.runtimeType == b.runtimeType) {
    return a.index.compareTo(b.index);
  }
  if (a is List && b is List) {
    final len = a.length < b.length ? a.length : b.length;
    for (var i = 0; i < len; i++) {
      final c = boringValueCompare(a[i], b[i]);
      if (c != 0) return c;
    }
    return a.length.compareTo(b.length);
  }
  if (a is BoringComparable && b is BoringComparable && a.runtimeType == b.runtimeType) {
    return a.boringCompareTo(b);
  }
  if (a is Comparable && b is Comparable && a.runtimeType == b.runtimeType) {
    return a.compareTo(b);
  }
  return a.toString().compareTo(b.toString());
}

int _compareSortedKeys<K>(K a, K b) {
  return boringValueCompare(a, b);
}

class SortedMap {
  static SortedMapTableBuilder<K, V> builder<K, V>([SortedTableCompare<K>? compare]) {
    final cmp = compare ?? _compareSortedKeys<K>;
    return SortedMapTableBuilder<K, V>(<K>[], <V>[], cmp);
  }
}

class SortedSet {
  static SortedSetTableBuilder<K> builder<K>([SortedTableCompare<K>? compare]) {
    final cmp = compare ?? _compareSortedKeys<K>;
    return SortedSetTableBuilder<K>(<K>[], cmp);
  }
}

class StringTools {
  static bool startsWith(String s, String start) => s.startsWith(start);
  static bool endsWith(String s, String end) => s.endsWith(end);
  static String trim(String s) => s.trim();
  static String ltrim(String s) => s.trimLeft();
  static String rtrim(String s) => s.trimRight();
  static String replace(String s, String sub, String by) => s.replaceAll(sub, by);
  static String lpad(String s, String c, int l) {
    if (c.isEmpty) return s;
    var out = s;
    while (out.length < l) {
      out = c + out;
    }
    return out;
  }
  static String hex(int n, [int? digits]) {
    final s = n.toUnsigned(32).toRadixString(16).toUpperCase();
    return digits != null ? s.padLeft(digits, '0') : s;
  }
  static bool isSpace(String s, int pos) {
    if (pos < 0 || pos >= s.length) return false;
    final c = s.codeUnitAt(pos);
    return c == 9 || c == 10 || c == 11 || c == 12 || c == 13 || c == 32;
  }
}

class BytesBuffer {
  final List<int> _bytes = <int>[];

  int get length => _bytes.length;

  void addByte(int byte) {
    _bytes.add(byte & 0xff);
  }

  void add(Uint8List src) {
    _bytes.addAll(src);
  }

  void addBytes(Uint8List src, int pos, int len) {
    _bytes.addAll(src.sublist(pos, pos + len));
  }

  static Uint8List concat(Uint8List left, Uint8List right) {
    final out = Uint8List(left.length + right.length);
    out.setRange(0, left.length, left);
    out.setRange(left.length, out.length, right);
    return out;
  }

  Uint8List getBytes() => Uint8List.fromList(_bytes);
}

class Sha256 {
  static Uint8List make(Uint8List data) => boringSha256(data);
}

class FPHelper {
  static int doubleToI64(double value) {
    final bytes = ByteData(8);
    bytes.setFloat64(0, value, Endian.little);
    return bytes.getInt64(0, Endian.little);
  }

  static double i64ToDouble(int low, int high) {
    final bytes = ByteData(8);
    bytes.setInt32(0, low, Endian.little);
    bytes.setInt32(4, high, Endian.little);
    return bytes.getFloat64(0, Endian.little);
  }

  static int floatToI32(double value) {
    final bytes = ByteData(4);
    bytes.setFloat32(0, value, Endian.little);
    return bytes.getInt32(0, Endian.little);
  }

  static double i32ToFloat(int bits) {
    final bytes = ByteData(4);
    bytes.setInt32(0, bits, Endian.little);
    return bytes.getFloat32(0, Endian.little);
  }
}

class Int64 {
  static int ofInt(int value) => value;
  static int add(int a, int b) => a + b;
  static int sub(int a, int b) => a - b;
  static int mul(int a, int b) => a * b;
  static int and(int a, int b) => a & b;
  static int or(int a, int b) => a | b;
  static int xor(int a, int b) => a ^ b;
  static int complement(int x) => ~x;
  static bool eq(int a, int b) => a == b;
  static bool lt(int a, int b) => a < b;
  static bool lte(int a, int b) => a <= b;
  static bool gt(int a, int b) => a > b;
  static bool gte(int a, int b) => a >= b;
  static int shl(int x, int n) => x << n;
  static int shr(int x, int n) => x >> n;
  static int ushr(int x, int n) => x >>> n;
  static int getLow(int x) => get_low(x);
  static int getHigh(int x) => get_high(x);

  static int get_low(int x) {
    final bytes = ByteData(8);
    bytes.setInt64(0, x, Endian.little);
    return bytes.getInt32(0, Endian.little);
  }

  static int get_high(int x) {
    final bytes = ByteData(8);
    bytes.setInt64(0, x, Endian.little);
    return bytes.getInt32(4, Endian.little);
  }

  static int make(int high, int low) {
    final bytes = ByteData(8);
    bytes.setInt32(0, low, Endian.little);
    bytes.setInt32(4, high, Endian.little);
    return bytes.getInt64(0, Endian.little);
  }
}

T? boringEnumByName<T extends Enum>(List<T> values, String name) {
  for (final v in values) {
    if (v.name == name) return v;
  }
  return null;
}

String boringEnumConstructor(Object? value) {
  if (value is Enum) return value.name;
  return value.runtimeType.toString();
}

List<T> boringSplice<T>(List<T> list, int pos, int len) {
  final start = pos < 0 ? (list.length + pos).clamp(0, list.length) : pos.clamp(0, list.length);
  final end = (start + (len < 0 ? 0 : len)).clamp(start, list.length);
  final removed = list.sublist(start, end);
  list.removeRange(start, end);
  return removed;
}

bool boringValueEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!boringValueEquals(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key) || !boringValueEquals(entry.value, b[entry.key])) return false;
    }
    return true;
  }
  if (a is Set && b is Set) {
    if (a.length != b.length) return false;
    for (final elem in a) {
      if (!b.contains(elem)) return false;
    }
    return true;
  }
  return a == b;
}

int boringValueHash(Object? v) {
  if (v == null) return 0;
  if (v is List) {
    return Object.hashAll(v.map(boringValueHash));
  }
  if (v is Map) {
    return Object.hashAllUnordered(v.entries.map((e) => Object.hash(boringValueHash(e.key), boringValueHash(e.value))));
  }
  if (v is Set) {
    return Object.hashAllUnordered(v.map(boringValueHash));
  }
  return v.hashCode;
}

class UString {
  static int count(String s) => uStringCount(s);
  static int? at(String s, int index) => uStringAt(s, index);
  static String slice(String s, int from, [int? to]) => uStringSlice(s, from, to);
  static List<int> toCodePoints(String s) => uStringToCodePoints(s);
  static String fromCodePoints(List<int> codes) => uStringFromCodePoints(codes);
  static BoringResult<String, BoringUStringFault> fromCodePoint(int code) => uStringFromCodePoint(code);
}



class ProcessEnv {
  final String name;
  final String value;
  const ProcessEnv({required this.name, required this.value});
}

class ProcessResult {
  final int code;
  final String stdout;
  final String stderr;
  const ProcessResult({required this.code, required this.stdout, required this.stderr});
}

Never _boringProcessExit(int code) => exit(code);

ProcessResult _boringProcessRun(String command, List<String> args, String cwd, List<ProcessEnv> env) {
  final envMap = <String, String>{};
  for (final entry in env) {
    envMap[entry.name] = entry.value;
  }
  final res = io.Process.runSync(
    command,
    args,
    workingDirectory: cwd.isEmpty ? null : cwd,
    environment: envMap.isEmpty ? null : envMap,
  );
  return ProcessResult(
    code: res.exitCode,
    stdout: res.stdout is String ? res.stdout as String : res.stdout.toString(),
    stderr: res.stderr is String ? res.stderr as String : res.stderr.toString(),
  );
}

class HostIo {
  static void error(String msg) => stderr.writeln(msg);
  static void print_(String msg) => stdout.writeln(msg);
}

class Process {
  static List<String> _args = <String>[];
  static void storeArgs(List<String> args) {
    _args = List<String>.from(args);
  }
  static List<String> args() => List<String>.from(_args);
  static Never exit(int code) => _boringProcessExit(code);
  static String cwd() => Directory.current.path;

  static String platform() {
    if (Platform.isMacOS) return 'darwin';
    if (Platform.isWindows) return 'windows';
    return 'linux';
  }

  static ProcessResult run(String command, List<String> args, String cwd, List<ProcessEnv> env) =>
      _boringProcessRun(command, args, cwd, env);
}

class Env {
  static final Map<String, String> _overrides = <String, String>{};
  static final Set<String> _removed = <String>{};

  static String? get(String key) {
    if (_removed.contains(key)) return null;
    final v = _overrides[key];
    if (v != null) return v;
    return Platform.environment[key];
  }

  static void set_(String key, String value) {
    _removed.remove(key);
    _overrides[key] = value;
  }

  static void remove(String key) {
    _overrides.remove(key);
    _removed.add(key);
  }
}

class Lambda {
  static bool has<T>(Iterable<T> it, T elt) {
    for (final item in it) {
      if (item == elt) return true;
    }
    return false;
  }

  static void iter<T>(Iterable<T> it, void Function(T) f) {
    for (final item in it) {
      f(item);
    }
  }
}

class Graphemes {
  static bool _isCombining(int cp) {
    return (cp >= 0x0300 && cp <= 0x036F) ||
        (cp >= 0x1AB0 && cp <= 0x1AFF) ||
        (cp >= 0x1DC0 && cp <= 0x1DFF) ||
        (cp >= 0x20D0 && cp <= 0x20FF) ||
        (cp >= 0xFE00 && cp <= 0xFE0F) ||
        (cp >= 0xFE20 && cp <= 0xFE2F) ||
        (cp >= 0xE0100 && cp <= 0xE01EF);
  }

  static bool _isRegionalIndicator(int cp) => cp >= 0x1F1E6 && cp <= 0x1F1FF;

  static bool _isPrepend(int cp) {
    return (cp >= 0x0600 && cp <= 0x0605) ||
        cp == 0x06DD ||
        cp == 0x070F ||
        cp == 0x0890 ||
        cp == 0x0891 ||
        cp == 0x08E2 ||
        cp == 0x0D4E ||
        cp == 0x110BD ||
        cp == 0x110CD ||
        cp == 0x111C2 ||
        cp == 0x111C3 ||
        cp == 0x1193F ||
        cp == 0x11941 ||
        cp == 0x11A3A ||
        (cp >= 0x11A84 && cp <= 0x11A89) ||
        cp == 0x11D46 ||
        cp == 0x11F02;
  }

  static bool _isHangulL(int cp) =>
      (cp >= 0x1100 && cp <= 0x115F) || (cp >= 0xA960 && cp <= 0xA97C);

  static bool _isHangulV(int cp) =>
      (cp >= 0x1160 && cp <= 0x11A7) || (cp >= 0xD7B0 && cp <= 0xD7C6);

  static bool _isHangulT(int cp) =>
      (cp >= 0x11A8 && cp <= 0x11FF) || (cp >= 0xD7CB && cp <= 0xD7FB);

  static bool _isHangulLV(int cp) =>
      cp >= 0xAC00 && cp <= 0xD7A3 && ((cp - 0xAC00) % 28 == 0);

  static bool _isHangulLVT(int cp) =>
      cp >= 0xAC00 && cp <= 0xD7A3 && ((cp - 0xAC00) % 28 != 0);

  static bool _isIndicConsonant(int cp) {
    return (cp >= 0x0915 && cp <= 0x0939) ||
        (cp >= 0x0958 && cp <= 0x095F) ||
        (cp >= 0x0995 && cp <= 0x09B9) ||
        (cp >= 0x09DC && cp <= 0x09DF) ||
        (cp >= 0x0A15 && cp <= 0x0A39) ||
        (cp >= 0x0A95 && cp <= 0x0AB9) ||
        (cp >= 0x0B15 && cp <= 0x0B39) ||
        (cp >= 0x0B95 && cp <= 0x0BB9) ||
        (cp >= 0x0C15 && cp <= 0x0C39) ||
        (cp >= 0x0C95 && cp <= 0x0CB9) ||
        (cp >= 0x0D15 && cp <= 0x0D39);
  }

  static bool _isIndicLinker(int cp) {
    return cp == 0x094D ||
        cp == 0x09CD ||
        cp == 0x0A4D ||
        cp == 0x0ACD ||
        cp == 0x0B4D ||
        cp == 0x0BCD ||
        cp == 0x0C4D ||
        cp == 0x0CCD ||
        cp == 0x0D4D;
  }

  static bool _isExtend(int cp) =>
      _isCombining(cp) ||
      _isIndicLinker(cp) ||
      cp == 0x20E3 ||
      (cp >= 0x1F3FB && cp <= 0x1F3FF);

  static bool _isExtendedPictographic(int cp) {
    return (cp >= 0x1F000 && cp <= 0x1FAFF) ||
        (cp >= 0x2600 && cp <= 0x27BF) ||
        (cp >= 0x2300 && cp <= 0x23FF) ||
        (cp >= 0x2B00 && cp <= 0x2BFF) ||
        (cp >= 0x2194 && cp <= 0x21AA) ||
        (cp >= 0x25AA && cp <= 0x25FE) ||
        cp == 0x00A9 ||
        cp == 0x00AE ||
        cp == 0x203C ||
        cp == 0x2049 ||
        cp == 0x2122 ||
        cp == 0x2139 ||
        cp == 0x24C2 ||
        cp == 0x2934 ||
        cp == 0x2935 ||
        cp == 0x3030 ||
        cp == 0x303D ||
        cp == 0x3297 ||
        cp == 0x3299;
  }

  static List<int> boundaries(String s) {
    final out = <int>[0];
    if (s.isEmpty) return out;
    final len = s.length;
    var i = 0;
    var prev = -1;
    var riCount = 0;
    // 0 = none, 1 = consonant (+ extend*), 2 = consonant + linker (+ extend*)
    var indicState = 0;
    // 0 = none, 1 = Extended_Pictographic (+ extend*), 2 = Extended_Pictographic (+ extend*) + ZWJ
    var epState = 0;
    while (i < len) {
      var cp = s.codeUnitAt(i);
      var width = 1;
      if ((cp & 0xFC00) == 0xD800 && i + 1 < len) {
        final low = s.codeUnitAt(i + 1);
        if ((low & 0xFC00) == 0xDC00) {
          cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
          width = 2;
        }
      }
      final isExt = _isExtend(cp);
      if (prev >= 0) {
        final crlf = prev == 0x0D && cp == 0x0A;
        final zwj = cp == 0x200D;
        final emojiZwj = epState == 2 && _isExtendedPictographic(cp);
        final comb = isExt;
        final prepend = _isPrepend(prev) && cp != 0x0D && cp != 0x0A;
        final hangul = (_isHangulL(prev) &&
                (_isHangulL(cp) ||
                    _isHangulV(cp) ||
                    _isHangulLV(cp) ||
                    _isHangulLVT(cp))) ||
            ((_isHangulLV(prev) || _isHangulV(prev)) &&
                (_isHangulV(cp) || _isHangulT(cp))) ||
            ((_isHangulLVT(prev) || _isHangulT(prev)) && _isHangulT(cp));
        final indicConjunct = indicState == 2 && _isIndicConsonant(cp);
        final riPair = _isRegionalIndicator(prev) &&
            _isRegionalIndicator(cp) &&
            (riCount % 2 == 1);
        if (!(crlf || zwj || emojiZwj || comb || prepend || hangul || indicConjunct || riPair)) {
          out.add(i);
        }
      }
      if (_isExtendedPictographic(cp)) {
        epState = 1;
      } else if (isExt) {
        if (epState != 1) epState = 0;
      } else if (cp == 0x200D) {
        epState = epState == 1 ? 2 : 0;
      } else {
        epState = 0;
      }
      if (_isIndicLinker(cp)) {
        indicState = (indicState == 1 || indicState == 2) ? 2 : 0;
      } else if (_isIndicConsonant(cp)) {
        indicState = 1;
      } else if (isExt || cp == 0x200D) {
        // Keep indicState unchanged across Extend/ZWJ
      } else {
        indicState = 0;
      }
      if (_isRegionalIndicator(cp)) {
        riCount += 1;
      } else {
        riCount = 0;
      }
      prev = cp;
      i += width;
    }
    out.add(len);
    return out;
  }

  static int count(String s) {
    if (s.isEmpty) return 0;
    return boundaries(s).length - 1;
  }

  static List<String> parts(String s) {
    if (s.isEmpty) return <String>[];
    final b = boundaries(s);
    final out = <String>[];
    for (var i = 0; i < b.length - 1; i++) {
      out.add(s.substring(b[i], b[i + 1]));
    }
    return out;
  }

  static String? at(String s, int index) {
    if (index < 0 || s.isEmpty) return null;
    final b = boundaries(s);
    if (index >= b.length - 1) return null;
    return s.substring(b[index], b[index + 1]);
  }

  static String slice(String s, int from, int to) {
    if (s.isEmpty) return '';
    final b = boundaries(s);
    final total = b.length - 1;
    final start = from < 0 ? 0 : (from > total ? total : from);
    final end = to < 0 ? 0 : (to > total ? total : to);
    if (end <= start) return '';
    return s.substring(b[start], b[end]);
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
import 'runtime.dart' as runtime;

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

bool fsIsDirectory(String path) {
  return FileSystemEntity.typeSync(path) == FileSystemEntityType.directory;
}

runtime.BoringResult<List<String>, String> fsReadDir(String path) {
  try {
    final names = Directory(path)
        .listSync()
        .map((e) => e.uri.pathSegments.lastWhere((s) => s.isNotEmpty, orElse: () => ''))
        .where((s) => s.isNotEmpty)
        .toList();
    names.sort();
    return runtime.BoringOk<List<String>, String>(names);
  } catch (e) {
    return runtime.BoringErr<List<String>, String>(e.toString());
  }
}

runtime.BoringResult<String, String> fsReadText(String path) {
  try {
    return runtime.BoringOk<String, String>(File(path).readAsStringSync());
  } catch (e) {
    return runtime.BoringErr<String, String>(e.toString());
  }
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

E? expectErr<T, E>(runtime.BoringResult<T, E> res, String message) {
  switch (res) {
    case runtime.BoringErr<T, E>(:final error):
      return error;
    case runtime.BoringOk<T, E>():
      TestCore.fail(message.isNotEmpty ? message : 'expected Err, got Ok');
  }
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
    stderr.writeln('FAIL $id: ${e.message}');
    _writeResultLine(TestCore.resultLine(id, name, true, e.message));
  } on runtime.BoringException catch (e) {
    failed = true;
    stderr.writeln('FAIL $id: ${e.message}');
    _writeResultLine(TestCore.resultLine(id, name, true, e.message));
  } catch (e) {
    failed = true;
    stderr.writeln('FAIL $id: $e');
    _writeResultLine(TestCore.resultLine(id, name, true, e.toString()));
  }
  _currentTestId = '';
  return failed;
}
";

	/**
	 * Fallback TestCore implementation emitted into test_host.dart when
	 * runtime.TestCore is not present in BIR (e.g. standalone packages).
	 * Matches the canonical signatures used by test_host.dart and generated
	 * Test.equalsFloat calls without colliding when runtime.TestCore IS present.
	 */
	public static final DEFAULT_TEST_CORE_SOURCE = "
class TestCore {
  static Never fail(String message) {
    throw TestFailure(message);
  }

  static void equalsFloatTolerance(double expected, double actual, double tolerance, String message) {
    if (expected != actual) {
      final diff = (expected - actual).abs();
      if (diff.isNaN || diff > tolerance) {
        throw TestFailure(
          _formatCanonicalMessage(
            _currentTestId,
            message,
            runtime.formatFloat(expected),
            runtime.formatFloat(actual),
            true,
          ),
        );
      }
    }
  }

  static String _hexDigit(int nibble) {
    return String.fromCharCode(nibble < 10 ? 48 + nibble : 87 + nibble);
  }

  static String _escapeJson(String s) {
    final out = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      final code = s.codeUnitAt(i);
      if (code == 34) {
        out.write('\\\\\"');
      } else if (code == 92) {
        out.write('\\\\\\\\');
      } else if (code == 10) {
        out.write('\\\\n');
      } else if (code == 13) {
        out.write('\\\\r');
      } else if (code == 9) {
        out.write('\\\\t');
      } else if (code < 32) {
        out.write('\\\\u');
        out.write(_hexDigit((code >> 12) & 15));
        out.write(_hexDigit((code >> 8) & 15));
        out.write(_hexDigit((code >> 4) & 15));
        out.write(_hexDigit(code & 15));
      } else {
        out.writeCharCode(code);
      }
    }
    return out.toString();
  }

  static String _formatCanonicalMessage(
    String id,
    String message,
    String expectedStr,
    String actualStr,
    bool isEquals,
  ) {
    final out = StringBuffer('test failed: ')..write(id);
    if (message.isNotEmpty) {
      out.write('\\n  message: ');
      out.write(message);
    }
    if (isEquals) {
      out.write('\\n  expected: ');
      out.write(expectedStr);
      out.write('\\n  actual:   ');
      out.write(actualStr);
    }
    return out.toString();
  }

  static String resultLine(String id, String name, bool failed, String message) {
    if (failed) {
      return '{\"id\":\"' + _escapeJson(id) + '\",\"name\":\"' + _escapeJson(name) + '\",\"verdict\":\"fail\",\"message\":\"' + _escapeJson(message) + '\"}\\n';
    }
    return '{\"id\":\"' + _escapeJson(id) + '\",\"name\":\"' + _escapeJson(name) + '\",\"verdict\":\"pass\"}\\n';
  }

  static String notApplicableLine(String id, String name) {
    return '{\"id\":\"' + _escapeJson(id) + '\",\"name\":\"' + _escapeJson(name) + '\",\"verdict\":\"not_applicable\"}\\n';
  }
}
";

	public static final FS_SOURCE = "
class Fs {
  static BoringResult<List<int>, String> read(Object? path) {
    final p = path?.toString() ?? '';
    try {
      return BoringOk<List<int>, String>(File(p).readAsBytesSync());
    } catch (e) {
      return BoringErr<List<int>, String>(e.toString());
    }
  }

  static BoringResult<bool, String> makeDirs(String path) {
    try {
      Directory(path).createSync(recursive: true);
      return const BoringOk<bool, String>(true);
    } catch (e) {
      return BoringErr<bool, String>(e.toString());
    }
  }

  static BoringResult<bool, String> writeText(String path, String text) {
    try {
      final f = File(path);
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(text);
      return const BoringOk<bool, String>(true);
    } catch (e) {
      return BoringErr<bool, String>(e.toString());
    }
  }

  static BoringResult<String, String> readText(String path) {
    try {
      return BoringOk<String, String>(File(path).readAsStringSync());
    } catch (e) {
      return BoringErr<String, String>(e.toString());
    }
  }

  static bool exists(String path) {
    return FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;
  }

  static bool isDirectory(String path) {
    return FileSystemEntity.isDirectorySync(path);
  }

  static BoringResult<List<String>, String> readDir(String path) {
    try {
      final entries = Directory(path)
          .listSync()
          .map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last)
          .toList()
        ..sort();
      return BoringOk<List<String>, String>(entries);
    } catch (e) {
      return BoringErr<List<String>, String>(e.toString());
    }
  }

  static BoringResult<bool, String> appendText(String path, String text) {
    try {
      final f = File(path);
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(text, mode: FileMode.append);
      return const BoringOk<bool, String>(true);
    } catch (e) {
      return BoringErr<bool, String>(e.toString());
    }
  }

  static BoringResult<bool, String> deleteFile(String path) {
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.link) {
        Link(path).deleteSync();
      } else {
        File(path).deleteSync();
      }
      return const BoringOk<bool, String>(true);
    } catch (e) {
      return BoringErr<bool, String>(e.toString());
    }
  }

  static BoringResult<bool, String> deleteTree(String path) {
    try {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return const BoringErr<bool, String>('NotFound');
      }
      if (type != FileSystemEntityType.directory) {
        return const BoringErr<bool, String>('NotDirectory');
      }
      Directory(path).deleteSync(recursive: true);
      return const BoringOk<bool, String>(true);
    } catch (e) {
      return BoringErr<bool, String>(e.toString());
    }
  }

  static BoringResult<bool, String> rename(String fromPath, String toPath) {
    try {
      final type = FileSystemEntity.typeSync(fromPath, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        Directory(fromPath).renameSync(toPath);
      } else {
        File(fromPath).renameSync(toPath);
      }
      return const BoringOk<bool, String>(true);
    } catch (e) {
      return BoringErr<bool, String>(e.toString());
    }
  }
}
";

	public static final FS_TYPED_SOURCE = "
FsError _boringMapFsError(String op, String path, Object e) {
  final detail = e.toString();
  if (e is FileSystemException) {
    final code = e.osError?.errorCode ?? -1;
    if (code == 2) return NotFound(op, path, detail);
    if (code == 13 || code == 1) return PermissionDenied(op, path, detail);
    if (code == 20) return NotDirectory(op, path, detail);
    if (code == 17) return AlreadyExists(op, path, detail);
    if (code == 22 || code == 36) return InvalidInput(op, path, detail);
    if (code == 21) return IsDirectory(op, path, detail);
  }
  return Other(op, path, detail);
}

class Fs {
  static BoringResult<List<int>, FsError> read(Object? path) {
    final p = path?.toString() ?? '';
    try {
      return BoringOk<List<int>, FsError>(File(p).readAsBytesSync());
    } catch (e) {
      return BoringErr<List<int>, FsError>(_boringMapFsError('read', p, e));
    }
  }

  static BoringResult<bool, FsError> makeDirs(String path) {
    try {
      Directory(path).createSync(recursive: true);
      return const BoringOk<bool, FsError>(true);
    } catch (e) {
      return BoringErr<bool, FsError>(_boringMapFsError('makeDirs', path, e));
    }
  }

  static BoringResult<bool, FsError> writeText(String path, String text) {
    try {
      final f = File(path);
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(text);
      return const BoringOk<bool, FsError>(true);
    } catch (e) {
      return BoringErr<bool, FsError>(_boringMapFsError('writeText', path, e));
    }
  }

  static BoringResult<String, FsError> readText(String path) {
    try {
      return BoringOk<String, FsError>(File(path).readAsStringSync());
    } catch (e) {
      return BoringErr<String, FsError>(_boringMapFsError('readText', path, e));
    }
  }

  static bool exists(String path) {
    return FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;
  }

  static bool isDirectory(String path) {
    return FileSystemEntity.isDirectorySync(path);
  }

  static BoringResult<List<String>, FsError> readDir(String path) {
    try {
      final entries = Directory(path)
          .listSync()
          .map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last)
          .toList()
        ..sort();
      return BoringOk<List<String>, FsError>(entries);
    } catch (e) {
      return BoringErr<List<String>, FsError>(_boringMapFsError('readDir', path, e));
    }
  }

  static BoringResult<bool, FsError> appendText(String path, String text) {
    try {
      final f = File(path);
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(text, mode: FileMode.append);
      return const BoringOk<bool, FsError>(true);
    } catch (e) {
      return BoringErr<bool, FsError>(_boringMapFsError('appendText', path, e));
    }
  }

  static BoringResult<bool, FsError> deleteFile(String path) {
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.link) {
        Link(path).deleteSync();
      } else {
        File(path).deleteSync();
      }
      return const BoringOk<bool, FsError>(true);
    } catch (e) {
      return BoringErr<bool, FsError>(_boringMapFsError('deleteFile', path, e));
    }
  }

  static BoringResult<bool, FsError> deleteTree(String path) {
    try {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        return BoringErr<bool, FsError>(NotFound('deleteTree', path, 'not found'));
      }
      if (type != FileSystemEntityType.directory) {
        return BoringErr<bool, FsError>(NotDirectory('deleteTree', path, 'not a directory'));
      }
      Directory(path).deleteSync(recursive: true);
      return const BoringOk<bool, FsError>(true);
    } catch (e) {
      return BoringErr<bool, FsError>(_boringMapFsError('deleteTree', path, e));
    }
  }

  static BoringResult<bool, FsError> rename(String fromPath, String toPath) {
    try {
      final type = FileSystemEntity.typeSync(fromPath, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        Directory(fromPath).renameSync(toPath);
      } else {
        File(fromPath).renameSync(toPath);
      }
      return const BoringOk<bool, FsError>(true);
    } catch (e) {
      return BoringErr<bool, FsError>(_boringMapFsError('rename', fromPath, e));
    }
  }
}
";

}

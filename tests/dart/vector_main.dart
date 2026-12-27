// Cross-language vector verification for the generated Dart tree: the
// committed roundtrip binaries must decode to the same records the other
// targets verify, and re-encoding must reproduce the committed bytes
// exactly (binary spec 05).

import 'dart:io';
import 'dart:typed_data';

import '../../reference/dart/gen/lib/boring/float_width.dart' as float_width;
import '../../reference/dart/gen/lib/boring/glyph_metrics.dart' as glyph_metrics;
import '../../reference/dart/gen/lib/boring/vector_codec.dart' as vector_codec;
import '../../reference/dart/gen/lib/boring/vector_error.dart' as vector_error;
import '../../reference/dart/gen/lib/runtime.dart' as runtime;

var failures = 0;

void check(bool condition, String name) {
  if (condition) {
    print('pass: $name');
  } else {
    print('FAIL: $name');
    failures++;
  }
}

Uint8List readBytes(String path) {
  return File(path).readAsBytesSync();
}

bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

bool recordsEqual(List<glyph_metrics.GlyphMetrics> a, List<glyph_metrics.GlyphMetrics> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

List<glyph_metrics.GlyphMetrics> expectedRecords() {
  return [
    glyph_metrics.GlyphMetrics(codePoint: 65, advanceEm: 0.5, bounds: glyph_metrics.BoundsEm(xMin: 0.03125, yMin: -0.21875, xMax: 0.46875, yMax: 0.03125)),
    glyph_metrics.GlyphMetrics(codePoint: 19969, advanceEm: 1.0, bounds: glyph_metrics.BoundsEm(xMin: 0.03125, yMin: -0.875, xMax: 0.96875, yMax: 0.03125)),
    glyph_metrics.GlyphMetrics(codePoint: 65292, advanceEm: 0.5, bounds: glyph_metrics.BoundsEm(xMin: 0.03125, yMin: -0.21875, xMax: 0.46875, yMax: 0.03125)),
    glyph_metrics.GlyphMetrics(codePoint: 65311, advanceEm: 0.75, bounds: glyph_metrics.BoundsEm(xMin: 0.0625, yMin: -0.15625, xMax: 0.6875, yMax: 0.0625)),
  ];
}

void main() {
  final records = expectedRecords();
  final widths = <float_width.FloatWidth>[
    float_width.FloatWidth.F64,
    float_width.FloatWidth.F32,
    float_width.FloatWidth.F16,
  ];
  final paths = <String>[
    'tests/vectors/roundtrip.bin',
    'tests/vectors/roundtrip-f32.bin',
    'tests/vectors/roundtrip-f16.bin',
  ];
  for (var i = 0; i < widths.length; i++) {
    final committed = readBytes(paths[i]);
    check(committed.length > 0, '${paths[i]} loads');

    final res = vector_codec.VectorCodec.decode(committed);
    final decoded = switch (res) {
      runtime.BoringOk(value: final v) => v,
      runtime.BoringErr<List<glyph_metrics.GlyphMetrics>, vector_error.VectorError>() => null,
    };
    check(decoded != null && recordsEqual(decoded, records), '${paths[i]} decodes to the shared records');

    if (decoded != null) {
      final reencoded = vector_codec.VectorCodec.encode(records, widths[i]);
      check(bytesEqual(reencoded, committed), 're-encoding ${paths[i]} reproduces the committed bytes');
    }
  }

  // A magic outside the table refuses the block; the reader never guesses
  // a layout (binary spec 05).
  final badMagic = readBytes('tests/vectors/roundtrip.bin');
  badMagic[3] = 0x34;
  final badMagicRes = vector_codec.VectorCodec.decode(badMagic);
  check(badMagicRes is runtime.BoringErr, 'an unknown magic rejects the block');

  if (failures > 0) {
    print('$failures check(s) failed');
    exitCode = 1;
    return;
  }
  print('all vector checks passed');
}

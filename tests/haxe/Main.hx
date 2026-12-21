package;

import boring.BinaryReader;
import boring.BinaryWriter;
import std.Console;
import boring.GlyphMetrics;
import std.Process;
import std.ReadOnlyArray;
import std.Result;
import std.UString;
import std.UStringFault;
import boring.VectorCodec;
import boring.VectorError;
import boring.FloatWidth;
import boring.ResultBasics;
import boring.VectorSort;
import runtime.Graphemes;
import runtime.UString as RuntimeUString;
import UStringPlatform;
import haxe.io.Bytes;

/**
 * Typed test entry for the Haxe side. compile.hxml builds this file to
 * JavaScript and the test script executes it with bun. The runner uses no
 * Dynamic and no reflection: record equality is field-wise, byte agreement is
 * compared against the committed vector hex, and failures set a nonzero exit
 * code.
 */
class Main {
    static var failures:Int = 0;
    static var passes:Int = 0;

    static final VECTOR_RECORDS:Array<GlyphMetrics> = [
        {
            codePoint: 65,
            advanceEm: 0.5,
            bounds: {
                xMin: 0.03125,
                yMin: -0.21875,
                xMax: 0.46875,
                yMax: 0.03125
            }
        },
        {
            codePoint: 19969,
            advanceEm: 1.0,
            bounds: {
                xMin: 0.03125,
                yMin: -0.875,
                xMax: 0.96875,
                yMax: 0.03125
            }
        },
        {
            codePoint: 65292,
            advanceEm: 0.5,
            bounds: {
                xMin: 0.03125,
                yMin: -0.21875,
                xMax: 0.46875,
                yMax: 0.03125
            }
        },
        {
            codePoint: 65311,
            advanceEm: 0.75,
            bounds: {
                xMin: 0.0625,
                yMin: -0.15625,
                xMax: 0.6875,
                yMax: 0.0625
            }
        }
    ];

    static final EXPECTED_HEX:String = "4252473100000004"
        + "000000413fe00000000000003fa0000000000000bfcc0000000000003fde0000000000003fa0000000000000"
        + "00004e013ff00000000000003fa0000000000000bfec0000000000003fef0000000000003fa0000000000000"
        + "0000ff0c3fe00000000000003fa0000000000000bfcc0000000000003fde0000000000003fa0000000000000"
        + "0000ff1f3fe80000000000003fb0000000000000bfc40000000000003fe60000000000003fb0000000000000";

    // The same records at the f32 and f16 block float widths of binary
    // spec 05; every record value is exact at binary16 precision, so the
    // three widths carry equal values.
    static final EXPECTED_HEX_F32:String = "4252473200000004" + "000000413f0000003d000000be6000003ef000003d000000"
        + "00004e013f8000003d000000bf6000003f7800003d000000" + "0000ff0c3f0000003d000000be6000003ef000003d000000"
        + "0000ff1f3f4000003d800000be2000003f3000003d800000";

    static final EXPECTED_HEX_F16:String = "4252473300000004" + "0000004138002800b30037802800" + "00004e013c002800bb003bc02800"
        + "0000ff0c38002800b30037802800" + "0000ff1f3a002c00b10039802c00";

    static function recordEquals(left:GlyphMetrics, right:GlyphMetrics):Bool {
        return left.codePoint == right.codePoint
            && left.advanceEm == right.advanceEm
            && left.bounds.xMin == right.bounds.xMin
            && left.bounds.yMin == right.bounds.yMin
            && left.bounds.xMax == right.bounds.xMax
            && left.bounds.yMax == right.bounds.yMax;
    }

    static function recordsEqual(left:ReadOnlyArray<GlyphMetrics>, right:ReadOnlyArray<GlyphMetrics>):Bool {
        if (left.length != right.length)
            return false;
        for (index in 0...left.length) {
            if (!recordEquals(left[index], right[index]))
                return false;
        }
        return true;
    }

    static function expectTrue(label:String, condition:Bool):Void {
        if (condition) {
            passes++;
            Console.log('pass $label');
        } else {
            failures++;
            Console.log('FAIL $label');
        }
    }

    static function main():Void {
        // The externs of std.UStringRT and std.Graphemes resolve to the
        // compiled resident modules runtime.UString and runtime.Graphemes,
        // the same classes stage one binds for TestMain. runtime.UString
        // walks strings through std.UStringPlatform, bound to the UTF-16
        // cursor implementation beside this harness.
        js.Syntax.code("globalThis.std = globalThis.std || {}; globalThis.std.UStringRT = {0};", RuntimeUString);
        js.Syntax.code("globalThis.std.UStringPlatform = {0};", UStringPlatform);
        js.Syntax.code("globalThis.std.Graphemes = {0};", Graphemes);

        final encoded = VectorCodec.encode(VECTOR_RECORDS);
        expectTrue("encoded length matches the committed vector", encoded.length == 184);
        expectTrue("encoded hex matches the committed vector", encoded.toHex() == EXPECTED_HEX);

        final decoded = switch (VectorCodec.decode(Bytes.ofHex(EXPECTED_HEX))) {
            case Ok(records): records;
            case Err(_): [];
        };
        expectTrue("decoded records match the source records", recordsEqual(decoded, VECTOR_RECORDS));

        final roundTripped = switch (VectorCodec.decode(VectorCodec.encode(VECTOR_RECORDS))) {
            case Ok(records): records;
            case Err(_): [];
        };
        expectTrue("round trip preserves every record", recordsEqual(roundTripped, VECTOR_RECORDS));

        // Block float widths per binary spec 05: the committed f32 and f16
        // vectors carry the same records, and re-encoding the source records
        // reproduces their bytes.
        final encodedF32 = VectorCodec.encode(VECTOR_RECORDS, F32);
        expectTrue("f32 encoded length matches the committed vector", encodedF32.length == 104);
        expectTrue("f32 encoded hex matches the committed vector", encodedF32.toHex() == EXPECTED_HEX_F32);
        final decodedF32 = switch (VectorCodec.decode(Bytes.ofHex(EXPECTED_HEX_F32))) {
            case Ok(records): records;
            case Err(_): [];
        };
        expectTrue("f32 decoded records match the source records", recordsEqual(decodedF32, VECTOR_RECORDS));

        final encodedF16 = VectorCodec.encode(VECTOR_RECORDS, F16);
        expectTrue("f16 encoded length matches the committed vector", encodedF16.length == 64);
        expectTrue("f16 encoded hex matches the committed vector", encodedF16.toHex() == EXPECTED_HEX_F16);
        final decodedF16 = switch (VectorCodec.decode(Bytes.ofHex(EXPECTED_HEX_F16))) {
            case Ok(records): records;
            case Err(_): [];
        };
        expectTrue("f16 decoded records match the source records", recordsEqual(decodedF16, VECTOR_RECORDS));

        final mixedWidthReader = new BinaryReader(Bytes.ofHex(EXPECTED_HEX_F16));
        final magic = switch (mixedWidthReader.readAscii(4)) {
            case Ok(s): s;
            case Err(_): "";
        };
        expectTrue("f16 magic reads back", magic == "BRG3");
        expectTrue("BRG1 declares f64 blocks", VectorCodec.widthOfMagic("BRG1") == F64);
        expectTrue("BRG2 declares f32 blocks", VectorCodec.widthOfMagic("BRG2") == F32);
        expectTrue("BRG3 declares f16 blocks", VectorCodec.widthOfMagic("BRG3") == F16);
        expectTrue("unknown magics answer null", VectorCodec.widthOfMagic("BRG4") == null);

        final writer = new BinaryWriter();
        writer.writeU16(0x1234);
        writer.writeU32(0x56789abc);
        writer.writeF32(0.25);
        writer.writeF16(-0.75);
        final reader = new BinaryReader(writer.finish());
        final u16Val = switch (reader.readU16()) { case Ok(v): v; case Err(_): -1; };
        final u32Val = switch (reader.readU32()) { case Ok(v): v; case Err(_): -1; };
        final f32Val = switch (reader.readF32()) { case Ok(v): v; case Err(_): 0.0; };
        final f16Val = switch (reader.readF16()) { case Ok(v): v; case Err(_): 0.0; };
        expectTrue("u16 round trip", u16Val == 0x1234);
        expectTrue("u32 round trip", u32Val == 0x56789abc);
        expectTrue("f32 round trip", f32Val == 0.25);
        expectTrue("f16 round trip", f16Val == -0.75);
        expectTrue("reader fully consumed", reader.remaining() == 0);

        final badMagicVariant:Null<VectorError> = switch (VectorCodec.decode(Bytes.ofHex("5858585800000000"))) {
            case Ok(_): null;
            case Err(e): e;
        };
        expectTrue("bad magic returns the BadMagic variant", badMagicVariant == BadMagic);

        // A future width magic must be rejected explicitly, never misread.
        final unknownWidthVariant:Null<VectorError> = switch (VectorCodec.decode(Bytes.ofHex("4252473400000000"))) {
            case Ok(_): null;
            case Err(e): e;
        };
        expectTrue("unknown width magic returns the BadMagic variant", unknownWidthVariant == BadMagic);

        final truncatedVariant:Null<VectorError> = switch (VectorCodec.decode(Bytes.ofHex("4252473100000001"))) {
            case Ok(_): null;
            case Err(e): e;
        };
        expectTrue("truncated vector returns the UnexpectedEof variant", truncatedVariant == UnexpectedEof);

        // The decodable count domain is [0, 2^31) per docs/specs/binary/01-binary-record-layout.md.
        final hugeCountVariant:Null<VectorError> = switch (VectorCodec.decode(Bytes.ofHex("42524731ffffffff"))) {
            case Ok(_): null;
            case Err(e): e;
        };
        expectTrue("huge count returns the CountOverflow variant", hugeCountVariant == CountOverflow);

        final boundaryCountVariant:Null<VectorError> = switch (VectorCodec.decode(Bytes.ofHex("4252473180000000"))) {
            case Ok(_): null;
            case Err(e): e;
        };
        expectTrue("boundary count returns the CountOverflow variant", boundaryCountVariant == CountOverflow);

        // std.UString construction domain and stage-one value answers per
        // docs/specs/stdlib/10-unicode-string-access.md.
        expectTrue("bmp cjk counts by code point", UString.count("提椠排版") == 4);
        expectTrue("supplementary cjk reads whole", UString.at("𠀀一𠀁", 2) == 0x20001);

        final surrogateFault:Null<UStringFault> = switch (UString.fromCodePoint(0xD800)) {
            case Ok(_): null;
            case Err(e): e;
        };
        expectTrue("surrogate code point returns the InvalidCodePoint variant", faultEquals(surrogateFault, InvalidCodePoint(0xD800)));

        final negativeFault:Null<UStringFault> = switch (UString.fromCodePoints([0x4E2D, -1])) {
            case Ok(_): null;
            case Err(e): e;
        };
        expectTrue("negative code point returns the InvalidCodePoint variant", faultEquals(negativeFault, InvalidCodePoint(-1)));

        runSortChecks();
        runResultChecks();

        if (failures > 0) {
            Console.log('$failures failure(s)');
            Process.exit(1);
        }
        Console.log('all ${passes} haxe checks passed');
    }

    // Sort fixture and oracle shared verbatim with tests/ts/vector-sort.test.ts
    // and tests/rust/vector.rs; the trees must produce identical outputs.
    static final SORT_SHUFFLED_KEYS:Array<Int> = [
        0x82A1, 0x78E2, 0x76EF, 0x6371, 0x4E00, 0x0020, 0x7AD5, 0x74FC, 0x694A, 0x6F23,
        0x6D30, 0x8A6D, 0x617E, 0x7EBB, 0x3105, 0x5BA5, 0x6B3D, 0x8687, 0x7116, 0x7CC8,
        0xFF01, 0x8494, 0x80AE, 0x59B2, 0x4FF3, 0x4E00, 0x9FFF, 0x57BF, 0xFF01, 0x6564,
        0x53D9, 0x5D98, 0x6757, 0x3105, 0x5F8B, 0x7309, 0x55CC, 0x51E6, 0x4E00, 0x887A
    ];

    static final SORT_SORTED_KEYS:Array<Int> = [
          0x20, 0x3105, 0x3105, 0x4E00, 0x4E00, 0x4E00, 0x4FF3, 0x51E6, 0x53D9, 0x55CC,
        0x57BF, 0x59B2, 0x5BA5, 0x5D98, 0x5F8B, 0x617E, 0x6371, 0x6564, 0x6757, 0x694A,
        0x6B3D, 0x6D30, 0x6F23, 0x7116, 0x7309, 0x74FC, 0x76EF, 0x78E2, 0x7AD5, 0x7CC8,
        0x7EBB, 0x80AE, 0x82A1, 0x8494, 0x8687, 0x887A, 0x8A6D, 0x9FFF, 0xFF01, 0xFF01
    ];

    static function sortRecordsFromKeys(keys:Array<Int>):Array<GlyphMetrics> {
        final records = new Array<GlyphMetrics>();
        for (index in 0...keys.length) {
            // advanceEm marks the input position for the stability assertion.
            records.push({
                codePoint: keys[index],
                advanceEm: index,
                bounds: {
                    xMin: 0,
                    yMin: 0,
                    xMax: 0,
                    yMax: 0
                }
            });
        }
        return records;
    }

    // Enums with arguments need structural comparison; this keeps the
    // fault checks free of reflection.
    static function faultEquals(left:Null<UStringFault>, right:UStringFault):Bool {
        if (left == null)
            return false;
        return switch [left, right] {
            case [InvalidCodePoint(a), InvalidCodePoint(b)]: a == b;
            case _: false;
        }
    }

    static function runSortChecks():Void {
        final records = sortRecordsFromKeys(SORT_SHUFFLED_KEYS);
        final result = VectorSort.byCodePoint(records);
        expectTrue("sort returns the same array", result == records);
        var keysMatch = true;
        for (index in 0...SORT_SORTED_KEYS.length) {
            if (result[index].codePoint != SORT_SORTED_KEYS[index]) {
                keysMatch = false;
            }
        }
        expectTrue("sort matches the shared oracle", keysMatch);
        var stable = true;
        for (index in 1...result.length) {
            if (result[index].codePoint == result[index - 1].codePoint && result[index].advanceEm < result[index - 1].advanceEm) {
                stable = false;
            }
        }
        expectTrue("equal keys keep input order", stable);
    }

    static function runResultChecks():Void {
        // Ok / Err construction and local exhaustive switch handling.
        expectTrue("result ok switch", ResultBasics.describeLeafResult(ResultBasics.validatePositive(7)) == "ok:7");
        expectTrue("result err negative switch", ResultBasics.describeLeafResult(ResultBasics.validatePositive(-3)) == "neg:-3");
        expectTrue("result err too large switch", ResultBasics.describeLeafResult(ResultBasics.validatePositive(101)) == "big:101");

        // Same-domain propagation via ResultTools.propagate (chained calls).
        expectTrue("result propagate happy chain", ResultBasics.describeLeafResult(ResultBasics.chainSameDomain(5)) == "ok:11");
        expectTrue("result propagate error chain", ResultBasics.describeLeafResult(ResultBasics.chainSameDomain(-2)) == "neg:-2");

        // Cross-domain propagation via ResultTools.propagateWith.
        expectTrue("result propagateWith happy", ResultBasics.describeOuterResult(ResultBasics.outerPipeline(5)) == "ok:110");
        expectTrue("result propagateWith outer err", ResultBasics.describeOuterResult(ResultBasics.outerPipeline(0)) == "zero");
        expectTrue("result propagateWith wrapped leaf err", ResultBasics.describeOuterResult(ResultBasics.outerPipeline(150)) == "leaf:big:150");
        expectTrue("result propagateWith closure happy", ResultBasics.describeOuterResult(ResultBasics.outerPipelineClosure(5)) == "ok:110");
        expectTrue("result propagateWith closure err", ResultBasics.describeOuterResult(ResultBasics.outerPipelineClosure(-3)) == "leaf:neg:-3");
        expectTrue("result propagateWith ctor happy", ResultBasics.describeOuterResult(ResultBasics.outerPipelineCtor(5)) == "ok:110");
        expectTrue("result propagateWith ctor err", ResultBasics.describeOuterResult(ResultBasics.outerPipelineCtor(150)) == "leaf:big:150");

        // Single-evaluation guarantee for ResultTools.propagate.
        final evalOk = ResultBasics.countEvalTry_(4);
        expectTrue("result propagate eval once ok value", ResultBasics.describeLeafResult(evalOk.result) == "ok:5");
        expectTrue("result propagate eval once ok count", evalOk.count == 1);
        final evalErr = ResultBasics.countEvalTry_(-2);
        expectTrue("result propagate eval once err value", ResultBasics.describeLeafResult(evalErr.result) == "neg:-2");
        expectTrue("result propagate eval once err count", evalErr.count == 1);

        // Nested propagate calls in one function (no temp-var shadowing).
        expectTrue("result nested propagate happy", ResultBasics.describeLeafResult(ResultBasics.sumNested(3, 4)) == "ok:11");
        expectTrue("result nested propagate first err", ResultBasics.describeLeafResult(ResultBasics.sumNested(-1, 4)) == "neg:-1");
        expectTrue("result nested propagate second err", ResultBasics.describeLeafResult(ResultBasics.sumNested(3, 200)) == "big:200");

        // Stored / escaping Result values.
        final batch = ResultBasics.collectBatch([2, -5, 105]);
        expectTrue("result batch length", batch.length == 3);
        expectTrue("result batch[0] ok", ResultBasics.describeLeafResult(batch[0]) == "ok:2");
        expectTrue("result batch[1] neg", ResultBasics.describeLeafResult(batch[1]) == "neg:-5");
        expectTrue("result batch[2] big", ResultBasics.describeLeafResult(batch[2]) == "big:105");
        expectTrue("result local stored ok", ResultBasics.localStoredResult(9) == 9);
        expectTrue("result local stored neg", ResultBasics.localStoredResult(-4) == -1);
        expectTrue("result local stored big", ResultBasics.localStoredResult(101) == -2);
    }
}

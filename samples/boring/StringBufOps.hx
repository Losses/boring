package boring;

import std.StringBuf;

/**
 * Buffered string construction through std.StringBuf
 * (docs/specs/stdlib/08-string-buffer.md).
 */
class StringBufOps {
    public static function buildEmpty():String {
        final buf = new StringBuf();
        return buf.toString();
    }

    public static function buildParts(a:String, b:String, c:String):String {
        final buf = new StringBuf();
        buf.add(a);
        buf.add(b);
        buf.add(c);
        return buf.toString();
    }

    public static function buildWithChars(prefix:String, codeA:Int, codeB:Int):String {
        final buf = new StringBuf();
        buf.add(prefix);
        buf.addChar(codeA);
        buf.addChar(codeB);
        return buf.toString();
    }

    public static function measureLength(parts:Array<String>):Int {
        final buf = new StringBuf();
        for (i in 0...parts.length) {
            buf.add(parts[i]);
        }
        return buf.length;
    }

    public static function buildIncremental():Array<String> {
        final buf = new StringBuf();
        buf.add("step1");
        final s1 = buf.toString();
        buf.add("-step2");
        final s2 = buf.toString();
        return [s1, s2];
    }

    public static function buildSupplementary():String {
        final buf = new StringBuf();
        buf.add("hi");
        buf.add("🚀");
        buf.add("!");
        return buf.toString();
    }

    public static function measureSupplementaryLength():Int {
        final buf = new StringBuf();
        buf.add("hi");
        buf.add("🚀");
        buf.add("!");
        return buf.length;
    }

    /** A lead completed by the immediately following addChar (stdlib/08). */
    public static function completePair(lead:Int, trail:Int):String {
        final buf = new StringBuf();
        buf.addChar(lead);
        buf.addChar(trail);
        return buf.toString();
    }

    /** A run of consecutive pure-ASCII literal adds (stdlib/08 batching). */
    public static function buildLiteralRun():String {
        final buf = new StringBuf();
        buf.add("alpha");
        buf.add("-");
        buf.add("beta");
        buf.add(":");
        buf.add("gamma");
        return buf.toString();
    }
}

package typer;

import haxe.io.Bytes;
import std.HashMap;
import std.Result;

typedef BirSectionInfo = {
	sectionId:Int,
	sectionFlags:Int,
	offset:Int,
	length:Int
}

typedef BirSummary = {
	formatVersion:Int,
	flags:Int,
	sectionCount:Int,
	hasSmap:Bool,
	isUntrusted:Bool,
	totalBytes:Int,
	sections:Array<BirSectionInfo>
}

/**
 * Strict container verifier for BBIR v1 (.bir) binaries.
 * Validates header magic, version, flags, 4-byte alignment, zero padding,
 * section ordering/bounds, required sections, and absence of trailing bytes.
 */
class BirVerify {
	static inline var MAX_SECTIONS:Int = 64;

	public static function verify(bytes:Bytes):Result<BirSummary, String> {
		var fileLen = bytes.length;
		if (fileLen < BirEmitter.HEADER_SIZE) {
			return Result.Err("BBIR truncated header: length=" + Std.string(fileLen));
		}
		if (bytes.get(0) != BirEmitter.MAGIC_0
			|| bytes.get(1) != BirEmitter.MAGIC_1
			|| bytes.get(2) != BirEmitter.MAGIC_2
			|| bytes.get(3) != BirEmitter.MAGIC_3) {
			return Result.Err("BBIR invalid magic bytes");
		}
		var version = readU16LE(bytes, 4);
		if (version != BirEmitter.FORMAT_VERSION) {
			return Result.Err("BBIR unsupported formatVersion: " + Std.string(version));
		}
		var flags = readU16LE(bytes, 6);
		if ((flags & (~0x0003)) != 0) {
			return Result.Err("BBIR unknown header flag bits: " + Std.string(flags));
		}
		var sectionCount = readU16LE(bytes, 8);
		if (sectionCount < 3 || sectionCount > MAX_SECTIONS) {
			return Result.Err("BBIR invalid sectionCount: " + Std.string(sectionCount));
		}
		var reserved = readU16LE(bytes, 10);
		if (reserved != 0) {
			return Result.Err("BBIR non-zero header reserved field");
		}

		var dirEnd = BirEmitter.HEADER_SIZE + (sectionCount * BirEmitter.DIR_ENTRY_SIZE);
		if (dirEnd > fileLen) {
			return Result.Err("BBIR truncated section directory");
		}

		var sections:Array<BirSectionInfo> = [];
		var seenIds = new HashMap<Int, Bool>();
		var metaCount = 0;
		var poolCount = 0;
		var bodyCount = 0;
		var hasSmap = false;
		var expectedOffset = dirEnd;

		var i = 0;
		while (i < sectionCount) {
			var base = BirEmitter.HEADER_SIZE + (i * BirEmitter.DIR_ENTRY_SIZE);
			var secId = readU16LE(bytes, base);
			var secFlags = readU16LE(bytes, base + 2);
			var secOff = readU32LE(bytes, base + 4);
			var secLen = readU32LE(bytes, base + 8);
			var secRes = readU32LE(bytes, base + 12);

			if ((secFlags & (~0x0001)) != 0) {
				return Result.Err("BBIR unknown sectionFlags on section " + Std.string(secId));
			}
			if (secRes != 0) {
				return Result.Err("BBIR non-zero reserved field on section " + Std.string(secId));
			}
			if (seenIds.exists(secId)) {
				return Result.Err("BBIR duplicate sectionId: " + Std.string(secId));
			}
			seenIds.set(secId, true);

			if (secOff < dirEnd) {
				return Result.Err("BBIR section offset overlaps directory: " + Std.string(secOff));
			}
			if ((secOff & 3) != 0) {
				return Result.Err("BBIR unaligned section offset: " + Std.string(secOff));
			}
			if (secOff != expectedOffset) {
				return Result.Err("BBIR unmapped gap or out-of-order section at offset " + Std.string(secOff));
			}
			if (secLen < 0 || secOff > fileLen || secLen > (fileLen - secOff)) {
				return Result.Err("BBIR section bounds exceed file length for section " + Std.string(secId));
			}

			var alignedEnd = (secOff + secLen + 3) & (~3);
			if (alignedEnd > fileLen) {
				return Result.Err("BBIR truncated alignment padding for section " + Std.string(secId));
			}
			var padIdx = secOff + secLen;
			while (padIdx < alignedEnd) {
				if (bytes.get(padIdx) != 0) {
					return Result.Err("BBIR non-zero alignment padding at offset " + Std.string(padIdx));
				}
				padIdx = padIdx + 1;
			}
			expectedOffset = alignedEnd;

			if (secId == BirEmitter.SEC_META) {
				metaCount = metaCount + 1;
			} else if (secId == BirEmitter.SEC_POOL) {
				poolCount = poolCount + 1;
			} else if (secId == BirEmitter.SEC_BODY) {
				bodyCount = bodyCount + 1;
			} else if (secId == BirEmitter.SEC_SMAP) {
				hasSmap = true;
			} else if (secId >= 0x0100) {
				if ((secFlags & BirEmitter.SEC_FLAG_OPTIONAL) == 0) {
					return Result.Err("BBIR unsupported required EXT section: " + Std.string(secId));
				}
			}

			sections.push({
				sectionId: secId,
				sectionFlags: secFlags,
				offset: secOff,
				length: secLen
			});
			i = i + 1;
		}

		if (expectedOffset != fileLen) {
			return Result.Err("BBIR trailing bytes after last section: expected=" + Std.string(expectedOffset) + " actual=" + Std.string(fileLen));
		}
		if (metaCount != 1 || poolCount != 1 || bodyCount != 1) {
			return Result.Err("BBIR required META/POOL/BODY sections missing or duplicated");
		}
		var smapFlagSet = (flags & BirEmitter.FLAG_HAS_DEBUG_SMAP) != 0;
		if (hasSmap != smapFlagSet) {
			return Result.Err("BBIR hasDebugSmap header flag inconsistent with SMAP section presence");
		}

		return Result.Ok({
			formatVersion: version,
			flags: flags,
			sectionCount: sectionCount,
			hasSmap: hasSmap,
			isUntrusted: (flags & BirEmitter.FLAG_UNTRUSTED_PLUGIN) != 0,
			totalBytes: fileLen,
			sections: sections
		});
	}

	static function readU16LE(bytes:Bytes, offset:Int):Int {
		return bytes.get(offset) | (bytes.get(offset + 1) << 8);
	}

	static function readU32LE(bytes:Bytes, offset:Int):Int {
		return bytes.get(offset)
			| (bytes.get(offset + 1) << 8)
			| (bytes.get(offset + 2) << 16)
			| (bytes.get(offset + 3) << 24);
	}
}

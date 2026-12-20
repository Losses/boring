package beep;

import haxe.io.Bytes;
import std.HashMap;
import std.Result;
import beep.BirWriter.BirSigDesc;
import beep.BirWriter.BirBodyConst;

typedef BirError = {
	code:String,
	message:String,
	offset:Int
}

typedef BirSectionEntry = {
	sectionId:Int,
	sectionFlags:Int,
	offset:Int,
	length:Int,
	reserved:Int
}

typedef BirMetaDeclInfo = {
	declOrder:Int,
	declKind:Int,
	namePoolIdx:Int,
	capFlags:Int,
	isPub:Bool
}

typedef BirSigInfo = BirSigDesc;

typedef BirFnSummary = {
	fnIdx:Int,
	localCount:Int,
	inoutMask:Int,
	codeLength:Int
}

typedef BirDecodedConst = BirBodyConst;

typedef BirDecodedFn = {
	name:String,
	fnIdx:Int,
	paramCount:Int,
	localCount:Int,
	inoutMask:Int,
	code:Bytes
}

typedef BirDecodedModule = {
	formatVersion:Int,
	flags:Int,
	sectionCount:Int,
	sections:Array<BirSectionEntry>,
	moduleNameIdx:Int,
	moduleName:String,
	metaDecls:Array<BirMetaDeclInfo>,
	poolStrings:Array<String>,
	poolSigs:Array<BirSigInfo>,
	bodyConsts:Array<BirDecodedConst>,
	functions:Array<BirDecodedFn>,
	hasSmap:Bool,
	smapFile:Null<String>,
	smapEntryCount:Int,
	signatureHash:String,
	bodyHash:String,
	contentHash:String
}

typedef BirModule = {
	formatVersion:Int,
	flags:Int,
	sectionCount:Int,
	sections:Array<BirSectionEntry>,
	moduleNameIdx:Int,
	moduleName:String,
	decls:Array<BirMetaDeclInfo>,
	poolStrings:Array<String>,
	poolSigs:Array<BirSigInfo>,
	bodyConstCount:Int,
	functions:Array<BirFnSummary>,
	hasSmap:Bool,
	smapFile:Null<String>,
	smapEntryCount:Int,
	signatureHash:String,
	bodyHash:String,
	contentHash:String
}

/**
 * Strict validator and reader for Beep 1.0 Sectioned Binary IR (.bir, formatVersion = 1).
 * Uses Boring's official haxe.io.Bytes, std.HashMap, and std.Result.
 */
class BirReader {
	static function mkErr(code:String, message:String, offset:Int):Result<BirDecodedModule, BirError> {
		return Err({
			code: code,
			message: message,
			offset: offset
		});
	}

	static function countFnParams(sig:String):Int {
		if (sig == "handler") {
			return 0;
		}
		var openIdx = sig.indexOf("(");
		if (openIdx < 0) {
			return 0;
		}
		var depth = 0;
		var angleDepth = 0;
		var commaCount = 0;
		var hasAnyChar = false;
		var i = openIdx + 1;
		while (i < sig.length) {
			var ch = sig.charCodeAt(i);
			if (ch == 40) { // '('
				depth = depth + 1;
				hasAnyChar = true;
			} else if (ch == 41) { // ')'
				if (depth == 0) {
					return hasAnyChar ? commaCount + 1 : 0;
				}
				depth = depth - 1;
			} else if (ch == 60) { // '<'
				angleDepth = angleDepth + 1;
				hasAnyChar = true;
			} else if (ch == 62) { // '>'
				if (angleDepth > 0) angleDepth = angleDepth - 1;
				hasAnyChar = true;
			} else if (ch == 44 && depth == 0 && angleDepth == 0) { // ','
				commaCount = commaCount + 1;
			} else if (ch != 32 && ch != 9) {
				hasAnyChar = true;
			}
			i = i + 1;
		}
		return hasAnyChar ? commaCount + 1 : 0;
	}

	static function readU16LE(bytes:Bytes, pos:Int):Int {
		return bytes.get(pos) | (bytes.get(pos + 1) << 8);
	}

	static function readU32LE(bytes:Bytes, pos:Int):Int {
		return bytes.get(pos)
			| (bytes.get(pos + 1) << 8)
			| (bytes.get(pos + 2) << 16)
			| (bytes.get(pos + 3) << 24);
	}

	public static function read(bytes:Bytes):Result<BirModule, BirError> {
		var res = decode(bytes);
		var dm:Null<BirDecodedModule> = null;
		var err:Null<BirError> = null;
		switch (res) {
			case Err(e):
				err = e;
			case Ok(m):
				dm = m;
		}
		if (err != null) {
			return Err(err);
		}
		if (dm == null) {
			return Err({code: "INTERNAL_ERROR", message: "null decoded module", offset: 0});
		}
		return Ok(decodedToBirModule(dm));
	}

	static function decodedToBirModule(dm:BirDecodedModule):BirModule {
		var fns:Array<BirFnSummary> = [];
		var fi = 0;
		while (fi < dm.functions.length) {
			var df = dm.functions[fi];
			var s:BirFnSummary = {
				fnIdx: df.fnIdx,
				localCount: df.localCount,
				inoutMask: df.inoutMask,
				codeLength: df.code.length
			};
			fns.push(s);
			fi = fi + 1;
		}
		var mod:BirModule = {
			formatVersion: dm.formatVersion,
			flags: dm.flags,
			sectionCount: dm.sectionCount,
			sections: dm.sections,
			moduleNameIdx: dm.moduleNameIdx,
			moduleName: dm.moduleName,
			decls: dm.metaDecls,
			poolStrings: dm.poolStrings,
			poolSigs: dm.poolSigs,
			bodyConstCount: dm.bodyConsts.length,
			functions: fns,
			hasSmap: dm.hasSmap,
			smapFile: dm.smapFile,
			smapEntryCount: dm.smapEntryCount,
			signatureHash: dm.signatureHash,
			bodyHash: dm.bodyHash,
			contentHash: dm.contentHash
		};
		return mod;
	}

	public static function decode(bytes:Bytes):Result<BirDecodedModule, BirError> {
		if (bytes == null || bytes.length < BirWriter.HEADER_SIZE) {
			return mkErr("TRUNCATED_HEADER", "file shorter than 12-byte BBIR header", 0);
		}
		if ((bytes.length & 3) != 0) {
			return mkErr("FILE_UNALIGNED", "file length must be a multiple of 4 bytes", bytes.length);
		}

		// 1. Header validation
		if (bytes.get(0) != BirWriter.MAGIC_0
			|| bytes.get(1) != BirWriter.MAGIC_1
			|| bytes.get(2) != BirWriter.MAGIC_2
			|| bytes.get(3) != BirWriter.MAGIC_3) {
			return mkErr("BAD_MAGIC", "expected ASCII BBIR magic at offset 0", 0);
		}

		var formatVersion = readU16LE(bytes, 4);
		if (formatVersion != BirWriter.FORMAT_VERSION) {
			return mkErr("BAD_VERSION", "unsupported formatVersion " + formatVersion + ", expected 1", 4);
		}

		var flags = readU16LE(bytes, 6);
		if ((flags & ~0x0003) != 0) {
			return mkErr("BAD_HEADER_FLAGS", "reserved header flag bits 2..15 must be 0", 6);
		}

		var sectionCount = readU16LE(bytes, 8);
		if (sectionCount < 3) {
			return mkErr("TOO_FEW_SECTIONS", "sectionCount must be >= 3, got " + sectionCount, 8);
		}

		var headerReserved = readU16LE(bytes, 10);
		if (headerReserved != 0) {
			return mkErr("BAD_HEADER_RESERVED", "header reserved u16 must be 0", 10);
		}

		// 2. Section Directory validation
		var dirEnd = BirWriter.HEADER_SIZE + BirWriter.DIR_ENTRY_SIZE * sectionCount;
		if (bytes.length < dirEnd) {
			return mkErr("TRUNCATED_DIR", "file shorter than section directory (" + dirEnd + " bytes)", BirWriter.HEADER_SIZE);
		}

		var sections:Array<BirSectionEntry> = [];
		var seenIds = new HashMap<Int, Bool>();
		var prevEnd = dirEnd;
		var metaEntry:Null<BirSectionEntry> = null;
		var poolEntry:Null<BirSectionEntry> = null;
		var bodyEntry:Null<BirSectionEntry> = null;
		var smapEntry:Null<BirSectionEntry> = null;

		var i = 0;
		while (i < sectionCount) {
			var ePos = BirWriter.HEADER_SIZE + i * BirWriter.DIR_ENTRY_SIZE;
			var secId = readU16LE(bytes, ePos);
			var secFlags = readU16LE(bytes, ePos + 2);
			var secOffset = readU32LE(bytes, ePos + 4);
			var secLength = readU32LE(bytes, ePos + 8);
			var secReserved = readU32LE(bytes, ePos + 12);

			if ((secFlags & ~BirWriter.SEC_FLAG_OPTIONAL) != 0) {
				return mkErr("BAD_SECTION_FLAGS", "reserved sectionFlags bits 1..15 must be 0", ePos + 2);
			}
			if (secReserved != 0) {
				return mkErr("BAD_SECTION_RESERVED", "section reserved u32 must be 0", ePos + 12);
			}
			if (seenIds.exists(secId)) {
				return mkErr("DUPLICATE_SECTION_ID", "duplicate sectionId " + secId, ePos);
			}
			seenIds.set(secId, true);

			if (secOffset < 0 || secLength < 0) {
				return mkErr("SECTION_OOB", "section offset/length out of range", ePos + 4);
			}
			if (secOffset < dirEnd) {
				return mkErr("SECTION_BEFORE_DIR_END", "section offset before end of directory", ePos + 4);
			}
			if ((secOffset & 3) != 0) {
				return mkErr("SECTION_UNALIGNED", "section offset is not 4-byte aligned", ePos + 4);
			}
			if (i > 0 && secOffset <= sections[i - 1].offset) {
				return mkErr("SECTION_ORDER", "section offsets must be strictly ascending", ePos + 4);
			}
			if (secOffset < prevEnd) {
				return mkErr("SECTION_OVERLAP", "section overlaps previous section", ePos + 4);
			}
			if (secOffset > bytes.length || secLength > bytes.length - secOffset) {
				return mkErr("SECTION_OOB", "section extends past end of file", ePos + 8);
			}

			var padPos = prevEnd;
			while (padPos < secOffset) {
				if (bytes.get(padPos) != 0) {
					return mkErr("NONZERO_PADDING", "inter-section padding byte must be 0", padPos);
				}
				padPos = padPos + 1;
			}

			var entry:BirSectionEntry = {
				sectionId: secId,
				sectionFlags: secFlags,
				offset: secOffset,
				length: secLength,
				reserved: secReserved
			};
			sections.push(entry);
			prevEnd = secOffset + secLength;

			if (secId == BirWriter.SEC_META) {
				metaEntry = entry;
			} else if (secId == BirWriter.SEC_POOL) {
				poolEntry = entry;
			} else if (secId == BirWriter.SEC_BODY) {
				bodyEntry = entry;
			} else if (secId == BirWriter.SEC_SMAP) {
				smapEntry = entry;
			} else if (secId == BirWriter.SEC_DATA) {
				// Optional known section
			} else {
				if ((secFlags & BirWriter.SEC_FLAG_OPTIONAL) == 0) {
					return mkErr("UNKNOWN_REQUIRED_SECTION", "unknown required sectionId " + secId, ePos);
				}
			}
			i = i + 1;
		}

		var finalAlignedEnd = BirWriter.align4(prevEnd);
		if (finalAlignedEnd != bytes.length) {
			return mkErr("TRAILING_BYTES", "unexpected trailing bytes after final aligned section", prevEnd);
		}
		var trailPos = prevEnd;
		while (trailPos < bytes.length) {
			if (bytes.get(trailPos) != 0) {
				return mkErr("NONZERO_PADDING", "trailing alignment padding byte must be 0", trailPos);
			}
			trailPos = trailPos + 1;
		}

		if (metaEntry == null || poolEntry == null || bodyEntry == null) {
			return mkErr("MISSING_MANDATORY_SECTION", "META, POOL, and BODY sections are mandatory", 0);
		}

		var metaBytes = bytes.sub(metaEntry.offset, metaEntry.length);
		var poolBytes = bytes.sub(poolEntry.offset, poolEntry.length);
		var bodyBytes = bytes.sub(bodyEntry.offset, bodyEntry.length);

		// 3. Decode POOL (0x0002)
		var pCur = 0;
		if (poolBytes.length < 4) {
			return mkErr("POOL_TRUNCATED", "POOL missing stringCount", poolEntry.offset);
		}
		var strCount = readU32LE(poolBytes, pCur);
		pCur = pCur + 4;
		if (strCount < 0) {
			return mkErr("POOL_BAD_COUNT", "POOL stringCount out of range", poolEntry.offset);
		}
		var poolStrings:Array<String> = [];
		i = 0;
		while (i < strCount) {
			if (pCur + 4 > poolBytes.length) {
				return mkErr("POOL_TRUNCATED", "POOL string length truncated", poolEntry.offset + pCur);
			}
			var sLen = readU32LE(poolBytes, pCur);
			pCur = pCur + 4;
			if (sLen < 0 || sLen > poolBytes.length - pCur) {
				return mkErr("POOL_OOB", "POOL string exceeds section bounds", poolEntry.offset + pCur);
			}
			poolStrings.push(poolBytes.getString(pCur, sLen));
			pCur = pCur + sLen;
			i = i + 1;
		}
		if (pCur + 4 > poolBytes.length) {
			return mkErr("POOL_TRUNCATED", "POOL missing sigCount", poolEntry.offset + pCur);
		}
		var sigCount = readU32LE(poolBytes, pCur);
		pCur = pCur + 4;
		if (sigCount < 0) {
			return mkErr("POOL_BAD_COUNT", "POOL sigCount out of range", poolEntry.offset + pCur);
		}
		var poolSigs:Array<BirSigInfo> = [];
		i = 0;
		while (i < sigCount) {
			if (pCur + 9 > poolBytes.length) {
				return mkErr("POOL_TRUNCATED", "POOL sig descriptor truncated", poolEntry.offset + pCur);
			}
			var sKind = poolBytes.get(pCur);
			var sNameIdx = readU32LE(poolBytes, pCur + 1);
			var sDetailIdx = readU32LE(poolBytes, pCur + 5);
			pCur = pCur + 9;
			if (sNameIdx < 0 || sNameIdx >= poolStrings.length) {
				return mkErr("POOL_INDEX_OOB", "POOL sig nameIdx out of bounds", poolEntry.offset + pCur);
			}
			if (sDetailIdx < 0 || sDetailIdx >= poolStrings.length) {
				return mkErr("POOL_INDEX_OOB", "POOL sig detailIdx out of bounds", poolEntry.offset + pCur);
			}
			poolSigs.push({
				kind: sKind,
				nameIdx: sNameIdx,
				detailIdx: sDetailIdx
			});
			i = i + 1;
		}
		if (pCur != poolBytes.length) {
			return mkErr("POOL_TRAILING", "unexpected trailing bytes in POOL", poolEntry.offset + pCur);
		}

		// 4. Decode META (0x0001)
		var mCur = 0;
		if (metaBytes.length < 8) {
			return mkErr("META_TRUNCATED", "META shorter than 8-byte header", metaEntry.offset);
		}
		var moduleNameIdx = readU32LE(metaBytes, mCur);
		var declCount = readU32LE(metaBytes, mCur + 4);
		mCur = mCur + 8;
		if (moduleNameIdx < 0 || moduleNameIdx >= poolStrings.length) {
			return mkErr("META_INDEX_OOB", "META moduleNameIdx out of bounds", metaEntry.offset);
		}
		if (declCount < 0) {
			return mkErr("META_BAD_COUNT", "META declCount out of range", metaEntry.offset + 4);
		}
		var decls:Array<BirMetaDeclInfo> = [];
		i = 0;
		while (i < declCount) {
			if (mCur + 12 > metaBytes.length) {
				return mkErr("META_TRUNCATED", "META decl entry truncated", metaEntry.offset + mCur);
			}
			var declOrder = readU32LE(metaBytes, mCur);
			var declKind = metaBytes.get(mCur + 4);
			var namePoolIdx = readU32LE(metaBytes, mCur + 5);
			var capFlags = readU16LE(metaBytes, mCur + 9);
			var isPubByte = metaBytes.get(mCur + 11);
			mCur = mCur + 12;
			if (namePoolIdx < 0 || namePoolIdx >= poolStrings.length) {
				return mkErr("META_INDEX_OOB", "META namePoolIdx out of bounds", metaEntry.offset + mCur);
			}
			if ((flags & BirWriter.FLAG_UNTRUSTED_PLUGIN) != 0 && (capFlags & BirWriter.CAP_PURE_HOST) != 0) {
				return mkErr("UNTRUSTED_PURE_HOST", "untrusted plugin declaration carries CAP_PURE_HOST", metaEntry.offset + mCur);
			}
			decls.push({
				declOrder: declOrder,
				declKind: declKind,
				namePoolIdx: namePoolIdx,
				capFlags: capFlags,
				isPub: isPubByte != 0
			});
			i = i + 1;
		}
		if (mCur != metaBytes.length) {
			return mkErr("META_TRAILING", "unexpected trailing bytes in META", metaEntry.offset + mCur);
		}

		// Build fn sig lookup from POOL.sigDescs (SIG_FN entries appear in fnIdx order)
		var fnSigNames:Array<String> = [];
		var fnSigParams:Array<Int> = [];
		i = 0;
		while (i < poolSigs.length) {
			var sd = poolSigs[i];
			if (sd.kind == BirWriter.SIG_FN) {
				fnSigNames.push(poolStrings[sd.nameIdx]);
				fnSigParams.push(countFnParams(poolStrings[sd.detailIdx]));
			}
			i = i + 1;
		}

		// 5. Decode BODY (0x0003)
		var bCur = 0;
		if (bodyBytes.length < 4) {
			return mkErr("BODY_TRUNCATED", "BODY missing constCount", bodyEntry.offset);
		}
		var bodyConstCount = readU32LE(bodyBytes, bCur);
		bCur = bCur + 4;
		if (bodyConstCount < 0) {
			return mkErr("BODY_BAD_COUNT", "BODY constCount out of range", bodyEntry.offset);
		}
		var bodyConsts:Array<BirDecodedConst> = [];
		i = 0;
		while (i < bodyConstCount) {
			if (bCur + 5 > bodyBytes.length) {
				return mkErr("BODY_TRUNCATED", "BODY const entry truncated", bodyEntry.offset + bCur);
			}
			var cKind = bodyBytes.get(bCur);
			var cLen = readU32LE(bodyBytes, bCur + 1);
			bCur = bCur + 5;
			if (cLen < 0 || cLen > bodyBytes.length - bCur) {
				return mkErr("BODY_OOB", "BODY const exceeds section bounds", bodyEntry.offset + bCur);
			}
			bodyConsts.push({
				kind: cKind,
				data: bodyBytes.sub(bCur, cLen)
			});
			bCur = bCur + cLen;
			i = i + 1;
		}
		if (bCur + 4 > bodyBytes.length) {
			return mkErr("BODY_TRUNCATED", "BODY missing fnCount", bodyEntry.offset + bCur);
		}
		var fnCount = readU32LE(bodyBytes, bCur);
		bCur = bCur + 4;
		if (fnCount < 0) {
			return mkErr("BODY_BAD_COUNT", "BODY fnCount out of range", bodyEntry.offset + bCur);
		}
		var functions:Array<BirDecodedFn> = [];
		i = 0;
		while (i < fnCount) {
			if (bCur + 16 > bodyBytes.length) {
				return mkErr("BODY_TRUNCATED", "BODY fn header truncated", bodyEntry.offset + bCur);
			}
			var fnIdx = readU32LE(bodyBytes, bCur);
			var localCount = readU32LE(bodyBytes, bCur + 4);
			var inoutMask = readU32LE(bodyBytes, bCur + 8);
			var codeLen = readU32LE(bodyBytes, bCur + 12);
			bCur = bCur + 16;
			if (codeLen < 0 || codeLen > bodyBytes.length - bCur) {
				return mkErr("BODY_OOB", "BODY fn code exceeds section bounds", bodyEntry.offset + bCur);
			}
			var codeBytes = bodyBytes.sub(bCur, codeLen);
			bCur = bCur + codeLen;
			var fnName = (fnIdx >= 0 && fnIdx < fnSigNames.length) ? fnSigNames[fnIdx] : ("fn_" + fnIdx);
			var paramCount = (fnIdx >= 0 && fnIdx < fnSigParams.length) ? fnSigParams[fnIdx] : 0;
			functions.push({
				name: fnName,
				fnIdx: fnIdx,
				paramCount: paramCount,
				localCount: localCount,
				inoutMask: inoutMask,
				code: codeBytes
			});
			i = i + 1;
		}
		if (bCur != bodyBytes.length) {
			return mkErr("BODY_TRAILING", "unexpected trailing bytes in BODY", bodyEntry.offset + bCur);
		}

		// 6. Decode optional SMAP (0x0004)
		var smapFile:Null<String> = null;
		var smapEntryCount = 0;
		if (smapEntry != null) {
			var smapBytes = bytes.sub(smapEntry.offset, smapEntry.length);
			var sCur = 0;
			if (smapBytes.length < 4) {
				return mkErr("SMAP_TRUNCATED", "SMAP missing file path length", smapEntry.offset);
			}
			var fLen = readU32LE(smapBytes, sCur);
			sCur = sCur + 4;
			if (fLen < 0 || fLen > smapBytes.length - sCur) {
				return mkErr("SMAP_OOB", "SMAP file path exceeds section bounds", smapEntry.offset + sCur);
			}
			smapFile = smapBytes.getString(sCur, fLen);
			sCur = sCur + fLen;
			if (sCur + 4 > smapBytes.length) {
				return mkErr("SMAP_TRUNCATED", "SMAP missing entryCount", smapEntry.offset + sCur);
			}
			smapEntryCount = readU32LE(smapBytes, sCur);
			sCur = sCur + 4;
			var smapRem = smapBytes.length - sCur;
			if (smapEntryCount < 0 || smapRem % 13 != 0 || Std.int(smapRem / 13) != smapEntryCount) {
				return mkErr("SMAP_BAD_SIZE", "SMAP entry array length mismatch", smapEntry.offset + sCur);
			}
		}

		// 7. Compute incremental SHA-256 hashes (first 16 bytes / 32 hex chars)
		var signatureHash = BirWriter.sha256Prefix16Hex([metaBytes, poolBytes]);
		var bodyHash = BirWriter.sha256Prefix16Hex([bodyBytes]);
		var contentHash = BirWriter.sha256Prefix16Hex([metaBytes, poolBytes, bodyBytes]);

		return Ok({
			formatVersion: formatVersion,
			flags: flags,
			sectionCount: sectionCount,
			sections: sections,
			moduleNameIdx: moduleNameIdx,
			moduleName: poolStrings[moduleNameIdx],
			metaDecls: decls,
			poolStrings: poolStrings,
			poolSigs: poolSigs,
			bodyConsts: bodyConsts,
			functions: functions,
			hasSmap: smapEntry != null,
			smapFile: smapFile,
			smapEntryCount: smapEntryCount,
			signatureHash: signatureHash,
			bodyHash: bodyHash,
			contentHash: contentHash
		});
	}
}

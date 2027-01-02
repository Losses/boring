package brbr.targets.ts;

/**
    Source of the runtime module emitted next to the generated files.
    It only hosts what the translatable subset cannot express inline:
    the Int64 bit representation and the binary32 float edge of
    stdlib/05, and the growable byte sink behind haxe.io.BytesBuffer
    (stdlib/02).
**/
class TsRuntime {
    public static final SOURCE = '
const DOUBLE_SCRATCH = new DataView(new ArrayBuffer(8));
const FLOAT_SCRATCH = new DataView(new ArrayBuffer(4));

export interface Int64Halves {
  readonly high: number;
  readonly low: number;
}

export function doubleToI64(value: number): Int64Halves {
  DOUBLE_SCRATCH.setFloat64(0, value);
  return { high: DOUBLE_SCRATCH.getUint32(0), low: DOUBLE_SCRATCH.getUint32(4) };
}

export function i64ToDouble(low: number, high: number): number {
  DOUBLE_SCRATCH.setUint32(0, high);
  DOUBLE_SCRATCH.setUint32(4, low);
  return DOUBLE_SCRATCH.getFloat64(0);
}

export function floatToI32(value: number): number {
  FLOAT_SCRATCH.setFloat32(0, value);
  return FLOAT_SCRATCH.getInt32(0);
}

export function i32ToFloat(bits: number): number {
  FLOAT_SCRATCH.setInt32(0, bits);
  return FLOAT_SCRATCH.getFloat32(0);
}

export function boringToString(v: unknown): string {
  if (v === null) return "null";
  if (v === undefined) return "undefined";
  if (typeof v === "string") return v;
  if (typeof v === "number" || typeof v === "boolean" || typeof v === "bigint") return String(v);
  if (typeof v === "object") {
    const obj = v as Record<string, unknown>;
    const tagKey = "tag" in obj && typeof obj["tag"] === "string"
      ? "tag"
      : ("kind" in obj && typeof obj["kind"] === "string" ? "kind" : null);
    if (tagKey !== null) {
      const tag = obj[tagKey] as string;
      const keys = Object.keys(obj);
      const payloadKeys: string[] = [];
      const keysLen = keys.length;
      for (let i = 0; i < keysLen; i += 1) {
        const k = keys[i];
        if (k !== undefined && k !== tagKey) payloadKeys.push(k);
      }
      if (payloadKeys.length === 0) return tag;
      let out = tag + "(";
      const payloadKeysLen = payloadKeys.length;
      for (let i = 0; i < payloadKeysLen; i += 1) {
        if (i > 0) out += ", ";
        const pk = payloadKeys[i];
        out += pk !== undefined ? pk + "=" + boringToString(obj[pk]) : "undefined";
      }
      return out + ")";
    }
    if (v instanceof Map) return "{}";
    if (Array.isArray(v)) {
      let out = "[";
      const len = v.length;
      for (let i = 0; i < len; i += 1) {
        if (i > 0) out += ", ";
        out += boringToString(v[i]);
      }
      return out + "]";
    }
  }
  return String(v);
}

export const FPHelper = {
  doubleToI64(value: number): bigint {
    DOUBLE_SCRATCH.setFloat64(0, value);
    return DOUBLE_SCRATCH.getBigInt64(0);
  },
  i64ToDouble(low: number, high: number): number {
    DOUBLE_SCRATCH.setUint32(0, high >>> 0);
    DOUBLE_SCRATCH.setUint32(4, low >>> 0);
    return DOUBLE_SCRATCH.getFloat64(0);
  },
  floatToI32(value: number): number {
    FLOAT_SCRATCH.setFloat32(0, value);
    return FLOAT_SCRATCH.getInt32(0);
  },
  i32ToFloat(bits: number): number {
    FLOAT_SCRATCH.setInt32(0, bits);
    return FLOAT_SCRATCH.getFloat32(0);
  }
};

export const Int64 = {
  get_low(x: bigint | number): number {
    const bx = typeof x === "bigint" ? x : BigInt.asIntN(64, (Number.isFinite(x) ? BigInt(Math.trunc(x)) : 0n));
    return Number(bx & BigInt(0xffffffff)) | 0;
  },
  get_high(x: bigint | number): number {
    const bx = typeof x === "bigint" ? x : BigInt.asIntN(64, (Number.isFinite(x) ? BigInt(Math.trunc(x)) : 0n));
    return Number((bx >> BigInt(32)) & BigInt(0xffffffff)) | 0;
  },
  getLow(x: bigint | number): number {
    const bx = typeof x === "bigint" ? x : BigInt.asIntN(64, (Number.isFinite(x) ? BigInt(Math.trunc(x)) : 0n));
    return Number(bx & BigInt(0xffffffff)) | 0;
  },
  getHigh(x: bigint | number): number {
    const bx = typeof x === "bigint" ? x : BigInt.asIntN(64, (Number.isFinite(x) ? BigInt(Math.trunc(x)) : 0n));
    return Number((bx >> BigInt(32)) & BigInt(0xffffffff)) | 0;
  },
  make(high: number, low: number): bigint {
    return (BigInt(high | 0) << BigInt(32)) | BigInt(low >>> 0);
  },
  ofInt(x: number): bigint {
    return BigInt(x | 0);
  },
  toInt(x: bigint | number): number {
    const bx = typeof x === "bigint" ? x : BigInt.asIntN(64, (Number.isFinite(x) ? BigInt(Math.trunc(x)) : 0n));
    return Number(bx & BigInt(0xffffffff)) | 0;
  },
  add(a: bigint | number, b: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return BigInt.asIntN(64, ba + bb);
  },
  sub(a: bigint | number, b: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return BigInt.asIntN(64, ba - bb);
  },
  mul(a: bigint | number, b: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return BigInt.asIntN(64, ba * bb);
  },
  neg(a: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    return BigInt.asIntN(64, -ba);
  },
  complement(a: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    return BigInt.asIntN(64, ~ba);
  },
  and(a: bigint | number, b: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return BigInt.asIntN(64, ba & bb);
  },
  or(a: bigint | number, b: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return BigInt.asIntN(64, ba | bb);
  },
  xor(a: bigint | number, b: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return BigInt.asIntN(64, ba ^ bb);
  },
  shl(a: bigint | number, b: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const sb = (typeof b === "bigint" ? b : BigInt(Math.trunc(b))) & 63n;
    return BigInt.asIntN(64, ba << sb);
  },
  shr(a: bigint | number, b: bigint | number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const sb = (typeof b === "bigint" ? b : BigInt(Math.trunc(b))) & 63n;
    return BigInt.asIntN(64, ba >> sb);
  },
  ushr(a: bigint | number, b: number): bigint {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    return BigInt.asIntN(64, BigInt.asUintN(64, ba) >> BigInt(b & 63));
  },
  eq(a: bigint | number, b: bigint | number): boolean {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return ba === bb;
  },
  neq(a: bigint | number, b: bigint | number): boolean {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return ba !== bb;
  },
  lt(a: bigint | number, b: bigint | number): boolean {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return ba < bb;
  },
  lte(a: bigint | number, b: bigint | number): boolean {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return ba <= bb;
  },
  gt(a: bigint | number, b: bigint | number): boolean {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return ba > bb;
  },
  gte(a: bigint | number, b: bigint | number): boolean {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return ba >= bb;
  },
  compare(a: bigint | number, b: bigint | number): number {
    const ba = typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n));
    const bb = typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n));
    return ba < bb ? -1 : ba > bb ? 1 : 0;
  },
  ucompare(a: bigint | number, b: bigint | number): number {
    const ua = BigInt.asUintN(64, typeof a === "bigint" ? a : BigInt.asIntN(64, (Number.isFinite(a) ? BigInt(Math.trunc(a)) : 0n)));
    const ub = BigInt.asUintN(64, typeof b === "bigint" ? b : BigInt.asIntN(64, (Number.isFinite(b) ? BigInt(Math.trunc(b)) : 0n)));
    return ua < ub ? -1 : ua > ub ? 1 : 0;
  }
};

export function formatFloatRuntime(v: number): string {
  if (Number.isNaN(v)) return "NaN";
  if (v === Infinity) return "Infinity";
  if (v === -Infinity) return "-Infinity";
  if (Object.is(v, -0) || v === 0) return "0";
  const text = String(v).replace("E", "e");
  return text.replace(".0e", "e");
}

export function readUnit(text: string, index: number): number | null {
  const c = text.charCodeAt(index);
  return Number.isNaN(c) ? null : c;
}

export class StringBuf {
  private buf: string;

  constructor() {
    this.buf = "";
  }

  get length(): number {
    return this.buf.length;
  }

  add(x: unknown): void {
    this.buf += typeof x === "string" ? x : String(x);
  }

  addChar(c: number): void {
    this.buf += c < 0x10000 ? String.fromCharCode(c) : String.fromCodePoint(c);
  }

  addSub(s: string, pos: number, len?: number): void {
    if (len === undefined) {
      this.buf += s.substring(pos);
    } else {
      this.buf += s.substring(pos, pos + len);
    }
  }

  toString(): string {
    return this.buf;
  }
}

export class BytesBuffer {
  private bytes: Uint8Array;
  private length: number;

  constructor() {
    this.bytes = new Uint8Array(64);
    this.length = 0;
  }

  addByte(byte: number): void {
    if(this.length === this.bytes.length) {
      const grown = new Uint8Array(this.bytes.length * 2);
      grown.set(this.bytes);
      this.bytes = grown;
    }
    this.bytes[this.length] = byte;
    this.length += 1;
  }

  add(bytes: Uint8Array): void {
    if(this.length + bytes.length > this.bytes.length) {
      let capacity = this.bytes.length;
      while(capacity < this.length + bytes.length) {
        capacity *= 2;
      }
      const grown = new Uint8Array(capacity);
      grown.set(this.bytes);
      this.bytes = grown;
    }
    this.bytes.set(bytes, this.length);
    this.length += bytes.length;
  }

  getBytes(): Uint8Array {
    return this.bytes.slice(0, this.length);
  }
}

export function __boring_array_remove<T>(arr: T[], value: T): boolean {
  const idx = arr.indexOf(value);
  if (idx < 0) return false;
  arr.splice(idx, 1);
  return true;
}

export function dictKey(k: any): any {
  if (k !== null && typeof k === "object") {
    return canonicalDictKey(k);
  }
  return k;
}

function canonicalDictKey(k: any): string {
  if (k === null || k === undefined) return "n";
  const kind: string = typeof k;
  if (kind === "string") return "s" + k.length + ":" + k;
  if (kind === "number") return "i" + formatFloatRuntime(k);
  if (kind === "boolean") return "b" + (k ? "1" : "0");
  if (kind === "bigint") return "I" + k.toString();
  if (kind !== "object") return "n";
  // Indexed loops with hoisted bounds throughout: the loop-structure guard
  // (tests/ts/loop-structure.test.ts) forbids functional iteration, for-of
  // heads and a property read in a loop condition, and this runtime is
  // emitted verbatim into every TypeScript tree.
  if (k instanceof Map) {
    if (k.size === 0) return "m{}";
    const entries: string[] = [];
    const pairs: any[] = Array.from(k);
    const pairCount: number = pairs.length;
    for (let index = 0; index < pairCount; index++) {
      entries.push(canonicalDictKey(pairs[index][0]) + "=" + canonicalDictKey(pairs[index][1]));
    }
    entries.sort();
    let out = "m{";
    const entryCount = entries.length;
    for (let index = 0; index < entryCount; index++) {
      if (index > 0) out += ",";
      out += entries[index];
    }
    return out + "}";
  }
  if (Array.isArray(k)) {
    const itemCount: number = k.length;
    if (itemCount === 0) return "a[]";
    let out = "a[";
    for (let index = 0; index < itemCount; index++) {
      if (index > 0) out += ",";
      out += canonicalDictKey(k[index]);
    }
    return out + "]";
  }
  if (k instanceof Uint8Array) {
    const unitCount: number = k.length;
    if (unitCount === 0) return "u[]";
    let out = "u[";
    for (let index = 0; index < unitCount; index++) {
      if (index > 0) out += ",";
      out += k[index];
    }
    return out + "]";
  }
  if (typeof SortedMapTable !== "undefined" && k instanceof SortedMapTable) {
    const mapSize: number = k.size();
    if (mapSize === 0) return "sm{}";
    let out = "sm{";
    for (let index = 0; index < mapSize; index++) {
      if (index > 0) out += ",";
      out += canonicalDictKey(k.keyAt(index)) + "=" + canonicalDictKey(k.valueAt(index));
    }
    return out + "}";
  }
  if (typeof SortedSetTable !== "undefined" && k instanceof SortedSetTable) {
    const setSize: number = k.size();
    if (setSize === 0) return "ss[]";
    let out = "ss[";
    for (let index = 0; index < setSize; index++) {
      if (index > 0) out += ",";
      out += canonicalDictKey(k.at(index));
    }
    return out + "]";
  }
  const fieldNames: string[] = Object.keys(k).sort();
  const fieldCount: number = fieldNames.length;
  let out = "o{";
  let wrote = false;
  for (let index = 0; index < fieldCount; index++) {
    const name: string = fieldNames[index] as string;
    const value: any = k[name];
    if (typeof value === "function") continue;
    if (wrote) out += ",";
    wrote = true;
    out += name.length + ":" + name + ":" + canonicalDictKey(value);
  }
  return out + "}";
}

let __boringCaptureStack = false;

export function setBoringCaptureStack(enabled: boolean): void {
  __boringCaptureStack = enabled;
}

export function getBoringCaptureStack(): boolean {
  return __boringCaptureStack;
}

export function getCaptureStack(): boolean {
  return __boringCaptureStack;
}

export class _BoringErr {
  public readonly payload: unknown;
  public readonly origin: string;
  public readonly trail: string[];
  public stack: string | undefined;

  constructor(payload: unknown, origin: string, trail?: string[]) {
    this.payload = payload;
    this.origin = origin;
    this.trail = trail === undefined ? [] : trail;
    if (__boringCaptureStack) {
      const holder = new Error();
      this.stack = holder.stack;
    } else {
      this.stack = undefined;
    }
  }

  public pushTrace(site: string): this {
    this.trail.push(site);
    return this;
  }
}

export type BoringResult<T, E> =
  | { readonly ok: true; readonly value: T }
  | { readonly ok: false; readonly error: E };

export function boringCapture<T, E>(fn: () => T): BoringResult<T, E> {
  try {
    return { ok: true, value: fn() };
  } catch (ex) {
    if (ex instanceof _BoringErr) {
      return { ok: false, error: ex.payload as E };
    }
    throw ex;
  }
}

export function hex(n: number, digits?: number): string {
  const s = (n >>> 0).toString(16).toUpperCase();
  return digits !== undefined && s.length < digits ? s.padStart(digits, "0") : s;
}

export function lpad(s: string, c: string, l: number): string {
  if (c.length <= 0) return s;
  let out = s;
  while (out.length < l) out = c + out;
  return out;
}

export function isSpace(s: string, pos: number): boolean {
  if (pos < 0 || pos >= s.length) return false;
  const c = s.charCodeAt(pos);
  return (c > 8 && c < 14) || c === 32;
}

export type SortedTableCompare<K> = (left: K, right: K) => number;

export function compareSortedInts(a: number, b: number): number {
  if (a < b) return -1;
  if (a > b) return 1;
  return 0;
}

export function compareSortedStrings(a: string, b: string): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

export function boringDeepFreeze<T>(value: T): T {
  if (value === null || typeof value !== "object") return value;
  if (ArrayBuffer.isView(value) || value instanceof ArrayBuffer) return value;
  if (Object.isFrozen(value)) return value;
  Object.freeze(value);
  if (Array.isArray(value)) {
    const len = value.length;
    for (let i = 0; i < len; i += 1) {
      boringDeepFreeze(value[i]);
    }
  } else {
    const keys = Object.keys(value);
    const len = keys.length;
    for (let i = 0; i < len; i += 1) {
      boringDeepFreeze((value as Record<string, unknown>)[keys[i]!]);
    }
  }
  return value;
}

export const UString = {
  fromCodePoint(code: number): BoringResult<string, { readonly tag: "InvalidCodePoint"; readonly code: number }> {
    if (!Number.isInteger(code) || code < 0 || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) {
      return { ok: false, error: { tag: "InvalidCodePoint", code } };
    }
    return { ok: true, value: String.fromCodePoint(code) };
  },
  fromCodePoints(codes: number[]): string {
    let out = "";
    const len = codes.length;
    for (let i = 0; i < len; i += 1) {
      const code = codes[i];
      if (code !== undefined) out += String.fromCodePoint(code);
    }
    return out;
  },
  count(s: string): number {
    let n = 0;
    let cursor = 0;
    const stop = s.length;
    while (cursor < stop) {
      const cp = s.codePointAt(cursor) ?? 0;
      n += 1;
      cursor += cp > 0xffff ? 2 : 1;
    }
    return n;
  },
  at(s: string, index: number): number | null {
    if (index < 0) return null;
    let cursor = 0;
    let cpIdx = 0;
    const stop = s.length;
    while (cursor < stop) {
      const cp = s.codePointAt(cursor) ?? 0;
      if (cpIdx === index) return cp;
      cursor += cp > 0xffff ? 2 : 1;
      cpIdx += 1;
    }
    return null;
  },
  slice(s: string, start: number, end?: number): string {
    const s0 = start < 0 ? 0 : start;
    const e0 = end === undefined ? Number.MAX_SAFE_INTEGER : end;
    if (e0 <= s0) return "";
    let cursor = 0;
    let cpIdx = 0;
    let utf16Start = s.length;
    let utf16End = s.length;
    let started = false;
    while (cursor < s.length) {
      if (!started && cpIdx === s0) {
        utf16Start = cursor;
        started = true;
      }
      if (cpIdx === e0) {
        utf16End = cursor;
        break;
      }
      const cp = s.codePointAt(cursor) ?? 0;
      cursor += cp > 0xffff ? 2 : 1;
      cpIdx += 1;
    }
    return started ? s.slice(utf16Start, utf16End) : "";
  },
  toCodePoints(s: string): number[] {
    const out: number[] = [];
    let cursor = 0;
    const stop = s.length;
    while (cursor < stop) {
      const cp = s.codePointAt(cursor) ?? 0;
      out.push(cp);
      cursor += cp > 0xffff ? 2 : 1;
    }
    return out;
  }
};

const GRAPHEME_SEGMENTER = new Intl.Segmenter(undefined, { granularity: "grapheme" });

export const Graphemes = {
  count(s: string): number {
    let total = 0;
    const iter = GRAPHEME_SEGMENTER.segment(s)[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      total += 1;
      step = iter.next();
    }
    return total;
  },
  parts(s: string): string[] {
    const out: string[] = [];
    const iter = GRAPHEME_SEGMENTER.segment(s)[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      out.push(step.value.segment);
      step = iter.next();
    }
    return out;
  },
  at(s: string, index: number): string | null {
    if (index < 0) return null;
    let ordinal = 0;
    const iter = GRAPHEME_SEGMENTER.segment(s)[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      if (ordinal === index) return step.value.segment;
      ordinal += 1;
      step = iter.next();
    }
    return null;
  },
  slice(s: string, from: number, to: number): string {
    const total = Graphemes.count(s);
    const start = from < 0 ? 0 : from > total ? total : from;
    const end = to > total ? total : to < 0 ? 0 : to;
    if (end <= start) return "";
    let ordinal = 0;
    let utf16Start = s.length;
    let utf16End = s.length;
    let started = false;
    const iter = GRAPHEME_SEGMENTER.segment(s)[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      const seg = step.value;
      if (!started && ordinal === start) {
        utf16Start = seg.index;
        started = true;
      }
      if (ordinal === end) {
        utf16End = seg.index;
        break;
      }
      ordinal += 1;
      step = iter.next();
    }
    return started ? s.slice(utf16Start, utf16End) : "";
  },
  boundaries(s: string): number[] {
    const out: number[] = [0];
    const iter = GRAPHEME_SEGMENTER.segment(s)[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      const seg = step.value;
      const end = seg.index + seg.segment.length;
      out.push(end);
      step = iter.next();
    }
    return out;
  }
};

export const StringTools = {
  startsWith(s: string, start: string): boolean {
    return s.startsWith(start);
  },
  endsWith(s: string, end: string): boolean {
    return s.endsWith(end);
  },
  replace(s: string, sub: string, by: string): string {
    return s.split(sub).join(by);
  },
  trim(s: string): string {
    return s.trim();
  },
  ltrim(s: string): string {
    return s.trimStart();
  },
  rtrim(s: string): string {
    return s.trimEnd();
  },
  fromCharCode(code: number): string {
    return String.fromCharCode(code);
  },
  fastCodeAt(s: string, index: number): number {
    return index >= 0 && index < s.length ? s.charCodeAt(index) : -1;
  },
  hex(n: number, digits?: number): string {
    return hex(n, digits);
  },
  lpad(s: string, c: string, l: number): string {
    return lpad(s, c, l);
  },
  isSpace(s: string, pos: number): boolean {
    return isSpace(s, pos);
  }
};

export type Bytes = Uint8Array | string;

export const Bytes = {
  alloc(length: number): Uint8Array {
    return new Uint8Array(length);
  },
  ofString(s: string): Uint8Array {
    return new TextEncoder().encode(s);
  },
  ofData(data: Uint8Array): Uint8Array {
    return data;
  },
  length(b: Uint8Array): number {
    return b.length;
  },
  get(b: Uint8Array, pos: number): number {
    return b[pos] ?? 0;
  },
  set(b: Uint8Array, pos: number, v: number): void {
    b[pos] = v & 0xff;
  },
  sub(b: Uint8Array, pos: number, len: number): Uint8Array {
    return b.slice(pos, pos + len);
  },
  getString(b: Uint8Array, pos: number, len: number): string {
    return new TextDecoder().decode(b.subarray(pos, pos + len));
  },
  getFloat(b: Uint8Array, pos: number): number {
    return new DataView(b.buffer, b.byteOffset, b.byteLength).getFloat32(pos, true);
  },
  setFloat(b: Uint8Array, pos: number, v: number): void {
    new DataView(b.buffer, b.byteOffset, b.byteLength).setFloat32(pos, v, true);
  },
  getDouble(b: Uint8Array, pos: number): number {
    return new DataView(b.buffer, b.byteOffset, b.byteLength).getFloat64(pos, true);
  },
  setDouble(b: Uint8Array, pos: number, v: number): void {
    new DataView(b.buffer, b.byteOffset, b.byteLength).setFloat64(pos, v, true);
  },
  equal(a: Bytes | null | undefined, b: Bytes | null | undefined): boolean {
    if (a === b) return true;
    if (a === null || a === undefined || b === null || b === undefined) return false;
    const ab = typeof a === "string" ? new TextEncoder().encode(a) : a;
    const bb = typeof b === "string" ? new TextEncoder().encode(b) : b;
    if (ab.length !== bb.length) return false;
    const len = ab.length;
    for (let i = 0; i < len; i++) {
      if (ab[i] !== bb[i]) return false;
    }
    return true;
  },
  concat(a: Uint8Array, b: Uint8Array): Uint8Array {
    const out = new Uint8Array(a.length + b.length);
    out.set(a, 0);
    out.set(b, a.length);
    return out;
  }
};

export class Sha256 {
  private chunks: Uint8Array[] = [];
  private totalLen = 0;

  constructor() {}

  update(data: Uint8Array): void {
    this.chunks.push(data);
    this.totalLen += data.length;
  }

  digest(): Uint8Array {
    const out = new Uint8Array(this.totalLen);
    let offset = 0;
    const chunksLen = this.chunks.length;
    for (let i = 0; i < chunksLen; i += 1) {
      const chunk = this.chunks[i];
      if (chunk !== undefined) {
        out.set(chunk, offset);
        offset += chunk.length;
      }
    }
    return boringSha256(out);
  }

  static make(data: Uint8Array): Uint8Array {
    return boringSha256(data);
  }
}

interface _NodeFsLike {
  readFileSync(p: string): Uint8Array;
  readFileSync(p: string, enc: string): string;
  writeFileSync(p: string, data: string, enc: string): void;
  readdirSync(p: string): string[];
  existsSync(p: string): boolean;
  mkdirSync(p: string, opts: { recursive: boolean }): void;
  statSync(p: string): { isDirectory(): boolean };
  lstatSync(p: string): { isDirectory(): boolean };
  appendFileSync(p: string, data: string, enc: string): void;
  unlinkSync(p: string): void;
  renameSync(oldPath: string, newPath: string): void;
  rmSync(p: string, opts: { recursive: boolean }): void;
}

function _getNodeFs(): _NodeFsLike {
  const g = globalThis as { process?: { getBuiltinModule?: (m: string) => unknown } };
  const mod = g.process?.getBuiltinModule?.("node:fs");
  if (mod === undefined || mod === null) {
    throw new Error("node:fs is not available in this runtime");
  }
  return mod as _NodeFsLike;
}

type _FsErr = {
  readonly tag: "NotFound" | "NotDirectory" | "PermissionDenied" | "AlreadyExists" | "InvalidInput" | "IsDirectory" | "Other";
  readonly operation: string;
  readonly path: string;
  readonly nativeDetail: string;
};

function _fsErr(operation: string, path: string, ex: unknown): _FsErr {
  const code = (ex as { code?: string } | null)?.code;
  const tag =
    code === "ENOENT" ? "NotFound" :
    code === "ENOTDIR" ? "NotDirectory" :
    code === "EACCES" || code === "EPERM" ? "PermissionDenied" :
    code === "EEXIST" ? "AlreadyExists" :
    code === "EINVAL" || code === "ENAMETOOLONG" ? "InvalidInput" :
    code === "EISDIR" ? "IsDirectory" :
    "Other";
  return { tag, operation, path, nativeDetail: String(ex) };
}

export const Fs = {
  read(path: string | { toString(): string }): BoringResult<Uint8Array, _FsErr> {
    const p = typeof path === "string" ? path : path.toString();
    try {
      const buf = _getNodeFs().readFileSync(p);
      return { ok: true, value: new Uint8Array(buf) };
    } catch (ex) {
      return { ok: false, error: _fsErr("read", p, ex) };
    }
  },
  readText(path: string): BoringResult<string, _FsErr> {
    try {
      return { ok: true, value: _getNodeFs().readFileSync(path, "utf8") };
    } catch (ex) {
      return { ok: false, error: _fsErr("readText", path, ex) };
    }
  },
  writeText(path: string, content: string): BoringResult<boolean, _FsErr> {
    try {
      _getNodeFs().writeFileSync(path, content, "utf8");
      return { ok: true, value: true };
    } catch (ex) {
      return { ok: false, error: _fsErr("writeText", path, ex) };
    }
  },
  readDir(path: string): BoringResult<string[], _FsErr> {
    try {
      return { ok: true, value: _getNodeFs().readdirSync(path) };
    } catch (ex) {
      return { ok: false, error: _fsErr("readDir", path, ex) };
    }
  },
  exists(path: string): boolean {
    return _getNodeFs().existsSync(path);
  },
  makeDirs(path: string): BoringResult<boolean, _FsErr> {
    try {
      _getNodeFs().mkdirSync(path, { recursive: true });
      return { ok: true, value: true };
    } catch (ex) {
      return { ok: false, error: _fsErr("makeDirs", path, ex) };
    }
  },
  isDirectory(path: string): boolean {
    try {
      return _getNodeFs().statSync(path).isDirectory();
    } catch {
      return false;
    }
  },
  appendText(path: string, content: string): BoringResult<boolean, _FsErr> {
    try {
      _getNodeFs().appendFileSync(path, content, "utf8");
      return { ok: true, value: true };
    } catch (ex) {
      return { ok: false, error: _fsErr("appendText", path, ex) };
    }
  },
  deleteFile(path: string): BoringResult<boolean, _FsErr> {
    try {
      _getNodeFs().unlinkSync(path);
      return { ok: true, value: true };
    } catch (ex) {
      return { ok: false, error: _fsErr("deleteFile", path, ex) };
    }
  },
  rename(oldPath: string, newPath: string): BoringResult<boolean, _FsErr> {
    try {
      _getNodeFs().renameSync(oldPath, newPath);
      return { ok: true, value: true };
    } catch (ex) {
      return { ok: false, error: _fsErr("rename", oldPath, ex) };
    }
  },
  deleteTree(path: string): BoringResult<boolean, _FsErr> {
    let st: { isDirectory(): boolean };
    try {
      st = _getNodeFs().lstatSync(path);
    } catch (ex) {
      return { ok: false, error: _fsErr("deleteTree", path, ex) };
    }
    if (!st.isDirectory()) {
      return { ok: false, error: { tag: "NotDirectory", operation: "deleteTree", path, nativeDetail: "ENOTDIR" } };
    }
    try {
      _getNodeFs().rmSync(path, { recursive: true });
      return { ok: true, value: true };
    } catch (ex) {
      return { ok: false, error: _fsErr("deleteTree", path, ex) };
    }
  }
};
export type Fs = typeof Fs;

export const Env = {
  get(key: string): string | null {
    const g = globalThis as { process?: { env?: Record<string, string | undefined> } };
    if (g.process?.env !== undefined) {
      const val = g.process.env[key];
      return val === undefined ? null : val;
    }
    if (typeof localStorage !== "undefined") {
      return localStorage.getItem(key) ?? null;
    }
    return null;
  },
  set(key: string, value: string): void {
    const g = globalThis as { process?: { env?: Record<string, string | undefined> } };
    if (g.process?.env !== undefined) {
      g.process.env[key] = value;
    } else if (typeof localStorage !== "undefined") {
      localStorage.setItem(key, value);
    }
  },
  remove(key: string): void {
    const g = globalThis as { process?: { env?: Record<string, string | undefined> } };
    if (g.process?.env !== undefined) {
      delete g.process.env[key];
    } else if (typeof localStorage !== "undefined") {
      localStorage.removeItem(key);
    }
  }
};

export const Process = {
  args(): string[] {
    return boringArgs();
  },
  cwd(): string {
    const g = globalThis as { process?: { cwd?: () => string } };
    return typeof g.process?.cwd === "function" ? g.process.cwd() : "";
  },
  platform(): string {
    const g = globalThis as { process?: { platform?: string } };
    const p = g.process?.platform;
    return p === "win32" ? "windows" : (p ?? "linux");
  },
  run(
    command: string,
    args: string[],
    cwd: string,
    env: Array<{ name: string; value: string }>
  ): { code: number; stdout: string; stderr: string } {
    const g = globalThis as { process?: { getBuiltinModule?: (m: string) => unknown; env?: Record<string, string | undefined> } };
    const cp = g.process?.getBuiltinModule?.("node:child_process") as {
      spawnSync?: (cmd: string, args: string[], opts: { cwd?: string; env?: Record<string, string | undefined>; encoding: string }) => { status: number | null; stdout: string | null; stderr: string | null };
    } | undefined;
    if (cp?.spawnSync === undefined) {
      throw new Error("node:child_process is not available in this runtime");
    }
    const merged: Record<string, string | undefined> = { ...(g.process?.env ?? {}) };
    const len = env.length;
    for (let i = 0; i < len; i += 1) {
      const entry = env[i];
      if (entry !== undefined) {
        merged[entry.name] = entry.value;
      }
    }
    const res = cp.spawnSync(command, args, { cwd: cwd === "" ? undefined : cwd, env: merged, encoding: "utf8" });
    return {
      code: res.status ?? -1,
      stdout: res.stdout ?? "",
      stderr: res.stderr ?? ""
    };
  },
  exit(code: number): never {
    return boringExit(code);
  }
};

export const Lambda = {
  array<T>(it: Iterable<T>): T[] {
    return Array.from(it);
  },
  count<T>(it: Iterable<T>, pred?: (item: T) => boolean): number {
    let n = 0;
    const iter = it[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      if (pred === undefined || pred(step.value)) n += 1;
      step = iter.next();
    }
    return n;
  },
  exists<T>(it: Iterable<T>, pred: (item: T) => boolean): boolean {
    const iter = it[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      if (pred(step.value)) return true;
      step = iter.next();
    }
    return false;
  },
  foreach<T>(it: Iterable<T>, pred: (item: T) => boolean): boolean {
    const iter = it[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      if (!pred(step.value)) return false;
      step = iter.next();
    }
    return true;
  },
  has<T>(it: Iterable<T>, value: T): boolean {
    const iter = it[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      if (step.value === value) return true;
      step = iter.next();
    }
    return false;
  },
  filter<T>(it: Iterable<T>, pred: (item: T) => boolean): T[] {
    const out: T[] = [];
    const iter = it[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      const item = step.value;
      if (pred(item)) out.push(item);
      step = iter.next();
    }
    return out;
  },
  map<T, R>(it: Iterable<T>, fn: (item: T) => R): R[] {
    const out: R[] = [];
    const iter = it[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      out.push(fn(step.value));
      step = iter.next();
    }
    return out;
  },
  iter<T>(it: Iterable<T>, fn: (item: T) => void): void {
    const iter = it[Symbol.iterator]();
    let step = iter.next();
    while (!step.done) {
      fn(step.value);
      step = iter.next();
    }
  }
};

export function withoutDirectory(path: string): string {
  const slash = path.lastIndexOf("/");
  const backslash = path.lastIndexOf("\\\\");
  const idx = slash > backslash ? slash : backslash;
  return idx >= 0 ? path.slice(idx + 1) : path;
}

export function boringArgs(): string[] {
  const g = globalThis as { process?: { argv?: string[] } };
  const argv = g.process?.argv;
  return Array.isArray(argv) ? argv.slice(2) : [];
}

export function boringExit(code: number): never {
  const g = globalThis as { process?: { exit?: (c: number) => never } };
  if (typeof g.process?.exit === "function") {
    g.process.exit(code);
  }
  throw new Error("exit " + String(code));
}

export function boringPathNormalize(p: string): string {
  const isAbs = p.startsWith("/");
  const parts = p.split("/");
  const out: string[] = [];
  const len = parts.length;
  for (let i = 0; i < len; i += 1) {
    const seg = parts[i] as string;
    if (seg === "" || seg === ".") continue;
    if (seg === "..") {
      if (out.length > 0 && out[out.length - 1] !== "..") {
        out.pop();
      } else if (!isAbs) {
        out.push("..");
      }
    } else {
      out.push(seg);
    }
  }
  const joined = out.join("/");
  return isAbs ? "/" + joined : (joined === "" ? "." : joined);
}

export function boringPathDirname(p: string): string {
  const idx = p.lastIndexOf("/");
  if (idx < 0) return ".";
  if (idx === 0) return "/";
  return p.slice(0, idx);
}

export function boringPathJoin(...parts: string[]): string {
  const nonEmpty: string[] = [];
  const len = parts.length;
  for (let i = 0; i < len; i += 1) {
    const seg = parts[i] as string;
    if (seg.length > 0) nonEmpty.push(seg);
  }
  return boringPathNormalize(nonEmpty.join("/"));
}

export function boringCharCodeAt(s: string, index: number): number | null {
  const c = s.charCodeAt(index);
  return Number.isNaN(c) ? null : c;
}

export interface ProcessEnv {
  readonly name: string;
  readonly value: string;
}

export interface ProcessResult {
  readonly code: number;
  readonly stdout: string;
  readonly stderr: string;
}

export const UStringPlatform = {
  end(s: string): number {
    return s.length;
  },
  codeAt(s: string, cursor: number): number {
    return s.codePointAt(cursor) ?? 0;
  },
  advance(s: string, cursor: number): number {
    const cp = s.codePointAt(cursor) ?? 0;
    return cp > 0xffff ? cursor + 2 : cursor + 1;
  },
  substringBetween(s: string, startCursor: number, stopCursor: number): string {
    return s.slice(startCursor, stopCursor);
  },
  fromCodePoint(code: number): string {
    return String.fromCodePoint(code);
  }
};

export const TestPlatform = {
  raise(canonical: string): never {
    throw new Error(canonical);
  },
  currentTestId(): string {
    return "";
  },
  intToString(v: number): string {
    return String(v | 0);
  },
  floatToString(v: number): string {
    return String(v);
  }
};

export function boringCreateEnum<T>(enumObj: Record<string, T>, name: string): T | null {
  return Object.prototype.hasOwnProperty.call(enumObj, name) ? (enumObj[name] ?? null) : null;
}

export function compareSortedKeys(a: unknown, b: unknown): number {
  if (typeof a === "number" && typeof b === "number") {
    return compareSortedInts(a, b);
  }
  if (typeof a === "string" && typeof b === "string") {
    return compareSortedStrings(a, b);
  }
  return compareSortedStrings(canonicalDictKey(a), canonicalDictKey(b));
}

';

    /**
        Pure JavaScript FIPS 180-4 SHA-256 implementation emitted into
        runtime.ts on demand when haxe.crypto.Sha256.make is referenced.
        Uses typed arrays with hoisted loop bounds and zero Node imports
        so browser bundles and strict TypeScript without @types/node work.
    **/
    public static final SHA256_SOURCE = '
const SHA256_K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
]);
const SHA256_W = new Uint32Array(64);
const SHA256_TAIL = new Uint8Array(64);

function sha256Compress(
  state: Uint32Array,
  block: Uint8Array,
  offset: number
): void {
  const w = SHA256_W;
  const k = SHA256_K;
  for (let i = 0; i < 16; i += 1) {
    const j = offset + (i << 2);
    w[i] =
      (((block[j] as number) << 24) |
        ((block[j + 1] as number) << 16) |
        ((block[j + 2] as number) << 8) |
        (block[j + 3] as number)) >>>
      0;
  }
  for (let i = 16; i < 64; i += 1) {
    const v15 = w[i - 15] as number;
    const v2 = w[i - 2] as number;
    const s0 = ((v15 >>> 7) | (v15 << 25)) ^ ((v15 >>> 18) | (v15 << 14)) ^ (v15 >>> 3);
    const s1 = ((v2 >>> 17) | (v2 << 15)) ^ ((v2 >>> 19) | (v2 << 13)) ^ (v2 >>> 10);
    w[i] = ((w[i - 16] as number) + s0 + (w[i - 7] as number) + s1) | 0;
  }
  let a = state[0] as number;
  let b = state[1] as number;
  let c = state[2] as number;
  let d = state[3] as number;
  let e = state[4] as number;
  let f = state[5] as number;
  let g = state[6] as number;
  let h = state[7] as number;
  for (let i = 0; i < 64; i += 1) {
    const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
    const ch = (e & f) ^ (~e & g);
    const temp1 = (h + S1 + ch + (k[i] as number) + (w[i] as number)) | 0;
    const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
    const maj = (a & b) ^ (a & c) ^ (b & c);
    const temp2 = (S0 + maj) | 0;
    h = g;
    g = f;
    f = e;
    e = (d + temp1) | 0;
    d = c;
    c = b;
    b = a;
    a = (temp1 + temp2) | 0;
  }
  state[0] = ((state[0] as number) + a) | 0;
  state[1] = ((state[1] as number) + b) | 0;
  state[2] = ((state[2] as number) + c) | 0;
  state[3] = ((state[3] as number) + d) | 0;
  state[4] = ((state[4] as number) + e) | 0;
  state[5] = ((state[5] as number) + f) | 0;
  state[6] = ((state[6] as number) + g) | 0;
  state[7] = ((state[7] as number) + h) | 0;
}

export function boringSha256(data: Uint8Array): Uint8Array {
  const state = new Uint32Array(8);
  state[0] = 0x6a09e667;
  state[1] = 0xbb67ae85;
  state[2] = 0x3c6ef372;
  state[3] = 0xa54ff53a;
  state[4] = 0x510e527f;
  state[5] = 0x9b05688c;
  state[6] = 0x1f83d9ab;
  state[7] = 0x5be0cd19;

  const totalLen = data.length;
  let offset = 0;
  while (offset + 64 <= totalLen) {
    sha256Compress(state, data, offset);
    offset += 64;
  }

  const tail = SHA256_TAIL;
  const rem = totalLen - offset;
  for (let i = 0; i < rem; i += 1) {
    tail[i] = data[offset + i] as number;
  }
  tail[rem] = 0x80;
  if (rem > 55) {
    for (let i = rem + 1; i < 64; i += 1) {
      tail[i] = 0;
    }
    sha256Compress(state, tail, 0);
    for (let i = 0; i < 56; i += 1) {
      tail[i] = 0;
    }
  } else {
    for (let i = rem + 1; i < 56; i += 1) {
      tail[i] = 0;
    }
  }

  const bitLenHi = Math.floor(totalLen / 0x20000000);
  const bitLenLo = (totalLen << 3) >>> 0;
  tail[56] = (bitLenHi >>> 24) & 0xff;
  tail[57] = (bitLenHi >>> 16) & 0xff;
  tail[58] = (bitLenHi >>> 8) & 0xff;
  tail[59] = bitLenHi & 0xff;
  tail[60] = (bitLenLo >>> 24) & 0xff;
  tail[61] = (bitLenLo >>> 16) & 0xff;
  tail[62] = (bitLenLo >>> 8) & 0xff;
  tail[63] = bitLenLo & 0xff;
  sha256Compress(state, tail, 0);

  const out = new Uint8Array(32);
  for (let i = 0; i < 8; i += 1) {
    const word = state[i] as number;
    const j = i << 2;
    out[j] = (word >>> 24) & 0xff;
    out[j + 1] = (word >>> 16) & 0xff;
    out[j + 2] = (word >>> 8) & 0xff;
    out[j + 3] = word & 0xff;
  }
  return out;
}
';

    /**
        Fallback implementations of the sorted keyed table classes emitted
        into runtime.ts only when runtime.SortedTable is not already bundled
        as a resident module in the program.
    **/
    public static final SORTED_TABLE_SOURCE = '
export class SortedMapTable<K, V> {
  readonly keys: K[];
  readonly values: V[];
  readonly compare: SortedTableCompare<K>;

  constructor(keys: K[], values: V[], compare: SortedTableCompare<K> = compareSortedKeys) {
    this.keys = keys;
    this.values = values;
    this.compare = compare;
  }

  public get(key: K): V | null {
    const index = this.locate(key);
    if (index < 0) return null;
    const val = this.values[index];
    return val === undefined ? null : val;
  }

  public has(key: K): boolean {
    return this.locate(key) >= 0;
  }

  public size(): number {
    return this.keys.length;
  }

  public keyAt(index: number): K {
    return this.keys[index] as K;
  }

  public valueAt(index: number): V {
    return this.values[index] as V;
  }

  public contentEquals(other: SortedMapTable<K, V>): boolean {
    const len = this.keys.length;
    if (len !== other.size()) return false;
    for (let i = 0; i < len; i += 1) {
      if (this.keyAt(i) !== other.keyAt(i) || this.valueAt(i) !== other.valueAt(i)) {
        return false;
      }
    }
    return true;
  }

  public toString(): string {
    const len = this.keys.length;
    let out = "{";
    for (let i = 0; i < len; i += 1) {
      if (i > 0) out += ", ";
      out += String(this.keys[i]) + "=" + String(this.values[i]);
    }
    return out + "}";
  }

  locate(key: K): number {
    const keys = this.keys;
    const cmp = this.compare;
    let low = 0;
    let high = keys.length;
    if (cmp === compareSortedInts) {
      const target = key as unknown as number;
      while (low < high) {
        const mid = (low + high) >> 1;
        const current = keys[mid] as unknown as number;
        if (current < target) {
          low = mid + 1;
        } else if (current > target) {
          high = mid;
        } else {
          return mid;
        }
      }
      return -1;
    }
    if (cmp === compareSortedStrings) {
      const target = key as unknown as string;
      while (low < high) {
        const mid = (low + high) >> 1;
        const current = keys[mid] as unknown as string;
        if (current < target) {
          low = mid + 1;
        } else if (current > target) {
          high = mid;
        } else {
          return mid;
        }
      }
      return -1;
    }
    while (low < high) {
      const mid = (low + high) >> 1;
      const order = cmp(keys[mid] as K, key);
      if (order < 0) {
        low = mid + 1;
      } else if (order > 0) {
        high = mid;
      } else {
        return mid;
      }
    }
    return -1;
  }
}

export class SortedMap<K, V> extends SortedMapTable<K, V> {
  constructor(keys: K[] = [], values: V[] = [], compare: SortedTableCompare<K> = compareSortedKeys) {
    super(keys, values, compare);
  }

  public set(key: K, value: V): void {
    let low = 0;
    let high = this.keys.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      const order = this.compare(this.keys[mid] as K, key);
      if (order < 0) {
        low = mid + 1;
      } else if (order > 0) {
        high = mid;
      } else {
        this.values[mid] = value;
        return;
      }
    }
    this.keys.splice(low, 0, key);
    this.values.splice(low, 0, value);
  }
}

function boringTrimAscii(s: string): string {
  let start = 0;
  let end = s.length;
  while (start < end) {
    const c = s.charCodeAt(start);
    if (c === 32 || c === 9 || c === 10 || c === 11 || c === 12 || c === 13) start += 1;
    else break;
  }
  while (end > start) {
    const c = s.charCodeAt(end - 1);
    if (c === 32 || c === 9 || c === 10 || c === 11 || c === 12 || c === 13) end -= 1;
    else break;
  }
  return s.slice(start, end);
}

export function boringParseInt(s: string, base?: number): number | null {
  const trimmed = boringTrimAscii(s);
  if (trimmed.length === 0) return null;
  let idx = 0;
  let sign = 1;
  const first = trimmed.charCodeAt(0);
  if (first === 45) { sign = -1; idx = 1; }
  else if (first === 43) { idx = 1; }
  if (idx >= trimmed.length) return null;
  const isHexPrefix = idx + 1 < trimmed.length && trimmed.charCodeAt(idx) === 48 && (trimmed.charCodeAt(idx + 1) === 120 || trimmed.charCodeAt(idx + 1) === 88);
  const effectiveBase = base !== undefined ? base : (isHexPrefix ? 16 : 10);
  if (isHexPrefix && effectiveBase === 16) idx += 2;
  if (idx >= trimmed.length) return null;
  let acc = 0;
  const len = trimmed.length;
  for (let i = idx; i < len; i += 1) {
    const c = trimmed.charCodeAt(i);
    let digit = -1;
    if (c >= 48 && c <= 57) digit = c - 48;
    else if (c >= 65 && c <= 70) digit = c - 55;
    else if (c >= 97 && c <= 102) digit = c - 87;
    if (digit < 0 || digit >= effectiveBase) return null;
    acc = acc * effectiveBase + digit;
  }
  const signed = sign < 0 ? -acc : acc;
  if (!Number.isSafeInteger(signed) || signed < -2147483648 || signed > 2147483647) return null;
  return signed | 0;
}

export function boringParseFloat(s: string): number {
  const trimmed = boringTrimAscii(s);
  if (trimmed.length === 0) return Number.NaN;
  if (!/^[+-]?(?:\\d+(?:\\.\\d*)?|\\.\\d+)(?:[eE][+-]?\\d+)?$/.test(trimmed)) return Number.NaN;
  const v = Number(trimmed);
  return Number.isFinite(v) ? v : Number.NaN;
}

export function compareStrings(a: string, b: string): number {
  return a < b ? -1 : a > b ? 1 : 0;
}

export function mapBuilder<K, V>(compare: SortedTableCompare<K> = compareSortedKeys): SortedMapTableBuilder<K, V> {
  return new SortedMapTableBuilder<K, V>([], [], compare);
}

export function setBuilder<K>(compare: SortedTableCompare<K> = compareSortedKeys): SortedSetTableBuilder<K> {
  return new SortedSetTableBuilder<K>([], compare);
}

export const SortedTable = {
  compareInts: compareSortedInts,
  compareStrings: compareSortedStrings,
  mapBuilder,
  setBuilder
};

export class SortedMapTableBuilder<K, V> {
  private static readonly EMPTY_INT = new SortedMapTable<number, unknown>([], [], compareSortedInts);
  private static readonly EMPTY_STR = new SortedMapTable<string, unknown>([], [], compareSortedStrings);
  private static readonly EMPTY_CACHE = new WeakMap<Function, SortedMapTable<unknown, unknown>>();

  public static empty<K, V>(compare: SortedTableCompare<K> = compareSortedKeys): SortedMapTable<K, V> {
    if (compare === (compareSortedInts as unknown as SortedTableCompare<K>)) {
      return SortedMapTableBuilder.EMPTY_INT as unknown as SortedMapTable<K, V>;
    }
    if (compare === (compareSortedStrings as unknown as SortedTableCompare<K>)) {
      return SortedMapTableBuilder.EMPTY_STR as unknown as SortedMapTable<K, V>;
    }
    const cached = SortedMapTableBuilder.EMPTY_CACHE.get(compare);
    if (cached !== undefined) {
      return cached as unknown as SortedMapTable<K, V>;
    }
    const created = new SortedMapTable<K, V>([], [], compare);
    SortedMapTableBuilder.EMPTY_CACHE.set(compare, created as unknown as SortedMapTable<unknown, unknown>);
    return created;
  }

  private readonly keys: K[];
  private readonly values: V[];
  private readonly compare: SortedTableCompare<K>;

  constructor(keys: K[] = [], values: V[] = [], compare: SortedTableCompare<K> = compareSortedKeys) {
    this.keys = keys;
    this.values = values;
    this.compare = compare;
  }

  public put(key: K, value: V): void {
    this.keys.push(key);
    this.values.push(value);
  }

  public get(key: K): V | null {
    let index = this.keys.length;
    while (index > 0) {
      index -= 1;
      if (this.compare(this.keys[index] as K, key) === 0) {
        const val = this.values[index];
        return val === undefined ? null : val;
      }
    }
    return null;
  }

  public build(): SortedMapTable<K, V> {
    const keys = this.keys;
    const values = this.values;
    const cmp = this.compare;
    const total = keys.length;
    if (total === 0) {
      return SortedMapTableBuilder.empty<K, V>(cmp);
    }
    if (total === 1) {
      return new SortedMapTable<K, V>([keys[0] as K], [values[0] as V], cmp);
    }
    if (total === 2) {
      const k0 = keys[0] as K;
      const k1 = keys[1] as K;
      const c = cmp(k0, k1);
      if (c < 0) return new SortedMapTable<K, V>([k0, k1], [values[0] as V, values[1] as V], cmp);
      if (c > 0) return new SortedMapTable<K, V>([k1, k0], [values[1] as V, values[0] as V], cmp);
      return new SortedMapTable<K, V>([k1], [values[1] as V], cmp);
    }
    let strictlySorted = true;
    if (cmp === compareSortedInts) {
      for (let i = 1; i < total; i += 1) {
        if ((keys[i - 1] as unknown as number) >= (keys[i] as unknown as number)) {
          strictlySorted = false;
          break;
        }
      }
    } else if (cmp === compareSortedStrings) {
      for (let i = 1; i < total; i += 1) {
        if ((keys[i - 1] as unknown as string) >= (keys[i] as unknown as string)) {
          strictlySorted = false;
          break;
        }
      }
    } else {
      for (let i = 1; i < total; i += 1) {
        if (cmp(keys[i - 1] as K, keys[i] as K) >= 0) {
          strictlySorted = false;
          break;
        }
      }
    }
    if (strictlySorted) {
      return new SortedMapTable<K, V>(keys.slice(), values.slice(), cmp);
    }
    let order = new Int32Array(total);
    let tmp = new Int32Array(total);
    for (let i = 0; i < total; i += 1) {
      order[i] = i;
    }
    let width = 1;
    while (width < total) {
      const step = width * 2;
      let start = 0;
      while (start < total) {
        const mid = start + width < total ? start + width : total;
        const end = start + step < total ? start + step : total;
        let left = start;
        let right = mid;
        let k = start;
        while (left < mid && right < end) {
          const leftIdx = order[left] as number;
          const rightIdx = order[right] as number;
          if (cmp(keys[leftIdx] as K, keys[rightIdx] as K) > 0) {
            tmp[k] = rightIdx;
            right += 1;
          } else {
            tmp[k] = leftIdx;
            left += 1;
          }
          k += 1;
        }
        while (left < mid) {
          tmp[k] = order[left] as number;
          left += 1;
          k += 1;
        }
        while (right < end) {
          tmp[k] = order[right] as number;
          right += 1;
          k += 1;
        }
        start += step;
      }
      const swap = order;
      order = tmp;
      tmp = swap;
      width = step;
    }
    const outKeys: K[] = [];
    const outValues: V[] = [];
    let i = 0;
    while (i < total) {
      let run = i;
      while (run + 1 < total && cmp(keys[order[run + 1] as number] as K, keys[order[i] as number] as K) === 0) {
        run += 1;
      }
      const chosen = order[run] as number;
      outKeys.push(keys[chosen] as K);
      outValues.push(values[chosen] as V);
      i = run + 1;
    }
    return new SortedMapTable<K, V>(outKeys, outValues, cmp);
  }
}

export class SortedSetTable<K> {
  readonly keys: K[];
  readonly compare: SortedTableCompare<K>;

  constructor(keys: K[], compare: SortedTableCompare<K> = compareSortedKeys) {
    this.keys = keys;
    this.compare = compare;
  }

  public has(key: K): boolean {
    return this.locate(key) >= 0;
  }

  public size(): number {
    return this.keys.length;
  }

  public at(index: number): K {
    return this.keys[index] as K;
  }

  public contentEquals(other: SortedSetTable<K>): boolean {
    const len = this.keys.length;
    if (len !== other.size()) return false;
    for (let i = 0; i < len; i += 1) {
      if (this.at(i) !== other.at(i)) {
        return false;
      }
    }
    return true;
  }

  public toString(): string {
    const len = this.keys.length;
    let out = "[";
    for (let i = 0; i < len; i += 1) {
      if (i > 0) out += ", ";
      out += String(this.keys[i]);
    }
    return out + "]";
  }

  locate(key: K): number {
    const keys = this.keys;
    const cmp = this.compare;
    let low = 0;
    let high = keys.length;
    if (cmp === compareSortedInts) {
      const target = key as unknown as number;
      while (low < high) {
        const mid = (low + high) >> 1;
        const current = keys[mid] as unknown as number;
        if (current < target) {
          low = mid + 1;
        } else if (current > target) {
          high = mid;
        } else {
          return mid;
        }
      }
      return -1;
    }
    if (cmp === compareSortedStrings) {
      const target = key as unknown as string;
      while (low < high) {
        const mid = (low + high) >> 1;
        const current = keys[mid] as unknown as string;
        if (current < target) {
          low = mid + 1;
        } else if (current > target) {
          high = mid;
        } else {
          return mid;
        }
      }
      return -1;
    }
    while (low < high) {
      const mid = (low + high) >> 1;
      const order = cmp(keys[mid] as K, key);
      if (order < 0) {
        low = mid + 1;
      } else if (order > 0) {
        high = mid;
      } else {
        return mid;
      }
    }
    return -1;
  }
}

export class SortedSetTableBuilder<K> {
  private static readonly EMPTY_INT = new SortedSetTable<number>([], compareSortedInts);
  private static readonly EMPTY_STR = new SortedSetTable<string>([], compareSortedStrings);
  private static readonly EMPTY_CACHE = new WeakMap<Function, SortedSetTable<unknown>>();

  public static empty<K>(compare: SortedTableCompare<K> = compareSortedKeys): SortedSetTable<K> {
    if (compare === (compareSortedInts as unknown as SortedTableCompare<K>)) {
      return SortedSetTableBuilder.EMPTY_INT as unknown as SortedSetTable<K>;
    }
    if (compare === (compareSortedStrings as unknown as SortedTableCompare<K>)) {
      return SortedSetTableBuilder.EMPTY_STR as unknown as SortedSetTable<K>;
    }
    const cached = SortedSetTableBuilder.EMPTY_CACHE.get(compare);
    if (cached !== undefined) {
      return cached as unknown as SortedSetTable<K>;
    }
    const created = new SortedSetTable<K>([], compare);
    SortedSetTableBuilder.EMPTY_CACHE.set(compare, created as unknown as SortedSetTable<unknown>);
    return created;
  }

  private readonly keys: K[];
  private readonly compare: SortedTableCompare<K>;

  constructor(keys: K[] = [], compare: SortedTableCompare<K> = compareSortedKeys) {
    this.keys = keys;
    this.compare = compare;
  }

  public put(key: K): void {
    this.keys.push(key);
  }

  public build(): SortedSetTable<K> {
    const keys = this.keys;
    const cmp = this.compare;
    const total = keys.length;
    if (total === 0) {
      return SortedSetTableBuilder.empty<K>(cmp);
    }
    if (total === 1) {
      return new SortedSetTable<K>([keys[0] as K], cmp);
    }
    if (total === 2) {
      const k0 = keys[0] as K;
      const k1 = keys[1] as K;
      const c = cmp(k0, k1);
      if (c < 0) return new SortedSetTable<K>([k0, k1], cmp);
      if (c > 0) return new SortedSetTable<K>([k1, k0], cmp);
      return new SortedSetTable<K>([k1], cmp);
    }
    let strictlySorted = true;
    if (cmp === compareSortedInts) {
      for (let i = 1; i < total; i += 1) {
        if ((keys[i - 1] as unknown as number) >= (keys[i] as unknown as number)) {
          strictlySorted = false;
          break;
        }
      }
    } else if (cmp === compareSortedStrings) {
      for (let i = 1; i < total; i += 1) {
        if ((keys[i - 1] as unknown as string) >= (keys[i] as unknown as string)) {
          strictlySorted = false;
          break;
        }
      }
    } else {
      for (let i = 1; i < total; i += 1) {
        if (cmp(keys[i - 1] as K, keys[i] as K) >= 0) {
          strictlySorted = false;
          break;
        }
      }
    }
    if (strictlySorted) {
      return new SortedSetTable<K>(keys.slice(), cmp);
    }
    let order = new Int32Array(total);
    let tmp = new Int32Array(total);
    for (let i = 0; i < total; i += 1) {
      order[i] = i;
    }
    let width = 1;
    while (width < total) {
      const step = width * 2;
      let start = 0;
      while (start < total) {
        const mid = start + width < total ? start + width : total;
        const end = start + step < total ? start + step : total;
        let left = start;
        let right = mid;
        let k = start;
        while (left < mid && right < end) {
          const leftIdx = order[left] as number;
          const rightIdx = order[right] as number;
          if (cmp(keys[leftIdx] as K, keys[rightIdx] as K) > 0) {
            tmp[k] = rightIdx;
            right += 1;
          } else {
            tmp[k] = leftIdx;
            left += 1;
          }
          k += 1;
        }
        while (left < mid) {
          tmp[k] = order[left] as number;
          left += 1;
          k += 1;
        }
        while (right < end) {
          tmp[k] = order[right] as number;
          right += 1;
          k += 1;
        }
        start += step;
      }
      const swap = order;
      order = tmp;
      tmp = swap;
      width = step;
    }
    const outKeys: K[] = [];
    let i = 0;
    while (i < total) {
      let run = i;
      while (run + 1 < total && cmp(keys[order[run + 1] as number] as K, keys[order[i] as number] as K) === 0) {
        run += 1;
      }
      const chosen = order[run] as number;
      outKeys.push(keys[chosen] as K);
      i = run + 1;
    }
    return new SortedSetTable<K>(outKeys, cmp);
  }
}
';

    /**
        Source of the test entry emitted beside the runtime module. It
        holds the test result writer, the only runtime member that needs
        the host file system; the general entry above stays free of node
        imports so a browser can load it.
    **/
    public static final TEST_SOURCE = 'export type TestBody = () => void;

export function readUnit(text: string, index: number): number | null {
  const c = text.charCodeAt(index);
  return Number.isNaN(c) ? null : c;
}

export class Test {
  private static currentTestId: string | null = null;

  // Host edges of the test entry (P6): the runner state, the raise of
  // this language, the reflection-based formatting of aggregates, and
  // the result-file edge. Assertion checks and scalar formatting live
  // in TestCore, appended after this class in this same file.
  static currentTestIdState(): string {
    return Test.currentTestId ?? "";
  }

  // The wall-clock budget of one test in milliseconds. The native bun
  // timer runs above this value (runnerTimeoutBudgetMs), so a body that
  // overruns raises inside the entry and reaches the results file with
  // the verdict the runner shows.
  private static timeoutBudgetMs(): number {
    const g = globalThis as { process?: { env?: Record<string, string | undefined> } };
    const raw = g.process?.env ? g.process.env["BORING_TEST_TIMEOUT_MS"] : null;
    const parsed = raw ? Number(raw) : Number.NaN;
    return Number.isFinite(parsed) && parsed > 0 ? parsed : 5000;
  }

  // The budget the native runner receives. The margin keeps the entry
  // strictest: a body that overruns the budget raises before the runner
  // timer can fire, and a body inside the budget leaves the runner timer
  // untouched.
  static runnerTimeoutBudgetMs(): number {
    return Test.timeoutBudgetMs() + 1000;
  }

  // A test this target excludes (feature spec 19): the entry does not
  // run the body and writes the not-applicable record instead, so the
  // id stays in the cross-target set.
  static recordNotApplicable(id: string, name: string): void {
    Test.recordResult(id, name, "not_applicable", null);
  }

  static run(id: string, name: string, body: TestBody): void {
    Test.currentTestId = id;
    const budgetMs = Test.timeoutBudgetMs();
    const startedAt = Date.now();
    try {
      body();
      if (Date.now() - startedAt >= budgetMs) {
        throw new Error("this test timed out after " + budgetMs + "ms");
      }
      Test.recordResult(id, name, "pass", null);
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : String(err);
      Test.recordResult(id, name, "fail", msg);
      throw err;
    } finally {
      Test.currentTestId = null;
    }
  }

  static ok(condition: boolean, message?: string | null): void {
    TestCore.ok(condition, message ?? "");
  }

  static equals<T>(expected: T, actual: T, message?: string | null): void {
    if (!Test.deepEquals(expected, actual)) {
      const canonical = TestCore.formatCanonicalMessage(
        Test.currentTestIdState(),
        message ?? "",
        Test.formatValue(expected),
        Test.formatValue(actual),
        true
      );
      throw new Error(canonical);
    }
  }

  static equalsFloat(expected: number, actual: number, tolerance: number, message?: string | null): void {
    TestCore.equalsFloatTolerance(expected, actual, tolerance, message ?? "");
  }

  static expectErr<T, E>(res: { readonly ok: true; readonly value: T } | { readonly ok: false; readonly error: E }, message?: string | null): E | null {
    if (!res.ok) {
      return res.error;
    }
    TestCore.fail(message !== undefined && message !== null && message !== "" ? message : "expected Err, got Ok");
    return null;
  }

  static fail(message: string): void {
    TestCore.fail(message);
  }

  private static formatValue(v: unknown): string {
    if (v === null) return "null";
    if (typeof v === "boolean") return TestCore.formatBool(v);
    if (typeof v === "number") return TestCore.formatFloat(v);
    if (typeof v === "string") {
      return String.fromCharCode(34) + TestCore.escapeJson(v) + String.fromCharCode(34);
    }
    if (v instanceof Uint8Array) {
      return TestCore.formatBytes(v);
    }
    if (Array.isArray(v)) {
      let out = "[";
      for (let i = 0, len = v.length; i < len; i += 1) {
        if (i > 0) out += ", ";
        out += Test.formatValue(v[i]);
      }
      return out + "]";
    }
    if (typeof v === "object") {
      const obj = v as Record<string, unknown>;
      const keys = Object.keys(obj);
      const tagKey = "tag" in obj && typeof obj["tag"] === "string"
        ? "tag"
        : ("kind" in obj && typeof obj["kind"] === "string" ? "kind" : null);
      if (tagKey !== null) {
        const tag = obj[tagKey] as string;
        const payloadKeys: string[] = [];
        for (let i = 0, len = keys.length; i < len; i += 1) {
          const k = keys[i];
          if (k !== undefined && k !== tagKey) payloadKeys.push(k);
        }
        if (payloadKeys.length === 0) {
          return tag;
        } else {
          let out = tag + "(";
          for (let i = 0, len = payloadKeys.length; i < len; i += 1) {
            if (i > 0) out += ", ";
            const pk = payloadKeys[i];
            out += Test.formatValue(pk !== undefined ? obj[pk] : undefined);
          }
          return out + ")";
        }
      }
      let out = "{";
      for (let i = 0, len = keys.length; i < len; i += 1) {
        if (i > 0) out += ", ";
        const k = keys[i];
        out += (k ?? "") + ": " + Test.formatValue(k !== undefined ? obj[k] : undefined);
      }
      return out + "}";
    }
    return String(v);
  }

  private static deepEquals(a: unknown, b: unknown): boolean {
    if (a === b) {
      if (typeof a === "number" && typeof b === "number") {
        if (Number.isNaN(a) || Number.isNaN(b)) return false;
      }
      return true;
    }
    if (typeof a === "number" && typeof b === "number") {
      if (Number.isNaN(a) || Number.isNaN(b)) return false;
      return a === b;
    }
    if (a === null || b === null || typeof a !== typeof b) return false;
    if (a instanceof Uint8Array && b instanceof Uint8Array) {
      if (a.length !== b.length) return false;
      for (let i = 0, len = a.length; i < len; i += 1) {
        if (a[i] !== b[i]) return false;
      }
      return true;
    }
    if (Array.isArray(a) && Array.isArray(b)) {
      if (a.length !== b.length) return false;
      for (let i = 0, len = a.length; i < len; i += 1) {
        if (!Test.deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    if (a instanceof Date || b instanceof Date) {
      if (!(a instanceof Date && b instanceof Date)) return false;
      return Object.is(a.getTime(), b.getTime());
    }
    if (a instanceof Map || b instanceof Map) {
      if (!(a instanceof Map && b instanceof Map)) return false;
      if (a.size !== b.size) return false;
      const iter = a.entries();
      let step = iter.next();
      while (!step.done) {
        const k = step.value[0];
        const v = step.value[1];
        if (!b.has(k)) return false;
        if (!Test.deepEquals(v, b.get(k))) return false;
        step = iter.next();
      }
      return true;
    }
    if (a instanceof Set || b instanceof Set) {
      if (!(a instanceof Set && b instanceof Set)) return false;
      if (a.size !== b.size) return false;
      const iter = a.values();
      let step = iter.next();
      while (!step.done) {
        if (!b.has(step.value)) return false;
        step = iter.next();
      }
      return true;
    }
    if (typeof a === "object" && typeof b === "object") {
      const oa = a as Record<string, unknown>;
      const ob = b as Record<string, unknown>;
      const ka = Object.keys(oa);
      const kb = Object.keys(ob);
      if (ka.length !== kb.length) return false;
      for (let i = 0, len = ka.length; i < len; i += 1) {
        const k = ka[i];
        if (k === undefined) continue;
        if (!Object.prototype.hasOwnProperty.call(ob, k)) return false;
        if (!Test.deepEquals(oa[k], ob[k])) return false;
      }
      return true;
    }
    return false;
  }

  private static recordResult(id: string, name: string, verdict: "pass" | "fail" | "not_applicable", message: string | null): void {
    const g = globalThis as { process?: { env?: Record<string, string | undefined>; getBuiltinModule?: (id: string) => any } };
    const envPath = g.process?.env ? g.process.env["BORING_TEST_RESULTS"] : null;
    const filePath = envPath && envPath.length > 0 ? envPath : "out/test-results/ts.jsonl";
    const jsonLine = verdict === "not_applicable"
      ? TestCore.notApplicableLine(id, name)
      : TestCore.resultLine(id, name, verdict === "fail", message ?? "");
    try {
      const fs = g.process?.getBuiltinModule?.("node:fs");
      const path = g.process?.getBuiltinModule?.("node:path");
      if (!fs || !path) return;
      const dir = path.dirname(filePath);
      if (!fs.existsSync(dir)) {
        fs.mkdirSync(dir, { recursive: true });
      }
      fs.appendFileSync(filePath, jsonLine);
    } catch (ex) {
      const code = (ex && typeof ex === "object" && "code" in ex) ? String((ex as { code?: unknown }).code ?? "") : "";
      if (code === "EACCES" || code === "EROFS" || code === "ENOENT" || code === "ERR_MODULE_NOT_FOUND") {
        return;
      }
      throw ex;
    }
  }
}
';

    public static final TEST_CORE_SOURCE = 'class TestCore {
  static ok(condition: boolean, message: string): void {
    if (!condition) {
      throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, "", "", false));
    }
  }

  static fail(message: string): void {
    throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, "", "", false));
  }

  static equalsBool(expected: boolean, actual: boolean, message: string): void {
    if (expected !== actual) {
      throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, TestCore.formatBool(expected), TestCore.formatBool(actual), true));
    }
  }

  static equalsInt(expected: number, actual: number, message: string): void {
    if (expected !== actual) {
      throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, TestCore.formatInt(expected), TestCore.formatInt(actual), true));
    }
  }

  static equalsFloat(expected: number, actual: number, message: string): void {
    if (expected !== actual) {
      throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, TestCore.formatFloat(expected), TestCore.formatFloat(actual), true));
    }
  }

  static equalsFloatTolerance(expected: number, actual: number, tolerance: number, message: string): void {
    if (expected !== expected || actual !== actual || tolerance !== tolerance || tolerance < 0.0) {
      throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, TestCore.formatFloat(expected), TestCore.formatFloat(actual), true));
    } else if (expected !== actual) {
      const diff = expected >= actual ? expected - actual : actual - expected;
      if (!(diff <= tolerance)) {
        throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, TestCore.formatFloat(expected), TestCore.formatFloat(actual), true));
      }
    }
  }

  static equalsString(expected: string, actual: string, message: string): void {
    if (expected !== actual) {
      throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, TestCore.formatString(expected), TestCore.formatString(actual), true));
    }
  }

  static reportFailure(message: string, expectedStr: string, actualStr: string): void {
    throw new Error(TestCore.formatCanonicalMessage(Test.currentTestIdState(), message, expectedStr, actualStr, true));
  }

  static formatBool(v: boolean): string {
    return v ? "true" : "false";
  }

  static formatInt(v: number): string {
    return String(v | 0);
  }

  static formatFloat(v: number): string {
    if (v !== v) return "NaN";
    if (v === Number.POSITIVE_INFINITY) return "Infinity";
    if (v === Number.NEGATIVE_INFINITY) return "-Infinity";
    if (v === 0) return "0";
    return String(v);
  }

  static formatString(v: string): string {
    return "\\"" + TestCore.escapeJson(v) + "\\"";
  }

  static formatBytes(b: Uint8Array): string {
    let out = "";
    const len = b.length;
    for (let i = 0; i < len; i += 1) {
      const value = b[i] ?? 0;
      out += TestCore.hexDigit((value >> 4) & 0xF);
      out += TestCore.hexDigit(value & 0xF);
    }
    return out;
  }

  static escapeJson(s: string): string {
    let out = "";
    const len = s.length;
    for (let i = 0; i < len; i += 1) {
      const code = s.charCodeAt(i);
      if (code === 0x22) out += "\\\\\\"";
      else if (code === 0x5C) out += "\\\\\\\\";
      else if (code === 0x0A) out += "\\\\n";
      else if (code === 0x0D) out += "\\\\r";
      else if (code === 0x09) out += "\\\\t";
      else if (code < 0x20) {
        out += "\\\\u" + TestCore.hexDigit((code >> 12) & 0xF) + TestCore.hexDigit((code >> 8) & 0xF) + TestCore.hexDigit((code >> 4) & 0xF) + TestCore.hexDigit(code & 0xF);
      } else {
        out += s.charAt(i);
      }
    }
    return out;
  }

  static formatCanonicalMessage(id: string, message: string, expectedStr: string, actualStr: string, isEquals: boolean): string {
    let out = "test failed: " + id;
    if (message !== "") {
      out += "\\n  message: " + message;
    }
    if (isEquals) {
      out += "\\n  expected: " + expectedStr;
      out += "\\n  actual:   " + actualStr;
    }
    return out;
  }

  static resultLine(id: string, name: string, failed: boolean, message: string): string {
    if (failed) {
      return "{\\"id\\":\\"" + TestCore.escapeJson(id) + "\\",\\"name\\":\\"" + TestCore.escapeJson(name) + "\\",\\"verdict\\":\\"fail\\",\\"message\\":\\"" + TestCore.escapeJson(message) + "\\"}\\n";
    }
    return "{\\"id\\":\\"" + TestCore.escapeJson(id) + "\\",\\"name\\":\\"" + TestCore.escapeJson(name) + "\\",\\"verdict\\":\\"pass\\"}\\n";
  }

  static notApplicableLine(id: string, name: string): string {
    return "{\\"id\\":\\"" + TestCore.escapeJson(id) + "\\",\\"name\\":\\"" + TestCore.escapeJson(name) + "\\",\\"verdict\\":\\"not_applicable\\"}\\n";
  }

  private static hexDigit(nibble: number): string {
    return String.fromCharCode(nibble < 10 ? 48 + nibble : 87 + nibble);
  }
}
';
}

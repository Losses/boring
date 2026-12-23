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

export function dictKey(k: any): any {
  if (k !== null && typeof k === "object") {
    return canonicalDictKey(k);
  }
  return k;
}

function canonicalDictKey(k: any): string {
  if (k === null || k === undefined) return "n";
  const kind: string = typeof k;
  if (kind === "string") return "s" + JSON.stringify(k);
  if (kind === "number") return "i" + formatFloatRuntime(k);
  if (kind === "boolean") return "b" + (k ? "1" : "0");
  if (kind !== "object") return "n";
  // Indexed loops with hoisted bounds throughout: the loop-structure guard
  // (tests/ts/loop-structure.test.ts) forbids functional iteration, for-of
  // heads and a property read in a loop condition, and this runtime is
  // emitted verbatim into every TypeScript tree.
  if (k instanceof Map) {
    const entries: string[] = [];
    const pairs: any[] = Array.from(k);
    const pairCount: number = pairs.length;
    for (let index = 0; index < pairCount; index++) {
      entries.push(canonicalDictKey(pairs[index][0]) + "=" + canonicalDictKey(pairs[index][1]));
    }
    entries.sort();
    return "m{" + entries.join(",") + "}";
  }
  if (Array.isArray(k)) {
    const items: string[] = [];
    const itemCount: number = k.length;
    for (let index = 0; index < itemCount; index++) {
      items.push(canonicalDictKey(k[index]));
    }
    return "a[" + items.join(",") + "]";
  }
  if (k instanceof Uint8Array) {
    const items: string[] = [];
    const unitCount: number = k.length;
    for (let index = 0; index < unitCount; index++) {
      items.push(String(k[index]));
    }
    return "u[" + items.join(",") + "]";
  }
  if (typeof SortedMapTable !== "undefined" && k instanceof SortedMapTable) {
    const entries: string[] = [];
    const mapSize: number = k.size();
    for (let index = 0; index < mapSize; index++) {
      entries.push(canonicalDictKey(k.keyAt(index)) + "=" + canonicalDictKey(k.valueAt(index)));
    }
    return "sm{" + entries.join(",") + "}";
  }
  if (typeof SortedSetTable !== "undefined" && k instanceof SortedSetTable) {
    const items: string[] = [];
    const setSize: number = k.size();
    for (let index = 0; index < setSize; index++) {
      items.push(canonicalDictKey(k.at(index)));
    }
    return "ss[" + items.join(",") + "]";
  }
  const fieldNames: string[] = Object.keys(k).sort();
  const fields: string[] = [];
  const fieldCount: number = fieldNames.length;
  for (let index = 0; index < fieldCount; index++) {
    const name: string = fieldNames[index] as string;
    const value: any = k[name];
    if (typeof value === "function") continue;
    fields.push(JSON.stringify(name) + ":" + canonicalDictKey(value));
  }
  return "o{" + fields.join(",") + "}";
}

let __boringCaptureStack = false;

export function setBoringCaptureStack(enabled: boolean): void {
  __boringCaptureStack = enabled;
}

export function getBoringCaptureStack(): boolean {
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
  const lenA = a.length;
  const lenB = b.length;
  const limit = lenA < lenB ? lenA : lenB;
  for (let i = 0; i < limit; i += 1) {
    const unitA = a.charCodeAt(i);
    const unitB = b.charCodeAt(i);
    if (unitA < unitB) return -1;
    if (unitA > unitB) return 1;
  }
  if (lenA < lenB) return -1;
  if (lenA > lenB) return 1;
  return 0;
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
        Fallback implementations of the sorted keyed table classes emitted
        into runtime.ts only when runtime.SortedTable is not already bundled
        as a resident module in the program.
    **/
    public static final SORTED_TABLE_SOURCE = '
export class SortedMapTable<K, V> {
  private readonly keys: K[];
  private readonly values: V[];
  private readonly compare: SortedTableCompare<K>;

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

  private locate(key: K): number {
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
        return mid;
      }
    }
    return -1;
  }
}

export class SortedMapTableBuilder<K, V> {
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
    const total = this.keys.length;
    const order: number[] = [];
    const tmp: number[] = [];
    for (let i = 0; i < total; i += 1) {
      order.push(i);
      tmp.push(0);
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
          if (this.compare(this.keys[leftIdx] as K, this.keys[rightIdx] as K) > 0) {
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
        for (let m = start; m < end; m += 1) {
          order[m] = tmp[m] as number;
        }
        start += step;
      }
      width = step;
    }
    const outKeys: K[] = [];
    const outValues: V[] = [];
    let i = 0;
    while (i < total) {
      let run = i;
      while (run + 1 < total && this.compare(this.keys[order[run + 1] as number] as K, this.keys[order[i] as number] as K) === 0) {
        run += 1;
      }
      const chosen = order[run] as number;
      outKeys.push(this.keys[chosen] as K);
      outValues.push(this.values[chosen] as V);
      i = run + 1;
    }
    return new SortedMapTable<K, V>(outKeys, outValues, this.compare);
  }
}

export class SortedSetTable<K> {
  private readonly keys: K[];
  private readonly compare: SortedTableCompare<K>;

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

  private locate(key: K): number {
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
        return mid;
      }
    }
    return -1;
  }
}

export class SortedSetTableBuilder<K> {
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
    const total = this.keys.length;
    const order: number[] = [];
    const tmp: number[] = [];
    for (let i = 0; i < total; i += 1) {
      order.push(i);
      tmp.push(0);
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
          if (this.compare(this.keys[leftIdx] as K, this.keys[rightIdx] as K) > 0) {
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
        for (let m = start; m < end; m += 1) {
          order[m] = tmp[m] as number;
        }
        start += step;
      }
      width = step;
    }
    const outKeys: K[] = [];
    let i = 0;
    while (i < total) {
      let run = i;
      while (run + 1 < total && this.compare(this.keys[order[run + 1] as number] as K, this.keys[order[i] as number] as K) === 0) {
        run += 1;
      }
      const chosen = order[run] as number;
      outKeys.push(this.keys[chosen] as K);
      i = run + 1;
    }
    return new SortedSetTable<K>(outKeys, this.compare);
  }
}
';

    /**
        Source of the test entry emitted beside the runtime module. It
        holds the test result writer, the only runtime member that needs
        the host file system; the general entry above stays free of node
        imports so a browser can load it.
    **/
    public static final TEST_SOURCE = 'import * as fs from "node:fs";
import * as path from "node:path";

export type TestBody = () => void;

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
    const raw = typeof process !== "undefined" && process.env ? process.env["BORING_TEST_TIMEOUT_MS"] : null;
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
      if ("kind" in obj && typeof obj["kind"] === "string") {
        const kind = obj["kind"] as string;
        const payloadKeys: string[] = [];
        for (let i = 0, len = keys.length; i < len; i += 1) {
          const k = keys[i];
          if (k !== undefined && k !== "kind") payloadKeys.push(k);
        }
        if (payloadKeys.length === 0) {
          return kind;
        } else {
          let out = kind + "(";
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
    const envPath = typeof process !== "undefined" && process.env ? process.env["BORING_TEST_RESULTS"] : null;
    const filePath = envPath && envPath.length > 0 ? envPath : "out/test-results/ts.jsonl";
    const jsonLine = verdict === "not_applicable"
      ? TestCore.notApplicableLine(id, name)
      : TestCore.resultLine(id, name, verdict === "fail", message ?? "");
    try {
      const dir = path.dirname(filePath);
      if (!fs.existsSync(dir)) {
        fs.mkdirSync(dir, { recursive: true });
      }
      fs.appendFileSync(filePath, jsonLine);
    } catch {
      // Ignore if filesystem is unavailable in sandbox
    }
  }
}
';
}

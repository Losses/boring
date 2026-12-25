import * as fs from "node:fs";
import * as path from "node:path";

const cliArgs = process.argv.slice(2);
(process as any).args = () => cliArgs;

class HashMapShim {
  private map = new Map<any, any>();
  get(k: any) { return this.map.has(k) ? this.map.get(k) : null; }
  set(k: any, v: any) { this.map.set(k, v); }
  exists(k: any) { return this.map.has(k); }
  remove(k: any) { return this.map.delete(k); }
  keys() { return Array.from(this.map.keys()); }
  iterator() { return Array.from(this.map.values())[Symbol.iterator](); }
  clear() { this.map.clear(); }
  get length() { return this.map.size; }
}

class StringBufShim {
  private parts: string[] = [];
  add(x: any) { this.parts.push(String(x)); }
  addChar(c: number) { this.parts.push(c >= 0 && c <= 0x10ffff ? String.fromCodePoint(c) : String.fromCharCode(c)); }
  addSub(s: string, pos: number, len?: number) {
    this.parts.push(len === undefined ? s.substr(pos) : s.substr(pos, len));
  }
  toString() { return this.parts.join(""); }
  get length() { return this.toString().length; }
  get_length() { return this.toString().length; }
}

(globalThis as any).std = {
  HashMap: HashMapShim,
  StringBuf: StringBufShim,
  Console: {
    log: (...a: any[]) => console.log(...a),
  },
  Fs: {
    exists: (p: string) => fs.existsSync(p),
    isDirectory: (p: string) => fs.statSync(p).isDirectory(),
    readDir: (p: string) => {
      try { return { _hx_index: 0, value: fs.readdirSync(p), __enum__: "std.Result" }; }
      catch (e: any) { return { _hx_index: 1, error: String(e), __enum__: "std.Result" }; }
    },
    readText: (p: string) => {
      try { return { _hx_index: 0, value: fs.readFileSync(p, "utf8"), __enum__: "std.Result" }; }
      catch (e: any) { return { _hx_index: 1, error: String(e), __enum__: "std.Result" }; }
    },
    writeText: (p: string, data: string) => fs.writeFileSync(p, data, "utf8"),
    appendText: (p: string, data: string) => fs.appendFileSync(p, data, "utf8"),
    makeDirs: (p: string) => fs.mkdirSync(p, { recursive: true }),
    deleteFile: (p: string) => fs.unlinkSync(p),
    deleteTree: (p: string) => fs.rmSync(p, { recursive: true, force: true }),
    rename: (a: string, b: string) => fs.renameSync(a, b),
  },
  Path: {
    join: (a: string, b: string) => path.join(a, b),
    normalize: (p: string) => path.normalize(p),
    dirname: (p: string) => path.dirname(p),
    basename: (p: string) => path.basename(p),
    extname: (p: string) => path.extname(p),
    isAbsolute: (p: string) => path.isAbsolute(p),
  },
  Process: {
    args: () => cliArgs,
    exit: (code: number) => process.exit(code),
  },
};

await import("./typer-cli.js");

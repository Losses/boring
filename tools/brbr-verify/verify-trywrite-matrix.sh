#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

MATRIX_FILE="packages/beep/docs/vm-sync-progress.md"
TRYWRITES_DIR="packages/beep/trywrites"

node - "$MATRIX_FILE" "$TRYWRITES_DIR" << 'EOF'
const fs = require("node:fs");
const path = require("node:path");

const matrixFile = process.argv[2];
const trywritesDir = process.argv[3];

const VALID_STATUSES = new Set([
  "parse-only",
  "typecheck-only",
  "vm-exec",
  "6-way-parity",
]);

const FORBIDDEN_RE = /(COMPLETE|CLOSED|15\/15|ALL PASSED)/i;

const md = fs.readFileSync(matrixFile, "utf8");
const lines = md.split(/\r?\n/);

const headingIdx = lines.findIndex((l) =>
  l.trim() === "## Trywrite Coverage Matrix (48/48)"
);
if (headingIdx === -1) {
  console.error("FAIL: Missing heading '## Trywrite Coverage Matrix (48/48)' in " + matrixFile);
  process.exit(1);
}

const tableLines = [];
let inTable = false;
for (let i = headingIdx + 1; i < lines.length; i++) {
  const line = lines[i].trim();
  if (line.startsWith("## ")) break;
  if (line.startsWith("|")) {
    inTable = true;
    tableLines.push({ lineNo: i + 1, raw: lines[i] });
  } else if (inTable && line === "") {
    break;
  }
}

if (tableLines.length < 3) {
  console.error("FAIL: Matrix table has fewer than 3 lines (header + separator + rows)");
  process.exit(1);
}

const splitRow = (raw) =>
  raw
    .trim()
    .replace(/^\|/, "")
    .replace(/\|$/, "")
    .split("|")
    .map((c) => c.trim());

const stripTicks = (s) => s.replace(/^`/, "").replace(/`$/, "").trim();

const dataRows = tableLines.slice(2);
const errors = [];
const counts = {
  "parse-only": 0,
  "typecheck-only": 0,
  "vm-exec": 0,
  "6-way-parity": 0,
};

const seenFiles = new Set();

for (const entry of dataRows) {
  const cols = splitRow(entry.raw);
  if (cols.length !== 6) {
    errors.push(`Line ${entry.lineNo}: expected 6 columns, got ${cols.length}: ${entry.raw}`);
    continue;
  }
  const [num, fileCol, statusCol, parityFnsCol, logPathCol] = cols;
  const fileName = stripTicks(fileCol);
  const status = stripTicks(statusCol);
  const parityFns = stripTicks(parityFnsCol);
  const logPath = stripTicks(logPathCol);

  if (seenFiles.has(fileName)) {
    errors.push(`Line ${entry.lineNo}: duplicate file '${fileName}'`);
  }
  seenFiles.add(fileName);

  if (!VALID_STATUSES.has(status)) {
    errors.push(`Line ${entry.lineNo} (${fileName}): invalid Status '${status}'`);
    continue;
  }
  counts[status]++;

  if (status === "6-way-parity") {
    const pfLower = parityFns.toLowerCase();
    if (!parityFns || pfLower === "-" || pfLower === "none" || pfLower === "n/a") {
      errors.push(`Line ${entry.lineNo} (${fileName}): 6-way-parity row has empty Parity Functions`);
    }
    if (!logPath || logPath === "-" || logPath.toLowerCase() === "none") {
      errors.push(`Line ${entry.lineNo} (${fileName}): 6-way-parity row has empty Log Path`);
    } else {
      let ok = false;
      try {
        const st = fs.statSync(logPath);
        ok = st.isFile() && st.size > 0;
      } catch {
        ok = false;
      }
      if (!ok) {
        errors.push(`Line ${entry.lineNo} (${fileName}): Log Path missing or empty: '${logPath}'`);
      }
    }
  } else {
    if (FORBIDDEN_RE.test(entry.raw)) {
      const m = entry.raw.match(FORBIDDEN_RE);
      errors.push(
        `Line ${entry.lineNo} (${fileName}, ${status}): forbidden wording '${m[0]}' in non-6-way-parity row`
      );
    }
  }

  if (!/^\d{2}$/.test(num)) {
    errors.push(`Line ${entry.lineNo} (${fileName}): invalid row number '${num}'`);
  }
}

if (dataRows.length !== 48) {
  errors.push(`Row count mismatch: expected 48, got ${dataRows.length}`);
}

const diskFiles = fs
  .readdirSync(trywritesDir)
  .filter((f) => f.endsWith(".beep"))
  .sort();

const diskSet = new Set(diskFiles);
const missing = diskFiles.filter((f) => !seenFiles.has(f));
const extra = Array.from(seenFiles).filter((f) => !diskSet.has(f));

if (missing.length > 0) {
  errors.push(`Missing trywrites in matrix (${missing.length}): ${missing.join(", ")}`);
}
if (extra.length > 0) {
  errors.push(`Extra files in matrix not on disk (${extra.length}): ${extra.join(", ")}`);
}

if (errors.length > 0) {
  console.error("VERIFY TRYWRITE MATRIX: FAIL");
  for (const e of errors) console.error("  - " + e);
  process.exit(1);
}

const total = Object.values(counts).reduce((a, b) => a + b, 0);
console.log("VERIFY TRYWRITE MATRIX: PASS");
console.log(`  6-way-parity  : ${counts["6-way-parity"]}`);
console.log(`  typecheck-only: ${counts["typecheck-only"]}`);
console.log(`  vm-exec       : ${counts["vm-exec"]}`);
console.log(`  parse-only    : ${counts["parse-only"]}`);
console.log(`  total         : ${total} (disk=${diskFiles.length})`);
EOF

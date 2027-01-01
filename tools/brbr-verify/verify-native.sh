#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

SELFHOST_ALL=0
REQUIRE_SWIFT="${REQUIRE_SWIFT:-0}"
if [ "${CI:-}" = "true" ] || [ "${CI:-}" = "1" ]; then
  REQUIRE_SWIFT=1
fi
for arg in "$@"; do
  case "$arg" in
    --selfhost-all)
      SELFHOST_ALL=1
      ;;
    --require-swift)
      REQUIRE_SWIFT=1
      ;;
    --help|-h)
      echo "usage: $0 [--selfhost-all] [--require-swift]"
      echo "env:"
      echo "  VERIFY_SWIFT_SSH=<host>  Run swiftc remotely over ssh (cleans up remote temp dir on EXIT)"
      echo "  REQUIRE_SWIFT=1          Fail instead of skipping when swiftc is unavailable"
      echo "  CARGO_TARGET_DIR=<dir>   Override Cargo target directory"
      echo "  KEEP_WORK_DIR=1          Keep local temporary directory after exit"
      exit 0
      ;;
    *)
      echo "error: unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

need_nix=0
for tool in haxe node bun dart kotlinc cargo rustc; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    need_nix=1
    break
  fi
done
if [ "$need_nix" -eq 1 ] && [ -z "${IN_NIX_SHELL:-}" ] && command -v nix >/dev/null 2>&1; then
  exec nix develop --offline --command bash "$0" "$@"
fi

TMPDIR_WORK="$(mktemp -d "${TMPDIR:-/tmp}/brbr-verify-native-XXXXXX")"

cleanup() {
  if [ "${KEEP_WORK_DIR:-0}" = "1" ]; then
    echo "KEEP_WORK_DIR=1: preserving $TMPDIR_WORK"
  else
    rm -rf "$TMPDIR_WORK"
  fi
}
trap cleanup EXIT

TSC="$REPO_ROOT/node_modules/.bin/tsc"
if [ ! -x "$TSC" ]; then
  TSC="tsc"
fi
CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$TMPDIR_WORK/cargo-target}"
export CARGO_TARGET_DIR

BRBR_JS="$TMPDIR_WORK/brbr.js"
FIXTURE_DIR="$REPO_ROOT/tools/brbr-verify/native-fixture"

emit_target() {
  local bir="$1"
  local tgt="$2"
  local out_dir="$3"
  local pkg_name="$4"
  local -a extra=()
  case "$tgt" in
    ts|dart)
      extra=(-D runtime-import=./runtime -D runtime-emit=.)
      ;;
    kotlin)
      extra=(-D runtime-import=boring.runtime -D runtime-emit=boring/runtime)
      ;;
    rust)
      extra=(-D "rust-package-name=$pkg_name")
      ;;
    swift)
      extra=(-D runtime-emit=.)
      ;;
  esac
  rm -rf "$out_dir"
  node "$BRBR_JS" \
    --bir "$bir" \
    --target "$tgt" \
    --out-dir "$out_dir" \
    "${extra[@]}"
}

count_pattern() {
  local file="$1"
  local pattern="$2"
  local c
  c="$(grep -Ec "$pattern" "$file" 2>/dev/null || true)"
  echo "${c:-0}"
}

check_ts() {
  local out_dir="$1"
  local log_file="$2"
  local -a files=()
  mapfile -t files < <(find "$out_dir" -name '*.ts' | sort)
  if [ "${#files[@]}" -eq 0 ]; then
    echo "no .ts files emitted" > "$log_file"
    echo "1"
    return 1
  fi
  if "$TSC" \
    --noEmit \
    --strict \
    --target ES2022 \
    --module NodeNext \
    --moduleResolution NodeNext \
    --allowImportingTsExtensions \
    "${files[@]}" > "$log_file" 2>&1; then
    echo "0"
    return 0
  fi
  local errs
  errs="$(count_pattern "$log_file" 'error TS[0-9]+:')"
  if [ "$errs" -eq 0 ]; then
    errs=1
  fi
  echo "$errs"
  return 1
}

check_dart() {
  local out_dir="$1"
  local log_file="$2"
  if dart analyze "$out_dir" > "$log_file" 2>&1; then
    echo "0"
    return 0
  fi
  local errs
  errs="$(count_pattern "$log_file" '^ *error - ')"
  echo "$errs"
  if [ "$errs" -eq 0 ]; then
    return 0
  fi
  return 1
}

check_kotlin() {
  local out_dir="$1"
  local log_file="$2"
  local kt_dest="$TMPDIR_WORK/kt-out-$(basename "$out_dir")"
  mkdir -p "$kt_dest"
  local -a files=()
  mapfile -t files < <(find "$out_dir" -name '*.kt' | sort)
  if [ "${#files[@]}" -eq 0 ]; then
    echo "no .kt files emitted" > "$log_file"
    echo "1"
    return 1
  fi
  if kotlinc -J-Xmx4g -d "$kt_dest" "${files[@]}" > "$log_file" 2>&1; then
    echo "0"
    return 0
  fi
  local errs
  errs="$(count_pattern "$log_file" ': error:')"
  if [ "$errs" -eq 0 ]; then
    errs=1
  fi
  echo "$errs"
  return 1
}

check_rust() {
  local out_dir="$1"
  local log_file="$2"
  local manifest="$out_dir/Cargo.toml"
  if [ ! -f "$manifest" ]; then
    echo "Cargo.toml missing in $out_dir" > "$log_file"
    echo "1"
    return 1
  fi
  if cargo check --offline --lib --manifest-path "$manifest" > "$log_file" 2>&1; then
    echo "0"
    return 0
  fi
  local errs
  errs="$(count_pattern "$log_file" '^error(\[E[0-9]+\])?:')"
  # Exclude summary line: "error: could not compile ..."
  local summary_errs
  summary_errs="$(count_pattern "$log_file" '^error: could not compile ')"
  errs=$((errs - summary_errs))
  if [ "$errs" -lt 1 ]; then
    errs=1
  fi
  echo "$errs"
  return 1
}

check_swift() {
  local out_dir="$1"
  local log_file="$2"
  local -a files=()
  mapfile -t files < <(find "$out_dir" -name '*.swift' | sort)
  if [ "${#files[@]}" -eq 0 ]; then
    echo "no .swift files emitted" > "$log_file"
    echo "1"
    return 1
  fi

  if [ -n "${VERIFY_SWIFT_SSH:-}" ]; then
    local remote_base
    remote_base="$(ssh -o BatchMode=yes "$VERIFY_SWIFT_SSH" 'if [ -d "/Volumes/DATA CENTER/tmp" ]; then echo "/Volumes/DATA CENTER/tmp"; else echo "/tmp"; fi')"
    local remote_dir
    remote_dir="$(ssh -o BatchMode=yes "$VERIFY_SWIFT_SSH" "mktemp -d $(printf '%q' "$remote_base")/brbr-swift-XXXXXX")"
    local rcode=0
    tar -C "$out_dir" -cf - . | ssh -o BatchMode=yes "$VERIFY_SWIFT_SSH" "tar -C $(printf '%q' "$remote_dir") -xf -"
    ssh -o BatchMode=yes "$VERIFY_SWIFT_SSH" "cd $(printf '%q' "$remote_dir") && swiftc -typecheck \$(find . -name '*.swift' | sort)" > "$log_file" 2>&1 || rcode=$?
    ssh -o BatchMode=yes "$VERIFY_SWIFT_SSH" "rm -rf $(printf '%q' "$remote_dir")" >/dev/null 2>&1 || true
    if [ "$rcode" -eq 0 ]; then
      echo "0"
      return 0
    fi
    local errs
    errs="$(count_pattern "$log_file" ': error:')"
    if [ "$errs" -eq 0 ]; then
      errs=1
    fi
    echo "$errs"
    return 1
  fi

  if command -v swiftc >/dev/null 2>&1; then
    if swiftc -typecheck "${files[@]}" > "$log_file" 2>&1; then
      echo "0"
      return 0
    fi
    local errs
    errs="$(count_pattern "$log_file" ': error:')"
    if [ "$errs" -eq 0 ]; then
      errs=1
    fi
    echo "$errs"
    return 1
  fi

  echo "SKIPPED" > "$log_file"
  echo "SKIPPED"
  return 0
}

echo "=== [1/3] Building Stage-0 BrbrCli ==="
haxe -cp packages/bir/src -cp packages/brbr/src -main brbr.BrbrCli -js "$BRBR_JS"
echo "Stage-0 BrbrCli built: $BRBR_JS"

echo "=== [2/3] Generating BIR for native-fixture ==="
FIXTURE_BIR="$TMPDIR_WORK/native-fixture.bir.jsonl"
bun out/typer/run_cli.ts \
  --cp "$FIXTURE_DIR/src" \
  --packages fixture \
  --emit-bir-jsonl "$FIXTURE_BIR" \
  --stats

echo "=== [3/3] Verifying native-fixture across 5 targets (ts, dart, kotlin, rust, swift) ==="
FAILED=0
if [ -n "${VERIFY_SWIFT_SSH:-}" ]; then
  SWIFT_MODE="ssh:$VERIFY_SWIFT_SSH"
elif command -v swiftc >/dev/null 2>&1; then
  SWIFT_MODE="local"
else
  SWIFT_MODE="unavailable"
fi
echo "Swift verification mode: $SWIFT_MODE"

for tgt in ts dart kotlin rust swift; do
  out_dir="$TMPDIR_WORK/fixture-$tgt"
  log_file="$TMPDIR_WORK/fixture-$tgt.log"
  if ! emit_target "$FIXTURE_BIR" "$tgt" "$out_dir" "brbr_native_fixture" > "$TMPDIR_WORK/fixture-$tgt.emit.log" 2>&1; then
    echo "  [$tgt] brbr emit FAILED"
    tail -n 20 "$TMPDIR_WORK/fixture-$tgt.emit.log"
    FAILED=1
    continue
  fi
  err_count="0"
  rc=0
  case "$tgt" in
    ts) err_count="$(check_ts "$out_dir" "$log_file")" || rc=$? ;;
    dart) err_count="$(check_dart "$out_dir" "$log_file")" || rc=$? ;;
    kotlin) err_count="$(check_kotlin "$out_dir" "$log_file")" || rc=$? ;;
    rust) err_count="$(check_rust "$out_dir" "$log_file")" || rc=$? ;;
    swift) err_count="$(check_swift "$out_dir" "$log_file")" || rc=$? ;;
  esac
  if [ "$err_count" = "SKIPPED" ]; then
    if [ "$REQUIRE_SWIFT" -eq 1 ]; then
      echo "  [$tgt] FAIL (swiftc unavailable and --require-swift/CI mode is active)"
      FAILED=1
    else
      echo "  [$tgt] SKIPPED (no local swiftc and VERIFY_SWIFT_SSH not set)"
    fi
  elif [ "$rc" -eq 0 ] && [ "$err_count" = "0" ]; then
    warn_note=""
    if [ "$tgt" = "dart" ]; then
      wc_num="$(count_pattern "$log_file" '^ *warning - ')"
      if [ "$wc_num" -gt 0 ]; then
        warn_note=" ($wc_num warnings)"
      fi
    fi
    echo "  [$tgt] OK (0 errors)$warn_note"
  else
    echo "  [$tgt] FAIL ($err_count errors)"
    head -n 30 "$log_file"
    FAILED=1
  fi
done

if [ "$SELFHOST_ALL" -eq 1 ]; then
  echo ""
  echo "=== [--selfhost-all] Multi-target baseline for typer + beep ==="
  TYPER_BIR="$TMPDIR_WORK/typer.bir.jsonl"
  BEEP_BIR="$TMPDIR_WORK/beep.bir.jsonl"
  bun out/typer/run_cli.ts \
    --cp packages/bir/src \
    --cp packages/typer/src \
    --packages bir,typer \
    -D boring_selfhost \
    --emit-bir-jsonl "$TYPER_BIR" \
    --stats
  bun out/typer/run_cli.ts \
    --cp packages/beep/src \
    --include-dir samples \
    --packages beep \
    --emit-bir-jsonl "$BEEP_BIR" \
    --stats

  printf "\n%-10s %-10s %-12s %-10s\n" "PACKAGE" "TARGET" "RESULT" "ERRORS"
  printf "%-10s %-10s %-12s %-10s\n" "-------" "------" "------" "------"
  for pkg in typer beep; do
    if [ "$pkg" = "typer" ]; then
      bir="$TYPER_BIR"
    else
      bir="$BEEP_BIR"
    fi
    for tgt in dart kotlin rust swift; do
      out_dir="$TMPDIR_WORK/selfhost-$pkg-$tgt"
      log_file="$TMPDIR_WORK/selfhost-$pkg-$tgt.log"
      emit_log="$TMPDIR_WORK/selfhost-$pkg-$tgt.emit.log"
      if ! emit_target "$bir" "$tgt" "$out_dir" "brbr_selfhost_${pkg}" > "$emit_log" 2>&1; then
        printf "%-10s %-10s %-12s %-10s\n" "$pkg" "$tgt" "EMIT_FAIL" "-"
        continue
      fi
      rc=0
      case "$tgt" in
        dart) err_count="$(check_dart "$out_dir" "$log_file")" || rc=$? ;;
        kotlin) err_count="$(check_kotlin "$out_dir" "$log_file")" || rc=$? ;;
        rust) err_count="$(check_rust "$out_dir" "$log_file")" || rc=$? ;;
        swift) err_count="$(check_swift "$out_dir" "$log_file")" || rc=$? ;;
      esac
      if [ "$err_count" = "SKIPPED" ]; then
        printf "%-10s %-10s %-12s %-10s\n" "$pkg" "$tgt" "SKIPPED" "-"
      elif [ "$rc" -eq 0 ] && [ "$err_count" = "0" ]; then
        printf "%-10s %-10s %-12s %-10s\n" "$pkg" "$tgt" "OK" "0"
      else
        printf "%-10s %-10s %-12s %-10s\n" "$pkg" "$tgt" "FAIL" "$err_count"
      fi
    done
  done
fi

if [ "$FAILED" -ne 0 ]; then
  echo "=== NATIVE VERIFICATION GATE FAILED ==="
  exit 1
fi
echo "=== NATIVE VERIFICATION GATE PASSED ==="

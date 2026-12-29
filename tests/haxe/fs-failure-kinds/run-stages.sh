#!/usr/bin/env bash
# Stage runner for the fs-failure-kinds fixture (std.Fs failure identity,
# docs/specs/stdlib/17 / 03). Usage: EV=<evidence dir> bash \
#   tests/haxe/fs-failure-kinds/run-stages.sh <target...>
# Targets: ts kotlin dart swift. Each stage records argv, separated streams,
# and exit status under $EV/stages/<stage>/. Run inside nix develop.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${FIXTURE_WORKTREE_ROOT:-$(cd "$HERE/../../.." && pwd)}"
if [ ! -f "$ROOT/flake.nix" ] || [ ! -f "$ROOT/tests/haxe/fs-failure-kinds/expected.txt" ]; then
	printf 'run-stages: worktree root misresolved: %s\n' "$ROOT" >&2
	exit 2
fi
EV="${EV:?EV must point at the evidence directory}"
cd "$ROOT"
STAGES="$EV/stages"
mkdir -p "$STAGES"
TAB="$(printf '\t')"

record() {
	printf '%s%s%s%s%s\n' "$1" "$TAB" "$TAB$2" "$TAB" "$3" >>"$EV/status.tsv"
	printf '%s observed=%s\n' "$1" "$2"
}

stage() {
	local name=$1 expected=$2
	shift 2
	local dir="$STAGES/$name"
	mkdir -p "$dir"
	{ printf 'cwd %s\nargv' "$ROOT"; printf ' %q' "$@"; printf '\n'; } >"$dir/argv"
	"$@" >"$dir/stdout" 2>"$dir/stderr"
	local observed=$?
	printf '%s\n' "$observed" >"$dir/status"
	record "$name" "$observed" "$expected"
	return "$observed"
}

not_reached() {
	local producer=$1 observed=$2
	shift 2
	for name in "$@"; do record "$name" "producer-$producer-status-$observed" "not-reached"; done
}

TYPER_CMD=()
if [ -n "${BORING_TYPER_BIN:-}" ]; then
	if ! [ -x "$BORING_TYPER_BIN" ] && ! command -v "$BORING_TYPER_BIN" >/dev/null 2>&1; then
		printf 'run-stages.sh: BORING_TYPER_BIN is not executable: %s\n' "$BORING_TYPER_BIN" >&2
		exit 127
	fi
	TYPER_CMD=("$BORING_TYPER_BIN")
elif command -v boring-typer >/dev/null 2>&1; then
	TYPER_CMD=("boring-typer")
elif [ -f out/typer/run_cli.ts ] && [ -f out/typer/typer-cli.js ]; then
	TYPER_CMD=(bun out/typer/run_cli.ts)
else
	printf 'run-stages.sh: boring-typer not found; enter nix develop or build out/typer\n' >&2
	exit 127
fi

BRBR_CMD=()
if [ -n "${BORING_BRBR_BIN:-}" ]; then
	if ! [ -x "$BORING_BRBR_BIN" ] && ! command -v "$BORING_BRBR_BIN" >/dev/null 2>&1; then
		printf 'run-stages.sh: BORING_BRBR_BIN is not executable: %s\n' "$BORING_BRBR_BIN" >&2
		exit 127
	fi
	BRBR_CMD=("$BORING_BRBR_BIN")
elif command -v brbr >/dev/null 2>&1; then
	BRBR_CMD=("brbr")
elif [ -f out/brbr/brbr.js ]; then
	BRBR_CMD=(bun out/brbr/brbr.js)
else
	printf 'run-stages.sh: brbr not found; enter nix develop or build out/brbr\n' >&2
	exit 127
fi

gen_brbr() {
	local target=$1 gen=$2
	shift 2
	local bir="out/fs-failure-kinds/$target.bir.jsonl"
	mkdir -p "$(dirname "$bir")" "$gen"
	rm -f "$bir"
	"${TYPER_CMD[@]}" \
		--cp tests/haxe/fs-failure-kinds \
		--cp samples \
		--types fsfail.FsFailOracle \
		--emit-bir-jsonl "$bir" || return $?
	"${BRBR_CMD[@]}" \
		--bir "$bir" \
		--target "$target" \
		--out-dir "$gen" \
		--source-root tests/haxe/fs-failure-kinds \
		--source-root samples \
		"$@"
}

if [ $# -gt 0 ]; then
	targets=("$@")
else
	targets=(ts kotlin dart)
fi
failed=0
for target in "${targets[@]}"; do
	GEN="out/fs-failure-kinds/gen/$target"
	case "$target" in
	ts)
		stage gen-ts data gen_brbr ts "$GEN" \
			-D ts-output="$GEN" -D ts-test-output="$GEN-tests" \
			-D ts-test-runner=bun -D runtime-import=./runtime \
			-D runtime-emit=. -D package-shell=none
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached gen-ts "$rc" build-ts run-ts compare-ts; continue; fi
		stage build-ts data bash -c 'cd "$1" && cp "$2/native/main.js" fsfail-run.js && sha256sum fsfail-run.js >harness.sha256 && timeout 300 bun build fsfail-run.js --target node --outfile=run-bundle.js' _ "$GEN" "$HERE"
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached build-ts "$rc" run-ts compare-ts; continue; fi
		stage run-ts zero bash -c 'cd "$1" && timeout 120 bun run-bundle.js' _ "$GEN"
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached run-ts "$rc" compare-ts; continue; fi
		;;
	kotlin)
		stage gen-kotlin data gen_brbr kotlin "$GEN" \
			-D kotlin-output="$GEN" -D kotlin-test-output="$GEN-tests" \
			-D runtime-import=boring.runtime -D runtime-emit=runtime
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached gen-kotlin "$rc" compile-kotlin run-kotlin compare-kotlin; continue; fi
		stage compile-kotlin data bash -c 'cd "$1" && cp "$2/native/Main.kt" FsFailRun.kt && sha256sum FsFailRun.kt >harness.sha256 && timeout 1800 kotlinc FsFailRun.kt $(find fsfail runtime std -name "*.kt" -not -path "*runtime/test*") -include-runtime -d run.jar' _ "$GEN" "$HERE"
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached compile-kotlin "$rc" run-kotlin compare-kotlin; continue; fi
		stage run-kotlin zero bash -c 'timeout 300 java -cp "$1/run.jar" FsFailRunKt' _ "$GEN"
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached run-kotlin "$rc" compare-kotlin; continue; fi
		;;
	dart)
		stage gen-dart data gen_brbr dart "$GEN" \
			-D dart-output="$GEN" -D dart-test-output="$GEN-tests" \
			-D dart-test-runner=native -D runtime-import=@boring/runtime \
			-D runtime-emit=lib
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached gen-dart "$rc" dart-pub-get run-dart compare-dart; continue; fi
		stage dart-pub-get zero bash -c 'cd "$1" && timeout 300 dart pub get' _ "$GEN"
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached dart-pub-get "$rc" run-dart compare-dart; continue; fi
		stage run-dart zero bash -c 'cd "$1" && cp "$2/native/main.dart" lib/fsfail/zz_run.dart && sha256sum lib/fsfail/zz_run.dart >harness.sha256 && timeout 600 dart run lib/fsfail/zz_run.dart' _ "$GEN" "$HERE"
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; not_reached run-dart "$rc" compare-dart; continue; fi
		;;
	swift)
		stage gen-swift data gen_brbr swift "$GEN" \
			-D swift-output="$GEN" -D swift-test-output="$GEN-tests" \
			-D swift-test-runner=native -D runtime-import=@boring/runtime \
			-D runtime-emit=.
		rc=$?
		if [ "$rc" -ne 0 ]; then failed=1; fi
		continue
		;;
	*)
		printf 'run-stages.sh: unknown target: %s\n' "$target" >&2
		exit 2
		;;
	esac
	mkdir -p "$STAGES/compare-$target"
	diff -u tests/haxe/fs-failure-kinds/expected.txt "$STAGES/run-$target/stdout" >"$STAGES/compare-$target/stdout" 2>"$STAGES/compare-$target/stderr"
	rc=$?
	record "compare-$target" "$rc" "0-identical-nonzero-differs"
	if [ "$rc" -ne 0 ]; then failed=1; fi
done
exit "$failed"

#!/usr/bin/env bash
# Roots-manifest consistency guard for boring's own project file.
#
# Consumes `bun out/driver/driver.js inspect --project boring.json --json`
# (resolved `sourceSets.*.resolvedTypes`, `bundles.*.resolvedRoots`, and
# structured `rootsPolicy.{onlyIn,dormant}`) as the single canonical source via
# check-roots-guard.sh --from-inspect.
#
# Usage: check-project-roots.sh [out-dir] [check-roots-guard args...]
#   out-dir   optional directory (retained for CLI compatibility).
#
# Exit: 0 = PASS, 1 = FAILED, 2 = usage error.
set -u

here="$(cd "$(dirname "$0")" && pwd)"

if [ "$#" -gt 0 ] && [ "${1#-}" = "$1" ]; then
    # Positional out-dir kept for CLI compatibility; no HXML materialization needed.
    shift
fi

bash "$here/check-roots-guard.sh" --from-inspect "$@"
status="$?"
exit "$status"

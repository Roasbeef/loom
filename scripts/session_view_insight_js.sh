#!/usr/bin/env bash
# session_view_insight_js.sh — run the session insight suites on the JavaScript target.
#
# Usage: scripts/session_view_insight_js.sh
#
# `session_view/insight` is portable (lint R6 holds it to no @external), and its
# suites promise to pass on both targets. The rest of session_view's suite does
# not run on JavaScript yet (tests that mint entry ids with core/ids fail
# there), so `portable_js_test.sh` cannot take the whole package. gleeunit on
# JavaScript runs every module under `test/` of the current package and has no
# filter, so this script builds a throwaway package beside the real one with the
# same source and manifest and only the `insight_*` suites, then runs it. The
# one insight suite left out is `insight_entry_test`, which mints entry ids.
#
# A machine with no JavaScript runtime prints a `SKIP insight_js_tests: ...`
# line and exits zero, as `portable_js_test.sh` does, so the skip census turns it
# into a red CI run instead of a suite that quietly did not run.
set -euo pipefail
cd "$(dirname "$0")/.."

runtime=""
for candidate in node bun deno; do
	if command -v "$candidate" >/dev/null 2>&1; then
		runtime=$candidate
		break
	fi
done

if [ -z "$runtime" ]; then
	echo "SKIP insight_js_tests: no JavaScript runtime (node, bun or deno) on PATH for session_view"
	exit 0
fi

probe="$PWD/packages/session_view_insight_js_$$"
cleanup() { rm -rf "$probe"; }
trap cleanup EXIT

mkdir -p "$probe/test"
cp -R packages/session_view/src packages/session_view/gleam.toml packages/session_view/manifest.toml "$probe/"
cp packages/session_view/test/insight_*.gleam "$probe/test/"
rm -f "$probe/test/insight_entry_test.gleam"
printf 'import gleeunit\n\npub fn main() {\n  gleeunit.main()\n}\n' >"$probe/test/session_view_test.gleam"

echo "==> session_view insight suites (JavaScript, $runtime)"
cd "$probe"
python3 ../../scripts/with_timeout.py 600 -- \
	gleam test --target javascript --runtime "$runtime"

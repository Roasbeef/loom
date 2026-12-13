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
# filter, so this script builds a throwaway package with the same source and
# manifest and only the `insight_*` suites, then runs it. The one insight suite
# left out is `insight_entry_test`, which mints entry ids. The package lives
# under `build/`, which git ignores and neither `make doc-check` nor `make lint`
# reads, and it is removed on exit, interrupt and termination. Its path
# dependencies are rewritten to point at `packages/` from there.
#
# The suites need Node 22 or newer. Older V8 makes Intl.Segmenter, which
# gleam's grapheme functions use on JavaScript, quadratic in the length of its
# input, and the renderer's long-text test then exhausts Node 16, 18 and 20's
# heap. That crash used to pass as green; scripts/gleam_js_test.sh now reports
# it, so on an older Node this suite fails. The signoff image pins Node 22
# (scripts/signoff/Dockerfile).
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

root="$PWD"
probe="$root/build/insight_js_$$"
cleanup() { rm -rf "$probe"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$probe/test"
cp -R packages/session_view/src "$probe/"
for manifest in gleam.toml manifest.toml; do
	sed 's|path = "\.\./|path = "../../packages/|g' "packages/session_view/$manifest" >"$probe/$manifest"
done
cp packages/session_view/test/insight_*.gleam "$probe/test/"
rm -f "$probe/test/insight_entry_test.gleam"
printf 'import gleeunit\n\npub fn main() {\n  gleeunit.main()\n}\n' >"$probe/test/session_view_test.gleam"

echo "==> session_view insight suites (JavaScript, $runtime)"
cd "$probe"
bash "$root/scripts/gleam_js_test.sh" "$runtime"

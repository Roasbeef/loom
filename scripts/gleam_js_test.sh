#!/usr/bin/env bash
# gleam_js_test.sh — run a package's suite on the JavaScript target, and count
# it green only when gleeunit says the suite finished.
#
# Usage: (from inside a package) bash <repo>/scripts/gleam_js_test.sh <runtime>
#
# `gleam test --target javascript` exits 0 when the runtime it starts dies from
# a signal: a Node that exhausts its heap aborts, and gleam 1.19 reports the
# run as a success. A suite that crashed halfway through was green in every
# JavaScript gate until this wrapper. The one thing a crashed run cannot do is
# reach the end of gleeunit's `main`, which prints `N passed, no failures` to
# standard output and only then exits 0, so the wrapper requires that line as
# well as the exit status. Every other outcome — a failure, a skip, no tests,
# a timeout — already exits non-zero, and its status is passed on unchanged.
#
# Standard output is copied to a temporary file as it streams, and standard
# error is left alone, so the lane log reads as it did before.
set -euo pipefail

runtime=${1:?usage: gleam_js_test.sh <node|bun|deno>}
here=$(cd "$(dirname "$0")" && pwd)
log=$(mktemp)
trap 'rm -f "$log"' EXIT

# pipefail makes the pipeline's status the wrapper's, not tee's.
status=0
python3 "$here/with_timeout.py" 600 -- \
	gleam test --target javascript --runtime "$runtime" | tee "$log" || status=$?

if [ "$status" -ne 0 ]; then
	exit "$status"
fi

if ! grep -Eq '[0-9]+ passed, no failures' "$log"; then
	echo "gleam test exited 0 on $runtime, but gleeunit never printed its summary: the runtime stopped before the suite finished" >&2
	exit 1
fi

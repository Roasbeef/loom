#!/usr/bin/env bash
# Build, format-check, and test every package. CI entry point.
# Usage: scripts/check.sh [package...]  (default: all)
set -euo pipefail
cd "$(dirname "$0")/.."

packages=(host core json_codec storage session machine prompt statem statem_parallel evalstat gepa project session_view web_view web_client web_mermaid telemetry runtime provider broker executor mcp lsp tools cap ext codemode events harness client tui conformance eval lint sandbox vmm)
targets=("${@:-${packages[@]}}")

# LOOM_CHECK_SKIP names one package the full gate leaves out because another
# job runs it; the hosted macOS lane skips `client` this way. The full gate
# still runs everything else, so a new package can't be missed. A name that is
# no package would skip nothing and say so nowhere, so it is refused, and with
# packages named on the command line there is nothing to leave out.
skip="${LOOM_CHECK_SKIP:-}"
if [ -n "$skip" ]; then
  if [ $# -ne 0 ]; then
    echo "LOOM_CHECK_SKIP applies to the full gate, not to named packages" >&2
    exit 2
  fi
  targets=()
  for pkg in "${packages[@]}"; do
    [ "$pkg" = "$skip" ] || targets+=("$pkg")
  done
  if [ "${#targets[@]}" -eq "${#packages[@]}" ]; then
    echo "LOOM_CHECK_SKIP names no package: $skip" >&2
    exit 2
  fi
  echo "==> leaving out $skip, which another job must run"
fi

if [ $# -eq 0 ]; then
  # Exercise deadlines and visible skip reporting before trusting package gates.
  # The deadline catches a hang, such as a gate script spinning on a missing
  # program, rather than budgeting speed: the suite spawns git, bash and
  # python processes by the hundred, which takes about 15 s on Linux and
  # about 40 s on macOS, so 120 s leaves room on both.
  python3 scripts/with_timeout.py 120 -- \
    python3 -m unittest discover -s scripts -p 'test_*.py'
  # Release integration tests compile the native client and open private TLS
  # and signing fixtures, so they have the same budget as a package test run.
  python3 scripts/with_timeout.py 1200 -- bash scripts/check-release-update.sh
fi

# The `code_mode` description carries the capability prelude's public
# signatures, generated from `packages/cap` into a committed artifact
# (`make gen-prelude`). Drift there is not a build error anywhere else:
# the tools package compiles happily against a stale rendering and the
# only symptom is a model told about functions that no longer exist. So
# the gate runs here, with the `tools` package it belongs to, and costs
# nothing but sha256 — see scripts/gen-prelude.sh for why it is digests
# rather than a regeneration.
for pkg in "${targets[@]}"; do
  if [ "$pkg" = "tools" ]; then
    echo "==> prelude surface"
    scripts/gen-prelude.sh --check
    scripts/gen-prelude.sh --self-test
  fi
done

# What the page loads besides Lustre's own runtime (the client components'
# bundle, the Tailwind stylesheet and the two bootstrap scripts) is built
# from packages/web_client into web_view's priv/static by `make gen-client`,
# which needs the network. A stale build compiles and passes every test
# while the page runs old code or misses a style, so drift is gated here,
# with the package that serves it, by digests alone. See
# scripts/web_assets.sh.
for pkg in "${targets[@]}"; do
  if [ "$pkg" = "web_view" ]; then
    echo "==> web view assets"
    scripts/web_assets.sh --check
    scripts/web_assets.sh --self-test
  fi
done

for pkg in "${targets[@]}"; do
  if [ "$pkg" = "sandbox" ] || [ "$pkg" = "vmm" ]; then
    echo "==> $pkg (Go)"
    # Capture the listing directly because macOS wc pads a zero count with
    # spaces. An assignment preserves gofmt's failure status under set -e,
    # while using command substitution inside test would hide that failure.
    (
      cd "packages/$pkg"
      unformatted="$(gofmt -l .)"
      if [ -n "$unformatted" ]; then
        printf '%s\n' "$unformatted" >&2
        exit 1
      fi
    )
    (cd "packages/$pkg" && go vet ./... && go build ./... && \
      python3 ../../scripts/with_timeout.py 1200 -- go test -timeout 10m ./...)
    # The firmware script's link refusal is shell, so go test does not reach
    # it. It needs cc, strip and readelf, which the signoff image's
    # build-essential provides.
    if [ "$pkg" = "vmm" ]; then
      packages/vmm/guest/build-libkrunfw-test.sh
      packages/vmm/guest/loom-guest-init-test.sh
    fi
    continue
  fi
  # The browser package targets JavaScript. The gate compiles it, warning
  # free, and runs its tests under whichever JavaScript runtime is on PATH
  # (scripts/web_client_test.sh, which prints a SKIP the census refuses when
  # there is none). The tests cover the components' decisions; what its
  # elements render is checked by web_view's rendered-output tests, its
  # bundle by the asset gate and its one JavaScript file by `make lint`.
  if [ "$pkg" = "web_client" ] || [ "$pkg" = "web_mermaid" ]; then
    echo "==> $pkg (JavaScript)"
    (cd "packages/$pkg" && gleam format --check src test && gleam build --warnings-as-errors)
    scripts/web_client_test.sh "$pkg"
    continue
  fi
  echo "==> $pkg"
  (
    cd "packages/$pkg"
    format_paths=(src test)
    if [ -d dev ]; then
      format_paths+=(dev)
    fi
    gleam format --check "${format_paths[@]}"
    # The hosted client suite needs concurrency to fit its aggregate budget.
    # Keep that opt-in local to this package and preserve the global runner knob.
    #
    # The client suite no longer fits one run under test.sh's 1200 s bound.
    # With no shard requested, the package runs as the same five shards
    # hosted CI runs, one after another, each under its own bound; a caller
    # that names a shard (CI, a retry of one shard) gets exactly that shard.
    # Doing it here covers every caller of `check.sh client` at once: the
    # signoff lane, the affected gate and `make check-client`.
    shards=("")
    if [ "$pkg" = "client" ]; then
      export LOOM_TEST_PARALLEL="${LOOM_CLIENT_TEST_PARALLEL:-${LOOM_TEST_PARALLEL:-1}}"
      requested="${LOOM_CLIENT_TEST_SHARD:-${LOOM_TEST_SHARD:-}}"
      if [ -n "$requested" ]; then
        shards=("$requested")
      else
        shards=(1/5 2/5 3/5 4/5 5/5)
      fi
    fi
    # Every shard runs even after one fails. Stopping at the first red shard
    # would hide the later shards' failures, and the skip census reading this
    # log would then report their skips as stale declarations.
    failed_shards=()
    for shard in "${shards[@]}"; do
      if [ -n "$shard" ]; then
        export LOOM_TEST_SHARD="$shard"
      fi
      if ! bash ../../scripts/test.sh "$pkg"; then
        failed_shards+=("${shard:-all}")
      fi
    done
    if [ "${#failed_shards[@]}" -gt 0 ]; then
      echo "==> $pkg: failed shard(s): ${failed_shards[*]}" >&2
      exit 1
    fi
    # These portable suites and the platform codec promise both targets;
    # the gate holds them to it (scripts/portable_js_test.sh says why).
    case "$pkg" in
    gepa | evalstat | project | json_codec) bash ../../scripts/portable_js_test.sh "$pkg" ;;
    # session_view's other suites do not run on JavaScript yet, so only its
    # insight suites do (scripts/session_view_insight_js.sh says why).
    session_view) bash ../../scripts/session_view_insight_js.sh ;;
    esac
  )
  # This fixture checks the work removed by leaf memoisation and the provider
  # worker's copy boundary in a disposable VM, separate from correctness tests.
  if [ "$pkg" = "runtime" ]; then
    python3 scripts/with_timeout.py 30 -- escript \
      scripts/projection_cache_bench.escript packages/runtime/build/dev/erlang \
      --expect-cached
  fi
done
# Loom's own lint runs last. R0, R2, R4 and R6 gate — each has a census of
# zero that the promotion exists to keep (packages/lint/CLAUDE.md, Staging)
# — while R1, R3 and R5 report a census that is still settling. It fails the
# build on a gating rule, or on one promoted for the run with --error.
if [ $# -eq 0 ]; then
  echo "==> lint (house rules)"
  scripts/lint.sh --quiet
fi

# The configuration-reference gate's own fixtures. The gate itself runs under
# `make doc-check`; this proves its extraction still catches each way a key can
# go missing, which a passing doc-check on its own would not.
if [ $# -eq 0 ]; then
  echo "==> configuration-key gate self-test"
  scripts/config_keys.sh --self-test
fi

echo "all checks passed"

# Loom — common developer commands.
#
# Every target is a thin wrapper over the scripts and package tooling, so
# what CI runs and what you run locally are the same commands.

PACKAGES := host core json_codec storage session machine prompt statem statem_parallel evalstat gepa project session_view web_view telemetry runtime provider \
	broker executor mcp lsp tools cap ext codemode events harness client conformance eval tui lint
# Packages that target JavaScript. They are formatted, built and documented
# with the rest; their pure tests run on a JavaScript runtime.
JS_PACKAGES := web_client web_mermaid
GO_PKG   := packages/sandbox
HELPER   := $(GO_PKG)/loom-exec
VMM_PKG  := packages/vmm
PREFIX   ?= $(HOME)/.local

.DEFAULT_GOAL := help

# ---------------------------------------------------------------- checking

.PHONY: check
check: binaries codemode-seed ## Full gate: current helpers, seed, format, build, tests, and lint
	@scripts/check.sh

.PHONY: check-release-update
check-release-update: ## Verify release archives, native downloads, and installation
	@python3 scripts/with_timeout.py 1200 -- bash scripts/check-release-update.sh

.PHONY: check-gleam
check-gleam: binaries ## Full gate for the Gleam packages only
	@scripts/check.sh $(PACKAGES)

.PHONY: check-%
check-%: binaries ## Full gate for one package, e.g. make check-machine
	@scripts/check.sh $*

# Client assembly regressions exercise the real evolution plane and refuse a
# missing seed instead of silently measuring an assembly without that plane.
.PHONY: check-client
check-client: binaries codemode-seed
	@scripts/check.sh client

# The gates a change can affect: the static gates, the changed packages and
# every package that builds against or reads them, derived from the
# gleam.toml path dependencies. Build machinery, a manifest, or a change
# reaching most packages selects the full check instead. `make affected`
# prints the selection and its reasons without running anything.
# docs/execution.md section 4 says when this is enough to merge.
BASE ?= origin/main

# `check-affected` also matches the check-% pattern. Make prefers an
# explicit rule to a pattern rule, so it never reaches scripts/check.sh as
# a package named "affected".
.PHONY: affected
affected: ## Print the gates a change against BASE can affect (BASE=origin/main)
	@bash scripts/check_affected.sh --select "$(BASE)"

.PHONY: check-affected
check-affected: ## Run only the gates a change against BASE can affect (BASE=origin/main)
	@bash scripts/check_affected.sh "$(BASE)"

.PHONY: model-check
model-check: ## Check the protocol models under protocol/models (TLC for TLA+, the P tool for P)
	@bash scripts/model_check.sh

# The real-helper suites in broker, tools, codemode and conformance run the
# helper `make sandbox` builds and never compile one themselves, so every
# target that runs them builds it first. Tests that each ran their own
# `go build` put several builds in flight at once, and on the containerised
# signoff some of them read a zero-filled Go build-cache object and failed
# to link. One build before the tests start leaves no test writing the
# cache.
.PHONY: test
test: sandbox ## Run tests only (skips format check), all Gleam packages
	@set -e; for p in $(PACKAGES); do \
		echo "==> $$p"; bash scripts/test.sh $$p; \
	done

# The browser package targets JavaScript, so its tests need Node, Bun or
# Deno rather than EUnit and the sandbox helper; scripts/web_client_test.sh
# finds the runtime. An explicit rule outranks the test-% pattern below.
.PHONY: test-web_mermaid
test-web_mermaid: ## Run the isolated renderer controller tests
	@bash scripts/web_client_test.sh web_mermaid

.PHONY: test-web_client
test-web_client: ## Run the browser package's tests (needs Node, Bun or Deno)
	@bash scripts/web_client_test.sh

.PHONY: test-%
test-%: sandbox ## Run tests for one package, e.g. make test-core
	@bash scripts/test.sh $*

# The portable packages that promise both targets run their suites on
# JavaScript too (scripts/portable_js_test.sh finds the runtime); the full
# gate runs this after each one's Erlang suite.
.PHONY: test-portable-js
test-portable-js: ## Run gepa's, evalstat's and project's tests on the JavaScript target
	@bash scripts/portable_js_test.sh gepa
	@bash scripts/portable_js_test.sh project
	@bash scripts/portable_js_test.sh evalstat

.PHONY: build
build: ## Warning-free build of every Gleam package
	@set -e; for p in $(PACKAGES) $(JS_PACKAGES); do \
		echo "==> $$p"; (cd packages/$$p && gleam build --warnings-as-errors); \
	done

# --------------------------------------------------------------- formatting

# Gleam sources that live outside a package: the code-mode migration
# sample is a documentation artifact and a test fixture at once, so no
# package's `gleam format` reaches it.
LOOSE_GLEAM := $(wildcard docs/examples/*.gleam)

.PHONY: fmt
fmt: ## Format all Gleam and Go sources in place
	@set -e; for p in $(PACKAGES) $(JS_PACKAGES); do \
		(cd packages/$$p && \
			paths="src"; [ ! -d test ] || paths="$$paths test"; \
			[ ! -d dev ] || paths="$$paths dev"; \
			gleam format $$paths); \
	done
	@test -z "$(LOOSE_GLEAM)" || gleam format $(LOOSE_GLEAM)
	@cd $(GO_PKG) && gofmt -w .
	@cd $(VMM_PKG) && gofmt -w .
	@echo "formatted"

.PHONY: fmt-check
fmt-check: ## Verify formatting without writing (what CI enforces)
	@set -e; for p in $(PACKAGES) $(JS_PACKAGES); do \
		(cd packages/$$p && \
			paths="src"; [ ! -d test ] || paths="$$paths test"; \
			[ ! -d dev ] || paths="$$paths dev"; \
			gleam format --check $$paths); \
	done
	@test -z "$(LOOSE_GLEAM)" || gleam format --check $(LOOSE_GLEAM)
	@test -z "$$(cd $(GO_PKG) && gofmt -l .)" || { \
		echo "unformatted Go files:"; (cd $(GO_PKG) && gofmt -l .); exit 1; }
	@test -z "$$(cd $(VMM_PKG) && gofmt -l .)" || { \
		echo "unformatted Go files:"; (cd $(VMM_PKG) && gofmt -l .); exit 1; }
	@echo "formatting clean"

# ----------------------------------------------------------------- binaries
# Everything runnable lands in bin/: the Go sandbox helper directly, and the
# Gleam server and terminal client as Erlang shipments behind thin launchers.
# Shipments bundle compiled BEAM files, not the runtime system, so running one
# needs an installed Erlang/OTP. For a server that carries the runtime system
# with it, see `make release`.
#
# Every Go build in the tree goes through scripts/go-build.sh so the flags
# cannot drift between them: the helper `make selftest` probes and the
# helper `make dist` ships are then the same bytes, which is the only way
# the self-test's verdict says anything about the artifact.

.PHONY: binaries
binaries: sandbox tui-shipment ## Build bin/loom-exec and the native bin/loom launcher
	@install -m 0755 $(HELPER) bin/loom-exec
	@echo "built bin/loom-exec and bin/loom"

.PHONY: profile-launcher-test
profile-launcher-test: tui-shipment ## Check --profile argument and credential handling
	@scripts/profile-launcher-test.sh

.PHONY: tui-shipment
tui-shipment: ## Package the native TUI: build/tui-erlang-shipment + bin/loom
	@python3 scripts/shipment.py tui
	@$(MAKE) _package-tui-shipment

# Only callers that just exported the TUI may use this staging recipe. Dist
# consumes release-client's export after its prerequisites finish, so the slim
# client and bundled client come from the same build without a second compile.
.PHONY: _package-tui-shipment
_package-tui-shipment:
	@test -x packages/tui/build/erlang-shipment/entrypoint.sh
	@mkdir -p bin build
	@rm -f bin/loom-tui
	@rm -rf build/tui-erlang-shipment
	@cp -R packages/tui/build/erlang-shipment build/tui-erlang-shipment
	@mkdir -p build/tui-erlang-shipment/bin build/tui-erlang-shipment/share/diagnostics/ebin
	@cp scripts/profile-launcher.sh build/tui-erlang-shipment/share/diagnostics/profile-launcher.sh
	@cp scripts/observer.sh build/tui-erlang-shipment/share/diagnostics/observer.sh
	@cp scripts/platform.sh build/tui-erlang-shipment/share/platform.sh
	@erlc -o build/tui-erlang-shipment/share/diagnostics/ebin scripts/mem_report.erl
	@printf '%s\n' '#!/usr/bin/env bash' \
		'# Generated by `make tui-shipment`. Attach the bundled census to a profile node.' \
		'set -euo pipefail' \
		'here="$$(CDPATH= cd -- "$$(dirname -- "$$0")" && pwd -P)"' \
		'root="$$(dirname "$$here")"' \
		'node="$${1:?usage: loom-profile <node> <cookie-home> [label]}"' \
		'cookie_home="$${2:?usage: loom-profile <node> <cookie-home> [label]}"' \
		'label="$${3:-live}"' \
		'[ -r "$$cookie_home/.erlang.cookie" ] || { echo "loom-profile: cookie file is unreadable" >&2; exit 2; }' \
		'source "$$root/share/diagnostics/profile-launcher.sh"' \
		'operator_home="$${HOME:?loom-profile needs HOME}"' \
		'exec /usr/bin/env "HOME=$$cookie_home" erl -pa "$$root"/*/ebin "$$root/share/diagnostics/ebin" -name "loom_probe_$$$$_$$(loom_profile_random)@127.0.0.1" -env HOME "$$operator_home" -kernel inet_dist_use_interface '\''{127,0,0,1}'\'' -hidden -noshell -run mem_report main "$$node" "$$label" observe' \
		> build/tui-erlang-shipment/bin/loom-profile
	@chmod +x build/tui-erlang-shipment/bin/loom-profile
	@printf '%s\n' '#!/usr/bin/env bash' \
		'# Generated by `make tui-shipment`. Read daemon.profile for the client.' \
		'set -euo pipefail' \
		'here="$$(CDPATH= cd -- "$$(dirname -- "$$0")" && pwd -P)"' \
		'root="$$(dirname "$$here")"' \
		'config="$${1:?usage: loom-profile-config <catalogue>}"' \
		'exec erl -pa "$$root"/*/ebin -noshell -eval '"'"'case init:get_plain_arguments() of [Config] -> case file:read_file(Config) of {ok, Text} -> case tom:parse(Text) of {ok, Document} -> case tom:get_bool(Document, [<<"daemon">>, <<"profile">>]) of {ok, true} -> halt(0); _ -> halt(1) end; _ -> halt(1) end; _ -> halt(1) end; _ -> halt(2) end.'"'"' -extra "$$config"' \
		> build/tui-erlang-shipment/bin/loom-profile-config
	@chmod +x build/tui-erlang-shipment/bin/loom-profile-config
	@printf '%s\n' '#!/usr/bin/env bash' \
		'set -euo pipefail' \
		'# Generated by `make tui-shipment`. The shipment carries compiled' \
		'# BEAM files but not ERTS, so a compatible Erlang/OTP must be on PATH.' \
		'SCRIPT_DIR="$$(CDPATH= cd -- "$$(dirname -- "$$0")" && pwd -P)"' \
		': "$${LOOM_EXECUTABLE:=$$SCRIPT_DIR/loom}"' \
		'export LOOM_EXECUTABLE' \
		'LOOM_BUILD_VERSION="$(CLIENT_VERSION)"' \
		'LOOM_BUILD_COMMIT="$(BUILD_COMMIT)"' \
		'SHIPMENT="$$(dirname "$$SCRIPT_DIR")"' \
		'LOOM_BUILD_PLATFORM="$$(bash "$$SHIPMENT/share/platform.sh")"' \
		'export LOOM_BUILD_VERSION LOOM_BUILD_COMMIT LOOM_BUILD_PLATFORM' \
		'LOOM_PROFILE_TOOL="$$SHIPMENT/bin/loom-profile"' \
		'LOOM_PROFILE_CONFIG_READER="$$SHIPMENT/bin/loom-profile-config"' \
		'source "$$SHIPMENT/share/diagnostics/profile-launcher.sh"' \
		'unset LOOM_DAEMON_PROFILE' \
		'if [[ "$${1:-}" == observer ]]; then shift; exec "$$SHIPMENT/share/diagnostics/observer.sh" "$$@"; fi' \
		'loom_profile_consume client "$$@"' \
		'profile_args=()' \
		'profile_exec=()' \
		'if (( LOOM_PROFILE_ENABLED == 1 )); then profile_args=(-name "$$LOOM_PROFILE_NODE" +Muatags true -env HOME "$$LOOM_PROFILE_ORIGINAL_HOME" -kernel inet_dist_use_interface '\''{127,0,0,1}'\''); profile_exec=(/usr/bin/env "HOME=$$LOOM_PROFILE_COOKIE_HOME" "LOOM_DAEMON_PROFILE=1"); fi' \
		'exec $${profile_exec[@]+"$${profile_exec[@]}"} erl +Bd -pa "$$SHIPMENT"/*/ebin $${profile_args[@]+"$${profile_args[@]}"} -eval '\''tui@@main:run(tui)'\'' -noshell -extra $${LOOM_PROFILE_ARGS[@]+"$${LOOM_PROFILE_ARGS[@]}"}' \
		> build/tui-erlang-shipment/bin/loom
	@chmod +x build/tui-erlang-shipment/bin/loom
	@printf '%s\n' '#!/bin/sh' \
		'LOOM_EXECUTABLE="$$(CDPATH= cd -- "$$(dirname -- "$$0")" && pwd -P)/loom"' \
		'export LOOM_EXECUTABLE' \
		'exec "$$(dirname "$$0")/../build/tui-erlang-shipment/bin/loom" "$$@"' > bin/loom
	@chmod +x bin/loom
	@echo "built build/tui-erlang-shipment and bin/loom"

# The seed is a prerequisite because a server booted without one registers
# no `code_mode` tool and says so only in its log; a drive against such a
# server reads as a model that cannot find code mode, which has misled a
# session more than once. The seed script is the one step allowed the
# network, and it is a no-op once the seed builds offline.
.PHONY: server-shipment
server-shipment: codemode-seed ## Package the server: build/erlang-shipment + bin/loomd (needs erl to run)
	@python3 scripts/shipment.py client
	@mkdir -p bin build
	@rm -f bin/loom-server
	@rm -rf build/erlang-shipment
	@cp -R packages/client/build/erlang-shipment build/erlang-shipment
	@printf '%s\n' '#!/bin/sh' \
		'# Generated by `make server-shipment`. Runs the exported erlang' \
		'# shipment; needs an installed Erlang/OTP on PATH (shipments bundle' \
		'# compiled BEAM files, not the runtime system).' \
		'if [ "$${1:-}" = observer ]; then shift; exec "$$(dirname "$$0")/../scripts/observer.sh" "$$@"; fi' \
		'LOOM_BUILD_VERSION="$(SERVER_VERSION)"' \
		'LOOM_BUILD_COMMIT="$(BUILD_COMMIT)"' \
		'LOOM_BUILD_PLATFORM="$(shell scripts/platform.sh)"' \
		'export LOOM_BUILD_VERSION LOOM_BUILD_COMMIT LOOM_BUILD_PLATFORM' \
		'# Trusted TLS distribution is opt-in (protocol-change/078). The VM must be' \
		'# booted with these flags before any Gleam runs, so the operator names the' \
		'# options file `loomd distribution options` wrote. Unset, nothing changes.' \
		'if [ -n "$${LOOM_DISTRIBUTION_OPTFILE:-}" ]; then' \
		'  ERL_FLAGS="$${ERL_FLAGS:+$$ERL_FLAGS }-proto_dist inet_tls -ssl_dist_optfile \"$$LOOM_DISTRIBUTION_OPTFILE\" -kernel connect_all false"' \
		'  export ERL_FLAGS' \
		'fi' \
		'exec "$$(dirname "$$0")/../build/erlang-shipment/entrypoint.sh" run "$$@"' \
		> bin/loomd
	@chmod +x bin/loomd
	@echo "built build/erlang-shipment and bin/loomd"

# ------------------------------------------------------------- distribution
# The downloadable server: an OTP release with `include_erts`, so the
# machine that runs it needs no Erlang. rebar3/relx assembles it over the
# same erlang-shipment `server-shipment` exports, because Gleam has no
# release story of its own and the shipment is the one artifact that
# already has every dependency's ebin and priv in one place.
#
# A release is per-platform and cannot be otherwise: the copied ERTS and
# esqlite's `esqlite3_nif.so` are both native to the build host. `make
# release` refuses a GOOS/GOARCH that is not the host rather than
# producing a tree whose name lies about it. docs/distribution.md is the
# argument in full — mechanism, what it costs, and why the helper ships
# beside the release instead of inside it.
#
# A release also carries code mode: `bin/gleam` and `share/codemode-seed`
# beside the helper, found through `code:root_dir()` rather than PATH.
# That is half the download, so `DIST_CODEMODE=0` builds the lean 29 MB
# artifact for a deploy that will never write a program — and drops the
# seed from the prerequisites with it.
#
# To build: gleam, rebar3, erl, go, strip, and a prepared seed (`make
# codemode-seed`). To run what comes out: nothing.

.PHONY: release
release: ## Build the self-contained server into build/release/loom (needs rebar3 + a seed)
	@scripts/release.sh

.PHONY: release-smoke
release-smoke: ## Boot build/release/loom with no erl on PATH and prove it serves code mode
	@python3 scripts/with_timeout.py 180 -- bash scripts/release.sh --smoke

# The client gets the same treatment as the server: an OTP release with
# the runtime system copied in, so `loom` runs on a machine with no
# Erlang. The shipment (`make tui-shipment`) is not retired by it — a
# package manager that already provides Erlang wants the slim one.
.PHONY: release-client
release-client: ## Build the self-contained client into build/release/loom-client
	@scripts/release-client.sh

.PHONY: update-release-smoke
update-release-smoke: ## Exercise installed update and graceful restart using built bundles
	@python3 scripts/with_timeout.py 300 -- python3 scripts/update_release_smoke.py

.PHONY: release-client-smoke
release-client-smoke: ## Boot build/release/loom-client with no erl on PATH
	@scripts/release-client.sh --smoke

.PHONY: dist
dist: release release-smoke release-client release-client-smoke ## Package the server and both client tarballs
	@$(MAKE) _package-tui-shipment
	@scripts/dist.sh

# Everything a person needs to type `loom` in a directory: the seed, the
# self-contained server release, a client, and two launchers under
# $(PREFIX)/bin. PREFIX defaults to $$HOME/.local. INSTALL_CLIENT picks the
# client: `bundled` (default) is the self-contained release, `slim` is the
# shipment that runs on the host's own Erlang, which is what a package
# manager providing Erlang as a dependency wants. scripts/install.sh says
# what lands where and why each launcher is shaped as it is.
INSTALL_CLIENT ?= bundled
CLIENT_ARTIFACT := $(if $(filter slim,$(INSTALL_CLIENT)),tui-shipment,release-client)

# Use the freshly built updater so an older installed client can be upgraded.
# Serialize distribution prerequisites even under `make -j`: smoke tests load
# the release trees that their sibling prerequisites assemble.
UPDATE_ARGS ?=

.PHONY: update
update: ## Build this commit, install it, and gracefully restart the daemon (UPDATE_ARGS=flags)
	@$(MAKE) codemode-seed
	@$(MAKE) -j1 dist
	@build/release/loom-client/bin/loom update --from "$(CURDIR)/dist" --prefix "$(PREFIX)" --client "$(INSTALL_CLIENT)" $(UPDATE_ARGS)

.PHONY: install
install: codemode-seed release $(CLIENT_ARTIFACT) ## Install loom and loomd under PREFIX (INSTALL_CLIENT=bundled|slim)
	@PREFIX="$(PREFIX)" LOOM_CLIENT="$(INSTALL_CLIENT)" scripts/install.sh

# Keep diagnostics opt-in and serialize the seed before release assembly.
.PHONY: install-debug
install-debug: ## Install with BEAM debug info, unstripped ERTS, and OTP profiling tools
	@$(MAKE) codemode-seed
	@$(MAKE) release $(CLIENT_ARTIFACT) DIST_DEBUG=1 DIST_STRIP_ERTS=0
	@PREFIX="$(PREFIX)" LOOM_CLIENT="$(INSTALL_CLIENT)" scripts/install.sh

# ------------------------------------------------------------------- running

WORKSPACE ?= .
STATE_DIR ?= $(CURDIR)/build/dev/state

# Build identity for the two `run-*` targets, exported so a development daemon
# or client reports which build it is the same way an installed one does
# (#392). The version is the package's own, matching what scripts/install.sh
# and scripts/release.sh read; the commit comes from scripts/build-commit.sh, which
# also reads a `git archive` tree and falls back to `unknown` so a tree
# without git metadata, or without git at all, still builds.
SERVER_VERSION := $(shell sed -n 's/^version *= *"\(.*\)"/\1/p' packages/client/gleam.toml | head -1)
CLIENT_VERSION := $(shell sed -n 's/^version *= *"\(.*\)"/\1/p' packages/tui/gleam.toml | head -1)
BUILD_COMMIT := $(shell scripts/build-commit.sh)

.PHONY: print-build-commit
print-build-commit: ## Print the commit a build of this tree reports
	@echo $(BUILD_COMMIT)

.PHONY: run-server
run-server: binaries ## Run the daemon from source: [STATE_DIR=path] [ARGS=--best-effort]
	@export LOOM_BUILD_VERSION="$(SERVER_VERSION)" LOOM_BUILD_COMMIT="$(BUILD_COMMIT)"; \
		cd packages/client && gleam run -m client -- \
		--state-dir "$(abspath $(STATE_DIR))" \
		--helper "$(abspath bin/loom-exec)" $(ARGS)

.PHONY: run-tui
run-tui: binaries server-shipment ## Start a session on a development daemon: [STATE_DIR=path] [WORKSPACE=dir] [SESSION=id]; remote: ADDR=ws://host:port/v2/sessions/id/ws TOKEN_FILE=path
	@export LOOM_BUILD_VERSION="$(CLIENT_VERSION)" LOOM_BUILD_COMMIT="$(BUILD_COMMIT)"; \
	if [ -n "$(ADDR)" ]; then \
		test -n "$(SESSION)" && test -n "$(TOKEN_FILE)" || { \
			echo "remote attachment requires SESSION=id and TOKEN_FILE=path" >&2; exit 1; }; \
		./bin/loom --addr "$(ADDR)" --session "$(SESSION)" --token-file "$(TOKEN_FILE)"; \
	else \
		set -- --state-dir "$(abspath $(STATE_DIR))" --workspace "$(abspath $(WORKSPACE))" \
			--server "$(abspath bin/loomd)"; \
		if [ -n "$(SESSION)" ]; then set -- "$$@" --session "$(SESSION)"; fi; \
		./bin/loom "$$@"; \
	fi

.PHONY: bench-tui
bench-tui: ## Benchmark the TUI frame-rendering hot paths
	@cd packages/tui && gleam dev

# The server's per-step hot paths over a real session store: branch scan
# and decode, projection, the threshold estimate, and the provider request
# encode. Point DB at a copy of a session .db, never at a live daemon's
# file: the session layer takes a writer lease on open.
.PHONY: bench-server
bench-server: ## Benchmark the server's per-step hot paths (DB=<copy of a session .db>)
	@test -n "$(DB)" || { echo "usage: make bench-server DB=<copy of a session .db>"; exit 2; }
	@cd packages/client && gleam dev -- "$(DB)"

# Startup time and resident memory of the self-contained releases: daemon cold
# boot, client cold start and attach to the first frame, a one-shot command,
# the daemon's growth per session, and a client opening a long real session.
# It rebuilds both releases first, because a measurement of a stale release
# is a measurement of the wrong commit. DB is a session .db to copy for the
# long-session scenario; BENCH_ARGS passes --runs, --only, --label and
# --compare through. scripts/bench_startup_memory.py says how each number is
# taken.
.PHONY: bench-startup-memory
bench-startup-memory: ## Time and weigh daemon and client startup (DB=<session .db>)
	@$(MAKE) -j1 codemode-seed release release-client
	@python3 scripts/bench_startup_memory.py --db "$(DB)" $(BENCH_ARGS)

# The exec helper pool against the real `loom-exec` under the real jail: spawn
# to ready, warm round trip, the first wide batch, cancel to settle, a flood,
# a leak census and resident memory, one JSON line per probe in
# packages/broker/build/bench-exec.jsonl (LOOM_BENCH_OUT=path to move it).
# It takes about half a minute and spawns real jails, so the module does nothing
# unless LOOM_BENCH_EXEC=1, which this target sets.
.PHONY: bench-exec
bench-exec: sandbox ## Benchmark the exec helper pool against the real helper (LOOM_BENCH_OUT=path)
	@LOOM_BENCH_EXEC=1 LOOM_TEST_TIMEOUT_SECONDS="$${LOOM_TEST_TIMEOUT_SECONDS:-600}" \
		bash scripts/test.sh broker --match broker@bench_exec_test:

# Response latency without the Linux-only census and fault-injection probes.
# PlatformEnforcement is the same demand the ordinary server uses.
.PHONY: bench-tool-latency
bench-tool-latency: sandbox ## Measure cold/warm jailed commands and response sizes (LOOM_BENCH_OUT=path)
	@LOOM_BENCH_EXEC=latency LOOM_TEST_TIMEOUT_SECONDS="$${LOOM_TEST_TIMEOUT_SECONDS:-600}" \
		bash scripts/test.sh broker --match broker@bench_exec_test:

.PHONY: dev
dev: ## Build a scratch daemon and start a session on it (interactive)
	@scripts/dev.sh

# -------------------------------------------------------------- the sandbox

.PHONY: sandbox
sandbox: ## Build the loom-exec sandbox helper binary
	@scripts/go-build.sh $(GO_PKG) ./cmd/loom-exec $(HELPER)
	@echo "built $(HELPER)"

.PHONY: git-cow
git-cow: ## Build the pinned git-cow into build/git-cow, the copier a release ships beside loom-exec
	@scripts/build-git-cow.sh build/git-cow

.PHONY: sandbox-test
sandbox-test: ## Vet, build, and test the Go sandbox package
	@cd $(GO_PKG) && go vet ./... && go build ./... && \
		python3 ../../scripts/with_timeout.py 1200 -- go test -timeout 10m ./...

# The microVM launcher (ADR-022). loom-vm is CGO-free and builds anywhere;
# the go-microvm runner links libkrun with cgo, so it is built from the same
# module version loom-vm imports and, on macOS, codesigned with the
# Hypervisor.framework entitlement or HVF refuses it. KRUN_PREFIX locates
# libkrun's headers and libraries and KRUN_LIBDIR the directory holding the
# library itself. macOS takes Homebrew's prefix. Linux has no libkrun
# package, so `make vmm-libkrun` builds one into packages/vmm/build/libkrun,
# and the runner links it through pkg-config.
ifeq ($(shell uname -s),Linux)
KRUN_PREFIX ?= $(CURDIR)/$(VMM_PKG)/build/libkrun
KRUN_LIBDIR ?= $(KRUN_PREFIX)/lib64
else
KRUN_PREFIX ?= $(shell brew --prefix 2>/dev/null || echo /usr/local)
KRUN_LIBDIR ?= $(KRUN_PREFIX)/lib
endif

.PHONY: vmm
vmm: ## Build the loom-vm microVM launcher into packages/vmm/build
	@scripts/go-build.sh $(VMM_PKG) ./cmd/loom-vm $(VMM_PKG)/build/loom-vm

# Linux only: libkrun from source at the tag go-microvm pins, which takes a
# few minutes and a Rust toolchain (rustup, in the work directory, when cargo
# is not on PATH). Its downloads stay in packages/vmm/build/libkrun-work.
.PHONY: vmm-libkrun
vmm-libkrun: ## Build libkrun into packages/vmm/build/libkrun (Linux)
	@$(VMM_PKG)/guest/build-libkrun.sh $(KRUN_PREFIX)

.PHONY: vmm-runner
vmm-runner: ## Build (and on macOS codesign) the go-microvm runner loom-vm boots with
	@cd $(VMM_PKG) && CGO_ENABLED=1 CGO_CFLAGS="-I$(KRUN_PREFIX)/include" \
		CGO_LDFLAGS="-L$(KRUN_LIBDIR)" PKG_CONFIG_PATH="$(KRUN_LIBDIR)/pkgconfig" \
		go build -trimpath \
		-o build/go-microvm-runner github.com/stacklok/go-microvm/runner/cmd/go-microvm-runner
	@if [ "$$(uname -s)" = Darwin ]; then \
		codesign --entitlements $(VMM_PKG)/runner.entitlements -s - --force \
			$(VMM_PKG)/build/go-microvm-runner; fi

# The stock libkrunfw has no Landlock (ADR-022, D3). This builds the guest
# kernel with it and bundles it into the library loom-vm loads through
# --firmware-dir: a macOS dylib, with the kernel built in a podman container
# (PODMAN_CONNECTION, default loom-build), or a Linux libkrunfw.so.5 for this
# machine's architecture, with the kernel built natively. It takes tens of
# minutes and caches its downloads in packages/vmm/build/firmware-work.
.PHONY: vmm-firmware
vmm-firmware: ## Build libkrunfw with Landlock into packages/vmm/build/firmware
	@$(VMM_PKG)/guest/build-libkrunfw.sh $(VMM_PKG)/build/firmware

# The guest root (packages/vmm/guest/Dockerfile) for the host's architecture.
# `make release` cannot cross-compile, so the image builds natively: inside
# the arm64 podman machine named by VMM_BUILD_CONNECTION on macOS, and with
# the local podman on Linux, as linux/amd64 or linux/arm64 to match the host.
# The runtime stage's filesystem is exported to packages/vmm/build/guest-root,
# which `loom-vm run --root-dir` boots. The old root is removed first so that
# a rebuild never layers new files over stale ones. Boot a copy, not this
# directory, because the guest writes into its root in place. Clone with
# `cp -cRp` on macOS: without -p, cp applies the umask to directory modes and
# /tmp loses its world-write bit. On Linux, `cp -a` keeps them.
#
# VMM_PODMAN_FLAGS go to every podman call. Ubuntu 24.04's podman 4.9 with
# its runc 1.3 refuses the Dockerfile's cache mounts ("bind mounts cannot
# have any filesystem-specific options applied"); `apt-get install crun` and
# VMM_PODMAN_FLAGS='--runtime crun' build it.
ifeq ($(shell uname -s),Darwin)
VMM_BUILD_CONNECTION ?= loom-build
VMM_PODMAN           := podman --connection $(VMM_BUILD_CONNECTION) $(VMM_PODMAN_FLAGS)
VMM_GUEST_PLATFORM   ?= linux/arm64
else
VMM_PODMAN           := podman $(VMM_PODMAN_FLAGS)
VMM_GUEST_PLATFORM   ?= linux/$(subst x86_64,amd64,$(subst aarch64,arm64,$(shell uname -m)))
endif
VMM_GUEST_IMAGE      ?= localhost/loom-vmm-guest-root:dev
VMM_GUEST_ROOT       := $(VMM_PKG)/build/guest-root
# The image labels `loom-vm setup` reads. A developer build is version "dev"
# at the checkout's commit; the release workflow passes the tag.
VMM_GUEST_REVISION   ?= $(shell git rev-parse HEAD)
VMM_GUEST_VERSION    ?= dev

.PHONY: vmm-guest-root
vmm-guest-root: ## Build the guest root for this host into packages/vmm/build/guest-root (podman)
	$(VMM_PODMAN) build --platform $(VMM_GUEST_PLATFORM) \
		--target runtime -t $(VMM_GUEST_IMAGE) \
		--build-arg LOOM_REVISION=$(VMM_GUEST_REVISION) \
		--build-arg LOOM_VERSION=$(VMM_GUEST_VERSION) \
		-f $(VMM_PKG)/guest/Dockerfile .
	@set -e; \
	ctr=$$($(VMM_PODMAN) create $(VMM_GUEST_IMAGE) /bin/true); \
	trap '$(VMM_PODMAN) rm -f '"$$ctr"' >/dev/null' EXIT; \
	rm -rf $(VMM_GUEST_ROOT); mkdir -p $(VMM_GUEST_ROOT); \
	$(VMM_PODMAN) export "$$ctr" | tar -xp -C $(VMM_GUEST_ROOT); \
	echo "exported $(VMM_GUEST_ROOT)"

# The developer path to a manifest: `loom-vm setup --from-build` records where
# the targets above put their output, under $LOOM_VM_HOME (default
# ~/.loom/vm), without copying anything. A user who builds nothing runs
# `loom-vm setup --release TAG` instead (docs/distribution.md).
.PHONY: vmm-install-dev
vmm-install-dev: vmm ## Write loom-vm's manifest for the packages/vmm/build tree (LOOM_VM_HOME)
	@$(VMM_PKG)/build/loom-vm setup --from-build $(VMM_PKG)/build --lib-dir $(KRUN_LIBDIR)

.PHONY: vmm-test
vmm-test: ## Vet, build, and test the Go microVM launcher and the firmware script
	@cd $(VMM_PKG) && go vet ./... && go build ./... && go test ./...
	@$(VMM_PKG)/guest/build-libkrunfw-test.sh
	@$(VMM_PKG)/guest/loom-guest-init-test.sh

.PHONY: selftest
selftest: sandbox ## Probe this kernel's enforcement layers (ENFORCED/SKIPPED per probe)
	@./$(HELPER) --self-test

# The provider fixture brackets real bash calls through a shipped daemon and
# a TLS orchestrator/executor pair. Build the shipment first; short and delayed
# workloads are selected with LOOM_BENCH_TOOLS_WORKLOAD=delayed.
.PHONY: bench-tool-roundtrip
bench-tool-roundtrip: sandbox server-shipment ## Measure complete local and distributed tool responses
	@install -m 0755 $(HELPER) bin/loom-exec
	@LOOM_BENCH_TOOLS=1 LOOM_BOOTSTRAP_E2E_SERVER="$(CURDIR)/bin/loomd" \
		LOOM_TEST_PROVIDER_KEY=loom-provider-fixture-key \
		bash scripts/test.sh client --match client@bench_tool_roundtrip_test:

# ---------------------------------------------------------------- end to end

# The standalone executor boots with no harness: packages/executor depends on
# broker and core and not on client, and its entrypoint prints the version
# census as one JSON line, runs `true` jailed through the service, drains and
# exits 0. The target asserts the exit status and the one census line.
.PHONY: executor-smoke
executor-smoke: sandbox ## Boot the standalone executor against the real helper: one census line, a jailed run, a clean drain
	@out=$$(mktemp) && \
		( cd packages/executor && LOOM_EXEC_HELPER="$(abspath $(HELPER))" gleam run ) > $$out; \
		status=$$?; cat $$out; \
		lines=$$(grep -c '^{"service":' $$out); rm -f $$out; \
		if [ $$status -ne 0 ]; then echo "executor-smoke: exit $$status" >&2; exit 1; fi; \
		if [ $$lines -ne 1 ]; then echo "executor-smoke: expected one census line, saw $$lines" >&2; exit 1; fi; \
		echo "executor-smoke: ok"

.PHONY: e2e
e2e: sandbox ## Run the jailed end-to-end acceptance against the real helper
	@bash scripts/test.sh conformance

# These are focused daemon fixtures, not a substitute for shipped-artifact
# acceptance. Each module retains its own watchdog and stops the target on
# failure; LOOM_TEST_TIMEOUT_SECONDS overrides the 180-second per-module budget.
.PHONY: e2e-multiplayer
e2e-multiplayer: sandbox ## Run the multiplayer fixture suite against the real helper
	@set -e; for filter in \
		client@tui_e2e_test: \
		client@tui_multiplayer_test: \
		client@tui_v2_persisted_test: \
		client@tui_approval_effect_test: \
		client@daemon_fault_containment_test:; do \
		LOOM_TEST_TIMEOUT_SECONDS="$${LOOM_TEST_TIMEOUT_SECONDS:-180}" \
			bash scripts/test.sh client --match "$$filter"; \
	done

.PHONY: soak-daemon
soak-daemon: sandbox ## Run the bounded real-daemon lifecycle soak fixture
	@LOOM_TEST_TIMEOUT_SECONDS="$${LOOM_TEST_TIMEOUT_SECONDS:-180}" \
		bash scripts/test.sh client --match client@daemon_soak_test:

.PHONY: e2e-client-bootstrap
e2e-client-bootstrap: binaries server-shipment ## Start, detach, and reuse the real local server through the native TUI bootstrap
	@bash scripts/e2e_client_bootstrap.sh

.PHONY: conformance
conformance: sandbox ## Run the shared suites (storage conformance + wiring + e2e)
	@bash scripts/test.sh conformance

.PHONY: codemode-seed
codemode-seed: ## Prepare the offline package cache code-mode builds clone
	@scripts/codemode_seed.sh

.PHONY: lsp-seed
lsp-seed: ## Download workspace package dependencies before offline LSP use
	@.github/scripts/hex_retry.sh bash scripts/lsp_seed.sh

.PHONY: e2e-codemode
e2e-codemode: sandbox codemode-seed ## Code-mode end to end: jailed build, real satellite, real cap call
	@bash scripts/test.sh codemode

.PHONY: eval-run
eval-run: ## Run or report an evaluation plan: make eval-run ARGS="run plan.json --tasks T --arms A"
	cd packages/eval && gleam run -m eval/run_cli -- $(ARGS)

.PHONY: e2e-evolution
e2e-evolution: binaries codemode-seed ## Author, test, approve, replace and roll back one real session
	@LOOM_EVOLUTION_E2E=1 LOOM_TEST_TIMEOUT_SECONDS=720 \
		bash scripts/test.sh client --match client@evolution_acceptance_test:
	@LOOM_EVOLUTION_E2E=1 LOOM_TEST_TIMEOUT_SECONDS=720 \
		bash scripts/test.sh client --match client@evolution_program_acceptance_test:
	@LOOM_EVOLUTION_E2E=1 LOOM_TEST_TIMEOUT_SECONDS=720 \
		bash scripts/test.sh client --match client@evolution_prompt_acceptance_test:
	@LOOM_EVOLUTION_E2E=1 LOOM_TEST_TIMEOUT_SECONDS=720 \
		bash scripts/test.sh client --match client@live_upgrade_acceptance_test:

# Remote evolution against two shipped daemons: a session registered on an
# executor proposes, tests, selects and invokes an extension and a program, and
# a restarted executor stages the selection again. The executor compiles every
# candidate, so the target builds the helper, the shipment and the code-mode
# seed first. A host without one of them prints a SKIP line and passes.
.PHONY: e2e-evolution-remote
e2e-evolution-remote: sandbox codemode-seed server-shipment ## Propose, select and invoke on an executor session
	@install -m 0755 $(HELPER) bin/loom-exec
	@LOOM_BOOTSTRAP_E2E_SERVER="$(CURDIR)/bin/loomd" \
		LOOM_TEST_PROVIDER_KEY=loom-provider-fixture-key \
		LOOM_TEST_TIMEOUT_SECONDS=720 \
		bash scripts/test.sh client --match client@evolution_remote_acceptance_test:

# ------------------------------------------------------------- the signoff
# The merge gate on a developer's own machines instead of hosted runners:
# every lane is a CI job's exact command, run in parallel on one checkout,
# and the verdict lands as a `signoff/<platform>` commit status that the
# main ruleset requires. scripts/signoff.sh says what runs and why.

.PHONY: signoff
signoff: ## Run this platform's gate in parallel and post signoff/<platform> (SIGNOFF_ARGS=--dry-run)
	@bash scripts/signoff.sh $(SIGNOFF_ARGS)

.PHONY: signoff-remote
signoff-remote: ## Run the gate for HEAD in a fresh container on LOOM_SIGNOFF_HOST and post its signoff (LOOM_SIGNOFF_UNGATED=1 to send the driver)
	@bash scripts/signoff_remote.sh $(SIGNOFF_ARGS)

# ------------------------------------------------------------ the simulator

SOAK_SEEDS ?= 2000
SOAK_FROM  ?= 1
# Seeds per chunk. The soak is one test-runner invocation: the suite yields
# one timeout-bounded test per chunk (simulation_test:soak_test_), so no chunk
# trips eunit's per-test timeout and a failure names its seed range.
SOAK_CHUNK ?= 50

# Replay just one generated case, without running unrelated conformance tests.
SIM_SEED ?= 1
.PHONY: replay-simulation
replay-simulation: ## Replay one session simulation seed (SIM_SEED=n)
	@case '$(SIM_SEED)' in ''|*[!0-9]*) echo 'SIM_SEED must be a non-negative integer' >&2; exit 2;; esac
	@LOOM_SOAK_FROM=$(SIM_SEED) LOOM_SOAK_SEEDS=1 \
		bash scripts/test.sh conformance --match conformance@simulation_test:soak_test

# The soak names its test for the same reason `replay-simulation` does:
# `LOOM_SOAK_SEEDS` is read by exactly one test, and an unmatched invocation
# would run the whole conformance package and charge its seed-independent
# tests to the seed window. The outer watchdog is set above the per-chunk
# allowance (20 seconds a seed, as in simulation_test) plus a margin, since a
# run killed there reports nothing at all.
.PHONY: soak
soak: ## Long deterministic-simulation run (SOAK_SEEDS=n SOAK_FROM=n SOAK_CHUNK=n)
	@LOOM_SOAK_SEEDS=$(SOAK_SEEDS) LOOM_SOAK_FROM=$(SOAK_FROM) \
		LOOM_SOAK_CHUNK=$(SOAK_CHUNK) \
		LOOM_TEST_TIMEOUT_SECONDS="$${LOOM_TEST_TIMEOUT_SECONDS:-$$(( $(SOAK_SEEDS) * 20 + 600 ))}" \
		bash scripts/test.sh conformance \
		--match conformance@simulation_test:soak_test

# The daemon simulation is bounded by wall clock instead of by a seed count.
# A daemon seed opens a real SQLite catalogue on a real directory and starts
# several daemon incarnations, so what it costs depends on the machine's file
# system and on what the schedules drew: a seed count would buy an amount of
# lane time nobody can predict from the number. The budget says how long to
# keep drawing, and the run reports how many seeds fit.
#
# The whole budget is spent in one invocation. The suite is a generator that
# asks eunit for a deadline covering the budget and the corroboration tail,
# so there is no per-test timeout to stay under and no seed range to hand
# from one invocation to the next. The outer watchdog is set above the same
# sum, since a run that has to be killed there reports nothing at all.
SOAK_DAEMON_BUDGET_SECONDS ?= 120
SOAK_DAEMON_FROM           ?= 1

.PHONY: soak-daemon-sim
soak-daemon-sim: ## Wall-clock-budgeted daemon simulation (SOAK_DAEMON_BUDGET_SECONDS=n SOAK_DAEMON_FROM=n)
	@LOOM_DAEMON_SOAK_SECONDS=$(SOAK_DAEMON_BUDGET_SECONDS) \
		LOOM_DAEMON_SOAK_FROM=$(SOAK_DAEMON_FROM) \
		LOOM_TEST_TIMEOUT_SECONDS="$${LOOM_TEST_TIMEOUT_SECONDS:-$$(( $(SOAK_DAEMON_BUDGET_SECONDS) + 600 ))}" \
		bash scripts/test.sh conformance \
		--match conformance@simulation_daemon_soak_test:

# The project simulation drives a Jev pass in the real project actor. A seed
# takes a few hundredths of a second, so the soak is a seed count.
SOAK_PROJECT_SEEDS ?= 5000
SOAK_PROJECT_FROM  ?= 1

.PHONY: soak-project-sim
soak-project-sim: ## Long project simulation run (SOAK_PROJECT_SEEDS=n SOAK_PROJECT_FROM=n)
	@LOOM_PROJECT_SOAK_SEEDS=$(SOAK_PROJECT_SEEDS) \
		LOOM_PROJECT_SOAK_FROM=$(SOAK_PROJECT_FROM) \
		LOOM_TEST_TIMEOUT_SECONDS="$${LOOM_TEST_TIMEOUT_SECONDS:-$$(( $(SOAK_PROJECT_SEEDS) + 600 ))}" \
		bash scripts/test.sh conformance \
		--match conformance@simulation_project_test:soak_test

.PHONY: replay-project-sim
replay-project-sim: ## Replay one project simulation seed (SIM_SEED=n)
	@$(MAKE) --no-print-directory soak-project-sim \
		SOAK_PROJECT_SEEDS=1 SOAK_PROJECT_FROM=$(SIM_SEED)

# ---------------------------------------------------------------- utilities

.PHONY: deps
deps: ## Download dependencies for every package
	@set -e; for p in $(PACKAGES) $(JS_PACKAGES); do \
		echo "==> $$p"; (cd packages/$$p && gleam deps download); \
	done
	@cd $(GO_PKG) && go mod download

.PHONY: gen-sql
gen-sql: ## Regenerate parrot-generated SQL modules (needs sqlite3; ADR-004)
	@scripts/gen-sql.sh

.PHONY: gen-prelude
gen-prelude: ## Regenerate tools/prelude from packages/cap (needs gleam)
	@scripts/gen-prelude.sh

.PHONY: prelude-check
prelude-check: ## Check tools/prelude against packages/cap (no toolchain needed)
	@scripts/gen-prelude.sh --check
	@scripts/gen-prelude.sh --self-test

.PHONY: gen-client
gen-client: ## Build web_client's bundle and the page's stylesheet into web_view's priv (needs the network once)
	@scripts/web_assets.sh

.PHONY: gen-css
gen-css: gen-client ## The page's stylesheet is built with the bundle: see gen-client

.PHONY: client-check
client-check: ## Check web_view's built assets against their sources (no toolchain, no network)
	@scripts/web_assets.sh --check
	@scripts/web_assets.sh --self-test

.PHONY: css-check
css-check: client-check ## The stylesheet is gated with the bundle: see client-check

.PHONY: docs
docs: ## Build HexDocs-style API documentation for every Gleam package
	@set -e; for p in $(PACKAGES); do \
		echo "==> $$p"; (cd packages/$$p && gleam docs build); \
	done

.PHONY: lint
lint: ## Run Loom's own lint (house rules; R0/R2/R4/R6/R10/R13-R16 gate, see scripts/lint.sh)
	@scripts/lint.sh

.PHONY: lint-%
lint-%: ## Lint one package's src, e.g. make lint-core
	@scripts/lint.sh packages/$*/src

.PHONY: doc-check
doc-check: ## Check the doc graph (coverage, AGENTS.md mirror, staleness, citations)
	@scripts/doc_check.sh

# ---------------------------------------------------------------- the image

DOCKER_IMAGE ?= loom-runtime:dev

.PHONY: docker-image
docker-image: ## Build the runnable loomd image (BuildKit; DOCKER_IMAGE=name:tag)
	@DOCKER_BUILDKIT=1 docker build -t "$(DOCKER_IMAGE)" .

.PHONY: docker-smoke
docker-smoke: ## Build the image, boot it, run a client command and the self-test, then stop it
	@bash scripts/docker_smoke.sh "$(DOCKER_IMAGE)"

.PHONY: docker-distributed-smoke
docker-distributed-smoke: ## Bring up docker/distributed (orchestrator + executor), check both run a TLS node, tear down; skips without Docker
	@bash scripts/distributed_smoke.sh "$(DOCKER_IMAGE)"

.PHONY: harbor-test
harbor-test: ## Unit-test the Harbor agent adapter (integrations/harbor); skips without uv, not part of make check
	@bash scripts/harbor_test.sh

.PHONY: clean
clean: ## Remove build artifacts
	@rm -rf packages/*/build $(HELPER) bin build dist
	@echo "cleaned"

.PHONY: loc
loc: ## Report source and test line counts per package
	@for p in $(PACKAGES); do \
		src=$$(find packages/$$p/src -name '*.gleam' 2>/dev/null | xargs cat 2>/dev/null | wc -l); \
		tst=$$(find packages/$$p/test -name '*.gleam' 2>/dev/null | xargs cat 2>/dev/null | wc -l); \
		printf '%-12s src %6s  test %6s\n' "$$p" "$$src" "$$tst"; \
	done
	@go_src=$$(find $(GO_PKG) -name '*.go' | xargs cat | wc -l); \
		printf '%-12s src %6s\n' sandbox "$$go_src"

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z0-9_%-]+:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

.PHONY: release-tag
release-tag: ## Preview a release tag; TAG=vX.Y.Z RELEASE_ARGS=--push publishes the tag
	@test -n "$(TAG)" || { echo "usage: make release-tag TAG=vX.Y.Z [RELEASE_ARGS=--push]" >&2; exit 1; }
	python3 scripts/release-tag.py "$(TAG)" $(RELEASE_ARGS)

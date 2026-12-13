# scripts/signoff/Dockerfile — the toolchain a containerised signoff runs
# against, built to match .github/actions/setup-toolchain/action.yml
# exactly rather than to whatever the base image happens to carry.
#
# Why this exists. `make signoff-remote` used to clone once into
# ~/loom-signoff and re-fetch for every run, so anything a run left behind
# — a shipment directory, a stale build/ tree — was inherited by the next
# run and could make its prep step refuse to overwrite what was there
# (PR #378, 2026-09-13). This image carries only the toolchain; the
# working tree is a fresh clone made fresh for every container (see
# scripts/signoff_remote.sh), so there is nothing left in the checkout for
# a later run to trip over. What *does* persist on purpose is named
# below, and it is exactly two things: the Hex/gleam package cache and
# the Go module cache, both mounted from named Docker volumes, because
# resolving either from cold on every run trips Hex's per-address rate
# limit (issue #248) inside minutes, the way the very first parallel
# `make signoff` run did.
#
# Versions are read out of .github/workflows/ci.yml and
# .github/actions/setup-toolchain/action.yml, not guessed: this file
# tracks GLEAM_VERSION, OTP_VERSION, REBAR3_VERSION and
# GO_VERSION from there, and a bump to any of those is a deliberate edit
# here, not something this build discovers on its own the way a
# `latest`-tagged base image would.
#
# The base image is ubuntu:24.04, matching runs-on: ubuntu-24.04 in
# ci.yml — the jail job whose enforcement-expectations this container is
# held to. The remote box itself runs Ubuntu 22.04 (kernel 5.15); only
# the kernel crosses that boundary; the toolchain's userland is CI's, not
# the host's, which is the whole point of building an image instead of
# reusing what happens to be installed on the box.
FROM ubuntu:24.04

# GLEAM_VERSION is the final 1.19.0 release. Its tag already
# carries gleam-lang/gleam#6246's fix for issue #248 (path dependencies
# re-resolving through the Hex API on every invocation), which 1.18.1
# took as a cherry-picked commit. The released 1.18.1 binary silently
# healed a stale path-dependency line in manifest.toml that the fixed
# compiler refuses to touch, which is what turned PR #378's manifest
# drift into a red run instead of a quiet no-op. This image still builds
# the compiler from source, because the maintained patches in
# scripts/toolchain/gleam are applied to the tag.
ARG OTP_VERSION=29.0.5
ARG REBAR3_VERSION=3.27.0
ARG GLEAM_VERSION=1.19.0
ARG GO_VERSION=1.26.3
ARG NODE_VERSION=22.24.0
ARG NODE_SHA256=d97f6cf3dcda8aac8401ffc168b0e6b6debb387a10816752e40e4bc88de33fa2

ENV DEBIAN_FRONTEND=noninteractive

# build-essential, pkg-config and libssl-dev are here for esqlite's C NIF
# (ADR-002, rebar3 needs a compiler on PATH to build it) and for Cargo
# building Gleam from source below. bubblewrap is the sandbox's own
# namespace-and-mount layer (packages/sandbox/CLAUDE.md: "bwrap owns all
# namespace and mount work"); sqlite3 is the CLI the storage package's
# tests shell out to; ripgrep backs the code-mode search tool; python3
# runs scripts/*.py and the scripts/ unittest suite; git, ca-certificates,
# curl and openssh-client are what a fresh clone and a Hex/GitHub fetch
# need. tmux is packages/client/test/support/terminal.gleam's own
# dependency for driving a real terminal — without it that suite
# declares a skip rather than failing, which is honest but would mean
# the container never actually proves what the bare host and the hosted
# jail both do. Node is not taken from apt; the Node step below says why.
RUN apt-get update -qq && apt-get install -y --no-install-recommends \
		build-essential \
		pkg-config \
		libssl-dev \
		bubblewrap \
		sqlite3 \
		libsqlite3-dev \
		ripgrep \
		python3 \
		tmux \
		git \
		gnupg \
		ca-certificates \
		curl \
		openssh-client \
		locales \
		xz-utils \
	&& rm -rf /var/lib/apt/lists/* \
	&& locale-gen en_US.UTF-8
ENV LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

# --- Erlang/OTP + rebar3 ----------------------------------------------
# erlef/setup-beam, the action ci.yml uses, installs OTP from precompiled
# builds published for ubuntu-24.04 at builds.hex.pm — the same tarball
# this step fetches directly, so the binary in the image is the one CI
# actually runs, not a distribution package at whatever version Ubuntu
# ships. rebar3 is erlang/rebar3's self-contained release escript.
# The tarball unpacks one level deep as OTP-<version>/, matching what
# builds.hex.pm serves for every published OS/arch combination. Its
# Install script patches the absolute paths baked into the generated
# scripts (erl, erlc, ...) to match wherever it is run from, so the
# tarball has to land at its own final location first — extracting to a
# staging directory and asking Install for a different destination
# leaves it looking for an erts tree relative to the wrong root, which
# is exactly the "Bad location" error a first version of this step hit.
RUN curl -fsSL -o /tmp/otp.tar.gz \
		"https://builds.hex.pm/builds/otp/ubuntu-24.04/OTP-${OTP_VERSION}.tar.gz" \
	&& mkdir -p /usr/local/otp \
	&& tar -xzf /tmp/otp.tar.gz -C /usr/local/otp --strip-components=1 \
	&& rm /tmp/otp.tar.gz \
	&& (cd /usr/local/otp && ./Install -minimal /usr/local/otp) \
	&& for f in /usr/local/otp/bin/*; do ln -sf "$f" "/usr/local/bin/$(basename "$f")"; done \
	&& erl -noshell -eval 'io:format("~s~n",[erlang:system_info(otp_release)]), halt().'
RUN curl -fsSL -o /usr/local/bin/rebar3 \
		"https://github.com/erlang/rebar3/releases/download/${REBAR3_VERSION}/rebar3" \
	&& chmod +x /usr/local/bin/rebar3 \
	&& rebar3 --version

# --- Gleam, built from source with the same patches CI applies ---------
# This mirrors .github/actions/setup-toolchain/action.yml's
# "Build Gleam ... from source" step: clone the release tag at depth 1,
# apply every scripts/toolchain/gleam/*.patch in filename order with
# `git apply`, so a patch that no longer matches fails the build, then
# build gleam-bin —
# the workspace member that produces the `gleam` executable — in release
# mode. A Rust toolchain is needed for this step; it is not part of Loom's
# own build. The rust-analyzer layer below reuses the rustup this step
# installs, and is the only later layer that depends on it.
RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable
ENV PATH="/root/.cargo/bin:${PATH}"
COPY scripts/toolchain/gleam/ /opt/loom-gleam-patches/
RUN set -eux; \
	src=/tmp/gleam-src; \
	rm -rf "$src"; mkdir -p "$src"; \
	git -C "$src" init -q; \
	git -C "$src" remote add origin https://github.com/gleam-lang/gleam; \
	git -C "$src" fetch --depth 1 origin "refs/tags/v${GLEAM_VERSION}"; \
	git -C "$src" checkout -q FETCH_HEAD; \
	for patch in /opt/loom-gleam-patches/*.patch; do \
		git -C "$src" apply "$patch"; \
	done; \
	(cd "$src/gleam-bin" && cargo build --locked --release); \
	cp "$src/target/release/gleam" /usr/local/bin/gleam; \
	chmod +x /usr/local/bin/gleam; \
	rm -rf "$src" /root/.cargo/registry /root/.cargo/git; \
	gleam --version; \
	python3 /opt/loom-gleam-patches/check_cache.py --runs 4; \
	python3 /opt/loom-gleam-patches/check_native_git.py

# --- rust-analyzer -------------------------------------------------------
# The language-server manager's live rust-analyzer fixture needs the
# component, rust-src and the standard library's Cargo dependencies, and
# without them it prints a SKIP the census refuses. This runs the same
# script the Linux client bucket and the nightly cold gate run
# (.github/scripts/install_rust_analyzer.sh), so the image cannot drift
# from CI: it pins rustup-init by SHA-256 and the 1.94.1 toolchain the
# fixture was measured with. The container runs as root, so the script's
# defaults, ~/.rustup and ~/.cargo, are /root/.rustup and /root/.cargo,
# which is where the fixture grants and runs them and where the rustup
# above already lives and is on PATH. Neither is a volume path, so the
# toolchain and the fetched registry stay in the layer. The script makes
# 1.94.1 the default toolchain, which nothing after the Gleam build reads.
COPY .github/scripts/install_rust_analyzer.sh /opt/loom-rust/install_rust_analyzer.sh
RUN bash /opt/loom-rust/install_rust_analyzer.sh

# --- Go ------------------------------------------------------------------
RUN curl -fsSL -o /tmp/go.tar.gz \
		"https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" \
	&& tar -C /usr/local -xzf /tmp/go.tar.gz \
	&& rm /tmp/go.tar.gz
ENV PATH="/usr/local/go/bin:${PATH}"
RUN go version

# --- Node ----------------------------------------------------------------
# Node runs the JavaScript suites: packages/web_client's, the portable
# packages' (scripts/portable_js_test.sh) and session_view's insight suites
# (scripts/session_view_insight_js.sh). It comes from nodejs.org at a pinned
# version and digest rather than from apt, because Ubuntu 24.04 ships Node 18,
# whose V8 makes Intl.Segmenter quadratic in the length of its input: every
# segment it yields carries a fresh copy of the whole string. Gleam's grapheme
# functions use that segmenter on JavaScript, so on Node 18 a 276 KB text
# through the insight renderer exhausts the heap, while Node 22 renders it in
# half a second. Moving NODE_VERSION means moving NODE_SHA256 with it, from
# the release's SHASUMS256.txt; xz-utils above unpacks the tarball.
RUN curl -fsSL -o /tmp/node.tar.xz \
		"https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" \
	&& echo "${NODE_SHA256}  /tmp/node.tar.xz" | sha256sum -c - \
	&& mkdir -p /usr/local/node \
	&& tar -xJf /tmp/node.tar.xz -C /usr/local/node --strip-components=1 \
	&& rm /tmp/node.tar.xz \
	&& ln -sf /usr/local/node/bin/node /usr/local/bin/node \
	&& node --version

# --- gopls ---------------------------------------------------------------
# The language-server tests' Go variants (ADR-015) run a real jailed gopls,
# and a lane whose image lacks it prints a SKIP that the census refuses.
# GOPLS_VERSION is the pin ci.yml's jail lane uses and the version ADR-015's
# Go measurements were taken against; moving it is a deliberate edit here
# and there. The binary goes to /usr/local/bin through GOBIN, which is on
# PATH, and not to `$GOPATH/bin`: GOPATH is the persisted volume's parent
# below, and a toolchain installed under a path a volume is mounted over is
# hidden by the mount on every run. The module cache and GOPATH are
# throwaways for this one step for the same reason, and they are removed
# so the layer carries the binary and not gopls's sources.
ARG GOPLS_VERSION=v0.23.0
RUN set -eux; \
	GOBIN=/usr/local/bin \
	GOPATH=/tmp/gopls-gopath \
	GOMODCACHE=/tmp/gopls-modcache \
	GOFLAGS=-modcacherw \
		go install "golang.org/x/tools/gopls@${GOPLS_VERSION}"; \
	rm -rf /tmp/gopls-gopath /tmp/gopls-modcache /root/.cache/go-build; \
	gopls version

# The Hex and Go module caches are the two things scripts/signoff_remote.sh
# says are allowed to persist across runs, named here at fixed, mountable
# paths rather than left at whatever HOME resolves to, so the run script
# can bind each one to its own named Docker volume: GOMODCACHE for `go`
# (gleam's default of `$HOME/.cache/gleam`, i.e. /root/.cache/gleam since
# the container runs as root, is left alone and mounted directly rather
# than redirected). packages/*/manifest.toml checksums every Hex tarball,
# so a warm cache cannot serve different bytes than a cold download would
# — the same argument setup-toolchain's own comment makes for the CI
# cache. Everything else this build produces — build/, bin/,
# packages/tui/build/erlang-shipment, the code-mode seed — lives under
# the working tree a fresh clone provides and never under a path named
# here, so it cannot survive past the container's own lifetime.
ENV GOPATH=/var/cache/loom-signoff/go
ENV GOMODCACHE=/var/cache/loom-signoff/go/pkg/mod

WORKDIR /work

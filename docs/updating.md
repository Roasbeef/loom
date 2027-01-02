# Updating Loom

`loom update` downloads a published release, verifies its manifest and archives,
installs fresh immutable trees, then gracefully restarts the shared daemon.
Running terminals retain their original client files until they are reopened.
This guide covers updates, source installation, restart, rollback and cleanup;
[distribution](distribution.md) describes the release artifacts.

Component upgrades have a separate operator workflow: an opted-in actor can
change code and preserve its state while its session remains running. See
[component upgrades](architecture/live-upgrades.md) for the supported components,
authority and validation status. The `loom update` commands below still replace
the installed distribution and restart the daemon.

## Update a published release

```sh
loom update                         # Latest stable GitHub release.
loom update --nightly                # Newest published main commit build.
loom update --check                 # Verify metadata without installing.
loom update --version v0.3.0        # Select a published tag.
loom update --commit FULL_COMMIT    # Require a published commit build.
loom update --install-only          # Leave daemon lifecycle to the operator.
```

For a running daemon, automatic replacement requires private launch metadata
matching its authenticated epoch and native process identity. The updater runs
the staged server's exit-only preflight against the original canonical config
and TLS options before requesting shutdown. An explicit `--config` must name
the same source. Missing, stale or unrepresentable metadata, changed settings,
or invalid credentials cause a refusal while the old daemon remains running.
Older daemons and launches with unsupported command-line overrides can lack the
record; stop and restart them deliberately with reproducible settings before
retrying. A changed local `daemon.profile = true` is also refused before stop.

Preflight reads current files, not a frozen configuration, and cannot guarantee
that they or runtime resources remain unchanged through restart. The updater
rechecks the authenticated epoch and native identity before retirement, then
waits for the old process identity to depart and authenticates the replacement's
new epoch and build.

`--nightly` captures GitHub's `main` head and selects the first commit in its
recent history with a published `commit-<full-sha>` release. A newer unpublished
head, draft or failed build leaves the previous published build selectable.
The search examines up to 300 recent releases and 300 main-history commits;
no match or an API failure stops before installation. It never compiles source
or falls back to a stable release. `--nightly --check` only resolves and verifies
metadata. Nightly selection is exclusive with a tag or commit and cannot use
`--from` or `--manifest-url`; other installation, signature and restart options
work as usual. An explicit nightly selection may move backwards in package
version, just like an explicit tag or commit.

The `Publish nightly` workflow captures main daily at 08:23 UTC and can be run
manually from main. It reuses the native release builders, requires matching
artifacts from both Linux builders and both macOS builders, and publishes an
immutable commit-addressed prerelease after release smokes and manifest binding.
An already-published release is left intact. A leftover draft from an
interrupted publication fails explicitly for operator inspection; retries never
replace its assets. Version-tag builds still create
reviewable drafts, and nightlies never become GitHub's latest stable release.
The current publishing builders produce Linux x86_64 and macOS arm64 assets;
other updater platforms fail with a missing-platform manifest until their
native builders are added.

Commit selection resolves the full source SHA and looks for a GitHub release
named `commit-<full-sha>`. It does not compile an unpublished commit. A short
hexadecimal commit prefix of at least seven characters is accepted. Positional
hexadecimal values select commits; use `--version` for a tag that looks like a
commit. Latest selection refuses a known package-version downgrade. An explicit
tag or commit is an intentional selection and can move backwards.

The managed launcher records its prefix and bundled/slim client choice. An
unmanaged client requires `--prefix DIR`; package-managed installations should
be updated through their package manager. `--client bundled|slim` overrides the
selected shape. `--state-dir DIR` and `--config FILE` choose the shared daemon
that will be restarted; an installation prefix does not select a separate state
root.

A mirror can be selected with
`--manifest-url https://example.com/releases/manifest-macos-arm64.json`. The
manifest must match the running client's platform. The signature and archives
are fetched beside it. `--from DIR` instead reads a local distribution directory;
it is useful for an independently rebuilt candidate and performs no download.

Every archive must match its manifest's exact size and SHA-256. Signatures are
currently optional and no production trust roots ship with Loom:

```sh
loom update --keyring /trusted/path/release-keys.gpg --require-signature
```

An absent signature is allowed unless `--require-signature` is set. A present
signature must verify with the supplied local keyring, even in optional mode.
The manifest is verified before it is parsed. `gpgv` is needed when verifying a
signature; the updater does not fetch keys or add them to a user's GPG home.
Unsigned updates rely on the HTTPS source for authenticity. Artifact hashes
alone do not authenticate that source. Key rotation is documented in
[ADR-012](adr/012-release-manifests-and-updates.md).

After installation, the updater requests authenticated graceful shutdown and
waits up to 90 seconds for the captured daemon process to retire. It then starts
or adopts an accepting daemon and checks its full source commit. It never
force-kills the old daemon. A timeout or identity mismatch fails the command and
leaves the installed and retained trees intact. Coordinate this restart with
other users of the shared daemon, or use `--install-only` and the manual restart
procedure below. Downloading and publication do not hot-load a running VM.

## Standing microVM guests

A guest started with `loom vm up` keeps its root across `down` and `up`, and the
root holds the `loomd` of the build it was cloned from. After `loom update`,
run `loom vm setup` (or `make vmm-install-dev` in a checkout) so the manifest
names the new build, then `loom vm up`. When the root came from other artifacts,
`up` prints one line, replaces the root in place, moves the guest's workspace
copies into the new one, keeps its state disk and runs the provisioning script
again from the copy `up` kept at `<vm home>/<name>/provision`. Everything else
in the old root, such as /home/loom, /work and tools installed by hand, is
replaced. A guest started
by a loom that kept no such copy, and that was provisioned, needs
`--provision SCRIPT` again or `--fresh`. A root recorded as `dev` under a
release manifest is upgraded too; only a `dev` manifest keeps the root as it is. After a GitHub token rotates, run `loom vm down` and `loom vm up`:
the token is read once at launch. A launcher killed with SIGKILL can leave its
runner alive; `up` and `rm` refuse, and `down` and `status` report it, naming the
pid to stop.

A guest made by a loom from before the untrusted link became the default is a
trusted distribution peer of your daemon, and `loom vm up`, `loom vm ensure` and
`loom --vm` refuse it; `loom vm list` shows its link as `distribution`. Move its
work to a new guest in this order:

1. `loom vm sync --name NAME` fetches its commits into your checkout. It
   fetches commits only, so copy any uncommitted edits out of
   `<vm home>/NAME/root/srv/workspaces/` (`~/.loom/vm` unless
   `LOOM_VM_HOME` says otherwise) before the next step deletes them.
2. `loom vm down --name NAME`, if the guest still runs; `rm` refuses a
   running guest.
3. `loom vm rm --name NAME --yes` deletes the guest's directory and undoes its
   enrolment: it removes `[executors.NAME]` from `loom.toml`, and the
   `[distribution]` table and the home's `.erlang.cookie` when they are this
   guest's deployment's and no other trusted executor needs them (untrusted
   rows never do), deletes the authority key it sealed unless another old
   guest shares the deployment, and revokes a guest that joined a ledger
   deployment, without the placement check, since the guest can no longer
   serve a session. A guest that others joined is removed after them.
4. `loom vm up --name NAME` makes it again on the untrusted link.

A daemon that runs while you replace a guest that minted its deployment still
holds that deployment, so it cannot read the new guest's row by a reload: `up`
stops it when it is idle and otherwise names the command that restarts it,
once. See [the microVM architecture](architecture/microvm.md).

## Install a source build

Ordinary builds use released Gleam 1.19.0 (1.18.1 still compiles the
tree), Erlang/OTP 29+, Rebar3, Go and a C compiler. The `sqlight_loom` and
`esqlite_loom` Hex packages carry the SQLite repair and native build metadata;
no patched Gleam compiler is required. The maintained compiler described in
[the toolchain notes](../scripts/toolchain/gleam/README.md) is used for
reproducible release builds.

To build and activate the current commit from a clean checkout:

```sh
make update
# Or select the checkout without changing directories:
make -C /path/to/loom update
```

The target prepares the code-mode seed, builds and smoke-tests `dist/`, then
runs the newly built client's updater against those artifacts. It works even
when the installed client predates `loom update`. Packaging requires a clean,
committed source tree and the platform's build toolchain. A failed build or
smoke test stops before installation or daemon shutdown.

`PREFIX` defaults to `$HOME/.local`; `INSTALL_CLIENT` defaults to `bundled`
and accepts `slim`. Pass other updater options through `UPDATE_ARGS`:

```sh
make update PREFIX="$HOME/.local" INSTALL_CLIENT=slim
make update UPDATE_ARGS='--state-dir /path/to/state --config /path/to/loom.toml'
```

Without a state override, the updater uses the normal shared daemon state,
not `make run-tui`'s development `STATE_DIR`. Use `loom version` after updating
to inspect the installed client version, full commit and platform. Running
terminals retain their old client code until reopened.

For installation without automatically restarting the daemon:

```sh
make install
# Or use the host's Erlang for the terminal client:
make install INSTALL_CLIENT=slim
```

`PREFIX` defaults to `$HOME/.local`. For example,
`make install PREFIX="$HOME/.local/loom-test"` installs a separate set of
launchers and release trees. A separate prefix still uses the default daemon
state root unless you select another with `--state-dir`.

Before updating an existing installation, record the targets of its `server`
and `client` (or `tui`) links if you want to identify the rollback pair later.
`readlink "$HOME/.local/lib/loom/server"` prints the selected server path.

The installer copies complete builds into fresh directories, then atomically
switches the `server` and selected client links. An example layout is:

```text
~/.local/lib/loom/server.N8jK6tQx/
~/.local/lib/loom/server -> /.../server.N8jK6tQx
~/.local/lib/loom/client.L2rP5cVz/
~/.local/lib/loom/client -> /.../client.L2rP5cVz
```

The suffix identifies an installation, not a version. Reinstalling a rebuilt
0.2.0 creates another directory and installs its new contents. It never skips
a same-version rebuild because an older daemon is running. The slim client
uses `tui.<suffix>` and a `tui` link instead of `client`.

Each launcher resolves its selected tree to a physical path before starting
the runtime. The daemon can keep loading its original helper, compiler, seed,
and BEAM files after another installation changes the links. Slim clients also
keep physical module paths, and use the profiling launcher packaged with their
shipment. Launchers themselves are replaced by renaming complete files.

Publication is atomic per link or launcher, not a transaction across the whole
installation. An interrupted install can leave complete client and server
builds from different installations selected. Rerun installation to select a
complete pair. Failed copies remain on disk, but are never published as a
successful release.

The installer never restarts a daemon. After switching the links it removes
older release trees that no link selects, that were not selected by the
repointed links just before this installation, and that no live process uses;
see "Pruning old trees" below.

## Migrate a legacy installation

An older installation may have real directories at `lib/loom/server`,
`lib/loom/client`, or `lib/loom/tui`. The installer refuses that layout before
copying or switching anything. Renaming a live directory is unsafe because a
process may later load a file using the old absolute path.

To migrate, stop every daemon and client using that prefix and prevent them
from restarting during maintenance. Move the legacy directories to unused
backup names, then run `make install` again. Keep the backups until you have
verified the new installation. If you cannot stop those processes, install
under a fresh prefix and leave the old prefix intact. Do not infer that every
process has stopped merely because a daemon endpoint record is absent.

## Check the build and restart deliberately

Run `loom version` (or `loom --version`) to print the invoked client's
version, full build commit and platform without starting a terminal or daemon.
This identifies the client executable selected by PATH, not an already-running
daemon or the current checkout.

The release and shipment launchers export `LOOM_BUILD_VERSION` and
`LOOM_BUILD_COMMIT`, captured when the artifacts are built. Installing an older
artifact does not relabel it with the installer's current git revision.
Builds without git metadata report `unknown`; direct development entrypoints
without identity report `dev` and `unknown`.

The authenticated daemon hello carries its build identity. If it differs from
the terminal's identity, the terminal appends a notice naming both builds and
explaining that the daemon needs a restart. Matching builds are silent. A
daemon predating build identity is also silent; that absence does not prove
the builds match. Build comparison is informational and does not establish
compatibility with an arbitrary future wire protocol.

A daemon serves multiple workspaces. Coordinate its restart with their users.
Use its process manager's graceful stop, or send SIGTERM to the daemon PID you
have positively identified. The authenticated `daemon.shutdown` control
command also requests graceful shutdown. Do not use an unverified stale PID
from an endpoint file. Force-killing the daemon cannot perform a graceful
drain.

During graceful drain the daemon refuses new mutations and attempts to return
held prompt text to the submitting connections before it closes their
sockets. The terminal restores returned text as a draft, appending it beneath
any text already in the composer. Image bytes are not returned: reattach the
images named in the notice before resubmitting. Held input is memory-only;
a disconnected client or expired drain budget can prevent its return.
Socket-write confirmation does not prove the client received or saved it.

Shutdown aborts no turn. A turn that is running stays open in its session and
resumes when the session is next opened, and a project reopens its router and
workers at boot. A tool call that was running on an executor keeps running
there and its result is collected then. A call that was running on the daemon's
own machine dies with it, and the model is told its outcome is unknown. Abort a
turn before stopping the daemon if it should not resume. Shutdown still requires the original lifetime
retirement evidence; a timeout is not proof that cleanup finished.

A locally launched terminal with an attached session makes one bounded
relaunch/reattach attempt after daemon loss. A remote attachment does not
launch a daemon. If recovery fails, reopen `loom` and select the saved session;
uncertain submissions are not automatically replayed. Installing files does
not hot-load code into a running VM.

## Darwin process identity upgrade

New macOS builds record process birth in UTC with a `darwin:utc:` prefix. The
`ps` subprocess uses UTC and the C locale regardless of the terminal's
`TZ` and locale; the daemon and tools retain their normal environment.

An older `darwin:` record has no timezone metadata. The updater can still
capture and gracefully retire its daemon when the inherited observation
matches. If its PID is alive but its birth text differs, the updater refuses
replacement and preserves the record. Verify the old daemon's process identity
and stop it gracefully before retrying. Do not remove the endpoint or lock
file to force startup.

UTC markers use endpoint schemas three/four (without/with build identity).
Older clients reject these versions before their local-time comparison can
mistake the new daemon for a departed owner and overwrite its endpoint. Restart
older terminal clients to attach after the update. New clients still read
legacy schemas one/two.

This is also a downgrade boundary: stop the daemon and all clients before
selecting an older release, and use release-specific endpoint recovery as
described below. No endpoint fields or gateway protocol messages changed.

## Roll back

Coordinate shutdown first, including local terminals that could automatically
relaunch the daemon. Select a retained server tree and the matching client tree
from the release you want. Each link can be replaced atomically; on macOS:

```sh
lib="$HOME/.local/lib/loom"
ln -s "$lib/server.N8jK6tQx" "$lib/server.rollback"
mv -hf "$lib/server.rollback" "$lib/server"
ln -s "$lib/client.L2rP5cVz" "$lib/client.rollback"
mv -hf "$lib/client.rollback" "$lib/client"
```

Substitute your actual retained paths. On GNU/Linux use `mv -Tf` instead of
`mv -hf`. Use `tui` for a slim client. The installed `loom` wrapper selects the
client shape chosen at installation, so switching between bundled and slim
shapes requires reinstalling the chosen shape. Restart after both links name
the intended builds. The installer preserves old client-shape links too.

An older client that only understands endpoint schema version one cannot
read a version-two endpoint, even after its daemon exits. That record survives
shutdown. Such a downgrade requires an offline endpoint recovery step using a
schema the older release accepts, preserving the recorded native fence. Do not
delete the record alone: an existing catalogue without its fence also fails
closed. This guide does not provide an automatic schema downgrade; use a
release-specific recovery procedure before attempting that rollback. Retaining
binaries does not establish backward compatibility of future durable data
formats either: check the release's compatibility notes.

A client built before protocol-change/059 cannot decode a message whose origin
is `{"kind":"strand"}`. The next release cut from `main` both reads and writes
that origin: `v0.2.0` predates the reader, so no release exists that reads it
without writing it. From that release on, the Agency records the sending strand
on every `agent_send` message and spawn brief, so an ordinary session that uses
sub-agents holds such an entry. Every client older than that release must
therefore be stopped before the new release is selected. That includes a
long-lived client that survived an in-place `loom update`, because a running
process keeps the build it started with. An older client that reaches a session
holding one such entry fails the whole session, not just that message: the
snapshot, the live `entries` frame and `loom replay` all fail to decode. Rerun
installation so the `client` link names the new build, and restart every client
before selecting the new `server`.

## Pruning old trees

Each installation, including `loom update` and `make install-debug`, ends by
removing superseded trees under `lib/loom` for `server` and the installed
client stem (`client` or `tui`). It keeps:

- the tree each of the `server`, `client` and `tui` links now selects;
- the tree each repointed link selected before this installation, which is
  the one-step rollback;
- any tree in use by a live process: its path appears in a command line from
  `ps -axo command`, or `lsof` shows an open file or working directory inside
  it.

The installer prints a line for each tree removed, a line for each tree kept
because it is in use, and a total. If `ps` or `lsof` fails, nothing is
deleted; if `lsof` is not installed, only the `ps` check runs. Only real
directories named `<stem>.` followed by exactly eight letters or digits
are removed, so `legacy-backup.*`, `update.lock`, symlinks and anything else
under `lib/loom` are left alone. Interrupted copies match the pattern and are
removed once no process uses them. `LOOM_KEEP_OLD_TREES=1 make install` skips
pruning for one installation.

A long-lived process can survive several installations, which is why the
in-use check exists and why a bare current-and-previous rule would be
insufficient. A process that has already exited, or one the check cannot see,
does not hold a tree. Do not run two installations on one prefix at once: the
update lock serializes `loom update`, but `make install` does not take it, and
one installation could remove the tree the other is still copying.

## Manual cleanup

Pruning does not remove trees that a running process uses, trees of the other
client shape, or legacy directories. To remove one, first establish that no
client or daemon uses it. Clients are not represented by the daemon endpoint
record. The simplest procedure is to stop all Loom clients and daemons using
the prefix, prevent automatic restarts, inspect the links, and remove only
explicitly selected obsolete directories.

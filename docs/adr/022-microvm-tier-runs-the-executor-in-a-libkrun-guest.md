# ADR-022: the microVM tier runs the executor in a libkrun guest, through go-microvm

**Status**: accepted · **Date**: 2026-11-01 · **Supersedes**: nothing ·
**Spec ref**: Part 5 track 3 (microVM tier), track 10 (egress proxy) ·
**Issue**: #85

## The question

The [microVM design note](../design-notes/microvm-executor-tier.md) ended
with four prerequisites. Two have landed: explicit mounts
(`protocol-change/004`) and the driver-scoped layer demand
(`required_layers_for_features`). The other two were open: what a VM holds
when `fs_*` and `bash` must keep seeing the same files, and which hypervisor
the tier drives first and how. Issue #85's status comment of 2026-11-01
proposed answers to both. This record makes them decisions and adds what a
real boot on an Apple Silicon Mac measured.

## Measured

A throwaway launcher booted Alpine 3.22 under libkrun 1.19.4 and libkrunfw
5.5.0 through go-microvm v0.0.37 on macOS 27.2 (arm64, Hypervisor.framework).
The cross-compiled `loom-exec` ran inside the guest.

- **Boot.** `microvm.Run` returned in 2.0 to 2.4 s across six boots, with the
  image already cached. The guest kernel is 6.12.91.
- **The stock kernel has no Landlock.** `loom-exec --self-test` in the guest
  reports `landlock unavailable: function not implemented`, and
  `/sys/kernel/security` does not exist. cgroup v2 with the `memory` and
  `pids` controllers is present, and user namespaces are enabled.
- **bwrap restores the rest.** With bubblewrap 0.12.0 installed in the guest,
  the self-test run as uid 1000 enforces nine probes: writes outside
  `writable_roots`, protected paths, the daemon state root, the minimal base
  view, network off, the environment allowlist, the output cap, the orphan
  reap and the `setsid` escape. The pids probe skips until the helper runs
  inside a delegated cgroup subtree, and the self-test's own message says
  how to put it there. The unvetted-beam probe skips because the guest has
  no Erlang.
- **Default networking reaches the host.** With no network provider
  configured, libkrun uses TSI: the guest has no `eth0`, its sockets are
  carried out by the VMM process, and a request to `127.0.0.1:18777` inside
  the guest reached an HTTP server bound to the host's loopback.
- **An explicit provider closes it.** With go-microvm's hosted provider and
  an egress policy, the guest gets `eth0` at 192.168.127.2 by DHCP. Host
  loopback is refused, the gateway does not forward to host ports, an
  allowlisted host connects, and any other name returns NXDOMAIN.

## Decision

**D1. A VM holds a whole executor, not a helper.** The guest runs the
executor node: the broker, the helper pool, `fs_*`, `bash`, code mode, jobs
and LSP (`docs/architecture/distributed.md`, "What runs on the executor").
The orchestrator stays on the host. `fs_*` and `bash` share the guest's
inodes, so hashline plans keep their meaning, and no host workspace is shared
into the guest. The checkout arrives by copy-in and work leaves as git
bundles, the transport #1137 rules state moves by. A VM is booted per
executor placement, not per execution, so boot latency is paid once per
session and a snapshot is an optimisation rather than part of the minimum
driver.

**D2. `loom-exec` runs unchanged inside the guest.** The VM separates a
session from the host and from other sessions. The jail separates model code
from the executor node inside the same guest, which holds the tools' secrets,
the distribution credentials and the link to the orchestrator. The jail's
layer tags stay true because a real kernel, the guest's, applies them. The
launcher reports its VM layers alongside them; nothing is relabelled.

**D3. The guest kernel is a custom libkrunfw build with Landlock.** The
broker demands `landlock` on every Linux execution
(`packages/broker/src/broker/exec.gleam:1802`). The stock kernel would make
every `FullEnforcement` execution in the guest refuse, and relabelling some
other mechanism as `landlock` is the lie #54 was filed about. The demanded
set does not change. The tier ships its own libkrunfw with
`CONFIG_SECURITY_LANDLOCK` and `securityfs`, and until it does, the tier
refuses under `FullEnforcement` instead of claiming the layer.

**D4. Guest networking is always an explicit host-side stack with
default-deny egress.** The launcher never starts a guest on TSI. Every guest
gets go-microvm's hosted provider and an egress policy, empty when the
policy says the network is off. That allowlist is where `Proxy(allowlist)`
gets its enforcement, the case `narrow_unenforceable`
(`packages/broker/src/broker/policy.gleam:673`) narrows to `NetworkOff`
today. The VM-tier self-test probes, from inside a booted guest, that host
loopback is unreachable and that a name off the allowlist does not resolve.
A launcher change that lost the provider would fail that probe rather than
pass silently.

**D5. libkrun first, driven through `stacklok/go-microvm`; Firecracker
second.** libkrun runs on Linux/KVM and macOS/HVF from one code path.
go-microvm (Apache-2.0) is a CGO-free Go library over a separate cgo runner
binary that links libkrun. It already provides OCI or directory rootfs
staging, the hosted network stack with a hostname egress allowlist, vsock
ports and virtio-blk disks. Binding libkrun's C API ourselves through
`purego`, as containerd's nerdbox does, would mean rebuilding that network
stack and its egress policy. Firecracker, with its jailer and snapshots, is
the backend for hosted serving and warm pools, behind the same contract.

**D6. The launcher is a loom-owned contract in its own Go module.** The
backend interface (probe, start, wait, stop) lives in `packages/vmm`, beside
`packages/sandbox` but not inside it. `loom-exec` is the binary inside the
jail boundary, and go-microvm's dependency tree (a container registry
client, gVisor's netstack) does not belong in its module. Per ADR-018 the
launcher's protocol code stays in Go.

**D7. `lightninglabs/hazmat` is a reference, not a dependency.** hazmat is a
private repository and Loom is public, so Loom cannot import it. Its design
validated go-microvm on Apple Silicon and supplies shapes worth reusing: a
provider/instance contract, a metadata service registered on the virtual
gateway rather than a host socket, severing the network by stopping the
provider, and a console readiness marker. Loom's code is written fresh.

## Why

The ordering in the design note was forced by one failure mode: a driver
that works in a demo and misreports its own enforcement. D2 and D3 keep the
existing report honest by making it true, not by teaching the broker a new
vocabulary. D4 exists because the measurement showed that a microVM is not a
network boundary by default. TSI, libkrun's own default, hands the guest the
host's network namespace, loopback included.

D1 replaces the note's two-option workspace fork. Both of its options
assumed `fs_*` runs in the harness and `bash` in the jail. The distributed
runtime has since moved the whole workspace plane onto the executor node, so
putting the node in the guest keeps the two tools on one tree without
sharing any host directory. Matchlock's removal of its FUSE-over-vsock host
mounts in 0.3.0, for latency and near-Linux semantic failures, is outside
evidence for copy-in over sharing.

## Consequences

- The tier needs hardware virtualisation: `/dev/kvm` on Linux or
  Hypervisor.framework on Apple Silicon. The bwrap and Seatbelt tiers stay
  the default everywhere else; this is an additional tier.
- libkrun runs the VMM in a host process with the user's privileges, so a
  guest escape lands in that process. That is weaker than Firecracker's
  jailer, and the launcher says so in its probe output.
- go-microvm is pre-1.0 and versioned in lockstep with its runner. The
  launcher builds the runner from the same module version it imports, and on
  macOS codesigns it with the hypervisor entitlement.
- The guest rootfs under go-microvm is itself a virtio-fs share of a per-VM
  host directory (`rootfstype=virtiofs` on the guest command line). That
  directory is an extracted image copy, not the workspace, but the virtio-fs
  device is still guest-reachable attack surface. A block-device rootfs is
  the narrower option and is left open.
- A custom libkrunfw adds a kernel build to the guest image pipeline, and on
  macOS that build needs a Linux build environment.
- The guest init must start the executor inside a delegated cgroup v2
  subtree. The tier owns the guest, so this is init configuration, not
  operator setup.
- Running `loom-exec --self-test` as root in the root cgroup reported the
  pids probe `FAILED` with `release cgroup start gate: write |1: broken
  pipe`. The executor does not run as root, but the failure is real and is
  tracked separately.

## Addendum, 2026-11-01: the first end-to-end run

`daemon_shipped_microvm_test` now drives the tier end to end on an Apple
Silicon Mac. An orchestrator runs on the host. The executor is the same
`loomd` release, booted inside a libkrun guest from a copied linux/arm64 root
(`make vmm-guest-root`) on the Landlock kernel (`make vmm-firmware`). A
scripted model issues one `bash` call through a session registered on the
guest executor. The call ran on `6.12.91-loom-landlock` under `loom-exec`
(no-new-privileges set) and wrote into the guest's copy of the checkout. The
whole test, boot included, takes about ten seconds.

**The link (settles how D1's executor is reached).** The orchestrator dials
the executor by its unchanged node name, `<name>@127.0.0.1`. `loom-vm run
--publish NAME:HOST:GUEST` forwards the guest's `listen_port` to a host
loopback port and holds NAME at that port in the host's epmd with an ALIVE2
registration for the guest's life. The dial path asks the epmd at the name's
host for the port and then connects there, so the pinned TLS handshake, the
certificate's node-name SAN and the distribution handshake's exact-name check
all run unchanged. No daemon or boot-flag change was needed. An epmd-less
distribution and a vsock carrier were considered and rejected as more
machinery for the same property.

**D2 did not hold until it was fixed.** In the first run, model code in the
guest read the executor node's Erlang cookie. Nothing masked a distributed
daemon's `[distribution]` key or cookie: both live outside the state root,
and the default read scope is `host`. The same exposure held for an executor
on a host. Commit 73126ab14 adds the node's key and cookie to the protected
paths of every jailed child an executor runs, and the test now requires that
the cookie read fails. Sessions local to an orchestrator still lack the mask;
that is tracked as follow-up work.

**D3 measured.** With the stock libkrunfw the turn does not complete. The
test therefore requires the Landlock kernel and skips without it, rather than
relabelling a layer.

**Details a future driver inherits.** go-microvm v0.0.43 serves no DHCP, so
the guest configures 192.168.127.2/24 statically. The guest root is a
virtio-fs share that the guest writes into, so each boot uses a `cp -cRp`
clone. The executor's state root is a tmpfs inside the guest, for SQLite and
the code-mode socket. The node's secrets are staged under `/srv`, which lies
outside the jail's minimal base view but not outside the default host read
scope. The credential mask, not the location, is what protects them.

## Addendum, 2026-11-01: prebuilt artifacts

The tier needs a runner, a Landlock libkrunfw and a guest root, which take
about 11 minutes (guest root) and 7 minutes (kernel) to build. Making every
developer build them would stop most from trying the tier, so a release now
publishes them.

**Decisions.**

- The guest image is `ghcr.io/roasbeef/loom-guest:<release tag>`, a manifest
  list for linux/arm64 and linux/amd64, built only on release tag pushes and
  workflow dispatch. It carries `org.opencontainers.image.revision` (the loom
  commit) and `org.opencontainers.image.version` (the tag).
- The runner, the Landlock libkrunfw and a checksum file are assets of the
  release's GitHub release. The checksum file is `vmm-SHA256SUMS` because the
  server release already holds a `SHA256SUMS`.
- `loom-vm setup --release TAG` verifies the SHA-256 of each asset, then on
  macOS ad-hoc re-signs the runner with the Hypervisor.framework entitlements
  and removes `com.apple.quarantine`. There is no Developer ID, so nothing is
  signed in a way that identifies the project; the digest is the integrity
  check, and it travels with the assets rather than separately from them.
- Setup writes a manifest, not a search path. Consumers read
  `$LOOM_VM_HOME/manifest.json`, which a developer's `setup --from-build`
  produces in the same form.
- Prebuilt downloads exist for macOS on Apple Silicon only. Ubuntu ships no
  libkrun for the runner to link, so a Linux host builds and uses
  `--from-build`.

**Cost.** The guest and the orchestrator must come from the same release,
because the executor protocol checks exact revisions; setup records the
revision so a mismatch is visible. The image's integrity rests on GHCR and the
tag, since the checksum file does not name its digest. A runner built against
a newer Homebrew libkrun than the user has may fail to load it.

## Addendum, 2026-11-01: the developer path

The owner asked for a first-class developer experience. A design review
proposed the shape below, and the owner made the four decisions marked as
theirs. Each one changes or extends a ruling made elsewhere, so the rulings
are recorded here, where the tier's next reader will look.

**A standing guest, run by `loom vm`, not by the daemon.** `loom vm up`
provisions a two-node static deployment, installs the orchestrator's bundle
into the developer's `loom.toml` as `[distribution]` and `[executors.<name>]`,
stages the executor's bundle and a copy of the workspace into the guest's
root, and boots it with `loom-vm run --publish`. Existing remote placement
then serves the guest (`loom --executor vm`): pools, worktree mode and the
census apply unchanged. The guest is a separate `loom-vm` process rather than
a child of the daemon. A daemon restart is then not an executor restart, and
the distributed runtime already treats an executor as a machine that outlives
its orchestrator. A guest per session needs a pool driver and is deferred.

**The local daemon becomes a distribution member (owner's decision).** The
alternative was a second link over vsock, a custom distribution carrier that
would have discarded the property the first addendum relies on: the pinned
handshake, the SAN and the name check run unchanged. The cost is bounded
two ways. The `loom` client renders the TLS options file whenever the config
has `[distribution]`, which also closes the #1137 gap where a restart without
`LOOM_DISTRIBUTION_OPTFILE` refused to boot. And the optional
`[distribution] listen_address` binds an orchestrator's listener to loopback
([protocol-change/106](../../protocol-change/106-distribution-launch-and-listen-address.md)).

**Work leaves by the agent pushing from the guest (owner's decision).** The
guest gets GitHub access through `loom-vm`'s credential proxy. The proxy is a
CONNECT-only HTTPS proxy on the guest's gateway, with a per-VM CA whose name
constraint covers only the GitHub hosts. It replaces a per-VM placeholder
with the developer's token, read once on the host, and does so only in the
`Authorization` header of requests to those hosts. The token never enters the
guest, its disk or its environment. With access on, the executor's jail has
the network, and the guest's egress allowlist (the three GitHub hosts) is the
boundary. This supersedes, for the microVM tier only, two earlier rulings:
#214's "the proxy never sees or injects credentials" and #1137's "only the
machine that owns the session pushes" (also recorded on #1136). A local
`loom vm sync`, a `git fetch` from the guest's root with no token, was judged
too clunky as the default and is kept as #1155 for push-free cases. The proxy
is shaped to become #214's enforcement of `Proxy(allowlist)` for executors in
a guest. Making the proxy the only egress path, per-call allowlists, an
enforcement-report entry and a self-test probe remain before
`narrow_unenforceable` can stop downgrading there.

**State persists (owner's decision).** The executor's state root moves from a
tmpfs to a raw disk image per guest (`--state-disk`, mounted from
`/dev/vda`), formatted on first boot and reused after. `loom vm up` also keeps
the guest's root and workspace copies when they exist, so the agent's edits,
the executor's ledger and its scopes survive `down` and `up`; `--fresh` starts
both again. The workspace copy stays on the virtio-fs root, which the host can
read; only the executor's own state is on the block device.

**Prebuilt artifacts (owner's decision).** As the previous addendum records,
CI publishes the guest image to `ghcr.io/roasbeef/loom-guest:<tag>` and the
runner, the Landlock libkrunfw and `vmm-SHA256SUMS` as release assets.
`loom-vm setup` verifies them, re-signs the runner ad hoc with the hypervisor
entitlement and clears quarantine, since the project has no Developer ID.
`loom vm up` refuses a manifest whose revision differs from the running build,
because the executor protocol is exact-revision and a mismatched guest daemon
crashes the host on its first unmatched message.

## Addendum, 2026-11-02: guests mint and join in ledger mode

*Added 2026-11-02. The decisions above are unchanged; this records how a
standing guest joins a deployment, which the developer-path addendum left as
one static two-node deployment per guest.*

`loom vm up` mints a new deployment in ledger mode (protocol-change/086), not
as the static two-node deployment of protocol-change/078, and keeps the
authority key sealed under `<vm home>/authority/<deployment id>/` beside a
passphrase file `up` generates, because a standing guest has no terminal. A
`loom.toml` that already holds a ledger deployment gets the guest enrolled as an
executor member through the running daemon, with no edit to the file, no
loopback line, no restart and no change to the cookie; the daemon derives the
`[executors.<name>]` row from its pin table. A static deployment is refused,
since no key remains to enrol with. This is why one home now holds several
guests. No protocol change was needed: the bundle format, the ledger entries,
the `[distribution]` keys and the wire are as before.

Three consequences are recorded here so they are not rediscovered.

- A guest is reached only from orchestrators on its own host. Its executor
  listens on a loopback port that `loom-vm run --publish` forwards, and its
  members' links are to the orchestrators of that host. Another machine uses
  the guest by spawning on that host's orchestrator.
- A session move changes the session's orchestrator and leaves its executor
  where it is. Moving a session's tools from one executor to another is
  executor-to-executor placement, which is #1137 and out of scope here.
- The authority key and its passphrase are in the vm home, not in a guest root
  or in any bundle that reaches a guest. The daemon's jails mask `~/.loom/vm`
  and the state root's `vm`, so the key is out of reach of jailed tools there; a
  `LOOM_VM_HOME` elsewhere is not masked.

## Addendum, 2026-11-17: guests are untrusted executors

*Added 2026-11-17. The owner ruled on 2026-11-13. D1 to D7 are unchanged. This
supersedes, for every guest `loom vm up` and `loom --vm` make, the link of the
first 2026-11-01 addendum (the orchestrator dials the guest by its node name
through `loom-vm run --publish`), the developer-path addendum's two-node
deployment and its ruling that the local daemon becomes a distribution member,
and the 2026-11-02 addendum on minting and joining in ledger mode. The other
rulings of those addenda (the credential proxy, the persistent state disk, the
prebuilt artifacts and the revision check) are unchanged, and so is the
2026-11-01 addendum on prebuilt artifacts.*

**Decision.** `loom vm up` and `loom vm ensure` reach every guest over
protocol-change/109's untrusted link. The guest daemon has
`[executor_listener]` and never `[distribution]`; the host daemon has one
`[executor_link]` table per vm home and one `trust = "untrusted"` row per guest,
whose address is a host loopback port reserved once per guest, recorded in
`<vm home>/<name>/link-port` and forwarded by `loom-vm run --forward`. One link
authority and one orchestrator leaf per vm home live under `<vm home>/link/`,
each guest has its own leaf under `<vm home>/<name>/link-credentials/`, and both
sides pin. A running daemon learns of a new or moved row through the owner-only
`executors.reload` (protocol-change/116). No cookie, epmd registration, ledger
or authority key is involved, and no daemon restarts unless the running daemon
cannot reload (it predates the command, refuses it, or cannot bring the guest's
link up), when an idle one is stopped and a busy one is named as before. There is no flag to choose another
link: `--link untrusted` is accepted and changes nothing, and `--link
distribution` is refused. There is no `--trusted` escape.

A guest made over distribution by an older loom is refused, not resumed or
converted. `up` and `ensure` read its host-side records (a `link` record that
says `distribution`, or `deploy/` bundles with no link credentials and no
record) before anything is written, booted or sent, and answer with a refusal
that names `loom vm sync --name NAME`, `loom vm down --name NAME` for a guest
that still runs, `loom vm rm --name NAME --yes` and `loom vm up --name NAME`, in
that order. `status`, `list`, `logs`, `down`, `sync` and `rm` handle such a guest
as before, and `rm` keeps its distribution teardown (tables, cookie, sealed key,
ledger revoke) for one release, after which the distribution path of `loom vm`
is deleted. `rm` signs the ledger revoke of such a guest without the check for
sessions placed on it, because a guest `up` refuses can never serve one again.

**Why.** Over distribution, the guest's `loom` user holds the executor's
cookie and key, and the distribution connection the orchestrator dials is
symmetric, so a takeover of the guest ran code in the host daemon as the
developer. That was verified on 2026-11-13 against the nightly of ebae32cf2: a
plain Erlang node holding the three files `up` staged got the host user's name
back from an `rpc:call` into the host daemon. The tier exists to contain kernel
exploits, and distribution cannot express a partly trusted peer (109, "Harden
distribution"). The link also removes the join's need for the authority key and
a running daemon, and the first guest's need for a daemon restart. The default
waited for the broker tunnel (protocol-change/117), because a session's Git
baseline is probed once at its first open and stored: a guest session opened
before the tunnel kept no Changes tab for its life.

**What it costs.** The guest is not a deployment member: the ledger cannot move
its sessions between orchestrators, and the daemon does not ask it for the
executor's node report (protocol-change/085). A session on a guest runs no
imported hook, because the plane's `hooks` is `HooksRefused`, and wiring hooks
to the tunnel waits for the preconditions protocol-change/117 lists under "Hooks
stay refused" and for a trust command. Remote evolution on a guest waits for
109's slice 4, since the link sets the executor's evolution census to
`Uncompiled`. Goal checks, the Changes tab with its baseline and the peer view of
the worktree ride the broker tunnel. Every reply pays a JSON encode and a total
decode, and placed bytes grow by a third as base64. A guest made over
distribution is rebuilt rather than kept: its root and state disk go with `rm`,
and only its commits survive, through `sync`. The libkrun VMM escape of the
Consequences section is unchanged: a guest kernel exploit that escapes the VMM
still lands in `loom-vm` as the developer.

## Addendum, 2026-11-18: the distribution bring-up is deleted

On 2026-11-17 the owner had the distribution bring-up of `loom vm` deleted
without waiting for a release, because `vm_link.settle` answers no
`Distribution` and so nothing reached it. `bring_up` calls `bring_up_linked`
directly, and `ensure` no longer ends with status 75 and `daemon=required`.
`rm`'s teardown of a guest made over distribution is kept, with `status`,
`list`, `logs`, `down` and `sync` for such a guest, until a later change deletes
it once no old guest can exist. Design note `microvm-untrusted-link.md`,
section 8, slice 5, records the two parts. This supersedes nothing else in
this ADR or its addenda.

## Addendum, 2026-11-19: `rm` no longer undoes an old guest's enrolment

The owner asked to finish deleting the distribution path. This supersedes the
sentence of the 2026-11-17 addendum that says `rm` keeps its distribution
teardown (tables, cookie, sealed key, ledger revoke) for one release, and the
sentence of the 2026-11-18 addendum that says `rm`'s teardown of a guest made
over distribution is kept until a later change deletes it. Earlier text is not
edited; those two sentences no longer describe the code.

`loom vm rm --yes` on a guest made over distribution deletes the guest's
directory and nothing else. It rewrites no configuration, removes no cookie or
sealed key and signs no ledger revoke. It prints fixed lines naming what the
operator removes by hand, covering the two shapes of old guest. A guest that
minted its own deployment installed a `[distribution]` table naming files under
`<vm home>/NAME/orch/`, which `rm` has just deleted, so the daemon will not start
until that table and the `[executors.NAME]` row are removed, and removing them
retires the deployment with no revoke. A guest that joined an operator's
deployment has no row of its own, because the daemon derives it from the ledger,
and stays a member until `loom distribution revoke NAME --force` signs its
revoke with the key, which `rm` tells the operator to do before deleting
`<vm home>/authority/`. The lines also name `~/.erlang.cookie`, which the guest
held and which is removed or rotated. They say that `loom vm up` with the same
name refuses while a trusted `[executors.NAME]` row remains and, for a guest
that joined a ledger, that `up` writes an untrusted row which the daemon
refuses to reload until the revoke lands. The consequence is that a running
daemon keeps accepting a cookie the guest held until the operator acts.

The detector stays: `vm_link.traces`, `made`, `settle` and `retired_refusal`,
`DeployTrace` and `LinkKind.Distribution`. Without it a guest with no `link`
record reads as new, and `up` would keep its root, with the cookie and node key,
as an untrusted guest. `status` prints one `link:` line for such a guest, and
`status`, `list`, `logs`, `down` and `sync` read it as before. The population is
guests made between #1154 (2026-11-02) and 2026-11-17 on nightly builds. This
supersedes nothing else in this ADR or its addenda.

## Addendum, 2026-11-19: `--workspace-mode` for seeded children

A seeded spawn (`seed = "workspace"`, protocol-change/107) on an executor or a
pool needs the executor's workspace in `mode = "worktree"`, because the child's
checkout is a worktree of its own. A guest's workspace was written with `root`
and no `mode`, which `workspaces.mode_of` reads as `shared`, so
`remote/workspace.state_fitness` refused every seeded child placed on a guest.
The owner chose, on issue #85, the opt-in of three options considered: leave it
out of scope, an opt-in flag, or worktree by default.

`loom vm up` and `loom vm ensure` take `--workspace-mode shared|worktree`.
`shared` is the default and is what every guest had, and `worktree` makes the
guest's `[workspaces.NAME]` rows carry `mode = "worktree"` and `base = "HEAD"`.
`HEAD` is the executor's own default written out; it is right on a guest
because the workspace copy is a primary checkout with a `.git` directory of its
own. The choice is recorded in `<vm home>/<name>/workspace-mode`, beside the
`github` record and kept the same way: a flag replaces it, a resume with no
flag keeps it, and `--fresh` returns to `shared`. A guest with no record is
`shared`, and the configuration it is staged with is unchanged by one byte. A
serving guest ignores the flag and `ensure` says so, as it does for `--github`.

This is a new option of an operator command and no frozen Part 1 interface
moves, so it needs no protocol-change. It changes nothing for a guest whose
operator does not give it. The cost for one who does is what a worktree
workspace is: each session on the guest works in its own worktree under the
executor's state directory and not in the guest's checkout, so the checkout at
`/srv/workspaces/NAME` does not show the session's files, and a worktree session
starts from `HEAD` and does not see the operator's uncommitted edits. `up` refuses
`worktree` before writing anything when a workspace is not a Git checkout with a
commit or has a name a worktree directory cannot take. Switching the mode of a
resumed guest moves a reopened session between the checkout and a tree, because
the ledger matches a workspace by name only, so commit or `vm sync` first. `loom
--vm` does not take the flag; a guest for seeded children is made with `loom vm up`
or `loom vm ensure`.

## Addendum, 2026-12-19: the host jail enforces NetworkProxy

The ADR's D4 records that the allowlist a guest gets is "where
`Proxy(allowlist)` gets its enforcement, the case `narrow_unenforceable`
narrows to `NetworkOff` today", and the last paragraph of the GitHub-proxy
section lists what had to exist before `narrow_unenforceable` could stop
downgrading. That was true of the host's own `loom-exec` when it was written.
It is no longer true: protocol-change/137 gave the host helper a
per-execution CONNECT-only proxy on both platforms, and `narrow_unenforceable`
no longer narrows `NetworkProxy` on the host path. The proxy is authenticated
per execution (a token the helper injects in the `HTTP_PROXY` URL as
`http://loom:<token>@127.0.0.1:<port>`), and the enforcement report's
`network-proxy` entry is claimed only when stage 2 reports. The Linux jail
job and the macOS Seatbelt self-test both measure the probe ENFORCED, and the
conformance suite (`make e2e`) drives a proxy-mode session through the
production wiring.

The guest's own pieces of #214 stay as the ADR left them: the microVM
`ghproxy` is the credential-injecting sidecar, and a proxy-only egress mode,
a per-call allowlist and its enforcement-report entry remain open work for
the guest. Nothing in the ADR changes those.

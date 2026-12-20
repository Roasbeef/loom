# protocol-change/137: network proxy enforced with a per-execution CONNECT proxy

**Status**: PROPOSED, built in the PR that adds this file. The helper half
is this change; the broker half, which stops `narrow_unenforceable` from
downgrading proxy mode, is a separate commit and depends on this one.
**Affects**: the `network` map of `SandboxPolicyV1` (Part 1.4) in mode
`"proxy"`, which gains an optional `deny` key and allows an empty `proxy`
address; `broker/policy`'s `NetworkProxy` constructor, which carries the deny
list; the helper's jail, which enforces the allowlist instead of failing
closed to network-off; and the enforcement report, where `network-proxy`
moves from a skip to an applied entry. No frame changes and no version
number moves: `framing.ExecProtocolVersion` is unchanged and the policy
version stays 2.
**Raised by**: issue #214, the egress-proxy sidecar of spec Part 5 track 10.
**Builds on**: [004](004-sandbox-policy-explicit-mounts.md) (the policy
version, the strict decoder and explicit mounts), [115](115-network-loopback-mode.md)
(the seccomp loopback program this reuses), ADR-006 (what Darwin enforces).

## Problem

`network: {mode: "proxy", allow: [...]}` is in the frozen wire vocabulary,
but until now nothing enforced it. The helper jailed a proxy-mode policy
exactly like network-off and reported `skip:network-proxy: … allowlist not
enforced`, and the broker's `narrow_unenforceable` downgraded every proxy
policy to network-off before dispatch. The one forbidden outcome —
unrestricted egress reported as confined — could not happen, and that was the
whole of the guarantee. A tool that needed one allowlisted host got none.

## Decision

### Wire

In mode `proxy`, the `network` map accepts `mode`, `allow`, `proxy` and a new
optional `deny`, an array of strings. Absent and nil both mean no deny list.
The key is optional, not required: a helper or a broker that predates it
must keep reading every policy it reads today, and the existing golden
fixtures (`sandbox_policy_1.bin`, `sandbox_policy_3_mounts.bin`) carry no
`deny` and must keep encoding to the same bytes. The Go encoder therefore
emits `deny` only when the list is non-empty, and a test pins that a policy
without one encodes byte for byte as it did. A `deny` on any mode other than
`proxy` is an unknown key and is refused, because a deny list with no proxy to
enforce it is a restriction nothing holds.

`proxy` remains a required key on the wire, and may now be the empty string.
An empty `proxy` means the helper chooses the proxy address per execution,
which is the only arrangement the helper serves. A non-empty address is
refused at `jail.Start` with an error saying the helper owns the proxy
address: the helper does not dial an operator-named proxy, because a proxy
it forwards to is a proxy whose allowlist it has not checked.

### The matcher

The vocabulary of `allow` and `deny` is the one `packages/vmm/ghproxy` reads, so
an operator writes the same entry for the microVM tier and for a jail and gets
the same hosts: an exact hostname, a leading `*.` that matches one or more
subdomain labels and never the bare domain it hangs from, and the single entry
`*` for any host. Names are lowercased and drop their trailing dots, so normalising is
idempotent and a name of dots only is the empty host, which is refused. A host is
admitted when the allowlist matches it and the deny list does not: deny wins.

Every glob is validated strictly. An empty entry, an entry carrying `/`,
`:`, `@`, `*` in any position other than the leading `*.`, a space, or a
wildcard over a whole top-level domain (`*.com`, `*.local`) is an error naming
the entry, and an invalid list refuses the execution. No entry is ever silently
dropped: a dropped entry is an allowlist nobody can read. An empty `allow`
admits nothing, so a malformed or absent list fails closed to no egress.

### What the helper enforces

Proxy mode keeps every layer that denies a direct socket, because the proxy
is the only way out and a direct socket would bypass the allowlist. On Linux,
bwrap still unshares the network namespace and the jail holds only `lo`.
On macOS, `BlocksDirectNetwork` stays true and `seatbelt-net` is still
reported. On top of that the helper runs one CONNECT proxy per execution.

The proxy is CONNECT-only. It accepts exactly `CONNECT host:443 HTTP/1.1`: a
plain HTTP request, a CONNECT to any other port, a request line past a fixed
bound and a target the allowlist does not admit are all refused with 403
before anything is dialled. The fixed port is deliberate: it keeps the proxy
from reaching arbitrary services on an allowlisted name. An admitted CONNECT
is dialled with a timeout and then tunnelled byte for byte in both
directions with a half-close on each side, so TLS and HTTP keep-alive work
through it.

The proxy refuses loopback/link-local/unspecified targets and IP literals;
private ranges stay reachable, as in `ghproxy`. Two guards make that so, and
both are the ones `packages/vmm/ghproxy` already applies to the microVM tier's
CONNECT proxy. A target that is an IP literal is refused with 403 before
anything is dialled, because the allowlist is a list of names and a literal
names an address nobody allowlisted; `127.0.0.1` and a cloud metadata address
would otherwise put the host network one CONNECT away. The dial carries a
control hook that judges the address the name resolved to, which is the only
place that address is visible, and refuses it when it is loopback, link-local
unicast or multicast, unspecified or multicast. Private ranges (RFC 1918) stay
reachable, as they do in `ghproxy`, so an allowlisted GitHub Enterprise on an
office network is served. The refusal names the class of address and never the
address, because the helper's stderr is not a place to publish the host's
network. Closing the proxy cancels every dial in flight and closes every
tunnel and every connection of a tunnel, so none outlives the execution that
opened it.

The proxy does not terminate TLS, read inside a tunnel, inject a
credential, or log a header or a body: it writes one line per decision to the
helper's stderr, naming the host, the port and the verdict. Concurrent
tunnels are bounded and an idle tunnel is closed. Inside a microVM guest none
of this applies: the guest's `loom-exec` dials its CONNECT targets directly
from the guest, not through the guest's upstream `HTTPS_PROXY`.

### How the jail reaches it

Linux has a network namespace and the helper cannot listen inside one that
does not exist yet, so the proxy crosses the boundary as a file. The helper
listens on an AF_UNIX socket in a fresh mode-0700 directory and binds that
directory read-only into the jail. The bind is a helper mount rather than a
policy mount: it is emitted in the explicit phase of the mount plan, after
every mask and after the scratch tmpfs, which is what keeps the socket visible,
and the mount audit does not count it, because the broker compares the audit's
counts with the mount list it sent. Stage 2 then forks a relay before it
execs the payload: a second copy of the helper that listens on the jail's own
`127.0.0.1` and carries each connection to the socket. Stage 2 installs the
seccomp loopback program in proxy mode, which admits AF_UNIX and IPv4 TCP,
and the fork happens after that install, so the relay inherits the filter. The
relay dies with the jail's namespaces. Stage 2 marks the report descriptor
close-on-exec before the fork, so the relay, which lives as long as the jail,
does not inherit the write end the helper reads to EOF.

The loopback program admits AF_UNIX, IPv4 TCP and `NETLINK_ROUTE`, so proxy
mode takes the preconditions protocol-change/115 established for loopback
mode: bwrap runs with its own user namespace in the hard form, no nested user
namespaces and no capabilities. Those sockets are kept off the host network by
that namespace alone, so `jail.Start` refuses proxy mode on Linux when the
startup probe says bwrap cannot do this, naming the reason, exactly as
loopback mode is refused.

macOS has no network namespace, so the Seatbelt profile is what carries the
jail to the proxy. The helper listens on `127.0.0.1` at a port the kernel picks
per execution, and the profile for proxy mode allows an outbound connection to
that one port and nothing else: no bind, no inbound, no other destination.
Every other address stays denied by the deny-default of the base profile. The
profile spells the address `localhost:<port>`; measured on macOS 15, SBPL
rejects `127.0.0.1:<port>` with `host must be * or localhost in network
address`. The port is a number the kernel assigned, never model input.

The bind rule is deliberately absent. A proxy-mode jail is a client only: an
outbound `connect(2)` on macOS needs no bind allowance, and a rule allowing a
bind on the loopback would let a jailed process hold a port other local
processes could reach. An earlier revision of this change granted
`(allow network-bind (local ip "localhost:*"))` while this document and the
profile's comment said "no bind"; that rule is removed and nothing else is
widened.

This macOS profile has never been applied on an unjailed host: it has been
rendered and read in tests, and the removal of the bind rule is unverified at
runtime until `make selftest` runs it. Stage 2 is given the proxy port as
`--egress-port <port>` and reports the applied entry from inside the profile;
an argv built before the port was known carries no such flag, so the helper
builds the command line of stage 2 only after the profile has named the port.

On both platforms the helper adds `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY` and
their lowercase spellings to the jailed environment, pointing at the proxy,
with an empty `NO_PROXY`. They are added regardless of `env_allow`: a proxy
mode whose payload cannot find the proxy is a mode with no route. The broker
still decides every other environment name.

**The loopback listener is authenticated per execution.** On the host's
loopback any local process can reach the helper's listener while the execution
runs, so the allowlist alone does not say who may use it, and on macOS there is
no namespace to keep other processes out. The helper therefore mints 16 random
bytes per execution and puts them in the injected URL as the password after a
fixed username: `http://loom:<token>@127.0.0.1:<port>`. That is the one proxy
URL form every HTTP client (curl, Go, Python's requests, git) reads the same
way, turning it into `Proxy-Authorization: Basic base64("loom:<token>")` on
each CONNECT. A passwordless `http://<token>@host` is not: clients disagree
about whether the token is the username or is dropped, so the helper never
emits it.

The proxy decodes the Basic credential and accepts it when the password is
the token, under any username, or when the password is empty and the username
is the token, so both URL spellings work; a credential that is neither is
refused with 403 before any host is judged. The token is compared in constant
time and never logged. The witness of the self-test sends the header a real
client would send for the injected URL, rather than re-writing the credential. A process that did
not inherit the payload's environment cannot guess the token, and one that
copies it from that environment faces the allowlist like the payload does.
The URL is the only place the token exists: it is not staged in the guest's
configuration, not passed in any other variable, and the helper's own copies
are dropped when the execution settles with the listener.

### Where it runs

`jail.Start` refuses proxy mode, naming it, rather than run it on a weaker
jail: on Linux without bwrap, without seccomp filtering, or with a bwrap that
failed the loopback namespace probe, and on macOS without the Seatbelt binary. An invalid host glob and a non-empty `proxy` address are
refused the same way.

### The report

The enforcement report carries an applied entry for the proxy instead of a
skip. On Linux, stage 2 reports `network-proxy:port=<P>,mode=unix-relay` once
it has started the relay and the relay is listening. On macOS, stage 2 reports
`network-proxy:port=<P>,mode=loopback-listener` from inside the profile. As
with `bwrap` and the mount audit, the entry is claimed only when stage 2
reported: a stage 2 that died says nothing about the proxy and its silence is
`skip:stage2: …`.

### The broker

The broker half is a separate commit. It stops `narrow_unenforceable` from
downgrading a proxy policy to network-off, carries the `deny` list on
`NetworkProxy`, and demands the `network-proxy` entry for the mode in its
required-layer matrix.

## Alternatives

*Keep failing closed to network-off.* Correct and already shipped, but a
policy that names one host would forever run with no network. Rejected once a
real enforcement exists.

*Dial the operator-named `proxy` address.* The wire has carried a `proxy`
string since the vocabulary was frozen. Forwarding to it would put the
allowlist's enforcement in a proxy the helper has not vetted, so a wrong or
hostile address would decide egress. Refused until something needs it; the
key stays on the wire so an older broker still round-trips.

*One long-lived proxy shared by executions.* It would need to tell executions
apart to apply the right allowlist, and one bug there would cross two
executions' egress. A listener per execution has no such state to get wrong.

*Bind the socket on the host's loopback on Linux too.* The jail's network
namespace is exactly what keeps a payload's TCP sockets off the host's
loopback; listening there would reopen it. Rejected.

*Allow any port in CONNECT.* An allowlisted host often runs other services on
the same address; a fixed port keeps the allowlist to HTTPS. Rejected.

## Cost

Jailed code gains the host kernel's TCP code on IPv4 stream sockets, through
the same socket calls loopback mode already admits (protocol-change/115), and
the same denial of io_uring and of every other socket family applies. On macOS
the profile's one outbound port is a route to the helper process that did not
exist before, and the mach-lookup set of full network access is granted in
proxy mode because the system frameworks a TLS client uses ask for those
services.

Each proxy-mode execution costs one listener and one goroutine per tunnel,
bounded, and on Linux one more process inside the jail. An AF_UNIX socket path
is limited to about a hundred bytes, so a helper whose `TMPDIR` has a long name
cannot create the socket; that execution is refused with an error naming the
path length and the `TMPDIR` to shorten.

The proxy sees only destinations. It does not read tunnelled traffic, so it
cannot log or limit what passes through a tunnel to an allowed host, and an
allowed host is reachable for whatever it serves on 443.

## Tests

The wire: `deny` decodes beside `allow`; absent and nil mean none; a wrong type
and a `deny` on another mode are refused naming the key; a policy without
`deny` encodes to the bytes it did before, and the golden fixtures still decode.

The matcher: exact, case and trailing-dot folding, the wildcard and the bare
domain it does not cover, the lone `*`, deny winning, an empty allowlist
admitting nothing, and every invalid entry refused and named.

The proxy, over pipes without a jail: an allowed tunnel carries bytes both
ways, a denied host and a denied-by-deny host get 403 with one decision line,
eight shapes of refused request, an oversize request line, a truncated header
block, and a half-close still receiving the far side's answer.

The guards and the credential of the proxy: an IP literal target is refused,
the dial guard refuses loopback, link-local, unspecified and multicast
addresses, allows private ones and never quotes an address, the guarded dial
answers 502 for a name that resolves to the loopback, both Basic spellings of
the token are served and every wrong one is refused, and a real HTTP client
configured from the injected URL tunnels to an allowlisted host and is refused
with a wrong token. Closing the proxy ends an open tunnel on the client side.

The wiring of the jail: the proxy profile carries one outbound rule naming only
the proxy port, no full-network grant and no bind rule, a profile with no port
grants no IP destination, `seatbelt-net` is still reported, the proxy entry is
claimed only when stage 2 reported, the proxy flags reach the command line of
stage 2, every refusal names the missing layer, the argv of the proxy takes the
loopback namespace preconditions, a non-empty `proxy` is refused, the socket
mount follows the masks and the scratch tmpfs and is not counted by the mount
audit, the relay carries a CONNECT to the socket of the proxy, and closing a
sidecar releases its listener. Unit tests reach a loopback target through a
test hook on the dial of the proxy; nothing the helper serves sets it.

On a Linux host with bwrap, in a real jail: the payload cannot connect to a
listener on the host loopback, the sockets the relay does not need are still
refused, the report carries the applied proxy entry and no skip, and the proxy
decides by the allowlist. The self-test gains the probe "egress proxy admits an
allowed host and refuses a denied one", which reports SKIPPED with the reason
where the mode cannot run.

Its targets are names under `.invalid`, the reserved TLD that never resolves
(RFC 2606): `allowed.invalid:443` for the admitted case and `denied.invalid:443`
for the denied one, on the one port a CONNECT may name. The dial guard of the
proxy refuses the loopback, so the probe cannot use `localhost` the way a unit
test does. The proxy dials from the host, the admitted name does not resolve,
and the proxy answers 502 (`proxy-dialed`); the denied name is refused by the
allowlist with 403 (`proxy-refused`). Both answers come from the proxy, so both
are evidence that the request reached it from inside the jail; the first also
shows the allowlist admitted the host and the host-side dial was made.

What is not verified at runtime, and is said to be so: the Linux path has
never been executed by the author of these tests, who worked on macOS, and the
macOS profile has never been applied on an unjailed host. The unit tests cover
the decisions, the guards, the credential and the shutdown of the proxy; the
wiring of the jail and the profile are read, not run.

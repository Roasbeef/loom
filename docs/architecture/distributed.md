# The distributed runtime

A distributed Loom runs one session on two machines. The orchestrator keeps the
conversation: the runtime, the session's SQLite store, approvals and the
provider keys. The executor keeps the checkout and runs the session's workspace
tool calls beside it. Both are the same release, joined by TLS Erlang
distribution with pinned certificates, and a single machine that plays both
roles is the ordinary local daemon. This page is for an engineer who knows the
single-machine architecture and needs to reason about the distributed one, and
in particular about what happens when something fails.

The design of record is
[the distributed runtime note](../design-notes/distributed-runtime.md). The
wire, durable formats and rules, with every addendum, are in
[protocol-change/078](../../protocol-change/078-distributed-runtime.md). The
operator's side is [the setup guide](../distributed-setup.md). The work is
issue #697 and PR #923. This page explains how the parts fit and links to those
documents for detail rather than repeating it.

## The cut: `ToolSurface.run`

Every tool effect already leaves the runtime through one function slot,
`run: fn(ToolRun) -> ToolOutcome` on `effects.ToolSurface`
(`runtime/effects.gleam:321`). The strand driver calls it on an effect process
after the call's intent and effective arguments are committed. Both sides of
the slot are plain data: a `ToolRun` carries the operation, step, source index,
strand, call, arguments, replay policy and consumed grants, and a `ToolOutcome`
carries a finished `AgentMessage` or a failure reason. No closure, port or
local handle crosses it. The distributed runtime puts the machine boundary at
that slot, so a remote session sends whole tool calls to the executor and gets
outcomes back: one round trip per call, never one per file access.

```mermaid
flowchart LR
    clients["clients<br/>(terminal, web)"]
    subgraph orch["orchestrator"]
        o["runtime, session SQLite,<br/>catalogue, approvals, clearance,<br/>provider keys, hooks trust,<br/>owner tools"]
    end
    subgraph exec["executor"]
        e["checkout, broker,<br/>helper pool and jail, jobs,<br/>LSP, code mode,<br/>execution ledger"]
    end
    clients --> o
    o -- "Attach, Run, Query, Ack<br/>(TLS Erlang distribution)" --> e
    e -- "replies, owner callbacks" --> o
```

The cut sits there for three reasons. The runtime already makes a call durable
before the effect starts and already stages an outcome that is unknown, so a
remote call needs no second custody system. The executor can run main's own
workspace plane unchanged: `serve.assemble_in` was split into a
conversation half and a workspace half, and a remote session asks the executor
to run the same workspace half that a local session runs in-process. Local and
remote therefore share one assembly and cannot drift apart. And everything below
the cut (code mode, the LSP manager, the jobs actor, the broker) runs beside the
files it reads, so no LSP byte, capability socket or helper frame crosses the
network.

Protocol-change/078 records the two rejected cuts: a typed RPC per
filesystem operation, which is what PR #819 built, and a remote broker
dispatcher, which would have left harness-side tools reading the
orchestrator's disk.

### What stays on the orchestrator

The orchestrator keeps everything that belongs to the conversation or to the
user. That is the runtime and its strands, the session store (conversation
tree, registers, facts, approvals, grants, budgets), the catalogue, peer mail,
memory, the provider credentials, MCP clients, `~/.loom`, user-level hooks and
the hook trust record. Clearance stays here: `wiring.clear` is pure over the
tool declarations, so the orchestrator builds declarations for the workspace
tools from the executor's census and clears every call before it is sent.
Approvals park here, beside the durable escalation record.

Tools that act on the conversation rather than on the checkout also run here:
`agent_*`, `history_search`, `remember`, `schedule_*`, `context`, `advise`,
skills and the peer tools. `client/tool_placement` is the name table that says
which side runs each tool, and its test asserts that every registered tool is
placed exactly once. A remote session refuses a tool with no placement instead
of running it on the orchestrator.

### What runs on the executor

The executor runs the workspace plane: the broker, the helper pool and its
jail, the executor service, the workspace tools (`fs_*`, `bash`, `grep`,
`working_directory`, `code_mode` and the job tools), the jobs actor, the LSP
manager and the code-mode host. It holds the checkout, the `.codemode` work
directory, toolchains and caches, a session's blob store, and its own machine
configuration (`[tools]`, `[workspace]`, `[lsp]`, `[jobs]`, `[secrets]`). The
blob store (the overflow of a large tool result, and the artifacts a code-mode
program emits) is `<state>/blobs/<session>` in the executor's state directory,
outside the checkout and outside the scope directory. A close removes the scope
directory but not the blobs, because a reopened session still reads the blobs
its transcript names, and every jail on the executor masks the directory. The
rule behind the split is that configuration naming a path on a machine lives on
that machine. The orchestrator never interprets an executor path, and the
executor never opens the conversation store.

When a workspace host starts a session's plane it returns a census: platform
and enforcement level, the toolchain probe, language servers, the shell, the
Git program, the workspace root as an opaque string, the text of the
workspace's guidance files, the bytes of its project hook files and the base
policy summary. The orchestrator renders and pins the system prompt from that
census, and checks the hook bytes against its own trust record before any hook
runs.

### Callbacks from the executor

A workspace tool sometimes needs the orchestrator while it runs. The executor's
plane receives an `OwnerServices` record of functions, exactly as a local plane
does, and for a remote session each function is a message to a per-session
owner port on the orchestrator (`remote/owner_link` sends, `remote/owner_port`
answers). The plane cannot tell which kind it holds. The callbacks are an
escalation for approval, the reserved facts (`client/working_directory/` and
`job/` only, fenced in `owner_services`), a background job's completion notice,
strand activity and wakes, live output tails (casts that may be dropped), and a
code-mode satellite's owner-bound capabilities (`strand.*`, `notes.*`,
`schedule.*`, `peer.*`). A satellite's `fs.*`, `kv.*`, `report.*`, `proc.*`,
`jobs.*` and `lsp.*` requests are served on the executor beside it.

Every callback is a monitored call with a budget. If the owner port dies, the
connection drops or the budget runs out, the function returns the in-band
failure its type allows: an escalation settles as refused, a fact operation
fails with `owner unavailable`, a capability is denied with
`owner_unavailable`. The tool run that asked therefore reaches a terminal
outcome instead of waiting on a reply nobody will send. An escalation's budget
is the call's remaining time plus a two-second slack, and it crosses the wire as
a remaining duration because the two clocks differ.

### Callers that are not tools

Hooks, goal checks, Git observation and the worktree diff run commands through a
`broker.Broker`, which is a subject and a clock. A remote session holds
`broker.over(census.broker, clock)`, a handle on the executor's broker subject,
so `clear_call`, `cancel` and `abort` work as they do locally and output streams
back to the caller. A `CallSpec` carries an absolute deadline that the
executor's broker compares with its own clock, so these callers read
`Half.call_clock` rather than the local clock (see "Two clocks" below). The
workspace path they put in a spec comes from the census as an opaque string.

### What a remote session refuses

Two features read orchestrator-side state that has no executor counterpart
yet, and a remote session refuses them rather than half running them: extension
tools and operator-added directories. Foreground and background `code_mode`
work, and so do MCP façades inside code mode; see "Background code mode and MCP
on a remote session" below. A remote failure never falls back to a local path,
because a remote session's orchestrator has no workspace path to fall back
to.

## Trust and transport

Orchestrators and executors are mutually trusted and administered by one
operator. A connected node has the full privileges of an Erlang peer: it can
spawn processes and call any function on the other node. So compromising an
executor's VM compromises the orchestrators it talks to, and the operator
accepts that cost when enrolling a machine. The design therefore draws its
boundary around who may connect, and does not try to defend one connected node
against another.

Some checks compare a node a message declares with the node it came from, such
as the `from_node` of a move's activation
(`client/remote/orchestrator_port.gleam`). The node is read from the pid in the
message's reply subject, and the sender supplies that pid. Such a check catches
a misconfigured peer and keeps each port to its job. It does not stop an
enrolled peer that wants to misattribute a message, because that peer can
already call any function on the node. Enrolling an orchestrator is the trust
decision, and no check inside a message adds to it.

### Untrusted executors

Everything above is the trusted mode, and it stays the default. An executor whose
`[executors.<name>]` row says `trust = "untrusted"` is never a distribution peer
([protocol-change/109](../../protocol-change/109-untrusted-executors.md)). The
orchestrator holds one `client/remote/untrusted_link` per such executor,
registered under a name on its own node, and that name is the `Address` the
session's `Reach` holds, so the surface, the scope record and the owner port send
the same `HostMessage`s they send to a trusted executor. The link dials the
executor's `client/remote/untrusted_gateway` over TLS 1.3 with a pinned leaf on
each side and carries 078's vocabulary as length-prefixed JSON frames
(`client/remote/untrusted_wire`, `client/remote/untrusted_codec`), with every
`Subject` replaced by a request id or by a binding the link mints per attach.

```mermaid
flowchart LR
    subgraph orch["orchestrator"]
        s["surface, owner port"] --> l["untrusted_link<br/>(a name on this node)"]
    end
    subgraph exec["untrusted executor (no distribution)"]
        g["untrusted_gateway"] --> h["host, ledger, plane"]
        h -- "OwnerMessage" --> p["proxy per binding"]
    end
    l -- "request, cancel, answer<br/>(TLS 1.3, pinned, JSON frames)" --> g
    p -- "callback, response" --> l
```

The differences from the trusted mode are these.

- **Callbacks are checked.** The gateway gives the host a proxy per binding in
  place of the owner port; the proxy sends each `OwnerMessage` as a callback on
  the connection the orchestrator opened. The link passes a callback to the owner
  port only if its binding is one it minted and has not retired, its id is fresh,
  and, for an escalation, a capability, a tool-list check or a tail, it names a
  `run` the link has in flight for that session (an escalation must match the call
  exactly, arguments included). A capability or a tool-list check may instead name
  a background execution whose `start` is outstanding, and a background launch or
  interaction must come from a `code_mode` call in flight. Anything else is
  answered with the failure its type allows.
- **A link with no binding for a session refuses its work.** A `run` or a `start`
  for a session the link holds no binding for is answered `NoPlane` by the link
  and never sent. This is the case of a link started in place of a dead one
  while the executor still holds the session's plane: the surface attaches
  again, the attach mints a binding, and the executor rebinds the plane it has
  (protocol-change/116). An `attach`, a `close`, a query, an ack and a stop need
  no binding.
- **Everything returned is decoded totally**, against the kind of reply the
  request waits for. A frame that does not decode, a reply of the wrong kind, a
  reply to an id never issued and any frame only an orchestrator sends close the
  connection.
- **The link re-sends.** It keeps every outstanding request's bytes and sends them
  again on the next connection, which is the re-send the surface performs after a
  distribution partition.
- **Cancellation is a frame.** The link monitors each asker and sends `cancel`
  when it dies; the gateway kills the waiter that owns the reply subject the host
  monitors, so the host reads the same abort. When a connection drops, its
  waiters exit with `noconnection`, which the host reads as a partition, so a
  partition never cancels a call and a cancel after the re-send still does.
- **An unreachable executor fails the bounded requests.** When a dial fails,
  the link refuses its outstanding listings with `Unreachable`, and its
  outstanding attaches after a few seconds of consecutive failed dials, as a
  dropped distribution connection would make the surface do. Closes, runs and
  lookups wait for the next connection.
- **State transport is pulled.** `state_chunk` and `state_fetch` are both the
  orchestrator's requests; the executor pushes nothing.
- **Background code mode rides the same rules** (slice 2 of 109). A launch is a
  callback; the record's worker sends `start_execution` as a request, so its
  death cancels the program and a partition leaves it running, and the start
  re-sent on the next connection joins the program or reads the value it stored.
  `stop_execution` is a cast like `ack`.
- **Not carried yet:** remote evolution, and the census's broker subject. The orchestrator puts a refusing broker handle in the census, so
  project hooks, goal checks, Git observation and the worktree diff are refused on
  an untrusted executor, and it records the evolution census as `Uncompiled`.

### Who may connect

`client/distribution` is the membership layer. It starts distribution and
connects to configured peers, and sends no message of its own. The checks are
these:

- **TLS with pinned leaves.** Nodes connect over `inet_tls_dist`. The verify
  function (`verify/4` in `client_distribution_ffi.erl`) keeps every PKIX
  failure, and for the leaf it requires a SHA-256 that matches a configured pin
  and a single node-name SAN (the certificate's only DNS name containing an
  `@`) equal to that same pin's node name. Both directions check, so a stolen
  certificate for another node, or a matching pin issued by another CA, is
  refused.
- **No automatic connection.** `dist_auto_connect` is `never`. A send to a node
  nobody connected to is dropped rather than dialled, and the only connections
  are the ones `distribution.connect` makes, under a weft deadline, to
  configured peers.
- **Hidden nodes and an allow list.** The node starts hidden, so two
  orchestrators connected to the same executor do not become connected to each
  other through it. `net_kernel:allow` lists only the configured peers, between
  one and 32 of them.
- **A shared cookie.** All nodes of a deployment hold one cookie, which must be
  the VM's own `$HOME/.erlang.cookie` with mode 0600; the emulator reads the
  cookie from there and nowhere else. The cookie is a second check behind TLS,
  not the boundary.

The verify function does not compare the certificate's node name with the name
the peer claims in the distribution handshake. Among pinned peers no per-node
identity is established at the distribution layer, so a pinned node can present
itself as another pinned node. That stays inside the trust envelope, since every
pinned node already holds full Erlang privileges, but nothing in the design may
assume a message came from the node it names on the strength of the connection
alone.

### Who dials whom

Orchestrators dial; executors never do. An orchestrator connects to an
executor when a session opens, and to a peer orchestrator when it asks the
session directory, sends peer mail or moves a session. No connection is made at
startup. An executor's owner callbacks travel back over the connection the
orchestrator made, and when that connection is gone they fail in-band. An
executor therefore needs two inbound ports (`epmd` and its fixed
`listen_port`). An orchestrator with no peer orchestrators is dialled by nobody
and can run without a reachable listener; in a deployment with two, each is
dialled by the other.

The listener binds every interface unless `[distribution] listen_address` names a
loopback address ([protocol-change/106](../../protocol-change/106-distribution-launch-and-listen-address.md)).
An orchestrator that nobody dials sets it and opens no port on the network; an
executor must not, because its orchestrator's connections arrive from another
machine or, for a microVM guest, from the virtual gateway at 192.168.127.1, and a
loopback listener refuses both. The address is applied as the kernel parameter
`inet_dist_use_interface` when `distribution.start` runs, alongside
`listen_port`, so it is not part of the options file and the boot comparison
below is unaffected.

### Staged launch validation

Before retiring a running daemon, the updater can invoke the staged server's
internal exit-only launch preflight with the captured config and options. The
same native validation used at startup checks the private key against the leaf,
leaf node identity, CA decoding and cookie home. The peer trust CA need not
issue the local leaf. Validation reads and replays a ledger and checks authority,
member and reference relationships without starting its owner or repairing the
file. Only the owning startup repairs a torn tail. Runtime distribution startup
can still fail after these read-only checks, for example when epmd is unavailable.

### Ledger mode

`[distribution] ledger` replaces `[[distribution.peers]]`
([protocol-change/086](../../protocol-change/086-membership-ledger.md)); a
document with both is refused when it is read. The two modes differ in where
the pins come from and nothing else: the PKIX checks, the exact node-name
check, the cookie, `dist_auto_connect = never` and the hidden node are the
same.

In ledger mode the options file names no pin. The verify state is the atom
`live`, so the file is a function of the credential paths and an enrollment
never changes it, and the boot check that compares the loaded file with what
the configuration generates is unchanged. For a leaf, `verify/4` reads the row
`pins` of the protected ETS table `loom_dist_pins`, a map from a 32-byte pin to
the node name that pin must present. A pin missing from the map is refused with
`peer_identity_mismatch`, and a missing table or row with `ledger_unavailable`.

**The ledger process owns the table.** `loom_ledger` (`client/ledger_service`)
creates it and is the only process that writes it, through the observer of
`client/ledger_trust`. The table is created when the process starts, from the
ledger the file replayed to, and its `pins` row is replaced with one insert
after each entry has been appended to the file, so a handshake reads the old map
or the new one. The table is deleted when the process ends, and every handshake
is then refused until it restarts. The pin table of a node is a function of the
applied prefix, and that is the whole of what `ledger_trust` publishes: the
pins of the active members this node is linked to. A node that is not an active
member publishes the empty table. The table holds at most 63 pins, because the
fold allows 64 active members (`ledger_trust.max_peers`), and the allow list
grows by one name for each node an entry names, so by at most the file's 10,000
entries: the 256 names ever enrolled bound member names, and re-upserting a name
with a new node is legal. The 32-peer cap of static mode does not apply.

**The order at boot** is fixed by the table. `client/ledger_boot` opens and
verifies the file, requires this node to be an active member, starts the ledger
process, which publishes the table, and only then calls `distribution.start`.
The listener never exists without a table, so there is no window in which the
first peer is refused with `ledger_unavailable`. The process does not need
distribution to start: `net_kernel:monitor_nodes` is valid on a VM that is not
yet distributed. Once distribution is up, the linked members are added to the
allow list and the process is told to dial. The daemon keeps the process's
handle in `daemon/main.Config.ledger`.

**What an entry does.** After the append, in this order, the process publishes
the new table, adds the linked members to `net_kernel:allow/1`, and disconnects
every connected node that the new table no longer lists or whose pin the entry
replaced (`ledger_trust.stale`). The allow list only grows and a revoked name
stays on it. It checks the name of an outbound connection and the host of an
inbound one, so the pin is what refuses a revoked member. A pin is checked
only at a handshake, so the disconnect is what ends a connection that is
already up. A renewed member's connections are dropped as well as its pin
replaced, since the old certificate may be the reason for the renewal.

**What a node-up does.** The process subscribes to node changes of all types.
On each node-up it judges the node against the ledger it holds when it handles
the message, and disconnects it unless it is a linked active member. The
message is behind any publish in the process's mailbox, so a handshake that
read the old row and completed after a revoke was published ends here, and no
timing assumption is involved. `ledger_live_test` orders exactly that: a hook
holds the process in front of the publish, a node connects on the old row,
the process is let go, and with the sweep of the entry left out the node-up
check alone ends the connection. Removing the check makes the test time out.

**A node whose own entry is revoked** is left with the empty table. Every
handshake is refused in both directions and every connection is dropped. Its
`net_kernel` keeps running, but no entry can reach it over the network
afterwards: its peers have swept it, it dials nobody and it accepts nobody. The
entry that enrolls it again arrives through `import` on its own machine, or
through a new bundle and a restart. A node that was down across its own revoke and
re-enrolment, and receives the revoke at the end of one 64-line pull batch and the
re-enrolment in the next, self-revokes and drops its connections in between;
recovery is `import`.

**Dialing.** An orchestrator keeps trying to reach the executors it is linked
to that are not connected and have not reported the current head. A pass every
5 seconds attempts each one that is due: the first at once, then 5 seconds
later, doubling to 5 minutes. An attempt runs in a process of its own through
`distribution.connect`, which resolves the name against the published table, so
a slow handshake never holds up heads or offers. Its outcome is not reported: a
connection that comes up is a node-up and the head the executor then reports
ends the dialing. Executors do not dial.

**Peer tables.** `[executors.<name>]`, `[orchestrators.<name>]`, `[spawners.<name>]`
and `[directory] members` name a peer by node. In static mode the node must be
a `[[distribution.peers]]` row. In ledger mode parsing a table checks its shape and
never reads the ledger, because a session parses these tables on every create and
open and the ledger changes while the daemon runs. The daemon compares the rows
with the ledger once, at start (`client/ledger_reference.audit`, called from
`daemon/main` after the ledger process holds the file). A row naming a node that no
entry ever named is refused. A row naming a node that was a member and is no longer
an active member this node is linked to is accepted as inert and logged as
`daemon.ledger_row_inert`; a call through it fails because `distribution.peer`
resolves only names in the current pin table. A daemon with a ledger has no
`[directory]` table: the session directory's members are the ledger's members whose
`directory` standing is `voter` or `learner`, derived at start by
`daemon/main.ledger_directory` and read again by the member actor on every tick, and
the Ra leader removes the members the ledger unseats
([the directory page](directory.md), "Following the membership ledger").

The executor names that a pool lists and a spawner places on get the same
treatment (`ledger_reference.audit_names`, logged as `daemon.ledger_name_inert`),
because the ledger can give an executor a row that no table defines.

**Derived rows.** An orchestrator does not need a table for a machine the ledger
says it is linked to. `client/ledger_rows` turns the members of its pin table into
`[executors.<name>]` rows (the executor members) and `[orchestrators.<name>]` rows
(the orchestrator members), named as the ledger names them, with no declaration and
no address. A row the operator wrote wins: a derived row is dropped when a written
row has its name (the written row overrides it, as design note section 12 says) or
its node (so one machine is never listed twice, and an orchestrator's node stays
unique). A node that is not an active orchestrator derives nothing, and an
orchestrator in the session directory derives only the orchestrators that are in it
too. Spawners are never derived.

A part of the daemon that outlives a request holds a `client/roster.Roster`, a
function that returns the rows. The session importer, the movers, the session
directory, the remote spawner and the server read it when they decide, and a
ledger-backed roster asks the ledger process, so an executor enrolled after the
daemon started is the next `sessions.create`'s and a revoked one stops being
offered. A session already open keeps the rows it was assembled with, and the
connection to a revoked member fails as one to a machine that is down. A ledger
process that does not answer leaves only the written rows, so a member that cannot
be confirmed is not offered. A static daemon wraps its parsed lists in a fixed
roster, and nothing else about it changes.

**Control commands.** `ledger.append`, `ledger.entries`, `ledger.status` and
`ledger.holdings` are owner-only commands of the control socket
(`client/ledger_control` holds both halves). `ledger.append` offers lines to the process in order through the
acceptance procedure, so the socket adds no trust beyond the owner check, and a
refused line is `ledger_invalid` with the step as its message. `ledger.entries`
is the local twin of a `Pull`. `ledger.status` reports the head, this node's
standing (`ok`, `revoked`, `not_enrolled`), each active member with the head it
last reported, and the last refusal. A frame is 64 KiB in both directions, so a
page of entries and an append are cut to 48,000 bytes of lines as well as 64
lines. A daemon with no ledger answers `not_found`. `ledger.holdings` asks the
orchestrators the daemon is linked to, and the daemon itself, what their catalogues
hold (`client/ledger_holdings`), and the daemon's own `deployment.status` carries the
body of `ledger.status` under `ledger`, so one read shows the head, which members
reported it, how long ago, and the last refusal.

**Holds.** The orchestrator port answers one more question,
`orchestrator_port.Holds`: how many sessions the catalogue owns, and how many are
placed on each executor, by node. It is the subset of protocol-change/085's `Report`
that the operator's check needs, and it runs apart from the port because it walks
the catalogue. A catalogue that cannot be read produces no answer, never a zero.

**A node tells the peer it pulled from.** After a pull that moved the head, the
node sends its head to the peer it pulled from as well as to the others. The
source already holds the entries but cannot know they were applied, and it learns
a peer's head only from a `Head` message, so without this the origin of an entry
would see no peer confirm it until the next 60 second tick.

### The operator's commands

`client/daemon/ledger_cli` holds `enroll`, `revoke`, `renew`, `log` and `import`,
which run on the operator's machine and need no daemon of their own. A signing
command unlocks the kept authority key, takes a lock on the operator's copy of
the ledger (`<authority dir>/ledger.log`), and asks a daemon for its head. A
daemon that is ahead has its lines pulled and verified into the copy first
(`client/ledger_sync`), and a daemon that holds a different entry at a sequence
number the copy has stops the command, so two machines holding the key cannot
fork the ledger by accident. The entry is built from the fold state by
`client/ledger_operator`, run through `membership_ledger.check`, signed and
appended to the copy. The daemon then gets every line it lacks, and the command
polls `ledger.status` for at most `--wait` seconds (10 by default) and prints
which members hold the new head. The member just enrolled or renewed is listed
and not waited for, since it cannot confirm before its bundle is installed. With
no reachable daemon the entry stays in the copy and the output says to run
`import` on a member's machine.

`enroll` and `renew` mint a certificate under the kept authority and write a
`/2` bundle with the whole ledger as of the new entry. The cookie in it is the
deployment's, kept in `<authority dir>/cookie`. A renewal's bundle carries no
`[executors]` rows or workspaces, so installing it over the node's old install
does not conflict with edits the operator made to them. `revoke` refuses when it
would leave an executor with no orchestrator linked to it or cut members off from
the rest, and when it would strand sessions, unless `--force`. The second check asks
the daemon the command talks to for `ledger.holdings` before anything is signed.
For an orchestrator it reads that orchestrator's own count of sessions. For an
executor it adds up what the orchestrators linked to it placed on its node, which
still works when the executor is the machine that is gone. An orchestrator that does
not answer, and a daemon that cannot be asked, are unknown and refuse the revoke as
a count above zero does, so the revoke of a laptop that is off needs `--force`. The
ledger itself never vetoes: a log fold cannot see sessions, and a veto at apply time
would give two nodes different tables from one log.

### Tools

An inspection tool (pickglass, Observer, `erl -remsh`) is an Erlang node, so on
a TLS deployment it passes the same handshake as a peer. The operator enrolls
it as a member with the role `tool`
([protocol-change/096](../../protocol-change/096-tool-members-and-profile-over-tls.md))
and the daemon's verify callback does not change: the tool's pin is in the table
of the daemon it lists in `links`, and its certificate carries exactly the name
it starts under. A tool is never in the directory, nothing lists it, no daemon
dials it, and the holdings check of a revoke skips it. `distribution_plan.Role`
has the variant, `role_from_word` (plans and bundles) refuses the word and
`member_role_from_word` (the entry decoder) accepts it.

`loom distribution attach-file` (`daemon/ledger_cli.attach_file`) enrolls one and
writes `ca.pem`, `tool.pem`, `tool.key`, `.erlang.cookie`, `node` (the tool's node
name and a newline) and `ssl_dist.conf` into a private directory, the shape
`pickglass attach --attach-dir` reads. `--for pickglass` defaults that directory to
`NAME` under the attach root (`$PICKGLASS_ATTACH_HOME`, else
`$HOME/.pickglass/attach`) and prints `pickglass attach --node D --attach NAME`;
Loom agrees with pickglass on the layout and has no dependency on it. The authority
lookup (`client/authority_home`) names the installed ledger's deployment id in a
no-key error, and falls back to the `authority-home` file `provision` writes and
`install` copies beside the ledger, used only if that home holds the sealed key.
`client/distribution_attach` renders the options file
and the recipe. The file names only stock `ssl` options (the three credential
files, `verify_peer`, the TLS versions) in a `client` section alone: a tool must never listen, since a listener would trust the authority and not the ledger, so the recipes add `-hidden -dist_listen false`, because the tool's VM does not have
Loom's verify function and does not need it: the daemon is the side that pins.
A `renew` of a tool is refused, since no bundle holds its key. The operator and
tool-user roles and the `attach-file` errors are in [Attaching Pickglass or
another tool to a TLS
deployment](../distribution.md#attaching-pickglass-or-another-tool-to-a-tls-deployment).

The profile launcher (`scripts/profile-launcher.sh`) no longer conflicts with a
`[distribution]` table. For the daemon role with `LOOM_DISTRIBUTION_OPTFILE`
set it neither names the VM nor points `HOME` at a throwaway cookie, so the VM
boots as this section describes, plus `+Muatags true`.

### Booting a distributed VM

The daemon boots without a node name and starts distribution itself, from
`daemon/main.prepare_startup`, before the catalogue or any session is opened.
`distribution.start` refuses a VM that was not booted for it, each with its own
`BootRefusal`: it requires OTP 29 or newer, `-proto_dist inet_tls`, an
`-ssl_dist_optfile` whose content equals what `tls_options` generates from this
configuration and is private, and no `-name`, `-sname`, `-setcookie`,
`-nocookie` or `-ssl_dist_opt`. The launcher `bin/loomd` adds the two flags when
`LOOM_DISTRIBUTION_OPTFILE` is set and changes nothing otherwise. A daemon with
no `[distribution]` table never starts `net_kernel`, and its sessions never
consult a ledger.

**Who sets the variable.** `loom` does, for a daemon it starts
([protocol-change/106](../../protocol-change/106-distribution-launch-and-listen-address.md)).
`tui/bootstrap.daemon_launch` runs inside the launch callback, which is reached
only for a vacant endpoint under the launch lock. If the configuration the daemon
will load has a `[distribution]` key and the launcher's environment does not
already set a non-empty `LOOM_DISTRIBUTION_OPTFILE`, it deletes
`<state>/distribution-launch.options`, runs `loomd distribution options` to write
it again, and spawns `env LOOM_DISTRIBUTION_OPTFILE=<that file> loomd ...`.
Rendering on every start is what keeps the file from going stale, and shelling to
`loomd` is what keeps one function producing both the file and the text that
`distribution.start` compares against it. A refused render fails the start with
the renderer's message. An explicit variable is left as the operator set it.

A daemon started directly through `bin/loomd` is not covered, on purpose. The
launcher is a shell script that runs before any Gleam does and cannot read TOML;
making it find `--config` and `--state-dir` and boot a second VM to render would
cost every use of the launcher, `loomd access` and `loomd ext` included, a VM
boot, and would be written twice, since `make server-shipment` and
`scripts/release.sh` each generate a launcher. Such a daemon still needs the
variable, and its refusal says how to set it. `loom distribution install` prints
the command that does.

### How `epmd` is found or started

Distribution needs an `epmd` to register the node's name and port. `erl -name`
launches one at boot, but the daemon boots without a name and calls
`net_kernel:start/2` later, and that dynamic start never launches `epmd`. On a
machine where nothing had started one, the node would fail to register. So
`ensure_epmd` in the FFI, called by `distribution.start` before
`net_kernel:start/2`, asks the loopback `epmd` for its names under a deadline.
When nothing answers it runs `epmd -daemon` from the release's
`erts-<version>/bin`, or from `PATH` when the release carries none, and polls
for up to three seconds. It does nothing under `-start_epmd false`, which is how
an operator says `epmd` is managed elsewhere (a system service, or a forwarded
port). The port is the VM's `epmd_port`, which `ERL_EPMD_PORT` sets. When no
`epmd` can be had, the daemon exits with `EpmdUnavailable`, a fault distinct
from a credential failure. The `epmd` it starts outlives the daemon and is
shared by later Erlang nodes on the machine, as any `epmd` is.

### What the closed vocabularies limit

Version 5 added the vocabulary a session's evolution work travels in
(protocol-change/098): eight `HostMessage` constructors, the plain-data types
they carry, and `RemoteCensus.evolution`, which says whether the executor can
compile candidates and under which identity. A plane built with an
`Evolution` serves them, and one built without refuses them. Each arm judges the
scope's fence by the ledger's own check
(`exec_ledger.current`, or `current_incarnation` for the token-less inventory)
before it asks the plane, so a dead runtime hears `StaleToken`,
`StaleIncarnation` or `ScopeNotOpen` first, and a plane with no `Evolution`
answers `NoEvolution` to a current one. `EvolutionEvaluate` and `EvolutionRun`
are keyed calls, admitted like a background execution and a `Run` under the
ledger names `evolution:test` and `evolution:<tool>`; the other six change no
row.

**The evolution path.** A model reaches evolution only through `code_mode`: a
program imports `cap/evolution`. For a session on an executor whose census says
`Compiles`, the program runs on the executor and each `evolution.*` call reaches
the owner as a `Capability(OwnerCapCall)`. The owner's door calls the remote
machine (`evolution/machine/remote`), which sends the version 5 messages to the
scope's `executor_evolution` actor over the session's surface. A check or an
invocation is keyed by the `code_mode` call's key, the capability and the call's
ordinal, so a repaired link resends it and finds its row. The catalogue, the
evidence and the operator's approvals stay on the orchestrator; the executor
snapshots, builds, serves and runs. `executor_evolution` is filed in custody as
`custody.Evolution`, which ranks before the broker and the helpers, so closing
a scope or opening a new incarnation retires every generation. A restarted
executor starts with none, and the orchestrator stages a session's selection
again when the session is opened. An executor that cannot compile gives its
sessions doors that refuse with its reason.

Version 6 added the repository state transport of protocol-change/107, in two
parts that share the bump.

**Moving a state.** A state is a Git bundle named by the SHA-256 of its bytes
(`client/state_object`), kept in a node's store (`client/state_store`) and moved
in pieces of at most 256 KiB by `client/state_transfer`. A piece carries the
state's description and its offset, and every piece is answered with the number
of bytes the receiver now holds, so a sender that lost its connection asks and
continues there. The receiver judges a piece before it touches the disk (a
malformed description, a size over the store's limit and a piece outside the
declared size are refused with nothing written), appends only at the end of what
it holds, accepts a repeat without writing it, refuses a gap with the offset it
expects, and makes the state only if the whole bundle's size and SHA-256 match
the description. A mismatch discards the half-written file and stores nothing.
`send`, `relay` and `pull` are one bounded loop over a different source and
destination, so the orchestrator copies a state from an executor's store to a
target's one piece at a time and holds no bundle.

Both carriers speak the same three questions. `HostMessage` gained `StateChunk`,
`StateStatus` and `StateFetch`, and `orchestrator_port.Message` gained the same
three. Neither carries a fence: the store is the node's and a piece is judged by
its hash. `HostMessage` also gained `StateCapture`, which reads a scope's
workspace and writes the store, so it is held to the scope's incarnation and
token as an evolution write is, and a plane with no capture answers the new
refusal `NoStates`. `RemoteCensus.states` says whether the executor has what
capture and apply need, Git and a helper that enforces. A plane carries a
capture when the node has Git and a store, and one without answers `NoStates`.

Two more things ride the same fence, in the same version 6 (slice 4a of
protocol-change/107). `StateCapture` has a `content`: `WithWorkingTree` makes a
snapshot commit of uncommitted work, and `CommittedOnly` reads no working tree, so
a child's uncommitted edits stay where they are and only its commits, thin against
the state it was handed, come back. A committed-only capture of a tree with nothing
beyond its base answers no state. On an executor the capture runs in the scope's
linked worktree and is checked against the workspace's own repository, which the
configuration fixes, so a `.git` the session rewrote cannot make it bundle another
repository. `StateApply` names a state the executor's store already holds and has the
scope's workspace take it: the state is imported into the workspace's repository
under `refs/loom/in/<hash8>`, and the scope's branch `loom/<session>` is checked out
at the tip in the scope's fresh worktree. Only a worktree-mode workspace takes one,
and a `shared` workspace is refused with a reason that names the mode. A dirty
state's snapshot commit is checked out as it is, so the child sees the sender's
uncommitted work as committed content. `StateApply` says what the tree may hold
(`state_object.Ground`). On `CleanGround` it must be one the session has not written
yet, and nothing in the host enforces that: the orchestrator side must not send one
after the session's first turn. `KeptGround` is for a project's routine, whose session
keeps its tree between runs (protocol-change/172): the files it added stay and the
repository's own are set to the state's. On clean ground a tree that already contains the
tip is answered with the tip and left alone, so a resend is harmless. The apply's run
is not cancelled when the requester goes away, as an ordinary run is not, so an
orchestrator that vanishes mid-checkout leaves a whole tree and the resend finds the
tip in place. A workspace that refuses a state answers `ExecutorFault` with the
reason. The orchestrator side that calls both is the child's own session on an
executor, below.

A node's store has no lock, so `client/state_service` is the one process that
owns it and both carriers answer through the endpoint it builds. A daemon that is
orchestrator and executor at once starts one service for both. Each carrier
serves a piece in a run of its own that dies with the requester, because the last
piece of a large state is read and hashed whole.

**The session's limits.** An executor builds a scope's policy from its own
configuration, whose network is on by default, so a session that must have less
has to say so. `OwnerMessage.AskConfinement` (protocol version 8,
[protocol-change/148](../../protocol-change/148-session-confinement.md)) asks for it
once per scope build. `NoNetwork` closes the network in the executor's `[tools]`
table for that scope (`executor_plane.confined`), and `MachinePolicy` changes
nothing, so the answer can only narrow. Silence fails the build, unlike the author
below. After the attach the orchestrator reads the policy in the census and refuses
a plane that has a network the session must not have (`workspace.within_confinement`),
which catches a scope that kept an older plane. An untrusted executor that lies
about its policy is not caught, and holds the tools anyway. Today only a project's
seat sends `NoNetwork` (`serve.confinement_of`). Version 9 adds `WorkspaceOnly` for a project's router (protocol-change/155).

**The commit author.** `OwnerMessage` gained `AskGitIdentity`, which the
executor's host sends once per scope build after the version check, as it sends
`AskMcpPlan`. The answer is an optional `GitIdentity`: two lines of printable
text, trimmed, non-empty, at most 256 bytes and free of control characters, as
`protocol.git_identity_of` judges them on both sides of the link. The owner sends
none for an identity that is incomplete or fails the check, and the host treats
silence as none and never fails a build over it. An executor that receives one
publishes it through `git_identity.publish` in place of its own global identity
and adds `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`, `GIT_COMMITTER_NAME` and
`GIT_COMMITTER_EMAIL` to every tool's environment, where Git reads them before
any configuration file. A repository's `.git/config` and a tool-home gitconfig
the model overwrote then cannot change the author. `catalog.parse_tools` and the
language server profiles refuse the four names. `amend` and `rebase` keep an
existing author under the pin, because the author of a replayed commit comes from
the commit, and the pinned name becomes the committer. A session with no
identity, and every local session, behaves as before.

The identity the owner sends is the operator's global `user.name` and
`user.email` on the orchestrator's machine. An orchestrator has no sandbox broker
for a workspace it does not run, so `client/owner_identity` reads them through a
sandboxed Git runner of the daemon's own (`worktree_git.read_global_config`),
which the daemon starts when it has a `[distribution]` table. The read has the
operator's `HOME` and their own `XDG_CONFIG_HOME` and `GIT_CONFIG_GLOBAL`, no
network and nothing writable, and takes nothing else of the daemon's environment.
It is held for a minute, a failure included, so a session build never waits on
Git more than once a minute, and `serve` puts the result in the session's
registration. An orchestrator with no global identity, or with no runner,
answers none and the executor behaves as before.

The messages between nodes are values of closed custom types: `HostMessage` to
the executor host, `OwnerMessage` to the owner port, and `orchestrator_port`'s
`Message` between orchestrators. They hold only plain data and subjects, and no
function, port or atom built from a peer's input. The owner port serves only
the two reserved fact prefixes, and the orchestrator port serves only five of
peer mail's commands, one read of the catalogue, the session-move messages, the
three subagent messages and the three state messages (protocol-change/107), so a
peer cannot read a session's conversation
through them. Those limits are scope hygiene: they keep each port to its job. They are
not a security boundary, because a peer that wanted more could call any
function on the node directly.

Because the peers are trusted, a message is a typed Erlang term matched
directly, not decoded from untrusted bytes. The only guard on its shape is
`Attach.version` (`protocol.version`, 7 today). `Attach` keeps the shape it had
in version 2, so a peer of any version reaches that check, and the host
refuses a different version with `VersionMismatch`, creates nothing and stays
up. Anything newer a peer needs at attach, such as the MCP plan, is asked for
after the check. Every other message assumes a peer built from the same source:
one that does not match crashes the executor host, which halts the executor
daemon. So the upgrade order is to stop the remote sessions (or their
orchestrator), upgrade the executors and the orchestrators, and open the
sessions again; an open that still pairs two versions is refused at its attach.
The version is bumped for every changed constructor or field.

Jailed payloads stay outside all of this. Code-mode satellites, MCP servers and
language servers boot with `-proto_dist none`, their environment is built from
an allow list so `ERL_FLAGS` is not inherited, and no credential, cookie or
options file is mounted into a jail.

## Provisioning

`loom distribution` (`dist` for short, and `loomd distribution` on the daemon)
takes an operator from nothing to a trusted deployment without `openssl`. `init`
writes an example plan; `provision` reads the plan, mints one authority, one
ECDSA P-256 certificate per node and one cookie, signs a membership ledger and
writes one `<node>.loombundle` per node plus a secret-free `system.json` and
`ledger.log`; `show` prints the deployment; `install` puts one bundle's files in
place and merges its role tables into `loom.toml`; `options` renders the TLS
options file; `enroll`, `renew`, `revoke`, `log` and `import` change and read the
ledger afterwards (see The operator's commands, above). A bundle holds the node's
private key and the cookie, and no command prints either. The plan and bundle
rules call the daemon's own validators, so a bundle that installs is one the
daemon accepts. The setup guide, section 3, has the commands and the files they
produce.

The ledger is what `provision` writes by default
([protocol-change/086](../../protocol-change/086-membership-ledger.md)): a genesis
entry and one `member` entry per plan node, whose `links` and directory standing
reproduce the peer lists static mode would have written. Each node's pin table,
derived from the ledger, equals that list, and a test holds the two equal. Each
bundle (`loom-distribution-bundle/2`) carries the ledger in place of the peer
list, `decode` replays it against the bundle's own CA, and `OUT/ledger.log` holds
the same file. `install` writes the ledger beside the credentials, writes a
`[distribution]` table with a `ledger` key and no peer rows, and renders the live
options file. The ledger file is compared as a chain: a file the bundle extends is
replaced, a file that extends the bundle is kept, and two files that diverge are
refused unless `--force`. A plan with a session directory is provisioned like any
other: its directory members become voters in the ledger, the bundles list no
directory members, and the configuration `install` writes has no `[directory]`
table.

The authority key is kept: `client/authority_key` seals it with
PBKDF2-HMAC-SHA256 (600,000 iterations) and AES-256-GCM under a passphrase, in
`~/.loom/authority/<deployment id>` (directory mode 0700, files 0600), beside the
authority certificate, the operator's copy of the ledger and the cookie. The
passphrase comes from a terminal prompt that does not echo, or from
`--passphrase-file`, never from an argument. `--drop-authority` keeps no key, and
the ledger can then never be extended. `provision --static` is the older mode:
each bundle (`loom-distribution-bundle/1`) lists its peers' pins, the key is
dropped when `provision` returns, and adding a node or renewing a certificate
means provisioning again and reinstalling every bundle.

A static bundle of an orchestrator also writes `[orchestrators.<name>]` for each other
orchestrator it peers with (`distribution_provision.listed_orchestrators`), because a daemon
accepts a move only from an orchestrator it lists and the plan already says they know each
other. A ledger bundle writes none, since the daemon derives them. Letting another
orchestrator start sessions here is not implied by a plan: it needs a profile and a
placement. A `[node.spawners.<name>]` table on an orchestrator node says it, with `profile`,
`executor` and `workspace`, and the bundle then writes `[spawners.<name>]` and
`[spawners.<name>.top_level]` (`distribution_bundle.config_tables`), in both trust modes. The
profile must still be defined in the node's `[profiles.<name>]`, which the plan does not
write.

## One tool call, end to end

A remote call goes through four stages: the session open attaches once, each
call is sent as a `Run` and admitted by key into the executor's ledger, the
outcome is committed before any reply, and the orchestrator later acknowledges
it. Recovery and reconnection reuse the same messages.

```mermaid
sequenceDiagram
    participant O as orchestrator
    participant E as executor host + ledger
    Note over O: session open:<br/>connect peer, write scope record
    O->>E: Attach(version, session, workspace,<br/>incarnation, token, owner_port)
    Note over E: attach in one transaction:<br/>Created | Rebound | Reopened<br/>build plane (weft run)
    E-->>O: Attached(census, executor_now_ms, unacked keys)
    Note over O: strand driver commits intent<br/>effect process: surface.run
    O->>E: Run(key, incarnation, token, run, authority)
    Note over E: admit in one transaction:<br/>token and incarnation equal?<br/>no row: insert admitted, start<br/>admitted: join waiters<br/>terminal: stored outcome<br/>unknown or acked: RunLost
    E-)O: owner callbacks over the owner port
    Note over E: tool finishes<br/>finish: row terminal (committed)
    E-->>O: RunFinished(outcome)
    Note over O: runtime stages the outcome
    Note over O: owner port reconciler<br/>(at attach, then every 60 s)
    O->>E: Ack(key)
    Note over E: delete row, write tombstone
```

### Attach, once per open

Each time the orchestrator assembles a session it calls `surface.attach`
exactly once, before the first `run` or `recover`. The attach carries a fresh
32-byte random token and an incarnation, and the ledger makes that token the
scope's only valid one. Every strand, every strand-driver restart and every
runtime restart inside the open shares that one surface and token. A second
attach inside one open would rotate the token and get another strand's live
`Run` refused as `StaleToken`, so nothing below `remote/workspace` attaches
again.

The token is the fence against an earlier open. A crashed orchestrator, or an
open that was closed, may leave `Run` messages in flight, and Erlang orders
messages only per sender and receiver pair, so a later open cannot assume its
messages arrive after the dead open's. The ledger compares the token by value in
the transaction that admits a call, so a dead open's late `Run` is refused
however the network ordered it.

The host builds the session's plane as a weft run and answers the attach when
the build lands; a rebound attach reuses the plane it already has and is
answered at once. While a build is in flight, a second `Attach`, a `Run` and a
`Close` for that session are refused with `PlaneBuilding` before the ledger is
touched, and `surface.attach` re-sends the same attach with the same token
until its window runs out: `attach_within_s` of the executor's table, 30 seconds
unless it is set. The reply carries the census, the
executor's clock reading at the moment of the reply, and the session's
unacknowledged terminal and unknown keys.

### Run, keyed by the planner's identity

A call's key is `(session, op, step, source_index)`, the identity the planner
already uses. The host admits a `Run` by inserting an `admitted` row in the same
`BEGIN IMMEDIATE` transaction that checks the scope is open and that the
request's incarnation and token equal the stored ones. A second `Run` for the
same key never starts a second run: it joins the live run's waiters, or gets the
stored outcome, or is told the outcome is lost.

| Call row | Meaning | A `Run` for the key gets |
|---|---|---|
| none | never admitted in this scope | admitted, and the tool starts |
| `admitted` | running in this VM | added to the waiters |
| `terminal` | finished, outcome stored with its digest | the stored outcome |
| `unknown` | lost to an executor restart or a cancel | `RunLost` |
| tombstone (`call_ack`) | acknowledged in this incarnation | `RunLost`, never a start |

When the tool finishes, the host commits `finish` (the row becomes `terminal`
with the encoded outcome) before it answers any waiter. A cancelled run's row
becomes `unknown` before its worker is killed. A request for an `unknown` key
never starts the call again. The model reads `unknown_outcome_text` for a lost
call, which says plainly that the call may have run.

Admission reserves 16 MiB for each call, twice the largest file `fs_read`
returns, inside a ledger budget of 512 MiB. `finish` shrinks the reservation to
the outcome's real size, and an acknowledgement releases it. A call that would
pass the budget is refused with `BudgetExhausted`. Sixteen live calls hold
256 MiB, and the other half is room for results the orchestrator has not
acknowledged yet.

### Reconnecting re-sends the same `Run`

The orchestrator's effect process monitors the executor host while it waits.
When the connection drops, `surface.run` reconnects with a pause that doubles
from 50 ms to 2 s, and sends the same `Run` again. It keeps doing so until the
executor answers or the effect process is killed. It has no deadline of its
own, because the call's deadline lives on the executor. Messages lost with a
dropped distribution connection are never delivered later, so the re-send cannot
start a second run; admission treats it idempotently by key.

### Which `DOWN` cancels

A detached session is the other exception (protocol-change/176): its
orchestrator is restarting, and no waiter's death cancels anything until it
attaches again.

There is no cancel message. The runtime aborts a call by killing its effect
process, and the host monitors the process that owns each `Run`'s reply subject.
A `DOWN` with any reason except `noconnection` means someone asked to stop, and
when the run's last waiter is gone the host cancels it
(`cancels_run`, `remote/host.gleam:609`). A `noconnection` `DOWN` means only
that the orchestrator is unreachable. The run continues to completion or to its
own deadline, which is built on the executor's clock, and its outcome waits in
the ledger. An abort issued during a partition arrives only as `noconnection`,
so that call's cancellation is unconfirmed: the run finishes, and its outcome
stays in the ledger until the reconciler acknowledges it.

### Acknowledgements and tombstones

An acknowledgement tells the executor that the orchestrator has durably staged
an outcome, so its row may go. The acknowledgement comes from the owner port's
reconciler. When a runtime attaches, the reconciler takes the unacknowledged
keys the attach reported; every 60 seconds it asks again with `ListUnacked`. It
acknowledges a key only when `workspace.settled` says the session no longer
holds that call pending, that is, the operation's state is gone or its batch no
longer lists the call as planned or running. A lost `Ack` is therefore found
again on the next pass, and no row leaks.

`exec_ledger.ack` (`storage/exec_ledger.gleam:868`) deletes a `terminal` or
`unknown` row, releases its bytes, and writes a tombstone in `call_ack`. A key
with a tombstone is never admitted again in that incarnation. The tombstone
closes a race the P model found. When a runtime restarts inside one open, the
token stays the same, and the dead effect process's `Run` can still be in
flight. Recovery's fence, sent from a new process, can overtake that `Run`, and
the acknowledgement follows the fence. Without the tombstone, the late `Run`
then found no row and a current token, and started a call the language model
had been told never ran. Tombstones hold no outcome
and no bytes. They are dropped when the scope reopens at a new incarnation,
closes with every child retired, or is released by the operator.

### Recovery and the per-key fence

When a strand driver or runtime restarts, its effect processes are killed, and
the planner finds orphaned calls whose intent is durable but whose result was
never staged. A remote session's surface offers `ToolSurface.recover`, so the
runtime spawns a recovery effect for each, which reports through the same
`ToolDone` path as a fresh run. A local session sets `recover: None` and keeps
the old orphan rule.

`surface.recover` asks the ledger. A call whose replay policy is `ReplayNever`
is asked with `QueryOrFence`, which in one transaction either returns the row
that exists or, when there is none, inserts a terminal "did not start" row. If
a dead runtime's stale `Run` arrived first, the fence finds it admitted and
recovery waits by re-sending `Run`. If the fence arrived first, the stale `Run`
finds the key taken and never starts. A `ReplaySafe` call is asked with a plain
`Query`, because the planner may replay it under the same key and admission
deduplicates the replay against any stale `Run`.

| Ledger answer | Recovery | The runtime stages |
|---|---|---|
| `terminal` | `Recovered(outcome)` | the stored outcome |
| `admitted` | re-sends `Run` and waits | the outcome, or unknown if it is lost |
| `unknown`, or a tombstone | `OutcomeUnknown` | "the outcome is unknown" |
| no row, `ReplaySafe` | `NotStarted` | nothing yet: the planner replays it |
| no row, `ReplayNever` (fenced) | `NotStarted` | "the call never reached the executor and did not run" |
| not asked: `ReplayNever`, pending when the session moved from a directory (a moved `ReplaySafe` call is still asked) | `OutcomeUnknown` | "the outcome is unknown" |
| refused or unreachable | `OutcomeUnknown` | "the outcome is unknown" |

Recovery assumes the attach of the current open ran first, because "no row"
means "never started" only after the token has taken effect.

The fenced answer is true only for a call this session dispatched to the
executor. A session that moved from a directory on another orchestrator
(protocol-change/107, slice 4c) can arrive with a call pending that ran there,
under a local placement, and that no executor ever saw. The move's checkout step
lists every such `ReplayNever` call in the file's `client/move/interrupted`
cell (`client/moved_calls`), in the same commit as its own progress cell, and
`workspace.recover_by_placement` answers a listed call with `OutcomeUnknown`
without asking the executor. That is the answer the same session would get
after a restart on its source, and the answer an owner-side call gets. A call
dispatched under a local placement has no route to an executor, so there is no
stale `Run` for a fence to stop. Keys are never reused and a `ReplayNever`
orphan is never replayed, so a list left from an earlier move never covers a
call the destination dispatched itself.

### Two clocks

The orchestrator and the executor do not share a clock, and the design never
lets one machine's clock decide a timeout on the other. Tool deadlines are built
and enforced on the executor, where the broker budget and tool timeouts are
constructed. Escalations cross as a remaining duration, and the owner port
rebuilds the deadline on its own clock. Non-tool callers are the one case that
builds an absolute deadline on the orchestrator. For them, `workspace.rebased`
shifts the local clock by the executor's reading in the `Attached` reply minus
the local reading at receipt, and `Half.call_clock` is that shifted clock. The
skew is measured at every attach, a rebound one included. Protocol version 2
moved the clock reading from the census, which is built once per plane, into the
reply, after a review found that a rebound attach rebased the clock on a reading
as old as the scope.

## Scope lifecycle

A scope is the executor's record of one session's workspace. The ledger has one
scope row per session, with a workspace, an incarnation, a state (`open`,
`closing` or `closed` with `all_retired` or `unknown:<n>`) and the current
attach token.

### Incarnations

The incarnation rises only on a reopen, and by exactly one. The orchestrator
keeps a scope record in the session's own store (the reserved cell
`client/remote/scope`, holding the incarnation, the last close outcome and the
executor), and `scope.attach_at` picks the incarnation from it: 1 with no
record, the stored incarnation plus one after any close that ended, clean or
not, and the stored incarnation otherwise. The ledger then answers:

- no scope: create it (`Created`), if capacity allows;
- `open` at the same incarnation: replace the token (`Rebound`), which is how a
  new open after an orchestrator crash takes over a scope the executor still
  holds;
- `closed, all_retired` and exactly the next incarnation: reopen (`Reopened`),
  if capacity allows, and drop the old incarnation's tombstones;
- anything else: refuse, with `StaleIncarnation`, `ScopeClosing` or
  `UncleanClose`.

A request from a closed incarnation fails the incarnation check, and a request
from an earlier open of the same incarnation fails the token check. An executor
admits at most 16 scopes that are not cleanly closed, and refuses the
seventeenth attach with `CapacityExhausted` inside the attach transaction,
before it builds anything. `LOOM_EXECUTOR_MAX_SCOPES` lowers the limit. A clean
close frees its slot at once.

### Clean and unknown cleanup

Close is a ledger transition. The host commits `closing` first, which is the
fence: nothing is admitted after it. It then cancels the session's live calls,
telling their waiters the outcome is lost, and runs the plane's close as a weft
run. The plane retires its parts in order (the language servers, the scope's
supervised children, the broker, then the helper pool) and reports `AllRetired`
only when nothing failed and `exec.close_pool` returned its retirement result.
Job runners, language servers and satellites are all helper children, so pool
retirement covers them. A missing helper witness is `UnknownCleanup`. A monitor
`DOWN`, a timeout or a lost reply never counts as a witness. The host then
records `closed` with the outcome, and removes the scope's directory only on
`AllRetired`.

A repeated `Close` at an incarnation that already closed answers the stored
outcome without asking the plane again. That is how an orchestrator whose reply
was lost, or a mover resuming after a restart, learns the cleanup finished: the
scope row is the evidence, not the host's memory. On the orchestrator,
`plane.close` records whatever the executor reports. An unanswered close records
nothing, logs a `workspace.close_lost` warning with the session, the executor,
the incarnation and the reason, and still lets the session's custody finish,
because the scope is then still open on the executor and the next open rebinds
it. If no next open comes, the scope stays open: see the operator's release.

### The operator's release

A scope whose cleanup was not proven gets no automatic successor: the executor
never infers that a session's processes are gone. The explicit exit is
`loomd executor release SESSION`, run on the executor with its daemon stopped.
It takes the state directory's endpoint reservation first, which a live daemon
holds, so it cannot open the ledger beside one. It moves a `closing` scope, or a
`closed` one with unknown cleanup, to `closed, all_retired`, and writes a
`scope_release` row with the former state and the time in the same transaction.
It refuses an `open` scope and a clean one, unless the operator passes
`--processes-gone`, which also takes an `open` scope and records `open` as the
state it was in (`exec_ledger.release_processes_gone`). The flag is for a scope
whose owner stopped together with the executor: the orchestrator's shutdown close
went unanswered, `plane.close` recorded nothing, and no later code closes the
scope. The operator asserts that the executor is stopped, which the command's
reservation already enforces, and that the orchestrator no longer runs the
session. The outcome is the same `closed, all_retired`. The owner's next attach
at the incarnation it holds is answered `StaleIncarnation`, which makes it ask
how that close ended (`learn_unrecorded_close`) and reopen at the next one. A
session's tree record and its worktree are not touched, and the command names
them. Because the orchestrator attaches at
the next incarnation after any close, the same attach that the executor refused
as `UncleanClose` before the release reopens the scope after it.

### What an executor restart does

The executor host is a node-level actor that owns the one ledger connection.
The daemon starts it unlinked and monitors it, and any end of the host halts
the executor daemon with `daemon.executor_lost`. The host is never restarted on
its own, because the planes it builds are not in its link set, and a lone
restart would leave their helper pools and jobs actors running beside the
second set the next attach builds. Ending the VM retires them.

On the next boot, `exec_ledger.open` turns every `admitted` row into `unknown`;
nothing is relaunched. The new host holds no plane for any scope, but the ledger
still holds each scope's row, incarnation and attach token. A `Run` for a key
the ledger holds a row for is answered from that row first: a stored outcome is
returned and an unknown row gets `RunLost`. A key with no row is refused with
`NoPlane` (or `PlaneBuilding`, while another request is building the plane),
after the scope's fence has been judged, so a dead runtime hears `StaleToken`
and never `NoPlane` or `PlaneBuilding`. The refusal is given before anything is admitted, so it
proves the call did not start.

The surface answers that refusal itself (`surface.with_plane`). It sends the
same `Attach` again, with the same incarnation and the same token, which the
ledger treats as a rebind: no row changes and the token does not rotate, so no
other strand's live `Run` is refused. The host builds the plane because it has
none, and the surface sends the `Run` once more. Each request makes one repair
attempt. A repair the executor refuses is the call's answer, with the
executor's reason, and a second `NoPlane` is the answer as it stands. The same
repair serves `StartExecution`. A session that stays open across an executor
restart therefore continues without the operator doing anything, and its next
close finds a plane and a witness, so the scope closes cleanly.

The repair covers what the session's tool calls and background executions need.
The orchestrator's non-tool callers (imported hooks, goal checks, the worktree
observations and an operator's abort) send to the executor's broker through a
subject the owner port holds, and the attach that answers the repair points it at
the new plane's broker (`Config.attached`, `owner_port.retarget`), so they reach
the new plane and not the dead one. A close that arrives while the plane is being
rebuilt is asked again until the build lands (`workspace.request_close`).

Not repaired: evolution and state messages (`ask`, `ask_within`) return the
refusal, and the generations the old plane built are gone with it. The session's
clock offset and its executor census are read at open and not again. A job that
was running on the old plane is gone, and the orchestrator's record of it is not
reconciled by the repair.

Two paths still end in `UnknownCleanup(0)` and in `loomd executor release`. A
session that is closed before it makes any call after the restart closes a scope
with no plane, so there is no witness. A session whose repair fails (the
executor cannot build the plane) fails every call with the builder's reason
until the cause is fixed. The setup guide's troubleshooting section walks
through the release.

## A second machine beside a session

A session that works on the daemon's own machine may have one executor attached
beside it (protocol-change/150). `client/also_machine` holds the decision: the
attachment cell, the `on` argument added to the five file and command tools, and
the wrapper around the session's run that sends a call naming a machine to
`remote/workspace.attach` with the role `Alongside`. That role keeps its own
scope record, sends no stored authority and opens on the first call, so an
executor that is asleep never stops a session from starting.

The same sessions get `request_machine` (protocol-change/153), which records an
ask naming an executor and a workspace. `client/attention.settle` commits the
attachment cell (`client/also_cell`) with the owner's yes, and
`daemon/attention_door` refuses a yes from anyone else.

A project's router and the workers of the owner's own tickets are offered one too
(protocol-change/155). The router's attach is told `WorkspaceOnly`: no network, and
reads limited to the attached workspace. A worker a rule opened is offered none.

## Worktree workspaces

A `[workspaces.<name>]` with `mode = "worktree"` gives each session its own
linked Git worktree of the workspace's repository and its own branch
(protocol-change/095, built in `client/worktrees`). The tree is
`<state>/worktrees/<workspace>/<session>`, outside the repository, so a tool that
walks the checkout never sees another session's tree. The branch is
`loom/<session id>`. The session's workspace, which is to say the sandbox's
writable root, the tools' working directory, the language servers' root and the
code-mode work directory, is the tree, and the repository's own checkout is not
writable to it. The census carries the branch.

The plane build opens the tree, in the same weft run that builds the plane, so a
long checkout delays only the session that asked and the host keeps answering the
others, which see `PlaneBuilding`. That is also why `attach_within_s` exists: an
orchestrator retries a `PlaneBuilding` attach for that many seconds, and a cold
checkout of a large repository can outlast the 30 that were fixed before.

Each tree has a row in the execution ledger (`scope_worktree`, ledger version
4): `creating` is written before `git worktree add` runs, `present` after it, and
`removing` before `git worktree remove`, so a crash on either side of a command
leaves a row that names the directory to look at. The executor removes only what
a row names, and never a branch.

| Moment | What happens |
|---|---|
| First attach | `creating`, then `git worktree add <path> -b loom/<session> <base>`, then `present`. A failure deletes the directory the row names, prunes, writes `removed`, and refuses the attach with `WorktreeFailed` carrying Git's message, so a half-made directory cannot fail every later attach. |
| Reopen | A tree on disk is adopted after `git worktree repair`. A removed one, or one deleted by hand, is recreated from the session's branch (from the base if the branch is gone too). |
| Clean close | After the scope retires with `AllRetired`: `git status` with `.codemode` excluded. Nothing to report: `removing`, `git worktree remove --force`, `removed`; the branch stays. Changes, or a detached HEAD whose commits no branch holds: `kept`, files untouched. A status that cannot be read: `kept`. |
| Unknown cleanup | The tree and its row are left as they are, as the scope directory is. |
| Executor start | Per workspace, ahead of its first attach, the gate reconciles every row against the disk: `creating` is finished (the tree is there and Git lists it) or undone; `removing` is finished under the close rule; `removed` with a directory present deletes the leftover; `present` or `kept` with the directory missing becomes `removed`. Then `git worktree prune`. A directory with no row is left in place and counted. |

All Git runs in the sandbox, through the same broker and helper that run tools,
and never in the executor's own VM (`client/worktree_git`). Each call carries its
own policy: the host readable with the state root's secrets masked, no network,
and writable roots of exactly the repository's `.git` and the workspace's
directory of trees, or nothing for a read. All the Git work of one workspace
goes through a gate, a process that runs one job at a time and reconciles the
workspace before its first.

Deleting a session never reaches the executor, so its tree stays until
`loomd executor release --worktrees` settles it under the close rule. The node
report names the workspaces in worktree mode and counts the trees present, the
trees kept, the branches left behind by removed trees and the unrecorded
directories.

The isolation protects against accidents, not against a hostile model. The
linked worktree's Git directory and the repository's `.git` are writable from the
tree, as `workspace_policy.widening_linked_worktree` makes them so a jailed
`git commit` works, so a session could rewrite another's refs or set a hook; in
shared mode it could do all of that to the checkout directly. The jail masks the
scopes directory, which holds every session's scratch. A mask over the whole of
`worktrees/` is impossible because it would hide the session's own tree, and a
mask on each sibling would name a directory its close deletes, which the Linux
helper refuses for every later call of the session. So the trees of one
executor's sessions are not masked from one another.

## Pools and placement

A session can name a pool instead of an executor (`sessions.create` with
`pool`). `[pools.<name>]` lists executors, and may
require a `platform`, an `enforcement` level and `toolchains`. Each
`[executors.<name>]` row may declare the same three. The declarations are the
operator's claims, and `pools.candidates` is a pure function of configuration:
an executor that declared nothing cannot satisfy a requirement, and no message
asks a machine what it has. The balance is the orchestrator's own count, not
load: `pools.spread` puts first the candidate on which this orchestrator has the
fewest resident sessions (`ledger_holdings.resident_in`), and the order the
pool lists breaks ties, so an unused pool is tried in listed order. A session is
resident only after its attach, so the registry also keeps a claim for each
session still being built: `manager.claim_placement` reads the resident counts from the rows of the
registry's running slots, which is bounded by the daemon's session limit and
never walks the catalogue, adds the claims, runs `pools.spread` and records the
session's first choice in one registry turn, and sessions that open together
therefore see one another. A claim call the registry does not answer within five
seconds falls back to `choose(dict.new())`, so the pool is tried in its listed
order.
The count says nothing of what other orchestrators hold on the same machines.
`protocol/models/placement-claims` ([its README](../../protocol/models/placement-claims/README.md))
models the claims and states the balance the code guarantees: the executors
differ by at most one when each session is counted once and each attach lands on
the first candidate. It also records a defect that
is fixed: the resident counts were read by the caller before the registry's
turn, so a session that became resident between the read and the turn was not
counted by that ask. The registry now reads its own rows in the turn.

The rule that matters is that a session's checkout exists only where its scope
record says. `remote/workspace` writes the record, naming the executor, after
the connection succeeds and before the `Attach` is sent. A session whose record
names an executor has only that candidate, ever. A first open, with no record,
moves to the next candidate in exactly two cases, both of which prove that no
scope exists: the connection failed before the attach was sent, or the executor
answered `CapacityExhausted`. The record is withdrawn after that refusal. Every
other outcome fails the open and keeps the record: an attach with no answer may
have created the scope, and the ledger's rebind makes a retry against the same
executor converge. A capacity refusal on a later open is `executor_unavailable:`
and never a reason to move.

After an attach, the census is compared with the declaration. A contradiction
closes the scope, which returns its slot, and fails the open naming the declared
and the reported value. The catalogue learns the chosen executor through
`manager.seed_executor`, which writes the executor column once and only for a
pooled registration with none.

## Reading the deployment

Before this command an operator learned that an executor did not answer when a
session placed on it failed to open. `deployment.status` (owner-only, protocol
change 085) reads the nodes the daemon is configured with, asks each for its own
account of itself, and says what it found, before any session exists.

`client/deployment` makes the read. It lists the daemon's `[orchestrators]` rows
and then its `[executors]` rows, and in one weft run, under a deadline of four
seconds, it does three things at once. For each target it connects (bounded at one
second) and then asks the node's orchestrator port for its `Report` (bounded at 2.6
seconds, longer than the node's own bound of 2.5 on its sources). It also builds the asking daemon's own report through the closure
`Reach.own`, which is the port's `Reads.report`, so the daemon is never connected
to. Nothing is cached. A first TLS handshake can outlast its second, in which case
the node is `down` in that reply and `ok` in the next.

A node is in one of three states, all as seen from this daemon:

- `ok`: the connection was made, the report arrived, and no reason applies.
- `degraded`: the same, with one or more fixed reason words (`classify`, a pure
  function of the two reports and the `[executors]` row). `unclean_scope` is a scope
  that blocks a reopen and is freed only by `loomd executor release`, `full` is an
  executor whose open and unclean scopes are at its limit, and
  `declaration_contradicted` is a census that disagrees with the row.
  `build_differs` and `protocol_differs` compare the node with the asking daemon.
  `directory_no_leader` and `directory_copy_unconfirmed` come from a directory
  member's own report, and `directory_quorum_lost` is the asking daemon's count of
  voters it reached against a majority.
- `down`: no connection within a second, or a connection and no report within 2.6
  seconds more. The reason is `timeout`, `unreachable`, `unavailable` or `silent`.
  A node that connected and gave no report reads `silent` when the ask failed at
  once (no orchestrator port is registered there, or it ended) and `timeout` when
  it waited out its bound, because the daemon can say nothing else of it.

The deployment as a whole is `ok` when every configured node is, `down` only when
none answered, and `degraded` between. A node that answered with reasons counts as
reachable and not `ok`, so one degraded executor makes the deployment degraded
without being dead. The asking daemon is not counted: it is always reachable, and
counting it would make a deployment whose every other node is gone read degraded
instead of down.

Every statement is "as seen from this daemon", so a link is known only for edges
that touch it. The reply has a `peer` edge to each orchestrator and a `serves` edge
to each executor, each with the asking daemon's own link (`connected` or `none`) and,
for `serves`, how many sessions the daemon has placed there. It adds a `member` edge
from itself to each directory member, with that member's vote and whether it
leads. What another orchestrator serves is that orchestrator's `serves` list in
`orchestrators` and not an edge, so the reply says it once. The reply also holds the placements a session-creation form draws: each
executor with a state of `ready`, `degraded`, `full` or `down`, its free scope count
and any contradiction between its census and its declaration, and each pool with the
executors `pools.candidates` admits, in its trial order, and which of them can take
a session (neither `down` nor `full`). The pool is not reordered by health; the
first open still tries its order and moves on only for a failed connection or
`CapacityExhausted`. The asking daemon's directory block (`directory.status` and
whether its own copy is current) and the moves it has in flight, each with its stall
time and reason, complete the picture.

The request may carry `node`, a key of `[executors]` or `[orchestrators]`. The key
is resolved against the daemon's own configuration before anything is connected to,
so a name taken from the request body never reaches the connection layer; a key the
configuration lacks is `not_found` and connects to nobody. The reply then holds that
node alone, with the long lists the overview leaves out: an executor's registered
workspace names and each scope that needs a release with its session, and an
orchestrator's placements and moves. A member principal is refused `forbidden`, as
for `directory.status`.

`loom deployment status` prints the reply as a table of nodes with their build,
scopes and a note, the links, the directory and the moves in flight; `--node <key>`
reads one node and adds its long lists, including the `loomd executor release` line
for each scope that needs one; `--json` prints the reply as sent. `loom deployment
executors` prints the placements. `loom directory status` prints the cluster view
of a directory member. `tui/deployment_view` and `tui/directory_view` decode the
replies with total decoders of their own.

A reply must fit the 64 KiB frame the terminal accepts. The long lists (64
workspace names, 64 unclean scopes, 64 placements) appear only when one node is asked
for, so the overview carries numbers, but a deployment of 64 nodes with long names,
64 moves in flight and pools that admit every executor still encodes to about 90,000
bytes. The daemon therefore measures what it renders and keeps it at or under 60,000
bytes (`deployment.max_reply_bytes`): it drops the moves first, then the per-node
facts, the declarations and the pools, then the edges, placements and `serves` lists,
and names what it dropped in `omitted`. A reply for one node cuts its long lists to 16
entries and then to none, and names them in `more`. The terminal says so and points at
`--node` for the rest. A directory
member that the daemon does not configure as an orchestrator or an executor is named
in the directory block, and in the `member` role of the nodes that are members, and is
not dialled.

## Two orchestrators

A deployment may run two orchestrators, each with its own catalogue, and a
client may connect to either. A session is created on, and owned by, the
orchestrator the client is connected to. Identities are UUIDv7, so no two
orchestrators mint the same one, and nothing registers a session anywhere else.
Each catalogue stays the source of truth for the sessions it owns.

Finding a session that another orchestrator owns follows option C of the phase 3
ruling: `client/session_directory` is an interface, not a store. Its `lookup`
answers `Here`, `Elsewhere(orchestrator)`, `Unknown` or `Unreachable(names)`.
The backing asks the local catalogue first, then every `[orchestrators.<name>]`
peer at once, in one weft run under a two-second deadline: each task connects to
the pinned peer and sends `Owns(session)` to its `loom_orchestrator` port. The
port answers `Owned`, `NotOwned` or `Moved(to)` from its catalogue, counting a
reserved or archived registration as held, and a catalogue that cannot answer
sends nothing, so a failed read is reported as unreachable and never taken for a
negative. `session_directory.decide` is the policy: the first holder in
configuration order wins over any silence; with no holder, any silence is
`Unreachable`; only a full set of "not held" answers is `Unknown`. Nothing is
cached, registered or retried. The interface is shaped so that a replicated
store could replace the backing, and the Khepri directory of
protocol-change/083 now does ([the directory page](directory.md)). Phase 5 added
the interface's write half, `activate`.

The control commands use the directory only on a miss. When `sessions.get` or
`sessions.open` finds no session in the daemon's catalogue and the principal is
the owner, the daemon asks the directory. `Elsewhere` becomes the refusal
`not_owner`, carrying the owning orchestrator's name and, when this daemon's
row configures one, its `address`. `Unreachable` becomes `owner_unreachable`,
carrying the names that did not answer. A member principal always gets
`not_found`, because a member's standing is the owning daemon's to judge.
Nothing follows a redirect: neither first-party client holds a credential for a
second daemon, so the terminal prints the launch line for the owner and stops.
There is no merged session list in one reply: `sessions.list` is this daemon's, and
`sessions.elsewhere` returns the other orchestrators' rows grouped by owner, with
the launch line for each.

## Peer mail across orchestrators

Peer mail already deduplicated on the recipient by message id, and its only
same-node assumption was the recipient's `peer_mail.Endpoint`. The distributed
runtime adds a second kind of endpoint and a durable outbox on the sender.
[Messaging](messaging.md#peer-mail-across-orchestrators) describes the whole
path; the parts that matter for failures are these.

`peers.routed` answers a session resident on this orchestrator locally and asks
the directory for any other. `Elsewhere` yields `remote_peer.at`, an endpoint
that sends `PeerCommand(session, command, reply)` to the owner's
`loom_orchestrator` port. The port serves five commands (`Allow`, `Revoke`,
`Deliver`, `SentReceipt`, `Roster`) and refuses every other `peer_mail.Command`.
It forwards a served command to the resident session's own endpoint, and
admission runs in the recipient's Agency as it does within one daemon, so a
repeated `Deliver` gets the stored receipt and a `Roster` lists the strands the
recipient granted the asking session. A remote call is `Unreachable` on
`noconnection`, on `noproc`, or after seven seconds with no answer (two seconds
for a `Roster`, which is a read for a listing).

A listing also shows what the owner's catalogue says about a recipient, so the
port has a sixth message, `Describe(session, reply)`. It is answered from the
daemon's catalogue in the port's own turn and never opens the session, so a
saved recipient is described as `saved`. `peers.described` asks the owner
(`Directory.describe`) only when this daemon's catalogue has no row, and a
session this catalogue gave away is not described from its tombstone. An owner
that cannot be asked leaves the row `unavailable`, and the listing is whole.
The roster row, `describe` and the `wake` of `peers.inspect` for a recipient on
another orchestrator are therefore the owner's own answers, under the same rules
a local recipient is held to: the sender lists only sessions its own links and
grants name, and the owner lists only the strands the recipient granted the
asking session.

`peer_mail.Failure` separates `Refused(reason)`, a definitive answer, from
`Unreachable` and `NotOpen`. `NotOpen` is the owner's answer that its catalogue
holds the session and it is not resident: the owner replies with the fixed text
`peer_mail.not_open_reason`, and `remote_peer` turns it back into the variant. A
session that no catalogue holds, or that its owner archived, is `Refused`, because
nothing a message does will open it.
Before it asks, `peers.send` writes an outbox row (`client/peers/outbox/<digest>`)
in the sending session's store. When the first attempt finds the owner
unreachable, or the recipient saved, the tool returns `queued`, and a weft state
machine per resident session, `peer_outbox_drain`, retries the row. It waits five
seconds between attempts while an owner does not answer. While the owner answers
that the recipient is saved, nothing the sender does hurries the owner's decision
to open it, so the wait doubles from five seconds to five minutes. Each attempt
resolves the recipient again, so a session moved to another orchestrator is
followed and one that was deleted ends the message. A strand keeps at most 64
rows, and a row pending for an hour is refused: as `owner unreachable` if its last
attempt found no owner, and as `recipient not opened in time` if it found the
recipient saved. A reply that arrives after the deadline reaches nobody; the
drainer's next attempt gets the receipt the recipient stored.

## Moving a session between orchestrators

An owner can hand a session that lives on an executor to another orchestrator
with `sessions.move` (`loom sessions move <id> --to <orchestrator>`). The
conversation file moves; the checkout and the executor stay where they are. A
session that works in a directory on the source moves only through the checkout step,
[described below](#moving-a-session-that-works-in-a-directory).

### Who owns the session

Two catalogue rows are the whole authority, ordered by a write-ahead intent.
The source's row in `catalogue_session_moves` goes `resident -> moving(op, to)
-> moved(to)`, and the receiver's goes `resident -> imported(op, from)`. Each
transition is a compare-and-set in one immediate transaction, keyed by the
move's `op`. No third store takes part, and the executor records no owner. Its
incarnation fence is a second guard: it records which token is current, not
which orchestrator owns the session.

- Before the intent, the source serves the session.
- The intent commits `moving` in the same registry turn that stops the slot,
  and admission refuses a `moving` or `moved` session, so no runtime on the
  source can open the file afterwards.
- Until the receiver activates, the source's `moving` row is still the one
  owner. Neither side being unreachable changes that.
- The activation is the receiver's compare-and-set, `absent -> imported`, with
  the file put in place. From then the receiver owns the session.
- The retirement moves the source to `moved(to)`, which the same `op` cannot
  undo, so a late message of that move cannot bring the session back.

### The six steps

The source's mover (`session_mover`, run by the daemon's `session_movers`
actor) takes the steps in order, each durable before the next:

1. **Intend and stop.** Commit `moving(op, to)` and stop the slot.
2. **Close.** The session's cleanup closes its executor scope and writes the
   outcome into the file's scope cell. A cell with no close, because the
   orchestrator died first, is settled by asking the executor to close again,
   which answers the stored outcome. An unproven cleanup refuses the move.
3. **Cut.** Copy the closed file with `VACUUM INTO` under the writer lease
   `move:<op>`, drop the lease row from the copy, and hash it.
4. **Send.** Send the copy in 256 KiB pieces, each acknowledged, up to 256 MiB.
   Any failure sends the whole file again.
5. **Activate.** The receiver checks the sender's node against its
   `[orchestrators.<name>]`, the digest, that the copy's scope cell reads a
   clean close at the claimed incarnation, and that it configures the executor
   the cell names. Then one registry turn registers the session, records
   `imported` and renames the copy into place.
6. **Retire.** The source's row becomes `moved(to)`, its lease is released and
   its file is set aside as `<id>.db.moved`.

Every run starts from what is on disk. A mover reads the source's row and asks
the receiver how far the move has got (`Absent`, `Received` or `Activated`)
before it takes a step, and the daemon resumes every `moving` row at boot. Each
step runs under a weft deadline of its own, and a stalled move is retried every
five seconds.

### The rules

Three rules carry the protocol's safety. The TLA+ model checks the first two
with a mutation each; the third concerns a second move, which that model
leaves out.

**Only an answer abandons a move.** A move is abandoned, returning the source's
row to `resident`, only on an unproven cleanup, a refused close, a corrupt or
oversized file, or the receiver's `Refused`. Silence, an unanswered close and
an expired deadline are stalls, because an unreachable receiver may have
activated the session and lost the reply. Abandoning on silence could leave two
owners.

**A committed activation is always accepted.** Once the receiver has committed
`imported` under an operation, every `Activate` for that operation is answered
`Accepted`, whatever else is now true: the session may already be open there,
the sender may have been renamed in the configuration, the copy may be gone.
The receiver reads its catalogue before it resolves the sender for that reason.
A refusal after the commit would make the source abandon and leave the session
owned by both.

**An imported session holds move-on and delete until its origin has retired.**
The receiver's `imported` row is the record the source's retry depends on.
Moving the session onward replaces that row, and deleting the session removes
it, after which the source's retry would import the session afresh. So
`sessions.move` refuses `not_movable`, and `sessions.delete` refuses `busy`,
until the origin answers `Moved` for the session. The web page's delete does
not apply this hold yet.

The hold is the only thing that prevents a failure the storage layer does not
([#1259](https://github.com/Roasbeef/loom/issues/1259)). Under `Rows` custody
(a daemon with no directory membership), `catalogue.begin_move` replaces an
`imported` row with `moving`, and an abandon of that onward move returns the row
to `resident`. After either, the receiver no longer remembers that the first move
committed. A source that missed the activation answer would then ask again, get
`Conflict`, abandon, and serve its stale copy while the receiver or a third
orchestrator serves the session. The daemon's `inbound_settled` check
(`client/daemon/server.gleam`) refuses the onward move until the origin says
`Moved`, so the sequence cannot start through `sessions.move`. The limit is that
the check lives in the daemon and not in the catalogue, so a caller of
`begin_move` that skips it reopens the failure, and an origin that is down or no
longer listed keeps the session from moving on. Moves between two orchestrators
that share a directory use `Recorded` custody, where the owner record decides and
the source's abandon is a compare-and-set that fails once the receiver has
activated, so they have neither limit.

### Asking for a move

The terminal, the owner's home and the Admin page ask for a move through the same two
functions (`server.move_session`, `server.abandon_move`), which are the bodies of the
control command's arms, so a page cannot be given a check the terminal lacks. The
control socket words each refusal (`server.move_refusal_words`): the registry's and the
daemon's own reasons are passed on as written, so a destination that names no
`checkout_executor` is told which table lacks it, and no path of the daemon's machine is
in any of them. The pages word the same refusals in their own fixed sentences.

Which orchestrators to offer is a read, not a rule the daemon enforces.
`session_view/move_candidates` judges each orchestrator the asking daemon lists: it must
have answered, say it accepts moved sessions (`imports`), and list the session's executor
node among those it serves. The first reason that fails is given with the name. The
terminal reads the `orchestrators` member of `deployment.status` (`loom sessions move ID`
with no `--to` prints the answer and exits nonzero), and the home asks the daemon, which
makes the same read (`deployment.candidates`). The daemon still refuses a destination it
does not list, whatever was offered, but it does not judge eligibility again.

The home offers Move on a saved row of the owner's fresh page, in two steps after the
read: choose a destination, then confirm. Abandon is on the Admin page's Activity tab,
beside a move the asking daemon has in flight, and only on a directory member, because
the abandon is a compare-and-set that exists only there. If the receiver has already
taken the session the compare-and-set fails and the move finishes instead, which the
confirmation says. `loom sessions move ID --abandon` sends `abandon: true`.

### Moving a session that works in a directory

A session whose registration has no executor and no pool has no scope to hand over.
The seventh step, `client/move_checkout` ([protocol-change/107](../../protocol-change/107-state-transport.md),
slice 4c), gives it one. It runs between the stop and the close, because a stopped
session is the one case in which the directory is quiet (`repository_snapshot` needs a
drained workspace), and it leaves the cell the other steps already read.

1. **Capture.** The directory is captured in full, working tree included, into the
   source's state store. The uncommitted edit and the untracked files become one
   `Working snapshot` commit on top of the directory's history, authored by the
   operator's global Git identity, and arrive as committed content. Ignored files do
   not travel. A directory the capture refuses (a submodule, LFS, a shallow clone) ends
   the move at this stage.
2. **Send.** `state_transfer.send` pushes the bundle to the executor named by the
   destination's `checkout_executor`, in pieces over the executor host, resuming at the
   executor's offset after a dropped link.
3. **Land.** The source attaches a scope for the session on that executor with
   `workspace.attach` over the stopped file, sends one `StateApply` under the scope's
   own fence, and closes the scope. The apply imports the state into the workspace's
   repository under `refs/loom/in/<hash8>` and checks out `loom/<session>` at the tip in
   the scope's tree; the clean close removes the tree and keeps the branch. A `shared`
   workspace, a name the executor does not serve and a tree that holds changes are
   refused, and the refusal ends the move.
4. **Record.** The file's reserved cell `client/move/checkout` says the checkout was
   placed for this operation, and the same commit writes `client/move/interrupted`,
   the `ReplayNever` calls the stopped file holds pending (see "Recovery and the
   per-key fence"). The six steps then run with a copy of the registration
   that names the executor and workspace, so the manifest tells the receiver.

Each stage logs one line on the source (`daemon.move_checkout_captured`, `_sent`,
`_applied`, `_closed`) with the session, the operation, the state's short hash, its
size and the stage's duration, and the receiver logs `daemon.move_imported` and
`daemon.move_activated`. A move that stalls logs `daemon.move_stalled` after its first,
second, fourth, eighth attempt and so on, so a long stall is a handful of lines.

The receiver attaches at the next incarnation and its plane recreates the tree from the
branch at the applied tip, so its first turn finds the directory's work. Nothing on the
receiver runs before the apply is answered, because the receiver is not told of the
session until the checkout is recorded. The source's row stays local until the move
retires, so a move that is abandoned leaves a session that opens in its directory as
before. The cell holds the captured state, so a rerun after a crash or a stall sends
the bundle it already has from the executor's offset instead of capturing again, and a
rerun after the apply but before the record applies again, which the executor answers
without changing the tree.

Three things stay behind. The directory on the source is not written again. A
workspace's shared memory domain stays on the source, as for any moved session. And a
strand's remembered working directory is a path under the old workspace, so the first
tool call that relies on one may be refused until the model sets another. Other sessions
that work in the same directory are not quieted by the stop, which the capture's
precondition leaves to the operator.

`protocol/models/session-move/MoveCheckout.tla` ([its README](../../protocol/models/session-move/README.md#the-checkout-step-movecheckouttla))
models this step with crashes, a lost reply to the apply, an abandon and a second
attempt. It records that `state_apply.holds_tip` can take a tree for the state
that was asked for when the tree's HEAD descends from the tip: on a retry after an
abandoned attempt, where the tree is at the earlier snapshot, and on a first attempt
when the executor's workspace is ahead of a clean directory. It also records that
a landing that fails (a `shared` workspace, or a name the executor does not serve)
left the scope bound to that workspace, so a move with the corrected
`checkout_workspace` stalled. The README has the traces. The first is fixed on its
own branch. The second is fixed too: the executor's ledger rebinds a closed scope
that holds nothing, a failed attach leaves a closed scope, and a refusal that will not
change abandons the move. A scope left open by a source that died in the landing for a
`shared` workspace is refused with the workspace named and stays open. `loomd executor
release` refuses an open scope, so the way out is the one the refusal gives: set
`checkout_workspace` back to the bound name, move again so that the move ends and closes
the scope, then correct the name and move. A scope left open for a name the executor does
not serve, because the source died while the attach was handled, is closed by the retry,
which finds the name unserved. The source's own record of that scope still shows an attach
with no close, because the retry was a rebound attach. When the corrected name is attached
at that incarnation the executor answers that the scope is there, the source asks how the
close ended, and it asks again under the workspace the executor names when the first
question is refused for the workspace, so the corrected name lands without an operator
step. A name corrected while the scope is still open takes one round of the refusal's
advice.

A session that came from a laptop directory is not moved back to it. The checkout lives on
the executor, the laptop's registration still names the old directory, and the return
checkout is not built, so the laptop's activation refuses the session with a sentence that
says its work is on the executor, that moving it back is not supported yet, that nothing
moved, and that its commits are on the executor's branch `loom/<session>`. `loom sessions
move` waits up to seven seconds for the move to end (`session_movers.settle_wait_ms`),
and a move that ended in that time as an abort is answered as a `not_movable` refusal
carrying the receiver's sentence, so the command prints it and exits 1. The movers keep
how the latest move of each session ended in memory (`session_movers.Settlement`), and
`server.move_command` asks for it after the registry accepts the move. A move that is still
going when the wait ends is answered as before, with its operation, and a refusal that
comes later appears only in the source's daemon log as `daemon.move_aborted`. Neither
`loom sessions list --all` nor `loom deployment status` reports an aborted move, and the
session stays where it was.

### The executor fence

The receiver attaches at the incarnation the copied cell implies, one above the
clean close, so the executor reopens the scope with the receiver's token and
refuses the source's old one by value. The source's scope was already closed
cleanly before the copy was cut, so the source has no live runtime to refuse in
the first place.

A move carries no running processes. A background job dies with the scope's
clean close, as it does on a stop. Memberships, claims and the memory domain
stay on the source, and a client reconnects to the receiver and catches up from
there.

## Repository states

**Status: slices 1 to 3 (both directions) and 4c (the checkout step of `sessions.move`, [described above](#moving-a-session-that-works-in-a-directory)) of [protocol-change/107](../../protocol-change/107-state-transport.md)
are built.** A model can start a child on another orchestrator from its own
workspace (`agent_spawn` with `on` and `context: "my_workspace"`), and the commits
the child makes come back as one ref in the parent's repository. A state is a Git bundle named by the SHA-256 of its bytes. It is
described by `hash`, `size`, `tip`, `base` and `dirty`, which `client/state_object`
encodes as JSON. Three modules carry a state on one node.

| Step | Module | What it does |
|---|---|---|
| Capture | `client/repository_snapshot` | Builds the tip from the working bytes in a private stage and bundles it. `capture_against` takes a basis, full or thin against a commit the receiver reported holding, and verifies the bundle in a fresh repository that holds only that base. A tree that adds nothing to `HEAD` delivers `HEAD`. |
| Keep | `client/state_store` | Holds bundles under `<state root>/states/<hash>.bundle` with a record beside each. A size limit for one bundle, a cap for the directory and a retention period bound the disk, and a sweep enforces the last. |
| Apply | `client/state_apply` | Compares the state with the bundle file, then in the sandbox unpacks it, creates `refs/loom/in/<hash8>` and makes a worktree on `loom/<session>` or a new repository. |

The sender offers `HEAD`, its first-parent chain to 16 commits and the merge base
with the upstream branch (`repository_snapshot.base_candidates`). The receiver
answers with the ones it holds, and `state_object.choose_basis` picks the newest,
or a full bundle when there is none. A thin bundle lists the base's boundary as
prerequisites, which can be more than the base after a merge, so the receiver
checks that it holds the base and Git checks the prerequisites.

The store is the only bound on what this adds to the disk, because the
free-space check before a capture is an observation and not a reservation.
Defaults are 256 MiB for a bundle, 1 GiB for the directory and seven days. A
bundle that does not fit is refused with a reason, and nothing is evicted, since
an entry that has not expired may be one a peer is fetching. A rename is not a
flush, so a read checks the bundle's size and hash against its record every time.

Apply runs no hook and moves no ref. It never fetches, because a fetch reads the
repository's `url.<base>.insteadOf` and `protocol.*` settings, which can turn a
path into a command; it unpacks with `git bundle unbundle`, walks the tip's
history to prove every object arrived, and creates the incoming ref expecting it
absent. Every call overrides `core.hooksPath` and `core.fsmonitor`, and the
runner sets `GIT_NO_LAZY_FETCH` so a promisor remote in the repository's config
cannot run a command when an object is missing. Its writes
are the repository's `.git`, the destination's parent and the new branch, and the
caller serializes applies to one repository as the worktree gate does. The
sandboxed Git that reads the bundle shares `protecting_state_root` with session
jails, so the slice that masks `states` from sessions has to leave the runner able
to read it.

### A spawn that carries the parent's workspace

The parent's turn calls `agent_spawn` with `context: "my_workspace"`. The Agency
captures the workspace before it writes the stub, so the stub, which every resend is
built from, names the state.

| Step | Where | What happens |
|---|---|---|
| Quiet | `client/workspace_gate` | The session's workspace tool calls run inside the gate's shared side. The capture closes the gate, waits up to 30 s for the calls in flight, and holds it up to 330 s. A drain that runs out refuses the spawn and reopens the gate; a hold that runs out reopens it and discards the capture's result. |
| Capture | `client/state_capture` | `repository_snapshot` runs in the node's sandboxed Git and the bundle goes into the node's store through the store's endpoint, in the pieces a peer's would arrive in. Always a full bundle. |
| Ask | `remote/remote_spawner.asked_with_state` | The request carries the state's description. The receiver answers `StateMissing(hash, have)` until the bundle is whole. |
| Send | `client/state_transfer.send` | The sender sends from `have` for at most the attempt's window and asks again. A window that runs out is silence, and the outbox drainer's ordinary resend continues at the receiver's offset. |
| Judge | `client/spawn_seed` | The spawner's `seed` ceiling, its placement and the description are checked first; a `seed = "none"` spawner leaves no session and no byte stored. |
| Apply | `client/state_apply` | In a stage of the attempt's own under `<state root>/seed-staging`, in a process that outlives the asker (an asker that gives up is told to ask again), claimed so concurrent asks do not each apply; then one rename into `<directory>/seeds/<name>`, after checking that `seeds` is a real directory and that the copy landed where its name says. A child that swaps `seeds` in the window between check and rename is a stated residual. The child's brief is told where the copy is. |

A spawner placed on a `directory` takes a copy as above. A spawner placed on an
`executor` or a `pool` takes the state into a session of its own for each child, which
the next section describes. A session whose workspace is on an executor still asks for a
copy of that workspace and is refused: the executor's plane answers `StateCapture`
(`executor_plane.factory_capturing`), and the session assembly does not yet pull that
state into the orchestrator's store.

The store is masked from every session jail. The daemon root makes `<state root>/states`
before any session is admitted and `workspace_policy` names it among the masks; the
sandboxed Git runner shares the mask and lifts it for the one `git bundle unbundle`
call (`worktree_git.run_reading_store`).

### The child's commits come back

The parent asks whether the child has finished by sending a join, and the join is the
one message the child's machine is sure to receive after the child's run has ended.
The return rides it. Only the commits the child made come back: edits it left
uncommitted stay in its copy, and the report says so.

| Step | Where | What happens |
|---|---|---|
| Remember | `client/spawn_return` | When a spawn that carried a state has started a child, the receiver records the copy's name and the sent tip under `<state root>/seed-returns`, a directory no session can read. No path is kept; the directory comes from the spawner's table when the record is used. |
| Capture | `client/state_capture.capture_commits` | Runs when a join finds the child finished. The capture is the one a spawn uses with the working tree left out: the tip is `HEAD`, the bundle is thin against the sent tip, and the directory must be a primary checkout at the path it was named by, so a link the child planted leads nowhere. `HEAD` equal to the sent tip is "no commits"; a `HEAD` that no longer descends from it is a refusal. |
| Send | `client/state_transfer.send` | The receiver sends the bundle from its store to the parent's over the orchestrator port, the carrier the join arrived on. It runs in a process of its own under a deadline of its own, and a join that cannot wait answers `Pending`. Its outcome is kept in a verdict file: a captured state waiting for its transfer resumes at the parent's offset on the next join, five tries that do not finish end in a refusal, and a decline or a lost state ends it at once. |
| Tell | `Joined.state` | The finished child's entry carries the returned state. When nothing came back, the report says why in a fixed sentence: no commits, uncommitted work left behind, or the reason the commits could not be returned. A return never fails the child's report. |
| Apply | `client/return_apply`, `client/state_apply.apply_returned` | The parent's Agency applies the state inside the exclusive side of the workspace gate, into the repository the spawn was captured from. The description must name the sent tip as its base and the bundle must list that tip as its only prerequisite. One ref, `refs/loom/children/<child>/<tip8>`, is created with the zero id as its old value; no branch, index, worktree or other ref changes. A dirty sent state's snapshot commit only the bundle held, so the sent bundle is unpacked first. |
| Record | `client/remote_child.returned` | The answer is written to the stub once, so a second wait tells the same sentence and applies nothing, and one child makes at most one ref. The roster row gains `commits` and `returned_ref`. |

The apply takes the exclusive side of the gate because the objects it unpacks are
unreferenced until the ref exists, and a `git gc --prune=now` or `git repack -ad` from a
tool call in that window would remove them. The shared side keeps a capture out and
nothing else, since every workspace tool call holds it. A gate that will not go quiet in
30 seconds is a reason to try again on the next wait, and is told and not recorded.

The return reaches only a primary checkout: a session whose workspace is a linked
worktree is told its commits could not be applied, and they stay in the parent's store
for its retention. A child on an executor or pool placement returns by the path in the
next section.

### A seeded child on an executor or a pool

A session has one workspace, and a seeded child needs a tree no other child shares, so
a child whose spawner is placed on an `executor` or a `pool` runs in a delegate session
of its own (protocol-change/107, slice 4b). The catalogue keys that session by the
spawner, the parent session and the child's name, which is the digest `spawn_seed.name_of`
makes of the call site and the state. The row keeps its one text key: the parent's
identity for the pair's session, and the identity, a slash and the name for a child's.
`catalogue.Delegate` tells them apart, so `parent_session` is always the parent that
mail and progress go to. A child's session counts against the spawner's `max_sessions`,
so that cap is sized for the children in flight, one more for the pair's own session, and
a pool places the children as it places any session (`manager.claim_placement`).

| Step | Where | What happens |
|---|---|---|
| Judge | `client/spawn_seed.land` | As for a directory, and the state must be whole in this node's store before any session is made, so a sender that is mid-transfer holds no slot. |
| Session | `client/delegate_host.children` | `resolve` finds or makes the child's session and waits for it to attach, which on a pool is where the executor is chosen. `fit`, from the attach census, says whether the workspace takes a state: Git, an enforcing helper and `mode = "worktree"`. A `shared` workspace is refused naming the mode, and the session just made is ended. |
| Send | `client/state_transfer.send` over `remote/state_link.via_host` | The bundle goes from this node's store to the executor's, resuming at the offset the executor holds. A window that runs out is silence, and the next ask continues. |
| Apply | `session_states.apply`, `HostMessage.StateApply` | The executor checks the state out as the child's tree. The record refuses once the session has begun, asked at the moment of the request, and `land` skips the work for a session that has. |
| Start | `agency.DelegateEndpoint.spawn` | Called only after the apply was acknowledged. This is the session's first turn, so a child never starts on a half-made tree. |

The send and the apply run in a process of their own under a claim, as the directory
copy does, so a sender whose window is thirty seconds is told to ask again while the
work goes on, and a refusal that arrives after the asker left is kept as a verdict. A
refusal ends the session made for the child, because no child will run in it. A resend
of a spawn whose child began finds the session, finds it not fresh, and goes straight to
the Agency, which answers the child it already started.

The join asks each child's own session (`client/child_join`): one task per session, run
together under one deadline, with the pair's session asked for the handles it serves.
A message into a child, a decision about its request, a read of its transcript and the
end of a run reach the session the child runs in. The return captures the child's
commits on the executor (`StateCapture` of the committed content, thin against the sent
tip), pulls the bundle into this node's store with `state_transfer.pull`, and pushes it
to the parent as above. A capture or a pull that gets no answer is tried again at the
next join, five times. Once the child's entry is ready and it owes the parent no mail,
the join ends the child's session (`delegate_host.child_releaser`), which marks the row
releasing before it stops the slot, so a daemon that dies in between leaves a row the
sweep deletes. A child nobody joins is ended with its parent, whose release walks the
pair's session and every child's, or by the retention sweep.

What this does not carry: a tree the child left with uncommitted changes is not reported
for a child on an executor, because asking would need a message the executor's
vocabulary lacks; a join that asks again after the child's session was ended is refused,
because the report lived in the session; and a spawn that reaches the receiver after its
run ended is not fenced by the run-end fence, which lives in the pair's session.

## Background code mode and MCP on a remote session

**Status: built, introduced at protocol version 3 (the current version is 7).** The rules are in the protocol-change/078
addendum "background code mode and MCP façades on a remote session", together
with the failure table for both paths. This section shows how the parts fit.

### A background execution

The orchestrator keeps the execution's durable record in `async_runs`, exactly
as a local session does: the record, the input journal, progress, the ceilings,
the idle expiry, the completion notice and recovery. The executor only runs the
program. A worker process on the orchestrator asks the executor to run it with
`StartExecution` and waits for the result, the way an effect process waits on a
`Run`. The execution has a row in the executor's ledger keyed
`(session, op, "async/<id>", 0)`, so it is admitted once, committed before any
reply, lost on an executor restart and fenced against a stale token like any
tool call.

The program's inputs and progress need no new message. `execution.receive`,
`execution.receive_enveloped` and `execution.progress` are owner-bound
capabilities, so they cross the owner port as `Capability` calls, and
`async_runs` answers them from the journal and the progress snapshot it already
keeps. The owner binds such a call to its execution by the step `async/<id>`
that the executor's tool shell filled in, and refuses it once the record has
closed. A typed-service program ends on its first failed receive, so on a link
cut the executor's `execution.receive*` calls wait for the orchestrator to
reconnect, within their own wait, and then answer "no input yet" rather than
fail; `execution.ready`, `progress` and `delivery` wait up to 120 seconds.
Each of those calls is safe to send twice, because the receive is keyed by the
program's cursor and the others record the same observation again.

The diagram follows one execution from the launch through progress, an input,
a link cut and the report.

```mermaid
sequenceDiagram
    participant M as model (strand)
    participant O as orchestrator<br/>runtime + owner port
    participant A as async_runs + worker
    participant H as executor host + ledger
    participant P as program (satellite)
    M->>O: code_mode mode=launch
    O->>H: Run(launch call)
    Note over H: code_mode tool loads the source,<br/>builds the terms
    H-)O: LaunchExecution(terms)
    O->>A: async_runs.launch
    Note over A: claim the record (Starting)<br/>before the worker starts
    A-->>O: handle
    O--)H: handle
    H-->>O: RunFinished(handle)
    O-->>M: handle
    A->>H: StartExecution(key, incarnation, token, terms, remaining_ms)
    Note over H: admit the key in one transaction<br/>row admitted
    H->>P: codemode.execute under step async/id
    P-)O: Capability execution.progress
    O->>A: Progress
    M->>O: code_mode mode=send
    O->>H: Run(send call)
    H-)O: InteractExecution(send)
    O->>A: append to the input journal
    P-)O: Capability execution.receive
    O-->>P: the input
    Note over A,H: link cut
    Note over H: worker DOWN noconnection:<br/>waiter dropped, program runs on
    Note over P: execution.receive waits<br/>for the link, within its wait
    Note over A,H: link back
    A->>H: StartExecution (same key, re-sent)
    Note over H: row admitted: join the waiters
    P-->>H: program ends
    Note over H: commit the row terminal
    H-->>A: ExecutionFinished(value)
    Note over A: save Finished(value),<br/>notify the strand
    O->>H: Ack(key), once the record is terminal
```

A program is cancelled only on a decision the orchestrator recorded: an owner's
cancel, an abort of the launching operation, a session stop, the deadline, the
idle expiry or a restart. Each sends `StopExecution`, which in one ledger
transaction marks a running row `unknown` before the program is stopped, and
inserts a missing key as `unknown` so that a late start never runs it. A
`noconnection` never cancels. A stop lost to a partition is repeated by the
owner port's reconciler, which also stops programs left running by an
orchestrator that restarted. The reconciler acknowledges an execution's row only
once its record is terminal, so a result the worker has not read yet is never
discarded. After an orchestrator restart, recovery asks the executor for each
execution that was live: one that had already finished keeps its stored result,
and any other is recorded as lost and stopped.

### An MCP call in each placement

Each `[mcp.<name>]` table gains `runs_on`, `"orchestrator"` by default or
`"executor"`. A local session ignores it. On a remote session an
orchestrator-placed server runs on the orchestrator with the keys it holds, and
the executor receives only the generated façade, in the MCP plan it asks the
owner port for while it builds the plane (`AskMcpPlan`): the source it compiles
into a program's build, the surface the model reads, and the module name
vetting admits. The call goes back over the owner port, because `cap_placement` already
places `mcp.<server>` on the owner.

```mermaid
sequenceDiagram
    participant P as program (satellite, executor)
    participant R as executor router<br/>(owner_codemode.sent_to)
    participant OP as owner port (orchestrator)
    participant C as mcp client actor (orchestrator)
    participant S as server process (orchestrator)
    Note over OP,S: before the attach: resolve api_key_env here,<br/>spawn, tools/list, generate the façade
    Note over R: the plan the plane asked for carried the façade:<br/>allowlist, description, build source
    P->>R: cap_call mcp.github (tool and arguments)
    R->>OP: Capability(call) over distribution
    OP->>C: client/mcp.routing arm
    C->>S: tools/call
    S-->>C: result
    C-->>OP: cap_result
    OP-->>R: cap_result
    R-->>P: typed result, or an in-band error
```

An executor-placed server runs on the executor, beside the checkout, from the
executor's own `[mcp.<name>]` table. The orchestrator's `runs_on = "executor"`
only states the expectation: the plan the executor asks for carries the
expected server names and nothing else, and the census reports which of them
started and why any did not.
The executor resolves `api_key_env` from its own `[secrets]` table and
environment, so neither an argv nor a key crosses the wire. The server's client
belongs to the scope's plane, starts when the plane is built and is closed when
the scope closes. Closing kills the server with SIGKILL at once and waits up to
five seconds to see the process exit; a missing witness is logged and is not
counted as unknown cleanup. Its calls never leave the executor.

```mermaid
sequenceDiagram
    participant O as orchestrator
    participant H as executor host + plane
    participant C as mcp client actor (executor)
    participant S as server process (executor)
    participant P as program (satellite, executor)
    O->>H: Attach(version, session, workspace, incarnation, token, owner port)
    H->>O: AskMcpPlan, during the plane build
    O-->>H: McpPlan(served façades, expected server names)
    Note over H: plane build: read the executor's own<br/>[mcp.name] table, resolve api_key_env<br/>from the executor's own secrets
    H->>C: start client
    C->>S: spawn argv, initialize, tools/list
    Note over H: generate the façade here
    H-->>O: Attached(census with mcp statuses)
    P->>C: cap_call mcp.repo, answered on the executor
    C->>S: tools/call
    S-->>C: result
    C-->>P: typed result, or an in-band error
```

One program may import façades of both placements. The executor's router sends
`mcp.<server>` to the owner unless the scope's plan names that server as
executor-placed. The plan is fixed when the plane is built, for one
incarnation. A later open that rebinds the scope after an orchestrator restart
keeps the plane and its plan, and answers with the census the plane was built
with, so a changed plan takes effect at the next reopen.

## Subagents on another orchestrator

[The design note](../design-notes/remote-subagents.md) and
[protocol-change/084](../../protocol-change/084-remote-subagents.md) give a model
on one orchestrator, a laptop, children that run on another, the box. Both sides
exist: the box's policy, the orchestrator port's messages and the delegate
sessions that serve them, and the laptop's stubs, drainer and tools that send the
messages. The shipped two-orchestrator test and the formal model are a later
slice.

The box lists each orchestrator that may spawn on it in a
`[spawners.<name>]` table (`client/spawners`, read once at startup like
`[executors]`). The table names the spawner's pinned node, one placement for its
delegate sessions (an executor or a pool with a workspace, or a directory), a
profile, a tool ceiling, `max_depth`, `max_sessions` (at most 16, an executor's
scope limit), `max_within_s`, `default_within_s` and `retain_s`. The decoder
requires `default_within_s <= max_within_s <= retain_s`. The limits bound an
honest spawner and a model that spawns too much; a pinned peer is fully trusted,
so they are not a boundary against a compromised one.

The orchestrator port gains three constructors, whose plain-data vocabulary is
`client/remote_spawn`. `Spawn` starts a child, or answers the handle of the one
the same call site already made. `Join` waits for at most 25 seconds and answers
one `Ready` or `Pending` per handle. `RunEnded` stops the children a finished
run owns and counts them; the laptop does not send it in phase 1, because a
remote child is detached. Each answer is `Ok(..)` or `Error(SpawnRefusal)`, and
a refusal is definitive. All three run in a task linked to the port and
cancelled with the requester, as `Activate` does, so a question about ownership
is never kept waiting behind one. The sender's node comes from the process that
asked, and the host judges it against the spawner table.

A daemon supplies the port a `SpawnHost`. One with no `[spawners]` table gives
every message `UnknownSpawner`. One with a matching spawner serves the message
from that spawner's delegate session, below. A host that crashes sends nothing,
which the asker reports as `Unreachable`, and the sender resends a spawn because
the receiver adopts the child its call site made.

### The delegate session

A spawner's children do not run in any session of the box's owner or members.
The first message for a (spawner, parent session) pair creates a session for the
pair through the registry (`manager.delegate_session`), with the spawner's
placement and profile and the `session_only` memory domain, and records it in
the catalogue table `catalogue_delegate_sessions` (catalogue version 15, with a
`state` column added in version 16). The row is the pair, the session, the time
of the last message and how far its release has got. A seeded child on an executor
or a pool has a row and a session of its own, below. It is also the
marker that makes the session a delegate session, which the registry's `movable`
check reads, so `sessions.move` answers `not_movable` for it. The spawner's
`max_sessions` is the count of its rows. The count, the creation and the record
are one turn of the registry, which is already the one process that serializes
session creation, so two first spawns cannot both pass the cap, and the
creation's request key is derived from the pair, so a crash between the
registration and the row is retried onto the same registration.

Every later message for the pair finds the row and admits the session if it is
not resident, so a restart or a close needs no step of its own. The message
waits in `client/delegate_host` for the session to become resident, up to 20
seconds. The registry's resident projection (`serve.Resident`) carries a
`DelegateEndpoint`, three closures over the Agency holder's name that stay small
because the registry copies the projection to whoever looks it up.

The parent is not a strand of the delegate session. Its children's lineage names
the reference `^main`, and `runtime/api` refuses any strand name that begins
with `^`, so the reference cannot name a real strand. The Agency (`client/agency`)
takes a `Source` that says whether a spawn comes from a strand of its session or
from such a parent. For a remote parent the depth, the parent's tools and the
spawner's terms (`remote_spawn.Delegation`) come from the message in place of a
parent strand's cells, the base configuration is the delegate session's own
`main`, which the spawner's profile seeded, and the child's brief is attributed
to a `PeerOrigin` for the parent's session and strand. The child's tools are the
parent's tools under the spawner's ceiling, narrowed by the request. The
request's deadline is always finite: absent means `default_within_s`, and a value
above `max_within_s` is refused and not clamped.

`Join` is the Agency's `wait` for the named children, asked as `^main`, with a
window cut to 25 seconds inside the receiver whatever the sender asked, and each
settled child's usage added from the session's usage ledger. A child's entries
are its whole branch, since a delegate child starts from no fork point, so its
usage is the sum of the ledger rows priced on that branch. The remote prices
once, and the sender records the result without repricing it.

A run of the parent can end while a `Spawn` for it is still in flight, because
the two travel from different processes and distribution orders only per sender.
`RunEnded` therefore writes the fence `delegate/ended/{operation}` (a reserved
fact prefix) and then reaps the children whose current run that operation owns,
both inside the holder. A spawn that would create or finish a child reads the
fence first and is refused with `ParentRunEnded`. A spawn that finds the child
its call site already made adopts it whatever the fence says, since adopting
creates nothing for the run end to have missed.

### The parent's side

`agent_spawn` takes an optional `on`, an enum of the `[orchestrators.<name>]`
keys the session reaches. The schema leaves the argument out when there are
none, so a session that cannot use it does not carry it in the cached tool array.
The daemon fills each session's `Config.remote` (`client/remote_reach.Reach`) from
its membership and its orchestrators (`client/remote/remote_spawner`): two
functions, `spawn` and `join`, that connect to the pinned peer on demand and answer
`Ok`, `Refused(reason)` or `Unreachable`, as `remote_peer` does for peer mail.
The record is in its own module because the orchestrator port sits above the
Agency in the module graph, so the Agency cannot import the port. The reach also
holds `offered`, asked at each spawn: it is true only in a session the owner
holds alone (`manager.unshared_sessions`), and inviting a member makes the next
spawn refuse.

A tool call with `on` must name its `context` when the session could send its
workspace (protocol-change/129). An omitted `context` decodes to
`Provenance.Unstated`, and `agency.refuse_unstated_context` refuses it when
`Seeding.offer` is `Offered`, telling the model to pass `my_workspace` or
`fresh`. The caller cannot read the receiving spawner's `seed`, so it does not
choose for the model. A call site that already has a stub is reconciled first and
is never refused.

**The stub is written first.** The holder admits a remote spawn: it checks the
depth cap and the fan-out caps and writes `remote-child/{call site digest}`
(`client/remote_child`), a reserved fact holding the orchestrator, the parent
strand, the call site, the parent's depth and tools, the whole request and the
child's derived name. The write expects the cell to be absent, so a replay and an
interrupted first attempt arrive at the same stub, and a stub whose recorded call
site is not the caller's is refused as `NameAlreadyMinted`, as an adopted child's
is. The network then runs on the caller's own process, not in the holder, so a
silent orchestrator cannot hold up the session's other spawns.

```mermaid
stateDiagram-v2
    [*] --> Requested: holder writes the stub
    Requested --> Spawned: Spawn answered
    Requested --> Refused: a refusal, heard by the model or the drainer
    Refused --> Spawned: a later answer names a child
    Spawned --> Settled: a Join reports it finished
    Refused --> [*]
    Settled --> [*]
```

The spawn is sent, and resent with a pause that doubles from 50 ms to 2 s, for 30
seconds. The receiver adopts the child its call site made, so a reply lost on the
way back returns the same handle. An answer writes the lineage cell, which names
the orchestrator, and then moves the stub to `Spawned`; every step is a
compare-and-set that leaves a stub alone once it has left the state the step
starts from, because the effect process and the drainer can both hear the same
answer. A refusal, wherever it is heard, leaves the stub in `Refused` with the reason:
it can be transient, and a second asker of the same call site may still be
answered with a child, which needs the stub to land on. When the window runs out the stub stays `Requested`, the model is told the child
may exist (`RemoteSilent`), and the drainer is rung.

**The drainer.** `peer_outbox_drain.Options` holds a `pass`, so one machine can
drain peer mail and a second can drain this: `client/remote_drain.pass` resends
each `Requested` stub every five seconds, asks a silent orchestrator once per
step, and has no time to live. A refusal it learns after the model has moved on
keeps the stub in `Refused`, with the reason, so the roster can show it. The
pass also settles children that finish while nobody waits on them: it sends each
orchestrator one `Join` with a window of 0 per parent strand for the `Spawned`
stubs whose deadline has not passed, and records each `Ready` as `Settled`
without keeping the report, which a later `agent_wait` reads again from the box.
The pass is owed while any child is running, so the drainer ticks, and clear when
none is, so it goes idle. The stub is not a peer-mail outbox row, and
`peers.resend` and `OutboxDue` are untouched.

**Capacity.** `is_live` reads a strand's own state, which a remote child lacks,
so `check_capacity` counts live stubs beside the live cells, against the same
`fan_out` and `session_strands`: a `Requested` stub, and a `Spawned` one until its
child's deadline passes. The deadline needs no message, so a child on a machine
that is down frees its slot on time. A stub whose orchestrator has not answered
still counts, which errs toward refusing a spawn.

**Waiting.** `agent_wait` takes local and remote handles in one call. A handle is
remote because a stub of this session holds it; its `@orchestrator` suffix is
parsed and dropped, so a suffix a model typed is not evidence of anything. The
Agency runs the local wait and one `Join` per orchestrator as tasks beside each
other, so the whole is as long as the longest, with each join's window cut to 25
seconds. A join that is `Unreachable` is not queued: its handles come back
`Pending` naming the orchestrator that did not answer, and the model may wait
again. A `Ready` entry moves the stub to `Settled` with the child's usage, which
is shown in the status bar and counted against a goal's token budget.

**The roster** lists remote children from the stubs with the orchestrator and how
the record stands: unknown (no answer yet), running, past its deadline (nothing
has read how it ended), settled with its outcome, or refused with the reason. Messages go both ways since phase 2 (slice S9): a
message to a remote child is sent as `ChildSend` with a receipt, and a child's
message upward arrives as `ChildMail` over a connection the laptop keeps up
(`client/remote/link_keeper`, protocol-change/084). A send into an idle child
starts a detached run whose record carries the deadline the spawn gave the child
(`runtime/api` admission), so no number of sends lengthens it, and a send past
that deadline is refused. The parent's operator deciding one of the child's
requests for more authority starts a run the same way when the child is idle
(`escalate.notify_spawner_decision`, protocol-change/089). `context:
my_conversation` is refused with `on`.

**The end of a run.** A remote child is always detached, and the laptop sends
nothing when a run ends. The run-end hook spawns `reap_run` off the strand driver
as before and it aborts the local children only. The remote child runs on to its
deadline on the box, which the retention sweep follows, and a later `agent_wait`
reads its result. `agent_spawn` says so in the `on` description. A child nobody
waits on runs until its deadline, at most `max_within_s`, and the box bounds what
it spends with the spawner's `token_budget_per_day`, `max_per_day` and
`child_token_budget` when they are set (phase 2, slice S8). The port's `RunEnded` and the box's ended fence
are built and nothing sends them. A deleted parent session ends its remote
children through `Release`, below.

**A deleted parent: `Release`.** The port's fourth message says the parent
session was deleted. Deleting a session reads its closed file for stubs, writes
one `catalogue_remote_releases` row (version 16) for each orchestrator that may
hold a child, and only then removes the registration, in the registry's turn. A
third instance of the outbox drainer, the daemon's own and not a session's, sends
`Release` for the rows. An answer or a refusal settles a row, silence leaves it
for the next pass five seconds later, and a row has no time to live. On the box,
the holder writes the fence `delegate/released` and stops every running child
with the `Released` reason, whoever owns it. The registry marks the pair's row
`releasing`, so nothing is admitted for it, stops the session's slot, and deletes
the session and its row when the slot drains. Everything stored under the session
goes with it. A `Release` for a pair with no row answers zero and creates no
session, so it is safe to send to an orchestrator that never held a child, safe
to send twice, and safe when it overtakes the `Spawn` it concerns. A session with
a stub that is `Requested` or live is not moved to a third orchestrator, because
its child reports to this one by name.

**Later phases.** Phase 2 added `Release`, retention, metering and messaging. Phase
3 lets a child's request for approval reach the parent's operator on the laptop,
bounded by the spawner's `approval_ceiling` (protocol-change/089). Phase 4 lets a
parent list its remote children and read a child's transcript when the spawner
allows it (protocol-change/090), and lets a remote child spawn on a third
orchestrator below the policy's depth cap. The sections of the design note
[remote-subagents.md](../design-notes/remote-subagents.md) are the reasoning; the
addenda of protocol-change/084 are the spellings.

## A spawner's page on this orchestrator

(Protocol-change/094.) Subagents are children of a session the laptop runs. This
adds sessions with no parent: the laptop's page starts one whose agent runs on the
box, lists the ones it started, reads one, messages it, stops its run, archives it
and decides its requests. The owner of the box opts in per spawner with a
`[spawners.<name>.top_level]` table, which lists the executors, pools, folders and
profiles the page may pick, caps the sessions it may hold and start per hour, and
sets the `approval_ceiling` a decision from the page may grant.

The protocol is pull-only. Eight messages go from the laptop to the box over the
pinned link, dialled on demand: `Placements`, `TopCreate`, `TopSessions`,
`TopHistory`, `TopSend`, `TopStop`, `TopArchive` and `TopResolve`. The box sends
nothing on its own, so there is no outbox, no drainer and no link from the box to
the laptop. A page that is open asks again every five seconds, and a pending
request is read from the box each time, so a laptop restart loses nothing. The
browser talks only to the laptop.

### Judging on the box

The node a message came from resolves to a spawner (`UnknownSpawner` otherwise),
and the spawner must have the table (`TopLevelOff`). A create is refused before it
reserves anything if the placement, folder, profile or model is outside the table,
so a refusal charges no cap. The registry reserves the session in one catalogue
transaction: the request id's existing row, or `max_sessions` counted by a join
against the archive table and `max_per_hour` over the rolling hour, then the
registration in `reserved` state, its mapping and the `catalogue_relayed_sessions`
row together. Two creates at the cap cannot both pass, and a crash leaves all
three writes or none. The session's store is made afterwards by the path that
turns any reservation into a session. A create resent after a crash or a lost
answer finds the row by its request id and finishes the session. Nothing sweeps an
unfinished reservation: it stays listed, counts against `max_sessions`, and is
deleted on the box's own page, which removes it with its row. The delegate path
does not share this limit: its request key is derived from the spawner, parent
and child, so a resend finds the registration and claims its row (#1056). A
delegate registration whose laptop never resends stays `Reserved` or `Saved`,
is not swept, and does not count against the delegate cap.

Every other message names a session, which must have a row for this spawner
(`NotRelayed`). A session the owner started, or another spawner did, is
unreachable by this door. A session this spawner moved here is reachable: the
receiver of a move writes the row when the sender's node is a spawner with a
`top_level` table, outside the two caps (protocol-change/108, the addendum on moved
sessions), so the laptop's page opens a session that `loom sessions move` sent to the
box the way it opens one it created. A message about a saved session opens it first, within a
budget inside the laptop's seven seconds. A listing opens nothing: a saved session
is listed idle with no requests, and its requests are read when the page opens it.
A failed resident overview or a transitional instance refuses the listing rather
than claiming idle; an unfinished creation remains discoverable by request ID.

### A row and a page

`TopSessions` pages the spawner's sessions newest first, 64 rows and 64 KiB at
most, with the request id the create carried so the laptop can reconcile a create
whose answer it never received. A row is whole or absent. Its requests are the
oldest eight by seq in the protocol's own record shape, with `admitted` set from
the ceiling, and `more` counts the rest; a row too large for the row bound sheds
its newest requests first, so it is always small enough to be a page by itself.
The laptop decodes the page with a total decoder and refuses it whole if any bound
or word is wrong.

### A decision

`TopResolve` is judged in the session hub's turn by the same function that judges
a child's request (`remote_decision`), without the descent test: against the
ceiling, the echoed action, the wanted list and the canonical paths, with the
seq compare-and-set. The first of two decisions at one seq wins, whether it came
from the laptop's page or the box's own. A table with no ceiling lets the page see
the request and decide nothing.

### When the link drops

The session keeps running on the box. The laptop refuses a create at once when it
cannot connect, and resends one that was sent and lost its answer, with the same
request id, for 30 seconds, pausing 500 ms and doubling to 4 s; if the window ends
the outcome is unknown and the next page names the session if it was made. A
message is resent the same way with its message id. A decision is asked once. The
last list is kept, marked stale with the time the failures began
(`remote/top_view`). A port that does not know these messages can stop on them,
but a port death does not identify its build or establish that a forwarded action
did not run. The caller retains an unknown mutation outcome through later failed
dials or refusals; an unreadable send landing is unknown as well.

Protocol 105 carries these page operations through the stable `loom_peer_v1`
exchange. A correlated features answer advertises exact implemented revisions;
the operation stays in that envelope with the observed serving epoch. The
receiver checks epoch, revision and body before the existing TopHost callback.
A missing endpoint is unsupported, not evidence of an older release, and
negotiation does not grant policy authority. Discovery and dispatch share the
original call deadline. An older installation needs an initial upgrade before
serving migrated page calls; unmigrated legacy traffic keeps its same-build rule.

The relayed page retains its last complete row and transcript when either read
fails, and reports their age. Read failures use read-specific words; an initial
failed read does not also claim loading. Creation and decision preflight failures
precede dispatch and do not become unknown mutations.

### Where the code lives

| Module | What it holds |
| --- | --- |
| `client/spawners` | The `top_level` table |
| `client/remote_top` | Placements, refusals, offers, rows and pages, and their total decoders |
| `client/remote/orchestrator_port` | Legacy messages and the shared `TopHost` callbacks |
| `client/remote/peer_service`, `peer_codec`, `peer_client`, `peer_top` | Stable bounded exchange, negotiation and fenced dispatch for 094 |
| `client/top_host`; `daemon/main.start_orchestrator_port` | The judging and serving on the box |
| `daemon/manager.reserve_relayed`, `relayed_sessions`, `archive_relayed`; `storage/catalogue.claim_relayed`; `storage/domain.reserve_relayed` | The reservation and the listing |
| `client/relayed_session`; `Resident.relay` | What a resident session answers |
| `client/remote_decision.admit_relayed`; `gateway.decide_relayed`, `stop_relayed` | The hub's two doors |
| `client/remote/top_relay`, `client/remote/top_view` | The laptop's sending end and the last list |

## Failures

This table lists each failure, what the system does, and what an operator or
the model sees. "Unknown" below always means the model reads
`unknown_outcome_text`, which says the call may have run.

| Failure | What the system does | What is seen |
|---|---|---|
| Orchestrator daemon is stopped or upgraded during a call | Before its teardown it sends `Detach`. The host keeps the session's running calls, ignores their waiters' deaths and refuses the teardown's `Close`. The next open rebinds the scope and recovers each call ([protocol-change/176](../../protocol-change/176-a-restart-keeps-running-work.md)). | The operation resumes, and the model gets the stored outcome. The tool ran once. |
| Orchestrator VM crashes during a call | The host receives a `noconnection` `DOWN`, so the run continues and its outcome waits in the ledger. On reopen the orchestrator attaches at the same incarnation, which rebinds the scope with a new token, and recovery reads each orphaned call's row. | After the dead daemon's writer lease lapses (up to 60 s), the model gets the stored outcome. The tool ran once. |
| Strand driver or runtime restarts inside one open | Effect processes die with a reason other than `noconnection`, so their runs are cancelled once no waiter is left and the rows become `unknown`. Recovery fences `ReplayNever` keys; the token stays the same. | Cancelled calls stage as unknown. A finished call stages its outcome. |
| Executor VM restarts, or the host dies | The daemon halts on the host's death. On boot every `admitted` row becomes `unknown`. Re-sent `Run`s for known keys are answered from the ledger. A `Run` for a key with no row is refused `NoPlane`, and the surface attaches again under its own token and sends it once more. | In-flight calls stage as unknown. The next new call of an open session runs. If the executor cannot build the plane, calls fail with the builder's reason. A session closed before its next call records unknown cleanup, and its reopen needs `loomd executor release` (refusal: `could not prove 0 children of the closed scope are gone`). |
| Partition during a call | The surface reconnects with a doubling pause and re-sends the same `Run`. The run continues on the executor. | The session waits. The call completes once, and its outcome arrives after the link returns. |
| Abort while partitioned | The kill reaches the host only as `noconnection`, so the run continues. | Cancellation is unconfirmed. The run finishes once, and its outcome stays in the ledger until it is acknowledged. |
| Partition during attach | `surface.attach` re-sends the same attach and token for up to 30 s. A repeat finds the scope rebound or still building. | Within the window, the open succeeds. After it, `operations.get` reports `start_failed` with `executor_unavailable:`; the scope record names the executor, so the next open retries the same machine and converges. |
| Executor unreachable at open | The connection fails before any state is touched. A first open into a pool moves to the next candidate. | `executor_unavailable:` with OTP's reason. A first-ever open leaves the registration `reserved`, and only a `sessions.create` retry under the original key finishes it. |
| Executor full | The attach is refused inside the ledger transaction before a plane is built. | A first pooled open moves on. Otherwise the open fails with an `executor_unavailable:` reason saying the executor already holds its limit of scopes that are not cleanly closed. |
| Ledger budget full | Admission refuses the call. | The model reads `the executor's ledger is full at N bytes of unacknowledged results`. |
| Owner port dies during a callback | The executor's call fails in-band. | The approval stands as refused, a fact operation fails with `owner unavailable`, a capability is denied; the tool reaches a terminal outcome. |
| Peer orchestrator unreachable on lookup | The directory's two-second fan-out reports silence. | `owner_unreachable` naming the orchestrators that did not answer, unless another one answered `Owned`. |
| Recipient's owner unreachable for peer mail | The outbox row stays pending and the drainer retries every 5 s for up to an hour. | `peer_send` returns `queued`; after an hour the row records `owner unreachable`. |
| Recipient saved on its owner (here or on another orchestrator) | The outbox row stays pending; the drainer retries after 5 s, then 10 s, doubling to 5 min, for up to an hour. Nothing opens the session. | `peer_send` returns `queued` with a note that the session is saved; the message is delivered once, after the owner opens it; after an hour the row records `recipient not opened in time`. |
| Source crashes during a move step | The `moving` row survives. The restarted daemon resumes the mover, which asks the receiver how far the move got and takes the remaining steps. | `daemon.move_finished` after the restart. The shipped test halts the source after each of the six steps. |
| Receiver crashes or is unreachable during a move | The mover stalls and retries; it never abandons on silence. A receiver restarted mid-send holds only a `.part` file, never taken for a copy. | `daemon.move_stalled` with the reason, repeated until it clears. The session stays `moving` on the source, which is one owner. |
| Executor does not answer the move's close | The mover stalls. An unproven cleanup aborts the move. | `daemon.move_stalled`, or `daemon.move_aborted` naming the cleanup. |
| No `epmd`, or its port held by something that does not answer | `distribution.start` fails before the catalogue opens. | The daemon exits: `no epmd answers on port N and Loom could not start one`. |
| VM booted without the TLS flags, or a stale options file | `distribution.start` refuses with a `BootRefusal`. | The daemon exits with a plain line naming the check. |
| Pin, name or CA mismatch | The TLS handshake is refused in whichever direction fails. | `executor_unavailable:` with a deliberately plain reason. |
| Spawn for a run that already ended | The delegate session's `delegate/ended/{operation}` fence refuses it with `ParentRunEnded`, and no child is made. | The spawn refusal; a resend of a spawn whose child already exists is still answered with that child. |
| Spawner past `max_sessions` | The registry refuses to create a session for a new parent. | `CapReached(MaxSessions)`; parents that have a session still reach it. |
| Orchestrator silent during `agent_spawn` | The spawn is resent for 30 s. The stub stays `Requested` and the drainer resends from it. The receiver adopts the child the call site made. | `RemoteSilent`: the child may exist. Within the window an ordinary spawn. The roster shows the stub as unknown until the drainer settles it. |
| Orchestrator refuses a spawn | Definitive. The stub is kept as `Refused`, wherever the refusal is heard, and does not count against the caps. | `RemoteRefused` with the box's reason, naming the rule or cap; the roster shows the stub as refused. |
| Laptop restarts with a stub on disk | The drainer's first pass at session open resends each `Requested` stub, and a replayed `agent_spawn` finds its stub. | The same handle, once. |
| Box unreachable while a child runs unwaited | The drainer's zero-window `Join` is `Unreachable`, the pass stays owed and asks again every 5 s. The child's deadline frees its slot regardless. | Nothing; the roster shows the child as running, then past its deadline. |
| Join to an unreachable orchestrator | Not queued. | Its handles are `Pending`, naming the orchestrator. |
| Mismatched builds | `Attach` has one shape in every version, so a different `protocol.version` is refused at attach by value, in either direction, and the host stays up. Any other message the receiver cannot match crashes the host, which is why sessions are stopped before either machine is upgraded. | At attach: `the executor speaks protocol version N and this orchestrator does not`, and the open fails. Later: `daemon.executor_lost` on the executor. |

**Quorum does not apply.** No state in this design is replicated or decided by a
vote. Each fact has exactly one writer: a session's conversation is in its
owner's store, a call's state is in its executor's ledger, and ownership is in
the two catalogue rows the move orders. Losing a node never changes who owns
anything; it makes that node's facts unavailable until it returns. Automatic
failover would mean one node taking over facts another node wrote, which needs a
replicated store, and that is deferred.

## What the formal models check

`make model-check` runs two models of this design, each with mutants that must
be caught. It needs Java with the TLA+ jar and the P tool, so it is not part of
`make check` or CI.

The TLA+ model `protocol/models/session-move` (`Move.tla`) checks one move with
a crash possible between any two writes, over two orchestrators and one
executor. Its invariants are that two orchestrators never serve the session at
once, that `moved` is never left, that the receiver is active only over a
complete copy and the source retires only over an active receiver, and that a
serving node holds the executor token. It checks liveness too: a `moving` move
settles under fairness. Four mutants (no durable intent, abort after the send, a
refusal after the receiver's commit, retiring without observing the receiver)
each violate their invariant. The model does not cover the copy's contents, the
directory, a second move, or an unproven cleanup.

The P model `protocol/models/remote-execution` checks the surface against the
host and ledger over a wire that reorders across sender pairs and loses
everything in flight on a break. Its specs are that a key starts at most once,
that a fenced key never starts, that an unknown key is final, that a staged
outcome is the stored one, that a stale token never starts a body, that only a
killed waiter cancels, that every durable call is eventually staged, and that a
refusal means the executor never started the call. Seven mutants, from ignoring
the token to deleting the row on acknowledgement, are each caught. The model
found the two defects fixed under protocol version 2 and ledger version 3: a
restarted executor refusing a call it may have run, and a late `Run` starting an
acknowledged key. It leaves out scope states other than `open`, reopening,
capacity, the byte budget, the plane build, owner callbacks and time.

The same project models background executions on the same host and ledger: the
orchestrator's records and their workers, the stop, the reconciler, and
recovery after an orchestrator restart. Its specs are that no program starts
after the host processed its stop, that a finished record holds the value the
ledger stored, that only a closing decision stops a program, that a program
which stored its value while its record was live is not recorded lost, that the
reconciler acknowledges a row only once its record is finished or lost, and
that every record and program settles. Five more mutants, from a stop that does
not bar a missing key to a reconciler that skips executions, are each caught.
The input journal and progress travel over the owner port and are tested in
Gleam instead.

Two further TLA+ models cover parts of this design that merged without one.
`protocol/models/session-move/MoveCheckout.tla` composes the checkout step of a
move with `Move.tla` (the section on [moving a session that works in a
directory](#moving-a-session-that-works-in-a-directory)). `protocol/models/placement-claims/Claims.tla`
models the placement claims of a pool (the section on [pools and
placement](#pools-and-placement)). Each has mutants that must be caught, and each
README records a defect the model found in the shipped code.

The models above do not cover trust and transport, the directory or peer mail.
The directory holds no state of its own, so it has no model.

## Limits and deferred work

- **No failover, and no moving a session between executors.** A session keeps
  the executor its first open chose. If that executor is down the session waits.
  The replicated store behind `session_directory` (Khepri) is built
  and is the prerequisite for failover, which is not: [the directory
  page](directory.md#what-failover-would-add) lists the five pieces it needs.
- **Remote sessions refuse** extension tools and operator-added directories.
- **Background code mode on a remote session** answers the model's `check`,
  `send` and `cancel` through the executor, because `code_mode` is placed there
  by name, so those modes wait for a cut link like any other tool call. A
  running execution does not survive an orchestrator restart: only one that had
  already finished keeps its result. Each execution reserves 1 MiB of the
  executor's ledger budget, which is per executor and shared by its scopes.
- **MCP on a remote session**: the plan is fixed for an incarnation, a server is
  never restarted or jailed on either machine, and an orchestrator-placed server
  is started even when the executor offers no `code_mode`.
- **After an executor restart**, a session that stays open attaches again on
  its next call and continues ("What an executor restart does" above). A session
  that was closed before its next call records an unproven cleanup, and its
  reopen needs the operator's release. Runs left
  by an orchestrator that died hold their budget until the session is reopened
  and closed; there is no listing of them on the executor.
- **Imported sessions whose origin is gone** (decommissioned, renamed or
  reinstalled) can never move on, and have no override yet.
- **Mixed builds across orchestrators.** The orchestrator port's message type is
  closed and matched without a catch-all, as the executor host's is, so a newer
  peer that sends a constructor an older port lacks (`Describe`, in this
  release) halts the older port until that daemon restarts. Unmigrated legacy
  operations retain coordinated upgrades. Protocol 105's migrated 094 page
  operations use a separate stable endpoint and require compatible revisions;
  installations without that endpoint report unsupported until upgraded.
- **Peer mail across orchestrators** has no push when a session opens: the
  sender finds out on its next attempt, at most five minutes after the owner
  opens it. A message queued while the drainer is backed off for older messages
  waits for the same tick. Default links (`[peers] default_links`) join sessions
  of one daemon only, so they do not reach a session on another orchestrator.
- **Remote children** (protocol-change/084, phases 1 to 4) are bounded by the
  spawner's policy on the box and by each child's deadline. A parent's deletion
  sends `Release`, which stops the children and deletes the delegate session
  after a drain, and the box's sweep, at boot and hourly, deletes delegate
  sessions idle past the spawner's `retain_s` or whose spawner was removed and
  closes resident ones idle past `idle_close_s`. Messages go both ways, a
  child's request for approval reaches the parent's operator, and the parent
  lists and peeks at its remote children (protocol-change/089 and 090). A
  remote child may spawn on a third orchestrator below the policy's depth cap.
  A running child is not stopped by its parent's turn ending: it runs to its
  deadline. `sessions.move` refuses a parent that holds a live stub, in the
  session mover. An orchestrator enrolled after the daemon started has no link
  keeper until the next start, and its calls dial on demand.
- **Moves** do not resume inside a file, carry running processes, the memory
  domain, memberships or claims. `sessions.list` records carry the `moving` and
  `moved` members; the terminal, the web home and the Admin drawer draw a moving session with its
  destination and leave a moved one out. The receiver's row is listed on the
  receiver, and the source daemon's `sessions.elsewhere` lists it under its
  owner.
- **A workspace goes to a child, and the child's work does not come back.** A spawn
  can carry the parent's workspace to a spawner placed on a `directory` of the
  receiving machine (protocol-change/107 slice 3). It does not go to a spawner placed
  on an executor or a pool, it is not sent from a session whose workspace is on an
  executor, it is always a full bundle, and the child's commits stay on the machine
  that made them. The capture is a snapshot of the working bytes behind a gate that
  waits for tool calls in flight; a process a tool left running in the background is
  outside it. A repository whose full bundle exceeds 256 MiB is refused, not degraded.
- **Membership changes are eventual, and some are not checked.** `enroll`,
  `revoke` and `renew` change a running deployment without reprovisioning, and
  a member that is off learns an entry when it next connects to one that has it.
  A revoke checks the link graph, the sessions the member holds
  (`ledger.holdings`) and, for a directory voter, the voter count, and `--force`
  passes the checks. A revoked directory voter still counts toward Ra's majority
  until the leader's removal commits, and rotating the authority or the cookie means provisioning again. A node that was down across its own revoke
  and re-enrolment, and receives the revoke at the end of one pull batch and the
  re-enrolment in the next, self-revokes until `import` or a new bundle. The
  design is in [the membership ledger note](../design-notes/membership-ledger.md)
  and [protocol-change/086](../../protocol-change/086-membership-ledger.md).
- **The ledger is one SQLite file per executor.** Corruption affects every
  scope's history on that machine; full sync and a digest over each outcome are
  the mitigation. Writes serialize through one actor, two short transactions per
  call.

## Where the code lives

| Module | Role |
|---|---|
| `client/distribution`, `client/internal/ffi_distribution`, `client_distribution_ffi.erl` | Membership: boot checks, TLS verify, `epmd`, hidden connect |
| `client/ledger_boot`, `client/ledger_trust`, `client/ledger_service` | Ledger mode: the order at boot, the pin table, the allow list, disconnects, dialing |
| `client/distribution_plan`, `_provision`, `_bundle`, `_install`; `daemon/distribution_cli` | `loom distribution` |
| `client/authority_key`, `client/membership_provision` | The kept authority key and cookie, and the first ledger of a `provision` run |
| `daemon/ledger_cli`, `client/ledger_operator`, `client/ledger_sync` | `enroll`, `revoke`, `renew`, `log`, `import`: the entry from the fold, the copy kept in step with a daemon, the confirmations |
| `client/ledger_control`, `client/ledger_reference` | The `ledger.*` control commands, both halves; the ledger read for the start and for the tables that name a peer |
| `client/executors`, `client/workspaces`, `client/pools`, `client/orchestrators` | The `[executors]`, `[workspaces]`, `[pools]` and `[orchestrators]` tables |
| `client/tool_placement` | Which side runs each tool |
| `client/remote/untrusted_wire`, `client/remote/untrusted_codec`, `client/remote/untrusted_bridge` | The untrusted link's frames, their total codec, and the translation between 078's subject-carrying messages and frames |
| `client/remote/untrusted_link`, `client/remote/untrusted_gateway`, `client/internal/ffi_tls_stream`, `client_tls_stream_ffi.erl`, `client/untrusted_config` | The untrusted link's orchestrator end, its executor end, the pinned TLS stream, and `[executor_link]` and `[executor_listener]` |
| `client/remote/protocol`, `client/remote/address`, `client/remote/codec` | The closed node vocabulary and its transport |
| `client/remote/host`, `client/executor_plane`; `daemon/main.start_executor` | The executor's host and its real plane factory |
| `client/worktrees`, `client/worktree_git` | A worktree workspace's trees: lifecycle, reconciliation, and the sandboxed Git |
| `client/remote/surface`, `client/remote/workspace`, `client/remote/scope` | The orchestrator's attach, run, recover and scope record |
| `client/remote/owner_port`, `client/remote/owner_link`, `client/owner_services` | Owner callbacks and the acknowledgement reconciler |
| `storage/exec_ledger`; `daemon/executor_cli` | The execution ledger and the operator's release |
| `client/session_directory`, `client/remote/orchestrator_port` | Two orchestrators: lookup and the answering port |
| `client/remote/remote_peer`, `client/peers`, `client/peer_outbox`, `client/peer_outbox_drain` | Peer mail across orchestrators |
| `client/session_move`, `client/session_mover`, `client/session_movers`, `client/session_importer` | Moving a session |
| `client/state_object`, `client/state_store`, `client/state_apply`; `client/repository_snapshot` | Repository states: the description and its checks, the bounded store, apply into a worktree or a new repository, and thin capture |
| `client/deployment`; `tui/deployment_view`, `tui.run_deployment` | Reading the deployment: `deployment.status` and `loom deployment` |
| `client/spawners`, `client/remote_spawn`; `daemon/main.spawn_host` | The `[spawners]` table, the subagent messages' vocabulary and the daemon's spawn host |
| `client/delegate_host`, `client/child_usage`; `agency.delegate_spawn`, `delegate_join`, `delegate_run_ended`, `delegate_release`; `manager.delegate_session`, `release_delegate`; `storage/catalogue.claim_delegate` | The delegate session of a (spawner, parent session) pair: finding or creating it, the Agency's side of a remote parent, a child's usage, and the catalogue record |
| `client/remote_child`, `client/remote_reach`, `client/remote/remote_spawner`, `client/remote_drain`, `client/remote_release`; `agency.spawn_elsewhere`, `wait_across`; `runtime/lineage` | The parent's side: stubs, the Agency's reach, its sending end, the second drainer's pass, and the lineage cell's `orchestrator` |

`packages/client/CLAUDE.md` has one section per phase, from "Trusted
distribution membership" to "Moving a session between orchestrators", with the
invariants and tests of each. `packages/storage/CLAUDE.md` covers the ledger and
the catalogue's custody rows. Related decisions:
[ADR-017](../adr/017-executor-service-seam.md) for the executor service the
workspace plane runs on, [ADR-002](../adr/002-sqlite-binding.md) for the SQLite
binding the ledger uses, [ADR-006](../adr/006-macos-seatbelt-boundary.md) for
why a macOS executor enforces less than a Linux one, and
[ADR-015](../adr/015-language-servers-as-jailed-leases.md) for the language
servers that run beside the checkout. [The executor service](executor.md) and
[sessions in one daemon](sessions.md) describe the single-machine parts this
runtime splits.

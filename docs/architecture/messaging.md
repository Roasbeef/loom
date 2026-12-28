# Inter-strand messaging

A **strand** is a named line of work in a session: the main conversation,
a subagent, or a parallel attempt. Each strand is driven by its own actor
over a shared, write-once conversation tree. This page describes how
strands send each other work and results, and the rule behind it: every
payload travels through the durable store, and a process message is used
only as a content-free wake-up. The patterns below (request/reply,
peer-to-peer, blackboard, broadcast) are all built from the orchestration
plane's existing queue machinery and the durability plane's commits.

Two strands in the same session run as two processes on the same BEAM
node, so one *could* reach the other with a raw `Process.send`. Loom
forbids that on purpose. A BEAM mailbox lives only in a process's heap,
and a strand's supervisor restarts that process on any crash. A message
sitting unread in the mailbox at that instant is gone: never in the
transcript, invisible to recovery, and believed delivered by its sender.
An unread "found the bug at auth.gleam:42" becomes ghost state, which is
exactly the failure the durability plane exists to eliminate. So strands
message each other through the store, not through their mailboxes.

## The doctrine: durable payloads, ephemeral doorbells

Every payload one strand sends another travels in a commit: the same
atomic, single-writer transaction that records everything else durable in
the session (see `docs/architecture/durability.md`). The commit writes the
payload to a register and appends its id to the target's queue. Only
after the payload is durable does the sender ring a **doorbell**, a plain
process message called a **nudge** that asks the target's driver to
re-plan now instead of at its next scheduled check.

The nudge carries no content, so losing it costs latency and never data.
Each strand's driver runs a periodic **checkpoint poll**, a timer that
drives one planning pass on a fixed interval. That pass re-reads the
strand's registers and finds any durably queued work whether or not a
nudge arrived. A lost doorbell means the target acts one poll interval
later. A lost payload cannot happen, because the payload was durable
before the doorbell rang.

The line between the two kinds of message is sharp:

> If the recipient would act differently for having received a message,
> it goes through a commit. If the message only affects pacing or
> display, a plain process message is fine.

Findings, task briefs, results, and shared state change what a strand
does, so they commit. Progress ticks, heartbeats, and a cancellation hint
sent ahead of a durable abort affect only timing or a display, so they may
ride an ordinary message where loss is harmless. The rule is about
**correctness**, not security: sibling strands are trusted harness code,
and the model influences their content, never their code.

## One enqueue plus one doorbell

Every messaging primitive in the session API is the same two steps: a
durable admission through the StorageWriter, then a doorbell. The
admission is the orchestration plane's ordinary queue machinery: the
`steer` and `follow-up` enqueues and the fresh-run acceptance that also
serve a human at the keyboard (see `docs/architecture/orchestration.md`).
Inter-strand messaging adds no new transport; it aims the existing
admission at a sibling strand.

The crash behaviour follows from that shape:

- A sender that dies after the commit has already delivered the payload.
- A sender that dies before the commit delivered nothing, and its caller
  retries.
- A target that dies between the doorbell and acting restarts. Its first
  recovery pass, identical to a normal planning pass, reads the queue and
  finds the message waiting.

The api exposes `_quietly` variants (`accept_quietly`, `steer_quietly`)
that commit without ringing at all. Schedulers use them, and the
doorbell-loss tests use them to prove a run completes on the poll alone.

```mermaid
flowchart TB
    P["parent strand"]

    subgraph store["session store (single writer, durable)"]
        Q1["sub:1 queue + pending.entry"]
        Q2["sub:2 queue + pending.entry"]
        R1["operation-result/{op1}"]
        R2["operation-result/{op2}"]
    end

    S1["sub:1 driver"]
    S2["sub:2 driver"]

    P -- "commit brief" --> Q1
    P -- "commit brief" --> Q2
    P -. "nudge (loss-tolerant)" .-> S1
    P -. "nudge (loss-tolerant)" .-> S2

    Q1 --> S1
    Q2 --> S2

    S1 -- "commit terminal result" --> R1
    S2 -- "commit terminal result" --> R2

    R1 --> P
    R2 --> P

    classDef durable fill:#1f5,stroke:#093,color:#000;
    class Q1,Q2,R1,R2 durable;
```

The solid edges are commits; a crash on either side resumes from them.
The dashed edges are doorbells; if they are dropped, the checkpoint poll
still delivers.

## The four patterns

The design names four inter-agent patterns. All four are built entirely
from machinery the single-strand runtime already had.

### Request/reply

A parent spawns a subagent and later collects its result. `create_strand`
does four things in order:

1. It seeds the child's three registers durably: its own model identity,
   its own leaf (a cursor into the shared tree; `None` starts at the
   root), and its own strand state.
2. It starts the child's driver.
3. It accepts the task brief as the child's first run.
4. It rings the child's doorbell.

Because the registers are durable before anything runs, every later
reboot of the tree restores the child.

Starting the driver goes through `supervisor.start_strand`, which asks
`Config.subagent` which of the tree's two strand factories owns the name
and starts the strand there. The predicate is evaluated afresh every time
rather than cached, so the answer survives a restart with no state of its
own. The default predicate classifies no strand as a subagent. The runtime
cannot distinguish a model-spawned strand from an operator-spawned one,
so the host injects the predicate. `docs/architecture/orchestration.md`
covers why the two factories sit in that order.

```gleam
let assert Ok(op) =
  api.create_strand(
    runtime,
    named: "sub:reviewer",
    configuration: reviewer_config,
    at: Some(leaf),
    brief: [task_brief],
  )

// ... the parent does other work ...

case
  api.await_strand_result(
    runtime,
    strand: "sub:reviewer",
    operation: op,
    within_ms: 5000,
  )
{
  Ok(result) -> handle(result)
  Error(Nil) -> still_running()
}
```

The child's terminal transaction records its outcome twice, atomically:
in the latest-wins `strand.last_result` register, and in an
operation-keyed copy under the reserved `fact.custom/operation-result/{op}`
key. `await_strand_result` reads straight from the store, so it survives
tree restarts, and it keys on the operation. Every subagent leaves its
full transcript in the shared tree; the parent takes only the structured
result.

### Peer-to-peer

Two live strands converse by messaging each other, with every turn
durable. `send_to_strand` admits the payload onto the target and reports
how it landed.

```gleam
// implementer -> reviewer
let assert Ok(Steered(_)) =
  api.send_to_strand(runtime, to: "sub:reviewer", message: patch_ready)

// reviewer -> implementer, some turns later
let assert Ok(delivery) =
  api.send_to_strand(runtime, to: "sub:impl", message: findings)
```

`Delivery` distinguishes the two admissions the target allowed.
`Steered(entry)` means the target had an open run and the message is a
durable steer item on its queue. `Started(operation)` means the target
was idle and the message opened a fresh run. `send_to_strand` tries the
steer first. If the target reports no active run, it accepts a new run,
and if a run opens in that gap it retries the steer. A target flipping
between busy and idle therefore never drops the message.

`Held(entry)` is the third admission. A strand that stopped on an `ask` is
idle with a question outstanding, and none of the inputs that come through
`send_to_strand` is the answer. When the target has an open ask routed to
the owner, the message is queued as a durable next-run item instead of
opening a run or joining the open one, since a steer would continue the run
that made the ask past its question. The doorbell is not rung. A person's
message to a relayed session goes through `send_as_owner_marking`, which never
holds, and `steer_marking` holds only for an open run. The strand's next run places
held items, in order, ahead of its own prompt. That run is started by the
owner's message or by the answer, neither of which comes through
`send_to_strand`. The queue holds at most 32 items, and a send past that is
refused with `NextRunFull`. A mark spends in the same commit as the hold, so
a send that fires at most once is not repeated when it is delivered. The
decision and its costs are in protocol-change/119, "Addendum 2026-11-23: an
open ask holds the strand".

### What a child can call, and what it is told

A child's active tools are the parent's set minus `agent_spawn` by default.
An explicit `tools` list replaces that default, and the Agency then adds
the communication floor, `agent_note` and `agent_send`
(`agent.child_floor_tools`), limited to what the parent holds. The floor
grants no reach beyond the default set: `agent_send` is judged by the
addressing rule, so a child can address only its parent (a descendant too,
were `depth_cap` raised) and an upward send is refused once the parent's
run has ended; `agent_note` is clamped under `agent/{caller}/`. The floor
never contains `agent_spawn`, which stays the depth cap. The spawn result
echoes the tools the child actually received.

The system prompt is built once per session from the full registry, so a
child with fewer tools still reads an index listing tools it cannot call.
The child's first message therefore ends with a harness trailer, inside the
same markers as the result contract, naming the child's strand and parent,
the sorted list of tools it can call, and that its final message is its
result, which the parent receives through `agent_wait`. It derives only
from the minted name and the persisted tool list, so a replayed or
recovered spawn writes the same bytes. A call outside the active set is
refused with the strand's active list in the reason (`wiring.clear`).

Not every peer is a child. The harness creates the **advisor** strand
through `api.create_idle_strand` rather than through the Agency, so the
advisor has no `lineage/` cell. Its isolation from lineage tools follows
from that absence. `agent_send` and `agent_wait` check the cell before one
strand may address another, and `strand.roster` lists from it. Neither
strand can use those tools to address the other, and neither appears in
the other's lineage roster. Peer links are a separate, explicit owner
grant under Protocol 048, so advisor isolation also requires withholding
those links.

The one channel between the advisor and the primary runs the other way,
and the harness builds it from the machinery above. The advisor calls a
tool, the harness determines what that verdict costs, and only then does
a `send_to_strand` carry the text to the primary. A peer created this way
is owned by the session rather than by a parent, so no parent's run end
reaps it and no detached deadline retires it.
`docs/architecture/advisor.md` has the loop, the guard that rations it,
and the two `fact.custom` cells it keeps.

### Blackboard

The **blackboard** is `fact.custom`, the one register namespace shared
across strands; every other namespace is owned by a single strand or
operation. It holds transactional session state that any strand may read
and write.

```gleam
// the reviewer posts a finding
let assert Ok(Nil) =
  api.put_fact(runtime, "review/findings", finding_json)

// the implementer reads the whole review namespace
let assert Ok(entries) = api.facts(runtime, prefix: Some("review/"))
```

A fact write is a commit and nothing else. Registers carry no
watch-or-notify, so a `put_fact` rings no doorbell. When a reader must
*act* on a fact rather than read it at its own next decision point, pair
the write with a `send_to_strand`, or let the reader's checkpoint poll
pick it up.

The harness reserves prefixes through `api.reserved_fact_key` to prevent
model-written facts from changing authority or lifecycle state. Each
reserved prefix blocks a specific forgery:

- `escalation/`: manufacturing an approval and widening a denied call.
- `operation-result/`: shadowing an operation's terminal result and lying
  to every waiter.
- `lineage/`: rewriting a parent edge, which is the single assumption the
  wait graph's acyclicity rests on.
- `prompt/`: rewriting the operator's channel.
- `client/`: tampering with async execution records, workflow steps, peer
  grants, and delivery receipts.

Reserving a prefix does two things. `put_fact` refuses it, and `facts`
*hides* it, so a reserved cell is invisible through the blackboard API as
well as unwritable. That is why the harness needs its own API:
`api.put_reserved_fact` and `api.reserved_facts` read and write exactly
the namespace that `facts` and `put_fact` will not touch, and refuse
everything outside it. The two APIs are deliberately disjoint rather than
one API with a flag, so neither can be used as the other. `put_fact` is
reachable from a model-supplied key and must never name a reserved cell;
`put_reserved_fact` is reachable only from harness code that builds the
key itself. (The singular `fact` read never consulted the reservation and
still does not.)

### Broadcast

The EventBus carries ephemeral awareness to subscribers (user interfaces,
projections, the client gateway) over an OTP `pg` scope, keyed per
session and topic.

```gleam
bus.publish(bus, session: session_id, event: bus.StrandResult(strand: "sub:3"))
```

Bus events are thin: `StrandResult(strand)` names the strand that
settled, never its result. Two events do carry a string, the `phase` on
`OpTransition` and the `description` on `Escalation`, but each is a label
for a display, never a machine input. The `op.state` register and the
durable escalation record stay the source of truth.

A subscriber that was down, slow to join, or on another node misses the
event, and that is legal by design. Anything that must be correct pulls
from the store on the next hint, sync, or restart. Broadcast is therefore
for prompt awareness, not delivery. A strand that needs a sibling to
*act* writes a durable fact or sends to it directly, and may use the bus
to prompt a reader sooner. (Cross-node fan-out over a clustered `pg`
scope is follow-up work; today the bus is local to one node.)

## Guarantees the message layer rests on

Two fixes in the multi-strand (M3) wave close races that would otherwise
corrupt a conversation between strands.

**A result belongs to its operation, not to whoever asks last.** Keying
the wait on `strand.last_result` alone has a hole: a child that starts a
second run overwrites that register, so a parent still waiting on the
first run's result would read the second run's result, or nothing. The
operation-keyed `operation-result/{op}` fact closes the hole. The terminal
transaction writes both rows atomically, latest-wins touches only the
strand register, and `await_strand_result` reads the operation's own row
first. A child's second run can no longer make its first result
unobservable.

**An approval reaches only its own call.** An escalation is the one
durable message whose purpose is security rather than correctness. The
flow is:

1. When the capability broker denies an effect, the runtime records a
   durable escalation under the reserved `escalation/` prefix. The record
   is attributed to the exact call the denial was raised for, a
   `CallScope` of `{operation, strand, step, source index, call id}`.
2. A human's approval attaches grants to that record.
3. On re-execution, a strand's clearance path loads only the approvals
   whose scope matches the call it is clearing and whose action digest
   matches that call's arguments.
4. It consumes each approval by compare-and-swap *before* composing its
   grants into policy, and passes forward only the grants whose
   consumption commit won.

An unscoped approval matches no clearance and widens nothing. So an
approval a human granted for one call can never widen a different call,
on the same strand or any other, and one approval is worth at most one
widened execution of exactly the call approved.

## Explicit peers and background workflows

[Protocol 048](../../protocol-change/048-async-collaboration.md) adds
directional peer links independently of lineage. The owner grants a
source session and strand permission to message one target session and
strand. Starting work on an idle target requires the separate `may_wake`
permission.

The recipient's `peer_mail` handler checks the durable grant. It commits
the message and receipt in the same transaction, provided the grant has
not changed. Retrying the same message ID, target, and body returns the
receipt without adding another message. The receipt proves admission, not
model consumption. The daemon routes to resident endpoints only;
discovery can list saved sessions without opening them. An unavailable
link remains one unavailable roster row.

### Default links

[Protocol 077](../../protocol-change/077-web-peer-links.md) adds an opt-in
default. With `[peers] default_links = "same_owner"`, `main` of one session may
message `main` of another with no grant, in both directions, when both sessions
are ones the owner holds alone: active sessions with no member and no observer.
The setting and `default_wake` are read once at startup
(`client/peer_defaults`) and default to `off` and `busy_only`.

The decision is one function in the recipient's admission,
`peer_mail.implicit_wake`. Delivery calls it when no grant exists, and the
roster, the outgoing list and the incoming list call it so they show what
delivery would admit. An explicit grant for the pair decides alone, so its wake
permission overrides the default's. An explicit unlink of a `main` to `main`
pair records a denial in both sessions (`client/peers/denial/<digest>`), and
granting the pair again removes it. Eligibility is read from the registry at each
call (`manager.unshared_sessions`), so inviting a person into a session ends its
default links at once.

A default link never opens a session. `peer_roster` lists every eligible session
and marks each `running: true` or `false`, and a send to one that is not running
is refused with `that session is not running; the owner has to open it`, since
opening on a message would let one model start another session's runtime. The
default entries share the 64-link bound with explicit links, listed after them in
session-ID order; the rest are not addressable.
`loomd peer inspect` and the web page mark a default link with `default`.

Both steering an active operation and starting an idle strand place the
same `UserMessage` with a host-bound `PeerOrigin(session, strand)`. The
message body contains the sender's text. `core/origin` serializes the
identity independently and adds a peer-agent attribution label when
projecting provider input. Human origins keep their existing
representation, and a malformed peer origin is reported as corruption
rather than replayed as anonymous text.

A message one strand sends another in the same session (`agent_send`, a
spawn brief) has its own origin variant, `StrandOrigin(strand)`
(protocol-change/059). The terminal and the web view read it and remove
the Agency's framing with `session_view/strand_framing`: the terminal draws
a `← from <id> · strand message` heading over the body, the web view a
`strand · <id>` card, and provider projection leaves its content unchanged.
The terminal heads the other two kinds of agent traffic the same way: a
send it projects from the `agent_send` call and its result, `→ to <id> ·
agent_send · admitted to its queue`, and a `PeerOrigin` message as a band,
`⇄ peer session <id> · strand <id> · ✓ origin checked by the daemon`. Each
heading is built from the call or the origin and never from the body.
The Agency is the only writer: `agent_send` admission and `brief_message` set
`StrandOrigin(caller.strand)` from the authenticated caller, never from the
tool arguments, and the model-visible text stays `frame_message` or
`frame_brief` plus the harness trailer (`agency.child_notice`). The reader and the writer ship in
the same release, so a client that predates both fails a whole session that
holds one such entry, and older clients must be stopped before that release is
selected (see [updating](../updating.md)). The origin is attribution and not authority: no
code reads it to grant, widen or skip a check, and the vision turn bound ends
a turn at a sibling message as it does at a peer message, with an admitted
image-bearing prompt still protected through the operation's own batch.

Text from outside any session has a fourth origin variant,
`TriggerOrigin(source, trigger, actor)` (protocol-change/106), which a stored
trigger of a project will carry. This slice adds the reader and the rendering
and no writer: nothing stores the variant yet. It encodes as `{"kind":
"trigger", "source", "trigger", "actor"}`, and `core/origin.validate_trigger`
bounds the three fields and refuses quotes, backslashes, control characters and
`·`, the separator the headings join them with. A malformed one is corruption,
as for a peer. Unlike the other variants, its body is hostile text, so provider
projection brackets it between `[begin trigger text ===]` and `[end trigger
text ===]` lines, with a label that names the text as external and the source
and actor as attribution data. The run of `=` is one longer than any run in the
body (three at least), so the body cannot contain the end line, and the
projection is deterministic for replay. The terminal draws a band headed `⚑
from <source> · <actor> · trigger <id>`, the web view an `external` card with
the same fields, and both build the heading from the origin and never from the
body. Neither heading claims a daemon check, because nothing verified the text.
The origin is attribution and not authority: no code reads it to grant, widen
or skip a check.

A background execution keeps one satellite alive under a fixed deadline.
`cap/execution.receive` reads committed input that the program can decode
into messages for its typed actors. Children belong to that execution and
survive the launching turn. Closing the execution cancels its owned
children and waits for their background work to settle.

`cap/workflow.step` records a named step's input and assignment before
starting its child. Repeating the step recovers the original child
operation, even if lineage publication was interrupted. The runtime
commits that original operation ID with the brief, so a later run cannot
replace it. See the [API guide](../async-collaboration.md) for examples
and recovery limits.

### Peer mail across orchestrators

A recipient can be on another orchestrator, one the daemon lists under
`[orchestrators.<name>]` ([configuration](../configuration.md)). Every operation in `client/peers` reaches its
recipient through a `peer_mail.Endpoint`, so reaching a remote recipient needs a
second kind of endpoint and a directory that returns it. Nothing about
admission changes: the recipient's own Agency runs `peer_mail.deliver`, which
commits the message and its receipt in one transaction, so a repeated send is
answered from the stored receipt wherever the recipient is.

`Directory.resolve` (`peers.routed`) answers in this order:

1. A session resident on this orchestrator is answered by its own Agency. The
   session directory is not asked.
2. Otherwise `session_directory.lookup` says where the session lives. A session
   that another configured orchestrator holds gets a remote endpoint.
3. If some orchestrator could not be asked, and none said it holds the session,
   the answer is `Unreachable`, because the session may be on the one that did
   not answer.
4. If everybody answered that they do not hold it, the refusal is the local one
   (`not_running`): nothing will ever open a session no catalogue holds. If this
   orchestrator holds it without running it, the answer is `NotOpen`, which the
   sender waits on (see the outbox below).

The remote endpoint (`client/remote/remote_peer`) sends
`orchestrator_port.PeerCommand(session, command, reply)` to the owner's
`loom_orchestrator` and waits for the answer, the `DOWN` of the port, or a
deadline. The port serves five commands, the ones `client/peers` sends to a
recipient, and refuses every other with a fixed text:

| Command | Sent by | What it does on the owner |
|---|---|---|
| `Allow(grant)` | `peers.link` | writes the recipient's grant |
| `Revoke(grant)` | `peers.unlink`, `peers.unlink_session` | removes the grant |
| `Deliver(source, target, id, text)` | `peers.send`, the drainer | admits the message and stores the receipt |
| `SentReceipt(source, strand, id)` | `peer.sent_receipt` | reads the stored receipt |
| `Roster(source session, source strand)` | `peer_roster`, `peers.inspect` | lists the strands the recipient granted that source, with their wake permission |

The port forwards each command to the session's own endpoint, found with
`manager.resolve`. A session that is not running on the owner is answered in one
of two ways. If the owner's catalogue holds it, the answer is the fixed text
`peer_mail.not_open_reason`, which the sender reads as `NotOpen`: the session is
saved and only its owner can open it. If the catalogue does not hold it, the
answer is `not_running`, a refusal. A remote call therefore ends four ways. An
answer is `Ok` or `Refused`. `NotOpen` is the owner's report that the recipient
is saved. A `noconnection` or `noproc` `DOWN`, and a deadline, are
`Unreachable`. `Unreachable` and `NotOpen` are what make the sender record the
message (see below). A reply that arrives after the deadline reaches nobody; the
recipient may have committed the message, and the drainer's next attempt gets the
stored receipt.

A listing needs one read that is not a command: what the owner's catalogue says
about a session. The port answers it with a separate message, `Describe`, which
reads the catalogue and never the session, so it answers for a saved session.
`peers.described` asks it of the owner (`Directory.describe`) only when the local
catalogue has no row. With it, a remote recipient is listed as a local one is:
`running` is false and `exported_strands` is null when the owner says the
session is saved, `exported_strands` is the owner's `Roster` answer when it is
open, and `metadata` is the owner's catalogue record. A sender asks only about
sessions its own links and grants name, and the owner lists only what the
recipient granted the asking session, so a listing reveals no more than a local
one does. An owner that cannot be reached leaves its row `unavailable`, and the
listing is whole. The model's `peer_describe` is a different thing: it writes the
recipient's own self-description, and the port refuses it.

The link index and the outbox are reserved facts in the sending session's store,
and they stay on the sender's orchestrator.

### The sender outbox

A peer message is admitted by the recipient's owner. On a distributed
deployment that owner can be another node, and it can be unreachable for a
while. [Protocol 078](../../protocol-change/078-distributed-runtime.md) (the
sender outbox addendum) therefore has `peers.send` record each message in the
sending session before it asks the recipient. The answer depends on what the
recipient's owner does:

| The recipient's owner | `peer_send` returns | The row becomes |
|---|---|---|
| answers with a receipt | the receipt, as before | `admitted`, holding the receipt |
| answers with a refusal (no catalogue holds the session, it is archived, no grant, id reused with other content) | the refusal, as before | `refused`, holding the reason |
| does not answer (`peer_mail.Unreachable`) | `{"state": "queued", ...}` | stays `pending`, holding the text |
| holds the recipient saved, not open (`peer_mail.NotOpen`) | `{"state": "queued", ...}` with a note that the recipient is saved | stays `pending`, waiting for an open |

A local recipient never produces the third case, but a saved one produces the
fourth: within one daemon a send to a session that is saved is queued and
delivered once when its owner opens the session, not refused
([protocol 077](../../protocol-change/077-web-peer-links.md) refused it, and
its addendum in 078 records the change). Sending still never opens a session. The
distinction is the type of `Endpoint.call`'s error, `peer_mail.Failure`:
`Unreachable` means nobody answered, `NotOpen` means the owner answered that
the session is saved, and `Refused(reason)` is the recipient's own refusal or one
made on the sender's side. `peers.send` matches on it, and so does the drainer.

The rows are reserved facts in the sender's own store, one per message, under
`client/peers/outbox/<digest(sending strand, recipient session, message id)>`.
They are not in the catalogue: the link authority and the sender identity they
depend on are in the session's store, and a session that moves to another
orchestrator carries its pending messages with it. A row holds the recipient
session and strand, the message id, the time it was first written, and its
state. `client/peer_outbox` is the pure module that decides what a row means;
`client/internal/peer_outbox_store` applies those decisions to the store; and
`peer_mail` exposes them as four endpoint commands (`OutboxClaim`,
`OutboxSettle`, `OutboxDue`, `OutboxReceipt`) so that they run in the sender's
serialized Agency actor.

`client/peer_outbox_drain` delivers a queued message later. It is a
`weft/state_machine` in the session's restartable service tier, with one named
timeout. It makes one pass when the session opens, so a restart resumes
delivery. After that it arms a pass every 5 seconds while any row waits on an
owner that does not answer, and it holds no timer when no row is pending. While
every pending row waits for a saved recipient to be opened, the wait doubles from
5 seconds to 5 minutes after each pass, because the owner is up and only its
decision ends the wait. The interval returns to 5 seconds when a pass finds an
owner that does not answer, and when the machine goes idle. A pass reads the due
rows from the Agency, resolves each recipient through the same
`Directory.resolve` seam `peers.send` uses, and records the outcome. A recipient
that does not answer, or that is saved, is asked once per pass, so a pass over many
rows to one dead node costs one deadline and 64 rows to a saved session cost one
round trip. Resolving again on each attempt is what follows a
session that was moved to another orchestrator, and what ends the message when
the session was deleted.

If the recipient committed a message and its reply was lost, the row stays
pending. The next attempt reaches `peer_mail.deliver`, which finds the stored
receipt and returns it (`same_receipt`), so the message is in the recipient
exactly once and the sender's row learns the receipt.

The outbox is bounded:

- A sending strand keeps at most 64 rows. At the bound, `peer_send` evicts the
  oldest finished row, or is refused with `outbox_full` when all 64 are
  pending.
- A row that has been pending for more than one hour becomes
  `refused("owner unreachable")`, or `refused("recipient not opened in time")`
  when its last attempt found the recipient saved, and is not attempted again.
- Removing a link deletes the pending rows to that target. Finished rows stay.
- A refused row is not final. Sending the same message id again attempts it
  again, because nothing was admitted and the cause may have passed.
- The `peer.sent_receipt` capability reads the sender's own admitted row first,
  and asks the recipient only when there is none.

`cap/peer.send` returns a typed receipt, so a program that sends to an
unreachable owner, or to a saved recipient, receives the denial `peer_queued`
with the model-facing note for that case rather than a receipt.

## What is durable, and what is ephemeral

| Message | Carrier | On loss |
|---|---|---|
| A `send_to_strand` payload | commit: `pending.entry` + a queue list | never lost; durable before the doorbell |
| A subagent's task brief | commit: an accepted run | never lost |
| A subagent's terminal result | commit: `strand.last_result` + `operation-result/{op}` | never lost; readable across restarts |
| A blackboard fact | commit: a `fact.custom` cell | never lost |
| An escalation and its decision | commit: `fact.custom` under `escalation/` | never lost |
| A strand's existence | commit: `strand.config` / `strand.leaf` / `strand.state` | never lost; recovery reboots every strand |
| The doorbell (`nudge`) | process message | target acts one poll-interval later |
| An EventBus hint | best-effort `pg` send | subscriber catches up on the next hint or sync |
| Progress ticks, liveness pings | process message | harmless by construction |
| A scheduled heartbeat's fire | commit: a marked steer or fresh-run admission + its occurrence's fired-mark | never lost; a crash before the commit re-derives the same due occurrence and tries again |
| A model-created schedule | commit: a `schedule/config/…` cell claimed on its absence | never lost; a second claim of the name is told `NameTaken` rather than overwriting |
| A schedule's observation instant | commit: a `schedule/seen/…` cell claimed once by the scanner | never lost; the expiry clock a restart re-derives is the one every incarnation agreed on |
| A schedule's retirement | commit: its marks, then its seen cell, then its config cell deleted | a fault mid-way leaves a live schedule with a reset count, never an orphan clock for a reused name |
| A queued peer message | commit: a `client/peers/outbox/…` row in the sender's session, `pending` | never lost; the drainer attempts it every 5 s for up to an hour while an owner is silent, and at doubling intervals up to 5 minutes while the recipient is saved; a retry after a lost reply gets the recipient's stored receipt |
| The outbox drainer's timer | process timer | lost with the process; the restart's first pass reads the rows again |

The rule reads straight down the table: if a row is a commit, a crash
cannot lose it; if a row is a process message, losing it costs latency or
a delayed display, never a payload.

Two rows use the word "heartbeat" for unrelated things. A **liveness
ping** is the ephemeral pacing signal that §4.6 already allows to ride a
bare process message, because losing one costs only a moment's staleness
in a display. A **scheduled heartbeat** is a time-triggered admission onto
a strand, and it changes what the model sees, so it commits like every
other durable payload: the injected text and its write-once fired-mark
land in one transaction, through `steer_marking` or, for a schedule
allowed to wake an idle strand, `send_to_strand_marking`.
[Rules and scheduled heartbeats](automation.md) covers the scanner, the
firing path and the at-most-once argument.

For unattended check-ins, set `[schedules] model_created = "wake"` in
`loom.toml` and have the model request a waking schedule. `off` disables
model-created schedules, `steer` (the default) injects only into an open
run, and `wake` also allows a fresh run on an idle strand. Schedules onto
subagents always steer. Every recurring schedule carries
`expires_after_s`, defaulting to and capped at 604800 seconds (seven days)
from its first durable observation by the scanner. One-shots fire at most
once and may fire after their due time. The default protects the
operator's provider budget: expiry
bounds one schedule, and a model can create another. The
[Baseten example](../examples/loom-baseten.toml) writes out the policy.

## Where the code lives

| Path | What it holds |
|---|---|
| `runtime/api.gleam` | `create_strand`, `send_to_strand`, `await_strand_result`, `on_strand`; the `put_fact` / `fact` / `facts` blackboard; the escalation decisions. |
| `runtime/strand_runtime.gleam` | The driver: the `Nudge` doorbell, the checkpoint poll that finds durable work anyway, the clearance path that consumes a scoped approval. |
| `machine/queue.gleam` | Steer and follow-up admission — the durable enqueue every message rides. |
| `machine/acceptance.gleam` | `accept_prompt` — the fresh-run admission a `send_to_strand` to an idle strand uses. |
| `runtime/escalation.gleam` | The durable escalation record, its `CallScope`, and its status transitions. |
| `events/bus.gleam` | The EventBus: typed per-session topics of thin hints. |
| `events/projection.gleam` | Pull-based read models that converge from the store on each hint. |
| `client/schedule*.gleam`, `client/cron.gleam` | Scheduled heartbeats: the store, the timer-driven scanner, and the model's and operator's doors. See [automation.md](automation.md#where-the-code-lives). |
| `client/remote/remote_peer.gleam`, `client/remote/orchestrator_port.gleam`, `client/peers.gleam` (`routed`) | Peer mail across orchestrators: the remote endpoint, the port's `PeerCommand`, and the directory that picks between a local and a remote recipient. See [peer mail across orchestrators](#peer-mail-across-orchestrators). |
| `client/peer_outbox.gleam`, `client/peer_outbox_drain.gleam`, `client/peers.gleam` | The sender outbox: the pure row rules, the drainer state machine, and `send`/`resend`. See [the sender outbox](#the-sender-outbox). |
| `client/advisor.gleam` | The advisor loop: the run-boundary hooks, the branch scan from a stored cursor, the framed feed, and the `advise` seam that refuses any caller but the advisor strand. |

Each path is relative to its package's source root: `runtime/api.gleam`
is `packages/runtime/src/runtime/api.gleam`. For the doctrine's intent,
`docs/loom-design.md` §4.6 states the rule. For the queue machinery every
pattern reuses, `docs/architecture/orchestration.md` covers admission,
doorbells, and the drive loop. For the store beneath it all,
`docs/architecture/durability.md` covers commits, registers, and the
single writer.


## Caller-owned inspection and checkpoint delivery

The default code-mode host exposes `cap/peer` inspection on both program seams.
`inbox` pages current caller-owned input IDs without consuming them;
`inbox_get` also reads a materialized user message after verifying membership
in the caller's captured transcript branch. `history` pages that branch.
The host supplies session and strand identity independently of program arguments.
Remote `received` and `received_get` reuse durable admission receipts, while
`sent_receipt` queries a linked resident destination using the bound sender.
Acceptance is neither consumption nor a model read.

Receipt discovery selects bounded register-key pages before copying bodies.
Foreign-only pages advance their global cursor. These keys are hashes, so a
poller rescans and reconciles message identities rather than treating a cursor
as an arrival watermark. Oversized responses fail explicitly.

Queued steering becomes eligible after the current complete tool batch, before
the next model request. Parallel result materialization keeps source order;
current provider requests and tool execution are never preempted. This policy
and the read-only capability contracts are recorded in Protocol 056.

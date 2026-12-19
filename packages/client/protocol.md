# ClientGateway wire bodies — v1

The envelope is frozen by the implementation spec, Part 1.6. This
document is the normative definition of every **body** under that
envelope, version `v: 1`. The Gleam gateway (WP-L) builds to this
document and to the golden fixtures in `testdata/protocol/` (which double as the
gateway's conformance fixtures). Changing anything here is a protocol
change and follows the `protocol-change/NNN.md` process.

Transport: websocket, text frames, one JSON envelope per frame.
Endpoint: `/v1/ws`. Auth: clients send `Authorization: Bearer <token>` on the
upgrade request. The default listener is loopback and the server mints a
mode-`0600` token file beside the session.

## Conventions

- Gateway-defined field names are `snake_case`. Wherever a body embeds
  a value that already has a durable JSON form in the harness —
  entries, messages, usage — that value is carried **verbatim** in the
  core codec's vocabulary (`core/codec`, pi field names, camelCase).
  The gateway serializes those with the codec it already has; clients
  treat them as a nested document.
- Envelope decoding is strict: `v` must be `1`; `cmd`/`event` and the
  command `id` must be present. Unknown `cmd`/`event` **names** are
  tolerated: a server answers an unknown cmd with `error`
  (`unsupported`); a client ignores an unknown event, keeping its raw
  body. Unknown **fields** inside known bodies are ignored by both
  sides (forward compatibility within v1: new optional fields may be
  added; nothing may be removed or change meaning).
- `id` is client-assigned, non-zero, unique per connection.
- `seq` is a per-session, gateway-assigned, strictly increasing
  sequence over the **durable event stream**: `entry`, `op_transition`,
  `usage`, `escalation`, `strand_result`. These are rebuildable from
  storage scans and replayable. `snapshot`, `stream_delta`,
  `tool_output`, and `error` are connection-scoped and never carry
  `seq`.
- Every command receives exactly one reply on the issuing connection —
  an event with `reply_to` set (table below), or `error` with
  `reply_to` on failure. Reply events that are also durable-stream
  events (e.g. the `entry` acking a `prompt`) are broadcast to all
  connections with their `seq`; only the issuing connection's copy
  carries `reply_to`.

### Reply table

| cmd            | success reply                              |
|----------------|--------------------------------------------|
| `subscribe`    | `snapshot` (mode `full` or `resume`)       |
| `catch_up`     | `snapshot` (mode `resume` or `full`)       |
| `prompt`       | `entry` (the appended user entry)          |
| `prompt_content` | `entry` (the appended user entry)        |
| `steer`        | `entry` (queued — see below)               |
| `follow_up`    | `entry` (queued — see below)               |
| `abort`        | `op_transition` (phase `cancel_requested`) |
| `approve`      | `escalation` (status `approved`)           |
| `deny`         | `escalation` (status `rejected`)           |
| `fork`         | `snapshot` (mode `strands`)                |
| `create_strand`| `snapshot` (mode `strands`)                |
| `navigate`     | `snapshot` (mode `strands`)                |
| `compact`      | `op_transition` (phase `compacting`)       |
| `context`      | `snapshot` (mode `context`, pending; final pushed) |
| `advisor_pending` | `snapshot` (mode `advisor_pending`)     |
| `models`       | `snapshot` (mode `models`)                 |
| `set_config`   | `snapshot` (mode `config`)                 |
| `schedules`    | `snapshot` (mode `schedules`)              |
| `schedule_cancel` | `snapshot` (mode `schedules`)           |

**Queued versus placed.** Not every `entry` reply describes an entry
that is in the tree. The `entry` acking a `steer` or a `follow_up` is
the **queued** case: the item is durable as a pending register and not
yet placed, so the nested entry carries the reserved entry id and the
message with no parent and a storage `seq` of `0`, and the envelope
carries no event `seq`. The placed entry broadcasts later — same entry
id, real parent, real storage seq, and an event `seq` of its own — when
the run consumes the item. Anything still queued when the run reaches a
terminal boundary is dropped instead — after an `abort`, or when the
run settles without ever reaching that item — and is never placed. A
client must therefore treat a queued ack as a pending marker keyed by
the reserved id, replaced by the broadcast that shares that id, and
must not assume the replacement arrives. The `entry` acking a `prompt`
is the **placed** case and carries both seqs.

## Subscription, catch-up, reconnect

A connection is scoped to one session by its first (and only)
`subscribe`:

- `subscribe {session, from_seq?}` — `from_seq` absent or `0`: reply is
  a **full snapshot** and live events follow. `from_seq > 0` (a
  reconnecting client that was at seq `from_seq - 1`): reply is
  `snapshot {mode: "resume", next_seq}`, then the durable events with
  `from_seq <= seq < next_seq` are **replayed in order with their
  original seqs**, then live events continue seamlessly. If the gateway
  cannot rebuild from `from_seq` (e.g. after a precise rewrite), it
  replies with a full snapshot instead; the client discards its state
  and rebuilds.
- `catch_up {from_seq}` — same resume semantics on an
  already-subscribed connection. Clients use it when they observe a seq
  gap (bus events are hints and may be dropped server-side; pulls are
  truth). Overlap is legal: clients deduplicate by `seq`.

The invariant the client test-suite enforces: across any number of
drops and reconnects, the client observes every durable event **exactly
once, in seq order**.

## Command bodies

- `subscribe` `{session: string, from_seq?: uint}`
- `catch_up` `{from_seq: uint}`
- `prompt` `{strand: string, text: string}` — start a run on an idle
  strand. Refused with `conflict` while the strand has a live op.
- `prompt_content` `{strand: string, content: [UserBlock]}` — start a run on
  an idle strand from one non-empty ordered list of the core codec's user
  blocks. Every block uses the core codec verbatim. An unknown block type,
  invalid base64 image, empty image MIME type, wrong field type, or empty list
  refuses the whole command as `bad_request`; no partial message is admitted.
  The gateway appends exactly one `UserMessage`, preserving block order.
  Older gateways see an unknown command and refuse it as `unsupported`.
- `steer` `{strand, text}` — inject into the live run (picked up at the
  next checkpoint). Refused with `conflict` when idle.
- `follow_up` `{strand, text}` — queue a turn to run after the live op
  settles.
- `abort` `{strand}` — cancel the strand's live op.
- `approve` `{escalation_id: string, grants: [Grant], action: string}` —
  both `grants` and `action` are **required**, and both are echoes of
  what the client actually displayed: the policy diff it drew, and the
  `action` digest it drew beside it. The server checks the pair against
  the record it is about to commit and refuses a mismatch with
  `stale_approval`, handing the record back rather than reconciling
  (see below). `grants` may be a subset of the denial's `wanted` —
  partial approval narrows the re-execution — and may never exceed it.
  `action` is the empty string exactly when the record names no action.
  Non-pending escalations refuse with `not_pending`.

  An earlier revision made `grants` optional, absent meaning "everything
  this record wants", resolved when the commit ran. A pending record's
  denial is refreshed by whichever call currently holds the claim, so
  that resolved a diff the human never read; requiring the echo is what
  makes consent a statement about a specific widening of a specific
  action rather than about a record id.
- `deny` `{escalation_id}`
- `fork` `{strand, scope: "branch"|"tree", name?}` — the new strand
  appears in the `strands` snapshot reply.
- `navigate` `{strand, to_entry: entry-id}` — move the strand's leaf.
- `compact` `{strand, instructions?: string}`
- `create_strand` `{name?: string}`
- `models` `{}` — request the gateway's model catalogue; the reply is
  a `models` snapshot. The body is deliberately empty in v1.
- `set_config` `{strand?: string, config: object}` — gateway-defined
  keys; unknown keys are refused (`bad_request`), never ignored. The
  defined keys: `queue_mode` (`"consume_all"`|`"one_at_a_time"`) and
  `tool_execution` (`"sequential"`|`"parallel"`) are session-wide run
  settings; `model_name` (a catalogue name from the `models` listing —
  the gateway resolves it, an unknown name is refused) switches the
  named strand's model, or every strand's when `strand` is absent;
  `model` (`{provider, model_id}`), `thinking_level`, and
  `active_tools` require a `strand` and set that strand's durable
  configuration directly. `add_directory` (`{path: string, access: "read" |
  "write"}`) adds an existing directory to this session's filesystem access.
  It must be the only key, with no `strand`. The gateway requires owner or
  operator authority, resolves the canonical directory, rejects protected
  roots, and commits the merged additions atomically. The reply and later
  config readbacks carry `directories: [{path, access}]`; a failed readback
  carries `directories_error` instead. Additions survive reopening the same
  session. An existing process keeps its captured authority. See
  [protocol 040](../../protocol-change/040-session-directory-access.md).
- `schedules` `{}` — list every schedule this session holds; the reply
  is a `schedules` snapshot. The body is deliberately empty: there is
  nothing to scope, because an operator watching a session watches all
  of it. A gateway with no scheduling plane answers an empty listing
  (`protocol-change/013`).
- `schedule_cancel` `{target: string, name: string}` — retire one
  **model-created** schedule. Both fields are required: `{target, name}`
  is a schedule's identity in every durable key it owns, so a cancel
  that guessed a target would name a different clock. On success the
  reply is the `schedules` snapshot *as it stands after the cancel*, so
  one round trip both acts and re-renders. Naming an operator
  `[[schedule]]` is refused with `conflict` — a table is configuration,
  edited in the file and picked up on restart, and has no durable cell
  to remove. Naming nothing live is refused with `bad_request`; a name
  never used and a name already cancelled are the same absence. A
  gateway with no scheduling plane refuses with `unsupported`, never an
  empty success.

### Advisor nudge queue observation

`advisor_pending` takes `{}` and requires ordinary session-read authority. It
answers a `snapshot` with `{mode: "advisor_pending", board}`, where the board is
`{strand, observed_at_ms, pending: [string], total}`. `pending` holds the nudges
the advisor has queued, oldest first and exactly as queued, and `strand` names
the strand whose next run start folds them in — there is one advisor per session
and one primary it advises, which is why the command takes no scope. `total` is
how many were waiting; it never falls below the number of rows sent. The nudge
texts are model-written display data, so a client sanitises terminal controls
before drawing them.

The board needs no omission field: the emission guard admits at most eight
nudges totalling four kilobytes, so the whole queue fits. The read never drains
the queue — that belongs to the primary's run start — so a client may call it
repeatedly and must not treat the board as delivery. An absent guard cell is an
empty board, which is a session whose advisor has nothing waiting; a store that
will not answer, or a cell the guard's decoder rejects, is `unavailable` rather
than an empty success. A gateway that does not know the command refuses it with
`unsupported`. [Protocol 039](../../protocol-change/039-advisor-pending-observation.md)
has the whole decision.

### Current context observation

`context` takes `{strand: string}` and requires ordinary session-read authority.
It acknowledges `{mode: "context", board: {status: "pending", request_id}}`.
The final pushed board keeps `request_id`, has no `reply_to`, and reports either
`ready` estimates or an explicit `failed` reason. It shares the worktree read's
bounded worker pool and deadline. [Protocol 030](../../protocol-change/030-context-observation.md)
defines the complete board, compaction accounting, and independent component
estimates. This optional command never invokes a provider or context hook.

## Event bodies

### `snapshot`

`{mode, session?, next_seq?, strands?, entries?, escalations?, usage?,
config?, models?, schedules?}`

- `mode: "full"` — `session`, `next_seq`, `strands`, `entries` (recent
  window, oldest first, each in the `entry` body shape), `escalations`
  (pending only), `usage` (session running total, core codec `Usage`,
  camelCase). The client rebuilds from scratch.
- `mode: "resume"` — `next_seq` only; replay follows (see above).
- `mode: "strands"` — `strands` only (full replacement list).
- `mode: "config"` — `config` only (the effective config object; it
  carries the defined `set_config` keys, plus `model_name` when the
  strand's model identity is one the catalogue knows).
- `mode: "models"` — `models` only: the model catalogue, one row per
  entry, `{name, dialect, model_id, roles: [role], active: [role]}`.
  `name` is the handle `set_config`'s `model_name` accepts; `dialect`
  is `"anthropic"` or `"openai"` (open set — display unknown values
  verbatim); `roles` are the roles whose fallback chain lists the
  model and `active` the subset it currently resolves for (both always
  present, possibly empty). A gateway with no configured catalogue
  answers an empty list.
- `mode: "schedules"` — `schedules` only: every schedule the session
  holds, one row per schedule, `{name, target, owner, when, wake,
  fired, body}`. Every field is always present. `name` and `target` are
  the pair `schedule_cancel` names, and together they are the
  schedule's durable identity. `owner` is the string a client renders:
  `"operator"` for a `[[schedule]]` table, otherwise the name of the
  strand that created the schedule. `when` is the gateway's own
  rendering of the timing (an open string — display it verbatim, never
  parse it). `wake` is `true` when a fire may start a fresh run on an
  idle target and `false` when it may only steer one already open.
  `fired` counts the occurrences already spent. `body` is the text one
  fire injects and — like every field of a schedule a model created —
  is untrusted display data, so a client sanitises it before it reaches
  a terminal, as the `escalation` section's rendering rules require.
  Rows are ordered: every operator schedule first, then every
  model-created one. A gateway with no scheduling plane answers an
  empty list.

Strand: `{id, name?, leaf?: entry-id, live_op?: {op, phase}}`.

### `entry`

`{strand: string, entry: <core codec entry, verbatim>}` — one appended
entry. The nested entry is exactly what `core/codec.encode_entry`
produces (`id`, `parentId`, `seq`, `timestamp`, `type:
message|compaction|branch_summary|custom`, then per-type fields;
messages discriminate on `role: user|assistant|toolResult|custom`).
Note the nested `seq` is the **storage** seq, distinct from the
envelope's event seq.

### `held_input_returned`

`{strand, id, kind, text, attachment_count}` — pushed, uncorrelated
(no `reply_to`): the daemon is draining and returns a prompt it was
holding for a busy strand to the connection that submitted it, unsent.
This is a custody return, not a rejection; the submission it undoes was
acknowledged `queued` long before. The held queue is memory-only, so
this event is the only surviving copy of the text — a client is
expected to restore it as a local draft (`text` is the complete
submitted text, not the queue board's clipped preview;
`attachment_count` counts image blocks the body cannot carry, which the
client must keep beside the restored draft). `id` matches the `queued`
acknowledgement's item identity; `kind` is the item's order spelling
(`"queue"` or `"steer"`). See protocol-change/038.

### `op_transition`

`{op: string, strand: string, phase: string}` — a display label (the
`op.state` register is the truth). Defined labels: `starting`,
`assistant`, `tools`, `compacting`, `awaiting_deferred`,
`failure_drain`, `cancel_requested`, `done`. The set is open; clients
display unknown phases verbatim.

### `stream_delta`

`{strand, op, ephemeral: true, kind: "text"|"thinking"|"tool_call",
text?, call_id?, tool_name?, arguments_fragment?}` — live streaming
fragments, `ephemeral` always `true`, never persisted, never seq'd,
never replayed; wholly superseded by the settled `entry` for the same
`op`. `text` carries `text`/`thinking` fragments;
`call_id`/`tool_name`/`arguments_fragment` carry `tool_call` fragments
(`arguments_fragment` is a fragment of the arguments JSON, not
necessarily parseable alone).

### `tool_output`

`{strand, op, step, source_index, ephemeral: true, stream:
"stdout"|"stderr", tail, total_bytes}` — the rolling tail of a running tool call's output
(`protocol-change/031`): `ephemeral` always `true`, never persisted,
never seq'd, never replayed, pushed unsolicited to every subscribed
connection while the call runs. `tail` is the whole retained window of
one stream after its latest chunk — at most 4 KiB, beginning and ending
on a character boundary, empty for output that is not UTF-8 — so a
client *replaces* what it shows for `{op, step, source_index, stream}`
rather than appending, and a dropped frame costs nothing the next one
does not restate. `source_index` is the call's index within its step,
which is what keeps two printing calls of one batch apart.
`total_bytes` is how much the stream has carried in all, which is what
tells a client the window is a tail and not the whole output.
Wholly superseded by the settled tool-result `entry` for the same `op`.

### `usage`

`{strand, op?, usage: <core codec Usage, verbatim>}` — one ledger
append (`input`, `output`, `cacheRead`, `cacheWrite`, `cacheWrite1h?`,
`reasoning?`, `totalTokens`, `cost: {input, output, cacheRead,
cacheWrite, total}`). Clients accumulate onto the snapshot baseline.

### `escalation`

`{escalation_id, op, strand, status:
"pending"|"approved"|"rejected"|"consumed", tool?, action?, preview?,
asked?, denial?}`

`op` and `strand` are the record's own call scope — the operation and
strand the denial was raised for. They are empty together exactly when
the record names no call (an escalation raised out of band); they are
never inferred from which strand happens to be busy.

`tool`, `action` and `preview` describe the **action** an approval would
authorize, as opposed to the policy diff it would authorize it under:
the tool's name, a stable digest of the call's effective arguments, and
a bounded rendering of those arguments. `asked` counts the questions the
record has put to a human — one for the raise that opened it, one more
for each re-opening.

All four are additive within v1 and each is omitted when it says
nothing, so a record raised through a door that names no action is
byte-identical to one written before the fields existed. A reader treats
an absent `tool`/`action`/`preview` as the empty string and an absent
`asked` as `0`; such a record must still render and must still be
approvable, with `action: ""` as its echo. A field that is *present* and
of the wrong type is a malformed body, not an absent one.

`action` is compared for equality and never interpreted. `preview` is
bounded (2 KB in this harness) and carries the harness's own truncation
marker — `… [2,048 of 41,203 bytes]` — when the arguments did not fit.

#### Rendering the preview (normative for every client)

`preview` is **model-controlled untrusted display data**, shown inside
the one prompt whose purpose is to be answered truthfully. A client that
prints it raw has handed the model a forgery primitive: a `bash` command
line carrying ANSI sequences can clear the screen, address the cursor
over the client's own words, and repaint a different question above the
approve/deny it is about to be answered with. This section binds any
client, not only the reference TUI; the protocol can state the rule but
cannot enforce it, which is the point of stating it here.

1. **Neutralise, do not strip.** Escape every C0 control (`U+0000`–
   `U+001F`, ESC above all), `U+007F`, every C1 control (`U+0080`–
   `U+009F`), and the bidirectional formatting characters (`U+200E`,
   `U+200F`, `U+202A`–`U+202E`, `U+2066`–`U+2069`) into a visible form.
   Dropping a byte hides that it was there; `npm install left-pad` and
   `npm install\b\b\b\b evil` must not print identically. Invalid
   UTF-8 becomes `U+FFFD`.
2. **Fence it.** The preview is rendered in a block visually separated
   from the client's own words, so nothing inside it can be read as
   chrome.
3. **Bound it on screen.** An unbounded block of model-authored text can
   push the wanted lines and the decision keys out of the viewport,
   which forges a prompt as effectively as a cursor move does.
4. **Always name the tool, and always say the preview is a window.**
   Print `tool` even when it is empty — "this record names no tool" is
   something the person deciding needs to know, and a silently missing
   line reads as an ordinary prompt. Render the truncation marker when
   the preview carries one, and state the size the client holds
   regardless: the approval binds the whole action through `action`,
   while the screen shows at most a 2 KB window of it.

`denial` is present when `status` is `"pending"` (and in snapshots):
`{reason: string, source: "policy"|"execution", enforcement?:
[string], wanted: [Grant]}` — the exact widening that would satisfy the
denial, mirroring `broker/escalation.Denial`. The UI shows `wanted`
verbatim; approvals answer this diff and nothing wider.

Grant (mirrors `broker/policy.Grant`), discriminated by `type`:

- `{type: "writable_root", path}`
- `{type: "readable_root", path}`
- `{type: "network", network: {mode: "off"|"proxy"|"full", allow?:
  [host-glob], deny?: [host-glob], proxy?: string}}` (`deny` is optional
  and is sent only when it names a host)
- `{type: "env", name}`
- `{type: "limit", field: "cpu_seconds"|"wall_seconds"|"mem_bytes"|
  "pids"|"fsize_bytes"|"output_bytes", value: int}`
- `{type: "scratch", scratch: {mode: "tmpfs"|"path", path?}}`

Grants echo back byte-comparable on `approve`; the gateway matches them
structurally against `wanted`.

**A refused `approve`.** When the echoed `grants` or `action` are not
the record's own, the reply is `error` with code `stale_approval`, and
its `details` carry the record as the server now holds it:

```json
{"escalation": {"escalation_id": "esc-1", "op": "op-1", "strand": "main",
                "status": "pending", "tool": "bash", "action": "...",
                "preview": "...", "asked": 2, "denial": {...}}}
```

The body under `escalation` is exactly an `escalation` event body. The
command had no effect — the record is untouched and still pending — and
a client re-renders its prompt from these details and asks again. The
check and the commit are made against one read of the record, at the
register seq that read saw, so a claim landing in between loses the
commit rather than passing unseen.

### `strand_result`

`{strand, op, status: "done"|"aborted"|"failed", error?: {code,
message}}` — the strand's operation settled terminally.

### `error`

`{code, message, details?}` — with `reply_to`: the command failed; the
command had no effect. Without `reply_to`: a connection-scoped fault.
Defined codes: `bad_request`, `unknown_session`, `unknown_strand`,
`unknown_escalation`, `not_pending`, `stale_approval`, `conflict`,
`unsupported`, `internal`. Open set; clients display unknown codes.

## Open questions for the gateway

The fixtures pin everything above; these are the known gaps this
document does not yet decide.

1. **Local auth transport** — unix-socket peer credentials imply a
   `ws+unix` dial path; the TUI currently dials TCP only. Decide the
   local endpoint shape.
2. **`set_config` keys** — answered above (the "Command bodies" entry
   is normative): `queue_mode`, `tool_execution`, `model_name`,
   `model`, `thinking_level`, `active_tools`, `add_directory`. The set stays
   gateway-extensible; the TUI still passes an opaque object. Still
   open within this item: per-role switching (`model_name` moves a
   strand's — or every strand's — model, not one role's chain).
3. **Event seq durability** — catch_up across gateway restarts
   requires the seq assignment to be rebuildable from `scan_*`; confirm
   whether entry/usage events reuse storage seqs or a materialized
   gateway stream (this doc assumes the latter, one unified stream).
4. **Transcript paging** — snapshots carry a recent-entry window only;
   a transcript-browser client needs a way to pull older entries
   (candidate: `catch_up` semantics over entry storage seqs, or a new
   command in v2).
5. **`strand_result` scope** — emitted for run operations; whether
   navigation/compaction also emit one (or only `op_transition`
   `done`) is open. The fake emits it for runs only.
6. **`follow_up` on an idle strand** — queue-or-refuse is open; the
   fake appends it like a prompt.
7. **`escalation` `consumed`** — assumed broadcast after the single
   re-execution begins; confirm timing against the broker's durable
   event order.


## Remembering an approval

The `approve` body accepts optional `scope: "once" | "session"`. Omission
preserves once-only approval. Session scope retains the required `action`,
`grants`, `escalation_id` and `expected_seq` echoes. Unknown scopes are rejected.
Only owner/operator connections may submit a decision.

Session approval requires every echoed grant to be a canonical readable or
writable path, or full network access. Env, limits, scratch and other network
modes are refused for this scope. The validated echoed subset is merged into
reserved `fact.custom/client/permission_grants` atomically with the approval,
under expectations for both records. A conflict saves no authority and approves
nothing. Later tool dispatches capture these grants; session reopen preserves
them. Exact file grants do not become directory grants. See protocol 041.


## Governed evolution controls

Protocol-change 068 adds command `evolution` with an object body
`{"action":"...","arguments":{...}}`. The closed action vocabulary is
`catalogue`, `inspect`, `evidence`, `status`, `approve`, `revoke`, `select`,
`rollback`, `admit_tasks` and `mark_outcome`. The correlated response is a
snapshot with mode `evolution`; native validation failures use the existing
command error. Connection authentication supplies the authority and principal.
Payloads cannot mint either. Observers may use the four read actions only.

`inspect` names `candidate_id`; `evidence` names `evidence_id`. A small verified
canonical envelope is returned whole. A large one returns its verified
`identity`, `encoding: "base64"`, `total_bytes`, `offset_bytes`,
`fragment_base64` and `next_offset_bytes` (null at the end). The next request
uses that byte offset. Join exact bytes before decoding UTF-8 JSON; do not treat
a fragment as a partial candidate or clipped evidence.

`approve` names candidate and evidence. `select` and `rollback` also name
`expected_generation`, `reason` and an exact `request_id`; a session extension
may supply `deadline_ms` from 1 through 120000. Queued admission returns before
staging. `status` with the same request ID distinguishes waiting work, durable
commit and completed publication; `committed` can precede publication, and a
missing acknowledgement cannot prove that selection failed. Reusing a request
ID for different arguments refuses. Global prompt/program selections require
owner authority, while a session operator controls their own session extension.

`admit_tasks` captures version-one task objects with fixed initial and expected
file maps under native ownership. `mark_outcome` names an actual settled
assistant entry in this session and `succeeded` or `failed`; it cannot mark a
foreign session or accept a model-authored authority field. Task and outcome
facts are reserved from model mutation. The operator CLI forwards these typed
controls to the already resident session; it does not open a new one.

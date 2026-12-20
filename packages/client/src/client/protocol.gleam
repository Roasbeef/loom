//// The Part 1.6 client protocol: the frozen websocket envelope plus the
//// normative body shapes from `packages/client/protocol.md`, as plain
//// Gleam values with total codecs over `core/json`.
////
//// The envelope is frozen by the implementation spec (Part 1.6); the
//// bodies are pinned by the golden fixtures under
//// `packages/client/testdata/protocol/`, which this package's
//// conformance test decodes and re-encodes byte-for-byte. Changing
//// either side is a protocol change (`protocol-change/NNN.md`), never
//// silent drift.
////
//// Vocabulary rules (protocol.md "Conventions"):
////
//// - Gateway-defined field names are `snake_case`. Values that already
////   have a durable JSON form in the harness — entries, messages, usage
////   — are carried **verbatim** in `core/codec`'s vocabulary (pi field
////   names, camelCase), so this module encodes them with the codec the
////   harness already has.
//// - Envelope decoding is strict: `v` must be `2`; `cmd`/`event` and
////   the command `id` must be present. Unknown `cmd`/`event` *names*
////   are tolerated as data (`UnknownCommand` / `UnknownEvent`) so the
////   receiver can answer in-band; unknown *fields* inside known bodies
////   are ignored (forward compatibility within v2).
//// - Everything here is pure and total: malformed input yields a
////   `ProtocolFault` value, never a crash.
////
//// ## Flow
////
//// `decode_command` → `decode_command_body`, and `encode_event` →
//// `event_value` → `event_body`, with `encode_command` and `decode_event`
//// as the mirror pair
////
//// 1. `decode_command` reads one text frame: `envelope_fields` and
////    `check_version` enforce the strict envelope, then
////    `decode_command_body` dispatches on the command name into the per-command body
////    readers, answering a `ProtocolFault` rather than crashing.
//// 2. `encode_command` is the client's half: `command_body` names the command
////    and its body, and the envelope wraps them.
//// 3. `encode_event` is the server's half: `event_value` wraps what
////    `event_body` renders, with `encode_snapshot`, `encode_entry_record` and
////    `encode_escalation` for the structured bodies.
//// 4. `decode_event` reads a pushed event through `decode_event_body`, with
////    `decode_snapshot` and `decode_entry_record` for the structured bodies.
//// 5. Entries and messages cross through `wire_entry`/`codec_entry`, which
////    adapt the core codec's vocabulary to the fixtures, and `to_wire_text`
////    prints floats the way the fixtures do.
//// 6. `encode_grant` and `decode_grant` carry the policy grants that ride
////    inside approval bodies.
////
//// ## Where the wire form and `core/codec` disagree
////
//// The golden fixtures pin three details the core codec renders
//// differently, and the wire form follows the fixtures (this module
//// adapts in both directions, so the rest of the harness keeps the
//// codec's canonical form):
////
//// - assistant `toolCall` blocks nest the call under a `toolCall` key
////   (`{"type":"toolCall","toolCall":{...}}`) where the codec inlines
////   its fields;
//// - `thinking` blocks always carry `redacted` (the codec omits the
////   default `false`);
//// - floats print in Go's positional style (`0.00027`), where the
////   BEAM's shortest form is scientific (`2.7e-4`) — see
////   `to_wire_text`.
////
//// ## Flow
////
//// `encode_event` calls `event_value`, then `event_body` for the wire body.
//// `decode_event` checks the envelope and calls `decode_event_body`.
//// `GoalChanged` has no board payload in either direction.
//// `encode_command` and `decode_command` own the opposite command direction.
//// The goal read is a command; its board is the correlated response.

import broker/policy.{type Grant}
import core/codec
import core/corruption.{type CorruptionReport}
import core/entry.{type Entry}
import core/ids
import core/json.{type JsonValue}
import core/message.{type Usage, type UserBlock, UserImage, UserText}
import core/origin
import gleam/bit_array
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import json_codec
import session_view/btw
import session_view/remote_agent.{type RemoteAgent}
import session_view/remote_usage.{type RemoteUsage}
import storage/catalogue

/// The one protocol version this gateway speaks. A different `v` on the
/// wire is a refused frame, never tolerated drift.
pub const version = 2

/// Why a frame was refused. Every constructor is data the receiver can
/// answer in-band; nothing here crashes a connection process.
pub type ProtocolFault {
  /// The frame is not a well-formed JSON document.
  MalformedFrame(report: CorruptionReport)

  /// The envelope is malformed: wrong `v`, missing `cmd`/`event`,
  /// missing or non-positive command `id`. `id` carries the command id
  /// when one was readable, so the answer can still say `reply_to`.
  BadEnvelope(reason: String, id: Option(Int))

  /// The envelope was well-formed but a known command's body was not.
  BadBody(id: Int, cmd: String, reason: String)
}

// --- commands (client → server) -------------------------------------------

/// What a fork command copies. Both scopes currently fork **in place** —
/// a new strand cursor over the shared tree — because the protocol's
/// reply (a `strands` snapshot of this session) can only name strands of
/// the subscribed session; `session/repo.fork` into a separate session
/// file is not reachable through the conversation protocol (see the module doc of
/// `client/gateway`).
pub type ForkScope {
  /// Fork the source strand's branch.
  ScopeBranch

  /// Fork the whole tree.
  ScopeTree
}

/// One decoded client command body.
///
/// Constructor invariants mirror protocol.md's command table: strand and
/// session names are non-empty as sent (emptiness is a semantic check
/// the gateway answers in-band, not a decode failure); `Approve.grants`
/// and `Approve.action` are the echo of what the client rendered, both
/// required on the wire; `UnknownCommand` carries any well-formed
/// envelope whose `cmd` name this build does not know — the server
/// answers it with `error` (`unsupported`).
pub type Command {
  /// Grants exactly one response from the current bounded transfer.
  SnapshotNext(snapshot_id: String, index: Int)

  /// Requests one ascending bounded history page, not the whole parent tree.
  History(after_seq: Int, before_seq: Int)

  /// Requests one bounded page of a strand's ancestry: the records on the path
  /// from `from`, an entry's identity, down its parent links, newest first by
  /// the page's own order and at most one hundred, and nothing another strand
  /// wrote between them. A client names a strand by its leaf and pages by the
  /// parent of the oldest record it holds (protocol-change/072).
  HistoryLineage(from: String)

  /// Reads up to eight exact escalation cells, including resolution authors.
  EscalationsGet(ids: List(String))

  /// Reads the session's newest decided approvals, with their authors, so a
  /// page that opened after a decision draws the same row as one that saw it
  /// made. The body carries nothing; the server chooses the window.
  EscalationsDecided

  /// Scope the connection to a session and start the event stream.
  Subscribe(session: String, from_seq: Option(Int))

  /// Re-request durable events from a seq on the subscribed session.
  CatchUp(from_seq: Int)

  /// Start a run on an idle strand.
  Prompt(strand: String, text: String)

  /// Start a run on an idle strand from ordered user content blocks.
  PromptContent(strand: String, content: List(UserBlock))

  /// Inject into the live run at the next checkpoint.
  Steer(strand: String, text: String)

  /// Queue a turn to run after the live operation settles.
  FollowUp(strand: String, text: String)

  /// Reads complete text of one input still held by this principal.
  QueuedInputGet(strand: String, id: String)

  /// Removes one held revision before runtime admission.
  RemoveQueuedInput(strand: String, id: String, expected_revision: Int)

  /// Replaces held text only if the original revision has not changed.
  EditQueuedInput(
    strand: String,
    id: String,
    expected_revision: Int,
    text: String,
  )

  /// Cancel the strand's live operation.
  Abort(strand: String)

  /// Approve a pending escalation. `grants` is the policy diff the
  /// client displayed and `action` the action digest it displayed
  /// beside it; the gateway checks both against the record it is about
  /// to commit and refuses a mismatch (`code_stale_approval`) rather
  /// than reconciling one. `grants` must additionally be a subset of
  /// the denial's wanted diff — an approval may narrow what was asked
  /// for, never widen it — and `action` is the empty string exactly
  /// when the record names no action.
  Approve(
    escalation_id: String,
    grants: List(Grant),
    action: String,
    expected_seq: Int,
  )

  /// Approve the exact pending request and remember its path/network grants.
  ApproveForSession(
    escalation_id: String,
    grants: List(Grant),
    action: String,
    expected_seq: Int,
  )

  /// Reject a pending escalation.
  Deny(escalation_id: String, expected_seq: Int)

  /// Fork a strand; the new strand appears in the `strands` reply.
  Fork(strand: String, scope: ForkScope, name: Option(String))

  /// Move a strand's leaf to an entry.
  Navigate(strand: String, to_entry: String)

  /// Run a standalone compaction on a strand.
  Compact(strand: String, instructions: Option(String))

  /// Create a fresh strand.
  CreateStrand(name: Option(String))

  /// Request the model catalogue; answered by a `models` snapshot.
  ListModels

  /// Reads one bounded page of operator-invocable skill metadata.
  ListSkills(offset: Int)

  /// Reads a bounded, current blackboard view for one strand.
  NotesGet(strand: String)

  /// Captures a bounded owner-only observation of the worktree.
  WorktreeDiffGet

  /// Reads the bounded live job roster of one strand.
  LiveJobsGet(strand: String)

  /// Reads the stored summarizer labels of up to thirty-two named blocks
  /// (protocol 050). Each block is an entry id and the block's index in
  /// that entry's message content; a block with no stored label is simply
  /// absent from the reply.
  BlockSummariesGet(blocks: List(SummaryBlock))

  /// Reads the advisor's undelivered nudge queue without draining it.
  ///
  /// Deliberately empty-bodied. A session has one advisor and one primary
  /// it advises, so there is nothing to scope: a strand argument could
  /// only repeat the answer or contradict it.
  AdvisorPendingGet

  /// Pins or replaces the session's goal (protocol 044). The objective
  /// is the operator's text; `token_budget` is a required positive
  /// number of primary tokens, because v1 has no unbounded goals — the
  /// loop's other bounds are harness constants, not operator choices.
  GoalSet(
    objective: String,
    token_budget: Int,
    /// The check to pin with the objective, or `None` to leave whatever
    /// check the goal already carries (protocol 044 §8).
    check: Option(String),
  )

  /// Sets or clears the check the harness runs before each goal feed,
  /// without touching the objective.
  ///
  /// Its own command rather than a `goal_set` argument because `goal_set`
  /// with an unchanged objective is defined as a refresh, and a refresh
  /// clears the loop's bound counters and its phase: an operator who wants
  /// the reviewer to start seeing `make check` should not have to reset the
  /// loop to ask for it. An absent or empty `command` clears the check.
  GoalCheck(command: Option(String))

  /// Reads the session's goal without touching it. Answered by a
  /// `goal` snapshot; a session with no goal answers an empty board
  /// rather than a refusal, because "nothing pinned" is a real state.
  GoalGet

  /// Clears the goal whatever its status.
  GoalClear

  /// Holds the goal. Pausing a paused goal is a committed no-op.
  GoalPause

  /// Continues a held or tripped goal. A complete goal refuses, because
  /// completion is the reviewer's verdict, not a status to undo.
  GoalResume

  /// Observes one strand's context without running hooks or a model.
  ContextGet(strand: String)

  /// Reads one page of the transcript of a child that runs on another
  /// orchestrator (protocol-change/090). `child` is the child's strand name
  /// there, as the session's `remote_children` lists it, and `before` is the
  /// sequence the page reads below, zero for the newest page. The reply is a
  /// pending `child_history` board, and the page or the failure is pushed.
  ChildHistoryGet(child: String, before: Int)

  /// An attachment-local side query, never a main operation.
  Btw(strand: String, action: btw.Action)

  /// Change gateway-defined configuration keys.
  SetConfig(strand: Option(String), config: JsonValue)

  /// Reads the session's model role profile and the profile names the
  /// daemon's configuration defines, answered by a `profile` snapshot
  /// (protocol-change/082). Empty-bodied: a session has one profile, so there
  /// is nothing to scope.
  ProfileGet

  /// Switches the session's saved model role profile and restarts the session
  /// to apply it. `None` is the configuration's default roles. The reply is a
  /// `profile` snapshot, and the connection closes when the restart begins.
  ProfileSet(profile: Option(String))

  /// Inspects or governs an immutable evolution candidate. The authenticated
  /// binding supplies authority; the body cannot name an operator identity.
  Evolution(action: String, arguments: JsonValue)

  /// List every schedule this session holds — the operator's
  /// `[[schedule]]` tables and the strands' own — answered by a
  /// `schedules` snapshot. Read-only, and deliberately empty-bodied:
  /// there is nothing to scope, because an operator watching a session
  /// is watching all of it (`protocol-change/013`).
  ListSchedules

  /// Retire one model-created schedule, named by the strand it fires
  /// onto and its own name — the pair that *is* a schedule's identity
  /// in every durable key. An operator's `[[schedule]]` is refused
  /// (`code_conflict`): a table is configuration, edited in the file
  /// and picked up on restart.
  CancelSchedule(target: String, name: String)

  /// Reads everything the session remembers for its own sake: the
  /// filesystem and network permissions and the exact-action consents an
  /// approval for the session left behind, each with who approved it and
  /// when. Answered by a `permissions` snapshot.
  ///
  /// Not a read an observer may make. The listing names principals and
  /// credentials, and it is the page an operator forgets from, so the
  /// gateway admits it exactly as it admits an approval
  /// (`protocol-change/073`).
  PermissionsGet

  /// Forgets remembered permissions, guarded by the sequence the listing
  /// carried. Answered by the fresh `permissions` snapshot, and refused
  /// (`code_conflict`) when the sequence moved or the target is already gone,
  /// in which case nothing was written.
  PermissionForget(target: ForgetTarget, expected_seq: Option(Int))

  /// Reads the standing-rule proposals a model has queued and the decisions
  /// already made on them. Answered by a `proposals` snapshot.
  ///
  /// Owner-only and not an observer's read, for the reason `PermissionsGet`
  /// is: the proposals are model-authored text a person is about to turn into
  /// a rule (`protocol-change/086`).
  ProposalsGet

  /// Approves or rejects one pending proposal. Answered by the fresh
  /// `proposals` snapshot, and refused (`code_conflict`) when the proposal
  /// was decided already. An approval that finds the rules file moved is not
  /// refused: the proposal is marked `stale`, nothing is written, and the
  /// snapshot shows it.
  ProposalDecide(id: String, decision: ProposalDecision)

  /// Reads the memory overview: what each run is handed of the workspace's
  /// memory, its notes, its approved rules and how many proposals wait.
  /// Answered by a `memory` snapshot.
  ///
  /// Owner-only and not an observer's read, for the reason `ProposalsGet`
  /// is: the rows are model-authored text and the rules are standing
  /// instructions (`protocol-change/087`).
  MemoryGet

  /// A well-formed envelope with an unknown command name, kept as data.
  UnknownCommand(cmd: String, body: JsonValue)
}

/// A person's answer to a pending proposal.
pub type ProposalDecision {
  ProposalApprove
  ProposalReject
}

/// What a `permission_forget` names.
pub type ForgetTarget {
  /// One remembered filesystem or network permission, in the protocol's grant
  /// vocabulary as the listing carried it.
  ForgetGrant(grant: Grant)

  /// One remembered exact-action consent, by the identity the listing gave it.
  ForgetAction(id: String)

  /// Everything the session remembers.
  ForgetAll
}

/// One block a `block_summaries` read names.
///
/// Constructor invariants: `entry` is an entry id in canonical text form,
/// which the decoder checks with `core/ids.parse_entry_id`; `block` is a
/// nonnegative index into that entry's message content.
pub type SummaryBlock {
  SummaryBlock(entry: String, block: Int)
}

/// The most blocks one `block_summaries` read may name.
pub const max_summary_blocks = 32

/// One command envelope: the client-assigned id plus the command.
///
/// Constructor invariants: `id` is non-zero and unique per connection
/// (the decoder refuses a missing or non-positive id).
pub type CommandEnvelope {
  CommandEnvelope(id: Int, command: Command)
}

// --- events (server → client) ---------------------------------------------

/// A snapshot body, discriminated by `mode`. Field presence follows
/// protocol.md: `full` carries session, next_seq, strands, entries,
/// pending escalations, and the usage total; `resume` carries next_seq
/// only; `strands` and `config` carry their one field.
pub type Snapshot {
  /// The full rebuild-from-scratch snapshot.
  FullSnapshot(
    session: String,
    next_seq: Int,
    strands: List(Strand),
    entries: List(EntryRecord),
    escalations: List(EscalationRecord),
    usage: Usage,
    /// What the settled children on other orchestrators used, one entry for
    /// each orchestrator, and none for a session that has no such child
    /// (protocol-change/084, phase 2). The wire omits the field when the list is
    /// empty, and a client that does not know it ignores it.
    remote_usage: List(RemoteUsage),
  )

  /// A resume marker: replay of `from_seq <= seq < next_seq` follows.
  ResumeSnapshot(next_seq: Int)

  /// A full replacement strand list.
  StrandsSnapshot(strands: List(Strand))

  /// The effective config object.
  ConfigSnapshot(config: JsonValue)

  /// The model catalogue (the `models` command's reply).
  ModelsSnapshot(models: List(ModelInfo))

  /// A bounded skill catalogue page, without instruction bodies.
  SkillsSnapshot(board: JsonValue)

  /// Current note values and their captured revision, bounded for display.
  NotesSnapshot(board: JsonValue)

  /// Pending, ready, or failed owner-only worktree observation.
  WorktreeDiffSnapshot(board: JsonValue)

  /// Live job rows captured from the jobs actor.
  LiveJobsSnapshot(board: JsonValue)

  /// The advisor's queued nudges, observed without delivering them.
  AdvisorPendingSnapshot(board: JsonValue)

  /// The stored summarizer labels a `block_summaries` read found
  /// (protocol 050): `{summaries: [{entry, block, text}]}`.
  BlockSummariesSnapshot(board: JsonValue)

  /// The session's goal, observed without touching it (protocol 044).
  GoalSnapshot(board: JsonValue)

  /// Bounded asynchronous context accounting.
  ContextSnapshot(board: JsonValue)

  /// The session's children on other orchestrators, as their stubs stand
  /// (protocol-change/090). Pushed once when a client subscribes and again
  /// whenever a stub changes.
  RemoteChildrenSnapshot(children: List(RemoteAgent))

  /// A pending, ready or failed page of a remote child's transcript
  /// (protocol-change/090), with the request it answers.
  ChildHistorySnapshot(board: JsonValue)

  /// The requesting attachment's private side-conversation board.
  BtwSnapshot(board: JsonValue)

  /// A bounded catalogue observation or exact operator transition receipt.
  EvolutionSnapshot(board: JsonValue)

  /// Complete editable text and revision of one transient held input.
  QueuedInputSnapshot(board: JsonValue)

  /// Every schedule the session holds (the reply to both `schedules`
  /// and a successful `schedule_cancel`, so one reply re-renders a
  /// listing after a cancellation rather than two).
  SchedulesSnapshot(schedules: List(ScheduleInfo))

  /// What the session remembers (`client/permissions.board`): the reply to
  /// both `permissions` and a successful `permission_forget`, so one reply
  /// redraws the list after a forget.
  PermissionsSnapshot(board: JsonValue)

  /// The proposal queue (`client/proposals.board`): the reply to both
  /// `proposals` and `proposal_decide`, so one reply redraws the review
  /// list after a decision (protocol-change/086).
  ProposalsSnapshot(board: JsonValue)

  /// The memory overview (`client/memory_overview.board`): the reply to
  /// `memory_get` (protocol-change/087).
  MemorySnapshot(board: JsonValue)

  /// The session's model role profile and the profiles the configuration
  /// defines: the reply to both `profile_get` and `profile_set`
  /// (protocol-change/082). `switched` is present only in the reply to a
  /// switch, as the number of strands it moved, and its presence says the
  /// session is restarting to apply the profile.
  ProfileSnapshot(
    /// The profile the session routes by, or `None` for the default roles.
    current: Option(String),
    /// The profile names the configuration defines, sorted.
    available: List(String),
    /// How many strands a switch moved; `None` for a read.
    switched: Option(Int),
  )
}

/// One schedule as the protocol lists it.
///
/// Constructor invariants: `name` and `target` are the pair a
/// `schedule_cancel` names, and together they are the schedule's
/// durable identity; `owner` is the wire string a client renders —
/// `"operator"` for a `[[schedule]]` table, otherwise the owning
/// strand's name — and is deliberately *not* a two-variant type,
/// because "operator" and a strand called `operator` are told apart by
/// the host and never by a client; `when` is the host's own rendering
/// of the timing, an open string a client prints verbatim; `fired`
/// counts the occurrences already spent; `body` is the text each fire
/// injects.
///
/// `wake` says whether a fire may start a fresh run on an idle strand
/// (`WakesIdle`) or may only steer one already open (`SteersOnly`).
/// The wire carries it as a JSON boolean — the shape the model-facing
/// tool result already uses — and the boolean lives only in this
/// module's codec: a two-variant type here rather than a `Bool` field
/// keeps the polarity of the name out of every reader's head, which is
/// the rule `docs/gleam-style.md` Part III ("No naked `Bool`") states.
/// Its "frozen contract" escape would have permitted the `Bool`, since
/// this is a Part-1 field and changing it now costs a
/// `protocol-change/NNN.md`; `protocol-change/013` declined the escape
/// while the field was still being minted, which is the one moment the
/// choice is free.
pub type ScheduleInfo {
  ScheduleInfo(
    name: String,
    target: String,
    owner: String,
    when: String,
    wake: ScheduleWake,
    fired: Int,
    body: String,
  )
}

/// What a schedule's fire may do to a target that is idle when it
/// arrives. Mirrors `client/schedule.Wake`, kept separate because this
/// module decodes wire bodies from any client and must not depend on
/// the host's scheduling domain to do it.
pub type ScheduleWake {
  /// The fire may start a fresh run on an idle strand (wire `true`).
  WakesIdle

  /// The fire steers a run already open and holds when the strand is
  /// idle (wire `false`).
  SteersOnly
}

/// One catalogue entry as the protocol lists it.
///
/// Constructor invariants: `name` is the catalogue name `set_config`'s
/// `model_name` key accepts; `dialect` is `"anthropic"` or `"openai"`
/// (open set — clients display unknown dialects verbatim); `roles` are
/// the roles whose fallback chain lists this entry, and `active` the
/// subset it currently resolves for, both possibly empty.
pub type ModelInfo {
  ModelInfo(
    name: String,
    dialect: String,
    model_id: String,
    roles: List(String),
    active: List(String),
  )
}

/// One strand in a snapshot.
///
/// Constructor invariants: `id` is the strand's durable name; `leaf`
/// is an entry-id string when the strand has one; `live_op` pairs the
/// open operation's id with its display phase.
pub type Strand {
  Strand(
    id: String,
    name: Option(String),
    leaf: Option(String),
    live_op: Option(LiveOp),
  )
}

/// A strand's open operation and its display phase.
pub type LiveOp {
  LiveOp(op: String, phase: String)
}

/// One appended entry attributed to a strand. The nested entry is
/// exactly what `core/codec.encode_entry` produces; its nested `seq` is
/// the storage seq.
pub type EntryRecord {
  EntryRecord(strand: String, entry: Entry)
}

/// One escalation as the protocol carries it.
///
/// Constructor invariants: `status` is one of the four lifecycle names;
/// `denial` is present exactly when the record is pending (and in
/// snapshots of pending escalations). `op`/`strand` are the record's
/// own `CallScope` — the operation and the strand the denial was
/// raised for, read off the record and never inferred — and are empty
/// together exactly when the record names no call.
///
/// `tool`, `action` and `preview` are the action an approval would
/// authorize: the tool's name, a digest of its effective arguments,
/// and a bounded rendering of those arguments. All three are empty on
/// a record raised through a door that names no action, and on one
/// written before this field existed; a client must still render and
/// still be able to approve such a record.
///
/// `preview` is **model-controlled untrusted display data**. Every
/// client sanitises it before it reaches a terminal and fences it away
/// from the client's own words — protocol.md's `escalation` section is
/// the normative statement, and it binds any client, not just this
/// one. `action` is compared for equality and never interpreted.
///
/// `asked` counts the questions this row has put to a human: one for
/// the raise that opened it and one more for each re-opening. It is
/// `0` on a record written before it existed.
pub type EscalationRecord {
  EscalationRecord(
    escalation_id: String,
    op: String,
    strand: String,
    status: String,
    tool: String,
    action: String,
    preview: String,
    asked: Int,
    denial: Option(Denial),
    /// Durable question revision displayed to the answering human.
    seq: Int,
    /// Historical author of the winning decision, if any.
    origin: Option(message.Origin),
    /// The orchestrator the question was raised on, when it is not this one
    /// (protocol-change/089). A record with a placement is a child's request on
    /// another orchestrator, and its `escalation_id` is `<placement>/<id there>`.
    placement: Option(String),
    /// For a record with a placement: the part of `denial.wanted` that the
    /// spawner's approval ceiling admits, which is all an approval may carry.
    /// `None` on a record raised here when the session's
    /// profile has no `approval_ceiling`; with one it is the part the
    /// profile's ceiling admits.
    admitted: Option(List(Grant)),
  )
}

/// A structured denial: why, from where, and the exact widening that
/// would satisfy it, mirroring `broker/escalation.Denial`.
pub type Denial {
  Denial(
    reason: String,
    source: String,
    enforcement: Option(List(String)),
    wanted: List(Grant),
  )
}

/// A live streaming fragment. Ephemeral by definition: never persisted,
/// never seq'd, never replayed.
pub type DeltaKind {
  /// A text fragment (carried in `text`).
  TextKind

  /// A thinking fragment (carried in `text`).
  ThinkingKind

  /// A tool-call fragment (carried in `call_id`/`tool_name`/
  /// `arguments_fragment`).
  ToolCallKind

  /// The named provider request ended; no fragment payload is carried.
  EndKind
}

/// One decoded server event body.
///
/// Constructor invariants follow the protocol.md event sections;
/// `UnknownEvent` keeps the raw body of an event name this build does
/// not know, which a client ignores (tolerant reading).
pub type Event {
  /// Small transfer header; copied metadata arrives as credited fragments.
  SnapshotBegin(body: JsonValue)

  /// One bounded piece of a metadata or raw immutable entry record.
  SnapshotChunk(body: JsonValue)

  /// The fixed cut is complete within its explicitly advertised window.
  SnapshotEnd(body: JsonValue)

  /// A mutation was admitted or committed; this is not an execution result.
  MutationOutcome(body: JsonValue)

  /// Server-owned immutable attachment metadata, before snapshot transfer.
  AttachmentEvent(metadata: JsonValue)

  /// Complete transient roster; it never writes conversation entries.
  PresenceEvent(peers: List(JsonValue))

  /// The host queue changed; fetch its authoritative pending-input metadata.
  InputQueueChanged

  /// The hub is returning a held prompt to its submitter, unsent.
  ///
  /// This is a custody return rather than a rejection: the daemon is
  /// draining, so the hub can no longer promise the message will ever be
  /// admitted, and the client keeps it as a local draft to resubmit against
  /// the restarted daemon. `kind` is the held item's own order (`"queue"`
  /// for a turn admitted after the running one, `"steer"` for one that
  /// precedes it), and `attachment_count` counts image blocks the body
  /// cannot carry as text.
  ///
  /// An absent `reply_to` answers no command: the return is pushed, like
  /// every other notice, because the submission it undoes was acknowledged
  /// long before the drain.
  HeldInputReturned(
    strand: String,
    id: String,
    kind: String,
    text: String,
    attachment_count: Int,
  )

  /// A snapshot reply.
  SnapshotEvent(snapshot: Snapshot)

  /// One appended entry.
  EntryEvent(record: EntryRecord)

  /// A display-level operation phase change.
  OpTransitionEvent(op: String, strand: String, phase: String)

  /// A notice that the durable stream reached the envelope's `seq`, with
  /// no record attached (`protocol-change/018`).
  ///
  /// This is the pushed counterpart of `EntryEvent` and the rest of the
  /// durable stream: the record itself still travels the credited
  /// snapshot path, and a receiver that has not seen `seq` asks for it
  /// now rather than at its next idle refresh. Idempotent and
  /// order-free by construction — it carries the strand it landed on
  /// and nothing that depends on an earlier notice.
  CommittedEvent(strand: String)

  /// A live streaming fragment (`ephemeral` always true on the wire).
  StreamDeltaEvent(
    strand: String,
    op: String,
    /// Provider request identity; absent only on older recordings.
    generation: Option(String),
    kind: DeltaKind,
    text: Option(String),
    call_id: Option(String),
    tool_name: Option(String),
    arguments_fragment: Option(String),
  )

  /// The rolling tail of a running tool call's output (`ephemeral`
  /// always true on the wire; `protocol-change/031`). `tail` is the
  /// whole retained window of one stream after its latest chunk, so a
  /// receiver replaces what it shows for `{op, step, source_index,
  /// stream}` rather than appending, and a dropped frame costs nothing
  /// the next one does not restate. Wholly superseded by the settled
  /// tool-result `entry`.
  ToolOutputEvent(
    strand: String,
    op: String,
    step: String,
    source_index: Int,
    call_id: String,
    stream: OutputStream,
    tail: String,
    total_bytes: Int,
  )

  /// A summarizer label for a long reasoning block or a delivered advisor
  /// message (protocol 050). Pushed, never correlated. `text` is the
  /// summarizer's words, which a client shows as the summarizer's and
  /// never as the agent's.
  BlockSummaryEvent(subject: SummarySubject, text: String)

  /// The authoritative goal cell changed; subscribed peers re-read it.
  GoalChanged

  /// A proposal was queued or decided; subscribed peers re-read the queue.
  /// Carries no data, as `GoalChanged` carries none (protocol-change/086).
  ProposalsChanged

  /// The evolution catalogue, its selections or the session's transition queue
  /// changed; subscribed peers read the `board` again. Carries no data, as
  /// `ProposalsChanged` carries none (protocol-change/099).
  EvolutionChanged

  /// One usage-ledger append.
  UsageEvent(
    /// The strand whose request produced this row.
    strand: String,
    /// The operation owning the request, when present.
    op: Option(String),
    /// Request totals across every retained attempt.
    usage: Usage,
    /// The final attempt for context projection; None means no observation.
    last_usage: Option(Usage),
  )

  /// A bounded, unsolicited reading of one usage row.
  ///
  /// Its distinct wire name keeps older terminals from treating a pushed
  /// observation as another cumulative ledger append.
  UsageObservationEvent(
    /// The strand whose request produced this row.
    strand: String,
    /// The operation owning the request, when present.
    op: Option(String),
    /// Request totals observed from the durable ledger.
    usage: Usage,
    /// The final attempt, separately from cumulative consumption.
    last_usage: Option(Usage),
  )

  /// An escalation lifecycle change.
  EscalationEvent(record: EscalationRecord)

  /// A strand's operation settled terminally.
  StrandResultEvent(
    strand: String,
    op: String,
    status: String,
    error: Option(ResultError),
  )

  /// A command failure (with `reply_to`) or a connection-scoped fault.
  ErrorEvent(code: String, message: String, details: Option(JsonValue))

  /// A well-formed envelope with an unknown event name, kept as data.
  UnknownEvent(event: String, body: JsonValue)
}

/// Which of a running call's two output streams a `tool_output` frame
/// carries — `"stdout"` or `"stderr"` on the wire.
pub type OutputStream {
  /// The command's standard output.
  Stdout

  /// The command's standard error.
  Stderr
}

/// What a `block_summary` frame describes — `"block"` or `"stream"` in
/// the body's `subject` field.
pub type SummarySubject {
  /// Block `block` of the committed entry `entry`, whose label is also
  /// stored and can be read back with `block_summaries`.
  SummarizedBlock(entry: String, block: Int)

  /// The reasoning stream of the provider request `generation` — the
  /// identity a `stream_delta` carries — on `strand` in operation `op`.
  /// Nothing about it is stored.
  SummarizedStream(strand: String, op: String, generation: String)
}

/// The `{code, message}` of a failed strand result.
pub type ResultError {
  ResultError(code: String, message: String)
}

/// One event envelope. `reply_to` names the command this answers on the
/// issuing connection; `seq` is present exactly on durable-stream events
/// (`snapshot`, `stream_delta`, and `error` never carry one).
///
/// An absent `reply_to` answers no command. On the host fixture stream
/// that has always been a broadcast; since `protocol-change/018` it is
/// also what an authenticated socket's pushed frames carry — a
/// `committed` notice, a `stream_delta`, `presence`, `attachment`, or a
/// connection-scoped `error`. A receiver must accept such a frame in any
/// phase and must not correlate it with the request it has outstanding.
pub type EventEnvelope {
  EventEnvelope(reply_to: Option(Int), seq: Option(Int), event: Event)
}

/// Error codes protocol.md defines. The set is open; these constants
/// exist so the gateway and tests spell them once.
pub const code_bad_request = "bad_request"

/// The subscribed-to session is not the one this gateway serves.
pub const code_unknown_session = "unknown_session"

/// The named strand has no durable registers.
pub const code_unknown_strand = "unknown_strand"

/// No escalation with the named id is recorded.
pub const code_unknown_escalation = "unknown_escalation"

/// The escalation is not pending (or not approved, for consume).
pub const code_not_pending = "not_pending"

/// An `approve` echoed a policy diff or an action digest that is not
/// the record's own as the gateway read it. The record moved between
/// the render and the answer; the error's `details` carry the record
/// as it now stands, in the `escalation` event's body shape, so the
/// client re-renders and asks again.
pub const code_stale_approval = "stale_approval"

/// The command conflicts with the strand's live state.
pub const code_conflict = "conflict"

/// A queued message that cannot be edited while it waits
/// (protocol-change/135, section 10a). It can be removed and sent again.
pub const code_queued_input_locked = "queued_input_locked"

/// The command name is not supported by this gateway build.
pub const code_unsupported = "unsupported"

/// The gateway failed internally; the command had no effect.
pub const code_internal = "internal"

// --- command encoding ------------------------------------------------------

/// Encodes a command envelope as its canonical wire text (the byte form
/// the golden fixtures pin, modulo the values themselves).
///
/// ## Examples
///
/// ```gleam
/// assert protocol.encode_command(protocol.CommandEnvelope(
///     id: 5,
///     command: protocol.Abort(strand: "main"),
///   ))
///   == "{\"v\":1,\"id\":5,\"cmd\":\"abort\",\"body\":{\"strand\":\"main\"}}"
/// ```
///
pub fn encode_command(envelope: CommandEnvelope) -> String {
  let #(cmd, body) = command_body(envelope.command)
  to_wire_text(
    json.Object([
      #("v", json.Int(version)),
      #("id", json.Int(envelope.id)),
      #("cmd", json.String(cmd)),
      #("body", body),
    ]),
  )
}

/// Command body keeps this client operation’s decoding or state decision in one place.
fn command_body(command: Command) -> #(String, JsonValue) {
  // This match resolves command before the surrounding protocol step continues.
  // This match resolves command before the enclosing validation continues.
  case command {
    EscalationsDecided -> #("escalations_decided", json.Object([]))
    Evolution(action:, arguments:) -> #(
      "evolution",
      json.Object([
        #("action", json.String(action)),
        #("arguments", arguments),
      ]),
    )
    EscalationsGet(ids) -> #(
      "escalations_get",
      json.Object([
        #("ids", json.Array(list.map(ids, json.String))),
      ]),
    )
    SnapshotNext(snapshot_id, index) -> #(
      "snapshot_next",
      json.Object([
        #("snapshot_id", json.String(snapshot_id)),
        #("index", json.Int(index)),
      ]),
    )
    History(after_seq, before_seq) -> #(
      "history",
      json.Object([
        #("after_seq", json.Int(after_seq)),
        #("before_seq", json.Int(before_seq)),
      ]),
    )
    HistoryLineage(from:) -> #(
      "history_lineage",
      json.Object([#("from", json.String(from))]),
    )
    Subscribe(session:, from_seq:) -> #(
      "subscribe",
      object_of([
        #("session", Some(json.String(session))),
        #("from_seq", option.map(from_seq, json.Int)),
      ]),
    )
    CatchUp(from_seq:) -> #(
      "catch_up",
      json.Object([#("from_seq", json.Int(from_seq))]),
    )
    Prompt(strand:, text:) -> #("prompt", strand_text(strand, text))
    PromptContent(strand:, content:) -> #(
      "prompt_content",
      json.Object([
        #("strand", json.String(strand)),
        #("content", json.Array(list.map(content, codec.encode_user_block))),
      ]),
    )
    Steer(strand:, text:) -> #("steer", strand_text(strand, text))
    FollowUp(strand:, text:) -> #("follow_up", strand_text(strand, text))
    QueuedInputGet(strand:, id:) -> #(
      "queued_input",
      json.Object([#("strand", json.String(strand)), #("id", json.String(id))]),
    )
    RemoveQueuedInput(strand:, id:, expected_revision:) -> #(
      "remove_queued_input",
      json.Object([
        #("strand", json.String(strand)),
        #("id", json.String(id)),
        #("expected_revision", json.Int(expected_revision)),
      ]),
    )
    EditQueuedInput(strand:, id:, expected_revision:, text:) -> #(
      "edit_queued_input",
      json.Object([
        #("strand", json.String(strand)),
        #("id", json.String(id)),
        #("expected_revision", json.Int(expected_revision)),
        #("text", json.String(text)),
      ]),
    )
    Abort(strand:) -> #(
      "abort",
      json.Object([#("strand", json.String(strand))]),
    )
    Approve(escalation_id:, grants:, action:, expected_seq:) -> #(
      "approve",
      json.Object([
        #("escalation_id", json.String(escalation_id)),
        #("grants", json.Array(list.map(grants, encode_grant))),
        #("action", json.String(action)),
        #("expected_seq", json.Int(expected_seq)),
      ]),
    )
    ApproveForSession(escalation_id:, grants:, action:, expected_seq:) -> #(
      "approve",
      json.Object([
        #("escalation_id", json.String(escalation_id)),
        #("grants", json.Array(list.map(grants, encode_grant))),
        #("action", json.String(action)),
        #("expected_seq", json.Int(expected_seq)),
        #("scope", json.String("session")),
      ]),
    )
    Deny(escalation_id:, expected_seq:) -> #(
      "deny",
      json.Object([
        #("escalation_id", json.String(escalation_id)),
        #("expected_seq", json.Int(expected_seq)),
      ]),
    )
    Fork(strand:, scope:, name:) -> #(
      "fork",
      object_of([
        #("strand", Some(json.String(strand))),
        #("scope", Some(json.String(scope_to_string(scope)))),
        #("name", option.map(name, json.String)),
      ]),
    )
    Navigate(strand:, to_entry:) -> #(
      "navigate",
      json.Object([
        #("strand", json.String(strand)),
        #("to_entry", json.String(to_entry)),
      ]),
    )
    Compact(strand:, instructions:) -> #(
      "compact",
      object_of([
        #("strand", Some(json.String(strand))),
        #("instructions", option.map(instructions, json.String)),
      ]),
    )
    CreateStrand(name:) -> #(
      "create_strand",
      object_of([#("name", option.map(name, json.String))]),
    )
    Btw(strand:, action:) -> #(
      "btw",
      json.Object([
        #("strand", json.String(strand)),
        #("action", json.String(btw.action_name(action))),
        #(
          "text",
          // This match validates the input shape before constructing its result.
          json.String(case action {
            btw.Ask(text) -> text
            _ -> ""
          }),
        ),
      ]),
    )
    ContextGet(strand:) -> #(
      "context",
      json.Object([#("strand", json.String(strand))]),
    )
    ChildHistoryGet(child:, before:) -> #(
      "child_history",
      json.Object([
        #("child", json.String(child)),
        #("before", json.Int(before)),
      ]),
    )
    WorktreeDiffGet -> #("worktree_diff", json.Object([]))
    LiveJobsGet(strand:) -> #(
      "live_jobs",
      json.Object([#("strand", json.String(strand))]),
    )
    AdvisorPendingGet -> #("advisor_pending", json.Object([]))
    BlockSummariesGet(blocks:) -> #(
      "block_summaries",
      json.Object([
        #(
          "blocks",
          json.Array(
            list.map(blocks, fn(block) {
              json.Object([
                #("entry", json.String(block.entry)),
                #("block", json.Int(block.block)),
              ])
            }),
          ),
        ),
      ]),
    )
    GoalSet(objective:, token_budget:, check:) -> #(
      "goal_set",
      json.Object([
        #("objective", json.String(objective)),
        #("token_budget", json.Int(token_budget)),
        // Absent rather than null when the operator named none, because
        // absent is what the decoder reads as "leave the check alone" and
        // a null would have to mean the same thing twice.
        ..named_check("check", check)
      ]),
    )
    GoalCheck(command:) -> #(
      "goal_check",
      json.Object(named_check("command", command)),
    )
    GoalGet -> #("goal_get", json.Object([]))
    GoalClear -> #("goal_clear", json.Object([]))
    GoalPause -> #("goal_pause", json.Object([]))
    GoalResume -> #("goal_resume", json.Object([]))
    ListModels -> #("models", json.Object([]))
    ListSkills(offset) -> #(
      "skills",
      json.Object([#("offset", json.Int(offset))]),
    )
    NotesGet(strand:) -> #(
      "notes",
      json.Object([#("strand", json.String(strand))]),
    )
    SetConfig(strand:, config:) -> #(
      "set_config",
      object_of([
        #("strand", option.map(strand, json.String)),
        #("config", Some(config)),
      ]),
    )
    ProfileGet -> #("profile_get", json.Object([]))
    ProfileSet(profile:) -> #(
      "profile_set",
      object_of([#("profile", option.map(profile, json.String))]),
    )
    ListSchedules -> #("schedules", json.Object([]))
    CancelSchedule(target:, name:) -> #(
      "schedule_cancel",
      json.Object([
        #("target", json.String(target)),
        #("name", json.String(name)),
      ]),
    )
    PermissionsGet -> #("permissions", json.Object([]))
    PermissionForget(target:, expected_seq:) -> #(
      "permission_forget",
      object_of([
        #("target", Some(encode_forget_target(target))),
        #("expected_seq", option.map(expected_seq, json.Int)),
      ]),
    )
    ProposalsGet -> #("proposals_get", json.Object([]))
    MemoryGet -> #("memory_get", json.Object([]))
    ProposalDecide(id:, decision:) -> #(
      "proposal_decide",
      json.Object([
        #("id", json.String(id)),
        #("decision", json.String(proposal_decision_name(decision))),
      ]),
    )
    UnknownCommand(cmd:, body:) -> #(cmd, body)
  }
}

/// Proposal decision name keeps this client operation’s decoding or state decision in one place.
fn proposal_decision_name(decision: ProposalDecision) -> String {
  // This match resolves decision before the surrounding protocol step continues.
  // This match resolves decision before the enclosing validation continues.
  case decision {
    ProposalApprove -> "approve"
    ProposalReject -> "reject"
  }
}

/// Encode forget target keeps this client operation’s decoding or state decision in one place.
fn encode_forget_target(target: ForgetTarget) -> JsonValue {
  // This match resolves target before the surrounding protocol step continues.
  // This match resolves target before the enclosing validation continues.
  case target {
    ForgetGrant(grant:) ->
      json.Object([
        #("kind", json.String("grant")),
        #("grant", encode_grant(grant)),
      ])
    ForgetAction(id:) ->
      json.Object([#("kind", json.String("action")), #("id", json.String(id))])
    ForgetAll -> json.Object([#("kind", json.String("all"))])
  }
}

/// Decode forget target keeps this client operation’s decoding or state decision in one place.
fn decode_forget_target(value: JsonValue) -> Result(ForgetTarget, String) {
  use fields <- result.try(body_fields(value))
  use kind <- result.try(required_string(fields, "kind"))

  // This match resolves kind before the surrounding protocol step continues.
  // This match resolves kind before the enclosing validation continues.
  case kind {
    "grant" -> {
      // This match validates the input shape before constructing its result.
      use grant <- result.try(case list.key_find(fields, "grant") {
        Ok(grant) -> decode_grant(grant)
        Error(Nil) -> Error("a grant is required")
      })

      Ok(ForgetGrant(grant:))
    }
    "action" -> {
      use id <- result.try(required_string(fields, "id"))
      Ok(ForgetAction(id:))
    }
    "all" -> Ok(ForgetAll)
    other -> Error("unknown forget target: " <> other)
  }
}

// The read's whole bound is enforced here, before the gateway sees it: a
// nonempty list of at most `max_summary_blocks` blocks, each a canonical
// entry id and a nonnegative index. Duplicates collapse, because the reply
// would carry one row for them anyway.
/// Decode block summaries keeps this client operation’s decoding or state decision in one place.
fn decode_block_summaries(body: JsonValue) -> Result(Command, String) {
  use fields <- result.try(body_fields(body))

  // This match resolves list.key_find(fields, "blocks") before the enclosing validation continues.
  use values <- result.try(case list.key_find(fields, "blocks") {
    Ok(json.Array(values)) if values != [] -> Ok(values)
    Ok(_) | Error(Nil) -> Error("blocks must be a nonempty array")
  })

  // This match resolves list.drop(values, max_summary_blocks) == [] before the enclosing validation continues.
  use Nil <- result.try(case list.drop(values, max_summary_blocks) == [] {
    True -> Ok(Nil)
    False -> Error("at most thirty-two blocks are allowed")
  })

  use blocks <- result.try(list.try_map(values, decode_summary_block))
  Ok(BlockSummariesGet(list.unique(blocks)))
}

/// Decode summary block keeps this client operation’s decoding or state decision in one place.
fn decode_summary_block(value: JsonValue) -> Result(SummaryBlock, String) {
  use fields <- result.try(body_fields(value))
  use entry <- result.try(required_string(fields, "entry"))
  use _id <- result.try(
    ids.parse_entry_id(entry)
    |> result.replace_error("entry must be an entry id"),
  )
  use block <- result.try(nonnegative_field(fields, "block"))
  Ok(SummaryBlock(entry:, block:))
}

/// Strand text keeps this client operation’s decoding or state decision in one place.
fn strand_text(strand: String, text: String) -> JsonValue {
  json.Object([
    #("strand", json.String(strand)),
    #("text", json.String(text)),
  ])
}

// The subject's fields lead the body, discriminated by `subject`, so the
// two shapes share one event name and a client reads `subject` first.
/// Summary subject keeps this client operation’s decoding or state decision in one place.
fn summary_subject(subject: SummarySubject) -> List(#(String, JsonValue)) {
  // This match resolves subject before the surrounding protocol step continues.
  // This match resolves subject before the enclosing validation continues.
  case subject {
    SummarizedBlock(entry:, block:) -> [
      #("subject", json.String("block")),
      #("entry", json.String(entry)),
      #("block", json.Int(block)),
    ]
    SummarizedStream(strand:, op:, generation:) -> [
      #("subject", json.String("stream")),
      #("strand", json.String(strand)),
      #("op", json.String(op)),
      #("generation", json.String(generation)),
    ]
  }
}

/// Scope to string keeps this client operation’s decoding or state decision in one place.
fn scope_to_string(scope: ForkScope) -> String {
  // This match resolves scope before the surrounding protocol step continues.
  // This match resolves scope before the enclosing validation continues.
  case scope {
    ScopeBranch -> "branch"
    ScopeTree -> "tree"
  }
}

// --- command decoding ------------------------------------------------------

/// Decodes one command frame. Total: every malformed input is a
/// `ProtocolFault` value. Unknown command names decode successfully as
/// `UnknownCommand` so the server can answer `error` (`unsupported`)
/// in-band; unknown fields inside known bodies are ignored.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.decode_command(
///     "{\"v\":1,\"id\":5,\"cmd\":\"abort\",\"body\":{\"strand\":\"main\"}}",
///   )
///   == Ok(protocol.CommandEnvelope(id: 5, command: protocol.Abort("main")))
/// ```
///
pub fn decode_command(text: String) -> Result(CommandEnvelope, ProtocolFault) {
  use value <- result.try(
    json_codec.parse(text)
    |> result.map_error(fn(report) { MalformedFrame(report:) }),
  )
  use fields <- result.try(envelope_fields(value, None))

  // This match resolves list.key_find(fields, "id") before the enclosing validation continues.
  let id = case list.key_find(fields, "id") {
    Ok(json.Int(id)) if id > 0 -> Some(id)
    _ -> None
  }

  use Nil <- result.try(check_version(fields, id))

  // This match resolves id before the enclosing validation continues.
  use id <- result.try(case id {
    Some(id) -> Ok(id)
    None ->
      Error(BadEnvelope(reason: "a positive integer command id", id: None))
  })

  // Extract command name and parse the corresponding command body.
  // This match resolves list.key_find(fields, "cmd") before the enclosing validation continues.
  use cmd <- result.try(case list.key_find(fields, "cmd") {
    Ok(json.String(cmd)) -> Ok(cmd)
    _ -> Error(BadEnvelope(reason: "a string cmd name", id: Some(id)))
  })

  // This match resolves list.key_find(fields, "body") before the enclosing validation continues.
  let body = case list.key_find(fields, "body") {
    Ok(body) -> body
    Error(Nil) -> json.Object([])
  }

  use command <- result.try(
    decode_command_body(cmd, body)
    |> result.map_error(fn(reason) { BadBody(id:, cmd:, reason:) }),
  )
  Ok(CommandEnvelope(id:, command:))
}

/// Decode command body keeps this client operation’s decoding or state decision in one place.
fn decode_command_body(
  cmd: String,
  body: JsonValue,
) -> Result(Command, String) {
  // This match resolves cmd before the surrounding protocol step continues.
  // This match resolves cmd before the enclosing validation continues.
  case cmd {
    "escalations_decided" -> {
      use fields <- result.try(body_fields(body))

      // This match resolves fields before the surrounding protocol step continues.
      case fields {
        [] -> Ok(EscalationsDecided)
        _ -> Error("escalations_decided takes no fields")
      }
    }
    "evolution" -> {
      use fields <- result.try(body_fields(body))
      use action <- result.try(required_string(fields, "action"))

      // This match validates the input shape before constructing its result.
      use _ <- result.try(case action {
        "catalogue"
        | "inspect"
        | "evidence"
        | "status"
        | "board"
        | "approve"
        | "revoke"
        | "select"
        | "rollback"
        | "core_status"
        | "core_upgrade"
        | "core_downgrade"
        | "admit_tasks"
        | "mark_outcome" -> Ok(Nil)
        other -> Error("unsupported evolution action: " <> other)
      })

      // This match validates the input shape before constructing its result.
      use arguments <- result.try(case list.key_find(fields, "arguments") {
        Ok(json.Object(items)) -> Ok(json.Object(items))
        Ok(_) | Error(Nil) -> Error("evolution arguments must be an object")
      })

      Ok(Evolution(action:, arguments:))
    }
    "escalations_get" -> {
      use fields <- result.try(body_fields(body))

      // This match validates the input shape before constructing its result.
      use values <- result.try(case list.key_find(fields, "ids") {
        Ok(json.Array(values)) if values != [] -> Ok(values)
        Ok(_) | Error(Nil) -> Error("ids must be a nonempty array")
      })

      // This match validates the input shape before constructing its result.
      use _ <- result.try(case list.drop(values, 8) == [] {
        True -> Ok(Nil)
        False -> Error("at most eight escalation IDs are allowed")
      })

      use ids <- result.try(
        list.try_map(values, fn(value) {
          // This match resolves value before the surrounding protocol step continues.
          case value {
            json.String(id) if id != "" ->
              transfer_identifier([#("id", json.String(id))], "id")
            _ -> Error("escalation ID must be a nonempty string")
          }
        }),
      )
      Ok(EscalationsGet(list.unique(ids)))
    }
    "snapshot_next" -> {
      use fields <- result.try(body_fields(body))
      use snapshot_id <- result.try(required_string(fields, "snapshot_id"))
      use index <- result.try(nonnegative_field(fields, "index"))
      Ok(SnapshotNext(snapshot_id, index))
    }
    "history" -> {
      use fields <- result.try(body_fields(body))
      use after_seq <- result.try(nonnegative_field(fields, "after_seq"))
      use before_seq <- result.try(nonnegative_field(fields, "before_seq"))
      Ok(History(after_seq, before_seq))
    }
    "history_lineage" -> {
      use fields <- result.try(body_fields(body))
      use from <- result.try(required_string(fields, "from"))
      Ok(HistoryLineage(from:))
    }
    "subscribe" -> {
      use fields <- result.try(body_fields(body))
      use session <- result.try(required_string(fields, "session"))
      use from_seq <- result.try(optional_int(fields, "from_seq"))
      Ok(Subscribe(session:, from_seq:))
    }
    "catch_up" -> {
      use fields <- result.try(body_fields(body))
      use from_seq <- result.try(required_int(fields, "from_seq"))
      Ok(CatchUp(from_seq:))
    }
    "prompt" -> decode_strand_text(body, Prompt)
    "prompt_content" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))

      // This match validates the input shape before constructing its result.
      use content <- result.try(case list.key_find(fields, "content") {
        Ok(json.Array([])) -> Error("content must be a non-empty array")
        Ok(json.Array(items)) ->
          items
          |> list.try_map(decode_prompt_block)
        Ok(_) -> Error("content must be a non-empty array")
        Error(Nil) -> Error("content is required")
      })

      Ok(PromptContent(strand:, content:))
    }
    "steer" -> decode_strand_text(body, Steer)
    "follow_up" -> decode_strand_text(body, FollowUp)
    "queued_input" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use id <- result.try(required_string(fields, "id"))
      Ok(QueuedInputGet(strand:, id:))
    }
    "remove_queued_input" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use id <- result.try(required_string(fields, "id"))
      use expected_revision <- result.try(nonnegative_field(
        fields,
        "expected_revision",
      ))
      Ok(RemoveQueuedInput(strand:, id:, expected_revision:))
    }
    "edit_queued_input" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use id <- result.try(required_string(fields, "id"))
      use expected_revision <- result.try(nonnegative_field(
        fields,
        "expected_revision",
      ))
      use text <- result.try(required_string(fields, "text"))
      Ok(EditQueuedInput(strand:, id:, expected_revision:, text:))
    }
    "abort" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      Ok(Abort(strand:))
    }
    "approve" -> {
      use fields <- result.try(body_fields(body))
      use escalation_id <- result.try(required_string(fields, "escalation_id"))

      // Both echoes are required, and their absence is a refused frame
      // rather than a tolerated default. A client that cannot say what
      // it rendered has not carried anyone's consent, and defaulting
      // either one would restore precisely the commit-time resolution
      // this replaced.
      use grants <- result.try(case list.key_find(fields, "grants") {
        Ok(json.Array(items)) -> list.try_map(items, decode_grant)
        Ok(_) -> Error("grants must be an array of grant objects")
        Error(Nil) -> Error("grants is required")
      })

      use action <- result.try(required_string(fields, "action"))
      use expected_seq <- result.try(nonnegative_field(fields, "expected_seq"))

      // This match resolves list.key_find(fields, "scope") before the surrounding protocol step continues.
      case list.key_find(fields, "scope") {
        Error(Nil) | Ok(json.String("once")) ->
          Ok(Approve(escalation_id:, grants:, action:, expected_seq:))
        Ok(json.String("session")) ->
          Ok(ApproveForSession(escalation_id:, grants:, action:, expected_seq:))
        Ok(_) -> Error("approval scope must be once or session")
      }
    }
    "deny" -> {
      use fields <- result.try(body_fields(body))
      use escalation_id <- result.try(required_string(fields, "escalation_id"))
      use expected_seq <- result.try(nonnegative_field(fields, "expected_seq"))
      Ok(Deny(escalation_id:, expected_seq:))
    }
    "fork" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use scope_text <- result.try(required_string(fields, "scope"))

      // This match validates the input shape before constructing its result.
      use scope <- result.try(case scope_text {
        "branch" -> Ok(ScopeBranch)
        "tree" -> Ok(ScopeTree)
        other -> Error("unknown fork scope: " <> other)
      })

      use name <- result.try(optional_string(fields, "name"))
      Ok(Fork(strand:, scope:, name:))
    }
    "navigate" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use to_entry <- result.try(required_string(fields, "to_entry"))
      Ok(Navigate(strand:, to_entry:))
    }
    "compact" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use instructions <- result.try(optional_string(fields, "instructions"))
      Ok(Compact(strand:, instructions:))
    }
    "create_strand" -> {
      use fields <- result.try(body_fields(body))
      use name <- result.try(optional_string(fields, "name"))
      Ok(CreateStrand(name:))
    }

    // The body is deliberately empty today; tolerant reading applies.
    "worktree_diff" -> {
      use _ <- result.try(body_fields(body))
      Ok(WorktreeDiffGet)
    }
    "live_jobs" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      Ok(LiveJobsGet(strand:))
    }

    "block_summaries" -> decode_block_summaries(body)

    // Empty today, and read tolerantly for the reason `worktree_diff` is:
    // a later field must not turn an older client's frame into a refusal.
    "advisor_pending" -> {
      use _ <- result.try(body_fields(body))
      Ok(AdvisorPendingGet)
    }
    "goal_set" -> {
      use fields <- result.try(body_fields(body))
      use raw <- result.try(required_string(fields, "objective"))
      use objective <- result.try(bounded_objective(raw))
      use check <- result.try(optional_bounded_check(fields, "check"))
      use budget <- result.try(nonnegative_field(fields, "token_budget"))

      // This match resolves budget > 0 before the surrounding protocol step continues.
      case budget > 0 {
        True -> Ok(GoalSet(objective:, token_budget: budget, check:))

        // v1 has no unbounded goals, so a zero budget is a typo rather
        // than a wish, and the refusal says so rather than clamping.
        False -> Error("token_budget must be a positive number of tokens")
      }
    }

    // Empty-bodied reads and status flips, tolerant of a later field for
    // the reason `advisor_pending` is: a newer client's frame must not
    // become an older server's refusal.
    "goal_get" -> {
      use _ <- result.try(body_fields(body))
      Ok(GoalGet)
    }
    "goal_check" -> {
      use fields <- result.try(body_fields(body))
      use command <- result.try(optional_bounded_check(fields, "command"))
      Ok(GoalCheck(command:))
    }
    "goal_clear" -> {
      use _ <- result.try(body_fields(body))
      Ok(GoalClear)
    }
    "goal_pause" -> {
      use _ <- result.try(body_fields(body))
      Ok(GoalPause)
    }
    "goal_resume" -> {
      use _ <- result.try(body_fields(body))
      Ok(GoalResume)
    }
    "btw" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use name <- result.try(required_string(fields, "action"))
      use text <- result.try(required_string(fields, "text"))
      use action <- result.try(btw.action(name, text))
      Ok(Btw(strand, action))
    }
    "context" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      Ok(ContextGet(strand:))
    }

    // The child is named as the session's remote children list names it, and
    // the gateway finds its stub by that name, so nothing here is trusted
    // beyond its shape. The cursor is a sequence or zero.
    "child_history" -> {
      use fields <- result.try(body_fields(body))
      use child <- result.try(required_string(fields, "child"))
      use before <- result.try(required_int(fields, "before"))

      // This match resolves child != "" && string.byte_size(child) <= 512 && before >= 0 before the surrounding protocol step continues.
      case child != "" && string.byte_size(child) <= 512 && before >= 0 {
        True -> Ok(ChildHistoryGet(child:, before:))
        False ->
          Error("child_history needs a child name and a cursor of zero or more")
      }
    }
    "models" -> Ok(ListModels)
    "skills" -> {
      use fields <- result.try(body_fields(body))
      result.map(required_int(fields, "offset"), ListSkills)
    }
    "notes" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      Ok(NotesGet(strand:))
    }
    "set_config" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(optional_string(fields, "strand"))

      // This match validates the input shape before constructing its result.
      use config <- result.try(case list.key_find(fields, "config") {
        Ok(config) -> Ok(config)
        Error(Nil) -> Error("a config object is required")
      })

      Ok(SetConfig(strand:, config:))
    }

    // Empty-bodied for the same reason `models` is: it scopes nothing.
    "profile_get" -> {
      use _ <- result.try(body_fields(body))
      Ok(ProfileGet)
    }
    "profile_set" -> {
      use fields <- result.try(body_fields(body))
      use profile <- result.try(optional_profile(fields))
      Ok(ProfileSet(profile:))
    }
    "schedules" -> Ok(ListSchedules)
    "schedule_cancel" -> {
      use fields <- result.try(body_fields(body))
      use target <- result.try(required_string(fields, "target"))
      use name <- result.try(required_string(fields, "name"))
      Ok(CancelSchedule(target:, name:))
    }
    "permissions" -> Ok(PermissionsGet)
    "permission_forget" -> {
      use fields <- result.try(body_fields(body))

      // This match validates the input shape before constructing its result.
      use target <- result.try(case list.key_find(fields, "target") {
        Ok(target) -> decode_forget_target(target)
        Error(Nil) -> Error("a target is required")
      })

      use expected_seq <- result.try(optional_int(fields, "expected_seq"))
      Ok(PermissionForget(target:, expected_seq:))
    }
    "proposals_get" -> Ok(ProposalsGet)
    "memory_get" -> Ok(MemoryGet)
    "proposal_decide" -> {
      use fields <- result.try(body_fields(body))
      use id <- result.try(required_string(fields, "id"))

      // This match validates the input shape before constructing its result.
      use decision <- result.try(case required_string(fields, "decision") {
        Ok("approve") -> Ok(ProposalApprove)
        Ok("reject") -> Ok(ProposalReject)
        Ok(_) -> Error("decision must be approve or reject")
        Error(reason) -> Error(reason)
      })

      Ok(ProposalDecide(id:, decision:))
    }
    other -> Ok(UnknownCommand(cmd: other, body:))
  }
}

/// Decode prompt block keeps this client operation’s decoding or state decision in one place.
fn decode_prompt_block(value: JsonValue) -> Result(UserBlock, String) {
  use block <- result.try(
    codec.decode_user_block(value)
    |> result.map_error(fn(report) { report.expected }),
  )

  // This match resolves block before the surrounding protocol step continues.
  // This match resolves block before the enclosing validation continues.
  case block {
    UserText(..) -> Ok(block)
    UserImage(data:, mime_type:) ->
      // This match resolves string.trim(mime_type), bit_array.base64_decode(data) before the surrounding protocol step continues.
      case string.trim(mime_type), bit_array.base64_decode(data) {
        "", _ -> Error("a non-empty media type")
        _, Error(_) -> Error("valid base64 image bytes")
        _, Ok(_) -> Ok(block)
      }
  }
}

/// Decode strand text keeps this client operation’s decoding or state decision in one place.
fn decode_strand_text(
  body: JsonValue,
  build: fn(String, String) -> Command,
) -> Result(Command, String) {
  use fields <- result.try(body_fields(body))
  use strand <- result.try(required_string(fields, "strand"))
  use text <- result.try(required_string(fields, "text"))
  Ok(build(strand, text))
}

// --- event encoding --------------------------------------------------------

/// Encodes an event envelope as its canonical wire text.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.encode_event(protocol.EventEnvelope(
///     reply_to: option.None,
///     seq: option.None,
///     event: protocol.ErrorEvent("conflict", "busy", option.None),
///   ))
///   == "{\"v\":1,\"event\":\"error\",\"body\":"
///   <> "{\"code\":\"conflict\",\"message\":\"busy\"}}"
/// ```
///
pub fn encode_event(envelope: EventEnvelope) -> String {
  to_wire_text(event_value(envelope))
}

/// Exposes the envelope before serialization so bounded delivery can size it.
///
/// ## Examples
///
/// ```gleam
/// // protocol.event_value(envelope)
/// ```
/// Event value preserves the client boundary contract for this value.
///
/// ## Examples
///
/// ```gleam
/// event_value(...)
/// ```
@internal
pub fn event_value(envelope: EventEnvelope) -> JsonValue {
  let #(name, body) = event_body(envelope.event)
  object_of([
    #("v", Some(json.Int(version))),
    #("reply_to", option.map(envelope.reply_to, json.Int)),
    #("event", Some(json.String(name))),
    #("seq", option.map(envelope.seq, json.Int)),
    #("body", Some(body)),
  ])
}

/// Event body keeps this client operation’s decoding or state decision in one place.
fn event_body(event: Event) -> #(String, JsonValue) {
  // This match resolves event before the surrounding protocol step continues.
  // This match resolves event before the enclosing validation continues.
  case event {
    SnapshotBegin(body) -> #("snapshot_begin", body)
    SnapshotChunk(body) -> #("snapshot_chunk", body)
    SnapshotEnd(body) -> #("snapshot_end", body)
    MutationOutcome(body) -> #("mutation_outcome", body)
    AttachmentEvent(metadata) -> #("attachment", metadata)
    PresenceEvent(peers) -> #(
      "presence",
      json.Object([#("peers", json.Array(peers))]),
    )
    InputQueueChanged -> #("input_queue_changed", json.Object([]))
    HeldInputReturned(strand:, id:, kind:, text:, attachment_count:) -> #(
      "held_input_returned",
      json.Object([
        #("strand", json.String(strand)),
        #("id", json.String(id)),
        #("kind", json.String(kind)),
        #("text", json.String(text)),
        #("attachment_count", json.Int(attachment_count)),
      ]),
    )
    SnapshotEvent(snapshot:) -> #("snapshot", encode_snapshot(snapshot))
    EntryEvent(record:) -> #("entry", encode_entry_record(record))
    OpTransitionEvent(op:, strand:, phase:) -> #(
      "op_transition",
      json.Object([
        #("op", json.String(op)),
        #("strand", json.String(strand)),
        #("phase", json.String(phase)),
      ]),
    )
    CommittedEvent(strand:) -> #(
      "committed",
      json.Object([#("strand", json.String(strand))]),
    )
    StreamDeltaEvent(
      strand:,
      op:,
      generation:,
      kind:,
      text:,
      call_id:,
      tool_name:,
      arguments_fragment:,
    ) -> #(
      "stream_delta",
      object_of([
        #("strand", Some(json.String(strand))),
        #("op", Some(json.String(op))),
        #("generation", option.map(generation, json.String)),
        #("ephemeral", Some(json.Bool(True))),
        #("kind", Some(json.String(kind_to_string(kind)))),
        #("text", option.map(text, json.String)),
        #("call_id", option.map(call_id, json.String)),
        #("tool_name", option.map(tool_name, json.String)),
        #("arguments_fragment", option.map(arguments_fragment, json.String)),
      ]),
    )
    ToolOutputEvent(
      strand:,
      op:,
      step:,
      source_index:,
      call_id:,
      stream:,
      tail:,
      total_bytes:,
    ) -> #(
      "tool_output",
      json.Object([
        #("strand", json.String(strand)),
        #("op", json.String(op)),
        #("step", json.String(step)),
        #("source_index", json.Int(source_index)),
        #("call_id", json.String(call_id)),
        #("ephemeral", json.Bool(True)),
        #("stream", json.String(stream_to_string(stream))),
        #("tail", json.String(tail)),
        #("total_bytes", json.Int(total_bytes)),
      ]),
    )
    GoalChanged -> #("goal_changed", json.Object([]))
    ProposalsChanged -> #("proposals_changed", json.Object([]))
    EvolutionChanged -> #("evolution_changed", json.Object([]))
    BlockSummaryEvent(subject:, text:) -> #(
      "block_summary",
      json.Object(
        list.append(summary_subject(subject), [
          #("text", json.String(text)),
        ]),
      ),
    )
    UsageEvent(strand:, op:, usage:, last_usage:) -> #(
      "usage",
      usage_body(strand, op, usage, last_usage),
    )
    UsageObservationEvent(strand:, op:, usage:, last_usage:) -> #(
      "usage_observation",
      usage_body(strand, op, usage, last_usage),
    )
    EscalationEvent(record:) -> #("escalation", encode_escalation(record))
    StrandResultEvent(strand:, op:, status:, error:) -> #(
      "strand_result",
      object_of([
        #("strand", Some(json.String(strand))),
        #("op", Some(json.String(op))),
        #("status", Some(json.String(status))),
        #(
          "error",
          option.map(error, fn(error) {
            json.Object([
              #("code", json.String(error.code)),
              #("message", json.String(error.message)),
            ])
          }),
        ),
      ]),
    )
    ErrorEvent(code:, message:, details:) -> #(
      "error",
      object_of([
        #("code", Some(json.String(code))),
        #("message", Some(json.String(message))),
        #("details", details),
      ]),
    )
    UnknownEvent(event:, body:) -> #(event, body)
  }
}

// The credited ledger row and its unsolicited observation have identical
// fixed-shape counters. Only their event names and delivery rules differ.
/// Usage body keeps this client operation’s decoding or state decision in one place.
fn usage_body(
  strand: String,
  op: Option(String),
  usage: Usage,
  last_usage: Option(Usage),
) -> JsonValue {
  object_of([
    #("strand", Some(json.String(strand))),
    #("op", option.map(op, json.String)),
    #("usage", Some(codec.encode_usage(usage))),
    #(
      "last_usage",
      // This match resolves last_usage before the enclosing validation continues.
      Some(case last_usage {
        None -> json.Null
        Some(last) -> codec.encode_usage(last)
      }),
    ),
  ])
}

/// Encode snapshot keeps this client operation’s decoding or state decision in one place.
fn encode_snapshot(snapshot: Snapshot) -> JsonValue {
  // This match resolves snapshot before the surrounding protocol step continues.
  // This match resolves snapshot before the enclosing validation continues.
  case snapshot {
    FullSnapshot(
      session:,
      next_seq:,
      strands:,
      entries:,
      escalations:,
      usage:,
      remote_usage:,
    ) ->
      object_of([
        #("mode", Some(json.String("full"))),
        #("session", Some(json.String(session))),
        #("next_seq", Some(json.Int(next_seq))),
        #("strands", Some(json.Array(list.map(strands, encode_strand)))),
        #("entries", Some(json.Array(list.map(entries, encode_entry_record)))),

        // This match validates the input shape before constructing its result.
        #("escalations", case escalations {
          [] -> None
          records -> Some(json.Array(list.map(records, encode_escalation)))
        }),
        #("usage", Some(codec.encode_usage(usage))),

        // This match validates the input shape before constructing its result.
        #("remote_usage", case remote_usage {
          [] -> None
          entries -> Some(json.Array(list.map(entries, remote_usage.encode)))
        }),
      ])
    ResumeSnapshot(next_seq:) ->
      json.Object([
        #("mode", json.String("resume")),
        #("next_seq", json.Int(next_seq)),
      ])
    StrandsSnapshot(strands:) ->
      json.Object([
        #("mode", json.String("strands")),
        #("strands", json.Array(list.map(strands, encode_strand))),
      ])
    ConfigSnapshot(config:) ->
      json.Object([#("mode", json.String("config")), #("config", config)])
    ModelsSnapshot(models:) ->
      json.Object([
        #("mode", json.String("models")),
        #("models", json.Array(list.map(models, encode_model_info))),
      ])
    SkillsSnapshot(board:) ->
      json.Object([#("mode", json.String("skills")), #("board", board)])
    NotesSnapshot(board:) ->
      json.Object([
        #("mode", json.String("notes")),
        #("board", board),
      ])
    WorktreeDiffSnapshot(board:) ->
      json.Object([#("mode", json.String("worktree_diff")), #("board", board)])
    BtwSnapshot(board:) ->
      json.Object([#("mode", json.String("btw")), #("board", board)])
    ContextSnapshot(board:) ->
      json.Object([#("mode", json.String("context")), #("board", board)])
    RemoteChildrenSnapshot(children:) ->
      json.Object([
        #("mode", json.String("remote_children")),
        #(
          "remote_children",
          json.Array(list.map(children, remote_agent.encode)),
        ),
      ])
    ChildHistorySnapshot(board:) ->
      json.Object([#("mode", json.String("child_history")), #("board", board)])
    EvolutionSnapshot(board:) ->
      json.Object([#("mode", json.String("evolution")), #("board", board)])
    LiveJobsSnapshot(board:) ->
      json.Object([#("mode", json.String("live_jobs")), #("board", board)])
    AdvisorPendingSnapshot(board:) ->
      json.Object([
        #("mode", json.String("advisor_pending")),
        #("board", board),
      ])
    BlockSummariesSnapshot(board:) ->
      json.Object([
        #("mode", json.String("block_summaries")),
        #("board", board),
      ])
    GoalSnapshot(board:) ->
      json.Object([#("mode", json.String("goal")), #("board", board)])
    QueuedInputSnapshot(board:) ->
      json.Object([
        #("mode", json.String("queued_input")),
        #("board", board),
      ])
    SchedulesSnapshot(schedules:) ->
      json.Object([
        #("mode", json.String("schedules")),
        #("schedules", json.Array(list.map(schedules, encode_schedule_info))),
      ])
    PermissionsSnapshot(board:) ->
      json.Object([#("mode", json.String("permissions")), #("board", board)])
    ProposalsSnapshot(board:) ->
      json.Object([#("mode", json.String("proposals")), #("board", board)])
    MemorySnapshot(board:) ->
      json.Object([#("mode", json.String("memory")), #("board", board)])
    ProfileSnapshot(current:, available:, switched:) ->
      json.Object(
        list.flatten([
          [#("mode", json.String("profile"))],
          // The default roles are the absence of the field, which is also how
          // `profile_set` spells them, so a snapshot can be sent back verbatim.
          case current {
            Some(name) -> [#("profile", json.String(name))]
            None -> []
          },
          [#("available", json.Array(list.map(available, json.String)))],

          // This match resolves switched before the surrounding protocol step continues.
          case switched {
            Some(moved) -> [#("moved", json.Int(moved))]
            None -> []
          },
        ]),
      )
  }
}

// Every field is always present: a listing is a table an operator reads
// row by row, and a row that omits its `fired` count or its `wake` makes
// the reader guess which default it was written under.
/// Encode schedule info keeps this client operation’s decoding or state decision in one place.
fn encode_schedule_info(info: ScheduleInfo) -> JsonValue {
  json.Object([
    #("name", json.String(info.name)),
    #("target", json.String(info.target)),
    #("owner", json.String(info.owner)),
    #("when", json.String(info.when)),
    #("wake", json.Bool(wake_to_wire(info.wake))),
    #("fired", json.Int(info.fired)),
    #("body", json.String(info.body)),
  ])
}

// The one place the wake question is a boolean at all.
/// Wake to wire keeps this client operation’s decoding or state decision in one place.
fn wake_to_wire(wake: ScheduleWake) -> Bool {
  // This match resolves wake before the surrounding protocol step continues.
  // This match resolves wake before the enclosing validation continues.
  case wake {
    WakesIdle -> True
    SteersOnly -> False
  }
}

/// Encode model info keeps this client operation’s decoding or state decision in one place.
fn encode_model_info(info: ModelInfo) -> JsonValue {
  json.Object([
    #("name", json.String(info.name)),
    #("dialect", json.String(info.dialect)),
    #("model_id", json.String(info.model_id)),
    #("roles", json.Array(list.map(info.roles, json.String))),
    #("active", json.Array(list.map(info.active, json.String))),
  ])
}

/// Encode strand keeps this client operation’s decoding or state decision in one place.
fn encode_strand(strand: Strand) -> JsonValue {
  object_of([
    #("id", Some(json.String(strand.id))),
    #("name", option.map(strand.name, json.String)),
    #("leaf", option.map(strand.leaf, json.String)),
    #(
      "live_op",
      option.map(strand.live_op, fn(live) {
        json.Object([
          #("op", json.String(live.op)),
          #("phase", json.String(live.phase)),
        ])
      }),
    ),
  ])
}

/// Encode entry record keeps this client operation’s decoding or state decision in one place.
fn encode_entry_record(record: EntryRecord) -> JsonValue {
  json.Object([
    #("strand", json.String(record.strand)),
    #("entry", wire_entry(codec.encode_entry(record.entry))),
  ])
}

// Historical records may name no action, so those fields remain optional.
// Every v2 record still includes the exact decision sequence and its origin.
/// Encode escalation preserves the client boundary contract for this value.
///
/// ## Examples
///
/// ```gleam
/// encode_escalation(...)
/// ```
pub fn encode_escalation(record: EscalationRecord) -> JsonValue {
  object_of([
    #("seq", Some(json.Int(record.seq))),
    #("origin", Some(origin.encode(record.origin))),
    #("escalation_id", Some(json.String(record.escalation_id))),
    #("op", Some(json.String(record.op))),
    #("strand", Some(json.String(record.strand))),
    #("status", Some(json.String(record.status))),
    #("tool", non_empty(record.tool)),
    #("action", non_empty(record.action)),
    #("preview", non_empty(record.preview)),

    // This match resolves record.asked before the enclosing validation continues.
    #("asked", case record.asked {
      0 -> None
      asked -> Some(json.Int(asked))
    }),

    #("denial", option.map(record.denial, encode_denial)),
    #("placement", option.map(record.placement, json.String)),
    #(
      "admitted",
      option.map(record.admitted, fn(grants) {
        json.Array(list.map(grants, encode_grant))
      }),
    ),
  ])
}

/// The `details` object a `stale_approval` error carries: the record
/// as the gateway read it, under an `escalation` key, in exactly the
/// shape the `escalation` event's body has. A client re-renders its
/// prompt from this and asks again — the one reply to a refused
/// `approve` is therefore enough to recover without a `catch_up`.
///
/// ## Examples
///
/// ```gleam
/// // protocol.stale_approval_details(record)
/// ```
///
pub fn stale_approval_details(record: EscalationRecord) -> JsonValue {
  json.Object([#("escalation", encode_escalation(record))])
}

/// Non empty keeps this client operation’s decoding or state decision in one place.
fn non_empty(text: String) -> Option(JsonValue) {
  // This match resolves text before the surrounding protocol step continues.
  // This match resolves text before the enclosing validation continues.
  case text {
    "" -> None
    text -> Some(json.String(text))
  }
}

/// Encode denial keeps this client operation’s decoding or state decision in one place.
fn encode_denial(denial: Denial) -> JsonValue {
  object_of([
    #("reason", Some(json.String(denial.reason))),
    #("source", Some(json.String(denial.source))),
    #(
      "enforcement",
      option.map(denial.enforcement, fn(entries) {
        json.Array(list.map(entries, json.String))
      }),
    ),
    #("wanted", Some(json.Array(list.map(denial.wanted, encode_grant)))),
  ])
}

/// Stream to string keeps this client operation’s decoding or state decision in one place.
fn stream_to_string(stream: OutputStream) -> String {
  // This match resolves stream before the surrounding protocol step continues.
  // This match resolves stream before the enclosing validation continues.
  case stream {
    Stdout -> "stdout"
    Stderr -> "stderr"
  }
}

/// Kind to string keeps this client operation’s decoding or state decision in one place.
fn kind_to_string(kind: DeltaKind) -> String {
  // This match resolves kind before the surrounding protocol step continues.
  // This match resolves kind before the enclosing validation continues.
  case kind {
    TextKind -> "text"
    ThinkingKind -> "thinking"
    ToolCallKind -> "tool_call"
    EndKind -> "end"
  }
}

// --- event decoding --------------------------------------------------------

/// Decodes one event frame (the client half; the demo and the
/// conformance tests read events with this). Total. Unknown event names
/// decode as `UnknownEvent` with the raw body kept, which a client
/// ignores; unknown fields inside known bodies are ignored.
///
/// ## Examples
///
/// ```gleam
/// // protocol.decode_event(frame_text)
/// ```
///
pub fn decode_event(text: String) -> Result(EventEnvelope, ProtocolFault) {
  use value <- result.try(
    json_codec.parse(text)
    |> result.map_error(fn(report) { MalformedFrame(report:) }),
  )
  use fields <- result.try(envelope_fields(value, None))
  use Nil <- result.try(check_version(fields, None))

  // This match resolves list.key_find(fields, "event") before the enclosing validation continues.
  use name <- result.try(case list.key_find(fields, "event") {
    Ok(json.String(name)) -> Ok(name)
    _ -> Error(BadEnvelope(reason: "a string event name", id: None))
  })

  // Extract optional correlation identifiers and payload body.
  // This match resolves list.key_find(fields, "reply_to") before the enclosing validation continues.
  let reply_to = case list.key_find(fields, "reply_to") {
    Ok(json.Int(id)) -> Some(id)
    _ -> None
  }

  // This match resolves list.key_find(fields, "seq") before the enclosing validation continues.
  let seq = case list.key_find(fields, "seq") {
    Ok(json.Int(seq)) -> Some(seq)
    _ -> None
  }

  // This match resolves list.key_find(fields, "body") before the enclosing validation continues.
  let body = case list.key_find(fields, "body") {
    Ok(body) -> body
    Error(Nil) -> json.Object([])
  }

  use event <- result.try(
    decode_event_body(name, body)
    |> result.map_error(fn(reason) {
      BadEnvelope(reason: name <> " body: " <> reason, id: None)
    }),
  )
  Ok(EventEnvelope(reply_to:, seq:, event:))
}

/// Decode event body keeps this client operation’s decoding or state decision in one place.
fn decode_event_body(name: String, body: JsonValue) -> Result(Event, String) {
  // This match resolves name before the surrounding protocol step continues.
  // This match resolves name before the enclosing validation continues.
  case name {
    "snapshot_begin" -> decode_transfer_begin(body)
    "snapshot_chunk" -> decode_transfer_chunk(body)
    "snapshot_end" -> decode_transfer_end(body)
    "mutation_outcome" -> {
      use fields <- result.try(body_fields(body))
      use status <- result.try(required_string(fields, "status"))

      // This match resolves status before the surrounding protocol step continues.
      case status {
        // `queued` (protocol-change/018) is the third: the hub holds the
        // message in memory for a busy strand. It is deliberately not a
        // durable acknowledgement, so it is spelled beside the two that
        // are rather than folded in with them.
        "admitted" | "committed" | "queued" | "removed" ->
          Ok(MutationOutcome(body))
        _ -> Error("unknown mutation outcome")
      }
    }
    "attachment" -> {
      use _ <- result.try(body_fields(body))
      Ok(AttachmentEvent(body))
    }
    "presence" -> {
      use fields <- result.try(body_fields(body))

      // This match resolves list.key_find(fields, "peers") before the surrounding protocol step continues.
      case list.key_find(fields, "peers") {
        Ok(json.Array(peers)) -> Ok(PresenceEvent(peers))
        Ok(_) | Error(Nil) -> Error("peers must be an array")
      }
    }
    "input_queue_changed" -> {
      use _ <- result.try(body_fields(body))
      Ok(InputQueueChanged)
    }

    // The return is pushed, so a client that has not learned it decodes an
    // unknown name to `UnknownEvent` and ignores it rather than closing. A
    // client that has learned it restores a draft from the same fields the
    // hub sent.
    "held_input_returned" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use id <- result.try(required_string(fields, "id"))
      use kind <- result.try(required_string(fields, "kind"))
      use text <- result.try(required_string(fields, "text"))
      use attachment_count <- result.try(required_int(
        fields,
        "attachment_count",
      ))
      Ok(HeldInputReturned(strand:, id:, kind:, text:, attachment_count:))
    }
    "snapshot" -> decode_snapshot(body)
    "entry" -> {
      use record <- result.try(decode_entry_record(body))
      Ok(EntryEvent(record:))
    }
    "op_transition" -> {
      use fields <- result.try(body_fields(body))
      use op <- result.try(required_string(fields, "op"))
      use strand <- result.try(required_string(fields, "strand"))
      use phase <- result.try(required_string(fields, "phase"))
      Ok(OpTransitionEvent(op:, strand:, phase:))
    }
    "committed" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      Ok(CommittedEvent(strand:))
    }
    "stream_delta" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use op <- result.try(required_string(fields, "op"))
      use generation <- result.try(optional_string(fields, "generation"))
      use kind_text <- result.try(required_string(fields, "kind"))

      // This match validates the input shape before constructing its result.
      use kind <- result.try(case kind_text {
        "text" -> Ok(TextKind)
        "thinking" -> Ok(ThinkingKind)
        "tool_call" -> Ok(ToolCallKind)
        "end" -> Ok(EndKind)
        other -> Error("unknown delta kind: " <> other)
      })

      use text <- result.try(optional_string(fields, "text"))
      use call_id <- result.try(optional_string(fields, "call_id"))
      use tool_name <- result.try(optional_string(fields, "tool_name"))
      use arguments_fragment <- result.try(optional_string(
        fields,
        "arguments_fragment",
      ))
      Ok(StreamDeltaEvent(
        strand:,
        op:,
        generation:,
        kind:,
        text:,
        call_id:,
        tool_name:,
        arguments_fragment:,
      ))
    }
    "tool_output" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use op <- result.try(required_string(fields, "op"))
      use step <- result.try(required_string(fields, "step"))
      use source_index <- result.try(required_int(fields, "source_index"))
      use call_id <- result.try(required_string(fields, "call_id"))
      use stream_text <- result.try(required_string(fields, "stream"))

      // This match validates the input shape before constructing its result.
      use stream <- result.try(case stream_text {
        "stdout" -> Ok(Stdout)
        "stderr" -> Ok(Stderr)
        other -> Error("unknown output stream: " <> other)
      })

      use tail <- result.try(required_string(fields, "tail"))
      use total_bytes <- result.try(required_int(fields, "total_bytes"))
      Ok(ToolOutputEvent(
        strand:,
        op:,
        step:,
        source_index:,
        call_id:,
        stream:,
        tail:,
        total_bytes:,
      ))
    }
    "block_summary" -> {
      use fields <- result.try(body_fields(body))
      use subject_text <- result.try(required_string(fields, "subject"))

      // This match validates the input shape before constructing its result.
      use subject <- result.try(case subject_text {
        "block" -> {
          use entry <- result.try(required_string(fields, "entry"))
          use block <- result.try(nonnegative_field(fields, "block"))
          Ok(SummarizedBlock(entry:, block:))
        }
        "stream" -> {
          use strand <- result.try(required_string(fields, "strand"))
          use op <- result.try(required_string(fields, "op"))
          use generation <- result.try(required_string(fields, "generation"))
          Ok(SummarizedStream(strand:, op:, generation:))
        }
        other -> Error("unknown summary subject: " <> other)
      })

      use text <- result.try(required_string(fields, "text"))
      Ok(BlockSummaryEvent(subject:, text:))
    }
    "goal_changed" -> {
      use _ <- result.try(body_fields(body))
      Ok(GoalChanged)
    }
    "proposals_changed" -> {
      use _ <- result.try(body_fields(body))
      Ok(ProposalsChanged)
    }
    "evolution_changed" -> {
      use _ <- result.try(body_fields(body))
      Ok(EvolutionChanged)
    }
    "usage" -> {
      use #(strand, op, usage, last_usage) <- result.try(decode_usage_body(body))
      Ok(UsageEvent(strand:, op:, usage:, last_usage:))
    }
    "usage_observation" -> {
      use #(strand, op, usage, last_usage) <- result.try(decode_usage_body(body))
      Ok(UsageObservationEvent(strand:, op:, usage:, last_usage:))
    }
    "escalation" -> {
      use record <- result.try(decode_escalation(body))
      Ok(EscalationEvent(record:))
    }
    "strand_result" -> {
      use fields <- result.try(body_fields(body))
      use strand <- result.try(required_string(fields, "strand"))
      use op <- result.try(required_string(fields, "op"))
      use status <- result.try(required_string(fields, "status"))

      // This match validates the input shape before constructing its result.
      use error <- result.try(case list.key_find(fields, "error") {
        Error(Nil) -> Ok(None)
        Ok(value) -> {
          use error_fields <- result.try(body_fields(value))
          use code <- result.try(required_string(error_fields, "code"))
          use message <- result.try(required_string(error_fields, "message"))
          Ok(Some(ResultError(code:, message:)))
        }
      })

      Ok(StrandResultEvent(strand:, op:, status:, error:))
    }
    "error" -> {
      use fields <- result.try(body_fields(body))
      use code <- result.try(required_string(fields, "code"))
      use message <- result.try(required_string(fields, "message"))

      // This match validates the input shape before constructing its result.
      let details = case list.key_find(fields, "details") {
        Ok(details) -> Some(details)
        Error(Nil) -> None
      }

      Ok(ErrorEvent(code:, message:, details:))
    }
    other -> Ok(UnknownEvent(event: other, body:))
  }
}

/// Decode usage body keeps this client operation’s decoding or state decision in one place.
fn decode_usage_body(
  body: JsonValue,
) -> Result(#(String, Option(String), Usage, Option(Usage)), String) {
  use fields <- result.try(body_fields(body))
  use strand <- result.try(required_string(fields, "strand"))
  use op <- result.try(optional_string(fields, "op"))

  // This match resolves list.key_find(fields, "usage") before the enclosing validation continues.
  use usage_value <- result.try(case list.key_find(fields, "usage") {
    Ok(value) -> Ok(value)
    Error(Nil) -> Error("a usage object is required")
  })

  use usage <- result.try(
    codec.decode_usage(usage_value)
    |> result.map_error(fn(report) { report.expected }),
  )

  // Historical frames described one attempt; present null explicitly carries
  // no final observation, and a malformed present value is refused.
  // This match resolves list.key_find(fields, "last_usage") before the enclosing validation continues.
  use last_usage <- result.try(case list.key_find(fields, "last_usage") {
    Error(Nil) -> Ok(Some(usage))
    Ok(json.Null) -> Ok(None)
    Ok(value) ->
      codec.decode_usage(value)
      |> result.map(Some)
      |> result.map_error(fn(report) { report.expected })
  })

  Ok(#(strand, op, usage, last_usage))
}

// These checks bound each independent frame. The receiver additionally checks
// identity, exact continuation index and contiguous offsets across frames.
/// Decode transfer begin keeps this client operation’s decoding or state decision in one place.
fn decode_transfer_begin(body) {
  use fields <- result.try(body_fields(body))
  use _ <- result.try(transfer_identifier(fields, "snapshot_id"))
  use _ <- result.try(nonnegative_field(fields, "next_seq"))
  use _ <- result.try(
    list.try_each(
      ["session_id", "epoch", "incarnation", "connection_id"],
      fn(key) { transfer_identifier(fields, key) |> result.map(fn(_) { Nil }) },
    ),
  )
  use window <- result.try(required_string(fields, "window"))
  use role <- result.try(required_string(fields, "role"))
  use _ <- result.try(nullable_sequence(fields, "oldest_seq"))
  use _ <- result.try(
    list.key_find(fields, "origin") |> result.replace_error("origin required"),
  )
  use _ <- result.try(
    origin.decode_field(fields) |> result.replace_error("invalid origin"),
  )

  // This branch resolves the decode transfer chunk decision before the operation proceeds.
  case
    list.contains(
      ["recent", "catch_up", "history", "lineage", "escalations", "decided"],
      window,
    ),
    list.contains(["owner", "operator", "observer"], role),
    list.key_find(fields, "complete_history"),
    list.key_find(fields, "record_bytes_limit"),
    list.key_find(fields, "fragment_bytes_limit")
  {
    True,
      True,
      Ok(json.Bool(False)),
      Ok(json.Int(33_554_432)),
      Ok(json.Int(24_576))
    -> Ok(SnapshotBegin(body))
    _, _, _, _, _ -> Error("invalid transfer window, role, or bounds")
  }
}

/// Decode transfer chunk keeps this client operation’s decoding or state decision in one place.
fn decode_transfer_chunk(body) {
  use fields <- result.try(body_fields(body))
  use _ <- result.try(transfer_identifier(fields, "snapshot_id"))
  use _ <- result.try(nonnegative_field(fields, "index"))
  use record_id <- result.try(transfer_identifier(fields, "record_id"))
  use total <- result.try(nonnegative_field(fields, "total_bytes"))
  use offset <- result.try(nonnegative_field(fields, "offset"))
  use encoded <- result.try(required_string(fields, "data"))

  // This match resolves string.byte_size(encoded) <= 32_768 before the enclosing validation continues.
  use _ <- result.try(case string.byte_size(encoded) <= 32_768 {
    True -> Ok(Nil)
    False -> Error("encoded fragment is too large")
  })

  use bytes <- result.try(
    bit_array.base64_decode(encoded)
    |> result.replace_error("invalid fragment base64"),
  )
  let size = bit_array.byte_size(bytes)
  use kind <- result.try(required_string(fields, "kind"))
  use seq <- result.try(nullable_sequence(fields, "record_seq"))

  // This branch enforces the decode transfer chunk boundary before the next operation.
  use _ <- result.try(
    case
      size > 0
      && size <= 24_576
      && offset + size <= total
      && total <= 33_554_432
    {
      True -> Ok(Nil)
      False -> Error("invalid fragment bounds")
    },
  )

  // This match resolves kind, record_id, seq before the surrounding protocol step continues.
  // This match resolves kind, record_id, seq before the enclosing validation continues.
  case kind, record_id, seq {
    "metadata", "metadata", None if total <= 2_097_152 -> Ok(SnapshotChunk(body))
    "entry", _, Some(seq) if seq > 0 -> {
      use _ <- result.try(
        ids.parse_entry_id(record_id)
        |> result.replace_error("invalid entry identity"),
      )
      Ok(SnapshotChunk(body))
    }
    _, _, _ -> Error("invalid fragment kind or record sequence")
  }
}

/// Decode transfer end keeps this client operation’s decoding or state decision in one place.
fn decode_transfer_end(body) {
  use fields <- result.try(body_fields(body))
  use _ <- result.try(transfer_identifier(fields, "snapshot_id"))
  use _ <- result.try(nonnegative_field(fields, "index"))
  use _ <- result.try(nonnegative_field(fields, "next_seq"))
  use _ <- result.try(nullable_sequence(fields, "more_after"))
  Ok(SnapshotEnd(body))
}

/// Transfer identifier keeps this client operation’s decoding or state decision in one place.
fn transfer_identifier(fields, key) {
  use value <- result.try(required_string(fields, key))

  // This match resolves string.byte_size(value) > 0 && string.byte_size(value) <= 256 before the surrounding protocol step continues.
  // This match resolves string.byte_size(value) > 0 && string.byte_size(value) <= 256 before the enclosing validation continues.
  case string.byte_size(value) > 0 && string.byte_size(value) <= 256 {
    True -> Ok(value)
    False -> Error(key <> " must contain 1 to 256 bytes")
  }
}

/// Nullable sequence keeps this client operation’s decoding or state decision in one place.
fn nullable_sequence(fields, key) {
  // This match resolves list.key_find(fields, key) before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, key) before the enclosing validation continues.
  case list.key_find(fields, key) {
    Ok(json.Null) -> Ok(None)
    Ok(json.Int(value)) if value >= 0 -> Ok(Some(value))
    Ok(_) | Error(Nil) -> Error(key <> " must be null or a nonnegative integer")
  }
}

/// Decode snapshot keeps this client operation’s decoding or state decision in one place.
fn decode_snapshot(body: JsonValue) -> Result(Event, String) {
  use fields <- result.try(body_fields(body))
  use mode <- result.try(required_string(fields, "mode"))

  // This match resolves mode before the surrounding protocol step continues.
  // This match resolves mode before the enclosing validation continues.
  case mode {
    "evolution" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing evolution board"),
      )
      Ok(SnapshotEvent(EvolutionSnapshot(board:)))
    }
    "full" -> {
      use session <- result.try(required_string(fields, "session"))
      use next_seq <- result.try(required_int(fields, "next_seq"))
      use strands <- result.try(decode_strands(fields))

      // This match validates the input shape before constructing its result.
      use entries <- result.try(case list.key_find(fields, "entries") {
        Error(Nil) -> Ok([])
        Ok(json.Array(items)) -> list.try_map(items, decode_entry_record)
        Ok(_) -> Error("entries must be an array")
      })

      // This match validates the input shape before constructing its result.
      use escalations <- result.try(case list.key_find(fields, "escalations") {
        Error(Nil) -> Ok([])
        Ok(json.Array(items)) -> list.try_map(items, decode_escalation)
        Ok(_) -> Error("escalations must be an array")
      })

      // This match validates the input shape before constructing its result.
      use usage_value <- result.try(case list.key_find(fields, "usage") {
        Ok(value) -> Ok(value)
        Error(Nil) -> Error("a usage object is required")
      })

      use usage <- result.try(
        codec.decode_usage(usage_value)
        |> result.map_error(fn(report) { report.expected }),
      )
      use remote_usage <- result.try(remote_usage.decode_all(fields))
      Ok(
        SnapshotEvent(FullSnapshot(
          session:,
          next_seq:,
          strands:,
          entries:,
          escalations:,
          usage:,
          remote_usage:,
        )),
      )
    }
    "resume" -> {
      use next_seq <- result.try(required_int(fields, "next_seq"))
      Ok(SnapshotEvent(ResumeSnapshot(next_seq:)))
    }
    "strands" -> {
      use strands <- result.try(decode_strands(fields))
      Ok(SnapshotEvent(StrandsSnapshot(strands:)))
    }
    "config" -> {
      // This match validates the input shape before constructing its result.
      use config <- result.try(case list.key_find(fields, "config") {
        Ok(config) -> Ok(config)
        Error(Nil) -> Error("a config object is required")
      })

      Ok(SnapshotEvent(ConfigSnapshot(config:)))
    }
    "models" -> {
      // This match validates the input shape before constructing its result.
      use models <- result.try(case list.key_find(fields, "models") {
        Error(Nil) -> Ok([])
        Ok(json.Array(items)) -> list.try_map(items, decode_model_info)
        Ok(_) -> Error("models must be an array")
      })

      Ok(SnapshotEvent(ModelsSnapshot(models:)))
    }
    "skills" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing skills board"),
      )
      Ok(SnapshotEvent(SkillsSnapshot(board:)))
    }
    "notes" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing notes board"),
      )
      Ok(SnapshotEvent(NotesSnapshot(board:)))
    }
    "worktree_diff" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing worktree_diff board"),
      )
      Ok(SnapshotEvent(WorktreeDiffSnapshot(board:)))
    }
    "btw" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing side board"),
      )
      use _ <- result.try(btw.decode(board))
      Ok(SnapshotEvent(BtwSnapshot(board)))
    }
    "context" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing context board"),
      )
      Ok(SnapshotEvent(ContextSnapshot(board:)))
    }
    "remote_children" -> {
      use children <- result.try(remote_agent.decode_all(fields))
      Ok(SnapshotEvent(RemoteChildrenSnapshot(children:)))
    }
    "child_history" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing transcript board"),
      )
      Ok(SnapshotEvent(ChildHistorySnapshot(board:)))
    }
    "live_jobs" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing live_jobs board"),
      )
      Ok(SnapshotEvent(LiveJobsSnapshot(board:)))
    }
    "advisor_pending" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing advisor_pending board"),
      )
      Ok(SnapshotEvent(AdvisorPendingSnapshot(board:)))
    }
    "block_summaries" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing block_summaries board"),
      )
      Ok(SnapshotEvent(BlockSummariesSnapshot(board:)))
    }
    "goal" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing goal board"),
      )
      Ok(SnapshotEvent(GoalSnapshot(board:)))
    }
    "queued_input" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing queued input board"),
      )
      Ok(SnapshotEvent(QueuedInputSnapshot(board:)))
    }
    "schedules" -> {
      // This match validates the input shape before constructing its result.
      use schedules <- result.try(case list.key_find(fields, "schedules") {
        Error(Nil) -> Ok([])
        Ok(json.Array(items)) -> list.try_map(items, decode_schedule_info)
        Ok(_) -> Error("schedules must be an array")
      })

      Ok(SnapshotEvent(SchedulesSnapshot(schedules:)))
    }
    "permissions" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing permissions board"),
      )
      Ok(SnapshotEvent(PermissionsSnapshot(board:)))
    }
    "proposals" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing proposals board"),
      )
      Ok(SnapshotEvent(ProposalsSnapshot(board:)))
    }
    "memory" -> {
      use board <- result.try(
        list.key_find(fields, "board")
        |> result.replace_error("missing memory board"),
      )
      Ok(SnapshotEvent(MemorySnapshot(board:)))
    }
    "profile" -> {
      use current <- result.try(optional_string(fields, "profile"))

      // This match validates the input shape before constructing its result.
      use available <- result.try(case list.key_find(fields, "available") {
        Error(Nil) -> Ok([])
        Ok(json.Array(items)) ->
          list.try_map(items, fn(item) {
            // This match resolves item before the surrounding protocol step continues.
            case item {
              json.String(name) -> Ok(name)
              json.Object(_)
              | json.Array(_)
              | json.Int(_)
              | json.Float(_)
              | json.Bool(_)
              | json.Null ->
                Error("available must be an array of profile names")
            }
          })
        Ok(_) -> Error("available must be an array")
      })

      use switched <- result.try(optional_int(fields, "moved"))
      Ok(SnapshotEvent(ProfileSnapshot(current:, available:, switched:)))
    }
    other -> Error("unknown snapshot mode: " <> other)
  }
}

/// Decode schedule info keeps this client operation’s decoding or state decision in one place.
fn decode_schedule_info(value: JsonValue) -> Result(ScheduleInfo, String) {
  use fields <- result.try(body_fields(value))
  use name <- result.try(required_string(fields, "name"))
  use target <- result.try(required_string(fields, "target"))
  use owner <- result.try(required_string(fields, "owner"))
  use when <- result.try(required_string(fields, "when"))

  // The wire's boolean becomes the domain's two variants here and
  // nowhere else, so nothing above this line carries the polarity.
  // This match resolves list.key_find(fields, "wake") before the enclosing validation continues.
  use wake <- result.try(case list.key_find(fields, "wake") {
    Ok(json.Bool(True)) -> Ok(WakesIdle)
    Ok(json.Bool(False)) -> Ok(SteersOnly)
    Ok(_) -> Error("wake must be a boolean")
    Error(Nil) -> Error("wake is required")
  })

  use fired <- result.try(required_int(fields, "fired"))
  use body <- result.try(required_string(fields, "body"))
  Ok(ScheduleInfo(name:, target:, owner:, when:, wake:, fired:, body:))
}

/// Decode model info keeps this client operation’s decoding or state decision in one place.
fn decode_model_info(value: JsonValue) -> Result(ModelInfo, String) {
  use fields <- result.try(body_fields(value))
  use name <- result.try(required_string(fields, "name"))
  use dialect <- result.try(required_string(fields, "dialect"))
  use model_id <- result.try(required_string(fields, "model_id"))
  use roles <- result.try(string_array(fields, "roles"))
  use active <- result.try(string_array(fields, "active"))
  Ok(ModelInfo(name:, dialect:, model_id:, roles:, active:))
}

// A possibly-absent array of strings (absent reads as empty).
/// String array keeps this client operation’s decoding or state decision in one place.
fn string_array(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(List(String), String) {
  // This match resolves list.key_find(fields, key) before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, key) before the enclosing validation continues.
  case list.key_find(fields, key) {
    Error(Nil) -> Ok([])
    Ok(json.Array(items)) ->
      list.try_map(items, fn(item) {
        // This match resolves item before the surrounding protocol step continues.
        case item {
          json.String(text) -> Ok(text)
          _ -> Error(key <> " entries must be strings")
        }
      })
    Ok(_) -> Error(key <> " must be an array of strings")
  }
}

/// Decode strands keeps this client operation’s decoding or state decision in one place.
fn decode_strands(
  fields: List(#(String, JsonValue)),
) -> Result(List(Strand), String) {
  // This match resolves list.key_find(fields, "strands") before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, "strands") before the enclosing validation continues.
  case list.key_find(fields, "strands") {
    Error(Nil) -> Ok([])
    Ok(json.Array(items)) -> list.try_map(items, decode_strand)
    Ok(_) -> Error("strands must be an array")
  }
}

/// Decode strand keeps this client operation’s decoding or state decision in one place.
fn decode_strand(value: JsonValue) -> Result(Strand, String) {
  use fields <- result.try(body_fields(value))
  use id <- result.try(required_string(fields, "id"))
  use name <- result.try(optional_string(fields, "name"))
  use leaf <- result.try(optional_string(fields, "leaf"))

  // This match resolves list.key_find(fields, "live_op") before the enclosing validation continues.
  use live_op <- result.try(case list.key_find(fields, "live_op") {
    Error(Nil) -> Ok(None)
    Ok(value) -> {
      use live_fields <- result.try(body_fields(value))
      use op <- result.try(required_string(live_fields, "op"))
      use phase <- result.try(required_string(live_fields, "phase"))
      Ok(Some(LiveOp(op:, phase:)))
    }
  })

  Ok(Strand(id:, name:, leaf:, live_op:))
}

/// Decode entry record keeps this client operation’s decoding or state decision in one place.
fn decode_entry_record(value: JsonValue) -> Result(EntryRecord, String) {
  use fields <- result.try(body_fields(value))
  use strand <- result.try(required_string(fields, "strand"))

  // This match resolves list.key_find(fields, "entry") before the enclosing validation continues.
  use entry_value <- result.try(case list.key_find(fields, "entry") {
    Ok(value) -> Ok(value)
    Error(Nil) -> Error("an entry object is required")
  })

  use entry <- result.try(
    codec.decode_entry(codec_entry(entry_value))
    |> result.map_error(fn(report) { report.expected }),
  )
  Ok(EntryRecord(strand:, entry:))
}

/// Decode escalation preserves the client boundary contract for this value.
///
/// ## Examples
///
/// ```gleam
/// decode_escalation(...)
/// ```
pub fn decode_escalation(value: JsonValue) -> Result(EscalationRecord, String) {
  use fields <- result.try(body_fields(value))
  use seq <- result.try(nonnegative_field(fields, "seq"))
  use origin <- result.try(
    origin.decode_field(fields) |> result.replace_error("invalid origin"),
  )
  use escalation_id <- result.try(required_string(fields, "escalation_id"))
  use op <- result.try(required_string(fields, "op"))
  use strand <- result.try(required_string(fields, "strand"))
  use status <- result.try(required_string(fields, "status"))

  // This match resolves list.key_find(fields, "denial") before the enclosing validation continues.
  use denial <- result.try(case list.key_find(fields, "denial") {
    Error(Nil) -> Ok(None)
    Ok(value) -> {
      use denial <- result.try(decode_denial(value))
      Ok(Some(denial))
    }
  })

  use tool <- result.try(defaulted_string(fields, "tool"))
  use action <- result.try(defaulted_string(fields, "action"))
  use preview <- result.try(defaulted_string(fields, "preview"))
  use asked <- result.try(
    optional_int(fields, "asked") |> result.map(option.unwrap(_, 0)),
  )
  use placement <- result.try(optional_string(fields, "placement"))

  // This match resolves list.key_find(fields, "admitted") before the enclosing validation continues.
  use admitted <- result.try(case list.key_find(fields, "admitted") {
    Error(Nil) -> Ok(None)
    Ok(json.Array(items)) ->
      list.try_map(items, decode_grant) |> result.map(Some)
    Ok(_) -> Error("admitted must be an array of grants")
  })

  Ok(EscalationRecord(
    escalation_id:,
    op:,
    strand:,
    status:,
    tool:,
    action:,
    preview:,
    asked:,
    denial:,
    seq:,
    origin:,
    placement:,
    admitted:,
  ))
}

// Absent reads as empty — that is the tolerance the additive fields
// were specified with — but present-and-not-a-string is still a
// malformed body, the same distinction `optional_string` draws.
/// Defaulted string keeps this client operation’s decoding or state decision in one place.
fn defaulted_string(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(String, String) {
  optional_string(fields, key) |> result.map(option.unwrap(_, ""))
}

/// Nonnegative field keeps this client operation’s decoding or state decision in one place.
fn nonnegative_field(fields, key) {
  // This match resolves list.key_find(fields, key) before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, key) before the enclosing validation continues.
  case list.key_find(fields, key) {
    Ok(json.Int(value)) if value >= 0 -> Ok(value)
    Ok(_) | Error(Nil) -> Error(key <> " must be a nonnegative integer")
  }
}

/// Decode denial keeps this client operation’s decoding or state decision in one place.
fn decode_denial(value: JsonValue) -> Result(Denial, String) {
  use fields <- result.try(body_fields(value))
  use reason <- result.try(required_string(fields, "reason"))
  use source <- result.try(required_string(fields, "source"))

  // This match resolves list.key_find(fields, "enforcement") before the enclosing validation continues.
  use enforcement <- result.try(case list.key_find(fields, "enforcement") {
    Error(Nil) -> Ok(None)
    Ok(json.Array(items)) ->
      items
      |> list.try_map(fn(item) {
        // This match resolves item before the surrounding protocol step continues.
        case item {
          json.String(text) -> Ok(text)
          _ -> Error("enforcement entries must be strings")
        }
      })
      |> result.map(Some)
    Ok(_) -> Error("enforcement must be an array of strings")
  })

  // This match resolves list.key_find(fields, "wanted") before the enclosing validation continues.
  use wanted <- result.try(case list.key_find(fields, "wanted") {
    Error(Nil) -> Ok([])
    Ok(json.Array(items)) -> list.try_map(items, decode_grant)
    Ok(_) -> Error("wanted must be an array of grants")
  })

  Ok(Denial(reason:, source:, enforcement:, wanted:))
}

// --- the wire grant vocabulary ---------------------------------------------

/// Encodes one `broker/policy.Grant` in the protocol's grant vocabulary
/// (`type`-discriminated; limit fields named `cpu_seconds`,
/// `wall_seconds`, ...). The internal escalation vocabulary the harness
/// stores (`grant`-discriminated, wire limit names) lives in
/// `client/grants`.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.encode_grant(policy.GrantEnv(name: "PATH"))
///   == json.Object([
///     #("type", json.String("env")),
///     #("name", json.String("PATH")),
///   ])
/// ```
///
pub fn encode_grant(grant: Grant) -> JsonValue {
  // This match resolves grant before the surrounding protocol step continues.
  // This match resolves grant before the enclosing validation continues.
  case grant {
    policy.GrantWritableRoot(path:) ->
      json.Object([
        #("type", json.String("writable_root")),
        #("path", json.String(path)),
      ])
    policy.GrantReadableRoot(path:) ->
      json.Object([
        #("type", json.String("readable_root")),
        #("path", json.String(path)),
      ])
    policy.GrantNetwork(network:) ->
      json.Object([
        #("type", json.String("network")),
        #("network", encode_network(network)),
      ])
    policy.GrantEnv(name:) ->
      json.Object([
        #("type", json.String("env")),
        #("name", json.String(name)),
      ])
    policy.GrantLimit(field:, value:) ->
      json.Object([
        #("type", json.String("limit")),
        #("field", json.String(limit_field_to_string(field))),
        #("value", json.Int(value)),
      ])
    policy.GrantScratch(scratch:) ->
      json.Object([
        #("type", json.String("scratch")),
        #("scratch", encode_scratch(scratch)),
      ])
  }
}

/// Decodes one grant from the protocol's wire vocabulary. Total.
///
/// ## Examples
///
/// ```gleam
/// // protocol.decode_grant(value) == Ok(policy.GrantEnv(name: "PATH"))
/// ```
///
pub fn decode_grant(value: JsonValue) -> Result(Grant, String) {
  use fields <- result.try(body_fields(value))
  use kind <- result.try(required_string(fields, "type"))

  // This match resolves kind before the surrounding protocol step continues.
  // This match resolves kind before the enclosing validation continues.
  case kind {
    "writable_root" -> {
      use path <- result.try(required_string(fields, "path"))
      Ok(policy.GrantWritableRoot(path:))
    }
    "readable_root" -> {
      use path <- result.try(required_string(fields, "path"))
      Ok(policy.GrantReadableRoot(path:))
    }
    "network" -> {
      // This match validates the input shape before constructing its result.
      use network_value <- result.try(case list.key_find(fields, "network") {
        Ok(value) -> Ok(value)
        Error(Nil) -> Error("a network object is required")
      })

      use network <- result.try(decode_network(network_value))
      Ok(policy.GrantNetwork(network:))
    }
    "env" -> {
      use name <- result.try(required_string(fields, "name"))
      Ok(policy.GrantEnv(name:))
    }
    "limit" -> {
      use field_text <- result.try(required_string(fields, "field"))
      use field <- result.try(parse_limit_field(field_text))
      use value <- result.try(required_int(fields, "value"))
      Ok(policy.GrantLimit(field:, value:))
    }
    "scratch" -> {
      // This match validates the input shape before constructing its result.
      use scratch_value <- result.try(case list.key_find(fields, "scratch") {
        Ok(value) -> Ok(value)
        Error(Nil) -> Error("a scratch object is required")
      })

      use scratch <- result.try(decode_scratch(scratch_value))
      Ok(policy.GrantScratch(scratch:))
    }
    other -> Error("unknown grant type: " <> other)
  }
}

/// Encode network keeps this client operation’s decoding or state decision in one place.
fn encode_network(network: policy.NetworkPolicy) -> JsonValue {
  // This match resolves network before the surrounding protocol step continues.
  // This match resolves network before the enclosing validation continues.
  case network {
    policy.NetworkOff -> json.Object([#("mode", json.String("off"))])
    policy.NetworkLoopback -> json.Object([#("mode", json.String("loopback"))])
    policy.NetworkFull -> json.Object([#("mode", json.String("full"))])
    policy.NetworkProxy(allow:, deny:, proxy:) ->
      json.Object(list.append(
        [
          #("mode", json.String("proxy")),
          #("allow", json.Array(list.map(allow, json.String))),
        ],
        list.append(deny_fields(deny), [#("proxy", json.String(proxy))]),
      ))
  }
}

// The deny list as JSON fields, written only when it names a host. A policy
// without denies encodes to exactly the keys the golden fixtures pin, so
// `deny` sits between `allow` and `proxy` and never moves the others.
fn deny_fields(deny: List(String)) -> List(#(String, JsonValue)) {
  case deny {
    [] -> []
    [_, ..] -> [#("deny", json.Array(list.map(deny, json.String)))]
  }
}

/// Decode network keeps this client operation’s decoding or state decision in one place.
fn decode_network(value: JsonValue) -> Result(policy.NetworkPolicy, String) {
  use fields <- result.try(body_fields(value))
  use mode <- result.try(required_string(fields, "mode"))

  // This match resolves mode before the surrounding protocol step continues.
  // This match resolves mode before the enclosing validation continues.
  case mode {
    "off" -> Ok(policy.NetworkOff)
    "loopback" -> Ok(policy.NetworkLoopback)
    "full" -> Ok(policy.NetworkFull)
    "proxy" -> {
      // This match validates the input shape before constructing its result.
      use allow <- result.try(case list.key_find(fields, "allow") {
        Error(Nil) -> Ok([])
        Ok(json.Array(items)) ->
          list.try_map(items, fn(item) {
            // This match resolves item before the surrounding protocol step continues.
            case item {
              json.String(host) -> Ok(host)
              _ -> Error("allow entries must be strings")
            }
          })
        Ok(_) -> Error("allow must be an array of host globs")
      })

      // The deny list is optional: a grant encoded before it existed
      // carries none, which is the same grant as an empty list.
      use deny <- result.try(case list.key_find(fields, "deny") {
        Error(Nil) -> Ok([])
        Ok(json.Array(items)) ->
          list.try_map(items, fn(item) {
            case item {
              json.String(host) -> Ok(host)
              _ -> Error("deny entries must be strings")
            }
          })
        Ok(_) -> Error("deny must be an array of host globs")
      })

      use proxy <- result.try(required_string(fields, "proxy"))
      Ok(policy.NetworkProxy(allow:, deny:, proxy:))
    }
    other -> Error("unknown network mode: " <> other)
  }
}

/// Encode scratch keeps this client operation’s decoding or state decision in one place.
fn encode_scratch(scratch: policy.Scratch) -> JsonValue {
  // This match resolves scratch before the surrounding protocol step continues.
  // This match resolves scratch before the enclosing validation continues.
  case scratch {
    policy.ScratchTmpfs -> json.Object([#("mode", json.String("tmpfs"))])
    policy.ScratchPath(path:) ->
      json.Object([
        #("mode", json.String("path")),
        #("path", json.String(path)),
      ])
  }
}

/// Decode scratch keeps this client operation’s decoding or state decision in one place.
fn decode_scratch(value: JsonValue) -> Result(policy.Scratch, String) {
  use fields <- result.try(body_fields(value))
  use mode <- result.try(required_string(fields, "mode"))

  // This match resolves mode before the surrounding protocol step continues.
  // This match resolves mode before the enclosing validation continues.
  case mode {
    "tmpfs" -> Ok(policy.ScratchTmpfs)
    "path" -> {
      use path <- result.try(required_string(fields, "path"))
      Ok(policy.ScratchPath(path:))
    }
    other -> Error("unknown scratch mode: " <> other)
  }
}

/// The wire name of one limit field: `cpu_seconds`, `wall_seconds`,
/// `mem_bytes`, `pids`, `fsize_bytes`, or `output_bytes`.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.limit_field_to_string(policy.CpuSeconds) == "cpu_seconds"
/// ```
///
pub fn limit_field_to_string(field: policy.LimitField) -> String {
  // This match resolves field before the surrounding protocol step continues.
  // This match resolves field before the enclosing validation continues.
  case field {
    policy.CpuSeconds -> "cpu_seconds"
    policy.WallSeconds -> "wall_seconds"
    policy.MemBytes -> "mem_bytes"
    policy.Pids -> "pids"
    policy.FsizeBytes -> "fsize_bytes"
    policy.OutputBytes -> "output_bytes"
  }
}

/// Parses one limit-field wire name.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.parse_limit_field("pids") == Ok(policy.Pids)
/// ```
///
pub fn parse_limit_field(text: String) -> Result(policy.LimitField, String) {
  // This match resolves text before the surrounding protocol step continues.
  // This match resolves text before the enclosing validation continues.
  case text {
    "cpu_seconds" -> Ok(policy.CpuSeconds)
    "wall_seconds" -> Ok(policy.WallSeconds)
    "mem_bytes" -> Ok(policy.MemBytes)
    "pids" -> Ok(policy.Pids)
    "fsize_bytes" -> Ok(policy.FsizeBytes)
    "output_bytes" -> Ok(policy.OutputBytes)
    other -> Error("unknown limit field: " <> other)
  }
}

// --- shared helpers --------------------------------------------------------

// Builds an object keeping only the present fields, in the given order.
/// Object of keeps this client operation’s decoding or state decision in one place.
fn object_of(fields: List(#(String, Option(JsonValue)))) -> JsonValue {
  fields
  |> list.filter_map(fn(field) {
    let #(name, value) = field

    // This match resolves value before the surrounding protocol step continues.
    // This match resolves value before the enclosing validation continues.
    case value {
      Some(value) -> Ok(#(name, value))
      None -> Error(Nil)
    }
  })
  |> json.Object
}

/// Envelope fields keeps this client operation’s decoding or state decision in one place.
fn envelope_fields(
  value: JsonValue,
  id: Option(Int),
) -> Result(List(#(String, JsonValue)), ProtocolFault) {
  // This match resolves value before the surrounding protocol step continues.
  // This match resolves value before the enclosing validation continues.
  case value {
    json.Object(fields) -> Ok(fields)
    _ -> Error(BadEnvelope(reason: "a json object envelope", id:))
  }
}

/// Check version keeps this client operation’s decoding or state decision in one place.
fn check_version(
  fields: List(#(String, JsonValue)),
  id: Option(Int),
) -> Result(Nil, ProtocolFault) {
  // This match resolves list.key_find(fields, "v") before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, "v") before the enclosing validation continues.
  case list.key_find(fields, "v") {
    Ok(json.Int(v)) if v == version -> Ok(Nil)
    _ ->
      Error(BadEnvelope(
        reason: "protocol version " <> int.to_string(version),
        id:,
      ))
  }
}

/// Body fields keeps this client operation’s decoding or state decision in one place.
fn body_fields(value: JsonValue) -> Result(List(#(String, JsonValue)), String) {
  // This match resolves value before the surrounding protocol step continues.
  // This match resolves value before the enclosing validation continues.
  case value {
    json.Object(fields) -> Ok(fields)
    _ -> Error("a json object body")
  }
}

/// The longest objective `goal_set` accepts, in characters (protocol 044
/// §1).
///
/// It is enforced here rather than left to the cell, and that is the point
/// of having a number at all: the objective is rendered into every goal
/// feed the reviewer reads and into every board the terminal draws, and a
/// pasted twenty-kilobyte objective was accepted by the server and then
/// refused by every client that tried to show it — a goal the operator
/// could pin and never see.
pub const objective_limit = 4000

// The objective, trimmed and bounded. Trimmed because a goal whose
// objective is whitespace names nothing and the cell's own decoder refuses
// the empty string, so accepting it here would pin a goal that cannot be
// read back. The refusal carries both counts, because "too long" without
// the numbers leaves the operator trimming by guesswork.
/// Bounded objective keeps this client operation’s decoding or state decision in one place.
fn bounded_objective(raw: String) -> Result(String, String) {
  let objective = string.trim(raw)
  let length = string.length(objective)

  // This match resolves objective, length > objective_limit before the surrounding protocol step continues.
  // This match resolves objective, length > objective_limit before the enclosing validation continues.
  case objective, length > objective_limit {
    "", _empty -> Error("objective must not be empty")

    _text, True ->
      Error(
        "objective is "
        <> int.to_string(length)
        <> " characters; the most a goal may carry is "
        <> int.to_string(objective_limit),
      )

    _text, False -> Ok(objective)
  }
}

// The check command as a body field, present only when there is one. An
// absent field is what both decoders read as "the operator named none",
// which `goal_set` takes as leave-it-alone and `goal_check` as clear-it, so
// a null would be a third spelling of a state that already has one.
/// Named check keeps this client operation’s decoding or state decision in one place.
fn named_check(
  key: String,
  command: Option(String),
) -> List(#(String, JsonValue)) {
  // This match resolves command before the surrounding protocol step continues.
  // This match resolves command before the enclosing validation continues.
  case command {
    None -> []
    Some(text) -> [#(key, json.String(text))]
  }
}

/// The longest check command `goal_set` and `goal_check` accept, in
/// characters (protocol 044 §8).
///
/// A shell command an operator would type to find out whether the work is
/// done is a line or two — `make check`, `go test ./... 2>&1 | tail -40` —
/// so this is generous by an order of magnitude and still small enough that
/// the cell, the panel row and the feed frame can each carry it whole. It is
/// bounded server-side for the reason the objective is: the command is
/// rendered into every goal feed the reviewer reads, and a pasted script
/// accepted here would be a check the operator could pin and never see.
pub const check_limit = 1000

// The check command, trimmed and bounded, absent or empty being no check.
//
// Empty and absent are the same answer deliberately: a terminal clearing the
// check sends the command away, and a terminal that sends an empty string
// means the same thing. The refusal carries both counts, because "too long"
// without the numbers leaves the operator trimming by guesswork.
/// Optional bounded check keeps this client operation’s decoding or state decision in one place.
fn optional_bounded_check(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Option(String), String) {
  // This match resolves list.key_find(fields, key) before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, key) before the enclosing validation continues.
  case list.key_find(fields, key) {
    Error(Nil) | Ok(json.Null) -> Ok(None)

    Ok(json.String(raw)) ->
      // This match resolves string.trim(raw), string.length(string.trim(raw)) > check_limit before the surrounding protocol step continues.
      case string.trim(raw), string.length(string.trim(raw)) > check_limit {
        "", _empty -> Ok(None)

        command, True ->
          Error(
            key
            <> " is "
            <> int.to_string(string.length(command))
            <> " characters; the most a goal check may carry is "
            <> int.to_string(check_limit),
          )

        command, False -> Ok(Some(command))
      }

    Ok(_other) -> Error(key <> " must be a string")
  }
}

/// Required string keeps this client operation’s decoding or state decision in one place.
fn required_string(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(String, String) {
  // This match resolves list.key_find(fields, key) before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, key) before the enclosing validation continues.
  case list.key_find(fields, key) {
    Ok(json.String(text)) -> Ok(text)
    Ok(_) -> Error(key <> " must be a string")
    Error(Nil) -> Error(key <> " is required")
  }
}

/// Optional string keeps this client operation’s decoding or state decision in one place.
fn optional_string(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Option(String), String) {
  // This match resolves list.key_find(fields, key) before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, key) before the enclosing validation continues.
  case list.key_find(fields, key) {
    Error(Nil) -> Ok(None)
    Ok(json.String(text)) -> Ok(Some(text))
    Ok(_) -> Error(key <> " must be a string")
  }
}

/// Required int keeps this client operation’s decoding or state decision in one place.
fn required_int(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Int, String) {
  // This match resolves list.key_find(fields, key) before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, key) before the enclosing validation continues.
  case list.key_find(fields, key) {
    Ok(json.Int(value)) -> Ok(value)
    Ok(_) -> Error(key <> " must be an integer")
    Error(Nil) -> Error(key <> " is required")
  }
}

const profile_words =
  // This match resolves letters, numbers, _ and -, starting with a letter" before the enclosing validation continues.
  "profile must be a name of lowercase letters, numbers, _ and -, starting with a letter"

// The optional profile of a `profile_set`. An absent field is the default
// roles. A field that is present must be a profile name: null, the empty
// string and a malformed name are refused rather than read as the default, so
// a misspelled name can never move a session onto the default roles.
/// Optional profile keeps this client operation’s decoding or state decision in one place.
fn optional_profile(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  // This match resolves list.key_find(fields, "profile") before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, "profile") before the enclosing validation continues.
  case list.key_find(fields, "profile") {
    Error(Nil) -> Ok(None)
    Ok(json.String(name)) ->
      // This match resolves catalogue.is_profile_name(name) before the surrounding protocol step continues.
      case catalogue.is_profile_name(name) {
        True -> Ok(Some(name))
        False -> Error(profile_words)
      }
    Ok(_) -> Error(profile_words)
  }
}

/// Optional int keeps this client operation’s decoding or state decision in one place.
fn optional_int(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Option(Int), String) {
  // This match resolves list.key_find(fields, key) before the surrounding protocol step continues.
  // This match resolves list.key_find(fields, key) before the enclosing validation continues.
  case list.key_find(fields, key) {
    Error(Nil) -> Ok(None)
    Ok(json.Int(value)) -> Ok(Some(value))
    Ok(_) -> Error(key <> " must be an integer")
  }
}

// --- the wire form of codec-encoded entries --------------------------------

// codec → wire: rewrites assistant content blocks (in messages and in
// compaction retained tails) into the fixture-pinned shapes.
/// Wire entry keeps this client operation’s decoding or state decision in one place.
fn wire_entry(value: JsonValue) -> JsonValue {
  map_object_field(value, "message", wire_message)
  |> map_object_field("retainedTail", fn(tail) {
    // This match resolves tail before the surrounding protocol step continues.
    // This match resolves tail before the enclosing validation continues.
    case tail {
      json.Array(items) -> json.Array(list.map(items, wire_message))
      other -> other
    }
  })
}

// wire → codec: the inverse rewrite, applied before total decoding.
/// Codec entry keeps this client operation’s decoding or state decision in one place.
fn codec_entry(value: JsonValue) -> JsonValue {
  map_object_field(value, "message", codec_message)
  |> map_object_field("retainedTail", fn(tail) {
    // This match resolves tail before the surrounding protocol step continues.
    // This match resolves tail before the enclosing validation continues.
    case tail {
      json.Array(items) -> json.Array(list.map(items, codec_message))
      other -> other
    }
  })
}

/// Wire message keeps this client operation’s decoding or state decision in one place.
fn wire_message(value: JsonValue) -> JsonValue {
  map_object_field(value, "content", fn(content) {
    // This match resolves content before the surrounding protocol step continues.
    // This match resolves content before the enclosing validation continues.
    case content {
      json.Array(items) -> json.Array(list.map(items, wire_block))
      other -> other
    }
  })
}

/// Codec message keeps this client operation’s decoding or state decision in one place.
fn codec_message(value: JsonValue) -> JsonValue {
  map_object_field(value, "content", fn(content) {
    // This match resolves content before the surrounding protocol step continues.
    // This match resolves content before the enclosing validation continues.
    case content {
      json.Array(items) -> json.Array(list.map(items, codec_block))
      other -> other
    }
  })
}

/// Wire block keeps this client operation’s decoding or state decision in one place.
fn wire_block(value: JsonValue) -> JsonValue {
  // This match resolves value before the surrounding protocol step continues.
  // This match resolves value before the enclosing validation continues.
  case value {
    json.Object(fields) ->
      // This match resolves list.key_find(fields, "type") before the surrounding protocol step continues.
      case list.key_find(fields, "type") {
        // The wire nests the call under `toolCall`; the codec inlines it.
        Ok(json.String("toolCall")) ->
          json.Object([
            #("type", json.String("toolCall")),
            #(
              "toolCall",
              json.Object(list.filter(fields, fn(field) { field.0 != "type" })),
            ),
          ])

        // The wire always carries `redacted`; the codec omits `false`.
        Ok(json.String("thinking")) ->
          // This match resolves list.key_find(fields, "redacted") before the surrounding protocol step continues.
          case list.key_find(fields, "redacted") {
            Ok(_) -> value
            Error(Nil) ->
              json.Object(
                list.append(fields, [#("redacted", json.Bool(False))]),
              )
          }
        _ -> value
      }
    other -> other
  }
}

/// Codec block keeps this client operation’s decoding or state decision in one place.
fn codec_block(value: JsonValue) -> JsonValue {
  // This match resolves value before the surrounding protocol step continues.
  // This match resolves value before the enclosing validation continues.
  case value {
    json.Object(fields) ->
      // This match resolves list.key_find(fields, "type"), list.key_find(fields, "toolCall") before the surrounding protocol step continues.
      case list.key_find(fields, "type"), list.key_find(fields, "toolCall") {
        Ok(json.String("toolCall")), Ok(json.Object(call_fields)) ->
          json.Object([#("type", json.String("toolCall")), ..call_fields])
        _, _ -> value
      }
    other -> other
  }
}

/// Map object field keeps this client operation’s decoding or state decision in one place.
fn map_object_field(
  value: JsonValue,
  key: String,
  change: fn(JsonValue) -> JsonValue,
) -> JsonValue {
  // This match resolves value before the surrounding protocol step continues.
  // This match resolves value before the enclosing validation continues.
  case value {
    json.Object(fields) ->
      json.Object(
        list.map(fields, fn(field) {
          // This match resolves field.0 == key before the surrounding protocol step continues.
          case field.0 == key {
            True -> #(key, change(field.1))
            False -> field
          }
        }),
      )
    other -> other
  }
}

// --- wire serialization ----------------------------------------------------

/// Serializes a value for the wire. Identical to `core/json.to_string`
/// except for float rendering: the golden fixtures print floats the way
/// Go's `encoding/json` does — positional digits for decimal exponents
/// in `(-7, 21)` (`0.00027`), scientific only outside that range —
/// where the BEAM's shortest form goes scientific much sooner
/// (`2.7e-4`). Both parse to the same value; the fixtures pin the
/// bytes, so the wire follows Go.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.to_wire_text(json.Array([json.Float(0.00027)]))
///   == "[0.00027]"
/// ```
///
pub fn to_wire_text(value: JsonValue) -> String {
  // This match resolves value before the surrounding protocol step continues.
  // This match resolves value before the enclosing validation continues.
  case value {
    json.Null -> "null"
    json.Bool(True) -> "true"
    json.Bool(False) -> "false"
    json.Int(number) -> int.to_string(number)
    json.Float(number) -> wire_float(number)
    json.String(_) -> json_codec.to_string(value)
    json.Array(items) ->
      "[" <> string.join(list.map(items, to_wire_text), ",") <> "]"
    json.Object(fields) ->
      "{"
      <> string.join(
        list.map(fields, fn(field) {
          json_codec.to_string(json.String(field.0))
          <> ":"
          <> to_wire_text(field.1)
        }),
        ",",
      )
      <> "}"
  }
}

// Renders one float Go-style: take the BEAM's shortest form and, when
// it chose scientific notation with a decimal exponent in Go's
// positional range, expand it positionally. Anything outside the range
// keeps the BEAM form (still valid JSON parsing to the same value).
/// Wire float keeps this client operation’s decoding or state decision in one place.
fn wire_float(number: Float) -> String {
  let text = float.to_string(number)

  // This match resolves string.split_once(text, "e") before the surrounding protocol step continues.
  // This match resolves string.split_once(text, "e") before the enclosing validation continues.
  case string.split_once(text, "e") {
    Error(Nil) -> text
    Ok(#(mantissa, exponent_text)) ->
      expand_scientific(text, mantissa, exponent_text)
  }
}

/// Expand scientific keeps this client operation’s decoding or state decision in one place.
fn expand_scientific(
  text: String,
  mantissa: String,
  exponent_text: String,
) -> String {
  // This match resolves int.parse(exponent_text) before the surrounding protocol step continues.
  // This match resolves int.parse(exponent_text) before the enclosing validation continues.
  case int.parse(exponent_text) {
    Error(Nil) -> text
    Ok(exponent) -> positional_float(text, mantissa, exponent)
  }
}

/// Positional float keeps this client operation’s decoding or state decision in one place.
fn positional_float(text: String, mantissa: String, exponent: Int) -> String {
  // This match resolves mantissa before the enclosing validation continues.
  let #(sign, mantissa) = case mantissa {
    "-" <> rest -> #("-", rest)
    other -> #("", other)
  }

  // This match resolves string.split_once(mantissa, ".") before the enclosing validation continues.
  let #(whole, fraction) = case string.split_once(mantissa, ".") {
    Ok(#(whole, fraction)) -> #(whole, fraction)
    Error(Nil) -> #(mantissa, "")
  }

  let digits = whole <> fraction

  // The decimal point sits after `point` digits of `digits`.
  let point = string.length(whole) + exponent
  let total = string.length(digits)

  // This match resolves point > -7 && point < 21 before the surrounding protocol step continues.
  // This match resolves point > -7 && point < 21 before the enclosing validation continues.
  case point > -7 && point < 21 {
    False -> text
    True -> place_decimal_point(sign, digits, point, total)
  }
}

// `point <= 0`: the point sits before every digit, padded with zeros.
// `point >= total`: the point sits after every digit, padded the other
// way. Otherwise it falls inside `digits` and splits it in two.
/// Place decimal point keeps this client operation’s decoding or state decision in one place.
fn place_decimal_point(
  sign: String,
  digits: String,
  point: Int,
  total: Int,
) -> String {
  // This match resolves point <= 0 before the surrounding protocol step continues.
  // This match resolves point <= 0 before the enclosing validation continues.
  case point <= 0 {
    True -> sign <> "0." <> string.repeat("0", int.negate(point)) <> digits
    False ->
      // This match resolves point >= total before the surrounding protocol step continues.
      case point >= total {
        True -> sign <> digits <> string.repeat("0", point - total) <> ".0"
        False ->
          sign
          <> string.slice(digits, at_index: 0, length: point)
          <> "."
          <> string.slice(digits, at_index: point, length: total - point)
      }
  }
}

//// The session-facing operations: open/recover, prompt, steer,
//// follow-up, abort, close — plus the multi-strand surface (create a
//// subagent strand, send between strands, await another strand's
//// result), the `fact.*` blackboard, and durable escalation decisions.
////
//// Every admission here is a durable commit through the StorageWriter
//// plus an ephemeral doorbell (design §4.6): the payload travels in the
//// commit, the `Nudge` only wakes the strand early. The `_quietly`
//// variants commit without ringing the doorbell — schedulers (and the
//// doorbell-drop tests) rely on the strand's periodic checkpoint poll
//// finding the work anyway; a lost nudge costs latency, never data. How
//// much latency depends on what the strand was doing: a strand with an
//// operation open polls at `poll_interval_ms`, but one that is idle — which
//// is every strand a quiet acceptance opens work on — polls at
//// `idle_poll_interval_ms`, two minutes by default. A caller that wants the
//// work picked up promptly rings, and `send_to_strand_marking` is the
//// combination that does both.
////
//// A `Runtime` addresses one strand at a time (`Runtime.strand`);
//// `on_strand` rebinds the same tree to a sibling strand, so every
//// operation here works for subagents too. Subagents are strands
//// (design §4.2): same tree, own leaf register, own durable
//// configuration; `create_strand` seeds those registers (fork-in-place
//// at a chosen entry), starts the driver under the existing
//// StrandSupervisor, and accepts a task-brief run. Inter-strand
//// messaging is the queue machinery: `send_to_strand` durably enqueues a
//// steer onto the target's open run — or accepts a fresh run when the
//// target is idle — then rings its doorbell.
////
//// Abort is routed through the strand driver so the durable
//// `cancel_requested` marker serializes with the strand's own
//// transitions and live effects are cancelled by their owner; it is
//// idempotent and fire-and-forget (poll `await_result` for the aborted
//// terminal result).
////
//// Close is a controlled crash (pi §4.7): kill the tree — commits are
//// atomic in the storage actor, so durable state stops at a commit
//// boundary — then close the storage handle, releasing the SQLite
//// writer lease. No cancellation or terminal state is written; reopening
//// the session recovers every open operation on every strand (the
//// strand booter reads the strand set from the `strand.*` registers).
////
//// ## Flow
////
//// `open` → `prompt` → `accept_request` → `commit_admission` → `nudge` → `await_result` → `close`
////
//// 1. `open` (or `open_published`) boots the tree and returns a `Runtime`
////    addressing one strand; `on_strand` rebinds it to a sibling.
//// 2. `prompt` is `accept_quietly` plus a doorbell; `accept_quietly`,
////    `compact` and `navigate` hand `accept_request` their own request.
//// 3. `accept_request` reads the serialization line, builds the plan
////    inside `retry_admission`, and commits it, folding in any `Mark`
////    through `marked`.
//// 4. `commit_admission` maps the commit onto `Done` or `Retry`; only a
////    lost seq race reloads, and a stale mark is `FactConflict`.
//// 5. `nudge` rings the strand driver, and its loss costs latency only.
//// 6. `steer`, `follow_up` and `send_to_strand` admit onto an open run;
////    `abort` goes through `abort_operation` to the owning driver.
//// 7. `await_result` polls the durable terminal result, keyed by operation,
////    backing off from 10 ms to a 250 ms gap so a long wait stays cheap.
//// 8. `close` shuts the tree down, then releases the writer lease.

import core/attention
import core/attention_hold
import core/clock
import core/ids.{type EntryId, type OpId, type Seq, type SessionId}
import core/json.{type JsonValue}
import core/message.{type AgentMessage, type Origin}
import core/origin
import core/register
import core/tx.{type CommitError}
import gleam/bool
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import machine/acceptance.{
  type RejectReason, AcceptCompaction, AcceptCtx, AcceptNavigation, AcceptRun,
  StrandBusy,
}
import machine/codec
import machine/operation.{
  type LastResult, type NormalizedRetryPolicy, type Operation,
  type OperationState, type RunSettings, type StructuralPreparation,
  CompactionSettings, ConsumeAll, NormalizedRetryPolicy, Parallel,
  PendingMessage, RunSettings, Unbounded,
}
import machine/queue
import machine/strand.{type StrandConfiguration, type StrandState}
import runtime/async_execution
import runtime/child_run
import runtime/effects.{type Effects}
import runtime/escalation.{type Escalation}
import runtime/lineage
import runtime/persistent
import runtime/strand_runtime
import runtime/supervisor.{type SessionTree, type Tolerance, Tolerance}
import runtime/writer
import session/session.{type Session}
import storage/storage
import telemetry/context
import telemetry/log.{type Logger}
import weft/poll
import weft/registry as address

/// One blackboard cell as a compare-and-set caller sees it: the stored
/// value and the seq of the write that put it there, which is what
/// `put_fact_expecting` asserts against.
pub type FactCell {
  FactCell(value: JsonValue, seq: Seq)
}

/// One harness-owned fact update guarded by the sequence its caller read.
///
/// The escalation approval door commits this update with the decision, so
/// neither durable permission nor approval can survive without the other.
pub type ReservedFactChange {
  ReservedFactChange(
    /// Reserved fact key owned by the authenticated harness component.
    key: String,
    /// Complete replacement payload constructed from the observed fact.
    value: JsonValue,
    /// Observed sequence, or absence when no earlier value existed.
    expected: Option(Seq),
  )
}

/// One durable escalation record as a compare-and-set caller sees it:
/// the decoded record and the seq of the write that put it there, which
/// is what `consume_escalation_at` asserts against.
pub type EscalationCell {
  EscalationCell(record: Escalation, seq: Seq)
}

/// A live session runtime: the supervision tree plus what the operations
/// need. `strand` is the strand this handle currently addresses
/// (`on_strand` rebinds it).
pub type Runtime {
  Runtime(
    tree: SessionTree,
    session: Session,
    session_id: SessionId,
    effects: Effects,
    strand: String,
    settings: RunSettings,
  )
}

/// A host fact capability that owns the restartable writer address alone.
///
/// Keeping this handle across writer replacement preserves the same lookup
/// and uncertain-in-flight failure behavior as Runtime. It neither pins a
/// writer process nor carries executable effects into a fact-only callback.
@internal
pub opaque type FactHandle {
  /// The reclaimable address resolves each operation's current writer.
  FactHandle(writer: address.Address(writer.Message))
}

/// Projects the fact capability before a host retains its callback.
///
/// ## Examples
///
/// ```gleam
/// // let facts = api.fact_handle(runtime)
/// ```
@internal
pub fn fact_handle(runtime: Runtime) -> FactHandle {
  FactHandle(writer_subject(runtime))
}

/// Options for `open`.
///
/// Constructor invariants: `configuration` seeds the primary strand on
/// first open; `settings` is the run-settings snapshot captured into
/// accepted runs; `after_commit` and `subscribers` instrument the writer
/// (see `runtime/writer`); `poll_interval_ms` is every strand's
/// checkpoint-poll period while it has an operation open and
/// `idle_poll_interval_ms` the period it falls back to between turns,
/// which is longer than `runtime/residency.hibernate_after_ms` so that a
/// parked strand's mailbox is quiet long enough to hibernate; `subagent`
/// names, by strand name alone, the
/// strands that belong under the tree's second strand factory, so a
/// model-spawned strand in a crash loop cannot reboot the strand a human
/// is talking to (`runtime/supervisor`), and `subagent_tolerance` is that
/// factory's own restart budget.
pub type Options {
  Options(
    strand: String,
    configuration: StrandConfiguration,
    settings: RunSettings,
    retry_policy: NormalizedRetryPolicy,
    /// Operator limits applied only to persistent runs.
    persistent_limits: persistent.Limits,
    stream_options: JsonValue,
    poll_interval_ms: Int,
    idle_poll_interval_ms: Int,
    tolerance: Tolerance,
    subagent: fn(String) -> Bool,
    subagent_tolerance: Tolerance,
    after_commit: fn(Int) -> Nil,
    subscribers: List(writer.Subscriber),
    /// Where this session's strands log. Injected per §0.2 so a test
    /// captures records instead of emitting them; `log.discard()` is
    /// the default, so a runtime nobody configured is silent.
    logger: Logger,
  )
}

/// The retry ladder every session gets unless its host says otherwise.
///
/// A rate limit is a scheduling fact, not a failure: this ladder never
/// gives up, doubling from one second to a one-minute cap and then
/// long-polling there under jitter until the provider answers or the run
/// is cancelled (issue #368).
///
/// It is a constant rather than three numbers inside `default_options`
/// because the client's `[retry]` table fills its own missing keys from
/// here, and two copies of the default would drift.
pub const default_retry_policy =
  NormalizedRetryPolicy(
    attempts: Unbounded,
    base_delay_ms: 1000,
    max_delay_ms: 60_000,
  )

/// Sensible defaults: strand `"main"`, parallel tools, consume-all
/// queues, compaction off, an unbounded retry ladder from a 1 s base to a
/// 60 s cap, a 200 ms checkpoint poll while a run is open against a two
/// minute one between turns, and a conservative restart tolerance.
///
/// The two poll periods are one decision. The short one is the rate a
/// deferred suspension is granted its next permit at, the rate a quiet
/// admission onto an open run (`steer_marking`) is found at, and the backstop
/// behind every in-flight step, so it belongs to an open operation — and a
/// strand takes it as soon as a drive finds an operation open, rather than at
/// the next tick. Between
/// turns there is nothing for it to find that an admission's own doorbell
/// does not announce, and holding it at 200 ms costs five wakes a second
/// per resident session forever and keeps the strand — which holds the
/// largest `Effects` heap in a session assembly — above
/// `runtime/residency.hibernate_after_ms` and so permanently awake. Two
/// minutes is long enough to clear that interval four times over and short
/// enough that a doorbell lost to a caller dying between its commit and its
/// nudge still costs latency rather than the work.
///
/// `tool_execution: Parallel` is the default because a batch the model
/// issued as one batch is a batch it expects to run as one: under
/// `Sequential` a fan-out of five reads is five round trips through the
/// jail, in source order, for no correctness the parallel path does not
/// already provide. Overlap is still gated twice below this setting —
/// an `Exclusive` tool runs alone (`runtime/strand_runtime.tool_may_start`)
/// and the broker pools one budget ledger per `{op_id, step_id}` — and
/// tree materialization stays source-ordered whatever order effects
/// settle in. A host that wants the old behaviour sets `Sequential`
/// here, or the session sets the `tool_execution` config key.
///
/// ## Examples
///
/// ```gleam
/// // api.default_options(configuration)
/// ```
///
pub fn default_options(configuration: StrandConfiguration) -> Options {
  Options(
    strand: "main",
    configuration:,
    settings: RunSettings(
      compaction: CompactionSettings(
        enabled: False,
        reserve_tokens: 0,
        keep_recent_tokens: 0,
      ),
      steering_mode: ConsumeAll,
      follow_up_mode: ConsumeAll,
      tool_execution: Parallel,
    ),
    retry_policy: default_retry_policy,
    persistent_limits: persistent.unlimited,
    stream_options: json.Object([]),
    poll_interval_ms: 200,
    idle_poll_interval_ms: 120_000,
    tolerance: Tolerance(intensity: 5, period: 5),
    // No strand is a subagent unless a host says so: the runtime cannot
    // tell a model-spawned strand from an operator-spawned one, and the
    // ledger that can is one layer up.
    subagent: fn(_) { False },
    subagent_tolerance: Tolerance(intensity: 5, period: 5),
    after_commit: fn(_) { Nil },
    subscribers: [],
    // Silent until a host injects a real one. A library that logged by
    // default would make every embedding test noisy and would install
    // no handler to render it.
    logger: log.discard(),
  )
}

/// Why an api operation failed.
pub type ApiError {
  /// No writer incarnation could be reached before sending the request.
  /// This is retryable availability, not an admission refusal or lost reply.
  RuntimeUnavailable

  /// Acceptance refused the request; nothing was written.
  AcceptRejected(reason: RejectReason)

  /// Queue admission refused (no active run); nothing was written.
  QueueRejected(reason: queue.QueueReject)

  /// A storage read or decode failed.
  ReadFailed(reason: String)

  /// The admission commit failed.
  CommitFailed(error: CommitError)

  /// Another writer holds this session's write lease, so nothing this
  /// runtime commits can land. `held_by` names the thief when the
  /// backend could see it, and is `None` when the lease row was cleared
  /// out from under the writer instead of taken.
  ///
  /// Deliberately not a `CommitFailed`: the remedy is to stop and
  /// reopen the session (the open path re-acquires or refuses loudly),
  /// never to retry, and a caller that cannot tell theft from a full
  /// disk cannot choose between them.
  SessionStolen(held_by: Option(String))

  /// The admission kept losing its seq race against the strand.
  RaceLost

  /// A fact write named a key under a reserved prefix.
  ReservedFactKey(key: String)

  /// A privileged fact operation named a key outside every reserved
  /// prefix. The two write paths are disjoint on purpose: an ordinary
  /// fact belongs to `put_fact`.
  UnreservedFactKey(key: String)

  /// An escalation with this id is already recorded.
  EscalationExists(id: String)

  /// No escalation with this id is recorded.
  EscalationNotFound(id: String)

  /// The escalation's current status does not permit the transition.
  EscalationWrongStatus(id: String, status: escalation.Status)

  /// A compare-and-set fact write lost: the cell is no longer at the seq
  /// the caller read it at, so somebody else wrote it in between. The
  /// remedy is to read again and decide again, which is the whole point
  /// of having asked.
  FactConflict(key: String)
}

/// Opens (or recovers) a session runtime: seeds the primary strand's
/// registers if this is a fresh session, then boots the supervision
/// tree, whose strand booter starts a driver for *every* strand the
/// store knows — main and subagents alike. Restored open operations
/// resume driving immediately on all of them — open and recover are the
/// same call.
///
/// ## Examples
///
/// ```gleam
/// // api.open(session, effects, api.default_options(configuration))
/// ```
///
pub fn open(
  session: Session,
  effects: Effects,
  options: Options,
) -> Result(Runtime, String) {
  open_with(session, effects, options, NotPublished)
}

// Whether a caller takes custody of the runtime before it starts.
type Publication {
  // `open`: nobody does, so the root's first child closes over nothing.
  NotPublished

  // `open_published`: the callback is handed the runtime from inside the
  // root's first child.
  PublishedTo(publish: fn(Runtime) -> Result(Nil, String))
}

/// Transfers cleanup custody before the session can recover unfinished work.
///
/// `publish` receives the runtime handle before its writer and drivers start.
/// It must acknowledge surviving custody or refuse startup. The callback
/// cannot perform runtime operations or synchronous close: the root is still
/// starting. Publication happens once per root, not on its internal restarts.
///
/// This boundary does not create a custodian. The caller must retain the
/// handle and original drain evidence independently of its opening worker.
/// Invoke it from an exit-trapping resource owner: a failed OTP root also
/// sends its shutdown exit along the startup link, as in ordinary `open`.
///
/// ## Examples
///
/// ```gleam
/// // api.open_published(session, effects, options, publish_to_custodian)
/// ```
@internal
pub fn open_published(
  session: Session,
  effects: Effects,
  options: Options,
  publish: fn(Runtime) -> Result(Nil, String),
) -> Result(Runtime, String) {
  open_with(session, effects, options, PublishedTo(publish))
}

/// Opens the session tree for `open` and `open_published` alike: the strand's
/// configuration recorded, the session's id minted, the tree configured from
/// projected options, and the publication callback the root's first child
/// runs chosen by `publication`, so `open` keeps no runtime description in
/// the root.
fn open_with(
  session: Session,
  effects: Effects,
  options: Options,
  publication: Publication,
) -> Result(Runtime, String) {
  use Nil <- result.try(
    session.ensure_strand(session, options.strand, options.configuration)
    |> result.map_error(describe_session_error),
  )

  // The session's own name, minted here because this is the one place
  // every session — file-backed, in-memory, forked or fresh — passes
  // through on its way up (`protocol-change/008`). Idempotent: a session
  // that already carries one hands it back and mints nothing.
  let #(now, _clock) = clock.read(effects.clock)
  use #(session_id, _generator) <- result.try(
    session.ensure_id(
      session,
      ids.generator(clock.fixed(at: now), seed: effects.entropy()),
    )
    |> result.map_error(describe_session_error),
  )

  // These callbacks become retained supervisor restart inputs. Project
  // options before closure construction so writer-only subscribers and
  // callbacks do not travel with every driver and publication callback.
  let strand = options.strand
  let settings = options.settings
  let stream_options = options.stream_options
  let retry_policy = options.retry_policy
  let persistent_limits = options.persistent_limits
  let poll_interval_ms = options.poll_interval_ms
  let idle_poll_interval_ms = options.idle_poll_interval_ms

  // The session id is known here and nowhere the drivers are built, so the
  // logger carries it from this point: every strand's lines and its
  // ownership label then name their session, not only their strand.
  let logger =
    log.scoped(
      options.logger,
      context.for_session(ids.session_id_to_string(session_id)),
    )

  let describe_runtime = fn(tree) {
    Runtime(tree:, session:, session_id:, effects:, strand:, settings:)
  }
  let config =
    supervisor.Config(
      writer_options: writer.Options(
        session:,
        after_commit: options.after_commit,
        subscribers: options.subscribers,
      ),
      strand_options: fn(writer, claim_reaper) {
        // Construct the template only after the supervisor has the real
        // writer address. No placeholder can escape into a live driver.
        strand_runtime.Options(
          writer:,
          strand:,
          effects:,
          stream_options:,
          retry_policy:,
          persistent_limits:,
          poll_interval_ms:,
          idle_poll_interval_ms:,
          claim_reaper:,
          logger:,
        )
      },
      tolerance: options.tolerance,
      subagent: options.subagent,
      subagent_tolerance: options.subagent_tolerance,
    )
  use tree <- result.try(
    supervisor.start_published(
      config,
      publishing(publication, describe_runtime),
    )
    |> result.map_error(describe_start_error),
  )
  Ok(describe_runtime(tree))
}

/// The callback the root's first child runs. The root supervisor keeps it for
/// the tree's life, and a copy keeps no sharing, so one that describes the
/// runtime holds a whole copy of the session's effects there. `open`
/// publishes nothing and so closes over nothing.
fn publishing(
  publication: Publication,
  describe_runtime: fn(supervisor.SessionTree) -> Runtime,
) -> fn(supervisor.SessionTree) -> Result(Nil, String) {
  case publication {
    NotPublished -> fn(_tree) { Ok(Nil) }
    PublishedTo(publish:) -> fn(tree) { publish(describe_runtime(tree)) }
  }
}

/// This session's canonical id (`protocol-change/008`), minted by `open`
/// on a session that had none and read back on every later open. It is
/// what the event bus keys by and what a forked session records as its
/// parent; the client protocol's session *name* is a separate,
/// caller-facing thing.
///
/// ## Examples
///
/// ```gleam
/// // ids.session_id_to_string(api.session_id(runtime))
/// ```
///
pub fn session_id(runtime: Runtime) -> SessionId {
  runtime.session_id
}

/// The same runtime handle addressing a sibling strand: every operation
/// on the returned handle (prompt, steer, abort, await_result, ...)
/// targets `strand`.
///
/// ## Examples
///
/// ```gleam
/// // api.steer(api.on_strand(runtime, "sub:1"), message)
/// ```
///
pub fn on_strand(runtime: Runtime, strand: String) -> Runtime {
  Runtime(..runtime, strand:)
}

/// Accepts a prompt and rings the doorbell: the ordinary way to start a
/// run.
///
/// ## Examples
///
/// ```gleam
/// // api.prompt(runtime, [user_message])
/// ```
///
pub fn prompt(
  runtime: Runtime,
  prompts: List(AgentMessage),
) -> Result(OpId, ApiError) {
  use operation <- result.map(accept_quietly(runtime, prompts))
  nudge(runtime)
  operation
}

/// Accepts a prompt without ringing the doorbell. The run is durably
/// open; the strand's next checkpoint poll picks it up. For schedulers
/// and doorbell-loss testing.
///
/// The wait is the idle period, not the busy one: an acceptance is by
/// definition work on a strand with nothing open, so the tick that finds it
/// is up to `idle_poll_interval_ms` away — two minutes by default. Use
/// `prompt`, or `send_to_strand_marking` for the cross-strand case, when the
/// run should start now; both ring.
///
/// ## Examples
///
/// ```gleam
/// // api.accept_quietly(runtime, [user_message])
/// ```
///
pub fn accept_quietly(
  runtime: Runtime,
  prompts: List(AgentMessage),
) -> Result(OpId, ApiError) {
  accept_request(runtime, AcceptRun(prompts:), None)
}

/// Accepts a fresh run and stakes a reserved claim in one transaction:
/// either the idle strand opens *and* the mark cell lands, or neither
/// does.
///
/// The same argument as `steer_marking`, applied to the other admission
/// door: an injector that must act at most once cannot make "the run
/// opened" and "the claim is spent" two separate commits, because
/// whichever one lands first leaves a window where a crash — or a
/// concurrent retry — repeats or loses the injection. Folding the mark
/// into the acceptance's own transaction removes that window; a
/// restarted caller that re-derives the same decision meets
/// `FactConflict` instead of opening a second run.
///
/// This is a building block, not the primary entry point: it does not
/// attempt a steer first, so `send_to_strand_marking` — the steer-then-
/// accept reconciliation — is the door most callers want; call this
/// directly only when the caller already knows the strand is idle. It
/// guards the reserved-key requirement itself, like `steer_marking`,
/// rather than trusting a caller to have checked: cheap here, and a
/// building block is exactly the shape that gets a second caller later
/// who forgets to.
///
/// ## Examples
///
/// ```gleam
/// // api.accept_quietly_marking(runtime, [user_message],
/// //   api.Mark(key: "rule/fired/main/x", value: json.Null))
/// ```
///
pub fn accept_quietly_marking(
  runtime: Runtime,
  prompts: List(AgentMessage),
  mark: Mark,
) -> Result(OpId, ApiError) {
  use <- bool.guard(
    when: !reserved_fact_key(mark.key),
    return: Error(UnreservedFactKey(key: mark.key)),
  )
  accept_request(runtime, AcceptRun(prompts:), Some(mark))
}

/// Accepts a standalone compaction and rings the doorbell. `preparation`
/// is the same builder the threshold and overflow hooks use
/// (`runtime/hooks.preparation`), run against the strand's current
/// projection, so a manual compaction cuts exactly where an automatic
/// one would.
///
/// ## Examples
///
/// ```gleam
/// // api.compact(runtime, custom_instructions: None, preparation: prep)
/// ```
///
pub fn compact(
  runtime: Runtime,
  custom_instructions custom_instructions: Option(String),
  preparation preparation: Option(StructuralPreparation),
) -> Result(OpId, ApiError) {
  use operation <- result.map(accept_request(
    runtime,
    AcceptCompaction(custom_instructions:, preparation:),
    None,
  ))
  nudge(runtime)
  operation
}

/// Accepts a navigation request and rings the doorbell: moves the
/// strand's leaf to `to` (the root when `None`), optionally summarizing
/// the span the move skips over. Whether `to` names a real entry is
/// answered here — `machine/acceptance` cannot read the tree — so no
/// caller needs its own tree lookup to build the request.
///
/// ## Examples
///
/// ```gleam
/// // api.navigate(runtime, to: Some(target), summarize: False, label: None,
/// //   custom_instructions: None, preparation: None)
/// ```
///
pub fn navigate(
  runtime: Runtime,
  to to: Option(EntryId),
  summarize summarize: Bool,
  label label: Option(String),
  custom_instructions custom_instructions: Option(String),
  preparation preparation: Option(StructuralPreparation),
) -> Result(OpId, ApiError) {
  use target_known <- result.try(target_exists(runtime, to))
  use operation <- result.map(accept_request(
    runtime,
    AcceptNavigation(
      target: to,
      summarize:,
      label:,
      custom_instructions:,
      preparation:,
      target_known:,
    ),
    None,
  ))
  nudge(runtime)
  operation
}

// The retry-admission body shared by every acceptance: read the
// serialization line (strand state, leaf, and — for a run — the pending
// queue), build the request's plan against it, commit, and
// reload-and-retry on nothing but
// a lost seq race. `accept_quietly`, `compact`, and `navigate` differ
// only in which `AcceptRequest` they hand this; `accept_quietly_marking`
// is the one caller that hands a `Some(mark)` — the rest pass `None`,
// under which `marked`/`commit_admission` degrade to the plain
// `commit_or_retry` this always did.
/// Accepts a request for execution, optionally marking the admission transaction.
fn accept_request(
  runtime: Runtime,
  request: acceptance.AcceptRequest,
  mark: Option(Mark),
) -> Result(OpId, ApiError) {
  accept_with_child_run(runtime, request, mark, None)
}

// A parent's explicit continuation owns the new child run. Other admissions
// (including a human prompting a child directly) use its current parent run,
// if any. The owner expectation is committed with the child's admission.
type Continuation {
  Continuation(
    owner: #(String, OpId),
    within_ms: Option(Int),
    execution: Option(AsyncCustody),
  )
}

/// Whether execution completion cancels a newly accepted child.
pub type Attachment {
  /// The execution owns the child's lifetime.
  Owned

  /// The caller explicitly relinquishes completion custody.
  Detached
}

/// Harness-bound authority for an asynchronous child admission.
/// The durable execution record is checked on every use; this value alone
/// grants nothing, and cannot renew a deadline or resurrect closed custody.
pub type AsyncCustody {
  AsyncCustody(
    /// The strand that launched the execution.
    strand: String,
    /// The operation that launched the execution.
    operation: OpId,
    /// The execution's stable handle.
    execution: String,
    /// Cancellation relationship for newly admitted children.
    attachment: Attachment,
  )
}

// The record sequence participates in the recipient transaction. Closing
// custody therefore serializes with both new runs and busy-child steering.
/// Validates that an async execution has not been aborted and is actively admitting work.
fn async_authority(
  runtime: Runtime,
  custody: AsyncCustody,
  now: Int,
) -> Result(#(async_execution.Execution, List(tx.SeqExpectation)), ApiError) {
  let aborted_key = async_execution.abort_key(custody.operation)
  use aborted <- result.try(fact_cell(runtime, aborted_key))

  // Checks if the initiating operation was aborted.
  use Nil <- result.try(case aborted {
    None -> Ok(Nil)
    Some(_) -> Error(ReadFailed("initiating operation has been aborted"))
  })

  use cell <- result.try(fact_cell(
    runtime,
    async_execution.key(custody.execution),
  ))

  // Verifies that the async execution cell exists.
  use cell <- result.try(case cell {
    Some(cell) -> Ok(cell)
    None -> Error(ReadFailed("async execution does not exist"))
  })

  use record <- result.try(
    async_execution.decode(cell.value)
    |> result.replace_error(ReadFailed("invalid async execution record")),
  )

  // Checks that the execution record matches custody and is admitting work.
  case
    record.id == custody.execution
    && record.strand == custody.strand
    && record.operation == custody.operation
    && async_execution.admits(record, now)
  {
    False -> Error(ReadFailed("async execution is not admitting work"))
    True ->
      Ok(
        #(record, [
          tx.Expect(register.FactCustom, aborted_key, None),
          tx.Expect(
            register.FactCustom,
            async_execution.key(record.id),
            Some(cell.seq),
          ),
        ]),
      )
  }
}

/// Prepares the admission transaction plan for an asynchronous child run.
fn admitting_async_child(
  runtime: Runtime,
  custody: AsyncCustody,
  budget: Option(Int),
  operation: OpId,
  now: Int,
  plan: tx.Tx,
) -> Result(tx.Tx, ApiError) {
  use #(execution, fence) <- result.try(async_authority(runtime, custody, now))

  // Computes the deadline bounded by budget and execution deadline.
  let deadline = case budget {
    Some(ms) -> int.min(now + ms, execution.deadline_ms)
    None -> execution.deadline_ms
  }

  // Attach execution ownership unless the child was spawned detached.
  let owner = case custody.attachment {
    Owned ->
      Some(child_run.AsyncExecution(custody.operation, custody.execution))
    Detached -> None
  }

  let run =
    child_run.Run(
      strand: runtime.strand,
      owner:,
      deadline: Some(deadline),
      stop: child_run.Unstopped,
    )

  // Preserve the first accepted async brief in the admission transaction.
  // A later peer or operator run cannot replace the identity recovered after
  // interruption between admission and publication of the lineage cell.
  let initial_key = child_run.initial_key(runtime.strand)
  use initial <- result.try(fact_cell(runtime, initial_key))

  // Prepares initial write if the initial key has not been recorded yet.
  let initial_writes = case initial {
    Some(_) -> []
    None -> [
      tx.SetRegister(
        register.FactCustom,
        initial_key,
        register.value(json.String(ids.op_id_to_string(operation))),
      ),
    ]
  }

  // Builds sequence expectations for the initial brief key.
  let initial_expected = case initial {
    Some(cell) -> [tx.Expect(register.FactCustom, initial_key, Some(cell.seq))]
    None -> [tx.Expect(register.FactCustom, initial_key, None)]
  }

  Ok(tx.Tx(
    writes: list.append(initial_writes, [
      tx.SetRegister(
        register.FactCustom,
        child_run.key(operation),
        register.value(child_run.encode(run)),
      ),
      ..plan.writes
    ]),
    expected: list.append(fence, [
      tx.Expect(register.FactCustom, child_run.key(operation), None),
      ..list.append(initial_expected, plan.expected)
    ]),
  ))
}

/// Accepts a request and records child run lifecycle tracking when applicable.
fn accept_with_child_run(
  runtime: Runtime,
  request: acceptance.AcceptRequest,
  mark: Option(Mark),
  continuation: Option(Continuation),
) -> Result(OpId, ApiError) {
  retry_admission(4, fn() {
    use <- attempt
    let w = writer_subject(runtime)
    use #(strand_state_seq, strand_state) <- result.try(read_strand_state(
      runtime,
    ))
    use #(leaf_seq, leaf) <- result.try(read_leaf(runtime))
    use pending <- result.try(read_pending_for(runtime, request, strand_state))
    use defaults <- result.try(run_defaults_cell(runtime))
    let #(now, generator) = mint_context(runtime)
    let ctx =
      AcceptCtx(
        strand: runtime.strand,
        now:,
        generator:,
        strand_state:,
        strand_state_seq:,
        leaf:,
        leaf_seq:,
        settings: defaults.settings,
        pending:,
      )
    use acceptance.AcceptancePlan(operation:, state: _, tx: plan_tx) <- or_rejected(
      acceptance.accept_prompt(request, ctx),
      fn(reason) { AcceptRejected(reason:) },
    )
    use plan_tx <- result.try(admitting_child_run(
      runtime,
      request,
      continuation,
      operation.id,
      now,
      plan_tx,
    ))
    commit_admission(
      writer.commit(
        w,
        marked(
          tx.Tx(..plan_tx, expected: [
            tx.Expect(register.FactCustom, run_settings_key, defaults.seq),
            ..plan_tx.expected
          ]),
          mark,
        ),
      ),
      mark,
      on_ok: operation.id,
    )
  })
}

// A continued child cannot become runnable before its budget and custody are
// durable. A fact written after acceptance would leave an unowned run if the
// sender died between commits. Ordinary strands and structural operations
// carry no child lifecycle record.
/// Prepares child run tracking writes and expectations during admission.
fn admitting_child_run(
  runtime: Runtime,
  request: acceptance.AcceptRequest,
  continuation: Option(Continuation),
  operation: OpId,
  now: Int,
  plan: tx.Tx,
) -> Result(tx.Tx, ApiError) {
  // Prepares child run plan based on request kind and continuation.
  case request, continuation {
    AcceptCompaction(..), _ | AcceptNavigation(..), _ -> Ok(plan)
    AcceptRun(..),
      Some(Continuation(execution: Some(custody), within_ms: budget, ..))
    -> admitting_async_child(runtime, custody, budget, operation, now, plan)
    AcceptRun(..), _ -> {
      use cell <- result.try(
        read_decoded(
          runtime,
          register.FactCustom,
          lineage.register_key(runtime.strand),
          fn(payload) {
            case lineage.decode(payload), continuation {
              Ok(cell), _ -> Ok(Some(cell))
              Error(error), Some(_) -> Error(error)
              Error(_), None -> Ok(None)
            }
          },
        ),
      )

      // Checks the lineage cell to determine child run parameters.
      case cell {
        None -> Ok(plan)

        // Lineage authorizes agent addressing, not direct host prompts. Keep
        // the existing recovery path usable when this optional ledger is
        // corrupt, without guessing an owner or silently repairing its data.
        Some(#(seq, None)) ->
          Ok(
            tx.Tx(..plan, expected: [
              tx.Expect(
                register.FactCustom,
                lineage.register_key(runtime.strand),
                Some(seq),
              ),
              ..plan.expected
            ]),
          )
        Some(#(seq, Some(lineage))) -> {
          use #(owner, expected) <- result.try(child_owner(
            runtime,
            lineage,
            continuation,
          ))

          // Computes budget from continuation or default lineage budget.
          let budget = case continuation {
            Some(Continuation(within_ms: Some(budget), ..)) -> Some(budget)
            Some(Continuation(within_ms: None, ..)) | None ->
              lineage.default_within_ms
          }

          use deadline <- result.try(run_deadline_for(
            lineage,
            continuation,
            budget,
            now,
          ))
          let run =
            child_run.Run(
              strand: runtime.strand,
              owner:,
              deadline:,
              stop: child_run.Unstopped,
            )
          Ok(tx.Tx(
            writes: [
              tx.SetRegister(
                register.FactCustom,
                child_run.key(operation),
                register.value(child_run.encode(run)),
              ),
              ..plan.writes
            ],
            expected: list.append(expected, [
              tx.Expect(
                register.FactCustom,
                lineage.register_key(runtime.strand),
                Some(seq),
              ),
              tx.Expect(register.FactCustom, child_run.key(operation), None),
              ..plan.expected
            ]),
          ))
        }
      }
    }
  }
}

// The deadline a new run of a child gets. An ordinary run gets a fresh budget
// from now. A run that a remote parent's message starts (no continuation, and a
// parent that is a `^` reference) gets the child's own absolute deadline, the
// one its spawn was given, and nothing later: a message must not lengthen what
// the spawner allowed, however many are sent, and a child past its deadline
// cannot be revived by one.
/// Computes the deadline timestamp for a child run.
fn run_deadline_for(
  child: lineage.Lineage,
  continuation: Option(Continuation),
  budget: Option(Int),
  now: Int,
) -> Result(Option(Int), ApiError) {
  case continuation, string.starts_with(child.parent, parent_reference_prefix) {
    None, True ->
      case child.deadline {
        Some(at) if at <= now ->
          Error(ReadFailed("the child's deadline has passed"))
        Some(_) | None -> Ok(child.deadline)
      }
    Some(_), _ | None, False -> Ok(option.map(budget, fn(ms) { now + ms }))
  }
}

// Even a detached continuation must be admitted by the still-current caller.
// Detachment removes run-end custody, not the caller's authority check.
//
// A child whose parent is a reference to a strand on another orchestrator
// (`^main`, see `parent_reference_prefix`) has no parent strand here to read,
// and a run started without a continuation is nobody's to own: the parent's runs
// are on the other machine, and its orchestrator never tells this one that one
// ended. Such a run is unowned, bounded by the deadline its record is given.
/// Resolves the owner and expectations for a newly admitted child run.
fn child_owner(
  runtime: Runtime,
  child: lineage.Lineage,
  continuation: Option(Continuation),
) -> Result(#(Option(child_run.Owner), List(tx.SeqExpectation)), ApiError) {
  case continuation, string.starts_with(child.parent, parent_reference_prefix) {
    None, True -> Ok(#(None, []))
    Some(_), _ | None, False -> local_child_owner(runtime, child, continuation)
  }
}

/// Resolves child owner from local parent state on the same host.
fn local_child_owner(
  runtime: Runtime,
  child: lineage.Lineage,
  continuation: Option(Continuation),
) -> Result(#(Option(child_run.Owner), List(tx.SeqExpectation)), ApiError) {
  // Determines the parent strand name from continuation or child lineage.
  let parent = case continuation {
    Some(Continuation(owner: #(strand, _), ..)) -> strand
    None -> child.parent
  }

  use #(seq, state) <- result.try(read_strand_state(on_strand(runtime, parent)))

  // Verifies that the sending parent run matches expectations.
  use Nil <- result.try(case continuation {
    Some(Continuation(owner: #(_, expected), ..)) ->
      case state.current_operation == Some(expected) {
        True -> Ok(Nil)
        False -> Error(ReadFailed("the sending parent run has ended"))
      }
    None -> Ok(Nil)
  })

  use #(current_owner, owner_expectations) <- result.try(child_owner_phase(
    runtime,
    state.current_operation,
    continuation,
  ))

  // Assigns owner if the child is not explicitly detached.
  let owner = case child.detached {
    True -> None
    False -> current_owner
  }

  Ok(
    #(owner, [
      tx.Expect(register.StrandState, parent, Some(seq)),
      ..owner_expectations
    ]),
  )
}

// Run-end hooks execute before the final strand-state commit. A prompt racing
// that boundary must not acquire custody from a parent whose cleanup may have
// already scanned its children. The existing phase and its CAS close that gap.
/// Validates parent operation phase before attaching custody.
fn child_owner_phase(
  runtime: Runtime,
  current: Option(OpId),
  continuation: Option(Continuation),
) -> Result(#(Option(child_run.Owner), List(tx.SeqExpectation)), ApiError) {
  // Dispatches on parent current operation to inspect run state.
  case current {
    None -> Ok(#(None, []))
    Some(id) -> {
      use cell <- result.try(read_decoded(
        runtime,
        register.OpState,
        ids.op_id_to_string(id),
        codec.decode_state,
      ))

      // Checks if parent state cell is present or ended.
      case cell {
        // The parent's run ended between the two reads: the terminal
        // transaction cleared the strand's `current_operation` and deleted its
        // state together. A sender that named this run has lost it, and one
        // that did not is an operator with no owner to inherit. The strand
        // read's own expectation names the seq it saw, so the commit refuses
        // and the ladder reads again.
        None ->
          case continuation {
            Some(_) -> Error(ReadFailed("the sending parent run has ended"))
            None -> Ok(#(None, []))
          }
        Some(#(seq, state)) -> child_owner_of(id, seq, state, continuation)
      }
    }
  }
}

/// Decides ownership based on whether the parent operation is finishing.
fn child_owner_of(
  id: OpId,
  seq: Int,
  state: OperationState,
  continuation: Option(Continuation),
) -> Result(#(Option(child_run.Owner), List(tx.SeqExpectation)), ApiError) {
  // Checks if the parent operation is in its finishing checkpoint phase.
  let finishing = case state {
    operation.RunState(
      phase: operation.Checkpoint(operation.CheckpointPhase(
        continuation: operation.MayFinish(..),
        ..,
      )),
      ..,
    ) -> True
    _ -> False
  }

  // Validates continuation status against parent finishing state.
  use owner <- result.try(case finishing, continuation {
    True, Some(_) -> Error(ReadFailed("the sending parent run is finishing"))
    True, None -> Ok(None)
    False, _ -> Ok(Some(child_run.ParentRun(id)))
  })

  Ok(
    #(owner, [
      tx.Expect(register.OpState, ids.op_id_to_string(id), Some(seq)),
    ]),
  )
}

// Whether a non-null navigation target exists in the tree. `None` (the
// root) is always known — `accept_navigation` only consults `target_known`
// when `target` is `Some` — so this never has to ask the store for it.
/// Verifies that a navigation target entry exists in storage.
fn target_exists(
  runtime: Runtime,
  target: Option(EntryId),
) -> Result(Bool, ApiError) {
  case target {
    None -> Ok(True)
    Some(entry) ->
      writer.get_entries(writer_subject(runtime), [entry])
      |> result.map(dict.has_key(_, entry))
      |> result.map_error(fn(error) { read_failure(error) })
  }
}

/// Enqueues a steer item onto the open run and rings the doorbell.
///
/// ## Examples
///
/// ```gleam
/// // api.steer(runtime, user_message)
/// ```
///
pub fn steer(
  runtime: Runtime,
  message: AgentMessage,
) -> Result(EntryId, ApiError) {
  use entry <- result.map(steer_quietly(runtime, message))
  nudge(runtime)
  entry
}

/// Enqueues a steer item without the doorbell: the strand's own commits
/// (via stale expectations) or its checkpoint poll pick it up. A steer lands
/// on an open run, so the poll behind it is the short one rather than the
/// idle period a quiet acceptance waits out.
///
/// ## Examples
///
/// ```gleam
/// // api.steer_quietly(runtime, user_message)
/// ```
///
pub fn steer_quietly(
  runtime: Runtime,
  message: AgentMessage,
) -> Result(EntryId, ApiError) {
  enqueue(runtime, message, queue.enqueue_steer, None)
}

/// A reserved `fact.custom` cell written in the *same transaction* as a
/// queue admission, expected absent — a write-once claim.
///
/// Constructor invariants: `key` is under a reserved prefix
/// (`reserved_fact_key`), which `steer_marking` refuses otherwise. The
/// receipt is always expected absent. GuardedMark additionally compares the
/// exact authority cells read by the caller. Neither a duplicate receipt nor
/// a stale authority cell is retried as an ordinary strand admission race.
pub type Mark {
  Mark(key: String, value: JsonValue)

  /// Checks recipient-owned authority in the same commit as the receipt.
  GuardedMark(key: String, value: JsonValue, expected: List(tx.SeqExpectation))
}

/// Enqueues a steer item and stakes a reserved claim in one transaction:
/// either the strand's open run gains the item *and* the mark cell
/// lands, or neither does.
///
/// This is the door a harness-side injector needs and `steer_quietly`
/// cannot give it. An injector that must act at most once — per strand,
/// per rule, per anything it can name a cell for — has to make "the
/// message is queued" and "the claim is spent" one durable fact, because
/// the two orders fail in opposite directions: marking first loses the
/// injection to a crash in between, and queueing first double-injects
/// after one. Folding the mark into the admission's own transaction
/// removes that window rather than narrowing it, and a restarted
/// injector that re-derives the same decision meets `FactConflict`
/// instead of queueing a second copy.
///
/// The mark's expectation is told apart from the operation-state seq the
/// admission ladder exists to retry: a lost race against the strand
/// reloads and tries again, while a mark that moved answers
/// `FactConflict` at once — somebody already did this, and no retry
/// changes that.
///
/// Quiet by design, like `steer_quietly`: an injector has no user
/// waiting on latency, and the strand's own commits and its checkpoint
/// poll find the item anyway.
///
/// ## Examples
///
/// ```gleam
/// // api.steer_marking(runtime, fenced_text,
/// //   mark: api.Mark(key: "rule/fired/main/x", value: json.Null))
/// ```
///
pub fn steer_marking(
  runtime: Runtime,
  message: AgentMessage,
  mark mark: Mark,
) -> Result(EntryId, ApiError) {
  use <- bool.guard(
    when: !reserved_fact_key(mark.key),
    return: Error(UnreservedFactKey(key: mark.key)),
  )

  // Every caller of this door is an automatic input. A steer that joined the
  // run which made an ask would continue that run past its question, so while
  // an ask is open the message is held as a next-run item and the entry it
  // returns names that item. An idle strand falls through to the refusal the
  // callers already handle: holding is for a run that is open, and a caller
  // that may start a run goes through `send_to_strand_marking`.
  use <- bool.lazy_guard(
    when: waiting_on_owner(runtime) && run_is_open(runtime),
    return: fn() { hold_next_run(runtime, message, Some(mark)) },
  )
  enqueue(runtime, message, queue.enqueue_steer, Some(mark))
}

/// Whether the addressed strand has an open run. An unreadable strand reads
/// as idle, which leaves the steer to report its own failure.
fn run_is_open(runtime: Runtime) -> Bool {
  case read_strand_state(runtime) {
    Ok(#(_seq, state)) -> option.is_some(state.current_operation)
    Error(_) -> False
  }
}

/// Enqueues a follow-up item onto the open run and rings the doorbell.
///
/// ## Examples
///
/// ```gleam
/// // api.follow_up(runtime, user_message)
/// ```
///
pub fn follow_up(
  runtime: Runtime,
  message: AgentMessage,
) -> Result(EntryId, ApiError) {
  use entry <- result.map(enqueue(
    runtime,
    message,
    queue.enqueue_follow_up,
    None,
  ))
  nudge(runtime)
  entry
}

/// Enqueues a message to an active operation queue.
fn enqueue(
  runtime: Runtime,
  message: AgentMessage,
  admit: fn(
    Operation,
    OperationState,
    Int,
    ids.Generator,
    operation.PendingEntry,
  ) -> Result(queue.QueuePlan, queue.QueueReject),
  mark: Option(Mark),
) -> Result(EntryId, ApiError) {
  enqueue_guarded(runtime, message, admit, mark, None)
}

/// Enqueues a message with optional transaction mark and custody guards.
fn enqueue_guarded(
  runtime: Runtime,
  message: AgentMessage,
  admit: fn(
    Operation,
    OperationState,
    Int,
    ids.Generator,
    operation.PendingEntry,
  ) -> Result(queue.QueuePlan, queue.QueueReject),
  mark: Option(Mark),
  custody: Option(AsyncCustody),
) -> Result(EntryId, ApiError) {
  retry_admission(4, fn() {
    use <- attempt
    let w = writer_subject(runtime)
    use #(_seq, strand_state) <- result.try(read_strand_state(runtime))

    // Checks if the strand has an active running operation to accept the queue item.
    case strand_state.current_operation {
      None -> Ok(Done(Error(QueueRejected(reason: queue.NoActiveRun))))
      Some(op_id) -> {
        use #(op, op_state_seq, op_state) <- or_finished(read_open_operation(
          runtime,
          op_id,
        ))
        let #(now, generator) = mint_context(runtime)
        use queue.QueuePlan(entry:, next: _, tx: plan_tx) <- or_rejected(
          admit(op, op_state, op_state_seq, generator, PendingMessage(message:)),
          fn(reason) { QueueRejected(reason:) },
        )

        // Adds fence expectations when custody is supplied.
        use plan_tx <- result.try(case custody {
          None -> Ok(plan_tx)
          Some(owner) -> {
            use #(_, fence) <- result.try(async_authority(runtime, owner, now))
            Ok(tx.Tx(..plan_tx, expected: list.append(fence, plan_tx.expected)))
          }
        })

        // Only a lost seq race reloads. Every other refusal — a stolen
        // lease above all — finishes the admission: `retry_admission`
        // decrements only on `Retry`, so a `Done` here is what keeps the
        // ladder from spending its four attempts against a fence that
        // will refuse all four and then reporting `RaceLost`, which
        // would name the wrong cause. A mark's own expectation is the
        // one stale expectation that is *not* a race (see
        // `commit_admission`).
        commit_admission(
          writer.commit(w, marked(plan_tx, mark)),
          mark,
          on_ok: entry,
        )
      }
    }
  })
}

/// Rings the addressed strand's doorbell.
///
/// ## Examples
///
/// ```gleam
/// // api.nudge(runtime)
/// ```
///
pub fn nudge(runtime: Runtime) -> Nil {
  case addressed_strand_subject(runtime) {
    Ok(subject) -> strand_runtime.nudge(subject)

    // No driver registered (mid-restart): loss is harmless — the
    // checkpoint poll finds the durable work.
    Error(Nil) -> Nil
  }
}

// The stable subject is useful even while its process is restarting. The
// strand wrapper resolves it once at delivery and drops a missing name, so
// this lookup does not make a racy liveness promise of its own.
fn addressed_strand_subject(
  runtime: Runtime,
) -> Result(Subject(strand_runtime.Message), Nil) {
  supervisor.strand_subject(runtime.tree, runtime.strand)
}

/// Requests durable cancellation of the addressed strand's open
/// operation and cancels its live effects. Fire-and-forget and
/// idempotent; poll `await_result` for the aborted terminal outcome.
///
/// ## Examples
///
/// ```gleam
/// // api.abort(runtime)
/// ```
///
pub fn abort(runtime: Runtime) -> Nil {
  case session.strand_state(runtime.session, runtime.strand) {
    Ok(Some(session.Cell(
      value: strand.StrandState(current_operation: Some(operation), ..),
      ..,
    ))) -> abort_operation(runtime, operation)
    Ok(None) | Ok(Some(_)) | Error(_) -> Nil
  }
}

/// Requests cancellation of exactly the observed operation. A delayed request
/// or stale-commit retry cannot cancel a successor admitted on the same strand.
/// The strand owns the durable marker and effect cleanup, as for `abort`.
///
/// ## Examples
///
/// ```gleam
/// // api.abort_operation(runtime, operation)
/// ```
///
pub fn abort_operation(runtime: Runtime, operation: OpId) -> Nil {
  abort_strand_operation(runtime.tree, runtime.strand, operation)
}

// The same request addressed by the tree and a strand name rather than by a
// whole `Runtime`. A drain reaches a driver through these two references only,
// which is what lets `Drain` hold nothing else.
/// Requests abortion of a specific strand operation on a live strand driver.
fn abort_strand_operation(
  tree: SessionTree,
  strand_name: String,
  operation: OpId,
) -> Nil {
  case supervisor.strand_subject(tree, strand_name) {
    Ok(subject) -> strand_runtime.request_abort(subject, operation)

    // No live driver (mid-restart): nothing can serialize the marker
    // right now; as with a pre-commit crash, the caller re-requests
    // (pi §4.6).
    Error(Nil) -> Nil
  }
}

/// Closes the runtime: shuts the tree down the way OTP shuts a
/// supervision tree down — strand drivers first, the writer they commit
/// through after them, everything with reason `shutdown` rather than
/// `kill` — and then closes the storage handle, releasing the writer
/// lease. Durable state stops at a commit boundary either way, because
/// commits are atomic in the storage actor; what the orderly stop adds
/// is that no strand is still running when its writer goes, and that a
/// close asked for logs no crash report.
///
/// Lease release depends on the shutdown barrier. Provider reapers may
/// deliberately outlive strand drivers while a native request drains, so
/// `close` monitors the live drain ledger before stopping the root and accepts
/// only its clean termination after every reaper is gone. A missing or
/// abnormally dead ledger returns `BackendFault` and deliberately leaves the
/// lease held. Reopening beside an unconfirmed old request would be a worse
/// failure than delayed recovery through the lease TTL.
///
/// ## Examples
///
/// ```gleam
/// // api.close(runtime)
/// ```
///
pub fn close(runtime: Runtime) -> Result(Nil, storage.StorageError) {
  use _nil <- result.try(
    supervisor.shutdown(runtime.tree, grace_ms: close_grace_ms)
    |> result.map_error(fn(_nil) {
      storage.BackendFault(
        reason: "runtime drain ledger stopped without a clean acknowledgement",
      )
    }),
  )
  session.close(runtime.session)
}

/// How long `close` lets the root acknowledge its `sys:terminate` request.
/// Provider drain after that handshake is deliberately unbounded: the writer
/// lease is not released until the teardown witness is conclusive.
pub const close_grace_ms = 5000

/// Polls (reading the session store directly, so it survives tree
/// restarts) until the named operation's terminal result is recorded,
/// returning it. `Error(Nil)` on timeout.
///
/// The wait is keyed by the *operation*, not by the strand's latest
/// result: the terminal transaction records the outcome under the
/// operation-keyed `operation-result/{op}` fact atomically with
/// `strand.last_result`, so a child that has already started (or even
/// finished) a second run cannot make the first result unobservable —
/// latest-wins overwrites the strand register, never the operation's
/// own row. The strand register is still consulted as a fallback for
/// sessions recorded before the operation-keyed row existed.
///
/// ## Examples
///
/// ```gleam
/// // api.await_result(runtime, operation, within_ms: 5000)
/// ```
///
pub fn await_result(
  runtime: Runtime,
  operation: OpId,
  within_ms timeout_ms: Int,
) -> Result(LastResult, Nil) {
  await_stored_result(
    runtime.session,
    runtime.strand,
    operation,
    within_ms: timeout_ms,
  )
}

// The same wait addressed by the session store and a strand name rather than
// by a whole `Runtime`. A drain reaches a terminal through these two
// references only, which is what lets `Drain` hold nothing else.
/// Polls session storage until a terminal result is recorded for the operation.
fn await_stored_result(
  store: Session,
  strand_name: String,
  operation: OpId,
  within_ms timeout_ms: Int,
) -> Result(LastResult, Nil) {
  await_stored_result_on(
    poll.monotonic(),
    store,
    strand_name,
    operation,
    within_ms: timeout_ms,
  )
}

/// The first gap between result polls, in milliseconds.
///
/// An operation that settles quickly is found as fast as a fixed 10 ms poll
/// would find it, because the early gaps are the old ones.
const result_poll_first_gap_ms = 10

/// The longest gap between result polls, in milliseconds.
///
/// A miss costs two store reads, and an agent turn runs for minutes, so a
/// 10 ms period made a long wait the busiest reader of the session store.
/// At this cap a wait settles at four probes a second, and the most latency
/// the backoff can add to an operation that ended is one gap.
const result_poll_cap_ms = 250

/// The result wait on a caller-supplied clock, which is the seam its tests use.
///
/// A bounded poll in the caller's own process: the result is durable state,
/// not a message, so there is nothing to select on. The first attempt is
/// immediate and a last one is made at the deadline, so a result that lands
/// exactly as the budget runs out is still found. Between attempts the gap
/// doubles from `result_poll_first_gap_ms` (10, 20, 40, 80, 160 ms) and then
/// stays at `result_poll_cap_ms`; the schedule is `weft/poll`'s `Doubling`
/// interval, so the deadline rules are the loop's own and are not restated
/// here.
///
/// ## Examples
///
/// ```gleam
/// // api.await_stored_result_on(poll.monotonic(), store, "main", op, within_ms: 5000)
/// ```
@internal
pub fn await_stored_result_on(
  clock: poll.Clock,
  store: Session,
  strand_name: String,
  operation: OpId,
  within_ms timeout_ms: Int,
) -> Result(LastResult, Nil) {
  let outcome =
    poll.until_on(
      clock:,
      within: timeout_ms,
      every: poll.Doubling(
        from: result_poll_first_gap_ms,
        to: result_poll_cap_ms,
      ),
      attempt: fn() {
        case settled_result(store, strand_name, operation) {
          Some(last) -> poll.Done(last)
          None -> poll.Retry
        }
      },
    )

  // Inspects the poll outcome to return the result or timeout.
  case outcome {
    poll.Answered(last) -> Ok(last)
    poll.Expired -> Error(Nil)

    // The probe never fails outright; the arm is exhaustiveness.
    poll.Failed(Nil) -> Error(Nil)
  }
}

// The operation's terminal record, if it has landed: the operation-keyed
// fact first, then the strand's last-result cell as a fallback, and only
// when that cell names this very operation. The fallback is not a
// substitute — an eager read would run it even when the operation-keyed
// fact already answered — so it stays behind the first miss.
/// Reads the settled result from operation-keyed record or fallback last_result.
fn settled_result(
  store: Session,
  strand_name: String,
  operation: OpId,
) -> Option(LastResult) {
  case operation_result(store, operation) {
    Some(last) -> Some(last)
    None ->
      case session.last_result(store, strand_name) {
        Ok(Some(session.Cell(value: last, ..))) ->
          case result_operation(last) == operation {
            True -> Some(last)
            False -> None
          }
        _ -> None
      }
  }
}

// The operation-keyed terminal record, read straight from the session
// store (like the fallback register) so the await survives tree
// restarts. An unreadable or undecodable row reads as absent — the
// caller keeps polling and times out rather than faulting, exactly as a
// missing result behaves.
/// Looks up the operation-keyed terminal result fact from storage.
fn operation_result(store: Session, op: OpId) -> Option(LastResult) {
  let key = operation.result_fact_key(op)

  // Queries the operation result custom fact from storage.
  case storage.get_register(store.store, register.FactCustom, key) {
    Ok(Some(storage.Register(value:, ..))) ->
      case codec.decode_last_result(value.payload) {
        Ok(last) -> Some(last)
        Error(_report) -> None
      }
    _ -> None
  }
}

// --- multi-strand operations ----------------------------------------------

/// Why `create_strand` failed.
pub type CreateStrandError {
  /// A strand with this name already has registers in the store.
  StrandExists(name: String)

  /// The fork-point entry does not exist in the tree.
  UnknownForkPoint(entry: EntryId)

  /// Seeding the strand's registers failed.
  SeedFailed(reason: String)

  /// The strand driver could not be started.
  StartFailed(reason: String)

  /// The strand exists and its driver runs, but the task brief was not
  /// accepted.
  BriefRejected(error: ApiError)

  /// The name begins with `^`, which `parent_reference_prefix` reserves. The
  /// Agency writes a spawn from another orchestrator as a child of the
  /// reference `^{strand}`, and the reference names no strand of this session,
  /// so no strand may be created under a name that could be one.
  InvalidStrandName(name: String)
}

/// The prefix that marks a name as a reference to a parent strand on another
/// orchestrator (protocol-change/084). A child spawned from a remote parent has
/// the reference `^main` as its lineage parent, and the reference is never a
/// strand of the session. Reserving the prefix here makes that a property of
/// strand creation and not of whoever happens to name the next strand.
pub const parent_reference_prefix = "^"

/// Creates a named subagent strand: seeds its three registers durably —
/// its own model identity in `strand.config`, its own leaf register
/// seeded `at` the given entry (fork-in-place: same tree, own cursor;
/// `None` starts at the root) — starts its driver under the existing
/// StrandSupervisor, accepts `brief` as the strand's first prompt run,
/// and rings its doorbell. Returns the brief run's operation id, which
/// `await_strand_result` can wait on.
///
/// Because the registers are seeded before anything runs, recovery
/// restores the strand on every subsequent (re)boot of the tree.
///
/// ## Examples
///
/// ```gleam
/// // api.create_strand(runtime, named: "sub:1", configuration: sub_config,
/// //   at: Some(leaf), brief: [task_brief_message])
/// ```
///
pub fn create_strand(
  runtime: Runtime,
  named name: String,
  configuration configuration: StrandConfiguration,
  at fork_point: Option(EntryId),
  brief brief: List(AgentMessage),
) -> Result(OpId, CreateStrandError) {
  use Nil <- result.try(validate_fork_point(runtime, fork_point))
  use Nil <- result.try(seed_strand(runtime, name, configuration, fork_point))
  adopt_strand(runtime, named: name, brief:)
}

/// Seeds a named strand's three registers and starts its driver, exactly
/// as `create_strand` does, but accepts no brief: the strand exists and
/// sits idle until something prompts it. The `fork`/`create_strand`
/// protocol commands make strands this way — a human names or forks a
/// strand and prompts it afterward, on its own schedule.
///
/// Because no run is accepted here, `BriefRejected` can never be this
/// call's error; it still appears in `CreateStrandError` because the type
/// is shared with `create_strand`.
///
/// ## Examples
///
/// ```gleam
/// // api.create_idle_strand(runtime, named: "sub:1", configuration: config,
/// //   at: Some(fork_point))
/// ```
///
pub fn create_idle_strand(
  runtime: Runtime,
  named name: String,
  configuration configuration: StrandConfiguration,
  at fork_point: Option(EntryId),
) -> Result(Nil, CreateStrandError) {
  use Nil <- result.try(validate_fork_point(runtime, fork_point))
  use Nil <- result.try(seed_strand(runtime, name, configuration, fork_point))
  start_driver(runtime, name)
}

/// Starts the driver for an **already-seeded** strand and accepts `brief`
/// as a run on it — the second half of `create_strand`, on its own.
///
/// It exists because `create_strand` is two commits, not one: the seed
/// claims the three registers, and the brief is a separate accepted run.
/// A crash in between leaves a strand whose name is permanently claimed,
/// whose `strand.state.current_operation` is `None`, which has no
/// `last_result`, and which the booter faithfully restarts on every
/// reboot — forever, doing nothing. Nothing in `create_strand` can
/// recover that state, because re-seeding is refused as `StrandExists`.
/// This is the arm that finishes the job: `accept_quietly` brings its own
/// CAS retry ladder, so it is safe against a driver that may be
/// mid-anything, and starting a driver that is already alive is a no-op.
///
/// ## Examples
///
/// ```gleam
/// // api.adopt_strand(runtime, named: "sub:1", brief: [task_brief])
/// ```
///
pub fn adopt_strand(
  runtime: Runtime,
  named name: String,
  brief brief: List(AgentMessage),
) -> Result(OpId, CreateStrandError) {
  use Nil <- result.try(start_driver(runtime, name))
  let subagent = on_strand(runtime, name)

  // Dispatches the brief to the subagent strand.
  case accept_quietly(subagent, brief) {
    Error(error) -> Error(BriefRejected(error:))
    Ok(operation) -> {
      nudge(subagent)
      Ok(operation)
    }
  }
}

// The driver-start half `adopt_strand` and `create_idle_strand` share:
// start (or find already alive) the named strand's driver under the
// existing StrandSupervisor.
/// Starts the named strand's driver under the supervisor tree if not running.
fn start_driver(
  runtime: Runtime,
  name: String,
) -> Result(Nil, CreateStrandError) {
  supervisor.start_strand(runtime.tree, name)
  |> result.map_error(fn(error) {
    StartFailed(reason: describe_start_error(error))
  })
}

/// The operation a terminal result belongs to.
///
/// ## Examples
///
/// ```gleam
/// // api.result_operation(last) == operation
/// ```
///
pub fn result_operation(last: LastResult) -> OpId {
  case last {
    operation.RunLastResult(operation:, ..) -> operation
    operation.CompactionLastResult(operation:, ..) -> operation
    operation.NavigationLastResult(operation:, ..) -> operation
  }
}

/// Validates that a fork point entry exists in storage when provided.
fn validate_fork_point(
  runtime: Runtime,
  fork_point: Option(EntryId),
) -> Result(Nil, CreateStrandError) {
  // Checks if fork point is specified and verifies its presence in storage.
  case fork_point {
    None -> Ok(Nil)
    Some(entry) -> {
      use found <- result.try(
        writer.get_entries(writer_subject(runtime), [entry])
        |> result.map_error(fn(error) {
          SeedFailed(reason: describe_writer_read(error))
        }),
      )
      use <- bool.guard(when: dict.has_key(found, entry), return: Ok(Nil))
      Error(UnknownForkPoint(entry:))
    }
  }
}

/// Seeds the initial registers for a newly created strand in storage.
fn seed_strand(
  runtime: Runtime,
  name: String,
  configuration: StrandConfiguration,
  fork_point: Option(EntryId),
) -> Result(Nil, CreateStrandError) {
  use <- bool.guard(
    when: string.starts_with(name, parent_reference_prefix),
    return: Error(InvalidStrandName(name:)),
  )
  let seed =
    tx.Tx(
      writes: [
        tx.SetRegister(
          ns: register.StrandConfig,
          key: name,
          value: register.value(codec.encode_configuration(configuration)),
        ),
        tx.SetRegister(
          ns: register.StrandLeaf,
          key: name,
          value: register.leaf_value(fork_point),
        ),
        tx.SetRegister(
          ns: register.StrandState,
          key: name,
          value: register.value(
            codec.encode_strand_state(
              strand.StrandState(current_operation: None, pending_next_run: []),
            ),
          ),
        ),
      ],
      expected: [
        tx.Expect(ns: register.StrandConfig, key: name, seq: None),
        tx.Expect(ns: register.StrandLeaf, key: name, seq: None),
        tx.Expect(ns: register.StrandState, key: name, seq: None),
      ],
    )

  // Commits the initial strand registers seed transaction.
  case writer.commit(writer_subject(runtime), seed) {
    Ok(_) -> Ok(Nil)
    Error(writer.Unavailable) ->
      Error(SeedFailed("the session writer is unavailable"))
    Error(writer.Underlying(tx.StaleExpectation(..))) ->
      Error(StrandExists(name:))
    Error(writer.Underlying(tx.Corruption(report:))) ->
      Error(SeedFailed(reason: report.boundary))
    Error(writer.Underlying(tx.Faulted(reason:))) -> Error(SeedFailed(reason:))

    // `CreateStrandError` already flattens every backend refusal into a
    // reason, and its one consumer renders it as text; the distinction
    // that has to survive as a value is the one at the admission
    // surface, where a caller can act on it.
    Error(writer.Underlying(tx.LeaseLost(held_by:))) ->
      Error(SeedFailed(reason: tx.describe_lease_loss(held_by)))
  }
}

/// How a `send_to_strand` payload landed on the target.
pub type Delivery {
  /// The target had an open run: the message is a durable steer item on
  /// its queue.
  Steered(entry: EntryId)

  /// The target was idle: the message was accepted as a fresh run.
  Started(operation: OpId)

  /// The target has an open ask routed to the owner, so the message was not
  /// allowed to start a run or to join one. It is a durable next-run item: the
  /// strand's next run, which only the owner's message or the answer starts,
  /// places it ahead of that run's own prompt. Nothing was woken and this call
  /// did not ring the doorbell. A caller that rings it afterwards wakes
  /// nothing, since the doorbell only makes a strand with an open run poll.
  Held(entry: EntryId)
}

/// Sends a message to another strand, per the inter-agent doctrine
/// (design §4.6): the payload travels as a durable queue admission on
/// the target — a steer onto its open run, or a fresh accepted run when
/// it is idle — and the doorbell is only an ephemeral nudge whose loss
/// costs latency, never data. Peer-to-peer conversation is mutual
/// `send_to_strand`; request/reply is `create_strand` + the child's
/// terminal result via `await_strand_result`.
///
/// An idle target with an open ask routed to its owner is the exception to
/// the fresh run: this door is how every automatic input reaches a strand, and
/// none of them is the answer, so the message is held as a next-run item
/// instead (`Held`, protocol-change/119, the 2026-11-23 addendum). The owner's
/// own messages do not come through here.
///
/// ## Examples
///
/// ```gleam
/// // api.send_to_strand(runtime, to: "main", message: findings)
/// ```
///
pub fn send_to_strand(
  runtime: Runtime,
  to target: String,
  message message: AgentMessage,
) -> Result(Delivery, ApiError) {
  send_attempts(on_strand(runtime, target), message, None, HoldForAsk, 4)
}

/// Sends to a child under the caller's current operation. An idle child gains
/// a fresh budget and owner atomically with the accepted run. An explicit
/// budget is only meaningful for a new run, so it refuses an already busy
/// child instead of silently ignoring or extending the budget.
///
/// ## Examples
///
/// ```gleam
/// // api.send_to_child(parent_runtime, child, message, owner, Some(900_000))
/// ```
pub fn send_to_child(
  runtime: Runtime,
  to target: String,
  message message: AgentMessage,
  owner owner: OpId,
  within_ms within_ms: Option(Int),
) -> Result(Delivery, ApiError) {
  let continuation =
    Continuation(owner: #(runtime.strand, owner), within_ms:, execution: None)
  send_child_attempts(on_strand(runtime, target), message, continuation, 4)
}

/// Steers an active recipient while checking async custody atomically.
/// This never wakes an idle parent or transfers custody of its operation.
///
/// ## Examples
///
/// ```gleam
/// // api.steer_async(runtime, message, custody)
/// ```
pub fn steer_async(
  runtime: Runtime,
  message: AgentMessage,
  custody: AsyncCustody,
) -> Result(Delivery, ApiError) {
  use entry <- result.map(enqueue_guarded(
    runtime,
    message,
    queue.enqueue_steer,
    None,
    Some(custody),
  ))
  nudge(runtime)
  Steered(entry)
}

/// Admits or steers a child under fixed asynchronous execution custody.
/// The recipient's lineage may still be unpublished during its first run;
/// custody is committed with admission rather than inferred from that ledger.
///
/// ## Examples
///
/// ```gleam
/// // api.send_to_async_child(runtime, child, brief, custody, Some(30_000))
/// ```
pub fn send_to_async_child(
  runtime: Runtime,
  to target: String,
  message message: AgentMessage,
  custody custody: AsyncCustody,
  within_ms within_ms: Option(Int),
) -> Result(Delivery, ApiError) {
  let continuation =
    Continuation(
      owner: #(custody.strand, custody.operation),
      within_ms:,
      execution: Some(custody),
    )
  send_child_attempts(on_strand(runtime, target), message, continuation, 4)
}

/// Retries sending a child message across runs and active steers.
fn send_child_attempts(
  target: Runtime,
  message: AgentMessage,
  continuation: Continuation,
  attempts: Int,
) -> Result(Delivery, ApiError) {
  use <- bool.guard(when: attempts <= 0, return: Error(RaceLost))
  let admission = fn() {
    accept_with_child_run(
      target,
      AcceptRun(prompts: [message]),
      None,
      Some(continuation),
    )
    |> result.map(fn(operation) {
      nudge(target)
      Started(operation:)
    })
  }

  // A non-positive budget is refused before anything else, as it always was,
  // so a hold never turns a bad argument into an accepted message.
  use <- bool.guard(
    when: non_positive(continuation.within_ms),
    return: Error(ReadFailed("within_ms must be positive")),
  )

  // A child waiting on its owner's answer is held like any other strand, and
  // the parent's `within_ms` and run continuation do not apply to a message
  // that starts no run. The exception is a send under async execution
  // custody, whose run is the execution's own and is never a child with a
  // question outstanding.
  use <- bool.lazy_guard(
    when: option.is_none(continuation.execution) && waiting_on_owner(target),
    return: fn() {
      hold_next_run(target, message, None) |> result.map(Held(entry: _))
    },
  )

  // Determines whether to start fresh run or steer open run based on budget.
  case continuation.within_ms {
    Some(ms) if ms <= 0 -> Error(ReadFailed("within_ms must be positive"))
    Some(_) -> admission()
    None ->
      case
        enqueue_guarded(
          target,
          message,
          queue.enqueue_steer,
          None,
          continuation.execution,
        )
      {
        Ok(entry) -> {
          nudge(target)
          Ok(Steered(entry:))
        }
        Error(QueueRejected(reason: queue.NoActiveRun)) ->
          case admission() {
            Error(AcceptRejected(StrandBusy)) ->
              send_child_attempts(target, message, continuation, attempts - 1)
            outcome -> outcome
          }
        Error(error) -> Error(error)
      }
  }
}

/// Whether a budget was given and is zero or less.
fn non_positive(within_ms: Option(Int)) -> Bool {
  case within_ms {
    Some(ms) -> ms <= 0
    None -> False
  }
}

/// Whether `send_attempts` may hold a message for an open ask.
type Hold {
  /// An automatic input: an open owner ask on the target holds the message.
  HoldForAsk

  /// A person's input, which always goes through.
  NeverHold
}

/// Retries sending a message by attempting steer and then new run acceptance.
fn send_attempts(
  target: Runtime,
  message: AgentMessage,
  mark: Option(Mark),
  hold: Hold,
  attempts: Int,
) -> Result(Delivery, ApiError) {
  use <- bool.guard(when: attempts <= 0, return: Error(RaceLost))

  // An automatic input never reaches a strand with a question outstanding.
  // Joining the run that made the ask would continue it past the ask, and
  // starting one would carry on without the answer, so either way the message
  // waits as a next-run item.
  use <- bool.lazy_guard(
    when: hold == HoldForAsk && waiting_on_owner(target),
    return: fn() {
      hold_next_run(target, message, mark) |> result.map(Held(entry: _))
    },
  )

  // Attempts to enqueue message as a steer onto an active run first.
  case enqueue(target, message, queue.enqueue_steer, mark) {
    Ok(entry) -> {
      nudge(target)
      Ok(Steered(entry:))
    }
    Error(QueueRejected(reason: queue.NoActiveRun)) ->
      case accept_request(target, AcceptRun(prompts: [message]), mark) {
        Ok(operation) -> {
          nudge(target)
          Ok(Started(operation:))
        }

        // A run opened between the steer refusal and the accept: try
        // the steer again.
        Error(AcceptRejected(reason: StrandBusy)) ->
          send_attempts(target, message, mark, hold, attempts - 1)
        Error(error) -> Error(error)
      }
    Error(error) -> Error(error)
  }
}

/// How many items a strand holds for its next run at most. An item is held
/// until the owner's next message or answer starts a run, and every run until
/// then holds its automatic inputs too, so a sender with a schedule would
/// otherwise fill the queue for as long as that took. The number matches the
/// bound on open asks. It covers the four live jobs a strand may have and a
/// rationed advisor with room to spare, and it keeps what the next run places
/// near 200 KB, since a completion notice quotes at most about 5 KB.
pub const next_run_limit = 32

/// Queues a message as a next-run item: durable, admitted in any state, and
/// never starting a run or joining one.
///
/// The commit expects the strand state it read, so a lost race re-reads. A
/// mark, when there is one, spends in the same commit, so a sender that fires
/// at most once spends its claim exactly when the message is held.
fn hold_next_run(
  runtime: Runtime,
  message: AgentMessage,
  mark: Option(Mark),
) -> Result(EntryId, ApiError) {
  retry_admission(4, fn() {
    use <- attempt
    use #(seq, strand_state) <- result.try(read_strand_state(runtime))
    use <- bool.guard(
      when: list.length(strand_state.pending_next_run) >= next_run_limit,
      return: Ok(
        Done(
          Error(QueueRejected(reason: queue.NextRunFull(limit: next_run_limit))),
        ),
      ),
    )
    let #(_now, generator) = mint_context(runtime)
    let #(entry, _next, plan_tx) =
      queue.enqueue_next_run(
        runtime.strand,
        strand_state,
        seq,
        generator,
        PendingMessage(message:),
      )
    commit_admission(
      writer.commit(writer_subject(runtime), marked(plan_tx, mark)),
      mark,
      on_ok: entry,
    )
  })
}

/// The addressed strand's open asks that wait on the owner, oldest first.
///
/// An ask ends its run, and the strand then waits for a message that begins
/// "Answer to your ask". While an ask is open, an input that nobody typed
/// does not wake the strand (protocol-change/119, the 2026-11-23 addendum),
/// and its next request carries a reminder.
///
/// ## Examples
///
/// ```gleam
/// // api.open_owner_asks(api.on_strand(runtime, "main")) == Ok([])
/// ```
///
pub fn open_owner_asks(
  runtime: Runtime,
) -> Result(List(attention.Ask), ApiError) {
  use cells <- result.map(reserved_facts(
    runtime,
    prefix: attention_ask_fact_prefix,
  ))
  attention_hold.holding(cells, runtime.strand)
}

/// Whether the addressed strand has a question outstanding. A store that will
/// not answer reads as none, so the failure costs the old behavior, a wake, and
/// never a message held by a read nobody could confirm.
///
/// ## Examples
///
/// ```gleam
/// // api.waiting_on_owner(api.on_strand(runtime, "main")) == False
/// ```
///
pub fn waiting_on_owner(target: Runtime) -> Bool {
  case open_owner_asks(target) {
    Ok([_, ..]) -> True
    Ok([]) | Error(_) -> False
  }
}

/// Sends a message to another strand carrying one write-once claim, so
/// whichever admission door it lands through — a steer onto an open run
/// or a fresh run on an idle strand — the mark spends atomically with
/// it. The same `send_attempts` as `send_to_strand`, with the mark
/// threaded into both doors it tries, so the steer-versus-accept
/// reconciliation exists once; the difference is entirely in *why* a
/// caller reaches for it — see `steer_marking`'s doc comment for the
/// write-once argument this applies to whichever path the message
/// actually takes.
///
/// ## Examples
///
/// ```gleam
/// // api.send_to_strand_marking(runtime, to: "main", message: findings,
/// //   mark: api.Mark(key: "rule/fired/main/x", value: json.Null))
/// ```
///
pub fn send_to_strand_marking(
  runtime: Runtime,
  to target: String,
  message message: AgentMessage,
  mark mark: Mark,
) -> Result(Delivery, ApiError) {
  use <- bool.guard(
    when: !reserved_fact_key(mark.key),
    return: Error(UnreservedFactKey(key: mark.key)),
  )
  send_attempts(on_strand(runtime, target), message, Some(mark), HoldForAsk, 4)
}

/// Sends a person's message to a strand, carrying one write-once claim: the
/// steer-then-start reconciliation of `send_to_strand_marking` without the
/// hold. A person's input always goes through, so an open ask on the target
/// does not keep it from joining an open run or starting one.
///
/// ## Examples
///
/// ```gleam
/// // api.send_as_owner_marking(runtime, to: "main", message: typed,
/// //   mark: api.Mark(key: "relay/received/m1", value: json.Null))
/// ```
///
pub fn send_as_owner_marking(
  runtime: Runtime,
  to target: String,
  message message: AgentMessage,
  mark mark: Mark,
) -> Result(Delivery, ApiError) {
  use <- bool.guard(
    when: !reserved_fact_key(mark.key),
    return: Error(UnreservedFactKey(key: mark.key)),
  )
  send_attempts(on_strand(runtime, target), message, Some(mark), NeverHold, 4)
}

/// Awaits another strand's terminal result for `operation` — the parent
/// half of the request/reply pattern (design §4.6): the child's terminal
/// `strand.last_result` is durable, so this survives tree restarts.
///
/// ## Examples
///
/// ```gleam
/// // api.await_strand_result(runtime, "sub:1", op, within_ms: 5000)
/// ```
///
pub fn await_strand_result(
  runtime: Runtime,
  strand strand_name: String,
  operation operation: OpId,
  within_ms timeout_ms: Int,
) -> Result(LastResult, Nil) {
  await_result(on_strand(runtime, strand_name), operation, timeout_ms)
}

/// Cancels every strand that is running something and waits, within one
/// shared budget, for those cancellations to reach their terminals.
///
/// This is the daemon drain's runtime half. Requesting an abort is
/// fire-and-forget: `abort_operation` hands the request to the strand's
/// driver and returns, and the driver commits the durable marker and
/// reconciles on its own next turn. A caller that stopped the tree right
/// after requesting would kill the driver before the terminal landed, and
/// the in-flight turn would be lost — the very outcome this exists to
/// prevent. So the requests are made first, and only then are the
/// resulting terminals awaited.
///
/// **The budget is shared, not per strand.** The caller is a bounded
/// shutdown: awaiting N strands at a per-strand timeout would make the
/// worst case N times that budget before the caller may proceed, which the
/// daemon's own shutdown window will not tolerate. So the deadline is
/// computed once, and each strand awaits only what remains of it; a strand
/// whose share has run out is skipped — its abort was still requested, it
/// is simply not waited for. The caller proceeds either way, because a
/// drain that outlived its budget is worse than one that reports partial
/// confirmation.
///
/// **Each strand awaits the operation it was running when it was
/// observed**, captured before the request is sent. Re-reading the strand
/// after the send could observe a successor admitted by a concurrent
/// submission, and awaiting that would be waiting for the wrong run.
///
/// ## Examples
///
/// ```gleam
/// // api.drain(runtime, within_ms: 5000)
/// ```
///
pub fn drain(runtime: Runtime, within_ms timeout_ms: Int) -> Nil {
  drain_within(draining(runtime), within_ms: timeout_ms)
}

/// Everything `drain` reads, and nothing else: the tree it addresses strands
/// through and the session it reads their state from.
///
/// A holder that must be able to drain a session later, but does nothing else
/// with it, keeps one of these instead of the whole `Runtime`. The reason is
/// memory rather than taste. `Runtime.effects` reaches the session's whole
/// effect graph — megabytes of closures over its tool registry — and a
/// `Runtime` held in another process, or sent to one, pays for a full copy of
/// that graph. The daemon's session manager is exactly such a holder: it keeps
/// one resident value per admitted session and needs only to drain it. Neither
/// field here is duplicated per session; both are handles to processes and to
/// a storage actor.
pub opaque type Drain {
  Drain(tree: SessionTree, session: Session)
}

/// Projects the two references a drain reads out of a whole runtime.
///
/// ## Examples
///
/// ```gleam
/// // api.drain_within(api.draining(runtime), within_ms: 5000)
/// ```
pub fn draining(runtime: Runtime) -> Drain {
  Drain(tree: runtime.tree, session: runtime.session)
}

/// Drains a session addressed by its projection rather than by a whole
/// runtime. `drain` is this function applied to `draining`, and the contract
/// above — one shared budget, requests before waits, each strand awaiting the
/// operation it was observed running — is this function's contract.
///
/// ## Examples
///
/// ```gleam
/// // api.drain_within(handle, within_ms: 5000)
/// ```
pub fn drain_within(handle: Drain, within_ms timeout_ms: Int) -> Nil {
  // Lists all strand names to initiate orderly abort on active operations.
  case strand_names(handle.tree) {
    Error(_) -> Nil
    Ok(strands) -> {
      let deadline = poll.monotonic().now() + int.max(timeout_ms, 0)

      // Observe and request first, so every strand's abort is in flight
      // before any of them is waited for; a slow terminal cannot delay a
      // later strand's request past the deadline.
      let running =
        list.filter_map(strands, fn(strand) {
          // Checks if the strand has an active running operation to abort.
          case session.strand_state(handle.session, strand) {
            Ok(Some(session.Cell(
              value: strand.StrandState(current_operation: Some(op), ..),
              ..,
            ))) -> {
              abort_strand_operation(handle.tree, strand, op)
              Ok(#(strand, op))
            }
            Ok(None) | Ok(Some(_)) | Error(_) -> Error(Nil)
          }
        })

      // Then wait, each against what remains of the one deadline.
      list.each(running, fn(pair) {
        let #(strand, op) = pair
        let remaining = deadline - poll.monotonic().now()

        // Waits for the aborted operation result if time remains.
        case remaining > 0 {
          True -> {
            let _ =
              await_stored_result(
                handle.session,
                strand,
                op,
                within_ms: remaining,
              )
            Nil
          }
          False -> Nil
        }
      })
      Nil
    }
  }
}

/// Every strand the store knows, sorted by name.
///
/// ## Examples
///
/// ```gleam
/// // api.strands(runtime) == Ok(["main", "sub:1", "sub:2"])
/// ```
///
pub fn strands(runtime: Runtime) -> Result(List(String), ApiError) {
  strand_names(runtime.tree)
}

// The same listing addressed by the tree alone. `Drain` holds the tree, so a
// drain can enumerate strands without the `Runtime` that named one of them.
/// Lists all known strand names registered in storage.
fn strand_names(tree: SessionTree) -> Result(List(String), ApiError) {
  case writer.list_registers(tree.writer, register.StrandConfig, None) {
    Error(error) -> Error(read_failure(error))
    Ok(cells) ->
      cells
      |> list.map(fn(pair) { pair.0 })
      |> list.sort(string.compare)
      |> Ok
  }
}

// --- the blackboard (design §4.6) ------------------------------------------

/// Writes one `fact.custom` cell — the shared multi-agent blackboard.
/// Keys under the reserved prefixes — see `reserved_fact_key` — are
/// refused, so no fact can forge an approval record, shadow a terminal
/// result, rewrite a parent edge in the lineage ledger, or overwrite the
/// pinned system prompt.
///
/// **This write is last-write-wins.** The single write is atomic and
/// journalled like any other, and that is the whole of what it
/// guarantees: two strands writing the same key overwrite each other
/// silently, and a read-modify-write — a reviewer appending to a list a
/// second reviewer is also appending to — loses one of them. It is the
/// right shape for a cell one writer owns, which is what the `agent/`
/// namespacing behind `agent_note` makes of it. A caller that needs the
/// concurrent case wants `fact_cell` and `put_fact_expecting`, which are
/// the same write with the seq it read asserted.
///
/// Registers are durable state, not a communication medium: pair a fact
/// write with a `send_to_strand` (or rely on the reader's checkpoint)
/// when the reader must act on it.
///
/// ## Examples
///
/// ```gleam
/// // api.put_fact(runtime, "review/findings", json.String("auth.gleam:42"))
/// ```
///
pub fn put_fact(
  runtime: Runtime,
  key: String,
  value: JsonValue,
) -> Result(Nil, ApiError) {
  case reserved_fact_key(key) {
    True -> Error(ReservedFactKey(key:))
    False -> commit_fact(runtime, key, value)
  }
}

/// One `fact.custom` cell with the seq of the write that put it there —
/// the read half of a compare-and-set. `None` is an absent cell, which
/// is a legitimate expectation rather than a failure: a writer that
/// means "only if nobody has written this yet" passes it straight to
/// `put_fact_expecting`.
///
/// ## Examples
///
/// ```gleam
/// // api.fact_cell(runtime, "review/findings")
/// ```
///
pub fn fact_cell(
  runtime: Runtime,
  key: String,
) -> Result(Option(FactCell), ApiError) {
  fact_cell_with(fact_handle(runtime), key)
}

/// Reads the same fact cell through a projected host capability.
///
/// Missing bindings and failed reads have exactly Runtime's classifications.
///
/// ## Examples
///
/// ```gleam
/// // api.fact_cell_with(api.fact_handle(runtime), "client/directory_access")
/// ```
@internal
pub fn fact_cell_with(
  handle: FactHandle,
  key: String,
) -> Result(Option(FactCell), ApiError) {
  case writer.get_register(handle.writer, register.FactCustom, key) {
    Error(error) -> Error(read_failure(error))
    Ok(None) -> Ok(None)
    Ok(Some(storage.Register(value:, seq:))) ->
      Ok(Some(FactCell(value: value.payload, seq:)))
  }
}

/// Shared run defaults carry their original sequence so admission can compare
/// the complete value in the same transaction that creates the run.
@internal
pub type RunDefaults {
  RunDefaults(settings: RunSettings, origin: Option(Origin), seq: Option(Seq))
}

/// Reads shared defaults without replacing malformed state with host settings.
///
/// ## Examples
///
/// ```gleam
/// // api.run_defaults_cell(runtime)
/// ```
@internal
pub fn run_defaults_cell(runtime: Runtime) -> Result(RunDefaults, ApiError) {
  use cell <- result.try(fact_cell(runtime, run_settings_key))

  // Reads run defaults from cell or falls back to runtime settings.
  case cell {
    None -> Ok(RunDefaults(runtime.settings, None, None))
    Some(FactCell(json.Object(fields), seq)) -> {
      // Parses queue mode setting from fields.
      use queue <- result.try(case list.key_find(fields, "queue_mode") {
        Ok(json.String("consume_all")) -> Ok(operation.ConsumeAll)
        Ok(json.String("one_at_a_time")) -> Ok(operation.OneAtATime)
        _ -> Error(ReadFailed("invalid shared queue mode"))
      })

      // Parses tool execution setting from fields.
      use execution <- result.try(case list.key_find(fields, "tool_execution") {
        Ok(json.String("parallel")) -> Ok(operation.Parallel)
        Ok(json.String("sequential")) -> Ok(operation.Sequential)
        _ -> Error(ReadFailed("invalid shared tool execution"))
      })

      use author <- result.try(
        origin.decode_field(fields)
        |> result.map_error(fn(_) {
          ReadFailed("invalid shared settings origin")
        }),
      )
      Ok(RunDefaults(
        RunSettings(
          ..runtime.settings,
          steering_mode: queue,
          follow_up_mode: queue,
          tool_execution: execution,
        ),
        author,
        Some(seq),
      ))
    }
    Some(_) -> Error(ReadFailed("invalid shared run settings"))
  }
}

/// Encodes the complete shared value and its author in one register payload.
///
/// ## Examples
///
/// ```gleam
/// // api.encode_run_defaults(settings, author)
/// ```
@internal
pub fn encode_run_defaults(
  settings: RunSettings,
  author: Option(Origin),
) -> JsonValue {
  // Serializes steering mode setting to string.
  let queue = case settings.steering_mode {
    operation.ConsumeAll -> "consume_all"
    operation.OneAtATime -> "one_at_a_time"
  }

  // Serializes tool execution setting to string.
  let execution = case settings.tool_execution {
    operation.Parallel -> "parallel"
    operation.Sequential -> "sequential"
  }

  json.Object([
    #("queue_mode", json.String(queue)),
    #("tool_execution", json.String(execution)),
    #("origin", origin.encode(author)),
  ])
}

/// Writes one `fact.custom` cell only if it is still at the seq the
/// caller read — the compare-and-set `put_fact` is not, and the only way
/// a read-modify-write over a shared cell is expressible.
///
/// `expected` is what `fact_cell` returned: `Some(seq)` for a cell read
/// at that seq, `None` for a cell that must still be absent. A cell that
/// moved in between answers `FactConflict`, and the caller reads again
/// and decides again — a refusal it can act on, rather than a write it
/// never learns it lost. On success the new seq comes back, so a caller
/// holding a cell through several updates never has to re-read to
/// continue.
///
/// Reserved keys are refused here exactly as they are in `put_fact`:
/// this is the same door with an expectation on it, not a wider one.
///
/// ## Examples
///
/// ```gleam
/// // api.put_fact_expecting(runtime, "review/findings", value, expected: None)
/// ```
///
pub fn put_fact_expecting(
  runtime: Runtime,
  key: String,
  value: JsonValue,
  expected expected: Option(Seq),
) -> Result(Seq, ApiError) {
  use <- bool.guard(
    when: reserved_fact_key(key),
    return: Error(ReservedFactKey(key:)),
  )
  commit_fact_expecting(writer_subject(runtime), key, value, expected)
}

// The compare-and-set fact commit both expecting doors share. As with
// `commit_fact`, the reservation check is the caller's, and it is the
// only thing that differs between `put_fact_expecting` and
// `put_reserved_fact_expecting`.
/// Commits a fact with an expectation on its previous sequence number.
fn commit_fact_expecting(
  address: address.Address(writer.Message),
  key: String,
  value: JsonValue,
  expected: Option(Seq),
) -> Result(Seq, ApiError) {
  commit_fact_guarded(address, key, value, [
    tx.Expect(register.FactCustom, key, expected),
  ])
}

// Both capability shapes use this transaction and the same error mapping.
// Address resolution remains inside writer.commit, so a retained fact handle
// never becomes a cached liveness observation or a pinned writer PID.
/// Commits a fact transaction with custom sequence expectations.
fn commit_fact_guarded(
  address: address.Address(writer.Message),
  key: String,
  value: JsonValue,
  expected: List(tx.SeqExpectation),
) -> Result(Seq, ApiError) {
  let plan_tx =
    tx.Tx(
      writes: [
        tx.SetRegister(
          ns: register.FactCustom,
          key:,
          value: register.value(value),
        ),
      ],
      expected:,
    )

  // Commits the fact plan and handles stale expectation conflicts.
  case writer.commit(address, plan_tx) {
    Ok(tx.CommitResult(first_seq:, ..)) -> Ok(first_seq)
    Error(writer.Underlying(tx.StaleExpectation(..))) ->
      Error(FactConflict(key:))
    Error(error) -> Error(commit_failure(error))
  }
}

// The blind last-write-wins fact commit both write paths share; the
// reservation check is the caller's, and it is the only thing that
// differs between them.
/// Commits an unguarded fact write to the writer.
fn commit_fact(
  runtime: Runtime,
  key: String,
  value: JsonValue,
) -> Result(Nil, ApiError) {
  let plan_tx =
    tx.Tx(
      writes: [
        tx.SetRegister(
          ns: register.FactCustom,
          key:,
          value: register.value(value),
        ),
      ],
      expected: [],
    )

  // Commits the unconditioned fact write.
  case writer.commit(writer_subject(runtime), plan_tx) {
    Ok(_) -> Ok(Nil)
    Error(error) -> Error(commit_failure(error))
  }
}

/// Reads one `fact.custom` cell.
///
/// ## Examples
///
/// ```gleam
/// // api.fact(runtime, "review/findings")
/// ```
///
pub fn fact(
  runtime: Runtime,
  key: String,
) -> Result(Option(JsonValue), ApiError) {
  case writer.get_register(writer_subject(runtime), register.FactCustom, key) {
    Error(error) -> Error(read_failure(error))
    Ok(None) -> Ok(None)
    Ok(Some(storage.Register(value:, ..))) -> Ok(Some(value.payload))
  }
}

/// Lists `fact.custom` cells under an optional key prefix, excluding
/// every reserved record (`reserved_fact_key`). Harness code that owns a
/// reserved namespace reads it with `reserved_facts` instead.
///
/// ## Examples
///
/// ```gleam
/// // api.facts(runtime, prefix: Some("review/"))
/// ```
///
pub fn facts(
  runtime: Runtime,
  prefix prefix: Option(String),
) -> Result(List(#(String, JsonValue)), ApiError) {
  use cells <- result.try(
    writer.list_registers(writer_subject(runtime), register.FactCustom, prefix)
    |> result.map_error(fn(error) { read_failure(error) }),
  )
  Ok(
    list.filter_map(cells, fn(pair) {
      let #(key, storage.Register(value:, ..)) = pair
      use <- bool.guard(when: reserved_fact_key(key), return: Error(Nil))
      Ok(#(key, value.payload))
    }),
  )
}

/// The reserved `fact.custom` key prefix the assembled system prompt is
/// pinned under. Nothing in this package writes it — the prompt pack is
/// another package's work — but it is reserved here, and reserved now,
/// because the blackboard tool that could otherwise rewrite the
/// operator's channel ships in the same wave. A reservation that lands
/// after the tool that needs it is not a reservation.
pub const prompt_fact_prefix = "prompt/"

/// The reserved `fact.custom` key prefix a session's own canonical
/// identity lives under — `session/id` and `session/parent`
/// (`protocol-change/008`). Reserved for the same reason as the others:
/// the id is what the event bus keys by and what a forked session records
/// as its parent, so a model-supplied `put_fact` that could rewrite it
/// could re-point a session's whole event stream.
pub const session_fact_prefix = "session/"

/// The reserved `fact.custom` key prefix triggered project rules keep
/// their durable state under: one write-once fired-mark per
/// `{strand, rule}`, and one scan-cursor checkpoint per strand
/// (`client/rules` builds both keys). The rule *text* is never here —
/// rules are operator configuration read from `loom.toml`, and the only
/// thing that has to survive a crash is what already fired.
///
/// `rule/` rather than anything near the model-writable `agent/`, for
/// the reason `lineage/` is not either: a fired-mark a model could write
/// would let it silence a project rule before the scanner ever fires it,
/// and a fired-mark it could *delete* would let it re-arm one into an
/// injection loop. Neither is reachable — `put_fact` refuses the prefix
/// and `facts` hides it — so the mark means what the scanner wrote.
pub const rule_fact_prefix = "rule/"

/// The reserved `fact.custom` key prefix scheduled heartbeats keep their
/// durable state under. Two corners of it, disjoint by a second path
/// segment (`client/schedule` builds both keys): `schedule/fired/…`, one
/// write-once fired-mark per `{strand, schedule, occurrence}`, which is
/// the only thing an operator's `[[schedule]]` needs to survive a crash
/// or a restart; and `schedule/config/…`, one cell per schedule the
/// model created for itself through the tool seam, claimed on its
/// absence and deleted outright when it is cancelled. An operator's
/// schedules are never
/// stored — they are read from `loom.toml` at boot, exactly as rules
/// are.
///
/// Disjoint from `rule_fact_prefix` on purpose, per the same reasoning
/// that keeps `lineage/` two letters from the model-writable `agent/`
/// rather than folded into an existing prefix: a namespace holding a
/// security-relevant write-once mark earns its own corner rather than
/// sharing one with a mechanically similar but distinct feature, so
/// neither can be mistaken for the other's key shape. What a forged write
/// here would let a model do is the same shape of harm `rule/` guards
/// against: mark an occurrence as already fired so a heartbeat the
/// operator configured never fires (and, for a `wake = true` schedule,
/// never wakes the strand it was meant to check on).
pub const schedule_fact_prefix = "schedule/"

/// The reserved `fact.custom` key prefix an installed extension's durable
/// memory lives under: one latest-wins cell per `ext/<extension>/<key>`,
/// written and read through the `ext.remember` and `ext.recall` arms of
/// the extension seam (`client/extension/memory`).
///
/// The whole prefix is reserved rather than one corner of it, and the
/// extension's own name is the second segment, so the seam — which binds
/// that segment from the install record and never from the request — is
/// the only thing that can say which subtree a call touches. Two
/// properties follow, and neither survives leaving the namespace
/// model-writable. A model that could `put_fact` here could **forge** an
/// extension's memory: an extension that remembers "this operator
/// approved the wide policy" and reads it back next turn would read what
/// the model wrote. And a model that could `facts` here could **read**
/// one: an extension's memory is deliberately never sent to the model
/// unless the extension injects it, which a listing that included these
/// cells would quietly undo.
///
/// One extension cannot reach another's subtree for the same reason the
/// model cannot reach either: the key a cell is written under is composed
/// on the harness side from the installed record's name.
pub const ext_fact_prefix = "ext/"

/// The reserved `fact.custom` key prefix the serving client keeps the
/// settings a whole session shares under. One cell lives there today,
/// `run_settings_key`.
///
/// Reserved for the sharpest version of the reason the others are: this
/// is not durable state a forged write would *corrupt*, it is the state
/// every admission reads to decide how the run it is admitting behaves.
/// A model that could `put_fact` here would choose its own queue mode
/// and tool-execution mode — turning a `OneAtATime` session into one
/// that consumes its whole queue, or a `Sequential` one into parallel
/// dispatch — for every later run of the session, including the
/// operator's own.
pub const client_fact_prefix = "client/"

/// The one cell under `client_fact_prefix`: the run settings a session
/// shares, holding its queue mode, its tool-execution mode and the
/// origin that last set them.
///
/// It is a constant rather than a literal because the key is the CAS
/// expectation `accept_request` folds into the admission transaction
/// (`run_defaults_cell` reads the same cell to build it). A typo at
/// either site would not fail to compile; it would silently drop the
/// compare-and-set and admit runs against settings nobody checked.
pub const run_settings_key = "client/run_settings"

/// The reserved `fact.custom` key prefix a background job's durable
/// record lives under: one `job/<id>` cell per job the harness started on
/// a model's behalf, holding the job's owner, its spec, its deadline and
/// its lifecycle state (`client/jobstate` builds the key and the
/// payload). The cell is the *only* durable evidence a job exists —
/// nothing in this design survives the VM, so a restart reads this prefix
/// to decide what to reap.
///
/// Reserved for the reason `lineage/` and `rule/` are, arriving through
/// the state machine rather than through an edge: the cell's state field
/// is what a poll renders and what a restart sweep filters on. A model
/// that could `put_fact` here could write its own job terminal — so the
/// sweep skips a process that is still running and the operator's kill
/// path never addresses it — or, in the other direction, hide a running
/// job by rewriting a cell that a poll would otherwise have shown.
pub const job_fact_prefix = "job/"

/// The reserved `fact.custom` key prefix the advisor loop keeps its two
/// cells under: `advisor/feed/cursor`, the newest seq of the primary's
/// branch the reviewer has been shown, and `advisor/guard`, the emission
/// guard's cooldown, duplicate ring and queued nudges
/// (`client/advisor`).
///
/// Reserved so that forging either takes two independent failures rather
/// than one. The cells are already out of a model's reach through the
/// Agency blackboard, which composes every key it writes from `agent/`
/// and the calling strand's own name — but that is one lock, and the
/// cursor is the cell that decides whether a session is reviewed at all.
/// A `put_fact` of a large integer under `advisor/feed/cursor` moves the
/// reviewer past everything the primary will ever append, and the
/// symptom is an advisor that is quiet rather than an error anybody
/// sees. The guard is the same shape from the other side: a rewritten
/// `lastBlockRun` holds the block channel shut for the rest of the
/// session.
pub const advisor_fact_prefix = "advisor/"

/// The reserved `fact.custom` key prefix the goal loop keeps its one
/// cell under: `goal/state`, the session's persistent objective —
/// objective, status, token budget and accounting (protocol 044).
///
/// Reserved because the cell is what decides whether an idle primary
/// is woken again toward the objective, and it carries the budget the
/// loop is bounded by. A forged write of a reset `tokens_used`, or of
/// a `status` the model chose itself, is a model faking its own budget
/// or waking itself in a loop — the same attack the `advisor/`
/// reservation exists to stop.
pub const goal_fact_prefix = "goal/"

/// The reserved `fact.custom` key prefix the block summarizer keeps its
/// cells under: `summary/<entry_id>/<block_index>`, one short label per
/// long reasoning block or delivered advisor message (protocol 050).
///
/// Reserved because a terminal draws the cell as the summarizer's words
/// about a block, beside the block. A model that could write one would
/// choose how the operator reads its own reasoning at a glance — the
/// collapsed row is all an operator sees until they expand it.
///
/// The cells live outside `client/` on purpose. Every transcript capture
/// copies the whole `client/` prefix, and a capture fails past 1024 cells
/// or 1 MiB, so a cell per long block there would eventually break the
/// session's own captures. A terminal reads these by exact key instead.
pub const summary_fact_prefix = "summary/"

/// The reserved prefix of a delegate session's own records
/// (protocol-change/084). The Agency writes `delegate/ended/{operation}` here
/// when the orchestrator whose child this session serves reports that a run
/// of its parent has ended, and a spawn for that run is refused from then on.
/// It writes `delegate/released` when the parent session itself was deleted,
/// and every spawn is refused from then on. Phase 2 adds two more corners under
/// the same prefix: `delegate/outbox/{kind}/{key}`, the messages a child owes
/// the parent's orchestrator and the progress cursor beside them, and
/// `delegate/receipt/{message id}`, the record that a message from the parent
/// was delivered into a child.
///
/// Reserved because a model that could write one would end a run it does not
/// own, which refuses every later spawn for it, could remove one, which
/// would let a spawn create a child nobody will reap, or could settle an outbox
/// row to hide that its mail was never delivered.
pub const delegate_fact_prefix = "delegate/"

/// The reserved prefix of the stubs a parent session keeps for subagents that run
/// on another orchestrator (protocol-change/084). The Agency writes
/// `remote-child/{call site digest}` before it asks the other orchestrator for a
/// child, and the stub is the pending row that a drainer resends from.
///
/// Reserved because a model that could write one would choose which
/// orchestrator a later retry of its own spawn goes to, or settle a spawn the
/// other orchestrator never answered, and one that could remove a stub would
/// make a live remote child vanish from the fan-out count and the roster.
pub const remote_child_fact_prefix = "remote-child/"

/// The reserved prefix of the receipts a parent session keeps for mail that a
/// child on another orchestrator sent it (protocol-change/084, phase 2). The
/// Agency writes `remote-mail/{message id}` in the same commit that steers the
/// parent strand, or alone when it refuses the message, and a repeat of the
/// message is answered from the cell.
///
/// Reserved because a model that could write one would mark a message it never
/// received as delivered, so the child would never be told otherwise, or could
/// pre-empt a real message id with a refusal, and one that could remove a
/// receipt would let the child's resend steer the parent a second time.
pub const remote_mail_fact_prefix = "remote-mail/"

/// The reserved key prefix under which a parent session keeps the pending
/// escalation of each child on another orchestrator, as
/// `remote-escalation/<orchestrator>/<id there>` (protocol-change/089).
///
/// Reserved because a model that could write one would show its operator a
/// question the child never asked, or clear one the child is waiting on. It is
/// not under `escalation/`, which the session's own tool clearance scans and
/// spends, so a question that belongs to another machine can never be spent here.
pub const remote_escalation_fact_prefix = "remote-escalation/"

/// The reserved prefix of the sends a parent session owes a child on another
/// orchestrator that was unreachable when the model sent them
/// (protocol-change/084, phase 2). The Agency writes
/// `remote-send/{message id}` before the first attempt, and the remote drainer
/// resends from it until the orchestrator answers.
///
/// Reserved because a model that could write one would send text to a child
/// under the parent's name without a tool call, and one that could remove a row
/// would drop a message the model was told was queued.
pub const remote_send_fact_prefix = "remote-send/"

/// The reserved prefix an ask's record lives under, `attention/ask/<id>`
/// (protocol-change/119).
///
/// Reserved because a model that could write one would forge a question a
/// person is about to answer, or rewrite an answer the transcript already
/// holds, and one that could remove a record would drop a question the model
/// was told was recorded.
pub const attention_ask_fact_prefix = "attention/ask/"

/// The reserved prefix a find's record lives under, `attention/find/<id>`
/// (protocol-change/119). Reserved for the reason `attention_ask_fact_prefix`
/// is: a find is shown to a person as the harness's record of what the agent
/// reported, not as text the agent can edit afterwards.
pub const attention_find_fact_prefix = "attention/find/"

/// The reserved prefix a stuck strand's dismissal lives under,
/// `attention/stuck/<strand>` (protocol-change/131). Reserved because a model
/// that could write one would hide its own strand's failure from the person the
/// feed exists to tell, and one that could remove it would raise a failure the
/// owner had already set aside.
pub const attention_stuck_fact_prefix = "attention/stuck/"

/// The reserved prefix of a session's insights, `insight/` (protocol-change/135):
/// the owner's switch and approved recipient (`insight/control`), the facts and
/// claims read out of the session, the brief and the coverage state.
///
/// Reserved because a model that could write one would turn insights on for a
/// session whose owner did not, or name the recipient the session's text is
/// sent to, or put its own words in a brief a person reads as the harness's
/// account of the work, and one that could remove a coverage record would have
/// the records it covers sent to the model again.
pub const insight_fact_prefix = "insight/"

/// Whether a `fact.custom` key falls in a reserved, runtime-owned corner
/// of the namespace. Reserved keys are refused to `put_fact` and hidden
/// from `facts`; harness code reaches them through `put_reserved_fact`
/// and `reserved_facts`.
///
/// The twenty-two corners, and what each would let a forged write do:
/// `escalation/` — manufacture an approval and widen a denied call;
/// `operation-result/` — shadow an operation's terminal result and lie to
/// every waiter; `lineage/` — rewrite a parent edge, which is the single
/// assumption the wait graph's acyclicity rests on; `child-run/` —
/// rewrite a run's stop record or budget on a reusable child strand,
/// erasing a spent deadline or hiding an earlier operation's result;
/// `prompt/` — rewrite the operator's channel; `session/` — re-point
/// identity, and with it every stream keyed by it; `rule/` — mark an
/// operator's project rule as already fired, so it never fires;
/// `schedule/` — mark a scheduled heartbeat's occurrence as already
/// fired, so it never fires either; `ext/` — forge or read an installed
/// extension's durable memory, which is the one durable thing an
/// out-of-tree extension owns; `client/` — rewrite the run settings
/// every admission compares against, and so choose the queue mode and
/// tool-execution mode of every later run of the session; `job/` — mark
/// a background job terminal while its process still runs, so the
/// restart sweep skips it and nothing ever reaps it, or hide a running
/// job from the poll that is the only way a model or an operator learns
/// one exists; `advisor/` — move the advisor's feed cursor past
/// everything the primary will ever append, which silences the session's
/// reviewer without raising anything; `goal/` — fake the goal cell's
/// status or accounting, waking the primary toward an objective the
/// operator retired or spending past the budget the loop is bounded by;
/// `summary/` — write the label a terminal shows in place of a reasoning
/// block, so the operator reads the model's own account of its reasoning
/// as though the harness's summarizer had written it; `delegate/` — mark a
/// run of a remote parent as ended, so every later spawn for it is refused, or
/// remove that mark, so a spawn after the run ended creates a child nobody
/// will reap; `remote-child/` — choose which orchestrator a retried spawn goes
/// to, or remove the stub of a live remote child from the fan-out count;
/// `remote-mail/` — mark mail from a remote child as delivered when it never
/// reached the parent, or erase the receipt that stops a resend steering the
/// parent twice; `remote-send/` — send text to a remote child under the
/// parent's name without a tool call, or drop a send the model was told was
/// queued; `attention/ask/` and `attention/find/` — forge a question or an
/// answer a person is about to act on, or a finding shown as the harness's own
/// record; `attention/stuck/` — dismiss a failure the owner has not seen; and
/// `insight/` — turn insights on, or choose who a session's text is sent to.
///
/// ## Examples
///
/// ```gleam
/// assert api.reserved_fact_key("lineage/sub:1")
/// ```
///
/// ```gleam
/// assert !api.reserved_fact_key("agent/main/finding")
/// ```
///
pub fn reserved_fact_key(key: String) -> Bool {
  string.starts_with(key, client_fact_prefix)
  || string.starts_with(key, escalation.key_prefix)
  || string.starts_with(key, operation.result_fact_prefix)
  || string.starts_with(key, persistent.key_prefix)
  || string.starts_with(key, lineage.key_prefix)
  || string.starts_with(key, child_run.key_prefix)
  || string.starts_with(key, prompt_fact_prefix)
  || string.starts_with(key, session_fact_prefix)
  || string.starts_with(key, rule_fact_prefix)
  || string.starts_with(key, schedule_fact_prefix)
  || string.starts_with(key, ext_fact_prefix)
  || string.starts_with(key, job_fact_prefix)
  || string.starts_with(key, advisor_fact_prefix)
  || string.starts_with(key, goal_fact_prefix)
  || string.starts_with(key, summary_fact_prefix)
  || string.starts_with(key, delegate_fact_prefix)
  || string.starts_with(key, remote_child_fact_prefix)
  || string.starts_with(key, remote_mail_fact_prefix)
  || string.starts_with(key, remote_escalation_fact_prefix)
  || string.starts_with(key, remote_send_fact_prefix)
  || string.starts_with(key, attention_ask_fact_prefix)
  || string.starts_with(key, attention_find_fact_prefix)
  || string.starts_with(key, attention_stuck_fact_prefix)
  || string.starts_with(key, insight_fact_prefix)
  || string.starts_with(key, "evolution/")
}

/// Writes one cell under a reserved prefix — the harness-only companion
/// to `put_fact`, which refuses exactly these keys.
///
/// The two paths are deliberately disjoint rather than one path with a
/// flag: `put_fact` is reachable from a model-supplied key and must never
/// name a reserved cell, while this one is reachable only from harness
/// code that constructs the key itself, and refuses anything *outside*
/// the reserved namespace so it can never be pressed into service as a
/// general write. A caller that wants an ordinary fact wants `put_fact`.
///
/// Like `put_fact` this is a blind last-write-wins overwrite; a caller
/// that needs a compare-and-set (a status transition, a counter) must use
/// the writer directly, as the escalation records do.
///
/// ## Examples
///
/// ```gleam
/// // api.put_reserved_fact(runtime, lineage.register_key(child), payload)
/// ```
///
pub fn put_reserved_fact(
  runtime: Runtime,
  key: String,
  value: JsonValue,
) -> Result(Nil, ApiError) {
  case reserved_fact_key(key) {
    False -> Error(UnreservedFactKey(key:))
    True -> commit_fact(runtime, key, value)
  }
}

/// Writes one reserved `fact.custom` cell only if it is still at the seq
/// the caller read — `put_fact_expecting`'s compare-and-set, on the
/// harness-only side of the reservation.
///
/// `expected` is what `fact_cell` returned, or `None` for a cell that
/// must still be absent. That second form is the one this door exists
/// for. A harness component that mints a durable record under a reserved
/// prefix — a model-created schedule's config cell, say — and must never
/// silently replace one that already exists needs "write only if nobody
/// has" to be one commit rather than a read followed by a blind write:
/// two callers racing through the gap between those two would both see
/// absence and both write, and the second would erase the first without
/// either learning it (issue #162). A cell that moved answers
/// `FactConflict`, exactly as the unreserved door does.
///
/// Unreserved keys are refused, as they are to `put_reserved_fact`: the
/// two write paths stay disjoint so neither can be pressed into service
/// as the other.
///
/// ## Examples
///
/// ```gleam
/// // api.put_reserved_fact_expecting(runtime, config_key, payload,
/// //   expected: None)
/// ```
///
pub fn put_reserved_fact_expecting(
  runtime: Runtime,
  key: String,
  value: JsonValue,
  expected expected: Option(Seq),
) -> Result(Seq, ApiError) {
  put_reserved_fact_expecting_with(fact_handle(runtime), key, value, expected:)
}

/// Conditionally writes a reserved fact through a projected host capability.
///
/// The reserved namespace check, absence expectation, lease fence and stale
/// sequence refusal are shared with the Runtime door. No failed or uncertain
/// commit is retried here.
///
/// ## Examples
///
/// ```gleam
/// // api.put_reserved_fact_expecting_with(facts, key, value, expected: None)
/// ```
@internal
pub fn put_reserved_fact_expecting_with(
  handle: FactHandle,
  key: String,
  value: JsonValue,
  expected expected: Option(Seq),
) -> Result(Seq, ApiError) {
  use <- bool.guard(
    when: !reserved_fact_key(key),
    return: Error(UnreservedFactKey(key:)),
  )
  commit_fact_expecting(handle.writer, key, value, expected)
}

/// Deletes one reserved `fact.custom` cell. Deleting a cell that is
/// already absent succeeds: the caller's intent — that the cell not exist
/// — is met either way, which is also what `core/tx.DeleteRegister`
/// promises.
///
/// The one delete door on the blackboard, and reserved-only on purpose.
/// An unreserved fact is a last-write-wins cell a model owns, and nothing
/// a model can reach should be able to make a record vanish rather than
/// change. A harness component that owns a reserved namespace, by
/// contrast, needs to retire a record without leaving a tombstone that
/// every later scan of the prefix has to read and discard (issue #164).
///
/// ## Examples
///
/// ```gleam
/// // api.delete_reserved_fact(runtime, config_key)
/// ```
///
pub fn delete_reserved_fact(
  runtime: Runtime,
  key: String,
) -> Result(Nil, ApiError) {
  use <- bool.guard(
    when: !reserved_fact_key(key),
    return: Error(UnreservedFactKey(key:)),
  )
  let plan_tx =
    tx.Tx(
      writes: [tx.DeleteRegister(ns: register.FactCustom, key:)],
      expected: [],
    )

  // Commits the reserved fact deletion transaction.
  case writer.commit(writer_subject(runtime), plan_tx) {
    Ok(_) -> Ok(Nil)
    Error(error) -> Error(commit_failure(error))
  }
}

/// Deletes every reserved `fact.custom` cell under one prefix in a single
/// transaction, and answers how many there were.
///
/// `delete_reserved_fact` retires one record; this retires a *set* of
/// them, which is a different operation and not a loop over the first
/// one. A harness component that owns a namespace sometimes has to
/// retire everything a subject wrote there — every fired-mark of a
/// cancelled schedule, every durable trace of a strand whose run has
/// ended — and doing that one commit at a time leaves the set half
/// retired for as long as the loop takes, which is a state no reader of
/// the prefix is written to expect. One `core/tx.Tx` of
/// `DeleteRegister` writes lands all of them or none.
///
/// The count is the answer rather than `Nil` because "how much was
/// there" is the only observation a caller can make afterwards: the
/// cells are gone, so a caller that wants to log or assert what it
/// retired has nothing left to count. Zero is an ordinary answer and
/// commits nothing at all.
///
/// The prefix must itself be reserved, exactly as `reserved_facts`
/// requires, so this can never be pressed into service as a bulk delete
/// over the model-writable blackboard — where a delete door does not
/// exist at all, and deliberately (see `delete_reserved_fact`).
///
/// **A prefix is a path, and the caller owns that discipline.** This
/// door deletes what the store matches, so a prefix that stops mid-
/// segment reaches a differently-named neighbour: `schedule/fired/main`
/// would take `mainly`'s marks too. Callers here pass prefixes ending in
/// the separator (`client/schedule.strand_prefixes` is the worked
/// example) rather than relying on a check this door cannot make, since
/// only the namespace's owner knows where its segments end.
///
/// ## Examples
///
/// ```gleam
/// // api.delete_reserved_prefix(runtime, prefix: "schedule/fired/main/hb/")
/// // -> Ok(3)
/// ```
///
pub fn delete_reserved_prefix(
  runtime: Runtime,
  prefix prefix: String,
) -> Result(Int, ApiError) {
  use cells <- result.try(reserved_facts(runtime, prefix:))

  // Nothing there is success, and committing an empty transaction to
  // say so would journal a row for a decision that changed nothing.
  use <- bool.guard(when: cells == [], return: Ok(0))
  let writes =
    list.map(cells, fn(pair) {
      let #(key, _value) = pair
      tx.DeleteRegister(ns: register.FactCustom, key:)
    })

  // Commits the batch deletion of reserved facts under the prefix.
  case writer.commit(writer_subject(runtime), tx.Tx(writes:, expected: [])) {
    Ok(_result) -> Ok(list.length(cells))
    Error(error) -> Error(commit_failure(error))
  }
}

/// One edit in a guarded reserved-fact transaction: replace a cell with the
/// value a harness component built from what it read, or remove a cell it
/// read.
///
/// Both forms carry the sequence their caller observed, so the transaction
/// that applies them proves nothing moved between the read and the write.
pub type ReservedFactEdit {
  /// Replace one reserved cell, guarded by `change.expected`.
  ReservedFactSet(change: ReservedFactChange)

  /// Remove one reserved cell that was observed at `expected`.
  ReservedFactRemove(key: String, expected: Seq)
}

/// Applies several reserved-fact edits in one transaction, each guarded by
/// the sequence its caller observed.
///
/// This is the door for a harness component that retires part of what it
/// remembered: the replacement of one cell and the removal of others land
/// together or not at all, and a cell that moved after it was read loses the
/// whole transaction as `RaceLost` rather than being overwritten. Nothing is
/// retried: the caller's read was a question put to a person, and a changed
/// answer needs a new question. Every key must be reserved, as for
/// `put_reserved_fact`, so this is never a general write.
///
/// ## Examples
///
/// ```gleam
/// // api.edit_reserved_facts(runtime, [ReservedFactSet(change)])
/// ```
///
pub fn edit_reserved_facts(
  runtime: Runtime,
  edits: List(ReservedFactEdit),
) -> Result(Nil, ApiError) {
  let keys =
    list.map(edits, fn(edit) {
      case edit {
        ReservedFactSet(change:) -> change.key
        ReservedFactRemove(key:, ..) -> key
      }
    })
  use <- bool.guard(edits == [], Ok(Nil))
  use <- bool.lazy_guard(
    list.any(keys, fn(key) { !reserved_fact_key(key) }),
    fn() { Error(UnreservedFactKey(key: string.join(keys, ","))) },
  )
  let plan_tx =
    tx.Tx(
      writes: list.map(edits, fn(edit) {
        case edit {
          ReservedFactSet(change:) ->
            tx.SetRegister(
              register.FactCustom,
              change.key,
              register.value(change.value),
            )
          ReservedFactRemove(key:, ..) ->
            tx.DeleteRegister(ns: register.FactCustom, key:)
        }
      }),
      expected: list.map(edits, fn(edit) {
        case edit {
          ReservedFactSet(change:) ->
            tx.Expect(register.FactCustom, change.key, change.expected)
          ReservedFactRemove(key:, expected:) ->
            tx.Expect(register.FactCustom, key, Some(expected))
        }
      }),
    )

  // Commits the batch edits of reserved facts with sequence expectations.
  case writer.commit(writer_subject(runtime), plan_tx) {
    Ok(_) -> Ok(Nil)
    Error(writer.Underlying(tx.StaleExpectation(..))) -> Error(RaceLost)
    Error(error) -> Error(commit_failure(error))
  }
}

/// Lists `fact.custom` cells under one reserved prefix — the harness-only
/// read path for a namespace `facts` filters out.
///
/// Reserving a prefix hides it from `facts` as well as refusing it to
/// `put_fact`, so the ledger a reservation protects would otherwise be
/// unreadable by the very code that owns it. The singular `fact` read
/// never consulted the reservation and still does not; this is its
/// listing counterpart. `prefix` must itself be reserved, so no caller
/// can list the whole namespace through this door.
///
/// ## Examples
///
/// ```gleam
/// // api.reserved_facts(runtime, prefix: lineage.key_prefix)
/// ```
///
pub fn reserved_facts(
  runtime: Runtime,
  prefix prefix: String,
) -> Result(List(#(String, JsonValue)), ApiError) {
  use <- bool.guard(
    when: !reserved_fact_key(prefix),
    return: Error(UnreservedFactKey(key: prefix)),
  )
  use cells <- result.try(
    writer.list_registers(
      writer_subject(runtime),
      register.FactCustom,
      Some(prefix),
    )
    |> result.map_error(fn(error) { read_failure(error) }),
  )
  Ok(
    list.map(cells, fn(pair) {
      let #(key, storage.Register(value:, ..)) = pair
      #(key, value.payload)
    }),
  )
}

/// The addressed strand's current leaf entry, or `None` when it sits at
/// the root of the tree. The fork point `create_strand` needs when a
/// child is to start from the caller's own conversation rather than
/// fresh.
///
/// ## Examples
///
/// ```gleam
/// // api.leaf(runtime) == Ok(option.Some(entry))
/// ```
///
pub fn leaf(runtime: Runtime) -> Result(Option(EntryId), ApiError) {
  read_leaf(runtime)
  |> result.map(fn(cell) { cell.1 })
}

// --- durable escalations (design §5.3) --------------------------------------

/// Records a raised escalation durably (status pending), attributed to
/// the exact call the denial was raised for. The denial is the broker's
/// structured denial as JSON — reason, source, and the wanted policy
/// diff — and `scope` is the call identity (`{operation, strand, step,
/// source index, call id}`) an approval will be spent on: the driver's
/// clearance path loads a grant only for the clearance whose coordinates
/// match, so approving this escalation can never widen any other call.
/// The record must be durable before the denial is surfaced for
/// decision; the gateway (WP-L) drives approve/deny.
///
/// The record names no *action*, so nothing inherits its approval on a
/// later claim and `client/escalate` will not spend it: a caller that
/// means "one re-execution of this exact call" wants `claim_escalation`,
/// which carries what the call would run. This door stays for hosts that
/// re-execute the denied action themselves, having never left it.
///
/// ## Examples
///
/// ```gleam
/// // api.raise_escalation_for(runtime, "esc-1", denial_json, scope)
/// ```
///
pub fn raise_escalation_for(
  runtime: Runtime,
  id: String,
  denial: JsonValue,
  scope scope: escalation.CallScope,
) -> Result(Nil, ApiError) {
  let #(now, _) = mint_context(runtime)
  commit_raised(
    runtime,
    id,
    escalation.raised(id, denial, action: None, scope: Some(scope), at: now),
  )
}

/// Records a raised escalation *and* attaches this call's claim to it —
/// the door the parking path (`client/escalate`) raises through.
///
/// The difference from `raise_escalation_for` is what happens when the
/// record is already there, which under a deterministic record id is the
/// ordinary case rather than the exception. `raise_escalation_for` is
/// write-once and answers `EscalationExists`; this one takes the claim
/// over under a CAS, so the record follows the live call:
///
/// - a **pending** record moves its scope and refreshes its stored
///   denial, action and preview — one row and one prompt for a want
///   however many times it is asked, showing what the call in hand wants
///   and what it would run;
/// - an **approved** record whose bound action is the claimant's moves
///   its scope and keeps its grants, which is what makes an approval
///   spendable at all: a model that read an in-band refusal retries
///   under a call id the provider minted after the human decided, and a
///   scope frozen to the first attempt names a call that will never come
///   back;
/// - an **approved** record bound to a *different* action re-opens as a
///   fresh pending question with no grants (#65). One record is one
///   want, and a want is not an action: the same strand, tool and policy
///   diff digest identically whatever command is behind them, so
///   inheriting on the id alone would spend a human's yes about one
///   command on another. Design §5.3 grants one re-execution of the
///   *denied action*;
/// - a **rejected** or **consumed** record re-opens as pending with no
///   grants — a new question, needing a new answer, so one approval is
///   still worth exactly one widened execution and one denial is a
///   decision about one call rather than a verdict the session cannot
///   revisit.
///
/// Every re-opening costs a human an answer, so `max_asks` bounds how
/// many questions one row may ever put. Past it the claim comes back
/// `Exhausted` with nothing written and the record left terminal, and
/// the caller settles in band — which is what the model would have seen
/// anyway.
///
/// What the claim never does is widen the record: the id is a digest of
/// `{strand, tool, wanted diff}`, so only a call wanting the same thing
/// on the same strand through the same tool can ever reach it; the
/// action must match on top of that for an approval to be inherited; and
/// the grants a claimant spends are the ones the human chose, not its
/// own. The action itself is opaque here — the runtime stores and
/// compares the string the client computed, never a tool's arguments.
///
/// ## Examples
///
/// ```gleam
/// // api.claim_escalation(rt, "esc-1", denial, action, scope, max_asks: 3)
/// ```
///
pub fn claim_escalation(
  runtime: Runtime,
  id: String,
  denial: JsonValue,
  action action: escalation.Action,
  scope scope: escalation.CallScope,
  max_asks max_asks: Int,
) -> Result(escalation.Claim, ApiError) {
  let key = escalation.register_key(id)
  retry_admission(4, fn() {
    use <- attempt
    use found <- result.try(read_escalation_cell(runtime, id))

    // The time is read on each attempt, so a retried claim stamps its own
    // commit and not the first try's.
    let #(now, _) = mint_context(runtime)

    // Computes expected sequence and claim update based on existing record.
    let #(expected, claim) = case found {
      None -> #(
        None,
        escalation.Claimed(escalation.raised(
          id,
          denial,
          action: Some(action),
          scope: Some(scope),
          at: now,
        )),
      )
      Some(#(seq, record)) -> #(
        Some(seq),
        escalation.claimed(record, denial, action, scope, max_asks:, at: now),
      )
    }

    // Commits the updated claim or returns without writing if exhausted.
    case claim {
      // Nothing to commit: the row keeps the state it is in, and the
      // absence of a write is the whole of the refusal.
      escalation.Exhausted(_record) -> Ok(Done(Ok(claim)))
      escalation.Claimed(next) -> {
        let plan_tx =
          tx.Tx(
            writes: [
              tx.SetRegister(
                ns: register.FactCustom,
                key:,
                value: register.value(escalation.encode(next)),
              ),
            ],
            expected: [tx.Expect(ns: register.FactCustom, key:, seq: expected)],
          )
        commit_or_retry(
          writer.commit(writer_subject(runtime), plan_tx),
          on_ok: claim,
        )
      }
    }
  })
}

/// Whether the session holds fewer than `cap` durable escalation
/// records — asked of the register keys, decoding none of them, and
/// answered without counting past the bound.
///
/// The bounded question behind a bounded escalation set: a raiser asks
/// it before filing a record it has not filed before, so the set a tool
/// clearance and a gateway pull each scan cannot grow to the patience of
/// whoever is provoking the refusals. A *count* would be the wrong
/// question — it walks every key to answer a comparison that needs only
/// the first `cap` of them.
///
/// ## Examples
///
/// ```gleam
/// // api.escalations_below(runtime, 256) == Ok(True)
/// ```
///
pub fn escalations_below(runtime: Runtime, cap: Int) -> Result(Bool, ApiError) {
  writer.list_registers(
    writer_subject(runtime),
    register.FactCustom,
    Some(escalation.key_prefix),
  )
  |> result.map(fn(cells) { cap > 0 && list.drop(cells, cap - 1) == [] })
  |> result.map_error(fn(error) { read_failure(error) })
}

/// Records a raised escalation with no call attribution. Deliberately
/// narrow: an unscoped approval is *never* loaded by any tool clearance
/// — nothing in the session widens from it silently — and can only be
/// spent through an explicit `consume_escalation` by a host that
/// re-executes the denied action itself. Prefer `raise_escalation_for`
/// whenever the denied call's coordinates are known.
///
/// ## Examples
///
/// ```gleam
/// // api.raise_escalation(runtime, "esc-1", denial_json)
/// ```
///
pub fn raise_escalation(
  runtime: Runtime,
  id: String,
  denial: JsonValue,
) -> Result(Nil, ApiError) {
  let #(now, _) = mint_context(runtime)
  commit_raised(
    runtime,
    id,
    escalation.raised(id, denial, action: None, scope: None, at: now),
  )
}

/// Commits a newly raised escalation record with an absence expectation.
fn commit_raised(
  runtime: Runtime,
  id: String,
  record: Escalation,
) -> Result(Nil, ApiError) {
  let key = escalation.register_key(id)
  let plan_tx =
    tx.Tx(
      writes: [
        tx.SetRegister(
          ns: register.FactCustom,
          key:,
          value: register.value(escalation.encode(record)),
        ),
      ],
      expected: [tx.Expect(ns: register.FactCustom, key:, seq: None)],
    )

  // Commits the new escalation record.
  case writer.commit(writer_subject(runtime), plan_tx) {
    Ok(_) -> Ok(Nil)
    Error(writer.Underlying(tx.StaleExpectation(..))) ->
      Error(EscalationExists(id:))
    Error(error) -> Error(commit_failure(error))
  }
}

/// Every durable escalation record, in key order.
///
/// ## Examples
///
/// ```gleam
/// // api.escalations(runtime)
/// ```
///
pub fn escalations(runtime: Runtime) -> Result(List(Escalation), ApiError) {
  use cells <- result.try(
    writer.list_registers(
      writer_subject(runtime),
      register.FactCustom,
      Some(escalation.key_prefix),
    )
    |> result.map_error(fn(error) { read_failure(error) }),
  )
  list.try_map(cells, fn(pair) {
    let #(_key, storage.Register(value:, ..)) = pair
    escalation.decode(value.payload)
    |> result.map_error(fn(report) { ReadFailed(reason: report.boundary) })
  })
}

/// One durable escalation record by id.
///
/// The bounded point lookup the parking path polls on: a park re-reads
/// exactly the record it raised, once per slice, rather than listing and
/// decoding the whole reserved prefix to find it.
///
/// ## Examples
///
/// ```gleam
/// // api.escalation(runtime, "esc-1")
/// ```
///
pub fn escalation(
  runtime: Runtime,
  id: String,
) -> Result(Escalation, ApiError) {
  read_escalation(runtime, id)
  |> result.map(fn(found) { found.1 })
}

/// One durable escalation record with the seq of the write that put it
/// there — the read half of a compare-and-set, exactly as `fact_cell`
/// is for the blackboard.
///
/// A caller that *decides something* from a record it read must consume
/// at the seq it read, or its decision is about a record that may have
/// moved. That is the whole of #68: the parking path checks the scope
/// and the bound action against the record in hand, so a claim landing
/// between that check and the consume has to lose the commit rather than
/// pass unseen.
///
/// ## Examples
///
/// ```gleam
/// // api.escalation_cell(runtime, "esc-1")
/// ```
///
pub fn escalation_cell(
  runtime: Runtime,
  id: String,
) -> Result(EscalationCell, ApiError) {
  read_escalation(runtime, id)
  |> result.map(fn(found) {
    let #(seq, record) = found
    EscalationCell(record:, seq:)
  })
}

/// Approves a pending escalation with exactly these grants (a subset of
/// the denial's wanted diff — validated by the broker layer that raised
/// it). The clearance of the exact call the escalation was raised for —
/// and only that call — consumes the approval and carries the grants
/// into the re-execution (`ClearanceQuery.grants` → tool `Ctx.grants`):
/// one re-execution per approval, consumed by CAS *before* the grants
/// are used, so a lost race or a crash spends the approval without a
/// widened execution, never the reverse.
///
/// The decision is **single-shot**, exactly as the attributed door
/// `approve_escalation_at` is: this reads the record once and commits at
/// the seq it read, so a `claim_escalation` that moved the record in
/// between answers `RaceLost` rather than being retried. That is the
/// contract rather than a limitation — a retry would reread the record
/// and approve whatever question is standing there now, which is how one
/// human answer comes to approve a different question. A caller holding a
/// human's answer to a question that has moved on owes them a fresh
/// look, not another attempt.
///
/// ## Examples
///
/// ```gleam
/// // api.approve_escalation(runtime, "esc-1", grants)
/// ```
///
pub fn approve_escalation(
  runtime: Runtime,
  id: String,
  grants: List(JsonValue),
) -> Result(Nil, ApiError) {
  use cell <- result.try(escalation_cell(runtime, id))
  approve_escalation_at(runtime, cell, grants, None)
  |> result.replace(Nil)
}

/// Rejects a pending escalation. No re-execution will run under its
/// wanted grants.
///
/// Single-shot on the same terms as `approve_escalation`: the rejection
/// commits at the seq this call read, and a record a later claimant
/// moved in between answers `RaceLost` instead of being retried. A
/// refusal aimed at one question must not land on the next one.
///
/// ## Examples
///
/// ```gleam
/// // api.deny_escalation(runtime, "esc-1")
/// ```
///
pub fn deny_escalation(runtime: Runtime, id: String) -> Result(Nil, ApiError) {
  use cell <- result.try(escalation_cell(runtime, id))
  deny_escalation_at(runtime, cell, None)
  |> result.replace(Nil)
}

/// Approves exactly the pending question the caller observed, once.
///
/// The supplied origin is resolved by the authenticated host, never by model
/// arguments. A stale cell returns `RaceLost`; it cannot approve a reopened
/// question by rereading and retrying the same human answer.
///
/// ## Examples
///
/// ```gleam
/// // api.approve_escalation_at(runtime, cell, grants, Some(author))
/// ```
pub fn approve_escalation_at(
  runtime: Runtime,
  cell: EscalationCell,
  grants: List(JsonValue),
  origin: Option(Origin),
) -> Result(Escalation, ApiError) {
  decide_escalation_at(
    runtime,
    cell,
    escalation.Approved,
    escalation.approve(cell.record, grants, origin),
  )
}

/// Approves the captured request and updates a reserved fact atomically.
///
/// Both observed sequences are checked by the same writer transaction. A
/// competing answer or fact update writes neither value and returns RaceLost.
/// The harness validates the meaning of the opaque fact and approved grants.
///
/// ## Examples
///
/// ```gleam
/// // api.approve_escalation_with_fact_at(runtime, cell, grants, origin, change)
/// ```
pub fn approve_escalation_with_fact_at(
  runtime: Runtime,
  cell: EscalationCell,
  grants: List(JsonValue),
  origin: Option(Origin),
  change: ReservedFactChange,
) -> Result(Escalation, ApiError) {
  use <- bool.guard(
    !reserved_fact_key(change.key),
    Error(UnreservedFactKey(change.key)),
  )
  use <- bool.guard(
    change.key == escalation.register_key(cell.record.id),
    Error(FactConflict(change.key)),
  )
  decide_escalation_with_fact_at(
    runtime,
    cell,
    escalation.Approved,
    escalation.approve(cell.record, grants, origin),
    Some(change),
  )
}

/// Rejects exactly the pending question the caller observed, once.
///
/// A presentation layer may reread after a conflict to show the winning record,
/// but that read never becomes another decision attempt or an invented author.
///
/// ## Examples
///
/// ```gleam
/// // api.deny_escalation_at(runtime, cell, Some(author))
/// ```
pub fn deny_escalation_at(
  runtime: Runtime,
  cell: EscalationCell,
  origin: Option(Origin),
) -> Result(Escalation, ApiError) {
  decide_escalation_at(
    runtime,
    cell,
    escalation.Rejected,
    escalation.reject(cell.record, origin),
  )
}

// The one commit both decision doors are built on: a status transition
// checked against the status the caller read, then a CAS at that read's
// seq. There is no retry ladder here on purpose — see
// `approve_escalation_at` for why rereading a moved record would let one
// human answer decide a question they were never shown.
/// Applies an escalation status transition guarded by CAS.
fn decide_escalation_at(
  runtime: Runtime,
  cell: EscalationCell,
  to: escalation.Status,
  next: Escalation,
) -> Result(Escalation, ApiError) {
  decide_escalation_with_fact_at(runtime, cell, to, next, None)
}

// The optional fact shares the decision's commit and both compare-and-set
// guards. There is no intermediate state for a restarted runtime to repair.
/// Commits an escalation decision optionally accompanied by a reserved fact update.
fn decide_escalation_with_fact_at(
  runtime: Runtime,
  cell: EscalationCell,
  to: escalation.Status,
  next: Escalation,
  change: Option(ReservedFactChange),
) -> Result(Escalation, ApiError) {
  let record = cell.record
  use <- bool.guard(
    when: !escalation.may_become(record.status, to),
    return: Error(EscalationWrongStatus(id: record.id, status: record.status)),
  )
  let key = escalation.register_key(record.id)
  let plan =
    tx.Tx(
      writes: [
        tx.SetRegister(
          register.FactCustom,
          key,
          register.value(escalation.encode(next)),
        ),
      ],
      expected: [tx.Expect(register.FactCustom, key, Some(cell.seq))],
    )

  // Augments the transaction plan with the reserved fact change when provided.
  let plan = case change {
    None -> plan
    Some(change) ->
      tx.Tx(
        writes: [
          tx.SetRegister(
            register.FactCustom,
            change.key,
            register.value(change.value),
          ),
          ..plan.writes
        ],
        expected: [
          tx.Expect(register.FactCustom, change.key, change.expected),
          ..plan.expected
        ],
      )
  }

  // This sequence is the question the human answered, not a retry hint.
  case writer.commit(writer_subject(runtime), plan) {
    Ok(_) -> Ok(next)
    Error(writer.Underlying(tx.StaleExpectation(..))) -> Error(RaceLost)
    Error(error) -> Error(commit_failure(error))
  }
}

/// Explicitly consumes an approved escalation, returning its grants —
/// for callers that re-execute outside the strand's own clearance path
/// (and the only way an *unscoped* approval can ever be spent). The
/// ordinary path is implicit: the driver consumes a scoped approval at
/// the clearance of exactly the call it was raised for, before the
/// grants are used.
///
/// This door reads the record fresh and consumes whatever it finds
/// approved, which is right for a host that holds no earlier read to
/// guard: there is no seq it could assert. A caller that decided
/// *anything* from a record it read — that its scope names this call,
/// that its action is the one in hand — must consume through
/// `consume_escalation_at` instead, so a claim landing in between loses
/// the commit rather than passing unseen.
///
/// ## Examples
///
/// ```gleam
/// // api.consume_escalation(runtime, "esc-1")
/// ```
///
pub fn consume_escalation(
  runtime: Runtime,
  id: String,
) -> Result(List(JsonValue), ApiError) {
  use record <- result.try(decide_escalation_value(
    runtime,
    id,
    escalation.Consumed,
    escalation.consume,
  ))
  Ok(record.grants)
}

/// Consumes exactly the approved escalation the caller read, CAS-guarded
/// by the seq it read it at, returning its grants (#68).
///
/// `escalate.spend` checks a record's scope and its bound action before
/// it commits, and those checks are statements about the record in the
/// cell — so the commit has to be one too. A record that moved in
/// between answers `EscalationWrongStatus` or loses the seq race and
/// finishes as `RaceLost`; either way the caller settles the call in
/// band rather than running under grants a check no longer covers. It is
/// the shape `strand_runtime.consume_escalations` has always had at the
/// driver's own clearance.
///
/// ## Examples
///
/// ```gleam
/// // api.consume_escalation_at(runtime, cell)
/// ```
///
pub fn consume_escalation_at(
  runtime: Runtime,
  cell: EscalationCell,
) -> Result(List(JsonValue), ApiError) {
  let EscalationCell(record:, seq:) = cell
  let id = record.id
  use <- bool.guard(
    when: !escalation.may_become(record.status, escalation.Consumed),
    return: Error(EscalationWrongStatus(id:, status: record.status)),
  )
  let key = escalation.register_key(id)
  let consumed = escalation.consume(record)
  let plan_tx =
    tx.Tx(
      writes: [
        tx.SetRegister(
          ns: register.FactCustom,
          key:,
          value: register.value(escalation.encode(consumed)),
        ),
      ],
      expected: [tx.Expect(ns: register.FactCustom, key:, seq: Some(seq))],
    )

  // Commits the consumption of the approved escalation record.
  case writer.commit(writer_subject(runtime), plan_tx) {
    Ok(_) -> Ok(consumed.grants)

    // The record moved under the decision that named it. Not a retry:
    // re-reading would consume a record the caller never checked.
    Error(writer.Underlying(tx.StaleExpectation(..))) -> Error(RaceLost)
    Error(error) -> Error(commit_failure(error))
  }
}

/// Decides an escalation by applying a mutation function under a retry loop.
fn decide_escalation_value(
  runtime: Runtime,
  id: String,
  to: escalation.Status,
  change: fn(Escalation) -> Escalation,
) -> Result(Escalation, ApiError) {
  retry_admission(4, fn() {
    use <- attempt
    use #(seq, record) <- result.try(read_escalation(runtime, id))
    use <- bool.guard(
      when: !escalation.may_become(record.status, to),
      return: Ok(Done(Error(EscalationWrongStatus(id:, status: record.status)))),
    )
    let key = escalation.register_key(id)
    let next = change(record)
    let plan_tx =
      tx.Tx(
        writes: [
          tx.SetRegister(
            ns: register.FactCustom,
            key:,
            value: register.value(escalation.encode(next)),
          ),
        ],
        expected: [tx.Expect(ns: register.FactCustom, key:, seq: Some(seq))],
      )
    commit_or_retry(
      writer.commit(writer_subject(runtime), plan_tx),
      on_ok: next,
    )
  })
}

/// Reads an escalation record or returns an EscalationNotFound error.
fn read_escalation(
  runtime: Runtime,
  id: String,
) -> Result(#(Seq, Escalation), ApiError) {
  use found <- result.try(read_escalation_cell(runtime, id))
  option.to_result(found, EscalationNotFound(id:))
}

// The same read for the one caller that treats "no record yet" as a
// state rather than a fault: a claim writes the record when it is
// absent and takes it over when it is not.
/// Reads an escalation record with its sequence number from storage.
fn read_escalation_cell(
  runtime: Runtime,
  id: String,
) -> Result(Option(#(Seq, Escalation)), ApiError) {
  let key = escalation.register_key(id)

  // Looks up the escalation register from custom facts.
  case writer.get_register(writer_subject(runtime), register.FactCustom, key) {
    Error(error) -> Error(read_failure(error))
    Ok(None) -> Ok(None)
    Ok(Some(storage.Register(value:, seq:))) ->
      case escalation.decode(value.payload) {
        Ok(record) -> Ok(Some(#(seq, record)))
        Error(report) -> Error(ReadFailed(reason: report.boundary))
      }
  }
}

// --- admission plumbing ---------------------------------------------------

// One admission attempt either finishes or asks for a reload-and-retry
// (a lost seq race against the strand's own commits).
type Attempt(value) {
  Done(Result(value, ApiError))
  Retry
}

// Availability permits a later retry because no request was sent. A lost
// lease instead means another writer owns this session, so the remedy is to
// reopen (or stop), never to reload and retry. Other failures stay an
// undifferentiated `CommitFailed` on purpose — a caller
// that cannot act differently on a full disk than on a corrupt page
// gains nothing from being told which it was, and the reason string is
// there for the human.
/// Maps a writer commit error into a public ApiError variant.
fn commit_failure(error: writer.Failure(CommitError)) -> ApiError {
  case error {
    writer.Unavailable -> RuntimeUnavailable
    writer.Underlying(tx.LeaseLost(held_by:)) -> SessionStolen(held_by:)
    writer.Underlying(error) -> CommitFailed(error:)
  }
}

/// Retries an admission attempt up to the given limit against sequence race failures.
fn retry_admission(
  attempts: Int,
  attempt: fn() -> Attempt(value),
) -> Result(value, ApiError) {
  use <- bool.guard(when: attempts <= 0, return: Error(RaceLost))

  // Runs the attempt and decides whether to return outcome or retry.
  case attempt() {
    Done(outcome) -> outcome
    Retry -> retry_admission(attempts - 1, attempt)
  }
}

// Adapts a `Result`-chained attempt body: an early `ApiError` finishes
// the attempt.
fn attempt(body: fn() -> Result(Attempt(value), ApiError)) -> Attempt(value) {
  case body() {
    Ok(outcome) -> outcome
    Error(error) -> Done(Error(error))
  }
}

// Binds a step whose failure is a domain rejection rather than an
// admission fault: renders it as a *finished* attempt instead of
// propagating a bare `Result` error, so the rejection reaches the caller
// as `Done(Error(..))` rather than aborting the ladder. Mirrors
// `machine/planner`'s `or_fault` and `tools/tool`'s `or_outcome` for this
// package's `Attempt`-chained admission bodies.
/// Unwraps a fallible result or returns a rejected admission attempt.
fn or_rejected(
  result: Result(a, e),
  to_reason: fn(e) -> ApiError,
  then: fn(a) -> Result(Attempt(value), ApiError),
) -> Result(Attempt(value), ApiError) {
  case result {
    Ok(value) -> then(value)
    Error(error) -> Ok(Done(Error(to_reason(error))))
  }
}

// Maps a plan's commit outcome onto the admission ladder: success
// finishes the attempt with `on_ok`, a lost seq race
// (`tx.StaleExpectation`) asks `retry_admission` for another attempt, and
// any other refusal — a stolen lease above all — also finishes the
// attempt, because `retry_admission` decrements only on `Retry` and
// spending the ladder's attempts against a fence that refuses all of
// them would report `RaceLost` and name the wrong cause.
/// Translates a commit result into an admission attempt outcome or retry.
fn commit_or_retry(
  result: Result(tx.CommitResult, writer.Failure(CommitError)),
  on_ok on_ok: value,
) -> Result(Attempt(value), ApiError) {
  case result {
    Ok(_) -> Ok(Done(Ok(on_ok)))
    Error(writer.Underlying(tx.StaleExpectation(..))) -> Ok(Retry)
    Error(error) -> Ok(Done(Error(commit_failure(error))))
  }
}

// The admission plan with a `Mark` folded in: one more write and one
// more expectation, committed all-or-none with the admission itself.
// The expectation goes *first* so a storage backend that reports the
// earliest failing expectation names the mark rather than the operation
// state — the two are told apart below, and naming the interesting one
// first costs nothing.
/// Augments a transaction plan with an optional write mark and expectations.
fn marked(plan: tx.Tx, mark: Option(Mark)) -> tx.Tx {
  // Evaluates the mark option to fold into the transaction plan.
  case mark {
    None -> plan
    Some(mark) -> {
      let key = mark.key
      let value = mark.value

      // Extracts guard expectations from guarded mark variant.
      let guards = case mark {
        Mark(..) -> []
        GuardedMark(expected:, ..) -> expected
      }

      tx.Tx(
        writes: list.append(plan.writes, [
          tx.SetRegister(
            ns: register.FactCustom,
            key:,
            value: register.value(value),
          ),
        ]),
        expected: [
          tx.Expect(ns: register.FactCustom, key:, seq: None),
          ..list.append(guards, plan.expected)
        ],
      )
    }
  }
}

// `commit_or_retry`, with one refusal pulled out of the retry ladder: a
// stale expectation on the *mark's* cell is not a race against the
// strand, it is the answer to the question the mark asked. Retrying it
// would spend four attempts reloading operation state that was never
// the problem and then report `RaceLost`, which names the wrong cause —
// the same mistake the lease branch was written to avoid.
/// Commits an admission transaction and inspects mark expectation conflicts.
fn commit_admission(
  result: Result(tx.CommitResult, writer.Failure(CommitError)),
  mark: Option(Mark),
  on_ok on_ok: value,
) -> Result(Attempt(value), ApiError) {
  case conflicted_key(result, mark) {
    Some(key) -> Ok(Done(Error(FactConflict(key:))))
    None -> commit_or_retry(result, on_ok:)
  }
}

// The mark's key, when this commit failed on the mark's own expectation.
/// Identifies if a commit failed due to a mark's sequence expectation.
fn conflicted_key(
  result: Result(tx.CommitResult, writer.Failure(CommitError)),
  mark: Option(Mark),
) -> Option(String) {
  // Inspects the commit failure against mark expectations.
  case result, mark {
    Error(writer.Underlying(tx.StaleExpectation(failed:))), Some(mark) -> {
      // Extracts expected guards from mark.
      let expected = case mark {
        Mark(..) -> []
        GuardedMark(expected:, ..) -> expected
      }

      // Checks if the failed expectation matches mark key or guards.
      case
        list.contains(
          [tx.Expect(register.FactCustom, mark.key, None), ..expected],
          failed,
        )
      {
        True -> Some(mark.key)
        False -> None
      }
    }
    Error(writer.Underlying(tx.StaleExpectation(..))), None
    | Error(writer.Underlying(tx.Corruption(..))), Some(_)
    | Error(writer.Underlying(tx.Corruption(..))), None
    | Error(writer.Underlying(tx.Faulted(..))), Some(_)
    | Error(writer.Underlying(tx.Faulted(..))), None
    | Error(writer.Underlying(tx.LeaseLost(..))), Some(_)
    | Error(writer.Underlying(tx.LeaseLost(..))), None
    | Error(writer.Unavailable), Some(_)
    | Error(writer.Unavailable), None
    | Ok(_), Some(_)
    | Ok(_), None
    -> None
  }
}

// `use`-shaped read helpers that short-circuit an attempt.
/// Reads the current strand state from storage.
fn read_strand_state(
  runtime: Runtime,
) -> Result(#(Int, StrandState), ApiError) {
  read_decoded(
    runtime,
    register.StrandState,
    runtime.strand,
    codec.decode_strand_state,
  )
  |> require("strand.state is missing for strand " <> runtime.strand)
}

// An operation's definition and state, or `None` when either is gone. The
// strand's `current_operation` and these registers are three separate reads,
// and the terminal transaction clears the first and deletes the other two
// together, so a run that finishes between the reads leaves a stale operation
// identity and nothing to read under it. That is a lost race and not a
// corrupt store, which is why a missing register is `None` here.
/// Reads the active operation metadata and state from storage.
fn read_open_operation(
  runtime: Runtime,
  op_id: OpId,
) -> Result(Option(#(Operation, Int, OperationState)), ApiError) {
  use meta <- result.try(read_decoded(
    runtime,
    register.OpMeta,
    ids.op_id_to_string(op_id),
    codec.decode_operation,
  ))
  use state <- result.try(read_decoded(
    runtime,
    register.OpState,
    ids.op_id_to_string(op_id),
    codec.decode_state,
  ))

  // Checks that both operation metadata and state are present.
  case meta, state {
    Some(#(_, op)), Some(#(seq, op_state)) -> Ok(Some(#(op, seq, op_state)))

    // The terminal transaction deletes both registers together and the
    // definition is read first, so a run that ended between the reads is
    // missing both or only the state. A state with no definition cannot come
    // from that race: it is evidence about the store, and is reported as such.
    None, Some(_) ->
      Error(ReadFailed("op.meta is missing for the open operation"))
    Some(_), None | None, None -> Ok(None)
  }
}

// Binds the open operation an admission reads, or asks `retry_admission` for
// another attempt when the run finished between the reads. The next attempt
// reads the strand again and finds a newer operation or none, which the
// caller answers as it always has.
/// Binds the open operation read or retries admission if it recently ended.
fn or_finished(
  read: Result(Option(#(Operation, Int, OperationState)), ApiError),
  then: fn(#(Operation, Int, OperationState)) ->
    Result(Attempt(value), ApiError),
) -> Result(Attempt(value), ApiError) {
  case read {
    Ok(Some(open)) -> then(open)
    Ok(None) -> Ok(Retry)
    Error(error) -> Error(error)
  }
}

/// Unwraps an optional value or returns a ReadFailed error with the given message.
fn require(
  read: Result(Option(value), ApiError),
  missing: String,
) -> Result(value, ApiError) {
  case read {
    Ok(Some(value)) -> Ok(value)
    Ok(None) -> Error(ReadFailed(reason: missing))
    Error(error) -> Error(error)
  }
}

// The strand's leaf with the seq it was read at: `#(None, None)` when
// the register does not exist yet (an unseeded strand cannot accept, but
// the acceptance CAS then expects absence, which is still correct).
/// Reads the strand leaf entry id and sequence number from storage.
fn read_leaf(
  runtime: Runtime,
) -> Result(#(Option(Seq), Option(EntryId)), ApiError) {
  let w = writer_subject(runtime)
  use cell <- result.try(
    writer.get_register(w, register.StrandLeaf, runtime.strand)
    |> result.map_error(fn(error) { read_failure(error) }),
  )

  // Decodes the leaf entry id from the register cell.
  case cell {
    None -> Ok(#(None, None))
    Some(storage.Register(value:, seq:)) ->
      register.read_leaf(value)
      |> result.map(fn(leaf) { #(Some(seq), leaf) })
      |> result.map_error(fn(report) { ReadFailed(reason: report.boundary) })
  }
}

// Only run acceptance consumes captured next-run IDs. Structural requests
// preserve the queue without decoding it.
/// Reads pending queue entries needed for the given accept request kind.
fn read_pending_for(
  runtime: Runtime,
  request: acceptance.AcceptRequest,
  strand_state: StrandState,
) -> Result(dict.Dict(String, operation.PendingEntry), ApiError) {
  // Only run acceptance places the captured next-run payloads.
  case request {
    AcceptRun(..) -> {
      let w = writer_subject(runtime)
      let keys = list.map(strand_state.pending_next_run, ids.entry_id_to_string)
      use cells <- result.try(
        writer.get_registers_batched(w, register.PendingEntry, keys)
        |> result.map_error(read_failure),
      )
      list.try_fold(keys, dict.new(), fn(pending, key) {
        let cell = dict.get(cells, key) |> option.from_result

        // Leave missing IDs to the acceptance machine's corruption check.
        case cell {
          None -> Ok(pending)
          Some(storage.Register(value:, ..)) -> {
            use payload <- result.try(
              codec.decode_pending_entry(value.payload)
              |> result.map_error(fn(report) {
                ReadFailed(reason: report.boundary)
              }),
            )
            Ok(dict.insert(pending, key, payload))
          }
        }
      })
    }
    AcceptCompaction(..) | AcceptNavigation(..) -> Ok(dict.new())
  }
}

/// Reads and decodes a register value from storage.
fn read_decoded(
  runtime: Runtime,
  ns: register.RegisterNs,
  key: String,
  decode: fn(json.JsonValue) -> Result(payload, corruption_report),
) -> Result(Option(#(Int, payload)), ApiError) {
  let w = writer_subject(runtime)
  use cell <- result.try(
    writer.get_register(w, ns, key) |> result.map_error(read_failure),
  )

  // Decodes the register payload when present.
  case cell {
    None -> Ok(None)
    Some(storage.Register(value:, seq:)) ->
      // The message is built only on the decode failure. Concatenating
      // it eagerly would run on every successful register read, and
      // this is the drive loop's read path.
      decode(value.payload)
      |> result.map(fn(payload) { Some(#(seq, payload)) })
      |> result.map_error(fn(_) {
        ReadFailed("a stored register payload failed to decode: " <> key)
      })
  }
}

fn mint_context(runtime: Runtime) -> #(Int, ids.Generator) {
  let #(now, _clock) = clock.read(runtime.effects.clock)
  #(now, ids.generator(clock.fixed(at: now), seed: runtime.effects.entropy()))
}

fn writer_subject(runtime: Runtime) -> address.Address(writer.Message) {
  runtime.tree.writer
}

/// Converts a storage error into a human-readable diagnostic description string.
fn describe_storage(error: storage.StorageError) -> String {
  case error {
    storage.CorruptRow(report:) -> "corrupt row at " <> report.boundary
    storage.UnknownEntry(id:) -> "unknown entry " <> ids.entry_id_to_string(id)
    storage.BackendFault(reason:) -> reason
    storage.RegisterReadLimitExceeded(limit: _) ->
      "register read limit exceeded"
    storage.HandleClosed -> "storage handle closed"
  }
}

fn read_failure(error: writer.Failure(storage.StorageError)) -> ApiError {
  case error {
    writer.Unavailable -> RuntimeUnavailable
    writer.Underlying(error) -> ReadFailed(describe_storage(error))
  }
}

fn describe_writer_read(error: writer.Failure(storage.StorageError)) -> String {
  case error {
    writer.Unavailable -> "the session writer is unavailable"
    writer.Underlying(error) -> describe_storage(error)
  }
}

fn describe_session_error(error: session.SessionError) -> String {
  case error {
    session.StoreFailure(error:) -> describe_storage(error)
    session.SessionCorrupt(report:) -> "corrupt session at " <> report.boundary
  }
}

/// Converts an actor start error into a human-readable diagnostic description string.
fn describe_start_error(error: actor.StartError) -> String {
  case error {
    actor.InitTimeout -> "supervision tree start timed out"
    actor.InitFailed(reason) -> "supervision tree start failed: " <> reason
    actor.InitExited(_) -> "supervision tree initialiser exited"
  }
}

/// Claims a reserved fact only while both its key and an abort fence are absent.
/// Launch and abort race in the writer transaction, never across a read gap.
///
/// ## Examples
///
/// ```gleam
/// // api.claim_reserved_fact(runtime, execution_key, record, unless: abort_key)
/// ```
pub fn claim_reserved_fact(
  runtime: Runtime,
  key: String,
  value: JsonValue,
  unless fence: String,
) -> Result(Seq, ApiError) {
  // Validates that both the target key and fence are reserved keys.
  use Nil <- result.try(
    case reserved_fact_key(key) && reserved_fact_key(fence) {
      True -> Ok(Nil)
      False -> Error(UnreservedFactKey(key))
    },
  )

  commit_fact_guarded(writer_subject(runtime), key, value, [
    tx.Expect(register.FactCustom, key, None),
    tx.Expect(register.FactCustom, fence, None),
  ])
}

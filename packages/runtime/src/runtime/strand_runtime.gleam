//// The strand driver: the actor that interprets the pure machine's
//// actions against the writer and the injected effect seam.
////
//// The loop is the machine's drive contract, verbatim: load registers →
//// build `PlannerInputs` (a fresh id generator every pass) →
//// `next_action` → on `Transition`/`Finish` commit and re-plan; on
//// `Dispatch` commit the intent transaction *then* start the effect,
//// feeding its outcome back as the matching observation; on
//// `AwaitEffect(key)` resolve the key — wait on the live effect, run the
//// named hook, or (for a crash-restored `effect_pending` with no live
//// continuation) report the orphan observation; on `Wait` schedule a
//// retry timer or a poll permit. `StaleExpectation` on commit means
//// reload and re-plan; `Fault` means fault the strand (stop abnormally —
//// the supervisor restarts it, and recovery is the same loop over the
//// restored registers, spec §3.1). `strand.last_result` is never read.
////
//// Live effects run on spawned processes the driver monitors; their
//// outcomes come back as ordinary messages. A tool process that dies without
//// reporting settles as a synthetic tool error. A provider process instead
//// faults the driver: its reaper cancels the published stream owner and the
//// replacement waits for that owner to drain before recovery may dispatch.
//// Converting such a death directly into a retryable provider result would
//// let the current incarnation retry beside cleanup it no longer owns.
//// Every effect process also adopts itself into the incarnation's
//// **reaper**, a weft witnessed run that traps the driver's exit, asks each
//// adopted effect to stop, and does not finish until every one of them has
//// exited. A driver restart therefore cannot leak a live effect into the
//// next incarnation: the exclusivity gate and the replay decision both read
//// the incarnation-local `live` list, and both are sound only because no
//// effect outlives its incarnation.
////
//// Doorbells: `Nudge` triggers a re-plan and its loss is harmless by
//// construction — the periodic `PollTick` (the checkpoint poll) finds
//// queued work anyway, and any commit racing the strand's own commits
//// surfaces as a stale expectation, forcing a reload that sees the new
//// state.
////
//// The poll runs at two periods, and which one the next tick takes is
//// decided by what the drive it follows found. A drive that loaded an
//// open operation re-arms at `poll_interval_ms`, because an open
//// operation is what the poll's short period is for: it is the rate at
//// which a deferred suspension is granted its next permit, and that is
//// the short period's one functional role: a provider request, a tool run
//// and a retry deadline are each answered by their own monitor or their
//// own timer, never by a tick. A drive that found no open
//// operation re-arms at `idle_poll_interval_ms` instead, which is longer
//// than `runtime/residency.hibernate_after_ms`, so the mailbox of a
//// strand nobody is talking to falls quiet for long enough to hibernate
//// and the strand sheds a heap it is only holding because of the last
//// turn. The backstop is kept in both states rather than dropped in one:
//// a doorbell lost against an idle strand still costs latency alone, and
//// the latency it costs is the idle period rather than never.
////
//// A tick parked on a live effect reads the small control registers first.
//// `poll_wait_unchanged` compares the strand and operation sequences, the
//// configuration sequence and the leaf with the last parked pass. A matching
//// frontier with no observation can only keep waiting, so `poll_drive` skips
//// payload reconstruction. Quiet admissions change the control frontier;
//// every doorbell, effect event and recovery still takes the full drive.
//// Only identities and sequences are retained, never a loaded preparation.
////
//// Every drive re-arms, so the period follows the occupancy immediately:
//// a message that opens work on an idle strand arms the short tick as
//// part of handling that message, and the run does not wait out the idle
//// tick it found pending. That matters because a turn is almost always
//// shorter than the idle period, so a strand that had to wait for the
//// pending idle tick before its period could change would run the whole
//// turn without a short tick at all — the short period would be
//// unreachable in ordinary use rather than merely delayed.
////
//// The re-arming is conditional and the tick is stamped, which together
//// keep one live chain. A drive whose occupancy names the period already
//// outstanding arms nothing, so a session whose two periods are equal
//// arms exactly one deadline for its whole life. A drive that wants the
//// other period arms it and stamps the arm with a new generation; the
//// tick it superseded is still pending, because the `Timers` seam
//// arranges a wake and hands back nothing to cancel it with, and it is
//// dropped on arrival for carrying the older number. The cost is one
//// stale wake per period change — two per turn — and what it buys is that
//// the strand never holds two chains, each arming its own successor.
////
//// Provider terminals carry the final assistant message and a separate
//// constant-space request report. `provider_terminal_observation` preserves
//// both across the runtime-to-machine boundary, including failed nested
//// summaries. `settled_observation` converts errors using the final attempt's
//// usage while the independent report remains the ledger authority.
////
//// ## Flow
////
//// `handle` → `drive_loop` → `plan_with` → `commit_then` → `start_effect` → `finish`
////
//// 1. `handle` takes one `Message` off the mailbox; every arm but the
////    recovery barrier and the poll tick reaches the chain through `finish`.
//// 2. `drive` runs the planning loop under a fuel bound, and `drive_loop`
////    reloads the registers with `load`, recording whether work is open.
//// 3. `plan_with` builds `build_inputs` for the pure planner and
////    dispatches on the action it returns. `checkpoint_threshold` reads
////    compaction inputs only on running checkpoints.
//// 4. `commit_then` commits the planned transaction, reloading on a stale
////    expectation, and only then continues the loop.
//// 5. `start_effect` begins a dispatched effect on a monitored process
////    (`spawn_provider_effect` or `spawn_tool`) adopted into the reaper.
//// 6. `await_effect_action` resolves an awaited key through `resolve_key`;
////    `park_retry` schedules the retry timer for a retry wait.
//// 7. `provider_done`, `tool_done` and `effect_exit` turn an effect's
////    outcome into the next observation and re-enter `drive`.
//// 8. `finish` maps the `Outcome` onto `actor.Next` and re-arms the poll
////    through `arm_poll` at the period the drive's occupancy earned.

import core/accounting
import core/clock.{type Clock}
import core/corruption
import core/entry.{type Entry}
import core/ids.{type EntryId, type OpId, type Seq}
import core/json.{type JsonValue}
import core/message.{
  type AgentMessage, type DeferredHandle, type ToolCall, AssistantMessage,
  AssistantToolCall, ToolResultMessage, ToolResultText,
}
import core/register
import core/tx
import core/usage_evidence
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject, type Timer}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/supervision.{type ChildSpecification}
import gleam/result
import gleam/string
import machine/classification
import machine/codec
import machine/operation.{
  type NormalizedRetryPolicy, type Operation, type OperationState,
  type PendingEntry, type ReplayPolicy, type StructuralPreparation,
  type SummaryGeneration, Assistant, AwaitingDeferred, BranchSummaryPreparation,
  CallEffectPending, CallOutcomeReady, Compacting, CompactionIntent,
  CompactionPreparation, CompactionState, DeferredEffectPending,
  DeferredSuspended, Generating, GenerationReady, NavigationIntent,
  NavigationState, OverflowReason, RunIntent, RunState, SummarizedNavigation,
  ThresholdReason, Tools,
}
import machine/planner.{type Observation, type StructuralVerdict, NoObservation}
import machine/queue
import machine/strand.{type StrandConfiguration, type StrandState}
import provider/stream
import runtime/effects.{type Effects}
import runtime/escalation
import runtime/hooks
import runtime/internal/ffi_sup
import runtime/internal/provider_custodian
import runtime/persistent
import runtime/persistent_time
import runtime/projection
import runtime/repeat_guard
import runtime/residency
import runtime/shell_nudge
import runtime/writer
import storage/storage
import telemetry/context
import telemetry/field
import telemetry/log.{type Logger}
import telemetry/owner
import weft
import weft/actor
import weft/registry as address

/// Driver configuration.
///
/// Constructor invariants: `writer` names the session's StorageWriter
/// (a reference address, resolved for each call); `stream_options`
/// is the runtime-owned opaque options bag snapshotted into generation
/// steps; `retry_policy` is the normalized policy snapshotted likewise;
/// `poll_interval_ms` is the checkpoint-poll period while an operation is
/// open (positive); `idle_poll_interval_ms` is the period the poll falls
/// back to once a drive finds no open operation (positive, and longer
/// than `runtime/residency.hibernate_after_ms` if the strand is to
/// hibernate between turns);
/// `claim_reaper` publishes this incarnation's effect reaper and does not
/// return until the ledger has acknowledged older generations as drained;
/// `logger` is injected (§0.2) and need not carry a strand — `start`
/// scopes it to the strand it is starting.
pub type Options {
  Options(
    writer: address.Address(writer.Message),
    strand: String,
    effects: Effects,
    stream_options: JsonValue,
    retry_policy: NormalizedRetryPolicy,
    /// Per-operation budgets for persistent runs.
    persistent_limits: persistent.Limits,
    poll_interval_ms: Int,
    idle_poll_interval_ms: Int,
    claim_reaper: fn(String, Option(Pid)) -> List(Pid),
    logger: Logger,
  )
}

/// Which dispatched effect an outcome belongs to. Tokens are compared
/// structurally against the durable state's reserved identities, so an
/// outcome from a previous incarnation's effect can never be mistaken for
/// a live one.
pub type EffectToken {
  /// A pending assistant generation.
  AssistantEffect(operation: OpId, step_id: String, response_entry: EntryId)

  /// A pending tool execution (or safe replay).
  ToolEffect(
    operation: OpId,
    step_id: String,
    source_index: Int,
    result_entry: EntryId,
  )

  /// A pending deferred fetch.
  PollEffect(
    operation: OpId,
    step_id: String,
    poll: Int,
    response_entry: EntryId,
  )

  /// A pending nested summary request.
  SummaryEffect(operation: OpId, task_id: String, attempt: Int, index: Int)
}

/// Messages understood by the driver. `Nudge` is the public doorbell;
/// the rest are internal wiring exposed only through the api module's
/// functions.
pub opaque type Message {
  /// The guaranteed-first message: block on the reaper's ledger claim
  /// before anything the mailbox holds. Injected by the initialiser via
  /// weft's `continuing`, and constructible nowhere else — the type is
  /// opaque and the resolution subject rides inside the message, so no
  /// later sender can re-open the barrier.
  AwaitPredecessors

  /// Re-plan now. Loss is harmless: the poll tick finds queued work.
  Nudge

  /// The periodic checkpoint poll; also grants one deferred poll permit.
  ///
  /// The generation names the arming this tick belongs to. A strand
  /// re-arms whenever the period it wants changes, which leaves the tick
  /// it superseded still pending; that one arrives carrying an older
  /// generation and is dropped. Dropping the loser rather than cancelling
  /// it is what lets the period change at once through a `Timers` seam
  /// that arranges a wake and hands back nothing to cancel it with.
  PollTick(generation: Int)

  /// A retry wait elapsed.
  RetryDue

  /// Commit the durable abort marker for the open operation, then cancel
  /// live effects and reconcile.
  RequestAbort(operation: OpId)

  /// A provider-shaped effect delivered its terminal event.
  ProviderDone(token: EffectToken, terminal: stream.StreamEvent)

  /// A tool effect settled.
  ToolDone(token: EffectToken, outcome: effects.ToolOutcome)

  /// A recovery effect asked the tool surface what became of an orphaned
  /// call and got `recovery`. `replay` is the policy persisted in the
  /// call's intent, carried here so the driver judges a call that never
  /// started by what the dead incarnation declared.
  ToolRecovered(
    token: EffectToken,
    recovery: effects.Recovery,
    replay: ReplayPolicy,
  )

  /// A monitored effect process exited.
  EffectExit(down: process.Down)
}

/// This incarnation's reaper: a weft witnessed run whose scope is the drain
/// barrier the ledger monitors, and whose ledger every effect adopts itself
/// into at birth. See `start_reaper`.
pub opaque type Reaper {
  Reaper(
    run: weft.Witnessed,
    /// `None` only if the scope died before handing its ledger over; every
    /// adoption is then refused, and the ledger already saw the exit.
    ledger: Option(weft.Ledger),
    /// The driver, whose liveness decides an ownerless publication.
    driver: Pid,
    /// Signals the parked reaper leaf to exit cleanly when the strand goes idle.
    release: Subject(Nil),
  )
}

type ProviderWaitEvent {
  ProviderStream(stream.StreamEvent)
  StopProvider
  ProviderDeadline
  ProviderCancelExpired
}

type Live {
  Live(
    token: EffectToken,
    pid: Pid,
    stop: fn() -> Nil,
    monitor: process.Monitor,
    /// The captured identity of the dispatching intent, for synthetic
    /// failure settlements.
    configuration: StrandConfiguration,
    /// The source tool call, for synthetic tool failure results.
    call: Option(ToolCall),
    /// The one-line code-mode hint this call's settled result carries, or
    /// `""`. Decided at dispatch from the branch's recent messages
    /// (`runtime/shell_nudge`), because whether a run of lookups is a batch
    /// is a fact about the run rather than about one call.
    hint: String,
  )
}

// The default projection depends only on this immutable scan. Keeping its
// result alongside the scan avoids rebuilding context while a live effect
// holds the leaf still; request-local transforms remain outside this cache.
type CachedProjection {
  CachedProjection(scan: projection.Cached, projected: hooks.Projected)
}

type State {
  State(
    // This direct subject is bound to this incarnation's PID. Effects and
    // timers report here so their messages disappear with the process that
    // dispatched them instead of crossing a restart boundary.
    internal: Subject(Message),
    writer: address.Address(writer.Message),
    strand: String,
    effects: Effects,
    clock: Clock,
    stream_options: JsonValue,
    retry_policy: NormalizedRetryPolicy,
    /// Per-operation budgets for persistent runs.
    persistent_limits: persistent.Limits,
    poll_interval_ms: Int,
    idle_poll_interval_ms: Int,
    /// What the most recent completed drive found in durable state, which
    /// is what the next checkpoint poll's period is chosen from. A path
    /// that continues without loading — a superseded settlement, an abort
    /// aimed at an operation that has ended — leaves the last reading
    /// standing, because that reading is still the most recent answer
    /// anybody has.
    occupancy: Occupancy,
    /// This driver's logger, already scoped to the strand. Every log
    /// call narrows *from* this value rather than reading ambient
    /// state, which is what carries `{session, strand, op, step}` into
    /// the effect processes spawned below (see `telemetry/context`).
    logger: Logger,
    /// This incarnation's reaper: every effect process adopts itself into
    /// it at birth, and the moment this driver process dies it asks every
    /// effect to stop and stays alive until they, and every provider owner
    /// they published, are gone. See `start_reaper`.
    claim_reaper: fn(String, Option(Pid)) -> List(Pid),
    reaper: Option(Reaper),
    live: List(Live),
    observations: List(Observation),
    poll_permit: Bool,
    retry_wake: Option(Int),
    planning_window: Option(persistent_time.Window),
    /// The arming the live tick chain belongs to. Only a `PollTick`
    /// carrying this number is this strand's current tick; an older one
    /// is a superseded arm's wake and is dropped.
    poll_generation: Int,
    /// The period of the tick currently outstanding, or `None` between a
    /// tick's arrival and its successor's arming. Holding the period
    /// rather than a plain "armed" answer is what makes re-arming
    /// conditional: a strand whose desired period has not changed leaves
    /// the pending tick alone, so a session configured with one period
    /// for both occupancies arms exactly one deadline for its whole life.
    armed_poll_ms: Option(Int),
    /// Handle for the currently armed poll timer, cancelled when re-arming.
    poll_timer: Option(Timer),
    // The write-once branch and its pure default projection share one leaf
    // key. Polls and threshold/request reads reuse the projected value while
    // that key stays unchanged. A moved leaf still joins new entries or scans
    // again under the existing fork/compaction rule; a fresh incarnation has
    // no cache and reconstructs both from storage.
    projection: Option(CachedProjection),
    /// The grants the most recent tool clearance consumed, held only
    /// between that clearance and the dispatch it authorizes. It is a
    /// one-slot carry rather than durable state because that is exactly
    /// its lifetime: `clear_tool_call` consumes the approvals attributed
    /// to one call, the very next planning pass turns that clearance into
    /// a `ToolRequest` intent, and `start_effect` spends the slot. It is
    /// keyed by the call's coordinates so a slot left behind by a
    /// clearance whose dispatch never happened (a stale commit that
    /// re-plans, a fault) can never widen a *different* call.
    cleared: Option(Cleared),
    /// The small durable frontier at which a live effect last parked. A poll
    /// checks this frontier before reconstructing unchanged sibling payloads.
    poll_wait: Option(PollWait),
  )
}

// A parked pass retains identities and sequences, never its preparation or
// pending payloads. Queue admissions and aborts advance the operation state;
// configuration and leaf changes must also force the ordinary full load.
type PollWait {
  PollWait(
    operation: OpId,
    strand_state_seq: Seq,
    op_state_seq: Seq,
    configuration_seq: Seq,
    leaf: Option(EntryId),
  )
}

// Whether the strand has an operation to make progress on. It is the
// question the checkpoint poll's period is chosen from, and it is a type
// rather than a flag because the two answers name two different jobs for
// the poll, not one condition and its negation.
type Occupancy {
  /// A drive loaded an open operation, so the strand ticks at the poll's
  /// short period. Two things are found at that rate and nothing else is:
  /// a deferred suspension's next permit, and a queue admission committed
  /// onto the open run by a caller that did not ring the doorbell, which
  /// is what `api.steer_marking` is. Every other in-flight step — a
  /// provider request, a tool run, a retry deadline — is answered by its
  /// own monitor or its own timer.
  ///
  /// Reaching this state arms the short tick at once, dropping whichever
  /// tick was pending when the strand was idle. The drive that reached it
  /// has already run, so the period change is for the *next* thing the
  /// strand must find rather than for the work that woke it.
  Occupied

  /// A drive found no open operation. Nothing the strand holds can make
  /// progress until an admission arrives, and every admission rings the
  /// doorbell, so the poll drops to its long period and the mailbox falls
  /// quiet for long enough to hibernate.
  Unoccupied
}

// The carry between one clearance and the dispatch it authorizes: whose
// call it belongs to, and what its consumption won.
type Cleared {
  Cleared(step_id: String, source_index: Int, grants: List(JsonValue))
}

// Everything one planning pass reads: the restored projection of spec
// §3.1, re-read through the writer on every pass so live operation and
// crash recovery are literally the same code.
type Loaded {
  Loaded(
    op: Operation,
    op_state: OperationState,
    op_state_seq: Seq,
    spent: Int,
    strand_state: StrandState,
    strand_state_seq: Seq,
    leaf: Option(EntryId),
    configuration: StrandConfiguration,
    configuration_seq: Seq,
    batch_source: Option(AgentMessage),
    deferred_source: Option(DeferredHandle),
    preparation: Option(StructuralPreparation),
    pending: Dict(String, PendingEntry),
    tool_args_keys: List(String),
    preparation_keys: List(String),
  )
}

type LoadOutcome {
  Idle
  Open(Loaded)
}

// The result of a drive attempt, mapped onto `actor.Next` by the
// handlers.
type Outcome {
  Continue(State)
  Halt(String)
}

/// Starts a strand driver bound to `address`. The initialized actor first
/// waits on the prior-generation drain barrier, then drives immediately, so an
/// open operation restored from storage resumes without external input — crash
/// recovery and cold start are the same path.
///
/// ## Examples
///
/// ```gleam
/// // strand_runtime.start(options, address)
/// ```
///
pub fn start(
  options: Options,
  address: address.Address(Message),
) -> actor.StartResult(Subject(Message)) {
  actor.new_with_initialiser(5000, fn(subject) {
    // Callers resolve the logical address afresh. Callbacks instead capture
    // this incarnation's private endpoint, never the restartable address, so
    // late effects and timer wakes cannot reach a replacement driver.
    let internal = process.new_subject()

    // The barrier acknowledgement gets a subject of its own rather than a
    // Message variant: the one consumer is the guaranteed-first handler
    // below, and a dedicated channel keeps the claim result out of the
    // mailbox the barrier exists to hold back.

    let selector =
      process.new_selector()
      |> process.select(subject)
      |> process.select(internal)
      |> process.select_monitors(EffectExit)
    let logger = log.for_strand(options.logger, options.strand)

    // Every line this incarnation writes is correlated from here on;
    // the driver process itself also stamps the context so an OTP crash
    // report about *this* process is not orphaned. The same call labels the
    // process with its session, strand and role for the ownership inspector.
    log.adopt(logger, owner.StrandDriver)

    // The reaper performs the potentially long predecessor claim after it has
    // handed its command subject back to this initializer. The actor can
    // therefore enter its receive loop without weakening the claim handshake.
    actor.initialised(State(
      internal:,
      writer: options.writer,
      strand: options.strand,
      effects: options.effects,
      clock: options.effects.clock,
      stream_options: options.stream_options,
      retry_policy: options.retry_policy,
      persistent_limits: options.persistent_limits,
      poll_interval_ms: options.poll_interval_ms,
      idle_poll_interval_ms: options.idle_poll_interval_ms,
      // A placeholder the first drive overwrites before anything reads it:
      // every arming site runs after a drive, and every drive sets this
      // from `load`. `Occupied` is the safe direction to be wrong in
      // anyway, since the only way this value could ever be armed on is a
      // path that halts instead of arming.
      occupancy: Occupied,
      logger:,
      claim_reaper: options.claim_reaper,
      reaper: None,
      live: [],
      observations: [],
      poll_wait: None,
      poll_permit: False,
      retry_wake: None,
      planning_window: None,
      poll_generation: 0,
      armed_poll_ms: None,
      poll_timer: None,
      cleared: None,
      projection: None,
    ))
    |> actor.selecting(selector)
    |> actor.returning(subject)
    |> actor.continuing(AwaitPredecessors)
    |> Ok
  })
  |> actor.addressed(address)
  |> actor.on_message(handle)
  // The strand holds the largest `Effects` heap in a session assembly and
  // does no work between turns, so it is the assembly's most valuable
  // hibernation target. It can take the interval because an idle drive
  // re-arms the poll at `idle_poll_interval_ms`, which is longer than the
  // interval: the mailbox of a strand nobody is talking to really is
  // quiet for it.
  |> actor.hibernate_after(residency.hibernate_after_ms)
  |> actor.start
}

/// The driver as a supervision child.
///
/// ## Examples
///
/// ```gleam
/// // supervisor.add(builder, strand_runtime.supervised(options, address))
/// ```
///
pub fn supervised(
  options: Options,
  address: address.Address(Message),
) -> ChildSpecification(Subject(Message)) {
  supervision.worker(fn() { start(options, address) })
}

/// Rings the strand's doorbell: re-plan at the next opportunity.
///
/// ## Examples
///
/// ```gleam
/// // strand_runtime.nudge(subject)
/// ```
///
pub fn nudge(strand: Subject(Message)) -> Nil {
  send_if_registered(strand, Nudge)
}

/// Asks the strand to durably request cancellation of its open operation
/// and cancel its live effects. Fire-and-forget; the abort marker is
/// committed by the strand process so it serializes with the strand's own
/// transitions. Idempotent — repeats reuse the durable marker.
///
/// ## Examples
///
/// ```gleam
/// // strand_runtime.request_abort(subject, operation)
/// ```
///
pub fn request_abort(strand: Subject(Message), operation: OpId) -> Nil {
  send_if_registered(strand, RequestAbort(operation:))
}

// Public strand addresses may be registered names which disappear between a
// liveness check and `process.send`'s second lookup. Resolve the name exactly
// once and send its tagged envelope to that PID. Delivery to a PID which exits
// after resolution is a harmless no-op; a direct subject needs no lookup.
/// Delivers a message to a subject, resolving registered names safely.
fn send_if_registered(subject: Subject(Message), message: Message) -> Nil {
  case process.subject_name(subject) {
    Error(Nil) -> process.send(subject, message)
    Ok(name) ->
      case process.named(name) {
        Ok(pid) -> ffi_sup.send_to_pid(pid, #(name, message))
        Error(Nil) -> Nil
      }
  }
}

// --- message handling -----------------------------------------------------

/// Main message handler for the strand driver.
fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  let logger = state.logger

  // Dispatches on incoming messages to drive or update strand state.
  case message {
    AwaitPredecessors -> await_predecessors(state)

    PollTick(generation:) -> polled(logger, state, generation)

    // Every other arm reaches the chain through `finish`, which re-arms
    // when the drive it follows changed the period the strand wants. A
    // message that opens work therefore gets the short period at once
    // rather than waiting out the idle tick it found pending.
    Nudge -> finish(logger, drive(state))
    RetryDue -> finish(logger, drive(State(..state, retry_wake: None)))
    RequestAbort(operation:) -> finish(logger, abort(state, operation))
    ProviderDone(token:, terminal:) ->
      finish(logger, provider_done(state, token, terminal))
    ToolDone(token:, outcome:) ->
      finish(logger, tool_done(state, token, outcome))
    ToolRecovered(token:, recovery:, replay:) ->
      finish(logger, recovery_done(state, token, recovery, replay))
    EffectExit(down:) -> finish(logger, effect_exit(state, down))
  }
}

// One checkpoint tick: drive holding the one deferred poll permit the tick
// grants. `finish` arms the successor at the period that drive earned, so the
// arming follows the drive rather than opening it, which is what lets the
// period be read from what the drive found and what stops a halting strand
// from leaving a timer behind for a process about to be gone.
//
// A tick from a superseded arming is dropped without driving. It is not an
// error and it is not work lost: the arming that replaced it is outstanding
// and will drive, and the strand's durable state is what decides anything
// either tick would have found.
/// Handles checkpoint poll tick events and manages poll timers.
fn polled(
  logger: Logger,
  state: State,
  generation: Int,
) -> actor.Next(State, Message) {
  use <- bool.lazy_guard(
    when: generation != state.poll_generation,
    return: fn() { actor.continue(state) },
  )

  // This tick has arrived, so nothing is outstanding until `finish` arms
  // again — and the permit never outlives the drive it was offered to.
  let state =
    State(..state, armed_poll_ms: None, poll_timer: None, poll_permit: True)

  // Drives the strand during checkpoint poll.
  case poll_drive(state) {
    Halt(reason) -> finish(logger, Halt(reason))
    Continue(next) ->
      finish(logger, Continue(State(..next, poll_permit: False)))
  }
}

// The backstop still reads durable control on every accepted tick. A parked
// live effect cannot progress from an unchanged frontier without an observation,
// so only that case can omit the large preparation, pending and tool payloads.
/// Evaluates poll wait conditions or triggers planning loop.
fn poll_drive(state: State) -> Outcome {
  // Dispatches on poll wait state, active live effects, and observations.
  case state.poll_wait, state.live, state.observations {
    Some(wait), [_, ..], [] -> {
      use unchanged <- or_halt(poll_wait_unchanged(state, wait))

      // Checks if the frontier remained unchanged to skip full drive.
      case unchanged {
        True -> Continue(state)
        False -> drive(state)
      }
    }
    _, _, _ -> drive(state)
  }
}

// Legitimate admissions advance strand.state or op.state in the same atomic
// transaction as their payloads. Reading both keeps quiet admissions and aborts
// visible; the configuration and leaf reads cover independent operator changes.
// These reads remain total even when a matching sequence contains corruption.
/// Compares state sequences against parked poll wait frontier.
fn poll_wait_unchanged(state: State, wait: PollWait) -> Result(Bool, String) {
  use strand <- result.try(read_decoded(
    state,
    register.StrandState,
    state.strand,
    codec.decode_strand_state,
  ))

  // Compares strand state sequence against parked wait expectation.
  let same_strand = case strand {
    Some(#(seq, value)) ->
      seq == wait.strand_state_seq
      && value.current_operation == Some(wait.operation)
    None -> False
  }

  use <- bool.lazy_guard(!same_strand, fn() { Ok(False) })

  use operation <- result.try(read_decoded(
    state,
    register.OpState,
    ids.op_id_to_string(wait.operation),
    codec.decode_state,
  ))

  // Compares operation state sequence against parked wait expectation.
  let same_operation = case operation {
    Some(#(seq, _)) -> seq == wait.op_state_seq
    None -> False
  }

  use <- bool.lazy_guard(!same_operation, fn() { Ok(False) })

  use configuration <- result.try(read_decoded(
    state,
    register.StrandConfig,
    state.strand,
    codec.decode_configuration,
  ))

  // Compares configuration sequence against parked wait expectation.
  let same_configuration = case configuration {
    Some(#(seq, _)) -> seq == wait.configuration_seq
    None -> False
  }

  use <- bool.lazy_guard(!same_configuration, fn() { Ok(False) })
  use leaf <- result.map(read_leaf(state))
  leaf == wait.leaf
}

// The recovery gate, collapsed onto weft's `continuing` contract: this
// handler runs before anything the mailbox holds, so blocking here IS the
// barrier. A doorbell or an abort that arrives meanwhile simply queues and
// is handled by the ordinary dispatch once the ledger has answered — the
// abort no longer needs hand-carrying through a gate flag, because the
// mailbox itself preserves the intent. No effect can be driven before this
// returns, which is the invariant the old two-state gate existed to hold.
/// Awaits resolution from the predecessor drain barrier.
fn await_predecessors(state: State) -> actor.Next(State, Message) {
  let logger = state.logger

  // Waits on any prior incarnation's reaper without starting one while idle.
  case state.claim_reaper(state.strand, None) |> await_previous_reapers(4000) {
    Ok(Nil) -> {
      // Recovery and its poll clock both begin after the ledger-authored
      // acknowledgement. Before this point, queued doorbells are harmless
      // because no durable work has crossed the effect boundary.
      log.info(logger, "strand.started", [])
      let out = drive(state)

      // The recovery drive is what starts this incarnation's tick chain,
      // and `finish` starts it at the period that drive earned: a restored
      // open operation keeps the short poll, and a strand that rebooted
      // with nothing to do goes straight to the idle period instead of
      // spending a turn's worth of ticks proving it.
      finish(logger, out)
    }
    Error(reason) -> finish(logger, Halt(reason))
  }
}

// Arms the next tick at the period the state's occupancy names, unless the
// tick already outstanding runs at that period — in which case the pending
// one is left alone and nothing is armed.
//
// That condition is the whole mechanism, and it is what makes the two periods
// usable rather than nominal. `Timers` arranges a wake and hands back nothing
// to cancel it with, so a strand that has just become `Occupied` cannot take
// back the idle tick it armed between turns. Arming beside it would leave two
// live chains, each arming its own successor. The generation resolves that:
// the arm increments it, the superseded tick arrives carrying the older number
// and `polled` drops it, so the strand still has exactly one live chain and
// pays one stale wake per period change. Without this, an occupied strand
// inherited whatever tick was pending when it became occupied — the idle one,
// for every turn admitted onto an idle strand — and so ran the *whole* turn
// with no short tick unless the turn outlasted the idle period. The short
// period is what grants a deferred suspension its next permit and what a quiet
// admission onto an open run (`api.steer_marking`) is found by, and both waited
// out the idle period instead.
//
// The subject is bound before the closure for the reason every other timer
// here binds it: `real_timers` hands the callback to a timer process, and a
// closure over `state` would copy the whole strand state — `Effects`
// included — into that process.
/// Arms the poll tick timer for the appropriate interval.
fn arm_poll(state: State) -> State {
  // Determines delay interval based on occupancy.
  let delay = case state.occupancy {
    Occupied -> state.poll_interval_ms
    Unoccupied -> state.idle_poll_interval_ms
  }

  // Verifies whether a timer with the target delay is already active.
  case state.armed_poll_ms {
    Some(armed) if armed == delay -> state

    _ -> {
      effects.cancel_timer(state.poll_timer)
      let generation = state.poll_generation + 1
      let internal = state.internal
      let poll_timer =
        effects.send_after(
          state.effects.timers,
          to: internal,
          after: delay,
          sending: PollTick(generation:),
        )
      State(
        ..state,
        poll_generation: generation,
        armed_poll_ms: Some(delay),
        poll_timer:,
      )
    }
  }
}

// A halt is the one thing the strand cannot recover from on its own —
// the supervisor restarts it and it re-reads durable state — so it is
// the level policy's `error`, and the last chance to say why before the
// process is gone.
/// Concludes a driver turn and updates poll timers.
fn finish(logger: Logger, outcome: Outcome) -> actor.Next(State, Message) {
  case outcome {
    // The single arming site, which is why it is here rather than in each
    // handler: whatever moved the strand's occupancy, the tick chain is
    // brought to the period that occupancy names before the next message
    // is taken. A halt arms nothing, so a process about to be gone leaves
    // no deadline behind.
    Continue(state) -> {
      let state = maybe_retire_reaper(state)
      actor.continue(arm_poll(state))
    }
    Halt(reason) -> {
      log.error(logger, "strand.halted", [
        field.text(key: "reason", value: reason),
      ])
      actor.stop_abnormal(reason)
    }
  }
}

// The logger for one step of one operation: the scope every effect is
// dispatched and settled under, and the scope the effect process itself
// carries once it is spawned.
/// Creates a step-scoped logger for an effect token.
fn step_logger(state: State, token: EffectToken) -> Logger {
  // Extracts operation and step id from token.
  let #(operation, step_id) = case token {
    AssistantEffect(operation:, step_id:, ..) -> #(operation, step_id)
    ToolEffect(operation:, step_id:, ..) -> #(operation, step_id)
    PollEffect(operation:, step_id:, ..) -> #(operation, step_id)
    SummaryEffect(operation:, task_id:, ..) -> #(operation, task_id)
  }

  log.for_step(state.logger, op: ids.op_id_to_string(operation), step: step_id)
}

// What kind of effect a token names, for the `kind` field. A closed set,
// so a log consumer can index on it.
/// Returns the kind name of an effect token.
fn effect_kind(token: EffectToken) -> String {
  case token {
    AssistantEffect(..) -> "provider"
    ToolEffect(..) -> "tool"
    PollEffect(..) -> "poll"
    SummaryEffect(..) -> "summary"
  }
}

// The driver's two escape hatches out of a handler, mirroring
// `machine/planner`'s `or_fault`: a superseded effect (already taken by
// an earlier drive, or a `Down` racing its own cleanup) is a silent
// no-op — `or_continue` — while a durable-state read or a decode failure
// stops the strand — `or_halt`. Both exist because neither `Outcome`
// alternative is a bare `Result`, so `result.try` cannot serve.
/// Unwraps an option or continues with existing state.
fn or_continue(
  option: Option(a),
  otherwise state: State,
  then callback: fn(a) -> Outcome,
) -> Outcome {
  case option {
    None -> Continue(state)
    Some(value) -> callback(value)
  }
}

fn or_halt(result: Result(a, String), then: fn(a) -> Outcome) -> Outcome {
  case result {
    Error(reason) -> Halt(reason)
    Ok(value) -> then(value)
  }
}

/// Handles completion of a provider stream effect.
fn provider_done(
  state: State,
  token: EffectToken,
  terminal: stream.StreamEvent,
) -> Outcome {
  // Not live any more: a superseded effect. Drop it.
  use #(live, state) <- or_continue(take_live(state, token), otherwise: state)
  log.debug(step_logger(state, token), "effect.settled", [
    field.text(key: "kind", value: effect_kind(token)),
    field.text(key: "outcome", value: terminal_name(terminal)),
  ])

  // A live entry whose operation is no longer the strand's current one
  // belongs to an operation that reached its terminal transaction
  // without needing this outcome (a cancelled structural or
  // deferred-suspend finish). Feeding it forward would hand the *next*
  // operation a mismatched observation.
  use owns <- or_halt(current_operation_owns(state, token))
  use <- bool.guard(when: !owns, return: Continue(state))
  let #(now, state) = read_clock(state)
  use observation <- or_halt(provider_terminal_observation(
    token,
    live,
    terminal,
    now,
  ))
  drive(push_observation(state, observation))
}

// The observation a provider terminal event settles into, per effect
// kind — a settled response for the two that carry the machine's
// settled-assistant shape, the summary task's own reply for the third,
// and a fault for the shapes that cannot occur (a tool token, or a delta
// arriving as a terminal event).
/// Converts a provider terminal event into an observation based on effect kind.
fn provider_terminal_observation(
  token: EffectToken,
  live: Live,
  terminal: stream.StreamEvent,
  now: Int,
) -> Result(Observation, String) {
  case token {
    AssistantEffect(..) ->
      settled_observation(live, terminal, now, fn(settled, report) {
        planner.ObservedAssistantSettled(
          settled:,
          accounting: report,
          overflow_preparation: None,
        )
      })
    PollEffect(..) ->
      settled_observation(live, terminal, now, fn(settled, report) {
        planner.ObservedDeferredSettled(settled:, accounting: report)
      })
    SummaryEffect(..) ->
      case terminal {
        stream.Settled(accounting: report, ..)
        | stream.Failed(accounting: report, ..) ->
          Ok(planner.ObservedSummaryReturned(accounting: report))
        stream.Delta(..) ->
          Error("provider stream delivered a delta as its terminal event")
      }
    ToolEffect(..) -> Error("a tool effect delivered a provider terminal event")
  }
}

// The terminal event's name, for the `outcome` field. A closed set.
/// Formats the stream terminal event kind.
fn terminal_name(terminal: stream.StreamEvent) -> String {
  case terminal {
    stream.Settled(..) -> "settled"
    stream.Failed(..) -> "failed"
    stream.Delta(..) -> "delta"
  }
}

// Whether the strand's durable current operation is the one the token's
// effect was dispatched for.
/// Verifies that the effect token belongs to the active operation.
fn current_operation_owns(
  state: State,
  token: EffectToken,
) -> Result(Bool, String) {
  // Extracts operation id from effect token.
  let operation = case token {
    AssistantEffect(operation:, ..)
    | ToolEffect(operation:, ..)
    | PollEffect(operation:, ..)
    | SummaryEffect(operation:, ..) -> operation
  }

  use decoded <- result.try(read_decoded(
    state,
    register.StrandState,
    state.strand,
    codec.decode_strand_state,
  ))

  // Verifies current operation matches token operation.
  case decoded {
    None -> Ok(False)
    Some(#(_seq, strand_state)) ->
      Ok(strand_state.current_operation == Some(operation))
  }
}

// Bridges a provider terminal event into the machine's settled shape:
// settled responses pass through; failures keep their final usage in error
// responses carrying the retryability convention (see runtime/effects).
/// Converts a stream terminal event into a planner observation.
fn settled_observation(
  live: Live,
  terminal: stream.StreamEvent,
  now: Int,
  wrap: fn(classification.SettledAssistantMessage, accounting.RequestAccounting) ->
    Observation,
) -> Result(Observation, String) {
  // Converts terminal event into settled message and accounting.
  use observed <- result.try(case terminal {
    stream.Settled(message: settled, accounting: report) ->
      Ok(#(stream.message(settled), report))
    stream.Failed(error:, accounting: report) ->
      Ok(#(
        effects.settle_failure(error, live.configuration, now, report),
        report,
      ))
    stream.Delta(..) ->
      Error("provider stream delivered a delta as its terminal event")
  })

  classification.settle(observed.0)
  |> result.map(fn(settled) { wrap(settled, observed.1) })
  |> result.map_error(corruption.describe)
}

/// Handles tool execution completion.
fn tool_done(
  state: State,
  token: EffectToken,
  outcome: effects.ToolOutcome,
) -> Outcome {
  case take_live(state, token), token {
    None, _ -> Continue(state)
    Some(#(live, state)), ToolEffect(source_index:, ..) ->
      settle_tool(state, token, live, source_index, outcome)
    Some(_), _ -> Halt("tool outcome arrived under a non-tool effect token")
  }
}

// A tool outcome becomes the machine's settled observation. A fresh run and
// a recovered outcome both end here, which is what makes a recovered call
// indistinguishable from one that ran in this incarnation: same staging,
// same terminate flag, same synthetic result on failure.
/// Settles tool outcome into the driver loop.
fn settle_tool(
  state: State,
  token: EffectToken,
  live: Live,
  source_index: Int,
  outcome: effects.ToolOutcome,
) -> Outcome {
  log.debug(step_logger(state, token), "effect.settled", [
    field.text(key: "kind", value: effect_kind(token)),
    field.text(key: "outcome", value: tool_outcome_name(outcome)),
  ])
  let #(now, state) = read_clock(state)
  use observation <- or_halt(tool_observation(live, outcome, source_index, now))
  drive(push_observation(state, observation))
}

// What the surface said about an orphaned call, mapped onto observations
// the planner already accepts. The machine learns nothing new: a recovered
// outcome is an ordinary settlement, and the two other answers are the
// orphan observation it has always had, differing only in whether a replay
// is still permitted.
/// Handles recovery completion for orphaned tools.
fn recovery_done(
  state: State,
  token: EffectToken,
  recovery: effects.Recovery,
  replay: ReplayPolicy,
) -> Outcome {
  case take_live(state, token), token {
    None, _ -> Continue(state)
    Some(#(live, state)), ToolEffect(source_index:, ..) ->
      case recovery {
        effects.Recovered(outcome:) ->
          settle_tool(state, token, live, source_index, outcome)

        // The executor restarted mid-run: whether the call took effect is
        // unknowable, so a replay is ruled out whatever the policy says.
        effects.OutcomeUnknown ->
          drive(push_observation(
            state,
            planner.ObservedToolOrphaned(
              source_index:,
              replay_still_safe: False,
              checkpoint: None,
            ),
          ))

        effects.NotStarted ->
          not_started(state, token, live, source_index, replay)
      }
    Some(_), _ -> Halt("a recovery arrived under a non-tool effect token")
  }
}

// The call never reached the executor, so nothing it does can have
// happened. It may still run again only as the planner's replay: both the
// declaration persisted in the intent and the current registration must
// say safe, the same two-sided test an ordinary orphan faces. Any other
// call is told to the model as not having run, because the planner's
// orphan arm would claim an unknown outcome for a call known not to have
// started.
/// Handles unstarted tool execution.
fn not_started(
  state: State,
  token: EffectToken,
  live: Live,
  source_index: Int,
  replay: ReplayPolicy,
) -> Outcome {
  // Checks if unstarted call is eligible for replay.
  let replayable = case replay, live.call {
    operation.ReplaySafe, Some(call) ->
      state.effects.tools.replay_still_safe(call.name)
    _, _ -> False
  }

  // Dispatches on replay eligibility.
  case replayable {
    True ->
      drive(push_observation(
        state,
        planner.ObservedToolOrphaned(
          source_index:,
          replay_still_safe: True,
          checkpoint: None,
        ),
      ))
    False ->
      settle_tool(
        state,
        token,
        live,
        source_index,
        effects.ToolFailed(
          reason: "the call never reached the executor and did not run",
        ),
      )
  }
}

/// Maps a tool outcome into a settled planner observation.
fn tool_observation(
  live: Live,
  outcome: effects.ToolOutcome,
  source_index: Int,
  now: Int,
) -> Result(Observation, String) {
  case outcome {
    effects.ToolCompleted(result:, terminate:) ->
      Ok(planner.ObservedToolSettled(
        source_index:,
        result: with_hint(result, live.hint),
        terminate:,
      ))
    effects.ToolFailed(reason:) ->
      case live.call {
        Some(call) ->
          Ok(planner.ObservedToolSettled(
            source_index:,
            result: synthetic_tool_error(call, reason, now),
            terminate: False,
          ))
        None -> Error("tool effect settled without a recorded source call")
      }
  }
}

/// The hint this call's settled result carries, or `""`. Read at dispatch
/// from the branch's newest messages — the same branch the repeat guard above
/// reads, so a resume or a replay computes the same answer — and suppressed
/// while another live effect of this batch already holds it: two concurrent
/// lookups cleared in one pass both see the branch before either has a result
/// in it.
fn nudge_line(state: State, loaded: Loaded, call: ToolCall) -> String {
  // A host that does not offer `code_mode` — a bash-only deployment, or a
  // subagent spawned without it — is not told to use it.
  case list.contains(loaded.configuration.active_tool_names, "code_mode") {
    False -> ""
    True -> {
      let taken = list.any(state.live, fn(live) { live.hint != "" })
      shell_nudge.line_for(call, recent_messages(state, loaded), taken)
    }
  }
}

/// The code-mode hint, folded onto the settled result's own text block as a
/// closing paragraph. The tool's own output is left exactly as the tool
/// wrote it — the line is appended after it, never in place of it — and a
/// call whose hint is `""` settles byte for byte as before.
fn with_hint(result: AgentMessage, hint: String) -> AgentMessage {
  case hint, result {
    "", _ -> result
    _, ToolResultMessage(content:, ..) ->
      case content {
        // One text block, appended in place. A second block would be a
        // shape nothing else produces: a result carries one text block in
        // this tree, and a reader that pins the first block's signature
        // would have to be taught about a trailing one.
        [ToolResultText(text:, text_signature:), ..rest] ->
          ToolResultMessage(..result, content: [
            ToolResultText(text: text <> "\n\n" <> hint, text_signature:),
            ..rest
          ])
        [] ->
          ToolResultMessage(..result, content: [
            ToolResultText(text: hint, text_signature: None),
          ])
        _ -> result
      }
    _, _ -> result
  }
}

// The tool outcome's name, for the `outcome` field. A tool that failed
// and said so is the system working, so this never raises the level:
// an in-band failure is `debug` like any other settlement.
fn tool_outcome_name(outcome: effects.ToolOutcome) -> String {
  case outcome {
    effects.ToolCompleted(result: _, terminate: _) -> "completed"
    effects.ToolFailed(reason: _) -> "failed"
  }
}

/// Handles monitored effect process down messages.
fn effect_exit(state: State, down: process.Down) -> Outcome {
  // Dispatches on process down message.
  case down {
    process.PortDown(..) -> Continue(state)
    process.ProcessDown(pid:, ..) -> {
      // Unknown pid: the effect already reported (or was cancelled) and
      // this Down raced the cleanup. Ignore.
      use live <- or_continue(
        list.find(state.live, fn(live) { live.pid == pid })
          |> option.from_result,
        otherwise: state,
      )

      // The effect process died without reporting. Tools have no descendant
      // ownership after the worker dies, so an in-band synthetic result is
      // safe. A provider may still have a transport subtree: halt the driver
      // and let the old reaper's published owner become the restart barrier.
      log.warn(step_logger(state, live.token), "effect.exited", [
        field.text(key: "kind", value: effect_kind(live.token)),
      ])

      // Dispatches on effect kind to settle or halt.
      case live.token {
        AssistantEffect(..) | PollEffect(..) | SummaryEffect(..) ->
          Halt("a provider effect exited before its stream owner drained")
        ToolEffect(..) ->
          tool_done(
            state,
            live.token,
            effects.ToolFailed(
              reason: "the tool effect process exited before settling",
            ),
          )
      }
    }
  }
}

/// Requests cancellation of a running operation.
fn abort(state: State, operation: OpId) -> Outcome {
  case abort_commit(state, operation, 8) {
    AbortFailed(reason) -> Halt(reason)
    AbortObsolete -> Continue(state)

    // ORCH-L5: exhausting the stale-retry ladder must not drop the abort
    // (the request is fire-and-forget, so nobody would learn it was
    // lost) and must not halt the strand (a restart disrupts the running
    // operation and spends supervisor tolerance for a transient race).
    // The marker is not durable yet, so re-deliver the request to
    // ourselves after a pacing delay and keep running: request_abort is
    // idempotent, every retry re-reads the durable state, and the loop
    // converges as soon as the concurrent committers quiet down.
    AbortRaceLost -> {
      let internal = state.internal
      let _timer =
        effects.send_after(
          state.effects.timers,
          to: internal,
          after: state.poll_interval_ms,
          sending: RequestAbort(operation:),
        )
      Continue(state)
    }
    AbortDurable(state) -> {
      // Interrupt live effects after the durable marker (pi §4.6 order),
      // but keep them registered: an effect that already delivered a
      // real settlement — still queued in this mailbox — settles under
      // its reserved ids as aborted *retaining its reported usage*
      // (ORCH-M3), while one that dies unreported settles through the
      // monitor as a synthetic abort with unknown usage coverage.
      log.info(state.logger, "operation.aborted", [])
      let state = interrupt_live_effects(state)
      drive(state)
    }
  }
}

// What one abort request attempt concluded.
type AbortAttempt {
  /// The target operation has ended; its successor must remain untouched.
  AbortObsolete

  /// The target operation's marker is durable.
  AbortDurable(State)

  /// The marker commit kept losing its seq race; nothing is durable yet.
  AbortRaceLost

  /// A read or commit failed hard.
  AbortFailed(String)
}

// Commits the cancel_requested marker with a bounded stale-retry loop.
/// Attempts to commit the abort marker with retries.
fn abort_commit(state: State, operation: OpId, attempts: Int) -> AbortAttempt {
  use <- bool.guard(when: attempts <= 0, return: AbortRaceLost)

  // Loads state to check if operation is open.
  case load(state) {
    Error(reason) -> AbortFailed(reason)
    Ok(Idle) -> AbortObsolete
    Ok(Open(loaded)) ->
      case loaded.op.id == operation {
        True -> abort_commit_open(state, loaded, attempts)
        False -> AbortObsolete
      }
  }
}

/// Commits abort marker on an open operation.
fn abort_commit_open(
  state: State,
  loaded: Loaded,
  attempts: Int,
) -> AbortAttempt {
  let #(now, state) = read_clock(state)

  // Checks if abort already requested or creates plan.
  case
    queue.request_abort(loaded.op, loaded.op_state, loaded.op_state_seq, now)
  {
    queue.AbortAlreadyRequested(..) -> AbortDurable(state)
    queue.AbortPlanned(tx: plan_tx, ..) ->
      commit_abort_marker(state, loaded.op.id, plan_tx, attempts)
  }
}

/// Commits abort transaction plan.
fn commit_abort_marker(
  state: State,
  operation: OpId,
  plan_tx: tx.Tx,
  attempts: Int,
) -> AbortAttempt {
  case writer.commit(state.writer, plan_tx) {
    Ok(_) -> AbortDurable(state)
    Error(writer.Unavailable) ->
      AbortFailed("the session writer is unavailable")
    Error(writer.Underlying(tx.StaleExpectation(..))) ->
      abort_commit(state, operation, attempts - 1)
    Error(writer.Underlying(tx.Corruption(report:))) ->
      AbortFailed(corruption.describe(report))
    Error(writer.Underlying(tx.Faulted(reason:))) -> AbortFailed(reason)

    // Fenced out: another writer owns the session, so the cancellation
    // marker cannot be made durable here and retrying would meet the
    // same fence.
    Error(writer.Underlying(tx.LeaseLost(held_by:))) ->
      AbortFailed(tx.describe_lease_loss(held_by))
  }
}

// Kills every live effect process without unregistering it. The kill and
// any settlement the effect already sent are signals from the same pid,
// so their order is preserved: a settlement delivered before death is
// consumed as the real observation (with its real usage), and the
// monitor's Down then finds the entry gone; an unreported death reaches
// `effect_exit` and settles synthetically. Either way reconciliation
// sees exactly one outcome per reserved id.
fn interrupt_live_effects(state: State) -> State {
  list.each(state.live, fn(live) { live.stop() })
  state
}

// --- the drive loop -------------------------------------------------------

const fuel = 10_000

fn drive(state: State) -> Outcome {
  // Only parking on a newly planned live wait can establish another frontier.
  // Doorbells, settlements, retries and recovery always take the full load.
  drive_loop(State(..state, poll_wait: None), fuel)
}

/// Recursive planning loop running under fuel bound.
fn drive_loop(state: State, fuel: Int) -> Outcome {
  use <- bool.guard(when: fuel <= 0, return: out_of_fuel)

  // This load is the only place that knows whether the strand has work,
  // and recording its answer here rather than asking again is what keeps
  // the poll's period and the drive's decision the same reading of the
  // same registers.
  case load(state) {
    Error(reason) -> Halt(reason)
    Ok(Idle) -> Continue(State(..state, occupancy: Unoccupied))
    Ok(Open(loaded)) -> {
      let state = State(..state, occupancy: Occupied)
      use state <- check_wall(state, loaded)
      let #(observation, state) = pop_observation(state)
      plan(state, loaded, observation, fuel)
    }
  }
}

/// Keep pending settlements in the queue until cancellation is durable.
fn check_wall(
  state: State,
  loaded: Loaded,
  then: fn(State) -> Outcome,
) -> Outcome {
  // The same wake covers sleep, retries and an outstanding live effect.
  case deadline(state, loaded) {
    None -> then(state)
    Some(at) -> {
      let #(now, state) = read_clock(state)

      // The clock is authoritative even on recovery or an early wake.
      case now >= at {
        True -> abort(state, loaded.op.id)
        False -> then(state)
      }
    }
  }
}

/// Use the durable acceptance time even after recovery.
fn deadline(state: State, loaded: Loaded) -> Option(Int) {
  // Cancellation must be allowed to reconcile after the deadline.
  case
    state.persistent_limits.max_seconds,
    loaded.op_state,
    admission_configuration(loaded).thinking_level
  {
    Some(seconds),
      RunState(control: operation.Running, ..),
      strand.ThinkingPersistent
    -> Some(loaded.op.started_at + seconds * 1000)
    _, _, _ -> None
  }
}

/// Read the same counter after restart, regardless of branch compaction.
fn load_tokens(state: State, op: OpId) -> Result(Int, String) {
  use <- bool.guard(
    when: state.persistent_limits.max_tokens == None,
    return: Ok(0),
  )
  use cell <- result.try(
    writer.get_register(state.writer, register.FactCustom, persistent.key(op))
    |> result.map_error(describe_read_error),
  )

  // Refuse corrupt counters instead of silently replenishing a budget.
  case cell {
    None -> Ok(0)
    Some(storage.Register(value: register.RegisterValue(json.Int(n)), ..))
      if n >= 0
    -> Ok(n)
    Some(_) -> Error("invalid persistent token count")
  }
}

/// Only a running persistent operation can exhaust its budget.
fn exhausted(state: State, loaded: Loaded) -> Bool {
  // The request that crossed the threshold has already settled.
  case
    state.persistent_limits.max_tokens,
    loaded.op_state,
    admission_configuration(loaded).thinking_level
  {
    Some(n), RunState(control: operation.Running, ..), strand.ThinkingPersistent
    -> loaded.spent >= n
    _, _, _ -> False
  }
}

const out_of_fuel =
  Halt("the driver made no durable progress within its fuel bound")

/// Plans next action for loaded operation after projecting context.
fn plan(
  state: State,
  loaded: Loaded,
  observation: Observation,
  fuel: Int,
) -> Outcome {
  use <- bool.guard(when: fuel <= 0, return: out_of_fuel)
  let #(now, state) = read_clock(state)

  // Obtains projection for loaded leaf.
  case project_for(state, loaded.leaf) {
    Error(reason) -> Halt(reason)
    Ok(#(projected, state)) ->
      plan_with(state, loaded, observation, now, projected, fuel)
  }
}

/// Evaluates planner next action and dispatches.
fn plan_with(
  state: State,
  loaded: Loaded,
  observation: Observation,
  now: Int,
  projected: hooks.Projected,
  fuel: Int,
) -> Outcome {
  let inputs = build_inputs(state, loaded, observation, now, projected)

  // Dispatches on planner next action.
  case planner.next_action(loaded.op, loaded.op_state, inputs) {
    planner.Fault(report:) ->
      Halt("planner fault: " <> corruption.describe(report))
    planner.Wait(until: planner.RetryNotBefore(at:)) ->
      // A sleep cannot defer cancellation until the model's requested wake.
      case deadline(state, loaded) {
        Some(limit) if limit < at -> park_retry(state, limit, now)
        _ -> park_retry(state, at, now)
      }
    planner.Wait(until: planner.DeferredPollDue(source_entry: _)) ->
      // The next PollTick grants a permit and re-plans.
      Continue(state)

    // Clearance consumes grants before dispatch. Check the same budget
    // before resolving it or requesting admission for another generation.
    planner.AwaitEffect(key: planner.ToolClearanceKey(..) as key)
    | planner.AwaitEffect(key: planner.AdmissionKey(..) as key)
    | planner.AwaitEffect(key: planner.PollAdmissionKey(..) as key) -> {
      use <- bool.lazy_guard(when: exhausted(state, loaded), return: fn() {
        abort(state, loaded.op.id)
      })
      await_effect_action(state, loaded, key, observation, now, fuel)
    }
    planner.AwaitEffect(key:) ->
      await_effect_action(state, loaded, key, observation, now, fuel)
    planner.Transition(next: _, tx: plan_tx) ->
      commit_then(
        state,
        loaded,
        charge(state, loaded, plan_tx),
        observation,
        fuel,
        fn(state) { drive_loop(state, fuel - 1) },
      )

    // The one durable state change worth an `info` line per operation:
    // the operation reached a terminal result.
    planner.Finish(result: _, tx: plan_tx) -> {
      // The operation owns the counter until its terminal commit.
      let plan_tx = case loaded.spent > 0 {
        True ->
          tx.Tx(..plan_tx, writes: [
            tx.DeleteRegister(register.FactCustom, persistent.key(loaded.op.id)),
            ..plan_tx.writes
          ])
        False -> plan_tx
      }

      commit_then(state, loaded, plan_tx, observation, fuel, fn(state) {
        log.info(
          log.scoped(
            state.logger,
            context.anonymous
              |> context.with_op(ids.op_id_to_string(loaded.op.id)),
          ),
          "operation.settled",
          [],
        )
        drive_loop(state, fuel - 1)
      })
    }
    planner.Dispatch(intent:, next: _, tx: plan_tx) -> {
      use <- bool.lazy_guard(when: exhausted(state, loaded), return: fn() {
        abort(state, loaded.op.id)
      })
      commit_then(
        state,
        loaded,
        charge(state, loaded, plan_tx),
        observation,
        fuel,
        fn(state) {
          case start_effect(state, loaded, intent) {
            Ok(state) -> drive_loop(state, fuel - 1)
            Error(reason) -> Halt(reason)
          }
        },
      )
    }
  }
}

/// Add a ledger-backed counter update only on hosts with a token cap.
fn charge(state: State, loaded: Loaded, plan: tx.Tx) -> tx.Tx {
  // Count every request on capped hosts, even across routing changes.
  case state.persistent_limits.max_tokens {
    None -> plan
    Some(_) -> persistent.charge(loaded.op.id, loaded.spent, plan)
  }
}

// `AwaitEffect`'s resolution: a fault halts, a live wait re-queues an
// unconsumed real observation, and a resolved key re-enters `plan` with
// the refined observation (a cleared escalation also carries its grants
// forward onto `state.cleared` for the dispatch it authorizes).
/// Handles actions from resolving an await effect key.
fn await_effect_action(
  state: State,
  loaded: Loaded,
  key: planner.EffectKey,
  observation: Observation,
  now: Int,
  fuel: Int,
) -> Outcome {
  case resolve_key(state, loaded, key, observation, now) {
    KeyHalt(reason) -> Halt(reason)
    KeyWait -> park_on_live(state, loaded, observation)
    KeySpawned(state) -> park_on_live(state, loaded, observation)
    KeyObservation(refined) -> plan(state, loaded, refined, fuel - 1)
    KeyCleared(observation: refined, cleared:) ->
      plan(State(..state, cleared: Some(cleared)), loaded, refined, fuel - 1)
  }
}

// Parked on a live effect. An unconsumed real observation goes back to the
// front of the queue.
/// Parks driver on live effects preserving observations.
fn park_on_live(
  state: State,
  loaded: Loaded,
  observation: Observation,
) -> Outcome {
  // A live operation with a deadline must check time even when no
  // registers changed. All other operations keep the poll fast path.
  case observation {
    NoObservation -> {
      use <- bool.guard(
        when: deadline(state, loaded) != None,
        return: Continue(state),
      )
      Continue(
        State(
          ..state,
          poll_wait: Some(PollWait(
            operation: loaded.op.id,
            strand_state_seq: loaded.strand_state_seq,
            op_state_seq: loaded.op_state_seq,
            configuration_seq: loaded.configuration_seq,
            leaf: loaded.leaf,
          )),
        ),
      )
    }
    other -> Continue(push_observation_front(state, other))
  }
}

/// Commits planned transaction and continues drive loop.
fn commit_then(
  state: State,
  loaded: Loaded,
  plan_tx: tx.Tx,
  observation: Observation,
  fuel: Int,
  continue: fn(State) -> Outcome,
) -> Outcome {
  case writer.commit(state.writer, plan_tx) {
    Ok(committed) -> {
      announce_usage(state, loaded.op.id, plan_tx, committed)
      continue(state)
    }

    // A concurrent admission won the seq race: reload and re-plan with
    // the observation preserved.
    Error(writer.Unavailable) -> Halt("the session writer is unavailable")
    Error(writer.Underlying(tx.StaleExpectation(..))) -> {
      // Preserves observation across retry.
      let state = case observation {
        NoObservation -> state
        other -> push_observation_front(state, other)
      }

      drive_loop(state, fuel - 1)
    }
    Error(writer.Underlying(tx.Corruption(report:))) ->
      Halt("commit corruption: " <> corruption.describe(report))
    Error(writer.Underlying(tx.Faulted(reason:))) ->
      Halt("storage faulted: " <> reason)

    // Not a fault to reload past: this process is no longer the
    // session's writer, so the strand stops and the tree's reopen path
    // is the only thing that can resolve it.
    Error(writer.Underlying(tx.LeaseLost(held_by:))) ->
      Halt(tx.describe_lease_loss(held_by))
  }
}

// Every cost-ledger row this transaction wrote, announced once, after
// the commit that made it durable returned.
//
// This is the one hook on the surface that is not replayable, and the
// position is what buys that. `CommitResult.seqs` lists an assigned seq
// per write in write order, so a row and its storage-assigned seq are
// paired here and nowhere else — the machine built the row with a
// placeholder seq and has no way to learn the real one. A crash between
// the commit returning and this call loses the notification; a restart
// re-plans from durable state and never re-commits a row that is
// already there, so nothing is announced twice. Losing a trace line is
// the correct trade against double-counting a session.
/// Notifies hooks of newly committed usage rows.
fn announce_usage(
  state: State,
  operation: OpId,
  plan_tx: tx.Tx,
  committed: tx.CommitResult,
) -> Nil {
  list.zip(plan_tx.writes, committed.seqs)
  |> list.each(fn(pair) {
    case pair {
      #(tx.InsertUsage(row:), seq) ->
        state.effects.hooks.usage(operation, entry.UsageRow(..row, seq:))

      #(tx.InsertEntry(..), _seq)
      | #(tx.SetRegister(..), _seq)
      | #(tx.DeleteRegister(..), _seq) -> Nil
    }
  })
}

// A message for a strand that may have died since it was arranged: a
// timer whose deadline outlived its strand, or an effect reporting an
// outcome to the incarnation that dispatched it. Losing either is
// harmless — the durable state decides everything, and a restarted
// strand re-plans from it — but raising at an unregistered name inside
// someone else's process is not: it turns an ordinary reboot into a
// crash report from a process the supervisor knows nothing about.
/// Sends message to subject if process is alive.
fn wake(subject: Subject(Message), message: Message) -> Nil {
  case process.subject_owner(subject) {
    Ok(pid) ->
      case process.is_alive(pid) {
        True -> process.send(subject, message)
        False -> Nil
      }
    Error(Nil) -> Nil
  }
}

/// Arms retry timer for scheduled deadline.
fn park_retry(state: State, at: Int, now: Int) -> Outcome {
  // Checks if timer for same instant is already armed.
  case state.retry_wake {
    Some(wake) if wake == at -> Continue(state)
    _ -> {
      let delay = int_max(1, at - now)
      let internal = state.internal
      log.warn(state.logger, "retry.armed", [
        field.count(key: "delay_ms", value: delay),
      ])
      let _timer =
        effects.send_after(
          state.effects.timers,
          to: internal,
          after: delay,
          sending: RetryDue,
        )
      Continue(State(..state, retry_wake: Some(at)))
    }
  }
}

// --- effect-key resolution -----------------------------------------------

type KeyResolution {
  KeyObservation(Observation)

  /// A tool clearance passed, carrying whatever grants its consumption
  /// won. Distinct from `KeyObservation` because the grants must reach
  /// the dispatch that follows: the observation alone would strand them
  /// at the query, which is exactly the severed channel this variant
  /// exists to close.
  KeyCleared(observation: Observation, cleared: Cleared)
  KeyWait

  /// A recovery effect was just spawned to fetch the key's answer. A wait,
  /// except that the state it carries is the one recording the new live
  /// effect, so `has_live_tool` sees it on the next resolution.
  KeySpawned(State)
  KeyHalt(String)
}

/// Resolves effect key to determine if observation is ready.
fn resolve_key(
  state: State,
  loaded: Loaded,
  key: planner.EffectKey,
  observation: Observation,
  now: Int,
) -> KeyResolution {
  let hooks = state.effects.hooks

  // Dispatches on effect key variant.
  case key {
    planner.RunStartKey(operation:) ->
      KeyObservation(
        planner.ObservedRunStart(messages: hooks.run_start(operation)),
      )
    planner.AdmissionKey(operation:, step_id:, attempt:) ->
      KeyObservation(
        planner.ObservedAdmission(
          admission: hooks.admission(effects.AdmissionQuery(
            operation:,
            step_id:,
            attempt:,
            configuration: admission_configuration(loaded),
            stream_options: state.stream_options,
          )),
        ),
      )
    planner.RunEndKey(operation:) ->
      KeyObservation(
        planner.ObservedRunEnd(follow_up: hooks.run_end(operation)),
      )
    planner.AssistantKey(operation:, step_id:, response_entry:) -> {
      use <- bool.guard(
        when: has_live(
          state,
          AssistantEffect(operation:, step_id:, response_entry:),
        ),
        return: KeyWait,
      )

      // A restored effect_pending with no live continuation: the
      // request's outcome is unknown (spec §3.1). Loom persists no frame
      // lists (spec-gaps WP-D item 2), so the reconstructed partial is
      // always empty.
      KeyObservation(planner.ObservedAssistantOrphaned(partial: []))
    }
    planner.OverflowPreparationKey(operation:, response_entry: _) ->
      overflow_preparation_key(state, hooks, operation, observation)
    planner.ToolClearanceKey(operation:, step_id:, source_index:) ->
      tool_clearance_key(state, loaded, operation, step_id, source_index, now)
    planner.ToolKey(operation:, step_id:, source_index:, result_entry:) ->
      tool_key(state, loaded, operation, step_id, source_index, result_entry)
    planner.PollAdmissionKey(operation: _, step_id: _, poll: _) ->
      KeyObservation(
        planner.ObservedResolution(resolution: hooks.resolution(
          loaded.configuration,
        )),
      )
    planner.PollKey(operation:, step_id:, poll:, response_entry:) -> {
      use <- bool.guard(
        when: has_live(
          state,
          PollEffect(operation:, step_id:, poll:, response_entry:),
        ),
        return: KeyWait,
      )
      KeyObservation(planner.ObservedDeferredOrphaned)
    }
    planner.DecisionKey(operation:, task_id:) ->
      KeyObservation(
        planner.ObservedStructuralDecision(verdict: noted_verdict(
          state,
          loaded,
          hooks.structural_decision(operation, task_id),
          operation,
        )),
      )
    planner.SummaryKey(operation:, task_id:, attempt:) ->
      summary_key(state, loaded, hooks, operation, task_id, attempt)
    planner.SummaryProgressKey(operation:, task_id:, attempt:) ->
      KeyObservation(
        planner.ObservedSummaryProgress(progress: hooks.summary_progress(
          operation,
          task_id,
          attempt,
        )),
      )
  }
}

// The observation-or-fault shape shared by the key resolvers below: a
// step that reads a source call can fail only because the durable state
// it reads is missing what the operation's own transitions guarantee —
// which is a fault, not a wait.
/// Unwraps result or converts error to KeyHalt.
fn or_key_halt(
  result: Result(a, String),
  then: fn(a) -> KeyResolution,
) -> KeyResolution {
  case result {
    Error(reason) -> KeyHalt(reason)
    Ok(value) -> then(value)
  }
}

/// Resolves overflow preparation effect key.
fn overflow_preparation_key(
  state: State,
  hooks: effects.Hooks,
  operation: OpId,
  observation: Observation,
) -> KeyResolution {
  case observation {
    planner.ObservedAssistantSettled(
      settled:,
      accounting: report,
      overflow_preparation: _,
    ) ->
      KeyObservation(planner.ObservedAssistantSettled(
        settled:,
        accounting: report,
        overflow_preparation: Some(
          hooks.overflow_preparation(effects.OverflowQuery(
            operation:,
            strand: state.strand,
          )),
        ),
      ))
    _ ->
      KeyHalt(
        "an overflow preparation was requested without a settled response in hand",
      )
  }
}

/// Evaluates tool clearance and repeat guard for planned tool.
fn tool_clearance_key(
  state: State,
  loaded: Loaded,
  operation: OpId,
  step_id: String,
  source_index: Int,
  now: Int,
) -> KeyResolution {
  use call <- or_key_halt(source_call(loaded, source_index))

  // Per-tool scheduling (pi §3.8 at per-tool granularity): under
  // parallel settings the planner asks to clear the next planned call
  // while earlier effects run; an `Exclusive` tool must not start beside
  // anything, and nothing starts beside a live `Exclusive` tool. Parking
  // is safe: only a live tool effect causes it, and that effect's
  // settlement re-plans.
  use <- bool.guard(when: !tool_may_start(state, call.name), return: KeyWait)

  // Before a call clears, the branch says whether the model has just
  // watched this exact call fail turn after turn. A streak refuses the
  // call unrun, and a streak the refusal did not break ends the run;
  // `runtime/repeat_guard` has the counts and why the harness owns them.
  case repeat_guard.judge(call, recent_messages(state, loaded)) {
    repeat_guard.Proceed ->
      clear_or_refuse_malformed(
        state,
        loaded,
        operation,
        step_id,
        source_index,
        call,
        now,
      )
    repeat_guard.Refuse(reason:, ending:) ->
      KeyObservation(planner.ObservedToolRefused(
        source_index:,
        result: synthetic_tool_error(call, reason, now),
        ending:,
      ))
  }
}

// A call whose arguments never parsed carries a sentinel, not the model's
// arguments, so it is refused here with the machine's own words and never
// reaches a tool's clearance, its hooks or the escalation plane. It comes
// this far at all only so the guard above can count it.
/// Validates tool call parameters and returns clearance or refusal.
fn clear_or_refuse_malformed(
  state: State,
  loaded: Loaded,
  operation: OpId,
  step_id: String,
  source_index: Int,
  call: ToolCall,
  now: Int,
) -> KeyResolution {
  case planner.malformed_refusal(call) {
    Some(reason) ->
      KeyObservation(planner.ObservedToolRefused(
        source_index:,
        result: synthetic_tool_error(call, reason, now),
        ending: planner.RefusalContinues,
      ))
    None ->
      clear_tool_call(
        state,
        loaded,
        operation,
        step_id,
        source_index,
        call,
        now,
      )
  }
}

// The branch's newest messages back to the latest compaction, at most
// `repeat_guard.window` of them, newest first: the bounded read the guard
// judges from, so a long session costs no more per clearance than a short
// one. A read that fails reads as no history, because the guard is a
// brake on a loop, and a store it could not read is no evidence of one.
/// Reads recent branch messages for repeat guard.
fn recent_messages(state: State, loaded: Loaded) -> List(AgentMessage) {
  // Reads recent branch messages from leaf.
  case loaded.leaf {
    None -> []
    Some(leaf) -> {
      let q =
        storage.branch_scan(from: leaf)
        |> storage.branch_stop_at_kind(storage.Compaction)
        |> storage.branch_kind(storage.Message)
        |> storage.branch_limit(int.max(repeat_guard.window, shell_nudge.window))

      // Scans recent branch messages.
      case scan(state, q) {
        Ok(entries) -> list.filter_map(entries, message_of)
        Error(_) -> []
      }
    }
  }
}

/// Extracts message from entry.
fn message_of(entry: Entry) -> Result(AgentMessage, Nil) {
  case entry {
    entry.MessageEntry(message:, ..) -> Ok(message)
    entry.CompactionEntry(..)
    | entry.BranchSummaryEntry(..)
    | entry.CustomEntry(..) -> Error(Nil)
  }
}

/// Resolves tool effect key during recovery or wait.
fn tool_key(
  state: State,
  loaded: Loaded,
  operation: OpId,
  step_id: String,
  source_index: Int,
  result_entry: EntryId,
) -> KeyResolution {
  // Any pending call's observation satisfies the key.
  use <- bool.guard(
    when: has_live_tool(state, operation, step_id),
    return: KeyWait,
  )
  use call <- or_key_halt(source_call(loaded, source_index))

  // Checks if tool recovery is available.
  case state.effects.tools.recover {
    // Loom has no durable tool checkpoints (no list store — spec-gaps
    // WP-D item 2), so the checkpoint is always absent.
    None ->
      KeyObservation(planner.ObservedToolOrphaned(
        source_index:,
        replay_still_safe: state.effects.tools.replay_still_safe(call.name),
        checkpoint: None,
      ))

    // A surface with its own record of finished calls is asked before the
    // planner is told anything. The answer arrives as a message, so the
    // driver stays responsive while a remote ledger is consulted.
    Some(recover) -> {
      use replay <- or_key_halt(pending_replay(loaded, source_index))
      use arguments <- or_key_halt(read_tool_arguments(
        state,
        planner.tool_args_key(operation, step_id, source_index),
      ))

      // The run a replay would use, rebuilt from the persisted intent: the
      // effective arguments the clearance wrote and the policy declared
      // beside the pending call, with no grants. The approval that widened
      // the original dispatch was spent by the incarnation that died, and
      // asking an executor what happened must not become a second use of it.
      let run =
        effects.ToolRun(
          operation:,
          step_id:,
          source_index:,
          strand: state.strand,
          call:,
          arguments:,
          replay:,
          grants: [],
        )

      // Spawns recovery worker or halts if the lazy reaper cannot start.
      case
        spawn_recovery(
          state,
          ToolEffect(operation:, step_id:, source_index:, result_entry:),
          loaded.configuration,
          run,
          recover,
        )
      {
        Ok(next) -> KeySpawned(next)
        Error(reason) -> KeyHalt(reason)
      }
    }
  }
}

// The replay policy persisted in the intent of the effect-pending call at
// `source_index`. Only a call in that state can be orphaned, so any other
// finding means the batch and the key disagree about where the call is.
/// Looks up replay policy for pending tool call.
fn pending_replay(
  loaded: Loaded,
  source_index: Int,
) -> Result(ReplayPolicy, String) {
  // Extracts replay policy from pending tool batch.
  let pending = case loaded.op_state {
    RunState(phase: Tools(batch:), ..) ->
      list.find_map(batch.calls, fn(state) {
        case state {
          CallEffectPending(source_index: index, replay:, ..)
            if index == source_index
          -> Ok(replay)
          _ -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }

  result.replace_error(
    pending,
    "a recovery was requested for a call that is not effect-pending",
  )
}

/// Resolves summary effect key.
fn summary_key(
  state: State,
  loaded: Loaded,
  hooks: effects.Hooks,
  operation: OpId,
  task_id: String,
  attempt: Int,
) -> KeyResolution {
  // Checks summary generation state.
  case summary_generation(loaded.op_state) {
    Some(operation.SummaryEffectPending(request: Some(request), ..)) -> {
      let token =
        SummaryEffect(operation:, task_id:, attempt:, index: request.index)
      use <- bool.guard(when: has_live(state, token), return: KeyWait)
      KeyObservation(planner.ObservedSummaryOrphaned)
    }
    _ ->
      KeyObservation(
        planner.ObservedResolution(resolution: hooks.resolution(
          loaded.configuration,
        )),
      )
  }
}

// The configuration an admission describes: the step-start snapshot the
// dispatch will read (`GenerationContext.configuration`), never the
// strand's live register. The two can differ — a `set_config` lands on a
// strand mid-run, between a retry wait and its next attempt — and the
// three durable values admission mints (intended output limit, context
// window, `request_api`) must describe the identity the request actually
// reaches, or overflow classification judges the wrong ceiling. The
// planner only asks `AdmissionKey` from `GenerationReady`, so the
// fallback arm is unreachable today; it answers from the live register,
// which is every admission's source before the snapshot was threaded
// here, rather than inventing a refusal for a state that cannot ask.
// The poll sibling (`PollAdmissionKey`) is left on the live register
// deliberately: `resolution` reads no facts from its argument at all.
/// Resolves configuration for admission.
fn admission_configuration(loaded: Loaded) -> StrandConfiguration {
  case loaded.op_state {
    RunState(phase: Assistant(generation: GenerationReady(context:, ..)), ..) ->
      context.configuration
    _ -> loaded.configuration
  }
}

/// Extracts active summary generation from operation state.
fn summary_generation(state: OperationState) -> Option(SummaryGeneration) {
  case state {
    RunState(phase: Compacting(structural: Generating(generation:, ..), ..), ..) ->
      Some(generation)
    CompactionState(structural: Generating(generation:, ..), ..) ->
      Some(generation)
    NavigationState(
      navigation: SummarizedNavigation(
        structural: Generating(generation:, ..),
        ..,
      ),
      ..,
    ) -> Some(generation)
    _ -> None
  }
}

// --- effect dispatch ------------------------------------------------------

/// Time hints belong to the main strand, not an advisor or a child.
fn planning_time(
  state: State,
  loaded: Loaded,
  configuration: StrandConfiguration,
  options: JsonValue,
) -> #(State, JsonValue) {
  // Renew only when issuing a main-strand generation.
  case state.strand, configuration.thinking_level {
    "main", strand.ThinkingPersistent -> {
      let #(now, state) = read_clock(state)
      let #(window, options) =
        persistent_time.stamp(
          state.planning_window,
          loaded.op.id,
          loaded.op.started_at,
          now,
          options,
        )
      #(State(..state, planning_window: Some(window)), options)
    }
    _, _ -> #(state, options)
  }
}

/// Starts a planned effect execution.
fn start_effect(
  state: State,
  loaded: Loaded,
  intent: planner.EffectIntent,
) -> Result(State, String) {
  // Dispatches on effect intent variant.
  case intent {
    planner.ProviderRequest(
      operation:,
      step_id:,
      attempt:,
      context: generation_context,
      stream_options:,
      response_entry:,
      ..,
    ) -> {
      // The projection was made for this step's planning and is read from
      // the cache here, so the request and the threshold saw one branch.
      use #(projected, state) <- result.try(project_for(state, loaded.leaf))

      // The last place the request's message list is still ours to
      // change. The `context` hook is handed the projection rather than
      // the branch it came from, so a transform reaches exactly this
      // request and never the store; re-planning after a crash projects
      // again and transforms again, which is the replay rule the whole
      // hook surface is held to.
      let transformed =
        state.effects.hooks.context(operation, projected.messages)
      let #(state, stream_options) =
        planning_time(
          state,
          loaded,
          generation_context.configuration,
          stream_options,
        )
      let spec =
        effects.GenerationRequest(
          response_entry:,
          operation:,
          step_id:,
          attempt:,
          configuration: generation_context.configuration,
          context: transformed,
          stream_options:,
        )
      spawn_provider(
        state,
        AssistantEffect(operation:, step_id:, response_entry:),
        generation_context.configuration,
        spec,
      )
    }
    planner.ToolRequest(
      operation:,
      step_id:,
      source_index:,
      call:,
      effective_arguments:,
      replay:,
      result_entry:,
    ) -> {
      // The grants this call's own clearance consumed, and nothing else:
      // a carry left by any other call is dropped rather than spent
      // here, which keeps an approval worth exactly the one execution of
      // exactly the one call a human approved.
      let #(grants, state) = take_cleared(state, step_id, source_index)
      spawn_tool(
        state,
        ToolEffect(operation:, step_id:, source_index:, result_entry:),
        loaded.configuration,
        effects.ToolRun(
          operation:,
          step_id:,
          source_index:,
          strand: state.strand,
          call:,
          arguments: effective_arguments,
          replay:,
          grants:,
        ),
        nudge_line(state, loaded, call),
      )
    }
    planner.ToolReplay(
      operation:,
      step_id:,
      source_index:,
      call:,
      arguments_key:,
      result_entry:,
    ) -> {
      use arguments <- result.try(read_tool_arguments(state, arguments_key))
      spawn_tool(
        state,
        ToolEffect(operation:, step_id:, source_index:, result_entry:),
        loaded.configuration,
        effects.ToolRun(
          operation:,
          step_id:,
          source_index:,
          strand: state.strand,
          call:,
          arguments:,
          replay: operation.ReplaySafe,
          // A replay is a re-execution of a call whose clearance
          // belonged to a dead incarnation. Whatever approval that
          // clearance consumed is already marked spent, so replaying
          // under it would be the one direction that turns a single
          // approval into two widened executions.
          grants: [],
        ),
        nudge_line(state, loaded, call),
      )
    }
    planner.DeferredFetch(
      operation:,
      step_id:,
      poll:,
      response_entry:,
      configuration:,
      stream_options:,
      ..,
    ) -> {
      use handle <- result.try(option.to_result(
        loaded.deferred_source,
        "a deferred fetch was dispatched without a source handle",
      ))
      spawn_provider(
        state,
        PollEffect(operation:, step_id:, poll:, response_entry:),
        configuration,
        effects.PollRequest(
          response_entry:,
          operation:,
          step_id:,
          poll:,
          handle:,
          configuration:,
          stream_options:,
        ),
      )
    }
    planner.SummaryProviderRequest(
      operation:,
      task_id:,
      attempt:,
      request_index:,
      context: summary_context,
      ..,
    ) ->
      spawn_provider(
        state,
        SummaryEffect(operation:, task_id:, attempt:, index: request_index),
        summary_context.configuration,
        effects.SummaryRequest(
          operation:,
          task_id:,
          attempt:,
          request_index:,
          preparation: loaded.preparation,
          configuration: summary_context.configuration,
          stream_options: summary_context.stream_options,
          // The last place a compaction's input is still ours to add
          // to. Asked here rather than when the decision was taken so
          // that a re-dispatched attempt asks again — the same replay
          // rule the `context` hook above is held to, and for the same
          // reason: nothing about a note is written down.
          notes: compaction_notes(state, loaded, operation),
        ),
      )
  }
}

// A supplied checkpoint carries every `before_compact` note, appended
// after the host's own text. The generate path is left alone: there the
// notes ride the summary request at its dispatch, below. Asked at the
// decision because it is the last place a supplied text is still ours to
// add to, and a decision is transient until the publication commits it —
// a crash before that re-asks, which is the replay rule every hook is
// held to.
/// Enriches a structural verdict with notes.
fn noted_verdict(
  state: State,
  loaded: Loaded,
  verdict: StructuralVerdict,
  operation: OpId,
) -> StructuralVerdict {
  case verdict {
    planner.VerdictSupplied(summary:, usage:) ->
      planner.VerdictSupplied(
        summary: with_notes(summary, compaction_notes(state, loaded, operation)),
        usage:,
      )
    planner.VerdictGenerate -> planner.VerdictGenerate
    planner.VerdictDeclined -> planner.VerdictDeclined
  }
}

// Each block arrives fenced and attributed by whoever produced it
// (`client/extension/hooks.note_block`), so this concatenates and adds
// nothing of its own.
fn with_notes(text: String, notes: List(String)) -> String {
  case notes {
    [] -> text
    blocks -> text <> "\n\n" <> string.join(blocks, "\n\n")
  }
}

// The notes an extension asked to have appended to this compaction's
// checkpoint or summarizer input, or none.
//
// A branch summary is not a compaction and never asks: the event is
// `before_compact`, and firing it for a `loom navigate --summarize`
// would tell a subscriber a compaction happened when none did. A
// dispatch whose preparation register is not in hand asks nothing
// either — `summary_provider_request` is about to refuse that request
// anyway, and inventing a cue out of an absent preparation would put
// numbers on the wire the harness does not have.
/// Emits compaction notes from loaded preparation.
fn compaction_notes(
  state: State,
  loaded: Loaded,
  operation: OpId,
) -> List(String) {
  // Checks loaded preparation to emit cue notes.
  case loaded.preparation {
    None | Some(BranchSummaryPreparation(..)) -> []

    Some(CompactionPreparation(
      tokens_before:,
      messages_to_summarize:,
      turn_prefix_messages:,
      retained_tail:,
      ..,
    )) -> {
      let cue =
        effects.CompactionCue(
          cause: compaction_cause(loaded.op_state),
          tokens_before:,
          // The prefix is summarized alongside the body — it is the
          // head of the turn the cut landed inside — so the count a
          // subscriber is told is the count that actually goes to the
          // summarizer, not the body alone.
          summarized_messages: list.length(messages_to_summarize)
            + list.length(turn_prefix_messages),
          retained_messages: list.length(retained_tail),
        )
      state.effects.hooks.compaction_note(operation, cue)
    }
  }
}

// Which door this compaction came through, read from the durable state
// the planner is already in rather than from anything reconstructed.
// `Compacting` carries the planner's own reason word; a standalone
// `CompactionState` is an operator's `Compact` and has no reason field
// because there is only one way to reach it. Any other state is not a
// compaction, and the only such dispatch is a branch summary, which
// `compaction_notes` has already turned away.
/// Returns compaction cause from operation state.
fn compaction_cause(op_state: OperationState) -> effects.CompactionCause {
  case op_state {
    RunState(phase: Compacting(reason: ThresholdReason, ..), ..) ->
      effects.ThresholdCompaction

    RunState(phase: Compacting(reason: OverflowReason, ..), ..) ->
      effects.OverflowCompaction

    CompactionState(..) -> effects.RequestedCompaction

    // Not a compaction state at all. Unreachable from the only caller,
    // which has a `CompactionPreparation` in hand, and answered rather
    // than asserted away because a wrong word on a notification is a
    // cheaper failure than a halted strand.
    RunState(..) | NavigationState(..) -> effects.RequestedCompaction
  }
}

// Takes the clearance carry, if it belongs to this call. Any other
// carry is discarded with it: a clearance whose dispatch never happened
// has already had its approval marked consumed, and holding the grants
// for a later call would spend them somewhere nobody approved.
/// Extracts clearance grants for matching call.
fn take_cleared(
  state: State,
  step_id: String,
  source_index: Int,
) -> #(List(JsonValue), State) {
  // Extracts grants if cleared entry matches.
  let grants = case state.cleared {
    Some(Cleared(step_id: held_step, source_index: held_index, grants:))
      if held_step == step_id && held_index == source_index
    -> grants
    _ -> []
  }

  #(grants, State(..state, cleared: None))
}

// The step's projection of the strand's branch, from the cache when the
// leaf has not moved and by scanning only the new entries when it has.
//
// The extension reads the entries past the cached leaf's seq, oldest
// first, and joins them on when the oldest of them names the cached leaf
// as its parent and none of them is a compaction. The parent check is
// what makes a rewind or a fork a full rescan rather than a wrong join:
// a leaf that moved anywhere but forward from the cached one yields new
// entries whose oldest parent is not the cached leaf, or no new entries
// at all under a leaf that differs. A compaction among the new entries
// restarts the projection at itself, which is what the full scan's
// stop-at-compaction already expresses.
/// Projects context for the specified leaf entry.
fn project_for(
  state: State,
  leaf: Option(EntryId),
) -> Result(#(hooks.Projected, State), String) {
  // Compares leaf against cached projection.
  case leaf, state.projection {
    None, _ -> Ok(#(hooks.project_from_scan([]), state))
    Some(leaf),
      Some(CachedProjection(
        scan: projection.Cached(leaf: cached_leaf, ..),
        projected:,
      ))
      if leaf == cached_leaf
    -> Ok(#(projected, state))
    Some(leaf), Some(cached) -> {
      use extended <- result.try(extend_scan(state, leaf, cached.scan))

      // Uses extended scan or falls back to full scan.
      case extended {
        Some(newest_first) -> Ok(remember(state, leaf, newest_first))
        None -> full_scan(state, leaf)
      }
    }
    Some(leaf), None -> full_scan(state, leaf)
  }
}

/// Performs full branch scan from leaf.
fn full_scan(
  state: State,
  leaf: EntryId,
) -> Result(#(hooks.Projected, State), String) {
  let q =
    storage.branch_scan(from: leaf)
    |> storage.branch_stop_at_kind(storage.Compaction)
  use newest_first <- result.try(scan(state, q))
  Ok(remember(state, leaf, newest_first))
}

// The entries newer than the cached leaf, joined onto the cache when they
// continue it, or `None` when the branch has to be rescanned.
/// Extends cached scan with newer entries.
fn extend_scan(
  state: State,
  leaf: EntryId,
  cached: projection.Cached,
) -> Result(Option(List(Entry)), String) {
  // Checks if cached scan can be extended.
  case cached.newest_first {
    [] -> Ok(None)
    [newest, ..] -> {
      let q =
        storage.branch_scan(from: leaf)
        |> storage.branch_order(storage.OldestFirst)
        |> storage.branch_cursor(newest.seq)
      use added <- result.try(scan(state, q))
      Ok(projection.join(cached, added))
    }
  }
}

/// Caches a newly computed projection.
fn remember(
  state: State,
  leaf: EntryId,
  newest_first: List(Entry),
) -> #(hooks.Projected, State) {
  let projected = hooks.project_from_scan(newest_first)
  let scan = projection.Cached(leaf:, newest_first:)
  #(
    projected,
    State(..state, projection: Some(CachedProjection(scan:, projected:))),
  )
}

fn scan(state: State, q: storage.BranchScan) -> Result(List(Entry), String) {
  writer.scan_branch(state.writer, q)
  |> result.map_error(fn(error) {
    "context projection failed: " <> describe_read_error(error)
  })
}

// --- the effect reaper -----------------------------------------------------
//
// A strand-actor restart must not leak its live effect processes: the
// exclusivity gate (`tool_may_start`) and the orphan-versus-live decision
// (`resolve_key`) both consult the incarnation-local `live` list, so an
// effect that outlived its incarnation would run *concurrently* with the
// replacement's recovery — a `ReplaySafe` tool re-executed beside its
// still-running first execution, an assistant request retried while the
// original still streams and bills, an `Exclusive` tool started beside
// the previous incarnation's. The fix is a kernel-level ownership chain:
// no effect process may outlive the driver incarnation that dispatched
// it.
//
// Linking effects to the driver directly would force the driver to trap exits,
// entangling supervision shutdown with effect settlement. Each incarnation
// instead owns one reaper: a weft witnessed run, linked to the driver, whose
// ledger every effect adopts itself into before running user-visible work.
// The scope can therefore enumerate every effect that crossed the execution
// boundary, and its pid is the one the drain ledger monitors.
//
// Driver death begins a drain rather than merely broadcasting exit signals.
// The scope traps the driver's exit, asks every adopted effect to stop
// through its own stop capability, and stays alive until every effect — and
// every provider owner an effect published beneath itself — has exited.
// Tool effects use a hard stop; provider effects cancel cooperatively and do
// not exit until the public stream owner has drained. The drain ledger
// remembers all still-live reapers for a logical strand independently of the
// restartable name registry; a replacement driver claims its own reaper,
// then waits for every older one to disappear before it nudges recovery.
// This is the barrier the old timing argument lacked: recovery cannot
// dispatch beside a predecessor that is merely scheduled to die.
//
// A provider owner that exits abnormally is a lost proof, and the run is
// configured to cancel on one: every effect is asked to stop, the scope
// drains, and it exits with weft's lost-proof reason, which the ledger reads
// exactly as it read the old reaper's self-kill.
//
// The ledger claim is made by an *owner* of the scope, never by the driver.
// The ledger installs its monitor when it handles the claim, and a scope
// that had already drained and exited by then would be seen only as
// `noproc` — which the ledger reads as a departure and retires, never as a
// lost drain proof (#171). The old reaper claimed from inside
// itself so its pid could not exit before the monitor existed; here the
// claimant is a leaf owner the scope must wait for, which holds the scope's
// pid alive until the ledger has replied, whatever the driver does meanwhile.

/// Ensures this incarnation holds an active effect reaper, starting and claiming one lazily.
fn ensure_reaper(state: State) -> Result(#(Reaper, State), String) {
  // Reuses the active reaper or starts and claims a new one lazily.
  case state.reaper {
    Some(reaper) -> Ok(#(reaper, state))
    None -> {
      use reaper <- result.map(claim_reaper_scope(
        state.claim_reaper,
        state.strand,
      ))
      #(reaper, State(..state, reaper: Some(reaper)))
    }
  }
}

/// Retires the active reaper once the strand is unoccupied and has no live effects.
fn maybe_retire_reaper(state: State) -> State {
  // Retires the reaper only once the strand is idle with no live effects.
  case state.occupancy, state.live, state.reaper {
    Unoccupied, [], Some(reaper) -> {
      process.send(reaper.release, Nil)
      State(..state, reaper: None)
    }
    _, _, _ -> state
  }
}

/// Spawns a witnessed effect reaper and claims it synchronously in the drain ledger.
@internal
pub fn claim_reaper_scope(
  claim_reaper: fn(String, Option(Pid)) -> List(Pid),
  strand: String,
) -> Result(Reaper, String) {
  let driver = process.self()
  let handoff = process.new_subject()
  let resolution = process.new_subject()
  let run =
    weft.new_prepared([
      weft.managed(fn(ledger) {
        let release = process.new_subject()
        process.send(handoff, #(ledger, release))

        // Parked while an effect-bearing operation is active; receives `Nil`
        // when the strand goes idle with no live effects, or is cancelled on driver exit.
        process.receive_forever(release)
        Ok(Nil)
      }),
    ])
    |> weft.on_failure(weft.CancelSiblings)
    |> weft.start_witnessed

  // The ledger arrives from inside the scope's worker; racing it against the
  // scope's own death keeps this total if something destroys the scope
  // before its first task runs.
  let scope = weft.witness_pid(run)
  let watch = process.monitor(scope)
  let handed =
    process.new_selector()
    |> process.select_map(handoff, Some)
    |> process.select_specific_monitor(watch, fn(_down) { None })
    |> process.selector_receive_forever()
  process.demonitor_process(watch)

  // Verifies that reaper handed over its ledger.
  case handed {
    Some(#(ledger, release)) -> {
      claim_through(ledger, scope, claim_reaper, strand, resolution)

      // Waits for the ledger to acknowledge the claim or releases the scope on error.
      case process.receive_forever(resolution) {
        Ok(Nil) -> Ok(Reaper(run:, ledger: Some(ledger), driver:, release:))
        Error(reason) -> {
          process.send(release, Nil)
          Error(reason)
        }
      }
    }

    // A scope that died before handing its ledger over made no claim and
    // adopted nothing; the driver halts rather than dispatching without a barrier.
    None -> Error("the effect reaper did not start")
  }
}

/// What the parked claimant is told.
type ClaimOrder {
  /// Adopted; make the claim and report the barrier's verdict.
  MakeClaim

  /// The run is cancelling before the claim was made; exit without one.
  ForgoClaim
}

// Spawns the claimant parked, adopts it, and only then releases it to claim.
// Adoption before release is what makes the ordering safe in both
// directions: a driver that dies before the release leaves a claimant the
// scope asks to stand down rather than one that would monitor a corpse
// into the ledger, and a driver that dies during the claim leaves the scope
// waiting on the claimant, whose exit comes only after the ledger's reply.
/// Claims reaper through claimant process.
fn claim_through(
  ledger: weft.Ledger,
  scope: Pid,
  claim_reaper: fn(String, Option(Pid)) -> List(Pid),
  strand: String,
  resolution: Subject(Result(Nil, String)),
) -> Nil {
  let ready = process.new_subject()
  let claimant =
    process.spawn_unlinked(fn() {
      let orders = process.new_subject()
      process.send(ready, orders)

      // Handles claimant order.
      case process.receive_forever(orders) {
        ForgoClaim -> Nil
        MakeClaim -> {
          let resolved =
            claim_reaper(strand, Some(scope))
            |> await_previous_reapers(4000)
          process.send(resolution, resolved)
        }
      }
    })
  let orders = process.receive_forever(ready)
  let stand_down = fn() { process.send(orders, ForgoClaim) }

  // A claimant the scope refused is one the run no longer wants a claim
  // from: the scope has already asked it to stand down through the cancel
  // above, and the driver learns the barrier never opened.
  case weft.adopt_leaf(ledger, owner: claimant, cancel: stand_down) {
    weft.Adopted -> process.send(orders, MakeClaim)
    weft.Refused ->
      process.send(resolution, Error("the effect reaper was already draining"))
  }
}

/// Awaits monitor exit of previous reaper processes.
fn await_previous_reapers(
  previous: List(Pid),
  within_ms: Int,
) -> Result(Nil, String) {
  list.try_each(previous, fn(reaper) {
    let monitor = process.monitor(reaper)
    let down =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(down) { down })
      |> process.selector_receive(within_ms)
    process.demonitor_process(monitor)

    // Checks exit reason of previous reaper.
    case down {
      Ok(process.ProcessDown(reason: process.Normal, ..)) -> Ok(Nil)
      Ok(process.ProcessDown(reason: process.Killed, ..))
      | Ok(process.ProcessDown(reason: process.Abnormal(_), ..))
      | Ok(process.PortDown(..))
      | Error(Nil) -> Error("the previous effect generation did not drain")
    }
  })
}

// A worker adopts itself before running. If the reaper is already gone, or
// is draining and refuses, the worker exits without running. Once adopted,
// the scope has recorded the pid and cannot finish its own drain until this
// worker is dead.
/// Spawns worker process under reaper scope.
fn spawn_effect(
  reaper: Reaper,
  logger: Logger,
  body: fn() -> Nil,
) -> #(Pid, fn() -> Nil) {
  let pid =
    process.spawn_unlinked(fn() {
      let self = process.self()
      adopt_and_run(
        reaper,
        logger,
        owner.EffectWorker,
        fn() { process.kill(self) },
        body,
      )
    })
  #(pid, fn() { process.kill(pid) })
}

// Provider effects receive a cooperative stop because their process is the
// top-level drain witness. Killing it would start cleanup below it while
// allowing the reaper to report completion too early.
/// Spawns provider effect worker with cooperative stop.
fn spawn_provider_effect(
  reaper: Reaper,
  logger: Logger,
  body: fn(Subject(Nil)) -> Nil,
) -> #(Pid, fn() -> Nil) {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      process.send(ready, stop)
      adopt_and_run(
        reaper,
        logger,
        owner.ProviderEffectWorker,
        fn() { process.send(stop, Nil) },
        fn() { body(stop) },
      )
    })
  let stop = process.receive_forever(ready)
  #(pid, fn() { process.send(stop, Nil) })
}

/// Adopts process into reaper and executes body.
fn adopt_and_run(
  reaper: Reaper,
  logger: Logger,
  role: owner.Role,
  stop: fn() -> Nil,
  body: fn() -> Nil,
) -> Nil {
  case reaper.ledger {
    None -> Nil
    Some(ledger) ->
      // Admission is bounded by the scope's monitor inside weft, not a
      // scheduling guess: a live but delayed reaper answers late rather
      // than making this effect disappear without a terminal. An effect is
      // a leaf — its own exit completes it, and the provider owner it may
      // publish is witnessed beneath it, not through it.
      case weft.adopt_leaf(ledger, owner: process.self(), cancel: stop) {
        weft.Adopted -> {
          // The context travels inside `body`; stamping it here also
          // correlates a crash report emitted by this worker process and
          // labels it with its owner and role for the ownership inspector.
          log.adopt(logger, role)
          body()
        }
        weft.Refused -> Nil
      }
  }
}

// The worker publishes the stream's transitive owner before it waits for one
// byte. This acknowledgement transfers the restart barrier to the reaper. If
// the reaper is already draining, ownership stays here: cancel and wait before
// this worker is allowed to exit — and the scope retains the owner anyway, so
// a worker that dies before cleanup finishes still leaves a witness behind.
// The owner is published beneath this effect, so the effect's exit is what
// asks the stream to cancel: a crashed effect cannot orphan its request.
/// Registers provider stream owner with reaper.
fn track_provider_owner(reaper: Reaper, handle: stream.StreamHandle) -> Bool {
  case handle.owner, reaper.ledger {
    _owner, None -> False

    // A handle with no asynchronous work has nothing to witness; the only
    // question is whether a driver is still there to consume the result.
    None, Some(_ledger) -> process.is_alive(reaper.driver)
    Some(owner), Some(ledger) ->
      case
        weft.adopt_under(ledger, parent: process.self(), owner:, cancel: fn() {
          stream.cancel(handle)
        })
      {
        weft.Adopted -> True
        weft.Refused -> False
      }
  }
}

/// Spawns provider worker process.
fn spawn_provider(
  state: State,
  token: EffectToken,
  configuration: StrandConfiguration,
  spec: effects.RequestSpec,
) -> Result(State, String) {
  use #(reaper, state) <- result.try(ensure_reaper(state))
  let parent = state.internal
  let driver = process.self()
  let surface = state.effects.provider

  // The worker needs restart custody, not the driver's cached conversation or
  // sibling tool closures. Project the handle before crossing the spawn boundary.
  let logger = step_logger(state, token)
  log.debug(logger, "effect.dispatched", [
    field.text(key: "kind", value: effect_kind(token)),
    field.text(key: "model", value: configuration.model.model_id),
  ])
  let #(pid, stop) =
    spawn_provider_effect(reaper, logger, fn(stop) {
      let provider_custodian.Prepared(handle:, begin:) =
        provider_custodian.prepare(surface, spec)
      let drain = stream.watch_drain(handle)

      // Tracks provider stream owner with reaper.
      case track_provider_owner(reaper, handle) {
        False -> {
          stream.cancel(handle)
          require_provider_drain(drain)
        }
        True -> {
          begin()

          // Awaits provider terminal response.
          case
            await_provider(
              handle,
              stop,
              driver,
              effects.failure_observation(
                spec,
                stream.RuntimeSource,
                stream.TerminalResponse,
                effects.provider_timeout_ms(surface),
                provider_cancel_grace_ms,
              ),
            )
          {
            None -> stream.release_drain(drain)
            Some(terminal) -> {
              // The terminal and the owner drain are separate facts. Keeping
              // this effect private until the public owner exits prevents both
              // the current driver and a replacement from dispatching beside
              // the old subtree.
              require_provider_drain(drain)
              wake(parent, ProviderDone(token:, terminal:))
            }
          }
        }
      }
    })
  let monitor = process.monitor(pid)
  Ok(
    State(..state, live: [
      Live(token:, pid:, stop:, monitor:, configuration:, call: None, hint: ""),
      ..state.live
    ]),
  )
}

// The cancellation grace is an acknowledgement window, not another provider
// timeout. A request owner normally answers immediately after it has handed
// cancellation to its active transport; the short bound keeps a broken owner
// from delaying the strand after the original wait has already expired.
// `Some(terminal)` belongs to a still-live driver. `None` means driver death
// transferred the only remaining obligation to the reaper's owner monitor, so
// this effect exits without fabricating or forwarding an outcome.
const provider_cancel_grace_ms = 2000

/// Awaits provider stream outcome.
fn await_provider(
  handle: stream.StreamHandle,
  stop: Subject(Nil),
  driver: Pid,
  context: stream.FailureObservation,
) -> Option(stream.StreamEvent) {
  let deadline = process.new_subject()
  let deadline_timer =
    process.send_after(
      deadline,
      option.unwrap(context.request_timeout_ms, 0),
      Nil,
    )
  let selector =
    process.new_selector()
    |> process.select_map(handle.events, ProviderStream)
    |> process.select_map(stop, fn(_nil) { StopProvider })
    |> process.select_map(deadline, fn(_nil) { ProviderDeadline })
  await_provider_selected(
    selector,
    handle,
    stop,
    driver,
    deadline_timer,
    context,
  )
}

// Retain one selector carrying one scheduled deadline across every delta. A
// per-receive timeout would turn ordinary stream activity into a lease which a
// broken endpoint could renew forever without ever settling the operation.
/// Selects on provider stream events or deadline.
fn await_provider_selected(
  selector: process.Selector(ProviderWaitEvent),
  handle: stream.StreamHandle,
  stop: Subject(Nil),
  driver: Pid,
  deadline_timer: Timer,
  context: stream.FailureObservation,
) -> Option(stream.StreamEvent) {
  // Dispatches on provider stream event or deadline.
  case process.selector_receive_forever(selector) {
    ProviderStream(stream.Delta(..)) ->
      await_provider_selected(
        selector,
        handle,
        stop,
        driver,
        deadline_timer,
        context,
      )
    ProviderStream(stream.Settled(..) as terminal)
    | ProviderStream(stream.Failed(..) as terminal) -> {
      retire_provider_deadline(deadline_timer)
      Some(stream.contextual_event(terminal, context))
    }
    StopProvider -> {
      retire_provider_deadline(deadline_timer)
      stream.cancel(handle)

      // Verifies driver liveness during provider stop.
      case process.is_alive(driver) {
        True ->
          await_provider_cancel(
            handle,
            stop,
            driver,
            stream.FailureObservation(..context, cause: stream.ExplicitStop),
          )

        // The reaper sent this stop after observing the driver's Down. No
        // caller remains to consume a terminal, and the reaper independently
        // retains `handle.owner`, so exiting transfers teardown to that
        // monitor instead of spending a grace interval on discarded output.
        False -> None
      }
    }
    ProviderDeadline -> {
      retire_provider_deadline(deadline_timer)
      stream.cancel(handle)
      await_provider_cancel(
        handle,
        stop,
        driver,
        stream.FailureObservation(..context, cause: stream.RequestDeadline),
      )
    }
    ProviderCancelExpired -> {
      retire_provider_deadline(deadline_timer)
      Some(stream.contextual_event(
        stream.Failed(
          error: stream.CancellationUnconfirmed,
          accounting: accounting.from_usage(accounting.unknown_usage(
            usage_evidence.Other,
          )),
        ),
        context,
      ))
    }
  }
}

// A provider may settle long before its deadline. Cancelling that timer here
// prevents completed effects from leaving timer resources and stale messages
// behind while the effect process publishes and drains its result.
fn retire_provider_deadline(timer: Timer) -> Nil {
  let _cancelled = process.cancel_timer(timer)
  Nil
}

/// Awaits provider cancellation response.
fn await_provider_cancel(
  handle: stream.StreamHandle,
  stop: Subject(Nil),
  driver: Pid,
  context: stream.FailureObservation,
) -> Option(stream.StreamEvent) {
  let deadline = process.new_subject()
  let _timer = process.send_after(deadline, provider_cancel_grace_ms, Nil)
  let selector =
    process.new_selector()
    |> process.select_map(handle.events, ProviderStream)
    |> process.select_map(stop, fn(_nil) { StopProvider })
    |> process.select_map(deadline, fn(_nil) { ProviderCancelExpired })
  await_provider_cancel_selected(selector, driver, context)
}

// This loop retains the selector carrying the one scheduled deadline. Late
// deltas are discarded without refreshing the grace period, so a noisy or
// broken transport cannot keep an effect live forever after cancellation.
/// Selects on cancellation events or grace expiration.
fn await_provider_cancel_selected(
  selector: process.Selector(ProviderWaitEvent),
  driver: Pid,
  context: stream.FailureObservation,
) -> Option(stream.StreamEvent) {
  // Dispatches on provider stream event or deadline.
  case process.selector_receive_forever(selector) {
    ProviderStream(stream.Delta(..)) ->
      await_provider_cancel_selected(selector, driver, context)
    ProviderStream(stream.Settled(..) as terminal)
    | ProviderStream(stream.Failed(..) as terminal) ->
      Some(stream.contextual_event(terminal, context))
    StopProvider ->
      case process.is_alive(driver) {
        True -> {
          Some(stream.contextual_event(
            stream.Failed(
              error: stream.CancellationUnconfirmed,
              accounting: accounting.from_usage(accounting.unknown_usage(
                usage_evidence.Other,
              )),
            ),
            context,
          ))
        }
        False -> None
      }
    ProviderCancelExpired ->
      Some(stream.contextual_event(
        stream.Failed(
          error: stream.CancellationUnconfirmed,
          accounting: accounting.from_usage(accounting.unknown_usage(
            usage_evidence.Other,
          )),
        ),
        context,
      ))
    ProviderDeadline ->
      Some(stream.contextual_event(
        stream.Failed(
          error: stream.CancellationUnconfirmed,
          accounting: accounting.from_usage(accounting.unknown_usage(
            usage_evidence.Other,
          )),
        ),
        context,
      ))
  }
}

// The reaper can safely retire this effect only after the provider owner's
// normal Down proves its whole registered subtree drained. An abnormal Down
// must remain abnormal at this boundary so the enclosing reaper cannot mistake
// lost ownership for a completed effect.
fn require_provider_drain(witness: stream.DrainWitness) -> Nil {
  case stream.await_drain_forever(witness) {
    stream.Drained -> Nil
    stream.TimedOut | stream.ProofLost -> process.kill(process.self())
  }
}

/// Spawns tool execution worker.
fn spawn_tool(
  state: State,
  token: EffectToken,
  configuration: StrandConfiguration,
  run: effects.ToolRun,
  hint: String,
) -> Result(State, String) {
  let runner = state.effects.tools.run
  spawn_tool_worker(state, token, configuration, run, hint, fn() {
    ToolDone(token:, outcome: runner(run))
  })
}

// The recovery twin of `spawn_tool`: the same monitored, reaper-adopted
// worker registered under the call's own `ToolEffect` token, so `KeyWait`,
// `has_live_tool` and the abort path treat it as the tool it stands in for.
// What differs is the question the worker asks and the message it reports.
/// Spawns recovery worker for orphaned tool.
fn spawn_recovery(
  state: State,
  token: EffectToken,
  configuration: StrandConfiguration,
  run: effects.ToolRun,
  recover: fn(effects.ToolRun) -> effects.Recovery,
) -> Result(State, String) {
  spawn_tool_worker(state, token, configuration, run, "", fn() {
    ToolRecovered(token:, recovery: recover(run), replay: run.replay)
  })
}

// `work` runs on the worker, and its message is the worker's only report.
// A worker that dies first reports through the monitor instead, as an
// ordinary tool effect exit.
/// Spawns and monitors tool worker process.
fn spawn_tool_worker(
  state: State,
  token: EffectToken,
  configuration: StrandConfiguration,
  run: effects.ToolRun,
  hint: String,
  work: fn() -> Message,
) -> Result(State, String) {
  use #(reaper, state) <- result.try(ensure_reaper(state))
  let parent = state.internal
  let call = run.call
  let logger = step_logger(state, token)
  log.debug(logger, "effect.dispatched", [
    field.text(key: "kind", value: effect_kind(token)),
    field.text(key: "tool", value: run.call.name),
    field.flag(key: "replay", value: run.replay == operation.ReplaySafe),
  ])
  let #(pid, stop) = spawn_effect(reaper, logger, fn() { wake(parent, work()) })
  let monitor = process.monitor(pid)
  Ok(
    State(..state, live: [
      Live(
        token:,
        pid:,
        stop:,
        monitor:,
        configuration:,
        call: Some(call),
        hint:,
      ),
      ..state.live
    ]),
  )
}

// --- loading and validation (spec §3.1) -----------------------------------

/// Loads strand state and registers.
fn load(state: State) -> Result(LoadOutcome, String) {
  use strand_cell <- result.try(read_decoded(
    state,
    register.StrandState,
    state.strand,
    codec.decode_strand_state,
  ))

  // Checks if strand state is present.
  case strand_cell {
    None -> Error("strand.state is missing for strand " <> state.strand)
    Some(#(strand_state_seq, strand_state)) ->
      case strand_state.current_operation {
        None -> Ok(Idle)
        Some(op_id) ->
          load_operation(state, op_id, strand_state, strand_state_seq)
      }
  }
}

/// Loads active operation registers and preparation.
fn load_operation(
  state: State,
  op_id: OpId,
  strand_state: StrandState,
  strand_state_seq: Seq,
) -> Result(LoadOutcome, String) {
  let op_key = ids.op_id_to_string(op_id)
  use meta_cell <- result.try(read_decoded(
    state,
    register.OpMeta,
    op_key,
    codec.decode_operation,
  ))
  use state_cell <- result.try(read_decoded(
    state,
    register.OpState,
    op_key,
    codec.decode_state,
  ))
  use configuration_cell <- result.try(read_decoded(
    state,
    register.StrandConfig,
    state.strand,
    codec.decode_configuration,
  ))
  use leaf_cell <- result.try(read_leaf(state))

  // Validates presence of operation registers.
  case meta_cell, state_cell, configuration_cell {
    None, _, _ | _, None, _ ->
      Error("strand.state names an operation whose registers are missing")
    _, _, None -> Error("strand.config is missing for strand " <> state.strand)
    Some(#(_, op)),
      Some(#(op_state_seq, op_state)),
      Some(#(configuration_seq, configuration))
    -> {
      use Nil <- result.try(validate_meta(state, op, op_id))
      use spent <- result.try(load_tokens(state, op.id))
      use batch_source <- result.try(load_batch_source(state, op_state))
      use deferred_source <- result.try(load_deferred_source(state, op_state))
      use pending <- result.try(load_pending_for(state, op, op_state))
      use tool_args_keys <- result.try(list_keys(
        state,
        register.OpToolArgs,
        op_key,
      ))
      use #(preparation, preparation_keys) <- result.try(load_preparation(
        state,
        op_key,
      ))
      Ok(
        Open(Loaded(
          op:,
          op_state:,
          op_state_seq:,
          spent:,
          strand_state:,
          strand_state_seq:,
          leaf: leaf_cell,
          configuration:,
          configuration_seq:,
          batch_source:,
          deferred_source:,
          preparation:,
          pending:,
          tool_args_keys:,
          preparation_keys:,
        )),
      )
    }
  }
}

/// Validates operation metadata.
fn validate_meta(
  state: State,
  op: Operation,
  op_id: OpId,
) -> Result(Nil, String) {
  case op.id == op_id, op.strand == state.strand {
    True, True -> Ok(Nil)
    False, _ -> Error("op.meta id disagrees with strand.state")
    _, False -> Error("op.meta names a different strand")
  }
}

// The batch's source assistant message is required whenever the phase is
// Tools; a missing or non-assistant entry is terminal corruption.
/// Loads tool batch source assistant message.
fn load_batch_source(
  state: State,
  op_state: OperationState,
) -> Result(Option(AgentMessage), String) {
  // Checks if operation is in tools phase.
  case op_state {
    RunState(phase: Tools(batch:), ..) -> {
      use message <- result.try(entry_message(state, batch.assistant_entry))
      message
      |> option.to_result("the tool batch's source assistant entry is missing")
      |> result.map(Some)
    }
    _ -> Ok(None)
  }
}

/// Loads deferred source handle.
fn load_deferred_source(
  state: State,
  op_state: OperationState,
) -> Result(Option(DeferredHandle), String) {
  // Extracts source entry id from deferred phase.
  let source = case op_state {
    RunState(
      phase: AwaitingDeferred(deferred: DeferredSuspended(source_entry:, ..)),
      ..,
    ) -> Some(source_entry)
    RunState(
      phase: AwaitingDeferred(deferred: DeferredEffectPending(source_entry:, ..)),
      ..,
    ) -> Some(source_entry)
    _ -> None
  }

  // Loads message from deferred source entry.
  case source {
    None -> Ok(None)
    Some(entry_id) -> {
      use message <- result.try(entry_message(state, entry_id))

      // Extracts deferred handle from message.
      case message {
        Some(AssistantMessage(deferred: Some(handle), ..)) -> Ok(Some(handle))
        Some(_) | None -> Error("the deferred source entry carries no handle")
      }
    }
  }
}

/// Reads message from entry id.
fn entry_message(
  state: State,
  id: EntryId,
) -> Result(Option(AgentMessage), String) {
  use found <- result.try(
    writer.get_entries(state.writer, [id])
    |> result.map_error(describe_read_error),
  )

  // Extracts message from found entry.
  case dict.get(found, id) {
    Error(Nil) -> Ok(None)
    Ok(entry.MessageEntry(message:, ..)) -> Ok(Some(message))
    Ok(_) -> Ok(None)
  }
}

// Only a run dereferences pending payloads. Inbox IDs and staged tool
// results are the complete set the planner can place; drained abort IDs
// are deleted at termination without decoding their payloads.
/// Loads pending entries relevant to operation intent.
fn load_pending_for(
  state: State,
  op: Operation,
  op_state: OperationState,
) -> Result(Dict(String, PendingEntry), String) {
  // Structural intents never dereference pending entries.
  case op.intent, op_state {
    RunIntent(..), RunState(inbox:, phase:, ..) -> {
      // Only ready tool outcomes have a staged result to place.
      let staged = case phase {
        Tools(batch:) ->
          list.filter_map(batch.calls, fn(call) {
            case call {
              CallOutcomeReady(result_entry:, ..) -> Ok(result_entry)
              _ -> Error(Nil)
            }
          })
        _ -> []
      }

      let pending_ids =
        list.flatten([inbox.steer, inbox.follow_up, inbox.writes, staged])
      let keys = list.map(pending_ids, ids.entry_id_to_string)
      use cells <- result.try(
        writer.get_registers_batched(state.writer, register.PendingEntry, keys)
        |> result.map_error(describe_read_error),
      )
      list.try_fold(keys, dict.new(), fn(pending, key) {
        let cell = dict.get(cells, key) |> option.from_result

        // Missing IDs stay absent so the planner reports its usual corruption.
        case cell {
          None -> Ok(pending)
          Some(storage.Register(value:, ..)) -> {
            use payload <- result.try(
              codec.decode_pending_entry(value.payload)
              |> result.map_error(corruption.describe),
            )
            Ok(dict.insert(pending, key, payload))
          }
        }
      })
    }
    RunIntent(..), _ | CompactionIntent(..), _ | NavigationIntent(..), _ ->
      Ok(dict.new())
  }
}

/// Loads structural preparation registers.
fn load_preparation(
  state: State,
  prefix: String,
) -> Result(#(Option(StructuralPreparation), List(String)), String) {
  // The listing already transfers decoded values from the writer. Reuse its
  // first payload rather than reading and decoding a large preparation twice.
  // Keep every listed key for terminal cleanup, in the backend's original order.
  use cells <- result.try(
    writer.list_registers(state.writer, register.OpPreparation, Some(prefix))
    |> result.map_error(describe_read_error),
  )
  let keys = list.map(cells, fn(pair) { pair.0 })

  // Decodes preparation from first listed cell.
  case cells {
    [] -> Ok(#(None, keys))
    [#(_, storage.Register(value:, ..)), ..] -> {
      use preparation <- result.map(
        codec.decode_preparation(value.payload)
        |> result.map_error(corruption.describe),
      )
      #(Some(preparation), keys)
    }
  }
}

/// Lists keys matching prefix.
fn list_keys(
  state: State,
  ns: register.RegisterNs,
  prefix: String,
) -> Result(List(String), String) {
  case writer.list_registers(state.writer, ns, Some(prefix)) {
    Ok(cells) -> Ok(list.map(cells, fn(pair) { pair.0 }))
    Error(error) -> Error(describe_read_error(error))
  }
}

/// Reads and decodes register value.
fn read_decoded(
  state: State,
  ns: register.RegisterNs,
  key: String,
  decode: fn(JsonValue) -> Result(payload, corruption.CorruptionReport),
) -> Result(Option(#(Seq, payload)), String) {
  case writer.get_register(state.writer, ns, key) {
    Error(error) -> Error(describe_read_error(error))
    Ok(None) -> Ok(None)
    Ok(Some(storage.Register(value:, seq:))) ->
      case decode(value.payload) {
        Ok(payload) -> Ok(Some(#(seq, payload)))
        Error(report) -> Error(corruption.describe(report))
      }
  }
}

/// Reads strand leaf entry id.
fn read_leaf(state: State) -> Result(Option(EntryId), String) {
  case writer.get_register(state.writer, register.StrandLeaf, state.strand) {
    Error(error) -> Error(describe_read_error(error))
    Ok(None) -> Error("strand.leaf is missing for strand " <> state.strand)
    Ok(Some(storage.Register(value:, ..))) ->
      case register.read_leaf(value) {
        Ok(leaf) -> Ok(leaf)
        Error(report) -> Error(corruption.describe(report))
      }
  }
}

// Whether a call of the named tool may start now, given the live tool
// effects: an `Exclusive` tool starts only alone, and nothing starts
// beside a live `Exclusive` tool. With no live tool effects the answer
// is always yes, so sequential batches are unaffected.
/// Checks if a tool call is permitted to start concurrently.
fn tool_may_start(state: State, name: String) -> Bool {
  let mode = state.effects.tools.execution_mode
  let live_tools =
    list.filter_map(state.live, fn(live) {
      case live.token, live.call {
        ToolEffect(..), Some(call) -> Ok(call.name)
        _, _ -> Error(Nil)
      }
    })

  // Checks tool execution mode against running tools.
  case live_tools {
    [] -> True
    running ->
      mode(name) == effects.ConcurrentExecution
      && list.all(running, fn(other) {
        mode(other) == effects.ConcurrentExecution
      })
  }
}

// Clearance for one planned call: select the approvals attributed to
// *exactly this call* and to the action it would run, consume them, and
// only then clear through the tool surface with the grants the
// consumption actually won.
//
// Three rules matter here, all security boundaries (design §5.3):
//
// - **Attribution before anything.** An approval names the exact
//   `{operation, strand, step, source index, call id}` its denial was
//   raised for; a clearance loads only its own approvals, so a grant a
//   human approved for one call can never widen a different call, on
//   this strand or any other. Unscoped records match nothing — failing
//   to widen is the safe direction.
// - **The action, not only the call.** A scope says which call may spend
//   an approval and nothing about what a person read before saying yes.
//   The record carries a digest of the arguments they were shown, so the
//   grant goes only to a call which digests the same. An approval passed
//   over here is not lost: if the broker refuses the call, the client
//   claims the record and asks again about the arguments that would run.
// - **Consume before clearing.** The capability is *exercised* the
//   moment `tools.clear` composes the grants into policy, so the CAS
//   that enforces "one re-execution per approval" must win before that
//   moment, not after it. A lost CAS (a concurrent decision or an
//   explicit consume won the record) drops that record's grants and the
//   clearance proceeds under whatever remains — usually the base policy
//   — instead of dispatching under a grant somebody else already spent.
//   A crash between the consumption commit and the dispatch spends the
//   approval without an execution: fail-safe, never a silent widening.
/// Clears a tool call with the approvals bound to it and to its arguments.
fn clear_tool_call(
  state: State,
  loaded: Loaded,
  operation: OpId,
  step_id: String,
  source_index: Int,
  call: ToolCall,
  now: Int,
) -> KeyResolution {
  use approved <- or_key_halt(approved_escalations(state))
  let scope =
    escalation.CallScope(
      operation:,
      strand: state.strand,
      step_id:,
      source_index:,
      call_id: call.id,
    )
  let matching =
    list.filter(approved, fn(cell) {
      let #(_seq, record) = cell

      // The digest costs a hash of the whole arguments, so only a record
      // already scoped to this call pays for one.
      escalation.scoped_to(record, scope)
      && escalation.bound_to(
        record,
        state.effects.tools.action_digest(call.arguments),
      )
    })
  use grants <- or_key_halt(consume_escalations(state, matching))

  // Clears tool call through effect surface.
  case
    state.effects.tools.clear(effects.ClearanceQuery(
      operation:,
      step_id:,
      source_index:,
      call:,
      configuration: loaded.configuration,
      grants:,
    ))
  {
    effects.Cleared(effective_arguments:, replay:) ->
      KeyCleared(
        observation: planner.ObservedToolCleared(
          source_index:,
          effective_arguments:,
          replay:,
        ),
        cleared: Cleared(
          step_id:,
          source_index:,
          grants: grants_for_arguments(state, grants, call, effective_arguments),
        ),
      )
    effects.ClearanceRefused(reason:) ->
      KeyObservation(planner.ObservedToolRefused(
        source_index:,
        result: synthetic_tool_error(call, reason, now),
        ending: planner.RefusalContinues,
      ))
  }
}

// A clearance may hand back other arguments than it was asked about: a
// `PreToolUse` hook rewrites a call this way. The grants were won for the
// arguments the call arrived with, so a rewrite that changes the action
// leaves them behind. They are already consumed, which costs a person one
// more question and never runs an action they did not see.
/// Keeps consumed grants only for the action they were approved for.
fn grants_for_arguments(
  state: State,
  grants: List(JsonValue),
  call: ToolCall,
  effective_arguments: JsonValue,
) -> List(JsonValue) {
  let digest = state.effects.tools.action_digest

  // Most clearances carry no grant, and those never pay for a hash.
  case grants {
    [] -> []
    [_, ..] ->
      case digest(effective_arguments) == digest(call.arguments) {
        True -> grants
        False -> []
      }
  }
}

// The session's approved, unconsumed escalations with the seqs their
// consumption commits must expect. Corrupt records fault the strand —
// they are durable state, and partial trust is a bug class.
/// Lists approved escalations from storage.
fn approved_escalations(
  state: State,
) -> Result(List(#(Seq, escalation.Escalation)), String) {
  use cells <- result.try(
    writer.list_registers(
      state.writer,
      register.FactCustom,
      Some(escalation.key_prefix),
    )
    |> result.map_error(describe_read_error),
  )
  cells
  |> list.try_map(fn(pair) {
    let #(_key, storage.Register(value:, seq:)) = pair
    escalation.decode(value.payload)
    |> result.map(fn(record) { #(seq, record) })
    |> result.map_error(corruption.describe)
  })
  |> result.map(
    list.filter(_, fn(cell) {
      let #(_seq, record) = cell
      record.status == escalation.Approved
    }),
  )
}

// Marks each passed escalation consumed, CAS-guarded by the seq it was
// read at, and returns the grants of exactly the records whose
// consumption commit *won*. A stale expectation means a concurrent
// decision won the record — an explicit consume, a rejection, another
// clearance — so that record's grants are dropped rather than used: the
// caller clears with only the grants it durably owns, which is what
// makes one approval worth at most one widened execution.
/// Commits consumption of matching approved escalations.
fn consume_escalations(
  state: State,
  matching: List(#(Seq, escalation.Escalation)),
) -> Result(List(JsonValue), String) {
  list.try_fold(matching, [], fn(won, cell) {
    let #(seq, record) = cell
    let key = escalation.register_key(record.id)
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
        expected: [
          tx.Expect(ns: register.FactCustom, key:, seq: option.Some(seq)),
        ],
      )

    // Commits consumption of escalation record.
    case writer.commit(state.writer, plan_tx) {
      Ok(_) -> Ok(list.append(won, record.grants))
      Error(writer.Unavailable) -> Error("the session writer is unavailable")
      Error(writer.Underlying(tx.StaleExpectation(..))) -> Ok(won)
      Error(writer.Underlying(tx.Corruption(report:))) ->
        Error(corruption.describe(report))
      Error(writer.Underlying(tx.Faulted(reason:))) -> Error(reason)
      Error(writer.Underlying(tx.LeaseLost(held_by:))) ->
        Error(tx.describe_lease_loss(held_by))
    }
  })
}

/// Reads persisted tool arguments for replay.
fn read_tool_arguments(state: State, key: String) -> Result(JsonValue, String) {
  case writer.get_register(state.writer, register.OpToolArgs, key) {
    Error(error) -> Error(describe_read_error(error))
    Ok(None) -> Error("a safe replay named absent tool arguments: " <> key)
    Ok(Some(storage.Register(value:, ..))) -> Ok(value.payload)
  }
}

/// Assembles inputs for planner next action.
fn build_inputs(
  state: State,
  loaded: Loaded,
  observation: Observation,
  now: Int,
  projected: hooks.Projected,
) -> planner.PlannerInputs {
  planner.PlannerInputs(
    now:,
    generator: ids.generator(
      clock.fixed(at: now),
      seed: state.effects.entropy(),
    ),
    op_state_seq: loaded.op_state_seq,
    strand_state: loaded.strand_state,
    strand_state_seq: loaded.strand_state_seq,
    leaf: loaded.leaf,
    configuration: loaded.configuration,
    configuration_seq: loaded.configuration_seq,
    stream_options: state.stream_options,
    retry_policy: state.retry_policy,
    pending: loaded.pending,
    // Custom-entry projectors are WP-C-full (M3): none are registered.
    projected_custom_types: [],
    batch_source: loaded.batch_source,
    deferred_source: loaded.deferred_source,
    preparation: loaded.preparation,
    tool_args_keys: loaded.tool_args_keys,
    preparation_keys: loaded.preparation_keys,
    threshold: checkpoint_threshold(state, loaded, projected),
    poll_permit: state.poll_permit,
    observation:,
  )
}

/// Supplies the planner's threshold input at the boundary where it can be used.
fn checkpoint_threshold(
  state: State,
  loaded: Loaded,
  projected: hooks.Projected,
) -> planner.ThresholdStatus {
  // Only a running checkpoint can enter the planner's threshold step.
  // Keep the hook on every such pass. The planner still orders inbox work
  // and tracks whether this trigger has already been checked.
  case loaded.op_state, loaded.op.intent {
    RunState(control: operation.Running, phase: operation.Checkpoint(..), ..),
      RunIntent(..)
    ->
      state.effects.hooks.threshold(effects.ThresholdQuery(
        operation: loaded.op.id,
        strand: state.strand,
        messages: projected.messages,
        carried: projected.carried,
        previous_summary: projected.previous_summary,
      ))
    RunState(..), _ | CompactionState(..), _ | NavigationState(..), _ ->
      planner.ThresholdNotExceeded
  }
}

// --- small helpers --------------------------------------------------------

/// Extracts source tool call from batch.
fn source_call(loaded: Loaded, source_index: Int) -> Result(ToolCall, String) {
  case loaded.batch_source {
    None -> Error("a tool key was resolved without a batch source message")
    Some(AssistantMessage(content:, ..)) ->
      case
        content
        |> list.drop(source_index)
        |> list.first
      {
        Ok(AssistantToolCall(call:)) -> Ok(call)
        Ok(_) | Error(Nil) -> Error("no tool call at the batch's source index")
      }
    Some(_) -> Error("the batch source entry is not an assistant message")
  }
}

/// Formats synthetic error message for tool failure.
fn synthetic_tool_error(
  call: ToolCall,
  reason: String,
  now: Int,
) -> AgentMessage {
  ToolResultMessage(
    tool_call_id: call.id,
    tool_name: call.name,
    content: [ToolResultText(text: reason, text_signature: None)],
    details: None,
    usage: None,
    added_tool_names: None,
    is_error: True,
    timestamp: now,
  )
}

fn has_live(state: State, token: EffectToken) -> Bool {
  list.any(state.live, fn(live) { live.token == token })
}

/// Checks if a live tool effect is active.
fn has_live_tool(state: State, operation: OpId, step_id: String) -> Bool {
  list.any(state.live, fn(live) {
    case live.token {
      ToolEffect(operation: op, step_id: step, ..) ->
        op == operation && step == step_id
      _ -> False
    }
  })
}

/// Extracts and demonitors a live effect entry by token.
fn take_live(state: State, token: EffectToken) -> Option(#(Live, State)) {
  // Looks up live effect matching token.
  case list.find(state.live, fn(live) { live.token == token }) {
    Error(Nil) -> None
    Ok(live) -> {
      process.demonitor_process(monitor: live.monitor)
      Some(#(live, remove_live(state, token)))
    }
  }
}

fn remove_live(state: State, token: EffectToken) -> State {
  State(
    ..state,
    live: list.filter(state.live, fn(live) { live.token != token }),
  )
}

fn push_observation(state: State, observation: Observation) -> State {
  State(..state, observations: list.append(state.observations, [observation]))
}

fn push_observation_front(state: State, observation: Observation) -> State {
  State(..state, observations: [observation, ..state.observations])
}

fn pop_observation(state: State) -> #(Observation, State) {
  case state.observations {
    [] -> #(NoObservation, state)
    [first, ..rest] -> #(first, State(..state, observations: rest))
  }
}

fn read_clock(state: State) -> #(Int, State) {
  let #(now, clock) = clock.read(state.clock)
  #(now, State(..state, clock:))
}

fn describe_read_error(error: writer.Failure(storage.StorageError)) -> String {
  case error {
    writer.Unavailable -> "the session writer is unavailable"
    writer.Underlying(error) -> describe_storage_error(error)
  }
}

/// Formats storage error into diagnostic string.
fn describe_storage_error(error: storage.StorageError) -> String {
  case error {
    storage.CorruptRow(report:) -> corruption.describe(report)
    storage.UnknownEntry(id:) -> "unknown entry " <> ids.entry_id_to_string(id)
    storage.BackendFault(reason:) -> reason
    storage.RegisterReadLimitExceeded(limit: _) ->
      "register read limit exceeded"
    storage.HandleClosed -> "storage handle closed"
  }
}

fn int_max(a: Int, b: Int) -> Int {
  case a > b {
    True -> a
    False -> b
  }
}

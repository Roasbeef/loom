//// The effect seam: everything the strand driver does to the world,
//// injected as one record.
////
//// For M1 the runtime does not wire the real broker, tools, or provider
//// network — effects are injected. Production wiring (the M2 integration
//// task) fills this record with the real provider gateway, the
//// ToolBroker, and the tool registry; tests fill it with scripted fakes.
//// The provider surface is type-compatible with `provider/stream`'s
//// `StreamHandle` contract (zero or more deltas, exactly one terminal). Its
//// production variant separates preparation from begin so the runtime can
//// publish the provider owner to its reaper before work crosses the seam;
//// immediate in-memory fakes retain the smaller synchronous constructor.
//// The tool-runner shape is modeled on the broker's `clear_call`
//// settlement events without depending on the broker package: the M2
//// integration adapts `broker.CallOutcome` into `ToolOutcome` here.
////
//// Also here: the retryability bridge (spec-gaps WP-D item 3). The
//// machine reads the adapter's retryable judgment from
//// `raw_stop_reason == "retryable"`; `settle_failure` encodes a
//// `ProviderError` into that convention using `provider/retry.classify`.

import core/accounting
import core/clock.{type Clock}
import core/entry.{type UsageRow}
import core/ids.{type EntryId, type OpId}
import core/json.{type JsonValue}
import core/message.{
  type AgentMessage, type DeferredHandle, type ToolCall, AssistantMessage,
  Errored,
}
import gleam/erlang/process.{type Subject, type Timer}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import machine/operation.{type ReplayPolicy, type StructuralPreparation}
import machine/planner.{
  type ModelResolution, type PreparationOutcome, type RequestAdmission,
  type StructuralVerdict, type SummaryProgress, type ThresholdStatus, Admitted,
  EmptyPreparation, ModelResolved, SummaryProduced, ThresholdNotExceeded,
  VerdictDeclined,
}
import machine/strand.{type StrandConfiguration}
import provider/retry
import provider/stream.{
  type PreparedStream, type ProviderError, type StreamHandle,
}

/// One provider request as the driver dispatches it. The variants mirror
/// the machine's provider-shaped effect intents; production wiring maps
/// them onto `gateway.request`, fakes script terminals directly.
///
/// Constructor invariants: `context` is the projected provider context
/// (oldest first, already filtered by the standard drop rules);
/// `configuration` is the captured identity snapshot from the intent, not
/// the strand's current configuration.
pub type RequestSpec {
  /// An ordinary assistant generation attempt.
  GenerationRequest(
    operation: OpId,
    step_id: String,
    attempt: Int,
    /// The entry reserved by the durable intent for this response.
    response_entry: EntryId,
    configuration: StrandConfiguration,
    context: List(AgentMessage),
    stream_options: JsonValue,
  )

  /// One deferred-response poll against the newest source handle.
  PollRequest(
    operation: OpId,
    step_id: String,
    poll: Int,
    /// The entry reserved by the durable intent for this poll response.
    response_entry: EntryId,
    handle: DeferredHandle,
    configuration: StrandConfiguration,
    stream_options: JsonValue,
  )

  /// One nested structural-summary request.
  SummaryRequest(
    operation: OpId,
    task_id: String,
    attempt: Int,
    request_index: Int,
    preparation: Option(StructuralPreparation),
    configuration: StrandConfiguration,
    stream_options: JsonValue,
    /// Attributed blocks a `compaction_note` hook asked to have placed
    /// at the end of the summarizer's input, already rendered and
    /// already fenced by whoever produced them. The dispatching driver
    /// fills this from `Hooks.compaction_note`; every other request
    /// spec carries none because no other request has a note to carry.
    notes: List(String),
  )
}

/// Captures local request identity and bounds without inspecting prompt content.
///
/// ## Examples
///
/// ```gleam
/// // effects.failure_observation(spec, stream.RuntimeSource, stream.RequestDeadline, 1000, 2000)
/// ```
@internal
pub fn failure_observation(
  spec: RequestSpec,
  source: stream.FailureSource,
  cause: stream.FailureCause,
  timeout: Int,
  grace: Int,
) -> stream.FailureObservation {
  // Extracts the attempt counter and request identifier based on the request variant.
  let #(attempt, request_id) = case spec {
    GenerationRequest(operation:, step_id:, attempt:, ..) -> #(
      attempt,
      ids.op_id_to_string(operation) <> "/" <> step_id,
    )
    PollRequest(operation:, step_id:, poll:, ..) -> #(
      poll,
      ids.op_id_to_string(operation) <> "/" <> step_id,
    )
    SummaryRequest(operation:, task_id:, attempt:, request_index:, ..) -> #(
      attempt,
      ids.op_id_to_string(operation)
        <> "/"
        <> task_id
        <> "/"
        <> int.to_string(request_index),
    )
  }

  stream.FailureObservation(
    source,
    cause,
    Some(attempt),
    Some(timeout),
    Some(grace),
    Some(request_id),
  )
}

/// The provider surface: called on the effect process, which owns the
/// returned handle and consumes it with `stream.await_terminal`.
pub type ProviderSurface {
  /// A synchronous surface for immediate, in-memory implementations.
  /// Asynchronous production surfaces use `PreparedProviderSurface`.
  ProviderSurface(
    /// Starts one request and returns its live stream.
    request: fn(RequestSpec) -> StreamHandle,
    /// The absolute milliseconds allowed for the effect to reach a terminal
    /// event. Deltas do not renew this deadline.
    timeout_ms: Int,
  )

  /// A surface which can publish a parked owner before provider work starts.
  PreparedProviderSurface(
    /// The compatibility facade which prepares and immediately begins.
    request: fn(RequestSpec) -> StreamHandle,
    /// Creates the owner while leaving provider work behind its begin gate.
    prepare: fn(RequestSpec) -> PreparedStream,
    /// The absolute milliseconds allowed for the effect to reach a terminal
    /// event. Deltas do not renew this deadline.
    timeout_ms: Int,
  )
}

/// Prepares a provider request when the surface supports failure-atomic
/// publication.
///
/// Production composition must use `PreparedProviderSurface`. The legacy
/// variant exists for immediate test surfaces which own no external work; a
/// fixture may still use a self-reaping in-memory owner to model cancellation.
///
/// ## Examples
///
/// ```gleam
/// let prepared = effects.prepare_provider(surface, request)
/// ```
///
pub fn prepare_provider(
  surface: ProviderSurface,
  request: RequestSpec,
) -> PreparedStream {
  // Prepares the provider stream depending on whether the surface is already prepared.
  case surface {
    PreparedProviderSurface(prepare:, ..) -> prepare(request)
    ProviderSurface(request: start, ..) -> {
      let handle = start(request)
      stream.PreparedStream(handle:, begin: fn() { Nil })
    }
  }
}

/// Returns the deadline shared by both provider-surface representations.
///
/// Keeping this dispatch beside `prepare_provider` prevents callers from
/// depending on the constructors' different field layouts.
///
/// ## Examples
///
/// ```gleam
/// let deadline = effects.provider_timeout_ms(surface)
/// ```
///
pub fn provider_timeout_ms(surface: ProviderSurface) -> Int {
  case surface {
    ProviderSurface(timeout_ms:, ..)
    | PreparedProviderSurface(timeout_ms:, ..) -> timeout_ms
  }
}

/// One tool execution as the driver dispatches it.
///
/// Constructor invariants: `arguments` are the persisted effective
/// arguments (post-clearance); `replay` is the policy persisted in the
/// intent — a runner must not consult the live registry for it; `strand`
/// is the dispatching driver's own durable strand name, never anything
/// the model supplied, which is what lets a tool be judged against its own
/// lineage rather than against a name it claims; `grants` are exactly the
/// grants the clearance that authorized *this* dispatch consumed — the
/// far end of the channel `ClearanceQuery.grants` opens, and the reason
/// an approval can change a policy decision at all. A replayed call
/// carries none: the approval was spent by the incarnation that died, and
/// re-widening a re-execution from a record already marked consumed is
/// the one direction that would turn one approval into two.
pub type ToolRun {
  ToolRun(
    operation: OpId,
    step_id: String,
    source_index: Int,
    strand: String,
    call: ToolCall,
    arguments: JsonValue,
    replay: ReplayPolicy,
    grants: List(JsonValue),
  )
}

/// How a tool execution settled, mirroring the broker's `CallOutcome`
/// split (`CallExited` | `CallFailed`) without a broker dependency.
pub type ToolOutcome {
  /// The tool produced a finalized result message (which may itself be an
  /// in-band error result) and its termination flag.
  ToolCompleted(result: AgentMessage, terminate: Bool)

  /// The execution failed outside the tool's own result channel (runner
  /// refusal, channel death). The driver stages a synthetic error result.
  ToolFailed(reason: String)
}

/// What a surface that keeps its own record of finished calls says about
/// an orphaned call: one whose intent is durable as effect-pending, with no
/// live effect in this incarnation.
///
/// The local surface has no such record, so it carries no recovery and an
/// orphan is judged by its replay policy alone. A surface that executes
/// calls elsewhere does have one, and asking it turns "the outcome is
/// unknown" into an answer whenever the other side kept the call's fate.
pub type Recovery {
  /// The executor holds the call's finished outcome. The runtime stages it
  /// exactly as it would a fresh run's outcome, and nothing runs again.
  Recovered(outcome: ToolOutcome)

  /// The executor restarted while the call was running, so what the call
  /// did is unknowable. The runtime stages the unknown-outcome result,
  /// whatever the call's replay policy says.
  OutcomeUnknown

  /// The call never reached the executor, and after this attach it never
  /// can. A call whose replay is still safe takes the planner's replay arm;
  /// any other call is staged as a failure saying it did not run.
  NotStarted
}

/// Clearance for one planned call: the pre-effect half of the broker's
/// `clear_call`, collapsed to what the machine needs.
///
/// Constructor invariants: `grants` are the payloads of the approved,
/// unconsumed escalations scoped to this call and bound to the action its
/// arguments describe (opaque grant JSON in the broker's escalation
/// vocabulary — see `runtime/escalation`); the driver loads them from the
/// durable store at clearance time and marks them consumed before it asks,
/// so an approval clears exactly one re-execution. The driver carries what it
/// consumed onto the dispatch (`ToolRun.grants`) unless the clearance answers
/// with arguments that describe another action, and production wiring decodes
/// them there onto the tool `Ctx.grants`.
pub type ClearanceQuery {
  ClearanceQuery(
    operation: OpId,
    step_id: String,
    source_index: Int,
    call: ToolCall,
    configuration: StrandConfiguration,
    grants: List(JsonValue),
  )
}

/// The clearance verdict.
pub type Clearance {
  /// Execute with these effective arguments under this replay policy.
  Cleared(effective_arguments: JsonValue, replay: ReplayPolicy)

  /// Refuse the call (unknown tool, invalid arguments, policy block);
  /// the driver stages a synthetic error result carrying `reason`.
  ClearanceRefused(reason: String)
}

/// A tool's batch-scheduling constraint, mirroring the tool registry's
/// `execution_mode` without a `tools` dependency.
pub type ExecutionMode {
  /// Must run alone: under `Parallel` batch settings the driver defers
  /// this tool's clearance until no other tool effect is live, and no
  /// other tool starts while it runs.
  ExclusiveExecution

  /// May overlap other `ConcurrentExecution` calls.
  ConcurrentExecution
}

/// The tool surface: clearance, execution, the action digest an approval is
/// bound to, the replay-still-safe check orphan recovery consults, the
/// per-tool scheduling constraint parallel batches honor, and an optional
/// recovery that asks the executor what became of an orphaned call.
pub type ToolSurface {
  ToolSurface(
    /// Clears (or refuses) one planned call.
    clear: fn(ClearanceQuery) -> Clearance,
    /// Runs one cleared call; called on the effect process and may block
    /// for the execution's duration.
    run: fn(ToolRun) -> ToolOutcome,
    /// The digest of the action some arguments describe, computed exactly as
    /// the raiser of an escalation computes the one it stores
    /// (`escalation.Action.digest`). The driver compares the two before it
    /// spends an approval, and this slot is how it does so without learning
    /// anything about a tool's arguments. Two argument values may share a
    /// digest only if approving one is approving the other.
    action_digest: fn(JsonValue) -> String,
    /// Whether the named tool's *current* registration still declares
    /// safe replay (pi §4.5: both stored and current declarations must
    /// say safe for a re-execution).
    replay_still_safe: fn(String) -> Bool,
    /// The named tool's current scheduling constraint. Unknown names
    /// should report `ExclusiveExecution` — the safe direction.
    execution_mode: fn(String) -> ExecutionMode,
    /// Asks what became of an orphaned call, when the surface keeps a record
    /// that can say. `None` leaves orphan handling to the planner's replay
    /// rule. `Some` is called on an effect process, with the run rebuilt
    /// from the persisted intent (its effective arguments and replay policy,
    /// no grants), and may block for as long as the answer takes.
    recover: Option(fn(ToolRun) -> Recovery),
  )
}

/// The pre-request admission query (identity resolution plus the
/// pre-request hook's composed options).
pub type AdmissionQuery {
  AdmissionQuery(
    operation: OpId,
    step_id: String,
    attempt: Int,
    configuration: StrandConfiguration,
    stream_options: JsonValue,
  )
}

/// The threshold-compaction query answered at every checkpoint boundary.
///
/// It carries the strand's projection rather than asking the hook to read
/// one. The driver has projected the branch for this step already, and a
/// projection is a scan and decode of every entry on the branch, so a
/// hook that projected again on its own was doing the step's largest
/// piece of work a second time (issue #359). `messages` is the projected
/// context, `carried` how many of its head messages the latest compaction
/// carried forward, and `previous_summary` that compaction's summary; the
/// three are `runtime/hooks.Projected` by another name, spelled out here
/// because this module sits beneath that one.
pub type ThresholdQuery {
  ThresholdQuery(
    operation: OpId,
    strand: String,
    messages: List(AgentMessage),
    carried: Int,
    previous_summary: Option(String),
  )
}

/// The overflow-preparation query, asked once when a settled response
/// classifies as the run's first context overflow. It names the strand
/// for the same reason `ThresholdQuery` does: a preparation is built
/// from a *strand's* durable projection, and one `Effects` record serves
/// every strand of a session.
pub type OverflowQuery {
  OverflowQuery(operation: OpId, strand: String)
}

/// Why a structural compaction is about to run.
///
/// Three words and no fourth, because these are the three doors into a
/// compaction the planner actually has: the checkpoint size check, the
/// one-shot overflow recovery, and an operator asking for one. A branch
/// summary is not a compaction and never produces a cue.
pub type CompactionCause {
  /// The context-size check at a checkpoint crossed the threshold.
  ThresholdCompaction

  /// A provider request did not fit and recovery compacted the context.
  OverflowCompaction

  /// An operator asked for a compaction outright.
  RequestedCompaction
}

/// What the harness can say about a compaction at the moment it
/// dispatches the summary request, and no more.
///
/// The three counts are the frozen preparation's own numbers, which is
/// the whole of the range identity the runtime holds here. There is no
/// entry range to quote: the preparation is a list of *messages*
/// projected from the branch, and the entries behind them were already
/// left out of the register the decision hook froze. Quoting a seq range
/// would be inventing one.
pub type CompactionCue {
  CompactionCue(
    /// Which door this compaction came through.
    cause: CompactionCause,
    /// What the context cost before the compaction, in tokens, as the
    /// preparation recorded it.
    tokens_before: Int,
    /// How many projected messages are being replaced by a summary.
    summarized_messages: Int,
    /// How many trailing messages survive the compaction verbatim.
    retained_messages: Int,
  )
}

/// The hook surface the driver consults for hook-shaped effect keys.
/// Hooks are replayable and carry no effect intent (a crash before the
/// consuming commit may rerun them), so they are plain synchronous
/// functions here.
pub type Hooks {
  Hooks(
    /// `before_run`: messages to inject at run start.
    run_start: fn(OpId) -> List(AgentMessage),
    /// Pre-request admission for a ready generation attempt.
    admission: fn(AdmissionQuery) -> RequestAdmission,
    /// `before_run_end`: an optional born-placed follow-up message.
    run_end: fn(OpId) -> Option(AgentMessage),
    /// The threshold-compaction signal for the current checkpoint.
    threshold: fn(ThresholdQuery) -> ThresholdStatus,
    /// Builds the compaction preparation an overflow settlement needs.
    overflow_preparation: fn(OverflowQuery) -> PreparationOutcome,
    /// The structural decision hook for a deciding task.
    structural_decision: fn(OpId, String) -> StructuralVerdict,
    /// The structural attempt's progress after its latest request
    /// cleared.
    summary_progress: fn(OpId, String, Int) -> SummaryProgress,
    /// Whether a captured identity currently resolves (deferred polls,
    /// summary requests).
    resolution: fn(StrandConfiguration) -> ModelResolution,
    /// `context`: the projected provider context for one generation
    /// attempt, transformed before the request is dispatched.
    ///
    /// The list handed in is the *transient* projection the driver just
    /// read, never a durable entry, so a transform here changes what one
    /// request sees and nothing that was committed. That is what makes
    /// the slot safe under the replay rule above: a crash before the
    /// consuming commit re-projects and re-runs the transform, and the
    /// second answer is as good as the first because neither was
    /// written down.
    ///
    /// `default_hooks` supplies identity, so a host that installs
    /// nothing here dispatches exactly the projection it read.
    context: fn(OpId, List(AgentMessage)) -> List(AgentMessage),
    /// `before_compact`: attributed blocks to append to the
    /// summarizer's input, asked for once per dispatched summary
    /// request and never asked about a branch summary.
    ///
    /// The answers are strings rather than messages because a summary
    /// request is a single user message the harness composes; a note is
    /// appended to its text, at the end, after the instruction. Whoever
    /// fills this slot owns the attribution and the bound — the harness
    /// concatenates what it is handed.
    ///
    /// This is safe under the replay rule above for the same reason
    /// `context` is. The note is transient input to a request whose
    /// consuming commit is the summary itself, so a crash before that
    /// commit re-dispatches, re-asks, and the second answer is as good
    /// as the first because neither was written down. A hook that could
    /// *stop* a compaction would not be safe that way, and there is no
    /// such slot.
    compaction_note: fn(OpId, CompactionCue) -> List(String),
    /// `usage`: one committed cost-ledger row, on the harness's
    /// timeline, after the transaction that wrote it returned.
    ///
    /// A notification and nothing else — the return type is the whole
    /// of the contract. Unlike every other slot here this one is *not*
    /// replayable, and it does not need to be: the row is durable
    /// before the call is made and the transaction that wrote it is
    /// never re-planned, so the notification fires at most once and is
    /// lost outright if the driver dies between the commit and the
    /// call. Losing a trace line is the correct trade against
    /// double-counting a session's cost.
    ///
    /// It is called **on the strand driver's own process**, inside
    /// `drive_loop` and after the commit returned, so whoever fills it
    /// must return promptly and must never block: a slot that waited
    /// would stop the driver serving `Nudge`, `RequestAbort` and
    /// `PollTick`, which is the same rule `run_start` and `run_end` are
    /// held to.
    ///
    /// What it covers is the conversation session's ledger and nothing
    /// else. Auxiliary requests such as block summaries commit
    /// their usage rows through `storage` directly, so those turns never
    /// reach this slot — by design, since they do not belong to a run.
    usage: fn(OpId, UsageRow) -> Nil,
  )
}

/// The driver's own delayed wakeups, injected so a simulated session can
/// run on logical rather than wall-clock time.
///
/// Constructor invariants: `after` arranges for `wake` to be called once,
/// no earlier than `delay_ms` milliseconds on this session's time base,
/// and must return promptly without blocking the caller. A dropped wake
/// costs liveness only — every deadline the driver sets is also
/// discoverable by re-planning — but a wake delivered twice is harmless
/// too, since the driver re-reads its durable state on every pass.
pub type Timers {
  /// Production wall-clock timers backed directly by ERTS `process.send_after`,
  /// avoiding per-tick helper processes.
  SystemTimers

  /// Injected logical or custom timers (e.g. `conformance/simulation/vclock`).
  Timers(after: fn(Int, fn() -> Nil) -> Nil)
}

/// Wall-clock timers: zero-process `process.send_after` for subject wakes,
/// and short-lived unlinked processes when a generic closure callback is asked.
///
/// ## Examples
///
/// ```gleam
/// // effects.Effects(.., timers: effects.real_timers())
/// ```
pub fn real_timers() -> Timers {
  SystemTimers
}

/// Schedules `wake` after `delay_ms` milliseconds on `timers`.
///
/// ## Examples
///
/// ```gleam
/// // effects.after(effects.real_timers(), 100, fn() { Nil })
/// ```
pub fn after(timers: Timers, delay_ms: Int, wake: fn() -> Nil) -> Nil {
  // Dispatches wall-clock sleep or custom injected timer.
  case timers {
    SystemTimers -> {
      let _pid =
        process.spawn_unlinked(fn() {
          process.sleep(delay_ms)
          wake()
        })
      Nil
    }
    Timers(after: schedule) -> schedule(delay_ms, wake)
  }
}

/// Returns a `fn(Int, fn() -> Nil) -> Nil` adapter for `weft/timer.Injected`.
///
/// ## Examples
///
/// ```gleam
/// // let schedule = effects.after_fn(effects.real_timers())
/// ```
pub fn after_fn(timers: Timers) -> fn(Int, fn() -> Nil) -> Nil {
  fn(delay_ms, wake) { after(timers, delay_ms, wake) }
}

/// Sends `message` to `subject` after `delay_ms` milliseconds. On `SystemTimers`
/// this uses ERTS `process.send_after` directly with zero spawned processes and
/// returns the cancellable timer handle; on injected `Timers` it delegates to `after`.
///
/// ## Examples
///
/// ```gleam
/// // let timer = effects.send_after(effects.real_timers(), to: subject, after: 100, sending: Nil)
/// ```
pub fn send_after(
  timers: Timers,
  to subject: Subject(msg),
  after delay_ms: Int,
  sending message: msg,
) -> Option(Timer) {
  // Uses zero-process send_after on system timers or delegates to injected timers.
  case timers {
    SystemTimers -> Some(process.send_after(subject, delay_ms, message))
    Timers(after: schedule) -> {
      schedule(delay_ms, fn() { process.send(subject, message) })
      None
    }
  }
}

/// Cancels a timer handle returned by `send_after`, if one was armed.
///
/// ## Examples
///
/// ```gleam
/// // effects.cancel_timer(None)
/// ```
pub fn cancel_timer(timer: Option(Timer)) -> Nil {
  // Cancels the timer handle if one was returned.
  case timer {
    None -> Nil
    Some(handle) -> {
      let _cancelled = process.cancel_timer(handle)
      Nil
    }
  }
}

/// Everything the strand driver needs to touch the world.
///
/// Constructor invariants: `clock` is the driver's time source (tests
/// inject fixtures); `entropy` returns a fresh seed for every id
/// generator — values must never repeat within a session's lifetime, or
/// re-minted ids could collide with committed ones; `timers` schedules
/// the driver's own wakeups and shares `clock`'s time base.
pub type Effects {
  Effects(
    clock: Clock,
    entropy: fn() -> Int,
    timers: Timers,
    provider: ProviderSurface,
    tools: ToolSurface,
    hooks: Hooks,
  )
}

/// Hooks that do nothing: no injected messages, requests admitted with
/// effectively unlimited windows, no follow-ups, threshold never crossed,
/// structural decisions declined, identities always resolved. The M2
/// integration replaces these with the real hook registry.
///
/// ## Examples
///
/// ```gleam
/// // effects.Effects(clock:, entropy:, provider:, tools:,
/// //   hooks: effects.default_hooks())
/// ```
///
pub fn default_hooks() -> Hooks {
  Hooks(
    run_start: fn(_) { [] },
    admission: fn(query: AdmissionQuery) {
      Admitted(
        stream_options: query.stream_options,
        intended_output_limit: 1_000_000,
        context_window: 1_000_000,
        api: "unknown",
      )
    },
    run_end: fn(_) { None },
    threshold: fn(_) { ThresholdNotExceeded },
    overflow_preparation: fn(_query: OverflowQuery) { EmptyPreparation },
    structural_decision: fn(_, _) { VerdictDeclined },
    summary_progress: fn(_, _, _) { SummaryProduced(summary: "", usage: None) },
    resolution: fn(_) { ModelResolved },
    context: fn(_operation, context) { context },
    compaction_note: fn(_operation, _cue) { [] },
    usage: fn(_operation, _row) { Nil },
  )
}

/// Encodes a provider failure as a settled error response with final usage
/// under the captured identity — the retryability bridge (spec-gaps WP-D
/// item 3): `raw_stop_reason` carries `"retryable"` exactly when
/// `provider/retry.classify` judges the error retryable, which is the
/// convention `ClassifyCtx.error_retryable` is derived from.
///
/// ## Examples
///
/// ```gleam
/// // effects.settle_failure(error, configuration, now, report).raw_stop_reason
/// //   == Some("retryable")  // for a 500
/// ```
///
pub fn settle_failure(
  error: ProviderError,
  configuration: StrandConfiguration,
  now: Int,
  report: accounting.RequestAccounting,
) -> AgentMessage {
  // The failed response carries the provider's minimum delay across the
  // durable settlement boundary; classification alone would discard it.
  let #(raw_stop_reason, hint_fields) = case retry.classify(error) {
    retry.Retryable(backoff_hint_ms: hint) -> #(Some("retryable"), case hint {
      Some(delay) -> [#("retry_after_ms", json.Int(delay))]
      None -> []
    })
    retry.RetryableWithin(backoff_hint_ms: hint, max_attempts:) -> #(
      Some("retryable"),
      [
        #("retry_max_attempts", json.Int(max_attempts)),
        ..case hint {
          Some(delay) -> [#("retry_after_ms", json.Int(delay))]
          None -> []
        }
      ],
    )
    retry.Terminal -> #(Some("terminal"), [])
  }

  // Formats any retry backoff hints and context diagnostics into an optional JSON object.
  let diagnostics = case
    list.append(hint_fields, stream.context_diagnostics(error))
  {
    [] -> None
    fields -> Some(json.Object(fields))
  }

  AssistantMessage(
    content: [],
    api: "unknown",
    provider: configuration.model.provider,
    model: configuration.model.model_id,
    response_model: None,
    response_id: None,
    diagnostics:,
    usage: option.lazy_unwrap(accounting.last(report), accounting.zero_usage),
    stop_reason: Errored,
    deferred: None,
    error_message: Some(stream.describe_error(error)),
    raw_stop_reason:,
    end_turn: None,
    timestamp: now,
  )
}

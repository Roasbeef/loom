//// The engine's state value and the questions every transition asks of it.
////
//// `State` is plain data. It is the fold of the event log, so two states built
//// from the same events are equal, and a host that persists events can drop
//// the state at any time and rebuild it. Nothing here transitions; the
//// modules `project/intake`, `project/route`, `project/work`,
//// `project/queue` and `project/schedule` do, each returning a new state and
//// the effects the actor performs.
////
//// The types come first, then `start`, then the pure queries: a ticket's
//// stage, the count of live assignments by slot, and a source and rule pair's
//// gate view. They live here because more than one transition module asks
//// them, and a question answered in two places is answered two ways.
////
//// ## Flow
////
//// `start` → `record` → `pair` → `set_fate` → `put_ticket` → `stage_of`
////
//// 1. `start` is the state before any event, and `record` finds a trigger in it.
//// 2. `pair` is the gate's view of the trigger's source and rule, which decides
////    whether inferred work may go on.
//// 3. A transition writes back through `set_fate` and `put_ticket`.
//// 4. `stage_of` says where a ticket stands for whoever shows it.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string
import project/event.{type Effect, type Refusal}
import project/gate
import project/model.{
  type Ceiling, type CommitId, type Demand, type Heard, type Mandate, type Mode,
  type Outcome, type ProjectId, type PullRequestRef, type Question, type Report,
  type Routing, type RuleId, type SessionEnd, type SessionId, type SourceId,
  type Subscription, type Thread, type ThreadId, type TicketId, type TicketTitle,
  type Trigger, type TriggerId, type VerdictOutcome, CeilingClear,
}
import project/readiness.{type Readiness}
import project/stage

/// The project's fixed numbers. They never change within a replay, so they
/// are not events.
pub type Config {
  Config(
    /// The project's id, part of every session request key.
    project: ProjectId,
    /// The workspace tickets' worktrees are cut from.
    workspace: String,
    /// General worker slots. One more slot is reserved for a person.
    max_workers: Int,
    /// The most candidates a source may hold queued before inferred ones shed.
    queue_limit: Int,
    /// A source stops inferring while its tickets needing a person exceed this.
    attention_limit: Int,
    /// The policy version in force at the start.
    policy_version: String,
  )
}

/// What became of a trigger.
pub type Decision {
  /// It came from the project itself and was dropped.
  OwnMessage

  /// The gate did not admit it; it is on its thread and nowhere else.
  RecordedOnly

  /// A subscription carried it to a ticket.
  Delivered(
    /// The first subscribed ticket.
    ticket: TicketId,
  )

  /// The router accepted it, opening a ticket.
  Accepted(
    /// The new ticket.
    ticket: TicketId,
  )

  /// The router attached it to an open ticket.
  Attached(
    /// The ticket.
    ticket: TicketId,
  )

  /// The router resumed an ended ticket with it.
  Resumed(
    /// The ticket.
    ticket: TicketId,
  )

  /// The router stopped a ticket on it.
  StoppedTicket(
    /// The ticket.
    ticket: TicketId,
  )

  /// The router ignored it.
  Ignored

  /// The router answered it, and it asked for no work. It is an owner's post, or a
  /// message its source lets the router answer (`project/asking`).
  Answered

  /// Overload shed it. Only inferred triggers are ever shed.
  Shed

  /// `Observe` mode recorded that it would have been accepted.
  WouldAccept

  /// A hold kept it from the router.
  Held(
    /// Why.
    hold: Hold,
  )

  /// The router was offered it too many times and decided nothing. It waits
  /// on the board for a person, who can queue it again.
  Unrouted(
    /// Why it stopped being offered.
    reason: UnroutedReason,
  )
}

/// Why a candidate stopped being offered to the router.
pub type UnroutedReason {
  /// It went out in this many batches and came back each time with no
  /// decision. An explicit trigger can end here as well as an inferred one,
  /// and nothing drops it: it is a record a person sees.
  NoDecision(
    /// How many times it was offered.
    offers: Int,
  )
}

/// Why an admitted inferred trigger never reached the router.
pub type Hold {
  /// The gate would refuse to accept it.
  HeldByGate(
    /// The gate's reason.
    reason: gate.AcceptRefusal,
  )

  /// Its source has too many tickets waiting on a person.
  HeldByAttention

  /// The project's token ceiling is reached.
  HeldByCeiling

  /// An agent asked in a thread that has had its answers, and the gate would not
  /// let the message become work.
  HeldByAnswers
}

/// Where a stored trigger is in its life.
pub type Fate {
  /// Queued for the router.
  Awaiting

  /// Handed to the router in a batch and not yet routed.
  Offered

  /// Settled.
  Decided(
    /// How.
    decision: Decision,
  )
}

/// A trigger with the gate's verdict and its fate.
pub type TriggerRecord {
  TriggerRecord(
    /// The trigger.
    trigger: Trigger,
    /// The gate's verdict, fixed at arrival.
    admission: gate.Admission,
    /// Where it is now.
    fate: Fate,
    /// What Jev answered when it decided this trigger, or `None` when the
    /// model router did. It is data for display and evaluation.
    judgement: Option(model.Judgement),
    /// The catalogue agent chosen for the work this trigger opens, by name, or
    /// `None` for the `[roles]` default. A ticket's agent is its origin
    /// trigger's.
    agent: Option(String),
  )
}

/// Which slot an assignment holds.
pub type SlotKind {
  /// One of `max_workers`.
  General

  /// The one slot kept for a person's message.
  Reserved
}

/// Where an assignment is in its life.
pub type AssignmentStatus {
  /// Requested; the session is not yet running.
  AssignmentPending

  /// The session is running.
  AssignmentRunning

  /// The session ended.
  AssignmentDone(
    /// How.
    end: SessionEnd,
  )
}

/// One binding of a ticket to a worker session. A ticket has several over
/// time.
pub type Assignment {
  Assignment(
    /// One-based sequence number within the ticket.
    seq: Int,
    /// The catalogue's session id, once the host has bound it.
    session: Option(SessionId),
    /// The slot it holds.
    slot: SlotKind,
    /// What wanted it.
    wanted: model.Wanted,
    /// Its status.
    status: AssignmentStatus,
  )
}

/// Whether a person has withdrawn a ticket's mandate.
pub type Authority {
  /// The mandate stands.
  Granted

  /// A person stopped the ticket. It never resumes.
  Withdrawn(
    /// Who stopped it: a principal's command or a person's message.
    by: Withdrawal,
  )
}

/// How a mandate was withdrawn.
pub type Withdrawal {
  /// A person's command through the host.
  ByCommand(
    /// The principal.
    by: model.PrincipalId,
  )

  /// A person's explicit message that the router acted on.
  ByMessage(
    /// The message.
    trigger: TriggerId,
  )
}

/// A unit of authorized work. Its state is its own and does not follow a
/// session.
pub type Ticket {
  Ticket(
    /// The ticket's id.
    id: TicketId,
    /// The capped title, shown on the board and never to a worker.
    title: TicketTitle,
    /// The trigger that opened it.
    origin: TriggerId,
    /// What it was authorized to do.
    mandate: Mandate,
    /// Whether the mandate stands.
    authority: Authority,
    /// Assignments, newest first.
    assignments: List(Assignment),
    /// Whether a session is wanted.
    demand: Demand,
    /// Triggers waiting for a session to receive them, oldest first.
    inbox: List(TriggerId),
    /// Inputs that failed to reach the worker.
    failed_inputs: List(TriggerId),
    /// The open question, if any.
    question: Question,
    /// The worker's latest report. A new assignment clears it, because the
    /// worker it described is gone and the new one has said nothing yet.
    latest: Option(Report),
    /// Why the host ended the latest assignment as failed, in the host's
    /// words, or `None`. It accompanies a `Failed` latest report that no
    /// worker made, and it clears with the report.
    failure: Option(String),
    /// Whether anyone spoke to the worker since that report.
    heard: Heard,
    /// How many notes the router has written since the worker last reported.
    unheard: Int,
    /// How many times the router was woken about it since a person spoke.
    told: Int,
    /// The commit the host last read from the worker's branch.
    head: Option(CommitId),
    /// The latest commit a check was requested or skipped for.
    last_checked: Option(CommitId),
    /// The latest failed check, if any. A new head clears it, and so does a
    /// pass.
    rejected: Option(model.Rejection),
    /// How many different heads in a row have failed the check, counted until
    /// a check passes or a person answers or asks for a re-run. A re-run of
    /// the same commit does not count twice. The engine stops sending the
    /// worker back at `work.max_failing_heads`.
    failed_heads: Int,
    /// Where its work stands for a person.
    readiness: Readiness,
    /// Why the host would not go on by itself at the current head, if it
    /// said so. A new head clears it.
    review: Option(model.ReviewReason),
    /// The pull request, once the host opened it.
    pull_request: Option(PullRequestRef),
    /// How it ended, if it did.
    outcome: Option(Outcome),
    /// Routing decisions that touched it, newest first.
    routings: List(Routing),
  )
}

/// Whether the router has candidates in front of it.
pub type RouterPhase {
  /// No batch is out.
  RouterIdle

  /// A batch was offered and its turn has not ended.
  RouterBusy
}

/// What the router has been told and has said, see `project/news`.
pub type News {
  News(
    /// Tickets that came to rest and that the router has not been told of, in
    /// that order.
    waiting: List(TicketId),
    /// The tickets the router's turn is about. Empty for a turn over candidates.
    telling: List(TicketId),
    /// The messages it has answered in this turn with what their work came to.
    reported: List(TriggerId),
    /// When the router was woken, within the last hour, newest first.
    told_ms: List(Int),
    /// When it wrote to the owner, within the last hour, newest first.
    said_ms: List(Int),
    /// The question it waits for the owner to answer.
    asking: Option(TriggerId),
  )
}

/// How a batch for the router is made up.
pub type Offering {
  /// Everything together, explicit candidates first. Ledgers from before the
  /// owner's posts were set apart replay under this.
  OffersTogether

  /// The owner's posts in a batch of their own, ahead of the rest.
  OwnerPostsFirst
}

/// A verdict as the state remembers it.
pub type Verdict {
  Verdict(
    /// What it was measured against.
    pin: model.Pin,
    /// What it found.
    outcome: VerdictOutcome,
    /// What it covers.
    covers: model.Covers,
  )
}

/// Everything the engine knows.
pub type State {
  State(
    /// The fixed numbers.
    config: Config,
    /// The policy version in force.
    policy_version: String,
    /// Every trigger seen, by id.
    triggers: Dict(TriggerId, TriggerRecord),
    /// Every thread seen, by id.
    threads: Dict(ThreadId, Thread),
    /// The many-to-many links between tickets and threads.
    subscriptions: List(Subscription),
    /// Every ticket, by id.
    tickets: Dict(TicketId, Ticket),
    /// Ticket ids, newest first.
    order: List(TicketId),
    /// Candidates awaiting the router, oldest first.
    queue: List(TriggerId),
    /// Candidates the router holds now.
    offered: List(TriggerId),
    /// How many batches each candidate has been in. The count is what bounds
    /// the router's second chances, see `queue.max_offers`.
    offers: Dict(TriggerId, Int),
    /// Whether a batch is out.
    router: RouterPhase,
    /// How the next batch is made up.
    offering: Offering,
    /// What the router is told unasked, or `None` in a ledger from before it was.
    news: Option(News),
    /// The mode of each source and rule pair; absent means `Off`.
    modes: Dict(#(SourceId, RuleId), Mode),
    /// The latest verdict of each pair.
    verdicts: Dict(#(SourceId, RuleId), Verdict),
    /// The digest of the router's prompt and tool descriptions in force, or
    /// empty before the host has read it.
    prompt_revision: String,
    /// The model the router runs, or empty before the host has read it.
    router_model: String,
    /// A person's judgement of each labelled trigger.
    labels: Dict(TriggerId, model.Label),
    /// Whether the token ceiling is reached.
    ceiling: Ceiling,
  )
}

/// What a transition returns: the next state and the effects to perform, or a
/// refusal that leaves the state as it was.
pub type Step =
  Result(#(State, List(Effect)), Refusal)

/// The state before any event.
///
/// ## Examples
///
/// ```gleam
/// let config = state.Config(
///   project: model.ProjectId("p"),
///   workspace: "w",
///   max_workers: 2,
///   queue_limit: 4,
///   attention_limit: 3,
///   policy_version: "v1",
/// )
/// assert state.start(config).ceiling == model.CeilingClear
/// ```
pub fn start(config: Config) -> State {
  State(
    config:,
    policy_version: config.policy_version,
    triggers: dict.new(),
    threads: dict.new(),
    subscriptions: [],
    tickets: dict.new(),
    order: [],
    queue: [],
    offered: [],
    offers: dict.new(),
    router: RouterIdle,
    offering: OffersTogether,
    news: option.None,
    modes: dict.new(),
    verdicts: dict.new(),
    prompt_revision: "",
    router_model: "",
    labels: dict.new(),
    ceiling: CeilingClear,
  )
}

/// Look a ticket up or refuse with `UnknownTicket`.
///
/// ## Examples
///
/// ```gleam
/// assert state.ticket(state.start(config), model.TicketId("x")) |> result.is_error
/// ```
pub fn ticket(state: State, id: TicketId) -> Result(Ticket, Refusal) {
  case dict.get(state.tickets, id) {
    Ok(found) -> Ok(found)
    Error(Nil) -> Error(event.UnknownTicket(id))
  }
}

/// Look a stored trigger up or refuse with `UnknownTrigger`.
///
/// ## Examples
///
/// ```gleam
/// assert state.record(state.start(config), model.TriggerId("x")) |> result.is_error
/// ```
pub fn record(state: State, id: TriggerId) -> Result(TriggerRecord, Refusal) {
  case dict.get(state.triggers, id) {
    Ok(found) -> Ok(found)
    Error(Nil) -> Error(event.UnknownTrigger(id))
  }
}

/// Store a ticket, keeping the creation order.
///
/// ## Examples
///
/// ```gleam
/// // -> a state whose `tickets` holds the ticket
/// ```
pub fn put_ticket(state: State, ticket: Ticket) -> State {
  // A ticket already in the order keeps its place.
  let order = case dict.has_key(state.tickets, ticket.id) {
    True -> state.order
    False -> [ticket.id, ..state.order]
  }

  State(..state, tickets: dict.insert(state.tickets, ticket.id, ticket), order:)
}

/// Keep what Jev answered with a stored trigger.
///
/// ## Examples
///
/// ```gleam
/// // -> the same state with the trigger's judgement replaced
/// ```
pub fn set_judgement(
  state: State,
  id: TriggerId,
  judgement: Option(model.Judgement),
) -> State {
  case dict.get(state.triggers, id) {
    Ok(found) ->
      State(
        ..state,
        triggers: dict.insert(
          state.triggers,
          id,
          TriggerRecord(..found, judgement:),
        ),
      )
    Error(Nil) -> state
  }
}

/// Keep the agent chosen for the work a stored trigger opens.
///
/// ## Examples
///
/// ```gleam
/// // -> the same state with the trigger's agent replaced
/// ```
pub fn set_agent(state: State, id: TriggerId, agent: String) -> State {
  case dict.get(state.triggers, id) {
    Ok(found) ->
      State(
        ..state,
        triggers: dict.insert(
          state.triggers,
          id,
          TriggerRecord(..found, agent: Some(agent)),
        ),
      )
    Error(Nil) -> state
  }
}

/// Forget the agent chosen for a stored trigger.
///
/// ## Examples
///
/// ```gleam
/// // -> the same state with the trigger's agent set to None
/// ```
pub fn clear_agent(state: State, id: TriggerId) -> State {
  case dict.get(state.triggers, id) {
    Ok(found) ->
      State(
        ..state,
        triggers: dict.insert(
          state.triggers,
          id,
          TriggerRecord(..found, agent: None),
        ),
      )
    Error(Nil) -> state
  }
}

/// The agent a ticket's worker is to use: the one chosen for the trigger that
/// opened it, or `None` for the `[roles]` default.
///
/// ## Examples
///
/// ```gleam
/// // -> option.None for a ticket whose origin chose no agent
/// ```
pub fn agent_of(state: State, ticket: Ticket) -> Option(String) {
  case dict.get(state.triggers, ticket.origin) {
    Ok(found) -> found.agent
    Error(Nil) -> None
  }
}

/// Set a stored trigger's fate.
///
/// ## Examples
///
/// ```gleam
/// // -> the same state with the trigger's fate replaced
/// ```
pub fn set_fate(state: State, id: TriggerId, fate: Fate) -> State {
  case dict.get(state.triggers, id) {
    Ok(found) ->
      State(
        ..state,
        triggers: dict.insert(state.triggers, id, TriggerRecord(..found, fate:)),
      )
    Error(Nil) -> state
  }
}

/// Whether the ticket was opened by a message of this trigger's sender. A name
/// means something only within its source, so both must match: `bob` in a chat room
/// need not be GitHub's `bob`, and a ticket the first one opened follows the thread
/// of the pull request that the second may comment on.
///
/// ## Examples
///
/// ```gleam
/// // -> False for a trigger of another source, whoever its actor is
/// ```
pub fn same_sender(ticket: Ticket, trigger: Trigger) -> Bool {
  ticket.mandate.source == trigger.source
  && ticket.mandate.actor == trigger.actor
}

/// The tickets in creation order, oldest first.
///
/// ## Examples
///
/// ```gleam
/// assert state.tickets_oldest_first(state.start(config)) == []
/// ```
pub fn tickets_oldest_first(state: State) -> List(Ticket) {
  state.order
  |> list.reverse
  |> list.filter_map(fn(id) { dict.get(state.tickets, id) })
}

/// The assignment currently holding a slot: pending or running.
///
/// ## Examples
///
/// ```gleam
/// // -> option.None for a ticket with no assignment
/// ```
pub fn active_assignment(ticket: Ticket) -> Option(Assignment) {
  case list.find(ticket.assignments, holds_slot) {
    Ok(found) -> Some(found)
    Error(Nil) -> None
  }
}

/// Whether an assignment holds a slot.
///
/// ## Examples
///
/// ```gleam
/// let a = state.Assignment(1, option.None, state.General, model.ByRouting, state.AssignmentPending)
/// assert state.holds_slot(a)
/// ```
pub fn holds_slot(assignment: Assignment) -> Bool {
  case assignment.status {
    AssignmentPending -> True
    AssignmentRunning -> True
    AssignmentDone(_) -> False
  }
}

/// How many assignments hold a slot of this kind across the project.
///
/// ## Examples
///
/// ```gleam
/// assert state.slots_used(state.start(config), state.General) == 0
/// ```
pub fn slots_used(state: State, kind: SlotKind) -> Int {
  state.tickets
  |> dict.values
  |> list.flat_map(fn(ticket) { ticket.assignments })
  |> list.count(fn(assignment) {
    holds_slot(assignment) && assignment.slot == kind
  })
}

/// The facts a stage is computed from.
///
/// ## Examples
///
/// ```gleam
/// // -> stage.Facts for the ticket
/// ```
pub fn facts(ticket: Ticket) -> stage.Facts {
  stage.Facts(
    outcome: ticket.outcome,
    delivery: delivery_fact(ticket),
    question: ticket.question,
    review: review_fact(ticket),
    latest: ticket.latest,
    heard: ticket.heard,
    assignment: assignment_fact(ticket),
    demand: ticket.demand,
    check: check_fact(ticket),
  )
}

/// A ticket's stage.
///
/// ## Examples
///
/// ```gleam
/// // -> stage.Queued for a ticket never assigned
/// ```
pub fn stage_of(ticket: Ticket) -> stage.Stage {
  stage.of(facts(ticket))
}

/// A failed check counts while it is about the head and no person has
/// published past it: a new head clears `rejected`, and a pass or a publish
/// moves the readiness out of `InProgress`.
fn check_fact(ticket: Ticket) -> stage.CheckFact {
  case ticket.rejected, ticket.readiness {
    Some(rejected), readiness.InProgress ->
      case ticket.head == Some(rejected.commit) {
        True -> stage.CheckFailing(rejected.handling)
        False -> stage.CheckClear
      }
    Some(_), readiness.AwaitingReview
    | Some(_), readiness.Ready(_)
    | Some(_), readiness.Published(_, _)
    | None, _
    -> stage.CheckClear
  }
}

fn delivery_fact(ticket: Ticket) -> stage.Delivery {
  case ticket.failed_inputs {
    [] -> stage.DeliveryClear
    [_, ..] -> stage.DeliveryFailed
  }
}

/// A pull request counts only when the ticket is ready or published, because
/// readiness is what lets the host open one. A ready or published ticket whose
/// pull request the host declined to open waits for a person all the same,
/// which is what `review` says.
fn review_fact(ticket: Ticket) -> stage.ReviewFact {
  case ticket.readiness, ticket.pull_request, ticket.review {
    readiness.AwaitingReview, _, _ -> stage.InReview
    readiness.Ready(_), Some(_), _ -> stage.PullRequestOpen
    readiness.Published(_, _), Some(_), _ -> stage.PullRequestOpen
    readiness.Ready(_), None, Some(_) -> stage.InReview
    readiness.Published(_, _), None, Some(_) -> stage.InReview
    readiness.Ready(_), None, None -> stage.NotInReview
    readiness.Published(_, _), None, None -> stage.NotInReview
    readiness.InProgress, _, _ -> stage.NotInReview
  }
}

/// The triggers that were offered without a decision and now wait for a
/// person, oldest first and then by id.
///
/// ## Examples
///
/// ```gleam
/// assert state.unrouted(state.start(config)) == []
/// ```
pub fn unrouted(state: State) -> List(TriggerRecord) {
  state.triggers
  |> dict.values
  |> list.filter(fn(stored) {
    case stored.fate {
      Decided(Unrouted(_)) -> True
      Decided(_) | Awaiting | Offered -> False
    }
  })
  |> list.sort(fn(a, b) {
    case int.compare(a.trigger.at_ms, b.trigger.at_ms) {
      order.Eq -> string.compare(a.trigger.id.value, b.trigger.id.value)
      other -> other
    }
  })
}

/// How many batches a trigger has been offered in.
///
/// ## Examples
///
/// ```gleam
/// assert state.offer_count(state.start(config), model.TriggerId("x")) == 0
/// ```
pub fn offer_count(state: State, id: TriggerId) -> Int {
  case dict.get(state.offers, id) {
    Ok(count) -> count
    Error(Nil) -> 0
  }
}

/// Say what the latest assignment is doing.
fn assignment_fact(ticket: Ticket) -> stage.AssignmentFact {
  case ticket.assignments {
    [] -> stage.NeverAssigned
    [latest, ..] ->
      case latest.status {
        AssignmentPending -> stage.LatestPending
        AssignmentRunning -> stage.LatestLive
        AssignmentDone(_) -> stage.LatestEnded
      }
  }
}

/// The gate's view of a source and rule pair, for a trigger that came at `at_ms`.
///
/// A verdict is current when it passed under the policy version in force. The day
/// is the 24 hours before the trigger, by the times the host gave the triggers, so a
/// replay counts as the first run did.
///
/// ## Examples
///
/// ```gleam
/// let pair = state.pair(state.start(config), model.SourceId("s"), option.None, 0)
/// assert pair.mode == model.Off
/// ```
pub fn pair(
  state: State,
  source: SourceId,
  rule: Option(RuleId),
  at_ms: Int,
) -> gate.Pair {
  case rule {
    None -> gate.Pair(None, model.Off, gate.VerdictMissing, gate.DayIsFull)
    Some(rule_id) ->
      gate.Pair(
        rule,
        mode_of(state, source, rule_id),
        verdict_of(state, source, rule_id),
        room_of(state, source, rule_id, at_ms),
      )
  }
}

/// Whether the pair's day has room for a trigger that came at `at_ms`. Only what
/// reached a worker counts, whether it opened a ticket or joined one, because each
/// costs a model's work. A person's explicit request is not the pair's to count.
fn room_of(
  state: State,
  source: SourceId,
  rule: RuleId,
  at_ms: Int,
) -> gate.Room {
  let day_ago = at_ms - 86_400_000
  let reached =
    dict.values(state.triggers)
    |> list.count(fn(stored) {
      let trigger = stored.trigger
      trigger.source == source
      && trigger.at_ms > day_ago
      && inferred_under(stored, rule)
      && reached_a_worker(stored.fate)
    })

  // The trigger that asks is not decided yet, so it is not among them.
  case reached < gate.max_limited_a_day {
    True -> gate.RoomLeft
    False -> gate.DayIsFull
  }
}

/// Whether a ticket's workers have only an allowance (`gate.allowance`): nobody who
/// may ask for work has written to it, and no verdict ever spoke for its rule. A
/// ticket keeps its allowance when the owner turns the rule off, and one whose first
/// message is no longer kept has one too.
///
/// A rule in `Auto` falls back to `Observe` whenever its verdict goes stale, such as
/// on an update. What it had opened keeps running, so a rule outside `Limited` is
/// asked for any verdict and not for a current one.
///
/// ## Examples
///
/// ```gleam
/// // state.has_allowance(state, ticket)
/// ```
pub fn has_allowance(state: State, ticket: Ticket) -> Bool {
  let unasked =
    ticket.mandate.strength == model.Inferred && !asked_for(state, ticket.id)

  // The rule is the one that let the first message in.
  case unasked, record(state, ticket.origin) {
    False, _ -> False
    True, Error(_) -> True
    True, Ok(stored) ->
      case stored.trigger.inputs.rule {
        None -> True
        Some(matched) -> {
          let source = stored.trigger.source

          mode_of(state, source, matched.rule) == model.Limited
          || !dict.has_key(state.verdicts, #(source, matched.rule))
        }
      }
  }
}

/// Whether a message of somebody who may ask for work reached the ticket. A note that
/// the router wrote is nobody's request.
fn asked_for(state: State, id: TicketId) -> Bool {
  use stored <- list.any(dict.values(state.triggers))

  // The four fates are the ones of `reached_a_worker`, with the ticket they name.
  case stored.admission, stored.fate {
    gate.Admitted(model.Explicit, _, _), Decided(Accepted(ticket))
    | gate.Admitted(model.Explicit, _, _), Decided(Attached(ticket))
    | gate.Admitted(model.Explicit, _, _), Decided(Resumed(ticket))
    | gate.Admitted(model.Explicit, _, _), Decided(Delivered(ticket))
    -> ticket == id && !model.is_note(stored.trigger)
    _, _ -> False
  }
}

/// Whether the gate let the trigger in by inference, under this rule.
fn inferred_under(stored: TriggerRecord, rule: RuleId) -> Bool {
  case stored.admission, stored.trigger.inputs.rule {
    gate.Admitted(model.Inferred, _, _), Some(matched) -> matched.rule == rule
    gate.Admitted(model.Inferred, _, _), None
    | gate.Admitted(model.Explicit, _, _), _
    | gate.NotAdmitted(_), _
    -> False
  }
}

/// Whether a trigger opened, joined or reopened a ticket.
///
/// ## Examples
///
/// ```gleam
/// assert !state.reached_a_worker(state.Offered)
/// ```
pub fn reached_a_worker(fate: Fate) -> Bool {
  case fate {
    Decided(Accepted(_))
    | Decided(Attached(_))
    | Decided(Resumed(_))
    | Decided(Delivered(_)) -> True
    Decided(OwnMessage)
    | Decided(RecordedOnly)
    | Decided(StoppedTicket(_))
    | Decided(Ignored)
    | Decided(Answered)
    | Decided(Shed)
    | Decided(WouldAccept)
    | Decided(Held(_))
    | Decided(Unrouted(_))
    | Awaiting
    | Offered -> False
  }
}

/// The mode of a pair; `Off` when none was set.
///
/// ## Examples
///
/// ```gleam
/// assert state.mode_of(state.start(config), model.SourceId("s"), model.RuleId("r")) == model.Off
/// ```
pub fn mode_of(state: State, source: SourceId, rule: RuleId) -> Mode {
  case dict.get(state.modes, #(source, rule)) {
    Ok(mode) -> mode
    Error(Nil) -> model.Off
  }
}

/// Whether a pair's verdict is current.
///
/// ## Examples
///
/// ```gleam
/// assert state.verdict_of(state.start(config), model.SourceId("s"), model.RuleId("r")) == gate.VerdictMissing
/// ```
pub fn verdict_of(
  state: State,
  source: SourceId,
  rule: RuleId,
) -> gate.VerdictState {
  let in_force = pin_of(state)

  // A pass counts only under exactly the pin in force. A pass measured under
  // any other pin is a record of the past and gates nothing. Only the live
  // lane unlocks `auto`: replay serves the router's recorded answers back, so
  // an unchanged gate always agrees with its own recording, whatever the
  // labels say, and it would pass a router that was never judged.
  case dict.get(state.verdicts, #(source, rule)) {
    Ok(Verdict(pin, model.VerdictPassed, model.Covers(lane: model.Live, ..)))
      if pin == in_force
    -> gate.VerdictCurrent
    Ok(_) -> gate.VerdictMissing
    Error(Nil) -> gate.VerdictMissing
  }
}

/// The policy version, prompt revision and model in force. A verdict is
/// current only when it was measured under exactly this.
///
/// ## Examples
///
/// ```gleam
/// assert state.pin_of(state.start(config)).policy_version == "v1"
/// ```
pub fn pin_of(state: State) -> model.Pin {
  model.Pin(
    policy_version: state.policy_version,
    prompt_revision: state.prompt_revision,
    model: state.router_model,
  )
}

/// How many triggers of a source carry a label, per rule. A label counts
/// toward the rule its trigger matched, so a trigger no rule matched counts
/// toward none.
///
/// ## Examples
///
/// ```gleam
/// assert state.labelled(state.start(config), model.SourceId("s"), model.RuleId("r")) == 0
/// ```
pub fn labelled(state: State, source: SourceId, rule: RuleId) -> Int {
  state.labels
  |> dict.keys
  |> list.count(fn(id) {
    case dict.get(state.triggers, id) {
      Ok(stored) ->
        stored.trigger.source == source
        && option.map(stored.trigger.inputs.rule, fn(matched) { matched.rule })
        == Some(rule)
      Error(Nil) -> False
    }
  })
}

/// How many open tickets of a source wait on a person.
///
/// ## Examples
///
/// ```gleam
/// assert state.waiting_on_person(state.start(config), model.SourceId("s")) == 0
/// ```
pub fn waiting_on_person(state: State, source: SourceId) -> Int {
  state.tickets
  |> dict.values
  |> list.count(fn(ticket) {
    ticket.mandate.source == source && stage.needs_person(stage_of(ticket))
  })
}

/// The commit a person can have checked again: the head, when the check
/// failed at it, or gave no result for it. A check that passed, a commit that
/// no check was asked about and a head a person published past have nothing
/// to run again.
///
/// ## Examples
///
/// ```gleam
/// // -> option.None for a ticket whose check has not failed
/// ```
pub fn recheckable(ticket: Ticket) -> Option(CommitId) {
  let open = ticket.authority == Granted && ticket.outcome == None

  // A failure at the head, or a check that gave no result for the commit it
  // was asked about, can be run again. Anything else has nothing to repeat.
  case open, ticket.head, ticket.rejected, ticket.readiness, ticket.review {
    True, Some(head), Some(rejected), readiness.InProgress, _ ->
      case rejected.commit == head {
        True -> Some(head)
        False -> None
      }
    True,
      Some(head),
      _,
      readiness.AwaitingReview,
      Some(model.CheckUnfinished(_))
    ->
      case ticket.last_checked == Some(head) {
        True -> Some(head)
        False -> None
      }
    _, _, _, _, _ -> None
  }
}

/// The commit a ticket's current readiness vouches for.
///
/// ## Examples
///
/// ```gleam
/// // -> option.None for a ticket still in progress
/// ```
pub fn vouched_commit(ticket: Ticket) -> Option(CommitId) {
  readiness.vouches_for(ticket.readiness)
}

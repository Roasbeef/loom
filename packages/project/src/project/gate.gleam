//// The gate: a pure decision about a trigger's strength and about whether
//// inferred work may be accepted.
////
//// Strength is the one fact the whole authority model rests on, so exactly
//// one function sets it and it reads only what the source supplied: the
//// sender's class from literal allowlists, whether the message addressed the
//// agent, whether it follows up on the sender's own ticket, and the rule
//// that matched. No model output reaches this module, and a routing event
//// has no field that could carry a strength. A router can therefore not
//// accept something "as explicit".
////
//// Two questions live here. `classify` answers who may start what: the
//// authority table, plus the generation limit that stops the project's own
//// output from feeding itself. `acceptance` answers whether an inferred
//// trigger may become work: only with a matching rule, in `Auto` with a
//// current passing verdict or in `Limited` while the day has room. `Observe` records what would have happened and
//// acts on nothing.

import gleam/int
import gleam/option.{type Option, None, Some}
import project/model.{
  type ApprovalGrant, type Basis, type Mode, type RuleId, type Strength,
  type Trigger, ApprovalsNotGranted, Auto, Explicit, FromAddressed,
  FromAutomation, FromComposer, FromFollowUp, FromOverheard, FromRule, Inferred,
  Limited, Observe, Off,
}

/// The most hops of the project's own output that may still produce inferred
/// work. A pull request that fails CI opens a ticket (generation 1), whose
/// pull request fails CI and opens another (generation 2); past this limit the
/// gate refuses to infer, so the loop ends. Explicit requests ignore it.
pub const max_generation: Int = 2

/// Whether the sender already owns a ticket on the trigger's thread.
pub type ThreadRelation {
  /// No ticket of the sender subscribes to the thread.
  UnrelatedThread

  /// A ticket of the sender subscribes to the thread.
  OwnTicketThread
}

/// Why a trigger was not admitted.
pub type Withheld {
  /// The sender is not listed and no rule admits them.
  SenderUnlisted

  /// The trigger descends from the project's own output too many times.
  PastGenerationLimit

  /// The project's own bot wrote it. The engine drops it before the gate.
  OwnOutput
}

/// The gate's verdict on a trigger.
pub type Admission {
  /// The trigger is let through at this strength.
  Admitted(
    /// Explicit or inferred.
    strength: Strength,
    /// Why.
    basis: Basis,
    /// What the matching rule grants beyond admission.
    approvals: ApprovalGrant,
  )

  /// The trigger is recorded on its thread and never delivered.
  NotAdmitted(
    /// Why.
    reason: Withheld,
  )
}

/// Decide a trigger's admission. First matching row of the authority table
/// wins; the generation limit applies to inferred rows only.
///
/// ## Examples
///
/// ```gleam
/// let trigger = model.Trigger(
///   id: model.TriggerId("c1"),
///   source: model.SourceId("composer"),
///   thread: model.ThreadId("th"),
///   actor: model.ActorId("me"),
///   inputs: model.Inputs(model.Owner, model.Addressed, option.None, model.AnswersWithheld),
///   generation: 0,
///   at_ms: 0,
/// )
/// assert gate.classify(trigger, gate.UnrelatedThread)
///   == gate.Admitted(model.Explicit, model.FromComposer, model.ApprovalsNotGranted)
/// ```
pub fn classify(trigger: Trigger, relation: ThreadRelation) -> Admission {
  let inputs = trigger.inputs

  // The sender's class selects the row of the authority table.
  let approvals = case inputs.rule {
    Some(matched) -> matched.approvals
    None -> ApprovalsNotGranted
  }

  // A person is explicit when following up on their own ticket or addressing
  // the agent, and inferred otherwise.
  case inputs.sender {
    model.Owner -> Admitted(Explicit, FromComposer, approvals)
    model.Person ->
      case relation, inputs.addressing {
        OwnTicketThread, _ -> Admitted(Explicit, FromFollowUp, approvals)
        UnrelatedThread, model.Addressed ->
          Admitted(Explicit, FromAddressed, approvals)
        UnrelatedThread, model.Unaddressed ->
          inferred(trigger, FromOverheard, approvals)
      }
    model.ListedBot -> inferred(trigger, FromAutomation, approvals)
    model.CiFailure -> inferred(trigger, FromAutomation, approvals)
    model.Unlisted ->
      case inputs.rule {
        Some(matched) -> inferred(trigger, FromRule(matched.rule), approvals)
        None -> NotAdmitted(SenderUnlisted)
      }
  }
}

/// An inferred admission, unless the trigger is too many hops from the
/// person who started the chain.
fn inferred(
  trigger: Trigger,
  basis: Basis,
  approvals: ApprovalGrant,
) -> Admission {
  case trigger.generation > max_generation {
    True -> NotAdmitted(PastGenerationLimit)
    False -> Admitted(Inferred, basis, approvals)
  }
}

/// Whether a verdict is current for a source and rule pair.
pub type VerdictState {
  /// A passing verdict measured under the policy version in force.
  VerdictCurrent

  /// No such verdict: none recorded, a failing one, or a stale version.
  VerdictMissing
}

/// The most triggers of one source and rule that may reach a worker in 24 hours
/// under `Limited`. Whoever can write to the source can use it up, so it is what a
/// flood costs the owner at most.
pub const max_limited_a_day: Int = 5

/// The most tokens the workers of one ticket may use, all of them together, when
/// the ticket began as inferred work of a rule without a verdict. Everything counts
/// that went to the model or came from it, as `charged` weighs it, because a day's
/// count alone does not say what a stranger's message costs.
pub const max_limited_tokens: Int = 3_000_000

/// How many tokens read from a provider's cache count as one that was not.
const cached_per_token: Int = 10

/// What a session's tokens count toward `max_limited_tokens`. Every call of a long
/// run reads all that came before it from the cache, so those tokens grow with the
/// square of the run and would be nearly all of the count, at a small part of the
/// price. They count a tenth, rounded up, and so never nothing.
///
/// ## Examples
///
/// ```gleam
/// assert gate.charged(fresh: 100, cached: 1001) == 201
/// ```
pub fn charged(fresh fresh: Int, cached cached: Int) -> Int {
  fresh + { cached + cached_per_token - 1 } / cached_per_token
}

/// The longest those workers may be at work, in milliseconds. It is the bound for a
/// provider that does not say what was used.
pub const max_limited_run_ms: Int = 3_600_000

/// Whether such a ticket's workers may go on, and if not, why, in the host's words.
///
/// ## Examples
///
/// ```gleam
/// assert gate.allowance(tokens: 10, ran_ms: 10) == Ok(Nil)
/// ```
pub fn allowance(
  tokens tokens: Int,
  ran_ms ran_ms: Int,
) -> Result(Nil, String) {
  case tokens >= max_limited_tokens, ran_ms >= max_limited_run_ms {
    False, False -> Ok(Nil)
    True, _ ->
      Error(
        "the work used the "
        <> int.to_string(max_limited_tokens)
        <> " tokens that it may use when nobody asked for it. Write to the ticket to let it go on",
      )
    False, True ->
      Error(
        "the work ran for the "
        <> int.to_string(max_limited_run_ms / 60_000)
        <> " minutes that it may run when nobody asked for it. Write to the ticket to let it go on",
      )
  }
}

/// Whether `Limited` still lets a trigger of the pair through today.
pub type Room {
  /// Fewer than `max_limited_a_day` reached a worker in the last 24 hours.
  RoomLeft

  /// That many did.
  DayIsFull
}

/// What the gate needs to know about a source and rule pair.
pub type Pair {
  Pair(
    /// The rule that matched the trigger, if any.
    rule: Option(RuleId),
    /// The pair's mode.
    mode: Mode,
    /// Whether its verdict is current.
    verdict: VerdictState,
    /// Whether the day has room, which only `Limited` asks.
    room: Room,
  )
}

/// Why an inferred trigger may not be accepted.
pub type AcceptRefusal {
  /// No rule matched.
  NoMatchingRule

  /// The pair is `Off`.
  ModeIsOff

  /// The pair is `Auto` without a current passing verdict.
  NoCurrentVerdict

  /// The pair is `Limited` and has had its `max_limited_a_day`.
  EnoughToday
}

/// What accepting a trigger should do.
pub type Acceptance {
  /// Go ahead.
  Proceed

  /// Record that this would have been accepted, and act on nothing.
  RecordOnly

  /// Refuse.
  Refuse(
    /// Why.
    reason: AcceptRefusal,
  )
}

/// Decide whether a trigger of this strength may be accepted. Explicit
/// requests work in every mode. Inferred ones need a matching rule and, to act,
/// `Auto` with a current verdict or `Limited` with room in the day.
///
/// ## Examples
///
/// ```gleam
/// let pair = gate.Pair(option.Some(model.RuleId("r")), model.Auto, gate.VerdictMissing, gate.RoomLeft)
/// assert gate.acceptance(model.Inferred, pair)
///   == gate.Refuse(gate.NoCurrentVerdict)
/// ```
///
/// ```gleam
/// let pair = gate.Pair(option.None, model.Off, gate.VerdictMissing, gate.RoomLeft)
/// assert gate.acceptance(model.Explicit, pair) == gate.Proceed
/// ```
pub fn acceptance(strength: Strength, pair: Pair) -> Acceptance {
  case strength, pair.rule {
    Explicit, _ -> Proceed
    Inferred, None -> Refuse(NoMatchingRule)
    Inferred, Some(_) ->
      case pair.mode, pair.verdict, pair.room {
        Off, _, _ -> Refuse(ModeIsOff)
        Observe, _, _ -> RecordOnly
        Auto, VerdictCurrent, _ -> Proceed
        Auto, VerdictMissing, _ -> Refuse(NoCurrentVerdict)
        Limited, _, RoomLeft -> Proceed
        Limited, _, DayIsFull -> Refuse(EnoughToday)
      }
  }
}

/// Whether a mode may be set for a pair with this verdict. `Auto` needs a
/// current passing verdict; the other modes need nothing.
///
/// ## Examples
///
/// ```gleam
/// assert gate.mode_allowed(model.Auto, gate.VerdictMissing) == Error(Nil)
/// ```
///
/// ```gleam
/// assert gate.mode_allowed(model.Observe, gate.VerdictMissing) == Ok(Nil)
/// ```
pub fn mode_allowed(mode: Mode, verdict: VerdictState) -> Result(Nil, Nil) {
  case mode, verdict {
    Auto, VerdictMissing -> Error(Nil)
    Auto, VerdictCurrent -> Ok(Nil)
    Observe, _ -> Ok(Nil)
    Limited, _ -> Ok(Nil)
    Off, _ -> Ok(Nil)
  }
}

//// The candidate queue in front of the router: bounded per source, explicit
//// first, and shed from the inferred end.
////
//// The project has an adversary who can write comments, and the resources
//// they can spend are tokens and a person's attention. Tokens are protected
//// before any model runs, which is why every check in this module is pure.
//// An inferred candidate is held back when its source's tickets already wait
//// on a person beyond the attention limit, when the token ceiling is reached,
//// or when the gate would refuse to accept it anyway. Each source's queue is
//// bounded: when it is full an arriving inferred candidate is shed, and an
//// arriving explicit one makes room by shedding the oldest queued inferred
//// candidate of that source. An explicit candidate is never dropped. When no
//// inferred candidate is left to shed, explicit ones queue past the bound,
//// because refusing a person is worse than a long queue.
////
//// The router is offered at most `max_offer` candidates per turn, explicit
//// first, and only one batch is out at a time. Candidates that arrive during
//// a turn wait, and drain together at the next checkpoint. An owner's posts go
//// out in a batch of their own, ahead of the rest, once the ledger says so
//// (`event.OwnerPostsApart`): an answer is then not held up behind a queue of
//// comments, and no stranger's text arrives in the turn that writes it.

import gleam/dict
import gleam/list
import gleam/option
import gleam/result
import project/asking
import project/event.{type Effect, OfferCandidates}
import project/gate.{Admitted, NotAdmitted, Proceed, RecordOnly, Refuse}
import project/model.{type TriggerId, CeilingReached, Explicit, Inferred}
import project/state.{
  type State, type TriggerRecord, Awaiting, Decided, HeldByAnswers,
  HeldByAttention, HeldByCeiling, HeldByGate, Offered, RouterBusy, RouterIdle,
}

/// The most candidates one `OfferCandidates` effect carries.
pub const max_offer: Int = 20

/// The most batches one candidate goes out in. A router that lets a candidate
/// go unrouted this many times is not going to decide it, and offering it
/// again would spend a model turn each time for nothing. The candidate then
/// becomes `Unrouted` and waits for a person.
pub const max_offers: Int = 3

/// The most inferred triggers one actor of a source may put in front of the
/// router within `actor_window_ms`. The next is shed and recorded as shed, and
/// a person can queue it again. Explicit triggers have no cap.
pub const actor_cap: Int = 20

/// The window `actor_cap` is counted over, in milliseconds.
pub const actor_window_ms: Int = 3_600_000

/// Whether `actor_cap` applies when a trigger is considered.
pub type RateCap {
  /// Count the actor's recent inferred triggers against `actor_cap`.
  CapApplies

  /// Skip the count. A person who queues a trigger again has decided that it
  /// is worth a router turn, and the actor's other triggers in the window
  /// would otherwise shed it again at once.
  CapWaived
}

/// Put an admitted, undelivered trigger in front of the router, or hold or
/// shed it. Returns the offer effect when a batch goes out.
///
/// ## Examples
///
/// ```gleam
/// // -> #(state, [OfferCandidates([id])]) for an explicit trigger and an idle router
/// ```
pub fn consider(current: State, id: TriggerId) -> #(State, List(Effect)) {
  consider_under(current, id, CapApplies)
}

/// `consider` with the rate cap named. Only `requeue` waives it.
fn consider_under(
  current: State,
  id: TriggerId,
  cap: RateCap,
) -> #(State, List(Effect)) {
  case state.record(current, id) {
    Error(_) -> #(current, [])
    Ok(stored) -> consider_record(current, stored, cap)
  }
}

/// Route an admitted trigger by strength; one the gate did not admit never
/// queues.
fn consider_record(
  current: State,
  stored: TriggerRecord,
  cap: RateCap,
) -> #(State, List(Effect)) {
  case stored.admission {
    NotAdmitted(_) -> #(current, [])
    Admitted(Explicit, _, _) -> enqueue(current, stored)
    Admitted(Inferred, _, _) -> consider_inferred(current, stored, cap)
  }
}

/// An inferred candidate passes the gate's view of its pair, or the rule for
/// answers when the gate would refuse it as work, and then the attention limit and the ceiling before it is even queued.
fn consider_inferred(
  current: State,
  stored: TriggerRecord,
  cap: RateCap,
) -> #(State, List(Effect)) {
  let trigger = stored.trigger
  let rule = option.map(trigger.inputs.rule, fn(matched) { matched.rule })
  let pair = state.pair(current, trigger.source, rule, trigger.at_ms)

  // The gate's view of the pair decides whether an inferred candidate is worth
  // a router turn. One that can't become work is still worth it when the router
  // may answer it, and `route` refuses to do anything else with it.
  // So is one the owner asked to have read: a note needs a turn, and a turn is
  // what the load checks below ration.
  case
    gate.acceptance(Inferred, pair),
    asking.may_answer(current, trigger),
    asking.overheard(stored)
  {
    Proceed, _, _ | RecordOnly, _, _ | Refuse(_), Ok(Nil), _ ->
      consider_load(current, stored, cap)
    Refuse(_), Error(_), True -> consider_load(current, stored, cap)
    Refuse(_), Error(event.AnsweredEnough(_)), False ->
      hold(current, trigger.id, HeldByAnswers)
    Refuse(reason), Error(_), False ->
      hold(current, trigger.id, HeldByGate(reason))
  }
}

/// Load checks, after the gate has no objection.
fn consider_load(
  current: State,
  stored: TriggerRecord,
  cap: RateCap,
) -> #(State, List(Effect)) {
  let trigger = stored.trigger
  let attended =
    state.waiting_on_person(current, trigger.source)
    > current.config.attention_limit

  // Attention and the token ceiling hold inferred candidates back before they
  // cost a model call. An actor past its rate cap is shed, which keeps one
  // account from filling the source's queue however many comments it writes.
  case attended, current.ceiling {
    True, _ -> hold(current, trigger.id, HeldByAttention)
    False, CeilingReached -> hold(current, trigger.id, HeldByCeiling)
    False, model.CeilingClear ->
      case cap, over_rate_cap(current, trigger) {
        CapApplies, True -> #(
          state.set_fate(current, trigger.id, Decided(state.Shed)),
          [],
        )
        CapApplies, False | CapWaived, _ -> enqueue(current, stored)
      }
  }
}

/// Whether the trigger's actor already has `actor_cap` inferred triggers on
/// this source within `actor_window_ms` before it. Held triggers do not count,
/// because they cost the router nothing. The count reads the stored triggers,
/// whose number the ledger's retention bounds.
fn over_rate_cap(current: State, trigger: model.Trigger) -> Bool {
  let earliest = trigger.at_ms - actor_window_ms
  let recent =
    dict.values(current.triggers)
    |> list.count(fn(other) {
      let same_actor =
        other.trigger.source == trigger.source
        && other.trigger.actor == trigger.actor
        && other.trigger.id != trigger.id
      same_actor
      && other.trigger.at_ms >= earliest
      && is_inferred(other)
      && !is_held(other)
    })
  recent >= actor_cap
}

/// Whether a hold kept the trigger from the router.
fn is_held(stored: TriggerRecord) -> Bool {
  case stored.fate {
    Decided(state.Held(_)) -> True
    Decided(_) | Awaiting | Offered -> False
  }
}

/// Settle a trigger as held, with the reason, so that a person can see why it
/// never reached the router.
fn hold(
  current: State,
  id: TriggerId,
  reason: state.Hold,
) -> #(State, List(Effect)) {
  #(state.set_fate(current, id, Decided(state.Held(reason))), [])
}

/// Queue a candidate, shedding to keep its source within the bound.
fn enqueue(current: State, stored: TriggerRecord) -> #(State, List(Effect)) {
  let trigger = stored.trigger
  let full = queued_from(current, trigger.source) >= current.config.queue_limit

  // A full source queue sheds an inferred arrival and makes room for an
  // explicit one; otherwise the candidate queues.
  case full, stored.admission {
    False, _ -> offer(append(current, trigger.id))
    True, Admitted(Inferred, _, _) -> #(
      state.set_fate(current, trigger.id, Decided(state.Shed)),
      [],
    )
    True, Admitted(Explicit, _, _) ->
      offer(append(make_room(current, trigger.source), trigger.id))
    True, NotAdmitted(_) -> #(current, [])
  }
}

fn append(current: State, id: TriggerId) -> State {
  let queued = state.set_fate(current, id, Awaiting)
  state.State(..queued, queue: list.append(queued.queue, [id]))
}

/// Count a source's queued candidates.
fn queued_from(current: State, source: model.SourceId) -> Int {
  list.count(current.queue, fn(id) {
    case state.record(current, id) {
      Ok(stored) -> stored.trigger.source == source
      Error(_) -> False
    }
  })
}

/// Shed the oldest queued inferred candidate of the source, if there is one.
/// With none, nothing is shed and the explicit candidate queues past the bound.
fn make_room(current: State, source: model.SourceId) -> State {
  let victim =
    list.find(current.queue, fn(id) {
      case state.record(current, id) {
        Ok(stored) -> stored.trigger.source == source && is_inferred(stored)
        Error(_) -> False
      }
    })

  // With no queued inferred candidate to shed, nothing is dropped and the
  // explicit candidate queues past the bound.
  case victim {
    Error(Nil) -> current
    Ok(id) -> {
      let shed = state.set_fate(current, id, Decided(state.Shed))
      state.State(
        ..shed,
        queue: list.filter(shed.queue, fn(other) { other != id }),
      )
    }
  }
}

/// Whether the gate admitted the trigger at inferred strength.
fn is_inferred(stored: TriggerRecord) -> Bool {
  case stored.admission {
    Admitted(Inferred, _, _) -> True
    Admitted(Explicit, _, _) -> False
    NotAdmitted(_) -> False
  }
}

/// Offer the router a batch when it is idle and something is eligible.
/// Explicit candidates go first, then inferred ones unless the ceiling is
/// reached, up to `max_offer`.
///
/// ## Examples
///
/// ```gleam
/// // -> #(state, []) while a batch is already out
/// ```
pub fn offer(current: State) -> #(State, List(Effect)) {
  case current.router {
    RouterBusy -> #(current, [])
    RouterIdle -> offer_batch(current, batch(current))
  }
}

/// Hand a batch to the router and mark each candidate offered.
fn offer_batch(current: State, ids: List(TriggerId)) -> #(State, List(Effect)) {
  // An empty batch offers nothing; otherwise the router takes the batch and
  // the rest wait for its turn to end.
  case ids {
    [] -> #(current, [])
    [_, ..] -> {
      // Each candidate in the batch has now been offered one more time. The
      // count is what `turn_ended` reads to stop offering it.
      let marked =
        list.fold(ids, current, fn(acc, id) {
          let counted =
            state.State(
              ..acc,
              offers: dict.insert(
                acc.offers,
                id,
                state.offer_count(acc, id) + 1,
              ),
            )
          state.set_fate(counted, id, Offered)
        })
      let remaining =
        list.filter(marked.queue, fn(id) { !list.contains(ids, id) })
      #(
        state.State(
          ..marked,
          queue: remaining,
          offered: list.append(marked.offered, ids),
          router: RouterBusy,
        ),
        [OfferCandidates(ids)],
      )
    }
  }
}

/// The next batch, at most `max_offer` candidates: the owner's posts alone when
/// there are any and they are offered apart, and everything eligible otherwise.
fn batch(current: State) -> List(TriggerId) {
  // A ledger from before the rule has no owner's batch, however many posts wait.
  let owned = case current.offering {
    state.OwnerPostsFirst -> list.filter(current.queue, is_owned(current, _))
    state.OffersTogether -> []
  }

  // Whatever waits behind the owner's posts goes out when their turn ends.
  case owned {
    [_, ..] -> list.take(owned, max_offer)
    [] -> list.take(eligible(current), max_offer)
  }
}

fn is_owned(current: State, id: TriggerId) -> Bool {
  case state.record(current, id) {
    Ok(stored) -> model.from_owner(stored.trigger)
    Error(_) -> False
  }
}

/// What may be offered now: explicit candidates in arrival order, then inferred
/// ones while the ceiling is clear.
fn eligible(current: State) -> List(TriggerId) {
  let #(explicit, inferred) =
    list.partition(current.queue, fn(id) {
      case state.record(current, id) {
        Ok(stored) -> !is_inferred(stored)
        Error(_) -> False
      }
    })

  // The ceiling removes inferred candidates from the next batch.
  case current.ceiling {
    CeilingReached -> explicit
    model.CeilingClear -> list.append(explicit, inferred)
  }
}

/// End the router's turn: candidates it left unrouted go to the back of the
/// queue, and the next batch is offered. A candidate that has been offered
/// `max_offers` times goes to a person instead, as `Unrouted`, whatever its
/// strength: an explicit trigger is never dropped, and here it is recorded
/// where the board shows it. An overheard message (`asking.overheard`) is the
/// exception: silence about it settles it as ignored.
///
/// ## Examples
///
/// ```gleam
/// // -> #(state, []) with an empty queue
/// ```
pub fn turn_ended(current: State) -> #(State, List(Effect)) {
  let settled =
    list.fold(current.offered, current, fn(acc, id) {
      let offers = state.offer_count(acc, id)

      // A candidate with offers to spare queues again; one without becomes a
      // record for a person.
      // Nobody asked anything with an overheard message, so a router that said
      // nothing about one has decided, and no person has to look at it.
      let overheard =
        state.record(acc, id)
        |> result.map(fn(stored) { asking.overheard(stored) })
        |> result.unwrap(False)

      // Silence settles an overheard message. Anything else is offered again
      // until its offers run out.
      case overheard, offers >= max_offers {
        True, _ -> state.set_fate(acc, id, Decided(state.Ignored))
        False, True ->
          state.set_fate(
            acc,
            id,
            Decided(state.Unrouted(state.NoDecision(offers))),
          )
        False, False -> append(acc, id)
      }
    })
  offer(state.State(..settled, offered: [], router: RouterIdle))
}

/// Queue a stored trigger the router ignored, answered, never decided, or that
/// was shed or never offered, for a fresh evaluation. Triggers still queued, offered or already
/// routed to work are refused. A requeued trigger starts its count of offers
/// again, because a person asked for it, and it is not held to the actor's
/// rate cap a second time: the actor's other triggers in the window are what
/// shed it, so counting them again would make the requeue of a shed trigger a
/// no-op for the rest of the hour.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotRequeueable(id)) for a trigger that became a ticket
/// ```
pub fn requeue(current: State, id: TriggerId) -> state.Step {
  use stored <- result.try(state.record(current, id))

  // A requeued trigger is decided afresh, so the agent an earlier pass chose
  // for it goes with its offers.
  let fresh =
    state.clear_agent(
      state.State(..current, offers: dict.delete(current.offers, id)),
      id,
    )

  // Only a trigger that was ignored, answered, shed, held, left unrouted or
  // merely recorded as would-accept can be evaluated again.
  case stored.fate {
    Decided(state.Ignored) -> Ok(consider_under(fresh, id, CapWaived))
    Decided(state.Answered) -> Ok(consider_under(fresh, id, CapWaived))
    Decided(state.Shed) -> Ok(consider_under(fresh, id, CapWaived))
    Decided(state.Held(_)) -> Ok(consider_under(fresh, id, CapWaived))
    Decided(state.WouldAccept) -> Ok(consider_under(fresh, id, CapWaived))
    Decided(state.Unrouted(_)) -> Ok(consider_under(fresh, id, CapWaived))
    Awaiting -> Error(event.NotRequeueable(id))
    Offered -> Error(event.NotRequeueable(id))
    Decided(state.OwnMessage) -> Error(event.NotRequeueable(id))
    Decided(state.RecordedOnly) -> Error(event.NotRequeueable(id))
    Decided(state.Delivered(_)) -> Error(event.NotRequeueable(id))
    Decided(state.Accepted(_)) -> Error(event.NotRequeueable(id))
    Decided(state.Attached(_)) -> Error(event.NotRequeueable(id))
    Decided(state.Resumed(_)) -> Error(event.NotRequeueable(id))
    Decided(state.StoppedTicket(_)) -> Error(event.NotRequeueable(id))
  }
}

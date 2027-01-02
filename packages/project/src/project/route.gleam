//// What the router may do with a candidate: accept, attach, resume, stop,
//// answer or ignore.
////
//// The router reads hostile text by design, so this module assumes it can be
//// turned and bounds what that buys. A router can only route a trigger it was
//// offered. It cannot set strength, because its events carry none: the gate
//// fixed that when the trigger arrived, and `work.open` builds the mandate
//// from the stored verdict. Accepting, attaching or resuming with an inferred
//// trigger needs the gate's `Proceed`, and in `Observe` mode records
//// `WouldAccept` and changes nothing else. Attaching or resuming with an
//// inferred trigger onto a ticket whose mandate is explicit is refused in
//// every mode, because that worker holds more authority than inferred text may
//// steer; the router may accept the trigger as a ticket of its own. Stopping needs a trigger the gate
//// admitted as a person's explicit message, because a bot's comment must not
//// be able to stop a person's ticket. A trigger accepted twice makes one
//// ticket, because the ticket id derives from the trigger id.
////
//// A routing decision refers to other records only by id, and an id the state
//// does not hold refuses the whole decision before anything changes.

import gleam/list
import gleam/option
import gleam/result
import project/asking
import project/event.{type Refusal}
import project/gate.{Admitted, NotAdmitted, Proceed, RecordOnly, Refuse}
import project/model.{
  type Routing, type TicketId, type TriggerId, Accept, Attach, Explicit,
  Inferred, Resume,
}
import project/news
import project/schedule
import project/state.{
  type State, type Step, type TriggerRecord, Decided, Granted, Offered,
  Withdrawn,
}
import project/work

/// Apply one routing decision.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotOffered(id)) for a trigger the router was not shown
/// ```
pub fn route(current: State, routing: Routing) -> Step {
  use stored <- result.try(state.record(current, routing.trigger))

  // Only a candidate the router was offered can be routed, and routing an
  // accepted trigger again is a no-op.
  case stored.fate {
    Offered -> routed(current, stored, routing)
    Decided(state.Accepted(_)) ->
      case routing.kind {
        Accept(_) -> Ok(#(current, []))
        Attach(_) -> Error(event.NotOffered(routing.trigger))
        Resume(_) -> Error(event.NotOffered(routing.trigger))
      }
    Decided(_) -> Error(event.NotOffered(routing.trigger))
    state.Awaiting -> Error(event.NotOffered(routing.trigger))
  }
}

/// Check a routing's references and the gate's acceptance, then act on it.
fn routed(current: State, stored: TriggerRecord, routing: Routing) -> Step {
  use _ <- result.try(check_references(current, routing))
  use acceptance <- result.try(authorize(current, stored))

  // The gate's acceptance decides whether the routing acts, is only recorded,
  // or is refused.
  case acceptance {
    RecordOnly -> Ok(#(settle(current, routing.trigger, state.WouldAccept), []))
    Proceed -> proceed(current, stored, routing)
    Refuse(reason) -> Error(event.AcceptRefused(reason))
  }
}

/// Every id a routing names must be one the state holds.
fn check_references(current: State, routing: Routing) -> Result(Nil, Refusal) {
  use _ <- result.try(
    result.all(list.map(routing.holds, fn(id) { state.record(current, id) })),
  )
  use _ <- result.try(
    result.all(
      list.map(routing.related, fn(link) { state.ticket(current, link.0) }),
    ),
  )

  // A hand-back reference, when present, must name a stored trigger.
  case routing.prior_hand_back {
    option.Some(id) -> result.map(state.record(current, id), fn(_) { Nil })
    option.None -> Ok(Nil)
  }
}

/// What the gate says about acting on this trigger.
fn authorize(
  current: State,
  stored: TriggerRecord,
) -> Result(gate.Acceptance, Refusal) {
  // A trigger the gate did not admit cannot be acted on.
  case stored.admission {
    NotAdmitted(_) -> Error(event.TriggerNotAdmitted(stored.trigger.id))
    Admitted(strength, _, _) -> {
      let trigger = stored.trigger
      let rule = option.map(trigger.inputs.rule, fn(matched) { matched.rule })
      let pair = state.pair(current, trigger.source, rule, trigger.at_ms)
      Ok(gate.acceptance(strength, pair))
    }
  }
}

/// Carry out an authorized routing by its kind.
fn proceed(current: State, stored: TriggerRecord, routing: Routing) -> Step {
  let id = routing.trigger

  // The route kind decides whether a ticket is opened, extended or reopened.
  case routing.kind {
    Accept(title) -> {
      let opened = work.open(current, stored, title, routing)
      let decision = state.Accepted(model.ticket_for(id))
      Ok(schedule.run(settle(opened, id, decision)))
    }
    Attach(ticket) -> attach(current, routing, ticket)
    Resume(ticket) -> resume(current, routing, ticket)
  }
}

/// Attach a trigger to an open ticket.
fn attach(current: State, routing: Routing, id: TicketId) -> Step {
  use ticket <- result.try(state.ticket(current, id))
  use _ <- result.try(inferred_onto_explicit(current, routing, ticket))

  // Only an open ticket with a standing mandate takes an attachment.
  case ticket.authority, ticket.outcome {
    Withdrawn(_), _ -> Error(event.TicketWithdrawn(id))
    Granted, option.Some(_) -> Error(event.TicketEnded(id))
    Granted, option.None ->
      hand_over(current, routing, ticket, state.Attached(id))
  }
}

/// Reopen an ended ticket with a trigger.
fn resume(current: State, routing: Routing, id: TicketId) -> Step {
  use ticket <- result.try(state.ticket(current, id))
  use _ <- result.try(inferred_onto_explicit(current, routing, ticket))

  // Only an ended ticket whose mandate stands can be resumed. A person's stop
  // never resumes.
  case ticket.authority, ticket.outcome {
    Withdrawn(_), _ -> Error(event.TicketWithdrawn(id))
    Granted, option.None -> Error(event.TicketNotEnded(id))
    Granted, option.Some(_) -> {
      let reopened = state.Ticket(..ticket, outcome: option.None)
      hand_over(current, routing, reopened, state.Resumed(id))
    }
  }
}

/// Refuse an inferred trigger for a ticket whose mandate is explicit.
fn inferred_onto_explicit(
  current: State,
  routing: Routing,
  ticket: state.Ticket,
) -> Result(Nil, Refusal) {
  use stored <- result.try(state.record(current, routing.trigger))

  // The trigger's strength is the gate's stored verdict, never the router's.
  // Only the pair of an inferred trigger and an explicit mandate is refused.
  case stored.admission, ticket.mandate.strength {
    Admitted(Inferred, _, _), Explicit ->
      Error(event.InferredOntoExplicit(routing.trigger, ticket.id))
    Admitted(Inferred, _, _), Inferred -> Ok(Nil)
    Admitted(Explicit, _, _), _ -> Ok(Nil)
    NotAdmitted(_), _ -> Ok(Nil)
  }
}

/// Give an open ticket the trigger: subscribe it to the thread, deliver or
/// queue the input, and start a session if one is wanted and a slot is free.
fn hand_over(
  current: State,
  routing: Routing,
  ticket: state.Ticket,
  decision: state.Decision,
) -> Step {
  use stored <- result.try(state.record(current, routing.trigger))
  let noted = state.Ticket(..ticket, routings: [routing, ..ticket.routings])
  let linked =
    work.subscribe(
      state.put_ticket(current, noted),
      ticket.id,
      stored.trigger.thread,
    )
  let #(delivered, effects) =
    work.deliver_to(linked, ticket.id, routing.trigger)
  let #(scheduled, started) =
    schedule.run(settle(delivered, routing.trigger, decision))
  Ok(#(scheduled, list.append(effects, started)))
}

/// Fix a routed trigger's fate and take it off the router's table.
fn settle(current: State, id: TriggerId, decision: state.Decision) -> State {
  let decided = state.set_fate(current, id, Decided(decision))
  state.State(
    ..decided,
    offered: list.filter(decided.offered, fn(other) { other != id }),
  )
}

/// Keep the agent that Jev chose for the work an offered candidate may open.
/// A choice made again for the same trigger replaces the first, since the
/// last pass is the one whose routing follows.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotOffered(id)) for a trigger the router was not shown
/// ```
pub fn choose_agent(current: State, trigger: TriggerId, agent: String) -> Step {
  use stored <- result.try(state.record(current, trigger))

  // Only an offered candidate has routing still to come.
  case stored.fate {
    Offered -> Ok(#(state.set_agent(current, trigger, agent), []))
    Decided(_) -> Error(event.NotOffered(trigger))
    state.Awaiting -> Error(event.NotOffered(trigger))
  }
}

/// The router stopped a ticket on a person's explicit message.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotAPersonsMessage(id)) for an inferred trigger
/// ```
pub fn stop(current: State, trigger: TriggerId, ticket: TicketId) -> Step {
  use stored <- result.try(state.record(current, trigger))

  // Only an offered trigger that the gate admitted as a person's explicit
  // message can stop a ticket.
  case stored.fate {
    Offered ->
      case stored.admission {
        Admitted(Explicit, _, _) -> stop_offered(current, trigger, ticket)
        Admitted(Inferred, _, _) -> Error(event.NotAPersonsMessage(trigger))
        NotAdmitted(_) -> Error(event.NotAPersonsMessage(trigger))
      }
    Decided(_) -> Error(event.NotOffered(trigger))
    state.Awaiting -> Error(event.NotOffered(trigger))
  }
}

/// Withdraw the ticket's mandate on the strength of an offered explicit
/// trigger.
fn stop_offered(current: State, trigger: TriggerId, id: TicketId) -> Step {
  use #(stopped, effects) <- result.try(work.message_stopped(
    current,
    id,
    trigger,
  ))
  Ok(#(settle(stopped, trigger, state.StoppedTicket(id)), effects))
}

/// The router ignored a candidate. The ignore stays in the ledger and a
/// person can requeue the trigger.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotOffered(id)) for a trigger the router was not shown
/// ```
pub fn ignore(current: State, trigger: TriggerId) -> Step {
  use stored <- result.try(state.record(current, trigger))

  // Only an offered candidate can be ignored.
  case stored.fate {
    Offered -> Ok(#(settle(current, trigger, state.Ignored), []))
    Decided(_) -> Error(event.NotOffered(trigger))
    state.Awaiting -> Error(event.NotOffered(trigger))
  }
}

/// The router answered a post of the owner's, or a message of somebody the owner
/// lets it answer. The message is settled, no ticket opens and no worker starts.
/// The owner can requeue it when work was wanted.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotTheOwnersPost(id)) for a comment on GitHub, whoever wrote it
/// ```
pub fn answer(current: State, trigger: TriggerId) -> Step {
  use stored <- result.try(state.record(current, trigger))

  // An owner's post needs only to be on the table, as no answer to it leaves the
  // project. Anybody else's has to pass `asking` as well.
  case stored.fate, model.is_post(stored.trigger) {
    Offered, True -> Ok(#(settle(current, trigger, state.Answered), []))
    Offered, False -> {
      use Nil <- result.map(asking.may_answer(current, stored.trigger))
      #(settle(current, trigger, state.Answered), [])
    }
    Decided(decision), False -> answer_settled(current, stored, decision)
    Decided(_), True | state.Awaiting, _ -> Error(event.NotOffered(trigger))
  }
}

/// Answer a message that is off the table. The owner's post on it is the reason,
/// so the bound on agents does not apply. A message that became work is answered
/// only in a turn about its ticket (`news.report`), and the wake is the reason.
fn answer_settled(
  current: State,
  stored: TriggerRecord,
  decision: state.Decision,
) -> Step {
  let id = stored.trigger.id
  let asked =
    asking.invited(stored.trigger) && asking.owner_has_the_floor(current)

  // What the project turned down, answered or left alone has nobody else to
  // answer it.
  case asked, decision {
    True, state.Answered
    | True, state.Ignored
    | True, state.Unrouted(_)
    | True, state.Held(_)
    -> Ok(#(settle(current, id, state.Answered), []))
    _, state.Accepted(_) | _, state.Attached(_) | _, state.Resumed(_) ->
      news.report(current, id)
    True, state.OwnMessage
    | True, state.RecordedOnly
    | True, state.Delivered(_)
    | True, state.StoppedTicket(_)
    | True, state.Shed
    | True, state.WouldAccept
    | False, _
    -> Error(event.NotOffered(id))
  }
}

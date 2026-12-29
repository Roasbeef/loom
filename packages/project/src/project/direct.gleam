//// What the router may do to tickets in words of its own: open several from one
//// post of the owner's, write to a worker, rename a ticket and close one
//// (protocol-change/145).
////
//// `route` settles a candidate and carries no text for a worker. A coordinator
//// needs more: "fix these three things" is three tickets, and each worker has to
//// be told which one is its own. So the router writes, and what it writes is kept
//// here as a **note**, a trigger whose source is the router itself.
////
//// The rules that bound a router that has been turned are these.
////
//// - A note grants nothing. The gate never admits one, so it cannot open a
////   ticket by itself, counts as nobody's voice and stops nothing. A ticket the
////   router opens takes its mandate from a post of the owner's that it cites, and
////   an ended ticket is reopened only on such a post.
//// - One post opens at most `max_per_post` tickets, counting one that `route`
////   accepted it as.
//// - At most `max_unheard` notes reach a worker in a row. A report of the
////   worker's starts the count again, and so does a post of the owner's that the
////   router was shown and settles with the note.
//// - Closing keeps the mandate and is undone by a resume. A stop withdraws it for
////   good, so a stop still needs a person's explicit message (`route.stop`).
////
//// ## Flow
////
//// `open`, `write` → `cited` → `noted` → `settled` → `schedule.run`
////
//// Each checks everything it refuses before the state changes. `noted` stores
//// the note, and a note whose id is stored already is a repeat that changes
//// nothing.

import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import project/event.{type Refusal}
import project/gate
import project/model.{type TicketId, type TicketTitle, type TriggerId}
import project/schedule
import project/state.{type State, type Step, type TriggerRecord}
import project/work

/// The most tickets one post of the owner's opens.
pub const max_per_post = 8

/// The most notes that reach a worker before it reports.
pub const max_unheard = 3

/// Open a ticket for part of what a post of the owner's asks for. The mandate is
/// the one accepting the post would grant, and the note is the ticket's opening
/// message. An offered post is settled by the first ticket it opens.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(TooManyTickets(post)) for a ninth ticket of one post
/// ```
pub fn open(
  current: State,
  post: TriggerId,
  note: event.Note,
  title: TicketTitle,
  agent: Option(String),
) -> Step {
  use <- unless_repeated(current, note)
  use stored <- result.try(cited(current, post))
  use <- bool.guard(
    when: opened_by(current, post) >= max_per_post,
    return: Error(event.TooManyTickets(post)),
  )

  // The ticket is the note's, so its id, its thread and its agent are its own
  // and nothing it receives reaches the post's other tickets. Its authority is
  // the post's, and the routing says which post that is.
  let written = record_of(note, model.ThreadId(note.id.value), agent)
  let routing =
    model.Routing(
      trigger: post,
      kind: model.Accept(title),
      holds: [],
      related: [],
      prior_hand_back: None,
      agent:,
    )
  let opening =
    state.TriggerRecord(
      ..stored,
      trigger: model.Trigger(
        ..stored.trigger,
        id: note.id,
        thread: written.trigger.thread,
      ),
    )
  let opened = work.open(noted(current, written), opening, title, routing)

  settled(opened, stored, state.Accepted(model.ticket_for(note.id)))
  |> schedule.run
  |> Ok
}

/// Write to a ticket's worker. A ticket at rest gets a session again, as it does
/// for any message. An ended one is reopened, and only on a post of the owner's.
/// A post that was offered is settled by it and counts as the owner speaking.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(TicketEnded(id)) for a note to an ended ticket that cites no post
/// ```
pub fn write(
  current: State,
  id: TicketId,
  note: event.Note,
  post: Option(TriggerId),
) -> Step {
  use <- unless_repeated(current, note)
  use ticket <- result.try(state.ticket(current, id))
  use basis <- result.try(
    option.map(post, cited(current, _))
    |> option.map(result.map(_, Some))
    |> option.unwrap(Ok(None)),
  )
  use decision <- result.try(reach(ticket, basis))

  // A post in front of the router is the owner speaking now. One from earlier
  // may be cited for its authority, and starts no count again.
  let fresh = case basis {
    Some(stored) if stored.fate == state.Offered -> Some(stored)
    Some(_) | None -> None
  }

  // Passing on what the owner has just said starts the count again.
  let count = case fresh {
    Some(_) -> 1
    None -> ticket.unheard + 1
  }

  use <- bool.guard(
    when: count > max_unheard,
    return: Error(event.TooManyNotes(id)),
  )

  let reopened = state.Ticket(..ticket, outcome: None, unheard: count)
  let stored =
    noted(
      state.put_ticket(current, reopened),
      record_of(note, thread_of(current, ticket), None),
    )
  let #(delivered, effects) =
    work.deliver_note(stored, id, note.id, voice(fresh))

  let #(scheduled, started) =
    option.map(fresh, settled(delivered, _, decision))
    |> option.unwrap(delivered)
    |> schedule.run
  Ok(#(scheduled, list.append(effects, started)))
}

/// Give a ticket another title. The title is shown to people and is its pull
/// request's, and never reaches a worker.
///
/// ## Examples
///
/// ```gleam
/// // -> Ok(#(state, [])), whatever stage the ticket is at
/// ```
pub fn rename(current: State, id: TicketId, title: TicketTitle) -> Step {
  use ticket <- result.map(state.ticket(current, id))
  #(state.put_ticket(current, state.Ticket(..ticket, title:)), [])
}

/// Close an open ticket, as the owner's `close` does. Its mandate stands.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(TicketEnded(id)) for a ticket that already ended
/// ```
pub fn close(current: State, id: TicketId) -> Step {
  work.concluded(current, id, model.Closed)
}

// --- the checks ---------------------------------------------------------------

/// A note that is stored already was applied already.
fn unless_repeated(
  current: State,
  note: event.Note,
  apply: fn() -> Step,
) -> Step {
  case dict.has_key(current.triggers, note.id) {
    True -> Ok(#(current, []))
    False -> apply()
  }
}

/// The post something of the router's rests on: one the owner made to the
/// project, which the gate admitted and the router has been shown.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotTheOwnersPost(id)) for a comment, whoever wrote it
/// ```
pub fn cited(
  current: State,
  post: TriggerId,
) -> Result(TriggerRecord, Refusal) {
  use stored <- result.try(state.record(current, post))

  // A turn typed into a worker is the owner's and is no post. A post still in
  // the queue has not been shown to the router, so it cannot be citing it.
  case model.is_post(stored.trigger), stored.admission, stored.fate {
    False, _, _ -> Error(event.NotTheOwnersPost(post))
    True, gate.NotAdmitted(_), _ -> Error(event.TriggerNotAdmitted(post))
    True, gate.Admitted(_, _, _), state.Awaiting ->
      Error(event.NotOffered(post))
    True, gate.Admitted(_, _, _), state.Offered
    | True, gate.Admitted(_, _, _), state.Decided(_)
    -> Ok(stored)
  }
}

/// How many tickets a post has opened, by the routing each keeps.
fn opened_by(current: State, post: TriggerId) -> Int {
  dict.values(current.tickets)
  |> list.count(fn(ticket) {
    list.any(ticket.routings, fn(routing) {
      case routing.kind {
        model.Accept(_) -> routing.trigger == post
        model.Attach(_) | model.Resume(_) -> False
      }
    })
  })
}

/// Whether a note may reach the ticket, and what it makes of an offered post.
fn reach(
  ticket: state.Ticket,
  basis: Option(TriggerRecord),
) -> Result(state.Decision, Refusal) {
  // A person's stop is final. An end is not, and undoing one takes a person.
  case ticket.authority, ticket.outcome, basis {
    state.Withdrawn(_), _, _ -> Error(event.TicketWithdrawn(ticket.id))
    state.Granted, None, _ -> Ok(state.Attached(ticket.id))
    state.Granted, Some(_), Some(_) -> Ok(state.Resumed(ticket.id))
    state.Granted, Some(_), None -> Error(event.TicketEnded(ticket.id))
  }
}

/// Whose voice a note carries to the worker.
fn voice(fresh: Option(TriggerRecord)) -> model.Heard {
  case fresh {
    Some(_) -> model.PersonHeard
    None -> model.RouterHeard
  }
}

// --- the changes --------------------------------------------------------------

/// The thread a ticket opened on, where its page lists what its worker was
/// given.
fn thread_of(current: State, ticket: state.Ticket) -> model.ThreadId {
  case dict.get(current.triggers, ticket.origin) {
    Ok(origin) -> origin.trigger.thread
    Error(Nil) -> model.ThreadId(ticket.origin.value)
  }
}

/// A note as a stored trigger. It is the project's own output, which the gate
/// admits for nothing, and it is settled from the start.
fn record_of(
  note: event.Note,
  thread: model.ThreadId,
  agent: Option(String),
) -> TriggerRecord {
  state.TriggerRecord(
    trigger: model.Trigger(
      id: note.id,
      source: model.router_source,
      thread:,
      actor: model.ActorId(model.router_source.value),
      inputs: model.Inputs(
        sender: model.Unlisted,
        addressing: model.Unaddressed,
        rule: None,
        answers: model.AnswersWithheld,
      ),
      generation: 1,
      at_ms: note.at_ms,
    ),
    admission: gate.NotAdmitted(gate.OwnOutput),
    fate: state.Decided(state.OwnMessage),
    judgement: None,
    agent:,
  )
}

/// Store a note and list it on its thread. It is listed as received, because a
/// worker is given it.
fn noted(current: State, written: TriggerRecord) -> State {
  let entry = model.ThreadEntry(written.trigger.id, model.Received)

  // A ticket the note opens has a thread of its own, which the note starts.
  let thread = case dict.get(current.threads, written.trigger.thread) {
    Ok(found) -> model.Thread(..found, entries: [entry, ..found.entries])
    Error(Nil) -> model.Thread(written.trigger.thread, [entry])
  }

  state.State(
    ..current,
    triggers: dict.insert(current.triggers, written.trigger.id, written),
    threads: dict.insert(current.threads, thread.id, thread),
  )
}

/// Settle the cited post when the router still holds it. A post that was decided
/// before keeps its first decision.
fn settled(
  current: State,
  stored: TriggerRecord,
  decision: state.Decision,
) -> State {
  let id = stored.trigger.id

  // Only an offered post is on the router's table.
  case stored.fate {
    state.Offered -> {
      let decided = state.set_fate(current, id, state.Decided(decision))
      state.State(
        ..decided,
        offered: list.filter(decided.offered, fn(other) { other != id }),
      )
    }
    state.Awaiting | state.Decided(_) -> current
  }
}

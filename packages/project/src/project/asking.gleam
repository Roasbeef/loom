//// Whether the router may answer somebody other than the owner.
////
//// A project's owner may let a source's listed people and agents ask it things
//// (protocol-change/158). An answer opens no work and grants nothing, so it needs
//// none of the authority a ticket needs. What it can do is talk: it carries words
//// out of the project, and an agent that is answered may write back. This module
//// bounds both, and `route` and `queue` ask it before they let an answer through.
////
//// - **Who.** The source marks each message it lets the router answer
////   (`model.AnswersAllowed`). The mark counts only for a listed sender who
////   addressed the agent, so a source that marked a stranger's message would
////   change nothing.
//// - **How often.** Two agents that answer each other would go on for ever, since
////   each answer arrives at the other as a new message. A thread therefore takes
////   `max_unattended` answers to agents, and then none until a person writes there.
////   The count is read from the thread, so it needs no state of its own and is the
////   same after a replay. An agent that opens a new thread for each question is
////   bounded by `queue.actor_cap` instead.
//// - **When.** A message is answered while the router has it on its table. One that
////   was settled may be answered later only while a post of the owner's is there,
////   because the owner has then just said something: "I need to check with them"
////   gets its second half that way, and the router cannot write to a settled
////   thread of its own accord. One that became work is answered when the router is
////   told that the work came to rest, once each time (`news.askers`).
////
//// ## Flow
////
//// `may_answer` → `invited`, `room_left`; `overheard`, `heard_from`;
//// `owner_has_the_floor`

import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import project/event.{type Refusal}
import project/gate
import project/model.{type Trigger, type TriggerId}
import project/state.{type State, type TriggerRecord}

/// The most answers a thread takes to messages of agents since a person last
/// wrote there. It is enough for a question, a follow-up and a correction.
pub const max_unattended: Int = 3

/// Whether the router may answer this message, which is no post of the owner's.
/// It says nothing about whether the router has it on its table.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(AnsweredEnough(id)) for an agent's fourth question in a thread
/// // no person has written in
/// ```
pub fn may_answer(current: State, trigger: Trigger) -> Result(Nil, Refusal) {
  use <- bool.guard(
    when: !invited(trigger),
    return: Error(event.NotTheOwnersPost(trigger.id)),
  )

  // Only an agent's message is counted. A person who asks a fourth time is
  // there, which is what the bound waits for.
  case trigger.inputs.sender, room_left(current, trigger) {
    model.ListedBot, False -> Error(event.AnsweredEnough(trigger.id))
    _, _ -> Ok(Nil)
  }
}

/// Whether the message's source lets the router answer it.
///
/// ## Examples
///
/// ```gleam
/// // -> False for a comment on GitHub, whoever wrote it
/// ```
pub fn invited(trigger: Trigger) -> Bool {
  let inputs = trigger.inputs

  // The owner's posts have a rule of their own, and a stranger or a failed check
  // is never answered, whatever its source says.
  case inputs.answers, inputs.addressing, inputs.sender {
    model.AnswersAllowed, model.Addressed, model.Person
    | model.AnswersAllowed, model.Addressed, model.ListedBot
    -> True
    model.AnswersAllowed, model.Addressed, model.Owner
    | model.AnswersAllowed, model.Addressed, model.CiFailure
    | model.AnswersAllowed, model.Addressed, model.Unlisted
    | model.AnswersAllowed, model.Unaddressed, _
    | model.AnswersWithheld, _, _
    | model.Overheard, _, _
    -> False

    // Chiming in is for what the owner asked to have read, and only a listed
    // person's is read. An agent's chatter would feed the next agent's.
    model.OverheardMayAnswer, model.Unaddressed, model.Person -> True
    model.OverheardMayAnswer, _, _ -> False
  }
}

/// Whether the router reads this message although nobody said it to the agent.
/// Leaving such a message alone is a decision, so it is never offered twice and
/// never waits for a person. A follow-up on the sender's own ticket is explicit
/// work and not overheard, whatever its mark.
///
/// ## Examples
///
/// ```gleam
/// // -> False for a message that was addressed to the agent
/// ```
pub fn overheard(stored: TriggerRecord) -> Bool {
  let inputs = stored.trigger.inputs

  // The source's mark, on a message that was not said to the agent.
  let marked = case inputs.answers, inputs.addressing {
    model.Overheard, model.Unaddressed
    | model.OverheardMayAnswer, model.Unaddressed
    -> True
    model.Overheard, model.Addressed
    | model.OverheardMayAnswer, model.Addressed
    | model.AnswersWithheld, _
    | model.AnswersAllowed, _
    -> False
  }

  // What the gate let through as explicit is somebody's request.
  case stored.admission {
    gate.Admitted(model.Inferred, _, _) -> marked
    gate.Admitted(model.Explicit, _, _) | gate.NotAdmitted(_) -> False
  }
}

/// A message of a listed sender that the router has been shown, which a note of
/// what others said may rest on. The owner's posts have `direct.cited`.
///
/// ## Examples
///
/// ```gleam
/// // -> Error(NotOffered(id)) for a message that is still in the queue
/// ```
pub fn heard_from(
  current: State,
  id: TriggerId,
) -> Result(TriggerRecord, Refusal) {
  use stored <- result.try(state.record(current, id))
  let shown = state.offer_count(current, id) > 0

  // A stranger's message gets no line in any later turn, even one a rule let in.
  case stored.trigger.inputs.sender, shown {
    model.Person, True | model.ListedBot, True -> Ok(stored)
    model.Person, False | model.ListedBot, False -> Error(event.NotOffered(id))
    model.Owner, _ | model.CiFailure, _ | model.Unlisted, _ ->
      Error(event.NotTheOwnersPost(id))
  }
}

/// Whether the message's thread takes another answer to an agent.
fn room_left(current: State, trigger: Trigger) -> Bool {
  // Entries are newest first, so a person's message ends the count.
  let since_a_person =
    dict.get(current.threads, trigger.thread)
    |> result.map(fn(thread) { thread.entries })
    |> result.unwrap([])
    |> list.filter_map(fn(entry) { dict.get(current.triggers, entry.trigger) })
    |> list.take_while(fn(stored) { !by_a_person(stored.trigger) })

  list.count(since_a_person, fn(stored) {
    stored.trigger.inputs.sender == model.ListedBot
    && stored.fate == state.Decided(state.Answered)
  })
  < max_unattended
}

/// Whether the owner or a listed person wrote the message.
fn by_a_person(trigger: Trigger) -> Bool {
  case trigger.inputs.sender {
    model.Owner | model.Person -> True
    model.ListedBot | model.CiFailure | model.Unlisted -> False
  }
}

/// Whether a post of the owner's is on the router's table now.
///
/// ## Examples
///
/// ```gleam
/// // -> False while the batch holds only messages of others
/// ```
pub fn owner_has_the_floor(current: State) -> Bool {
  list.any(current.offered, fn(id) {
    case dict.get(current.triggers, id) |> option.from_result {
      Some(stored) -> model.is_post(stored.trigger)
      None -> False
    }
  })
}

/// Whose messages a run of the router has read.
pub type Company {
  /// Nobody's but the owner's. A run with no message at all, such as one that a
  /// reminder or a ticket at rest began, is the same.
  OwnerOnly

  /// Somebody else's as well.
  OthersToo
}

/// Whose messages a batch adds to a run.
///
/// A message the project no longer knows counts as somebody else's, because
/// nothing says that it was not.
///
/// ## Examples
///
/// ```gleam
/// assert asking.company(state, []) == asking.OwnerOnly
/// ```
pub fn company(current: State, batch: List(TriggerId)) -> Company {
  let owners =
    list.all(batch, fn(id) {
      dict.get(current.triggers, id)
      |> result.map(fn(stored) { stored.trigger.inputs.sender == model.Owner })
      |> result.unwrap(False)
    })

  // One message is enough, since the router reads the whole batch.
  case owners {
    True -> OwnerOnly
    False -> OthersToo
  }
}

/// Whether the router may begin something that nobody asked it for in so many
/// words, such as a reminder.
///
/// The router acts for the owner and may also act on its own account. What it must
/// not do is act for a teammate, an agent or a stranger, whose message can say
/// that something was agreed. A run that read one is refused, unless a post of the
/// owner's is in front of the router now.
///
/// ## Examples
///
/// ```gleam
/// assert asking.may_begin(state, asking.OwnerOnly)
/// ```
pub fn may_begin(current: State, company: Company) -> Bool {
  company == OwnerOnly || owner_has_the_floor(current)
}

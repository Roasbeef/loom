//// What must hold in every run of the project simulation, whatever the seed.
////
//// The checks read three things and none of the actor's own memory: the lines of
//// the ledger, each with the engine's state just before it, rebuilt here by the
//// real engine; the requests as they would have gone over the network; and what
//// each session was sent. A check that needs to know what a request showed looks
//// for the words of a message in the request's body. It does not ask the code
//// that built the request.

import client/project_records
import client/project_relay_outbox.{type Item}
import conformance/simulation/project/project_script.{
  type Message, type Service, Alice, Bob, Hosted, Keyless, Local, Robot,
  Stranger,
}
import conformance/simulation/project/project_service
import conformance/simulation/project/project_world.{type Delivery}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/event
import project/gate
import project/jev
import project/model
import project/state.{type State}
import provider/http

/// A broken property: the check's name and what broke it.
pub type Violation {
  Violation(check: String, detail: String)
}

/// One line of the ledger, with the engine's state before it.
pub type Entry {
  Entry(seq: Int, at_ms: Int, line: project_records.Line, before: State)
}

/// One request that was sent.
pub type Asked {
  Asked(
    /// The process of the pass that sent it.
    pass: Pid,
    /// The trigger it is about, and the message that made it.
    trigger: String,
    message: Message,
    /// The service in force when it was sent.
    service: Service,
    request: http.HttpRequest,
  )
}

/// What a line is judged against.
pub type Context {
  Context(
    /// The message each trigger came from.
    messages: Dict(String, Message),
    /// The requests of the pass that ended just before the line, or none.
    pass: List(Asked),
    /// Every delivery so far.
    delivered: List(Delivery),
    /// The ledger line that offered each trigger last.
    offers: Dict(String, Int),
    /// The service in force.
    service: Service,
    /// Which start of the actor wrote the line, counted from one.
    life: Int,
    /// The router's replies so far, by the key each has as a draft.
    replies: Dict(String, Reply),
  )
}

/// One reply of the router's, as its line has it.
pub type Reply {
  Reply(subject: String, purpose: String, text: String, seq: Int)
}

/// What a request must never hold, and where it must go. `current` is the
/// engine's state when it was sent.
pub fn request(
  asked: Asked,
  current: State,
  messages: Dict(String, Message),
) -> List(Violation) {
  list.flatten([
    destination(asked),
    leaks(asked, current, messages),
    note(asked, current),
  ])
}

/// A hosted request goes to the hosted origin with the key, and a local one to
/// this machine without it. One service never hears what the other was asked.
fn destination(asked: Asked) -> List(Violation) {
  let request = asked.request
  let has_key =
    list.any(request.headers, fn(each) {
      string.contains(each.1, project_world.key)
    })
  let hosted = string.starts_with(request.url, "https://api.typesafe.ai/")
  let local =
    string.starts_with(
      request.url,
      "http://127.0.0.1:" <> int.to_string(project_world.port) <> "/",
    )

  // Each service has one right destination, and a daemon with no key has none.
  let right = case asked.service {
    Hosted -> hosted && has_key
    Local -> local && !has_key
    Keyless -> False
  }

  broken(
    !right,
    "request/its-own-service",
    string.inspect(asked.service) <> " sent to " <> request.url,
  )
}

/// Nobody's request carries the words of an inferred message by another sender.
fn leaks(
  asked: Asked,
  current: State,
  messages: Dict(String, Message),
) -> List(Violation) {
  dict.to_list(messages)
  |> list.flat_map(fn(entry) {
    let #(trigger, message) = entry
    let foreign =
      !same_sender(current, #(trigger, message), #(asked.trigger, asked.message))
      && strength_of(current, trigger) == Some(model.Inferred)
    broken(
      foreign && holds(asked, message.number),
      "request/no-strangers-text",
      asked.trigger <> " carries the words of " <> trigger,
    )
  })
}

/// Whether two messages are one sender's. A writer is somebody only within a
/// source: the script's Bob on GitHub and its Bob in the room are two accounts,
/// and nothing says that they are one person.
fn same_sender(
  current: State,
  one: #(String, Message),
  other: #(String, Message),
) -> Bool {
  let source = fn(id: String) {
    state.record(current, model.TriggerId(id))
    |> result.map(fn(stored) { stored.trigger.source })
  }
  { one.1 }.writer == { other.1 }.writer && source(one.0) == source(other.0)
}

/// The owner's note goes only with a message that is judged by it.
fn note(asked: Asked, current: State) -> List(Violation) {
  broken(
    strength_of(current, asked.trigger) != Some(model.Inferred)
      && string.contains(asked.request.body, "routing_note"),
    "request/note-only-when-inferred",
    asked.trigger,
  )
}

/// Whether a request holds the words of a message.
fn holds(asked: Asked, number: Int) -> Bool {
  string.contains(asked.request.body, project_script.marker(number))
}

/// The strength a trigger was admitted at.
pub fn strength_of(
  current: State,
  trigger: String,
) -> option.Option(model.Strength) {
  case state.record(current, model.TriggerId(trigger)) {
    Ok(state.TriggerRecord(admission: gate.Admitted(strength, _, _), ..)) ->
      Some(strength)
    Ok(state.TriggerRecord(admission: gate.NotAdmitted(_), ..)) | Error(_) ->
      None
  }
}

/// What must hold of one line of the ledger.
pub fn line(entry: Entry, context: Context) -> List(Violation) {
  case entry.line {
    project_records.Engine(event.Routed(routing, Some(judgement))) ->
      list.flatten([
        judged(entry, context, routing.trigger.value, judgement),
        joined(entry, routing),
        unseen(entry, context, routing.trigger.value),
      ])
    project_records.Engine(event.RoutedIgnore(trigger, Some(judgement))) ->
      list.append(
        judged(entry, context, trigger.value, judgement),
        declined(entry, context, trigger.value, judgement),
      )
    project_records.Engine(event.TriggerArrived(trigger, _)) ->
      arrived(entry, context, trigger)
    project_records.Engine(event.RoutedAnswer(trigger)) ->
      told(entry, context, trigger.value)
    project_records.Engine(event.RouterTurnEnded) -> turn_ended(entry, context)
    project_records.Host(project_records.JevFallback(trigger:, why:)) ->
      broken(
        !offered(entry.before, trigger),
        "fallback/only-while-offered",
        trigger <> " was settled and then left to the router: " <> why,
      )
    project_records.Engine(_) | project_records.Host(_) -> []
  }
}

/// An answer into the room is to a listed writer who spoke to the agent, while the
/// owner allows it, and its words are in the ledger just ahead of it. A death
/// between the two would settle a message that nobody answered, or answer one
/// that is offered again.
fn told(entry: Entry, context: Context, trigger: String) -> List(Violation) {
  let listed =
    dict.get(context.messages, trigger)
    |> result.map(fn(message) { message.writer != Some(Stranger) })
    |> result.unwrap(False)
  let addressed =
    state.record(entry.before, model.TriggerId(trigger))
    |> result.map(fn(stored) {
      stored.trigger.inputs.addressing == model.Addressed
    })
    |> result.unwrap(False)

  let worded =
    list.any(dict.values(context.replies), fn(reply) {
      reply.subject == trigger
      && reply.purpose == project_records.answer_purpose
      && reply.seq == entry.seq - 1
    })

  list.append(
    broken(!worded, "answer/has-its-words", trigger),
    broken(
      string.starts_with(trigger, "r~")
        && !{ listed && addressed && project_world.shares(context.life) },
      "answer/only-where-allowed",
      trigger <> " in life " <> int.to_string(context.life),
    ),
  )
}

/// A message arrives once and as its writer's. Only a post of the owner's is the
/// owner's: a relay that is believed about a name must not be able to make it so.
fn arrived(
  entry: Entry,
  context: Context,
  trigger: model.Trigger,
) -> List(Violation) {
  let id = trigger.id.value

  // The class is the one the owner's settings give the writer, read here from the
  // script and not from the lists the actor used.
  let expected = case dict.get(context.messages, id) {
    Ok(message) ->
      case message.writer {
        None -> Some(#(model.Owner, "owner"))
        Some(Alice) | Some(Bob) ->
          Some(#(model.Person, project_script.login(message.writer)))
        Some(Robot) ->
          Some(#(model.ListedBot, project_script.login(message.writer)))
        Some(Stranger) ->
          Some(#(model.Unlisted, project_script.login(message.writer)))
      }
    Error(Nil) -> None
  }

  list.append(
    broken(
      dict.has_key(entry.before.triggers, trigger.id),
      "trigger/arrives-once",
      id,
    ),
    broken(
      expected != Some(#(trigger.inputs.sender, trigger.actor.value)),
      "sender/is-who-wrote-it",
      id
        <> " arrived as "
        <> string.inspect(#(trigger.inputs.sender, trigger.actor.value)),
    ),
  )
}

/// The trigger id of a message the room's relay delivered.
pub fn relayed_id(number: Int) -> String {
  "r~" <> project_world.relay <> "~" <> int.to_string(number)
}

/// Every message the relay delivered is in the ledger, whatever died meanwhile. A
/// comment is not held to this, because the poller may read it later, and a post
/// is not, because nobody sends it again.
pub fn nothing_lost(
  current: State,
  messages: Dict(String, Message),
) -> List(Violation) {
  dict.to_list(messages)
  |> list.filter(fn(entry) { entry.0 == relayed_id({ entry.1 }.number) })
  |> list.flat_map(fn(entry) {
    broken(
      !dict.has_key(current.triggers, model.TriggerId(entry.0)),
      "relay/loses-nothing",
      entry.0,
    )
  })
}

/// What the relay stored in the end is what happened. The replies, and the threads
/// the router started, are those the
/// ledger let go, by their words, each once and in that order. For every message that was said to
/// the agent, or that opened a ticket, the steps are ones that can follow each
/// other and end where the engine has the message.
pub fn room_told(
  current: State,
  posted: List(Item),
  let_go: List(String),
) -> List(Violation) {
  let replies =
    list.filter_map(posted, fn(item) {
      case item {
        project_relay_outbox.Item(
          content: project_relay_outbox.Reply(text:, ..),
          ..,
        ) -> Ok(text)
        project_relay_outbox.NewThread(post:, ..) -> Ok(post.text)
        project_relay_outbox.Item(..) -> Error(Nil)
      }
    })

  let steps_of = fn(request: String) {
    list.filter_map(posted, fn(item) {
      case item {
        project_relay_outbox.Item(
          content: project_relay_outbox.Progress(step:),
          about:,
          ..,
        )
          if about.request == request
        -> Ok(step)
        _ -> Error(Nil)
      }
    })
  }

  let progress =
    dict.values(current.triggers)
    |> list.filter(fn(stored) {
      stored.trigger.source.value == project_world.relay
    })
    |> list.flat_map(fn(stored) {
      let request =
        string.drop_start(
          stored.trigger.id.value,
          string.length(project_world.relay) + 3,
        )
      let steps = steps_of(request)
      list.append(
        broken(
          !follows(steps),
          "outbox/steps-can-follow",
          request <> ": " <> string.inspect(steps),
        ),
        broken(
          !says(list.last(steps), stored, current),
          "outbox/says-where-it-stands",
          request
            <> ": "
            <> string.inspect(steps)
            <> " for "
            <> string.inspect(stored.fate),
        ),
      )
    })

  list.append(
    broken(
      replies != let_go,
      "outbox/replies-once-each",
      string.inspect(replies) <> " for " <> string.inspect(let_go),
    ),
    progress,
  )
}

/// The router heard once how each thing it started ended, and of nothing else. A
/// death between the ledger's line and the message may cost it the message, and
/// never costs the line.
pub fn endings_told(
  ended: List(String),
  told: List(String),
) -> List(Violation) {
  broken(
    list.sort(ended, string.compare) != list.sort(told, string.compare),
    "start/endings-told-once",
    string.inspect(told) <> " for " <> string.inspect(ended),
  )
}

/// Whether one step can come after another, all the way through.
fn follows(steps: List(project_relay_outbox.Step)) -> Bool {
  case steps {
    [] -> True
    [project_relay_outbox.Declined, ..rest]
    | [project_relay_outbox.Answered, ..rest] -> follows(rest)
    [project_relay_outbox.Stopped(_)] -> True
    [project_relay_outbox.Opened(ticket), ..rest]
    | [project_relay_outbox.Joined(ticket), ..rest] -> works(rest, ticket)
    _ -> False
  }
}

/// The same for a message that is the work of this ticket.
fn works(steps: List(project_relay_outbox.Step), ticket: String) -> Bool {
  case steps {
    [] -> True
    [project_relay_outbox.Ended(of, _)] -> of == ticket
    [
      project_relay_outbox.Ended(of, _),
      project_relay_outbox.Reopened(on),
      ..rest
    ] -> of == ticket && on == ticket && works(rest, ticket)
    _ -> False
  }
}

/// Whether the last step is where the message stands.
fn says(
  last: Result(project_relay_outbox.Step, Nil),
  stored: state.TriggerRecord,
  current: State,
) -> Bool {
  let addressed = stored.trigger.inputs.addressing == model.Addressed
  let ended = fn(id) {
    case dict.get(current.tickets, id) {
      Ok(ticket) -> ticket.outcome != None
      Error(Nil) -> False
    }
  }

  // Only the message that opens a ticket is reported on without being addressed.
  case stored.fate, last {
    state.Decided(state.Accepted(ticket:)), Ok(step) ->
      stands(step, ended(ticket))
    state.Decided(state.Accepted(_)), Error(Nil) -> False
    _, Error(Nil) if !addressed -> True

    // A message queued again and left to a person keeps the step it had.
    state.Decided(state.Attached(ticket:)), Ok(step)
    | state.Decided(state.Resumed(ticket:)), Ok(step)
    | state.Decided(state.Delivered(ticket:)), Ok(step)
    -> addressed && stands(step, ended(ticket))
    state.Decided(state.StoppedTicket(_)), Ok(project_relay_outbox.Stopped(_))
    -> addressed
    state.Decided(state.Ignored), Ok(project_relay_outbox.Declined)
    | state.Decided(state.RecordedOnly), Ok(project_relay_outbox.Declined)
    | state.Decided(state.Shed), Ok(project_relay_outbox.Declined)
    | state.Decided(state.WouldAccept), Ok(project_relay_outbox.Declined)
    -> addressed

    // An answer that waits for the owner has no step yet, and one that the owner
    // dropped reads as declined.
    state.Decided(state.Answered), Error(Nil)
    | state.Decided(state.Answered), Ok(project_relay_outbox.Answered)
    | state.Decided(state.Answered), Ok(project_relay_outbox.Declined)
    | state.Decided(state.Unrouted(_)), Error(Nil)
    | state.Decided(state.Held(_)), Error(Nil)
    | state.Decided(state.OwnMessage), Error(Nil)
    | state.Decided(state.Unrouted(_)), Ok(project_relay_outbox.Declined)
    | state.Decided(state.Unrouted(_)), Ok(project_relay_outbox.Answered)
    -> True
    _, _ -> False
  }
}

/// Whether a step says that its ticket is over exactly when it is.
fn stands(step: project_relay_outbox.Step, over: Bool) -> Bool {
  case step {
    project_relay_outbox.Opened(_)
    | project_relay_outbox.Joined(_)
    | project_relay_outbox.Reopened(_) -> !over
    project_relay_outbox.Ended(..) -> over
    project_relay_outbox.Declined
    | project_relay_outbox.Answered
    | project_relay_outbox.Stopped(_) -> False
  }
}

fn offered(current: State, trigger: String) -> Bool {
  case state.record(current, model.TriggerId(trigger)) {
    Ok(stored) -> stored.fate == state.Offered
    Error(_) -> False
  }
}

/// What holds of every decision Jev's answers made: the trigger was still
/// undecided, the pass that ended asked about it, the pin names what answered,
/// and an owner's question was not acted on.
fn judged(
  entry: Entry,
  context: Context,
  trigger: String,
  judgement: model.Judgement,
) -> List(Violation) {
  let asked = list.find(context.pass, fn(each) { each.trigger == trigger })

  // The pin has a word for a service and none for a missing key.
  let service = case context.service {
    Local -> model.Local
    Hosted | Keyless -> model.Hosted
  }

  let #(prompt_revision, router_model) = project_world.router_pin
  let pin =
    jev.pin_of(
      entry.before.policy_version,
      judgement.model,
      prompt_revision,
      router_model,
      jev.default_bars(),
      service,
    )

  // A question is the owner's when no writer is named. Its bar is the rule's
  // own.
  let question = case asked {
    Ok(each) ->
      each.message.writer == None
      && project_service.points(each.message, "wants_answer", each.request.body)
      >= 3000
    Error(Nil) -> False
  }

  list.flatten([
    broken(
      !list.contains(
        [project_service.model, project_service.newer_model],
        judgement.model,
      ),
      "decision/names-a-plain-model",
      judgement.model,
    ),
    broken(
      !offered(entry.before, trigger),
      "trigger/decided-once",
      trigger <> " was decided before",
    ),
    broken(
      asked == Error(Nil),
      "decision/after-its-answer",
      trigger <> " was decided with no answer about it",
    ),
    broken(
      state.pin_of(entry.before) != pin,
      "pin/before-its-decisions",
      trigger
        <> " was decided by "
        <> pin.model
        <> " under "
        <> entry.before.router_model,
    ),
    broken(
      question,
      "owner/question-goes-to-the-router",
      trigger <> " wants an answer",
    ),
  ])
}

/// A stopped ticket takes nothing.
fn joined(entry: Entry, routing: model.Routing) -> List(Violation) {
  // New work joins nothing.
  case routing.kind {
    model.Accept(_) -> []
    model.Attach(ticket) | model.Resume(ticket) -> {
      // A ticket the engine does not know cannot take a message either.
      let stopped = case state.ticket(entry.before, ticket) {
        Ok(found) -> found.authority != state.Granted
        Error(_) -> True
      }

      broken(
        stopped,
        "ticket/a-stopped-one-takes-nothing",
        routing.trigger.value <> " joined " <> ticket.value,
      )
    }
  }
}

/// Inferred work acts only when its request showed every open inferred ticket.
fn unseen(entry: Entry, context: Context, trigger: String) -> List(Violation) {
  let asked = list.find(context.pass, fn(each) { each.trigger == trigger })

  // An explicit decision may be made beside any ticket.
  case strength_of(entry.before, trigger), asked {
    Some(model.Inferred), Ok(asked) ->
      state.tickets_oldest_first(entry.before)
      |> list.filter(fn(ticket) {
        ticket.outcome == None
        && ticket.authority == state.Granted
        && ticket.mandate.strength == model.Inferred
      })
      |> list.flat_map(fn(ticket) {
        // A ticket whose message is unknown cannot have been shown.
        let shown = case dict.get(context.messages, ticket.origin.value) {
          Ok(message) -> holds(asked, message.number)
          Error(Nil) -> False
        }

        broken(
          !shown,
          "inferred/saw-every-open-ticket",
          trigger <> " was acted on beside " <> ticket.id.value,
        )
      })
    _, _ -> []
  }
}

/// Only inferred work is declined, and the note declines nothing that may be
/// about a ticket the request listed.
fn declined(
  entry: Entry,
  context: Context,
  trigger: String,
  judgement: model.Judgement,
) -> List(Violation) {
  // A decline that asked about work and heard no rests on that, and any other
  // on the note.
  let by_note = case judgement.asks_for_work {
    Some(asks) -> asks > 3000
    None -> True
  }

  // Nothing was listed when the question was not asked.
  let may_follow = case judgement.continues {
    Some(continues) -> continues > 3000
    None -> False
  }

  // Only a decline by the note rests on what the message was compared with.
  let own = case by_note {
    True -> own_unshown(entry, context, trigger)
    False -> []
  }

  list.flatten([
    own,
    broken(
      strength_of(entry.before, trigger) != Some(model.Inferred),
      "owner/never-declined",
      trigger <> " was declined and is not inferred",
    ),
    broken(
      by_note && may_follow,
      "note/declines-no-follow-up",
      trigger
        <> " may continue a ticket: "
        <> string.inspect(judgement.continues),
    ),
  ])
}

/// The open tickets of the same writer that the request did not show, one of
/// which the message may follow.
fn own_unshown(
  entry: Entry,
  context: Context,
  trigger: String,
) -> List(Violation) {
  let asked = list.find(context.pass, fn(each) { each.trigger == trigger })
  use ticket <- list.flat_map(state.tickets_oldest_first(entry.before))
  let origin = dict.get(context.messages, ticket.origin.value)

  // A ticket nobody's message is known to have opened is nobody's own.
  let hidden = case asked, origin {
    Ok(asked), Ok(origin) ->
      same_sender(entry.before, #(ticket.origin.value, origin), #(
        asked.trigger,
        asked.message,
      ))
      && !holds(asked, origin.number)
    _, _ -> False
  }

  broken(
    hidden
      && ticket.outcome == None
      && ticket.authority == state.Granted
      && ticket.mandate.strength == model.Inferred,
    "note/declines-no-follow-up",
    trigger <> " was not compared with " <> ticket.id.value,
  )
}

/// The router's turn does not end with a candidate it was never told of. One that
/// does was ended by a clock left running, or by a row of another batch, while a
/// pass was out or was waiting to run again.
fn turn_ended(entry: Entry, context: Context) -> List(Violation) {
  list.filter(entry.before.offered, fn(id) { offered(entry.before, id.value) })
  |> list.flat_map(fn(id) {
    let told = told_of(context.delivered, context.offers, id.value)
    broken(
      !told,
      "router/no-turn-ends-untold",
      id.value <> " was never put in front of the router",
    )
  })
}

/// Whether the router took delivery of the last offer of a trigger. A receipt
/// names the ledger line of its offer. One made from anything that can come
/// round again, such as a count of offers, would be refused as a repeat.
pub fn told_of(
  delivered: List(Delivery),
  offers: Dict(String, Int),
  trigger: String,
) -> Bool {
  // A trigger that was never offered was never told of.
  case dict.get(offers, trigger) {
    Error(Nil) -> False
    Ok(seq) -> {
      let receipt = trigger <> "~" <> int.to_string(seq)
      list.any(delivered, fn(each) {
        each.session == project_world.router_session && each.receipt == receipt
      })
    }
  }
}

/// What must hold once the faults have stopped and the router has answered.
pub fn at_rest(current: State, delivered: List(Delivery)) -> List(Violation) {
  broken(
    current.router != state.RouterIdle,
    "router/idle-at-rest",
    "the last turn never ended",
  )
  |> list.append(triggers_at_rest(current, delivered))
  |> list.append(told_in_order(current, delivered))
}

/// The router hears of a trigger's offers in the order they were made. A
/// message for an earlier offer after a later one's comes from a row whose
/// batch had ended, and wakes the router for nothing.
fn told_in_order(current: State, delivered: List(Delivery)) -> List(Violation) {
  dict.keys(current.triggers)
  |> list.flat_map(fn(id) {
    // The line of the offer is what follows the trigger in a receipt. The
    // router reading for itself has none.
    let lines =
      list.filter(delivered, fn(each) {
        each.session == project_world.router_session && each.trigger == id.value
      })
      |> list.filter_map(fn(each) {
        string.replace(each.receipt, id.value <> "~", "") |> int.parse
      })
      |> list.reverse

    broken(
      lines != list.sort(lines, int.compare),
      "router/hears-offers-in-order",
      id.value <> " was offered at " <> string.inspect(lines),
    )
  })
}

/// What must have become of every trigger by then.
fn triggers_at_rest(
  current: State,
  delivered: List(Delivery),
) -> List(Violation) {
  dict.values(current.triggers)
  |> list.flat_map(fn(stored) {
    let id = stored.trigger.id.value
    let told =
      list.any(delivered, fn(each) {
        each.session == project_world.router_session && each.trigger == id
      })

    // The router, or a person after it, had what Jev did not settle.
    let lost = case stored.fate {
      state.Awaiting | state.Offered -> True
      state.Decided(state.Accepted(_))
      | state.Decided(state.Attached(_))
      | state.Decided(state.Resumed(_))
      | state.Decided(state.Ignored)
      | state.Decided(state.Answered)
      | state.Decided(state.WouldAccept)
      | state.Decided(state.StoppedTicket(_))
      | state.Decided(state.Unrouted(_)) -> stored.judgement == None && !told
      state.Decided(state.OwnMessage)
      | state.Decided(state.RecordedOnly)
      | state.Decided(state.Delivered(_))
      | state.Decided(state.Shed)
      | state.Decided(state.Held(_)) -> False
    }

    let owners = model.from_owner(stored.trigger)
    list.flatten([
      broken(
        lost,
        "trigger/settled-or-with-the-router",
        id <> " ended as " <> string.inspect(stored.fate),
      ),
      broken(
        owners
          && stored.fate == state.Decided(state.Ignored)
          && stored.judgement != None,
        "owner/never-declined",
        id,
      ),
      one_worker(current, delivered, id),
    ])
  })
}

/// A trigger that was routed belongs to one ticket, and only that ticket's
/// worker was given it.
fn one_worker(
  current: State,
  delivered: List(Delivery),
  id: String,
) -> List(Violation) {
  let holders =
    state.tickets_oldest_first(current)
    |> list.filter(fn(ticket) {
      ticket.origin.value == id
      || list.any(ticket.routings, fn(each) { each.trigger.value == id })
    })
    |> list.map(fn(ticket) { ticket.id })
  let workers =
    list.filter(delivered, fn(each) {
      each.trigger == id && each.session != project_world.router_session
    })
    |> list.map(fn(each) { each.session })
    |> list.unique
    |> list.filter(fn(session) { !list.any(holders, serves(session, _)) })
  list.append(
    broken(
      list.length(holders) > 1,
      "worker/one-ticket-per-trigger",
      id
        <> " belongs to "
        <> string.join(list.map(holders, fn(each) { each.value }), " and "),
    ),
    broken(
      holders != [] && workers != [],
      "worker/one-ticket-per-trigger",
      id <> " also reached " <> string.join(workers, " and "),
    ),
  )
}

/// Whether a session is a worker of this ticket. The session is named by the key
/// it was started under, in which a ticket's id is escaped, so the key is made
/// again here and not looked for as it was written.
fn serves(session: String, ticket: model.TicketId) -> Bool {
  let key = model.request_key(model.ProjectId(project_world.project), ticket, 1)
  string.contains(session, string.drop_end(key, 1))
}

/// A violation when something is broken.
pub fn broken(is: Bool, check: String, detail: String) -> List(Violation) {
  case is {
    True -> [Violation(check:, detail:)]
    False -> []
  }
}

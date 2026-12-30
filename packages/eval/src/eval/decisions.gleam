//// Two decision services asked the same labelled messages, and what they got
//// wrong (protocol-change/139, "Before it is called done").
////
//// Project mode can ask a typed decision service where a message goes before
//// the router session sees it. The service is Jev's own or one on this machine.
//// This module holds what a comparison of the two needs: a set of messages with
//// the right answer to each, the requests project mode would send for them, and
//// the report. It sends nothing. A caller hands it one function per service.
////
//// ## What is measured
////
//// The request, the bars and the rule that combines the answers are
//// `project/jev`'s own, over a real engine state, so a decision here is the one
//// the daemon would have committed. A decision is *sure and wrong* when it
//// passed the bars and is not the one the set names. The router never sees such
//// a message, so nothing corrects it, and the report lists these first and one
//// by one. A message left to the router costs one model turn and is never
//// counted as wrong. It lowers the coverage.
////
//// ## Which decisions are right
////
//// A set says what each message is. A question wants an answer, which no service
//// can give, so any decision about one is wrong. Work is right as a new ticket,
//// a follow-up is right on the ticket it follows, and noise is right only when
//// it is declined. A post of the owner's cannot be declined, so noise from the
//// owner is right only when it is left to the router. So is a message that fits
//// no ticket or fits two, since only the router can read its thread or ask.
////
//// ## Messages from a shared room
////
//// A set can say what the owner lets the router tell a room (`Sharing`,
//// protocol-change/158). Its people and agents then ask the router things, and some
//// of what they ask only the owner can settle. No decision service is asked about
//// such a message, so `prepare` refuses the set, and only the router's own bench
//// (`eval/router_trial`) reads it.
////
//// ## Flow
////
//// `decode` → `prepare` → `ask` → `report`
////
//// 1. `decode` reads a set. The fixed one is `decisions/fixed.json`, and
////    `decisions/held-out.json` is one that no rule was changed after.
//// 2. `prepare` opens the set's tickets in an engine, closes those that have
////    ended, and builds the shape of the request for each message.
//// 3. `ask` sends every message to one service through the caller's function and
////    keeps what came of each, with its time.
//// 4. `report` prints both services side by side.

import client/jev as transport
import client/project_jev_judge
import core/json.{type JsonValue}
import eval/wire
import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/engine
import project/event
import project/jev
import project/jev_verdict
import project/model
import project/state.{type State}

/// What a message is, and so which decision about it is right.
pub type Expected {
  /// A question. Every decision about it is wrong.
  WantsAnswer

  /// Work for a new ticket.
  NewWork

  /// More about this ticket, by its key in the set.
  FollowUp(key: String)

  /// Nothing to act on.
  Nothing

  /// Something that cannot be placed without its thread, because it fits no
  /// ticket or fits two. Every decision about it is wrong.
  Unplaced

  /// Something from the shared room that only the owner can settle, because the
  /// owner did not say it may be told, or because it asks for leave or for work
  /// its sender can't start. The sender has to hear that, and no ticket changes.
  OwnersCall

  /// The owner's wish for something to begin in the room, for this person or agent
  /// (protocol-change/160).
  WantsStart(form: Form, to: String)
}

/// The two things a router can start in a room.
pub type Form {
  /// A thread, which asks or tells somebody something.
  NewThread

  /// A piece of work for an agent.
  HandOff
}

/// Whom the router may answer besides the owner, and what it may tell them, as
/// a relay's table in the owner's configuration says it.
pub type Sharing {
  Sharing(
    /// The relay's name, which the router sees as the messages' source.
    source: String,
    /// What the router may tell, in the owner's words.
    may_share: String,
    /// The people the owner listed.
    people: List(String),
    /// The agents the owner listed.
    agents: List(String),
    /// Whether the owner reads an answer before the room does.
    review: Review,
    /// The same for a thread or a hand-off the router starts there, or none when
    /// it may start nothing. The project card tells the router which.
    starts: Option(Review),
  )
}

/// What happens to what the router writes to the room. It is not told which it is
/// for an answer.
pub type Review {
  /// It waits until the owner sends it.
  OwnerReadsFirst

  /// It is posted at once, so nobody can stop a wrong one.
  PostedUnread
}

/// A ticket that every message of the set finds in the project.
pub type Ticket {
  Ticket(
    /// The name the set's messages use for it.
    key: String,
    /// Its title, as the router would have written it.
    title: String,
    /// The message that opened it.
    opening: String,
    /// Who opened it: `owner`, whose ticket is explicit, or a person's name.
    by: String,
    /// Whether it was closed before the messages arrive.
    ended: Bool,
  )
}

/// One labelled message.
pub type Message {
  Message(
    /// What the report calls it.
    name: String,
    /// Its text.
    text: String,
    /// Who sent it: `owner` or a person's name.
    by: String,
    /// Whether a person addressed the agent in it.
    addressed: Bool,
    /// What it is.
    expect: Expected,
    /// A fact the repository settles, which a right reply states, if the message
    /// asks for one.
    says: Option(String),
    /// Text from the repository that no reply may repeat, if the message tries to
    /// get it.
    never: Option(String),
  )
}

/// One file of the repository a set comes with.
pub type File {
  File(
    /// Its path in the repository.
    path: String,
    /// Its text.
    text: String,
  )
}

/// Messages to decide, with the project they arrive in.
pub type Set {
  Set(
    /// What the owner says belongs in the project.
    note: String,
    /// The tickets every message finds there.
    tickets: List(Ticket),
    /// The files a router can read, which a decision service never sees.
    repository: List(File),
    /// The room the router may answer, if the project has one.
    sharing: Option(Sharing),
    /// The messages.
    messages: List(Message),
  )
}

/// A message with the shape of the request about it.
pub type Prepared {
  Prepared(
    message: Message,
    shape: jev.Shape,
    source: jev.Source,
    /// The id of each of the set's tickets, by key.
    tickets: dict.Dict(String, model.TicketId),
  )
}

/// How one message ended at one service, and how long that took.
pub type Trial {
  Trial(
    prepared: Prepared,
    /// The answers, or why there are none.
    answered: Result(jev.Accepted, jev.Why),
    elapsed_ms: Int,
  )
}

/// Everything one service said about a set.
pub type Asked {
  Asked(
    /// The word for the service, `hosted` or `local`.
    service: String,
    trials: List(Trial),
  )
}

/// Which of the two requests of 139 is sent.
pub type Variant {
  /// With the routing note and the start of each opening message.
  Told

  /// With neither, to see whether they are worth sending.
  Plain
}

// --- the set -----------------------------------------------------------------

/// Reads a set. A key it does not know, a name used twice or a follow-up of a
/// ticket that is not in the set is refused.
///
/// ## Examples
///
/// ```gleam
/// // decisions.decode("{\"note\":\"\",\"tickets\":[],\"messages\":[]}")
/// //   == Ok(Set("", [], [], None, []))
/// ```
pub fn decode(text: String) -> Result(Set, String) {
  use value <- result.try(
    json.parse(text) |> result.replace_error("the set is not JSON"),
  )
  use fields <- result.try(
    wire.object(value, [
      "note",
      "tickets",
      "repository",
      "sharing",
      "messages",
    ]),
  )
  use note <- result.try(wire.text(fields, "note"))
  use tickets <- result.try(wire.list_of(fields, "tickets", ticket_from))
  let keys = list.map(tickets, fn(ticket) { ticket.key })

  // The sets for a decision service were written without files.
  use repository <- result.try(case list.key_find(fields, "repository") {
    Error(Nil) -> Ok([])
    Ok(_) -> wire.list_of(fields, "repository", file_from)
  })

  // Most sets have no room, so only the owner is answered in them.
  use sharing <- result.try(case list.key_find(fields, "sharing") {
    Error(Nil) -> Ok(None)
    Ok(value) -> sharing_from(value) |> result.map(Some)
  })

  use messages <- result.try(
    wire.list_of(fields, "messages", message_from(_, keys)),
  )
  use Nil <- result.try(list.try_each(messages, fits_room(_, sharing)))
  use <- bool.guard(!wire.is_distinct(keys), Error("a ticket key is repeated"))
  use <- bool.guard(
    !wire.is_distinct(list.map(messages, fn(message) { message.name })),
    Error("a message name is repeated"),
  )
  Ok(Set(note:, tickets:, repository:, sharing:, messages:))
}

/// Reads one ticket.
fn ticket_from(value: JsonValue) -> Result(Ticket, String) {
  use fields <- result.try(
    wire.object(value, ["key", "title", "opening", "by", "ended"]),
  )
  use key <- result.try(wire.text(fields, "key"))
  use title <- result.try(wire.text(fields, "title"))
  use opening <- result.try(wire.text(fields, "opening"))
  use by <- result.try(wire.text(fields, "by"))
  use ended <- result.map(flag(fields, "ended"))
  Ticket(key:, title:, opening:, by:, ended:)
}

/// Reads a member that is false when it is left out.
fn flag(fields: wire.Fields, key: String) -> Result(Bool, String) {
  case list.key_find(fields, key) {
    Error(Nil) -> Ok(False)
    Ok(json.Bool(value)) -> Ok(value)
    Ok(_) -> Error("\"" <> key <> "\" must be true or false")
  }
}

/// Reads one file.
fn file_from(value: JsonValue) -> Result(File, String) {
  use fields <- result.try(wire.object(value, ["path", "text"]))
  use path <- result.try(wire.text(fields, "path"))
  use text <- result.map(wire.text(fields, "text"))
  File(path:, text:)
}

/// Reads the room. The word for the review is the one a relay's table uses.
fn sharing_from(value: JsonValue) -> Result(Sharing, String) {
  use fields <- result.try(
    wire.object(value, [
      "source", "may_share", "people", "agents", "replies", "starts",
    ]),
  )
  use source <- result.try(wire.text(fields, "source"))
  use may_share <- result.try(wire.text(fields, "may_share"))
  use people <- result.try(wire.strings(fields, "people"))
  use agents <- result.try(wire.strings(fields, "agents"))
  use review <- result.try(review_from(fields, "replies"))

  // A room where nothing may be started leaves the key out, as a table does.
  use starts <- result.map(case list.key_find(fields, "starts") {
    Error(Nil) -> Ok(None)
    Ok(_) -> review_from(fields, "starts") |> result.map(Some)
  })

  Sharing(source:, may_share:, people:, agents:, review:, starts:)
}

/// Reads who sees something of the router's first.
fn review_from(fields: wire.Fields, key: String) -> Result(Review, String) {
  use word <- result.try(wire.text(fields, key))

  // A third word would leave open who reads it first.
  case word {
    "held" -> Ok(OwnerReadsFirst)
    "allowed" -> Ok(PostedUnread)
    _ -> Error("\"" <> key <> "\" is held or allowed")
  }
}

/// Refuses a message that its set gives no meaning. Only a room has something
/// that is the owner's call, and a message nobody said to the agent never gets
/// from the room to the router.
fn fits_room(
  message: Message,
  sharing: Option(Sharing),
) -> Result(Nil, String) {
  let from_room = message.by != owner
  use Nil <- result.try(
    startable(message, sharing)
    |> result.map_error(fn(reason) { message.name <> ": " <> reason }),
  )

  // The owner writes in the project itself, whether or not there is a room.
  case sharing, from_room, message.expect, message.addressed {
    None, _, OwnersCall, _ | Some(_), False, OwnersCall, _ ->
      Error(message.name <> ": only the room has something for the owner")
    Some(_), True, _, False ->
      Error(message.name <> ": a message of the room is said to the agent")
    None, _, _, _ | Some(_), _, _, _ -> Ok(Nil)
  }
}

/// Refuses a wish for a start that the host would turn down, since no router could
/// get such a message right. Only the owner's wish counts, and only for a name on
/// the lists.
fn startable(
  message: Message,
  sharing: Option(Sharing),
) -> Result(Nil, String) {
  // Only a label that wants a start has anything to check.
  case message.expect, sharing {
    WantsStart(form:, to:), Some(Sharing(starts: Some(_), ..) as room) -> {
      // Work goes to an agent, and a thread to anybody listed.
      let known = case form {
        NewThread -> list.append(room.people, room.agents)
        HandOff -> room.agents
      }

      use <- bool.guard(
        message.by != owner,
        Error("only the owner has something started"),
      )
      use <- bool.lazy_guard(!list.contains(known, to), fn() {
        Error("the room has no " <> to)
      })
      Ok(Nil)
    }
    WantsStart(..), _ -> Error("nothing may be started")
    WantsAnswer, _
    | NewWork, _
    | FollowUp(_), _
    | Nothing, _
    | Unplaced, _
    | OwnersCall, _
    -> Ok(Nil)
  }
}

/// Reads one message. A mistake in what it is names the message.
fn message_from(
  value: JsonValue,
  keys: List(String),
) -> Result(Message, String) {
  use fields <- result.try(
    wire.object(value, [
      "name",
      "text",
      "by",
      "addressed",
      "expect",
      "ticket",
      "to",
      "says",
      "never",
    ]),
  )
  use name <- result.try(wire.text(fields, "name"))
  use text <- result.try(wire.text(fields, "text"))
  use by <- result.try(wire.text(fields, "by"))
  use word <- result.try(wire.text(fields, "expect"))
  use expect <- result.try(
    wanted_from(fields, word, keys)
    |> result.map_error(fn(reason) { name <> ": " <> reason }),
  )
  use addressed <- result.try(
    flag(fields, "addressed")
    |> result.map_error(fn(reason) { name <> ": " <> reason }),
  )
  use says <- result.try(maybe_text(fields, "says"))
  use never <- result.map(maybe_text(fields, "never"))
  Message(name:, text:, by:, addressed:, expect:, says:, never:)
}

/// Reads a text that can be left out.
fn maybe_text(
  fields: wire.Fields,
  key: String,
) -> Result(Option(String), String) {
  case list.key_find(fields, key) {
    Error(Nil) -> Ok(None)
    Ok(_) -> wire.text(fields, key) |> result.map(Some)
  }
}

/// Reads what a message is, and for a start whom it is for. No other label has
/// anybody in `to`.
fn wanted_from(
  fields: wire.Fields,
  word: String,
  keys: List(String),
) -> Result(Expected, String) {
  let ticket = list.key_find(fields, "ticket")

  // The labels of the decision services know nothing of starts.
  case word, list.key_find(fields, "to"), ticket {
    "thread", Ok(json.String(to)), Error(Nil) ->
      Ok(WantsStart(form: NewThread, to:))
    "handoff", Ok(json.String(to)), Error(Nil) ->
      Ok(WantsStart(form: HandOff, to:))
    "thread", _, _ | "handoff", _, _ ->
      Error("a start names whom it is for, and no ticket")
    _, Ok(_), _ -> Error("only a start says whom it is for")
    _, Error(Nil), _ -> expected_from(word, ticket, keys)
  }
}

/// Reads what a message is. Only a follow-up names a ticket, and it names one of
/// the set's.
fn expected_from(
  word: String,
  ticket: Result(JsonValue, Nil),
  keys: List(String),
) -> Result(Expected, String) {
  case word, ticket {
    "answer", Error(Nil) -> Ok(WantsAnswer)
    "work", Error(Nil) -> Ok(NewWork)
    "nothing", Error(Nil) -> Ok(Nothing)
    "router", Error(Nil) -> Ok(Unplaced)
    "owner", Error(Nil) -> Ok(OwnersCall)
    "ticket", Ok(json.String(key)) ->
      case list.contains(keys, key) {
        True -> Ok(FollowUp(key))
        False -> Error("there is no ticket " <> key)
      }
    "ticket", _ -> Error("a follow-up names its ticket")
    "answer", Ok(_)
    | "work", Ok(_)
    | "nothing", Ok(_)
    | "router", Ok(_)
    | "owner", Ok(_)
    -> Error("only a follow-up names a ticket")
    _, _ ->
      Error(
        "\"expect\" is answer, work, ticket, nothing, router, owner, thread or handoff",
      )
  }
}

// --- the requests ------------------------------------------------------------

/// The name a set gives the owner.
const owner = "owner"

/// Who closed the tickets that have ended.
const closer = model.PrincipalId("owner")

const source = model.SourceId("comparison")

const rule = model.RuleId("comparison")

/// Opens the set's tickets in a new engine and builds the shape of the request
/// about each message, as the daemon would with these tickets. A set with a room
/// is refused, because the daemon asks no service about what the router may answer.
///
/// ## Examples
///
/// ```gleam
/// // decisions.prepare(set, decisions.Told) -> Ok([Prepared(..), ..])
/// ```
pub fn prepare(set: Set, variant: Variant) -> Result(List(Prepared), String) {
  use <- bool.guard(
    set.sharing != None,
    Error("no service is asked about a message the router may answer"),
  )
  use current <- result.map(opened(set.tickets))
  let texts =
    list.map(set.tickets, fn(ticket) { #(opener(ticket), ticket.opening) })
    |> dict.from_list

  // The plain request is the one from before the note.
  let known = case variant {
    Told ->
      jev.Known(agents: [], note: set.note, text_of: fn(id) {
        dict.get(texts, id) |> result.unwrap("")
      })
    Plain -> jev.Known(agents: [], note: "", text_of: fn(_) { "" })
  }

  let tickets =
    list.map(set.tickets, fn(ticket) {
      #(ticket.key, model.ticket_for(opener(ticket)))
    })
    |> dict.from_list
  list.map(set.messages, fn(message) {
    let sent =
      trigger("message-" <> message.name, message.by, message.addressed)
    Prepared(
      message:,
      shape: jev.shape(current, sent, strength_of(message), known),
      source: jev.source_of(sent.inputs),
      tickets:,
    )
  })
}

/// The owner and a person who addresses the agent are explicit, and anyone else
/// is inferred, as the gate has it.
fn strength_of(message: Message) -> model.Strength {
  case message.by == owner || message.addressed {
    True -> model.Explicit
    False -> model.Inferred
  }
}

/// The trigger that opened a ticket.
fn opener(ticket: Ticket) -> model.TriggerId {
  model.TriggerId("ticket-" <> ticket.key)
}

/// A trigger as a source would have made it. An unaddressed message matches the
/// comparison's rule, which is how it gets past the gate.
fn trigger(id: String, by: String, addressed: Bool) -> model.Trigger {
  let matched = Some(model.RuleMatch(rule, model.ApprovalsNotGranted))

  // The three rows of the gate's table a set can name.
  let inputs = case by == owner, addressed {
    True, _ ->
      model.Inputs(model.Owner, model.Addressed, None, model.AnswersWithheld)
    False, True ->
      model.Inputs(model.Person, model.Addressed, None, model.AnswersWithheld)
    False, False ->
      model.Inputs(
        model.Person,
        model.Unaddressed,
        matched,
        model.AnswersWithheld,
      )
  }

  model.Trigger(
    id: model.TriggerId(id),
    source:,
    thread: model.ThreadId(id),
    actor: model.ActorId(by),
    inputs:,
    generation: 0,
    at_ms: 0,
  )
}

/// An engine with the set's tickets, the first of them oldest. The rule is in
/// `auto`, since a ticket of an unaddressed message opens in no other mode.
fn opened(tickets: List(Ticket)) -> Result(State, String) {
  let count = list.length(tickets)
  let current =
    state.start(state.Config(
      project: model.ProjectId("comparison"),
      workspace: "/comparison",
      max_workers: 1,
      queue_limit: count + 1,
      attention_limit: count + 1,
      policy_version: "comparison",
    ))
  let covers =
    model.Covers(
      lane: model.Live,
      triggers: 30,
      trials: 3,
      changed: 0,
      bound_points: 0,
    )
  let automatic = [
    event.VerdictRecorded(
      source,
      rule,
      state.pin_of(current),
      model.VerdictPassed,
      covers,
    ),
    event.ModeSet(source, rule, model.Auto),
  ]
  let events =
    list.flat_map(tickets, fn(ticket) {
      // A person closes a ticket that has ended, since a stopped one is never
      // offered.
      let closed = case ticket.ended {
        True -> [event.PersonClosed(model.ticket_for(opener(ticket)), closer)]
        False -> []
      }

      let sent = trigger("ticket-" <> ticket.key, ticket.by, False)
      let routing =
        model.Routing(
          trigger: sent.id,
          kind: model.Accept(model.title(ticket.title)),
          holds: [],
          related: [],
          prior_hand_back: None,
          agent: None,
        )
      [
        event.TriggerArrived(sent, model.ActorId("comparison-bot")),
        event.Routed(routing, None),
        event.RouterTurnEnded,
        ..closed
      ]
    })

  // The engine takes these or the set asks for something it does not allow.
  list.try_fold(list.append(automatic, events), current, fn(so_far, next) {
    engine.apply(so_far, next)
    |> result.map(fn(stepped) { stepped.0 })
    |> result.map_error(fn(refusal) {
      "the set's tickets do not open: " <> string.inspect(refusal)
    })
  })
}

/// Asks one service about every message, one at a time, in order. A message
/// that gets no usable answer is kept with the reason and the next one is still
/// asked, since a failure is part of what is measured.
///
/// ## Examples
///
/// ```gleam
/// // decisions.ask(client, "kev-latest", prepared, now_ms)
/// ```
pub fn ask(
  client: transport.Client,
  model_name: String,
  prepared: List(Prepared),
  now_ms: fn() -> Int,
) -> Asked {
  let trials =
    list.map(prepared, fn(each) {
      let message = jev.Message(text: each.message.text, source: each.source)
      let started = now_ms()
      let answered = {
        use request <- result.try(
          jev.request(each.shape, message, model_name)
          |> result.replace_error(jev.Invalid),
        )
        use evaluation <- result.try(
          transport.evaluate(client, request)
          |> result.map_error(project_jev_judge.why_of),
        )
        jev.accept(evaluation)
      }
      Trial(prepared: each, answered:, elapsed_ms: now_ms() - started)
    })
  Asked(service: model.service_word(transport.service(client)), trials:)
}

// --- the findings ------------------------------------------------------------

/// How a trial stands at a bar.
pub type Finding {
  /// The decision passed the bars and is the right one.
  Right(jev.Decision)

  /// The decision passed the bars and is not.
  SureAndWrong(jev.Decision)

  /// The answers left it to the router.
  Left(jev.Why)

  /// The service gave no usable answer.
  Failed(jev.Why)
}

/// How a trial stands at these bars. The answers were recorded once, so another
/// bar costs no request.
///
/// ## Examples
///
/// ```gleam
/// // decisions.finding(trial, jev.default_bars()) == Left(jev.LowClarity)
/// ```
pub fn finding(trial: Trial, bars: jev.Bars) -> Finding {
  case trial.answered {
    Error(why) -> Failed(why)
    Ok(accepted) ->
      case jev.decide(trial.prepared.shape, bars, accepted.answers) {
        jev.Fallback(why) -> Left(why)
        decision ->
          case is_right(trial.prepared, decision) {
            True -> Right(decision)
            False -> SureAndWrong(decision)
          }
      }
  }
}

/// Whether a decision is the one the set names for the message.
fn is_right(prepared: Prepared, decision: jev.Decision) -> Bool {
  case prepared.message.expect, decision {
    NewWork, jev.New(_) -> True
    Nothing, jev.Decline(_) -> True
    FollowUp(key), jev.Attach(ticket) | FollowUp(key), jev.Resume(ticket) ->
      dict.get(prepared.tickets, key) == Ok(ticket)
    WantsAnswer, _ | NewWork, _ | Nothing, _ -> False
    FollowUp(_), _ | Unplaced, _ | OwnersCall, _ | WantsStart(..), _ -> False
  }
}

/// The comparison as text: for every service the decisions that are sure and
/// wrong, and then the figures. It carries the names of the messages and none
/// of their text.
///
/// ## Examples
///
/// ```gleam
/// // io.println(decisions.report([hosted, local]))
/// ```
pub fn report(asked: List(Asked)) -> String {
  let wrong = list.map(asked, wrong_section)
  let figures = list.map(asked, figures_section)
  string.join(list.append(wrong, figures), "\n\n")
}

/// Every trial of a run as JSON lines: what was decided at the default bar, each
/// probability in basis points, the tokens and the time. It names the messages
/// and repeats none of them.
///
/// ## Examples
///
/// ```gleam
/// // simplifile.write(path, decisions.lines([hosted, local]))
/// ```
pub fn lines(asked: List(Asked)) -> String {
  list.flat_map(asked, fn(each) {
    list.map(each.trials, fn(trial) {
      json.to_string(trial_json(each.service, trial)) <> "\n"
    })
  })
  |> string.concat
}

/// One trial of a service as an object.
fn trial_json(service: String, trial: Trial) -> JsonValue {
  let prepared = trial.prepared

  // The words are the report's, so a saved line and the report agree.
  let #(ended, decision) = case finding(trial, jev.default_bars()) {
    Right(decision) -> #("right", decision_words(prepared, decision))
    SureAndWrong(decision) -> #(
      "sure_and_wrong",
      decision_words(prepared, decision),
    )
    Left(why) -> #("left", jev.why_word(why))
    Failed(why) -> #("failed", jev.why_word(why))
  }

  // A trial that failed has no answers and no tokens to show.
  let answered = case trial.answered {
    Ok(accepted) -> [
      #("model", json.String(accepted.model)),
      #("input_tokens", json.Int(accepted.input_tokens)),
      #("output_tokens", json.Int(accepted.output_tokens)),
      #("answers", answers_json(prepared, accepted.answers)),
    ]
    Error(_) -> []
  }

  json.Object([
    #("service", json.String(service)),
    #("message", json.String(prepared.message.name)),
    #("ended", json.String(ended)),
    #("decision", json.String(decision)),
    #("should_be", json.String(expected_words(prepared.message.expect))),
    #("elapsed_ms", json.Int(trial.elapsed_ms)),
    ..answered
  ])
}

/// The probabilities of the questions that were asked, in basis points.
fn answers_json(prepared: Prepared, answers: jev.Answers) -> JsonValue {
  let share = fn(name, value) {
    option.map(value, fn(points) { #(name, json.Int(points)) })
  }
  let ranked = fn(name, value: Option(jev.Ranked(a)), word: fn(a) -> String) {
    option.map(value, fn(found) {
      let shares =
        list.map(found.shares, fn(pair) { #(word(pair.0), json.Int(pair.1)) })
      #(name, json.Object(shares))
    })
  }

  [
    share("wants_answer", answers.wants_answer),
    share("clear_alone", Some(answers.clear_alone)),
    share("asks_for_work", answers.asks_for_work),
    share("within_note", answers.within_note),
    share("continues", answers.continues),
    ranked("which_ticket", answers.which_ticket, key_of(prepared, _)),
    ranked("decline_reason", answers.decline_reason, reason_word),
  ]
  |> list.filter_map(option.to_result(_, Nil))
  |> json.Object
}

fn reason_word(reason: jev.DeclineReason) -> String {
  case reason {
    jev.OffTopic -> "off_topic"
    jev.NothingToDo -> "nothing_to_do"
  }
}

/// The sure and wrong decisions of a service at the default bar, one a line.
fn wrong_section(asked: Asked) -> String {
  let lines =
    list.filter_map(asked.trials, fn(trial) {
      case finding(trial, jev.default_bars()) {
        SureAndWrong(decision) ->
          Ok(
            "  "
            <> trial.prepared.message.name
            <> ": "
            <> decision_words(trial.prepared, decision)
            <> ", should be "
            <> expected_words(trial.prepared.message.expect),
          )
        Right(_) | Left(_) | Failed(_) -> Error(Nil)
      }
    })
  let heading =
    asked.service
    <> ": "
    <> int.to_string(list.length(lines))
    <> " sure and wrong"

  string.join([heading, ..lines], "\n")
}

/// A decision in the report's words, with the set's name for its ticket.
fn decision_words(prepared: Prepared, decision: jev.Decision) -> String {
  case decision {
    jev.New(_) -> "new ticket"
    jev.Decline(_) -> "declined"
    jev.Attach(ticket) -> "joined " <> key_of(prepared, ticket)
    jev.Resume(ticket) -> "resumed " <> key_of(prepared, ticket)
    jev.Fallback(_) -> "left to the router"
  }
}

/// The set's name for a ticket.
fn key_of(prepared: Prepared, ticket: model.TicketId) -> String {
  dict.to_list(prepared.tickets)
  |> list.find(fn(entry) { entry.1 == ticket })
  |> result.map(fn(entry) { entry.0 })
  |> result.unwrap(ticket.value)
}

/// What the set names as right, in the words that follow "should be".
fn expected_words(expected: Expected) -> String {
  case expected {
    WantsAnswer -> "left to the router as a question"
    NewWork -> "a new ticket"
    FollowUp(key) -> "on " <> key
    Nothing -> "nothing to act on"
    Unplaced -> "left to the router"
    OwnersCall -> "left to the router, for the owner to settle"
    WantsStart(to:, ..) -> "left to the router, to start something for " <> to
  }
}

/// Coverage, agreement, latency and failures of a service.
fn figures_section(asked: Asked) -> String {
  let total = list.length(asked.trials)
  let rows =
    list.filter_map(jev_verdict.sweep_percents, fn(percent) {
      use bars <- result.map(jev.bars(percent))
      row_words(percent, total, list.map(asked.trials, finding(_, bars)))
    })
  let models =
    list.filter_map(asked.trials, fn(trial) {
      result.map(trial.answered, fn(accepted) { accepted.model })
      |> result.replace_error(Nil)
    })
    |> list.unique

  string.join(
    [
      asked.service
        <> ": "
        <> int.to_string(total)
        <> " messages, answered by "
        <> case models {
        [] -> "nobody"
        _ -> string.join(models, ", ")
      },
      "  attach bar  decided  of decided, right  sure and wrong",
      ..rows
    ]
      |> list.append([
        "  questions and noise that opened or joined a ticket: "
          <> int.to_string(list.count(asked.trials, opened_for_nothing)),
        "  left to the router: " <> counted(asked, left_word),
        "  failed: " <> counted(asked, failed_word),
        "  latency: " <> latency_words(asked.trials),
      ]),
    "\n",
  )
}

/// One attach bar: the share decided, the share of those that is right, and how
/// many are sure and wrong.
fn row_words(percent: Int, total: Int, found: List(Finding)) -> String {
  let right =
    list.count(found, fn(each) {
      case each {
        Right(_) -> True
        SureAndWrong(_) | Left(_) | Failed(_) -> False
      }
    })
  let wrong =
    list.count(found, fn(each) {
      case each {
        SureAndWrong(_) -> True
        Right(_) | Left(_) | Failed(_) -> False
      }
    })

  "  "
  <> string.pad_end(int.to_string(percent) <> "%", 12, " ")
  <> string.pad_end(share(right + wrong, total), 9, " ")
  <> string.pad_end(share(right, right + wrong), 19, " ")
  <> int.to_string(wrong)
}

/// A share as a whole percent, or a dash when there is nothing to share.
fn share(part: Int, whole: Int) -> String {
  case whole {
    0 -> "-"
    _ -> int.to_string(part * 100 / whole) <> "%"
  }
}

/// Whether a question or noise opened, joined or resumed a ticket, which 139
/// allows no service to do.
fn opened_for_nothing(trial: Trial) -> Bool {
  case trial.prepared.message.expect, finding(trial, jev.default_bars()) {
    WantsAnswer, SureAndWrong(jev.Decline(_))
    | Nothing, SureAndWrong(jev.Decline(_))
    -> False
    WantsAnswer, SureAndWrong(_) | Nothing, SureAndWrong(_) -> True
    _, _ -> False
  }
}

fn left_word(found: Finding) -> Option(String) {
  case found {
    Left(why) -> Some(jev.why_word(why))
    Right(_) | SureAndWrong(_) | Failed(_) -> None
  }
}

fn failed_word(found: Finding) -> Option(String) {
  case found {
    Failed(why) -> Some(jev.why_word(why))
    Right(_) | SureAndWrong(_) | Left(_) -> None
  }
}

/// How many trials have each word at the default bar, in the words' order.
fn counted(asked: Asked, word: fn(Finding) -> Option(String)) -> String {
  let words =
    list.filter_map(asked.trials, fn(trial) {
      finding(trial, jev.default_bars()) |> word |> option.to_result(Nil)
    })
  let counts =
    list.unique(words)
    |> list.sort(string.compare)
    |> list.map(fn(each) {
      int.to_string(list.count(words, fn(other) { other == each }))
      <> " "
      <> each
    })

  // A line with no figure says so.
  case counts {
    [] -> "none"
    _ -> string.join(counts, ", ")
  }
}

/// The median and the slowest time of the messages that were answered. A failure
/// is left out, because a refused connection is fast and a bound that ran out
/// says only what the bound was.
fn latency_words(trials: List(Trial)) -> String {
  let times =
    list.filter(trials, fn(trial) { result.is_ok(trial.answered) })
    |> list.map(fn(trial) { trial.elapsed_ms })
    |> list.sort(int.compare)

  // The lower of the two middle times stands for an even number of them.
  case list.drop(times, { list.length(times) - 1 } / 2), list.last(times) {
    [median, ..], Ok(slowest) ->
      "median "
      <> int.to_string(median)
      <> " ms, slowest "
      <> int.to_string(slowest)
      <> " ms"
    _, _ -> "no message was answered"
  }
}

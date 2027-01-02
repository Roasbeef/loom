//// The ledger's wire form of an event: JSON out, total decoders in.
////
//// The ledger stores events and nothing else, so what `encode` writes must
//// read back to the same event, and what `decode` reads must never crash on
//// bytes it did not write. Every decoder here is total: garbage, a missing
//// field, an unknown tag or an unknown enum word returns `Error`, and a title
//// longer than the cap is cut on the way in, so a stored event cannot smuggle
//// a long title past `model.title`.
////
//// Each event is an object with a `t` tag naming its variant. Enumerations
//// are lower-case words from one table per type, which serves both
//// directions, so a word cannot be added to the decoder and forgotten by the
//// encoder. A passing check is rebuilt through `host.passed`, the same door
//// the host used when the ledger entry was first written.
////
//// Only `gleam/json` and `gleam/dynamic/decode` are used, which keeps the
//// package off the Erlang-only dependencies lint R6 forbids.
////
//// ## Flow
////
//// `encode` → `decode`
////
//// 1. `encode` writes an event as a tagged object, and `decode` reads one back
////    totally.
//// 2. `check_json` and `check_decoder` carry a check's result, rebuilding a
////    pass through `host.passed` and reading a rejection's cause, which a
////    ledger written before it was kept reads as a test failure.
//// 3. `report_json`, `reason_json` and `routing_json`, with their decoders, are
////    the pieces the snapshot reuses.

import gleam/bool
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import project/event.{type CheckResult, type Event}
import project/host
import project/jev
import project/model.{
  type ActorId, type ApprovalGrant, type Head, type Inputs, type Question,
  type Report, type RouteKind, type Routing, type RuleMatch, type Trigger,
  ActorId, Asking, CommandDigest, CommitId, EntryId, Head, Inputs, NoHead,
  NoQuestion, PrincipalId, PullRequestRef, Routing, RuleId, RuleMatch, SessionId,
  SourceId, ThreadId, TicketId, Trigger, TriggerId,
}

/// Why a stored event could not be read.
pub type CodecError {
  /// The text is not JSON, or it does not have the shape of an event.
  Malformed
}

/// Write an event as one line of JSON.
///
/// ## Examples
///
/// ```gleam
/// let text = codec.encode(event.RouterTurnEnded)
/// assert codec.decode(text) == Ok(event.RouterTurnEnded)
/// ```
pub fn encode(incoming: Event) -> String {
  incoming |> to_json |> json.to_string
}

/// Read an event back. Total: any text that is not an event is `Malformed`.
///
/// ## Examples
///
/// ```gleam
/// assert codec.decode("not json") == Error(codec.Malformed)
/// ```
pub fn decode(text: String) -> Result(Event, CodecError) {
  case json.parse(text, event_decoder()) {
    Ok(found) -> Ok(found)
    Error(_) -> Error(Malformed)
  }
}

// --- events ------------------------------------------------------------------

fn tagged(name: String, fields: List(#(String, Json))) -> Json {
  json.object([#("t", json.string(name)), ..fields])
}

fn ticket_field(ticket: model.TicketId) -> #(String, Json) {
  #("ticket", json.string(ticket.value))
}

/// Write any event as a tagged object. The match is exhaustive, so a new
/// event cannot be added without deciding its wire form.
fn to_json(incoming: Event) -> Json {
  case incoming {
    event.TriggerArrived(trigger, bot) ->
      tagged("trigger_arrived", [
        #("trigger", trigger_json(trigger)),
        #("bot", json.string(bot.value)),
      ])
    event.Routed(routing, judgement) ->
      tagged("routed", [
        #("routing", routing_json(routing)),
        ..judgement_field(judgement)
      ])
    event.RoutedStop(trigger, ticket) ->
      tagged("routed_stop", [
        #("trigger", json.string(trigger.value)),
        ticket_field(ticket),
      ])
    event.RoutedIgnore(trigger, judgement) ->
      tagged("routed_ignore", [
        #("trigger", json.string(trigger.value)),
        ..judgement_field(judgement)
      ])
    event.RoutedAnswer(trigger) ->
      tagged("routed_answer", [#("trigger", json.string(trigger.value))])
    event.RouterOpened(post, note, title, agent) ->
      tagged("router_opened", [
        #("post", json.string(post.value)),
        #("note", note_json(note)),
        #("title", json.string(model.title_text(title))),
        #("agent", json.nullable(agent, json.string)),
      ])
    event.RouterWrote(ticket, note, post) ->
      tagged("router_wrote", [
        #("ticket", json.string(ticket.value)),
        #("note", note_json(note)),
        #("post", json.nullable(post, fn(id) { json.string(id.value) })),
      ])
    event.RouterRenamed(ticket, title) ->
      tagged("router_renamed", [
        #("ticket", json.string(ticket.value)),
        #("title", json.string(model.title_text(title))),
      ])
    event.RouterClosed(ticket) ->
      tagged("router_closed", [#("ticket", json.string(ticket.value))])
    event.OwnerPostsApart -> tagged("owner_posts_apart", [])
    event.RouterHears -> tagged("router_hears", [])
    event.RouterTold(at_ms, tickets) ->
      tagged("router_told", [
        #("at_ms", json.int(at_ms)),
        #("tickets", json.array(tickets, fn(id) { json.string(id.value) })),
      ])
    event.RouterSaid(note, intent) ->
      tagged("router_said", [
        #("note", note_json(note)),
        #(
          "intent",
          json.string(case intent {
            event.Tells -> "tells"
            event.Asks -> "asks"
          }),
        ),
      ])
    event.AgentChosen(trigger, agent) ->
      tagged("agent_chosen", [
        #("trigger", json.string(trigger.value)),
        #("agent", json.string(agent)),
      ])
    event.RouterTurnEnded -> tagged("router_turn_ended", [])
    event.Requeued(trigger, by) ->
      tagged("requeued", [
        #("trigger", json.string(trigger.value)),
        #("by", json.string(by.value)),
      ])
    event.ModeSet(source, rule, mode) ->
      tagged("mode_set", [
        #("source", json.string(source.value)),
        #("rule", json.string(rule.value)),
        #("mode", word(modes, mode)),
      ])
    event.VerdictRecorded(source, rule, pin, outcome, covers) ->
      tagged("verdict_recorded", [
        #("source", json.string(source.value)),
        #("rule", json.string(rule.value)),
        #("pin", pin_json(pin)),
        #("outcome", word(verdicts, outcome)),
        #("covers", covers_json(covers)),
      ])
    event.RouterPinSet(prompt_revision, router_model) ->
      tagged("router_pin_set", [
        #("prompt_revision", json.string(prompt_revision)),
        #("model", json.string(router_model)),
      ])
    event.Labelled(trigger, label, by) ->
      tagged("labelled", [
        #("trigger", json.string(trigger.value)),
        #("label", word(labels, label)),
        #("by", json.string(by.value)),
      ])
    event.PolicyVersionSet(version) ->
      tagged("policy_version_set", [#("version", json.string(version))])
    event.CeilingChanged(ceiling) ->
      tagged("ceiling_changed", [#("ceiling", word(ceilings, ceiling))])
    event.SessionBound(ticket, seq, session) ->
      tagged("session_bound", [
        ticket_field(ticket),
        #("seq", json.int(seq)),
        #("session", json.string(session.value)),
      ])
    event.AssignmentLive(ticket, seq) ->
      tagged("assignment_live", [ticket_field(ticket), #("seq", json.int(seq))])
    event.AssignmentEnded(ticket, seq, end) ->
      tagged("assignment_ended", [
        ticket_field(ticket),
        #("seq", json.int(seq)),
        #("end", word(ends, end)),
      ])
    event.WorkerFailed(ticket, seq, why) ->
      tagged("worker_failed", [
        ticket_field(ticket),
        #("seq", json.int(seq)),
        #("why", json.string(why)),
      ])
    event.Reported(ticket, seq, report, head) ->
      tagged("reported", [
        ticket_field(ticket),
        #("seq", json.int(seq)),
        #("report", report_json(report)),
        #("head", head_json(head)),
      ])
    event.HeadObserved(ticket, seq, head) ->
      tagged("head_observed", [
        ticket_field(ticket),
        #("seq", json.int(seq)),
        #("head", head_json(head)),
      ])
    event.ReviewRequested(ticket, commit, reason) ->
      tagged("review_requested", [
        ticket_field(ticket),
        #("commit", json.string(commit.value)),
        #("reason", reason_json(reason)),
      ])
    event.Answered(ticket, question, by) ->
      tagged("answered", [
        ticket_field(ticket),
        #("question", json.int(question)),
        #("by", json.string(by.value)),
      ])
    event.InputFailed(ticket, trigger) ->
      tagged("input_failed", [
        ticket_field(ticket),
        #("trigger", json.string(trigger.value)),
      ])
    event.InputDelivered(ticket, trigger) ->
      tagged("input_delivered", [
        ticket_field(ticket),
        #("trigger", json.string(trigger.value)),
      ])
    event.CheckFinished(ticket, finished) ->
      tagged("check_finished", [
        ticket_field(ticket),
        #("check", check_json(finished)),
      ])
    event.PublishedUnchecked(ticket, commit) ->
      tagged("published_unchecked", [
        ticket_field(ticket),
        #("commit", json.string(commit.value)),
      ])
    event.PersonPublished(ticket, by, commit) ->
      tagged("person_published", [
        ticket_field(ticket),
        #("by", json.string(by.value)),
        #("commit", json.string(commit.value)),
      ])
    event.PersonStopped(ticket, by) ->
      tagged("person_stopped", [
        ticket_field(ticket),
        #("by", json.string(by.value)),
      ])
    event.PersonClosed(ticket, by) ->
      tagged("person_closed", [
        ticket_field(ticket),
        #("by", json.string(by.value)),
      ])
    event.RecheckRequested(ticket, by) ->
      tagged("recheck_requested", [
        ticket_field(ticket),
        #("by", json.string(by.value)),
      ])
    event.RetryRequested(ticket, by) ->
      tagged("retry_requested", [
        ticket_field(ticket),
        #("by", json.string(by.value)),
      ])
    event.PullRequestOpened(ticket, pull_request) ->
      tagged("pull_request_opened", [
        ticket_field(ticket),
        #("url", json.string(pull_request.url)),
      ])
    event.Concluded(ticket, outcome) ->
      tagged("concluded", [
        ticket_field(ticket),
        #("outcome", word(outcomes, outcome)),
      ])
  }
}

/// Read an event by its tag, starting with the router's own events.
fn event_decoder() -> Decoder(Event) {
  use tag <- decode.field("t", decode.string)

  // The `t` tag picks the event family. Each helper below owns one group and
  // fails the decode on a tag it does not know.
  case tag {
    "trigger_arrived" -> arrived_decoder()
    "routed" -> {
      use routing <- decode.field("routing", routing_decoder())
      use judgement <- decode.optional_field(
        "judgement",
        None,
        decode.map(judgement_decoder(), Some),
      )
      decode.success(event.Routed(routing, judgement))
    }
    "routed_stop" -> {
      use trigger <- decode.field("trigger", trigger_id())
      use ticket <- decode.field("ticket", ticket_id())
      decode.success(event.RoutedStop(trigger, ticket))
    }
    "routed_ignore" -> {
      use trigger <- decode.field("trigger", trigger_id())
      use judgement <- decode.optional_field(
        "judgement",
        None,
        decode.map(judgement_decoder(), Some),
      )
      decode.success(event.RoutedIgnore(trigger, judgement))
    }
    "routed_answer" -> {
      use trigger <- decode.field("trigger", trigger_id())
      decode.success(event.RoutedAnswer(trigger))
    }
    "router_opened" -> {
      use post <- decode.field("post", trigger_id())
      use note <- decode.field("note", note_decoder())
      use title <- decode.field("title", decode.string)
      use agent <- decode.field("agent", decode.optional(decode.string))
      decode.success(event.RouterOpened(post, note, model.title(title), agent))
    }
    "router_wrote" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use note <- decode.field("note", note_decoder())
      use post <- decode.field("post", decode.optional(trigger_id()))
      decode.success(event.RouterWrote(ticket, note, post))
    }
    "router_renamed" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use title <- decode.field("title", decode.string)
      decode.success(event.RouterRenamed(ticket, model.title(title)))
    }
    "router_closed" -> {
      use ticket <- decode.field("ticket", ticket_id())
      decode.success(event.RouterClosed(ticket))
    }
    "owner_posts_apart" -> decode.success(event.OwnerPostsApart)
    "router_hears" -> decode.success(event.RouterHears)
    "router_told" -> {
      use at_ms <- decode.field("at_ms", decode.int)
      use tickets <- decode.field("tickets", decode.list(ticket_id()))
      decode.success(event.RouterTold(at_ms, tickets))
    }
    "router_said" -> {
      use note <- decode.field("note", note_decoder())
      use intent <- decode.field("intent", intent_decoder())
      decode.success(event.RouterSaid(note, intent))
    }
    "agent_chosen" -> {
      use trigger <- decode.field("trigger", trigger_id())
      use agent <- decode.field("agent", decode.string)
      decode.success(event.AgentChosen(trigger, agent))
    }
    "router_turn_ended" -> decode.success(event.RouterTurnEnded)
    "requeued" -> {
      use trigger <- decode.field("trigger", trigger_id())
      use by <- decode.field("by", principal())
      decode.success(event.Requeued(trigger, by))
    }
    _ -> control_decoder(tag)
  }
}

/// Whether a message of the router's wants an answer.
fn intent_decoder() -> Decoder(event.Intent) {
  use word <- decode.then(decode.string)

  // The intents are a closed set.
  case word {
    "tells" -> decode.success(event.Tells)
    "asks" -> decode.success(event.Asks)
    _ -> decode.failure(event.Tells, "Intent")
  }
}

/// A note's id and time. Its text is a record of the host's.
fn note_json(note: event.Note) -> Json {
  json.object([
    #("id", json.string(note.id.value)),
    #("at_ms", json.int(note.at_ms)),
  ])
}

fn note_decoder() -> Decoder(event.Note) {
  use id <- decode.field("id", trigger_id())
  use at_ms <- decode.field("at_ms", decode.int)
  decode.success(event.Note(id, at_ms))
}

fn arrived_decoder() -> Decoder(Event) {
  use trigger <- decode.field("trigger", trigger_decoder())
  use bot <- decode.field("bot", actor_id())
  decode.success(event.TriggerArrived(trigger, bot))
}

/// Project-level controls.
fn control_decoder(tag: String) -> Decoder(Event) {
  // Project-level controls: modes, verdicts, the policy version and the
  // ceiling.
  case tag {
    "mode_set" -> {
      use source <- decode.field("source", source_id())
      use rule <- decode.field("rule", rule_id())
      use mode <- decode.field("mode", word_decoder(modes, model.Off, "Mode"))
      decode.success(event.ModeSet(source, rule, mode))
    }
    "verdict_recorded" -> {
      use source <- decode.field("source", source_id())
      use rule <- decode.field("rule", rule_id())
      use pin <- decode.field("pin", pin_decoder())
      use outcome <- decode.field(
        "outcome",
        word_decoder(verdicts, model.VerdictFailed, "Verdict"),
      )
      use covers <- decode.field("covers", covers_decoder())
      decode.success(event.VerdictRecorded(source, rule, pin, outcome, covers))
    }
    "router_pin_set" -> {
      use prompt_revision <- decode.field("prompt_revision", decode.string)
      use router_model <- decode.field("model", decode.string)
      decode.success(event.RouterPinSet(prompt_revision, router_model))
    }
    "labelled" -> {
      use trigger <- decode.field("trigger", trigger_id())
      use label <- decode.field("label", label_decoder())
      use by <- decode.field("by", principal())
      decode.success(event.Labelled(trigger, label, by))
    }
    "policy_version_set" -> {
      use version <- decode.field("version", decode.string)
      decode.success(event.PolicyVersionSet(version))
    }
    "ceiling_changed" -> {
      use ceiling <- decode.field(
        "ceiling",
        word_decoder(ceilings, model.CeilingClear, "Ceiling"),
      )
      decode.success(event.CeilingChanged(ceiling))
    }
    _ -> assignment_decoder(tag)
  }
}

/// Assignment lifecycle and reports.
fn assignment_decoder(tag: String) -> Decoder(Event) {
  // Assignment lifecycle events and worker reports.
  case tag {
    "session_bound" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use seq <- decode.field("seq", decode.int)
      use session <- decode.field("session", text_decoder(SessionId))
      decode.success(event.SessionBound(ticket, seq, session))
    }
    "assignment_live" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use seq <- decode.field("seq", decode.int)
      decode.success(event.AssignmentLive(ticket, seq))
    }
    "assignment_ended" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use seq <- decode.field("seq", decode.int)
      use end <- decode.field(
        "end",
        word_decoder(ends, model.SessionExited, "SessionEnd"),
      )
      decode.success(event.AssignmentEnded(ticket, seq, end))
    }
    "worker_failed" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use seq <- decode.field("seq", decode.int)
      use why <- decode.field("why", decode.string)
      decode.success(event.WorkerFailed(ticket, seq, why))
    }
    "reported" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use seq <- decode.field("seq", decode.int)
      use report <- decode.field("report", report_decoder())
      use head <- decode.field("head", head_decoder())
      decode.success(event.Reported(ticket, seq, report, head))
    }
    "head_observed" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use seq <- decode.field("seq", decode.int)
      use head <- decode.field("head", head_decoder())
      decode.success(event.HeadObserved(ticket, seq, head))
    }
    "review_requested" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use commit <- decode.field("commit", commit_id())
      use reason <- decode.field("reason", reason_decoder())
      decode.success(event.ReviewRequested(ticket, commit, reason))
    }
    _ -> person_decoder(tag)
  }
}

/// Commands and host facts about one ticket.
fn person_decoder(tag: String) -> Decoder(Event) {
  // Answers, input delivery, check results and publication.
  case tag {
    "answered" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use question <- decode.field("question", decode.int)
      use by <- decode.field("by", principal())
      decode.success(event.Answered(ticket, question, by))
    }
    "input_failed" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use trigger <- decode.field("trigger", trigger_id())
      decode.success(event.InputFailed(ticket, trigger))
    }
    "input_delivered" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use trigger <- decode.field("trigger", trigger_id())
      decode.success(event.InputDelivered(ticket, trigger))
    }
    "check_finished" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use finished <- decode.field("check", check_decoder())
      decode.success(event.CheckFinished(ticket, finished))
    }
    "published_unchecked" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use commit <- decode.field("commit", commit_id())
      decode.success(event.PublishedUnchecked(ticket, commit))
    }
    "person_published" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use by <- decode.field("by", principal())
      use commit <- decode.field("commit", commit_id())
      decode.success(event.PersonPublished(ticket, by, commit))
    }
    _ -> closing_decoder(tag)
  }
}

/// How a ticket ends.
fn closing_decoder(tag: String) -> Decoder(Event) {
  // How a ticket is stopped, retried, given a pull request or concluded. This
  // is the last family, so an unknown tag fails here.
  case tag {
    "person_stopped" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use by <- decode.field("by", principal())
      decode.success(event.PersonStopped(ticket, by))
    }
    "person_closed" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use by <- decode.field("by", principal())
      decode.success(event.PersonClosed(ticket, by))
    }
    "recheck_requested" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use by <- decode.field("by", principal())
      decode.success(event.RecheckRequested(ticket, by))
    }
    "retry_requested" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use by <- decode.field("by", principal())
      decode.success(event.RetryRequested(ticket, by))
    }
    "pull_request_opened" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use url <- decode.field("url", decode.string)
      decode.success(event.PullRequestOpened(ticket, PullRequestRef(url)))
    }
    "concluded" -> {
      use ticket <- decode.field("ticket", ticket_id())
      use outcome <- decode.field(
        "outcome",
        word_decoder(outcomes, model.Closed, "Outcome"),
      )
      decode.success(event.Concluded(ticket, outcome))
    }
    _ -> decode.failure(event.RouterTurnEnded, "Event")
  }
}

// --- shared shapes -----------------------------------------------------------

/// Write a trigger with its gate inputs spelled out. The state snapshot
/// (`project/snapshot`) writes triggers the same way events do.
@internal
pub fn trigger_json(trigger: Trigger) -> Json {
  json.object([
    #("id", json.string(trigger.id.value)),
    #("source", json.string(trigger.source.value)),
    #("thread", json.string(trigger.thread.value)),
    #("actor", json.string(trigger.actor.value)),
    #("inputs", inputs_json(trigger.inputs)),
    #("generation", json.int(trigger.generation)),
    #("at_ms", json.int(trigger.at_ms)),
  ])
}

/// Read a trigger; every field is required.
@internal
pub fn trigger_decoder() -> Decoder(Trigger) {
  use id <- decode.field("id", trigger_id())
  use source <- decode.field("source", source_id())
  use thread <- decode.field("thread", text_decoder(ThreadId))
  use actor <- decode.field("actor", actor_id())
  use inputs <- decode.field("inputs", inputs_decoder())
  use generation <- decode.field("generation", decode.int)
  use at_ms <- decode.field("at_ms", decode.int)
  decode.success(Trigger(
    id:,
    source:,
    thread:,
    actor:,
    inputs:,
    generation:,
    at_ms:,
  ))
}

/// Write the inputs the gate decides strength from.
fn inputs_json(inputs: Inputs) -> Json {
  let read = [
    #("sender", word(senders, inputs.sender)),
    #("addressing", word(addressings, inputs.addressing)),
    #("rule", json.nullable(inputs.rule, rule_match_json)),
  ]

  // Most messages are not answered, and their lines stay as they were.
  case inputs.answers {
    model.AnswersWithheld -> json.object(read)
    model.AnswersAllowed ->
      json.object(list.append(read, [#("answers", json.string("allowed"))]))
    model.Overheard ->
      json.object(list.append(read, [#("answers", json.string("overheard"))]))
    model.OverheardMayAnswer ->
      json.object(list.append(read, [#("answers", json.string("chime_in"))]))
  }
}

/// Read the gate's inputs; the rule is `null` when none matched. A line without
/// `answers` is one the router may not answer, as is every line from before the
/// field.
fn inputs_decoder() -> Decoder(Inputs) {
  use sender <- decode.field(
    "sender",
    word_decoder(senders, model.Owner, "Sender"),
  )
  use addressing <- decode.field(
    "addressing",
    word_decoder(addressings, model.Addressed, "Addressing"),
  )
  use rule <- decode.field("rule", decode.optional(rule_match_decoder()))
  use answers <- decode.optional_field(
    "answers",
    model.AnswersWithheld,
    word_decoder(
      [
        #("allowed", model.AnswersAllowed),
        #("overheard", model.Overheard),
        #("chime_in", model.OverheardMayAnswer),
      ],
      model.AnswersWithheld,
      "Answers",
    ),
  )
  decode.success(Inputs(sender:, addressing:, rule:, answers:))
}

fn rule_match_json(matched: RuleMatch) -> Json {
  json.object([
    #("rule", json.string(matched.rule.value)),
    #("approvals", word(grants, matched.approvals)),
  ])
}

/// Read a matching rule and what it grants.
fn rule_match_decoder() -> Decoder(RuleMatch) {
  use rule <- decode.field("rule", rule_id())
  use approvals <- decode.field(
    "approvals",
    word_decoder(grants, model.ApprovalsNotGranted, "Grant"),
  )
  decode.success(RuleMatch(rule:, approvals:))
}

/// The `judgement` field of an event, present only when Jev decided, so a
/// decision by the model router encodes exactly as it always has.
fn judgement_field(
  judgement: Option(model.Judgement),
) -> List(#(String, Json)) {
  case judgement {
    Some(found) -> [#("judgement", judgement_json(found))]
    None -> []
  }
}

/// Write what Jev answered. Probabilities are integer basis points, so the
/// ledger holds no floats and reads the same on either target.
@internal
pub fn judgement_json(found: model.Judgement) -> Json {
  json.object(
    list.flatten([
      case found.service {
        model.Hosted -> []
        model.Local -> [
          #("service", json.string(model.service_word(model.Local))),
        ]
      },
      asked("wants", found.wants_answer),
      asked("within", found.within_note),
      [
        #("model", json.string(found.model)),
        #("shape", json.int(found.shape_version)),
        #("asks", json.nullable(found.asks_for_work, json.int)),
        #("clear", json.int(found.clear_alone)),
        #("continues", json.nullable(found.continues, json.int)),
        #("which", json.array(found.which, share_json)),
        #("decline", json.array(found.decline, share_json)),
        #("agent", json.array(found.agent, share_json)),
        #(
          "offered",
          json.array(found.offered, fn(id) { json.string(id.value) }),
        ),
        #("bar", json.int(found.attach_bar)),
        #("in", json.int(found.input_tokens)),
        #("out", json.int(found.output_tokens)),
      ],
    ]),
  )
}

/// An answer of request shape 2. It is written only when its question was asked,
/// so an older line reads as one that did not ask.
fn asked(name: String, answer: Option(Int)) -> List(#(String, Json)) {
  case answer {
    Some(points) -> [#(name, json.int(points))]
    None -> []
  }
}

fn share_json(share: model.Share) -> Json {
  json.object([
    #("label", json.string(share.label)),
    #("points", json.int(share.points)),
  ])
}

/// Read what Jev answered. A probability outside 0 to 10000, or a negative
/// token count, is a decode failure and never a value.
@internal
pub fn judgement_decoder() -> Decoder(model.Judgement) {
  use model_name <- decode.field("model", decode.string)

  // A ledger line is read back into a page, so it is held to the rule a live
  // response is: a model name that `jev.accept` would refuse is not a value.
  use <- bool.lazy_guard(!jev.valid_model(model_name), fn() {
    decode.failure(empty_judgement(), "a valid model name")
  })
  use shape_version <- decode.field("shape", decode.int)
  use asks_for_work <- decode.field("asks", decode.optional(points()))
  use clear_alone <- decode.field("clear", points())
  use continues <- decode.field("continues", decode.optional(points()))
  use which <- decode.field("which", decode.list(share_decoder()))
  use decline <- decode.field("decline", decode.list(share_decoder()))
  use agent <- decode.field("agent", decode.list(share_decoder()))
  use offered <- decode.field("offered", decode.list(ticket_id()))
  use attach_bar <- decode.field("bar", points())
  use input_tokens <- decode.field("in", count())
  use output_tokens <- decode.field("out", count())
  use wants_answer <- decode.optional_field(
    "wants",
    None,
    decode.map(points(), Some),
  )

  // A line without the field was answered by the hosted service, the only one
  // there was.
  use service <- decode.optional_field(
    "service",
    model.Hosted,
    decision_service(),
  )
  use within_note <- decode.optional_field(
    "within",
    None,
    decode.map(points(), Some),
  )
  decode.success(model.Judgement(
    model: model_name,
    shape_version:,
    asks_for_work:,
    clear_alone:,
    continues:,
    which:,
    decline:,
    agent:,
    service:,
    wants_answer:,
    within_note:,
    offered:,
    attach_bar:,
    input_tokens:,
    output_tokens:,
  ))
}

/// Read the word for a service. Another word is a decode failure, since a
/// decision has to say who made it.
fn decision_service() -> Decoder(model.DecisionService) {
  use word <- decode.then(decode.string)

  // The words are the ones `model.service_word` writes.
  case word {
    "hosted" -> decode.success(model.Hosted)
    "local" -> decode.success(model.Local)
    _ -> decode.failure(model.Hosted, "hosted or local")
  }
}

/// The value a failed judgement decode names while it reports the failure.
fn empty_judgement() -> model.Judgement {
  model.Judgement(
    model: "",
    shape_version: 0,
    asks_for_work: None,
    clear_alone: 0,
    continues: None,
    which: [],
    decline: [],
    agent: [],
    service: model.Hosted,
    wants_answer: None,
    within_note: None,
    offered: [],
    attach_bar: 0,
    input_tokens: 0,
    output_tokens: 0,
  )
}

fn share_decoder() -> Decoder(model.Share) {
  use label <- decode.field("label", decode.string)
  use points <- decode.field("points", points())
  decode.success(model.Share(label:, points:))
}

/// An integer from 0 to 10000.
fn points() -> Decoder(Int) {
  decode.then(decode.int, fn(value) {
    case value >= 0 && value <= 10_000 {
      True -> decode.success(value)
      False -> decode.failure(0, "basis points from 0 to 10000")
    }
  })
}

/// A nonnegative count.
fn count() -> Decoder(Int) {
  decode.then(decode.int, fn(value) {
    case value >= 0 {
      True -> decode.success(value)
      False -> decode.failure(0, "a nonnegative count")
    }
  })
}

/// Write a routing decision as references only, with no free text for a
/// worker.
@internal
pub fn routing_json(routing: Routing) -> Json {
  // The agent is written only when there is one, so a routing without it reads
  // the same as those from before routings could name one.
  let agent = case routing.agent {
    Some(name) -> [#("agent", json.string(name))]
    None -> []
  }

  json.object([
    #("trigger", json.string(routing.trigger.value)),
    #("kind", route_kind_json(routing.kind)),
    #("holds", json.array(routing.holds, fn(id) { json.string(id.value) })),
    #("related", json.array(routing.related, related_json)),
    #(
      "prior_hand_back",
      json.nullable(routing.prior_hand_back, fn(id) { json.string(id.value) }),
    ),
    ..agent
  ])
}

fn related_json(link: #(model.TicketId, model.Relation)) -> Json {
  json.object([
    #("ticket", json.string({ link.0 }.value)),
    #("relation", word(relations, link.1)),
  ])
}

/// Read a routing decision.
@internal
pub fn routing_decoder() -> Decoder(Routing) {
  use trigger <- decode.field("trigger", trigger_id())
  use kind <- decode.field("kind", route_kind_decoder())
  use holds <- decode.field("holds", decode.list(trigger_id()))
  use related <- decode.field("related", decode.list(related_decoder()))
  use prior_hand_back <- decode.field(
    "prior_hand_back",
    decode.optional(trigger_id()),
  )
  use agent <- decode.optional_field(
    "agent",
    None,
    decode.map(decode.string, Some),
  )
  decode.success(Routing(
    trigger:,
    kind:,
    holds:,
    related:,
    prior_hand_back:,
    agent:,
  ))
}

/// Read one related ticket and its relation.
fn related_decoder() -> Decoder(#(model.TicketId, model.Relation)) {
  use ticket <- decode.field("ticket", ticket_id())
  use relation <- decode.field(
    "relation",
    word_decoder(relations, model.Duplicate, "Relation"),
  )
  decode.success(#(ticket, relation))
}

/// Write a route kind under its `k` tag.
fn route_kind_json(kind: RouteKind) -> Json {
  case kind {
    model.Accept(title) ->
      json.object([
        #("k", json.string("accept")),
        #("title", json.string(model.title_text(title))),
      ])
    model.Attach(ticket) ->
      json.object([
        #("k", json.string("attach")),
        #("ticket", json.string(ticket.value)),
      ])
    model.Resume(ticket) ->
      json.object([
        #("k", json.string("resume")),
        #("ticket", json.string(ticket.value)),
      ])
  }
}

/// Read a route kind, capping the title on the way in.
fn route_kind_decoder() -> Decoder(RouteKind) {
  use tag <- decode.field("k", decode.string)

  // The `k` tag picks the route kind; an unknown tag fails the decode.
  case tag {
    "accept" -> {
      use title <- decode.field("title", decode.string)
      decode.success(model.Accept(model.title(title)))
    }
    "attach" -> {
      use ticket <- decode.field("ticket", ticket_id())
      decode.success(model.Attach(ticket))
    }
    "resume" -> {
      use ticket <- decode.field("ticket", ticket_id())
      decode.success(model.Resume(ticket))
    }
    _ -> decode.failure(model.Attach(TicketId("")), "RouteKind")
  }
}

/// Write a worker report under its `kind` word.
@internal
pub fn report_json(report: Report) -> Json {
  case report {
    model.Progress -> json.object([#("kind", json.string("progress"))])
    model.Waiting(question) ->
      json.object([
        #("kind", json.string("waiting")),
        #("question", json.nullable(question_number(question), json.int)),
      ])
    model.Blocked -> json.object([#("kind", json.string("blocked"))])
    model.Failed -> json.object([#("kind", json.string("failed"))])
    model.Dropped -> json.object([#("kind", json.string("dropped"))])
  }
}

fn question_number(question: Question) -> Option(Int) {
  case question {
    NoQuestion -> None
    Asking(seq) -> Some(seq)
  }
}

/// Read a worker report; any word but the five statuses fails, so there is no
/// `ready` to read.
@internal
pub fn report_decoder() -> Decoder(Report) {
  use kind <- decode.field("kind", decode.string)

  // The `kind` word picks the report, and only `waiting` carries a question.
  case kind {
    "progress" -> decode.success(model.Progress)
    "waiting" -> {
      use number <- decode.field("question", decode.optional(decode.int))
      decode.success(model.Waiting(question_from(number)))
    }
    "blocked" -> decode.success(model.Blocked)
    "failed" -> decode.success(model.Failed)
    "dropped" -> decode.success(model.Dropped)
    _ -> decode.failure(model.Progress, "Report")
  }
}

fn question_from(number: Option(Int)) -> Question {
  case number {
    None -> NoQuestion
    Some(seq) -> Asking(seq)
  }
}

/// Write the commit the host read from a worker's branch, or `null` for none.
fn head_json(head: Head) -> Json {
  case head {
    NoHead -> json.null()
    Head(commit, paths) ->
      json.object([
        #("commit", json.string(commit.value)),
        #("paths", word(scopes, paths)),
      ])
  }
}

/// Read a head, mapping `null` to no head.
fn head_decoder() -> Decoder(Head) {
  decode.optional(head_fields())
  |> decode.map(fn(found) {
    case found {
      Some(head) -> head
      None -> NoHead
    }
  })
}

/// Read the fields of a present head.
fn head_fields() -> Decoder(Head) {
  use commit <- decode.field("commit", commit_id())
  use paths <- decode.field(
    "paths",
    word_decoder(scopes, model.ProtectedPathsTouched, "PathScope"),
  )
  decode.success(Head(commit:, paths:))
}

/// Write a review reason under its `k` tag. Only the host's own words reach
/// it, and the decoder caps them again.
@internal
pub fn reason_json(reason: model.ReviewReason) -> Json {
  case reason {
    model.NoCheckConfigured -> json.object([#("k", json.string("no_check"))])
    model.CheckUnfinished(why) ->
      json.object([
        #("k", json.string("check_unfinished")),
        #("why", json.string(why)),
      ])
    model.PublishingOff -> json.object([#("k", json.string("publishing_off"))])
    model.InferredWork -> json.object([#("k", json.string("inferred_work"))])
    model.PublishUnavailable(why) ->
      json.object([
        #("k", json.string("unavailable")),
        #("why", json.string(why)),
      ])
    model.IntakeRefused(why) ->
      json.object([
        #("k", json.string("intake_refused")),
        #("why", json.string(why)),
      ])
    model.NoCommits -> json.object([#("k", json.string("no_commits"))])
    model.UncommittedChanges ->
      json.object([#("k", json.string("uncommitted"))])
  }
}

/// Read a review reason. A stored reason longer than the cap is cut on the
/// way in, so a ledger line cannot carry more words than the host may write.
@internal
pub fn reason_decoder() -> Decoder(model.ReviewReason) {
  use tag <- decode.field("k", decode.string)

  // The `k` tag picks the reason; an unknown tag fails the decode.
  case tag {
    "no_check" -> decode.success(model.NoCheckConfigured)
    "check_unfinished" -> {
      use why <- decode.field("why", decode.string)
      decode.success(model.check_unfinished(why))
    }
    "publishing_off" -> decode.success(model.PublishingOff)
    "inferred_work" -> decode.success(model.InferredWork)
    "no_commits" -> decode.success(model.NoCommits)
    "uncommitted" -> decode.success(model.UncommittedChanges)
    "unavailable" -> {
      use why <- decode.field("why", decode.string)
      decode.success(model.publish_unavailable(why))
    }
    "intake_refused" -> {
      use why <- decode.field("why", decode.string)
      decode.success(model.intake_refused(why))
    }
    _ -> decode.failure(model.NoCheckConfigured, "ReviewReason")
  }
}

/// Write a check result, including the ledger entry of a pass.
fn check_json(finished: CheckResult) -> Json {
  case finished {
    event.CheckOk(proof) ->
      json.object([
        #("result", json.string("passed")),
        #("commit", json.string(host.commit(proof).value)),
        #("digest", json.string(host.command_digest(proof).value)),
        #("entry", json.string(host.entry(proof).value)),
      ])
    event.CheckRejected(commit, digest, cause) ->
      json.object([
        #("result", json.string("rejected")),
        #("commit", json.string(commit.value)),
        #("digest", json.string(digest.value)),
        #("cause", json.string(cause_word(cause))),
      ])
  }
}

/// Read a check result, rebuilding a pass through the host's door.
fn check_decoder() -> Decoder(CheckResult) {
  use result <- decode.field("result", decode.string)
  use commit <- decode.field("commit", commit_id())
  use digest <- decode.field("digest", text_decoder(CommandDigest))

  // A `passed` result carries the ledger entry that proves it and is rebuilt
  // through `host.passed`; a rejection carries none.
  case result {
    "passed" -> {
      use entry <- decode.field("entry", text_decoder(EntryId))
      decode.success(event.CheckOk(host.passed(commit, digest, entry)))
    }
    "rejected" -> {
      // A ledger written before the cause was recorded reads as a test
      // failure, which is what every rejection then was.
      use cause <- decode.optional_field(
        "cause",
        model.TestFailure,
        cause_decoder(),
      )
      decode.success(event.CheckRejected(commit, digest, cause))
    }
    _ ->
      decode.failure(
        event.CheckRejected(commit, digest, model.TestFailure),
        "CheckResult",
      )
  }
}

/// The word a failure cause has in the ledger and in a snapshot.
pub fn cause_word(cause: model.FailureCause) -> String {
  case cause {
    model.TestFailure -> "test"
    model.EnvironmentFailure -> "environment"
  }
}

/// Reads a failure cause's word.
pub fn cause_decoder() -> Decoder(model.FailureCause) {
  use word <- decode.then(decode.string)

  // Only the two words the encoder writes name a cause.
  case word {
    "test" -> decode.success(model.TestFailure)
    "environment" -> decode.success(model.EnvironmentFailure)
    _ -> decode.failure(model.TestFailure, "FailureCause")
  }
}

// --- identifiers -------------------------------------------------------------

fn text_decoder(make: fn(String) -> a) -> Decoder(a) {
  decode.map(decode.string, make)
}

fn trigger_id() -> Decoder(model.TriggerId) {
  text_decoder(TriggerId)
}

fn ticket_id() -> Decoder(model.TicketId) {
  text_decoder(TicketId)
}

fn actor_id() -> Decoder(ActorId) {
  text_decoder(ActorId)
}

fn commit_id() -> Decoder(model.CommitId) {
  text_decoder(CommitId)
}

fn principal() -> Decoder(model.PrincipalId) {
  text_decoder(PrincipalId)
}

fn source_id() -> Decoder(model.SourceId) {
  text_decoder(SourceId)
}

fn rule_id() -> Decoder(model.RuleId) {
  text_decoder(RuleId)
}

// --- enumerations ------------------------------------------------------------

/// The wire form of a verdict's pin, shared with the snapshot.
///
/// ## Examples
///
/// ```gleam
/// let pin = model.Pin("v1", "p", "m")
/// assert json.parse(json.to_string(codec.pin_json(pin)), codec.pin_decoder())
///   == Ok(pin)
/// ```
pub fn pin_json(pin: model.Pin) -> Json {
  json.object([
    #("policy_version", json.string(pin.policy_version)),
    #("prompt_revision", json.string(pin.prompt_revision)),
    #("model", json.string(pin.model)),
  ])
}

/// Reads a pin back. Total.
pub fn pin_decoder() -> Decoder(model.Pin) {
  use policy_version <- decode.field("policy_version", decode.string)
  use prompt_revision <- decode.field("prompt_revision", decode.string)
  use router_model <- decode.field("model", decode.string)
  decode.success(model.Pin(
    policy_version:,
    prompt_revision:,
    model: router_model,
  ))
}

/// The wire form of what a verdict covers, shared with the snapshot.
///
/// ## Examples
///
/// ```gleam
/// let covers = model.Covers(model.Replay, 30, 1, 0, 100)
/// assert json.parse(
///   json.to_string(codec.covers_json(covers)),
///   codec.covers_decoder(),
/// ) == Ok(covers)
/// ```
pub fn covers_json(covers: model.Covers) -> Json {
  json.object([
    #("lane", word(lanes, covers.lane)),
    #("triggers", json.int(covers.triggers)),
    #("trials", json.int(covers.trials)),
    #("changed", json.int(covers.changed)),
    #("bound_points", json.int(covers.bound_points)),
  ])
}

/// Reads what a verdict covers. Total.
pub fn covers_decoder() -> Decoder(model.Covers) {
  use lane <- decode.field("lane", word_decoder(lanes, model.Replay, "Lane"))
  use triggers <- decode.field("triggers", decode.int)
  use trials <- decode.field("trials", decode.int)
  use changed <- decode.field("changed", decode.int)
  use bound_points <- decode.field("bound_points", decode.int)
  decode.success(model.Covers(
    lane:,
    triggers:,
    trials:,
    changed:,
    bound_points:,
  ))
}

/// The wire word of a label, shared with the snapshot and the tape.
///
/// ## Examples
///
/// ```gleam
/// assert json.to_string(codec.label_json(model.ShouldAccept))
///   == "\"should_accept\""
/// ```
pub fn label_json(label: model.Label) -> Json {
  word(labels, label)
}

/// Reads a label word. Total: any other word is an error.
pub fn label_decoder() -> Decoder(model.Label) {
  word_decoder(labels, model.ShouldNotAccept, "Label")
}

// One table per enumeration serves both directions.
fn word(table: List(#(String, a)), value: a) -> Json {
  case list.find(table, fn(row) { row.1 == value }) {
    Ok(row) -> json.string(row.0)
    Error(Nil) -> json.string("")
  }
}

/// Decode one of the words in `table`, failing with `fallback` for any other
/// so that an unknown word is an error and not a crash.
fn word_decoder(
  table: List(#(String, a)),
  fallback: a,
  name: String,
) -> Decoder(a) {
  use text <- decode.then(decode.string)

  // A word outside the table fails the decode with the fallback value, which
  // is what makes the decoder total.
  case list.find(table, fn(row) { row.0 == text }) {
    Ok(row) -> decode.success(row.1)
    Error(Nil) -> decode.failure(fallback, name)
  }
}

const senders: List(#(String, model.Sender)) = [
  #("owner", model.Owner),
  #("person", model.Person),
  #("listed_bot", model.ListedBot),
  #("ci_failure", model.CiFailure),
  #("unlisted", model.Unlisted),
]

const addressings: List(#(String, model.Addressing)) = [
  #("addressed", model.Addressed),
  #("unaddressed", model.Unaddressed),
]

const grants: List(#(String, ApprovalGrant)) = [
  #("granted", model.ApprovalsGranted),
  #("not_granted", model.ApprovalsNotGranted),
]

const relations: List(#(String, model.Relation)) = [
  #("duplicate", model.Duplicate),
  #("blocks", model.Blocks),
  #("follows", model.Follows),
]

const modes: List(#(String, model.Mode)) = [
  #("off", model.Off),
  #("observe", model.Observe),
  #("auto", model.Auto),
  #("limited", model.Limited),
]

const verdicts: List(#(String, model.VerdictOutcome)) = [
  #("passed", model.VerdictPassed),
  #("failed", model.VerdictFailed),
]

const labels: List(#(String, model.Label)) = [
  #("should_accept", model.ShouldAccept),
  #("should_not_accept", model.ShouldNotAccept),
]

const lanes: List(#(String, model.Lane)) = [
  #("replay", model.Replay),
  #("live", model.Live),
]

const ceilings: List(#(String, model.Ceiling)) = [
  #("clear", model.CeilingClear),
  #("reached", model.CeilingReached),
]

const ends: List(#(String, model.SessionEnd)) = [
  #("exited", model.SessionExited),
  #("crashed", model.SessionCrashed),
  #("rested", model.SessionRested),
]

const outcomes: List(#(String, model.Outcome)) = [
  #("merged", model.Merged),
  #("closed", model.Closed),
  #("abandoned", model.Abandoned),
  #("stopped", model.StoppedByPerson),
]

const scopes: List(#(String, model.PathScope)) = [
  #("touched", model.ProtectedPathsTouched),
  #("untouched", model.ProtectedPathsUntouched),
]

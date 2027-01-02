//// The provider of a routine's own strand, which is no model
//// (protocol-change/161).
////
//// A session does what its provider answers: a tool call is vetted, run, recorded
//// and budgeted under an operation, and that operation is what agents are children
//// of and what an abort or a restart settles. A routine needs all of that and
//// needs no judgement, because the owner has already approved the only thing it may
//// do. So its strand keeps the session's machinery and is given this in place of a
//// model. Asked what to do next, it answers with the approved program as one
//// `code_mode` call, and once the call has its result it ends the turn.
////
//// A routine in a directory of this machine finds `run.json` there, because the
//// daemon wrote it. On another machine nobody but the session can write, so the
//// run's message carries the text and the strand saves it first, with one
//// `fs_write` call (protocol-change/172). The text is read back from the message
//// and not from memory, so a session that returns after a crash writes the same.
////
//// ## Which requests it answers
////
//// A session has one provider for every strand, and the agents a program starts
//// are strands that do need a model. `over` tells them apart by the model a
//// request names. The routine's strand is seeded with `identity`, which no
//// gateway routes, so a request that slipped past this module would be refused by
//// the gateway and would not reach a model by accident.
////
//// ## What starts the program
////
//// Only the project's own message, which carries the run's number in its trigger
//// id. The project's engine is the only writer of a trigger origin. A message from
//// the owner, another session or an agent gets one fixed line. A run whose call
//// already has a result is never called again, whatever arrives afterwards.
////
//// ## Flow
////
//// `over` → `answer` → `next_step` → `outcome_of`
////
//// 1. `over` wraps the session's provider and sends requests for its model here.
//// 2. `next_step` reads the context and picks the call, the end or the fixed line.
//// 3. At the end `outcome_of` reads what the program came to, and the script tells
////    the project with a cast. The project counts only the first word it hears
////    about a run, so an answer that is asked for twice tells it nothing new.

import client/project_routines.{type Outcome, type Program}
import codemode/vet
import codemode/vet/policy as vet_policy
import core/accounting
import core/json.{type JsonValue}
import core/message.{type AgentMessage}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import machine/strand.{ModelIdentity}
import provider/stream
import runtime/effects
import tools/codemode as codemode_tool
import tools/project.{type ProgramEnd} as tools

/// The name of the source a run's message and what it says arrive under.
pub const source = "routine"

/// The model a routine's strand is seeded with. No catalogue has it.
pub const identity = ModelIdentity(provider: "loom", model_id: "routine")

/// What a session needs to run one routine.
pub type Script {
  Script(
    /// The routine's id.
    routine: String,
    /// The program the owner approved.
    program: Program,
    /// Tells the project how a run went, and what its call showed. It must not
    /// wait.
    finished: fn(Int, Outcome, ProgramEnd) -> Nil,
    /// The clock the answers are stamped with, in Unix milliseconds.
    now_ms: fn() -> Int,
  )
}

/// What the strand does next.
pub type Step {
  /// Save the facts of this run where the program reads them.
  Write(
    /// The run.
    run: Int,
    /// The text of `run.json`.
    facts: String,
  )

  /// Run the program for this run.
  Call(
    /// The run.
    run: Int,
  )

  /// The run is over, and this is how it went.
  Close(
    /// The run.
    run: Int,
    /// How it went.
    outcome: Outcome,
  )

  /// No run is asked for.
  Decline
}

/// The id of the message that starts a run. It names the routine too, because a
/// trigger's id is unique in a project.
///
/// ## Examples
///
/// ```gleam
/// assert routine_script.trigger_of("c-7", 3) == "routine-c-7-3"
/// ```
pub fn trigger_of(routine: String, run: Int) -> String {
  "routine-" <> routine <> "-" <> int.to_string(run)
}

/// The text of the message that starts a run. Its first line is for whoever reads
/// the transcript. What follows is the `run.json` that the session has to save, for
/// a routine whose directory this machine can't write to.
///
/// ## Examples
///
/// ```gleam
/// assert routine_script.opening(3, option.None) == "Run 3 of this routine."
/// ```
pub fn opening(run: Int, facts: Option(String)) -> String {
  let line = "Run " <> int.to_string(run) <> " of this routine."

  // A routine here finds its facts in its directory and needs none in the message.
  case facts {
    None -> line
    Some(text) -> line <> "\n" <> text
  }
}

/// Whether a program can be read at all and names no foreign code, which is what
/// can be said before a run. What it may import depends on the session, so an
/// import is judged when it runs.
///
/// ## Examples
///
/// ```gleam
/// // routine_script.readable("pub fn main() {") -> Error("the program ...")
/// ```
pub fn readable(source: String) -> Result(Nil, String) {
  // An import that some session would refuse is no reason to refuse it here.
  let found = case vet.vet(source, vet_policy.orchestration()) {
    vet.Passed(_) -> []
    vet.Rejected(rejections) ->
      list.filter(rejections, fn(each) { each.rule != vet.ImportNotAllowed })
  }

  // The first reason is enough to send somebody back to the program.
  case found {
    [] -> Ok(Nil)
    [first, ..] ->
      Error("the program can't be run: " <> string.slice(first.detail, 0, 500))
  }
}

/// The session's provider with the routine's strand answered here.
///
/// ## Examples
///
/// ```gleam
/// // routine_script.over(built.provider, script)
/// ```
pub fn over(
  surface: effects.ProviderSurface,
  script: Script,
) -> effects.ProviderSurface {
  // Both shapes of surface give the same two functions.
  let #(request, prepare) = case surface {
    effects.PreparedProviderSurface(request:, prepare:, ..) -> #(
      request,
      prepare,
    )
    effects.ProviderSurface(request:, ..) -> #(request, fn(spec) {
      stream.PreparedStream(handle: request(spec), begin: fn() { Nil })
    })
  }

  effects.PreparedProviderSurface(
    timeout_ms: effects.provider_timeout_ms(surface),
    request: fn(spec) {
      case is_routines(spec) {
        True -> answer(script, spec)
        False -> request(spec)
      }
    },
    prepare: fn(spec) {
      case is_routines(spec) {
        True ->
          stream.PreparedStream(handle: answer(script, spec), begin: fn() {
            Nil
          })
        False -> prepare(spec)
      }
    },
  )
}

/// Whether a request names the identity a routine's strand runs under. An agent the
/// program started names a real model, and goes to the provider.
fn is_routines(spec: effects.RequestSpec) -> Bool {
  // Every kind of request carries its configuration in a field of its own.
  let configuration = case spec {
    effects.GenerationRequest(configuration:, ..)
    | effects.PollRequest(configuration:, ..)
    | effects.SummaryRequest(configuration:, ..) -> configuration
  }

  configuration.model == identity
}

/// Settles a request at once. There is no work behind the handle to cancel.
fn answer(script: Script, spec: effects.RequestSpec) -> stream.StreamHandle {
  let events = process.new_subject()

  // Only a turn of the conversation can be a step of a run.
  let step = case spec {
    effects.GenerationRequest(context:, ..) ->
      next_step(script.routine, context)

    // This strand defers no answer, and a compaction here never asks for a
    // summary (`client/checkpoint`), so neither says anything about a run.
    effects.PollRequest(..) | effects.SummaryRequest(..) -> Decline
  }

  // The project hears of the end before the session does, so that a session that
  // stops as soon as it is idle has already reported.
  let answer = case step {
    Write(run:, facts:) -> saving(script, run, facts)
    Call(run:) -> calling(script, run)
    Close(run:, outcome:) -> {
      script.finished(run, outcome, shown(run, spec))
      ending(script, closing_line(run, outcome))
    }
    Decline ->
      ending(
        script,
        "This session runs one approved program on a schedule and has no model "
          <> "to answer with.",
      )
  }

  // Both messages are settled by construction, and a failure stays in band.
  process.send(events, case stream.settle(answer) {
    Ok(settled) ->
      stream.Settled(message: settled, accounting: accounting.empty())
    Error(Nil) ->
      stream.Failed(
        error: stream.TransportFailed(
          reason: "the routine's step did not settle",
        ),
        accounting: accounting.empty(),
      )
  })
  stream.immediate(events:, cancel: fn() { Nil })
}

/// What the strand does next, from the messages in front of it.
///
/// The newest run's message decides. Its call may have a result, and then the run
/// is over. Otherwise the program runs, unless somebody has written since: then the
/// run was cut short, and their message must not start it again.
///
/// ## Examples
///
/// ```gleam
/// assert routine_script.next_step("c-7", []) == routine_script.Decline
/// ```
pub fn next_step(routine: String, context: List(AgentMessage)) -> Step {
  let newest_first = list.reverse(context)

  // Without a run's message there is nothing to do.
  case list.find_map(newest_first, run_of(routine, _)) {
    Error(Nil) -> Decline
    Ok(run) ->
      case list.find_map(newest_first, result_of(run, _)) {
        Ok(outcome) -> Close(run:, outcome:)
        Error(Nil) ->
          case
            list.find(newest_first, is_from_somebody)
            |> result.try(fn(found) {
              run_of(routine, found) |> result.replace(found)
            })
          {
            Ok(started) -> first_or_next(run, facts_of(started), newest_first)
            Error(Nil) -> Decline
          }
      }
  }
}

/// The call a run is at: its facts are saved before its program is called. A
/// program that read the facts of the run before would count from the wrong time,
/// so facts that can't be saved end the run.
fn first_or_next(
  run: Int,
  facts: Option(String),
  newest_first: List(AgentMessage),
) -> Step {
  case facts {
    None -> Call(run:)
    Some(facts) ->
      case list.find_map(newest_first, saved(run, _)) {
        Error(Nil) -> Write(run:, facts:)
        Ok(Ok(Nil)) -> Call(run:)
        Ok(Error(why)) ->
          Close(run:, outcome: failed("run.json can't be written: " <> why))
      }
  }
}

/// The facts that came with a run's message, which are all but its first line.
fn facts_of(started: AgentMessage) -> Option(String) {
  // A run's message is one piece of text, and anything else carries no facts.
  let text = case started {
    message.UserMessage(content: [message.UserText(text:, ..), ..], ..) -> text
    _ -> ""
  }

  string.split_once(text, "\n")
  |> result.map(fn(halves) { halves.1 })
  |> option.from_result
}

/// How saving a run's facts went, if this message is the result of that call.
fn saved(run: Int, each: AgentMessage) -> Result(Result(Nil, String), Nil) {
  case each {
    message.ToolResultMessage(tool_call_id:, content:, is_error:, ..) ->
      case tool_call_id == facts_id(run), is_error {
        True, False -> Ok(Ok(Nil))
        True, True -> Ok(Error(text_of(content)))
        False, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The run a message starts, if it is the project's.
fn run_of(routine: String, each: AgentMessage) -> Result(Int, Nil) {
  // Only the origin the daemon stamps counts. What a message says cannot start a
  // run.
  case each {
    message.UserMessage(
      origin: Some(message.TriggerOrigin(source: from, trigger:, ..)),
      ..,
    )
      if from == source
    -> {
      let prefix = "routine-" <> routine <> "-"

      // Only this routine's own triggers have the prefix.
      case string.starts_with(trigger, prefix) {
        True -> int.parse(string.drop_start(trigger, string.length(prefix)))
        False -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

/// Whether a message was written to this strand by anybody. What the harness adds
/// to a request, such as the digest of the notes, has no origin.
fn is_from_somebody(each: AgentMessage) -> Bool {
  case each {
    message.UserMessage(origin: Some(_), ..) -> True
    message.UserMessage(origin: None, ..)
    | message.AssistantMessage(..)
    | message.ToolResultMessage(..)
    | message.CustomMessage(..) -> False
  }
}

/// The outcome of a run, if this message is the result of its call.
fn result_of(run: Int, each: AgentMessage) -> Result(Outcome, Nil) {
  case each {
    message.ToolResultMessage(tool_call_id:, content:, details:, ..) ->
      case tool_call_id == call_id(run) {
        True -> Ok(outcome_of(details, text_of(content)))
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// What a run's `code_mode` call showed, whole up to `max_shown_chars`. A routine is
/// judged by its `Outcome`. Somebody who waits for the program itself, which a
/// project's router does, needs the compiler's words and any kind of value.
fn shown(run: Int, spec: effects.RequestSpec) -> ProgramEnd {
  // Only a generation carries the conversation.
  let context = case spec {
    effects.GenerationRequest(context:, ..) -> context
    effects.PollRequest(..) | effects.SummaryRequest(..) -> []
  }

  list.find_map(list.reverse(context), end_of(run, _))
  |> result.unwrap(tools.Broke("the program did not start"))
}

/// How a run ended, if this message is the result of its call or of saving its
/// facts.
///
/// ## Examples
///
/// ```gleam
/// // routine_script.end_of(1, result) == Ok(tools.Reported("42"))
/// ```
@internal
pub fn end_of(run: Int, each: AgentMessage) -> Result(ProgramEnd, Nil) {
  // Only the two calls of this run say how it ended.
  case each {
    message.ToolResultMessage(tool_call_id:, content:, details:, ..) -> {
      let text = cut(text_of(content))

      // Only a program that completed has reported anything. A call that saved the
      // facts is never the newest result of a run whose program was called.
      case tool_call_id == call_id(run), completed(details) {
        True, True -> Ok(tools.Reported(text))
        True, False -> Ok(tools.Broke(text))
        False, _ ->
          case tool_call_id == facts_id(run) {
            True -> Ok(tools.Broke(text))
            False -> Error(Nil)
          }
      }
    }
    _ -> Error(Nil)
  }
}

/// Whether a `code_mode` result says that its program came to its own end.
fn completed(details: Option(JsonValue)) -> Bool {
  case details {
    Some(json.Object(fields)) ->
      list.key_find(fields, "status") == Ok(json.String("completed"))
    Some(_) | None -> False
  }
}

/// The most characters of a program's result that its caller is given.
const max_shown_chars = 16_000

fn cut(text: String) -> String {
  case string.drop_start(text, max_shown_chars) {
    "" -> text
    _ -> string.slice(text, 0, max_shown_chars) <> "\n[cut here]"
  }
}

/// The words of a tool result. An image says nothing a project could pass on.
fn text_of(content: List(message.ToolResultBlock)) -> String {
  list.filter_map(content, fn(block) {
    case block {
      message.ToolResultText(text:, ..) -> Ok(text)
      message.ToolResultImage(..) -> Error(Nil)
    }
  })
  |> string.join("\n")
}

/// How a program ended, from the details of its `code_mode` result, with the
/// result's text for a run that never got as far as a value.
///
/// ## Examples
///
/// ```gleam
/// let details = json.Object([
///   #("status", json.String("completed")),
///   #("value", json.Null),
/// ])
/// assert routine_script.outcome_of(option.Some(details), "")
///   == project_routines.Quiet
/// ```
pub fn outcome_of(details: Option(JsonValue), text: String) -> Outcome {
  // A result with no details reads as one with no status, which is a failure.
  let fields = case details {
    Some(json.Object(fields)) -> fields
    Some(_) | None -> []
  }

  // `completed` is the only status under which the program chose how to end.
  case
    list.key_find(fields, "status"),
    list.key_find(fields, "value"),
    list.key_find(fields, "message")
  {
    Ok(json.String("completed")), Ok(value), _ -> said(value)
    _, _, Ok(json.String(words)) -> failed(words)
    _, _, _ -> failed(text)
  }
}

/// What a value says. An object may carry more than its `tell`, for whoever reads
/// the transcript. Anything else is a mistake in the program, and calling it one
/// shows it on the first run.
fn said(value: JsonValue) -> Outcome {
  case value {
    json.Null -> project_routines.Quiet
    json.String(text) -> words(text)
    json.Object(fields) ->
      case list.key_find(fields, "tell") {
        Error(Nil) | Ok(json.Null) -> project_routines.Quiet
        Ok(json.String(text)) -> words(text)
        Ok(_) -> failed("the program's `tell` is not a text")
      }
    json.Bool(_) | json.Int(_) | json.Float(_) | json.Array(_) ->
      failed(
        "the program ended with neither a text, nothing, nor an object with `tell`",
      )
  }
}

fn words(text: String) -> Outcome {
  case string.trim(text) {
    "" -> project_routines.Quiet
    trimmed -> project_routines.Said(project_routines.bounded(trimmed))
  }
}

fn failed(why: String) -> Outcome {
  project_routines.Failed(case string.trim(why) {
    "" -> "the program ended with no result"
    trimmed -> project_routines.bounded(trimmed)
  })
}

// --- the two answers ----------------------------------------------------------

fn call_id(run: Int) -> String {
  "routine-run-" <> int.to_string(run)
}

fn facts_id(run: Int) -> String {
  "routine-facts-" <> int.to_string(run)
}

/// The answer that saves `run.json` in the directory the program starts in.
fn saving(script: Script, run: Int, facts: String) -> AgentMessage {
  assistant(
    script,
    [
      message.AssistantToolCall(call: message.ToolCall(
        id: facts_id(run),
        name: "fs_write",
        arguments: json.Object([
          #("path", json.String("run.json")),
          #("content", json.String(facts)),
        ]),
        thought_signature: None,
        namespace: None,
      )),
    ],
    message.ToolUse,
  )
}

/// The answer that runs the program. The source goes in whole, so what ran is in
/// the transcript as it was approved.
fn calling(script: Script, run: Int) -> AgentMessage {
  assistant(
    script,
    [
      message.AssistantToolCall(call: message.ToolCall(
        id: call_id(run),
        name: codemode_tool.tool_name,
        arguments: json.Object([
          #("program", json.String(script.program.source)),
          #("within_ms", json.Int(script.program.within_ms)),
        ]),
        thought_signature: None,
        namespace: None,
      )),
    ],
    message.ToolUse,
  )
}

/// An answer that ends the turn.
fn ending(script: Script, text: String) -> AgentMessage {
  assistant(
    script,
    [message.AssistantText(text:, text_signature: None)],
    message.Stop,
  )
}

/// The line a finished run leaves in the transcript.
fn closing_line(run: Int, outcome: Outcome) -> String {
  "Run "
  <> int.to_string(run)
  <> case outcome {
    project_routines.Quiet -> " ended with nothing to say."
    project_routines.Said(..) -> " ended, and the project has what it said."
    project_routines.Failed(..) -> " failed."
    project_routines.Lost(..) -> " was cut short."
  }
}

/// A settled answer. Its usage is a proven nothing, because no model was asked.
fn assistant(
  script: Script,
  content: List(message.AssistantBlock),
  stop: message.StopReason,
) -> AgentMessage {
  message.AssistantMessage(
    content:,
    api: identity.provider,
    provider: identity.provider,
    model: identity.model_id,
    response_model: None,
    response_id: None,
    diagnostics: None,
    usage: accounting.zero_usage(),
    stop_reason: stop,
    deferred: None,
    error_message: None,
    raw_stop_reason: None,
    end_turn: case stop {
      message.Stop -> Some(True)
      _ -> None
    },
    timestamp: script.now_ms(),
  )
}

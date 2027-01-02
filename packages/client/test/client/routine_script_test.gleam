//// What a routine's strand answers in place of a model: one call for the run it was
//// told to start, an end when the call has its result, and nothing for anybody else.

import client/project_routines
import client/routine_script
import core/json
import core/message.{type AgentMessage}
import gleam/option.{type Option, None, Some}
import gleam/string
import tools/project as tools

fn from(origin: Option(message.Origin), text: String) -> AgentMessage {
  message.UserMessage(
    content: [message.UserText(text:, text_signature: None)],
    timestamp: 0,
    origin:,
  )
}

fn told(routine: String, run: Int) -> AgentMessage {
  let trigger = routine_script.trigger_of(routine, run)
  from(
    Some(message.TriggerOrigin(routine_script.source, trigger, routine)),
    "Run it.",
  )
}

fn result(run: String, status: String, value: json.JsonValue) -> AgentMessage {
  message.ToolResultMessage(
    tool_call_id: "routine-run-" <> run,
    tool_name: "code_mode",
    content: [message.ToolResultText(text: "shown", text_signature: None)],
    details: Some(
      json.Object([#("status", json.String(status)), #("value", value)]),
    ),
    is_error: False,
    timestamp: 0,
    usage: None,
    added_tool_names: None,
  )
}

pub fn a_run_is_called_once_and_then_ended_test() {
  let started = [told("c-7", 1)]
  assert routine_script.next_step("c-7", started) == routine_script.Call(1)

  // The digest of the notes that the harness adds is nobody's word.
  assert routine_script.next_step("c-7", [told("c-7", 1), from(None, "notes")])
    == routine_script.Call(1)

  let over = [told("c-7", 1), result("1", "completed", json.String("two new"))]
  let done = routine_script.Close(1, project_routines.Said("two new"))
  assert routine_script.next_step("c-7", over) == done

  // A finished run is never called again, whoever writes next.
  let owner = from(Some(message.Origin("owner", "Owner")), "again")
  assert routine_script.next_step("c-7", [
      told("c-7", 1),
      result("1", "completed", json.String("two new")),
      owner,
    ])
    == done

  // The next run is another call.
  assert routine_script.next_step("c-7", [
      told("c-7", 1),
      result("1", "completed", json.Null),
      told("c-7", 2),
    ])
    == routine_script.Call(2)
}

// On another machine the strand saves the facts that came with the run's message
// before it calls the program, and reads both steps from the conversation.
pub fn facts_are_saved_before_the_program_runs_test() {
  let facts = "{\"run\":1}"
  let started =
    from(
      Some(message.TriggerOrigin(
        routine_script.source,
        routine_script.trigger_of("c-7", 1),
        "c-7",
      )),
      routine_script.opening(1, Some(facts)),
    )
  let saving = fn(is_error) {
    message.ToolResultMessage(
      tool_call_id: "routine-facts-1",
      tool_name: "fs_write",
      content: [message.ToolResultText(text: "no room", text_signature: None)],
      details: None,
      is_error:,
      timestamp: 0,
      usage: None,
      added_tool_names: None,
    )
  }
  assert routine_script.next_step("c-7", [started])
    == routine_script.Write(1, facts)
  assert routine_script.next_step("c-7", [started, saving(False)])
    == routine_script.Call(1)

  // A program never reads the facts of another run.
  let assert routine_script.Close(1, project_routines.Failed(why)) =
    routine_script.next_step("c-7", [started, saving(True)])
  assert string.contains(why, "no room")
  assert routine_script.next_step("c-7", [
      started,
      saving(False),
      result("1", "completed", json.Null),
    ])
    == routine_script.Close(1, project_routines.Quiet)
}

pub fn nobody_else_starts_the_program_test() {
  let owner = from(Some(message.Origin("owner", "Owner")), "run it")
  let peer = from(Some(message.PeerOrigin("s", "main")), "routine-c-7-1")
  let github =
    from(Some(message.TriggerOrigin("github", "routine-c-7-1", "eve")), "x")
  assert routine_script.next_step("c-7", [owner]) == routine_script.Decline
  assert routine_script.next_step("c-7", [peer]) == routine_script.Decline
  assert routine_script.next_step("c-7", [github]) == routine_script.Decline

  // Another routine's message has no business here either.
  assert routine_script.next_step("c-7", [told("c-71", 1)])
    == routine_script.Decline

  // A run that was cut short is not started by a later message.
  assert routine_script.next_step("c-7", [told("c-7", 1), owner])
    == routine_script.Decline
}

fn outcome(status: String, rest: List(#(String, json.JsonValue))) {
  routine_script.outcome_of(
    Some(json.Object([#("status", json.String(status)), ..rest])),
    "the text",
  )
}

pub fn a_program_says_something_or_nothing_test() {
  let ended = fn(value) { outcome("completed", [#("value", value)]) }
  assert ended(json.Null) == project_routines.Quiet
  assert ended(json.String(" \n")) == project_routines.Quiet
  assert ended(json.Object([#("seen", json.Int(3))])) == project_routines.Quiet
  assert ended(json.Object([#("tell", json.Null)])) == project_routines.Quiet
  assert ended(json.String("hello")) == project_routines.Said("hello")
  assert ended(json.Object([#("tell", json.String("hello"))]))
    == project_routines.Said("hello")

  // Anything else is a mistake, and the first run shows it.
  let assert project_routines.Failed(_) = ended(json.Int(3))
  let assert project_routines.Failed(_) =
    ended(json.Object([#("tell", json.Int(3))]))

  let assert project_routines.Said(cut) =
    ended(json.String(string.repeat("a", 5000)))
  assert string.ends_with(cut, "[cut here]")
}

pub fn a_program_that_does_not_end_well_has_failed_test() {
  assert outcome("run_failed", [#("message", json.String("no such file"))])
    == project_routines.Failed("no such file")
  assert outcome("vet_rejected", []) == project_routines.Failed("the text")

  // An error a program reports is a failure even beside a value.
  assert outcome("program_failed", [
      #("value", json.String("said")),
      #("message", json.String("gave up")),
    ])
    == project_routines.Failed("gave up")
  assert routine_script.outcome_of(None, "")
    == project_routines.Failed("the program ended with no result")
}

pub fn a_program_that_cannot_run_is_refused_when_it_is_asked_for_test() {
  assert routine_script.readable(
      "import cap/report\npub fn main() { report.text(\"\") }",
    )
    == Ok(Nil)
  let assert Error(_) = routine_script.readable("pub fn main( {")
  let assert Error(why) =
    routine_script.readable(
      "@external(erlang, \"os\", \"cmd\")\nfn cmd(a: String) -> String\npub fn main() { cmd(\"id\") }",
    )
  assert string.contains(why, "can't be run")
}

// A project's router reads the whole of what its program showed, and has to know a
// value from a failure.
pub fn a_program_end_is_what_its_call_showed_test() {
  assert routine_script.end_of(1, result("1", "completed", json.Int(42)))
    == Ok(tools.Reported("shown"))
  assert routine_script.end_of(1, result("1", "program_failed", json.Null))
    == Ok(tools.Broke("shown"))

  // Another run's result, and a message, say nothing of this one.
  assert routine_script.end_of(2, result("1", "completed", json.Null))
    == Error(Nil)
  assert routine_script.end_of(1, told("c-7", 1)) == Error(Nil)
}

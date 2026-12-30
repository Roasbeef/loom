//// That a call is written down before it runs, and doesn't run if it can't be.

import broker/budget
import broker/exec
import broker/framing
import broker/policy
import client/call_tap
import client/codemode
import codemode/identity
import codemode/satellite
import core/clock
import core/ids
import core/json
import core/message
import core/msgpack
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import machine/operation
import machine/strand
import runtime/effects
import telemetry/log
import tools/codemode as codemode_tool
import tools/directory_access
import tools/tool

const held = "hunter2-hunter2"

/// What happened, in order: a record written, or a tool run.
type Happened {
  Wrote(record: String)
  Ran(arguments: json.JsonValue)
}

fn op() -> ids.OpId {
  let #(op, _) = ids.mint_op(ids.generator(clock.fixed(at: 0), seed: 1))
  op
}

/// A tap that writes to `seen`.
fn tap(seen: Subject(Happened)) -> call_tap.Tap {
  call_tap.Tap(
    session: "s-1",
    secrets: fn() { [held] },
    note: fn(record) {
      process.send(seen, Wrote(record))
      Ok(Nil)
    },
    logger: log.discard(),
  )
}

/// A tap whose disk is full.
fn full(seen: Subject(Happened)) -> call_tap.Tap {
  call_tap.Tap(..tap(seen), note: fn(_record) { Error("the disk is full") })
}

fn asked(text: String) -> message.ToolCall {
  message.ToolCall(
    id: "c1",
    name: "bash",
    arguments: json.Object([#("command", json.String(text))]),
    thought_signature: None,
    namespace: None,
  )
}

fn run_of(text: String) -> effects.ToolRun {
  let call = asked(text)
  effects.ToolRun(
    operation: op(),
    step_id: "turn-1:tools",
    source_index: 0,
    strand: "main",
    call:,
    arguments: call.arguments,
    replay: operation.ReplayNever,
    grants: [],
  )
}

/// Tools that clear everything but `rm`, and answer with this outcome.
fn tools(
  seen: Subject(Happened),
  outcome: effects.ToolOutcome,
) -> effects.ToolSurface {
  effects.ToolSurface(
    clear: fn(query) {
      case query.call.arguments {
        json.Object([#("command", json.String("rm"))]) ->
          effects.ClearanceRefused("a hook says no to " <> held)
        given -> effects.Cleared(given, operation.ReplayNever)
      }
    },
    run: fn(run) {
      process.send(seen, Ran(run.arguments))
      outcome
    },
    action_digest: json.to_string,
    replay_still_safe: fn(_) { False },
    execution_mode: fn(_) { effects.ExclusiveExecution },
    recover: Some(fn(_) { effects.OutcomeUnknown }),
  )
}

fn drained(seen: Subject(Happened)) -> List(Happened) {
  case process.receive(seen, 0) {
    Ok(one) -> [one, ..drained(seen)]
    Error(Nil) -> []
  }
}

pub fn a_call_is_written_down_then_run_then_its_end_is_written_test() {
  let seen = process.new_subject()
  let outcome = effects.ToolFailed("it broke on " <> held)
  let surface =
    call_tap.surface(tools(seen, outcome), tap(seen), clock.fixed(at: 0))

  // The answer and the arguments are untouched. Only the records are masked.
  let run = run_of("echo " <> held)
  assert surface.run(run) == outcome
  let assert [Wrote(begun), Ran(arguments), Wrote(ended)] = drained(seen)
    as "written, run, written"
  assert arguments == run.arguments
  assert string.contains(begun, "\"event\":\"started\"")
  assert string.contains(begun, "echo <redacted>")
  assert string.contains(ended, "\"ending\":\"broke\"")
  assert !string.contains(begun <> ended, held)
}

pub fn a_call_that_cannot_be_written_down_does_not_run_test() {
  let seen = process.new_subject()
  let surface =
    call_tap.surface(
      tools(seen, effects.ToolFailed("ran")),
      full(seen),
      clock.fixed(at: 0),
    )

  let assert effects.ToolCompleted(
    result: message.ToolResultMessage(content: [text], is_error: True, ..),
    ..,
  ) = surface.run(run_of("ls"))
    as "the model reads a refusal"
  assert drained(seen) == []
  let assert message.ToolResultText(text:, ..) = text as "the reason is text"
  assert string.contains(text, "was not run")
  assert string.contains(text, "the disk is full")
}

pub fn an_end_that_cannot_be_written_down_keeps_the_answer_test() {
  let seen = process.new_subject()
  let outcome = effects.ToolFailed("the answer")

  // The disk fills while the tool runs.
  let note = fn(record) {
    case string.contains(record, "started") {
      True -> Ok(Nil)
      False -> Error("the disk is full")
    }
  }
  let surface =
    call_tap.surface(
      tools(seen, outcome),
      call_tap.Tap(..tap(seen), note:),
      clock.fixed(at: 0),
    )

  assert surface.run(run_of("ls")) == outcome
}

pub fn a_refused_call_is_written_down_as_refused_test() {
  let seen = process.new_subject()
  let surface =
    call_tap.surface(
      tools(seen, effects.ToolFailed("ran")),
      tap(seen),
      clock.fixed(at: 0),
    )
  let query = fn(text) {
    effects.ClearanceQuery(
      operation: op(),
      step_id: "turn-1:tools",
      source_index: 0,
      call: asked(text),
      configuration: strand.StrandConfiguration(
        model: strand.ModelIdentity(provider: "p", model_id: "m"),
        thinking_level: strand.ThinkingOff,
        active_tool_names: [],
      ),
      grants: [],
    )
  }

  assert surface.clear(query("rm"))
    == effects.ClearanceRefused("a hook says no to " <> held)
  let assert [Wrote(record)] = drained(seen) as "one record"
  assert string.contains(record, "\"event\":\"refused\"")
  assert string.contains(record, "a hook says no to <redacted>")

  // A call that is let through is recorded when it runs and not before.
  let assert effects.Cleared(..) = surface.clear(query("ls")) as "let through"
  assert drained(seen) == []
}

pub fn a_call_lost_in_a_crash_is_written_down_as_lost_test() {
  let seen = process.new_subject()
  let surface =
    call_tap.surface(
      tools(seen, effects.ToolFailed("ran")),
      tap(seen),
      clock.fixed(at: 0),
    )
  let assert Some(recover) = surface.recover as "the surface can recover"

  assert recover(run_of("ls")) == effects.OutcomeUnknown
  let assert [Wrote(record)] = drained(seen) as "one record"
  assert string.contains(record, "\"ending\":\"lost\"")
}

pub fn a_call_that_never_reached_its_machine_is_written_down_so_test() {
  // The watcher has to tell this from a call nobody knows the end of.
  let seen = process.new_subject()
  let surface =
    call_tap.surface(
      effects.ToolSurface(
        ..tools(seen, effects.ToolFailed("ran")),
        recover: Some(fn(_) { effects.NotStarted }),
      ),
      tap(seen),
      clock.fixed(at: 0),
    )
  let assert Some(recover) = surface.recover as "the surface can recover"

  assert recover(run_of("ls")) == effects.NotStarted
  let assert [Wrote(record)] = drained(seen) as "one record"
  assert string.contains(record, "\"ending\":\"never_ran\"")
}

// --- a program's calls --------------------------------------------------------

fn program() -> codemode_tool.Request {
  codemode_tool.Request(
    directory_access: directory_access.none(),
    source: "pub fn main() { todo }",
    seam: codemode_tool.WorkspaceSeam,
    strand: "main",
    op_id: op(),
    step_id: "turn-1:tools",
    source_index: 3,
    workspace: "/work",
    base_policy: policy.workspace_default("/work"),
    demand: exec.FullEnforcement,
    env: [],
    within_ms: 60_000,
    grants: [],
    observe_output: tool.ignore_output(),
  )
}

fn capability() -> satellite.CapRequest {
  satellite.CapRequest(
    cap: "fs.write",
    args: msgpack.MapValue([
      #(msgpack.StringValue("text"), msgpack.BinaryValue(<<held:utf8>>)),
    ]),
    identity: identity.run_phase(identity.for_execution(
      op_id: op(),
      step_id: "turn-1:tools",
      budget: budget.Budget(max_outstanding: 2, deadline_ms: 1),
    )),
    base_policy: policy.workspace_default("/work"),
    demand: exec.FullEnforcement,
    env: [],
    cwd: "/work",
    ordinal: 4,
  )
}

pub fn a_programs_call_is_written_down_at_its_programs_place_test() {
  let seen = process.new_subject()
  let watch = call_tap.watch(tap(seen))
  let admit = watch.admit(program(), satellite.no_precheck)

  assert admit(capability()) == Ok(Nil)
  watch.settled(program())(
    capability(),
    framing.CapErr(code: "denied", message: "not " <> held),
  )

  let assert [Wrote(begun), Wrote(ended)] = drained(seen) as "two records"
  list.each([begun, ended], fn(record) {
    assert string.contains(record, "\"index\":3")
    assert string.contains(record, "\"tool\":\"fs.write\"")
    assert string.contains(record, "\"maker\":\"program\",\"ordinal\":4")
    assert !string.contains(record, held)
  })
  assert string.contains(ended, "denied: not <redacted>")
  assert string.contains(ended, "\"ending\":\"error\"")
}

pub fn a_programs_call_that_cannot_be_written_down_is_refused_test() {
  let seen = process.new_subject()
  let watch: codemode.Watch = call_tap.watch(full(seen))

  let assert Error(satellite.CapDenial(code: "unrecorded", ..)) =
    watch.admit(program(), satellite.no_precheck)(capability())
    as "nothing runs unrecorded"
}

pub fn a_programs_call_its_strand_may_not_make_is_written_down_test() {
  let seen = process.new_subject()
  let watch = call_tap.watch(tap(seen))
  let denial = satellite.CapDenial(code: "tool_not_held", message: "no")

  assert watch.admit(program(), fn(_) { Error(denial) })(capability())
    == Error(denial)
  let assert [Wrote(record)] = drained(seen) as "one record"
  assert string.contains(record, "\"event\":\"refused\"")
}

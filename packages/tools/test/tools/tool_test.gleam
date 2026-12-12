import broker/exec
import core/json
import core/message
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import support/fake_broker
import support/memory_fs
import tools/agent
import tools/bash
import tools/clock
import tools/codemode
import tools/fs
import tools/grep
import tools/history
import tools/job
import tools/remember
import tools/schedule
import tools/tool

fn ctx() -> tool.Ctx {
  let filesystem = memory_fs.filesystem(memory_fs.start())
  let recorded = process.new_subject()
  fake_broker.ctx(
    workspace: "/work",
    filesystem:,
    now: 0,
    script: [],
    recorded:,
  )
}

fn full_registry() -> tool.Registry {
  tool.registry([
    bash.tool(job.unavailable()),
    grep.tool(),
    fs.read_tool(),
    fs.write_tool(),
    fs.edit_tool(),
  ])
}

// --- registry ------------------------------------------------------------

pub fn registry_names_sorted_test() {
  assert tool.names(full_registry())
    == ["bash", "fs_edit", "fs_read", "fs_write", "grep"]
}

pub fn registry_lookup_test() {
  let assert Ok(found) = tool.lookup(full_registry(), "fs_read")
  assert found.name == "fs_read"
  assert tool.lookup(full_registry(), "nope") == Error(Nil)
}

pub fn unknown_tool_dispatch_is_structured_error_test() {
  let outcome = tool.dispatch(full_registry(), ctx(), "teleport", json.Null)
  assert outcome.is_error
  // pi §3.8: an unavailable tool is an ordinary is_error text result
  // and details are omitted — no invented value for a typed contract.
  assert outcome.details == None
  let assert [message.ToolResultText(text:, text_signature: _)] =
    outcome.content
  assert string.contains(text, "teleport")
  assert string.contains(text, "unavailable")
}

pub fn dispatch_runs_the_named_tool_test() {
  let context = ctx()
  let filesystem = context.filesystem
  let assert Ok(Nil) = filesystem.write("/work/f.txt", <<"content\n":utf8>>)
  let outcome =
    tool.dispatch(
      full_registry(),
      context,
      "fs_read",
      json.Object([#("path", json.String("f.txt"))]),
    )
  assert outcome.is_error == False
}

pub fn registered_keeps_registration_order_test() {
  // `names` is sorted for the provider cache's byte prefix; `registered`
  // is not, because the prompt's index reads in contribution order and
  // sorting there would scatter a host's own tools through the built-ins.
  let ordered = tool.registered(full_registry())
  assert list.map(ordered, fn(each) { each.name })
    == ["bash", "grep", "fs_read", "fs_write", "fs_edit"]
}

pub fn snippets_follow_registration_order_and_omit_the_silent_test() {
  // pi's rule, adopted whole: a tool with no `prompt_snippet` is absent
  // from the prompt's index and callable all the same, because the
  // authoritative definition is the wire tool array.
  let silent = tool.Tool(..fs.read_tool(), prompt_snippet: None)
  let registry =
    tool.registry([
      grep.tool(),
      silent,
      fs.write_tool(),
      bash.tool(job.unavailable()),
    ])
  let assert Some(grep_snippet) = grep.tool().prompt_snippet
  let assert Some(write_snippet) = fs.write_tool().prompt_snippet
  let assert Some(bash_snippet) = bash.tool(job.unavailable()).prompt_snippet
  assert tool.snippets(registry) == [grep_snippet, write_snippet, bash_snippet]

  // Omission from the index is not removal from the registry.
  let assert Ok(_) = tool.lookup(registry, "fs_read")
}

pub fn every_built_in_tool_carries_a_snippet_test() {
  // A built-in with no snippet would be invisible in the prompt's index
  // while still being on the wire, which is the one inconsistency the
  // omission rule must not be used to create by accident. Every
  // constructor in the package is listed, not just the five a bare host
  // registers, because the thirteen behind a plane are the ones nothing
  // else here would notice losing their line.
  let every =
    list.flatten([
      [
        bash.tool(job.unavailable()),
        grep.tool(),
        fs.read_tool(),
        fs.write_tool(),
        fs.edit_tool(),
        history.tool(unused_history()),
        remember.tool(unused_memory()),
        codemode.tool_for(unused_code_mode()),
      ],
      agent.tools(unused_agency()),
      schedule.tools(unused_schedules(), unused_limits()),
    ])
  assert list.length(every) == 18
  list.each(every, fn(each) {
    assert each.prompt_snippet != None
  })
}

// --- terminate -----------------------------------------------------------

pub fn outcome_constructors_continue_the_run_test() {
  // Ending a run is a thing a tool has to say, never a thing it can
  // fall into: every constructor defaults to `ContinueRun`.
  assert tool.success("ok").terminate == tool.ContinueRun
  assert tool.failure("no").terminate == tool.ContinueRun
  assert tool.with_details(tool.success("ok"), json.Object([])).terminate
    == tool.ContinueRun
  assert tool.dispatch(full_registry(), ctx(), "teleport", json.Null).terminate
    == tool.ContinueRun
}

/// The declaration projection answers exactly what a lookup plus a field
/// read answered, for a registered name and for one nothing registered.
///
/// The equivalence is what lets the effect plane's declaration slots hold
/// the projection instead of the registry, so it belongs under a gate in
/// the package that owns both sides of it.
pub fn declarations_agree_with_a_lookup_test() {
  let registry = full_registry()
  let declared = tool.declarations(registry)

  list.each(tool.registered(registry), fn(registered) {
    assert tool.declared(declared, registered.name)
      == Ok(tool.Declaration(
        replay: registered.replay,
        execution_mode: registered.execution_mode,
      ))
  })

  assert tool.declared(declared, "teleport") == Error(Nil)
  assert tool.lookup(registry, "teleport") == Error(Nil)
}

pub fn duplicate_name_keeps_later_tool_test() {
  let first = fs.read_tool()
  let second = tool.Tool(..fs.read_tool(), description: "override")
  let assert Ok(found) = tool.lookup(tool.registry([first, second]), "fs_read")
  assert found.description == "override"
}

// --- replay and schema contract ------------------------------------------

pub fn replay_flags_test() {
  // bash is Never (arbitrary external effect); everything else here is
  // Safe — fs_edit via its digest binding to the exact pre-image
  // content, fs_write via idempotent overwrite, reads trivially.
  assert bash.tool(job.unavailable()).replay == tool.Never
  assert grep.tool().replay == tool.Safe
  assert fs.read_tool().replay == tool.Safe
  assert fs.write_tool().replay == tool.Safe
  assert fs.edit_tool().replay == tool.Safe
}

pub fn every_tool_has_object_schema_test() {
  let names = ["bash", "grep", "fs_read", "fs_write", "fs_edit"]
  let registry = full_registry()
  list.each(names, fn(name) {
    let assert Ok(found) = tool.lookup(registry, name)
    let assert json.Object(fields) = found.schema
    let assert Ok(json.String("object")) = list.key_find(fields, "type")
    let assert Ok(json.Object(_)) = list.key_find(fields, "properties")
  })
}

// --- result message construction -----------------------------------------

pub fn to_result_message_test() {
  let outcome =
    tool.success("done")
    |> tool.with_details(json.Object([#("k", json.Int(1))]))
  let result =
    tool.to_result_message(
      outcome,
      tool_call_id: "call_9",
      tool_name: "bash",
      timestamp: 777,
    )
  assert result
    == message.ToolResultMessage(
      tool_call_id: "call_9",
      tool_name: "bash",
      content: [message.ToolResultText(text: "done", text_signature: None)],
      details: Some(json.Object([#("k", json.Int(1))])),
      usage: None,
      added_tool_names: None,
      is_error: False,
      timestamp: 777,
    )
}

pub fn failure_outcome_maps_to_is_error_message_test() {
  let result =
    tool.to_result_message(
      tool.failure("broken"),
      tool_call_id: "call_1",
      tool_name: "grep",
      timestamp: 0,
    )
  let assert message.ToolResultMessage(is_error: True, ..) = result
}

// A result message read back is the outcome it was built from, for each shape
// an outcome has: plain text, text with details, an error, and an image beside
// text, and for each termination flag.

pub fn from_result_message_inverts_to_result_message_test() {
  let image = message.ToolResultImage(data: "AAAA", mime_type: "image/png")
  let outcomes = [
    tool.success("plain"),
    tool.success("detailed")
      |> tool.with_details(json.Object([#("k", json.Int(1))])),
    tool.failure("broken"),
    tool.ToolOutcome(
      content: [tool.text_block("with an image"), image],
      details: None,
      is_error: False,
      terminate: tool.TerminateRun,
    ),
  ]
  list.each(outcomes, fn(outcome) {
    let built =
      tool.to_result_message(
        outcome,
        tool_call_id: "call_1",
        tool_name: "bash",
        timestamp: 5,
      )
    assert tool.from_result_message(built, outcome.terminate) == Ok(outcome)
  })
}

pub fn only_a_tool_result_message_is_an_outcome_test() {
  let user = message.UserMessage(content: [], timestamp: 0, origin: None)
  assert tool.from_result_message(user, tool.ContinueRun) == Error(Nil)
  let custom = message.CustomMessage(schema: "x", payload: json.Null)
  assert tool.from_result_message(custom, tool.ContinueRun) == Error(Nil)
}

// A version disagreement has to reach the reader as two numbers and a
// remedy. Issue #61 was an hour lost to a stale `bin/loom-exec` whose only
// symptom was "the sandbox channel broke protocol", so the assertions here
// are on the parts a reader acts on: both versions, and which build to
// rebuild. The two directions have different remedies and must not
// collapse into one symmetric sentence.

pub fn a_helper_behind_this_build_names_its_rebuild_test() {
  let text =
    tool.exec_failure_text(exec.ProtocolVersionMismatch(helper: 1, broker: 3))
  assert string.contains(text, "1")
  assert string.contains(text, "3")
  assert string.contains(text, "make binaries")
}

pub fn a_helper_ahead_of_this_build_blames_the_harness_test() {
  let text =
    tool.exec_failure_text(exec.ProtocolVersionMismatch(helper: 4, broker: 3))
  assert string.contains(text, "4")
  assert string.contains(text, "3")
  assert string.contains(text, "rebuild the harness")
}

// A lost execution must not read as a refusal. The model decides whether
// to retry, and it can only decide well if the text says the command may
// already have run.
pub fn a_lost_execution_says_it_may_have_run_test() {
  let causes = [exec.HelperActorDown, exec.RelayDown, exec.ExecutorClosing]
  list.each(causes, fn(cause) {
    let text = tool.exec_failure_text(exec.ExecutionLost(cause:))
    assert string.contains(text, "may have run")
    assert string.contains(text, "unknown")
  })
}

// --- seams the snippet census needs ----------------------------------------
//
// Every plane-gated tool is built from a seam record, and the census
// above wants all seventeen constructors rather than the five a bare
// host registers. None of these seams is ever called: a `prompt_snippet`
// is decided when the tool is constructed.

fn unused_refusal() -> String {
  "this seam is never called"
}

fn unused_agency() -> agent.Agency {
  agent.Agency(
    spawn: fn(_caller, _request) { Error(agent.AgencyUnavailable) },
    send: fn(_caller, _to, _text, _within_ms) { Error(agent.AgencyUnavailable) },
    wait: fn(_caller, _handles, _within) { Error(agent.AgencyUnavailable) },
    note: fn(_caller, _key, _value) { Error(agent.AgencyUnavailable) },
    notes: fn(_caller, _prefix) { Error(agent.AgencyUnavailable) },
    todos: fn(_caller, _step) { Error(agent.AgencyUnavailable) },
    roster: fn(_caller) { Error(agent.AgencyUnavailable) },
    max_wait_ms: 1000,
    model_names: [],
    orchestrator_names: [],
    holds: fn(_caller, _tool) { Ok(Nil) },
  )
}

fn unused_code_mode() -> codemode.CodeMode {
  codemode.CodeMode(
    background: None,
    submit: fn(_submission) { panic as "the census never runs a program" },
    seams: codemode.one_seam(
      codemode.SeamOffer(
        seam: codemode.WorkspaceSeam,
        allowed_imports: ["cap/report"],
        serviced_caps: ["proc.run"],
        extra_surfaces: [],
      ),
    ),
    default_within_ms: 300_000,
    max_within_ms: 900_000,
  )
}

fn unused_history() -> history.History {
  history.History(
    read: fn(_, _, _) {
      Error(history.IndexUnavailable(
        reason: "read not configured in this fixture",
      ))
    },
    search: fn(_query) {
      Error(history.IndexUnavailable(reason: unused_refusal()))
    },
    recent: fn(_limit) {
      Error(history.IndexUnavailable(reason: unused_refusal()))
    },
  )
}

fn unused_memory() -> remember.Memory {
  remember.Memory(remember: fn(_note) {
    Error(remember.MemoryUnavailable(reason: unused_refusal()))
  })
}

fn unused_schedules() -> schedule.Schedules {
  schedule.Schedules(
    create: fn(_ctx, _request) {
      Error(schedule.Unavailable(reason: unused_refusal()))
    },
    list: fn(_ctx) { Error(schedule.Unavailable(reason: unused_refusal())) },
    cancel: fn(_ctx, _name, _target) {
      Error(schedule.Unavailable(reason: unused_refusal()))
    },
  )
}

fn unused_limits() -> schedule.Limits {
  schedule.Limits(
    min_interval_seconds: 60,
    default_max_fires: 10,
    max_schedules: 10,
    max_in_seconds: 604_800,
    max_max_fires: 1000,
    max_expires_after_s: 604_800,
  )
}

// A described tool is the six fields a machine which does not hold the tool
// needs to offer it, schedule its calls and index it in the prompt. Every
// field is copied from the tool and nothing is derived or defaulted.
pub fn describe_keeps_exactly_the_declared_fields_test() {
  let described = tool.describe(grep.tool())
  assert described
    == tool.Described(
      name: grep.tool().name,
      description: grep.tool().description,
      prompt_snippet: grep.tool().prompt_snippet,
      schema: grep.tool().schema,
      replay: grep.tool().replay,
      execution_mode: grep.tool().execution_mode,
    )
}

// Describing a registry's tools in registration order is how a workspace
// tells its owner what it offers, so the order is the registration order and
// not the sorted one `names` gives.
pub fn describing_the_registered_tools_keeps_registration_order_test() {
  let registry = tool.registry([grep.tool(), bash.tool(job.unavailable())])
  assert list.map(tool.registered(registry), fn(each) {
      tool.describe(each).name
    })
    == ["grep", "bash"]
}

pub fn clock_tools_use_injected_time_and_stage_only_valid_durations_test() {
  let ctx = ctx()
  let current = clock.time_tool().run(ctx, json.Object([]))
  assert current.details == Some(json.Object([#("unix_ms", json.Int(0))]))
  let sleep = clock.sleep_tool()
  list.each([1, 43_200_000], fn(n) {
    let args = json.Object([#("duration_ms", json.Int(n))])
    let result = sleep.run(ctx, args)
    assert result.details == Some(args)
    assert !result.is_error
  })
  list.each(
    [json.Null, json.String("1"), json.Int(0), json.Int(43_200_001)],
    fn(value) {
      let result = sleep.run(ctx, json.Object([#("duration_ms", value)]))
      assert result.is_error
      assert result.details == None
    },
  )
}

//// Registry-level clearance, the declaration answers and the tool wire render.

import broker/policy
import core/clock
import core/ids
import core/json
import core/message
import gleam/dict
import gleam/option.{None}
import harness/model_facts
import harness/provider
import harness/tool_table
import machine/operation
import machine/strand.{ModelIdentity, StrandConfiguration, ThinkingOff}
import provider/model
import runtime/effects
import tools/tool

fn noop(
  name: String,
  replay: tool.ReplaySafety,
  mode: tool.ExecutionMode,
) -> tool.Tool {
  tool.Tool(
    name:,
    description: "the " <> name <> " tool",
    prompt_snippet: None,
    schema: json.Object([]),
    replay:,
    execution_mode: mode,
    requirements: policy.workspace_default,
    run: fn(_ctx, _arguments) { tool.success("ok") },
  )
}

fn registry() -> tool.Registry {
  tool.registry([
    noop("bash", tool.Never, tool.Exclusive),
    noop("grep", tool.Safe, tool.Concurrent),
  ])
}

fn query(name: String, active: List(String)) -> effects.ClearanceQuery {
  let #(operation, _) = ids.mint_op(ids.generator(clock.fixed(at: 1), seed: 7))
  effects.ClearanceQuery(
    operation:,
    step_id: "step",
    source_index: 0,
    call: message.ToolCall(
      id: "call",
      name:,
      arguments: json.Object([]),
      thought_signature: None,
      namespace: None,
    ),
    configuration: StrandConfiguration(
      model: ModelIdentity(provider: "acme", model_id: "loom-1"),
      thinking_level: ThinkingOff,
      active_tool_names: active,
    ),
    grants: [],
  )
}

// The driver compares the surface's digest with the one the client's raiser
// stored, and the raiser calls `tool_table.action_digest`. A surface that
// answered anything else would make every approval look foreign.
pub fn the_surface_answers_the_digest_approvals_are_bound_to_test() {
  let surface =
    tool_table.surface(tool.declarations(registry()), fn(_run) {
      effects.ToolFailed(reason: "unused")
    })
  let arguments =
    json.Object([
      #("timeout_ms", json.Int(5)),
      #("command", json.String("true")),
    ])
  let reordered =
    json.Object([
      #("command", json.String("true")),
      #("timeout_ms", json.Int(5)),
    ])
  let changed = json.Object([#("command", json.String("false"))])

  assert surface.action_digest(arguments) == tool_table.action_digest(arguments)
  assert surface.action_digest(arguments) == surface.action_digest(reordered)
  assert surface.action_digest(arguments) != surface.action_digest(changed)
}

pub fn an_active_registered_tool_is_cleared_with_its_replay_policy_test() {
  let declared = tool.declarations(registry())
  assert tool_table.clear(declared, query("bash", ["bash", "grep"]))
    == effects.Cleared(
      effective_arguments: json.Object([]),
      replay: operation.ReplayNever,
    )
  assert tool_table.clear(declared, query("grep", ["grep"]))
    == effects.Cleared(
      effective_arguments: json.Object([]),
      replay: operation.ReplaySafe,
    )
}

pub fn a_registered_tool_this_strand_does_not_hold_is_refused_test() {
  let declared = tool.declarations(registry())
  let assert effects.ClearanceRefused(reason:) =
    tool_table.clear(declared, query("bash", ["grep"]))
  assert reason
    == "the tool `bash` is not active for this strand. The system prompt "
    <> "lists the session's tools, and a strand may hold fewer; this one can "
    <> "call only: grep."
}

pub fn an_active_name_with_no_registration_is_unavailable_test() {
  let declared = tool.declarations(registry())
  assert tool_table.clear(declared, query("ghost", ["ghost"]))
    == effects.ClearanceRefused(reason: "the tool `ghost` is unavailable")
}

pub fn the_declaration_answers_fail_safe_for_an_unknown_name_test() {
  let declared = tool.declarations(registry())
  assert !tool_table.replay_still_safe(declared, "ghost")
  assert !tool_table.replay_still_safe(declared, "bash")
  assert tool_table.replay_still_safe(declared, "grep")
  assert tool_table.execution_mode(declared, "ghost")
    == effects.ExclusiveExecution
  assert tool_table.execution_mode(declared, "grep")
    == effects.ConcurrentExecution
}

pub fn only_the_terminating_vocabulary_sets_the_effect_planes_flag_test() {
  assert tool_table.terminates(tool.TerminateRun)
  assert !tool_table.terminates(tool.ContinueRun)
}

pub fn the_wire_render_is_sorted_unique_and_omits_unknown_names_test() {
  let definitions = provider.definitions(registry())
  assert dict.size(definitions) == 2
  let names =
    provider.tool_specs(definitions, ["grep", "ghost", "bash", "grep"])
    |> map_names
  assert names == ["bash", "grep"]
}

fn map_names(specs: List(model.ToolSpec)) -> List(String) {
  case specs {
    [] -> []
    [spec, ..rest] -> [spec.name, ..map_names(rest)]
  }
}

fn facts(api: String) -> model_facts.Lookup {
  fn(identity: strand.ModelIdentity) {
    Ok(model_facts.Known(
      api:,
      resolved: model.ResolvedModel(
        provider: identity.provider,
        model_id: identity.model_id,
        thinking: model.ThinkingOff,
        context_window: 1000,
        max_output_tokens: 100,
      ),
      reading: model_facts.TextOnly,
    ))
  }
}

pub fn clock_discovery_and_clearance_follow_the_captured_effort_test() {
  let active = ["bash", "clock_curr_time", "clock_sleep"]
  let initial = query("clock_sleep", active)
  let persistent =
    StrandConfiguration(
      ..initial.configuration,
      model: ModelIdentity(provider: "work", model_id: "gpt-6.3-astra"),
      thinking_level: strand.ThinkingPersistent,
    )
  let off = StrandConfiguration(..persistent, thinking_level: ThinkingOff)
  let lookup = facts("codex-subscription")
  assert tool_table.active_names(lookup, off) == ["bash"]
  assert tool_table.active_names(lookup, persistent) == active
  assert tool_table.active_names(facts("openai-responses"), persistent)
    == ["bash"]
  assert tool_table.active_names(
      lookup,
      StrandConfiguration(..persistent, model: initial.configuration.model),
    )
    == ["bash"]

  // Changing effort must neither override nor forget a strand restriction.
  let restricted =
    StrandConfiguration(..persistent, active_tool_names: ["clock_curr_time"])
  assert tool_table.active_names(lookup, restricted) == ["clock_curr_time"]
  let declared =
    tool.declarations(
      tool.registry([noop("clock_sleep", tool.Safe, tool.Exclusive)]),
    )
  let surface = tool_table.routed_surface(declared, lookup, fn(_) { panic })
  let clear = fn(configuration) {
    surface.clear(effects.ClearanceQuery(..initial, configuration:))
  }
  let assert effects.Cleared(..) = clear(persistent)
  let assert effects.ClearanceRefused(..) = clear(restricted)
  let assert effects.ClearanceRefused(reason:) = clear(off)
  assert reason
    == "the tool `clock_sleep` is not active for this strand. The system prompt lists the session's tools, and a strand may hold fewer; this one can call only: bash."
}

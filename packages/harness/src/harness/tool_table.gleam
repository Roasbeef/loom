//// The tool half of `runtime/effects.Effects` which needs only the registry:
//// clearance, the replay and scheduling declarations, and the conversion of a
//// tool's outcome into the result message the runtime commits.
////
//// Everything here is registry-level. Clearance reads a registration's replay
//// declaration and nothing else, and the two declaration questions the
//// machine asks (is replay still safe, may this call run beside others) read
//// two words of a registration. They therefore take the declaration
//// projection (`tool.Declarations`) rather than the registry: `Effects` is a
//// record of closures copied into every process of a session assembly, BEAM
//// drops sharing when it copies, and a closure which held the registry to
//// answer a declaration question put a copy of every tool's executor into each
//// of those heaps.
////
//// Policy composition against a broker happens later, inside a tool's own
//// `clear_call`. A clearance here is not an execution grant.
////
//// ## Flow
////
//// `surface` assembles a `ToolSurface` from the declaration projection and a
//// run function. `clear` decides a planned call, `replay_still_safe` and
//// `execution_mode` answer the machine's declaration questions,
//// `action_digest` names what a call would do so an approval can be bound to
//// it, and `completed` is the one place a tool's outcome becomes the effect
//// plane's answer. `run_registry` is the whole run for a host with no
//// workspace machinery: a fresh context, `tool.dispatch`, and `finished`.

import core/clock.{type Clock}
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/list
import gleam/option.{None}
import gleam/string
import harness/model_facts
import machine/operation.{type ReplayPolicy}
import machine/strand
import provider/model
import runtime/effects
import tools/blob
import tools/tool.{type Registry}

/// Assembles the tool surface from a registry's declarations and a `run`
/// function. `recover` is left `None`: a host whose tools run in this VM has
/// nothing to ask about a call the runtime lost.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.surface(tool.declarations(registry), run)
/// ```
///
pub fn surface(
  declared: tool.Declarations,
  run: fn(effects.ToolRun) -> effects.ToolOutcome,
) -> effects.ToolSurface {
  routed_surface(declared, fn(_) { Error(Nil) }, run)
}

/// Applies the same model restrictions at clearance as at discovery.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.routed_surface(tool.declarations(registry), lookup, run)
/// ```
///
pub fn routed_surface(
  declared: tool.Declarations,
  lookup: model_facts.Lookup,
  run: fn(effects.ToolRun) -> effects.ToolOutcome,
) -> effects.ToolSurface {
  effects.ToolSurface(
    clear: fn(query) {
      clear_active(declared, query, active_names(lookup, query.configuration))
    },
    run:,
    action_digest:,
    replay_still_safe: fn(name) { replay_still_safe(declared, name) },
    execution_mode: fn(name) { execution_mode(declared, name) },
    recover: None,
  )
}

/// The digest of the *action* a call would take: its effective arguments,
/// canonicalised and hashed.
///
/// This is what an approval is bound to, and it is deliberately not part of
/// `client/escalate.record_id`. The id is the identity of the *question* and
/// has to stay coarse, or a retry loop mints one row and one prompt per attempt
/// (#45/#50). The digest is the identity of the *answer*: `claimed`
/// hands an approval on only to a claimant that digests the same, and
/// anything else re-opens the question (#65).
///
/// The arguments are the post-clearance `effects.ToolRun.arguments` —
/// the exact `JsonValue` a resumed call re-executes with — so the digest
/// binds the bytes that will actually run rather than a summary of them.
/// Both sides of every comparison come through the same canonicalise →
/// render pipeline, so field order and whitespace cannot re-prompt and
/// any value difference does. Nothing is excluded: a field the consent
/// layer overlooks is a field the model may vary after consent.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.action_digest(run.arguments)
/// ```
///
pub fn action_digest(arguments: JsonValue) -> String {
  let rendered = json.to_string(json.canonical(arguments))
  let digest = blob.ref_for(bit_array.from_string(rendered))

  // Truncated exactly as `client/escalate.record_id` is, and for the same
  // reason: 128 bits is far past what a session's escalation set can collide
  // in.
  string.slice(digest, at_index: 7, length: 32)
}

/// Clears one planned call at registry level: active and registered means
/// cleared with the model's arguments and the registration's replay policy;
/// anything else is refused, and the driver stages the reason as the ordinary
/// in-band error result.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.clear(tool.declarations(registry), query)
/// // -> effects.Cleared(effective_arguments: .., replay: ReplayNever)
/// ```
///
pub fn clear(
  declared: tool.Declarations,
  query: effects.ClearanceQuery,
) -> effects.Clearance {
  clear_active(
    declared,
    query,
    active_names(fn(_) { Error(Nil) }, query.configuration),
  )
}

/// Narrows the captured allowlist without granting either clock implicitly.
/// A missing catalogue entry cannot establish a subscription.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.active_names(lookup, configuration)
/// ```
///
pub fn active_names(
  lookup: model_facts.Lookup,
  configuration: strand.StrandConfiguration,
) -> List(String) {
  let names = configuration.active_tool_names

  // Only persistent subscription turns need local clock functions.
  case
    configuration.thinking_level == strand.ThinkingPersistent
    && local_clock(lookup, configuration.model)
  {
    True -> names
    False ->
      list.filter(names, fn(name) {
        name != "clock_sleep" && name != "clock_curr_time"
      })
  }
}

/// Confirms the captured model still resolves to the subscription adapter.
fn local_clock(
  lookup: model_facts.Lookup,
  identity: strand.ModelIdentity,
) -> Bool {
  // Check the model as well as the provider alias in a restored identity.
  case lookup(identity) {
    Ok(known) ->
      known.api == "codex-subscription"
      && known.resolved.model_id == identity.model_id
      && model.supports_persistent(identity.model_id, known.api)
    Error(Nil) -> False
  }
}

/// Refusal messages must not enumerate tools withheld from this turn.
fn clear_active(
  declared: tool.Declarations,
  query: effects.ClearanceQuery,
  active: List(String),
) -> effects.Clearance {
  let name = query.call.name

  // Check whether the tool is active in the strand's configuration.
  case list.contains(active, name) {
    False ->
      effects.ClearanceRefused(
        reason: "the tool `"
        <> name
        <> "` is not active for this strand. The system prompt lists the "
        <> "session's tools, and a strand may hold fewer; this one can call "
        <> "only: "
        <> string.join(active, ", ")
        <> ".",
      )
    True ->
      case tool.declared(declared, name) {
        Ok(declaration) ->
          effects.Cleared(
            effective_arguments: query.call.arguments,
            replay: replay_policy(declaration.replay),
          )
        Error(Nil) ->
          effects.ClearanceRefused(
            reason: "the tool `" <> name <> "` is unavailable",
          )
      }
  }
}

/// Whether the named tool's registration declares safe replay (pi section
/// 4.5: stored and current must both say safe). Unregistered names are never
/// safe.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.replay_still_safe(tool.declarations(registry), "fs_read")
/// //   == True
/// ```
///
pub fn replay_still_safe(declared: tool.Declarations, name: String) -> Bool {
  case tool.declared(declared, name) {
    Ok(declaration) ->
      case declaration.replay {
        tool.Safe -> True
        tool.Never -> False
      }
    Error(Nil) -> False
  }
}

/// The named tool's scheduling constraint, mapped from its registration.
/// Unregistered names report exclusive: the safe direction, and the clearance
/// which follows refuses them anyway.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.execution_mode(tool.declarations(registry), "fs_read")
/// //   == effects.ConcurrentExecution
/// ```
///
pub fn execution_mode(
  declared: tool.Declarations,
  name: String,
) -> effects.ExecutionMode {
  case tool.declared(declared, name) {
    Ok(declaration) ->
      case declaration.execution_mode {
        tool.Exclusive -> effects.ExclusiveExecution
        tool.Concurrent -> effects.ConcurrentExecution
      }
    Error(Nil) -> effects.ExclusiveExecution
  }
}

/// Maps the tool package's replay declaration onto the machine's persisted
/// replay policy.
///
/// ## Examples
///
/// ```gleam
/// assert tool_table.replay_policy(tool.Never) == operation.ReplayNever
/// ```
///
pub fn replay_policy(safety: tool.ReplaySafety) -> ReplayPolicy {
  case safety {
    tool.Never -> operation.ReplayNever
    tool.Safe -> operation.ReplaySafe
  }
}

/// The tool vocabulary's answer as the effect plane's frozen field.
///
/// `runtime/effects`, `machine` and `core` carry `terminate` as a `Bool`; the
/// tool vocabulary names it. This is the only place the two touch, and
/// therefore the only place the polarity is written down.
///
/// ## Examples
///
/// ```gleam
/// assert tool_table.terminates(tool.TerminateRun)
/// ```
///
pub fn terminates(terminate: tool.Terminate) -> Bool {
  case terminate {
    tool.ContinueRun -> False
    tool.TerminateRun -> True
  }
}

/// The one place a tool outcome becomes the effect plane's answer, shared by
/// the executed and the refused-to-run paths so both build the same shape.
/// Always `ToolCompleted`: dispatch is total and a tool failure is an in-band
/// `is_error` result, never a harness fault.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.completed(tool.success("ok"), run, now)
/// ```
///
pub fn completed(
  outcome: tool.ToolOutcome,
  run: effects.ToolRun,
  now: Int,
) -> effects.ToolOutcome {
  effects.ToolCompleted(
    result: tool.to_result_message(
      outcome,
      tool_call_id: run.call.id,
      tool_name: run.call.name,
      timestamp: now,
    ),
    terminate: terminates(outcome.terminate),
  )
}

/// `completed`, stamped with the time from an injected clock.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.finished(tool.failure("no"), run, clock.fixed(at: 0))
/// ```
///
pub fn finished(
  outcome: tool.ToolOutcome,
  run: effects.ToolRun,
  clock: Clock,
) -> effects.ToolOutcome {
  let #(now, _clock) = clock.read(clock)
  completed(outcome, run, now)
}

/// Runs one cleared call through a registry: a fresh context per call from
/// `context`, `tool.dispatch`, and the outcome wrapped as the result message
/// the runtime commits.
///
/// ## Examples
///
/// ```gleam
/// // tool_table.run_registry(registry, context, clock, run)
/// ```
///
pub fn run_registry(
  registry: Registry,
  context: fn(effects.ToolRun) -> tool.Ctx,
  clock: Clock,
  run: effects.ToolRun,
) -> effects.ToolOutcome {
  let outcome =
    tool.dispatch(registry, context(run), run.call.name, run.arguments)
  finished(outcome, run, clock)
}

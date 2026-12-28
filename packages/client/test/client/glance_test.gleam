//// The glance loop against a real runtime: the usage hook casts, the
//// machine books and launches, and a scripted summarizer's answer lands in
//// the strand's `client/glance/` cell.
////
//// The runtime is real because what the loop does is read `op.meta`, a
//// strand's state and branch straight off the store and commit a reserved
//// fact through the writer, and none of those can be faked without testing
//// the fake. The provider hangs, so every operation the fixtures open stays
//// live for the length of a test, and the summarizer is a script that
//// records each request it is sent.

import client/auxiliary
import client/glance
import client/glancepace
import core/accounting
import core/clock
import core/entry
import core/glance as glance_cell
import core/ids.{type OpId}
import core/message
import core/usage_evidence
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor as otp_actor
import gleam/result
import gleam/string
import gleam/time/timestamp
import machine/strand as machine_strand
import provider/gateway as provider_gateway
import provider/model
import provider/secret
import provider/stream
import runtime/api
import runtime/effects
import runtime/hooks
import session/session
import storage/storage
import support/addresses
import support/provider as provider_test
import telemetry/log
import weft/poll
import weft/registry as address

const sub = "sub:main/audit-1a2b"

// --- the pure edges ----------------------------------------------------------

// The terminal covers the advisor itself, so it is never summarized. The
// primary is summarized only when a cheap model is routed, so that no glance
// of `main` is a request to the main model. Sub-agents are summarized on
// either route.
pub fn the_primary_is_watched_only_on_a_cheap_route_test() {
  assert glance.is_watched(sub, glance.Cheap)
  assert glance.is_watched(sub, glance.MainOnly)
  assert glance.is_watched("review", glance.MainOnly)
  assert glance.is_watched("main", glance.Cheap)
  assert !glance.is_watched("main", glance.MainOnly)
  assert !glance.is_watched("advisor", glance.Cheap)
  assert !glance.is_watched("advisor", glance.MainOnly)
}

// The route follows the catalogue: a routed `summarize` or `subagent` role
// is cheap, and only `main` is not.
pub fn the_route_is_cheap_unless_only_main_is_routed_test() {
  assert glance.route(routing([model.Main, model.Summarize])) == glance.Cheap
  assert glance.route(routing([model.Main, model.Subagent])) == glance.Cheap
  assert glance.route(routing([model.Main])) == glance.MainOnly
}

// The figure a glance carries is the context the newest row measured, and
// an adjustment row measures nothing.
pub fn the_context_is_the_rows_whole_prompt_and_answer_test() {
  assert glance.context_of(a_row(False)) == Some(100 + 30 + 5 + 7)
  assert glance.context_of(a_row(True)) == None
}

pub fn unknown_final_usage_does_not_reset_context_to_zero_test() {
  let row = a_row(False)
  let missing =
    message.Usage(
      ..accounting.zero_usage(),
      evidence: usage_evidence.unknown(usage_evidence.Api),
    )
  let report = accounting.from_usage(row.usage) |> accounting.append(missing)
  let fallback =
    entry.UsageRow(
      ..row,
      usage: accounting.total(report),
      details: Some(accounting.details(report, [])),
    )
  assert glance.context_of(fallback) == None
  let complete =
    message.Usage(
      ..missing,
      evidence: usage_evidence.reported(usage_evidence.Api),
    )
  let measured = accounting.from_usage(complete)
  assert glance.context_of(
      entry.UsageRow(
        ..row,
        usage: complete,
        details: Some(accounting.details(measured, [])),
      ),
    )
    == Some(0)
  let historical =
    message.Usage(
      ..row.usage,
      evidence: usage_evidence.unknown(usage_evidence.Other),
    )
  assert glance.context_of(
      entry.UsageRow(..row, usage: historical, details: None),
    )
    == Some(142)
  assert glance.context_of(entry.UsageRow(..fallback, adjustment: True)) == None
}

// A new user with no role table still gets a glance: the summarizer
// falls back from `summarize` to `subagent` to `main`, always with thinking
// off, and only a catalogue that routes nothing has no target.
pub fn the_summarizer_falls_back_to_the_routed_roles_test() {
  let off = Some(model.ThinkingOff)

  assert glance.target(routing([model.Main, model.Subagent, model.Summarize]))
    == Ok(model.ForRole(role: model.Summarize, thinking: off))
  assert glance.target(routing([model.Main, model.Subagent]))
    == Ok(model.ForRole(role: model.Subagent, thinking: off))
  assert glance.target(routing([model.Main]))
    == Ok(model.ForRole(role: model.Main, thinking: off))
  let assert Error(_reason) = glance.target(routing([]))
    as "a catalogue that routes nothing has no target"
}

// --- the loop ------------------------------------------------------------------

// The first step of a sub-agent's operation produces a glance for it, and
// on a cheap route so does a step on the primary: the attention inbox needs
// a line of what `main` is doing now (`protocol-change/121`). Each cell
// names its own strand's operation, and a sub-agent's request is about the
// sub-agent's own task.
pub fn a_sub_agent_step_and_a_main_step_both_write_glances_on_a_cheap_route_test() {
  let assert Ok(rig) = a_rig(glancepace.default_pace, fixed_clock())
    as "the glance rig must open"
  let hooked = glance.hooks(hooks.build(hooks.new()), rig.name)

  hooked.usage(rig.primary, a_row(False))
  hooked.usage(rig.child, a_row(False))

  let assert Ok(written) = await_glance(rig, fn(_cell) { True })
    as "the sub-agent's glance must be written"
  assert written.operation == ids.op_id_to_string(rig.child)
  assert written.title == "Audit the funding flow"
  assert written.summary == "Reading fundeeProcessOpenChannel in manager.go"
  assert written.tokens == 142
  assert written.at == 1_756_000_000_000

  let assert poll.Answered(main_cell) =
    poll.until(within: 5000, every: 20, attempt: fn() {
      case glance_of(rig, "main") {
        Ok(found) -> poll.Done(found)
        Error(Nil) -> poll.Retry
      }
    })
    as "the primary's glance must be written"
  assert main_cell.operation == ids.op_id_to_string(rig.primary)

  // Both strands were asked, and one request is about the sub-agent's own
  // task and asks for a title.
  let asked = requests(rig)
  assert list.length(asked) == 2
  assert list.any(asked, fn(request) {
    string.contains(request, "Audit the channel funding flow")
    && string.contains(request, "TITLE:")
  })
  stop(rig)
}

// With only `main` routed, a glance of `main` would be a request to the main
// model for every working turn, so the primary's step books nothing while the
// sub-agent is summarized as before. The primary's step is cast first from
// this same process, so by the time the sub-agent's cell exists the machine
// has handled the primary's. This holds the loop's behaviour on one schedule;
// the rule itself is pinned deterministically by the `is_watched` test.
pub fn a_main_step_asks_nothing_when_only_main_is_routed_test() {
  let assert Ok(rig) =
    a_rig_with_summarizer(
      glance.MainOnly,
      glancepace.default_pace,
      fixed_clock(),
      scripted,
    )
    as "the glance rig must open"
  let hooked = glance.hooks(hooks.build(hooks.new()), rig.name)

  hooked.usage(rig.primary, a_row(False))
  hooked.usage(rig.child, a_row(False))

  let assert Ok(written) = await_glance(rig, fn(_cell) { True })
    as "the sub-agent's glance must be written"
  assert written.operation == ids.op_id_to_string(rig.child)
  assert glance_of(rig, "main") == Error(Nil)
  let assert [request] = requests(rig) as "only the sub-agent was asked"
  assert string.contains(request, "Audit the channel funding flow")
  assert string.contains(request, "TITLE:")
  stop(rig)
}

// A second step inside the interval is not asked about at once; the
// machine's own wake asks once the interval has passed, reusing the title
// it already wrote and asking only for the "now" line. Deleting the wake's
// arming fails this test, which is what makes the timer a tested one
// (`docs/weft.md` rule 7). The interval is wide enough that the scripted
// first round trip cannot outlast it even on a loaded box: if it did, the
// second step would launch on its own arrival and the test would pass with
// no timer at all.
pub fn a_later_step_is_summarized_on_the_wake_test() {
  let pace = glancepace.Pace(..glancepace.default_pace, every_ms: 1500)
  let assert Ok(rig) = a_rig(pace, wall_clock()) as "the glance rig must open"
  let hooked = glance.hooks(hooks.build(hooks.new()), rig.name)

  hooked.usage(rig.child, a_row(False))
  let assert Ok(_first) = await_glance(rig, fn(_cell) { True })
    as "the first glance must be written"

  hooked.usage(rig.child, a_row(False))
  let assert Ok(refreshed) =
    await_glance(rig, fn(cell) { cell.summary == "Editing funding.go" })
    as "the wake must ask again once the interval passed"
  assert refreshed.title == "Audit the funding flow"

  let assert [_first, second] = requests(rig)
    as "exactly two requests must have been made"
  assert !string.contains(second, "TITLE:")
  assert string.contains(second, "\"Audit the funding flow\"")
  stop(rig)
}

// --- the rig -------------------------------------------------------------------

pub fn a_failed_glance_retains_one_request_row_without_a_fact_test() {
  let final = accounting.unknown_usage(usage_evidence.Other)
  let first = message.Usage(..final, input: 17, total_tokens: 17)
  let report = accounting.from_usage(first) |> accounting.append(final)
  let assert Ok(rig) =
    a_rig_with_summarizer(
      glance.Cheap,
      glancepace.default_pace,
      fixed_clock(),
      fn(asked) {
        auxiliary.Summarizer(ask: fn(request) {
          process.send(asked, request)
          Error(auxiliary.Failure("failed", report))
        })
      },
    )
    as "The glance rig must boot."
  let hooked = glance.hooks(hooks.build(hooks.new()), rig.name)
  hooked.usage(rig.child, a_row(False))
  let assert poll.Answered(value: rows) =
    poll.until(within: 5000, every: 20, attempt: fn() {
      case storage.scan_usage(rig.session.store, storage.usage_scan()) {
        Ok([row]) -> poll.Done([row])
        Ok(_) | Error(_) -> poll.Retry
      }
    })
    as "The failed glance's report must commit."
  let assert [row] = rows as "One ask must own exactly one ledger row."
  assert accounting.decode_row(row) == Ok(report)
  assert glance_of(rig, sub) == Error(Nil)
  let assert [_request] = requests(rig)
    as "The failure must not dispatch another request implicitly."
  stop(rig)
}

type Rig {
  Rig(
    session: session.Session,
    runtime: api.Runtime,
    name: address.Address(glance.Message),
    primary: OpId,
    child: OpId,
    asked: Subject(String),
  )
}

// A runtime whose provider hangs, a primary run and a sub-agent run both
// left open on it, and the loop started over a scripted summarizer that
// answers with a title first and a new "now" line on every later request.
fn a_rig(
  pace: glancepace.Pace,
  loop_clock: clock.Clock,
) -> Result(Rig, String) {
  a_rig_with_summarizer(glance.Cheap, pace, loop_clock, scripted)
}

fn a_rig_with_summarizer(
  route: glance.Route,
  pace: glancepace.Pace,
  loop_clock: clock.Clock,
  summarize: fn(Subject(String)) -> auxiliary.Summarizer,
) -> Result(Rig, String) {
  use opened <- result.try(
    session.open_memory(fixed_clock())
    |> result.replace_error("the memory session did not open"),
  )
  use entropy <- result.try(start_entropy())
  use runtime <- result.try(
    api.open(
      opened,
      effects.Effects(
        clock: fixed_clock(),
        entropy:,
        timers: effects.real_timers(),
        provider: hanging_provider(),
        tools: refusing_tools(),
        hooks: effects.default_hooks(),
      ),
      api.default_options(a_configuration()),
    )
    |> result.map_error(string.inspect),
  )
  use primary <- result.try(
    api.prompt(runtime, [user("Refactor the router")])
    |> result.map_error(string.inspect),
  )
  use child <- result.try(
    api.create_strand(
      runtime,
      named: sub,
      configuration: a_configuration(),
      at: None,
      brief: [user("Audit the channel funding flow for panics")],
    )
    |> result.map_error(string.inspect),
  )

  let asked = process.new_subject()
  let name = addresses.new()
  use _started <- result.try(
    glance.start(glance.Wiring(
      session: opened,
      runtime: fn() { Ok(runtime) },
      summarizer: summarize(asked),
      clock: loop_clock,
      route:,
      pace:,
      logger: log.discard(),
      name:,
    ))
    |> result.replace_error("the glance machine did not start"),
  )
  Ok(Rig(session: opened, runtime:, name:, primary:, child:, asked:))
}

// Titles the task on a first request and says something new on each later
// one, so a test can tell a refresh from the first answer.
fn scripted(asked: Subject(String)) -> auxiliary.Summarizer {
  auxiliary.Summarizer(ask: fn(request) {
    process.send(asked, request)
    let text = case string.contains(request, "TITLE:") {
      True ->
        "TITLE: Audit the funding flow\n"
        <> "NOW: Reading fundeeProcessOpenChannel in manager.go"
      False -> "NOW: Editing funding.go"
    }
    Ok(auxiliary.Answer(
      text:,
      usage: accounting.unknown_usage(usage_evidence.Other),
      accounting: accounting.from_usage(accounting.unknown_usage(
        usage_evidence.Other,
      )),
      stop_reason: message.Stop,
    ))
  })
}

fn requests(rig: Rig) -> List(String) {
  case process.receive(rig.asked, 0) {
    Ok(request) -> [request, ..requests(rig)]
    Error(Nil) -> []
  }
}

fn await_glance(
  rig: Rig,
  wanted: fn(glance_cell.Glance) -> Bool,
) -> Result(glance_cell.Glance, Nil) {
  case
    poll.until(within: 5000, every: 20, attempt: fn() {
      case glance_of(rig, sub) {
        Ok(found) ->
          case wanted(found) {
            True -> poll.Done(found)
            False -> poll.Retry
          }
        Error(Nil) -> poll.Retry
      }
    })
  {
    poll.Answered(value:) -> Ok(value)
    poll.Expired | poll.Failed(error: _never) -> Error(Nil)
  }
}

fn glance_of(rig: Rig, strand: String) -> Result(glance_cell.Glance, Nil) {
  case api.fact_cell(rig.runtime, glance_cell.key(strand)) {
    Ok(Some(api.FactCell(value:, ..))) ->
      glance_cell.decode(value) |> result.replace_error(Nil)
    Ok(None) | Error(_) -> Error(Nil)
  }
}

// The machine first, then the tree it writes through, for the reason
// `advisor_test.stop` gives: a machine left alive over a dead writer
// crashes on its next write, and it is linked to the test process.
fn stop(rig: Rig) -> Nil {
  case addresses.owner(rig.name) {
    Ok(pid) -> {
      process.unlink(pid)
      process.kill(pid)
    }
    Error(Nil) -> Nil
  }
  process.kill(rig.runtime.tree.supervisor)
}

// --- fixtures ------------------------------------------------------------------

fn a_row(adjustment: Bool) -> entry.UsageRow {
  let #(id, _generator) =
    ids.mint_usage(ids.generator(clock.fixed(at: 1000), seed: 5))
  entry.UsageRow(
    id:,
    seq: 1,
    entry_id: None,
    adjustment:,
    usage: message.Usage(
      ..accounting.unknown_usage(usage_evidence.Other),
      input: 100,
      cache_read: 30,
      cache_write: 5,
      output: 7,
    ),
    details: None,
  )
}

fn routing(roles: List(model.Role)) -> provider_gateway.Gateway {
  let identity =
    model.ResolvedModel(
      provider: "acme",
      model_id: "loom-1",
      thinking: model.ThinkingHigh,
      context_window: 100_000,
      max_output_tokens: 4096,
    )
  let gateway =
    provider_gateway.new(
      transport: provider_test.silent(),
      secrets: secret.from_list([]),
      clock: clock.fixed(at: 0),
    )
    |> provider_gateway.add_provider(provider_gateway.AnthropicProvider(
      name: "acme",
      base_url: "https://acme.invalid",
      api_key_secret: "ACME_KEY",
    ))
  list.fold(roles, gateway, fn(gateway, role) {
    provider_gateway.route(gateway, role, [identity])
  })
}

fn fixed_clock() -> clock.Clock {
  clock.fixed(at: 1_756_000_000_000)
}

// A clock that moves, for the one test whose property is a wait.
fn wall_clock() -> clock.Clock {
  clock.from_function(fn() {
    let #(seconds, nanoseconds) =
      timestamp.to_unix_seconds_and_nanoseconds(timestamp.system_time())
    seconds * 1000 + nanoseconds / 1_000_000
  })
}

fn a_configuration() -> machine_strand.StrandConfiguration {
  machine_strand.StrandConfiguration(
    model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
    thinking_level: machine_strand.ThinkingOff,
    active_tool_names: [],
  )
}

fn user(text: String) -> message.AgentMessage {
  message.UserMessage(
    content: [message.UserText(text:, text_signature: None)],
    timestamp: 0,
    origin: None,
  )
}

fn hanging_provider() -> effects.ProviderSurface {
  effects.ProviderSurface(timeout_ms: 30_000, request: fn(_spec) {
    stream.immediate(events: process.new_subject(), cancel: fn() { Nil })
  })
}

fn refusing_tools() -> effects.ToolSurface {
  effects.ToolSurface(
    clear: fn(_query) {
      effects.ClearanceRefused(reason: "no tools in this harness")
    },
    run: fn(_run) { effects.ToolFailed(reason: "no tools in this harness") },
    action_digest: fn(_arguments) { "" },
    replay_still_safe: fn(_name) { False },
    execution_mode: fn(_name) { effects.ExclusiveExecution },
    recover: None,
  )
}

fn start_entropy() -> Result(fn() -> Int, String) {
  otp_actor.new(1)
  |> otp_actor.on_message(fn(next, reply) {
    process.send(reply, next)
    otp_actor.continue(next + 1)
  })
  |> otp_actor.start
  |> result.map(fn(counter) {
    fn() { process.call(counter.data, waiting: 1000, sending: fn(r) { r }) }
  })
  |> result.replace_error("the entropy counter did not start")
}

// A summarize model asked with thinking off may still reason, and the
// reasoning counts against the cap. At 160 tokens about one glance in
// fourteen spent the whole cap reasoning and had no answer, so the cap must
// leave room for reasoning on top of the seventy-odd tokens a glance takes.
pub fn the_answer_cap_leaves_room_to_reason_test() {
  assert glance.max_answer_tokens >= 1024
}

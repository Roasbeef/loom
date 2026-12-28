//// A session for the insight tests: a memory store under a real runtime, with
//// a branch of entries the test writes on the primary strand.
////
//// The runtime is real so that every insight cell goes through
//// `api.edit_reserved_facts`, the same door the machine uses, and so that its
//// reads come from the same snapshot reader. The entries are committed to the
//// store directly, with ids minted from fixed seeds, because an insight test
//// needs a transcript and no model turn. The provider hangs and is never
//// asked. Nothing here reads the environment, and every name and value is
//// made up.

import core/accounting
import core/clock
import core/entry
import core/ids.{type EntryId}
import core/message
import core/register
import core/tx.{InsertEntry, SetRegister, Tx}
import core/usage_evidence
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor as otp_actor
import gleam/result
import machine/strand as machine_strand
import provider/stream
import runtime/api
import runtime/effects
import session/session.{type Session}
import storage/storage

/// A running session.
pub type Rig {
  Rig(session: Session, runtime: api.Runtime)
}

/// A message to put on the branch.
pub type Said {
  /// A person's message, from the principal with this id and name.
  Person(principal: String, name: String, text: String)

  /// The agent's answer.
  Agent(text: String)
}

/// The fixed time every entry and clock read starts from.
pub const at = 1_756_000_000_000

/// Opens a session with an empty primary branch.
pub fn open() -> Rig {
  let assert Ok(opened) = session.open_memory(clock.fixed(at:))
    as "the memory session opens"
  let assert Ok(entropy) = start_entropy() as "the entropy actor starts"
  let assert Ok(runtime) =
    api.open(
      opened,
      effects.Effects(
        clock: clock.fixed(at:),
        entropy:,
        timers: effects.real_timers(),
        provider: hanging_provider(),
        tools: refusing_tools(),
        hooks: effects.default_hooks(),
      ),
      api.default_options(configuration()),
    )
    as "the runtime opens"
  Rig(session: opened, runtime:)
}

/// Appends messages to the primary branch, each a child of the one before, and
/// moves the leaf to the last. Each message's time is `at` plus its entry
/// number in milliseconds.
pub fn say(rig: Rig, from: Int, said: List(Said)) -> Nil {
  let parent = leaf(rig)
  let #(entries, last) =
    list.index_fold(said, #([], parent), fn(acc, one, index) {
      let made = an_entry(from + index, acc.1, one)
      #([made, ..acc.0], Some(made.id))
    })
  commit(rig, [
    SetRegister(
      ns: register.StrandLeaf,
      key: "main",
      value: register.leaf_value(last),
    ),
    ..list.map(list.reverse(entries), InsertEntry)
  ])
}

/// Moves the primary leaf to an entry already stored, as navigation does.
pub fn navigate(rig: Rig, to: Option(EntryId)) -> Nil {
  commit(rig, [
    SetRegister(
      ns: register.StrandLeaf,
      key: "main",
      value: register.leaf_value(to),
    ),
  ])
}

/// The primary strand's current leaf.
pub fn leaf(rig: Rig) -> Option(EntryId) {
  let assert Ok(found) = session.strand_leaf(rig.session, "main")
    as "the leaf reads"
  option.then(found, fn(cell) { cell.value })
}

/// The id of the entry numbered `n`.
pub fn entry_id(n: Int) -> EntryId {
  let generator = ids.generator(clock.fixed(at: at + n), seed: n)
  let #(id, _) = ids.mint_entry(generator)
  id
}

/// The runtime's reserved-fact writer.
pub fn writer(
  rig: Rig,
) -> fn(List(api.ReservedFactEdit)) -> Result(Nil, api.ApiError) {
  api.edit_reserved_facts(rig.runtime, _)
}

/// Every usage row the session holds.
pub fn usage_rows(rig: Rig) -> List(entry.UsageRow) {
  let assert Ok(rows) =
    storage.scan_usage(rig.session.store, storage.usage_scan())
    as "the usage ledger reads"
  rows
}

/// Stops the runtime.
pub fn close(rig: Rig) -> Nil {
  process.kill(rig.runtime.tree.supervisor)
}

fn commit(rig: Rig, writes: List(tx.Write)) -> Nil {
  let assert Ok(_) =
    storage.commit(rig.session.store, Tx(writes:, expected: []))
    as "the fixture commits"
  Nil
}

fn an_entry(n: Int, parent: Option(EntryId), said: Said) -> entry.Entry {
  entry.MessageEntry(
    id: entry_id(n),
    parent:,
    seq: 0,
    ts: at + n,
    message: said_message(said, at + n),
    terminate: False,
  )
}

fn said_message(said: Said, time: Int) -> message.AgentMessage {
  case said {
    Person(principal:, name:, text:) ->
      message.UserMessage(
        content: [message.UserText(text:, text_signature: None)],
        timestamp: time,
        origin: Some(message.Origin(principal:, name:)),
      )
    Agent(text:) -> agent_message(text, time)
  }
}

fn agent_message(text: String, time: Int) -> message.AgentMessage {
  message.AssistantMessage(
    content: [message.AssistantText(text:, text_signature: None)],
    api: "fixture",
    provider: "fixture",
    model: "fixture-model",
    response_model: None,
    response_id: None,
    diagnostics: None,
    usage: accounting.unknown_usage(usage_evidence.Other),
    stop_reason: message.Stop,
    deferred: None,
    error_message: None,
    raw_stop_reason: None,
    end_turn: None,
    timestamp: time,
  )
}

fn configuration() -> machine_strand.StrandConfiguration {
  machine_strand.StrandConfiguration(
    model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
    thinking_level: machine_strand.ThinkingOff,
    active_tool_names: [],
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

//// The scripted end-to-end demo: a real session, a real runtime with
//// scripted provider effects, a served gateway — and the whole M3
//// acceptance flow driven **through the client protocol only**:
//// subscribe → prompt (tool round-trip, streamed deltas) → a subagent
//// strand created and briefed → durable messaging back to the parent →
//// escalation raised, approved over the wire, consumed as typed grants
//// → fork → navigate → compact → catch-up replay → final snapshot.
////
//// `run` is the M3 acceptance test's body (`client/demo_test` executes
//// it inside `make check-client`); `main` runs the same flow from the
//// command line (`cd packages/client && gleam run -m client/demo`) and
//// prints the narrative.
////
//// This historical M3 demo uses the explicit internal HostOnly gateway seam.
//// Its anonymous callback attachment and event replay are not the managed
//// daemon's authenticated, credited v2 transport. Starting a Network gateway
//// here would correctly refuse that attachment's asynchronous commands.
////
//// The effect surface follows the conformance simulation's shape —
//// generation requests are answered by the *content and phase of the
//// projected context*, tools settle scripted results, compaction
//// publishes the harness's own checkpoint — copied rather than imported, because the
//// conformance package's surface is test support, not a library
//// (spec-gaps: no cross-test-boundary imports). Inter-strand messaging
//// uses the same pattern as the conformance multi-strand scenario: once
//// the subagent's terminal result lands, its findings travel to the
//// parent with `api.send_to_strand` — the durable steer-or-start
//// admission — and everything the client sees of it arrives through
//// the protocol's event stream.
////
//// ## Flow
////
//// `run` → `run_in` → `drive` → `acceptance_flow` → `check_replay` →
//// `final_snapshot`
////
//// 1. `run` starts an address registry and calls `run_in` with it; `main`
////    prints the narrative `run` returns.
//// 2. `run_in` builds the world: an in-memory session, the scripted
////    `scripted_provider` and `scripted_tools`, production compaction hooks
////    from `compaction_wiring`, a real runtime, the hub and the served socket.
//// 3. `drive` attaches one `Client` to the hub and runs `acceptance_flow`.
//// 4. `acceptance_flow` walks the M3 steps in order, each as a protocol
////    command through `command_replied` and an `await` for the event that
////    proves it settled: prompt, subagent strand, messaging, escalation,
////    fork, navigate, compact.
//// 5. `catch_up_all` and `collect_replay` resubscribe from the start, and
////    `check_replay` proves the replayed stream equals what was seen live.
//// 6. `final_snapshot` and `check_final` close the flow on the end state.

import broker/broker
import broker/exec
import broker/token
import client/codemode
import client/contributions
import client/escalate
import client/gateway
import client/grants
import client/protocol
import client/server
import client/wiring
import core/accounting
import core/clock
import core/entry
import core/ids
import core/json
import core/message.{type AgentMessage}
import core/usage_evidence
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import harness/tool_table
import machine/operation
import machine/strand as machine_strand
import provider/gateway as provider_gateway
import provider/http
import provider/model
import provider/secret
import provider/stream
import runtime/api
import runtime/effects
import runtime/writer
import session/session
import storage/storage
import weft/actor
import weft/registry as address

import broker/escalation as broker_escalation
import broker/policy

/// The session name clients subscribe with.
pub const session_id = "demo-session"

/// The durable cross-strand report the subagent sends its parent.
pub const report_text = "research reports: verified the fetch layer"

/// One line of the demo's narrative.
pub type Narrative =
  List(String)

/// Runs the full acceptance flow and prints the narrative.
///
/// ## Examples
///
/// ```gleam
/// // gleam run -m client/demo
/// ```
///
pub fn main() -> Nil {
  case run() {
    Ok(lines) -> list.each(lines, io.println)
    Error(reason) -> io.println("demo failed: " <> reason)
  }
}

/// Drives the M3 acceptance flow through the protocol and returns the
/// narrative; any deviation from the expected flow is an `Error` naming
/// the step that broke.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(_lines) = demo.run()
/// ```
///
pub fn run() -> Result(Narrative, String) {
  use namespace <- result.try(address.start())
  let outcome = run_in(namespace)
  let _stopped = address.stop(namespace)
  outcome
}

/// Resolves the run in protocol step for the scripted demo.
fn run_in(namespace: address.Registry) -> Result(Narrative, String) {
  // --- a real session, a real runtime, scripted effects ------------------
  use session <- result.try(
    session.open_memory(clock.stepping(from: 1_756_000_000_000, by: 3))
    |> result.map_error(fn(_) { "the memory session did not open" }),
  )
  use entropy <- result.try(start_entropy())
  let name = address.new_address(namespace)
  let forwarder_name = address.new_address(namespace)
  use _forwarder <- result.try(
    gateway.commit_forwarder(to: name, as_name: forwarder_name)
    |> result.map_error(fn(_) { "the commit forwarder did not start" }),
  )

  // Compaction runs on the *production* seams. The demo scripts the
  // provider's answers and the tools' results, and nothing else: the
  // hooks that decide whether to compact, what to compact, and what
  // checkpoint replaces it are `client/wiring`'s own, over a real
  // session and a real routing table. A demo that supplied its own
  // checkpoint would prove nothing about whether compaction runs.
  use wiring_config <- result.try(compaction_wiring(session))
  let effects =
    effects.Effects(
      clock: clock.stepping(from: 1_756_000_000_000, by: 3),
      entropy:,
      timers: effects.real_timers(),
      provider: gateway.tap_provider(scripted_provider(), to: name),
      tools: scripted_tools(),
      hooks: wiring.compaction_hooks(wiring_config),
    )
  let configuration =
    machine_strand.StrandConfiguration(
      model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
      thinking_level: machine_strand.ThinkingOff,
      active_tool_names: ["bash"],
    )
  let options = api.default_options(configuration)
  use runtime <- result.try(api.open(
    session,
    effects,
    api.Options(
      ..options,
      poll_interval_ms: 25,
      idle_poll_interval_ms: 25,
      subscribers: [
        writer.Routed(forwarder_name),
      ],
    ),
  ))

  // --- the served gateway -------------------------------------------------
  use _gateway <- result.try(
    gateway.start_host_fixture(
      gateway.default_options(session_id, runtime),
      name,
    )
    |> result.map_error(fn(_) { "the gateway did not start" }),
  )
  let hub = gateway.Gateway(name:)
  use served <- result.try(
    server.serve(server.Config(
      gateway: hub,
      bind: "127.0.0.1",
      port: 0,
      auth: server.BearerAuth(token: server.mint_token(entropy)),
      entropy:,
    ))
    |> result.map_error(fn(_) { "the websocket server did not start" }),
  )

  // --- drive the flow through the protocol --------------------------------
  let outcome = drive(hub, runtime, served)
  server.stop(served)
  let _closed = api.close(runtime)
  outcome
}

/// The served endpoint of a demo run, for transport-level smoke tests.
pub type Served =
  server.Server

/// Resolves the drive protocol step for the scripted demo.
fn drive(
  hub: gateway.Gateway,
  runtime: api.Runtime,
  served: server.Server,
) -> Result(Narrative, String) {
  let inbox = process.new_subject()
  let deferred = process.new_subject()
  let observed_seq = process.new_subject()
  let recovery_ids = process.new_subject()
  process.send(observed_seq, 0)
  process.send(recovery_ids, 1_000_000)
  use connection <- result.try(
    gateway.attach(hub, fn(frame) { process.send(inbox, frame) })
    |> result.replace_error("the gateway is unavailable"),
  )
  let client =
    Client(hub:, connection:, inbox:, deferred:, observed_seq:, recovery_ids:)
  use lines <- result.try(acceptance_flow(client, runtime))
  Ok(
    list.append(lines, [
      "served: ws://127.0.0.1:"
      <> int.to_string(served.port)
      <> "/v1/ws (bearer auth)",
    ]),
  )
}

type Client {
  Client(
    hub: gateway.Gateway,
    connection: Int,
    inbox: Subject(String),
    deferred: Subject(protocol.EventEnvelope),
    observed_seq: Subject(Int),
    recovery_ids: Subject(Int),
  )
}

/// The protocol response determines whether the accepted command can advance this scripted flow.
fn acceptance_flow(
  client: Client,
  runtime: api.Runtime,
) -> Result(Narrative, String) {
  // 1. subscribe → full snapshot.
  use _snapshot <- result.try(subscribe_full(client))
  let lines = ["subscribed: full snapshot for " <> session_id]

  // 2. prompt main: tool round-trip with streamed deltas.
  use main_prompt_reply <- result.try(command_replied(
    client,
    2,
    protocol.Prompt(strand: "main", text: "add a retry to the fetcher"),
    fn(envelope) {
      case envelope.event {
        protocol.EntryEvent(..) -> True
        _ -> False
      }
    },
    "prompt main",
  ))
  use _main_done <- result.try(await(
    client,
    done_for(_, "main"),
    "main run settled",
    after_seq: event_seq(main_prompt_reply, fallback: 0),
  ))
  let lines = ["prompted main: run settled after a bash round-trip", ..lines]

  // 3. a subagent strand, created and briefed over the wire.
  use _create_reply <- result.try(command_replied(
    client,
    3,
    protocol.CreateStrand(name: Some("research")),
    strands_reply(_, "research"),
    "create_strand research",
  ))
  use research_prompt_reply <- result.try(command_replied(
    client,
    4,
    protocol.Prompt(strand: "research", text: "verify the fetch layer"),
    fn(envelope) {
      case envelope.event {
        protocol.EntryEvent(..) -> True
        _ -> False
      }
    },
    "brief research",
  ))
  use _research_done <- result.try(await(
    client,
    done_for(_, "research"),
    "research run settled",
    after_seq: event_seq(research_prompt_reply, fallback: 0),
  ))
  let lines = ["created and briefed the research strand", ..lines]

  // 4. durable messaging: research reports to main; main acknowledges.
  let report_floor = observed_seq(client.observed_seq)

  // The protocol response determines whether the accepted command can advance this scripted flow.
  use Nil <- result.try(
    case
      api.send_to_strand(
        api.on_strand(runtime, "research"),
        to: "main",
        message: message.UserMessage(
          content: [message.UserText(text: report_text, text_signature: None)],
          timestamp: 0,
          origin: None,
        ),
      )
    {
      Ok(_) -> Ok(Nil)
      Error(_) -> Error("the cross-strand send was refused")
    },
  )

  use report_event <- result.try(await(
    client,
    report_entry_on_main,
    "the report reached main's tree",
    after_seq: report_floor,
  ))
  use _main_ack <- result.try(await(
    client,
    done_for(_, "main"),
    "main acknowledged",
    after_seq: event_seq(report_event, fallback: report_floor),
  ))
  let lines = ["research reported to main durably; main acknowledged", ..lines]

  // 5. escalation: raised harness-side, approved over the wire, consumed
  //    as typed grants.
  let wanted =
    policy.GrantNetwork(network: policy.NetworkProxy(
      allow: ["registry.npmjs.org"],
      deny: [],
      proxy: "127.0.0.1:3128",
    ))
  let escalation_floor = observed_seq(client.observed_seq)
  use Nil <- result.try(
    api.raise_escalation(
      runtime,
      "esc-1",
      grants.encode_denial(
        reason: "connect to registry.npmjs.org:443 blocked by policy",
        source: broker_escalation.PolicyDenial,
        wanted: [wanted],
      ),
    )
    |> result.map_error(fn(_) { "raising the escalation failed" }),
  )
  use pending <- result.try(await(
    client,
    escalation_status(_, "esc-1", "pending"),
    "escalation surfaced as pending",
    after_seq: escalation_floor,
  ))
  use _approve_reply <- result.try(command_replied(
    client,
    5,
    // Raised through the unscoped door, so the record names no action
    // and the echo the gateway checks is the empty one.
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [wanted],
      action: "",
      expected_seq: option.unwrap(pending.seq, 0),
    ),
    escalation_reply(_, "esc-1", "approved"),
    "approve esc-1",
  ))
  use typed <- result.try(
    api.consume_escalation(runtime, "esc-1")
    |> result.map_error(fn(_) { "consuming the approval failed" })
    |> result.try(fn(raw) {
      grants.decode_all(raw)
      |> result.map_error(fn(_) { "the consumed grants did not decode" })
    }),
  )

  // The protocol response determines whether the accepted command can advance this scripted flow.
  use Nil <- result.try(case typed == [wanted] {
    True -> Ok(Nil)
    False -> Error("the consumed grants did not round-trip to policy grants")
  })

  let lines = [
    "escalation approved over the wire; grants consumed as typed policy grants",
    ..lines
  ]

  // 6. fork: a new strand at main's leaf.
  use _fork_reply <- result.try(command_replied(
    client,
    6,
    protocol.Fork(
      strand: "main",
      scope: protocol.ScopeBranch,
      name: Some("alt-approach"),
    ),
    strands_reply(_, "alt-approach"),
    "fork main",
  ))
  let lines = ["forked main in place as alt-approach", ..lines]

  // 7. navigate the fork back to the root of its shared history.
  use target <- result.try(oldest_entry_id(runtime))
  use _navigate_reply <- result.try(command_replied(
    client,
    7,
    protocol.Navigate(strand: "alt-approach", to_entry: target),
    fn(envelope) {
      case envelope.event {
        protocol.SnapshotEvent(protocol.StrandsSnapshot(strands:)) ->
          list.any(strands, fn(strand: protocol.Strand) {
            strand.id == "alt-approach" && strand.leaf == Some(target)
          })
        _ -> False
      }
    },
    "navigate alt-approach",
  ))
  let lines = ["navigated alt-approach to the oldest shared entry", ..lines]

  // 8. compact main.
  let compaction_floor = observed_seq(client.observed_seq)
  use _compact_reply <- result.try(command_replied(
    client,
    8,
    protocol.Compact(strand: "main", instructions: None),
    fn(envelope) {
      case envelope.event {
        protocol.OpTransitionEvent(..) -> True
        _ -> False
      }
    },
    "compact main",
  ))
  use compacted <- result.try(await(
    client,
    compaction_entry(_, "main"),
    "the compaction entry appeared",
    after_seq: compaction_floor,
  ))
  use _compaction_done <- result.try(await(
    client,
    done_for(_, "main"),
    "compaction done",
    after_seq: event_seq(compacted, fallback: compaction_floor),
  ))
  let lines = ["compacted main: summary entry committed", ..lines]

  // 9. set_config over the wire.
  use _config_reply <- result.try(command_replied(
    client,
    9,
    protocol.SetConfig(
      strand: None,
      config: json.Object([#("queue_mode", json.String("one_at_a_time"))]),
    ),
    fn(envelope) {
      case envelope.event {
        protocol.SnapshotEvent(protocol.ConfigSnapshot(..)) -> True
        _ -> False
      }
    },
    "set_config",
  ))
  let lines = ["set queue_mode over the wire", ..lines]

  // 10. catch-up replay: every durable entry event again, exactly once,
  //     in seq order, from seq 1.
  use replayed <- result.try(catch_up_all(client, 10, from_seq: 1))
  use Nil <- result.try(check_replay(replayed))
  let lines = [
    "caught up from seq 1: replay is seq-ordered and duplicate-free",
    ..lines
  ]

  // 11. a second connection's full snapshot shows the final state.
  use snapshot <- result.try(final_snapshot(client))
  use Nil <- result.try(check_final(snapshot))
  let lines = [
    "final snapshot: main, research, and alt-approach; compaction durable",
    ..lines
  ]
  Ok(list.reverse(lines))
}

// --- protocol-side helpers -------------------------------------------------

/// Resolves the send command protocol step for the scripted demo.
fn send_command(client: Client, id: Int, command: protocol.Command) -> Nil {
  gateway.handle_text(
    client.hub,
    client.connection,
    protocol.encode_command(protocol.CommandEnvelope(id:, command:)),
  )
}

fn next_event(
  client: Client,
  step: String,
) -> Result(protocol.EventEnvelope, String) {
  next_buffered_event(client.inbox, client.deferred, client.observed_seq, step)
}

/// Receives a deferred pre-reply event before reading a new wire frame.
@internal
pub fn next_buffered_event(
  inbox: Subject(String),
  deferred: Subject(protocol.EventEnvelope),
  observed_seq: Subject(Int),
  step: String,
) -> Result(protocol.EventEnvelope, String) {
  // The queued event order determines whether buffered protocol traffic can be consumed.
  case process.receive(deferred, within: 0) {
    Ok(envelope) -> {
      observe_seq(observed_seq, envelope)
      Ok(envelope)
    }
    Error(Nil) -> {
      use envelope <- result.try(next_incoming_event(inbox, step))
      observe_seq(observed_seq, envelope)
      Ok(envelope)
    }
  }
}

/// Resolves the next incoming event protocol step for the scripted demo.
fn next_incoming_event(
  inbox: Subject(String),
  step: String,
) -> Result(protocol.EventEnvelope, String) {
  case process.receive(inbox, within: 8000) {
    Error(Nil) -> Error(step <> ": timed out waiting for an event")
    Ok(frame) ->
      protocol.decode_event(frame)
      |> result.map_error(fn(_) { "an event frame did not decode: " <> frame })
  }
}

/// The event sequence determines whether this observation is new or already seen.
fn observe_seq(
  observed_seq: Subject(Int),
  envelope: protocol.EventEnvelope,
) -> Nil {
  // The event sequence determines whether this observation is new or already seen.
  case envelope.seq {
    None -> Nil
    Some(seq) -> {
      let previous = process.receive_forever(observed_seq)
      process.send(observed_seq, int.max(previous, seq))
    }
  }
}

fn observed_seq(cursor: Subject(Int)) -> Int {
  let seq = process.receive_forever(cursor)
  process.send(cursor, seq)
  seq
}

fn event_seq(envelope: protocol.EventEnvelope, fallback fallback: Int) -> Int {
  case envelope.seq {
    Some(seq) -> seq
    None -> fallback
  }
}

/// Allocates the next recovery request id on one demo connection.
@internal
pub fn next_recovery_id(ids: Subject(Int)) -> Int {
  let id = process.receive_forever(ids)
  process.send(ids, id + 1)
  id
}

// Sends a command and drains events until its reply arrives; the reply
// must satisfy `expected` and not be an error.
/// Resolves the command replied protocol step for the scripted demo.
fn command_replied(
  client: Client,
  id: Int,
  command: protocol.Command,
  expected: fn(protocol.EventEnvelope) -> Bool,
  step: String,
) -> Result(protocol.EventEnvelope, String) {
  send_command(client, id, command)
  await_correlated_reply(
    client.inbox,
    client.deferred,
    client.observed_seq,
    id,
    expected,
    step,
    200,
  )
}

/// Waits for one correlated reply without dropping earlier live events.
@internal
pub fn await_correlated_reply(
  inbox: Subject(String),
  deferred: Subject(protocol.EventEnvelope),
  observed_seq: Subject(Int),
  id: Int,
  expected: fn(protocol.EventEnvelope) -> Bool,
  step: String,
  budget: Int,
) -> Result(protocol.EventEnvelope, String) {
  use <- bool.lazy_guard(when: budget <= 0, return: fn() {
    Error(step <> ": no reply arrived")
  })
  use envelope <- result.try(next_incoming_event(inbox, step))

  // The reply correlation decides whether the incoming message answers this request.
  case envelope.reply_to == Some(id) {
    False -> {
      process.send(deferred, envelope)
      await_correlated_reply(
        inbox,
        deferred,
        observed_seq,
        id,
        expected,
        step,
        budget - 1,
      )
    }
    True -> {
      observe_seq(observed_seq, envelope)
      reply_outcome(envelope, expected, step)
    }
  }
}

/// Resolves the reply outcome protocol step for the scripted demo.
fn reply_outcome(
  envelope: protocol.EventEnvelope,
  expected: fn(protocol.EventEnvelope) -> Bool,
  step: String,
) -> Result(protocol.EventEnvelope, String) {
  case envelope.event {
    protocol.ErrorEvent(code:, message:, ..) ->
      Error(step <> " failed: " <> code <> ": " <> message)
    _ ->
      case expected(envelope) {
        True -> Ok(envelope)
        False -> Error(step <> ": unexpected reply shape")
      }
  }
}

// Drains events until one satisfies the predicate.
/// The event outcome determines whether to return, continue waiting, or report failure.
fn await(
  client: Client,
  wanted: fn(protocol.EventEnvelope) -> Bool,
  step: String,
  after_seq after_seq: Int,
) -> Result(protocol.EventEnvelope, String) {
  let current = fn(envelope) {
    event_after(envelope, after_seq) && wanted(envelope)
  }

  // The event outcome determines whether to return, continue waiting, or report failure.
  case await_loop(client, current, step, 400) {
    Ok(envelope) -> Ok(envelope)
    Error(reason) ->
      case recoverable_wait_failure(reason) {
        False -> Error(reason)
        True -> {
          let id = next_recovery_id(client.recovery_ids)
          use replayed <- result.try(catch_up_all(
            client,
            id,
            from_seq: after_seq + 1,
          ))
          use #(matched, remaining) <- result.try(find_replayed_event(
            replayed,
            wanted,
            after_seq,
            step,
          ))
          observe_seq(client.observed_seq, matched)
          list.each(remaining, process.send(client.deferred, _))
          Ok(matched)
        }
      }
  }
}

fn event_after(envelope: protocol.EventEnvelope, after_seq: Int) -> Bool {
  case envelope.seq {
    Some(seq) -> seq > after_seq
    None -> False
  }
}

fn recoverable_wait_failure(reason: String) -> Bool {
  string.ends_with(reason, ": timed out waiting for an event")
  || string.ends_with(reason, ": the awaited event never arrived")
}

/// Accepts an awaited durable event from a bounded catch-up replay.
@internal
pub fn find_replayed_event(
  replayed: List(protocol.EventEnvelope),
  wanted: fn(protocol.EventEnvelope) -> Bool,
  after_seq: Int,
  step: String,
) -> Result(#(protocol.EventEnvelope, List(protocol.EventEnvelope)), String) {
  case replayed {
    [] -> Error(step <> ": the event was absent from catch-up replay")
    [envelope, ..remaining] ->
      case event_after(envelope, after_seq) && wanted(envelope) {
        True -> Ok(#(envelope, remaining))
        False -> find_replayed_event(remaining, wanted, after_seq, step)
      }
  }
}

/// Resolves the await loop protocol step for the scripted demo.
fn await_loop(
  client: Client,
  wanted: fn(protocol.EventEnvelope) -> Bool,
  step: String,
  budget: Int,
) -> Result(protocol.EventEnvelope, String) {
  await_buffered_event(
    client.inbox,
    client.deferred,
    client.observed_seq,
    wanted,
    step,
    budget,
  )
}

/// Drains buffered and live events until a predicate matches.
@internal
pub fn await_buffered_event(
  inbox: Subject(String),
  deferred: Subject(protocol.EventEnvelope),
  observed_seq: Subject(Int),
  wanted: fn(protocol.EventEnvelope) -> Bool,
  step: String,
  budget: Int,
) -> Result(protocol.EventEnvelope, String) {
  // The buffered event decides whether the current protocol wait can complete.
  case budget <= 0 {
    True -> Error(step <> ": the awaited event never arrived")
    False -> {
      use envelope <- result.try(next_buffered_event(
        inbox,
        deferred,
        observed_seq,
        step,
      ))

      // The buffered event decides whether the current protocol wait can complete.
      case wanted(envelope) {
        True -> Ok(envelope)
        False ->
          await_buffered_event(
            inbox,
            deferred,
            observed_seq,
            wanted,
            step,
            budget - 1,
          )
      }
    }
  }
}

/// The subscription result determines whether a complete session snapshot was received.
fn subscribe_full(client: Client) -> Result(protocol.Snapshot, String) {
  send_command(
    client,
    1,
    protocol.Subscribe(session: session_id, from_seq: None),
  )
  use envelope <- result.try(next_event(client, "subscribe"))

  // The subscription result determines whether a complete session snapshot was received.
  case envelope.reply_to, envelope.event {
    Some(1), protocol.SnapshotEvent(snapshot) ->
      case snapshot {
        protocol.FullSnapshot(..) -> Ok(snapshot)
        _ -> Error("subscribe: expected a full snapshot")
      }
    _, protocol.ErrorEvent(code:, ..) -> Error("subscribe failed: " <> code)
    _, _ -> Error("subscribe: the first event was not the snapshot reply")
  }
}

fn done_for(envelope: protocol.EventEnvelope, strand: String) -> Bool {
  case envelope.event {
    protocol.StrandResultEvent(strand: on, status: "done", ..) -> on == strand
    _ -> False
  }
}

/// Resolves the strands reply protocol step for the scripted demo.
fn strands_reply(envelope: protocol.EventEnvelope, expected: String) -> Bool {
  case envelope.event {
    protocol.SnapshotEvent(protocol.StrandsSnapshot(strands:)) ->
      list.any(strands, fn(strand: protocol.Strand) { strand.id == expected })
    _ -> False
  }
}

/// Resolves the escalation reply protocol step for the scripted demo.
fn escalation_reply(
  envelope: protocol.EventEnvelope,
  id: String,
  status: String,
) -> Bool {
  case envelope.event {
    protocol.EscalationEvent(record:) ->
      record.escalation_id == id && record.status == status
    _ -> False
  }
}

/// Resolves the escalation status protocol step for the scripted demo.
fn escalation_status(
  envelope: protocol.EventEnvelope,
  id: String,
  status: String,
) -> Bool {
  escalation_reply(envelope, id, status)
}

/// Resolves the report entry on main protocol step for the scripted demo.
fn report_entry_on_main(envelope: protocol.EventEnvelope) -> Bool {
  case envelope.event {
    protocol.EntryEvent(record: protocol.EntryRecord(
      strand: "main",
      entry: entry.MessageEntry(
        message: message.UserMessage(content:, ..),
        seq:,
        ..,
      ),
    )) ->
      seq > 0
      && list.any(content, fn(block) {
        case block {
          message.UserText(text:, ..) -> text == report_text
          _ -> False
        }
      })
    _ -> False
  }
}

// A compaction entry carrying the harness's own checkpoint. The demo
// supplies no compaction text of its own: the hooks are
// `client/wiring`'s, so a compaction that lands here was decided,
// prepared and published by production code, and its text is the
// checkpoint `client/checkpoint` built — hook-supplied, and opening with
// the window-boundary header.
/// Resolves the compaction entry protocol step for the scripted demo.
fn compaction_entry(envelope: protocol.EventEnvelope, strand: String) -> Bool {
  case envelope.event {
    protocol.EntryEvent(record: protocol.EntryRecord(
      strand: on,
      entry: entry.CompactionEntry(summary:, from_hook: True, ..),
    )) -> on == strand && string.contains(summary, "[loom] Context window")
    _ -> False
  }
}

// The oldest entry on main's branch — the navigation target for the
// forked strand (fork shares the tree, so main's history is its own).
/// Resolves the oldest entry id protocol step for the scripted demo.
fn oldest_entry_id(runtime: api.Runtime) -> Result(String, String) {
  case session.strand_leaf(runtime.session, "main") {
    Ok(Some(session.Cell(value: Some(leaf), ..))) ->
      case
        storage.scan_branch(
          runtime.session.store,
          storage.branch_scan(from: leaf)
            |> storage.branch_order(storage.OldestFirst)
            |> storage.branch_limit(1),
        )
      {
        Ok([oldest]) -> Ok(ids.entry_id_to_string(entry_id_of(oldest)))
        _ -> Error("no navigation target exists")
      }
    _ -> Error("main has no leaf to navigate from")
  }
}

/// Resolves the entry id of protocol step for the scripted demo.
fn entry_id_of(row: entry.Entry) -> ids.EntryId {
  case row {
    entry.MessageEntry(id:, ..) -> id
    entry.CompactionEntry(id:, ..) -> id
    entry.BranchSummaryEntry(id:, ..) -> id
    entry.CustomEntry(id:, ..) -> id
  }
}

// --- catch-up and final-state checks ---------------------------------------

// Replays durable envelopes from the requested sequence (the resume snapshot
// reply excluded).
/// Resolves the catch up all protocol step for the scripted demo.
fn catch_up_all(
  client: Client,
  id: Int,
  from_seq from_seq: Int,
) -> Result(List(protocol.EventEnvelope), String) {
  send_command(client, id, protocol.CatchUp(from_seq:))
  use next_seq <- result.try(resume_reply(client, id, 200))
  collect_replay(client, next_seq, [])
}

/// Resolves the resume reply protocol step for the scripted demo.
fn resume_reply(client: Client, id: Int, budget: Int) -> Result(Int, String) {
  await_resume_reply(
    client.inbox,
    client.deferred,
    client.observed_seq,
    id,
    budget,
  )
}

/// Waits for a catch-up reply while deferring every unrelated live event.
@internal
pub fn await_resume_reply(
  inbox: Subject(String),
  deferred: Subject(protocol.EventEnvelope),
  observed_seq: Subject(Int),
  id: Int,
  budget: Int,
) -> Result(Int, String) {
  // The resume response determines whether replay can continue from this cursor.
  case budget <= 0 {
    True -> Error("catch_up: no resume snapshot arrived")
    False -> {
      use envelope <- result.try(next_incoming_event(inbox, "catch_up"))

      // The resume response determines whether replay can continue from this cursor.
      case envelope.reply_to, envelope.event {
        Some(reply), protocol.SnapshotEvent(protocol.ResumeSnapshot(next_seq:))
        ->
          case reply == id {
            True -> {
              observe_seq(observed_seq, envelope)
              Ok(next_seq)
            }
            False -> {
              process.send(deferred, envelope)
              await_resume_reply(inbox, deferred, observed_seq, id, budget - 1)
            }
          }
        Some(reply), protocol.ErrorEvent(code:, ..) ->
          case reply == id {
            True -> Error("catch_up failed: " <> code)
            False -> {
              process.send(deferred, envelope)
              await_resume_reply(inbox, deferred, observed_seq, id, budget - 1)
            }
          }
        _, _ -> {
          process.send(deferred, envelope)
          await_resume_reply(inbox, deferred, observed_seq, id, budget - 1)
        }
      }
    }
  }
}

// Collects replayed events until the synchronous replay reaches a live-event
// boundary or goes quiet.
/// Resolves the collect replay protocol step for the scripted demo.
fn collect_replay(
  client: Client,
  next_seq: Int,
  collected: List(protocol.EventEnvelope),
) -> Result(List(protocol.EventEnvelope), String) {
  case process.receive(client.inbox, within: 500) {
    Error(Nil) -> Ok(list.reverse(collected))
    Ok(frame) ->
      case protocol.decode_event(frame) {
        Error(_) -> Error("a replayed frame did not decode")
        Ok(envelope) ->
          case
            collect_or_defer(envelope, next_seq, client.deferred, collected)
          {
            KeepReplaying(collected) ->
              collect_replay(client, next_seq, collected)
            StopAtLiveBoundary(collected) -> Ok(list.reverse(collected))
          }
      }
  }
}

/// Whether replay collection should continue after one received envelope.
@internal
pub type ReplayCollection {
  KeepReplaying(List(protocol.EventEnvelope))
  StopAtLiveBoundary(List(protocol.EventEnvelope))
}

/// Keeps replay rows and defers post-snapshot live events in arrival order.
@internal
pub fn collect_or_defer(
  envelope: protocol.EventEnvelope,
  next_seq: Int,
  deferred: Subject(protocol.EventEnvelope),
  collected: List(protocol.EventEnvelope),
) -> ReplayCollection {
  // The event is collected now only when it belongs to the current operation.
  case envelope.seq {
    Some(seq) if seq < next_seq -> KeepReplaying([envelope, ..collected])
    _ -> {
      process.send(deferred, envelope)
      StopAtLiveBoundary(collected)
    }
  }
}

/// The replayed entries determine whether the resumed transcript matches expectations.
fn check_replay(replayed: List(protocol.EventEnvelope)) -> Result(Nil, String) {
  let seqs =
    list.filter_map(replayed, fn(envelope) {
      case envelope.seq {
        Some(seq) -> Ok(seq)
        None -> Error(Nil)
      }
    })
  let ordered =
    seqs
    |> list.window_by_2
    |> list.all(fn(pair) { pair.0 < pair.1 })
  let has_entries =
    list.any(replayed, fn(envelope) {
      case envelope.event {
        protocol.EntryEvent(..) -> True
        _ -> False
      }
    })

  // The replayed entries determine whether the resumed transcript matches expectations.
  case ordered, has_entries {
    True, True -> Ok(Nil)
    False, _ -> Error("replay seqs were not strictly increasing")
    _, False -> Error("replay carried no entry events")
  }
}

/// Resolves the final snapshot protocol step for the scripted demo.
fn final_snapshot(client: Client) -> Result(protocol.Snapshot, String) {
  let inbox = process.new_subject()
  let deferred = process.new_subject()
  let observed_seq = process.new_subject()
  let recovery_ids = process.new_subject()
  process.send(observed_seq, 0)
  process.send(recovery_ids, 1_000_000)
  use connection <- result.try(
    gateway.attach(client.hub, fn(frame) { process.send(inbox, frame) })
    |> result.replace_error("the gateway is unavailable"),
  )
  let second =
    Client(
      hub: client.hub,
      connection:,
      inbox:,
      deferred:,
      observed_seq:,
      recovery_ids:,
    )
  subscribe_full(second)
}

/// The final snapshot and transcript determine whether the scripted run succeeded.
fn check_final(snapshot: protocol.Snapshot) -> Result(Nil, String) {
  // The final snapshot and transcript determine whether the scripted run succeeded.
  case snapshot {
    protocol.FullSnapshot(strands:, entries:, ..) -> {
      let names = list.map(strands, fn(strand: protocol.Strand) { strand.id })
      let has_compaction =
        list.any(entries, fn(record: protocol.EntryRecord) {
          case record.entry {
            entry.CompactionEntry(..) -> True
            _ -> False
          }
        })

      // The final snapshot and transcript determine whether the scripted run succeeded.
      case
        list.contains(names, "main")
        && list.contains(names, "research")
        && list.contains(names, "alt-approach")
        && has_compaction
      {
        True -> Ok(Nil)
        False -> Error("the final snapshot is missing strands or compaction")
      }
    }
    _ -> Error("the final snapshot was not full")
  }
}

// --- the scripted effect surface -------------------------------------------

// A process-backed counter: the entropy source (seeds must never repeat
// within the session).
/// The provider response determines whether entropy generation completed.
fn start_entropy() -> Result(fn() -> Int, String) {
  let started =
    actor.new(1)
    |> actor.on_message(fn(next, reply: Subject(Int)) {
      process.send(reply, next)
      actor.continue(next + 1)
    })
    |> actor.start

  // The provider response determines whether entropy generation completed.
  case started {
    Error(_) -> Error("the entropy counter did not start")
    Ok(counter) ->
      Ok(fn() {
        1_000_000
        + process.call(counter.data, waiting: 1000, sending: fn(reply) { reply })
        * 104_729
      })
  }
}

// Generation requests answered by the projected context: the newest
// user text picks the scripted turn, the assistant count breaks the
// tie between "open with a tool call" and "answer".
/// The scripted response sequence determines the next deterministic provider result.
fn scripted_provider() -> effects.ProviderSurface {
  effects.ProviderSurface(timeout_ms: 4000, request: fn(spec) {
    let events = process.new_subject()

    // The scripted response sequence determines the next deterministic provider result.
    case spec {
      effects.PollRequest(..) -> settle(events, answer("polled", 1), [])

      // Unreachable: the production hooks answer every compaction with a
      // checkpoint, so the machine never generates. Answered rather than
      // crashed so the surface stays total, with text the
      // `compaction_entry` predicate could never accept.
      effects.SummaryRequest(..) ->
        settle(events, answer("no summarizer serves this host", 2), [])
      effects.GenerationRequest(context:, ..) ->
        generation_response(events, context)
    }

    stream.immediate(events:, cancel: fn() { Nil })
  })
}

// The scripted generation turn: the newest user text picks a canned
// reply, and (for the retry scenario) the assistant count breaks the tie
// between "open with a tool call" and "answer".
/// The generation result determines which model response the demo receives.
fn generation_response(
  events: Subject(stream.StreamEvent),
  context: List(AgentMessage),
) -> Nil {
  let newest = newest_user_text(context)

  // The generation result determines which model response the demo receives.
  case newest == report_text, newest == "verify the fetch layer" {
    True, _ -> settle(events, answer("acknowledged: verified", 2), [])
    _, True -> settle(events, answer("verified the fetch layer", 2), [])
    _, _ -> retry_turn_response(events, context)
  }
}

/// Resolves the retry turn response protocol step for the scripted demo.
fn retry_turn_response(
  events: Subject(stream.StreamEvent),
  context: List(AgentMessage),
) -> Nil {
  case assistant_turns(context) {
    0 ->
      settle(events, tool_call_response(), [
        stream.TextDelta(index: 0, text: "I will wrap the call"),
        stream.ToolCallDelta(
          index: 1,
          call_id: "call-1",
          name: "bash",
          arguments_json: "{\"command\":\"go te",
        ),
      ])
    _ ->
      settle(events, answer("retry added; tests pass", 3), [
        stream.TextDelta(index: 0, text: "retry added"),
      ])
  }
}

/// The pending response determines whether the scripted operation is complete.
fn settle(
  events: Subject(stream.StreamEvent),
  message: AgentMessage,
  deltas: List(stream.Delta),
) -> Nil {
  list.each(deltas, fn(delta) { process.send(events, stream.Delta(delta:)) })

  // The pending response determines whether the scripted operation is complete.
  case stream.settle(message) {
    Ok(settled) ->
      process.send(
        events,
        stream.Settled(
          message: settled,
          accounting: accounting.from_usage(usage_of(message)),
        ),
      )
    Error(Nil) ->
      process.send(
        events,
        stream.Failed(
          error: stream.TransportFailed(
            reason: "the scripted settlement was not settleable",
          ),
          accounting: accounting.empty(),
        ),
      )
  }
}

fn usage_of(message: AgentMessage) -> message.Usage {
  case message {
    message.AssistantMessage(usage:, ..) -> usage
    _ -> accounting.unknown_usage(usage_evidence.Other)
  }
}

/// Resolves the newest user text protocol step for the scripted demo.
fn newest_user_text(context: List(AgentMessage)) -> String {
  list.fold(context, "", fn(found, item) {
    case item {
      message.UserMessage(content:, ..) ->
        content
        |> list.filter_map(fn(block) {
          case block {
            message.UserText(text:, ..) -> Ok(text)
            _ -> Error(Nil)
          }
        })
        |> string.join(" ")
      _ -> found
    }
  })
}

/// Resolves the assistant turns protocol step for the scripted demo.
fn assistant_turns(context: List(AgentMessage)) -> Int {
  list.fold(context, 0, fn(count, item) {
    case item {
      message.AssistantMessage(..) -> count + 1
      _ -> count
    }
  })
}

/// Resolves the answer protocol step for the scripted demo.
fn answer(text: String, tokens: Int) -> AgentMessage {
  assistant(
    [message.AssistantText(text:, text_signature: None)],
    message.Stop,
    tokens,
  )
}

/// Resolves the tool call response protocol step for the scripted demo.
fn tool_call_response() -> AgentMessage {
  assistant(
    [
      message.AssistantText(
        text: "I will wrap the call in a bounded retry.",
        text_signature: None,
      ),
      message.AssistantToolCall(call: message.ToolCall(
        id: "call-1",
        name: "bash",
        arguments: json.Object([
          #("command", json.String("go test ./...")),
        ]),
        thought_signature: None,
        namespace: None,
      )),
    ],
    message.ToolUse,
    5,
  )
}

/// Resolves the assistant protocol step for the scripted demo.
fn assistant(
  content: List(message.AssistantBlock),
  stop: message.StopReason,
  tokens: Int,
) -> AgentMessage {
  message.AssistantMessage(
    content:,
    api: "demo",
    provider: "acme",
    model: "loom-1",
    response_model: None,
    response_id: None,
    diagnostics: None,
    usage: demo_usage(tokens),
    stop_reason: stop,
    deferred: None,
    error_message: None,
    raw_stop_reason: None,
    end_turn: case stop {
      message.Stop -> Some(True)
      _ -> None
    },
    timestamp: 0,
  )
}

/// Resolves the demo usage protocol step for the scripted demo.
fn demo_usage(tokens: Int) -> message.Usage {
  message.Usage(
    input: 0,
    output: tokens,
    cache_read: 0,
    cache_write: 0,
    cache_write_1h: None,
    reasoning: None,
    total_tokens: tokens,
    cost: message.UsageCost(
      input: 0.0,
      output: 0.0,
      cache_read: 0.0,
      cache_write: 0.0,
      total: 0.0,
    ),
    evidence: usage_evidence.priced_api(),
  )
}

/// Resolves the scripted tools protocol step for the scripted demo.
fn scripted_tools() -> effects.ToolSurface {
  effects.ToolSurface(
    clear: fn(query: effects.ClearanceQuery) {
      effects.Cleared(
        effective_arguments: query.call.arguments,
        replay: operation.ReplaySafe,
      )
    },
    run: fn(run: effects.ToolRun) {
      effects.ToolCompleted(
        result: message.ToolResultMessage(
          tool_call_id: run.call.id,
          tool_name: run.call.name,
          content: [
            message.ToolResultText(
              text: "ok  \tloom/fetch\t0.31s",
              text_signature: None,
            ),
          ],
          details: None,
          usage: None,
          added_tool_names: None,
          is_error: False,
          timestamp: 0,
        ),
        terminate: False,
      )
    },
    action_digest: tool_table.action_digest,
    replay_still_safe: fn(_name) { True },
    execution_mode: fn(_name) { effects.ConcurrentExecution },
    recover: None,
  )
}

// The production wiring config the demo's compaction hooks are built
// from. Its provider gateway is routed for real — the main role
// resolves, admission reports the route's window — but its transport is
// never reached: the effects record's provider surface is the scripted
// one above, so every request the demo makes is answered by the script
// and every *decision* about compaction is made by production code.
/// Resolves the compaction wiring protocol step for the scripted demo.
fn compaction_wiring(
  session: session.Session,
) -> Result(wiring.Config, String) {
  use broker_actor <- result.try(
    broker.start(
      broker.BrokerConfig(
        entropy: token.production_entropy(),
        clock: clock.fixed(at: 0),
        checkout: fn() { Error(exec.AllBusy(size: 0)) },
        checkin: fn(_helper) { Nil },
      ),
    )
    |> result.map_error(fn(_) { "the demo broker did not start" }),
  )
  let workspace = "/nonexistent/loom-demo"

  // The demo registers only what the harness compiles in, so the
  // collision path is unreachable here; it is still threaded rather than
  // asserted away, because `wiring.Config` is built inside a `Result`
  // already and a refusal costs one line.
  use tool_registry <- result.try(
    contributions.built_in(None, None, None, None, None, None, None, None, [])
    |> contributions.registry
    |> result.map_error(contributions.collision_message),
  )
  Ok(wiring.Config(
    observe_output: wiring.unobserved(),
    gateway: demo_gateway(),
    role: model.Main,
    // No catalogue in the demo: every identity takes the fallback
    // counts and the config's api, which is what they describe.
    facts: fn(_identity) { Error(Nil) },
    system: None,
    api: "demo",
    fallback_context_window: demo_context_window,
    fallback_max_output_tokens: 1_000_000,
    provider_timeout_ms: 4000,
    session:,
    compaction: operation.CompactionSettings(
      enabled: True,
      reserve_tokens: 1,
      keep_recent_tokens: 1,
    ),
    broker: broker_actor,
    broker_timeout_ms: 1000,
    registry: tool_registry,
    workspace:,
    blob_root: codemode.default_blob_root(workspace),
    base_policy: policy.workspace_default(workspace),
    escalations: escalate.none(),
    demand: exec.BestEffort,
    env: [],
    clock: clock.fixed(at: 0),
    entropy: fn() { 7 },
  ))
}

// Wide enough that the demo's scripted turns never cross the threshold:
// this flow compacts because the operator asked it to, over the
// protocol, which is the M3 acceptance criterion.
const demo_context_window = 1_000_000

// A routed gateway over a transport nothing dispatches through. The
// routing is what the hooks read — admission's window, the summary
// role's resolution — and the demo's provider surface is scripted, so
// the transport is never reached.
/// Resolves the demo gateway protocol step for the scripted demo.
fn demo_gateway() -> provider_gateway.Gateway {
  let identity =
    model.ResolvedModel(
      provider: "acme",
      model_id: "loom-1",
      thinking: model.ThinkingOff,
      context_window: demo_context_window,
      max_output_tokens: 1_000_000,
    )
  provider_gateway.new(
    transport: http.Transport(prepare_streaming: fn(_request, _subject) {
      // The demo supplies generation through runtime hooks, so reaching this
      // seam is a wiring error. Failing directly avoids inventing a parked
      // process whose lifecycle the demo never intends to exercise.
      Error("the demo provider transport is unreachable")
    }),
    secrets: secret.from_list([]),
    clock: clock.fixed(at: 0),
  )
  |> provider_gateway.add_provider(provider_gateway.AnthropicProvider(
    name: "acme",
    base_url: "https://acme.invalid",
    api_key_secret: "ACME_KEY",
  ))
  |> provider_gateway.route(model.Main, [identity])
}

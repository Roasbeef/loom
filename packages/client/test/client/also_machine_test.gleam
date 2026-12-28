//// A session that works on this machine with a second one attached
//// (protocol-change/150), assembled whole: a real daemon-side session, and a
//// real executor host and ledger in this VM standing for the second machine.

import broker/broker
import client/also_machine
import client/catalog
import client/internal/instance_host as host
import client/internal/instance_owner as custody
import client/owned_assembly_test
import client/remote/protocol
import client/serve
import core/clock
import core/entry
import core/ids
import core/json
import core/message
import gleam/bit_array
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import provider/http
import provider/secret
import runtime/api
import storage/storage
import support/provider as provider_test
import support/remote_fixtures as fixtures
import support/remote_orchestrator as rig
import telemetry/log

// A model that reads a file on the box, reads one here, and ends the turn.
fn script(request: http.HttpRequest, events) -> Nil {
  process.send(
    events,
    http.ResponseStatus(200, [#("content-type", "text/event-stream")]),
  )
  let results = list.length(string.split(request.body, "\"tool_result\"")) - 1
  let start =
    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"test\",\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}\n\n"
  let #(content, reason) = case results {
    0 -> #(
      call(
        "call_there",
        "fs_read",
        json.Object([
          #("path", json.String("a")),
          #("on", json.String("box")),
        ]),
      ),
      "tool_use",
    )
    1 -> #(
      call("call_here", "fs_read", json.Object([#("path", json.String("a"))])),
      "tool_use",
    )
    _ -> #(
      "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"done\"}}\n\n",
      "end_turn",
    )
  }
  let ending =
    "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n"
    <> sse(
      "message_delta",
      json.Object([
        #("type", json.String("message_delta")),
        #("delta", json.Object([#("stop_reason", json.String(reason))])),
        #("usage", json.Object([#("output_tokens", json.Int(1))])),
      ]),
    )
    <> "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
  process.send(
    events,
    http.ResponseChunk(bit_array.from_string(start <> content <> ending)),
  )
  process.send(events, http.ResponseEnd)
}

fn sse(kind: String, value: json.JsonValue) -> String {
  "event: " <> kind <> "\ndata: " <> json.to_string(value) <> "\n\n"
}

fn call(id: String, name: String, input: json.JsonValue) -> String {
  sse(
    "content_block_start",
    json.Object([
      #("type", json.String("content_block_start")),
      #("index", json.Int(0)),
      #(
        "content_block",
        json.Object([
          #("type", json.String("tool_use")),
          #("id", json.String(id)),
          #("name", json.String(name)),
          #("input", json.Object([])),
        ]),
      ),
    ]),
  )
  <> sse(
    "content_block_delta",
    json.Object([
      #("type", json.String("content_block_delta")),
      #("index", json.Int(0)),
      #(
        "delta",
        json.Object([
          #("type", json.String("input_json_delta")),
          #("partial_json", json.String(json.to_string(input))),
        ]),
      ),
    ]),
  )
}

// The assembly fixture's own local session, offered one executor named `box`.
fn settings(executor: rig.Executor) -> serve.Settings {
  let base = owned_assembly_test.settings()
  serve.Settings(
    ..base,
    session_id: "registered-session",
    machines: Some(
      also_machine.Machines(names: ["box"], named: fn(_name) {
        Ok(rig.candidate_over("box", rig.reach(executor)))
      }),
    ),
    gateway: catalog.gateway(
      base.catalog,
      transport: provider_test.transport(script),
      secrets: secret.from_list([#("UNUSED", "fixture-only")]),
      clock: clock.fixed(at: 0),
    ),
  )
}

fn assembled(settings: serve.Settings, id: ids.SessionId) {
  let results = process.new_subject()
  let assert Ok(prepared) =
    host.prepare(
      build: fn(owner) {
        serve.assemble_owned(settings, id, log.discard(), owner)
      },
      fatal: serve.instance_children,
      results:,
      faults: process.new_subject(),
      failures: process.new_subject(),
      label: fn() { Nil },
    )
  host.begin(prepared)
  let assert Ok(Ok(instance)) = process.receive(results, 20_000)
    as "the session assembles"
  #(prepared, instance)
}

pub fn a_call_naming_the_attached_machine_runs_there_and_no_other_does_test() {
  let probe = fixtures.probe(fixtures.Open)
  let attempts = fixtures.marks()
  let executor =
    rig.start(rig.factory(
      probe,
      rig.census_over(
        rig.standard_tools(),
        broker.subject(rig.refusing_broker(attempts)),
      ),
      protocol.AllRetired,
    ))
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 7))
  let #(prepared, instance) = assembled(settings(executor), id)
  let assert Ok(Nil) =
    also_machine.write(
      instance.runtime.session,
      also_machine.Attachment("box", "registered-name"),
    )

  let assert Ok(op) = api.prompt(instance.runtime, [user("read both")])
  let assert Ok(_) = api.await_result(instance.runtime, op, within_ms: 60_000)

  // Only the call that named the box crossed to it, and the box was told
  // nothing about the name.
  assert fixtures.run_count(probe, "call_there") == 1
  assert fixtures.run_count(probe, "call_here") == 0
  let results = tool_results(instance)
  let assert Ok(there) = list.key_find(results, "call_there")
  assert there == "ran:fs_read"
  let assert Ok(here) = list.key_find(results, "call_here")
  assert here != "ran:fs_read"

  assert host.close(prepared, within_ms: 20_000) == custody.Closed
  assert fixtures.closes(probe) == 1
  rig.stop(executor)
}

pub fn a_call_with_no_machine_attached_is_refused_with_the_command_test() {
  let probe = fixtures.probe(fixtures.Open)
  let attempts = fixtures.marks()
  let executor =
    rig.start(rig.factory(
      probe,
      rig.census_over(
        rig.standard_tools(),
        broker.subject(rig.refusing_broker(attempts)),
      ),
      protocol.AllRetired,
    ))
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 8))
  let #(prepared, instance) = assembled(settings(executor), id)

  let assert Ok(op) = api.prompt(instance.runtime, [user("read both")])
  let assert Ok(_) = api.await_result(instance.runtime, op, within_ms: 60_000)

  assert fixtures.run_count(probe, "call_there") == 0
  let assert Ok(there) = list.key_find(tool_results(instance), "call_there")
  assert string.contains(there, "/machine box")

  assert host.close(prepared, within_ms: 20_000) == custody.Closed
  rig.stop(executor)
}

fn user(text: String) -> message.AgentMessage {
  message.UserMessage(
    content: [message.UserText(text:, text_signature: None)],
    timestamp: 0,
    origin: None,
  )
}

// Every tool result in the session, by call id, as its first text block.
fn tool_results(instance: serve.Instance) -> List(#(String, String)) {
  let assert Ok(entries) =
    storage.scan_entries(
      instance.runtime.session.store,
      storage.entry_scan() |> storage.entry_limit(100),
    )
    as "the small session reads its own entries"
  list.filter_map(entries, fn(item) {
    case item {
      entry.MessageEntry(
        message: message.ToolResultMessage(
          tool_call_id: id,
          content: [message.ToolResultText(text:, ..), ..],
          ..,
        ),
        ..,
      ) -> Ok(#(id, text))
      _ -> Error(Nil)
    }
  })
}

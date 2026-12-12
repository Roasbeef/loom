//// The Responses witnesses are exercised through the public sans-I/O fold.
//// Each negative changes one semantic witness, rather than merely making the
//// outer JSON invalid. Chunk tests hold the transcript fixed and vary bytes.

import core/accounting
import core/codec
import core/corruption
import core/json.{type JsonValue}
import core/message
import core/usage_evidence
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import provider/adapter/responses
import provider/fixture
import provider/internal/diagnostic
import provider/internal/responses_items as items
import provider/internal/responses_request
import provider/internal/wire
import provider/model
import provider/retry
import provider/stream

fn put(value: JsonValue, key: String, replacement: JsonValue) -> JsonValue {
  let assert json.Object(fields) = value as "fixture objects have named fields"
  json.Object(
    list.append(list.filter(fields, fn(field) { field.0 != key }), [
      #(key, replacement),
    ]),
  )
}

fn at(values: List(a), index: Int) -> a {
  let assert Ok(value) = list.first(list.drop(values, index))
    as "fixture event position exists"
  value
}

fn resolved() -> model.ResolvedModel {
  fixture.resolved("openai", "fixture-model")
}

fn machine() -> stream.ResponseMachine(responses.Accumulator) {
  responses.response_machine(resolved(), now: 123)
}

fn event(kind: String, fields: List(#(String, JsonValue))) -> String {
  fixture.sse_event(
    kind,
    json.to_string(json.Object([#("type", json.String(kind)), ..fields])),
  )
}

fn response(status: String, output: List(JsonValue)) -> JsonValue {
  json.Object([
    #("id", json.String("resp_fixture")),
    #("model", json.String("fixture-model")),
    #("status", json.String(status)),
    #("error", json.Null),
    #("output", json.Array(output)),
  ])
}

fn created() -> String {
  event("response.created", [#("response", response("in_progress", []))])
}

fn completed(output: List(JsonValue)) -> String {
  event("response.completed", [#("response", response("completed", output))])
}

fn part(kind: String, text: String) -> JsonValue {
  json.Object([
    #("type", json.String(kind)),
    #(
      case kind {
        "refusal" -> "refusal"
        _ -> "text"
      },
      json.String(text),
    ),
  ])
}

fn text_item(status: String, parts: List(JsonValue)) -> JsonValue {
  json.Object([
    #("id", json.String("msg_fixture")),
    #("type", json.String("message")),
    #("status", json.String(status)),
    #("role", json.String("assistant")),
    #("content", json.Array(parts)),
  ])
}

fn keyed() -> List(#(String, JsonValue)) {
  [
    #("output_index", json.Int(0)),
    #("item_id", json.String("msg_fixture")),
    #("content_index", json.Int(0)),
  ]
}

fn text_events(text: String, kind: String) -> List(String) {
  let delta_type = case kind {
    "refusal" -> "response.refusal"
    _ -> "response.output_text"
  }
  [
    created(),
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #("item", text_item("in_progress", [])),
    ]),
    event("response.content_part.added", [#("part", part(kind, "")), ..keyed()]),
    event(delta_type <> ".delta", [#("delta", json.String(text)), ..keyed()]),
    event(delta_type <> ".done", [
      #(
        case kind {
          "refusal" -> "refusal"
          _ -> "text"
        },
        json.String(text),
      ),
      ..keyed()
    ]),
    event("response.content_part.done", [#("part", part(kind, text)), ..keyed()]),
    event("response.output_item.done", [
      #("output_index", json.Int(0)),
      #("item", text_item("completed", [part(kind, text)])),
    ]),
    completed([text_item("completed", [part(kind, text)])]),
  ]
}

fn run(events: List(String)) -> List(stream.StreamEvent) {
  fixture.drive_ok(machine(), string.concat(events))
}

fn settled(events: List(stream.StreamEvent)) -> message.AgentMessage {
  let assert Ok(stream.Settled(message, _)) = list.last(events)
    as "a verified terminal settles"
  stream.message(message)
}

fn malformed(events: List(stream.StreamEvent)) -> Nil {
  let _ = failure_report(events)
  Nil
}

pub fn responses_text_and_terminal_once_test() {
  let body = text_events("Hello 🧵", "output_text")
  let events = run(body)
  let assert [
    stream.Delta(stream.TextDelta(0, "Hello 🧵")),
    stream.Settled(_, _),
  ] = events
    as "done witnesses add no deltas"
  let assert message.AssistantMessage(
    content: [message.AssistantText("Hello 🧵", None)],
    api: "openai-responses",
    timestamp: 123,
    stop_reason: message.Stop,
    ..,
  ) = settled(events)
    as "text settles under the new dialect"
  assert run(list.append(body, ["data: not-json\n\n", completed([])])) == events
}

pub fn responses_message_phase_survives_settlement_and_replay_test() {
  list.each(["commentary", "partial_answer", "final_answer"], fn(phase) {
    let events = text_events("phase text", "output_text")
    let item =
      put(
        text_item("completed", [part("output_text", "phase text")]),
        "phase",
        json.String(phase),
      )
    let events =
      list.append(list.take(events, 6), [
        event("response.output_item.done", [
          #("output_index", json.Int(0)),
          #("item", item),
        ]),
        completed([item]),
      ])
    let assistant = settled(run(events))
    let target = resolved()
    let request =
      model.ProviderRequest(..fixture.request_for(target), messages: [assistant])
    let body =
      responses.build_request(
        "https://example.test/v1",
        "canary",
        target,
        request,
      ).body
    let assert Ok(body) = json.parse(body) as "phase replay request is JSON"
    let assert Ok([item]) = wire.array_field(body, "input")
      as "one assistant message is replayed"
    assert wire.string_field(item, "phase") == Ok(phase)
  })
}

pub fn responses_message_phase_disagreement_and_unknown_values_fail_test() {
  let events = text_events("phase text", "output_text")
  let item = text_item("completed", [part("output_text", "phase text")])
  let commentary = put(item, "phase", json.String("commentary"))
  let final_answer = put(item, "phase", json.String("final_answer"))
  malformed(
    run(
      list.append(list.take(events, 6), [
        event("response.output_item.done", [
          #("output_index", json.Int(0)),
          #("item", commentary),
        ]),
        completed([final_answer]),
      ]),
    ),
  )
  list.each([json.String("novel_phase"), json.Int(1)], fn(phase) {
    let invalid = put(item, "phase", phase)
    malformed(
      run(
        list.append(list.take(events, 6), [
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #("item", invalid),
          ]),
          completed([invalid]),
        ]),
      ),
    )
  })
}

pub fn responses_initial_message_phase_is_a_consistency_witness_test() {
  let events = text_events("phase text", "output_text")
  let initial =
    put(text_item("in_progress", []), "phase", json.String("commentary"))
  let added =
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #("item", initial),
    ])
  let prefix =
    list.index_map(list.take(events, 6), fn(value, index) {
      case index == 1 {
        True -> added
        False -> value
      }
    })
  let item = text_item("completed", [part("output_text", "phase text")])
  list.each(
    [item, put(item, "phase", json.String("final_answer"))],
    fn(changed) {
      malformed(
        run(
          list.append(prefix, [
            event("response.output_item.done", [
              #("output_index", json.Int(0)),
              #("item", changed),
            ]),
            completed([changed]),
          ]),
        ),
      )
    },
  )
  let matching = put(item, "phase", json.String("commentary"))
  let assert message.AssistantMessage(stop_reason: message.Stop, ..) =
    settled(
      run(
        list.append(prefix, [
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #("item", matching),
          ]),
          completed([matching]),
        ]),
      ),
    )
    as "an unchanged supplied phase remains valid"
  malformed(
    run([
      created(),
      event("response.output_item.added", [
        #("output_index", json.Int(0)),
        #("item", put(initial, "phase", json.String("unknown"))),
      ]),
    ]),
  )
}

pub fn responses_every_byte_split_preserves_events_test() {
  let body = string.concat(text_events("héllo 🧵", "output_text"))
  let bytes = bit_array.from_string(body)
  let expected = fixture.drive_ok(machine(), body)
  list.each(
    list.index_map(
      list.repeat(Nil, bit_array.byte_size(bytes) + 1),
      fn(_, index) { index },
    ),
    fn(cut) {
      let assert Ok(left) = bit_array.slice(bytes, 0, cut)
        as "cut is inside the fixture"
      let assert Ok(right) =
        bit_array.slice(bytes, cut, bit_array.byte_size(bytes) - cut)
        as "remaining bytes are in bounds"
      assert fixture.drive(machine(), 200, [], [left, right]) == expected
    },
  )
  assert fixture.drive(machine(), 200, [], fixture.chunked(bytes, 1))
    == expected
}

pub fn responses_changed_done_item_and_final_witnesses_fail_test() {
  let events = text_events("original", "output_text")
  list.each(
    [
      #(4, "text_done_witness"),
      #(5, "part_done_witness"),
      #(6, "item_message_mismatch"),
      #(7, "terminal_output_mismatch"),
    ],
    fn(scenario) {
      let #(index, reason) = scenario
      let changed =
        list.index_map(events, fn(event, position) {
          case position == index {
            True -> string.replace(event, "original", "changed")
            False -> event
          }
        })
      let report = failure_report(run(changed))
      assert string.contains(report.context, "reason=" <> reason <> ";")
    },
  )
}

pub fn responses_missing_each_closure_fails_test() {
  let events = text_events("original", "output_text")
  list.each([1, 2, 4, 6], fn(index) {
    malformed(run(
      events
      |> list.index_map(fn(event, position) { #(position, event) })
      |> list.filter(fn(pair) { pair.0 != index })
      |> list.map(fn(pair) { pair.1 }),
    ))
  })
}

pub fn responses_unclosed_part_is_bounded_and_private_test() {
  let events = text_events("secret-canary", "output_text")
  let events = list.take(events, 5) |> list.append(list.drop(events, 6))
  let assert Ok(stream.Failed(stream.RecoverableStreamCorruption(report), _)) =
    list.last(run(events))
    as "Only the missing part closure is recoverable."
  let error =
    diagnostic.scrub_error(
      stream.RecoverableStreamCorruption(report),
      secret: "secret-canary",
    )
  assert retry.classify(error)
    == retry.RetryableWithin(backoff_hint_ms: None, max_attempts: 3)
  let rendered = stream.describe_error(error)
  assert string.contains(
    rendered,
    "kind=message; status=completed; open=output_text/text_done; parts=1; unclosed=1",
  )
  assert string.contains(rendered, "reason=item_parts_unclosed")
  assert string.contains(rendered, "event=response.output_item.done")
  assert string.contains(rendered, "output=0;")
  assert string.contains(rendered, "last_seq=absent;")
  assert string.contains(rendered, "bytes=")
  assert !string.contains(rendered, "secret-canary")
  assert string.length(rendered) <= 400
}

pub fn responses_unclosed_unknown_status_is_not_disclosed_test() {
  let events = text_events("content-canary", "output_text")
  let events =
    list.index_map(events, fn(event, index) {
      case index == 6 {
        True -> string.replace(event, "completed", "status-canary")
        False -> event
      }
    })
  let events = list.take(events, 5) |> list.append(list.drop(events, 6))
  let report = failure_report(run(events))
  let error =
    diagnostic.scrub_error(stream.MalformedStream(report), secret: "credential")
  let rendered = stream.describe_error(error)
  assert retry.classify(error) == retry.Terminal
  assert string.contains(rendered, "item_done_decode")
  assert !string.contains(rendered, "status-canary")
  assert !string.contains(rendered, "content-canary")
}

pub fn responses_sequence_and_unknown_semantics_fail_test() {
  list.each(["response.new_content", "response.output_item.unknown"], fn(kind) {
    malformed(run([created(), event(kind, [])]))
  })
  let progress = fn(sequence) {
    event("response.in_progress", [
      #("sequence_number", json.Int(sequence)),
      #("response", response("in_progress", [])),
    ])
  }
  list.each([1, 0], fn(next) { malformed(run([progress(1), progress(next)])) })
  malformed(run([created(), "data: {broken}\n\n"]))
}

pub fn responses_metadata_preserves_text_and_terminal_witnesses_test() {
  let body = text_events("Hello", "output_text")
  let metadata =
    event("response.metadata", [
      #("sequence_number", json.Int(5)),
      #("response_id", json.String("resp_fixture")),
      #(
        "metadata",
        json.Object([#("openai_chatgpt_moderation_metadata", json.Object([]))]),
      ),
    ])
  let body = list.take(body, 4) |> list.append([metadata, ..list.drop(body, 4)])
  let events =
    fixture.drive_ok(
      responses.subscription_response_machine(resolved(), now: 123),
      string.concat(body),
    )
  let assert [stream.Delta(stream.TextDelta(0, "Hello")), stream.Settled(_, _)] =
    events
    as "metadata produces no content event"
  let assert message.AssistantMessage(
    content: [message.AssistantText("Hello", None)],
    api: "codex-subscription",
    stop_reason: message.Stop,
    ..,
  ) = settled(events)
    as "metadata does not change text or the terminal witness"
}

pub fn responses_metadata_rejects_other_response_test() {
  let report =
    failure_report(
      run([
        created(),
        event("response.metadata", [#("response_id", json.String("resp_other"))]),
      ]),
    )
  assert string.contains(report.context, "reason=metadata_identity;")
}

pub fn responses_eof_never_settles_partial_test() {
  let events = run(list.take(text_events("partial", "output_text"), 7))
  let assert Ok(stream.Failed(stream.StreamDisconnected(_), accounting: _)) =
    list.last(events)
    as "all item closures still need response terminal"
}

fn call_item(arguments: String) -> JsonValue {
  json.Object([
    #("id", json.String("fc_fixture")),
    #("type", json.String("function_call")),
    #("status", json.String("completed")),
    #("call_id", json.String("call_fixture")),
    #("name", json.String("read")),
    #("arguments", json.String(arguments)),
  ])
}

fn call_events(arguments: String) -> List(String) {
  let keys = [
    #("output_index", json.Int(0)),
    #("item_id", json.String("fc_fixture")),
  ]
  [
    created(),
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #("item", put(call_item(""), "status", json.String("in_progress"))),
    ]),
    event("response.function_call_arguments.delta", [
      #("delta", json.String(arguments)),
      ..keys
    ]),
    event("response.function_call_arguments.done", [
      #("arguments", json.String(arguments)),
      ..keys
    ]),
    event("response.output_item.done", [
      #("output_index", json.Int(0)),
      #("item", call_item(arguments)),
    ]),
    completed([call_item(arguments)]),
  ]
}

pub fn responses_tool_arguments_preserve_model_errors_test() {
  list.each(["", "{}", "{broken", "[1]"], fn(arguments) {
    let assert message.AssistantMessage(
      content: [message.AssistantToolCall(call)],
      stop_reason: message.ToolUse,
      ..,
    ) = settled(run(call_events(arguments)))
      as "wire agreement settles model argument text"
    assert call.arguments == wire.tool_arguments(arguments)
    assert call.id == "call_fixture"
    assert call.name == "read"
  })
}

pub fn responses_tool_argument_witness_mismatch_test() {
  let events = call_events("{}")
  malformed(
    run(
      list.index_map(events, fn(event, index) {
        case index == 3 {
          True -> string.replace(event, "{}", "[]")
          False -> event
        }
      }),
    ),
  )
  list.each([#("name", "different"), #("call_id", "different")], fn(field) {
    let events = call_events("{}")
    let changed =
      event("response.function_call_arguments.done", [
        #("output_index", json.Int(0)),
        #("item_id", json.String("fc_fixture")),
        #("arguments", json.String("{}")),
        #(field.0, json.String(field.1)),
      ])
    malformed(
      run(
        list.index_map(events, fn(event, index) {
          case index == 3 {
            True -> changed
            False -> event
          }
        }),
      ),
    )
  })
}

// The argument snapshot can be the first payload, or contain a final suffix.
// Both dialects must emit each byte once and still require item/terminal proof.
pub fn responses_arguments_done_completes_streamed_prefix_test() {
  let arguments = "{\"text\":\"e\u{301}🧵\"}"
  list.each(
    [machine(), responses.subscription_response_machine(resolved(), 123)],
    fn(adapter) {
      list.each(
        [
          #(None, [arguments]),
          #(Some(""), ["", arguments]),
          #(Some("{\"text\":\"e"), ["{\"text\":\"e", "\u{301}🧵\"}"]),
          #(Some(arguments), [arguments]),
        ],
        fn(example) {
          let #(prefix, payloads) = example
          let transcript = argument_snapshot_events(prefix, arguments)
          let expected =
            list.map(payloads, fn(text) {
              stream.Delta(stream.ToolCallDelta(0, "call_fixture", "read", text))
            })
          let body = string.concat(transcript)
          let events = fixture.drive_ok(adapter, body)
          assert list.take(events, list.length(expected)) == expected
          assert list.length(events) == list.length(expected) + 1
          let assistant = settled(events)
          let assert message.AssistantMessage(
            content: [message.AssistantToolCall(call)],
            stop_reason: message.ToolUse,
            ..,
          ) = assistant
            as "The final snapshot settles one complete call."
          assert call.arguments == wire.tool_arguments(arguments)
          assert call.namespace == Some("loom")

          // SSE chunk boundaries, including UTF-8 bytes, do not change completion.
          assert fixture.drive(
              adapter,
              200,
              [],
              fixture.chunked(bit_array.from_string(body), 1),
            )
            == events
          let assert Ok(restored) =
            codec.decode_message(codec.encode_message(assistant))
            as "Snapshot arguments survive durable encoding."
          assert restored == assistant
        },
      )
    },
  )
}

pub fn responses_arguments_done_rejects_conflicts_and_missing_closures_test() {
  list.each(
    [machine(), responses.subscription_response_machine(resolved(), 123)],
    fn(adapter) {
      list.each(["{\"x\":2}", "{\"x\"", "different"], fn(snapshot) {
        let report =
          failure_report(fixture.drive_ok(
            adapter,
            string.concat(argument_snapshot_events(Some("{\"x\":1}"), snapshot)),
          ))
        assert string.contains(report.context, "reason=arguments_done_witness;")
      })
      let transcript = argument_snapshot_events(None, "{}")
      let partial = list.take(transcript, 4)
      let assert Ok(stream.Failed(stream.StreamDisconnected(_), _)) =
        list.last(fixture.drive_ok(adapter, string.concat(partial)))
        as "Arguments alone cannot settle a response."
      malformed(fixture.drive_ok(
        adapter,
        string.concat(list.append(partial, [at(transcript, 5)])),
      ))
      malformed(fixture.drive_ok(
        adapter,
        string.concat(list.append(
          list.take(transcript, 3),
          list.drop(transcript, 4),
        )),
      ))
    },
  )
}

fn argument_snapshot_events(
  prefix: option.Option(String),
  arguments: String,
) -> List(String) {
  let events =
    namespaced_call_events_with_arguments(json.String("loom"), arguments)
  let deltas = case prefix {
    None -> []
    Some(previous) -> [
      event("response.function_call_arguments.delta", [
        #("output_index", json.Int(0)),
        #("item_id", json.String("fc_fixture")),
        #("delta", json.String(previous)),
      ]),
    ]
  }
  list.flatten([
    [
      created(),
      event("response.in_progress", [#("response", response("in_progress", []))]),
      at(events, 1),
    ],
    deltas,
    list.drop(events, 3),
  ])
  |> list.index_map(fn(text, index) {
    string.replace(
      text,
      "data: {",
      "data: {\"sequence_number\":" <> int.to_string(index) <> ",",
    )
  })
}

pub fn responses_terminal_status_and_refusal_test() {
  let assert message.AssistantMessage(
    stop_reason: message.Errored,
    raw_stop_reason: Some("refusal"),
    content: [message.AssistantText("No", None)],
    ..,
  ) = settled(run(text_events("No", "refusal")))
    as "refusal remains visible without new core variants"
  malformed(
    run([
      created(),
      event("response.completed", [#("response", response("in_progress", []))]),
    ]),
  )
  let assert message.AssistantMessage(stop_reason: message.Aborted, ..) =
    settled(
      run([
        created(),
        event("response.cancelled", [#("response", response("cancelled", []))]),
      ]),
    )
    as "consistent cancellation is terminal"
}

pub fn persistent_clock_items_replay_without_local_calls_test() {
  let output = [
    json.Object([
      #("type", json.String("reasoning_deadline")),
      #("id", json.String("rd_1")),
      #("deadline", json.String("2026-12-08T14:00:00Z")),
      #("reason", json.String("activated")),
    ]),
    json.Object([
      #("type", json.String("current_time_reminder")),
      #("id", json.String("ctr_1")),
      #("current_time", json.String("2026-12-07T14:00:00Z")),
    ]),
    reasoning_item([], "cipher"),
    json.Object([
      #("type", json.String("clock_call")),
      #("id", json.String("cc_1")),
      #("call_id", json.String("call_1")),
    ]),
    json.Object([
      #("type", json.String("clock_call_output")),
      #("id", json.String("cco_1")),
      #("call_id", json.String("call_1")),
      #("output", json.String("2026-12-07T14:20:00Z")),
    ]),
  ]
  let events =
    list.index_map(output, fn(item, index) {
      let fields = [#("output_index", json.Int(index)), #("item", item)]
      [
        event("response.output_item.added", fields),
        event("response.output_item.done", fields),
      ]
    })
    |> list.flatten
  let assistant =
    settled(run([created(), ..list.append(events, [completed(output)])]))
  let assert message.AssistantMessage(
    content: [message.AssistantThinking(thinking_signature: Some("cipher"), ..)],
    stop_reason: message.Stop,
    ..,
  ) = assistant
    as "clock events do not dispatch tools"

  // Timing items keep their original positions across a stateless continuation.
  let target =
    model.ResolvedModel(
      ..resolved(),
      model_id: "gpt-6.3-astra",
      thinking: model.ThinkingPersistent,
    )
  let request =
    model.ProviderRequest(..fixture.request_for(target), messages: [assistant])
  let assert Ok(body) = json.parse(responses_request.body(target, request))
    as "persistent continuation"
  let assert Ok(input) = wire.array_field(body, "input") as "replay input"
  assert list.try_map(input, items.item) == list.try_map(output, items.item)

  // Other modes retain encrypted reasoning but not the hosted deadline.
  let fixed = model.ResolvedModel(..target, thinking: model.ThinkingHigh)
  list.each(
    [
      responses_request.subscription_body(target, request),
      responses_request.body(fixed, request),
    ],
    fn(text) {
      let assert Ok(body) = json.parse(text) as "non-hosted request"
      let assert Ok([item]) = wire.array_field(body, "input")
        as "only the encrypted reasoning remains"
      assert wire.string_field(item, "encrypted_content") == Ok("cipher")
    },
  )
}

pub fn responses_incomplete_and_failure_mapping_test() {
  list.each(
    [
      #("max_output_tokens", message.Length),
      #("content_filter", message.Errored),
      #("interrupted", message.Stop),
      #("reasoning_deadline_exceeded", message.Errored),
    ],
    fn(pair) {
      let assert json.Object(fields) = response("incomplete", [])
        as "fixture response is an object"
      let incomplete =
        json.Object([
          #(
            "incomplete_details",
            json.Object([#("reason", json.String(pair.0))]),
          ),
          ..fields
        ])
      let assert message.AssistantMessage(
        stop_reason: stop,
        raw_stop_reason: Some(raw),
        ..,
      ) =
        settled(
          run([
            created(),
            event("response.incomplete", [#("response", incomplete)]),
          ]),
        )
        as "known incomplete reason settles"
      assert stop == pair.1
      assert raw == pair.0
    },
  )
  let assert [stream.Failed(stream.UnmappedStopReason(_), accounting: _)] =
    run([
      created(),
      event("response.incomplete", [#("response", response("incomplete", []))]),
    ])
    as "unknown incomplete reasons fail"
  let assert [stream.Failed(stream.StreamError(..), accounting: _)] =
    run([created(), event("response.failed", [])])
    as "provider failure is in-band"
}

pub fn responses_usage_clamps_and_splits_test() {
  let assert json.Object(fields) = response("completed", [])
    as "fixture response is an object"
  let value =
    json.Object([
      #(
        "usage",
        json.Object([
          #("input_tokens", json.Int(10)),
          #("output_tokens", json.Int(4)),
          #(
            "input_tokens_details",
            json.Object([
              #("cached_tokens", json.Int(8)),
              #("cache_write_tokens", json.Int(9)),
            ]),
          ),
          #(
            "output_tokens_details",
            json.Object([#("reasoning_tokens", json.Int(3))]),
          ),
        ]),
      ),
      ..fields
    ])
  let assert message.AssistantMessage(usage:, ..) =
    settled(
      run([created(), event("response.completed", [#("response", value)])]),
    )
    as "usage is extracted from terminal"
  assert #(usage.input, usage.cache_read, usage.cache_write, usage.output)
    == #(0, 8, 2, 4)
  assert usage.total_tokens == 14
  assert usage.reasoning == Some(3)
  assert usage.cache_write_1h == None
}

pub fn responses_request_policy_and_secret_boundary_test() {
  let target = model.ResolvedModel(..resolved(), thinking: model.ThinkingHigh)
  let request =
    model.ProviderRequest(..fixture.request_for(target), tools: [
      model.ToolSpec("read", "Read", json.Object([])),
    ])
  let built =
    responses.build_request(
      "https://example.test/v1",
      "private-fixture-key",
      target,
      request,
    )
  assert built.url == "https://example.test/v1/responses"
  assert built.method == "POST"
  assert list.key_find(built.headers, "authorization")
    == Ok("Bearer private-fixture-key")
  assert list.key_find(built.headers, "accept") == Ok("text/event-stream")
  let assert Ok(body) = json.parse(built.body) as "request is valid JSON"
  assert wire.field(body, "store") == Ok(json.Bool(False))
  assert wire.field(body, "stream") == Ok(json.Bool(True))
  assert wire.field(body, "reasoning")
    == Ok(
      json.Object([
        #("effort", json.String("high")),
        #("summary", json.String("auto")),
      ]),
    )
  let assert Ok([tool]) = wire.array_field(body, "tools") as "one flat tool"
  assert wire.field(tool, "name") == Ok(json.String("read"))
  assert wire.field(tool, "strict") == Ok(json.Bool(False))
  assert !string.contains(built.body, "private-fixture-key")
  list.each(
    ["previous_response_id", "conversation", "service_tier", "prompt_cache_key"],
    fn(key) {
      assert wire.field(body, key) == Error(Nil)
    },
  )
}

pub fn responses_interleaved_item_starts_preserve_delta_block_positions_test() {
  let text = text_events("first text", "output_text")
  let calls =
    call_events("{\"path\":\"a\"}")
    |> list.map(fn(event) {
      string.replace(event, "\"output_index\":0", "\"output_index\":1")
    })

  // The call begins before the earlier output item's text part. Its emitted
  // block zero must still be block zero in the settled durable message.
  let events =
    run([
      at(text, 0),
      at(text, 1),
      at(calls, 1),
      at(text, 2),
      at(calls, 2),
      at(text, 3),
      at(calls, 3),
      at(text, 4),
      at(text, 5),
      at(calls, 4),
      at(text, 6),
      completed([
        text_item("completed", [part("output_text", "first text")]),
        call_item("{\"path\":\"a\"}"),
      ]),
    ])
  let assert [
    stream.Delta(stream.ToolCallDelta(0, _, _, _)),
    stream.Delta(stream.TextDelta(1, "first text")),
    stream.Settled(_, _),
  ] = events
    as "interleaved deltas retain original synthetic indices"
  let assert message.AssistantMessage(
    content: [
      message.AssistantToolCall(_),
      message.AssistantText("first text", None),
    ],
    diagnostics: Some(metadata),
    ..,
  ) = settled(events)
    as "settlement retains the delta ordering"
  let assert Ok(metadata) = wire.field(metadata, "loom.openai-responses.v1")
    as "order is namespaced"
  assert wire.array_field(metadata, "block_order")
    == Ok([json.Int(1), json.Int(0)])
}

pub fn responses_identity_index_duplicate_and_done_status_failures_test() {
  let events = text_events("text", "output_text")
  list.each(
    [
      #(3, "msg_fixture", "wrong_id"),
      #(3, "\"output_index\":0", "\"output_index\":1"),
      #(3, "\"content_index\":0", "\"content_index\":1"),
      #(7, "resp_fixture", "different_response"),
      #(7, "fixture-model", "different_model"),
      #(6, "completed", "in_progress"),
    ],
    fn(change) {
      malformed(
        run(
          list.index_map(events, fn(event, index) {
            case index == change.0 {
              True -> string.replace(event, change.1, change.2)
              False -> event
            }
          }),
        ),
      )
    },
  )
  malformed(run([at(events, 0), at(events, 1), at(events, 1)]))
  malformed(run([at(events, 0), at(events, 1), at(events, 2), at(events, 2)]))
  malformed(
    run([
      at(events, 0),
      string.replace(
        at(events, 1),
        "\"type\":\"message\"",
        "\"type\":\"web_search_call\"",
      ),
    ]),
  )
  malformed(
    run([
      at(events, 0),
      at(events, 1),
      at(events, 2),
      event("response.content_part.added", [
        #("part", part("refusal", "")),
        ..keyed()
      ]),
    ]),
  )
  malformed(
    run(
      list.index_map(events, fn(event, index) {
        case index >= 6 {
          True ->
            string.replace(
              event,
              "\"status\":\"completed\"",
              "\"status\":\"incomplete\"",
            )
          False -> event
        }
      }),
    ),
  )
}

fn reasoning_item(parts: List(JsonValue), signature: String) -> JsonValue {
  json.Object([
    #("id", json.String("rs_fixture")),
    #("type", json.String("reasoning")),
    #(
      "summary",
      parts
        |> list.filter(fn(part) {
          wire.string_field(part, "type") == Ok("summary_text")
        })
        |> json.Array,
    ),
    #(
      "content",
      parts
        |> list.filter(fn(part) {
          wire.string_field(part, "type") == Ok("reasoning_text")
        })
        |> json.Array,
    ),
    #("encrypted_content", json.String(signature)),
  ])
}

pub fn responses_reasoning_summary_text_and_empty_encrypted_item_test() {
  let keys = [
    #("output_index", json.Int(0)),
    #("item_id", json.String("rs_fixture")),
  ]
  let start =
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #("item", reasoning_item([], "")),
    ])
  let summary_keys = [#("summary_index", json.Int(0)), ..keys]
  let content_keys = [#("content_index", json.Int(0)), ..keys]
  let output =
    reasoning_item(
      [part("summary_text", "summary"), part("reasoning_text", "reason")],
      "opaque-cipher",
    )
  let events =
    run([
      created(),
      start,
      event("response.reasoning_summary_part.added", [
        #("part", part("summary_text", "")),
        ..summary_keys
      ]),
      event("response.reasoning_summary_text.delta", [
        #("delta", json.String("summary")),
        ..summary_keys
      ]),
      event("response.reasoning_summary_text.done", [
        #("text", json.String("summary")),
        ..summary_keys
      ]),
      event("response.reasoning_summary_part.done", [
        #("part", part("summary_text", "summary")),
        ..summary_keys
      ]),
      event("response.content_part.added", [
        #("part", part("reasoning_text", "")),
        ..content_keys
      ]),
      event("response.reasoning_text.delta", [
        #("delta", json.String("reason")),
        ..content_keys
      ]),
      event("response.reasoning_text.done", [
        #("text", json.String("reason")),
        ..content_keys
      ]),
      event("response.content_part.done", [
        #("part", part("reasoning_text", "reason")),
        ..content_keys
      ]),
      event("response.output_item.done", [
        #("output_index", json.Int(0)),
        #("item", output),
      ]),
      completed([output]),
    ])
  let assert [
    stream.Delta(stream.ThinkingDelta(0, "summary")),
    stream.Delta(stream.ThinkingDelta(1, "reason")),
    stream.Settled(_, _),
  ] = events
    as "both reasoning event families emit thinking deltas"
  let assert message.AssistantMessage(
    content: [
      message.AssistantThinking("summary", Some("opaque-cipher"), False),
      message.AssistantThinking("reason", None, False),
    ],
    ..,
  ) = settled(events)
    as "ciphertext stays with the durable reasoning blocks"
  let empty = reasoning_item([], "opaque-cipher")
  let assert message.AssistantMessage(
    content: [message.AssistantThinking("", Some("opaque-cipher"), False)],
    ..,
  ) =
    settled(
      run([
        created(),
        start,
        event("response.output_item.done", [
          #("output_index", json.Int(0)),
          #("item", empty),
        ]),
        completed([empty]),
      ]),
    )
    as "encrypted reasoning without visible summary remains replayable"
}

fn annotated_events(title: String) -> List(String) {
  let citation =
    json.Object([
      #("type", json.String("url_citation")),
      #("start_index", json.Int(0)),
      #("end_index", json.Int(4)),
      #("url", json.String("https://example.test/source")),
      #("title", json.String(title)),
    ])
  let annotated =
    put(part("output_text", "text"), "annotations", json.Array([citation]))
  let events = text_events("text", "output_text")
  [
    at(events, 0),
    at(events, 1),
    at(events, 2),
    at(events, 3),
    event("response.output_text.annotation.added", [
      #("annotation_index", json.Int(0)),
      #("annotation", citation),
      ..keyed()
    ]),
    at(events, 4),
    event("response.content_part.done", [#("part", annotated), ..keyed()]),
    event("response.output_item.done", [
      #("output_index", json.Int(0)),
      #("item", text_item("completed", [annotated])),
    ]),
    completed([text_item("completed", [annotated])]),
  ]
}

pub fn responses_annotation_witness_and_replay_budget_test() {
  let assert message.AssistantMessage(diagnostics: Some(diagnostics), ..) =
    settled(run(annotated_events("Source")))
    as "bounded citation metadata survives"
  assert string.contains(
    json.to_string(diagnostics),
    "https://example.test/source",
  )
  malformed(run(annotated_events(string.repeat("x", 65_536))))
  malformed(
    run(
      list.index_map(annotated_events("Source"), fn(event, index) {
        case index == 6 {
          True -> string.replace(event, "Source", "Wrong")
          False -> event
        }
      }),
    ),
  )
}

pub fn responses_usage_extremes_overflow_and_explicit_total_test() {
  list.each([#(-10, 0), #(9_999_999_999_999, wire.max_usage_count)], fn(pair) {
    let value =
      put(
        response("completed", []),
        "usage",
        json.Object([
          #("input_tokens", json.Int(pair.0)),
          #("output_tokens", json.Int(-1)),
          #("total_tokens", json.Int(pair.0)),
          #(
            "input_tokens_details",
            json.Object([
              #("cached_tokens", json.Int(-2)),
              #("cache_write_tokens", json.Int(-3)),
            ]),
          ),
        ]),
      )
    let assert message.AssistantMessage(
      usage:,
      stop_reason: stop,
      error_message: error,
      ..,
    ) =
      settled(
        run([created(), event("response.completed", [#("response", value)])]),
      )
      as "even extreme usage remains encodable"
    assert usage.input == pair.1
    assert usage.output == 0
    assert usage.cache_read == 0
    assert usage.cache_write == 0
    assert usage.total_tokens == pair.1
    case pair.1 > 200_000 {
      True -> {
        assert stop == message.Errored
        let assert Some(error) = error as "overflow is explicit"
        assert retry.is_overflow_message(error)
      }
      False -> {
        assert stop == message.Stop
      }
    }
  })
}

pub fn responses_stream_and_http_errors_preserve_retry_without_remote_text_test() {
  list.each(
    [
      "server_error",
      "rate_limit_error",
      "timeout_error",
      "internal_server_error",
    ],
    fn(code) {
      let error =
        json.Object([
          #("code", json.String(code)),
          #("message", json.String("secret-canary")),
        ])
      let body = put(response("failed", []), "error", error)
      let assert [stream.Failed(failure, accounting: _)] =
        run([event("response.failed", [#("response", body)])])
        as "failure is one terminal"
      assert retry.classify(failure) == retry.Retryable(None)
      assert !string.contains(stream.describe_error(failure), "secret-canary")
      let assert [stream.Failed(top, accounting: _)] =
        run([
          event("error", [
            #("code", json.String(code)),
            #("message", json.String("secret-canary")),
          ]),
        ])
        as "top-level errors have the same retry semantics"
      assert retry.classify(top) == retry.Retryable(None)
    },
  )
  let assert [stream.Failed(error, accounting: _)] =
    fixture.drive(machine(), 429, [#("retry-after", "2")], [
      bit_array.from_string(
        "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"secret-canary\"}}",
      ),
    ])
    as "HTTP errors remain bounded and classified"
  assert retry.classify(error) == retry.Retryable(Some(2000))
  assert !string.contains(stream.describe_error(error), "secret-canary")
}

pub fn responses_wire_and_error_body_budgets_fail_in_band_test() {
  let report =
    failure_report(
      fixture.drive(machine(), 200, [], [
        bit_array.from_string("data: " <> string.repeat("x", 4_194_305)),
      ]),
    )
  assert string.contains(report.context, "reason=sse_framing;")
  let report =
    failure_report(
      fixture.drive(machine(), 500, [], [
        bit_array.from_string(string.repeat("x", 65_537)),
      ]),
    )
  assert string.contains(report.context, "reason=error_body_bytes;")
  assert string.contains(report.context, "bytes=65537")
  let report =
    failure_report(
      fixture.drive(machine(), 200, [], [
        bit_array.from_string(string.repeat("x", 16_777_217)),
      ]),
    )
  assert report.subject == "provider stream; event=none"
  assert string.contains(report.context, "reason=stream_bytes;")
  assert string.contains(report.context, "bytes=16777217")
}

pub fn responses_reasoning_cipher_is_stored_once_and_replays_losslessly_test() {
  let cipher = string.repeat("opaque-cipher-", 8192)
  let parts = list.repeat(part("summary_text", "x"), 32)
  let output = reasoning_item(parts, cipher)
  let keys = [
    #("output_index", json.Int(0)),
    #("item_id", json.String("rs_fixture")),
  ]
  let part_events =
    list.index_map(parts, fn(part, index) {
      let keys = [#("summary_index", json.Int(index)), ..keys]
      [
        event("response.reasoning_summary_part.added", [
          #("part", put(part, "text", json.String(""))),
          ..keys
        ]),
        event("response.reasoning_summary_text.delta", [
          #("delta", json.String("x")),
          ..keys
        ]),
        event("response.reasoning_summary_text.done", [
          #("text", json.String("x")),
          ..keys
        ]),
        event("response.reasoning_summary_part.done", [#("part", part), ..keys]),
      ]
    })
    |> list.flatten
  let transcript =
    list.flatten([
      [
        created(),
        event("response.output_item.added", [
          #("output_index", json.Int(0)),
          #("item", reasoning_item([], "")),
        ]),
      ],
      part_events,
      [
        event("response.output_item.done", [
          #("output_index", json.Int(0)),
          #("item", output),
        ]),
        completed([output]),
      ],
    ])
  let assistant = settled(run(transcript))
  let encoded = assistant |> codec.encode_message |> json.to_string
  assert string.byte_size(encoded) < string.byte_size(cipher) + 20_000
  assert list.length(string.split(encoded, cipher)) == 2

  // The compact template restores one complete provider item, so storing its
  // cipher once loses neither the original ID nor any summary boundary.
  let target = resolved()
  let request =
    model.ProviderRequest(..fixture.request_for(target), messages: [assistant])
  let body =
    responses.build_request(
      "https://example.test/v1",
      "canary",
      target,
      request,
    ).body
  let assert Ok(body) = json.parse(body) as "replayed request is JSON"
  let assert Ok([reasoning]) = wire.array_field(body, "input")
    as "one reasoning item is replayed"
  assert wire.string_field(reasoning, "id") == Ok("rs_fixture")
  assert wire.string_field(reasoning, "encrypted_content") == Ok(cipher)
  assert wire.array_field(reasoning, "summary") == Ok(parts)
}

fn namespaced_call_events(namespace: JsonValue) -> List(String) {
  namespaced_call_events_with_arguments(namespace, "{}")
}

fn namespaced_call_events_with_arguments(
  namespace: JsonValue,
  arguments: String,
) -> List(String) {
  let item = put(call_item(arguments), "namespace", namespace)
  let events = call_events(arguments)
  list.index_map(events, fn(original, index) {
    case index {
      1 ->
        event("response.output_item.added", [
          #("output_index", json.Int(0)),
          #(
            "item",
            put(
              put(item, "arguments", json.String("")),
              "status",
              json.String("in_progress"),
            ),
          ),
        ])
      4 ->
        event("response.output_item.done", [
          #("output_index", json.Int(0)),
          #("item", item),
        ])
      5 -> completed([item])
      _ -> original
    }
  })
}

fn subscription_run(events: List(String)) -> List(stream.StreamEvent) {
  fixture.drive_ok(
    responses.subscription_response_machine(resolved(), now: 123),
    string.concat(events),
  )
}

pub fn responses_namespace_survives_stream_codec_and_subscription_replay_test() {
  let events = subscription_run(namespaced_call_events(json.String("loom")))
  let assert [
    stream.Delta(stream.ToolCallDelta(0, "call_fixture", "read", "{}")),
    stream.Settled(_, _),
  ] = events
    as "namespace does not replace the function name in display deltas"
  let assistant = settled(events)
  let assert message.AssistantMessage(
    content: [message.AssistantToolCall(call)],
    ..,
  ) = assistant
    as "the completed call retains durable namespace metadata"
  assert call.namespace == Some("loom")
  assert call.name == "read"
  let assert Ok(restored) =
    codec.decode_message(codec.encode_message(assistant))
    as "durable message codec retains namespace"
  assert restored == assistant

  let output =
    message.ToolResultMessage(
      tool_call_id: call.id,
      tool_name: call.name,
      content: [message.ToolResultText("result", None)],
      details: None,
      usage: None,
      added_tool_names: None,
      is_error: False,
      timestamp: 124,
    )
  let request =
    model.ProviderRequest(..fixture.request_for(resolved()), messages: [
      restored,
      output,
    ])
  let assert Ok(body) =
    json.parse(responses_request.subscription_body(resolved(), request))
    as "next subscription request is JSON"
  let assert Ok([tool, result]) = wire.array_field(body, "input")
    as "call and linked result both replay"
  assert wire.string_field(tool, "namespace") == Ok("loom")
  assert wire.string_field(tool, "name") == Ok("read")
  assert wire.string_field(result, "call_id") == Ok(call.id)
  assert wire.string_field(result, "type") == Ok("function_call_output")
}

pub fn responses_subscription_terminal_can_omit_closed_output_test() {
  let calls = namespaced_call_events(json.String("loom"))
  let assistant =
    settled(subscription_run(list.append(list.take(calls, 5), [completed([])])))
  let assert message.AssistantMessage(
    content: [message.AssistantToolCall(call)],
    stop_reason: message.ToolUse,
    ..,
  ) = assistant
    as "The streamed closing witness retains the namespaced call."
  assert call.id == "call_fixture"
  assert call.name == "read"
  assert call.namespace == Some("loom")
  assert call.arguments == json.Object([])

  let text = text_events("live subscription text", "output_text")
  let assert message.AssistantMessage(
    content: [message.AssistantText("live subscription text", None)],
    stop_reason: message.Stop,
    ..,
  ) =
    settled(subscription_run(list.append(list.take(text, 7), [completed([])])))
    as "A subscription terminal does not need to repeat closed text."
}

pub fn responses_subscription_empty_terminal_still_requires_closed_items_test() {
  let calls = namespaced_call_events(json.String("loom"))
  malformed(subscription_run(list.append(list.take(calls, 4), [completed([])])))
  let text = text_events("live subscription text", "output_text")
  malformed(subscription_run(list.append(list.take(text, 6), [completed([])])))
  malformed(run(list.append(list.take(text, 7), [completed([])])))

  // A populated terminal remains an independent witness, including for the
  // subscription dialect. It cannot replace the content already streamed.
  malformed(
    subscription_run(
      list.append(list.take(text, 7), [
        completed([text_item("completed", [part("output_text", "changed")])]),
      ]),
    ),
  )
}

pub fn responses_subscription_completed_start_still_streams_and_closes_test() {
  let text = text_events("live subscription text", "output_text")
  let start =
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #("item", text_item("completed", [])),
    ])
  let transcript =
    list.append([created(), start], list.drop(list.take(text, 7), 2))
  let events = subscription_run(list.append(transcript, [completed([])]))
  let assert [
    stream.Delta(stream.TextDelta(0, "live subscription text")),
    stream.Settled(_, _),
  ] = events
    as "A completed start status does not stand in for content closure."
  let assert message.AssistantMessage(
    content: [message.AssistantText("live subscription text", None)],
    stop_reason: message.Stop,
    ..,
  ) = settled(events)
    as "Only the fully streamed and closed content becomes durable."
  malformed(
    subscription_run(list.append(list.take(transcript, 6), [completed([])])),
  )
}

pub fn responses_namespace_witness_changes_fail_test() {
  let events = namespaced_call_events(json.String("loom"))
  list.each([1, 4, 5], fn(index) {
    malformed(
      subscription_run(
        list.index_map(events, fn(event, position) {
          case position == index {
            True ->
              string.replace(
                event,
                "\"namespace\":\"loom\"",
                "\"namespace\":\"foreign\"",
              )
            False -> event
          }
        }),
      ),
    )
  })
  list.each([2, 3], fn(index) {
    let changed =
      event(
        case index {
          2 -> "response.function_call_arguments.delta"
          _ -> "response.function_call_arguments.done"
        },
        [
          #("output_index", json.Int(0)),
          #("item_id", json.String("fc_fixture")),
          #("namespace", json.String("foreign")),
          #(
            case index {
              2 -> "delta"
              _ -> "arguments"
            },
            json.String("{}"),
          ),
        ],
      )
    malformed(
      subscription_run(
        list.index_map(events, fn(original, position) {
          case position == index {
            True -> changed
            False -> original
          }
        }),
      ),
    )
  })
}

pub fn responses_subscription_rejects_absent_or_malformed_namespace_test() {
  malformed(subscription_run(call_events("{}")))
  list.each(
    [json.Null, json.Int(1), json.String(""), json.String("foreign")],
    fn(namespace) {
      malformed(subscription_run(namespaced_call_events(namespace)))
    },
  )

  // The API-key fold retains valid foreign metadata without relabelling it.
  let assert message.AssistantMessage(
    content: [message.AssistantToolCall(call)],
    ..,
  ) = settled(run(namespaced_call_events(json.String("foreign"))))
    as "generic Responses accepts opaque namespace metadata"
  assert call.namespace == Some("foreign")
}

pub fn responses_subscription_rejects_legacy_terminal_event_test() {
  malformed(
    subscription_run([
      created(),
      event("response.done", [#("response", response("completed", []))]),
    ]),
  )
}

// --- independent usage witnesses -----------------------------------------

fn measured_usage(input: Int, output: Int, cached: Int) -> JsonValue {
  json.Object([
    #("input_tokens", json.Int(input)),
    #("output_tokens", json.Int(output)),
    #("total_tokens", json.Int(input + output)),
    #(
      "input_tokens_details",
      json.Object([#("cached_tokens", json.Int(cached))]),
    ),
    #(
      "output_tokens_details",
      json.Object([#("reasoning_tokens", json.Int(int.min(output, 2)))]),
    ),
  ])
}

pub fn responses_failed_usage_is_retained_independent_of_output_test() {
  let body = put(response("failed", []), "usage", measured_usage(10, 3, 4))
  let assert [stream.Failed(_, accounting: report)] =
    run([
      event("response.failed", [#("response", body)]),
    ])
    as "a failed response still reports its spending"
  let usage = accounting.total(report)
  assert #(usage.input, usage.cache_read, usage.output, usage.total_tokens)
    == #(6, 4, 3, 13)
  assert usage.reasoning == Some(2)
  assert accounting.attempts(report) == 1
  assert accounting.last(report) == Some(usage)
  assert usage.evidence == usage_evidence.reported(usage_evidence.Api)
}

pub fn responses_missing_and_reported_zero_usage_are_distinct_test() {
  let assert [stream.Failed(_, accounting: missing)] =
    run([
      event("response.failed", [#("response", response("failed", []))]),
    ])
    as "missing usage does not establish a free request"
  let body = put(response("failed", []), "usage", measured_usage(0, 0, 0))
  let assert [stream.Failed(_, accounting: zero)] =
    run([
      event("response.failed", [#("response", body)]),
    ])
    as "reported zero remains a provider measurement"
  assert accounting.total(missing).total_tokens == 0
  assert accounting.total(zero).total_tokens == 0
  assert accounting.total(missing).evidence
    == usage_evidence.unknown(usage_evidence.Api)
  assert accounting.total(zero).evidence
    == usage_evidence.reported(usage_evidence.Api)
  assert accounting.attempts(missing) == 1
  assert accounting.attempts(zero) == 1
}

pub fn responses_malformed_present_usage_fails_test() {
  list.each(
    [
      json.String("invalid"),
      put(measured_usage(10, 3, 4), "input_tokens", json.String("invalid")),
      put(measured_usage(10, 3, 4), "input_tokens_details", json.Array([])),
    ],
    fn(invalid) {
      let body = put(response("failed", []), "usage", invalid)
      let assert [stream.Failed(stream.MalformedStream(_), accounting: report)] =
        run([
          event("response.failed", [#("response", body)]),
        ])
        as "present malformed usage cannot be interpreted as missing"
      assert accounting.total(report).evidence
        == usage_evidence.unknown(usage_evidence.Api)
      assert accounting.attempts(report) == 1
    },
  )
}

pub fn responses_incomplete_usage_survives_unsupported_reason_test() {
  let body = put(response("incomplete", []), "usage", measured_usage(10, 3, 4))
  let assert [stream.Failed(stream.UnmappedStopReason(_), accounting: report)] =
    run([
      created(),
      event("response.incomplete", [#("response", body)]),
    ])
    as "stop-reason validation cannot discard usage"
  assert accounting.total(report).total_tokens == 13
  assert accounting.total(report).evidence
    == usage_evidence.reported(usage_evidence.Api)
}

pub fn responses_invalid_output_retains_independent_terminal_usage_test() {
  let body =
    put(
      response("completed", [
        text_item("completed", [part("output_text", "unobserved")]),
      ]),
      "usage",
      measured_usage(10, 3, 4),
    )
  let assert [stream.Failed(stream.MalformedStream(_), accounting: report)] =
    run([
      created(),
      event("response.completed", [#("response", body)]),
    ])
    as "output witness failure cannot erase a measured terminal"
  assert accounting.total(report).total_tokens == 13
  assert accounting.total(report).evidence
    == usage_evidence.reported(usage_evidence.Api)
}

pub fn responses_repeated_snapshots_replace_usage_and_disconnect_is_partial_test() {
  let first =
    put(response("in_progress", []), "usage", measured_usage(10, 1, 4))
  let next = put(response("in_progress", []), "usage", measured_usage(10, 3, 4))
  let assert [stream.Failed(stream.StreamDisconnected(_), accounting: report)] =
    run([
      event("response.created", [#("response", first)]),
      event("response.in_progress", [#("response", next)]),
      event("response.in_progress", [#("response", next)]),
    ])
    as "the last snapshot is one attempt, not three charges"
  assert accounting.total(report).total_tokens == 13
  assert accounting.attempts(report) == 1
  assert accounting.total(report).evidence
    == usage_evidence.partial(usage_evidence.Api)
}

pub fn responses_missing_cache_partition_is_provisional_test() {
  let body =
    put(
      response("failed", []),
      "usage",
      json.Object([
        #("input_tokens", json.Int(10)),
        #("output_tokens", json.Int(3)),
      ]),
    )
  let assert [stream.Failed(_, accounting: report)] =
    run([
      event("response.failed", [#("response", body)]),
    ])
    as "missing cache allocation does not establish a complete rate estimate"
  assert accounting.total(report).total_tokens == 13
  assert accounting.total(report).evidence
    == usage_evidence.partial(usage_evidence.Api)
}

pub fn responses_subscription_usage_has_plan_billing_identity_test() {
  let body = put(response("failed", []), "usage", measured_usage(10, 3, 4))
  let events =
    fixture.drive_ok(
      responses.subscription_response_machine(resolved(), now: 123),
      event("response.failed", [#("response", body)]),
    )
  let assert [stream.Failed(_, accounting: report)] = events
    as "subscription uses the same failed-response usage decoder"
  assert accounting.total(report).total_tokens == 13
  assert accounting.total(report).evidence
    == usage_evidence.reported(usage_evidence.ChatGptPlan)
}

pub fn responses_returned_model_and_access_survive_codec_without_replay_test() {
  let alias = model.ResolvedModel(..resolved(), model_id: "fixture-latest")
  list.each(
    [
      responses.response_machine(alias, 123),
      responses.subscription_response_machine(alias, 123),
    ],
    fn(adapter) {
      list.each(
        ["standard", "daybreak_blue", "daybreak_red", "future_program"],
        fn(program) {
          let access =
            json.Object([
              #("cyber", json.String(program)),
              #("ignored", json.String("private-canary")),
            ])
          let events =
            fixture.drive_ok(
              adapter,
              string.concat([
                created(),
                event("response.completed", [
                  #(
                    "response",
                    put(response("completed", []), "access_programs", access),
                  ),
                ]),
              ]),
            )
          let assistant = settled(events)
          let assert message.AssistantMessage(
            model: requested,
            response_model: Some(served),
            diagnostics: Some(diagnostics),
            ..,
          ) = assistant
            as "Requested aliases and returned identities remain distinct."
          assert requested == "fixture-latest"
          assert served == "fixture-model"
          let assert Ok(metadata) =
            wire.field(diagnostics, "loom.openai-responses.v1")
            as "Responses diagnostics retain the terminal access observation."
          assert wire.field(metadata, "access_programs")
            == Ok(json.Object([#("cyber", json.String(program))]))
          assert !string.contains(json.to_string(diagnostics), "private-canary")
          let assert Ok(restored) =
            codec.decode_message(codec.encode_message(assistant))
            as "The caller can persist returned access and model observations."
          assert restored == assistant

          // Remote access observations never become a subsequent request override.
          let request =
            model.ProviderRequest(..fixture.request_for(alias), messages: [
              restored,
            ])
          let assert Ok(body) =
            json.parse(responses_request.body(alias, request))
            as "The next request remains valid JSON."
          assert wire.field(body, "access_programs") == Error(Nil)
          assert !string.contains(json.to_string(body), "access_programs")
        },
      )
    },
  )
}

pub fn responses_returned_access_is_bounded_optional_observation_test() {
  list.each(
    [
      json.Null,
      json.String("standard"),
      json.Object([#("cyber", json.Int(1))]),
      json.Object([#("cyber", json.String(""))]),
      json.Object([#("cyber", json.String("line\nbreak"))]),
      json.Object([#("cyber", json.String(string.repeat("x", 65)))]),
    ],
    fn(access) {
      let assistant =
        settled(
          run([
            created(),
            event("response.completed", [
              #(
                "response",
                put(response("completed", []), "access_programs", access),
              ),
            ]),
          ]),
        )
      let assert message.AssistantMessage(diagnostics: Some(diagnostics), ..) =
        assistant
        as "Invalid optional metadata does not corrupt content."
      let assert Ok(metadata) =
        wire.field(diagnostics, "loom.openai-responses.v1")
        as "Replay metadata is still present."
      assert wire.field(metadata, "access_programs") == Error(Nil)
    },
  )
}

pub fn responses_server_model_headers_resolve_aliases_test() {
  let alias = model.ResolvedModel(..resolved(), model_id: "fixture-latest")
  let nested = json.Object([#("OpenAI-Model", json.String("nested-model"))])
  let top =
    json.Object([#("openai-model", json.Array([json.String("metadata-model")]))])
  let initial =
    event("response.created", [
      #("headers", top),
      #("response", put(response("in_progress", []), "headers", nested)),
    ])
  let metadata =
    event("response.metadata", [
      #("response_id", json.String("resp_fixture")),
      #("headers", top),
    ])
  list.each(
    [
      responses.response_machine(alias, 123),
      responses.subscription_response_machine(alias, 123),
    ],
    fn(adapter) {
      list.each(
        [
          #(
            [#("OpenAI-Model", "http-model")],
            [created(), completed([])],
            "http-model",
          ),
          #(
            [#("X-OpenAI-Model", "x-http-model")],
            [created(), completed([])],
            "x-http-model",
          ),
          #(
            [#("openai-model", "http-model")],
            [initial, completed([])],
            "nested-model",
          ),
          #([], [created(), metadata, completed([])], "metadata-model"),
          #(
            [],
            [
              created(),
              event("response.completed", [
                #("response", put(response("completed", []), "headers", nested)),
              ]),
            ],
            "nested-model",
          ),
        ],
        fn(example) {
          let #(headers, transcript, expected) = example
          let body = string.concat(transcript)
          let events =
            fixture.drive(adapter, 200, headers, [bit_array.from_string(body)])
          let assistant = settled(events)
          let assert message.AssistantMessage(
            model: "fixture-latest",
            response_model: Some(served),
            ..,
          ) = assistant
            as "Server headers resolve the served model without rewriting the requested alias."
          assert served == expected
          assert fixture.drive(
              adapter,
              200,
              headers,
              fixture.chunked(bit_array.from_string(body), 1),
            )
            == events
          let assert Ok(restored) =
            codec.decode_message(codec.encode_message(assistant))
            as "The served model survives persistence."
          assert restored == assistant
        },
      )
    },
  )
}

pub fn responses_server_model_headers_are_optional_and_cannot_replace_identity_test() {
  list.each(
    [
      json.Null,
      json.Int(5),
      json.String(""),
      json.String(string.repeat("x", 257)),
      json.Array([]),
    ],
    fn(value) {
      let headers = json.Object([#("openai-model", value)])
      let assistant =
        settled(
          run([
            created(),
            event("response.completed", [
              #("response", put(response("completed", []), "headers", headers)),
            ]),
          ]),
        )
      let assert message.AssistantMessage(
        response_model: Some("fixture-model"),
        ..,
      ) = assistant
        as "Invalid optional model headers preserve the envelope model."
    },
  )
  let report =
    failure_report(
      run([
        created(),
        event("response.completed", [
          #(
            "response",
            put(
              put(response("completed", []), "model", json.String("different")),
              "headers",
              json.Object([#("openai-model", json.String("served-model"))]),
            ),
          ),
        ]),
      ]),
    )
  assert string.contains(report.context, "reason=terminal_identity;")
}

pub fn responses_cyber_access_is_explicit_and_defaults_are_omitted_test() {
  let request = fixture.request_for(resolved())
  list.each(
    [
      #(model.StandardCyberAccess, "standard"),
      #(model.DaybreakBlue, "daybreak_blue"),
      #(model.DaybreakRed, "daybreak_red"),
    ],
    fn(pair) {
      let #(access, value) = pair
      list.each(
        [
          #(
            responses_request.body_with_access(
              resolved(),
              request,
              Some(access),
            ),
            Ok(json.Object([#("cyber", json.String(value))])),
          ),
          #(
            responses_request.subscription_body_with_access(
              resolved(),
              request,
              Some(access),
            ),
            Ok(json.Object([#("cyber", json.String(value))])),
          ),
        ],
        fn(pair) {
          let #(text, expected_access) = pair
          let assert Ok(body) = json.parse(text)
            as "Both dialect bodies must be valid JSON."
          assert wire.field(body, "access_programs") == expected_access
          assert wire.field(body, "model")
            == Ok(json.String(resolved().model_id))
        },
      )
    },
  )
  list.each(
    [
      responses_request.body(resolved(), request),
      responses_request.subscription_body(resolved(), request),
    ],
    fn(text) {
      let assert Ok(body) = json.parse(text)
        as "Existing bodies must remain valid."
      assert wire.field(body, "access_programs") == Error(Nil)
    },
  )
}

// Every malformed transcript must retain a reason, including fixtures that
// predate reason codes. This helper also proves failure remains once-only.
fn failure_report(
  events: List(stream.StreamEvent),
) -> corruption.CorruptionReport {
  let terminals =
    list.filter(events, fn(event) {
      case event {
        stream.Delta(..) -> False
        stream.Failed(..) | stream.Settled(..) -> True
      }
    })
  let assert [stream.Failed(stream.MalformedStream(report), _)] = terminals
    as "Exactly one malformed terminal is emitted."
  assert list.last(events) == list.last(terminals)
  assert string.contains(report.context, "reason=")
  assert string.length(report.context) <= corruption.max_context_length
  report
}

pub fn responses_failure_structural_context_survives_gateway_scrubbing_test() {
  let progress = fn(sequence) {
    event("response.in_progress", [
      #("sequence_number", json.Int(sequence)),
      #("output_index", json.Int(2_147_483_647)),
      #("content_index", json.Int(-2_147_483_648)),
      #("summary_index", json.Int(2_147_483_647)),
      #("annotation_index", json.Int(-2_147_483_648)),
      #("response", response("in_progress", [])),
    ])
  }
  let report = failure_report(run([progress(42), progress(41)]))
  let error =
    diagnostic.scrub_error(
      stream.MalformedStream(report),
      secret: "canary-credential",
    )
  let assert stream.MalformedStream(scrubbed) = error
    as "Gateway scrubbing preserves a malformed-stream report."
  assert scrubbed == report
  assert string.contains(report.subject, "event=response.in_progress; seq=41")
  assert string.contains(report.context, "reason=sequence;")
  assert string.contains(report.context, "last_seq=42;")
  assert string.contains(report.context, "output=2147483647;")
  assert string.contains(report.context, "content=-2147483648;")
  assert string.contains(report.context, "summary=2147483647;")
  assert string.contains(report.context, "annotation=-2147483648;")
  assert string.contains(report.context, "bytes=")
  assert retry.classify(error) == retry.Terminal
}

pub fn responses_failure_context_never_echoes_remote_values_test() {
  let canary = "canary-provider-secret"
  let report =
    failure_report(
      run([
        event(canary, [
          #("sequence_number", json.String(canary)),
          #("output_index", json.String(canary)),
          #("content_index", json.Int(99_999_999_999_999_999_999)),
          #("summary_index", json.Int(-99_999_999_999_999_999_999)),
          #("annotation_index", json.Object([#("secret", json.String(canary))])),
          #("item_id", json.String(canary)),
          #("delta", json.String(canary)),
          #("response", json.String(canary)),
        ]),
      ]),
    )
  let description = corruption.describe(report)
  assert !string.contains(description, canary)
  assert !string.contains(description, "99999999999999999999")
  assert string.contains(report.subject, "event=unknown; seq=invalid")
  assert string.contains(report.context, "reason=sequence;")
  assert string.contains(report.context, "output=invalid;")
  assert string.contains(report.context, "content=range;")
  assert string.contains(report.context, "summary=range;")
  assert string.contains(report.context, "annotation=invalid;")
}

pub fn responses_failure_framing_context_does_not_reuse_previous_event_test() {
  let report =
    failure_report(
      run([
        created(),
        "data: {canary-provider-secret}\n\n",
        completed([]),
      ]),
    )
  assert report.subject == "provider stream; event=unparsed"
  assert string.contains(report.context, "reason=json_decode;")
  assert !string.contains(corruption.describe(report), "canary-provider-secret")
}

pub fn responses_failure_unknown_event_and_name_are_not_echoed_test() {
  let report =
    failure_report(run([created(), event("canary-provider-secret", [])]))
  assert string.contains(report.subject, "event=unknown;")
  assert string.contains(report.context, "reason=event_unsupported;")
  assert !string.contains(corruption.describe(report), "canary-provider-secret")
  let report =
    failure_report(
      run([
        "event: canary-provider-secret\ndata: {\"type\":\"response.created\"}\n\n",
      ]),
    )
  assert string.contains(report.subject, "event=response.created;")
  assert string.contains(report.context, "reason=event_name;")
  assert !string.contains(corruption.describe(report), "canary-provider-secret")
}

pub fn responses_failure_terminal_guards_have_distinct_reasons_test() {
  let scenarios = [
    #([completed([])], "terminal_before_created"),
    #(
      [
        created(),
        event("response.completed", [
          #(
            "response",
            put(
              response("completed", []),
              "error",
              json.String("canary-provider-secret"),
            ),
          ),
        ]),
      ],
      "terminal_error",
    ),
    #(
      [created(), completed([text_item("completed", [])])],
      "terminal_output_mismatch",
    ),
    #(
      list.append(list.take(text_events("text", "output_text"), 2), [
        completed([]),
      ]),
      "terminal_items_unclosed",
    ),
    #(
      [
        created(),
        event("response.completed", [#("response", response("in_progress", []))]),
      ],
      "terminal_status_mismatch",
    ),
  ]
  list.each(scenarios, fn(scenario) {
    let report = failure_report(run(scenario.0))
    assert string.contains(report.context, "reason=" <> scenario.1 <> ";")
    assert !string.contains(
      corruption.describe(report),
      "canary-provider-secret",
    )
  })
}

// Live subscription streams send a bare control event during long reasoning.
// Its sequence participates in wire ordering, while its body changes no turn.
fn keepalive(sequence: Int) -> String {
  event("keepalive", [#("sequence_number", json.Int(sequence))])
}

pub fn responses_keepalive_preserves_text_and_tools_across_chunks_test() {
  list.each(
    [
      text_events("Hello 🧵", "output_text"),
      namespaced_call_events(json.String("loom")),
    ],
    fn(body) {
      let interleaved =
        body
        |> list.index_map(fn(frame, index) { [keepalive(343 + index), frame] })
        |> list.flatten
        |> string.concat
        |> bit_array.from_string
      list.each(
        [
          machine(),
          responses.subscription_response_machine(resolved(), now: 123),
        ],
        fn(parser) {
          let expected = fixture.drive_ok(parser, string.concat(body))
          let _assistant = settled(expected)
          list.each([1, 7, 64], fn(size) {
            assert fixture.drive(
                parser,
                200,
                [],
                fixture.chunked(interleaved, size),
              )
              == expected
          })
        },
      )
    },
  )
}

pub fn responses_keepalive_still_checks_names_and_sequences_test() {
  let wrong_name =
    fixture.sse_event(
      "response.in_progress",
      "{\"type\":\"keepalive\",\"sequence_number\":343}",
    )
  let report = failure_report(run([created(), wrong_name]))
  assert string.contains(report.subject, "event=keepalive; seq=343")
  assert string.contains(report.context, "reason=event_name;")
  list.each([343, 342], fn(next) {
    let report =
      failure_report(run([created(), keepalive(343), keepalive(next)]))
    assert string.contains(report.context, "reason=sequence;")
    assert string.contains(report.context, "last_seq=343;")
  })
  let progress =
    event("response.in_progress", [
      #("sequence_number", json.Int(343)),
      #("response", response("in_progress", [])),
    ])
  let report = failure_report(run([created(), keepalive(343), progress]))
  assert string.contains(report.context, "reason=sequence;")
}

pub fn responses_keepalive_never_substitutes_for_semantic_witnesses_test() {
  let partial = list.take(text_events("partial", "output_text"), 7)
  let events = run(list.append(partial, [keepalive(343)]))
  let assert Ok(stream.Failed(stream.StreamDisconnected(_), _)) =
    list.last(events)
    as "A keepalive cannot settle an otherwise closed item without a response terminal."
  let report = failure_report(run([keepalive(343), completed([])]))
  assert string.contains(report.context, "reason=terminal_before_created;")
  let report =
    failure_report(
      run([created(), keepalive(343), event("secret-control-canary", [])]),
    )
  assert string.contains(report.subject, "event=unknown;")
  assert string.contains(report.context, "reason=event_unsupported;")
  assert !string.contains(corruption.describe(report), "secret-control-canary")
}

pub fn responses_service_tier_is_explicit_and_omission_is_preserved_test() {
  let request = fixture.request_for(resolved())
  list.each(
    [
      #(model.DefaultServiceTier, "default"),
      #(model.FastServiceTier, "priority"),
    ],
    fn(pair) {
      let #(tier, value) = pair
      list.each(
        [
          #(
            responses.build_request_with_options(
              "https://example.test/v1",
              "key",
              resolved(),
              request,
              Some(model.DaybreakBlue),
              Some(tier),
            ),
            Ok(json.Object([#("cyber", json.String("daybreak_blue"))])),
          ),
          #(
            responses.build_subscription_request_with_options(
              resolved(),
              request,
              Some(model.DaybreakBlue),
              Some(tier),
            ),
            Ok(json.Object([#("cyber", json.String("daybreak_blue"))])),
          ),
        ],
        fn(pair) {
          let #(sent, expected_access) = pair
          let assert Ok(body) = json.parse(sent.body)
            as "Both request builders must encode valid JSON."
          assert wire.field(body, "service_tier") == Ok(json.String(value))
          assert wire.field(body, "access_programs") == expected_access
        },
      )
    },
  )
  list.each(
    [
      responses.build_request(
        "https://example.test/v1",
        "key",
        resolved(),
        request,
      ),
      responses.build_subscription_request(resolved(), request),
    ],
    fn(sent) {
      let assert Ok(body) = json.parse(sent.body)
        as "Legacy builders must preserve valid JSON."
      assert wire.field(body, "service_tier") == Error(Nil)
    },
  )
}

pub fn responses_disconnect_retains_last_event_across_partial_chunks_test() {
  let body = event("keepalive", [#("sequence_number", json.Int(5))])
  let prefix = created() <> body
  let partial = "data: {\"type\":\"private-canary"
  let chunks = [bit_array.from_string(prefix), bit_array.from_string(partial)]
  let upstream_id = "req_0123456789abcdef0123456789abcdef"
  list.each(
    [machine(), responses.subscription_response_machine(resolved(), now: 123)],
    fn(machine) {
      let assert [stream.Failed(stream.StreamDisconnected(context), report)] =
        fixture.drive(
          machine,
          200,
          [
            #("content-type", "text/event-stream; charset=utf-8"),
            #("x-request-id", upstream_id),
            #("authorization", "Bearer private-canary"),
          ],
          chunks,
        )
        as "An incomplete stream remains one retryable failure."
      assert string.contains(context, "status=200; event=keepalive; seq=5;")
      assert string.contains(context, "last_seq=5;")
      assert string.contains(
        context,
        "bytes=" <> int.to_string(string.byte_size(prefix <> partial)) <> ";",
      )
      assert string.contains(context, "media=sse;")
      assert string.ends_with(context, "upstream_request_id=" <> upstream_id)
      assert !string.contains(context, "private-canary")
      assert accounting.total(report).total_tokens == 0
      assert accounting.attempts(report) == 1
    },
  )
}

pub fn responses_disconnect_rejects_untrusted_header_values_test() {
  list.each(
    [
      "Bearer private-canary",
      "req_0123456789abcdef0123456789abcdeé",
      "req_0123456789abcdef0123456789abcdeg",
      "req_0123456789abcdef0123456789abcdef\nprivate-canary",
      "req_0123456789abcdef0123456789abcde",
      "req_0123456789abcdef0123456789abcdef0",
      string.repeat("private-canary", 1000),
    ],
    fn(value) {
      let assert [stream.Failed(stream.StreamDisconnected(context), _)] =
        fixture.drive(
          machine(),
          200,
          [
            #("x-request-id", value),
            #("content-type", value),
            #("other-header", "private-canary"),
          ],
          [],
        )
        as "Unvalidated remote values are replaced by fixed markers."
      assert string.contains(context, "event=none; last_seq=absent; bytes=0;")
      assert string.contains(context, "media=other;")
      assert string.ends_with(context, "upstream_request_id=invalid")
      assert !string.contains(context, "private-canary")
      assert string.byte_size(context) < 400
    },
  )
}

pub fn responses_disconnect_categories_and_absent_headers_test() {
  list.each(
    [
      #([], "absent"),
      #([#("content-type", "application/json")], "json"),
      #([#("content-type", " Text/HTML ; charset=utf-8")], "html"),
    ],
    fn(pair) {
      let #(headers, media) = pair
      let assert [stream.Failed(stream.StreamDisconnected(context), _)] =
        fixture.drive(machine(), 200, headers, [])
        as "HTTP success without a terminal never becomes settlement."
      assert string.contains(context, "media=" <> media <> ";")
      assert string.ends_with(context, "upstream_request_id=absent")
      assert retry.classify(stream.StreamDisconnected(context))
        == retry.Retryable(backoff_hint_ms: None)
    },
  )
}

pub fn responses_transport_failure_uses_safe_state_and_stays_once_only_test() {
  let machine = machine()
  let state =
    machine.on_status(machine.init, 200, [
      #("content-type", "text/event-stream"),
    ])
  let #(state, _) = machine.on_chunk(state, bit_array.from_string(created()))
  let assert [stream.Failed(stream.TransportFailed(reason), _)] =
    machine.on_failure(state, "Bearer private-canary")
    as "Transport failure reports structure, never its arbitrary reason."
  assert string.contains(reason, "status=200; event=response.created;")
  assert !string.contains(reason, "private-canary")
  assert diagnostic.scrub_error(
      stream.TransportFailed(reason),
      "private-canary",
    )
    == stream.TransportFailed(reason)

  let #(terminal, events) =
    machine.on_chunk(state, bit_array.from_string(completed([])))
  let assert [stream.Settled(_, _)] = events
    as "A valid terminal still settles normally."
  assert machine.on_end(terminal) == []
  assert machine.on_failure(terminal, "private-canary") == []
}

pub fn responses_reasoning_summary_reconciles_unclosed_parts_and_replays_test() {
  let keys = [
    #("output_index", json.Int(0)),
    #("item_id", json.String("rs_fixture")),
  ]
  let summary_keys = fn(index) { [#("summary_index", json.Int(index)), ..keys] }
  let start = [
    created(),
    event("response.in_progress", [#("response", response("in_progress", []))]),
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #("item", reasoning_item([], "")),
    ]),
  ]
  let closed_part = fn(index, text) {
    let item_keys = summary_keys(index)
    [
      event("response.reasoning_summary_part.added", [
        #("part", part("summary_text", "")),
        ..item_keys
      ]),
      event("response.reasoning_summary_text.delta", [
        #("delta", json.String(text)),
        ..item_keys
      ]),
      event("response.reasoning_summary_text.done", [
        #("text", json.String(text)),
        ..item_keys
      ]),
      event("response.reasoning_summary_part.done", [
        #("part", part("summary_text", text)),
        ..item_keys
      ]),
    ]
  }
  let open_part = fn(index, text) {
    let item_keys = summary_keys(index)
    [
      event("response.reasoning_summary_part.added", [
        #("part", part("summary_text", "")),
        ..item_keys
      ]),
      event("response.reasoning_summary_text.delta", [
        #("delta", json.String(text)),
        ..item_keys
      ]),
    ]
  }
  let two_part_item =
    reasoning_item(
      [part("summary_text", "first"), part("summary_text", "second")],
      "cipher-two",
    )
  let three_part_item =
    reasoning_item(
      [
        part("summary_text", "first"),
        part("summary_text", "second"),
        part("summary_text", "third complete"),
      ],
      "cipher-three",
    )
  let cutoff_item =
    reasoning_item([part("summary_text", "first")], "cipher-cut")
  let answer_item = text_item("completed", [part("output_text", "Done.")])
  let answer_events = [
    event("response.output_item.added", [
      #("output_index", json.Int(1)),
      #("item", text_item("in_progress", [])),
    ]),
    event("response.content_part.added", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("part", part("output_text", "")),
    ]),
    event("response.output_text.delta", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("delta", json.String("Done.")),
    ]),
    event("response.output_text.done", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("text", json.String("Done.")),
    ]),
    event("response.content_part.done", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("part", part("output_text", "Done.")),
    ]),
    event("response.output_item.done", [
      #("output_index", json.Int(1)),
      #("item", answer_item),
    ]),
  ]
  let scenarios = [
    #(
      list.flatten([
        start,
        closed_part(0, "first"),
        open_part(1, "second"),
        [
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #("item", two_part_item),
          ]),
          completed([two_part_item]),
        ],
      ]),
      [
        stream.Delta(stream.ThinkingDelta(0, "first")),
        stream.Delta(stream.ThinkingDelta(1, "second")),
      ],
      [
        message.AssistantThinking("first", Some("cipher-two"), False),
        message.AssistantThinking("second", None, False),
      ],
      [two_part_item],
    ),
    #(
      list.flatten([
        start,
        open_part(0, "first"),
        open_part(1, "second"),
        open_part(2, "third"),
        [
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #("item", three_part_item),
          ]),
          completed([three_part_item]),
        ],
      ]),
      [
        stream.Delta(stream.ThinkingDelta(0, "first")),
        stream.Delta(stream.ThinkingDelta(1, "second")),
        stream.Delta(stream.ThinkingDelta(2, "third")),
        stream.Delta(stream.ThinkingDelta(2, " complete")),
      ],
      [
        message.AssistantThinking("first", Some("cipher-three"), False),
        message.AssistantThinking("second", None, False),
        message.AssistantThinking("third complete", None, False),
      ],
      [three_part_item],
    ),
    #(
      list.flatten([
        start,
        [
          event("response.reasoning_summary_text.done", [
            #("text", json.String("first")),
            ..summary_keys(0)
          ]),
          event("response.reasoning_summary_text.done", [
            #("text", json.String("second")),
            ..summary_keys(1)
          ]),
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #("item", two_part_item),
          ]),
          completed([two_part_item]),
        ],
      ]),
      [
        stream.Delta(stream.ThinkingDelta(0, "first")),
        stream.Delta(stream.ThinkingDelta(1, "second")),
      ],
      [
        message.AssistantThinking("first", Some("cipher-two"), False),
        message.AssistantThinking("second", None, False),
      ],
      [two_part_item],
    ),
    #(
      list.flatten([
        start,
        closed_part(0, "first"),
        [
          event("response.reasoning_summary_part.added", [
            #("part", part("summary_text", "")),
            ..summary_keys(1)
          ]),
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #("item", cutoff_item),
          ]),
        ],
        answer_events,
        [completed([cutoff_item, answer_item])],
      ]),
      [
        stream.Delta(stream.ThinkingDelta(0, "first")),
        stream.Delta(stream.TextDelta(2, "Done.")),
      ],
      [
        message.AssistantThinking("first", Some("cipher-cut"), False),
        message.AssistantText("Done.", None),
      ],
      [cutoff_item, answer_item],
    ),
  ]
  list.each(scenarios, fn(scenario) {
    let #(transcript, expected_deltas, expected_content, expected_replay) =
      scenario
    let numbered =
      list.index_map(transcript, fn(frame, index) {
        string.replace(
          frame,
          "data: {",
          "data: {\"sequence_number\":" <> int.to_string(index) <> ",",
        )
      })
    let body = string.concat(numbered)
    list.each(
      [machine(), responses.subscription_response_machine(resolved(), 123)],
      fn(adapter) {
        let events = fixture.drive_ok(adapter, body)
        assert list.take(events, list.length(expected_deltas))
          == expected_deltas
        assert list.length(events) == list.length(expected_deltas) + 1
        let assistant = settled(events)
        let assert message.AssistantMessage(content:, ..) = assistant
          as "reconciled reasoning settles"
        assert content == expected_content
        assert fixture.drive(
            adapter,
            200,
            [],
            fixture.chunked(bit_array.from_string(body), 1),
          )
          == events
        let request =
          model.ProviderRequest(..fixture.request_for(resolved()), messages: [
            assistant,
          ])
        let assert Ok(replayed) =
          json.parse(responses_request.body(resolved(), request))
          as "replayed body is JSON"
        let assert Ok(input) = wire.array_field(replayed, "input")
          as "replayed request has input array"
        assert list.try_map(input, items.item)
          == list.try_map(expected_replay, items.item)
      },
    )
  })
}

pub fn responses_reasoning_summary_rejects_conflicting_witnesses_test() {
  let keys = [
    #("output_index", json.Int(0)),
    #("item_id", json.String("rs_fixture")),
    #("summary_index", json.Int(0)),
  ]
  let start = [
    created(),
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #("item", reasoning_item([], "")),
    ]),
    event("response.reasoning_summary_part.added", [
      #("part", part("summary_text", "")),
      ..keys
    ]),
    event("response.reasoning_summary_text.delta", [
      #("delta", json.String("original")),
      ..keys
    ]),
  ]
  let text_conflict =
    failure_report(
      run(
        list.append(start, [
          event("response.reasoning_summary_text.done", [
            #("text", json.String("changed")),
            ..keys
          ]),
        ]),
      ),
    )
  assert string.contains(text_conflict.context, "reason=text_done_witness;")
  let part_conflict =
    failure_report(
      run(
        list.append(start, [
          event("response.reasoning_summary_part.done", [
            #("part", part("summary_text", "changed")),
            ..keys
          ]),
        ]),
      ),
    )
  assert string.contains(part_conflict.context, "reason=part_done_witness;")
  let item_conflict =
    failure_report(
      run(
        list.append(start, [
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #(
              "item",
              reasoning_item([part("summary_text", "changed")], "cipher"),
            ),
          ]),
        ]),
      ),
    )
  assert string.contains(
    item_conflict.context,
    "reason=item_reasoning_mismatch;",
  )
  let closed_dropped =
    failure_report(
      run(
        list.append(start, [
          event("response.reasoning_summary_text.done", [
            #("text", json.String("original")),
            ..keys
          ]),
          event("response.reasoning_summary_part.done", [
            #("part", part("summary_text", "original")),
            ..keys
          ]),
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #("item", reasoning_item([], "cipher")),
          ]),
        ]),
      ),
    )
  assert string.contains(
    closed_dropped.context,
    "reason=item_reasoning_mismatch;",
  )
  let shifted_conflict =
    failure_report(
      run(
        list.append(start, [
          event("response.reasoning_summary_part.added", [
            #("output_index", json.Int(0)),
            #("item_id", json.String("rs_fixture")),
            #("summary_index", json.Int(1)),
            #("part", part("summary_text", "")),
          ]),
          event("response.output_item.done", [
            #("output_index", json.Int(0)),
            #(
              "item",
              reasoning_item([part("summary_text", "changed")], "cipher"),
            ),
          ]),
        ]),
      ),
    )
  assert string.contains(
    shifted_conflict.context,
    "reason=item_reasoning_mismatch;",
  )
}

pub fn responses_reasoning_late_events_and_cutoff_parity_test() {
  let keys = [
    #("output_index", json.Int(0)),
    #("item_id", json.String("rs_fixture")),
  ]
  let summary_keys = fn(index) { [#("summary_index", json.Int(index)), ..keys] }
  let content_keys = fn(index) { [#("content_index", json.Int(index)), ..keys] }
  let initial_reasoning =
    json.Object([
      #("id", json.String("rs_fixture")),
      #("type", json.String("reasoning")),
      #("summary", json.Array([part("summary_text", "")])),
      #("content", json.Array([part("text", "")])),
    ])
  let done_reasoning =
    json.Object([
      #("id", json.String("rs_fixture")),
      #("type", json.String("reasoning")),
      #(
        "summary",
        json.Array([
          part("summary_text", "step one"),
          part("summary_text", "step two"),
        ]),
      ),
      #("content", json.Array([part("text", "raw thought")])),
      #("encrypted_content", json.String("cipher-late")),
    ])
  let canonical_reasoning =
    reasoning_item(
      [
        part("summary_text", "step one"),
        part("summary_text", "step two"),
        part("reasoning_text", "raw thought"),
      ],
      "cipher-late",
    )
  let answer_item =
    put(
      text_item("completed", [part("output_text", "Done.")]),
      "phase",
      json.String("partial_answer"),
    )
  let transcript = [
    created(),
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #("item", initial_reasoning),
    ]),
    event("response.reasoning_summary_text.done", [
      #("text", json.String("step one")),
      ..summary_keys(0)
    ]),
    event("response.reasoning_summary_text.done", [
      #("text", json.String("step two")),
      ..summary_keys(1)
    ]),
    event("response.content_part.added", [
      #("part", part("text", "")),
      ..content_keys(0)
    ]),
    event("response.reasoning_text.delta", [
      #("delta", json.String("raw ")),
      ..content_keys(0)
    ]),
    event("response.output_item.done", [
      #("output_index", json.Int(0)),
      #("item", done_reasoning),
    ]),
    event("response.output_item.added", [
      #("output_index", json.Int(1)),
      #(
        "item",
        put(
          text_item("in_progress", []),
          "phase",
          json.String("partial_answer"),
        ),
      ),
    ]),
    event("response.reasoning_summary_part.added", [
      #("part", part("summary_text", "")),
      ..summary_keys(2)
    ]),
    event("response.reasoning_summary_text.delta", [
      #("delta", json.String("late draft")),
      ..summary_keys(2)
    ]),
    event("response.reasoning_summary_text.done", [
      #("text", json.String("late step")),
      ..summary_keys(2)
    ]),
    event("response.reasoning_summary_part.done", [
      #("part", part("summary_text", "late step")),
      ..summary_keys(2)
    ]),
    event("response.reasoning_text.delta", [
      #("delta", json.String("late raw")),
      ..content_keys(1)
    ]),
    event("response.reasoning_text.done", [
      #("text", json.String("late raw")),
      ..content_keys(1)
    ]),
    event("response.content_part.done", [
      #("part", part("text", "late raw")),
      ..content_keys(1)
    ]),
    event("response.content_part.added", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("part", part("output_text", "")),
    ]),
    event("response.output_text.delta", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("delta", json.String("Done.")),
    ]),
    event("response.output_text.done", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("text", json.String("Done.")),
    ]),
    event("response.content_part.done", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("part", part("output_text", "Done.")),
    ]),
    event("response.output_item.done", [
      #("output_index", json.Int(1)),
      #("item", answer_item),
    ]),
    event("response.reasoning_summary_text.done", [
      #("text", json.String("post-answer late step")),
      ..summary_keys(3)
    ]),
    event("response.completed", [
      #(
        "response",
        put(
          response("completed", [done_reasoning, answer_item]),
          "end_turn",
          json.Bool(False),
        ),
      ),
    ]),
  ]
  let events = run(transcript)
  let expected_deltas = [
    stream.Delta(stream.ThinkingDelta(0, "step one")),
    stream.Delta(stream.ThinkingDelta(1, "step two")),
    stream.Delta(stream.ThinkingDelta(2, "raw ")),
    stream.Delta(stream.ThinkingDelta(2, "thought")),
    stream.Delta(stream.TextDelta(3, "Done.")),
  ]
  assert list.take(events, list.length(expected_deltas)) == expected_deltas
  assert list.length(events) == list.length(expected_deltas) + 1
  let assistant = settled(events)
  let assert message.AssistantMessage(
    content: [
      message.AssistantThinking("step one", Some("cipher-late"), False),
      message.AssistantThinking("step two", None, False),
      message.AssistantThinking("raw thought", None, False),
      message.AssistantText("Done.", None),
    ],
    stop_reason: message.Stop,
    end_turn: Some(False),
    ..,
  ) = assistant
    as "late reasoning events are dropped and partial_answer with end_turn=false settles"
  let request =
    model.ProviderRequest(..fixture.request_for(resolved()), messages: [
      assistant,
    ])
  let assert Ok(replayed) =
    json.parse(responses_request.body(resolved(), request))
    as "replayed request is JSON"
  let assert Ok(input) = wire.array_field(replayed, "input")
    as "replayed request has input array"
  assert list.try_map(input, items.item)
    == list.try_map([canonical_reasoning, answer_item], items.item)

  // Interleaved empty cutoff preserves the reasoning item's initial block rank.
  let empty_cutoff = reasoning_item([], "cipher-empty")
  let interleaved_cutoff = [
    created(),
    event("response.output_item.added", [
      #("output_index", json.Int(0)),
      #(
        "item",
        json.Object([
          #("id", json.String("rs_fixture")),
          #("type", json.String("reasoning")),
        ]),
      ),
    ]),
    event("response.reasoning_summary_part.added", [
      #("part", part("summary_text", "")),
      ..summary_keys(0)
    ]),
    event("response.output_item.added", [
      #("output_index", json.Int(1)),
      #("item", text_item("in_progress", [])),
    ]),
    event("response.content_part.added", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("part", part("output_text", "")),
    ]),
    event("response.output_text.delta", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("delta", json.String("Done.")),
    ]),
    event("response.output_text.done", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("text", json.String("Done.")),
    ]),
    event("response.content_part.done", [
      #("output_index", json.Int(1)),
      #("item_id", json.String("msg_fixture")),
      #("content_index", json.Int(0)),
      #("part", part("output_text", "Done.")),
    ]),
    event("response.output_item.done", [
      #("output_index", json.Int(0)),
      #("item", empty_cutoff),
    ]),
    event("response.output_item.done", [
      #("output_index", json.Int(1)),
      #("item", text_item("completed", [part("output_text", "Done.")])),
    ]),
    completed([
      empty_cutoff,
      text_item("completed", [part("output_text", "Done.")]),
    ]),
  ]
  let assert message.AssistantMessage(
    content: [
      message.AssistantThinking("", Some("cipher-empty"), False),
      message.AssistantText("Done.", None),
    ],
    ..,
  ) = settled(run(interleaved_cutoff))
    as "cut-off empty reasoning retains its initial block position before later items"

  // Permanent budget_reached error is terminal across SSE and HTTP.
  let budget_error =
    json.Object([
      #("code", json.String("budget_reached")),
      #("message", json.String("secret-budget-canary")),
    ])
  let assert [stream.Failed(sse_budget, _)] =
    run([
      event("response.failed", [
        #("response", put(response("failed", []), "error", budget_error)),
      ]),
    ])
    as "budget_reached fails immediately"
  assert retry.classify(sse_budget) == retry.Terminal
  assert string.contains(stream.describe_error(sse_budget), "budget_reached")
  assert !string.contains(
    stream.describe_error(sse_budget),
    "secret-budget-canary",
  )

  // Wrong-namespace text deltas on a reasoning item or late events on a closed
  // message item still fail with MalformedStream.
  let wrong_kind_on_thought =
    failure_report(
      run([
        created(),
        event("response.output_item.added", [
          #("output_index", json.Int(0)),
          #("item", reasoning_item([], "")),
        ]),
        event("response.output_text.delta", [
          #("delta", json.String("wrong")),
          ..content_keys(0)
        ]),
      ]),
    )
  assert string.contains(wrong_kind_on_thought.context, "reason=text_part;")
  let late_on_closed_message =
    failure_report(
      run(
        list.append(list.take(text_events("Done.", "output_text"), 7), [
          event("response.output_text.delta", [
            #("delta", json.String("late")),
            ..keyed()
          ]),
        ]),
      ),
    )
  assert string.contains(late_on_closed_message.context, "reason=text_item;")
}

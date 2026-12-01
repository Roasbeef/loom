//// The typed form of the bounded summarizer: the provider's error beside the
//// failure, a timeout with none, and the closed label that is the only form
//// of the error a log may carry (protocol-change/135, section 9, "One
//// summarizer implementation").
////
//// A marker is planted in the key, the prompt and the provider's error
//// message. The label must hold none of them, and the key must not survive
//// into the failure text, because the gateway scrubs it.

import client/auxiliary
import core/accounting
import core/clock
import gleam/bit_array
import gleam/erlang/process
import gleam/list
import gleam/option
import gleam/string
import provider/gateway as provider_gateway
import provider/http
import provider/model
import provider/secret
import provider/stream
import support/provider as provider_test
import weft/state_machine as sm

const key_marker = "s2-requests-KEY-MARKER-1"

const prompt_marker = "s2-requests-PROMPT-MARKER-2"

const message_marker = "s2-requests-MESSAGE-MARKER-3"

type HeldControl {
  BeginHeld

  CancelHeld
}

fn target() -> model.ResolvedModel {
  model.ResolvedModel(
    provider: "fixture",
    model_id: "fixture-model",
    thinking: model.ThinkingOff,
    context_window: 100_000,
    max_output_tokens: 1000,
  )
}

fn gateway_over(transport: http.Transport) -> provider_gateway.Gateway {
  provider_gateway.new(
    transport:,
    secrets: secret.from_list([#("key", key_marker)]),
    clock: clock.fixed(1000),
  )
  |> provider_gateway.add_provider(provider_gateway.OpenAiCompatibleProvider(
    "fixture",
    "https://fixture.invalid",
    "key",
  ))
}

fn typed_over(transport: http.Transport, timeout_ms: Int) {
  auxiliary.typed_gateway_summarizer(
    gateway_over(transport),
    model.ForResolved(resolved: target()),
    timeout_ms:,
    max_output_tokens: option.None,
  )
}

fn plain_over(transport: http.Transport) -> auxiliary.Summarizer {
  auxiliary.gateway_summarizer(
    gateway_over(transport),
    model.ForResolved(resolved: target()),
    timeout_ms: 5000,
  )
}

fn refusing(status: Int, kind: String) -> http.Transport {
  provider_test.transport(fn(_request, events) {
    process.send(events, http.ResponseStatus(status, [#("retry-after", "9")]))
    process.send(
      events,
      http.ResponseChunk(bit_array.from_string(
        "{\"error\":{\"type\":\""
        <> kind
        <> "\",\"message\":\"reflects "
        <> message_marker
        <> " and "
        <> key_marker
        <> "\"}}",
      )),
    )
    process.send(events, http.ResponseEnd)
  })
}

// A transport that holds its response open until cancelled.
fn held() -> http.Transport {
  http.Transport(prepare_streaming: fn(_request, events) {
    let assert Ok(owner) =
      sm.new(Nil, Nil)
      |> sm.on_event(fn(_, _, event) {
        case event {
          BeginHeld -> {
            process.send(events, http.ResponseStatus(200, []))
            sm.keep(Nil)
          }
          CancelHeld -> {
            process.send(events, http.ResponseEnd)
            sm.stop()
          }
        }
      })
      |> sm.unlinked
      |> sm.start
      as "held transport starts parked"
    Ok(
      http.PreparedRequest(
        http.RunningRequest(owner.pid, fn() {
          process.send(owner.data, CancelHeld)
        }),
        fn() { process.send(owner.data, BeginHeld) },
      ),
    )
  })
}

pub fn the_typed_failure_carries_the_provider_error_test() {
  let typed = typed_over(refusing(429, "rate_limit_error"), 5000)
  let assert Error(failed) = typed.ask("p")
  let assert option.Some(wrapped) = failed.error

  // The gateway wraps the error in its failure context.
  let assert stream.HttpError(status: 429, retry_after_ms:, ..) =
    stream.underlying_error(wrapped)
  assert retry_after_ms == option.Some(9000)
}

pub fn the_string_form_is_the_typed_form_with_the_error_dropped_test() {
  let transport = refusing(503, "server_error")
  let assert Error(failed) = typed_over(transport, 5000).ask("p")
  let assert Error(plain) = plain_over(transport).ask("p")
  assert failed.failure.reason == plain.reason
  assert accounting.attempts(failed.failure.accounting)
    == accounting.attempts(plain.accounting)
}

pub fn a_timeout_has_no_provider_error_test() {
  let assert Error(failed) = typed_over(held(), 100).ask("p")
  assert failed.error == option.None
  assert failed.failure.reason == "the model did not answer inside the timeout"
  assert auxiliary.error_label(failed.error) == "kind=local"
}

pub fn a_dropped_stream_is_a_typed_disconnect_test() {
  let typed =
    typed_over(
      provider_test.transport(fn(_request, events) {
        process.send(events, http.ResponseStatus(200, []))
        process.send(events, http.ResponseEnd)
      }),
      5000,
    )
  let assert Error(failed) = typed.ask("p")
  assert auxiliary.error_label(failed.error) == "kind=disconnected"
}

pub fn the_log_label_holds_no_key_prompt_or_provider_text_test() {
  // A permanent code is in the fixed vocabulary and is shown; anything else
  // is `other`, and the message never appears.
  let typed = typed_over(refusing(401, "invalid_api_key"), 5000)
  let assert Error(failed) = typed.ask("ask about " <> prompt_marker)
  let label = auxiliary.error_label(failed.error)
  assert label
    == "kind=http status=401 type=invalid_api_key retry_after_ms=9000"

  let other = typed_over(refusing(503, "x " <> message_marker), 5000)
  let assert Error(failed_other) = other.ask("ask about " <> prompt_marker)
  let other_label = auxiliary.error_label(failed_other.error)
  assert other_label == "kind=http status=503 type=other retry_after_ms=9000"

  list.each([label, other_label], fn(text) {
    assert !string.contains(text, key_marker)
    assert !string.contains(text, prompt_marker)
    assert !string.contains(text, message_marker)
  })

  // The key is scrubbed from the failure text itself. The provider's own
  // message is part of `Failure.reason`, as it was before this change; the
  // log form is the label.
  assert !string.contains(failed.failure.reason, key_marker)
}

pub fn every_provider_error_has_a_closed_label_test() {
  let hostile = "hostile " <> key_marker <> prompt_marker <> message_marker
  let errors = [
    stream.ProviderCancelled,
    stream.CancellationUnconfirmed,
    stream.DrainProofLost,
    stream.TransportFailed(reason: hostile),
    stream.HttpError(
      status: 500,
      api_error_type: hostile,
      message: hostile,
      retry_after_ms: option.None,
    ),
    stream.StreamError(
      api_error_type: hostile,
      message: hostile,
      retry_after_ms: option.Some(5),
    ),
    stream.StreamDisconnected(context: hostile),
    stream.UnmappedStopReason(raw: hostile),
    stream.NoIdentity(role: hostile),
    stream.UnknownProvider(provider: hostile),
    stream.NoSecret(provider: hostile, secret_name: hostile),
  ]
  list.each(errors, fn(error) {
    let label = auxiliary.error_label(option.Some(error))
    assert string.starts_with(label, "kind=")
    assert !string.contains(label, "hostile")
    assert !string.contains(label, key_marker)
  })
}

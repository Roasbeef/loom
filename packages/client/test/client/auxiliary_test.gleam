//// The bounded summarizer, through the real gateway and real adapters with a
//// scripted transport.
////
//// These tests pin what `auxiliary.gateway_summarizer` does today for every
//// caller (the block summaries, the glance loop and the evaluation
//// reflection): the answer, the failure text, the retained accounting, the
//// timeout and its wait for drain, a killed caller, and cancellation. They
//// were written before the typed-error change and must keep passing after it,
//// because the string-failure form is a thin wrapper over the same code.

import client/auxiliary
import core/accounting
import core/clock
import core/message
import gleam/bit_array
import gleam/erlang/process
import gleam/string
import provider/gateway as provider_gateway
import provider/http
import provider/model
import provider/secret
import support/provider as provider_test
import weft/state_machine as sm

const key_marker = "s2-requests-KEY-MARKER-1"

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

fn summarizer(
  transport: http.Transport,
  timeout_ms: Int,
) -> auxiliary.Summarizer {
  auxiliary.gateway_summarizer(
    gateway_over(transport),
    model.ForResolved(resolved: target()),
    timeout_ms:,
  )
}

fn chunk(text: String) -> http.HttpEvent {
  http.ResponseChunk(bit_array.from_string(text))
}

fn answer_text() -> String {
  "data: {\"choices\":[{\"delta\":{\"content\":\"Side answer.\"},\"finish_reason\":null}]}\n\n"
  <> "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":3}}\n\n"
  <> "data: [DONE]\n\n"
}

fn cut_text() -> String {
  "data: {\"choices\":[{\"delta\":{\"content\":\"Cut.\"},\"finish_reason\":null}]}\n\n"
  <> "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":20}}\n\n"
  <> "data: [DONE]\n\n"
}

// --- answers -------------------------------------------------------------------

pub fn a_settled_answer_carries_text_usage_accounting_and_stop_test() {
  let sent = process.new_subject()
  let ask =
    summarizer(
      provider_test.transport(fn(request, events) {
        process.send(sent, request.body)
        process.send(events, http.ResponseStatus(200, []))
        process.send(events, chunk(answer_text()))
        process.send(events, http.ResponseEnd)
      }),
      5000,
    )
  let assert Ok(answer) = ask.ask("hello there")
  assert answer.text == "Side answer."
  assert answer.stop_reason == message.Stop
  assert answer.usage.input == 100
  assert answer.usage.output == 3
  assert accounting.attempts(answer.accounting) == 1
  assert accounting.total(answer.accounting).input == 100
  let assert Ok(body) = process.receive(sent, 1000)
  assert string.contains(body, "hello there")
}

pub fn an_answer_cut_at_the_limit_reports_length_test() {
  let ask =
    summarizer(
      provider_test.transport(fn(_request, events) {
        process.send(events, http.ResponseStatus(200, []))
        process.send(events, chunk(cut_text()))
        process.send(events, http.ResponseEnd)
      }),
      5000,
    )
  let assert Ok(answer) = ask.ask("p")
  assert answer.stop_reason == message.Length
  assert answer.text == "Cut."
}

// An answer that stopped at its cap is logged as cut, whatever its caller
// would have called it, and an answer that ended on its own keeps the
// caller's words. The cut answer here is the real one the gateway built.
pub fn an_unusable_answer_at_the_cap_says_it_was_cut_test() {
  let ask =
    summarizer(
      provider_test.transport(fn(_request, events) {
        process.send(events, http.ResponseStatus(200, []))
        process.send(events, chunk(cut_text()))
        process.send(events, http.ResponseEnd)
      }),
      5000,
    )
  let assert Ok(cut) = ask.ask("p")

  assert auxiliary.unusable(cut, "the summarizer's answer was empty")
    == "the summarizer's answer stopped at its output cap"
  assert auxiliary.unusable(
      auxiliary.Answer(..cut, stop_reason: message.Stop),
      "the summarizer's answer was empty",
    )
    == "the summarizer's answer was empty"
}

// --- failures ------------------------------------------------------------------

pub fn a_refusal_returns_the_described_error_and_its_accounting_test() {
  let ask =
    summarizer(
      provider_test.transport(fn(_request, events) {
        process.send(events, http.ResponseStatus(429, [#("retry-after", "7")]))
        process.send(
          events,
          chunk(
            "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}",
          ),
        )
        process.send(events, http.ResponseEnd)
      }),
      5000,
    )
  let assert Error(failure) = ask.ask("p")
  assert string.contains(failure.reason, "provider returned http 429")
  assert string.contains(failure.reason, "rate_limit_error")
  assert string.contains(failure.reason, "slow down")
  assert accounting.attempts(failure.accounting) == 1
}

pub fn a_dropped_stream_keeps_the_usage_reported_so_far_test() {
  let ask =
    summarizer(
      provider_test.transport(fn(_request, events) {
        process.send(events, http.ResponseStatus(200, []))
        process.send(
          events,
          chunk(
            "data: {\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":null}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":2}}\n\n",
          ),
        )
        process.send(events, http.ResponseEnd)
      }),
      5000,
    )
  let assert Error(failure) = ask.ask("p")
  assert string.contains(failure.reason, "disconnected")
  assert accounting.total(failure.accounting).input == 40
}

pub fn a_key_reflected_by_the_provider_is_scrubbed_from_the_failure_test() {
  let ask =
    summarizer(
      provider_test.transport(fn(_request, events) {
        process.send(events, http.ResponseStatus(401, []))
        process.send(
          events,
          chunk(
            "{\"error\":{\"type\":\"invalid_api_key\",\"message\":\"bad key "
            <> key_marker
            <> "\"}}",
          ),
        )
        process.send(events, http.ResponseEnd)
      }),
      5000,
    )
  let assert Error(failure) = ask.ask("p")
  assert string.contains(failure.reason, "http 401")
  assert !string.contains(failure.reason, key_marker)
}

// --- timeout, drain, killed caller, cancellation -------------------------------

type HeldControl {
  BeginHeld

  CancelHeld
}

// A transport that answers with a status line and then holds the response
// open until it is cancelled, as a real connection that goes quiet does. The
// owner exits normally on cancel, which is the drain proof the summarizer
// waits for.
fn held(started: process.Subject(Nil)) -> http.Transport {
  http.Transport(prepare_streaming: fn(_request, events) {
    let assert Ok(owner) =
      sm.new(Nil, Nil)
      |> sm.on_event(fn(_, _, event) {
        case event {
          BeginHeld -> {
            process.send(started, Nil)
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

pub fn a_timeout_waits_for_drain_and_names_the_timeout_test() {
  let started = process.new_subject()
  let ask = summarizer(held(started), 100)
  let assert Error(failure) = ask.ask("p")
  let assert Ok(Nil) = process.receive(started, 1000)
  assert failure.reason == "the model did not answer inside the timeout"

  // The same summarizer is usable again once the old subtree is gone.
  let assert Error(again) = ask.ask("p")
  assert again.reason == "the model did not answer inside the timeout"
}

pub fn a_caller_killed_mid_request_cancels_the_transport_test() {
  let owner_seen = process.new_subject()
  let ask =
    summarizer(
      provider_test.transport(fn(_request, events) {
        process.send(owner_seen, process.self())
        process.send(events, http.ResponseStatus(200, []))
        process.sleep(200)
        process.send(events, http.ResponseEnd)
      }),
      30_000,
    )
  let caller = process.spawn_unlinked(fn() { ask.ask("p") |> ignore })
  let assert Ok(owner) = process.receive(owner_seen, 2000)
  let monitor = process.monitor(owner)
  process.kill(caller)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(3000)
  let assert Ok(_down) = down
    as "the transport owner ends after its caller dies"
}

fn ignore(_value: a) -> Nil {
  Nil
}

pub fn a_lost_drain_proof_kills_the_caller_test() {
  // The owner dies abnormally after begin, so no proof of drain can exist.
  // The summarizer's contract is that its caller is killed rather than
  // allowed to issue the next billable request.
  let transport =
    http.Transport(prepare_streaming: fn(_request, _events) {
      let creator = process.self()
      let ready = process.new_subject()
      let owner =
        process.spawn_unlinked(fn() {
          let permit = process.new_subject()
          let creator_monitor = process.monitor(creator)
          process.send(ready, permit)
          let _go =
            process.new_selector()
            |> process.select_map(permit, fn(_nil) { Nil })
            |> process.select_specific_monitor(creator_monitor, fn(_down) {
              Nil
            })
            |> process.selector_receive_forever()
          process.kill(process.self())
        })
      let permit = process.receive_forever(ready)
      Ok(
        http.PreparedRequest(
          running: http.RunningRequest(owner:, cancel: fn() { Nil }),
          begin: fn() { process.send(permit, Nil) },
        ),
      )
    })
  let ask = summarizer(transport, 300)
  let outcome = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      let result = ask.ask("p")
      process.send(outcome, result)
    })
  let monitor = process.monitor(caller)
  let observed =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_down) { Died })
    |> process.select_map(outcome, fn(result) { Returned(result) })
    |> process.selector_receive(10_000)

  // Either the caller is killed or the terminal reports the lost proof
  // in-band; both are the contract, and the in-band text is pinned.
  case observed {
    Ok(Died) -> Nil
    Ok(Returned(Error(failure))) -> {
      assert string.starts_with(
        failure.reason,
        "provider ownership ended without proof of drain",
      )
    }
    Ok(Returned(Ok(_answer))) -> panic as "a lost proof must not settle"
    Error(Nil) -> panic as "the caller neither returned nor died"
  }
}

type Observed {
  Died
  Returned(Result(auxiliary.Answer, auxiliary.Failure))
}

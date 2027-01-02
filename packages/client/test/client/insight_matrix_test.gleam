//// The dialect matrix of protocol-change/135, "Dialect matrix (slice 2; fake
//// transports, no model named)".
////
//// Every row builds a catalogue entry for one dialect, resolves it with
//// `insight_route`, builds the gateway with `catalog.gateway` (the daemon's
//// own path), and drives the real adapter through a fake transport that
//// records the exact bytes it was sent. Nothing leaves the process, and no
//// fixture names a real model: identifiers are fixture words.
////
//// The replies are the dialect's own wire format, written here as text. A
//// number the adapter does not report is not guessed: the test reads what
//// the adapter produced and checks the rule against it.

import client/auxiliary
import client/catalog.{
  type Dialect, Anthropic, CapNotSent, CapSent, ClaudeAgent, CodexSubscription,
  Gemini, OpenAiCompatible, OpenAiResponses,
}
import client/claude_agent/dialogue
import client/insight_failure.{A, B, Terminal}
import client/insight_recipient
import client/insight_route
import client/insight_send
import core/accounting
import core/clock
import core/message
import core/usage_evidence
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import provider/gateway as provider_gateway
import provider/http
import provider/model
import provider/secret
import session_view/insight/progress
import session_view/insight/spend
import support/provider as provider_test
import weft/state_machine as sm

const key_marker = "s2-requests-MATRIX-KEY-1"

// The entry's own maximum, odd and under the insights cap, so the cap on the
// wire is the reserved number and a thinking budget of 8,192 cannot stand in.
const registered_max = 5113

// The prompt the insights machine would send; its byte count is the
// reservation's input part.
const prompt = "s2-requests-matrix prompt text"

type HeldControl {
  BeginHeld

  CancelHeld
}

/// What the fake provider does.
type Script {
  Answer(Reply)
  Refuse(status: Int, kind: String)
  LocalRefusal
  DisconnectBefore
  DisconnectDuring
  DisconnectAfter
  Silent
}

/// How an answer reports its usage.
type Reply {
  WithUsage

  /// Complete usage that also reports two reasoning tokens inside the three
  /// output tokens (the OpenAI-compatible and Responses adapters).
  WithReasoning

  /// Usage without the cache partition fields, which Anthropic and the
  /// OpenAI-compatible adapters read as partial evidence.
  PartialUsage
  NoUsage
  CutShort
  MalformedUsage
}

type Observed {
  Observed(
    result: Result(auxiliary.Answer, auxiliary.Typed),
    url: String,
    body: String,
    reservation: spend.Reservation,
  )
}

fn dialects() -> List(Dialect) {
  let all = [
    Anthropic,
    OpenAiCompatible,
    OpenAiResponses,
    Gemini,
    CodexSubscription(profile: "default"),
    ClaudeAgent(command: ["agent"]),
  ]
  list.each(all, fn(dialect) {
    case dialect {
      Anthropic
      | ClaudeAgent(command: _)
      | OpenAiCompatible
      | OpenAiResponses
      | Gemini
      | CodexSubscription(profile: _) -> Nil
    }
  })
  all
}

// --- the catalogue and the gateway ------------------------------------------------

fn catalogue_text(dialect: Dialect) -> String {
  catalogue_with(dialect, registered_max)
}

// What the bridge tells an agent for a request: its words, as the opening
// prompt, and its limit, which travels in the agent's environment.
fn told(request: model.ProviderRequest) -> String {
  string.inspect(dialogue.plain(dialogue.opening(request.messages)))
  <> string.inspect(request.max_output_tokens)
}

// The catalogue with an entry whose own maximum output is `maximum`.
fn catalogue_with(dialect: Dialect, maximum: Int) -> String {
  let common =
    "model_id = \"fixture-model\"\ncontext_window = 100000\n"
    <> "max_output_tokens = "
    <> int.to_string(maximum)
    <> "\n"
  let body = case dialect {
    ClaudeAgent(command: _) ->
      "dialect = \"claude-agent\"\ncommand = [\"agent\"]\n"
      <> "api_key_env = \"KEY\"\n"
    Anthropic ->
      "dialect = \"anthropic\"\nbase_url = \"https://fixture-a.invalid\"\n"
      <> "api_key_env = \"KEY\"\n"
    OpenAiCompatible ->
      "dialect = \"openai\"\nbase_url = \"https://fixture-o.invalid/v1\"\n"
      <> "api_key_env = \"KEY\"\n"
    OpenAiResponses ->
      "dialect = \"openai-responses\"\n"
      <> "auth = \"api-key\"\nbase_url = \"https://fixture-r.invalid/v1\"\napi_key_env = \"KEY\"\n"
    Gemini ->
      "dialect = \"gemini\"\nbase_url = \"https://fixture-g.invalid/v1beta\"\n"
      <> "api_key_env = \"KEY\"\n"
    CodexSubscription(profile:) ->
      "dialect = \"codex-subscription\"\nauth = \"codex\"\nprofile = \""
      <> profile
      <> "\"\n"
  }
  "[models.fixture]\n"
  <> body
  <> common
  <> "\n[roles]\nmain = [\"fixture\"]\n"
  <> "summarize = [\"fixture\"]\n"
}

fn route_for(dialect: Dialect) -> insight_route.Route {
  route_with(dialect, registered_max)
}

fn route_with(dialect: Dialect, maximum: Int) -> insight_route.Route {
  let assert Ok(parsed) = catalog.parse(catalogue_with(dialect, maximum))
  let assert Ok(route) = insight_route.resolve(parsed, None)
  route
}

fn gateway_with(
  dialect: Dialect,
  maximum: Int,
  transport: http.Transport,
) -> provider_gateway.Gateway {
  let assert Ok(parsed) = catalog.parse(catalogue_with(dialect, maximum))
  let gateway =
    catalog.gateway(
      parsed,
      transport:,
      secrets: secret.from_list([#("KEY", key_marker)]),
      clock: clock.fixed(1000),
    )
  case dialect {
    CodexSubscription(profile: _) ->
      provider_gateway.with_codex_transport(
        gateway,
        provider_gateway.CodexTransport(
          prepare_streaming: fn(_profile, request, events) {
            transport.prepare_streaming(request, events)
          },
        ),
      )
    ClaudeAgent(command: _) ->
      provider_gateway.with_agent_transport(
        gateway,
        provider_gateway.AgentTransport(
          prepare_streaming: fn(_launch, _target, request, events) {
            transport.prepare_streaming(
              http.HttpRequest("POST", "/agent", [], told(request)),
              events,
            )
          },
        ),
      )
    Anthropic | OpenAiCompatible | OpenAiResponses | Gemini -> gateway
  }
}

// --- the replies, in each dialect's wire format -----------------------------------

fn sse(name: String, data: String) -> String {
  "event: " <> name <> "\ndata: " <> data <> "\n\n"
}

fn data(payload: String) -> String {
  "data: " <> payload <> "\n\n"
}

// Usage text for a reply: complete usage of 100 in and 3 out, none, or a
// field of the wrong type.
fn usage_fields(reply: Reply, complete: String, malformed: String) -> String {
  case reply {
    WithUsage | CutShort | PartialUsage | WithReasoning -> complete
    NoUsage -> ""
    MalformedUsage -> malformed
  }
}

fn answer_text(dialect: Dialect, reply: Reply) -> String {
  let cut = reply == CutShort
  case dialect {
    Anthropic | ClaudeAgent(command: _) -> {
      let start_usage =
        usage_fields(
          reply,
          case reply {
            PartialUsage ->
              ",\"usage\":{\"input_tokens\":100,\"output_tokens\":1}"
            _ ->
              ",\"usage\":{\"input_tokens\":100,\"output_tokens\":1,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}"
          },
          ",\"usage\":{\"input_tokens\":\"many\",\"output_tokens\":-4}",
        )
      let delta_usage =
        usage_fields(
          reply,
          ",\"usage\":{\"output_tokens\":3}",
          ",\"usage\":{\"output_tokens\":\"few\"}",
        )
      let stop = case cut {
        True -> "max_tokens"
        False -> "end_turn"
      }
      sse(
        "message_start",
        "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\","
          <> "\"role\":\"assistant\",\"model\":\"fixture-model\",\"content\":[],"
          <> "\"stop_reason\":null"
          <> start_usage
          <> "}}",
      )
      <> sse(
        "content_block_start",
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
      )
      <> sse(
        "content_block_delta",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Answer.\"}}",
      )
      <> sse(
        "content_block_stop",
        "{\"type\":\"content_block_stop\",\"index\":0}",
      )
      <> sse(
        "message_delta",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\""
          <> stop
          <> "\",\"stop_sequence\":null}"
          <> delta_usage
          <> "}",
      )
      <> sse("message_stop", "{\"type\":\"message_stop\"}")
    }
    OpenAiCompatible -> {
      let usage =
        usage_fields(
          reply,
          case reply {
            PartialUsage ->
              ",\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":3}"
            _ ->
              ",\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":3,\"prompt_tokens_details\":{\"cached_tokens\":0}"
              <> case reply {
                WithReasoning ->
                  ",\"completion_tokens_details\":{\"reasoning_tokens\":2}}"
                _ -> "}"
              }
          },
          ",\"usage\":{\"prompt_tokens\":\"many\",\"completion_tokens\":-4}",
        )
      let finish = case cut {
        True -> "length"
        False -> "stop"
      }
      data(
        "{\"choices\":[{\"delta\":{\"content\":\"Answer.\"},\"finish_reason\":null}]}",
      )
      <> data(
        "{\"choices\":[{\"delta\":{},\"finish_reason\":\""
        <> finish
        <> "\"}]"
        <> usage
        <> "}",
      )
      <> data("[DONE]")
    }
    Gemini -> {
      let usage =
        usage_fields(
          reply,
          ",\"usageMetadata\":{\"promptTokenCount\":100,\"cachedContentTokenCount\":0,\"candidatesTokenCount\":3,\"totalTokenCount\":103}",
          ",\"usageMetadata\":{\"promptTokenCount\":\"many\",\"candidatesTokenCount\":-4}",
        )
      let finish = case cut {
        True -> "MAX_TOKENS"
        False -> "STOP"
      }
      data(
        "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Answer.\"}],\"role\":\"model\"},\"finishReason\":\""
        <> finish
        <> "\",\"index\":0}]"
        <> usage
        <> ",\"modelVersion\":\"fixture-model\",\"responseId\":\"r1\"}",
      )
    }
    OpenAiResponses | CodexSubscription(profile: _) -> {
      let usage =
        usage_fields(
          reply,
          ",\"usage\":{\"input_tokens\":100,\"output_tokens\":3,\"total_tokens\":103,\"input_tokens_details\":{\"cached_tokens\":0,\"cache_write_tokens\":0}"
            <> case reply {
            WithReasoning ->
              ",\"output_tokens_details\":{\"reasoning_tokens\":2}}"
            _ -> "}"
          },
          ",\"usage\":{\"input_tokens\":\"many\",\"output_tokens\":-4}",
        )
      let #(kind, status, details) = case cut {
        True -> #(
          "response.incomplete",
          "incomplete",
          ",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}",
        )
        False -> #("response.completed", "completed", "")
      }
      sse(
        "response.created",
        "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"model\":\"fixture-model\",\"status\":\"in_progress\",\"output\":[]}}",
      )
      <> sse(
        kind,
        "{\"type\":\""
          <> kind
          <> "\",\"response\":{\"id\":\"resp_1\",\"model\":\"fixture-model\",\"status\":\""
          <> status
          <> "\",\"error\":null,\"output\":[]"
          <> details
          <> usage
          <> "}}",
      )
    }
  }
}

fn error_body(kind: String) -> String {
  "{\"error\":{\"type\":\"" <> kind <> "\",\"message\":\"reflected text\"}}"
}

fn chunk(text: String) -> http.HttpEvent {
  http.ResponseChunk(bit_array.from_string(text))
}

fn partial_text(dialect: Dialect) -> String {
  // The first events of an answer, stopping before any event that carries a
  // stop reason or a terminal.
  case dialect {
    Gemini ->
      data(
        "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Ans\"}],\"role\":\"model\"},\"index\":0}]}",
      )
    Anthropic | ClaudeAgent(command: _) ->
      first_events(answer_text(dialect, WithUsage), 3)
    OpenAiCompatible | OpenAiResponses | CodexSubscription(profile: _) ->
      first_events(answer_text(dialect, WithUsage), 1)
  }
}

fn first_events(text: String, count: Int) -> String {
  let events = string.split(text, "\n\n") |> list.filter(fn(e) { e != "" })
  string.join(list.take(events, count), "\n\n") <> "\n\n"
}

fn replay(
  dialect: Dialect,
  script: Script,
  sent: process.Subject(#(String, String)),
) -> fn(http.HttpRequest, process.Subject(http.HttpEvent)) -> Nil {
  fn(request: http.HttpRequest, events: process.Subject(http.HttpEvent)) {
    process.send(sent, #(request.url, request.body))
    case script {
      Answer(reply) -> {
        process.send(events, http.ResponseStatus(200, []))
        process.send(events, chunk(answer_text(dialect, reply)))
        process.send(events, http.ResponseEnd)
      }
      Refuse(status:, kind:) -> {
        process.send(events, http.ResponseStatus(status, []))
        process.send(events, chunk(error_body(kind)))
        process.send(events, http.ResponseEnd)
      }
      LocalRefusal ->
        process.send(
          events,
          http.RequestRefused(403, bit_array.from_string("refused locally")),
        )
      DisconnectBefore ->
        process.send(events, http.RequestFailed("connection reset"))
      DisconnectDuring -> {
        process.send(events, http.ResponseStatus(200, []))
        process.send(events, chunk(partial_text(dialect)))
        process.send(events, http.RequestFailed("connection reset"))
      }
      DisconnectAfter -> {
        // The whole answer arrives, then the connection dies before the
        // terminal byte the adapter waits for.
        process.send(events, http.ResponseStatus(200, []))
        process.send(events, chunk(without_end(dialect)))
        process.send(events, http.RequestFailed("connection reset"))
      }
      Silent -> Nil
    }
  }
}

// The answer as delivered when the connection dies after it: every event but
// the last, except for a dialect whose whole answer is one event.
fn without_end(dialect: Dialect) -> String {
  let whole = answer_text(dialect, WithUsage)
  case dialect {
    Gemini -> whole
    Anthropic
    | ClaudeAgent(command: _)
    | OpenAiCompatible
    | OpenAiResponses
    | CodexSubscription(profile: _) -> {
      let events = string.split(whole, "\n\n") |> list.filter(fn(e) { e != "" })
      first_events(whole, list.length(events) - 1)
    }
  }
}

fn held(sent: process.Subject(#(String, String))) -> http.Transport {
  http.Transport(prepare_streaming: fn(request, events) {
    let assert Ok(owner) =
      sm.new(Nil, Nil)
      |> sm.on_event(fn(_, _, event) {
        case event {
          BeginHeld -> {
            process.send(sent, #(request.url, request.body))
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

// The limits a session starts with where a cap is sent, which every reservation
// below fits under.
const limits = spend.Limits(450_000, 150_000)

// The reservation `insight_send` makes for the prompt on `route`, under the
// extraction share and nothing held.
fn reserved_for(route: insight_route.Route) -> insight_send.Held {
  let assert Ok(held) =
    insight_send.reserve(
      progress.no_spend,
      limits,
      spend.Extraction,
      route,
      prompt,
    )
  held
}

fn drive(dialect: Dialect, script: Script) -> Observed {
  drive_with(dialect, script, registered_max)
}

fn drive_with(dialect: Dialect, script: Script, maximum: Int) -> Observed {
  let sent = process.new_subject()
  let route = route_with(dialect, maximum)
  let transport = case script {
    Silent -> held(sent)
    _ -> provider_test.transport(replay(dialect, script, sent))
  }

  // The cap the request sends and the number reserved come from one value.
  let held = reserved_for(route)
  let reservation = insight_send.reservation(held)
  let result =
    insight_send.send(
      gateway_with(dialect, maximum, transport),
      held,
      timeout_ms: case script {
        Silent -> 150
        _ -> 5000
      },
    )
  let #(url, body) = case process.receive(sent, 1000) {
    Ok(wire) -> wire
    Error(Nil) -> #("", "")
  }
  Observed(result:, url:, body:, reservation:)
}

// --- helpers over an observation ---------------------------------------------------

fn name(dialect: Dialect) -> String {
  catalog.dialect_to_string(dialect)
}

fn answered(observed: Observed) -> auxiliary.Answer {
  let assert Ok(answer) = observed.result as "the request settled"
  answer
}

fn assessed(observed: Observed) -> insight_failure.Assessment {
  let assert Error(failed) = observed.result as "the request failed (settled?)"
  insight_failure.assess(failed.error, failed.failure.accounting)
}

// What the extraction share is charged when the request ended as `attempt`,
// which `spend` works out from the reservation the request was sent under.
fn charged(observed: Observed, attempt: spend.Attempt) -> Int {
  charged_under(observed.reservation, attempt)
}

// The same, for a reservation made on its own.
fn charged_under(held: spend.Reservation, attempt: spend.Attempt) -> Int {
  let assert Ok(done) = spend.settle(spend.stored(held), held, attempt)
    as "the reservation is held by the spend that stored it"
  done.extract
}

// The tokens the request was reserved for.
fn tokens_of(observed: Observed) -> Int {
  spend.tokens(observed.reservation)
}

fn each_dialect(check: fn(Dialect) -> Nil) -> Nil {
  list.each(dialects(), check)
}

// --- (a) the cap on the wire ----------------------------------------------------------

pub fn the_request_carries_the_cap_exactly_when_the_catalogue_says_test() {
  // An entry whose own maximum is above the insights cap is sent the cap and
  // never its own maximum.
  each_dialect(fn(dialect) {
    let observed = drive_with(dialect, Answer(WithUsage), 31_111)
    assert observed.body != "" as name(dialect)
    assert !string.contains(observed.body, "31111") as name(dialect)
    case catalog.output_cap(dialect) {
      CapSent -> {
        assert string.contains(observed.body, "8192") as name(dialect)
      }
      CapNotSent -> {
        assert !string.contains(observed.body, "8192") as name(dialect)
      }
    }
  })

  // An entry whose maximum is below the cap is sent its own, smaller number.
  each_dialect(fn(dialect) {
    let observed = drive(dialect, Answer(WithUsage))
    let carried = string.contains(observed.body, "5113")
    assert observed.body != "" as name(dialect)
    assert !string.contains(observed.body, "8192")
    case catalog.output_cap(dialect) {
      CapSent -> {
        assert carried
      }
      CapNotSent -> {
        assert !carried
      }
    }
  })
}

// The reservation `insight_send` makes on `route` in `share`.
fn reserved_in(
  route: insight_route.Route,
  share: spend.Share,
) -> insight_send.Held {
  let assert Ok(held) =
    insight_send.reserve(progress.no_spend, limits, share, route, prompt)
  held
}

// The request body for the route and prompt `held` was made for, through the
// one function that sends an insights request.
fn body_sent_under(
  dialect: Dialect,
  maximum: Int,
  held: insight_send.Held,
) -> String {
  let sent = process.new_subject()
  let transport =
    provider_test.transport(replay(dialect, Answer(WithUsage), sent))
  let assert Ok(_) =
    insight_send.send(
      gateway_with(dialect, maximum, transport),
      held,
      timeout_ms: 5000,
    )
  let assert Ok(#(_url, body)) = process.receive(sent, 1000)
  body
}

pub fn the_body_carries_exactly_the_reservations_send_limit_test() {
  // Entry maximums above, at and below each share's cap, with numbers that
  // appear nowhere else in a body.
  let cases = [
    #(spend.Extraction, 31_111, 8192),
    #(spend.Extraction, 7001, 7001),
    #(spend.Extraction, 3001, 3001),
    #(spend.Briefs, 31_111, 16_384),
    #(spend.Briefs, 3001, 3001),
    #(spend.Briefs, 2501, 2501),
  ]

  each_dialect(fn(dialect) {
    list.each(cases, fn(row) {
      let #(share, maximum, expected) = row
      let route = route_with(dialect, maximum)
      let kept = reserved_in(route, share)
      let held = insight_send.reservation(kept)
      let body = body_sent_under(dialect, maximum, kept)

      case spend.send_limit(held) {
        Some(sent) -> {
          // The reservation holds the smaller number and the body carries it.
          assert catalog.output_cap(dialect) == CapSent as name(dialect)
          assert sent == expected as name(dialect)
          assert string.contains(body, int.to_string(sent)) as name(dialect)
          assert maximum == expected
            || !string.contains(body, int.to_string(maximum))
            as name(dialect)
        }
        None -> {
          // A dialect with no cap sends no number: neither the share's cap
          // nor the entry's maximum is in the body.
          assert catalog.output_cap(dialect) == CapNotSent as name(dialect)
          assert !string.contains(body, int.to_string(maximum)) as name(dialect)
          assert expected == 4096
            || !string.contains(body, int.to_string(expected))
            as name(dialect)
        }
      }
    })
  })
}

pub fn the_prompt_on_the_wire_is_the_prompt_that_was_reserved_test() {
  // The prompt is plain text that JSON writes as it is. The quotes around it
  // show that it is a whole JSON string, so nothing was added before or after
  // it.
  each_dialect(fn(dialect) {
    let route = route_for(dialect)
    let body = body_sent_under(dialect, registered_max, reserved_for(route))
    assert string.contains(body, "\"" <> prompt <> "\"") as name(dialect)
  })
}

pub fn an_estimate_reserves_the_maximum_and_sends_no_cap_test() {
  let route = route_with(CodexSubscription(profile: "default"), 31_111)
  let kept = reserved_in(route, spend.Extraction)
  let held = insight_send.reservation(kept)

  // The reservation holds the entry's whole maximum, as an estimate, and the
  // body carries no number for it.
  assert spend.tokens(held) == string.byte_size(prompt) + 1024 + 31_111
  assert spend.basis(held) == spend.Estimate
  assert spend.send_limit(held) == None
  let body =
    body_sent_under(CodexSubscription(profile: "default"), 31_111, kept)
  assert !string.contains(body, "31111")
  assert !string.contains(body, "8192")
}

// --- (b) the reservation and its basis --------------------------------------------------

pub fn the_reservation_uses_the_cap_or_the_entrys_maximum_test() {
  each_dialect(fn(dialect) {
    let route = route_for(dialect)
    let reserved = insight_send.reservation(reserved_for(route))

    // The output part is the entry's maximum either way, since it is below
    // the cap; only where a cap is sent is it the number on the wire.
    assert spend.tokens(reserved)
      == string.byte_size(prompt) + 1024 + registered_max
    case route.cap {
      CapSent -> {
        assert spend.basis(reserved) == spend.Enforced
        assert spend.send_limit(reserved) == Some(registered_max)
      }
      CapNotSent -> {
        assert spend.basis(reserved) == spend.Estimate
        assert spend.send_limit(reserved) == None
      }
    }
  })
}

// --- (c) usage: reported, partial, none, malformed -----------------------------------------

pub fn a_reply_with_usage_is_charged_as_reported_test() {
  each_dialect(fn(dialect) {
    let observed = drive(dialect, Answer(WithUsage))
    let answer = answered(observed)
    assert answer.stop_reason == message.Stop
    assert answer.text != ""
      || dialect == OpenAiResponses
      || dialect == CodexSubscription(profile: "default")
    let attempt = insight_failure.settled(answer.accounting)
    let assert spend.Answered(spend.Complete(_)) = attempt
    assert charged(observed, attempt) == 103 as name(dialect)
  })
}

pub fn a_reply_with_no_usage_is_charged_the_reservation_test() {
  each_dialect(fn(dialect) {
    let observed = drive(dialect, Answer(NoUsage))
    let answer = answered(observed)
    let attempt = insight_failure.settled(answer.accounting)
    let assert spend.Answered(_) = attempt
    assert charged(observed, attempt) == tokens_of(observed)
  })
}

pub fn malformed_usage_is_never_charged_below_what_the_evidence_vouches_test() {
  each_dialect(fn(dialect) {
    let observed = drive(dialect, Answer(MalformedUsage))
    case observed.result {
      Ok(answer) -> {
        // Settled: the charge is the reservation unless the adapter marks
        // the figure complete, and a complete figure is never negative.
        let charge =
          charged(observed, insight_failure.settled(answer.accounting))
        assert charge >= 0
        let usage = accounting.total(answer.accounting)
        assert usage.input >= 0
        assert usage.output >= 0
      }
      Error(_) -> {
        // A refused reply is a failure the class table already covers.
        let found = assessed(observed)
        assert charged(observed, found.attempt) >= 0
      }
    }
  })
}

pub fn usage_without_cache_detail_is_charged_the_larger_test() {
  // Anthropic and the OpenAI-compatible adapter keep partial evidence when
  // the cache partition is missing, so the charge is the reservation and
  // never the bare 103 the provider's totals alone would suggest.
  list.each([Anthropic, OpenAiCompatible], fn(dialect) {
    let observed = drive(dialect, Answer(PartialUsage))
    let answer = answered(observed)
    let attempt = insight_failure.settled(answer.accounting)
    let assert spend.Answered(spend.Partial(_)) = attempt
    assert charged(observed, attempt) == tokens_of(observed) as name(dialect)
  })
}

// --- (d) a reasoning figure is not charged twice --------------------------------------------

pub fn the_charge_is_the_larger_of_the_total_and_the_buckets_test() {
  // The rule counts `max(total_tokens, input + output + cache_read +
  // cache_write)`: a reasoning figure is a subset of output, so it is in none
  // of the terms. The adapters' fixtures above report no reasoning figure.
  let usage =
    message.Usage(
      ..accounting.zero_usage(),
      input: 1,
      output: 2,
      reasoning: Some(2),
      total_tokens: 3,
    )
  assert insight_failure.settled(accounting.from_usage(usage))
    == spend.Answered(spend.Partial(spend.Usage(1, 2, 0, 0, 3)))

  // Marked complete, the same counts are charged as 3, never 5.
  let complete =
    message.Usage(
      ..usage,
      evidence: usage_evidence.reported(usage_evidence.Api),
    )
  let attempt = insight_failure.settled(accounting.from_usage(complete))
  assert attempt == spend.Answered(spend.Complete(spend.Usage(1, 2, 0, 0, 3)))
  assert charged_under(
      insight_send.reservation(reserved_for(route_for(Anthropic))),
      attempt,
    )
    == 3
}

pub fn a_reasoning_figure_is_not_charged_twice_through_the_adapters_test() {
  list.each([OpenAiCompatible, OpenAiResponses], fn(dialect) {
    let observed = drive(dialect, Answer(WithReasoning))
    let answer = answered(observed)
    let usage = accounting.total(answer.accounting)
    assert usage.reasoning == Some(2) as name(dialect)
    let attempt = insight_failure.settled(answer.accounting)
    let assert spend.Answered(spend.Complete(_)) = attempt
    assert charged(observed, attempt) == 103 as name(dialect)
  })
}

// --- (e) a Length stop ----------------------------------------------------------------------

pub fn a_cut_short_answer_reports_length_and_keeps_its_usage_test() {
  each_dialect(fn(dialect) {
    let observed = drive(dialect, Answer(CutShort))
    let answer = answered(observed)
    assert answer.stop_reason == message.Length
    let attempt = insight_failure.settled(answer.accounting)
    let assert spend.Answered(spend.Complete(_)) = attempt
    assert charged(observed, attempt) == 103 as name(dialect)
  })
}

// --- (f) the failure outcomes, the same for every dialect ----------------------------------------

fn expect(dialect: Dialect, script: Script, class: insight_failure.Class) {
  let observed = drive(dialect, script)
  let found = assessed(observed)
  assert found.class == class as name(dialect)
  found
}

pub fn status_lines_that_say_try_later_are_class_a_and_free_test() {
  each_dialect(fn(dialect) {
    let too_many = expect(dialect, Refuse(429, "rate_limit_error"), A)
    assert too_many.attempt == spend.Rejected
    let timed = expect(dialect, Refuse(408, "timeout_error"), A)
    assert timed.attempt == spend.Rejected
  })
}

pub fn permanent_status_lines_are_terminal_and_free_test() {
  each_dialect(fn(dialect) {
    let bad = expect(dialect, Refuse(400, "invalid_request_error"), Terminal)
    assert bad.attempt == spend.Rejected
    let denied = expect(dialect, Refuse(401, "authentication_error"), Terminal)
    assert denied.attempt == spend.Rejected
  })
}

pub fn a_5xx_is_class_b_and_charged_the_larger_test() {
  each_dialect(fn(dialect) {
    let observed = drive(dialect, Refuse(503, "server_error"))
    let down = assessed(observed)
    assert down.class == B as name(dialect)
    let assert spend.Lost(_) = down.attempt
    assert charged(observed, down.attempt) == tokens_of(observed)
  })
}

pub fn a_local_refusal_is_class_a_and_free_test() {
  each_dialect(fn(dialect) {
    let refused = expect(dialect, LocalRefusal, A)
    assert refused.attempt == spend.Rejected
  })
}

pub fn disconnects_are_class_b_and_charged_the_larger_test() {
  each_dialect(fn(dialect) {
    list.each([DisconnectBefore, DisconnectDuring, DisconnectAfter], fn(script) {
      let observed = drive(dialect, script)
      let found = case observed.result {
        Ok(_) -> panic as { name(dialect) <> " settled after a disconnect" }
        Error(_) -> assessed(observed)
      }
      assert found.class == B as name(dialect)
      let assert spend.Lost(_) = found.attempt
      assert charged(observed, found.attempt) >= tokens_of(observed)
    })
  })
}

pub fn a_timeout_is_class_b_with_no_provider_error_test() {
  each_dialect(fn(dialect) {
    let observed = drive(dialect, Silent)
    let assert Error(failed) = observed.result
    assert failed.error == None as name(dialect)
    let found = assessed(observed)
    assert found.class == B
    let assert spend.Lost(_) = found.attempt
    assert charged(observed, found.attempt) == tokens_of(observed)
  })
}

// --- (g) the recipient ---------------------------------------------------------------------------

pub fn each_dialects_recipient_and_words_are_its_own_test() {
  let phrases = [
    #(Anthropic, "Anthropic API at https://fixture-a.invalid"),
    #(OpenAiCompatible, "OpenAI-compatible API at https://fixture-o.invalid/v1"),
    #(OpenAiResponses, "OpenAI Responses API at https://fixture-r.invalid/v1"),
    #(Gemini, "Gemini API at https://fixture-g.invalid/v1beta"),
  ]
  list.each(phrases, fn(pair) {
    let route = route_for(pair.0)
    assert string.starts_with(insight_route.words(route), pair.1)
    assert string.contains(
      insight_route.words(route),
      "model \"fixture-model\"",
    )
    assert route.recipient.key_name == Some("KEY")
    assert route.recipient.profile == None
  })
  let codex = route_for(CodexSubscription(profile: "default"))
  assert insight_route.words(codex)
    == "your ChatGPT subscription, profile \"default\", model \"fixture-model\""
  assert codex.recipient.host == ""
}

pub fn no_two_dialects_share_a_recipient_test() {
  let recipients = list.map(dialects(), fn(d) { route_for(d).recipient })
  list.each(recipients, fn(a) {
    let same = list.count(recipients, fn(b) { insight_recipient.same(a, b) })
    assert same == 1
  })
}

// --- (h) no real model is named --------------------------------------------------------------------

pub fn no_fixture_names_a_real_model_test() {
  each_dialect(fn(dialect) {
    // A Claude agent's dialect has the vendor's name in it, which isn't a
    // model's.
    let text =
      string.lowercase(catalogue_text(dialect))
      |> string.replace("\"claude-agent\"", "")
    list.each(
      ["claude", "gpt", "gemini-", "glm", "kimi", "llama", "o1", "o3", "sonnet"],
      fn(real) {
        assert !string.contains(text, real)
      },
    )
  })
}

pub fn the_key_never_appears_in_a_failure_or_a_label_test() {
  each_dialect(fn(dialect) {
    let observed = drive(dialect, Refuse(401, "authentication_error"))
    let assert Error(failed) = observed.result
    assert !string.contains(failed.failure.reason, key_marker)
    assert !string.contains(auxiliary.error_label(failed.error), key_marker)
  })
}

// --- the recipient is the address the adapter really sends to -----------------------

fn default_base(dialect: Dialect) -> String {
  case dialect {
    Anthropic -> "https://fixture-a.invalid"
    OpenAiCompatible -> "https://fixture-o.invalid/v1"
    OpenAiResponses -> "https://fixture-r.invalid/v1"
    Gemini -> "https://fixture-g.invalid/v1beta"
    CodexSubscription(profile: _) | ClaudeAgent(command: _) -> ""
  }
}

// The recipient of an entry written with `base`, and the URL the real adapter
// puts on the request for it.
fn sent_to(
  dialect: Dialect,
  base: String,
) -> #(insight_recipient.Recipient, String) {
  let text =
    string.replace(catalogue_text(dialect), default_base(dialect), base)
  let assert Ok(parsed) = catalog.parse(text)
  let assert Ok(route) = insight_route.resolve(parsed, None)
  let sent = process.new_subject()
  let transport =
    provider_test.transport(replay(dialect, Answer(WithUsage), sent))
  let gateway =
    catalog.gateway(
      parsed,
      transport:,
      secrets: secret.from_list([#("KEY", key_marker)]),
      clock: clock.fixed(1000),
    )
  let assert Ok(_answer) =
    insight_send.send(gateway, reserved_for(route), timeout_ms: 5000)
  let assert Ok(#(url, _body)) = process.receive(sent, 1000)
  #(route.recipient, url)
}

fn addressed() -> List(Dialect) {
  [Anthropic, OpenAiCompatible, OpenAiResponses, Gemini]
}

pub fn the_request_url_starts_with_the_recipients_address_test() {
  list.each(addressed(), fn(dialect) {
    list.each(
      [
        "https://h.invalid/a/b",
        "https://h.invalid:8443/a/b",
        "http://h.invalid",
      ],
      fn(base) {
        let #(recipient, url) = sent_to(dialect, base)
        assert string.starts_with(url, insight_recipient.address(recipient))
          as name(dialect)
      },
    )
  })
}

pub fn a_repeated_slash_is_sent_and_so_is_a_different_recipient_test() {
  list.each(addressed(), fn(dialect) {
    let #(single, single_url) = sent_to(dialect, "https://h.invalid/a/b")
    let #(double, double_url) = sent_to(dialect, "https://h.invalid/a//b")
    assert single_url != double_url as name(dialect)
    assert !insight_recipient.same(single, double)
    assert string.starts_with(double_url, "https://h.invalid/a//b")
  })
}

pub fn the_catalogue_strips_a_trailing_slash_before_anything_is_sent_test() {
  list.each(addressed(), fn(dialect) {
    let #(plain, plain_url) = sent_to(dialect, "https://h.invalid/v1")
    let #(slashed, slashed_url) = sent_to(dialect, "https://h.invalid/v1/")
    assert plain_url == slashed_url as name(dialect)
    assert insight_recipient.same(plain, slashed)
  })
}

pub fn a_trailing_dot_host_is_sent_as_written_and_is_another_recipient_test() {
  list.each(addressed(), fn(dialect) {
    let #(bare, bare_url) = sent_to(dialect, "https://h.invalid/v1")
    let #(dotted, dotted_url) = sent_to(dialect, "https://h.invalid./v1")
    assert string.starts_with(dotted_url, "https://h.invalid./v1")
      as name(dialect)
    assert bare_url != dotted_url
    assert !insight_recipient.same(bare, dotted)
  })
}

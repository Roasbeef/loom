//// The public API-key Responses dialect, independent of Chat Completions.
////
//// Each output item owns indexed parts until their delta, part, item and
//// final-response witnesses agree. Deltas remain ephemeral; only the final
//// verified response settles. Authentication appears only in build_request's
//// outbound header, never in the pure accumulator or diagnostic metadata.
////
//// ## Flow
////
//// `build_request` → `response_machine` → `on_chunk` → `handle_sse` → `dispatch` → `close_item` → `terminal` → `settle`
////
//// 1. `build_request` posts the stateless request; the body comes from
////    `responses_request.body`.
//// 2. `response_machine` starts an `Accumulator` in the `Streaming` life and
////    wires the transport callbacks to it.
//// 3. `on_chunk` bounds the attempt's bytes, feeds a 200 body to the SSE
////    parser and each event to `handle_sse`; other statuses collect the error
////    body for `http_error`. `disconnect_context` retains only structural facts,
////    with `request_id` and `media_type` discarding untrusted header values.
//// 4. `handle_sse` checks the event name against the JSON `"type"` and the
////    sequence number with `sequence`, then calls `dispatch`.
//// 5. `dispatch` gives every supported event its own transition: `add_item`,
////    `add_part`, `change_part`, `close_part`, `add_annotation`, `arguments`
////    and `close_item`; an unknown event goes to `malformed`.
//// 6. `close_item` reconciles reasoning parts with `reconcile_and_verify_item`
////    and checks the finished item with `verify_item` against the provider's
////    canonical copy.
//// 7. `terminal` compares the final response with every item witnessed so
////    far, maps the status to a stop reason, and `settle` builds the one
////    assistant message with `order_blocks`. `fail` and `malformed` move the
////    machine to `Terminal` so only one terminal event ever escapes.

import core/accounting
import core/corruption
import core/json.{type JsonValue}
import core/message
import core/usage_evidence
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import json_codec
import provider/http
import provider/internal/diagnostic
import provider/internal/error_code
import provider/internal/responses_items as items
import provider/internal/responses_request
import provider/internal/usage_witness
import provider/internal/wire
import provider/model.{type ProviderRequest, type ResolvedModel}
import provider/retry
import provider/stream.{type StreamEvent}

/// The distinct durable API identity for this adapter.
pub const api_name = "openai-responses"

/// The durable dialect identity of a Codex subscription settlement.
pub const subscription_api_name = "codex-subscription"

// Error labels are remote input too. Only this fixed vocabulary may decide
// policy. An unfamiliar code or type is named in the diagnostic, bounded by
// `error_code.name`, and is otherwise a local marker.
const transient_error_codes = [
  "overloaded_error", "rate_limit_error", "api_error", "timeout_error",
  "server_error", "internal_server_error", "rate_limit_exceeded", "slow_down",
  "server_is_overloaded", "policy_capacity_unavailable",
]

/// Builds a stateless streaming Responses request. The base includes the API
/// root; the gateway normalizes its trailing slash before dispatch.
///
/// ## Examples
///
/// ```gleam
/// // responses.build_request(base_url: "https://api.openai.com/v1",
/// //   api_key: key, resolved: resolved, request: request)
/// ```
pub fn build_request(
  base_url base_url: String,
  api_key api_key: String,
  resolved resolved: ResolvedModel,
  request request: ProviderRequest,
) -> http.HttpRequest {
  build_request_with_access(base_url, api_key, resolved, request, None)
}

/// Builds an API-key request with an explicit operator access selection.
///
/// ## Examples
///
/// ```gleam
/// // build_request_with_access(base, key, resolved, request, Some(model.DaybreakBlue))
/// ```
pub fn build_request_with_access(
  base_url: String,
  api_key: String,
  resolved: ResolvedModel,
  request: ProviderRequest,
  access: Option(model.CyberAccessProgram),
) -> http.HttpRequest {
  build_request_with_options(base_url, api_key, resolved, request, access, None)
}

/// Builds a Responses request with explicit access and serving policy.
///
/// ## Examples
///
/// ```gleam
/// // build_request_with_options(..., None, Some(model.FastServiceTier))
/// ```
pub fn build_request_with_options(
  base_url: String,
  api_key: String,
  resolved: ResolvedModel,
  request: ProviderRequest,
  access: Option(model.CyberAccessProgram),
  tier: Option(model.ResponsesServiceTier),
) -> http.HttpRequest {
  http.HttpRequest(
    method: "POST",
    url: base_url <> "/responses",
    headers: [
      #("authorization", "Bearer " <> api_key),
      #("content-type", "application/json"),
      #("accept", "text/event-stream"),
    ],
    body: responses_request.body_with_options(resolved, request, access, tier),
  )
}

/// Builds an uncredentialed request for the trusted subscription bridge.
/// Its relative path cannot redirect an OAuth token to a configured host.
///
/// ## Examples
///
/// ```gleam
/// // responses.build_subscription_request(resolved, request)
/// ```
pub fn build_subscription_request(
  resolved: ResolvedModel,
  request: ProviderRequest,
) -> http.HttpRequest {
  build_subscription_request_with_access(resolved, request, None)
}

/// Builds a subscription request with server-selected access. The access
/// argument is retained for existing callers but is not transmitted.
///
/// ## Examples
///
/// ```gleam
/// // build_subscription_request_with_access(resolved, request, Some(model.DaybreakBlue))
/// ```
pub fn build_subscription_request_with_access(
  resolved: ResolvedModel,
  request: ProviderRequest,
  access: Option(model.CyberAccessProgram),
) -> http.HttpRequest {
  build_subscription_request_with_options(resolved, request, access, None)
}

/// Builds a subscription request with explicit serving policy. Access remains
/// server-selected even when an existing caller supplies an access option.
///
/// ## Examples
///
/// ```gleam
/// // build_subscription_request_with_options(..., None, Some(model.FastServiceTier))
/// ```
pub fn build_subscription_request_with_options(
  resolved: ResolvedModel,
  request: ProviderRequest,
  access: Option(model.CyberAccessProgram),
  tier: Option(model.ResponsesServiceTier),
) -> http.HttpRequest {
  http.HttpRequest(
    method: "POST",
    url: "/responses",
    headers: [
      #("content-type", "application/json"),
      #("accept", "text/event-stream"),
    ],
    body: responses_request.subscription_body_with_options(
      resolved,
      request,
      access,
      tier,
    ),
  )
}

// A failed semantic witness closes the attempt just as settlement does. Both
// paths enter Terminal before returning their one public terminal event.
type Life {
  Streaming
  Terminal
}

// TextDone proves the byte-level witness; Closed separately proves the whole
// part, including annotations. An item cannot skip either boundary.
type Closure {
  Open
  TextDone
  Closed
}

// Summary indices have their own namespace. The other three kinds share the
// content-index namespace and therefore cannot reuse each other's positions.
type PartKind {
  OutputText
  Refusal
  Summary
  Reasoning
}

// The wire index routes provider events, while block names the immutable Loom
// delta position. Neither is inferred later from the position in this list.
type Part {
  Part(
    index: Int,
    block: Int,
    kind: PartKind,
    text: String,
    annotations: List(JsonValue),
    closure: Closure,
  )
}

// A missing part closure is the only item validation failure eligible for
// bounded recovery; all other witness failures remain terminal.
type ItemValidationError {
  UnclosedParts
  InvalidItem(reason: String)
}

// Function calls own argument bytes directly. Messages and reasoning items own
// typed parts; the distinction prevents a text event from editing a call.
type ItemKind {
  Message
  Thought

  // Hosted timing items occupy output indices but never allocate local blocks.
  Timing(String)
  Function(
    call_id: String,
    name: String,
    namespace: Option(String),
    block: Int,
    arguments: String,
    closure: Closure,
  )
}

// A canonical done item replaces no live content: it is retained only after
// agreeing with the accumulated parts. Encrypted-only reasoning has no part
// event, so its durable empty block receives an index at item completion.
type Item {
  Item(
    index: Int,
    id: String,
    kind: ItemKind,
    phase: Option(String),
    parts: List(Part),
    done: Option(JsonValue),
    empty_block: Option(Int),
  )
}

/// Pure state for one attempt. Items remain keyed by both provider index and
/// identity; terminal state makes every later chunk an explicit no-op.
pub opaque type Accumulator {
  /// One attempt's parser and validation state; no request or credential is
  /// retained here. The response byte count includes discarded SSE framing.
  Accumulator(
    /// The fixed API dialect selected before any remote bytes arrive.
    api: String,
    /// Configured identity and limits, not the remote model's claims.
    resolved: ResolvedModel,
    /// Injected settlement timestamp.
    now: Int,
    /// HTTP status received before body chunks.
    status: Int,
    /// Validated upstream correlation ID, or a fixed absence/refusal marker.
    request_id: String,
    /// Fixed media-type category, never the remote header value.
    media_type: String,
    /// Parsed retry delay, used only for HTTP errors.
    retry_after: Option(Int),
    /// Error-body bytes retained under the shared 64 KiB bound.
    error_body: BitArray,
    /// Shared bounded incremental SSE parser.
    sse: stream.SseParser,
    /// Whether further remote input may still change the attempt.
    life: Life,
    /// Original response ID and remote model, checked at every witness.
    identity: Option(#(String, String)),
    /// Optional served-model observation, independent of envelope identity.
    server_model: Option(String),
    /// Last present sequence number; omission does not erase it.
    sequence: Option(Int),
    /// Bounded structural witness for the last complete event, never remote text.
    event: String,
    /// Bounded numeric positions from the same event, separated for label limits.
    positions: String,
    /// Independently addressable item states, retained through final proof.
    items: List(Item),
    /// Next never-reused durable block position.
    next_block: Int,
    /// Total delivered body bytes for this attempt.
    bytes: Int,
    /// Latest measured snapshot, never the sum of repeated provider reports.
    usage: message.Usage,
    /// Fixed count paths whose omission a later snapshot cannot erase.
    witness: usage_witness.Witness,
  )
}

/// Supplies the same sans-I/O fold as the other adapters. EOF cannot substitute
/// for a final Responses witness.
///
/// ## Examples
///
/// ```gleam
/// // let machine = responses.response_machine(resolved, now: 1000)
/// ```
pub fn response_machine(
  resolved: ResolvedModel,
  now now: Int,
) -> stream.ResponseMachine(Accumulator) {
  machine_for(resolved, now, api_name)
}

/// Supplies the same verified Responses fold with subscription identity.
///
/// ## Examples
///
/// ```gleam
/// // responses.subscription_response_machine(resolved, now: 1000)
/// ```
pub fn subscription_response_machine(
  resolved: ResolvedModel,
  now now: Int,
) -> stream.ResponseMachine(Accumulator) {
  machine_for(resolved, now, subscription_api_name)
}

/// Builds an Accumulator and ResponseMachine configured for the resolved model.
fn machine_for(
  resolved: ResolvedModel,
  now: Int,
  api: String,
) -> stream.ResponseMachine(Accumulator) {
  stream.ResponseMachine(
    init: Accumulator(
      api:,
      resolved:,
      now:,
      status: 0,
      request_id: "absent",
      media_type: "absent",
      retry_after: None,
      error_body: <<>>,
      sse: stream.new_parser(),
      life: Streaming,
      identity: None,
      server_model: None,
      sequence: None,
      event: "event=none",
      positions: "",
      items: [],
      next_block: 0,
      bytes: 0,
      usage: accounting.unknown_usage(billing(api)),
      witness: usage_witness.new(),
    ),
    on_status: fn(acc, status, headers) {
      case acc.life {
        Terminal -> acc
        Streaming ->
          Accumulator(
            ..acc,
            status:,
            request_id: request_id(headers),
            media_type: media_type(headers),
            retry_after: wire.retry_after_ms(headers),
            server_model: option.from_result(
              model_header(
                json.Object(
                  list.map(headers, fn(header) {
                    #(header.0, json.String(header.1))
                  }),
                ),
              ),
            ),
          )
      }
    },
    on_chunk: on_chunk,
    usage: fn(acc) { acc.usage },
    on_end: fn(acc) {
      case acc.status {
        200 ->
          fail(
            acc,
            stream.StreamDisconnected(
              "Responses ended before a verified terminal; "
              <> disconnect_context(acc),
            ),
          ).1
        status -> fail(acc, http_error(acc, status)).1
      }
    },
    on_failure: fn(acc, _) {
      fail(
        acc,
        stream.TransportFailed(
          "Responses transport failed; " <> disconnect_context(acc),
        ),
      ).1
    },
  )
}

// Disconnect diagnostics describe the last complete event even when the final
// chunk is only a partial SSE frame. A known HTTP status is not proof that a
// Responses terminal arrived, and none of these facts establish capacity.
/// Formats diagnostic disconnect context string from accumulator state.
fn disconnect_context(acc: Accumulator) -> String {
  "status="
  <> diagnostic_number(Some(acc.status))
  <> "; "
  <> acc.event
  <> "; last_seq="
  <> diagnostic_number(acc.sequence)
  <> "; bytes="
  <> diagnostic_number(Some(acc.bytes))
  <> "; media="
  <> acc.media_type
  <> "; upstream_request_id="
  <> acc.request_id
}

// Correlation IDs are the only remote strings retained here. Accept only the
// fixed OpenAI request-ID shape; a proxy's arbitrary header is not log text.
/// Extracts and validates x-request-id header matching req_ prefix with 32 hex characters.
fn request_id(headers: List(#(String, String))) -> String {
  case list.key_find(headers, "x-request-id") {
    Error(Nil) -> "absent"
    Ok(value) ->
      case bit_array.from_string(value) {
        <<"req_":utf8, suffix:bytes-size(32)>> ->
          case hex_bytes(suffix) {
            True -> value
            False -> "invalid"
          }
        _ -> "invalid"
      }
  }
}

// The validated suffix is exactly 32 bytes, so this walk is constant-bounded.
/// Verifies that all bytes in bit array are valid hexadecimal characters.
fn hex_bytes(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<digit:8, rest:bits>> if digit >= 48 && digit <= 57 -> hex_bytes(rest)
    <<digit:8, rest:bits>> if digit >= 97 && digit <= 102 -> hex_bytes(rest)
    _ -> False
  }
}

// A media category distinguishes an SSE stream from a 200 proxy error page.
// Parameters and unfamiliar values are discarded, including oversized headers.
/// Extracts media type category from content-type header.
fn media_type(headers: List(#(String, String))) -> String {
  // Extract content-type header if present.
  case list.key_find(headers, "content-type") {
    Error(Nil) -> "absent"
    Ok(value) -> {
      use <- bool.guard(
        bit_array.byte_size(bit_array.from_string(value)) > 128,
        "other",
      )

      // Map parsed media type string to known category.
      case
        value
        |> string.split(";")
        |> list.first
        |> result.map(string.trim)
        |> result.map(string.lowercase)
      {
        Ok("text/event-stream") -> "sse"
        Ok("application/json") -> "json"
        Ok("text/html") -> "html"
        Ok(_) | Error(Nil) -> "other"
      }
    }
  }
}

// Framing and attempt limits are independent of semantic assembly. Reverse
// accumulation avoids copying every earlier delta for each event in a chunk.
/// Folds incoming SSE body chunks into accumulator and parses events.
fn on_chunk(
  acc: Accumulator,
  chunk: BitArray,
) -> #(Accumulator, List(StreamEvent)) {
  use <- bool.guard(acc.life == Terminal, #(acc, []))
  let acc = Accumulator(..acc, bytes: acc.bytes + bit_array.byte_size(chunk))
  use <- bool.lazy_guard(acc.bytes > 16_777_216, fn() {
    malformed(acc, "stream_bytes")
  })

  // Process 200 streaming events or collect error response body.
  case acc.status {
    200 -> {
      let #(sse, events) = stream.feed(acc.sse, chunk)
      let #(acc, reversed) =
        list.fold(events, #(Accumulator(..acc, sse:), []), fn(state, event) {
          let #(acc, emitted) = state
          let #(acc, next) = handle_sse(acc, event)
          #(
            acc,
            list.fold(next, emitted, fn(events, event) { [event, ..events] }),
          )
        })
      #(acc, list.reverse(reversed))
    }
    _ ->
      case diagnostic.append_error_body(acc.error_body, chunk) {
        Ok(error_body) -> #(Accumulator(..acc, error_body:), [])
        Error(Nil) -> malformed(acc, "error_body_bytes")
      }
  }
}

// The failure describes the violated boundary, never the remote data. A JSON
// parser excerpt could otherwise copy provider-reflected credentials here.
/// Emits a MalformedStream terminal event for a protocol boundary failure.
fn malformed(
  acc: Accumulator,
  reason: String,
) -> #(Accumulator, List(StreamEvent)) {
  fail(
    acc,
    stream.MalformedStream(corruption.report(
      at: "provider/adapter/responses",
      on: "provider stream; " <> acc.event,
      expected: "consistent Responses item and terminal witnesses",
      context: "reason="
        <> reason
        <> acc.positions
        <> "; last_seq="
        <> diagnostic_number(acc.sequence)
        <> "; bytes="
        <> diagnostic_number(Some(acc.bytes)),
    )),
  )
}

/// Transitions accumulator to Terminal state and returns a Failed stream event.
fn fail(
  acc: Accumulator,
  error: stream.ProviderError,
) -> #(Accumulator, List(StreamEvent)) {
  case acc.life {
    Terminal -> #(acc, [])
    Streaming -> #(Accumulator(..acc, life: Terminal), [
      stream.Failed(error, accounting.from_usage(acc.usage)),
    ])
  }
}

// The adapter's short-circuit combinator keeps decoder failures on the same
// once-only terminal path as failures discovered by the transition guards.
/// Unwraps Result or fails accumulator with MalformedStream.
fn or_malformed(
  value: Result(a, Nil),
  acc: Accumulator,
  reason: String,
  then: fn(a) -> #(Accumulator, List(StreamEvent)),
) -> #(Accumulator, List(StreamEvent)) {
  or_invalid(result.replace_error(value, reason), acc, then)
}

// Internal semantic validators carry a fixed reason through their composed
// checks. No remote string is ever used as this error value.
/// Unwraps Result or fails accumulator with InvalidStream.
fn or_invalid(
  value: Result(a, String),
  acc: Accumulator,
  then: fn(a) -> #(Accumulator, List(StreamEvent)),
) -> #(Accumulator, List(StreamEvent)) {
  case value {
    Ok(value) -> then(value)
    Error(reason) -> malformed(acc, reason)
  }
}

// SSE event names, when present, must agree with the JSON discriminator.
// Parsing remains total, and an already terminal attempt ignores even junk.
/// Parses SSE messages, validates sequence ordering, and dispatches events.
fn handle_sse(
  acc: Accumulator,
  event: stream.SseEvent,
) -> #(Accumulator, List(StreamEvent)) {
  use <- bool.guard(acc.life == Terminal, #(acc, []))
  let acc = Accumulator(..acc, event: "event=unparsed", positions: "")

  // Process SSE framing error or parse message payload.
  case event {
    stream.SseMalformed(..) -> malformed(acc, "sse_framing")
    stream.SseMessage(event: name, data:) -> {
      use value <- or_malformed(
        result.replace_error(json_codec.parse(data), Nil),
        acc,
        "json_decode",
      )
      let #(event, positions) = event_witness(value)
      let acc = Accumulator(..acc, event:, positions:)
      use kind <- or_malformed(
        wire.string_field(value, "type"),
        acc,
        "event_type",
      )
      use <- bool.lazy_guard(name != None && name != Some(kind), fn() {
        malformed(acc, "event_name")
      })
      use sequence <- or_malformed(
        sequence(acc.sequence, value),
        acc,
        "sequence",
      )
      dispatch(
        observe_server_model(Accumulator(..acc, sequence:), value),
        kind,
        value,
      )
    }
  }
}

// Native subscription inference can name the served model in HTTP or event
// headers while response.model repeats the requested alias. This observation
// never changes the envelope identity that subsequent witnesses must match.
/// Retains the latest bounded model header, preferring response-local headers.
fn observe_server_model(acc: Accumulator, value: JsonValue) -> Accumulator {
  let nested =
    value
    |> wire.field("response")
    |> result.try(wire.field(_, "headers"))
    |> result.try(model_header)
  let selected =
    result.lazy_or(nested, fn() {
      value |> wire.field("headers") |> result.try(model_header)
    })
  Accumulator(
    ..acc,
    server_model: option.or(option.from_result(selected), acc.server_model),
  )
}

// Event headers may use a string or an array of strings, with case-insensitive
// names. Invalid optional observations cannot corrupt otherwise valid content.
/// Reads one nonempty model header under a 256-byte retention bound.
fn model_header(headers: JsonValue) -> Result(String, Nil) {
  // Only object-shaped header maps contain named observations.
  let fields = case headers {
    json.Object(fields) -> fields
    _ -> []
  }

  list.find_map(fields, fn(header) {
    let name = string.lowercase(header.0)
    use <- bool.guard(
      name != "openai-model" && name != "x-openai-model",
      Error(Nil),
    )

    // Arrays follow the native parser's first-value convention.
    let model = case header.1 {
      json.String(model) | json.Array([json.String(model), ..]) -> model
      _ -> ""
    }

    use <- bool.guard(
      string.is_empty(model) || string.byte_size(model) > 256,
      Error(Nil),
    )
    Ok(model)
  })
}

// Only protocol literals and bounded numbers cross into a failure report. An
// unknown event name may contain reflected secrets, so it is never echoed.
/// Extracts safe diagnostic event name and position markers from message payload.
fn event_witness(value: JsonValue) -> #(String, String) {
  let kind = wire.string_field_or(value, "type", "")

  // Normalize event type to known literal or sanitize unrecognized name.
  let kind = case kind {
    "keepalive"
    | "response.created"
    | "response.in_progress"
    | "response.metadata"
    | "response.output_item.added"
    | "response.content_part.added"
    | "response.reasoning_summary_part.added"
    | "response.output_text.delta"
    | "response.refusal.delta"
    | "response.reasoning_summary_text.delta"
    | "response.reasoning_text.delta"
    | "response.output_text.done"
    | "response.refusal.done"
    | "response.reasoning_summary_text.done"
    | "response.reasoning_text.done"
    | "response.content_part.done"
    | "response.reasoning_summary_part.done"
    | "response.output_text.annotation.added"
    | "response.function_call_arguments.delta"
    | "response.function_call_arguments.done"
    | "response.output_item.done"
    | "response.completed"
    | "response.incomplete"
    | "response.cancelled"
    | "response.failed"
    | "error" -> kind
    _ -> "unknown"
  }

  #(
    "event=" <> kind <> "; seq=" <> diagnostic_field(value, "sequence_number"),
    "; output="
      <> diagnostic_field(value, "output_index")
      <> "; content="
      <> diagnostic_field(value, "content_index")
      <> "; summary="
      <> diagnostic_field(value, "summary_index")
      <> "; annotation="
      <> diagnostic_field(value, "annotation_index"),
  )
}

// Missing and malformed numbers remain distinguishable without serializing the
// provider value. Large arbitrary-precision integers receive a fixed marker.
/// Formats an optional field name into diagnostic string representation.
fn diagnostic_field(value: JsonValue, name: String) -> String {
  case wire.field(value, name) {
    Error(Nil) -> "absent"
    Ok(json.Int(number)) -> diagnostic_number(Some(number))
    Ok(_) -> "invalid"
  }
}

/// Formats an optional integer value into diagnostic string representation.
fn diagnostic_number(value: Option(Int)) -> String {
  case value {
    None -> "absent"
    Some(number) if number < -2_147_483_648 || number > 2_147_483_647 -> "range"
    Some(number) -> int.to_string(number)
  }
}

// Compatible endpoints may omit sequence numbers. A later present value must
// still advance beyond the last observed one, including across omissions.
/// Validates monotonic increment of stream sequence numbers.
fn sequence(
  previous: Option(Int),
  value: JsonValue,
) -> Result(Option(Int), Nil) {
  case wire.field(value, "sequence_number") {
    Error(Nil) -> Ok(previous)
    Ok(json.Int(next)) ->
      case previous {
        Some(old) if next <= old -> Error(Nil)
        _ if next < 0 -> Error(Nil)
        _ -> Ok(Some(next))
      }
    Ok(_) -> Error(Nil)
  }
}

// Every supported semantic event has an explicit transition. Unknown content
// fails instead of silently changing the meaning of a tool or assistant turn.
/// Dispatches parsed event document to appropriate state machine transition.
fn dispatch(
  acc: Accumulator,
  kind: String,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  case kind {
    // Subscription streams send this control frame during long reasoning.
    // Framing and sequence validation already ran; no semantic witness changes.
    "keepalive" -> #(acc, [])

    // Subscription inference may send moderation metadata between content
    // events. It changes no item or terminal witness, but must belong to the
    // response whose identity was established by response.created.
    "response.metadata" -> {
      use response_id <- or_malformed(
        wire.string_field(value, "response_id"),
        acc,
        "metadata_response_id",
      )

      // Verify metadata response ID matches initial response identity.
      case acc.identity {
        Some(#(id, _)) if id == response_id -> #(acc, [])
        _ -> malformed(acc, "metadata_identity")
      }
    }

    "response.created" | "response.in_progress" -> {
      use response <- or_malformed(
        wire.field(value, "response"),
        acc,
        "response_field",
      )
      use acc <- or_malformed(
        record_usage(acc, response, usage_evidence.Partial),
        acc,
        "initial_usage",
      )
      use identity <- or_malformed(
        identity(acc, response),
        acc,
        "initial_identity",
      )
      use <- bool.lazy_guard(
        wire.string_field(response, "status") != Ok("in_progress"),
        fn() { malformed(acc, "initial_status") },
      )
      #(Accumulator(..acc, identity: Some(identity)), [])
    }
    "response.output_item.added" -> add_item(acc, value)
    "response.content_part.added" | "response.reasoning_summary_part.added" ->
      add_part(acc, kind, value)
    "response.output_text.delta"
    | "response.refusal.delta"
    | "response.reasoning_summary_text.delta"
    | "response.reasoning_text.delta" -> change_part(acc, kind, value)
    "response.output_text.done"
    | "response.refusal.done"
    | "response.reasoning_summary_text.done"
    | "response.reasoning_text.done" -> change_part(acc, kind, value)
    "response.content_part.done" | "response.reasoning_summary_part.done" ->
      close_part(acc, kind, value)
    "response.output_text.annotation.added" -> add_annotation(acc, value)
    "response.function_call_arguments.delta"
    | "response.function_call_arguments.done" -> arguments(acc, kind, value)
    "response.output_item.done" -> close_item(acc, value)
    "response.completed" | "response.incomplete" | "response.cancelled" ->
      terminal(acc, kind, value)
    "response.failed" -> {
      let response =
        result.unwrap(wire.field(value, "response"), json.Object([]))
      use acc <- or_malformed(
        record_usage(acc, response, usage_evidence.Complete),
        acc,
        "failed_usage",
      )
      let error = result.unwrap(wire.field(response, "error"), json.Null)
      stream_failure(acc, error, json.Null)
    }
    "error" -> {
      // Native Responses errors carry an inner error object. Compatible
      // endpoints can still use the older flat code/message envelope.
      let error = result.unwrap(wire.field(value, "error"), value)
      stream_failure(acc, error, value)
    }
    _ -> malformed(acc, "event_unsupported")
  }
}

/// Extracts and validates response ID and model from response object.
fn identity(
  acc: Accumulator,
  response: JsonValue,
) -> Result(#(String, String), Nil) {
  use id <- result.try(items.nonempty(response, "id"))
  use model <- result.try(items.nonempty(response, "model"))

  // Verify identity consistency against previous established identity.
  case acc.identity {
    None -> Ok(#(id, model))
    Some(existing) if existing == #(id, model) -> Ok(existing)
    Some(_) -> Error(Nil)
  }
}

/// Preserves bounded error labels and the checked stream position. Failure
/// messages may reflect credentials, so remote prose never enters this record.
fn stream_failure(
  acc: Accumulator,
  error: JsonValue,
  event: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  let #(code, description) = error_fields(error)
  let error_advice = error_retry_after(error)

  // For capacity errors only advice from the failed event authorizes another
  // attempt. The HTTP 200 headers belong to a successfully opened stream.
  let #(stream_code, retry_after_ms) = case code {
    "server_is_overloaded" | "policy_capacity_unavailable" -> #(
      "responses." <> code,
      option.lazy_or(error_advice, fn() { error_retry_after(event) }),
    )

    // Other stream failures keep the larger valid HTTP and error delays.
    _ -> #(code, case error_advice, acc.retry_after {
      Some(left), Some(right) -> Some(int.max(left, right))
      Some(_), None -> error_advice
      None, _ -> acc.retry_after
    })
  }

  fail(
    acc,
    stream.StreamError(
      stream_code,
      description
        <> "; error_code="
        <> error_label(error, "code")
        <> "; error_type="
        <> error_label(error, "type")
        <> "; "
        <> disconnect_context(acc),
      retry_after_ms,
    ),
  )
}

/// Only the two retry headers can influence policy. A malformed present
/// millisecond field remains present so the parser cannot use a weaker fallback.
fn error_retry_after(error: JsonValue) -> Option(Int) {
  let headers = result.unwrap(wire.field(error, "headers"), json.Null)

  // Missing or malformed header containers cannot supply retry policy.
  let fields = case headers {
    json.Object(fields) -> fields
    _ -> []
  }

  list.filter_map(fields, fn(header) {
    use <- bool.guard(string.byte_size(header.0) > 32, Error(Nil))
    let name = string.lowercase(header.0)
    use <- bool.guard(
      name != "retry-after" && name != "retry-after-ms",
      Error(Nil),
    )

    // Array-valued headers follow the native first-value convention. Invalid
    // values are local markers, never reflected remote objects or prose.
    let value = case header.1 {
      json.String(value) | json.Array([json.String(value), ..]) -> value
      _ -> "invalid"
    }

    Ok(#(name, value))
  })
  |> wire.retry_after_ms
}

// Permanent evidence wins even when a second field claims a transient error.
// Missing or unfamiliar codes can otherwise inherit a recognized error type.
/// Maps raw error object to sanitized error code and safe description.
fn error_fields(value: JsonValue) -> #(String, String) {
  let labels = [error_label(value, "code"), error_label(value, "type")]
  let code =
    list.find(labels, error_code.is_permanent)
    |> result.lazy_unwrap(fn() {
      list.find(labels, fn(label) {
        list.contains(transient_error_codes, label)
      })
      |> result.unwrap("responses_error")
    })

  // Classify error code into standard provider error category.
  case code {
    "overloaded_error"
    | "rate_limit_error"
    | "api_error"
    | "timeout_error"
    | "server_error"
    | "internal_server_error" -> #(
      code,
      "Responses provider reported a transient failure",
    )
    "rate_limit_exceeded" | "slow_down" -> #(
      "rate_limit_error",
      "Responses provider rate limit exceeded",
    )
    "context_length_exceeded" -> #(
      "context_length_exceeded",
      "maximum context length exceeded",
    )
    "server_is_overloaded" -> #(code, "Selected model is at capacity")
    "policy_capacity_unavailable" -> #(
      code,
      "Capacity is unavailable under the selected provider policy",
    )
    "responses_error" -> #(
      "responses_error",
      "Responses provider reported failure",
    )
    _ -> #(code, "Responses provider rejected the request")
  }
}

/// Distinguishes absent, malformed and unfamiliar labels without reflecting
/// arbitrary strings. A label outside the vocabulary keeps the word that says
/// so, followed by the label itself when it is shaped like an identifier, so a
/// reader can tell what was refused (protocol 141).
///
/// Retry classification searches the diagnostic for context-overflow phrases.
/// A label that would match one stays unnamed, or the endpoint could settle
/// retry policy through text that exists only to be read.
fn error_label(value: JsonValue, field: String) -> String {
  case wire.field(value, field) {
    Error(Nil) | Ok(json.Null) -> "absent"
    Ok(json.String(label)) ->
      case
        error_code.is_permanent(label)
        || list.contains(transient_error_codes, label)
      {
        True -> label
        False ->
          case error_code.name(label), retry.is_overflow_message(label) {
            Ok(name), False -> "unrecognized:" <> name
            Ok(_), True | Error(Nil), _ -> "unrecognized"
          }
      }
    Ok(_) -> "invalid"
  }
}

/// Constructs a ProviderError from collected error response body.
fn http_error(acc: Accumulator, status: Int) -> stream.ProviderError {
  let value =
    acc.error_body
    |> bit_array.to_string
    |> result.try(fn(text) {
      json_codec.parse(text) |> result.replace_error(Nil)
    })
    |> result.try(wire.field(_, "error"))
    |> result.unwrap(json.Null)
  let #(code, description) = error_fields(value)

  // This policy change is for errors inside an opened stream. Keep the
  // existing HTTP error classification and diagnostics.
  case code {
    "server_is_overloaded" | "policy_capacity_unavailable" ->
      stream.HttpError(
        status,
        "overloaded_error",
        "Responses provider reported a transient failure",
        acc.retry_after,
      )
    _ -> stream.HttpError(status, code, description, acc.retry_after)
  }
}

// Item publication reserves both identities before any deltas are accepted.
// A call's synthetic block is allocated here because it has no part-added event.
/// Handles response.output_item.added event to initialize message or call item.
fn add_item(
  acc: Accumulator,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use index <- or_malformed(
    wire.int_field(value, "output_index"),
    acc,
    "item_index",
  )
  use value <- or_malformed(wire.field(value, "item"), acc, "item_field")
  use id <- or_malformed(items.nonempty(value, "id"), acc, "item_id")
  use kind <- or_malformed(wire.string_field(value, "type"), acc, "item_type")

  // Extract optional message phase if item is a message.
  use phase <- or_malformed(
    case kind {
      "message" -> items.message_phase(value)
      _ -> Ok(None)
    },
    acc,
    "item_phase",
  )

  use start_status <- or_malformed(
    items.optional_string(value, "status"),
    acc,
    "item_status",
  )

  // Message items can arrive marked completed before their parts stream. That
  // metadata never closes our item: every content and item witness is required.
  use <- bool.lazy_guard(
    start_status != None
      && start_status != Some("in_progress")
      && start_status != Some("completed"),
    fn() { malformed(acc, "item_start_status") },
  )
  use <- bool.lazy_guard(
    acc.identity == None
      || index < 0
      || list.any(acc.items, fn(item) { item.index == index || item.id == id }),
    fn() { malformed(acc, "item_start_identity") },
  )

  // Validate item type and structure before creating item record.
  use kind <- or_malformed(
    case kind {
      "message" -> {
        use <- bool.guard(
          wire.string_field(value, "role") != Ok("assistant")
            || wire.array_field(value, "content") != Ok([]),
          Error(Nil),
        )
        Ok(Message)
      }
      "reasoning" -> {
        use <- bool.guard(!valid_reasoning_start(value), Error(Nil))
        Ok(Thought)
      }
      "function_call" -> {
        use call_id <- result.try(items.nonempty(value, "call_id"))
        use name <- result.try(items.nonempty(value, "name"))
        use namespace <- result.try(items.function_namespace(value))

        // A subscription request offers only the fixed local namespace. A
        // remote label cannot turn another namespace into Loom authority.
        use <- bool.guard(
          acc.api == subscription_api_name && namespace != Some("loom"),
          Error(Nil),
        )
        use <- bool.guard(
          wire.string_field(value, "arguments") != Ok(""),
          Error(Nil),
        )
        use <- bool.guard(
          list.any(acc.items, fn(item) {
            case item.kind {
              Function(call_id: other, ..) -> other == call_id
              _ -> False
            }
          }),
          Error(Nil),
        )
        Ok(Function(
          call_id:,
          name:,
          namespace:,
          block: acc.next_block,
          arguments: "",
          closure: Open,
        ))
      }
      _ -> {
        use <- bool.guard(!items.is_timing(value), Error(Nil))
        Ok(Timing(kind))
      }
    },
    acc,
    "item_start",
  )

  // Increment block index if item is a function call.
  let next_block = case kind {
    Function(..) -> acc.next_block + 1
    _ -> acc.next_block
  }

  #(
    Accumulator(
      ..acc,
      items: [
        Item(
          index:,
          id:,
          kind:,
          phase:,
          parts: [],
          done: None,
          empty_block: None,
        ),
        ..acc.items
      ],
      next_block:,
    ),
    [],
  )
}

/// Checks that initial reasoning summary and content fields are absent or empty placeholders.
fn valid_reasoning_start(value: JsonValue) -> Bool {
  empty_reasoning_parts(value, "summary", ["summary_text"])
  && empty_reasoning_parts(value, "content", ["reasoning_text", "text"])
}

/// Validates an optional initial reasoning part array contains only empty text entries.
fn empty_reasoning_parts(
  value: JsonValue,
  field: String,
  kinds: List(String),
) -> Bool {
  // Accept omitted arrays or arrays whose entries are empty parts of the expected kind.
  case wire.field(value, field) {
    Error(Nil) -> True
    Ok(json.Array(parts)) ->
      list.all(parts, fn(raw) {
        case
          wire.string_field(raw, "type"),
          items.part(normalize_thought_part(Thought, raw))
        {
          Ok(kind), Ok(decoded) ->
            list.contains(kinds, kind)
            && wire.string_field(decoded, "text") == Ok("")
          _, _ -> False
        }
      })
    Ok(_) -> False
  }
}

/// Normalizes legacy text-typed reasoning content parts to reasoning_text.
fn normalize_thought_part(kind: ItemKind, raw: JsonValue) -> JsonValue {
  // Rewrite type=text to type=reasoning_text only on reasoning items.
  case kind, raw {
    Thought, json.Object(fields) ->
      case wire.string_field(raw, "type") {
        Ok("text") ->
          json.Object(
            list.map(fields, fn(field) {
              case field.0 {
                "type" -> #("type", json.String("reasoning_text"))
                _ -> field
              }
            }),
          )
        _ -> raw
      }
    _, _ -> raw
  }
}

// Both provider keys must name the same live item. A late fragment cannot
// reopen an item whose closing witness has already been accepted.
/// Locates matching unclosed item by output index and item ID.
fn find_item(acc: Accumulator, value: JsonValue) -> Result(Item, Nil) {
  use index <- result.try(wire.int_field(value, "output_index"))
  use id <- result.try(items.nonempty(value, "item_id"))
  list.find(acc.items, fn(item) {
    item.index == index && item.id == id && item.done == None
  })
}

/// Locates an item for a part event, allowing closed reasoning items to drop late events.
fn find_part_item(acc: Accumulator, value: JsonValue) -> Result(Item, Nil) {
  use index <- result.try(wire.int_field(value, "output_index"))
  use id <- result.try(items.nonempty(value, "item_id"))
  list.find(acc.items, fn(item) {
    item.index == index
    && item.id == id
    && { item.done == None || item.kind == Thought }
  })
}

/// Updates matching item in accumulator items list.
fn replace(acc: Accumulator, item: Item) -> Accumulator {
  Accumulator(
    ..acc,
    items: list.map(acc.items, fn(old) {
      case old.index == item.index {
        True -> item
        False -> old
      }
    }),
  )
}

/// Extracts part index from event payload based on event family.
fn part_index(kind: String, value: JsonValue) -> Result(Int, Nil) {
  case kind {
    "response.reasoning_summary_part.added"
    | "response.reasoning_summary_part.done"
    | "response.reasoning_summary_text.delta"
    | "response.reasoning_summary_text.done" ->
      wire.int_field(value, "summary_index")
    _ -> wire.int_field(value, "content_index")
  }
}

// A part starts empty and receives its permanent delta index exactly once.
// The event family and part kind must agree on the index namespace.
/// Adds a new content part to an active item.
fn add_part(
  acc: Accumulator,
  event: String,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use item <- or_malformed(find_part_item(acc, value), acc, "part_item")
  use index <- or_malformed(part_index(event, value), acc, "part_index")
  use raw <- or_malformed(wire.field(value, "part"), acc, "part_field")
  use raw <- or_malformed(
    items.part(normalize_thought_part(item.kind, raw)),
    acc,
    "part_decode",
  )

  // Determine part kind based on wire type and parent item kind.
  use kind <- or_malformed(
    case wire.string_field(raw, "type"), item.kind {
      Ok("output_text"), Message -> Ok(OutputText)
      Ok("refusal"), Message -> Ok(Refusal)
      Ok("summary_text"), Thought -> Ok(Summary)
      Ok("reasoning_text"), Thought -> Ok(Reasoning)
      _, _ -> Error(Nil)
    },
    acc,
    "part_kind",
  )

  use <- bool.lazy_guard(
    index < 0
      || { kind == Summary }
      != { event == "response.reasoning_summary_part.added" }
      || part_text(raw, kind) != ""
      || result.unwrap(wire.array_field(raw, "annotations"), []) != [],
    fn() { malformed(acc, "part_start") },
  )

  // Late reasoning part-added events after item cutoff are ignored.
  use <- bool.guard(item.done != None, #(acc, []))
  use <- bool.lazy_guard(
    list.any(item.parts, fn(part) {
      part.index == index && same_namespace(part.kind, kind)
    }),
    fn() { malformed(acc, "part_start") },
  )
  let part =
    Part(
      index:,
      block: acc.next_block,
      kind:,
      text: "",
      annotations: [],
      closure: Open,
    )
  #(
    Accumulator(
      ..replace(acc, Item(..item, parts: [part, ..item.parts])),
      next_block: acc.next_block + 1,
    ),
    [],
  )
}

/// Maps event type string to corresponding PartKind.
fn event_part_kind(kind: String) -> PartKind {
  case kind {
    "response.refusal.delta" | "response.refusal.done" -> Refusal
    "response.reasoning_summary_text.delta"
    | "response.reasoning_summary_text.done" -> Summary
    "response.reasoning_text.delta" | "response.reasoning_text.done" ->
      Reasoning
    _ -> OutputText
  }
}

fn same_namespace(left: PartKind, right: PartKind) -> Bool {
  { left == Summary } == { right == Summary }
}

/// Extracts text string from a content part JSON value based on part kind.
fn part_text(value: JsonValue, kind: PartKind) -> String {
  wire.string_field_or(
    value,
    case kind {
      Refusal -> "refusal"
      _ -> "text"
    },
    "",
  )
}

// A text-done event compares exact bytes for assistant messages and accepts
// suffix snapshots for reasoning parts. Only an open part accepts deltas, so
// duplicate completion cannot append content twice.
/// Updates content part text or marks part as text-done.
fn change_part(
  acc: Accumulator,
  event: String,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use item <- or_malformed(find_part_item(acc, value), acc, "text_item")
  use index <- or_malformed(part_index(event, value), acc, "text_index")
  let kind = event_part_kind(event)

  // Determine whether this event appends a delta or completes the text part.
  let closure = case event {
    "response.output_text.done"
    | "response.refusal.done"
    | "response.reasoning_summary_text.done"
    | "response.reasoning_text.done" -> TextDone
    _ -> Open
  }

  // Ignore late reasoning text events arriving after the reasoning item closed.
  case item.done {
    Some(_) -> {
      use <- bool.lazy_guard(
        index < 0 || { kind != Summary && kind != Reasoning },
        fn() { malformed(acc, "text_part") },
      )
      use _ <- or_malformed(
        wire.string_field(value, case closure {
          Open -> "delta"
          _ -> "text"
        }),
        acc,
        "text_field",
      )
      #(acc, [])
    }
    None -> change_open_item_part(acc, item, kind, index, closure, value)
  }
}

/// Applies a text delta or done snapshot to an active unclosed item.
fn change_open_item_part(
  acc: Accumulator,
  item: Item,
  kind: PartKind,
  index: Int,
  closure: Closure,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use #(acc, item, part) <- or_malformed(
    open_text_part(acc, item, kind, index),
    acc,
    "text_part",
  )
  use text <- or_malformed(
    wire.string_field(value, case closure, kind {
      Open, _ -> "delta"
      _, Refusal -> "refusal"
      _, _ -> "text"
    }),
    acc,
    "text_field",
  )
  use #(next, events) <- or_malformed(
    apply_part_text(part, kind, text, closure),
    acc,
    "text_done_witness",
  )
  let item =
    Item(
      ..item,
      parts: list.map(item.parts, fn(old) {
        case old.block == part.block {
          True -> next
          False -> old
        }
      }),
    )
  #(replace(acc, item), events)
}

// Sequential-cutoff reasoning summaries can emit summary text events without a
// preceding reasoning_summary_part.added frame when the index appends in order.
/// Finds an existing open part or allocates the next contiguous summary part.
fn open_text_part(
  acc: Accumulator,
  item: Item,
  kind: PartKind,
  index: Int,
) -> Result(#(Accumulator, Item, Part), Nil) {
  // Reuse an already opened part when present in the active item.
  case
    list.find(item.parts, fn(part) {
      part.index == index && part.kind == kind && part.closure == Open
    })
  {
    Ok(part) -> Ok(#(acc, item, part))
    Error(Nil) -> {
      let namespace_count =
        list.count(item.parts, fn(part) { part.kind == kind })
      use <- bool.guard(
        item.kind != Thought
          || { kind != Summary && kind != Reasoning }
          || index != namespace_count
          || !list.all(item.parts, fn(part) {
          part.kind != kind || part.index < index
        }),
        Error(Nil),
      )
      let part =
        Part(
          index:,
          block: acc.next_block,
          kind:,
          text: "",
          annotations: [],
          closure: Open,
        )
      let item = Item(..item, parts: [part, ..item.parts])
      Ok(#(
        Accumulator(..replace(acc, item), next_block: acc.next_block + 1),
        item,
        part,
      ))
    }
  }
}

// Reasoning text-done events can deliver the first snapshot or a final suffix,
// while assistant message parts still require exact byte agreement with deltas.
/// Applies a text delta or validates and closes a text-done witness.
fn apply_part_text(
  part: Part,
  kind: PartKind,
  text: String,
  closure: Closure,
) -> Result(#(Part, List(StreamEvent)), Nil) {
  // Handle delta append or done witness verification by part kind.
  case closure, kind {
    Open, OutputText | Open, Refusal ->
      Ok(
        #(Part(..part, text: part.text <> text), [
          stream.Delta(stream.TextDelta(part.block, text)),
        ]),
      )
    Open, Summary | Open, Reasoning ->
      Ok(
        #(Part(..part, text: part.text <> text), [
          stream.Delta(stream.ThinkingDelta(part.block, text)),
        ]),
      )
    _, OutputText | _, Refusal -> {
      use <- bool.guard(text != part.text, Error(Nil))
      Ok(#(Part(..part, closure: TextDone), []))
    }
    _, Summary | _, Reasoning -> {
      use <- bool.guard(!string.starts_with(text, part.text), Error(Nil))
      let suffix = string.remove_prefix(text, part.text)
      Ok(#(
        Part(..part, text:, closure: TextDone),
        thinking_delta(part.block, suffix),
      ))
    }
  }
}

/// Emits a thinking delta only when the reconciled suffix is non-empty.
fn thinking_delta(block: Int, text: String) -> List(StreamEvent) {
  case text {
    "" -> []
    _ -> [stream.Delta(stream.ThinkingDelta(block, text))]
  }
}

/// Encodes a Part record into its wire JSON representation.
fn part_value(part: Part) -> JsonValue {
  case part.kind {
    OutputText ->
      json.Object([
        #("type", json.String("output_text")),
        #("text", json.String(part.text)),
        #("annotations", json.Array(part.annotations)),
      ])
    Refusal ->
      json.Object([
        #("type", json.String("refusal")),
        #("refusal", json.String(part.text)),
      ])
    Summary ->
      json.Object([
        #("type", json.String("summary_text")),
        #("text", json.String(part.text)),
      ])
    Reasoning ->
      json.Object([
        #("type", json.String("reasoning_text")),
        #("text", json.String(part.text)),
      ])
  }
}

// The part witness additionally covers annotations and the content kind;
// equal text alone is not enough to close a different semantic part.
/// Closes an open content part after verifying completion.
fn close_part(
  acc: Accumulator,
  event: String,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use item <- or_malformed(find_part_item(acc, value), acc, "part_done_item")
  use index <- or_malformed(part_index(event, value), acc, "part_done_index")
  use raw <- or_malformed(wire.field(value, "part"), acc, "part_done_field")
  use raw <- or_malformed(
    items.part(normalize_thought_part(item.kind, raw)),
    acc,
    "part_done_decode",
  )
  use <- bool.lazy_guard(
    { wire.string_field(raw, "type") == Ok("summary_text") }
      != { event == "response.reasoning_summary_part.done" },
    fn() { malformed(acc, "part_done_namespace") },
  )
  let raw_kind = wire.string_field(raw, "type")
  use <- bool.lazy_guard(
    item.done != None
      && {
      index < 0
      || { raw_kind != Ok("summary_text") && raw_kind != Ok("reasoning_text") }
    },
    fn() { malformed(acc, "part_done_witness") },
  )
  use <- bool.guard(item.done != None, #(acc, []))
  use #(acc, item, closed, events) <- or_malformed(
    close_matching_part(acc, item, index, raw),
    acc,
    "part_done_witness",
  )
  #(
    replace(
      acc,
      Item(
        ..item,
        parts: list.map(item.parts, fn(old) {
          case old.block == closed.block {
            True -> closed
            False -> old
          }
        }),
      ),
    ),
    events,
  )
}

// Reasoning parts can close directly from Open when the provider omits the
// intermediate text-done event, provided the final part extends streamed bytes.
/// Finds and closes the matching part against its canonical part witness.
fn close_matching_part(
  acc: Accumulator,
  item: Item,
  index: Int,
  raw: JsonValue,
) -> Result(#(Accumulator, Item, Part, List(StreamEvent)), Nil) {
  let is_summary = wire.string_field(raw, "type") == Ok("summary_text")
  let existing =
    list.find(item.parts, fn(part) {
      part.index == index
      && { part.kind == Summary } == is_summary
      && part.closure != Closed
    })
  use #(acc, item, part) <- result.try(
    result.lazy_or(result.map(existing, fn(part) { #(acc, item, part) }), fn() {
      // Select the reasoning part namespace from the canonical part type.
      let kind = case is_summary {
        True -> Summary
        False -> Reasoning
      }

      open_text_part(acc, item, kind, index)
    }),
  )

  // Verify exact text-done agreement or reconcile an open reasoning part.
  case part.closure, item.kind {
    TextDone, _ -> {
      use <- bool.guard(part_value(part) != raw, Error(Nil))
      Ok(#(acc, item, Part(..part, closure: Closed), []))
    }
    Open, Thought -> {
      let target = part_text(raw, part.kind)
      let candidate = Part(..part, text: target, closure: Closed)
      use <- bool.guard(
        !string.starts_with(target, part.text) || part_value(candidate) != raw,
        Error(Nil),
      )
      let suffix = string.remove_prefix(target, part.text)
      Ok(#(acc, item, candidate, thinking_delta(part.block, suffix)))
    }
    _, _ -> Error(Nil)
  }
}

// An annotation is a bounded replay field, not a new text delta. Its index
// must append to the exact part's citation sequence before that part closes.
/// Adds a citation annotation to an active content part.
fn add_annotation(
  acc: Accumulator,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use item <- or_malformed(find_item(acc, value), acc, "annotation_item")
  use index <- or_malformed(
    wire.int_field(value, "content_index"),
    acc,
    "annotation_content_index",
  )
  use part <- or_malformed(
    list.find(item.parts, fn(part) {
      part.index == index && part.kind == OutputText && part.closure != Closed
    }),
    acc,
    "annotation_part",
  )
  use annotation_index <- or_malformed(
    wire.int_field(value, "annotation_index"),
    acc,
    "annotation_index",
  )
  use <- bool.lazy_guard(
    annotation_index != list.length(part.annotations),
    fn() { malformed(acc, "annotation_order") },
  )
  use raw <- or_malformed(
    wire.field(value, "annotation"),
    acc,
    "annotation_field",
  )
  use annotation <- or_malformed(
    items.annotation(raw),
    acc,
    "annotation_decode",
  )
  let next =
    Part(..part, annotations: list.append(part.annotations, [annotation]))
  #(
    replace(
      acc,
      Item(
        ..item,
        parts: list.map(item.parts, fn(old) {
          case old.block == part.block {
            True -> next
            False -> old
          }
        }),
      ),
    ),
    [],
  )
}

// Argument text is provider protocol until all witnesses agree. Whether that
// agreed text is valid model-authored JSON is decided later by wire.tool_arguments.
/// Handles streaming function call arguments delta and done events.
fn arguments(
  acc: Accumulator,
  event: String,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use item <- or_malformed(find_item(acc, value), acc, "arguments_item")

  // Extract function call fields from active unclosed function item.
  use fields <- or_malformed(
    case item.kind {
      Function(call_id:, name:, namespace:, block:, arguments:, closure: Open) ->
        Ok(#(call_id, name, namespace, block, arguments))
      _ -> Error(Nil)
    },
    acc,
    "arguments_open",
  )

  let #(call_id, name, namespace, block, previous) = fields
  use named <- or_malformed(
    items.optional_string(value, "name"),
    acc,
    "arguments_name",
  )
  use called <- or_malformed(
    items.optional_string(value, "call_id"),
    acc,
    "arguments_call_id",
  )
  use namespaced <- or_malformed(
    items.function_namespace(value),
    acc,
    "arguments_namespace",
  )

  // Deltas may omit the namespace, but an explicit witness must agree with
  // the item that allocated this block before any arguments were emitted.
  use <- bool.lazy_guard(
    { named != None && named != Some(name) }
      || { called != None && called != Some(call_id) }
      || { namespaced != None && namespaced != namespace },
    fn() { malformed(acc, "arguments_identity") },
  )
  let done = event == "response.function_call_arguments.done"
  use text <- or_malformed(
    wire.string_field(value, case done {
      True -> "arguments"
      False -> "delta"
    }),
    acc,
    "arguments_field",
  )
  use <- bool.lazy_guard(done && !string.starts_with(text, previous), fn() {
    malformed(acc, "arguments_done_witness")
  })

  // A done snapshot can supply the first payload or a batched final suffix.
  // Preserve every emitted byte and publish only the missing suffix before
  // closing; the canonical item and terminal must still match the full text.
  let #(arguments, closure, events) = case done {
    True -> {
      let suffix = string.remove_prefix(text, previous)

      // An equal snapshot closes the text without duplicating its bytes.
      let events = case suffix {
        "" -> []
        _ -> [stream.Delta(stream.ToolCallDelta(block, call_id, name, suffix))]
      }

      #(text, TextDone, events)
    }
    False -> #(previous <> text, Open, [
      stream.Delta(stream.ToolCallDelta(block, call_id, name, text)),
    ])
  }

  #(
    replace(
      acc,
      Item(
        ..item,
        kind: Function(
          call_id:,
          name:,
          namespace:,
          block:,
          arguments:,
          closure:,
        ),
      ),
    ),
    events,
  )
}

// Canonicalization removes unknown metadata before comparison, but it cannot
// replace any streamed content. Every part must already have its own closure.
/// Finalizes an output item and verifies consistency against canonical item payload.
fn close_item(
  acc: Accumulator,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use index <- or_malformed(
    wire.int_field(value, "output_index"),
    acc,
    "item_done_index",
  )
  use raw <- or_malformed(wire.field(value, "item"), acc, "item_done_field")
  use canonical <- or_malformed(items.item(raw), acc, "item_done_decode")
  use item <- or_malformed(
    list.find(acc.items, fn(item) {
      item.index == index
      && item.done == None
      && wire.string_field(canonical, "id") == Ok(item.id)
    }),
    acc,
    "item_done_lookup",
  )
  let initial_block = first_part_block(item.parts)
  use #(acc, item, events) <- or_item_validation(
    reconcile_and_verify_item(acc, item, canonical),
    acc,
    item,
    canonical,
  )

  // Reuse an earlier cut-off part block or allocate a new empty thinking block.
  let #(empty_block, next_block) = case item.kind, item.parts, initial_block {
    Thought, [], Some(block) -> #(Some(block), acc.next_block)
    Thought, [], None -> #(Some(acc.next_block), acc.next_block + 1)
    _, _, _ -> #(None, acc.next_block)
  }

  #(
    Accumulator(
      ..replace(acc, Item(..item, done: Some(canonical), empty_block:)),
      next_block:,
    ),
    events,
  )
}

/// Returns the earliest allocated block index among an item's parts, if any.
fn first_part_block(parts: List(Part)) -> Option(Int) {
  list.fold(parts, None, fn(earliest, part) {
    // Retain the minimum block index observed across all parts.
    case earliest {
      None -> Some(part.block)
      Some(previous) -> Some(int.min(previous, part.block))
    }
  })
}

// Reasoning summaries are generated concurrently and may omit part-done events
// or drop an unfinished summary section when the reasoning item completes.
/// Reconciles reasoning parts when needed and verifies completed item witnesses.
fn reconcile_and_verify_item(
  acc: Accumulator,
  item: Item,
  canonical: JsonValue,
) -> Result(#(Accumulator, Item, List(StreamEvent)), ItemValidationError) {
  // Reconcile unclosed reasoning parts before checking final item equality.
  case item.kind {
    Thought -> {
      use #(acc, item, events) <- result.try(reconcile_thought_item(
        acc,
        item,
        canonical,
      ))
      use Nil <- result.map(verify_item(item, canonical))
      #(acc, item, events)
    }
    Message | Function(..) | Timing(_) -> {
      use Nil <- result.map(verify_item(item, canonical))
      #(acc, item, [])
    }
  }
}

/// Reconciles a reasoning item's summary and content parts against canonical output.
fn reconcile_thought_item(
  acc: Accumulator,
  item: Item,
  canonical: JsonValue,
) -> Result(#(Accumulator, Item, List(StreamEvent)), ItemValidationError) {
  use <- bool.guard(
    wire.string_field(canonical, "status") == Ok("in_progress"),
    Error(InvalidItem("item_status_in_progress")),
  )
  let parts = list.sort(item.parts, fn(a, b) { int.compare(a.index, b.index) })
  let summary = list.filter(parts, fn(part) { part.kind == Summary })
  let content = list.filter(parts, fn(part) { part.kind != Summary })
  use <- bool.guard(
    !contiguous(summary) || !contiguous(content),
    Error(InvalidItem("item_parts_noncontiguous")),
  )
  use <- bool.guard(
    wire.string_field(canonical, "type") != Ok("reasoning"),
    Error(InvalidItem("item_reasoning_mismatch")),
  )
  let canonical_summary =
    result.unwrap(wire.array_field(canonical, "summary"), [])
  let canonical_content =
    result.unwrap(wire.array_field(canonical, "content"), [])
  use #(summary_parts, summary_events, next_block) <- result.try(
    reconcile_thought_parts(
      summary,
      canonical_summary,
      Summary,
      0,
      acc.next_block,
    )
    |> result.replace_error(InvalidItem("item_reasoning_mismatch")),
  )
  use #(content_parts, content_events, next_block) <- result.map(
    reconcile_thought_parts(
      content,
      canonical_content,
      Reasoning,
      0,
      next_block,
    )
    |> result.replace_error(InvalidItem("item_reasoning_mismatch")),
  )
  #(
    Accumulator(..acc, next_block:),
    Item(..item, parts: list.append(summary_parts, content_parts)),
    list.append(summary_events, content_events),
  )
}

/// Reconciles streamed reasoning or summary parts with canonical item parts.
fn reconcile_thought_parts(
  streamed: List(Part),
  canonical: List(JsonValue),
  kind: PartKind,
  index: Int,
  next_block: Int,
) -> Result(#(List(Part), List(StreamEvent), Int), Nil) {
  // Match remaining streamed and canonical parts in index order.
  case streamed, canonical {
    [], [] -> Ok(#([], [], next_block))
    [], [raw, ..rest_canonical] ->
      append_canonical_thought_part(
        raw,
        rest_canonical,
        kind,
        index,
        next_block,
      )
    [part, ..rest_streamed], [] -> {
      use <- bool.guard(part.closure != Open, Error(Nil))
      reconcile_thought_parts(rest_streamed, [], kind, index, next_block)
    }
    [part, ..rest_streamed], [raw, ..rest_canonical] ->
      reconcile_thought_pair(
        part,
        rest_streamed,
        raw,
        rest_canonical,
        kind,
        index,
        next_block,
      )
  }
}

/// Allocates a closed part for a canonical reasoning block with no part-added event.
fn append_canonical_thought_part(
  raw: JsonValue,
  rest_canonical: List(JsonValue),
  kind: PartKind,
  index: Int,
  next_block: Int,
) -> Result(#(List(Part), List(StreamEvent), Int), Nil) {
  let target = part_text(raw, kind)
  let part =
    Part(
      index:,
      block: next_block,
      kind:,
      text: target,
      annotations: [],
      closure: Closed,
    )
  use <- bool.guard(part_value(part) != raw, Error(Nil))
  use #(tail_parts, tail_events, final_block) <- result.map(
    reconcile_thought_parts([], rest_canonical, kind, index + 1, next_block + 1),
  )
  #(
    [part, ..tail_parts],
    list.append(thinking_delta(next_block, target), tail_events),
    final_block,
  )
}

/// Reconciles one streamed reasoning part against the current canonical part.
fn reconcile_thought_pair(
  part: Part,
  rest_streamed: List(Part),
  raw: JsonValue,
  rest_canonical: List(JsonValue),
  kind: PartKind,
  index: Int,
  next_block: Int,
) -> Result(#(List(Part), List(StreamEvent), Int), Nil) {
  // Closed witnesses must match verbatim; open parts must be a prefix of the
  // canonical part at the same index.
  case part.closure {
    Closed | TextDone -> {
      let candidate = Part(..part, closure: Closed)
      use <- bool.guard(
        part.index != index || part_value(candidate) != raw,
        Error(Nil),
      )
      use #(tail_parts, tail_events, final_block) <- result.map(
        reconcile_thought_parts(
          rest_streamed,
          rest_canonical,
          kind,
          index + 1,
          next_block,
        ),
      )
      #([candidate, ..tail_parts], tail_events, final_block)
    }
    Open -> {
      let target = part_text(raw, kind)
      let candidate = Part(..part, text: target, closure: Closed)
      use <- bool.guard(
        part.index != index
          || !string.starts_with(target, part.text)
          || part_value(candidate) != raw,
        Error(Nil),
      )
      let suffix = string.remove_prefix(target, part.text)
      use #(tail_parts, tail_events, final_block) <- result.map(
        reconcile_thought_parts(
          rest_streamed,
          rest_canonical,
          kind,
          index + 1,
          next_block,
        ),
      )
      #(
        [candidate, ..tail_parts],
        list.append(thinking_delta(part.block, suffix), tail_events),
        final_block,
      )
    }
  }
}

// Part arrays are indexed arrays, not sparse maps. Summary and content arrays
// each prove their own contiguous positions before matching the item witness.
/// Verifies completed item consistency and part continuity against canonical value.
fn verify_item(
  item: Item,
  canonical: JsonValue,
) -> Result(Nil, ItemValidationError) {
  // An omitted phase can be learned at completion; an observed phase cannot
  // be rewritten by the final witness.
  use <- bool.guard(
    item.phase != None
      && item.phase != option.from_result(wire.string_field(canonical, "phase")),
    Error(InvalidItem("item_phase_mismatch")),
  )
  use <- bool.guard(
    list.any(item.parts, fn(part) { part.closure != Closed }),
    Error(UnclosedParts),
  )
  verify_item_rest(item, canonical) |> result.map_error(InvalidItem)
}

/// Checks the remaining item witnesses after part closure is established.
fn verify_item_rest(item: Item, canonical: JsonValue) -> Result(Nil, String) {
  use <- bool.guard(
    wire.string_field(canonical, "status") == Ok("in_progress"),
    Error("item_status_in_progress"),
  )
  let parts = list.sort(item.parts, fn(a, b) { int.compare(a.index, b.index) })
  use <- bool.guard(
    !contiguous(list.filter(parts, fn(part) { part.kind == Summary }))
      || !contiguous(list.filter(parts, fn(part) { part.kind != Summary })),
    Error("item_parts_noncontiguous"),
  )

  // Match item kind and verify fields match canonical item object.
  case item.kind {
    Function(call_id:, name:, namespace:, arguments:, closure: TextDone, ..) -> {
      use <- bool.guard(
        wire.string_field(canonical, "type") != Ok("function_call")
          || wire.string_field(canonical, "call_id") != Ok(call_id)
          || wire.string_field(canonical, "name") != Ok(name)
          || items.function_namespace(canonical) != Ok(namespace)
          || wire.string_field(canonical, "arguments") != Ok(arguments),
        Error("item_function_mismatch"),
      )
      Ok(Nil)
    }
    Function(..) -> Error("item_arguments_unclosed")
    Timing(kind) -> {
      use <- bool.guard(
        wire.string_field(canonical, "type") != Ok(kind),
        Error("item_timing_mismatch"),
      )
      Ok(Nil)
    }
    Message -> {
      use <- bool.guard(
        wire.string_field(canonical, "type") != Ok("message")
          || wire.array_field(canonical, "content")
          != Ok(list.map(parts, part_value)),
        Error("item_message_mismatch"),
      )
      Ok(Nil)
    }
    Thought -> {
      let summary = list.filter(parts, fn(part) { part.kind == Summary })
      let content = list.filter(parts, fn(part) { part.kind == Reasoning })
      use <- bool.guard(
        wire.string_field(canonical, "type") != Ok("reasoning")
          || wire.array_field(canonical, "summary")
          != Ok(list.map(summary, part_value))
          || result.unwrap(wire.array_field(canonical, "content"), [])
          != list.map(content, part_value),
        Error("item_reasoning_mismatch"),
      )
      Ok(Nil)
    }
  }
}

/// Preserves the validation variant without inspecting a diagnostic string.
fn or_item_validation(
  value: Result(a, ItemValidationError),
  acc: Accumulator,
  item: Item,
  canonical: JsonValue,
  then: fn(a) -> #(Accumulator, List(StreamEvent)),
) -> #(Accumulator, List(StreamEvent)) {
  // Only the missing part witness selects the bounded recovery class.
  case value {
    Ok(result) -> then(result)
    Error(InvalidItem(reason)) -> malformed(acc, reason)
    Error(UnclosedParts) -> {
      let open = list.filter(item.parts, fn(part) { part.closure != Closed })

      // Report the first unclosed part without its contents or identifier.
      let first = case open {
        [part, ..] ->
          part_kind_name(part.kind) <> "/" <> closure_name(part.closure)
        [] -> "unknown"
      }

      // Item kinds are a local, closed vocabulary.
      let kind = case item.kind {
        Message -> "message"
        Thought -> "reasoning"
        Timing(kind) -> kind
        Function(..) -> "function_call"
      }

      // Never copy an unknown remote status into the diagnostic.
      let status = case wire.string_field(canonical, "status") {
        Ok("completed") -> "completed"
        Ok("in_progress") -> "in_progress"
        Ok("incomplete") -> "incomplete"
        Ok(_) | Error(_) -> "unknown"
      }

      fail(
        acc,
        stream.RecoverableStreamCorruption(corruption.report(
          at: "provider/adapter/responses",
          on: "provider stream; " <> acc.event,
          expected: "consistent Responses item and terminal witnesses",
          context: "reason=item_parts_unclosed; kind="
            <> kind
            <> "; status="
            <> status
            <> "; open="
            <> first
            <> "; parts="
            <> int.to_string(list.length(item.parts))
            <> "; unclosed="
            <> int.to_string(list.length(open))
            <> acc.positions
            <> "; last_seq="
            <> diagnostic_number(acc.sequence)
            <> "; bytes="
            <> diagnostic_number(Some(acc.bytes)),
        )),
      )
    }
  }
}

/// Maps a part kind to a locally defined diagnostic label.
fn part_kind_name(kind: PartKind) -> String {
  case kind {
    OutputText -> "output_text"
    Refusal -> "refusal"
    Summary -> "summary"
    Reasoning -> "reasoning"
  }
}

/// Maps a closure state to a locally defined diagnostic label.
fn closure_name(closure: Closure) -> String {
  case closure {
    Open -> "open"
    TextDone -> "text_done"
    Closed -> "closed"
  }
}

fn contiguous(parts: List(Part)) -> Bool {
  list.all(
    list.index_map(parts, fn(part, index) { part.index == index }),
    fn(value) { value },
  )
}

// A terminal proves response identity, status and absence of error. Subscription
// terminals may carry an empty output array after streaming the item witnesses;
// every item must still have closed. A populated array must match those items.
// EOF is never this proof.
/// Processes terminal response event, validating all items and establishing outcome.
fn terminal(
  acc: Accumulator,
  event: String,
  value: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  use response <- or_malformed(
    wire.field(value, "response"),
    acc,
    "terminal_response",
  )

  // Record response usage evidence and extract identity fact.
  use acc <- or_malformed(
    record_usage(acc, response, usage_evidence.Complete),
    acc,
    "terminal_usage",
  )
  use identity <- or_malformed(
    identity(acc, response),
    acc,
    "terminal_identity",
  )

  // Guard against unexpected missing creation context or response error.
  use <- bool.lazy_guard(acc.identity == None, fn() {
    malformed(acc, "terminal_before_created")
  })
  use <- bool.lazy_guard(wire.field(response, "error") != Error(Nil), fn() {
    malformed(acc, "terminal_error")
  })

  // Extract output array and decode individual output items.
  use output <- or_malformed(
    wire.array_field(response, "output"),
    acc,
    "terminal_output",
  )
  use output <- or_malformed(
    list.try_map(output, items.item),
    acc,
    "terminal_item_decode",
  )

  // Order output items and extract finished item payloads.
  let ordered = list.sort(acc.items, fn(a, b) { int.compare(a.index, b.index) })
  let expected =
    list.filter_map(ordered, fn(item) {
      case item.done {
        Some(value) -> Ok(value)
        None -> Error(Nil)
      }
    })

  // Live plan inference does not repeat output in its terminal envelope. Only
  // this dialect may use the already validated closing witnesses in its place;
  // the count below still refuses any item whose closing witness never arrived.
  let output = case acc.api, output {
    "codex-subscription", [] -> expected
    _, _ -> output
  }

  use <- bool.lazy_guard(output != expected, fn() {
    malformed(acc, "terminal_output_mismatch")
  })
  use <- bool.lazy_guard(list.length(output) != list.length(ordered), fn() {
    malformed(acc, "terminal_items_unclosed")
  })
  use <- bool.lazy_guard(
    !list.all(
      list.index_map(ordered, fn(item, index) { item.index == index }),
      fn(value) { value },
    ),
    fn() { malformed(acc, "terminal_items_noncontiguous") },
  )

  // Verify completion status and confirm no incomplete items remain.
  use status <- or_malformed(
    wire.string_field(response, "status"),
    acc,
    "terminal_status",
  )
  use <- bool.lazy_guard(
    status == "completed"
      && list.any(output, fn(item) {
      wire.string_field(item, "status") == Ok("incomplete")
    }),
    fn() { malformed(acc, "terminal_incomplete_item") },
  )
  let has_calls =
    list.any(ordered, fn(item) {
      case item.kind {
        Function(..) -> True
        _ -> False
      }
    })
  let refusal =
    list.any(ordered, fn(item) {
      list.any(item.parts, fn(part) { part.kind == Refusal })
    })

  // Select tool-use or normal stop reason from completed item kinds.
  let default_stop = case has_calls {
    True -> message.ToolUse
    False -> message.Stop
  }

  // Determine stop reason from terminal event and status.
  let stop = case event, status {
    "response.completed", "completed" -> Ok(#(default_stop, "completed", None))
    "response.cancelled", "cancelled" ->
      Ok(#(message.Aborted, "cancelled", None))
    "response.incomplete", "incomplete" -> incomplete(response, default_stop)
    _, _ -> Error("invalid_status")
  }

  // Check for error status or refusal to settle terminal event.
  case stop {
    Error("invalid_status") -> malformed(acc, "terminal_status_mismatch")
    Error(_reason) ->
      fail(
        acc,
        stream.UnmappedStopReason("Responses incomplete reason is unsupported"),
      )
    Ok(#(stop, raw, error)) -> {
      // Override stop reason to Errored if refusal was recorded.
      let #(stop, raw, error) = case refusal {
        True -> #(
          message.Errored,
          "refusal",
          Some("Responses provider refused the request"),
        )
        False -> #(stop, raw, error)
      }

      settle(acc, identity, output, response, stop, raw, error)
    }
  }
}

// Only known incomplete reasons carry defined partial-result semantics.
// Unknown provider labels are not copied into errors or interpreted as success.
/// Maps incomplete details reason string to stop reason and error text.
fn incomplete(
  response: JsonValue,
  default_stop: message.StopReason,
) -> Result(#(message.StopReason, String, Option(String)), String) {
  let reason =
    response
    |> wire.field("incomplete_details")
    |> result.try(wire.string_field(_, "reason"))
    |> result.unwrap("")

  // Map incomplete reason code to stop reason.
  case reason {
    "max_output_tokens" -> Ok(#(message.Length, reason, None))
    "content_filter" ->
      Ok(#(message.Errored, reason, Some("Responses provider content filter")))
    "interrupted" -> Ok(#(default_stop, reason, None))
    "reasoning_deadline_exceeded" ->
      Ok(#(
        message.Errored,
        reason,
        Some("Responses reasoning deadline exceeded"),
      ))
    _ -> Error(reason)
  }
}

// Accounting uses the shared clamped vocabulary and overflow rule. Content is
// then ordered by the delta indices already exposed to callers, while replay
// retains the provider order through compact, independently validated metadata.
/// Finalizes stream settlement creating settled message and terminal event.
fn settle(
  acc: Accumulator,
  identity: #(String, String),
  output: List(JsonValue),
  response: JsonValue,
  stop: message.StopReason,
  raw: String,
  error: Option(String),
) -> #(Accumulator, List(StreamEvent)) {
  let usage = acc.usage
  let prompt = usage.input + usage.cache_read + usage.cache_write

  // Check whether prompt tokens exceeded context window limit.
  let #(stop, error) = case
    prompt > acc.resolved.context_window && usage.output <= 64
  {
    True -> #(
      message.Errored,
      Some(retry.overflow_message(prompt, acc.resolved.context_window)),
    )
    False -> #(stop, error)
  }

  let ordered = list.sort(acc.items, fn(a, b) { int.compare(a.index, b.index) })
  let #(content, order) =
    order_blocks(list.flat_map(ordered, block_order), items.blocks(output))
  let diagnostics =
    json.Object([
      #(
        items.namespace,
        json.Object(list.append(
          [
            #("output", json.Array(list.map(output, items.template))),
            #("block_order", json.Array(list.map(order, json.Int))),
          ],
          returned_access(response),
        )),
      ),
    ])

  // A reasoning item requires its original ID. Refuse a witness which cannot
  // fit the bounded metadata rather than settle history that cannot replay.
  use <- bool.lazy_guard(
    bit_array.byte_size(
      bit_array.from_string(json_codec.to_string(diagnostics)),
    )
      > 65_536,
    fn() { malformed(acc, "replay_metadata_bytes") },
  )
  let assistant =
    message.AssistantMessage(
      content:,
      api: acc.api,
      provider: acc.resolved.provider,
      model: acc.resolved.model_id,
      response_model: Some(option.unwrap(acc.server_model, identity.1)),
      response_id: Some(identity.0),
      diagnostics: Some(diagnostics),
      usage:,
      stop_reason: stop,
      deferred: None,
      error_message: error,
      raw_stop_reason: Some(raw),
      end_turn: Some(settled_end_turn(response, stop, raw)),
      timestamp: acc.now,
    )
  use settled <- or_malformed(stream.settle(assistant), acc, "settled_message")
  #(Accumulator(..acc, life: Terminal), [
    stream.Settled(settled, accounting.from_usage(usage)),
  ])
}

/// Resolves whether the settled turn ended normally or expects follow-up.
fn settled_end_turn(
  response: JsonValue,
  stop: message.StopReason,
  raw: String,
) -> Bool {
  // Explicit false end_turn or interrupted incomplete status keeps the turn open.
  case wire.field(response, "end_turn") {
    Ok(json.Bool(False)) -> False
    _ -> stop == message.Stop && raw != "interrupted"
  }
}

// This terminal observation is advisory, never a request option or a grant.
// Retain only a bounded program identifier; arbitrary response metadata must
// not enter durable diagnostics or replay as provider instructions.
/// Projects the terminal response's bounded cybersecurity access identifier.
fn returned_access(response: JsonValue) -> List(#(String, JsonValue)) {
  let program =
    response
    |> wire.field("access_programs")
    |> result.try(wire.string_field(_, "cyber"))
  let metadata = {
    use program <- result.map(program)
    use <- bool.guard(
      string.is_empty(program) || string.byte_size(program) > 64,
      [],
    )

    // Unknown future identifiers remain observable if they use the same token
    // alphabet. Invalid optional metadata cannot invalidate verified content.
    use <- bool.guard(
      !list.all(string.to_utf_codepoints(program), fn(codepoint) {
        let codepoint = string.utf_codepoint_to_int(codepoint)
        { codepoint >= 97 && codepoint <= 122 }
        || { codepoint >= 48 && codepoint <= 57 }
        || codepoint == 95
        || codepoint == 45
      }),
      [],
    )
    [#("access_programs", json.Object([#("cyber", json.String(program))]))]
  }
  result.unwrap(metadata, [])
}

// Wire output order and delta arrival order can differ under interleaving.
// This permutation keeps durable block indices equal to the emitted indices,
// while the compact replay template restores the provider's own item order.
/// Orders durable assistant blocks by delta index and normalizes replay ranks.
fn order_blocks(
  order: List(Int),
  blocks: List(message.AssistantBlock),
) -> #(List(message.AssistantBlock), List(Int)) {
  let sorted =
    list.zip(order, blocks)
    |> list.index_map(fn(pair, provider_index) {
      #(pair.0, provider_index, pair.1)
    })
    |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
  let content = list.map(sorted, fn(entry) { entry.2 })
  let dense_order =
    sorted
    |> list.index_map(fn(entry, content_index) { #(entry.1, content_index) })
    |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
    |> list.map(fn(pair) { pair.1 })
  #(content, dense_order)
}

/// Returns the emitted block indices for a completed item.
fn block_order(item: Item) -> List(Int) {
  let parts = list.sort(item.parts, fn(a, b) { int.compare(a.index, b.index) })

  // Map item parts to their allocated stream block indices.
  case item.kind {
    Function(block:, ..) -> [block]
    Timing(_) -> []
    Message -> list.map(parts, fn(part) { part.block })
    Thought ->
      case parts, item.empty_block {
        [], Some(block) -> [block]
        _, _ ->
          list.append(
            list.filter(parts, fn(part) { part.kind == Summary }),
            list.filter(parts, fn(part) { part.kind == Reasoning }),
          )
          |> list.map(fn(part) { part.block })
      }
  }
}

// The credential channel determines billing identity, independently of model
// names or configured rate cards. Subscription tokens do not measure credits.
fn billing(api: String) -> usage_evidence.Billing {
  case api == subscription_api_name {
    True -> usage_evidence.ChatGptPlan
    False -> usage_evidence.Api
  }
}

// A terminal replaces the previous snapshot. Missing final usage retains any
// measured prefix as partial; absence never establishes a remote zero cost.
/// Validates and records usage metadata in accumulator.
fn record_usage(
  acc: Accumulator,
  response: JsonValue,
  coverage: usage_evidence.Coverage,
) -> Result(Accumulator, Nil) {
  // Extract and record usage metadata if present in response.
  case wire.field(response, "usage") {
    Error(Nil) -> Ok(acc)
    Ok(value) -> {
      use Nil <- result.try(validate_usage(value))
      let required = [
        "input_tokens",
        "output_tokens",
        "input_tokens_details.cached_tokens",
      ]
      let witness = usage_witness.observe(acc.witness, value, required)
      let evidence =
        response_usage_evidence(witness, value, coverage, billing(acc.api))
      Ok(Accumulator(..acc, witness:, usage: usage(value, evidence, acc.usage)))
    }
  }
}

// Final output must be present in the terminal itself; an initial zero output
// cannot establish that the provider did no work after its created event.
/// Builds evidence record for response usage metadata based on coverage.
fn response_usage_evidence(
  witness: usage_witness.Witness,
  value: JsonValue,
  coverage: usage_evidence.Coverage,
  source: usage_evidence.Billing,
) -> usage_evidence.Evidence {
  case coverage, wire.int_field(value, "output_tokens") {
    usage_evidence.Complete, Ok(_) ->
      usage_witness.finished(
        witness,
        ["input_tokens", "output_tokens", "input_tokens_details.cached_tokens"],
        source,
      )
    usage_evidence.Complete, Error(Nil) | usage_evidence.Partial, _ ->
      usage_witness.snapshot(witness, source)
  }
}

// Present malformed counts cannot masquerade as omitted counts. Compatible
// endpoints may omit fields; integer bounds retain the shared clamping policy.
/// Validates usage metadata structure and numeric field types.
fn validate_usage(value: JsonValue) -> Result(Nil, Nil) {
  // Ensure usage value is a JSON object.
  use fields <- result.try(case value {
    json.Object(fields:) -> Ok(fields)
    json.Null
    | json.Bool(_)
    | json.Int(_)
    | json.Float(_)
    | json.String(_)
    | json.Array(_) -> Error(Nil)
  })

  use Nil <- result.try(
    validate_counts(fields, ["input_tokens", "output_tokens", "total_tokens"]),
  )
  use Nil <- result.try(
    validate_details(fields, "input_tokens_details", [
      "cached_tokens",
      "cache_write_tokens",
    ]),
  )
  validate_details(fields, "output_tokens_details", ["reasoning_tokens"])
}

/// Validates nested details object contains valid counts.
fn validate_details(
  fields: List(#(String, JsonValue)),
  name: String,
  counts: List(String),
) -> Result(Nil, Nil) {
  case list.key_find(fields, name) {
    Error(Nil) | Ok(json.Null) -> Ok(Nil)
    Ok(json.Object(fields:)) -> validate_counts(fields, counts)
    Ok(json.Bool(_))
    | Ok(json.Int(_))
    | Ok(json.Float(_))
    | Ok(json.String(_))
    | Ok(json.Array(_)) -> Error(Nil)
  }
}

/// Validates that specified count keys have integer or null values.
fn validate_counts(
  fields: List(#(String, JsonValue)),
  names: List(String),
) -> Result(Nil, Nil) {
  use _ <- result.map(
    list.try_map(names, fn(name) {
      case list.key_find(fields, name) {
        Error(Nil) | Ok(json.Null) | Ok(json.Int(_)) -> Ok(Nil)
        Ok(json.Bool(_))
        | Ok(json.Float(_))
        | Ok(json.String(_))
        | Ok(json.Array(_))
        | Ok(json.Object(_)) -> Error(Nil)
      }
    }),
  )
  Nil
}

// Reported input includes cache reads and writes. Clamp before subtracting so
// the split conserves the whole prompt even when a proxy reports impossible counts.
/// Computes canonical usage token counters from wire usage object.
fn usage(
  value: JsonValue,
  evidence: usage_evidence.Evidence,
  previous: message.Usage,
) -> message.Usage {
  let prompt =
    wire.count_field_or(
      value,
      "input_tokens",
      previous.input + previous.cache_read + previous.cache_write,
    )
  let output = wire.count_field_or(value, "output_tokens", previous.output)
  let input_details =
    result.unwrap(wire.field(value, "input_tokens_details"), json.Null)
  let output_details =
    result.unwrap(wire.field(value, "output_tokens_details"), json.Null)
  let cache_read =
    int.min(
      prompt,
      wire.count_field_or(input_details, "cached_tokens", previous.cache_read),
    )
  let cache_write =
    int.min(
      prompt - cache_read,
      wire.count_field_or(
        input_details,
        "cache_write_tokens",
        previous.cache_write,
      ),
    )
  message.Usage(
    evidence:,
    input: prompt - cache_read - cache_write,
    output:,
    cache_read:,
    cache_write:,
    cache_write_1h: None,
    reasoning: option.or(
      wire.optional_count_field(output_details, "reasoning_tokens"),
      previous.reasoning,
    ),
    total_tokens: wire.count_field_or(value, "total_tokens", prompt + output),
    cost: message.UsageCost(0.0, 0.0, 0.0, 0.0, 0.0),
  )
}

//// The OpenAI-compatible chat-completions adapter.
////
//// Same shape as the Anthropic adapter, in the chat-completions dialect:
//// `build_request` produces a streaming `/chat/completions` request, and
//// `response_machine` folds the SSE stream — unnamed events whose `data:`
//// is a chunk JSON document, terminated by the literal `[DONE]` — into
//// deltas and one settled assistant message. Tool calls arrive as
//// `choices[0].delta.tool_calls` fragments carrying a provider-side
//// index; text and reasoning arrive as bare string fragments.
////
//// Normative behavior mirrors the Anthropic adapter: total
//// `finish_reason` mapping with unknown values settling as
//// `Failed(UnmappedStopReason)` in-band, and adapter-computed overflow
//// settling as `error` with the canonical overflow message. Usage is
//// extracted from the final usage chunk (`stream_options.include_usage`
//// is always requested): `prompt_tokens` covers the whole prompt, so the
//// cached halves are split back out of it — `cached_tokens` becomes
//// `cache_read`, `cache_write_tokens` becomes `cache_write`, and what
//// remains is `input`, which is the vocabulary the ledger shares with
//// the Anthropic adapter. Usage counters are
//// clamped into `[0, wire.max_usage_count]` at the read (see
//// `provider/internal/wire`'s module documentation), so no count an
//// untrusted proxy reports can ever reach a settled message the durable
//// planes cannot encode; beyond that range check the counters remain
//// provider-reported facts that steer accounting and overflow
//// classification only.
////
//// This dialect declares no cache breakpoints, and that is not an
//// omission: OpenAI-compatible prompt caching is automatic. The server
//// matches the rendered prefix by itself on any prompt over the model's
//// minimum, with no per-block marker to place and no request field to
//// set. What the adapter owes caching is therefore only prefix
//// stability, which it already has — the system prompt is emitted as the
//// first message, ahead of all history, and every field below it is
//// built in a fixed order from the request. The optional
//// `prompt_cache_key` routing hint is deliberately not sent: it wants a
//// stable per-session identifier, which no value in `ProviderRequest`
//// supplies, and inventing one here would be a guess rather than a
//// routing improvement.
////
//// The API key is accepted as an argument and written into one
//// `authorization` header; it is never stored in the accumulator, any
//// event, or any error (spec §3.3 invariant 4).
////
//// ## Flow
////
//// `build_request` → `encode_messages` → `response_machine` → `on_chunk` → `handle_sse` → `handle_chunk_document` → `retained_identity` → `handle_delta` → `settle`
////
//// 1. `build_request` writes the streaming request body and hands the system
////    prompt and transcript to `encode_messages`.
//// 2. `encode_messages` puts the system prompt first, lifts tool-result
////    images into a user turn with `move_tool_images`, and encodes the rest
////    message by message with `encode_message`.
//// 3. `response_machine` starts an `Accumulator` and wires the transport's
////    callbacks to it.
//// 4. `on_chunk` feeds a 200 body to the SSE parser and each event to
////    `handle_sse`; other statuses collect the error body for `http_error`.
//// 5. `handle_sse` settles at the `[DONE]` sentinel and otherwise parses the
////    chunk; `handle_document` turns an embedded `"error"` into an in-band
////    failure and `handle_chunk_document` records usage and the first choice.
//// 6. `handle_choice` reads the delta with `handle_delta` (text, reasoning,
////    tool-call fragments) and then the `"finish_reason"` through
////    `apply_finish_reason`.
//// 7. `settle` builds the one assistant message in `settle_with_stop`;
////    `on_end` reaches it through `settle_or_disconnect` when the provider
////    closed without a sentinel.

import core/accounting
import core/corruption.{type CorruptionReport}
import core/json.{type JsonValue}
import core/message.{
  type AgentMessage, type StopReason, type Usage, AssistantMessage,
  AssistantText, AssistantThinking, AssistantToolCall, CustomMessage, Errored,
  Length, Stop, ToolCall, ToolResultImage, ToolResultMessage, ToolResultText,
  ToolUse, Usage, UsageCost, UserImage, UserMessage, UserText,
}
import core/origin
import core/usage_evidence
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import json_codec
import provider/http.{type HttpRequest, HttpRequest}
import provider/internal/diagnostic
import provider/internal/usage_witness
import provider/internal/wire
import provider/model.{
  type ProviderRequest, type ResolvedModel, type ToolSpec, ThinkingHigh,
  ThinkingLow, ThinkingMedium, ThinkingOff,
}
import provider/retry
import provider/stream.{
  type ResponseMachine, type SseEvent, type StreamEvent, Delta, Failed,
  HttpError, MalformedStream, ResponseMachine, Settled, SseMalformed, SseMessage,
  StreamDisconnected, StreamError, TextDelta, ThinkingDelta, ToolCallDelta,
  UnmappedStopReason,
}

/// The `api` string stamped on assistant messages produced here.
pub const api_name = "openai-completions"

// Same negligible-output guard as the Anthropic adapter; see there.
const negligible_output_tokens = 64

// --- request construction -----------------------------------------------

/// Builds the streaming chat-completions request. `base_url` includes the
/// API root (e.g. `"https://api.openai.com/v1"`); the key flows into the
/// `authorization` header and nowhere else.
///
/// Thinking levels map to `reasoning_effort` `"low"` / `"medium"` /
/// `"high"`; `ThinkingOff` sends no reasoning field. Assistant thinking
/// blocks are not replayed — the chat-completions dialect has no
/// interoperable encrypted-reasoning replay — and `CustomMessage` values
/// are skipped as in the Anthropic adapter.
///
/// ## Examples
///
/// ```gleam
/// // openai.build_request(
/// //   base_url: "https://api.openai.com/v1",
/// //   api_key: key,
/// //   resolved: resolved,
/// //   request: request,
/// // ) // -> HttpRequest(method: "POST", url: ".../chat/completions", ..)
/// ```
///
pub fn build_request(
  base_url base_url: String,
  api_key api_key: String,
  resolved resolved: ResolvedModel,
  request request: ProviderRequest,
) -> HttpRequest {
  let max_tokens =
    option.unwrap(request.max_output_tokens, resolved.max_output_tokens)

  // Map model thinking configuration into OpenAI reasoning effort parameter.
  let reasoning_effort = case resolved.thinking {
    ThinkingOff -> None
    ThinkingLow -> Some("low")
    ThinkingMedium -> Some("medium")
    ThinkingHigh | model.ThinkingXHigh | model.ThinkingMax -> Some("high")
    model.ThinkingPersistent -> None
  }

  let body =
    json.Object(
      list.flatten([
        [
          #("model", json.String(resolved.model_id)),
          #("stream", json.Bool(True)),
          #(
            "stream_options",
            json.Object([#("include_usage", json.Bool(True))]),
          ),
          #("max_completion_tokens", json.Int(max_tokens)),
        ],
        case reasoning_effort {
          Some(effort) -> [#("reasoning_effort", json.String(effort))]
          None -> []
        },
        case request.tools {
          [] -> []
          tools -> [#("tools", json.Array(list.map(tools, encode_tool)))]
        },
        [#("messages", json.Array(encode_messages(request)))],
      ]),
    )
  HttpRequest(
    method: "POST",
    url: base_url <> "/chat/completions",
    headers: [
      #("authorization", "Bearer " <> api_key),
      #("content-type", "application/json"),
      #("accept", "text/event-stream"),
    ],
    body: json_codec.to_string(body),
  )
}

/// Encodes a tool specification into an OpenAI function declaration object.
fn encode_tool(tool: ToolSpec) -> JsonValue {
  json.Object([
    #("type", json.String("function")),
    #(
      "function",
      json.Object([
        #("name", json.String(tool.name)),
        #("description", json.String(tool.description)),
        #("parameters", tool.input_schema),
      ]),
    ),
  ])
}

/// Encodes provider request messages into OpenAI chat completion messages.
fn encode_messages(request: ProviderRequest) -> List(JsonValue) {
  // Encode system prompt when present.
  let system = case request.system {
    Some(system) -> [
      json.Object([
        #("role", json.String("system")),
        #("content", json.String(system)),
      ]),
    ]
    None -> []
  }

  let messages = move_tool_images(request.messages, [], [])
  list.append(system, list.filter_map(messages, encode_message))
}

// Chat Completions tool messages carry text, while image_url belongs in a
// user message. Collect images across a whole tool-result batch before adding
// that user turn: inserting it between parallel results leaves calls pending.
// This is a wire-only projection; durable messages keep their original roles.
/// Projects tool result images into separate user turns so tool turns carry text only.
fn move_tool_images(
  messages: List(AgentMessage),
  pending: List(message.UserBlock),
  collected: List(AgentMessage),
) -> List(AgentMessage) {
  // Process messages extracting tool result images into pending user turns.
  case messages {
    [] -> list.reverse(flush_tool_images(pending, collected))
    [CustomMessage(..), ..rest] -> move_tool_images(rest, pending, collected)
    [ToolResultMessage(content:, tool_call_id:, ..) as entry, ..rest] -> {
      let images =
        list.filter_map(content, fn(block) {
          case block {
            ToolResultImage(data:, mime_type:) -> Ok(UserImage(data, mime_type))
            ToolResultText(..) -> Error(Nil)
          }
        })

      // A caption retains the producing call when several reads share a batch.
      let pending = case images {
        [] -> pending
        _ ->
          list.fold(
            [
              UserText("Images from tool call " <> tool_call_id <> ":", None),
              ..images
            ],
            pending,
            fn(acc, block) { [block, ..acc] },
          )
      }

      move_tool_images(rest, pending, [entry, ..collected])
    }
    [entry, ..rest] ->
      move_tool_images(rest, [], [
        entry,
        ..flush_tool_images(pending, collected)
      ])
  }
}

/// Emits accumulated pending tool images as an extra user message.
fn flush_tool_images(
  pending: List(message.UserBlock),
  collected: List(AgentMessage),
) -> List(AgentMessage) {
  case pending {
    [] -> collected
    _ -> [
      UserMessage(content: list.reverse(pending), timestamp: 0, origin: None),
      ..collected
    ]
  }
}

/// Encodes a single agent message into an OpenAI chat completion message.
fn encode_message(message: AgentMessage) -> Result(JsonValue, Nil) {
  // Map message role to appropriate wire schema.
  case message {
    UserMessage(content:, origin:, ..) ->
      Ok(
        json.Object([
          #("role", json.String("user")),
          #(
            "content",
            json.Array(list.map(
              origin.project(content, origin),
              encode_user_block,
            )),
          ),
        ]),
      )
    AssistantMessage(content:, ..) -> {
      let text =
        content
        |> list.filter_map(assistant_text_block)
        |> string.concat
      let tool_calls = list.filter_map(content, assistant_tool_call_block)
      Ok(
        json.Object(
          list.flatten([
            [#("role", json.String("assistant"))],
            // "Either content or tool_calls, but never neither": an
            // all-tool-call turn sends null content.
            case text, tool_calls {
              "", [_, ..] -> [#("content", json.Null)]
              _, _ -> [#("content", json.String(text))]
            },
            case tool_calls {
              [] -> []
              calls -> [#("tool_calls", json.Array(calls))]
            },
          ]),
        ),
      )
    }
    ToolResultMessage(tool_call_id:, content:, is_error: _, ..) ->
      Ok(
        json.Object([
          #("role", json.String("tool")),
          #("tool_call_id", json.String(tool_call_id)),
          #(
            "content",
            json.String(
              content
              |> list.filter_map(tool_result_text_block)
              |> string.concat,
            ),
          ),
        ]),
      )
    CustomMessage(schema: _, payload: _) -> Error(Nil)
  }
}

/// Extracts text content from an assistant text block.
fn assistant_text_block(block: message.AssistantBlock) -> Result(String, Nil) {
  case block {
    AssistantText(text:, text_signature: _) -> Ok(text)
    _ -> Error(Nil)
  }
}

/// Encodes an assistant tool call block into wire JSON.
fn assistant_tool_call_block(
  block: message.AssistantBlock,
) -> Result(JsonValue, Nil) {
  case block {
    AssistantToolCall(call:) -> Ok(encode_tool_call(call))
    _ -> Error(Nil)
  }
}

/// Extracts text content from a tool result block.
fn tool_result_text_block(
  block: message.ToolResultBlock,
) -> Result(String, Nil) {
  case block {
    ToolResultText(text:, text_signature: _) -> Ok(text)
    ToolResultImage(data: _, mime_type: _) -> Error(Nil)
  }
}

/// Encodes a tool call record into an OpenAI tool_calls wire object.
fn encode_tool_call(call: message.ToolCall) -> JsonValue {
  let ToolCall(id:, name:, arguments:, thought_signature: _, namespace: _) =
    call
  json.Object([
    #("id", json.String(id)),
    #("type", json.String("function")),
    #(
      "function",
      json.Object([
        #("name", json.String(name)),
        #("arguments", json.String(json_codec.to_string(arguments))),
      ]),
    ),
  ])
}

/// Encodes a user block into an OpenAI content part object.
fn encode_user_block(block: message.UserBlock) -> JsonValue {
  case block {
    UserText(text:, text_signature: _) ->
      json.Object([#("type", json.String("text")), #("text", json.String(text))])
    UserImage(data:, mime_type:) ->
      json.Object([
        #("type", json.String("image_url")),
        #(
          "image_url",
          json.Object([
            #("url", json.String("data:" <> mime_type <> ";base64," <> data)),
          ]),
        ),
      ])
  }
}

// --- stop-reason mapping ------------------------------------------------

/// Maps a raw `finish_reason` to the harness vocabulary. Total over known
/// values; `Error(Nil)` for unknown values, which the caller surfaces as
/// `Failed(UnmappedStopReason)` — never a crash.
///
/// ## Examples
///
/// ```gleam
/// assert openai.map_finish_reason("tool_calls")
///   == Ok(#(message.ToolUse, option.None))
/// ```
///
/// ```gleam
/// assert openai.map_finish_reason("novel_reason") == Error(Nil)
/// ```
///
pub fn map_finish_reason(
  raw: String,
) -> Result(#(StopReason, Option(String)), Nil) {
  case raw {
    "stop" -> Ok(#(Stop, None))
    "length" -> Ok(#(Length, None))
    "tool_calls" -> Ok(#(ToolUse, None))

    // The legacy function-calling dialect some proxies still emit.
    "function_call" -> Ok(#(ToolUse, None))
    "content_filter" ->
      Ok(#(Errored, Some("provider finish_reason: content_filter")))
    _ -> Error(Nil)
  }
}

// Missing cache partition counts leave allocation and pricing provisional.
const required_usage_fields = [
  "prompt_tokens",
  "completion_tokens",
  "prompt_tokens_details.cached_tokens",
]

// --- response accumulation ----------------------------------------------

/// The pure streamed-response state for one chat-completions attempt.
pub opaque type Accumulator {
  /// Invariants: `blocks` is in reverse arrival order and each block's
  /// `index` is its synthetic arrival position; `status` is 0 until the
  /// response status arrives; once `done` is `True` no further event
  /// changes anything.
  Accumulator(
    resolved: ResolvedModel,
    now: Int,
    status: Int,
    retry_after_ms: Option(Int),
    error_body: BitArray,
    sse: stream.SseParser,
    blocks: List(OaBlock),
    prompt_tokens: Int,
    completion_tokens: Int,
    cached_tokens: Int,
    cache_write_tokens: Int,
    total_tokens: Option(Int),
    reasoning_tokens: Option(Int),
    stop: Option(StopReason),
    raw_stop: Option(String),
    error_message: Option(String),
    response_id: Option(String),
    response_model: Option(String),
    done: Bool,
    /// Fixed count paths distinguish numeric defaults from reported buckets.
    witness: usage_witness.Witness,
    /// Only a final usage witness can establish complete output measurement.
    evidence: usage_evidence.Evidence,
  )
}

// Blocks carry a synthetic index — the arrival position — because the
// chat-completions dialect has no content-block indices of its own.
// Tool calls additionally remember the provider's tool_calls index for
// fragment routing.
type OaBlock {
  OaText(index: Int, text: String)
  OaThinking(index: Int, thinking: String)
  OaTool(
    index: Int,
    provider_index: Int,
    call_id: String,
    name: String,
    arguments_json: String,
  )
}

/// The response machine for one chat-completions request attempt. `now`
/// is the Unix-ms timestamp stamped on the settled assistant message.
///
/// ## Examples
///
/// ```gleam
/// // let machine = openai.response_machine(resolved, now: 1000)
/// // stream.run(transport, request, machine, deliver, within: 300_000)
/// ```
///
pub fn response_machine(
  resolved: ResolvedModel,
  now now: Int,
) -> ResponseMachine(Accumulator) {
  ResponseMachine(
    init: Accumulator(
      resolved:,
      now:,
      status: 0,
      retry_after_ms: None,
      error_body: <<>>,
      sse: stream.new_parser(),
      blocks: [],
      prompt_tokens: 0,
      completion_tokens: 0,
      cached_tokens: 0,
      cache_write_tokens: 0,
      total_tokens: None,
      reasoning_tokens: None,
      stop: None,
      raw_stop: None,
      error_message: None,
      response_id: None,
      response_model: None,
      done: False,
      witness: usage_witness.new(),
      evidence: usage_evidence.unknown(usage_evidence.Api),
    ),
    on_status: fn(acc, status, headers) {
      Accumulator(..acc, status:, retry_after_ms: wire.retry_after_ms(headers))
    },
    on_chunk: on_chunk,
    on_end: on_end,
    usage: build_usage,
    on_failure: fn(acc, reason) { fail(acc, stream.TransportFailed(reason:)).1 },
  )
}

/// Feeds response chunks into the SSE parser and handles produced events.
fn on_chunk(
  acc: Accumulator,
  chunk: BitArray,
) -> #(Accumulator, List(StreamEvent)) {
  use <- bool.guard(when: acc.done, return: #(acc, []))

  // Process 200 streaming chunks or append to error body buffer.
  case acc.status {
    200 -> {
      let #(sse, sse_events) = stream.feed(acc.sse, chunk)
      let acc = Accumulator(..acc, sse:)
      let #(acc, reversed_events) =
        list.fold(sse_events, #(acc, []), fn(folded, sse_event) {
          let #(acc, reversed_events) = folded
          let #(acc, new_events) = handle_sse(acc, sse_event)
          #(
            acc,
            list.fold(new_events, reversed_events, fn(events, event) {
              [event, ..events]
            }),
          )
        })
      #(acc, list.reverse(reversed_events))
    }
    _ ->
      case diagnostic.append_error_body(acc.error_body, chunk) {
        Ok(error_body) -> #(Accumulator(..acc, error_body:), [])
        Error(Nil) ->
          fail(
            acc,
            MalformedStream(corruption_report(
              "an error response no larger than 65536 bytes",
              "provider error response exceeded its byte budget",
            )),
          )
      }
  }
}

/// Settle response on stream completion or handle error status.
fn on_end(acc: Accumulator) -> List(StreamEvent) {
  use <- bool.guard(when: acc.done, return: [])

  // Check HTTP status code to settle or fail stream.
  case acc.status {
    200 -> settle_or_disconnect(acc)
    status -> fail(acc, http_error(status, acc)).1
  }
}

// Some compatible providers end the stream without a `[DONE]` sentinel;
// a recorded finish_reason still settles the response.
/// Settles accumulator if stop reason was reached or fails with disconnection.
fn settle_or_disconnect(acc: Accumulator) -> List(StreamEvent) {
  case acc.stop {
    Some(_) -> settle(acc).1
    None ->
      fail(
        acc,
        StreamDisconnected(
          context: "response body ended before a finish_reason",
        ),
      ).1
  }
}

// Parses the collected error body — `{"error":{"message","type","code"}}`
// — into a redacted HttpError.
/// Formats an HTTP error response using structured error fields or body excerpt.
fn http_error(status: Int, acc: Accumulator) -> stream.ProviderError {
  let body_text = result.unwrap(bit_array.to_string(acc.error_body), "")
  let error_field =
    json_codec.parse(body_text)
    |> result.replace_error(Nil)
    |> result.try(wire.field(_, "error"))

  // Decode structured error object or fallback to excerpt.
  case error_field {
    Ok(error) ->
      HttpError(
        status:,
        api_error_type: result.lazy_unwrap(
          wire.string_field(error, "type"),
          or: fn() { wire.string_field_or(error, "code", or: "") },
        ),
        message: wire.string_field_or(error, "message", or: ""),
        retry_after_ms: acc.retry_after_ms,
      )
    Error(Nil) ->
      HttpError(
        status:,
        api_error_type: "",
        message: excerpt(body_text),
        retry_after_ms: acc.retry_after_ms,
      )
  }
}

fn excerpt(text: String) -> String {
  case string.byte_size(text) > 400 && string.length(text) > 400 {
    True -> string.slice(text, 0, 400) <> "…"
    False -> text
  }
}

/// Handles parsed SSE event messages or framing errors.
fn handle_sse(
  acc: Accumulator,
  event: SseEvent,
) -> #(Accumulator, List(StreamEvent)) {
  case event {
    SseMalformed(reason:) ->
      fail(acc, MalformedStream(corruption_report("a utf-8 sse line", reason)))
    SseMessage(event: _, data: "[DONE]") -> settle(acc)
    SseMessage(event: _, data:) -> handle_sse_data(acc, data)
  }
}

/// Parses SSE message data string into a JSON document.
fn handle_sse_data(
  acc: Accumulator,
  data: String,
) -> #(Accumulator, List(StreamEvent)) {
  use document <- or_fail(json_codec.parse(data), acc, MalformedStream)
  handle_document(acc, document, string.byte_size(data))
}

// A chunk document carrying its own `error` field is how some
// compatible proxies report a mid-stream failure (rather than an
// out-of-band `error` SSE event, which this dialect does not define).
/// Inspects chunk document for proxy error field or candidate choices.
fn handle_document(
  acc: Accumulator,
  document: JsonValue,
  document_bytes: Int,
) -> #(Accumulator, List(StreamEvent)) {
  case wire.field(document, "error") {
    Ok(error) ->
      fail(
        acc,
        StreamError(
          api_error_type: wire.string_field_or(error, "type", or: ""),
          message: wire.string_field_or(error, "message", or: ""),
          retry_after_ms: None,
        ),
      )
    Error(Nil) -> handle_chunk_document(acc, document, document_bytes)
  }
}

/// Constructs a structured corruption report for malformed stream data.
fn corruption_report(expected: String, context: String) -> CorruptionReport {
  corruption.report(
    at: "provider/adapter/openai",
    on: "provider stream",
    expected:,
    context:,
  )
}

/// Processes valid chunk document, extracting usage and choice deltas.
fn handle_chunk_document(
  acc: Accumulator,
  document: JsonValue,
  document_bytes: Int,
) -> #(Accumulator, List(StreamEvent)) {
  let acc =
    Accumulator(
      ..acc,
      response_id: option.or(
        retained_identity(document, "id", document_bytes),
        acc.response_id,
      ),
      response_model: option.or(
        retained_identity(document, "model", document_bytes),
        acc.response_model,
      ),
    )

  // Extract usage metadata if present in chunk.
  let acc = case wire.field(document, "usage") {
    Ok(usage) -> extract_usage(acc, usage)
    Error(Nil) -> acc
  }

  // Process stream choice deltas if choices array is present.
  let #(acc, events) = case wire.array_field(document, "choices") {
    Ok([choice, ..]) -> handle_choice(acc, choice)
    _ -> #(acc, [])
  }

  // Only a usage-bearing document at the output boundary can establish the
  // final count. EOF with an earlier snapshot retains partial evidence.
  let evidence = final_usage_evidence(acc, document)
  #(Accumulator(..acc, evidence:), events)
}

// Response identity survives the event document in the accumulator and settled
// message. Copy only a bounded field from a much larger event; copying every
// JSON string penalizes callers that continue to own the entire document.
/// Extracts and bounds a response identity string field from document.
fn retained_identity(
  document: JsonValue,
  key: String,
  document_bytes: Int,
) -> Option(String) {
  wire.string_field(document, key)
  |> result.map(fn(text) {
    let size = string.byte_size(text)

    // Materialize bounded slice if string is oversized.
    case size > 64 && size <= 256 && document_bytes >= size * 8 {
      // OTP 29 already materializes slices up to 64 bytes. A second, empty
      // chunk makes concatenation materialize larger selected fields too.
      True -> string.concat([text, ""])
      False -> text
    }
  })
  |> option.from_result
}

// Required input/cache witnesses may come from earlier snapshots, but the
// final generated count must be reported after output has finished.
/// Validates final usage evidence once generation completes.
fn final_usage_evidence(
  acc: Accumulator,
  document: JsonValue,
) -> usage_evidence.Evidence {
  case acc.done, acc.stop, wire.field(document, "usage") {
    False, Some(_), Ok(usage) ->
      case wire.int_field(usage, "completion_tokens") {
        Ok(_) ->
          usage_witness.finished(
            acc.witness,
            required_usage_fields,
            usage_evidence.Api,
          )
        Error(Nil) -> acc.evidence
      }
    _, _, _ -> acc.evidence
  }
}

// Every count defaults to the accumulator's current value, never to zero,
// so a later chunk carrying a partial usage object cannot erase counts an
// earlier chunk already reported (mirrors the Anthropic adapter's
// handle_message_start).
/// Merges usage tokens and witness observations into accumulator.
fn extract_usage(acc: Accumulator, usage: JsonValue) -> Accumulator {
  let witness = usage_witness.observe(acc.witness, usage, required_usage_fields)
  Accumulator(
    ..acc,
    witness:,
    evidence: usage_witness.snapshot(witness, usage_evidence.Api),
    prompt_tokens: wire.count_field_or(
      usage,
      "prompt_tokens",
      or: acc.prompt_tokens,
    ),
    completion_tokens: wire.count_field_or(
      usage,
      "completion_tokens",
      or: acc.completion_tokens,
    ),
    total_tokens: option.or(
      wire.optional_count_field(usage, "total_tokens"),
      acc.total_tokens,
    ),
    cached_tokens: nested_count_or(
      usage,
      "prompt_tokens_details",
      "cached_tokens",
      acc.cached_tokens,
    ),
    // Endpoints that report no cache-write count leave this at zero,
    // which is the honest reading: nothing was reported.
    cache_write_tokens: nested_count_or(
      usage,
      "prompt_tokens_details",
      "cache_write_tokens",
      acc.cache_write_tokens,
    ),
    reasoning_tokens: nested_optional_count(
      usage,
      "completion_tokens_details",
      "reasoning_tokens",
      acc.reasoning_tokens,
    ),
  )
}

// Reads a counter nested one object down (`usage.prompt_tokens_details.
// cached_tokens`), defaulting to `previous` when either level is absent —
// mirrors the flat counters above, which default to the accumulator
// rather than to zero.
/// Extracts nested count property defaulting to previous count.
fn nested_count_or(
  document: JsonValue,
  field: String,
  key: String,
  previous: Int,
) -> Int {
  case wire.field(document, field) {
    Ok(nested) -> wire.count_field_or(nested, key, or: previous)
    Error(Nil) -> previous
  }
}

// The `Option`-valued sibling of `nested_count_or`, for counters with no
// natural zero default (reasoning tokens: absent means "not reported",
// not "reported as zero").
/// Extracts optional nested count property defaulting to previous optional count.
fn nested_optional_count(
  document: JsonValue,
  field: String,
  key: String,
  previous: Option(Int),
) -> Option(Int) {
  case wire.field(document, field) {
    Ok(nested) -> option.or(wire.optional_count_field(nested, key), previous)
    Error(Nil) -> previous
  }
}

/// Evaluates choice delta and finish reason from a choice object.
fn handle_choice(
  acc: Accumulator,
  choice: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  let finish = wire.string_field(choice, "finish_reason")

  // Apply delta content if present in choice.
  let #(acc, events) = case wire.field(choice, "delta") {
    Ok(delta) -> handle_delta(acc, delta)
    Error(Nil) -> #(acc, [])
  }

  // Handle finish reason or prioritize delta failure event.
  case events, finish {
    // A failure emitted by the delta handler wins; drop the finish.
    [Failed(..), ..], _ -> #(acc, events)
    _, Error(Nil) -> #(acc, events)
    _, Ok(raw) -> apply_finish_reason(acc, raw, events)
  }
}

/// Maps raw finish reason string and sets accumulator stop state.
fn apply_finish_reason(
  acc: Accumulator,
  raw: String,
  events: List(StreamEvent),
) -> #(Accumulator, List(StreamEvent)) {
  // Translate finish reason string to canonical StopReason.
  case map_finish_reason(raw) {
    Ok(#(stop, error_message)) -> #(
      Accumulator(
        ..acc,
        stop: Some(stop),
        raw_stop: Some(raw),
        error_message: option.or(error_message, acc.error_message),
      ),
      events,
    )
    Error(Nil) -> {
      let #(acc, failure) = fail(acc, UnmappedStopReason(raw:))
      #(acc, list.append(events, failure))
    }
  }
}

/// Dispatches delta content fragments to text, thinking, and tool call handlers.
fn handle_delta(
  acc: Accumulator,
  delta: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  // Apply text content delta if present.
  let #(acc, text_events) = case wire.string_field(delta, "content") {
    Ok("") | Error(Nil) -> #(acc, [])
    Ok(text) -> append_text(acc, text)
  }

  // Reasoning arrives under `reasoning_content` (DeepSeek and most
  // compatible servers) or `reasoning` (OpenRouter).
  let reasoning = case wire.string_field(delta, "reasoning_content") {
    Ok(thinking) -> Ok(thinking)
    Error(Nil) -> wire.string_field(delta, "reasoning")
  }

  // Apply reasoning/thinking delta if present.
  let #(acc, thinking_events) = case reasoning {
    Ok("") | Error(Nil) -> #(acc, [])
    Ok(thinking) -> append_thinking(acc, thinking)
  }

  // Apply tool call fragments if present in delta.
  let #(acc, tool_events) = case wire.array_field(delta, "tool_calls") {
    Ok(fragments) ->
      list.fold(fragments, #(acc, []), fn(folded, fragment) {
        let #(acc, events) = folded
        let #(acc, new_events) = append_tool_fragment(acc, fragment)
        #(acc, list.append(events, new_events))
      })
    Error(Nil) -> #(acc, [])
  }

  #(acc, list.flatten([text_events, thinking_events, tool_events]))
}

/// Appends text fragment to existing text block or creates new text block.
fn append_text(
  acc: Accumulator,
  text: String,
) -> #(Accumulator, List(StreamEvent)) {
  // Find active text block to append delta or allocate new block index.
  case find_text(acc.blocks) {
    Ok(index) -> {
      let blocks = list.map(acc.blocks, update_text_block(_, index, text))
      #(Accumulator(..acc, blocks:), [Delta(TextDelta(index:, text:))])
    }
    Error(Nil) -> {
      let index = list.length(acc.blocks)
      #(Accumulator(..acc, blocks: [OaText(index:, text:), ..acc.blocks]), [
        Delta(TextDelta(index:, text:)),
      ])
    }
  }
}

/// Appends text fragment to matching OaText block.
fn update_text_block(block: OaBlock, index: Int, text: String) -> OaBlock {
  case block {
    OaText(index: i, text: so_far) if i == index ->
      OaText(index: i, text: so_far <> text)
    other -> other
  }
}

/// Locates the block index of the first OaText block in blocks list.
fn find_text(blocks: List(OaBlock)) -> Result(Int, Nil) {
  case blocks {
    [] -> Error(Nil)
    [OaText(index:, text: _), ..] -> Ok(index)
    [_, ..rest] -> find_text(rest)
  }
}

/// Appends reasoning fragment to existing thinking block or creates new thinking block.
fn append_thinking(
  acc: Accumulator,
  thinking: String,
) -> #(Accumulator, List(StreamEvent)) {
  // Find active thinking block to append delta or allocate new block index.
  case find_thinking(acc.blocks) {
    Ok(index) -> {
      let blocks =
        list.map(acc.blocks, update_thinking_block(_, index, thinking))
      #(Accumulator(..acc, blocks:), [Delta(ThinkingDelta(index:, thinking:))])
    }
    Error(Nil) -> {
      let index = list.length(acc.blocks)
      #(
        Accumulator(..acc, blocks: [OaThinking(index:, thinking:), ..acc.blocks]),
        [Delta(ThinkingDelta(index:, thinking:))],
      )
    }
  }
}

/// Appends thinking fragment to matching OaThinking block.
fn update_thinking_block(
  block: OaBlock,
  index: Int,
  thinking: String,
) -> OaBlock {
  case block {
    OaThinking(index: i, thinking: so_far) if i == index ->
      OaThinking(index: i, thinking: so_far <> thinking)
    other -> other
  }
}

/// Locates the block index of the first OaThinking block in blocks list.
fn find_thinking(blocks: List(OaBlock)) -> Result(Int, Nil) {
  case blocks {
    [] -> Error(Nil)
    [OaThinking(index:, thinking: _), ..] -> Ok(index)
    [_, ..rest] -> find_thinking(rest)
  }
}

/// Appends tool call fragment to tool block accumulator and emits ToolCallDelta.
fn append_tool_fragment(
  acc: Accumulator,
  fragment: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  let provider_index = wire.int_field_or(fragment, "index", or: 0)
  let call_id = option.from_result(wire.string_field(fragment, "id"))
  let function =
    result.unwrap(wire.field(fragment, "function"), json.Object([]))
  let name = option.from_result(wire.string_field(function, "name"))
  let arguments = wire.string_field_or(function, "arguments", or: "")

  // Find existing tool call block by provider index or allocate new tool block.
  case find_tool(acc.blocks, provider_index) {
    Ok(#(index, existing_id, existing_name)) -> {
      let call_id = option.unwrap(call_id, existing_id)
      let name = option.unwrap(name, existing_name)
      let blocks =
        list.map(acc.blocks, update_tool_block(
          _,
          index,
          call_id,
          name,
          arguments,
        ))
      #(Accumulator(..acc, blocks:), [
        Delta(ToolCallDelta(index:, call_id:, name:, arguments_json: arguments)),
      ])
    }
    Error(Nil) -> {
      let index = list.length(acc.blocks)
      let call_id = option.unwrap(call_id, "")
      let name = option.unwrap(name, "")
      #(
        Accumulator(..acc, blocks: [
          OaTool(
            index:,
            provider_index:,
            call_id:,
            name:,
            arguments_json: arguments,
          ),
          ..acc.blocks
        ]),
        [
          Delta(ToolCallDelta(
            index:,
            call_id:,
            name:,
            arguments_json: arguments,
          )),
        ],
      )
    }
  }
}

/// Appends arguments and merges call ID or name on matching OaTool block.
fn update_tool_block(
  block: OaBlock,
  index: Int,
  call_id: String,
  name: String,
  arguments: String,
) -> OaBlock {
  case block {
    OaTool(index: i, provider_index: p, arguments_json:, ..) if i == index ->
      OaTool(
        index: i,
        provider_index: p,
        call_id:,
        name:,
        arguments_json: arguments_json <> arguments,
      )
    other -> other
  }
}

/// Finds tool block index, call ID, and name by provider index.
fn find_tool(
  blocks: List(OaBlock),
  provider_index: Int,
) -> Result(#(Int, String, String), Nil) {
  case blocks {
    [] -> Error(Nil)
    [OaTool(index:, provider_index: p, call_id:, name:, arguments_json: _), ..]
      if p == provider_index
    -> Ok(#(index, call_id, name))
    [_, ..rest] -> find_tool(rest, provider_index)
  }
}

// --- settlement ---------------------------------------------------------

/// Settles stream on completion or fails if finish reason is missing.
fn settle(acc: Accumulator) -> #(Accumulator, List(StreamEvent)) {
  use <- bool.guard(when: acc.done, return: #(acc, []))

  // Verify stop reason is recorded before settling.
  case acc.stop {
    None ->
      fail(
        acc,
        StreamDisconnected(context: "stream ended without a finish_reason"),
      )
    Some(stop) -> settle_with_stop(acc, stop)
  }
}

/// Finalizes stream state with settled assistant message event.
fn settle_with_stop(
  acc: Accumulator,
  stop: StopReason,
) -> #(Accumulator, List(StreamEvent)) {
  let content = build_blocks(list.reverse(acc.blocks), [])
  let usage = build_usage(acc)

  // Spec §1.5 words this as input plus cache-read, from before either
  // adapter reported a cache *write*. The quantity it names is the whole
  // prompt, so the write half belongs in the sum too; with nothing
  // cached the three terms collapse to the spec's two.
  let input_tokens = usage.input + usage.cache_read + usage.cache_write
  let overflowed =
    input_tokens > acc.resolved.context_window
    && usage.output <= negligible_output_tokens

  // Check whether request overflowed model context limit.
  let #(stop, error_message) = case overflowed {
    True -> #(
      Errored,
      Some(retry.overflow_message(
        input_tokens:,
        context_window: acc.resolved.context_window,
      )),
    )
    False -> #(stop, acc.error_message)
  }

  let assistant =
    AssistantMessage(
      content:,
      api: api_name,
      provider: acc.resolved.provider,
      model: acc.resolved.model_id,
      response_model: acc.response_model,
      response_id: acc.response_id,
      diagnostics: None,
      usage:,
      stop_reason: stop,
      deferred: None,
      error_message:,
      raw_stop_reason: acc.raw_stop,
      end_turn: option.map(acc.raw_stop, fn(raw) { raw == "stop" }),
      timestamp: acc.now,
    )

  // Unreachable by construction (the stop reason above is never
  // Pending), reported totally rather than asserted.
  use settled <- or_fail(stream.settle(assistant), acc, fn(_nil) {
    MalformedStream(corruption_report(
      "a settled assistant message",
      "stop reason pending at [DONE]",
    ))
  })
  #(Accumulator(..acc, done: True, evidence: usage.evidence), [
    Settled(message: settled, accounting: accounting.from_usage(usage)),
  ])
}

// The settlement combinator: run `then` on success, or fail the stream
// with `to_error(err)` — the adapter's counterpart to `machine/planner`'s
// `or_fault`, for the handful of settlement steps that must end the
// stream in-band rather than propagate a bare `Result`.
/// Settlement combinator failing stream if result is an Error.
fn or_fail(
  result: Result(a, e),
  acc: Accumulator,
  to_error: fn(e) -> stream.ProviderError,
  then: fn(a) -> #(Accumulator, List(StreamEvent)),
) -> #(Accumulator, List(StreamEvent)) {
  case result {
    Error(err) -> fail(acc, to_error(err))
    Ok(value) -> then(value)
  }
}

// Folds the accumulated blocks into the settled assistant content.
//
// Total: every arm produces a block. A tool call whose argument text did
// not parse is settled by `wire.tool_arguments` as a call carrying the
// failure, not raised as an error that would fail the stream, so there is
// no longer a failure mode here for the caller to settle.
/// Maps accumulated OaBlock records to canonical assistant blocks.
fn build_blocks(
  blocks: List(OaBlock),
  built: List(message.AssistantBlock),
) -> List(message.AssistantBlock) {
  case blocks {
    [] -> list.reverse(built)
    [OaText(index: _, text:), ..rest] ->
      build_blocks(rest, [AssistantText(text:, text_signature: None), ..built])
    [OaThinking(index: _, thinking:), ..rest] ->
      build_blocks(rest, [
        AssistantThinking(thinking:, thinking_signature: None, redacted: False),
        ..built
      ])
    [
      OaTool(index: _, provider_index: _, call_id:, name:, arguments_json:),
      ..rest
    ] ->
      build_blocks(rest, [
        AssistantToolCall(call: ToolCall(
          id: call_id,
          name:,
          arguments: wire.tool_arguments(arguments_json),
          thought_signature: None,
          namespace: None,
        )),
        ..built
      ])
  }
}

/// Constructs final Usage statistics record from accumulator state.
fn build_usage(acc: Accumulator) -> Usage {
  // `prompt_tokens` is the whole prompt, cached reads and cache writes
  // included; split both out so the ledger's vocabulary (`input` = tokens
  // neither read from nor written to cache) holds across adapters. The
  // clamps keep `input` non-negative whatever a proxy reports, and keep
  // `input + cache_read + cache_write` equal to `prompt_tokens`, which is
  // what makes the total below add up.
  let cache_read = int.min(acc.cached_tokens, acc.prompt_tokens)
  let cache_write =
    int.min(acc.cache_write_tokens, acc.prompt_tokens - cache_read)
  let input = acc.prompt_tokens - cache_read - cache_write
  Usage(
    evidence: acc.evidence,
    input:,
    output: acc.completion_tokens,
    cache_read:,
    cache_write:,
    // The chat-completions dialect has one cache lifetime and reports no
    // per-TTL breakdown, so there is no one-hour subset to name.
    cache_write_1h: None,
    reasoning: acc.reasoning_tokens,
    total_tokens: option.unwrap(
      acc.total_tokens,
      acc.prompt_tokens + acc.completion_tokens,
    ),
    // Adapters do not price: an adapter knows the wire dialect, not the
    // commercial arrangement behind the endpoint. `provider/pricing` holds
    // the rate card and the costing function, and the gateway applies it
    // to this settlement on the way out.
    cost: UsageCost(
      input: 0.0,
      output: 0.0,
      cache_read: 0.0,
      cache_write: 0.0,
      total: 0.0,
    ),
  )
}

/// Marks accumulator done and generates Failed terminal stream event.
fn fail(
  acc: Accumulator,
  error: stream.ProviderError,
) -> #(Accumulator, List(StreamEvent)) {
  case acc.done {
    True -> #(acc, [])
    False -> #(Accumulator(..acc, done: True), [
      Failed(error:, accounting: accounting.from_usage(build_usage(acc))),
    ])
  }
}

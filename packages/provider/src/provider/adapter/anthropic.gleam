//// The Anthropic Messages API adapter.
////
//// Two pure halves: `build_request` translates a provider-neutral
//// `ProviderRequest` into the Messages API wire dialect, and
//// `response_machine` folds the streamed response — SSE events
//// `message_start`, `content_block_start`, `content_block_delta`,
//// `content_block_stop`, `message_delta`, `message_stop`, `error`, and
//// `ping` — into deltas and one settled assistant message.
////
//// Normative behavior (spec §1.5):
////
//// - Stop reasons map **totally**: a stop reason this adapter does not
////   know settles the stream as `Failed(UnmappedStopReason)` in-band,
////   never a crash.
//// - Adapter-computable overflow — `usage.input + usage.cache_read`
////   exceeding the resolved context window with negligible output —
////   settles as stop reason `error` with the canonical overflow message
////   (`retry.overflow_message`), preserving the raw stop reason.
////
//// Decoding posture: SSE `data:` payloads must parse as JSON (malformed
//// data fails the stream in-band as `MalformedStream`), while *fields*
//// are read with pi's leniency — absent usage counters read as zero,
//// unknown event and delta types are ignored as the Messages API
//// versioning policy prescribes for forward compatibility. Usage
//// counters are additionally clamped into `[0, wire.max_usage_count]`
//// at the read (see `provider/internal/wire`'s module documentation),
//// so no count an untrusted proxy reports can ever reach a settled
//// message the durable planes cannot encode. The counters remain
//// provider-reported facts beyond that range check: they steer usage
//// accounting and the overflow classification below, never any
//// security decision, so a lying proxy can at worst waste a
//// compact-and-retry cycle — no worse than the failure it could inject
//// directly.
////
//// Requests carry prompt-cache breakpoints. Placement is deterministic
//// and needs no per-request configuration; the reasoning, the price
//// arithmetic, and what a history rewrite costs are written out under
//// "prompt caching" below.
////
//// The API key is accepted as an argument and written into one request
//// header; it is never stored in the accumulator, any event, or any
//// error (spec §3.3 invariant 4).
////
//// ## Flow
////
//// `build_request` → `encode_messages` → `response_machine` → `on_chunk` → `handle_sse` → `handle_message` → `settle`
////
//// 1. `build_request` assembles the wire body (model, limits, system, tools,
////    and thinking as `generation_of` the model takes it) and hands the
////    transcript to `encode_messages`.
//// 2. `encode_messages` turns each `AgentMessage` into a wire turn with
////    `to_turn`, merges neighbours of one role with `merge_turns`, and lets
////    `mark_tail_user_turns` place the rolling cache breakpoints.
//// 3. `response_machine` starts an `Accumulator` and wires the transport's
////    status, chunk, end and failure callbacks to it.
//// 4. `on_chunk` feeds a 200 body to the SSE parser and each event to
////    `handle_sse`; any other status only collects the error body, which
////    `on_end` turns into `http_error`.
//// 5. `handle_sse` parses one event's JSON and `handle_message` dispatches on
////    its type to the block, delta and usage handlers.
//// 6. `settle` runs on `"message_stop"`: `settle_with_stop` builds the content
////    with `build_blocks` and the usage with `build_usage`, applies the
////    overflow rule, and emits the one settled message. `fail` ends the
////    stream in-band wherever the path breaks.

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
pub const api_name = "anthropic-messages"

/// The `api` string for the same stream answered by a signed-in Claude agent.
///
/// It is a name of its own because the reply was made under another program's
/// instructions and another billing arrangement, and a later reader of the
/// conversation can only tell the two apart by this.
pub const agent_api_name = "claude-agent"

/// Who produced the event stream being folded.
type Source {
  /// The Messages API itself, reached with a key.
  MessagesApi

  /// A signed-in Claude agent, through a bridge that writes the same events.
  ClaudeAgent
}

// Output at or below this token count is "negligible" for the overflow
// computation: a response this short cannot be a substantive answer that
// merely tripped a counter (spec §1.5 requires the negligible-output
// guard so real answers are never discarded as overflow).
const negligible_output_tokens = 64

/// The pure streamed-response state: SSE carry, accumulated blocks,
/// usage, and settlement facts. Driven by `response_machine`.
pub opaque type Accumulator {
  /// Invariants: `blocks` is in reverse arrival order; `status` is 0
  /// until the response status arrives; once `done` is `True` no further
  /// event changes anything.
  Accumulator(
    source: Source,
    resolved: ResolvedModel,
    now: Int,
    status: Int,
    retry_after_ms: Option(Int),
    error_body: BitArray,
    sse: stream.SseParser,
    blocks: List(BlockAcc),
    input: Int,
    output: Int,
    cache_read: Int,
    cache_write: Int,
    cache_write_1h: Option(Int),
    reasoning: Option(Int),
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

type BlockAcc {
  TextAcc(index: Int, text: String)
  ThinkingAcc(index: Int, thinking: String, signature: String, redacted: Bool)
  ToolAcc(index: Int, call_id: String, name: String, arguments_json: String)
}

// --- request construction -----------------------------------------------

/// The `api` string a source stamps on its messages.
fn source_api(source: Source) -> String {
  case source {
    MessagesApi -> api_name
    ClaudeAgent -> agent_api_name
  }
}

/// How a source's tokens were paid for. A plan's tokens have no price of their
/// own, so they are never reported as ordinary API usage.
fn source_billing(source: Source) -> usage_evidence.Billing {
  case source {
    MessagesApi -> usage_evidence.Api
    ClaudeAgent -> usage_evidence.Other
  }
}

/// Builds the streaming Messages API request. The API key flows into the
/// `x-api-key` header and nowhere else.
///
/// How a thinking level is written depends on the model's generation; see
/// `thinking_fields`. A model that checks its replayed reasoning also gets
/// the beta header that lets a changed history through.
/// `CustomMessage` values are skipped — projection owns their meaning —
/// and consecutive same-role turns (tool results in particular) merge
/// into one wire message as the API requires.
///
/// Four prompt-cache breakpoints ride along on every request: two
/// one-hour ones on the session-stable head (the tool array and the
/// system prompt) and two five-minute ones rolling along the tail (the
/// last block of each of the final two user turns). See the "prompt
/// caching" section below for why those four positions and those two
/// lifetimes.
///
/// ## Examples
///
/// ```gleam
/// // anthropic.build_request(
/// //   base_url: "https://api.anthropic.com",
/// //   api_key: key,
/// //   resolved: resolved,
/// //   request: request,
/// // ) // -> HttpRequest(method: "POST", url: ".../v1/messages", ..)
/// ```
///
pub fn build_request(
  base_url base_url: String,
  api_key api_key: String,
  resolved resolved: ResolvedModel,
  request request: ProviderRequest,
) -> HttpRequest {
  build_request_with_prefix(base_url, api_key, resolved, request, None)
}

/// Builds a side request while retaining a breakpoint at its frozen base.
/// Two head markers, one frozen-user marker and one side-user marker stay
/// within the API's four-breakpoint limit, even when adjacent users merge.
///
/// ## Examples
///
/// ```gleam
/// // anthropic.build_request_with_prefix(url, key, model, request, Some(12))
/// ```
@internal
pub fn build_request_with_prefix(
  base_url base_url: String,
  api_key api_key: String,
  resolved resolved: ResolvedModel,
  request request: ProviderRequest,
  prefix prefix: Option(Int),
) -> HttpRequest {
  let max_tokens =
    option.unwrap(request.max_output_tokens, resolved.max_output_tokens)

  let generation = generation_of(resolved.model_id)

  let body =
    json.Object(
      list.flatten([
        [
          #("model", json.String(resolved.model_id)),
          #("max_tokens", json.Int(max_tokens)),
          #("stream", json.Bool(True)),
        ],
        case request.system {
          Some(system) -> [#("system", encode_system(system))]
          None -> []
        },
        thinking_fields(generation, resolved.thinking),
        case request.tools {
          [] -> []
          tools -> [#("tools", encode_tools(tools))]
        },
        [
          #(
            "messages",
            json.Array(case prefix {
              None -> encode_messages(request.messages)
              Some(count) -> encode_frozen_messages(request.messages, count)
            }),
          ),
        ],
      ]),
    )
  HttpRequest(
    method: "POST",
    url: base_url <> "/v1/messages",
    headers: [
      #("x-api-key", api_key),
      #("anthropic-version", "2023-06-01"),
      #("content-type", "application/json"),
      #("accept", "text/event-stream"),
      ..beta_headers(generation)
    ],
    body: json_codec.to_string(body),
  )
}

/// How a model takes its reasoning settings. The Messages API changed this
/// twice, and each generation refuses the settings of another with a 400.
type Generation {
  /// Reasons only when given a token budget. Every model that is not a Claude
  /// model is here too, because other vendors' endpoints copied this form.
  Budgeted

  /// Claude 4.6 to 4.8. Reasons when asked to, as much as it sees fit.
  Adaptive

  /// Claude 5 and later. Reasons unless told otherwise, and the newest of them
  /// cannot be told. They also bind a reasoning block to the conversation
  /// before it, and refuse a request that replays one after a change.
  AlwaysAdaptive
}

/// The generation a model id names. An unknown Claude id counts as the newest,
/// so a model released after this was written is asked in the current form.
fn generation_of(model_id: String) -> Generation {
  let names = fn(parts) { list.any(parts, string.contains(model_id, _)) }

  use <- bool.guard(when: !names(["claude-"]), return: Budgeted)
  use <- bool.guard(when: names(budgeted_versions), return: Budgeted)
  use <- bool.guard(when: names(adaptive_versions), return: Adaptive)
  AlwaysAdaptive
}

/// What the ids of the Claude models before 4.6 contain. `-4-2` is the date of
/// the first Claude 4 models (`claude-opus-4-20250514`), and `-4@` is the same
/// date as Vertex AI writes it.
const budgeted_versions = [
  "claude-2", "claude-3", "claude-instant", "-4-0", "-4-1", "-4-2", "-4-5",
  "-4@",
]

/// What the ids of Claude 4.6 to 4.8 contain.
const adaptive_versions = ["-4-6", "-4-7", "-4-8"]

/// The request fields that carry a thinking level.
///
/// Levels map to `thinking.budget_tokens` 2048 / 8192 / 16384 on a `Budgeted`
/// model, and to `output_config.effort` on the others. `ThinkingOff` names no
/// level. A model that reasons anyway then does so at its own default.
fn thinking_fields(
  generation: Generation,
  level: model.ThinkingLevel,
) -> List(#(String, JsonValue)) {
  case generation, budget_and_effort(level) {
    Budgeted, Some(#(budget, _effort)) -> [
      thinking_field([
        #("type", json.String("enabled")),
        #("budget_tokens", json.Int(budget)),
      ]),
    ]
    Budgeted, None | Adaptive, None -> []
    Adaptive, Some(#(_budget, effort)) -> [
      thinking_field([#("type", json.String("adaptive"))]),
      effort_field(effort),
    ]
    AlwaysAdaptive, None -> [bound_thinking_field()]
    AlwaysAdaptive, Some(#(_budget, effort)) -> [
      bound_thinking_field(),
      effort_field(effort),
    ]
  }
}

/// A level as a token budget and as an effort, or `None` for no level.
fn budget_and_effort(level: model.ThinkingLevel) -> Option(#(Int, String)) {
  case level {
    ThinkingOff | model.ThinkingPersistent -> None
    ThinkingLow -> Some(#(2048, "low"))
    ThinkingMedium -> Some(#(8192, "medium"))
    ThinkingHigh | model.ThinkingXHigh | model.ThinkingMax ->
      Some(#(16_384, "high"))
  }
}

/// Encodes the `thinking` request field.
fn thinking_field(fields: List(#(String, JsonValue))) -> #(String, JsonValue) {
  #("thinking", json.Object(fields))
}

/// Encodes an effort as the `output_config` request field.
fn effort_field(effort: String) -> #(String, JsonValue) {
  #("output_config", json.Object([#("effort", json.String(effort))]))
}

// A session outlives the bytes its reasoning was bound to. A compaction puts a
// checkpoint in front of a tail it keeps verbatim, an old image becomes a
// placeholder, and a daemon upgrade can change the tool definitions. By
// default the API answers the next request with a 400, and since the history
// stays as it is, every request after that too. `drop_block` leaves out the
// reasoning that no longer fits and keeps the conversation going.
/// Encodes adaptive thinking that survives a change to the history before it.
fn bound_thinking_field() -> #(String, JsonValue) {
  thinking_field([
    #("type", json.String("adaptive")),
    #(
      "block_binding",
      json.Object([#("prefix_mismatch_behavior", json.String("drop_block"))]),
    ),
  ])
}

/// The beta header `block_binding` needs. The API refuses the field without it.
fn beta_headers(generation: Generation) -> List(#(String, String)) {
  case generation {
    Budgeted | Adaptive -> []
    AlwaysAdaptive -> [
      #("anthropic-beta", "thinking-binding-controls-2026-08-01"),
    ]
  }
}

/// Encodes a tool specification into an Anthropic tool definition object.
fn encode_tool(tool: ToolSpec) -> JsonValue {
  json.Object([
    #("name", json.String(tool.name)),
    #("description", json.String(tool.description)),
    #("input_schema", tool.input_schema),
  ])
}

// Converts to wire turns and merges consecutive same-role turns; the
// Messages API requires tool results in the user turn that follows the
// calling assistant turn, and merging makes consecutive `ToolResult`
// messages one such turn.
/// Encodes conversation history into merged role-based message turns.
fn encode_messages(messages: List(AgentMessage)) -> List(JsonValue) {
  messages
  |> list.filter_map(to_turn)
  |> merge_turns
  |> mark_tail_user_turns
  |> list.map(fn(turn) {
    let #(role, blocks) = turn
    json.Object([
      #("role", json.String(role)),
      #("content", json.Array(blocks)),
    ])
  })
}

/// Converts a single agent message into an Anthropic wire role and block list.
fn to_turn(message: AgentMessage) -> Result(#(String, List(JsonValue)), Nil) {
  case message {
    UserMessage(content:, origin:, ..) ->
      Ok(#("user", list.map(origin.project(content, origin), encode_user_block)))
    AssistantMessage(content:, ..) ->
      Ok(#("assistant", list.filter_map(content, encode_assistant_block)))
    ToolResultMessage(
      tool_call_id:,
      content:,
      is_error:,
      tool_name: _,
      details: _,
      usage: _,
      added_tool_names: _,
      timestamp: _,
    ) ->
      Ok(
        #("user", [
          json.Object([
            #("type", json.String("tool_result")),
            #("tool_use_id", json.String(tool_call_id)),
            #(
              "content",
              json.Array(list.map(content, encode_tool_result_block)),
            ),
            #("is_error", json.Bool(is_error)),
          ]),
        ]),
      )

    // Custom messages are an application extension point; projection
    // renders them into user/assistant content before requests are built.
    CustomMessage(schema: _, payload: _) -> Error(Nil)
  }
}

// Work from the last turn toward the first. A same-role merge then copies
// only the earlier turn's original blocks, rather than the growing prefix of
// every parallel tool-result batch. Prepending preserves both role and block
// order, including empty turns and cache markers applied before this merge.
/// Merges consecutive turns of identical roles into single conversation turns.
fn merge_turns(
  turns: List(#(String, List(JsonValue))),
) -> List(#(String, List(JsonValue))) {
  merge_reversed_turns(list.reverse(turns), [])
}

/// Prepends earlier turns into an already merged chronological suffix.
fn merge_reversed_turns(
  reversed: List(#(String, List(JsonValue))),
  merged: List(#(String, List(JsonValue))),
) -> List(#(String, List(JsonValue))) {
  case reversed, merged {
    [], _ -> merged
    [#(role, blocks), ..rest], [#(next_role, next_blocks), ..later]
      if role == next_role
    ->
      merge_reversed_turns(rest, [
        #(role, list.append(blocks, next_blocks)),
        ..later
      ])
    [turn, ..rest], _ -> merge_reversed_turns(rest, [turn, ..merged])
  }
}

/// Encodes a user content block into an Anthropic wire content block.
fn encode_user_block(block: message.UserBlock) -> JsonValue {
  case block {
    UserText(text:, text_signature: _) ->
      json.Object([#("type", json.String("text")), #("text", json.String(text))])
    UserImage(data:, mime_type:) -> encode_image(data, mime_type)
  }
}

/// Encodes base64 image data and media type into an Anthropic image content block.
fn encode_image(data: String, mime_type: String) -> JsonValue {
  json.Object([
    #("type", json.String("image")),
    #(
      "source",
      json.Object([
        #("type", json.String("base64")),
        #("media_type", json.String(mime_type)),
        #("data", json.String(data)),
      ]),
    ),
  ])
}

/// Encodes an assistant message block into an Anthropic content block.
fn encode_assistant_block(
  block: message.AssistantBlock,
) -> Result(JsonValue, Nil) {
  case block {
    // The API rejects empty text blocks, so they are dropped on replay.
    AssistantText(text: "", text_signature: _) -> Error(Nil)
    AssistantText(text:, text_signature: _) ->
      Ok(
        json.Object([
          #("type", json.String("text")),
          #("text", json.String(text)),
        ]),
      )
    AssistantThinking(thinking: _, thinking_signature:, redacted: True) ->
      Ok(
        json.Object([
          #("type", json.String("redacted_thinking")),
          #("data", json.String(option.unwrap(thinking_signature, ""))),
        ]),
      )
    AssistantThinking(thinking:, thinking_signature:, redacted: False) ->
      Ok(
        json.Object([
          #("type", json.String("thinking")),
          #("thinking", json.String(thinking)),
          #("signature", json.String(option.unwrap(thinking_signature, ""))),
        ]),
      )
    AssistantToolCall(call: ToolCall(
      id:,
      name:,
      arguments:,
      thought_signature: _,
      namespace: _,
    )) ->
      Ok(
        json.Object([
          #("type", json.String("tool_use")),
          #("id", json.String(id)),
          #("name", json.String(name)),
          #("input", arguments),
        ]),
      )
  }
}

/// Encodes a tool result block into an Anthropic text or image block.
fn encode_tool_result_block(block: message.ToolResultBlock) -> JsonValue {
  case block {
    ToolResultText(text:, text_signature: _) ->
      json.Object([#("type", json.String("text")), #("text", json.String(text))])
    ToolResultImage(data:, mime_type:) -> encode_image(data, mime_type)
  }
}

// --- prompt caching -----------------------------------------------------
//
// The Messages API caches by exact byte prefix over the render order
// `tools` -> `system` -> `messages`. A `cache_control` marker names a
// position; a later request whose bytes match up to that position reads
// the prefix at a tenth of the input price instead of paying for it
// again. The bytes *are* the key, so nothing here can serve a stale
// prefix and there is no invalidation to perform — placement is purely a
// cost decision, and the four positions below are the ones this
// harness's traffic shape argues for. Four is also the API's ceiling on
// breakpoints per request, so all four are spent, deterministically, on
// every request.
//
// **The head is the stable half.** Tool definitions and the system
// prompt render ahead of every message and change at most once a
// session, so they are the natural constant, and they take the one-hour
// lifetime: a write there costs 2x base input rather than 1.25x, but it
// is read on every turn for the rest of the session, and an hour of
// shelf life survives the minutes a human spends reading a diff — the
// gap that would otherwise expire a five-minute entry and re-charge the
// whole head at full price. Two breakpoints rather than one, because
// tools render first: a system prompt that does move still leaves the
// tool array cached behind its own earlier breakpoint.
//
// **The tail is the moving half**, and it takes the five-minute
// lifetime for the mirror-image reason. An entry written at the end of
// one turn is read by the next and then superseded, so it needs to
// survive one hop, not an hour, and for a single read 1.25x + 0.1x beats
// 2x + 0.1x. The two tail breakpoints sit on the last block of each of
// the final two *user* turns, which is a deliberate choice on both
// counts:
//
// - *User* turns, because every block kind a user turn can hold (text,
//   image, tool result) is documented as cacheable, while a `thinking`
//   block — which can end an assistant turn — is not. Requests always
//   end with a user turn (a prompt, or the results of the tool calls the
//   model just made), so the last turn is covered either way.
// - The final *two*, because merged turns strictly alternate roles: a
//   request whose last user turn is U gains an assistant turn and a new
//   user turn before the next request, whose two marked user turns are
//   then the new one and U. The breakpoint at U therefore lands on the
//   same bytes in both requests, which is an exact-position read rather
//   than a search. That matters because the API walks back at most 20
//   content blocks from a breakpoint hunting for an entry, and a single
//   agentic turn — parallel tool calls and their results — can exceed
//   20 blocks on its own.
//
// Ordering is load-bearing: the API requires every one-hour breakpoint
// to precede every five-minute one, which the head-then-tail layout
// satisfies by construction.
//
// What rewriting history costs: a precise rewrite or a compaction changes
// bytes at some position P, so breakpoints at or after P miss and are
// written afresh while everything before P still reads. That is the whole
// of the interaction — one turn priced as though the tail were new, after
// which the rolling pair has re-established itself. A prefix shorter than
// the model's minimum (512 tokens on the newest models, 4096 on some
// older ones) is silently not cached and not charged, so short requests
// need no special case here.

// The session-stable head's cache control. One hour, per the arithmetic
// in the section banner above.
fn cache_1h() -> JsonValue {
  json.Object([
    #("type", json.String("ephemeral")),
    #("ttl", json.String("1h")),
  ])
}

// The rolling tail's cache control. Omitting `ttl` is the API's
// five-minute default; sending it explicitly would change the bytes for
// no gain.
fn cache_5m() -> JsonValue {
  json.Object([#("type", json.String("ephemeral"))])
}

// Hangs a breakpoint on one content block. Every block this adapter
// builds is an object, so the fallback arm is unreachable in practice;
// it is written out rather than asserted because a caller-supplied tool
// schema is the one value here this module did not construct itself.
/// Attaches cache_control breakpoint metadata to a content block object.
fn with_cache_control(block: JsonValue, control: JsonValue) -> JsonValue {
  case block {
    json.Object(fields:) ->
      json.Object(list.append(fields, [#("cache_control", control)]))
    other -> other
  }
}

// A breakpoint names a position, and the position for a tool array or a
// turn is its final block.
fn mark_last(blocks: List(JsonValue), control: JsonValue) -> List(JsonValue) {
  case list.reverse(blocks) {
    [] -> []
    [last, ..rest] -> list.reverse([with_cache_control(last, control), ..rest])
  }
}

// The tool array, with the head's breakpoint on its last definition.
fn encode_tools(tools: List(ToolSpec)) -> JsonValue {
  json.Array(mark_last(list.map(tools, encode_tool), cache_1h()))
}

// The system prompt travels as a one-element block array rather than a
// bare string: the string form renders identically but has nowhere to
// hang a breakpoint.
/// Encodes system prompt text with a 1-hour cache breakpoint.
fn encode_system(system: String) -> JsonValue {
  json.Array([
    with_cache_control(
      json.Object([
        #("type", json.String("text")),
        #("text", json.String(system)),
      ]),
      cache_1h(),
    ),
  ])
}

// Marks the last block of each of the final two user turns. Assistant
// turns pass through untouched, and a conversation with fewer than two
// user turns simply gets fewer breakpoints.
fn mark_tail_user_turns(
  turns: List(#(String, List(JsonValue))),
) -> List(#(String, List(JsonValue))) {
  mark_user_turns(list.reverse(turns), 2, [])
}

// Walks the turn list newest-first, spending `remaining` breakpoints on
// the user turns it meets, and rebuilds the list oldest-first as it goes.
/// Traverses turns newest-first to mark final user turns with cache breakpoints.
fn mark_user_turns(
  newest_first: List(#(String, List(JsonValue))),
  remaining: Int,
  marked: List(#(String, List(JsonValue))),
) -> List(#(String, List(JsonValue))) {
  case newest_first, remaining {
    [], _ -> marked

    // Budget spent: the rest of the conversation is already in
    // newest-first order, so one reverse restores it ahead of the marked
    // tail.
    rest, 0 -> list.append(list.reverse(rest), marked)
    [#("user", blocks), ..rest], _ ->
      mark_user_turns(rest, remaining - 1, [
        #("user", mark_last(blocks, cache_5m())),
        ..marked
      ])
    [turn, ..rest], _ -> mark_user_turns(rest, remaining, [turn, ..marked])
  }
}

// --- stop-reason mapping ------------------------------------------------

/// Maps a raw Messages API stop reason to the harness vocabulary, with an
/// error message where the mapping implies one. Total over known values;
/// `Error(Nil)` for unknown values, which the caller surfaces as
/// `Failed(UnmappedStopReason)` — never a crash.
///
/// ## Examples
///
/// ```gleam
/// assert anthropic.map_stop_reason("end_turn")
///   == Ok(#(message.Stop, option.None))
/// ```
///
/// ```gleam
/// assert anthropic.map_stop_reason("novel_reason") == Error(Nil)
/// ```
///
pub fn map_stop_reason(
  raw: String,
) -> Result(#(StopReason, Option(String)), Nil) {
  case raw {
    "end_turn" -> Ok(#(Stop, None))
    "max_tokens" -> Ok(#(Length, None))
    "tool_use" -> Ok(#(ToolUse, None))

    // We supply no stop sequences, but proxies may still report this.
    "stop_sequence" -> Ok(#(Stop, None))

    // The provider paused a long turn; resubmitting continues it, so the
    // harness treats it as an ordinary stop.
    "pause_turn" -> Ok(#(Stop, None))
    "refusal" ->
      Ok(#(Errored, Some("the model refused to complete the request")))
    "sensitive" -> Ok(#(Errored, Some("provider stopped with: sensitive")))
    _ -> Error(Nil)
  }
}

// Missing cache partition counts leave allocation and pricing provisional.
const required_usage_fields = [
  "input_tokens",
  "output_tokens",
  "cache_read_input_tokens",
  "cache_creation_input_tokens",
]

// --- response accumulation ----------------------------------------------

/// The response machine for one Messages API request attempt. `now` is
/// the Unix-ms timestamp stamped on the settled assistant message (read
/// from the gateway's injected clock at dispatch).
///
/// ## Examples
///
/// ```gleam
/// // let machine = anthropic.response_machine(resolved, now: 1000)
/// // stream.run(transport, request, machine, deliver, within: 300_000)
/// ```
///
pub fn response_machine(
  resolved: ResolvedModel,
  now now: Int,
) -> ResponseMachine(Accumulator) {
  machine_for(MessagesApi, resolved, now)
}

/// The response machine for a Claude agent's reply, which a bridge writes as a
/// Messages API stream. Only the recorded identity and billing differ.
///
/// ## Examples
///
/// ```gleam
/// // let machine = anthropic.agent_response_machine(resolved, now: 1000)
/// ```
pub fn agent_response_machine(
  resolved: ResolvedModel,
  now now: Int,
) -> ResponseMachine(Accumulator) {
  machine_for(ClaudeAgent, resolved, now)
}

/// Builds the fold both entry points share.
fn machine_for(
  source: Source,
  resolved: ResolvedModel,
  now: Int,
) -> ResponseMachine(Accumulator) {
  ResponseMachine(
    init: Accumulator(
      source:,
      resolved:,
      now:,
      status: 0,
      retry_after_ms: None,
      error_body: <<>>,
      sse: stream.new_parser(),
      blocks: [],
      input: 0,
      output: 0,
      cache_read: 0,
      cache_write: 0,
      cache_write_1h: None,
      reasoning: None,
      stop: None,
      raw_stop: None,
      error_message: None,
      response_id: None,
      response_model: None,
      done: False,
      witness: usage_witness.new(),
      evidence: usage_evidence.unknown(source_billing(source)),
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

/// Feeds a response byte chunk into the streaming SSE parser and accumulator.
fn on_chunk(
  acc: Accumulator,
  chunk: BitArray,
) -> #(Accumulator, List(StreamEvent)) {
  use <- bool.guard(when: acc.done, return: #(acc, []))

  // Handle 200 streaming events or collect error body chunks.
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

    // Error statuses stream their body too; collect it for the error
    // report at end-of-body.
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

/// Handles stream completion when the response body terminates.
fn on_end(acc: Accumulator) -> List(StreamEvent) {
  case acc.done, acc.status {
    True, _ -> []
    False, 200 ->
      fail(
        acc,
        StreamDisconnected(context: "response body ended before message_stop"),
      ).1
    False, status -> fail(acc, http_error(status, acc)).1
  }
}

// Parses the collected error body — `{"type":"error","error":{...}}` —
// into a redacted HttpError; an unparsable body degrades to a bounded
// text excerpt.
/// Formats HTTP error response using structured error fields or body excerpt.
fn http_error(status: Int, acc: Accumulator) -> stream.ProviderError {
  let body_text = result.unwrap(bit_array.to_string(acc.error_body), "")
  let error_field =
    json_codec.parse(body_text)
    |> result.replace_error(Nil)
    |> result.try(wire.field(_, "error"))

  // Decode error field or construct fallback excerpt error.
  case error_field {
    Ok(error) ->
      HttpError(
        status:,
        api_error_type: wire.string_field_or(error, "type", or: ""),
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

/// Parses incoming SSE events and routes them into message handlers.
fn handle_sse(
  acc: Accumulator,
  event: SseEvent,
) -> #(Accumulator, List(StreamEvent)) {
  // Handle malformed framing or parse message event documents.
  case event {
    SseMalformed(reason:) ->
      fail(acc, MalformedStream(corruption_report("a utf-8 sse line", reason)))
    SseMessage(event: _, data:) -> {
      use document <- or_fail(json_codec.parse(data), acc, MalformedStream)
      handle_message(
        acc,
        wire.string_field_or(document, "type", or: ""),
        document,
      )
    }
  }
}

/// Constructs a structured corruption report for malformed stream data.
fn corruption_report(expected: String, context: String) -> CorruptionReport {
  corruption.report(
    at: "provider/adapter/anthropic",
    on: "provider stream",
    expected:,
    context:,
  )
}

/// Dispatches a parsed SSE event document to the appropriate event handler.
fn handle_message(
  acc: Accumulator,
  event_type: String,
  document: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  case event_type {
    "ping" -> #(acc, [])
    "message_start" -> #(handle_message_start(acc, document), [])
    "content_block_start" -> handle_block_start(acc, document)
    "content_block_delta" -> handle_block_delta(acc, document)
    "content_block_stop" -> #(acc, [])
    "message_delta" -> handle_message_delta(acc, document)
    "message_stop" -> settle(acc)
    "error" -> {
      let error = result.unwrap(wire.field(document, "error"), document)
      fail(
        acc,
        StreamError(
          api_error_type: wire.string_field_or(error, "type", or: ""),
          message: wire.string_field_or(error, "message", or: ""),
          retry_after_ms: None,
        ),
      )
    }

    // Unknown event types are ignored per the Messages API versioning
    // policy: new event kinds must not break existing clients.
    _ -> #(acc, [])
  }
}

// Counters default to the accumulator, never to zero: a duplicate
// `message_start` with an empty usage object must not erase counts an
// earlier event already reported (a proxy could otherwise suppress
// usage accounting).
fn handle_message_start(acc: Accumulator, document: JsonValue) -> Accumulator {
  case wire.field(document, "message") {
    Error(Nil) -> acc
    Ok(started) -> apply_message_start(acc, started)
  }
}

/// Applies initial usage counters from message_start to the accumulator.
fn apply_message_start(acc: Accumulator, started: JsonValue) -> Accumulator {
  let usage = result.unwrap(wire.field(started, "usage"), json.Object([]))

  // Initial output is an in-progress count. Only a later delta can witness
  // the final output, even when the initial output was explicitly zero.
  let witness =
    usage_witness.observe(acc.witness, usage, [
      "input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens",
    ])
  Accumulator(
    ..acc,
    witness:,
    evidence: usage_witness.snapshot(witness, source_billing(acc.source)),
    response_id: option.or(
      option.from_result(wire.string_field(started, "id")),
      acc.response_id,
    ),
    response_model: option.or(
      option.from_result(wire.string_field(started, "model")),
      acc.response_model,
    ),
    input: wire.count_field_or(usage, "input_tokens", or: acc.input),
    output: wire.count_field_or(usage, "output_tokens", or: acc.output),
    cache_read: wire.count_field_or(
      usage,
      "cache_read_input_tokens",
      or: acc.cache_read,
    ),
    cache_write: wire.count_field_or(
      usage,
      "cache_creation_input_tokens",
      or: acc.cache_write,
    ),
    cache_write_1h: nested_optional_count(
      usage,
      "cache_creation",
      "ephemeral_1h_input_tokens",
      acc.cache_write_1h,
    ),
  )
}

// Reads an optional counter nested one object down (`usage.cache_creation.
// ephemeral_1h_input_tokens`, `usage.output_tokens_details.
// thinking_tokens`): absent at either level keeps `previous`, exactly as
// the flat counters default to the accumulator rather than to zero.
/// Extracts an optional nested integer count from a document field.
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

/// Processes content_block_start event to initialize a new content block.
fn handle_block_start(
  acc: Accumulator,
  document: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  let index = wire.int_field_or(document, "index", or: 0)

  // Initialize content block if content_block object is present.
  case wire.field(document, "content_block") {
    Error(Nil) -> #(acc, [])
    Ok(block) -> start_block(acc, index, block)
  }
}

/// Starts tracking a new content block accumulator by block type.
fn start_block(
  acc: Accumulator,
  index: Int,
  block: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  case wire.string_field_or(block, "type", or: "") {
    "text" ->
      start_text_block(acc, index, wire.string_field_or(block, "text", or: ""))
    "thinking" ->
      start_thinking_block(
        acc,
        index,
        thinking: wire.string_field_or(block, "thinking", or: ""),
        signature: wire.string_field_or(block, "signature", or: ""),
        redacted: False,
      )
    "redacted_thinking" ->
      start_thinking_block(
        acc,
        index,
        thinking: "[reasoning redacted]",
        signature: wire.string_field_or(block, "data", or: ""),
        redacted: True,
      )
    "tool_use" ->
      start_tool_block(
        acc,
        index,
        wire.string_field_or(block, "id", or: ""),
        wire.string_field_or(block, "name", or: ""),
      )

    // Unknown block types are ignored for forward compatibility.
    _ -> #(acc, [])
  }
}

/// Initializes a text block accumulator and emits initial text delta if non-empty.
fn start_text_block(
  acc: Accumulator,
  index: Int,
  text: String,
) -> #(Accumulator, List(StreamEvent)) {
  let acc = Accumulator(..acc, blocks: [TextAcc(index:, text:), ..acc.blocks])

  // Emit text delta event if initial text is non-empty.
  case text {
    "" -> #(acc, [])
    _ -> #(acc, [Delta(TextDelta(index:, text:))])
  }
}

/// Initializes a thinking block accumulator for reasoning traces.
fn start_thinking_block(
  acc: Accumulator,
  index: Int,
  thinking thinking: String,
  signature signature: String,
  redacted redacted: Bool,
) -> #(Accumulator, List(StreamEvent)) {
  #(
    Accumulator(..acc, blocks: [
      ThinkingAcc(index:, thinking:, signature:, redacted:),
      ..acc.blocks
    ]),
    [],
  )
}

/// Initializes a tool call block accumulator and emits an initial ToolCallDelta.
fn start_tool_block(
  acc: Accumulator,
  index: Int,
  call_id: String,
  name: String,
) -> #(Accumulator, List(StreamEvent)) {
  #(
    Accumulator(..acc, blocks: [
      ToolAcc(index:, call_id:, name:, arguments_json: ""),
      ..acc.blocks
    ]),
    [Delta(ToolCallDelta(index:, call_id:, name:, arguments_json: ""))],
  )
}

/// Processes content_block_delta event to apply streaming text or tool deltas.
fn handle_block_delta(
  acc: Accumulator,
  document: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  let index = wire.int_field_or(document, "index", or: 0)

  // Apply delta fragment if delta object is present.
  case wire.field(document, "delta") {
    Error(Nil) -> #(acc, [])
    Ok(delta) -> apply_block_delta(acc, index, delta)
  }
}

/// Dispatches delta update to the active block according to delta type.
fn apply_block_delta(
  acc: Accumulator,
  index: Int,
  delta: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  case wire.string_field_or(delta, "type", or: "") {
    "text_delta" -> {
      let text = wire.string_field_or(delta, "text", or: "")
      append_to_block(acc, index, text_delta_update(_, index, text))
    }
    "thinking_delta" -> {
      let thinking = wire.string_field_or(delta, "thinking", or: "")
      append_to_block(acc, index, thinking_delta_update(_, index, thinking))
    }
    "input_json_delta" -> {
      let fragment = wire.string_field_or(delta, "partial_json", or: "")
      append_to_block(acc, index, tool_delta_update(_, index, fragment))
    }
    "signature_delta" -> {
      let fragment = wire.string_field_or(delta, "signature", or: "")
      append_to_block(acc, index, signature_delta_update(_, fragment))
    }

    // Unknown delta types are ignored for forward compatibility.
    _ -> #(acc, [])
  }
}

/// Appends text fragment to TextAcc block and emits a TextDelta event.
fn text_delta_update(
  block: BlockAcc,
  index: Int,
  text: String,
) -> #(BlockAcc, List(StreamEvent)) {
  case block {
    TextAcc(index: i, text: so_far) -> #(
      TextAcc(index: i, text: so_far <> text),
      [Delta(TextDelta(index:, text:))],
    )
    other -> #(other, [])
  }
}

/// Appends thinking fragment to ThinkingAcc block and emits a ThinkingDelta event.
fn thinking_delta_update(
  block: BlockAcc,
  index: Int,
  thinking: String,
) -> #(BlockAcc, List(StreamEvent)) {
  case block {
    ThinkingAcc(index: i, thinking: so_far, signature:, redacted:) -> #(
      ThinkingAcc(index: i, thinking: so_far <> thinking, signature:, redacted:),
      [Delta(ThinkingDelta(index:, thinking:))],
    )
    other -> #(other, [])
  }
}

/// Appends argument fragment to ToolAcc block and emits a ToolCallDelta event.
fn tool_delta_update(
  block: BlockAcc,
  index: Int,
  fragment: String,
) -> #(BlockAcc, List(StreamEvent)) {
  case block {
    ToolAcc(index: i, call_id:, name:, arguments_json:) -> #(
      ToolAcc(
        index: i,
        call_id:,
        name:,
        arguments_json: arguments_json <> fragment,
      ),
      [Delta(ToolCallDelta(index:, call_id:, name:, arguments_json: fragment))],
    )
    other -> #(other, [])
  }
}

// The signature is a replay artifact, never displayed live, so it has no
// corresponding `Delta` — unlike the other three deltas above.
/// Updates thought signature fragment on ThinkingAcc block.
fn signature_delta_update(
  block: BlockAcc,
  fragment: String,
) -> #(BlockAcc, List(StreamEvent)) {
  case block {
    ThinkingAcc(index: i, thinking:, signature:, redacted:) -> #(
      ThinkingAcc(
        index: i,
        thinking:,
        signature: signature <> fragment,
        redacted:,
      ),
      [],
    )
    other -> #(other, [])
  }
}

// Applies `update` to the block at `index`. `events == []` is a found
// guard, not an accumulator: block indices are provider-assigned and
// expected unique per stream, but this ensures only the first match
// updates even if a proxy ever duplicates one, rather than silently
// applying the delta twice.
/// Applies an update function to the targeted block accumulator by index.
fn append_to_block(
  acc: Accumulator,
  index: Int,
  update: fn(BlockAcc) -> #(BlockAcc, List(StreamEvent)),
) -> #(Accumulator, List(StreamEvent)) {
  let #(blocks, events) =
    list.fold(acc.blocks, #([], []), fn(folded, block) {
      let #(blocks, events) = folded

      // Update the first matching block and preserve following blocks unchanged.
      case block_index(block) == index && events == [] {
        True -> {
          let #(updated, new_events) = update(block)
          #([updated, ..blocks], new_events)
        }
        False -> #([block, ..blocks], events)
      }
    })
  #(Accumulator(..acc, blocks: list.reverse(blocks)), events)
}

/// Retrieves the assigned integer stream index of a block accumulator.
fn block_index(block: BlockAcc) -> Int {
  case block {
    TextAcc(index:, text: _) -> index
    ThinkingAcc(index:, thinking: _, signature: _, redacted: _) -> index
    ToolAcc(index:, call_id: _, name: _, arguments_json: _) -> index
  }
}

/// Processes message_delta event updating usage statistics and stop reason.
fn handle_message_delta(
  acc: Accumulator,
  document: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  // Merge usage counts if present in message delta.
  let acc = case wire.field(document, "usage") {
    Error(Nil) -> acc
    Ok(usage) -> merge_delta_usage(acc, usage)
  }

  // Apply stop reason if present in message delta.
  case wire.field(document, "delta") {
    Error(Nil) -> #(acc, [])
    Ok(delta) -> apply_stop_reason(acc, delta)
  }
}

/// Merges output token counts and witness fields into accumulator.
fn merge_delta_usage(acc: Accumulator, usage: JsonValue) -> Accumulator {
  let witness = usage_witness.observe(acc.witness, usage, required_usage_fields)
  Accumulator(
    ..acc,
    witness:,
    evidence: usage_witness.snapshot(witness, source_billing(acc.source)),
    input: wire.count_field_or(usage, "input_tokens", or: acc.input),
    output: wire.count_field_or(usage, "output_tokens", or: acc.output),
    cache_read: wire.count_field_or(
      usage,
      "cache_read_input_tokens",
      or: acc.cache_read,
    ),
    cache_write: wire.count_field_or(
      usage,
      "cache_creation_input_tokens",
      or: acc.cache_write,
    ),
    // The per-TTL breakdown rides on either usage-bearing event; now that
    // the head is written with a one-hour lifetime it is a real number
    // rather than an always-absent field, so it is read here as well as
    // at `message_start`.
    cache_write_1h: nested_optional_count(
      usage,
      "cache_creation",
      "ephemeral_1h_input_tokens",
      acc.cache_write_1h,
    ),
    reasoning: nested_optional_count(
      usage,
      "output_tokens_details",
      "thinking_tokens",
      acc.reasoning,
    ),
  )
}

/// Applies stop reason string from delta object to accumulator.
fn apply_stop_reason(
  acc: Accumulator,
  delta: JsonValue,
) -> #(Accumulator, List(StreamEvent)) {
  case wire.string_field(delta, "stop_reason") {
    Error(Nil) -> #(acc, [])
    Ok(raw) -> apply_mapped_stop_reason(acc, raw)
  }
}

/// Maps wire stop reason to canonical stop reason variant.
fn apply_mapped_stop_reason(
  acc: Accumulator,
  raw: String,
) -> #(Accumulator, List(StreamEvent)) {
  case map_stop_reason(raw) {
    Ok(#(stop, error_message)) -> #(
      Accumulator(
        ..acc,
        stop: Some(stop),
        raw_stop: Some(raw),
        error_message: option.or(error_message, acc.error_message),
      ),
      [],
    )
    Error(Nil) -> fail(acc, UnmappedStopReason(raw:))
  }
}

// --- settlement ---------------------------------------------------------

/// Settles stream on message_stop or fails if stop reason was omitted.
fn settle(acc: Accumulator) -> #(Accumulator, List(StreamEvent)) {
  case acc.stop {
    None ->
      fail(
        acc,
        StreamDisconnected(
          context: "message_stop arrived without a stop reason",
        ),
      )
    Some(stop) -> settle_with_stop(acc, stop)
  }
}

/// Finalizes accumulated stream state into Settled assistant message event.
fn settle_with_stop(
  acc: Accumulator,
  stop: StopReason,
) -> #(Accumulator, List(StreamEvent)) {
  let content = build_blocks(list.reverse(acc.blocks), [])
  let usage =
    Usage(
      ..build_usage(acc),
      evidence: usage_witness.finished(
        acc.witness,
        required_usage_fields,
        source_billing(acc.source),
      ),
    )

  // Adapter-computed overflow (spec §1.5): the request did not fit and
  // nothing substantive came back, so the response settles as `error`
  // with the canonical overflow message. The raw stop reason is
  // preserved for diagnostics.
  // Spec §1.5 words this as input plus cache-read, from before this
  // adapter declared cache breakpoints. The quantity it names is the
  // whole prompt — the Messages API reports it as `input_tokens +
  // cache_read_input_tokens + cache_creation_input_tokens` — so the
  // write half belongs in the sum. Leaving it out would shrink the
  // apparent prompt by exactly the tokens caching just wrote, and an
  // oversized request would retry unchanged instead of compacting.
  let input_tokens = acc.input + acc.cache_read + acc.cache_write
  let overflowed =
    input_tokens > acc.resolved.context_window
    && acc.output <= negligible_output_tokens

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
      api: source_api(acc.source),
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
      end_turn: option.map(acc.raw_stop, fn(raw) { raw == "end_turn" }),
      timestamp: acc.now,
    )

  // Unreachable by construction (the stop reason above is never
  // Pending), reported totally rather than asserted.
  use settled <- or_fail(stream.settle(assistant), acc, fn(_nil) {
    MalformedStream(corruption_report(
      "a settled assistant message",
      "stop reason pending at message_stop",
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
/// Folds accumulated content blocks into settled assistant blocks.
fn build_blocks(
  blocks: List(BlockAcc),
  built: List(message.AssistantBlock),
) -> List(message.AssistantBlock) {
  case blocks {
    [] -> list.reverse(built)
    [TextAcc(index: _, text:), ..rest] ->
      build_blocks(rest, [AssistantText(text:, text_signature: None), ..built])
    [ThinkingAcc(index: _, thinking:, signature:, redacted:), ..rest] ->
      build_blocks(rest, [
        AssistantThinking(
          thinking:,
          thinking_signature: case signature {
            "" -> None
            _ -> Some(signature)
          },
          redacted:,
        ),
        ..built
      ])
    [ToolAcc(index: _, call_id:, name:, arguments_json:), ..rest] ->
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
  Usage(
    evidence: acc.evidence,
    input: acc.input,
    output: acc.output,
    cache_read: acc.cache_read,
    cache_write: acc.cache_write,
    cache_write_1h: acc.cache_write_1h,
    reasoning: acc.reasoning,
    // The Messages API reports no total; computed from components, the
    // same composition pi uses.
    total_tokens: acc.input + acc.output + acc.cache_read + acc.cache_write,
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

// Mark before merging: a side boundary adjacent to the parent's final user
// turn must not move that parent's cached content-block endpoint.
/// Encodes message history prefix with cache breakpoints prior to merging.
fn encode_frozen_messages(
  messages: List(AgentMessage),
  prefix: Int,
) -> List(JsonValue) {
  let base =
    list.take(messages, prefix) |> list.filter_map(to_turn) |> merge_turns
  let side =
    list.drop(messages, prefix) |> list.filter_map(to_turn) |> merge_turns
  let base = mark_user_turns(list.reverse(base), 1, [])
  let side = mark_user_turns(list.reverse(side), 1, [])
  list.append(base, side)
  |> merge_turns
  |> list.map(fn(turn) {
    json.Object([
      #("role", json.String(turn.0)),
      #("content", json.Array(turn.1)),
    ])
  })
}

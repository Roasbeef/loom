//// Reads one reply out of a Claude agent's raw stream.
////
//// The agent can repeat every event of the Messages API stream as it arrives
//// (`_claude/sdkMessage`). Those events are the ones Loom's Anthropic adapter
//// already folds, with exact token counts, thinking and stop reasons, so the
//// bridge passes them on rather than rebuilding a reply from the smaller ACP
//// updates. Two things change on the way. A tool's name loses the prefix the
//// agent gives a server's tools, so Loom sees the name it registered. And the
//// closing event is held back, because the bridge must first know that the
//// agent is really done.
////
//// ## Flow
////
//// `read` turns a notification into an `Event`. `start` → `step` folds events
//// into the lines to forward and, at the end, an `End`.
////
//// The module performs no effects.

import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam_acp/value.{type Value}

/// The name of the tool server the agent is given, which it writes into the
/// name of every tool.
pub const server_name = "loom"

/// What one raw notification says.
pub type Event {
  /// One event of the model's stream, for the main conversation.
  Streamed(kind: String, event: Value)

  /// The agent wrote a message of its own to report a failure, with the
  /// failure's kind and its words.
  Failed(kind: String, words: String)

  /// Anything the bridge has no use for.
  Other
}

/// How a reply ended.
pub type End {
  /// Claude is waiting for these calls, in the order it made them.
  Waiting(calls: List(String))

  /// Claude finished its turn.
  Finished

  /// The reply was cut short, by its length or by a refusal. The agent may try
  /// to go on by itself, so it must not be used again.
  CutShort
}

/// What to do after an event.
pub type Step {
  /// Forward these lines and keep reading.
  More(reply: Reply, lines: String)

  /// Forward these lines. The reply is over once the bridge says so, and then
  /// `closing` is forwarded too.
  Over(reply: Reply, lines: String, closing: String, end: End)

  /// The stream is not one reply from the model that was asked.
  Broken(reason: String)
}

/// A reply being read.
pub opaque type Reply {
  Reply(
    model: String,
    text: String,
    tools: List(String),
    calls: List(String),
    strays: List(String),
    stop: Option(String),
    opened: Opened,
  )
}

/// Whether the reply has begun.
pub type Opened {
  /// No event has arrived.
  NotOpened

  /// The model has started answering.
  Answering
}

/// Decodes an agent's extension notification. Total: a shape this version
/// doesn't know is `Other`.
///
/// ## Examples
///
/// ```gleam
/// assert reply.read("_claude/sdkMessage", None) == reply.Other
/// ```
pub fn read(method: String, params: Option(Value)) -> Event {
  // Only the raw messages the bridge asked for carry a body.
  let body = case method, params {
    "_claude/sdkMessage", Some(params) -> field(params, "message")
    _, _ -> None
  }

  // An event that belongs to a sub-agent names its parent call. The bridge
  // turns sub-agents off, so one here is ignored rather than mixed in.
  case text(body, "type"), at(body, "parent_tool_use_id") {
    Some("stream_event"), None | Some("stream_event"), Some(value.Null) ->
      case at(body, "event") {
        Some(event) ->
          Streamed(kind: option.unwrap(text(Some(event), "type"), ""), event:)
        None -> Other
      }
    Some("assistant"), _ ->
      case text(body, "error") {
        Some(kind) -> Failed(kind:, words: message_words(body))
        None -> Other
      }
    _, _ -> Other
  }
}

/// A reply not yet begun, from the model that was asked. `tools` holds the
/// names Loom offers it.
///
/// ## Examples
///
/// ```gleam
/// assert reply.opened(reply.start("claude-opus-5-6", ["bash"]))
///   == reply.NotOpened
/// ```
pub fn start(model: String, tools: List(String)) -> Reply {
  Reply(
    model: base(model),
    tools:,
    text: "",
    calls: [],
    strays: [],
    stop: None,
    opened: NotOpened,
  )
}

/// Whether the model has started answering. A failure before this point can be
/// reported as a refusal, with a status. After it, the stream can only break.
///
/// ## Examples
///
/// ```gleam
/// // reply.opened(after_message_start) == reply.Answering
/// ```
pub fn opened(reply: Reply) -> Opened {
  reply.opened
}

/// The words of the reply so far.
///
/// ## Examples
///
/// ```gleam
/// assert reply.words(reply.start("claude-opus-5-6", [])) == ""
/// ```
pub fn words(reply: Reply) -> String {
  reply.text
}

/// Folds one event of the model's stream.
///
/// ## Examples
///
/// ```gleam
/// // reply.step(reply, "message_stop", event)
/// //   == reply.Over(reply, "", closing, reply.Finished)
/// ```
pub fn step(reply: Reply, kind: String, event: Value) -> Step {
  case kind, reply.opened {
    "message_start", NotOpened -> begin(reply, event)

    // The agent repeats a request by itself when the connection to the model
    // drops. What was forwarded can't be taken back, so the attempt ends and
    // Loom's own retry starts it again.
    "message_start", Answering ->
      Broken("the agent started its reply a second time")
    _, NotOpened -> Broken("the agent's stream began in the middle")
    "content_block_start", Answering -> block(reply, event)
    "content_block_delta", Answering -> {
      // Only words are kept, to know this reply again in Loom's next request.
      let more = case at(at(Some(event), "delta"), "text") {
        Some(value.Text(text)) -> text
        _ -> ""
      }

      More(Reply(..reply, text: reply.text <> more), line(kind, event))
    }
    "message_delta", Answering -> {
      // A later event without a reason doesn't take the first one back.
      let stop = case text(at(Some(event), "delta"), "stop_reason") {
        Some(reason) -> Some(reason)
        None -> reply.stop
      }

      More(Reply(..reply, stop:), line(kind, event))
    }
    "message_stop", Answering ->
      Over(reply:, lines: "", closing: line(kind, event), end: end(reply))
    _, Answering -> More(reply, line(kind, event))
  }
}

/// Opens the reply, once the model named in it is the one that was asked.
fn begin(reply: Reply, event: Value) -> Step {
  let answering = option.unwrap(text(at(Some(event), "message"), "model"), "")

  // A dated name of the same model begins with the name that was asked.
  case string.starts_with(base(answering), reply.model) {
    True ->
      More(Reply(..reply, opened: Answering), line("message_start", event))
    False -> Broken("another model answered: " <> answering)
  }
}

/// A tool call is noted, and its name is given back the form Loom registered.
fn block(reply: Reply, event: Value) -> Step {
  let kind = "content_block_start"
  let block = at(Some(event), "content_block")

  // Text and thinking need no change.
  case text(block, "type"), text(block, "id"), text(block, "name"), block {
    Some("tool_use"), Some(id), Some(name), Some(value.Object(fields)) -> {
      let renamed =
        dict.insert(fields, "name", value.Text(local_name(name)))
        |> value.Object

      // A name that isn't one of Loom's never reaches the tool server.
      let strays = case
        list.any(reply.tools, fn(tool) { agent_name(tool) == name })
      {
        True -> reply.strays
        False -> [id, ..reply.strays]
      }

      More(
        Reply(..reply, calls: list.append(reply.calls, [id]), strays:),
        line(kind, put(event, "content_block", renamed)),
      )
    }
    _, _, _, _ -> More(reply, line(kind, event))
  }
}

/// Reads the ending from the reason and the calls together. A reason that
/// doesn't fit the calls is treated as a reply cut short, and so is a call to a
/// tool that doesn't exist: the agent answers that one itself and asks the model
/// again, while Loom is still telling the model the same thing.
fn end(reply: Reply) -> End {
  case reply.stop, reply.calls, reply.strays {
    Some("tool_use"), [_, ..], [] -> Waiting(calls: reply.calls)
    Some("end_turn"), [], _ | Some("stop_sequence"), [], _ -> Finished
    _, _, _ -> CutShort
  }
}

/// The name Loom registered, from the name the agent uses for it.
///
/// ## Examples
///
/// ```gleam
/// assert reply.local_name("mcp__loom__code_mode") == "code_mode"
/// ```
pub fn local_name(name: String) -> String {
  let prefix = agent_name("")

  // A name without the prefix isn't one of Loom's, and is left as it is.
  case string.starts_with(name, prefix) {
    True -> string.drop_start(name, string.length(prefix))
    False -> name
  }
}

/// The name the agent uses for one of Loom's tools.
fn agent_name(tool: String) -> String {
  "mcp__" <> server_name <> "__" <> tool
}

/// A model's name without the note on its context length that Claude Code
/// writes after it, as in `claude-opus-5-6[1m]`.
fn base(model: String) -> String {
  case string.split_once(model, "[") {
    Ok(#(name, _)) -> name
    Error(Nil) -> model
  }
}

fn line(kind: String, event: Value) -> String {
  "event: " <> kind <> "\ndata: " <> value.to_string(event) <> "\n\n"
}

fn put(event: Value, name: String, new: Value) -> Value {
  case event {
    value.Object(fields:) -> value.Object(dict.insert(fields, name, new))
    other -> other
  }
}

fn field(document: Value, name: String) -> Option(Value) {
  case document {
    value.Object(fields:) -> option.from_result(dict.get(fields, name))
    _ -> None
  }
}

fn at(document: Option(Value), name: String) -> Option(Value) {
  option.then(document, field(_, name))
}

fn text(document: Option(Value), name: String) -> Option(String) {
  case at(document, name) {
    Some(value.Text(text)) -> Some(text)
    _ -> None
  }
}

/// The text blocks of a whole message.
fn message_words(body: Option(Value)) -> String {
  case at(at(body, "message"), "content") {
    Some(value.Array(items:)) ->
      items
      |> list.filter_map(fn(item) {
        option.to_result(text(Some(item), "text"), Nil)
      })
      |> string.join("\n")
    _ -> ""
  }
}

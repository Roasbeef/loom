//// The tool server a Claude agent sees: Loom's tools, by name and description.
////
//// The server runs nothing. It lists the tools of one agent and hands each
//// call to the process that holds that agent, which answers once Loom has run
//// the tool. It speaks only what the agent asks of it: the Model Context
//// Protocol over HTTP, one JSON answer for each request.
////
//// ## Flow
////
//// `catalogue` writes the list once. `read` turns a request's body into an
//// `Ask`, and `listing`, `result`, `welcome` and `refusal` write the answers.
////
//// The module performs no effects. `client/claude_agent/desk` owns the socket.

import client/claude_agent/dialogue.{type Answer, type Block, Picture, Words}
import client/claude_agent/reply
import core/json as core_json
import gleam/dict
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam_acp/value.{type Value}
import provider/model.{type ToolSpec}

/// What the agent asked.
pub type Ask {
  /// To begin, in the named version of the protocol.
  Begin(id: Value, version: String)

  /// For the list of tools.
  List(id: Value)

  /// To run a tool, for the call Claude knows by `call_id`.
  Call(id: Value, call_id: String)

  /// Nothing: a notice that expects no answer.
  Notice

  /// Something this server doesn't do.
  Unknown(id: Value)
}

/// The list of tools as the agent will be sent it.
///
/// Every tool is marked read-only. That mark isn't a claim about the tool. It
/// is what lets the agent send several calls at once instead of waiting for
/// each, and Loom decides which of them may really run together.
///
/// ## Examples
///
/// ```gleam
/// // tool_server.catalogue(request.tools)
/// ```
pub fn catalogue(tools: List(ToolSpec)) -> String {
  json.object([
    #(
      "tools",
      json.array(tools, fn(tool) {
        json.object([
          #("name", json.string(tool.name)),
          #("description", json.string(tool.description)),
          #("inputSchema", from_core(tool.input_schema)),
          #("annotations", json.object([#("readOnlyHint", json.bool(True))])),

          // Without these the agent hides a tool until it is searched for, and
          // writes a long result to a file it then can't read.
          #(
            "_meta",
            json.object([
              #("anthropic/alwaysLoad", json.bool(True)),
              #("anthropic/maxResultSizeChars", json.int(50_000_000)),
            ]),
          ),
        ])
      }),
    ),
  ])
  |> json.to_string
}

/// Reads a request. Total: a body that isn't one is an error.
///
/// ## Examples
///
/// ```gleam
/// assert tool_server.read("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")
///   == Ok(tool_server.Notice)
/// ```
pub fn read(body: String) -> Result(Ask, Nil) {
  // A batch is an array, which this protocol no longer allows.
  case value.parse(body) {
    Ok(value.Object(fields:)) -> {
      let params = field(fields, "params")

      // Without an id nobody waits for an answer, so nothing is refused.
      case field(fields, "id"), text(fields, "method") {
        None, Some(_) -> Ok(Notice)
        Some(id), Some("initialize") ->
          Ok(Begin(
            id:,
            version: option.unwrap(inner_text(params, "protocolVersion"), ""),
          ))
        Some(id), Some("tools/list") -> Ok(List(id:))
        Some(id), Some("tools/call") -> call(id, params)
        Some(id), Some(_) -> Ok(Unknown(id:))
        _, None -> Error(Nil)
      }
    }
    Ok(_) | Error(_) -> Error(Nil)
  }
}

/// A call is known by Claude's own id for it, which the agent sends beside the
/// arguments. The arguments themselves are not read here, because Loom already
/// has them from the reply.
fn call(id: Value, params: Option(Value)) -> Result(Ask, Nil) {
  // The id travels outside the arguments, so the model can't write it.
  let meta = case params {
    Some(value.Object(fields:)) -> field(fields, "_meta")
    _ -> None
  }

  // An agent too old to send the id would leave the call waiting for good.
  case inner_text(meta, "claudecode/toolUseId") {
    Some(call_id) -> Ok(Call(id:, call_id:))
    None -> Ok(Unknown(id:))
  }
}

/// The answer to `Begin`.
///
/// ## Examples
///
/// ```gleam
/// // tool_server.welcome(value.Integer(0), "2025-11-25")
/// ```
pub fn welcome(id: Value, version: String) -> String {
  json.object([
    #("protocolVersion", json.string(version)),
    #("capabilities", json.object([#("tools", json.object([]))])),
    #(
      "serverInfo",
      json.object([
        #("name", json.string(reply.server_name)),
        #("version", json.string("1")),
      ]),
    ),
  ])
  |> json.to_string
  |> answered(id, _)
}

/// The answer to `List`, from a list `catalogue` wrote.
///
/// ## Examples
///
/// ```gleam
/// // tool_server.listing(value.Integer(1), catalogue)
/// ```
pub fn listing(id: Value, catalogue: String) -> String {
  answered(id, catalogue)
}

/// The answer to `Call`.
///
/// ## Examples
///
/// ```gleam
/// // tool_server.result(value.Integer(2), answer)
/// ```
pub fn result(id: Value, answer: Answer) -> String {
  // The protocol allows an empty answer, but the model reads one as a tool
  // that never ran.
  let content = case answer.content {
    [] -> [Words("(no output)")]
    content -> content
  }

  json.object([
    #("content", json.array(content, content_block)),
    #("isError", json.bool(answer.outcome == dialogue.Refused)),
  ])
  |> json.to_string
  |> answered(id, _)
}

/// The answer to a request this server doesn't serve.
///
/// ## Examples
///
/// ```gleam
/// // tool_server.refusal(value.Integer(3))
/// ```
pub fn refusal(id: Value) -> String {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", value.to_json(id)),
    #(
      "error",
      json.object([
        #("code", json.int(-32_601)),
        #("message", json.string("not supported")),
      ]),
    ),
  ])
  |> json.to_string
}

/// The result is text already, so it is joined in rather than parsed again: a
/// list of tools can be a quarter of a megabyte.
fn answered(id: Value, result: String) -> String {
  "{\"jsonrpc\":\"2.0\",\"id\":"
  <> value.to_string(id)
  <> ",\"result\":"
  <> result
  <> "}"
}

/// A piece of a tool's answer as the tool protocol writes it.
fn content_block(block: Block) -> Json {
  case block {
    Words(text:) ->
      json.object([#("type", json.string("text")), #("text", json.string(text))])
    Picture(data:, mime_type:) ->
      json.object([
        #("type", json.string("image")),
        #("data", json.string(data)),
        #("mimeType", json.string(mime_type)),
      ])
  }
}

/// A tool's schema, carried from Loom's JSON type to the encoder's.
fn from_core(document: core_json.JsonValue) -> Json {
  case document {
    core_json.Object(fields:) ->
      json.object(list.map(fields, fn(one) { #(one.0, from_core(one.1)) }))
    core_json.Array(items:) -> json.array(items, from_core)
    core_json.String(value:) -> json.string(value)
    core_json.Int(value:) -> json.int(value)
    core_json.Float(value:) -> json.float(value)
    core_json.Bool(value:) -> json.bool(value)
    core_json.Null -> json.null()
  }
}

fn field(fields: dict.Dict(String, Value), name: String) -> Option(Value) {
  option.from_result(dict.get(fields, name))
}

fn text(fields: dict.Dict(String, Value), name: String) -> Option(String) {
  case field(fields, name) {
    Some(value.Text(value:)) -> Some(value)
    _ -> None
  }
}

fn inner_text(document: Option(Value), name: String) -> Option(String) {
  case document {
    Some(value.Object(fields:)) -> text(fields, name)
    _ -> None
  }
}

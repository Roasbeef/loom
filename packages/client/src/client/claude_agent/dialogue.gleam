//// What a running Claude agent already knows, and what it still has to be told.
////
//// Loom sends a model the whole conversation on every request. A Claude agent
//// keeps the conversation itself, so it must be told only what is new. This
//// module compares the two. It performs no effects, and it is the only place
//// that decides whether a running agent may answer a request.
////
//// ## Flow
////
//// `head` → `seen` (remembered when an agent takes a request) → `after`
//// (when its reply ends) → `next` (against the following request) → `opening`
//// (when no running agent fits, and a new one is started).
////
//// ## Why a mismatch is always safe
////
//// The record Loom holds is the true one. Compaction, a branch, an edited
//// message or a model change all make the next request differ from what the
//// agent saw. `next` then refuses, and a new agent is given the record as
//// Loom holds it. A wrong refusal costs a fresh read of the conversation. A
//// wrong match would let the agent answer a conversation that Loom does not
//// have, so every comparison is exact.

import core/json.{type JsonValue}
import core/message.{
  type AgentMessage, AssistantMessage, AssistantText, AssistantThinking,
  AssistantToolCall, CustomMessage, ToolResultImage, ToolResultMessage,
  ToolResultText, UserImage, UserMessage, UserText,
}
import core/origin
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import provider/model.{type ProviderRequest, type ResolvedModel}

/// One piece of content the agent is given.
pub type Block {
  /// Words.
  Words(text: String)

  /// A base64 picture and its media type.
  Picture(data: String, mime_type: String)
}

/// Whether a tool did what it was asked.
pub type Outcome {
  /// The tool answered.
  Succeeded

  /// The tool, or the rules in front of it, refused or failed.
  Refused
}

/// One tool's answer to a call the agent is waiting on.
pub type Answer {
  Answer(
    /// The call's id, as Claude wrote it.
    call_id: String,
    /// What the tool returned.
    content: List(Block),
    /// Whether it succeeded.
    outcome: Outcome,
  )
}

/// What to tell a running agent next.
pub type Turn {
  /// A person's words, to an agent that has finished its turn.
  Say(content: List(Block))

  /// The answers to every call the agent is waiting on, and anything a person
  /// said while the tools ran.
  Reply(answers: List(Answer), said: List(Block))
}

/// The conversation an agent has been given, reduced to what a later request
/// is compared with.
pub type Seen {
  Seen(
    /// How many messages the request held.
    count: Int,
    /// The digest of those messages.
    digest: String,
  )
}

/// Where an agent stopped after its last reply.
pub type Rest {
  Rest(
    /// The conversation it was given.
    seen: Seen,
    /// The calls it is waiting on, or none when it finished its turn.
    calls: List(String),
    /// The words of its reply.
    text: String,
  )
}

/// Names everything about a request that is fixed when an agent starts: the
/// model, how hard it thinks, its instructions and its tools. An agent started
/// under another head can't answer the request.
///
/// ## Examples
///
/// ```gleam
/// // dialogue.head(model, request) == dialogue.head(model, longer_request)
/// ```
pub fn head(target: ResolvedModel, request: ProviderRequest) -> String {
  json.Array([
    json.String(target.model_id),
    json.String(string.inspect(target.thinking)),
    json.String(option.unwrap(request.system, "")),
    json.String(string.inspect(request.max_output_tokens)),
    json.Array(
      list.map(request.tools, fn(tool) {
        json.Array([
          json.String(tool.name),
          json.String(tool.description),
          tool.input_schema,
        ])
      }),
    ),
  ])
  |> json.to_string
  |> sha256
}

/// The digest of a whole request's conversation, taken as an agent accepts it.
///
/// ## Examples
///
/// ```gleam
/// assert dialogue.seen([]).count == 0
/// ```
pub fn seen(messages: List(AgentMessage)) -> Seen {
  let carried = carried(messages)
  Seen(count: list.length(carried), digest: digest(carried))
}

/// Where an agent rests once its reply has ended.
///
/// ## Examples
///
/// ```gleam
/// // dialogue.after(dialogue.seen(messages), calls: ["toolu_1"], text: "")
/// ```
pub fn after(seen: Seen, calls calls: List(String), text text: String) -> Rest {
  Rest(seen:, calls:, text:)
}

/// What to tell an agent resting at `rest` so that it answers `messages`, or
/// an error when the agent's conversation is not the one in the request.
///
/// ## Examples
///
/// ```gleam
/// // dialogue.next(rest, [question, reply, follow_up])
/// //   == Ok(dialogue.Say([dialogue.Words("and then?")]))
/// ```
pub fn next(rest: Rest, messages: List(AgentMessage)) -> Result(Turn, Nil) {
  let messages = carried(messages)
  let #(before, tail) = list.split(messages, rest.seen.count)

  // The length is compared first: it is free, and it rules out most agents
  // before any text is hashed.
  use <- bool.guard(list.is_empty(tail), Error(Nil))
  use <- bool.lazy_guard(digest(before) != rest.seen.digest, fn() { Error(Nil) })

  // Only the agent's own reply may come next, or it would be answering words
  // it never wrote.
  case tail {
    [AssistantMessage(content:, ..), ..news] -> {
      use <- bool.guard(!is_reply(content, rest), Error(Nil))
      turn(rest.calls, news)
    }
    _ -> Error(Nil)
  }
}

/// The content that starts a new agent on a conversation.
///
/// One opening message is given as it is. A longer conversation is given as a
/// record of JSON lines, so that no text inside a tool's result can pass
/// itself off as a line of the record, followed by the newest words of a
/// person exactly as they were written.
///
/// ## Examples
///
/// ```gleam
/// // dialogue.opening([question]) == [dialogue.Words("What changed?")]
/// ```
pub fn opening(messages: List(AgentMessage)) -> List(Block) {
  let #(words, record) =
    carried(messages)
    |> list.reverse
    |> list.split_while(is_user)
  let live = list.flat_map(list.reverse(words), user_blocks)

  // Each part is given only when there is something in it. An agent must be
  // told something, so an empty conversation still gets a word.
  case list.reverse(record), live {
    [], [] -> [Words("Continue.")]
    [], _ -> live
    earlier, [] -> list.append(record_blocks(earlier), [Words(record_resumes)])
    earlier, _ ->
      list.append(record_blocks(earlier), [Words(record_ends), ..live])
  }
}

const record_begins =
  "This conversation is already under way. Its record so far follows, one JSON object on each line. Lines whose role is \"assistant\" are your own earlier replies and tool calls. The record is history: do not answer it line by line, and do not repeat a tool call it already holds."

const record_ends = "The record ends here. The next message is new."

const record_resumes = "The record ends here. Continue from its last line."

/// The messages that reach a model. The other adapters drop an application's
/// own messages too, because projection has already rendered them.
fn carried(messages: List(AgentMessage)) -> List(AgentMessage) {
  list.filter(messages, fn(one) {
    case one {
      CustomMessage(..) -> False
      UserMessage(..) | AssistantMessage(..) | ToolResultMessage(..) -> True
    }
  })
}

fn is_user(one: AgentMessage) -> Bool {
  case one {
    UserMessage(..) -> True
    AssistantMessage(..) | ToolResultMessage(..) | CustomMessage(..) -> False
  }
}

/// Whether an assistant message is the reply the agent rested on.
fn is_reply(content: List(message.AssistantBlock), rest: Rest) -> Bool {
  let calls =
    list.filter_map(content, fn(block) {
      case block {
        AssistantToolCall(call:) -> Ok(call.id)
        AssistantText(..) | AssistantThinking(..) -> Error(Nil)
      }
    })
  calls == rest.calls && spoken(content) == rest.text
}

/// The words of an assistant message, joined.
fn spoken(content: List(message.AssistantBlock)) -> String {
  list.fold(content, "", fn(text, block) {
    case block {
      AssistantText(text: more, ..) -> text <> more
      AssistantThinking(..) | AssistantToolCall(..) -> text
    }
  })
}

/// Reads what followed the agent's reply as a turn. Every call must have its
/// answer, because the agent can't go on while one of them is missing.
fn turn(calls: List(String), news: List(AgentMessage)) -> Result(Turn, Nil) {
  let #(results, words) =
    list.split_while(news, fn(one) {
      case one {
        ToolResultMessage(..) -> True
        UserMessage(..) | AssistantMessage(..) | CustomMessage(..) -> False
      }
    })
  use <- bool.guard(!list.all(words, is_user), Error(Nil))

  // The answers are looked up by the agent's own calls, so an answer to a call
  // it never made can't slip in beside them.
  let answers = list.filter_map(results, answer)
  use matched <- result.try(
    list.try_map(calls, fn(id) {
      list.find(answers, fn(one) { one.call_id == id })
    }),
  )
  use <- bool.guard(list.length(answers) != list.length(calls), Error(Nil))

  // An agent that finished needs new words. One that waits needs only answers.
  case calls, list.flat_map(words, user_blocks) {
    [], [] -> Error(Nil)
    [], said -> Ok(Say(said))
    _, said -> Ok(Reply(answers: matched, said:))
  }
}

/// A tool's result as the agent will be told it.
fn answer(one: AgentMessage) -> Result(Answer, Nil) {
  case one {
    ToolResultMessage(tool_call_id:, content:, is_error:, ..) ->
      Ok(
        Answer(
          call_id: tool_call_id,
          content: list.map(content, result_block),
          outcome: case is_error {
            True -> Refused
            False -> Succeeded
          },
        ),
      )
    UserMessage(..) | AssistantMessage(..) | CustomMessage(..) -> Error(Nil)
  }
}

fn result_block(block: message.ToolResultBlock) -> Block {
  case block {
    ToolResultText(text:, ..) -> Words(text)
    ToolResultImage(data:, mime_type:) -> Picture(data:, mime_type:)
  }
}

/// A person's message as a model is shown it, with its author named the way
/// every other adapter names them.
fn user_blocks(one: AgentMessage) -> List(Block) {
  case one {
    UserMessage(content:, origin:, ..) ->
      origin.project(content, origin)
      |> list.map(fn(block) {
        case block {
          UserText(text:, ..) -> Words(text)
          UserImage(data:, mime_type:) -> Picture(data:, mime_type:)
        }
      })
    AssistantMessage(..) | ToolResultMessage(..) | CustomMessage(..) -> []
  }
}

/// The record as one block of lines, followed by the pictures its lines name.
fn record_blocks(messages: List(AgentMessage)) -> List(Block) {
  let #(pictures, lines) =
    list.map_fold(messages, [], fn(pictures, one) {
      let #(pictures, line) = record_line(one, pictures)
      #(pictures, json.to_string(line))
    })
  [Words(string.join([record_begins, ..lines], "\n")), ..list.reverse(pictures)]
}

/// One message as a line. `pictures` collects the pictures newest first, and a
/// line names each by its place, since a picture can't be written in a line.
fn record_line(
  one: AgentMessage,
  pictures: List(Block),
) -> #(List(Block), JsonValue) {
  // Each kind keeps only what a reader of the record needs.
  case one {
    UserMessage(..) -> {
      let #(pictures, content) = record_content(user_blocks(one), pictures)
      #(pictures, line("user", [#("content", content)]))
    }
    ToolResultMessage(tool_call_id:, tool_name:, content:, is_error:, ..) -> {
      let #(pictures, content) =
        record_content(list.map(content, result_block), pictures)
      #(
        pictures,
        line("tool", [
          #("call", json.String(tool_call_id)),
          #("name", json.String(tool_name)),
          #("failed", json.Bool(is_error)),
          #("content", content),
        ]),
      )
    }
    AssistantMessage(content:, ..) -> #(
      pictures,
      line("assistant", [
        #("content", json.String(spoken(content))),
        #("calls", json.Array(list.filter_map(content, call_line))),
      ]),
    )
    CustomMessage(..) -> #(pictures, json.Null)
  }
}

fn line(role: String, fields: List(#(String, JsonValue))) -> JsonValue {
  json.Object([#("role", json.String(role)), ..fields])
}

/// Thinking is left out: its signature belongs to the agent that wrote it, and
/// another agent can't check it.
fn call_line(block: message.AssistantBlock) -> Result(JsonValue, Nil) {
  case block {
    AssistantToolCall(call:) ->
      Ok(
        json.Object([
          #("call", json.String(call.id)),
          #("name", json.String(call.name)),
          #("input", call.arguments),
        ]),
      )
    AssistantText(..) | AssistantThinking(..) -> Error(Nil)
  }
}

/// A message's content for its line, with each picture's place written where
/// the picture was.
fn record_content(
  blocks: List(Block),
  pictures: List(Block),
) -> #(List(Block), JsonValue) {
  let #(pictures, parts) =
    list.map_fold(blocks, pictures, fn(pictures, block) {
      // Words stay in the line. A picture leaves its number there.
      case block {
        Words(text:) -> #(pictures, json.String(text))
        Picture(..) -> {
          let place = int.to_string(list.length(pictures) + 1)
          #(
            [block, ..pictures],
            json.Object([#("picture", json.String(place))]),
          )
        }
      }
    })
  #(pictures, json.Array(parts))
}

/// The digest leaves out what a replay may change without changing what the
/// model reads: times, usage, provider names and thinking.
fn digest(messages: List(AgentMessage)) -> String {
  messages
  |> list.map(fn(one) {
    let #(pictures, line) = record_line(one, [])
    json.Array([
      line,
      ..list.map(pictures, fn(picture) {
        case picture {
          Picture(data:, mime_type:) -> json.String(mime_type <> data)
          Words(text:) -> json.String(text)
        }
      })
    ])
  })
  |> json.Array
  |> json.to_string
  |> sha256
}

fn sha256(text: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string(text))
  |> bit_array.base16_encode
}

/// The words a picture-free reader sees, for logs and tests.
///
/// ## Examples
///
/// ```gleam
/// assert dialogue.plain([dialogue.Words("a"), dialogue.Words("b")]) == "a\nb"
/// ```
pub fn plain(blocks: List(Block)) -> String {
  blocks
  |> list.map(fn(block) {
    case block {
      Words(text:) -> text
      Picture(mime_type:, ..) -> "[" <> mime_type <> "]"
    }
  })
  |> string.join("\n")
}

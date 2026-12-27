//// A ticket's conversation, as the project's router reads it
//// (protocol-change/144).
////
//// The router answers the owner's questions about work in progress, and what a
//// worker found or decided is said in its session and nowhere on the board. A
//// session's records are too many and too large to hand over, so this module
//// turns the newest of them into a page: what a person or a message said, what
//// the worker said, one line for each tool call and how it ended. A tool's
//// output, the model's reasoning and the frames the harness writes are left out.
////
//// The module is pure. Reading the session file is `project_start`'s, and the
//// words are session text throughout: a worker, a stranger or a tool chose them,
//// so the page that carries them says they are evidence and not instructions.
////
//// ## Flow
////
//// `of_records` → `said` / `steps` → `fill` → `to_json`
////
//// 1. `of_records` takes a window of the main strand, newest first, and joins
////    each tool call to its result through `tool_activity.calls`.
//// 2. `said` and `steps` make the lines of one record.
//// 3. `fill` keeps whole records from the newest back while they fit in one
////    page, and says where the page before starts.
//// 4. `to_json` is the page as the router reads it.

import core/entry.{type Entry}
import core/ids
import core/json.{type JsonValue}
import core/message
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/step_words
import session_view/timeline
import session_view/tool_activity

/// The most records one page is made from.
pub const window = 120

/// The most bytes of words one page carries.
pub const page_bytes = 24_000

/// The most characters of one message a page carries.
pub const said_chars = 4000

/// The most characters of the line for one tool call.
pub const step_chars = 300

/// Who a line is from, or what it is.
pub type From {
  /// A person who typed into the session.
  Person

  /// A message of the project's, delivered to the worker.
  Message(
    /// The stored trigger's id, which `trigger:ID` reads.
    trigger: String,
  )

  /// Another agent, or the project itself, writing to the worker.
  Agent

  /// The worker.
  Worker

  /// A tool call of the worker's.
  Step(
    /// How it ended.
    ending: Ending,
  )

  /// The point where the session's context was summarized.
  Compacted
}

/// How a tool call ended.
pub type Ending {
  /// Its result reported success.
  Succeeded

  /// Its result reported a failure.
  Failed

  /// The window holds no result: the call is running, was cut off, or answered
  /// after this page.
  NoResult
}

/// One line of a page.
pub type Line {
  Line(
    /// The sequence number of the record it is from.
    seq: Int,
    /// When, in Unix milliseconds.
    at_ms: Int,
    /// Who or what it is from.
    from: From,
    /// Its words, which are session text.
    words: String,
  )
}

/// A page of a conversation.
pub type Page {
  Page(
    /// The lines, oldest first.
    lines: List(Line),
    /// Where to read on from for the page before, or none at the start of the
    /// conversation.
    earlier: Option(Int),
  )
}

/// The page a window of records makes. `newest_first` is the main strand's
/// branch from the leaf, or from a cursor, back; one that holds `window` records
/// may have more before it.
///
/// ## Examples
///
/// ```gleam
/// assert project_transcript.of_records([]) == Page([], None)
/// ```
pub fn of_records(newest_first: List(Entry)) -> Page {
  let calls =
    tool_activity.calls(list.reverse(newest_first))
    |> list.group(fn(call) { call.source })

  // A window that came back full was cut by its limit and not by the start of
  // the conversation.
  let beyond = case list.length(newest_first) >= window {
    True -> list.last(newest_first) |> result.map(seq_of) |> option.from_result
    False -> None
  }

  fill(newest_first, calls, beyond, page_bytes, [])
}

/// Adds whole records to the page from the newest back. The first is always
/// taken, so every page moves, and `said_chars` keeps it within reason.
fn fill(
  records: List(Entry),
  calls: Dict(ids.EntryId, List(tool_activity.Call)),
  beyond: Option(Int),
  room: Int,
  lines: List(Line),
) -> Page {
  // The page ends with the window or with the first record that does not fit.
  case records {
    [] -> Page(lines, beyond)
    [record, ..rest] -> {
      let made = list.append(said(record), steps(record, calls))
      let left =
        list.fold(made, room, fn(left, line) {
          left - string.byte_size(line.words)
        })

      // A record that does not fit starts the page before this one, whose
      // cursor is exclusive.
      case left < 0 && lines != [] {
        True -> Page(lines, Some(seq_of(record) + 1))
        False -> fill(rest, calls, beyond, left, list.append(made, lines))
      }
    }
  }
}

/// What a record says in words.
fn said(record: Entry) -> List(Line) {
  case record {
    entry.MessageEntry(message: sent, seq:, ts:, ..) ->
      case speaker(sent), string.trim(text_of(sent)) {
        Error(Nil), _ | _, "" -> []
        Ok(from), words -> [Line(seq, ts, from, clip(words, said_chars))]
      }
    entry.CompactionEntry(seq:, ts:, ..) -> [
      Line(seq, ts, Compacted, "The context was summarized here."),
    ]
    entry.BranchSummaryEntry(..) | entry.CustomEntry(..) -> []
  }
}

/// Who a message is from, or an error for one a reader is not shown: a tool's
/// output and the frames the harness wrote for the model.
fn speaker(sent: message.AgentMessage) -> Result(From, Nil) {
  case sent, timeline.harness_written(sent) {
    _, True -> Error(Nil)
    message.UserMessage(origin:, ..), False ->
      Ok(case origin {
        Some(message.Origin(..)) -> Person
        Some(message.TriggerOrigin(trigger:, ..)) -> Message(trigger)

        // A message with no origin is the host's own: a brief or a wake-up.
        Some(message.PeerOrigin(..)) | Some(message.StrandOrigin(..)) | None ->
          Agent
      })
    message.AssistantMessage(..), False -> Ok(Worker)
    message.ToolResultMessage(..), False | message.CustomMessage(..), False ->
      Error(Nil)
  }
}

/// The text of a message, without images, reasoning or tool calls.
fn text_of(sent: message.AgentMessage) -> String {
  case sent {
    message.UserMessage(content:, ..) ->
      list.filter_map(content, fn(block) {
        case block {
          message.UserText(text:, ..) -> Ok(text)
          message.UserImage(..) -> Error(Nil)
        }
      })
      |> string.join("\n")
    message.AssistantMessage(content:, ..) ->
      list.filter_map(content, fn(block) {
        case block {
          message.AssistantText(text:, ..) -> Ok(text)
          message.AssistantThinking(..) | message.AssistantToolCall(..) ->
            Error(Nil)
        }
      })
      |> string.join("\n")
    message.ToolResultMessage(..) | message.CustomMessage(..) -> ""
  }
}

/// The tool calls a record made, each in the words the session's own page uses.
fn steps(
  record: Entry,
  calls: Dict(ids.EntryId, List(tool_activity.Call)),
) -> List(Line) {
  dict.get(calls, record.id)
  |> result.unwrap([])
  |> list.map(fn(call) {
    // Only the call's own result says how it ended.
    let ending = case call.outcome {
      Some(message.ToolResultMessage(is_error: False, ..)) -> Succeeded
      Some(message.ToolResultMessage(is_error: True, ..)) -> Failed
      Some(_) | None -> NoResult
    }

    Line(
      record.seq,
      record.ts,
      Step(ending),
      clip(step_words.text(step_words.of_call(call)), step_chars),
    )
  })
}

/// The sequence number of a record.
fn seq_of(record: Entry) -> Int {
  record.seq
}

/// The start of a text, with a note of how much was left out.
fn clip(text: String, limit: Int) -> String {
  let length = string.length(text)

  // A cut says how much is gone, so half a message does not read as all of it.
  case length > limit {
    True ->
      string.slice(text, 0, limit)
      <> "… ["
      <> int.to_string(length - limit)
      <> " more characters]"
    False -> text
  }
}

/// A page's fields as `project_read` answers them.
///
/// ## Examples
///
/// ```gleam
/// // project_transcript.to_json(page)
/// ```
pub fn to_json(page: Page) -> List(#(String, JsonValue)) {
  [
    #("lines", json.Array(list.map(page.lines, line_json))),
    #("earlier", case page.earlier {
      Some(place) -> json.Int(place)
      None -> json.Null
    }),
  ]
}

/// One line of a page.
fn line_json(line: Line) -> JsonValue {
  // A message names its trigger and a call its ending; the rest are who spoke.
  let from = case line.from {
    Person -> [#("from", json.String("person"))]
    Message(trigger) -> [
      #("from", json.String("message")),
      #("trigger", json.String(trigger)),
    ]
    Agent -> [#("from", json.String("agent"))]
    Worker -> [#("from", json.String("worker"))]
    Step(ending) -> [
      #("from", json.String("step")),
      #("ended", json.String(ending_word(ending))),
    ]
    Compacted -> [#("from", json.String("compaction"))]
  }

  json.Object(
    list.append(from, [
      #("at_ms", json.Int(line.at_ms)),
      #("words", json.String(line.words)),
    ]),
  )
}

/// How a call ended, in a word for the model.
fn ending_word(ending: Ending) -> String {
  case ending {
    Succeeded -> "ok"
    Failed -> "failed"
    NoResult -> "not on this page"
  }
}

//// What a project's router wrote to somebody outside the project and may not
//// send by itself, as the board's `held` lists it (protocol-change/142): a
//// reply, or a thread or hand-off it wants to start (protocol-change/160).
////
//// A router reads the project's code and reads strangers' messages, so what it
//// says to a stranger waits for the owner to read and send. A client shows each
//// one and answers with its key. It is a module of its own, beside
//// `project_board`, because the terminal's command and a page read these rows
//// without needing the tickets around them.
////
//// ## Flow
////
//// `decode` → `held` → `summary`
////
//// `decode` finds the list in a board and `held` reads one row of it. A row
//// that names no key can't be answered, so it is left out. `summary` is the
//// line a client that draws only tickets puts under them.

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import session_view/text_hygiene

/// One reply or start waiting for the owner.
pub type Held {
  Held(
    /// What `projects.settle_reply` takes to name it.
    key: String,
    /// Where it would go, in the daemon's words, such as `#12`, or `room/t1` for
    /// a relay's thread (protocol-change/157).
    to: String,
    /// `acknowledge`, `clarify`, `decline` or `answer` for a reply, and
    /// `new thread` or `hand-off` for a start. For a start, `to` ends in whom
    /// it is for instead of a thread, and the text opens with its title.
    purpose: String,
    /// The router's text. It is untrusted: a stranger's message shaped it.
    text: String,
  )
}

/// The held replies of a board, oldest first. A daemon from before they existed
/// sends no list, which reads as none.
///
/// ## Examples
///
/// ```gleam
/// assert project_held.decode(json.Object([])) == []
/// ```
pub fn decode(board: JsonValue) -> List(Held) {
  case member(board, "held") {
    Ok(json.Array(rows)) -> list.filter_map(rows, held)
    Ok(_) | Error(Nil) -> []
  }
}

/// One row. Only the key is needed to act on it; a text that is missing is
/// shown as empty instead of hiding a reply that is waiting.
fn held(row: JsonValue) -> Result(Held, Nil) {
  use key <- result.map(text(row, "key"))
  let word = fn(name) { result.unwrap(text(row, name), "") }
  Held(key:, to: word("to"), purpose: word("purpose"), text: word("text"))
}

/// Whether this opens something of the router's own, and so answers nobody.
///
/// ## Examples
///
/// ```gleam
/// assert project_held.is_start(project_held.Held("k", "room/ada", "hand-off", ""))
/// ```
pub fn is_start(waiting: Held) -> Bool {
  case waiting.purpose {
    "new thread" | "hand-off" -> True
    _ -> False
  }
}

/// How many wait, in words, or `Error` when none does.
///
/// ## Examples
///
/// ```gleam
/// assert project_held.summary([]) == Error(Nil)
/// ```
pub fn summary(waiting: List(Held)) -> Result(String, Nil) {
  // A start is not a reply, so a list holding one is counted as messages.
  let #(one, many) = case list.any(waiting, is_start) {
    True -> #("message", "messages")
    False -> #("reply", "replies")
  }

  // Nothing waiting has no line at all, and one waiting takes a singular verb.
  case waiting {
    [] -> Error(Nil)
    [_] -> Ok("1 " <> one <> " waits for you to send it")
    _ ->
      Ok(
        int.to_string(list.length(waiting))
        <> " "
        <> many
        <> " wait for you to send them",
      )
  }
}

/// The line over one row: what it does and where it would be posted.
///
/// ## Examples
///
/// ```gleam
/// assert project_held.heading(project_held.Held("k", "#12", "clarify", "Which?"))
///   == "Asks a question on #12"
/// ```
pub fn heading(waiting: Held) -> String {
  // A purpose from a newer daemon still says that a reply is waiting.
  let does = case waiting.purpose {
    "acknowledge" -> "Acknowledges a message"
    "clarify" -> "Asks a question"
    "decline" -> "Declines a request"
    "answer" -> "Answers a question"
    _ -> "Replies"
  }

  let to = text_hygiene.single_line(waiting.to)

  // A start's `to` is the source and whom it is for, not a thread.
  case waiting.purpose, string.split_once(to, "/") {
    "new thread", Ok(#(source, who)) ->
      "Opens a thread on " <> source <> " for " <> who
    "hand-off", Ok(#(source, who)) ->
      "Hands work to " <> who <> " on " <> source
    _, _ -> does <> " on " <> to
  }
}

/// What sending one row does. Only one on a GitHub thread is posted there and
/// under the owner's name, and a client must not say so of any other.
///
/// ## Examples
///
/// ```gleam
/// assert project_held.sending(project_held.Held("k", "room/t1", "clarify", "Which?"))
///   == "Sending it lets the program that brought the message post it there."
/// ```
pub fn sending(waiting: Held) -> String {
  // No message led a start here, so it is the source's program that posts it.
  case string.starts_with(waiting.to, "#"), is_start(waiting) {
    True, _ -> "Sending it posts it on GitHub as you."
    False, True -> "Sending it lets that source's program post it."
    False, False ->
      "Sending it lets the program that brought the message post it there."
  }
}

/// The owner's word on a waiting reply.
pub type Ruling {
  /// Post it.
  Send

  /// Drop it.
  Discard
}

/// The word `projects.settle_reply` takes for a ruling.
///
/// ## Examples
///
/// ```gleam
/// assert project_held.ruling_word(project_held.Send) == "send"
/// ```
pub fn ruling_word(ruling: Ruling) -> String {
  case ruling {
    Send -> "send"
    Discard -> "discard"
  }
}

/// What a client says once the daemon took a ruling.
///
/// ## Examples
///
/// ```gleam
/// assert project_held.ruled_words(project_held.Discard) == "It was dropped."
/// ```
pub fn ruled_words(ruling: Ruling) -> String {
  case ruling {
    Send -> "It is on its way."
    Discard -> "It was dropped."
  }
}

fn text(row: JsonValue, name: String) -> Result(String, Nil) {
  case member(row, name) {
    Ok(json.String(value:)) -> Ok(value)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

fn member(value: JsonValue, name: String) -> Result(JsonValue, Nil) {
  case value {
    json.Object(fields:) -> list.key_find(fields, name)
    _ -> Error(Nil)
  }
}

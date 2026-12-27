//// The replies a project's router wrote to somebody outside the project, as
//// the board's `held` lists them (protocol-change/142).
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

/// One reply waiting for the owner.
pub type Held {
  Held(
    /// What `projects.settle_reply` takes to name it.
    key: String,
    /// Where it would go, in the daemon's words, such as `#12`.
    to: String,
    /// `acknowledge`, `clarify` or `decline`.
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

/// How many replies wait, in words, or `Error` when none does.
///
/// ## Examples
///
/// ```gleam
/// assert project_held.summary([]) == Error(Nil)
/// ```
pub fn summary(waiting: List(Held)) -> Result(String, Nil) {
  case waiting {
    [] -> Error(Nil)
    [_] -> Ok("1 reply waits for you to send it")
    _ ->
      Ok(
        int.to_string(list.length(waiting))
        <> " replies wait for you to send them",
      )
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

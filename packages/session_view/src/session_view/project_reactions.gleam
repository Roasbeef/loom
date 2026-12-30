//// The emoji on a project's messages, as a client holds and draws them
//// (protocol-change/152).
////
//// The daemon keeps the table and sends each message's marks with the message,
//// in `projects.conversation` and `projects.ticket`. This is the reading side:
//// the decoder, the change a client applies when the daemon has accepted its
//// own press, the emoji a picker offers and the words for who left a mark.
////
//// An emoji is text another party chose, a model's included, so a client draws
//// it as text and nothing else.

import core/json.{type JsonValue}
import gleam/list
import gleam/string
import session_view/text_hygiene

/// The actor name of the person the project belongs to.
pub const owner = "owner"

/// The actor name of the project's router.
pub const router = "router"

/// The emoji a picker offers. The daemon takes any single one and a client
/// shows whatever it holds, so this only limits what is one press away.
pub const picker = ["👍", "👎", "❤️", "🎉", "😂", "👀", "✅", "🙏"]

/// One emoji on one message, with everybody who left it.
pub type Mark {
  Mark(
    /// The emoji.
    emoji: String,
    /// Who left it, first first: `owner`, `router`, or a ticket's id for that
    /// ticket's worker.
    by: List(String),
  )
}

/// Whether a press leaves a mark or takes it back.
pub type Change {
  /// Leave the mark.
  Add

  /// Take it back.
  Remove
}

/// The marks in the `reactions` field of an entry, or none when it has none. A
/// row that is not a mark is left out.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.decode([]) == []
/// ```
pub fn decode(fields: List(#(String, JsonValue))) -> List(Mark) {
  case list.key_find(fields, "reactions") {
    Ok(json.Array(rows)) -> list.filter_map(rows, mark_row)
    Ok(_) | Error(Nil) -> []
  }
}

/// One row: an emoji and the actors who left it.
fn mark_row(value: JsonValue) -> Result(Mark, Nil) {
  case value {
    json.Object(fields) ->
      case list.key_find(fields, "emoji"), list.key_find(fields, "by") {
        Ok(json.String(emoji)), Ok(json.Array(by)) ->
          case drawable(emoji) {
            True -> Ok(Mark(emoji:, by: list.filter_map(by, actor_row)))
            False -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// Whether a mark's text may be drawn: one grapheme of at most forty bytes
/// with no control or reordering character. It is not run through
/// `text_hygiene`, which takes out the selector and the joiner an emoji such as
/// the heart or a family is built with.
fn drawable(emoji: String) -> Bool {
  string.length(emoji) == 1
  && string.byte_size(emoji) <= 40
  && list.all(string.to_utf_codepoints(emoji), fn(point) {
    let code = string.utf_codepoint_to_int(point)

    code >= 0x20
    && { code < 0x7F || code > 0x9F }
    && { code < 0x202A || code > 0x202E }
    && { code < 0x2066 || code > 0x2069 }
  })
}

/// One actor's name.
fn actor_row(value: JsonValue) -> Result(String, Nil) {
  case value {
    json.String(name) -> Ok(text_hygiene.single_line(name))
    _ -> Error(Nil)
  }
}

/// Whether the owner's mark of this emoji is among these.
///
/// ## Examples
///
/// ```gleam
/// assert !project_reactions.is_mine(project_reactions.Mark("👍", ["router"]))
/// ```
pub fn is_mine(mark: Mark) -> Bool {
  list.contains(mark.by, owner)
}

/// The marks after the owner's press was accepted. A change that already holds
/// leaves them as they were, and a mark nobody holds is dropped.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.applied([], "👍", project_reactions.Add)
///   == [project_reactions.Mark("👍", ["owner"])]
/// ```
pub fn applied(marks: List(Mark), emoji: String, change: Change) -> List(Mark) {
  let held = list.any(marks, fn(mark) { mark.emoji == emoji })

  // A new emoji goes after the ones already there, as the daemon orders them.
  case change, held {
    Add, False -> list.append(marks, [Mark(emoji:, by: [owner])])
    Add, True ->
      list.map(marks, fn(mark) {
        case mark.emoji == emoji && !is_mine(mark) {
          True -> Mark(..mark, by: list.append(mark.by, [owner]))
          False -> mark
        }
      })
    Remove, _ ->
      list.map(marks, fn(mark) {
        case mark.emoji == emoji {
          True -> Mark(..mark, by: list.filter(mark.by, fn(a) { a != owner }))
          False -> mark
        }
      })
      |> list.filter(fn(mark) { !list.is_empty(mark.by) })
  }
}

/// Who left a mark, in words: the owner as `You`, the router, or the thread's
/// title for its worker. A thread `title` does not know is `a thread`.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.reactors(["owner", "router"], fn(_) { Error(Nil) })
///   == "You, Router"
/// ```
pub fn reactors(
  by: List(String),
  title: fn(String) -> Result(String, Nil),
) -> String {
  list.map(by, fn(actor) {
    case actor == owner, actor == router, title(actor) {
      True, _, _ -> "You"
      False, True, _ -> "Router"
      False, False, Ok(words) -> words
      False, False, Error(Nil) -> "a thread"
    }
  })
  |> string.join(", ")
}

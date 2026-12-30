//// The comments the owner makes on a project's shared documents, as a value.
////
//// The daemon keeps no comments. One is an ordinary message: it goes to the
//// thread that wrote the document, or to the project when that thread takes no
//// message, and it quotes the passage it is about. The wording and the rule for
//// who receives it are the desktop app's (`ProjectRemarkRule`), so a thread
//// reads the same message from either place.
////
//// The page holds what was sent only for this visit. The message itself is the
//// record, in the thread's transcript or the project's conversation.
////
//// ## Flow
////
//// `pick` → `sent` → `settled`, then `unsent` or `dismissed`.
////
//// 1. `passages` cuts a document into the blocks a person can comment on.
//// 2. `pick` opens the box on one of them.
//// 3. `recipient` says who it goes to and `message` how it reads there.
//// 4. `sent` keeps the comment, and `settled` records what became of it.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/project_board as board

/// The most characters of a passage a comment quotes.
pub const quote_limit = 1200

/// The most comments the page keeps.
pub const kept = 40

/// The document a comment is on.
pub type Subject {
  Subject(
    /// The file's name.
    name: String,
    /// The version that was read.
    version: Int,
    /// The ticket of the thread that saved it, or none when no thread did.
    ticket: Option(String),
  )
}

/// Who a comment goes to.
pub type Recipient {
  /// The project's router.
  ToProject(
    /// The name the page calls the project.
    name: String,
  )

  /// The thread that wrote the document.
  ToThread(
    /// Its ticket.
    ticket: String,
    /// The worker's session, which the message is sent to.
    session: String,
    /// The thread's title.
    title: String,
  )
}

/// Whether a worker's session is running, so it can be written to.
pub type Residency {
  /// The daemon hosts it.
  Running

  /// It is at rest, or the page does not list it.
  Away
}

/// The box that is open.
pub type Draft {
  Draft(
    /// The document.
    subject: Subject,
    /// Which block of it was picked.
    block: Int,
    /// The passage as it will be quoted.
    quote: String,
  )
}

/// What became of one comment.
pub type State {
  /// The daemon has not answered.
  Sending

  /// It arrived.
  Sent

  /// It did not, or nobody can say that it did.
  Unsent(
    /// Why, in words.
    words: String,
  )
}

/// One comment the owner sent.
pub type Remark {
  Remark(
    /// The id it was sent under. The project records an id once.
    id: String,
    /// The document.
    subject: Subject,
    /// The words the owner typed.
    text: String,
    /// The whole message as it was sent.
    message: String,
    /// Who it went to.
    to: Recipient,
    /// What became of it.
    state: State,
  )
}

/// A project page's comments.
pub type Comments {
  Comments(
    /// The box that is open, if one is.
    open: Option(Draft),
    /// What was sent, oldest first.
    remarks: List(Remark),
    /// How many were sent, which keys the box and makes the next id.
    count: Int,
  )
}

/// No comment yet.
///
/// ## Examples
///
/// ```gleam
/// assert project_remarks.none().remarks == []
/// ```
pub fn none() -> Comments {
  Comments(open: None, remarks: [], count: 0)
}

/// The blocks of a document, cut at blank lines. A fenced block of code stays
/// whole, blank lines and all.
///
/// ## Examples
///
/// ```gleam
/// assert project_remarks.passages("a\n\nb") == ["a", "b"]
/// ```
pub fn passages(content: String) -> List(String) {
  let lines = string.split(string.replace(content, "\r\n", "\n"), "\n")

  // A fence line opens or closes a fence; a blank one outside it ends a block.
  let #(done, open, _fence) =
    list.fold(lines, #([], [], Outside), fn(state, line) {
      let #(done, open, fence) = state
      let trimmed = string.trim(line)

      // A fence line opens or closes a fence.
      let next = case string.starts_with(trimmed, "```"), fence {
        True, Outside -> Inside
        True, Inside -> Outside
        False, _ -> fence
      }

      // Only a blank line outside a fence ends the block in hand.
      case trimmed, fence {
        "", Outside -> #(closed(done, open), [], next)
        _, _ -> #(done, [line, ..open], next)
      }
    })

  list.reverse(closed(done, open))
}

/// Whether a line of a document is inside a fence of code.
type Fence {
  Inside
  Outside
}

/// The blocks with the one in hand added, if it holds anything.
fn closed(done: List(String), open: List(String)) -> List(String) {
  case open {
    [] -> done
    _ -> [string.join(list.reverse(open), "\n"), ..done]
  }
}

/// The passage as it is quoted, or nothing when there is nothing to quote.
///
/// ## Examples
///
/// ```gleam
/// assert project_remarks.quote("  a\n\n\tb ") == Ok("a\nb")
/// ```
pub fn quote(selected: String) -> Result(String, Nil) {
  let text =
    string.replace(selected, "\r\n", "\n")
    |> string.split("\n")
    |> list.map(fn(line) { string.trim(string.replace(line, "\t", " ")) })
    |> list.filter(fn(line) { line != "" })
    |> string.join("\n")

  // A long passage is known by its start.
  case text, string.length(text) > quote_limit {
    "", _ -> Error(Nil)
    _, False -> Ok(text)
    _, True -> Ok(string.trim(string.slice(text, 0, quote_limit)) <> "…")
  }
}

/// Opens the box on a block of a document.
///
/// ## Examples
///
/// ```gleam
/// let subject = project_remarks.Subject("a.md", 1, None)
/// let held = project_remarks.pick(project_remarks.none(), subject, 0, "a")
/// assert held.open != None
/// ```
pub fn pick(
  held: Comments,
  subject: Subject,
  block: Int,
  passage: String,
) -> Comments {
  case quote(passage) {
    Ok(quoted) ->
      Comments(..held, open: Some(Draft(subject:, block:, quote: quoted)))
    Error(Nil) -> held
  }
}

/// Puts the box away.
///
/// ## Examples
///
/// ```gleam
/// assert project_remarks.close(project_remarks.none()).open == None
/// ```
pub fn close(held: Comments) -> Comments {
  Comments(..held, open: None)
}

/// Who a comment goes to: the thread that wrote the document while it can be
/// written to, or else the project. A thread that waits for the answer to its
/// question takes nothing else, so the comment goes to the project then too.
///
/// ## Examples
///
/// ```gleam
/// // project_remarks.recipient(subject, "Loom", None, fn(_) { project_remarks.Away })
/// ```
pub fn recipient(
  subject: Subject,
  project: String,
  held: Option(board.Board),
  residency: fn(String) -> Residency,
) -> Recipient {
  let thread = {
    use id <- result.try(option.to_result(subject.ticket, Nil))
    use found <- result.try(option.to_result(held, Nil))
    use ticket <- result.try(
      list.find(found.tickets, fn(each) { each.id == id }),
    )
    use session <- result.try(option.to_result(ticket.session, Nil))

    // An open question, an ended thread and a resting worker take no message.
    case ticket.question, ticket.stage, residency(session) {
      Some(_), _, _ | _, board.Ended(_), _ | _, _, Away -> Error(Nil)
      None, _, Running -> Ok(ToThread(id, session, board.title_words(ticket)))
    }
  }

  result.unwrap(thread, ToProject(project))
}

/// What the box calls the recipient.
///
/// ## Examples
///
/// ```gleam
/// assert project_remarks.name_of(project_remarks.ToProject("Loom")) == "Loom"
/// ```
pub fn name_of(to: Recipient) -> String {
  case to {
    ToProject(name:) -> name
    ToThread(title:, ..) -> title
  }
}

/// The comment as its reader gets it. The router is also told which thread
/// wrote the document, since it is asked to reach it.
///
/// ## Examples
///
/// ```gleam
/// // project_remarks.message("Why?", subject, "a", project_remarks.ToProject("x"))
/// ```
pub fn message(
  text: String,
  subject: Subject,
  quoted: String,
  to: Recipient,
) -> String {
  let place =
    "`"
    <> subject.name
    <> "` (version "
    <> int.to_string(subject.version)
    <> " of the project's shared file)"

  // Only the router needs to be told whose document it is.
  let place = case to, subject.ticket {
    ToProject(_), Some(ticket) ->
      place <> ", which the thread on ticket " <> ticket <> " wrote"
    ToProject(_), None | ToThread(..), _ -> place
  }

  let lines =
    string.split(quoted, "\n")
    |> list.map(fn(line) { "> " <> line })
    |> string.join("\n")

  "My comment on "
  <> place
  <> ", on this passage:\n\n"
  <> lines
  <> "\n\n"
  <> text
}

/// Keeps a comment that was just sent and puts the box away. The oldest that
/// arrived are dropped past `kept`; one that did not is the only copy of its
/// words and stays.
///
/// ## Examples
///
/// ```gleam
/// // project_remarks.sent(held, remark)
/// ```
pub fn sent(held: Comments, remark: Remark) -> Comments {
  let all = list.append(held.remarks, [remark])
  let over = list.length(all) - kept
  let #(remarks, _) =
    list.fold(all, #([], over), fn(state, each) {
      let #(keep, left) = state

      // The oldest that arrived make room first.
      case each.state, left > 0 {
        Sent, True -> #(keep, left - 1)
        Sent, False | Sending, _ | Unsent(_), _ -> #([each, ..keep], left)
      }
    })

  Comments(open: None, remarks: list.reverse(remarks), count: held.count + 1)
}

/// What the daemon said of the comment with this id.
///
/// ## Examples
///
/// ```gleam
/// // project_remarks.settled(held, "7-comment-0", project_remarks.Sent)
/// ```
pub fn settled(held: Comments, id: String, state: State) -> Comments {
  Comments(
    ..held,
    remarks: list.map(held.remarks, fn(each) {
      case each.id == id {
        True -> Remark(..each, state:)
        False -> each
      }
    }),
  )
}

/// The comment with this id, if it did not arrive and may be sent again.
///
/// ## Examples
///
/// ```gleam
/// assert project_remarks.unsent(project_remarks.none(), "x") == Error(Nil)
/// ```
pub fn unsent(held: Comments, id: String) -> Result(Remark, Nil) {
  list.find(held.remarks, fn(each) {
    case each.state {
      Unsent(_) -> each.id == id
      Sending | Sent -> False
    }
  })
}

/// Puts a comment away, unless it is on its way.
///
/// ## Examples
///
/// ```gleam
/// assert project_remarks.dismissed(project_remarks.none(), "x").remarks == []
/// ```
pub fn dismissed(held: Comments, id: String) -> Comments {
  Comments(
    ..held,
    remarks: list.filter(held.remarks, fn(each) {
      each.id != id || each.state == Sending
    }),
  )
}

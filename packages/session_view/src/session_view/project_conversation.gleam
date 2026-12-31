//// What an owner and a project's router said to each other, as a client holds
//// it: the pages of `projects.conversation`, decoded totally and joined into one
//// (protocol-change/139).
////
//// The daemon pushes nothing about a project, so an open conversation is read
//// again and again. Each read is the newest page, and a person who scrolls up
//// asks for older ones. `Conversation` is the two joined, and two facts about the
//// data decide how.
////
//// - An entry does not change once written, except a post, whose outcome is read
////   as it is now. So a fresh page replaces every entry it covers and never adds
////   to it.
//// - A page starts at a line of the ledger, and `next` names that line. If more
////   than a page arrived since the last read, there are entries between what is
////   held and what came. `refreshed` then drops what is held and does not show a
////   conversation with a hole in it.
////
//// Every text is external, an answer too, because the router has read what
//// strangers wrote. The decoders make each one safe to draw.
////
//// ## Flow
////
//// `decode` → `refreshed` or `extended` → `outcome_words`, `change_words`

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/project_board
import session_view/project_reactions
import session_view/text_hygiene

/// What became of a post.
pub type Outcome {
  /// The router has not decided.
  Waiting

  /// The router answered it, and there is nothing more to do.
  Answered

  /// It opened a ticket, or joined or reopened one.
  Ticketed

  /// It stopped a ticket.
  Stopped

  /// The router decided it needs nothing.
  Ignored

  /// The router asked the owner something about it and is waiting to be told.
  Asked

  /// The router was offered it several times and decided nothing.
  Unrouted

  /// A word this client does not know, kept as the daemon sent it.
  UnknownOutcome(
    /// The daemon's word.
    word: String,
  )
}

/// Whether a text is all there.
pub type Extent {
  /// The text as it was written.
  Whole

  /// The start of a text that is too long for a page.
  Cut
}

/// Why a ticket is in the conversation.
pub type Change {
  /// It came to need a person.
  NeedsPerson

  /// It ended.
  Ended

  /// A word this client does not know.
  UnknownChange(
    /// The daemon's word.
    word: String,
  )
}

/// What the router wants of the owner in a message nobody asked for.
pub type Want {
  /// To know something.
  Nothing

  /// An answer, which the owner has not given.
  AnAnswer

  /// An answer, which the owner has given or which is no longer needed.
  NoLonger
}

/// One thing that was said or that happened.
pub type Entry {
  /// The owner's message to the project.
  Post(
    /// The ledger line it arrived at.
    seq: Int,
    /// When, in Unix milliseconds, when the daemon said.
    at_ms: Option(Int),
    /// The message's id.
    trigger: String,
    /// What it says.
    text: String,
    /// Whether that is all of it.
    extent: Extent,
    /// What became of it.
    outcome: Outcome,
    /// The ticket it opened, joined, reopened or stopped.
    ticket: Option(String),
    /// The emoji on it.
    marks: List(project_reactions.Mark),
  )

  /// The router's reply to a post.
  Answer(
    /// The ledger line of the reply.
    seq: Int,
    /// When, in Unix milliseconds, when the daemon said.
    at_ms: Option(Int),
    /// The post it replies to.
    trigger: String,
    /// What it says.
    text: String,
    /// Whether that is all of it.
    extent: Extent,
    /// The emoji on it.
    marks: List(project_reactions.Mark),
  )

  /// The router wrote without being asked.
  Message(
    /// The ledger line of the message.
    seq: Int,
    /// When, in Unix milliseconds, when the daemon said.
    at_ms: Option(Int),
    /// What it says.
    text: String,
    /// Whether that is all of it.
    extent: Extent,
    /// What it wants.
    want: Want,
    /// The answers it suggests.
    options: List(String),
    /// Which of them the router would pick.
    recommended: Option(Int),
    /// The title of the ticket it is about, which a stranger may have written.
    about: Option(String),
    /// The emoji on it.
    marks: List(project_reactions.Mark),
  )

  /// A ticket that came to need a person, or ended.
  Ticket(
    /// The ledger line of the change.
    seq: Int,
    /// When, in Unix milliseconds, when the daemon said.
    at_ms: Option(Int),
    /// The ticket's id.
    ticket: String,
    /// Its title, which a stranger may have written.
    title: String,
    /// What happened to it.
    change: Change,
    /// The stage it came to.
    stage: project_board.Stage,
  )
}

/// The entries a client holds, with no hole between them.
pub type Conversation {
  Conversation(
    /// Oldest first.
    entries: List(Entry),
    /// What to ask for as `before` to read further up, or none at the start.
    earlier: Option(Int),
  )
}

/// Decodes a page of a conversation. A kind of entry this client does not know
/// is left out, because there is no telling how to draw it.
///
/// ## Examples
///
/// ```gleam
/// assert project_conversation.decode(json.Null)
///   == Error("the conversation was not an object")
/// ```
pub fn decode(value: JsonValue) -> Result(Conversation, String) {
  case value {
    json.Object(fields) ->
      case list.key_find(fields, "entries") {
        Ok(json.Array(rows)) ->
          Ok(Conversation(
            entries: list.filter_map(rows, entry_row),
            earlier: int_in(fields, "next"),
          ))
        Ok(_) | Error(Nil) -> Error("the conversation had no entries")
      }
    _ -> Error("the conversation was not an object")
  }
}

/// The conversation after its newest page was read again. The page is the truth
/// about everything from its first entry on. What is held from before that stays,
/// if the page reaches back to it.
///
/// ## Examples
///
/// ```gleam
/// // project_conversation.refreshed(held, page)
/// ```
pub fn refreshed(held: Conversation, page: Conversation) -> Conversation {
  // A page that holds the start of the conversation leaves nothing above it, and
  // one with no line to go on from cannot be joined to anything.
  case page.earlier {
    None -> page
    Some(first) -> {
      let #(above, covered) =
        list.partition(held.entries, fn(each) { each.seq < first })

      // Holding an entry that the page covers, or none that it does not, shows
      // that nothing is missing between the two.
      case above, covered {
        [], _ | _, [] -> page
        _, [_, ..] ->
          Conversation(
            entries: list.append(above, page.entries),
            earlier: held.earlier,
          )
      }
    }
  }
}

/// The conversation after the page above it was read. `asked` is the line the
/// page was asked for as `before`. A page that is not the one just above what is
/// held came for a conversation that has since been read afresh, and is dropped.
///
/// ## Examples
///
/// ```gleam
/// // project_conversation.extended(held, 41, older)
/// ```
pub fn extended(
  held: Conversation,
  asked: Int,
  older: Conversation,
) -> Conversation {
  case held.earlier == Some(asked) {
    True ->
      Conversation(
        entries: list.append(older.entries, held.entries),
        earlier: older.earlier,
      )
    False -> held
  }
}

/// The conversation after the daemon accepted the owner's press on the entry at
/// line `seq`. The page that held it is not read again for one mark, and an
/// entry above the newest page would not be.
///
/// ## Examples
///
/// ```gleam
/// // project_conversation.reacted(held, 41, "👍", project_reactions.Add)
/// ```
pub fn reacted(
  held: Conversation,
  seq: Int,
  emoji: String,
  change: project_reactions.Change,
) -> Conversation {
  let entries =
    list.map(held.entries, fn(entry) {
      let after = fn(marks) { project_reactions.applied(marks, emoji, change) }

      // A ticket's line is the host's own, which nobody reacts to.
      case entry.seq == seq, entry {
        True, Post(marks:, ..) -> Post(..entry, marks: after(marks))
        True, Answer(marks:, ..) -> Answer(..entry, marks: after(marks))
        True, Message(marks:, ..) -> Message(..entry, marks: after(marks))
        True, Ticket(..) | False, _ -> entry
      }
    })

  Conversation(..held, entries:)
}

/// What became of a post, in words, or nothing when the answer below it says so.
///
/// ## Examples
///
/// ```gleam
/// assert project_conversation.outcome_words(
///     project_conversation.Ticketed,
///     Some("t-r-5"),
///   )
///   == Some("work on t-r-5")
/// ```
pub fn outcome_words(
  outcome: Outcome,
  ticket: Option(String),
) -> Option(String) {
  let named = option.unwrap(ticket, "a ticket")

  // An answered post has its answer in the conversation.
  case outcome {
    Waiting -> Some("waiting for the router")
    Answered -> None
    Ticketed -> Some("work on " <> named)
    Stopped -> Some("stopped " <> named)
    Ignored -> Some("the router found nothing to do")
    Asked -> Some("the router asked you about this")
    Unrouted -> Some("the router could not decide what to do with this")
    UnknownOutcome(word) -> Some(word)
  }
}

/// What happened to a ticket, in words.
///
/// ## Examples
///
/// ```gleam
/// assert project_conversation.change_words(
///     project_conversation.NeedsPerson,
///     project_board.PersonReview,
///   )
///   == "needs you: review"
/// ```
pub fn change_words(change: Change, stage: project_board.Stage) -> String {
  let word = project_board.stage_word(stage)

  // The stage's own word says why a person is needed, or how a ticket ended.
  case change {
    NeedsPerson -> "needs you: " <> word
    Ended -> word
    UnknownChange(other) -> other <> ": " <> word
  }
}

// --- rows --------------------------------------------------------------------

/// One entry. Each needs its line, which is its place in the conversation.
fn entry_row(value: JsonValue) -> Result(Entry, Nil) {
  // An entry that is not an object has no line.
  case value {
    json.Object(fields) -> {
      use seq <- result.try(option.to_result(int_in(fields, "seq"), Nil))

      // The kind says which of the other members there are.
      case text_in(fields, "kind") {
        Some("post") -> Ok(post_row(fields, seq))
        Some("answer") ->
          Ok(Answer(
            seq:,
            at_ms: int_in(fields, "at_ms"),
            trigger: line_in(fields, "trigger"),
            text: prose_in(fields, "text"),
            extent: extent_in(fields),
            marks: project_reactions.decode(fields),
          ))
        Some("message") -> Ok(message_row(fields, seq))
        Some("ticket") -> Ok(ticket_row(fields, seq))
        Some(_) | None -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

/// The owner's message, with what became of it.
fn post_row(fields: List(#(String, JsonValue)), seq: Int) -> Entry {
  Post(
    seq:,
    at_ms: int_in(fields, "at_ms"),
    trigger: line_in(fields, "trigger"),
    text: prose_in(fields, "text"),
    extent: extent_in(fields),
    outcome: outcome_of(line_in(fields, "outcome")),
    ticket: text_in(fields, "ticket") |> option.map(text_hygiene.single_line),
    marks: project_reactions.decode(fields),
  )
}

/// A message of the router's own. A question is open only while the daemon says
/// so, and an option that is not text is left out.
fn message_row(fields: List(#(String, JsonValue)), seq: Int) -> Entry {
  // An older daemon sends no options, which reads as none.
  let options = case list.key_find(fields, "options") {
    Ok(json.Array(found)) ->
      list.filter_map(found, fn(each) {
        case each {
          json.String(text) -> Ok(text_hygiene.single_line(text))
          _ -> Error(Nil)
        }
      })
    Ok(_) | Error(Nil) -> []
  }

  Message(
    seq:,
    at_ms: int_in(fields, "at_ms"),
    text: prose_in(fields, "text"),
    extent: extent_in(fields),
    want: case list.key_find(fields, "asks"), list.key_find(fields, "open") {
      Ok(json.Bool(True)), Ok(json.Bool(True)) -> AnAnswer
      Ok(json.Bool(True)), _ -> NoLonger
      _, _ -> Nothing
    },
    options:,
    recommended: int_in(fields, "recommended"),
    about: text_in(fields, "title") |> option.map(text_hygiene.single_line),
    marks: project_reactions.decode(fields),
  )
}

/// A change of a ticket. A word this client does not know is kept, so that a newer
/// daemon's change is still shown.
fn ticket_row(fields: List(#(String, JsonValue)), seq: Int) -> Entry {
  Ticket(
    seq:,
    at_ms: int_in(fields, "at_ms"),
    ticket: line_in(fields, "ticket"),
    title: line_in(fields, "title"),
    change: case line_in(fields, "change") {
      "needs_person" -> NeedsPerson
      "ended" -> Ended
      word -> UnknownChange(word)
    },
    stage: project_board.parse_stage(line_in(fields, "stage")),
  )
}

/// The daemon's word for what became of a post.
fn outcome_of(word: String) -> Outcome {
  case word {
    "waiting" -> Waiting
    "answered" -> Answered
    "ticket" -> Ticketed
    "stopped" -> Stopped
    "ignored" -> Ignored
    "asked" -> Asked
    "unrouted" -> Unrouted
    other -> UnknownOutcome(other)
  }
}

fn extent_in(fields: List(#(String, JsonValue))) -> Extent {
  case list.key_find(fields, "truncated") {
    Ok(json.Bool(True)) -> Cut
    Ok(_) | Error(Nil) -> Whole
  }
}

/// A text of any number of lines, made safe to draw.
fn prose_in(fields: List(#(String, JsonValue)), key: String) -> String {
  option.unwrap(text_in(fields, key), "")
  |> text_hygiene.multiline
  |> string.trim_end
}

/// A text of one line, made safe to draw.
fn line_in(fields: List(#(String, JsonValue)), key: String) -> String {
  option.unwrap(text_in(fields, key), "") |> text_hygiene.single_line
}

fn text_in(fields: List(#(String, JsonValue)), key: String) -> Option(String) {
  case list.key_find(fields, key) {
    Ok(json.String(text)) -> Some(text)
    Ok(_) | Error(Nil) -> None
  }
}

fn int_in(fields: List(#(String, JsonValue)), key: String) -> Option(Int) {
  case list.key_find(fields, key) {
    Ok(json.Int(number)) -> Some(number)
    Ok(_) | Error(Nil) -> None
  }
}

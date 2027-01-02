//// What a project's router keeps in mind, and the settings it has proposed, as
//// the board lists them (protocol-change/147).
////
//// A note rests on a post of the owner's, and the board carries both texts, so a
//// client can show what the router made of what was said. A proposal waits for the
//// owner and carries the present value beside the new one. Both are the router's
//// words, and the router has read what strangers wrote, so every text here is
//// cleaned where it is read and drawn as plain text.
////
//// ## Flow
////
//// `proposals`, `notes` and `reminders` read the board and `lookups` a reply of its own; `change_words` and `summary` say what
//// waits; `ruling_word` is the owner's answer and `ruled_words` what became of it.

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import session_view/text_hygiene

/// A setting the router proposed.
pub type Proposal {
  Proposal(
    /// What `projects.settle_proposal` takes to name it.
    id: String,
    /// The setting's name.
    setting: String,
    /// The proposed value, whole. It can be a command, so it is never cut.
    value: String,
    /// The value now, or empty when there is none.
    now: String,
    /// The router's reason.
    reason: String,
  )
}

/// Something the router keeps in mind.
pub type Note {
  Note(
    /// What `projects.drop_note` takes to name it.
    id: String,
    /// The router's words.
    text: String,
    /// What was written that it rests on.
    said: String,
    /// Who wrote that, when it was not the owner. A daemon from before such
    /// notes sends only the owner's.
    from: Option(String),
  )
}

/// The proposals of a board, oldest first. A daemon from before them sends none.
/// One with no value or setting is left out, because approving it would be
/// approving something the owner can't see.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.proposals(json.Object([])) == []
/// ```
pub fn proposals(board: JsonValue) -> List(Proposal) {
  use row <- list.filter_map(rows(board, "proposals"))
  use id <- result.try(text(row, "id"))
  use setting <- result.try(text(row, "setting"))
  use value <- result.map(text(row, "value"))
  Proposal(
    id:,
    setting: text_hygiene.single_line(setting),
    value: text_hygiene.multiline(value),
    now: text_hygiene.multiline(result.unwrap(text(row, "now"), "")),
    reason: text_hygiene.multiline(result.unwrap(text(row, "reason"), "")),
  )
}

/// The notes of a board, oldest first.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.notes(json.Object([])) == []
/// ```
pub fn notes(board: JsonValue) -> List(Note) {
  use row <- list.filter_map(rows(board, "notes"))
  use id <- result.try(text(row, "id"))
  use kept <- result.map(text(row, "text"))
  let from =
    text(row, "from")
    |> option.from_result
    |> option.map(text_hygiene.single_line)

  // The two kinds of words come under two keys.
  let said = case from {
    None -> text(row, "owner_said")
    Some(_) -> text(row, "they_said")
  }

  Note(
    id:,
    text: text_hygiene.multiline(kept),
    said: text_hygiene.multiline(result.unwrap(said, "")),
    from:,
  )
}

/// Something the router is woken for.
pub type Reminder {
  Reminder(
    /// What `projects.drop_reminder` takes to name it.
    id: String,
    /// What the router is to look at.
    text: String,
    /// When it comes and who set it, in words.
    when: String,
  )
}

/// The reminders of a board or of a `projects.reminders` reply, oldest first.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.reminders(json.Object([])) == []
/// ```
pub fn reminders(body: JsonValue) -> List(Reminder) {
  use row <- list.filter_map(rows(body, "reminders"))
  use id <- result.try(text(row, "id"))
  use words <- result.try(text(row, "text"))
  use minutes <- result.map(number(row, "in_minutes"))

  // A repeat is given in milliseconds, and hours are what a person sets.
  let repeat = case number(row, "every_ms") {
    Ok(gap) -> ", then every " <> spelled(gap / 60_000)
    Error(Nil) -> ""
  }

  // A daemon from before the owner could set one names no setter.
  let setter = case text(row, "by") {
    Ok("owner") -> ", set by you"
    Ok(_) | Error(Nil) -> ", set by the router"
  }

  Reminder(
    id:,
    text: text_hygiene.multiline(words),
    when: "in " <> spelled(minutes) <> repeat <> setter,
  )
}

/// A tool of an MCP server that the router looks things up with.
pub type Lookup {
  Lookup(
    /// The name the router calls it by, which `projects.accept_lookup` takes.
    tool: String,
    /// Whether the router has it.
    standing: LookupStanding,
    /// What its server said when it was accepted, or empty where the list does not
    /// carry it.
    text: String,
    /// The digest and the text of what the server says now, where that waits for the
    /// owner and the reply carries it.
    offered: Option(#(String, String)),
  )
}

/// Whether the router has a lookup tool.
pub type LookupStanding {
  /// It has the tool in the form the owner knows.
  InUse

  /// The server changed the tool, and the router goes without until the owner
  /// accepts it.
  Changed
}

/// The tools of a `projects.lookups` reply. A standing this build does not know
/// reads as changed, which is the one that asks the owner to look.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.lookups(json.Object([])) == []
/// ```
pub fn lookups(body: JsonValue) -> List(Lookup) {
  use row <- list.filter_map(rows(body, "lookups"))
  use tool <- result.map(text(row, "tool"))

  // Anything but the one word is for the owner to look at.
  let standing = case text(row, "standing") {
    Ok("in_use") -> InUse
    Ok(_) | Error(Nil) -> Changed
  }

  // Only the reply about one tool carries what its server says now.
  let offered = {
    use found <- result.try(member(row, "offered"))
    use digest <- result.try(text(found, "digest"))
    use words <- result.map(text(found, "text"))
    #(digest, text_hygiene.multiline(words))
  }

  Lookup(
    tool:,
    standing:,
    text: text_hygiene.multiline(result.unwrap(text(row, "text"), "")),
    offered: option.from_result(offered),
  )
}

/// A length of time in the largest unit that fits it, rounded down.
fn spelled(minutes: Int) -> String {
  // A unit begins at two, so that rounding down never halves the time.
  let #(count, unit) = case minutes {
    _ if minutes >= 2880 -> #(minutes / 1440, "day")
    _ if minutes >= 120 -> #(minutes / 60, "hour")
    _ -> #(minutes, "minute")
  }

  // Only one of a unit is written without the plural.
  case count {
    1 -> "1 " <> unit
    _ -> int.to_string(count) <> " " <> unit <> "s"
  }
}

/// What approving a proposal does, in words.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.change_words(project_notebook.Proposal("s-1", "check", "make test", "", ""))
///   == "Set check, which has no value now"
/// ```
pub fn change_words(proposal: Proposal) -> String {
  case proposal.now {
    "" -> "Set " <> proposal.setting <> ", which has no value now"
    _ -> "Change " <> proposal.setting
  }
}

/// How many proposals wait, in words, or `Error` when none does.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.summary([]) == Error(Nil)
/// ```
pub fn summary(waiting: List(Proposal)) -> Result(String, Nil) {
  case waiting {
    [] -> Error(Nil)
    [_] -> Ok("1 proposed setting waits for you")
    _ ->
      Ok(
        int.to_string(list.length(waiting)) <> " proposed settings wait for you",
      )
  }
}

/// The owner's word on a proposal.
pub type Ruling {
  /// Put the value in force.
  Approve

  /// Leave the setting as it is.
  Decline
}

/// The word `projects.settle_proposal` takes for a ruling.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.ruling_word(project_notebook.Approve) == "approve"
/// ```
pub fn ruling_word(ruling: Ruling) -> String {
  case ruling {
    Approve -> "approve"
    Decline -> "decline"
  }
}

/// What a client says once the daemon took a ruling.
///
/// ## Examples
///
/// ```gleam
/// assert project_notebook.ruled_words(project_notebook.Decline)
///   == "The setting stays as it is."
/// ```
pub fn ruled_words(ruling: Ruling) -> String {
  case ruling {
    Approve -> "The setting is changed."
    Decline -> "The setting stays as it is."
  }
}

fn rows(board: JsonValue, name: String) -> List(JsonValue) {
  case member(board, name) {
    Ok(json.Array(found)) -> found
    Ok(_) | Error(Nil) -> []
  }
}

fn text(row: JsonValue, name: String) -> Result(String, Nil) {
  case member(row, name) {
    Ok(json.String(value:)) -> Ok(value)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

fn number(row: JsonValue, name: String) -> Result(Int, Nil) {
  case member(row, name) {
    Ok(json.Int(value:)) -> Ok(value)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

fn member(value: JsonValue, name: String) -> Result(JsonValue, Nil) {
  case value {
    json.Object(fields:) -> list.key_find(fields, name)
    _ -> Error(Nil)
  }
}

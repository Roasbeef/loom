//// A project as a place to work: its name, description, instructions and
//// sessions, decoded totally from the record that `projects.get` answers
//// (protocol-change/138).
////
//// The board (`session_view/project_board`) is about a project's tickets. This
//// module is about the rest of it, which a person writes and a client edits.
//// Two of its rules follow from the editing.
////
//// - The four texts are kept as the daemon sent them and are not made safe to
////   draw when they are decoded, because an editor that started from a cleaned
////   copy would write the cleaning back. A host passes them through
////   `text_hygiene` where it draws them.
//// - A write names the `revision` it read, and the daemon refuses one that is
////   not in force. A record with no revision can't be edited, so it does not
////   decode.
////
//// The routing note is newer than the rest (protocol-change/139). A daemon that
//// does not send it does not take it either, so `editable` leaves it out.
////
//// ## Flow
////
//// `decode` → `editable` → `text_of` → `acceptable` → `refusal_words`

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A text of a project that its owner can change.
pub type Field {
  /// What the project is called.
  Name

  /// What it is about, for people.
  Description

  /// Guidance that every session of the project starts with.
  Instructions

  /// What belongs in the project, which decides where a message goes.
  RoutingNote
}

/// Whether a project is in use.
pub type Standing {
  /// It takes posts and sessions.
  Active

  /// It was put away, and can be restored.
  Archived
}

/// Where a project's messages are judged, which is where its routing note goes.
pub type DecisionService {
  /// The router decides alone.
  RouterOnly

  /// Jev's service is asked first, so the note leaves the machine.
  Hosted

  /// A service on the daemon's own machine is asked first.
  Local

  /// A word this client does not know.
  UnknownService(
    /// The daemon's word.
    word: String,
  )
}

/// A session that a person put in the project.
pub type Member {
  Member(
    /// The session's id.
    session: String,
    /// When it was added, in Unix milliseconds, when the daemon said.
    added_ms: Option(Int),
  )
}

/// A project's record.
pub type Place {
  Place(
    /// The project's id.
    id: String,
    /// The name, as the daemon holds it.
    name: String,
    /// The description, empty when there is none.
    description: String,
    /// The instructions, empty when there are none.
    instructions: String,
    /// The routing note, or none from a daemon that has no such thing.
    routing_note: Option(String),
    /// Where the routing note goes.
    decision_service: DecisionService,
    /// What a write of any of the texts has to name.
    revision: Int,
    /// Whether the project is in use.
    standing: Standing,
    /// The project's folder.
    workspace: String,
    /// The newest members, newest first.
    members: List(Member),
    /// How many members there are, which can be more than `members` holds.
    member_count: Int,
  )
}

/// Decodes a project's record: the reply to `projects.get`, `projects.update`,
/// `projects.archive` and `projects.restore`.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.decode(json.Null)
///   == Error("the project was not an object")
/// ```
pub fn decode(value: JsonValue) -> Result(Place, String) {
  case value {
    json.Object(fields) -> place_of(fields)
    _ -> Error("the project was not an object")
  }
}

/// The record's fields. Without an id, a name or a revision there is nothing a
/// person could change, and every other field has a meaning when it is absent.
fn place_of(fields: List(#(String, JsonValue))) -> Result(Place, String) {
  use id <- result.try(needed(text_in(fields, "id"), "id"))
  use name <- result.try(needed(text_in(fields, "name"), "name"))
  use revision <- result.map(needed(int_in(fields, "revision"), "revision"))
  let members = members_in(fields)

  Place(
    id:,
    name:,
    description: option.unwrap(text_in(fields, "description"), ""),
    instructions: option.unwrap(text_in(fields, "instructions"), ""),
    routing_note: text_in(fields, "routing_note"),
    decision_service: service_in(fields),
    revision:,
    standing: case text_in(fields, "state") {
      Some("archived") -> Archived
      Some(_) | None -> Active
    },
    workspace: option.unwrap(text_in(fields, "workspace"), ""),
    members:,
    member_count: option.lazy_unwrap(int_in(fields, "session_count"), fn() {
      list.length(members)
    }),
  )
}

/// The texts a person can change, in the order a host lists them.
///
/// ## Examples
///
/// ```gleam
/// // project_place.editable(place)
/// // -> [Name, Description, Instructions]
/// ```
pub fn editable(place: Place) -> List(Field) {
  case place.routing_note {
    Some(_) -> [Name, Description, Instructions, RoutingNote]
    None -> [Name, Description, Instructions]
  }
}

/// What a field holds.
///
/// ## Examples
///
/// ```gleam
/// // project_place.text_of(place, project_place.Name)
/// ```
pub fn text_of(place: Place, field: Field) -> String {
  case field {
    Name -> place.name
    Description -> place.description
    Instructions -> place.instructions
    RoutingNote -> option.unwrap(place.routing_note, "")
  }
}

/// The member of `projects.update` that carries a field.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.key(project_place.RoutingNote) == "routing_note"
/// ```
pub fn key(field: Field) -> String {
  case field {
    Name -> "name"
    Description -> "description"
    Instructions -> "instructions"
    RoutingNote -> "routing_note"
  }
}

/// The word a host has for a field.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.label(project_place.RoutingNote) == "Routing note"
/// ```
pub fn label(field: Field) -> String {
  case field {
    Name -> "Name"
    Description -> "Description"
    Instructions -> "Instructions"
    RoutingNote -> "Routing note"
  }
}

/// Who reads a field, which a person should know before writing it.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.reader_words(
///     project_place.Instructions,
///     project_place.RouterOnly,
///   )
///   == "Every session that starts in this project from now on reads this."
/// ```
pub fn reader_words(field: Field, service: DecisionService) -> String {
  case field, service {
    Name, _ -> "What the project is called."
    Description, _ -> "What the project is about, for you and for its router."
    Instructions, _ ->
      "Every session that starts in this project from now on reads this."
    RoutingNote, RouterOnly ->
      "What belongs in this project. Only its router reads this."
    RoutingNote, Hosted ->
      "What belongs in this project. This is sent to Jev with each message."
    RoutingNote, Local ->
      "What belongs in this project. The router and the decision service on "
      <> "the daemon's machine read this."
    RoutingNote, UnknownService(_) ->
      "What belongs in this project. The router and a decision service read "
      <> "this."
  }
}

/// The most bytes the daemon takes in a field.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.limit(project_place.Name) == 256
/// ```
pub fn limit(field: Field) -> Int {
  case field {
    Name -> 256
    Description -> 2048
    Instructions -> 16_384
    RoutingNote -> 500
  }
}

/// Whether the daemon would take a text for a field, or why it would not. It is
/// asked before a write so that a person hears of a long text in words that say
/// how long it is.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.acceptable(project_place.Name, "  ")
///   == Error("A project needs a name.")
/// assert project_place.acceptable(project_place.Description, "") == Ok(Nil)
/// ```
pub fn acceptable(field: Field, text: String) -> Result(Nil, String) {
  let size = string.byte_size(text)

  // Only the name must say something. An empty text clears any other field.
  case field, string.trim(text), size > limit(field) {
    Name, "", _ -> Error("A project needs a name.")
    _, _, True ->
      Error(
        label(field)
        <> " can be at most "
        <> int.to_string(limit(field))
        <> " bytes, and this is "
        <> int.to_string(size)
        <> ".",
      )
    _, _, False -> Ok(Nil)
  }
}

/// A refusal of a change to a project, for a person. The daemon's sentence says
/// why, so it is kept wherever there is one, and only a code that carries no
/// sentence of its own is put into words here.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.refusal_words("not_found", "not found")
///   == "The daemon does not know that project or session."
/// ```
pub fn refusal_words(code: String, message: String) -> String {
  case code, message {
    "conflict", _ -> "The project was changed somewhere else since you read it."
    "not_found", _ -> "The daemon does not know that project or session."
    "forbidden", _ -> "Only the owner can change a project."
    "unavailable", "unavailable" | "unavailable", "" ->
      "The daemon could not do that just now. Try again."
    _, "" -> "The daemon refused that (" <> code <> ")."
    _, words -> words
  }
}

// --- fields ------------------------------------------------------------------

fn needed(found: Option(value), key: String) -> Result(value, String) {
  option.to_result(found, "the project had no " <> key)
}

/// The members, leaving out a row that names no session.
fn members_in(fields: List(#(String, JsonValue))) -> List(Member) {
  case list.key_find(fields, "sessions") {
    Ok(json.Array(rows)) -> list.filter_map(rows, member_row)
    Ok(_) | Error(Nil) -> []
  }
}

/// One member, which is nothing without the session's id.
fn member_row(value: JsonValue) -> Result(Member, Nil) {
  case value {
    json.Object(fields) ->
      text_in(fields, "session")
      |> option.to_result(Nil)
      |> result.map(Member(_, int_in(fields, "added_ms")))
    _ -> Error(Nil)
  }
}

/// `null` and an absent member both mean that no service is asked. The second is
/// a daemon from before there was one.
fn service_in(fields: List(#(String, JsonValue))) -> DecisionService {
  case text_in(fields, "decision_service") {
    None -> RouterOnly
    Some("hosted") -> Hosted
    Some("local") -> Local
    Some(word) -> UnknownService(word)
  }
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

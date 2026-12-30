//// What a project's page holds of the project besides its board: what the owner
//// and the router have said to each other, the project's own record (name and
//// instructions) and its shared files (protocol-change/106, 138, 139 and 151).
////
//// The daemon serves all of these as the JSON the `projects.*` control commands
//// reply, and this module decodes each totally. It is pure: the home owns the
//// reads and their effects, and `view/project_chat` and `view/project_context`
//// draw what is here. A body that does not decode changes nothing, so a bad
//// read never blanks what the page already showed.
////
//// Every text is external. The conversation's words come from the router, which
//// has read what strangers wrote, and a file is a thread's words as often as the
//// owner's. A view draws them as text or as the closed Markdown tree, never as
//// an attribute or a URL.
////
//// ## Flow
////
//// `empty` → `talk_heard` / `record_heard` / `files_heard` / `file_heard`
////
//// 1. `empty` starts a page's holdings, before anything was read.
//// 2. Each `*_heard` takes one read, and leaves the holdings alone when the read
////    failed or did not decode.
//// 3. `due` says whether the board moved since the conversation was last read.

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/project_conversation as talk
import session_view/text_hygiene
import web_view/projects

/// The project's own record, as far as the page draws it.
pub type Record {
  Record(
    /// The name the owner gave it, or empty when it has none.
    name: String,
    /// The instructions every thread of the project is given.
    instructions: String,
    /// The revision a change must echo.
    revision: Int,
  )
}

/// One shared file as the list shows it.
pub type File {
  File(
    /// The file's name, a relative path.
    name: String,
    /// Whether the owner pinned it.
    pin: projects.Pinning,
    /// The size of the current version, in bytes.
    size: Int,
    /// When it was saved, in Unix milliseconds, when the daemon said.
    saved_ms: Option(Int),
    /// Who saved it, in words: "you", "a worker", "the router" or "a member".
    saved_by: String,
    /// The current version's number, which a read of its bytes names, or zero
    /// when the daemon sent none.
    version: Int,
    /// Whether a thread or the router made it, and not the owner.
    origin: Origin,
    /// The ticket of the thread that saved it.
    ticket: Option(String),
  )
}

/// Who a file came from, as far as the page treats it differently.
pub type Origin {
  /// The owner added it.
  ByOwner

  /// A thread, the router or a member saved it.
  ByProject
}

/// The first page of the shared files.
pub type Files {
  Files(
    /// The files, by name.
    files: List(File),
    /// Whether the daemon holds more than the page shows.
    rest: Rest,
    /// How many files the project keeps.
    count: Int,
  )
}

/// Whether a list is all there.
pub type Rest {
  /// Every file is listed.
  AllListed

  /// The daemon has more than one page of files.
  MoreThanShown
}

/// The file the page has open.
pub type Opened {
  /// Asked for, and not yet answered.
  Reading(
    /// The file's name.
    name: String,
  )

  /// Read.
  Read(
    /// The file's name.
    name: String,
    /// The daemon's answer.
    content: projects.FileRead,
  )
}

/// What the page holds of the project besides its board.
pub type Holdings {
  Holdings(
    /// The conversation, or none before the first read answered.
    conversation: Option(talk.Conversation),
    /// The ledger revision the newest conversation read was asked at, so a
    /// board that has not moved asks nothing again.
    asked_at: Option(Int),
    /// The record, or none before it was read.
    record: Option(Record),
    /// The files, or none before they were read.
    files: Option(Files),
    /// The file the page has open.
    file: Option(Opened),
  )
}

/// Holdings with nothing read.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.empty().conversation == None
/// ```
pub fn empty() -> Holdings {
  Holdings(
    conversation: None,
    asked_at: None,
    record: None,
    files: None,
    file: None,
  )
}

/// Whether the board's revision differs from the one the conversation was last
/// asked at.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.due(project_place.empty(), 3) == project_place.Stale
/// ```
pub fn due(held: Holdings, revision: Int) -> Freshness {
  case held.asked_at == Some(revision) {
    True -> Fresh
    False -> Stale
  }
}

/// Whether what the page holds is behind the board.
pub type Freshness {
  /// The board has not moved since the last read.
  Fresh

  /// The board moved, or nothing was read yet.
  Stale
}

/// A read of the newest page, or of the page above the one held when `asked` is
/// the line it was asked for.
///
/// ## Examples
///
/// ```gleam
/// let held = project_place.empty()
/// assert project_place.talk_heard(held, None, projects.ConversationUnread)
///   == held
/// ```
pub fn talk_heard(
  held: Holdings,
  asked: Option(Int),
  read: projects.ConversationRead,
) -> Holdings {
  // Only a body that decodes replaces anything.
  let page = case read {
    projects.ConversationHeard(body:) -> talk.decode(body) |> option.from_result
    projects.ConversationUnread -> None
  }

  // An earlier page is prepended; a newest page replaces the held one.
  case page, held.conversation, asked {
    None, _, _ -> held
    Some(page), None, _ -> Holdings(..held, conversation: Some(page))
    Some(page), Some(current), None ->
      Holdings(..held, conversation: Some(talk.refreshed(current, page)))
    Some(page), Some(current), Some(line) ->
      Holdings(..held, conversation: Some(talk.extended(current, line, page)))
  }
}

/// A read of the project's record.
///
/// ## Examples
///
/// ```gleam
/// let held = project_place.empty()
/// assert project_place.record_heard(held, projects.RecordUnread) == held
/// ```
pub fn record_heard(held: Holdings, read: projects.RecordRead) -> Holdings {
  case read {
    projects.RecordHeard(body:) ->
      case record(body) {
        Ok(found) -> Holdings(..held, record: Some(found))
        Error(Nil) -> held
      }
    projects.RecordUnread -> held
  }
}

/// A read of the files.
///
/// ## Examples
///
/// ```gleam
/// let held = project_place.empty()
/// assert project_place.files_heard(held, projects.FilesUnread) == held
/// ```
pub fn files_heard(held: Holdings, read: projects.FilesRead) -> Holdings {
  case read {
    projects.FilesHeard(body:) ->
      case files(body) {
        Ok(found) -> Holdings(..held, files: Some(found))
        Error(Nil) -> held
      }
    projects.FilesUnread -> held
  }
}

/// A read of one file's contents. It is kept only when the page still has that
/// file open.
///
/// ## Examples
///
/// ```gleam
/// let held = project_place.empty()
/// assert project_place.file_heard(held, "a.md", projects.FileGone) == held
/// ```
pub fn file_heard(
  held: Holdings,
  name: String,
  content: projects.FileRead,
) -> Holdings {
  case held.file {
    Some(Reading(open)) | Some(Read(open, _)) if open == name ->
      Holdings(..held, file: Some(Read(name, content)))
    Some(Reading(_)) | Some(Read(..)) | None -> held
  }
}

/// The pinned files first and then the rest, each group in the daemon's order.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.pinned_first([]) == #([], [])
/// ```
pub fn pinned_first(files: List(File)) -> #(List(File), List(File)) {
  list.partition(files, fn(each) { each.pin == projects.Pinned })
}

/// A size in bytes, in words.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.size_words(2048) == "2 KB"
/// ```
pub fn size_words(bytes: Int) -> String {
  case bytes {
    _ if bytes < 1024 -> int.to_string(bytes) <> " B"
    _ if bytes < 1_048_576 -> int.to_string(bytes / 1024) <> " KB"
    _ -> int.to_string(bytes / 1_048_576) <> " MB"
  }
}

/// The `projects.get` body, decoded to the three members the page draws.
fn record(body: JsonValue) -> Result(Record, Nil) {
  // Anything that is not an object is no record.
  case body {
    json.Object(fields) -> {
      use revision <- result.try(int_member(fields, "revision"))
      use name <- result.try(text_member(fields, "name"))
      use instructions <- result.map(text_member(fields, "instructions"))

      Record(
        name: text_hygiene.single_line(name),
        instructions: text_hygiene.multiline(instructions),
        revision:,
      )
    }
    _ -> Error(Nil)
  }
}

/// The `projects.files` body. A file with no name is left out.
fn files(body: JsonValue) -> Result(Files, Nil) {
  // Anything that is not an object is no list.
  case body {
    json.Object(fields) -> {
      // The rows are required; a body without them is not a listing.
      use rows <- result.try(case list.key_find(fields, "files") {
        Ok(json.Array(rows)) -> Ok(rows)
        Ok(_) | Error(Nil) -> Error(Nil)
      })

      let found = list.filter_map(rows, file)

      Ok(
        Files(
          files: found,
          rest: case list.key_find(fields, "next") {
            Ok(json.String(_)) -> MoreThanShown
            Ok(_) | Error(Nil) -> AllListed
          },
          count: case list.key_find(fields, "usage") {
            Ok(json.Object(usage)) ->
              int_member(usage, "files")
              |> result.lazy_unwrap(fn() { list.length(found) })
            Ok(_) | Error(Nil) -> list.length(found)
          },
        ),
      )
    }
    _ -> Error(Nil)
  }
}

/// One row of the files list. The name is kept as the daemon sent it, because
/// it is what a pin, a removal or a read must name.
fn file(row: JsonValue) -> Result(File, Nil) {
  // A row is a file only if it names itself and its size.
  case row {
    json.Object(fields) -> {
      use name <- result.try(text_member(fields, "name"))
      use size <- result.map(int_member(fields, "size"))

      // The writer is a part, and a ticket only when a worker saved it.
      let by = case list.key_find(fields, "saved_by") {
        Ok(json.Object(by)) -> by
        Ok(_) | Error(Nil) -> []
      }

      let part = text_member(by, "part") |> result.unwrap("")

      File(
        name:,
        pin: case list.key_find(fields, "pinned") {
          Ok(json.Bool(True)) -> projects.Pinned
          Ok(_) | Error(Nil) -> projects.Unpinned
        },
        size:,
        saved_ms: int_member(fields, "saved_ms") |> option.from_result,
        saved_by: saver(part),
        version: int_member(fields, "version") |> result.unwrap(0),
        origin: case string.lowercase(part) {
          "owner" -> ByOwner
          _ -> ByProject
        },
        ticket: text_member(by, "ticket") |> option.from_result,
      )
    }
    _ -> Error(Nil)
  }
}

/// The words for who saved a file.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.saver("owner") == "you"
/// ```
pub fn saver(part: String) -> String {
  case string.lowercase(part) {
    "owner" -> "you"
    "router" -> "the router"
    "worker" -> "a worker"
    "member" -> "a member"
    _ -> "an unknown writer"
  }
}

/// A text member of a decoded object; absent or of another type is an error.
fn text_member(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(String, Nil) {
  case list.key_find(fields, key) {
    Ok(json.String(text)) -> Ok(text)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// A whole-number member of a decoded object, under the same rule.
fn int_member(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Int, Nil) {
  case list.key_find(fields, key) {
    Ok(json.Int(number)) -> Ok(number)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

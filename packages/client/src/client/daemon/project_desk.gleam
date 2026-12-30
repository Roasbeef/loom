//// A session's way to its project's shared files: the closures
//// `tools/project_files` takes, filled over the store (protocol-change/151).
////
//// A session may be put in a project, moved to another or taken out while it
//// runs, and it keeps the tools it was built with. So nothing here is decided when
//// the session is built. Every call asks what the session is to a project now, and
//// both which files it reaches and whose name a save carries follow from the
//// answer. A session that left its project is refused and reads nothing.
////
//// The router is refused a save here too, and not only by not being offered the
//// tool: a list of tools is what a session is shown, and this is what it may do.

import client/daemon/project_shelf.{type Shelf}
import client/project_standing.{type Standing}
import client/project_store
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import storage/catalogue
import storage/project_files
import tools/project_files as tools

/// The files on one page a session lists.
const page_files = 50

/// The seam for one session.
///
/// `standing` answers what the session is to a project at the moment it is asked.
///
/// ## Examples
///
/// ```gleam
/// // project_desk.seam(shelf, fn() { standing_of(registry, session) }, session)
/// ```
pub fn seam(
  shelf: Shelf,
  standing: fn() -> Result(Standing, String),
  session: String,
) -> tools.Files {
  tools.Files(
    list: fn(after) {
      use #(project, _part) <- result.try(place(standing))
      use page <- result.map(
        project_store.listing(shelf.store, project, after, page_files)
        |> in_words,
      )
      let entries = page.listing.entries

      // A full page may have more after it, so the last name is where to go on.
      let next = case list.drop(entries, page_files - 1), list.last(entries) {
        [_, ..], Ok(entry) -> Some(entry.version.name)
        _, _ -> None
      }

      tools.Listing(
        entries: list.map(entries, entry_of(shelf, session, _)),
        next:,
      )
    },
    read: fn(name, most) {
      use #(project, _part) <- result.try(place(standing))
      use version <- result.try(
        project_store.find(shelf.store, project, name) |> in_words,
      )
      use bytes <- result.map(
        project_store.read(shelf.store, project, version, most) |> in_words,
      )
      let entry = project_files.Entry(version:, pin: project_files.Unpinned)
      tools.Contents(entry: entry_of(shelf, session, entry), bytes:)
    },
    save: fn(name, bytes) {
      use #(project, part) <- result.try(place(standing))
      use author <- result.try(author_of(part, session))
      use Nil <- result.try(active(shelf, project))
      use saved <- result.map(
        project_store.put(shelf.store, project, name, author, bytes) |> in_words,
      )

      // What was replaced is named by its author, who may not be this session.
      case saved {
        project_files.Added(..) -> tools.Added
        project_files.Unchanged(..) -> tools.Unchanged
        project_files.Replaced(previous:, ..) ->
          tools.Replaced(reader_words(previous.author, session))
      }
    },
  )
}

/// The project the session belongs to now, with its part there.
fn place(
  standing: fn() -> Result(Standing, String),
) -> Result(#(String, Standing), String) {
  use part <- result.try(standing())

  // Only a standing in a project leads to files.
  case project_standing.project_of(part) {
    Some(project) -> Ok(#(project, part))
    None -> Error("this session is not in a project any more")
  }
}

/// Whose name a save by this session carries, or why it may not save.
fn author_of(
  part: Standing,
  session: String,
) -> Result(project_files.Author, String) {
  case part {
    project_standing.Worker(ticket:, ..) ->
      Ok(project_files.Worker(session:, ticket:))
    project_standing.Member(..) -> Ok(project_files.Member(session:))
    project_standing.Router(..) -> Error("a router saves no files")
    project_standing.Routine(..) -> Error("a routine saves no files")
    project_standing.Ordinary -> Error("this session is not in a project")
  }
}

/// An archived project is put away as it is, for its sessions as for its owner.
fn active(shelf: Shelf, project: String) -> Result(Nil, String) {
  case shelf.project(project) {
    Ok(catalogue.ProjectActive) -> Ok(Nil)
    Ok(catalogue.ProjectArchived) -> Error("the project is archived")
    Error(_) -> Error("the project can't be reached")
  }
}

/// A file as the reading session is shown it.
fn entry_of(
  shelf: Shelf,
  session: String,
  entry: project_files.Entry,
) -> tools.Entry {
  let version = entry.version

  // The pin crosses into the tool's own vocabulary.
  let pin = case entry.pin {
    project_files.Pinned -> tools.Pinned
    project_files.Unpinned -> tools.Unpinned
  }

  tools.Entry(
    name: version.name,
    size: version.size,
    author: reader_words(version.author, session),
    age: age(shelf.store.now_ms() - version.saved_ms),
    pin:,
  )
}

/// Who saved a file, to the session that reads it. Another thread is named by its
/// ticket, which is the name it has everywhere else in the project.
fn reader_words(author: project_files.Author, session: String) -> tools.Author {
  case author {
    project_files.Owner -> tools.Owner
    project_files.Router(..) -> tools.Another("the router")
    project_files.Worker(session: by, ..)
      | project_files.Member(session: by)
      if by == session
    -> tools.Yourself
    project_files.Worker(ticket:, ..) ->
      tools.Another("the thread on " <> ticket)
    project_files.Member(..) -> tools.Another("another session of the project")
  }
}

/// A length of time in its largest whole unit, as `5 minutes ago`.
///
/// ## Examples
///
/// ```gleam
/// assert project_desk.age(7_200_000) == "2 hours ago"
/// ```
@internal
pub fn age(ms: Int) -> String {
  let minutes = ms / 60_000

  // The largest unit that has passed whole is the one said.
  case minutes < 1, minutes < 60, minutes < 1440 {
    True, _, _ -> "just now"
    False, True, _ -> counted(minutes, "minute")
    False, False, True -> counted(minutes / 60, "hour")
    False, False, False -> counted(minutes / 1440, "day")
  }
}

fn counted(count: Int, unit: String) -> String {
  case count {
    1 -> "1 " <> unit <> " ago"
    _ -> int.to_string(count) <> " " <> unit <> "s ago"
  }
}

/// The store's refusals as words for a model.
fn in_words(outcome: Result(a, project_store.Refusal)) -> Result(a, String) {
  use refusal <- result.map_error(outcome)

  // The store's words for an unknown name are for the owner, so this has its own.
  case refusal {
    project_store.NotFound ->
      "no shared file has that name; `project_files` lists them"
    project_store.Refused(words:) | project_store.Failed(words:) -> words
  }
}

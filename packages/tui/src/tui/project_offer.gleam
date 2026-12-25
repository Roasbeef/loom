//// The offer to make a repository a project, asked once at launch.
////
//// `loom project init` is the only way the terminal makes a project, and a
//// person who does not know the command never finds projects. So a plain
//// `loom` in a repository that has none asks, before it draws anything,
//// whether to make one. Yes does exactly what `init` does. No is remembered
//// for that repository, so the question comes once. No repository becomes a
//// project without somebody typing yes.
////
//// The question is asked on the ordinary terminal, before raw mode and the
//// alternate screen, because `init` goes on to confirm the project's `check`
//// and `setup` as typed lines, and those questions already live there.
////
//// Launching comes first. Anything that stops the offer from being judged (a
//// daemon with no project table, a refused read, a directory that cannot be
//// resolved) means no question and an ordinary launch. Only a failure the
//// person caused by saying yes, or a no that could not be saved, is said.
////
//// ## Flow
////
//// `offer` → `candidate` → `has_project` → `put` → `answer_of` → `save`
////
//// 1. `candidate` finds the repository: the nearest directory at or above the
////    launch's that holds a `.git` directory. A linked worktree or a submodule
////    holds a `.git` file instead and is not offered, because its repository
////    is somewhere else. The home directory is not offered either: a person
////    who versions their dotfiles has not made a project of everything in it.
//// 2. The memory (`load`) is read next. It is a local file, so a repository
////    already declined costs the daemon nothing.
//// 3. `has_project` looks for a project of the repository, or of a directory
////    in it, among the active and then the archived ones. An archived project
////    is one somebody put away, which is an answer too.
//// 4. `put` asks, and asks again when the reply is neither yes nor no. An end
////    of input answers nothing and is not remembered.
////
//// ## What is stored
////
//// ```json
//// {"version":1,"declined":["<64 hex digits>"]}
//// ```
////
//// The file is `<state-dir>/tui/project-offers.json`, private to its owner. A
//// key is `layout_memory.workspace_key` of the repository's resolved path, so
//// the file names no path. It is separate from `layout.json` because that file
//// drops all but the last 64 workspaces, and a dropped no would be asked again.

import core/json.{type JsonValue}
import filepath
import gleam/bit_array
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import session_view/project_board
import session_view/text_hygiene
import simplifile
import tui/layout_memory
import tui/project_settings_cli.{type Ask, type Request}

/// The shape of the file this release writes and reads.
const version = 1

/// The most repositories the file keeps, most recently declined first.
const max_declined = 1024

/// The largest file `load` reads. A full file is under 70 kilobytes.
const max_bytes = 131_072

/// What one launch needs to make the offer.
pub type Setting {
  Setting(
    /// The directory the launch is for.
    directory: String,
    /// The person's home directory, or none when the environment names none.
    home: Option(String),
    /// The file declined repositories are kept in.
    memory: String,
    /// Sends one `projects.*` command to the daemon.
    request: Request,
    /// Asks the person one question.
    ask: Ask,
    /// Makes the project of a directory, as `loom project init` does, and
    /// answers the text it prints.
    create: fn(String) -> Result(String, String),
  )
}

/// How the offer ended.
pub type Outcome {
  /// Nothing was asked, or the person gave no answer. Nothing is printed.
  NotOffered

  /// The person said no, and it is remembered.
  Declined

  /// The person said no and it could not be saved, so the next launch asks.
  DeclinedUnsaved(
    /// Why the save failed.
    reason: String,
  )

  /// The project was made.
  Made(
    /// What `init` prints.
    text: String,
  )

  /// The person said yes and the project could not be set up.
  NotMade(
    /// The daemon's words.
    reason: String,
  )
}

/// A reply to the offer.
pub type Answer {
  /// Make the project.
  Yes

  /// Do not, and do not ask again for this repository.
  No

  /// Neither, so the question is put again.
  Unclear
}

/// Makes the offer when the launch's repository has no project and nobody has
/// declined one, and carries out the answer.
///
/// ## Examples
///
/// ```gleam
/// // project_offer.offer(setting) == project_offer.Declined
/// ```
pub fn offer(setting: Setting) -> Outcome {
  let found = {
    use root <- result.try(candidate(setting.directory, setting.home))
    let key = layout_memory.workspace_key(root)
    use <- bool.guard(
      list.contains(load(setting.memory), key),
      return: Error(Nil),
    )

    // A read that fails is not evidence that there is no project.
    case has_project(setting.request, root) {
      Ok(False) -> Ok(#(root, key))
      Ok(True) | Error(_) -> Error(Nil)
    }
  }

  // The answer is carried out here, so a yes and a no each happen once.
  case found {
    Error(Nil) -> NotOffered
    Ok(#(root, key)) ->
      case put(setting.ask, root) {
        None | Some(Unclear) -> NotOffered
        Some(Yes) -> made(setting.create(root))
        Some(No) -> declined(save(setting.memory, key))
      }
  }
}

fn made(created: Result(String, String)) -> Outcome {
  case created {
    Ok(text) -> Made(text)
    Error(reason) -> NotMade(reason)
  }
}

fn declined(saved: Result(Nil, String)) -> Outcome {
  case saved {
    Ok(Nil) -> Declined
    Error(reason) -> DeclinedUnsaved(reason)
  }
}

/// The repository a launch in `directory` could make a project of, by its
/// resolved path, which is how the daemon names a project's workspace.
///
/// ## Examples
///
/// ```gleam
/// // project_offer.candidate("/work/repo/src", None) == Ok("/work/repo")
/// ```
@internal
pub fn candidate(
  directory: String,
  home: Option(String),
) -> Result(String, Nil) {
  use resolved <- result.try(
    bootstrap.canonical_directory(directory) |> result.replace_error(Nil),
  )
  use root <- result.try(repository(resolved))

  // Home is resolved too, since it may be reached through a link.
  let home =
    option.map(home, fn(path) {
      bootstrap.canonical_directory(path) |> result.unwrap(path)
    })
  use <- bool.guard(home == Some(root), return: Error(Nil))
  Ok(root)
}

/// The nearest ancestor of an absolute path that holds `.git`, when that is a
/// directory. A `.git` file ends the search: this checkout is a worktree or a
/// submodule, and the repository above it is a different one.
fn repository(path: String) -> Result(String, Nil) {
  let marker = filepath.join(path, ".git")
  let parent = filepath.directory_name(path)

  // The root of the filesystem is its own parent, which ends the climb.
  case
    simplifile.is_directory(marker),
    simplifile.exists(marker, follow_links: False)
  {
    Ok(True), _ -> Ok(path)
    _, Ok(True) -> Error(Nil)
    _, _ if parent == path || parent == "" -> Error(Nil)
    _, _ -> repository(parent)
  }
}

/// Whether a project, active or archived, already covers the repository. A
/// list that cannot be read is an error, so it is never taken for an empty one.
fn has_project(request: Request, root: String) -> Result(Bool, String) {
  use active <- result.try(covered(request, root, []))
  use <- bool.guard(active, return: Ok(True))
  covered(request, root, [#("state", json.String("archived"))])
}

/// Whether one list holds a project of the repository or of a directory in it.
/// Somebody who made a project of one part of a repository knows the command
/// and chose the part.
fn covered(
  request: Request,
  root: String,
  fields: List(#(String, JsonValue)),
) -> Result(Bool, String) {
  use listed <- result.try(request("projects.list", fields))
  use workspaces <- result.map(
    project_board.workspaces(listed)
    |> result.replace_error("the project list was not understood"),
  )

  list.any(workspaces, fn(workspace) {
    workspace == root || string.starts_with(workspace, root <> "/")
  })
}

/// Puts the question until it gets a yes or a no. Nothing is answered when
/// there is no one to ask or the input ends.
fn put(ask: Ask, root: String) -> Option(Answer) {
  case ask(question(root)) {
    Error(_) -> None
    Ok(reply) ->
      case answer_of(reply) {
        Unclear -> put(ask, root)
        Yes -> Some(Yes)
        No -> Some(No)
      }
  }
}

/// The question, which says what a project is and that no is final. The path
/// is made safe to print, since a directory's name can hold anything.
///
/// ## Examples
///
/// ```gleam
/// // project_offer.question("/work/repo")
/// ```
@internal
pub fn question(root: String) -> String {
  "\nMake "
  <> text_hygiene.single_line(root)
  <> " a project?\n"
  <> "You post work to a project, and it opens tickets and runs a session on "
  <> "each.\nIf you say no, loom won't ask again here; `loom project init` "
  <> "makes one later.\n[y/N] "
}

/// Reads a reply. An empty line is the no the prompt shows as the default, so
/// a stray Enter never makes a project.
///
/// ## Examples
///
/// ```gleam
/// assert project_offer.answer_of("y\n") == project_offer.Yes
/// ```
@internal
pub fn answer_of(reply: String) -> Answer {
  case string.lowercase(string.trim(reply)) {
    "y" | "yes" -> Yes
    "" | "n" | "no" -> No
    _ -> Unclear
  }
}

/// What to print once the offer has ended, or none when the launch should go
/// straight on.
///
/// ## Examples
///
/// ```gleam
/// assert project_offer.report(project_offer.Declined) == option.None
/// ```
pub fn report(outcome: Outcome) -> Option(String) {
  case outcome {
    NotOffered | Declined -> None
    DeclinedUnsaved(reason) ->
      Some(
        "Your answer could not be saved, so loom will ask again next time: "
        <> reason,
      )
    Made(text) -> Some(text <> "\nType /project to open its board.")
    NotMade(reason) ->
      Some(
        "The project was not fully set up: "
        <> reason
        <> "\nRun `loom project init` here to try again.",
      )
  }
}

/// The file declined repositories are kept in, under a state directory.
///
/// ## Examples
///
/// ```gleam
/// assert project_offer.memory_path("/s") == "/s/tui/project-offers.json"
/// ```
pub fn memory_path(state_directory: String) -> String {
  state_directory
  |> filepath.join("tui")
  |> filepath.join("project-offers.json")
}

/// The keys of the declined repositories. A file that is missing, unreadable,
/// somebody else's, too large or not this shape holds none, so the worst a bad
/// file does is ask again.
///
/// ## Examples
///
/// ```gleam
/// assert project_offer.load("/no/such/file") == []
/// ```
@internal
pub fn load(path: String) -> List(String) {
  bootstrap.read_private_bounded(path, max_bytes)
  |> result.replace_error(Nil)
  |> result.try(bit_array.to_string)
  |> result.map(decode)
  |> result.unwrap([])
}

/// The keys in the file's text, none when it is another version or shape. A
/// key that is not text is dropped and its neighbours are kept.
fn decode(text: String) -> List(String) {
  case json.parse(text) {
    Ok(json.Object(fields)) ->
      case list.key_find(fields, "version"), list.key_find(fields, "declined") {
        Ok(json.Int(found)), Ok(json.Array(keys)) if found == version ->
          list.filter_map(keys, key_in)
        _, _ -> []
      }
    Ok(_) | Error(_) -> []
  }
}

fn key_in(value: JsonValue) -> Result(String, Nil) {
  case value {
    json.String(key) -> Ok(key)
    _ -> Error(Nil)
  }
}

/// Adds a repository to the file. The file is read again here, so a no given
/// in another terminal since the launch is kept, and it is replaced atomically.
///
/// ## Examples
///
/// ```gleam
/// // project_offer.save(path, key)
/// ```
@internal
pub fn save(path: String, key: String) -> Result(Nil, String) {
  use Nil <- result.try(
    bootstrap.ensure_private_directory(filepath.directory_name(path)),
  )
  let others = list.filter(load(path), fn(each) { each != key })
  let keys = list.take([key, ..others], max_declined)

  // Only digests are written, never the path they stand for.
  json.Object([
    #("version", json.Int(version)),
    #("declined", json.Array(list.map(keys, json.String))),
  ])
  |> json.to_string
  |> bootstrap.atomic_write_private(path, _)
}

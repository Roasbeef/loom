//// The repository a set of messages comes with, held in memory, and the two tools
//// that read it.
////
//// The router reads its project's code with `fs_read` and `grep`
//// (protocol-change/142), so a message about the code can only be tried when there
//// is code. A set carries a few short files. They are served from here and never
//// written to disk, so every trial of a set reads the same files at the same path,
//// and nothing the model asks for can reach this machine's own.
////
//// ## What is real
////
//// `fs_read` is the tool a router holds, over a file system that has only the set's
//// files. `grep` has the real tool's name, description and schema, and the same
//// form of answer. What it runs is a search of the lines held here, since ripgrep
//// needs the sandbox. The two helper tools are not offered, because a helper is a
//// session of the daemon's.
////
//// ## Flow
////
//// `tools_over` → `filesystem`, `search` → `wanted_files`, `matches_in`. A trial's
//// project host takes `names_in` to list a directory.

import client/project_standing
import core/json.{type JsonValue}
import eval/decisions.{type File}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/regexp
import gleam/result
import gleam/string
import tools/fs
import tools/grep
import tools/tool.{type Tool}

/// Where the router is told its repository is.
pub const workspace = "/home/dev/project"

/// The most matches an answer has when the call does not say.
const usual_results = 100

/// The two reading tools over a set's files.
///
/// ## Examples
///
/// ```gleam
/// // list.map(router_files.tools_over([]), fn(t) { t.name }) == ["fs_read", "grep"]
/// ```
pub fn tools_over(files: List(File)) -> List(Tool) {
  [
    fs.read_tool(),
    tool.Tool(..grep.tool(), run: fn(_, args) { search(files, args) }),
  ]
  |> project_standing.unsaid
}

/// A file system that holds the files under `workspace` and nothing else, and
/// takes no write.
///
/// ## Examples
///
/// ```gleam
/// // router_files.filesystem(files).read("/home/dev/project/README.md")
/// ```
pub fn filesystem(files: List(File)) -> tool.FileSystem {
  let at = fn(path) {
    list.find(files, fn(file) { workspace <> "/" <> file.path == path })
  }

  // A folder is whatever a file, or the workspace itself, lies under.
  let is_folder = fn(path) {
    // The root already ends in the slash that every other path needs.
    let under = case path {
      "/" -> "/"
      _ -> path <> "/"
    }

    path == workspace
    || string.starts_with(workspace, under)
    || list.any(files, fn(file) {
      string.starts_with(workspace <> "/" <> file.path, under)
    })
  }
  let read_only = fn(path) { Error(tool.FsPermissionDenied(path)) }

  tool.FileSystem(
    read: fn(path) {
      at(path)
      |> result.map(fn(file) { bit_array.from_string(file.text) })
      |> result.replace_error(tool.FsNotFound(path))
    },
    write: fn(path, _) { read_only(path) },
    create_directory_all: read_only,
    is_file: fn(path) { Ok(result.is_ok(at(path))) },
    read_link: fn(path) {
      case result.is_ok(at(path)) || is_folder(path) {
        True -> Ok(tool.NotALink)
        False -> Ok(tool.LinkMissing)
      }
    },
    rename: fn(path, _) { read_only(path) },
  )
}

/// The names in one directory of the files, as `project_read` of `files` has them:
/// whole paths, a directory's with a slash after it, and how many were left out,
/// which is none. An empty `directory` is the repository's own.
///
/// ## Examples
///
/// ```gleam
/// assert router_files.names_in([File("src/a.py", "")], "") == Ok(#(["src/"], 0))
/// ```
pub fn names_in(
  files: List(File),
  directory: String,
) -> Result(#(List(String), Int), String) {
  // The slash keeps `rep` from listing `reports/`.
  let prefix = case relative(directory) {
    "" -> ""
    place -> place <> "/"
  }

  // What is deeper than one level shows as the directory it is in.
  let names =
    list.filter(files, fn(file) { string.starts_with(file.path, prefix) })
    |> list.map(fn(file) {
      let rest = string.drop_start(file.path, string.length(prefix))

      // A path with a slash left is in a directory below this one.
      case string.split_once(rest, "/") {
        Ok(#(folder, _)) -> prefix <> folder <> "/"
        Error(Nil) -> file.path
      }
    })
    |> list.unique
    |> list.sort(string.compare)

  // The real one knows an empty repository from a directory that is not there.
  case names {
    [] if prefix != "" -> Error("there is no directory " <> directory)
    _ -> Ok(#(names, 0))
  }
}

/// Runs one `grep` call over the files and answers in the tool's own form.
fn search(files: List(File), args: JsonValue) -> tool.ToolOutcome {
  use pattern <- tool.with_arg(tool.required_string(args, "pattern"))
  use path <- tool.with_arg(tool.optional_string(args, "path"))
  use globs <- tool.with_arg(tool.optional_string_list(args, "globs"))
  use limit <- tool.with_arg(tool.optional_int(args, "max_results"))
  let limit = option.unwrap(limit, usual_results)

  use expression <- tool.or_outcome(regexp.from_string(pattern), fn(error) {
    tool.failure("ripgrep failed with exit code 2: " <> error.error)
  })
  let found =
    wanted_files(files, path, option.unwrap(globs, []))
    |> list.flat_map(matches_in(_, expression))
  let shown = list.take(found, limit)

  // The real tool says when it left matches out, which tells the model to narrow
  // its search.
  case shown, list.drop(found, limit) {
    [], _ -> tool.success("no matches")
    _, [] -> tool.success(string.join(shown, "\n"))
    _, [_, ..] ->
      tool.success(
        string.join(shown, "\n") <> "\n[match list capped at max_results]",
      )
  }
}

/// The files under the asked path that one of the globs names, all of them when
/// there is no glob.
fn wanted_files(
  files: List(File),
  path: Option(String),
  globs: List(String),
) -> List(File) {
  // No path, or the workspace itself, is every file.
  let root = case path {
    None -> ""
    Some(path) -> relative(path)
  }

  list.filter(files, fn(file) {
    let inside =
      root == ""
      || file.path == root
      || string.starts_with(file.path, root <> "/")
    inside && { globs == [] || list.any(globs, names(_, file.path)) }
  })
}

/// A path as the files are kept, with the workspace and a leading `./` taken off.
fn relative(path: String) -> String {
  // The prompt names the workspace, so a call may give the whole path.
  let path = case string.split_once(path, workspace) {
    Ok(#("", rest)) -> rest
    Ok(_) | Error(Nil) -> path
  }

  string.split(path, "/")
  |> list.filter(fn(part) { part != "" && part != "." })
  |> string.join("/")
}

/// Whether a glob names a file, by its whole path or, as ripgrep has it, by the
/// file's own name when the glob has no slash.
fn names(glob: String, path: String) -> Bool {
  let pattern =
    string.replace(glob, ".", "\\.")
    |> string.replace("**/", "\u{1}")
    |> string.replace("*", "[^/]*")
    |> string.replace("\u{1}", "(.*/)?")

  // Without a slash a glob is about the name and not the folder.
  let subject = case string.contains(glob, "/") {
    True -> path
    False -> list.last(string.split(path, "/")) |> result.unwrap(path)
  }

  // A glob this small translation can't read names nothing.
  case regexp.from_string("^" <> pattern <> "$") {
    Ok(expression) -> regexp.check(expression, subject)
    Error(_) -> False
  }
}

/// A file's matching lines, each as `path:line:text`.
fn matches_in(file: File, expression: regexp.Regexp) -> List(String) {
  string.split(file.text, "\n")
  |> list.index_map(fn(line, index) { #(index + 1, line) })
  |> list.filter(fn(each) { regexp.check(expression, each.1) })
  |> list.map(fn(each) {
    file.path <> ":" <> int.to_string(each.0) <> ":" <> each.1
  })
}

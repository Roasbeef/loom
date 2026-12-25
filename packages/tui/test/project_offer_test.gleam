//// The offer to make a repository a project: which launches ask, what each
//// reply does, and that a no is asked for once.
////
//// The repositories are real directories, because the rule about `.git` is a
//// rule about the filesystem. The daemon and the person are functions. An ask
//// that should not happen fails the test by panicking, so a launch that must
//// stay silent is proved silent and not only proved to change nothing.

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap
import simplifile
import tui/project_offer.{type Setting, Setting}

// A resolved directory of this test's own. `/tmp` is a link on macOS, and the
// daemon names a workspace by its resolved path.
fn scratch(name: String) -> String {
  let dir =
    "/tmp/loom-offer-test-"
    <> int.to_string(bootstrap.system_time_ms())
    <> "-"
    <> name
  let _ = simplifile.delete_all([dir])
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
    as "the scratch directory is made"
  let assert Ok(resolved) = bootstrap.canonical_directory(dir)
    as "the scratch directory resolves"
  resolved
}

fn make(path: String) -> Nil {
  let assert Ok(Nil) = simplifile.create_directory_all(path)
    as "the directory is made"
  Nil
}

// A repository with a directory in it, and beside it the state directory.
fn repository(name: String) -> #(String, String) {
  let dir = scratch(name)
  make(dir <> "/repo/.git")
  make(dir <> "/repo/src")
  #(dir <> "/repo", project_offer.memory_path(dir <> "/state"))
}

fn listed(workspaces: List(String)) -> JsonValue {
  json.Object([
    #(
      "projects",
      json.Array(
        list.map(workspaces, fn(workspace) {
          json.Object([
            #("id", json.String("p-1")),
            #("workspace", json.String(workspace)),
          ])
        }),
      ),
    ),
  ])
}

// A daemon holding these active and archived projects.
fn daemon(
  active: List(String),
  archived: List(String),
) -> fn(String, List(#(String, JsonValue))) -> Result(JsonValue, String) {
  fn(name, fields) {
    case name, fields {
      "projects.list", [] -> Ok(listed(active))
      "projects.list", [#("state", json.String("archived"))] ->
        Ok(listed(archived))
      _, _ -> Error("unexpected command " <> name)
    }
  }
}

// A launch in the repository's `src`, of a daemon with no project.
fn launch(repo: String, memory: String, reply: String) -> Setting {
  Setting(
    directory: repo <> "/src",
    home: None,
    memory:,
    request: daemon([], []),
    ask: fn(_question) { Ok(reply) },
    create: fn(workspace) { Ok("made " <> workspace) },
  )
}

fn silent(setting: Setting) -> Setting {
  Setting(
    ..setting,
    ask: fn(question) { panic as { "asked: " <> question } },
    create: fn(workspace) { panic as { "created: " <> workspace } },
  )
}

fn never_creates(setting: Setting) -> Setting {
  Setting(..setting, create: fn(workspace) {
    panic as { "created: " <> workspace }
  })
}

// ------------------------------------------------------- what a reply does

pub fn yes_makes_the_project_of_the_repository_root_test() {
  let #(repo, memory) = repository("yes")
  assert project_offer.offer(launch(repo, memory, "y\n"))
    == project_offer.Made("made " <> repo)
  assert project_offer.load(memory) == Ok([]) as "a yes is not a remembered no"
}

pub fn no_is_remembered_and_not_asked_again_test() {
  let #(repo, memory) = repository("no")
  let setting = launch(repo, memory, "n\n") |> never_creates
  assert project_offer.offer(setting) == project_offer.Declined

  // The second launch asks nobody, and reaches no daemon to find that out.
  let again =
    Setting(..silent(setting), request: fn(name, _) {
      panic as { "sent: " <> name }
    })
  assert project_offer.offer(again) == project_offer.NotOffered

  // The path itself is not in the file.
  let assert Ok(text) = simplifile.read(memory) as "the no was saved"
  assert !string.contains(text, "repo")
}

pub fn a_no_is_for_one_repository_test() {
  let #(repo, memory) = repository("one")
  let #(other, _) = repository("other")
  assert project_offer.offer(launch(repo, memory, "no"))
    == project_offer.Declined
  assert project_offer.offer(launch(other, memory, "yes"))
    == project_offer.Made("made " <> other)
}

pub fn an_end_of_input_is_not_an_answer_test() {
  let #(repo, memory) = repository("eof")
  let setting =
    Setting(..never_creates(launch(repo, memory, "")), ask: fn(_) {
      Error("no reply on standard input")
    })
  assert project_offer.offer(setting) == project_offer.InputEnded
  assert project_offer.load(memory) == Ok([])
}

pub fn a_failed_creation_is_said_and_not_remembered_test() {
  let #(repo, memory) = repository("failed")
  let setting =
    Setting(..launch(repo, memory, "y"), create: fn(_) { Error("busy") })
  let outcome = project_offer.offer(setting)
  assert outcome == project_offer.NotMade("busy")
  assert project_offer.load(memory) == Ok([])

  let assert Some(words) = project_offer.report(outcome)
    as "a failure after a yes is said"
  assert string.contains(words, "busy")
  assert string.contains(words, "loom project init")
}

pub fn a_no_that_cannot_be_saved_says_so_test() {
  let #(repo, _) = repository("unsaved")

  // The state directory is a link to nothing, so no file is there and none can
  // be made. Permissions would not do, since a test may run as root.
  let blocked = repo <> "/blocked"
  let assert Ok(Nil) =
    simplifile.create_symlink(to: repo <> "/nowhere", from: blocked)
    as "the dangling link is made"
  let outcome =
    project_offer.offer(launch(repo, project_offer.memory_path(blocked), "n"))
  let assert project_offer.DeclinedUnsaved(_) = outcome
    as "the failed save is reported"
  assert project_offer.report(outcome) != None
}

pub fn only_a_clear_reply_answers_test() {
  list.each(["y", "Y\n", " yes \n", "YES"], fn(reply) {
    assert project_offer.answer_of(reply) == Ok(project_offer.Yes)
  })
  list.each(["", "\n", "n", "No\n"], fn(reply) {
    assert project_offer.answer_of(reply) == Ok(project_offer.No)
  })
  list.each(["yep", "maybe", "loom", "yn"], fn(reply) {
    assert project_offer.answer_of(reply) == Error(Nil)
  })
}

// ----------------------------------------------------- when nobody is asked

pub fn a_repository_with_a_project_is_not_asked_about_test() {
  let #(repo, memory) = repository("has")
  let quiet = silent(launch(repo, memory, ""))

  // Active, archived, or a project of one directory inside it.
  let covering = [
    daemon([repo], []),
    daemon([], [repo]),
    daemon([repo <> "/src"], []),
  ]
  list.each(covering, fn(request) {
    assert project_offer.offer(Setting(..quiet, request:))
      == project_offer.NotOffered
  })
}

pub fn a_neighbour_with_a_longer_name_is_another_repository_test() {
  let #(repo, memory) = repository("neighbour")
  let setting =
    Setting(..launch(repo, memory, "y"), request: daemon([repo <> "-two"], []))
  assert project_offer.offer(setting) == project_offer.Made("made " <> repo)
}

pub fn a_list_that_cannot_be_read_asks_nothing_test() {
  let #(repo, memory) = repository("unread")
  let quiet = silent(launch(repo, memory, ""))
  let unreadable = [
    Error("not_found"),
    Ok(json.Null),
    Ok(json.Object([#("projects", json.Array([json.Null]))])),
  ]
  list.each(unreadable, fn(reply) {
    let setting = Setting(..quiet, request: fn(_, _) { reply })
    assert project_offer.offer(setting) == project_offer.NotOffered
  })
}

pub fn only_a_main_checkout_outside_home_is_a_candidate_test() {
  let #(repo, _) = repository("where")
  assert project_offer.candidate(repo <> "/src", None) == Ok(repo)
  assert project_offer.candidate(repo, Some(repo)) == Error(Nil)
  assert project_offer.candidate(repo <> "/missing", None) == Error(Nil)

  // A link to it is refused, since `/project` would look up the link's path.
  let link = repo <> "-link"
  let assert Ok(Nil) = simplifile.create_symlink(to: repo, from: link)
    as "the link is made"
  assert project_offer.candidate(link, None) == Error(Nil)

  // A linked worktree inside the repository is not the repository.
  let tree = repo <> "/tree"
  make(tree)
  let assert Ok(Nil) = simplifile.write(tree <> "/.git", "gitdir: elsewhere\n")
    as "the worktree marker is written"
  assert project_offer.candidate(tree, None) == Error(Nil)
}

// ------------------------------------------------------------- the file

// A file that can't be read may hold a no for this very repository, so it asks
// nothing, and it is not replaced by one that forgets the rest.
pub fn a_bad_file_asks_nothing_and_is_left_alone_test() {
  let #(repo, memory) = repository("bad")
  assert project_offer.save(memory, "a") == Ok(Nil)
  let quiet = silent(launch(repo, memory, ""))
  let bad = [
    "", "[]", "{}", "{\"version\":2,\"declined\":[\"a\"]}",
    "{\"version\":1,\"declined\":\"a\"}", "{\"version\":1,\"declined\":[1]}",
  ]
  list.each(bad, fn(text) {
    let assert Ok(Nil) = simplifile.write(memory, text)
      as "the bad file is written"
    assert project_offer.offer(quiet) == project_offer.NotOffered
    let assert Error(_) = project_offer.save(memory, "b")
      as "a file that was not understood is not replaced"
    assert simplifile.read(memory) == Ok(text)
  })
}

pub fn saving_keeps_the_others_and_repeats_none_test() {
  let #(_, memory) = repository("keep")
  assert project_offer.save(memory, "a") == Ok(Nil)
  assert project_offer.save(memory, "b") == Ok(Nil)
  assert project_offer.save(memory, "a") == Ok(Nil)
  assert project_offer.load(memory) == Ok(["a", "b"])
}

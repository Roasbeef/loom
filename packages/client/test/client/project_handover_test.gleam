//// Publishing through a server's tool (protocol-change/170): what is sent for a
//// real commit in a real repository, and what is made of the answer.
////
//// The server is a function here. What it would do with the diff is done by the
//// test itself with `git apply`, because a diff that does not lead to the tree that
//// was named is the failure that matters most.

import client/internal/ffi_os
import client/project_handover.{type Work, Handover, Work}
import client/project_publish.{Failed, Unavailable}
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam_mcp/json
import gleam_mcp/protocol
import host/bootstrap
import simplifile
import support/worktree_rig
import tom

const handover =
  Handover("/work/a", "forge", "open_change", project_handover.HoldUnchecked)

type Rig {
  Rig(work: Work, base: String, tree: String, scratch: String)
}

fn text(directory: String, arguments: List(String)) -> String {
  let assert Ok(#(0, output)) =
    ffi_os.run_capture(
      "/usr/bin/env",
      ["git", "-C", directory, ..arguments],
      10_000,
    )
    as "git answers"
  string.trim(output)
}

/// A repository whose owner's branch is one commit and whose work is two, with a
/// binary file and a mode, seen from a base that has moved on.
fn rig(name: String) -> Rig {
  let scratch =
    "build/project-handover-"
    <> name
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let _removed = simplifile.delete(scratch)
  let assert Ok(Nil) = simplifile.create_directory_all(scratch)
    as "the scratch directory is made"
  let assert Ok(scratch) = bootstrap.canonical_directory(scratch)
    as "the scratch directory resolves"
  let repository = worktree_rig.repository(scratch <> "/repo")
  let base = text(repository, ["rev-parse", "HEAD"])

  worktree_rig.write(repository <> "/feature", "one\n\n")
  worktree_rig.git(repository, ["add", "feature"])
  worktree_rig.git(repository, ["commit", "--quiet", "-m", "one"])
  let assert Ok(Nil) =
    simplifile.write_bits(repository <> "/blob", <<0, 255, 1, 254>>)
    as "the binary file is written"
  worktree_rig.write(repository <> "/run.sh", "x\n")
  worktree_rig.git(repository, ["add", "blob", "run.sh"])
  worktree_rig.git(repository, ["update-index", "--chmod=+x", "run.sh"])
  worktree_rig.git(repository, ["commit", "--quiet", "-m", "two"])

  // The mode was set in the index alone, and a checkout would trip over the file.
  worktree_rig.git(repository, ["reset", "--quiet", "--hard"])
  let commit = text(repository, ["rev-parse", "HEAD"])

  // The owner's branch has a commit of its own by now, which is no part of the work.
  worktree_rig.git(repository, ["checkout", "--quiet", "-b", "owner", base])
  worktree_rig.write(repository <> "/theirs", "theirs\n")
  worktree_rig.git(repository, ["add", "theirs"])
  worktree_rig.git(repository, ["commit", "--quiet", "-m", "theirs"])
  worktree_rig.git(repository, ["update-ref", "refs/base/head", "HEAD"])

  Rig(
    work: Work(
      directory: repository,
      url: "git@github.com:o/r.git",
      project: "p-1",
      ticket: "t-c1",
      commit:,
      title: "[loom t-c1] \"Fix it\"",
      body: "Opened by Loom",
    ),
    base:,
    tree: text(repository, ["rev-parse", commit <> "^{tree}"]),
    scratch:,
  )
}

fn said(text: String) -> protocol.CallToolResult {
  protocol.CallToolResult(
    content: [protocol.Text(text:)],
    structured_content: None,
    is_error: False,
  )
}

const opened = "{\"number\": 7, \"url\": \"https://github.com/o/r/pull/7\"}"

fn field(arguments: json.JsonValue, name: String) -> String {
  let assert json.Object(fields) = arguments as "the arguments are an object"
  let assert Ok(json.String(value)) = list.key_find(fields, name)
    as "the argument is there"
  value
}

// --- what is sent ---------------------------------------------------------------

pub fn the_change_leads_from_its_base_to_its_tree_test() {
  let rig = rig("change")
  let sent = process.new_subject()
  let answered =
    project_handover.publish(
      handover,
      fn(arguments) {
        process.send(sent, arguments)
        Ok(said(opened))
      },
      project_publish.tools(),
      rig.work,
    )
  assert answered == Ok("https://github.com/o/r/pull/7")

  let assert Ok(arguments) = process.receive(sent, 0) as "one call was made"
  assert process.receive(sent, 0) == Error(Nil)
  assert field(arguments, "repository") == "o/r"
  assert field(arguments, "key") == "p-1-t-c1"
  assert field(arguments, "base") == rig.base
  assert field(arguments, "tree") == rig.tree

  // What the server does with it, in a clone that has only the owner's commits.
  let clone = rig.scratch <> "/server"
  worktree_rig.git(rig.scratch, [
    "clone",
    "--quiet",
    "--single-branch",
    "--branch",
    "owner",
    "file://" <> rig.work.directory,
    clone,
  ])
  worktree_rig.write(rig.scratch <> "/change.diff", field(arguments, "diff"))
  worktree_rig.git(clone, ["checkout", "--quiet", "--detach", rig.base])
  worktree_rig.git(clone, ["apply", "--index", rig.scratch <> "/change.diff"])
  assert text(clone, ["write-tree"]) == rig.tree
}

// The owner's own settings for reading a diff on a screen change what Git prints.
pub fn no_setting_shapes_the_diff_test() {
  let rig = rig("settings")
  let tools = project_publish.tools()
  let take = fn() {
    project_publish.take_apart(tools, rig.work.directory, rig.work.commit)
  }
  let assert Ok(plain) = take() as "the change is read"

  use #(key, value) <- list.each([
    #("color.ui", "always"),
    #("diff.noprefix", "true"),
    #("diff.mnemonicPrefix", "true"),
    #("diff.external", "/bin/false"),
    #("diff.context", "0"),
  ])
  worktree_rig.git(rig.work.directory, ["config", key, value])
  assert take() == Ok(plain) as key
}

pub fn a_change_that_is_too_large_is_not_sent_test() {
  let rig = rig("large")
  let directory = rig.work.directory
  worktree_rig.git(directory, ["checkout", "--quiet", "--detach", rig.base])
  worktree_rig.write(
    directory <> "/large",
    string.repeat("0123456789\n", project_handover.max_diff_bytes / 10),
  )
  worktree_rig.git(directory, ["add", "large"])
  worktree_rig.git(directory, ["commit", "--quiet", "-m", "large"])
  let commit = text(directory, ["rev-parse", "HEAD"])

  let assert Error(Unavailable(why)) =
    project_handover.publish(
      handover,
      fn(_) { panic as "nothing may be sent" },
      project_publish.tools(),
      Work(..rig.work, commit:),
    )
    as "a person has to push it"
  assert string.contains(why, "a person has to push it")
}

pub fn a_remote_that_is_not_on_github_is_not_sent_test() {
  let rig = rig("elsewhere")
  let assert Error(Unavailable(_)) =
    project_handover.publish(
      handover,
      fn(_) { panic as "nothing may be sent" },
      project_publish.tools(),
      Work(..rig.work, url: "/srv/o/r.git"),
    )
    as "there is no repository to name"
}

// --- what comes back --------------------------------------------------------------

pub fn only_a_pull_request_of_the_repository_is_a_link_test() {
  let read = fn(text) {
    project_handover.read_answer("forge", "o/r", said(text))
  }
  assert read(opened) == Ok("https://github.com/o/r/pull/7")

  // GitHub does not tell the case of a name, and what is shown is the host's own.
  assert read("{\"number\": 7, \"url\": \"https://github.com/O/R/pull/7\"}")
    == Ok("https://github.com/o/r/pull/7")

  use other <- list.each([
    "{\"number\": 7, \"url\": \"https://github.com/o/other/pull/7\"}",
    "{\"number\": 7, \"url\": \"https://example.test/o/r/pull/7\"}",
    "{\"number\": 7, \"url\": \"https://github.com/o/r/pull/8\"}",
    "{\"number\": 0, \"url\": \"https://github.com/o/r/pull/0\"}",
    "{\"number\": 7}",
    "opened",
  ])
  assert result.is_error(read(other)) as other
}

pub fn a_refusal_reaches_a_person_cut_and_on_one_line_test() {
  let refused =
    protocol.CallToolResult(
      ..said("no\u{202e}\n" <> string.repeat("x", 5000)),
      is_error: True,
    )
  let assert Error(Unavailable(why)) =
    project_handover.read_answer("forge", "o/r", refused)
    as "trying again does not help"

  assert string.contains(why, "the server `forge` refused it: no")
  assert !string.contains(why, "\n")
  assert !string.contains(why, "\u{202e}")
  assert string.byte_size(why) < 400
}

pub fn a_server_that_is_away_may_come_back_test() {
  let rig = rig("away")
  assert project_handover.publish(
      handover,
      fn(_) { Error(Failed("away")) },
      project_publish.tools(),
      rig.work,
    )
    == Error(Failed("away"))
}

// --- the table ---------------------------------------------------------------------

fn parsed(text: String) {
  let assert Ok(document) = tom.parse(text) as "the text is TOML"
  let fields = case dict.get(document, "project") {
    Ok(tom.Table(fields)) -> fields
    _ -> dict.new()
  }
  project_handover.parse(fields, ["forge"])
}

const table =
  "[[project.handover]]\nworkspace = \"/work/a\"\nserver = \"forge\"\ntool = \"open_change\"\n"

pub fn a_table_names_one_projects_tool_test() {
  let assert Ok(found) = parsed(table) as "the table is read"
  assert found == [handover]
  assert project_handover.for_workspace(found, "/work/a") == Ok(handover)
  assert project_handover.for_workspace(found, "/work/b") == Error(Nil)
  assert parsed("") == Ok([])

  // What nothing checked waits for a person unless the table says otherwise.
  assert parsed(table <> "unchecked = \"hold\"\n") == Ok([handover])
  assert parsed(table <> "unchecked = \"publish\"\n")
    == Ok([
      Handover(..handover, unchecked: project_handover.PublishUnchecked),
    ])
}

pub fn a_table_that_cannot_work_is_refused_test() {
  use other <- list.each([
    table <> table,
    string.replace(table, "/work/a", "work/a"),
    string.replace(table, "\"forge\"", "\"other\""),
    string.replace(table, "\"open_change\"", "\"\""),
    string.replace(table, "tool =", "tols ="),
    table <> "more = 1\n",
    table <> "unchecked = \"later\"\n",
    "[project]\nhandover = 1\n",
  ])
  assert result.is_error(parsed(other)) as other
}

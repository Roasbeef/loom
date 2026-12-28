//// What `loomd pair hands` and `join` write, and the line between them.

import client/pair_hands.{Flags, Invitation, Workspace}
import client/vm_link.{LinkFiles}
import gleam/option.{None}
import gleam/string
import tom

fn files() {
  LinkFiles("/p/ca.pem", "/p/leaf.pem", "/p/leaf.key")
}

pub fn the_line_round_trips_and_nothing_else_is_read_test() {
  let invitation =
    Invitation(
      name: "mac",
      ca: "-----CA\n",
      certificate: "-----CERT\n",
      key: "-----KEY\n",
      orchestrator: "ab",
    )
  assert pair_hands.decode(pair_hands.encode(invitation)) == Ok(invitation)
  let assert Error(_) = pair_hands.decode("loom-hands:!!!")
  let assert Error(_) = pair_hands.decode("wss://box#token")
}

pub fn a_workspace_is_a_name_and_an_absolute_path_test() {
  assert pair_hands.parse(["--workspace", "app=/Users/me/app"])
    == Ok(
      Flags(state_dir: "", config: None, listen: None, workspaces: [
        Workspace("app", "/Users/me/app"),
      ]),
    )
  let assert Error(_) = pair_hands.parse(["--workspace", "app=relative"])
}

pub fn the_dialling_file_gains_the_link_once_and_each_machine_test() {
  let assert Ok(first) =
    pair_hands.hands_config("", files(), "mac", "mac.ts.net:4370", "aa")
  let assert Ok(second) =
    pair_hands.hands_config(first, files(), "box", "box.ts.net:4370", "bb")
  let assert Ok(_) = tom.parse(second)
  assert list_count(second, "[executor_link]") == 1
  assert list_count(second, "trust = \"untrusted\"") == 2

  // The same name twice, or another tool's link table, is refused.
  let assert Error(_) =
    pair_hands.hands_config(first, files(), "mac", "other:1", "cc")
  let assert Error(_) =
    pair_hands.hands_config(
      "[executor_link]\nca = \"/elsewhere\"\n",
      files(),
      "mac",
      "mac:4370",
      "aa",
    )
  let assert Error(_) =
    pair_hands.hands_config("", files(), "Mac", "mac:4370", "aa")
}

pub fn the_listening_file_gains_only_the_folders_named_here_test() {
  let folders = [Workspace("app", "/Users/me/app")]
  let assert Ok(text) =
    pair_hands.join_config("", files(), "aa", "100.64.0.2", folders)
  assert string.contains(text, "listen = \"100.64.0.2:4370\"")
  assert string.contains(text, "[workspaces.app]\nroot = \"/Users/me/app\"")

  // A daemon refuses the listener beside distribution, and a second listener
  // or workspace would not parse.
  let assert Error(_) =
    pair_hands.join_config(text, files(), "aa", "100.64.0.2", folders)
  let assert Error(_) =
    pair_hands.join_config(
      "[distribution]\nnode = \"a@b\"\n",
      files(),
      "aa",
      "100.64.0.2",
      folders,
    )
}

fn list_count(text: String, part: String) -> Int {
  case string.split(text, part) {
    [] -> 0
    [_, ..rest] -> length(rest)
  }
}

fn length(items: List(a)) -> Int {
  case items {
    [] -> 0
    [_, ..rest] -> 1 + length(rest)
  }
}

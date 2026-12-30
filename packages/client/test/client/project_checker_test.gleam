//// The owner's program that says who wrote a relayed message, run for real
//// (protocol-change/162).
////
//// The program here is a shell script. What matters is that each way it can end is
//// told apart, that it can read the message, and that nothing of the message stays
//// behind.

import client/internal/ffi_os
import client/project_checker
import client/project_relay.{Delivery, NotShown, Shown}
import gleam/int
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import project/model
import simplifile

const script =
  "#!/bin/sh
# usage: check <answer file> <copy> <message>
cp \"$3\" \"$2\" || exit 9
exit \"$(cat \"$1\")\"
"

pub fn the_two_agreed_endings_are_answers_and_no_other_is_test() {
  let here = scratch()
  let checks = here <> "/checks"
  let command = [here <> "/check", here <> "/answer", here <> "/copy"]
  let delivery =
    Delivery(
      source: "room",
      request: "8841",
      thread: "general",
      sender: "ada",
      addressing: model.Addressed,
      text: "say \"yes\"\nnow",
      post: None,
      proof: Some("c2lnbmVk"),
    )
  let ends = fn(status: String) {
    let assert Ok(Nil) = simplifile.write(here <> "/answer", status)
      as "the answer is set"
    project_checker.ask(checks, command, delivery)
  }
  assert ends("0") == Ok(Shown(command))
  assert ends("3") == Ok(NotShown(command))

  // A program that crashed has not said no.
  assert result.is_error(ends("1"))
  assert result.is_error(ends("2"))
  assert result.is_error(project_checker.ask(
    checks,
    [here <> "/missing"],
    delivery,
  ))
  assert result.is_error(project_checker.ask(checks, [], delivery))

  // It read the whole message, and no file of it is left in the daemon's place.
  assert simplifile.read(here <> "/copy")
    == Ok(
      "{\"v\":1,\"source\":\"room\",\"request_id\":\"8841\",\"thread\":\"general\","
      <> "\"sender\":\"ada\",\"addressed\":true,\"text\":\"say \\\"yes\\\"\\nnow\","
      <> "\"post\":null,\"proof\":\"c2lnbmVk\"}",
    )
  assert simplifile.read_directory(checks) == Ok([])
  let assert Ok(Nil) = simplifile.delete(here) as "the scratch goes"
}

// A directory of this test's own, with the program in it. The path is absolute, as the
// table requires.
fn scratch() -> String {
  let assert Ok(root) = simplifile.current_directory() as "there is a directory"
  let here =
    string.append(root, "/build/checker-")
    <> int.to_string(ffi_os.unique_positive_integer())
  let assert Ok(Nil) = bootstrap.ensure_private_directory(here)
    as "the scratch is made"
  let assert Ok(Nil) = simplifile.write(here <> "/check", script)
    as "the program is written"
  let assert Ok(Nil) = simplifile.set_permissions_octal(here <> "/check", 0o700)
    as "the program may run"
  here
}

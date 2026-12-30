//// Asks the owner's own program whether a relayed message is from the name on it
//// (protocol-change/162).
////
//// A relay says who wrote each message, and the daemon has no way of its own to look
//// into that. Where the room's people sign what they write, somebody who knows that
//// room's signatures can. `[[project.source]]` may name a program that does, as
//// `checker`. This module writes the message where the program can read it, runs the
//// program once, and turns how it ended into an answer. It decides nothing about the
//// message: `client/project_relay` does, from the answer.
////
//// ## What the program is given
////
//// Its own arguments from the table, and after them the path of a file. The file is one
//// JSON object with the message as the relay gave it, the relay's proof among it. The
//// message is not on the command line, since other users of the machine can read that.
//// The file is private to the daemon's user and is deleted when the program has ended.
////
//// ## What its ending means
////
//// 0 is yes and 3 is no. Everything else is no answer, and so is a program that can't be
//// started or takes too long. The two are apart because a no is kept for good, and many
//// languages end a program that crashed with 1. Nothing it prints is read.

import client/internal/ffi_os
import client/project_relay.{type Delivery, type Standing}
import core/json
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import host/bootstrap
import project/model
import simplifile

/// How long the program may take, in milliseconds. The relay waits as long for its
/// answer.
const within_ms = 10_000

/// Runs the program once for one message. An error is the reason there is no answer, in
/// words for the owner's log, with nothing of the message in it.
///
/// ## Examples
///
/// ```gleam
/// // project_checker.ask("/state/relay-checks", ["/opt/bin/check"], delivery)
/// // -> Ok(project_relay.Shown(["/opt/bin/check"]))
/// ```
pub fn ask(
  directory: String,
  command: List(String),
  delivery: Delivery,
) -> Result(Standing, String) {
  use program <- result.try(
    list.first(command) |> result.replace_error("the checker names no program"),
  )
  use Nil <- result.try(bootstrap.ensure_private_directory(directory))

  // The number keeps two messages apart that are checked at once.
  let path =
    directory
    <> "/"
    <> int.to_string(ffi_os.unique_positive_integer())
    <> ".json"
  use Nil <- result.try(bootstrap.atomic_write_private(path, question(delivery)))
  let ended =
    ffi_os.run_capture(
      program,
      list.append(list.drop(command, 1), [path]),
      within_ms,
    )
  let _gone = simplifile.delete(path)

  // An ending is only believed when it is one of the two that were agreed.
  case ended {
    Ok(#(0, _printed)) -> Ok(project_relay.Shown(by: command))
    Ok(#(3, _printed)) -> Ok(project_relay.NotShown(by: command))
    Ok(#(status, _printed)) ->
      Error("the checker ended with " <> int.to_string(status))
    Error(reason) -> Error(reason)
  }
}

/// The message as the program reads it. The fields are those of `projects.relay`.
fn question(delivery: Delivery) -> String {
  json.Object([
    #("v", json.Int(1)),
    #("source", json.String(delivery.source)),
    #("request_id", json.String(delivery.request)),
    #("thread", json.String(delivery.thread)),
    #("sender", json.String(delivery.sender)),
    #("addressed", json.Bool(delivery.addressing == model.Addressed)),
    #("text", json.String(delivery.text)),
    #("post", nullable(delivery.post)),
    #("proof", nullable(delivery.proof)),
  ])
  |> json.to_string
}

fn nullable(text: option.Option(String)) -> json.JsonValue {
  option.map(text, json.String) |> option.unwrap(json.Null)
}

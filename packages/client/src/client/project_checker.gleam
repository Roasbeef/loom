//// Asks the owner's own program whether a relayed message is from the name on it
//// (protocol-change/163).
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
//// A member of a team has a project of its own (protocol-change/166). There the file says
//// under `to` which member the message was brought to, because what is meant for one of
//// them is not meant for another. And before a team is made, the same program is asked
//// whether the owner signed it. That file has the list in place of a message, and says so
//// under `kind`.
////
//// ## What its ending means
////
//// 0 is yes and 3 is no. Everything else is no answer, and so is a program that can't be
//// started or takes too long. The two are apart because a no is kept for good, and many
//// languages end a program that crashed with 1. Nothing it prints is read.

import client/internal/ffi_os
import client/project_relay.{type Delivery, type Standing}
import client/project_team.{type Team}
import core/json
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import host/bootstrap
import project/model
import simplifile

/// How long the program may take, in milliseconds. The relay waits as long for its
/// answer.
const within_ms = 10_000

/// Runs the program once for one message. `to` is the member whose project it was brought
/// to, or none in a project of any other kind. An error is the reason there is no answer,
/// in words for the owner's log, with nothing of the message in it.
///
/// ## Examples
///
/// ```gleam
/// // project_checker.ask("/state/relay-checks", ["/opt/bin/check"], delivery, to: None)
/// // -> Ok(project_relay.Shown(["/opt/bin/check"]))
/// ```
pub fn ask(
  directory: String,
  command: List(String),
  delivery: Delivery,
  to to: Option(String),
) -> Result(Standing, String) {
  use answer <- result.map(run(directory, command, question(delivery, to)))

  // The answer carries the command, so one from before the table changed is none.
  case answer {
    Yes -> project_relay.Shown(by: command)
    No -> project_relay.NotShown(by: command)
  }
}

/// Runs the program once for a team, and says whether the owner signed it just as it is.
/// An error is the reason there is no answer.
///
/// ## Examples
///
/// ```gleam
/// // project_checker.ask_team("/state/relay-checks", ["/opt/bin/check"], team, proof)
/// // -> Ok(project_checker.Yes)
/// ```
pub fn ask_team(
  directory: String,
  command: List(String),
  team: Team,
  proof: String,
) -> Result(Answer, String) {
  run(directory, command, team_question(team, proof))
}

/// What the program said.
pub type Answer {
  /// It is shown.
  Yes

  /// It is not shown.
  No
}

/// Writes the question where the program can read it, runs the program, and reads how it
/// ended.
fn run(
  directory: String,
  command: List(String),
  question: String,
) -> Result(Answer, String) {
  use program <- result.try(
    list.first(command) |> result.replace_error("the checker names no program"),
  )
  use Nil <- result.try(bootstrap.ensure_private_directory(directory))

  // The number keeps two questions apart that are asked at once.
  let path =
    directory
    <> "/"
    <> int.to_string(ffi_os.unique_positive_integer())
    <> ".json"
  use Nil <- result.try(bootstrap.atomic_write_private(path, question))
  let ended =
    ffi_os.run_capture(
      program,
      list.append(list.drop(command, 1), [path]),
      within_ms,
    )
  let _gone = simplifile.delete(path)

  // An ending is only believed when it is one of the two that were agreed.
  case ended {
    Ok(#(0, _printed)) -> Ok(Yes)
    Ok(#(3, _printed)) -> Ok(No)
    Ok(#(status, _printed)) ->
      Error("the checker ended with " <> int.to_string(status))
    Error(reason) -> Error(reason)
  }
}

/// The message as the program reads it. The fields are those of `projects.relay`, and
/// `to` is there only for a member's project, so a program from before there were teams
/// reads the file it always has.
fn question(delivery: Delivery, to: Option(String)) -> String {
  let fields = [
    #("v", json.Int(1)),
    #("source", json.String(delivery.source)),
    #("request_id", json.String(delivery.request)),
    #("thread", json.String(delivery.thread)),
    #("sender", json.String(delivery.sender)),
    #("addressed", json.Bool(delivery.addressing == model.Addressed)),
    #("text", json.String(delivery.text)),
    #("post", nullable(delivery.post)),
    #("proof", nullable(delivery.proof)),
  ]

  // Only a member of a team has a name to give, so every other question is as it was.
  let member = case to {
    Some(name) -> [#("to", json.String(name))]
    None -> []
  }

  json.Object(list.append(fields, member)) |> json.to_string
}

/// The team as the program reads it: what the daemon would act on, and what the relay has
/// to show for it.
fn team_question(team: Team, proof: String) -> String {
  json.Object([
    #("v", json.Int(1)),
    #("kind", json.String("team")),
    #("source", json.String(team.source)),
    #("team", json.String(team.team)),
    #("proposer", json.String(team.proposer)),
    #("until_ms", json.Int(team.until_ms)),
    #(
      "members",
      json.Array(
        list.map(team.members, fn(member) {
          json.Object([
            #("name", json.String(member.name)),
            #("job", json.String(member.job)),
            #("tokens", json.Int(member.tokens)),
          ])
        }),
      ),
    ),
    #("proof", json.String(proof)),
  ])
  |> json.to_string
}

fn nullable(text: Option(String)) -> json.JsonValue {
  option.map(text, json.String) |> option.unwrap(json.Null)
}

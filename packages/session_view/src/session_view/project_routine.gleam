//// A project's code routines as a person reads them (protocol-change/161).
////
//// A routine is a program that runs on a schedule with no model. The owner approves
//// it by reading it, so what this module must not do is show something other than
//// what runs. A list leaves the program out, and only the reply that carries it whole
//// gives a `program` here. A client offers to approve a routine beside that text and
//// nowhere else.
////
//// The router wrote the name and may have written the program, and what a run said
//// may be a stranger's words, so every text is cleaned where it is read. The daemon
//// refuses a program that cleaning would change, so the program shown is the one that
//// runs.
////
//// ## Flow
////
//// `routines` and `decode` read replies; `facts` and `last_words` say what one is and how
//// it went; `waits` picks those the owner has to look at.

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/project_notebook.{type Ruling, Approve, Decline}
import session_view/text_hygiene

/// Whether a routine runs.
pub type Standing {
  /// Nobody has approved it.
  Waiting

  /// It runs when it is due.
  Active

  /// It failed too often and waits to be started again.
  Stopped
}

/// One routine.
pub type Routine {
  Routine(
    /// What the commands name it by.
    id: String,
    /// Its name.
    name: String,
    /// Whether it runs.
    standing: Standing,
    /// Whether the owner made it. Otherwise the router proposed it.
    setter: Setter,
    /// Minutes from the start of one run to the start of the next.
    every_minutes: Int,
    /// The most minutes one run takes.
    within_minutes: Int,
    /// The hosts it may reach.
    hosts: List(String),
    /// Whether it may start agents.
    agents: Agents,
    /// How many runs have begun.
    runs: Int,
    /// The newest run: its word and what goes with it.
    last: Option(#(String, String)),
    /// The program, when the reply carried it.
    program: Option(String),
  )
}

/// Who asked for a routine.
pub type Setter {
  /// The owner.
  Owner

  /// The router.
  Router
}

/// Whether a routine's program may start agents, which cost model runs.
pub type Agents {
  /// It may.
  MayStart

  /// It may not.
  StartsNone
}

/// The routines of a board or of a `projects.routines` reply, oldest first. A row
/// that can't be read is left out.
///
/// ## Examples
///
/// ```gleam
/// assert project_routine.routines(json.Object([])) == []
/// ```
pub fn routines(body: JsonValue) -> List(Routine) {
  case member(body, "routines") {
    Ok(json.Array(rows)) -> list.filter_map(rows, decode)
    Ok(_) | Error(Nil) -> []
  }
}

/// Reads one routine, from a row of a list or from a `projects.routine` reply.
///
/// ## Examples
///
/// ```gleam
/// assert project_routine.decode(json.Object([])) == Error(Nil)
/// ```
pub fn decode(row: JsonValue) -> Result(Routine, Nil) {
  use id <- result.try(text(row, "id"))
  use name <- result.try(text(row, "name"))
  use standing <- result.try(text(row, "standing") |> result.try(standing_of))
  use every_minutes <- result.try(number(row, "every_minutes"))
  use within_minutes <- result.try(number(row, "within_minutes"))

  // These two are permissions, so a row that does not state them is not shown as
  // one that has none.
  use hosts <- result.try(texts(row, "hosts"))

  // Only a stated yes or no is an answer about agents.
  use agents <- result.map(case member(row, "agents") {
    Ok(json.Bool(True)) -> Ok(MayStart)
    Ok(json.Bool(False)) -> Ok(StartsNone)
    Ok(_) | Error(Nil) -> Error(Nil)
  })

  Routine(
    id: text_hygiene.single_line(id),
    name: text_hygiene.single_line(name),
    standing:,
    setter: case text(row, "by") {
      Ok("owner") -> Owner
      Ok(_) | Error(Nil) -> Router
    },
    every_minutes:,
    within_minutes:,
    hosts: list.map(hosts, text_hygiene.single_line),
    agents:,
    runs: result.unwrap(number(row, "runs"), 0),
    last: option.from_result(newest(row)),
    program: text(row, "program")
      |> result.map(text_hygiene.multiline)
      |> option.from_result,
  )
}

/// The newest run of a row, as its word and what it said or why it failed.
fn newest(row: JsonValue) -> Result(#(String, String), Nil) {
  use last <- result.try(member(row, "last"))
  use word <- result.map(text(last, "outcome"))
  #(
    text_hygiene.single_line(word),
    text_hygiene.multiline(result.unwrap(text(last, "text"), "")),
  )
}

/// A standing from its word. An unknown one fails the row, because a guess could
/// show a routine that runs as one that waits.
fn standing_of(word: String) -> Result(Standing, Nil) {
  case word {
    "waiting" -> Ok(Waiting)
    "active" -> Ok(Active)
    "stopped" -> Ok(Stopped)
    _ -> Error(Nil)
  }
}

/// The routines that do nothing until the owner looks at them.
///
/// ## Examples
///
/// ```gleam
/// assert project_routine.waits([]) == []
/// ```
pub fn waits(routines: List(Routine)) -> List(Routine) {
  list.filter(routines, fn(each) { each.standing != Active })
}

/// What a routine is allowed, in one sentence. It is what an approval gives, so it
/// names every host.
///
/// ## Examples
///
/// ```gleam
/// // project_routine.facts(routine)
/// //   == "Runs every 60 minutes for up to 5 minutes. Reaches no host. Starts no agents."
/// ```
pub fn facts(routine: Routine) -> String {
  // Every host is named: this is the sentence the owner approves by.
  let reach = case routine.hosts {
    [] -> "Reaches no host"
    hosts -> "Reaches " <> string.join(hosts, ", ")
  }

  // Agents cost model requests, so the sentence says whose.
  let starts = case routine.agents {
    MayStart -> "May ask your models and start agents on them"
    StartsNone -> "Starts no agents"
  }

  "Runs every "
  <> spelled(routine.every_minutes)
  <> " for up to "
  <> spelled(routine.within_minutes)
  <> ". "
  <> reach
  <> ". "
  <> starts
  <> "."
}

/// Where a routine stands and how its newest run went.
///
/// ## Examples
///
/// ```gleam
/// // project_routine.last_words(routine) == "Waits for your approval."
/// ```
pub fn last_words(routine: Routine) -> String {
  // A word from a later daemon is told as a failure, which gets it looked at.
  let newest = case routine.last {
    None -> "It has not run."
    Some(#("running", _)) -> "It is running now."
    Some(#("quiet", _)) -> "The last run had nothing to say."
    Some(#("said", _)) -> "The last run said something."
    Some(#("lost", _)) -> "The last run was cut short."
    Some(#(_, _)) -> "The last run failed."
  }

  // One that waits has never run, so its first sentence is the whole of it.
  case routine.standing {
    Waiting -> "Waits for your approval."
    Stopped -> "Stopped after failing too often. " <> newest
    Active -> newest
  }
}

/// What became of the owner's word on a routine.
///
/// ## Examples
///
/// ```gleam
/// assert project_routine.ruled_words(project_notebook.Decline)
///   == "The routine is declined. It never runs."
/// ```
pub fn ruled_words(ruling: Ruling) -> String {
  case ruling {
    Approve -> "The routine is approved. Its first run starts within a minute."
    Decline -> "The routine is declined. It never runs."
  }
}

/// A number of minutes in the largest unit that divides it, so that nothing is
/// rounded in a sentence the owner approves by.
fn spelled(minutes: Int) -> String {
  // Days first, because a whole day is also a whole number of hours.
  let #(count, unit) = case minutes % 1440, minutes % 60 {
    0, _ -> #(minutes / 1440, "day")
    _, 0 -> #(minutes / 60, "hour")
    _, _ -> #(minutes, "minute")
  }

  // One of a unit is not plural.
  case count {
    1 -> "1 " <> unit
    _ -> int.to_string(count) <> " " <> unit <> "s"
  }
}

/// A list of texts, or an error if any of it is something else. Leaving the odd one
/// out would show a permission as narrower than it is.
fn texts(row: JsonValue, name: String) -> Result(List(String), Nil) {
  case member(row, name) {
    Ok(json.Array(found)) ->
      list.try_map(found, fn(each) {
        case each {
          json.String(value:) -> Ok(value)
          _ -> Error(Nil)
        }
      })
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

fn text(row: JsonValue, name: String) -> Result(String, Nil) {
  case member(row, name) {
    Ok(json.String(value:)) -> Ok(value)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

fn number(row: JsonValue, name: String) -> Result(Int, Nil) {
  case member(row, name) {
    Ok(json.Int(value:)) -> Ok(value)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

fn member(value: JsonValue, name: String) -> Result(JsonValue, Nil) {
  case value {
    json.Object(fields:) -> list.key_find(fields, name)
    _ -> Error(Nil)
  }
}

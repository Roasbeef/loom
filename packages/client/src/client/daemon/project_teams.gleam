//// The process that keeps the daemon's teams (protocol-change/166).
////
//// `client/project_team` says what a team is and what is to be done next for one. This
//// process is the one that does it, and the only one that writes a team's file. A team
//// comes and ends by a word from a relay or the owner, but most of what happens to it
//// happens with nobody there: its members are made one after the other, its time runs
//// out, its tokens are used. So one process looks at every team on a clock.
////
//// ## Why there is one process
////
//// The word that a team is over may come before the word that it was signed, or in the
//// middle of making it. Both are messages to this process, and each is judged by the
//// record as the last one left it. So a team that was ended is never made, whichever
//// came first.
////
//// ## One thing at a time
////
//// A turn does one step for one team, and then the process sends itself the next. A
//// member's checkout can take a while, and the word that the team is over is read
//// between two of them and not behind eight.
////
//// A step that fails is tried again in the next round. Until then the others go on. An
//// end is tried for as long as it takes, and across a restart, because its record says
//// that it is still to be done.
////
//// ## What is on disk comes first
////
//// A record is written before the step that it allows and again behind it. A record that
//// can't be written stops the step. One that can't be read stops everything about that
//// team: no answer is given for it, and no project of it is started, since the file might
//// have said that it is over.
////
//// ## Flow
////
//// `start` → `create`, `end` → `handle` → `advance` → `perform` → `kept`
////
//// 1. `start` reads the files, and begins with the first round.
//// 2. `create` and `end` are the two words from outside. `create` writes the record and
////    answers, and the members are made after that.
//// 3. `advance` finds the first team with something to do, `perform` does it, and `kept`
////    writes what came of it.

import broker/internal/call
import client/project_team.{type Member, type Team}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import simplifile
import telemetry/field
import telemetry/log.{type Logger}
import weft/actor

/// How often every team is looked at, in milliseconds. A team's end is late by this
/// much at most, and a member may use as many tokens more as it does in that time.
const round_ms = 5000

/// How long a caller waits. A member may be in the making, and that is bounded by what
/// Git and a session's start may take.
const answer_ms = 60_000

/// The address of the process.
pub opaque type Teams {
  Teams(inbox: Subject(Message))
}

/// What the process needs of the daemon.
pub type Ports {
  Ports(
    /// The system clock in Unix milliseconds.
    now_ms: fn() -> Int,
    /// The private directory with a file for each team.
    directory: String,
    /// Makes a member's project, or finds the one that is there, and answers its id. It
    /// gives the member its job once.
    make: fn(Team, Int, Member) -> Result(String, String),
    /// Stops what there is of a member's project, for good.
    stop: fn(Team, Int, Member) -> Result(Nil, String),
    /// The tokens a member's project has used.
    used: fn(String) -> Result(Int, String),
    /// Where a step that failed is told of.
    logger: Logger,
  )
}

type Message {
  Create(team: Team, reply: Subject(Result(Team, Nil)))
  Finish(team: Team, reply: Subject(Result(Team, Nil)))
  All(reply: Subject(List(Team)))
  Round
  Advance
}

type State {
  State(
    ports: Ports,
    inbox: Subject(Message),
    teams: Dict(String, Team),
    /// The teams whose files can't be read.
    unread: List(String),
    /// The members for whom a step failed since the last round began, by team.
    failed: Dict(String, List(Int)),
    pace: Pace,
  )
}

/// Whether an `Advance` is on its way. There is one at most, or each round would add
/// another that never ends.
type Pace {
  Resting
  Stepping
}

/// Starts the process, linked to the caller, over the files in its directory. The daemon
/// calls it once, before it brings its projects back.
///
/// ## Examples
///
/// ```gleam
/// // project_teams.start(ports)
/// ```
pub fn start(ports: Ports) -> Result(Teams, String) {
  use Nil <- result.try(bootstrap.ensure_private_directory(ports.directory))
  use names <- result.try(
    simplifile.read_directory(ports.directory)
    |> result.map_error(fn(error) {
      "the teams can't be read: " <> simplifile.describe_error(error)
    }),
  )

  // A half-written file has another ending, and is what a crash left of a write.
  let #(teams, unread) =
    list.filter(names, string.ends_with(_, ".json"))
    |> list.map(string.drop_end(_, string.length(".json")))
    |> list.fold(#([], []), fn(found, id) {
      // A team that can't be read is remembered as such, and never as absent.
      case read(ports.directory, id) {
        Ok(Some(team)) -> #([#(id, team), ..found.0], found.1)
        Ok(None) -> found
        Error(reason) -> {
          log.error(ports.logger, "project.team_unreadable", [
            field.ident(key: "team", value: id),
            field.text(key: "reason", value: reason),
          ])
          #(found.0, [id, ..found.1])
        }
      }
    })

  use started <- result.map(
    actor.new_with_initialiser(5000, fn(inbox) {
      process.send(inbox, Round)
      State(
        ports:,
        inbox:,
        teams: dict.from_list(teams),
        unread:,
        failed: dict.new(),
        pace: Resting,
      )
      |> actor.initialised
      |> actor.returning(inbox)
      |> Ok
    })
    |> actor.on_message(handle)
    |> actor.periodic(every: round_ms, sending: Round)
    |> actor.start
    |> result.map_error(fn(error) {
      "the teams did not start: " <> string.inspect(error)
    }),
  )
  Teams(started.data)
}

/// Reads one team's file, for a project that asks whether it may run. There is no wait on
/// the process, which may be the one that is starting that project. A team without a file
/// is `None`.
///
/// ## Examples
///
/// ```gleam
/// // project_teams.read("/state/relay-teams", id)
/// ```
pub fn read(directory: String, id: String) -> Result(Option(Team), String) {
  case simplifile.read(path_of(directory, id)) {
    Error(simplifile.Enoent) -> Ok(None)
    Error(error) -> Error(simplifile.describe_error(error))
    Ok(text) ->
      case json.parse(text, project_team.decoder()) {
        Ok(team) if team.id == id -> Ok(Some(team))
        Ok(_) -> Error("the file is another team's")
        Error(_) -> Error("the file is not a team's")
      }
  }
}

fn path_of(directory: String, id: String) -> String {
  directory <> "/" <> id <> ".json"
}

/// Takes a team that `project_team.asked` made and the checker agreed to. The answer is
/// the team's record, which a repeat gets as it stands by then, and so does whoever comes
/// with a team that is over. Its members are made afterwards. An error is no answer, and
/// asking again is right.
///
/// ## Examples
///
/// ```gleam
/// // project_teams.create(teams, team)
/// ```
pub fn create(teams: Teams, team: Team) -> Result(Team, Nil) {
  asked(teams, Create(team, _))
}

/// Ends a team for good, whether or not the daemon ever had it. The answer says that the
/// end is on disk. Whoever works in the team is stopped after that.
///
/// ## Examples
///
/// ```gleam
/// // project_teams.end(teams, project: "p-1", source: "room", team: digest)
/// ```
pub fn end(
  teams: Teams,
  project project: String,
  source source: String,
  team team: String,
) -> Result(Team, Nil) {
  asked(teams, Finish(project_team.never_had(project, source, team), _))
}

/// The teams of one project, the ended ones among them.
///
/// ## Examples
///
/// ```gleam
/// // project_teams.of_project(teams, "p-1") == Ok([])
/// ```
pub fn of_project(teams: Teams, project: String) -> Result(List(Team), Nil) {
  call.try_call(teams.inbox, waiting: answer_ms, sending: All)
  |> result.replace_error(Nil)
  |> result.map(list.filter(_, fn(team: Team) { team.project == project }))
}

/// Sends one of the two words and waits. No answer in time is an error like any other,
/// though the word may still be taken, and saying it again is right for both.
fn asked(
  teams: Teams,
  message: fn(Subject(Result(Team, Nil))) -> Message,
) -> Result(Team, Nil) {
  call.try_call(teams.inbox, waiting: answer_ms, sending: message)
  |> result.replace_error(Nil)
  |> result.flatten
}

/// One turn. The two words from outside only change a record and set the pace, so each
/// waits for one step at most.
fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Create(team:, reply:) -> {
      let #(state, answer) = taken(state, team)
      process.send(reply, answer)
      actor.continue(stepping(state))
    }
    Finish(team:, reply:) -> {
      let #(state, answer) = finished(state, team)
      process.send(reply, answer)
      actor.continue(stepping(state))
    }
    All(reply:) -> {
      process.send(reply, dict.values(state.teams))
      actor.continue(state)
    }

    // What failed gets another try, and what was used since is counted.
    Round ->
      State(..state, failed: dict.new())
      |> count
      |> stepping
      |> actor.continue
    Advance -> actor.continue(advance(state))
  }
}

/// Records a team that is new. One that is there is answered as it is, which for one
/// that is over says so.
fn taken(state: State, team: Team) -> #(State, Result(Team, Nil)) {
  use <- bool.guard(list.contains(state.unread, team.id), #(state, Error(Nil)))

  // The id is made from what was signed, so what is under it is the same team.
  case dict.get(state.teams, team.id) {
    Ok(held) -> #(state, Ok(held))
    Error(Nil) -> answered(state, team)
  }
}

/// Records that a team is over. For one the daemon never had, `unknown` is written as it
/// is, so that the word that it was signed comes too late.
fn finished(state: State, unknown: Team) -> #(State, Result(Team, Nil)) {
  use <- bool.guard(list.contains(state.unread, unknown.id), #(
    state,
    Error(Nil),
  ))

  // A repeat finds the same record and writes nothing.
  case dict.get(state.teams, unknown.id) {
    Error(Nil) -> answered(state, unknown)
    Ok(held) -> {
      let over = project_team.told(held)
      use <- bool.guard(over == held, #(state, Ok(held)))
      answered(state, over)
    }
  }
}

/// Keeps a record and answers it, or answers that it could not be kept.
fn answered(state: State, team: Team) -> #(State, Result(Team, Nil)) {
  case kept(state, team) {
    Ok(next) -> #(next, Ok(team))
    Error(Nil) -> #(state, Error(Nil))
  }
}

/// Writes a record, and only then has it in memory.
fn kept(state: State, team: Team) -> Result(State, Nil) {
  let path = path_of(state.ports.directory, team.id)

  // What could not be written did not happen.
  case bootstrap.atomic_write_private(path, project_team.encode(team)) {
    Ok(Nil) ->
      Ok(State(..state, teams: dict.insert(state.teams, team.id, team)))
    Error(reason) -> {
      warn(state, "project.team_unwritten", team, reason)
      Error(Nil)
    }
  }
}

/// Counts the tokens of everybody who works. A count that can't be had changes nothing,
/// and the next round asks again.
fn count(state: State) -> State {
  use state, team <- list.fold(dict.values(state.teams), state)
  let counted =
    list.fold(project_team.working(team), team, fn(team, found) {
      // Whoever is asked about here works, and the type can't say so.
      let used = case { found.1 }.work {
        project_team.Working(project:) -> state.ports.used(project)
        project_team.Unmade | project_team.Spent | project_team.Stopped ->
          Error("it does not work")
      }

      result.map(used, project_team.measured(team, found.0, _))
      |> result.unwrap(team)
    })

  // Most counts change nothing, and write nothing.
  use <- bool.guard(counted == team, state)
  kept(state, counted) |> result.unwrap(state)
}

/// Sees to it that one step is on its way.
fn stepping(state: State) -> State {
  // A second one would never end either.
  case state.pace {
    Stepping -> state
    Resting -> {
      process.send(state.inbox, Advance)
      State(..state, pace: Stepping)
    }
  }
}

/// Does the first thing there is to do for any team. When there is none the process rests
/// until the next round or word.
fn advance(state: State) -> State {
  let state = State(..state, pace: Resting)
  let now = state.ports.now_ms()
  let found =
    dict.values(state.teams)
    |> list.find_map(fn(team) {
      let failed = dict.get(state.failed, team.id) |> result.unwrap([])

      // The first team that has something to do is the one.
      case project_team.next(team, failed, now) {
        project_team.Rest -> Error(Nil)
        step -> Ok(#(team, step))
      }
    })

  // One step, and the next is a message behind whatever came in meanwhile.
  case found {
    Error(Nil) -> state
    Ok(#(team, step)) ->
      case perform(state, team, step) {
        // A record that can't be written would be tried again at once and forever, so the
        // process waits for the next round.
        Error(Nil) -> state
        Ok(next) -> stepping(next)
      }
  }
}

/// Does one step and keeps what came of it. A member that could not be made or stopped is
/// set aside until the next round.
fn perform(
  state: State,
  team: Team,
  step: project_team.Step,
) -> Result(State, Nil) {
  case step {
    project_team.Rest -> Error(Nil)
    project_team.Keep(team: next) -> kept(state, next)
    project_team.Make(place:, member:) ->
      case state.ports.make(team, place, member) {
        Ok(project) -> kept(state, project_team.made(team, place, project))
        Error(reason) -> Ok(set_aside(state, team, place, reason))
      }
    project_team.Stop(place:, member:) ->
      case state.ports.stop(team, place, member) {
        Ok(Nil) -> kept(state, project_team.stopped(team, place))
        Error(reason) -> Ok(set_aside(state, team, place, reason))
      }
  }
}

fn set_aside(state: State, team: Team, place: Int, reason: String) -> State {
  warn(state, "project.team_step_failed", team, reason)
  let failed = dict.get(state.failed, team.id) |> result.unwrap([])
  State(..state, failed: dict.insert(state.failed, team.id, [place, ..failed]))
}

fn warn(state: State, event: String, team: Team, reason: String) -> Nil {
  log.warn(state.ports.logger, event, [
    field.ident(key: "team", value: team.id),
    field.text(key: "reason", value: reason),
  ])
}

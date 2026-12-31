//// The process that keeps the teams, over real files and a daemon that is made up
//// (protocol-change/166). Its rules are tested in `project_team_test`. Here it is what a
//// process adds: the order of the two words, what is on disk when an answer goes out,
//// a failed step that is tried again, and a start over the files of an earlier one.

import client/daemon/project_teams.{type Ports, Ports}
import client/internal/ffi_os
import client/project_team.{
  type Team, Ended, Going, Member, Stopped, Team, TimeRanOut, ToldTo, Unmade,
  Working,
}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import simplifile
import telemetry/log
import weft/poll

type Did {
  Made(place: Int)
  Put(place: Int)
}

fn scratch() -> String {
  let assert Ok(root) = simplifile.current_directory() as "there is a directory"
  let here =
    root <> "/build/teams-" <> int.to_string(ffi_os.unique_positive_integer())

  // The number is new in this run only, and an earlier run may have left its teams here.
  let _ = simplifile.delete(here)
  let assert Ok(Nil) = simplifile.create_directory_all(here)
    as "the scratch is made"
  here
}

fn digest() -> String {
  string.repeat("a", 64)
}

fn team() -> Team {
  let member = fn(name) {
    Member(name:, job: "work", tokens: 100, work: Unmade)
  }
  Team(
    id: project_team.id_of("p-1", "room", digest()),
    project: "p-1",
    source: "room",
    team: digest(),
    proposer: "ada-bot",
    until_ms: 1_000_000,
    stage: Going,
    members: [member("ada-bot-a"), member("ada-bot-b")],
  )
}

fn ports(directory: String, did: Subject(Did)) -> Ports {
  Ports(
    now_ms: fn() { 1000 },
    directory:,
    make: fn(_, place, _) {
      process.send(did, Made(place))
      Ok("p-m" <> int.to_string(place))
    },
    stop: fn(_, place, _) {
      process.send(did, Put(place))
      Ok(Nil)
    },
    used: fn(_) { Ok(0) },
    logger: log.discard(),
  )
}

fn started(ports: Ports) -> project_teams.Teams {
  let assert Ok(teams) = project_teams.start(ports) as "the process starts"
  teams
}

fn until(directory: String, ready: fn(Team) -> Bool) -> Team {
  let outcome =
    poll.until(within: 8000, every: 20, attempt: fn() {
      case project_teams.read(directory, team().id) {
        Ok(Some(team)) ->
          case ready(team) {
            True -> poll.Done(team)
            False -> poll.Retry
          }
        Ok(None) | Error(_) -> poll.Retry
      }
    })
  let assert poll.Answered(team) = outcome as "the record gets there"
  team
}

fn works(team: Team) -> List(project_team.Work) {
  list.map(team.members, fn(member) { member.work })
}

fn drained(did: Subject(Did)) -> List(Did) {
  case process.receive(did, 0) {
    Ok(one) -> [one, ..drained(did)]
    Error(Nil) -> []
  }
}

fn end(teams: project_teams.Teams) -> Result(Team, Nil) {
  project_teams.end(teams, project: "p-1", source: "room", team: digest())
}

pub fn a_team_is_made_once_and_ended_once_test() {
  let directory = scratch()
  let did = process.new_subject()
  let teams = started(ports(directory, did))
  assert project_teams.create(teams, team()) == Ok(team())

  // The answer went out over a record that was already there.
  assert result.is_ok(project_teams.read(directory, team().id))
  let _ =
    until(directory, fn(team) {
      works(team) == [Working("p-m0"), Working("p-m1")]
    })

  // A repeat is answered with the record and makes nobody.
  let assert Ok(held) = project_teams.create(teams, team()) as "it is held"
  assert works(held) == [Working("p-m0"), Working("p-m1")]
  let assert Ok(told) = end(teams) as "the end is taken"
  assert told.stage != Going
  let ended = until(directory, fn(team) { team.stage == Ended(ToldTo) })
  assert works(ended) == [Stopped, Stopped]
  assert drained(did) == [Made(0), Made(1), Put(0), Put(1)]

  // Neither word says anything new after that.
  assert project_teams.create(teams, team()) == Ok(ended)
  assert end(teams) == Ok(ended)
  assert project_teams.of_project(teams, "p-1") == Ok([ended])
  assert project_teams.of_project(teams, "p-2") == Ok([])
  assert drained(did) == []
}

pub fn an_end_that_comes_first_leaves_nothing_to_make_test() {
  let directory = scratch()
  let did = process.new_subject()
  let teams = started(ports(directory, did))
  let assert Ok(ended) = end(teams) as "an unknown team can be ended"
  assert ended.stage == Ended(ToldTo)

  // The list comes late, and after a restart later still.
  assert project_teams.create(teams, team()) == Ok(ended)
  let again = started(ports(directory, did))
  assert project_teams.create(again, team()) == Ok(ended)
  process.sleep(50)
  assert drained(did) == []
}

// A member that can't be made does not hold up the other, and the next round has it.
pub fn a_step_that_failed_is_tried_in_the_next_round_test() {
  let directory = scratch()
  let did = process.new_subject()
  let open = directory <> "/open"
  let good = ports(directory, did)
  let teams =
    started(
      Ports(..good, make: fn(team, place, member) {
        case place, simplifile.is_file(open) {
          0, Ok(False) -> Error("not yet")
          _, _ -> good.make(team, place, member)
        }
      }),
    )
  assert result.is_ok(project_teams.create(teams, team()))
  let _ =
    until(directory, fn(team) { works(team) == [Unmade, Working("p-m1")] })
  let assert Ok(Nil) = simplifile.write(open, "") as "the way is open"
  let _ =
    until(directory, fn(team) {
      works(team) == [Working("p-m0"), Working("p-m1")]
    })
  Nil
}

// The daemon died with an end half done. The next one finishes it, and takes a member
// for stopped only when it has stopped it.
pub fn a_start_finishes_what_the_last_one_began_test() {
  let directory = scratch()
  let did = process.new_subject()
  let half =
    project_team.made(team(), 0, "p-m0")
    |> project_team.told
    |> project_team.stopped(1)
  let assert Ok(Nil) =
    simplifile.write(
      directory <> "/" <> half.id <> ".json",
      project_team.encode(half),
    )
    as "the record of the last one is there"
  let _ = started(ports(directory, did))
  let _ = until(directory, fn(team) { team.stage == Ended(ToldTo) })
  assert drained(did) == [Put(0)]
}

pub fn a_team_out_of_time_or_tokens_is_stopped_test() {
  let directory = scratch()
  let did = process.new_subject()
  let teams =
    started(
      Ports(..ports(directory, did), used: fn(project) {
        case project {
          "p-m0" -> Ok(100)
          _ -> Error("no count today")
        }
      }),
    )
  assert result.is_ok(project_teams.create(teams, team()))

  // The one is over its limit at the next count. The other can't be counted, and stays.
  let _ =
    until(directory, fn(team) { works(team) == [Stopped, Working("p-m1")] })

  // The clock of a later start stands behind the end.
  let _ = started(Ports(..ports(directory, did), now_ms: fn() { 1_000_000 }))
  let ended = until(directory, fn(team) { team.stage == Ended(TimeRanOut) })
  assert works(ended) == [Stopped, Stopped]
}

// The file might have said that the team is over, so nothing is said or made for it.
pub fn a_record_that_cannot_be_read_stops_everything_about_it_test() {
  let directory = scratch()
  let did = process.new_subject()
  let path = directory <> "/" <> team().id <> ".json"
  let assert Ok(Nil) = simplifile.write(path, "{") as "the file is damaged"
  assert result.is_error(project_teams.read(directory, team().id))
  let teams = started(ports(directory, did))
  assert project_teams.create(teams, team()) == Error(Nil)
  assert end(teams) == Error(Nil)
  assert simplifile.read(path) == Ok("{")

  // Another team's file under this name says nothing about this one.
  let other = Team(..team(), id: string.repeat("b", 64))
  let assert Ok(Nil) = simplifile.write(path, project_team.encode(other))
    as "the file is another's"
  assert result.is_error(project_teams.read(directory, team().id))
  process.sleep(50)
  assert drained(did) == []
}

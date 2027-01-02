//// The rules of a team (protocol-change/166), by example and by generated histories.
////
//// The histories drive the record the way `client/daemon/project_teams` does, against a
//// small world that says whose project runs. A step may succeed, fail, or succeed and
//// have the daemon die before the result is written. After each event the world is held
//// against what the owner was promised: nobody is made once the team is over, nobody is
//// made in two places, and an ended team has nobody at work.

import client/project_sources.{type Relay, Relay}
import client/project_team.{
  type Asking, type Team, Asking, Ended, Ending, Going, Spent, Stopped, Team,
  TimeRanOut, ToldTo, Unmade, Wanted, Working,
}
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/model
import qcheck

const now = 1_800_000_000_000

const hour = 3_600_000

fn relay() -> Relay {
  Relay(
    name: "room",
    workspace: "/work/repo",
    principal: Some("bridge"),
    allow: ["ada"],
    bots: ["linter"],
    account: "ada-bot",
    replies: project_sources.RepliesWait,
    share: None,
    overheard: project_sources.LeavesOverheard,
    starts: project_sources.StartsWait,
    checker: Some(["/bin/check"]),
    team_size: 2,
  )
}

fn asking() -> Asking {
  Asking(
    source: "room",
    team: string.repeat("a", 64),
    proposer: "ada-bot",
    until_ms: now + hour,
    members: [
      Wanted("ada-bot-test-7f3a", "write the tests", 100),
      Wanted("ada-bot-fix-7f3a", "fix the bug", 200),
    ],
    proof: "",
  )
}

fn team() -> Team {
  let assert Ok(team) = project_team.asked("p-1", relay(), asking(), now)
    as "the fixture is a team the owner allows"
  team
}

pub fn a_team_is_taken_only_within_the_owners_table_test() {
  let made = team()
  assert made.stage == Going
  assert list.map(made.members, fn(member) { member.work }) == [Unmade, Unmade]

  let refused = fn(asking) {
    let assert Error(words) = project_team.asked("p-1", relay(), asking, now)
      as "the team is refused"
    words
  }
  let with = fn(members) { Asking(..asking(), members:) }
  let one = Wanted("ada-bot-a", "work", 1)

  // Nobody, too many, two of a name, and a name that is not the proposer's to give.
  assert string.contains(refused(with([])), "1 to 2 members")
  assert string.contains(
    refused(
      with([
        one,
        Wanted(..one, name: "ada-bot-b"),
        Wanted(..one, name: "ada-bot-c"),
      ]),
    ),
    "1 to 2 members",
  )
  assert string.contains(refused(with([one, one])), "one name")
  assert string.contains(
    refused(with([Wanted(..one, name: "grace-bot-a")])),
    "begins with its proposer's",
  )
  assert string.contains(
    refused(with([Wanted(..one, name: "ada-bot-")])),
    "begins with",
  )

  // A job and a limit that say nothing are no job and no limit.
  assert string.contains(refused(with([Wanted(..one, job: "  ")])), "job")
  assert string.contains(
    refused(with([Wanted(..one, job: string.repeat("x", 4001))])),
    "job",
  )
  assert string.contains(refused(with([Wanted(..one, tokens: 0)])), "tokens")
  assert string.contains(
    refused(with([Wanted(..one, tokens: project_team.max_tokens + 1)])),
    "tokens",
  )

  // The time has an end that is ahead, and not far.
  assert string.contains(refused(Asking(..asking(), until_ms: now)), "over")
  assert string.contains(
    refused(Asking(..asking(), until_ms: now + project_team.max_life_ms + 1)),
    "31 days",
  )
  assert string.contains(refused(Asking(..asking(), team: "AB")), "64")
  assert string.contains(
    refused(Asking(..asking(), proposer: "grace-bot")),
    "own account",
  )

  // Without the owner's word in the table there are no teams at all.
  let assert Error(words) =
    project_team.asked("p-1", Relay(..relay(), team_size: 0), asking(), now)
    as "the table allows none"
  assert string.contains(words, "team_size")
}

// A member hears its proposer and its teammates, at a relay whose name no other project
// has, and holds nothing else of the owner's sources.
pub fn a_member_has_its_own_relay_and_no_more_test() {
  let rule = fn(source) {
    project_sources.Rule(
      name: "urgent-" <> source,
      source:,
      mode: model.Auto,
      matches: ["urgent"],
      approvals: model.ApprovalsNotGranted,
      senders: [],
      from: [],
    )
  }
  let sources =
    project_sources.Sources(
      ..project_sources.none,
      relays: [
        Relay(..relay(), starts: project_sources.StartsOpen),
        Relay(..relay(), name: "other"),
      ],
      rules: [
        project_sources.Rule(
          ..rule("room"),
          name: "a-few",
          mode: model.Limited,
          from: ["linter"],
        ),
        rule("room"),
        rule("other"),
      ],
    )
  let theirs = project_team.sources_for(sources, team(), 1, "/state/team-x-1")
  let assert [own] = theirs.relays as "a member has one relay"
  assert own.name == project_team.relay_name(team().id, 1)
  assert own.workspace == "/state/team-x-1"
  assert own.account == "ada-bot-fix-7f3a"
  assert own.bots == ["ada-bot", "ada-bot-test-7f3a", "linter"]
  assert own.allow == ["ada"]

  // A member asks for no team of its own, whatever its proposer may.
  assert own.team_size == 0

  // Nor does it have a day of its own under `limited`, or start on a teammate's word.
  assert own.starts == project_sources.StartsGo
  assert list.map(theirs.rules, fn(rule) { #(rule.name, rule.source) })
    == [#("urgent-room", own.name)]
  assert theirs.github == None

  // A table that names the relay no more leaves the member with nobody to hear.
  let gone = project_sources.Sources(..sources, relays: [])
  assert project_team.sources_for(gone, team(), 1, "/x").relays == []
}

pub fn a_checkout_says_whose_it_is_and_a_folder_of_the_owners_does_not_test() {
  let id = team().id
  let name = project_team.checkout_name(id, 3)
  assert project_team.standing("/state/projects/p-1/tickets/" <> name)
    == Some(#(id, 3))
  assert project_team.standing("/home/ada/team-tools") == None
  assert project_team.standing("/home/ada/team-tools-1") == None
  assert project_team.standing("/home/ada/repo") == None
  assert project_team.standing("/x/" <> name <> "-2") == None
}

pub fn a_member_runs_while_its_team_does_and_it_has_tokens_test() {
  let runs = fn(team, at) { result.is_ok(project_team.may_run(team, 0, at)) }
  let going = project_team.made(team(), 0, "p-9")
  assert runs(team(), now)
  assert runs(going, now)

  // The clock is enough, before anybody wrote that the time ran out.
  assert !runs(going, now + hour)
  assert !runs(project_team.told(going), now)
  assert !runs(Team(..going, stage: Ended(ToldTo)), now)
  assert !runs(project_team.measured(going, 0, 100), now)
  assert !runs(project_team.stopped(going, 0), now)
  assert result.is_error(project_team.may_run(going, 2, now))
}

pub fn a_file_of_another_build_is_no_team_test() {
  let text = project_team.encode(team())
  let read = fn(text) { json.parse(text, project_team.decoder()) }
  assert read(text) == Ok(team())
  assert result.is_error(read(string.replace(text, "\"v\":1", "\"v\":2")))
  assert result.is_error(read(string.replace(text, "going", "resting")))

  // An end without its reason, and a reason without its end.
  assert result.is_error(read(string.replace(text, "going", "ended")))
  assert result.is_error(
    read(string.replace(text, "\"why\":null", "\"why\":\"told\"")),
  )
  assert result.is_error(read(string.replace(text, "unmade", "working")))
}

// --- histories -----------------------------------------------------------------------

/// What can happen to a team between two looks at it.
type Event {
  /// The daemon does what is next, and it works.
  StepWorks

  /// It does not.
  StepFails

  /// It works, and the daemon dies before that is on disk.
  StepWorksUnseen

  /// A new round begins, with what everybody has used by now.
  Round(used: Int)

  /// The relay or the owner says that it is over.
  EndSaid

  /// Time passes.
  Wait(ms: Int)
}

/// The daemon's record, what it holds in memory only, and the world.
type World {
  World(
    team: Team,
    failed: List(Int),
    now: Int,
    /// Whose project has an actor, by place.
    running: Dict(Int, String),
    /// How often each was made without being there.
    started: Dict(Int, Int),
    /// Set once the end was written.
    over: Option,
  )
}

type Option {
  NotOver
  Over
}

fn step(world: World, outcome: Event) -> World {
  let next = project_team.next(world.team, world.failed, world.now)
  let failing = fn(place) { World(..world, failed: [place, ..world.failed]) }
  case next, outcome {
    project_team.Rest, _ -> world

    // A record that was not written leaves the old one.
    project_team.Keep(_), StepFails -> world
    project_team.Keep(team:), _ -> World(..world, team:)
    project_team.Make(place:, ..), StepFails -> failing(place)
    project_team.Stop(place:, ..), StepFails -> failing(place)
    project_team.Make(place:, ..), _ -> {
      // What `make_member` starts it starts behind `may_run`.
      let allowed = project_team.may_run(world.team, place, world.now)
      let made = "p-" <> int.to_string(place)
      let started = case dict.has_key(world.running, place) {
        True -> world.started
        False ->
          dict.upsert(world.started, place, fn(count) {
            option.unwrap(count, 0) + 1
          })
      }
      case allowed {
        Error(_) -> failing(place)
        Ok(Nil) -> {
          let after =
            World(
              ..world,
              started:,
              running: dict.insert(world.running, place, made),
            )
          case outcome {
            StepWorksUnseen -> World(..after, failed: [])
            _ ->
              World(..after, team: project_team.made(world.team, place, made))
          }
        }
      }
    }
    project_team.Stop(place:, ..), _ -> {
      let after = World(..world, running: dict.delete(world.running, place))
      case outcome {
        StepWorksUnseen -> World(..after, failed: [])
        _ -> World(..after, team: project_team.stopped(world.team, place))
      }
    }
  }
}

fn apply(world: World, event: Event) -> World {
  case event {
    StepWorks | StepFails | StepWorksUnseen -> step(world, event)
    Wait(ms:) -> World(..world, now: world.now + ms)
    EndSaid -> World(..world, team: project_team.told(world.team), over: Over)
    Round(used:) ->
      World(
        ..world,
        failed: [],
        team: list.fold(
          project_team.working(world.team),
          world.team,
          fn(team, found) { project_team.measured(team, found.0, used) },
        ),
      )
  }
}

/// Everything the owner was promised about the world as it stands.
fn holds(before: World, after: World) -> Nil {
  let fresh =
    list.filter(dict.keys(after.running), fn(place) {
      !dict.has_key(before.running, place)
    })

  // Nobody is made after the end was said or its time came.
  let is_over = before.over == Over || before.now >= before.team.until_ms
  assert !{ is_over && fresh != [] }

  // Nobody whose tokens are used, or who was stopped, is made again.
  assert list.all(fresh, fn(place) {
    let assert Ok(member) = list.first(list.drop(before.team.members, place))
      as "a place has a member"
    member.work == Unmade
  })

  // An ended team has nobody at work, and its record never says anything else again.
  case after.team.stage {
    Ended(_) -> {
      assert dict.is_empty(after.running)
    }
    Going | Ending(_) -> Nil
  }
  case before.team.stage {
    Ended(_) -> {
      assert after.team == before.team
    }
    Ending(_) -> {
      assert after.team.stage != Going
    }
    Going -> Nil
  }

  // What is written is read back as it was.
  assert json.parse(project_team.encode(after.team), project_team.decoder())
    == Ok(after.team)
}

fn events() -> qcheck.Generator(List(Event)) {
  qcheck.from_weighted_generators(#(6, qcheck.return(StepWorks)), [
    #(2, qcheck.return(StepFails)),
    #(2, qcheck.return(StepWorksUnseen)),
    #(3, qcheck.map(qcheck.bounded_int(0, 250), Round)),
    #(1, qcheck.return(EndSaid)),
    #(1, qcheck.map(qcheck.bounded_int(0, hour), Wait)),
  ])
  |> qcheck.generic_list(qcheck.bounded_int(0, 40))
}

fn config(seed: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(2000)
  |> qcheck.with_seed(qcheck.seed(seed))
}

fn new_world() -> World {
  World(
    team: team(),
    failed: [],
    now:,
    running: dict.new(),
    started: dict.new(),
    over: NotOver,
  )
}

pub fn no_history_breaks_a_promise_and_every_end_is_reached_test() {
  use history <- qcheck.run(config(166), events())
  let last =
    list.fold(history, new_world(), fn(world, event) {
      let next = apply(world, event)
      holds(world, next)
      next
    })

  // From wherever that left it, a word and steps that work end everybody. Five are
  // enough: the reason, two members, the end, and a rest.
  let done =
    list.repeat(StepWorks, 5)
    |> list.fold(last |> apply(EndSaid) |> apply(Round(0)), apply)
  let assert Ended(why:) = done.team.stage as "the team ends"
  assert why == ToldTo || why == TimeRanOut
  assert dict.is_empty(done.running)
  assert list.all(done.team.members, fn(member) { member.work == Stopped })
}

// One who has used up its tokens is stopped, and the other goes on.
pub fn a_member_out_of_tokens_is_stopped_alone_test() {
  let world =
    [StepWorks, StepWorks, Round(150), StepWorks, Round(150), StepWorks]
    |> list.fold(new_world(), apply)
  assert list.map(world.team.members, fn(member) { member.work })
    == [Stopped, Working("p-1")]
  assert world.team.stage == Going
  assert dict.keys(world.running) == [1]

  // The mark is written before the stop, so a crash between the two forgets neither.
  let marked =
    [StepWorks, StepWorks, Round(150)] |> list.fold(new_world(), apply)
  assert list.map(marked.team.members, fn(member) { member.work })
    == [Spent, Working("p-1")]
}

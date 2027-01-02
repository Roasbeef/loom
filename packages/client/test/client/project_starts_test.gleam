//// What a project's router starts in a room, as a value (protocol-change/160):
//// the rules on starting, what a relay's reports can do in any order, and the
//// snapshot. The project simulation runs the same against a relay and an actor
//// that die.

import client/project_records.{DiscardReply, SendReply}
import client/project_relay_outbox.{Id, NewThread, Outbox}
import client/project_sources
import client/project_starts.{
  AtItsLimit, HandOff, HasEnded, Held, IsAccepted, IsPaused, IsPosted,
  NobodyByThatName, NotKnown, NotLetThere, NothingNew, Over, Part, Post, Team,
  Thread, Told, TooMuchWaits, Untold, WasClosed, WasDeclined, WasDone,
  WasRefused,
}
import core/json
import gleam/int
import gleam/json as wire
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/model
import project/state
import qcheck

const reports_seed = 16_001

const cases = 400

fn room(starts: project_sources.RelayStarts) -> project_sources.Relay {
  project_sources.Relay(
    name: "room",
    workspace: "/work/a",
    principal: None,
    allow: ["ada"],
    bots: ["build-agent"],
    account: "loom-bot",
    replies: project_sources.RepliesWait,
    share: Some("The state of open work."),
    starts:,
    overheard: project_sources.LeavesOverheard,
    checker: None,
    team_size: 0,
  )
}

fn post(id: String) -> project_starts.Post {
  Post(
    id:,
    kind: HandOff("build-agent"),
    title: "Look at CI",
    text: "It is red on main.",
    about: Some("42"),
  )
}

fn no_project() -> state.State {
  state.start(state.Config(
    project: model.ProjectId("p"),
    workspace: "w",
    max_workers: 2,
    queue_limit: 4,
    attention_limit: 3,
    policy_version: "v1",
  ))
}

// One start, let go.
fn sent() -> List(project_starts.Started) {
  let assert Ok(#("room", _, started)) =
    project_starts.written([], post("p-1"), "room", "k", 5)
    |> project_starts.released("k")
    as "it waited under its key"
  started
}

fn outcomes() -> List(project_starts.Outcome) {
  [
    IsPosted,
    IsAccepted,
    HasEnded(WasDone),
    HasEnded(WasClosed),
    HasEnded(WasDeclined),
    ..list.map(
      [AtItsLimit, TooMuchWaits, IsPaused, NobodyByThatName, NotLetThere],
      fn(reason) { HasEnded(WasRefused(reason)) },
    )
  ]
}

// --- who and how much --------------------------------------------------------

pub fn only_what_the_owners_table_allows_is_started_test() {
  let tries = fn(starts, kind) {
    project_starts.startable([], room(starts), kind, "t", "x") |> result.is_ok
  }
  let ruled = [project_sources.StartsWait, project_sources.StartsGo]
  list.each(ruled, fn(starts) {
    assert tries(starts, Thread(None))
    assert tries(starts, Thread(Some("ada")))
    assert tries(starts, Thread(Some("build-agent")))
    assert tries(starts, HandOff("build-agent"))
    assert !tries(starts, Thread(Some("mallory")))
    assert !tries(starts, HandOff("mallory"))

    // A person is asked in a thread, and is never handed work.
    assert !tries(starts, HandOff("ada"))
  })
  assert !tries(project_sources.StartsNothing, Thread(None))
}

// A team is asked for only where the owner said how many it may have.
pub fn a_team_is_no_bigger_than_the_owners_table_says_test() {
  let tries = fn(size, asked) {
    let relay =
      project_sources.Relay(..room(project_sources.StartsWait), team_size: size)
    project_starts.startable([], relay, team_of(asked), "t", "x")
    |> result.is_ok
  }
  assert !tries(0, 1)
  assert tries(2, 1)
  assert tries(2, 2)
  assert !tries(2, 3)
}

fn team_of(size: Int) -> project_starts.Kind {
  Team(24, list.repeat(Part("docs", "write \"the\" notes", 1000), size))
}

pub fn words_are_bounded_and_a_title_is_one_line_test() {
  let tries = fn(title, text) {
    let relay = room(project_sources.StartsGo)
    project_starts.startable([], relay, Thread(None), title, text)
    |> result.is_ok
  }
  assert tries(string.repeat("a", 120), string.repeat("b", 4000))
  assert !tries(string.repeat("a", 121), "x")
  assert !tries("t", string.repeat("b", 4001))
  assert !tries(" ", "x")
  assert !tries("t", " \n")
  assert !tries("one\ntwo", "x")
}

// Only what waits for the owner is counted. What went out is the room's to bound.
pub fn five_wait_and_no_more_test() {
  let held =
    list.fold(["1", "2", "3", "4", "5"], [], fn(started, id) {
      project_starts.written(started, post(id), "room", id, 5)
    })
  let more = fn(started, starts) {
    project_starts.startable(started, room(starts), Thread(None), "t", "x")
    |> result.is_ok
  }
  assert !more(held, project_sources.StartsWait)
  assert more(held, project_sources.StartsGo)
  assert more(project_starts.dropped(held, "3"), project_sources.StartsWait)
}

// A run that has read somebody else's words starts one only under `open`, never a team,
// and only while the day has room. Another relay's starts and yesterday's don't count.
pub fn a_run_that_heard_others_starts_only_where_it_is_open_test() {
  let now = 100_000_000_000
  let day = 86_400_000
  let tries = fn(started, starts, kind) {
    project_starts.open_to_others(started, room(starts), kind, now)
    |> result.is_ok
  }
  let closed = [
    project_sources.StartsNothing,
    project_sources.StartsWait,
    project_sources.StartsGo,
  ]
  list.each(closed, fn(starts) {
    assert !tries([], starts, Thread(Some("ada")))
  })
  assert tries([], project_sources.StartsOpen, Thread(Some("ada")))
  assert tries([], project_sources.StartsOpen, HandOff("build-agent"))
  assert !tries([], project_sources.StartsOpen, team_of(1))

  // The whole room is nobody on the lists.
  assert !tries([], project_sources.StartsOpen, Thread(None))

  let made = fn(count, source, at_ms) {
    list.repeat(Nil, count)
    |> list.index_map(fn(_, index) { int.to_string(index) })
    |> list.fold([], fn(started, id) {
      project_starts.written(started, post(id), source, id, at_ms)
    })
  }
  let open = fn(started) {
    tries(started, project_sources.StartsOpen, Thread(Some("ada")))
  }
  let most = project_starts.max_open_a_day
  assert open(made(most - 1, "room", now))
  assert !open(made(most, "room", now))
  assert open(made(most, "other", now))
  assert open(made(most, "room", now - day))
}

// --- what a relay reports ----------------------------------------------------

// Whatever a relay says, in whatever order and however often, a start only goes
// forward, the first end stands, and the router hears of one end.
pub fn reports_only_move_a_start_forward_test() {
  use reports <- qcheck.run(
    qcheck.default_config()
      |> qcheck.with_test_count(cases)
      |> qcheck.with_seed(qcheck.seed(reports_seed)),
    qcheck.generic_list(qcheck.bounded_int(0, 9), qcheck.bounded_int(0, 12)),
  )
  let said =
    list.filter_map(reports, fn(index) {
      list.drop(outcomes(), index) |> list.first
    })
  let after =
    list.fold(said, sent(), fn(started, outcome) {
      let moved = project_starts.moved(started, "room", "p-1", outcome, None)
      case moved {
        Ok(next) -> {
          assert project_starts.moved(next, "room", "p-1", outcome, None)
            == Error(NothingNew)
          next
        }
        Error(why) -> {
          assert why == NothingNew
          started
        }
      }
    })

  let first_end =
    list.find_map(said, fn(outcome) {
      case outcome {
        HasEnded(ending:) -> Ok(ending)
        IsPosted | IsAccepted -> Error(Nil)
      }
    })
  let assert [start] = after as "there is one start"
  case first_end {
    Ok(ending) -> {
      assert start.stage == Over(ending, Untold)
      assert project_starts.untold(after) == [start]
      let told = project_starts.told(after, ["p-1"])
      assert project_starts.untold(told) == []
      assert list.map(told, fn(each) { each.stage }) == [Over(ending, Told)]
    }
    Error(Nil) -> {
      assert project_starts.untold(after) == []
    }
  }
}

pub fn a_relay_reports_only_on_what_it_was_given_test() {
  let held = project_starts.written([], post("p-1"), "room", "k", 5)
  let says = fn(started, source, id) {
    project_starts.moved(started, source, id, IsPosted, None)
  }
  assert says(held, "room", "p-1") == Error(NotKnown)
  assert says(project_starts.dropped(held, "k"), "room", "p-1")
    == Error(NotKnown)
  assert says(sent(), "forum", "p-1") == Error(NotKnown)
  assert says(sent(), "room", "p-2") == Error(NotKnown)
  assert result.is_ok(says(sent(), "room", "p-1"))
}

// Only the one it was meant for is taken as answering, and only once it is out.
pub fn the_answer_comes_from_whom_it_was_meant_for_test() {
  let answers = project_starts.is_the_answer
  assert answers(sent(), "room", "p-1", "build-agent")
  assert !answers(sent(), "room", "p-1", "ada")
  assert !answers(sent(), "forum", "p-1", "build-agent")
  let held = project_starts.written([], post("p-1"), "room", "k", 5)
  assert !answers(held, "room", "p-1", "build-agent")
  let to_all = Post(..post("p-1"), kind: Thread(None))
  let assert Ok(#(_, _, open)) =
    project_starts.written([], to_all, "room", "k", 5)
    |> project_starts.released("k")
    as "it waited"
  assert !answers(open, "room", "p-1", "ada")
}

// --- the item ----------------------------------------------------------------

// What the owner lets go is one item, and what they drop is none.
pub fn a_start_is_an_item_once_it_is_let_go_test() {
  let started = project_starts.written([], post("p-1"), "room", "k", 5)
  let outbox = Outbox(..project_relay_outbox.empty, started:)
  let ruled = fn(ruling) {
    project_relay_outbox.settled(outbox, no_project(), "k", ruling, 9, 7)
  }
  assert ruled(DiscardReply).items == []
  let out = ruled(SendReply)
  let assert [item] = out.items as "there is one item"
  assert item == NewThread(Id(9, 0), 7, "room", post("p-1"))
  assert project_relay_outbox.item_json(item)
    == json.Object([
      #("id", json.String("9-0")),
      #("kind", json.String("post")),
      #("request_id", json.Null),
      #("thread", json.Null),
      #("at_ms", json.Int(7)),
      #("post", json.String("p-1")),
      #("purpose", json.String("handoff")),
      #("to", json.String("build-agent")),
      #("title", json.String("Look at CI")),
      #("text", json.String("It is red on main.")),
      #("about", json.String("42")),
    ])

  // A second ruling finds nothing that waits.
  assert project_relay_outbox.settled(out, no_project(), "k", SendReply, 10, 8)
    == out

  // A team has its plan beside the words, and nobody's name.
  let asked = Post(..post("p-1"), kind: team_of(1))
  let assert json.Object(fields) =
    project_relay_outbox.item_json(NewThread(Id(9, 0), 7, "room", asked))
    as "an item is an object"
  assert list.key_find(fields, "purpose") == Ok(json.String("team"))
  assert list.key_find(fields, "to") == Ok(json.Null)
  assert list.key_find(fields, "hours") == Ok(json.Int(24))
  assert list.key_find(fields, "members")
    == Ok(
      json.Array([
        json.Object([
          #("part", json.String("docs")),
          #("job", json.String("write \"the\" notes")),
          #("tokens", json.Int(1000)),
        ]),
      ]),
    )

  // Another relay is not shown it.
  let page = project_relay_outbox.page(out, "forum", project_relay_outbox.start)
  assert page.items == []
}

// --- the snapshot ------------------------------------------------------------

pub fn a_snapshot_carries_every_stage_test() {
  let moved = fn(outcome) {
    project_starts.moved(sent(), "room", "p-1", outcome, Some("ada"))
    |> result.unwrap([])
  }
  let held = project_starts.written([], post("p-1"), "room", "k", 5)
  let asked = Post(..post("p-2"), kind: team_of(2))
  let every =
    list.flatten([
      held,
      project_starts.dropped(held, "k"),
      sent(),
      project_starts.heard(sent(), "p-1", "r~room~9"),
      list.flat_map(outcomes(), moved),
      project_starts.told(moved(HasEnded(WasDone)), ["p-1"]),
      project_starts.written([], asked, "room", "k-2", 5),
    ])
  let items = [
    NewThread(Id(9, 0), 7, "room", post("p-1")),
    NewThread(Id(9, 1), 7, "room", asked),
  ]
  let outbox = Outbox(items, [], every)
  let text = wire.to_string(project_relay_outbox.encode(outbox))
  assert wire.parse(text, project_relay_outbox.decoder()) == Ok(outbox)

  // Only one that waits has its text with it.
  let assert [Held(..), ..rest] = list.map(every, fn(start) { start.stage })
    as "the first waits, and so does the team"
  assert list.count(rest, fn(stage) {
      case stage {
        Held(..) -> True
        _ -> False
      }
    })
    == 1
}

pub fn a_record_reads_back_as_it_was_written_test() {
  let records = [
    project_records.StartWritten("room", post("p-1")),
    project_records.StartWritten("room", Post(..post("p-1"), kind: team_of(2))),
    project_records.StartHeard("p-1", "r~room~9"),
    project_records.StartsTold(["p-1", "p-2"]),
    ..list.map(outcomes(), project_records.StartMoved(
      "room",
      "p-1",
      _,
      Some("ada"),
    ))
  ]
  list.each(records, fn(record) {
    assert project_records.decode_line(project_records.encode_record(record))
      == Ok(project_records.Host(record))
  })
}

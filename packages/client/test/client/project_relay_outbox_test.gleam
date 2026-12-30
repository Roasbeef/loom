//// The relays' outbox as a value (protocol-change/157): what a relay that dies at
//// any point ends up having, the bounds on a page and what a snapshot carries.
//// What the actor does with it is in `project_source_test`, and the project
//// simulation runs both together.

import client/project_records.{DiscardReply, SendReply}
import client/project_relay_outbox.{
  type Outbox, About, Declined, Done, Draft, Ended, Id, Item, More, NoMore,
  Outbox, Progress, Reply,
}
import core/json
import gleam/int
import gleam/json as wire
import gleam/list
import gleam/order
import gleam/result
import gleam/string
import project/model
import project/state
import qcheck

const reader_seed = 15_701

const id_seed = 15_702

const page_seed = 15_703

const cases = 400

fn about(source: String) {
  About(source:, request: "1", thread: "t1")
}

fn waits(outbox: Outbox, key: String, source: String) -> Outbox {
  let draft =
    Draft(key:, at_ms: 0, about: about(source), purpose: "", text: key)
  Outbox(..outbox, drafts: [draft, ..outbox.drafts])
}

/// A project that knows none of the messages. A ruling reads it only for the step
/// that an answer makes, and the real actor's tests cover that.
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

// --- a relay that dies ------------------------------------------------------------

/// What the property keeps beside the outbox: the ledger's next line, the relay's
/// cursor and what it stored, and what was let go for it, both newest first.
type World {
  World(
    outbox: Outbox,
    line: Int,
    cursor: project_relay_outbox.Id,
    stored: List(String),
    let_go: List(String),
  )
}

/// One thing that happens. The numbers are any at all, so that a failing list
/// shrinks to the few that matter.
fn happens(world: World, what: #(Int, Int)) -> World {
  let line = world.line + 1
  let world = World(..world, line:)
  let named =
    list.drop(world.outbox.drafts, what.1)
    |> list.first
    |> result.map(fn(draft) { #(draft.key, draft.about.source) })

  case what.0, named {
    0, _ | 1, _ -> {
      let source = case what.1 % 3 {
        0 -> "forum"
        _ -> "room"
      }
      World(
        ..world,
        outbox: waits(world.outbox, "k" <> int.to_string(line), source),
      )
    }
    2, Ok(#(key, source)) | 3, Ok(#(key, source)) ->
      World(
        ..world,
        outbox: project_relay_outbox.settled(
          world.outbox,
          no_project(),
          key,
          SendReply,
          line,
          line,
        ),
        let_go: case source {
          "room" -> [key, ..world.let_go]
          _ -> world.let_go
        },
      )
    4, Ok(#(key, _)) ->
      World(
        ..world,
        outbox: project_relay_outbox.settled(
          world.outbox,
          no_project(),
          key,
          DiscardReply,
          line,
          line,
        ),
      )

    // A relay that dies before it stored the page, and one that did not.
    5, _ -> read(world).0
    6, _ | 7, _ -> store(world)

    // A compaction, which deletes the lines and leaves the document.
    _, _ -> World(..world, outbox: carried(world.outbox))
  }
}

fn read(world: World) -> #(World, project_relay_outbox.Page) {
  let outbox =
    project_relay_outbox.confirmed(world.outbox, "room", world.cursor)
  #(
    World(..world, outbox:),
    project_relay_outbox.page(outbox, "room", world.cursor),
  )
}

fn store(world: World) -> World {
  let #(world, page) = read(world)
  list.fold(page.items, world, fn(world, item) {
    let assert Item(content: Reply(text:, ..), ..) = item
      as "only replies are made"
    World(..world, cursor: item.id, stored: [text, ..world.stored])
  })
}

fn carried(outbox: Outbox) -> Outbox {
  let kept = project_relay_outbox.kept(outbox, 0)
  let text = wire.to_string(project_relay_outbox.encode(kept))
  let assert Ok(back) = wire.parse(text, project_relay_outbox.decoder())
    as "the snapshot reads back"
  assert back == kept
  back
}

pub fn a_relay_stores_what_was_let_go_once_and_in_order_test() {
  use happened <- qcheck.run(
    qcheck.default_config()
      |> qcheck.with_test_count(cases)
      |> qcheck.with_seed(qcheck.seed(reader_seed)),
    qcheck.list_from(qcheck.tuple2(
      qcheck.bounded_int(0, 8),
      qcheck.bounded_int(0, 4),
    )),
  )
  let start =
    World(
      outbox: project_relay_outbox.empty,
      line: 0,
      cursor: project_relay_outbox.start,
      stored: [],
      let_go: [],
    )
  let ended =
    list.fold(happened, start, happens)
    |> fn(world) {
      list.fold(list.repeat(Nil, 10), world, fn(w, _) { store(w) })
    }

  assert ended.stored == ended.let_go
  Nil
}

// --- ids --------------------------------------------------------------------------

pub fn an_id_reads_back_and_keeps_its_order_test() {
  use #(a, b) <- qcheck.run(
    qcheck.default_config()
      |> qcheck.with_test_count(cases)
      |> qcheck.with_seed(qcheck.seed(id_seed)),
    qcheck.tuple2(
      qcheck.tuple2(qcheck.bounded_int(1, 1200), qcheck.bounded_int(0, 12)),
      qcheck.tuple2(qcheck.bounded_int(1, 1200), qcheck.bounded_int(0, 12)),
    ),
  )
  let first = Id(a.0, a.1)
  let second = Id(b.0, b.1)
  assert project_relay_outbox.parse_id(project_relay_outbox.id_text(first))
    == Ok(first)

  // A later line is later whatever its place, and `9` is before `10`.
  let expected = case a.0 == b.0 {
    True -> int.compare(a.1, b.1)
    False -> int.compare(a.0, b.0)
  }
  assert project_relay_outbox.compare(first, second) == expected
  Nil
}

pub fn only_an_id_as_it_was_given_is_one_test() {
  assert project_relay_outbox.parse_id("") == Ok(project_relay_outbox.start)
  list.each(
    ["0", "-", "1", "1-", "-1", "01-0", "1-00", "+1-0", "1--1", "0-0", "1-0-0"],
    fn(text) {
      assert project_relay_outbox.parse_id(text) == Error(Nil) as text
    },
  )
}

// --- a page -----------------------------------------------------------------------

// The longest text the project takes is one whose every character is escaped, and
// it still leaves the reply frame room.
pub fn a_page_always_moves_on_and_always_fits_test() {
  use sizes <- qcheck.run(
    qcheck.default_config()
      |> qcheck.with_test_count(25)
      |> qcheck.with_seed(qcheck.seed(page_seed)),
    qcheck.generic_list(
      qcheck.bounded_int(0, 2730),
      length_from: qcheck.bounded_int(1, 90),
    ),
  )
  let items =
    list.index_map(sizes, fn(size, index) {
      let text = string.repeat("\u{0001}", size)
      assert project_relay_outbox.fits(text)
      Item(Id(index + 1, 0), 0, about("room"), Reply("clarify", text))
    })
  let outbox = Outbox(list.reverse(items), [], [])
  assert pages(outbox, project_relay_outbox.start, []) == items
  Nil
}

fn pages(outbox: Outbox, after, so_far) {
  let page = project_relay_outbox.page(outbox, "room", after)
  let encoded =
    json.Array(list.map(page.items, project_relay_outbox.item_json))
    |> json.to_string
  assert string.byte_size(encoded) < 60_000
  assert list.length(page.items) <= project_relay_outbox.page_items

  let so_far = list.append(so_far, page.items)
  case page.rest {
    NoMore -> so_far
    More -> {
      let assert Ok(last) = list.last(page.items)
        as "a page with more has items"
      pages(outbox, last.id, so_far)
    }
  }
}

pub fn a_text_that_would_not_fit_is_refused_test() {
  assert project_relay_outbox.fits(string.repeat("a", 16_382))
  assert !project_relay_outbox.fits(string.repeat("a", 16_383))
}

// --- a compaction -----------------------------------------------------------------

pub fn what_nobody_reads_for_a_month_is_dropped_test() {
  let item = fn(seq, at_ms, source) {
    Item(Id(seq, 0), at_ms, about(source), Progress(Declined))
  }
  let outbox =
    Outbox(
      [item(4, 90, "room"), item(3, 80, "forum"), item(2, 10, "room")],
      [
        Draft("new", 85, about("room"), "clarify", "a"),
        Draft("old", 5, about("room"), "clarify", "b"),
      ],
      [],
    )
  let kept = project_relay_outbox.kept(outbox, 50)
  assert list.map(kept.items, fn(item) { item.id.seq }) == [4, 3]
  assert list.map(kept.drafts, fn(draft) { draft.key }) == ["new"]
}

// One room that never reads must not push out what another still will.
pub fn each_relay_keeps_its_own_newest_test() {
  let many =
    list.repeat(Nil, project_relay_outbox.max_kept + 5)
    |> list.index_map(fn(_, index) {
      Item(Id(index + 10, 0), 1, about("forum"), Progress(Declined))
    })
    |> list.reverse
  let one = Item(Id(1, 0), 1, about("room"), Progress(Ended("t-1", Done)))
  let kept =
    project_relay_outbox.kept(Outbox(list.append(many, [one]), [], []), 0)
  assert list.length(kept.items) == project_relay_outbox.max_kept + 1
  assert project_relay_outbox.page(kept, "room", project_relay_outbox.start).items
    == [one]
  let assert Ok(newest) = list.first(kept.items) as "the newest item is first"
  assert project_relay_outbox.compare(newest.id, one.id) == order.Gt
}

//// The journal of tool calls: its numbers, its bound and its name.
////
//// The reader outside the daemon tells what it lost from the numbers alone, so the
//// property that matters is that they have no gap of their own and are never given
//// twice, whatever was read, dropped or closed in between. The last test drives
//// random work against a list kept in memory.

import gleam/int
import gleam/list
import gleam/string
import qcheck
import sqlight
import storage/call_journal as journal
import storage/project_ledger
import support/fixtures

const roomy = 1_000_000

fn open_in(name: String) -> #(String, journal.Journal) {
  let path = fixtures.scratch(name) <> "/calls.db"
  #(path, reopen(path, "feed-one"))
}

fn reopen(path: String, feed: String) -> journal.Journal {
  let assert Ok(store) = journal.open(path, feed:) as "the journal opens"
  store
}

fn numbers(store: journal.Journal, after: Int) -> List(Int) {
  let assert Ok(page) = journal.read(store, after:, most_bytes: roomy)
    as "the journal reads"
  list.map(page.records, fn(record) { record.seq })
}

/// A record that takes exactly `size` bytes.
fn sized(size: Int) -> String {
  "\"" <> string.repeat("x", size - 2) <> "\""
}

pub fn records_come_back_in_order_test() {
  let #(_, store) = open_in("calls_order")
  assert journal.append(store, "{\"a\":1}", 10, most_bytes: roomy) == Ok(1)
  assert journal.append(store, "{\"a\":2}", 20, most_bytes: roomy) == Ok(2)

  assert journal.read(store, after: 0, most_bytes: roomy)
    == Ok(journal.Page(
      records: [
        journal.Record(1, 10, "{\"a\":1}"),
        journal.Record(2, 20, "{\"a\":2}"),
      ],
      rest: journal.End,
    ))
  assert numbers(store, 1) == [2]
}

pub fn a_number_is_not_given_again_after_its_record_is_read_test() {
  let #(path, store) = open_in("calls_numbers")
  let assert Ok(1) = journal.append(store, "1", 10, most_bytes: roomy)
  let assert Ok(2) = journal.append(store, "2", 10, most_bytes: roomy)
  assert journal.confirm(store, 2) == Ok(Nil)
  assert numbers(store, 0) == []

  // Neither an empty table nor a restart starts the numbers again.
  let assert Ok(Nil) = journal.close(store)
  let store = reopen(path, "feed-two")
  assert journal.append(store, "3", 10, most_bytes: roomy) == Ok(3)
}

pub fn a_journal_keeps_the_name_it_was_made_with_test() {
  let #(path, store) = open_in("calls_name")
  let assert Ok(Nil) = journal.close(store)
  let assert Ok(head) = journal.head(reopen(path, "feed-two"))
  assert head.feed == "feed-one"
}

pub fn a_full_journal_drops_the_oldest_test() {
  let #(_, store) = open_in("calls_full")
  list.each([1, 2, 3, 4], fn(seq) {
    assert journal.append(store, sized(100), 10, most_bytes: 300) == Ok(seq)
  })
  assert numbers(store, 0) == [2, 3, 4]

  // One that needs the room of two drops two.
  assert journal.append(store, sized(200), 10, most_bytes: 300) == Ok(5)
  assert numbers(store, 0) == [4, 5]
  let assert Ok(head) = journal.head(store)
  assert head.held_bytes == 300
}

pub fn making_room_goes_on_past_one_step_test() {
  let #(_, store) = open_in("calls_steps")
  list.each(list.repeat(Nil, 250), fn(_) {
    let assert Ok(_) = journal.append(store, "1", 10, most_bytes: 250)
  })
  assert journal.append(store, sized(250), 10, most_bytes: 250) == Ok(251)
  assert numbers(store, 0) == [251]
}

pub fn a_record_that_was_not_written_dropped_nothing_test() {
  // The disk refuses the new record after the oldest went to make room for it.
  let #(path, store) = open_in("calls_failed")
  assert journal.append(store, sized(100), 10, most_bytes: 100) == Ok(1)
  let assert Ok(other) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "CREATE TRIGGER full BEFORE INSERT ON call_record
       BEGIN SELECT RAISE(ABORT, 'full'); END",
      on: other,
    )

  let assert Error(journal.Database(_)) =
    journal.append(store, sized(100), 10, most_bytes: 100)
  assert numbers(store, 0) == [1]

  // The number was not used up either, so the reader sees no gap.
  let assert Ok(Nil) = sqlight.exec("DROP TRIGGER full", on: other)
  assert journal.append(store, sized(100), 10, most_bytes: 100) == Ok(2)
}

pub fn a_page_ends_where_it_is_full_test() {
  let #(_, store) = open_in("calls_page")
  list.each([1, 2, 3], fn(_) {
    let assert Ok(_) = journal.append(store, sized(100), 10, most_bytes: roomy)
  })
  let assert Ok(page) = journal.read(store, after: 0, most_bytes: 250)
  assert list.length(page.records) == 2 && page.rest == journal.More

  // One record larger than a page is still given, or nothing after it ever would be.
  let assert Ok(page) = journal.read(store, after: 0, most_bytes: 10)
  assert list.length(page.records) == 1 && page.rest == journal.More
  let assert Ok(page) = journal.read(store, after: 2, most_bytes: 10)
  assert list.length(page.records) == 1 && page.rest == journal.End
}

pub fn what_is_not_a_record_is_refused_test() {
  let #(_, store) = open_in("calls_invalid")
  let refused = fn(text, at_ms) {
    let assert Error(journal.Invalid(_)) =
      journal.append(store, text, at_ms, most_bytes: roomy)
    Nil
  }
  refused("not json", 10)
  refused("1", -1)
  refused(sized(journal.record_limit + 1), 10)
  assert numbers(store, 0) == []
}

pub fn another_database_is_refused_and_left_alone_test() {
  let path = fixtures.scratch("calls_other") <> "/ledger.db"
  let assert Ok(ledger) = project_ledger.open(path)
  let assert Ok(1) = project_ledger.append(ledger, "{}", 1)
  let assert Ok(Nil) = project_ledger.close(ledger)
  assert journal.open(path, feed: "f") == Error(journal.Unsupported)

  // The ledger still opens and holds what it held.
  let assert Ok(ledger) = project_ledger.open(path)
  assert project_ledger.append(ledger, "{}", 2) == Ok(2)

  // A database nobody stamped is refused as well.
  let path = fixtures.scratch("calls_other_plain") <> "/plain.db"
  let assert Ok(connection) = sqlight.open(path)
  let assert Ok(Nil) = sqlight.exec("CREATE TABLE t(a)", on: connection)
  let assert Ok(Nil) = sqlight.close(connection)
  assert journal.open(path, feed: "f") == Error(journal.Unsupported)
}

/// One step of the random work.
type Step {
  Append(size: Int)
  Confirm(back: Int)
  Restart
}

pub fn random_work_agrees_with_a_list_test() {
  let step =
    qcheck.from_generators(qcheck.map(qcheck.bounded_int(3, 60), Append), [
      qcheck.map(qcheck.bounded_int(3, 60), Append),
      qcheck.map(qcheck.bounded_int(0, 4), Confirm),
      qcheck.return(Restart),
    ])
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(60)
    |> qcheck.with_seed(qcheck.seed(159))
  use steps <- qcheck.run(
    config,
    qcheck.generic_list(step, qcheck.bounded_int(1, 25)),
  )

  // The list is what a journal of 200 bytes should hold: number and size, oldest
  // first.
  let #(path, store) = open_in("calls_model")
  let #(_, store, held, _) =
    list.fold(steps, #(path, store, [], 0), fn(world, step) {
      let #(path, store, held, last) = world
      let world = case step {
        Append(size:) -> {
          let seq = last + 1
          assert journal.append(store, sized(size), 1, most_bytes: 200)
            == Ok(seq)
          #(path, store, trimmed(list.append(held, [#(seq, size)])), seq)
        }
        Confirm(back:) -> {
          let through = int.max(last - back, 0)
          assert journal.confirm(store, through) == Ok(Nil)
          #(path, store, list.filter(held, fn(row) { row.0 > through }), last)
        }
        Restart -> {
          let assert Ok(Nil) = journal.close(store)
          #(path, reopen(path, "another"), held, last)
        }
      }

      assert numbers(world.1, 0) == list.map(world.2, fn(row) { row.0 })
      world
    })

  let assert Ok(head) = journal.head(store)
  assert head.held_bytes == int.sum(list.map(held, fn(row) { row.1 }))
  assert head.feed == "feed-one"
  let assert Ok(Nil) = journal.close(store)
  Nil
}

/// Drops from the front until the rest holds at most 200 bytes.
fn trimmed(held: List(#(Int, Int))) -> List(#(Int, Int)) {
  case int.sum(list.map(held, fn(row) { row.1 })) > 200 {
    True -> trimmed(list.drop(held, 1))
    False -> held
  }
}

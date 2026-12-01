//// Coverage checked through `render.parts`, the way a request is built: a part
//// is read, its end is stored, and the parts that remain unread come from
//// `coverage.unread_parts`. Records that render to nothing sit at the start, in
//// the middle and at the end of the lineage, and records are large enough that
//// the lineage splits into several parts. A part cut in the wrong place shows
//// as a record read twice or never.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import insight_support as support
import qcheck
import session_view/insight/coverage
import session_view/insight/progress
import session_view/insight/record.{type Record}
import session_view/insight/render

const sweep_seed = 20_261_170

/// A record of about 1,500 characters that renders, or one that renders to
/// nothing (a message the harness injected).
fn node(i: Int, parent: Int, renders: Bool) -> Record {
  let body = case renders {
    True ->
      record.Responded(
        "note "
          <> int.to_string(i)
          <> " "
          <> string.repeat("alphabetical ", 115),
        [],
        None,
      )
    False ->
      record.Said(record.Unknown(record.InjectedFrame), [
        "[loom] idle heartbeat:",
      ])
  }
  let base = support.at(i, body)

  record.Record(..base, parent: case parent {
    0 -> None
    _ -> Some("e" <> int.to_string(parent))
  })
}

/// A tree whose node i hangs from `parents[i - 1]` (0 is the root) and renders
/// unless `empties` holds i.
fn tree(parents: List(Int), empties: List(Int)) -> List(Record) {
  list.index_map(parents, fn(parent, index) {
    node(index + 1, parent, !list.contains(empties, index + 1))
  })
}

/// The parents of a chain of `length` nodes, each hanging from the one before.
fn chain(length: Int) -> List(Int) {
  list.map(support.upto(length), fn(i) { i - 1 })
}

/// The records from the root to `leaf`, oldest first.
fn lineage_to(nodes: List(Record), leaf: Int) -> List(Record) {
  walk(nodes, list.find(nodes, fn(one) { one.seq == leaf }), [])
}

fn walk(
  nodes: List(Record),
  at: Result(Record, Nil),
  found: List(Record),
) -> List(Record) {
  case at {
    Error(Nil) -> found
    Ok(one) -> {
      let parent = case one.parent {
        Some(id) -> list.find(nodes, fn(other) { other.id == id })
        None -> Error(Nil)
      }

      walk(nodes, parent, [one, ..found])
    }
  }
}

fn ids_of(parts: List(render.Part)) -> List(String) {
  list.flat_map(parts, fn(part) { list.map(part.records, fn(one) { one.id }) })
}

/// The end a stored part leaves: the last record it holds.
fn end_of(
  lineage: List(Record),
  parts: List(render.Part),
) -> Result(progress.End, Nil) {
  use last <- result_try(list.last(parts))
  use held <- result_try(list.last(last.records))
  use one <- result_try(list.find(lineage, fn(each) { each.id == held.id }))

  Ok(progress.End(one.id, one.seq, one.ts))
}

fn result_try(
  value: Result(a, Nil),
  next: fn(a) -> Result(b, Nil),
) -> Result(b, Nil) {
  case value {
    Ok(found) -> next(found)
    Error(Nil) -> Error(Nil)
  }
}

/// Reads the first `count` unread parts of a lineage and stores their end.
fn read_parts(
  stored: progress.Progress,
  lineage: List(Record),
  count: Int,
) -> #(progress.Progress, List(render.Part)) {
  let taken =
    list.take(coverage.unread_parts(lineage, stored, support.sending()), count)

  case end_of(lineage, taken) {
    Error(Nil) -> #(stored, [])
    Ok(end) ->
      case progress.add_end(stored, end) {
        Ok(next) -> #(next, taken)
        Error(_) -> #(stored, [])
      }
  }
}

pub fn parts_of_a_lineage_with_empty_records_at_both_ends_and_between_test() {
  // 1 and 12 render to nothing, as does 6. The rest are about 1,500 characters,
  // so the lineage is more than one part.
  let nodes = tree(chain(12), [1, 6, 12])
  let lineage = lineage_to(nodes, 12)
  let everything = render.parts(lineage, None, support.sending())

  assert list.length(everything) > 1
  assert ids_of(everything)
    == ["e2", "e3", "e4", "e5", "e7", "e8", "e9", "e10", "e11"]

  // After the first part, exactly the rest is unread, and the trailing empty
  // record is not drafted again.
  let #(stored, first) = read_parts(progress.start(), lineage, 1)
  let rest = coverage.unread_parts(lineage, stored, support.sending())

  assert list.length(first) == 1
  assert list.append(ids_of(first), ids_of(rest)) == ids_of(everything)

  // Reading every part leaves nothing to draft.
  let #(stored, _) = read_parts(stored, lineage, 100)

  assert coverage.unread_parts(lineage, stored, support.sending()) == []
}

// On one lineage, reading any number of parts at a time covers each record
// exactly once: what is read and what remains unread are the same records as
// the whole lineage renders, in order, with none twice and none missing.
pub fn reading_parts_in_turn_covers_every_record_once_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(30)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))
  let generator =
    qcheck.tuple3(
      qcheck.bounded_int(1, 16),
      qcheck.generic_list(qcheck.bounded_int(1, 16), qcheck.bounded_int(0, 8)),
      qcheck.generic_list(qcheck.bounded_int(1, 3), qcheck.bounded_int(1, 8)),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(length, empties, counts) = drawn
    let nodes = tree(chain(length), empties)
    let lineage = lineage_to(nodes, length)
    let all = ids_of(render.parts(lineage, None, support.sending()))

    list.fold(counts, #(progress.start(), []), fn(state, count) {
      let #(stored, read) = state
      let #(next, taken) = read_parts(stored, lineage, count)
      let read = list.append(read, ids_of(taken))
      let unread =
        ids_of(coverage.unread_parts(lineage, next, support.sending()))

      assert list.append(read, unread) == all

      #(next, read)
    })

    Nil
  })
}

// Over random trees and navigation, a record that renders is unread or was
// read, and the unread records are always the end of what the lineage renders.
pub fn navigation_through_parts_never_skips_a_record_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(30)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 1))
  let generator =
    qcheck.tuple3(
      qcheck.generic_list(qcheck.bounded_int(0, 30), qcheck.bounded_int(1, 16)),
      qcheck.generic_list(qcheck.bounded_int(1, 16), qcheck.bounded_int(0, 6)),
      qcheck.generic_list(
        qcheck.tuple2(qcheck.bounded_int(0, 30), qcheck.bounded_int(1, 3)),
        qcheck.bounded_int(0, 10),
      ),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(choices, empties, moves) = drawn
    let parents =
      list.index_map(choices, fn(choice, index) { choice % { index + 1 } })
    let nodes = tree(parents, empties)
    let total = list.length(nodes)

    list.fold(moves, #(progress.start(), set.new()), fn(state, move) {
      let #(stored, read) = state
      let #(leaf, count) = move
      let lineage = lineage_to(nodes, 1 + leaf % total)
      let all = ids_of(render.parts(lineage, None, support.sending()))
      let unread =
        ids_of(coverage.unread_parts(lineage, stored, support.sending()))

      // Nothing is skipped, and what is unread ends the rendered lineage.
      list.each(all, fn(id) {
        assert list.contains(unread, id) || set.contains(read, id)
      })
      assert unread == list.drop(all, list.length(all) - list.length(unread))

      let #(next, taken) = read_parts(stored, lineage, count)

      #(next, list.fold(ids_of(taken), read, set.insert))
    })

    Nil
  })
}

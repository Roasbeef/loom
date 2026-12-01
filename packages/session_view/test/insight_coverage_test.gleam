//// Coverage by the ends of stored parts: nothing is skipped after navigation,
//// whichever branch a part was read on.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import insight_support as support
import qcheck
import session_view/insight/brief
import session_view/insight/coverage
import session_view/insight/mask
import session_view/insight/progress
import session_view/insight/record.{type Record}
import session_view/insight/render

const sweep_seed = 20_261_140

fn node(i: Int, parent: Int) -> Record {
  let body = record.Responded("note " <> int.to_string(i), [], None)
  let base = support.at(i, body)

  record.Record(..base, parent: case parent {
    0 -> None
    _ -> Some("e" <> int.to_string(parent))
  })
}

// A tree of nodes 1..n where node i hangs from `parents[i - 1]` (0 = root).
fn tree(parents: List(Int)) -> List(Record) {
  list.index_map(parents, fn(parent, index) { node(index + 1, parent) })
}

// The records from the root to `leaf`, oldest first.
fn lineage_to(nodes: List(Record), leaf: Int) -> List(Record) {
  let by_seq = fn(seq) { list.find(nodes, fn(one) { one.seq == seq }) }

  walk(nodes, by_seq(leaf), [])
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

fn end_of(one: Record) -> progress.End {
  progress.End(one.id, one.seq, one.ts)
}

// Reads the first `count` unread records of a lineage as one part.
fn read_some(
  stored: progress.Progress,
  lineage: List(Record),
  count: Int,
) -> #(progress.Progress, List(Record)) {
  let part = list.take(coverage.unread(lineage, stored), count)

  case list.last(part) {
    Error(Nil) -> #(stored, [])
    Ok(last) ->
      case progress.add_end(stored, end_of(last)) {
        Ok(next) -> #(next, part)
        Error(_) -> #(stored, [])
      }
  }
}

pub fn read_part_of_a_rewind_read_b_return_to_a_skips_nothing_test() {
  // a1 a2 a3 a4 a5, then b6 b7 hanging from a3, then a8 a9 after a5.
  let nodes = tree([0, 1, 2, 3, 4, 3, 6, 5, 8])
  let on_a = lineage_to(nodes, 5)
  let #(stored, first) = read_some(progress.start(), on_a, 5)

  assert list.map(first, fn(one) { one.seq }) == [1, 2, 3, 4, 5]

  // Rewind to a3 and read the other branch. Its part ends at b7.
  let on_b = lineage_to(nodes, 7)

  assert list.map(coverage.unread(on_b, stored), fn(one) { one.seq })
    == [1, 2, 3, 6, 7]

  let #(stored, second) = read_some(stored, on_b, 10)

  assert list.map(second, fn(one) { one.seq }) == [1, 2, 3, 6, 7]

  // Back on A, with two new records after a5: only those are unread.
  let on_a_again = lineage_to(nodes, 9)

  assert list.map(coverage.unread(on_a_again, stored), fn(one) { one.seq })
    == [8, 9]

  // And B continues from b7 with nothing before it unread.
  assert coverage.unread(on_b, stored) == []
}

pub fn a_rewind_into_the_middle_of_a_part_reads_its_records_again_test() {
  let nodes = tree([0, 1, 2, 3, 4])
  let #(stored, _) = read_some(progress.start(), lineage_to(nodes, 5), 5)

  // No end of that part is on the lineage up to a3, so it is read again.
  assert list.map(coverage.unread(lineage_to(nodes, 3), stored), fn(one) {
      one.seq
    })
    == [1, 2, 3]
}

pub fn a_gap_also_ends_its_part_test() {
  let nodes = tree([0, 1, 2, 3])
  let stored =
    progress.Progress(..progress.start(), gaps: [progress.Gap(1, 3, "e3", 0)])

  assert list.map(coverage.unread(lineage_to(nodes, 4), stored), fn(one) {
      one.seq
    })
    == [4]
}

pub fn the_list_of_ends_is_bounded_and_never_drops_one_test() {
  let full =
    list.fold(support.upto(256), progress.start(), fn(stored, i) {
      case
        progress.add_end(stored, progress.End("e" <> int.to_string(i), i, 0))
      {
        Ok(next) -> next
        Error(_) -> stored
      }
    })

  assert list.length(full.ends) == 256
  assert progress.add_end(full, progress.End("e999", 999, 0))
    == Error(progress.EndsFull)

  let assert [first, ..] = full.ends

  assert first.through == "e1"
}

pub fn covered_records_that_nothing_needs_are_not_drafted_test() {
  // A covered person's message is never drafted, so the rendered output holds
  // only what comes after the covered point.
  let records = [
    support.person(1, "Alice", "hello there"),
    support.agent(2, "an agent line"),
    support.person(3, "Alice", "now this"),
  ]
  let parts = render.parts(records, Some(2), mask.default)
  let assert [part] = parts

  assert list.map(part.records, fn(one) { one.id }) == ["e3"]
  // The agent message before it is still remembered as a proposal.
  let assert [only] = part.records

  assert only.before == Some(render.Proposal("e2", "an agent line"))
}

pub fn a_brief_covers_a_point_only_while_it_is_on_the_lineage_test() {
  let one =
    brief.Brief(
      at: 1,
      through: 1,
      where: [],
      decisions: [],
      results: [],
      open: [],
      changes: [],
      covers: None,
      number: 1,
      model: "m",
      since: [],
    )
  let covered = brief.covering(one, brief.Covers("e9", 9, 5))

  assert brief.covers_to(covered, set.from_list(["e9"]))
    == Some(brief.Covers("e9", 9, 5))
  assert brief.covers_to(covered, set.from_list(["e1"])) == None
  assert brief.covers_to(one, set.from_list(["e9"])) == None
}

// Over random trees, random partial reads and random navigation, a record is
// covered only if it was read, and reading the unread records of any lineage
// to the end leaves nothing unread.
pub fn navigation_never_skips_an_unread_record_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(400)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))
  let generator =
    qcheck.tuple2(
      qcheck.generic_list(qcheck.bounded_int(0, 30), qcheck.bounded_int(1, 14)),
      qcheck.generic_list(
        qcheck.tuple2(qcheck.bounded_int(0, 30), qcheck.bounded_int(0, 5)),
        qcheck.bounded_int(0, 10),
      ),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(choices, moves) = drawn
    // Node i hangs from one of the nodes before it, or is a root.
    let parents =
      list.index_map(choices, fn(choice, index) { choice % { index + 1 } })
    let nodes = tree(parents)
    let total = list.length(nodes)

    let final =
      list.fold(moves, #(progress.start(), set.new()), fn(state, move) {
        let #(stored, read) = state
        let #(leaf, count) = move
        let lineage = lineage_to(nodes, 1 + leaf % total)

        // Every record the stored ends cover on this lineage was read.
        list.each(lineage, fn(one) {
          case coverage.covered_through(lineage, progress.all_ends(stored)) {
            Some(seq) if one.seq <= seq -> {
              assert set.contains(read, one.id)
            }
            _ -> Nil
          }
        })

        let #(stored, part) = read_some(stored, lineage, count)

        #(
          stored,
          list.fold(part, read, fn(seen, one) { set.insert(seen, one.id) }),
        )
      })
    let #(stored, read) = final

    // Reading each leaf in turn to the end leaves nothing unread on it.
    list.fold(support.upto(total), #(stored, read), fn(state, leaf) {
      let lineage = lineage_to(nodes, leaf)
      let #(next, part) = read_some(state.0, lineage, 1000)

      assert coverage.unread(lineage, next) == []

      #(
        next,
        list.fold(part, state.1, fn(seen, one) { set.insert(seen, one.id) }),
      )
    })

    Nil
  })
}

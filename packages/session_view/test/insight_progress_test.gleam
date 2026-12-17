//// The state cell's bounds and the brief count: ends and gaps share one bound,
//// and a brief's number comes from a count that only rises.

import core/json
import gleam/int
import gleam/list
import gleam/option.{None}
import qcheck
import session_view/insight
import session_view/insight/codec
import session_view/insight/progress

fn end(i: Int) -> progress.End {
  progress.End("e" <> int.to_string(i), i, 0)
}

fn gap(i: Int) -> progress.Gap {
  progress.Gap(i, i, "e" <> int.to_string(i), 0, None)
}

// Adds an end or a gap for each item of `pattern` (0 an end, 1 a gap), and
// returns what the state holds and how many additions were refused.
fn fill(pattern: List(Int)) -> #(progress.Progress, Int) {
  list.index_fold(pattern, #(progress.start(), 0), fn(done, kind, i) {
    let added = case kind {
      0 -> progress.add_end(done.0, end(i))
      _ -> progress.add_gap(done.0, gap(i))
    }

    case added {
      Ok(next) -> #(next, done.1)
      Error(progress.EndsFull) -> #(done.0, done.1 + 1)
    }
  })
}

pub fn ends_and_gaps_share_one_bound_test() {
  let #(full, refused) =
    fill(list.index_map(list.repeat(0, 300), fn(_, i) { i % 2 }))

  assert progress.parts_stored(full) == insight.ends_most
  assert refused == 300 - insight.ends_most
  assert list.length(full.ends) == 128
  assert list.length(full.gaps) == 128
}

pub fn a_full_state_refuses_either_kind_and_drops_nothing_test() {
  let #(full, _) = fill(list.repeat(1, 256))

  assert progress.add_end(full, end(999)) == Error(progress.EndsFull)
  assert progress.add_gap(full, gap(999)) == Error(progress.EndsFull)
  assert list.length(full.gaps) == 256
}

pub fn the_bound_holds_for_any_order_of_additions_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(100)
    |> qcheck.with_seed(qcheck.seed(20_261_210))

  qcheck.run(
    config,
    qcheck.generic_list(qcheck.bounded_int(0, 1), qcheck.bounded_int(0, 400)),
    fn(pattern) {
      let #(done, refused) = fill(pattern)

      assert progress.parts_stored(done) <= insight.ends_most
      assert progress.parts_stored(done) + refused == list.length(pattern)
    },
  )
}

pub fn a_state_cell_over_the_shared_bound_is_refused_test() {
  let #(full, _) = fill(list.index_map(list.repeat(0, 256), fn(_, i) { i % 2 }))

  assert codec.progress_of_json(codec.progress_to_json(full)) == Ok(full)

  // One more gap than the writer would ever make is refused.
  let extra = progress.Progress(..full, gaps: [gap(999), ..full.gaps])

  assert codec.progress_of_json(codec.progress_to_json(extra))
    == Error(codec.Wrong("ends"))
}

pub fn the_brief_count_is_required_and_must_be_a_count_test() {
  let assert json.Object(fields) = codec.progress_to_json(progress.start())
    as "a state cell is an object"
  let without = json.Object(list.filter(fields, fn(f) { f.0 != "briefs" }))
  let negative =
    json.Object(
      list.map(fields, fn(f) {
        case f.0 {
          "briefs" -> #("briefs", json.Int(-1))
          _ -> f
        }
      }),
    )

  assert codec.progress_of_json(without) == Error(codec.Missing("briefs"))
  assert codec.progress_of_json(negative) == Error(codec.Wrong("briefs"))
}

pub fn the_next_brief_number_follows_the_count_and_never_repeats_test() {
  let first = progress.start()
  let second = progress.with_brief(first)
  let third = progress.with_brief(second)

  assert progress.next_brief(first) == 1
  assert progress.next_brief(second) == 2
  assert progress.next_brief(third) == 3
  assert third.briefs == 2
}

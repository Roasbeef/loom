//// Simulate multiple days without sleeping or depending on a provider.

import core/clock
import core/ids
import core/json
import gleam/option.{None, Some}
import gleam/string
import runtime/persistent_time

pub fn rolling_time_is_scoped_to_one_operation_test() {
  let #(op, gen) = ids.mint_op(ids.generator(clock.fixed(0), seed: 8))
  let #(another, _) = ids.mint_op(gen)
  let options = json.Object([])
  let #(window, first) = persistent_time.stamp(None, op, 0, 1, options)
  let assert Some(start) = persistent_time.reminder(first)
    as "first request sets a deadline"
  assert string.contains(start, "86400000")
  let #(_, early) =
    persistent_time.stamp(Some(window), op, 0, 43_199_999, first)
  let assert Some(early) = persistent_time.reminder(early)
    as "deadline stays fixed before twelve hours"
  assert string.contains(early, "86400000")
  let #(next, due) =
    persistent_time.stamp(Some(window), op, 0, 43_200_000, options)
  let assert Some(due) = persistent_time.reminder(due)
    as "deadline advances at twelve hours"
  assert string.contains(due, "129600000")
  let #(_, late) =
    persistent_time.stamp(Some(next), op, 0, 200_000_000, options)
  let assert Some(late) = persistent_time.reminder(late)
    as "a late request renews once from now"
  assert string.contains(late, "286400000")
  let #(_, fresh) =
    persistent_time.stamp(Some(next), another, 50_000_000, 50_000_001, options)
  let assert Some(fresh) = persistent_time.reminder(fresh)
    as "another run starts a fresh day"
  assert string.contains(fresh, "136400000")
  assert persistent_time.reminder(options) == None
}

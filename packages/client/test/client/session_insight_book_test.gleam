//// Tests for `client/session_insight/book` (protocol-change/135, sections 4.6
//// and 9, and Verification 7).
////
//// The worked cases pin each pacing rule at its boundary. The failure cases
//// run the book on a virtual clock through `wake_at` and `decide`, and the
//// properties, at a fixed seed, check that the book never gives up for good,
//// that waits grow and stay within a day, that a success resets, and that a
//// clock that steps back never starts an attempt early.

import client/insight_failure.{
  A, B, Failing, Healthy, Opened, Terminal, Timer, TryAgain,
}
import client/session_insight/book.{
  BackingOff, Brief, DaemonFull, Extract, NotYet, NothingToDo, Occupied, Start,
  Wait,
}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import qcheck

const seed = 20_261_204

const second = 1000

const minute = 60_000

const hour = 3_600_000

const day = 86_400_000

fn config() -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed))
}

// A sight at `now` with nothing waiting and no activity.
fn sight(now: Int) -> book.Sight {
  book.Sight(
    now_ms: now,
    last_activity_ms: 0,
    full_parts: 0,
    tail_chars: 0,
    new_facts: 0,
    last_brief_ms: None,
    refresh_from_ms: 0,
    daemon_in_flight: 0,
  )
}

// A sight with a full part waiting, which is due at any time.
fn waiting(now: Int) -> book.Sight {
  book.Sight(..sight(now), full_parts: 1)
}

fn ask(b: book.Book, s: book.Sight) -> book.Verdict {
  book.decide(b, s, Timer, book.default_pace)
}

// Fails a request of `class` at `now`, as the machine does.
fn fail(b: book.Book, now: Int, class: insight_failure.Class) -> book.Book {
  book.failed(book.began(b, Extract), now, class, None)
}

fn next(b: book.Book) -> Int {
  let assert Some(at) = insight_failure.next_at(book.health(b))
  at
}

// The integers from `from` through `to`.
fn steps(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..steps(from + 1, to)]
  }
}

// --- extraction ---------------------------------------------------------------

pub fn a_full_part_is_read_at_once_test() {
  assert ask(book.new(), waiting(5)) == Start(Extract)
}

pub fn nothing_waiting_means_nothing_to_do_test() {
  assert ask(book.new(), sight(0)) == Wait(NothingToDo)
}

pub fn a_short_tail_is_read_after_a_minute_of_quiet_test() {
  let tail = fn(now, chars) {
    book.Sight(..sight(now), last_activity_ms: 10_000, tail_chars: chars)
  }

  // 1,500 characters is enough, 1,499 is not, and quiet means 60 seconds.
  assert ask(book.new(), tail(69_999, 1500)) == Wait(NotYet)
  assert ask(book.new(), tail(70_000, 1500)) == Start(Extract)
  assert ask(book.new(), tail(10_000_000, 1499)) == Wait(NothingToDo)
}

// --- briefs -------------------------------------------------------------------

pub fn a_new_fact_is_briefed_after_quiet_test() {
  let facts = fn(now) {
    book.Sight(..sight(now), last_activity_ms: 100_000, new_facts: 1)
  }
  assert ask(book.new(), facts(159_999)) == Wait(NotYet)
  assert ask(book.new(), facts(160_000)) == Start(Brief)
}

pub fn a_running_session_with_ten_facts_is_briefed_after_fifteen_minutes_test() {
  // Activity is continuous, so quiet never comes: only the refresh rule can
  // start the brief, and only with at least ten facts.
  let running = fn(now, facts) {
    book.Sight(
      ..sight(now),
      last_activity_ms: now,
      new_facts: facts,
      refresh_from_ms: 1000,
    )
  }
  assert ask(book.new(), running(15 * minute + 999, 10)) == Wait(NotYet)
  assert ask(book.new(), running(15 * minute + 1000, 10)) == Start(Brief)
  assert ask(book.new(), running(15 * minute + 1000, 9)) == Wait(NotYet)
}

pub fn two_briefs_are_at_least_ten_minutes_apart_test() {
  let after = fn(now) {
    book.Sight(
      ..sight(now),
      last_activity_ms: 0,
      new_facts: 12,
      last_brief_ms: Some(10 * hour),
      refresh_from_ms: 10 * hour,
    )
  }
  assert ask(book.new(), after(10 * hour + 10 * minute - 1)) == Wait(NotYet)
  assert ask(book.new(), after(10 * hour + 10 * minute)) == Start(Brief)
}

pub fn extraction_goes_before_a_brief_test() {
  let both = book.Sight(..waiting(hour), new_facts: 3)
  assert ask(book.new(), both) == Start(Extract)
}

pub fn a_brief_may_start_while_a_short_tail_still_waits_test() {
  // The tail is not yet quiet, but a brief of ten facts is due by the
  // refresh time.
  let s =
    book.Sight(
      ..sight(2 * hour),
      last_activity_ms: 2 * hour,
      tail_chars: 2000,
      new_facts: 10,
      refresh_from_ms: 0,
    )
  assert ask(book.new(), s) == Start(Brief)
}

// --- one request at a time ----------------------------------------------------

pub fn a_session_has_one_request_out_test() {
  let out = book.began(book.new(), Extract)
  assert book.flight(out) == book.Out(Extract)
  assert ask(out, waiting(0)) == Wait(Occupied)
  assert book.wake_at(out, waiting(0), book.default_pace) == None
}

pub fn the_daemon_has_two_requests_out_test() {
  let with = fn(n) { book.Sight(..waiting(0), daemon_in_flight: n) }
  assert ask(book.new(), with(1)) == Start(Extract)
  assert ask(book.new(), with(2)) == Wait(DaemonFull)
  assert ask(book.new(), with(5)) == Wait(DaemonFull)
}

// --- failures -----------------------------------------------------------------

pub fn a_failure_backs_off_one_minute_then_five_test() {
  let one = fail(book.new(), 0, A)
  assert next(one) == minute
  assert ask(one, waiting(minute - 1)) == Wait(BackingOff)
  assert ask(one, waiting(minute)) == Start(Extract)

  let two = fail(one, minute, A)
  assert next(two) == minute + 5 * minute
}

pub fn an_open_and_try_again_come_before_the_timer_for_a_terminal_error_test() {
  let stuck = fail(book.new(), 0, Terminal)
  let asked = fn(trigger, now) {
    book.decide(stuck, waiting(now), trigger, book.default_pace)
  }
  assert asked(Timer, 2 * minute) == Wait(BackingOff)
  assert asked(Opened, 30 * second) == Wait(BackingOff)
  assert asked(Opened, 2 * minute) == Start(Extract)
  assert asked(TryAgain, 1) == Start(Extract)
}

pub fn a_failure_frees_the_session_test() {
  let out = book.began(book.new(), Extract)
  assert book.flight(fail(out, 0, B)) == book.Free
}

pub fn a_success_resets_the_book_test() {
  let failing =
    list.fold([0, 1, 2, 3], book.new(), fn(b, i) { fail(b, i * hour, B) })
  assert book.health(failing) != Healthy
  assert book.succeeded(book.began(failing, Extract)) == book.new()
  assert ask(book.succeeded(failing), waiting(4 * hour)) == Start(Extract)
}

pub fn the_wake_time_is_the_later_of_the_work_and_the_schedule_test() {
  let tail = book.Sight(..sight(0), last_activity_ms: 10_000, tail_chars: 1500)
  let pace = book.default_pace
  assert book.wake_at(book.new(), tail, pace) == Some(70_000)
  assert book.wake_at(book.new(), sight(0), pace) == None

  // A failure at 100 s, retried at 160 s, which is after the work is due.
  let failing = fail(book.new(), 100_000, A)
  assert book.wake_at(failing, tail, pace) == Some(160_000)
}

// --- a week of failures --------------------------------------------------------

// Failures on each of the first seven days, one at the start of each.
fn seven_days(class: insight_failure.Class) -> book.Book {
  list.fold(steps(0, 6), book.new(), fn(b, d) { fail(b, d * day, class) })
}

pub fn day_six_is_not_a_week_and_day_seven_is_test() {
  // Seven failed days, the last failure one millisecond before seven full
  // days since the first: still the six-hour pace.
  let before = fail(seven_days(B), 7 * day - 1, B)
  assert next(before) - { 7 * day - 1 } == 6 * hour

  // At seven full days with seven failed days, once a day.
  let after = fail(seven_days(B), 7 * day, B)
  assert next(after) - 7 * day == day
}

pub fn seven_failures_on_one_day_are_not_seven_days_test() {
  let burst =
    list.fold(steps(0, 6), book.new(), fn(b, i) { fail(b, i * hour, B) })
  let later = fail(burst, 7 * day, B)

  // Two failed days, though more than seven full days have passed.
  assert next(later) - 7 * day == 6 * hour
}

pub fn seven_days_asleep_are_not_seven_days_of_failure_test() {
  // One failure, a week of silence, then two more: the run is more than
  // seven full days old but has failed on two days, so the third failure
  // keeps the class A pace of half an hour.
  let one = fail(book.new(), 0, A)
  let two = fail(one, 8 * day, A)
  let three = fail(two, 8 * day + 5 * minute, A)
  assert next(three) - { 8 * day + 5 * minute } == 30 * minute
}

pub fn the_daily_pace_ends_with_a_success_test() {
  let weekly = fail(seven_days(A), 7 * day, A)
  assert next(weekly) - 7 * day == day
  let fresh = fail(book.succeeded(weekly), 8 * day, A)
  assert next(fresh) - 8 * day == minute
}

pub fn a_month_of_failures_never_stops_test() {
  // Every class is retried at each wake for thirty days; no wake is more than
  // a day after the failure that scheduled it, and the daily pace holds
  // after the first week.
  list.each([A, B, Terminal], fn(class) {
    let end = run_to(class, 30 * day)
    assert list.length(end) > 7 + 20
    let late = list.filter(end, fn(at) { at > 8 * day })
    list.window_by_2(late)
    |> list.each(fn(pair) {
      assert pair.1 - pair.0 == day
    })
  })
}

// Starts a request at each wake and fails it, until `span` has passed.
// Returns the times of the attempts after the first, which is at 0. Each
// wake is checked: `decide` refuses one millisecond before it and starts
// the request at it.
fn run_to(class: insight_failure.Class, span: Int) -> List(Int) {
  go(fail(book.new(), 0, class), class, span, [])
  |> list.reverse
}

fn go(
  b: book.Book,
  class: insight_failure.Class,
  span: Int,
  seen: List(Int),
) -> List(Int) {
  let assert Some(at) = book.wake_at(b, waiting(0), book.default_pace)
  case at > span {
    True -> seen
    False -> {
      assert ask(b, waiting(at - 1)) == Wait(BackingOff)
      assert ask(b, waiting(at)) == Start(Extract)
      go(fail(b, at, class), class, span, [at, ..seen])
    }
  }
}

// --- properties ---------------------------------------------------------------

fn class_of(n: Int) -> insight_failure.Class {
  case n {
    0 -> A
    1 -> B
    _ -> Terminal
  }
}

// Fails `count` times, each at the scheduled time of the one before, with
// the provider's `advice`.
fn fail_run(
  class: insight_failure.Class,
  count: Int,
  advice: option.Option(Int),
) -> book.Book {
  list.fold(steps(1, count), book.new(), fn(b, _) {
    case insight_failure.next_at(book.health(b)) {
      None -> book.failed(book.began(b, Extract), 0, class, advice)
      Some(at) -> book.failed(book.began(b, Extract), at, class, advice)
    }
  })
}

pub fn the_book_never_gives_up_for_good_test() {
  qcheck.run(
    config(),
    qcheck.tuple3(
      qcheck.bounded_int(0, 2),
      qcheck.bounded_int(1, 400),
      qcheck.bounded_int(-5, 100_000_000_000_000),
    ),
    fn(drawn) {
      let #(which, count, advice) = drawn
      let b = fail_run(class_of(which), count, Some(advice))
      let assert Some(at) = book.wake_at(b, waiting(0), book.default_pace)

      // At the wake time the timer starts a request, and one wait is at most
      // a day after the failure that scheduled it.
      assert ask(b, waiting(at)) == Start(Extract)
      let assert Failing(last_ms:, ..) = book.health(b)
      assert at - last_ms <= insight_failure.max_wait_ms
    },
  )
}

pub fn waits_grow_and_stay_within_a_day_test() {
  qcheck.run(
    config(),
    qcheck.tuple2(qcheck.bounded_int(0, 2), qcheck.bounded_int(1, 400)),
    fn(drawn) {
      let #(which, count) = drawn
      let class = class_of(which)

      // Each failure comes at the time the schedule set, with no advice.
      let waits =
        list.scan(steps(1, count), #(book.new(), 0), fn(state, _) {
          let #(b, _) = state
          let at = case insight_failure.next_at(book.health(b)) {
            Some(due) -> due
            None -> 0
          }
          let failed = book.failed(book.began(b, Extract), at, class, None)
          #(failed, next(failed) - at)
        })
        |> list.map(fn(state) { state.1 })

      assert list.all(waits, fn(wait) { wait >= minute && wait <= day })
      list.window_by_2(waits)
      |> list.each(fn(pair) {
        assert pair.0 <= pair.1
      })
    },
  )
}

pub fn a_success_resets_after_any_run_of_failures_test() {
  qcheck.run(
    config(),
    qcheck.tuple2(qcheck.bounded_int(0, 2), qcheck.bounded_int(1, 400)),
    fn(drawn) {
      let #(which, count) = drawn
      let b = fail_run(class_of(which), count, None)
      let back = book.succeeded(b)
      assert back == book.new()
      assert ask(back, waiting(0)) == Start(Extract)
    },
  )
}

pub fn a_clock_that_steps_back_never_starts_an_attempt_early_test() {
  qcheck.run(
    config(),
    qcheck.tuple3(
      qcheck.bounded_int(0, 2),
      qcheck.bounded_int(1, 100),
      qcheck.bounded_int(0, insight_failure.clock_slack_ms),
    ),
    fn(drawn) {
      let #(which, count, back) = drawn
      let b = fail_run(class_of(which), count, None)
      let assert Failing(last_ms:, ..) = book.health(b)
      let due = next(b)

      // However far back within the slack, and from the failure on to the
      // scheduled time, the timer and the open start nothing.
      let now = int.max(last_ms - back, 0)
      assert ask(b, waiting(now)) == Wait(BackingOff)
      assert due > last_ms
      let at = fn(trigger, time) {
        book.decide(b, waiting(time), trigger, book.default_pace)
      }
      assert at(Opened, now) == Wait(BackingOff)
      assert at(Timer, due - 1) == Wait(BackingOff)
    },
  )
}

pub fn the_work_rules_never_start_earlier_on_an_earlier_clock_test() {
  qcheck.run(
    config(),
    qcheck.tuple4(
      qcheck.bounded_int(0, 5000),
      qcheck.bounded_int(0, 20),
      qcheck.bounded_int(0, 20),
      qcheck.bounded_int(0, 8 * hour),
    ),
    fn(drawn) {
      let #(tail, facts, parts, back) = drawn
      let later = 6 * hour
      let make = fn(now) {
        book.Sight(
          ..sight(now),
          last_activity_ms: 2 * hour,
          full_parts: parts % 2,
          tail_chars: tail,
          new_facts: facts,
          last_brief_ms: Some(hour),
          refresh_from_ms: hour,
        )
      }
      let earlier = int.max(later - back, 0)

      // A request that starts on the earlier reading also starts on the
      // later one. An extraction stays an extraction. A brief may become an
      // extraction, because a short tail that has since gone quiet is read
      // first: extraction goes before a brief when both are due.
      case ask(book.new(), make(earlier)) {
        Start(Extract) -> {
          assert ask(book.new(), make(later)) == Start(Extract)
        }
        Start(Brief) -> {
          let later_start = ask(book.new(), make(later))
          assert later_start == Start(Brief) || later_start == Start(Extract)
        }
        Wait(_) -> Nil
      }
    },
  )
}

//// Tests for `client/insight_failure` (protocol-change/135, section 9,
//// "Failures: four outcomes", and Verification 5 and 7).
////
//// The classification tests cover every `ProviderError` variant. The
//// schedule tests simulate a day, a week and a month of failures with a
//// virtual clock and count attempts, so the stated limits are measured and
//// not recomputed from the same formula.

import client/insight_failure.{
  A, B, Failing, Healthy, Opened, Terminal, Timer, TryAgain,
}
import core/accounting
import core/corruption.{CorruptionReport}
import core/message
import core/usage_evidence
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import provider/stream.{type ProviderError}
import qcheck
import session_view/insight/progress
import session_view/insight/spend

const seed = 20_261_203

// The tokens a reservation of a 42,000-byte extraction prompt holds, which
// `spend` works out and which the cases below settle against.
const reservation = 51_216

// A reservation of `reservation` tokens, made by `spend` and no one else.
fn held() -> spend.Reservation {
  let limits = spend.Limits(450_000, 150_000)
  let assert Ok(made) =
    spend.reserve(
      progress.no_spend,
      limits,
      spend.Extraction,
      spend.CapSent,
      42_000,
      128_000,
    )
    as "a reservation the test expects to be made"
  assert spend.tokens(made) == reservation
  made
}

// What an attempt is charged to the extraction share, which is `spend`'s
// answer and not this module's.
fn charged(attempt: spend.Attempt) -> Int {
  let made = held()
  let assert Ok(done) = spend.settle(spend.stored(made), made, attempt)
    as "a reservation held by its own spend settles"
  done.extract
}

// The attempt a request that failed after `tokens` of unmarked input reports:
// counts with no provider evidence are partial and are never dropped.
fn lost(tokens: Int) -> spend.Attempt {
  spend.Lost(spend.Partial(spend.Usage(tokens, 0, 0, 0, tokens)))
}

fn config() -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed))
}

// A report with one attempt that reported `tokens` of input.
fn reported(tokens: Int) -> accounting.RequestAccounting {
  accounting.from_usage(
    message.Usage(
      ..accounting.zero_usage(),
      input: tokens,
      total_tokens: tokens,
    ),
  )
}

fn http(status: Int, kind: String) -> ProviderError {
  stream.HttpError(
    status:,
    api_error_type: kind,
    message: "m",
    retry_after_ms: None,
  )
}

fn assess(
  error: ProviderError,
  report: accounting.RequestAccounting,
) -> #(insight_failure.Class, spend.Attempt) {
  let found = insight_failure.assess(Some(error), report)
  #(found.class, found.attempt)
}

fn corruption() -> corruption.CorruptionReport {
  CorruptionReport(boundary: "b", subject: "s", expected: "e", context: "c")
}

// Every constructor of `ProviderError` once. The `case` has no wildcard, so
// a new variant fails to compile here until it is added to the list.
fn every_error() -> List(ProviderError) {
  let errors = [
    stream.WithContext(
      stream.ProviderCancelled,
      stream.FailureContext(observations: []),
    ),
    stream.ProviderCancelled,
    stream.CancellationUnconfirmed,
    stream.DrainProofLost,
    stream.TransportFailed(reason: "r"),
    http(503, "server_error"),
    stream.StreamError(api_error_type: "t", message: "m", retry_after_ms: None),
    stream.StreamDisconnected(context: "c"),
    stream.MalformedStream(report: corruption()),
    stream.RecoverableStreamCorruption(report: corruption()),
    stream.UnmappedStopReason(raw: "x"),
    stream.NoIdentity(role: "r"),
    stream.UnknownProvider(provider: "p"),
    stream.NoSecret(provider: "p", secret_name: "s"),
  ]
  list.each(errors, fn(error) {
    case error {
      stream.WithContext(..)
      | stream.ProviderCancelled
      | stream.CancellationUnconfirmed
      | stream.DrainProofLost
      | stream.TransportFailed(..)
      | stream.HttpError(..)
      | stream.StreamError(..)
      | stream.StreamDisconnected(..)
      | stream.MalformedStream(..)
      | stream.RecoverableStreamCorruption(..)
      | stream.UnmappedStopReason(..)
      | stream.NoIdentity(..)
      | stream.UnknownProvider(..)
      | stream.NoSecret(..) -> Nil
    }
  })
  errors
}

// --- classes and charges ----------------------------------------------------------

pub fn a_local_refusal_is_class_a_and_free_test() {
  // `attempts == 0` wins over whatever the error says.
  list.each(every_error(), fn(error) {
    let found = insight_failure.assess(Some(error), accounting.empty())
    assert found
      == insight_failure.Assessment(class: A, attempt: spend.Rejected)
  })
}

pub fn status_lines_that_say_try_later_are_class_a_and_free_test() {
  let used = reported(1234)
  assert assess(http(429, "rate_limit_error"), used) == #(A, spend.Rejected)
  assert assess(http(408, ""), used) == #(A, spend.Rejected)

  // A transient error type under a 4xx status.
  assert assess(http(400, "overloaded_error"), used) == #(A, spend.Rejected)

  // Nothing is charged for a request that is proven not billed.
  assert charged(spend.Rejected) == 0
}

pub fn a_5xx_may_have_been_billed_test() {
  assert assess(http(503, "server_error"), reported(10)) == #(B, lost(10))
  assert assess(http(500, ""), reported(10)) == #(B, lost(10))

  // Settled against a reservation it costs the reservation.
  assert charged(lost(10)) == reservation
}

pub fn usage_above_the_reservation_is_charged_as_reported_test() {
  assert assess(http(503, "server_error"), reported(90_000))
    == #(B, lost(90_000))
  assert charged(lost(90_000)) == 90_000
}

pub fn a_missing_error_is_class_b_and_charges_the_larger_test() {
  let none = insight_failure.assess(None, reported(5))
  assert none == insight_failure.Assessment(class: B, attempt: lost(5))
  assert charged(none.attempt) == reservation
}

pub fn transport_and_stream_failures_are_class_b_test() {
  assert assess(stream.TransportFailed(reason: "closed"), reported(0))
    == #(B, lost(0))
  assert assess(stream.StreamDisconnected(context: "c"), reported(0))
    == #(B, lost(0))
  assert assess(
      stream.StreamError(
        api_error_type: "rate_limit_error",
        message: "rate limit",
        retry_after_ms: None,
      ),
      reported(0),
    )
    == #(B, lost(0))
  assert assess(
      stream.RecoverableStreamCorruption(report: corruption()),
      reported(0),
    )
    == #(B, lost(0))
  assert charged(lost(0)) == reservation
}

pub fn permanent_status_lines_are_terminal_and_free_test() {
  let used = reported(777)
  assert assess(http(401, "authentication_error"), used)
    == #(Terminal, spend.Rejected)
  assert assess(http(400, "invalid_request_error"), used)
    == #(Terminal, spend.Rejected)
  assert assess(http(404, ""), used) == #(Terminal, spend.Rejected)
  assert assess(http(429, "insufficient_quota"), used)
    == #(Terminal, spend.Rejected)
}

pub fn a_terminal_error_after_the_stream_started_is_charged_test() {
  let used = reported(10)
  assert assess(stream.MalformedStream(report: corruption()), used)
    == #(Terminal, lost(10))
  assert assess(stream.UnmappedStopReason(raw: "x"), used)
    == #(Terminal, lost(10))
  assert assess(stream.ProviderCancelled, used) == #(Terminal, lost(10))
  assert charged(lost(10)) == reservation
}

pub fn the_context_envelope_does_not_change_the_answer_test() {
  let inner = http(429, "rate_limit_error")
  let wrapped =
    stream.WithContext(inner, stream.FailureContext(observations: []))
  assert assess(wrapped, reported(3)) == assess(inner, reported(3))
}

pub fn every_error_has_a_class_and_a_non_negative_charge_test() {
  list.each(every_error(), fn(error) {
    list.each([reported(0), reported(400_000)], fn(report) {
      let found = insight_failure.assess(Some(error), report)

      // Settled against a reservation, class A is free, class B is never
      // below the reservation, and a terminal failure is one or the other.
      let charge = charged(found.attempt)
      assert charge >= 0
      case found.class {
        A -> {
          assert found.attempt == spend.Rejected
          assert charge == 0
        }
        B -> {
          assert charge >= reservation
        }
        Terminal -> {
          assert charge == 0 || charge >= reservation
        }
      }
    })
  })
}

pub fn a_charge_never_undercounts_its_class_test() {
  qcheck.run(
    config(),
    qcheck.tuple2(
      qcheck.bounded_int(0, 2_000_000),
      qcheck.bounded_int(400, 599),
    ),
    fn(drawn) {
      let #(used, status) = drawn
      let found = insight_failure.assess(Some(http(status, "")), reported(used))

      // A failure that may have been billed carries what arrived and is
      // charged the larger of it and the reservation; a free one is
      // `Rejected` and never class B.
      case found.attempt {
        spend.Rejected -> {
          assert found.class != B
          assert charged(found.attempt) == 0
        }
        spend.Lost(_) -> {
          assert found.attempt == lost(used)
          assert charged(found.attempt) == int.max(used, reservation)
        }
        spend.Answered(_) -> {
          panic as "a failure is never an answer"
        }
      }
    },
  )
}

pub fn the_advice_is_read_through_the_envelope_test() {
  let advised =
    stream.HttpError(
      status: 429,
      api_error_type: "",
      message: "",
      retry_after_ms: Some(7000),
    )
  assert insight_failure.advice_of(stream.WithContext(
      advised,
      stream.FailureContext(observations: []),
    ))
    == Some(7000)
  assert insight_failure.advice_of(stream.ProviderCancelled) == None
}

// --- the schedule, on a virtual clock -------------------------------------------

const second = 1000

const hour = 3_600_000

const day = 86_400_000

// Fails at every scheduled time for `span_ms` and returns the times at which
// attempts were made, the first failure at time 0 not included.
fn run(
  class: insight_failure.Class,
  advice: option.Option(Int),
  span_ms: Int,
) -> List(Int) {
  let start = insight_failure.failed(Healthy, 0, class, advice)
  collect(start, class, advice, span_ms, [])
  |> list.reverse
}

fn collect(
  health: insight_failure.Health,
  class: insight_failure.Class,
  advice: option.Option(Int),
  span_ms: Int,
  attempts: List(Int),
) -> List(Int) {
  let assert Some(at) = insight_failure.next_at(health)
  case at > span_ms {
    True -> attempts
    False ->
      collect(
        insight_failure.failed(health, at, class, advice),
        class,
        advice,
        span_ms,
        [at, ..attempts],
      )
  }
}

fn within(times: List(Int), from: Int, to: Int) -> Int {
  list.count(times, fn(at) { at >= from && at < to })
}

pub fn class_a_follows_one_minute_five_minutes_then_half_hours_test() {
  let times = run(A, None, day)
  assert list.take(times, 4)
    == [60 * second, 360 * second, 2160 * second, 3960 * second]

  // 49 retries in the first 24 hours after the first failure, the limit of
  // the proposal's table. With the failure that began the run, 50 attempts.
  assert list.length(times) == 49
}

pub fn class_a_honours_a_longer_retry_after_test() {
  let times = run(A, Some(10 * 60 * second), day)

  // The first retry waits for the advice, not the minute.
  assert list.first(times) == Ok(600 * second)
}

pub fn class_b_follows_one_minute_five_minutes_then_six_hours_test() {
  let times = run(B, None, day)
  assert list.take(times, 3)
    == [60 * second, 360 * second, 360 * second + 6 * hour]

  // 5 retries on the first day, as in the proposal's table, then 4 a day.
  assert list.length(times) == 5
  assert within(run(B, None, 3 * day), day, 2 * day) == 4
}

pub fn a_terminal_failure_retries_every_six_hours_test() {
  let times = run(Terminal, None, day)
  assert times == [6 * hour, 12 * hour, 18 * hour, 24 * hour]

  // The provider's advice does not shorten it.
  assert run(Terminal, Some(1), day) == times
}

pub fn after_seven_days_every_class_tries_once_a_day_test() {
  list.each([A, B, Terminal], fn(class) {
    let times = run(class, None, 20 * day)
    assert within(times, 8 * day, 9 * day) <= 1
    assert within(times, 8 * day, 9 * day) == 1
    assert within(times, 15 * day, 16 * day) == 1
  })
}

pub fn no_class_exceeds_its_daily_limit_in_any_window_test() {
  // The limit is counted over every closed 24-hour window that starts at
  // an attempt: class A at most 49, B at most 5 on the first day and 4 a
  // day after, Terminal 4, and 1 after a week.
  let limits = [#(A, 49), #(B, 5), #(Terminal, 4)]
  list.each(limits, fn(entry) {
    let #(class, limit) = entry
    let times = run(class, None, 30 * day)
    list.each([0, ..times], fn(from) {
      let in_window =
        list.count(times, fn(at) { at > from && at <= from + day })
      assert in_window <= limit
    })
  })
}

pub fn the_schedule_never_stops_for_good_test() {
  qcheck.run(
    config(),
    qcheck.tuple3(
      qcheck.bounded_int(0, 2),
      qcheck.bounded_int(0, 400),
      qcheck.bounded_int(-5, 100_000_000_000_000),
    ),
    fn(drawn) {
      let #(which, count, advice) = drawn
      let class = case which {
        0 -> A
        1 -> B
        _ -> Terminal
      }
      let health =
        list.fold(steps(1, count + 1), Healthy, fn(health, step) {
          insight_failure.failed(health, step * hour, class, Some(advice))
        })
      let assert Failing(next_at_ms:, ..) = health

      // From the last failure the next attempt is never more than a day
      // away, whatever the advice was, and never in the past.
      let last = { count + 1 } * hour
      assert next_at_ms - last <= insight_failure.max_wait_ms
      assert next_at_ms - last >= insight_failure.minute_ms
    },
  )
}

pub fn hostile_advice_is_bounded_test() {
  let at = fn(advice) {
    let assert Failing(next_at_ms:, ..) =
      insight_failure.failed(Healthy, 0, A, advice)
    next_at_ms
  }
  assert at(Some(-1)) == 60 * second
  assert at(Some(-9_000_000_000_000_000)) == 60 * second
  assert at(None) == 60 * second
  assert at(Some(0)) == 60 * second
  assert at(Some(1_000_000_000_000_000_000_000)) == day
}

pub fn a_clock_that_goes_backwards_never_waits_for_good_test() {
  // A failure at a late time, then the clock steps back a year.
  let health = insight_failure.failed(Healthy, 400 * day, B, None)
  let assert Failing(next_at_ms:, ..) = health
  assert !insight_failure.may_attempt(health, Timer, 400 * day)
  assert insight_failure.may_attempt(health, Timer, next_at_ms)

  // Far in the past, the scheduled time is more than a day ahead, so due.
  assert insight_failure.may_attempt(health, Timer, 30 * day)

  // A failure recorded before an earlier one still schedules forward.
  let later = insight_failure.failed(health, 10 * day, B, None)
  let assert Failing(next_at_ms: again, ..) = later
  assert again > 10 * day
  assert again - 10 * day <= insight_failure.max_wait_ms
}

pub fn times_outside_the_range_are_cut_test() {
  let health = insight_failure.failed(Healthy, -5, A, None)
  assert insight_failure.next_at(health) == Some(60 * second)
  let late = insight_failure.failed(Healthy, 1_000_000_000_000_000_000, A, None)
  let assert Some(at) = insight_failure.next_at(late)
  assert at == insight_failure.max_time_ms + 60 * second
}

pub fn a_success_resets_every_ladder_and_the_seven_day_count_test() {
  // Eight days of failures, then a success, then a failure: the ladder is
  // at its first rung and the seven-day count has started again.
  let long =
    list.fold(steps(0, 8), Healthy, fn(health, step) {
      insight_failure.failed(health, step * day, A, None)
    })
  let assert Failing(next_at_ms: slow, ..) = long
  assert slow - 8 * day == day

  let again =
    insight_failure.failed(insight_failure.succeeded(), 9 * day, A, None)
  assert insight_failure.next_at(again) == Some(9 * day + 60 * second)
  let assert Failing(failures: 1, days: 1, ..) = again
}

pub fn triggers_decide_who_may_start_an_attempt_test() {
  let terminal = insight_failure.failed(Healthy, 0, Terminal, None)
  let transient = insight_failure.failed(Healthy, 0, A, None)

  // Before the time: only a session open for a terminal failure, and
  // Try again, start one.
  assert !insight_failure.may_attempt(terminal, Timer, hour)
  assert insight_failure.may_attempt(terminal, Opened, hour)
  assert insight_failure.may_attempt(terminal, TryAgain, hour)
  assert !insight_failure.may_attempt(transient, Opened, 1000)
  assert insight_failure.may_attempt(transient, TryAgain, 1000)

  // At the time, the timer does.
  assert insight_failure.may_attempt(transient, Timer, 60 * second)
  assert insight_failure.may_attempt(Healthy, Timer, 0)
}

// The integers from `from` through `to`.
fn steps(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..steps(from + 1, to)]
  }
}

// --- settled requests --------------------------------------------------------------

fn settled_report(
  tokens: Int,
  evidence: usage_evidence.Evidence,
) -> accounting.RequestAccounting {
  accounting.from_usage(
    message.Usage(
      ..accounting.zero_usage(),
      input: tokens,
      total_tokens: tokens,
      evidence:,
    ),
  )
}

pub fn a_settled_request_is_charged_by_what_the_evidence_vouches_for_test() {
  let complete = usage_evidence.reported(usage_evidence.Api)
  let partial =
    usage_evidence.Remote(
      usage_evidence.Api,
      usage_evidence.Reported(usage_evidence.Partial, usage_evidence.Unpriced),
    )
  let none = usage_evidence.unknown(usage_evidence.Api)

  // Complete: as reported, even under the reservation (the cap bounds it).
  assert insight_failure.settled(settled_report(103, complete))
    == spend.Answered(spend.Complete(spend.Usage(103, 0, 0, 0, 103)))
  assert charged(insight_failure.settled(settled_report(103, complete))) == 103

  // Complete and above the reservation: as reported.
  assert charged(insight_failure.settled(settled_report(90_000, complete)))
    == 90_000

  // Partial: the counts are kept, and the charge is the larger of the two.
  assert insight_failure.settled(settled_report(103, partial))
    == spend.Answered(spend.Partial(spend.Usage(103, 0, 0, 0, 103)))
  assert charged(insight_failure.settled(settled_report(103, partial)))
    == reservation
  assert charged(insight_failure.settled(settled_report(90_000, partial)))
    == 90_000

  // Unreported with every count zero: the reservation, never zero.
  assert insight_failure.settled(settled_report(0, none))
    == spend.Answered(spend.Unreported)
  assert charged(insight_failure.settled(settled_report(0, none)))
    == reservation
}

// The accounting of one attempt with exactly the counts given.
fn counted(
  input input: Int,
  output output: Int,
  cache_read cache_read: Int,
  cache_write cache_write: Int,
  total total: Int,
  evidence evidence: usage_evidence.Evidence,
) -> accounting.RequestAccounting {
  accounting.from_usage(
    message.Usage(
      ..accounting.zero_usage(),
      input:,
      output:,
      cache_read:,
      cache_write:,
      total_tokens: total,
      evidence:,
    ),
  )
}

pub fn the_evidence_maps_to_a_spend_report_exactly_test() {
  let complete = usage_evidence.reported(usage_evidence.Api)
  let partial = usage_evidence.partial(usage_evidence.Api)
  let none = usage_evidence.unknown(usage_evidence.Api)
  let local = usage_evidence.none()
  let zero = spend.Usage(0, 0, 0, 0, 0)

  // Complete only for evidence that says the usage is complete, even for zero.
  assert insight_failure.settled(counted(0, 0, 0, 0, 0, complete))
    == spend.Answered(spend.Complete(zero))
  assert insight_failure.settled(counted(1, 2, 3, 4, 10, complete))
    == spend.Answered(spend.Complete(spend.Usage(1, 2, 3, 4, 10)))

  // Unreported only where the evidence is unreported and every count is zero.
  assert insight_failure.settled(counted(0, 0, 0, 0, 0, none))
    == spend.Answered(spend.Unreported)

  // Any one count beside unreported evidence is kept as a partial report.
  assert insight_failure.settled(counted(5, 0, 0, 0, 0, none))
    == spend.Answered(spend.Partial(spend.Usage(5, 0, 0, 0, 0)))
  assert insight_failure.settled(counted(0, 5, 0, 0, 0, none))
    == spend.Answered(spend.Partial(spend.Usage(0, 5, 0, 0, 0)))
  assert insight_failure.settled(counted(0, 0, 5, 0, 0, none))
    == spend.Answered(spend.Partial(spend.Usage(0, 0, 5, 0, 0)))
  assert insight_failure.settled(counted(0, 0, 0, 5, 0, none))
    == spend.Answered(spend.Partial(spend.Usage(0, 0, 0, 5, 0)))
  assert insight_failure.settled(counted(0, 0, 0, 0, 5, none))
    == spend.Answered(spend.Partial(spend.Usage(0, 0, 0, 0, 5)))

  // Partial evidence is partial, with zero counts too.
  assert insight_failure.settled(counted(7, 0, 0, 0, 7, partial))
    == spend.Answered(spend.Partial(spend.Usage(7, 0, 0, 0, 7)))
  assert insight_failure.settled(counted(0, 0, 0, 0, 0, partial))
    == spend.Answered(spend.Partial(zero))

  // No provider evidence is partial and never unreported, even at zero.
  assert insight_failure.settled(counted(0, 0, 0, 0, 0, local))
    == spend.Answered(spend.Partial(zero))
  assert insight_failure.settled(counted(9, 0, 0, 0, 9, local))
    == spend.Answered(spend.Partial(spend.Usage(9, 0, 0, 0, 9)))
}

pub fn a_failure_carries_the_same_report_mapping_test() {
  let none = usage_evidence.unknown(usage_evidence.Api)
  let complete = usage_evidence.reported(usage_evidence.Api)

  // A server failure with nothing reported is lost with an unreported report.
  assert assess(http(503, ""), counted(0, 0, 0, 0, 0, none))
    == #(B, spend.Lost(spend.Unreported))

  // With a count beside that evidence the count is kept.
  assert assess(http(503, ""), counted(4, 0, 0, 0, 0, none))
    == #(B, spend.Lost(spend.Partial(spend.Usage(4, 0, 0, 0, 0))))

  // Complete usage on a failure is still lost, with a complete report.
  assert assess(http(503, ""), counted(4, 1, 0, 0, 5, complete))
    == #(B, spend.Lost(spend.Complete(spend.Usage(4, 1, 0, 0, 5))))

  // No error but an attempt: lost, with whatever arrived.
  assert insight_failure.assess(None, counted(0, 0, 0, 0, 0, none))
    == insight_failure.Assessment(
      class: B,
      attempt: spend.Lost(spend.Unreported),
    )
}

// --- the floor, the slack and separate days -----------------------------------------

pub fn a_session_open_waits_a_minute_after_the_last_attempt_test() {
  let at = 10 * hour
  let health = insight_failure.failed(Healthy, at, Terminal, None)
  assert !insight_failure.may_attempt(health, Opened, at)
  assert !insight_failure.may_attempt(health, Opened, at + 30 * second)
  assert insight_failure.may_attempt(health, Opened, at + 60 * second)

  // Try again goes at once.
  assert insight_failure.may_attempt(health, TryAgain, at)

  // A clock that stepped far back does not hold an open out for good.
  assert insight_failure.may_attempt(
    health,
    Opened,
    at - insight_failure.clock_slack_ms - 1,
  )
}

pub fn a_small_backward_step_at_the_one_day_step_does_not_hurry_an_attempt_test() {
  // A week of failures, with the last on the seventh full day after the
  // first, puts the next attempt a day away.
  let health =
    list.fold(steps(0, 7), Healthy, fn(health, d) {
      insight_failure.failed(health, d * day, A, None)
    })
  let assert Failing(last_ms:, next_at_ms:, ..) = health
  assert next_at_ms - last_ms == day

  // The clock steps back five minutes: not due, so no attempt comes early.
  assert !insight_failure.may_attempt(health, Timer, last_ms - 5 * 60 * second)

  // At the scheduled time it is due.
  assert insight_failure.may_attempt(health, Timer, next_at_ms)

  // A step back of more than the slack counts as a clock fault and is due.
  assert insight_failure.may_attempt(
    health,
    Timer,
    last_ms - insight_failure.clock_slack_ms - second,
  )
}

pub fn a_week_asleep_after_one_failure_is_not_seven_days_of_failure_test() {
  let first = insight_failure.failed(Healthy, 0, A, None)
  let woken = insight_failure.failed(first, 8 * day, A, None)

  // Two failures on two days: still the five-minute rung of class A.
  assert insight_failure.next_at(woken) == Some(8 * day + 300 * second)
  let assert Failing(days: 2, ..) = woken
}

pub fn seven_separate_days_of_failure_slow_every_class_to_once_a_day_test() {
  list.each([A, B, Terminal], fn(class) {
    let six =
      list.fold(steps(0, 5), Healthy, fn(health, d) {
        insight_failure.failed(health, d * day, class, None)
      })
    let assert Failing(next_at_ms: before, last_ms: before_at, ..) = six
    assert before - before_at < day

    // The seventh day of failures comes seven full days after the first.
    let seventh = insight_failure.failed(six, 7 * day, class, None)
    let assert Failing(next_at_ms: after, ..) = seventh
    assert after - 7 * day == day
  })
}

pub fn failures_on_one_day_never_make_seven_days_test() {
  let many =
    list.fold(steps(1, 50), Healthy, fn(health, n) {
      insight_failure.failed(health, 3 * day + n * 60 * second, A, None)
    })
  let assert Failing(days: 1, ..) = many
}

pub fn a_clock_going_back_never_counts_a_day_twice_test() {
  let one = insight_failure.failed(Healthy, 5 * day, A, None)
  let back = insight_failure.failed(one, 2 * day, A, None)
  let assert Failing(days: 1, last_day: 5, ..) = back
}

// --- a week of failures: seven full days and seven separate days ---------------------

// How long the next attempt is put off after the failure at `now`.
fn wait_after(health: insight_failure.Health, now: Int) -> Int {
  let assert Some(at) = insight_failure.next_at(health)
  at - now
}

// A run of failures that starts at 23:59 UTC on day 5, so its first minute
// is on one UTC day and the rest is on the next. Failures follow at 00:01 on
// each of the next six days, which makes seven separate days of failures
// before seven full days have passed.
pub fn the_daily_pace_never_starts_before_seven_full_days_test() {
  let first = 5 * day + 23 * hour + 59 * 60 * second
  let begun = insight_failure.failed(Healthy, first, A, None)
  let assert Failing(since_ms:, ..) = begun
  assert since_ms == first

  list.each([A, B, Terminal], fn(class) {
    let run =
      list.fold(
        steps(1, 6),
        insight_failure.failed(Healthy, first, class, None),
        fn(health, n) {
          insight_failure.failed(
            health,
            5 * day + n * day + 60 * second,
            class,
            None,
          )
        },
      )
    let at = 5 * day + 6 * day + 60 * second
    let assert Failing(days: 7, since_ms: since, ..) = run
    assert since == first

    // Seven separate days have failed, but only five days and two minutes
    // have passed since the first failure.
    assert at - first < 7 * day
    assert wait_after(run, at) < day

    // One millisecond short of seven full days is still not daily, and seven
    // full days is.
    let early = insight_failure.failed(run, first + 7 * day - 1, class, None)
    assert wait_after(early, first + 7 * day - 1) < day
    let seven = insight_failure.failed(early, first + 7 * day, class, None)
    assert wait_after(seven, first + 7 * day) == day
  })
}

pub fn a_machine_that_slept_for_a_week_is_not_on_the_daily_pace_test() {
  list.each([A, B, Terminal], fn(class) {
    // One failure, a week asleep, then two on the same day: seven full days
    // have passed, but attempts failed on two separate days only.
    let first = insight_failure.failed(Healthy, 0, class, None)
    let woken = insight_failure.failed(first, 7 * day + hour, class, None)
    let again = insight_failure.failed(woken, 7 * day + 2 * hour, class, None)
    let assert Failing(days: 2, since_ms: 0, ..) = again
    assert wait_after(woken, 7 * day + hour) < day
    assert wait_after(again, 7 * day + 2 * hour) < day

    // Six more days of failures bring the count to seven.
    let six_more =
      list.fold(steps(1, 5), again, fn(health, n) {
        insight_failure.failed(health, 7 * day + n * day + hour, class, None)
      })
    let assert Failing(days: 7, ..) = six_more
    let next =
      insight_failure.failed(six_more, 12 * day + 2 * hour, class, None)
    assert wait_after(next, 12 * day + 2 * hour) == day
  })
}

pub fn a_success_clears_the_first_failure_and_the_days_test() {
  // A run that has reached the daily pace.
  let long =
    list.fold(steps(0, 7), Healthy, fn(health, d) {
      insight_failure.failed(health, d * day, A, None)
    })
  assert wait_after(long, 7 * day) == day

  // After a success the next failure starts a new run: its own first
  // failure, one day, and the ladder's first rung.
  let fresh =
    insight_failure.failed(insight_failure.succeeded(), 8 * day, A, None)
  let assert Failing(failures: 1, since_ms:, days: 1, ..) = fresh
  assert since_ms == 8 * day
  assert wait_after(fresh, 8 * day) == insight_failure.minute_ms

  // Seven full days later, with only two days of failures, it is still not
  // daily.
  let later = insight_failure.failed(fresh, 15 * day, A, None)
  let assert Failing(days: 2, ..) = later
  assert wait_after(later, 15 * day) < day
}

pub fn a_clock_set_back_delays_the_daily_pace_and_never_hurries_it_test() {
  // Eight days of failures from day 10 reach the daily pace.
  let long =
    list.fold(steps(10, 17), Healthy, fn(health, d) {
      insight_failure.failed(health, d * day, A, None)
    })
  assert wait_after(long, 17 * day) == day

  // The clock is set back to day 5. The first failure of the run is still
  // day 10, so no full days have passed and the pace is not daily, and the
  // day is not counted twice.
  let back = insight_failure.failed(long, 5 * day, A, None)
  let assert Failing(since_ms:, days: 8, last_day: 17, ..) = back
  assert since_ms == 10 * day
  assert wait_after(back, 5 * day) < day

  // Back on day 18 the run is eight full days old and the day counts once.
  let forward = insight_failure.failed(back, 18 * day, A, None)
  let assert Failing(days: 9, ..) = forward
  assert wait_after(forward, 18 * day) == day
}

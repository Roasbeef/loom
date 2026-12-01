//// What a failed insights request is, what it costs, and when to try again.
////
//// ## Flow
////
//// `assess` → `failed` → `may_attempt`; a success calls `succeeded`.
////
//// 1. `assess` turns the typed error and the request's accounting into a
////    `Class` and a token charge
////    (protocol-change/135, section 9, "Failures: four outcomes").
//// 2. `failed` records the failure in a `Health` value and fixes the time of
////    the next attempt from the failure's class, the number of failures in a
////    row, the provider's advice and the number of separate days that failed.
//// 3. `may_attempt` says whether an attempt may start now, for the timer, for
////    a session being opened, or for the owner pressing Try again.
//// 4. `succeeded` forgets everything: every ladder and the seven-day count
////    start again.
////
//// # Time is an input
////
//// No function here reads a clock. Every time is a number of milliseconds
//// the caller passes in. A clock that goes backwards is handled in two
//// places: elapsed time is never negative, and `may_attempt` treats a
//// scheduled time more than `max_wait_ms` ahead as already due, because no
//// delay this module computes is longer than that, so the clock must have
//// moved back. The schedule therefore never waits for good.
////
//// # What is charged
////
//// A charge is the number of tokens to add to the share's `used`. It never
//// undercounts what its class says: class A (nothing was billed) and a
//// terminal status line before any stream cost nothing; every other failure
//// costs the larger of what was reported and the reservation. "A 4xx bills
//// nothing" is an assumption about providers, not something the code
//// proves.

import core/accounting
import core/usage_evidence
import gleam/int
import gleam/option.{type Option, None, Some}
import provider/retry
import provider/stream.{type ProviderError}

/// The failure classes of section 9.
pub type Class {
  /// Nothing was billed: a local refusal, or an HTTP status line that says
  /// try again later (408, 429, or a transient error type under 4xx).
  A

  /// Something may have been billed: a 5xx, a transport failure, a dropped
  /// stream, a timeout, or a retryable error inside the stream.
  B

  /// Retrying the same request cannot help soon: a permanent label, a 4xx
  /// that is not transient, an overflow, a cancellation.
  Terminal
}

/// The class of a failure and the tokens to charge for it.
pub type Assessment {
  Assessment(
    /// Which ladder the failure follows.
    class: Class,
    /// Tokens to add to `used`; never negative.
    charge: Int,
  )
}

/// Whether insights are working, or how they have been failing.
pub type Health {
  /// The last request settled, or none has failed.
  Healthy

  /// Requests have failed in a row.
  Failing(
    /// How many failures in a row, at least 1.
    failures: Int,
    /// On how many separate days (UTC days since the epoch) an attempt failed.
    /// Seven of them make the long-failure cadence, so a machine asleep for a
    /// week after one failure has not failed for seven days.
    days: Int,
    /// The day number of the latest counted failure; a clock that goes back
    /// never counts a day twice.
    last_day: Int,
    /// The class of the latest failure.
    class: Class,
    /// When the latest failure happened.
    last_ms: Int,
    /// When the next scheduled attempt may start.
    next_at_ms: Int,
  )
}

/// What asks to start an attempt.
pub type Trigger {
  /// The scheduled time passing.
  Timer

  /// A session being opened.
  Opened

  /// The owner pressing Try again, or turning the switch off and on.
  TryAgain
}

/// One minute, in milliseconds.
pub const minute_ms = 60_000

/// The longest any computed delay may be: one day.
pub const max_wait_ms = 86_400_000

/// How many separate days of failed attempts make every class try only once a
/// day.
pub const long_failure_days = 7

/// How far a clock may step back before a scheduled time counts as already
/// due: one hour. A smaller step only delays the attempt.
pub const clock_slack_ms = 3_600_000

/// The latest time a caller may pass, so the arithmetic stays bounded.
pub const max_time_ms = 9_007_199_254_740_991

const six_hours_ms = 21_600_000

const half_hour_ms = 1_800_000

const five_minutes_ms = 300_000

// --- classification -------------------------------------------------------------

/// Classifies one failed attempt and says what it costs.
///
/// `error` is `None` for a timeout or a lost drain proof, which have no
/// provider error. `reservation` is the request's reservation in tokens. The
/// error alone says whether a stream could have begun: an HTTP status line
/// never carries one, and every other error comes after the request was sent.
/// The rules, in order:
///
/// 1. No attempt reached the provider (`accounting.attempts == 0`): class A,
///    charge 0.
/// 2. No error: class B, charge `max(reported, reservation)`.
/// 3. An HTTP status line the retry policy calls retryable: class A and
///    charge 0 under 4xx, class B and the larger charge otherwise. One it
///    calls terminal is class Terminal and charge 0.
/// 4. Every other error, which may have been billed, is charged the larger
///    figure: class B when the retry policy calls it retryable, Terminal
///    otherwise.
///
/// ## Examples
///
/// ```gleam
/// // A 429 with usage reported: class A, charge 0.
/// // A 503: class B, charge max(reported, reservation).
/// ```
pub fn assess(
  error: Option(ProviderError),
  report: accounting.RequestAccounting,
  reservation reservation: Int,
) -> Assessment {
  let larger = int.max(reported_tokens(report), int.max(reservation, 0))

  // A request that never reached the provider cannot have been billed.
  case accounting.attempts(report) == 0 {
    True -> Assessment(class: A, charge: 0)
    False -> assess_error(error, larger)
  }
}

/// Class and charge once the request is known to have reached the provider.
fn assess_error(error: Option(ProviderError), larger: Int) -> Assessment {
  // A local timeout or lost proof has no error, and what the provider
  // billed is unknown.
  case error {
    None -> Assessment(class: B, charge: larger)
    Some(found) -> assess_provider(stream.underlying_error(found), larger)
  }
}

/// Class and charge for one provider error, already unwrapped.
fn assess_provider(error: ProviderError, larger: Int) -> Assessment {
  case error {
    // A status line: retryable under 4xx is a try-later answer and bills
    // nothing; retryable otherwise (5xx) may have billed.
    stream.HttpError(status:, ..) ->
      case retry.classify(error), status >= 400 && status < 500 {
        retry.Terminal, _ -> Assessment(class: Terminal, charge: 0)
        _, True -> Assessment(class: A, charge: 0)
        _, False -> Assessment(class: B, charge: larger)
      }

    // Every other kind of error happens after the request was sent, so it
    // may have been billed and is never charged 0.
    stream.WithContext(..)
    | stream.ProviderCancelled
    | stream.CancellationUnconfirmed
    | stream.DrainProofLost
    | stream.TransportFailed(..)
    | stream.StreamError(..)
    | stream.StreamDisconnected(..)
    | stream.MalformedStream(..)
    | stream.RecoverableStreamCorruption(..)
    | stream.UnmappedStopReason(..)
    | stream.NoIdentity(..)
    | stream.UnknownProvider(..)
    | stream.NoSecret(..) ->
      case retry.classify(error) {
        retry.Terminal -> Assessment(class: Terminal, charge: larger)
        retry.Retryable(..) | retry.RetryableWithin(..) ->
          Assessment(class: B, charge: larger)
      }
  }
}

/// The provider's retry advice in milliseconds, when the error has any.
///
/// ## Examples
///
/// ```gleam
/// assert insight_failure.advice_of(stream.ProviderCancelled) == None
/// ```
pub fn advice_of(error: ProviderError) -> Option(Int) {
  case stream.underlying_error(error) {
    stream.HttpError(retry_after_ms:, ..) -> retry_after_ms
    stream.StreamError(retry_after_ms:, ..) -> retry_after_ms
    stream.WithContext(..)
    | stream.ProviderCancelled
    | stream.CancellationUnconfirmed
    | stream.DrainProofLost
    | stream.TransportFailed(..)
    | stream.StreamDisconnected(..)
    | stream.MalformedStream(..)
    | stream.RecoverableStreamCorruption(..)
    | stream.UnmappedStopReason(..)
    | stream.NoIdentity(..)
    | stream.UnknownProvider(..)
    | stream.NoSecret(..) -> None
  }
}

/// What the attempt reported, in tokens: the larger of the provider's total
/// and the sum of its four buckets. A request with no usage reports 0.
fn reported_tokens(report: accounting.RequestAccounting) -> Int {
  let usage = accounting.total(report)
  let summed = usage.input + usage.output + usage.cache_read + usage.cache_write
  int.max(0, int.max(usage.total_tokens, summed))
}

/// The charge for a request that settled, from the evidence its usage
/// carries: complete usage is charged as reported (the output cap bounds it),
/// partial usage as the larger of what was reported and the reservation, and
/// usage the provider did not report as the reservation. No number is guessed:
/// a missing figure is replaced by the reservation, never by zero.
///
/// ## Examples
///
/// ```gleam
/// // Complete usage of 103 tokens against a reservation of 51_216 is 103.
/// // No usage reported is 51_216.
/// ```
pub fn settled_charge(
  report: accounting.RequestAccounting,
  reservation reservation: Int,
) -> Int {
  let reserved = int.max(reservation, 0)
  let reported = reported_tokens(report)

  // The evidence says how much of the figure the provider vouched for.
  case accounting.total(report).evidence {
    usage_evidence.Remote(
      _,
      usage_evidence.Reported(usage_evidence.Complete, _),
    ) -> reported
    usage_evidence.Remote(_, usage_evidence.Reported(usage_evidence.Partial, _))
    | usage_evidence.Remote(_, usage_evidence.Unreported)
    | usage_evidence.NoProvider -> int.max(reported, reserved)
  }
}

// --- the schedule ----------------------------------------------------------------

/// Records a failure and fixes the next attempt's time.
///
/// `retry_after_ms` is the provider's advice; a negative or missing value is
/// ignored and a huge one is cut to `max_wait_ms`. `now_ms` outside 0 to
/// `max_time_ms` is cut to that range.
///
/// ## Examples
///
/// ```gleam
/// // The first class A failure at time 0 schedules the next attempt at
/// // 60_000; the second schedules it 300_000 later; then every 1_800_000.
/// ```
pub fn failed(
  health: Health,
  now_ms: Int,
  class: Class,
  retry_after_ms: Option(Int),
) -> Health {
  let now = int.clamp(now_ms, 0, max_time_ms)
  let day = now / max_wait_ms

  // A failure on a day not yet counted adds a day; going back adds none.
  let #(failures, days, last_day) = case health {
    Healthy -> #(1, 1, day)
    Failing(failures: before, days: counted, last_day: seen, ..) ->
      case day > seen {
        True -> #(before + 1, counted + 1, day)
        False -> #(before + 1, counted, seen)
      }
  }

  let delay = delay_ms(class, failures, days, retry_after_ms)
  Failing(
    failures:,
    days:,
    last_day:,
    class:,
    last_ms: now,
    next_at_ms: now + delay,
  )
}

/// The wait before the next attempt, in milliseconds, between one minute and
/// one day.
fn delay_ms(
  class: Class,
  failures: Int,
  days: Int,
  advice: Option(Int),
) -> Int {
  let hint = int.clamp(option.unwrap(advice, 0), 0, max_wait_ms)

  // After seven separate days of failures every class tries once a day.
  case days >= long_failure_days {
    True -> max_wait_ms
    False ->
      case class {
        A -> int.max(hint, ladder(failures, half_hour_ms))
        B -> int.max(hint, ladder(failures, six_hours_ms))
        Terminal -> six_hours_ms
      }
  }
}

/// One minute, then five, then the steady interval.
fn ladder(failures: Int, steady_ms: Int) -> Int {
  case failures {
    1 -> minute_ms
    2 -> five_minutes_ms
    _ -> steady_ms
  }
}

/// Forgets every ladder and the count of failed days.
///
/// ## Examples
///
/// ```gleam
/// assert insight_failure.succeeded() == insight_failure.Healthy
/// ```
pub fn succeeded() -> Health {
  Healthy
}

/// Whether an attempt may start now.
///
/// The timer is due at the scheduled time, or when that time is more than a
/// day plus `clock_slack_ms` ahead (the clock moved back far). A session being
/// opened also starts a terminal failure's attempt, but not within a minute of
/// the last attempt. Try again always starts one at once. A healthy state
/// always may.
///
/// ## Examples
///
/// ```gleam
/// assert insight_failure.may_attempt(insight_failure.Healthy,
///   insight_failure.Timer, 0)
/// ```
pub fn may_attempt(health: Health, trigger: Trigger, now_ms: Int) -> Bool {
  let now = int.clamp(now_ms, 0, max_time_ms)

  // Only the timer is bound to the schedule alone; the two triggers a person
  // causes start an attempt earlier, an open after a one-minute floor.
  case health, trigger {
    Healthy, _ -> True
    Failing(..), TryAgain -> True
    Failing(class: Terminal, last_ms:, ..), Opened ->
      now - last_ms >= minute_ms || last_ms - now > clock_slack_ms
    Failing(next_at_ms:, ..), Opened | Failing(next_at_ms:, ..), Timer ->
      now >= next_at_ms || next_at_ms - now > max_wait_ms + clock_slack_ms
  }
}

/// The time of the next scheduled attempt, when failing.
///
/// ## Examples
///
/// ```gleam
/// assert insight_failure.next_at(insight_failure.Healthy) == None
/// ```
pub fn next_at(health: Health) -> Option(Int) {
  case health {
    Healthy -> None
    Failing(next_at_ms:, ..) -> Some(next_at_ms)
  }
}

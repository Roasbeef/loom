//// What a failed insights request is, what it costs, and when to try again.
////
//// ## Flow
////
//// `assess` → `failed` → `may_attempt`; a success calls `succeeded`.
////
//// 1. `assess` turns the typed error, the request's accounting and whether
////    the stream had started into a `Class` and a token charge
////    (protocol-change/135, section 9, "Failures: four outcomes").
//// 2. `failed` records the failure in a `Health` value and fixes the time of
////    the next attempt from the failure's class, the number of failures in a
////    row, the provider's advice and the time since the first failure.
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

/// Whether any of the response had begun to stream.
pub type Progress {
  /// Only a status line, or nothing, had arrived.
  NotStarted

  /// A stream had begun, so the provider may have generated output.
  Started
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
    /// When the first failure of the run happened.
    since_ms: Int,
    /// How many failures in a row, at least 1.
    failures: Int,
    /// The class of the latest failure.
    class: Class,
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

/// Seven days of failures in a row.
pub const long_failure_ms = 604_800_000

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
/// rules, in order:
///
/// 1. No attempt reached the provider (`accounting.attempts == 0`): class A,
///    charge 0.
/// 2. No error: class B, charge `max(reported, reservation)`.
/// 3. An HTTP status line the retry policy calls retryable: class A and
///    charge 0 under 4xx, class B and the larger charge otherwise.
/// 4. A retryable error of any other kind (the stream, the transport):
///    class B and the larger charge.
/// 5. Anything the retry policy calls terminal: class Terminal; charge 0 for
///    a status line before any stream, the larger charge once a stream
///    began.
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
  progress: Progress,
  reservation reservation: Int,
) -> Assessment {
  let larger = int.max(reported_tokens(report), int.max(reservation, 0))

  // A request that never reached the provider cannot have been billed.
  case accounting.attempts(report) == 0 {
    True -> Assessment(class: A, charge: 0)
    False -> assess_error(error, progress, larger)
  }
}

/// Class and charge once the request is known to have reached the provider.
fn assess_error(
  error: Option(ProviderError),
  progress: Progress,
  larger: Int,
) -> Assessment {
  // A local timeout or lost proof has no error, and what the provider
  // billed is unknown.
  case error {
    None -> Assessment(class: B, charge: larger)
    Some(found) ->
      assess_provider(stream.underlying_error(found), progress, larger)
  }
}

/// Class and charge for one provider error, already unwrapped.
fn assess_provider(
  error: ProviderError,
  progress: Progress,
  larger: Int,
) -> Assessment {
  case error {
    // A status line: retryable under 4xx is a try-again-later answer and
    // bills nothing; retryable otherwise (5xx) may have billed.
    stream.HttpError(status:, ..) ->
      case retry.classify(error), status >= 400 && status < 500 {
        retry.Terminal, _ -> Assessment(class: Terminal, charge: 0)
        _, True -> Assessment(class: A, charge: 0)
        _, False -> Assessment(class: B, charge: larger)
      }

    // Every other kind of error happens after the request was sent.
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
    | stream.NoSecret(..) -> assess_after_send(error, progress, larger)
  }
}

/// The non-status errors: retryable ones are class B, terminal ones are
/// charged only when a stream had begun.
fn assess_after_send(
  error: ProviderError,
  progress: Progress,
  larger: Int,
) -> Assessment {
  case retry.classify(error), progress {
    retry.Terminal, NotStarted -> Assessment(class: Terminal, charge: 0)
    retry.Terminal, Started -> Assessment(class: Terminal, charge: larger)
    _, _ -> Assessment(class: B, charge: larger)
  }
}

/// Whether a stream could have begun, as far as the error shows: an HTTP
/// status line never carries a stream, any other error does.
///
/// ## Examples
///
/// ```gleam
/// assert insight_failure.progress_of(stream.TransportFailed("x"))
///   == insight_failure.Started
/// ```
pub fn progress_of(error: ProviderError) -> Progress {
  case stream.underlying_error(error) {
    stream.HttpError(..) -> NotStarted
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
    | stream.NoSecret(..) -> Started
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
    usage_evidence.Remote(_, usage_evidence.Reported(usage_evidence.Partial, _)) ->
      int.max(reported, reserved)
    usage_evidence.Remote(_, usage_evidence.Unreported)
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
  let now = clamp(now_ms, 0, max_time_ms)

  // The first failure of a run starts the seven-day count.
  let #(since, failures) = case health {
    Healthy -> #(now, 1)
    Failing(since_ms:, failures:, ..) -> #(since_ms, failures + 1)
  }

  let delay = delay_ms(class, failures, elapsed(since, now), retry_after_ms)
  Failing(since_ms: since, failures:, class:, next_at_ms: now + delay)
}

/// The wait before the next attempt, in milliseconds, between one minute and
/// one day.
fn delay_ms(
  class: Class,
  failures: Int,
  elapsed_ms: Int,
  advice: Option(Int),
) -> Int {
  let hint = clamp(option.unwrap(advice, 0), 0, max_wait_ms)

  // After seven days of failures in a row every class tries once a day.
  case elapsed_ms >= long_failure_ms {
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

/// Forgets every ladder and the seven-day count.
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
/// day ahead (the clock moved back). A session being opened also starts a
/// terminal failure's attempt, and Try again always starts one. A healthy
/// state always may.
///
/// ## Examples
///
/// ```gleam
/// assert insight_failure.may_attempt(insight_failure.Healthy,
///   insight_failure.Timer, 0)
/// ```
pub fn may_attempt(health: Health, trigger: Trigger, now_ms: Int) -> Bool {
  let now = clamp(now_ms, 0, max_time_ms)

  // Only the timer is bound to the schedule; the two triggers a person
  // causes start an attempt earlier.
  case health, trigger {
    Healthy, _ -> True
    Failing(..), TryAgain -> True
    Failing(class: Terminal, ..), Opened -> True
    Failing(next_at_ms:, ..), Opened | Failing(next_at_ms:, ..), Timer ->
      now >= next_at_ms || next_at_ms - now > max_wait_ms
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

/// Elapsed time, never negative: a clock that went back counts as zero.
fn elapsed(since: Int, now: Int) -> Int {
  int.max(0, now - since)
}

/// `value` held to `low` through `high`.
fn clamp(value: Int, low: Int, high: Int) -> Int {
  int.min(high, int.max(low, value))
}

//// What the daemon has asked of Jev since it started, counted.
////
//// Jev is a paid service with its own failure modes, and the daemon calls it
//// from more than one process: the project actor's routing pass and the live
//// verdict run each hold the shared client. An operator who wants to know the
//// spend and the failure rate should not have to read the ledger, which holds
//// the tokens of a decision that was made and nothing of a request that
//// failed. This module is the one tally both callers feed.
////
//// ## Two kinds of count
////
//// A **sample** is one use of the transport: how it ended, how long it took
//// and the tokens the service reported. The transport sends one after each
//// call. A **fallback** is a routing outcome one level up, where the service
//// answered and the answers did not settle the trigger (`low_clarity`) or the
//// call failed and the trigger went to the model router. The project actor
//// reports those by their ledger word, so this module needs no knowledge of
//// routing.
////
//// ## Flow
////
//// `start` → `record` / `fell_back` → `read`
////
//// 1. `start` runs one actor that holds a `Totals`.
//// 2. `record` and `fell_back` send it a message and return at once, so the
////    exchange never waits on the tally.
//// 3. `read` asks for the totals under a bound and answers `None` when the
////    actor did not reply in time or is gone, which a reader draws as "no
////    count".
////
//// ## Counts by feature
////
//// Every feature that uses the shared client adds to the same totals, so a
//// count on the board is the daemon's use of Jev and not one feature's. When a
//// second feature exists, the plan is a `by_feature` field of `Totals`: a
//// dictionary from a feature's word to the same counts, filled from a `Sample`
//// that carries the feature, and an additive `by_feature` object on the board.
//// Until then the board counts include every feature.
////
//// The counts live in memory for the life of the daemon process and are not
//// replayed. They answer "what has this daemon spent since it started", and the
//// ledger stays the record of any single decision.

import broker/internal/call
import core/json.{type JsonValue}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import weft/actor

/// How one use of the transport ended.
pub type Outcome {
  /// The service answered with a valid answer.
  Answered

  /// No key was held, so nothing was sent.
  WithoutKey

  /// The exchange failed or the service refused: the connection, the bound, an
  /// oversized body or a status other than 200.
  Unreachable

  /// The service answered 200 with a body that was not a valid answer.
  Malformed
}

/// One use of the transport.
pub type Sample {
  Sample(
    /// How it ended.
    outcome: Outcome,
    /// Milliseconds from sending to the end of the exchange, or zero when
    /// nothing was sent.
    elapsed_ms: Int,
    /// Input tokens the service reported, or zero when it gave none.
    input_tokens: Int,
    /// Output tokens the service reported, or zero when it gave none.
    output_tokens: Int,
  )
}

/// What has been counted. Every field only grows.
pub type Totals {
  Totals(
    /// Requests sent: every use that was not `WithoutKey`.
    requests: Int,
    /// Of those, the answered ones.
    answered: Int,
    /// Of those, the ones that got no usable reply.
    unreachable: Int,
    /// Of those, the ones whose reply was refused.
    malformed: Int,
    /// Uses that sent nothing for want of a key.
    without_key: Int,
    /// The milliseconds of every request sent, added.
    elapsed_ms: Int,
    /// Input tokens reported, added.
    input_tokens: Int,
    /// Output tokens reported, added.
    output_tokens: Int,
    /// Triggers left to the model router, by the ledger's reason word.
    fallbacks: Dict(String, Int),
  )
}

/// The actor's mailbox.
pub type Message {
  /// One use of the transport ended.
  Record(sample: Sample)

  /// One trigger was left to the model router, for this ledger reason.
  FellBack(reason: String)

  /// Reply with the tally as it stands.
  Read(reply: Subject(Totals))

  /// Stop counting. The daemon never sends this, and a test uses it to see how
  /// a reader behaves when the meter is gone.
  Stop
}

/// A tally with nothing counted.
///
/// ## Examples
///
/// ```gleam
/// assert jev_meter.empty().requests == 0
/// ```
pub fn empty() -> Totals {
  Totals(
    requests: 0,
    answered: 0,
    unreachable: 0,
    malformed: 0,
    without_key: 0,
    elapsed_ms: 0,
    input_tokens: 0,
    output_tokens: 0,
    fallbacks: dict.new(),
  )
}

/// Adds one use of the transport to a tally.
///
/// ## Examples
///
/// ```gleam
/// let seen = jev_meter.add(jev_meter.empty(), jev_meter.Sample(jev_meter.Answered, 40, 120, 3))
/// assert seen.requests == 1 && seen.input_tokens == 120
/// ```
pub fn add(totals: Totals, sample: Sample) -> Totals {
  // A use with no key sent nothing, so it adds no request and no time.
  case sample.outcome {
    WithoutKey -> Totals(..totals, without_key: totals.without_key + 1)
    Answered -> Totals(..sent(totals, sample), answered: totals.answered + 1)
    Unreachable ->
      Totals(..sent(totals, sample), unreachable: totals.unreachable + 1)
    Malformed -> Totals(..sent(totals, sample), malformed: totals.malformed + 1)
  }
}

/// A tally with one request, its time and its tokens added, whatever became of
/// it. The caller adds the outcome's own count.
fn sent(totals: Totals, sample: Sample) -> Totals {
  Totals(
    ..totals,
    requests: totals.requests + 1,
    elapsed_ms: totals.elapsed_ms + sample.elapsed_ms,
    input_tokens: totals.input_tokens + sample.input_tokens,
    output_tokens: totals.output_tokens + sample.output_tokens,
  )
}

/// Adds one trigger left to the model router, under the ledger's word for why.
///
/// ## Examples
///
/// ```gleam
/// let seen = jev_meter.add_fallback(jev_meter.empty(), "low_clarity")
/// assert jev_meter.fallbacks(seen) == [#("low_clarity", 1)]
/// ```
pub fn add_fallback(totals: Totals, reason: String) -> Totals {
  Totals(
    ..totals,
    fallbacks: dict.upsert(totals.fallbacks, reason, fn(held) {
      option.unwrap(held, 0) + 1
    }),
  )
}

/// The fallbacks by reason, in reason order, so a reader's output does not
/// depend on how a dictionary happened to iterate.
///
/// ## Examples
///
/// ```gleam
/// assert jev_meter.fallbacks(jev_meter.empty()) == []
/// ```
pub fn fallbacks(totals: Totals) -> List(#(String, Int)) {
  dict.to_list(totals.fallbacks)
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
}

/// A tally as the `jev` object the board reply carries. Every key is a count,
/// and `fallbacks` is an object of counts keyed by the ledger's reason word.
///
/// ## Examples
///
/// ```gleam
/// // jev_meter.json_of(jev_meter.empty()) -> {"requests":0,...,"fallbacks":{}}
/// ```
pub fn json_of(totals: Totals) -> JsonValue {
  json.Object([
    #("requests", json.Int(totals.requests)),
    #("answered", json.Int(totals.answered)),
    #("unreachable", json.Int(totals.unreachable)),
    #("malformed", json.Int(totals.malformed)),
    #("without_key", json.Int(totals.without_key)),
    #("elapsed_ms", json.Int(totals.elapsed_ms)),
    #("input_tokens", json.Int(totals.input_tokens)),
    #("output_tokens", json.Int(totals.output_tokens)),
    #(
      "fallbacks",
      json.Object(
        list.map(fallbacks(totals), fn(entry) { #(entry.0, json.Int(entry.1)) }),
      ),
    ),
  ])
}

/// The running tally.
pub opaque type Meter {
  Meter(subject: Subject(Message))
}

/// Starts the tally. It is linked to the process that starts it, which is the
/// daemon's startup; a meter that stops leaves its callers' sends to a dead
/// subject, which is dropped, and `read` answers `None`.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(meter) = jev_meter.start()
/// ```
pub fn start() -> Result(Meter, actor.StartError) {
  actor.new(empty())
  |> actor.on_message(handle)
  |> actor.start
  |> result_of
}

/// The meter of a started actor.
fn result_of(
  started: actor.StartResult(Subject(Message)),
) -> Result(Meter, actor.StartError) {
  case started {
    Ok(running) -> Ok(Meter(subject: running.data))
    Error(failed) -> Error(failed)
  }
}

/// Applies one message to the tally.
fn handle(totals: Totals, message: Message) -> actor.Next(Totals, Message) {
  // A read answers with what is held, and the other two messages add to it.
  case message {
    Record(sample:) -> actor.continue(add(totals, sample))
    FellBack(reason:) -> actor.continue(add_fallback(totals, reason))
    Read(reply:) -> {
      process.send(reply, totals)
      actor.continue(totals)
    }
    Stop -> actor.stop()
  }
}

/// Counts one use of the transport and returns at once.
///
/// ## Examples
///
/// ```gleam
/// // jev_meter.record(meter, jev_meter.Sample(jev_meter.Answered, 40, 120, 3))
/// ```
pub fn record(meter: Meter, sample: Sample) -> Nil {
  process.send(meter.subject, Record(sample:))
}

/// Counts one trigger left to the model router and returns at once.
///
/// ## Examples
///
/// ```gleam
/// // jev_meter.fell_back(meter, "low_clarity")
/// ```
pub fn fell_back(meter: Meter, reason: String) -> Nil {
  process.send(meter.subject, FellBack(reason:))
}

/// The tally, or `None` when the actor did not answer within `within_ms` or is
/// gone. A dead meter answers at once, since the call monitors it, and a reply
/// that arrives after the timeout is a single small term that the caller's
/// mailbox may hold until it exits, which `broker/internal/call` documents. A
/// board read survives a wedged or dead meter and is drawn without the count.
///
/// ## Examples
///
/// ```gleam
/// // jev_meter.read(meter, 200) -> Some(totals)
/// ```
pub fn read(meter: Meter, within_ms: Int) -> Option(Totals) {
  case call.try_call(meter.subject, waiting: within_ms, sending: Read) {
    Ok(totals) -> Some(totals)
    Error(_) -> None
  }
}

/// Stops the meter. A reader after this gets `None`, and a sender's message is
/// dropped.
///
/// ## Examples
///
/// ```gleam
/// // jev_meter.stop(meter)
/// ```
pub fn stop(meter: Meter) -> Nil {
  process.send(meter.subject, Stop)
}

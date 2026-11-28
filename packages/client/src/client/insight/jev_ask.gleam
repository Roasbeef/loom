//// Sends one session's Jev request and keeps the answer as a record.
////
//// `client/insight/jev_request` builds the request and orders the answers
//// without touching the network. This module is the one step in between: it
//// hands the request to the daemon's Jev transport, `client/jev`, times the
//// exchange, and turns the answer into a `jev_record.Record`. It holds no key
//// of its own. The key lives inside the transport's `Client`, which sends it
//// as a header and nowhere else, so nothing here can print or log it.
////
//// ## Flow
////
//// `ask` → `accepted` → `record_of`
////
//// 1. `ask` reads the clock, then sends the request through the transport
////    (`client/jev`, one function). A failure to get an answer is returned as one word. The
////    word is the transport's own name for it, which carries no response
////    text, so it is safe to print and to keep in a report.
//// 2. `accepted` lets an answer through only when the model name it reports
////    is one the routing code would accept, since the name is the one string
////    in a response that is not a label this harness supplied.
//// 3. `record_of` fills the record with the request body, the row keys, the
////    probabilities, the usage and the elapsed time.

import client/insight/jev_record.{type Record}
import client/insight/jev_request.{type Built, type Weighed}
import client/jev as transport
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import jevelin
import project/jev

/// Asks Jev about one session and returns what it said, or why it said
/// nothing.
///
/// `now_ms` is a monotonic clock, so the latency holds across a change of the
/// wall clock. A request that fails is not retried: the comparison reports
/// the session as unavailable and a later run asks again.
///
/// ## Examples
///
/// ```gleam
/// // jev_ask.ask(client, "session-1", built, now) -> Ok(record)
/// ```
pub fn ask(
  from: transport.Client,
  session: String,
  built: Built,
  now_ms: fn() -> Int,
) -> Result(Record, String) {
  let started = now_ms()

  // The failure is named by the transport's own constructor, which carries
  // no text of the response.
  use answered <- result.try(
    transport.evaluate(from, built.request) |> result.map_error(string.inspect),
  )
  let elapsed = int.max(0, now_ms() - started)

  use kept <- result.map(accepted(answered))

  record_of(session, built, kept, elapsed)
}

/// The answer, when the model it names is one the routing code would accept.
/// The name is shown in the report and kept in a file, so it is held to the
/// same characters.
fn accepted(
  answered: jevelin.Evaluation(List(Weighed)),
) -> Result(jevelin.Evaluation(List(Weighed)), String) {
  // The name is the one string in a response that is not a label this
  // harness supplied, so a name with other characters refuses the answer.
  case jev.valid_model(answered.model) {
    True -> Ok(answered)
    False -> Error("InvalidModel")
  }
}

/// The record of an accepted answer.
fn record_of(
  session: String,
  built: Built,
  answered: jevelin.Evaluation(List(Weighed)),
  elapsed: Int,
) -> Record {
  jev_record.Record(
    session:,
    model: answered.model,
    body: jevelin.http_request(built.request).body,
    rows: list.map(built.rows, fn(candidate) { candidate.row.key }),
    weighed: answered.answers,
    input_tokens: answered.usage.input_tokens,
    output_tokens: answered.usage.output_tokens,
    latency_ms: elapsed,
    cap: built.cap,
  )
}

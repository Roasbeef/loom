//// What one Jev request and its answer leave behind, so the comparison can be
//// scored and replayed with no spend (`client/insight/record` is the same
//// thing for the model candidate).
////
//// A record holds the request body that was sent, which is the evidence
//// `jev_request` built from one session, the rows the body numbered, the
//// probability Jev gave each, the tokens and latency of the exchange, and
//// what the request left out. A replay compares the body byte for byte, so a
//// change to the request or to the session's lane asks again. It never holds
//// the key: the key is a header built inside `client/jev`, and a record is
//// written from the decoded answer.

import client/insight/jev_request.{type Cap, type Weighed}
import client/insight/score
import gleam/dynamic/decode
import gleam/json
import gleam/result

/// One session's request and the answer it got.
pub type Record {
  Record(
    /// The session the request was built from.
    session: String,
    /// The model that answered, as the service reported it.
    model: String,
    /// The request body that was sent.
    body: String,
    /// The classifier's keys for the rows the body numbered, in its order.
    rows: List(String),
    /// What Jev gave each row, in the rows' order.
    weighed: List(Weighed),
    /// The input tokens the service billed.
    input_tokens: Int,
    /// The output tokens, which the service does not charge for.
    output_tokens: Int,
    /// How long the exchange took, in milliseconds.
    latency_ms: Int,
    /// What the request left out.
    cap: Cap,
  )
}

/// A record as the file written to disk.
///
/// ## Examples
///
/// ```gleam
/// assert jev_record.decode(jev_record.encode(record)) == Ok(record)
/// ```
pub fn encode(record: Record) -> String {
  // A cap is kept as a word and a count, so a reader of the file sees what
  // the request left out without this module's types.
  let #(kind, dropped) = case record.cap {
    jev_request.Whole -> #("whole", 0)
    jev_request.RowLimit(dropped:) -> #("row_limit", dropped)
    jev_request.TokenLimit(dropped:) -> #("token_limit", dropped)
  }

  json.object([
    #("session", json.string(record.session)),
    #("model", json.string(record.model)),
    #("body", json.string(record.body)),
    #("rows", json.array(record.rows, json.string)),
    #(
      "weighed",
      json.array(record.weighed, fn(each) {
        json.object([
          #("row", json.int(each.row)),
          #("points", json.int(each.points)),
        ])
      }),
    ),
    #("input_tokens", json.int(record.input_tokens)),
    #("output_tokens", json.int(record.output_tokens)),
    #("latency_ms", json.int(record.latency_ms)),
    #("cap", json.string(kind)),
    #("dropped", json.int(dropped)),
  ])
  |> json.to_string
}

/// The record in a file, or why it could not be read.
///
/// ## Examples
///
/// ```gleam
/// assert jev_record.decode("{}") == Error("the file is not a Jev record")
/// ```
pub fn decode(text: String) -> Result(Record, String) {
  let weighed = {
    use row <- decode.field("row", decode.int)
    use points <- decode.field("points", decode.int)
    decode.success(jev_request.Weighed(row:, points:))
  }
  let reader = {
    use session <- decode.field("session", decode.string)
    use model <- decode.field("model", decode.string)
    use body <- decode.field("body", decode.string)
    use rows <- decode.field("rows", decode.list(decode.string))
    use weighed <- decode.field("weighed", decode.list(weighed))
    use input_tokens <- decode.field("input_tokens", decode.int)
    use output_tokens <- decode.field("output_tokens", decode.int)
    use latency_ms <- decode.field("latency_ms", decode.int)
    use kind <- decode.field("cap", decode.string)
    use dropped <- decode.field("dropped", decode.int)

    // A word this module did not write is a failure of the whole record, not
    // a cap guessed from it.
    case cap_of(kind, dropped) {
      Ok(cap) ->
        decode.success(Record(
          session:,
          model:,
          body:,
          rows:,
          weighed:,
          input_tokens:,
          output_tokens:,
          latency_ms:,
          cap:,
        ))
      Error(Nil) ->
        decode.failure(
          Record("", "", "", [], [], 0, 0, 0, jev_request.Whole),
          "a known cap",
        )
    }
  }

  json.parse(text, reader)
  |> result.replace_error("the file is not a Jev record")
}

/// The record as the run `score` reads: Jev's order and what it cost.
///
/// ## Examples
///
/// ```gleam
/// assert jev_record.run(record).order == [2, 1, 3]
/// ```
pub fn run(record: Record) -> score.JevRun {
  score.JevRun(
    order: jev_request.order(record.weighed),
    model: record.model,
    input_tokens: record.input_tokens,
    output_tokens: record.output_tokens,
    latency_ms: record.latency_ms,
    cap: record.cap,
  )
}

/// A cap from the words the file keeps it as.
fn cap_of(kind: String, dropped: Int) -> Result(Cap, Nil) {
  case kind, dropped >= 0 {
    "whole", _ -> Ok(jev_request.Whole)
    "row_limit", True -> Ok(jev_request.RowLimit(dropped))
    "token_limit", True -> Ok(jev_request.TokenLimit(dropped))
    _, _ -> Error(Nil)
  }
}

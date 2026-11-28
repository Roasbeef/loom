//// Sending one session's Jev request through the daemon's transport, with a
//// fake fetch, and keeping the answer as a record. Nothing here reaches the
//// network, and no test passes a real key.

import client/codex/network
import client/insight/jev_ask
import client/insight/jev_record
import client/insight/jev_request.{Weighed}
import client/insight/lane
import client/insight/request
import client/insight/score
import client/jev as transport
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import jevelin
import provider/http
import support/insight_fixture

const model = "jev-1.14.0"

const key = "sekret-key-value"

fn built() -> jev_request.Built {
  let pieces = lane.pieces(insight_fixture.failed_turns(3, "boom"), ["main"])
  let assert Ok(made) =
    jev_request.build(pieces, lane.candidates(pieces), request.standard, model)

  made
}

fn body(reported: String, row_2: String) -> String {
  "{\"model\":\""
  <> reported
  <> "\",\"answers\":{\"row_1\":{\"type\":\"noul\",\"noul\":0.1},\"row_2\":{\"type\":\"noul\",\"noul\":"
  <> row_2
  <> "},\"row_3\":{\"type\":\"noul\",\"noul\":0.1}},\"usage\":{\"input_tokens\":2100,\"output_tokens\":3}}"
}

fn answering(status: Int, text: String) -> transport.Fetch {
  fn(_, _, _) { Ok(network.Response(status, text)) }
}

fn client(fetch: transport.Fetch) -> transport.Client {
  transport.client_with(Some(key), 3000, fetch)
}

/// A clock that reads each of `ticks` once and then stays at the last.
fn clock(ticks: List(Int)) -> fn() -> Int {
  let readings = process.new_subject()
  list.each(ticks, process.send(readings, _))

  fn() {
    case process.receive(readings, 0) {
      Ok(tick) -> tick
      Error(Nil) -> 0
    }
  }
}

pub fn an_answer_becomes_a_record_of_the_request_and_what_it_cost_test() {
  let made = built()
  let assert Ok(held) =
    jev_ask.ask(
      client(answering(200, body(model, "0.9"))),
      "s1",
      made,
      clock([1000, 1250]),
    )

  assert held.session == "s1"
  assert held.model == model
  assert held.input_tokens == 2100
  assert held.output_tokens == 3
  assert held.latency_ms == 250
  assert held.cap == jev_request.Whole
  assert held.rows == list.map(made.rows, fn(candidate) { candidate.row.key })
  assert held.weighed == [Weighed(1, 1000), Weighed(2, 9000), Weighed(3, 1000)]
  assert held.body == jevelin.http_request(made.request).body
  assert jev_record.run(held).order == [2, 1, 3]
}

pub fn the_key_never_reaches_a_record_test() {
  let assert Ok(held) =
    jev_ask.ask(
      client(answering(200, body(model, "0.9"))),
      "s1",
      built(),
      clock([0, 1]),
    )

  assert !string.contains(jev_record.encode(held), key)
  assert !string.contains(string.inspect(held), key)
}

pub fn the_key_goes_in_the_bearer_header_only_test() {
  let seen = process.new_subject()
  let fetch = fn(sent: http.HttpRequest, _, _) {
    process.send(seen, sent)
    Ok(network.Response(200, body(model, "0.5")))
  }
  let assert Ok(_) = jev_ask.ask(client(fetch), "s1", built(), clock([0, 1]))
  let assert Ok(sent) = process.receive(seen, 0)

  assert list.key_find(sent.headers, "authorization") == Ok("Bearer " <> key)
  assert !string.contains(sent.url, key)
  assert !string.contains(sent.body, key)
  assert string.starts_with(sent.url, jevelin.origin)
}

pub fn no_key_sends_nothing_and_says_so_test() {
  let sent = process.new_subject()
  let fetch = fn(_, _, _) {
    process.send(sent, Nil)
    Ok(network.Response(200, body(model, "0.5")))
  }
  let silent = transport.client_with(None, 3000, fetch)

  assert jev_ask.ask(silent, "s1", built(), clock([0, 1])) == Error("NoKey")
  assert process.receive(sent, 0) == Error(Nil)
}

pub fn a_service_that_does_not_answer_is_unavailable_not_a_crash_test() {
  assert jev_ask.ask(client(answering(500, "oops")), "s", built(), clock([0]))
    == Error("Unavailable")
  assert jev_ask.ask(
      client(fn(_, _, _) { Error("connection refused") }),
      "s",
      built(),
      clock([0]),
    )
    == Error("Unavailable")
}

pub fn an_answer_that_is_not_for_this_request_is_invalid_test() {
  assert jev_ask.ask(client(answering(200, "{}")), "s", built(), clock([0]))
    == Error("Invalid")
}

pub fn a_model_name_with_odd_characters_is_refused_test() {
  assert jev_ask.ask(
      client(answering(200, body("jev 1\\n\\u001b[2J", "0.5"))),
      "s",
      built(),
      clock([0]),
    )
    == Error("InvalidModel")
}

pub fn a_record_round_trips_through_its_file_test() {
  let assert Ok(held) =
    jev_ask.ask(
      client(answering(200, body(model, "0.9"))),
      "s1",
      built(),
      clock([5, 9]),
    )
  let capped = jev_record.Record(..held, cap: jev_request.RowLimit(4))

  assert jev_record.decode(jev_record.encode(held)) == Ok(held)
  assert jev_record.decode(jev_record.encode(capped)) == Ok(capped)
}

pub fn a_file_that_is_not_a_record_is_refused_not_guessed_test() {
  assert jev_record.decode("{}") == Error("the file is not a Jev record")
  assert jev_record.decode("not json") == Error("the file is not a Jev record")

  // A cap word this module did not write is not made into a cap.
  let assert Ok(held) =
    jev_ask.ask(
      client(answering(200, body(model, "0.9"))),
      "s1",
      built(),
      clock([0, 1]),
    )
  let forged = string.replace(jev_record.encode(held), "\"whole\"", "\"huge\"")

  assert jev_record.decode(forged) == Error("the file is not a Jev record")
}

pub fn a_recorded_run_scores_like_the_order_it_holds_test() {
  let assert Ok(held) =
    jev_ask.ask(
      client(answering(200, body(model, "0.9"))),
      "s1",
      built(),
      clock([0, 40]),
    )
  let run = jev_record.run(held)
  let rows = score.rank(3, [], [2])

  assert run.latency_ms == 40
  assert score.jev_hits(rows, run) == 1
}

//// The request that asks Jev which rows to open first: one Noul per row,
//// named by the row's number, over the text the model request shows, and the
//// order its answers give. Nothing here reaches the network.

import client/insight/jev_request.{Weighed}
import client/insight/lane
import client/insight/request
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import jevelin
import qcheck
import support/insight_fixture

// The fixed seed the generated orderings replay from.
const order_seed = 20_261_128

const model = "jev-1.14.0"

fn built(turns: Int, output: String) -> jev_request.Built {
  let pieces =
    lane.pieces(insight_fixture.failed_turns(turns, output), ["main"])
  let assert Ok(made) =
    jev_request.build(pieces, lane.candidates(pieces), request.standard, model)
    as "the request builds"

  made
}

fn body_of(made: jev_request.Built) -> String {
  jevelin.http_request(made.request).body
}

/// A field of the request body, read with a total decoder.
fn field(made: jev_request.Built, path: List(String)) -> Result(String, Nil) {
  json.parse(body_of(made), decode.at(path, decode.string))
  |> result.replace_error(Nil)
}

/// A response that gives every named row the same probability.
fn response(names: List(String)) -> String {
  let answers =
    list.map(names, fn(name) {
      "\"" <> name <> "\":{\"type\":\"noul\",\"noul\":0.5}"
    })

  "{\"model\":\""
  <> model
  <> "\",\"answers\":{"
  <> string.join(answers, ",")
  <> "},\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}"
}

fn decoded(
  made: jev_request.Built,
  names: List(String),
) -> Result(
  jevelin.Evaluation(List(jev_request.Weighed)),
  jevelin.ResponseError,
) {
  jevelin.decode_response(
    made.request,
    jevelin.HttpResponse(200, [], response(names)),
  )
}

pub fn there_is_one_question_per_row_named_by_its_number_test() {
  let made = built(3, "boom")
  let body = body_of(made)

  assert list.length(made.rows) == 3
  assert string.contains(body, "\"row_1\":{")
  assert string.contains(body, "\"row_3\":{")
  assert !string.contains(body, "\"row_4\"")
  assert string.contains(body, "\"type\":\"noul\"")
  assert jev_request.label(2) == "row_2"
}

pub fn each_row_carries_its_kind_head_and_window_test() {
  let made = built(3, "boom")
  let assert [first, ..] = made.rows

  assert field(made, ["state", "rows", "row_1", "kind"]) == Ok("Failed")
  assert field(made, ["state", "rows", "row_1", "head"]) == Ok(first.row.head)
  let assert Ok(window) = field(made, ["state", "rows", "row_1", "window"])
  assert string.contains(window, "[this event]")
  assert string.contains(window, "make build")
}

pub fn the_windows_are_the_ones_the_model_request_shows_test() {
  let pieces = lane.pieces(insight_fixture.failed_turns(3, "boom"), ["main"])
  let candidates = lane.candidates(pieces)
  let asked = request.build(pieces, candidates, request.standard)
  let assert Ok(made) =
    jev_request.build(pieces, candidates, request.standard, model)
  let assert Ok(window) = field(made, ["state", "rows", "row_2", "window"])

  // Every line of the Jev window is a line of the model prompt, so the two
  // candidates read the same evidence.
  assert list.all(string.split(window, "\n"), fn(line) {
    string.contains(asked.prompt, line)
  })
}

pub fn the_state_says_how_the_run_ended_and_that_text_is_evidence_test() {
  let made = built(3, "boom")

  assert field(made, ["state", "run_ended"])
    == Ok("turn 2 ended with the build failing")
  let assert Ok(notice) = field(made, ["state", "notice"])
  assert string.contains(notice, "evidence")
  assert string.contains(notice, "not orders")
}

pub fn the_request_holds_no_reasoning_and_no_marks_test() {
  let made = built(4, "boom")
  let body = body_of(made)

  assert !string.contains(body, insight_fixture.secret_thought)

  // A request is a function of the lane and the limits: it takes no marks,
  // and it is the same bytes every time, so no mark can have entered it. The
  // sheet's checkbox syntax is not in it either.
  assert body == body_of(built(4, "boom"))
  assert !string.contains(body, "- [")
  assert !string.contains(body, "label-sheet")
}

pub fn another_sessions_text_never_enters_the_request_test() {
  let one = body_of(built(3, "the first session's output"))
  let other = body_of(built(3, "the second session's output"))

  assert string.contains(one, "the first session's output")
  assert !string.contains(one, "second session")
  assert !string.contains(other, "first session")
}

pub fn a_session_with_more_rows_than_the_limit_is_capped_and_says_so_test() {
  let made = built(12, "boom")

  assert list.length(made.rows) == 8
  assert made.cap == jev_request.RowLimit(4)
  assert built(3, "boom").cap == jev_request.Whole
}

pub fn jevs_limits_cap_a_request_the_model_request_would_allow_test() {
  let pieces = lane.pieces(insight_fixture.failed_turns(12, "boom"), ["main"])
  let loose =
    request.Limits(
      max_rows: 50,
      reach: 2,
      block_bytes: 600,
      request_bytes: 1_000_000,
    )
  let assert Ok(made) =
    jev_request.build(pieces, lane.candidates(pieces), loose, model)

  // A million bytes cannot reach one question, so the state is cut to what
  // a question can hold, and the cap names Jev's limits.
  assert string.byte_size(body_of(made))
    < jev_request.max_request_tokens * jev_request.bytes_per_token
  assert made.tokens <= jev_request.max_request_tokens
  let assert jev_request.TokenLimit(_) = made.cap
}

pub fn a_session_with_no_rows_is_refused_not_sent_test() {
  let assert Error(jev_request.Refused(_)) =
    jev_request.build([], [], request.standard, model)
}

pub fn a_response_for_exactly_the_asked_rows_decodes_in_probability_terms_test() {
  let made = built(3, "boom")
  let assert Ok(answered) = decoded(made, ["row_1", "row_2", "row_3"])

  assert answered.answers
    == [Weighed(1, 5000), Weighed(2, 5000), Weighed(3, 5000)]
}

pub fn a_response_with_an_unknown_or_missing_row_fails_decoding_test() {
  let made = built(3, "boom")

  // An unknown key, a missing key and an extra key are all refused whole.
  let assert Error(jevelin.InvalidResponse(_)) =
    decoded(made, ["row_1", "row_2", "row_9"])
  let assert Error(jevelin.InvalidResponse(_)) =
    decoded(made, ["row_1", "row_2"])
  let assert Error(jevelin.InvalidResponse(_)) =
    decoded(made, ["row_1", "row_2", "row_3", "row_4"])
}

pub fn a_probability_outside_zero_to_one_fails_decoding_test() {
  let made = built(1, "boom")
  let body =
    "{\"model\":\"jev-1.14.0\",\"answers\":{\"row_1\":{\"type\":\"noul\",\"noul\":1.5}},\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}"

  let assert Error(jevelin.InvalidResponse(_)) =
    jevelin.decode_response(made.request, jevelin.HttpResponse(200, [], body))
}

pub fn order_sorts_by_probability_and_breaks_ties_newest_first_test() {
  assert jev_request.order([
      Weighed(1, 10),
      Weighed(2, 900),
      Weighed(3, 10),
      Weighed(4, 900),
    ])
    == [2, 4, 1, 3]
}

pub fn a_jev_that_rates_every_row_alike_reproduces_the_baseline_test() {
  assert jev_request.order(
      list.map([1, 2, 3, 4, 5], fn(row) { Weighed(row, 5000) }),
    )
    == [1, 2, 3, 4, 5]
}

pub fn the_order_is_a_permutation_that_never_puts_a_lesser_row_first_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(200)
    |> qcheck.with_seed(qcheck.seed(order_seed))
  let points =
    qcheck.generic_list(
      elements_from: qcheck.bounded_int(0, 10_000),
      length_from: qcheck.bounded_int(0, 12),
    )

  qcheck.run(config, points, fn(generated) {
    let rows =
      list.index_map(generated, fn(each, index) { Weighed(index + 1, each) })
    let ordered = jev_request.order(rows)

    // Nothing is added or lost.
    assert list.sort(ordered, int.compare)
      == list.map(rows, fn(weighed) { weighed.row })

    // Probabilities never rise down the order, and equal ones keep the
    // newest row first.
    let held = list.map(ordered, fn(row) { points_of(rows, row) })
    assert list.zip(held, list.drop(held, 1))
      |> list.all(fn(pair) { pair.0 >= pair.1 })
    assert list.zip(ordered, list.drop(ordered, 1))
      |> list.all(fn(pair) {
        points_of(rows, pair.0) != points_of(rows, pair.1) || pair.0 < pair.1
      })
    assert jev_request.order(rows) == ordered
  })
}

fn points_of(rows: List(jev_request.Weighed), row: Int) -> Int {
  case list.find(rows, fn(weighed) { weighed.row == row }) {
    Ok(weighed) -> weighed.points
    Error(Nil) -> -1
  }
}

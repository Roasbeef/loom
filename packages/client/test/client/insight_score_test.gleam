//// The comparison of the two orderings: newest first against the triage
//// order, scored by whether an "open first" row is among the top three, and
//// read by `evalstat`'s paired verdict with its minimum detectable effect
//// printed first.

import client/insight/answer
import client/insight/jev_request
import client/insight/score
import evalstat/verdict
import gleam/float
import gleam/int
import gleam/list
import gleam/string
import qcheck

// The fixed seed the generated sessions replay from.
const score_seed = 20_261_126

fn row(
  number: Int,
  open_first: score.OpenFirst,
  weight: answer.Weight,
) -> score.Ranked {
  score.Ranked(number, open_first, weight)
}

pub fn triage_order_sorts_by_weight_and_keeps_newest_first_within_one_test() {
  let rows = [
    row(1, score.FineToSkip, answer.Normal),
    row(2, score.OpenFirst, answer.High),
    row(3, score.FineToSkip, answer.Low),
    row(4, score.OpenFirst, answer.High),
    row(5, score.FineToSkip, answer.Normal),
  ]

  assert list.map(score.triage_order(rows), fn(ranked) { ranked.row })
    == [2, 4, 1, 5, 3]
}

pub fn a_model_that_weighs_every_row_alike_reproduces_the_baseline_test() {
  let rows = score.rank(8, [], [3, 5])

  assert score.triage_order(rows) == rows
}

pub fn a_session_passes_when_an_open_first_row_is_in_the_top_three_test() {
  let outcome =
    score.judge_session(score.Judged(
      "s",
      score.rank(8, [answer.Label(7, answer.High, "x")], [7]),
    ))

  assert outcome.baseline_hits == 0
  assert outcome.candidate_hits == 1
  assert outcome.slots == 3
}

pub fn rank_marks_unlabelled_rows_normal_and_unticked_rows_skippable_test() {
  assert score.rank(2, [answer.Label(2, answer.Low, "x")], [1])
    == [
      score.Ranked(1, score.OpenFirst, answer.Normal),
      score.Ranked(2, score.FineToSkip, answer.Low),
    ]
  assert score.rank(0, [], []) == []
}

// Thirty sessions whose open-first row is the seventh, which newest first
// never reaches. In twelve the model puts it first, in sixteen the open-first
// row is the newest and neither order misses it, and in two the model buries
// the newest under three rows it calls high. The instrument asks for spread
// between sessions before it calls a difference real, so a fixture where every
// session moved the same way would be Underpowered.
fn judged_sessions() -> List(score.Judged) {
  list.repeat(Nil, 30)
  |> list.index_map(fn(_, index) {
    let #(labels, opened) = case index {
      index if index < 12 -> #([answer.Label(7, answer.High, "x")], [7])
      index if index < 28 -> #([], [1])
      _ -> #(
        [
          answer.Label(1, answer.Low, "x"),
          answer.Label(4, answer.High, "x"),
          answer.Label(5, answer.High, "x"),
          answer.Label(6, answer.High, "x"),
        ],
        [1],
      )
    }

    score.Judged(
      "session-" <> int.to_string(index),
      score.rank(8, labels, opened),
    )
  })
}

pub fn a_model_that_finds_the_buried_row_often_enough_improves_it_test() {
  let report = score.report(judged_sessions())

  let assert verdict.Improved(effect:, ..) = report.verdict
  assert score.mde(report.verdict) != Error(Nil)
  assert float.loosely_equals(effect, 1.0 /. 3.0, tolerating: 0.001)
  assert report.high_rows == 12 + 2 * 3
  assert report.high_skipped == 2 * 3
}

pub fn a_model_that_labels_nothing_cannot_improve_on_newest_first_test() {
  let unlabelled =
    list.repeat(Nil, 30)
    |> list.index_map(fn(_, index) {
      let opened = case index % 2 {
        0 -> [1]
        _ -> [7]
      }

      score.Judged("s" <> int.to_string(index), score.rank(8, [], opened))
    })
  let report = score.report(unlabelled)

  assert list.all(report.outcomes, fn(outcome) {
    outcome.baseline_hits == outcome.candidate_hits
  })
  let assert verdict.Underpowered(..) = report.verdict
  assert score.report([]).verdict == verdict.Incomplete("no counted trials")
}

pub fn the_report_prints_the_minimum_detectable_effect_first_test() {
  let text = score.render(score.report(judged_sessions()), ["a note"])
  let assert [first, ..] = string.split(text, "\n")

  assert string.starts_with(first, "Minimum detectable effect: ")
  assert string.contains(text, "Verdict: Improved")
  assert string.contains(text, "Check the high-rows line below.")
  assert string.contains(text, "a note")
  assert string.contains(text, "High rows the owner would skip: 6 of 18")
}

pub fn a_session_with_no_spread_is_underpowered_not_decided_test() {
  let same =
    list.repeat(Nil, 30)
    |> list.index_map(fn(_, index) {
      score.Judged("s" <> int.to_string(index), score.rank(8, [], [1]))
    })

  let assert verdict.Underpowered(..) = score.report(same).verdict
}

pub fn the_triage_order_is_a_permutation_with_a_stable_top_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(200)
    |> qcheck.with_seed(qcheck.seed(score_seed))
  let weights =
    qcheck.generic_list(
      elements_from: qcheck.bounded_int(0, 2),
      length_from: qcheck.bounded_int(0, 12),
    )

  qcheck.run(config, weights, fn(generated) {
    let rows =
      list.index_map(generated, fn(weight, index) {
        let held = case weight {
          0 -> answer.High
          1 -> answer.Normal
          _ -> answer.Low
        }
        row(index + 1, score.FineToSkip, held)
      })
    let ordered = score.triage_order(rows)

    // Nothing is added or lost, and a row never moves below a lighter one.
    assert list.sort(list.map(ordered, fn(r) { r.row }), int.compare)
      == list.map(rows, fn(r) { r.row })
    assert score.triage_order(ordered) == ordered
  })
}

pub fn unmarked_and_crowded_sessions_are_listed_above_the_verdict_test() {
  let sessions = [
    score.Judged("a", score.rank(8, [], [])),
    score.Judged("b", score.rank(8, [], [1])),
    score.Judged("c", score.rank(8, [], [1, 2, 3, 4, 5, 6])),
  ]
  let text = score.render(score.report(sessions), [])
  let assert [_, unmarked, crowded, verdict_line, ..] = string.split(text, "\n")

  assert unmarked == "Sessions with no open-first row: 1 (sessions 1)"
  assert crowded == "Sessions with 6 or more open-first rows: 1 (sessions 3)"
  assert string.starts_with(verdict_line, "Verdict: ")
}

// A Jev run that puts the given rows first, in the order given.
fn jev_run(order: List(Int)) -> score.JevRun {
  score.JevRun(
    order:,
    model: "jev-1.14.0",
    input_tokens: 2000,
    output_tokens: 8,
    latency_ms: 200,
    cap: jev_request.Whole,
  )
}

pub fn jev_hits_count_open_first_rows_in_its_top_three_test() {
  let rows = score.rank(8, [], [2, 4, 7])

  assert score.jev_hits(rows, jev_run([7, 4, 2, 1, 3, 5, 6, 8])) == 3
  assert score.jev_hits(rows, jev_run([1, 2, 5, 3, 4, 7, 6, 8])) == 1
  assert score.jev_hits(rows, jev_run([1, 3, 5, 2, 4, 7, 6, 8])) == 0

  // A row Jev was not asked about is not in its order, so it cannot score.
  assert score.jev_hits(rows, jev_run([2])) == 1
  assert score.jev_hits(rows, jev_run([])) == 0
}

// The thirty sessions of `judged_sessions`, where Jev finds the buried
// seventh row in the twelve that have one and keeps the classifier's order
// in the rest, so its newest-first top three is untouched there.
fn compared_sessions() -> List(score.Compared) {
  list.index_map(judged_sessions(), fn(judged, index) {
    let order = case index {
      index if index < 12 -> [7, 1, 2, 3, 4, 5, 6, 8]
      _ -> [1, 2, 3, 4, 5, 6, 7, 8]
    }

    score.Compared(judged:, jev: Ok(jev_run(order)))
  })
}

pub fn the_report_has_a_jev_column_beside_the_other_two_test() {
  let report = score.compare(compared_sessions())
  let assert verdict.Improved(effect:, ..) = report.jev_verdict

  assert float.loosely_equals(effect, 12.0 /. 30.0, tolerating: 0.001)
  let text = score.render(report, [])
  assert string.contains(text, "Jev verdict, over 30 of 30 sessions: Improved")
  assert string.contains(text, "The Jev order beat newest first.")
  assert string.contains(
    text,
    "Sessions with an open-first row in Jev's top three: 30",
  )
  assert string.contains(
    text,
    "Jev input tokens 60000, output tokens 240; latency per session: mean 200 ms, slowest 200 ms",
  )
  assert string.contains(text, "Jev requests capped: 0 (0 by the row limit")
  assert string.contains(
    text,
    "- session-0: 0 / 1 / 1 (2000 in, 8 out, 200 ms)",
  )
}

pub fn a_session_jev_did_not_answer_reads_unavailable_and_the_rest_stands_test() {
  let sessions =
    list.index_map(compared_sessions(), fn(each, index) {
      case index < 10 {
        True -> score.Compared(..each, jev: Error("Unavailable"))
        False -> each
      }
    })
  let report = score.compare(sessions)
  let text = score.render(report, [])

  assert string.contains(text, "Jev verdict, over 20 of 30 sessions: ")
  assert string.contains(text, "Jev unavailable for: Unavailable")
  assert string.contains(text, "- session-0: 0 / 1 / unavailable (Unavailable)")

  // The model's verdict is the same as with no Jev at all.
  assert report.verdict == score.report(judged_sessions()).verdict
}

pub fn with_no_jev_answers_the_column_says_unavailable_and_nothing_else_moves_test() {
  let sessions =
    list.map(judged_sessions(), fn(judged) {
      score.Compared(judged:, jev: Error("no Jev record"))
    })
  let text = score.render(score.compare(sessions), [])
  let plain = score.render(score.report(judged_sessions()), [])

  assert string.contains(text, "Jev: unavailable (no Jev record).")
  assert !string.contains(text, "Jev verdict")
  assert string.contains(text, "Verdict: Improved")
  assert string.contains(text, "Minimum detectable effect: ")

  // `report` is the same comparison with Jev not run.
  assert score.report(judged_sessions()).verdict
    == score.compare(sessions).verdict
  assert string.contains(plain, "Jev: unavailable (not run).")
}

pub fn jev_is_scored_against_newest_first_over_the_sessions_it_answered_test() {
  let outcome =
    score.judge_compared(score.Compared(
      score.Judged("s", score.rank(8, [], [7])),
      Ok(jev_run([7, 1, 2])),
    ))
  let assert Ok(scored) = outcome.jev

  assert outcome.baseline_hits == 0
  assert scored.hits == 1
  assert list.length(score.jev_trials(outcome)) == 2
  assert score.jev_trials(score.judge_session(score.Judged("s", []))) == []
}

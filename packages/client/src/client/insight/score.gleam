//// The comparison the offline ordering test exists to make
//// (`docs/design-notes/insight-triage.md`, section 8.3).
////
//// Orderings of the same rows are scored against the owner's labels. The
//// baseline is newest first, which is the classifier alone. The candidate is
//// the triage order: rows sorted by the model's weight, with the classifier's
//// own order breaking ties, so a model that labels every row `normal`
//// reproduces the baseline exactly. A second candidate is Jev's order
//// (`client/insight/jev_request`): rows sorted by the probability Jev gives
//// that the owner should open them first. It is scored beside the first, on
//// the sessions Jev answered, with its tokens and latency.
////
//// ## What a session scores
////
//// A session passes an ordering when at least one row the owner marked "open
//// first" is among its top three. That is the pass-or-fail outcome
//// `evalstat` reads. The share of the top three that are "open first" is
//// scored beside it as the reward, because it has more resolution than the
//// outcome and is what separates two orderings that both pass.
////
//// ## Flow
////
//// `report` → `compare` → `judge_compared` → `trial_pair` →
//// `evalstat.paired_verdict` → `render`
////
//// 1. `judge_compared` orders one session each way and counts the hits.
//// 2. `trial_pair` states the two results as the paired trials the
////    instrument reads, one task per session, one trial each, on the arms
////    named newest_first and triage. `jev_trials` does the same for the arms
////    newest_first and jev, on the sessions Jev answered.
//// 3. `compare` asks the instrument's decision rule for a verdict over each
////    plan, and `render` prints the minimum detectable effect before
////    anything else, because a verdict on thirty sessions is read against
////    what thirty sessions could have shown. `report` is `compare` with no
////    Jev answers, so its Jev column reads unavailable.
////
//// The verdict reads its improvement the instrument's way: a positive effect
//// is the triage order passing in more sessions. An `Underpowered` or
//// `Indistinguishable` verdict means the note's answer is "do not build".

import client/insight/answer.{type Label, type Weight}
import client/insight/jev_request
import evalstat
import evalstat/pairing
import evalstat/trial.{type Trial}
import evalstat/verdict.{type Verdict}
import gleam/float
import gleam/int
import gleam/list
import gleam/order
import gleam/result
import gleam/string

/// How many rows count as the top of an ordering.
pub const top = 3

/// The arm of the classifier's own order.
pub const baseline_arm = "newest_first"

/// The arm of the triage order.
pub const candidate_arm = "triage"

/// The arm of Jev's order.
pub const jev_arm = "jev"

/// One row of a session, as the owner marked it and as the model weighed it.
pub type Ranked {
  Ranked(
    /// The row's number in the request, from one, newest first.
    row: Int,
    /// Whether the owner marked the row "open first".
    open_first: OpenFirst,
    /// The model's weight for the row. A row the answer did not label is
    /// `Normal`.
    weight: Weight,
  )
}

/// The owner's mark on a row.
pub type OpenFirst {
  /// The owner would open this row first.
  OpenFirst

  /// The owner would skip this row.
  FineToSkip
}

/// One session's rows, newest first, with the session's identity.
pub type Judged {
  Judged(
    /// The session's identity, which the report names it by.
    session: String,
    /// The rows the request asked about, newest first.
    rows: List(Ranked),
  )
}

/// What Jev did for one session: the order it gave, and what the request
/// cost.
pub type JevRun {
  JevRun(
    /// The row numbers in Jev's order, most probable first. A row the request
    /// did not ask about is not in it.
    order: List(Int),
    /// The model that answered, as the service reported it.
    model: String,
    /// The input tokens the service billed.
    input_tokens: Int,
    /// The output tokens, which the service does not charge for.
    output_tokens: Int,
    /// How long the request took, in milliseconds.
    latency_ms: Int,
    /// What the request left out.
    cap: jev_request.Cap,
  )
}

/// A session with Jev's run of it.
pub type Compared {
  Compared(
    /// The session's rows, marked and weighed by the model.
    judged: Judged,
    /// Jev's run, or in words why there is none, such as that there was no
    /// key.
    jev: Result(JevRun, String),
  )
}

/// Jev's order scored on one session.
pub type JevScore {
  JevScore(
    /// "Open first" rows among Jev's top three.
    hits: Int,
    /// The run that was scored.
    run: JevRun,
  )
}

/// How one session fared under each ordering.
pub type Outcome {
  Outcome(
    /// The session's identity.
    session: String,
    /// "Open first" rows among the newest-first top three.
    baseline_hits: Int,
    /// "Open first" rows among the triage top three.
    candidate_hits: Int,
    /// How many rows the top three could hold, which is fewer than three for
    /// a session with fewer rows.
    slots: Int,
    /// Jev's score, or why Jev gave none.
    jev: Result(JevScore, String),
  )
}

/// The whole comparison.
pub type Report {
  Report(
    /// Each session's outcome, in the order they were given.
    outcomes: List(Outcome),
    /// The instrument's verdict over the paired outcomes.
    verdict: Verdict,
    /// The instrument's verdict on Jev's order against newest first, over the
    /// sessions Jev answered. With none it is the instrument's verdict on no
    /// trials, which `render` does not print.
    jev_verdict: Verdict,
    /// How many `high` rows the model gave across all sessions.
    high_rows: Int,
    /// How many of those the owner marked "fine to skip".
    high_skipped: Int,
    /// The positions, from one, of the sessions with no "open first" row.
    /// Such a session passes neither ordering, so it may be one the owner
    /// never marked.
    unmarked: List(Int),
    /// The positions of the sessions with `crowded_from` or more "open first"
    /// rows. Newest first passes such a session by construction.
    crowded: List(Int),
  )
}

/// How many "open first" rows make a session pass newest first whatever the
/// model does: six rows leave at most two of eight skippable, so any three
/// rows include one.
pub const crowded_from = 6

/// The rows of a session as the owner marked them and the model weighed
/// them, newest first.
///
/// `asked` is how many rows the request numbered, `labels` the model's parsed
/// answer, and `opened` the numbers of the rows the owner ticked. A row the
/// model did not label is `Normal`, so a session with no answer scores both
/// orderings alike.
///
/// ## Examples
///
/// ```gleam
/// assert score.rank(2, [answer.Label(2, answer.High, "x")], [2])
///   == [score.Ranked(1, score.FineToSkip, answer.Normal), score.Ranked(2, score.OpenFirst, answer.High)]
/// ```
pub fn rank(
  asked: Int,
  labels: List(Label),
  opened: List(Int),
) -> List(Ranked) {
  list.repeat(Nil, asked)
  |> list.index_map(fn(_, index) {
    let row = index + 1

    Ranked(
      row:,
      open_first: case list.contains(opened, row) {
        True -> OpenFirst
        False -> FineToSkip
      },
      weight: case list.find(labels, fn(label) { label.row == row }) {
        Ok(label) -> label.weight
        Error(Nil) -> answer.Normal
      },
    )
  })
}

/// The rows ordered by weight, the classifier's order breaking ties.
///
/// ## Examples
///
/// ```gleam
/// assert score.triage_order([score.Ranked(1, score.FineToSkip, answer.Low), score.Ranked(2, score.OpenFirst, answer.High)])
///   == [score.Ranked(2, score.OpenFirst, answer.High), score.Ranked(1, score.FineToSkip, answer.Low)]
/// ```
pub fn triage_order(rows: List(Ranked)) -> List(Ranked) {
  list.index_map(rows, fn(ranked, index) {
    #(position(ranked.weight), index, ranked)
  })
  |> list.sort(fn(left, right) {
    case int.compare(left.0, right.0) {
      order.Eq -> int.compare(left.1, right.1)
      other -> other
    }
  })
  |> list.map(fn(entry) { entry.2 })
}

/// A weight as the position it sorts at.
fn position(weight: Weight) -> Int {
  case weight {
    answer.High -> 0
    answer.Normal -> 1
    answer.Low -> 2
  }
}

/// How many "open first" rows are among the first `top` of an ordering.
///
/// ## Examples
///
/// ```gleam
/// assert score.hits([score.Ranked(1, score.OpenFirst, answer.Normal)]) == 1
/// ```
pub fn hits(order: List(Ranked)) -> Int {
  list.take(order, top)
  |> list.count(fn(ranked) { ranked.open_first == OpenFirst })
}

/// Scores one session under the baseline and the triage order, with no Jev
/// answer.
///
/// ## Examples
///
/// ```gleam
/// assert score.judge_session(score.Judged("s", [])).slots == 0
/// ```
pub fn judge_session(judged: Judged) -> Outcome {
  judge_compared(Compared(judged:, jev: Error("not run")))
}

/// Scores one session under every ordering it has.
///
/// ## Examples
///
/// ```gleam
/// let outcome = score.judge_compared(score.Compared(score.Judged("s", []), Error("no key")))
/// assert outcome.jev == Error("no key")
/// ```
pub fn judge_compared(compared: Compared) -> Outcome {
  let judged = compared.judged

  Outcome(
    session: judged.session,
    baseline_hits: hits(judged.rows),
    candidate_hits: hits(triage_order(judged.rows)),
    slots: int.min(top, list.length(judged.rows)),
    jev: result.map(compared.jev, fn(run) {
      JevScore(hits: jev_hits(judged.rows, run), run:)
    }),
  )
}

/// How many "open first" rows are among the first `top` rows of Jev's order.
///
/// ## Examples
///
/// ```gleam
/// assert score.jev_hits(score.rank(3, [], [2]), run) == 1
/// ```
pub fn jev_hits(rows: List(Ranked), run: JevRun) -> Int {
  let first = list.take(run.order, top)

  list.count(rows, fn(ranked) {
    ranked.open_first == OpenFirst && list.contains(first, ranked.row)
  })
}

/// The two paired trials of one session: its outcome under each arm.
///
/// ## Examples
///
/// ```gleam
/// assert list.length(score.trial_pair(score.judge_session(score.Judged("s", [])))) == 2
/// ```
pub fn trial_pair(outcome: Outcome) -> List(Trial) {
  [
    one_trial(outcome, baseline_arm, outcome.baseline_hits),
    one_trial(outcome, candidate_arm, outcome.candidate_hits),
  ]
}

/// The two paired trials of a session Jev answered, newest first against
/// Jev, and none for a session it did not.
///
/// ## Examples
///
/// ```gleam
/// assert score.jev_trials(score.judge_session(score.Judged("s", []))) == []
/// ```
pub fn jev_trials(outcome: Outcome) -> List(Trial) {
  case outcome.jev {
    Ok(scored) -> [
      one_trial(outcome, baseline_arm, outcome.baseline_hits),
      one_trial(outcome, jev_arm, scored.hits),
    ]
    Error(_) -> []
  }
}

/// One arm's trial: a pass when the top three held an "open first" row, with
/// the share of the top three that were as its reward.
fn one_trial(outcome: Outcome, arm: String, found: Int) -> Trial {
  // The instrument reads the outcome, and the share rides along as the reward.
  let passed = case found > 0 {
    True -> trial.Passed
    False -> trial.VerifierFailed
  }

  trial.Trial(
    task: outcome.session,
    arm:,
    index: 0,
    reward: share(found, outcome.slots),
    scores: [],
    outcome: passed,
    cost: trial.Cost(0, 0.0, 0, 0, 0),
  )
}

/// A part of a whole as a fraction, nothing for an empty whole.
fn share(part: Int, whole: Int) -> Float {
  case whole {
    0 -> 0.0
    _ -> int.to_float(part) /. int.to_float(whole)
  }
}

/// The comparison over every session, with no Jev answer for any.
///
/// ## Examples
///
/// ```gleam
/// assert score.report([]).outcomes == []
/// ```
pub fn report(sessions: List(Judged)) -> Report {
  list.map(sessions, fn(judged) { Compared(judged:, jev: Error("not run")) })
  |> compare
}

/// The comparison over every session, Jev's order included.
///
/// ## Examples
///
/// ```gleam
/// assert score.compare([]).outcomes == []
/// ```
pub fn compare(compared: List(Compared)) -> Report {
  let sessions = list.map(compared, fn(each) { each.judged })
  let outcomes = list.map(compared, judge_compared)
  let decided = paired(outcomes, trial_pair, candidate_arm)
  let answered =
    list.filter(outcomes, fn(outcome) { result.is_ok(outcome.jev) })
  let jev_decided = paired(answered, jev_trials, jev_arm)
  let high =
    list.flat_map(sessions, fn(judged) { judged.rows })
    |> list.filter(fn(ranked) { ranked.weight == answer.High })

  Report(
    outcomes:,
    verdict: decided,
    jev_verdict: jev_decided,
    high_rows: list.length(high),
    high_skipped: list.count(high, fn(ranked) {
      ranked.open_first == FineToSkip
    }),
    unmarked: positions(sessions, fn(opened) { opened == 0 }),
    crowded: positions(sessions, fn(opened) { opened >= crowded_from }),
  )
}

/// The instrument's verdict over the trials of `outcomes`, newest first
/// against `arm`, with one task per session.
fn paired(
  outcomes: List(Outcome),
  trials: fn(Outcome) -> List(Trial),
  arm: String,
) -> Verdict {
  evalstat.paired_verdict(
    list.flat_map(outcomes, trials),
    baseline_arm,
    arm,
    pairing.plan(list.map(outcomes, fn(outcome) { outcome.session }), 1),
    verdict.default_policy(),
  )
}

/// The positions, from one, of the sessions whose count of "open first" rows
/// satisfies `wanted`.
fn positions(sessions: List(Judged), wanted: fn(Int) -> Bool) -> List(Int) {
  list.index_map(sessions, fn(judged, index) {
    #(index + 1, list.count(judged.rows, fn(r) { r.open_first == OpenFirst }))
  })
  |> list.filter(fn(entry) { wanted(entry.1) })
  |> list.map(fn(entry) { entry.0 })
}

/// The minimum detectable effect a verdict was read against, when the plan
/// was complete enough to have one.
///
/// ## Examples
///
/// ```gleam
/// assert score.mde(verdict.Incomplete("no counted trials")) == Error(Nil)
/// ```
pub fn mde(decided: Verdict) -> Result(Float, Nil) {
  case decided {
    verdict.Improved(mde:, ..)
    | verdict.Harmed(mde:, ..)
    | verdict.Indistinguishable(mde:, ..)
    | verdict.Underpowered(mde:, ..) -> Ok(mde)
    verdict.Incomplete(..) -> Error(Nil)
  }
}

/// The report as text, the minimum detectable effect first, then `notes`, then
/// the sessions the owner may have left unmarked or marked too freely, and then
/// the verdict. Everything that bears on whether the verdict can be trusted
/// comes before it.
///
/// ## Examples
///
/// ```gleam
/// assert string.starts_with(score.render(score.report([]), []), "Minimum detectable effect")
/// ```
pub fn render(report: Report, notes: List(String)) -> String {
  let sessions = list.length(report.outcomes)
  let passed = fn(found: fn(Outcome) -> Int) {
    list.count(report.outcomes, fn(outcome) { found(outcome) > 0 })
  }
  let mean = fn(found: fn(Outcome) -> Int) {
    list.map(report.outcomes, fn(outcome) {
      share(found(outcome), outcome.slots)
    })
    |> mean_of
  }

  [
    minimum_line(report.verdict),
    ..list.append(notes, [
      "Sessions with no open-first row: " <> listed(report.unmarked),
      "Sessions with "
        <> int.to_string(crowded_from)
        <> " or more open-first rows: "
        <> listed(report.crowded),
      "Verdict: " <> describe(report.verdict, "triage order"),
      "Sessions: " <> int.to_string(sessions),
      "Sessions with an open-first row in the top three: newest first "
        <> int.to_string(passed(fn(outcome) { outcome.baseline_hits }))
        <> ", triage "
        <> int.to_string(passed(fn(outcome) { outcome.candidate_hits })),
      "Mean share of the top three that is open first: newest first "
        <> percent(mean(fn(outcome) { outcome.baseline_hits }))
        <> ", triage "
        <> percent(mean(fn(outcome) { outcome.candidate_hits })),
      "High rows the owner would skip: "
        <> int.to_string(report.high_skipped)
        <> " of "
        <> int.to_string(report.high_rows),
      ..list.append(jev_lines(report), [
        "",
        "Per session (open-first rows in the top three, newest first / triage / Jev):",
        ..list.map(report.outcomes, session_line)
      ])
    ])
  ]
  |> string.join("\n")
}

/// The lines about Jev's order: its verdict, hit rate, cost and latency over
/// the sessions it answered, or a line saying why it gave no order.
fn jev_lines(report: Report) -> List(String) {
  let scored: List(JevScore) =
    list.filter_map(report.outcomes, fn(outcome: Outcome) {
      result.replace_error(outcome.jev, Nil)
    })
  let reasons =
    list.filter_map(report.outcomes, fn(outcome) {
      case outcome.jev {
        Error(reason) -> Ok(reason)
        Ok(_) -> Error(Nil)
      }
    })
    |> list.unique

  // With no answered session there is nothing to compare, and the line says
  // why, so a missing key reads as that and not as a bad result.
  case scored {
    [] -> [
      "Jev: unavailable ("
      <> string.join(reasons, ", ")
      <> "). The model and newest-first columns are unaffected.",
    ]
    [_, ..] -> {
      let runs = list.map(scored, fn(each) { each.run })
      let shares =
        list.filter_map(report.outcomes, fn(outcome) {
          case outcome.jev {
            Ok(each) -> Ok(share(each.hits, outcome.slots))
            Error(_) -> Error(Nil)
          }
        })

      [
        "Jev verdict, over "
          <> int.to_string(list.length(scored))
          <> " of "
          <> int.to_string(list.length(report.outcomes))
          <> " sessions: "
          <> describe(report.jev_verdict, "Jev order"),
        "Jev unavailable for: " <> reasons_line(reasons),
        "Sessions with an open-first row in Jev's top three: "
          <> int.to_string(list.count(scored, fn(each) { each.hits > 0 })),
        "Mean share of Jev's top three that is open first: "
          <> percent(mean_of(shares)),
        jev_cost_line(runs),
        "Jev requests capped: "
          <> capped_line(list.map(runs, fn(run) { run.cap })),
        "Jev model: "
          <> string.join(
          list.map(runs, fn(run) { run.model })
            |> list.unique
            |> list.sort(string.compare),
          ", ",
        ),
      ]
    }
  }
}

/// The reasons Jev gave no order for some sessions, or none.
fn reasons_line(reasons: List(String)) -> String {
  case reasons {
    [] -> "no session"
    _ -> string.join(reasons, ", ")
  }
}

/// Jev's tokens and latency over the runs, in total and per session.
fn jev_cost_line(runs: List(JevRun)) -> String {
  let count = int.max(1, list.length(runs))
  let total = fn(of: fn(JevRun) -> Int) {
    list.fold(runs, 0, fn(sum, run) { sum + of(run) })
  }
  let slowest =
    list.fold(runs, 0, fn(most, run) { int.max(most, run.latency_ms) })

  "Jev input tokens "
  <> int.to_string(total(fn(run) { run.input_tokens }))
  <> ", output tokens "
  <> int.to_string(total(fn(run) { run.output_tokens }))
  <> "; latency per session: mean "
  <> int.to_string(total(fn(run) { run.latency_ms }) / count)
  <> " ms, slowest "
  <> int.to_string(slowest)
  <> " ms"
}

/// How many requests were capped, and by what.
fn capped_line(caps: List(jev_request.Cap)) -> String {
  let by_rows =
    list.count(caps, fn(cap) {
      case cap {
        jev_request.RowLimit(..) -> True
        jev_request.Whole | jev_request.TokenLimit(..) -> False
      }
    })
  let by_tokens =
    list.count(caps, fn(cap) {
      case cap {
        jev_request.TokenLimit(..) -> True
        jev_request.Whole | jev_request.RowLimit(..) -> False
      }
    })

  int.to_string(by_rows + by_tokens)
  <> " ("
  <> int.to_string(by_rows)
  <> " by the row limit, "
  <> int.to_string(by_tokens)
  <> " by Jev's token limits)"
}

/// A count and the session numbers behind it, as `2 (sessions 3, 7)`.
fn listed(positions: List(Int)) -> String {
  case positions {
    [] -> "0"
    _ ->
      int.to_string(list.length(positions))
      <> " (sessions "
      <> string.join(list.map(positions, int.to_string), ", ")
      <> ")"
  }
}

/// The first line of a report: the minimum detectable effect.
fn minimum_line(decided: Verdict) -> String {
  case mde(decided) {
    Ok(effect) ->
      "Minimum detectable effect: "
      <> two_places(effect)
      <> " (a difference in the share of sessions that pass, smaller than this could be missed)"
    Error(Nil) -> "Minimum detectable effect: none, the plan is incomplete"
  }
}

/// A verdict as one sentence, naming the order that was tried against newest
/// first.
fn describe(decided: Verdict, tried: String) -> String {
  case decided {
    verdict.Improved(effect:, p:, ..) ->
      "Improved by "
      <> two_places(effect)
      <> " (p "
      <> two_places(p)
      <> "). The "
      <> tried
      <> " beat newest first. Check the high-rows line below."
    verdict.Harmed(effect:, p:, ..) ->
      "Harmed by "
      <> two_places(effect)
      <> " (p "
      <> two_places(p)
      <> "). The "
      <> tried
      <> " lost to newest first. Do not build."
    verdict.Indistinguishable(effect:, ..) ->
      "Indistinguishable (effect " <> two_places(effect) <> "). Do not build."
    verdict.Underpowered(needed_tasks:, reason:, ..) ->
      "Underpowered, "
      <> reason
      <> ". It would take "
      <> int.to_string(needed_tasks)
      <> " sessions to see the target effect. Do not build."
    verdict.Incomplete(reason:) -> "Incomplete, " <> reason <> "."
  }
}

/// One session's line, with Jev's hits and what its request cost, or why it
/// gave no order.
fn session_line(outcome: Outcome) -> String {
  // A session Jev did not answer keeps its line, with the reason in its
  // column, so the three orderings still read across.
  let jev = case outcome.jev {
    Ok(scored) ->
      int.to_string(scored.hits)
      <> " ("
      <> int.to_string(scored.run.input_tokens)
      <> " in, "
      <> int.to_string(scored.run.output_tokens)
      <> " out, "
      <> int.to_string(scored.run.latency_ms)
      <> " ms)"
    Error(reason) -> "unavailable (" <> reason <> ")"
  }

  "- "
  <> outcome.session
  <> ": "
  <> int.to_string(outcome.baseline_hits)
  <> " / "
  <> int.to_string(outcome.candidate_hits)
  <> " / "
  <> jev
}

/// The mean of a list of fractions, nothing counting as zero.
fn mean_of(values: List(Float)) -> Float {
  case values {
    [] -> 0.0
    [_, ..] -> float.sum(values) /. int.to_float(list.length(values))
  }
}

/// A fraction as a whole-number percentage.
fn percent(fraction: Float) -> String {
  int.to_string(float.round(fraction *. 100.0)) <> "%"
}

/// A number to two decimal places.
fn two_places(value: Float) -> String {
  let hundredths = float.round(float.absolute_value(value) *. 100.0)
  let whole = hundredths / 100
  let part = hundredths % 100

  // A negative value keeps its sign even when it rounds to zero hundredths.
  let sign = case value <. 0.0 {
    True -> "-"
    False -> ""
  }

  // The hundredths are padded so that 5 reads as .05.
  let digits = case part < 10 {
    True -> "0" <> int.to_string(part)
    False -> int.to_string(part)
  }

  sign <> int.to_string(whole) <> "." <> digits
}

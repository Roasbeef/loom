//// The brief: a model's lines, checked, and the rows code adds so no open
//// problem is hidden.
////
//// A brief is a view of the facts. Every line cites facts, and code checks
//// every line before it is stored: that it cites at least one fact, that
//// every id exists and has words a model may restate, that a line under
//// "Open or untested" cites a fact that is still open, and that it does not
//// say what a person decided, even when it cites a source. A line that fails
//// is left out and counted.
////
//// Leaving a line out must never hide an open blocker or caveat. After the
//// checks and the line limit, code adds a row for each open blocker or caveat
//// that no remaining line cites, in its own words or, when its words were
//// withheld, by its quote. The line limit does not apply to those rows.
////
//// ## Flow
////
//// `check` → `check_line` → `fit` → `open_rows`
////
//// 1. `check` reads the five lists of a model's answer and checks each line.
//// 2. `fit` cuts the lines that pass to the limit, from the end of the longest
////    list, because the model puts the line whose absence would mislead most
////    first.
//// 3. `open_rows` adds the rows that keep every open fact visible.
//// 4. `changed` tells a reader that a line's facts have moved on since the
////    line was written.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import session_view/insight
import session_view/insight/answer
import session_view/insight/drops.{type Drops, Drops}
import session_view/insight/fact
import session_view/insight/state.{type Derived, type Standing}
import session_view/insight/validate
import session_view/insight/words

/// A brief's five lists.
pub type Section {
  Where
  Decisions
  Results
  Open
  Changes
}

/// Who wrote a line.
pub type From {
  /// The model wrote the text, and code checked it.
  Model

  /// Code wrote the text from a fact, so no model words are in it.
  Code
}

/// One line of a brief.
pub type Line {
  Line(
    text: String,
    /// The numbers of the facts it cites, at least one.
    cites: List(Int),
    from: From,
    /// What each cited fact's standing was when the line was written, so a
    /// later change can be shown.
    states: List(#(Int, Standing)),
  )
}

/// The record a brief was written through: the newest record its facts cover,
/// as the brief's own stored point.
pub type Covers {
  Covers(
    /// The entry id of that record.
    entry: String,
    /// Its sequence.
    seq: Int,
    /// Its time, in Unix milliseconds.
    at: Int,
  )
}

/// A stored brief.
pub type Brief {
  Brief(
    /// Unix milliseconds when it was written.
    at: Int,
    /// The number of the newest fact it was written from, which gives its age.
    through: Int,
    where: List(Line),
    decisions: List(Line),
    results: List(Line),
    open: List(Line),
    changes: List(Line),
    /// The point the brief covers, set by whoever stores it (`covering`). It
    /// is `None` until then.
    covers: Option(Covers),
  )
}

/// A checked brief and what was left out of it.
pub type Checked {
  Checked(brief: Brief, drops: Drops)
}

/// How many lines a brief may have: 11, plus one for each 25 records of the
/// session, from 14 to 32.
///
/// ## Examples
///
/// ```gleam
/// assert brief.line_limit(0) == 14
/// ```
///
/// ```gleam
/// assert brief.line_limit(100_000) == 32
/// ```
pub fn line_limit(records: Int) -> Int {
  int.clamp(
    11 + records / 25,
    min: insight.brief_lines_least,
    max: insight.brief_lines_most,
  )
}

/// The lines of one section.
///
/// ## Examples
///
/// ```gleam
/// // brief.lines(a_brief, brief.Open) is the brief's `open` list.
/// ```
pub fn lines(brief: Brief, section: Section) -> List(Line) {
  case section {
    Where -> brief.where
    Decisions -> brief.decisions
    Results -> brief.results
    Open -> brief.open
    Changes -> brief.changes
  }
}

/// Checks a model's brief against the facts on the lineage and adds the open
/// rows. `names` are the people in the session, `records` the length of the
/// lineage, and `at` the time of writing.
///
/// ## Examples
///
/// ```gleam
/// let given = answer.Brief([], [], [], [], [], 0)
/// assert brief.check(given, [], [], 0, 0).brief.where == []
/// ```
pub fn check(
  given: answer.Brief,
  facts: List(Derived),
  names: List(String),
  at: Int,
  records: Int,
) -> Checked {
  let index =
    list.fold(facts, dict.new(), fn(table, one) {
      dict.insert(table, one.fact.n, one)
    })
  let read = fn(section, items) { check_section(section, items, index, names) }

  // Each list is checked on its own, so the counts of one cannot hide a
  // failure in another.
  let #(where, d1) = read(Where, given.where)
  let #(decisions, d2) = read(Decisions, given.decisions)
  let #(results, d3) = read(Results, given.results)
  let #(open, d4) = read(Open, given.open)
  let #(changes, d5) = read(Changes, given.changes)
  let counted =
    [d1, d2, d3, d4, d5]
    |> list.fold(Drops(..drops.none, malformed: given.malformed), drops.merge)

  // The limit is applied before the open rows are added, because those rows
  // are owed whatever the limit is.
  let #(fitted, cut) =
    fit(
      Brief(
        at,
        newest_fact(facts),
        where,
        decisions,
        results,
        open,
        changes,
        None,
      ),
      line_limit(records),
    )

  Checked(
    open_rows(fitted, facts),
    Drops(..counted, line_cut: counted.line_cut + cut),
  )
}

/// The number of the newest fact, or 0.
fn newest_fact(facts: List(Derived)) -> Int {
  list.fold(facts, 0, fn(newest, one) { int.max(newest, one.fact.n) })
}

/// Checks the lines of one section, and sums what was left out.
fn check_section(
  section: Section,
  items: List(answer.LineItem),
  index: Dict(Int, Derived),
  names: List(String),
) -> #(List(Line), Drops) {
  let checked = list.map(items, check_line(section, _, index, names))
  let kept = list.filter_map(checked, fn(one) { one })
  let lost =
    list.fold(checked, drops.none, fn(total, one) {
      case one {
        Ok(_) -> total
        Error(why) -> drops.merge(total, why)
      }
    })

  #(kept, lost)
}

/// Checks one line, in the order: it has words, it cites a fact, every cited
/// fact exists with words a model may restate, it does not say what a person
/// decided, it is short enough, and under "Open or untested" it cites an open
/// fact.
fn check_line(
  section: Section,
  item: answer.LineItem,
  index: Dict(Int, Derived),
  names: List(String),
) -> Result(Line, Drops) {
  let text = string.trim(item.text)
  let numbers = list.map(item.facts, validate.fact_number)
  let cited = list.filter_map(numbers, fn(one) { one }) |> list.unique
  let all_read = list.all(numbers, result.is_ok)
  let too_many = length_over(cited, insight.line_cites_most)

  // Each check refuses with its own reason, so the counts say which rule fired.
  case text, cited, all_read, too_many {
    "", _, _, _ -> Error(Drops(..drops.none, empty_text: 1))
    _, [], True, _ -> Error(Drops(..drops.none, line_no_cite: 1))
    _, _, True, True -> Error(Drops(..drops.none, line_too_many_cites: 1))
    _, _, False, _ -> Error(Drops(..drops.none, line_unknown_fact: 1))
    _, _, True, False ->
      case list.try_map(cited, restatable(_, index)) {
        Error(Nil) -> Error(Drops(..drops.none, line_unknown_fact: 1))
        Ok(found) -> check_text(section, text, found, names)
      }
  }
}

/// Whether a list holds more than `bound` items, read without walking all of it.
fn length_over(items: List(a), bound: Int) -> Bool {
  list.drop(items, bound) != []
}

/// A cited fact that exists and whose words were kept.
fn restatable(n: Int, index: Dict(Int, Derived)) -> Result(Derived, Nil) {
  case dict.get(index, n) {
    Ok(one) ->
      case one.fact.says {
        fact.Says(..) -> Ok(one)
        fact.Withheld(..) -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// The checks that read the line's text and the cited facts' states.
fn check_text(
  section: Section,
  text: String,
  found: List(Derived),
  names: List(String),
) -> Result(Line, Drops) {
  let is_open = list.any(found, state.is_open)

  // The checks that read the text come in the order of the design: a person's decision, length, then openness.
  case
    words.decides_for_person(text, names),
    string.length(text) > insight.line_chars,
    section == Open && !is_open
  {
    True, _, _ -> Error(Drops(..drops.none, person_decision: 1))
    _, True, _ -> Error(Drops(..drops.none, line_too_long: 1))
    _, _, True -> Error(Drops(..drops.none, line_not_open: 1))
    _, _, _ ->
      Ok(Line(
        text:,
        cites: list.map(found, fn(one) { one.fact.n }),
        from: Model,
        states: snapshot(found),
      ))
  }
}

/// The standing of each fact now.
fn snapshot(found: List(Derived)) -> List(#(Int, Standing)) {
  list.map(found, fn(one) { #(one.fact.n, one.standing) })
}

/// Cuts a brief to `limit` lines. "Where it stands" is held to three lines
/// first. Then lines come off the end of the longest of the other lists until
/// the total fits, or no list has a line to spare. Returns how many were cut.
fn fit(brief: Brief, limit: Int) -> #(Brief, Int) {
  let before = total(brief)
  let kept_where = list.take(brief.where, insight.where_lines_most)
  let brief = Brief(..brief, where: kept_where)
  let fitted = trim(brief, limit)

  #(fitted, before - total(fitted))
}

/// The number of lines in a brief.
fn total(brief: Brief) -> Int {
  list.length(brief.where)
  + list.length(brief.decisions)
  + list.length(brief.results)
  + list.length(brief.open)
  + list.length(brief.changes)
}

/// Removes the last line of the longest list until the brief fits. The order
/// of ties is changes, results, decisions, open, so a tie costs the least
/// important list first. A list of one line is never emptied by the limit.
fn trim(brief: Brief, limit: Int) -> Brief {
  // A brief that fits needs no cut.
  case total(brief) > limit {
    False -> brief
    True -> {
      let longest =
        [
          #(Changes, list.length(brief.changes)),
          #(Results, list.length(brief.results)),
          #(Decisions, list.length(brief.decisions)),
          #(Open, list.length(brief.open)),
        ]
        |> list.fold(#(Changes, 0), fn(best, next) {
          case next.1 > best.1 {
            True -> next
            False -> best
          }
        })

      // A list of one line is never emptied by the limit, so a tie of single lines ends the cut.
      case longest.1 < 2 {
        True -> brief
        False -> trim(without_last(brief, longest.0), limit)
      }
    }
  }
}

/// A brief with the last line of one section removed.
fn without_last(brief: Brief, section: Section) -> Brief {
  let drop_last = fn(items: List(Line)) {
    list.take(items, list.length(items) - 1)
  }

  // Each section drops its own last line.
  case section {
    Where -> Brief(..brief, where: drop_last(brief.where))
    Decisions -> Brief(..brief, decisions: drop_last(brief.decisions))
    Results -> Brief(..brief, results: drop_last(brief.results))
    Open -> Brief(..brief, open: drop_last(brief.open))
    Changes -> Brief(..brief, changes: drop_last(brief.changes))
  }
}

/// Adds a row under "Open or untested" for each open blocker or caveat that no
/// line cites. The line limit does not apply to these rows.
///
/// ## Examples
///
/// ```gleam
/// // With one open blocker and no lines, `open_rows` adds one row citing it.
/// ```
pub fn open_rows(brief: Brief, facts: List(Derived)) -> Brief {
  // Only a line under "Open or untested" counts. A line that says "found and
  // fixed" under "What changed" may rest on the agent's word alone, so it does
  // not take the place of the open row.
  let cited = list.flat_map(brief.open, fn(line) { line.cites })
  let rows =
    facts
    |> list.filter(state.is_open)
    |> list.filter(fn(one) { !list.contains(cited, one.fact.n) })
    |> list.sort(fn(a, b) { int.compare(a.fact.n, b.fact.n) })
    |> list.map(open_row(_, facts))

  Brief(..brief, open: list.append(brief.open, rows))
}

/// The row for one open fact, in the fact's own words, or by its quote when
/// its words were withheld. A fact that only an agent says is settled says so,
/// and cites the later fact beside it.
fn open_row(one: Derived, facts: List(Derived)) -> Line {
  let fact = one.fact

  // A withheld fact has no words of its own, so its quote and author stand in.
  let base = case fact.says {
    fact.Says(text:, ..) -> text
    fact.Withheld(author:) ->
      fact.author_words(author) <> ": \"" <> fact.quote <> "\""
  }

  // A fact that only an agent says is settled keeps its open row and names the later fact.
  case one.standing {
    state.ClaimedClosed(by:, ..) ->
      Line(
        text: base <> " " <> claimed_settled_words(by),
        cites: [fact.n, by],
        from: Code,
        states: snapshot(
          list.filter(facts, fn(any) {
            any.fact.n == fact.n || any.fact.n == by
          }),
        ),
      )

    // A settler that was corrected says so, and never "which no tool result
    // shows", because the settler may well have had a result behind it.
    state.Reopened(by:, corrected_by:, ..) ->
      Line(
        text: base <> " " <> corrected_settlement_words(by, corrected_by),
        cites: [fact.n, by, corrected_by],
        from: Code,
        states: snapshot(
          list.filter(facts, fn(any) {
            any.fact.n == fact.n
            || any.fact.n == by
            || any.fact.n == corrected_by
          }),
        ),
      )

    state.Current | state.Closed(..) ->
      Line(base, [fact.n], Code, [#(fact.n, one.standing)])
  }
}

/// The sentence for an open fact that only an agent says is settled. The row
/// of a brief and a card of the cards use these words, so they cannot differ.
///
/// ## Examples
///
/// ```gleam
/// assert brief.claimed_settled_words(9)
///   == "The agent says this is settled (f9), which no tool result shows."
/// ```
pub fn claimed_settled_words(by: Int) -> String {
  "The agent says this is settled (f"
  <> int.to_string(by)
  <> "), which no tool result shows."
}

/// The sentence for an open fact whose settler was later corrected. It never
/// says "which no tool result shows", because the settler may have had one.
///
/// ## Examples
///
/// ```gleam
/// assert brief.corrected_settlement_words(2, 3)
///   == "It was marked settled by f2, and that was later corrected by f3."
/// ```
pub fn corrected_settlement_words(by: Int, corrected_by: Int) -> String {
  "It was marked settled by f"
  <> int.to_string(by)
  <> ", and that was later corrected by f"
  <> int.to_string(corrected_by)
  <> "."
}

/// Whether anything a line cites has changed since the line was written: a
/// fact that is no longer on the lineage, or whose standing moved.
///
/// ## Examples
///
/// ```gleam
/// let line = brief.Line("x", [1], brief.Model, [#(1, state.Current)])
/// assert brief.changed(line, [])
/// ```
pub fn changed(line: Line, facts: List(Derived)) -> Bool {
  list.any(line.states, fn(then) {
    case list.find(facts, fn(one) { one.fact.n == then.0 }) {
      Ok(now) -> now.standing != then.1
      Error(Nil) -> True
    }
  })
}

/// Whether a section holds a line that code wrote.
///
/// ## Examples
///
/// ```gleam
/// // brief.has_code_rows(a_brief_with_an_open_row) == True
/// ```
pub fn has_code_rows(brief: Brief) -> Bool {
  list.any(brief.open, fn(line) { line.from == Code })
}

/// A brief with its covered point set.
///
/// ## Examples
///
/// ```gleam
/// // brief.covering(a_brief, brief.Covers("e9", 9, 0)).covers == Some(Covers("e9", 9, 0))
/// ```
pub fn covering(one: Brief, covers: Covers) -> Brief {
  Brief(..one, covers: Some(covers))
}

/// Where the brief covers to, or nothing when that record is not on the
/// current lineage. After a rewind to a branch that does not hold it, the view
/// shows no covered point until the next brief is written.
///
/// ## Examples
///
/// ```gleam
/// assert brief.covers_to(a_brief_without_a_point, set.new()) == None
/// ```
pub fn covers_to(one: Brief, lineage: Set(String)) -> Option(Covers) {
  case one.covers {
    Some(point) ->
      case set.contains(lineage, point.entry) {
        True -> Some(point)
        False -> None
      }
    None -> None
  }
}

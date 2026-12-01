//// The cell sizes: the largest valid value of each kind, encoded with the worst
//// escaping, fits the cell it is stored in, and a cell is written only when it
//// does (protocol-change/135, section 1).
////
//// The worst case uses `\u{1}`, a control character that JSON writes as six
//// bytes, in every text that may hold one. A brief line may not (it is refused
//// by `insight.long_escapes`), so a brief is measured with the quote character
//// instead, which is written as two bytes.

import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insight_support as support
import session_view/insight
import session_view/insight/brief.{type Brief}
import session_view/insight/codec
import session_view/insight/drops
import session_view/insight/fact
import session_view/insight/progress
import session_view/insight/state

// A control character that JSON writes as `\u0001`.
const control = "\u{1}"

fn controls(bytes: Int) -> String {
  string.repeat(control, bytes)
}

fn size_of(text: String) -> Int {
  insight.bytes(text)
}

// A time with the most digits.
const at = 1_796_049_600_000

fn worst_fact(says: fact.Says) -> fact.Fact {
  fact.Fact(
    n: 1000,
    kind: fact.Milestone,
    says:,
    basis: fact.FromResult,
    cites: list.repeat(string.repeat("e", insight.entry_id_bytes), 4),
    quote: controls(insight.quote_bytes),
    links: list.repeat(fact.Link(fact.Corrects, 999), insight.links_most),
    at:,
  )
}

pub fn the_largest_fact_with_words_fits_its_cell_test() {
  let one =
    worst_fact(fact.Says(
      controls(insight.fact_bytes),
      Some(controls(insight.fact_bytes)),
    ))
  let text = codec.fact_to_string(one)

  assert size_of(text) <= insight.fact_cell_bytes
  // The limit is not slack: the worst case uses most of it.
  assert size_of(text) > insight.fact_cell_bytes - 1500
}

// The worst fact has 3,200 escapes in one document, which the JavaScript
// target's JSON parser cannot read: it takes a stack frame for each escape of
// a string and runs out at about 3,000. The daemon that reads the cell runs on
// Erlang, so the read back of this one value is checked there.
@target(erlang)
pub fn the_largest_fact_with_words_reads_back_test() {
  let one =
    worst_fact(fact.Says(
      controls(insight.fact_bytes),
      Some(controls(insight.fact_bytes)),
    ))

  assert codec.fact_of_string(codec.fact_to_string(one)) == Ok(one)
}

pub fn the_largest_withheld_fact_fits_its_cell_test() {
  let author =
    fact.ByPerson(
      controls(insight.name_bytes),
      controls(insight.principal_bytes),
    )
  let text = codec.fact_to_string(worst_fact(fact.Withheld(author)))

  assert size_of(text) <= insight.fact_cell_bytes
  assert codec.fact_of_string(text) == Ok(worst_fact(fact.Withheld(author)))
}

pub fn the_largest_claim_fits_its_cell_test() {
  let one =
    fact.Claim(
      n: 400,
      act: fact.RuledOut,
      text: controls(insight.quote_bytes),
      principal: controls(insight.principal_bytes),
      name: controls(insight.name_bytes),
      message: string.repeat("m", insight.entry_id_bytes),
      quote: controls(insight.quote_bytes),
      accepts: Some(fact.Accepts(
        string.repeat("a", insight.entry_id_bytes),
        controls(insight.quote_bytes),
      )),
      at:,
    )
  let text = codec.claim_to_string(one)

  assert codec.claim_of_string(text) == Ok(one)
  assert size_of(text) <= insight.claim_cell_bytes
  assert size_of(text) > insight.claim_cell_bytes - 1500
}

pub fn the_largest_state_fits_its_cell_test() {
  let id = string.repeat("e", insight.entry_id_bytes)
  let big = 2_000_000_000
  let counted = 999_999_999
  let one =
    progress.Progress(
      ends: list.repeat(progress.End(id, big, at), 128),
      gaps: list.repeat(progress.Gap(big, big, id, at), 128),
      unseen: list.repeat(state.Unseen(1000, at), insight.facts_most),
      drops: drops.Drops(
        malformed: counted,
        bad_kind: counted,
        bad_act: counted,
        empty_text: counted,
        too_long: counted,
        no_cite: counted,
        not_a_person: counted,
        quote_short: counted,
        quote_unmatched: counted,
        accepts_unmatched: counted,
        person_decision: counted,
        withheld: counted,
        links_dropped: counted,
        repaired: counted,
        line_no_cite: counted,
        line_unknown_fact: counted,
        line_not_open: counted,
        line_too_long: counted,
        line_too_many_cites: counted,
        line_cut: counted,
        over_part_cap: counted,
      ),
      harness: state.Counts(counted, counted),
      briefs: 19_999,
    )
  let text = codec.progress_to_string(one)

  assert codec.progress_of_string(text) == Ok(one)
  assert size_of(text) <= insight.state_cell_bytes
}

// U+0301, a combining mark of two bytes that adds no grapheme.
const mark = "́"

// The longest a line's text can be once written: 400 graphemes, which is the
// character limit, holding 1,600 bytes, which is the byte limit, with as many
// quote characters as that allows. Each quote is one grapheme with marks after
// it, so 200 of them carry two marks and 200 carry one, and each quote is
// written as two bytes. No grapheme can carry a control character, so the
// quotes are the worst a line may hold (`insight.long_escapes` refuses the
// controls that would be six bytes each).
fn worst_text() -> String {
  string.repeat("\"" <> mark <> mark, 200) <> string.repeat("\"" <> mark, 200)
}

pub fn the_worst_line_text_holds_the_most_the_limits_allow_test() {
  let text = worst_text()

  assert string.length(text) == insight.line_chars
  assert size_of(text) == insight.line_bytes
  assert !insight.long_escapes(text)
}

// A line cites twelve facts, each stored with the longest standing.
fn worst_line(text: String, first: Int) -> brief.Line {
  let cites = list.map(support.upto(12), fn(k) { first + k - 1 })

  brief.Line(
    text,
    cites,
    list.map(cites, fn(n) { #(n, state.Reopened(fact.Corrects, 1000, 999)) }),
  )
}

fn brief_with(lines: List(brief.Line), since: List(#(Int, Int))) -> Brief {
  brief.Brief(
    at:,
    through: 1000,
    where: [],
    decisions: [],
    results: lines,
    open: [],
    changes: [],
    covers: Some(brief.Covers(
      string.repeat("e", insight.entry_id_bytes),
      2_000_000_000,
      at,
    )),
    number: 19_999,
    model: controls(insight.model_bytes_most),
    since:,
  )
}

// A brief of 32 lines at their limit, 12 distinct facts a line and 384 pairs.
pub fn the_largest_brief_fits_its_cell_and_the_limit_is_not_slack_test() {
  let text = worst_text()
  let lines =
    list.map(support.upto(insight.brief_lines_most), fn(i) {
      worst_line(text, 1 + { i - 1 } * 12)
    })
  let since = list.map(support.upto(insight.since_most), fn(n) { #(n, 19_999) })
  let one = brief_with(lines, since)
  let encoded = codec.brief_to_string(one)

  assert codec.brief_of_string(encoded) == Ok(one)
  assert size_of(encoded) <= insight.brief_cell_bytes
}

// The proof of the brief's cell, from the pieces and their worst cases: a line
// of the worst text, cites and standings that all
// use four-digit fact numbers, 384 pairs of the longest numbers, and a model
// name that escapes to six bytes a byte. The cell holds it with room to spare,
// and not much more than that.
pub fn the_limit_of_the_brief_cell_is_the_worst_case_rounded_up_test() {
  let quotes = worst_text()
  let worst = fn(fact_number) {
    brief.Line(
      quotes,
      list.repeat(fact_number, insight.line_cites_most),
      list.repeat(
        #(fact_number, state.Reopened(fact.Corrects, 1000, 999)),
        insight.line_cites_most,
      ),
    )
  }
  let empty = size_of(codec.brief_to_string(brief_with([], [])))
  let one_line = size_of(codec.brief_to_string(brief_with([worst(1000)], [])))

  // A second line adds a comma.
  let line = one_line - empty + 1
  let pair = size_of("[1000,19999],")
  let bound =
    empty + insight.brief_lines_most * line + insight.since_most * pair

  assert bound <= insight.brief_cell_bytes
  assert insight.brief_cell_bytes - bound < 30_000
}

pub fn the_state_and_spend_cells_are_checked_before_they_are_written_test() {
  let assert Ok(spend) = codec.encode_spend(progress.no_spend)

  assert codec.key(spend) == "insight/spend"
  assert string.starts_with(codec.text(spend), "{\"v\":1")

  let assert Ok(start) = codec.encode_state(progress.start())

  assert codec.key(start) == "insight/state"

  // A state whose ends are past the size is refused whole and never cut.
  let id = string.repeat("é", 300_000)
  let huge =
    progress.Progress(..progress.start(), ends: [progress.End(id, 1, 1)])

  assert size_of(codec.progress_to_string(huge)) > insight.state_cell_bytes
  assert case codec.encode_state(huge) {
    Error(codec.TooLarge(_)) -> True
    _ -> False
  }
}

// One bad item cannot stop the rest of a part: it is counted and the others are
// still written, under their own keys.
pub fn a_part_refuses_an_oversized_item_and_writes_the_rest_test() {
  let fits = fact.Fact(..worst_fact(fact.Says("a fact", None)), links: [])
  let big =
    fact.Fact(
      ..fits,
      n: 2,
      says: fact.Says(string.repeat("a", insight.fact_cell_bytes), None),
    )
  let third = fact.Fact(..fits, n: 3)
  let part = codec.encode_part([fits, big, third], [])

  assert list.map(part.facts, codec.key)
    == ["insight/fact/001000", "insight/fact/000003"]
  assert part.refused.too_long == 1
  assert part.claims == []

  // The same holds for claims, whose one oversized value is a long principal.
  let claim = fact.Claim(1, fact.Asked, "t", "p", "n", "m", "quote", None, 1)
  let long = fact.Claim(..claim, n: 2, principal: string.repeat("p", 129))
  let claims = codec.encode_part([], [claim, long, fact.Claim(..claim, n: 3)])

  assert list.map(claims.claims, codec.key)
    == ["insight/claim/000001", "insight/claim/000003"]
  assert claims.refused.too_long == 1
}

// A value the decoders would refuse is never written, even when it is small.
pub fn a_part_refuses_what_would_not_read_back_test() {
  let one =
    fact.Fact(
      ..worst_fact(fact.Says("a fact", None)),
      links: list.repeat(fact.Link(fact.Corrects, 5), insight.links_most + 1),
    )
  let part = codec.encode_part([one], [])

  assert part.facts == []
  assert part.refused.too_long == 1
}

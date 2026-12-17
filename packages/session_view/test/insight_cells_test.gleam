//// The cell sizes: the largest valid value of each kind, encoded with the worst
//// escaping, fits the cell it is stored in, and a cell is written only when it
//// does (protocol-change/135, section 1).
////
//// The worst case uses `\u{1}`, a control character that JSON writes as six
//// bytes, in every text that may hold one. A brief line may not (it is refused
//// by `insight.long_escapes`), so a brief is measured with the worst line that
//// may be stored: carriage return and line feed pairs and a quote, which JSON
//// writes as two bytes for each byte.

import core/json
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

// The bytes the worst case gives an entry id. Entry ids are UUIDs of 36 bytes, so
// this is a margin, and the decoder holds no limit on them: the size check of the
// cell is what holds it, as it holds every other part of a cell.
const entry_id_bytes = 64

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
    cites: list.repeat(string.repeat("e", entry_id_bytes), 4),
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

  assert codec.fact_of_string(text) == Ok(one)
  assert size_of(text) <= insight.fact_cell_bytes
  // The limit is not slack: the worst case uses most of it.
  assert size_of(text) > insight.fact_cell_bytes - 1500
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
      message: string.repeat("m", entry_id_bytes),
      quote: controls(insight.quote_bytes),
      accepts: Some(fact.Accepts(
        string.repeat("a", entry_id_bytes),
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
  let id = string.repeat("e", entry_id_bytes)
  let big = 2_000_000_000
  let counted = 999_999_999
  let one =
    progress.Progress(
      ends: list.repeat(progress.End(id, big, at), 128),
      gaps: list.repeat(
        progress.Gap(big, big, id, at, Some(progress.Unreadable)),
        128,
      ),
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

// U+20D0, a combining mark of three bytes that adds no grapheme.
const wide_mark = "⃐"

// The longest a line's text can be once written, and the proof that nothing is
// longer.
//
// A line is at most 400 graphemes and at most 1,600 bytes
// (`insight.long_escapes` refuses the controls that JSON writes as six bytes).
// The bytes that JSON writes as two are the quote, the backslash and the
// controls `\b`, `\f`, `\n`, `\r` and `\t`, all of one byte. So the written
// size is the 1,600 bytes plus one for each such byte, and the question is how
// many of them 400 graphemes can hold in 1,600 bytes. Every grapheme of
// one such byte is a quote or a backslash followed by marks of at least two
// bytes, or a control alone, and a control ends its grapheme, since a mark
// cannot follow one. The one exception is a CR followed by a LF, which is one
// grapheme of two such bytes (`\r\n`, four bytes written). A grapheme holds at
// most two such bytes and only the pair does, and the pair holds no mark. So
// with `p` pairs and `q` other graphemes of one such byte, p + q <= 400 and the
// extra is 2p + q, which is largest at p = 399, q = 1, when the 399 pairs hold
// 798 bytes and one quote grapheme holds marks up to the 1,600: written
// 1,600 + 798 + 1 = 2,399. p = 400 holds only 800 bytes and writes 1,600. This
// is that case: 399 pairs, then a quote with one three-byte mark and 399 of two
// bytes (1 + 3 + 798 = 802 bytes, and 798 + 802 = 1,600).
fn worst_text() -> String {
  string.repeat("\r\n", 399) <> "\"" <> wide_mark <> string.repeat(mark, 399)
}

// The bytes the text takes once JSON writes it, without the quotes around it.
fn written_size(text: String) -> Int {
  size_of(json.to_string(json.String(text))) - 2
}

// The count of graphemes is the standard library's on each target, and the two
// must agree that a CR LF pair is one grapheme and a quote with its marks is
// one, or the limit would mean different things on the two.
pub fn the_worst_line_text_holds_the_most_the_limits_allow_test() {
  let text = worst_text()

  assert string.length(text) == insight.line_chars
  assert size_of(text) == insight.line_bytes
  assert !insight.long_escapes(text)
  assert written_size(text) == 2399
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
      string.repeat("e", entry_id_bytes),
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
  assert insight.brief_cell_bytes - bound < 10_000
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

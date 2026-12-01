//// The byte limits: where a text is validated, and where a cell is decoded.
////
//// The character limits count graphemes, and a grapheme can hold any number of
//// bytes (a letter with many combining marks is one), so the byte limits are
//// checked as well. The tests use a 4-byte character to reach each limit
//// exactly, and a letter with combining marks to pass it by one byte with few
//// graphemes.

import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import insight_support as support
import qcheck
import session_view/insight
import session_view/insight/answer
import session_view/insight/brief
import session_view/insight/codec
import session_view/insight/drops
import session_view/insight/fact
import session_view/insight/record
import session_view/insight/state
import session_view/insight/validate

// One grapheme of four bytes.
const emoji = "🙂"

// U+0301, a combining mark of two bytes that adds no grapheme.
const mark = "́"

// A text of exactly `n` bytes, with the fewest graphemes: a letter and
// combining marks, and one more letter when `n` is even.
fn bytes_of(n: Int) -> String {
  let marks = { n - 1 } / 2

  case n % 2 {
    1 -> "a" <> string.repeat(mark, marks)
    _ -> "a" <> string.repeat(mark, marks) <> "b"
  }
}

fn lineage() -> List(record.Record) {
  [
    support.agent(1, "I propose we fix the retry loop and rerun the suite."),
    support.person(2, "Alice", "do the first part and keep the cache as it is"),
    support.result(3, "bash", "exit 0: 41 tests passed on commit abc1234"),
  ]
}

fn run(facts: List(answer.FactItem), claims: List(answer.ClaimItem)) {
  validate.extract(
    answer.Extract(facts, claims, 0),
    support.one_part(lineage()),
    validate.Context(1, 1, set.new(), []),
  )
}

fn fact_with(text: String, why: option.Option(String)) -> answer.FactItem {
  answer.FactItem(
    ..support.fact_item("event", text, ["r3"], "41 tests passed"),
    why: why,
  )
}

pub fn the_test_helper_makes_exact_sizes_test() {
  assert insight.bytes(bytes_of(1280)) == 1280
  assert insight.bytes(bytes_of(1281)) == 1281
  assert insight.bytes(string.repeat(emoji, 320)) == 1280
  assert string.length(bytes_of(1281)) == 1
}

pub fn a_fact_text_of_1280_bytes_is_kept_and_one_more_is_not_test() {
  let kept = run([fact_with(string.repeat(emoji, 320), None)], [])
  let over = run([fact_with(bytes_of(1281), None)], [])

  assert list.length(kept.facts) == 1
  assert kept.drops.too_long == 0
  assert over.facts == []
  assert over.drops.too_long == 1

  // The text is measured as it is stored, after it is trimmed.
  let padded = run([fact_with("  " <> bytes_of(1280) <> "  ", None)], [])

  assert list.length(padded.facts) == 1
}

pub fn a_reason_over_1280_bytes_is_refused_test() {
  let kept = run([fact_with("ok", Some(bytes_of(1280)))], [])
  let over = run([fact_with("ok", Some(bytes_of(1281)))], [])

  assert list.length(kept.facts) == 1
  assert over.facts == []
  assert over.drops.too_long == 1
}

pub fn a_fact_quote_over_640_bytes_is_refused_before_it_is_looked_for_test() {
  let item = support.fact_item("event", "ok", ["r3"], bytes_of(641))
  let done = run([item], [])

  assert done.facts == []
  assert done.drops.too_long == 1
  assert done.drops.quote_unmatched == 0
}

pub fn a_quote_of_640_bytes_that_the_record_holds_is_kept_test() {
  let words = string.repeat(emoji, 160)
  let records = [support.result(1, "bash", "ran " <> words <> " fine")]
  let done =
    validate.extract(
      answer.Extract([support.fact_item("event", "ok", ["r1"], words)], [], 0),
      support.one_part(records),
      validate.Context(1, 1, set.new(), []),
    )

  assert list.length(done.facts) == 1
  assert done.drops.too_long == 0
}

pub fn a_claim_text_or_quote_over_640_bytes_is_refused_test() {
  let claim = fn(text, quote, accepts) {
    support.claim_item("chose", text, "r2", quote, accepts)
  }
  let fine = "do the first part and keep"

  let long_text = run([], [claim(bytes_of(641), fine, None)])
  let long_quote = run([], [claim("chose it", bytes_of(641), None)])
  let kept = run([], [claim(bytes_of(640), fine, None)])

  assert long_text.claims == []
  assert long_text.drops.too_long == 1
  assert long_quote.claims == []
  assert long_quote.drops.too_long == 1
  assert list.length(kept.claims) == 1
}

pub fn an_accepts_quote_over_640_bytes_is_refused_test() {
  let item =
    support.claim_item(
      "approved",
      "approved it",
      "r2",
      "do the first part and keep",
      Some(bytes_of(641)),
    )
  let done = run([], [item])

  assert done.claims == []
  assert done.drops.too_long == 1
  assert done.drops.accepts_unmatched == 0
}

fn derived() -> List(state.Derived) {
  [
    state.Derived(
      support.stored(1, fact.Milestone, fact.FromResult, ["e1"], []),
      state.Current,
    ),
  ]
}

fn check_line(text: String) -> drops.Drops {
  let given = answer.Brief([], [answer.LineItem(text, ["f1"])], [], [], [], 0)

  brief.check(given, derived(), [], 0, 10).drops
}

pub fn a_brief_line_over_1600_bytes_is_refused_and_counted_test() {
  assert check_line(string.repeat(emoji, 400)).line_too_long == 0
  assert check_line(bytes_of(1600)).line_too_long == 0
  assert check_line(bytes_of(1601)).line_too_long == 1
}

// ---------------------------------------------------------------------------
// Decoding what is stored
// ---------------------------------------------------------------------------

fn a_fact(
  text: String,
  why: option.Option(String),
  quote: String,
) -> fact.Fact {
  fact.Fact(
    n: 2,
    kind: fact.Event,
    says: fact.Says(text, why),
    basis: fact.FromClaim,
    cites: ["e1"],
    quote: quote,
    links: [],
    at: 0,
  )
}

pub fn a_stored_fact_over_a_text_limit_is_refused_by_field_test() {
  let ok = a_fact(bytes_of(1280), Some(bytes_of(1280)), bytes_of(640))

  assert codec.fact_of_string(codec.fact_to_string(ok)) == Ok(ok)
  assert codec.fact_of_string(
      codec.fact_to_string(a_fact(bytes_of(1281), None, "q")),
    )
    == Error(codec.TooLong("text"))
  assert codec.fact_of_string(
      codec.fact_to_string(a_fact("t", Some(bytes_of(1281)), "q")),
    )
    == Error(codec.TooLong("why"))
  assert codec.fact_of_string(
      codec.fact_to_string(a_fact("t", None, bytes_of(641))),
    )
    == Error(codec.TooLong("quote"))
}

// A withheld fact stores its author, and each part of an author has its own
// byte limit: 160 for a person's name, 128 for a principal, 128 for a tool and
// 128 for the words of another source. Each is read back at its limit and
// refused, by field, one byte over it.
fn withheld(author: fact.Author) -> fact.Fact {
  fact.Fact(..a_fact("t", None, "q"), says: fact.Withheld(author))
}

fn read_back(author: fact.Author) -> Result(fact.Fact, codec.Refusal) {
  codec.fact_of_string(codec.fact_to_string(withheld(author)))
}

pub fn a_stored_author_over_a_byte_limit_is_refused_by_field_test() {
  let person = fn(name, principal) { fact.ByPerson(name, principal) }

  // At each limit the author is read back as it was written.
  assert read_back(person(bytes_of(160), "p"))
    == Ok(withheld(person(bytes_of(160), "p")))
  assert read_back(person("n", bytes_of(128)))
    == Ok(withheld(person("n", bytes_of(128))))
  assert read_back(fact.ByTool(bytes_of(128)))
    == Ok(withheld(fact.ByTool(bytes_of(128))))
  assert read_back(fact.ByOther(bytes_of(128)))
    == Ok(withheld(fact.ByOther(bytes_of(128))))

  // One byte over, the cell is refused and the field is named.
  assert read_back(person(bytes_of(161), "p")) == Error(codec.TooLong("name"))
  assert read_back(person("n", bytes_of(129)))
    == Error(codec.TooLong("principal"))
  assert read_back(fact.ByTool(bytes_of(129))) == Error(codec.TooLong("tool"))
  assert read_back(fact.ByOther(bytes_of(129))) == Error(codec.TooLong("words"))
}

pub fn a_stored_claim_over_a_name_or_principal_limit_is_refused_test() {
  let claim = fn(name, principal) {
    fact.Claim(
      n: 1,
      act: fact.Chose,
      text: "t",
      principal: principal,
      name: name,
      message: "e2",
      quote: "q",
      accepts: None,
      at: 0,
    )
  }
  let read = fn(one) { codec.claim_of_string(codec.claim_to_string(one)) }

  assert read(claim(bytes_of(160), bytes_of(128)))
    == Ok(claim(bytes_of(160), bytes_of(128)))
  assert read(claim(bytes_of(161), "p")) == Error(codec.TooLong("name"))
  assert read(claim("n", bytes_of(129))) == Error(codec.TooLong("principal"))
}

pub fn a_stored_claim_over_a_text_limit_is_refused_by_field_test() {
  let claim = fn(text, quote, accepts) {
    fact.Claim(
      n: 1,
      act: fact.Chose,
      text: text,
      principal: "p",
      name: "n",
      message: "e2",
      quote: quote,
      accepts: accepts,
      at: 0,
    )
  }
  let ok =
    claim(bytes_of(640), bytes_of(640), Some(fact.Accepts("e1", bytes_of(640))))

  assert codec.claim_of_string(codec.claim_to_string(ok)) == Ok(ok)
  assert codec.claim_of_string(
      codec.claim_to_string(claim(bytes_of(641), "q", None)),
    )
    == Error(codec.TooLong("text"))
  assert codec.claim_of_string(
      codec.claim_to_string(claim("t", bytes_of(641), None)),
    )
    == Error(codec.TooLong("quote"))
  assert codec.claim_of_string(
      codec.claim_to_string(claim(
        "t",
        "q",
        Some(fact.Accepts("e1", bytes_of(641))),
      )),
    )
    == Error(codec.TooLong("accepts"))
}

pub fn a_stored_brief_line_over_1600_bytes_is_refused_test() {
  let line = fn(text) { brief.Line(text, [1], [#(1, state.Current)]) }
  let one = fn(text) {
    brief.Brief(
      at: 0,
      through: 1,
      where: [line(text)],
      decisions: [],
      results: [],
      open: [],
      changes: [],
      covers: None,
      number: 1,
      model: "m",
      since: [#(1, 1)],
    )
  }

  assert codec.brief_of_string(codec.brief_to_string(one(bytes_of(1600))))
    == Ok(one(bytes_of(1600)))
  assert codec.brief_of_string(codec.brief_to_string(one(bytes_of(1601))))
    == Error(codec.TooLong("line"))
}

pub fn a_cell_over_its_size_is_refused_before_it_is_parsed_test() {
  let big = string.repeat("x", 131_073)

  assert codec.fact_of_string(string.repeat(" ", 20_481))
    == Error(codec.TooLarge(20_481))
  assert codec.claim_of_string(string.repeat(" ", 14_337))
    == Error(codec.TooLarge(14_337))
  assert codec.progress_of_string(big) == Error(codec.TooLarge(131_073))
  assert codec.spend_of_string(string.repeat(" ", 1025))
    == Error(codec.TooLarge(1025))
  assert codec.brief_of_string(string.repeat(" ", 122_881))
    == Error(codec.TooLarge(122_881))

  // A cell at its size is parsed, and fails only if it is not a cell.
  assert codec.spend_of_string(string.repeat(" ", 1024))
    == Error(codec.Unreadable)
}

pub fn the_writer_can_check_a_cell_before_it_writes_it_test() {
  assert codec.sized(codec.StateCell, string.repeat("x", 131_072))
    == Ok(string.repeat("x", 131_072))
  assert codec.sized(codec.StateCell, string.repeat("x", 131_073))
    == Error(codec.TooLarge(131_073))
  assert codec.cell_limit(codec.BriefCell) == 122_880
  assert codec.cell_limit(codec.ClaimCell) == 14_336
}

// A text of up to the limit in any mix of widths is read back as it was
// written, and the same text one byte longer is refused.
pub fn any_text_at_the_limit_round_trips_and_one_more_byte_does_not_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(100)
    |> qcheck.with_seed(qcheck.seed(20_261_230))

  qcheck.run(config, qcheck.bounded_int(0, 2), fn(width) {
    let unit = case width {
      0 -> "a"
      1 -> "é"
      _ -> emoji
    }
    let size = insight.bytes(unit)
    let fits = string.repeat(unit, insight.fact_bytes / size)
    let one = a_fact(fits, None, "q")

    assert codec.fact_of_string(codec.fact_to_string(one)) == Ok(one)

    let over = a_fact(fits <> unit, None, "q")

    assert codec.fact_of_string(codec.fact_to_string(over))
      == Error(codec.TooLong("text"))
  })
}

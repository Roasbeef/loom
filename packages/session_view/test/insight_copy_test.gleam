//// The copy's two columns: `view` and `cards` (protocol-change/135, section 6).
////
//// A saved copy is read long after it was written, so the decoders are held to
//// three things. What `encode_*` writes reads back as the same value, for any
//// value a writer can make. Any damaged text is a typed refusal and never a
//// crash, and each sort of damage gives the refusal of its own field. And the
//// heads' entries give the same count of new cards as the builder, through
//// `card.count_new` (C7 of section 12).

import core/json
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insight_mark_support as support
import qcheck
import session_view/insight
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/codec.{Unreadable, Wrong}
import session_view/insight/copy
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/progress
import session_view/insight/spend
import session_view/insight/state

const seed = 20_261_301

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed + offset))
}

// A line with every field set to something a test can tell apart.
fn line(i: Int, text: String) -> copy.LineRow {
  copy.LineRow(
    id: "b100.w" <> int.to_string(i),
    section: case i % 5 {
      0 -> brief.Where
      1 -> brief.Decisions
      2 -> brief.Results
      3 -> brief.Open
      _ -> brief.Changes
    },
    text:,
    kind: case i % 3 {
      0 -> copy.Milestone
      1 -> copy.Status
      _ -> copy.Caveat
    },
    pos: 7000 + i,
    since: i,
    at: 1_790_000_000_000 + i,
    cites: [41, 52],
    changed: case i % 2 {
      0 -> input.Current
      _ -> input.ChangedSince
    },
  )
}

// An open row; `shape` picks the words and the settlement it has.
fn open(i: Int, shape: Int, text: String) -> copy.Open {
  copy.Open(
    n: i + 1,
    problem: case shape % 2 {
      0 -> input.OpenBlocker
      _ -> input.OpenCaveat
    },
    pos: 7000 + i,
    at: 1_790_000_000_000 + i,
    says: case shape % 3 {
      0 -> fact.Says(text, None)
      1 -> fact.Says(text, Some("why " <> text))
      _ -> fact.Withheld(fact.ByPerson(text, "p-" <> text))
    },
    quote: text,
    settlement: case shape % 3 {
      0 -> input.Unsettled
      1 -> input.AgentSaysSettled(i + 5)
      _ -> input.SettlementCorrected(i + 5, i + 6)
    },
    unseen_since: case shape % 4 {
      0 -> None
      _ -> Some(1_790_000_000_000)
    },
    author: None,
  )
}

fn claim(i: Int, text: String) -> copy.ClaimRow {
  copy.ClaimRow(
    claim: fact.Claim(
      n: i + 1,
      act: fact.Approved,
      text:,
      principal: "p-1",
      name: "Alice",
      message: "entry-" <> int.to_string(i),
      quote: text,
      accepts: case i % 2 {
        0 -> None
        _ -> Some(fact.Accepts("entry-0", text))
      },
      at: 1_790_000_000_000 + i,
    ),
    pos: 7100 + i,
  )
}

fn answer(i: Int, text: String) -> input.Answer {
  input.Answer(
    ask: "ask-000000000" <> int.to_string(i),
    principal: "p-2",
    name: "Bo",
    question: "1. " <> text,
    answer: "1. yes\n   " <> text,
    place: input.Position(7200 + i, 1_790_000_000_000 + i),
  )
}

fn gap(i: Int) -> input.Gap {
  input.Gap(
    7000 + i,
    7100 + i,
    input.Position(7100 + i, 1_790_000_000_000 + i),
    case i % 3 {
      0 -> None
      1 -> Some(progress.CutOff)
      _ -> Some(progress.Unreadable)
    },
  )
}

// A view with every part, built from a count and a text.
fn view_of(count: Int, text: String) -> copy.View {
  let items = span(0, count)

  copy.View(
    brief: case count % 3 {
      0 -> None
      _ ->
        Some(
          copy.BriefView(
            number: count + 1,
            at: 1_790_000_000_000,
            covers: case count % 2 {
              0 -> None
              _ -> Some(brief.Covers("e-7312", 7312, 1_790_000_000_000))
            },
            model: "baseten/glm-5.2",
            lines: list.map(items, line(_, text)),
            since: [#(41, 9), #(52, 11)],
          ),
        )
    },
    cited: list.map(items, fn(i) { copy.Cited(i + 1, fact.Milestone, text) }),
    open: list.map(items, open(_, count + 1, text)),
    claims: list.map(items, claim(_, text)),
    answers: list.map(items, answer(_, text)),
    gaps: list.map(items, gap),
    harness: state.Counts(69, 11),
    budget: copy.Budget(120_000, 514_000, 30_000, 214_000, case count % 2 {
      0 -> spend.Estimate
      _ -> spend.Enforced
    }),
  )
}

fn written(view: copy.View) -> String {
  let assert Ok(text) = copy.encode_view(view) as "the sample view encodes"

  text
}

pub fn a_view_reads_back_as_written_test() {
  qcheck.run(
    config(1),
    qcheck.tuple2(
      qcheck.bounded_int(0, 6),
      qcheck.generic_string(qcheck.codepoint(), qcheck.bounded_int(0, 25)),
    ),
    fn(drawn) {
      let view = view_of(drawn.0, drawn.1)

      assert copy.encode_view(view) |> result_map_decode == Ok(view)
    },
  )
}

fn result_map_decode(text: Result(String, codec.Refusal)) {
  case text {
    Ok(text) -> copy.decode_view(text)
    Error(refusal) -> Error(refusal)
  }
}

pub fn the_empty_view_reads_back_test() {
  assert copy.decode_view(written(copy.empty_view())) == Ok(copy.empty_view())
}

pub fn a_withheld_row_keeps_its_author_and_no_words_test() {
  let row = open(0, 2, "x")
  let view = copy.View(..copy.empty_view(), open: [row])
  let assert Ok(copy.View(open: [back], ..)) = copy.decode_view(written(view))
    as "the withheld row reads back"

  assert back.says == fact.Withheld(fact.ByPerson("x", "p-x"))
  assert back == row
}

// What a table row does to a written view: replace the first occurrence of
// `from` with `to`, which must be present or the row tests nothing.
type Damage {
  Damage(name: String, from: String, to: String, refusal: codec.Refusal)
}

fn damaged(text: String, damage: Damage) -> Result(copy.View, codec.Refusal) {
  assert string.contains(text, damage.from) as damage.name

  copy.decode_view(string.replace(text, damage.from, damage.to))
}

pub fn each_sort_of_damage_gets_its_own_refusal_test() {
  let text = written(view_of(2, "t"))

  [
    Damage("unknown version", "\"v\":1", "\"v\":2", codec.UnknownVersion(2)),
    Damage("no version", "\"v\":1,", "", codec.Missing("v")),
    Damage(
      "line kind",
      "\"kind\":\"status\"",
      "\"kind\":\"nope\"",
      Wrong("kind"),
    ),
    Damage(
      "section",
      "\"section\":\"where\"",
      "\"section\":\"x\"",
      Wrong("section"),
    ),
    Damage(
      "changed",
      "\"changed\":\"no\"",
      "\"changed\":\"maybe\"",
      Wrong("changed"),
    ),
    Damage(
      "basis",
      "\"basis\":\"estimate\"",
      "\"basis\":\"hope\"",
      Wrong("basis"),
    ),
    Damage(
      "empty principal",
      "\"principal\":\"p-1\"",
      "\"principal\":\"\"",
      Wrong("principal"),
    ),
    Damage("act", "\"act\":\"approved\"", "\"act\":\"adored\"", Wrong("act")),
    Damage("negative position", "\"pos\":7000", "\"pos\":-1", Wrong("pos")),
    Damage("position is text", "\"pos\":7000", "\"pos\":\"7000\"", Wrong("pos")),
    Damage("no cited fact", "\"cites\":[41,52]", "\"cites\":[]", Wrong("cites")),
    Damage(
      "harness",
      "\"failed_responses\":69",
      "\"failed_responses\":null",
      Wrong("failed_responses"),
    ),
    Damage(
      "number zero",
      "\"number\":3",
      "\"number\":0",
      Wrong("number or model"),
    ),
  ]
  |> list.each(fn(damage) {
    assert damaged(text, damage) == Error(damage.refusal)
  })
}

pub fn a_settlement_that_names_no_fact_is_refused_test() {
  let text = written(copy.View(..copy.empty_view(), open: [open(0, 1, "t")]))

  assert copy.decode_view(string.replace(text, "\"by\":5", "\"by\":null"))
    == Error(Wrong("standing"))
  assert copy.decode_view(string.replace(
      text,
      "\"standing\":\"claimed_closed\"",
      "\"standing\":\"current\"",
    ))
    == Error(Wrong("standing"))
}

pub fn an_open_row_that_is_not_a_blocker_or_caveat_is_refused_test() {
  let text = written(copy.View(..copy.empty_view(), open: [open(0, 1, "t")]))

  assert copy.decode_view(string.replace(
      text,
      "\"kind\":\"caveat\"",
      "\"kind\":\"milestone\"",
    ))
    == Error(Wrong("kind"))
}

pub fn text_that_is_not_a_view_is_refused_test() {
  let text = written(view_of(2, "t"))

  assert copy.decode_view("") == Error(Unreadable)
  assert copy.decode_view("{") == Error(Unreadable)
  assert copy.decode_view("null") == Error(codec.NotAnObject)
  assert copy.decode_view("[]") == Error(codec.NotAnObject)
  assert copy.decode_view("{\"v\":1,\"v\":1}") == Error(Unreadable)
  assert copy.decode_view("{\"v\":1}") == Error(codec.Missing("cited"))
  assert copy.decode_view(string.drop_end(text, 1)) == Error(Unreadable)
}

pub fn every_cut_of_a_view_is_refused_without_a_crash_test() {
  let text = written(view_of(1, "t"))

  qcheck.run(config(2), qcheck.bounded_int(0, string.length(text) - 1), fn(at) {
    assert case copy.decode_view(string.slice(text, 0, at)) {
      Ok(_) -> False
      Error(_) -> True
    }
  })
}

pub fn a_string_over_its_bound_is_refused_not_cut_test() {
  let long = string.repeat("a", copy.string_bytes + 1)
  let view =
    copy.View(..copy.empty_view(), cited: [copy.Cited(1, fact.Event, long)])

  assert copy.encode_view(view) == Error(codec.TooLong("quote"))

  let fits = string.repeat("a", copy.string_bytes)
  let view =
    copy.View(..copy.empty_view(), cited: [copy.Cited(1, fact.Event, fits)])

  assert copy.decode_view(written(view)) == Ok(view)
}

pub fn a_list_over_its_bound_is_refused_test() {
  let cited =
    list.map(span(1, copy.cited_most + 1), fn(i) {
      copy.Cited(i, fact.Event, "q")
    })

  assert copy.encode_view(copy.View(..copy.empty_view(), cited:))
    == Error(Wrong("cited"))
}

pub fn a_text_over_the_view_limit_is_refused_by_size_test() {
  let text = string.repeat(" ", copy.view_limit + 1)

  assert copy.decode_view(text) == Error(codec.TooLarge(copy.view_limit + 1))
}

pub fn the_worst_case_of_section_6_fits_the_limit_test() {
  // Every list at its bound, each string at its bound, and every byte a
  // control character that JSON writes as six bytes.
  let words = string.repeat("\u{1}", copy.string_bytes - 10)
  let row = open(0, 1, words)
  let view =
    copy.View(
      ..view_of(0, words),
      cited: list.repeat(copy.Cited(1, fact.Milestone, words), copy.cited_most),
      open: list.repeat(row, copy.open_most),
    )

  // The writer would clip: the encoded size, not the raw one, is what counts,
  // so this view is over the limit and is refused whole.
  assert case copy.encode_view(view) {
    Error(codec.TooLarge(bytes)) -> bytes > copy.view_limit
    _ -> False
  }

  // With the plain text the same counts fit.
  let plain = string.repeat("a", copy.string_bytes - 10)
  let view =
    copy.View(
      ..view_of(0, plain),
      cited: list.repeat(copy.Cited(1, fact.Milestone, plain), copy.cited_most),
      open: list.repeat(open(0, 1, plain), copy.open_most),
    )

  assert copy.decode_view(written(view)) == Ok(view)
  assert insight.bytes(written(view)) < copy.view_limit
}

// ---------------------------------------------------------------------------
// The cards column
// ---------------------------------------------------------------------------

fn entry(i: Int) -> copy.Entry {
  case i % 6 {
    0 -> copy.Entry(copy.LineEntry, 7000 + i, i, 1_790_000_000_000)
    1 -> copy.Entry(copy.OpenEntry, 7000 + i, 0, 1_790_000_000_000)
    2 -> copy.Entry(copy.WaitingEntry, 7000 + i, 0, 1_790_000_000_000)
    3 -> copy.Entry(copy.ClaimEntry, 7000 + i, 0, 1_790_000_000_000)
    4 -> copy.Entry(copy.AnswerEntry, 7000 + i, 0, 1_790_000_000_000)
    _ -> copy.Entry(copy.GapEntry, 7000 + i, 0, 1_790_000_000_000)
  }
}

pub fn the_column_has_the_shape_the_note_names_test() {
  assert copy.encode_cards([
      copy.Entry(copy.LineEntry, 7290, 11, 1_789_999_000_000),
      copy.Entry(copy.GapEntry, 5, 0, 6),
    ])
    == Ok("[[\"l\",7290,11,1789999000000],[\"g\",5,0,6]]")
}

pub fn entries_read_back_as_written_test() {
  qcheck.run(config(3), qcheck.bounded_int(0, 300), fn(count) {
    let entries = list.map(span(0, count), entry)

    assert copy.encode_cards(entries) |> result_map_cards == Ok(entries)
  })
}

fn result_map_cards(text: Result(String, codec.Refusal)) {
  case text {
    Ok(text) -> copy.decode_cards(text)
    Error(refusal) -> Error(refusal)
  }
}

pub fn damaged_entries_are_refused_test() {
  [
    #("", Unreadable),
    #("{", Unreadable),
    #("null", Wrong("cards")),
    #("{}", Wrong("cards")),
    #("[1]", Wrong("entry")),
    #("[[\"l\",1,1]]", Wrong("entry")),
    #("[[\"l\",1,1,1,1]]", Wrong("entry")),
    #("[[\"x\",1,0,1]]", Wrong("kind")),
    #("[[1,1,0,1]]", Wrong("entry")),
    #("[[\"o\",-1,0,1]]", Wrong("number")),
    #("[[\"o\",1,2,1]]", Wrong("since")),
    #("[[\"o\",1,0,\"1\"]]", Wrong("at")),
    #("[[\"o\",1.5,0,1]]", Wrong("number")),
  ]
  |> list.each(fn(row) {
    assert copy.decode_cards(row.0) == Error(row.1)
  })
}

pub fn a_column_over_its_bounds_is_refused_test() {
  let many = list.map(span(1, copy.cards_most + 1), entry)

  assert copy.encode_cards(many) == Error(Wrong("cards"))
  assert copy.encode_cards(list.take(many, copy.cards_most))
    == Ok(string_of(list.take(many, copy.cards_most)))
  assert copy.decode_cards(string.repeat(" ", copy.cards_limit + 1))
    == Error(codec.TooLarge(copy.cards_limit + 1))
}

fn string_of(entries: List(copy.Entry)) -> String {
  entries
  |> list.map(fn(one) {
    json.Array([
      json.String(case one.kind {
        copy.LineEntry -> "l"
        copy.OpenEntry -> "o"
        copy.WaitingEntry -> "w"
        copy.ClaimEntry -> "c"
        copy.AnswerEntry -> "a"
        copy.GapEntry -> "g"
      }),
      json.Int(one.pos),
      json.Int(one.since),
      json.Int(one.at),
    ])
  })
  |> json.Array
  |> json.to_string
}

pub fn the_largest_column_fits_its_limit_test() {
  // 1,922 entries of the longest digits stay under 96 KiB.
  let big = 9_999_999_999_999
  let entries =
    list.repeat(copy.Entry(copy.LineEntry, big, big, big), copy.cards_most)

  assert copy.encode_cards(entries) |> result_map_cards == Ok(entries)
}

pub fn a_count_has_no_entry_test() {
  assert copy.entry_of_card(card.Tally(card.Count(card.FailedResponses, 3)))
    == None
}

pub fn the_entries_of_built_cards_count_what_the_builder_counts_test() {
  qcheck.run(config(4), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let one = support.case_from(drawn)
    let built =
      card.build(
        support.input_of(one.specs, one.number, one.covers),
        support.reader(),
        one.place,
      )
    let entries =
      list.filter_map(built.cards, fn(c) {
        option_to_result(copy.entry_of_card(c))
      })
    let assert Ok(stored) = copy.encode_cards(entries)
      as "the entries of built cards encode"
    let assert Ok(back) = copy.decode_cards(stored)
      as "the stored entries decode"

    assert back == entries
    assert copy.bases(back)
      == list.filter_map(built.cards, fn(c) {
        option_to_result(card.basis_of(c))
      })
    assert card.count_new(one.place, copy.bases(back)) == built.counts.new
  })
}

fn option_to_result(value: option.Option(a)) -> Result(a, Nil) {
  case value {
    Some(found) -> Ok(found)
    None -> Error(Nil)
  }
}

// The integers from `from` to `to`, both included, in order.
fn span(from: Int, to: Int) -> List(Int) {
  int.range(from:, to: to + 1, with: [], run: fn(acc, n) { [n, ..acc] })
  |> list.reverse
}

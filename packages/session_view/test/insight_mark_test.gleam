//// What is new for a reader (protocol-change/135, section 8, and decision 6).
////
//// A card is new when the reader has a valid mark and the card is beyond it:
//// by position alone for an open row, a claim, an answer and a gap, and by
//// position or `since` for a line the model wrote. The tests check each of the
//// reader's three states against each kind of card, exactly at the mark and just
//// past it, and then the four reasons a line is new in decision 6 (newer
//// records, a fact the marked brief lacked, a fact that came back, a status that
//// changed) and the one case that is not new (a reworded line), through real
//// briefs, `assemble` and `card.build`.
////
//// The expected values come from `insight_mark_support`'s model, written from
//// the text of section 8, or are written out by hand. Nothing here asks `mark` or
//// `card.age` what the answer should be.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import insight_mark_support as support
import insight_support as base
import qcheck
import session_view/insight/assemble
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/mark
import session_view/insight/record
import session_view/insight/state

const seed = 20_261_202

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed + offset))
}

/// The age of the card of spec `i`.
fn age_of(built: card.Built, i: Int, spec: support.Spec) -> card.Age {
  let want = support.ref_of(i, spec)
  let assert Ok(found) =
    list.find(built.cards, fn(one) { card.ref(one) == want })
    as "every generated spec builds a card"

  case found {
    card.Dated(age:, ..) -> age
    card.Tally(..) -> card.Unmarked
  }
}

/// The age of one card alone in a session with a brief, for a reader.
fn age_in(place: mark.Place, spec: support.Spec) -> card.Age {
  let one = support.input_of([spec], Some(3), Some(8))

  age_of(card.build(one, support.reader(), place), 0, spec)
}

const every_kind = [
  support.LineKind,
  support.RowKind,
  support.WaitingKind,
  support.ClaimKind,
  support.AnswerKind,
  support.GapKind,
]

// ---------------------------------------------------------------------------
// The reader's states against each kind of card
// ---------------------------------------------------------------------------

// With a valid mark at sequence 5 and brief 2, written out by hand: a card that
// only its position decides is not new at 5 or below and new at 6, whatever
// value its `since` field would have; a line is new at 6 or when its `since` is
// 3, and not new when both are at or below the mark.
pub fn the_boundaries_at_a_valid_mark_are_exact_test() {
  let held = mark.Marked(mark.Mark(5, 2))
  let plain = [
    support.RowKind,
    support.WaitingKind,
    support.ClaimKind,
    support.AnswerKind,
    support.GapKind,
  ]

  list.each(plain, fn(kind) {
    // A `since` of 99 on a card that has none must change nothing.
    assert age_in(held, support.Spec(kind, 4, 99)) == card.Before
    assert age_in(held, support.Spec(kind, 5, 99)) == card.Before
    assert age_in(held, support.Spec(kind, 6, 99)) == card.New
    assert age_in(held, support.Spec(kind, 0, 99)) == card.Before
  })

  assert age_in(held, support.Spec(support.LineKind, 5, 2)) == card.Before
  assert age_in(held, support.Spec(support.LineKind, 4, 2)) == card.Before
  assert age_in(held, support.Spec(support.LineKind, 5, 0)) == card.Before
  assert age_in(held, support.Spec(support.LineKind, 6, 2)) == card.New
  assert age_in(held, support.Spec(support.LineKind, 5, 3)) == card.New
  assert age_in(held, support.Spec(support.LineKind, 4, 9)) == card.New
  assert age_in(held, support.Spec(support.LineKind, 6, 3)) == card.New
}

// A reader with no mark, and a reader whose mark a rewind reset, see every kind
// of card as unmarked, at any position and any `since`, and have no count.
pub fn a_reader_without_a_valid_mark_ages_every_card_unmarked_test() {
  list.each([mark.NoMark, mark.Rewound], fn(place) {
    list.each(every_kind, fn(kind) {
      list.each([0, 1, 5, 6, 12], fn(pos) {
        list.each([0, 3, 99], fn(since) {
          let spec = support.Spec(kind, pos, since)

          assert age_in(place, spec) == card.Unmarked

          let one = support.input_of([spec], Some(3), Some(8))

          assert card.build(one, support.reader(), place).counts.new
            == card.NotMarked
        })
      })
    })
  })
}

// Every state against every kind, at the mark's sequence minus one, at it and
// past it, with the brief number of the mark below, at and above the line's
// `since`. The expected age is the model's.
pub fn every_state_kind_and_offset_follows_the_model_test() {
  let places = [
    mark.NoMark,
    mark.Rewound,
    mark.Marked(mark.Mark(5, 2)),
    mark.Marked(mark.Mark(0, 0)),
  ]

  list.each(places, fn(place) {
    list.each(every_kind, fn(kind) {
      list.each([-1, 0, 1], fn(by) {
        list.each([-1, 0, 1], fn(since_by) {
          let spec = support.Spec(kind, int.max(5 + by, 0), 2 + since_by)

          assert age_in(place, spec) == support.model_age(place, spec)
        })
      })
    })
  })
}

// ---------------------------------------------------------------------------
// The brief's number matters only to a line
// ---------------------------------------------------------------------------

// An open row, a claim, an answer and a gap are new by position alone. Changing
// the number of the brief the view was written from, and the brief number of the
// mark, never changes their age.
pub fn only_a_line_reads_a_brief_number_test() {
  qcheck.run(config(1), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let one = support.case_from(drawn)
    let other_mark = case one.place {
      mark.Marked(mark.Mark(seq, brief_number)) ->
        mark.Marked(mark.Mark(seq, brief_number + 7))
      mark.NoMark -> mark.NoMark
      mark.Rewound -> mark.Rewound
    }
    let built =
      card.build(
        support.input_of(one.specs, one.number, one.covers),
        support.reader(),
        one.place,
      )
    let moved =
      card.build(
        support.input_of(
          one.specs,
          option.map(one.number, int.add(_, 5)),
          one.covers,
        ),
        support.reader(),
        other_mark,
      )

    list.index_map(one.specs, fn(spec, i) {
      case support.is_line(spec) {
        True -> Nil
        False -> {
          assert age_of(built, i, spec) == age_of(moved, i, spec)
        }
      }
    })
    |> list.each(fn(_) { Nil })
  })
}

// ---------------------------------------------------------------------------
// The generated sessions follow the model, and reach every case
// ---------------------------------------------------------------------------

// Every card of a generated session has the model's age, and the new count is the
// model's: no count without a valid mark, and the number of new cards with one.
pub fn generated_cards_follow_the_model_test() {
  qcheck.run(config(2), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let one = support.case_from(drawn)
    let built =
      card.build(
        support.input_of(one.specs, one.number, one.covers),
        support.reader(),
        one.place,
      )

    list.index_map(one.specs, fn(spec, i) {
      assert age_of(built, i, spec) == support.model_age(one.place, spec)
    })

    assert built.counts.new
      == case one.place {
        mark.NoMark | mark.Rewound -> card.NotMarked
        mark.Marked(..) ->
          card.NewCards(list.count(one.specs, support.model_new(one.place, _)))
      }
  })
}

// What the generated sessions contain, counted by one pass over fixed seeds. The
// property above draws its integers from qcheck and this census uses the seeds of
// `support.seeds`, so it shows what the generator reaches and not which cases the
// property ran.
type Census {
  Census(
    only_since: Int,
    only_position: Int,
    both: Int,
    neither: Int,
    plain_new: Int,
    plain_old: Int,
    no_mark: Int,
    rewound: Int,
  )
}

fn census() -> Census {
  list.fold(
    support.seeds(600),
    Census(0, 0, 0, 0, 0, 0, 0, 0),
    fn(total, drawn) {
      let one = support.case_from(drawn)
      let total = case one.place {
        mark.NoMark -> Census(..total, no_mark: total.no_mark + 1)
        mark.Rewound -> Census(..total, rewound: total.rewound + 1)
        mark.Marked(..) -> total
      }

      list.fold(one.specs, total, fn(total, spec) {
        case one.place, support.is_line(spec) {
          mark.Marked(mark.Mark(seq, brief_number)), True ->
            case spec.pos > seq, spec.since > brief_number {
              False, True -> Census(..total, only_since: total.only_since + 1)
              True, False ->
                Census(..total, only_position: total.only_position + 1)
              True, True -> Census(..total, both: total.both + 1)
              False, False -> Census(..total, neither: total.neither + 1)
            }
          mark.Marked(mark.Mark(seq, _)), False ->
            case spec.pos > seq {
              True -> Census(..total, plain_new: total.plain_new + 1)
              False -> Census(..total, plain_old: total.plain_old + 1)
            }
          mark.NoMark, _ | mark.Rewound, _ -> total
        }
      })
    },
  )
}

// The minimums were chosen before the first run. Over 600 seeds a session has
// 4 cards on average and a line is one of 6 kinds, so about 360 lines are drawn,
// half of them for a valid mark. A line's position is above the mark about half
// the time and its `since` is above the mark's brief about a third of the time,
// which gives about 30 or more of each of the four classes. 10 is a third of the
// smallest of those. A third of the seeds draw each of the two states that have
// no valid mark, about 150, and 50 is a third of that. About 90 plain cards fall
// on each side of a valid mark, and 30 is a third of that.
pub fn the_generated_sessions_reach_every_case_test() {
  let got = census()

  assert got.only_since >= 10
  assert got.only_position >= 10
  assert got.both >= 10
  assert got.neither >= 10
  assert got.plain_new >= 30
  assert got.plain_old >= 30
  assert got.no_mark >= 50
  assert got.rewound >= 50
}

// ---------------------------------------------------------------------------
// Decision 6, through real briefs
// ---------------------------------------------------------------------------

fn standing_open() -> state.Standing {
  state.Current
}

fn standing_settled() -> state.Standing {
  state.Closed(fact.Resolves, 4)
}

/// A line of the model that cites `cites`, each in `standing`.
fn model(
  text: String,
  cites: List(Int),
  standing: state.Standing,
) -> brief.Line {
  brief.Line(text, cites, list.map(cites, fn(n) { #(n, standing) }))
}

/// A brief with these lines under "Where it stands".
fn brief_of(lines: List(brief.Line)) -> brief.Brief {
  brief.Brief(1, 0, lines, [], [], [], [], None, 0, "", [])
}

fn stamped(
  one: brief.Brief,
  previous: option.Option(brief.Brief),
  number: Int,
) -> brief.Brief {
  let assert Ok(done) = brief.stamp(one, previous, number, "model-a")
    as "a stamp the test expects to work"

  done
}

/// The facts of the scenarios. Fact 3 is a blocker that fact 4 settles with a
/// tool result, so its standing is closed and its position is that of fact 4.
/// Fact 5's record is newer than the reader's mark.
fn facts() -> List(fact.Fact) {
  [
    base.stored(1, fact.Milestone, fact.FromClaim, ["e10"], []),
    base.stored(2, fact.Milestone, fact.FromClaim, ["e20"], []),
    base.stored(3, fact.Blocker, fact.FromClaim, ["e30"], []),
    base.stored(4, fact.Milestone, fact.FromResult, ["e40"], [
      fact.Link(fact.Resolves, 3),
    ]),
    base.stored(5, fact.Milestone, fact.FromClaim, ["e60"], []),
  ]
}

/// The cards of a session whose stored brief is `one`.
fn cards_of(one: brief.Brief, place: mark.Place) -> card.Built {
  let stamps =
    list.map([10, 20, 30, 40, 60], fn(seq) {
      assemble.Stamp("e" <> int.to_string(seq), seq, 1000 + seq)
    })
  let stored =
    assemble.Stored(
      Some(one),
      facts(),
      [],
      [],
      [],
      state.Counts(0, 0),
      set.from_list(list.map(stamps, fn(stamp) { stamp.entry })),
      stamps,
      record.no_one(),
      dict.new(),
    )
  let assert Ok(got) = assemble.assemble(stored)
    as "the scenario's session has no failure"

  card.build(got, support.reader(), place)
}

/// The age of each line of "Where it stands", by its place in the section.
fn ages(built: card.Built) -> List(card.Age) {
  list.filter_map(built.cards, fn(one) {
    case one {
      card.Dated(content: card.LineCard(section: brief.Where, ..), age:, ..) ->
        Ok(age)
      card.Dated(..) | card.Tally(..) -> Error(Nil)
    }
  })
}

// A reader marked brief 1 at sequence 50. Brief 2 rewords the line about fact 1
// (the same fact in the same standing, with records at or below the mark), adds a
// line about fact 2, which brief 1 never cited, and cites fact 3 settled, which
// brief 1 cited open. Only the reworded line is not new, and the other two are
// new for no reason but their `since`.
pub fn a_reworded_line_is_not_new_and_a_new_fact_or_a_new_status_is_test() {
  let first =
    stamped(
      brief_of([
        model("fact 1", [1], standing_open()),
        model("fact 3", [3], standing_open()),
      ]),
      None,
      1,
    )
  let second =
    stamped(
      brief_of([
        model("fact 1, said another way", [1], standing_open()),
        model("fact 2", [2], standing_open()),
        model("fact 3 is settled", [3], standing_settled()),
      ]),
      Some(first),
      2,
    )
  let held = mark.Marked(mark.Mark(50, 1))
  let built = cards_of(second, held)

  assert second.since == [#(1, 1), #(2, 2), #(3, 2)]
  assert ages(built) == [card.Before, card.New, card.New]
}

// Fact 1 is cited by brief 1, left out of brief 2 and cited again by brief 3.
// A reader who marked either brief sees that line as new, because the fact came
// back, though its records are old and its standing did not change. A line about
// fact 2, cited by all three briefs in one standing, is not new for a reader who
// marked brief 1.
pub fn a_fact_that_came_back_is_new_and_one_that_stayed_is_not_test() {
  let first =
    stamped(
      brief_of([
        model("fact 1", [1], standing_open()),
        model("fact 2", [2], standing_open()),
      ]),
      None,
      1,
    )
  let second =
    stamped(brief_of([model("fact 2", [2], standing_open())]), Some(first), 2)
  let third =
    stamped(
      brief_of([
        model("fact 1 again", [1], standing_open()),
        model("fact 2", [2], standing_open()),
      ]),
      Some(second),
      3,
    )

  assert third.since == [#(1, 3), #(2, 1)]
  assert ages(cards_of(third, mark.Marked(mark.Mark(50, 1))))
    == [card.New, card.Before]
  assert ages(cards_of(third, mark.Marked(mark.Mark(50, 2))))
    == [card.New, card.Before]
  assert ages(cards_of(third, mark.Marked(mark.Mark(50, 3))))
    == [card.Before, card.Before]
}

// A line that cites a fact the reader was already sent, in the same standing, is
// new only when its records are newer than the mark. Fact 5's record, at 60, is
// above a mark at 50 and not above one at 60.
pub fn a_line_with_newer_records_is_new_and_nothing_else_makes_it_so_test() {
  let first =
    stamped(brief_of([model("fact 5", [5], standing_open())]), None, 1)
  let second =
    stamped(
      brief_of([model("fact 5, said again", [5], standing_open())]),
      Some(first),
      2,
    )

  assert second.since == [#(5, 1)]
  assert ages(cards_of(second, mark.Marked(mark.Mark(50, 1)))) == [card.New]
  assert ages(cards_of(second, mark.Marked(mark.Mark(60, 1)))) == [card.Before]
}

// A status that changes is new once. Brief 2 cites fact 3 settled, and so does
// brief 3, so a reader who marked brief 2 does not see it again, and one who
// marked only brief 1 does.
pub fn a_status_that_changed_is_new_once_test() {
  let first =
    stamped(brief_of([model("fact 3", [3], standing_open())]), None, 1)
  let second =
    stamped(
      brief_of([model("fact 3", [3], standing_settled())]),
      Some(first),
      2,
    )
  let third =
    stamped(
      brief_of([model("fact 3", [3], standing_settled())]),
      Some(second),
      3,
    )

  assert third.since == [#(3, 2)]
  assert ages(cards_of(third, mark.Marked(mark.Mark(50, 1)))) == [card.New]
  assert ages(cards_of(third, mark.Marked(mark.Mark(50, 2)))) == [card.Before]
}

// The input carries what `brief.line_since` says and the brief's own number, for
// every line. An open row has no field for either, so the type already makes it
// impossible for a row to carry one, and no row exists here because every open
// problem is settled.
pub fn a_line_carries_its_since_and_the_brief_number_test() {
  let first =
    stamped(
      brief_of([
        model("fact 1", [1], standing_open()),
        model("fact 3", [3], standing_open()),
      ]),
      None,
      1,
    )
  let second =
    stamped(
      brief_of([
        model("fact 1, and fact 2", [1, 2], standing_open()),
        model("fact 3 settled", [3], standing_settled()),
      ]),
      Some(first),
      2,
    )
  let stamps =
    list.map([10, 20, 30, 40, 60], fn(seq) {
      assemble.Stamp("e" <> int.to_string(seq), seq, 1000 + seq)
    })
  let stored =
    assemble.Stored(
      Some(second),
      facts(),
      [],
      [],
      [],
      state.Counts(0, 0),
      set.from_list(list.map(stamps, fn(stamp) { stamp.entry })),
      stamps,
      record.no_one(),
      dict.new(),
    )
  let assert Ok(got) = assemble.assemble(stored)
    as "the scenario's session has no failure"
  let assert Some(written) = got.brief as "the session has a brief"

  assert written.number == 2
  assert list.map(written.lines, fn(line) { line.since }) == [2, 2]
  assert list.map(written.lines, fn(line) { line.since })
    == list.map(second.where, brief.line_since(second, _))
  assert list.map(got.rows, fn(row) { row.fact }) == []
}

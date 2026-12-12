//// What a press may mark (`card.mark_to`, protocol-change/135, section 8, and C4
//// of section 12).
////
//// A reply carries `mark_to` only when the view has a brief that covers a record
//// on the lineage, every at-risk card was delivered, and this is the last page.
//// The pair is all or nothing, so a mark never goes past a card that was not
//// delivered. The property below draws sessions, readers, views, deliveries and
//// pages, works out the at-risk set from the model of section 8, checks that
//// `card.at_risk` gives the same cards, and checks both the answer and what a
//// reader who uses the mark
//// sees afterwards: every card that was new before and was not delivered is still
//// new, and every card that the mark covers is not new.

import gleam/list
import gleam/option.{None, Some}
import gleam/set
import insight_mark_support as support
import qcheck
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/state

const seed = 20_261_203

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed + offset))
}

// ---------------------------------------------------------------------------
// By hand
// ---------------------------------------------------------------------------

fn spec(kind: support.Kind, pos: Int) -> support.Spec {
  support.Spec(kind, pos, 0)
}

/// The cards of two cards' session, with brief 3 covering sequence 8.
fn two_cards() -> #(card.Built, card.Card, card.Card, card.Ref, card.Ref) {
  let specs = [spec(support.RowKind, 4), spec(support.ClaimKind, 6)]
  let built =
    card.build(
      support.input_of(specs, Some(3), Some(8)),
      support.reader(),
      mark.NoMark,
    )
  let assert [first, second] = specs as "two specs"
  let found = fn(i, one) {
    let assert Ok(got) =
      list.find(built.cards, fn(c) { card.ref(c) == support.ref_of(i, one) })
      as "the card is built"

    got
  }

  #(
    built,
    found(0, first),
    found(1, second),
    support.ref_of(0, first),
    support.ref_of(1, second),
  )
}

pub fn a_last_page_with_nothing_at_risk_gives_the_pair_test() {
  let empty =
    card.build(
      support.input_of([], Some(3), Some(8)),
      support.reader(),
      mark.NoMark,
    )

  // The same two cards as `two_cards`, under a mark that already covers both, so
  // that `card.at_risk` finds none of them.
  let covered =
    card.build(
      support.input_of(
        [spec(support.RowKind, 4), spec(support.ClaimKind, 6)],
        Some(3),
        Some(8),
      ),
      support.reader(),
      mark.Marked(mark.Mark(8, 3)),
    )

  assert card.mark_to(empty, [], card.LastPage) == Some(#(8, 3))
  assert card.at_risk(covered) == []
  assert card.mark_to(covered, [], card.LastPage) == Some(#(8, 3))
}

pub fn an_earlier_page_gives_nothing_test() {
  let #(built, _, _, one, two) = two_cards()

  assert card.mark_to(built, [], card.EarlierPage) == None
  assert card.mark_to(built, [one, two], card.EarlierPage) == None
}

pub fn a_view_with_no_brief_or_no_covered_point_gives_nothing_test() {
  let no_brief =
    card.build(support.input_of([], None, None), support.reader(), mark.NoMark)
  let off_lineage =
    card.build(
      support.input_of([], Some(3), None),
      support.reader(),
      mark.NoMark,
    )

  assert card.mark_to(no_brief, [], card.LastPage) == None
  assert card.mark_to(off_lineage, [], card.LastPage) == None
}

// A card at risk that was not delivered holds the whole pair back, whichever
// other card was delivered, and extra references that are not at risk change
// nothing.
pub fn an_at_risk_card_that_was_not_delivered_holds_the_pair_back_test() {
  let #(built, _, _, one, two) = two_cards()
  let extra = card.GapRef(99)

  // The same two cards under a mark at 4: only the claim, at 6, is at risk.
  let marked =
    card.build(
      support.input_of(
        [spec(support.RowKind, 4), spec(support.ClaimKind, 6)],
        Some(3),
        Some(8),
      ),
      support.reader(),
      mark.Marked(mark.Mark(4, 3)),
    )

  assert card.mark_to(built, [one], card.LastPage) == None
  assert card.mark_to(built, [two], card.LastPage) == None
  assert card.mark_to(built, [], card.LastPage) == None
  assert card.mark_to(built, [one, two], card.LastPage) == Some(#(8, 3))
  assert card.mark_to(built, [two, extra, one], card.LastPage) == Some(#(8, 3))
  assert card.mark_to(marked, [two], card.LastPage) == Some(#(8, 3))
  assert card.mark_to(marked, [one], card.LastPage) == None
}

// A later fact moved the line above the cover. The line also cites a fact that
// the marked brief lacked, so its `since` is above the marked brief number. A
// press that did not send the line would record brief 2 as sent and hide that
// fact, although the line stays new by its position. The line is at risk by its
// `since` whatever its position, so the press waits for it.
pub fn a_line_above_the_cover_with_a_newer_fact_holds_the_pair_back_test() {
  let built =
    card.build(
      support.input_of(
        [
          support.Spec(support.LineKind, 25, 2),
          support.Spec(support.ClaimKind, 15, 0),
        ],
        Some(2),
        Some(20),
      ),
      support.reader(),
      mark.Marked(mark.Mark(10, 1)),
    )
  let line = card.LineRef(777, brief.Where, 1)
  let claim = card.ClaimRef(2)

  assert set.from_list(list.map(card.at_risk(built), card.ref))
    == set.from_list([line, claim])
  assert card.mark_to(built, [claim], card.LastPage) == None
  assert card.mark_to(built, [line, claim], card.LastPage) == Some(#(20, 2))
}

// The same view for a reader whose mark is of brief 2: the line cites nothing
// that the marked brief lacked and its position is above the cover, so only the
// claim is at risk.
pub fn a_view_of_an_older_brief_leaves_the_line_out_test() {
  let built =
    card.build(
      support.input_of(
        [
          support.Spec(support.LineKind, 25, 2),
          support.Spec(support.ClaimKind, 15, 0),
        ],
        Some(2),
        Some(20),
      ),
      support.reader(),
      mark.Marked(mark.Mark(10, 2)),
    )

  assert list.map(card.at_risk(built), card.ref) == [card.ClaimRef(2)]
}

// No stored brief can hold a `since` above its own number, because
// `brief.stamp` and the codec never allow one. The test keeps the code to the
// upper bound `since <= b` in the formula of 135 all the same.
pub fn a_since_above_the_views_number_is_not_at_risk_test() {
  let built =
    card.build(
      support.input_of(
        [support.Spec(support.LineKind, 5, 3)],
        Some(2),
        Some(20),
      ),
      support.reader(),
      mark.Marked(mark.Mark(10, 1)),
    )

  assert card.at_risk(built) == []
  assert card.mark_to(built, [], card.LastPage) == Some(#(20, 2))
}

// With no valid mark a count is never at risk, because it has no position and
// is never new (protocol-change/135, section 8, the addendum of 2026-12-03). A
// line is at risk whatever its position, and a claim below the cover is too.
pub fn a_count_that_was_not_sent_does_not_hold_the_pair_back_without_a_mark_test() {
  let given =
    input.Input(
      ..support.input_of(
        [
          support.Spec(support.LineKind, 25, 2),
          support.Spec(support.ClaimKind, 15, 0),
        ],
        Some(2),
        Some(20),
      ),
      harness: state.Counts(3, 0),
    )
  let built = card.build(given, support.reader(), mark.NoMark)
  let count = card.CountRef(card.FailedResponses)
  let others = [card.LineRef(777, brief.Where, 1), card.ClaimRef(2)]

  assert !list.contains(list.map(card.at_risk(built), card.ref), count)
  assert set.from_list(list.map(card.at_risk(built), card.ref))
    == set.from_list(others)
  assert card.mark_to(built, others, card.LastPage) == Some(#(20, 2))
  assert card.mark_to(built, [card.ClaimRef(2)], card.LastPage) == None
}

// A card above the covered point stays new after a press, which stores at most
// that point, so it does not hold the pair back for a reader with no mark, or
// for one whose mark a rewind reset.
pub fn a_card_above_the_cover_does_not_hold_the_pair_back_without_a_mark_test() {
  let specs = [spec(support.ClaimKind, 15), spec(support.RowKind, 25)]
  let input = support.input_of(specs, Some(2), Some(20))

  list.each([mark.NoMark, mark.Rewound], fn(place) {
    let built = card.build(input, support.reader(), place)
    let below = card.ClaimRef(1)

    assert list.map(card.at_risk(built), card.ref) == [below]
    assert card.mark_to(built, [below], card.LastPage) == Some(#(20, 2))
  })
}

// ---------------------------------------------------------------------------
// The property
// ---------------------------------------------------------------------------

/// Why the model says a case gives what it gives.
type Why {
  NoPoint
  EarlierPageWhy
  NotDelivered
  Given
}

/// What one case showed.
type Verdict {
  Verdict(
    why: Why,
    place: mark.Place,
    at_risk: Int,
    undelivered_new: Int,
    cards: Int,
  )
}

/// Checks one generated case and says what it was.
fn check(one: support.Case) -> Verdict {
  let given = support.input_of(one.specs, one.number, one.covers)
  let built = card.build(given, support.reader(), one.place)
  let indexed = list.index_map(one.specs, fn(spec, i) { #(i, spec) })

  // The view's pair, when it is defined. The model says nothing is at risk for a
  // view with no pair.
  let target = case one.number, one.covers {
    Some(b), Some(c) -> Some(#(c, b))
    Some(_), None | None, Some(_) | None, None -> None
  }
  let risky =
    list.filter(indexed, fn(pair) {
      support.model_at_risk(one.place, pair.1, target)
    })
  let sent =
    list.filter(indexed, fn(pair) { support.delivered(one.mask, pair.0) })
  let all_sent =
    list.all(risky, fn(pair) { support.delivered(one.mask, pair.0) })

  // What section 8 says the answer is.
  let want = case target, one.page, all_sent {
    Some(pair), card.LastPage, True -> Some(pair)
    Some(_), _, _ | None, _, _ -> None
  }
  let why = case target, one.page, all_sent {
    None, _, _ -> NoPoint
    Some(_), card.EarlierPage, _ -> EarlierPageWhy
    Some(_), card.LastPage, False -> NotDelivered
    Some(_), card.LastPage, True -> Given
  }
  let got =
    card.mark_to(
      built,
      list.map(sent, fn(pair) { support.ref_of(pair.0, pair.1) }),
      one.page,
    )

  // The code's at-risk set is the model's.
  let model_refs =
    set.from_list(list.map(risky, fn(pair) { support.ref_of(pair.0, pair.1) }))

  assert set.from_list(list.map(card.at_risk(built), card.ref)) == model_refs
  assert got == want

  let undelivered =
    list.filter(indexed, fn(pair) { !support.delivered(one.mask, pair.0) })
  let held = list.filter(undelivered, fn(pair) { stays(one.place, pair.1) })

  case got {
    None -> Nil
    Some(#(seq, brief_number)) -> {
      let after = mark.Marked(mark.Mark(seq, brief_number))
      let later = card.build(given, support.reader(), after)

      // A card the reader still had to see, or could not tell, stays new.
      list.each(held, fn(pair) {
        assert support.model_new(after, pair.1)
      })

      // Every card has the model's age under the new mark, and a card that the
      // new mark covers is not new.
      list.each(indexed, fn(pair) {
        let want_age = support.model_age(after, pair.1)
        let assert Ok(found) =
          list.find(later.cards, fn(got) {
            card.ref(got) == support.ref_of(pair.0, pair.1)
          })
          as "the card is built"

        assert case found {
          card.Dated(age:, ..) -> age == want_age
          card.Tally(..) -> False
        }

        case covered(pair.1, seq, brief_number) {
          True -> {
            assert !support.model_new(after, pair.1)
          }
          False -> Nil
        }
      })
    }
  }

  Verdict(
    why:,
    place: one.place,
    at_risk: list.length(risky),
    undelivered_new: list.length(held),
    cards: list.length(one.specs),
  )
}

/// Whether a card must keep counting as new after a press, if it was not
/// delivered: it was new under a valid mark, or the reader had no valid mark and
/// so everything must be left uncovered.
fn stays(place: mark.Place, spec: support.Spec) -> Bool {
  case place {
    mark.NoMark | mark.Rewound -> True
    mark.Marked(..) -> support.model_new(place, spec)
  }
}

/// Whether a mark `(seq, brief_number)` covers a card.
fn covered(spec: support.Spec, seq: Int, brief_number: Int) -> Bool {
  spec.pos <= seq && { !support.is_line(spec) || spec.since <= brief_number }
}

pub fn mark_to_never_covers_a_card_that_was_at_risk_and_not_delivered_test() {
  qcheck.run(config(1), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let _ = check(support.case_from(drawn))

    Nil
  })
}

// What the generated cases reach. The property draws its integers from qcheck,
// and this census uses the fixed seeds of `support.seeds`, so it shows what the
// generator reaches and not which cases the property ran. The minimums were chosen before the first run. Over 600 seeds the view
// has no brief for a fifth of them and no covered point for another fifth, so
// about 240 have no point, and 30 is an eighth of that. A quarter are earlier
// pages, about 90 of the rest, and 30 is a third of that. The answer is given
// when the rest delivers every at-risk card, which a reader with a valid mark and
// a few cards meets about a tenth of the time, about 60 in all, and 10 is a sixth
// of that. The cases with a valid mark that is given are about half of those, and
// 3 is a tenth of them. A given answer that leaves a new card undelivered needs
// a card beyond the covered point, and 2 is the least that shows the safety check
// is not empty.
pub fn the_generated_cases_reach_every_answer_test() {
  let verdicts =
    list.map(support.seeds(600), fn(drawn) { check(support.case_from(drawn)) })
  let count = fn(keep: fn(Verdict) -> Bool) { list.count(verdicts, keep) }
  let valid = fn(one: Verdict) {
    case one.place {
      mark.Marked(..) -> True
      mark.NoMark | mark.Rewound -> False
    }
  }

  assert count(fn(one) { one.why == NoPoint }) >= 30
  assert count(fn(one) { one.why == EarlierPageWhy }) >= 30
  assert count(fn(one) { one.why == NotDelivered }) >= 30
  assert count(fn(one) { one.why == Given }) >= 10
  assert count(fn(one) { one.why == Given && valid(one) }) >= 3
  assert count(fn(one) { one.why == Given && one.cards > 0 && one.at_risk == 0 })
    >= 2
  assert count(fn(one) { one.why == Given && one.undelivered_new > 0 }) >= 2
}

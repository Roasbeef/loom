//// The heads' count of new cards (C7 of protocol-change/135, section 12).
////
//// The feed's heads read a stored column of `[kind, pos, since, at]` and never
//// the view. Their count of new cards must be the number of cards the builder
//// marks new, for the same reader. Both go through `card.age`, so the tests
//// build a session, store one entry for each card the way the column does (a
//// kind letter, a position and a `since`, with 0 for every card but a line), read
//// the entries back as `card.Basis` values, and check that `card.count_new` over
//// them equals what the builder counted, what the builder's cards say, and the
//// model's count from `insight_mark_support`.

import gleam/list
import gleam/option.{Some}
import insight_mark_support as support
import qcheck
import session_view/insight/card
import session_view/insight/mark

const seed = 20_261_204

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed + offset))
}

/// The kind letter the `cards` column writes for a spec.
fn letter(spec: support.Spec) -> String {
  case spec.kind {
    support.LineKind -> "l"
    support.RowKind -> "o"
    support.WaitingKind -> "w"
    support.ClaimKind -> "c"
    support.AnswerKind -> "a"
    support.GapKind -> "g"
  }
}

/// One stored entry of the column, as the daemon reads it back: the kind
/// letter, the position and the `since`, which is 0 for every card but a line.
type Entry {
  Entry(letter: String, pos: Int, since: Int)
}

fn entry_of(spec: support.Spec) -> Entry {
  Entry(letter(spec), spec.pos, case support.is_line(spec) {
    True -> spec.since
    False -> 0
  })
}

/// What the daemon asks of a stored entry: a line by position and `since`, and
/// every other kind by position alone.
fn basis_of(stored: Entry) -> card.Basis {
  case stored.letter {
    "l" -> card.PositionAndSince(stored.pos, stored.since)
    _ -> card.OnlyPosition(stored.pos)
  }
}

/// The new count the builder reports and the number of new cards it made, and
/// the heads' count from stored entries, for one case.
fn counted(one: support.Case) -> #(card.NewCount, Int, card.NewCount) {
  let built =
    card.build(
      support.input_of(one.specs, one.number, one.covers),
      support.reader(),
      one.place,
    )
  let heads =
    card.count_new(
      one.place,
      list.map(one.specs, fn(spec) { basis_of(entry_of(spec)) }),
    )

  #(built.counts.new, list.count(built.cards, card.is_new), heads)
}

/// The model's count: nothing without a valid mark.
fn model_count(one: support.Case) -> card.NewCount {
  case one.place {
    mark.NoMark | mark.Rewound -> card.NotMarked
    mark.Marked(..) ->
      card.NewCards(list.count(one.specs, support.model_new(one.place, _)))
  }
}

pub fn the_heads_count_what_the_builder_marks_new_test() {
  qcheck.run(config(1), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let one = support.case_from(drawn)
    let #(reported, marked_new, heads) = counted(one)

    assert heads == reported
    assert heads == model_count(one)
    assert reported
      == case one.place {
        mark.NoMark | mark.Rewound -> card.NotMarked
        mark.Marked(..) -> card.NewCards(marked_new)
      }
  })
}

// A card stored with its `since` is read back by `basis_of` as the builder's
// card gives it, so the column and the cards ask the same question of each card.
pub fn a_stored_entry_asks_what_its_card_asks_test() {
  qcheck.run(config(2), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let one = support.case_from(drawn)
    let built =
      card.build(
        support.input_of(one.specs, one.number, one.covers),
        support.reader(),
        one.place,
      )

    list.index_map(one.specs, fn(spec, i) {
      let want = support.ref_of(i, spec)
      let assert Ok(found) =
        list.find(built.cards, fn(got) { card.ref(got) == want })
        as "the card is built"

      assert card.basis_of(found) == Some(basis_of(entry_of(spec)))
    })
    |> list.each(fn(_) { Nil })
  })
}

/// The count that asks every card by position alone, which the heads must not
/// give.
fn by_position_only(one: support.Case) -> Int {
  case one.place {
    mark.NoMark | mark.Rewound -> 0
    mark.Marked(mark.Mark(seq, _)) ->
      list.count(one.specs, fn(spec) { spec.pos > seq })
  }
}

// What the generated cases reach. The minimums were chosen before the first run.
// Over 600 seeds half the readers have a valid mark, about 300, and a third of
// the others each have none or a reset one. A valid mark with at least one new
// card is the common case, so a quarter of the seeds, 150, would be a low guess
// and 60 is well below it. A valid mark and nothing new needs a short or old
// session, about 1 seed in 10 of those, and 15 is half of that. Cases where
// the position alone gives another count than the position and `since` need a
// line new only by its `since`, which the census of `insight_mark_test` puts at
// about 30 lines, and 8 is a quarter of that.
pub fn the_generated_cases_reach_every_count_test() {
  let cases = list.map(support.seeds(600), support.case_from)
  let heads = list.map(cases, counted)

  assert list.count(heads, fn(one) { one.2 == card.NotMarked }) >= 100
  assert list.count(heads, fn(one) {
      case one.2 {
        card.NewCards(n) -> n > 0
        card.NotMarked -> False
      }
    })
    >= 60
  assert list.count(heads, fn(one) { one.2 == card.NewCards(0) }) >= 15
  assert list.count(cases, fn(one) {
      case one.place {
        mark.Marked(..) ->
          by_position_only(one)
          != list.count(one.specs, support.model_new(one.place, _))
        mark.NoMark | mark.Rewound -> False
      }
    })
    >= 8
}

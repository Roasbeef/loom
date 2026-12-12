//// Properties of `reply.build_row` over generated sessions, at a fixed seed:
//// a row never passes its byte limit, every card is either delivered or
//// counted as left out, a text is cut exactly when it is over its limit, and a
//// press may mark only when nothing a press would pass was left out.

import core/json
import gleam/list
import gleam/option.{None, Some}
import insight_reply_support as support
import qcheck
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/mark
import session_view/insight/reply

const seed = 20_261_202

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed + offset))
}

/// How many of each group a generated session has, and how long their texts
/// are: some are over the 1,600 bytes a text may hold.
type Shape {
  Shape(
    where: Int,
    results: Int,
    mine: Int,
    theirs: Int,
    gaps: Int,
    length: Int,
  )
}

fn shape_generator() -> qcheck.Generator(Shape) {
  let counts =
    qcheck.tuple3(
      qcheck.bounded_int(0, 6),
      qcheck.bounded_int(0, 6),
      qcheck.bounded_int(0, 6),
    )
  let rest =
    qcheck.tuple3(
      qcheck.bounded_int(0, 6),
      qcheck.bounded_int(0, 4),
      qcheck.bounded_int(0, 2500),
    )

  qcheck.map2(counts, rest, fn(first, second) {
    Shape(first.0, first.1, first.2, second.0, second.1, second.2)
  })
}

/// The cards of a shape in drawing order, each at its own position.
fn cards_of(shape: Shape) -> List(card.Card) {
  let text = support.long(shape.length)
  let each = fn(count, make) {
    list.repeat(Nil, count) |> list.index_map(fn(_, index) { make(index) })
  }

  list.flatten([
    each(shape.where, fn(i) {
      support.line(1000 - i, brief.Where, i, card.Status, text)
    }),
    each(shape.results, fn(i) {
      support.line(900 - i, brief.Results, i, card.Milestone, text)
    }),
    each(shape.mine, fn(i) {
      support.claim(800 - i, i + 1, fact.Asked, card.Reader, text, text)
    }),
    each(shape.theirs, fn(i) {
      support.claim(700 - i, 20 + i, fact.Chose, support.alex(1, 2), text, text)
    }),
    each(shape.gaps, fn(i) { support.gap(10 + i, 600 - i) }),
  ])
}

fn place_generator() -> qcheck.Generator(mark.Place) {
  qcheck.map(qcheck.bounded_int(0, 3), fn(pick) {
    case pick {
      0 -> mark.NoMark
      1 -> mark.Rewound
      _ -> mark.Marked(mark.Mark(pick * 300, 3))
    }
  })
}

fn left_total(row: reply.Row) -> Int {
  list.fold(row.left, 0, fn(sum, entry) { sum + entry.cards })
}

pub fn a_row_never_passes_its_limit_test() {
  qcheck.run(
    config(1),
    qcheck.tuple2(shape_generator(), place_generator()),
    fn(input) {
      let row = reply.build_row(support.given(cards_of(input.0), input.1))

      assert reply.row_size(row) <= reply.row_bytes
    },
  )
}

pub fn every_card_is_delivered_or_counted_test() {
  qcheck.run(
    config(2),
    qcheck.tuple2(shape_generator(), place_generator()),
    fn(input) {
      let cards = cards_of(input.0)
      let row = reply.build_row(support.given(cards, input.1))

      assert list.length(row.cards) + left_total(row) == list.length(cards)
      assert list.all(row.left, fn(entry) { entry.open <= entry.cards })
      assert list.all(row.left, fn(entry) { entry.cards >= 1 })
    },
  )
}

// A text is cut exactly when it was over its limit, and a cut text fits it.
pub fn a_text_is_cut_exactly_when_it_is_too_long_test() {
  qcheck.run(
    config(3),
    qcheck.tuple2(shape_generator(), place_generator()),
    fn(input) {
      let row = reply.build_row(support.given(cards_of(input.0), input.1))
      let over =
        reply.text_size(support.long(input.0.length)) > reply.text_bytes

      assert list.all(row.cards, fn(shown) {
        let cut = case shown.card {
          card.Dated(clipped:, ..) -> clipped != []
          card.Tally(..) -> False
        }
        let counts = case shown.card {
          card.Dated(content: card.GapCard(..), ..) -> False
          card.Dated(..) | card.Tally(..) -> True
        }

        !counts || cut == over
      })
    },
  )
}

// A press may mark only when no card that it would pass was left out. With no
// valid mark it passes the cards at or below the covered record, 500, and every
// line of the brief, so one of those that left withholds the press, and a card
// above the cover that is not a line, or a count, does not (protocol-change/135,
// section 8, the addendum of 2026-12-03).
pub fn mark_to_follows_what_was_delivered_test() {
  qcheck.run(
    config(4),
    qcheck.tuple2(shape_generator(), qcheck.bounded_int(0, 1)),
    fn(input) {
      let cards = cards_of(input.0)
      let place = case input.1 {
        0 -> mark.NoMark
        _ -> mark.Rewound
      }
      let row = reply.build_row(support.given(cards, place))
      let sent = list.map(row.cards, fn(shown) { card.ref(shown.card) })
      let held_back =
        list.any(cards, fn(one) {
          !list.contains(sent, card.ref(one)) && passed(one)
        })

      assert { row.mark_to == None } == held_back
      assert row.covers_to == Some(reply.Stamp(500, 5000))
    },
  )
}

/// Whether a press of the cover at 500 passes a card of a reader with no mark.
fn passed(one: card.Card) -> Bool {
  case one {
    card.Dated(content: card.LineCard(..), ..) -> True
    card.Dated(position:, ..) -> position.seq <= 500
    card.Tally(..) -> False
  }
}

// What is written parses back to the same value, and the same row gives the
// same text.
pub fn a_row_round_trips_through_json_test() {
  qcheck.run(
    config(5),
    qcheck.tuple2(shape_generator(), place_generator()),
    fn(input) {
      let row = reply.build_row(support.given(cards_of(input.0), input.1))
      let value = reply.row_json(row)

      assert json.parse(json.to_string(value)) == Ok(value)
      assert json.to_string(value)
        == json.to_string(
          reply.row_json(
            reply.build_row(support.given(cards_of(input.0), input.1)),
          ),
        )
    },
  )
}

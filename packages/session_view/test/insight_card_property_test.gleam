//// Properties of the cards over generated sessions. The oracle is
//// `insight_card_support.expected`, which works from the generated items and
//// writes its own sort keys as strings, so it does not call the code under
//// test to decide what a card should be.

import gleam/int
import gleam/list
import gleam/string
import insight_card_support as support
import qcheck
import session_view/insight/brief
import session_view/insight/card.{type Card}
import session_view/insight/fit
import session_view/insight/mark
import session_view/insight/open_now

const sweep_seed = 20_261_201

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(sweep_seed + offset))
}

fn keys(cards: List(Card)) -> List(String) {
  list.map(cards, fn(one) { card.ref_key(card.ref(one)) })
}

fn sized(_one: Card) -> Int {
  10
}

/// Everything delivered: the reply a session would get with room to spare.
fn everything(cards: List(Card)) -> fit.Fitted {
  fit.fit(
    cards,
    fit.Measure(string.byte_size, sized),
    fit.Limits(1_000_000, 1_000_000),
  )
}

// The cards come in the oracle's order, and are exactly the oracle's cards.
pub fn cards_are_the_expected_cards_in_order_test() {
  qcheck.run(
    config(1),
    qcheck.tuple2(support.items_generator(), support.mark_generator()),
    fn(drawn) {
      let #(items, reader_mark) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let expected = list.map(support.expected(items), fn(one) { one.ref })

      assert keys(built.cards) == expected
    },
  )
}

// The order of the cards, the groups and the counts does not depend on the
// order the input lists arrive in.
pub fn order_does_not_depend_on_input_order_test() {
  qcheck.run(
    config(2),
    qcheck.tuple3(
      support.items_generator(),
      support.mark_generator(),
      qcheck.bounded_int(0, 5),
    ),
    fn(drawn) {
      let #(items, reader_mark, turn) = drawn
      let one = support.input_of(items)
      let same = card.build(one, support.reader(), reader_mark)
      let moved =
        card.build(support.shuffled(one, turn), support.reader(), reader_mark)

      assert same == moved
    },
  )
}

// A card is new exactly when its position is above the mark. A mark at or
// above the position is not new, and with no mark nothing is new or old.
pub fn age_follows_the_mark_test() {
  qcheck.run(
    config(3),
    qcheck.tuple2(support.items_generator(), support.mark_generator()),
    fn(drawn) {
      let #(items, reader_mark) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let expected = support.expected(items)

      list.each(built.cards, fn(one) {
        let key = card.ref_key(card.ref(one))
        let want = case list.find(expected, fn(e) { e.ref == key }) {
          Ok(found) -> found.seq
          Error(Nil) -> -1
        }

        case one, reader_mark {
          card.Tally(..), _ -> {
            assert !card.is_new(one)
          }
          card.Dated(age:, position:, ..), mark.NoMark -> {
            assert age == card.Unmarked
            assert position.seq == want
          }
          card.Dated(age:, position:, ..), mark.Rewound -> {
            assert age == card.Unmarked
            assert position.seq == want
          }
          card.Dated(age:, position:, ..), mark.Marked(placed) -> {
            assert position.seq == want
            assert age
              == case want > placed.seq {
                True -> card.New
                False -> card.Before
              }
          }
        }
      })
    },
  )
}

// Each count equals the cards it counts, and with no mark there is no new
// count at all. A count of open rows and a count of open problem cards are
// different numbers: a line under "Open or untested" is a problem card and no
// row.
pub fn counts_equal_the_cards_they_count_test() {
  qcheck.run(
    config(4),
    qcheck.tuple2(support.items_generator(), support.mark_generator()),
    fn(drawn) {
      let #(items, reader_mark) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let dated =
        list.filter(support.expected(items), fn(e) {
          !string.starts_with(e.ref, "h:")
        })
      let lines = case support.has_brief(items) {
        True -> list.count(items, fn(i) { i.kind == 0 && support.open_line(i) })
        False -> 0
      }
      let rows = list.count(items, fn(i) { i.kind == 1 })

      assert built.counts.new
        == case reader_mark {
          mark.NoMark | mark.Rewound -> card.NotMarked
          mark.Marked(placed) ->
            card.NewCards(list.count(dated, fn(e) { e.seq > placed.seq }))
        }
      assert built.counts.open_problem_cards == lines + rows
      assert built.counts.open_rows == rows
      assert built.counts.waiting
        == list.count(items, fn(i) { i.kind == 1 && support.withheld(i) })
      assert built.counts.gaps == list.count(items, fn(i) { i.kind == 4 })
      assert built.counts.newer_facts == support.expected_newer(items)
    },
  )
}

// Every open row is one card, as a blocker, a caveat or a waiting row. A line
// under "Open or untested" is a blocker or a caveat only while a fact it cites
// is open, and is settled once none is. A line in another section that cites an
// open blocker is not called one.
pub fn open_problems_are_never_lost_or_made_to_look_settled_test() {
  qcheck.run(
    config(5),
    qcheck.tuple2(support.items_generator(), support.mark_generator()),
    fn(drawn) {
      let #(items, reader_mark) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)

      list.each(list.index_map(items, fn(item, i) { #(i, item) }), fn(pair) {
        let #(i, item) = pair

        case item.kind {
          1 -> {
            let found =
              list.filter(built.cards, fn(one) {
                card.ref(one) == card.FactRef(i + 1)
              })

            assert list.length(found) == 1
            assert list.map(found, card.kind)
              == case support.withheld(item), item.b % 2 {
                True, _ -> [card.MayBeWaiting]
                False, 0 -> [card.Blocker]
                False, _ -> [card.Caveat]
              }
          }
          0 ->
            case support.has_brief(items) {
              True -> {
                let found =
                  list.filter(built.cards, fn(one) {
                    card.ref(one)
                    == card.LineRef(
                      support.brief_at,
                      support.section_of(item),
                      i + 1,
                    )
                  })
                let kind = list.map(found, card.kind)
                let called =
                  list.contains(kind, card.Blocker)
                  || list.contains(kind, card.Caveat)

                assert list.length(found) == 1
                assert called == support.open_line(item)
                assert list.contains(kind, card.Settled)
                  == { support.section_of(item) == brief.Open && item.c < 2 }
              }
              False -> Nil
            }
          _ -> Nil
        }
      })
    },
  )
}

// A claim or an answer shows its quote and the right principal, and no other
// card sits in a group of people's messages.
pub fn only_claims_and_answers_credit_a_person_test() {
  qcheck.run(
    config(6),
    qcheck.tuple2(support.items_generator(), support.mark_generator()),
    fn(drawn) {
      let #(items, reader_mark) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)

      list.each(built.cards, fn(one) {
        let from_people = case card.group(one) {
          card.FromMessages(..) -> True
          _ -> False
        }

        case one {
          card.Dated(content: card.ClaimCard(sender:, claim:), ..) -> {
            assert from_people
            assert string.starts_with(claim.quote, "claim quote ")
            assert sender_agrees(sender, claim.principal)
            assert card.group(one) == card.FromMessages(sender)
          }
          card.Dated(content: card.AnswerCard(sender:, answer:), ..) -> {
            assert from_people
            assert sender_agrees(sender, answer.principal)
          }
          _ -> {
            assert !from_people
          }
        }
      })

      let claims = list.count(items, fn(i) { i.kind == 2 })
      let answers = list.count(items, fn(i) { i.kind == 3 })

      assert list.count(built.cards, is_claim) == claims
      assert list.count(built.cards, is_answer) == answers
    },
  )
}

fn is_claim(one: Card) -> Bool {
  case one {
    card.Dated(content: card.ClaimCard(..), ..) -> True
    _ -> False
  }
}

fn is_answer(one: Card) -> Bool {
  case one {
    card.Dated(content: card.AnswerCard(..), ..) -> True
    _ -> False
  }
}

fn sender_agrees(sender: card.Sender, principal: String) -> Bool {
  case sender {
    card.Reader -> principal == support.reader_id
    card.Person(principal: who, ..) ->
      who == principal && who != support.reader_id
  }
}

// Two principals drawn under one name never get one title: each is numbered, and
// the numbers are 1 to the count of principals that share the name. A name
// never makes someone the reader.
pub fn groups_with_one_name_are_told_apart_test() {
  qcheck.run(
    config(7),
    qcheck.tuple2(support.items_generator(), support.mark_generator()),
    fn(drawn) {
      let #(items, reader_mark) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let groups =
        list.map(built.cards, card.group)
        |> list.unique
        |> list.filter(fn(g) {
          case g {
            card.FromMessages(card.Person(..)) -> True
            _ -> False
          }
        })
      let titles = list.map(groups, card.group_title)

      assert list.length(list.unique(titles)) == list.length(titles)
    },
  )
}

// "Open now" lines point to delivered cards, show at most three of each list,
// count every open item including the ones left out, and put the newest first.
pub fn open_now_lines_point_to_delivered_cards_test() {
  qcheck.run(
    config(8),
    qcheck.tuple3(
      support.items_generator(),
      support.mark_generator(),
      qcheck.bounded_int(0, 400),
    ),
    fn(drawn) {
      let #(items, reader_mark, limit) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let got =
        fit.fit(
          built.cards,
          fit.Measure(string.byte_size, sized),
          fit.Limits(limit, 1000),
        )
      let strip = open_now.of_fitted(got)
      let delivered = keys(got.delivered)
      let lines = list.append(strip.waiting.shown, strip.problems.shown)

      list.each(lines, fn(line) {
        assert list.contains(delivered, card.ref_key(line.ref))
      })
      assert list.length(strip.waiting.shown) <= 3
      assert list.length(strip.problems.shown) <= 3

      let waiting =
        list.count(items, fn(i) { i.kind == 1 && support.withheld(i) })
      let open_lines = case support.has_brief(items) {
        True -> list.count(items, fn(i) { i.kind == 0 && support.open_line(i) })
        False -> 0
      }
      let others =
        list.count(items, fn(i) { i.kind == 1 && !support.withheld(i) })

      assert strip.waiting.total == waiting
      assert strip.problems.total == open_lines + others
      assert strip.waiting.left_out + strip.problems.left_out
        == list.count(got.left_out, fn(one) {
          card.pressing(one) == card.OpenProblem
        })
      assert strip.waiting.shown == newest_first(strip.waiting.shown, items)
      assert strip.problems.shown == newest_first(strip.problems.shown, items)
    },
  )
}

// With room for everything nothing is left out, and every open item is shown or
// counted.
pub fn nothing_is_left_out_with_room_test() {
  qcheck.run(
    config(9),
    qcheck.tuple2(support.items_generator(), support.mark_generator()),
    fn(drawn) {
      let #(items, reader_mark) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let strip = open_now.of_fitted(everything(built.cards))

      assert strip.waiting.left_out == 0
      assert strip.problems.left_out == 0
    },
  )
}

// The lines sorted newest first by the oracle's sequence for each one.
fn newest_first(
  lines: List(open_now.Line),
  items: List(support.Item),
) -> List(open_now.Line) {
  let expected = support.expected(items)
  let seq_of = fn(line: open_now.Line) {
    case list.find(expected, fn(e) { e.ref == card.ref_key(line.ref) }) {
      Ok(found) -> found.seq
      Error(Nil) -> -1
    }
  }

  list.sort(lines, fn(a, b) { int.compare(seq_of(b), seq_of(a)) })
}

// A card whose position is at or below the mark is never new, and the first
// one above it is. This is the same rule as `age_follows_the_mark_test` read
// from one card.
pub fn mark_boundary_test() {
  qcheck.run(
    config(10),
    qcheck.tuple2(qcheck.bounded_int(0, 50), qcheck.bounded_int(0, 50)),
    fn(drawn) {
      let #(seq, at_mark) = drawn
      let age =
        card.age(mark.Marked(mark.Mark(at_mark, 0)), card.OnlyPosition(seq))

      assert age
        == case seq > at_mark {
          True -> card.New
          False -> card.Before
        }
    },
  )
}

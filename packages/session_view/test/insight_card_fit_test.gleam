//// Trimming cards to a byte limit: the order of leaving out, what is counted,
//// and clipping a text by its encoded size. The sizes here are bytes of UTF-8
//// text plus a fixed amount for each card. No JSON is involved, because the
//// package takes the size function as an argument.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insight_card_support as support
import qcheck
import session_view/insight/brief
import session_view/insight/card.{type Card}
import session_view/insight/fact
import session_view/insight/fit
import session_view/insight/input

const sweep_seed = 20_261_202

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(sweep_seed + offset))
}

/// Every text of a card, as the card shows it.
fn texts(one: Card) -> List(String) {
  case one {
    card.Tally(..) -> []
    card.Dated(content:, ..) ->
      case content {
        card.LineCard(text:, ..) -> [text]
        card.OpenCard(text:, why:, quote:, ..) ->
          list.flatten([
            [text],
            option.to_result(why, Nil) |> result_list,
            [quote],
          ])
        card.WaitingCard(quote:, ..) -> [quote]
        card.ClaimCard(claim:, ..) ->
          list.flatten([
            [claim.text, claim.quote],
            case claim.accepts {
              Some(found) -> [found.quote]
              None -> []
            },
          ])
        card.AnswerCard(answer:, ..) -> [answer.question, answer.answer]
        card.GapCard(..) -> []
      }
  }
}

fn result_list(found: Result(String, Nil)) -> List(String) {
  case found {
    Ok(one) -> [one]
    Error(Nil) -> []
  }
}

/// The size of a card: sixteen bytes and its texts.
fn size_of(one: Card) -> Int {
  16 + int.sum(list.map(texts(one), string.byte_size))
}

fn measure() -> fit.Measure {
  fit.Measure(string.byte_size, size_of)
}

fn keys(cards: List(Card)) -> List(String) {
  list.map(cards, fn(one) { card.ref_key(card.ref(one)) })
}

/// The oracle's class of a card, written out from its content.
fn class_of(one: Card) -> String {
  case one {
    card.Tally(..) -> "0"
    card.Dated(content: card.WaitingCard(..), ..) -> "3"
    card.Dated(content: card.GapCard(..), ..) -> "2"
    card.Dated(content: card.OpenCard(..), ..) -> "2"
    card.Dated(content: card.LineCard(kind: card.Blocker, ..), ..) -> "2"
    card.Dated(content: card.LineCard(kind: card.Caveat, ..), ..) -> "2"
    card.Dated(age: card.Before, ..) -> "0"
    card.Dated(..) -> "1"
  }
}

/// The oracle's sort string: class, then oldest first, then drawing order.
fn rank_of(one: Card, index: Int) -> String {
  let seq = case one {
    card.Tally(..) -> 0
    card.Dated(position:, ..) -> position.seq
  }

  class_of(one) <> support.pad(seq) <> support.pad(index)
}

/// The cards the oracle removes: take the lowest rank among those that remain,
/// one at a time, until what remains fits.
fn oracle_left_out(cards: List(Card), limit: Int) -> List(String) {
  let ranked =
    list.index_map(cards, fn(one, index) { #(rank_of(one, index), one) })

  remove_lowest(ranked, limit, [])
}

fn remove_lowest(
  remaining: List(#(String, Card)),
  limit: Int,
  gone: List(String),
) -> List(String) {
  let total = int.sum(list.map(remaining, fn(pair) { size_of(pair.1) }))
  let lowest = list.sort(remaining, fn(a, b) { string.compare(a.0, b.0) })

  case total > limit, lowest {
    True, [first, ..] ->
      remove_lowest(
        list.filter(remaining, fn(pair) { pair.0 != first.0 }),
        limit,
        [card.ref_key(card.ref(first.1)), ..gone],
      )
    _, _ -> gone
  }
}

// The cards that leave are exactly the oracle's: the lowest ranks first, one at
// a time, until the rest fit. Nothing is delivered and left out at once, and
// everything is one or the other.
pub fn cards_leave_in_the_order_of_the_note_test() {
  qcheck.run(
    config(1),
    qcheck.tuple3(
      support.items_generator(),
      support.mark_generator(),
      qcheck.bounded_int(0, 700),
    ),
    fn(drawn) {
      let #(items, reader_mark, limit) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let got = fit.fit(built.cards, measure(), fit.Limits(limit, 100_000))
      let left = keys(got.left_out)
      let kept = keys(got.delivered)

      assert list.sort(left, string.compare)
        == list.sort(oracle_left_out(built.cards, limit), string.compare)
      assert list.sort(list.append(left, kept), string.compare)
        == list.sort(keys(built.cards), string.compare)
      assert int.sum(list.map(got.delivered, size_of)) <= limit
    },
  )
}

// The delivered cards keep the drawing order, and what is left out is counted
// by group, with its open problems.
pub fn what_is_left_out_is_counted_by_group_test() {
  qcheck.run(
    config(2),
    qcheck.tuple3(
      support.items_generator(),
      support.mark_generator(),
      qcheck.bounded_int(0, 700),
    ),
    fn(drawn) {
      let #(items, reader_mark, limit) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let got = fit.fit(built.cards, measure(), fit.Limits(limit, 100_000))
      let order = keys(built.cards)

      assert keys(got.delivered)
        == list.filter(order, fn(key) {
          list.contains(keys(got.delivered), key)
        })
      assert int.sum(list.map(got.omitted, fn(one) { one.cards }))
        == list.length(got.left_out)
      assert int.sum(list.map(got.omitted, fn(one) { one.problems }))
        == list.count(got.left_out, oracle_problem)
      assert int.sum(list.map(got.omitted, fn(one) { one.gaps }))
        == list.count(got.left_out, oracle_gap)
      assert list.length(got.omitted)
        == list.length(list.unique(list.map(got.left_out, card.group)))
    },
  )
}

fn oracle_problem(one: Card) -> Bool {
  case one {
    card.Dated(content: card.WaitingCard(..), ..)
    | card.Dated(content: card.OpenCard(..), ..)
    | card.Dated(content: card.LineCard(kind: card.Blocker, ..), ..)
    | card.Dated(content: card.LineCard(kind: card.Caveat, ..), ..) -> True
    _ -> False
  }
}

fn oracle_gap(one: Card) -> Bool {
  case one {
    card.Dated(content: card.GapCard(..), ..) -> True
    _ -> False
  }
}

// Any limit gives a sensible result: none and one byte deliver nothing and
// count everything, and a limit that holds everything delivers everything.
pub fn extreme_limits_test() {
  qcheck.run(
    config(3),
    qcheck.tuple2(support.items_generator(), support.mark_generator()),
    fn(drawn) {
      let #(items, reader_mark) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)

      list.each([0, 1, -5], fn(limit) {
        let got = fit.fit(built.cards, measure(), fit.Limits(limit, 100))

        assert got.delivered == []
        assert got.left_out == built.cards
      })

      let everything =
        fit.fit(built.cards, measure(), fit.Limits(1_000_000, 100_000))

      assert everything.delivered == built.cards
      assert everything.left_out == []
      assert everything.omitted == []
    },
  )
}

// One card: a limit equal to its size delivers it, and one byte less leaves it
// out and says so.
pub fn one_card_fits_exactly_or_is_counted_test() {
  let one =
    card.Dated(
      support.at(5),
      card.New,
      card.WaitingCard(
        3,
        input.OpenBlocker,
        "waiting",
        fact.ByAgent,
        input.Unsettled,
      ),
      [],
    )
  let size = size_of(one)
  let fits = fit.fit([one], measure(), fit.Limits(size, 1000))
  let short = fit.fit([one], measure(), fit.Limits(size - 1, 1000))

  assert fits.delivered == [one]
  assert short.delivered == []
  assert short.left_out == [one]
  assert short.omitted == [fit.Omitted(card.WaitingOnYou, 1, 1, 0)]
  assert fit.new_left_out(short) == [one]
}

// A tie in position leaves in drawing order, and a count leaves before a card
// with a position even when it is newer.
pub fn ties_and_counts_leave_in_a_fixed_order_test() {
  let line = fn(index) {
    card.Dated(
      support.at(5),
      card.Unmarked,
      card.LineCard(card.Status, 1, brief.Where, index, "x", input.Current, 0),
      [],
    )
  }
  let count = card.Tally(card.Count(card.FailedResponses, 2))
  let cards = [line(1), line(2), count]
  let one_less = size_of(line(1)) + size_of(line(2))
  let got = fit.fit(cards, measure(), fit.Limits(one_less, 100))

  assert got.left_out == [count]

  let tighter = fit.fit(cards, measure(), fit.Limits(size_of(line(2)), 100))

  assert tighter.delivered == [line(2)]
}

// The words of a text are clipped to its encoded size, with a marker, at a
// whole character, and as far as the limit allows. A quote of two-byte
// characters is the case where bytes and characters differ.
pub fn a_text_is_clipped_by_encoded_size_test() {
  qcheck.run(
    config(4),
    qcheck.tuple2(qcheck.bounded_int(0, 40), qcheck.bounded_int(0, 50)),
    fn(drawn) {
      let #(characters, limit) = drawn
      let quote = string.repeat("é", characters)
      let one =
        card.Dated(
          support.at(1),
          card.New,
          card.WaitingCard(
            1,
            input.OpenCaveat,
            quote,
            fact.ByAgent,
            input.Unsettled,
          ),
          [],
        )
      let got = fit.clip_card(one, measure(), limit)

      case got {
        card.Dated(content: card.WaitingCard(quote: shown, ..), clipped:, ..) ->
          case string.byte_size(quote) <= limit {
            True -> {
              assert shown == quote
              assert clipped == []
            }
            False -> {
              assert clipped == [card.QuoteText]
              assert string.byte_size(shown) <= limit
              assert string.length(quote) > string.length(shown)

              // Nothing is cut that could stay: one more character would not fit.
              let kept = string.length(shown) - 1
              let longer = string.repeat("é", kept + 1) <> "…"

              case shown {
                "" -> {
                  assert limit < string.byte_size("…")
                }
                _ -> {
                  assert string.byte_size(longer) > limit
                }
              }
            }
          }
        _ -> panic as "a waiting card stays a waiting card"
      }
    },
  )
}

// Clipping keeps the quote and the principal of a claim, names every text it
// cut, and the claim stays a claim of the same person.
pub fn a_clipped_claim_keeps_its_quote_and_principal_test() {
  let claim =
    fact.Claim(
      n: 1,
      act: fact.Limited,
      text: string.repeat("t", 100),
      principal: "p1",
      name: "Amy",
      message: "m1",
      quote: string.repeat("q", 100),
      accepts: Some(fact.Accepts("m0", string.repeat("a", 100))),
      at: 5,
    )
  let one =
    card.Dated(
      support.at(2),
      card.New,
      card.ClaimCard(card.Person("p1", "Amy", card.Distinct), claim),
      [],
    )
  let got = fit.clip_card(one, measure(), 20)

  case got {
    card.Dated(content: card.ClaimCard(sender:, claim: shown), clipped:, ..) -> {
      assert clipped == [card.ClaimText, card.QuoteText, card.ProposalText]
      assert sender == card.Person("p1", "Amy", card.Distinct)
      assert shown.principal == "p1"
      assert string.starts_with(shown.quote, "qqqq")
      assert string.byte_size(shown.quote) <= 20
      assert string.byte_size(shown.text) <= 20
    }
    _ -> panic as "a claim stays a claim"
  }
}

// With a large row limit, every text of every card fits its own limit, a card
// names exactly the texts that were cut, and no card is dropped for its size.
pub fn every_text_fits_its_limit_and_no_card_is_dropped_test() {
  qcheck.run(
    config(5),
    qcheck.tuple3(
      support.items_generator(),
      support.mark_generator(),
      qcheck.bounded_int(3, 22),
    ),
    fn(drawn) {
      let #(items, reader_mark, limit) = drawn
      let built =
        card.build(support.input_of(items), support.reader(), reader_mark)
      let got = fit.fit(built.cards, measure(), fit.Limits(1_000_000, limit))

      assert list.length(got.delivered) == list.length(built.cards)
      assert got.left_out == []

      list.each(list.zip(built.cards, got.delivered), fn(pair) {
        let #(before, after) = pair
        let longest_before =
          list.map(texts(before), string.byte_size)
          |> list.fold(0, int.max)
        let cut = case after {
          card.Dated(clipped:, ..) -> clipped
          card.Tally(..) -> []
        }

        assert list.all(texts(after), fn(text) {
          string.byte_size(text) <= limit
        })
        assert { cut != [] } == { longest_before > limit }
      })
    },
  )
}

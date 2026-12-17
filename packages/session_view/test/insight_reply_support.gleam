//// Builders for the reply encoder tests. The cards are written by hand, so a
//// test names exactly the card it holds in place. This module has no `_test`
//// suffix, so the test runner does not treat it as a suite.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/insight/brief
import session_view/insight/card.{type Card}
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/reply

/// The reader's principal id in these tests.
pub const reader_id = "p-reader"

/// The reader.
pub fn reader() -> input.Principal {
  let assert Ok(one) = input.principal(reader_id)
    as "the reader's id is not empty"

  one
}

/// A card at a position that has only a position to be new by.
pub fn dated(seq: Int, age: card.Age, content: card.Content) -> Card {
  card.Dated(input.Position(seq, 1000 + seq), age, content, [])
}

/// A line of the brief.
pub fn line(
  seq: Int,
  section: brief.Section,
  index: Int,
  kind: card.Kind,
  text: String,
) -> Card {
  dated(
    seq,
    card.New,
    card.LineCard(kind, 4, section, index, text, input.Current, 2),
  )
}

/// An open caveat in the model's words.
pub fn open_row(seq: Int, fact: Int, text: String, quote: String) -> Card {
  dated(
    seq,
    card.New,
    card.OpenCard(
      fact,
      input.OpenCaveat,
      text,
      None,
      quote,
      input.Unsettled,
      None,
    ),
  )
}

/// An open caveat whose words were withheld.
pub fn waiting(seq: Int, fact: Int, quote: String, by: fact.Author) -> Card {
  dated(
    seq,
    card.New,
    card.WaitingCard(fact, input.OpenBlocker, quote, by, input.Unsettled),
  )
}

/// A claim of a sender.
pub fn claim(
  seq: Int,
  n: Int,
  act: fact.Act,
  sender: card.Sender,
  words: String,
  quote: String,
) -> Card {
  let who = case sender {
    card.Reader -> #(reader_id, "You")
    card.Person(principal:, name:, ..) -> #(principal, name)
  }

  dated(
    seq,
    card.New,
    card.ClaimCard(
      sender,
      fact.Claim(
        n,
        act,
        words,
        who.0,
        who.1,
        "e" <> int.to_string(n),
        quote,
        None,
        1000 + seq,
      ),
    ),
  )
}

/// The answer to an ask.
pub fn answer(seq: Int, ask: String, sender: card.Sender) -> Card {
  dated(
    seq,
    card.New,
    card.AnswerCard(
      sender,
      input.Answer(
        ask,
        reader_id,
        "You",
        "1. Cover streaming too?",
        "   Yes",
        input.Position(seq, 1000 + seq),
      ),
    ),
  )
}

/// A stretch that was not summarized.
pub fn gap(from_seq: Int, to_seq: Int) -> Card {
  dated(to_seq, card.New, card.GapCard(from_seq, to_seq, None))
}

/// A count, which has no position.
pub fn count(which: card.CountKind, number: Int) -> Card {
  card.Tally(card.Count(which, number))
}

/// A view of these cards, which are already in drawing order, with a brief that
/// covers record 500 and is number 6.
pub fn built(cards: List(Card), place: mark.Place) -> card.Built {
  card.Built(
    cards,
    Some(brief.Covers("e-cover", 500, 5000)),
    Some(6),
    place,
    card.Counts(card.NotMarked, 0, 0, 0, 0, 0),
  )
}

/// What a card carries when the test says nothing: the author it names, and no
/// references or mark.
pub fn plain(one: Card) -> reply.Extras {
  reply.Extras(reply.by_of(one, reader()), [], None)
}

/// The input of a row for these cards.
pub fn given(cards: List(Card), place: mark.Place) -> reply.Given {
  reply.Given(
    session: "s1",
    status: reply.Behind,
    view: "1.1.5.n",
    mark: None,
    built: built(cards, place),
    reader: reader(),
    extras: plain,
  )
}

/// A text of `n` bytes of the letter `a`.
pub fn long(n: Int) -> String {
  string.repeat("a", n)
}

/// A person who is not the reader.
pub fn alex(number: Int, of: Int) -> card.Sender {
  card.Person(
    "p-alex-" <> int.to_string(number),
    "Alex",
    card.Numbered(number, of),
  )
}

/// A line's currency when nothing moved.
pub fn current() -> input.Currency {
  input.Current
}

/// How many of the cards are of a kind of group, for a count that does not rely
/// on the code under test.
pub fn count_in(cards: List(Card), want: card.Group) -> Int {
  list.count(cards, fn(one) { card.group(one) == want })
}

//// "Open now": one short line for each open item, each opening a card that is
//// drawn.
////
//// The feed can show a strip of short lines above the cards (note 9.1). This
//// module builds the two lists that come from cards: what may be waiting on
//// the reader, and the open blockers and caveats. The lines come from the
//// cards that were delivered (`fit.Fitted.delivered`), so each one opens a card
//// the reader can see. A card that `fit` left out has no line, and is counted
//// in its list's `left_out` and its `total`, taken from `Fitted.left_out`, so
//// the strip can say how many more there are. A model-written list shows at
//// most three lines.
////
//// Lines are read from the cards and added to nothing. They never count as
//// new, because they are not cards, and `card.Counts` does not read them. The
//// lines from Loom's own records (approvals, asks, stuck strands) are the apps':
//// they are not cards, this package holds none of those records, and the strip
//// has no place for them here.
////
//// ## Flow
////
//// `of_fitted` → `listing` → `short`
////
//// 1. `of_fitted` picks the delivered cards of each list and counts the left-out
////    ones of each.
//// 2. `listing` puts the newest first, keeps three and counts them all.
//// 3. `short` cuts a line's words to a few graphemes.

import gleam/int
import gleam/list
import gleam/option
import gleam/order
import gleam/result
import gleam/string
import session_view/insight/card.{type Card, type Kind, type Ref}
import session_view/insight/fit.{type Fitted}

/// The most lines of a model-written list that the strip shows.
pub const shown_most = 3

/// The most graphemes in a line's words.
pub const line_graphemes = 120

/// One line, pointing to the card it opens.
pub type Line {
  Line(ref: Ref, kind: Kind, text: String)
}

/// A list of lines: the newest few of the delivered cards, how many open items
/// there are in all, and how many of those were left out of the reply.
pub type Listing {
  Listing(shown: List(Line), total: Int, left_out: Int)
}

/// The strip: what may be waiting on the reader, and the open blockers and
/// caveats.
pub type OpenNow {
  OpenNow(waiting: Listing, problems: Listing)
}

/// A line with the keys it is sorted by: newest first, then drawing order.
type Entry {
  Entry(seq: Int, index: Int, line: Line)
}

/// Which list a card is in.
type Which {
  Waiting
  Problems
}

/// The lines for the cards of one reply. Only a reply that went through `fit`
/// can be given, so a line always opens a card that was delivered.
///
/// ## Examples
///
/// ```gleam
/// let none = open_now.of_fitted(fit.Fitted([], [], []))
/// assert none.waiting == open_now.Listing([], 0, 0)
/// ```
pub fn of_fitted(fitted: Fitted) -> OpenNow {
  let delivered =
    list.index_map(fitted.delivered, fn(one, index) { #(index, one) })
    |> list.filter_map(fn(pair) { entry(pair.0, pair.1) })
  let left = list.filter_map(fitted.left_out, which_of)

  OpenNow(
    listing(
      list.filter(delivered, fn(one) { one.0 == Waiting }),
      list.count(left, fn(one) { one == Waiting }),
    ),
    listing(
      list.filter(delivered, fn(one) { one.0 == Problems }),
      list.count(left, fn(one) { one == Problems }),
    ),
  )
}

/// The list a card belongs to: a waiting row is its own list, and every other
/// open problem is in the second. A card that is not an open problem is in
/// neither.
fn which_of(one: Card) -> Result(Which, Nil) {
  // `card.pressing` is the one definition of which cards are open problems.
  case card.pressing(one), one {
    card.OpenProblem, card.Dated(content: card.WaitingCard(..), ..) ->
      Ok(Waiting)
    card.OpenProblem, _ -> Ok(Problems)
    card.UnreadStretch, _ | card.Calm, _ -> Error(Nil)
  }
}

/// The entry of a delivered card, with its list, or nothing when it is in
/// neither.
fn entry(index: Int, one: Card) -> Result(#(Which, Entry), Nil) {
  use which <- result.try(which_of(one))
  use position <- result.try(option.to_result(card.position(one), Nil))
  use words <- result.try(words_of(one))

  Ok(#(
    which,
    Entry(
      position.seq,
      index,
      Line(card.ref(one), card.kind(one), short(words)),
    ),
  ))
}

/// The words of an open card: a waiting row's quote, or the card's own text.
fn words_of(one: Card) -> Result(String, Nil) {
  // Only the cards that are open problems have words here.
  case one {
    card.Dated(content: card.WaitingCard(quote:, ..), ..) -> Ok(quote)
    card.Dated(content: card.OpenCard(text:, ..), ..) -> Ok(text)
    card.Dated(content: card.LineCard(text:, ..), ..) -> Ok(text)
    card.Dated(content: card.ClaimCard(..), ..)
    | card.Dated(content: card.AnswerCard(..), ..)
    | card.Dated(content: card.GapCard(..), ..)
    | card.Tally(..) -> Error(Nil)
  }
}

/// The newest lines, at most `shown_most`, with the number of all of them.
fn listing(entries: List(#(Which, Entry)), left_out: Int) -> Listing {
  let sorted =
    list.map(entries, fn(pair) { pair.1 })
    |> list.sort(fn(a, b) {
      int.compare(b.seq, a.seq)
      |> order.lazy_break_tie(fn() { int.compare(a.index, b.index) })
    })

  Listing(
    list.take(sorted, shown_most) |> list.map(fn(one) { one.line }),
    list.length(sorted) + left_out,
    left_out,
  )
}

/// A line's words, cut to `line_graphemes` with a mark when they were longer.
///
/// ## Examples
///
/// ```gleam
/// assert open_now.short("short") == "short"
/// ```
pub fn short(words: String) -> String {
  case string.length(words) > line_graphemes {
    True -> string.slice(words, 0, line_graphemes - 1) <> "…"
    False -> words
  }
}
